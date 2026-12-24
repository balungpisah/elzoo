# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_engine_test_helper.exs", __DIR__)

defmodule Elzoo.RunEngineReadFailureTest.ReadFaultStore do
  # The engine's own Store over the Unit's Store: every call is forwarded, and on request
  # the reply of one journal scan read (`read/4` of 1,000 records from sequence 1) is
  # replaced, after `skip` such reads that are forwarded unchanged. The Unit keeps the
  # plain Store, so only the engine's journal lookups meet the fault.
  @behaviour Elzoo.DurableLog.Store

  def new({_, %{fold: fold}} = store) do
    control = ExUnit.Callbacks.start_supervised!({Agent, fn -> nil end}, id: make_ref())
    head_control = ExUnit.Callbacks.start_supervised!({Agent, fn -> nil end}, id: make_ref())
    {__MODULE__, %{store: store, control: control, head_control: head_control, fold: fold}}
  end

  def fail_next_scan({__MODULE__, %{control: control}}, fault, skip \\ 0),
    do: Agent.update(control, fn _ -> %{fault: fault, skip: skip} end)

  def fail_all_scans({__MODULE__, %{control: control}}, fault),
    do: Agent.update(control, fn _ -> %{fault: fault, persistent: true} end)

  def clear_fault({__MODULE__, %{control: control}}), do: Agent.update(control, fn _ -> nil end)

  def fail_head({__MODULE__, %{head_control: hc}}, fault), do: Agent.update(hc, fn _ -> fault end)

  def armed?({__MODULE__, %{control: control}}), do: Agent.get(control, & &1) != nil

  def read({__MODULE__, %{control: control}} = adapter, stream, from, limit) do
    fault =
      if from == 1 and limit == 1_000 do
        Agent.get_and_update(control, fn
          %{persistent: true, fault: fault} = armed -> {fault, armed}
          %{skip: 0, fault: fault} -> {fault, nil}
          %{skip: skip} = armed -> {nil, %{armed | skip: skip - 1}}
          nil -> {nil, nil}
        end)
      end

    reply(fault, delegate(adapter, :read, [stream, from, limit]))
  end

  defp reply(nil, reply), do: reply
  defp reply(fun, reply) when is_function(fun, 1), do: fun.(reply)
  defp reply(:unavailable, _), do: {:error, :unavailable}
  # A reply that the Store layer does not accept: DurableLog.read/4 gives {:error, :malformed}.
  defp reply(:malformed, _), do: {:error, :gap}
  defp reply(:pruned, _), do: {:error, {:pruned, 1}}
  defp reply(:low_water, {:ok, rows, head}), do: {:ok, rows, %{head | low_water: 1}}
  # A whole earlier page and its head, as the Store gave them: a complete older history.
  defp reply({:page, page}, _), do: page

  defp reply(:corrupt_input_payload, {:ok, rows, head}) do
    corrupted =
      Enum.map(rows, fn
        %{kind: "input"} = row -> %{row | payload: <<131, 0, 0>>}
        row -> row
      end)

    {:ok, corrupted, %{head | low_water: 0}}
  end

  defp reply(:bad_input_shape, {:ok, rows, head}) do
    corrupted =
      Enum.map(rows, fn
        %{kind: "input"} = row -> %{row | payload: :erlang.term_to_binary(:unexpected)}
        row -> row
      end)

    {:ok, corrupted, %{head | low_water: 0}}
  end

  defp reply(:false_input_record, {:ok, rows, head}) do
    corrupted =
      Enum.map(rows, fn
        %{kind: "input"} = row ->
          %{row | payload: :erlang.term_to_binary({1, {"wake-false_input_record", false}})}

        row ->
          row
      end)

    {:ok, corrupted, %{head | low_water: 0}}
  end

  defp reply(:non_advancing_page, {:ok, _rows, head}) do
    row = %{
      kind: "input",
      sequence: 0,
      payload: :erlang.term_to_binary({1, {"other-id", %{kind: :protocol}}})
    }

    {:ok, List.duplicate(row, 1_000), %{head | low_water: 0}}
  end

  def capabilities(adapter), do: delegate(adapter, :capabilities, [])

  def head({__MODULE__, %{head_control: hc}} = adapter, stream) do
    case Agent.get(hc, & &1) do
      nil -> delegate(adapter, :head, [stream])
      fun when is_function(fun, 2) -> fun.(stream, fn -> delegate(adapter, :head, [stream]) end)
      fault -> fault
    end
  end

  def read_at(adapter, stream, sequence), do: delegate(adapter, :read_at, [stream, sequence])
  def pending(adapter, stream, limit), do: delegate(adapter, :pending, [stream, limit])
  def read_ack(adapter, id), do: delegate(adapter, :read_ack, [id])

  def latest_checkpoint(adapter, stream, version),
    do: delegate(adapter, :latest_checkpoint, [stream, version])

  def read_checkpoint(adapter, stream, sequence, version),
    do: delegate(adapter, :read_checkpoint, [stream, sequence, version])

  def read_maintenance(adapter, stream, operation),
    do: delegate(adapter, :read_maintenance, [stream, operation])

  def append(adapter, stream, expected, records, items),
    do: delegate(adapter, :append, [stream, expected, records, items])

  def put_checkpoint(adapter, checkpoint), do: delegate(adapter, :put_checkpoint, [checkpoint])

  def retain(adapter, stream, expected, through, nonce),
    do: delegate(adapter, :retain, [stream, expected, through, nonce])

  def ack(adapter, id, nonce), do: delegate(adapter, :ack, [id, nonce])

  def repair_torn_tail(adapter, stream, expected, staged, nonce),
    do: delegate(adapter, :repair_torn_tail, [stream, expected, staged, nonce])

  defp delegate({__MODULE__, %{store: {module, _} = store}}, operation, args),
    do: apply(module, operation, [store | args])
end

defmodule Elzoo.RunEngineReadFailureTest.RunStatusFaultProxy do
  use GenServer

  def init(state), do: {:ok, state}

  def handle_call({:status, _run_id} = req, _from, state) do
    reply = GenServer.call(state.target, req)

    case Agent.get_and_update(state.arm, fn
           fun when is_function(fun, 0) -> {fun, false}
           other -> {nil, other}
         end) do
      fun when is_function(fun, 0) -> fun.()
      nil -> :ok
    end

    {:reply, reply, state}
  end

  def handle_call(req, _from, state) do
    {:reply, GenServer.call(state.target, req), state}
  end
end

defmodule Elzoo.RunEngineReadFailureTest.RunStatusGate do
  # The Run owner behind a switch: while it is closed, a status read answers unavailable.
  # Every other call is forwarded.
  use GenServer

  def init(state), do: {:ok, state}

  def handle_call({:status, _run_id} = req, _from, state) do
    if Agent.get(state.closed, & &1),
      do: {:reply, {:error, :unavailable}, state},
      else: {:reply, GenServer.call(state.target, req), state}
  end

  def handle_call(req, _from, state), do: {:reply, GenServer.call(state.target, req), state}
end

defmodule Elzoo.RunEngineReadFailureTest.KeyedCorruptLookupStore do
  @behaviour Elzoo.DurableLog.Store

  def new({_, %{fold: fold}} = store), do: {__MODULE__, %{store: store, fold: fold}}

  def lookup(_, _stream, _key), do: {:ok, %{kind: "input", payload: <<131, 0, 0>>}}

  def capabilities(adapter), do: delegate(adapter, :capabilities, [])
  def head(adapter, stream), do: delegate(adapter, :head, [stream])
  def read(adapter, stream, from, limit), do: delegate(adapter, :read, [stream, from, limit])
  def read_at(adapter, stream, sequence), do: delegate(adapter, :read_at, [stream, sequence])
  def pending(adapter, stream, limit), do: delegate(adapter, :pending, [stream, limit])
  def read_ack(adapter, id), do: delegate(adapter, :read_ack, [id])

  def latest_checkpoint(adapter, stream, version),
    do: delegate(adapter, :latest_checkpoint, [stream, version])

  def read_checkpoint(adapter, stream, sequence, version),
    do: delegate(adapter, :read_checkpoint, [stream, sequence, version])

  def read_maintenance(adapter, stream, operation),
    do: delegate(adapter, :read_maintenance, [stream, operation])

  def append(adapter, stream, expected, records, items),
    do: delegate(adapter, :append, [stream, expected, records, items])

  def put_checkpoint(adapter, checkpoint), do: delegate(adapter, :put_checkpoint, [checkpoint])

  def retain(adapter, stream, expected, through, nonce),
    do: delegate(adapter, :retain, [stream, expected, through, nonce])

  def ack(adapter, id, nonce), do: delegate(adapter, :ack, [id, nonce])

  def repair_torn_tail(adapter, stream, expected, staged, nonce),
    do: delegate(adapter, :repair_torn_tail, [stream, expected, staged, nonce])

  defp delegate({__MODULE__, %{store: {module, _} = store}}, operation, args),
    do: apply(module, operation, [store | args])
end

