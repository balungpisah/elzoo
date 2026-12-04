# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableUnitTest do
  use ExUnit.Case, async: false
  alias Elzoo.{Checkpoint, DurableUnit, Outbox}
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Codec, Memory, Record, Writer}

  # Instrumented fixtures deliberately do I/O to place crashes around the pure step.
  # No barrier or fault option is present in the production Unit.
  defmodule Operator do
    def step(state, {factor, add, emit}) do
      next = state * factor + add
      {:Transition, next, if(emit, do: {:some, next + 7}, else: :none)}
    end

    def observed(state, input) do
      %{observer: observer, block: block} = Agent.get(Probe, & &1)
      send(observer, {:transition, self(), state, input})
      if block, do: receive(do: (:continue -> :ok))

      case input do
        :raise -> raise "private payload"
        :throw -> throw(:private_payload)
        :exit -> exit(:private_payload)
        :bad -> {:Transition, state, :bad}
        :large_state -> {:Transition, String.duplicate("x", 600), :none}
        :large_output -> {:Transition, state, {:some, String.duplicate("x", 600)}}
        _ -> step(state, input)
      end
    end
  end

  defmodule BarrierStore do
    for {name, arity} <- [
          capabilities: 0,
          head: 1,
          read_at: 2,
          latest_checkpoint: 2,
          read_checkpoint: 3,
          pending: 2,
          read_ack: 1,
          read_maintenance: 2,
          retain: 4,
          ack: 2,
          repair_torn_tail: 4
        ] do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)({__MODULE__, opts}, unquote_splicing(args)),
        do: apply(Memory, unquote(name), [{Memory, opts}, unquote_splicing(args)])
    end

    def put_checkpoint({__MODULE__, opts}, checkpoint) do
      send(Agent.get(Probe, & &1.observer), {:checkpoint, checkpoint})
      Memory.put_checkpoint({Memory, opts}, checkpoint)
    end

    def read({__MODULE__, opts}, stream, from, limit) do
      %{observer: observer} = probe = Agent.get(Probe, & &1)

      if Map.get(probe, :read_block) do
        send(observer, {:read, self()})
        receive do: (:continue -> :ok)
      end

      Memory.read({Memory, opts}, stream, from, limit)
    end

    def append({__MODULE__, opts}, stream, expected, records, items) do
      %{observer: observer, append: actions} = Agent.get(Probe, & &1)
      send(observer, {:append, self(), expected, records, items})

      case Map.get(actions, expected) do
        :block ->
          receive do: (:continue -> Memory.append({Memory, opts}, stream, expected, records, items))

        {:reject, reason} ->
          {:rejected, reason}

        _ ->
          Memory.append({Memory, opts}, stream, expected, records, items)
      end
    end
  end

  setup do
    Process.flag(:trap_exit, true)
    observer = self()

    start_supervised!(%{
      id: Probe,
      start:
        {Agent, :start_link,
         [fn -> %{observer: observer, block: false, append: %{}} end, [name: Probe]]}
    })

    opts = [
      operator: {Operator, :observed, 2},
      retention_count: 2,
      max_record_bytes: 512,
      max_checkpoint_bytes: 100_000,
      stream: "unit",
      offer: fn %Outbox.Item{} = item ->
        send(observer, {:offer, item})
        :ok
      end
    ]

    memory =
      start_supervised!({Memory, fold: DurableUnit.fold(opts), limits: DurableUnit.limits(opts)})

    raw = Memory.store(memory)
    store = {BarrierStore, elem(raw, 1)}
    %{opts: Keyword.put(opts, :store, store), store: store, raw: raw}
  end

  defp start(opts) do
    {:ok, unit} = DurableUnit.start_link(opts)
    Process.unlink(unit)

    # Bounded cleanup, arranged before any assertion: a Unit blocked in a held
    # Writer call cannot serve GenServer.stop/1, so it is killed after 1 s.
    on_exit(fn ->
      if Process.alive?(unit) do
        try do
          GenServer.stop(unit, :normal, 1_000)
        catch
          :exit, _ -> Process.exit(unit, :kill)
        end
      end
    end)

    unit
  end

  # Recovery runs in the started Unit: start_link/1 returns {:ok, pid}, and a recovery failure is
  # the Unit's exit, seen here through the link (the test process traps exits).
  defp recovery_exit(opts) do
    assert {:ok, unit} = DurableUnit.start_link(opts)
    assert_receive {:EXIT, ^unit, reason}, 30_000
    reason
  end

  defp killed(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  defp down(pid, reason) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, actual}
    assert actual in [reason, :noproc]
  end

  defp rows(store, stream \\ "unit") do
    {:ok, rows, _} = Log.read(store, stream, 1, 1_000)
    rows
  end

  defp contents(store), do: Enum.map(rows(store), &{&1.kind, &1.schema_version, decode(&1.payload)})
  defp encode(term), do: :erlang.term_to_binary({1, term}, [:deterministic, {:minor_version, 2}])
  defp decode(bytes), do: elem(:erlang.binary_to_term(bytes, [:safe]), 1)
  defp probe(changes), do: Agent.update(Probe, &Map.merge(&1, changes))

  defp call_step(unit, id, input) do
    observer = self()

    spawn(fn ->
      result =
        try do
          DurableUnit.step(unit, id, input)
        catch
          :exit, _ -> :uncertain
        end

      send(observer, {:reply, result})
    end)
  end

  test "#1125 the Unit starts its Writer with the explicit checkpoint hook", ctx do
    unit = start(ctx.opts)
    writer = :sys.get_state(unit).writer
    hook = :sys.get_state(writer).checkpoint
    assert hook.fold_version == 1
    assert hook.recover == (&Checkpoint.recover/5)
    assert hook.take == (&Checkpoint.take/4)
  end

  # Queue a state change in the Writer that makes its next query raise (no
  # model), behind whatever it is doing now, then let it continue.
  defp fail_next_query(writer) do
    spawn(fn -> :sys.replace_state(writer, &%{&1 | replay: Map.delete(&1.replay, :model)}) end)
    wait_queued(writer)
    send(writer, :continue)
  end

  defp wait_queued(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n > 0 -> :ok
      _ -> wait_queued(pid)
    end
  end

  test "#1125 a failed model query at start is a recovery failure", ctx do
    probe(%{read_block: true})

    starter =
      Task.async(fn ->
        Process.flag(:trap_exit, true)
        {:ok, unit} = DurableUnit.start_link(ctx.opts)
        receive do: ({:EXIT, ^unit, reason} -> reason)
      end)

    assert_receive {:read, writer}
    probe(%{read_block: false})
    fail_next_query(writer)
    assert {:shutdown, :durable_unit_recovery_failed} = Task.await(starter)
  end

  test "#1125 a failed model query after an append is indeterminate", ctx do
    probe(%{append: %{0 => :block}})
    unit = start(ctx.opts)
    ref = Process.monitor(unit)
    call_step(unit, "A", {3, 5, "QUERY"})
    assert_receive {:append, writer, 0, [%{stream: "unit"}], []}
    fail_next_query(writer)
    assert_receive {:reply, {:indeterminate, :storage_unknown}}
    assert_receive {:DOWN, ^ref, :process, ^unit, {:shutdown, :durable_unit_indeterminate}}
  end

  # ELZ-501: the input append of each Unit below is held at the barrier
  # (BarrierStore, expected revision 0) until the test sends :continue.
  defp hold_input_appends, do: probe(%{append: %{0 => :block}})

  defp held_writer(stream) do
    assert_receive {:append, writer, 0, [%{stream: ^stream}], []}, 5_000
    writer
  end

  # A Unit busy with a step whose input append is held at the barrier (a
  # positively established hold, :infinity bound), so a call to it can only
  # end by the caller's own limit.
  defp busy(unit, stream) do
    task = Task.async(fn -> DurableUnit.step(unit, "H", {3, 5, false}, :infinity) end)
    {task, held_writer(stream)}
  end

  # Release the held append, check the held step applied, then end the Unit
  # and join it, so whatever a queued call does cannot outlive the test.
  defp release(unit, {task, writer}) do
    send(writer, :continue)
    assert Task.await(task, :infinity) == {:ok, :applied}
    ref = Process.monitor(unit)
    Process.exit(unit, :kill)
    assert_receive {:DOWN, ^ref, :process, ^unit, _}, 30_000
  end

  # Wait until a call from `caller` is in the Unit's mailbox; a call that
  # never arrives fails the test after 30 s instead of hanging it.
  defp queued(unit, caller, request, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 30_000
    {:messages, messages} = Process.info(unit, :messages)

    cond do
      Enum.any?(messages, &match?({:"$gen_call", {^caller, _}, ^request}, &1)) -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("#{inspect(request)} never queued")
      true -> queued(unit, caller, request, deadline)
    end
  end

  test "ELZ-501 step_waits_past_default", ctx do
    hold_input_appends()
    input = {3, 5, false}

    # (a) a 100 ms limit ends the caller's call at 100 ms: the Unit is busy
    # with a held step, so it cannot reply first.
    unit_a = start(Keyword.put(ctx.opts, :stream, "limit-a"))
    held_a = busy(unit_a, "limit-a")

    assert {:timeout, {GenServer, :call, [_, {:step, "A", _, 100}, 100]}} =
             catch_exit(DurableUnit.step(unit_a, "A", input, 100))

    release(unit_a, held_a)

    # (b) :infinity waits past the 5,000 ms default for the held append
    unit_b = start(Keyword.put(ctx.opts, :stream, "limit-b"))
    task = Task.async(fn -> DurableUnit.step(unit_b, "B", input, :infinity) end)
    writer_b = held_writer("limit-b")
    assert Task.yield(task, 5_100) == nil
    send(writer_b, :continue)
    assert Task.await(task, :infinity) == {:ok, :applied}
    assert Process.alive?(unit_b)

    # (c) step/3 under the same hold ends as today: the caller's call ends at
    # the 5,000 ms default, the Unit busy as in (a).
    unit_c = start(Keyword.put(ctx.opts, :stream, "limit-c"))
    held_c = busy(unit_c, "limit-c")

    assert {:timeout, {GenServer, :call, [_, {:step, "C", _}, 5_000]}} =
             catch_exit(DurableUnit.step(unit_c, "C", input))

    release(unit_c, held_c)
  end

  test "ELZ-501 snapshot_waits_past_default", ctx do
    hold_input_appends()
    unit = start(Keyword.put(ctx.opts, :stream, "snapshot-limit"))
    before = DurableUnit.snapshot(unit)
    step = Task.async(fn -> DurableUnit.step(unit, "S", {3, 5, false}, :infinity) end)
    writer = held_writer("snapshot-limit")

    assert {:timeout, {GenServer, :call, [_, :snapshot, 100]}} =
             catch_exit(DurableUnit.snapshot(unit, 100))

    # The 5,100 ms wait starts only once this snapshot call is queued in the
    # Unit while the append is still held.
    snapshot = Task.async(fn -> DurableUnit.snapshot(unit, :infinity) end)
    queued(unit, snapshot.pid, :snapshot)
    assert Task.yield(snapshot, 5_100) == nil
    send(writer, :continue)
    assert Task.await(step, :infinity) == {:ok, :applied}
    after_step = Task.await(snapshot, :infinity)
    assert after_step != before
    assert after_step == DurableUnit.snapshot(unit)
  end

  # The limit each Writer call of the Unit receives, observed as the last
  # argument of the traced calls to Writer.append/4 and Writer.query/3 in the
  # Unit process (what was passed, not how long anything took).
  defp writer_limits(unit, fun) do
    :erlang.trace_pattern({Writer, :append, 4}, true, [:local])
    :erlang.trace_pattern({Writer, :query, 3}, true, [:local])
    :erlang.trace(unit, true, [:call, {:tracer, self()}])

    try do
      fun.()
    after
      :erlang.trace(unit, false, [:call])
      :erlang.trace_pattern({Writer, :append, 4}, false, [:local])
      :erlang.trace_pattern({Writer, :query, 3}, false, [:local])
    end

    # Every trace message the Unit generated is in this mailbox once the
    # delivered marker arrives; only then is the mailbox drained.
    marker = :erlang.trace_delivered(unit)
    assert_receive {:trace_delivered, ^unit, ^marker}, 30_000
    traced([])
  end

  defp traced(acc) do
    receive do
      {:trace, _, :call, {Writer, f, args}} when f in [:append, :query] ->
        traced([{f, List.last(args)} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "ELZ-501 every Writer call of a step gets that step's limit", ctx do
    unit = start(ctx.opts)
    each = fn limit -> [{:append, limit}, {:query, limit}, {:append, limit}, {:query, limit}] end

    # step/4: the input append, its model read, the result append and its
    # model read all receive the caller's limit.
    assert writer_limits(unit, fn ->
             assert {:ok, :applied} = DurableUnit.step(unit, "L1", {3, 5, false}, 7_777)
           end) == each.(7_777)

    # A limit below the 5,000 ms default is passed as given, not raised to it.
    assert writer_limits(unit, fn ->
             assert {:ok, :applied} = DurableUnit.step(unit, "L0", {3, 5, false}, 1_234)
           end) == each.(1_234)

    assert writer_limits(unit, fn ->
             assert {:ok, :applied} = DurableUnit.step(unit, "L2", {3, 5, false}, :infinity)
           end) == each.(:infinity)

    # step/3 and the info form keep 5,000 ms for every call.
    assert writer_limits(unit, fn ->
             assert {:ok, :applied} = DurableUnit.step(unit, "L3", {3, 5, false})
           end) == each.(5_000)

    assert writer_limits(unit, fn ->
             send(unit, {:durable_unit_input, "L4", {3, 5, false}})
             _ = DurableUnit.snapshot(unit)
           end) == each.(5_000)
  end

  test "ELZ-501 a limit of 0 passes the guard and bounds the call", ctx do
    hold_input_appends()
    unit = start(Keyword.put(ctx.opts, :stream, "zero-limit"))
    held = busy(unit, "zero-limit")

    # The Unit is busy with the held step, so a 0 ms call times out (an event,
    # not a measured time) instead of being refused by the guard.
    assert {:timeout, {GenServer, :call, [_, :snapshot, 0]}} =
             catch_exit(DurableUnit.snapshot(unit, 0))

    assert {:timeout, {GenServer, :call, [_, {:step, "Z", _, 0}, 0]}} =
             catch_exit(DurableUnit.step(unit, "Z", {3, 5, false}, 0))

    release(unit, held)
  end

  test "ELZ-501 a finite limit other than the default reaches GenServer.call unchanged", ctx do
    hold_input_appends()
    unit = start(Keyword.put(ctx.opts, :stream, "finite-limit"))
    held = busy(unit, "finite-limit")

    # The exit names the limit GenServer.call/3 was given, and the step
    # request carries the same value to the Unit.
    assert {:timeout, {GenServer, :call, [_, :snapshot, 250]}} =
             catch_exit(DurableUnit.snapshot(unit, 250))

    assert {:timeout, {GenServer, :call, [_, {:step, "F", _, 250}, 250]}} =
             catch_exit(DurableUnit.step(unit, "F", {3, 5, false}, 250))

    release(unit, held)
  end

  test "ELZ-501 invalid_timeout", ctx do
    unit = start(ctx.opts)
    assert {:ok, :applied} = DurableUnit.step(unit, "I", {3, 5, false}, 1_000)
    before = DurableUnit.snapshot(unit, 1_000)
    rows_before = rows(ctx.store)

    # The refusal is this module's guard, not OTP's: the error names
    # DurableUnit.step/4 and DurableUnit.snapshot/2.
    for limit <- [-1, 1.5, :forever, nil, "100"] do
      e =
        assert_raise FunctionClauseError, fn ->
          DurableUnit.step(unit, "J", {3, 5, false}, limit)
        end

      assert {e.module, e.function, e.arity} == {DurableUnit, :step, 4}
      e = assert_raise FunctionClauseError, fn -> DurableUnit.snapshot(unit, limit) end
      assert {e.module, e.function, e.arity} == {DurableUnit, :snapshot, 2}
    end

    assert {:message_queue_len, 0} = Process.info(unit, :message_queue_len)
    assert DurableUnit.snapshot(unit) == before
    assert rows(ctx.store) == rows_before
  end

  test "DU1 both intake forms, validation and inclusive input bound inspect committed rows", ctx do
    opts = Keyword.put(ctx.opts, :name, __MODULE__)
    unit = start(opts)
    assert DurableUnit.child_spec(opts).restart == :transient
    assert {:ok, :applied} = DurableUnit.step(__MODULE__, "A", {3, 5, true})
    send(unit, {:durable_unit_input, "B", {2, -4, false}})
    assert DurableUnit.snapshot(unit) == 18

    assert contents(ctx.store) == [
             {"input", 1, {"A", {3, 5, true}}},
             {"result", 1, {"A", 11}},
             {"input", 1, {"B", {2, -4, false}}},
             {"result", 1, {"B", 18}}
           ]

    assert {:ok, [item]} = Outbox.pending(ctx.store, "unit", 64)
    assert decode(item.payload) == 18
    assert_receive {:offer, %{sequence: 2}}
    assert_receive {:offer, %{sequence: 2}}
    assert_receive {:transition, ^unit, 2, {3, 5, true}}
    assert_receive {:transition, ^unit, 11, {2, -4, false}}
    before = Memory.inspect_state(ctx.raw)

    for id <- ["", <<0>>, <<255>>, String.duplicate("i", 161), :not_binary] do
      assert {:error, :invalid_input} = DurableUnit.step(unit, id, {9, 1, true})
      send(unit, {:durable_unit_input, id, {9, 1, true}})
    end

    assert {:error, :input_too_large} = DurableUnit.step(unit, "big", String.duplicate("x", 512))
    send(unit, {:durable_unit_input, "big", String.duplicate("x", 512)})
    assert {:ok, :duplicate} = DurableUnit.step(unit, "A", {3, 5, true})
    assert {:error, :input_id_conflict} = DurableUnit.step(unit, "A", {3, 6, true})
    send(unit, {:durable_unit_input, "A", {3, 6, true}})
    assert DurableUnit.snapshot(unit) == 18
    assert Memory.inspect_state(ctx.raw) == before
    refute_receive {:transition, ^unit, _, _}
    refute_receive {:offer, _}

    # Same asymmetric sequence with the intake forms reversed.
    other = start(Keyword.merge(ctx.opts, stream: "other"))
    send(other, {:durable_unit_input, "A", {3, 5, true}})
    assert {:ok, :applied} = DurableUnit.step(other, "B", {2, -4, false})
    assert DurableUnit.snapshot(other) == 18
    {:ok, other_rows, _} = Log.read(ctx.store, "other", 1, 10)

    assert Enum.map(other_rows, &{&1.kind, decode(&1.payload)}) ==
             Enum.map(rows(ctx.store), &{&1.kind, decode(&1.payload)})

    input = {1, 0, false}
    id = String.duplicate("é", 80)
    bound = byte_size(encode({id, input}))
    exact = start(Keyword.merge(ctx.opts, stream: "exact", max_record_bytes: bound))
    assert {:ok, :applied} = DurableUnit.step(exact, id, input)
    small = start(Keyword.merge(ctx.opts, stream: "small", max_record_bytes: bound - 1))
    assert {:error, :input_too_large} = DurableUnit.step(small, id, input)
    assert {:ok, [], %{revision: 0}} = Log.read(ctx.store, "small", 1, 10)

    for change <- [
          [retention_count: 0],
          [max_record_bytes: -1],
          [max_checkpoint_bytes: 0],
          [stream: ""],
          [stream: <<0>>],
          [stream: String.duplicate("s", 201)],
          [offer: :not_function]
        ] do
      assert {:error, :invalid_options} = DurableUnit.start_link(Keyword.merge(ctx.opts, change))
    end
  end

  test "DU2 crash before input append gives no acknowledgement, record or evaluation", ctx do
    probe(%{append: %{0 => :block}})
    unit = start(ctx.opts)
    call_step(unit, "A", {3, 5, true})
    assert_receive {:append, writer, 0, _, []}
    assert rows(ctx.store) == []
    refute_receive {:transition, _, _, _}
    killed(unit)
    down(writer, :killed)
    assert_receive {:reply, :uncertain}
    probe(%{append: %{}})
    unit = start(ctx.opts)
    assert {:ok, :applied} = DurableUnit.step(unit, "A", {3, 5, true})
    assert DurableUnit.snapshot(unit) == 11
    assert length(rows(ctx.store)) == 2
    assert {:ok, :duplicate} = DurableUnit.step(unit, "A", {3, 5, true})
  end

  test "DU3 interrupted evaluation and result append retry unresolved input across restarts", ctx do
    probe(%{block: true})
    unit = start(ctx.opts)
    call_step(unit, "A", {3, 5, true})
    assert_receive {:transition, ^unit, 2, {3, 5, true}}
    assert contents(ctx.store) == [{"input", 1, {"A", {3, 5, true}}}]
    killed(unit)
    assert_receive {:reply, :uncertain}

    # Deliberate recovery is interrupted while evaluating the same unresolved input.
    parent = self()
    starter = spawn(fn -> send(parent, {:started, DurableUnit.start_link(ctx.opts)}) end)
    # start_link/1 returns before recovery, which then evaluates the input in the Unit.
    assert_receive {:started, {:ok, recovering}}
    assert_receive {:transition, ^recovering, 2, {3, 5, true}}
    killed(recovering)
    refute Process.alive?(starter)
    assert length(rows(ctx.store)) == 1

    probe(%{block: false, append: %{1 => :block}})
    spawn(fn -> send(parent, {:started, DurableUnit.start_link(ctx.opts)}) end)
    assert_receive {:transition, recovering, 2, {3, 5, true}}
    assert_receive {:append, writer, 1, _, [_]}
    killed(recovering)
    down(writer, :killed)
    assert length(rows(ctx.store)) == 1

    probe(%{append: %{}})
    unit = start(ctx.opts)
    assert_receive {:transition, ^unit, 2, {3, 5, true}}
    assert DurableUnit.snapshot(unit) == 11
    assert Enum.map(rows(ctx.store), & &1.kind) == ["input", "result"]
    assert {:ok, [_]} = Outbox.pending(ctx.store, "unit", 64)
    assert {:ok, :duplicate} = DurableUnit.step(unit, "A", {3, 5, true})
  end

  test "DU4 committed recovery, failed offers, stable keys, ack and caller-driven 64-item passes",
       ctx do
    observer = self()

    blocked_offer = fn %Outbox.Item{} = item ->
      send(observer, {:before_offer, self(), item})
      receive do: (:continue -> :ok)
    end

    unit = start(Keyword.put(ctx.opts, :offer, blocked_offer))
    call_step(unit, "A", {3, 5, true})
    assert_receive {:transition, ^unit, 2, _}
    assert_receive {:before_offer, ^unit, item}
    assert length(rows(ctx.store)) == 2
    killed(unit)
    assert_receive {:reply, :uncertain}
    unit = start(ctx.opts)
    assert DurableUnit.snapshot(unit) == 11
    refute_receive {:transition, ^unit, _, _}
    assert_receive {:offer, recovered}
    assert recovered.idempotency_key == item.idempotency_key
    assert {:ok, 1} = DurableUnit.offer_pending(unit)
    assert_receive {:offer, ^recovered}

    assert {:committed, 2} =
             Outbox.ack(ctx.store, item.idempotency_key, :crypto.strong_rand_bytes(16))

    assert {:ok, 0} = DurableUnit.offer_pending(unit)

    failures = [
      fn _ -> :not_ok end,
      fn _ -> raise "private" end,
      fn _ -> throw(:private) end,
      fn _ -> exit(:private) end
    ]

    for {fail, index} <- Enum.with_index(failures) do
      stream = "failed-#{index}"
      failing = start(Keyword.merge(ctx.opts, stream: stream, offer: fail))
      assert {:ok, :applied} = DurableUnit.step(failing, "A", {3, 5, true})
      assert DurableUnit.snapshot(failing) == 11
      assert {:error, :offer_unavailable} = DurableUnit.offer_pending(failing)
      assert {:ok, [_]} = Outbox.pending(ctx.store, stream, 64)
      GenServer.stop(failing)
    end

    Memory.fault(ctx.raw, :pending, :unavailable)
    assert {:error, :offer_unavailable} = DurableUnit.offer_pending(unit)

    # No output is acknowledged implicitly; the first 64 remain the first page.
    bulk = start(Keyword.merge(ctx.opts, stream: "bulk", offer: fn _ -> :ok end))
    for i <- 1..65, do: assert({:ok, :applied} = DurableUnit.step(bulk, "#{i}", {1, 1, true}))
    assert {:ok, 64} = DurableUnit.offer_pending(bulk)
    {:ok, first} = Outbox.pending(ctx.store, "bulk", 64)
    assert length(first) == 64

    for pending <- first do
      assert {:committed, _} =
               Outbox.ack(ctx.store, pending.idempotency_key, :crypto.strong_rand_bytes(16))
    end

    assert {:ok, 1} = DurableUnit.offer_pending(bulk)
    assert {:ok, [last]} = Outbox.pending(ctx.store, "bulk", 64)
    assert decode(last.payload) == 74

    assert {:committed, _} =
             Outbox.ack(ctx.store, last.idempotency_key, :crypto.strong_rand_bytes(16))

    assert {:ok, 0} = DurableUnit.offer_pending(bulk)
  end

  test "DU5 checkpoint fault reconciliation, version fallback, pruning and full witness limits",
       ctx do
    for fault <- [:rollback, :reply_loss, {:pause, :checkpoint}] do
      stream = inspect(fault)
      opts = Keyword.put(ctx.opts, :stream, stream)
      unit = start(opts)
      assert {:ok, :applied} = DurableUnit.step(unit, "A", {3, 5, false})
      Memory.fault(ctx.raw, :put_checkpoint, fault)
      assert {:indeterminate, receipt} = DurableUnit.checkpoint(unit)
      assert_receive {:checkpoint, %{stream: ^stream} = attempted}
      assert attempted.nonce == receipt.nonce
      assert receipt.operation == :put_checkpoint

      assert Map.keys(receipt) |> Enum.sort() ==
               Enum.sort([:operation, :stream, :expected, :target, :nonce, :digest, :cause])

      down(unit, {:shutdown, :durable_unit_indeterminate})

      if fault == {:pause, :checkpoint},
        do: assert({:committed, 2} = Memory.release(ctx.raw, :checkpoint))

      {:ok, checkpoint} = Memory.latest_checkpoint(ctx.raw, stream, 1)

      if fault == :rollback do
        assert checkpoint == :none
        assert {:unknown, :unfenced} = Log.confirm_checkpoint(ctx.store, attempted)
        # Absence proves nothing. The caller deliberately supersedes with a fresh-nonce CAS.
        replay =
          Checkpoint.recover(ctx.store, stream, DurableUnit.fold(opts), 1, &{:ok, decode(&1)})

        assert {:committed, 2} =
                 Checkpoint.take(
                   {ctx.store, replay, DurableUnit.limits(opts)},
                   stream,
                   1,
                   &encode/1
                 )

        assert :superseded = Log.confirm_checkpoint(ctx.store, attempted)
      else
        assert checkpoint == attempted
        assert {:committed, 2} = Log.confirm_checkpoint(ctx.store, checkpoint)
      end

      reopened = start(opts)
      assert DurableUnit.snapshot(reopened) == 11
      assert {:ok, :duplicate} = DurableUnit.step(reopened, "A", {3, 5, false})
    end

    unit = start(ctx.opts)
    assert {:ok, :applied} = DurableUnit.step(unit, "A", {3, 5, false})
    assert {:committed, 2} = DurableUnit.checkpoint(unit)
    {:ok, checkpoint} = Memory.latest_checkpoint(ctx.raw, "unit", 1)
    GenServer.stop(unit)
    incompatible = %{checkpoint | fold_version: 2}
    incompatible = %{incompatible | digest: Codec.hash(Checkpoint.canonical_bytes(incompatible))}
    assert {:committed, 2} = Memory.put_checkpoint(ctx.raw, incompatible)
    Memory.corrupt(ctx.raw, :checkpoints, {"unit", 2, 1}, %{digest: <<0::256>>})
    replayed = start(ctx.opts)
    assert DurableUnit.snapshot(replayed) == 11
    refute_receive {:transition, ^replayed, _, _}
    GenServer.stop(replayed)
    # A valid v2 anchor permits pruning, but is not a usable v1 recovery anchor.
    assert {:committed, 2} = Memory.retain(ctx.raw, "unit", 0, 2, :crypto.strong_rand_bytes(16))
    assert {:shutdown, :durable_unit_recovery_failed} = recovery_exit(ctx.opts)

    small_opts = Keyword.merge(ctx.opts, stream: "bounded", max_checkpoint_bytes: 250)
    small = start(small_opts)
    for i <- 1..6, do: assert({:ok, :applied} = DurableUnit.step(small, "#{i}", {1, i, false}))
    assert {:rejected, :checkpoint_too_large} = DurableUnit.checkpoint(small)
    assert {:ok, :none} = Memory.latest_checkpoint(ctx.raw, "bounded", 1)
    {:ok, log, head} = Log.read(ctx.store, "bounded", 1, 100)
    replay = Log.replay(log, head, DurableUnit.fold(small_opts))
    assert map_size(replay.seen) == 12
    assert length(replay.model.completed) == 2
    GenServer.stop(small)
    recovered = start(small_opts)
    assert DurableUnit.snapshot(recovered) == 23
    assert {:rejected, :checkpoint_too_large} = DurableUnit.checkpoint(recovered)
  end

  test "DU6 FIFO retention boundary survives checkpoint/restart and never evicts unresolved input",
       ctx do
    for checkpoint? <- [false, true] do
      opts = Keyword.put(ctx.opts, :stream, "retention-#{checkpoint?}")
      unit = start(opts)
      assert {:ok, :applied} = DurableUnit.step(unit, "A", {3, 5, false})
      assert {:ok, :applied} = DurableUnit.step(unit, "B", {2, -4, false})
      assert {:ok, :duplicate} = DurableUnit.step(unit, "A", {3, 5, false})
      if checkpoint?, do: assert({:committed, 4} = DurableUnit.checkpoint(unit))
      GenServer.stop(unit)
      unit = start(opts)
      assert {:ok, :applied} = DurableUnit.step(unit, "C", {1, 7, false})

      if checkpoint? do
        assert {:committed, 6} = DurableUnit.checkpoint(unit)
        assert {:ok, checkpoint} = Memory.latest_checkpoint(ctx.raw, "retention-true", 1)
        assert map_size(checkpoint.seen) == 6
        assert length(decode(checkpoint.model).completed) == 2
      end

      GenServer.stop(unit)
      unit = start(opts)
      assert {:ok, :duplicate} = DurableUnit.step(unit, "B", {2, -4, false})
      assert {:ok, :applied} = DurableUnit.step(unit, "A", {3, 5, false})
      assert DurableUnit.snapshot(unit) == 80
      {:ok, log, _} = Log.read(ctx.store, Keyword.fetch!(opts, :stream), 1, 100)
      assert length(log) == 8
    end

    unit = start(ctx.opts)
    assert {:ok, :applied} = DurableUnit.step(unit, "A", {3, 5, false})
    assert {:ok, :applied} = DurableUnit.step(unit, "B", {2, -4, false})
    probe(%{block: true})
    call_step(unit, "C", {1, 7, false})
    assert_receive {:transition, ^unit, 18, {1, 7, false}}
    killed(unit)
    assert_receive {:reply, :uncertain}
    {:ok, log, head} = Log.read(ctx.store, "unit", 1, 100)
    replay = Log.replay(log, head, DurableUnit.fold(ctx.opts))
    assert replay.model.pending == {"C", {1, 7, false}}
    assert Enum.map(replay.model.completed, &elem(&1, 0)) == ["A", "B"]

    assert {:committed, 5} =
             Checkpoint.take(
               {ctx.store, replay, DurableUnit.limits(ctx.opts)},
               "unit",
               1,
               &encode/1
             )

    probe(%{block: false})
    recovered = start(ctx.opts)
    assert DurableUnit.snapshot(recovered) == 25
    assert {:ok, :duplicate} = DurableUnit.step(recovered, "C", {1, 7, false})
  end

  test "DU7 losing input/result Writers stop with exact conflict and no losing result or offer",
       ctx do
    winner = start(ctx.opts)
    loser = start(ctx.opts)
    # Both have recovered (recovery runs after start_link/1 returns) before the winner steps; a
    # loser still recovering would instead finish the winner's pending input itself (the test
    # below).
    assert DurableUnit.snapshot(loser) == DurableUnit.snapshot(winner)
    assert {:ok, :applied} = DurableUnit.step(winner, "A", {3, 5, true})
    ref = Process.monitor(loser)
    assert {:error, :durable_unit_conflict} = DurableUnit.step(loser, "losing", {9, 9, true})
    assert_receive {:DOWN, ^ref, :process, ^loser, {:shutdown, :durable_unit_conflict}}
    refute_receive {:transition, ^loser, _, _}
    assert DurableUnit.snapshot(winner) == 11

    probe(%{block: true})
    call_step(winner, "B", {2, -4, true})
    assert_receive {:transition, ^winner, 11, {2, -4, true}}
    # The second Writer finishes the same input first, using the ready CAS unchanged.
    {:ok, contender} =
      Writer.start_link(
        store: ctx.store,
        stream: "unit",
        fold: DurableUnit.fold(ctx.opts),
        limits: DurableUnit.limits(ctx.opts)
      )

    assert {:committed, 4} =
             Writer.append(contender, [{"result", 1, encode({"B", 99})}], [{"outputs", encode(106)}])

    ref = Process.monitor(winner)
    send(winner, :continue)
    assert_receive {:reply, {:error, :durable_unit_conflict}}
    assert_receive {:DOWN, ^ref, :process, ^winner, {:shutdown, :durable_unit_conflict}}
    assert List.last(contents(ctx.store)) == {"result", 1, {"B", 99}}
    assert {:ok, items} = Outbox.pending(ctx.store, "unit", 64)
    assert Enum.map(items, &decode(&1.payload)) == [18, 106]
    refute_receive {:offer, %{sequence: 4}}
    GenServer.stop(contender)
    probe(%{block: false})
    recovered = start(ctx.opts)
    assert DurableUnit.snapshot(recovered) == 99
    refute_receive {:transition, ^recovered, _, _}
  end

  test "a recovery that finishes another Unit's pending input and loses its CAS stops with exact conflict",
       ctx do
    winner = start(ctx.opts)
    initial = DurableUnit.snapshot(winner)
    probe(%{block: true})
    call_step(winner, "A", {3, 5, true})
    assert_receive {:transition, ^winner, ^initial, {3, 5, true}}
    # The winner's input is recorded and pending while it evaluates; a second Unit on the same
    # stream recovers now and finishes that pending input itself.
    loser = start(ctx.opts)
    ref = Process.monitor(loser)
    assert_receive {:transition, ^loser, ^initial, {3, 5, true}}
    send(winner, :continue)
    assert_receive {:reply, {:ok, :applied}}
    send(loser, :continue)
    # Its recovery loses the CAS: it stops before it serves any call, with no losing result.
    assert_receive {:DOWN, ^ref, :process, ^loser, {:shutdown, :durable_unit_conflict}}
    probe(%{block: false})
    assert DurableUnit.snapshot(winner) == initial * 3 + 5
    assert Enum.count(contents(ctx.store), &match?({"result", 1, _}, &1)) == 1
  end

  test "DU8 poison/format refusal, transient shutdown, storage uncertainty and unrelated messages",
       ctx do
    for input <- [:raise, :throw, :exit, :bad, :large_state, :large_output] do
      opts = Keyword.put(ctx.opts, :stream, Atom.to_string(input))
      {:ok, supervisor} = Supervisor.start_link([{DurableUnit, opts}], strategy: :one_for_one)
      [{_, unit, _, _}] = Supervisor.which_children(supervisor)
      ref = Process.monitor(unit)
      assert {:error, :durable_unit_transition_failed} = DurableUnit.step(unit, "poison", input)
      assert_receive {:DOWN, ^ref, :process, ^unit, {:shutdown, :durable_unit_transition_failed}}
      assert [{_, :undefined, _, _}] = Supervisor.which_children(supervisor)
      assert {:shutdown, :durable_unit_transition_failed} = recovery_exit(opts)
      {:ok, log, _} = Log.read(ctx.store, Atom.to_string(input), 1, 10)
      assert Enum.map(log, & &1.kind) == ["input"]
      assert {:ok, []} = Outbox.pending(ctx.store, Atom.to_string(input), 64)
      Supervisor.stop(supervisor)
    end

    unit = start(ctx.opts)
    send(unit, {:input, "ignored", {9, 9, true}})
    send(unit, :unrelated)
    assert DurableUnit.snapshot(unit) == 2
    assert rows(ctx.store) == []
    probe(%{append: %{0 => {:reject, :caller_transaction}}})
    assert {:error, {:rejected, :caller_transaction}} = DurableUnit.step(unit, "A", {3, 5, true})
    assert DurableUnit.snapshot(unit) == 2
    assert rows(ctx.store) == []
    probe(%{append: %{1 => {:reject, :caller_transaction}}})
    ref = Process.monitor(unit)
    assert {:error, {:rejected, :caller_transaction}} = DurableUnit.step(unit, "A", {3, 5, true})
    assert_receive {:DOWN, ^ref, :process, ^unit, {:shutdown, :durable_unit_storage_rejected}}
    assert Enum.map(rows(ctx.store), & &1.kind) == ["input"]
    probe(%{append: %{}})
    recovered = start(ctx.opts)
    assert DurableUnit.snapshot(recovered) == 11
    GenServer.stop(recovered)

    for fault <- [:reply_loss, :rollback, :malformed] do
      opts = Keyword.put(ctx.opts, :stream, "unknown-#{fault}")
      unit = start(opts)
      Memory.fault(ctx.raw, :append, fault)
      ref = Process.monitor(unit)
      assert {:indeterminate, receipt} = DurableUnit.step(unit, "A", {3, 5, true})
      assert receipt.operation == :append

      assert Map.keys(receipt) |> Enum.sort() ==
               Enum.sort([:operation, :stream, :expected, :target, :nonce, :digest, :cause])

      assert_receive {:DOWN, ^ref, :process, ^unit, {:shutdown, :durable_unit_indeterminate}}
    end

    probe(%{append: %{1 => :block}})
    opts = Keyword.put(ctx.opts, :stream, "unknown-result")
    unit = start(opts)
    call_step(unit, "A", {3, 5, true})
    assert_receive {:append, writer, 1, [%{stream: "unknown-result"} = result], [_]}
    Memory.fault(ctx.raw, :append, :reply_loss)
    ref = Process.monitor(unit)
    send(writer, :continue)
    assert_receive {:reply, {:indeterminate, receipt}}
    assert receipt.nonce == result.nonce
    assert receipt.target == 2
    assert_receive {:DOWN, ^ref, :process, ^unit, {:shutdown, :durable_unit_indeterminate}}
    assert {:committed, 2} = Log.confirm(ctx.store, "unknown-result", 1, receipt.nonce, [result])
    probe(%{append: %{}})
    recovered = start(opts)
    assert DurableUnit.snapshot(recovered) == 11
    refute_receive {:transition, ^recovered, _, _}

    # Killing the Writer during its call has no receipt, not a safe rejection.
    probe(%{append: %{0 => :block}})
    unit = start(Keyword.put(ctx.opts, :stream, "writer-exit"))
    call_step(unit, "A", {3, 5, true})
    assert_receive {:append, writer, 0, [%{stream: "writer-exit"}], []}
    killed(writer)
    assert_receive {:reply, {:indeterminate, :storage_unknown}}
    down(unit, {:shutdown, :durable_unit_indeterminate})
    probe(%{append: %{}})

    # A committed append reply can be queued while its Writer dies before snapshot.
    probe(%{append: %{0 => :block}})
    input = {3, 5, "DU8_PRIVATE_INPUT"}
    opts = Keyword.put(ctx.opts, :stream, "snapshot-gap")

    diagnostics =
      ExUnit.CaptureLog.capture_log(fn ->
        {:ok, supervisor} = Supervisor.start_link([{DurableUnit, opts}], strategy: :one_for_one)
        [{_, unit, _, _}] = Supervisor.which_children(supervisor)
        ref = Process.monitor(unit)
        call_step(unit, "A", input)
        assert_receive {:append, writer, 0, [%{stream: "snapshot-gap"}], []}
        :erlang.suspend_process(unit)
        send(writer, :continue)
        # This call is serviced after the Writer sends its committed append
        # reply (test-only read of the Writer's state).
        assert %{cursor: {1, false, []}} = :sys.get_state(writer).replay
        killed(writer)
        :erlang.resume_process(unit)
        assert_receive {:reply, reply}
        assert_receive {:DOWN, ^ref, :process, ^unit, reason}
        children = Supervisor.which_children(supervisor)
        send(self(), {:snapshot_gap, reply, reason, children})
        Supervisor.stop(supervisor)
      end)

    assert_receive {:snapshot_gap, reply, reason, children}
    assert reply == {:indeterminate, :storage_unknown}
    assert reason == {:shutdown, :durable_unit_indeterminate}
    assert [{_, :undefined, _, _}] = children
    refute diagnostics =~ "DU8_PRIVATE_INPUT"
    refute_receive {:transition, _, _, ^input}
    assert {:ok, [%{kind: "input"}], %{revision: 1}} = Log.read(ctx.store, "snapshot-gap", 1, 10)
    assert {:ok, []} = Outbox.pending(ctx.store, "snapshot-gap", 64)
    probe(%{append: %{}})

    for {kind, payload, version} <- [
          {"input", {"A", {3, 5, false}}, 9},
          {"result", {"A", 11}, 1},
          {"input", :bad_shape, 1}
        ] do
      stream = "damaged-#{kind}-#{version}-#{is_tuple(payload)}"

      row = %Record{
        stream: stream,
        sequence: 1,
        kind: kind,
        schema_version: version,
        payload: encode(payload),
        nonce: <<0::128>>
      }

      row = %{row | digest: Log.digest(row)}
      # Unsupported versions are stored by an older/different writer, then refused by v1.
      valid = %{row | schema_version: 1, kind: "input", payload: encode({"A", {3, 5, false}})}
      valid = %{valid | digest: Log.digest(valid)}
      assert {:committed, 1} = Memory.append(ctx.raw, stream, 0, [valid], [])
      Memory.corrupt(ctx.raw, :records, {stream, 1}, Map.from_struct(row))

      assert {:shutdown, :durable_unit_recovery_failed} =
               recovery_exit(Keyword.put(ctx.opts, :stream, stream))
    end

    Memory.fault(ctx.raw, :head, :unavailable)
    assert {:shutdown, :durable_unit_recovery_failed} = recovery_exit(ctx.opts)
  end

  ## ELZ-517: recovery after start (#1203, part 2)

  # A stream whose pending input's replay is held by the probe operator (as in DU3).
  defp held_replay(ctx, stream) do
    opts = Keyword.put(ctx.opts, :stream, stream)
    probe(%{block: true})
    unit = start(opts)
    call_step(unit, "pending", {3, 5, true})
    assert_receive {:transition, ^unit, 2, {3, 5, true}}
    killed(unit)
    assert_receive {:reply, :uncertain}
    opts
  end

  defp timed(tag, fun) do
    parent = self()

    caller =
      spawn(fn ->
        started = System.monotonic_time(:millisecond)
        result = fun.()
        send(parent, {tag, result, System.monotonic_time(:millisecond) - started})
        # Stay alive until the test ends, so a Unit linked to this caller is not stopped.
        receive do: (:never -> :ok)
      end)

    on_exit(fn -> Process.exit(caller, :kill) end)
    caller
  end

  defp answer(tag) do
    receive do
      {^tag, result, ms} -> {result, ms}
    after
      30_000 -> flunk("no answer for #{inspect(tag)} within 30000 ms")
    end
  end

  # Bounded cleanup for a Unit that may still be held in the operator: a held Unit traps exits
  # and cannot serve a stop, so it and its Writer are killed.
  defp held_cleanup(unit) do
    {:links, links} = Process.info(unit, :links) || {:links, []}
    for pid <- [unit | links], is_pid(pid), do: Process.exit(pid, :kill)
  rescue
    ArgumentError -> :ok
  end

  defp writer_of(unit) do
    {:links, links} = Process.info(unit, :links)

    [writer] =
      for pid <- links,
          is_pid(pid),
          {:dictionary, dictionary} = Process.info(pid, :dictionary),
          dictionary[:"$initial_call"] == {Writer, :init, 1},
          do: pid

    writer
  end

  test "start_returns_before_recovery", ctx do
    opts = held_replay(ctx, "held-one")
    # The caller stays alive: the Unit is linked to it, and a parent's exit stops a GenServer.
    timed(:start, fn -> DurableUnit.start_link(opts) end)
    # The held Unit, whether or not start_link/1 has answered: cleaned up if the test fails.
    assert_receive {:transition, unit, 2, {3, 5, true}}, 30_000
    on_exit(fn -> held_cleanup(unit) end)
    assert {{:ok, ^unit}, start_ms} = answer(:start)
    assert {:timeout, _} = catch_exit(DurableUnit.snapshot(unit, 100))
    IO.puts("group 1: start_link/1 #{start_ms} ms while the replay is held")
    probe(%{block: false})
    send(unit, :continue)
    assert DurableUnit.snapshot(unit) == 11

    assert Enum.map(rows(Keyword.fetch!(opts, :store), "held-one"), & &1.kind) == [
             "input",
             "result"
           ]

    assert_receive {:offer, %Outbox.Item{stream: "held-one"}}
    refute_receive {:offer, %Outbox.Item{stream: "held-one"}}, 100
    GenServer.stop(unit)

    opts = held_replay(ctx, "held-two")
    {:ok, sup} = DynamicSupervisor.start_link(strategy: :one_for_one)
    timed(:child, fn -> DynamicSupervisor.start_child(sup, {DurableUnit, opts}) end)
    assert_receive {:transition, child, 2, {3, 5, true}}, 30_000
    on_exit(fn -> held_cleanup(child) end)
    assert {{:ok, ^child}, child_ms} = answer(:child)
    timed(:children, fn -> DynamicSupervisor.which_children(sup) end)
    assert {[{:undefined, ^child, :worker, _}], children_ms} = answer(:children)
    IO.puts("group 1: start_child/2 #{child_ms} ms, which_children/1 #{children_ms} ms while held")
    probe(%{block: false})
    send(child, :continue)
    assert DurableUnit.snapshot(child) == 11
  end

  test "stop_during_recovery", ctx do
    opts = held_replay(ctx, "held-stop")
    {:ok, sup} = DynamicSupervisor.start_link(strategy: :one_for_one)
    timed(:child, fn -> DynamicSupervisor.start_child(sup, {DurableUnit, opts}) end)
    assert_receive {:transition, unit, 2, {3, 5, true}}, 30_000
    on_exit(fn -> held_cleanup(unit) end)
    assert {{:ok, ^unit}, _} = answer(:child)
    writer = writer_of(unit)
    unit_ref = Process.monitor(unit)
    writer_ref = Process.monitor(writer)
    timed(:stop, fn -> DynamicSupervisor.terminate_child(sup, unit) end)
    assert {:ok, stop_ms} = answer(:stop)
    IO.puts("group 2: terminate_child/2 #{stop_ms} ms while the replay is held")
    assert_receive {:DOWN, ^unit_ref, :process, ^unit, _}
    assert_receive {:DOWN, ^writer_ref, :process, ^writer, _}
    # The input is still pending: a later start replays it once.
    probe(%{block: false})
    again = start(opts)
    assert_receive {:transition, ^again, 2, {3, 5, true}}, 30_000
    assert DurableUnit.snapshot(again) == 11
    refute_receive {:transition, ^again, _, {3, 5, true}}, 100

    assert Enum.map(rows(Keyword.fetch!(opts, :store), "held-stop"), & &1.kind) == [
             "input",
             "result"
           ]
  end

  test "input_during_recovery_waits", ctx do
    opts = held_replay(ctx, "held-input")
    unit = start(opts)
    assert_receive {:transition, ^unit, 2, {3, 5, true}}, 30_000
    caller = timed(:step, fn -> DurableUnit.step(unit, "next", {2, 1, false}) end)
    # The step is in the Unit's mailbox while the replay is held, and is not answered.
    queued(unit, caller, {:step, "next", {2, 1, false}})
    refute_received {:step, _, _}
    probe(%{block: false})
    send(unit, :continue)
    assert {{:ok, :applied}, _} = answer(:step)
    # The pending input first, then the new one on the replayed state.
    assert_receive {:transition, ^unit, 11, {2, 1, false}}
    assert DurableUnit.snapshot(unit) == 23
  end

  test "info_input_during_recovery_waits", ctx do
    opts = held_replay(ctx, "held-info")
    unit = start(opts)
    assert_receive {:transition, ^unit, 2, {3, 5, true}}, 30_000
    send(unit, {:durable_unit_input, "next", {2, 1, false}})
    {:messages, messages} = Process.info(unit, :messages)
    assert {:durable_unit_input, "next", {2, 1, false}} in messages
    probe(%{block: false})
    send(unit, :continue)
    # The pending input first, then the info input on the replayed state.
    assert_receive {:transition, ^unit, 11, {2, 1, false}}
    assert DurableUnit.snapshot(unit) == 23
  end

  test "recovery_failure_is_the_units_exit", ctx do
    # A pending poison input: the Unit's exit, and a transient child is not restarted.
    opts = Keyword.put(ctx.opts, :stream, "poison-pending")
    probe(%{block: true})
    unit = start(opts)
    call_step(unit, "poison", :raise)
    assert_receive {:transition, ^unit, 2, :raise}
    killed(unit)
    assert_receive {:reply, :uncertain}
    # The replay stays held until the child is monitored.
    {:ok, supervisor} = Supervisor.start_link([{DurableUnit, opts}], strategy: :one_for_one)
    [{_, child, _, _}] = Supervisor.which_children(supervisor)
    ref = Process.monitor(child)
    assert_receive {:transition, ^child, 2, :raise}, 30_000
    probe(%{block: false})
    send(child, :continue)

    assert_receive {:DOWN, ^ref, :process, ^child, {:shutdown, :durable_unit_transition_failed}},
                   30_000

    # Not restarted: the child stays down.
    assert [{_, :undefined, _, _}] = Supervisor.which_children(supervisor)
    refute_receive {:transition, _, _, :raise}, 100
    assert [{_, :undefined, _, _}] = Supervisor.which_children(supervisor)
    Supervisor.stop(supervisor)
    assert {:shutdown, :durable_unit_transition_failed} = recovery_exit(opts)

    # An unavailable head: the Unit's exit with the recovery reason.
    Memory.fault(ctx.raw, :head, :unavailable)
    assert {:shutdown, :durable_unit_recovery_failed} = recovery_exit(ctx.opts)

    # Invalid options are still refused by start_link/1.
    assert {:error, :invalid_options} =
             DurableUnit.start_link(Keyword.put(ctx.opts, :max_record_bytes, 0))
  end
end
