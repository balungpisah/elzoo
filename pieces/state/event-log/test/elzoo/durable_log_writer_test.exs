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

  # Every read answers a full 1,000-row page one sequence further on, below a
  # far head, so a replay never reaches the end of the stream; reads are counted.
  defmodule EndlessStore do
    @moduledoc false
    @filler List.duplicate(:filler, 999)
    @head %{revision: 1_000_000_000, low_water: 0}
    def store(counter), do: {__MODULE__, %{counter: counter}}
    def capabilities(_), do: %{append_visibility: :atomic}
    def head(_, _), do: {:ok, @head}

    def read({_, %{counter: counter}}, _stream, from, 1_000) do
      :counters.add(counter, 1, 1)
      {:ok, [%{sequence: from} | @filler], @head}
    end
  end

  test "a replay that fills 10,000 full pages stops init with {:storage, :replay_too_long}" do
    counter = :counters.new(1, [])

    assert {:error, {:storage, :replay_too_long}} =
             start_writer(EndlessStore.store(counter), stream: "endless")

    assert :counters.get(counter, 1) == 10_000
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
    assert map_size(seen) == 1 and Map.has_key?(seen, 2)
    assert {:ok, [item]} = Memory.pending(s, "writer", 10)
    assert {item.sequence, item.position, item.idempotency_key} == {2, 1, "writer/2/1"}
  end

  test "a call timeout above the OTP timer limit is refused before anything is sent", %{store: s} do
    {:ok, writer} = start_writer(s)
    before = Memory.inspect_state(s)
    over = 4_294_967_296

    assert_raise FunctionClauseError, fn ->
      Writer.append(writer, [{"added", 1, "event"}], [], over)
    end

    assert_raise FunctionClauseError, fn -> Writer.query(writer, & &1, over) end

    assert_raise FunctionClauseError, fn ->
      Writer.checkpoint(writer, "writer", 1, &:erlang.term_to_binary/1, over)
    end

    # nothing reached the Writer or the Store, and no reply arrives late
    assert Memory.inspect_state(s) == before
    assert %{model: 0, cursor: {0, false, []}} = :sys.get_state(writer).replay
    refute_received _

    # the limit itself and :infinity are ordinary timeouts
    assert {:committed, 1} = Writer.append(writer, [{"added", 1, "event"}], [], over - 1)
    assert 1 = Writer.query(writer, & &1, :infinity)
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

  test "Wave 2: confirm/5 returns {:unknown, :mismatch} on mixed-nonce candidate ranges and :superseded only when all rows carry rival nonces",
       %{store: s} do
    own = <<11::128>>
    rival = <<22::128>>

    r1_own = %Record{
      stream: "mixed",
      sequence: 1,
      kind: "added",
      schema_version: 1,
      payload: "a",
      nonce: own
    }

    r1_own = %{r1_own | digest: Log.digest(r1_own)}

    r2_rival = %Record{
      stream: "mixed",
      sequence: 2,
      kind: "added",
      schema_version: 1,
      payload: "b",
      nonce: rival
    }

    r2_rival = %{r2_rival | digest: Log.digest(r2_rival)}

    r2_own = %{r2_rival | nonce: own}
    r2_own = %{r2_own | digest: Log.digest(r2_own)}

    assert {:committed, 1} = Memory.append(s, "mixed", 0, [r1_own], [])
    assert {:committed, 2} = Memory.append(s, "mixed", 1, [r2_rival], [])

    # Candidate range [1, 2] mixes caller's own nonce with rival nonce: fail closed as mismatch.
    assert {:unknown, :mismatch} = Log.confirm(s, "mixed", 0, own, [r1_own, r2_own])

    # Candidate range [2] has only rival nonces: :superseded.
    assert :superseded = Log.confirm(s, "mixed", 1, own, [r2_own])
  end
end

