# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableLog.WriterTest do
  use ExUnit.Case, async: false
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Memory, Record, Writer}
  @limits %{max_record_bytes: 64, max_batch_size: 8, max_checkpoint_bytes: 10_000}
  defp fold,
    do: %{
      initial: 0,
      kinds: %{"added" => :state_bearing},
      versions: [1],
      destinations: ["sink"],
      reduce: fn n, _, _, _ -> n + 1 end
    }

  defp row(seq, nonce \\ <<1::128>>) do
    r = %Record{
      stream: "writer",
      sequence: seq,
      kind: "added",
      schema_version: 1,
      payload: "event",
      nonce: nonce
    }

    %{r | digest: Log.digest(r)}
  end

  defp start_writer(store, opts \\ []) do
    result =
      Writer.start_link(
        Keyword.merge([store: store, stream: "writer", fold: fold(), limits: @limits], opts)
      )

    if match?({:ok, _}, result) do
      {:ok, pid} = result
      Process.unlink(pid)
      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    end

    result
  end

  setup do
    Process.flag(:trap_exit, true)
    pid = start_supervised!({Memory, fold: fold(), limits: @limits})
    %{store: Memory.store(pid)}
  end

  defmodule CommitGate do
    for {op, args} <- [
          head: [:stream],
          capabilities: [],
          read: [:stream, :from, :limit],
          read_at: [:stream, :seq]
        ] do
      variables = Enum.map(args, &Macro.var(&1, nil))

      def unquote(op)({_, opts}, unquote_splicing(variables)),
        do: apply(Memory, unquote(op), [{Memory, opts}, unquote_splicing(variables)])
    end

    def append({_, opts}, stream, expected, rows, items) do
      result = Memory.append({Memory, opts}, stream, expected, rows, items)
      send(opts.parent, {Map.get(opts, :gate, :committed_before_reply), self(), result})

      receive do
        :deliver_reply -> result
      end
    end
  end

  # A Store that commits other writers' records at a chosen moment: on the
  # first read after an armed :interleave message, it appends n records
  # before it serves that read, so the head moves between a Writer's head
  # read and its tail read (a deterministic interleaving, not a race).
  defmodule Interleaving do
    @moduledoc false
    for {op, args} <- [head: [:stream], capabilities: [], read_at: [:stream, :seq]] do
      variables = Enum.map(args, &Macro.var(&1, nil))

      def unquote(op)({_, opts}, unquote_splicing(variables)),
        do: apply(Memory, unquote(op), [{Memory, opts}, unquote_splicing(variables)])
    end

    def append({_, opts}, stream, expected, rows, items),
      do: Memory.append({Memory, opts}, stream, expected, rows, items)

    def lookup({_, opts}, stream, key), do: Memory.lookup({Memory, opts}, stream, key)

    # The agent holds what the next reads do: n commits n records before the
    # next read; {:each, k} commits one record before each of the next k reads;
    # {:pruned, n} commits n records and answers the next read as pruned
    # (another writer committed and retained past the reader's head).
    def read({_, opts}, stream, from, limit) do
      case Agent.get_and_update(opts.agent, &step/1) do
        :none ->
          Memory.read({Memory, opts}, stream, from, limit)

        {:commit, n} ->
          commit(opts, stream, n)
          Memory.read({Memory, opts}, stream, from, limit)

        {:pruned, n} ->
          {:error, {:pruned, commit(opts, stream, n)}}
      end
    end

    defp step(0), do: {:none, 0}
    defp step(n) when is_integer(n), do: {{:commit, n}, 0}
    defp step({:each, 0}), do: {:none, 0}
    defp step({:each, k}), do: {{:commit, 1}, {:each, k - 1}}
    defp step({:pruned, n}), do: {{:pruned, n}, 0}

    defp commit(opts, stream, n) do
      {:ok, head} = Memory.head({Memory, opts}, stream)
      nonce = :crypto.strong_rand_bytes(16)

      rows =
        for seq <- (head.revision + 1)..(head.revision + n) do
          r = %Record{
            stream: stream,
            sequence: seq,
            kind: "added",
            schema_version: 1,
            payload: "other",
            nonce: nonce
          }

          %{r | digest: Log.digest(r)}
        end

      {:committed, revision} = Memory.append({Memory, opts}, stream, head.revision, rows, [])
      revision
    end
  end

  # Memory without lookup/3: a Store that does not keep lookup keys.
  defmodule Keyless do
    @moduledoc false
    for {op, args} <- [
          head: [:stream],
          capabilities: [],
          read: [:stream, :from, :limit],
          read_at: [:stream, :seq],
          append: [:stream, :expected, :rows, :items]
        ] do
      variables = Enum.map(args, &Macro.var(&1, nil))

      def unquote(op)({_, opts}, unquote_splicing(variables)),
        do: apply(Memory, unquote(op), [{Memory, opts}, unquote_splicing(variables)])
    end
  end

  defmodule Counting do
    @moduledoc false
    for {op, args} <- [
          head: [:stream],
          capabilities: [],
          read: [:stream, :from, :limit],
          read_at: [:stream, :seq],
          repair_torn_tail: [:stream, :expected, :staged, :nonce],
          append: [:stream, :expected, :rows, :items],
          lookup: [:stream, :key]
        ] do
      variables = Enum.map(args, &Macro.var(&1, nil))

      def unquote(op)({_, opts}, unquote_splicing(variables)) do
        send(opts.parent, {:store_call, unquote(op), [unquote_splicing(variables)]})
        apply(Memory, unquote(op), [{Memory, opts}, unquote_splicing(variables)])
      end
    end
  end

  defp store_calls(acc \\ []) do
    receive do
      {:store_call, op, args} -> store_calls([{op, args} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "empty init, committed append and static rejection preserve the authoritative snapshot", %{
    store: s
  } do
    {:ok, writer} = start_writer(s)
    assert %{model: 0, cursor: {0, false, []}, seen: %{}} = :sys.get_state(writer).replay
    before = Memory.inspect_state(s)
    assert {:rejected, :empty_batch} = Writer.append(writer, [])
    assert {:rejected, :unknown_kind} = Writer.append(writer, [{"unknown", 1, "event"}])
    assert Memory.inspect_state(s) == before

    assert {:committed, 2} =
             Writer.append(writer, [{"added", 1, "event"}, {"added", 1, "event"}], [
               {"sink", "effect"}
             ])

    assert %{model: 2, cursor: {2, false, []}, seen: seen} = :sys.get_state(writer).replay
    assert map_size(seen) == 2
    assert {:ok, [item]} = Memory.pending(s, "writer", 10)
    assert {item.sequence, item.position, item.idempotency_key} == {2, 1, "writer/2/1"}
  end

  test "D9 kill after storage commit but before caller reply; restart folds exactly once", %{
    store: {_, opts} = s
  } do
    {:ok, writer} = start_writer({CommitGate, Map.put(opts, :parent, self())})
    monitor = Process.monitor(writer)
    parent = self()

    spawn(fn ->
      result =
        try do
          Writer.append(writer, [{"added", 1, "event"}])
        catch
          :exit, reason -> {:exit, reason}
        end

      send(parent, {:caller, result})
    end)

    assert_receive {:committed_before_reply, ^writer, {:committed, 1}}
    Process.exit(writer, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^writer, :killed}
    assert_receive {:caller, {:exit, _}}
    {:ok, restarted} = start_writer(s)
    assert %{model: 1, cursor: {1, false, []}} = :sys.get_state(restarted).replay
    assert {:ok, %{revision: 1}} = Memory.head(s, "writer")
  end

  test "D10 paused original remains unknown; deliberate fresh-nonce CAS fences it", %{store: s} do
    {:ok, writer} = start_writer(s)
    monitor = Process.monitor(writer)
    Memory.fault(s, :append, {:pause, :old})
    assert {:indeterminate, info} = Writer.append(writer, [{"added", 1, "event"}])
    assert_receive {:DOWN, ^monitor, :process, ^writer, {:shutdown, {:indeterminate_write, ^info}}}
    request = Map.put(info, :records, [row(1, info.nonce)])
    assert {:error, {:storage, :unfenced}} = start_writer(s, reconcile: request)
    assert {:unknown, :unfenced} = Log.confirm(s, "writer", 0, info.nonce, request.records)
    {:ok, fresh} = start_writer(s)
    assert {:committed, 1} = Writer.append(fresh, [{"added", 1, "event"}])
    assert {:conflict, _} = Memory.release(s, :old)
    assert :superseded = Log.confirm(s, "writer", 0, info.nonce, request.records)
    {:ok, reconciled} = start_writer(s, reconcile: request)
    assert %{model: 1} = :sys.get_state(reconciled).replay
  end

  test "D10 confirmed rollback still cannot infer non-commit from absence", %{store: s} do
    {:ok, writer} = start_writer(s)
    monitor = Process.monitor(writer)
    Memory.fault(s, :append, {:pause, :aborted})
    assert {:indeterminate, info} = Writer.append(writer, [{"added", 1, "event"}])
    assert_receive {:DOWN, ^monitor, :process, ^writer, _}
    assert :ok = Memory.conformance_hook(s, :rollback, [:aborted])
    request = Map.put(info, :records, [row(1, info.nonce)])
    assert {:error, {:storage, :unfenced}} = start_writer(s, reconcile: request)
    assert {:unknown, :unfenced} = Log.confirm(s, "writer", 0, info.nonce, request.records)
  end

  test "D10 kill while the transaction is paused before commit; the old transaction can commit later",
       %{store: {_, opts} = s} do
    gate = {CommitGate, Map.merge(opts, %{parent: self(), gate: :paused_before_reply})}
    {:ok, writer} = start_writer(gate)
    monitor = Process.monitor(writer)
    Memory.fault(s, :append, {:pause, :before_commit})
    parent = self()

    spawn(fn ->
      result =
        try do
          Writer.append(writer, [{"added", 1, "event"}])
        catch
          :exit, reason -> {:exit, reason}
        end

      send(parent, {:caller, result})
    end)

    assert_receive {:paused_before_reply, ^writer, {:indeterminate, info}}
    Process.exit(writer, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^writer, :killed}
    assert_receive {:caller, {:exit, _}}
    request = Map.put(info, :records, [row(1, info.nonce)])
    assert {:error, {:storage, :unfenced}} = start_writer(s, reconcile: request)
    assert {:committed, 1} = Memory.release(s, :before_commit)
    {:ok, restarted} = start_writer(s, reconcile: request)
    assert %{model: 1, cursor: {1, false, []}} = :sys.get_state(restarted).replay
  end

  test "D14 concurrent writers use CAS and conflicts refold before the next append", %{store: s} do
    {:ok, first} = start_writer(s)
    {:ok, second} = start_writer(s)

    results =
      [first, second]
      |> Task.async_stream(&Writer.append(&1, [{"added", 1, "event"}]))
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.sort(results) == Enum.sort([{:committed, 1}, {:conflict, 1}])
    assert %{model: 1, cursor: {1, false, []}} = :sys.get_state(first).replay
    assert %{model: 1, cursor: {1, false, []}} = :sys.get_state(second).replay
    assert {:committed, 2} = Writer.append(second, [{"added", 1, "event"}])
    assert {:conflict, 2} = Writer.append(first, [{"added", 1, "event"}])
    assert :sys.get_state(first).replay == :sys.get_state(second).replay
  end

  test "conflict preserves the provider's observation even if refolding sees a newer head", %{
    store: {_, opts} = s
  } do
    {:ok, writer} = start_writer({CommitGate, Map.put(opts, :parent, self())})
    assert {:committed, 1} = Memory.append(s, "writer", 0, [row(1)], [])
    caller = Task.async(fn -> Writer.append(writer, [{"added", 1, "event"}]) end)
    assert_receive {:committed_before_reply, ^writer, {:conflict, %{observed: 1}}}
    assert {:committed, 2} = Memory.append(s, "writer", 1, [row(2)], [])
    send(writer, :deliver_reply)
    assert {:conflict, 1} = Task.await(caller)
    assert %{model: 2, cursor: {2, false, []}} = :sys.get_state(writer).replay
  end

  test "D15 reply loss and late completion stop the writer and require exact supplied reconciliation",
       %{store: s} do
    for {fault, expected} <- [{:reply_loss, 0}, {{:pause, :late}, 1}] do
      {:ok, writer} = start_writer(s)
      monitor = Process.monitor(writer)
      Memory.fault(s, :append, fault)
      assert {:indeterminate, info} = Writer.append(writer, [{"added", 1, "event"}])
      assert info.expected == expected

      assert_receive {:DOWN, ^monitor, :process, ^writer,
                      {:shutdown, {:indeterminate_write, ^info}}}

      request = Map.put(info, :records, [row(expected + 1, info.nonce)])

      if expected == 1 do
        assert {:error, {:storage, :unfenced}} = start_writer(s, reconcile: request)
        assert {:committed, 2} = Memory.release(s, :late)
      end

      {:ok, restarted} = start_writer(s, reconcile: request)
      assert %{model: model} = :sys.get_state(restarted).replay
      assert model == expected + 1
    end

    assert {:error, {:storage, :unfenced}} = start_writer(s, reconcile: %{operation: :append})
  end

  test "D16 only owning init fences and repairs a staged tail; late nonce cannot resurrect", %{
    store: s
  } do
    row = row(1)
    Memory.fault(s, :append, :stage)
    assert {:indeterminate, _} = Memory.append(s, "writer", 0, [row], [])
    assert {:ok, rows, head} = Log.read(s, "writer", 1, 10)
    assert %{tail: :torn} = Log.replay(rows, head, fold())

    assert {:rejected, :unfenced_tail} =
             Memory.repair_torn_tail(s, "writer", 0, row.nonce, <<4::128>>)

    {:ok, writer} = start_writer(s)
    assert %{model: 0, cursor: {0, false, []}} = :sys.get_state(writer).replay
    assert {:ok, %{revision: 0, low_water: 0}} = Memory.head(s, "writer")
    assert {:conflict, _} = Memory.release(s, row.nonce)
    assert {:committed, 1} = Writer.append(writer, [{"added", 1, "event"}])
    assert {:ok, stored, _} = Memory.read_at(s, "writer", 1)
    refute stored.nonce == row.nonce
  end

  test "D17 committed corruption is damaged and never repaired by init", %{store: s} do
    assert {:committed, 1} = Memory.append(s, "writer", 0, [row(1)], [])
    Memory.corrupt(s, :records, {"writer", 1}, %{digest: <<0::256>>})
    before = Memory.inspect_state(s)
    assert {:error, {:replay_damaged, [{:corrupt, 1, :digest_mismatch}]}} = start_writer(s)
    assert Memory.inspect_state(s) == before
  end

  test "lost repair reply stops init; exact receipt reconciles without a blind repair retry", %{
    store: s
  } do
    row = row(1)
    Memory.fault(s, :append, :stage)
    assert {:indeterminate, _} = Memory.append(s, "writer", 0, [row], [])
    Memory.fault(s, :repair_torn_tail, :reply_loss)
    assert {:error, {:shutdown, {:indeterminate_write, info}}} = start_writer(s)

    receipt =
      Elzoo.DurableLog.Codec.receipt(:repair_torn_tail, "writer", 0, 0, info.nonce, row.nonce)

    assert {:committed, 0} = Log.confirm_repair(s, receipt)
    {:ok, writer} = start_writer(s, reconcile: receipt)
    assert %{model: 0, cursor: {0, false, []}} = :sys.get_state(writer).replay
    assert {:conflict, _} = Memory.release(s, row.nonce)
  end

  test "conflict refolding never repairs a staged tail outside init", %{store: s} do
    {:ok, writer} = start_writer(s)
    monitor = Process.monitor(writer)
    assert {:committed, 1} = Memory.append(s, "writer", 0, [row(1)], [])
    Memory.fault(s, :append, :stage)
    assert {:indeterminate, _} = Memory.append(s, "writer", 1, [row(2)], [])
    before = Memory.inspect_state(s)
    assert {:conflict, 1} = Writer.append(writer, [{"added", 1, "event"}])
    assert_receive {:DOWN, ^monitor, :process, ^writer, {:shutdown, {:storage, :unfenced}}}
    assert Memory.inspect_state(s) == before
  end

  test "gap-only readers return a damaged model while Writer init uniformly refuses it", %{store: s} do
    assert {:committed, 3} = Memory.append(s, "writer", 0, [row(1), row(2), row(3)], [])

    :sys.replace_state(elem(s, 1).pid, fn state ->
      %{state | records: Map.delete(state.records, {"writer", 2})}
    end)

    assert {:ok, rows, head} = Log.read(s, "writer", 1, 10)
    assert %{model: 2, cursor: {3, true, [{3, :gap}]}} = Log.replay(rows, head, fold())
    before = Memory.inspect_state(s)
    assert {:error, {:replay_damaged, [{3, :gap}]}} = start_writer(s)
    assert Memory.inspect_state(s) == before
  end

  test "post-commit reducer failure retains the commit, replies committed and stops", %{store: s} do
    for {fail, expected} <- [
          {fn -> raise "private" end, 0},
          {fn -> throw(:private) end, 1},
          {fn -> exit(:private) end, 2}
        ] do
      bad = %{fold() | reduce: fn n, _, _, _ -> if n >= expected, do: fail.(), else: n + 1 end}
      {:ok, writer} = start_writer(s, fold: bad)
      monitor = Process.monitor(writer)
      assert {:committed, revision} = Writer.append(writer, [{"added", 1, "event"}])
      assert revision == expected + 1

      assert_receive {:DOWN, ^monitor, :process, ^writer,
                      {:shutdown, {:replay_damaged, [{:corrupt, ^revision, :reducer_failure}]}}}

      assert {:ok, %{revision: ^revision}} = Memory.head(s, "writer")
      assert {:error, {:replay_damaged, _}} = start_writer(s, fold: bad)
    end
  end

  test "D19 unavailable reads stop init; unavailable or malformed writes are indeterminate", %{
    store: s
  } do
    Memory.fault(s, :head, :unavailable)
    assert {:error, {:storage, :unavailable}} = start_writer(s)

    for {mode, cause} <- [unavailable: :unavailable, malformed: :malformed_reply] do
      {:ok, writer} = start_writer(s)
      monitor = Process.monitor(writer)
      Memory.fault(s, :append, mode)

      assert {:indeterminate, %{cause: ^cause} = info} =
               Writer.append(writer, [{"added", 1, "event"}])

      assert_receive {:DOWN, ^monitor, :process, ^writer,
                      {:shutdown, {:indeterminate_write, ^info}}}
    end

    stop_supervised(Memory)
    assert {:error, {:storage, :unavailable}} = start_writer(s)
  end

  for committed <- [999, 1000] do
    test "PR #51 owning init fences a staged tail at #{committed + 1} around a full read page",
         %{store: s} do
      committed = unquote(committed)

      for chunk <- Enum.chunk_every(1..committed, 8) do
        expected = hd(chunk) - 1
        assert {:committed, _} = Memory.append(s, "writer", expected, Enum.map(chunk, &row/1), [])
      end

      staged = row(committed + 1, <<9::128>>)
      Memory.fault(s, :append, :stage)
      assert {:indeterminate, _} = Memory.append(s, "writer", committed, [staged], [])

      {:ok, writer} = start_writer(s)
      assert %{model: ^committed, cursor: {^committed, false, []}} = :sys.get_state(writer).replay
      assert {:conflict, _} = Memory.release(s, staged.nonce)
      assert {:ok, %{revision: ^committed}} = Memory.head(s, "writer")
    end
  end

  test "#1125 query/3 replies with the fun's result only and survives a failing fun", %{store: s} do
    {:ok, writer} = start_writer(s)
    assert {:committed, 2} = Writer.append(writer, [{"added", 1, "a"}, {"added", 1, "b"}])
    assert Writer.query(writer, &(&1 * 10)) == 20
    assert Writer.query(writer, &(&1 + 1), 1_000) == 3

    for fun <- [
          fn _ -> raise "boom" end,
          fn _ -> throw(:boom) end,
          fn _ -> exit(:boom) end
        ] do
      assert Writer.query(writer, fun) == {:error, :query_failed}
    end

    assert Writer.query(writer, :not_a_fun) == {:error, :invalid_query}
    assert Writer.query(writer, fn _, _ -> :two end) == {:error, :invalid_query}
    assert Process.alive?(writer)
    assert {:committed, 3} = Writer.append(writer, [{"added", 1, "c"}])
    assert Writer.query(writer, & &1) == 3
  end

  test "#1125 explicit checkpoint hook: the Writer calls only the supplied functions", %{
    store: s
  } do
    parent = self()
    {:ok, seed} = start_writer(s)
    assert {:committed, 2} = Writer.append(seed, [{"added", 1, "a"}, {"added", 1, "b"}])
    GenServer.stop(seed)

    recover = fn store, stream, fold, version, decode ->
      send(parent, {:recover, store, stream, version, decode.("x")})
      {:ok, rows, head} = Log.read(store, stream, 1, 1_000)
      Log.replay(rows, head, fold)
    end

    take = fn {store, replay, limits}, stream, version, encode ->
      send(parent, {:take, store, replay.cursor, limits, stream, version, encode.(replay.model)})
      {:committed, elem(replay.cursor, 0)}
    end

    hook = %{fold_version: 7, decode: &{:ok, &1}, recover: recover, take: take}
    {:ok, writer} = start_writer(s, checkpoint: hook)
    assert_receive {:recover, {Memory, _}, "writer", 7, {:ok, "x"}}
    assert Writer.query(writer, & &1) == 2

    # Writer.checkpoint/4 is the documented call for the message that
    # Elzoo.Checkpoint.take/4 sends; both reach the hook's take and reply alike.
    assert Writer.checkpoint(writer, "writer", 7, &Integer.to_string/1) == {:committed, 2}
    assert_receive {:take, {Memory, _}, {2, false, []}, @limits, "writer", 7, "2"}

    assert GenServer.call(writer, {:checkpoint, "writer", 7, &Integer.to_string/1}) ==
             {:committed, 2}

    assert_receive {:take, {Memory, _}, {2, false, []}, @limits, "writer", 7, "2"}

    assert Writer.checkpoint(writer, "other", 7, &Integer.to_string/1) ==
             {:rejected, :invalid_stream}

    refute_received {:take, _, _, _, _, _, _}

    failing = %{hook | recover: fn _, _, _, _, _ -> {:error, :unavailable} end}
    assert {:error, {:storage, :unavailable}} = start_writer(s, checkpoint: failing)
  end

  test "#1125 a checkpoint option with an incomplete or malformed hook stops init", %{store: s} do
    good = %{
      fold_version: 1,
      decode: &{:ok, &1},
      recover: fn _, _, _, _, _ -> :unused end,
      take: fn _, _, _, _ -> :unused end
    }

    for option <- [
          Map.delete(good, :take),
          Map.delete(good, :recover),
          %{good | recover: fn _ -> :unused end},
          %{good | take: :not_a_function},
          %{good | fold_version: 0},
          Map.delete(good, :decode),
          # the older two-key shape, which reached Elzoo.Checkpoint by name
          Map.take(good, [:fold_version, :decode]),
          [fold_version: 1],
          :checkpoint,
          # one past the largest fold version a checkpoint can hold
          %{good | fold_version: 2_147_483_648}
        ] do
      assert {:error, :invalid_checkpoint} = start_writer(s, checkpoint: option)
    end
  end

  test "#1125 start: :head reads only the head and the row above it, also after a conflict", %{
    store: {_, opts} = s
  } do
    for first <- 1..5_000//8 do
      batch = Enum.map(first..min(first + 7, 5_000), &row/1)
      assert {:committed, _} = Memory.append(s, "writer", first - 1, batch, [])
    end

    counting = {Counting, Map.put(opts, :parent, self())}
    {:ok, writer} = start_writer(counting, start: :head)
    # Exactly one head read and one read above the head: no read or read_at
    # of records 1..5,000.
    assert store_calls() == [
             {:head, ["writer"]},
             {:capabilities, []},
             {:read, ["writer", 5_001, 2]}
           ]

    assert Writer.query(writer, & &1) == 0

    assert {:committed, 5_001} = Writer.append(writer, [{"added", 1, "event", "k1"}])
    assert [:append] = Enum.map(store_calls(), &elem(&1, 0))

    assert {:ok, %{sequence: 5_001, lookup_key: "k1"}} =
             Log.lookup(s, "writer", "k1", fold(), @limits)

    assert {:committed, 5_002} = Memory.append(s, "writer", 5_001, [row(5_002)], [])
    assert {:conflict, 5_002} = Writer.append(writer, [{"added", 1, "event"}])
    # The conflict re-reads the head once, and the row above it, nothing else.
    assert [{:append, _} | rest] = store_calls()
    assert rest == [{:head, ["writer"]}, {:capabilities, []}, {:read, ["writer", 5_003, 2]}]
    assert {:committed, 5_003} = Writer.append(writer, [{"added", 1, "event", "k2"}])

    assert {:rejected, :duplicate_lookup_key} =
             Writer.append(writer, [{"added", 1, "event", "k1"}])

    assert {:rejected, :invalid_lookup_key} =
             Writer.append(writer, [{"added", 1, "event", "k3"}, {"added", 1, "event", "k3"}])

    assert {:committed, 5_004} = Writer.append(writer, [{"added", 1, "event", "k3"}])
    assert %{cursor: {5_004, false, []}, seen: seen} = :sys.get_state(writer).replay
    assert seen == %{}
  end

  test "#1125 start: :head repairs a staged torn tail like a replaying start", %{store: s} do
    assert {:committed, 1} = Memory.append(s, "writer", 0, [row(1)], [])
    staged = row(2, <<9::128>>)
    Memory.fault(s, :append, :stage)
    assert {:indeterminate, _} = Memory.append(s, "writer", 1, [staged], [])
    {:ok, writer} = start_writer(s, start: :head)
    assert {:ok, %{revision: 1}} = Memory.head(s, "writer")
    assert {:conflict, _} = Memory.release(s, staged.nonce)
    assert {:committed, 2} = Writer.append(writer, [{"added", 1, "event"}])
    assert {:ok, stored, _} = Memory.read_at(s, "writer", 2)
    refute stored.nonce == staged.nonce
  end

  test "#1125 start: :head refuses a checkpoint option and an unknown start", %{store: s} do
    hook = %{
      fold_version: 1,
      decode: &{:ok, &1},
      recover: fn _, _, _, _, _ -> :unused end,
      take: fn _, _, _, _ -> :unused end
    }

    assert {:error, :invalid_start} = start_writer(s, start: :head, checkpoint: hook)
    assert {:error, :invalid_start} = start_writer(s, start: :tail)
    assert {:ok, _} = start_writer(s, start: :replay)
  end

  test "#1125 a keyed append to a Store without lookup/3 is refused and writes nothing", %{
    store: {_, opts} = s
  } do
    {:ok, writer} = start_writer({Keyless, opts})

    assert Writer.append(writer, [{"added", 1, "event", "k1"}]) ==
             {:rejected, :lookup_unsupported}

    assert {:ok, %{revision: 0}} = Memory.head(s, "writer")
    assert {:committed, 1} = Writer.append(writer, [{"added", 1, "event"}])

    {:ok, keyed} = start_writer(s, stream: "writer")
    assert {:committed, 2} = Writer.append(keyed, [{"added", 1, "event", "k1"}])
  end

  for {n, label} <- [{1, "one record"}, {3, "three records"}] do
    test "#1125 start: :head is consistent when #{label} commit between its head and tail reads",
         %{store: {_, opts} = s} do
      assert {:committed, 2} = Memory.append(s, "writer", 0, [row(1), row(2)], [])
      {:ok, agent} = Agent.start_link(fn -> unquote(n) end)
      store = {Interleaving, Map.put(opts, :agent, agent)}
      {:ok, writer} = start_writer(store, start: :head)
      assert %{cursor: {cursor, false, []}} = :sys.get_state(writer).replay
      assert cursor == 2 + unquote(n)
      assert {:committed, next} = Writer.append(writer, [{"added", 1, "event", "k1"}])
      assert next == cursor + 1

      # And the same interleaving on the conflict path.
      assert {:committed, _} = Memory.append(s, "writer", next, [row(next + 1)], [])
      Agent.update(agent, fn _ -> unquote(n) end)
      assert {:conflict, _} = Writer.append(writer, [{"added", 1, "event"}])
      assert Process.alive?(writer)
      assert %{cursor: {after_conflict, false, []}} = :sys.get_state(writer).replay
      assert after_conflict == next + 1 + unquote(n)
      assert {:committed, _} = Writer.append(writer, [{"added", 1, "event"}])
    end
  end

  describe "#1125 start: :head re-read cap (16 re-reads after the first read above the head)" do
    setup %{store: {_, opts} = s} do
      assert {:committed, 2} = Memory.append(s, "writer", 0, [row(1), row(2)], [])
      {:ok, agent} = Agent.start_link(fn -> 0 end)
      %{interleaving: {Interleaving, Map.put(opts, :agent, agent)}, agent: agent}
    end

    test "the last allowed re-read succeeds", ctx do
      Agent.update(ctx.agent, fn _ -> {:each, 16} end)
      {:ok, writer} = start_writer(ctx.interleaving, start: :head)
      assert %{cursor: {18, false, []}} = :sys.get_state(writer).replay
      assert {:committed, 19} = Writer.append(writer, [{"added", 1, "event"}])
    end

    test "one more moving head stops the start with {:storage, :unavailable}", ctx do
      Agent.update(ctx.agent, fn _ -> {:each, 17} end)
      assert {:error, {:storage, :unavailable}} = start_writer(ctx.interleaving, start: :head)
    end

    test "one more moving head after a conflict stops the Writer", %{store: s} = ctx do
      {:ok, writer} = start_writer(ctx.interleaving, start: :head)
      ref = Process.monitor(writer)
      assert {:committed, 3} = Memory.append(s, "writer", 2, [row(3)], [])
      Agent.update(ctx.agent, fn _ -> {:each, 17} end)
      assert {:conflict, 3} = Writer.append(writer, [{"added", 1, "event"}])
      assert_receive {:DOWN, ^ref, :process, ^writer, {:shutdown, {:storage, :unavailable}}}
    end

    test "a read pruned past the head re-reads the head within the same budget", ctx do
      Agent.update(ctx.agent, fn _ -> {:pruned, 3} end)
      {:ok, writer} = start_writer(ctx.interleaving, start: :head)
      assert %{cursor: {5, false, []}} = :sys.get_state(writer).replay
      assert {:committed, 6} = Writer.append(writer, [{"added", 1, "event"}])
    end
  end

  test "ELZ-459 a checkpoint on a Writer without :checkpoint is refused and the Writer runs on",
       %{store: s} do
    {:ok, writer} = start_writer(s)
    assert {:committed, 1} = Writer.append(writer, [{"added", 1, "a"}])

    # The documented call, and the message that Elzoo.Checkpoint.take/4 sends.
    assert Writer.checkpoint(writer, "writer", 1, &Integer.to_string/1) ==
             {:rejected, :checkpoint_not_configured}

    # Also for another stream: :invalid_stream is a configured Writer's reply.
    assert Writer.checkpoint(writer, "other", 1, &Integer.to_string/1) ==
             {:rejected, :checkpoint_not_configured}

    assert GenServer.call(writer, {:checkpoint, "writer", 1, &Integer.to_string/1}) ==
             {:rejected, :checkpoint_not_configured}

    assert Process.alive?(writer)
    assert {:committed, 2} = Writer.append(writer, [{"added", 1, "b"}])
    assert {:ok, :none} = Memory.latest_checkpoint(s, "writer", 1)
  end

  test "ELZ-459 the largest fold version a checkpoint can hold starts a Writer", %{store: s} do
    hook = %{
      fold_version: 2_147_483_647,
      decode: &{:ok, &1},
      recover: fn store, stream, fold, _, _ ->
        {:ok, rows, head} = Log.read(store, stream, 1, 1_000)
        Log.replay(rows, head, fold)
      end,
      take: fn _, _, _, _ -> :unused end
    }

    assert {:ok, _} = start_writer(s, checkpoint: hook)
  end

  test "ELZ-459 a raw :snapshot call is not answered with the replay state", %{store: s} do
    {:ok, writer} = start_writer(s)
    assert {:committed, 1} = Writer.append(writer, [{"added", 1, "a"}])

    # No answer is promised for a call the Writer does not support; what must
    # not come back is its replay state, as the removed handler replied.
    reply =
      try do
        GenServer.call(writer, :snapshot, 1_000)
      catch
        :exit, reason -> {:exit, reason}
      end

    refute match?(%{model: _, cursor: _}, reply)
  end

  test "ELZ-459 the Writer has no snapshot/1 and no call into Elzoo.Checkpoint" do
    refute function_exported?(Writer, :snapshot, 1)
    assert function_exported?(Writer, :checkpoint, 4)

    {:ok, {_, chunks}} = :beam_lib.chunks(:code.which(Writer), [:imports])
    refute Enum.any?(chunks[:imports], &match?({Elzoo.Checkpoint, _, _}, &1))
  end
end
