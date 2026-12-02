# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Artifact.TestRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.Artifact.TestMigration do
  use Ecto.Migration
  def up, do: Elzoo.DurableLog.Postgres.Migration.up()
  def down, do: Elzoo.DurableLog.Postgres.Migration.down()
end

defmodule Elzoo.Artifact.TestClock do
  @moduledoc "A manual clock for `{:manual, pid}` construction."
  use GenServer
  def start_link(now), do: GenServer.start_link(__MODULE__, now)
  def set(pid, now), do: GenServer.call(pid, {:set, now})
  def advance(pid, ms), do: GenServer.call(pid, {:advance, ms})

  @impl true
  def init(now), do: {:ok, now}
  @impl true
  def handle_call(:now, _from, now), do: {:reply, now, now}
  def handle_call({:set, now}, _from, _), do: {:reply, :ok, now}
  def handle_call({:advance, ms}, _from, now), do: {:reply, :ok, now + ms}
end

defmodule Elzoo.Artifact.TestHelper do
  @moduledoc """
  Shared fixtures for the `state/artifact` tests: the consumer fold with the
  artifact kinds merged, the Memory Store double, a fake ObjectStore binding
  driven by a loopback stub (never a live provider), the PostgreSQL schema
  per test and the fail-closed database guard.
  """
  alias Ecto.Adapters.SQL
  alias Elzoo.DurableLog.{Memory, Postgres}
  alias Elzoo.Artifact

  @epoch 1_800_000_000_000

  def epoch, do: @epoch

  def fold,
    do: %{
      initial: 0,
      kinds:
        Map.merge(
          %{"added" => :state_bearing, "foreign" => :non_state_bearing},
          Artifact.kinds()
        ),
      versions: [1],
      destinations: [],
      reduce: fn n, _, _, _ -> n + 1 end
    }

  def limits, do: %{max_record_bytes: 8_192, max_batch_size: 4, max_checkpoint_bytes: 10_000}

  # ── Memory Store ────────────────────────────────────────────────────

  def memory(opts \\ []) do
    {:ok, pid} = Memory.start_link(fold: fold(), limits: limits(), append_visibility: :atomic)
    store = Memory.store(pid)
    {:ok, clock} = Elzoo.Artifact.TestClock.start_link(Keyword.get(opts, :now, @epoch))

    {:ok, art} =
      Artifact.new(
        store: store,
        object_store: Keyword.fetch!(opts, :object_store),
        clock: {:manual, clock},
        max_bytes: Keyword.get(opts, :max_bytes, 1_024),
        max_metadata_bytes: Keyword.get(opts, :max_metadata_bytes, 512),
        staging_ttl_ms: Keyword.get(opts, :staging_ttl_ms, 60_000),
        hash_format: Keyword.get(opts, :hash_format, 1)
      )

    %{
      store: store,
      memory: pid,
      clock: clock,
      art: art,
      object_store: Keyword.fetch!(opts, :object_store)
    }
  end

  # ── object-store bindings: disposable MinIO or loopback stubs ──────────
  #
  # Vendored from integration/object-store's test support so the bundle is
  # self-contained in the copied consumer layout (no cross-piece require).

  @s3_vars ~w(ELZOO_TEST_S3_URL ELZOO_TEST_S3_BUCKET ELZOO_TEST_S3_ACCESS_KEY_ID ELZOO_TEST_S3_SECRET_ACCESS_KEY ELZOO_TEST_S3_REGION)

  def s3_vars, do: @s3_vars

  def s3?, do: Enum.all?(@s3_vars, &(System.get_env(&1) not in [nil, ""]))

  defp s3_env, do: Map.new(@s3_vars, &{&1, System.get_env(&1)})

  def secret!, do: s3_env()["ELZOO_TEST_S3_SECRET_ACCESS_KEY"]

  def config!(overrides \\ []) do
    e = s3_env()

    {:ok, c} =
      Elzoo.ObjectStore.new(
        Keyword.merge(
          [
            store_id: "test-minio",
            endpoint: e["ELZOO_TEST_S3_URL"],
            bucket: e["ELZOO_TEST_S3_BUCKET"],
            region: e["ELZOO_TEST_S3_REGION"],
            credentials: fn ->
              {:ok,
               %{
                 access_key_id: e["ELZOO_TEST_S3_ACCESS_KEY_ID"],
                 secret_access_key: e["ELZOO_TEST_S3_SECRET_ACCESS_KEY"]
               }}
            end
          ],
          overrides
        )
      )

    c
  end

  @doc "A config pointing at a loopback stub (fake credential; never the test server's)."
  def stub_config(port, overrides \\ []) do
    {:ok, c} =
      Elzoo.ObjectStore.new(
        Keyword.merge(
          [
            store_id: "stub",
            endpoint: "http://127.0.0.1:#{port}",
            bucket: "stub-bucket",
            region: "us-east-1",
            credentials: fn ->
              {:ok, %{access_key_id: "STUBKEYID", secret_access_key: "stub-secret-value"}}
            end
          ],
          overrides
        )
      )

    c
  end

  @doc "A loopback port with nothing listening (bound, then closed)."
  def closed_port do
    {:ok, s} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(s)
    :gen_tcp.close(s)
    port
  end

  @doc "A raw HTTP/1.1 response; a `content-length` given in `headers` replaces the computed one."
  def response(status, headers, body \\ "") do
    reason = %{
      200 => "OK",
      204 => "No Content",
      400 => "Bad Request",
      403 => "Forbidden",
      404 => "Not Found",
      500 => "Internal Server Error"
    }

    head = Enum.map_join(headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

    "HTTP/1.1 #{status} #{Map.get(reason, status, "Status")}\r\n" <>
      head <>
      if(List.keymember?(headers, "content-length", 0),
        do: "",
        else: "content-length: #{byte_size(body)}\r\n"
      ) <> "connection: close\r\n\r\n" <> body
  end

  @doc """
  Start the programmable in-memory S3 double; returns `{config, pid}`.
  `fail(pid, method, status)` makes every later request of that method
  (`:put`, `:get`, `:head`, `:delete`) answer `status` until `heal(pid)`;
  `fail_once` does it for the next matching request only.
  """
  def fake_s3 do
    {:ok, pid} = Elzoo.Artifact.FakeS3.start_link()
    {stub_config(Elzoo.Artifact.FakeS3.port(pid)), pid}
  end

  def fake_fail(pid, method, status), do: Elzoo.Artifact.FakeS3.fail(pid, method, status)
  def fake_fail_once(pid, method, status), do: Elzoo.Artifact.FakeS3.fail_once(pid, method, status)
  def fake_heal(pid), do: Elzoo.Artifact.FakeS3.heal(pid)
  def fake_objects(pid), do: Elzoo.Artifact.FakeS3.objects(pid)
  def fake_requests(pid), do: Elzoo.Artifact.FakeS3.requests(pid)
  def fake_head_size(pid, size), do: Elzoo.Artifact.FakeS3.head_size(pid, size)

  # ── Store stream inspection, checkpoints, retention, corruption ──────

  @doc "The visible rows (above `low_water`) and head of a Store stream."
  def stream_rows(store, stream, limit \\ 1_000) do
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [stream])
    {:ok, rows, _} = Elzoo.DurableLog.read(store, stream, head.low_water + 1, limit)
    {rows, head}
  end

  @doc """
  A valid checkpoint at the stream's head (needed by `retain/5`), built by
  replaying the visible rows — the same shape the ready Store's own
  checkpoint producers emit. Returns `{checkpoint, replay}`.
  """
  def checkpoint(store, stream) do
    {rows, _head} = stream_rows(store, stream)
    replay = Elzoo.DurableLog.replay(rows, List.last(rows).sequence, fold())

    c = %{
      stream: stream,
      sequence: elem(replay.cursor, 0),
      fold_version: 1,
      model: Integer.to_string(replay.model),
      cursor: replay.cursor,
      seen: replay.seen,
      nonce: :crypto.strong_rand_bytes(16)
    }

    c = Map.put(c, :digest, Elzoo.DurableLog.Codec.hash(Elzoo.DurableLog.Codec.checkpoint_bytes(c)))
    {:committed, _} = Elzoo.DurableLog.Memory.put_checkpoint(store, c)
    {c, replay}
  end

  @doc "Retain the stream's prefix through `through` (checkpoint anchor required)."
  def retain!(store, stream, through) do
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [stream])

    {:committed, ^through} =
      Elzoo.DurableLog.Memory.retain(
        store,
        stream,
        head.low_water,
        through,
        :crypto.strong_rand_bytes(16)
      )

    :ok
  end

  @doc "Merge `changes` into the persisted record at `{stream, sequence}` (Memory double only)."
  def corrupt_row(store, stream, sequence, changes),
    do: Elzoo.DurableLog.Memory.corrupt(store, :records, {stream, sequence}, changes)

  def append_foreign!(store, stream, kind \\ "foreign", payload \\ ~s({"v":1})) do
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [stream])

    {:ok, rows, request} =
      Elzoo.Artifact.Record.rows(stream, head.revision, [{kind, 1, payload}], fold(), limits())

    {:committed, _} =
      Elzoo.DurableLog.Store.write(store, :append, [stream, head.revision, rows, []], request)

    :ok
  end

  @doc """
  A one-shot loopback server. `mode`: `{:reply, raw_response}` reads the
  request head (and the declared body) and answers; `:silent` reads and never
  answers. Returns `{port, ref}`.
  """
  def stub(mode) do
    ref = make_ref()

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)

    spawn(fn -> stub_accept(listen, mode) end)
    |> then(&:gen_tcp.controlling_process(listen, &1))

    {port, ref}
  end

  defp stub_accept(listen, mode) do
    case :gen_tcp.accept(listen, 30_000) do
      {:ok, socket} ->
        spawn(fn -> stub_serve(socket, mode) end)
        |> then(&:gen_tcp.controlling_process(socket, &1))

        stub_accept(listen, mode)

      _ ->
        :gen_tcp.close(listen)
    end
  end

  defp stub_serve(socket, {:reply, response}) do
    _ = stub_read(socket)
    :gen_tcp.send(socket, response)
    :gen_tcp.close(socket)
  end

  defp stub_serve(socket, :silent) do
    _ = stub_read(socket)
    Process.sleep(60_000)
    :gen_tcp.close(socket)
  end

  defp stub_read(socket, acc \\ "") do
    case :binary.split(acc, "\r\n\r\n") do
      [head, body] ->
        length =
          case Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head) do
            [_, n] -> String.to_integer(n)
            _ -> 0
          end

        stub_body(socket, byte_size(body), length)

      [_] ->
        case :gen_tcp.recv(socket, 0, 10_000) do
          {:ok, data} -> stub_read(socket, acc <> data)
          _ -> :ok
        end
    end
  end

  defp stub_body(_socket, have, want) when have >= want, do: :ok

  defp stub_body(socket, have, want) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, data} -> stub_body(socket, have + byte_size(data), want)
      _ -> :ok
    end
  end

  # ── PostgreSQL ──────────────────────────────────────────────────────

  def database_guard!(repo) do
    url =
      System.get_env("ELZOO_TEST_DATABASE_URL") ||
        raise "ELZOO_TEST_DATABASE_URL is required: PostgreSQL tests fail closed (never skipped)"

    parsed = url |> String.split("/") |> List.last() |> String.split("?") |> hd()
    expect = System.get_env("ELZOO_TEST_DATABASE_EXPECT")

    if expect && expect != parsed,
      do: raise("ELZOO_TEST_DATABASE_EXPECT does not match the configured database: fail closed")

    actual =
      case SQL.query(repo, "SELECT current_database()", [], timeout: 2_000, log: false) do
        {:ok, %{rows: [[name]]}} ->
          name

        _ ->
          raise "ELZOO_TEST_DATABASE_URL is unreachable: PostgreSQL tests fail closed (never skipped)"
      end

    if actual != parsed,
      do: raise("effective database differs from the configured one: fail closed")

    if expect && expect != actual,
      do: raise("effective database differs from the expectation: fail closed")

    :ok
  rescue
    e in RuntimeError ->
      reraise e, __STACKTRACE__

    _ ->
      raise "ELZOO_TEST_DATABASE_URL is unreachable: PostgreSQL tests fail closed (never skipped)"
  end

  def url!,
    do: System.get_env("ELZOO_TEST_DATABASE_URL") || raise("ELZOO_TEST_DATABASE_URL is required")

  def schema!(repo) do
    prefix = "elzoo_art_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    SQL.query!(repo, "CREATE SCHEMA #{Postgres.identifier(prefix)}", [], log: false)
    :ok = Ecto.Migrator.up(repo, 1, Elzoo.Artifact.TestMigration, prefix: prefix, log: false)
    prefix
  end

  def drop!(repo, prefix),
    do:
      SQL.query!(repo, "DROP SCHEMA IF EXISTS #{Postgres.identifier(prefix)} CASCADE", [],
        log: false
      )

  def pg_store(repo, prefix),
    do: Postgres.store(repo, prefix: prefix, fold: fold(), limits: limits())

  def pg(repo, prefix, object_store, opts \\ []) do
    {:ok, clock} = Elzoo.Artifact.TestClock.start_link(Keyword.get(opts, :now, @epoch))

    {:ok, art} =
      Artifact.new(
        store: pg_store(repo, prefix),
        object_store: object_store,
        clock: {:manual, clock},
        max_bytes: Keyword.get(opts, :max_bytes, 1_024),
        max_metadata_bytes: Keyword.get(opts, :max_metadata_bytes, 512),
        staging_ttl_ms: Keyword.get(opts, :staging_ttl_ms, 60_000),
        hash_format: Keyword.get(opts, :hash_format, 1)
      )

    %{art: art, clock: clock}
  end

  def caller(tenant, opts \\ []),
    do: %{
      tenant: tenant,
      principal: Keyword.get(opts, :principal, "worker-1"),
      scopes: Keyword.get(opts, :scopes, [])
    }

  def input(bytes, opts \\ []),
    do: %{
      bytes: bytes,
      media_type: Keyword.get(opts, :media_type, "application/octet-stream"),
      metadata: Keyword.get(opts, :metadata, %{}),
      access: Keyword.get(opts, :access),
      access_expires_at_unix_ms: Keyword.get(opts, :access_expires_at_unix_ms, :never),
      retain_until_unix_ms: Keyword.get(opts, :retain_until_unix_ms, :never)
    }
