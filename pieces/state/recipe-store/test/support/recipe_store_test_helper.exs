# SPDX-License-Identifier: Apache-2.0
# The ready integration/sql harness (hooks for the Store conformance checks K1–K11),
# located in the repository layout or in the copied consumer layout.
[
  Path.expand(
    "../../../../integration/sql/test/support/durable_log_postgres_test_helper.exs",
    __DIR__
  ),
  Path.expand("durable_log_postgres_test_helper.exs", __DIR__)
]
|> Enum.find(&File.exists?/1)
|> case do
  nil ->
    raise "integration/sql test support not found: state/recipe-store depends on integration/sql"

  path ->
    Code.require_file(path)
end

Postgrex.Types.define(Elzoo.RecipeStore.QuoteOnTypes, [], [])

defmodule Elzoo.RecipeStore.QuoteOnRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RecipeStore.TestRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RecipeStore.TestMigration do
  use Ecto.Migration
  def up, do: Elzoo.DurableLog.Postgres.Migration.up()
  def down, do: Elzoo.DurableLog.Postgres.Migration.down()
end

# A Store of the test that wraps a ready Store and lets a hook of the test see
# each append first. The hook gives `:pass` or `{:reply, reply}`; the reply is
# the raw Store reply (a refusal, a conflict) and nothing is written then. An
# optional `:head_hook` sees the stream of each head read first, and
# `:read_hook` sees each range read.
defmodule Elzoo.RecipeStore.TestStore do
  def wrap({_, inner_opts} = inner, hook),
    do: {__MODULE__, inner_opts |> Map.new() |> Map.merge(%{inner: inner, hook: hook})}

  def capabilities({_, %{inner: {m, _} = i}}), do: m.capabilities(i)

  def head({_, %{inner: {m, _} = i} = opts}, stream) do
    if hook = Map.get(opts, :head_hook), do: hook.(stream)
    m.head(i, stream)
  end

  def read({_, %{inner: {m, _} = i} = opts}, stream, from, limit) do
    if hook = Map.get(opts, :read_hook), do: hook.(stream, from, limit)
    m.read(i, stream, from, limit)
  end

  def read_at({_, %{inner: {m, _} = i}}, stream, seq), do: m.read_at(i, stream, seq)

  def latest_checkpoint({_, %{inner: {m, _} = i}}, stream, version),
    do: m.latest_checkpoint(i, stream, version)

  def read_checkpoint({_, %{inner: {m, _} = i}}, stream, sequence, version),
    do: m.read_checkpoint(i, stream, sequence, version)

  def put_checkpoint({_, %{inner: {m, _} = i}}, checkpoint),
    do: m.put_checkpoint(i, checkpoint)

  def append({_, %{inner: {m, _} = i, hook: hook}}, stream, expected, records, items) do
    case hook.(stream, expected, records) do
      :pass -> m.append(i, stream, expected, records, items)
      {:reply, reply} -> reply
    end
  end
end

defmodule Elzoo.RecipeStore.DualCase do
  @moduledoc "One scenario on the Memory Store and on the ready PostgreSQL Store."
  defmacro dual(name, ctx, do: block) do
    quote do
      for backend <- [:memory, :postgres] do
        @tag backend: backend
        test "#{unquote(name)} [#{backend}]", unquote(ctx) do
          unquote(block)
        end
      end
    end
  end
end

