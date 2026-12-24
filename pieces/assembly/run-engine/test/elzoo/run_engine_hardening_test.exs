# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_engine_test_helper.exs", __DIR__)

defmodule Elzoo.RunEngineHardeningTest.CrashPattern do
  def step(_state, _input), do: raise("pattern crash")
end

defmodule Elzoo.RunEngineHardeningTest.ResourceProxy do
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    {:ok, %{target: opts[:target], notify: opts[:notify], mode: opts[:mode]}}
  end

  @impl true
  def handle_call({:command, cmd} = req, _from, s) do
    send(s.notify, {:resource_command, cmd})

    case s.mode.(:command, cmd) do
      :forward -> {:reply, GenServer.call(s.target, req), s}
      reply -> {:reply, reply, s}
    end
  end

  def handle_call({:read, cursor} = req, _from, s) do
    send(s.notify, {:resource_read, cursor})

    case s.mode.(:read, cursor) do
      :forward -> {:reply, GenServer.call(s.target, req), s}
      reply -> {:reply, reply, s}
    end
  end
end

defmodule Elzoo.RunEngineHardeningTest.CountingStore do
  @moduledoc false
  alias Elzoo.DurableLog.Memory

  def wrap(store, counter), do: {__MODULE__, %{store: store, counter: counter}}

  for {op, arity} <- [
        capabilities: 1,
        head: 2,
        read_at: 3,
        append: 5,
        pending: 3,
        ack: 3,
        read_ack: 2,
        put_checkpoint: 2,
        read_checkpoint: 4,
        latest_checkpoint: 3,
        retain: 5,
        read_maintenance: 3,
        repair_torn_tail: 5
      ] do
    args = Macro.generate_arguments(arity - 1, __MODULE__)

    def unquote(op)({__MODULE__, %{store: store}}, unquote_splicing(args)) do
      apply(Memory, unquote(op), [store | [unquote_splicing(args)]])
    end
  end

  def read({__MODULE__, %{store: store, counter: counter}}, stream, from, limit) do
    Agent.update(counter, fn counts ->
      Map.update(counts, :read, [{from, limit}], &[{from, limit} | &1])
    end)

    Memory.read(store, stream, from, limit)
  end

  def lookup({__MODULE__, %{store: store, counter: counter}}, stream, key) do
    Agent.update(counter, fn counts ->
      Map.update(counts, :lookup, [key], &[key | &1])
    end)

    Memory.lookup(store, stream, key)
  end
end

defmodule Elzoo.RunEngineHardeningTest.BlockingIntent do
  use GenServer

  def start_link, do: GenServer.start_link(__MODULE__, :ok)

  @impl true
  def init(:ok) do
    Process.flag(:trap_exit, true)
    {:ok, %{}}
  end

  @impl true
  def handle_call(:status, _from, s) do
    {:reply, %{phase: {:Confirmed, 1}, flags: %{disarmed: true}}, s}
  end

  @impl true
  def terminate(_reason, _s) do
    receive do
      :never -> :ok
    end
  end
end