defmodule Elzoo.DurableLog.WriterHistoryTest do
  use ExUnit.Case, async: false

  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Codec, Memory, Record, Writer}

  @stream "history"
  @limits %{max_record_bytes: 64, max_batch_size: 8, max_checkpoint_bytes: 10_000}
  @core [:append_a, :append_b, :pause, :release]
  @events @core ++
            [
              :batch,
              :rollback,
              :lost_reply,
              :replace_a,
              :replace_b,
              :kill_after_commit,
              :duplicate,
              :wrong_receipt,
              :retain,
              :stage,
              :damage,
              {:race, :a},
              {:race, :b}
            ]
  @directed [
    [:pause, :append_b, :wrong_receipt, :release, :replace_a],
    [:pause, :rollback, :replace_a, :batch, :duplicate],
    [:batch, :kill_after_commit, :replace_a, :append_b],
    [:stage, :replace_a, :append_a],
    [:append_a, :damage, :replace_a],
    [:lost_reply, :replace_a, :batch, :retain],
    [{:race, :a}, {:race, :b}, :batch],
    [{:race, :b}, :duplicate, :retain],
    [:pause, :replace_a, :batch, :release, :retain]
  ]

  # Two live Writers can both reach this gate using the same sampled head.
  # The driver decides independently when each Store call and caller reply proceeds.
  defmodule Gate do
    for {op, arity} <- [head: 1, capabilities: 0, read: 3, read_at: 2, repair_torn_tail: 4] do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(op)({_, opts}, unquote_splicing(args)),
        do: apply(Memory, unquote(op), [{Memory, opts}, unquote_splicing(args)])
    end

    def append({_, opts}, stream, expected, rows, items) do
      send(opts.driver, {:at_store, self(), expected, rows})

      receive do
        :write -> :ok
      end

      result = Memory.append({Memory, opts}, stream, expected, rows, items)
      send(opts.driver, {:after_store, self(), result})

      receive do
        :reply -> result
      end
    end
  end

  @tag :writer_history
  @tag timeout: 120_000
  test "committed prefix, writer views and receipts agree after every scheduled event" do
    seed = System.get_env("ELZOO_WRITER_SEED", "605") |> String.to_integer()
    soak = System.get_env("ELZOO_WRITER_SOAK") == "1"
    {count, depth} = if soak, do: {160, 32}, else: {20, 10}
    :rand.seed(:exsss, {605, seed, 1})
    pairs = for a <- @events, b <- @events, do: [a, b]
    triples = for a <- @core, b <- @core, c <- @core, do: [a, b, c]
    # Damage and retention can terminate a stream. Keep them at the end of
    # long histories so the scheduled writes and races still do actual work.
    live = @events -- [:retain, :damage]

    random =
      for _ <- 1..count do
        Enum.map(1..(depth - 1), fn _ -> Enum.random(live) end) ++ [Enum.random(@events)]
      end

    histories = @directed ++ pairs ++ triples ++ random
    started = System.monotonic_time(:millisecond)

    Enum.each(histories, fn events ->
      case run_history(events) do
        :ok ->
          :ok

        {:error, key, prefix, _} ->
          minimal = shrink(prefix, key)
          {:error, ^key, _, detail} = run_history(minimal)
          path = Path.relative_to_cwd(__ENV__.file)

          flunk(
            "invariant=#{inspect(key)} seed=#{seed} minimal=#{inspect(minimal)}\n" <>
              "replay: ELZOO_WRITER_SEED=#{seed} ELZOO_WRITER_SOAK=#{if soak, do: 1, else: 0} mix test --only writer_history #{path}\n#{inspect(detail)}"
          )
      end
    end)

    IO.puts(
      "Writer histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} seed=#{seed} elapsed_ms=#{System.monotonic_time(:millisecond) - started}"
    )
  end

  defp shrink(trace, key) do
    shorter =
      trace
      |> Enum.with_index()
      |> Enum.find_value(fn {_, i} ->
        case run_history(List.delete_at(trace, i)) do
          {:error, ^key, prefix, _} -> {:found, prefix}
          _ -> nil
        end
      end)

    case shorter do
      nil -> trace
      {:found, prefix} -> shrink(prefix, key)
    end
  end

  # Isolating each history also isolates delayed EXIT and gate messages during shrinking.
  defp run_history(events) do
    parent = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)

        result =
          try do
            {:ok, memory} = Memory.start_link(fold: fold(), limits: @limits)
            Process.put(:history_store, Memory.store(memory))
            Process.put(:resources, [memory])
            Process.put(:nonces, %{})

            model = %{
              rows: [],
              views: %{a: nil, b: nil},
              low: 0,
              receipts: [],
              pending: nil,
              next: 1,
              damaged: false
            }

            model = model |> reopen(:a) |> reopen(:b)

            Enum.reduce_while(events, {:ok, model, []}, fn cmd, {:ok, model, prefix} ->
              history = [cmd | prefix]
              send(parent, {ref, :step, cmd})

              try do
                next = step(model, cmd)
                check(next)
                {:cont, {:ok, next, history}}
              rescue
                exception ->
                  {:halt,
                   {:error, {exception.__struct__, location(__STACKTRACE__)}, Enum.reverse(history),
                    diagnostic(Map.from_struct(exception))}}
              catch
                {:invariant, key, detail} ->
                  {:halt, {:error, key, Enum.reverse(history), diagnostic(detail)}}

                kind, value ->
                  {:halt,
                   {:error, {kind, location(__STACKTRACE__)}, Enum.reverse(history),
                    diagnostic(value)}}
              end
            end)
          after
            for child <- Process.get(:resources, []),
                Process.alive?(child),
                do: Process.exit(child, :kill)
          end

        send(parent, {ref, result})
      end)

    await_history(pid, monitor, ref, [])
  end

  defp await_history(pid, monitor, ref, prefix) do
    receive do
      {^ref, :step, cmd} ->
        await_history(pid, monitor, ref, [cmd | prefix])

      {^ref, {:ok, _, _}} ->
        Process.demonitor(monitor, [:flush])
        :ok

      {^ref, error} ->
        Process.demonitor(monitor, [:flush])
        error

      {:DOWN, ^monitor, :process, ^pid, why} ->
        {:error, :fixture, Enum.reverse(prefix), diagnostic(why)}
    after
      10_000 ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        {:error, :fixture_timeout, Enum.reverse(prefix), :timeout}
    end
  end

  # Match against the original bytes first; translate only the printed failure.
  defp diagnostic(term) do
    attempts = Map.new(Process.get(:nonces, %{}), fn {id, bytes} -> {bytes, {:attempt, id}} end)
    label_values(term, attempts)
  end

  defp label_values(term, attempts) when is_map(term) do
    Map.new(Map.to_list(term), fn
      {:nonce, bytes} when is_binary(bytes) ->
        {:nonce, Map.get(attempts, bytes, :unrecognized_nonce)}

      {key, value} ->
        {label_values(key, attempts), label_values(value, attempts)}
    end)
  end

  defp label_values(term, attempts) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.map(&label_values(&1, attempts)) |> List.to_tuple()

  defp label_values(term, attempts) when is_list(term),
    do: Enum.map(term, &label_values(&1, attempts))

  defp label_values(term, attempts) when is_binary(term), do: Map.get(attempts, term, term)
  defp label_values(term, _) when is_pid(term), do: :process
  defp label_values(term, _) when is_reference(term), do: :reference
  defp label_values(term, _), do: term

  defp location([{module, fun, _, metadata} | _]), do: {module, fun, metadata[:line]}
  defp eq(_key, x, x), do: :ok

  defp eq(key, expected, actual),
    do: throw({:invariant, key, %{expected: expected, actual: actual}})

  defp fold,
    do: %{
      initial: [],
      kinds: %{"added" => :state_bearing},
      versions: [1],
      destinations: [],
      reduce: fn xs, _, _, p -> xs ++ [p] end
    }

  defp store, do: Process.get(:history_store)
  defp pid(slot), do: Process.get({:writer, slot})
  defp remember(pid), do: Process.put(:resources, [pid | Process.get(:resources, [])])
  defp nonce(id), do: Map.fetch!(Process.get(:nonces), id)

  defp stop(slot) do
    if child = Process.delete({:writer, slot}) do
      monitor = Process.monitor(child)
      Process.exit(child, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^child, _} -> :ok
      after
        1_000 -> throw({:invariant, :stop_timeout, slot})
      end
    end
  end

  defp reopen(m, slot) do
    stop(slot)
    {_, opts} = store()

    result =
      Writer.start_link(
        store: {Gate, Map.put(opts, :driver, self())},
        stream: @stream,
        fold: fold(),
        limits: @limits
      )

    cond do
      m.damaged ->
        eq(:damaged_start, true, match?({:error, {:replay_damaged, _}}, result))
        put_in(m.views[slot], nil)

      m.low > 0 ->
        eq(:pruned_start, {:error, {:storage, {:pruned, m.low}}}, result)
        put_in(m.views[slot], nil)

      true ->
        {:ok, child} = result
        remember(child)
        Process.put({:writer, slot}, child)
        put_in(m.views[slot], payloads(m.rows))
    end
  end

  defp payloads(rows), do: Enum.map(rows, &elem(&1, 1))
  defp step(m, :replace_a), do: reopen(m, :a)
  defp step(m, :replace_b), do: reopen(m, :b)
  defp step(m, :duplicate), do: replay_probe(m)
  defp step(m, :wrong_receipt), do: wrong_receipt(m)
  defp step(m, :retain), do: retain(m)
  defp step(m, :damage), do: damage(m)
  defp step(m, :stage), do: stage(m)
  defp step(m, :release), do: settle_pending(m, :release)
  defp step(m, :rollback), do: settle_pending(m, :rollback)
  defp step(m, {:race, winner}), do: race(m, winner)

  defp step(m, cmd) do
    {slot, values, fault} =
      case cmd do
        :append_a -> {:a, ["same"], :normal}
        :append_b -> {:b, ["same"], :normal}
        :batch -> {:a, ["first", "second"], :normal}
        :pause -> {:a, ["same"], :pause}
        :lost_reply -> {:a, ["same"], :lost_reply}
        :kill_after_commit -> {:a, ["same"], :kill}
      end

    if m.views[slot] && not m.damaged && m.low == 0 && (fault != :pause || is_nil(m.pending)) do
      {request, m} = begin_write(m, slot, values)
      if fault == :pause, do: Memory.fault(store(), :append, {:pause, :delayed})
      if fault == :lost_reply, do: Memory.fault(store(), :append, :reply_loss)
      perform(m, request, fault)
    else
      m
    end
  end

  defp begin_write(m, slot, values) do
    child = pid(slot)
    parent = self()
    tag = make_ref()
    args = Enum.map(values, &{"added", 1, &1})

    caller =
      spawn_link(fn ->
        answer =
          try do
            Writer.append(child, args)
          catch
            :exit, _ -> :caller_exit
          end

        send(parent, {tag, answer})
      end)

    remember(caller)
    expected = length(m.views[slot])
    id = m.next

    receive do
      {:at_store, ^child, actual, rows} ->
        eq(:writer_expected, expected, actual)
        witness = hd(rows).nonce
        eq(:fresh_attempt, false, witness in Map.values(Process.get(:nonces)))

        eq(
          :request_rows,
          Enum.with_index(values, expected + 1),
          Enum.map(rows, &{&1.payload, &1.sequence})
        )

        eq(:one_nonce, [witness], Enum.uniq(Enum.map(rows, & &1.nonce)))
        Process.put(:nonces, Map.put(Process.get(:nonces), id, witness))
    after
      1000 -> throw({:invariant, :missing_store_call, slot})
    end

    r = %{slot: slot, id: id, expected: expected, values: values, tag: tag, child: child}
    {r, %{m | next: id + 1, receipts: [Map.take(r, [:id, :expected, :values]) | m.receipts]}}
  end

  defp perform(m, r, fault) do
    send(r.child, :write)

    finish_write(m, r, fault)
  end

  defp finish_write(m, r, fault) do
    actual =
      receive do
        {:after_store, child, result} when child == r.child -> result
      after
        1000 -> throw({:invariant, :store_timeout, r.slot})
      end

    fits = r.expected == length(m.rows)

    committed =
      if fits && fault != :pause, do: m.rows ++ Enum.map(r.values, &{r.id, &1}), else: m.rows

    normal = if fits, do: {:committed, length(committed)}, else: {:conflict, length(m.rows)}

    if fault in [:pause, :lost_reply] do
      eq(:uncertain_store, true, match?({:indeterminate, %{}}, actual))
    else
      expected =
        if fits, do: normal, else: {:conflict, %{expected: r.expected, observed: length(m.rows)}}

      eq(:store_cas, expected, actual)
    end

    # At this barrier a writer cannot reply or fold; fresh reads must already see the commit.
    check_head(committed, m.low)
    if fault == :kill, do: stop(r.slot), else: send(r.child, :reply)

    answer =
      receive do
        {tag, result} when tag == r.tag -> result
      after
        1000 -> throw({:invariant, :caller_reply_timeout, r.slot})
      end

    next = %{m | rows: committed}

    case fault do
      :kill ->
        eq(:killed_caller, :caller_exit, answer)
        put_in(next.views[r.slot], nil)

      f when f in [:pause, :lost_reply] ->
        eq(:indeterminate, true, match?({:indeterminate, %{}}, answer))
        {:indeterminate, info} = answer
        eq(:receipt_identity, {r.expected, nonce(r.id)}, {info.expected, info.nonce})
        monitor = Process.monitor(r.child)

        receive do
          {:DOWN, ^monitor, :process, _, _} -> :ok
        after
          1000 -> throw({:invariant, :indeterminate_owner_lived, r.slot})
        end

        Process.delete({:writer, r.slot})
        next = put_in(next.views[r.slot], nil)
        if f == :pause, do: %{next | pending: r}, else: next

      :normal ->
        eq(:caller_cas, normal, answer)
        put_in(next.views[r.slot], payloads(committed))
    end
  end

  defp race(m, winner) do
    if m.low == 0 and not m.damaged do
      m = m |> reopen(:a) |> reopen(:b)
      {a, m} = begin_write(m, :a, ["same"])
      {b, m} = begin_write(m, :b, ["same"])
      {first, second} = if winner == :a, do: {a, b}, else: {b, a}
      # Queue both real CAS calls before allowing Memory to process either.
      # The command records which request is first, so its schedule survives shrinking.
      {_, %{pid: memory}} = store()
      :ok = :sys.suspend(memory)

      try do
        for request <- [first, second] do
          send(request.child, :write)
          wait_for_append(memory, request.child, System.monotonic_time(:millisecond) + 1_000)
        end
      after
        :ok = :sys.resume(memory)
      end

      m |> finish_write(first, :normal) |> finish_write(second, :normal)
    else
      m
    end
  end

  defp wait_for_append(memory, writer, deadline) do
    {:messages, queue} = Process.info(memory, :messages)
    queued = Enum.any?(queue, &match?({:"$gen_call", {^writer, _}, {:operation, :append, _}}, &1))

    cond do
      queued ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        throw({:invariant, :cas_call_not_queued, :append})

      true ->
        Process.sleep(1)
        wait_for_append(memory, writer, deadline)
    end
  end

  defp settle_pending(%{pending: nil} = m, _), do: m

  defp settle_pending(m, :rollback) do
    eq(:rollback, :ok, Memory.conformance_hook(store(), :rollback, [:delayed]))
    %{m | pending: nil}
  end

  defp settle_pending(m, :release) do
    r = m.pending

    if r.expected == length(m.rows) do
      rows = m.rows ++ Enum.map(r.values, &{r.id, &1})
      eq(:late_commit, {:committed, length(rows)}, Memory.release(store(), :delayed))
      %{m | rows: rows, pending: nil}
    else
      eq(
        :fenced_release,
        {:conflict, %{expected: r.expected, observed: length(m.rows)}},
        Memory.release(store(), :delayed)
      )

      %{m | pending: nil}
    end
  end

  defp record(seq, id, payload) do
    row = %Record{
      stream: @stream,
      sequence: seq,
      kind: "added",
      schema_version: 1,
      payload: payload,
      nonce: nonce(id)
    }

    %{row | digest: Log.digest(row)}
  end

  defp expected_records(m),
    do: m.rows |> Enum.with_index(1) |> Enum.map(fn {{id, p}, seq} -> record(seq, id, p) end)

  defp check_head(rows, low) do
    {:ok, head} = Memory.head(store(), @stream)
    eq(:atomic_head, {length(rows), low}, {head.revision, head.low_water})
  end

  defp check(m) do
    check_head(m.rows, m.low)
    {:ok, rows, _} = Memory.read(store(), @stream, m.low + 1, 256)
    expected = m |> expected_records() |> Enum.drop(m.low)

    if m.damaged do
      eq(
        :committed_damage,
        true,
        match?(%{cursor: {_, true, _}}, Log.replay(rows, length(m.rows), fold()))
      )
    else
      eq(:durable_rows, expected, rows)

      for {s, view} <- m.views,
          view != nil,
          do: eq(:writer_view, view, Writer.query(pid(s), &Function.identity/1))

      if m.low == 0 do
        {:ok, fresh} =
          Writer.start_link(store: store(), stream: @stream, fold: fold(), limits: @limits)

        try do
          eq(:fresh_fold, payloads(m.rows), Writer.query(fresh, &Function.identity/1))
        after
          GenServer.stop(fresh)
        end
      end

      for r <- m.receipts do
        wanted =
          Enum.with_index(r.values, r.expected + 1) |> Enum.map(fn {p, n} -> record(n, r.id, p) end)

        eq(
          :confirmation,
          confirm_expected(m, r),
          Log.confirm(store(), @stream, r.expected, nonce(r.id), wanted)
        )
      end
    end
  end

  defp confirm_expected(m, r) do
    cells =
      for seq <- (r.expected + 1)..(r.expected + length(r.values)),
          do: if(seq <= m.low, do: :pruned, else: Enum.at(m.rows, seq - 1, :absent))

    committed = Enum.reject(cells, &(&1 == :absent))

    cond do
      :pruned in cells ->
        {:unknown, {:pruned, m.low}}

      committed == [] ->
        {:unknown, :unfenced}

      Enum.all?(committed, fn {id, _} -> id != r.id end) ->
        :superseded

      :absent in cells ->
        {:unknown, :mismatch}

      cells == Enum.map(r.values, &{r.id, &1}) ->
        {:committed, r.expected + length(cells)}

      true ->
        {:unknown, :mismatch}
    end
  end

  defp wrong_receipt(m) do
    if not m.damaged && m.low == 0 do
      for r <- m.receipts,
          length(r.values) == 1,
          {other, p} <- Enum.slice(m.rows, r.expected, 1),
          other != r.id do
        actual = record(r.expected + 1, other, p)

        eq(
          :receipt_nonce,
          :superseded,
          Log.confirm(store(), @stream, r.expected, nonce(r.id), [actual])
        )
      end
    end

    m
  end

  defp replay_probe(m) do
    if m.rows != [] && m.low == 0 && not m.damaged do
      [first | _] = rows = expected_records(m)
      duplicated = Log.replay([first | rows], length(rows), fold())
      eq(:duplicate_once, payloads(m.rows), duplicated.model)
      eq(:duplicate_cursor, {length(rows), false, []}, duplicated.cursor)
      other = %{first | payload: "changed"}
      other = %{other | digest: Log.digest(other)}
      inconsistent = Log.replay([first, other | tl(rows)], length(rows), fold())

      eq(
        :conflicting_identity,
        true,
        match?({_, true, [{:corrupt, 1, :sequence_identity_mismatch} | _]}, inconsistent.cursor)
      )
    end

    m
  end

  defp retain(m) do
    n = length(m.rows)

    if n > m.low && not m.damaged && is_nil(m.pending) do
      last = List.last(expected_records(m))
      seen = %{last.sequence => last.digest}

      c = %{
        stream: @stream,
        sequence: n,
        fold_version: 1,
        model: "saved",
        cursor: {n, false, []},
        seen: seen,
        nonce: <<1::128>>
      }

      checkpoint = Map.put(c, :digest, Codec.hash(Codec.checkpoint_bytes(c)))
      eq(:retention_anchor, {:committed, n}, Memory.put_checkpoint(store(), checkpoint))
      eq(:retention, {:committed, n}, Memory.retain(store(), @stream, m.low, n, <<2::128>>))
      stop(:a)
      stop(:b)
      %{m | low: n, views: %{a: nil, b: nil}}
    else
      m
    end
  end

  defp damage(m) do
    if m.rows != [] && m.low == 0 && not m.damaged && is_nil(m.pending) do
      :ok = Memory.corrupt(store(), :records, {@stream, 1}, %{digest: <<0::256>>})
      %{m | damaged: true} |> reopen(:a) |> reopen(:b)
    else
      m
    end
  end

  defp stage(m) do
    if m.low == 0 && not m.damaged && is_nil(m.pending) do
      n = length(m.rows) + 1
      token = <<255::128>>

      r = %Record{
        stream: @stream,
        sequence: n,
        kind: "added",
        schema_version: 1,
        payload: "uncommitted",
        nonce: token
      }

      r = %{r | digest: Log.digest(r)}
      Memory.fault(store(), :append, :stage)

      eq(
        :staged_unknown,
        true,
        match?({:indeterminate, _}, Memory.append(store(), @stream, n - 1, [r], []))
      )

      {:ok, rows, head} = Log.read(store(), @stream, 1, 256)
      eq(:staged_torn, :torn, Log.replay(rows, head, fold()).tail)
      next = reopen(m, :a)
      eq(:repair_fences, true, match?({:conflict, _}, Memory.release(store(), token)))
      next
    else
      m
    end
  end
end