defmodule Elzoo.RunEngineReadFailureTest do
  # ELZ-433: a journal lookup of the engine that cannot read the whole history (an
  # unavailable or malformed read, a pruned history, a page whose head has low-water above
  # zero) ends in a defined result, never a match error that stops the engine process.
  use ExUnit.Case, async: false
  import Elzoo.RunEngine.TestHelper
  alias Elzoo.{DurableLog, DurableUnit, DynamicUnits, PayloadSchema, RunEngine}
  alias Elzoo.RunApprovalRelease, as: Run
  alias Elzoo.RunEngine.TestPattern
  alias Elzoo.RunEngineReadFailureTest.ReadFaultStore

  @faults [:unavailable, :malformed, :pruned, :low_water]

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  setup_all do
    pid = database()
    {:ok, registry} = Registry.start_link(keys: :unique, name: Elzoo.RunEngine.TestRegistry)
    {:ok, units} = Registry.start_link(keys: :unique, name: Elzoo.RunEngine.UnitRegistry)
    for process <- [registry, units], do: Process.unlink(process)

    on_exit(fn ->
      for process <- [registry, units, pid], Process.alive?(process), do: Supervisor.stop(process)
    end)

    :ok
  end

  describe "read_fault_store" do
    test "each fault replaces one scan read with its listed read result" do
      c = fixture()
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      store = ReadFaultStore.new(c.store)
      {:ok, page, %{low_water: 0}} = DurableLog.read(c.store, c.prefix, 1, 1_000)

      for {fault, expected} <- [
            unavailable: {:error, :unavailable},
            malformed: {:error, :malformed},
            pruned: {:error, {:pruned, 1}}
          ] do
        ReadFaultStore.fail_next_scan(store, fault)
        assert DurableLog.read(store, c.prefix, 1, 1_000) == expected
        assert {:ok, ^page, %{low_water: 0}} = DurableLog.read(store, c.prefix, 1, 1_000)
      end

      ReadFaultStore.fail_next_scan(store, :low_water)
      assert {:ok, ^page, %{low_water: 1}} = DurableLog.read(store, c.prefix, 1, 1_000)
      assert {:ok, ^page, %{low_water: 0}} = DurableLog.read(store, c.prefix, 1, 1_000)
    end
  end

  describe "input_lookup_fails" do
    test "input/4 gives unavailable and commits nothing for its ID; the same input applies after the fault" do
      c = fixture()
      {engine, store} = start_faulty(c)
      assert {:ok, :applied} = send_input(engine)

      for fault <- @faults do
        id = "wake-#{fault}"
        # A command for another Run moves the owner revision: the call first commits
        # the Run view "run:<revision>" in current/1, before the lookup of its ID.
        revision = move_owner_revision(c, "other-#{fault}")
        before = input_ids(c)
        ReadFaultStore.fail_next_scan(store, fault)

        assert {:error, :unavailable} = RunEngine.input(engine, id, wake(), verified())
        refute ReadFaultStore.armed?(store)
        assert input_ids(c) == before ++ ["run:#{revision}"]
        assert Process.alive?(engine)
        assert view(engine).reconciliation == nil

        assert {:ok, :applied} = RunEngine.input(engine, id, wake(), verified())
        assert input_ids(c) == before ++ ["run:#{revision}", id]
      end
    end
  end

  describe "control_lookup_fails" do
    test "pause, continue and cancel give unavailable, commit nothing and apply after the fault" do
      # Each control, its context and what its view shows once it applies.
      controls = [
        {"pause", %{kind: :pause, pause_deadline: 50_000}, verified(), &(&1.phase == :paused)},
        {"continue", %{kind: :continue, person_id: "person", run_deadline: 60_000},
         verified(%{verified_person: "person"}), &(&1.phase == :waiting)},
        {"cancel", %{kind: :cancel, attempt_id: "attempt"}, verified(),
         &(&1.slots[{1, 0}].phase == :settled)}
      ]

      for fault <- @faults do
        c =
          fixture(
            pattern: {TestPattern, :step, %{requests: [request([action("ask", "ask_person")])]}}
          )

        {engine, store} = start_faulty(c)
        assert {:ok, :applied} = send_input(engine)

        for {id, command, context, applied?} <- controls do
          before = rows(c)
          ReadFaultStore.fail_next_scan(store, fault)

          assert {:error, :unavailable} = RunEngine.control(engine, id, command, context)
          refute ReadFaultStore.armed?(store)
          assert rows(c) == before
          assert Process.alive?(engine)
          assert view(engine).reconciliation == nil

          assert {:ok, :applied} = RunEngine.control(engine, id, command, context)
          assert id in input_ids(c)
          assert applied?.(view(engine))
        end
      end
    end
  end

  describe "cancel_after_commit" do
    # ELZ-496: a cancel control that is refused before its step (its ID lookup cannot read
    # the journal) commits nothing and cancels nothing; the same cancel, committed once the
    # fault clears, cancels the task once.
    test "a cancel whose lookup read fails leaves the task running; committed later, it cancels the task once" do
      for version <- [1, 2], fault <- @faults do
        frame = if version == 2, do: request_v2([action("slow")]), else: request([action("slow")])

        c =
          fixture(
            protocol_version: version,
            pattern: {TestPattern, :step, %{requests: [frame]}}
          )

        parent = self()

        bindings =
          Map.update!(
            c.opts[:bindings],
            "local_work",
            &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
          )

        {engine, store} = start_faulty(c, bindings: bindings)
        start = if version == 2, do: start_input_v2(), else: start_input()
        assert {:ok, :applied} = RunEngine.input(engine, "start", start, verified())
        assert_receive {:local_started, task}, 5_000
        monitor = Process.monitor(task)
        cancel = %{kind: :cancel, attempt_id: "attempt"}

        ReadFaultStore.fail_next_scan(store, fault)
        assert {:error, :unavailable} = RunEngine.control(engine, "cancel", cancel, verified())
        refute ReadFaultStore.armed?(store)
        refute_receive {:DOWN, ^monitor, :process, ^task, _}, 300
        assert view(engine).slots[{1, 0}].phase == :running
        assert view(engine).reconciliation == nil

        assert {:ok, :applied} = RunEngine.control(engine, "cancel", cancel, verified())
        assert view(engine).slots[{1, 0}].phase == :settled
        assert_receive {:DOWN, ^monitor, :process, ^task, :killed}, 5_000
        refute_receive {:DOWN, ^monitor, :process, ^task, _}, 100
        GenServer.stop(engine)
      end
    end
  end

  describe "cancel_halts_after_commit" do
    test "a cancel that commits and then halts on a failed winner read gives cancel_unknown" do
      for fault <- @faults do
        c =
          fixture(
            pattern: {TestPattern, :step, %{requests: [request([action("ask", "ask_person")])]}}
          )

        {engine, store} = start_faulty(c)
        assert {:ok, :applied} = send_input(engine)
        # The cancel's drain completes the Run owner and commits the Run view of the next
        # owner revision, whose ID already holds an earlier Run view.
        {:ok, owner} = Run.status(c.run, "run")
        {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
        next = "run:#{owner.revision + 1}"
        assert {:ok, :applied} = DurableUnit.step(unit, next, run_view(owner.revision, 1))
        # The lookup of the cancel ID reads; the winner read in its drain fails.
        ReadFaultStore.fail_next_scan(store, fault, 1)
        cancel = %{kind: :cancel, attempt_id: "attempt"}

        assert {:error, :cancel_unknown} = RunEngine.control(engine, "cancel", cancel, verified())

        refute ReadFaultStore.armed?(store)
        assert "cancel" in input_ids(c)
        assert view(engine).reconciliation == :unavailable
      end
    end
  end

  describe "local_work_delivery_halts" do
    test "a v2 local-work delivery that halts on a failed winner read keeps the halt" do
      parent = self()

      for fault <- @faults do
        c =
          fixture(
            protocol_version: 2,
            pattern: {TestPattern, :step, %{requests: [request_v2([action("slow")])]}}
          )

        bindings =
          Map.update!(
            c.opts[:bindings],
            "local_work",
            &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
          )

        {engine, store} = start_faulty(c, bindings: bindings)
        assert {:ok, :applied} = RunEngine.input(engine, "start", start_input_v2(), verified())
        assert_receive {:local_started, task}, 5_000
        # The delivery's current/1 commits the Run view of the moved owner revision, whose
        # ID already holds an earlier Run view.
        {:ok, owner} = Run.status(c.run, "run")
        id = "run:#{move_owner_revision(c, "other")}"
        {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
        assert {:ok, :applied} = DurableUnit.step(unit, id, run_view(owner.revision, 2))
        # The fenced lookup of the delivered ID reads; the winner read fails.
        ReadFaultStore.fail_next_scan(store, fault, 1)
        send(task, :finish)

        assert wait_for(engine, &(&1.reconciliation == :unavailable))
        refute ReadFaultStore.armed?(store)
        refute stable_id("local:", {1, "run", {1, 0}}) in input_ids(c)
      end
    end
  end

  describe "local_work_delivery_without_halt" do
    test "a v2 local-work delivery whose replacement recovery fails without a halt leaves the next input uncommitted" do
      parent = self()

      # The source head fails: the wait_event stays ready, and each drain that reaches it
      # ends in :source_unavailable with no halt.
      source = %{
        id: "events",
        version: 1,
        head: fn _ -> {:error, :unavailable} end,
        read: fn _, _ -> {:error, :not_found} end
      }

      requests = [request_v2([action("slow"), action("wait", "wait_event")])]

      c =
        fixture(
          protocol_version: 2,
          event_source: source,
          pattern: {TestPattern, :step, %{requests: requests}}
        )

      bindings =
        Map.update!(
          c.opts[:bindings],
          "local_work",
          &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
        )

      engine = start(c, bindings: bindings)
      first = start_input_v2()
      assert {:error, :source_unavailable} = RunEngine.input(engine, "start", first, verified())
      assert_receive {:local_started, task}, 5_000
      assert view(engine).slots[{1, 1}].phase == :ready

      # The delivery's current/1 recovers a replacement Unit (ELZ-482: the local work that
      # this engine holds stays running, with no local_restart loss) and its drain ends at
      # the wait_event, with no halt: the outcome is kept, not committed.
      assert :ok = DynamicUnits.stop(c.directory, c.prefix)
      local_id = stable_id("local:", {1, "run", {1, 0}})
      send(task, :finish)
      wait_for_buffered_local(engine, local_id)
      assert view(engine).reconciliation == nil
      assert view(engine).slots[{1, 0}].phase == :running
      refute local_id in input_ids(c)
      assert local_restart_ids(c) == []

      # The next input runs that recovery again before it is taken, so it is not committed.
      wake = Map.put(wake(), "version", 2)
      assert {:error, :source_unavailable} = RunEngine.input(engine, "next", wake, verified())
      refute "next" in input_ids(c)
      assert view(engine).reconciliation == nil
    end
  end

  describe "fresh_event_lookup_fails" do
    test "a v2 outside event whose lookup fails after the source read gives unavailable with no halt" do
      requests = [
        request_v2([action("wait", "wait_event")]),
        request_v2([action("after", "ask_person")])
      ]

      c = fixture(protocol_version: 2, pattern: {TestPattern, :step, %{requests: requests}})
      store = ReadFaultStore.new(c.store)
      # The source read arms the fault that the test hands it, so the fault meets the
      # lookups after the read and never the fenced lookup before it.
      read = start_supervised!({Agent, fn -> %{arm: nil, reply: nil, reads: 0} end}, id: make_ref())

      source = %{
        id: "events",
        version: 1,
        head: fn _ -> {:ok, %{revision: 0, low_water: 0}} end,
        read: fn _, _ ->
          {arm, reply} =
            Agent.get_and_update(read, &{{&1.arm, &1.reply}, %{&1 | arm: nil, reads: &1.reads + 1}})

          with {fault, skip} <- arm, do: ReadFaultStore.fail_next_scan(store, fault, skip)
          reply
        end
      }

      engine = start(c, store: store, event_source: source)
      assert {:ok, :applied} = RunEngine.input(engine, "start", start_input_v2(), verified())
      scope = %{tenant: "tenant", principal: "principal", run_id: "run"}
      limits = %{max_records: 65_536, max_bytes: 536_870_912}
      {:ok, %{waits: [wait]}} = RunEngine.event_waits(engine, scope, limits)
      payload = %{"accepted" => true}

      event = %{
        id: "event",
        source_id: wait.source_id,
        correlation_id: wait.correlation_id,
        sequence: 1,
        schema_id: "result",
        schema_version: 1,
        payload: payload
      }

      Agent.update(read, &%{&1 | reply: {:ok, %{head: %{revision: 1, low_water: 0}, event: event}}})

      input = %{
        "type" => "input",
        "version" => 2,
        "kind" => "outside_event",
        "action_id" => wait.action_id,
        "source_id" => wait.source_id,
        "correlation_id" => wait.correlation_id,
        "event_id" => "event",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => payload
      }

      context = verified(%{occurrence: wait.occurrence, actual: 0, dispatch: "not_dispatched"})

      for fault <- @faults do
        # current/1 after the source read commits the Run view of the moved revision.
        revision = move_owner_revision(c, "other-#{fault}")
        before = input_ids(c)
        Agent.update(read, &%{&1 | arm: {fault, 0}})

        assert {:error, :unavailable} = RunEngine.input(engine, "event-input", input, context)
        refute ReadFaultStore.armed?(store)
        assert input_ids(c) == before ++ ["run:#{revision}"]
        assert view(engine).reconciliation == nil
      end

      # The same reply after the event commits: the root asks request 2, whose gate
      # record meets an earlier record under its ID, and the read of that winner fails.
      gate_id = stable_id("gate:", {1, {c.prefix, "run"}, 2})
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      assert {:ok, :applied} = DurableUnit.step(unit, gate_id, gate_record(2, 1))
      Agent.update(read, &%{&1 | arm: {:unavailable, 1}})

      assert {:error, :unavailable} = RunEngine.input(engine, "event-input", input, context)
      refute ReadFaultStore.armed?(store)
      assert "event-input" in input_ids(c)
      assert view(engine).reconciliation == :unavailable

      # Replays answer from the journal, not with the halt, and leave it in place.
      assert {:ok, :unchanged} = RunEngine.input(engine, "event-input", input, context)
      changed = %{input | "payload" => %{"accepted" => false}}
      assert {:error, :input_id_conflict} = RunEngine.input(engine, "event-input", changed, context)
      assert view(engine).reconciliation == :unavailable
      assert Agent.get(read, & &1.reads) == 5
    end
  end

  describe "settled_retry_lookup_fails" do
    test "a failed admission lookup of a settled retry gives unavailable and commits nothing; cleared, it is a duplicate" do
      Process.register(self(), :run_engine_observer)
      b1 = %{action("b1", "tool_call") | "schema_id" => "b.call"}
      c = fixture(pattern: {TestPattern, :scripted, %{name: "root", script: [request([b1])]}})

      # A schema map: the expected result of the action is read from its admission once
      # its slot settled and its request left the state.
      changes = %{id: "bind-b", version: 5, result: {"b.result", 1}}
      binding = Map.merge(c.opts[:bindings]["tool_call"], changes)

      bindings = Map.put(c.opts[:bindings], "tool_call", %{"b.call" => binding})

      schemas =
        Map.merge(
          c.opts[:schemas],
          Map.new([schema_entry("b.call", %{"type" => "object"}), schema_entry("b.result", %{})])
        )

      {engine, store} = start_faulty(c, bindings: bindings, schemas: schemas)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}, 5_000

      # An outcome with another schema than the binding's result is recorded as a refusal.
      outcome = result("b1")
      context = verified(%{occurrence: {1, 0}, actual: 1, dispatch: "dispatched"})
      assert {:ok, :applied} = RunEngine.input(engine, "outcome-b1", outcome, context)

      assert_receive {:pattern_input, "root",
                      %{"action_id" => "b1", "payload" => %{"reason" => "invalid_outcome"}}}

      assert view(engine).slots[{1, 0}].phase == :settled
      assert snapshot(c).requests == %{}
      before = rows(c)

      for fault <- @faults do
        # The lookup of the input ID reads; the second lookup, of the admission, fails.
        ReadFaultStore.fail_next_scan(store, fault, 1)
        assert {:error, :unavailable} = RunEngine.input(engine, "outcome-b1", outcome, context)
        refute ReadFaultStore.armed?(store)
        assert rows(c) == before
        assert view(engine).reconciliation == nil
      end

      assert {:error, :input_id_conflict} =
               RunEngine.input(engine, "outcome-b1", outcome, %{context | pause_deadline: 50_000.0})

      assert {:ok, :duplicate} = RunEngine.input(engine, "outcome-b1", outcome, context)
      assert rows(c) == before
      send(provider, {:result, %{}})
    end
  end

  describe "winner_read_fails" do
    test "after input_id_conflict a failed read of the winner halts unavailable; a winner read equal is taken" do
      for fault <- @faults do
        {c, engine, store} = conflict(&earlier_view/2, fault)
        before = rows(c)

        assert {:error, :unavailable} = RunEngine.input(engine, "after", wake(), verified())
        refute ReadFaultStore.armed?(store)
        assert view(engine).reconciliation == :unavailable
        assert Process.alive?(engine)
        assert rows(c) == before
        # The storage halt answers every later call until a host restart.
        assert {:error, :unavailable} = RunEngine.input(engine, "after", wake(), verified())
      end

      # The same conflict with the winner read: a Run view, equal on kind, request and
      # occurrence, is taken.
      {c, engine, _} = conflict(&earlier_view/2)
      assert {:ok, :applied} = RunEngine.input(engine, "after", wake(), verified())
      assert view(engine).reconciliation == nil
      assert "after" in input_ids(c)
    end
  end

  describe "winner_contradicts" do
    test "a complete scan with no winner halts integrity_failure" do
      # The scan gets the whole page and head that the Store gave just before the winner
      # was committed.
      {c, engine, store} = conflict(&earlier_view/2, :without_winner)
      before = rows(c)

      assert {:error, :integrity_failure} = RunEngine.input(engine, "after", wake(), verified())
      refute ReadFaultStore.armed?(store)
      assert view(engine).reconciliation == :integrity_failure
      assert rows(c) == before
    end

    test "a winner of another kind, request or occurrence halts integrity_failure" do
      # Kind: a protocol input under the ID of the engine's Run view.
      {_, engine, _} = conflict(fn id, _ -> protocol_record(id, wake()) end)
      assert {:error, :integrity_failure} = RunEngine.input(engine, "after", wake(), verified())
      assert view(engine).reconciliation == :integrity_failure

      # Request: the gate record of request 2 names request 1. Occurrence: the admission
      # of occurrence {2, 0} names {1, 0}. Both change nothing in the state they meet.
      admission = %{version: 1, kind: :admission, occurrence: {1, 0}, facts: %{}, at_ms: 2_000}

      for {id, winner} <- [
            {fn prefix -> stable_id("gate:", {1, {prefix, "run"}, 2}) end, gate_record(1, 1)},
            {fn _ -> stable_id("admit:", {"run", {2, 0}}) end, admission}
          ] do
        c =
          fixture(
            pattern:
              {TestPattern, :step,
               %{
                 requests: [
                   request([action("first", "ask_person")]),
                   request([action("second", "ask_person")])
                 ]
               }}
          )

        engine = start(c)
        assert {:ok, :applied} = send_input(engine)
        assert view(engine).slots[{1, 0}].phase == :waiting
        {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
        assert {:ok, :applied} = DurableUnit.step(unit, id.(c.prefix), winner)

        answer =
          result("first")
          |> Map.put("kind", "person_answer")
          |> Map.put("person_id", "person")
          |> Map.delete("outcome")

        # The answer applies; request 2 follows, and its record meets the winner.
        assert {:error, :integrity_failure} =
                 RunEngine.input(
                   engine,
                   "answer",
                   answer,
                   verified(%{occurrence: {1, 0}, verified_person: "person", actual: 0})
                 )

        assert view(engine).reconciliation == :integrity_failure
      end
    end
  end

  describe "unfinished_replacement_recovery" do
    test "v2 ready wait_event fault: all four callers and accept_local_work_input resume recovery before taking their own input, without repeating recovery records" do
      for caller <- [:input, :control, :outside_event, :accept_local_work] do
        run_v2_recovery_caller(caller)
      end
    end

    test "v1 pending resource fault: input, control and v1 local_work delivery resume recovery before taking their own input, without repeating recovery records" do
      for caller <- [:input, :control, :v1_local_work] do
        run_v1_recovery_caller(caller)
      end
    end

    test "between failed recovery and the next call, a pending outbox item resumes recovery first without halting delivery_unknown" do
      for clear_before_outbox <- [false, true] do
        {c, engine, head_fault} = start_v2_faulty([action("w2", "wait_event")])

        assert {:error, :source_unavailable} =
                 RunEngine.input(engine, "start", start_input_v2(), verified())

        {:ok, [pending | _]} = Elzoo.Outbox.pending(c.store, c.prefix, 64)
        item = struct(Elzoo.Outbox.Item, pending)

        assert :ok = DynamicUnits.stop(c.directory, c.prefix)

        assert {:error, :source_unavailable} =
                 RunEngine.input(engine, "fail-call", Map.put(wake(), "version", 2), verified())

        refute "fail-call" in input_ids(c)

        if clear_before_outbox, do: Agent.update(head_fault, fn _ -> :ok end)
        send(engine, item)
        _ = view(engine)
        assert view(engine).reconciliation == nil

        if clear_before_outbox do
          assert wait_for(engine, &(&1.slots[{1, 0}].phase == :waiting)).reconciliation == nil
          assert {:ok, []} = Elzoo.Outbox.pending(c.store, c.prefix, 64)
          assert [_] = event_activations(c)
        else
          assert [_ | _] = elem(Elzoo.Outbox.pending(c.store, c.prefix, 64), 1)
          Agent.update(head_fault, fn _ -> :ok end)
        end

        assert {:ok, :applied} =
                 RunEngine.input(engine, "next-call", Map.put(wake(), "version", 2), verified())

        assert [_] = event_activations(c)
        assert "next-call" in input_ids(c)
        assert activation_sequence(c) < input_sequence(c, "next-call")
        assert view(engine).reconciliation == nil
      end
    end

    test "outbox item hitting a replacement recovery failure keeps the live replacement PID and unfinished recovery" do
      {c, engine, head_fault} =
        start_v2_faulty([action("slow", "local_work"), action("w2", "wait_event")])

      parent = self()

      bindings =
        Map.update!(
          c.opts[:bindings],
          "local_work",
          &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
        )

      GenServer.stop(engine)

      c2 =
        fixture(
          protocol_version: 2,
          event_source: c.opts[:event_source],
          pattern: c.opts[:pattern],
          bindings: bindings
        )

      engine = start(c2)

      assert {:error, :source_unavailable} =
               RunEngine.input(engine, "start", start_input_v2(), verified())

      assert_receive {:local_started, task}, 5_000
      {:ok, [pending | _]} = Elzoo.Outbox.pending(c2.store, c2.prefix, 64)
      item = struct(Elzoo.Outbox.Item, pending)

      assert :ok = DynamicUnits.stop(c2.directory, c2.prefix)
      send(engine, item)
      # ELZ-482: the replacement keeps the local work that this engine holds.
      assert view(engine).reconciliation == nil
      assert view(engine).slots[{1, 0}].phase == :running
      {:ok, replacement_pid} = DynamicUnits.find(c2.directory, c2.prefix)
      assert Process.alive?(replacement_pid)
      assert :sys.get_state(engine).unit == replacement_pid

      Agent.update(head_fault, fn _ -> :ok end)

      assert {:ok, :applied} =
               RunEngine.input(engine, "next-call", Map.put(wake(), "version", 2), verified())

      assert [_] = event_activations(c2)
      assert local_restart_ids(c2) == []
      assert activation_sequence(c2) < input_sequence(c2, "next-call")

      send(task, :finish)

      assert wait_for(engine, &(&1.slots[{1, 0}].phase == :settled)).slots[{1, 0}].outcome ==
               "completed"
    end

    test "a local_work task started by the replacement Unit before the failure settles by its actual outcome both after recovery and when arriving while the fault persists" do
      unless Process.whereis(:run_engine_observer) == self(),
        do: Process.register(self(), :run_engine_observer)

      for arrive_while_fault_persists <- [false, true] do
        parent = self()
        payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}

        head_fault = start_supervised!({Agent, fn -> :ok end}, id: make_ref())

        source = %{
          id: "events",
          version: 1,
          head: fn _ ->
            case Agent.get(head_fault, & &1) do
              :ok -> {:ok, %{revision: 0, low_water: 0}}
              :fail -> {:error, :unavailable}
            end
          end,
          read: fn _, _ -> {:error, :not_found} end
        }

        script = [
          request_v2([action("open", "resource_open", payload)]),
          request_v2([action("slow", "local_work"), action("w2", "wait_event")])
        ]

        c =
          fixture(
            protocol_version: 2,
            event_source: source,
            pattern: {TestPattern, :scripted, %{name: "root", script: script}}
          )

        {owner, bindings} = resource(c)

        bindings =
          Map.update!(
            bindings,
            "local_work",
            &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
          )

        engine = start(c, resources: %{"document" => owner}, bindings: bindings)
        assert {:ok, :applied} = RunEngine.input(engine, "start", start_input_v2(), verified())
        assert_receive {:effect_started, opening, _}, 5_000

        assert :ok = DynamicUnits.stop(c.directory, c.prefix)

        assert {:ok, _} =
                 Elzoo.RunResource.command(owner, %{
                   id: "opened",
                   at_ms: 2_000,
                   body:
                     {:observed, ["tenant", "account", "effect", "publish", "open"],
                      {:completed, %{opened_at_ms: 2_000}}}
                 })

        Agent.update(head_fault, fn _ -> :fail end)

        assert {:error, :source_unavailable} =
                 RunEngine.input(engine, "trig", Map.put(wake(), "version", 2), verified())

        assert_receive {:local_started, task}, 5_000
        refute "trig" in input_ids(c)
        assert view(engine).slots[{2, 0}].phase == :running
        assert view(engine).reconciliation == nil

        local_id = stable_id("local:", {1, "run", {2, 0}})

        if arrive_while_fault_persists do
          task_ref = Process.monitor(task)
          send(task, :finish)
          assert_receive {:DOWN, ^task_ref, :process, ^task, :normal}, 5_000
          wait_for_buffered_local(engine, local_id)
          assert view(engine).reconciliation == nil
          assert view(engine).slots[{2, 0}].phase == :running
          refute local_id in input_ids(c)

          Agent.update(head_fault, fn _ -> :ok end)

          assert {:ok, :applied} =
                   RunEngine.input(engine, "next-call", Map.put(wake(), "version", 2), verified())

          assert view(engine).slots[{2, 0}].phase == :settled
          assert view(engine).slots[{2, 0}].outcome == "completed"
          assert local_id in input_ids(c)
          assert activation_sequence(c) < input_sequence(c, local_id)
          assert input_sequence(c, local_id) < input_sequence(c, "next-call")
        else
          Agent.update(head_fault, fn _ -> :ok end)

          assert {:ok, :applied} =
                   RunEngine.input(engine, "next-call", Map.put(wake(), "version", 2), verified())

          assert view(engine).slots[{2, 0}].phase == :running
          send(task, :finish)
          slot = wait_for(engine, &(&1.slots[{2, 0}].phase == :settled)).slots[{2, 0}]
          assert slot.outcome == "completed"
          assert local_id in input_ids(c)
        end

        send(opening, {:result, %{}})
      end
    end

    test "a kept local_work outcome survives a second replacement Unit before the recovery finishes, and settles by its actual outcome" do
      parent = self()
      payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}
      head_fault = start_supervised!({Agent, fn -> :ok end}, id: make_ref())

      source = %{
        id: "events",
        version: 1,
        head: fn _ ->
          case Agent.get(head_fault, & &1) do
            :ok -> {:ok, %{revision: 0, low_water: 0}}
            :fail -> {:error, :unavailable}
          end
        end,
        read: fn _, _ -> {:error, :not_found} end
      }

      script = [
        request_v2([action("open", "resource_open", payload)]),
        request_v2([action("slow", "local_work"), action("w2", "wait_event")])
      ]

      c =
        fixture(
          protocol_version: 2,
          max_concurrency: 1,
          event_source: source,
          pattern: {TestPattern, :scripted, %{name: "root", script: script}}
        )

      {owner, bindings} = resource(c)

      bindings =
        Map.update!(
          bindings,
          "local_work",
          &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
        )

      engine = start(c, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = RunEngine.input(engine, "start", start_input_v2(), verified())
      assert_receive {:effect_started, opening, _}, 5_000

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "opened",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      # The open's outcome starts `slow`; its drain then fails at the wait_event's source.
      Agent.update(head_fault, fn _ -> :fail end)

      assert {:error, :source_unavailable} =
               RunEngine.input(engine, "trig", Map.put(wake(), "version", 2), verified())

      assert_receive {:local_started, task}, 5_000
      assert view(engine).slots[{2, 0}].phase == :running

      # A first replacement: its recovery fails at the source, and the task's outcome,
      # which arrives meanwhile, is kept.
      assert :ok = DynamicUnits.stop(c.directory, c.prefix)

      assert {:error, :source_unavailable} =
               RunEngine.input(engine, "fail-1", Map.put(wake(), "version", 2), verified())

      local_id = stable_id("local:", {1, "run", {2, 0}})
      task_ref = Process.monitor(task)
      send(task, :finish)
      assert_receive {:DOWN, ^task_ref, :process, ^task, :normal}, 5_000
      wait_for_buffered_local(engine, local_id)

      # A second replacement before that recovery finishes: the kept outcome stays kept,
      # and no local_restart loss is recorded for the work that this engine held.
      assert :ok = DynamicUnits.stop(c.directory, c.prefix)

      assert {:error, :source_unavailable} =
               RunEngine.input(engine, "fail-2", Map.put(wake(), "version", 2), verified())

      assert Enum.any?(:sys.get_state(engine).pending_local, fn {id, _} -> id == local_id end)
      assert view(engine).slots[{2, 0}].phase == :running
      refute local_id in input_ids(c)
      assert local_restart_ids(c) == []

      Agent.update(head_fault, fn _ -> :ok end)

      assert {:ok, :applied} =
               RunEngine.input(engine, "next-call", Map.put(wake(), "version", 2), verified())

      assert view(engine).slots[{2, 0}].outcome == "completed"
      assert local_id in input_ids(c)
      assert input_sequence(c, local_id) < input_sequence(c, "next-call")
      assert local_restart_ids(c) == []
      send(opening, {:result, %{}})
    end

    test "same-Unit non-halting failure after a committed Run view keeps status/1 showing the committed view, and a halt in the same position shows the halt" do
      payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}

      c =
        fixture(
          budget_rule: :pause,
          pattern:
            {TestPattern, :step, %{requests: [request([action("open", "resource_open", payload)])]}}
        )

      {owner, bindings} = resource(c)
      engine = start(c, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}, 5_000
      assert view(engine).attempt_id == "attempt"

      {:ok, run_view_status} = Run.status(c.run, "run")

      assert {:ok, rev, _} =
               Run.command(c.run, %{
                 kind: :begin_attempt,
                 run_id: "run",
                 attempt_id: "second",
                 expected_revision: run_view_status.revision
               })

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "opened",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      Agent.update(c.context, &Map.put(&1, :pause_deadline, 1_000))

      assert {:error, :pause_deadline_required} =
               RunEngine.input(engine, "wake-fail", wake(), verified(%{attempt_id: "second"}))

      assert "run:#{rev}" in input_ids(c)
      refute "wake-fail" in input_ids(c)
      assert %{attempt_id: "second", reconciliation: nil} = view(engine)
      send(opening, {:result, %{}})

      # Halt in the same position (winner read fails after input_id_conflict in sync_run/1).
      {_, engine2, _store2} = conflict(&earlier_view/2, :unavailable)
      assert {:error, :unavailable} = RunEngine.input(engine2, "wake-halt", wake(), verified())
      assert %{reconciliation: :unavailable} = view(engine2)
    end

    test "buffered local_work result is preserved when flush_pending_local hits repeated persistent journal read failures after recovery drain" do
      unless Process.whereis(:run_engine_observer) == self(),
        do: Process.register(self(), :run_engine_observer)

      parent = self()
      payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}
      head_fault = start_supervised!({Agent, fn -> :ok end}, id: make_ref())

      script = [
        request_v2([action("open", "resource_open", payload)]),
        request_v2([action("slow", "local_work"), action("w2", "wait_event")])
      ]

      c =
        fixture(
          protocol_version: 2,
          pattern: {TestPattern, :scripted, %{name: "root", script: script}}
        )

      store = ReadFaultStore.new(c.store)

      source = %{
        id: "events",
        version: 1,
        head: fn _ ->
          case Agent.get_and_update(head_fault, fn
                 :arm_flush_unavailable -> {:arm_flush_unavailable, :ok}
                 other -> {other, other}
               end) do
            :ok ->
              {:ok, %{revision: 0, low_water: 0}}

            :arm_flush_unavailable ->
              ReadFaultStore.fail_all_scans(store, :unavailable)
              {:ok, %{revision: 0, low_water: 0}}

            :fail ->
              {:error, :unavailable}
          end
        end,
        read: fn _, _ -> {:error, :not_found} end
      }

      {owner, bindings} = resource(c)

      bindings =
        Map.update!(
          bindings,
          "local_work",
          &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
        )

      engine =
        start(c,
          store: store,
          event_source: source,
          resources: %{"document" => owner},
          bindings: bindings
        )

      assert {:ok, :applied} = RunEngine.input(engine, "start", start_input_v2(), verified())
      assert_receive {:effect_started, opening, _}, 5_000

      try do
        assert :ok = DynamicUnits.stop(c.directory, c.prefix)

        assert {:ok, _} =
                 Elzoo.RunResource.command(owner, %{
                   id: "opened",
                   at_ms: 2_000,
                   body:
                     {:observed, ["tenant", "account", "effect", "publish", "open"],
                      {:completed, %{opened_at_ms: 2_000}}}
                 })

        Agent.update(head_fault, fn _ -> :fail end)

        assert {:error, :source_unavailable} =
                 RunEngine.input(engine, "trig", Map.put(wake(), "version", 2), verified())

        assert_receive {:local_started, task}, 5_000
        local_id = stable_id("local:", {1, "run", {2, 0}})

        task_ref = Process.monitor(task)
        send(task, :finish)
        assert_receive {:DOWN, ^task_ref, :process, ^task, :normal}, 5_000
        wait_for_buffered_local(engine, local_id)

        assert [{^local_id, pending}] = :sys.get_state(engine).pending_local

        # Trace only this engine's flush entry and exact local outcome lookup.
        :erlang.trace(engine, true, [:call, {:tracer, self()}])
        flush = {Elzoo.RunEngine.Coordinator, :flush_pending_local, 1}
        lookup = {Elzoo.RunEngine.Coordinator, :find_input_fenced, 2}
        caller = {RunEngine, :handle_call, 3}
        :erlang.trace_pattern(flush, true, [:local])
        :erlang.trace_pattern(lookup, [{[:_, local_id], [], [{:return_trace}]}], [:local])

        :erlang.trace_pattern(
          caller,
          [{[{:input, :_, :_, :_}, :_, :_], [], [{:return_trace}]}],
          [:local]
        )

        on_exit(fn ->
          :erlang.trace_pattern(flush, false, [:local])
          :erlang.trace_pattern(lookup, false, [:local])
          :erlang.trace_pattern(caller, false, [:local])
        end)

        # Recovery drain succeeds (activating w2), then source.head arms a persistent
        # read fault for flush_pending_local's find_input_fenced lookup.
        Agent.update(head_fault, fn _ -> :arm_flush_unavailable end)
        input = Map.put(wake(), "version", 2)
        context = verified()

        assert {:error, :source_unavailable} = RunEngine.input(engine, "next-1", input, context)
        assert_failed_local_flush(engine, "next-1", local_id, pending)
        assert ReadFaultStore.armed?(store)
        refute "next-1" in input_ids(c)
        refute local_id in input_ids(c)
        assert [activation] = event_activations(c)
        assert view(engine).reconciliation == nil
        assert view(engine).slots[{2, 0}].phase == :running
        assert :sys.get_state(engine).pending_local == [{local_id, pending}]
        assert Process.alive?(engine)
        refute_received {:local_started, _}

        assert {:error, :source_unavailable} = RunEngine.input(engine, "next-2", input, context)
        assert_failed_local_flush(engine, "next-2", local_id, pending)
        assert ReadFaultStore.armed?(store)
        assert Process.alive?(engine)
        refute "next-1" in input_ids(c)
        refute "next-2" in input_ids(c)
        refute local_id in input_ids(c)
        assert event_activations(c) == [activation]
        assert view(engine).reconciliation == nil
        assert view(engine).slots[{2, 0}].phase == :running
        assert :sys.get_state(engine).pending_local == [{local_id, pending}]
        refute_received {:local_started, _}

        :erlang.trace(engine, false, [:call])
        :erlang.trace_pattern(flush, false, [:local])
        :erlang.trace_pattern(lookup, false, [:local])
        :erlang.trace_pattern(caller, false, [:local])
        ReadFaultStore.clear_fault(store)

        assert {:ok, :applied} = RunEngine.input(engine, "next-1", input, context)
        assert {:ok, :applied} = RunEngine.input(engine, "next-2", input, context)
        assert view(engine).slots[{2, 0}].phase == :settled
        assert view(engine).slots[{2, 0}].outcome == "completed"
        assert :sys.get_state(engine).pending_local == []

        assert Enum.filter(input_ids(c), &(&1 in [local_id, "next-1", "next-2"])) ==
                 [local_id, "next-1", "next-2"]

        assert input_sequence(c, local_id) < input_sequence(c, "next-1")
        assert input_sequence(c, "next-1") < input_sequence(c, "next-2")
        assert event_activations(c) == [activation]
        refute_received {:local_started, _}
      after
        send(opening, {:result, %{}})
      end
    end

    test "unfinished_replacement_recovery with an approved queued resource_use behind an active predecessor dispatches the queued use once the predecessor completes" do
      unless Process.whereis(:run_engine_observer) == self(),
        do: Process.register(self(), :run_engine_observer)

      open_payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}
      use_payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{"step" => 2}}
      queued_payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{"step" => 3}}
      open_act = action("open", "resource_open", open_payload)
      using_act = action("using", "resource_use", use_payload)
      queued_act = action("queued", "resource_use", queued_payload)
      wait_act = action("w2", "wait_event")
      head_fault = start_supervised!({Agent, fn -> :ok end}, id: make_ref())

      source = %{
        id: "events",
        version: 1,
        head: fn _ ->
          case Agent.get(head_fault, & &1) do
            :ok -> {:ok, %{revision: 0, low_water: 0}}
            :fail -> {:error, :unavailable}
          end
        end,
        read: fn _, _ -> {:error, :not_found} end
      }

      c =
        fixture(
          protocol_version: 2,
          event_source: source,
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 request_v2([open_act]),
                 request_v2([using_act, queued_act, wait_act])
               ]
             }}
        )

      require_approval(c)
      {owner, bindings} = resource(c)
      bindings = Map.update!(bindings, "wait_event", &%{&1 | effect_class: "publish"})
      engine = start(c, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = RunEngine.input(engine, "start", start_input_v2(), verified())

      {:ok, run} = Run.status(c.run, "run")
      open_req = Enum.find(run.approvals, &(elem(&1.request_key, 1) == "open")).request_key

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "consent-open",
                 %{
                   kind: :approval_evidence,
                   request_key: open_req,
                   evidence: Map.put(consent(open_req), :evidence_id, "consent-open")
                 },
                 verified()
               )

      assert_receive {:effect_started, opening, _}, 5_000

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "opened",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      assert {:ok, :applied} =
               RunEngine.input(engine, "opened", Map.put(wake(), "version", 2), verified())

      {:ok, run2} = Run.status(c.run, "run")
      using_req = Enum.find(run2.approvals, &(elem(&1.request_key, 1) == "using")).request_key
      queued_req = Enum.find(run2.approvals, &(elem(&1.request_key, 1) == "queued")).request_key
      w2_req = Enum.find(run2.approvals, &(elem(&1.request_key, 1) == "w2")).request_key

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "consent-using",
                 %{
                   kind: :approval_evidence,
                   request_key: using_req,
                   evidence: Map.put(consent(using_req), :evidence_id, "consent-using")
                 },
                 verified()
               )

      assert_receive {:effect_started, using, _}, 5_000

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "consent-queued",
                 %{
                   kind: :approval_evidence,
                   request_key: queued_req,
                   evidence: Map.put(consent(queued_req), :evidence_id, "consent-queued")
                 },
                 verified()
               )

      refute_receive {:effect_started, _, _}
      assert view(engine).slots[{2, 1}].phase == :running

      Agent.update(head_fault, fn _ -> :fail end)

      assert {:error, :source_unavailable} =
               RunEngine.control(
                 engine,
                 "consent-w2",
                 %{
                   kind: :approval_evidence,
                   request_key: w2_req,
                   evidence: Map.put(consent(w2_req), :evidence_id, "consent-w2")
                 },
                 verified()
               )

      # Stop Unit so the next call runs replacement recovery and hits :drain failure while
      # "queued" is approved and queued behind "using".
      assert :ok = DynamicUnits.stop(c.directory, c.prefix)

      assert {:error, :source_unavailable} =
               RunEngine.input(engine, "trig", Map.put(wake(), "version", 2), verified())

      assert view(engine).reconciliation == nil

      # Complete predecessor "using" on RunResource while recovery is unfinished, then heal source.
      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "used",
                 at_ms: 2_001,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "using"],
                    {:completed, %{}}}
               })

      Agent.update(head_fault, fn _ -> :ok end)

      assert {:ok, :applied} =
               RunEngine.input(engine, "after-used", Map.put(wake(), "version", 2), verified())

      assert_receive {:effect_started, queued, %{arguments: args}}, 5_000
      assert Jason.decode!(args)["data"]["step"] == 3
      refute_receive {:effect_started, _, _}

      send(opening, {:result, %{}})
      send(using, {:result, %{}})
      send(queued, {:result, %{}})
    end
  end

  defp assert_failed_local_flush(engine, caller_id, local_id, pending) do
    delivered = :erlang.trace_delivered(engine)
    events = local_flush_events(engine, delivered, [])

    assert [{:call, {RunEngine, :handle_call, [{:input, ^caller_id, _, _}, _, _]}} | during_call] =
             Enum.drop_while(events, fn
               {:call, {RunEngine, :handle_call, [{:input, ^caller_id, _, _}, _, _]}} -> false
               _ -> true
             end)

    {during_call, after_call} =
      Enum.split_while(during_call, fn
        {:return_from, {RunEngine, :handle_call, 3}, _} -> false
        _ -> true
      end)

    assert [
             {:return_from, {RunEngine, :handle_call, 3},
              {:reply, {:error, :source_unavailable}, _}}
             | _
           ] = after_call

    assert Enum.any?(Enum.chunk_every(during_call, 3, 1, :discard), fn
             [
               {:call,
                {Elzoo.RunEngine.Coordinator, :flush_pending_local,
                 [%{pending_local: [{^local_id, ^pending}]}]}},
               {:call, {Elzoo.RunEngine.Coordinator, :find_input_fenced, [_, ^local_id]}},
               {:return_from, {Elzoo.RunEngine.Coordinator, :find_input_fenced, 2},
                {:error, :source_unavailable}}
             ] ->
               true

             _ ->
               false
           end)
  end

  # Consume the exact engine's trace batch in arrival order up to the delivery
  # marker, so no trace left by the first rejection can satisfy the second.
  defp local_flush_events(engine, delivered, acc) do
    receive do
      {:trace, ^engine, :call, mfa} ->
        local_flush_events(engine, delivered, [{:call, mfa} | acc])

      {:trace, ^engine, :return_from, mfa, reply} ->
        local_flush_events(engine, delivered, [{:return_from, mfa, reply} | acc])

      {:trace_delivered, ^engine, ^delivered} ->
        Enum.reverse(acc)
    after
      5_000 -> flunk("engine trace delivery marker missing")
    end
  end

  defp wait_for_buffered_local(engine, local_id, left \\ 200)

  defp wait_for_buffered_local(_engine, local_id, 0),
    do: flunk("local_work #{local_id} was not buffered")

  defp wait_for_buffered_local(engine, local_id, left) do
    if Enum.any?(:sys.get_state(engine).pending_local, fn {id, _} -> id == local_id end) do
      :ok
    else
      Process.sleep(5)
      wait_for_buffered_local(engine, local_id, left - 1)
    end
  end

  defp run_v2_recovery_caller(caller) do
    parent = self()
    head_fault = start_supervised!({Agent, fn -> :ok end}, id: make_ref())

    {requests, work_override} =
      case caller do
        :input ->
          {[request_v2([action("w2", "wait_event")])], nil}

        :control ->
          {[request_v2([action("ask", "ask_person"), action("w2", "wait_event")])], nil}

        :outside_event ->
          {[request_v2([action("w1", "wait_event"), action("w2", "wait_event")])], nil}

        :accept_local_work ->
          {[request_v2([action("slow", "local_work"), action("w2", "wait_event")])],
           fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end}
      end

    read = start_supervised!({Agent, fn -> nil end}, id: make_ref())

    source = %{
      id: "events",
      version: 1,
      head: fn _ ->
        case Agent.get_and_update(head_fault, fn
               :ok -> {:ok, :ok}
               :fail -> {{:error, :unavailable}, :fail}
               {:fail_after, 0} -> {{:error, :unavailable}, :fail}
               {:fail_after, n} -> {:ok, {:fail_after, n - 1}}
             end) do
          :ok -> {:ok, %{revision: 1, low_water: 0}}
          err -> err
        end
      end,
      read: fn _, _ -> Agent.get(read, & &1) || {:error, :not_found} end
    }

    c =
      fixture(
        protocol_version: 2,
        event_source: source,
        pattern: {TestPattern, :step, %{requests: requests}}
      )

    store = ReadFaultStore.new(c.store)

    bindings =
      if work_override,
        do: Map.update!(c.opts[:bindings], "local_work", &Map.put(&1, :work, work_override)),
        else: c.opts[:bindings]

    engine = start(c, store: store, bindings: bindings)

    case caller do
      :outside_event ->
        Agent.update(head_fault, fn _ -> {:fail_after, 1} end)

        assert {:error, :source_unavailable} =
                 RunEngine.input(engine, "start", start_input_v2(), verified())

        assert view(engine).slots[{1, 0}].phase == :waiting
        assert view(engine).slots[{1, 1}].phase == :ready

      _ ->
        Agent.update(head_fault, fn _ -> :fail end)

        assert {:error, :source_unavailable} =
                 RunEngine.input(engine, "start", start_input_v2(), verified())
    end

    task =
      if caller == :accept_local_work do
        assert_receive {:local_started, task}, 5_000
        task
      end

    assert :ok = DynamicUnits.stop(c.directory, c.prefix)

    {fail_id, next_id} =
      case caller do
        :input ->
          assert {:error, :source_unavailable} =
                   RunEngine.input(engine, "fail-in", Map.put(wake(), "version", 2), verified())

          {"fail-in", "next-in"}

        :control ->
          assert {:error, :source_unavailable} =
                   RunEngine.control(
                     engine,
                     "fail-ctrl",
                     %{kind: :pause, pause_deadline: 50_000},
                     verified()
                   )

          {"fail-ctrl", "next-ctrl"}

        :outside_event ->
          scope = %{tenant: "tenant", principal: "principal", run_id: "run"}
          limits = %{max_records: 65_536, max_bytes: 536_870_912}
          {:ok, %{waits: [wait | _]}} = RunEngine.event_waits(engine, scope, limits)
          payload = %{"accepted" => true}

          event = %{
            id: "event-1",
            source_id: wait.source_id,
            correlation_id: wait.correlation_id,
            sequence: 2,
            schema_id: "result",
            schema_version: 1,
            payload: payload
          }

          Agent.update(read, fn _ -> {:ok, %{head: %{revision: 2, low_water: 0}, event: event}} end)

          outside_input = %{
            "type" => "input",
            "version" => 2,
            "kind" => "outside_event",
            "action_id" => wait.action_id,
            "source_id" => wait.source_id,
            "correlation_id" => wait.correlation_id,
            "event_id" => "event-1",
            "schema_id" => "result",
            "schema_version" => 1,
            "payload" => payload
          }

          outside_context =
            verified(%{occurrence: wait.occurrence, actual: 0, dispatch: "not_dispatched"})

          assert {:error, :source_unavailable} =
                   RunEngine.input(engine, "fail-ev", outside_input, outside_context)

          {"fail-ev", {"next-ev", outside_input, outside_context}}

        # ELZ-482: the replacement keeps the task that this engine holds, so its outcome
        # is kept until the recovery finishes, with no local_restart loss.
        :accept_local_work ->
          local_id = stable_id("local:", {1, "run", {1, 0}})
          send(task, :finish)
          wait_for_buffered_local(engine, local_id)
          assert view(engine).slots[{1, 0}].phase == :running
          {local_id, "next-after-local"}
      end

    refute fail_id in input_ids(c)
    assert view(engine).reconciliation == nil

    Agent.update(head_fault, fn _ -> :ok end)

    case caller do
      :control ->
        assert {:ok, :applied} =
                 RunEngine.control(
                   engine,
                   next_id,
                   %{kind: :pause, pause_deadline: 50_000},
                   verified()
                 )

        assert next_id in input_ids(c)
        assert activation_sequence(c) < input_sequence(c, next_id)

      :outside_event ->
        {ev_id, outside_input, outside_context} = next_id
        assert {:ok, :applied} = RunEngine.input(engine, ev_id, outside_input, outside_context)
        assert ev_id in input_ids(c)
        assert Enum.count(event_activations(c)) == 2
        assert List.last(event_activations(c)).sequence < input_sequence(c, ev_id)

      _ ->
        assert {:ok, :applied} =
                 RunEngine.input(engine, next_id, Map.put(wake(), "version", 2), verified())

        assert next_id in input_ids(c)
        assert [_] = event_activations(c)
        assert activation_sequence(c) < input_sequence(c, next_id)
    end

    if caller == :accept_local_work do
      assert local_restart_ids(c) == []
      assert view(engine).slots[{1, 0}].outcome == "completed"
      assert fail_id in input_ids(c)
      assert input_sequence(c, fail_id) < input_sequence(c, next_id)
    end

    assert view(engine).reconciliation == nil
  end

  defp run_v1_recovery_caller(caller) do
    parent = self()
    payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}

    actions =
      case caller do
        :input -> [action("open", "resource_open", payload)]
        :control -> [action("open", "resource_open", payload), action("ask", "ask_person")]
        :v1_local_work -> [action("open", "resource_open", payload), action("slow", "local_work")]
      end

    c =
      fixture(
        budget_rule: :pause,
        pattern: {TestPattern, :step, %{requests: [request(actions)]}}
      )

    {owner, bindings} = resource(c)

    bindings =
      if caller == :v1_local_work do
        Map.update!(
          bindings,
          "local_work",
          &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
        )
      else
        bindings
      end

    engine = start(c, resources: %{"document" => owner}, bindings: bindings)
    assert {:ok, :applied} = send_input(engine)
    assert_receive {:effect_started, opening, _}, 5_000

    task =
      if caller == :v1_local_work do
        assert_receive {:local_started, task}, 5_000
        task
      end

    assert :ok = DynamicUnits.stop(c.directory, c.prefix)

    assert {:ok, _} =
             Elzoo.RunResource.command(owner, %{
               id: "opened",
               at_ms: 2_000,
               body:
                 {:observed, ["tenant", "account", "effect", "publish", "open"],
                  {:completed, %{opened_at_ms: 2_000}}}
             })

    Agent.update(c.context, &Map.put(&1, :pause_deadline, 1_000))

    {fail_id, next_id} =
      case caller do
        :input ->
          assert {:error, :pause_deadline_required} =
                   RunEngine.input(engine, "fail-v1-in", wake(), verified())

          {"fail-v1-in", "next-v1-in"}

        :control ->
          assert {:error, :pause_deadline_required} =
                   RunEngine.control(
                     engine,
                     "fail-v1-ctrl",
                     %{kind: :pause, pause_deadline: 50_000},
                     verified()
                   )

          {"fail-v1-ctrl", "next-v1-ctrl"}

        # ELZ-482: the held task's outcome is kept until the recovery finishes.
        :v1_local_work ->
          local_id = stable_id("local:", {1, "run", {1, 1}})
          send(task, :finish)
          wait_for_buffered_local(engine, local_id)
          assert view(engine).slots[{1, 1}].phase == :running
          {local_id, "next-v1-after-local"}
      end

    refute fail_id in input_ids(c)
    during_fail_cursors = length(resource_cursor_rows(c))
    assert view(engine).reconciliation == nil

    Agent.update(c.context, &Map.put(&1, :pause_deadline, 50_000))

    case caller do
      :control ->
        assert {:ok, :applied} =
                 RunEngine.control(
                   engine,
                   next_id,
                   %{kind: :pause, pause_deadline: 50_000},
                   verified()
                 )

      _ ->
        assert {:ok, :applied} = RunEngine.input(engine, next_id, wake(), verified())
    end

    assert next_id in input_ids(c)
    cursors = resource_cursor_rows(c)
    assert length(cursors) > during_fail_cursors
    cursor_seqs = Enum.map(cursors, &decode_cursor_sequence/1)
    assert Enum.uniq(cursor_seqs) == cursor_seqs
    assert Enum.at(cursors, during_fail_cursors).sequence < input_sequence(c, next_id)

    if caller == :v1_local_work do
      assert local_restart_ids(c) == []
      assert view(engine).slots[{1, 1}].outcome == "completed"
      assert fail_id in input_ids(c)
      assert input_sequence(c, fail_id) < input_sequence(c, next_id)
    end

    send(opening, {:result, %{}})
  end

  defp start_v2_faulty(actions) do
    head_fault = start_supervised!({Agent, fn -> :fail end}, id: make_ref())

    source = %{
      id: "events",
      version: 1,
      head: fn _ ->
        case Agent.get(head_fault, & &1) do
          :ok -> {:ok, %{revision: 0, low_water: 0}}
          :fail -> {:error, :unavailable}
        end
      end,
      read: fn _, _ -> {:error, :not_found} end
    }

    c =
      fixture(
        protocol_version: 2,
        event_source: source,
        pattern: {TestPattern, :step, %{requests: [request_v2(actions)]}}
      )

    engine = start(c)
    {c, engine, head_fault}
  end

  defp event_activations(c) do
    for row <- rows(c), row.kind == "input" do
      {1, {_id, record}} = :erlang.binary_to_term(row.payload, [:safe])
      if is_map(record) and Map.get(record, :kind) == :event_activation, do: row
    end
    |> Enum.reject(&is_nil/1)
  end

  defp activation_sequence(c), do: List.last(event_activations(c)).sequence

  defp resource_cursor_rows(c) do
    for row <- rows(c), row.kind == "input" do
      {1, {_id, record}} = :erlang.binary_to_term(row.payload, [:safe])
      if is_map(record) and Map.get(record, :kind) == :resource_cursor, do: row
    end
    |> Enum.reject(&is_nil/1)
  end

  defp decode_cursor_sequence(row) do
    {1, {_id, %{kind: :resource_cursor, sequence: seq}}} =
      :erlang.binary_to_term(row.payload, [:safe])

    seq
  end

  defp local_restart_ids(c) do
    for row <- rows(c), row.kind == "input" do
      {1, {id, record}} = :erlang.binary_to_term(row.payload, [:safe])

      if is_binary(id) and String.starts_with?(id, "out:") and is_map(record) and
           Map.get(record, :kind) == :protocol and
           get_in(record, [:input, "payload", "reason"]) == "local_restart",
         do: id
    end
    |> Enum.reject(&is_nil/1)
  end

  defp input_sequence(c, target_id) do
    Enum.find_value(rows(c), fn row ->
      if row.kind == "input" do
        {1, {id, _}} = :erlang.binary_to_term(row.payload, [:safe])
        if id == target_id, do: row.sequence
      end
    end)
  end

  # The engine reads its journal through the fault Store; the Unit writes through the
  # plain one.
  defp start_faulty(c, overrides \\ []) do
    store = ReadFaultStore.new(c.store)
    {start(c, Keyword.put(overrides, :store, store)), store}
  end

  # The engine has a Run view to commit under "run:<revision>" at its next call, and
  # `winner.(id, earlier_revision)` is already committed under that ID, so
  # DurableUnit.step/3 answers :input_id_conflict and the engine reads the winner (after
  # `fault`, if any). The winner leaves the Run revision of the state below the owner's,
  # so the engine commits its Run view whatever state it holds.
  defp conflict(winner, fault \\ nil) do
    c = fixture()
    {engine, store} = start_faulty(c)
    assert {:ok, :applied} = send_input(engine)
    {:ok, owner} = Run.status(c.run, "run")
    id = "run:#{move_owner_revision(c, "other")}"
    {module, _} = c.store
    page = module.read(c.store, c.prefix, 1, 1_000)
    {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
    assert {:ok, :applied} = DurableUnit.step(unit, id, winner.(id, owner.revision))

    case fault do
      nil ->
        :ok

      :without_winner ->
        # Every sequence up to the head, low-water zero, and no record of the ID.
        {:ok, rows, %{revision: revision, low_water: 0}} = page
        assert Enum.map(rows, & &1.sequence) == Enum.to_list(1..revision)
        refute id in ids(rows)
        ReadFaultStore.fail_next_scan(store, {:page, page})

      fault ->
        ReadFaultStore.fail_next_scan(store, fault)
    end

    {c, engine, store}
  end

  defp earlier_view(_id, revision), do: run_view(revision, 1)

  # A Run view record of `revision`, as the engine writes it in protocol `version`.
  defp run_view(revision, version) do
    %{
      version: version,
      kind: :run_view,
      view: %{
        id: "run",
        operation_id: "operation",
        current_attempt: "attempt",
        revision: revision,
        outcome: nil,
        at_ms: 2_000
      }
    }
  end

  # A gate record of `request` with no entries: it changes nothing but the classification.
  defp gate_record(version, request) do
    %{
      version: version,
      kind: :gate,
      schema_id: "elzoo.run-engine.gate-verdict",
      schema_version: 1,
      request: request,
      entries: [],
      at_ms: 2_000
    }
  end

  # A command for another Run on the shared owner moves the owner revision.
  defp move_owner_revision(c, other) do
    {:ok, owner} = Run.status(c.run, "run")

    {:ok, revision, _} =
      Run.command(c.run, %{
        kind: :create,
        run_id: other,
        operation_id: "operation-" <> other,
        provider_refs: %{},
        expected_revision: owner.revision
      })

    revision
  end

  # The IDs of the journal's input records, in commit order.
  defp input_ids(c), do: ids(rows(c))

  defp ids(rows) do
    for row <- rows, row.kind == "input" do
      {1, {id, _}} = :erlang.binary_to_term(row.payload, [:safe])
      id
    end
  end

  defp snapshot(c) do
    {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
    DurableUnit.snapshot(unit)
  end

  defp schema_entry(id, schema) do
    port = %{"id" => id, "direction" => "input", "schema_id" => id, "schema_version" => 1}
    {:ok, compiled} = PayloadSchema.build(port, schema)

    {{id, 1},
     %{port: port, compiled: compiled, digest: :crypto.hash(:sha256, Jason.encode!(schema))}}
  end

  # The engine's internal record IDs (its stable_id/2).
  defp stable_id(prefix, value) do
    bytes = :erlang.term_to_binary(value, [:deterministic, {:minor_version, 2}])
    prefix <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  end

  describe "corrupt_payload_and_recovery_guards" do
    test "find_input_scan handles corrupt payloads, bad shapes, and non-advancing pages without crashing or looping" do
      c = fixture()
      {engine, store} = start_faulty(c)
      assert {:ok, :applied} = send_input(engine)

      for fault <- [
            :corrupt_input_payload,
            :bad_input_shape,
            :false_input_record,
            :non_advancing_page
          ] do
        id = "wake-#{fault}"
        ReadFaultStore.fail_next_scan(store, fault)
        assert {:error, :unavailable} = RunEngine.input(engine, id, wake(), verified())
        assert Process.alive?(engine)
        assert view(engine).reconciliation == nil
        assert {:ok, :applied} = RunEngine.input(engine, id, wake(), verified())
      end
    end

    test "find_input keyed lookup handles corrupt ETF payload without crashing" do
      c = fixture()
      store = Elzoo.RunEngineReadFailureTest.KeyedCorruptLookupStore.new(c.store)
      engine = start(c, store: store)
      # Commit one initial record via the Unit so head.revision > 0 and lookup/3 runs.
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      assert {:ok, :applied} = DurableUnit.step(unit, "seed-1", run_view(0, 1))

      assert {:error, :unavailable} = RunEngine.input(engine, "wake-keyed", wake(), verified())
      assert Process.alive?(engine)
      assert view(engine).reconciliation == nil
    end

    test "ack/2 halts cleanly with :storage_unknown on corrupt or unexpected Outbox.Item payload" do
      for payload <- [<<131, 0, 0>>, :erlang.term_to_binary(:unexpected), :not_a_binary] do
        c = fixture()
        engine = start(c)
        assert {:ok, :applied} = send_input(engine)

        send(engine, %Elzoo.Outbox.Item{
          idempotency_key: "corrupt-item",
          payload: payload
        })

        assert {:ok, %{reconciliation: :storage_unknown}} = RunEngine.status(engine)
        assert Process.alive?(engine)
      end
    end

    test "status/1 and deadlines/1 return {:error, :unavailable} without crashing or halting when Unit is stopped and Checkpoint.recover fails" do
      c = fixture()
      {engine, store} = start_faulty(c)
      assert {:ok, :applied} = send_input(engine)
      assert :ok = DynamicUnits.stop(c.directory, c.prefix)

      ReadFaultStore.fail_head(store, {:error, :unavailable})
      assert {:error, :unavailable} = RunEngine.status(engine)
      assert {:error, :unavailable} = RunEngine.deadlines(engine)
      assert Process.alive?(engine)

      ReadFaultStore.fail_head(store, nil)
      assert {:ok, %{reconciliation: nil}} = RunEngine.status(engine)
      assert {:ok, %{run_deadline: _}} = RunEngine.deadlines(engine)
    end
  end

  def crash_local_work, do: raise("simulated local work crash")

  describe "R9-6 coordinator and transition hardening" do
    test "pre-commit input/4 returns {:error, :unavailable} without crashing or halting when Unit dies and Checkpoint.recover fails, and post-commit drain/control halts cleanly with :storage_unknown" do
      # 1a. Pre-commit input/4: Unit dies right after original_record scan, before submit_ingress read_state_safe
      c = fixture()
      {engine, store} = start_faulty(c)
      assert {:ok, :applied} = send_input(engine)

      ReadFaultStore.fail_next_scan(store, fn reply ->
        assert :ok = DynamicUnits.stop(c.directory, c.prefix)
        ReadFaultStore.fail_head(store, {:error, :unavailable})
        reply
      end)

      assert {:error, :unavailable} = RunEngine.input(engine, "r9-precommit", wake(), verified())
      assert Process.alive?(engine)

      ReadFaultStore.fail_head(store, nil)
      assert {:ok, %{reconciliation: nil}} = RunEngine.status(engine)
      assert {:ok, :applied} = RunEngine.input(engine, "r9-precommit", wake(), verified())

      # 1b. Post-commit / recovery sync_run: Unit dies during Run.status right before read_state_or_halt
      # -> halts cleanly with :storage_unknown without crashing Coordinator.
      c2 =
        fixture(pattern: {TestPattern, :step, %{requests: [request([action("lw", "local_work")])]}})

      arm = start_supervised!({Agent, fn -> false end}, id: make_ref())

      {:ok, run_proxy} =
        GenServer.start_link(
          Elzoo.RunEngineReadFailureTest.RunStatusFaultProxy,
          %{target: c2.run, arm: arm}
        )

      {engine2, store2} = start_faulty(c2, run_owner: run_proxy)
      assert {:ok, :applied} = send_input(engine2)
      wait_for(engine2, &match?(%{phase: :settled}, &1.slots[{1, 0}]))

      Agent.update(arm, fn _ ->
        fn ->
          assert :ok = DynamicUnits.stop(c2.directory, c2.prefix)
          ReadFaultStore.fail_head(store2, {:error, :unavailable})
        end
      end)

      assert {:error, :storage_unknown} =
               RunEngine.control(
                 engine2,
                 "r9-begin-attempt",
                 %{kind: :begin_attempt, attempt_id: "attempt-2"},
                 %{}
               )

      assert Process.alive?(engine2)
      ReadFaultStore.fail_head(store2, nil)
      assert {:ok, %{reconciliation: :storage_unknown}} = RunEngine.status(engine2)
      GenServer.stop(run_proxy)
    end

    test "restarting with an omitted effect_intent binding stops cleanly with :changed_binding instead of KeyError" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("tool", "tool_call")])]}}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}, 5_000
      GenServer.stop(engine)

      opts =
        c.opts
        |> Keyword.put(:name, {:via, Registry, {Elzoo.RunEngine.TestRegistry, make_ref()}})
        |> Keyword.put(:effect_intent, %{})

      assert {:error, :changed_binding} = RunEngine.start_link(opts)
      send(provider, {:result, %{"ok" => true}})
    end

    test "admit_zero_estimate_wait enforces admits?/1 and denies record_size instead of violating @stop_room" do
      c = fixture(protocol_version: 2)
      engine = start(c)
      base = snapshot(c)
      GenServer.stop(engine)

      wait_slot = %{
        action_id: "wait-1",
        kind: "wait_event",
        callable: "root",
        attempt_id: base.control.attempt_id,
        phase: :allowed,
        verdict: %{verdict: :allow}
      }

      # Fill state with settled filler slots below the 8 MiB slots_bytes bound so `base` satisfies admits?/1,
      # then binary-search exact padding so adding zero-estimate wait facts exceeds slots_bytes / admits?/1.
      chunk = String.duplicate("a", 120_000)

      filler_slots =
        for i <- 2..65, into: %{{1, 0} => wait_slot} do
          {{i, 0},
           %{
             phase: :settled,
             kind: "local_work",
             callable: "root",
             attempt_id: base.control.attempt_id,
             pad: chunk
           }}
        end

      state = %{base | slots: filler_slots}
      assert Elzoo.RunEngine.Capacity.admits?(state)

      # Add more 120 KiB chunks while admits?/1 stays true, then binary-search exact byte padding.
      state =
        Enum.reduce(66..75, state, fn i, acc ->
          cand =
            put_in(acc.slots[{i, 0}], %{
              phase: :settled,
              kind: "local_work",
              callable: "root",
              attempt_id: base.control.attempt_id,
              pad: chunk
            })

          if Elzoo.RunEngine.Capacity.admits?(cand), do: cand, else: acc
        end)

      pad_len =
        Enum.reduce(17..0//-1, 0, fn bit, acc ->
          cand = acc + Bitwise.bsl(1, bit)

          cand_state =
            put_in(state.slots[{76, 0}], %{
              phase: :settled,
              kind: "local_work",
              callable: "root",
              attempt_id: base.control.attempt_id,
              pad: String.duplicate("z", cand)
            })

          if Elzoo.RunEngine.Capacity.admits?(cand_state), do: cand, else: acc
        end)

      state =
        put_in(state.slots[{76, 0}], %{
          phase: :settled,
          kind: "local_work",
          callable: "root",
          attempt_id: base.control.attempt_id,
          pad: String.duplicate("z", max(0, pad_len - 200))
        })

      assert Elzoo.RunEngine.Capacity.admits?(state)

      for payload_size <- [400, 2_000] do
        admission = %{
          version: 2,
          kind: :admission,
          occurrence: {1, 0},
          at_ms: 1_000,
          facts: %{
            estimate: 0,
            unit: "credits",
            deadline_ms: 50_000,
            binding_id: "wait-binding",
            binding_version: 1,
            action: %{
              "id" => "wait-1",
              "kind" => "wait_event",
              "payload" => String.duplicate("b", payload_size)
            }
          }
        }

        {:Transition, next, :none} = Elzoo.RunEngine.Transition.step(state, admission)
        assert next.slots[{1, 0}].phase == :refusing
        assert next.slots[{1, 0}].refusal == "record_size"
        assert Elzoo.RunEngine.Capacity.fits?(next)
        assert Elzoo.RunEngine.Capacity.admits?(next)
      end
    end

    test "local_work loss preserves refusal schema_version 1 when binding declares a non-1 result schema version" do
      c =
        fixture(pattern: {TestPattern, :step, %{requests: [request([action("lw", "local_work")])]}})

      port = %{
        "id" => "result",
        "direction" => "input",
        "schema_id" => "result",
        "schema_version" => 2
      }

      {:ok, compiled} = Elzoo.PayloadSchema.build(port, %{})
      v2_entry = %{port: port, compiled: compiled, digest: :crypto.hash(:sha256, "{}")}
      schemas = Map.put(c.opts[:schemas], {"result", 2}, v2_entry)

      local_binding =
        c.opts[:bindings]["local_work"]
        |> Map.put(:result, {"result", 2})
        |> Map.put(:work, fn _ -> {__MODULE__, :crash_local_work, []} end)

      bindings = Map.put(c.opts[:bindings], "local_work", local_binding)
      engine = start(c, schemas: schemas, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)

      wait_for(engine, fn s ->
        match?(%{phase: :settled}, s.slots[{1, 0}])
      end)

      assert view(engine).slots[{1, 0}].outcome == "failed"

      local_records =
        for row <- rows(c), row.kind == "input" do
          {1, {id, rec}} = :erlang.binary_to_term(row.payload, [:safe])
          {id, rec}
        end
        |> Enum.filter(fn {id, _} -> String.starts_with?(id, "local:") end)

      assert [{_id, rec}] = local_records
      assert rec.input["schema_id"] == "elzoo.run-engine.refusal"
      assert rec.input["schema_version"] == 1
      assert rec.input["payload"]["reason"] == "local_lost"
    end

    test "struct operands passed to input/4 and control/4 return typed errors without crashing Coordinator" do
      c = fixture()
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)

      assert {:error, :invalid_input} = RunEngine.input(engine, "s1", %URI{}, verified())
      assert {:error, :invalid_input} = RunEngine.input(engine, "s2", wake(), %URI{})
      assert {:error, :invalid_control} = RunEngine.control(engine, "c1", %URI{}, %{})

      assert {:error, :invalid_control} =
               RunEngine.control(engine, "c2", %{kind: :pause, pause_deadline: 50_000}, %URI{})

      assert Process.alive?(engine)
      assert {:ok, %{reconciliation: nil}} = RunEngine.status(engine)
    end

    test "pre-write read_state_safe failure queues direct and buffered local_work outcomes without loss" do
      parent = self()
      faults_remaining = :atomics.new(1, signed: true)
      :atomics.put(faults_remaining, 1, 0)

      c =
        fixture(pattern: {TestPattern, :step, %{requests: [request([action("lw", "local_work")])]}})

      fault_store = ReadFaultStore.new(c.opts[:store])

      local_binding =
        Map.put(c.opts[:bindings]["local_work"], :work, fn _ ->
          {__MODULE__, :gated_local_work, [parent]}
        end)

      bindings = Map.put(c.opts[:bindings], "local_work", local_binding)

      orig_context = c.opts[:context]

      context = fn ->
        remaining = :atomics.get(faults_remaining, 1)

        if remaining > 0 do
          :atomics.put(faults_remaining, 1, remaining - 1)
          :ok = Elzoo.DynamicUnits.stop(c.opts[:directory], c.opts[:identity])
          ReadFaultStore.fail_head(fault_store, {:error, :unavailable})
        end

        orig_context.()
      end

      engine = start(c, store: fault_store, bindings: bindings, context: context)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:local_work_started, worker_pid}, 5_000

      # Release the one-shot AsyncWork task. Direct delivery hits fault #1 inside
      # commit_local_work (after current/1, before read_state_safe/1) and must buffer
      # the outcome in pending_local instead of dropping it.
      :atomics.put(faults_remaining, 1, 2)
      send(worker_pid, :finish)

      wait_for_condition(fn -> :atomics.get(faults_remaining, 1) == 1 end)
      assert {:error, :unavailable} = RunEngine.status(engine)

      # Restore storage so Unit replacement runs flush_pending_local. Flushing hits
      # fault #2 inside commit_local_work after popping the head and must restore the
      # outcome at the front of pending_local.
      ReadFaultStore.fail_head(fault_store, nil)
      assert {:error, :unavailable} = send_input(engine)
      assert :atomics.get(faults_remaining, 1) == 0

      # Restore storage permanently: the next Unit replacement must flush and commit
      # the original local_work outcome exactly once.
      ReadFaultStore.fail_head(fault_store, nil)
      assert {:ok, _} = send_input(engine)

      wait_for(engine, fn s -> match?(%{phase: :settled}, s.slots[{1, 0}]) end)
      assert view(engine).slots[{1, 0}].outcome == "completed"

      local_records =
        for row <- rows(c), row.kind == "input" do
          {1, {id, rec}} = :erlang.binary_to_term(row.payload, [:safe])
          {id, rec}
        end
        |> Enum.filter(fn {id, _} -> String.starts_with?(id, "local:") end)

      assert [{_id, rec}] = local_records
      assert rec.input["outcome"] == "completed"
      assert rec.input["payload"] == %{"ok" => true}
    end

    test "v2 outside_event preflight read failure returns {:error, :unavailable} without halting" do
      requests = [
        request_v2([action("wait", "wait_event")]),
        request_v2([action("after", "ask_person")])
      ]

      c = fixture(protocol_version: 2, pattern: {TestPattern, :step, %{requests: requests}})
      store = ReadFaultStore.new(c.store)
      read = start_supervised!({Agent, fn -> %{arm: nil, reply: nil} end}, id: make_ref())

      source = %{
        id: "events",
        version: 1,
        head: fn _ -> {:ok, %{revision: 0, low_water: 0}} end,
        read: fn _, _ ->
          {arm, reply} = Agent.get_and_update(read, &{{&1.arm, &1.reply}, %{&1 | arm: nil}})
          with {fault, skip} <- arm, do: ReadFaultStore.fail_next_scan(store, fault, skip)
          reply
        end
      }

      engine = start(c, store: store, event_source: source)
      assert {:ok, :applied} = RunEngine.input(engine, "start", start_input_v2(), verified())
      scope = %{tenant: "tenant", principal: "principal", run_id: "run"}
      limits = %{max_records: 65_536, max_bytes: 536_870_912}
      {:ok, %{waits: [wait]}} = RunEngine.event_waits(engine, scope, limits)
      payload = %{"accepted" => true}

      event = %{
        id: "event",
        source_id: wait.source_id,
        correlation_id: wait.correlation_id,
        sequence: 1,
        schema_id: "result",
        schema_version: 1,
        payload: payload
      }

      preflight_fault = fn reply ->
        :ok = Elzoo.DynamicUnits.stop(c.opts[:directory], c.opts[:identity])
        ReadFaultStore.fail_head(store, {:error, :unavailable})
        reply
      end

      Agent.update(read, fn _ ->
        %{
          arm: {preflight_fault, 0},
          reply: {:ok, %{head: %{revision: 1, low_water: 0}, event: event}}
        }
      end)

      input = %{
        "type" => "input",
        "version" => 2,
        "kind" => "outside_event",
        "action_id" => wait.action_id,
        "source_id" => wait.source_id,
        "correlation_id" => wait.correlation_id,
        "event_id" => "event",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => payload
      }

      context = verified(%{occurrence: wait.occurrence, actual: 0, dispatch: "not_dispatched"})

      assert {:error, :unavailable} = RunEngine.input(engine, "ev-preflight", input, context)
      refute ReadFaultStore.armed?(store)

      ReadFaultStore.fail_head(store, nil)
      assert %{reconciliation: nil} = view(engine)
    end

    test "R10-5: control/4 validates id before control_time/current without crashing or halting the engine" do
      c = fixture(protocol_version: 2)
      engine = start(c)
      assert {:ok, :applied} = RunEngine.input(engine, "start", start_input_v2(), verified())
      before_ids = input_ids(c)

      invalid_ids = [
        nil,
        :not_a_binary,
        123,
        [],
        "",
        String.duplicate("x", 161),
        "bad\0id",
        <<0xFF>>
      ]

      for bad_id <- invalid_ids do
        assert {:error, :invalid_control} =
                 RunEngine.control(
                   engine,
                   bad_id,
                   %{kind: :pause, pause_deadline: 50_000},
                   verified()
                 )

        assert {:error, :invalid_control} =
                 RunEngine.control(
                   engine,
                   bad_id,
                   %{kind: :cancel, attempt_id: "mismatched-attempt"},
                   verified()
                 )
      end

      assert Process.alive?(engine)
      assert %{reconciliation: nil} = view(engine)
      assert input_ids(c) == before_ids
    end
  end

  describe "local_work_delivery_lookup_fails" do
    # The task of local work reports its outcome once. A delivery whose journal lookup
    # cannot read the history keeps that outcome for the next call instead of dropping it.
    test "a v2 local-work outcome whose journal lookup fails once is kept and committed at the next call" do
      parent = self()

      for fault <- @faults do
        c =
          fixture(
            protocol_version: 2,
            pattern: {TestPattern, :step, %{requests: [request_v2([action("slow")])]}}
          )

        bindings =
          Map.update!(
            c.opts[:bindings],
            "local_work",
            &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
          )

        {engine, store} = start_faulty(c, bindings: bindings)
        assert {:ok, :applied} = RunEngine.input(engine, "start", start_input_v2(), verified())
        assert_receive {:local_started, task}, 5_000
        assert view(engine).slots[{1, 0}].phase == :running
        monitor = Process.monitor(task)

        ReadFaultStore.fail_next_scan(store, fault)
        send(task, :finish)
        assert_receive {:DOWN, ^monitor, :process, ^task, :normal}, 5_000
        wait_for_condition(fn -> not ReadFaultStore.armed?(store) end)

        assert %{reconciliation: nil} = view(engine)
        assert Process.alive?(engine)

        assert {:ok, :applied} =
                 RunEngine.input(engine, "next", Map.put(wake(), "version", 2), verified())

        assert %{phase: :settled, outcome: "completed"} = view(engine).slots[{1, 0}]
        assert [_] = Enum.filter(input_ids(c), &String.starts_with?(&1, "local:"))
        assert :sys.get_state(engine).pending_local == []
        GenServer.stop(engine)
      end
    end
  end

  describe "kept_local_result_and_owner" do
    # A kept v2 local-work outcome is flushed by an outbox offer too, on the same Unit. The
    # owner is reconciled first: an Attempt that the owner began meanwhile closes the old
    # work, so the kept outcome commits as a late one and does not complete the slot.
    test "an outbox offer syncs a newer owner Attempt before it flushes a kept v2 local-work outcome" do
      {c, engine, item, local_id, head_fault, _closed} = kept_v2_local_result()
      {:ok, owner} = Run.status(c.run, "run")

      assert {:ok, revision, _} =
               Run.command(c.run, %{
                 kind: :begin_attempt,
                 run_id: "run",
                 attempt_id: "second",
                 expected_revision: owner.revision
               })

      Agent.update(head_fault, fn _ -> :ok end)
      send(engine, item)
      view = view(engine)

      assert view.reconciliation == nil
      assert view.attempt_id == "second"
      assert %{phase: :settled} = view.slots[{1, 0}]
      refute view.slots[{1, 0}].outcome == "completed"
      assert :sys.get_state(engine).pending_local == []
      view_sequence = input_sequence(c, "run:#{revision}")
      local_sequence = input_sequence(c, local_id)
      assert is_integer(view_sequence) and is_integer(local_sequence)
      assert view_sequence < local_sequence
    end

    # The engine's answer to an owner that cannot be read is its `:run_unavailable` halt,
    # here as in every call. The kept outcome is not committed under it.
    test "an outbox offer does not commit a kept v2 local-work outcome while the owner cannot be read" do
      {c, engine, item, local_id, head_fault, closed} = kept_v2_local_result()
      Agent.update(head_fault, fn _ -> :ok end)
      Agent.update(closed, fn _ -> true end)
      before = input_ids(c)

      send(engine, item)
      assert %{reconciliation: :run_unavailable} = view(engine)
      assert [{^local_id, _}] = :sys.get_state(engine).pending_local
      assert input_ids(c) == before
      assert view(engine).slots[{1, 0}].phase == :running
      assert Process.alive?(engine)
    end
  end

  describe "stopped_unit_after_checkpoint" do
    test "status/1 and deadlines/1 answer the last committed state after a checkpoint while the Unit is stopped" do
      for version <- [1, 2] do
        frame =
          if version == 2,
            do: request_v2([action("ask", "ask_person")]),
            else: request([action("ask", "ask_person")])

        c =
          fixture(protocol_version: version, pattern: {TestPattern, :step, %{requests: [frame]}})

        engine = start(c)
        start = if version == 2, do: start_input_v2(), else: start_input()
        assert {:ok, :applied} = RunEngine.input(engine, "start", start, verified())
        {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
        assert {:committed, _} = DurableUnit.checkpoint(unit)

        # One record after the checkpoint: the recovery read replays it over the seed.
        wake = Map.put(wake(), "version", version)
        assert {:ok, :applied} = RunEngine.input(engine, "after", wake, verified())
        assert {:ok, live} = RunEngine.status(engine)
        assert {:ok, live_deadlines} = RunEngine.deadlines(engine)
        assert %{reconciliation: nil, slots: %{{1, 0} => %{action_id: "ask"}}} = live

        assert :ok = DynamicUnits.stop(c.directory, c.prefix)
        assert {:ok, ^live} = RunEngine.status(engine)
        assert {:ok, ^live_deadlines} = RunEngine.deadlines(engine)
        assert Process.alive?(engine)
        GenServer.stop(engine)
      end
    end
  end

  # A v2 engine on its first Unit that keeps one local-work outcome (its delivery lookup
  # failed once) and has one pending outbox item (the drain stopped at the wait_event's
  # source). The owner is read through a gate that the test can close.
  defp kept_v2_local_result do
    parent = self()
    head_fault = start_supervised!({Agent, fn -> :fail end}, id: make_ref())
    closed = start_supervised!({Agent, fn -> false end}, id: make_ref())

    source = %{
      id: "events",
      version: 1,
      head: fn _ ->
        case Agent.get(head_fault, & &1) do
          :ok -> {:ok, %{revision: 0, low_water: 0}}
          :fail -> {:error, :unavailable}
        end
      end,
      read: fn _, _ -> {:error, :not_found} end
    }

    c =
      fixture(
        protocol_version: 2,
        event_source: source,
        pattern:
          {TestPattern, :step,
           %{requests: [request_v2([action("slow"), action("w2", "wait_event")])]}}
      )

    bindings =
      Map.update!(
        c.opts[:bindings],
        "local_work",
        &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
      )

    {:ok, gate} =
      GenServer.start_link(
        Elzoo.RunEngineReadFailureTest.RunStatusGate,
        %{target: c.run, closed: closed}
      )

    {engine, store} = start_faulty(c, bindings: bindings, run_owner: gate)

    assert {:error, :source_unavailable} =
             RunEngine.input(engine, "start", start_input_v2(), verified())

    assert_receive {:local_started, task}, 5_000
    assert view(engine).slots[{1, 0}].phase == :running
    {:ok, [pending | _]} = Elzoo.Outbox.pending(c.store, c.prefix, 64)
    item = struct(Elzoo.Outbox.Item, pending)

    local_id = stable_id("local:", {1, "run", {1, 0}})
    monitor = Process.monitor(task)
    ReadFaultStore.fail_next_scan(store, :unavailable)
    send(task, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^task, :normal}, 5_000
    wait_for_buffered_local(engine, local_id)
    refute local_id in input_ids(c)
    {c, engine, item, local_id, head_fault, closed}
  end

  def gated_local_work(parent) do
    send(parent, {:local_work_started, self()})

    receive do
      :finish -> %{"ok" => true}
    after
      10_000 -> %{"error" => "timed_out"}
    end
  end

  defp wait_for_condition(fun, tries \\ 100) do
    if fun.() do
      :ok
    else
      if tries > 0 do
        Process.sleep(10)
        wait_for_condition(fun, tries - 1)
      else
        flunk("condition not met within timeout")
      end
    end
  end
end