defmodule Elzoo.RecipeStore.TestHelper do
  @moduledoc """
  Fixtures of the `state/recipe-store` tests: the consumer fold with the
  Artifact and RecipeStore kinds, the Memory Store double, a PostgreSQL schema
  per test with the fail-closed database guard, the object-store binding of the
  disposable test server (fail closed), package and facts builders, and hooks.
  """
  alias Ecto.Adapters.SQL
  alias Elzoo.DurableLog.{Codec, Memory, Postgres, PostgresHarness}
  alias Elzoo.RecipeStore.{TestStore, TestRepo}
  alias Elzoo.{Artifact, RecipeStore}

  def fold,
    do: %{
      initial: 0,
      kinds: Map.merge(Artifact.kinds(), RecipeStore.kinds()),
      versions: [1],
      destinations: [],
      reduce: fn n, _, _, _ -> n + 1 end
    }

  def limits, do: %{max_record_bytes: 8_192, max_batch_size: 500, max_checkpoint_bytes: 10_000}

  # ── object store: the disposable test server, fail closed ────────────

  @s3_vars ~w(ELZOO_TEST_S3_URL ELZOO_TEST_S3_BUCKET ELZOO_TEST_S3_ACCESS_KEY_ID ELZOO_TEST_S3_SECRET_ACCESS_KEY ELZOO_TEST_S3_REGION)

  def object_store! do
    for var <- @s3_vars,
        System.get_env(var) in [nil, ""],
        do: raise("#{var} is required: the object-store tests fail closed (never skipped)")

    e = Map.new(@s3_vars, &{&1, System.get_env(&1)})

    {:ok, config} =
      Elzoo.ObjectStore.new(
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
      )

    config
  end

  # ── Stores ───────────────────────────────────────────────────────────

  def memory_store do
    {:ok, pid} = Memory.start_link(fold: fold(), limits: limits(), append_visibility: :atomic)
    Memory.store(pid)
  end

  def database_guard!(repo) do
    url =
      System.get_env("ELZOO_TEST_DATABASE_URL") ||
        raise "ELZOO_TEST_DATABASE_URL is required: PostgreSQL tests fail closed (never skipped)"

    parsed = url |> String.split("/") |> List.last() |> String.split("?") |> hd()
    expect = System.get_env("ELZOO_TEST_DATABASE_EXPECT")

    if expect && expect != parsed,
      do: raise("ELZOO_TEST_DATABASE_EXPECT does not match the configured database: fail closed")

    actual =
      case current_database(repo) do
        {:ok, %{rows: [[name]]}} ->
          name

        error ->
          raise PostgresHarness.failure_message(error)
      end

    if actual != parsed,
      do: raise("effective database differs from the configured one: fail closed")

    :ok
  end

  defp current_database(repo) do
    case GenServer.whereis(repo.get_dynamic_repo()) do
      nil -> {:error, %DBConnection.ConnectionError{message: "Repo is stopped"}}
      pid -> SQL.query(pid, "SELECT current_database()", [], timeout: 2_000, log: false)
    end
  rescue
    exception -> {:error, exception}
  end

  def url!,
    do: System.get_env("ELZOO_TEST_DATABASE_URL") || raise("ELZOO_TEST_DATABASE_URL is required")

  def schema!(repo) do
    prefix = "elzoo_rs_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    SQL.query!(repo, "CREATE SCHEMA #{Postgres.identifier(prefix)}", [], log: false)
    :ok = Ecto.Migrator.up(repo, 1, Elzoo.RecipeStore.TestMigration, prefix: prefix, log: false)
    prefix
  end

  def drop!(repo, prefix),
    do:
      SQL.query!(repo, "DROP SCHEMA IF EXISTS #{Postgres.identifier(prefix)} CASCADE", [],
        log: false
      )

  def pg_store(prefix), do: Postgres.store(TestRepo, prefix: prefix, fold: fold(), limits: limits())

  # ── the unit under test ──────────────────────────────────────────────

  @doc """
  A RecipeStore over `store`. `:artifact_hook` and `:log_hook` wrap the Store
  of the artifact handle and the `log` of the Piece; `:max_bytes` bounds an
  artifact. `:head_hook` and `:read_hook` see head and range reads of the
  `log`, respectively, and `:log_limits`
  replaces the limits that the Piece reads from its `log`. `:clock` and
  `:staging_ttl_ms` go to the artifact handle.
  """
  def build(store, opts \\ []) do
    wrap = fn store, hook -> if hook, do: TestStore.wrap(store, hook), else: store end

    {:ok, art} =
      Artifact.new(
        store: wrap.(store, opts[:artifact_hook]),
        object_store: Keyword.get_lazy(opts, :object_store, &object_store!/0),
        max_bytes: Keyword.get(opts, :max_bytes, 65_536),
        staging_ttl_ms: Keyword.get(opts, :staging_ttl_ms, 3_600_000),
        clock: Keyword.get(opts, :clock, &default_clock/0)
      )

    log =
      if opts[:head_hook] || opts[:read_hook] || opts[:log_limits] do
        {m, o} = TestStore.wrap(store, opts[:log_hook] || fn _, _, _ -> :pass end)

        {m,
         o
         |> Map.put(:head_hook, opts[:head_hook])
         |> Map.put(:read_hook, opts[:read_hook])
         |> Map.update!(:limits, &(opts[:log_limits] || &1))}
      else
        wrap.(store, opts[:log_hook])
      end

    {:ok, rs} = RecipeStore.new(artifact: art, log: log)
    %{rs: rs, art: art}
  end

  defp default_clock, do: System.os_time(:millisecond)

  @doc """
  The object-store binding of the test server, with its endpoint replaced by a loopback
  server that reads each request and answers HTTP 500: a PUT through it has an unknown
  outcome.
  """
  def put_500_object_store! do
    object_store_reply!(fn _head ->
      "HTTP/1.1 500 Internal Server Error\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    end)
  end

  # An isolated HTTP peer for object-store result rows that MinIO cannot produce
  # selectively. The caller supplies a response for the received request head.
  def object_store_reply!(reply) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)

    spawn(fn -> answer_requests(listen, reply) end)
    |> then(&:gen_tcp.controlling_process(listen, &1))

    Map.put(object_store!(), :endpoint, "http://127.0.0.1:#{port}")
  end

  defp answer_requests(listen, reply) do
    case :gen_tcp.accept(listen, 30_000) do
      {:ok, socket} ->
        case read_request(socket, "") do
          {:ok, head} -> :gen_tcp.send(socket, reply.(head))
          _ -> :ok
        end

        :gen_tcp.close(socket)
        answer_requests(listen, reply)

      _ ->
        :gen_tcp.close(listen)
    end
  end

  # Reads the request head and its declared body.
  defp read_request(socket, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, body] ->
        length =
          case Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head) do
            [_, n] -> String.to_integer(n)
            _ -> 0
          end

        if byte_size(body) < length do
          with {:ok, _} <- :gen_tcp.recv(socket, length - byte_size(body), 10_000),
               do: {:ok, head}
        else
          {:ok, head}
        end

      [_] ->
        with {:ok, data} <- :gen_tcp.recv(socket, 0, 10_000), do: read_request(socket, acc <> data)
    end
  end

  @doc "The object-store binding of the test server with a bucket that it does not have: every write is refused."
  def absent_bucket_object_store! do
    object_store!()
    |> Map.put(
      :bucket,
      "elzoo-absent-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    )
  end

  @doc "The compact JSON bytes of a package map, keys in byte order (the bytes `put/3` writes)."
  def canonical_bytes(map), do: IO.iodata_to_binary(canonical(map))

  def tenant, do: "t-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  def caller(tenant, opts \\ []),
    do: %{
      tenant: tenant,
      principal: Keyword.get(opts, :principal, "worker-1"),
      scopes: Keyword.get(opts, :scopes, [])
    }

  def artifact_id("recipe-package-v1:sha256:" <> hex), do: hex

  def stream(tenant), do: "recipe-store/" <> tenant

  @doc "Generation `n` of the tenant stream (generation 1 is `stream/1`)."
  def stream(tenant, 1), do: stream(tenant)
  def stream(tenant, n), do: stream(tenant) <> "/" <> Integer.to_string(n)

  @doc "The visible rows of a stream (kind and decoded payload) in order."
  def rows(store, stream) do
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [stream])

    if head.revision == 0 do
      []
    else
      {:ok, rows, _} = Elzoo.DurableLog.read(store, stream, 1, head.revision)
      Enum.map(rows, &{&1.kind, Jason.decode!(&1.payload)})
    end
  end

  def kinds(store, stream, kind), do: for({^kind, p} <- rows(store, stream), do: p)

  @doc "Append valid rows of `kind` with the given payloads in one batch (test filler)."
  def append!(store, stream, kind, payloads) do
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [stream])
    nonce = :crypto.strong_rand_bytes(16)

    rows =
      payloads
      |> Enum.with_index(head.revision + 1)
      |> Enum.map(fn {payload, sequence} ->
        row = %Elzoo.DurableLog.Record{
          stream: stream,
          sequence: sequence,
          kind: kind,
          schema_version: 1,
          payload: payload,
          nonce: nonce
        }

        %{row | digest: Elzoo.DurableLog.digest(row)}
      end)

    request = %{
      operation: :append,
      stream: stream,
      expected: head.revision,
      target: head.revision + length(rows),
      nonce: nonce,
      digest: Codec.hash(Enum.map(rows, &Elzoo.DurableLog.canonical_bytes/1)),
      records: rows
    }

    {:committed, _} =
      Elzoo.DurableLog.Store.write(store, :append, [stream, head.revision, rows, []], request)

    :ok
  end

  # ── hooks ────────────────────────────────────────────────────────────

  @doc """
  A hook for the append of the first record that `match` accepts: it tells the
  test (`{:paused, pid}`), waits for `:go`, then lets the append through. Later
  appends pass.
  """
  def pause_once(test_pid, match) do
    {:ok, agent} = Agent.start_link(fn -> false end)

    fn stream, expected, records ->
      if match.(stream, expected, records) and
           Agent.get_and_update(agent, fn done -> {not done, true} end) do
        send(test_pid, {:paused, self()})

        receive do
          :go -> :pass
        end
      else
        :pass
      end
    end
  end

  @doc "A hook that refuses (once) the first append that `match` accepts, as a Store rejection."
  def refuse_once(match, reason \\ :invalid_revision) do
    {:ok, agent} = Agent.start_link(fn -> false end)

    fn stream, expected, records ->
      if match.(stream, expected, records) and
           Agent.get_and_update(agent, fn done -> {not done, true} end),
         do: {:reply, {:rejected, reason}},
         else: :pass
    end
  end

  def tenant_stream?(stream), do: String.starts_with?(stream, "recipe-store/")
  def artifact_stream?(stream), do: String.starts_with?(stream, "artifact/")

  # ── packages and facts ───────────────────────────────────────────────

  defp typed(direction) do
    %{
      "port" => %{
        "id" => direction,
        "direction" => direction,
        "schema_id" => "value",
        "schema_version" => 1
      },
      "schema" => %{"type" => "object"}
    }
  end

  defp canonical(value) when is_map(value) do
    members =
      value
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, child} -> [Jason.encode!(key), ":", canonical(child)] end)

    ["{", Enum.intersperse(members, ","), "}"]
  end

  defp canonical(value) when is_list(value),
    do: ["[", Enum.intersperse(Enum.map(value, &canonical/1), ","), "]"]

  defp canonical(value), do: Jason.encode!(value)

  @doc "A valid neutral package; the options change the name, the version and the skills."
  def package(opts \\ []) do
    %{
      "format_version" => 1,
      "name" => Keyword.get(opts, :name, "weekly-report"),
      "version" => Keyword.get(opts, :version, "1"),
      "needs" => ["search-index"],
      "permissions" => ["read-docs"],
      "skills" => Keyword.get(opts, :skills, []),
      "graph" => %{
        "version" => 1,
        "id" => "graph",
        "revision" => 1,
        "root" => "main",
        "callables" => [
          %{
            "name" => "main",
            "kind" => "graph",
            "input" => typed("input"),
            "output" => typed("output"),
            "input_slots" => [],
            "nodes" => [
              %{
                "id" => "fetch",
                "kind" => "tool",
                "tool" => "listing_search",
                "needs" => [],
                "gives" => []
              },
              %{"id" => "review", "kind" => "ask", "needs" => [], "gives" => []}
            ],
            "links" => []
          }
        ],
        "bindings" => [],
        "rules" => []
      },
      "settings" => %{
        "version" => 1,
        "id" => "independent-settings",
        "revision" => 1,
        "port" => typed("input")["port"],
        "secrets" => [],
        "schema" => %{"type" => "object", "properties" => %{}, "additionalProperties" => false}
      }
    }
    |> then(fn map ->
      digest = :crypto.hash(:sha256, IO.iodata_to_binary(canonical(map)))
      Map.put(map, "identity", "recipe-package-v1:sha256:" <> Base.encode16(digest, case: :lower))
    end)
  end

  def skill(sentinel),
    do: %{
      "name" => "notes",
      "version" => "1",
      "tools" => [],
      "frontmatter" => %{"name" => "notes", "description" => "Notes"},
      "body" => sentinel
    }

  @doc "Facts under which `package/1` passes; `overrides` change single members."
  def facts(overrides \\ %{}) do
    tool = %{
      "trust" => "untrusted",
      "name" => "search",
      "description" => "Search documents",
      "input_schema" => %{"type" => "object"},
      "annotations" => nil
    }

    {:ok, tools} =
      Elzoo.ToolRegistry.snapshot([
        %{"id" => "listing", "kind" => "host_listing", "callable" => "adapter", "tools" => [tool]}
      ])

    Map.merge(
      %{
        "tools" => tools,
        "provided_needs" => ["search-index"],
        "granted_permissions" => ["read-docs"],
        "tool_requirements" => %{
          "listing_search" => %{"needs" => ["search-index"], "permissions" => ["read-docs"]}
        },
        "unit" => "token",
        "costs" => [
          %{"callable" => "main", "node" => "fetch", "estimate" => 40},
          %{"callable" => "main", "node" => "review", "estimate" => 2}
        ],
        "cap" => 100
      },
      overrides
    )
  end

  def refusing_facts, do: facts(%{"granted_permissions" => []})
end
