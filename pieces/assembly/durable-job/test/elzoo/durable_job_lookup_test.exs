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
  # answer replaces the Store's for that call and nothing is written.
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

        if answer == :store,
          do: apply(Memory, unquote(op), [{Memory, opts}, unquote_splicing(variables)]),
          else: answer
      end
    end
  end

  defp scripted do
    {_, opts} = memory()
    {:ok, script} = Agent.start_link(fn -> %{} end)
    {{Scripted, Map.put(opts, :script, script)}, script}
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
    calls = store_calls()
    reads = for {:read, [_, from, _]} <- calls, do: from
    assert reads == [20_001], inspect(calls)
    assert {:read_at, ["jobs/big", 20_000]} in calls
    refute Enum.any?(calls, &match?({:append, _}, &1))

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

  test "#1125 a duplicate_lookup_key refusal starts a new round, which commits" do
    {store, script} = scripted()
    sub = submitter(store, "dupkey")
    Agent.update(script, &Map.put(&1, :append, [{:rejected, :duplicate_lookup_key}]))
    assert {:ok, %{phase: :submitted}} = Submitter.submit(sub, request("k"))
    assert {:ok, %{revision: 1}} = Log.read(store, "jobs/dupkey", 1, 10) |> elem_head()
    assert {:duplicate, "k"} = Submitter.submit(sub, request("k"))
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

  test "#1125 a last record whose key is found at another sequence is :damaged at the start" do
    store = memory()
    :ok = fill(store, "jobs/last", 1)
    nonce = :crypto.strong_rand_bytes(16)

    # The last record names k-1 but carries no lookup key, so the lookup of
    # k-1 finds sequence 1, not the last record.
    {:committed, 2} =
      Memory.append(store, "jobs/last", 1, [record("jobs/last", 2, nonce, "k-1", false)], [])

    sub = submitter(store, "last")
    assert Submitter.known?(sub, "k-1") == {:error, :damaged}
    assert Submitter.submit(sub, request("new")) == {:error, :damaged}
  end
end
