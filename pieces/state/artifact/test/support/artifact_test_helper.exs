# SPDX-License-Identifier: Apache-2.0

# integration/sql test support in the repository and in a copied consumer.
[
  Path.expand(
    "../../../../integration/sql/test/support/durable_log_postgres_test_helper.exs",
    __DIR__
  ),
  Path.expand("../support/durable_log_postgres_test_helper.exs", __DIR__)
]
|> Enum.find(&File.exists?/1)
|> case do
  nil -> raise "integration/sql test support not found: state/artifact depends on integration/sql"
  path -> Code.require_file(path)
end

# Postgrex caches types by server and types module. Isolate the quote-on bootstrap.
Postgrex.Types.define(Elzoo.Artifact.QuoteOnTypes, [], [])

defmodule Elzoo.Artifact.QuoteOnRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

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
  alias Elzoo.DurableLog.{Memory, Postgres, PostgresHarness}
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
    # The Store's own module (Memory or PostgreSQL): both take the store and the checkpoint.
    {:committed, _} = elem(store, 0).put_checkpoint(store, c)
    {c, replay}
  end

  @doc "Retain the stream's prefix through `through` (checkpoint anchor required; Memory or PostgreSQL)."
  def retain!(store, stream, through) do
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [stream])

    {:committed, ^through} =
      elem(store, 0).retain(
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

    actual = database_name!(repo)

    if actual != parsed,
      do: raise("effective database differs from the configured one: fail closed")

    if expect && expect != actual,
      do: raise("effective database differs from the expectation: fail closed")

    :ok
  end

  defp database_name!(repo) do
    result =
      try do
        SQL.query(repo, "SELECT current_database()", [], timeout: 2_000, log: false)
      rescue
        exception -> {:raised, exception}
      end

    case result do
      {:ok, %{rows: [[name]]}} -> name
      {:raised, exception} -> raise PostgresHarness.failure_message(exception)
      error -> raise PostgresHarness.failure_message(error)
    end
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

  @request_timeout_ms 30_000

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

    spawn_link(fn -> accept_loop(listen, fake) end)

    {:ok, Map.merge(state, %{listen: listen, port: port})}
  end

  @impl true
  def terminate(_reason, %{listen: listen}), do: :gen_tcp.close(listen)

  defp accept_loop(listen, fake) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        spawn(fn -> serve(socket, fake) end)
        |> then(&:gen_tcp.controlling_process(socket, &1))

        accept_loop(listen, fake)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        exit({:fake_s3_accept_failed, reason})
    end
  end

  defp serve(socket, fake) do
    case read_request(socket) do
      {:ok, request} ->
        response = GenServer.call(fake, {:request, request}, @request_timeout_ms)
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

    query = target |> URI.parse() |> Map.get(:query)
    headers = if query, do: Map.put(headers, :query, URI.decode_query(query)), else: headers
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

  defp dispatch(
         state,
         "get",
         "",
         %{query: %{"list-type" => "2", "prefix" => prefix} = query},
         _body
       ) do
    limit = String.to_integer(query["max-keys"])
    after_key = Map.get(query, "continuation-token", "")

    keys =
      state.objects
      |> Map.keys()
      |> Enum.filter(&(&1 > after_key and String.starts_with?(&1, prefix)))
      |> Enum.sort()

    {page, rest} = Enum.split(keys, limit)
    contents = Enum.map_join(page, &("<Contents><Key>" <> xml_text(&1) <> "</Key></Contents>"))

    token =
      if rest == [],
        do: "",
        else: "<NextContinuationToken>" <> xml_text(List.last(page)) <> "</NextContinuationToken>"

    body =
      "<ListBucketResult><IsTruncated>#{rest != []}</IsTruncated>" <>
        contents <> token <> "</ListBucketResult>"

    {Elzoo.Artifact.TestHelper.response(200, [{"content-type", "application/xml"}], body), state}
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

  defp xml_text(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end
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

  def latest_checkpoint({_, %{inner: inner}}, stream, version),
    do: Store.read(inner, :latest_checkpoint, [stream, version])

  def read_checkpoint({_, %{inner: inner}}, stream, sequence, version),
    do: Store.read(inner, :read_checkpoint, [stream, sequence, version])

  def read({_, %{inner: inner, stream: target}}, stream, from, limit) do
    if stream == target, do: Elzoo.Artifact.TestHelper.append_foreign!(inner, stream)
    Store.read(inner, :read, [stream, from, limit])
  end
end

# A Store of the test that wraps a ready Store and lets a hook of the test see
# each append first (ELZ-487). The hook gives `:pass` or `{:reply, reply}`; the
# reply is the raw Store reply and nothing is written then. The hook runs in
# the caller's process, so it may call the Piece over the unwrapped Store.
# ELZ-520: forwards every call to the inner Store and tells `pid` each `head` read and each
# `read` of rows by stream, with the number of rows read: `{:store, :head, stream}` and
# `{:store, :read, stream, rows}`.
defmodule Elzoo.Artifact.CountingStore do
  def wrap({_, inner_opts} = inner, pid, hook \\ fn _, _ -> :pass end),
    do:
      {__MODULE__,
       inner_opts |> Map.new() |> Map.merge(%{inner: inner, counter: pid, intercept: hook})}

  def capabilities({_, opts}), do: call(opts, :capabilities, [])

  def head({_, opts}, stream) do
    send(opts.counter, {:store, :head, stream})
    call(opts, :head, [stream])
  end

  def read({_, opts}, stream, from, limit) do
    reply = call(opts, :read, [stream, from, limit])
    rows = with {:ok, rows, _} <- reply, do: length(rows), else: (_ -> 0)
    send(opts.counter, {:store, :read, stream, rows})
    reply
  end

  def latest_checkpoint({_, opts}, stream, version) do
    send(opts.counter, {:store, :latest_checkpoint, stream})
    call(opts, :latest_checkpoint, [stream, version])
  end

  def read_checkpoint({_, opts}, stream, sequence, version) do
    send(opts.counter, {:store, :read_checkpoint, stream})
    call(opts, :read_checkpoint, [stream, sequence, version])
  end

  def put_checkpoint({_, opts}, checkpoint) do
    case call(opts, :put_checkpoint, [checkpoint]) do
      {:committed, _} = committed ->
        send(opts.counter, {:checkpoint_write, checkpoint})
        committed

      other ->
        other
    end
  end

  def retain({_, opts}, stream, expected, through, nonce),
    do: call(opts, :retain, [stream, expected, through, nonce])

  def read_at({_, opts}, stream, seq), do: call(opts, :read_at, [stream, seq])

  def read_maintenance({_, opts}, stream, op),
    do: call(opts, :read_maintenance, [stream, op])

  def append({_, opts}, stream, expected, records, items),
    do: call(opts, :append, [stream, expected, records, items])

  defp call(%{inner: {module, _} = inner, intercept: intercept}, op, args) do
    case intercept.(op, args) do
      :pass -> apply(module, op, [inner | args])
      {:reply, reply} -> reply
    end
  end
end

defmodule Elzoo.Artifact.TestStore do
  def wrap({_, inner_opts} = inner, hook, head_hook \\ nil, read_hook \\ nil),
    do:
      {__MODULE__,
       inner_opts
       |> Map.new()
       |> Map.merge(%{inner: inner, hook: hook, head_hook: head_hook, read_hook: read_hook})}

  def capabilities({_, %{inner: {m, _} = i}}), do: m.capabilities(i)

  # ELZ-491: an optional head hook sees the stream of each head read first.
  def head({_, %{inner: {m, _} = i} = opts}, stream) do
    if hook = Map.get(opts, :head_hook), do: hook.(stream)
    m.head(i, stream)
  end

  # ELZ-491: an optional read hook sees the stream of each rows read first.
  def read({_, %{inner: {m, _} = i} = opts}, stream, from, limit) do
    if hook = Map.get(opts, :read_hook), do: hook.(stream)
    m.read(i, stream, from, limit)
  end

  def latest_checkpoint({_, %{inner: {m, _} = i}}, stream, version),
    do: m.latest_checkpoint(i, stream, version)

  def read_checkpoint({_, %{inner: {m, _} = i}}, stream, sequence, version),
    do: m.read_checkpoint(i, stream, sequence, version)

  def put_checkpoint({_, %{inner: {m, _} = i}}, checkpoint),
    do: m.put_checkpoint(i, checkpoint)

  def retain({_, %{inner: {m, _} = i}}, stream, expected, through, nonce),
    do: m.retain(i, stream, expected, through, nonce)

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

  def hooked(art, hook, head_hook \\ nil, read_hook \\ nil),
    do: %{art | store: TestStore.wrap(art.store, hook, head_hook, read_hook)}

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

  # ELZ-491: a version staged by this revision and never committed is unsettled until
  # created_at_unix_ms + staging_ttl_ms; a delete_all that must finish runs past that point.
  def later(art), do: %{art | clock: fn -> art.clock.() + art.staging_ttl_ms end}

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

      # ELZ-491 puts the object after the staging record: the staging append arms the tamper
      # and the next head read (the commit's load, after the object put) runs it.
      armed = make_ref()

      hook = fn _, _, records ->
        if "artifact_staged" in kinds(records), do: Process.put(armed, key(hd(records)))
        :pass
      end

      head_hook = fn stream ->
        if String.starts_with?(stream, "artifact/") do
          case Process.delete(armed) do
            nil -> :ok
            k -> assert %{status: :committed} = tamper.(k)
          end
        end
      end

      assert {:error, {:commit_failed, %{evidence: ^evidence}}} =
               Artifact.put(hooked(fx.art, hook, head_hook), c, aid, H.input("data"))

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

    assert {:ok, result} = Artifact.delete_all(later(fx.art), c, aid)
    assert %{deleted: [1, 2, 3], refused: %{}, complete: true} = result
    assert result.object == %{1 => :deleted, 2 => :deleted, 3 => :deleted}
    assert result.cleanup == %{4 => :deleted}
    refute Map.has_key?(result, :interrupted)
    assert_received {:deleted, 1, :abort, :deleted}
    assert_received {:deleted, 2, :delete, :deleted}
    assert_received {:deleted, 3, :delete, :deleted}

    assert states(fx.art, c, aid) == %{1 => :deleted, 2 => :deleted, 3 => :deleted, 4 => :deleted}
    for k <- keys, do: assert(%{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, k))

    # All four deletes were confirmed; a repeat moves nothing and skips their keys.
    assert {:ok, %{deleted: [], object: %{}, refused: %{}, complete: true} = again} =
             Artifact.delete_all(later(fx.art), c, aid)

    # S3 answers 204 to a DELETE of an absent key, so the object store reports :deleted, not
    # :absent; complete counts both as removed.
    assert result.confirmed == [1, 2, 3, 4]
    assert again.cleanup == %{}
    assert again.confirmed == []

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
    deletes = fn -> Enum.count(H.fake_requests(fake), &match?({"delete", _}, &1)) end
    before = deletes.()

    edge_clock = fn ->
      n = Process.get(reads, 0) + 1
      Process.put(reads, n)
      # The pass's reading (the second) comes before any object delete of the call.
      if n == 2, do: Process.put({reads, :deletes}, deletes.())
      # erase's reading and the pass's reading are before the TTL point; any later is after it.
      if n <= 2, do: created, else: created + 600_000
    end

    assert {:ok, %{unsettled: [1], complete: false}} =
             Artifact.delete_all(%{fx.art | clock: edge_clock}, c, aid)

    assert Process.get({reads, :deletes}) == before
    assert deletes.() > before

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
        assert %{complete: false} = result, label
        # ELZ-491: v3, staged in this call and never committed, is unsettled as well.
        assert result.unsettled == [1, 3], label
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
             Artifact.delete_all(hooked(later(fx.art), hook), c, aid)

    refute Map.has_key?(result, :interrupted)
    assert result.unsettled == []
    assert states(fx.art, c, aid) == %{1 => :deleted, 2 => :deleted}
    {:ok, recs} = Artifact.versions(fx.art, c, aid)

    for r <- recs,
        do: assert(%{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, r.object_key))

    # The same within staging_ttl_ms: v2, staged during the call and never committed, is
    # unsettled (ELZ-491); v1 was committed and is settled.
    aid = id("art")
    assert {:ok, %{version: 1}} = Artifact.put(fx.art, c, aid, H.input("one"))

    hook =
      once("artifact_deleted", fn stream, expected, records ->
        reply = m.append(inner, stream, expected, records, [])
        assert {:ok, %{version: 2}} = Artifact.stage(fx.art, c, aid, H.input("two"))
        {:reply, reply}
      end)

    assert {:ok, %{deleted: [1, 2], unsettled: [2], complete: false}} =
             Artifact.delete_all(hooked(fx.art, hook), c, aid)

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
             Artifact.delete_all(hooked(later(fx.art), hook), c, aid)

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

defmodule Elzoo.Artifact.IndexTreeHistory do
  @moduledoc false
  alias Elzoo.Artifact
  alias Elzoo.Artifact.{CheckpointScenarios, CheckpointTree, CountingStore, Record}
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.DurableLog.Store
  alias Elzoo.ObjectStore
  import ExUnit.Assertions, only: [flunk: 1]

  @core [:a, :compact, :edge]
  @base @core ++ [:b, :stage, :inside, :reopen]
  @directed [
    [:a, :b, :compact, :tail, :edge, :reopen],
    [:b, :a, :compact, :tail, :compact, :inside, :edge],
    [:threshold, :edge, :tail, :edge, :reopen],
    [:threshold, :refuse_member, :edge, :reopen],
    [:threshold, :kill_between, :reopen, :edge],
    [:a, :b, :compact, :tail, :kill_between, :edge],
    [:a, :append_before_retain, :reopen, :edge],
    [:a, :b, :compact, :tail, :missing_member, :edge],
    [:a, :b, :compact, :tail, :contradiction, :edge],
    [:a, :b, :compact, :tail, :edge, :compact, :reopen],
    [:threshold_minus_one, :stage, :edge, :reopen]
  ]
  def run(adapter, fx, file) do
    seed = String.to_integer(System.get_env("ELZOO_INDEX_TREE_SEED", "618"))
    :rand.seed(:exsss, {618, seed, 1})
    alphabet = if adapter == :memory, do: @base, else: @core
    pairs = for a <- alphabet, b <- alphabet, do: [a, b]

    triples =
      if adapter == :memory, do: for(a <- @core, b <- @core, c <- @core, do: [a, b, c]), else: []

    soak? = System.get_env("ELZOO_INDEX_TREE_SOAK") == "1"

    {count, depth} =
      case {adapter, soak?} do
        {:memory, true} -> {14, 10}
        {:sql, false} -> {0, 5}
        {:sql, true} -> {4, 5}
        _ -> {6, 5}
      end

    directed = if adapter == :memory, do: @directed ++ [[:repair_limit]], else: @directed

    histories =
      case System.get_env("ELZOO_INDEX_TREE_REPLAY") do
        nil ->
          random =
            for _ <- List.duplicate(:run, count), do: for(_ <- 1..depth, do: Enum.random(@base))

          Enum.map(alphabet, &[&1]) ++ pairs ++ triples ++ directed ++ random

        replay ->
          allowed = @base ++ List.flatten(directed)

          [
            Enum.map(String.split(replay, ",", trim: true), fn name ->
              Enum.find(allowed, &(Atom.to_string(&1) == name)) ||
                flunk("unknown index command #{name}")
            end)
          ]
      end

    start = System.monotonic_time(:millisecond)

    Enum.each(histories, fn trace ->
      case trial(fx, trace) do
        :ok ->
          :ok

        {:failure, tag, _, _} ->
          minimal = shrink(fx, trace, tag)
          {:failure, ^tag, wanted, observed} = trial(fx, minimal)

          flunk(
            "seed=#{seed} invariant=#{inspect(tag)} minimal=#{inspect(minimal)} expected=#{inspect(wanted, limit: 8)} observed=#{inspect(observed, limit: 8)}\nELZOO_INDEX_TREE_SEED=#{seed} ELZOO_INDEX_TREE_REPLAY=#{Enum.join(minimal, ",")} mix test --only index_tree_#{adapter}_history #{file}"
          )
      end
    end)

    IO.puts(
      "ELZOO index_tree #{adapter} histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
    )
  end

  defp shrink(fx, trace, tag) do
    shorter =
      Enum.find_value(Enum.with_index(trace), fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failure, ^tag, _, _}, trial(fx, candidate)), do: candidate
      end)

    if shorter, do: shrink(fx, shorter, tag), else: trace
  end

  defp expect(_, same, same), do: :ok
  defp expect(tag, wanted, actual), do: throw({:failure, tag, wanted, actual})

  defp trial(fx, trace) do
    tenant = "tree-" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)

    ctx =
      Map.merge(fx, %{
        c: H.caller(tenant),
        stream: Record.index_stream(tenant),
        scope: %{tenant: tenant, artifact_id: nil},
        prefix: "artifacts/" <> tenant <> "/"
      })

    ctx = %{ctx | art: open(ctx)}
    model = %{raw: [], low: 0, roots: %{}, stages: 0, witnesses: %{}}

    try do
      # Give every small fixture ID a real committed head while leaving the
      # best-effort tenant index empty. Its later rows come from the history.
      no_index =
        wrapped(ctx, fn
          :append, [s, _, _, _] when s == ctx.stream -> {:reply, {:rejected, :record_too_large}}
          _, _ -> :pass
        end)

      for id <- ["a", "b", "c"] do
        {:ok, %{version: 1, object_key: key}} = Artifact.put(no_index, ctx.c, id, H.input(id))
        %{status: :found, body: ^id} = ObjectStore.get(ctx.object_store, key)
      end

      model = observe(ctx, model)

      Enum.reduce(trace, {ctx, model}, fn event, {ctx, m} ->
        {next_ctx, next} = step(event, ctx, m)
        {next_ctx, observe(next_ctx, next)}
      end)

      :ok
    rescue
      e ->
        [{mod, fun, _, _} | _] = __STACKTRACE__
        {:failure, {:exception, mod, fun, e.__struct__}, :returned, :raised}
    catch
      {:failure, _, _, _} = f -> f
    after
      %{status: :listed, keys: keys} =
        ObjectStore.list(ctx.object_store, ctx.prefix, page_size: 1000)

      Enum.each(keys, &ObjectStore.delete(ctx.object_store, &1))
    end
  end

  defp open(ctx) do
    {:ok, art} =
      Artifact.new(
        store: ctx.store,
        object_store: ctx.object_store,
        clock: {:manual, ctx.clock},
        checkpoint_rows: 16,
        checkpoint_chunk_records: 8,
        checkpoint_fanout: 4
      )

    art
  end

  defp wrapped(ctx, hook), do: %{ctx.art | store: CountingStore.wrap(ctx.store, self(), hook)}
  defp rev(m), do: length(m.raw)
  defp seed(m), do: max(m.roots[{:position, :anchor}] || 0, m.roots[{:position, :incremental}] || 0)
  defp family(m), do: if(seed(m) == 0, do: :anchor, else: :incremental)
  defp key(kind, family), do: CheckpointTree.root_version(kind, family)
  defp root(m, kind, family), do: put_in(m, [:roots, {kind, family}], rev(m))
  defp publish(m, family), do: m |> root(:membership, family) |> root(:position, family)

  defp retained(m) do
    n = rev(m)
    %{m | low: n, roots: Map.reject(m.roots, fn {_, seq} -> seq < n end)}
  end

  defp ids_at(m, n), do: m.raw |> Enum.take(n) |> Enum.uniq()
  defp offset(_m, :inside), do: 0
  defp offset(m, :edge), do: max(0, length(ids_at(m, seed(m))) - 1)
  defp page_size(:inside), do: 1
  defp page_size(:edge), do: 2

  defp page(ctx, art, m, offset, limit) do
    ids = Enum.uniq(m.raw)
    want = Enum.slice(ids, offset, limit)
    next = if offset + limit < length(ids), do: offset + limit

    actual =
      case Artifact.list(art, ctx.c, limit, offset) do
        {:ok, %{entries: entries, cursor: cursor}} ->
          {Enum.map(entries, fn e -> {e.artifact_id, e.head.artifact_id, e.head.version} end),
           cursor}

        other ->
          other
      end

    expect(:first_seen_page, {Enum.map(want, &{&1, &1, 1}), next}, actual)
  end

  defp append_ids(store, stream, ids) do
    specs =
      Enum.map(ids, &{Record.index_kind(), Record.version(), Record.index_payload(&1, H.epoch())})

    CheckpointScenarios.append_specs(store, stream, specs)
  end

  defp append(ctx, m, ids) do
    append_ids(ctx.store, ctx.stream, ids)
    %{m | raw: m.raw ++ ids}
  end

  defp step(:reopen, ctx, m), do: {%{ctx | art: open(ctx)}, m}
  defp step(e, ctx, m) when e in [:a, :b], do: {ctx, append(ctx, m, [Atom.to_string(e)])}

  defp step(e, ctx, m) when e in [:threshold, :threshold_minus_one, :tail] do
    n = if e == :threshold_minus_one, do: 15, else: 16
    count = max(0, n - (rev(m) - seed(m)))

    ids =
      case {e, count} do
        {_, 0} -> []
        {:tail, _} -> List.duplicate("b", count - 1) ++ ["c"]
        _ -> Enum.take(Stream.cycle(["a", "b"]), count)
      end

    {ctx, append(ctx, m, ids)}
  end

  defp step(:stage, ctx, m) do
    {:ok, rec} = Artifact.stage(ctx.art, ctx.c, "a", H.input("next"))
    expect(:stage_version, m.stages + 2, rec.version)
    expect(:stage_bytes, "next", Map.get(ObjectStore.get(ctx.object_store, rec.object_key), :body))
    next = %{m | raw: m.raw ++ ["a"], stages: m.stages + 1}
    {ctx, if(rev(next) - seed(m) >= 16, do: publish(next, family(m)), else: next)}
  end

  defp step(e, ctx, m) when e in [:inside, :edge] do
    start = offset(m, e)
    limit = page_size(e)
    page(ctx, ctx.art, m, start, limit)
    inside = start + limit < length(ids_at(m, seed(m)))
    next = if not inside and rev(m) - seed(m) >= 16, do: publish(m, family(m)), else: m
    {ctx, next}
  end

  defp step(:compact, ctx, m) do
    expect(:compaction, success(ctx, rev(m)), Artifact.compact_index(ctx.art, ctx.c))
    {ctx, if(rev(m) == 0, do: m, else: retained(publish(m, :anchor)))}
  end

  defp step(:append_before_retain, ctx, m) do
    if rev(m) > m.low do
      owner = self()
      ref = make_ref()
      {mod, _} = ctx.store

      probe = fn
        :retain, [s, expected, through, nonce] when s == ctx.stream ->
          anchors =
            for kind <- [:membership, :position] do
              tree = root_tree(ctx, kind, :anchor)
              tree && tree.sequence
            end

          Task.async(fn -> append_ids(ctx.store, s, ["c"]) end) |> Task.await()
          {:ok, head} = Store.read(ctx.store, :head, [s])
          send(owner, {ref, {anchors, expected, through, head.revision}})
          {:reply, mod.retain(ctx.store, s, expected, through, nonce)}

        _, _ ->
          :pass
      end

      result = Artifact.compact_index(wrapped(ctx, probe), ctx.c)
      expect(:retention_sample, {[rev(m), rev(m)], m.low, rev(m), rev(m) + 1}, receive_ref(ref))
      expect(:retained_through_sample, success(ctx, rev(m)), result)
      next = retained(publish(m, :anchor))
      {ctx, %{next | raw: m.raw ++ ["c"]}}
    else
      {ctx, m}
    end
  end

  defp step(:refuse_member, ctx, m) do
    if rev(m) - seed(m) >= 16 do
      owner = self()
      ref = make_ref()
      target = key(:membership, family(m))

      hook = fn
        :put_checkpoint, [%{stream: s, fold_version: ^target, sequence: n}] when s == ctx.stream ->
          send(owner, {ref, n})
          {:reply, {:rejected, :checkpoint_too_large}}

        _, _ ->
          :pass
      end

      page(ctx, wrapped(ctx, hook), m, offset(m, :edge), 2)
      expect(:member_refused, rev(m), receive_ref(ref))
    end

    {ctx, m}
  end

  defp step(:kill_between, ctx, m) do
    if rev(m) - seed(m) >= 16 do
      f = family(m)
      target = key(:position, f)
      owner = self()
      ref = make_ref()

      hook = fn
        :put_checkpoint, [%{stream: s, fold_version: ^target, sequence: n}] when s == ctx.stream ->
          send(owner, {ref, n})

          receive do
            {^ref, :release} -> :pass
          after
            10_000 -> exit(:release_timeout)
          end

        _, _ ->
          :pass
      end

      art = wrapped(ctx, hook)
      {pid, monitor} = spawn_monitor(fn -> Artifact.list(art, ctx.c, 2, offset(m, :edge)) end)

      try do
        expect(:pending_position, rev(m), receive_ref(ref))
        next = root(m, :membership, f)
        observe(ctx, next)
        Process.exit(pid, :kill)

        reason =
          receive do
            {:DOWN, ^monitor, :process, ^pid, r} -> r
          after
            4000 -> :timeout
          end

        expect(:caller_killed, :killed, reason)
        {ctx, next}
      after
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
      end
    else
      {ctx, m}
    end
  end

  defp step(mode, ctx, m) when mode in [:missing_member, :contradiction] do
    n = seed(m)

    if n > 0 and m.roots[{:position, :anchor}] == n and List.last(ids_at(m, n)) == "b" and
         rev(m) - n >= 16 do
      mem = root_tree(ctx, :membership, :anchor)
      ref = make_ref()
      owner = self()

      hook =
        case mode do
          :missing_member ->
            leaf = hd(mem.children).entry
            child = CheckpointTree.child_version(:membership, leaf.index)

            fn
              :read_checkpoint, [s, seq, ^child] when s == ctx.stream and seq == leaf.sequence ->
                send(owner, {ref, :visited})
                {:reply, {:ok, :absent}}

              _, _ ->
                :pass
            end

          :contradiction ->
            substitute = alternative_membership(ctx, mem, ids_at(m, n))

            fn
              :read_checkpoint, [s, ^n, v] when s == ctx.stream and is_map_key(substitute, v) ->
                send(owner, {ref, :visited})
                {:reply, {:ok, Map.fetch!(substitute, v)}}

              _, _ ->
                :pass
            end
        end

      broken = wrapped(ctx, hook)

      if mode == :contradiction do
        {:ok, h} = Store.read(ctx.store, :head, [ctx.stream])

        {:ok, cp} =
          Store.read(broken.store, :read_checkpoint, [ctx.stream, n, key(:membership, :anchor)])

        {:ok, t} = CheckpointTree.load(broken.store, ctx.stream, ctx.scope, :membership, cp, h)

        expect(
          :membership_fault_premise,
          {length(ids_at(m, n)), false, true},
          {t.node.count, "b" in t.values, "other" in t.values}
        )

        messages(ref)
      end

      page(ctx, broken, m, offset(m, :edge), 2)
      expect({:repair_path, mode}, true, :visited in messages(ref))
      {ctx, publish(m, :anchor)}
    else
      {ctx, m}
    end
  end

  defp step(:repair_limit, ctx, m) do
    c = H.caller(ctx.c.tenant <> "-limit")
    s = Record.index_stream(c.tenant)
    large = %{ctx.art | checkpoint_chunk_records: 1, checkpoint_fanout: 2}
    size = 1026
    append_ids(ctx.store, s, Enum.map(1..size, &"row-#{&1}"))
    expect(:large_seed, {:ok, %{entries: [], cursor: 1}}, Artifact.list(large, c, 1, nil))
    append_ids(ctx.store, s, List.duplicate("row-1", 16))
    {:ok, before} = Store.read(ctx.store, :head, [s])
    member = key(:membership, :anchor)
    pos = key(:position, :incremental)
    pend = key(:membership, :incremental)
    position_anchor = key(:position, :anchor)
    ref = make_ref()
    owner = self()

    hook = fn
      :read_checkpoint, [^s, ^size, ^member] ->
        send(owner, {ref, :failed_member})
        {:reply, {:ok, :absent}}

      :read_checkpoint, [^s, _, v] when v > pos and v < pend and v != position_anchor ->
        send(owner, {ref, :position_child})
        :pass

      :read, [^s, from, _] ->
        send(owner, {ref, {:rows, from}})
        :pass

      :put_checkpoint, [%{stream: ^s}] ->
        send(owner, {ref, :write})
        :pass

      _, _ ->
        :pass
    end

    result = Artifact.list(%{large | store: CountingStore.wrap(ctx.store, owner, hook)}, c, 1, size)
    observed = messages(ref)
    expect(:repair_refusal, {:error, :index_repair_limit}, result)
    expect(:repair_child_count, 2048, Enum.count(observed, &(&1 == :position_child)))
    expect(:repair_fault_seen, 1, Enum.count(observed, &(&1 == :failed_member)))

    expect(
      :no_replay_or_write,
      [{:rows, size}],
      Enum.reject(observed, &(&1 in [:position_child, :failed_member]))
    )

    expect(:large_journal_preserved, {:ok, before}, Store.read(ctx.store, :head, [s]))
    reopened = %{open(ctx) | checkpoint_chunk_records: 1, checkpoint_fanout: 2}
    expect(:healthy_retry, {:ok, %{entries: [], cursor: nil}}, Artifact.list(reopened, c, 1, size))
    expect(:retry_preserves_journal, {:ok, before}, Store.read(ctx.store, :head, [s]))
    {tail, unchanged} = H.stream_rows(ctx.store, s, size + 16)
    expected = Enum.map(1..size, &"row-#{&1}") ++ List.duplicate("row-1", 16)

    expect(
      :retry_preserves_ids,
      expected,
      Enum.map(tail, &Jason.decode!(&1.payload)["artifact_id"])
    )

    expect(:retry_floor_and_head, {0, size + 16}, {unchanged.low_water, unchanged.revision})
    {ctx, m}
  end

  # Build a checksum-valid membership tree with a different set of the same
  # cardinality. Its writes go only into this test process's capture. The
  # public reader sees the substituted root and children at the old sequence.
  defp alternative_membership(ctx, mem, ids) do
    owner = self()
    ref = make_ref()

    art =
      wrapped(ctx, fn
        :put_checkpoint, [cp] ->
          send(owner, {ref, cp})
          {:reply, {:committed, cp.sequence}}

        _, _ ->
          :pass
      end)

    different = Enum.map(ids, fn id -> if id == "b", do: "other", else: id end)
    items = CheckpointTree.membership_items(different)

    {:ok, :written, _, _} =
      CheckpointTree.write(
        art,
        ctx.stream,
        ctx.scope,
        :membership,
        mem.sequence,
        mem.witness,
        items,
        nil,
        items
      )

    Map.new(messages(ref), &{&1.fold_version, &1})
  end

  defp success(ctx, n), do: {:ok, %{stream: ctx.stream, revision: n, retained_through: n}}

  defp receive_ref(ref) do
    receive do
      {^ref, value} -> value
    after
      4000 -> :timeout
    end
  end

  defp messages(ref) do
    receive do
      {^ref, v} -> [v | messages(ref)]
    after
      0 -> []
    end
  end

  defp root_tree(ctx, kind, f) do
    {:ok, h} = Store.read(ctx.store, :head, [ctx.stream])

    case Store.read(ctx.store, :latest_checkpoint, [ctx.stream, key(kind, f)]) do
      {:ok, :none} ->
        nil

      {:ok, cp} ->
        {:ok, tree} = CheckpointTree.load(ctx.store, ctx.stream, ctx.scope, kind, cp, h)
        tree
    end
  end

  defp observe(ctx, m) do
    {rows, h} = H.stream_rows(ctx.store, ctx.stream)
    expect(:journal_floor, {rev(m), m.low}, {h.revision, h.low_water})

    actual =
      Enum.map(rows, fn r -> {r.sequence, r.kind, Jason.decode!(r.payload)["artifact_id"]} end)

    tail =
      m.raw
      |> Enum.drop(m.low)
      |> Enum.with_index(m.low + 1)
      |> Enum.map(fn {id, i} -> {i, "artifact_index", id} end)

    expect(:unpruned_tail, tail, actual)
    # Sample each row while it still exists. A successful retention may
    # remove the anchor's own journal row from both providers.
    witnesses =
      Enum.reduce(rows, m.witnesses, fn row, seen ->
        expect(:immutable_row_digest, Map.get(seen, row.sequence, row.digest), row.digest)
        Map.put_new(seen, row.sequence, row.digest)
      end)

    for kind <- [:membership, :position], f <- [:anchor, :incremental] do
      seq = m.roots[{kind, f}]
      tree = root_tree(ctx, kind, f)
      expect({:root_sequence, kind, f}, seq, tree && tree.sequence)

      if seq do
        values = ids_at(m, seq)
        expected = if kind == :membership, do: Enum.sort(values), else: values
        found = if kind == :membership, do: Enum.sort(tree.values), else: tree.values
        expect({:root_values, kind}, expected, found)
        expect(:root_cardinality, length(values), tree.node.count)
        expect(:root_witness, Map.fetch!(witnesses, seq), tree.witness)
      end
    end

    readonly = %{ctx.art | checkpoint_rows: :never}
    page(ctx, readonly, m, 0, 1)
    page(ctx, readonly, m, offset(m, :edge), 2)
    page(ctx, readonly, m, 0, 3)
    %{m | witnesses: witnesses}
  end