defmodule Elzoo.RunEngineHardeningTest do
  use ExUnit.Case, async: false
  import Elzoo.RunEngine.TestHelper
  alias Elzoo.{DurableLog, DurableUnit, DynamicUnits, EffectIntent, RunEngine}
  alias Elzoo.RunEngine.{TestPattern}
  alias Elzoo.RunEngineHardeningTest.{BlockingIntent, CountingStore, CrashPattern, ResourceProxy}

  setup_all do
    repo = database()
    start_supervised!({Registry, keys: :unique, name: Elzoo.RunEngine.TestRegistry}, id: :engine)
    start_supervised!({Registry, keys: :unique, name: Elzoo.RunEngine.UnitRegistry}, id: :unit)
    on_exit(fn -> Supervisor.stop(repo) end)
    :ok
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  test "an improper list nested in input context is refused without losing the engine" do
    engine = start(fixture())
    context = verified(%{verified_person: %{bad: [1 | :tail]}})

    assert {:error, :invalid_input} = RunEngine.input(engine, "start", start_input(), context)
    assert {:ok, :applied} = send_input(engine)
  end

  describe "Audit 2.1: total step/2 and durable lifecycle idempotency" do
    test "expiry pass under budget_rule :pause with exhausted root budget propagates pause_deadline without crashing" do
      requests = [request([action("cost", "tool_call"), action("ask", "ask_person")])]

      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: requests}},
          budget_rule: :pause,
          budget: %{cap: 2, unit: "credits", id: "budget", incarnation: "sealed"}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, _provider, _}
      assert view(engine).slots[{1, 1}].phase == :waiting

      # Commit actual: 3 (> cap: 2) on tool_call so root budget is exhausted while ask_person waits.
      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "actual-spend",
                 result("cost"),
                 verified(%{occurrence: {1, 0}, actual: 3, dispatch: "dispatched"})
               )

      assert view(engine).slots[{1, 1}].phase == :waiting

      # Put lifecycle into unpaused :waiting (the exact boundary where BotRunLifecycle requires
      # context.pause_deadline to enter :paused) and invoke RunEngine.step/2 past ask_person's
      # deadline with wake carrying pause_deadline.
      state =
        unit_state(c)
        |> put_in([:control, :lifecycle, :phase], :waiting)
        |> put_in([:control, :lifecycle, :pause_deadline], nil)

      wake_record = %{
        version: 1,
        kind: :protocol,
        id: "expire-under-pause",
        run_id: state.control.run_id,
        attempt_id: state.control.attempt_id,
        input: Map.put(wake(), "at_ms", 45_000),
        correlation: %{},
        context: verified(%{pause_deadline: 55_000})
      }

      assert {:Transition, next, :none} = RunEngine.step(state, wake_record)
      assert next.slots[{1, 1}].outcome == "expired"
      assert next.control.lifecycle.phase == :paused
      assert next.control.lifecycle.pause_deadline == 55_000
    end

    test "crashing pattern callback is classified :invalid_pattern_return without crashing step/2" do
      c = fixture(pattern: {CrashPattern, :step, %{}})
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert {:ok, status} = RunEngine.status(engine)
      assert status.phase == :active
    end

    test "re-applying a previously consumed :lifecycle id via step/2 is an idempotent no-op" do
      c = fixture()
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "pause-1",
                 %{kind: :pause, pause_deadline: 50_000},
                 verified()
               )

      assert view(engine).phase == :paused

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "continue-1",
                 %{kind: :continue, person_id: "person", run_deadline: 60_000},
                 verified(%{verified_person: "person"})
               )

      assert view(engine).phase == :active
      state = unit_state(c)
      assert Map.has_key?(state.control.lifecycle_ids, "pause-1")

      # Simulate post-eviction replay of the already-consumed pause-1 lifecycle record.
      replay = %{
        version: 1,
        kind: :lifecycle,
        id: "pause-1",
        command: %{kind: :pause, pause_deadline: 50_000, at_ms: 2_000},
        context: verified()
      }

      assert {:Transition, next, :none} = RunEngine.step(state, replay)
      assert next.control.classification == :unchanged
      assert next.control.lifecycle.phase == :active
    end

    test "invalid nested budget facts refuse cleanly instead of crashing" do
      c =
        fixture(
          pattern:
            {TestPattern, :step, %{requests: [request([action("child", "nested_callable")])]}}
        )

      bad_nested =
        Map.put(c.opts[:bindings]["nested_callable"], :nested, fn _ ->
          %{
            budget_id: "",
            incarnation: "sealed",
            mfa: {TestPattern, :step},
            initial_state: %{requests: []},
            schema_id: "message",
            schema_version: 1,
            payload: %{}
          }
        end)

      bindings = Map.put(c.opts[:bindings], "nested_callable", bad_nested)
      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).slots[{1, 0}].outcome == "refused"
    end
  end

  test "a start retry with a float in place of an integer conflicts without writing" do
    c = fixture()
    engine = start(c)
    input = put_in(start_input()["payload"], %{"value" => 1})
    assert {:ok, :applied} = RunEngine.input(engine, "start", input, verified())
    before = rows(c)
    changed = put_in(input["payload"]["value"], 1.0)
    assert {:error, :input_id_conflict} = RunEngine.input(engine, "start", changed, verified())
    assert {:ok, :duplicate} = RunEngine.input(engine, "start", input, verified())
    assert rows(c) === before
  end

  test "a pause retry compares the stored context exactly" do
    c = fixture()
    engine = start(c)
    pause = %{kind: :pause, pause_deadline: 50_000}
    assert {:ok, :applied} = RunEngine.control(engine, "pause", pause, verified())
    before = rows(c)

    assert {:error, :input_id_conflict} =
             RunEngine.control(engine, "pause", pause, verified(%{pause_deadline: 50_000.0}))

    assert rows(c) === before
  end

  test "distinct controls in one clock tick still reach the resource" do
    c = fixture()
    {owner, bindings} = resource(c)
    engine = start(c, bindings: bindings, resources: %{"document" => owner})
    pause = %{kind: :pause, pause_deadline: 50_000}
    resume = %{kind: :continue, person_id: "person", run_deadline: 60_000}

    for {id, command, paused} <- [
          {"pause-1", pause, true},
          {"resume", resume, false},
          {"pause-2", pause, true}
        ] do
      assert {:ok, :applied} =
               RunEngine.control(engine, id, command, verified(%{verified_person: "person"}))

      phase = view(engine).phase
      if paused, do: assert(phase == :paused), else: assert(phase == :active)
      assert {:ok, %{state: %{paused: ^paused}}} = Elzoo.RunResource.read(owner, 0)
    end
  end

  describe "Audit 2.3 & 2.4: deterministic resource dispatch, uncertain reconcile, safe reads, and intent cleanup" do
    test "resource dispatch retry across restart preserves admitted_at across clock movement and handles unavailable reads safely" do
      open_action = %{
        "id" => "open",
        "kind" => "resource_open",
        "schema_id" => "elzoo.run-resource.action",
        "schema_version" => 1,
        "payload" => %{"run_id" => "run", "resource_name" => "document", "data" => %{}}
      }

      c = fixture(pattern: {TestPattern, :step, %{requests: [request([open_action])]}})
      {real_owner, bindings} = resource(c)
      calls = start_supervised!({Agent, fn -> %{dispatch: 0, read_fail: false} end}, id: make_ref())

      proxy =
        start_supervised!(
          {ResourceProxy,
           target: real_owner,
           notify: self(),
           mode: fn
             :command, %{body: {:dispatch, _, _}} ->
               n =
                 Agent.get_and_update(calls, fn m ->
                   {m.dispatch + 1, %{m | dispatch: m.dispatch + 1}}
                 end)

               if n == 1, do: {:error, :unavailable}, else: :forward

             :command, _cmd ->
               :forward

             :read, _cursor ->
               if Agent.get(calls, & &1.read_fail), do: {:error, :unavailable}, else: :forward
           end},
          id: make_ref()
        )

      engine = start(c, bindings: bindings, resources: %{"document" => proxy})
      assert {:error, :resource_dispatch_unknown} = send_input(engine)
      assert_receive {:resource_command, %{body: {:action, _, _, _}} = action_cmd}, 5_000
      assert_receive {:resource_command, %{body: {:dispatch, _, _}} = first_dispatch}, 5_000
      assert first_dispatch.at_ms == action_cmd.at_ms
      GenServer.stop(engine)

      # Advance clock significantly before restarting; retried dispatch must reuse slot.admitted_at.
      Agent.update(c.host_mode, fn _ -> :recover end)
      Agent.update(c.clock, fn t -> t + 7_500 end)
      engine2 = start(c, bindings: bindings, resources: %{"document" => proxy})
      assert_receive {:resource_command, %{body: {:dispatch, _, _}} = second_dispatch}, 5_000
      assert second_dispatch.at_ms == first_dispatch.at_ms
      assert view(engine2).slots[{1, 0}].phase == :running

      # Inject {:error, :unavailable} from RunResource.read/2 during consume_resources: engine must not crash.
      Agent.update(calls, &%{&1 | read_fail: true})
      assert {:error, :unavailable} = RunEngine.input(engine2, "read-fail-wake", wake(), verified())
      assert Process.alive?(engine2)
    end

    test "uncertain initial resource_open command holds reservation in :reconcile and replays cleanly across restart (uncommitted and committed)" do
      open_action = %{
        "id" => "open",
        "kind" => "resource_open",
        "schema_id" => "elzoo.run-resource.action",
        "schema_version" => 1,
        "payload" => %{"run_id" => "run", "resource_name" => "document", "data" => %{}}
      }

      for commit_before_unknown? <- [false, true] do
        c = fixture(pattern: {TestPattern, :step, %{requests: [request([open_action])]}})
        {real_owner, bindings} = resource(c)
        phase = start_supervised!({Agent, fn -> :inject end}, id: make_ref())

        proxy =
          start_supervised!(
            {ResourceProxy,
             target: real_owner,
             notify: self(),
             mode: fn
               :command, %{body: {:action, _, _, _}} = cmd ->
                 case Agent.get_and_update(phase, fn
                        :inject -> {:inject, :normal}
                        other -> {other, other}
                      end) do
                   :inject ->
                     if commit_before_unknown?, do: GenServer.call(real_owner, {:command, cmd})
                     {:unknown, %{command_id: cmd.id}}

                   :normal ->
                     :forward
                 end

               :command, _cmd ->
                 :forward

               :read, _cursor ->
                 :forward
             end},
            id: make_ref()
          )

        engine = start(c, bindings: bindings, resources: %{"document" => proxy})
        assert {:error, :resource_dispatch_unknown} = send_input(engine)
        assert_receive {:resource_command, %{body: {:action, _, _, _}} = first_cmd}, 5_000

        state = unit_state(c)
        slot = state.slots[{1, 0}]
        assert slot.phase == :reconcile
        assert slot.reconciliation == :resource_action_unknown
        assert is_nil(slot[:outcome])
        assert {:BudgetState, _, _, _, _, _, reserved, _} = state.control.budgets["root"].state
        assert reserved > 0
        GenServer.stop(engine)

        # Restart with clock moved forward: recover_intents replays the exact idempotent
        # {:action, ...} command (same id and at_ms), transitions to :running, and dispatches
        # the intent so the provider executes rather than hitting a late disposition.
        Agent.update(c.host_mode, fn _ -> :recover end)
        Agent.update(c.clock, fn t -> t + 4_000 end)
        engine2 = start(c, bindings: bindings, resources: %{"document" => proxy})

        assert_receive {:resource_command, %{body: {:action, _, _, _}} = replayed_cmd}, 5_000
        assert replayed_cmd.id == first_cmd.id
        assert replayed_cmd.at_ms == first_cmd.at_ms
        assert_receive {:resource_command, %{body: {:dispatch, _, _}}}, 5_000
        assert_receive {:effect_started, provider, _}, 5_000
        assert view(engine2).slots[{1, 0}].phase == :running
        send(provider, {:result, %{"ok" => true}})
        GenServer.stop(engine2)
      end
    end

    test "uncertain initial resource_close command replays cleanly across restart without requiring slot.intent" do
      close_action = %{
        "id" => "close",
        "kind" => "resource_close",
        "schema_id" => "elzoo.run-resource.action",
        "schema_version" => 1,
        "payload" => %{"run_id" => "run", "resource_name" => "document", "data" => %{}}
      }

      c = fixture(pattern: {TestPattern, :step, %{requests: [request([close_action])]}})
      {real_owner, bindings} = resource(c)
      phase = start_supervised!({Agent, fn -> :inject end}, id: make_ref())

      proxy =
        start_supervised!(
          {ResourceProxy,
           target: real_owner,
           notify: self(),
           mode: fn
             :command, %{body: {:action, %{"kind" => "resource_close"}, _, nil}} = cmd ->
               case Agent.get_and_update(phase, fn
                      :inject -> {:inject, :normal}
                      other -> {other, other}
                    end) do
                 :inject -> {:unknown, %{command_id: cmd.id}}
                 :normal -> :forward
               end

             :command, _cmd ->
               :forward

             :read, _cursor ->
               :forward
           end},
          id: make_ref()
        )

      engine = start(c, bindings: bindings, resources: %{"document" => proxy})
      assert {:error, :resource_dispatch_unknown} = send_input(engine)

      assert_receive {:resource_command,
                      %{body: {:action, %{"kind" => "resource_close"}, _, nil}} = first_cmd},
                     5_000

      assert unit_state(c).slots[{1, 0}].reconciliation == :resource_action_unknown
      GenServer.stop(engine)

      # Restart: recover_intents replays resource_close without crashing on nil slot.intent,
      # and handles refusal or acceptance cleanly.
      Agent.update(c.host_mode, fn _ -> :recover end)
      engine2 = start(c, bindings: bindings, resources: %{"document" => proxy})

      assert_receive {:resource_command,
                      %{body: {:action, %{"kind" => "resource_close"}, _, nil}} = replayed_cmd},
                     5_000

      assert replayed_cmd.id == first_cmd.id
      assert replayed_cmd.at_ms == first_cmd.at_ms
      assert Process.alive?(engine2)
      GenServer.stop(engine2)
    end

    test "dead cached EffectIntent process is cleaned up via monitor without crashing engine" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("tool", "tool_call")])]}}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}, 5_000

      [intent_pid] = Map.values(:sys.get_state(engine).intents)
      assert Process.alive?(intent_pid)
      Process.exit(intent_pid, :kill)
      Process.sleep(50)

      assert Process.alive?(engine)
      assert :sys.get_state(engine).intents == %{}
      send(provider, {:result, %{"ok" => true}})
    end
  end

  describe "Audit 4.1 & 4.3: O(1) lookup_key find_input and batched ResultReader pagination" do
    test "Memory-backed Unit indexes inputs via lookup/3 and ResultReader batches history reads" do
      counter = start_supervised!({Agent, fn -> %{read: [], lookup: []} end}, id: make_ref())

      requests = [
        request([action("w1"), action("w2"), action("w3")]),
        request([finish_action("finish", %{"action_id" => "w1"})])
      ]

      c =
        fixture(
          pattern:
            {TestPattern, :waiting,
             %{name: "batch", script: [hd(requests), :wait, :wait, List.last(requests)]}}
        )

      mem_pid =
        start_supervised!(
          {DurableLog.Memory,
           [fold: DurableUnit.fold(c.unit_opts), limits: DurableUnit.limits(c.unit_opts)]},
          id: make_ref()
        )

      counting_store = CountingStore.wrap(DurableLog.Memory.store(mem_pid), counter)

      supervisor =
        start_supervised!(
          {DynamicSupervisor, strategy: :one_for_one, max_children: 2},
          id: make_ref()
        )

      directory =
        start_supervised!(
          {DynamicUnits,
           registry: Elzoo.RunEngine.UnitRegistry,
           supervisor: supervisor,
           idle_ms: 60_000,
           unit_options: fn _ -> Keyword.put(c.unit_opts, :store, counting_store) end},
          id: make_ref()
        )

      engine =
        start(c,
          store: counting_store,
          directory: directory,
          result_reader: %{evidence_store: c.evidence_store, retention_count: 1_024}
        )

      assert {:ok, :applied} = send_input(engine)
      wait_for(engine, &(&1.outcome == :completed))

      # Duplicate lookup of a settled input uses O(1) lookup/3 rather than scanning from sequence 1.
      Agent.update(counter, fn _ -> %{read: [], lookup: []} end)
      assert {:ok, :duplicate} = send_input(engine)

      # Cold transcript read over all committed records uses batched pages (limit 64), not 1-by-1 reads.
      Agent.update(counter, fn _ -> %{read: [], lookup: []} end)
      scope = %{run_id: "run", tenant: "tenant", principal: "principal"}
      limits = %{max_records: 65_536, max_bytes: 536_870_912}

      cold_opts =
        c.opts
        |> Keyword.take([:identity, :run_id, :tenant, :principal, :bindings])
        |> Keyword.merge(
          store: counting_store,
          run_store: c.run_store,
          run_stream: "runs",
          evidence: %{stream: "evidence"},
          result_reader: %{evidence_store: c.evidence_store, retention_count: 1_024}
        )

      assert {:ok, %{entries: entries}} = RunEngine.read_transcript(cold_opts, scope, limits)
      assert length(entries) > 5

      {:ok, %{revision: total_rows}} = DurableLog.Store.read(counting_store, :head, [c.prefix])
      assert total_rows >= 14

      reads = Agent.get(counter, & &1.read)

      # At most 3 reads total (initial batched page of up to 64, end-of-history check, stability recheck).
      assert length(reads) <= 3
      assert Enum.any?(reads, fn {_from, limit} -> limit == 64 end)

      # Verify lookup_key is present for the original start input in the Memory store.
      assert {:ok, %{kind: "input"}} =
               DurableLog.Store.read(counting_store, :lookup, [
                 c.prefix,
                 DurableUnit.input_lookup_key("start")
               ])
    end

    test "R12-13: RunEngine.start_link/1 rejects bad opts while accepting name: nil and control/4 rejects malformed command/context before current/1" do
      for bad <- [
            %{},
            :not_a_list,
            [:bad],
            [{:name, :ok_name} | :tail],
            [name: 123],
            [name: "bad"],
            [name: true],
            [name: false],
            [name: :a, name: :b],
            [name: nil, name: :a],
            [name: {:via, nil, :x}],
            [name: {:via, true, :x}],
            [name: {:via, false, :x}]
          ] do
        assert {:error, :invalid_options_or_recovery} = RunEngine.start_link(bad)
      end

      c = fixture()
      engine = start(c, name: nil)

      # Stop the Run owner so that if current/1 ran, control/4 would return {:error, :unavailable}.
      GenServer.stop(:sys.get_state(engine).opts.run_owner)

      for {cmd, ctx} <- [
            {nil, %{}},
            {:bad, %{}},
            {[], %{}},
            {%{kind: :bogus}, %{}},
            {%{kind: :pause}, nil},
            {%{kind: :pause}, :bad}
          ] do
        assert {:error, :invalid_control} = RunEngine.control(engine, "ctl-bad", cmd, ctx)
      end
    end
  end

  describe "Issue #1751: Coordinator.init option hygiene, struct guards, and EffectIntent lifecycles" do
    test "rejects duplicate core keyword keys, duplicate/boolean :name, and unknown keys before starting a Unit" do
      c = fixture()
      base = Keyword.delete(c.opts, :name)

      for bad_opts <- [
            base ++ [tenant: "attacker"],
            base ++ [principal: "attacker"],
            base ++ [budget_rule: :pause],
            base ++ [bindings: %{}],
            base ++ [gate: %{id: "gate2", version: 1, call: fn _, _ -> :allow end}],
            base ++ [schemas: %{}],
            base ++ [clock: fn -> 9_999 end],
            base ++ [context: fn -> %{} end],
            base ++ [run_id: "other-run"],
            base ++ [request_cap: 1],
            base ++ [run_deadline: 70_000],
            base ++ [name: :first_name, name: :second_name],
            base ++ [name: true],
            base ++ [name: false],
            base ++ [unknown_option: :reject_me]
          ] do
        assert {:error, :invalid_options_or_recovery} = RunEngine.start_link(bad_opts)
        assert DynamicUnits.find(c.directory, c.prefix) == :not_found
      end

      # Direct Coordinator.init/1 also enforces unique/non-boolean :name and unknown key rejection.
      assert {:stop, :invalid_options_or_recovery} =
               Elzoo.RunEngine.Coordinator.init(base ++ [name: true])

      assert {:stop, :invalid_options_or_recovery} =
               Elzoo.RunEngine.Coordinator.init(base ++ [name: :a, name: :b])

      assert {:stop, :invalid_options_or_recovery} =
               Elzoo.RunEngine.Coordinator.init(base ++ [tenant: "attacker"])

      assert {:stop, :invalid_options_or_recovery} =
               Elzoo.RunEngine.Coordinator.init(base ++ [unexpected_key: 1])

      # Omitted :name and explicit name: nil remain valid unnamed starts.
      assert {:ok, unnamed} = RunEngine.start_link(base)
      GenServer.stop(unnamed)
      assert {:ok, nil_named} = RunEngine.start_link(Keyword.put(base, :name, nil))
      GenServer.stop(nil_named)
    end

    test "refuses a start without the required evidence fact, before starting a Unit" do
      c = fixture()
      base = Keyword.delete(c.opts, :name)

      # A completion stop appends its evidence row through `evidence.writer` on
      # `evidence.stream`: an engine without them could not deliver `:completed` or `:failed`.
      for bad_opts <- [Keyword.delete(base, :evidence), Keyword.put(base, :evidence, nil)] do
        assert {:error, :invalid_options_or_recovery} = RunEngine.start_link(bad_opts)
        assert {:stop, :invalid_options_or_recovery} = Elzoo.RunEngine.Coordinator.init(bad_opts)
        assert DynamicUnits.find(c.directory, c.prefix) == :not_found
      end
    end

    test "rejects struct map options and unexpected option exceptions without crashing supervisor or caller" do
      c = fixture()
      base = Keyword.delete(c.opts, :name)
      uri = URI.parse("https://example.test")

      bad_cases = [
        Keyword.put(base, :bindings, uri),
        Keyword.put(base, :bindings, Map.put(base[:bindings], "local_work", uri)),
        Keyword.put(base, :schemas, uri),
        Keyword.put(base, :schemas, %{{"action", 1} => uri}),
        Keyword.put(base, :resources, uri),
        Keyword.put(base, :effect_intent, uri),
        Keyword.put(base, :gate, uri),
        Keyword.put(base, :budget, uri),
        Keyword.put(base, :evidence, uri),
        Keyword.put(base, :result_reader, uri),
        Keyword.merge(base, protocol_version: 2, event_source: uri),
        # Binding missing :version raises KeyError in binding_identities/1; rescued cleanly.
        Keyword.put(base, :bindings, %{"local_work" => %{id: "missing-version"}})
      ]

      for bad_opts <- bad_cases do
        # Direct init/1 returns {:stop, :invalid_options_or_recovery} without raising.
        assert {:stop, :invalid_options_or_recovery} = Elzoo.RunEngine.Coordinator.init(bad_opts)

        # start_link/1 under a trapping caller/supervisor returns {:error, :invalid_options_or_recovery}
        # instead of {:error, {%Protocol.UndefinedError{}, stacktrace}}.
        assert {:error, :invalid_options_or_recovery} = RunEngine.start_link(bad_opts)
        assert DynamicUnits.find(c.directory, c.prefix) == :not_found
      end
    end

    test "EffectIntent stops on slot settlement, standalone stop, and engine kill; intent exit never crashes engine" do
      # 1a. Non-terminal {:Dispatched, _, _} intent is NOT killed when the slot settles before
      #     the adapter returns its envelope; once the intent records {:Confirmed, 1}, the next
      #     commit sweep stops it cleanly.
      c1 =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      engine1 = start(c1)
      assert {:ok, :applied} = send_input(engine1)
      assert_receive {:effect_started, provider1, _}, 5_000
      assert [intent1] = Map.values(:sys.get_state(engine1).intents)
      intent1_ref = Process.monitor(intent1)
      provider1_ref = Process.monitor(provider1)
      assert %{phase: {:Dispatched, :Fresh, 1}} = EffectIntent.status(intent1)

      outcome = %{
        "type" => "input",
        "version" => 1,
        "kind" => "action_outcome",
        "action_id" => "publish",
        "outcome" => "completed",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"ok" => true}
      }

      assert {:ok, :applied} =
               RunEngine.input(
                 engine1,
                 "settle-publish",
                 outcome,
                 verified(%{occurrence: {1, 0}, actual: 1, dispatch: "dispatched"})
               )

      # Still non-terminal -> remains alive & tracked so the adapter can persist its observation.
      assert Process.alive?(intent1)
      assert :sys.get_state(engine1).intents == %{{1, 0} => intent1}

      send(provider1, {:result, %{"ok" => true}})
      assert_receive {:DOWN, ^provider1_ref, :process, ^provider1, _}, 5_000
      assert %{phase: {:Confirmed, 1}} = EffectIntent.status(intent1)

      # Next committed input sweeps and stops the now-terminal settled intent.
      assert {:ok, :applied} = RunEngine.input(engine1, "sweep-terminal", wake(), verified())
      assert_receive {:DOWN, ^intent1_ref, :process, ^intent1, :normal}, 5_000
      refute Process.alive?(intent1)
      assert :sys.get_state(engine1).intents == %{}
      assert :sys.get_state(engine1).intent_monitors == %{}
      GenServer.stop(engine1)

      # 1b. An already-terminal {:Confirmed, 1} intent stops immediately when its slot settles.
      c1b =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      engine1b = start(c1b)
      assert {:ok, :applied} = send_input(engine1b)
      assert_receive {:effect_started, provider1b, _}, 5_000
      assert [intent1b] = Map.values(:sys.get_state(engine1b).intents)
      intent1b_ref = Process.monitor(intent1b)
      provider1b_ref = Process.monitor(provider1b)

      send(provider1b, {:result, %{"ok" => true}})
      assert_receive {:DOWN, ^provider1b_ref, :process, ^provider1b, _}, 5_000
      assert %{phase: {:Confirmed, 1}} = EffectIntent.status(intent1b)

      assert {:ok, :applied} =
               RunEngine.input(
                 engine1b,
                 "settle-publish-terminal",
                 outcome,
                 verified(%{occurrence: {1, 0}, actual: 1, dispatch: "dispatched"})
               )

      assert_receive {:DOWN, ^intent1b_ref, :process, ^intent1b, :normal}, 5_000
      refute Process.alive?(intent1b)
      assert :sys.get_state(engine1b).intents == %{}
      assert :sys.get_state(engine1b).intent_monitors == %{}
      GenServer.stop(engine1b)

      # 2. Standalone GenServer.stop stops live EffectIntent via terminate/2.
      c2 =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish2", "tool_call")])]}}
        )

      {:ok, engine2} = RunEngine.start_link(Keyword.delete(c2.opts, :name))
      assert {:ok, :applied} = send_input(engine2)
      assert_receive {:effect_started, provider2, _}, 5_000
      assert [intent2] = Map.values(:sys.get_state(engine2).intents)
      intent2_ref = Process.monitor(intent2)

      assert :ok = GenServer.stop(engine2)
      assert_receive {:DOWN, ^intent2_ref, :process, ^intent2, :normal}, 5_000
      refute Process.alive?(intent2)
      send(provider2, {:result, %{}})

      # 3. Forceful Process.exit(engine, :kill) also terminates linked EffectIntent.
      c3 =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish3", "tool_call")])]}}
        )

      {:ok, engine3} = RunEngine.start_link(Keyword.delete(c3.opts, :name))
      Process.unlink(engine3)
      assert {:ok, :applied} = send_input(engine3)
      assert_receive {:effect_started, provider3, _}, 5_000
      assert [intent3] = Map.values(:sys.get_state(engine3).intents)
      intent3_ref = Process.monitor(intent3)

      Process.exit(engine3, :kill)
      assert_receive {:DOWN, ^intent3_ref, :process, ^intent3, :killed}, 5_000
      refute Process.alive?(intent3)
      send(provider3, {:result, %{}})

      # 4. Early abnormal EffectIntent exit during start_link never crashes RunEngine (trap_exit active).
      c4 =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish4", "tool_call")])]}}
        )

      crashing_intent =
        Keyword.put(c4.opts[:effect_intent]["effect"], :host, {
          Elzoo.EffectIntent.StoreHost,
          %{
            store: c4.store,
            authorize: fn _, _ -> Process.exit(self(), :kill) end
          }
        })

      {:ok, engine4} =
        RunEngine.start_link(
          c4.opts
          |> Keyword.delete(:name)
          |> Keyword.put(:effect_intent, %{"effect" => crashing_intent})
        )

      assert {:error, :intent_recovery} = send_input(engine4)
      assert Process.alive?(engine4)
      assert {:ok, %{reconciliation: :intent_recovery}} = RunEngine.status(engine4)
      GenServer.stop(engine4)
    end

    test "fence_unpaired/2 stops live EffectIntent processes before exiting" do
      source = %{
        id: "events",
        version: 1,
        head: fn _scope -> {:ok, %{revision: 0, low_water: 0}} end,
        read: fn _scope, _id -> {:error, :not_found} end
      }

      req_v2 = %{
        "type" => "request",
        "version" => 2,
        "actions" => [
          action("publish", "tool_call"),
          action("wait1", "wait_event")
        ]
      }

      c =
        fixture(
          protocol_version: 2,
          event_source: source,
          pattern: {TestPattern, :step, %{requests: [req_v2]}}
        )

      {:ok, engine} = RunEngine.start_link(Keyword.delete(c.opts, :name))
      Process.unlink(engine)
      assert {:ok, :applied} = RunEngine.input(engine, "start", start_input_v2(), verified())
      assert_receive {:effect_started, provider, _}, 5_000

      assert [intent] = Map.values(:sys.get_state(engine).intents)
      assert Process.alive?(intent)
      intent_ref = Process.monitor(intent)
      engine_ref = Process.monitor(engine)

      # Append an unpaired outside_event input row directly to the Unit store so a retry hits fence_unpaired/2.
      {:ok, existing_rows, head} = DurableLog.read(c.store, c.prefix, 1, 10)
      template = Enum.find(existing_rows, &(&1.kind == "input"))
      event_id = "unpaired-fence-event"

      outside_neutral = %{
        "type" => "input",
        "version" => 2,
        "kind" => "outside_event",
        "event_id" => "ev-1",
        "source_id" => "events",
        "correlation_id" => "corr-1",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"ok" => true}
      }

      outside_context = %{
        run_id: "run",
        attempt_id: "attempt",
        occurrence: {1, 1},
        actual: 0,
        dispatch: "not_dispatched"
      }

      unpaired_record = %{
        version: 2,
        kind: :protocol,
        id: event_id,
        input: Map.put(outside_neutral, "at_ms", 2_000),
        run_id: "run",
        attempt_id: "attempt",
        correlation: %{occurrence: {1, 1}},
        context: %{}
      }

      payload = :erlang.term_to_binary({1, {event_id, unpaired_record}})
      nonce = :crypto.strong_rand_bytes(16)

      row =
        template
        |> Map.delete(:lookup_key)
        |> Map.merge(%{
          sequence: head.revision + 1,
          payload: payload,
          nonce: nonce
        })

      row = %{row | digest: DurableLog.digest(row)}

      req = %{
        stream: c.prefix,
        expected: head.revision,
        target: head.revision + 1,
        nonce: nonce,
        digest: row.digest
      }

      assert {:committed, _} =
               DurableLog.Store.write(c.store, :append, [c.prefix, head.revision, [row], []], req)

      assert {:error, :delivery_unknown} =
               RunEngine.input(engine, event_id, outside_neutral, outside_context)

      assert_receive {:DOWN, ^intent_ref, :process, ^intent, :normal}, 5_000
      assert_receive {:DOWN, ^engine_ref, :process, ^engine, :normal}, 5_000
      refute Process.alive?(intent)
      send(provider, {:result, %{}})
    end

    test "timed-out intent stop stays tracked across settlement until terminate/2 force-kills it" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      {:ok, engine} = RunEngine.start_link(Keyword.delete(c.opts, :name))
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}, 5_000
      assert [real_intent] = Map.values(:sys.get_state(engine).intents)
      send(provider, {:result, %{"ok" => true}})
      GenServer.stop(real_intent)

      {:ok, blocking} = BlockingIntent.start_link()
      Process.unlink(blocking)
      blocking_ref = Process.monitor(blocking)

      :sys.replace_state(engine, fn s ->
        ref = Process.monitor(blocking)

        %{
          s
          | intents: %{{1, 0} => blocking},
            intent_monitors: %{ref => {1, 0}}
        }
      end)

      outcome = %{
        "type" => "input",
        "version" => 1,
        "kind" => "action_outcome",
        "action_id" => "publish",
        "outcome" => "completed",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"ok" => true}
      }

      # BlockingIntent reports terminal status {:Confirmed, 1}, so stop_intent_entry/3 attempts
      # GenServer.stop(blocking, :normal, 5_000) and times out. The entry and monitor must stay
      # tracked in state rather than being dropped.
      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "settle-blocking",
                 outcome,
                 verified(%{occurrence: {1, 0}, actual: 1, dispatch: "dispatched"})
               )

      assert Process.alive?(blocking)
      state_after = :sys.get_state(engine)
      assert state_after.intents == %{{1, 0} => blocking}
      assert map_size(state_after.intent_monitors) == 1

      # Standalone shutdown invokes terminate/2, which sees the still-tracked intent and force-kills it.
      assert :ok = GenServer.stop(engine, :normal, 10_000)
      assert_receive {:DOWN, ^blocking_ref, :process, ^blocking, :killed}, 5_000
      refute Process.alive?(blocking)
    end

    test "consume_resource/3 retires terminal cleanup intent when closed Resource returns final non-empty entries" do
      open_action = %{
        "id" => "open",
        "kind" => "resource_open",
        "schema_id" => "elzoo.run-resource.action",
        "schema_version" => 1,
        "payload" => %{"run_id" => "run", "resource_name" => "document", "data" => %{}}
      }

      c = fixture(pattern: {TestPattern, :step, %{requests: [request([open_action])]}})
      {owner, bindings} = resource(c)
      engine = start(c, bindings: bindings, resources: %{"document" => owner})

      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opener, _}, 5_000
      opener_ref = Process.monitor(opener)

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "open-evidence",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      send(opener, {:result, %{}})
      assert_receive {:DOWN, ^opener_ref, :process, ^opener, _}, 5_000
      assert {:ok, :applied} = RunEngine.input(engine, "consume-open", wake(), verified())

      # End the Run on the owner so observing the terminal view triggers Resource cleanup dispatch.
      {:ok, run_view} = Elzoo.RunApprovalRelease.status(c.run, "run")

      assert {:ok, _, _} =
               Elzoo.RunApprovalRelease.command(c.run, %{
                 kind: :complete,
                 run_id: "run",
                 attempt_id: "attempt",
                 expected_revision: run_view.revision,
                 outcome: :failed,
                 reason: "close_cleanup_test",
                 evidence_ref: nil
               })

      assert {:ok, :applied} = RunEngine.input(engine, "observe-ending", wake(), verified())
      assert_receive {:effect_started, closing, close_req}, 5_000
      assert Jason.decode!(close_req.arguments)["operation"] == "resource_close"
      closing_ref = Process.monitor(closing)

      cleanup_key = {:resource, "document", ["tenant", "account", "effect", "publish", "cleanup"]}
      assert %{^cleanup_key => cleanup_intent} = :sys.get_state(engine).intents
      cleanup_ref = Process.monitor(cleanup_intent)

      # Close the Resource (creating final non-empty entries alongside phase: :closed) and let
      # the cleanup EffectIntent persist its {:Confirmed, 1} observation.
      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "close-evidence",
                 at_ms: 3_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "cleanup"],
                    {:completed, %{opened_at_ms: 2_000, closed_at_ms: 3_000}}}
               })

      send(closing, {:result, %{}})
      assert_receive {:DOWN, ^closing_ref, :process, ^closing, _}, 5_000
      assert %{phase: {:Confirmed, 1}} = EffectIntent.status(cleanup_intent)

      # Verify the Resource read returns non-empty final entries with phase: :closed right before consume.
      cursor = unit_state(c).control.cursors["document"]

      assert {:ok, %{entries: [_ | _], state: %{phase: :closed}}} =
               Elzoo.RunResource.read(owner, cursor)

      # One wake consumes the final entries AND immediately stops the terminal cleanup intent.
      assert {:ok, :applied} = RunEngine.input(engine, "consume-close", wake(), verified())
      assert_receive {:DOWN, ^cleanup_ref, :process, ^cleanup_intent, :normal}, 5_000
      refute Process.alive?(cleanup_intent)
      refute Map.has_key?(:sys.get_state(engine).intents, cleanup_key)
      GenServer.stop(engine)
    end
  end

  defp unit_state(c) do
    {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
    DurableUnit.snapshot(unit)
  end
end
