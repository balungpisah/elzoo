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
  nil -> raise "integration/sql test support not found: state/lease depends on integration/sql"
  path -> Code.require_file(path)
end

defmodule Elzoo.Lease.TestRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.Lease.TestMigration do
  use Ecto.Migration
  def up, do: Elzoo.DurableLog.Postgres.Migration.up()
  def down, do: Elzoo.DurableLog.Postgres.Migration.down()
end

# integration/sql's optional lookup migration (ELZ-454), run after TestMigration.
defmodule Elzoo.Lease.TestLookupMigration do
  use Ecto.Migration
  def up, do: Elzoo.DurableLog.Postgres.LookupMigration.up()
end

defmodule Elzoo.Lease.TestHelper do
  @moduledoc """
  Shared fixtures for the `state/lease` tests: the consumer fold with the lease
  kinds merged, the Memory double with its owner and manual clock, the
  PostgreSQL schema per test, forged records through the ready Store, and the
  fail-closed database guard (R6).
  """
  alias Ecto.Adapters.SQL
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Codec, Memory, Postgres, PostgresHarness}
  alias Elzoo.Lease
  alias Elzoo.Lease.{Clock, Record}

  @epoch 1_700_000_000_000_000

  def epoch, do: @epoch

  def fold,
    do: %{
      initial: 0,
      kinds: Map.merge(%{"added" => :state_bearing, "done" => :state_bearing}, Lease.kinds()),
      versions: [1],
      destinations: ["sink"],
      reduce: fn n, _, _, _ -> n + 1 end
    }

  def limits, do: %{max_record_bytes: 1_024, max_batch_size: 4, max_checkpoint_bytes: 10_000}

  # ── Memory double ───────────────────────────────────────────────────

  def memory(opts \\ []) do
    {:ok, pid} = Memory.start_link(fold: fold(), limits: limits(), append_visibility: :atomic)
    store = Memory.store(pid)
    {:ok, clock} = Clock.manual(Keyword.get(opts, :now, @epoch))

    {:ok, lease} =
      Lease.new(
        store: store,
        fold: fold(),
        limits: limits(),
        clock: {:manual, clock},
        test_hook: Keyword.get(opts, :hook),
        timeout_ms: Keyword.get(opts, :timeout_ms, 5_000)
      )

    %{store: store, memory: pid, clock: clock, lease: lease}
  end

  # ── PostgreSQL ──────────────────────────────────────────────────────

  @doc "R6 helper guard: URL present, parsed name == current_database() == expectation (when set)."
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
        {:ok, %{rows: [[name]]}} -> name
        error -> raise PostgresHarness.failure_message(error)
      end

    if actual != parsed,
      do: raise("effective database differs from the configured one: fail closed")

    if expect && expect != actual,
      do: raise("effective database differs from the expectation: fail closed")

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

  @doc "Create a fresh schema with migration v1; returns the unquoted prefix."
  def schema!(repo) do
    prefix = "elzoo_lease_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    SQL.query!(repo, "CREATE SCHEMA #{Postgres.identifier(prefix)}", [], log: false)
    :ok = Ecto.Migrator.up(repo, 1, Elzoo.Lease.TestMigration, prefix: prefix, log: false)
    prefix
  end

  @doc "A fresh schema with migration v1 and then the lookup migration; returns the unquoted prefix."
  def lookup_schema!(repo) do
    prefix = schema!(repo)
    :ok = Ecto.Migrator.up(repo, 2, Elzoo.Lease.TestLookupMigration, prefix: prefix, log: false)
    prefix
  end

  def drop!(repo, prefix),
    do:
      SQL.query!(repo, "DROP SCHEMA IF EXISTS #{Postgres.identifier(prefix)} CASCADE", [],
        log: false
      )

  def pg_store(repo, prefix, extra \\ []),
    do: Postgres.store(repo, Keyword.merge([prefix: prefix, fold: fold(), limits: limits()], extra))

  def pg_lease(store, opts \\ []) do
    Lease.new(
      store: store,
      fold: fold(),
      limits: limits(),
      clock: :store,
      test_hook: Keyword.get(opts, :hook),
      timeout_ms: Keyword.get(opts, :timeout_ms, 15_000)
    )
  end

  def pg_now(repo) do
    [[now]] = SQL.query!(repo, Clock.postgres_sql(), [], log: false).rows
    now
  end

  # ── forged records through the ready Store (test only) ──────────────

  @doc "Append `{kind, payload}` specs at `expected` through the ready Store; returns the target revision."
  def forge!(store, key, expected, specs) do
    {:ok, rows, request} =
      Record.records(key, expected, Enum.map(specs, fn {k, p} -> {k, 1, p} end), fold(), limits())

    {module, _} = store
    {:committed, target} = module.append(store, key, expected, rows, [])
    {target, request}
  end

  def holder_payload(owner, at, ttl_ms), do: Record.holder_payload(owner, at, ttl_ms)
  def release_payload(prior, by, at, reason), do: Record.release_payload(prior, by, at, reason)

  @doc "Read the visible rows of a stream (above `low_water`) through the ready Store."
  def rows(store, key) do
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [key])
    {:ok, rows, _} = Log.read(store, key, head.low_water + 1, 1_000)
    rows
  end

  @doc """
  A valid checkpoint at the stream's head (needed by `retain/5`); `resume` is
  the replay state of a previous checkpoint when the prefix is already pruned.
  Returns `{checkpoint, replay}`.
  """
  def checkpoint(store, key, resume \\ nil) do
    rows = rows(store, key)
    fold = if resume, do: Map.put(fold(), :resume, resume), else: fold()
    replay = Log.replay(rows, List.last(rows).sequence, fold)

    c = %{
      stream: key,
      sequence: elem(replay.cursor, 0),
      fold_version: 1,
      model: Integer.to_string(replay.model),
      cursor: replay.cursor,
      seen: replay.seen,
      nonce: :crypto.strong_rand_bytes(16)
    }

    c = Map.put(c, :digest, Codec.hash(Codec.checkpoint_bytes(c)))
    {module, _} = store
    {:committed, _} = module.put_checkpoint(store, c)
    {c, replay}
  end

  def retain!(store, key, through) do
    {module, _} = store
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [key])

    {:committed, ^through} =
      module.retain(store, key, head.low_water, through, :crypto.strong_rand_bytes(16))

    :ok
  end
