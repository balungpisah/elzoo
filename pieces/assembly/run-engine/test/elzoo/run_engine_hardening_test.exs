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

defmodule Elzoo.RunEngineHardeningTest do
  use ExUnit.Case, async: false
  import Elzoo.RunEngine.TestHelper
  alias Elzoo.{DurableLog, DurableUnit, DynamicUnits, RunEngine}
  alias Elzoo.RunEngine.{TestPattern}
  alias Elzoo.RunEngineHardeningTest.{CountingStore, CrashPattern, ResourceProxy}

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
            [name: {:via, nil, :x}]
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

  defp unit_state(c) do
    {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
    DurableUnit.snapshot(unit)
  end
end
