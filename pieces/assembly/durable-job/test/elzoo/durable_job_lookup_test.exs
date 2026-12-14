# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/durable_job_test_helper.exs", __DIR__)

defmodule Elzoo.DurableJob.LookupLogMigration do
  use Ecto.Migration
  def up, do: Elzoo.DurableLog.Postgres.Migration.up()
end

defmodule Elzoo.DurableJob.LookupKeyMigration do
  use Ecto.Migration
  def up, do: Elzoo.DurableLog.Postgres.LookupMigration.up()
end

defmodule Elzoo.DurableJob.LookupBackfillMigration do
  use Ecto.Migration
  def up, do: Elzoo.DurableJob.LookupBackfill.up()
end

defmodule Elzoo.DurableJob.LookupTest do
  @moduledoc """
  #1125: a submit or known? is one indexed lookup, and a Submitter start reads
  the head and one record, whatever the number of job keys in the queue.
  """
  use ExUnit.Case, async: false
  import Elzoo.DurableJob.TestHelper
  alias Elzoo.DurableJob.{Run, Submitter, TestRepo}
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Memory, Postgres, Record}

  defmodule Counting do
    @moduledoc false
    alias Elzoo.DurableLog.Memory

    for {op, args} <- [
          head: [:stream],
          capabilities: [],
          read: [:stream, :from, :limit],
          read_at: [:stream, :seq],
          lookup: [:stream, :key],
          repair_torn_tail: [:stream, :expected, :staged, :nonce],
          append: [:stream, :expected, :rows, :items]
        ] do
      variables = Enum.map(args, &Macro.var(&1, nil))

      def unquote(op)({_, opts}, unquote_splicing(variables)) do
        send(opts.parent, {:store_call, unquote(op), [unquote_splicing(variables)]})
        apply(Memory, unquote(op), [{Memory, opts}, unquote_splicing(variables)])
      end
    end
  end

  # Memory, with one queued answer per operation taken from an Agent: the
  # answer (a value, or a function run in its place) replaces the Store's for
  # that call. With :parent set, each call is also reported to that process.
  defmodule Scripted do
    @moduledoc false
    alias Elzoo.DurableLog.Memory

    for {op, args} <- [
          head: [:stream],
          capabilities: [],
          read: [:stream, :from, :limit],
          read_at: [:stream, :seq],
          lookup: [:stream, :key],
          repair_torn_tail: [:stream, :expected, :staged, :nonce],
          append: [:stream, :expected, :rows, :items]
        ] do
      variables = Enum.map(args, &Macro.var(&1, nil))

      def unquote(op)({_, opts}, unquote_splicing(variables)) do
        answer =
          Agent.get_and_update(opts.script, fn script ->
            case Map.get(script, unquote(op), []) do
              [next | rest] -> {next, Map.put(script, unquote(op), rest)}
              [] -> {:store, script}
            end
          end)

        if pid = Map.get(opts, :parent),
          do: send(pid, {:store_call, unquote(op), [unquote_splicing(variables)]})

        case answer do
          :store -> apply(Memory, unquote(op), [{Memory, opts}, unquote_splicing(variables)])
          fun when is_function(fun, 0) -> fun.()
          answer -> answer
        end
      end
    end
  end

  defp scripted(parent \\ nil) do
    {_, opts} = memory()
    {:ok, script} = Agent.start_link(fn -> %{} end)
    {{Scripted, opts |> Map.put(:script, script) |> Map.put(:parent, parent)}, script}
  end

  setup_all do
    prefix = setup_database!()
    on_exit(fn -> drop!(prefix) end)
    %{prefix: prefix}
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  defp request(key, input \\ [1, 2, 3]) do
    {:ok, request} = Run.request(key, input, [max_attempts: 3], 9_000_000_000_000, 1_000)
    request
  end

  defp record(stream, sequence, nonce, key, keyed?) do
    r = %Record{
      stream: stream,
      sequence: sequence,
      kind: "requested",
      schema_version: 1,
      payload: Run.encode(request(key)),
      nonce: nonce
    }

    r = %{r | digest: Log.digest(r)}
    if keyed?, do: Map.put(r, :lookup_key, key), else: r
  end

  # Appends n keyed submissions k-1..k-n straight to the Store, two per batch.
  defp fill(store, stream, n, keyed? \\ true) do
    for first <- 1..n//2 do
      nonce = :crypto.strong_rand_bytes(16)

      batch =
        for seq <- first..min(first + 1, n), do: record(stream, seq, nonce, "k-#{seq}", keyed?)

      {:committed, _} = elem(store, 0).append(store, stream, first - 1, batch, [])
    end

    :ok
  end

  defp memory do
    {:ok, pid} = Memory.start_link(fold: Run.store_fold(), limits: Run.limits())
    Memory.store(pid)
  end

  defp submitter(store, queue) do
    name = String.to_atom("elzoo_lookup_#{queue}_#{System.unique_integer([:positive])}")
    {:ok, pid} = Submitter.start_link(name: name, store: store, queue: queue)
    Process.unlink(pid)

    on_exit(fn ->
      try do
        GenServer.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    pid
  end

  defp store_calls(acc \\ []) do
    receive do
      {:store_call, op, args} -> store_calls([{op, args} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp median_us(fun) do
    for(_ <- 1..15, do: elem(:timer.tc(fun), 0)) |> Enum.sort() |> Enum.at(7)
  end

  test "#1125 a Submitter start over a 20,000-key queue reads the head and one record" do
    {_, opts} = store = memory()
    :ok = fill(store, "jobs/big", 20_000)
    counting = {Counting, Map.put(opts, :parent, self())}
    sub = submitter(counting, "big")

    assert Submitter.known?(sub, "k-17") == {:ok, true}

    # The whole cold path: the Writer's head-start (head, capabilities and
    # the read above the head), the guard (head, the last record, its
    # lookup), then the key's lookup. No record page, no append.
    assert store_calls() == [
             {:head, ["jobs/big"]},
             {:capabilities, []},
             {:read, ["jobs/big", 20_001, 2]},
             {:head, ["jobs/big"]},
             {:read_at, ["jobs/big", 20_000]},
             {:lookup, ["jobs/big", "k-20000"]},
             {:lookup, ["jobs/big", "k-17"]}
           ]

    assert Submitter.known?(sub, "k-20001") == {:ok, false}
    assert [{:lookup, ["jobs/big", "k-20001"]}] = store_calls()
    assert {:duplicate, "k-5"} = Submitter.submit(sub, request("k-5"))
    assert Submitter.submit(sub, request("k-5", [9])) == {:error, :job_key_conflict}
    assert {:ok, %{phase: :submitted}} = Submitter.submit(sub, request("new"))
    assert {:ok, %{revision: 20_001}} = Memory.head(store, "jobs/big")
    assert {:duplicate, "new"} = Submitter.submit(sub, request("new"))
  end

  test "#1125 per-call work and Writer state do not grow with the keys of the queue" do
    measure = fn n ->
      store = memory()
      queue = "q#{n}"
      :ok = fill(store, "jobs/" <> queue, n)
      sub = submitter(store, queue)
      assert {:ok, true} = Submitter.known?(sub, "k-1")
      assert {:ok, _} = Submitter.submit(sub, request("fresh-0"))
      writer = :sys.get_state(sub).writer
      size = :erts_debug.flat_size(:sys.get_state(writer))

      known = median_us(fn -> {:ok, true} = Submitter.known?(sub, "k-#{n}") end)
      duplicate = median_us(fn -> {:duplicate, _} = Submitter.submit(sub, request("k-1")) end)
      counter = :counters.new(1, [])

      fresh =
        median_us(fn ->
          :counters.add(counter, 1, 1)
          i = :counters.get(counter, 1)
          {:ok, _} = Submitter.submit(sub, request("fresh-#{i}"))
        end)

      assert :erts_debug.flat_size(:sys.get_state(writer)) == size
      %{size: size, known: known, duplicate: duplicate, fresh: fresh}
    end

    small = measure.(100)
    large = measure.(20_000)
    assert large.size == small.size

    for call <- [:known, :duplicate, :fresh] do
      assert Map.fetch!(large, call) < 4 * Map.fetch!(small, call) + 2_000,
             "#{call}: #{inspect(large)} vs #{inspect(small)}"
    end
  end

  test "#1125 two Submitters that both miss one key: one record, the other classified", %{} do
    for {label, second} <- [duplicate: [1, 2, 3], conflict: [9]] do
      {store, script} = scripted(self())
      queue = "miss#{label}"
      a = submitter(store, queue)
      b = submitter(store, queue)
      assert {:ok, false} = Submitter.known?(a, "warm")
      assert {:ok, false} = Submitter.known?(b, "warm")
      _ = store_calls()

      # Both Submitters' first lookups of "same" wait here, so both miss
      # before either appends.
      gate = self()

      hold = fn ->
        send(gate, {:missed, self()})
        receive do: (:go -> {:ok, :absent})
      end

      Agent.update(script, &Map.put(&1, :lookup, [hold, hold]))
      ta = Task.async(fn -> Submitter.submit(a, request("same")) end)
      assert_receive {:missed, pa}, 5_000
      tb = Task.async(fn -> Submitter.submit(b, request("same", second)) end)
      assert_receive {:missed, pb}, 5_000
      send(pa, :go)
      send(pb, :go)
      results = [Task.await(ta), Task.await(tb)]

      loser = if label == :duplicate, do: {:duplicate, "same"}, else: {:error, :job_key_conflict}
      assert Enum.sort(results) == Enum.sort([{:ok, %{phase: :submitted}}, loser])
      assert {:ok, %{revision: 1}} = Log.read(store, "jobs/" <> queue, 1, 10) |> elem_head()
      # Two appends (the winner's and the loser's stale one), then the loser's
      # new lookup classifies the winner: no third append.
      calls = store_calls()
      assert length(for {:append, _} <- calls, do: :append) == 2
    end
  end

  test "#1125 two Submitters of one queue submit one key concurrently: one record", %{
    prefix: prefix
  } do
    for backend <- [:memory, :postgres] do
      store = if backend == :memory, do: memory(), else: store(:postgres, prefix)
      queue = "race#{System.unique_integer([:positive])}"
      a = submitter(store, queue)
      b = submitter(store, queue)
      req = request("same")

      results =
        [a, b]
        |> Enum.map(fn sub -> Task.async(fn -> Submitter.submit(sub, req) end) end)
        |> Enum.map(&Task.await/1)
        |> Enum.sort()

      assert [{:duplicate, "same"}, {:ok, %{phase: :submitted}}] = results, inspect(backend)
      assert {:ok, %{revision: 1}} = Log.read(store, "jobs/" <> queue, 1, 10) |> elem_head()
    end
  end

  defp elem_head({:ok, _, head}), do: {:ok, head}

  test "#1125 a submission record that fails validation is :damaged when its key is looked up" do
    store = memory()
    :ok = fill(store, "jobs/dmg", 4)
    sub = submitter(store, "dmg")
    assert {:ok, true} = Submitter.known?(sub, "k-2")
    Memory.corrupt(store, :records, {"jobs/dmg", 2}, %{digest: <<0::256>>})
    assert Submitter.known?(sub, "k-2") == {:error, :damaged}
    assert Submitter.submit(sub, request("k-2")) == {:error, :damaged}
    assert {:ok, true} = Submitter.known?(sub, "k-3")
    # A valid record (its digest matches) whose payload names another key.
    forged = record("jobs/dmg", 3, <<3::128>>, "other", false)
    Memory.corrupt(store, :records, {"jobs/dmg", 3}, Map.take(forged, [:payload, :nonce, :digest]))
    assert Submitter.known?(sub, "k-3") == {:error, :damaged}
  end

  test "#1125 PostgreSQL: unkeyed records are :unmigrated until LookupBackfill runs" do
    prefix = "elzoo_dj_lk_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    TestRepo.query!("create schema #{prefix}", [], log: false)
    on_exit(fn -> drop!(prefix) end)
    up = &Ecto.Migrator.up(TestRepo, &1, &2, prefix: prefix, log: false)
    :ok = up.(1, Elzoo.DurableJob.LookupLogMigration)
    store = store(:postgres, prefix)

    # The pre-task format: requested records without lookup keys.
    :ok = fill(store, "jobs/old", 5, false)
    :ok = fill(store, "jobs/dup", 1, false)
    nonce = :crypto.strong_rand_bytes(16)

    {:committed, 2} =
      Postgres.append(store, "jobs/dup", 1, [record("jobs/dup", 2, nonce, "k-1", false)], [])

    sub = submitter(store, "old")
    assert Submitter.known?(sub, "k-1") == {:error, :unmigrated}
    assert Submitter.submit(sub, request("k-1")) == {:error, :unmigrated}
    empty = submitter(store, "empty")
    assert Submitter.submit(empty, request("x")) == {:error, :unmigrated}

    :ok = up.(2, Elzoo.DurableJob.LookupKeyMigration)
    assert Submitter.submit(submitter(store, "old"), request("k-1")) == {:error, :unmigrated}

    # A stream whose records hold one job key twice fails the backfill whole.
    assert_raise Postgrex.Error, fn -> up.(3, Elzoo.DurableJob.LookupBackfillMigration) end
    assert {:ok, :absent} = Postgres.lookup(store, "jobs/old", "k-1")

    TestRepo.query!("delete from #{prefix}.elzoo_log_records where stream = 'jobs/dup'", [],
      log: false
    )

    :ok = up.(3, Elzoo.DurableJob.LookupBackfillMigration)
    sub = submitter(store, "old")
    assert {:ok, true} = Submitter.known?(sub, "k-1")
    assert {:duplicate, "k-5"} = Submitter.submit(sub, request("k-5"))
    assert Submitter.submit(sub, request("k-5", [9])) == {:error, :job_key_conflict}
    assert {:ok, %{phase: :submitted}} = Submitter.submit(sub, request("k-6"))
    assert {:ok, %{sequence: 6, lookup_key: "k-6"}} = Postgres.lookup(store, "jobs/old", "k-6")
    assert {:ok, %{phase: :submitted}} = Submitter.submit(submitter(store, "empty"), request("x"))
  end

  test "#1125 a duplicate_lookup_key refusal starts a new round, which finds the winner" do
    for {label, input, reply} <- [
          {:equal, [1, 2, 3], {:duplicate, "k"}},
          {:different, [9], {:error, :job_key_conflict}}
        ] do
      {{_, opts} = store, script} = scripted(self())
      stream = "jobs/dupkey#{label}"
      sub = submitter(store, "dupkey#{label}")
      assert {:ok, false} = Submitter.known?(sub, "k")
      _ = store_calls()

      # Another Submitter's record of "k" commits, then this append is refused
      # with the Store's duplicate_lookup_key answer.
      winner = record(stream, 1, <<1::128>>, "k", true)

      refuse = fn ->
        {:committed, 1} = Memory.append({Memory, opts}, stream, 0, [winner], [])
        {:rejected, :duplicate_lookup_key}
      end

      Agent.update(script, &Map.put(&1, :append, [refuse]))
      assert Submitter.submit(sub, request("k", input)) == reply
      assert {:ok, %{revision: 1}} = Log.read(store, stream, 1, 10) |> elem_head()

      # One refused append, a new lookup that finds the winner, no further append.
      assert [{:lookup, _}, {:append, _}, {:lookup, [^stream, "k"]}] =
               Enum.filter(store_calls(), &match?({op, _} when op in [:lookup, :append], &1))
    end
  end

  test "#1125 a Store that stops answering lookups after the start is :unmigrated" do
    {store, script} = scripted()
    sub = submitter(store, "nolookup")
    assert {:ok, false} = Submitter.known?(sub, "k")
    unsupported = List.duplicate({:error, :lookup_unsupported}, 2)
    Agent.update(script, &Map.put(&1, :lookup, unsupported))
    assert Submitter.known?(sub, "k") == {:error, :unmigrated}
    assert Submitter.submit(sub, request("k")) == {:error, :unmigrated}
  end

  test "#1125 a last record whose key is found at another sequence is :unmigrated at the start" do
    store = memory()
    :ok = fill(store, "jobs/last", 1)
    nonce = :crypto.strong_rand_bytes(16)

    # The last record names k-1 but carries no lookup key, so the lookup of
    # k-1 finds sequence 1, not the last record.
    {:committed, 2} =
      Memory.append(store, "jobs/last", 1, [record("jobs/last", 2, nonce, "k-1", false)], [])

    sub = submitter(store, "last")
    assert Submitter.known?(sub, "k-1") == {:error, :unmigrated}
    assert Submitter.submit(sub, request("new")) == {:error, :unmigrated}
    assert {:ok, %{revision: 2}} = Memory.head(store, "jobs/last")
  end

  test "#1125 a record of another kind is not a submission, also when it is the last" do
    store = memory()
    nonce = :crypto.strong_rand_bytes(16)

    # A digest-valid Run record ("accepted") whose payload is a request for
    # "w" and whose lookup key is "w".
    accepted = fn stream, seq ->
      r = %{record(stream, seq, nonce, "w", false) | kind: "accepted"}
      Map.put(%{r | digest: Log.digest(r)}, :lookup_key, "w")
    end

    {:committed, 1} = Memory.append(store, "jobs/kind", 0, [accepted.("jobs/kind", 1)], [])
    second = record("jobs/kind", 2, nonce, "k-2", true)
    {:committed, 2} = Memory.append(store, "jobs/kind", 1, [second], [])
    sub = submitter(store, "kind")
    assert Submitter.known?(sub, "k-2") == {:ok, true}
    assert Submitter.known?(sub, "w") == {:error, :damaged}
    assert Submitter.submit(sub, request("w")) == {:error, :damaged}

    # As the last record it fails the start guard.
    {:committed, 1} = Memory.append(store, "jobs/kindlast", 0, [accepted.("jobs/kindlast", 1)], [])
    assert Submitter.known?(submitter(store, "kindlast"), "w") == {:error, :damaged}
  end

  test "#1125 the guard runs again when the Submitter starts a new Writer" do
    store = memory()
    sub = submitter(store, "again")
    assert {:ok, %{phase: :submitted}} = Submitter.submit(sub, request("a"))
    writer = :sys.get_state(sub).writer
    ref = Process.monitor(writer)
    Process.exit(writer, :kill)
    assert_receive {:DOWN, ^ref, :process, ^writer, :killed}

    # An unkeyed record (the pre-task format) is now the last one.
    nonce = :crypto.strong_rand_bytes(16)

    {:committed, 2} =
      Memory.append(store, "jobs/again", 1, [record("jobs/again", 2, nonce, "b", false)], [])

    assert Submitter.known?(sub, "a") == {:error, :unmigrated}
    assert Submitter.submit(sub, request("c")) == {:error, :unmigrated}
    assert {:ok, %{revision: 2}} = Memory.head(store, "jobs/again")
  end

  defp raw(stream, sequence, payload) do
    r = %Record{
      stream: stream,
      sequence: sequence,
      kind: "requested",
      schema_version: 1,
      payload: payload,
      nonce: <<sequence::128>>
    }

    %{r | digest: Log.digest(r)}
  end

  defp lookup_keys(prefix, stream) do
    TestRepo.query!(
      "select lookup_key from #{prefix}.elzoo_log_records where stream = $1 order by sequence",
      [stream],
      log: false
    ).rows
    |> List.flatten()
  end

  test "#1125 PostgreSQL: LookupBackfill fails whole on a record without a valid job key, runs twice, and a submit during it is :unmigrated" do
    prefix = "elzoo_dj_bf_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    TestRepo.query!("create schema #{prefix}", [], log: false)
    on_exit(fn -> drop!(prefix) end)
    up = &Ecto.Migrator.up(TestRepo, &1, &2, prefix: prefix, log: false)
    :ok = up.(1, Elzoo.DurableJob.LookupLogMigration)
    :ok = up.(2, Elzoo.DurableJob.LookupKeyMigration)
    store = store(:postgres, prefix)
    :ok = fill(store, "jobs/good", 2, false)
    # 160 bytes of two-byte characters: the longest valid job key.
    wide = String.duplicate("é", 80)

    {:committed, 1} =
      Postgres.append(
        store,
        "jobs/wide",
        0,
        [raw("jobs/wide", 1, Jason.encode!(%{"job_key" => wide}))],
        []
      )

    backfill = Elzoo.DurableJob.LookupBackfill.statement(prefix)

    for {label, payload} <- [
          null: ~s({"job_key":null}),
          missing: ~s({"input":[1]}),
          number: ~s({"job_key":7}),
          empty: ~s({"job_key":""}),
          slash: ~s({"job_key":"a/b"}),
          long: Jason.encode!(%{"job_key" => String.duplicate("k", 161)}),
          # 161 bytes in 81 characters: bytes, not characters, are counted.
          long_wide: Jason.encode!(%{"job_key" => String.duplicate("é", 80) <> "a"}),
          escaped_nul: ~s({"job_key":"a\\u0000b"}),
          not_json: "not json"
        ] do
      {:committed, 1} = Postgres.append(store, "jobs/bad", 0, [raw("jobs/bad", 1, payload)], [])

      assert_raise Postgrex.Error, fn -> TestRepo.query!(backfill, [], log: false) end
      # Nothing changed, in this stream or another.
      assert lookup_keys(prefix, "jobs/good") == [nil, nil], inspect(label)
      assert lookup_keys(prefix, "jobs/wide") == [nil], inspect(label)

      TestRepo.query!("delete from #{prefix}.elzoo_log_records where stream = 'jobs/bad'", [],
        log: false
      )

      TestRepo.query!("delete from #{prefix}.elzoo_log_heads where stream = 'jobs/bad'", [],
        log: false
      )
    end

    # A backfill in an open transaction: a Submitter reads the committed,
    # unkeyed records and refuses; after the commit it finds the keys.
    parent = self()

    task =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          TestRepo.query!(backfill, [], log: false)
          send(parent, :updated)
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive :updated, 30_000
    sub = submitter(store, "good")
    assert Submitter.known?(sub, "k-1") == {:error, :unmigrated}
    # A submit of a fresh key is refused too, and appends nothing.
    assert Submitter.submit(sub, request("fresh")) == {:error, :unmigrated}
    assert {:ok, %{revision: 2}} = Postgres.head(store, "jobs/good")
    send(task.pid, :commit)
    assert {:ok, :ok} = Task.await(task, 30_000)
    assert Submitter.known?(sub, "k-1") == {:ok, true}
    assert {:duplicate, "k-2"} = Submitter.submit(sub, request("k-2"))
    assert lookup_keys(prefix, "jobs/good") == ["k-1", "k-2"]
    assert lookup_keys(prefix, "jobs/wide") == [wide]

    # A second run finds no record without a key and changes nothing.
    assert %{num_rows: 0} = TestRepo.query!(backfill, [], log: false)
    assert lookup_keys(prefix, "jobs/good") == ["k-1", "k-2"]
  end

  test "R13-3.3: LookupBackfill.statement/1 resists CVE-2018-1058 convert_from(bytea, text) shadowing" do
    prefix = "elzoo_r13_dj_#{System.unique_integer([:positive])}"
    shadow = "elzoo_r13_dj_sh_#{System.unique_integer([:positive])}"
    TestRepo.query!(~s|CREATE SCHEMA "#{prefix}"|, [], log: false)
    TestRepo.query!(~s|CREATE SCHEMA "#{shadow}"|, [], log: false)

    on_exit(fn ->
      TestRepo.query!(~s|DROP SCHEMA IF EXISTS "#{prefix}" CASCADE|, [], log: false)
      TestRepo.query!(~s|DROP SCHEMA IF EXISTS "#{shadow}" CASCADE|, [], log: false)
    end)

    up = &Ecto.Migrator.up(TestRepo, &1, &2, prefix: prefix, log: false)
    :ok = up.(1, Elzoo.DurableJob.LookupLogMigration)
    :ok = up.(2, Elzoo.DurableJob.LookupKeyMigration)
    store = store(:postgres, prefix)

    {:committed, 1} =
      Postgres.append(store, "jobs/good", 0, [raw("jobs/good", 1, ~s({"job_key":"real-key"}))], [])

    TestRepo.query!(
      ~s|CREATE FUNCTION "#{shadow}".convert_from(bytea, text) RETURNS text LANGUAGE sql IMMUTABLE AS $$SELECT '{"job_key":"hijacked"}'::text$$|,
      [],
      log: false
    )

    backfill = Elzoo.DurableJob.LookupBackfill.statement(prefix)

    {:ok, control} =
      TestRepo.transaction(fn ->
        TestRepo.query!(~s|SET LOCAL search_path = pg_catalog, "#{shadow}"|, [], log: false)

        [[hijacked]] =
          TestRepo.query!("SELECT convert_from('\\x41'::bytea, 'UTF8')", [], log: false).rows

        TestRepo.query!(backfill, [], log: false)
        hijacked
      end)

    assert control == ~s({"job_key":"hijacked"})
    assert lookup_keys(prefix, "jobs/good") == ["real-key"]
  end
end