end

defmodule Elzoo.Artifact.RecordFirstScenarios do
  @moduledoc """
  ELZ-491 scenarios: the staging record is appended before the object put, so
  every key that the Piece writes is named by a record; `sweep_unrecorded/4`
  removes objects that earlier revisions left with no record. `fx` is
  `%{art, store, clock, object_store}`; `fake` the FakeS3 pid where needed.
  """
  import ExUnit.Assertions
  alias Elzoo.Artifact
  alias Elzoo.Artifact.{DeleteAllScenarios, Record, TestClock}
  alias Elzoo.Artifact.TestHelper, as: H

  # Random, not System.unique_integer: the S3 test server keeps objects across test runs, and
  # these scenarios list the artifact's whole prefix.
  defp id(prefix), do: "#{prefix}-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
  defp kinds(records), do: Enum.map(records, & &1.kind)

  defp hooked(art, hook, head_hook \\ nil, read_hook \\ nil),
    do: DeleteAllScenarios.hooked(art, hook, head_hook, read_hook)

  defp listed(object_store, prefix) do
    %{status: :listed, keys: keys} = Elzoo.ObjectStore.list(object_store, prefix, page_size: 1000)
    Enum.sort(keys)
  end

  @doc """
  Every key under the artifact's prefix is the object_key of a record of its stream. With
  `fake` the keys are read from its object map.
  """
  def assert_recorded!(fx, c, aid, fake \\ nil) do
    prefix = "artifacts/#{c.tenant}/#{aid}/"

    keys =
      if fake,
        do: H.fake_objects(fake) |> Map.keys() |> Enum.filter(&String.starts_with?(&1, prefix)),
        else: listed(fx.object_store, prefix)

    {rows, _} = H.stream_rows(fx.art.store, Record.stream(c.tenant, aid))

    recorded =
      for row <- rows,
          row.kind in ["artifact_staged", "artifact_committed", "artifact_deleted"],
          into: MapSet.new(),
          do: Jason.decode!(row.payload)["object_key"]

    assert Enum.all?(keys, &MapSet.member?(recorded, &1)), inspect({keys, recorded})
    keys
  end

  # A hook that runs `fun` once, on the first append holding a record of `kind`.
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

  @doc """
  A competing stage between A's load and A's staging append: A writes no byte (#1133). With
  equal bytes both stages compute one key, so the key alone cannot tell who wrote it: the hook
  first sees that A's key is absent when A appends (A put nothing before its record), then
  removes B's object, and after A has lost the key is still absent (A put nothing after).
  """
  def stage_race(fx) do
    c = H.caller("t-#{id("t")}")
    listed = fn aid -> listed(fx.object_store, "artifacts/#{c.tenant}/#{aid}/") end

    for other <- ["BBBB", "AAAA"] do
      aid = id("art")

      # When A appends its record, nothing is under the artifact's prefix: A put nothing first.
      hook =
        once("artifact_staged", fn _, _, _ ->
          assert listed.(aid) == []
          assert {:ok, %{version: 1}} = Artifact.stage(fx.art, c, aid, H.input(other))
          :pass
        end)

      assert {:error, {:commit_failed, %{expected: 0, observed: 1}}} =
               Artifact.stage(hooked(fx.art, hook), c, aid, H.input("AAAA"))

      # Only B's key is there, and B's record names it.
      assert [_] = assert_recorded!(fx, c, aid)
    end

    # Equal bytes, B's object removed once B has staged: A's losing stage puts nothing back.
    aid = id("art")

    hook =
      once("artifact_staged", fn _, _, _ ->
        assert listed.(aid) == []
        assert {:ok, %{version: 1, object_key: k}} = Artifact.stage(fx.art, c, aid, H.input("AAAA"))
        assert %{status: :committed} = Elzoo.ObjectStore.delete(fx.object_store, k)
        :pass
      end)

    assert {:error, {:commit_failed, %{expected: 0, observed: 1}}} =
             Artifact.stage(hooked(fx.art, hook), c, aid, H.input("AAAA"))

    assert listed.(aid) == []
    assert assert_recorded!(fx, c, aid) == []

    # Two stages of one artifact, one version and equal bytes get different keys: A's key (read
    # from its staging record as it appends) and B's (B wins version 1 inside A's append) differ
    # only in their stage segments, so no stage writes another's key.
    aid = id("art")
    test = self()

    hook =
      once("artifact_staged", fn _, _, records ->
        [%{payload: payload}] = Enum.filter(records, &(&1.kind == "artifact_staged"))
        send(test, {:a_key, Jason.decode!(payload)["object_key"]})

        assert {:ok, %{version: 1, object_key: b_key}} =
                 Artifact.stage(fx.art, c, aid, H.input("AAAA"))

        send(test, {:b_key, b_key})
        :pass
      end)

    assert {:error, {:commit_failed, %{expected: 0, observed: 1}}} =
             Artifact.stage(hooked(fx.art, hook), c, aid, H.input("AAAA"))

    assert_received {:a_key, a_key}
    assert_received {:b_key, b_key}
    segment = fn key -> key |> Path.dirname() |> Path.basename() end
    assert Path.dirname(Path.dirname(a_key)) == Path.dirname(Path.dirname(b_key))
    assert Path.basename(a_key) == Path.basename(b_key)
    assert segment.(a_key) != segment.(b_key)
    assert String.length(segment.(a_key)) == 32 and String.length(segment.(b_key)) == 32
    assert [^b_key] = assert_recorded!(fx, c, aid)
  end

  @doc "The same race through put/5: it commits the next version and every key is recorded."
  def put_race(fx) do
    c = H.caller("t-#{id("t")}")
    aid = id("art")

    hook =
      once("artifact_staged", fn _, _, _ ->
        assert {:ok, %{version: 1}} = Artifact.stage(fx.art, c, aid, H.input("BBBB"))
        :pass
      end)

    assert {:ok, %{version: 2, state: :committed}} =
             Artifact.put(hooked(fx.art, hook), c, aid, H.input("AAAA"))

    assert length(assert_recorded!(fx, c, aid)) == 2
  end

  @doc "A rejected or indeterminate staging append puts no object (FakeS3 counts the PUTs)."
  def no_put_without_record(fx, fake) do
    c = H.caller("t-#{id("t")}")
    puts = fn -> Enum.count(H.fake_requests(fake), &match?({"put", _}, &1)) end

    for reply <- [{:rejected, :invalid_revision}, {:indeterminate, %{cause: :timeout}}] do
      aid = id("art")
      before = puts.()
      hook = once("artifact_staged", fn _, _, _ -> {:reply, reply} end)
      assert {:error, _} = Artifact.stage(hooked(fx.art, hook), c, aid, H.input("data"))
      assert puts.() == before
      assert {:error, :not_found} = Artifact.status(fx.art, c, %{artifact_id: aid, version: 1})
      assert assert_recorded!(fx, c, aid, fake) == []
    end

    # An indeterminate append that did land (the process stops after it): a staging record
    # with no object, which commit refuses and reap removes after staging_ttl_ms.
    aid = id("art")
    before = puts.()

    hook = fn stream, expected, records ->
      if "artifact_staged" in kinds(records) do
        {m, _} = inner = fx.art.store
        _ = m.append(inner, stream, expected, records, [])
        raise "stopped after the staging append"
      else
        :pass
      end
    end

    assert {:error, {:commit_failed, :indeterminate}} =
             Artifact.stage(hooked(fx.art, hook), c, aid, H.input("data"))

    assert puts.() == before

    assert {:ok, %{record: %{state: :staging, upload: :uncertain}}} =
             Artifact.status(fx.art, c, %{artifact_id: aid, version: 1})

    assert {:error, {:commit_failed, %{evidence: :absent}}} = Artifact.commit(fx.art, c, aid, 1)
    assert assert_recorded!(fx, c, aid, fake) == []

    # A process that stops after its staging append committed and before its upload: the
    # hook kills the staging process at its index append, which follows the committed record.
    aid2 = id("art")
    before = puts.()

    kill = fn _stream, _expected, records ->
      if Record.index_kind() in kinds(records), do: Process.exit(self(), :kill), else: :pass
    end

    {pid, ref} =
      spawn_monitor(fn -> Artifact.stage(hooked(fx.art, kill), c, aid2, H.input("data")) end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 10_000
    assert puts.() == before

    assert {:ok, %{record: %{state: :staging, upload: :uncertain}, object: :absent}} =
             Artifact.status(fx.art, c, %{artifact_id: aid2, version: 1})

    assert {:error, {:commit_failed, %{evidence: :absent}}} = Artifact.commit(fx.art, c, aid2, 1)
    assert assert_recorded!(fx, c, aid2, fake) == []
    TestClock.advance(fx.clock, 120_000)
    assert {:ok, %{reaped: [1]}} = Artifact.reap(fx.art, c, aid2)
    # The object is not there; an S3 store answers its DELETE with 204 and the object-store
    # binding classifies :absent only for reads, so the outcome is :deleted (README).
    assert {:ok, %{reaped: [1], object: %{1 => :deleted}}} = Artifact.reap(fx.art, c, aid)
    assert H.fake_objects(fake) |> Map.keys() |> Enum.filter(&String.contains?(&1, aid)) == []
    assert assert_recorded!(fx, c, aid, fake) == []
  end

  @doc "Refused, acknowledged and unknown object puts after the record (FakeS3)."
  def upload_outcomes(fx, fake) do
    c = H.caller("t-#{id("t")}")
    test = self()
    handler = {:elz491, make_ref()}

    :telemetry.attach_many(
      handler,
      [[:elzoo, :artifact, :staged], [:elzoo, :artifact, :deleted]],
      fn
        [:elzoo, :artifact, :staged], m, d, _ ->
          send(test, {:staged, m.version, d.upload})

        [:elzoo, :artifact, :deleted], m, d, _ ->
          send(test, {:deleted, m.version, d.cause, d.object})
      end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)

    # Refused: the record is aborted (the deleted event, cause abort, reports the object
    # delete), no staged event, and nothing is left in the object store.
    aid = id("art")
    H.fake_fail_once(fake, :put, 403)
    assert {:error, {:object_store_refused, _}} = Artifact.stage(fx.art, c, aid, H.input("data"))
    {:ok, [%{state: :deleted, version: 1}]} = Artifact.versions(fx.art, c, aid)
    assert_received {:deleted, 1, :abort, :deleted}
    refute_received {:staged, 1, _}
    assert H.fake_objects(fake) |> Map.keys() |> Enum.filter(&String.contains?(&1, aid)) == []
    assert assert_recorded!(fx, c, aid, fake) == []

    # Refused, and the abort fails too: the refusal is still returned, the version stays
    # staging, and reap removes it after staging_ttl_ms.
    aid = id("art")
    H.fake_fail_once(fake, :put, 403)
    no_abort = once("artifact_deleted", fn _, _, _ -> {:reply, {:rejected, :invalid_revision}} end)

    assert {:error, {:object_store_refused, _}} =
             Artifact.stage(hooked(fx.art, no_abort), c, aid, H.input("data"))

    {:ok, [%{state: :staging, version: 1}]} = Artifact.versions(fx.art, c, aid)
    refute_received {:deleted, 1, _, _}
    assert assert_recorded!(fx, c, aid, fake) == []
    TestClock.advance(fx.clock, 120_000)
    assert {:ok, %{reaped: [1]}} = Artifact.reap(fx.art, c, aid)

    # Acknowledged and unknown: both records say :uncertain; the event says what was observed.
    aid = id("art")
    assert {:ok, %{upload: :uncertain}} = Artifact.stage(fx.art, c, aid, H.input("data"))
    assert_received {:staged, 1, :committed}
    H.fake_fail_once(fake, :put, 500)

    assert {:ok, %{upload: :uncertain, version: 2}} =
             Artifact.stage(fx.art, c, aid, H.input("more"))

    assert_received {:staged, 2, :uncertain}

    assert {:ok, %{record: %{upload: :uncertain}, object: :verified}} =
             Artifact.status(fx.art, c, %{artifact_id: aid, version: 1})

    assert {:ok, %{object: :absent}} = Artifact.status(fx.art, c, %{artifact_id: aid, version: 2})
    assert length(assert_recorded!(fx, c, aid, fake)) == 1
  end

  @doc "A staged object never committed is named by its record and reaped with its bytes."
  def staged_never_committed(fx) do
    c = H.caller("t-#{id("t")}")
    aid = id("art")
    assert {:ok, %{object_key: k}} = Artifact.stage(fx.art, c, aid, H.input("data"))
    assert [^k] = assert_recorded!(fx, c, aid)
    TestClock.advance(fx.clock, 120_000)
    assert {:ok, %{reaped: [1], object: %{1 => :deleted}}} = Artifact.reap(fx.art, c, aid)
    assert %{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, k)
  end

  @doc "A staging record of the base revision (upload committed) still commits, reads and deletes."
  def old_record_shape(fx) do
    c = H.caller("t-#{id("t")}")
    aid = id("art")
    bytes = "old"
    k = Record.object_key(c.tenant, aid, 1, Record.content_hash(1, bytes))
    assert %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k, bytes)
    assert ^k = legacy_stage!(fx, c, aid, 1, bytes)

    # Readers take the key from the record: the earlier layout reads back as it was written.
    assert {:ok, [%{object_key: ^k}]} = Artifact.versions(fx.art, c, aid)
    assert {:ok, %{state: :committed, upload: :committed}} = Artifact.commit(fx.art, c, aid, 1)
    assert {:ok, %{bytes: ^bytes}} = Artifact.get(fx.art, c, aid, 1)
    assert {:ok, %{object: :deleted}} = Artifact.delete(fx.art, c, aid, 1)
    assert assert_recorded!(fx, c, aid) == []
  end

  @doc """
  Append the staging record that an earlier revision writes after its upload: the earlier
  key layout and `upload: :committed`, at the stream's head. Returns the object key.
  """
  def legacy_stage!(fx, c, aid, version, bytes) do
    stream = Record.stream(c.tenant, aid)
    sha = Record.content_hash(1, bytes)
    k = Record.object_key(c.tenant, aid, version, sha)
    {:ok, head} = Elzoo.DurableLog.Store.read(fx.art.store, :head, [stream])

    rec = %{
      artifact_id: aid,
      version: version,
      tenant: c.tenant,
      sha256: sha,
      hash_format: 1,
      object_sha256: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower),
      size_bytes: byte_size(bytes),
      media_type: "application/octet-stream",
      object_key: k,
      access: %{tenant: c.tenant, principals: :any, scopes: :any},
      created_at_unix_ms: H.epoch(),
      state_at: H.epoch(),
      access_expires_at_unix_ms: :never,
      retain_until_unix_ms: :never,
      metadata: %{},
      upload: :committed,
      state: :staging
    }

    {:ok, rows, request} =
      Record.rows(
        stream,
        head.revision,
        [{Record.staged(), Record.version(), Record.payload(rec)}],
        H.fold(),
        H.limits()
      )

    assert {:committed, _} =
             Elzoo.DurableLog.Store.write(
               fx.art.store,
               :append,
               [stream, head.revision, rows, []],
               request
             )

    k
  end

  @doc """
  A version staged by this revision and never committed is unsettled until created_at_unix_ms
  + staging_ttl_ms, whether its object is present or absent: no Contract forbids a lower layer
  from replaying a PUT whose response was lost, so a present object proves nothing more can land.
  """
  def never_committed_unsettled(fx, fake) do
    c = H.caller("t-#{id("t")}")

    for put <- [:acknowledged, :unknown] do
      aid = id("art")
      if put == :unknown, do: H.fake_fail_once(fake, :put, 500)
      assert {:ok, %{object_key: k}} = Artifact.stage(fx.art, c, aid, H.input("data"))
      present = match?(%{status: :found}, Elzoo.ObjectStore.head(fx.object_store, k))
      assert present == (put == :acknowledged)
      assert_recorded!(fx, c, aid, fake)

      assert {:ok, %{deleted: [1], unsettled: [1], complete: false}} =
               Artifact.delete_all(fx.art, c, aid)

      # A repeat inside the time is unsettled again; past it the repeat completes.
      assert {:ok, %{unsettled: [1], complete: false}} = Artifact.delete_all(fx.art, c, aid)

      assert {:ok, %{unsettled: [], complete: true}} =
               Artifact.delete_all(DeleteAllScenarios.later(fx.art), c, aid)

      assert %{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, k)
      assert assert_recorded!(fx, c, aid, fake) == []
    end
  end

  @doc "sweep_unrecorded/4 removes unclaimable objects and keeps live and pending records."
  def sweep(fx) do
    c = H.caller("t-#{id("t")}")
    other = H.caller("o-#{id("t")}")
    aid = id("a")
    prefix = "artifacts/#{c.tenant}/#{aid}/"

    assert {:ok, %{object_key: staged}} = Artifact.stage(fx.art, c, aid, H.input("one"))
    assert {:ok, %{object_key: committed}} = Artifact.put(fx.art, c, aid, H.input("two"))

    # A deleted version whose bytes are back under its key (an upload that landed after the
    # delete): still pending inside its window, so the sweep keeps it.
    assert {:ok, %{version: 3, object_key: gone}} = Artifact.put(fx.art, c, aid, H.input("three"))
    assert {:ok, %{object: :deleted}} = Artifact.delete(fx.art, c, aid, 3)
    assert %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, gone, "three")

    # Objects that an earlier revision uploaded before a record append that never landed,
    # another artifact whose ID extends this one, and another tenant's same ID.
    orphans = for n <- 1..3, do: prefix <> "v#{n}/orphan#{n}"
    for k <- orphans, do: %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k, "x")
    longer = "artifacts/#{c.tenant}/#{aid}b/v1/kept"
    theirs = "artifacts/#{other.tenant}/#{aid}/v1/kept"

    for k <- [longer, theirs],
        do: %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k, "x")

    # page_size 1 walks the six keys to a nil continuation.
    walk = fn walk, cont, acc ->
      assert {:ok, %{deleted: d, kept: kept, continuation: next}} =
               Artifact.sweep_unrecorded(fx.art, c, aid, page_size: 1, continuation: cont)

      acc = %{acc | deleted: Map.merge(acc.deleted, d), kept: acc.kept + kept, pages: acc.pages + 1}
      if next, do: walk.(walk, next, acc), else: acc
    end

    result = walk.(walk, nil, %{deleted: %{}, kept: 0, pages: 0})
    assert Enum.sort(Map.keys(result.deleted)) == Enum.sort(orphans)
    assert Enum.all?(Map.values(result.deleted), &(&1 in [:deleted, :absent]))
    assert result.kept == 3 and result.pages in [6, 7], inspect(result)
    assert listed(fx.object_store, prefix) == Enum.sort([staged, committed, gone])

    for k <- [longer, theirs],
        do: assert(%{status: :found} = Elzoo.ObjectStore.head(fx.object_store, k))

    # Two forced stages during one sweep, each keeping its object. The sweep reads the stream's
    # rows twice: in its load before the list and in its fresh load after the list. The first
    # stage runs at the first read: its record lands after that load sampled the head and its
    # object before the list, so the key is listed and only the fresh load names it (a sweep
    # deciding from its first load would delete it). The second runs at the second read, after
    # the list: its key is not listed.
    test = self()
    stream = Record.stream(c.tenant, aid)

    read_hook = fn read ->
      if read == stream do
        n = Process.get(:elz491_sweep_reads, 0) + 1
        Process.put(:elz491_sweep_reads, n)

        if n in [1, 2] do
          assert {:ok, rec} = Artifact.stage(fx.art, c, aid, H.input("late#{n}"))
          send(test, {:late, n, rec.object_key})
        end
      end
    end

    assert {:ok, %{deleted: deleted}} =
             Artifact.sweep_unrecorded(
               hooked(fx.art, fn _, _, _ -> :pass end, nil, read_hook),
               c,
               aid
             )

    for n <- [1, 2] do
      assert_received {:late, ^n, late}
      refute Map.has_key?(deleted, late)
      assert %{status: :found} = Elzoo.ObjectStore.head(fx.object_store, late)
    end

    assert_recorded!(fx, c, aid)

    # A binding that may not list (refused credentials) is the refusal.
    refusing = %{
      fx.art
      | object_store:
          Map.put(fx.object_store, :credentials, fn ->
            {:ok, %{access_key_id: "elzoo-refused", secret_access_key: "elzoo-refused-secret"}}
          end)
    }

    assert {:error, {:object_store_refused, _}} = Artifact.sweep_unrecorded(refusing, c, aid)
    assert {:error, :invalid} = Artifact.sweep_unrecorded(fx.art, c, aid, :bad)

    # Only page_size and continuation: list/4's names (or any other key) are refused.
    for opts <- [[cursor: "x"], [limit: 1], [page_size: 1, cursor: "x"]],
        do: assert({:error, :invalid} = Artifact.sweep_unrecorded(fx.art, c, aid, opts))
  end

  @doc """
  The reviewer's case: an earlier revision's orphan of equal bytes under the earlier-layout key
  of the version a new stage takes. Between that stage's staging append and its own PUT, another
  caller's commit/4 finds nothing under the stage's own key (its segment is new) and is refused;
  a sweep in that window deletes the orphan (its version is recorded now). After the PUT the
  version commits, and delete_all reports complete at once for it, with every key gone.
  """
  def commit_before_own_put(fx) do
    c = H.caller("t-#{id("t")}")
    aid = id("a")
    bytes = "same"
    orphan = Record.object_key(c.tenant, aid, 1, Record.content_hash(fx.art.hash_format, bytes))
    assert %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, orphan, bytes)
    {m, _} = inner = fx.art.store
    test = self()

    hook =
      once("artifact_staged", fn stream, expected, records ->
        reply = m.append(inner, stream, expected, records, [])

        assert {:error, {:commit_failed, %{evidence: :absent}}} =
                 Artifact.commit(fx.art, c, aid, 1)

        assert {:ok, %{deleted: swept}} = Artifact.sweep_unrecorded(fx.art, c, aid)
        send(test, {:swept, swept})
        {:reply, reply}
      end)

    assert {:ok, %{version: 1, object_key: key}} =
             Artifact.stage(hooked(fx.art, hook), c, aid, H.input(bytes))

    assert key != orphan and Path.basename(key) == Path.basename(orphan)
    assert Path.dirname(Path.dirname(key)) == Path.dirname(orphan)
    assert_received {:swept, swept}
    assert Map.keys(swept) == [orphan]
    assert %{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, orphan)

    assert {:ok, %{state: :committed}} = Artifact.commit(fx.art, c, aid, 1)
    assert {:ok, %{bytes: ^bytes}} = Artifact.get(fx.art, c, aid, 1)

    assert {:ok, %{deleted: [1], unsettled: [], complete: true}} =
             Artifact.delete_all(fx.art, c, aid)

    assert %{status: :absent} = Elzoo.ObjectStore.head(fx.object_store, key)
    assert assert_recorded!(fx, c, aid) == []
  end

  defp prefix_key(c, aid), do: "artifacts/#{c.tenant}/#{aid}/"

  @doc """
  A legacy orphan in the stage layout whose version no record has reached may still be claimed
  by a stage of the same bytes, which writes this very key: the sweep keeps it. A same-bytes put
  forced between the sweep's fresh load and its deletes commits that version and stays readable.
  Once a record has taken the version, the orphan is deleted.
  """
  def sweep_keeps_claimable(fx) do
    c = H.caller("t-#{id("t")}")
    aid = id("a")
    bytes = "report"

    old = fn v, b ->
      Record.object_key(c.tenant, aid, v, Record.content_hash(fx.art.hash_format, b))
    end

    assert {:ok, %{version: 1}} = Artifact.put(fx.art, c, aid, H.input("one"))

    # A copy of an earlier revision has uploaded version 2 under the earlier layout and has not
    # appended its record yet: the sweep keeps the key, which that copy may still record.
    v2 = old.(2, bytes)
    assert %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, v2, bytes)
    assert {:ok, %{deleted: d, kept: 2}} = Artifact.sweep_unrecorded(fx.art, c, aid)
    assert d == %{}
    assert %{status: :found} = Elzoo.ObjectStore.head(fx.object_store, v2)

    # That copy appends its record inside the sweep's fresh load (after the load sampled the
    # head, at its second rows read): the key was listed and the load does not name it, and the
    # sweep keeps it. The version then commits and reads.
    stream = Record.stream(c.tenant, aid)
    test = self()

    read_hook = fn read ->
      if read == stream do
        n = Process.get(:elz491_claim_reads, 0) + 1
        Process.put(:elz491_claim_reads, n)

        if n == 2 do
          assert ^v2 = legacy_stage!(fx, c, aid, 2, bytes)
          send(test, :recorded)
        end
      end
    end

    assert {:ok, %{deleted: d}} =
             Artifact.sweep_unrecorded(
               hooked(fx.art, fn _, _, _ -> :pass end, nil, read_hook),
               c,
               aid
             )

    assert_received :recorded
    assert d == %{}
    assert {:ok, %{state: :committed}} = Artifact.commit(fx.art, c, aid, 2)
    assert {:ok, %{bytes: ^bytes}} = Artifact.get(fx.art, c, aid, 2)

    # max_version is 2. Earlier-layout orphans of other bytes at v1 and v2 (at or below the
    # maximum) are deleted; at v3 (maximum + 1) and at a very long version they are kept. A key
    # of the current layout that no record names is deleted (only its own stage writes it, after
    # its record), and so are keys of no layout (no hash, v0, a leading zero, not a number).
    sha = Record.content_hash(fx.art.hash_format, "other")
    taken = [old.(1, "other"), old.(2, "other")]

    claimable = [
      old.(3, "other"),
      prefix_key(c, aid) <> "v" <> String.duplicate("9", 40) <> "/" <> sha
    ]

    current = [Record.object_key(c.tenant, aid, 3, sha, Record.stage_segment())]

    shapeless = [
      prefix_key(c, aid) <> "v1/notahash",
      prefix_key(c, aid) <> "v0/" <> sha,
      prefix_key(c, aid) <> "v01/" <> sha,
      prefix_key(c, aid) <> "vx/" <> sha
    ]

    for k <- taken ++ claimable ++ current ++ shapeless,
        do: assert(%{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, k, "x"))

    assert {:ok, %{deleted: deleted, kept: kept}} = Artifact.sweep_unrecorded(fx.art, c, aid)
    assert Enum.sort(Map.keys(deleted)) == Enum.sort(taken ++ current ++ shapeless)
    # kept: the two recorded keys (v1 of "one", v2 of "report") and the two claimable orphans.
    assert kept == 4
    for k <- claimable, do: assert(%{status: :found} = Elzoo.ObjectStore.head(fx.object_store, k))

    # delete_all does not lower the maximum: every version is deleted, and the next put takes v3.
    assert {:ok, %{complete: _}} = Artifact.delete_all(DeleteAllScenarios.later(fx.art), c, aid)
    assert {:ok, %{version: 3}} = Artifact.put(fx.art, c, aid, H.input("three"))

    # A later sweep deletes the v3 orphan once the stream has passed its version; the very long
    # version stays (an earlier-layout orphan above every version is kept until the stream
    # passes it).
    assert {:ok, %{deleted: later}} = Artifact.sweep_unrecorded(fx.art, c, aid)
    assert Map.keys(later) == [old.(3, "other")]
    assert %{status: :found} = Elzoo.ObjectStore.head(fx.object_store, List.last(claimable))
    assert {:ok, %{bytes: "three"}} = Artifact.get(fx.art, c, aid, 3)
    assert %{status: :committed} = Elzoo.ObjectStore.delete(fx.object_store, List.last(claimable))
    assert_recorded!(fx, c, aid)
  end

  @doc """
  sweep_unrecorded/4 fails closed before it deletes anything (Memory and PostgreSQL Store): a retained or
  unavailable stream fails before the list, a load that fails after the list deletes nothing,
  a list answered unknown is the unknown error, and a page holding a key outside the caller's
  own prefix (a store or proxy that ignored the prefix) deletes nothing.
  """
  def sweep_fails_closed(fx) do
    c = H.caller("t-#{id("t")}")
    aid = id("a")
    prefix = "artifacts/#{c.tenant}/#{aid}/"
    assert {:ok, _} = Artifact.put(fx.art, c, aid, H.input("one"))
    orphan = prefix <> "v9/orphan"
    assert %{status: :committed} = Elzoo.ObjectStore.put(fx.object_store, orphan, "x")

    # A stub that answers every list with 500: an error from it means the list ran.
    {port500, _} = H.stub({:reply, H.response(500, [])})
    unknown = %{fx.art | object_store: H.stub_config(port500)}

    assert {:error, {:object_store_unknown, :server_error}} =
             Artifact.sweep_unrecorded(unknown, c, aid)

    # The Store is checked before the list: unavailable, then a retained prefix.
    down = hooked(unknown, fn _, _, _ -> :pass end, fn _ -> raise "unavailable" end)
    assert {:error, :store_unavailable} = Artifact.sweep_unrecorded(down, c, aid)
    retained_aid = id("a")
    assert {:ok, _} = Artifact.put(fx.art, c, retained_aid, H.input("one"))
    H.checkpoint(fx.art.store, Record.stream(c.tenant, retained_aid))
    H.retain!(fx.art.store, Record.stream(c.tenant, retained_aid), 1)

    assert {:error, {:store_damaged, :incomplete_prefix}} =
             Artifact.sweep_unrecorded(unknown, c, retained_aid)

    # A load that fails after the list: nothing is deleted.
    heads = make_ref()

    second_fails = fn stream ->
      if stream == Record.stream(c.tenant, aid) do
        n = Process.get(heads, 0) + 1
        Process.put(heads, n)
        if n == 2, do: raise("unavailable after the list")
      end
    end

    late_down = hooked(fx.art, fn _, _, _ -> :pass end, second_fails)
    assert {:error, :store_unavailable} = Artifact.sweep_unrecorded(late_down, c, aid)
    assert %{status: :found} = Elzoo.ObjectStore.head(fx.object_store, orphan)

    # A page with a key of another tenant (the store ignored the prefix): nothing is deleted.
    for foreign <- [
          "artifacts/victim/secret/v1/deadbeef",
          "artifacts/#{c.tenant}/#{aid}b/v1/k",
          prefix,
          prefix <> "v1/../../other/v1/k",
          prefix <> "v1//k"
        ] do
      body =
        ~s(<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">) <>
          ~s(<Name>stub-bucket</Name><IsTruncated>false</IsTruncated>) <>
          ~s(<Contents><Key>#{orphan}</Key></Contents><Contents><Key>#{foreign}</Key></Contents></ListBucketResult>)

      {port, _} = H.stub({:reply, H.response(200, [{"content-type", "application/xml"}], body)})
      misdirected = %{fx.art | object_store: H.stub_config(port)}

      assert {:error, {:object_store_unknown, :unexpected}} =
               Artifact.sweep_unrecorded(misdirected, c, aid)
    end

    assert %{status: :found} = Elzoo.ObjectStore.head(fx.object_store, orphan)
  end
end

defmodule Elzoo.Artifact.PageSweepHistory do
  @moduledoc false
  alias Elzoo.Artifact
  alias Elzoo.Artifact.{CountingStore, RecordFirstScenarios, TestClock}
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.ObjectStore
  import ExUnit.Assertions, only: [flunk: 1]

  @core [:legacy_candidate, :stage, :page_one]
  @base @core ++ [:current_orphan, :ordinary, :page_two, :reset, :reopen]
  @directed [
    [:ordinary, :ordinary, :page_one, :page_one, :page_one],
    [:ordinary, :ordinary, :ordinary, :page_two, :reopen, :page_two, :reset, :page_two],
    [:legacy_candidate, :page_one, :stage, :reset, :walk],
    [:legacy_candidate, :record_legacy, :walk],
    [:stage, :abort, :restore, :walk, :confirm, :restore, :walk],
    [:legacy_candidate, :stage_before_sample, :walk],
    [:legacy_candidate, :stage_after_sample, :walk],
    [:ordinary, :ordinary, :interrupt, :reopen, :walk],
    [:ordinary, :delete_refused, :reset, :walk],
    [:ordinary, :delete_unknown, :reset, :walk],
    [:ordinary, :list_unknown, :walk],
    [:ordinary, :initial_load_down, :walk],
    [:ordinary, :fresh_load_down, :walk],
    [:current_orphan, :page_one],
    [:stage, :ordinary, :current_orphan, :page_one, :walk]
  ]

  def run(adapter, fx, file) do
    seed = System.get_env("ELZOO_SWEEP_SEED", "615") |> String.to_integer()
    :rand.seed(:exsss, {615, seed, 1})
    alphabet = if adapter == :memory, do: @base, else: @core
    pairs = for a <- alphabet, b <- alphabet, do: [a, b]

    triples =
      if adapter == :memory, do: for(a <- @core, b <- @core, c <- @core, do: [a, b, c]), else: []

    {count, depth} =
      case {adapter, System.get_env("ELZOO_SWEEP_SOAK")} do
        {:memory, "1"} -> {16, 12}
        {:sql, x} when x != "1" -> {0, 6}
        _ -> {6, 6}
      end

    histories =
      case System.get_env("ELZOO_SWEEP_REPLAY") do
        nil ->
          random =
            for _ <- List.duplicate(:run, count), do: for(_ <- 1..depth, do: Enum.random(@base))

          Enum.map(alphabet, &[&1]) ++ pairs ++ triples ++ @directed ++ random

        s ->
          allowed = @base ++ List.flatten(@directed)

          [
            Enum.map(String.split(s, ",", trim: true), fn name ->
              Enum.find(allowed, &(Atom.to_string(&1) == name)) ||
                flunk("unknown sweep command #{name}")
            end)
          ]
      end

    start = System.monotonic_time(:millisecond)

    for trace <- histories do
      case trial(fx, trace) do
        :ok ->
          :ok

        {:failure, tag, _, _} ->
          minimal = shrink(fx, trace, tag)
          {:failure, ^tag, wanted, observed} = trial(fx, minimal)

          flunk(
            "seed=#{seed} invariant=#{inspect(tag)} minimal=#{inspect(minimal)} expected=#{inspect(wanted, limit: 10)} observed=#{inspect(observed, limit: 10)}\nELZOO_SWEEP_SEED=#{seed} ELZOO_SWEEP_REPLAY=#{Enum.join(minimal, ",")} mix test --only sweep_#{adapter}_history #{file}"
          )
      end
    end

    IO.puts(
      "ELZOO sweep #{adapter} histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
    )
  end

  defp shrink(fx, trace, tag) do
    shorter =
      Enum.find_value(Enum.with_index(trace), fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failure, ^tag, _, _}, trial(fx, candidate)), do: candidate
      end)

    if shorter, do: shrink(fx, shorter, tag), else: trace
  end

  defp expect(_, same, same), do: :ok
  defp expect(tag, wanted, actual), do: throw({:failure, tag, wanted, actual})

  defp trial(fx, trace) do
    tenant = "pages-" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)
    id = "walk"

    ctx =
      Map.merge(fx, %{
        id: id,
        c: H.caller(tenant),
        prefix: "artifacts/#{tenant}/#{id}/",
        stream: "artifact/#{tenant}/#{id}"
      })

    TestClock.set(ctx.clock, H.epoch())

    m = %{
      objects: %{},
      versions: %{},
      journal: [],
      serial: 0,
      cursor: nil,
      last: nil,
      now: H.epoch()
    }

    try do
      observe(ctx, m)

      Enum.reduce(trace, {ctx, m}, fn event, {ctx, m} ->
        journal = fingerprint(ctx)
        {ctx, next} = step(event, ctx, m)

        if event not in [
             :stage,
             :record_legacy,
             :abort,
             :confirm,
             :stage_before_sample,
             :stage_after_sample
           ] do
          expect(:unchanged_journal, journal, fingerprint(ctx))
        end

        observe(ctx, next)
        {ctx, next}
      end)

      :ok
    rescue
      e ->
        [{mod, fun, _, _} | _] = __STACKTRACE__
        {:failure, {:exception, mod, fun, e.__struct__}, :returned, :raised}
    catch
      {:failure, _, _, _} = failure -> failure
    after
      for key <- listing(ctx, page_size: 1000).keys, do: ObjectStore.delete(ctx.object_store, key)
    end
  end

  defp listing(ctx, opts) do
    %{status: :listed} = page = ObjectStore.list(ctx.object_store, ctx.prefix, opts)
    page
  end

  defp hash(bytes), do: Base.encode16(:crypto.hash(:sha256, <<1, bytes::binary>>), case: :lower)
  defp legacy_key(ctx, v), do: ctx.prefix <> "v#{v}/" <> hash("legacy")
  defp object(kind, v, bytes), do: %{kind: kind, v: v, bytes: bytes}

  defp add_record(m, v, key, data) do
    record = %{key: key, data: data, created: m.now, state: :staging, confirmed: false}

    %{
      m
      | versions: Map.put(m.versions, v, record),
        objects: Map.put(m.objects, key, data),
        journal: m.journal ++ [{"artifact_staged", v, key}]
    }
  end

  defp step(event, ctx, m) when event in [:ordinary, :current_orphan, :legacy_candidate] do
    serial = m.serial + 1
    v = map_size(m.versions) + 1

    {k, data} =
      case event do
        :ordinary ->
          {ctx.prefix <> "orphan-#{serial}", object(:ordinary, nil, "loose")}

        :legacy_candidate ->
          {legacy_key(ctx, v), object(:legacy, v, "legacy")}

        :current_orphan ->
          bytes = "unrecorded-#{serial}"

          {ctx.prefix <> "v#{v}/" <> String.duplicate("0", 32) <> "/" <> hash(bytes),
           object(:current, v, bytes)}
      end

    %{status: :committed} = ObjectStore.put(ctx.object_store, k, data.bytes)
    {ctx, %{m | serial: serial, objects: Map.put(m.objects, k, data)}}
  end

  defp step(:stage, ctx, m) do
    v = map_size(m.versions) + 1
    bytes = "recorded-#{v}"
    {:ok, rec} = Artifact.stage(ctx.art, ctx.c, ctx.id, H.input(bytes))
    expect(:stage_number, {v, :staging}, {rec.version, rec.state})
    {ctx, add_record(m, v, rec.object_key, object(:current, v, bytes))}
  end

  defp step(:record_legacy, ctx, m) do
    v = map_size(m.versions) + 1
    key = legacy_key(ctx, v)

    if data = m.objects[key] do
      actual = RecordFirstScenarios.legacy_stage!(ctx, ctx.c, ctx.id, v, data.bytes)
      expect(:legacy_key, key, actual)
      next = add_record(m, v, key, data)
      {ctx, put_in(next, [:versions, v, :created], H.epoch())}
    else
      {ctx, m}
    end
  end

  defp step(:abort, ctx, m) do
    v = map_size(m.versions)

    case m.versions[v] do
      %{state: :staging, key: key} = rec ->
        {:ok, %{object: :deleted, record: %{state: :deleted}}} =
          Artifact.abort(ctx.art, ctx.c, %{artifact_id: ctx.id, version: v})

        confirmed = m.now >= rec.created + ctx.art.staging_ttl_ms

        entries =
          [{"artifact_deleted", v, key}] ++
            if(confirmed, do: [{"artifact_absent", v, key}], else: [])

        {ctx,
         %{
           m
           | versions: Map.put(m.versions, v, %{rec | state: :deleted, confirmed: confirmed}),
             objects: Map.delete(m.objects, key),
             journal: m.journal ++ entries
         }}

      _ ->
        {ctx, m}
    end
  end

  defp step(:restore, ctx, m) do
    case m.versions[map_size(m.versions)] do
      %{state: :deleted, key: key, data: data} ->
        %{status: :committed} = ObjectStore.put(ctx.object_store, key, data.bytes)
        {ctx, put_in(m, [:objects, key], data)}

      _ ->
        {ctx, m}
    end
  end

  defp step(:confirm, ctx, m) do
    now = m.now + ctx.art.staging_ttl_ms
    TestClock.set(ctx.clock, now)
    due = for {v, rec} <- Enum.sort(m.versions), rec.state == :staging, do: {v, rec.key}
    pending = for {v, rec} <- Enum.sort(m.versions), not rec.confirmed, do: {v, rec.key}
    result = Artifact.reap(ctx.art, ctx.c, ctx.id)
    {:ok, r} = result
    expect(:reaped, Enum.map(due, &elem(&1, 0)), r.reaped)
    expect(:confirmed, Enum.map(pending, &elem(&1, 0)), r.confirmed)

    versions =
      Map.new(m.versions, fn {v, rec} -> {v, %{rec | state: :deleted, confirmed: true}} end)

    rows =
      for({v, key} <- due, do: {"artifact_deleted", v, key}) ++
        for {v, key} <- pending, do: {"artifact_absent", v, key}

    {ctx,
     %{
       m
       | now: now,
         versions: versions,
         objects: Map.drop(m.objects, Enum.map(pending, &elem(&1, 1))),
         journal: m.journal ++ rows
     }}
  end

  defp step(:reset, ctx, m), do: {ctx, %{m | cursor: nil, last: nil}}

  defp step(:reopen, ctx, m) do
    {:ok, art} =
      Artifact.new(
        store: ctx.store,
        object_store: ctx.object_store,
        clock: {:manual, ctx.clock},
        staging_ttl_ms: ctx.art.staging_ttl_ms
      )

    {%{ctx | art: art}, m}
  end

  defp step(size, ctx, m) when size in [:page_one, :page_two] do
    {ctx, page(ctx, m, if(size == :page_one, do: 1, else: 2))}
  end

  defp step(:walk, ctx, m), do: {ctx, walk(ctx, m, map_size(m.objects) + 1)}

  defp step(mode, ctx, m) when mode in [:stage_before_sample, :stage_after_sample] do
    # Require a real listing that changes classification when a competing stage lands.
    if Map.has_key?(m.objects, legacy_key(ctx, map_size(m.versions) + 1)) do
      {ctx, between_loads(ctx, %{m | cursor: nil, last: nil}, mode)}
    else
      {ctx, m}
    end
  end

  defp step(:interrupt, ctx, m) do
    reset = %{m | cursor: nil, last: nil}
    selected = reset.objects |> Map.keys() |> Enum.sort() |> Enum.take(2)

    if length(selected) == 2 and Enum.all?(selected, &(classify(reset, &1) == :deleted)) do
      {ctx, interrupt(ctx, reset, hd(selected))}
    else
      {ctx, m}
    end
  end

  defp step(mode, ctx, m) when mode in [:initial_load_down, :fresh_load_down] do
    ref = make_ref()
    cut = if mode == :initial_load_down, do: 1, else: 2

    probe = fn
      :head, [stream] when stream == ctx.stream ->
        n = Process.get(ref, 0) + 1
        Process.put(ref, n)
        if n == cut, do: {:reply, {:error, :unavailable}}, else: :pass

      _, _ ->
        :pass
    end

    next = %{ctx.art | store: CountingStore.wrap(ctx.store, self(), probe)}

    expect(
      {:unavailable_metadata, mode},
      {:error, :store_unavailable},
      Artifact.sweep_unrecorded(next, ctx.c, ctx.id, page_size: 2)
    )

    expect(:failed_load_observed, cut, Process.delete(ref))
    {ctx, m}
  end

  defp step(mode, ctx, m) when mode in [:delete_refused, :delete_unknown, :list_unknown] do
    {cfg, pid} = H.fake_s3()

    try do
      for {key, data} <- m.objects,
          do: %{status: :committed} = ObjectStore.put(cfg, key, data.bytes)

      op = if mode == :list_unknown, do: :get, else: :delete
      H.fake_fail(pid, op, if(mode == :delete_refused, do: 403, else: 503))
      art = %{ctx.art | object_store: cfg}
      result = Artifact.sweep_unrecorded(art, ctx.c, ctx.id, page_size: 1000)
      keys = Map.keys(m.objects) |> Enum.sort()

      if mode == :list_unknown do
        expect(:list_unknown, true, match?({:error, {:object_store_unknown, _}}, result))
        expect(:no_delete_after_list_failure, [], for({"delete", k} <- H.fake_requests(pid), do: k))
      else
        outcome = if mode == :delete_refused, do: :refused, else: :unknown
        {wanted, _} = classify_page(m, keys, outcome)
        expect({:delete_failure, mode}, {:ok, Map.put(wanted, :continuation, nil)}, result)
        expected_calls = Enum.sort(Map.keys(wanted.deleted) ++ Map.keys(wanted.stray))
        calls = for {"delete", k} <- H.fake_requests(pid), do: k
        expect(:delete_requests, expected_calls, Enum.sort(calls))
      end

      expect(
        :faulted_objects_retained,
        Enum.sort(Map.keys(m.objects)),
        Enum.sort(Map.keys(H.fake_objects(pid)))
      )

      {ctx, m}
    after
      GenServer.stop(pid)
    end
  end

  defp classify(m, key) do
    data = Map.fetch!(m.objects, key)

    case m.versions[data.v] do
      %{key: ^key, confirmed: true} -> :stray
      %{key: ^key} -> :kept
      _ when data.kind == :legacy and data.v > map_size(m.versions) -> :kept
      _ -> :deleted
    end
  end

  defp classify_page(m, keys, outcome) do
    groups = Enum.group_by(keys, &classify(m, &1))
    deleted = Map.new(Map.get(groups, :deleted, []), &{&1, outcome})
    stray = Map.new(Map.get(groups, :stray, []), &{&1, outcome})

    objects =
      if outcome == :deleted,
        do: Map.drop(m.objects, Map.keys(deleted) ++ Map.keys(stray)),
        else: m.objects

    {%{deleted: deleted, stray: stray, kept: length(Map.get(groups, :kept, []))},
     %{m | objects: objects}}
  end

  defp page(ctx, m, size) do
    opts = [page_size: size, continuation: m.cursor]
    independent = listing(ctx, opts)

    remaining =
      m.objects |> Map.keys() |> Enum.filter(&(is_nil(m.last) or &1 > m.last)) |> Enum.sort()

    keys = Enum.take(remaining, size)
    # MinIO can return a continuation on a full final page, followed by an empty page.
    # The provider owns the token. The model owns the expected ordered keys.
    more = independent.truncated
    expect(:provider_page, keys, independent.keys)
    expect(:remaining_page, true, more or length(remaining) <= size)
    {wanted, next} = classify_page(m, keys, :deleted)
    {:ok, r} = Artifact.sweep_unrecorded(ctx.art, ctx.c, ctx.id, opts)
    expect(:page_classification, wanted, Map.delete(r, :continuation))
    present = is_binary(r.continuation) and byte_size(r.continuation) > 0
    expect(:continuation, more, present)
    if not more, do: expect(:last_page, nil, r.continuation)
    %{next | cursor: r.continuation, last: if(more, do: List.last(keys) || m.last)}
  end

  defp walk(_, _, 0), do: expect(:walk_termination, :done, :budget_exceeded)

  defp walk(ctx, m, budget) do
    next = page(ctx, m, 1)
    observe(ctx, next)
    if is_nil(next.cursor), do: next, else: walk(ctx, next, budget - 1)
  end

  defp between_loads(ctx, m, mode) do
    keys = listing(ctx, page_size: 1000).keys
    ref = make_ref()
    owner = self()
    {module, _} = ctx.store

    probe = fn
      :head, [stream] when stream == ctx.stream ->
        n = Process.get(ref, 0) + 1
        Process.put(ref, n)

        if n == 2 do
          sampled =
            if mode == :stage_after_sample,
              do: {:reply, module.head(ctx.store, stream)},
              else: :pass

          send(owner, {ref, :listed})

          receive do
            {^ref, :go} -> sampled
          after
            5000 -> raise "metadata sample barrier expired"
          end
        else
          :pass
        end

      _, _ ->
        :pass
    end

    art = %{ctx.art | store: CountingStore.wrap(ctx.store, self(), probe)}
    task = Task.async(fn -> Artifact.sweep_unrecorded(art, ctx.c, ctx.id, page_size: 1000) end)

    try do
      receive do
        {^ref, :listed} -> observe(ctx, m)
      after
        4000 -> expect(:metadata_sample_barrier, :entered, :missing)
      end

      {_, staged} = step(:stage, ctx, m)
      observe(ctx, staged)
      journal = fingerprint(ctx)
      send(task.pid, {ref, :go})

      {wanted, _} =
        classify_page(if(mode == :stage_before_sample, do: staged, else: m), keys, :deleted)

      expect({:sampled_page, mode}, {:ok, Map.put(wanted, :continuation, nil)}, Task.await(task))
      expect(:unchanged_journal_after_stage, journal, fingerprint(ctx))

      %{
        staged
        | objects: Map.drop(staged.objects, Map.keys(wanted.deleted) ++ Map.keys(wanted.stray))
      }
    after
      Task.shutdown(task, :brutal_kill)
    end
  end

  defp interrupt(ctx, m, first) do
    owner = self()
    ref = make_ref()
    calls = :atomics.new(1, [])
    # The binding resolves its request credentials inside BoundedCall. Hold the
    # second DELETE before it can be sent, then observe and kill the sweep caller.
    cfg = %{
      ctx.object_store
      | credentials: fn ->
          if :atomics.add_get(calls, 1, 1) == 3 do
            send(owner, {ref, :second_delete, self()})

            receive do
              {^ref, :abandon} -> :error
            after
              5000 -> :error
            end
          else
            ctx.object_store.credentials.()
          end
        end
    }

    art = %{ctx.art | object_store: cfg}

    {pid, mon} =
      spawn_monitor(fn -> Artifact.sweep_unrecorded(art, ctx.c, ctx.id, page_size: 2) end)

    next = %{m | objects: Map.delete(m.objects, first)}

    try do
      receive do
        {^ref, :second_delete, worker} ->
          try do
            observe(ctx, next)
            Process.exit(pid, :kill)

            receive do
              {:DOWN, ^mon, :process, ^pid, reason} -> expect(:interrupted_caller, :killed, reason)
            after
              5000 -> expect(:interrupted_caller, :killed, :still_running)
            end
          after
            send(worker, {ref, :abandon})
          end
      after
        4000 -> expect(:interrupt_barrier, :entered, :missing)
      end

      next
    after
      Process.exit(pid, :kill)
      Process.demonitor(mon, [:flush])
    end
  end

  defp fingerprint(ctx) do
    :crypto.hash(
      :sha256,
      :erlang.term_to_binary(H.stream_rows(ctx.store, ctx.stream), [:deterministic])
    )
  end

  defp observe(ctx, m) do
    {rows, head} = H.stream_rows(ctx.store, ctx.stream)

    actual =
      for {row, i} <- Enum.with_index(rows, 1) do
        p = Jason.decode!(row.payload)

        expect(
          :row_identity,
          {ctx.stream, i, ctx.c.tenant, ctx.id},
          {row.stream, row.sequence, p["tenant"], p["artifact_id"]}
        )

        {row.kind, p["version"], p["object_key"]}
      end

    expect(:journal, {length(m.journal), m.journal}, {head.revision, actual})

    expect(
      :physical_keys,
      Enum.sort(Map.keys(m.objects)),
      Enum.sort(listing(ctx, page_size: 1000).keys)
    )

    for {key, data} <- m.objects do
      %{status: :found, body: bytes} = ObjectStore.get(ctx.object_store, key)
      expect(:physical_bytes, data.bytes, bytes)
    end

    for {v, r} <- m.versions do
      result = Artifact.status(ctx.art, ctx.c, %{artifact_id: ctx.id, version: v})
      {:ok, %{object: actual, record: rec}} = result
      wanted = if Map.has_key?(m.objects, r.key), do: :verified, else: :absent
      expect(:public_record, {r.state, r.key, wanted}, {rec.state, rec.object_key, actual})
    end
  end