end

defmodule Elzoo.Artifact.FakeS3 do
  @moduledoc """
  A programmable in-memory S3 double for the `state/artifact` tests: real
  PUT/HEAD/GET/DELETE semantics over loopback HTTP so the ready
  `Elzoo.ObjectStore` client exercises its actual request/response path,
  plus scripted per-method failure statuses for outcomes a live provider
  cannot produce on demand (`:refused` on 403, `:unknown` on 5xx). Test
  evidence only — not a proof of provider semantics.
  """
  use GenServer

  def start_link,
    do:
      GenServer.start_link(__MODULE__, %{
        objects: %{},
        fails: %{},
        fails_once: [],
        requests: [],
        head_size: nil
      })

  @doc "ELZ-487: answer every HEAD with this content-length (nil: the true size)."
  def head_size(pid, size), do: GenServer.call(pid, {:head_size, size})

  def port(pid), do: GenServer.call(pid, :port)
  def fail(pid, method, status), do: GenServer.call(pid, {:fail, method, status})
  def fail_once(pid, method, status), do: GenServer.call(pid, {:fail_once, method, status})
  def heal(pid), do: GenServer.call(pid, :heal)
  def objects(pid), do: GenServer.call(pid, :objects)
  def requests(pid), do: GenServer.call(pid, :requests)

  @impl true
  def init(state) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    fake = self()

    spawn(fn -> accept_loop(listen, fake) end)
    |> then(&:gen_tcp.controlling_process(listen, &1))

    {:ok, Map.merge(state, %{listen: listen, port: port})}
  end

  defp accept_loop(listen, fake) do
    case :gen_tcp.accept(listen, 30_000) do
      {:ok, socket} ->
        spawn(fn -> serve(socket, fake) end)
        |> then(&:gen_tcp.controlling_process(socket, &1))

        accept_loop(listen, fake)

      _ ->
        :gen_tcp.close(listen)
    end
  end

  defp serve(socket, fake) do
    case read_request(socket) do
      {:ok, request} ->
        response = GenServer.call(fake, {:request, request})
        :gen_tcp.send(socket, response)
        :gen_tcp.close(socket)

      :error ->
        :gen_tcp.close(socket)
    end
  end

  defp read_request(socket, acc \\ "") do
    case :binary.split(acc, "\r\n\r\n") do
      [head, body] ->
        length =
          case Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head) do
            [_, n] -> String.to_integer(n)
            _ -> 0
          end

        case read_body(socket, body, length) do
          {:ok, full} -> {:ok, parse(head, full)}
          :error -> :error
        end

      [_] ->
        case :gen_tcp.recv(socket, 0, 10_000) do
          {:ok, data} -> read_request(socket, acc <> data)
          _ -> :error
        end
    end
  end

  defp read_body(_socket, have, want) when byte_size(have) >= want, do: {:ok, have}

  defp read_body(socket, acc, want) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, data} -> read_body(socket, acc <> data, want)
      _ -> :error
    end
  end

  defp parse(head, body) do
    [request_line | header_lines] = String.split(head, "\r\n", trim: true)
    [method, target | _] = String.split(request_line, " ")

    path =
      target
      |> String.split("?", parts: 2)
      |> hd()
      |> String.trim_leading("/")

    key =
      case String.split(path, "/", parts: 2) do
        [_bucket] -> ""
        [_bucket, rest] -> rest
      end

    headers =
      Map.new(header_lines, fn line ->
        case String.split(line, ":", parts: 2) do
          [k, v] -> {String.downcase(String.trim(k)), String.trim(v)}
          _ -> {"", ""}
        end
      end)

    {method, key, headers, body}
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}
  def handle_call(:objects, _from, state), do: {:reply, state.objects, state}
  def handle_call({:head_size, size}, _from, state), do: {:reply, :ok, %{state | head_size: size}}
  def handle_call(:requests, _from, state), do: {:reply, Enum.reverse(state.requests), state}
  def handle_call(:heal, _from, state), do: {:reply, :ok, %{state | fails: %{}, fails_once: []}}

  def handle_call({:fail, method, status}, _from, state),
    do: {:reply, :ok, put_in(state.fails[to_string(method)], status)}

  def handle_call({:fail_once, method, status}, _from, state),
    do: {:reply, :ok, %{state | fails_once: state.fails_once ++ [{to_string(method), status}]}}

  def handle_call({:request, {method, key, headers, body}}, _from, state) do
    method = String.downcase(method)

    {fails_once, response} =
      case Enum.split_while(state.fails_once, fn {m, _} -> m != method end) do
        {before, [{^method, status} | rest]} ->
          {before ++ rest, scripted(method, key, status)}

        {_, []} ->
          {state.fails_once, nil}
      end

    {response, state} =
      if response,
        do: {response, state},
        else:
          (case Map.fetch(state.fails, method) do
             {:ok, status} -> {scripted(method, key, status), state}
             :error -> dispatch(state, method, key, headers, body)
           end)

    entry = {method, key}
    {:reply, response, %{state | fails_once: fails_once, requests: [entry | state.requests]}}
  end

  # 403 classifies to :refused, 5xx to :unknown{server_error} in the ready
  # object-store result table; 404 carries NoSuchKey so reads observe :absent.
  defp scripted(method, _key, status) do
    body =
      case status do
        404 -> "<Error><Code>NoSuchKey</Code></Error>"
        s when s >= 400 -> "<Error><Code>InternalError</Code></Error>"
        _ -> ""
      end

    headers =
      if status == 404 and method in ["get", "head"],
        do: [{"x-minio-error-code", "NoSuchKey"}],
        else: []

    Elzoo.Artifact.TestHelper.response(status, headers, body)
  end

  defp dispatch(state, "put", key, headers, body) do
    objects = Map.put(state.objects, key, %{body: body})

    response =
      Elzoo.Artifact.TestHelper.response(200, [
        {"etag", "\"#{Base.encode16(:crypto.hash(:sha256, body), case: :lower)}\""},
        {"x-amz-checksum-sha256", Map.get(headers, "x-amz-checksum-sha256", "")}
      ])

    {response, %{state | objects: objects}}
  end

  defp dispatch(state, "get", key, _headers, _body) do
    case Map.fetch(state.objects, key) do
      {:ok, %{body: body}} ->
        response =
          Elzoo.Artifact.TestHelper.response(
            200,
            [
              {"content-type", "application/octet-stream"},
              {"x-amz-checksum-sha256", Base.encode64(:crypto.hash(:sha256, body))}
            ],
            body
          )

        {response, state}

      :error ->
        {scripted("get", key, 404), state}
    end
  end

  defp dispatch(state, "head", key, _headers, _body) do
    cond do
      key == "" ->
        {Elzoo.Artifact.TestHelper.response(200, []), state}

      match?({:ok, _}, Map.fetch(state.objects, key)) ->
        %{body: body} = state.objects[key]

        response =
          Elzoo.Artifact.TestHelper.response(200, [
            {"content-length", Integer.to_string(state.head_size || byte_size(body))},
            {"content-type", "application/octet-stream"},
            {"x-amz-checksum-sha256", Base.encode64(:crypto.hash(:sha256, body))}
          ])

        {response, state}

      true ->
        {scripted("head", key, 404), state}
    end
  end

  defp dispatch(state, "delete", key, _headers, _body),
    do:
      {Elzoo.Artifact.TestHelper.response(204, []),
       %{state | objects: Map.delete(state.objects, key)}}

  defp dispatch(state, _method, _key, _headers, _body),
    do: {Elzoo.Artifact.TestHelper.response(400, []), state}