end

defmodule Elzoo.Lease.HistoryCheck do
  @moduledoc false
  import ExUnit.Assertions, only: [flunk: 1]

  def expect(_, same, same), do: :ok
  def expect(tag, expected, observed), do: throw({:failure, tag, expected, observed})

  def run(adapter, supervisor, opts, trial) do
    seed = String.to_integer(System.get_env("ELZOO_LEASE_SEED", "612"))
    :rand.seed(:exsss, {612, seed, 1})
    base = opts[:base]
    core = opts[:core]
    events = Enum.uniq(base ++ List.flatten(opts[:directed]))
    soak = System.get_env("ELZOO_LEASE_SOAK") == "1"
    {count, depth} = if soak, do: opts[:soak], else: opts[:normal]

    histories =
      case System.get_env("ELZOO_LEASE_REPLAY") do
        nil ->
          pairs = for a <- base, b <- base, do: [a, b]
          triples = for a <- core, b <- core, c <- core, do: [a, b, c]

          random =
            for _ <- List.duplicate(:trace, count),
                do: for(_ <- 1..depth, do: Enum.random(opts[:random]))

          Enum.map(base, &[&1]) ++ pairs ++ triples ++ opts[:directed] ++ random

        replay ->
          [
            Enum.map(String.split(replay, ",", trim: true), fn s ->
              Enum.find(events, &(Atom.to_string(&1) == s)) ||
                flunk("unknown #{adapter} event #{s}")
            end)
          ]
      end

    check = fn trace -> isolated(supervisor, fn -> trial.(trace) end) end
    start = System.monotonic_time(:millisecond)

    for trace <- histories do
      case check.(trace) do
        :ok ->
          :ok

        {:failure, tag, expected, actual} ->
          candidate = shrink(trace, tag, check)

          {minimal, expected, actual} =
            case check.(candidate) do
              {:failure, ^tag, wanted, observed} -> {candidate, wanted, observed}
              _ -> {trace, expected, {:intermittent, actual}}
            end

          flunk(
            "seed=#{seed} invariant=#{inspect(tag)} minimal=#{inspect(minimal)} expected=#{inspect(expected, limit: 12)} observed=#{inspect(actual, limit: 12)}\n" <>
              "ELZOO_LEASE_SEED=#{seed} ELZOO_LEASE_REPLAY=#{Enum.join(minimal, ",")} mix test --only lease_#{adapter}_history #{opts[:path]}"
          )
      end
    end

    IO.puts(
      "ELZOO lease #{adapter} histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
    )
  end

  defp isolated(supervisor, fun) do
    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        try do
          fun.()
          :ok
        rescue
          e ->
            [{mod, name, _, _} | _] = __STACKTRACE__
            {:failure, {:exception, mod, name, e.__struct__}, :returned, :raised}
        catch
          {:failure, _, _, _} = error -> error
          :exit, reason when is_atom(reason) -> {:failure, {:caller_exit, reason}, :returned, :exit}
        end
      end)

    case Task.yield(task, 15_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} when is_atom(reason) -> {:failure, {:caller_exit, reason}, :returned, :exit}
      {:exit, _} -> {:failure, :caller_exit, :returned, :exit}
      nil -> {:failure, :caller_timeout, :returned, :timeout}
    end
  end

  defp shrink(trace, tag, check) do
    shorter =
      Enum.find_value(Enum.with_index(trace), fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failure, ^tag, _, _}, check.(candidate)), do: candidate
      end)

    if shorter, do: shrink(shorter, tag, check), else: trace
  end
end