end

defmodule Elzoo.Artifact.CheckpointScenarios do
  @moduledoc false
  import ExUnit.Assertions

  alias Elzoo.Artifact
  alias Elzoo.Artifact.{CheckpointTree, CountingStore, Record}
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.DurableLog.Store

  def history_cost(fixture, foreign_count, mode) do
    %{art: base} = fixture
    store = base.store
    art = %{base | checkpoint_rows: :never, checkpoint_chunk_records: 4}
    c = H.caller("cost-#{foreign_count}-#{mode}")
    id = "history"
    stream = Record.stream(c.tenant, id)
    anchor = CheckpointTree.root_version(:artifact, :anchor)

    for version <- 1..49 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("v#{version}"))
    end

    append_foreign(store, stream, foreign_count)
    assert {:ok, %{version: 50}} = Artifact.stage(art, c, id, H.input("v50"))

    case mode do
      :automatic ->
        assert {:ok, %{version: 50}} =
                 Artifact.commit(%{art | checkpoint_rows: 16}, c, id, 50)

      :compact ->
        assert {:ok, %{version: 50}} = Artifact.commit(art, c, id, 50)
        assert {:ok, %{retained_through: through}} = Artifact.compact(art, c, id)
        assert through == 100 + foreign_count
    end

    assert {:ok, %{sequence: root_sequence}} =
             Store.read(store, :latest_checkpoint, [stream, anchor])

    assert root_sequence == 100 + foreign_count

    for version <- 51..52 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("v#{version}"))
    end

    assert {:ok, _} = Artifact.delete(art, c, id, 2)
    traced = %{art | store: CountingStore.wrap(store, self())}
    expected_rows = if mode == :automatic, do: 6, else: 5

    for {operation, matches?} <- [
          {fn -> Artifact.head(traced, c, id) end, &match?({:ok, %{version: 52}}, &1)},
          {fn -> Artifact.get(traced, c, id, :head) end, &match?({:ok, %{bytes: "v52"}}, &1)},
          {fn -> Artifact.list(traced, c, 1, nil) end,
           &match?({:ok, %{entries: [%{head: %{version: 52}}], cursor: nil}}, &1)}
        ] do
      assert matches?.(operation.())
      assert_receive {:store, :head, ^stream}
      assert_receive {:store, :latest_checkpoint, ^stream}
      assert_receive {:store, :latest_checkpoint, ^stream}
      assert_receive {:store, :read_checkpoint, ^stream}
      assert_receive {:store, :read, ^stream, ^expected_rows}
      refute_received {:store, _, ^stream}
      refute_received {:store, :read, ^stream, _}
    end
  end

  def equal_views(%{art: original, clock: original_clock}, %{art: other, clock: other_clock}) do
    primary = %{original | checkpoint_rows: 16, checkpoint_chunk_records: 8, checkpoint_fanout: 4}
    reference = %{other | checkpoint_rows: :never}
    c = H.caller("checkpoint-equivalence")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    owner = self()

    for version <- 1..32 do
      opts = if version == 2, do: [retain_until_unix_ms: H.epoch() + 10], else: []

      assert {:ok, %{version: ^version}} =
               Artifact.put(primary, c, id, H.input("v#{version}", opts))
    end

    for name <- [stream, Record.index_stream(c.tenant)] do
      {rows, _} = H.stream_rows(primary.store, name)
      specs = Enum.map(rows, fn row -> {row.kind, row.schema_version, row.payload} end)
      append_specs(reference.store, name, specs)
    end

    guard = fn
      :read, [^stream, 1, _] ->
        send(owner, :checkpoint_fell_back)
        :pass

      _, _ ->
        :pass
    end

    primary = %{primary | store: CountingStore.wrap(primary.store, self(), guard)}

    for op <- [
          &Artifact.head(&1, c, id),
          &Artifact.versions(&1, c, id),
          &Artifact.list(&1, c, 1, nil),
          &Artifact.status(&1, c, %{artifact_id: id, version: 32})
        ] do
      assert op.(primary) == op.(reference)
    end

    for version <- 1..32 do
      assert Artifact.get(primary, c, id, version) == Artifact.get(reference, c, id, version)
    end

    assert Artifact.delete(primary, c, id, 32) == Artifact.delete(reference, c, id, 32)
    assert Artifact.head(primary, c, id) == Artifact.head(reference, c, id)
    assert {:ok, %{version: 31}} = Artifact.head(primary, c, id)

    for clock <- [original_clock, other_clock],
        do: Elzoo.Artifact.TestClock.set(clock, H.epoch() + 10)

    assert {:ok, %{reaped: [2]}} = reap = Artifact.reap(primary, c, id)
    assert Artifact.reap(reference, c, id) == reap

    orphan = "artifacts/#{c.tenant}/#{id}/orphan"
    assert %{status: :committed} = Elzoo.ObjectStore.put(primary.object_store, orphan, "bytes")

    assert {:ok, %{deleted: %{^orphan => :deleted}}} =
             swept =
             Artifact.sweep_unrecorded(primary, c, id)

    assert %{status: :committed} = Elzoo.ObjectStore.put(reference.object_store, orphan, "bytes")
    assert Artifact.sweep_unrecorded(reference, c, id) == swept

    for art <- [primary, reference] do
      assert {:ok, %{version: 33}} = Artifact.new_version(art, c, id, %{bytes: "last"})
    end

    assert {:ok, %{complete: true}} = deleted = Artifact.delete_all(primary, c, id)
    assert Artifact.delete_all(reference, c, id) == deleted
    assert {:ok, _} = Artifact.compact(primary, c, id)
    assert Artifact.get(primary, c, id, 31) == Artifact.get(reference, c, id, 31)
    assert Artifact.list(primary, c, 1, nil) == Artifact.list(reference, c, 1, nil)
    refute_received :checkpoint_fell_back
  end

  def retention_race(%{art: base}) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 2, checkpoint_fanout: 4}
    store = art.store
    c = H.caller("checkpoint-retention-race")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    anchor_key = CheckpointTree.root_version(:artifact, :anchor)
    incremental_key = CheckpointTree.root_version(:artifact, :incremental)

    for version <- 1..8 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("v#{version}"))
    end

    append_foreign(store, stream, 15)

    before_append = fn
      :append, [^stream, 31, _, _] ->
        assert {:ok, %{retained_through: 31}} = Artifact.compact(art, c, id)
        :pass

      _, _ ->
        :pass
    end

    wrapped = %{art | store: CountingStore.wrap(store, self(), before_append)}
    assert {:ok, %{version: 9}} = Artifact.stage(wrapped, c, id, H.input("v9"))

    assert {:ok, %{sequence: 32}} = Store.read(store, :latest_checkpoint, [stream, incremental_key])
    assert {:ok, %{sequence: 31}} = Store.read(store, :latest_checkpoint, [stream, anchor_key])
    observer = self()

    observe_new_floor = fn
      :head, [^stream] ->
        send(observer, :sampled_floor)
        :pass

      :read_checkpoint, [^stream, 31, ^anchor_key] ->
        send(observer, :tried_anchor)
        :pass

      _, _ ->
        :pass
    end

    observed = %{art | store: CountingStore.wrap(store, observer, observe_new_floor)}
    assert {:ok, %{version: 8}} = Artifact.head(observed, c, id)
    assert_received :sampled_floor
    assert_received :tried_anchor
    refute_received :sampled_floor

    append_foreign(store, stream, 14)
    assert {:ok, %{version: 9}} = Artifact.commit(art, c, id, 9)
    assert {:ok, %{sequence: 47}} = Store.read(store, :latest_checkpoint, [stream, anchor_key])
    assert {:ok, %{bytes: "v9"}} = Artifact.get(art, c, id, :head)
  end

  def compact_outcomes(%{art: base}) do
    art = %{base | checkpoint_rows: :never}
    store = art.store
    c = H.caller("compact-outcomes")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    key = CheckpointTree.root_version(:artifact, :anchor)

    assert {:ok, %{version: 1}} = Artifact.put(art, c, id, H.input("v1"))

    refused = fn
      :retain, [^stream, 0, 2, _] -> {:reply, {:error, :unavailable}}
      _, _ -> :pass
    end

    wrapped = %{art | store: CountingStore.wrap(store, self(), refused)}
    assert {:error, :store_unavailable} = Artifact.compact(wrapped, c, id)
    assert {:ok, %{low_water: 0}} = Store.read(store, :head, [stream])
    assert {:ok, %{sequence: 2}} = Store.read(store, :latest_checkpoint, [stream, key])

    append_first = fn
      :retain, [^stream, 0, 2, _] ->
        H.append_foreign!(store, stream)
        :pass

      _, _ ->
        :pass
    end

    wrapped = %{art | store: CountingStore.wrap(store, self(), append_first)}
    assert {:ok, %{retained_through: 2, revision: 2}} = Artifact.compact(wrapped, c, id)
    assert {:ok, %{low_water: 2, revision: 3}} = Store.read(store, :head, [stream])
    assert {:ok, [%{kind: "foreign", sequence: 3}], _} = Store.read(store, :read, [stream, 3, 1])

    retain_first = fn
      :retain, [^stream, 2, 3, _] ->
        H.retain!(store, stream, 3)
        :pass

      _, _ ->
        :pass
    end

    wrapped = %{art | store: CountingStore.wrap(store, self(), retain_first)}
    assert {:error, :contended} = Artifact.compact(wrapped, c, id)
    assert {:ok, %{low_water: 3, revision: 3}} = Store.read(store, :head, [stream])
    assert {:ok, %{version: 1}} = Artifact.head(art, c, id)
  end

  def append_foreign(_store, _stream, 0), do: :ok

  def append_foreign(store, stream, count),
    do: append_specs(store, stream, List.duplicate({"foreign", 1, ~s({"v":1})}, count))

  def append_specs({_, opts} = store, stream, specs) do
    {:ok, head} = Store.read(store, :head, [stream])

    specs
    |> Enum.chunk_every(opts.limits.max_batch_size)
    |> Enum.reduce(head.revision, fn group, expected ->
      {:ok, rows, request} = Record.rows(stream, expected, group, opts.fold, opts.limits)
      {:committed, revision} = Store.write(store, :append, [stream, expected, rows, []], request)
      revision
    end)

    :ok
  end
end

defmodule Elzoo.Artifact.CleanupModel do
  @moduledoc false

  def initial(now, ttl), do: %{now: now, ttl: ttl, versions: %{}, journal: []}

  def create(model, key, bytes, type, created) do
    v = map_size(model.versions) + 1

    data = %{
      key: key,
      bytes: bytes,
      physical: bytes,
      created: created,
      at: created,
      state: :staging,
      ever_committed: false,
      legacy: type == :legacy,
      confirmed: false,
      protected: type == :protected,
      due_at: if(type == :due_put, do: model.now + 1)
    }

    next = model |> put_in([:versions, v], data) |> append(:staged, v, created)

    if type in [:put, :protected, :due_put] do
      next
      |> put_in([:versions, v, :state], :committed)
      |> put_in([:versions, v, :ever_committed], true)
      |> append(:committed, v)
    else
      next
    end
  end

  def append(m, :foreign, nil), do: append(m, :foreign, nil, nil)
  def append(m, kind, v), do: append(m, kind, v, m.now)
  defp append(m, kind, v, at), do: %{m | journal: m.journal ++ [{kind, v, at}]}

  defp due?(m, d) do
    (d.state == :staging and m.now >= d.created + m.ttl) or
      (is_integer(d.due_at) and m.now >= d.due_at)
  end

  # All flags here belong to the caller's observations. The durable absence row can
  # survive a lost reply while this call's acknowledged confirmation list stays empty.
  def clean(m, op, mode, actor) do
    versions = m.versions |> Map.keys() |> Enum.sort()
    last = List.last(versions)

    cond do
      op in [:erase, :abort] and last == nil ->
        {{:error, :not_found}, m}

      op == :abort and m.versions[last].state == :deleted ->
        {{:error, :deleted}, m}

      op == :abort and m.versions[last].state == :committed ->
        {{:error, {:invalid, :state}}, m}

      true ->
        refused =
          for v <- versions,
              op == :erase and actor == :other,
              d = m.versions[v],
              d.protected and d.state == :committed and not due?(m, d),
              into: %{},
              do: {v, :access_denied}

        moved =
          Enum.filter(versions, fn v ->
            d = m.versions[v]

            d.state != :deleted and not Map.has_key?(refused, v) and
              (op == :erase or (op == :abort and v == last) or (op == :reap and due?(m, d)))
          end)

        pending =
          for v <- versions,
              op != :abort,
              d = m.versions[v],
              d.state == :deleted and not d.confirmed,
              do: v

        moved = if mode == :crash_before_delete, do: Enum.take(moved, 4), else: moved

        next =
          Enum.reduce(moved, m, fn v, acc ->
            acc
            |> put_in([:versions, v, :state], :deleted)
            |> put_in([:versions, v, :at], m.now)
            |> append(:deleted, v)
          end)

        settle(next, op, mode, moved, pending, refused)
    end
  end

  defp settle(next, _op, :crash_before_delete, _moved, _pending, _refused), do: {:killed, next}

  defp settle(m, op, mode, moved, pending, refused) do
    outcome = if mode in [:refused, :unknown], do: mode, else: :deleted
    attempted = Enum.sort(moved ++ pending)

    after_bytes =
      if outcome == :deleted do
        Enum.reduce(attempted, m, fn v, acc -> put_in(acc, [:versions, v, :physical], nil) end)
      else
        m
      end

    if mode == :crash_before_confirm do
      {:killed, after_bytes}
    else
      confirmed =
        for v <- attempted,
            outcome == :deleted,
            d = m.versions[v],
            m.now >= d.created + m.ttl and m.now >= d.at,
            do: v

      confirmed = if mode == :lost_confirmation, do: Enum.take(confirmed, 4), else: confirmed

      after_confirmation =
        Enum.reduce(confirmed, after_bytes, fn v, acc ->
          acc |> put_in([:versions, v, :confirmed], true) |> append(:absent, v)
        end)

      lost = mode == :lost_confirmation and confirmed != []
      acknowledged = if lost, do: [], else: confirmed

      common = %{
        object: Map.new(moved, &{&1, outcome}),
        cleanup: Map.new(pending, &{&1, outcome}),
        confirmed: acknowledged
      }

      result =
        case op do
          :abort ->
            {:ok, hd(moved), :deleted, outcome}

          :reap ->
            {:ok, Map.put(common, :reaped, moved)}

          :erase ->
            unsettled =
              for {v, d} <- m.versions,
                  d.state == :deleted and not d.ever_committed and
                    not d.legacy and not d.confirmed and m.now < d.created + m.ttl,
                  do: v

            complete =
              Enum.all?(after_confirmation.versions, fn {v, d} ->
                d.state == :deleted and
                  (d.confirmed or
                     (d.ever_committed and
                        m.now < d.created + m.ttl and v in attempted and outcome == :deleted))
              end) and refused == %{} and not lost

            {:ok,
             Map.merge(common, %{
               refused: refused,
               deleted: moved,
               unsettled: Enum.sort(unsettled),
               complete: complete
             })}
        end

      result =
        if lost and op != :abort do
          {:ok, fields} = result
          reason = {:commit_failed, :indeterminate}

          if op == :reap,
            do: {:ok, Map.put(fields, :confirm_interrupted, reason)},
            else: {:ok, Map.put(fields, :interrupted, reason)}
        else
          result
        end

      {result, after_confirmation}
    end
  end