end

# A validation tripwire: even a Store read is an effect in these tests.
defmodule Elzoo.Artifact.EffectGuard do
  def head({_, observer}, _stream) do
    send(observer, :artifact_store_effect)
    {:error, :unavailable}
  end
end

defmodule Elzoo.Artifact.AppendOnRead do
  alias Elzoo.DurableLog.Store
  def capabilities({_, %{inner: inner}}), do: Store.read(inner, :capabilities, [])
  def head({_, %{inner: inner}}, stream), do: Store.read(inner, :head, [stream])

  def read({_, %{inner: inner, stream: target}}, stream, from, limit) do
    if stream == target, do: Elzoo.Artifact.TestHelper.append_foreign!(inner, stream)
    Store.read(inner, :read, [stream, from, limit])
  end
end

# A Store of the test that wraps a ready Store and lets a hook of the test see
# each append first (ELZ-487). The hook gives `:pass` or `{:reply, reply}`; the
# reply is the raw Store reply and nothing is written then. The hook runs in
# the caller's process, so it may call the Piece over the unwrapped Store.
defmodule Elzoo.Artifact.TestStore do
  def wrap({_, inner_opts} = inner, hook),
    do: {__MODULE__, inner_opts |> Map.new() |> Map.merge(%{inner: inner, hook: hook})}

  def capabilities({_, %{inner: {m, _} = i}}), do: m.capabilities(i)
  def head({_, %{inner: {m, _} = i}}, stream), do: m.head(i, stream)
  def read({_, %{inner: {m, _} = i}}, stream, from, limit), do: m.read(i, stream, from, limit)
  def read_at({_, %{inner: {m, _} = i}}, stream, seq), do: m.read_at(i, stream, seq)

  def append({_, %{inner: {m, _} = i, hook: hook}}, stream, expected, records, items) do
    case hook.(stream, expected, records) do
      :pass -> m.append(i, stream, expected, records, items)
      {:reply, reply} -> reply
    end
  end