end

defmodule Elzoo.Artifact.CleanupHistory do
  @moduledoc false
  alias Elzoo.Artifact
  alias Elzoo.Artifact.{CleanupModel, RecordFirstScenarios, TestClock, TestStore}
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.ObjectStore
  import ExUnit.Assertions, only: [flunk: 1]

  @core [:stage, :erase, :expiry]
  @base @core ++ [:put, :abort, :reap, :before_expiry, :late]
  @directed [
    [:stage, :erase, :late, :erase, :expiry, :erase, :erase],
    [:put, :erase, :erase, :expiry, :reap, :reopen, :erase],
    [:stage, :after_window, :crash_before_delete, :expiry, :erase, :after_window, :erase],
    [:put, :erase_refused, :erase],
    [:stage, :expiry, :erase_refused, :reopen, :reap],
    [:stage, :expiry, :erase_unknown, :reopen, :erase],
    [:stage, :erase_unknown, :expiry, :reap],
    [:stage, :expiry, :crash_before_delete, :reopen, :reap],
    [:stage, :expiry, :crash_before_confirm, :reopen, :reap],
    [:put, :expiry, :lost_confirmation, :reopen, :erase],
    [:stage, :put, :stage, :put, :stage, :expiry, :lost_confirmation, :reopen, :erase],
    [:protected, :switch, :erase],
    [:protected, :stage, :expiry, :switch, :erase, :erase],
    [:protected, :stage, :switch, :erase, :switch, :erase],
    [:stage, :put, :stage, :put, :stage, :expiry, :batch_erase, :erase],
    [:stage, :expiry, :erase_wins],
    [:stage, :expiry, :reap_wins],
    [:put, :retry_exhausted, :erase],
    [:legacy, :erase, :expiry, :erase],
    [:due_put, :expiry, :reap, :reap]
  ]

  def run(adapter, fx, file) do
    seed = System.get_env("ELZOO_CLEANUP_SEED", "614") |> String.to_integer()
    :rand.seed(:exsss, {614, seed, 1})
    soak = System.get_env("ELZOO_CLEANUP_SOAK") == "1"
    alphabet = if adapter == :memory, do: @base, else: @core
    singles = Enum.map(alphabet, &[&1])
    pairs = for a <- alphabet, b <- alphabet, do: [a, b]

    triples =
      if adapter == :memory, do: for(a <- @core, b <- @core, c <- @core, do: [a, b, c]), else: []

    {n, k} =
      case {adapter, soak} do
        {:memory, true} -> {16, 12}
        {:sql, false} -> {0, 6}
        _ -> {6, 6}
      end

    histories =
      case System.get_env("ELZOO_CLEANUP_REPLAY") do
        nil ->
          random = for _ <- List.duplicate(:run, n), do: for(_ <- 1..k, do: Enum.random(@base))
          singles ++ pairs ++ triples ++ @directed ++ random

        s ->
          known = @base ++ List.flatten(@directed)

          [
            Enum.map(String.split(s, ",", trim: true), fn name ->
              Enum.find(known, &(Atom.to_string(&1) == name)) ||
                flunk("unknown cleanup command #{name}")
            end)
          ]
      end

    start = System.monotonic_time(:millisecond)

    for trace <- histories do
      case trial(fx, trace) do
        :ok ->
          :ok

        {:failure, tag, _, _} ->
          minimal = shrink(fx, tag, trace)
          {:failure, ^tag, wanted, observed} = trial(fx, minimal)

          flunk(
            "seed=#{seed} invariant=#{inspect(tag)} minimal=#{inspect(minimal)} expected=#{inspect(wanted, limit: 12)} observed=#{inspect(observed, limit: 12)}\nELZOO_CLEANUP_SEED=#{seed} ELZOO_CLEANUP_REPLAY=#{Enum.join(minimal, ",")} mix test --only cleanup_#{adapter}_history #{file}"
          )
      end
    end

    IO.puts(
      "ELZOO cleanup #{adapter} histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
    )
  end

  defp shrink(fx, tag, trace) do
    shorter =
      Enum.find_value(Enum.with_index(trace), fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failure, ^tag, _, _}, trial(fx, candidate)), do: candidate
      end)

    if shorter, do: shrink(fx, tag, shorter), else: trace
  end

  defp expect(_, same, same), do: :ok
  defp expect(tag, wanted, actual), do: throw({:failure, tag, wanted, actual})

  defp trial(fx, trace) do
    tenant = "cleanup-" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)
    id = "versions"

    ctx =
      Map.merge(fx, %{
        id: id,
        owner: H.caller(tenant, principal: "owner"),
        other: H.caller(tenant, principal: "other"),
        actor: :owner,
        prefix: "artifacts/#{tenant}/#{id}/",
        stream: "artifact/#{tenant}/#{id}"
      })

    :ok = TestClock.set(ctx.clock, H.epoch())
    m = CleanupModel.initial(H.epoch(), ctx.art.staging_ttl_ms)

    try do
      observe(ctx, m)

      Enum.reduce(trace, {ctx, m}, fn command, {ctx, m} ->
        {ctx, next} = step(command, ctx, m)
        observe(ctx, next)
        {ctx, next}
      end)

      :ok
    rescue
      e ->
        [{mod, fun, _, _} | _] = __STACKTRACE__
        {:failure, {:exception, mod, fun, e.__struct__}, :returned, :raised}
    catch
      {:failure, _, _, _} = failure -> failure
    after
      for key <- keys(ctx), do: ObjectStore.delete(ctx.object_store, key)
    end
  end

  defp keys(ctx) do
    %{status: :listed, keys: keys} = ObjectStore.list(ctx.object_store, ctx.prefix, page_size: 1000)
    Enum.sort(keys)
  end

  defp step(type, ctx, m) when type in [:stage, :put, :protected, :due_put, :legacy] do
    version = map_size(m.versions) + 1
    bytes = if type in [:stage, :legacy], do: "stage", else: "published"

    key =
      if type == :legacy do
        key = RecordFirstScenarios.legacy_stage!(ctx, ctx.owner, ctx.id, version, bytes)
        %{status: :committed} = ObjectStore.put(ctx.object_store, key, bytes)
        key
      else
        options =
          case type do
            :protected ->
              [access: %{tenant: ctx.owner.tenant, principals: [ctx.owner.principal], scopes: :any}]

            :due_put ->
              [retain_until_unix_ms: m.now + 1]

            _ ->
              []
          end

        op = if type == :stage, do: :stage, else: :put
        result = apply(Artifact, op, [ctx.art, ctx.owner, ctx.id, H.input(bytes, options)])
        state = if type == :stage, do: :staging, else: :committed
        expect(:creation, {:ok, version, state}, reply(result))
        {:ok, rec} = result
        rec.object_key
      end

    {ctx, CleanupModel.create(m, key, bytes, type, if(type == :legacy, do: H.epoch(), else: m.now))}
  end

  defp step(event, ctx, m) when event in [:before_expiry, :expiry, :after_window] do
    offset = %{before_expiry: -1, expiry: 0, after_window: 1}[event]
    now = H.epoch() + m.ttl + offset
    TestClock.set(ctx.clock, now)
    {ctx, %{m | now: now}}
  end

  defp step(:switch, ctx, m),
    do: {%{ctx | actor: if(ctx.actor == :owner, do: :other, else: :owner)}, m}

  defp step(:reopen, ctx, m) do
    {:ok, art} =
      Artifact.new(
        store: ctx.store,
        object_store: ctx.object_store,
        clock: {:manual, ctx.clock},
        staging_ttl_ms: m.ttl
      )

    {%{ctx | art: art}, m}
  end

  defp step(:late, ctx, m) do
    candidates =
      for {v, d} <- m.versions,
          d.state == :deleted and not d.confirmed and not d.ever_committed and
            m.now < d.created + m.ttl,
          do: v

    if v = Enum.max(candidates, fn -> nil end) do
      data = m.versions[v]
      %{status: :committed} = ObjectStore.put(ctx.object_store, data.key, data.bytes)
      {ctx, put_in(m, [:versions, v, :physical], data.bytes)}
    else
      {ctx, m}
    end
  end

  defp step(op, ctx, m) when op in [:abort, :erase, :reap] do
    {wanted, next} = CleanupModel.clean(m, op, :ok, ctx.actor)
    expect({:cleanup_reply, op}, wanted, invoke(op, ctx, m))
    {ctx, next}
  end

  defp step(event, ctx, m) when event in [:erase_refused, :erase_unknown] do
    {cfg, pid} = H.fake_s3()
    mode = if event == :erase_refused, do: :refused, else: :unknown

    try do
      H.fake_fail(pid, :delete, if(mode == :refused, do: 403, else: 503))
      {wanted, next} = CleanupModel.clean(m, :erase, mode, ctx.actor)
      actual = invoke(:erase, %{ctx | art: %{ctx.art | object_store: cfg}}, m)
      expect({:object_failure, mode}, wanted, actual)

      versions =
        case wanted do
          {:ok, r} -> Map.keys(r.object) ++ Map.keys(r.cleanup)
          _ -> []
        end

      requests = for {"delete", key} <- H.fake_requests(pid), do: key

      expect(
        :requested_deletions,
        Enum.sort(Enum.map(versions, &m.versions[&1].key)),
        Enum.sort(requests)
      )

      {ctx, next}
    after
      GenServer.stop(pid)
    end
  end

  defp step(:lost_confirmation, ctx, m) do
    hook = fn stream, rev, entries ->
      if stream == ctx.stream and hd(entries).kind == "artifact_absent" do
        {:committed, _} = append(ctx, rev, entries)
        {:reply, {:indeterminate, %{cause: :timeout}}}
      else
        :pass
      end
    end

    {wanted, next} = CleanupModel.clean(m, :erase, :lost_confirmation, ctx.actor)
    expect(:confirmation_ack, wanted, invoke(:erase, hooked(ctx, hook), m))
    {ctx, next}
  end

  defp step(event, ctx, m) when event in [:crash_before_delete, :crash_before_confirm] do
    {normal, _} = CleanupModel.clean(m, :erase, :ok, ctx.actor)

    applies =
      case normal do
        {:ok, r} when event == :crash_before_delete -> r.deleted != []
        {:ok, r} -> r.confirmed != []
        _ -> false
      end

    if applies do
      {:killed, next} = CleanupModel.clean(m, :erase, event, ctx.actor)
      ref = make_ref()
      owner = self()

      hook = fn stream, rev, entries ->
        cut =
          (event == :crash_before_delete and hd(entries).kind == "artifact_deleted") or
            (event == :crash_before_confirm and hd(entries).kind == "artifact_absent")

        if stream == ctx.stream and cut do
          if event == :crash_before_delete, do: {:committed, _} = append(ctx, rev, entries)
          send(owner, {ref, :paused})

          receive do
            {^ref, :go} -> :pass
          end
        else
          :pass
        end
      end

      {pid, mon} = spawn_monitor(fn -> invoke(:erase, hooked(ctx, hook), m) end)

      try do
        receive do
          {^ref, :paused} -> observe(ctx, next)
        after
          5_000 -> expect(:crash_barrier, :entered, :missing)
        end
      after
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^mon, :process, ^pid, reason} -> expect(:caller_down, :killed, reason)
        after
          5_000 -> expect(:caller_down, :killed, :still_running)
        end
      end

      {ctx, next}
    else
      {ctx, m}
    end
  end

  defp step(:batch_erase, ctx, m) do
    ref = make_ref()
    owner = self()

    hook = fn stream, _, entries ->
      if stream == ctx.stream, do: send(owner, {ref, hd(entries).kind, length(entries)})
      :pass
    end

    {wanted, next} = CleanupModel.clean(m, :erase, :ok, ctx.actor)
    expect(:batch_reply, wanted, invoke(:erase, hooked(ctx, hook), m))

    wanted_batches =
      case wanted do
        {:ok, r} ->
          for {kind, vs} <- [{"artifact_deleted", r.deleted}, {"artifact_absent", r.confirmed}],
              batch <- Enum.chunk_every(vs, 4),
              do: {kind, length(batch)}

        _ ->
          []
      end

    expect(:write_batches, wanted_batches, drain(ref))
    {ctx, next}
  end

  defp step(:retry_exhausted, ctx, m) do
    if match?([%{state: :committed, protected: false}], Map.values(m.versions)) do
      ref = make_ref()
      owner = self()

      hook = fn stream, rev, entries ->
        if stream == ctx.stream and hd(entries).kind == "artifact_deleted" do
          H.append_foreign!(ctx.store, stream)
          send(owner, {ref, :revision, rev})
        end

        :pass
      end

      rev = length(m.journal)

      wanted = %{
        deleted: [],
        object: %{},
        cleanup: %{},
        confirmed: [],
        refused: %{},
        unsettled: [],
        complete: false,
        interrupted: {:commit_failed, %{expected: rev + 2, observed: rev + 3}}
      }

      expect(:spent_retries, {:ok, wanted}, invoke(:erase, hooked(ctx, hook), m))
      expect(:retry_revisions, for(i <- rev..(rev + 2), do: {:revision, i}), drain(ref))
      next = Enum.reduce(1..3, m, fn _, acc -> CleanupModel.append(acc, :foreign, nil) end)
      {ctx, next}
    else
      {ctx, m}
    end
  end

  defp step(order, ctx, m) when order in [:erase_wins, :reap_wins] do
    if map_size(m.versions) == 1 and m.versions[1].state == :staging and
         m.now >= m.versions[1].created + m.ttl do
      {ctx, race(order, ctx, m)}
    else
      {ctx, m}
    end
  end

  defp race(order, ctx, m) do
    ref = make_ref()
    owner = self()

    tasks =
      for op <- [:erase, :reap], into: %{} do
        hook = fn stream, rev, entries ->
          if stream == ctx.stream and hd(entries).kind == "artifact_deleted" and !Process.get(ref) do
            Process.put(ref, true)
            send(owner, {ref, op, rev})

            receive do
              {^ref, :go} -> :ok
            after
              5000 -> raise "cleanup barrier expired"
            end
          end

          :pass
        end

        {op, Task.async(fn -> invoke(op, hooked(ctx, hook), m) end)}
      end

    try do
      rev = length(m.journal)

      for op <- [:erase, :reap] do
        receive do
          {^ref, ^op, seen} -> expect(:race_revision, rev, seen)
        after
          4000 -> expect(:race_barrier, :entered, :missing)
        end
      end

      observe(ctx, m)
      {winner, loser} = if order == :erase_wins, do: {:erase, :reap}, else: {:reap, :erase}
      {wanted, next} = CleanupModel.clean(m, winner, :ok, ctx.actor)
      send(tasks[winner].pid, {ref, :go})
      expect(:winning_cleaner, wanted, Task.await(tasks[winner]))
      observe(ctx, next)

      wanted =
        if loser == :erase do
          {reply, _} = CleanupModel.clean(next, :erase, :ok, ctx.actor)
          reply
        else
          reason = {:commit_failed, %{expected: rev, observed: length(next.journal)}}

          {:ok,
           %{reaped: [], object: %{}, cleanup: %{}, confirmed: [], interrupted: {:error, reason}}}
        end

      send(tasks[loser].pid, {ref, :go})
      expect(:stale_cleaner, wanted, Task.await(tasks[loser]))
      next
    after
      Enum.each(tasks, fn {_, task} -> Task.shutdown(task, :brutal_kill) end)
    end
  end

  defp drain(ref) do
    receive do
      {^ref, kind, n} -> [{kind, n} | drain(ref)]
    after
      0 -> []
    end
  end

  defp hooked(ctx, hook), do: %{ctx | art: %{ctx.art | store: TestStore.wrap(ctx.store, hook)}}

  defp append(%{store: {mod, _} = store, stream: stream}, rev, entries),
    do: mod.append(store, stream, rev, entries, [])

  defp invoke(:erase, ctx, _), do: Artifact.delete_all(ctx.art, ctx[ctx.actor], ctx.id)
  defp invoke(:reap, ctx, _), do: Artifact.reap(ctx.art, ctx[ctx.actor], ctx.id)

  defp invoke(:abort, ctx, m),
    do:
      reply(
        Artifact.abort(ctx.art, ctx[ctx.actor], %{
          artifact_id: ctx.id,
          version: max(1, map_size(m.versions))
        })
      )

  defp reply({:ok, %{record: r, object: o}}), do: {:ok, r.version, r.state, o}
  defp reply({:ok, %{version: v, state: s}}), do: {:ok, v, s}
  defp reply(x), do: x

  defp observe(ctx, m) do
    {rows, head} = H.stream_rows(ctx.store, ctx.stream)
    expect(:revision, length(m.journal), head.revision)

    actual =
      for {row, seq} <- Enum.with_index(rows, 1) do
        expect(:row_identity, {ctx.stream, seq, 1}, {row.stream, row.sequence, row.schema_version})

        if row.kind == "foreign" do
          {:foreign, nil, nil}
        else
          p = Jason.decode!(row.payload)
          v = p["version"]
          d = Map.fetch!(m.versions, v)

          expect(
            :row_key,
            {ctx.owner.tenant, ctx.id, d.key},
            {p["tenant"], p["artifact_id"], p["object_key"]}
          )

          case row.kind do
            "artifact_absent" ->
              expect(:confirmed_delete, "deleted", p["observed"])
              {:absent, v, p["at"]}

            kind ->
              {event, state} =
                %{
                  "artifact_staged" => {:staged, "staging"},
                  "artifact_committed" => {:committed, "committed"},
                  "artifact_deleted" => {:deleted, "deleted"}
                }[kind]

              expect(:row_state, state, p["state"])
              {event, v, p["state_at"]}
          end
        end
      end

    expect(:durable_history, m.journal, actual)

    expect(
      :physical_keys,
      Enum.sort(for {_, d} <- m.versions, d.physical != nil, do: d.key),
      keys(ctx)
    )

    for {v, d} <- m.versions do
      physical =
        case ObjectStore.get(ctx.object_store, d.key) do
          %{status: :found, body: body} -> body
          %{status: :absent} -> nil
        end

      expect(:physical_bytes, d.physical, physical)
      status = Artifact.status(ctx.art, ctx.owner, %{artifact_id: ctx.id, version: v})

      expect(
        :public_status,
        {:ok, v, d.state, if(d.physical, do: :verified, else: :absent)},
        reply(status)
      )
    end

    live = for {v, d} <- m.versions, d.state == :committed, do: v
    head_reply = if live == [], do: {:error, :not_found}, else: {:ok, Enum.max(live), :committed}
    expect(:live_head, head_reply, reply(Artifact.head(ctx.art, ctx.owner, ctx.id)))
  end
end

defmodule Elzoo.Artifact.SelectiveScenarios do
  @moduledoc false
  import ExUnit.Assertions

  alias Elzoo.Artifact
  alias Elzoo.Artifact.{CheckpointScenarios, CheckpointTree, CountingStore, Record}
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.DurableLog.Store

  def read_cost(%{art: base}, version_count, depth) do
    reference = H.memory(object_store: base.object_store).art
    reference = %{reference | checkpoint_rows: :never}
    seeded_staging = 10

    {art, c, id, stream, revision} =
      packed_seed(base, version_count, "selective-cost",
        staged: seeded_staging,
        reference: reference.store
      )

    store = art.store

    newest = version_count + 1
    assert {:ok, %{version: ^newest}} = Artifact.put(art, c, id, H.input("newest"))
    assert {:ok, _} = Artifact.delete(art, c, id, 2)
    {counted, trace} = observe_loads(art, stream)
    tail_start = revision + 1
    {full_nodes, full_chunks} = if version_count == 40, do: {3, 5}, else: {35, 100}

    assert_decodes(full_nodes, version_count, 3, fn ->
      assert {:ok, records} = Artifact.versions(counted, c, id)
      assert length(records) == newest
    end)

    assert_loads(stream, trace, tail_start, full_nodes + full_chunks - 1, [3])

    for {run, expected} <- [
          {fn -> Artifact.head(counted, c, id) end, &match?({:ok, %{version: ^newest}}, &1)},
          {fn -> Artifact.get(counted, c, id, :head) end, &match?({:ok, %{bytes: "newest"}}, &1)},
          {fn -> Artifact.get(counted, c, id, 1) end, &match?({:ok, %{bytes: "first"}}, &1)},
          {fn -> Artifact.status(counted, c, %{artifact_id: id, version: 5}) end,
           &match?({:ok, %{record: %{version: 5}}}, &1)},
          {fn -> Artifact.list(counted, c, 1, nil) end,
           &match?({:ok, %{entries: [%{head: %{version: ^newest}}], cursor: nil}}, &1)}
        ] do
      assert_decodes(depth, 8, 3, fn -> assert expected.(run.()) end)
      assert_loads(stream, trace, tail_start, depth, [3])
    end

    commit_version = newest + 1

    assert_decodes(depth, 8, 4, fn ->
      assert {:ok, %{version: ^commit_version}} = Artifact.stage(counted, c, id, H.input("commit"))
    end)

    assert_loads(stream, trace, tail_start, depth, [3])

    assert_decodes(depth, 8, 5, fn ->
      assert {:ok, %{version: ^commit_version}} = Artifact.commit(counted, c, id, commit_version)
    end)

    assert_loads(stream, trace, tail_start, depth, [4])

    fresh_staging = commit_version + 1

    assert_decodes(depth, 8, 6, fn ->
      assert {:ok, %{version: ^fresh_staging}} = Artifact.stage(counted, c, id, H.input("staged"))
    end)

    assert_loads(stream, trace, tail_start, depth, [5])

    assert_decodes(depth, 16, 7, fn ->
      assert {:ok, %{record: %{version: ^seeded_staging, state: :deleted}}} =
               Artifact.abort(counted, c, %{artifact_id: id, version: seeded_staging})
    end)

    assert_loads(stream, trace, tail_start, depth + 1, [6])

    assert_decodes(depth, 16, 8, fn ->
      assert {:ok, _} = Artifact.delete(counted, c, id, 11)
    end)

    assert_loads(stream, trace, tail_start, depth + 1, [7])

    next = fresh_staging + 1

    assert_decodes(3 * depth, 48, 27, fn ->
      assert {:ok, %{version: ^next}} = Artifact.new_version(counted, c, id, H.input("next"))
    end)

    assert_loads(stream, trace, tail_start, depth + 1, [8, 8, 9])

    latest = next + 1

    assert_decodes(2 * depth, 32, 23, fn ->
      assert {:ok, %{version: ^latest}} = Artifact.put(counted, c, id, H.input("latest"))
    end)

    assert_loads(stream, trace, tail_start, depth + 1, [10, 11])

    CheckpointScenarios.append_foreign(store, stream, 3)
    staged = latest + 1

    assert_decodes(2 * depth - 1, 24, 16, fn ->
      assert {:ok, %{version: ^staged}} = Artifact.stage(counted, c, id, H.input("staged"))
    end)

    assert_loads(stream, trace, tail_start, 2 * depth + 1, [15])

    checkpoint_revision = revision + 16

    assert {:ok, %{sequence: ^checkpoint_revision} = checkpoint} =
             Store.read(store, :latest_checkpoint, [stream, Artifact.checkpoint_version()])

    assert {:ok, %{version: ^latest}} =
             read_from(art, stream, checkpoint_revision, &Artifact.head(&1, c, id))

    assert {:ok, versions} =
             read_from(art, stream, checkpoint_revision, &Artifact.versions(&1, c, id))

    {:ok, head} = Store.read(store, :head, [stream])
    scope = %{tenant: c.tenant, artifact_id: id}
    anchor = CheckpointTree.root_version(:artifact, :anchor)

    assert {:ok, %{sequence: ^revision} = previous} =
             Store.read(store, :latest_checkpoint, [stream, anchor])

    assert {:ok, old_tree} = CheckpointTree.load(store, stream, scope, :artifact, previous, head)
    assert {:ok, new_tree} = CheckpointTree.load(store, stream, scope, :artifact, checkpoint, head)
    assert leaf_at(new_tree, 17).entry == leaf_at(old_tree, 17).entry

    copy_visible_rows(store, reference.store, stream)
    assert {:ok, ^versions} = Artifact.versions(reference, c, id)
    assert length(versions) == staged
  end

  def right_edge_failure(%{art: base}) do
    {art, caller, id, stream, revision} = packed_seed(base, 40, "selective-edge-failure")
    store = art.store
    scope = %{tenant: caller.tenant, artifact_id: id}
    key = CheckpointTree.root_version(:artifact, :anchor)
    assert {:ok, checkpoint} = Store.read(store, :latest_checkpoint, [stream, key])
    {:ok, head} = Store.read(store, :head, [stream])
    assert {:ok, root} = CheckpointTree.load(store, stream, scope, :artifact, checkpoint, head)
    edge = CheckpointTree.child_version(:artifact, leaf_at(root, 40).entry.index)
    CheckpointScenarios.append_foreign(store, stream, 15)
    observer = self()
    failed = make_ref()

    fail_once = fn
      :read_checkpoint, [^stream, sequence, key] ->
        send(observer, {:edge_path_read, sequence, key})

        if key == edge and is_nil(Process.get(failed)) do
          Process.put(failed, true)
          {:reply, {:error, :unavailable}}
        else
          :pass
        end

      _, _ ->
        :pass
    end

    wrapped = %{art | store: CountingStore.wrap(store, observer, fail_once)}
    assert {:ok, %{version: 41}} = Artifact.stage(wrapped, caller, id, H.input("committed append"))
    assert Process.get(failed)
    assert_received {:edge_path_read, ^revision, _parent}
    assert_received {:edge_path_read, ^revision, ^edge}
    refute_received {:edge_path_read, _, _}
    refute_received {:checkpoint_write, %{stream: ^stream}}

    assert {:ok, :none} =
             Store.read(store, :latest_checkpoint, [stream, Artifact.checkpoint_version()])

    assert {:ok, %{record: %{state: :staging}, object: :verified}} =
             Artifact.status(art, caller, %{artifact_id: id, version: 41})

    assert {:ok, %{version: 42}} = Artifact.stage(art, caller, id, H.input("new attempt"))

    assert {:ok, %{version: 40}} =
             read_from(art, stream, revision + 17, &Artifact.head(&1, caller, id))
  end

  def right_edge_retention(%{art: base}) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 4, checkpoint_fanout: 2}
    store = art.store
    caller = H.caller("selective-deep-retention-#{Record.stage_segment()}")
    id = "artifact"
    stream = Record.stream(caller.tenant, id)
    scope = %{tenant: caller.tenant, artifact_id: id}
    anchor_key = CheckpointTree.root_version(:artifact, :anchor)
    incremental_key = CheckpointTree.root_version(:artifact, :incremental)
    assert {:ok, first} = Artifact.put(art, caller, id, H.input("first"))

    records =
      for version <- 2..16, into: %{1 => first} do
        key = Record.object_key(caller.tenant, id, version, first.sha256)
        {version, %{first | version: version, object_key: key}}
      end

    initial =
      Enum.flat_map(2..16, fn version ->
        record = records[version]
        staged = {Record.staged(), 1, Record.payload(%{record | state: :staging})}
        committed = {Record.committed(), 1, Record.payload(record)}
        if version <= 4, do: [staged, committed], else: [staged]
      end)

    CheckpointScenarios.append_specs(store, stream, initial)
    assert {:ok, %{retained_through: 20}} = Artifact.compact(art, caller, id)

    deleted = fn version ->
      {Record.deleted(), 1, Record.payload(%{records[version] | state: :deleted})}
    end

    tail =
      [deleted.(1), deleted.(3)] ++
        Enum.flat_map(5..10, fn version ->
          [{Record.committed(), 1, Record.payload(records[version])}, deleted.(version)]
        end) ++ [{Record.committed(), 1, Record.payload(records[11])}]

    CheckpointScenarios.append_specs(store, stream, tail)

    compact_before_append = fn
      :append, [^stream, 35, _, _] ->
        assert {:ok, %{retained_through: 35}} = Artifact.compact(art, caller, id)
        :pass

      _, _ ->
        :pass
    end

    racing = %{art | store: CountingStore.wrap(store, self(), compact_before_append)}

    assert {:ok, %{record: %{version: 11, state: :deleted}}} =
             Artifact.delete(racing, caller, id, 11)

    assert {:ok, %{low_water: 35, revision: 36} = head} = Store.read(store, :head, [stream])

    assert {:ok, %{sequence: 36} = checkpoint} =
             Store.read(store, :latest_checkpoint, [stream, incremental_key])

    # Both immediate links are current. The full read fails on a deeper
    # retained link and the ordinary head still loads from the left.
    assert {:ok, %{node: root}} =
             CheckpointTree.open(store, stream, scope, :artifact, checkpoint, head)

    assert root.level == 1
    assert Enum.map(root.entries, & &1.sequence) == [36, 36]
    assert :invalid = CheckpointTree.load(store, stream, scope, :artifact, checkpoint, head)
    assert {:ok, %{version: 4}} = Artifact.head(art, caller, id)

    for version <- 17..24 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, caller, id, H.input("next"))
    end

    assert {:ok, %{low_water: 35, revision: 52}} = Store.read(store, :head, [stream])
    assert {:ok, %{sequence: 52}} = Store.read(store, :latest_checkpoint, [stream, anchor_key])

    assert {:ok, versions} = read_from(art, stream, 52, &Artifact.versions(&1, caller, id))
    assert Enum.map(versions, & &1.version) == Enum.to_list(1..24)
  end

  def threshold_root(%{art: base}) do
    {art, caller, id, stream, revision} = packed_seed(base, 40, "selective-threshold-root")
    CheckpointScenarios.append_foreign(art.store, stream, 15)
    assert {:ok, %{version: 41}} = Artifact.stage(art, caller, id, H.input("threshold"))
    target = revision + 16

    assert {:ok, %{sequence: ^target}} =
             Store.read(art.store, :latest_checkpoint, [stream, Artifact.checkpoint_version()])

    assert {:ok, %{version: 40}} = read_from(art, stream, target, &Artifact.head(&1, caller, id))
  end

  defp leaf_at(%{children: children}, version) do
    child = Enum.find(children, &(&1.entry.first <= version and version <= &1.entry.last))
    leaf_at(child, version)
  end

  defp leaf_at(%{values: _} = child, _version), do: child

  defp read_from(art, stream, sequence, run) do
    {observed, ref} = observe_loads(art, stream)
    result = run.(observed)
    assert_received {:artifact_rows_start, ^ref, ^sequence, 1}
    refute_received {:artifact_rows_start, ^ref, _, _}
    assert_received {:artifact_checkpoint_read, ^ref, ^sequence, _version}
    result
  end

  defp observe_loads(art, stream) do
    observer = self()
    ref = make_ref()

    observe = fn
      :read, [^stream, from, limit] ->
        send(observer, {:artifact_rows_start, ref, from, limit})
        :pass

      :read_checkpoint, [^stream, sequence, version] ->
        send(observer, {:artifact_checkpoint_read, ref, sequence, version})
        :pass

      _, _ ->
        :pass
    end

    {%{art | store: CountingStore.wrap(art.store, observer, observe)}, ref}
  end

  defp copy_visible_rows(source, target, stream) do
    assert {:ok, %{low_water: floor, revision: revision}} = Store.read(source, :head, [stream])

    for from <- (floor + 1)..revision//1_000 do
      limit = min(1_000, revision - from + 1)
      assert {:ok, rows, _} = Elzoo.DurableLog.read(source, stream, from, limit)
      assert length(rows) == limit
      specs = Enum.map(rows, &{&1.kind, &1.schema_version, &1.payload})
      CheckpointScenarios.append_specs(target, stream, specs)
    end
  end

  def tail_cost(%{art: base}, version_count, branch_nodes) do
    {art, c, id, stream, _revision} = packed_seed(base, version_count)
    assert {:ok, records} = Artifact.versions(art, c, id)

    touched = for start <- 0..4, offset <- 2..4, do: start * 8 + offset

    specs =
      for record <- records, record.version in touched do
        {Record.deleted(), 1, Record.payload(%{record | state: :deleted})}
      end

    assert length(specs) == 15
    CheckpointScenarios.append_specs(art.store, stream, specs)
    counted = %{art | store: CountingStore.wrap(art.store, self())}
    checkpoints = 5 + branch_nodes

    assert_decodes(branch_nodes + 1, 40, 15, fn ->
      assert {:ok, %{record: %{version: 1, state: :committed}}} =
               Artifact.status(counted, c, %{artifact_id: id, version: 1})
    end)

    assert_received {:store, :head, ^stream}
    for _ <- 1..2, do: assert_received({:store, :latest_checkpoint, ^stream})
    for _ <- 1..checkpoints, do: assert_received({:store, :read_checkpoint, ^stream})
    assert_received {:store, :read, ^stream, 15}
    refute_received {:store, _, ^stream}
    refute_received {:store, :read, ^stream, _}
  end

  def sweep_cost(%{art: base}, version_count, depth) do
    label = "selective-sweep-" <> Record.stage_segment()
    {art, c, id, stream, _revision} = packed_seed(base, version_count, label)
    assert {:ok, %{record: first}} = Artifact.get(art, c, id, 1)
    assert {:ok, _} = Artifact.delete(art, c, id, 9)

    prefix = "artifacts/#{c.tenant}/#{id}/"
    other_hash = Record.content_hash(1, "different")
    staged = String.duplicate("a", 32)
    legacy = &Record.object_key(c.tenant, id, &1, &2)
    current = &Record.object_key(c.tenant, id, &1, &2, staged)
    deleted = legacy.(9, first.sha256)
    recorded = legacy.(17, first.sha256)
    future = version_count + 1
    claimable = legacy.(future, first.sha256)

    orphans = [
      legacy.(9, other_hash),
      current.(1, other_hash),
      current.(future, first.sha256),
      prefix <> "unparseable"
    ]

    for key <- [deleted, recorded, claimable | orphans] do
      assert %{status: :committed} = Elzoo.ObjectStore.put(art.object_store, key, "first")
    end

    counted = %{art | store: CountingStore.wrap(art.store, self())}

    assert {:ok, %{deleted: outcomes, kept: 4, continuation: nil}} =
             Artifact.sweep_unrecorded(counted, c, id, page_size: 10)

    assert MapSet.new(Map.keys(outcomes)) == MapSet.new(orphans)
    assert Enum.all?(Map.values(outcomes), &(&1 in [:deleted, :absent]))
    assert %{status: :listed, keys: remaining} = Elzoo.ObjectStore.list(art.object_store, prefix)
    assert MapSet.new(remaining) == MapSet.new([first.object_key, deleted, recorded, claimable])

    for _ <- 1..2, do: assert_received({:store, :head, ^stream})
    for _ <- 1..4, do: assert_received({:store, :latest_checkpoint, ^stream})
    for _ <- 1..(2 * depth + 2), do: assert_received({:store, :read_checkpoint, ^stream})
    for _ <- 1..2, do: assert_received({:store, :read, ^stream, 1})
    refute_received {:store, _, ^stream}
    refute_received {:store, :read, ^stream, _}
  end

  defp assert_decodes(nodes, records, rows, run) do
    traces = [
      {{Elzoo.Artifact.CheckpointTree, :decode_node, 1}, nodes},
      {{Record, :checkpoint_record, 1}, records},
      {{Record, :event, 2}, rows}
    ]

    for {mfa, _} <- traces, do: assert(:erlang.trace_pattern(mfa, true, [:call_count]) == 1)

    try do
      run.()

      for {mfa, calls} <- traces,
          do: assert(:erlang.trace_info(mfa, :call_count) == {:call_count, calls})
    after
      for {mfa, _} <- traces, do: :erlang.trace_pattern(mfa, false, [:call_count])
    end
  end

  defp assert_loads(stream, ref, tail_start, path_reads, tails) do
    for rows <- tails do
      assert_received {:store, :head, ^stream}
      for _ <- 1..2, do: assert_received({:store, :latest_checkpoint, ^stream})
      assert_received {:store, :read, ^stream, ^rows}
      assert_received {:artifact_rows_start, ^ref, ^tail_start, ^rows}

      checkpoints =
        for _ <- 1..path_reads do
          assert_received {:store, :read_checkpoint, ^stream}
          assert_received {:artifact_checkpoint_read, ^ref, sequence, version}
          {sequence, version}
        end

      assert length(Enum.uniq(checkpoints)) == path_reads
    end

    refute_received {:store, _, ^stream}
    refute_received {:store, :read, ^stream, _}
    refute_received {:artifact_rows_start, ^ref, _, _}
    refute_received {:artifact_checkpoint_read, ^ref, _, _}
  end

  defp packed_seed(base, version_count, label \\ "selective-cost", opts \\ []) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 8, checkpoint_fanout: 4}
    store = art.store
    c = H.caller("#{label}-#{version_count}")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    assert {:ok, first} = Artifact.put(art, c, id, H.input("first"))

    specs =
      Enum.flat_map(2..version_count, fn version ->
        key = Record.object_key(c.tenant, id, version, first.sha256)
        committed = %{first | version: version, object_key: key}
        staging = %{committed | state: :staging}

        staged = {Record.staged(), 1, Record.payload(staging)}

        if version == opts[:staged],
          do: [staged],
          else: [staged, {Record.committed(), 1, Record.payload(committed)}]
      end)

    CheckpointScenarios.append_specs(store, stream, specs)
    if reference = opts[:reference], do: copy_visible_rows(store, reference, stream)
    revision = 2 + length(specs)
    assert {:ok, %{retained_through: ^revision}} = Artifact.compact(art, c, id)

    {art, c, id, stream, revision}
  end
end

defmodule Elzoo.Artifact.IndexHistory do
  @moduledoc false
  alias Elzoo.Artifact
  alias Elzoo.Artifact.CountingStore
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.ObjectStore
  import ExUnit.Assertions, only: [flunk: 1]

  @core [:stage_a, :stage_b, :commit_a]
  @base @core ++ [:commit_b, :delete_a, :next, :switch, :reopen]
  @directed [
    [:stage_a, :stage_b, :commit_b, :commit_a, :switch, :next, :next],
    [:stage_b, :stage_a, :commit_a, :commit_b, :stage_b, :next, :next],
    [:stage_a, :stage_b, :commit_b, :commit_a, :stage_a, :commit_a, :next],
    [:stage_a, :stage_b, :commit_b, :commit_a, :delete_a, :next, :next],
    [:stage_a, :stage_b, :commit_b, :next, :next],
    [:refuse_index, :commit_a, :reopen, :stage_a, :next],
    [:lose_index, :commit_a, :reopen, :stage_a, :next, :commit_a, :reopen],
    [:kill_index, :reopen, :commit_a, :stage_a, :commit_a, :next],
    [:a_first, :commit_a, :commit_b, :stage_b, :next],
    [:b_first, :commit_b, :commit_a, :stage_a, :next],
    [:stage_a, :commit_a, :stage_b, :commit_b, :detail_failure, :reopen, :next],
    [:stage_a, :commit_a, :index_failure, :reopen, :next]
  ]

  def run(adapter, fx, file) do
    seed = String.to_integer(System.get_env("ELZOO_ARTIFACT_INDEX_SEED", "617"))
    :rand.seed(:exsss, {617, seed, 1})
    alphabet = if adapter == :memory, do: @base, else: @core
    pairs = for a <- alphabet, b <- alphabet, do: [a, b]

    triples =
      if adapter == :memory, do: for(a <- @core, b <- @core, c <- @core, do: [a, b, c]), else: []

    soak? = System.get_env("ELZOO_ARTIFACT_INDEX_SOAK") == "1"

    {count, depth} =
      case {adapter, soak?} do
        {:memory, true} -> {16, 12}
        {:sql, false} -> {0, 6}
        _ -> {6, 6}
      end

    histories =
      case System.get_env("ELZOO_ARTIFACT_INDEX_REPLAY") do
        nil ->
          random =
            for _ <- List.duplicate(:run, count), do: for(_ <- 1..depth, do: Enum.random(@base))

          Enum.map(alphabet, &[&1]) ++ pairs ++ triples ++ @directed ++ random

        replay ->
          allowed = @base ++ List.flatten(@directed)

          [
            Enum.map(String.split(replay, ",", trim: true), fn name ->
              Enum.find(allowed, &(Atom.to_string(&1) == name)) ||
                flunk("unknown index command #{name}")
            end)
          ]
      end

    start = System.monotonic_time(:millisecond)

    Enum.each(histories, fn trace ->
      case trial(fx, trace) do
        :ok ->
          :ok

        {:failure, tag, _, _} ->
          minimal = shrink(fx, trace, tag)
          {:failure, ^tag, wanted, observed} = trial(fx, minimal)

          flunk(
            "seed=#{seed} invariant=#{inspect(tag)} minimal=#{inspect(minimal)} expected=#{inspect(wanted, limit: 8)} observed=#{inspect(observed, limit: 8)}\nELZOO_ARTIFACT_INDEX_SEED=#{seed} ELZOO_ARTIFACT_INDEX_REPLAY=#{Enum.join(minimal, ",")} mix test --only artifact_index_#{adapter}_history #{file}"
          )
      end
    end)

    IO.puts(
      "ELZOO artifact_index #{adapter} histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
    )
  end

  defp shrink(fx, trace, tag) do
    shorter =
      Enum.find_value(Enum.with_index(trace), fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failure, ^tag, _, _}, trial(fx, candidate)), do: candidate
      end)

    if shorter, do: shrink(fx, shorter, tag), else: trace
  end

  defp expect(_, same, same), do: :ok
  defp expect(tag, wanted, actual), do: throw({:failure, tag, wanted, actual})

  defp trial(fx, trace) do
    t = "index-" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)

    ctx =
      Map.merge(fx, %{
        owner: H.caller(t, principal: "owner"),
        reader: H.caller(t, principal: "reader"),
        index: "artifact-index/" <> t,
        prefix: "artifacts/" <> t <> "/"
      })

    ctx = %{ctx | art: open(ctx)}

    model = %{
      raw: [],
      versions: %{"a" => %{}, "b" => %{}},
      rows: %{"a" => [], "b" => []},
      reader: :owner,
      cursor: nil
    }

    try do
      observe(ctx, model)

      Enum.reduce(trace, {ctx, model}, fn event, {ctx, m} ->
        {ctx, next} = step(event, ctx, m)
        observe(ctx, next)
        {ctx, next}
      end)

      :ok
    rescue
      e ->
        [{mod, fun, _, _} | _] = __STACKTRACE__
        {:failure, {:exception, mod, fun, e.__struct__}, :returned, :raised}
    catch
      {:failure, _, _, _} = failure -> failure
    after
      %{status: :listed, keys: keys} =
        ObjectStore.list(ctx.object_store, ctx.prefix, page_size: 1000)

      for k <- keys, do: ObjectStore.delete(ctx.object_store, k)
    end
  end

  defp open(ctx) do
    {:ok, art} =
      Artifact.new(
        store: ctx.store,
        object_store: ctx.object_store,
        clock: {:manual, ctx.clock},
        staging_ttl_ms: 60_000,
        checkpoint_rows: :never
      )

    art
  end

  defp wrapped(ctx, hook), do: %{ctx.art | store: CountingStore.wrap(ctx.store, self(), hook)}
  defp stream(ctx, id), do: "artifact/" <> ctx.owner.tenant <> "/" <> id
  defp bytes(id, v), do: "payload-#{id}-#{v}"

  defp input(ctx, id, v) do
    terms = if id == "a", do: %{tenant: ctx.owner.tenant, principals: ["owner"], scopes: :any}
    H.input(bytes(id, v), access: terms)
  end

  defp projected({:ok, %{version: v, state: s}}), do: {:ok, v, s}
  defp projected({:ok, %{record: rec, object: o}}), do: {:ok, rec.version, rec.state, o}
  defp projected(other), do: other

  defp record(m, id, kind, v, d) do
    m |> put_in([:versions, id, v], d) |> update_in([:rows, id], &(&1 ++ [{kind, v, d.key}]))
  end

  defp stage(m, ctx, id, art, mode) do
    v = map_size(m.versions[id]) + 1
    result = Artifact.stage(art, ctx.owner, id, input(ctx, id, v))
    expect({:stage_result, mode}, {:ok, v, :staging}, projected(result))
    {:ok, rec} = result
    m = record(m, id, "artifact_staged", v, %{key: rec.object_key, present: true, state: :staging})
    if mode == :refuse_index, do: m, else: %{m | raw: m.raw ++ [id]}
  end

  defp step(:reopen, ctx, m), do: {%{ctx | art: open(ctx)}, m}

  defp step(:switch, ctx, m),
    do: {ctx, %{m | reader: if(m.reader == :owner, do: :reader, else: :owner)}}

  defp step(:next, ctx, m) do
    {_, cursor} = check_page(ctx, m, m.reader, m.cursor, 1)
    {ctx, %{m | cursor: cursor}}
  end

  defp step(e, ctx, m) when e in [:stage_a, :stage_b] do
    id = if e == :stage_a, do: "a", else: "b"
    {ctx, stage(m, ctx, id, ctx.art, :ordinary)}
  end

  defp step(e, ctx, m) when e in [:commit_a, :commit_b, :delete_a] do
    id = if e == :commit_b, do: "b", else: "a"
    op = if e == :delete_a, do: :delete, else: :commit
    v = if op == :delete, do: head(m, id) || 1, else: max(1, map_size(m.versions[id]))

    {reply, next} =
      case {op, m.versions[id][v]} do
        {_, nil} ->
          {{:error, :not_found}, m}

        {_, %{state: :deleted}} ->
          {{:error, :deleted}, m}

        {:delete, %{state: :staging}} ->
          {{:error, {:invalid, :state}}, m}

        {:commit, %{state: :committed}} ->
          {{:ok, v, :committed}, m}

        {:commit, %{present: false}} ->
          {{:error, {:commit_failed, %{evidence: :absent}}}, m}

        {:commit, d} ->
          {{:ok, v, :committed}, record(m, id, "artifact_committed", v, %{d | state: :committed})}

        {:delete, d} ->
          {{:ok, v, :deleted, :deleted},
           record(m, id, "artifact_deleted", v, %{d | state: :deleted, present: false})}
      end

    expect({:operation, op}, reply, projected(apply(Artifact, op, [ctx.art, ctx.owner, id, v])))
    {ctx, next}
  end

  defp step(mode, ctx, m) when mode in [:refuse_index, :lose_index] do
    ref = make_ref()
    owner = self()
    {mod, _} = ctx.store

    hook = fn
      :append, [s, rev, rows, items] when s == ctx.index ->
        result =
          if mode == :lose_index, do: mod.append(ctx.store, s, rev, rows, items), else: :unwritten

        send(owner, {ref, result})

        if mode == :lose_index,
          do: {:reply, {:indeterminate, %{cause: :timeout}}},
          else: {:reply, {:rejected, :record_too_large}}

      _, _ ->
        :pass
    end

    next = stage(m, ctx, "a", wrapped(ctx, hook), mode)
    expected = if mode == :lose_index, do: {:committed, length(m.raw) + 1}, else: :unwritten
    expect(:index_fault_sample, expected, receive_ref(ref))
    {ctx, next}
  end

  defp step(mode, ctx, m) when mode in [:detail_failure, :index_failure] do
    target = if mode == :index_failure, do: ctx.index, else: stream(ctx, "b")

    if mode == :index_failure or "b" in m.raw do
      owner = self()
      ref = make_ref()

      hook = fn
        :head, [^target] ->
          send(owner, {ref, :visited})
          {:reply, {:error, :unavailable}}

        _, _ ->
          :pass
      end

      result = Artifact.list(wrapped(ctx, hook), ctx.owner, 2, nil)
      expect({:whole_page_failure, mode}, {:error, :store_unavailable}, result)
      expect(:read_fault_injected, :visited, receive_ref(ref))
    end

    {ctx, m}
  end

  defp step(:kill_index, ctx, m) do
    ref = make_ref()
    v = map_size(m.versions["a"]) + 1
    worker = hold_stage(ctx, "a", v, ref)
    {pid, monitor} = worker

    try do
      expect(:killed_stage_boundary, {:held, "a", length(m.raw)}, receive_ref(ref))
      {rows, _} = H.stream_rows(ctx.store, stream(ctx, "a"))
      row = List.last(rows)
      payload = Jason.decode!(row.payload)

      expect(
        :intent_before_index,
        {"artifact_staged", "a", v},
        {row.kind, payload["artifact_id"], payload["version"]}
      )

      next =
        record(m, "a", "artifact_staged", v, %{
          key: payload["object_key"],
          present: false,
          state: :staging
        })

      observe(ctx, next)
      Process.exit(pid, :kill)
      expect(:caller_terminated, :killed, down(monitor, pid))
      {ctx, next}
    after
      stop_worker(worker)
    end
  end

  defp step(mode, ctx, m) when mode in [:a_first, :b_first] do
    first = if mode == :a_first, do: "a", else: "b"
    second = if first == "a", do: "b", else: "a"
    ref = make_ref()

    actors =
      for id <- [first, second], into: %{} do
        {id, hold_stage(ctx, id, map_size(m.versions[id]) + 1, ref)}
      end

    try do
      rev = length(m.raw)
      held = Enum.sort([receive_ref(ref), receive_ref(ref)])
      expect(:both_sampled_same_revision, [{:held, "a", rev}, {:held, "b", rev}], held)
      {index_rows, _} = H.stream_rows(ctx.store, ctx.index)
      expect(:index_before_release, rev, length(index_rows))

      next =
        Enum.reduce([first, second], m, fn id, acc ->
          {pid, monitor} = actors[id]
          send(pid, {ref, :release})
          reply = receive_ref(ref)
          expected = if id == first, do: {:committed, rev + 1}, else: {:conflict, rev, rev + 1}
          expect(:physical_index_cas, {:index_reply, id, expected}, reply)
          result = receive_ref(ref)
          v = map_size(m.versions[id]) + 1

          expect(
            :stage_after_index_contention,
            {:done, id, {:ok, v, :staging}},
            case result do
              {:done, ^id, r} -> {:done, id, projected(r)}
              other -> other
            end
          )

          {:done, ^id, {:ok, rec}} = result
          expect(:worker_returned, :normal, down(monitor, pid))

          record(acc, id, "artifact_staged", v, %{
            key: rec.object_key,
            state: :staging,
            present: true
          })
        end)

      {ctx, %{next | raw: m.raw ++ [first]}}
    after
      Enum.each(Map.values(actors), &stop_worker/1)
    end
  end

  defp hold_stage(ctx, id, v, ref) do
    owner = self()
    {mod, _} = ctx.store

    hook = fn
      :append, [s, rev, rows, items] when s == ctx.index ->
        send(owner, {ref, {:held, id, rev}})

        receive do
          {^ref, :release} -> :ok
        after
          10_000 -> exit(:index_release_timeout)
        end

        r = mod.append(ctx.store, s, rev, rows, items)

        sample =
          case r do
            {:conflict, %{expected: e, observed: o}} -> {:conflict, e, o}
            other -> other
          end

        send(owner, {ref, {:index_reply, id, sample}})
        {:reply, r}

      _, _ ->
        :pass
    end

    art = wrapped(ctx, hook)

    spawn_monitor(fn ->
      send(owner, {ref, {:done, id, Artifact.stage(art, ctx.owner, id, input(ctx, id, v))}})
    end)
  end

  defp receive_ref(ref) do
    receive do
      {^ref, value} -> value
    after
      4000 -> :timeout
    end
  end

  defp down(ref, pid) do
    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> reason
    after
      4000 -> :timeout
    end
  end

  defp stop_worker({pid, monitor}) do
    if Process.alive?(pid) do
      Process.exit(pid, :kill)
      down(monitor, pid)
    end

    Process.demonitor(monitor, [:flush])
  end

  defp head(m, id) do
    for({v, %{state: :committed}} <- m.versions[id], do: v) |> Enum.max(fn -> nil end)
  end

  defp check_page(ctx, m, reader, cursor, limit) do
    ids = Enum.uniq(m.raw)
    start = cursor || 0

    entries =
      for id <- Enum.slice(ids, start, limit),
          v = head(m, id),
          reader == :owner or id != "a",
          do: {id, id, v, :committed, m.versions[id][v].key}

    next = if start + limit < length(ids), do: start + limit

    observed =
      case Artifact.list(ctx.art, Map.fetch!(ctx, reader), limit, cursor) do
        {:ok, %{entries: es, cursor: c}} ->
          {Enum.map(es, fn %{artifact_id: id, head: r} ->
             {id, r.artifact_id, r.version, r.state, r.object_key}
           end), c}

        error ->
          error
      end

    # Keep filtered-position errors separate from entry ordering and identity.
    case observed do
      {es, c} when is_list(es) ->
        expect(:page_entries, entries, es)
        expect(:position_cursor, next, c)

      other ->
        expect(:list_result, :page, other)
    end

    {entries, next}
  end

  defp observe(ctx, m) do
    {index, ih} = H.stream_rows(ctx.store, ctx.index)
    expect(:index_revision, {0, length(m.raw)}, {ih.low_water, ih.revision})

    actual =
      Enum.map(index, fn r ->
        {r.stream, r.sequence, r.kind, Jason.decode!(r.payload)["artifact_id"]}
      end)

    expected = for {id, i} <- Enum.with_index(m.raw, 1), do: {ctx.index, i, "artifact_index", id}
    expect(:ordered_raw_index, expected, actual)

    for id <- ["a", "b"] do
      stream = stream(ctx, id)
      {rows, h} = H.stream_rows(ctx.store, stream)
      expect(:artifact_revision, {0, length(m.rows[id])}, {h.low_water, h.revision})

      actual =
        for {r, i} <- Enum.with_index(rows, 1) do
          payload = Jason.decode!(r.payload)

          expect(
            :row_address,
            {stream, i, id, ctx.owner.tenant},
            {r.stream, r.sequence, payload["artifact_id"], payload["tenant"]}
          )

          terms = %{
            "tenant" => ctx.owner.tenant,
            "principals" => if(id == "a", do: ["owner"], else: "any"),
            "scopes" => "any"
          }

          expect(:recorded_access, terms, payload["access"])
          {r.kind, payload["version"], payload["object_key"]}
        end

      expect(:ordered_artifact_rows, m.rows[id], actual)

      expected_head =
        case head(m, id) do
          nil -> {:error, :not_found}
          v -> {:ok, v, :committed}
        end

      expect(:direct_head, expected_head, projected(Artifact.head(ctx.art, ctx.owner, id)))

      for {v, d} <- m.versions[id] do
        expected = if d.present, do: {:found, bytes(id, v)}, else: :absent

        actual =
          case ObjectStore.get(ctx.object_store, d.key) do
            %{status: :found, body: b} -> {:found, b}
            %{status: status} -> status
          end

        expect(:staged_object, expected, actual)
      end
    end

    for who <- [:owner, :reader] do
      check_page(ctx, m, who, nil, 2)
      check_page(ctx, m, who, nil, 1)
      if length(Enum.uniq(m.raw)) > 1, do: check_page(ctx, m, who, 1, 1)
    end
  end
end