end

defmodule Elzoo.Artifact.DeleteAllScenarios do
  @moduledoc """
  ELZ-487 scenarios of `put/5` and `delete_all/3`, run by the Memory and the
  PostgreSQL test modules. `fx` is `%{art, store, clock, object_store}` and
  `fake` the FakeS3 pid when the scenario needs scripted failures.
  """
  import ExUnit.Assertions
  alias Elzoo.Artifact
  alias Elzoo.Artifact.{TestClock, TestStore}
  alias Elzoo.Artifact.TestHelper, as: H

  def hooked(art, hook), do: %{art | store: TestStore.wrap(art.store, hook)}

  defp kinds(records), do: Enum.map(records, & &1.kind)
  defp id(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"
  defp key(record), do: Jason.decode!(record.payload)["object_key"]

  # A hook that runs `fun` on the first append holding a record of `kind`.
  defp once(kind, fun) do
    flag = make_ref()

    fn stream, expected, records ->
      if kind in kinds(records) and Process.get(flag) == nil do
        Process.put(flag, true)
        fun.(stream, expected, records)
      else
        :pass
      end
    end
  end

  defp states(art, c, aid) do
    {:ok, view} = Artifact.versions(art, c, aid)
    Map.new(view, &{&1.version, &1.state})
  end

  def watch_deleted do
    test = self()
    handler = {:elz487, make_ref()}

    :telemetry.attach(
      handler,
      [:elzoo, :artifact, :deleted],
      fn _, m, d, _ -> send(test, {:deleted, m.version, d.cause, d.object}) end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
  end

  @doc "A's commit of v1 loses the CAS to B's stage of v2: v1 is aborted, A commits v3."
  def put_cas_loss(fx) do
    watch_deleted()
    c = H.caller("t-#{id("t")}")
    aid = id("art")

    hook =
      once("artifact_committed", fn _, _, _ ->
        assert {:ok, %{version: 2}} = Artifact.stage(fx.art, c, aid, H.input("BBBB"))
        :pass
      end)

    assert {:ok, %{version: 3, state: :committed}} =
             Artifact.put(hooked(fx.art, hook), c, aid, H.input("AAAA"))

    assert states(fx.art, c, aid) == %{1 => :deleted, 2 => :staging, 3 => :committed}
    assert_received {:deleted, 1, :abort, :deleted}
  end

  @doc "Every commit loses the CAS: each staged version is aborted, the conflict is returned."
  def put_spent_retries(fx) do
    watch_deleted()
    c = H.caller("t-#{id("t")}")
    aid = id("art")

    hook = fn stream, _, records ->
      if "artifact_committed" in kinds(records), do: H.append_foreign!(fx.art.store, stream)
      :pass
    end

    assert {:error, {:commit_failed, %{expected: _, observed: _}}} =
             Artifact.put(hooked(fx.art, hook), c, aid, H.input("data"))

    assert states(fx.art, c, aid) == %{1 => :deleted, 2 => :deleted, 3 => :deleted}
    for v <- 1..3, do: assert_received({:deleted, ^v, :abort, :deleted})
  end

  @doc "The staged object is replaced (mismatch) or removed after an acknowledged upload."
  def put_verify_failures(fx) do
    watch_deleted()
    c = H.caller("t-#{id("t")}")

    for {evidence, tamper} <- [
          object_mismatch: &Elzoo.ObjectStore.put(fx.object_store, &1, "evil"),
          absent: &Elzoo.ObjectStore.delete(fx.object_store, &1)
        ] do
      aid = id("art")

      hook =
        once("artifact_staged", fn _, _, [record] ->
          assert %{status: :committed} = tamper.(key(record))
          :pass
        end)

      assert {:error, {:commit_failed, %{evidence: ^evidence}}} =
               Artifact.put(hooked(fx.art, hook), c, aid, H.input("data"))

      assert states(fx.art, c, aid) == %{1 => :deleted}
      assert_received {:deleted, 1, :abort, _}
    end
  end

  @doc "A size mismatch at verification aborts the staged version (FakeS3 reports another size)."
  def put_size_mismatch(fx, fake) do
    watch_deleted()
    c = H.caller("t-#{id("t")}")
    aid = id("art")
    H.fake_head_size(fake, 999)

    assert {:error, {:commit_failed, %{evidence: :size_mismatch}}} =
             Artifact.put(fx.art, c, aid, H.input("data"))

    H.fake_head_size(fake, nil)
    assert states(fx.art, c, aid) == %{1 => :deleted}
    assert_received {:deleted, 1, :abort, _}
  end

  @doc "staging_expired, access_denied and expired at the commit abort the staged version."
  def put_gate_failures(fx) do
    watch_deleted()
    c = H.caller("t-#{id("t")}")

    # The staging record outlives staging_ttl_ms (60 s) before the commit reads the clock.
    aid = id("art")

    hook =
      once("artifact_staged", fn _, _, _ ->
        TestClock.advance(fx.clock, 120_000)
        :pass
      end)

    assert {:error, :staging_expired} = Artifact.put(hooked(fx.art, hook), c, aid, H.input("late"))
    assert states(fx.art, c, aid) == %{1 => :deleted}
    assert_received {:deleted, 1, :abort, _}

    # A committed head whose terms deny the caller gates the commit of the new version.
    aid = id("art")
    owner = H.caller(c.tenant, principal: "owner")
    access = %{tenant: c.tenant, principals: ["owner"], scopes: :any}
    assert {:ok, %{version: 1}} = Artifact.put(fx.art, owner, aid, H.input("v1", access: access))
    assert {:error, :access_denied} = Artifact.put(fx.art, c, aid, H.input("v2"))
    assert states(fx.art, owner, aid) == %{1 => :committed, 2 => :deleted}

    assert_received {:deleted, 2, :abort, _}

    # A committed head whose access has expired gates the commit with :expired.
    aid = id("art")
    now = GenServer.call(fx.clock, :now)

    assert {:ok, %{version: 1}} =
             Artifact.put(fx.art, c, aid, H.input("v1", access_expires_at_unix_ms: now + 1_000))

    TestClock.advance(fx.clock, 2_000)
    assert {:error, :expired} = Artifact.put(fx.art, c, aid, H.input("v2"))

    assert {:ok, %{record: %{state: :deleted}}} =
             Artifact.status(fx.art, c, %{artifact_id: aid, version: 2})

    assert_received {:deleted, 2, :abort, _}
  end

  @doc "An abort that loses its own CAS is tried again within the bound."
  def put_abort_retry(fx) do
    c = H.caller("t-#{id("t")}")
    aid = id("art")
    flags = make_ref()

    # Every commit append conflicts; the first abort append of each version conflicts once.
    hook = fn stream, _, records ->
      cond do
        "artifact_committed" in kinds(records) ->
          H.append_foreign!(fx.art.store, stream)

        "artifact_deleted" in kinds(records) and not (records |> hd() |> key() |> seen?(flags)) ->
          H.append_foreign!(fx.art.store, stream)

        true ->
          :ok
      end

      :pass
    end

    assert {:error, {:commit_failed, %{expected: _, observed: _}}} =
             Artifact.put(hooked(fx.art, hook), c, aid, H.input("data"))

    assert states(fx.art, c, aid) == %{1 => :deleted, 2 => :deleted, 3 => :deleted}
  end

  # True from the second call for a key on (the first call records it).
  defp seen?(key, flags) do
    seen = Process.get(flags, MapSet.new())
    Process.put(flags, MapSet.put(seen, key))
    MapSet.member?(seen, key)
  end

  @doc "Outcomes after which put/5 keeps the staged version (fx over FakeS3)."
  def put_keeps(fx, fake) do
    c = H.caller("t-#{id("t")}")

    # The commit append's outcome is unknown.
    aid = id("art")

    hook =
      once("artifact_committed", fn _, _, _ ->
        {:reply, {:indeterminate, %{cause: :timeout}}}
      end)

    assert {:error, {:commit_failed, :indeterminate}} =
             Artifact.put(hooked(fx.art, hook), c, aid, H.input("data"))

    assert states(fx.art, c, aid) == %{1 => :staging}

    # The verification read has an unknown outcome.
    aid = id("art")
    hook = once("artifact_staged", fn _, _, _ -> H.fake_fail(fake, :head, 500) && :pass end)

    assert {:error, {:object_store_unknown, _}} =
             Artifact.put(hooked(fx.art, hook), c, aid, H.input("data"))

    H.fake_heal(fake)
    assert states(fx.art, c, aid) == %{1 => :staging}

    # An unknown object put whose object is absent at the commit: it may still land.
    aid = id("art")
    H.fake_fail_once(fake, :put, 500)

    assert {:error, {:commit_failed, %{evidence: :absent}}} =
             Artifact.put(fx.art, c, aid, H.input("data"))

    assert {:ok, %{record: %{state: :staging, upload: :uncertain}}} =
             Artifact.status(fx.art, c, %{artifact_id: aid, version: 1})
  end

  @doc "Staging v1, committed v2 and v3, deleted v4: one call removes all, a repeat is clean."
  def delete_all_versions(fx) do
    watch_deleted()
    c = H.caller("t-#{id("t")}")
    other = H.caller("o-#{id("t")}")
    aid = id("art")

    assert {:ok, %{version: 1}} = Artifact.stage(fx.art, c, aid, H.input("one"))
    assert {:ok, %{version: 2}} = Artifact.put(fx.art, c, aid, H.input("two"))
    assert {:ok, %{version: 3}} = Artifact.put(fx.art, c, aid, H.input("three"))
    assert {:ok, %{version: 4}} = Artifact.put(fx.art, c, aid, H.input("four"))
    assert {:ok, _} = Artifact.delete(fx.art, c, aid, 4)
    assert {:ok, %{version: 1}} = Artifact.put(fx.art, other, aid, H.input("other"))

    {:ok, recs} = Artifact.versions(fx.art, c, aid)
    keys = Enum.map(recs, & &1.object_key)

    assert {:ok, result} = Artifact.delete_all(fx.art, c, aid)
    assert %{deleted: [1, 2, 3], refused: %{}, complete: true} = result
    assert result.object == %{1 => :deleted, 2 => :deleted, 3 => :deleted}
    assert result.cleanup == %{4 => :deleted}
    refute Map.has_key?(result, :interrupted)
    assert_received {:deleted, 1, :abort, :deleted}
    assert_received {:deleted, 2, :delete, :deleted}
    assert_received {:deleted, 3, :delete, :deleted}

    assert states(fx.art, c, aid) == %{1 => :deleted, 2 => :deleted, 3 => :deleted, 4 => :deleted}
    for k <- keys, do: assert(%{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, k))

    # A repeat moves nothing and attempts every deleted version's bytes again.
    assert {:ok, %{deleted: [], object: %{}, refused: %{}, complete: true} = again} =
             Artifact.delete_all(fx.art, c, aid)

    # S3 answers 204 to a DELETE of an absent key, so the object store reports :deleted, not
    # :absent; complete counts both as removed.
    assert again.cleanup == %{1 => :deleted, 2 => :deleted, 3 => :deleted, 4 => :deleted}

    # Another tenant's artifact of the same ID is untouched; an unknown ID is not found.
    assert {:ok, %{state: :committed}} = Artifact.head(fx.art, other, aid)
    assert {:error, :not_found} = Artifact.delete_all(fx.art, c, id("none"))
  end

  @doc "A due version is reaped; a version whose own terms deny the caller is refused."
  def delete_all_due_and_refused(fx) do
    watch_deleted()
    c = H.caller("t-#{id("t")}")
    aid = id("art")
    now = H.epoch()

    assert {:ok, %{version: 1}} =
             Artifact.put(
               fx.art,
               c,
               aid,
               H.input("expiring", access_expires_at_unix_ms: now + 1_000)
             )

    TestClock.advance(fx.clock, 2_000)
    assert {:ok, %{deleted: [1], complete: true}} = Artifact.delete_all(fx.art, c, aid)
    assert_received {:deleted, 1, :reap, :deleted}

    aid = id("art")
    owner = H.caller(c.tenant, principal: "owner")
    access = %{tenant: c.tenant, principals: ["owner"], scopes: :any}

    assert {:ok, %{version: 1}} =
             Artifact.put(fx.art, owner, aid, H.input("private", access: access))

    assert {:ok, %{deleted: [], refused: %{1 => :access_denied}, complete: false}} =
             Artifact.delete_all(fx.art, c, aid)

    assert {:ok, %{state: :committed}} = Artifact.head(fx.art, owner, aid)
  end

  @doc "A refused object delete leaves complete false; the next call retries it (FakeS3)."
  def delete_all_refused_object(fx, fake) do
    c = H.caller("t-#{id("t")}")
    aid = id("art")
    assert {:ok, %{object_key: k}} = Artifact.put(fx.art, c, aid, H.input("data"))
    H.fake_fail(fake, :delete, 403)

    assert {:ok, %{deleted: [1], object: %{1 => :refused}, complete: false}} =
             Artifact.delete_all(fx.art, c, aid)

    assert %{status: :found} = Elzoo.ObjectStore.head(fx.object_store, k)

    # A cleanup delete that is refused again keeps complete false.
    assert {:ok, %{deleted: [], cleanup: %{1 => :refused}, complete: false}} =
             Artifact.delete_all(fx.art, c, aid)

    H.fake_heal(fake)

    assert {:ok, %{deleted: [], cleanup: %{1 => :deleted}, complete: true}} =
             Artifact.delete_all(fx.art, c, aid)

    assert %{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, k)
  end

  @doc "A PUT with an unknown outcome that the store installs late keeps complete false (FakeS3)."
  def delete_all_late_upload(fx, fake) do
    c = H.caller("t-#{id("t")}")
    aid = id("art")
    H.fake_fail_once(fake, :put, 500)

    assert {:ok, %{upload: :uncertain, object_key: k}} =
             Artifact.stage(fx.art, c, aid, H.input("late"))

    # The DELETE finds nothing; the version is unsettled, not erased.
    assert {:ok, %{deleted: [1], unsettled: [1], complete: false}} =
             Artifact.delete_all(fx.art, c, aid)

    # The store installs the delayed PUT afterwards.
    assert %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k, "late")
    assert {:ok, %{unsettled: [1], complete: false}} = Artifact.delete_all(fx.art, c, aid)

    # Once staging_ttl_ms has passed the upload is settled; the repeat's cleanup is final.
    assert %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k, "late")
    TestClock.advance(fx.clock, 120_000)

    assert {:ok, %{deleted: [], cleanup: %{1 => :deleted}, unsettled: [], complete: true}} =
             Artifact.delete_all(fx.art, c, aid)

    assert %{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, k)

    # The TTL point falls during the object deletes: the settled decision uses the one reading
    # taken before the first delete, so the version is still unsettled.
    aid = id("art")
    H.fake_fail_once(fake, :put, 500)
    assert {:ok, %{created_at_unix_ms: created}} = Artifact.stage(fx.art, c, aid, H.input("edge"))
    reads = make_ref()

    edge_clock = fn ->
      n = Process.get(reads, 0) + 1
      Process.put(reads, n)
      # erase's reading and the pass's reading are before the TTL point; any later is after it.
      if n <= 2, do: created, else: created + 600_000
    end

    assert {:ok, %{unsettled: [1], complete: false}} =
             Artifact.delete_all(%{fx.art | clock: edge_clock}, c, aid)

    # A version committed after an unknown PUT is settled: its object was verified present.
    aid = id("art")
    H.fake_fail_once(fake, :put, 500)
    assert {:ok, %{object_key: k2}} = Artifact.stage(fx.art, c, aid, H.input("landed"))
    assert %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k2, "landed")
    assert {:ok, %{state: :committed}} = Artifact.commit(fx.art, c, aid, 1)
    assert {:ok, %{unsettled: [], complete: true}} = Artifact.delete_all(fx.art, c, aid)
  end

  @doc """
  The settled invariant across interleavings (FakeS3): an unknown PUT of v1 that the store
  installs before the first pass's deletes, between two passes, after the call, or never; one
  pass or two (a concurrent stage forces the second); and the clock passing the TTL point at
  each of the call's readings (erase and pass, per pass) or never. complete is true exactly
  when the final pass's reading is past the TTL point, and then no recorded key is left and no
  PUT can still land (a PUT after the call only follows a reading past the TTL point).
  """
  def delete_all_interleavings(fx, fake) do
    c = H.caller("t-#{id("t")}")

    for second <- [false, true],
        late <- [:none, :before, :between, :after],
        late != :between or second,
        jump <- [1, 2, 3, 4, 5] do
      aid = id("art")
      H.fake_fail_once(fake, :put, 500)

      assert {:ok, %{object_key: k, created_at_unix_ms: created}} =
               Artifact.stage(fx.art, c, aid, H.input("v1"))

      reads = make_ref()
      appends = make_ref()

      clock = fn ->
        n = Process.get(reads, 0) + 1
        Process.put(reads, n)
        if n >= jump, do: created + fx.art.staging_ttl_ms, else: created
      end

      {m, _} = inner = fx.art.store

      hook = fn stream, expected, records ->
        if "artifact_deleted" in kinds(records) do
          n = Process.get(appends, 0) + 1
          Process.put(appends, n)
          reply = m.append(inner, stream, expected, records, [])

          if n == 1 and second,
            do: assert({:ok, _} = Artifact.stage(fx.art, c, aid, H.input("v2")))

          if (n == 1 and late == :before) or (n == 2 and late == :between),
            do: assert(%{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k, "v1"))

          {:reply, reply}
        else
          :pass
        end
      end

      art = hooked(%{fx.art | clock: clock}, hook)
      assert {:ok, result} = Artifact.delete_all(art, c, aid)
      final = if second, do: 4, else: 2
      label = inspect({second, late, jump, result})

      # complete exactly when the final pass's reading (call `final`) is past the TTL point.
      assert result.complete == jump <= final, label

      if result.complete do
        {:ok, recs} = Artifact.versions(fx.art, c, aid)

        for r <- recs,
            do:
              assert(
                %{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, r.object_key),
                label
              )
      else
        assert 1 in result.unsettled, label
      end

      if late == :after,
        do: assert(%{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k, "v1"))
    end

    # Probe C: three passes, v2 staged and committed after pass 1's append, v3 staged after
    # pass 2's, and v1's late PUT during pass 3's erase; the readings are 2, 4 and 6.
    for jump <- [6, 7] do
      aid = id("art")
      H.fake_fail_once(fake, :put, 500)

      assert {:ok, %{object_key: k, created_at_unix_ms: created}} =
               Artifact.stage(fx.art, c, aid, H.input("v1"))

      reads = make_ref()
      appends = make_ref()

      clock = fn ->
        n = Process.get(reads, 0) + 1
        Process.put(reads, n)
        if n >= jump, do: created + fx.art.staging_ttl_ms, else: created
      end

      {m, _} = inner = fx.art.store

      hook = fn stream, expected, records ->
        if "artifact_deleted" in kinds(records) do
          n = Process.get(appends, 0) + 1
          Process.put(appends, n)
          reply = m.append(inner, stream, expected, records, [])

          case n do
            1 -> assert {:ok, %{state: :committed}} = Artifact.put(fx.art, c, aid, H.input("v2"))
            2 -> assert {:ok, _} = Artifact.stage(fx.art, c, aid, H.input("v3"))
            3 -> assert %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k, "v1")
            _ -> :ok
          end

          {:reply, reply}
        else
          :pass
        end
      end

      assert {:ok, result} =
               Artifact.delete_all(hooked(%{fx.art | clock: clock}, hook), c, aid)

      label = inspect({:probe_c, jump, result})

      if jump == 6 do
        assert result.complete, label
        {:ok, recs} = Artifact.versions(fx.art, c, aid)

        for r <- recs,
            do:
              assert(
                %{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, r.object_key),
                label
              )
      else
        assert %{complete: false, unsettled: [1]} = result, label
      end
    end
  end

  @doc """
  Probe B: a concurrent stage forces a second pass, the TTL point falls between the passes and
  v1's unknown PUT lands after the first pass's delete; the second pass deletes v1's object
  again after its own reading, so complete true leaves no key.
  """
  def delete_all_probe_b(fx, fake) do
    c = H.caller("t-#{id("t")}")
    aid = id("art")
    H.fake_fail_once(fake, :put, 500)

    assert {:ok, %{object_key: k, created_at_unix_ms: created}} =
             Artifact.stage(fx.art, c, aid, H.input("v1"))

    reads = make_ref()
    appends = make_ref()

    clock = fn ->
      n = Process.get(reads, 0) + 1
      Process.put(reads, n)
      if n >= 3, do: created + fx.art.staging_ttl_ms, else: created
    end

    {m, _} = inner = fx.art.store

    hook = fn stream, expected, records ->
      if "artifact_deleted" in kinds(records) do
        n = Process.get(appends, 0) + 1
        Process.put(appends, n)
        reply = m.append(inner, stream, expected, records, [])
        if n == 1, do: assert({:ok, _} = Artifact.stage(fx.art, c, aid, H.input("v2")))

        if n == 2,
          do: assert(%{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k, "v1"))

        {:reply, reply}
      else
        :pass
      end
    end

    assert {:ok, %{complete: true}} =
             Artifact.delete_all(hooked(%{fx.art | clock: clock}, hook), c, aid)

    assert %{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, k)
  end

  @doc "A version staged after the last deletion append, before the object deletes, is swept too."
  def delete_all_stage_after_last_append(fx) do
    c = H.caller("t-#{id("t")}")
    aid = id("art")
    assert {:ok, %{version: 1}} = Artifact.put(fx.art, c, aid, H.input("one"))
    {m, _} = inner = fx.art.store

    # The deletion append commits, then another caller stages v2 before the object deletes.
    hook =
      once("artifact_deleted", fn stream, expected, records ->
        reply = m.append(inner, stream, expected, records, [])
        assert {:ok, %{version: 2}} = Artifact.stage(fx.art, c, aid, H.input("two"))
        {:reply, reply}
      end)

    assert {:ok, %{deleted: [1, 2], complete: true} = result} =
             Artifact.delete_all(hooked(fx.art, hook), c, aid)

    refute Map.has_key?(result, :interrupted)
    assert states(fx.art, c, aid) == %{1 => :deleted, 2 => :deleted}
    {:ok, recs} = Artifact.versions(fx.art, c, aid)

    for r <- recs,
        do: assert(%{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, r.object_key))

    # A writer that stages after every deletion append exhausts the retries: not complete.
    aid = id("art")
    assert {:ok, %{version: 1}} = Artifact.put(fx.art, c, aid, H.input("one"))

    hook = fn stream, expected, records ->
      if "artifact_deleted" in kinds(records) do
        reply = m.append(inner, stream, expected, records, [])
        assert {:ok, _} = Artifact.stage(fx.art, c, aid, H.input("more"))
        {:reply, reply}
      else
        :pass
      end
    end

    assert {:ok, %{complete: false, interrupted: {:commit_failed, %{expected: _, observed: _}}}} =
             Artifact.delete_all(hooked(fx.art, hook), c, aid)
  end

  @doc "Conflicts: a stage between load and append is included; conflicts on every try interrupt."
  def delete_all_conflicts(fx) do
    c = H.caller("t-#{id("t")}")
    aid = id("art")
    assert {:ok, %{version: 1}} = Artifact.put(fx.art, c, aid, H.input("one"))

    hook =
      once("artifact_deleted", fn _, _, _ ->
        assert {:ok, %{version: 2}} = Artifact.stage(fx.art, c, aid, H.input("two"))
        :pass
      end)

    assert {:ok, %{deleted: [1, 2], complete: true}} =
             Artifact.delete_all(hooked(fx.art, hook), c, aid)

    aid = id("art")
    assert {:ok, %{version: 1}} = Artifact.put(fx.art, c, aid, H.input("one"))
    tries = make_ref()

    hook = fn stream, _, records ->
      if "artifact_deleted" in kinds(records) do
        Process.put(tries, (Process.get(tries) || 0) + 1)
        H.append_foreign!(fx.art.store, stream)
      end

      :pass
    end

    assert {:ok, %{deleted: [], complete: false, interrupted: {:commit_failed, %{expected: _}}}} =
             Artifact.delete_all(hooked(fx.art, hook), c, aid)

    assert Process.get(tries) == 3
    assert states(fx.art, c, aid) == %{1 => :committed}
  end

  @doc "More versions than max_batch_size (4) are moved in several CAS batches."
  def delete_all_batches(fx) do
    c = H.caller("t-#{id("t")}")
    aid = id("art")

    for n <- 1..6,
        do: assert({:ok, %{version: ^n}} = Artifact.put(fx.art, c, aid, H.input("v#{n}")))

    batches = make_ref()

    hook = fn _, _, records ->
      if "artifact_deleted" in kinds(records),
        do: Process.put(batches, [length(records) | Process.get(batches, [])])

      :pass
    end

    assert {:ok, %{deleted: [1, 2, 3, 4, 5, 6], complete: true}} =
             Artifact.delete_all(hooked(fx.art, hook), c, aid)

    assert Process.get(batches) == [2, 4]
  end
end