defmodule Elzoo.Artifact.SelectiveIndexScenarios do
  @moduledoc false
  import ExUnit.Assertions

  alias Elzoo.Artifact
  alias Elzoo.Artifact.{CheckpointScenarios, CheckpointTree, CountingStore, Record}
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.DurableLog.Store

  def page_cost(%{art: base}, size) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 8, checkpoint_fanout: 4}
    no_writes = %{art | checkpoint_rows: :never}
    caller = H.caller("index-page-#{size}-#{Record.stage_segment()}")
    stream = Record.index_stream(caller.tenant)
    ids = Enum.map(1..size, &"id-#{&1}")
    inside = Enum.slice(ids, 40, 20)
    ending = Enum.take(ids, -20)

    append_ids(art.store, stream, ids)
    materialize(no_writes, caller, inside ++ ending)

    # The first eligible list writes the full pair and leaves row R as a
    # retained witness of the unpruned index.
    assert {:ok, _} = Artifact.list(art, caller, 1, nil)
    {:ok, head} = Store.read(art.store, :head, [stream])
    position = load_full(art, caller, stream, head, :position)
    membership = load_full(art, caller, stream, head, :membership)
    assert length(position.values) == size
    assert length(membership.values) == size
    total_full = child_reads(position) + child_reads(membership) + 1
    assert total_full == if(size == 100, do: 35, else: 1671)

    counted = observe_index_checkpoints(art, stream)
    repeats = Enum.take(ending, -6)
    new = Enum.map(1..9, &"tail-#{&1}")

    [within, at_end, beyond, controlled] =
      if size == 100,
        do: [{4, 0}, {5, 1}, {4, 12}, {4, 14}],
        else: [{7, 0}, {9, 1}, {8, 39}, {8, 56}]

    assert_page(counted, caller, stream, position, membership, 40, inside,
      cursor: 60,
      limit: 20,
      tail: nil,
      path_reads: within
    )

    assert_page(counted, caller, stream, position, membership, size - 20, ending,
      cursor: nil,
      limit: 20,
      tail: [],
      path_reads: at_end
    )

    append_ids(art.store, stream, repeats)
    materialize(no_writes, caller, Enum.take(new, 4))

    assert_page(
      counted,
      caller,
      stream,
      position,
      membership,
      size - 10,
      Enum.take(ids, -10) ++ Enum.take(new, 4),
      cursor: nil,
      limit: 20,
      tail: repeats ++ Enum.take(new, 4),
      path_reads: beyond
    )

    materialize(no_writes, caller, Enum.drop(new, 4))

    assert_page(
      counted,
      caller,
      stream,
      position,
      membership,
      size - 10,
      Enum.take(ids, -10) ++ new,
      cursor: nil,
      limit: 20,
      tail: repeats ++ new,
      path_reads: controlled
    )

    CheckpointScenarios.append_foreign(art.store, stream, 1)

    assert_page(counted, caller, stream, position, membership, 40, inside,
      cursor: 60,
      limit: 20,
      tail: nil,
      path_reads: within
    )
  end

  def equal_pages(%{art: base}, size) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 8, checkpoint_fanout: 4}
    reference = H.memory(object_store: base.object_store).art
    reference = %{reference | checkpoint_rows: :never}
    caller = H.caller("index-equality-#{size}")
    index = Record.index_stream(caller.tenant)
    ids = Enum.map(1..size, &"id-#{&1}")
    [first | rest] = ids
    no_writes = %{art | checkpoint_rows: :never}
    assert {:ok, prototype} = Artifact.put(no_writes, caller, first, H.input("record"))

    append_ids(art.store, index, rest)
    append_ids(reference.store, index, ids)
    for id <- rest, do: append_artifact(art.store, prototype, id)
    {first_rows, _head} = H.stream_rows(art.store, Record.stream(caller.tenant, first))

    CheckpointScenarios.append_specs(
      reference.store,
      Record.stream(caller.tenant, first),
      Enum.map(first_rows, &{&1.kind, &1.schema_version, &1.payload})
    )

    for id <- rest, do: append_artifact(reference.store, prototype, id)
    assert {:ok, %{entries: [_], cursor: 1}} = Artifact.list(art, caller, 1, nil)

    repeats = Enum.take(ids, 6)
    new = Enum.map(1..4, &"tail-#{&1}")
    for store <- [art.store, reference.store], id <- new, do: append_artifact(store, prototype, id)

    phases = [
      {repeats, ids},
      {new, ids ++ new},
      {Enum.take(new, 2), ids ++ new},
      {List.duplicate(first, 4), ids ++ new}
    ]

    for {rows, expected} <- phases do
      append_ids(art.store, index, rows)
      append_ids(reference.store, index, rows)
      assert compare_pages(art, reference, caller, nil, []) == expected
    end

    for kind <- [:position, :membership] do
      key = CheckpointTree.root_version(kind, :incremental)
      revision = size + 16
      assert {:ok, %{sequence: ^revision}} = Store.read(art.store, :latest_checkpoint, [index, key])

      for family <- [:anchor, :incremental] do
        key = CheckpointTree.root_version(kind, family)
        assert {:ok, :none} = Store.read(reference.store, :latest_checkpoint, [index, key])
      end
    end
  end

  defp compare_pages(art, reference, caller, cursor, acc) do
    assert {:ok, %{entries: entries, cursor: next} = page} = Artifact.list(art, caller, 100, cursor)
    assert {:ok, ^page} = Artifact.list(reference, caller, 100, cursor)
    seen = Enum.map(entries, & &1.artifact_id)

    if next do
      assert next == (cursor || 0) + 100
      compare_pages(art, reference, caller, next, [seen | acc])
    else
      List.flatten(Enum.reverse([seen | acc]))
    end
  end

  defp append_artifact(store, prototype, id) do
    key = Record.object_key(prototype.tenant, id, 1, prototype.sha256)
    committed = %{prototype | artifact_id: id, object_key: key}
    staged = %{committed | state: :staging}
    stream = Record.stream(prototype.tenant, id)

    CheckpointScenarios.append_specs(store, stream, [
      {Record.staged(), 1, Record.payload(staged)},
      {Record.committed(), 1, Record.payload(committed)}
    ])
  end

  def writer(%{art: base}) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 8, checkpoint_fanout: 4}
    store = art.store
    caller = H.caller("index-writer-#{Record.stage_segment()}")
    stream = Record.index_stream(caller.tenant)
    ids = Enum.map(1..100, &"id-#{&1}")
    counted = observe_index_checkpoints(art, stream)
    append_ids(store, stream, Enum.drop(ids, -1))

    assert {:ok, %{version: 1}} =
             Artifact.stage(counted, caller, List.last(ids), H.input("seed"))

    original = index_writes(stream)
    drain_index_reads(stream)
    {:ok, head} = Store.read(store, :head, [stream])
    position = load_full(art, caller, stream, head, :position)
    membership = load_full(art, caller, stream, head, :membership)

    old_ids = Enum.take(ids, 10)
    new_ids = Enum.map(1..6, &"new-#{&1}")
    append_ids(store, stream, old_ids ++ Enum.take(new_ids, 5))

    assert {:ok, %{version: 1}} =
             Artifact.stage(counted, caller, List.last(new_ids), H.input("new"))

    position_reads = selected_checkpoints(position, [100])
    member_reads = selected_checkpoints(membership, Enum.map(old_ids ++ new_ids, &member_key/1))
    assert {length(position_reads), length(member_reads)} == {2, 11}
    membership_root = {membership.sequence, membership.checkpoint.fold_version}

    assert_received {:store, :head, ^stream}
    for _ <- 1..2, do: assert_received({:store, :latest_checkpoint, ^stream})
    assert_received {:store, :read, ^stream, 16}
    assert_checkpoint_reads(stream, position_reads ++ [membership_root | member_reads])
    refute_received {:store, _, ^stream}
    refute_received {:store, :read, ^stream, _}

    written = index_writes(stream)
    member_root = CheckpointTree.root_version(:membership, :incremental)
    position_root = CheckpointTree.root_version(:position, :incremental)

    published =
      for cp <- written, cp.fold_version in [member_root, position_root], do: cp.fold_version

    assert published == [member_root, position_root]
    assert Enum.all?(written, &(&1.sequence == 116))

    {:ok, head} = Store.read(store, :head, [stream])
    position = load_full(art, caller, stream, head, :position, :incremental)
    membership = load_full(art, caller, stream, head, :membership, :incremental)
    assert position.values == ids ++ new_ids
    assert MapSet.new(membership.values) == MapSet.new(position.values)

    {member_models, position_models} =
      Enum.split_with(original ++ written, &(&1.fold_version >= member_root))

    assert_model_budget(member_models, membership, 116, {7_441, 349_128})
    assert_model_budget(position_models, position, 116, {4_800, 239_850})
  end

  def replaced_witness(%{art: base}) do
    {art, caller, stream} = small_index(base)
    counted = %{art | store: CountingStore.wrap(art.store, self())}
    assert {:ok, %{entries: entries, cursor: 15}} = Artifact.list(art, caller, 2, 13)

    assert {:ok, witness, _head} = Store.read(art.store, :read_at, [stream, 16])
    foreign = %{witness | kind: "foreign", payload: ~s({"v":1})}

    H.corrupt_row(art.store, stream, 16, %{
      kind: foreign.kind,
      payload: foreign.payload,
      digest: Elzoo.DurableLog.digest(foreign)
    })

    assert {:ok, %{entries: ^entries, cursor: nil}} = Artifact.list(counted, caller, 2, 13)
    assert_received {:store, :read, ^stream, 1}
    assert_received {:store, :read, ^stream, 16}
  end

  def mismatched_membership_count(%{art: base}) do
    {art, caller, stream} = small_index(base)
    key = CheckpointTree.root_version(:membership, :anchor)
    assert {:ok, root} = Store.read(art.store, :read_checkpoint, [stream, 16, key])
    <<header::binary-size(11), 16::64, body::binary>> = root.model
    wrong = %{root | model: <<header::binary, 15::64, body::binary>>}
    codec = Elzoo.DurableLog.Codec
    changes = %{model: wrong.model, digest: codec.hash(codec.checkpoint_bytes(wrong))}

    assert :ok =
             Elzoo.DurableLog.Memory.corrupt(art.store, :checkpoints, {stream, 16, key}, changes)

    assert {:ok, wrong} = Store.read(art.store, :read_checkpoint, [stream, 16, key])
    scope = %{tenant: caller.tenant, artifact_id: nil}

    assert {:ok, %{node: %{count: 15}}} =
             CheckpointTree.open(art.store, stream, scope, :membership, wrong, %{
               revision: 16,
               low_water: 0
             })

    append_ids(art.store, stream, ["id-1"])
    counted = %{art | store: CountingStore.wrap(art.store, self())}
    assert {:ok, %{entries: [], cursor: nil}} = Artifact.list(counted, caller, 1, 16)
    assert_received {:store, :read, ^stream, 2}
    refute_received {:store, :read, ^stream, _}
    # The membership root and both position chunks are read. Skipping the
    # count check reads only the membership root and the queried member leaf.
    for _ <- 1..3, do: assert_received({:store, :read_checkpoint, ^stream})
    refute_received {:store, :read_checkpoint, ^stream}
  end

  def duplicate_position(%{art: base}, mode) do
    {art, caller, stream} = small_index(base)
    assert {:ok, %{retained_through: 16}} = Artifact.compact_index(art, caller)
    {:ok, head} = Store.read(art.store, :head, [stream])
    position = load_full(art, caller, stream, head, :position)
    assert %{node: %{level: 0}, children: [first, second]} = position
    [id | _] = first.values

    {damaged, ids, unread_offset, unread_id} =
      case mode do
        :within -> {first, List.replace_at(first.values, 1, id), 8, "id-9"}
        :across -> {second, List.replace_at(second.values, 0, id), 0, "id-1"}
      end

    replace_index_leaf(art.store, stream, position, damaged, ids)
    counted = observe_index_checkpoints(art, stream)

    # A page reading only the other chunk must not discover this corruption.
    assert {:ok, %{entries: [%{artifact_id: ^unread_id}]}} =
             Artifact.list(counted, caller, 1, unread_offset)

    assert_checkpoint_reads(stream, selected_checkpoints(position, [unread_offset + 1]))
    drain_index_reads(stream)

    # The retained anchor cannot fall back to replay. The across case reads
    # both chunks, even though the duplicate in position one is not in the page.
    {offset, limit} = if mode == :within, do: {0, 2}, else: {6, 4}

    assert {:error, {:store_damaged, :incomplete_prefix}} =
             Artifact.list(counted, caller, limit, offset)

    assert_received {:index_checkpoint_read, ^stream, _, _}
  end

  def duplicate_membership(%{art: base}) do
    {art, caller, stream} = small_index(base)
    assert {:ok, %{retained_through: 16}} = Artifact.compact_index(art, caller)
    {:ok, head} = Store.read(art.store, :head, [stream])
    membership = load_full(art, caller, stream, head, :membership)
    position = load_full(art, caller, stream, head, :position)
    assert %{node: %{level: 0}, children: [first, second]} = membership
    [duplicate | _] = first.values
    [other | _] = second.values
    replace_index_leaf(art.store, stream, membership, first, [duplicate | first.values])

    # Tail IDs select a single membership chunk. Damage elsewhere must
    # not cause a full position recovery.
    append_ids(art.store, stream, [other])
    counted = observe_index_checkpoints(art, stream)
    assert {:ok, %{entries: [], cursor: nil}} = Artifact.list(counted, caller, 1, 16)
    member_root = {membership.sequence, membership.checkpoint.fold_version}

    assert_checkpoint_reads(stream, [
      member_root | selected_checkpoints(membership, [member_key(other)])
    ])

    drain_index_reads(stream)

    # Requiring the duplicate-containing membership chunk triggers full
    # position verification, not a second candidate ID or a damaged page.
    append_ids(art.store, stream, [duplicate])
    assert {:ok, %{entries: [], cursor: nil}} = Artifact.list(counted, caller, 1, 16)

    assert_checkpoint_reads(
      stream,
      [member_root] ++
        selected_checkpoints(membership, [member_key(other), member_key(duplicate)]) ++
        selected_checkpoints(position, Enum.to_list(1..16))
    )

    refute_received {:checkpoint_write, %{stream: ^stream}}
  end

  def membership_omission(%{art: base}) do
    {art, caller, stream} = small_index(base)
    assert {:ok, %{retained_through: 16}} = Artifact.compact_index(art, caller)
    {:ok, head} = Store.read(art.store, :head, [stream])
    membership = load_full(art, caller, stream, head, :membership)
    position = load_full(art, caller, stream, head, :position)
    id = "id-16"
    omit_member(art, caller, stream, head, membership, id)

    append_ids(art.store, stream, List.duplicate(id, 16))
    counted = observe_index_checkpoints(art, stream)

    # The boundary page already holds the last seeded position. The
    # membership miss must not create a duplicate, even at the threshold.
    assert {:ok, %{entries: [%{artifact_id: ^id}], cursor: nil}} =
             Artifact.list(counted, caller, 2, 15)

    root = {membership.sequence, membership.checkpoint.fold_version}

    assert_checkpoint_reads(
      stream,
      [root] ++
        selected_checkpoints(membership, [member_key(id)]) ++
        selected_checkpoints(position, [16]) ++ selected_checkpoints(position, Enum.to_list(1..16))
    )

    assert_received {:store, :read, ^stream, 16}
    refute_received {:store, :read, ^stream, _}
    written = index_writes(stream)
    roots = for kind <- [:membership, :position], do: CheckpointTree.root_version(kind, :anchor)
    assert Enum.filter(Enum.map(written, & &1.fold_version), &(&1 in roots)) == roots
    assert Enum.all?(written, &(&1.sequence == 32))
    assert {:ok, %{revision: 32} = fresh} = Store.read(art.store, :head, [stream])
    restored = load_full(art, caller, stream, fresh, :position)
    repaired = load_full(art, caller, stream, fresh, :membership)
    assert restored.values == position.values
    assert MapSet.new(repaired.values) == MapSet.new(position.values)
  end

  def membership_omission_budget(%{art: base}) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 2, checkpoint_fanout: 2}
    caller = H.caller("index-omission-budget")
    stream = Record.index_stream(caller.tenant)
    size = 2_052
    id = "id-#{size}"
    append_ids(art.store, stream, Enum.map(1..size, &"id-#{&1}"))
    assert {:ok, %{cursor: 1}} = Artifact.list(art, caller, 1, nil)
    {:ok, head} = Store.read(art.store, :head, [stream])
    position = load_full(art, caller, stream, head, :position)
    membership = load_full(art, caller, stream, head, :membership)
    assert child_reads(position) > 2_048
    omit_member(art, caller, stream, head, membership, id)
    append_ids(art.store, stream, List.duplicate(id, 16))
    counted = observe_index_checkpoints(art, stream)

    assert {:error, :index_repair_limit} = Artifact.list(counted, caller, 2, size - 1)
    root = {membership.sequence, membership.checkpoint.fold_version}
    recovery = selected_checkpoints(position, Enum.to_list(1..size))

    assert_checkpoint_reads(
      stream,
      [root] ++
        selected_checkpoints(membership, [member_key(id)]) ++
        selected_checkpoints(position, [size]) ++ Enum.take(recovery, 2_048)
    )

    assert_received {:store, :read, ^stream, 17}
    refute_received {:store, :read, ^stream, _}
    refute_received {:checkpoint_write, %{stream: ^stream}}
    assert {:ok, %{cursor: 1}} = Artifact.list(art, caller, 1, nil)
  end

  defp omit_member(art, caller, stream, head, membership, id) do
    path = member_path(membership.children, member_key(id))
    leaf = List.last(path)
    assert id in leaf.values and length(leaf.values) > 1
    replace_index_path(art.store, stream, membership, path, List.delete(leaf.values, id))
    # The omission is checksum-valid and the selected membership leaf
    # itself is still well formed. Only the decoded position contradicts it.
    key = membership.checkpoint.fold_version
    assert {:ok, root} = Store.read(art.store, :latest_checkpoint, [stream, key])
    scope = %{tenant: caller.tenant, artifact_id: nil}
    assert {:ok, tree} = CheckpointTree.open(art.store, stream, scope, :membership, root, head)
    assert {:ok, selected} = CheckpointTree.select_members(tree, [id])
    refute CheckpointTree.member?(selected, id)
  end

  # Re-hash every changed checkpoint and its parent reference. Otherwise
  # a digest mismatch would reject the fixture before the semantic checks.
  defp replace_index_leaf(store, stream, tree, leaf, ids),
    do: replace_index_path(store, stream, tree, [leaf], ids)

  defp replace_index_path(store, stream, tree, path, ids) do
    [leaf | parents] = Enum.reverse(path)
    entry = leaf.entry
    kind = tree.node.kind
    version = CheckpointTree.child_version(kind, entry.index)
    assert {:ok, chunk} = Store.read(store, :read_checkpoint, [stream, entry.sequence, version])
    model = chunk.model |> Jason.decode!() |> Map.put("ids", ids) |> Jason.encode!()
    replace_checkpoint_model(store, stream, chunk, model)
    initial = {entry, Elzoo.DurableLog.Codec.hash(model)}

    Enum.reduce(parents ++ [tree], initial, fn parent, {child, digest} ->
      checkpoint =
        case parent do
          %{checkpoint: checkpoint} ->
            checkpoint

          %{entry: entry} ->
            version = CheckpointTree.child_version(kind, entry.index)

            assert {:ok, checkpoint} =
                     Store.read(store, :read_checkpoint, [stream, entry.sequence, version])

            checkpoint
        end

      number = Enum.find_index(parent.children, &(&1.entry.index == child.index))
      offset = 33 + 100 * number + 36
      <<prefix::binary-size(^offset), _digest::binary-size(32), suffix::binary>> = checkpoint.model
      model = prefix <> digest <> suffix
      replace_checkpoint_model(store, stream, checkpoint, model)
      {Map.get(parent, :entry), Elzoo.DurableLog.Codec.hash(model)}
    end)
  end

  defp replace_checkpoint_model(store, stream, checkpoint, model) do
    codec = Elzoo.DurableLog.Codec
    updated = %{checkpoint | model: model}
    digest = codec.hash(codec.checkpoint_bytes(updated))

    assert :ok =
             Elzoo.DurableLog.Memory.corrupt(
               store,
               :checkpoints,
               {stream, checkpoint.sequence, checkpoint.fold_version},
               %{model: model, digest: digest}
             )
  end

  def repair_membership(%{art: base}, damage) do
    {art, caller, stream, head, membership} = damage_fixture(base, :retained)
    [node | _] = path = member_path(membership.children, member_key("id-1"))
    root = membership.checkpoint

    {sequence, version} =
      case damage do
        :root -> {root.sequence, root.fold_version}
        :node -> member_checkpoint(node.entry)
        :chunk -> member_checkpoint(List.last(path).entry)
      end

    damage_checkpoint(art.store, stream, sequence, version)
    counted = observe_checkpoint(art, stream, sequence, version)
    append_ids(art.store, stream, List.duplicate("id-1", 15) ++ ["new"])

    assert {:ok, %{entries: entries, cursor: nil}} = Artifact.list(counted, caller, 5, 30)
    assert Enum.map(entries, & &1.artifact_id) == ["id-31", "id-32", "new"]
    assert_received {:damaged_checkpoint_read, ^sequence, ^version}
    # The retained witness cannot be replayed. The validated tail is read
    # once and the bounded repair verifies the complete position tree.
    assert_received {:store, :read, ^stream, 16}
    refute_received {:store, :read, ^stream, _}

    written = index_writes(stream)
    roots = for kind <- [:membership, :position], do: CheckpointTree.root_version(kind, :anchor)
    assert Enum.filter(Enum.map(written, & &1.fold_version), &(&1 in roots)) == roots
    revision = head.revision + 16
    assert Enum.all?(written, &(&1.sequence == revision))

    assert {:ok, %{low_water: 32, revision: ^revision} = fresh} =
             Store.read(art.store, :head, [stream])

    position = load_full(art, caller, stream, fresh, :position)
    members = load_full(art, caller, stream, fresh, :membership)
    assert position.values == Enum.map(1..32, &"id-#{&1}") ++ ["new"]
    assert MapSet.new(members.values) == MapSet.new(position.values)
  end

  def repair_pruned_membership(%{art: base}) do
    {art, caller, stream, head, membership} = damage_fixture(base, :retained)
    store = art.store
    scope = %{tenant: caller.tenant, artifact_id: nil}
    position = load_full(art, caller, stream, head, :position)

    # Updating both membership branches at 48 keeps the root readable
    # after retention through 47 but leaves older descendants.
    additions =
      for %{first: first, last: last} <- membership.node.entries do
        Enum.find_value(1..128, fn number ->
          id = "post-floor-#{number}"
          if member_key(id) in first..last, do: id
        end)
      end

    assert Enum.all?(additions, &is_binary/1)
    append_ids(store, stream, additions ++ List.duplicate("id-1", 15 - length(additions)))
    assert {:ok, %{retained_through: 47}} = Artifact.compact_index(art, caller)
    append_ids(store, stream, ["id-1"])
    assert {:ok, %{digest: witness}, head} = Store.read(store, :read_at, [stream, 48])

    positions = CheckpointTree.position_items(position.values ++ additions)
    members = CheckpointTree.membership_items(position.values ++ additions)
    added_members = CheckpointTree.membership_items(additions)
    count = length(positions)

    assert {:ok, :written, position, _stats} =
             CheckpointTree.write(
               art,
               stream,
               scope,
               :position,
               48,
               witness,
               positions,
               position,
               positions,
               count
             )

    assert {:ok, :written, membership, _stats} =
             CheckpointTree.write(
               art,
               stream,
               scope,
               :membership,
               48,
               witness,
               members,
               membership,
               added_members,
               count
             )

    assert Enum.map(membership.node.entries, & &1.sequence) == [48, 48]
    key = CheckpointTree.root_version(:membership, :incremental)
    assert {:ok, checkpoint} = Store.read(store, :read_checkpoint, [stream, 48, key])
    assert :invalid = CheckpointTree.load(store, stream, scope, :membership, checkpoint, head)

    id =
      Enum.find(position.values, fn candidate ->
        membership.children
        |> member_path(member_key(candidate))
        |> Enum.any?(&(&1.entry.sequence < 47))
      end)

    assert is_binary(id)
    append_ids(store, stream, [id])
    counted = observe_index_checkpoints(art, stream)

    assert {:ok, %{entries: [], cursor: nil}} = Artifact.list(counted, caller, 1, count)
    key = CheckpointTree.child_version(:position, hd(position.node.entries).index)
    assert_received {:index_checkpoint_read, ^stream, 48, ^key}
  end

  def repair_pruned_membership_over_budget(%{art: base}) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 1, checkpoint_fanout: 2}
    caller = H.caller("index-pruned-budget-#{Record.stage_segment()}")
    stream = Record.index_stream(caller.tenant)
    store = art.store
    scope = %{tenant: caller.tenant, artifact_id: nil}
    size = 1_026
    append_ids(store, stream, Enum.map(1..size, &"id-#{&1}"))
    assert {:ok, %{cursor: 1}} = Artifact.list(art, caller, 1, nil)
    {:ok, head} = Store.read(store, :head, [stream])
    position = load_full(art, caller, stream, head, :position)
    membership = load_full(art, caller, stream, head, :membership)
    assert child_reads(position) > 2_048

    additions =
      for %{first: first, last: last} <- membership.node.entries do
        Enum.find_value(1..20_000, fn number ->
          id = "post-floor-budget-#{number}"
          if member_key(id) in first..last, do: id
        end)
      end

    assert Enum.all?(additions, &is_binary/1)
    append_ids(store, stream, additions)
    floor = size + length(additions)
    assert {:ok, %{retained_through: ^floor}} = Artifact.compact_index(art, caller)
    append_ids(store, stream, ["id-1"])
    inc_seq = floor + 1
    assert {:ok, %{digest: witness}, _head} = Store.read(store, :read_at, [stream, inc_seq])

    positions = CheckpointTree.position_items(position.values ++ additions)
    members = CheckpointTree.membership_items(position.values ++ additions)
    added_members = CheckpointTree.membership_items(additions)
    count = length(positions)

    assert {:ok, :written, position, _stats} =
             CheckpointTree.write(
               art,
               stream,
               scope,
               :position,
               inc_seq,
               witness,
               positions,
               position,
               positions,
               count
             )

    assert {:ok, :written, membership, _stats} =
             CheckpointTree.write(
               art,
               stream,
               scope,
               :membership,
               inc_seq,
               witness,
               members,
               membership,
               added_members,
               count
             )

    assert Enum.map(membership.node.entries, & &1.sequence) == [inc_seq, inc_seq]

    id =
      Enum.find(position.values, fn candidate ->
        membership.children
        |> member_path(member_key(candidate))
        |> Enum.any?(&(&1.entry.sequence < floor))
      end)

    assert is_binary(id)
    append_ids(store, stream, [id])
    counted = observe_index_checkpoints(art, stream)

    assert {:ok, %{entries: [], cursor: nil}} = Artifact.list(counted, caller, 1, count)
    anchor_key = CheckpointTree.root_version(:position, :anchor)
    assert_received {:index_checkpoint_read, ^stream, ^floor, ^anchor_key}
  end

  def carry_membership_damage(%{art: base}) do
    {art, caller, stream, head, membership} = damage_fixture(base, :unpruned)
    path = member_path(membership.children, member_key("id-1"))
    {sequence, version} = member_checkpoint(List.last(path).entry)
    damage_checkpoint(art.store, stream, sequence, version)
    counted = observe_checkpoint(art, stream, sequence, version)
    CheckpointScenarios.append_foreign(art.store, stream, 16)

    assert {:ok, %{entries: [%{artifact_id: "id-32"}], cursor: nil}} =
             Artifact.list(counted, caller, 1, 31)

    refute_received {:damaged_checkpoint_read, _, _}
    revision = head.revision + 16

    roots =
      for kind <- [:membership, :position], do: CheckpointTree.root_version(kind, :incremental)

    assert Enum.map(index_writes(stream), & &1.fold_version) == roots

    fresh = %{head | revision: revision}
    scope = %{tenant: caller.tenant, artifact_id: nil}
    [membership_key, _] = roots
    assert {:ok, root} = Store.read(art.store, :latest_checkpoint, [stream, membership_key])
    assert :invalid = CheckpointTree.load(counted.store, stream, scope, :membership, root, fresh)
    assert_received {:damaged_checkpoint_read, ^sequence, ^version}

    assert {:ok, %{retained_through: ^revision}} = Artifact.compact_index(counted, caller)
    assert_received {:damaged_checkpoint_read, ^sequence, ^version}
    assert {:ok, :absent} = Store.read(art.store, :read_checkpoint, [stream, sequence, version])
  end

  def repair_budget(%{art: base}) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 1, checkpoint_fanout: 2}
    caller = H.caller("index-repair-bound")
    stream = Record.index_stream(caller.tenant)
    size = 1_026
    append_ids(art.store, stream, Enum.map(1..size, &"id-#{&1}"))
    assert {:ok, %{cursor: 1}} = Artifact.list(art, caller, 1, nil)
    {:ok, head} = Store.read(art.store, :head, [stream])
    position = load_full(art, caller, stream, head, :position)
    assert child_reads(position) > 2_048

    key = CheckpointTree.root_version(:membership, :anchor)
    damage_checkpoint(art.store, stream, size, key)
    append_ids(art.store, stream, List.duplicate("id-1", 16))
    counted = %{art | store: CountingStore.wrap(art.store, self())}

    assert {:error, :index_repair_limit} = Artifact.list(counted, caller, 1, size)
    assert_received {:store, :read, ^stream, 17}
    refute_received {:store, :read, ^stream, _}
    # One failed membership root read, then the entire position-read budget.
    for _ <- 1..2_049, do: assert_received({:store, :read_checkpoint, ^stream})
    refute_received {:store, :read_checkpoint, ^stream}
    refute_received {:checkpoint_write, %{stream: ^stream}}

    before = size + 16
    assert {:ok, %{low_water: 0, revision: ^before}} = Store.read(art.store, :head, [stream])
    assert {:ok, %{cursor: 1}} = Artifact.list(art, caller, 1, nil)

    assert {:ok, %{version: 1}} =
             Artifact.stage(counted, caller, "after-budget-refusal", H.input("staged"))

    assert {:ok, %{low_water: 0, revision: after_stage}} = Store.read(art.store, :head, [stream])
    assert after_stage == before + 1
    refute_received {:checkpoint_write, %{stream: ^stream}}
    key = CheckpointTree.root_version(:position, :anchor)
    assert {:ok, %{sequence: ^size}} = Store.read(art.store, :latest_checkpoint, [stream, key])
  end

  defp damage_fixture(base, mode) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 4, checkpoint_fanout: 2}
    caller = H.caller("index-damage-#{Record.stage_segment()}")
    stream = Record.index_stream(caller.tenant)
    ids = Enum.map(2..32, &"id-#{&1}")

    assert {:ok, first} =
             Artifact.put(%{art | checkpoint_rows: :never}, caller, "id-1", H.input("first"))

    append_ids(art.store, stream, ids)
    for id <- ["id-31", "id-32", "new"], do: append_artifact(art.store, first, id)

    case mode do
      :retained -> assert {:ok, %{retained_through: 32}} = Artifact.compact_index(art, caller)
      :unpruned -> assert {:ok, %{cursor: 1}} = Artifact.list(art, caller, 1, nil)
    end

    {:ok, head} = Store.read(art.store, :head, [stream])
    membership = load_full(art, caller, stream, head, :membership)
    {art, caller, stream, head, membership}
  end

  defp member_path([], _key), do: []

  defp member_path(children, key) do
    child = Enum.find(children, &(&1.entry.first <= key and key <= &1.entry.last))
    [child | member_path(Map.get(child, :children, []), key)]
  end

  defp member_checkpoint(entry),
    do: {entry.sequence, CheckpointTree.child_version(:membership, entry.index)}

  defp damage_checkpoint(store, stream, sequence, version) do
    assert :ok =
             Elzoo.DurableLog.Memory.corrupt(store, :checkpoints, {stream, sequence, version}, %{
               digest: <<0::256>>
             })
  end

  defp observe_checkpoint(art, stream, sequence, version) do
    observer = self()

    hook = fn
      :read_checkpoint, [^stream, ^sequence, ^version] ->
        send(observer, {:damaged_checkpoint_read, sequence, version})
        :pass

      _, _ ->
        :pass
    end

    %{art | store: CountingStore.wrap(art.store, observer, hook)}
  end

  defp small_index(base) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 8, checkpoint_fanout: 4}
    caller = H.caller("index-fallback-#{Record.stage_segment()}")
    materialize(%{art | checkpoint_rows: :never}, caller, Enum.map(1..16, &"id-#{&1}"))
    assert {:ok, %{entries: [_], cursor: 1}} = Artifact.list(art, caller, 1, nil)
    {art, caller, Record.index_stream(caller.tenant)}
  end

  defp assert_model_budget(checkpoints, tree, rows, counts) do
    models = Enum.map(checkpoints, & &1.model)
    total = models |> Enum.map(&byte_size/1) |> Enum.sum()

    largest_chunk =
      models |> Enum.filter(&String.starts_with?(&1, "{")) |> Enum.map(&byte_size/1) |> Enum.max()

    depth = tree.node.level + 1

    bound = 2 * (rows + 1) * (largest_chunk + depth * (33 + 100 * tree.node.fanout))
    assert {total, bound} == counts
    assert total <= bound
  end

  defp index_writes(stream, acc \\ []) do
    receive do
      {:checkpoint_write, %{stream: ^stream} = checkpoint} ->
        index_writes(stream, [checkpoint | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp drain_index_reads(stream) do
    receive do
      {:store, _, ^stream} -> drain_index_reads(stream)
      {:store, :read, ^stream, _} -> drain_index_reads(stream)
    after
      0 -> :ok
    end
  end

  defp append_ids(store, stream, ids) do
    specs =
      Enum.map(ids, &{Record.index_kind(), Record.version(), Record.index_payload(&1, H.epoch())})

    CheckpointScenarios.append_specs(store, stream, specs)
  end

  defp materialize(art, caller, ids) do
    for id <- ids,
        do: assert({:ok, %{version: 1}} = Artifact.put(art, caller, id, H.input("record")))
  end

  defp load_full(art, caller, stream, head, kind, family \\ :anchor) do
    key = CheckpointTree.root_version(kind, family)
    assert {:ok, checkpoint} = Store.read(art.store, :latest_checkpoint, [stream, key])
    scope = %{tenant: caller.tenant, artifact_id: nil}
    assert {:ok, root} = CheckpointTree.load(art.store, stream, scope, kind, checkpoint, head)
    root
  end

  defp assert_page(art, caller, stream, position, membership, offset, ids, opts) do
    limit = Keyword.fetch!(opts, :limit)
    tail = Keyword.fetch!(opts, :tail)
    next = Keyword.fetch!(opts, :cursor)

    assert {:ok, %{entries: entries, cursor: ^next}} = Artifact.list(art, caller, limit, offset)
    assert Enum.map(entries, & &1.artifact_id) == ids
    refute_received {:checkpoint_write, %{stream: ^stream}}

    positions = (offset + 1)..min(offset + limit, position.node.count)//1
    position_reads = selected_checkpoints(position, positions)

    membership_reads =
      if tail do
        root = {membership.sequence, membership.checkpoint.fold_version}
        [root | selected_checkpoints(membership, Enum.map(tail, &member_key/1))]
      else
        []
      end

    assert {length(position_reads), length(membership_reads)} == Keyword.fetch!(opts, :path_reads)
    assert_received {:store, :head, ^stream}
    for _ <- 1..2, do: assert_received({:store, :latest_checkpoint, ^stream})

    rows = if tail, do: length(tail) + 1, else: 1
    assert_received {:store, :read, ^stream, ^rows}
    assert_checkpoint_reads(stream, position_reads ++ membership_reads)
    refute_received {:store, _, ^stream}
    refute_received {:store, :read, ^stream, _}
  end

  defp observe_index_checkpoints(art, stream) do
    observer = self()

    hook = fn
      :read_checkpoint, [^stream, sequence, version] ->
        send(observer, {:index_checkpoint_read, stream, sequence, version})
        :pass

      _, _ ->
        :pass
    end

    %{art | store: CountingStore.wrap(art.store, observer, hook)}
  end

  defp assert_checkpoint_reads(stream, expected) do
    reads =
      Enum.map(expected, fn _ ->
        assert_received {:store, :read_checkpoint, ^stream}
        assert_received {:index_checkpoint_read, ^stream, sequence, version}
        {sequence, version}
      end)

    assert Enum.sort(reads) == Enum.sort(expected)
    refute_received {:index_checkpoint_read, ^stream, _, _}
  end

  defp child_reads(tree) do
    Enum.reduce(tree.children, 0, fn
      %{children: _} = child, count -> count + 1 + child_reads(child)
      _, count -> count + 1
    end)
  end

  defp selected_checkpoints(tree, keys) do
    for entry <- selected_entries(tree.children, keys) do
      {entry.sequence, CheckpointTree.child_version(tree.node.kind, entry.index)}
    end
  end

  defp selected_entries(children, keys) do
    Enum.flat_map(children, fn %{entry: %{first: first, last: last} = entry} = child ->
      inside = Enum.filter(keys, &(&1 >= first and &1 <= last))

      case {inside, child} do
        {[], _} -> []
        {_, %{children: nested}} -> [entry | selected_entries(nested, inside)]
        {_, _} -> [entry]
      end
    end)
  end

  defp member_key(id) do
    <<key::64, _::binary>> = :crypto.hash(:sha256, id)
    key
  end
end

defmodule Elzoo.Artifact.CheckpointHistory do
  @moduledoc false
  alias Elzoo.Artifact
  alias Elzoo.Artifact.{CheckpointScenarios, CheckpointTree, CountingStore}
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.DurableLog.Store
  alias Elzoo.ObjectStore
  import ExUnit.Assertions, only: [flunk: 1]

  @core [:stage, :compact, :foreign]
  @base @core ++ [:commit, :delete, :reopen, :oldest, :read]
  @directed [
    [:before_threshold, :stage, :reopen, :read],
    [:before_threshold, :refuse_auto, :stage, :reopen],
    [:before_threshold, :lose_auto, :reopen, :commit],
    [:stage, :commit, :compact, :compact, :reopen],
    [:stage, :compact, :foreign, :compact, :reopen],
    [:stage, :crash_before_retain, :reopen, :compact],
    [:stage, :append_during_retain, :reopen],
    [:stage, :append_during_verification, :reopen],
    [:stage, :retain_first, :reopen],
    [:stage, :unverified_anchor, :reopen, :compact],
    [:stage, :compact, :no_seed, :read],
    [:stage, :read_without_roots],
    [:stage, :commit, :compact, :before_threshold, :stage, :bad_incremental, :reopen],
    [:stage, :stage, :oldest, :commit, :compact, :delete, :compact, :read]
  ]
  def run(adapter, fx, file) do
    seed = System.get_env("ELZOO_ARTIFACT_CHECKPOINT_SEED", "616") |> String.to_integer()
    :rand.seed(:exsss, {616, seed, 1})
    alphabet = if adapter == :memory, do: @base, else: @core
    pairs = for a <- alphabet, b <- alphabet, do: [a, b]

    triples =
      if adapter == :memory, do: for(a <- @core, b <- @core, c <- @core, do: [a, b, c]), else: []

    {count, depth} =
      case {adapter, System.get_env("ELZOO_ARTIFACT_CHECKPOINT_SOAK")} do
        {:memory, "1"} -> {16, 12}
        {:sql, x} when x != "1" -> {0, 6}
        _ -> {6, 6}
      end

    histories =
      case System.get_env("ELZOO_ARTIFACT_CHECKPOINT_REPLAY") do
        nil ->
          random =
            for _ <- List.duplicate(:run, count), do: for(_ <- 1..depth, do: Enum.random(@base))

          Enum.map(alphabet, &[&1]) ++ pairs ++ triples ++ @directed ++ random

        s ->
          allowed = @base ++ List.flatten(@directed)

          [
            Enum.map(String.split(s, ",", trim: true), fn name ->
              Enum.find(allowed, &(Atom.to_string(&1) == name)) ||
                flunk("unknown checkpoint command #{name}")
            end)
          ]
      end

    start = System.monotonic_time(:millisecond)

    for trace <- histories do
      case trial(fx, trace) do
        :ok ->
          :ok

        {:failure, tag, _, _} ->
          minimal = shrink(fx, trace, tag)
          {:failure, ^tag, wanted, observed} = trial(fx, minimal)

          flunk(
            "seed=#{seed} invariant=#{inspect(tag)} minimal=#{inspect(minimal)} expected=#{inspect(wanted, limit: 10)} observed=#{inspect(observed, limit: 10)}\nELZOO_ARTIFACT_CHECKPOINT_SEED=#{seed} ELZOO_ARTIFACT_CHECKPOINT_REPLAY=#{Enum.join(minimal, ",")} mix test --only artifact_checkpoint_#{adapter}_history #{file}"
          )
      end
    end

    IO.puts(
      "ELZOO artifact_checkpoint #{adapter} histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
    )
  end

  defp shrink(fx, trace, tag) do
    shorter =
      Enum.find_value(Enum.with_index(trace), fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failure, ^tag, _, _}, trial(fx, candidate)), do: candidate
      end)

    if shorter, do: shrink(fx, shorter, tag), else: trace
  end

  defp expect(_, same, same), do: :ok
  defp expect(tag, wanted, actual), do: throw({:failure, tag, wanted, actual})

  defp trial(fx, trace) do
    tenant = "ckpt-" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)
    id = "stream"

    ctx =
      Map.merge(fx, %{
        id: id,
        c: H.caller(tenant),
        stream: "artifact/#{tenant}/#{id}",
        prefix: "artifacts/#{tenant}/#{id}/"
      })

    ctx = %{ctx | art: open(ctx)}
    m = %{events: [], versions: %{}, first: false, low: 0, incremental: nil, anchor: nil}

    try do
      observe(ctx, m)

      Enum.reduce(trace, {ctx, m}, fn event, {ctx, m} ->
        {ctx, next} = step(event, ctx, m)
        observe(ctx, next)
        {ctx, next}
      end)

      :ok
    rescue
      e ->
        [{mod, fun, _, _} | _] = __STACKTRACE__
        {:failure, {:exception, mod, fun, e.__struct__}, :returned, :raised}
    catch
      {:failure, _, _, _} = failure -> failure
    after
      %{status: :listed, keys: keys} =
        ObjectStore.list(ctx.object_store, ctx.prefix, page_size: 1000)

      for k <- keys, do: ObjectStore.delete(ctx.object_store, k)
    end
  end

  defp open(ctx) do
    {:ok, art} =
      Artifact.new(
        store: ctx.store,
        object_store: ctx.object_store,
        clock: {:manual, ctx.clock},
        staging_ttl_ms: 60_000,
        checkpoint_rows: 16,
        checkpoint_chunk_records: 1,
        checkpoint_fanout: 2
      )

    art
  end

  defp selected(%{first: true}), do: 1
  defp selected(m), do: max(1, map_size(m.versions))
  defp rev(m), do: length(m.events)
  defp key(family), do: CheckpointTree.root_version(:artifact, family)
  defp last_root(m), do: max(m.incremental || 0, m.anchor || 0)

  defp intercepted(ctx, probe),
    do: %{ctx | art: %{ctx.art | store: CountingStore.wrap(ctx.store, self(), probe)}}

  defp append(m, kind, v, k), do: %{m | events: m.events ++ [{kind, v, k}]}

  defp application_row(m, kind, v, rec, mode) do
    next = m |> put_in([:versions, v], rec) |> append(kind, v, rec.key)

    if rev(next) - last_root(m) >= 16 and mode != :refuse_auto do
      Map.put(next, if(last_root(m) == 0, do: :anchor, else: :incremental), rev(next))
    else
      next
    end
  end

  defp stage(ctx, m, mode) do
    v = map_size(m.versions) + 1
    bytes = "version-#{v}"
    result = Artifact.stage(ctx.art, ctx.c, ctx.id, H.input(bytes))
    expect({:stage_result, mode}, {:ok, v, :staging}, reply(result))
    {:ok, rec} = result

    application_row(
      m,
      "artifact_staged",
      v,
      %{key: rec.object_key, bytes: bytes, state: :staging},
      mode
    )
  end

  defp reply({:ok, %{record: rec, object: o}}), do: {:ok, rec.version, rec.state, o}
  defp reply({:ok, %{version: v, state: state}}), do: {:ok, v, state}
  defp reply(r), do: r
  defp step(:read, ctx, m), do: {ctx, m}
  defp step(:oldest, ctx, m), do: {ctx, %{m | first: true}}
  defp step(:reopen, ctx, m), do: {%{ctx | art: open(ctx)}, m}
  defp step(:stage, ctx, m), do: {ctx, stage(ctx, m, :normal)}

  defp step(event, ctx, m) when event in [:foreign, :before_threshold] do
    count = if event == :foreign, do: 1, else: max(0, 15 - (rev(m) - last_root(m)))
    CheckpointScenarios.append_foreign(ctx.store, ctx.stream, count)
    {ctx, %{m | events: m.events ++ List.duplicate({"foreign", nil, nil}, count)}}
  end

  defp step(op, ctx, m) when op in [:commit, :delete] do
    v = selected(m)

    {wanted, next} =
      case {op, m.versions[v]} do
        {_, nil} ->
          {{:error, :not_found}, m}

        {_, %{state: :deleted}} ->
          {{:error, :deleted}, m}

        {:delete, %{state: :staging}} ->
          {{:error, {:invalid, :state}}, m}

        {:commit, %{state: :committed}} ->
          {{:ok, v, :committed}, m}

        {:commit, d} ->
          {{:ok, v, :committed},
           application_row(m, "artifact_committed", v, %{d | state: :committed}, :normal)}

        {:delete, d} ->
          {{:ok, v, :deleted, :deleted},
           application_row(m, "artifact_deleted", v, %{d | state: :deleted}, :normal)}
      end

    expect({:operation, op}, wanted, reply(apply(Artifact, op, [ctx.art, ctx.c, ctx.id, v])))
    {ctx, next}
  end

  defp step(mode, ctx, m) when mode in [:refuse_auto, :lose_auto] do
    if rev(m) - last_root(m) == 15 do
      owner = self()
      ref = make_ref()
      {module, _} = ctx.store
      root = key(if(last_root(m) == 0, do: :anchor, else: :incremental))

      probe = fn
        :put_checkpoint, [%{stream: stream, fold_version: version} = cp]
        when stream == ctx.stream and version == root ->
          send(owner, {ref, cp.sequence})

          if mode == :lose_auto do
            {:committed, _} = module.put_checkpoint(ctx.store, cp)
            {:reply, {:indeterminate, %{cause: :timeout}}}
          else
            {:reply, {:error, :unavailable}}
          end

        _, _ ->
          :pass
      end

      next = stage(intercepted(ctx, probe), m, mode)
      expect(:auto_write_sample, rev(m) + 1, received(ref))
      {ctx, next}
    else
      {ctx, m}
    end
  end

  defp step(:compact, ctx, m) do
    result = Artifact.compact(ctx.art, ctx.c, ctx.id)

    if map_size(m.versions) == 0 do
      expect(:empty_compact, {:error, :not_found}, result)
      {ctx, m}
    else
      expect(:compaction, success(ctx, rev(m)), result)
      {ctx, retained(m, rev(m))}
    end
  end

  defp step(mode, ctx, m)
       when mode in [:append_during_retain, :retain_first, :crash_before_retain] do
    if map_size(m.versions) > 0 and m.low < rev(m) do
      {ctx, paused_compaction(ctx, m, mode)}
    else
      {ctx, m}
    end
  end

  defp step(:append_during_verification, ctx, m) do
    target = rev(m)

    if map_size(m.versions) > 0 and m.anchor != target do
      ref = make_ref()
      owner = self()
      {module, _} = ctx.store
      anchor = key(:anchor)

      probe = fn
        :read_checkpoint, [stream, ^target, ^anchor] when stream == ctx.stream ->
          result = module.read_checkpoint(ctx.store, stream, target, anchor)

          if match?({:ok, %{}}, result) and not Process.get(ref, false) do
            Process.put(ref, true)
            {:ok, before} = Store.read(ctx.store, :head, [stream])
            Task.async(fn -> H.append_foreign!(ctx.store, stream) end) |> Task.await()
            {:ok, after_write} = Store.read(ctx.store, :head, [stream])

            send(
              owner,
              {ref,
               {before.low_water, before.revision, after_write.low_water, after_write.revision}}
            )
          end

          {:reply, result}

        _, _ ->
          :pass
      end

      result = Artifact.compact(intercepted(ctx, probe).art, ctx.c, ctx.id)
      expect(:append_before_retention, {m.low, target, m.low, target + 1}, received(ref))
      expect(:retained_sample_only, success(ctx, target), result)
      next = m |> append("foreign", nil, nil) |> retained(target)
      {ctx, next}
    else
      {ctx, m}
    end
  end

  defp step(:unverified_anchor, ctx, m) do
    if map_size(m.versions) > 0 and m.anchor != rev(m) do
      ref = make_ref()
      owner = self()
      {module, _} = ctx.store
      anchor = key(:anchor)

      probe = fn
        :read_checkpoint, [stream, seq, ^anchor] when stream == ctx.stream ->
          # The root can be written but subsequently be unreadable. Lose the
          # verified root read only after the physical write succeeds.
          case module.read_checkpoint(ctx.store, stream, seq, anchor) do
            {:ok, %{}} ->
              send(owner, {ref, seq})
              {:reply, {:ok, :absent}}

            other ->
              {:reply, other}
          end

        _, _ ->
          :pass
      end

      result = Artifact.compact(intercepted(ctx, probe).art, ctx.c, ctx.id)
      expect(:unverified_root_result, {:error, {:store_damaged, :checkpoint}}, result)
      expect(:anchor_verification_attempt, rev(m), received(ref))
      {ctx, %{m | anchor: rev(m)}}
    else
      {ctx, m}
    end
  end

  defp step(mode, ctx, m) when mode in [:bad_incremental, :no_seed, :read_without_roots] do
    ref = make_ref()
    owner = self()
    {module, _} = ctx.store
    inc = key(:incremental)
    anchor = key(:anchor)

    probe = fn
      :latest_checkpoint, [stream, ^inc] when stream == ctx.stream and mode == :bad_incremental ->
        case module.latest_checkpoint(ctx.store, stream, inc) do
          {:ok, %{} = root} -> {:reply, {:ok, %{root | model: <<0>>}}}
          result -> {:reply, result}
        end

      :latest_checkpoint, [stream, _] when stream == ctx.stream and mode != :bad_incremental ->
        {:reply, {:ok, :none}}

      :read_checkpoint, [stream, seq, ^anchor] when stream == ctx.stream ->
        send(owner, {ref, seq})
        if mode == :bad_incremental, do: :pass, else: {:reply, {:ok, :absent}}

      _, _ ->
        :pass
    end

    problem = intercepted(ctx, probe)

    if mode == :bad_incremental or m.low == 0 do
      public(problem, m)

      if mode == :bad_incremental and m.low > 0 and (m.incremental || 0) > (m.anchor || 0),
        do: expect(:fallback_anchor, m.low, received(ref))
    else
      wanted = {:error, {:store_damaged, :incomplete_prefix}}
      expect(:pruned_without_seed, wanted, Artifact.versions(problem.art, ctx.c, ctx.id))
      expect(:pruned_selective, wanted, Artifact.head(problem.art, ctx.c, ctx.id))
    end

    {ctx, m}
  end

  defp success(ctx, n), do: {:ok, %{stream: ctx.stream, revision: n, retained_through: n}}
  defp retained(m, n), do: %{m | low: n, anchor: n, incremental: if(m.incremental == n, do: n)}

  defp received(ref) do
    receive do
      {^ref, value} -> value
    after
      0 -> :missing
    end
  end

  defp paused_compaction(ctx, m, mode) do
    owner = self()
    ref = make_ref()

    probe = fn
      :retain, [stream, low, target, _] when stream == ctx.stream ->
        send(owner, {ref, :paused, self(), low, target})

        receive do
          {^ref, :go} -> :pass
        after
          8_000 -> {:reply, {:error, :unavailable}}
        end

      _, _ ->
        :pass
    end

    wrapped = intercepted(ctx, probe)

    {pid, mon} =
      spawn_monitor(fn ->
        result = Artifact.compact(wrapped.art, ctx.c, ctx.id)
        send(owner, {ref, :compacted, result})
      end)

    target = rev(m)
    anchored = %{m | anchor: target}

    try do
      receive do
        {^ref, :paused, ^pid, low, seen} -> expect(:retain_sample, {m.low, target}, {low, seen})
      after
        4000 -> expect(:retention_barrier, :entered, :missing)
      end

      observe(ctx, anchored)

      case mode do
        :crash_before_retain ->
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^mon, :process, ^pid, reason} -> expect(:compactor_crash, :killed, reason)
          after
            4000 -> expect(:compactor_crash, :killed, :still_running)
          end

          anchored

        :append_during_retain ->
          {_, advanced} = step(:foreign, ctx, anchored)
          observe(ctx, advanced)
          expect(:sampled_retention_reply, success(ctx, target), release(pid, ref))
          retained(advanced, target)

        :retain_first ->
          H.retain!(ctx.store, ctx.stream, target)
          next = retained(anchored, target)
          observe(ctx, next)
          expect(:competing_retention, {:error, :contended}, release(pid, ref))
          next
      end
    after
      Process.exit(pid, :kill)
      Process.demonitor(mon, [:flush])
    end
  end

  defp release(pid, ref) do
    send(pid, {ref, :go})

    receive do
      {^ref, :compacted, result} -> result
    after
      4000 -> :missing
    end
  end

  defp public(ctx, m) do
    wanted = for {v, d} <- Enum.sort(m.versions), do: {v, d.state, d.key}

    full =
      case Artifact.versions(ctx.art, ctx.c, ctx.id) do
        {:ok, rs} -> {:ok, Enum.map(rs, &{&1.version, &1.state, &1.object_key})}
        other -> other
      end

    expect(:version_view, if(wanted == [], do: {:error, :not_found}, else: {:ok, wanted}), full)
    live = for {v, d} <- m.versions, d.state == :committed, do: v

    expect(
      :selective_head,
      if(live == [], do: {:error, :not_found}, else: {:ok, Enum.max(live), :committed}),
      reply(Artifact.head(ctx.art, ctx.c, ctx.id))
    )

    for {v, d} <- m.versions do
      {:ok, %{record: rec, object: evidence}} =
        Artifact.status(ctx.art, ctx.c, %{artifact_id: ctx.id, version: v})

      expect(
        :selective_status,
        {v, d.state, d.key, if(d.state == :deleted, do: :absent, else: :verified)},
        {rec.version, rec.state, rec.object_key, evidence}
      )

      result =
        case Artifact.get(ctx.art, ctx.c, ctx.id, v) do
          {:ok, %{bytes: bytes}} -> {:ok, bytes}
          other -> other
        end

      wanted_read =
        case d.state do
          :staging -> {:error, {:invalid, :state}}
          :deleted -> {:error, :deleted}
          :committed -> {:ok, d.bytes}
        end

      expect(:historical_read, wanted_read, result)
    end
  end

  defp expected_root(events, sequence) do
    events
    |> Enum.take(sequence)
    |> Enum.reduce(%{}, fn
      {"artifact_staged", v, k}, acc -> Map.put(acc, v, {:staging, k, false})
      {"artifact_committed", v, k}, acc -> Map.put(acc, v, {:committed, k, true})
      {"artifact_deleted", v, k}, acc -> Map.put(acc, v, {:deleted, k, true})
      {"foreign", nil, nil}, acc -> acc
    end)
  end

  defp observe(ctx, m) do
    {rows, head} = H.stream_rows(ctx.store, ctx.stream)
    expect(:physical_floor, {m.low, rev(m)}, {head.low_water, head.revision})

    actual =
      for {row, i} <- Enum.with_index(rows, m.low + 1) do
        expect(:tail_sequence, {ctx.stream, i}, {row.stream, row.sequence})
        p = Jason.decode!(row.payload)
        {row.kind, p["version"], p["object_key"]}
      end

    expect(:retained_tail, Enum.drop(m.events, m.low), actual)

    for family <- [:incremental, :anchor] do
      {:ok, root} = Store.read(ctx.store, :latest_checkpoint, [ctx.stream, key(family)])

      if is_map(root) do
        scope = %{tenant: ctx.c.tenant, artifact_id: ctx.id}
        loaded = CheckpointTree.load(ctx.store, ctx.stream, scope, :artifact, root, head)

        actual =
          case loaded do
            {:ok, tree} ->
              Map.new(tree.values, fn %{record: r, committed: was_committed} ->
                {r.version, {r.state, r.object_key, was_committed}}
              end)

            error ->
              error
          end

        expect({:checkpoint_contents, family}, expected_root(m.events, root.sequence), actual)
      end

      observed =
        case root do
          x when x in [:absent, :none] -> nil
          cp -> {cp.stream, cp.fold_version, cp.sequence}
        end

      expect(
        {:checkpoint_root, family},
        if(m[family], do: {ctx.stream, key(family), m[family]}),
        observed
      )
    end

    public(ctx, m)
  end
end

defmodule Elzoo.Artifact.CleanupScenarios do
  @moduledoc false
  import ExUnit.Assertions

  alias Elzoo.Artifact
  alias Elzoo.Artifact.{CheckpointScenarios, CountingStore, Record, TestClock}
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.DurableLog.Store

  def cost_fixture(%{art: base, clock: clock}, count) do
    TestClock.set(clock, H.epoch())
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 8, checkpoint_fanout: 4}
    caller = H.caller("cleanup-cost-#{Record.stage_segment()}")
    id = "artifact"
    stream = Record.stream(caller.tenant, id)
    assert {:ok, first} = Artifact.put(art, caller, id, H.input("first"))
    assert %{status: :committed} = Elzoo.ObjectStore.delete(art.object_store, first.object_key)
    now = H.epoch() + art.staging_ttl_ms

    first_deleted = %{first | state: :deleted}

    initial = [
      {Record.deleted(), 1, Record.payload(first_deleted)},
      {Record.absent(), 1, Record.absent_payload(first_deleted, :deleted, now)}
    ]

    # Reap's pending/due records cover both of the final two chunks at
    # both fixture sizes. Delete-all reads those same two chunks.
    specs =
      Enum.flat_map(2..(count + 10), fn version ->
        offset = version - count
        key = Record.object_key(caller.tenant, id, version, first.sha256)
        record = %{first | version: version, object_key: key}
        record = if offset in 9..10, do: %{record | retain_until_unix_ms: now}, else: record
        staged = {Record.staged(), 1, Record.payload(%{record | state: :staging})}
        committed = {Record.committed(), 1, Record.payload(record)}
        deleted = %{record | state: :deleted}

        cond do
          offset <= 0 ->
            [
              staged,
              committed,
              {Record.deleted(), 1, Record.payload(deleted)},
              {Record.absent(), 1, Record.absent_payload(deleted, :deleted, now)}
            ]

          offset in 1..3 ->
            [staged, committed, {Record.deleted(), 1, Record.payload(deleted)}]

          true ->
            [staged, committed]
        end
      end)

    CheckpointScenarios.append_specs(art.store, stream, initial ++ specs)
    # The three pending records model earlier refused deletion (keys
    # still present); due and untouched live versions also hold bytes.
    for version <- (count + 1)..(count + 10) do
      key = Record.object_key(caller.tenant, id, version, first.sha256)
      assert %{status: :committed} = Elzoo.ObjectStore.put(art.object_store, key, "first")
    end

    assert {:ok, %{retained_through: revision}} = Artifact.compact(art, caller, id)
    TestClock.set(clock, now)
    {art, caller, id, stream, revision}
  end

  def cost(fixture, fake, count, operation) do
    {art, caller, id, stream, revision} = cost_fixture(fixture, count)
    wrapped = %{art | store: CountingStore.wrap(art.store, self())}

    deletes = fn ->
      if fake, do: Enum.count(H.fake_requests(fake), &match?({"delete", _}, &1)), else: 0
    end

    before = deletes.()
    expected = if operation == :reap, do: 5, else: 10
    mfa = {Elzoo.ObjectStore, :delete, 3}
    assert :erlang.trace_pattern(mfa, true, [:call_count]) == 1

    result =
      try do
        assert {:ok, result} = apply(Artifact, operation, [wrapped, caller, id])
        assert :erlang.trace_info(mfa, :call_count) == {:call_count, expected}
        result
      after
        :erlang.trace_pattern(mfa, false, [:call_count])
      end

    assert map_size(result.object) + map_size(result.cleanup) == expected
    assert length(result.confirmed) == expected, inspect(result)
    if fake, do: assert(deletes.() - before == expected)
    assert_received {:store, :head, ^stream}
    for _ <- 1..2, do: assert_received({:store, :latest_checkpoint, ^stream})
    refute_received {:store, :latest_checkpoint, ^stream}
    # Both acted-on leaves share the rightmost path to their parent.
    depth = if count == 50, do: 2, else: 3
    assert cleanup_child_reads(stream) == depth + 1
    refute_received {:store, :read, ^stream, _}
    assert {:ok, %{revision: updated}} = Store.read(art.store, :head, [stream])
    assert updated == revision + expected + map_size(result.object)
  end

  def distinct_due_paths(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 1, checkpoint_fanout: 4}
    c = H.caller("distinct-cleanup-aggregates")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    deadline = H.epoch() + art.staging_ttl_ms
    assert {:ok, %{version: 1}} = Artifact.stage(art, c, id, H.input("stage"))

    assert {:ok, %{version: 2}} =
             Artifact.put(art, c, id, Map.put(H.input("due"), :retain_until_unix_ms, deadline))

    assert {:ok, %{version: 3}} = Artifact.put(art, c, id, H.input("live"))
    assert {:ok, %{retained_through: 5}} = Artifact.compact(art, c, id)
    TestClock.set(clock, deadline)
    counted = %{art | store: CountingStore.wrap(art.store, self())}
    before = delete_count(fake)

    assert {:ok, %{reaped: [1, 2], confirmed: [1, 2], cleanup: %{}}} =
             Artifact.reap(counted, c, id)

    assert delete_count(fake) - before == 2
    for _ <- 1..2, do: assert_received({:store, :read_checkpoint, ^stream})
    refute_received {:store, :read_checkpoint, ^stream}
    assert {:ok, %{version: 3, state: :committed}} = Artifact.head(art, c, id)
  end

  def confirmation(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("confirmation")
    id = "version"
    stream = Record.stream(c.tenant, id)
    assert {:ok, first} = Artifact.put(art, c, id, H.input("bytes"))
    assert {:ok, %{version: 2}} = Artifact.put(art, c, id, H.input("bytes"))
    assert {:ok, %{version: 3} = third} = Artifact.put(art, c, id, H.input("bytes"))
    now = H.epoch() + art.staging_ttl_ms
    TestClock.set(clock, now)

    handler = make_ref()
    parent = self()

    assert :ok =
             :telemetry.attach(
               handler,
               [:elzoo, :artifact, :deleted],
               fn _event, measurement, metadata, _config ->
                 send(parent, {measurement.version, metadata.object, metadata.confirmed})
               end,
               nil
             )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)

    H.fake_fail_once(fake, :delete, 403)
    assert {:ok, %{object: :refused}} = Artifact.delete(art, c, id, 1)
    H.fake_fail_once(fake, :delete, 500)
    assert {:ok, %{object: :unknown}} = Artifact.delete(art, c, id, 2)
    assert {:ok, %{object: :deleted}} = Artifact.delete(art, c, id, 3)

    assert %{status: :found} = Elzoo.ObjectStore.head(art.object_store, first.object_key)
    assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, third.object_key)
    assert [{3, "deleted", ^now}] = stamped(art.store, stream)
    assert_received {1, :refused, false}
    assert_received {2, :unknown, false}
    assert_received {3, :deleted, true}

    before = delete_count(fake)

    assert {:ok, %{cleanup: %{1 => :deleted, 2 => :deleted}, confirmed: [1, 2]}} =
             Artifact.reap(art, c, id)

    assert delete_count(fake) - before == 2
    assert Enum.sort(stamped(art.store, stream)) == Enum.map(1..3, &{&1, "deleted", now})
    before = H.fake_requests(fake)
    assert {:ok, %{cleanup: %{}, confirmed: []}} = Artifact.reap(art, c, id)
    assert H.fake_requests(fake) == before
  end

  def regressed_clock(%{art: base, clock: clock}) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("regressed-clock")
    id = "version"
    stream = Record.stream(c.tenant, id)
    assert {:ok, rec} = Artifact.put(art, c, id, H.input("bytes"))
    expiry = H.epoch() + art.staging_ttl_ms
    deletion_stamp = expiry + 10
    deleted = %{rec | state: :deleted, state_at: deletion_stamp}

    CheckpointScenarios.append_specs(art.store, stream, [
      {Record.deleted(), Record.version(), Record.payload(deleted)}
    ])

    TestClock.set(clock, expiry)

    assert {:ok, %{complete: false, cleanup: %{1 => :deleted}, confirmed: []} = result} =
             Artifact.delete_all(art, c, id)

    refute Map.has_key?(result, :interrupted)
    assert stamped(art.store, stream) == []

    TestClock.set(clock, deletion_stamp)
    assert {:ok, %{complete: true, confirmed: [1]}} = Artifact.delete_all(art, c, id)
    assert stamped(art.store, stream) == [{1, "deleted", deletion_stamp}]
    assert {:ok, [%{state: :deleted}]} = Artifact.versions(art, c, id)
  end

  def invalid_confirmation_clock(%{art: base, clock: clock}) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("invalid-confirmation-clock")
    id = "version"
    stream = Record.stream(c.tenant, id)
    assert {:ok, rec} = Artifact.put(art, c, id, H.input("bytes"))
    deletion_stamp = H.epoch() + art.staging_ttl_ms
    deleted = %{rec | state: :deleted, state_at: deletion_stamp}

    CheckpointScenarios.append_specs(art.store, stream, [
      {Record.deleted(), Record.version(), Record.payload(deleted)}
    ])

    assert %{status: :found} = Elzoo.ObjectStore.head(art.object_store, rec.object_key)

    # The reading clears both lower bounds, but is outside the valid
    # signed-bigint timestamp domain. No confirmation may be attempted.
    invalid = 0x8000000000000000
    refute Record.stamp?(invalid)
    TestClock.set(clock, invalid)
    parent = self()

    intercept = fn
      :append, [^stream, _, _, _] ->
        send(parent, :invalid_clock_append)
        :pass

      _, _ ->
        :pass
    end

    counted = %{art | store: CountingStore.wrap(art.store, self(), intercept)}

    assert {:ok, result} = Artifact.delete_all(counted, c, id)
    refute_received :invalid_clock_append
    assert %{complete: false, cleanup: %{1 => :deleted}, confirmed: []} = result
    refute Map.has_key?(result, :interrupted)
    assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key)
    assert stamped(art.store, stream) == []

    TestClock.set(clock, deletion_stamp)
    assert {:ok, %{complete: true, confirmed: [1]}} = Artifact.delete_all(art, c, id)
    assert stamped(art.store, stream) == [{1, "deleted", deletion_stamp}]
    assert {:ok, [%{state: :deleted}]} = Artifact.versions(art, c, id)
  end

  def repeat_window(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("window-repeat")
    id = "version"
    stream = Record.stream(c.tenant, id)

    assert {:ok, committed} = Artifact.put(art, c, id, H.input("committed"))
    assert {:ok, staging} = Artifact.stage(art, c, id, H.input("staging"))

    assert {:ok, %{complete: false, unsettled: [2], confirmed: []}} =
             Artifact.delete_all(art, c, id)

    before = delete_count(fake)

    assert {:ok, %{complete: false, unsettled: [2], confirmed: [], cleanup: cleanup}} =
             Artifact.delete_all(art, c, id)

    assert cleanup == %{1 => :deleted, 2 => :deleted}
    assert delete_count(fake) - before == 2
    assert stamped(art.store, stream) == []

    # The replayed upload can land before the declared window expires.
    assert %{status: :committed} =
             Elzoo.ObjectStore.put(art.object_store, committed.object_key, "committed")

    TestClock.advance(clock, art.staging_ttl_ms)
    before = delete_count(fake)

    assert {:ok, past_window} = Artifact.delete_all(art, c, id)
    assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, committed.object_key)
    assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, staging.object_key)
    assert delete_count(fake) - before == 2
    assert %{complete: true, unsettled: [], confirmed: [1, 2]} = past_window

    before = H.fake_requests(fake)

    assert {:ok, %{complete: true, cleanup: %{}, confirmed: []}} =
             Artifact.delete_all(art, c, id)

    assert H.fake_requests(fake) == before

    assert {:ok, _} = Artifact.compact(art, c, id)
    counted = %{art | store: CountingStore.wrap(art.store, self())}

    assert {:ok, %{complete: true, cleanup: %{}, confirmed: []}} =
             Artifact.delete_all(counted, c, id)

    assert H.fake_requests(fake) == before
    refute_received {:store, :read_checkpoint, ^stream}
    refute_received {:store, :read, ^stream, _}

    # A broken Need is reported separately from an unrecorded key even
    # when that other key names the same recorded version.
    fake_key = Record.object_key(c.tenant, id, 1, Record.content_hash(1, "different"))

    assert %{status: :committed} =
             Elzoo.ObjectStore.put(art.object_store, committed.object_key, "committed")

    assert %{status: :committed} = Elzoo.ObjectStore.put(art.object_store, fake_key, "different")
    before = delete_count(fake)
    assert {:ok, %{cleanup: %{}, confirmed: []}} = Artifact.reap(art, c, id)
    assert {:ok, %{cleanup: %{}, complete: true}} = Artifact.delete_all(art, c, id)
    assert delete_count(fake) == before

    assert {:ok, %{stray: stray, deleted: unrecorded, kept: 0}} =
             Artifact.sweep_unrecorded(art, c, id)

    assert stray == %{committed.object_key => :deleted}
    assert unrecorded == %{fake_key => :deleted}
    assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, committed.object_key)
    assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, fake_key)
    assert {:ok, %{cleanup: %{}, confirmed: []}} = Artifact.reap(art, c, id)
  end

  def committed_window(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("committed-window")
    id = "version"
    stream = Record.stream(c.tenant, id)

    assert {:ok, record} = Artifact.put(art, c, id, H.input("bytes"))
    assert {:ok, %{complete: true} = early} = Artifact.delete_all(art, c, id)
    early_stamps = stamped(art.store, stream)

    assert %{status: :committed} =
             Elzoo.ObjectStore.put(art.object_store, record.object_key, "bytes")

    before = delete_count(fake)
    assert {:ok, replay} = Artifact.reap(art, c, id)
    assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, record.object_key)
    assert delete_count(fake) - before == 1
    assert %{confirmed: []} = early
    assert early_stamps == []
    assert %{cleanup: %{1 => :deleted}, confirmed: []} = replay
    assert stamped(art.store, stream) == []

    TestClock.advance(clock, art.staging_ttl_ms)
    assert {:ok, %{cleanup: %{1 => :deleted}, confirmed: [1]}} = Artifact.reap(art, c, id)
    before = H.fake_requests(fake)
    assert {:ok, %{cleanup: %{}, confirmed: []}} = Artifact.reap(art, c, id)
    assert H.fake_requests(fake) == before
  end

  def legacy_window(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("legacy-upload-window")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    assert {:ok, original} = Artifact.stage(art, c, "template", H.input("bytes"))

    legacy = %{
      original
      | artifact_id: id,
        upload: :committed,
        object_key: Record.object_key(c.tenant, id, 1, original.sha256)
    }

    assert %{status: :committed} =
             Elzoo.ObjectStore.put(art.object_store, legacy.object_key, "bytes")

    CheckpointScenarios.append_specs(art.store, stream, [
      {Record.staged(), 1, Record.payload(legacy)}
    ])

    assert {:ok, %{object: :deleted}} = Artifact.abort(art, c, %{artifact_id: id, version: 1})

    assert {:ok, %{complete: false, unsettled: [], confirmed: [], cleanup: %{1 => :deleted}}} =
             Artifact.delete_all(art, c, id)

    assert stamped(art.store, stream) == []
    TestClock.advance(clock, art.staging_ttl_ms)
    assert {:ok, %{complete: true, confirmed: [1]}} = Artifact.delete_all(art, c, id)
    assert [{1, "deleted", _}] = stamped(art.store, stream)
    before = H.fake_requests(fake)
    assert {:ok, %{complete: true, cleanup: %{}}} = Artifact.delete_all(art, c, id)
    assert H.fake_requests(fake) == before
  end

  def confirmation_failure(%{art: base, clock: clock}, mode) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("confirmation-#{mode}")
    id = "version"
    stream = Record.stream(c.tenant, id)
    assert {:ok, rec} = Artifact.put(art, c, id, H.input("bytes"))
    assert {:ok, %{complete: true, confirmed: []}} = Artifact.delete_all(art, c, id)
    assert %{status: :committed} = Elzoo.ObjectStore.put(art.object_store, rec.object_key, "bytes")
    TestClock.advance(clock, art.staging_ttl_ms)
    parent = self()

    intercept = fn
      :append, [^stream, _expected, [%{kind: "artifact_absent"}], _] = args ->
        assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key)
        send(parent, :confirm_attempt)

        case mode do
          :failed ->
            {:reply, {:error, :unavailable}}

          :landed ->
            {module, _opts} = art.store
            assert {:committed, _} = apply(module, :append, [art.store | args])
            {:reply, {:error, :unavailable}}

          :race ->
            assert {:ok, %{confirmed: [1]}} = Artifact.reap(art, c, id)
            :pass
        end

      _, _ ->
        :pass
    end

    counted = %{art | store: CountingStore.wrap(art.store, self(), intercept)}
    assert {:ok, %{confirmed: [], confirm_interrupted: reason}} = Artifact.reap(counted, c, id)
    assert_received :confirm_attempt

    case mode do
      :failed ->
        assert reason == {:commit_failed, :indeterminate}
        assert stamped(art.store, stream) == []
        assert {:ok, %{confirmed: [1]}} = Artifact.reap(art, c, id)

      :landed ->
        assert reason == {:commit_failed, :indeterminate}
        assert {:ok, %{confirmed: [], cleanup: %{}}} = Artifact.reap(art, c, id)

      :race ->
        assert {:commit_failed, %{expected: _, observed: _}} = reason
        assert {:ok, %{confirmed: [], cleanup: %{}}} = Artifact.reap(art, c, id)
    end

    assert [{1, "deleted", _}] = stamped(art.store, stream)
  end

  def batch_interruption(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("confirmation-batches")
    id = "version"
    stream = Record.stream(c.tenant, id)

    for v <- 1..10 do
      assert {:ok, %{version: ^v}} = Artifact.put(art, c, id, H.input("bytes"))
    end

    assert {:ok, %{complete: true, confirmed: []}} = Artifact.delete_all(art, c, id)
    TestClock.advance(clock, art.staging_ttl_ms)
    parent = self()

    intercept = fn
      :append, [^stream, revision, [%{kind: "artifact_absent"} | _] = rows, _] ->
        send(parent, {:confirm_batch, revision, length(rows)})
        if revision == 34 and length(rows) == 4, do: {:reply, {:error, :unavailable}}, else: :pass

      _, _ ->
        :pass
    end

    counted = %{art | store: CountingStore.wrap(art.store, self(), intercept)}

    assert {:ok, result} = Artifact.reap(counted, c, id)

    # Batches are 4 + 4 + 2. The second fails; the final two-row
    # batch would succeed if mistakenly attempted at the same revision.
    assert_received {:confirm_batch, 30, 4}
    assert_received {:confirm_batch, 34, 4}
    refute_received {:confirm_batch, _, _}

    assert %{confirmed: [1, 2, 3, 4], confirm_interrupted: {:commit_failed, :indeterminate}} =
             result

    assert Enum.map(stamped(art.store, stream), &elem(&1, 0)) == [1, 2, 3, 4]
    before = delete_count(fake)

    pending = Enum.to_list(5..10)
    cleanup = Map.new(pending, &{&1, :deleted})
    assert {:ok, %{confirmed: ^pending, cleanup: ^cleanup}} = Artifact.reap(art, c, id)
    assert delete_count(fake) - before == 6
    assert Enum.map(stamped(art.store, stream), &elem(&1, 0)) == Enum.to_list(1..10)
  end

  def retry_after_confirmation(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("confirmation-retry")
    id = "version"
    stream = Record.stream(c.tenant, id)
    assert {:ok, _} = Artifact.put(art, c, id, H.input("one"))
    assert {:ok, %{complete: true, confirmed: []}} = Artifact.delete_all(art, c, id)
    TestClock.advance(clock, art.staging_ttl_ms)

    intercept = fn
      :append, [^stream, _, [%{kind: "artifact_absent"}], _] = args ->
        {module, _opts} = art.store
        assert {:committed, revision} = apply(module, :append, [art.store | args])
        assert {:ok, %{version: 2}} = Artifact.stage(art, c, id, H.input("two"))
        {:reply, {:committed, revision}}

      _, _ ->
        :pass
    end

    counted = %{art | store: CountingStore.wrap(art.store, self(), intercept)}
    before = delete_count(fake)

    assert {:ok,
            %{
              complete: false,
              confirmed: [1],
              cleanup: %{1 => :deleted},
              deleted: [2],
              object: %{2 => :deleted},
              unsettled: [2]
            } = result} =
             Artifact.delete_all(counted, c, id)

    refute Map.has_key?(result, :interrupted)
    assert delete_count(fake) - before == 2
    TestClock.advance(clock, art.staging_ttl_ms)
    assert {:ok, %{complete: true, confirmed: [2]}} = Artifact.delete_all(art, c, id)
  end

  def concurrent_cleaner_during_erase(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("concurrent-cleaner")
    id = "version"
    stream = Record.stream(c.tenant, id)

    for v <- 1..6 do
      assert {:ok, %{version: ^v}} = Artifact.put(art, c, id, H.input("bytes"))
    end

    TestClock.advance(clock, art.staging_ttl_ms)

    intercept = fn
      :append, [^stream, 12, [%{kind: "artifact_deleted"} | _] = rows, _] = args ->
        assert length(rows) == 4
        {module, _opts} = art.store
        assert {:committed, 16} = apply(module, :append, [art.store | args])
        assert {:ok, %{confirmed: [1, 2, 3, 4]}} = Artifact.reap(art, c, id)
        {:reply, {:committed, 16}}

      _, _ ->
        :pass
    end

    counted = %{art | store: CountingStore.wrap(art.store, self(), intercept)}
    before = delete_count(fake)

    assert {:ok,
            %{
              complete: true,
              deleted: [1, 2, 3, 4, 5, 6],
              object: %{5 => :deleted, 6 => :deleted},
              cleanup: %{},
              confirmed: [5, 6]
            }} =
             Artifact.delete_all(counted, c, id)

    assert delete_count(fake) - before == 6
    assert Enum.map(stamped(art.store, stream), &elem(&1, 0)) == Enum.to_list(1..6)
  end

  def abort_and_interruption(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: :never}
    c = H.caller("abort-confirmation")
    id = "version"
    stream = Record.stream(c.tenant, id)
    assert {:ok, %{version: 1}} = Artifact.stage(art, c, id, H.input("early"))
    assert {:ok, %{object: :deleted}} = Artifact.abort(art, c, %{artifact_id: id, version: 1})
    assert stamped(art.store, stream) == []

    assert {:ok, %{version: 2}} = Artifact.stage(art, c, id, H.input("late"))
    TestClock.advance(clock, art.staging_ttl_ms)
    assert {:ok, %{object: :deleted}} = Artifact.abort(art, c, %{artifact_id: id, version: 2})
    assert [{2, "deleted", _}] = stamped(art.store, stream)

    reject_confirmation = fn
      :append, [^stream, _, [%{kind: "artifact_absent"}], _] ->
        {:reply, {:error, :unavailable}}

      _, _ ->
        :pass
    end

    failing = %{art | store: CountingStore.wrap(art.store, self(), reject_confirmation)}
    before = delete_count(fake)

    assert {:ok,
            %{
              complete: false,
              cleanup: %{1 => :deleted},
              confirmed: [],
              interrupted: {:commit_failed, :indeterminate}
            }} =
             Artifact.delete_all(failing, c, id)

    assert delete_count(fake) - before == 1
    assert [{2, "deleted", _}] = stamped(art.store, stream)
    assert {:ok, %{complete: true, confirmed: [1]}} = Artifact.delete_all(art, c, id)

    # A direct abort/delete keeps its original public result even if its
    # eligible confirmation append fails; later reap settles the obligation.
    assert {:ok, %{version: 3}} = Artifact.stage(art, c, id, H.input("abort"))
    assert {:ok, %{version: 4}} = Artifact.put(art, c, id, H.input("delete"))
    TestClock.advance(clock, art.staging_ttl_ms)

    assert {:ok, %{record: %{state: :deleted}, object: :deleted}} =
             Artifact.abort(failing, c, %{artifact_id: id, version: 3})

    assert {:ok, %{record: %{state: :deleted}, object: :deleted}} =
             Artifact.delete(failing, c, id, 4)

    assert Enum.sort(Enum.map(stamped(art.store, stream), &elem(&1, 0))) == [1, 2]
    assert {:ok, %{confirmed: [3, 4]}} = Artifact.reap(art, c, id)
  end

  def pending_tail(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: 16}
    c = H.caller("pending-tail")
    id = "version"
    stream = Record.stream(c.tenant, id)
    assert {:ok, _} = Artifact.put(art, c, id, H.input("bytes"))
    assert {:ok, %{retained_through: 2}} = Artifact.compact(art, c, id)
    TestClock.advance(clock, art.staging_ttl_ms)

    H.fake_fail_once(fake, :delete, 403)
    assert {:ok, %{object: :refused}} = Artifact.delete(art, c, id, 1)
    assert stamped(art.store, stream) == []
    before = delete_count(fake)

    assert {:ok, %{cleanup: %{1 => :deleted}, confirmed: [1]}} = Artifact.reap(art, c, id)
    assert delete_count(fake) - before == 1
    assert [{1, "deleted", _}] = stamped(art.store, stream)
  end

  def migration(%{art: base, clock: clock}, fake) do
    art = %{base | checkpoint_rows: 16, checkpoint_chunk_records: 8, checkpoint_fanout: 4}
    c = H.caller("cleanup-migration")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    assert {:ok, first} = Artifact.put(art, c, id, H.input("first"))
    assert %{status: :committed} = Elzoo.ObjectStore.delete(art.object_store, first.object_key)

    specs =
      [{Record.deleted(), 1, Record.payload(%{first | state: :deleted})}] ++
        Enum.flat_map(2..30, fn version ->
          key = Record.object_key(c.tenant, id, version, first.sha256)
          rec = %{first | version: version, object_key: key}

          [
            {Record.staged(), 1, Record.payload(%{rec | state: :staging})},
            {Record.committed(), 1, Record.payload(rec)},
            {Record.deleted(), 1, Record.payload(%{rec | state: :deleted})}
          ]
        end)

    CheckpointScenarios.append_specs(art.store, stream, specs)
    assert {:ok, %{retained_through: 90}} = Artifact.compact(art, c, id)
    TestClock.advance(clock, art.staging_ttl_ms)
    counted = %{art | store: CountingStore.wrap(art.store, self())}
    before = delete_count(fake)
    assert {:ok, %{confirmed: confirmed, cleanup: cleanup}} = Artifact.reap(counted, c, id)
    assert confirmed == Enum.to_list(1..30)
    assert cleanup == Map.new(1..30, &{&1, :deleted})
    assert delete_count(fake) - before == 30
    # The packed legacy anchor, with x=null, seeded the cleanup.
    for _ <- 1..4, do: assert_received({:store, :read_checkpoint, ^stream})
    refute_received {:store, :read, ^stream, _}
    assert length(stamped(art.store, stream)) == 30

    # Threshold 16 publishes the two touched chunks and their level-zero root.
    # The other two chunks stay linked to the pre-existing anchor.
    key = Elzoo.Artifact.CheckpointTree.root_version(:artifact, :incremental)

    for _ <- 1..2 do
      assert_received {:checkpoint_write,
                       %{stream: ^stream, sequence: 106, model: <<"{", _::binary>>}}
    end

    assert_received {:checkpoint_write, %{stream: ^stream, sequence: 106, fold_version: ^key}}
    refute_received {:checkpoint_write, %{stream: ^stream}}
    assert {:ok, root} = Store.read(art.store, :latest_checkpoint, [stream, key])
    assert {:ok, head} = Store.read(art.store, :head, [stream])
    scope = %{tenant: c.tenant, artifact_id: id}

    assert {:ok, tree} =
             Elzoo.Artifact.CheckpointTree.open(art.store, stream, scope, :artifact, root, head)

    assert Enum.map(tree.node.entries, & &1.sequence) == [106, 106, 90, 90]

    # Even without compaction the last 14 confirmation rows have to be
    # folded onto their two chunks, but there is no object work left.
    before = H.fake_requests(fake)

    assert {:ok, %{complete: true, confirmed: [], cleanup: %{}}} =
             Artifact.delete_all(counted, c, id)

    assert cleanup_child_reads(stream) == 2
    assert_received {:store, :read, ^stream, 15}
    refute_received {:store, :read, ^stream, _}
    assert H.fake_requests(fake) == before
    assert {:ok, %{confirmed: [], cleanup: %{}}} = Artifact.reap(art, c, id)
    assert H.fake_requests(fake) == before
  end

  defp stamped(store, stream) do
    {rows, _head} = H.stream_rows(store, stream)

    for %{kind: "artifact_absent", payload: payload} <- rows do
      %{"version" => version, "observed" => observed, "at" => at} = Jason.decode!(payload)
      {version, observed, at}
    end
  end

  defp cleanup_child_reads(stream, count \\ 0) do
    receive do
      {:store, :read_checkpoint, ^stream} -> cleanup_child_reads(stream, count + 1)
    after
      0 -> count
    end
  end

  defp delete_count(fake), do: Enum.count(H.fake_requests(fake), &match?({"delete", _}, &1))
end

defmodule Elzoo.Artifact.VersionHistory do
  @moduledoc false
  import ExUnit.Assertions, only: [flunk: 1]
  alias Elzoo.Artifact
  alias Elzoo.Artifact.{RecordFirstScenarios, TestClock, TestStore}
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.ObjectStore

  @core [:stage_a, :commit, :abort]
  @base @core ++ [:stage_b, :delete, :first, :latest, :read]
  @shared [
    [:boundary],
    [:stage_a, :stage_b, :race_first],
    [:stage_a, :stage_b, :race_last],
    [:stage_a, :commit, :stage_b, :stage_a],
    [:stage_a, :commit, :stage_b, :abort, :stage_a],
    [:stage_a, :commit, :reopen, :read],
    [:legacy, :commit, :read, :delete],
    [:stage_a, :remove, :commit],
    [:stage_a, :corrupt, :commit],
    [:stage_a, :tick_before, :commit],
    [:stage_a, :tick_exact, :commit, :abort],
    [:uncertain_upload, :commit],
    [:uncertain_record, :commit],
    [:crash_stage, :reopen, :commit, :abort],
    [:uncertain_upload, :late_upload, :reopen, :commit],
    [:stage_a, :commit, :corrupt, :read],
    [:stage_a, :stage_b, :commit, :first, :commit, :latest, :delete, :read]
  ]

  def run(adapter, fx, file) do
    seed = System.get_env("ELZOO_ARTIFACT_SEED", "613") |> String.to_integer()
    soak = System.get_env("ELZOO_ARTIFACT_SOAK") == "1"
    :rand.seed(:exsss, {613, seed, 1})
    base = if adapter == :memory, do: @base, else: @core
    pairs = for a <- base, b <- base, do: [a, b]

    triples =
      if adapter == :memory, do: for(a <- @core, b <- @core, c <- @core, do: [a, b, c]), else: []

    {count, depth} =
      case {adapter, soak} do
        {:memory, true} -> {16, 12}
        {:sql, false} -> {0, 6}
        _ -> {6, 6}
      end

    random = for _ <- List.duplicate(:run, count), do: for(_ <- 1..depth, do: Enum.random(@base))

    histories =
      case System.get_env("ELZOO_ARTIFACT_REPLAY") do
        nil ->
          Enum.map(base, &[&1]) ++ pairs ++ triples ++ @shared ++ random

        str ->
          allowed = @base ++ List.flatten(@shared)

          [
            for(
              name <- String.split(str, ",", trim: true),
              do:
                Enum.find(allowed, &(Atom.to_string(&1) == name)) || flunk("unknown event #{name}")
            )
          ]
      end

    start = System.monotonic_time(:millisecond)

    for trace <- histories do
      case trial(trace, fx) do
        :ok ->
          :ok

        {:failure, tag, _, _} ->
          minimal = shrink(trace, tag, fx)
          {:failure, ^tag, expected, observed} = trial(minimal, fx)

          flunk(
            "seed=#{seed} invariant=#{inspect(tag)} minimal=#{inspect(minimal)} expected=#{inspect(expected, limit: 8)} observed=#{inspect(observed, limit: 8)}\nELZOO_ARTIFACT_SEED=#{seed} ELZOO_ARTIFACT_REPLAY=#{Enum.join(minimal, ",")} mix test --only artifact_#{adapter}_history #{file}"
          )
      end
    end

    IO.puts(
      "ELZOO artifact #{adapter} histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
    )
  end

  defp shrink(trace, tag, fx) do
    smaller =
      Enum.find_value(Enum.with_index(trace), fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failure, ^tag, _, _}, trial(candidate, fx)), do: candidate
      end)

    if smaller, do: shrink(smaller, tag, fx), else: trace
  end

  defp expect(_, same, same), do: :ok
  defp expect(tag, wanted, actual), do: throw({:failure, tag, wanted, actual})

  defp trial(trace, fx) do
    tenant = "hist-" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)

    ctx =
      Map.merge(fx, %{
        caller: H.caller(tenant),
        id: "content",
        prefix: "artifacts/#{tenant}/content/",
        stream: "artifact/#{tenant}/content"
      })

    TestClock.set(ctx.clock, H.epoch())
    model = %{versions: %{}, journal: [], selected: :latest, now: H.epoch()}

    try do
      observe(ctx, model)

      Enum.reduce(trace, {ctx, model}, fn command, {ctx, model} ->
        {ctx, next} = step(command, ctx, model)
        observe(ctx, next)
        {ctx, next}
      end)

      :ok
    rescue
      e ->
        [{mod, fun, _, _} | _] = __STACKTRACE__
        {:failure, {:exception, mod, fun, e.__struct__}, :returned, :raised}
    catch
      {:failure, _, _, _} = failure -> failure
    after
      for key <- keys(ctx), do: ObjectStore.delete(ctx.object_store, key)
    end
  end

  defp keys(ctx) do
    %{status: :listed, keys: keys} = ObjectStore.list(ctx.object_store, ctx.prefix, page_size: 1000)
    Enum.sort(keys)
  end

  defp rows(ctx), do: H.stream_rows(ctx.store, ctx.stream) |> elem(0)
  defp hash(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  defp selected(%{selected: :first}), do: 1
  defp selected(m), do: max(map_size(m.versions), 1)

  defp record(m, v, data) do
    kind =
      %{staging: "artifact_staged", committed: "artifact_committed", deleted: "artifact_deleted"}[
        data.state
      ]

    entry = {kind, v, data.state, data.key, data.at}
    %{m | versions: Map.put(m.versions, v, data), journal: m.journal ++ [entry]}
  end

  defp add_stage(ctx, m, bytes, key, mode, actual) do
    v = map_size(m.versions) + 1
    digest = hash(<<1, bytes::binary>>)
    dir = ctx.prefix <> "v#{v}/"
    tail = String.replace_prefix(key, dir, "")

    valid =
      case mode do
        :legacy ->
          tail == digest

        _ ->
          case String.split(tail, "/") do
            [segment, ^digest] -> segment =~ ~r/\A[0-9a-f]{32}\z/
            _ -> false
          end
      end

    expect(:stage_key, true, String.starts_with?(key, dir) and valid)

    record(m, v, %{
      state: :staging,
      bytes: bytes,
      actual: actual,
      key: key,
      at: m.now,
      created: m.now,
      upload: if(mode == :legacy, do: :committed, else: :uncertain)
    })
  end

  defp step(command, ctx, m)
       when command in [
              :stage_a,
              :stage_b,
              :uncertain_upload,
              :uncertain_record,
              :boundary,
              :legacy
            ] do
    bytes = if command == :stage_b, do: "BBB", else: "AAA"

    next =
      case command do
        :legacy ->
          key =
            RecordFirstScenarios.legacy_stage!(
              ctx,
              ctx.caller,
              ctx.id,
              map_size(m.versions) + 1,
              bytes
            )

          %{status: :committed} = ObjectStore.put(ctx.object_store, key, bytes)
          add_stage(ctx, m, bytes, key, :legacy, bytes)

        :uncertain_upload ->
          {cfg, pid} = H.fake_s3()

          try do
            H.fake_fail(pid, :put, 503)
            next = stage(ctx, m, %{ctx.art | object_store: cfg}, bytes, nil)
            key = next.versions[map_size(next.versions)].key
            expect(:uncertain_put_requested, true, {"put", key} in H.fake_requests(pid))
            expect(:uncertain_put_unacknowledged, %{}, H.fake_objects(pid))
            next
          after
            GenServer.stop(pid)
          end

        mode when mode in [:boundary, :uncertain_record] ->
          {module, _} = ctx.store
          ref = make_ref()
          owner = self()

          wrap =
            TestStore.wrap(ctx.store, fn stream, rev, entries ->
              if stream == ctx.stream and hd(entries).kind == "artifact_staged" do
                # Observe both sides of the real metadata append, before stage can issue its PUT.
                before = {keys(ctx), length(rows(ctx))}
                reply = module.append(ctx.store, stream, rev, entries, [])
                after_write = {keys(ctx), List.last(rows(ctx)).payload |> Jason.decode!()}
                send(owner, {ref, before, after_write})

                if mode == :boundary,
                  do: {:reply, reply},
                  else: {:reply, {:indeterminate, %{cause: :timeout}}}
              else
                :pass
              end
            end)

          result = Artifact.stage(%{ctx.art | store: wrap}, ctx.caller, ctx.id, H.input(bytes))

          receive do
            {^ref, {keys_before, count}, {keys_after, payload}} ->
              old_keys = expected_keys(m)
              expect(:record_before_upload, old_keys, keys_before)
              expect(:append_before_upload, old_keys, keys_after)
              expect(:prior_records, length(m.journal), count)
              key = payload["object_key"]

              next =
                add_stage(ctx, m, bytes, key, mode, if(mode == :boundary, do: bytes, else: nil))

              if mode == :boundary do
                expect(
                  :stage_boundary_reply,
                  {:ok, map_size(next.versions), :staging},
                  reply(result)
                )
              else
                expect(:unknown_record_reply, {:error, {:commit_failed, :indeterminate}}, result)
              end

              next
          after
            1000 -> expect(:stage_barrier, :entered, :missing)
          end

        _ ->
          stage(ctx, m, ctx.art, bytes, bytes)
      end

    {ctx, next}
  end

  defp step(:crash_stage, ctx, model) do
    owner = self()
    ref = make_ref()
    {module, _} = ctx.store

    store =
      TestStore.wrap(ctx.store, fn stream, revision, entries ->
        if stream == ctx.stream and hd(entries).kind == "artifact_staged" do
          {:committed, _} = module.append(ctx.store, stream, revision, entries, [])
          send(owner, {ref, :appended})

          receive do
            {^ref, :release} -> raise "staged caller unexpectedly released"
          end
        else
          :pass
        end
      end)

    {pid, monitor} =
      spawn_monitor(fn ->
        Artifact.stage(%{ctx.art | store: store}, ctx.caller, ctx.id, H.input("AAA"))
      end)

    try do
      receive do
        {^ref, :appended} -> :ok
      after
        5_000 -> expect(:crash_barrier, :entered, :missing)
      end

      expect(:crash_before_upload, expected_keys(model), keys(ctx))
      payload = List.last(rows(ctx)).payload |> Jason.decode!()
      {ctx, add_stage(ctx, model, "AAA", payload["object_key"], :current, nil)}
    after
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^pid, reason} -> expect(:stage_caller_crash, :killed, reason)
      after
        5_000 -> expect(:stage_caller_crash, :killed, :still_running)
      end
    end
  end

  defp step(sel, ctx, m) when sel in [:first, :latest], do: {ctx, %{m | selected: sel}}
  defp step(:read, ctx, m), do: {ctx, m}

  defp step(:reopen, ctx, m) do
    {:ok, art} =
      Artifact.new(
        store: ctx.store,
        object_store: ctx.object_store,
        clock: {:manual, ctx.clock},
        staging_ttl_ms: ctx.art.staging_ttl_ms
      )

    {%{ctx | art: art}, m}
  end

  defp step(command, ctx, m) when command in [:tick_exact, :tick_before] do
    now = H.epoch() + ctx.art.staging_ttl_ms - if(command == :tick_before, do: 1, else: 0)
    TestClock.set(ctx.clock, now)
    {ctx, %{m | now: now}}
  end

  defp step(command, ctx, m) when command in [:remove, :corrupt, :late_upload] do
    v = selected(m)

    if d = m.versions[v] do
      actual =
        case command do
          :remove ->
            %{status: :committed} = ObjectStore.delete(ctx.object_store, d.key)
            nil

          :late_upload ->
            %{status: :committed} = ObjectStore.put(ctx.object_store, d.key, d.bytes)
            d.bytes

          :corrupt ->
            %{status: :committed} = ObjectStore.put(ctx.object_store, d.key, "XXX")
            "XXX"
        end

      {ctx, put_in(m, [:versions, v, :actual], actual)}
    else
      {ctx, m}
    end
  end

  defp step(order, ctx, m) when order in [:race_first, :race_last] do
    if match?(%{1 => %{state: :staging}, 2 => %{state: :staging}}, m.versions) do
      {ctx, race(ctx, m, order)}
    else
      {ctx, m}
    end
  end

  defp step(command, ctx, m) do
    v = selected(m)
    d = m.versions[v]
    {wanted, next} = change(command, m, v, d, ctx.art.staging_ttl_ms)

    actual =
      case command do
        :commit -> Artifact.commit(ctx.art, ctx.caller, ctx.id, v)
        :delete -> Artifact.delete(ctx.art, ctx.caller, ctx.id, v)
        :abort -> Artifact.abort(ctx.art, ctx.caller, %{artifact_id: ctx.id, version: v})
      end

    expect({:operation, command}, wanted, reply(actual))
    {ctx, next}
  end

  defp stage(ctx, m, art, bytes, actual) do
    result = Artifact.stage(art, ctx.caller, ctx.id, H.input(bytes))
    expect(:stage_reply, {:ok, map_size(m.versions) + 1, :staging}, reply(result))
    {:ok, rec} = result
    add_stage(ctx, m, bytes, rec.object_key, :current, actual)
  end

  defp change(_, m, _, nil, _), do: {{:error, :not_found}, m}
  defp change(_, m, _, %{state: :deleted}, _), do: {{:error, :deleted}, m}
  defp change(:commit, m, v, %{state: :committed}, _), do: {{:ok, v, :committed}, m}

  defp change(:commit, m, _, d, ttl) when m.now >= d.created + ttl,
    do: {{:error, :staging_expired}, m}

  defp change(:commit, m, _, %{actual: nil}, _),
    do: {{:error, {:commit_failed, %{evidence: :absent}}}, m}

  defp change(:commit, m, _, d, _) when d.actual != d.bytes,
    do: {{:error, {:commit_failed, %{evidence: :object_mismatch}}}, m}

  defp change(:commit, m, v, d, _),
    do: {{:ok, v, :committed}, record(m, v, %{d | state: :committed, at: m.now})}

  defp change(op, m, v, d, ttl) when {op, d.state} in [{:abort, :staging}, {:delete, :committed}] do
    next = record(m, v, %{d | state: :deleted, at: m.now, actual: nil})

    journal =
      if m.now >= d.created + ttl do
        next.journal ++ [{"artifact_absent", v, :absent, d.key, m.now}]
      else
        next.journal
      end

    {{:ok, v, :deleted, :deleted}, %{next | journal: journal}}
  end

  defp change(_, m, _, _, _), do: {{:error, {:invalid, :state}}, m}

  defp reply({:ok, %{record: rec, object: outcome}}), do: {:ok, rec.version, rec.state, outcome}
  defp reply({:ok, %{version: v, state: state}}), do: {:ok, v, state}
  defp reply(error), do: error

  defp race(ctx, m, order) do
    owner = self()
    ref = make_ref()

    tasks =
      for v <- [1, 2], into: %{} do
        store =
          TestStore.wrap(ctx.store, fn stream, rev, entries ->
            if stream == ctx.stream and hd(entries).kind == "artifact_committed" and
                 !Process.get(ref) do
              Process.put(ref, :entered)
              send(owner, {ref, v, rev})

              receive do
                {^ref, :go} -> :ok
              after
                5000 -> raise "commit barrier expired"
              end
            end

            :pass
          end)

        {v, Task.async(fn -> Artifact.commit(%{ctx.art | store: store}, ctx.caller, ctx.id, v) end)}
      end

    try do
      rev = length(m.journal)

      for v <- [1, 2] do
        receive do
          {^ref, ^v, seen} -> expect(:race_revision, rev, seen)
        after
          4000 -> expect(:race_barrier, :entered, :missing)
        end
      end

      observe(ctx, m)
      winner = if order == :race_first, do: 1, else: 2
      loser = 3 - winner
      send(tasks[winner].pid, {ref, :go})
      expect(:winner, {:ok, winner, :committed}, reply(Task.await(tasks[winner])))
      {_, next} = change(:commit, m, winner, m.versions[winner], ctx.art.staging_ttl_ms)
      observe(ctx, next)
      send(tasks[loser].pid, {ref, :go})

      expect(
        :loser,
        {:error, {:commit_failed, %{expected: rev, observed: rev + 1}}},
        reply(Task.await(tasks[loser]))
      )

      next
    after
      Enum.each(tasks, fn {_, task} -> Task.shutdown(task, :brutal_kill) end)
    end
  end

  defp expected_keys(m), do: for({_, d} <- m.versions, d.actual != nil, do: d.key) |> Enum.sort()

  defp observe(ctx, m) do
    {stored, head} = H.stream_rows(ctx.store, ctx.stream)
    expect(:revision, length(m.journal), head.revision)

    actual =
      for {row, i} <- Enum.with_index(stored, 1) do
        p = Jason.decode!(row.payload)

        expect(
          :row_identity,
          {ctx.stream, i, ctx.caller.tenant, ctx.id},
          {row.stream, row.sequence, p["tenant"], p["artifact_id"]}
        )

        state =
          case p["state"] do
            nil -> :absent
            s -> String.to_existing_atom(s)
          end

        if state == :absent do
          expect(:absence_evidence, "deleted", p["observed"])
        else
          data = Map.fetch!(m.versions, p["version"])

          expect(
            :stored_content,
            {1, hash(<<1, data.bytes::binary>>), hash(data.bytes), byte_size(data.bytes),
             data.created, Atom.to_string(data.upload)},
            {p["hash_format"], p["sha256"], p["object_sha256"], p["size_bytes"],
             p["created_at_unix_ms"], p["upload"]}
          )
        end

        {row.kind, p["version"], state, p["object_key"], p["state_at"] || p["at"]}
      end

    expect(:metadata_journal, m.journal, actual)
    expect(:physical_keys, expected_keys(m), keys(ctx))
    live = for {v, %{state: :committed}} <- m.versions, do: v

    wanted_head =
      case live do
        [] -> {:error, :not_found}
        _ -> {:ok, Enum.max(live), :committed}
      end

    expect(:visible_head, wanted_head, reply(Artifact.head(ctx.art, ctx.caller, ctx.id)))

    for {v, d} <- m.versions do
      %{state: state, key: key, bytes: bytes, actual: physical} = d
      observed = Artifact.status(ctx.art, ctx.caller, %{artifact_id: ctx.id, version: v})

      evidence =
        cond do
          is_nil(physical) -> :absent
          physical == bytes -> :verified
          true -> :mismatch
        end

      expect(:status, {:ok, v, state, evidence}, reply(observed))
      {:ok, %{record: rec}} = observed

      expect(
        :identity,
        {ctx.caller.tenant, ctx.id, key, d.created, d.at, d.upload},
        {rec.tenant, rec.artifact_id, rec.object_key, rec.created_at_unix_ms, rec.state_at,
         rec.upload}
      )

      expect(
        :content_evidence,
        {1, hash(<<1, bytes::binary>>), hash(bytes), byte_size(bytes)},
        {rec.hash_format, rec.sha256, rec.object_sha256, rec.size_bytes}
      )

      got =
        case ObjectStore.get(ctx.object_store, key) do
          %{status: :found, body: body} -> body
          %{status: :absent} -> nil
        end

      expect(:physical_bytes, physical, got)
    end

    for v <- Enum.uniq([selected(m), map_size(m.versions) + 1 | Map.keys(m.versions)]) do
      expected =
        case m.versions[v] do
          nil -> {:error, :not_found}
          %{state: :staging} -> {:error, {:invalid, :state}}
          %{state: :deleted} -> {:error, :deleted}
          %{actual: nil} -> {:error, :object_store_absent}
          %{actual: actual, bytes: bytes} when actual != bytes -> {:error, :integrity_mismatch}
          d -> {:ok, v, d.bytes}
        end

      got =
        case Artifact.get(ctx.art, ctx.caller, ctx.id, v) do
          {:ok, %{record: rec, bytes: bytes}} -> {:ok, rec.version, bytes}
          {:error, {:integrity_mismatch, _}} -> {:error, :integrity_mismatch}
          other -> other
        end

      expect(:historical_read, expected, got)
    end
  end
end
