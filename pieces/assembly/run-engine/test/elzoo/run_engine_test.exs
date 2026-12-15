# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_engine_test_helper.exs", __DIR__)
Code.require_file("../../examples/document_publication.exs", __DIR__)

defmodule Elzoo.RunEngineTest.Work do
  # Work of a schema-map binding: it reports which binding's work ran, with the
  # payload of the action, and completes with that payload.
  def run(parent, tag, payload) do
    send(parent, {:work_ran, tag, payload})
    payload
  end
end

defmodule Elzoo.RunEngineTest.ResultReadProbe do
  def step(state, input) do
    if parent = Process.whereis(:run_engine_result_read_probe),
      do: send(parent, {:result_read_callback, :pattern})

    Elzoo.RunEngine.TestPattern.step(state, input)
  end
end

# Script the public directory call replies, independently of the real Store
# reply-loss cases below. Each unexpected operation fails rather than waiting.
defmodule Elzoo.RunEngineTest.UnitStopProbe do
  use GenServer

  def start_link(state), do: GenServer.start_link(__MODULE__, state)
  def init(state), do: {:ok, state}

  def handle_call({op, "unit"}, _from, %{test: test, script: script} = state) do
    send(test, {:unit_stop_call, self(), op})

    case script do
      [{^op, :hold} | rest] ->
        {:noreply, %{state | script: rest}}

      [{^op, :hold_process} | rest] ->
        # A real sys request must block here, independent of the caller's
        # timeout. The test also releases it in its own after clause.
        receive do
          :release -> :ok
        after
          10_000 -> :ok
        end

        {:reply, {:error, :busy}, %{state | script: rest}}

      [{^op, reply} | rest] ->
        {:reply, reply, %{state | script: rest}}

      {:repeat_find, reply} when op == :find ->
        {:reply, reply, state}

      _ ->
        {:reply, {:error, :unexpected_operation}, state}
    end
  end
end

defmodule Elzoo.RunEngineTest do
  use ExUnit.Case, async: false
  import Elzoo.RunEngine.TestHelper
  alias Elzoo.{DurableUnit, DynamicUnits, PayloadSchema, RunEngine}
  alias Elzoo.EffectIntent.Binding
  alias Elzoo.RunEngine.{ChangedAccountBinding, TestBinding, TestPattern}
  alias Elzoo.RunEngineTest.{ResultReadProbe, Work}
  alias Elzoo.RunEngine.DocumentPublication
  alias Elzoo.RunApprovalRelease, as: Run
  alias Elzoo.DurableLog.PostgresHarness

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  setup_all do
    pid = database()
    {:ok, registry} = Registry.start_link(keys: :unique, name: Elzoo.RunEngine.TestRegistry)
    {:ok, units} = Registry.start_link(keys: :unique, name: Elzoo.RunEngine.UnitRegistry)
    for p <- [registry, units], do: Process.unlink(p)
    on_exit(fn -> for p <- [registry, units, pid], Process.alive?(p), do: Supervisor.stop(p) end)
    :ok
  end

  describe "ELZ-588 fixture settlement" do
    test "the terminal path observes absence even if the departing Unit is still live" do
      probe =
        unit_stop_probe([
          {:find, {:ok, self()}},
          {:find, {:error, :busy}},
          {:find, :not_found},
          {:stop, :ok}
        ])

      assert :ok = stop_settled_unit!(probe, "unit", :absent)
      for op <- [:find, :find, :find, :stop], do: assert_receive({:unit_stop_call, ^probe, ^op})
      refute_received {:unit_stop_call, ^probe, _}
    end

    test "a stable fixture permits a live survivor or an absent Unit, not busy" do
      for stable <- [{:ok, self()}, :not_found] do
        probe =
          unit_stop_probe([{:find, {:error, :busy}}, {:find, stable}, {:stop, :ok}])

        assert :ok = stop_settled_unit!(probe, "unit")
        for op <- [:find, :find, :stop], do: assert_receive({:unit_stop_call, ^probe, ^op})
        refute_received {:unit_stop_call, ^probe, _}
      end
    end

    test "an unexpected find error fails without attempting a stop" do
      probe = unit_stop_probe([{:find, {:error, :unavailable}}])

      assert_raise ExUnit.AssertionError,
                   ~r/unexpected Unit find reply: \{:error, :unavailable\}/,
                   fn ->
                     stop_settled_unit!(probe, "unit")
                   end

      assert_receive {:unit_stop_call, ^probe, :find}
      refute_received {:unit_stop_call, ^probe, _}
    end

    test "cold reads observe confirmed absence after the single successful stop" do
      probe =
        unit_stop_probe([
          {:find, {:ok, self()}},
          {:stop, :ok},
          {:find, {:ok, self()}},
          {:find, {:error, :busy}},
          {:find, :not_found}
        ])

      assert :ok = stop_cold_unit!(probe, "unit")

      for op <- [:find, :stop, :find, :find, :find],
          do: assert_received({:unit_stop_call, ^probe, ^op})

      refute_received {:unit_stop_call, ^probe, _}
    end

    test "a blocked post-stop absence observation fails without a second stop" do
      probe = unit_stop_probe([{:find, {:ok, self()}}, {:stop, :ok}, {:find, :hold}])
      owner = settlement_owner(fn -> stop_cold_unit!(probe, "unit", 500) end)

      for op <- [:find, :stop, :find],
          do: assert_receive({:unit_stop_call, ^probe, ^op}, 5_000)

      message = settlement_failure_message(owner)
      assert message =~ "Unit did not settle; find still pending; last find: :post_stop"
      refute_received {:unit_stop_call, ^probe, :stop}
    end

    test "a failed stop retains the last successful find and redacted directory and supervisor evidence" do
      supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: make_ref())
      {:ok, unit} = DynamicSupervisor.start_child(supervisor, {Agent, fn -> nil end})

      probe =
        unit_stop_probe(
          [{:find, {:ok, unit}}, {:stop, {:error, :busy}}],
          %{
            supervisor: supervisor,
            entries: %{
              "unit" => %{
                phase: :reconciling,
                pid: unit,
                terminal: false,
                private: "not diagnostic data"
              }
            }
          }
        )

      error = assert_raise ExUnit.AssertionError, fn -> stop_settled_unit!(probe, "unit") end
      assert error.message =~ "single Unit stop returned {:error, :busy}; last find: {:ok, :pid}"

      assert error.message =~ "directory entry: %{"
      assert error.message =~ "phase: :reconciling"
      assert error.message =~ "pid_alive: true"
      assert error.message =~ "terminal: false"

      assert error.message =~ "supervisor: %{"
      assert error.message =~ "entry_pid_listed: true"
      assert error.message =~ "live: 1"
      assert error.message =~ "specs: 1"
      refute error.message =~ "not diagnostic data"
      refute error.message =~ inspect(unit)
    end

    test "a blocked directory diagnostic cannot extend the settlement wait without bound" do
      probe = unit_stop_probe([{:find, :hold_process}])
      owner = settlement_owner(fn -> stop_settled_unit!(probe, "unit", :stable, 500) end)

      try do
        assert_receive {:unit_stop_call, ^probe, :find}, 5_000
        message = settlement_failure_message(owner, 3_000)
        assert message =~ "Unit did not settle; find still pending; last find: :unobserved"
        assert message =~ "directory entry: :unavailable; supervisor: :unavailable"
        refute_received {:unit_stop_call, ^probe, :stop}
      after
        send(probe, :release)
      end
    end

    test "a blocked supervisor diagnostic preserves the original stop failure" do
      supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: make_ref())

      probe =
        unit_stop_probe(
          [{:find, :not_found}, {:stop, {:error, :busy}}],
          %{supervisor: supervisor, entries: %{}}
        )

      :ok = :sys.suspend(supervisor)

      try do
        owner = settlement_owner(fn -> stop_settled_unit!(probe, "unit") end)
        assert_receive {:unit_stop_call, ^probe, :stop}, 5_000
        message = settlement_failure_message(owner, 3_000)
        assert message =~ "single Unit stop returned {:error, :busy}; last find: :not_found"
        assert message =~ "directory entry: :absent; supervisor: :unavailable"
      after
        :ok = :sys.resume(supervisor)
      end
    end

    test "persistent busy exhausts the total bound without a stop" do
      assert_unit_stop_bound({:repeat_find, {:error, :busy}}, "{:error, :busy}")
    end

    test "a held find cannot outlive the total bound" do
      assert_unit_stop_bound([{:find, :hold}], "find still pending")
    end
  end

  defp assert_unit_stop_bound(script, last) do
    probe = unit_stop_probe(script)

    owner = settlement_owner(fn -> stop_settled_unit!(probe, "unit", :stable, 500) end)

    assert_receive {:unit_stop_call, ^probe, :find}, 5_000
    message = settlement_failure_message(owner)
    assert message =~ "Unit did not settle"
    assert message =~ last
    refute_received {:unit_stop_call, ^probe, :stop}
  end

  defp settlement_owner(fun) do
    Task.async(fn ->
      try do
        fun.()
      rescue
        e in ExUnit.AssertionError -> {:failed, Exception.message(e)}
      end
    end)
  end

  defp settlement_failure_message(owner, timeout \\ 5_000) do
    # Independent safety wait catches failures of the fixture's inner bound.
    assert {:ok, {:failed, message}} =
             Task.yield(owner, timeout) || Task.shutdown(owner, :brutal_kill)

    message
  end

  defp unit_stop_probe(script, diagnostic \\ %{}) do
    state =
      Map.merge(%{test: self(), script: script, entries: %{}, supervisor: nil}, diagnostic)

    start_supervised!({Elzoo.RunEngineTest.UnitStopProbe, state}, id: make_ref())
  end

  describe "Recorded cycle and non-agent flow" do
    test "document publication uses typed nested validation, person, genuine consent and actual completion map" do
      document = %{"target" => "public", "title" => "Checked document"}
      c = fixture(pattern: {DocumentPublication, :step, %{stage: :validate, document: document}})
      require_approval(c)

      bindings =
        Map.update!(c.opts[:bindings], "nested_callable", fn binding ->
          binding =
            Map.put(binding, :facts, fn action -> Map.put(binding.facts.(action), :estimate, 2) end)

          Map.put(binding, :nested, fn action ->
            %{
              budget_id: "validation",
              incarnation: "sealed",
              mfa: {DocumentPublication, :validation},
              initial_state: :start,
              schema_id: "message",
              schema_version: 1,
              payload: action["payload"]
            }
          end)
        end)

      engine =
        start(c,
          bindings: bindings,
          gate: %{id: "publication", version: 1, call: &DocumentPublication.gate/2}
        )

      assert {:ok, :applied} = send_input(engine)

      waiting =
        wait_for(engine, fn v ->
          Enum.any?(v.slots, fn {_, s} -> s.action_id == "material" and s.phase == :waiting end)
        end)

      {person_key, _} = Enum.find(waiting.slots, fn {_, s} -> s.action_id == "material" end)

      answer =
        result("material", %{"citation" => "reviewed"})
        |> Map.delete("outcome")
        |> Map.merge(%{"kind" => "person_answer", "person_id" => "person"})

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "material",
                 answer,
                 verified(%{occurrence: person_key, verified_person: "person"})
               )

      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals
      refute_receive {:effect_started, _, _}

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "approve",
                 %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                 verified()
               )

      assert_receive {:effect_started, provider, req}

      assert Jason.decode!(req.arguments) ==
               Map.put(document, "material", %{"citation" => "reviewed"})

      {publication_key, _} =
        Enum.find(view(engine).slots, fn {_, s} -> s.action_id == "publication" end)

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "publication-result",
                 result("publication", %{"published" => true}),
                 verified(%{occurrence: publication_key, actual: 1, dispatch: "dispatched"})
               )

      # The host acknowledges only after this applied result.
      send(provider, {:result, %{"published" => true}})
      assert view(engine).outcome == :completed
      {:ok, evidence, _} = Elzoo.DurableLog.read(c.store, "evidence", 1, 10)
      [row] = evidence

      assert {:ok,
              %{
                run_id: "run",
                operation_id: "operation",
                attempt_id: "attempt",
                action_id: "publication"
              }} =
               Elzoo.EffectIntent.Model.decode_term(row.payload, 131_072)

      assert {:ok, audit} = DocumentPublication.audit(c.store, c.prefix)
      assert map_size(audit.settlements) == 6
      assert map_size(audit.charges) == 6

      assert DocumentPublication.gate(
               {:PatternStep,
                %{"actions" => [action("restricted", "tool_call", %{"target" => "restricted"})]}},
               %{}
             ) == {:deny, "restricted_target"}
    end

    test "input precedes evaluation, zero output and stable retry preserve recorded time" do
      c = fixture()
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      Agent.update(c.clock, fn _ -> 3_001 end)
      assert {:ok, :duplicate} = send_input(engine)
      assert view(engine).request_count == 0
      assert length(rows(c)) == 4

      assert {:error, :input_id_conflict} =
               RunEngine.input(
                 engine,
                 "start",
                 put_in(start_input()["payload"], %{"different" => true}),
                 verified()
               )
    end

    test "missing cap refuses and invalid output charges without an action" do
      c = fixture()

      assert {:error, :invalid_options_or_recovery} =
               RunEngine.start_link(Keyword.delete(c.opts, :request_cap))

      engine = start(c, pattern: {TestPattern, :step, %{requests: [:invalid]}})
      assert {:ok, :applied} = send_input(engine)
      assert %{request_count: 1, slots: %{}, classification: :invalid_request} = view(engine)
    end
  end

  describe "Gate order and denial" do
    test "all schema-rejected occurrences consume identities but never call gate or reserve" do
      bad = Map.put(action("a"), "schema_id", "unknown")

      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([bad]), request([action("a")])]}}
        )

      engine =
        start(c,
          gate: %{
            id: "gate",
            version: 1,
            call: fn _, _ -> flunk("schema/identity rejection reached gate") end
          }
        )

      assert {:ok, :applied} = send_input(engine)
      v = view(engine)
      assert v.request_count == 2
      assert v.slots[{1, 0}].outcome == "refused"
      assert v.slots[{2, 0}].outcome == "refused"
      assert Enum.all?(v.joins, fn {_, join} -> join.closed and join.outcome == :failed end)
      assert {:ok, audit} = DocumentPublication.audit(c.store, c.prefix)
      assert audit.verdicts == %{}
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)

      assert Enum.all?(DurableUnit.snapshot(unit).slots, fn {_, slot} ->
               not Map.has_key?(slot, :reservation)
             end)
    end

    test "denied sibling commits one refusal without reservation while allowed local completes" do
      c =
        fixture(
          pattern:
            {TestPattern, :step, %{requests: [request([action("denied"), action("allowed")])]}}
        )

      parent = self()

      gate = %{
        id: "gate",
        version: 1,
        call: fn {:PatternStep, map}, context ->
          [a] = map["actions"]
          send(parent, {:gate, a["id"], context})
          if a["id"] == "denied", do: {:deny, "restricted"}, else: :allow
        end
      }

      bindings =
        Map.update!(c.opts[:bindings], "local_work", fn binding ->
          Map.put(binding, :work, fn a ->
            {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
            state = DurableUnit.snapshot(unit)
            assert %{verdict: %{verdict: :allow}, phase: :ready} = state.slots[{1, 1}]
            {TestPattern, :work, [a["payload"]]}
          end)
        end)

      engine = start(c, gate: gate, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      view = wait_for(engine, fn v -> Enum.all?(v.slots, fn {_, s} -> s.phase == :settled end) end)
      assert view.slots[{1, 0}].outcome == "refused"
      assert view.slots[{1, 1}].outcome == "completed"
      assert view.joins[1] == %{closed: true, outcome: :partial}

      assert_receive {:gate, "denied",
                      %{tenant: "tenant", proposer: "principal", effect_class: "compute"}}

      assert_receive {:gate, "allowed", _}
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      state = DurableUnit.snapshot(unit)
      refute Map.has_key?(state.slots[{1, 0}], :reservation)

      assert {:Transition, _, {:some, {:status, %{committed: 1, reserved: 0}}}} =
               Elzoo.Budget.step(state.control.budgets["root"].state, {3_000, :status})
    end

    test "raise throw exit malformed and invalid reason fail closed" do
      for call <- [
            fn _, _ -> raise "private" end,
            fn _, _ -> throw(:private) end,
            fn _, _ -> exit(:private) end,
            fn _, _ -> :bad end,
            fn _, _ -> {:deny, "BAD"} end
          ] do
        c = fixture(pattern: {TestPattern, :step, %{requests: [request([action("a")])]}})
        engine = start(c, gate: %{id: "gate", version: 1, call: call})
        assert {:ok, :applied} = send_input(engine)
        assert view(engine).slots[{1, 0}].verdict.reason == "gate_failure"
        assert view(engine).joins[1].outcome == :failed
      end
    end
  end

  describe "Durable budget and nested share" do
    test "monetary exhaustion stops below the request cap without discarding the accepted result" do
      for rule <- [:pause, :finish] do
        c =
          fixture(
            pattern: {TestPattern, :step, %{requests: [request([action("cost", "tool_call")])]}},
            budget: %{cap: 1, unit: "credits", id: "budget", incarnation: "sealed"},
            budget_rule: rule
          )

        engine = start(c)
        assert {:ok, :applied} = send_input(engine)
        assert_receive {:effect_started, provider, _}

        assert {:ok, :applied} =
                 RunEngine.input(
                   engine,
                   "actual",
                   result("cost"),
                   verified(%{occurrence: {1, 0}, actual: 3, dispatch: "dispatched"})
                 )

        assert view(engine).slots[{1, 0}].outcome == "completed"
        assert view(engine).joins[1].closed
        assert view(engine).request_count == 1

        if rule == :finish do
          assert view(engine).outcome == :out_of_budget
        else
          assert view(engine).phase == :paused

          assert {:ok, :applied} =
                   RunEngine.control(
                     engine,
                     "continue-money",
                     %{kind: :continue, person_id: "person", run_deadline: 60_000},
                     verified(%{verified_person: "person"})
                   )

          assert view(engine).phase == :paused
        end

        send(provider, {:result, %{}})
      end
    end

    test "child finish does not release its parent share before outstanding actual cost" do
      c =
        fixture(
          pattern:
            {TestPattern, :step, %{requests: [request([action("nested", "nested_callable")])]}},
          budget: %{cap: 5, unit: "credits", id: "budget", incarnation: "sealed"}
        )

      base = c.opts[:bindings]["nested_callable"]

      nested = %{
        base
        | facts: fn a -> %{base.facts.(a) | estimate: 5} end,
          nested: fn a ->
            %{
              base.nested.(a)
              | initial_state: %{
                  requests: [
                    request([action("slow", "tool_call"), finish_action("finish-child")])
                  ]
                }
            }
          end
      }

      engine = start(c, bindings: Map.put(c.opts[:bindings], "nested_callable", nested))
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}
      assert view(engine).slots[{1, 0}].phase == :running
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      budget = DurableUnit.snapshot(unit).control.budgets["root"].state

      assert {:Transition, _, {:some, {:status, %{committed: 0, reserved: 5}}}} =
               Elzoo.Budget.step(budget, {2_000, :status})

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "child-actual",
                 result("slow"),
                 verified(%{occurrence: {2, 0}, actual: 7, dispatch: "dispatched"})
               )

      assert view(engine).slots[{1, 0}].outcome == "completed"
      budget = DurableUnit.snapshot(unit).control.budgets["root"].state

      assert {:Transition, _, {:some, {:status, %{committed: 7, reserved: 0}}}} =
               Elzoo.Budget.step(budget, {2_000, :status})

      send(provider, {:result, %{}})
    end

    test "charge-stopped child propagates later actual without changing its settled parent outcome" do
      c =
        fixture(
          pattern:
            {TestPattern, :step, %{requests: [request([action("nested", "nested_callable")])]}},
          request_cap: 2,
          budget: %{cap: 5, unit: "credits", id: "budget", incarnation: "sealed"}
        )

      base = c.opts[:bindings]["nested_callable"]

      nested = %{
        base
        | facts: fn a -> %{base.facts.(a) | estimate: 5} end,
          nested: fn a ->
            %{
              base.nested.(a)
              | initial_state: %{
                  requests: [
                    request([action("slow", "tool_call"), action("person", "ask_person")]),
                    request([action("excess")])
                  ]
                }
            }
          end
      }

      engine = start(c, bindings: Map.put(c.opts[:bindings], "nested_callable", nested))
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}

      answer = %{
        "type" => "input",
        "version" => 1,
        "kind" => "person_answer",
        "action_id" => "person",
        "person_id" => "person",
        "schema_id" => "message",
        "schema_version" => 1,
        "payload" => %{}
      }

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "person-answer",
                 answer,
                 verified(%{occurrence: {2, 1}, verified_person: "person", actual: 0})
               )

      assert view(engine).slots[{1, 0}].outcome == "out_of_budget"
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      budget = DurableUnit.snapshot(unit).control.budgets["root"].state

      assert {:Transition, _, {:some, {:status, %{committed: 0, reserved: 5}}}} =
               Elzoo.Budget.step(budget, {2_000, :status})

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "child-actual",
                 result("slow"),
                 verified(%{occurrence: {2, 0}, actual: 7, dispatch: "dispatched"})
               )

      assert view(engine).slots[{1, 0}].outcome == "out_of_budget"
      assert view(engine).request_count == 3
      budget = DurableUnit.snapshot(unit).control.budgets["root"].state

      assert {:Transition, _, {:some, {:status, %{committed: 7, reserved: 0}}}} =
               Elzoo.Budget.step(budget, {2_000, :status})

      send(provider, {:result, %{}})
    end

    test "sibling reservations cannot overspend; overage persists and unknown is never released as zero" do
      for {outcome, actual, committed, reserved} <- [
            {"completed", 3, 3, 0},
            {"unknown", nil, 0, 1},
            {"refused", 0, 0, 0}
          ] do
        c =
          fixture(
            pattern:
              {TestPattern, :step,
               %{
                 requests: [
                   request([
                     action("first", "tool_call"),
                     action("sibling", "tool_call")
                   ])
                 ]
               }},
            budget: %{cap: 1, unit: "credits", id: "budget", incarnation: "sealed"}
          )

        engine = start(c)
        assert {:ok, :applied} = send_input(engine)
        assert_receive {:effect_started, provider, _}
        assert view(engine).slots[{1, 1}].outcome == "out_of_budget"
        refute_receive {:effect_started, _, _}

        assert {:ok, :applied} =
                 RunEngine.input(
                   engine,
                   "settle",
                   Map.put(result("first"), "outcome", outcome),
                   verified(%{occurrence: {1, 0}, actual: actual, dispatch: "dispatched"})
                 )

        {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
        budget = DurableUnit.snapshot(unit).control.budgets["root"]

        assert {:Transition, _, {:some, {:status, %{committed: ^committed, reserved: ^reserved}}}} =
                 Elzoo.Budget.step(budget.state, {2_001, :status})

        GenServer.stop(engine)
        engine = start(c)
        assert view(engine).joins[1].closed
        assert DurableUnit.snapshot(unit).control.budgets["root"] == budget
        send(provider, {:result, %{}})
        refute_receive {:effect_started, _, _}
      end
    end

    test "room period needs a distinct explicit Run after settlement and retains lifetime capacity" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("one")]), :invalid]}},
          request_cap: 1
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert wait_for(engine, &(&1.outcome == :out_of_budget)).request_count == 2
      GenServer.stop(engine)
      {:ok, old} = Run.status(c.run, "run")

      assert {:ok, revision, _} =
               Run.command(c.run, %{
                 kind: :create,
                 run_id: "period-two",
                 operation_id: "operation-two",
                 provider_refs: %{},
                 expected_revision: old.revision
               })

      assert {:ok, _, _} =
               Run.command(c.run, %{
                 kind: :begin_attempt,
                 run_id: "period-two",
                 attempt_id: "second",
                 expected_revision: revision
               })

      engine = start(c, run_id: "period-two")
      assert view(engine).request_count == 0
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      assert DurableUnit.snapshot(unit).control.lifetime == 1
      context = verified(%{run_id: "period-two", attempt_id: "second"})
      assert {:error, :input_id_conflict} = RunEngine.input(engine, "start", start_input(), context)
      assert {:ok, :applied} = RunEngine.input(engine, "period-two-input", start_input(), context)
      assert wait_for(engine, &(&1.outcome == :out_of_budget)).request_count == 2
      assert DurableUnit.snapshot(unit).control.lifetime == 2
    end

    test "sealed request charge and Budget generation survive Attempt changes and restart" do
      c = fixture(pattern: {TestPattern, :step, %{requests: [:invalid]}}, request_cap: 3)

      assert {:error, :invalid_options_or_recovery} =
               RunEngine.start_link(Keyword.delete(c.opts, :budget))

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "attempt-change",
                 %{kind: :begin_attempt, attempt_id: "second"},
                 verified()
               )

      assert view(engine).request_count == 1
      assert view(engine).attempt_id == "second"
      GenServer.stop(engine)
      engine = start(c)
      assert view(engine).request_count == 1

      assert {:error, :incompatible_recovery} =
               RunEngine.start_link(c.opts |> Keyword.delete(:name) |> Keyword.put(:request_cap, 4))

      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      state = DurableUnit.snapshot(unit)

      assert {:Transition, _, {:some, {:status, %{generation: {"sealed", 1}, committed: 0}}}} =
               Elzoo.Budget.step(state.control.budgets["root"].state, {2_000, :status})
    end

    test "nested denial chain uses shared charge and settles its previously admitted parent" do
      root = request([action("nested", "nested_callable")])
      c = fixture(pattern: {TestPattern, :step, %{requests: [root]}}, request_cap: 3)
      base = c.opts[:bindings]["nested_callable"]

      bindings =
        Map.put(c.opts[:bindings], "nested_callable", %{
          base
          | nested: fn a ->
              %{base.nested.(a) | mfa: {TestPattern, :chain}, initial_state: 0}
            end
        })

      engine =
        start(c,
          bindings: bindings,
          gate: %{
            id: "gate",
            version: 1,
            call: fn {:PatternStep, m}, _ ->
              if hd(m["actions"])["kind"] == "nested_callable",
                do: :allow,
                else: {:deny, "restricted"}
            end
          }
        )

      assert {:ok, :applied} = send_input(engine)
      result = view(engine)
      assert result.request_count == 4
      assert result.outcome == :out_of_budget
      assert result.slots[{1, 0}].outcome == "out_of_budget"
      assert map_size(result.slots) == 5
      refute Map.has_key?(result.joins, 4)
    end

    test "deny-all chain charges every output then stops without excess actions" do
      c = fixture(pattern: {TestPattern, :chain, 0}, request_cap: 3)
      parent = self()

      engine =
        start(c,
          gate: %{
            id: "gate",
            version: 1,
            call: fn _, _ ->
              send(parent, :gate_sample)
              {:deny, "restricted"}
            end
          }
        )

      assert {:ok, :applied} = send_input(engine)
      view = view(engine)
      assert view.request_count == 4
      assert view.generation_closed
      assert view.outcome == :out_of_budget
      assert map_size(view.slots) == 6
      refute Map.has_key?(view.joins, 4)
      for _ <- 1..6, do: assert_receive(:gate_sample)
      refute_receive :gate_sample
      assert Enum.all?(view.slots, fn {_, s} -> s.phase == :settled end)
    end
  end

  describe "Person, pause, wake and termination" do
    test "a result accepted while paused reaches the pattern once after continue, including restart" do
      c =
        fixture(
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 request([action("answer", "ask_person")]),
                 request([action("after", "ask_person")])
               ]
             }}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "pause",
                 %{kind: :pause, pause_deadline: 50_000},
                 verified()
               )

      answer =
        result("answer")
        |> Map.put("kind", "person_answer")
        |> Map.put("person_id", "person")
        |> Map.delete("outcome")

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "answer",
                 answer,
                 verified(%{occurrence: {1, 0}, verified_person: "person", actual: 0})
               )

      assert view(engine).joins[1].closed
      assert view(engine).request_count == 1
      GenServer.stop(engine)
      engine = start(c)
      assert view(engine).phase == :paused

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "resume",
                 %{kind: :continue, person_id: "person", run_deadline: 60_000},
                 verified(%{verified_person: "person"})
               )

      assert view(engine).request_count == 2
      assert view(engine).slots[{2, 0}].phase == :waiting

      assert {:ok, :duplicate} =
               RunEngine.input(
                 engine,
                 "answer",
                 answer,
                 verified(%{occurrence: {1, 0}, verified_person: "person", actual: 0})
               )

      assert view(engine).request_count == 2
    end

    test "local action expiry is distinct from global deadline, and pause/continue retains pending local veto" do
      for action <- [:expired, :pause] do
        c = fixture(pattern: {TestPattern, :step, %{requests: [request([action("slow")])]}})
        parent = self()

        bindings =
          Map.update!(
            c.opts[:bindings],
            "local_work",
            &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
          )

        engine = start(c, bindings: bindings)
        assert {:ok, :applied} = send_input(engine)
        assert_receive {:local_started, task}

        if action == :expired do
          Agent.update(c.clock, fn _ -> 40_000 end)
          assert {:ok, :applied} = RunEngine.input(engine, "deadline", wake(), verified())
          assert view(engine).slots[{1, 0}].outcome == "expired"
          assert view(engine).outcome == nil
          send(task, :finish)

          assert {:ok, :applied} =
                   RunEngine.input(
                     engine,
                     "late-result",
                     result("slow"),
                     verified(%{occurrence: {1, 0}})
                   )

          assert view(engine).slots[{1, 0}].outcome == "expired"
        else
          assert {:ok, :applied} =
                   RunEngine.control(
                     engine,
                     "pause",
                     %{kind: :pause, pause_deadline: 50_000},
                     verified()
                   )

          assert view(engine).phase == :paused

          assert {:error, :invalid_control} =
                   RunEngine.control(
                     engine,
                     "unverified",
                     %{kind: :continue, person_id: "person", run_deadline: 60_000},
                     verified()
                   )

          assert {:ok, :applied} =
                   RunEngine.control(
                     engine,
                     "continue",
                     %{kind: :continue, person_id: "person", run_deadline: 60_000},
                     verified(%{verified_person: "person"})
                   )

          assert view(engine).phase == :waiting
          assert view(engine).request_count == 1
          send(task, :finish)

          assert wait_for(engine, &(&1.joins[1][:closed] == true)).slots[{1, 0}].outcome ==
                   "completed"
        end
      end
    end

    test "verified person and deadline equality precede a later answer; generic completion is incompatible" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("ask", "ask_person")])]}}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)

      assert {:ok, :applied} =
               RunEngine.input(engine, "not-person", result("ask"), verified(%{occurrence: {1, 0}}))

      assert view(engine).slots[{1, 0}].phase == :waiting

      answer =
        result("ask")
        |> Map.delete("outcome")
        |> Map.put("kind", "person_answer")
        |> Map.put("person_id", "person")

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "wrong-person",
                 answer,
                 verified(%{occurrence: {1, 0}, verified_person: "other"})
               )

      assert view(engine).slots[{1, 0}].phase == :waiting
      Agent.update(c.clock, fn _ -> 40_000 end)

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "equal-deadline",
                 answer,
                 verified(%{occurrence: {1, 0}, verified_person: "person"})
               )

      assert view(engine).slots[{1, 0}].outcome == "expired"
      assert view(engine).joins[1].closed
    end

    test "both charge-stop rules retain slow within-cap completion and denial obligations" do
      for rule <- [:pause, :finish] do
        first = request([action("slow"), action("deny")])

        c =
          fixture(
            pattern: {TestPattern, :step, %{requests: [first, :invalid]}},
            request_cap: 1,
            budget_rule: rule
          )

        parent = self()

        bindings =
          Map.update!(
            c.opts[:bindings],
            "local_work",
            &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
          )

        gate = %{
          id: "gate",
          version: 1,
          call: fn {:PatternStep, m}, _ ->
            if hd(m["actions"])["id"] == "deny", do: {:deny, "restricted"}, else: :allow
          end
        }

        engine = start(c, bindings: bindings, gate: gate)
        assert {:ok, :applied} = send_input(engine)
        assert_receive {:local_started, task}
        before = view(engine)
        assert before.request_count == 2
        assert before.generation_closed
        assert before.slots[{1, 1}].outcome == "refused"
        assert before.phase == if(rule == :pause, do: :paused, else: :terminal)
        assert before.outcome == if(rule == :finish, do: :out_of_budget, else: nil)
        send(task, :finish)
        after_result = wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
        assert after_result.slots[{1, 0}].outcome == "completed"
        assert after_result.joins[1] == %{closed: true, outcome: :partial}
        assert after_result.request_count == 2
        assert after_result.phase == before.phase
        assert after_result.outcome == before.outcome
      end
    end

    test "exact cap waits for explicit wake; stale Attempt cannot tick deadlines" do
      c = fixture(pattern: {TestPattern, :step, %{requests: [:invalid]}}, request_cap: 1)
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      refute view(engine).generation_closed
      Agent.update(c.clock, fn _ -> 60_000 end)

      assert {:ok, :applied} =
               RunEngine.input(engine, "stale", wake(), verified(%{attempt_id: "old"}))

      refute view(engine).generation_closed
      assert view(engine).outcome == nil
      assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
      assert view(engine).outcome == :out_of_time
      assert view(engine).request_count == 1
    end
  end

  # ELZ-359 (#843): a :resume_input step that gives an input retained while paused,
  # with no slot left active, makes the waiting Run active again for every Run.
  describe "resumed_input_reopens_the_root" do
    test "after continue a resumed answer that opens nothing leaves the Run active, and the next wake reaches the root" do
      Process.register(self(), :run_engine_observer)

      c =
        fixture(
          pattern:
            {TestPattern, :waiting,
             %{
               name: "root",
               script: [
                 request([action("answer", "ask_person")]),
                 :wait,
                 request([action("after", "ask_person")])
               ]
             }}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:pattern_input, "root", %{"kind" => "start"}}
      pause_answer_continue(engine)

      assert_receive {:pattern_input, "root", %{"kind" => "person_answer", "action_id" => "answer"}}
      refute_receive {:pattern_input, _, _}, 200
      assert view(engine).phase == :active
      assert no_slot_active?(unit_state(c))

      engine = restart(c, engine, [])
      assert view(engine).phase == :active
      refute_receive {:pattern_input, _, _}, 200

      assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
      assert_receive {:pattern_input, "root", %{"kind" => "wake"}}
      refute_receive {:pattern_input, _, _}, 200
      view = view(engine)
      assert view.request_count == 2
      assert slot_by(view, "after").phase == :waiting
      Process.unregister(:run_engine_observer)
    end
  end

  describe "resumed_input_with_open_work_stays_waiting" do
    test "running local work keeps the Run waiting after the resumed answer, and a wake is not given to the root" do
      Process.register(self(), :run_engine_observer)
      parent = self()

      c =
        fixture(
          pattern:
            {TestPattern, :waiting,
             %{
               name: "root",
               script: [
                 request([action("answer", "ask_person"), action("work")]),
                 :wait,
                 :wait
               ]
             }}
        )

      bindings =
        Map.update!(
          c.opts[:bindings],
          "local_work",
          &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
        )

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:local_started, task}
      assert_receive {:pattern_input, "root", %{"kind" => "start"}}
      pause_answer_continue(engine)

      assert_receive {:pattern_input, "root", %{"kind" => "person_answer"}}
      assert slot_by(view(engine), "work").phase == :running
      assert view(engine).phase == :waiting

      assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
      refute_receive {:pattern_input, _, _}, 300
      assert view(engine).phase == :waiting
      send(task, :finish)
      Process.unregister(:run_engine_observer)
    end

    test "a second waiting ask keeps the Run waiting after the resumed answer, and a wake is not given to the root" do
      Process.register(self(), :run_engine_observer)

      c =
        fixture(
          pattern:
            {TestPattern, :waiting,
             %{
               name: "root",
               script: [
                 request([action("answer", "ask_person"), action("other", "ask_person")]),
                 :wait,
                 :wait
               ]
             }}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:pattern_input, "root", %{"kind" => "start"}}
      pause_answer_continue(engine)

      assert_receive {:pattern_input, "root", %{"kind" => "person_answer"}}
      assert slot_by(view(engine), "other").phase == :waiting
      assert view(engine).phase == :waiting

      assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
      refute_receive {:pattern_input, _, _}, 300
      assert view(engine).phase == :waiting
      Process.unregister(:run_engine_observer)
    end
  end

  # ELZ-360 (#854): under budget_rule :pause a local-work outcome is committed with the
  # pause deadline that the host's context callback gives when its delivery is handled,
  # not the one of its dispatch. The work is dispatched while the callback gives 30,000
  # and its outcome comes at 35,000, after that deadline, while the callback gives 50,000.
  describe "local_outcome_pause_deadline" do
    test "local_outcome_pauses_on_the_current_deadline" do
      script = [request([action("slow")]), request([action("x", "ask_person")]), :wait]
      {c, bindings, engine, task} = local_outcome_setup(script, request_cap: 1)

      Agent.update(c.context, &Map.put(&1, :pause_deadline, 50_000))
      Agent.update(c.clock, fn _ -> 35_000 end)
      send(task, :finish)

      contexts = await_local_outcome_contexts(c)
      assert_receive {:pattern_input, "root", %{"kind" => "action_outcome", "action_id" => "slow"}}
      assert {:ok, :applied} = RunEngine.input(engine, "w", wake(), later_deadline())
      assert_paused_at(c, engine, 50_000)
      assert contexts == [%{pause_deadline: 50_000}]

      engine = restart(c, engine, bindings: bindings)
      assert_paused_at(c, engine, 50_000)
      refute_receive {:pattern_input, _, _}, 200
      Process.unregister(:run_engine_observer)
    end

    test "local_outcome_exhaustion_pauses_on_the_current_deadline" do
      script = [request([action("slow")]), :wait]

      {c, _, engine, task} =
        local_outcome_setup(script,
          budget: %{cap: 1, unit: "credits", id: "budget", incarnation: "sealed"}
        )

      Agent.update(c.context, &Map.put(&1, :pause_deadline, 50_000))
      Agent.update(c.clock, fn _ -> 35_000 end)
      send(task, :finish)

      # The outcome's actual exhausts the Budget in its own step, so the Run pauses
      # before the root is given the outcome.
      contexts = await_local_outcome_contexts(c)
      refute_receive {:pattern_input, _, _}, 200
      assert {:ok, :applied} = RunEngine.input(engine, "w", wake(), later_deadline())
      assert_paused_at(c, engine, 50_000)
      assert contexts == [%{pause_deadline: 50_000}]
      Process.unregister(:run_engine_observer)
    end

    test "outcome_waiting_in_the_mailbox_takes_the_later_deadline" do
      script = [request([action("slow")]), request([action("x", "ask_person")]), :wait]
      {c, _, engine, task} = local_outcome_setup(script, request_cap: 1)

      # The outcome waits in the suspended engine's mailbox while the callback still
      # gives 30,000; it is handled after the callback gives 50,000.
      :ok = :sys.suspend(engine)
      Agent.update(c.clock, fn _ -> 35_000 end)
      send(task, :finish)
      await_mailbox(engine)
      Agent.update(c.context, &Map.put(&1, :pause_deadline, 50_000))
      Agent.update(c.clock, fn _ -> 36_000 end)
      :ok = :sys.resume(engine)

      contexts = await_local_outcome_contexts(c)
      assert {:ok, :applied} = RunEngine.input(engine, "w", wake(), later_deadline())
      assert_paused_at(c, engine, 50_000)
      assert contexts == [%{pause_deadline: 50_000}]
      # The outcome keeps the time when the work finished, not when it was handled.
      assert local_outcome_times(c) == [35_000]
      Process.unregister(:run_engine_observer)
    end
  end

  # Starts a :pause Run whose root asks local work "slow" that blocks until told, while
  # the context callback gives pause deadline 30,000.
  defp local_outcome_setup(script, overrides) do
    Process.register(self(), :run_engine_observer)
    parent = self()

    c =
      fixture(
        [
          pattern: {TestPattern, :waiting, %{name: "root", script: script}},
          budget_rule: :pause
        ] ++ overrides
      )

    bindings =
      Map.update!(
        c.opts[:bindings],
        "local_work",
        &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
      )

    Agent.update(c.context, &Map.put(&1, :pause_deadline, 30_000))
    engine = start(c, bindings: bindings)
    assert {:ok, :applied} = send_input(engine)
    assert_receive {:pattern_input, "root", %{"kind" => "start"}}
    assert_receive {:local_started, task}, 5_000
    {c, bindings, engine, task}
  end

  # The context of each committed local-work outcome, once one is committed.
  defp await_local_outcome_contexts(c, left \\ 400) do
    contexts =
      for %{kind: "input"} = row <- rows(c),
          {1, {"local:" <> _, record}} <- [:erlang.binary_to_term(row.payload, [:safe])],
          do: record.context

    cond do
      contexts != [] -> contexts
      left == 0 -> flunk("no local-work outcome was committed")
      true -> Process.sleep(5) && await_local_outcome_contexts(c, left - 1)
    end
  end

  defp local_outcome_times(c) do
    for %{kind: "input"} = row <- rows(c),
        {1, {"local:" <> _, record}} <- [:erlang.binary_to_term(row.payload, [:safe])],
        do: record.input["at_ms"]
  end

  defp await_mailbox(pid, left \\ 400) do
    cond do
      Process.info(pid, :message_queue_len) != {:message_queue_len, 0} -> :ok
      left == 0 -> flunk("no message reached the suspended engine")
      true -> Process.sleep(5) && await_mailbox(pid, left - 1)
    end
  end

  # A wake whose own pause deadline (70,000) differs from the outcome's, so that a pause
  # on 50,000 after it comes from the outcome's step.
  defp later_deadline, do: verified(%{pause_deadline: 70_000})

  defp assert_paused_at(c, engine, deadline) do
    assert view(engine).phase == :paused
    lifecycle = unit_state(c).control.lifecycle
    assert {lifecycle.phase, lifecycle.pause_deadline} == {:paused, deadline}
  end

  # Pauses, settles the ask "answer" at {1, 0} with a person answer kept while paused,
  # and continues: the continue reply comes after the retained answer is given.
  defp pause_answer_continue(engine) do
    assert {:ok, :applied} =
             RunEngine.control(
               engine,
               "pause",
               %{kind: :pause, pause_deadline: 50_000},
               verified()
             )

    answer =
      result("answer")
      |> Map.put("kind", "person_answer")
      |> Map.put("person_id", "person")
      |> Map.delete("outcome")

    assert {:ok, :applied} =
             RunEngine.input(
               engine,
               "answer",
               answer,
               verified(%{occurrence: {1, 0}, verified_person: "person", actual: 0})
             )

    assert view(engine).phase == :paused
    refute_received {:pattern_input, _, %{"kind" => "person_answer"}}

    assert {:ok, :applied} =
             RunEngine.control(
               engine,
               "continue",
               %{kind: :continue, person_id: "person", run_deadline: 60_000},
               verified(%{verified_person: "person"})
             )
  end

  defp no_slot_active?(state),
    do: Enum.all?(state.slots, fn {_, s} -> s.phase == :settled and is_nil(s[:pending_input]) end)

  describe "Three reused identities and log reader" do
    test "two reused refusals settle only their occurrences, original result remains original" do
      req = request([action("same")])
      first = request([action("same"), action("trigger")])
      c = fixture(pattern: {TestPattern, :step, %{requests: [first, req, req]}})
      parent = self()

      bindings =
        Map.update!(
          c.opts[:bindings],
          "local_work",
          &Map.put(&1, :work, fn a ->
            if a["id"] == "same",
              do: {TestPattern, :blocked, [parent, a["payload"]]},
              else: {TestPattern, :work, [a["payload"]]}
          end)
        )

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:local_started, task}
      pending = wait_for(engine, &(&1.request_count == 3))
      assert pending.slots[{1, 0}].phase == :running
      assert pending.slots[{2, 0}].outcome == "refused"
      assert pending.slots[{3, 0}].outcome == "refused"
      refute pending.joins[1].closed
      send(task, :finish)
      result = wait_for(engine, &(&1.joins[1][:closed] == true))
      assert Enum.map(1..3, &result.slots[{&1, 0}].outcome) == ["completed", "refused", "refused"]
      assert Enum.all?(result.joins, fn {_, j} -> j.closed end)
      refute_receive {:local_started, _}
      assert {:ok, audit} = DocumentPublication.audit(c.store, c.prefix)
      assert map_size(audit.verdicts) == 2
      assert map_size(audit.settlements) == 4
      assert map_size(audit.charges) == 3

      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      assert {:committed, checkpoint} = DurableUnit.checkpoint(unit)
      GenServer.stop(engine)
      stop_settled_unit!(c.directory, c.prefix)

      writer =
        start_supervised!(%{
          id: make_ref(),
          start:
            {Elzoo.DurableLog.Writer, :start_link,
             [
               [
                 store: c.store,
                 stream: c.prefix,
                 fold: DurableUnit.fold(c.unit_opts),
                 limits: DurableUnit.limits(c.unit_opts)
               ]
             ]}
        })

      record = %{
        version: 1,
        kind: :protocol,
        id: "unresolved",
        run_id: "run",
        attempt_id: "attempt",
        input: Map.put(wake(), "at_ms", 2_000),
        correlation: %{},
        context: %{}
      }

      assert {:committed, _} =
               Elzoo.DurableLog.Writer.append(
                 writer,
                 [
                   {"input", 1,
                    :erlang.term_to_binary({1, {"unresolved", record}}, [
                      :deterministic,
                      {:minor_version, 2}
                    ])}
                 ]
               )

      assert {:ok, ^audit} = DocumentPublication.audit(c.store, c.prefix)

      memory_pid =
        start_supervised!(%{
          id: make_ref(),
          start:
            {Elzoo.DurableLog.Memory, :start_link,
             [
               [
                 fold: DurableUnit.fold(c.unit_opts),
                 limits: DurableUnit.limits(c.unit_opts)
               ]
             ]}
        })

      memory = Elzoo.DurableLog.Memory.store(memory_pid)

      for row <- rows(c) do
        assert {:committed, _} =
                 Elzoo.DurableLog.Memory.append(memory, c.prefix, row.sequence - 1, [row], [])
      end

      last = List.last(rows(c))

      staged = %{
        last
        | sequence: last.sequence + 1,
          payload: "uncommitted-not-an-engine-record",
          nonce: :crypto.strong_rand_bytes(16)
      }

      staged = %{staged | digest: Elzoo.DurableLog.digest(staged)}
      :ok = Elzoo.DurableLog.Memory.fault(memory, :append, :stage)

      assert {:indeterminate, _} =
               Elzoo.DurableLog.Memory.append(memory, c.prefix, last.sequence, [staged], [])

      assert {:ok, ^audit} = DocumentPublication.audit(memory, c.prefix)

      assert {:committed, _} =
               Elzoo.DurableLog.Postgres.retain(
                 c.store,
                 c.prefix,
                 0,
                 checkpoint,
                 :crypto.strong_rand_bytes(16)
               )

      assert {:error, :unavailable_or_pruned_history} = DocumentPublication.audit(c.store, c.prefix)
    end
  end

  describe "First committed verdict and restart" do
    test "answer death resamples; gate and refusal input/result reply-loss boundaries drain without new business input" do
      parent = self()

      c =
        fixture(pattern: {TestPattern, :step, %{requests: [request([action("a", "ask_person")])]}})

      engine =
        start(c,
          gate: %{
            id: "gate",
            version: 1,
            call: fn _, _ ->
              send(parent, :sampled_without_commit)
              receive do: (:continue -> :allow)
            end
          }
        )

      caller = Task.async(fn -> catch_exit(send_input(engine)) end)
      assert_receive :sampled_without_commit
      Process.exit(engine, :kill)
      Task.await(caller)
      engine = start(c, gate: %{id: "gate", version: 1, call: fn _, _ -> {:deny, "resampled"} end})
      assert view(engine).slots[{1, 0}].outcome == "refused"
      assert view(engine).slots[{1, 0}].verdict.reason == "resampled"

      # SQL's existing dispatch seam loses the committed reply at the four
      # exact append boundaries (configure=1/2, protocol=3/4, gate=5/6,
      # refusal=7/8). No alternate engine or fault framework is involved.
      for target <- 5..8 do
        c =
          fixture(
            pattern: {TestPattern, :step, %{requests: [request([action("a", "ask_person")])]}}
          )

        {module, config} = c.store

        store =
          {module,
           %{
             config
             | test_dispatch: fn op, request, run ->
                 if op == :append and request.stream == c.prefix and request.target == target,
                   do: PostgresHarness.hook(c.store, :inject, [:append, :reply_loss])

                 config.test_dispatch.(op, request, run)
               end
           }}

        unit_opts = Keyword.put(c.unit_opts, :store, store)

        directory =
          start_supervised!(%{
            id: make_ref(),
            restart: :temporary,
            start:
              {DynamicUnits, :start_link,
               [
                 [
                   registry: Elzoo.RunEngine.UnitRegistry,
                   supervisor: c.supervisor,
                   idle_ms: 60_000,
                   unit_options: fn _ -> unit_opts end
                 ]
               ]}
          })

        gate = %{
          id: "gate",
          version: 1,
          call: fn _, _ ->
            send(parent, {:sample, target})
            {:deny, "restricted"}
          end
        }

        engine = start(c, store: store, directory: directory, gate: gate)
        assert {:error, :storage_unknown} = send_input(engine)
        assert_receive {:sample, ^target}
        GenServer.stop(engine)
        stop_settled_unit!(directory, c.prefix, :absent)

        engine =
          start(c,
            store: store,
            directory: directory,
            gate: %{gate | call: fn _, _ -> flunk("committed verdict recalled") end}
          )

        assert view(engine).slots[{1, 0}].outcome == "refused"
        assert view(engine).joins[1].closed
        assert view(engine).request_count == 1
        refute_receive {:sample, ^target}
      end
    end

    test "restart never recalls a committed verdict; later opposite batch cannot replace it" do
      c =
        fixture(pattern: {TestPattern, :step, %{requests: [request([action("a", "ask_person")])]}})

      parent = self()

      engine =
        start(c,
          gate: %{
            id: "gate",
            version: 1,
            call: fn _, _ ->
              send(parent, :sample)
              :allow
            end
          }
        )

      assert {:ok, :applied} = send_input(engine)
      assert_receive :sample
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)

      assert {:ok, :applied} =
               DurableUnit.step(unit, "opposite-batch", %{
                 version: 1,
                 kind: :gate,
                 request: 1,
                 at_ms: 2_001,
                 entries: [
                   %{index: 0, verdict: :deny, reason: "changed", gate_id: "gate", gate_version: 1}
                 ]
               })

      GenServer.stop(engine)

      engine =
        start(c,
          gate: %{id: "gate", version: 1, call: fn _, _ -> flunk("committed gate recalled") end}
        )

      assert view(engine).slots[{1, 0}].verdict.verdict == :allow
      assert view(engine).slots[{1, 0}].phase == :waiting
      refute_receive :sample
    end
  end

  describe "Append rejection/uncertainty" do
    @tag timeout: 120_000
    test "live caller timeout reuses committed bytes, and eviction never repeats a logical invocation" do
      c =
        fixture(
          retention_count: 8,
          pattern: {TestPattern, :step, %{requests: [request([action("ask", "ask_person")])]}}
        )

      parent = self()

      engine =
        start(c,
          gate: %{
            id: "gate",
            version: 1,
            call: fn _, _ ->
              send(parent, {:gate_barrier, self()})
              receive do: (:release_gate -> :allow)
            end
          }
        )

      caller = Task.async(fn -> send_input(engine) end)
      assert_receive {:gate_barrier, ^engine}
      assert Task.yield(caller, 1_000) == nil
      assert Task.shutdown(caller, :brutal_kill) == nil
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      assert Process.alive?(unit)
      assert DurableUnit.snapshot(unit).control.count == 1
      send(engine, :release_gate)
      assert view(engine).slots[{1, 0}].phase == :waiting
      Agent.update(c.clock, fn _ -> 2_001 end)
      assert {:ok, :duplicate} = send_input(engine)

      assert List.keymember?(:sys.get_state(unit).model.completed, "start", 0)
      retention_count = Keyword.fetch!(c.unit_opts, :retention_count)

      for n <- 1..retention_count do
        assert {:ok, :applied} = RunEngine.input(engine, "evict-#{n}", wake(), verified())
      end

      refute List.keymember?(:sys.get_state(unit).model.completed, "start", 0)

      # The engine uses the original recorded bytes and persistent invocation identity.
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).request_count == 1
      assert view(engine).slots[{1, 0}].phase == :waiting
      refute_receive {:gate_barrier, _}
    end

    test "CAS loser stops and installs neither its pattern output nor outbox" do
      c = fixture(pattern: {TestPattern, :step, %{requests: [request([action("never")])]}})
      engine = start(c)
      {:ok, loser} = DynamicUnits.find(c.directory, c.prefix)
      {:ok, winner} = DurableUnit.start_link(Keyword.put(c.unit_opts, :stream, c.prefix))
      Process.unlink(winner)
      on_exit(fn -> if Process.alive?(winner), do: GenServer.stop(winner) end)

      record = %{
        version: 1,
        kind: :protocol,
        id: "winner",
        run_id: "run",
        attempt_id: "old",
        input: Map.put(wake(), "at_ms", 2_000),
        correlation: %{},
        context: %{}
      }

      assert {:ok, :applied} = DurableUnit.step(winner, "winner", record)
      monitor = Process.monitor(loser)
      assert {:error, :durable_unit_conflict} = send_input(engine)
      assert_receive {:DOWN, ^monitor, :process, ^loser, {:shutdown, :durable_unit_conflict}}
      assert view(engine).reconciliation == :durable_unit_conflict
      assert {:ok, []} = Elzoo.Outbox.pending(c.store, c.prefix, 64)

      refute Enum.any?(rows(c), fn row ->
               match?({1, {"start", _}}, :erlang.binary_to_term(row.payload))
             end)
    end

    test "definitive pre-input and result size rejection sleep, never hot reopen, and corrected explicit startup drains" do
      for stage <- [:input, :result] do
        c =
          fixture(
            pattern:
              if(stage == :result,
                do: {TestPattern, :sized, {:text, 1_500}},
                else: {TestPattern, :step, %{requests: []}}
              )
          )

        {module, config} = c.store
        limited = {module, put_in(config.limits.max_record_bytes, 4_096)}
        unit_opts = Keyword.put(c.unit_opts, :store, limited)

        directory =
          start_supervised!(%{
            id: make_ref(),
            restart: :temporary,
            start:
              {DynamicUnits, :start_link,
               [
                 [
                   registry: Elzoo.RunEngine.UnitRegistry,
                   supervisor: c.supervisor,
                   idle_ms: 60_000,
                   unit_options: fn _ -> unit_opts end
                 ]
               ]}
          })

        engine = start(c, directory: directory, store: limited)

        input =
          if stage == :input,
            do: put_in(start_input()["payload"], %{"text" => String.duplicate("x", 5_000)}),
            else: start_input()

        assert {:error, :storage_rejected} = RunEngine.input(engine, "start", input, verified())
        assert :not_found = DynamicUnits.find(directory, c.prefix)
        assert DynamicSupervisor.which_children(c.supervisor) == []
        count = length(rows(c))
        assert {:error, :storage_rejected} = RunEngine.input(engine, "wake", wake(), verified())
        send(engine, {:durable_unit_input, "queued", %{version: 1, kind: :protocol}})
        assert {:error, :storage_rejected} = send_input(engine)
        assert length(rows(c)) == count
        GenServer.stop(engine)
        GenServer.stop(directory)
        # Confirmed stop/spec removal permits host replacement with corrected
        # Store limits. This is infrastructure startup, not an engine retry API.
        corrected =
          start_supervised!(%{
            id: make_ref(),
            restart: :temporary,
            start:
              {DynamicUnits, :start_link,
               [
                 [
                   registry: Elzoo.RunEngine.UnitRegistry,
                   supervisor: c.supervisor,
                   idle_ms: 60_000,
                   unit_options: fn _ -> c.unit_opts end
                 ]
               ]}
          })

        engine = start(c, directory: corrected)

        if stage == :result do
          assert wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled)).slots[{1, 0}].outcome ==
                   "completed"

          assert view(engine).request_count == 1
        else
          assert {:ok, :applied} = RunEngine.input(engine, "start", input, verified())
        end
      end
    end

    test "unknown pre-input append suppresses intake until explicit fenced reopen" do
      for mode <- [:reply_loss, :rollback] do
        c = fixture()
        engine = start(c)
        :ok = PostgresHarness.hook(c.store, :inject, [:append, mode])
        assert {:error, :storage_unknown} = send_input(engine)
        assert {:error, :storage_unknown} = send_input(engine, "no-hot-retry")
        count = length(rows(c))
        Process.sleep(10)
        assert length(rows(c)) == count
        GenServer.stop(engine)
        # These deterministic facilities have completed/rolled back the write.
        # Host fencing and explicit startup, never an incoming result, reopen it.
        stop_settled_unit!(c.directory, c.prefix, :absent)
        engine = start(c)
        assert {:ok, disposition} = send_input(engine)
        assert disposition in [:applied, :duplicate]
        assert view(engine).request_count == 0
      end
    end
  end

  describe "Intent recovery windows" do
    test "descriptor and raw-outcome input/result reply-loss windows recover without a second send or gate call" do
      for target <- 11..14 do
        c =
          fixture(
            pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
          )

        {module, config} = c.store

        store =
          {module,
           %{
             config
             | test_dispatch: fn op, request, run ->
                 if op == :append and request.stream == c.prefix and request.target == target,
                   do: PostgresHarness.hook(c.store, :inject, [:append, :reply_loss])

                 config.test_dispatch.(op, request, run)
               end
           }}

        unit_opts = Keyword.put(c.unit_opts, :store, store)

        directory =
          start_supervised!(%{
            id: make_ref(),
            restart: :temporary,
            start:
              {DynamicUnits, :start_link,
               [
                 [
                   registry: Elzoo.RunEngine.UnitRegistry,
                   supervisor: c.supervisor,
                   idle_ms: 60_000,
                   unit_options: fn _ -> unit_opts end
                 ]
               ]}
          })

        engine = start(c, store: store, directory: directory)

        if target <= 12 do
          assert {:error, :storage_unknown} = send_input(engine)
          refute_receive {:effect_started, _, _}
        else
          assert {:ok, :applied} = send_input(engine)
          assert_receive {:effect_started, provider, _}

          assert {:error, :storage_unknown} =
                   RunEngine.input(
                     engine,
                     "sink-result",
                     result("publish"),
                     verified(%{occurrence: {1, 0}, actual: 1, dispatch: "dispatched"})
                   )

          send(provider, {:result, %{}})
        end

        GenServer.stop(engine)
        # The indeterminate Unit shuts down independently of the engine. Wait
        # until the directory sees its child gone before asking it to stop.
        assert bounded(fn ->
                 Enum.any?(Stream.interval(1), fn _ ->
                   DynamicUnits.find(directory, c.prefix) == :not_found
                 end)
               end)

        assert :ok = DynamicUnits.stop(directory, c.prefix)
        Agent.update(c.host_mode, fn _ -> :recover end)

        engine =
          start(c,
            store: store,
            directory: directory,
            gate: %{id: "gate", version: 1, call: fn _, _ -> flunk("committed gate recalled") end}
          )

        if target <= 12 do
          assert_receive {:effect_started, provider, _}
          assert view(engine).slots[{1, 0}].phase == :running
          send(provider, {:result, %{}})
        else
          assert view(engine).slots[{1, 0}].outcome == "completed"
          assert view(engine).joins[1].closed
        end

        assert view(engine).request_count == 1
        refute_receive {:effect_started, _, _}
      end
    end

    test "the teardown of the fixture stops the intents of the engine before it drops the schema" do
      # Registered before fixture/1, so it runs after the teardown of the fixture.
      {:ok, holder} = Agent.start_link(fn -> %{} end)
      Process.unlink(holder)

      on_exit(fn ->
        %{intent: intent, prefix: prefix} = Agent.get(holder, & &1)
        refute Process.alive?(intent)

        assert %{rows: [[0]]} =
                 Ecto.Adapters.SQL.query!(
                   Elzoo.RunEngine.TestRepo,
                   "SELECT count(*) FROM information_schema.schemata WHERE schema_name = $1",
                   [prefix],
                   log: false
                 )

        Agent.stop(holder)
      end)

      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}

      assert [intent] = Map.values(:sys.get_state(engine).intents)
      assert Process.alive?(intent)
      Agent.update(holder, &Map.merge(&1, %{intent: intent, prefix: c.prefix}))

      task = Process.monitor(provider)
      send(provider, {:result, %{}})
      assert_receive {:DOWN, ^task, :process, ^provider, _}
      # One read: the intent has taken the reply of its task and is idle.
      assert %{} = :sys.get_state(intent)
    end

    test "changed provider binding refuses recovery without replacing recorded arguments or identity" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, original}
      GenServer.stop(engine)

      changed =
        Map.update!(
          c.opts[:effect_intent],
          "effect",
          &Keyword.put(&1, :binding, Elzoo.RunEngine.ChangedAccountBinding)
        )

      assert {:error, :changed_binding} =
               RunEngine.start_link(Keyword.put(c.opts, :effect_intent, changed))

      refute_receive {:effect_started, _, _}
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      descriptor = DurableUnit.snapshot(unit).slots[{1, 0}].intent
      assert descriptor.identity == ["tenant", "account", "effect", "publish", "publish"]
      assert descriptor.arguments == original.arguments
      send(provider, {:result, %{}})
    end

    test "read-only admission reports reconciliation and never sends or silently activates" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      Agent.update(c.host_mode, fn _ -> :read_only end)
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert %{phase: :reconcile, reconciliation: :read_only} = view(engine).slots[{1, 0}]
      refute_receive {:effect_started, _, _}
      Agent.update(c.host_mode, fn _ -> :fresh end)
      assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
      assert view(engine).slots[{1, 0}].phase == :reconcile
      refute_receive {:effect_started, _, _}

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "pause-reconciliation",
                 %{kind: :pause, pause_deadline: 50_000},
                 verified()
               )

      GenServer.stop(engine)
      engine = start(c)
      assert view(engine).phase == :paused
      assert view(engine).slots[{1, 0}].phase == :ready
      refute_receive {:effect_started, _, _}

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "continue-reconciliation",
                 %{kind: :continue, person_id: "person", run_deadline: 60_000},
                 verified(%{verified_person: "person"})
               )

      assert_receive {:effect_started, provider, _}
      assert view(engine).slots[{1, 0}].phase == :running
      GenServer.stop(engine)
      Agent.update(c.host_mode, fn _ -> :recover end)
      engine = start(c)
      refute_receive {:effect_started, _, _}
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      send(provider, {:result, %{}})
    end

    test "ALLOW dispatches once and a reserved recovery never sends again" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, req}
      assert req.arguments == Jason.encode!(%{"value" => 7})
      GenServer.stop(engine)
      Agent.update(c.host_mode, fn _ -> :recover end)
      engine = start(c)
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      assert view(engine).joins[1].outcome == :failed
      refute_receive {:effect_started, _, _}
      send(task, {:result, %{"accepted" => true}})

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "late-provider",
                 result("publish"),
                 verified(%{occurrence: {1, 0}, actual: 1, dispatch: "dispatched"})
               )

      assert view(engine).slots[{1, 0}].outcome == "unknown"
    end

    # Proposal #1737 / #1751: RunEngine traps exits, keeps EffectIntent owners linked,
    # stops live intents in terminate/2, and stops terminal intents on slot settlement.
    test "intent_owner_stops_with_engine_and_on_settlement" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _req}

      assert [intent] = Map.values(:sys.get_state(engine).intents)
      assert Process.alive?(intent)

      GenServer.stop(engine)

      # Standalone shutdown stops live EffectIntent owners via terminate/2.
      refute Process.alive?(intent)

      Agent.update(c.host_mode, fn _ -> :recover end)
      engine = start(c)

      # Recovery settles the tried slot as unknown without resending. Because the
      # recovered intent is still non-terminal ({:Dispatched, :Fresh, 1}), it stays
      # tracked until terminal or engine shutdown, and stops on GenServer.stop/1.
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      assert [intent2] = Map.values(:sys.get_state(engine).intents)
      assert Process.alive?(intent2)
      refute_receive {:effect_started, _, _}
      GenServer.stop(engine)
      refute Process.alive?(intent2)
      send(task, {:result, %{}})
    end
  end

  describe "Concurrent request and Attempt routing" do
    test "fanout settles out of order and duplicate or stale results do not settle twice" do
      c = fixture(pattern: {TestPattern, :step, %{requests: [request([action("a"), action("b")])]}})
      parent = self()

      bindings =
        Map.update!(
          c.opts[:bindings],
          "local_work",
          &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
        )

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:local_started, first}
      assert_receive {:local_started, second}

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "old",
                 result("a"),
                 verified(%{attempt_id: "old", occurrence: {1, 0}, actual: 99})
               )

      assert view(engine).slots[{1, 0}].phase == :running
      send(second, :finish)
      partial = wait_for(engine, &(&1.slots[{1, 1}][:phase] == :settled))
      refute partial.joins[1].closed
      send(first, :finish)
      completed = wait_for(engine, &(&1.joins[1][:closed] == true))
      assert completed.joins[1].outcome == :all

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "duplicate-different-id",
                 Map.put(result("a"), "outcome", "failed"),
                 verified(%{occurrence: {1, 0}, actual: 99})
               )

      assert view(engine).slots == completed.slots
    end
  end

  describe "Local work recovery/cancel" do
    test "actual killed/timed-out tasks retain their loss kind and capacity refusal starts no fifth task" do
      for loss <- [:killed, :timed_out, :unavailable, :capacity] do
        actions = for n <- 0..if(loss == :capacity, do: 4, else: 0), do: action("work-#{n}")
        c = fixture(pattern: {TestPattern, :step, %{requests: [request(actions)]}})
        parent = self()

        bindings =
          Map.update!(c.opts[:bindings], "local_work", fn binding ->
            binding =
              Map.put(binding, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)

            if loss == :timed_out,
              do: Map.put(binding, :facts, fn a -> %{binding.facts.(a) | deadline_ms: 2_100} end),
              else: binding
          end)

        engine = start(c, bindings: bindings)
        assert {:ok, :applied} = send_input(engine)
        assert_receive {:local_started, task}

        case loss do
          :capacity ->
            for _ <- 1..3, do: assert_receive({:local_started, _})
            refute_receive {:local_started, _}
            assert view(engine).slots[{1, 4}].outcome == "failed"

          :killed ->
            Process.exit(task, :kill)

          :unavailable ->
            Process.exit(task, :ordinary_failure)

          :timed_out ->
            :ok
        end

        key = if loss == :capacity, do: {1, 4}, else: {1, 0}
        assert wait_for(engine, &(&1.slots[key][:phase] == :settled)).slots[key].outcome == "failed"
        {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
        join = DurableUnit.snapshot(unit).control.trackers[1].join |> Map.put(:now, fn -> 2_000 end)
        assert {:ok, branches} = Elzoo.Aggregation.status(join)
        expected = if loss == :capacity, do: :unavailable, else: loss
        assert branches["work-#{elem(key, 1)}"].loss == expected
      end
    end

    test "targeted cancel closes before controller cancellation; a Unit replacement keeps the held task, whose own result settles it" do
      for operation <- [:cancel, :replace] do
        c = fixture(pattern: {TestPattern, :step, %{requests: [request([action("slow")])]}})
        parent = self()

        bindings =
          Map.update!(
            c.opts[:bindings],
            "local_work",
            &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
          )

        engine = start(c, bindings: bindings)
        assert {:ok, :applied} = send_input(engine)
        assert_receive {:local_started, task}

        case operation do
          :cancel ->
            assert {:ok, :applied} =
                     RunEngine.control(
                       engine,
                       "cancel",
                       %{kind: :cancel, attempt_id: "attempt"},
                       verified()
                     )

          :replace ->
            assert :ok = DynamicUnits.stop(c.directory, c.prefix)
            assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
        end

        case operation do
          :cancel ->
            assert view(engine).slots[{1, 0}].outcome == "failed"
            send(task, :finish)

            assert {:ok, :applied} =
                     RunEngine.input(
                       engine,
                       "late",
                       result("slow"),
                       verified(%{occurrence: {1, 0}})
                     )

            assert view(engine).slots[{1, 0}].outcome == "failed"

          # ELZ-482: the replacement records no loss for the task that this engine holds;
          # the task's own result settles the slot, and a later result does not again.
          :replace ->
            assert view(engine).slots[{1, 0}].phase == :running
            send(task, :finish)
            wait_for(engine, &(&1.slots[{1, 0}].phase == :settled))
            assert view(engine).slots[{1, 0}].outcome == "completed"

            assert {:ok, :applied} =
                     RunEngine.input(
                       engine,
                       "late",
                       result("slow"),
                       verified(%{occurrence: {1, 0}})
                     )

            assert view(engine).slots[{1, 0}].outcome == "completed"
        end

        assert view(engine).joins[1].closed
      end
    end

    test "receiver replacement commits local restart loss before surviving completion" do
      c = fixture(pattern: {TestPattern, :step, %{requests: [request([action("a")])]}})
      parent = self()

      bindings =
        Map.update!(
          c.opts[:bindings],
          "local_work",
          &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
        )

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:local_started, task}
      GenServer.stop(engine)
      engine = start(c, bindings: bindings)
      assert view(engine).slots[{1, 0}].outcome == "failed"
      assert view(engine).joins[1].closed
      send(task, :finish)
      # A public status barrier observes the same committed first settlement.
      assert view(engine).slots[{1, 0}].outcome == "failed"

      assert Enum.all?(rows(c), fn row ->
               term = :erlang.binary_to_term(row.payload, [:safe])
               not String.contains?(inspect(term), "#Reference")
             end)
    end
  end

  describe "ASK and release-only resource composition" do
    test "ASK non-Effects release approval without inventing an intent" do
      for kind <- ["local_work", "ask_person", "nested_callable", "finish"] do
        c =
          fixture(pattern: {TestPattern, :step, %{requests: [request([action("approved", kind)])]}})

        require_approval(c)
        bindings = Map.update!(c.opts[:bindings], kind, &%{&1 | effect_class: "publish"})
        engine = start(c, bindings: bindings)
        assert {:ok, :applied} = send_input(engine)
        {:ok, run} = Run.status(c.run, "run")
        [%{request_key: key}] = run.approvals

        assert {:ok, :applied} =
                 RunEngine.control(
                   engine,
                   "consent",
                   %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                   verified()
                 )

        assert view(engine).slots[{1, 0}].phase != :approval
        {:ok, run} = Run.status(c.run, "run")
        assert run.effects == %{}
        assert [%{status: :released}] = Enum.map(run.approvals, &Map.take(&1, [:status]))
        refute_receive {:effect_started, _, _}
      end
    end

    test "ASK non-Effect ready recovery revalidates release after death before dispatch" do
      for authority <- [:unchanged, :changed] do
        c = fixture(pattern: {TestPattern, :step, %{requests: [request([action("approved")])]}})
        require_approval(c)
        armed = start_supervised!({Agent, fn -> true end}, id: make_ref())
        parent = self()
        base = c.opts[:bindings]["local_work"]

        binding = %{
          base
          | effect_class: "publish",
            work: fn action ->
              if Agent.get_and_update(armed, &{&1, false}) do
                send(parent, :died_after_ready)
                Process.exit(self(), :kill)
              end

              send(parent, :work_dispatched)
              base.work.(action)
            end
        }

        bindings = Map.put(c.opts[:bindings], "local_work", binding)
        engine = start(c, bindings: bindings)
        assert {:ok, :applied} = send_input(engine)
        {:ok, run} = Run.status(c.run, "run")
        [%{request_key: key}] = run.approvals
        monitor = Process.monitor(engine)

        assert catch_exit(
                 RunEngine.control(
                   engine,
                   "consent",
                   %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                   verified()
                 )
               )

        assert_receive :died_after_ready
        assert_receive {:DOWN, ^monitor, :process, ^engine, :killed}
        {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
        assert DurableUnit.snapshot(unit).slots[{1, 0}].phase == :ready
        {:ok, run} = Run.status(c.run, "run")
        assert [%{status: :released}] = Enum.map(run.approvals, &Map.take(&1, [:status]))
        assert run.effects == %{}
        refute_receive :work_dispatched

        if authority == :changed, do: Agent.update(c.context, &%{&1 | authority: []})
        engine = start(c, bindings: bindings)
        state = wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))

        if authority == :unchanged do
          assert state.slots[{1, 0}].outcome == "completed"
          assert_receive :work_dispatched
        else
          assert state.slots[{1, 0}].outcome == "refused"
        end

        refute_receive :work_dispatched
        refute_receive {:effect_started, _, _}
      end
    end

    test "ASK descriptor recovery checks engine startup binding before first Run binding" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      require_approval(c)
      {module, config} = c.store

      store =
        {module,
         %{
           config
           | test_dispatch: fn op, request, run ->
               if op == :append and request.stream == c.prefix and request.target == 12,
                 do: PostgresHarness.hook(c.store, :inject, [:append, :reply_loss])

               config.test_dispatch.(op, request, run)
             end
         }}

      directory =
        start_supervised!(%{
          id: make_ref(),
          restart: :temporary,
          start:
            {DynamicUnits, :start_link,
             [
               [
                 registry: Elzoo.RunEngine.UnitRegistry,
                 supervisor: c.supervisor,
                 idle_ms: 60_000,
                 unit_options: fn _ -> Keyword.put(c.unit_opts, :store, store) end
               ]
             ]}
        })

      engine = start(c, store: store, directory: directory)
      assert {:error, :storage_unknown} = send_input(engine)
      {:ok, run} = Run.status(c.run, "run")
      assert run.effects == %{}
      GenServer.stop(engine)
      stop_settled_unit!(directory, c.prefix, :absent)

      changed =
        Map.update!(
          c.opts[:effect_intent],
          "effect",
          &Keyword.put(&1, :binding, Elzoo.RunEngine.ChangedRevisionBinding)
        )

      assert {:error, :changed_binding} =
               RunEngine.start_link(
                 Keyword.merge(c.opts, effect_intent: changed, store: store, directory: directory)
               )

      {:ok, run} = Run.status(c.run, "run")
      assert run.effects == %{}
      refute_receive {:effect_started, _, _}
      engine = start(c, store: store, directory: directory)
      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "consent",
                 %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                 verified()
               )

      assert_receive {:effect_started, provider, _}
      refute_receive {:effect_started, _, _}
      send(provider, {:result, %{}})
    end

    test "retained consent is revalidated against changed authority and revocation before any send" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      require_approval(c)
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals
      authority = Agent.get(c.context, & &1.authority)
      Agent.update(c.context, &%{&1 | authority: []})

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "blocked-consent",
                 %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                 verified()
               )

      refute_receive {:effect_started, _, _}
      assert view(engine).slots[{1, 0}].phase == :approval

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "revoke",
                 %{
                   kind: :approval_evidence,
                   request_key: key,
                   revoked_evidence_key: {"verifier", "consent"}
                 },
                 verified()
               )

      Agent.update(c.context, &%{&1 | authority: authority})
      GenServer.stop(engine)
      engine = start(c)
      assert view(engine).slots[{1, 0}].phase == :approval
      {:ok, run} = Run.status(c.run, "run")
      assert %{classification: :waiting_approval} = run.effects["publish"]
      refute_receive {:effect_started, _, _}
    end

    test "reserved ordinary ASK on receiver restart becomes lost outcome, without another send" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      require_approval(c)
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "consent",
                 %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                 verified()
               )

      assert_receive {:effect_started, task, _}
      GenServer.stop(engine)
      engine = start(c)
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      assert view(engine).joins[1].closed
      refute_receive {:effect_started, _, _}
      send(task, {:result, %{}})
    end

    test "ordinary ASK waits durably, then genuine consent dispatches once" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      require_approval(c)
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).slots[{1, 0}].phase == :approval
      refute_receive {:effect_started, _, _}
      GenServer.stop(engine)
      engine = start(c)
      assert view(engine).slots[{1, 0}].phase == :approval
      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "consent",
                 %{
                   kind: :approval_evidence,
                   request_key: key,
                   evidence: consent(key)
                 },
                 verified()
               )

      assert_receive {:effect_started, task, _}
      assert view(engine).slots[{1, 0}].phase == :running
      send(task, {:result, %{"published" => true}})

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "sink",
                 result("publish", %{"published" => true}),
                 verified(%{occurrence: {1, 0}, actual: 1, dispatch: "dispatched"})
               )

      assert view(engine).joins[1].outcome == :all
      refute_receive {:effect_started, _, _}
    end

    test "ASK resource release precedes Resource's barrier and never Run Effect dispatch" do
      a =
        action("open", "resource_open", %{
          "run_id" => "run",
          "resource_name" => "document",
          "data" => %{}
        })

      c = fixture(pattern: {TestPattern, :step, %{requests: [request([a])]}})
      require_approval(c)
      {owner, bindings} = resource(c)
      engine = start(c, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      refute_receive {:effect_started, _, _}
      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "consent",
                 %{
                   kind: :approval_evidence,
                   request_key: key,
                   evidence: consent(key)
                 },
                 verified()
               )

      assert_receive {:effect_started, task, _}
      {:ok, run} = Run.status(c.run, "run")
      assert run.effects == %{}
      assert [%{status: :released}] = Enum.map(run.approvals, &Map.take(&1, [:status]))
      assert {:ok, %{state: %{phase: :opening}}} = Elzoo.RunResource.read(owner, 0)
      send(task, {:result, %{}})
    end
  end

  describe "Resource lifetime and consumption" do
    test "nested Resource lifetime settles its owning child Budget and cursor only once" do
      open =
        action("open", "resource_open", %{
          "run_id" => "run",
          "resource_name" => "document",
          "data" => %{}
        })

      c =
        fixture(
          pattern:
            {TestPattern, :step, %{requests: [request([action("nested", "nested_callable")])]}}
        )

      {owner, bindings} =
        resource(c, :stay, %{
          budget_id: "nested-nested",
          unit: "credits",
          cost_ref: "2:0",
          generation: {"sealed", 1}
        })

      base = bindings["nested_callable"]

      bindings =
        Map.put(bindings, "nested_callable", %{
          base
          | facts: fn a -> %{base.facts.(a) | estimate: 5} end,
            nested: fn a -> %{base.nested.(a) | initial_state: %{requests: [request([open])]}} end
        })

      engine = start(c, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "opened",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      assert {:ok, :applied} = RunEngine.input(engine, "consume-open", wake(), verified())
      assert {:ok, _} = Elzoo.RunResource.command(owner, %{id: "close", at_ms: 3_000, body: :pause})
      Agent.update(c.clock, fn _ -> 40_000 end)

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{id: "expiry", at_ms: 40_000, body: :tick})

      assert {:ok, :applied} = RunEngine.input(engine, "consume-close", wake(), verified())
      assert_receive {:effect_started, closing, _}

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "closed",
                 at_ms: 40_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "cleanup"],
                    {:completed, %{opened_at_ms: 2_000, closed_at_ms: 40_000}}}
               })

      assert {:ok, :applied} = RunEngine.input(engine, "consume-actual", wake(), verified())
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      budgets = DurableUnit.snapshot(unit).control.budgets

      assert {:Transition, _, {:some, {:status, %{committed: 1, reserved: 0}}}} =
               Elzoo.Budget.step(budgets["1:0"].state, {40_000, :status})

      # ELZ-241: the parent settled at its deadline and its child callable closed, so
      # the child cost is counted from its slots and reaches the parent as
      # :nested_actual: the share settles with the committed child amount, it is not
      # held forever.
      assert {:Transition, _, {:some, {:status, %{committed: 1, reserved: 0}}}} =
               Elzoo.Budget.step(budgets["root"].state, {40_000, :status})

      GenServer.stop(engine)
      engine = start(c, resources: %{"document" => owner}, bindings: bindings)
      assert DurableUnit.snapshot(unit).control.budgets == budgets
      assert view(engine).reconciliation == nil
      send(opening, {:result, %{}})
      send(closing, {:result, %{}})
    end

    test "refused queued Resource intent remains ordinary after death before cursor commit" do
      payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}

      c =
        fixture(
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 request([action("open", "resource_open", payload)]),
                 request([
                   action("using", "resource_use", payload),
                   action("queued", "resource_use", payload)
                 ])
               ]
             }}
        )

      {owner, bindings} = resource(c)
      armed = start_supervised!({Agent, fn -> false end}, id: make_ref())
      parent = self()
      {module, config} = c.store

      store =
        {module,
         %{
           config
           | test_dispatch: fn op, req, run ->
               if op == :append and req.stream == c.prefix and Agent.get(armed, & &1) and
                    req.expected > 0 do
                 {:ok, rows, _} = Elzoo.DurableLog.read(c.store, c.prefix, req.expected, 1)

                 case rows do
                   [%{kind: "result", payload: bytes}] ->
                     {1, {_, state}} = :erlang.binary_to_term(bytes, [:safe])

                     if match?(%{phase: :settled}, state.slots[{2, 1}]) do
                       Agent.update(armed, fn _ -> false end)
                       send(parent, :died_before_cursor)
                       exit(:kill)
                     end

                   _ ->
                     :ok
                 end
               end

               config.test_dispatch.(op, req, run)
             end
         }}

      directory =
        start_supervised!(%{
          id: make_ref(),
          restart: :temporary,
          start:
            {DynamicUnits, :start_link,
             [
               [
                 registry: Elzoo.RunEngine.UnitRegistry,
                 supervisor: c.supervisor,
                 idle_ms: 60_000,
                 unit_options: fn _ -> Keyword.put(c.unit_opts, :store, store) end
               ]
             ]}
        })

      engine =
        start(c,
          resources: %{"document" => owner},
          bindings: bindings,
          store: store,
          directory: directory
        )

      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "opened",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      assert {:ok, :applied} = RunEngine.input(engine, "opened", wake(), verified())
      assert_receive {:effect_started, using, _}
      refute_receive {:effect_started, _, _}
      Agent.update(c.context, &%{&1 | authority: []})

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "used",
                 at_ms: 2_001,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "using"],
                    {:completed, %{}}}
               })

      Agent.update(armed, fn _ -> true end)
      assert {:error, _} = RunEngine.input(engine, "consume-use", wake(), verified())
      assert_receive :died_before_cursor
      GenServer.stop(engine)

      # The Unit stopped itself (indeterminate append), and the directory may not have
      # settled it yet: until it does, a stop answers the declared `{:error, :busy}`
      # (#1198). Wait until the directory tells the Unit as live or absent.
      assert bounded(fn ->
               Enum.any?(Stream.interval(1), fn _ ->
                 case DynamicUnits.find(directory, c.prefix) do
                   {:ok, _} -> true
                   :not_found -> true
                   _ -> false
                 end
               end)
             end)

      assert :ok = DynamicUnits.stop(directory, c.prefix)
      Agent.update(c.host_mode, fn _ -> :recover end)

      engine =
        start(c,
          resources: %{"document" => owner},
          bindings: bindings,
          store: store,
          directory: directory
        )

      assert view(engine).slots[{2, 1}].outcome == "refused"
      refute_receive {:effect_started, _, _}
      send(opening, {:result, %{}})
      send(using, {:result, %{}})
    end

    test "stay/close pause and deadline retain Resource's barrier; read-only cleanup remains visible" do
      for {policy, mode} <- [{:stay, :fresh}, {:close, :fresh}, {:close, :read_only}] do
        a =
          action("open", "resource_open", %{
            "run_id" => "run",
            "resource_name" => "document",
            "data" => %{}
          })

        c = fixture(pattern: {TestPattern, :step, %{requests: [request([a])]}})
        {owner, bindings} = resource(c, policy)
        engine = start(c, resources: %{"document" => owner}, bindings: bindings)
        assert {:ok, :applied} = send_input(engine)
        assert_receive {:effect_started, opening, _}

        assert {:ok, _} =
                 Elzoo.RunResource.command(owner, %{
                   id: "opened",
                   at_ms: 2_000,
                   body:
                     {:observed, ["tenant", "account", "effect", "publish", "open"],
                      {:completed, %{opened_at_ms: 2_000}}}
                 })

        send(opening, {:result, %{}})
        assert {:ok, :applied} = RunEngine.input(engine, "consume-open", wake(), verified())
        Agent.update(c.host_mode, fn _ -> mode end)

        reply =
          RunEngine.control(engine, "pause", %{kind: :pause, pause_deadline: 50_000}, verified())

        if policy == :stay do
          assert reply == {:ok, :applied}
          assert {:ok, %{state: %{phase: :open}}} = Elzoo.RunResource.read(owner, 0)
          Agent.update(c.clock, &(&1 + 1))

          assert {:ok, :applied} =
                   RunEngine.control(
                     engine,
                     "pause",
                     %{kind: :pause, pause_deadline: 50_000},
                     verified()
                   )

          assert {:error, :input_id_conflict} =
                   RunEngine.control(
                     engine,
                     "pause",
                     %{kind: :continue, person_id: "person", run_deadline: 60_000},
                     verified(%{verified_person: "person"})
                   )

          assert view(engine).phase == :paused
          assert {:ok, %{state: %{paused: true}}} = Elzoo.RunResource.read(owner, 0)
          refute_receive {:effect_started, _, _}
          Agent.update(c.clock, fn _ -> 40_000 end)

          assert {:ok, _} =
                   Elzoo.RunResource.command(owner, %{id: "deadline", at_ms: 40_000, body: :tick})

          assert {:ok, :applied} = RunEngine.input(engine, "consume-deadline", wake(), verified())
        else
          assert {:ok, %{state: %{phase: :closing}}} = Elzoo.RunResource.read(owner, 0)
        end

        if mode == :read_only do
          assert reply == {:error, :cleanup_pending}
          assert view(engine).reconciliation == :cleanup_pending

          assert {:error, :cleanup_pending} =
                   RunEngine.input(engine, "no-retry", wake(), verified())

          refute_receive {:effect_started, _, _}
        else
          assert_receive {:effect_started, closing, request}
          assert Jason.decode!(request.arguments)["operation"] == "resource_close"

          assert {:ok, _} =
                   Elzoo.RunResource.command(owner, %{
                     id: "unknown-close",
                     at_ms: c.opts[:clock].(),
                     body:
                       {:observed, ["tenant", "account", "effect", "publish", "cleanup"],
                        {:unknown, %{}}}
                   })

          send(closing, :unknown)
          assert {:ok, %{state: %{phase: :closing}}} = Elzoo.RunResource.read(owner, 0)
          refute_receive {:effect_started, _, _}
        end
      end
    end

    test "all five Run endings drive original cleanup once, including restart and cursor replay" do
      for ending <- [:completed, :failed, :cancelled, :out_of_time, :out_of_budget] do
        a =
          action("open", "resource_open", %{
            "run_id" => "run",
            "resource_name" => "document",
            "data" => %{}
          })

        c = fixture(pattern: {TestPattern, :resource_step, {:open, request([a])}})
        {owner, bindings} = resource(c)
        engine = start(c, resources: %{"document" => owner}, bindings: bindings)
        assert {:ok, :applied} = send_input(engine)
        assert_receive {:effect_started, opening, req}
        identity = ["tenant", "account", "effect", "publish", "open"]

        assert {:ok, _} =
                 Elzoo.RunResource.command(owner, %{
                   id: "open-evidence",
                   at_ms: 2_000,
                   body: {:observed, identity, {:completed, %{opened_at_ms: 2_000}}}
                 })

        send(opening, {:result, %{}})
        assert req.arguments != ""
        assert {:ok, :applied} = RunEngine.input(engine, "consume", wake(), verified())
        assert view(engine).slots[{1, 0}].outcome == "completed"
        assert view(engine).request_count == 1

        assert {:ok, _} =
                 Elzoo.RunResource.command(owner, %{
                   id: "resource-event",
                   at_ms: 2_500,
                   body: {:event, "change", %{"revision" => 2}}
                 })

        Agent.update(c.clock, fn _ -> 2_600 end)
        assert {:ok, :applied} = RunEngine.input(engine, "consume-event", wake(), verified())
        assert view(engine).request_count == 2
        assert {:ok, :applied} = RunEngine.input(engine, "repeat-event", wake(), verified())
        assert view(engine).request_count == 2

        assert [2_500] ==
                 for(
                   row <- rows(c),
                   row.kind == "input",
                   {1, {_, %{kind: :protocol, input: %{"kind" => "resource_event"} = input}}} <-
                     [:erlang.binary_to_term(row.payload)],
                   do: input["at_ms"]
                 )

        Agent.update(c.clock, fn _ -> 3_000 end)

        event = %{
          run_id: "run",
          attempt_id: "attempt",
          operation_id: "operation",
          action_id: "open"
        }

        {:committed, sequence} =
          Elzoo.DurableLog.Writer.append(c.evidence, [
            {"completion", 1, Elzoo.EffectIntent.Model.binary(event)}
          ])

        {:ok, run} = Run.status(c.run, "run")

        assert {:ok, _, _} =
                 Run.command(c.run, %{
                   kind: :complete,
                   run_id: "run",
                   attempt_id: "attempt",
                   expected_revision: run.revision,
                   outcome: ending,
                   reason: "named_ending",
                   evidence_ref:
                     if(ending == :completed, do: %{stream: "evidence", sequence: sequence})
                 })

        assert {:ok, :applied} =
                 RunEngine.input(engine, "observe-ending", wake(), verified())

        assert_receive {:effect_started, closing, close_req}
        assert Jason.decode!(close_req.arguments)["operation"] == "resource_close"

        assert {:ok, _} =
                 Elzoo.RunResource.command(owner, %{
                   id: "close-evidence",
                   at_ms: 3_000,
                   body:
                     {:observed, ["tenant", "account", "effect", "publish", "cleanup"],
                      {:completed, %{opened_at_ms: 2_000, closed_at_ms: 3_000}}}
                 })

        send(closing, {:result, %{}})
        assert {:ok, :applied} = RunEngine.input(engine, "consume-close", wake(), verified())

        assert {:ok, %{state: %{phase: :closed, final_actual: 1}}} =
                 Elzoo.RunResource.read(owner, 0)

        assert view(engine).outcome == ending
        {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
        before = DurableUnit.snapshot(unit).control
        GenServer.stop(engine)
        Agent.update(c.clock, fn _ -> 3_001 end)
        engine = start(c, resources: %{"document" => owner}, bindings: bindings)
        assert {:ok, :applied} = RunEngine.input(engine, "repeat-close", wake(), verified())
        after_restart = DurableUnit.snapshot(unit).control
        assert after_restart.budgets == before.budgets
        assert after_restart.cursors == before.cursors
        refute_receive {:effect_started, _, _}
      end
    end

    # ELZ-494: the Resource's cleanup is read with its entry, then the Resource's phase is read
    # again. A stand-in for the Resource passes every call on; once armed, it answers a
    # phase read (`read/2` from 0) that the Resource answers `:closing` with `phase`
    # instead, as a Resource that closed between the two reads does, and it counts the
    # dispatch commands that it passes on.
    test "closed_cleanup_is_consumed: a cleanup read while the Resource reports closed is consumed with no dispatch, no halt and no second consumption at a restart" do
      %{c: c, engine: engine, proxy: proxy, bindings: bindings, armed_at: armed_at} =
        ending_with_cleanup(:closed)

      assert {:ok, :applied} = RunEngine.input(engine, "observe-ending", wake(), verified())
      refute_receive {:effect_started, _, _}, 300
      v = view(engine)
      assert v.reconciliation == nil
      assert v.outcome == :failed
      assert proxy_dispatches(proxy) == armed_at

      # The cursor passed the cleanup's entry, with no intent owner of the cleanup.
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      before = DurableUnit.snapshot(unit).control
      {:ok, %{entries: []}} = Elzoo.RunResource.read(proxy, before.cursors["document"])
      refute Enum.any?(Map.keys(:sys.get_state(engine).intents), &match?({:resource, _, _}, &1))

      # A restart consumes nothing twice.
      GenServer.stop(engine)
      engine = start(c, resources: %{"document" => proxy}, bindings: bindings)
      assert {:ok, :applied} = RunEngine.input(engine, "after-restart", wake(), verified())
      assert view(engine).reconciliation == nil
      after_restart = DurableUnit.snapshot(unit).control
      assert after_restart.cursors == before.cursors
      assert after_restart.budgets == before.budgets
      refute_receive {:effect_started, _, _}, 300
      assert proxy_dispatches(proxy) == armed_at
    end

    test "closing_cleanup_unchanged: a phase other than closing or closed still halts unknown_resource_intent" do
      %{engine: engine, proxy: proxy, armed_at: armed_at} = ending_with_cleanup(:open)
      RunEngine.input(engine, "observe-ending", wake(), verified())
      refute_receive {:effect_started, _, _}, 300
      assert view(engine).reconciliation == :unknown_resource_intent
      assert proxy_dispatches(proxy) == armed_at
    end

    # An opened Resource whose Run then ends :failed; the stand-in is armed with `phase`
    # before the input that observes the ending (and so reads the cleanup).
    defp ending_with_cleanup(phase) do
      a =
        action("open", "resource_open", %{
          "run_id" => "run",
          "resource_name" => "document",
          "data" => %{}
        })

      c = fixture(pattern: {TestPattern, :resource_step, {:open, request([a])}})
      {owner, bindings} = resource(c)
      proxy = phase_proxy(owner)
      engine = start(c, resources: %{"document" => proxy}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "open-evidence",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      send(opening, {:result, %{}})
      assert {:ok, :applied} = RunEngine.input(engine, "consume", wake(), verified())
      assert view(engine).slots[{1, 0}].outcome == "completed"
      Agent.update(c.clock, fn _ -> 3_000 end)
      {:ok, run} = Run.status(c.run, "run")

      assert {:ok, _, _} =
               Run.command(c.run, %{
                 kind: :complete,
                 run_id: "run",
                 attempt_id: "attempt",
                 expected_revision: run.revision,
                 outcome: :failed,
                 reason: "named_ending",
                 evidence_ref: nil
               })

      send(proxy, {:arm, phase})
      # The open action's own dispatch went through the stand-in before it was armed.
      armed_at = proxy_dispatches(proxy)
      %{c: c, owner: owner, proxy: proxy, engine: engine, bindings: bindings, armed_at: armed_at}
    end

    defp phase_proxy(owner) do
      parent = self()
      spawn_link(fn -> phase_proxy_loop(owner, parent, nil, 0) end)
    end

    defp phase_proxy_loop(owner, parent, phase, dispatches) do
      receive do
        {:arm, phase} ->
          phase_proxy_loop(owner, parent, phase, dispatches)

        {:dispatches, from} ->
          send(from, {:dispatches, dispatches})
          phase_proxy_loop(owner, parent, phase, dispatches)

        {:"$gen_call", from, {:read, 0} = call} ->
          reply =
            case GenServer.call(owner, call, 60_000) do
              {:ok, %{state: %{phase: :closing}} = read} when phase != nil ->
                {:ok, put_in(read.state.phase, phase)}

              other ->
                other
            end

          GenServer.reply(from, reply)
          phase_proxy_loop(owner, parent, phase, dispatches)

        {:"$gen_call", from, {:command, %{body: {:dispatch, _, _}}} = call} ->
          GenServer.reply(from, GenServer.call(owner, call, 60_000))
          phase_proxy_loop(owner, parent, phase, dispatches + 1)

        {:"$gen_call", from, call} ->
          GenServer.reply(from, GenServer.call(owner, call, 60_000))
          phase_proxy_loop(owner, parent, phase, dispatches)
      end
    end

    defp proxy_dispatches(proxy) do
      send(proxy, {:dispatches, self()})

      receive do
        {:dispatches, n} -> n
      after
        5_000 -> flunk("the Resource stand-in did not answer")
      end
    end

    # ELZ-216: a Resource that refuses a dispatch as closing or closed leaves the action with
    # the Resource; the engine goes on. Use B is queued behind use A. B's intent deadline
    # (`intent_ms`) and slot deadline (`slot_ms`) are set by the caller.
    defp queued_use(intent_ms, slot_ms, engine_opts \\ fn _ -> [] end) do
      payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}

      c =
        fixture(
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 request([action("open", "resource_open", payload)]),
                 request([
                   action("using", "resource_use", payload),
                   action("queued", "resource_use", payload)
                 ])
               ]
             }}
        )

      {owner, bindings} = resource(c)
      use_binding = bindings["resource_use"]

      bindings =
        Map.put(bindings, "resource_use", %{
          use_binding
          | facts: fn a ->
              facts = use_binding.facts.(a)

              if a["id"] == "queued",
                do: %{
                  facts
                  | deadline_ms: slot_ms,
                    intent: %{facts.intent | deadline_ms: intent_ms}
                },
                else: facts
            end
        })

      engine =
        start(
          c,
          Keyword.merge([resources: %{"document" => owner}, bindings: bindings], engine_opts.(c))
        )

      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}, 5_000

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "opened",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      assert {:ok, :applied} = RunEngine.input(engine, "opened", wake(), verified())
      assert_receive {:effect_started, using, _}, 5_000
      refute_receive {:effect_started, _, _}, 200

      %{
        c: c,
        owner: owner,
        bindings: bindings,
        engine: engine,
        opening: opening,
        using: using
      }
    end

    defp observe_use(owner, id, at_ms, observation) do
      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "observed-" <> id,
                 at_ms: at_ms,
                 body: {:observed, ["tenant", "account", "effect", "publish", id], observation}
               })
    end

    # B is active in the Resource, its intent expired, and the engine has read the cursor.
    defp expired_intent(intent_ms \\ 10_000) do
      t = queued_use(intent_ms, 40_000)
      Agent.update(t.c.clock, fn _ -> intent_ms end)
      observe_use(t.owner, "using", intent_ms, {:completed, %{}})
      assert {:ok, :applied} = RunEngine.input(t.engine, "consume-use", wake(), verified())
      refute_receive {:effect_started, _, _}, 300
      t
    end

    test "expired_intent_does_not_halt" do
      t = queued_use(10_000, 40_000)
      %{c: c, owner: owner, engine: engine} = t
      reservation = unit_state(c).slots[{2, 1}].reservation
      assert budget_status(c, "root", 10_001) == %{committed: 0, reserved: 3}
      Agent.update(c.clock, fn _ -> 10_000 end)
      observe_use(owner, "using", 10_000, {:completed, %{}})
      assert {:ok, :applied} = RunEngine.input(engine, "consume-use", wake(), verified())
      refute_receive {:effect_started, _, _}, 300
      v = view(engine)
      assert v.reconciliation == nil
      assert v.slots[{2, 0}].phase == :settled
      assert %{phase: :running} = v.slots[{2, 1}]
      refute Map.has_key?(v.slots[{2, 1}], :outcome)
      assert unit_state(c).slots[{2, 1}].reservation == reservation
      assert budget_status(c, "root", 10_001) == %{committed: 0, reserved: 3}

      assert {:ok, %{state: %{phase: :open, active_action_id: "queued"}}} =
               Elzoo.RunResource.read(owner, 0)

      # A further input is applied and leaves B as it was.
      assert {:ok, :applied} = RunEngine.input(engine, "again", wake(), verified())
      refute_receive {:effect_started, _, _}, 300
      v = view(engine)
      assert v.reconciliation == nil
      assert %{phase: :running} = v.slots[{2, 1}]
      refute Map.has_key?(v.slots[{2, 1}], :outcome)
      assert unit_state(c).slots[{2, 1}].reservation == reservation
      assert budget_status(c, "root", 10_001) == %{committed: 0, reserved: 3}

      send(t.opening, {:result, %{}})
      send(t.using, {:result, %{}})
    end

    test "resource_outcome_settles_the_action" do
      %{c: c, owner: owner, engine: engine} = expired_intent()
      reservation = unit_state(c).slots[{2, 1}].reservation
      assert budget_status(c, "root", 10_001) == %{committed: 0, reserved: 3}

      observe_use(
        owner,
        "queued",
        10_000,
        {:failed, :not_dispatched, %{"reason" => "not_dispatched"}}
      )

      assert {:ok, :applied} = RunEngine.input(engine, "consume-failed", wake(), verified())
      v = view(engine)
      assert v.reconciliation == nil
      assert %{phase: :settled, outcome: "failed"} = v.slots[{2, 1}]

      assert [%{"outcome" => "failed", "payload" => %{"reason" => "failed"}}] =
               outcome_records(c, "queued")

      # The Resource gives no actual for a failed use: the engine keeps the reservation and
      # the Budget is not released as zero.
      slot = unit_state(c).slots[{2, 1}]
      assert slot.actual == nil
      assert slot.reservation == reservation
      assert budget_status(c, "root", 10_001) == %{committed: 0, reserved: 3}
    end

    test "closing_resource_does_not_halt" do
      t = queued_use(50_000, 50_000)
      %{c: c, owner: owner, engine: engine} = t
      observe_use(owner, "using", 3_000, {:completed, %{}})
      Agent.update(c.clock, fn _ -> 40_000 end)
      assert {:ok, :applied} = RunEngine.input(engine, "consume-use", wake(), verified())
      refute_receive {:effect_started, _, _}, 300
      v = view(engine)
      assert v.reconciliation == nil
      assert %{phase: :running} = v.slots[{2, 1}]
      refute Map.has_key?(v.slots[{2, 1}], :outcome)
      assert %{reservation: _} = unit_state(c).slots[{2, 1}]

      assert {:ok, %{state: %{phase: :closing, active_action_id: "queued"}}} =
               Elzoo.RunResource.read(owner, 0)

      # The cleanup was committed by the same dispatch command, after the engine read the
      # cursor: the engine starts it at its next input.
      assert {:ok, :applied} = RunEngine.input(engine, "start-cleanup", wake(), verified())
      assert_receive {:effect_started, cleanup, _}, 5_000
      assert view(engine).slots[{2, 1}].phase == :running

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "cleaned",
                 at_ms: 40_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "cleanup"],
                    {:completed, %{opened_at_ms: 2_000, closed_at_ms: 40_000}}}
               })

      assert {:ok, :applied} = RunEngine.input(engine, "consume-cleanup", wake(), verified())
      v = view(engine)
      assert v.reconciliation == nil
      assert %{phase: :settled, outcome: "resource_lost"} = v.slots[{2, 1}]
      send(cleanup, {:result, %{}})
      send(t.opening, {:result, %{}})
      send(t.using, {:result, %{}})
    end

    # A stand-in for the Resource that the engine calls: it passes every call on and, before the
    # first dispatch command, runs `before_dispatch`. It gives the host a deterministic turn
    # between the action command and its dispatch. When `before_dispatch` returns
    # `{:reply, term}` the proxy answers the dispatch with that term and does not forward it,
    # so the Resource never sees the command; any other return forwards as usual.
    defp resource_proxy(owner, before_dispatch) do
      spawn_link(fn -> proxy_loop(owner, before_dispatch) end)
    end

    defp proxy_loop(owner, before_dispatch) do
      receive do
        {:"$gen_call", from, {:command, %{body: {:dispatch, _, _}}} = call} ->
          case before_dispatch.() do
            {:reply, reply} -> GenServer.reply(from, reply)
            _ -> GenServer.reply(from, GenServer.call(owner, call, 60_000))
          end

        {:"$gen_call", from, call} ->
          GenServer.reply(from, GenServer.call(owner, call, 60_000))
      end

      proxy_loop(owner, before_dispatch)
    end

    test "closed_resource_does_not_halt" do
      payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}

      c =
        fixture(
          pattern:
            {TestPattern, :step, %{requests: [request([action("open", "resource_open", payload)])]}}
        )

      {owner, bindings} = resource(c)

      proxy =
        resource_proxy(owner, fn ->
          observe_use(
            owner,
            "open",
            2_000,
            {:failed, :not_dispatched, %{"reason" => "not_dispatched"}}
          )
        end)

      engine = start(c, resources: %{"document" => proxy}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      refute_receive {:effect_started, _, _}, 300
      assert {:ok, %{state: %{phase: :closed}}} = Elzoo.RunResource.read(owner, 0)
      v = view(engine)
      assert v.reconciliation == nil
      assert %{phase: :running} = v.slots[{1, 0}]
      refute Map.has_key?(v.slots[{1, 0}], :outcome)

      assert {:ok, :applied} = RunEngine.input(engine, "after-closed", wake(), verified())
      v = view(engine)
      assert v.reconciliation == nil
      assert %{phase: :settled, outcome: "failed"} = v.slots[{1, 0}]
    end

    test "unknown_dispatch_still_halts" do
      skew = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

      # The clock of the Effect intents runs ahead of the engine once the skew is set.
      engine_opts = fn c ->
        clock = fn -> Agent.get(c.clock, & &1) + Agent.get(skew, & &1) end

        [
          effect_intent:
            Map.update!(c.opts[:effect_intent], "effect", &Keyword.put(&1, :clock, clock))
        ]
      end

      %{c: c, owner: owner, engine: engine} = queued_use(10_000, 40_000, engine_opts)
      Agent.update(c.clock, fn _ -> 5_000 end)
      Agent.update(skew, fn _ -> 100_000 end)
      observe_use(owner, "using", 5_000, {:completed, %{}})

      assert {:error, :resource_dispatch_unknown} =
               RunEngine.input(engine, "consume-use", wake(), verified())

      assert view(engine).reconciliation == :resource_dispatch_unknown

      # The Resource accepted and reserved the dispatch, and its receipt is unknown: the send
      # may have run, so the engine halts.
      assert {:ok, %{entries: entries}} = Elzoo.RunResource.read(owner, 0)

      assert Enum.any?(entries, fn e ->
               match?({:dispatch, _}, e.command_id) and match?({:unknown, _}, e.receipt)
             end)
    end

    # ELZ-216: an approved Resource action that is released by approval evidence takes the same
    # halt as one that is dispatched by an input: an unknown reply is not a crash.
    test "approved_unknown_dispatch_still_halts" do
      skew = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

      a =
        action("open", "resource_open", %{
          "run_id" => "run",
          "resource_name" => "document",
          "data" => %{}
        })

      c = fixture(pattern: {TestPattern, :step, %{requests: [request([a])]}})
      require_approval(c)
      {owner, bindings} = resource(c)

      clock = fn -> Agent.get(c.clock, & &1) + Agent.get(skew, & &1) end

      effect_intent =
        Map.update!(c.opts[:effect_intent], "effect", &Keyword.put(&1, :clock, clock))

      engine =
        start(c,
          resources: %{"document" => owner},
          bindings: bindings,
          effect_intent: effect_intent
        )

      assert {:ok, :applied} = send_input(engine)
      refute_receive {:effect_started, _, _}, 300
      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals
      assert slot_by(view(engine), "open").phase == :approval

      # The clock of the Effect intents runs ahead of the engine once the skew is set.
      Agent.update(skew, fn _ -> 100_000 end)
      assert {:error, :resource_dispatch_unknown} = consent_control(engine, key)
      assert Process.alive?(engine)
      assert view(engine).reconciliation == :resource_dispatch_unknown

      assert {:ok, %{entries: entries}} = Elzoo.RunResource.read(owner, 0)

      assert Enum.any?(entries, fn e ->
               match?({:dispatch, _}, e.command_id) and match?({:unknown, _}, e.receipt)
             end)
    end

    # ELZ-240: a restart never resends the action command of a running Resource slot.
    # Groups 1 and 2 use the state of expired_intent_does_not_halt plus one further input.
    test "restart_keeps_a_sent_action_open" do
      t = expired_intent()
      %{c: c, owner: owner, bindings: bindings, engine: engine} = t
      reservation = unit_state(c).slots[{2, 1}].reservation
      assert budget_status(c, "root", 10_001) == %{committed: 0, reserved: 3}

      # One further input, as in expired_intent_does_not_halt.
      assert {:ok, :applied} = RunEngine.input(engine, "again", wake(), verified())
      refute_receive {:effect_started, _, _}, 300

      engine = restart(c, engine, resources: %{"document" => owner}, bindings: bindings)
      assert view(engine).reconciliation == nil

      v = view(engine)
      assert %{phase: :running} = v.slots[{2, 1}]
      refute Map.has_key?(v.slots[{2, 1}], :outcome)
      assert unit_state(c).slots[{2, 1}].reservation == reservation
      assert budget_status(c, "root", 10_001) == %{committed: 0, reserved: 3}

      refute Enum.any?(journal(c), fn
               {:protocol, "action_outcome", "queued", "refused", _, 0, _, _} -> true
               _ -> false
             end)

      send(t.opening, {:result, %{}})
      send(t.using, {:result, %{}})
    end

    test "cursor_settles_after_restart" do
      t = expired_intent()
      %{c: c, owner: owner, bindings: bindings, engine: engine} = t
      reservation = unit_state(c).slots[{2, 1}].reservation

      # The state of group 1: one further input, then the restart.
      assert {:ok, :applied} = RunEngine.input(engine, "again", wake(), verified())
      engine = restart(c, engine, resources: %{"document" => owner}, bindings: bindings)

      observe_use(
        owner,
        "queued",
        10_000,
        {:failed, :not_dispatched, %{"reason" => "not_dispatched"}}
      )

      assert {:ok, :applied} = RunEngine.input(engine, "consume-failed", wake(), verified())
      v = view(engine)
      assert v.reconciliation == nil
      assert %{phase: :settled, outcome: "failed"} = v.slots[{2, 1}]

      assert [%{"outcome" => "failed", "payload" => %{"reason" => "failed"}}] =
               outcome_records(c, "queued")

      slot = unit_state(c).slots[{2, 1}]
      assert slot.actual == nil
      assert slot.reservation == reservation
      assert budget_status(c, "root", 10_001) == %{committed: 0, reserved: 3}
      send(t.opening, {:result, %{}})
      send(t.using, {:result, %{}})
    end

    # ELZ-240 group 3: the engine stopped after the action command of a Resource use
    # and before its {:dispatch, ...} command. The intent was never tried; the first
    # restart sends the dispatch once under its deterministic ID, the Resource's
    # receipt shows one dispatch, and a second restart sends nothing more.
    test "restart_with_untried_intent_dispatches_once" do
      payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}

      c =
        fixture(
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 request([action("open", "resource_open", payload)]),
                 request([action("using", "resource_use", payload)])
               ]
             }}
        )

      {owner, bindings} = resource(c)

      # The proxy forwards the first {:dispatch, ...} (the open) and answers the
      # second (the use) with a harmless refusal without forwarding it, so the
      # engine records the use slot :running while the Resource never sees its
      # dispatch: the intent stays untried (attempts == 0).
      dispatches = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

      proxy =
        resource_proxy(owner, fn ->
          case Agent.get_and_update(dispatches, fn n -> {n, n + 1} end) do
            0 -> :forward
            _ -> {:reply, {:refused, :not_open}}
          end
        end)

      engine = start(c, resources: %{"document" => proxy}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}, 5_000

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "opened",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      assert {:ok, :applied} = RunEngine.input(engine, "opened", wake(), verified())
      refute_receive {:effect_started, _, _}, 300
      assert %{phase: :running} = view(engine).slots[{2, 0}]

      # The dispatch the proxy refused never reached the Resource: only the open's
      # dispatch is in the log; the use intent has no attempt.
      assert {:ok, %{entries: before}} = Elzoo.RunResource.read(owner, 0)

      # Only the open's dispatch pair is in the log; the refused use dispatch never
      # reached the Resource, so the use intent has no attempt.
      assert Enum.count(before, &match?({:dispatch, _}, &1.command_id)) == 2

      engine = restart(c, engine, resources: %{"document" => owner}, bindings: bindings)
      assert %{phase: :running} = view(engine).slots[{2, 0}]
      refute Map.has_key?(view(engine).slots[{2, 0}], :outcome)

      # The first restart sent {:dispatch, ...} once under its deterministic ID; the
      # Resource accepted it, recorded the dispatch pair, and the intent has an
      # attempt now.
      assert {:ok, %{entries: after_first}} = Elzoo.RunResource.read(owner, 0)
      assert length(after_first) == length(before) + 2

      assert Enum.any?(after_first, fn e ->
               match?({:dispatch, _}, e.command_id) and match?({:ok, _}, e.receipt)
             end)

      # A second restart sends nothing more: the intent now has an attempt.
      engine = restart(c, engine, resources: %{"document" => owner}, bindings: bindings)
      assert %{phase: :running} = view(engine).slots[{2, 0}]
      assert {:ok, %{entries: after_second}} = Elzoo.RunResource.read(owner, 0)
      assert length(after_second) == length(after_first)

      send(opening, {:result, %{}})
    end

    # ELZ-240 group 4: a request-cap stop retains the sent Resource slot before its
    # deadline; after a restart the slot is not refused run_or_authority with actual
    # 0 while it is retained, and the end-of-Run closer settles it at its deadline.
    test "retained_slot_survives_restart" do
      payload = %{"run_id" => "run", "resource_name" => "document", "data" => %{}}

      c =
        fixture(
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 request([action("open", "resource_open", payload)]),
                 request([action("using", "resource_use", payload)])
               ]
             }},
          request_cap: 2
        )

      {owner, bindings} = resource(c)
      engine = start(c, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}, 5_000

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "opened",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      # A message input is not a wake: it reads the cursor (settling the open and
      # emitting the use request, count now at the cap of 2) and drains the use to
      # :running without a cap check, so the sent slot is running before the stop.
      message = %{
        "type" => "input",
        "version" => 1,
        "kind" => "message",
        "schema_id" => "message",
        "schema_version" => 1,
        "payload" => %{}
      }

      assert {:ok, :applied} = RunEngine.input(engine, "settle-open", message, verified())
      assert_receive {:effect_started, using, _}, 5_000
      assert %{phase: :running} = view(engine).slots[{2, 0}]

      # The wake sees count == cap: the Run ends out_of_budget while the sent use
      # slot is still running and retained before its deadline.
      assert {:ok, :applied} = RunEngine.input(engine, "cap", wake(), verified())
      v = wait_for(engine, &(&1.outcome == :out_of_budget))
      assert v.generation_closed
      assert %{phase: :running} = v.slots[{2, 0}]
      refute Map.has_key?(v.slots[{2, 0}], :outcome)

      engine = restart(c, engine, resources: %{"document" => owner}, bindings: bindings)
      v = view(engine)

      assert v.reconciliation == nil
      assert %{phase: :running} = v.slots[{2, 0}]
      refute Map.has_key?(v.slots[{2, 0}], :outcome)

      # At the slot deadline the end-of-Run closer settles the retained slot: it was
      # sent, so the outcome is unknown with no actual, never refused run_or_authority.
      Agent.update(c.clock, fn _ -> 45_000 end)
      assert {:ok, :applied} = RunEngine.input(engine, "after-deadline", wake(), verified())
      v = view(engine)
      assert %{phase: :settled, outcome: "unknown"} = v.slots[{2, 0}]
      refute Map.has_key?(v.slots[{2, 0}], :actual)

      send(opening, {:result, %{}})
      send(using, {:result, %{}})
    end
  end

  describe "Sizing and sanitized evidence" do
    test "malformed outcomes cannot replace wrong action or unverified person correlation" do
      for kind <- ["tool_call", "ask_person"],
          bad <- [:action, :unverified, :person],
          oversized <- [false, true] do
        c =
          fixture(pattern: {TestPattern, :step, %{requests: [request([action("pending", kind)])]}})

        engine = start(c)
        assert {:ok, :applied} = send_input(engine)

        input =
          result(
            if(bad == :action, do: "other", else: "pending"),
            if(oversized, do: %{"data" => String.duplicate("s", 65_537)}, else: %{})
          )
          |> Map.put("schema_id", "wrong")

        input =
          if kind == "ask_person",
            do:
              input
              |> Map.put("kind", "person_answer")
              |> Map.put("person_id", if(bad == :person, do: "other", else: "person"))
              |> Map.delete("outcome"),
            else: input

        context =
          verified(%{
            occurrence: {1, 0},
            verified_person: if(bad == :unverified, do: nil, else: "person")
          })

        reply = RunEngine.input(engine, "wrong", input, context)
        assert match?({:ok, :applied}, reply) or match?({:error, _}, reply)

        if kind == "ask_person" or bad == :action do
          assert view(engine).slots[{1, 0}].phase in [:running, :waiting]
          refute view(engine).joins[1].closed
        end

        if kind == "tool_call" do
          assert_receive {:effect_started, provider, _}
          send(provider, {:result, %{}})
        end
      end
    end

    test "oversized request identities become charged bounded invalid output before join creation" do
      c =
        fixture(pattern: {TestPattern, :oversized_id, 300_000})

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).request_count == 1
      assert view(engine).joins == %{}
      assert view(engine).slots == %{}
      assert view(engine).classification == :invalid_request
      assert {:ok, :applied} = RunEngine.input(engine, "next", wake(), verified())
    end

    test "oversized or wrong-schema outcomes become bounded local loss or external unknown, never truncated completion" do
      for kind <- ["local_work", "tool_call"], failure <- [:size, :schema] do
        c =
          fixture(pattern: {TestPattern, :step, %{requests: [request([action("pending", kind)])]}})

        parent = self()

        bindings =
          Map.update!(
            c.opts[:bindings],
            "local_work",
            &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
          )

        engine = start(c, bindings: bindings)
        assert {:ok, :applied} = send_input(engine)

        provider =
          if kind == "local_work" do
            assert_receive {:local_started, task}
            task
          else
            assert_receive {:effect_started, task, _}
            task
          end

        input =
          if failure == :size,
            do: result("pending", %{"data" => String.duplicate("s", 65_537)}),
            else: Map.put(result("pending"), "schema_id", "different")

        assert {:ok, :applied} =
                 RunEngine.input(
                   engine,
                   "bad-result",
                   input,
                   verified(%{occurrence: {1, 0}, dispatch: "dispatched"})
                 )

        assert view(engine).slots[{1, 0}].outcome ==
                 if(kind == "local_work", do: "failed", else: "unknown")

        assert view(engine).joins[1].outcome == :failed
        refute Enum.any?(rows(c), &String.contains?(&1.payload, String.duplicate("s", 1_000)))
        if kind == "local_work", do: send(provider, :finish), else: send(provider, {:result, %{}})
      end
    end

    test "64 active occurrences admit fully, while the next whole request cannot borrow settlement capacity" do
      first = request(for n <- 0..63, do: action("person-#{n}", "ask_person"))
      next = request([action("extra-one", "ask_person"), action("extra-two", "ask_person")])
      c = fixture(pattern: {TestPattern, :step, %{requests: [first, next]}})
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert map_size(view(engine).slots) == 64
      assert Enum.all?(view(engine).slots, fn {_, s} -> s.phase == :waiting end)

      answer =
        result("person-0")
        |> Map.delete("outcome")
        |> Map.merge(%{"kind" => "person_answer", "person_id" => "person"})

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "answer",
                 answer,
                 verified(%{occurrence: {1, 0}, verified_person: "person", actual: 0})
               )

      assert view(engine).request_count == 2
      assert map_size(view(engine).slots) == 64
      assert view(engine).slots[{1, 0}].outcome == "completed"
      refute Map.has_key?(view(engine).joins, 2)
      assert {:ok, audit} = DocumentPublication.audit(c.store, c.prefix)
      assert audit.charges[{"run", 2}] == :within_cap_invalid
    end

    test "aggregate request-map overflow is bounded and a refused checkpoint leaves full-log recovery" do
      c = fixture(pattern: {TestPattern, :sized, {:request, 70_000}})
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).request_count == 1
      assert view(engine).slots == %{}
      assert view(engine).classification == :invalid_request
      GenServer.stop(engine)
      stop_settled_unit!(c.directory, c.prefix)
      # A smaller host checkpoint allowance exercises canonical whole-snapshot
      # refusal without manufacturing a huge journal or changing the engine cap.
      unit_opts = Keyword.put(c.unit_opts, :max_checkpoint_bytes, 512)

      directory =
        start_supervised!(%{
          id: make_ref(),
          restart: :temporary,
          start:
            {DynamicUnits, :start_link,
             [
               [
                 registry: Elzoo.RunEngine.UnitRegistry,
                 supervisor: c.supervisor,
                 idle_ms: 60_000,
                 unit_options: fn _ -> unit_opts end
               ]
             ]}
        })

      engine = start(c, directory: directory)
      {:ok, unit} = DynamicUnits.find(directory, c.prefix)
      assert {:rejected, :checkpoint_too_large} = DurableUnit.checkpoint(unit)
      assert view(engine).request_count == 1
      GenServer.stop(engine)
      stop_settled_unit!(directory, c.prefix)
      engine = start(c, directory: directory)
      assert view(engine).request_count == 1

      assert {:rejected, :checkpoint_too_large} =
               DurableUnit.checkpoint(elem(DynamicUnits.find(directory, c.prefix), 1))
    end

    test "64-entry gate batches and 256 lifetime actions leave refusal capacity, then refuse the next request" do
      c = fixture(pattern: {TestPattern, :batches, {0, 0}}, request_cap: 6)

      gate = %{
        id: String.duplicate("g", 128),
        version: 2_147_483_647,
        call: fn _, _ -> {:deny, String.duplicate("d", 64)} end
      }

      engine = start(c, gate: gate)
      assert {:ok, :applied} = send_input(engine)
      result = view(engine)
      assert result.request_count == 5
      assert map_size(result.slots) == 256

      assert Enum.all?(result.slots, fn {_, s} -> s.phase == :settled and s.outcome == "refused" end)

      assert map_size(result.joins) == 4
      assert Enum.all?(rows(c), &(byte_size(&1.payload) <= 16_777_216))

      batches =
        for r <- rows(c),
            r.kind == "input",
            {1, {_, %{kind: :gate} = record}} <- [:erlang.binary_to_term(r.payload)],
            do: record

      assert length(batches) == 4
      assert Enum.all?(batches, &(length(&1.entries) == 64))
      assert Enum.all?(batches, &(byte_size(:erlang.term_to_binary(&1)) < 262_144))

      for {name, id, values} <- [
            {"gate-verdict", "elzoo.run-engine.gate-verdict", batches},
            {"refusal", "elzoo.run-engine.refusal",
             for(
               row <- rows(c),
               row.kind == "input",
               {1, {_, %{kind: :protocol, input: %{"outcome" => "refused", "payload" => payload}}}} <-
                 [:erlang.binary_to_term(row.payload)],
               do: payload
             )}
          ] do
        schema =
          File.read!(Path.expand("../../examples/schemas/#{name}-v1.json", __DIR__))
          |> Jason.decode!()

        port = %{"id" => name, "direction" => "input", "schema_id" => id, "schema_version" => 1}
        assert {:ok, compiled} = Elzoo.PayloadSchema.build(port, schema)

        for value <- values do
          json = value |> Jason.encode!() |> Jason.decode!()
          assert :ok = Elzoo.PayloadSchema.check(compiled, port, json)
          refute :ok == Elzoo.PayloadSchema.check(compiled, port, Map.put(json, "extra", true))
          if name == "refusal", do: assert(byte_size(:erlang.term_to_binary(value)) <= 1_024)
        end
      end
    end

    test "compact JSON boundary and combined float-array slot overflow refuse before work" do
      for {kind, size, allowed} <- [
            {:text, 65_527, true},
            {:text, 65_528, true},
            {:text, 65_529, false},
            {:depth, 31, true},
            {:depth, 32, false},
            {:floats, 16_000, false}
          ] do
        c = fixture(pattern: {TestPattern, :sized, {kind, size}})
        engine = start(c)
        assert {:ok, :applied} = send_input(engine)
        result = wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
        assert result.slots[{1, 0}].outcome == "completed" == allowed
        assert result.request_count == 1
        assert Enum.all?(rows(c), &(byte_size(&1.payload) <= 16_777_216))
        refute inspect(view(engine)) =~ "xxxx"
      end
    end

    # ELZ-217 Named acceptance groups 1-5

    defp elz217_sizing_setup do
      c = fixture(pattern: {TestPattern, :batches, {0, 0}}, request_cap: 6)

      gate = %{
        id: String.duplicate("g", 128),
        version: 2_147_483_647,
        call: fn _, _ -> {:deny, String.duplicate("d", 64)} end
      }

      {c, gate}
    end

    defp elz217_with_process_trace(pid, patterns, fun) do
      parent = self()

      tracer =
        spawn_link(fn ->
          loop = fn loop, events ->
            receive do
              {:dump, ref} ->
                send(parent, {ref, Enum.reverse(events)})

              msg ->
                loop.(loop, [msg | events])
            end
          end

          loop.(loop, [])
        end)

      try do
        :erlang.trace(pid, true, [:call, {:tracer, tracer}])

        for {mfa, match_spec} <- patterns do
          :erlang.trace_pattern(mfa, match_spec, [:local])
        end

        result = fun.()
        Process.sleep(25)
        ref = make_ref()
        send(tracer, {:dump, ref})

        events =
          receive do
            {^ref, list} -> list
          after
            2_000 -> flunk("tracer did not dump events")
          end

        {result, events}
      after
        :erlang.trace(pid, false, [:call])

        for {mfa, _} <- patterns do
          :erlang.trace_pattern(mfa, false, [:local])
        end

        if Process.alive?(tracer), do: Process.unlink(tracer)
      end
    end

    defp elz217_count_engine_calls(events, pid) do
      Enum.reduce(
        events,
        %{snapshot: 0, jason_decode: 0, du_applied: 0},
        fn
          {:trace, ^pid, :call, {DurableUnit, :snapshot, _}}, acc ->
            %{acc | snapshot: acc.snapshot + 1}

          {:trace, ^pid, :call, {Jason, :decode!, _}}, acc ->
            %{acc | jason_decode: acc.jason_decode + 1}

          {:trace, ^pid, :return_from, {DurableUnit, :step, 4}, {:ok, :applied}}, acc ->
            %{acc | du_applied: acc.du_applied + 1}

          _, acc ->
            acc
        end
      )
    end

    defp elz217_oracle_binary(term),
      do: :erlang.term_to_binary(term, [:deterministic, {:minor_version, 2}])

    defp elz217_oracle_bytes(term), do: byte_size(elz217_oracle_binary(term))

    defp elz217_oracle_plain?(x) when is_atom(x) or is_number(x) or is_binary(x), do: true
    defp elz217_oracle_plain?(x) when is_list(x), do: Enum.all?(x, &elz217_oracle_plain?/1)

    defp elz217_oracle_plain?(x) when is_tuple(x),
      do: x |> Tuple.to_list() |> Enum.all?(&elz217_oracle_plain?/1)

    defp elz217_oracle_plain?(x) when is_map(x) and not is_struct(x),
      do: Enum.all?(x, fn {k, v} -> elz217_oracle_plain?(k) and elz217_oracle_plain?(v) end)

    defp elz217_oracle_plain?(_), do: false

    defp elz217_oracle_active_count(state),
      do: Enum.count(state.slots, fn {_, s} -> s.phase != :settled or s[:pending_input] != nil end)

    defp elz217_oracle_slot_fits?(slot), do: elz217_oracle_bytes(slot) <= 131_072

    defp elz217_oracle_kept_finish(action) do
      %{
        schema_id: action["schema_id"],
        schema_version: action["schema_version"],
        payload: action["payload"]
      }
    end

    defp elz217_oracle_keeps_first_finish?(c, slot) do
      node = c.callables[slot.callable]

      slot.kind == "finish" and slot.callable != "root" and node.closed == false and
        is_nil(node[:finish])
    end

    defp elz217_oracle_pending_finish_bytes(state) do
      c = state.control

      Enum.reduce(state.slots, 0, fn {_, slot}, sum ->
        if slot.phase in [:authorizing, :approval, :ready] and
             elz217_oracle_keeps_first_finish?(c, slot),
           do:
             sum + elz217_oracle_bytes(%{finish: elz217_oracle_kept_finish(slot.action)}) -
               elz217_oracle_bytes(%{}),
           else: sum
      end)
    end

    defp elz217_oracle_control_plus_reserve(state) do
      c = state.control

      reserved =
        (c.cap + 1 - map_size(c.receipts)) * 1_024 + elz217_oracle_active_count(state) * 4_096 +
          elz217_oracle_pending_finish_bytes(state) +
          Enum.reduce(c.callables, 0, fn {_, node}, sum ->
            if node.closed,
              do: sum,
              else:
                sum + max(0, Map.get(node, :state_bytes, 65_536) - elz217_oracle_bytes(node.state))
          end)

      elz217_oracle_bytes(c) + reserved
    end

    defp elz217_oracle_fits?(state) do
      elz217_oracle_plain?(state) and elz217_oracle_control_plus_reserve(state) <= 2_097_152 and
        Enum.all?(state.slots, fn {_, slot} -> elz217_oracle_slot_fits?(slot) end) and
        elz217_oracle_bytes(state.slots) <= 8_388_608 and
        elz217_oracle_bytes(state.requests) <= 4_456_448 and
        elz217_oracle_bytes({1, {String.duplicate("i", 160), state}}) <= 16_777_216
    end

    defp elz217_noop_record do
      %{
        version: 1,
        kind: :resource_cursor,
        resource: "__none__",
        sequence: 0,
        budget_owner: nil,
        budget_command: nil,
        at_ms: 2_000
      }
    end

    defp elz217_checking_slot(attempt_id, pad_len \\ 0, callable \\ "root") do
      %{
        action_id: "act",
        kind: "tool_call",
        callable: callable,
        attempt_id: attempt_id,
        phase: :checking,
        verdict: nil,
        deadline_ms: 50_000,
        action: %{
          "id" => "act",
          "schema_id" => "message",
          "schema_version" => 1,
          "payload" => %{"p" => String.duplicate("x", pad_len)}
        }
      }
    end

    defp elz217_settled_slot(attempt_id, pad_len) do
      %{
        action_id: "done",
        kind: "tool_call",
        callable: "root",
        attempt_id: attempt_id,
        phase: :settled,
        outcome: "completed",
        verdict: %{verdict: :allow, reason: nil, gate_id: "g", gate_version: 1},
        action: %{"payload" => %{"p" => String.duplicate("s", pad_len)}}
      }
    end

    defp elz217_pad_exact(target, measure_fn, build_fn) do
      base = measure_fn.(build_fn.(0))
      pad_len = target - base
      assert pad_len >= 0
      built = build_fn.(pad_len)
      assert measure_fn.(built) == target
      built
    end

    defp elz217_assert_boundary(state, oracle_expected) do
      noop = elz217_noop_record()
      assert elz217_oracle_fits?(state) == oracle_expected

      if oracle_expected do
        assert {:Transition, ^state, :none} = RunEngine.step(state, noop)
      else
        assert_raise MatchError, fn -> RunEngine.step(state, noop) end
      end
    end

    test "one_state_read_per_commit: snapshot calls per input stay within applied records plus 2" do
      patterns = [
        {{DurableUnit, :snapshot, 1}, [{:_, [], []}]},
        {{DurableUnit, :snapshot, 2}, [{:_, [], []}]},
        {{DurableUnit, :step, 4}, [{:_, [], [{:return_trace}]}]}
      ]

      # 1. Sizing input (261 applied commits -> at most 261 + 2 snapshot calls).
      {c, gate} = elz217_sizing_setup()
      engine = start(c, gate: gate)

      {{:ok, :applied}, events} =
        elz217_with_process_trace(engine, patterns, fn -> send_input(engine) end)

      counts = elz217_count_engine_calls(events, engine)
      assert counts.du_applied == 261
      assert counts.snapshot <= counts.du_applied + 2

      # 2. Empty drain / duplicate wake after completion (1 applied for new wake, 0 for duplicate).
      {{:ok, :applied}, wake_events} =
        elz217_with_process_trace(engine, patterns, fn ->
          RunEngine.input(engine, "wake-empty", wake(), verified())
        end)

      wake_counts = elz217_count_engine_calls(wake_events, engine)
      assert wake_counts.snapshot <= wake_counts.du_applied + 2

      {{:ok, :duplicate}, dup_events} =
        elz217_with_process_trace(engine, patterns, fn ->
          send_input(engine)
        end)

      dup_counts = elz217_count_engine_calls(dup_events, engine)
      assert dup_counts.du_applied == 0
      assert dup_counts.snapshot <= dup_counts.du_applied + 2

      # 3. Small Run with one nested child.
      {c2, bindings2} =
        nested_setup(%{
          "nested" => [request([action("slow", "tool_call"), finish_action("done")])]
        })

      e2 = start(c2, bindings: bindings2)

      {{:ok, :applied}, nested_events} =
        elz217_with_process_trace(e2, patterns, fn -> send_input(e2) end)

      assert_receive {:effect_started, provider, _}
      nested_counts = elz217_count_engine_calls(nested_events, e2)
      assert nested_counts.du_applied > 0
      assert nested_counts.snapshot <= nested_counts.du_applied + 2
      send(provider, {:result, %{}})

      # 4. Ingest failure after current(s) synced a Run change must not leave stale cached state.
      c3 = fixture(pattern: {TestPattern, :step, %{requests: []}})
      e3 = start(c3)
      assert view(e3).phase == :active
      end_run(c3)

      assert {:error, :invalid_shape} =
               RunEngine.input(e3, "bad-after-sync", %{"bad" => true}, verified())

      assert view(e3).phase == :terminal
    end

    test "one_decode_per_round: Jason.decode!/1 calls in engine stay within 1 per request in a round" do
      patterns = [
        {{Jason, :decode!, 1}, [{:_, [], []}]},
        {{DurableUnit, :step, 4}, [{:_, [], [{:return_trace}]}]}
      ]

      # 1. Sizing input: 4 requests -> 4 decodes (<= applied + 2, and <= 4).
      {c, gate} = elz217_sizing_setup()
      engine = start(c, gate: gate)

      {{:ok, :applied}, events} =
        elz217_with_process_trace(engine, patterns, fn -> send_input(engine) end)

      counts = elz217_count_engine_calls(events, engine)
      assert counts.du_applied == 261
      assert counts.jason_decode <= counts.du_applied + 2
      assert counts.jason_decode <= 4

      # 2. 64-action request that passes gate and admits -> 1 decode in engine process.
      req64 = request(for n <- 0..63, do: action("person-#{n}", "ask_person"))
      c2 = fixture(pattern: {TestPattern, :step, %{requests: [req64]}})
      e2 = start(c2)

      {{:ok, :applied}, events2} =
        elz217_with_process_trace(e2, patterns, fn -> send_input(e2) end)

      counts2 = elz217_count_engine_calls(events2, e2)
      assert counts2.jason_decode <= 1
    end

    test "journal_is_equal: sizing, publication, and Attempt-change replay journals match main baseline" do
      # 1. Sizing input (262 rows).
      {c1, gate1} = elz217_sizing_setup()
      e1 = start(c1, gate: gate1)
      assert {:ok, :applied} = send_input(e1)

      deny_reason = String.duplicate("d", 64)

      expected_sizing =
        [
          {:configure, nil, nil, nil, nil},
          {:protocol, "start", nil, nil, 2000, nil, nil, nil}
        ] ++
          Enum.flat_map(1..4, fn r ->
            [{:gate, nil, nil, 2000, nil}] ++
              for i <- 0..63 do
                {:protocol, "action_outcome", "#{r - 1}-#{i}", "refused", 2000, 0, {r, i},
                 deny_reason}
              end
          end)

      assert journal(c1) == expected_sizing

      # 2. Document publication (36 rows).
      document = %{"target" => "public", "title" => "Checked document"}
      c2 = fixture(pattern: {DocumentPublication, :step, %{stage: :validate, document: document}})
      require_approval(c2)

      bindings2 =
        Map.update!(c2.opts[:bindings], "nested_callable", fn binding ->
          binding =
            Map.put(binding, :facts, fn action -> Map.put(binding.facts.(action), :estimate, 2) end)

          Map.put(binding, :nested, fn action ->
            %{
              budget_id: "validation",
              incarnation: "sealed",
              mfa: {DocumentPublication, :validation},
              initial_state: :start,
              schema_id: "message",
              schema_version: 1,
              payload: action["payload"]
            }
          end)
        end)

      e2 =
        start(c2,
          bindings: bindings2,
          gate: %{id: "publication", version: 1, call: &DocumentPublication.gate/2}
        )

      assert {:ok, :applied} = send_input(e2)

      waiting =
        wait_for(e2, fn v ->
          Enum.any?(v.slots, fn {_, s} -> s.action_id == "material" and s.phase == :waiting end)
        end)

      {person_key, _} = Enum.find(waiting.slots, fn {_, s} -> s.action_id == "material" end)

      answer =
        result("material", %{"citation" => "reviewed"})
        |> Map.delete("outcome")
        |> Map.merge(%{"kind" => "person_answer", "person_id" => "person"})

      assert {:ok, :applied} =
               RunEngine.input(
                 e2,
                 "material",
                 answer,
                 verified(%{occurrence: person_key, verified_person: "person"})
               )

      {:ok, run} = Run.status(c2.run, "run")
      [%{request_key: key}] = run.approvals

      assert {:ok, :applied} =
               RunEngine.control(
                 e2,
                 "approve",
                 %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                 verified()
               )

      assert_receive {:effect_started, provider, _req}

      {publication_key, _} =
        Enum.find(view(e2).slots, fn {_, s} -> s.action_id == "publication" end)

      assert {:ok, :applied} =
               RunEngine.input(
                 e2,
                 "publication-result",
                 result("publication", %{"published" => true}),
                 verified(%{occurrence: publication_key, actual: 1, dispatch: "dispatched"})
               )

      send(provider, {:result, %{"published" => true}})
      assert view(e2).outcome == :completed

      assert journal(c2) == [
               {:configure, nil, nil, nil, nil},
               {:protocol, "start", nil, nil, 2000, nil, nil, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {1, 0}, nil, 2000, nil},
               {:authorization, {1, 0}, nil, 2000, nil},
               {:nested, {1, 0}, nil, 2000, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {2, 0}, nil, 2000, nil},
               {:authorization, {2, 0}, nil, 2000, nil},
               {:continuation, {2, 0}, nil, nil, :running},
               {:protocol, "action_outcome", "validated", "completed", 2000, 1, {2, 0}, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {3, 0}, nil, 2000, nil},
               {:authorization, {3, 0}, nil, 2000, nil},
               {:continuation, {3, 0}, nil, nil, :running},
               {:protocol, "action_outcome", "validation_finished", "completed", 2000, 0, {3, 0},
                "finished"},
               {:protocol, "action_outcome", "validation", "completed", 2000, 1, {1, 0}, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {4, 0}, nil, 2000, nil},
               {:authorization, {4, 0}, nil, 2000, nil},
               {:continuation, {4, 0}, nil, nil, :waiting},
               {:protocol, "person_answer", "material", nil, 2000, nil, {4, 0}, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {5, 0}, nil, 2000, nil},
               {:authorization, {5, 0}, nil, 2000, nil},
               {:continuation, {5, 0}, nil, nil, :approval},
               {:run_view, nil, nil, nil, nil},
               {:run_view, nil, nil, nil, nil},
               {:continuation, {5, 0}, nil, nil, :running},
               {:run_view, nil, nil, nil, nil},
               {:protocol, "action_outcome", "publication", "completed", 2000, 1, {5, 0}, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {6, 0}, nil, 2000, nil},
               {:authorization, {6, 0}, nil, 2000, nil},
               {:finish, {6, 0}, nil, 2000, nil},
               {:run_view, nil, nil, nil, nil}
             ]

      # 3. replay_is_equal (Attempt change): tool, nested, and resource flows.
      c3 = tool_run()
      e3 = start(c3)
      assert {:ok, :applied} = send_input(e3)
      assert_receive {:effect_started, task3, _}, 5_000
      change_attempt(e3)
      e3 = restart(c3, e3, [])
      _ = restart(c3, e3, [])
      send(task3, {:result, %{}})

      assert journal(c3) == [
               {:configure, nil, nil, nil, nil},
               {:protocol, "start", nil, nil, 2000, nil, nil, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {1, 0}, nil, 2000, nil},
               {:authorization, {1, 0}, nil, 2000, nil},
               {:continuation, {1, 0}, nil, nil, :running},
               {:run_view, nil, nil, nil, nil}
             ]

      {c4, bindings4} = known_cost_child()
      e4 = start(c4, bindings: bindings4)
      assert {:ok, :applied} = send_input(e4)
      assert_receive {:effect_started, task4, _}, 5_000

      assert {:ok, :applied} =
               RunEngine.input(
                 e4,
                 "a-result",
                 result("a"),
                 verified(%{occurrence: {2, 0}, actual: 5, dispatch: "dispatched"})
               )

      change_attempt(e4)
      _ = restart(c4, e4, bindings: bindings4)
      send(task4, {:result, %{}})

      assert journal(c4) == [
               {:configure, nil, nil, nil, nil},
               {:protocol, "start", nil, nil, 2000, nil, nil, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {1, 0}, nil, 2000, nil},
               {:authorization, {1, 0}, nil, 2000, nil},
               {:nested, {1, 0}, nil, 2000, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {2, 0}, nil, 2000, nil},
               {:authorization, {2, 0}, nil, 2000, nil},
               {:continuation, {2, 0}, nil, nil, :running},
               {:protocol, "action_outcome", "a", "completed", 2000, 5, {2, 0}, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {3, 0}, nil, 2000, nil},
               {:authorization, {3, 0}, nil, 2000, nil},
               {:continuation, {3, 0}, nil, nil, :approval},
               {:admission, {3, 1}, nil, 2000, nil},
               {:authorization, {3, 1}, nil, 2000, nil},
               {:run_view, nil, nil, nil, nil},
               {:continuation, {3, 1}, nil, nil, :running},
               {:protocol, "action_outcome", "done", "completed", 2000, 0, {3, 1}, "finished"},
               {:run_view, nil, nil, nil, nil}
             ]

      {c5, owner5, bindings5} = nested_resource_run()
      overrides5 = [resources: %{"document" => owner5}, bindings: bindings5]
      e5 = start(c5, overrides5)
      assert {:ok, :applied} = send_input(e5)
      assert_receive {:effect_started, opening5, _}, 5_000
      change_attempt(e5)
      e5 = restart(c5, e5, overrides5)
      closing5 = resource_cursor(c5, e5, owner5)
      _ = restart(c5, e5, overrides5)
      send(opening5, {:result, %{}})
      send(closing5, {:result, %{}})

      assert journal(c5) == [
               {:configure, nil, nil, nil, nil},
               {:resource_cursor, nil, nil, 2000, nil},
               {:protocol, "start", nil, nil, 2000, nil, nil, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {1, 0}, nil, 2000, nil},
               {:authorization, {1, 0}, nil, 2000, nil},
               {:nested, {1, 0}, nil, 2000, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {2, 0}, nil, 2000, nil},
               {:authorization, {2, 0}, nil, 2000, nil},
               {:continuation, {2, 0}, nil, nil, :running},
               {:admission, {2, 1}, nil, 2000, nil},
               {:authorization, {2, 1}, nil, 2000, nil},
               {:continuation, {2, 1}, nil, nil, :running},
               {:protocol, "action_outcome", "done", "completed", 2000, 0, {2, 1}, "finished"},
               {:resource_cursor, nil, nil, 2000, nil},
               {:resource_cursor, nil, nil, 2000, nil},
               {:resource_cursor, nil, nil, 2000, nil},
               {:run_view, nil, nil, nil, nil},
               {:protocol, "action_outcome", "open", "completed", 2000, nil, {2, 0}, "completed"},
               {:resource_cursor, nil, nil, 2000, nil},
               {:protocol, "wake", nil, nil, 2000, nil, nil, nil},
               {:resource_cursor, nil, nil, 40000, nil},
               {:protocol, "resource_event", nil, nil, 40000, nil, nil, "expired"},
               {:resource_cursor, nil, nil, 40000, nil},
               {:resource_cursor, nil, nil, 40000, nil},
               {:protocol, "wake", nil, nil, 40000, nil, nil, nil},
               {:resource_cursor, nil, nil, 40000, nil},
               {:resource_cursor, nil, nil, 40000, nil},
               {:protocol, "resource_event", nil, nil, 40000, nil, nil, "closed"},
               {:resource_cursor, nil, nil, 40000, nil},
               {:protocol, "wake", nil, nil, 40000, nil, nil, nil},
               {:nested_actual, {1, 0}, 1, 40000, nil}
             ]
    end

    test "size_check_agrees_with_the_old_one: exact byte bounds match oracle across control, reserves, slots, requests, configure, and record" do
      # Frame arithmetic proof: the record bound (16_777_216) is unreachable when the
      # control (2_097_152), slot map (8_388_608), and request map (4_456_448) bounds pass.
      base_record_overhead =
        elz217_oracle_bytes(%{version: 1, control: %{}, slots: %{}, requests: %{}}) - 18

      outer_record_overhead =
        elz217_oracle_bytes({1, {String.duplicate("i", 160), %{}}}) - elz217_oracle_bytes(%{})

      assert base_record_overhead == 40
      assert outer_record_overhead == 171

      assert 2_097_152 + 8_388_608 + 4_456_448 + base_record_overhead + outer_record_overhead ==
               14_942_419

      assert 14_942_419 < 16_777_216

      c = fixture(pattern: {TestPattern, :step, %{requests: []}})
      _engine = start(c)
      base = unit_state(c)
      attempt_id = base.control.attempt_id

      # 1. Control bound (2_097_152) with ELZ-232 callable cases + pending finish + :configure.
      control_scenarios = [
        # (a) Open callable whose stored state is smaller than its state_bytes bound.
        fn pad ->
          s =
            put_in(base.control.callables["1:0"], %{
              closed: false,
              parent: {1, 0},
              state: "",
              state_bytes: 1_000
            })

          s = put_in(s.slots[{1, 0}], elz217_checking_slot(attempt_id, 0, "1:0"))
          s = put_in(s.requests[1], "{}")
          put_in(s.control.gate.id, String.duplicate("g", pad))
        end,
        # (b) Open callable whose stored state is exactly its state_bytes bound.
        fn pad ->
          s =
            put_in(base.control.callables["1:0"], %{
              closed: false,
              parent: {1, 0},
              state: String.duplicate("s", 994),
              state_bytes: 1_000
            })

          s = put_in(s.slots[{1, 0}], elz217_checking_slot(attempt_id, 0, "1:0"))
          s = put_in(s.requests[1], "{}")
          put_in(s.control.gate.id, String.duplicate("g", pad))
        end,
        # (c) Open callable whose node has no :state_bytes (default 65_536), small & exact.
        fn pad ->
          s = put_in(base.control.callables["1:0"], %{closed: false, parent: {1, 0}, state: ""})
          s = put_in(s.slots[{1, 0}], elz217_checking_slot(attempt_id, 0, "1:0"))
          s = put_in(s.requests[1], "{}")
          put_in(s.control.gate.id, String.duplicate("g", pad))
        end,
        fn pad ->
          s =
            put_in(base.control.callables["1:0"], %{
              closed: false,
              parent: {1, 0},
              state: String.duplicate("s", 65_530)
            })

          s = put_in(s.slots[{1, 0}], elz217_checking_slot(attempt_id, 0, "1:0"))
          s = put_in(s.requests[1], "{}")
          put_in(s.control.gate.id, String.duplicate("g", pad))
        end,
        # (d) Closed callable with no :state key.
        fn pad ->
          s = put_in(base.control.callables["1:0"], %{closed: true, parent: {1, 0}})
          s = put_in(s.slots[{1, 0}], elz217_settled_slot(attempt_id, 0))
          put_in(s.control.gate.id, String.duplicate("g", pad))
        end,
        # (e) Admitted pending finish not yet kept in control (pending_finish_bytes reserve).
        fn pad ->
          parent_slot = elz217_checking_slot(attempt_id, 0, "root")

          finish_slot = %{
            action_id: "done",
            kind: "finish",
            callable: "1:0",
            attempt_id: attempt_id,
            phase: :ready,
            verdict: %{verdict: :allow, reason: nil, gate_id: "g", gate_version: 1},
            deadline_ms: 50_000,
            action: %{
              "id" => "done",
              "kind" => "finish",
              "schema_id" => "result",
              "schema_version" => 1,
              "payload" => %{"ok" => true}
            }
          }

          s =
            put_in(base.control.callables["1:0"], %{
              closed: false,
              parent: {1, 0},
              state: "",
              state_bytes: 2_000
            })

          s = %{
            s
            | slots: %{{1, 0} => parent_slot, {2, 0} => finish_slot},
              requests: %{1 => "{}", 2 => "{}"}
          }

          put_in(s.control.gate.id, String.duplicate("g", pad))
        end
      ]

      for build_fn <- control_scenarios do
        for {target, expected} <- [{2_097_151, true}, {2_097_152, true}, {2_097_153, false}] do
          state = elz217_pad_exact(target, &elz217_oracle_control_plus_reserve/1, build_fn)
          elz217_assert_boundary(state, expected)
        end
      end

      # Also cover the :configure step at 2_097_151 / 2_097_152 / 2_097_153.
      empty = %{version: 1, control: nil, slots: %{}, requests: %{}}

      for {target, expected} <- [{2_097_151, true}, {2_097_152, true}, {2_097_153, false}] do
        state =
          elz217_pad_exact(target, &elz217_oracle_control_plus_reserve/1, fn pad ->
            s = put_in(base.control.callables["1:0"], %{closed: false, parent: {1, 0}, state: ""})
            put_in(s.control.gate.id, String.duplicate("g", pad))
          end)

        assert elz217_oracle_fits?(state) == expected
        record = %{version: 1, kind: :configure, control: state.control}

        if expected do
          assert {:Transition, ^state, :none} = RunEngine.step(empty, record)
        else
          assert_raise MatchError, fn -> RunEngine.step(empty, record) end
        end
      end

      # 2. One slot bound (131_072).
      one_slot_build = fn pad ->
        %{base | slots: %{{1, 0} => elz217_checking_slot(attempt_id, pad)}, requests: %{1 => "{}"}}
      end

      for {target, expected} <- [{131_071, true}, {131_072, true}, {131_073, false}] do
        state =
          elz217_pad_exact(target, fn s -> elz217_oracle_bytes(s.slots[{1, 0}]) end, one_slot_build)

        elz217_assert_boundary(state, expected)
      end

      # 3. Slot map bound (8_388_608), including a key above 255 ({300, 0}) for multi-byte key encoding.
      heavy_slots =
        for i <- 0..64, into: %{{300, 0} => elz217_settled_slot(attempt_id, 126_500)} do
          {{1, i}, elz217_settled_slot(attempt_id, 126_500)}
        end

      slot_map_build = fn pad ->
        %{
          base
          | slots: Map.put(heavy_slots, {2, 0}, elz217_checking_slot(attempt_id, pad)),
            requests: %{2 => "{}"}
        }
      end

      for {target, expected} <- [{8_388_607, true}, {8_388_608, true}, {8_388_609, false}] do
        state =
          elz217_pad_exact(target, fn s -> elz217_oracle_bytes(s.slots) end, slot_map_build)

        elz217_assert_boundary(state, expected)
      end

      # 4. Request map bound (4_456_448).
      req_map_build = fn pad ->
        %{
          base
          | slots: %{{1, 0} => elz217_checking_slot(attempt_id)},
            requests: %{1 => String.duplicate("r", pad)}
        }
      end

      for {target, expected} <- [{4_456_447, true}, {4_456_448, true}, {4_456_449, false}] do
        state =
          elz217_pad_exact(target, fn s -> elz217_oracle_bytes(s.requests) end, req_map_build)

        elz217_assert_boundary(state, expected)
      end

      # 5. Combined near-max state: control, slot map, and request map simultaneously at/over bounds
      # (exercises the record bound check alongside all other bounds).
      max_control_state =
        elz217_pad_exact(2_097_152, &elz217_oracle_control_plus_reserve/1, fn pad ->
          s =
            %{
              base
              | slots: heavy_slots,
                requests: %{}
            }

          s = put_in(s.control.callables["1:0"], %{closed: false, parent: {1, 0}, state: ""})
          put_in(s.control.gate.id, String.duplicate("g", pad))
        end)

      max_slots_base =
        elz217_pad_exact(8_388_608, fn s -> elz217_oracle_bytes(s.slots) end, fn pad ->
          %{
            max_control_state
            | slots: Map.put(heavy_slots, {2, 0}, elz217_checking_slot(attempt_id, pad)),
              requests: %{2 => "{}"}
          }
        end)

      # Note: adding {2, 0} checking slot adds 4_096 to active_count reserve, so adjust control pad by -4_096.
      for {req_target, expected} <- [{4_456_447, true}, {4_456_448, true}, {4_456_449, false}] do
        combined =
          elz217_pad_exact(req_target, fn s -> elz217_oracle_bytes(s.requests) end, fn pad ->
            s = %{max_slots_base | requests: %{2 => String.duplicate("r", pad)}}

            pad_len =
              byte_size(s.control.gate.id) -
                (elz217_oracle_control_plus_reserve(s) - 2_097_152)

            put_in(s.control.gate.id, String.duplicate("g", pad_len))
          end)

        assert elz217_oracle_bytes({1, {String.duplicate("i", 160), combined}}) <= 16_777_216
        elz217_assert_boundary(combined, expected)
      end

      # Also compare oracle and step/2 at 16_777_215 / 16_777_216 / 16_777_217 record bytes
      # (where the request map bound is exceeded simultaneously).
      for target <- [16_777_215, 16_777_216, 16_777_217] do
        at_record_bound =
          elz217_pad_exact(
            target,
            fn s -> elz217_oracle_bytes({1, {String.duplicate("i", 160), s}}) end,
            fn pad -> %{max_slots_base | requests: %{2 => String.duplicate("r", pad)}} end
          )

        elz217_assert_boundary(at_record_bound, false)
      end
    end

    test "each_part_is_encoded_once: term_to_binary bytes inside step/2 stay within one encoding of each part plus 1_024" do
      patterns = [{{:erlang, :term_to_binary, 2}, [{:_, [], [{:return_trace}]}]}]
      noop = elz217_noop_record()

      # 1. State of the shape of the sizing input.
      {c, gate} = elz217_sizing_setup()
      engine = start(c, gate: gate)
      assert {:ok, :applied} = send_input(engine)
      sizing_state = unit_state(c)

      {{:Transition, ^sizing_state, :none}, events1} =
        elz217_with_process_trace(self(), patterns, fn -> RunEngine.step(sizing_state, noop) end)

      self_pid = self()

      bytes1 =
        Enum.reduce(events1, 0, fn
          {:trace, ^self_pid, :return_from, {:erlang, :term_to_binary, 2}, bin}, sum ->
            sum + byte_size(bin)

          _, sum ->
            sum
        end)

      one_pass1 =
        elz217_oracle_bytes(sizing_state.control) + elz217_oracle_bytes(sizing_state.slots) +
          elz217_oracle_bytes(sizing_state.requests)

      assert bytes1 <= one_pass1 + 1_024

      # 2. State with multiple open nested callables holding large stored states.
      attempt_id = sizing_state.control.attempt_id

      {callables, extra_slots, extra_requests} =
        Enum.reduce(1..8, {sizing_state.control.callables, %{}, %{}}, fn n, {cs, ss, rs} ->
          key = {10 + n, 0}

          node = %{
            closed: false,
            parent: key,
            state: String.duplicate("n", 50_000),
            state_bytes: 65_536
          }

          {Map.put(cs, "#{10 + n}:0", node),
           Map.put(ss, key, elz217_checking_slot(attempt_id, 0, "#{10 + n}:0")),
           Map.put(rs, 10 + n, "{}")}
        end)

      nested_state = %{
        version: 1,
        control: %{sizing_state.control | callables: callables},
        slots: extra_slots,
        requests: extra_requests
      }

      {{:Transition, ^nested_state, :none}, events2} =
        elz217_with_process_trace(self(), patterns, fn -> RunEngine.step(nested_state, noop) end)

      bytes2 =
        Enum.reduce(events2, 0, fn
          {:trace, ^self_pid, :return_from, {:erlang, :term_to_binary, 2}, bin}, sum ->
            sum + byte_size(bin)

          _, sum ->
            sum
        end)

      one_pass2 =
        elz217_oracle_bytes(nested_state.control) + elz217_oracle_bytes(nested_state.slots) +
          elz217_oracle_bytes(nested_state.requests)

      assert bytes2 <= one_pass2 + 1_024
    end
  end

  defp flush_observer do
    receive do
      {:pattern_input, _, _} -> flush_observer()
    after
      0 -> :ok
    end
  end

  defp outcome_records(c, action_id) do
    for row <- rows(c),
        row.kind == "input",
        {1, {_id, %{kind: :protocol, input: %{"action_id" => ^action_id} = input}}} <-
          [:erlang.binary_to_term(row.payload, [:safe])],
        do: input
  end

  describe "nested_result_reaches_parent" do
    test "the parent gets the finish of its child with the declared schema, exact payload and child actual" do
      payload = %{"choice" => "approve", "score" => 3, "nested" => %{"list" => [1, 2.5, nil]}}

      {c, bindings} =
        nested_setup(%{
          "nested" => [request([action("slow", "tool_call"), finish_action("done", payload)])]
        })

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 50

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "child-actual",
                 result("slow"),
                 verified(%{occurrence: {2, 0}, actual: 7, dispatch: "dispatched"})
               )

      assert_receive {:pattern_input, "root", %{"action_id" => "nested"} = input}

      assert %{
               "kind" => "action_outcome",
               "outcome" => "completed",
               "schema_id" => "result",
               "schema_version" => 1,
               "payload" => ^payload
             } = input

      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 50
      assert view(engine).slots[{1, 0}].outcome == "completed"
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      control = DurableUnit.snapshot(unit).control

      assert {:Transition, _, {:some, {:status, %{committed: 7, reserved: 0}}}} =
               Elzoo.Budget.step(control.budgets["1:0"].state, {2_000, :status})

      assert DurableUnit.snapshot(unit).slots[{1, 0}].actual == 7
      send(provider, {:result, %{}})
    end
  end

  describe "nested_result_wrong_schema" do
    test "another schema ID or another version fails the parent action without the child payload" do
      for {schema_id, version} <- [{"message", 1}, {"result", 2}] do
        {c, bindings} =
          nested_setup(%{
            "nested" => [
              request([finish_action("done", %{"secret" => "child-body"}, schema_id, version)])
            ]
          })

        schemas = Map.put(c.opts[:schemas], {"result", 2}, c.opts[:schemas][{"result", 1}])
        engine = start(c, bindings: bindings, schemas: schemas)
        assert {:ok, :applied} = send_input(engine)
        assert_receive {:pattern_input, "root", %{"action_id" => "nested"} = input}
        assert input["outcome"] == "failed"
        assert input["schema_id"] == "elzoo.run-engine.refusal"
        assert input["payload"]["reason"] == "nested_result_invalid"
        refute inspect(input) =~ "child-body"
        refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 50
        assert view(engine).slots[{1, 0}].outcome == "failed"
        GenServer.stop(engine)
        Process.unregister(:run_engine_observer)
      end
    end
  end

  describe "nested_without_finish" do
    test "a child whose actions settle without a finish keeps the nested_completed outcome" do
      # A child without a finish ends only when generation closes: the cap is
      # exactly used (root request, child request) and a wake closes it.
      {c, bindings} =
        nested_setup(%{"nested" => [request([action("work", "local_work")])]}, request_cap: 2)

      gate = fn {:PatternStep, m}, _ ->
        if hd(m["actions"])["kind"] == "nested_callable", do: :allow, else: {:deny, "restricted"}
      end

      engine = start(c, bindings: bindings, gate: %{id: "gate", version: 1, call: gate})
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).slots[{2, 0}].outcome == "refused"
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 50
      assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
      assert view(engine).slots[{1, 0}].outcome == "completed"

      # Generation is closed, so no pattern input follows: the committed outcome
      # record of the parent action is the observation.
      assert [input] = outcome_records(c, "nested")
      assert input["outcome"] == "completed"
      assert input["schema_id"] == "elzoo.run-engine.refusal"
      assert input["payload"]["reason"] == "nested_completed"
    end
  end

  describe "nested_result_bounds" do
    test "a payload at the bound reaches the parent whole; one byte more is refused to the child" do
      filler = fn size -> %{"x" => String.duplicate("x", size)} end
      at_bound = filler.(65_528)
      assert byte_size(Jason.encode!(at_bound)) == 65_536
      over = filler.(65_529)
      assert byte_size(Jason.encode!(over)) == 65_537

      {c, bindings} =
        nested_setup(%{"nested" => [{:finish_sized, "done", 65_528}]})

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:pattern_input, "root", %{"action_id" => "nested"} = input}
      assert input["outcome"] == "completed"
      assert input["payload"] == at_bound
      GenServer.stop(engine)
      Process.unregister(:run_engine_observer)

      {c, bindings} =
        nested_setup(%{"nested" => [{:finish_sized, "done", 65_529}]})

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:pattern_input, "nested", %{"action_id" => "done"} = refused}
      assert refused["outcome"] == "refused"
      assert refused["payload"]["reason"] == "payload_schema"
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 100
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      assert DurableUnit.snapshot(unit).control.callables["1:0"].closed == false
      assert view(engine).slots[{1, 0}].phase == :running
    end
  end

  describe "nested_result_survives_restart" do
    test "the kept finish is rebuilt after a restart; the parent gets one outcome and no action runs twice" do
      payload = %{"choice" => "kept", "n" => [1, 2]}

      # Sequence of the committed log (input/result pairs): 19/20 the continuation
      # that closes the child and keeps its finish, 21/22 the outcome of the finish
      # action, 23/24 the outcome of the parent action. The SQL dispatch seam loses
      # the reply of the append at the target, after it is committed: 22 is after
      # the child's finish and before the parent's outcome, 23 and 24 are inside
      # and after the parent's outcome.
      for target <- [22, 23, 24] do
        {c, bindings} = nested_setup(%{"nested" => [request([finish_action("done", payload)])]})
        {module, config} = c.store

        store =
          {module,
           %{
             config
             | test_dispatch: fn op, request, run ->
                 if op == :append and request.stream == c.prefix and request.target == target,
                   do: PostgresHarness.hook(c.store, :inject, [:append, :reply_loss])

                 config.test_dispatch.(op, request, run)
               end
           }}

        unit_opts = Keyword.put(c.unit_opts, :store, store)

        directory =
          start_supervised!(%{
            id: make_ref(),
            restart: :temporary,
            start:
              {DynamicUnits, :start_link,
               [
                 [
                   registry: Elzoo.RunEngine.UnitRegistry,
                   supervisor: c.supervisor,
                   idle_ms: 60_000,
                   unit_options: fn _ -> unit_opts end
                 ]
               ]}
          })

        engine = start(c, store: store, directory: directory, bindings: bindings)
        assert {:error, :storage_unknown} = send_input(engine)
        GenServer.stop(engine)

        # Stopping the engine doesn't wait for the indeterminate Unit to leave the directory.
        assert bounded(fn ->
                 Enum.any?(Stream.interval(1), fn _ ->
                   DynamicUnits.find(directory, c.prefix) == :not_found
                 end)
               end)

        assert :ok = DynamicUnits.stop(directory, c.prefix)

        engine = start(c, store: store, directory: directory, bindings: bindings)
        assert view(engine).slots[{1, 0}].outcome == "completed"
        assert view(engine).joins[1].closed

        assert [%{"outcome" => "completed", "schema_id" => "result", "payload" => ^payload}] =
                 outcome_records(c, "nested")

        # One outcome for the finish action and one for the parent action.
        assert [_] = outcome_records(c, "done")
        assert view(engine).request_count == 2
        {:ok, unit} = DynamicUnits.find(directory, c.prefix)
        assert DurableUnit.snapshot(unit).control.callables["1:0"].closed

        # The counting pattern: the child saw only its start, the root saw its
        # start and exactly one outcome for the parent action, across both engines.
        assert_receive {:pattern_input, "nested", %{"kind" => "start"}}
        refute_receive {:pattern_input, "nested", _}, 100
        assert_receive {:pattern_input, "root", %{"kind" => "start"}}
        assert_receive {:pattern_input, "root", %{"action_id" => "nested", "payload" => ^payload}}
        refute_receive {:pattern_input, "root", _}, 100

        Process.unregister(:run_engine_observer)
        flush_observer()
      end
    end
  end

  describe "first_finish_only" do
    test "a second finish of the same child does not replace the first payload" do
      {c, bindings} =
        nested_setup(%{
          "nested" => [
            request([
              finish_action("first", %{"choice" => "first"}),
              finish_action("second", %{"choice" => "second"})
            ])
          ]
        })

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:pattern_input, "root", %{"action_id" => "nested"} = input}
      assert input["outcome"] == "completed"
      assert input["payload"] == %{"choice" => "first"}
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 100
      assert [%{"payload" => %{"choice" => "first"}}] = outcome_records(c, "nested")
      assert view(engine).slots[{2, 1}].phase == :settled
    end
  end

  describe "two_levels" do
    test "a child of a child reaches its parent, which finishes with it for the root; charge and shares unchanged" do
      payload = %{"choice" => "inner"}

      {c, bindings} =
        nested_setup(%{
          "nested" => [request([action("inner", "nested_callable")]), {:finish_with_seen, "mid"}],
          "inner" => [request([finish_action("inner-done", payload)])]
        })

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)

      # The middle callable received the inner payload and used it in its finish.
      assert_receive {:pattern_input, "nested", %{"action_id" => "inner"} = middle}
      assert middle["outcome"] == "completed"
      assert middle["schema_id"] == "result"
      assert middle["payload"] == payload

      # The root received what the middle callable finished with.
      assert_receive {:pattern_input, "root", %{"action_id" => "nested"} = root}
      assert root["outcome"] == "completed"
      assert root["schema_id"] == "result"
      assert root["payload"] == %{"seen" => payload}
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 100

      # Shared charge count: root request, inner request, inner finish, middle finish.
      view = wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
      assert view.request_count == 4
      assert view.generation_closed == false

      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      budgets = DurableUnit.snapshot(unit).control.budgets
      assert Enum.sort(Map.keys(budgets)) == ["1:0", "2:0", "root"]
      assert {budgets["1:0"].cap, budgets["2:0"].cap} == {10, 10}

      for {id, committed, reserved} <- [{"root", 0, 0}, {"1:0", 0, 0}, {"2:0", 0, 0}] do
        assert {:Transition, _, {:some, {:status, %{committed: ^committed, reserved: ^reserved}}}} =
                 Elzoo.Budget.step(budgets[id].state, {2_000, :status})
      end
    end
  end

  describe "payload_not_exposed" do
    @tag :capture_log
    test "a sentinel in a child's finish payload reaches the parent only, not status, logs or telemetry" do
      sentinel = "SENTINEL-6b1f0d52-child-finish-text"

      {c, bindings} =
        nested_setup(%{"nested" => [request([finish_action("done", %{"note" => sentinel})])]})

      parent = self()
      handler = "payload-not-exposed-#{System.unique_integer([:positive])}"

      events =
        for family <- [:job, :effect],
            kind <- [:start, :stop, :exception],
            do: [:elzoo, family, kind]

      :telemetry.attach_many(
        handler,
        events,
        fn event, measurements, metadata, _ ->
          send(parent, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          engine = start(c, bindings: bindings)
          assert {:ok, :applied} = send_input(engine)

          assert_receive {:pattern_input, "root", %{"action_id" => "nested"} = input}
          assert input["payload"] == %{"note" => sentinel}

          refute inspect(view(engine)) =~ sentinel
          refute inspect(:sys.get_status(engine)) =~ sentinel
          refute inspect(RunEngine.status(engine)) =~ sentinel
          GenServer.stop(engine)
        end)

      refute log =~ sentinel
      refute_received {:telemetry, _, _, _}
    end
  end

  # Helpers of the schema-map groups. The helper has no schema-entry builder, no
  # counting gate, no reporting work, no schema-map nested setup and no view of
  # state.requests, so they live here.

  defp schema_entry(id, schema) do
    port = %{"id" => id, "direction" => "input", "schema_id" => id, "schema_version" => 1}
    {:ok, compiled} = PayloadSchema.build(port, schema)

    {{id, 1},
     %{port: port, compiled: compiled, digest: :crypto.hash(:sha256, Jason.encode!(schema))}}
  end

  # The fixture's schemas plus the given action schemas (objects) and result schemas.
  defp add_schemas(c, actions, results) do
    entries =
      Enum.map(actions, &schema_entry(&1, %{"type" => "object"})) ++
        Enum.map(results, &schema_entry(&1, %{}))

    Map.merge(c.opts[:schemas], Map.new(entries))
  end

  defp act(id, kind, schema_id, payload \\ %{"value" => 7}),
    do: %{action(id, kind, payload) | "schema_id" => schema_id}

  # The binding of the fixture for `kind`, with changes.
  defp variant(c, kind, changes), do: Map.merge(c.opts[:bindings][kind], Map.new(changes))

  defp scripted_root(actions),
    do: {TestPattern, :scripted, %{name: "root", script: [request(actions)]}}

  defp reporting(parent, tag),
    do: fn a -> {Work, :run, [parent, tag, a["payload"]]} end

  # A gate that reports each call with its context and allows.
  defp counting_gate(parent) do
    %{
      id: "gate",
      version: 1,
      call: fn {:PatternStep, map}, context ->
        [a] = map["actions"]
        send(parent, {:gate, a["id"], context})
        :allow
      end
    }
  end

  defp gated(acc \\ []) do
    receive do
      {:gate, id, _} -> gated([id | acc])
    after
      100 -> Enum.sort(acc)
    end
  end

  defp snap(c) do
    {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
    DurableUnit.snapshot(unit)
  end

  defp requests(c), do: snap(c).requests

  # The committed admission facts of each occurrence.
  defp admissions(c) do
    for row <- rows(c),
        row.kind == "input",
        {1, {_id, %{kind: :admission} = record}} <- [:erlang.binary_to_term(row.payload, [:safe])],
        into: %{},
        do: {record.occurrence, record.facts}
  end

  defp outcome_for(id) do
    assert_receive {:pattern_input, "root", %{"action_id" => ^id} = input}
    input
  end

  defp provider_input(id, schema_id),
    do: Map.put(result(id), "schema_id", schema_id)

  defp forwarder do
    parent = self()

    start_supervised!(%{
      id: make_ref(),
      restart: :temporary,
      start: {Task, :start_link, [fn -> forward(parent) end]}
    })
  end

  defp forward(parent) do
    receive do
      message ->
        send(parent, {:forwarded, message})
        forward(parent)
    end
  end

  # The tool_call binding with an intent for the "other" startup entry.
  defp other_bindings(c) do
    {:ok, loaded} = Binding.load(ChangedAccountBinding)

    Map.update!(c.opts[:bindings], "tool_call", fn base ->
      Map.put(base, :facts, fn action ->
        Map.update!(base.facts.(action), :intent, fn intent ->
          %{
            intent
            | identity: ["tenant", "changed-account", "effect", "publish", action["id"]],
              binding: "other",
              binding_digest: loaded.digest
          }
        end)
      end)
    end)
  end

  describe "binding_by_schema" do
    test "each action of one request runs the work and gets the result of the binding of its own schema" do
      Process.register(self(), :run_engine_observer)
      parent = self()

      c =
        fixture(
          pattern:
            scripted_root([
              act("a1", "local_work", "a.work", %{"v" => 1}),
              act("b1", "local_work", "b.work", %{"v" => 2})
            ])
        )

      a =
        variant(c, "local_work",
          id: "bind-a",
          version: 3,
          result: {"a.result", 1},
          work: reporting(parent, "A")
        )

      b =
        variant(c, "local_work",
          id: "bind-b",
          version: 5,
          result: {"b.result", 1},
          work: reporting(parent, "B")
        )

      bindings = Map.put(c.opts[:bindings], "local_work", %{"a.work" => a, "b.work" => b})
      schemas = add_schemas(c, ["a.work", "b.work"], ["a.result", "b.result"])
      engine = start(c, bindings: bindings, schemas: schemas)
      assert {:ok, :applied} = send_input(engine)

      # The work of A ran once for the A action only, that of B once for the B action only.
      assert_receive {:work_ran, "A", %{"v" => 1}}
      assert_receive {:work_ran, "B", %{"v" => 2}}
      refute_receive {:work_ran, _, _}, 100

      assert %{"outcome" => "completed", "schema_id" => "a.result", "schema_version" => 1} =
               outcome_for("a1")

      assert %{"outcome" => "completed", "schema_id" => "b.result", "schema_version" => 1} =
               outcome_for("b1")

      refute_receive {:pattern_input, "root", %{"action_id" => _}}, 50

      admitted = admissions(c)
      assert %{binding_id: "bind-a", binding_version: 3} = admitted[{1, 0}]
      assert %{binding_id: "bind-b", binding_version: 5} = admitted[{1, 1}]
    end
  end

  describe "outcome_schema_by_binding" do
    test "an outcome is checked against the result of the binding of its own occurrence" do
      Process.register(self(), :run_engine_observer)

      c =
        fixture(
          pattern:
            scripted_root([
              act("a1", "tool_call", "a.call"),
              act("b1", "tool_call", "b.call"),
              act("b2", "tool_call", "b.call")
            ])
        )

      a = variant(c, "tool_call", id: "bind-a", version: 3)
      b = variant(c, "tool_call", id: "bind-b", version: 5, result: {"b.result", 1})
      bindings = Map.put(c.opts[:bindings], "tool_call", %{"a.call" => a, "b.call" => b})
      schemas = add_schemas(c, ["a.call", "b.call"], ["b.result"])
      engine = start(c, bindings: bindings, schemas: schemas)
      assert {:ok, :applied} = send_input(engine)

      providers =
        for _ <- 1..3,
            do:
              (
                assert_receive {:effect_started, p, _}
                p
              )

      give = fn id, key, schema_id ->
        assert {:ok, :applied} =
                 RunEngine.input(
                   engine,
                   "outcome-#{id}-#{schema_id}",
                   provider_input(id, schema_id),
                   verified(%{occurrence: key, actual: 1, dispatch: "dispatched"})
                 )
      end

      # The B occurrence expects b.result: the schema of A is invalid for it.
      give.("b1", {1, 1}, "result")

      assert %{
               "outcome" => "unknown",
               "schema_id" => "elzoo.run-engine.refusal",
               "payload" => %{"reason" => "invalid_outcome"}
             } = outcome_for("b1")

      give.("b2", {1, 2}, "b.result")
      assert %{"outcome" => "completed", "schema_id" => "b.result"} = outcome_for("b2")
      give.("a1", {1, 0}, "result")
      assert %{"outcome" => "completed", "schema_id" => "result"} = outcome_for("a1")

      slots = view(engine).slots
      assert slots[{1, 0}].outcome == "completed"
      assert slots[{1, 1}].outcome == "unknown"
      assert slots[{1, 2}].outcome == "completed"
      for provider <- providers, do: send(provider, {:result, %{}})
    end

    # Groups retry_after_settlement_is_a_duplicate, retry_after_a_restart_is_a_duplicate,
    # changed_bytes_are_still_a_conflict (request gone) and valid_retry_is_unchanged.
    test "a retried outcome is a duplicate after settlement and after a restart" do
      Process.register(self(), :run_engine_observer)

      c =
        fixture(
          pattern:
            scripted_root([
              act("a1", "tool_call", "a.call"),
              act("b1", "tool_call", "b.call"),
              act("b2", "tool_call", "b.call")
            ])
        )

      a = variant(c, "tool_call", id: "bind-a", version: 3)
      b = variant(c, "tool_call", id: "bind-b", version: 5, result: {"b.result", 1})
      bindings = Map.put(c.opts[:bindings], "tool_call", %{"a.call" => a, "b.call" => b})
      schemas = add_schemas(c, ["a.call", "b.call"], ["b.result"])
      engine = start(c, bindings: bindings, schemas: schemas)
      assert {:ok, :applied} = send_input(engine)

      providers =
        for _ <- 1..3,
            do:
              (
                assert_receive {:effect_started, p, _}, 5_000
                p
              )

      send_outcome = fn engine, id, key, input ->
        RunEngine.input(
          engine,
          id,
          input,
          verified(%{occurrence: key, actual: 1, dispatch: "dispatched"})
        )
      end

      assert {:ok, :applied} =
               send_outcome.(engine, "outcome-b1-result", {1, 1}, provider_input("b1", "result"))

      assert %{"outcome" => "unknown", "payload" => %{"reason" => "invalid_outcome"}} =
               outcome_for("b1")

      assert {:ok, :applied} =
               send_outcome.(
                 engine,
                 "outcome-b2-b.result",
                 {1, 2},
                 provider_input("b2", "b.result")
               )

      assert %{"outcome" => "completed", "schema_id" => "b.result"} = outcome_for("b2")

      assert {:ok, :applied} =
               send_outcome.(engine, "outcome-a1-result", {1, 0}, provider_input("a1", "result"))

      assert %{"outcome" => "completed"} = outcome_for("a1")

      retries = fn engine ->
        # Every occurrence settled: the request has left the state.
        assert requests(c) == %{}
        before = journal(c)
        slot = view(engine).slots[{1, 1}]
        assert slot.outcome == "unknown"

        # retry_after_settlement_is_a_duplicate / retry_after_a_restart_is_a_duplicate
        assert {:ok, :duplicate} =
                 send_outcome.(
                   engine,
                   "outcome-b1-result",
                   {1, 1},
                   provider_input("b1", "result")
                 )

        assert journal(c) == before
        assert view(engine).slots[{1, 1}] == slot

        # changed_bytes_are_still_a_conflict: the schema that the binding expects.
        assert {:error, :input_id_conflict} =
                 send_outcome.(
                   engine,
                   "outcome-b1-result",
                   {1, 1},
                   provider_input("b1", "b.result")
                 )

        assert journal(c) == before
        assert view(engine).slots[{1, 1}] == slot

        # valid_retry_is_unchanged: same bytes a duplicate, another payload a conflict.
        assert {:ok, :duplicate} =
                 send_outcome.(
                   engine,
                   "outcome-b2-b.result",
                   {1, 2},
                   provider_input("b2", "b.result")
                 )

        other = %{provider_input("b2", "b.result") | "payload" => %{"accepted" => false}}

        assert {:error, :input_id_conflict} =
                 send_outcome.(engine, "outcome-b2-b.result", {1, 2}, other)

        assert journal(c) == before
        assert view(engine).slots[{1, 1}] == slot
      end

      retries.(engine)

      engine = restart(c, engine, bindings: bindings, schemas: schemas)
      assert view(engine).slots[{1, 1}].outcome == "unknown"
      retries.(engine)

      for provider <- providers, do: send(provider, {:result, %{}})
    end

    # changed_bytes_are_still_a_conflict and retry_after_settlement_is_a_duplicate, request
    # still in the state (a sibling is held in approval) and then gone (the sibling released).
    test "a retried outcome is the same before and after the request leaves the state" do
      Process.register(self(), :run_engine_observer)

      c =
        fixture(
          pattern: scripted_root([act("b1", "tool_call", "b.call"), action("held", "local_work")])
        )

      require_approval(c)

      b =
        variant(c, "tool_call",
          id: "bind-b",
          version: 5,
          effect_class: "compute",
          result: {"b.result", 1}
        )

      bindings =
        c.opts[:bindings]
        |> Map.put("tool_call", %{"b.call" => b})
        |> Map.update!("local_work", &%{&1 | effect_class: "publish"})

      schemas = add_schemas(c, ["b.call"], ["b.result"])
      engine = start(c, bindings: bindings, schemas: schemas)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}, 5_000
      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals

      send_outcome = fn input ->
        RunEngine.input(
          engine,
          "outcome-b1-result",
          input,
          verified(%{occurrence: {1, 0}, actual: 1, dispatch: "dispatched"})
        )
      end

      assert {:ok, :applied} = send_outcome.(provider_input("b1", "result"))

      assert %{"outcome" => "unknown", "payload" => %{"reason" => "invalid_outcome"}} =
               outcome_for("b1")

      retries = fn ->
        before = journal(c)
        slot = view(engine).slots[{1, 0}]
        assert slot.outcome == "unknown"
        assert {:ok, :duplicate} = send_outcome.(provider_input("b1", "result"))
        assert {:error, :input_id_conflict} = send_outcome.(provider_input("b1", "b.result"))
        assert journal(c) == before
        assert view(engine).slots[{1, 0}] == slot
      end

      # The held sibling keeps the request in the state.
      assert Map.has_key?(requests(c), 1)
      assert view(engine).slots[{1, 1}].phase == :approval
      retries.()

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "consent",
                 %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                 verified()
               )

      # The request leaves the state while the released action still runs: wait for both.
      wait_for(
        engine,
        fn view ->
          not Map.has_key?(requests(c), 1) and view.slots[{1, 1}][:phase] == :settled
        end,
        2_000
      )

      assert view(engine).slots[{1, 1}].outcome == "completed"
      retries.()
      send(provider, {:result, %{}})
    end
  end

  describe "unbound_schema_refused" do
    test "a schema or kind with no binding is refused before the gate and any reservation" do
      Process.register(self(), :run_engine_observer)
      parent = self()

      c =
        fixture(
          pattern:
            scripted_root([
              act("u1", "tool_call", "u.call"),
              act("n1", "model_call", "action"),
              act("p1", "tool_call", "nowhere"),
              act("s1", "tool_call", "a.call")
            ])
        )

      tool = variant(c, "tool_call", id: "bind-a", version: 3)

      bindings =
        c.opts[:bindings]
        |> Map.put("tool_call", %{"a.call" => tool})
        |> Map.delete("model_call")

      schemas = add_schemas(c, ["a.call", "u.call"], [])
      engine = start(c, bindings: bindings, schemas: schemas, gate: counting_gate(parent))
      assert {:ok, :applied} = send_input(engine)

      # The sibling of a mapped schema is gated and runs; nothing else is.
      assert_receive {:effect_started, provider, _}
      assert gated() == ["s1"]

      for {id, reason} <- [
            {"u1", "missing_binding"},
            {"n1", "missing_binding"},
            {"p1", "payload_schema"}
          ] do
        assert %{
                 "outcome" => "refused",
                 "schema_id" => "elzoo.run-engine.refusal",
                 "payload" => %{"reason" => ^reason}
               } = outcome_for(id)
      end

      state = snap(c)

      for key <- [{1, 0}, {1, 1}, {1, 2}] do
        refute Map.has_key?(state.slots[key], :reservation)
        refute Map.has_key?(state.slots[key], :action)
      end

      assert Map.has_key?(state.slots[{1, 3}], :reservation)

      # Only the sibling holds its estimate.
      assert {:Transition, _, {:some, {:status, %{committed: 0, reserved: 1}}}} =
               Elzoo.Budget.step(state.control.budgets["root"].state, {2_000, :status})

      # The request has left state.requests; a late outcome changes nothing.
      assert requests(c) == %{}
      before = view(engine).slots

      for {id, key} <- [{"u1", {1, 0}}, {"n1", {1, 1}}, {"p1", {1, 2}}] do
        reply =
          RunEngine.input(
            engine,
            "late-#{id}",
            result(id),
            verified(%{occurrence: key, actual: 0, dispatch: "dispatched"})
          )

        assert match?({:ok, _}, reply)
        assert Process.alive?(engine)
        assert view(engine).slots == before
      end

      send(provider, {:result, %{}})
    end
  end

  describe "nested_binding_by_schema" do
    test "each nested action starts the child of its own binding and meets the result of its own binding" do
      Process.register(self(), :run_engine_observer)

      c =
        fixture(
          pattern:
            scripted_root([
              act("na", "nested_callable", "a.call", %{"child" => "a"}),
              act("nb", "nested_callable", "b.call", %{"child" => "b"})
            ])
        )

      base = c.opts[:bindings]["nested_callable"]

      nested = fn id, version, result, name ->
        %{
          base
          | id: id,
            version: version,
            result: {result, 1},
            facts: fn a -> %{base.facts.(a) | estimate: 10} end,
            nested: fn a ->
              %{
                base.nested.(a)
                | mfa: {TestPattern, :scripted},
                  initial_state: %{
                    name: name,
                    script: [
                      request([finish_action("fin-" <> name, %{"from" => name}, "a.result")])
                    ]
                  }
              }
            end
        }
      end

      bindings =
        Map.put(c.opts[:bindings], "nested_callable", %{
          "a.call" => nested.("bind-na", 3, "a.result", "child-a"),
          "b.call" => nested.("bind-nb", 5, "b.result", "child-b")
        })

      schemas = add_schemas(c, ["a.call", "b.call"], ["a.result", "b.result"])
      engine = start(c, bindings: bindings, schemas: schemas)
      assert {:ok, :applied} = send_input(engine)

      # The counting pattern: each child got the start input of its own action.
      assert_receive {:pattern_input, "child-a",
                      %{"kind" => "start", "payload" => %{"child" => "a"}}}

      assert_receive {:pattern_input, "child-b",
                      %{"kind" => "start", "payload" => %{"child" => "b"}}}

      refute_receive {:pattern_input, "child-a", %{"kind" => "start"}}, 100
      refute_receive {:pattern_input, "child-b", %{"kind" => "start"}}, 100

      # NA: the child finishes with a.result, the result of its parent's binding.
      assert %{
               "outcome" => "completed",
               "schema_id" => "a.result",
               "payload" => %{"from" => "child-a"}
             } = outcome_for("na")

      # NB: the child finishes with a.result, not b.result.
      assert %{
               "outcome" => "failed",
               "schema_id" => "elzoo.run-engine.refusal",
               "payload" => %{"reason" => "nested_result_invalid"}
             } = outcome_for("nb")

      slots = view(engine).slots
      assert slots[{1, 0}].outcome == "completed"
      assert slots[{1, 1}].outcome == "failed"
    end
  end

  describe "person_and_authority_by_schema" do
    test "each ask settles only on the verified answer of the person of its own binding" do
      Process.register(self(), :run_engine_observer)

      c =
        fixture(
          pattern:
            scripted_root([act("pa", "ask_person", "p.ask"), act("pb", "ask_person", "q.ask")])
        )

      alice = variant(c, "ask_person", id: "bind-a", version: 3, person: fn _ -> "alice" end)
      bob = variant(c, "ask_person", id: "bind-b", version: 5, person: fn _ -> "bob" end)
      bindings = Map.put(c.opts[:bindings], "ask_person", %{"p.ask" => alice, "q.ask" => bob})
      engine = start(c, bindings: bindings, schemas: add_schemas(c, ["p.ask", "q.ask"], []))
      assert {:ok, :applied} = send_input(engine)

      wait_for(engine, fn v ->
        map_size(v.slots) == 2 and Enum.all?(v.slots, fn {_, s} -> s.phase == :waiting end)
      end)

      answer = fn id, key, person ->
        input =
          result(id)
          |> Map.delete("outcome")
          |> Map.merge(%{"kind" => "person_answer", "person_id" => person})

        RunEngine.input(
          engine,
          "answer-#{id}-#{person}",
          input,
          verified(%{occurrence: key, verified_person: person})
        )
      end

      # The person of the other binding cannot settle either action.
      answer.("pa", {1, 0}, "bob")
      answer.("pb", {1, 1}, "alice")
      assert view(engine).slots[{1, 0}].phase == :waiting
      assert view(engine).slots[{1, 1}].phase == :waiting
      refute_receive {:pattern_input, "root", %{"action_id" => _}}, 50

      assert {:ok, :applied} = answer.("pa", {1, 0}, "alice")
      assert %{"kind" => "person_answer", "person_id" => "alice"} = outcome_for("pa")
      assert view(engine).slots[{1, 0}].outcome == "completed"
      assert view(engine).slots[{1, 1}].phase == :waiting
      assert {:ok, :applied} = answer.("pb", {1, 1}, "bob")
      assert %{"kind" => "person_answer", "person_id" => "bob"} = outcome_for("pb")
      assert view(engine).slots[{1, 1}].outcome == "completed"
    end

    test "the gate and the authority see the effect class of the binding of each action" do
      Process.register(self(), :run_engine_observer)
      parent = self()

      c =
        fixture(
          pattern:
            scripted_root([
              act("c1", "tool_call", "c.call"),
              act("p1", "tool_call", "p.call")
            ])
        )

      # The context policy has a rule for compute only.
      Agent.update(c.context, fn ctx ->
        %{ctx | policy: %{ctx.policy | rules: [hd(ctx.policy.rules)]}}
      end)

      compute = variant(c, "tool_call", id: "bind-c", version: 3, effect_class: "compute")
      publish = variant(c, "tool_call", id: "bind-p", version: 5)

      bindings =
        Map.put(c.opts[:bindings], "tool_call", %{"c.call" => compute, "p.call" => publish})

      engine =
        start(c,
          bindings: bindings,
          schemas: add_schemas(c, ["c.call", "p.call"], []),
          gate: counting_gate(parent)
        )

      assert {:ok, :applied} = send_input(engine)
      assert_receive {:gate, "c1", %{effect_class: "compute"}}
      assert_receive {:gate, "p1", %{effect_class: "publish"}}

      assert %{
               "outcome" => "refused",
               "schema_id" => "elzoo.run-engine.refusal",
               "payload" => %{"reason" => "authority"}
             } = outcome_for("p1")

      # The compute action is allowed and runs; the publish action never reaches the Adapter.
      assert_receive {:effect_started, provider, _}
      refute_receive {:effect_started, _, _}, 100
      assert view(engine).slots[{1, 0}].phase == :running
      assert view(engine).slots[{1, 1}].outcome == "refused"
      send(provider, {:result, %{}})
    end
  end

  describe "restart_keeps_choice" do
    test "a restart with the same schema maps keeps each action on its own binding and starts no work twice" do
      Process.register(self(), :run_engine_observer)
      parent = self()

      c =
        fixture(
          pattern:
            scripted_root([
              act("a1", "local_work", "a.work", %{"v" => 1}),
              act("b1", "local_work", "b.work", %{"v" => 2})
            ])
        )

      require_approval(c)

      a =
        variant(c, "local_work",
          id: "bind-a",
          version: 3,
          effect_class: "publish",
          result: {"a.result", 1},
          work: reporting(parent, "A")
        )

      b =
        variant(c, "local_work",
          id: "bind-b",
          version: 5,
          effect_class: "publish",
          result: {"b.result", 1},
          work: reporting(parent, "B")
        )

      map = %{"a.work" => a, "b.work" => b}
      bindings = Map.put(c.opts[:bindings], "local_work", map)
      schemas = add_schemas(c, ["a.work", "b.work"], ["a.result", "b.result"])
      engine = start(c, bindings: bindings, schemas: schemas)
      assert {:ok, :applied} = send_input(engine)

      # Both actions are admitted and wait for consent: no work yet.
      wait_for(engine, fn v ->
        map_size(v.slots) == 2 and Enum.all?(v.slots, fn {_, s} -> s.phase == :approval end)
      end)

      refute_receive {:work_ran, _, _}, 50
      GenServer.stop(engine)

      # A changed schema map is an incompatible restart, whatever the change.
      changed = [
        Map.put(map, "c.work", a),
        %{map | "b.work" => %{b | version: 6}},
        %{map | "b.work" => %{b | id: "bind-c"}},
        Map.delete(map, "b.work"),
        a
      ]

      for entry <- changed do
        opts =
          Keyword.merge(c.opts,
            bindings: Map.put(c.opts[:bindings], "local_work", entry),
            schemas: schemas
          )

        assert {:error, :incompatible_recovery} = RunEngine.start_link(opts)
      end

      # A binding replaced by a schema map holding that binding is incompatible too.
      nested = c.opts[:bindings]["nested_callable"]

      opts =
        Keyword.merge(c.opts,
          bindings: Map.put(bindings, "nested_callable", %{"message" => nested}),
          schemas: schemas
        )

      assert {:error, :incompatible_recovery} = RunEngine.start_link(opts)

      engine = start(c, bindings: bindings, schemas: schemas)

      assert Enum.all?(view(engine).slots, fn {_, slot} -> slot.phase == :approval end)
      {:ok, run} = Run.status(c.run, "run")
      assert [_, _] = run.approvals

      for %{request_key: key} <- run.approvals do
        assert {:ok, :applied} =
                 RunEngine.control(
                   engine,
                   "consent-#{inspect(key)}",
                   %{
                     kind: :approval_evidence,
                     request_key: key,
                     evidence: Map.put(consent(key), :evidence_id, "consent-" <> elem(key, 1))
                   },
                   verified()
                 )
      end

      assert_receive {:work_ran, "A", %{"v" => 1}}
      assert_receive {:work_ran, "B", %{"v" => 2}}
      refute_receive {:work_ran, _, _}, 100
      assert %{"outcome" => "completed", "schema_id" => "a.result"} = outcome_for("a1")
      assert %{"outcome" => "completed", "schema_id" => "b.result"} = outcome_for("b1")
      refute_receive {:pattern_input, "root", %{"action_id" => _}}, 50
      assert view(engine).joins[1].outcome == :all
    end

    test "a value of neither form is refused at start and starts no Unit" do
      c = fixture()
      binding = c.opts[:bindings]["local_work"]

      for entry <- [
            %{},
            %{"" => binding},
            %{String.duplicate("k", 201) => binding},
            %{1 => binding},
            %{"a\0b" => binding},
            %{"a.work" => %{version: 1}},
            %{version: 1},
            Map.put(binding, "a.work", binding)
          ] do
        opts = Keyword.put(c.opts, :bindings, Map.put(c.opts[:bindings], "local_work", entry))
        assert {:error, :invalid_options_or_recovery} = RunEngine.start_link(opts)
      end

      assert DynamicUnits.find(c.directory, c.prefix) == :not_found

      # The bound itself is valid: a key of 200 bytes starts the engine.
      bindings = Map.put(c.opts[:bindings], "local_work", %{String.duplicate("k", 200) => binding})
      assert is_pid(start(c, bindings: bindings))
    end
  end

  describe "effect_bindings_override" do
    test "no override gives the one effect entry; a given map adds its entries and is no engine option" do
      c = fixture()
      assert Map.keys(c.opts[:effect_intent]) == ["effect"]
      assert c.opts[:effect_intent]["effect"][:binding] == TestBinding
      assert c.opts[:effect_intent]["effect"][:adapter_context] == self()
      refute Keyword.has_key?(c.opts, :effect_bindings)

      forwarder = forwarder()
      c = fixture(effect_bindings: %{"other" => {ChangedAccountBinding, forwarder}})
      assert Enum.sort(Map.keys(c.opts[:effect_intent])) == ["effect", "other"]
      assert c.opts[:effect_intent]["effect"][:binding] == TestBinding
      assert c.opts[:effect_intent]["effect"][:adapter_context] == self()
      assert c.opts[:effect_intent]["other"][:binding] == ChangedAccountBinding
      assert c.opts[:effect_intent]["other"][:adapter_context] == forwarder
      refute Keyword.has_key?(c.opts, :effect_bindings)
    end

    test "a tool_call with an intent for the other entry is dispatched through that entry" do
      forwarder = forwarder()

      c =
        fixture(
          effect_bindings: %{"other" => {ChangedAccountBinding, forwarder}},
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      engine = start(c, bindings: other_bindings(c))
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:forwarded, {:effect_started, provider, _}}
      refute_received {:effect_started, _, _}
      send(provider, {:result, %{}})
    end

    test "after consent the Run owner dispatches through the other entry, with no refused intent binding" do
      forwarder = forwarder()

      c =
        fixture(
          effect_bindings: %{"other" => {ChangedAccountBinding, forwarder}},
          pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
        )

      require_approval(c)
      engine = start(c, bindings: other_bindings(c))
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).slots[{1, 0}].phase == :approval
      refute_receive {:forwarded, _}, 50
      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "consent",
                 %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                 verified()
               )

      assert_receive {:forwarded, {:effect_started, provider, _}}
      refute_received {:effect_started, _, _}
      assert view(engine).slots[{1, 0}].phase == :running
      {:ok, run} = Run.status(c.run, "run")
      assert %{"publish" => _} = run.effects
      refute inspect(run) =~ "intent_binding"
      send(provider, {:result, %{}})
    end
  end

  describe "call_waits_past_the_default" do
    @tag timeout: 30_000
    test "every_call_waits: an input slower than 5 s returns applied; control/4 and status/1 sent during it reply after it" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("ask", "ask_person")])]}}
        )

      parent = self()
      first_call = :atomics.new(1, [])

      engine =
        start(c,
          gate: %{
            id: "gate",
            version: 1,
            call: fn _, _ ->
              if :atomics.add_get(first_call, 1, 1) == 1 do
                send(parent, {:gate_barrier, self()})
                Process.sleep(5_500)
              end

              :allow
            end
          }
        )

      timed = fn call ->
        Task.async(fn ->
          sent = System.monotonic_time(:millisecond)
          reply = call.()
          {reply, System.monotonic_time(:millisecond) - sent}
        end)
      end

      input = timed.(fn -> send_input(engine) end)
      assert_receive {:gate_barrier, ^engine}
      status = timed.(fn -> RunEngine.status(engine) end)

      control =
        timed.(fn ->
          RunEngine.control(engine, "pause", %{kind: :pause, pause_deadline: 50_000}, verified())
        end)

      assert {{:ok, :applied}, input_ms} = Task.await(input, 20_000)
      assert input_ms > 5_000
      assert {{:ok, view}, status_ms} = Task.await(status, 20_000)
      assert status_ms > 5_000
      assert view.request_count == 1
      assert view.slots[{1, 0}].phase == :waiting
      assert {{:ok, :applied}, control_ms} = Task.await(control, 20_000)
      assert control_ms > 5_000
    end
  end

  defp journal(c) do
    for row <- rows(c), row.kind == "input" do
      {1, {_id, rec}} = :erlang.binary_to_term(row.payload, [:safe])

      case rec do
        %{kind: :protocol, input: input, correlation: correlation} ->
          reason = if is_map(input["payload"]), do: input["payload"]["reason"]

          {:protocol, input["kind"], input["action_id"], input["outcome"], input["at_ms"],
           correlation[:actual], correlation[:occurrence], reason}

        %{kind: kind} ->
          {kind, rec[:occurrence], rec[:actual], rec[:at_ms], rec[:phase]}
      end
    end
  end

  describe "known_costs_are_exact" do
    # The expectations below are literal rows read from the journal of the engine
    # before ELZ-190 (the clock is fixed); the repair must leave them as they were.
    test "a child with no loss gives its parent the committed amount, with the rows of main" do
      {c, bindings} =
        nested_setup(%{
          "nested" => [request([action("slow", "tool_call"), finish_action("done")])]
        })

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "child-actual",
                 result("slow"),
                 verified(%{occurrence: {2, 0}, actual: 7, dispatch: "dispatched"})
               )

      assert journal(c) == [
               {:configure, nil, nil, nil, nil},
               {:protocol, "start", nil, nil, 2000, nil, nil, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {1, 0}, nil, 2000, nil},
               {:authorization, {1, 0}, nil, 2000, nil},
               {:nested, {1, 0}, nil, 2000, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {2, 0}, nil, 2000, nil},
               {:authorization, {2, 0}, nil, 2000, nil},
               {:continuation, {2, 0}, nil, nil, :running},
               {:admission, {2, 1}, nil, 2000, nil},
               {:authorization, {2, 1}, nil, 2000, nil},
               {:continuation, {2, 1}, nil, nil, :running},
               {:protocol, "action_outcome", "done", "completed", 2000, 0, {2, 1}, "finished"},
               {:protocol, "action_outcome", "slow", "completed", 2000, 7, {2, 0}, nil},
               {:protocol, "action_outcome", "nested", "completed", 2000, 7, {1, 0}, nil}
             ]

      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      assert DurableUnit.snapshot(unit).slots[{1, 0}].actual == 7
      send(provider, {:result, %{}})
    end

    test "a refused parent slot still gets its later actual, with the rows of main" do
      c =
        fixture(
          pattern:
            {TestPattern, :step, %{requests: [request([action("nested", "nested_callable")])]}},
          request_cap: 2,
          budget: %{cap: 5, unit: "credits", id: "budget", incarnation: "sealed"}
        )

      base = c.opts[:bindings]["nested_callable"]

      nested = %{
        base
        | facts: fn a -> %{base.facts.(a) | estimate: 5} end,
          nested: fn a ->
            %{
              base.nested.(a)
              | initial_state: %{
                  requests: [
                    request([action("slow", "tool_call"), action("person", "ask_person")]),
                    request([action("excess")])
                  ]
                }
            }
          end
      }

      engine = start(c, bindings: Map.put(c.opts[:bindings], "nested_callable", nested))
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}

      answer = %{
        "type" => "input",
        "version" => 1,
        "kind" => "person_answer",
        "action_id" => "person",
        "person_id" => "person",
        "schema_id" => "message",
        "schema_version" => 1,
        "payload" => %{}
      }

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "person-answer",
                 answer,
                 verified(%{occurrence: {2, 1}, verified_person: "person", actual: 0})
               )

      assert view(engine).slots[{1, 0}].outcome == "out_of_budget"

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "child-actual",
                 result("slow"),
                 verified(%{occurrence: {2, 0}, actual: 7, dispatch: "dispatched"})
               )

      assert journal(c) == [
               {:configure, nil, nil, nil, nil},
               {:protocol, "start", nil, nil, 2000, nil, nil, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {1, 0}, nil, 2000, nil},
               {:authorization, {1, 0}, nil, 2000, nil},
               {:nested, {1, 0}, nil, 2000, nil},
               {:gate, nil, nil, 2000, nil},
               {:admission, {2, 0}, nil, 2000, nil},
               {:authorization, {2, 0}, nil, 2000, nil},
               {:continuation, {2, 0}, nil, nil, :running},
               {:admission, {2, 1}, nil, 2000, nil},
               {:authorization, {2, 1}, nil, 2000, nil},
               {:continuation, {2, 1}, nil, nil, :waiting},
               {:protocol, "action_outcome", "person", "unknown", 2000, 0, {2, 1},
                "invalid_outcome"},
               {:run_view, nil, nil, nil, nil},
               {:protocol, "action_outcome", "nested", "out_of_budget", 2000, nil, {1, 0},
                "out_of_budget"},
               {:protocol, "action_outcome", "slow", "completed", 2000, 7, {2, 0}, nil},
               {:nested_actual, {1, 0}, 7, 2000, nil}
             ]

      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      assert DurableUnit.snapshot(unit).slots[{1, 0}].actual == 7
      send(provider, {:result, %{}})
    end
  end

  # ELZ-190 helpers.
  defp restart(c, engine, overrides) do
    GenServer.stop(engine)
    stop_settled_unit!(c.directory, c.prefix)
    Agent.update(c.host_mode, fn _ -> :recover end)
    start(c, overrides)
  end

  defp unit_state(c) do
    {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
    DurableUnit.snapshot(unit)
  end

  defp budget_status(c, id, at \\ 2_000) do
    {:Transition, _, {:some, {:status, status}}} =
      Elzoo.Budget.step(unit_state(c).control.budgets[id].state, {at, :status})

    Map.take(status, [:committed, :reserved])
  end

  # The root asks one nested callable and then runs `after_nested`; the child runs `script`.
  defp lost_setup(
         script,
         after_nested \\ [request([finish_action("root-done", %{"action_id" => "nested"})])],
         overrides \\ []
       ) do
    root = [request([action("nested", "nested_callable")]) | after_nested]

    nested_setup(
      %{"nested" => script},
      Keyword.merge([pattern: {TestPattern, :scripted, %{name: "root", script: root}}], overrides)
    )
  end

  defp lost_child(payload),
    do: [request([action("lost", "tool_call"), finish_action("done", payload)])]

  describe "nested_lost_effect_reaches_parent" do
    test "a child with a lost Effect finishes; the parent gets the finish with no actual and the Run finishes" do
      payload = %{"choice" => "kept"}
      {c, bindings} = lost_setup(lost_child(payload))
      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, _lost, _}
      assert view(engine).slots[{1, 0}].phase == :running
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 50

      engine = restart(c, engine, bindings: bindings)
      assert view(engine).slots[{2, 0}].outcome == "unknown"
      # A bounded wait: the parent must settle, it must not stay running.
      wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
      assert_receive {:pattern_input, "root", %{"action_id" => "nested"} = input}
      assert %{"outcome" => "completed", "schema_id" => "result", "payload" => ^payload} = input
      assert view(engine).slots[{1, 0}].outcome == "completed"
      assert unit_state(c).slots[{1, 0}][:actual] == nil
      assert unit_state(c).slots[{2, 0}][:actual] == nil
      assert wait_for(engine, &(&1.outcome == :completed)).outcome == :completed
      assert [_] = outcome_records(c, "nested")
      refute Enum.any?(journal(c), &match?({:nested_actual, _, _, _, _}, &1))
    end
  end

  describe "unknown_is_not_zero" do
    test "the lost reservation and the parent share stay held, nothing is committed, and the next action is out of budget" do
      payload = %{"choice" => "kept"}

      {c, bindings} =
        lost_setup(lost_child(payload), [request([action("next", "local_work")])],
          budget: %{cap: 10, unit: "credits", id: "budget", incarnation: "sealed"}
        )

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, _lost, _}
      assert budget_status(c, "root") == %{committed: 0, reserved: 10}
      assert budget_status(c, "1:0") == %{committed: 0, reserved: 1}

      engine = restart(c, engine, bindings: bindings)
      wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
      # The child Budget still holds the lost action, the parent Budget the share.
      assert budget_status(c, "1:0") == %{committed: 0, reserved: 1}
      assert budget_status(c, "root") == %{committed: 0, reserved: 10}
      assert unit_state(c).slots[{1, 0}][:actual] == nil
      # No room beside the share: the next action is refused as with a known cost of that size.
      assert wait_for(engine, &(&1.slots[{3, 0}] != nil)).slots[{3, 0}].outcome == "out_of_budget"
    end
  end

  defp bounded(fun, ms \\ 3_000) do
    task = Task.async(fun)

    case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, reply} -> reply
      _ -> flunk("the call did not return in #{ms} ms")
    end
  end

  defp settled?(view, action_id),
    do: Enum.any?(view.slots, fn {_, s} -> s.action_id == action_id and s.phase == :settled end)

  defp slot_by(view, action_id),
    do: Enum.find_value(view.slots, fn {_, s} -> if s.action_id == action_id, do: s end)

  describe "no_second_outcome" do
    test "inputs and a second restart write no further outcome or actual for the parent" do
      payload = %{"choice" => "kept"}
      chain = for n <- 1..4, do: request([action("a#{n}", "local_work")])
      {c, bindings} = lost_setup(lost_child(payload), chain)
      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, _lost, _}
      engine = restart(c, engine, bindings: bindings)
      wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
      # Open slots of the Run make progress in the drain that settled the parent.
      wait_for(engine, &settled?(&1, "a4"))
      assert [_] = outcome_records(c, "nested")

      for n <- 1..3,
          do: assert({:ok, :applied} = RunEngine.input(engine, "wake-#{n}", wake(), verified()))

      assert [_] = outcome_records(c, "nested")
      refute Enum.any?(journal(c), &match?({:nested_actual, _, _, _, _}, &1))

      before = %{
        view: view(engine),
        root: budget_status(c, "root"),
        child: budget_status(c, "1:0"),
        records: length(rows(c)),
        slot: unit_state(c).slots[{1, 0}]
      }

      engine = restart(c, engine, bindings: bindings)

      assert %{
               view: view(engine),
               root: budget_status(c, "root"),
               child: budget_status(c, "1:0"),
               records: length(rows(c)),
               slot: unit_state(c).slots[{1, 0}]
             } == before

      assert [_] = outcome_records(c, "nested")
      refute Enum.any?(journal(c), &match?({:nested_actual, _, _, _, _}, &1))
    end
  end

  describe "loss_two_levels_down" do
    test "a lost Effect in a grandchild gives an unknown actual at each level, and each level keeps its reservation" do
      payload = %{"choice" => "inner"}

      {c, bindings} =
        nested_setup(
          %{
            "nested" => [
              request([action("inner", "nested_callable")]),
              {:finish_with_seen, "mid"}
            ],
            "inner" => lost_child(payload)
          },
          pattern:
            {TestPattern, :scripted,
             %{
               name: "root",
               script: [
                 request([action("nested", "nested_callable")]),
                 request([finish_action("root-done", %{"action_id" => "nested"})])
               ]
             }}
        )

      bindings =
        Map.update!(bindings, "nested_callable", fn binding ->
          %{
            binding
            | facts: fn a ->
                facts = binding.facts.(a)
                if a["id"] == "inner", do: %{facts | estimate: 5}, else: facts
              end
          }
        end)

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, _lost, _}
      engine = restart(c, engine, bindings: bindings)
      wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
      view = wait_for(engine, &(&1.outcome == :completed))

      # The slot of the grandchild's parent, inside the child, and the slot of the child, in the root.
      assert view.slots[{2, 0}].outcome == "completed"
      assert view.slots[{1, 0}].outcome == "completed"
      state = unit_state(c)
      assert state.slots[{2, 0}][:actual] == nil
      assert state.slots[{1, 0}][:actual] == nil
      assert budget_status(c, "2:0") == %{committed: 0, reserved: 1}
      assert budget_status(c, "1:0") == %{committed: 0, reserved: 5}
      assert budget_status(c, "root") == %{committed: 0, reserved: 10}
      refute Enum.any?(journal(c), &match?({:nested_actual, _, _, _, _}, &1))
    end
  end

  describe "parent_settled_closes_child" do
    test "expired_parent_closes_its_child" do
      {c, bindings} =
        nested_setup(%{"nested" => [request([action("work", "tool_call")])]})

      # The parent's deadline is before the child's open slot's deadline, so only
      # the parent expires at the clock below while the child slot stays open.
      bindings =
        Map.update!(bindings, "nested_callable", fn binding ->
          %{
            binding
            | facts: fn a ->
                facts = binding.facts.(a)
                if a["id"] == "nested", do: %{facts | deadline_ms: 20_000}, else: facts
              end
          }
        end)

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}
      assert_receive {:pattern_input, "nested", %{"kind" => "start"}}
      assert %{phase: :running} = view(engine).slots[{1, 0}]
      assert %{phase: :running} = view(engine).slots[{2, 0}]
      refute unit_state(c).control.callables["1:0"].closed

      # The parent passes its deadline: the first input at or after it settles the
      # parent expired, and the child callable closes in the same step.
      Agent.update(c.clock, fn _ -> 25_000 end)
      assert {:ok, :applied} = RunEngine.input(engine, "expire", wake(), verified())

      assert %{phase: :settled, outcome: "expired"} = view(engine).slots[{1, 0}]
      callables = unit_state(c).control.callables
      assert callables["1:0"].closed == true
      refute Map.has_key?(callables["1:0"], :state)
      assert callables["root"].closed == false

      # The child's open slot is still open and settles by its own rules; the
      # child's pattern gets no more inputs.
      assert %{phase: :running} = view(engine).slots[{2, 0}]
      refute_receive {:pattern_input, "nested", _}, 100

      send(provider, {:result, %{}})
    end

    test "child_cost_still_reaches_the_parent" do
      {c, bindings} =
        nested_setup(%{"nested" => [request([action("work", "tool_call")])]})

      bindings =
        Map.update!(bindings, "nested_callable", fn binding ->
          %{
            binding
            | facts: fn a ->
                facts = binding.facts.(a)
                if a["id"] == "nested", do: %{facts | deadline_ms: 20_000}, else: facts
              end
          }
        end)

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}
      Agent.update(c.clock, fn _ -> 25_000 end)
      assert {:ok, :applied} = RunEngine.input(engine, "expire", wake(), verified())
      assert %{phase: :settled, outcome: "expired"} = view(engine).slots[{1, 0}]
      assert unit_state(c).control.callables["1:0"].closed == true

      # The child's open slot settles by its own outcome with a known actual; the
      # closed child cost is then known and the parent gets its actual once.
      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "child-done",
                 result("work"),
                 verified(%{occurrence: {2, 0}, actual: 3, dispatch: "dispatched"})
               )

      assert %{phase: :settled} = view(engine).slots[{2, 0}]
      assert Enum.any?(journal(c), &match?({:nested_actual, {1, 0}, _, _, _}, &1))
      assert unit_state(c).slots[{1, 0}].actual == 3

      send(provider, {:result, %{}})
    end

    test "child_cost_final_unknown_gives_the_parent_no_actual" do
      {c, bindings} =
        nested_setup(%{"nested" => [request([action("work", "tool_call")])]})

      bindings =
        Map.update!(bindings, "nested_callable", fn binding ->
          %{
            binding
            | facts: fn a ->
                facts = binding.facts.(a)
                if a["id"] == "nested", do: %{facts | deadline_ms: 20_000}, else: facts
              end
          }
        end)

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}
      Agent.update(c.clock, fn _ -> 25_000 end)
      assert {:ok, :applied} = RunEngine.input(engine, "expire", wake(), verified())
      assert unit_state(c).control.callables["1:0"].closed == true

      # The child's open slot ends unknown (a lost outcome): the closed child cost is
      # final unknown, so the parent keeps no actual and no nested_actual is written.
      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "child-lost",
                 Map.put(result("work"), "outcome", "unknown"),
                 verified(%{occurrence: {2, 0}, dispatch: "unknown"})
               )

      assert %{phase: :settled} = view(engine).slots[{2, 0}]
      assert unit_state(c).slots[{1, 0}][:actual] == nil
      refute Enum.any?(journal(c), &match?({:nested_actual, {1, 0}, _, _, _}, &1))

      send(provider, {:result, %{}})
    end

    test "two_levels_close" do
      {c, bindings} =
        nested_setup(%{
          "nested" => [request([action("inner", "nested_callable")])],
          "inner" => [request([action("work", "tool_call")])]
        })

      bindings =
        Map.update!(bindings, "nested_callable", fn binding ->
          %{
            binding
            | facts: fn a ->
                facts = binding.facts.(a)
                if a["id"] == "nested", do: %{facts | deadline_ms: 20_000}, else: facts
              end
          }
        end)

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}
      assert %{phase: :running} = view(engine).slots[{1, 0}]
      assert %{phase: :running} = view(engine).slots[{2, 0}]
      assert %{phase: :running} = view(engine).slots[{3, 0}]

      Agent.update(c.clock, fn _ -> 25_000 end)
      assert {:ok, :applied} = RunEngine.input(engine, "expire", wake(), verified())

      assert %{phase: :settled, outcome: "expired"} = view(engine).slots[{1, 0}]
      callables = unit_state(c).control.callables
      # The child callable and the grandchild callable close in the same step.
      assert callables["1:0"].closed == true
      assert callables["2:0"].closed == true
      refute Map.has_key?(callables["2:0"], :state)
      assert callables["root"].closed == false

      # The grandchild's open slot settles by its own rules.
      assert %{phase: :running} = view(engine).slots[{3, 0}]

      send(provider, {:result, %{}})
    end

    test "over_cap_parent_closes_its_child" do
      {c, bindings} =
        nested_setup(
          %{
            "nested" => [
              request([action("a", "local_work")]),
              request([action("b", "local_work")])
            ]
          },
          request_cap: 2
        )

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)

      # The child's second request is over the cap: the running parent is refused
      # out_of_budget and its child callable closes with it.
      v = wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
      assert v.slots[{1, 0}].outcome == "out_of_budget"
      callables = unit_state(c).control.callables
      assert callables["1:0"].closed == true
      refute Map.has_key?(callables["1:0"], :state)
      assert callables["root"].closed == false
    end

    test "room_comes_back" do
      # Enough open children at the state bound that one more nested start does not
      # fit; expiring one parent closes its child and the freed reserve admits it.
      # One request starts every parent in parallel; each holds the default state
      # bound while open. Child "a" asks for the spare start after its held call
      # completes; child "victim" expires first and frees its reserve.
      ids = bound_ids(31)
      all_ids = ["a", "victim" | ids]

      {c, engine, _bindings} =
        bound_run(all_ids,
          scripts: %{
            "a" => [
              request([action("hold-a", "tool_call")]),
              request([action("late", "nested_callable")])
            ],
            "late" => [:wait]
          },
          extra: ["late"],
          estimates: %{"a" => 100},
          deadlines: %{"victim" => 10_000}
        )

      # Every kept child holds the state bound; control has no room for one more.
      state = unit_state(c)
      kept = kept_ids(c, all_ids)
      assert length(kept) >= 1
      assert control_headroom(state) < 65_536

      # Expire the victim: its child callable closes in the same step and the
      # reserve of its state bound leaves control.
      Agent.update(c.clock, fn _ -> 15_000 end)
      assert {:ok, :applied} = RunEngine.input(engine, "expire", wake(), verified())

      victim_callable = callable_of(c, "victim")
      assert unit_state(c).control.callables[victim_callable].closed == true
      refute Map.has_key?(unit_state(c).control.callables[victim_callable], :state)

      headroom_after = control_headroom(unit_state(c))
      assert headroom_after >= 65_536

      # Child "a" completes its held call and asks for the spare start: the room
      # of the victim has come back and it is kept.
      assert {:ok, :applied} = bounded(fn -> cost_known(c, engine, "hold-a") end, 60_000)

      wait_unit(
        c,
        fn s -> Enum.any?(s.slots, fn {_, sl} -> sl.action_id == "late" end) end,
        2_000
      )

      late = callable_of(c, "late")
      wait_unit(c, fn s -> Map.has_key?(s.control.callables, late) end, 2_000)

      state = unit_state(c)
      assert state.control.callables[late].state_bytes == 65_536
      assert state.control.callables[late].closed == false
      assert state.slots[slot_key(c, "late")].phase == :running

      bound_holds!(c)
    end
  end

  describe "still_waits_for_a_cost_that_can_come" do
    test "a child with a slot still open does not settle its parent; the result then gives the exact amount" do
      {c, bindings} =
        lost_setup([request([action("slow", "tool_call"), finish_action("done")])], [])

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}
      assert unit_state(c).control.callables["1:0"].closed
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 100
      assert view(engine).slots[{1, 0}].phase == :running

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "child-actual",
                 result("slow"),
                 verified(%{occurrence: {2, 0}, actual: 5, dispatch: "dispatched"})
               )

      assert_receive {:pattern_input, "root", %{"action_id" => "nested", "outcome" => "completed"}}
      assert unit_state(c).slots[{1, 0}].actual == 5
      assert budget_status(c, "root") == %{committed: 5, reserved: 0}
      send(provider, {:result, %{}})
    end

    test "a settled Resource action whose cost the cursor has not settled keeps the parent waiting" do
      open =
        action("open", "resource_open", %{
          "run_id" => "run",
          "resource_name" => "document",
          "data" => %{}
        })

      c =
        fixture(
          pattern:
            {TestPattern, :step, %{requests: [request([action("nested", "nested_callable")])]}}
        )

      {owner, bindings} =
        resource(c, :stay, %{
          budget_id: "nested-nested",
          unit: "credits",
          cost_ref: "2:0",
          generation: {"sealed", 1}
        })

      base = bindings["nested_callable"]

      bindings =
        Map.put(bindings, "nested_callable", %{
          base
          | facts: fn a -> %{base.facts.(a) | estimate: 5, deadline_ms: 55_000} end,
            nested: fn a ->
              %{
                base.nested.(a)
                | initial_state: %{requests: [request([open, finish_action("done")])]}
              }
            end
        })

      engine = start(c, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "opened",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      assert {:ok, :applied} = RunEngine.input(engine, "consume-open", wake(), verified())
      # The child is closed and its Resource action settled; the cost is not settled yet.
      assert unit_state(c).control.callables["1:0"].closed
      assert slot_by(view(engine), "open").phase == :settled
      assert unit_state(c).slots[{2, 0}][:actual] == nil
      assert view(engine).slots[{1, 0}].phase == :running
      assert {:ok, _} = Elzoo.RunResource.command(owner, %{id: "close", at_ms: 3_000, body: :pause})
      Agent.update(c.clock, fn _ -> 40_000 end)

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{id: "expiry", at_ms: 40_000, body: :tick})

      assert {:ok, :applied} = RunEngine.input(engine, "consume-close", wake(), verified())
      assert_receive {:effect_started, closing, _}
      assert view(engine).slots[{1, 0}].phase == :running

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "closed",
                 at_ms: 40_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "cleanup"],
                    {:completed, %{opened_at_ms: 2_000, closed_at_ms: 40_000}}}
               })

      assert {:ok, :applied} = RunEngine.input(engine, "consume-actual", wake(), verified())
      assert budget_status(c, "1:0", 40_000) == %{committed: 1, reserved: 0}
      assert view(engine).slots[{1, 0}].phase == :settled
      assert unit_state(c).slots[{1, 0}].actual == 1
      send(opening, {:result, %{}})
      send(closing, {:result, %{}})
    end
  end

  describe "finish_rules_hold" do
    test "a finish in another schema gives nested_result_invalid with an unknown actual" do
      {c, bindings} =
        lost_setup(
          [
            request([
              action("lost", "tool_call"),
              finish_action("done", %{"secret" => "child-body"}, "message", 1)
            ])
          ],
          []
        )

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, _lost, _}
      engine = restart(c, engine, bindings: bindings)
      wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
      assert_receive {:pattern_input, "root", %{"action_id" => "nested"} = input}
      assert input["outcome"] == "failed"
      assert input["payload"]["reason"] == "nested_result_invalid"
      refute inspect(input) =~ "child-body"
      assert view(engine).slots[{1, 0}].outcome == "failed"
      assert unit_state(c).slots[{1, 0}][:actual] == nil
      assert budget_status(c, "root") == %{committed: 0, reserved: 10}
    end

    test "a child that settles with no admitted finish gives nested_completed with an unknown actual" do
      {c, bindings} =
        lost_setup([request([action("lost", "tool_call")])], [], request_cap: 2)

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, _lost, _}
      engine = restart(c, engine, bindings: bindings)
      assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
      wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
      assert view(engine).slots[{1, 0}].outcome == "completed"
      assert [input] = outcome_records(c, "nested")
      assert input["payload"]["reason"] == "nested_completed"
      assert unit_state(c).slots[{1, 0}][:actual] == nil
      assert budget_status(c, "root") == %{committed: 0, reserved: 10}
    end
  end

  describe "local_work_closed_without_a_budget_step" do
    test "a child whose local work is closed at an Attempt change settles its parent as unknown, with no actual and no outcome record" do
      parent = self()
      script = [request([action("work", "local_work"), finish_action("done")])]
      {c, bindings} = lost_setup(script, [])

      bindings =
        Map.update!(
          bindings,
          "local_work",
          &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
        )

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:local_started, task}
      assert unit_state(c).control.callables["1:0"].closed

      assert {:ok, :applied} =
               bounded(fn ->
                 RunEngine.control(
                   engine,
                   "attempt-change",
                   %{kind: :begin_attempt, attempt_id: "second"},
                   verified()
                 )
               end)

      view = view(engine)
      assert view.attempt_id == "second"
      assert view.slots[{2, 0}].outcome == "failed"
      # close_local settled the slot with no Budget step: no reservation field, no actual,
      # and the Budget of the child still holds the entry.
      state = unit_state(c)
      refute Map.has_key?(state.slots[{2, 0}], :reservation)
      refute Map.has_key?(state.slots[{2, 0}], :actual)
      assert budget_status(c, "1:0") == %{committed: 0, reserved: 1}
      # The parent of the old Attempt is settled by the change itself, in the run_view fold
      # step: the child cost is final unknown, so no actual and the root Budget keeps the share.
      assert view.slots[{1, 0}].phase == :settled
      assert view.slots[{1, 0}].outcome == "unknown"
      assert state.slots[{1, 0}][:actual] == nil
      assert budget_status(c, "root") == %{committed: 0, reserved: 10}
      # No protocol record is written for the parent.
      assert outcome_records(c, "nested") == []
      count = length(rows(c))

      engine = restart(c, engine, bindings: bindings)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      assert budget_status(c, "root") == %{committed: 0, reserved: 10}
      assert outcome_records(c, "nested") == []
      assert length(rows(c)) == count
      send(task, :finish)
    end

    test "an expired parent whose child later closes with a lost cost stays as settled and the Run goes on" do
      # ELZ-241: the child callable closes when the parent settles, so its pattern
      # asks for no finish; its open slot still settles by its own rule.
      script = [request([action("lost", "tool_call")])]

      {c, bindings} = lost_setup(script, [request([action("after", "local_work")])])

      bindings =
        Map.update!(bindings, "nested_callable", fn binding ->
          %{binding | facts: fn a -> %{binding.facts.(a) | deadline_ms: 10_000} end}
        end)

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, _lost, _}
      Agent.update(c.clock, fn _ -> 10_000 end)
      assert {:ok, :applied} = RunEngine.input(engine, "expire", wake(), verified())
      assert view(engine).slots[{1, 0}].outcome == "expired"
      expired = unit_state(c).slots[{1, 0}]
      assert expired[:actual] == nil

      engine = restart(c, engine, bindings: bindings)
      wait_for(engine, &(&1.slots[{2, 0}][:phase] == :settled))
      assert unit_state(c).control.callables["1:0"].closed
      assert view(engine).slots[{1, 0}].outcome == "expired"
      assert unit_state(c).slots[{1, 0}] == expired
      assert outcome_records(c, "nested") == []
      refute Enum.any?(journal(c), &match?({:nested_actual, _, _, _, _}, &1))
      # No finish was ever asked: the child pattern got no more inputs after the close.
      refute settled?(view(engine), "done")
      # The next work of the Run goes on: the root asks for it and it settles.
      assert {:ok, :applied} = RunEngine.input(engine, "wake-after", wake(), verified())
      wait_for(engine, &settled?(&1, "after"))
      assert unit_state(c).slots[{1, 0}] == expired
      assert outcome_records(c, "nested") == []
    end
  end

  describe "expired_reservation_is_still_unknown" do
    test "a lost Effect whose deadline passed before the child finished gives the parent no actual, at any clock" do
      payload = %{"choice" => "kept"}

      # The child waits for a person after the loss and finishes after the deadline of the
      # lost Effect: the finish asks the Budget of the child at that later clock, which
      # sweeps the lost entry to Expired in the durable state.
      script = [
        request([action("lost", "tool_call")]),
        request([action("hold", "ask_person")]),
        request([finish_action("done", payload)])
      ]

      {c, bindings} = lost_setup(script, [])

      bindings =
        bindings
        |> Map.update!("nested_callable", fn binding ->
          %{binding | facts: fn a -> %{binding.facts.(a) | deadline_ms: 55_000} end}
        end)
        |> Map.update!("tool_call", fn binding ->
          %{
            binding
            | facts: fn a ->
                facts = binding.facts.(a)
                %{facts | deadline_ms: 20_000, intent: %{facts.intent | deadline_ms: 20_000}}
              end
          }
        end)

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, _lost, _}
      engine = restart(c, engine, bindings: bindings)
      wait_for(engine, &(&1.slots[{3, 0}] != nil))
      assert view(engine).slots[{2, 0}].outcome == "unknown"
      assert view(engine).slots[{1, 0}].phase == :running
      Agent.update(c.clock, fn _ -> 25_000 end)

      answer = %{
        "type" => "input",
        "version" => 1,
        "kind" => "person_answer",
        "action_id" => "hold",
        "person_id" => "person",
        "schema_id" => "message",
        "schema_version" => 1,
        "payload" => %{}
      }

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "person-answer",
                 answer,
                 verified(%{occurrence: {3, 0}, verified_person: "person", actual: 0})
               )

      wait_for(engine, &(&1.slots[{1, 0}][:phase] == :settled))
      assert view(engine).slots[{1, 0}].outcome == "completed"
      assert unit_state(c).slots[{1, 0}][:actual] == nil
      # The lost entry is Expired: it left `reserved` and nothing was committed for it.
      assert budget_status(c, "1:0", 25_000) == %{committed: 0, reserved: 0}
      assert budget_status(c, "root", 25_000) == %{committed: 0, reserved: 10}

      record = fn engine ->
        %{
          view: view(engine),
          slot: unit_state(c).slots[{1, 0}],
          records: length(rows(c)),
          budgets: for(id <- ["root", "1:0"], into: %{}, do: {id, budget_status(c, id)})
        }
      end

      first = record.(engine)
      engine = restart(c, engine, bindings: bindings)
      assert record.(engine) == first
      Agent.update(c.clock, fn _ -> 58_000 end)
      engine = restart(c, engine, bindings: bindings)
      assert record.(engine) == first
      assert [_] = outcome_records(c, "nested")
      refute Enum.any?(journal(c), &match?({:nested_actual, _, _, _, _}, &1))
    end
  end

  describe "no_loop_for_a_parent_that_cannot_settle" do
    # The root finishes in the same request that starts the child: the Run is terminal
    # and the parent slot, still running, can no longer take an outcome.
    defp finishing_root(child_script) do
      root = [
        request([action("src", "local_work")]),
        request([
          action("nested", "nested_callable"),
          finish_action("root-done", %{"action_id" => "src"})
        ])
      ]

      nested_setup(%{"nested" => child_script},
        pattern: {TestPattern, :scripted, %{name: "root", script: root}}
      )
    end

    test "a child with a known cost: the call returns and no record is written for the parent" do
      {c, bindings} = finishing_root([])
      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = bounded(fn -> send_input(engine) end)
      view = bounded(fn -> wait_for(engine, &(&1.outcome == :completed)) end, 5_000)
      assert slot_by(view, "nested").phase == :settled
      assert slot_by(view, "nested").outcome == "unknown"
      assert unit_state(c).slots[key_of(view, "nested")].actual == 0
      assert outcome_records(c, "nested") == []

      assert {:ok, :applied} =
               bounded(fn -> RunEngine.input(engine, "wake", wake(), verified()) end)

      assert outcome_records(c, "nested") == []
    end

    test "a child with an unknown cost: the call returns and no record is written for the parent" do
      parent = self()
      script = [request([action("work", "local_work"), finish_action("done")])]
      {c, bindings} = lost_setup(script, [])

      bindings =
        Map.update!(
          bindings,
          "local_work",
          &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
        )

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = bounded(fn -> send_input(engine) end)
      assert_receive {:local_started, task}

      assert {:ok, :applied} =
               bounded(fn ->
                 RunEngine.control(
                   engine,
                   "attempt-change",
                   %{kind: :begin_attempt, attempt_id: "second"},
                   verified()
                 )
               end)

      assert slot_by(view(engine), "work").outcome == "failed"
      assert slot_by(view(engine), "nested").phase == :settled
      assert slot_by(view(engine), "nested").outcome == "unknown"

      assert {:ok, :applied} =
               bounded(fn ->
                 RunEngine.input(engine, "wake", wake(), verified(%{attempt_id: "second"}))
               end)

      assert outcome_records(c, "nested") == []
      send(task, :finish)
    end
  end

  # ELZ-210 helpers. The root starts the nested parents (action id => deadline of the
  # parent slot) and a blocked local_work "src"; each child asks one tool call that stays
  # open. The engine clock is 2,000. After "src" the root asks one request too many: the
  # request-cap stop with budget_rule :finish makes the Run terminal, and the stop retains
  # the open parents and tool calls.
  # `owner` gives the Run owner that the engine talks to (the fixture's own by default).
  defp retained_run(parents, owner \\ & &1.run) do
    test_pid = self()
    ids = parents |> Map.keys() |> Enum.sort()

    root = [
      request(Enum.map(ids, &action(&1, "nested_callable")) ++ [action("src", "local_work")]),
      request([action("excess", "local_work")])
    ]

    children = Map.new(ids, fn id -> {id, [request([action("tool-" <> id, "tool_call")])]} end)

    {c, bindings} =
      nested_setup(children,
        pattern: {TestPattern, :scripted, %{name: "root", script: root}},
        request_cap: length(ids) + 1
      )

    bindings =
      bindings
      |> Map.update!("nested_callable", fn binding ->
        %{
          binding
          | facts: fn a ->
              %{binding.facts.(a) | deadline_ms: Map.fetch!(parents, a["id"])}
            end
        }
      end)
      |> Map.update!("tool_call", fn binding ->
        %{
          binding
          | facts: fn a ->
              facts = binding.facts.(a)
              %{facts | deadline_ms: 40_000, intent: %{facts.intent | deadline_ms: 40_000}}
            end
        }
      end)
      |> Map.update!(
        "local_work",
        &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [test_pid, a["payload"]]} end)
      )

    engine = start(c, bindings: bindings, run_owner: owner.(c))
    assert {:ok, :applied} = bounded(fn -> send_input(engine) end, 20_000)
    for _ <- ids, do: assert_receive({:effect_started, _provider, _}, 5_000)
    assert_receive {:local_started, task}, 5_000
    send(task, :finish)

    view =
      bounded(fn -> wait_for(engine, &(&1.outcome == :out_of_budget), 1_000) end, 20_000)

    assert view.generation_closed
    assert Enum.all?(ids, &(slot_by(view, &1).phase == :running))
    assert Enum.all?(ids, &(slot_by(view, "tool-" <> &1).phase == :running))
    {c, bindings, engine, view}
  end

  # A restart with an explicit limit on the start: `start_supervised!` waits for ever.
  defp bounded_restart(c, engine, overrides) do
    GenServer.stop(engine)
    stop_settled_unit!(c.directory, c.prefix)
    Agent.update(c.host_mode, fn _ -> :recover end)
    opts = Keyword.merge(c.opts, overrides)

    case GenServer.start(RunEngine, opts, Keyword.take(opts, [:name]) ++ [timeout: 60_000]) do
      {:ok, engine} ->
        on_exit(fn -> if Process.alive?(engine), do: GenServer.stop(engine) end)
        engine

      other ->
        flunk("the restart did not return in 60,000 ms: #{inspect(other)}")
    end
  end

  defp key_of(view, action_id),
    do: Enum.find_value(view.slots, fn {key, s} -> if s.action_id == action_id, do: key end)

  # Each record of the journal whose occurrence is `key`, and the outcome records that the
  # engine wrote for the action `action_id`.
  defp records_of(c, action_id, key) do
    {outcome_records(c, action_id), Enum.filter(journal(c), &(occurrence_of(&1) == key))}
  end

  defp occurrence_of({:protocol, _, _, _, _, _, occurrence, _}), do: occurrence
  defp occurrence_of({_kind, occurrence, _, _, _}), do: occurrence

  # The real result of the tool call `action_id`, with an actual, as an input.
  defp child_result(engine, view, action_id, actual) do
    bounded(
      fn ->
        RunEngine.input(
          engine,
          "result-" <> action_id,
          result(action_id),
          verified(%{occurrence: key_of(view, action_id), actual: actual, dispatch: "dispatched"})
        )
      end,
      20_000
    )
  end

  # The view without `classification`, which names the last input and so differs after a wake.
  defp stable(view), do: Map.delete(view, :classification)

  defp wake_once(engine) do
    assert {:ok, :applied} =
             bounded(fn -> RunEngine.input(engine, "wake", wake(), verified()) end, 20_000)
  end

  describe "start_returns_with_an_expired_retained_parent" do
    test "a restart after the deadline of a retained parent returns; the parent is closed as unknown and the lost tool call is unknown" do
      {c, bindings, engine, before} = retained_run(%{"nested" => 10_000})
      parent = key_of(before, "nested")
      tool = key_of(before, "tool-nested")
      Agent.update(c.clock, fn _ -> 15_000 end)

      engine = bounded_restart(c, engine, bindings: bindings)
      view = view(engine)
      assert view.outcome == :out_of_budget
      assert slot_by(view, "nested").phase == :settled
      assert slot_by(view, "nested").outcome == "unknown"
      assert slot_by(view, "tool-nested").phase == :settled
      assert slot_by(view, "tool-nested").outcome == "unknown"
      assert unit_state(c).slots[tool][:actual] == nil
      assert unit_state(c).slots[parent].phase == :settled
      assert unit_state(c).slots[parent].outcome == "unknown"
      assert unit_state(c).slots[parent][:actual] == nil
      assert outcome_records(c, "nested") == []
    end
  end

  describe "input_returns_with_an_expired_retained_parent" do
    test "the real result of a child tool call after the deadline of its parent returns applied; the parent is closed as unknown with the child amount" do
      {c, _bindings, engine, before} = retained_run(%{"nested" => 10_000})
      parent = key_of(before, "nested")
      tool = key_of(before, "tool-nested")
      Agent.update(c.clock, fn _ -> 15_000 end)

      assert {:ok, :applied} = child_result(engine, before, "tool-nested", 5)
      view = view(engine)
      assert slot_by(view, "tool-nested").phase == :settled
      assert unit_state(c).slots[tool].actual == 5
      assert budget_status(c, "1:0", 15_000) == %{committed: 5, reserved: 0}
      assert slot_by(view, "nested").phase == :settled
      assert slot_by(view, "nested").outcome == "unknown"
      assert unit_state(c).slots[parent].phase == :settled
      assert unit_state(c).slots[parent].outcome == "unknown"
      assert unit_state(c).slots[parent][:actual] == 5
      assert outcome_records(c, "nested") == []
    end
  end

  describe "nothing_more_is_written" do
    test "after the restart: one more input and one more restart leave the records of the parent and the view as they were" do
      {c, bindings, engine, before} = retained_run(%{"nested" => 10_000})
      parent = key_of(before, "nested")
      Agent.update(c.clock, fn _ -> 15_000 end)
      engine = bounded_restart(c, engine, bindings: bindings)
      assert slot_by(view(engine), "nested").phase == :settled
      assert slot_by(view(engine), "nested").outcome == "unknown"
      view = view(engine)
      records = records_of(c, "nested", parent)
      assert {[], [_ | _]} = records

      wake_once(engine)
      assert stable(view(engine)) == stable(view)
      assert records_of(c, "nested", parent) == records

      engine = bounded_restart(c, engine, bindings: bindings)
      assert stable(view(engine)) == stable(view)
      assert records_of(c, "nested", parent) == records
      assert slot_by(view(engine), "nested").phase == :settled
    end

    test "after the result: one more input and one more restart leave the records of the parent and the view as they were" do
      {c, bindings, engine, before} = retained_run(%{"nested" => 10_000})
      parent = key_of(before, "nested")
      Agent.update(c.clock, fn _ -> 15_000 end)
      assert {:ok, :applied} = child_result(engine, before, "tool-nested", 5)
      view = view(engine)
      records = records_of(c, "nested", parent)
      assert {[], [_ | _]} = records
      assert slot_by(view, "nested").phase == :settled
      assert slot_by(view, "nested").outcome == "unknown"
      assert unit_state(c).slots[parent][:actual] == 5

      wake_once(engine)
      assert stable(view(engine)) == stable(view)
      assert records_of(c, "nested", parent) == records

      engine = bounded_restart(c, engine, bindings: bindings)
      assert stable(view(engine)) == stable(view)
      assert records_of(c, "nested", parent) == records
      assert slot_by(view(engine), "nested").phase == :settled
    end
  end

  describe "retained_parent_before_its_deadline_settles" do
    test "the same Run with the clock before the deadline: the parent settles completed with the committed child amount" do
      {c, _bindings, engine, before} = retained_run(%{"nested" => 10_000})
      parent = key_of(before, "nested")
      Agent.update(c.clock, fn _ -> 5_000 end)

      assert {:ok, :applied} = child_result(engine, before, "tool-nested", 5)
      view = view(engine)
      assert slot_by(view, "nested").phase == :settled
      assert slot_by(view, "nested").outcome == "completed"
      assert unit_state(c).slots[parent].actual == 5
      assert [_] = outcome_records(c, "nested")
      assert view.outcome == :out_of_budget
    end
  end

  describe "other_work_goes_on" do
    test "a retained parent past its deadline does not hold back a later parent: the second settles, the first is closed as unknown" do
      {c, _bindings, engine, before} = retained_run(%{"nested1" => 10_000, "nested2" => 40_000})
      first = key_of(before, "nested1")
      second = key_of(before, "nested2")
      Agent.update(c.clock, fn _ -> 15_000 end)

      assert {:ok, :applied} = child_result(engine, before, "tool-nested1", 3)
      assert {:ok, :applied} = child_result(engine, before, "tool-nested2", 4)

      view = view(engine)
      assert slot_by(view, "nested2").phase == :settled
      assert slot_by(view, "nested2").outcome == "completed"
      assert unit_state(c).slots[second].actual == 4
      assert [_] = outcome_records(c, "nested2")
      assert slot_by(view, "nested1").phase == :settled
      assert slot_by(view, "nested1").outcome == "unknown"
      assert unit_state(c).slots[first][:actual] == 3
      assert outcome_records(c, "nested1") == []
    end
  end

  # ELZ-191 helpers.
  defp change_attempt(engine, attempt \\ "second") do
    assert {:ok, :applied} =
             bounded(fn ->
               RunEngine.control(
                 engine,
                 "attempt-" <> attempt,
                 %{kind: :begin_attempt, attempt_id: attempt},
                 verified()
               )
             end)
  end

  defp tool_run(overrides \\ []) do
    fixture(
      Keyword.merge(
        [pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}],
        overrides
      )
    )
  end

  defp wait_unit(c, predicate, left \\ 400)

  defp wait_unit(c, _, 0),
    do: flunk("the durable state did not reach the expected phase: #{inspect(unit_state(c).slots)}")

  defp wait_unit(c, predicate, left) do
    if predicate.(unit_state(c)),
      do: :ok,
      else:
        (
          Process.sleep(5)
          wait_unit(c, predicate, left - 1)
        )
  end

  # A context function that stops the engine at its n-th call: it blocks (:block) or
  # suspends the Run owner and goes on (:suspend_run). The durable state is what the
  # engine had committed before.
  defp trap_context(c, at_call, mode) do
    parent = self()
    calls = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

    fn ->
      if Agent.get_and_update(calls, &{&1 + 1, &1 + 1}) == at_call do
        case mode do
          :block ->
            send(parent, {:trapped, self()})

            receive do
              :release -> :ok
            after
              30_000 -> :ok
            end

          :suspend_run ->
            :sys.suspend(c.run)
            send(parent, {:trapped, self()})
        end
      end

      Agent.get(c.context, & &1)
    end
  end

  # The engine process dies where it stands; the unit restarts as after a crash.
  defp halt_engine(c, engine) do
    ref = Process.monitor(engine)
    Process.exit(engine, :kill)
    assert_receive {:DOWN, ^ref, :process, ^engine, _}, 5_000
    stop_settled_unit!(c.directory, c.prefix)
    Agent.update(c.host_mode, fn _ -> :recover end)
  end

  defp change_attempt_down(c, attempt \\ "second") do
    {:ok, run} = Run.status(c.run, "run")

    assert {:ok, _, _} =
             Run.command(c.run, %{
               kind: :begin_attempt,
               run_id: "run",
               attempt_id: attempt,
               expected_revision: run.revision
             })
  end

  defp send_async(engine, id \\ "start") do
    spawn(fn ->
      try do
        RunEngine.input(engine, id, start_input(), verified())
      catch
        :exit, _ -> :ok
      end
    end)
  end

  defp budgets(c),
    do: for({id, _} <- unit_state(c).control.budgets, into: %{}, do: {id, budget_status(c, id)})

  defp footprint(c, engine),
    do: %{
      view: view(engine),
      slots: unit_state(c).slots,
      budgets: budgets(c),
      records: length(rows(c))
    }

  # A late result for the slot, with the Attempt of the slot and with the new one.
  defp late_results(engine, key, id) do
    for {attempt, tag} <- [{"attempt", "old"}, {"second", "new"}] do
      assert {:ok, _} =
               RunEngine.input(
                 engine,
                 "late-#{tag}-#{id}",
                 result(id),
                 verified(%{
                   attempt_id: attempt,
                   occurrence: key,
                   actual: 1,
                   dispatch: "dispatched"
                 })
               )
    end
  end

  describe "sent_slot_becomes_unknown" do
    test "a dispatched tool action becomes unknown, keeps its reservation and is never sent again" do
      c = tool_run()
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000
      before = budget_status(c, "root")
      assert before == %{committed: 0, reserved: 1}
      reservation = unit_state(c).slots[{1, 0}].reservation

      change_attempt(engine)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      slot = unit_state(c).slots[{1, 0}]
      assert slot[:actual] == nil
      assert slot.reservation == reservation
      assert budget_status(c, "root") == before
      assert view(engine).joins[1].closed

      engine = restart(c, engine, [])
      refute_receive {:effect_started, _, _}, 300
      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == before

      late_results(engine, {1, 0}, "publish")
      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == before
      refute_receive {:effect_started, _, _}, 300
      send(task, {:result, %{}})
    end

    test "a slot in reconcile becomes unknown with its reservation held" do
      c = tool_run()
      Agent.update(c.host_mode, fn _ -> :read_only end)
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert %{phase: :reconcile, reconciliation: :read_only} = view(engine).slots[{1, 0}]
      before = budget_status(c, "root")
      assert before == %{committed: 0, reserved: 1}

      change_attempt(engine)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      slot = unit_state(c).slots[{1, 0}]
      assert slot[:actual] == nil
      assert budget_status(c, "root") == before

      Agent.update(c.host_mode, fn _ -> :fresh end)
      engine = restart(c, engine, [])
      refute_receive {:effect_started, _, _}, 300
      assert unit_state(c).slots[{1, 0}] == slot
      late_results(engine, {1, 0}, "publish")
      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == before
      refute_receive {:effect_started, _, _}, 300
    end

    test "a waiting ask_person becomes unknown and a late answer changes nothing" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("ask", "ask_person")])]}}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).slots[{1, 0}].phase == :waiting
      before = budget_status(c, "root")
      assert before == %{committed: 0, reserved: 1}

      change_attempt(engine)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      slot = unit_state(c).slots[{1, 0}]
      assert slot[:actual] == nil
      assert budget_status(c, "root") == before

      engine = restart(c, engine, [])

      answer = %{
        "type" => "input",
        "version" => 1,
        "kind" => "person_answer",
        "action_id" => "ask",
        "person_id" => "person",
        "schema_id" => "message",
        "schema_version" => 1,
        "payload" => %{}
      }

      for {attempt, tag} <- [{"attempt", "old"}, {"second", "new"}] do
        assert {:ok, _} =
                 RunEngine.input(
                   engine,
                   "late-answer-#{tag}",
                   answer,
                   verified(%{
                     attempt_id: attempt,
                     occurrence: {1, 0},
                     verified_person: "person",
                     actual: 1
                   })
                 )
      end

      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == before
    end

    test "a tool action that waits for approval with a request key may have been sent: unknown, held, never sent" do
      c = tool_run()
      require_approval(c)
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).slots[{1, 0}].phase == :approval
      assert is_tuple(unit_state(c).slots[{1, 0}].request_key)
      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals
      before = budget_status(c, "root")
      assert before == %{committed: 0, reserved: 1}

      change_attempt(engine)
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      slot = unit_state(c).slots[{1, 0}]
      assert slot[:actual] == nil
      assert budget_status(c, "root") == before

      # The Run no longer knows the approval request of the older Attempt.
      assert {:error, {:run_control, {:refused, :unknown_request}}} =
               RunEngine.control(
                 engine,
                 "consent",
                 %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                 verified()
               )

      refute_receive {:effect_started, _, _}, 300
      engine = restart(c, engine, [])
      refute_receive {:effect_started, _, _}, 300
      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == before
      assert view(engine).slots[{1, 0}].outcome == "unknown"
    end
  end

  describe "unsent_slot_is_released" do
    # Held by stopping the engine process where it stands: the slot keeps the phase of its
    # last committed record; the Attempt changes while the engine is down; a new engine
    # folds the view record at its start.
    defp unsent_case(c, trap_opts, phase, reserved_before) do
      {resume_run?, engine_opts} = Keyword.pop(trap_opts, :resume_run, false)
      engine = start(c, engine_opts)
      send_async(engine)
      assert_receive {:trapped, _}, 5_000
      wait_unit(c, &(&1.slots[{1, 0}] != nil and &1.slots[{1, 0}].phase == phase))
      assert budget_status(c, "root") == %{committed: 0, reserved: reserved_before}
      halt_engine(c, engine)
      if resume_run?, do: :sys.resume(c.run)
      change_attempt_down(c)
      engine = start(c)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "refused"
      slot = unit_state(c).slots[{1, 0}]
      assert slot.actual == 0
      assert budget_status(c, "root") == %{committed: 0, reserved: 0}
      refute_receive {:effect_started, _, _}, 300
      engine = restart(c, engine, [])
      refute_receive {:effect_started, _, _}, 300
      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == %{committed: 0, reserved: 0}
      assert view(engine).slots[{1, 0}].outcome == "refused"
    end

    test "a slot in checking is refused with nothing held" do
      c = tool_run()
      parent = self()

      gate = %{
        id: "gate",
        version: 1,
        call: fn _, _ ->
          send(parent, {:trapped, self()})

          receive do
            :release -> :allow
          after
            30_000 -> :allow
          end
        end
      }

      unsent_case(c, [gate: gate], :checking, 0)
    end

    test "a slot in allowed is refused with nothing held" do
      c = tool_run()
      parent = self()
      armed = start_supervised!({Agent, fn -> true end}, id: make_ref())
      base = c.opts[:bindings]["tool_call"]

      bindings =
        Map.put(c.opts[:bindings], "tool_call", %{
          base
          | facts: fn a ->
              if Agent.get_and_update(armed, &{&1, false}) do
                send(parent, {:trapped, self()})

                receive do
                  :release -> :ok
                after
                  30_000 -> :ok
                end
              end

              base.facts.(a)
            end
        })

      unsent_case(c, [bindings: bindings], :allowed, 0)
    end

    test "a slot in authorizing is refused and its reservation is released" do
      c = tool_run()
      unsent_case(c, [context: trap_context(c, 1, :block)], :authorizing, 1)
    end

    test "a slot in refusing is refused" do
      c = tool_run()
      gate = %{id: "gate", version: 1, call: fn _, _ -> {:deny, "restricted"} end}
      unsent_case(c, [gate: gate, context: trap_context(c, 1, :block)], :refusing, 0)
    end

    test "a slot waiting for approval with no request key is refused and its reservation is released" do
      c = tool_run()
      require_approval(c)
      unsent_case(c, [context: trap_context(c, 1, :suspend_run), resume_run: true], :approval, 1)
    end

    test "a ready tool or model slot is refused, released, and never sent, also after a restart" do
      for kind <- ["tool_call", "model_call"] do
        c =
          fixture(pattern: {TestPattern, :step, %{requests: [request([action("publish", kind)])]}})

        unsent_case(c, [context: trap_context(c, 2, :block)], :ready, 1)
      end
    end

    test "a non-intent slot waiting for approval with a request key is refused and released" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("work", "local_work")])]}}
        )

      require_approval(c)
      bindings = Map.update!(c.opts[:bindings], "local_work", &%{&1 | effect_class: "publish"})
      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).slots[{1, 0}].phase == :approval
      assert is_tuple(unit_state(c).slots[{1, 0}].request_key)
      {:ok, run} = Run.status(c.run, "run")
      [%{request_key: key}] = run.approvals
      assert budget_status(c, "root") == %{committed: 0, reserved: 1}

      change_attempt(engine)
      assert view(engine).slots[{1, 0}].outcome == "refused"
      slot = unit_state(c).slots[{1, 0}]
      assert slot.actual == 0
      assert budget_status(c, "root") == %{committed: 0, reserved: 0}

      # The Run no longer knows the approval request of the older Attempt.
      assert {:error, {:run_control, {:refused, :unknown_request}}} =
               RunEngine.control(
                 engine,
                 "consent",
                 %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                 verified()
               )

      engine = restart(c, engine, bindings: bindings)
      assert unit_state(c).slots[{1, 0}] == slot
      assert view(engine).slots[{1, 0}].outcome == "refused"
      assert budget_status(c, "root") == %{committed: 0, reserved: 0}
    end
  end

  # A nested parent whose child asks `a` (a tool whose cost is known when it is settled) and
  # then `w`, an action that waits for approval: the child cannot finish before the change.
  defp known_cost_child do
    {c, bindings} =
      lost_setup(
        [
          request([action("a", "tool_call")]),
          request([action("w", "local_work"), finish_action("done")])
        ],
        []
      )

    require_approval(c)

    bindings =
      bindings
      |> Map.update!("local_work", &%{&1 | effect_class: "publish"})
      |> Map.update!("tool_call", &%{&1 | effect_class: "compute"})

    {c, bindings}
  end

  describe "nested_parent_and_child_close" do
    test "a child with a kept finish and only known costs: the parent gets the committed amount, the finish is dropped" do
      {c, bindings} = known_cost_child()
      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "a-result",
                 result("a"),
                 verified(%{occurrence: {2, 0}, actual: 5, dispatch: "dispatched"})
               )

      assert slot_by(view(engine), "w").phase == :approval
      assert slot_by(view(engine), "done").phase == :settled
      assert unit_state(c).control.callables["1:0"][:finish] != nil
      assert view(engine).slots[{1, 0}].phase == :running
      assert budget_status(c, "1:0") == %{committed: 5, reserved: 1}
      assert budget_status(c, "root") == %{committed: 0, reserved: 10}

      change_attempt(engine)
      view = view(engine)
      assert Enum.all?(view.slots, fn {_, s} -> s.phase == :settled end)
      assert slot_by(view, "w").outcome == "refused"
      assert view.slots[{1, 0}].outcome == "unknown"
      state = unit_state(c)
      assert state.slots[{1, 0}].actual === 5
      assert state.slots[{3, 0}].actual === 0
      assert state.control.callables["1:0"].closed
      refute Map.has_key?(state.control.callables["1:0"], :finish)
      assert budget_status(c, "1:0") == %{committed: 5, reserved: 0}
      assert budget_status(c, "root") == %{committed: 5, reserved: 0}
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 300
      assert outcome_records(c, "nested") == []

      engine = restart(c, engine, bindings: bindings)
      assert unit_state(c).slots[{1, 0}] == state.slots[{1, 0}]
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 300
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      send(task, {:result, %{}})
    end

    test "a child with a sent action: the parent is settled with no actual, its share stays held, the finish is dropped" do
      {c, bindings} =
        lost_setup([request([action("slow", "tool_call"), finish_action("done")])], [])

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}, 5_000
      assert unit_state(c).control.callables["1:0"][:finish] != nil
      assert view(engine).slots[{1, 0}].phase == :running

      change_attempt(engine)
      view = view(engine)
      assert Enum.all?(view.slots, fn {_, s} -> s.phase == :settled end)
      assert slot_by(view, "slow").outcome == "unknown"
      assert view.slots[{1, 0}].outcome == "unknown"
      state = unit_state(c)
      assert state.slots[{1, 0}][:actual] == nil
      assert state.control.callables["1:0"].closed
      refute Map.has_key?(state.control.callables["1:0"], :finish)
      assert budget_status(c, "1:0") == %{committed: 0, reserved: 1}
      assert budget_status(c, "root") == %{committed: 0, reserved: 10}
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 300
      assert outcome_records(c, "nested") == []
      send(provider, {:result, %{}})
    end

    test "two levels close deepest first: every level reads its closed child" do
      {c, bindings} =
        nested_setup(
          %{
            "nested" => [request([action("inner", "nested_callable")])],
            "inner" => [
              request([action("a", "tool_call")]),
              request([action("w", "local_work")])
            ]
          },
          pattern:
            {TestPattern, :scripted,
             %{name: "root", script: [request([action("nested", "nested_callable")])]}}
        )

      require_approval(c)

      bindings =
        bindings
        |> Map.update!("local_work", &%{&1 | effect_class: "publish"})
        |> Map.update!("tool_call", &%{&1 | effect_class: "compute"})

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "a-result",
                 result("a"),
                 verified(%{occurrence: {3, 0}, actual: 4, dispatch: "dispatched"})
               )

      assert slot_by(view(engine), "w").phase == :approval
      change_attempt(engine)
      view = view(engine)
      assert Enum.all?(view.slots, fn {_, s} -> s.phase == :settled end)
      state = unit_state(c)
      # The grandchild settled first: its parent read a known cost, and so did the root slot.
      assert state.slots[{2, 0}].actual === 4
      assert state.slots[{1, 0}].actual === 4
      assert budget_status(c, "2:0") == %{committed: 4, reserved: 0}
      assert budget_status(c, "1:0") == %{committed: 4, reserved: 0}
      assert budget_status(c, "root") == %{committed: 4, reserved: 0}
      send(task, {:result, %{}})
    end

    test "two levels with a sent action: every level is unknown and keeps its reservation" do
      {c, bindings} =
        nested_setup(
          %{
            "nested" => [request([action("inner", "nested_callable")])],
            "inner" => [request([action("slow", "tool_call")])]
          },
          pattern:
            {TestPattern, :scripted,
             %{name: "root", script: [request([action("nested", "nested_callable")])]}}
        )

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000
      change_attempt(engine)
      view = view(engine)
      assert Enum.all?(view.slots, fn {_, s} -> s.phase == :settled and s.outcome == "unknown" end)
      state = unit_state(c)
      assert Enum.all?(state.slots, fn {_, s} -> s[:actual] == nil end)
      assert budget_status(c, "2:0") == %{committed: 0, reserved: 1}
      assert budget_status(c, "1:0") == %{committed: 0, reserved: 10}
      assert budget_status(c, "root") == %{committed: 0, reserved: 10}
      send(task, {:result, %{}})
    end
  end

  describe "new_attempt_works" do
    test "a wake in the new Attempt asks a new request that runs to its outcome, with no open slot left" do
      c =
        tool_run(
          pattern:
            {TestPattern, :step,
             %{requests: [request([action("publish", "tool_call")]), request([action("next")])]}}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000
      change_attempt(engine)
      state = unit_state(c)

      assert Enum.all?(state.slots, fn {_, s} ->
               s.phase == :settled and not is_map_key(s, :pending_input)
             end)

      assert view(engine).phase == :active
      old = state.slots[{1, 0}]

      assert {:ok, :applied} =
               bounded(fn ->
                 RunEngine.input(engine, "wake-second", wake(), verified(%{attempt_id: "second"}))
               end)

      view = wait_for(engine, &settled?(&1, "next"), 1_000)
      assert slot_by(view, "next").outcome == "completed"
      assert slot_by(view, "next").phase == :settled
      assert unit_state(c).slots[{1, 0}] == old
      assert budget_status(c, "root") == %{committed: 1, reserved: 1}
      send(task, {:result, %{}})
    end

    test "a second change closes what the second Attempt opened and leaves the first settlements as they were" do
      c =
        tool_run(
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 request([action("publish", "tool_call")]),
                 request([action("again", "tool_call")])
               ]
             }}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, first, _}, 5_000
      change_attempt(engine)
      closed = unit_state(c).slots[{1, 0}]

      assert {:ok, :applied} =
               bounded(fn ->
                 RunEngine.input(engine, "wake-second", wake(), verified(%{attempt_id: "second"}))
               end)

      assert_receive {:effect_started, second, _}, 5_000
      assert view(engine).slots[{2, 0}].phase == :running
      assert unit_state(c).slots[{2, 0}].attempt_id == "second"
      assert budget_status(c, "root") == %{committed: 0, reserved: 2}

      change_attempt(engine, "third")
      assert view(engine).slots[{2, 0}].phase == :settled
      assert view(engine).slots[{2, 0}].outcome == "unknown"
      assert unit_state(c).slots[{1, 0}] == closed
      assert budget_status(c, "root") == %{committed: 0, reserved: 2}
      engine = restart(c, engine, [])
      refute_receive {:effect_started, _, _}, 300
      assert unit_state(c).slots[{1, 0}] == closed
      assert view(engine).attempt_id == "third"
      send(first, {:result, %{}})
      send(second, {:result, %{}})
    end
  end

  describe "run_ends_and_unit_configures" do
    test "after the change the Run ends and a new Run with another id configures on the same unit" do
      c = tool_run()
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000
      change_attempt(engine)
      {:ok, run} = Run.status(c.run, "run")

      assert {:ok, _, _} =
               Run.command(c.run, %{
                 kind: :complete,
                 run_id: "run",
                 attempt_id: "second",
                 outcome: :failed,
                 reason: "test",
                 evidence_ref: nil,
                 expected_revision: run.revision
               })

      engine = restart(c, engine, [])
      assert view(engine).phase == :terminal
      assert view(engine).outcome == :failed
      GenServer.stop(engine)
      {:ok, ended} = Run.status(c.run, "run")

      assert {:ok, revision, _} =
               Run.command(c.run, %{
                 kind: :create,
                 run_id: "period-two",
                 operation_id: "operation-two",
                 provider_refs: %{},
                 expected_revision: ended.revision
               })

      assert {:ok, _, _} =
               Run.command(c.run, %{
                 kind: :begin_attempt,
                 run_id: "period-two",
                 attempt_id: "third",
                 expected_revision: revision
               })

      next = {TestPattern, :step, %{requests: [request([action("again")])]}}
      engine = start(c, run_id: "period-two", pattern: next)
      assert view(engine).run_id == "period-two"
      assert view(engine).slots == %{}
      context = verified(%{run_id: "period-two", attempt_id: "third"})
      assert {:ok, :applied} = RunEngine.input(engine, "period-two-input", start_input(), context)
      assert wait_for(engine, &settled?(&1, "again"), 1_000).phase == :active
      send(task, {:result, %{}})
    end
  end

  describe "resource_cost_still_arrives" do
    defp resource_open_action,
      do:
        action("open", "resource_open", %{
          "run_id" => "run",
          "resource_name" => "document",
          "data" => %{}
        })

    # The open action is sent, the Attempt changes, then the Resource observes the open,
    # the close and the final cost: the cursor settles the Budget of the action.
    defp resource_cursor(c, engine, owner, attempt \\ "second") do
      second = verified(%{attempt_id: attempt})

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "opened",
                 at_ms: 2_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "open"],
                    {:completed, %{opened_at_ms: 2_000}}}
               })

      assert {:ok, :applied} = RunEngine.input(engine, "consume-open", wake(), second)
      assert {:ok, _} = Elzoo.RunResource.command(owner, %{id: "close", at_ms: 3_000, body: :pause})
      Agent.update(c.clock, fn _ -> 40_000 end)

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{id: "expiry", at_ms: 40_000, body: :tick})

      assert {:ok, :applied} = RunEngine.input(engine, "consume-close", wake(), second)
      assert_receive {:effect_started, closing, _}, 5_000

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "closed",
                 at_ms: 40_000,
                 body:
                   {:observed, ["tenant", "account", "effect", "publish", "cleanup"],
                    {:completed, %{opened_at_ms: 2_000, closed_at_ms: 40_000}}}
               })

      assert {:ok, :applied} = RunEngine.input(engine, "consume-actual", wake(), second)
      closing
    end

    test "a root Resource action open at the change: the cursor settles its Budget and nothing fails" do
      c = fixture(pattern: {TestPattern, :step, %{requests: [request([resource_open_action()])]}})
      {owner, bindings} = resource(c)
      engine = start(c, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}, 5_000

      change_attempt(engine)
      assert slot_by(view(engine), "open").phase == :settled
      assert slot_by(view(engine), "open").outcome == "unknown"
      assert unit_state(c).slots[{1, 0}][:actual] == nil
      assert budget_status(c, "root") == %{committed: 0, reserved: 1}

      closing = resource_cursor(c, engine, owner)
      assert budget_status(c, "root", 40_000) == %{committed: 1, reserved: 0}
      assert unit_state(c).slots[{1, 0}].actual == 1
      assert view(engine).reconciliation == nil
      assert {:ok, %{state: _}} = Elzoo.RunResource.read(owner, 0)

      engine = restart(c, engine, resources: %{"document" => owner}, bindings: bindings)
      assert view(engine).reconciliation == nil
      assert budget_status(c, "root", 40_000) == %{committed: 1, reserved: 0}
      send(opening, {:result, %{}})
      send(closing, {:result, %{}})
    end

    defp nested_resource_run do
      c =
        fixture(
          pattern:
            {TestPattern, :step, %{requests: [request([action("nested", "nested_callable")])]}}
        )

      {owner, bindings} =
        resource(c, :stay, %{
          budget_id: "nested-nested",
          unit: "credits",
          cost_ref: "2:0",
          generation: {"sealed", 1}
        })

      base = bindings["nested_callable"]

      bindings =
        Map.put(bindings, "nested_callable", %{
          base
          | facts: fn a -> %{base.facts.(a) | estimate: 5, deadline_ms: 55_000} end,
            nested: fn a ->
              %{
                base.nested.(a)
                | initial_state: %{
                    requests: [request([resource_open_action(), finish_action("done")])]
                  }
              }
            end
        })

      {c, owner, bindings}
    end

    test "a Resource action inside a child at the change: the cursor settles the child Budget and the parent gets its actual" do
      {c, owner, bindings} = nested_resource_run()
      engine = start(c, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}, 5_000
      assert unit_state(c).control.callables["1:0"][:finish] != nil

      change_attempt(engine)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      assert slot_by(view(engine), "open").outcome == "unknown"
      assert unit_state(c).slots[{1, 0}][:actual] == nil
      refute Map.has_key?(unit_state(c).control.callables["1:0"], :finish)
      # The cost can still come: the child Budget and the share stay held.
      assert budget_status(c, "1:0") == %{committed: 0, reserved: 1}
      assert budget_status(c, "root") == %{committed: 0, reserved: 5}

      closing = resource_cursor(c, engine, owner)
      assert budget_status(c, "1:0", 40_000) == %{committed: 1, reserved: 0}
      assert unit_state(c).slots[{1, 0}].actual == 1
      assert budget_status(c, "root", 40_000) == %{committed: 1, reserved: 0}
      assert Enum.any?(journal(c), &match?({:nested_actual, {1, 0}, 1, _, _}, &1))
      assert outcome_records(c, "nested") == []
      assert view(engine).reconciliation == nil
      send(opening, {:result, %{}})
      send(closing, {:result, %{}})
    end
  end

  describe "replay_is_equal" do
    test "a sent tool action: a restart after the change gives the same view, Budgets and journal" do
      c = tool_run()
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000
      change_attempt(engine)
      first = footprint(c, engine)
      assert first.budgets == %{"root" => %{committed: 0, reserved: 1}}
      engine = restart(c, engine, [])
      assert footprint(c, engine) == first
      refute_receive {:effect_started, _, _}, 300
      engine = restart(c, engine, [])
      assert footprint(c, engine) == first
      send(task, {:result, %{}})
    end

    test "a nested parent and its child: a restart after the change gives the same view, Budgets and journal" do
      {c, bindings} = known_cost_child()
      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "a-result",
                 result("a"),
                 verified(%{occurrence: {2, 0}, actual: 5, dispatch: "dispatched"})
               )

      change_attempt(engine)
      first = footprint(c, engine)
      assert first.budgets["root"] == %{committed: 5, reserved: 0}
      assert first.budgets["1:0"] == %{committed: 5, reserved: 0}
      engine = restart(c, engine, bindings: bindings)
      assert footprint(c, engine) == first
      send(task, {:result, %{}})
    end

    test "a Resource action in a child: a restart after the change and after the cursor gives the same state" do
      {c, owner, bindings} = nested_resource_run()
      overrides = [resources: %{"document" => owner}, bindings: bindings]
      engine = start(c, overrides)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}, 5_000
      change_attempt(engine)
      first = footprint(c, engine)
      engine = restart(c, engine, overrides)
      assert footprint(c, engine) == first

      closing = resource_cursor(c, engine, owner)
      settled = footprint(c, engine)
      assert settled.budgets["1:0"] == budget_status(c, "1:0", 2_000)
      engine = restart(c, engine, overrides)
      assert footprint(c, engine) == settled
      send(opening, {:result, %{}})
      send(closing, {:result, %{}})
    end
  end

  describe "first_settlement_wins" do
    test "an outcome of either Attempt and an expiry leave a closed tool slot as it was" do
      c = tool_run()
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000
      change_attempt(engine)
      slot = unit_state(c).slots[{1, 0}]
      before = budgets(c)

      late_results(engine, {1, 0}, "publish")
      assert unit_state(c).slots[{1, 0}] == slot
      assert budgets(c) == before

      # The clock passes the deadline of the action; an input of the new Attempt arrives.
      Agent.update(c.clock, fn _ -> 41_000 end)

      assert {:ok, :applied} =
               RunEngine.input(engine, "expire", wake(), verified(%{attempt_id: "second"}))

      assert unit_state(c).slots[{1, 0}] == slot
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      assert budgets(c) == before
      send(task, {:result, %{}})
    end

    test "an outcome of either Attempt and an expiry leave a closed nested parent as it was" do
      {c, bindings} =
        lost_setup([request([action("slow", "tool_call"), finish_action("done")])], [])

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}, 5_000
      change_attempt(engine)
      slot = unit_state(c).slots[{1, 0}]
      child = unit_state(c).slots[{2, 0}]
      before = budgets(c)

      for {attempt, tag} <- [{"attempt", "old"}, {"second", "new"}] do
        assert {:ok, _} =
                 RunEngine.input(
                   engine,
                   "late-nested-#{tag}",
                   result("nested"),
                   verified(%{
                     attempt_id: attempt,
                     occurrence: {1, 0},
                     actual: 3,
                     dispatch: "dispatched"
                   })
                 )
      end

      late_results(engine, {2, 0}, "slow")
      Agent.update(c.clock, fn _ -> 41_000 end)

      assert {:ok, :applied} =
               RunEngine.input(engine, "expire", wake(), verified(%{attempt_id: "second"}))

      assert unit_state(c).slots[{1, 0}] == slot
      assert unit_state(c).slots[{2, 0}] == child
      assert budgets(c) == before
      send(provider, {:result, %{}})
    end
  end

  # ELZ-215 helpers.
  # The Run ends in the Run owner (a completion of the current Attempt); the engine learns
  # it at its next input, which folds the terminal view at the clock of that moment.
  defp end_run(c, outcome \\ :failed) do
    {:ok, run} = Run.status(c.run, "run")

    assert {:ok, _, _} =
             Run.command(c.run, %{
               kind: :complete,
               run_id: "run",
               attempt_id: "attempt",
               outcome: outcome,
               reason: "test",
               evidence_ref: nil,
               expected_revision: run.revision
             })
  end

  defp learn_end(engine) do
    assert {:ok, _} = RunEngine.input(engine, "learn-end", wake(), verified())
    assert view(engine).phase == :terminal
  end

  defp bounded_start(c, overrides \\ []) do
    opts = Keyword.merge(c.opts, overrides)

    case GenServer.start(RunEngine, opts, Keyword.take(opts, [:name]) ++ [timeout: 60_000]) do
      {:ok, engine} ->
        on_exit(fn -> if Process.alive?(engine), do: GenServer.stop(engine, :normal, 60_000) end)
        engine

      other ->
        flunk("the start did not give an engine within 60,000 ms: #{inspect(other)}")
    end
  end

  # What the join of the request kept for the action: its result envelope.
  defp joined(c, key, action_id),
    do: unit_state(c).control.trackers[elem(key, 0)].join.branches[action_id].result

  defp wake_as(engine, id) do
    assert {:ok, :applied} =
             bounded(fn -> RunEngine.input(engine, id, wake(), verified()) end, 20_000)
  end

  defp no_more_effects, do: refute_receive({:effect_started, _, _}, 300)

  # Waits, with a limit of `left` polls of 5 ms, until the durable journal holds a protocol
  # record for the action.
  defp wait_record(c, action_id, 0),
    do: flunk("no record for #{action_id} reached the journal: #{inspect(journal(c))}")

  defp wait_record(c, action_id, left) do
    if outcome_records(c, action_id) == [] do
      Process.sleep(5)
      wait_record(c, action_id, left - 1)
    else
      :ok
    end
  end

  # The root asks a nested parent and a blocked local action "src"; the child asks one tool
  # call "a" that stays open (or, with `child_actual`, gets that actual before the root
  # finishes). When "src" is done the root finishes the Run while the parent is running.
  defp finished_nested(child_actual) do
    test_pid = self()

    root = [
      request([action("nested", "nested_callable"), action("src", "local_work")]),
      request([finish_action("root-done", %{"action_id" => "src"})])
    ]

    {c, bindings} =
      nested_setup(%{"nested" => [request([action("a", "tool_call")])]},
        pattern: {TestPattern, :scripted, %{name: "root", script: root}}
      )

    bindings =
      Map.update!(
        bindings,
        "local_work",
        &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [test_pid, a["payload"]]} end)
      )

    engine = bounded_start(c, bindings: bindings)
    assert {:ok, :applied} = bounded(fn -> send_input(engine) end, 20_000)
    assert_receive {:effect_started, tool, _}, 5_000
    assert_receive {:local_started, src}, 5_000

    if child_actual,
      do: assert({:ok, :applied} = child_result(engine, view(engine), "a", child_actual))

    send(src, :finish)
    view = bounded(fn -> wait_for(engine, &(&1.outcome == :completed), 1_000) end, 20_000)
    {c, bindings, engine, view, tool}
  end

  # A new Run with another id configures on the unit of the ended Run and runs one action.
  defp new_run_runs_one_action(c, engine, bindings) do
    GenServer.stop(engine, :normal, 60_000)
    {:ok, ended} = Run.status(c.run, "run")

    assert {:ok, revision, _} =
             Run.command(c.run, %{
               kind: :create,
               run_id: "period-two",
               operation_id: "operation-two",
               provider_refs: %{},
               expected_revision: ended.revision
             })

    assert {:ok, _, _} =
             Run.command(c.run, %{
               kind: :begin_attempt,
               run_id: "period-two",
               attempt_id: "third",
               expected_revision: revision
             })

    # The action of the new Run is due after the clock of the ended Run, which may be late.
    bindings =
      Map.update!(bindings, "local_work", fn binding ->
        %{binding | facts: fn a -> %{binding.facts.(a) | deadline_ms: 55_000} end}
      end)

    next = {TestPattern, :step, %{requests: [request([action("again")])]}}
    engine = bounded_start(c, run_id: "period-two", pattern: next, bindings: bindings)
    assert view(engine).run_id == "period-two"
    assert view(engine).slots == %{}
    context = verified(%{run_id: "period-two", attempt_id: "third"})

    assert {:ok, :applied} =
             bounded(
               fn -> RunEngine.input(engine, "period-two-input", start_input(), context) end,
               20_000
             )

    assert_receive {:local_started, again}, 5_000
    send(again, :finish)
    assert wait_for(engine, &settled?(&1, "again"), 1_000).phase == :active
    engine
  end

  # A request-cap stop with a blocked local action "slow" and a refused "deny": the stop
  # retains "slow" until its deadline (40,000).
  defp capped_local(kind \\ "local_work") do
    first = request([action("slow", kind), action("deny")])

    c =
      fixture(
        pattern: {TestPattern, :step, %{requests: [first, :invalid]}},
        request_cap: 1,
        budget_rule: :finish
      )

    parent = self()

    bindings =
      Map.update!(
        c.opts[:bindings],
        "local_work",
        &Map.put(&1, :work, fn a -> {TestPattern, :blocked, [parent, a["payload"]]} end)
      )

    gate = %{
      id: "gate",
      version: 1,
      call: fn {:PatternStep, m}, _ ->
        if hd(m["actions"])["id"] == "deny", do: {:deny, "restricted"}, else: :allow
      end
    }

    engine = bounded_start(c, bindings: bindings, gate: gate)
    assert {:ok, :applied} = bounded(fn -> send_input(engine) end, 20_000)
    {c, bindings, gate, engine}
  end

  describe "waiting_parent_closes_with_the_run" do
    test "a root finish while a parent runs: the parent and every slot of its child are settled and the parent has the exact child amount" do
      {c, _bindings, engine, view, tool} = finished_nested(5)
      parent = key_of(view, "nested")
      assert view.phase == :terminal
      assert view.slots |> Map.values() |> Enum.all?(&(&1.phase == :settled))
      assert slot_by(view, "nested").outcome == "unknown"
      assert slot_by(view, "a").outcome == "completed"
      assert unit_state(c).slots[parent].actual == 5
      assert unit_state(c).slots[key_of(view, "a")].actual == 5
      # The close wrote no outcome record for the parent (the child has its own result).
      assert outcome_records(c, "nested") == []
      # The child amount 5 and the local action "src" (1); the share of the parent is released.
      assert budget_status(c, "root") == %{committed: 6, reserved: 0}
      assert unit_state(c).control.callables["1:0"].closed
      assert view(engine).joins[1].closed
      send(tool, {:result, %{}})
    end

    test "a root finish while a parent runs and a child cost is unknown: the child slot is unknown, the parent has no actual and the share stays held" do
      {c, _bindings, engine, view, tool} = finished_nested(nil)
      parent = key_of(view, "nested")
      assert view.slots |> Map.values() |> Enum.all?(&(&1.phase == :settled))
      assert slot_by(view, "nested").outcome == "unknown"
      assert slot_by(view, "a").outcome == "unknown"
      assert unit_state(c).slots[parent][:actual] == nil
      assert unit_state(c).slots[key_of(view, "a")][:actual] == nil
      # The close wrote no outcome record for the parent or for its child.
      assert outcome_records(c, "nested") == []
      assert outcome_records(c, "a") == []
      # "src" committed 1; the share of the parent (10) stays held.
      assert budget_status(c, "root") == %{committed: 1, reserved: 10}
      assert Enum.all?(Map.values(view(engine).joins), & &1.closed)
      send(tool, {:result, %{}})
    end
  end

  describe "sent_slot_becomes_unknown_at_the_end" do
    test "a dispatched tool action becomes unknown, keeps its reservation and is never sent again" do
      c = tool_run()
      engine = bounded_start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000
      before = budget_status(c, "root")
      assert before == %{committed: 0, reserved: 1}
      reservation = unit_state(c).slots[{1, 0}].reservation

      end_run(c)
      learn_end(engine)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      slot = unit_state(c).slots[{1, 0}]
      assert slot[:actual] == nil
      assert slot.reservation == reservation
      assert budget_status(c, "root") == before
      assert view(engine).joins[1].closed
      assert %{"outcome" => "unknown", "dispatch" => "unknown"} = joined(c, {1, 0}, "publish")
      # The close writes no outcome record: a drain would have written one.
      assert outcome_records(c, "publish") == []

      engine = bounded_restart(c, engine, [])
      no_more_effects()
      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == before
      assert outcome_records(c, "publish") == []

      late_results(engine, {1, 0}, "publish")
      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == before
      no_more_effects()
      send(task, {:result, %{}})
    end

    test "a slot in reconcile becomes unknown with its reservation held" do
      c = tool_run()
      Agent.update(c.host_mode, fn _ -> :read_only end)
      engine = bounded_start(c)
      assert {:ok, :applied} = send_input(engine)
      assert %{phase: :reconcile, reconciliation: :read_only} = view(engine).slots[{1, 0}]
      before = budget_status(c, "root")
      assert before == %{committed: 0, reserved: 1}

      end_run(c)
      learn_end(engine)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      slot = unit_state(c).slots[{1, 0}]
      assert slot[:actual] == nil
      assert budget_status(c, "root") == before
      assert outcome_records(c, "publish") == []

      # `bounded_restart` sets the host mode back to `:recover`, so no reset is needed here.
      engine = bounded_restart(c, engine, [])
      no_more_effects()
      assert unit_state(c).slots[{1, 0}] == slot
      assert outcome_records(c, "publish") == []
      late_results(engine, {1, 0}, "publish")
      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == before
      no_more_effects()
    end

    test "a waiting ask_person becomes unknown and a late answer changes nothing" do
      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("ask", "ask_person")])]}}
        )

      engine = bounded_start(c)
      assert {:ok, :applied} = send_input(engine)
      assert view(engine).slots[{1, 0}].phase == :waiting
      before = budget_status(c, "root")
      assert before == %{committed: 0, reserved: 1}

      end_run(c)
      learn_end(engine)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "unknown"
      slot = unit_state(c).slots[{1, 0}]
      assert slot[:actual] == nil
      assert budget_status(c, "root") == before
      assert outcome_records(c, "ask") == []

      engine = bounded_restart(c, engine, [])
      assert outcome_records(c, "ask") == []

      answer = %{
        "type" => "input",
        "version" => 1,
        "kind" => "person_answer",
        "action_id" => "ask",
        "person_id" => "person",
        "schema_id" => "message",
        "schema_version" => 1,
        "payload" => %{}
      }

      assert {:ok, _} =
               RunEngine.input(
                 engine,
                 "late-answer",
                 answer,
                 verified(%{occurrence: {1, 0}, verified_person: "person", actual: 1})
               )

      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == before
    end
  end

  describe "unsent_slot_is_released_at_the_end" do
    # Held as in `unsent_slot_is_released`: the engine stops where it stands, the Run ends
    # while it is down, and a new engine folds the terminal view at its start. The gate of
    # the new engine counts its calls.
    #
    # The phases checking and allowed hold no reservation (`reserved_before` is 0); the
    # release is shown by the phases authorizing, approval and ready (`reserved_before` is 1,
    # then 0). The close writes no outcome record, where a drain writes one for each of
    # these slots: that is what the empty `outcome_records` shows. With `check_gate?` the
    # test also shows that the gate is not asked again (a slot in checking is the one that
    # asks it).
    defp unsent_end(c, trap_opts, phase, reserved_before, check_gate? \\ false) do
      parent = self()
      {resume_run?, engine_opts} = Keyword.pop(trap_opts, :resume_run, false)
      engine = bounded_start(c, engine_opts)
      send_async(engine)
      assert_receive {:trapped, _}, 5_000

      wait_unit(
        c,
        &(&1.slots[{1, 0}] != nil and &1.slots[{1, 0}].phase == phase),
        1_000
      )

      assert budget_status(c, "root") == %{committed: 0, reserved: reserved_before}
      halt_engine(c, engine)
      if resume_run?, do: :sys.resume(c.run)
      end_run(c)

      gate = %{
        id: "gate",
        version: 1,
        call: fn _, _ ->
          send(parent, {:gate_asked, self()})
          :allow
        end
      }

      engine = bounded_start(c, gate: gate)
      assert view(engine).phase == :terminal
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "refused"
      slot = unit_state(c).slots[{1, 0}]
      assert slot.actual == 0
      assert budget_status(c, "root") == %{committed: 0, reserved: 0}
      # The join keeps the class of the outcome (rejected, not dispatched), not the text of
      # the reason: `run_closed` is not read anywhere in the state.
      assert %{"outcome" => "rejected", "dispatch" => "not_dispatched"} =
               joined(c, {1, 0}, slot.action_id)

      assert outcome_records(c, slot.action_id) == []
      if check_gate?, do: refute_receive({:gate_asked, _}, 300)
      no_more_effects()

      engine = bounded_restart(c, engine, gate: gate)
      if check_gate?, do: refute_receive({:gate_asked, _}, 300)
      no_more_effects()
      assert outcome_records(c, slot.action_id) == []
      assert unit_state(c).slots[{1, 0}] == slot
      assert budget_status(c, "root") == %{committed: 0, reserved: 0}
      assert view(engine).slots[{1, 0}].outcome == "refused"
    end

    test "a slot in checking is refused with nothing held and the gate is not asked again" do
      c = tool_run()
      parent = self()

      gate = %{
        id: "gate",
        version: 1,
        call: fn _, _ ->
          send(parent, {:trapped, self()})

          receive do
            :release -> :allow
          after
            30_000 -> :allow
          end
        end
      }

      unsent_end(c, [gate: gate], :checking, 0, true)
    end

    test "a slot in allowed is refused with nothing held" do
      c = tool_run()
      parent = self()
      {:ok, armed} = Agent.start_link(fn -> true end, timeout: 5_000)
      base = c.opts[:bindings]["tool_call"]

      bindings =
        Map.put(c.opts[:bindings], "tool_call", %{
          base
          | facts: fn a ->
              if Agent.get_and_update(armed, &{&1, false}) do
                send(parent, {:trapped, self()})

                receive do
                  :release -> :ok
                after
                  30_000 -> :ok
                end
              end

              base.facts.(a)
            end
        })

      unsent_end(c, [bindings: bindings], :allowed, 0)
    end

    test "a slot in authorizing is refused and its reservation is released" do
      c = tool_run()
      unsent_end(c, [context: trap_context(c, 1, :block)], :authorizing, 1)
    end

    test "a slot in refusing is settled by the close: refused, actual 0, no outcome record" do
      c = tool_run()
      gate = %{id: "gate", version: 1, call: fn _, _ -> {:deny, "restricted"} end}
      unsent_end(c, [gate: gate, context: trap_context(c, 1, :block)], :refusing, 0)
    end

    test "a slot waiting for approval with no request key is refused and its reservation is released" do
      c = tool_run()
      require_approval(c)
      unsent_end(c, [context: trap_context(c, 1, :suspend_run), resume_run: true], :approval, 1)
    end

    test "a ready tool or model slot is refused, released, and never sent" do
      for kind <- ["tool_call", "model_call"] do
        c =
          fixture(pattern: {TestPattern, :step, %{requests: [request([action("publish", kind)])]}})

        unsent_end(c, [context: trap_context(c, 2, :block)], :ready, 1)
      end
    end
  end

  describe "retained_slot_stays_until_its_deadline" do
    test "a retained local action stays open at a wake before its deadline and its result settles it" do
      {c, _bindings, _gate, engine} = capped_local()
      assert_receive {:local_started, task}, 5_000
      before = view(engine)
      assert before.outcome == :out_of_budget
      assert slot_by(before, "slow").phase == :running

      wake_once(engine)
      assert slot_by(view(engine), "slow").phase == :running
      assert unit_state(c).slots[key_of(before, "slow")].phase == :running

      send(task, :finish)
      after_result = bounded(fn -> wait_for(engine, &settled?(&1, "slow"), 1_000) end, 20_000)
      assert slot_by(after_result, "slow").outcome == "completed"
    end

    test "a retained parent and its tool call stay open at a wake before their deadlines and the result settles them" do
      {c, _bindings, engine, before} = retained_run(%{"nested" => 10_000})
      parent = key_of(before, "nested")
      Agent.update(c.clock, fn _ -> 5_000 end)

      wake_once(engine)
      assert slot_by(view(engine), "nested").phase == :running
      assert slot_by(view(engine), "tool-nested").phase == :running
      assert unit_state(c).slots[parent].phase == :running
      assert budget_status(c, "1:0", 5_000) == %{committed: 0, reserved: 1}

      assert {:ok, :applied} = child_result(engine, before, "tool-nested", 5)
      view = view(engine)
      assert slot_by(view, "tool-nested").outcome == "completed"
      assert slot_by(view, "nested").outcome == "completed"
      assert unit_state(c).slots[parent].actual == 5
      assert [_] = outcome_records(c, "nested")
    end
  end

  describe "retained_slot_closes_after_its_deadline" do
    test "a running local action is closed as failed at the first wake from its deadline on, its task is cancelled, and its late result changes nothing" do
      {c, _bindings, _gate, engine} = capped_local()
      assert_receive {:local_started, task}, 5_000
      monitor = Process.monitor(task)
      before = view(engine)
      key = key_of(before, "slow")
      assert slot_by(before, "slow").phase == :running

      Agent.update(c.clock, fn _ -> 39_999 end)
      wake_as(engine, "wake-before")
      assert slot_by(view(engine), "slow").phase == :running

      Agent.update(c.clock, fn _ -> 40_000 end)
      wake_as(engine, "wake-at-deadline")
      assert slot_by(view(engine), "slow").phase == :settled
      assert slot_by(view(engine), "slow").outcome == "failed"
      slot = unit_state(c).slots[key]
      assert slot[:actual] == nil
      held = budgets(c)

      # ELZ-496: the closure cancels the task, and its one late offer, `{:lost, :killed}`, is
      # committed as a protocol input classified late; it changes nothing.
      assert_receive {:DOWN, ^monitor, :process, ^task, :killed}, 5_000
      wait_record(c, "slow", 1_000)

      assert [%{"outcome" => "failed", "payload" => %{"reason" => "local_lost"}}] =
               outcome_records(c, "slow")

      assert unit_state(c).slots[key] == slot
      assert budgets(c) == held
      wake_as(engine, "wake-after")
      assert unit_state(c).slots[key] == slot
      assert budgets(c) == held
      assert slot_by(view(engine), "slow").outcome == "failed"
    end

    test "a dispatched tool call is unknown with no actual and its reservation held, and a late result changes nothing" do
      first = request([action("pub", "tool_call"), action("deny")])

      c =
        fixture(
          pattern: {TestPattern, :step, %{requests: [first, :invalid]}},
          request_cap: 1,
          budget_rule: :finish
        )

      gate = %{
        id: "gate",
        version: 1,
        call: fn {:PatternStep, m}, _ ->
          if hd(m["actions"])["id"] == "deny", do: {:deny, "restricted"}, else: :allow
        end
      }

      engine = bounded_start(c, gate: gate)
      assert {:ok, :applied} = bounded(fn -> send_input(engine) end, 20_000)
      assert_receive {:effect_started, task, _}, 5_000
      before = view(engine)
      key = key_of(before, "pub")
      assert before.outcome == :out_of_budget
      assert slot_by(before, "pub").phase == :running
      held = budget_status(c, "root")
      assert held == %{committed: 0, reserved: 1}

      Agent.update(c.clock, fn _ -> 40_000 end)
      wake_once(engine)
      assert slot_by(view(engine), "pub").phase == :settled
      assert slot_by(view(engine), "pub").outcome == "unknown"
      slot = unit_state(c).slots[key]
      assert slot[:actual] == nil
      assert budget_status(c, "root") == held
      assert outcome_records(c, "pub") == []

      late_results(engine, key, "pub")
      assert unit_state(c).slots[key] == slot
      assert budget_status(c, "root") == held
      send(task, {:result, %{}})
    end

    test "a retained parent and its tool call are unknown at their deadlines; a late result changes nothing" do
      {c, _bindings, engine, before} = retained_run(%{"nested" => 10_000})
      parent = key_of(before, "nested")
      tool = key_of(before, "tool-nested")
      held = budget_status(c, "root")
      Agent.update(c.clock, fn _ -> 40_000 end)

      wake_once(engine)
      view = view(engine)
      assert slot_by(view, "nested").phase == :settled
      assert slot_by(view, "nested").outcome == "unknown"
      assert slot_by(view, "tool-nested").phase == :settled
      assert slot_by(view, "tool-nested").outcome == "unknown"
      slots = unit_state(c).slots
      assert slots[parent][:actual] == nil
      assert slots[tool][:actual] == nil
      assert budget_status(c, "root") == held
      assert budget_status(c, "1:0") == %{committed: 0, reserved: 1}
      assert outcome_records(c, "nested") == []
      assert outcome_records(c, "tool-nested") == []

      assert {:ok, _} = child_result(engine, before, "tool-nested", 5)
      assert unit_state(c).slots == slots
      assert outcome_records(c, "nested") == []
    end
  end

  describe "retained_slot_closes_after_its_deadline (one step)" do
    test "the result of a retained child and the close of its parent fold in one step: the parent has the exact amount and no later record is needed" do
      {c, _bindings, engine, before} = retained_run(%{"nested" => 10_000})
      parent = key_of(before, "nested")
      Agent.update(c.clock, fn _ -> 15_000 end)

      assert {:ok, :applied} = child_result(engine, before, "tool-nested", 5)
      assert slot_by(view(engine), "nested").outcome == "unknown"
      assert unit_state(c).slots[parent].actual == 5
      assert budget_status(c, "1:0", 15_000) == %{committed: 5, reserved: 0}
      # The close came after the effect of the input: no `nested_actual` record is written.
      refute Enum.any?(journal(c), &match?({:nested_actual, _, _, _, _}, &1))
      assert outcome_records(c, "nested") == []
    end

    test "with a renewal of the Run owner before the child's result: the same single step, no nested_actual and no record for the renewal" do
      {c, _bindings, engine, before} = retained_run(%{"nested" => 10_000})
      parent = key_of(before, "nested")
      tool = key_of(before, "tool-nested")
      Agent.update(c.clock, fn _ -> 15_000 end)
      journal = journal(c)
      assert {:ok, renewed, _} = Run.renew(c.run, 3_600_000)
      assert {:ok, %{revision: ^renewed}} = Run.status(c.run, "run")

      assert {:ok, :applied} = child_result(engine, before, "tool-nested", 5)
      assert slot_by(view(engine), "nested").outcome == "unknown"
      assert unit_state(c).slots[parent].actual == 5
      assert budget_status(c, "1:0", 15_000) == %{committed: 5, reserved: 0}
      refute Enum.any?(journal(c), &match?({:nested_actual, _, _, _, _}, &1))
      assert outcome_records(c, "nested") == []
      # The record of the result is the one record that the input added: none for the renewal.
      assert Enum.take(journal(c), length(journal)) == journal

      assert [{:protocol, "action_outcome", "tool-nested", "completed", _, 5, ^tool, _}] =
               Enum.drop(journal(c), length(journal))
    end
  end

  describe "child_keeps_its_own_deadline" do
    test "a parent past its deadline closes alone; the child result later gives the parent its actual once" do
      {c, bindings, engine, before} = retained_run(%{"nested" => 10_000})
      parent = key_of(before, "nested")
      tool = key_of(before, "tool-nested")
      Agent.update(c.clock, fn _ -> 15_000 end)

      wake_once(engine)
      view = view(engine)
      assert slot_by(view, "nested").phase == :settled
      assert slot_by(view, "nested").outcome == "unknown"
      assert unit_state(c).slots[parent][:actual] == nil
      assert slot_by(view, "tool-nested").phase == :running
      assert outcome_records(c, "nested") == []

      assert {:ok, :applied} = child_result(engine, before, "tool-nested", 5)
      wait_unit(c, &(&1.slots[parent][:actual] == 5), 1_000)
      assert unit_state(c).slots[tool].actual == 5
      assert slot_by(view(engine), "tool-nested").outcome == "completed"
      assert slot_by(view(engine), "nested").outcome == "unknown"
      assert Enum.count(journal(c), &match?({:nested_actual, ^parent, _, _, _}, &1)) == 1
      assert outcome_records(c, "nested") == []
      # The child committed 5; the root also holds the 1 of its local action "src".
      assert budget_status(c, "1:0", 15_000) == %{committed: 5, reserved: 0}
      assert budget_status(c, "root", 15_000) == %{committed: 6, reserved: 0}

      # One more wake and one restart: still one `nested_actual` record, and actual 5.
      wake_as(engine, "wake-after")
      engine = bounded_restart(c, engine, bindings: bindings)
      wake_as(engine, "wake-after-restart")
      assert unit_state(c).slots[parent].actual == 5
      assert Enum.count(journal(c), &match?({:nested_actual, ^parent, _, _, _}, &1)) == 1
      assert outcome_records(c, "nested") == []
    end
  end

  describe "unit_configures_after_the_end" do
    test "after a root finish with a running parent, a new Run with another id configures and runs one action" do
      {c, bindings, engine, _view, tool} = finished_nested(nil)
      engine = new_run_runs_one_action(c, engine, bindings)
      assert view(engine).run_id == "period-two"
      send(tool, {:result, %{}})
    end

    test "after a request-cap stop whose retained slots closed at their deadlines, a new Run configures and runs one action" do
      {c, bindings, engine, _before} = retained_run(%{"nested" => 10_000})
      Agent.update(c.clock, fn _ -> 40_000 end)
      wake_once(engine)
      assert view(engine).slots |> Map.values() |> Enum.all?(&(&1.phase == :settled))
      engine = new_run_runs_one_action(c, engine, bindings)
      assert view(engine).run_id == "period-two"
    end
  end

  describe "resource_cost_arrives_after_run_close" do
    test "a root Resource action open at the end of the Run: the cursor settles its Budget and nothing fails" do
      c = fixture(pattern: {TestPattern, :step, %{requests: [request([resource_open_action()])]}})
      {owner, bindings} = resource(c)
      engine = bounded_start(c, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, opening, _}, 5_000

      end_run(c)
      learn_end(engine)
      assert slot_by(view(engine), "open").phase == :settled
      assert slot_by(view(engine), "open").outcome == "unknown"
      assert unit_state(c).slots[{1, 0}][:actual] == nil
      assert budget_status(c, "root") == %{committed: 0, reserved: 1}

      closing = resource_cursor(c, engine, owner, "attempt")
      assert budget_status(c, "root", 40_000) == %{committed: 1, reserved: 0}
      assert unit_state(c).slots[{1, 0}].actual == 1
      assert view(engine).reconciliation == nil
      assert {:ok, %{state: _}} = Elzoo.RunResource.read(owner, 0)

      engine = bounded_restart(c, engine, resources: %{"document" => owner}, bindings: bindings)
      assert view(engine).reconciliation == nil
      assert budget_status(c, "root", 40_000) == %{committed: 1, reserved: 0}
      send(opening, {:result, %{}})
      send(closing, {:result, %{}})
    end
  end

  describe "replay_is_equal (run close)" do
    defp same_after_restarts(c, engine, overrides) do
      first = footprint(c, engine)
      engine = bounded_restart(c, engine, overrides)
      second = footprint(c, engine)
      assert stable(second.view) == stable(first.view)
      assert second.slots == first.slots
      assert second.budgets == first.budgets
      assert second.records == first.records
      engine = bounded_restart(c, engine, overrides)
      assert footprint(c, engine) == second
      no_more_effects()
      engine
    end

    test "a root finish with a running parent: a restart gives the same view, Budgets and journal" do
      {c, bindings, engine, _view, tool} = finished_nested(nil)
      same_after_restarts(c, engine, bindings: bindings)
      send(tool, {:result, %{}})
    end

    test "a sent tool action: a restart after the end gives the same view, Budgets and journal" do
      c = tool_run()
      engine = bounded_start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, task, _}, 5_000
      end_run(c)
      learn_end(engine)
      same_after_restarts(c, engine, [])
      send(task, {:result, %{}})
    end

    test "a request-cap stop closed at the deadlines: a restart gives the same view, Budgets and journal" do
      {c, bindings, engine, _before} = retained_run(%{"nested" => 10_000})
      Agent.update(c.clock, fn _ -> 40_000 end)
      wake_once(engine)
      same_after_restarts(c, engine, bindings: bindings)
    end
  end

  # A seam between the engine and the Run owner: it forwards every call to the Run until the
  # test arms it; then it holds the engine's :complete command with no reply, so the engine
  # stops at its owner command with its stop durable and the Run open.
  defmodule CompleteHold do
    use GenServer

    def init(run), do: {:ok, {run, nil}}

    def handle_call({:arm, test}, _from, {run, _}), do: {:reply, :ok, {run, test}}

    def handle_call({:command, %{kind: :complete}}, _from, {run, test}) when is_pid(test) do
      send(test, {:trapped, self()})
      {:noreply, {run, nil}}
    end

    def handle_call(message, _from, {run, _} = state),
      do: {:reply, GenServer.call(run, message, 60_000), state}
  end

  describe "recorded_defect_is_closed_at_a_change" do
    test "after the over-cap record the settled parent stays settled; a recorded refusing parent is settled again by step/2 at a change, first outcome kept" do
      # ELZ-241: the over-cap stop now comes from the root's own request after the
      # expired parent's child callable closed; the settled parent stays settled. The
      # engine is held at its owner command with stop_pending durable, before the Run ends.
      {c, bindings} =
        lost_setup(
          [request([action("slow", "tool_call")])],
          [request([action("excess")])],
          request_cap: 2
        )

      bindings =
        Map.update!(bindings, "nested_callable", fn binding ->
          %{binding | facts: fn a -> %{binding.facts.(a) | deadline_ms: 10_000} end}
        end)

      seam =
        start_supervised!(%{id: make_ref(), start: {GenServer, :start_link, [CompleteHold, c.run]}})

      engine = start(c, bindings: bindings, run_owner: seam)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}, 5_000
      Agent.update(c.clock, fn _ -> 10_000 end)
      # Not a wake: a wake would close the generation at the cap.
      assert {:ok, :applied} = RunEngine.input(engine, "expire", start_input(), verified())
      assert view(engine).slots[{1, 0}].outcome == "expired"
      expired = unit_state(c).slots[{1, 0}]
      assert expired[:actual] == nil

      # The child's open slot settles by its own rule; its cost is final unknown, so
      # the settled parent gets no actual.
      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "child-result",
                 Map.put(result("slow"), "outcome", "unknown"),
                 verified(%{occurrence: {2, 0}, dispatch: "dispatched"})
               )

      # With no slot active, the next message input invokes the root; its next request
      # is over the shared cap and the generation closes. The settled parent is not
      # its parent, so it keeps its settlement.
      assert :ok = GenServer.call(seam, {:arm, self()})

      spawn(fn ->
        try do
          RunEngine.input(
            engine,
            "over-cap",
            Map.put(start_input(), "kind", "message"),
            verified()
          )
        catch
          :exit, _ -> :ok
        end
      end)

      assert_receive {:trapped, _}, 5_000
      wait_unit(c, &(&1.slots[{1, 0}].phase == :settled and &1.control.stop_pending != nil))
      assert unit_state(c).slots[{1, 0}] == expired
      before = budgets(c)

      # The state that the unrepaired engine recorded: the settled parent turned back to
      # refusing. A change of Attempt settles it again, with its first settlement.
      state = unit_state(c)

      recorded =
        update_in(
          state.slots[{1, 0}],
          &Map.merge(&1, %{phase: :refusing, refusal: "out_of_budget"})
        )

      change = %{
        version: 1,
        kind: :run_view,
        view: %{
          id: state.control.run_id,
          operation_id: state.control.operation_id,
          current_attempt: "second",
          revision: state.control.run_revision + 1,
          outcome: nil,
          at_ms: Agent.get(c.clock, & &1)
        }
      }

      {:Transition, closed, :none} = RunEngine.step(recorded, change)
      assert closed.slots[{1, 0}].phase == :settled

      assert Map.take(closed.slots[{1, 0}], [:outcome, :actual, :reservation]) ==
               Map.take(expired, [:outcome, :actual, :reservation])

      # The Budgets are read as budget_status/3 reads them, from the closed state.
      closed_budgets =
        for {id, budget} <- closed.control.budgets, into: %{} do
          {:Transition, _, {:some, {:status, status}}} =
            Elzoo.Budget.step(budget.state, {2_000, :status})

          {id, Map.take(status, [:committed, :reserved])}
        end

      assert closed_budgets == before

      halt_engine(c, engine)
      change_attempt_down(c)

      engine = start(c, bindings: bindings)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert view(engine).slots[{1, 0}].outcome == "expired"
      assert unit_state(c).slots[{1, 0}][:actual] == nil

      assert Map.take(unit_state(c).slots[{1, 0}], [:outcome, :actual, :reservation]) ==
               Map.take(expired, [:outcome, :actual, :reservation])

      assert budgets(c) == before
      engine = restart(c, engine, bindings: bindings)
      assert view(engine).slots[{1, 0}].phase == :settled
      assert budgets(c) == before
      send(provider, {:result, %{}})
    end
  end

  # ELZ-211 helpers. The nested parent expires at 10,000 ms while its child goes on: the
  # parent is settled `expired` with no actual, and the child callable closes with it
  # (ELZ-241), so the child pattern asks nothing more. The request cap is 2, so the
  # next request of the root is over the shared cap: the stop no longer depends on a
  # closed child's pattern.
  defp expired_parent_run(script) do
    {c, bindings} = lost_setup(script, [request([action("excess")])], request_cap: 2)

    bindings =
      Map.update!(bindings, "nested_callable", fn binding ->
        %{binding | facts: fn a -> %{binding.facts.(a) | deadline_ms: 10_000} end}
      end)

    engine = start(c, bindings: bindings)
    assert {:ok, :applied} = send_input(engine)
    assert_receive {:effect_started, provider, _}, 5_000
    Agent.update(c.clock, fn _ -> 10_000 end)
    # Not a wake: a wake would close the generation at the cap.
    assert {:ok, :applied} = RunEngine.input(engine, "expire", start_input(), verified())
    assert view(engine).slots[{1, 0}].outcome == "expired"
    expired = unit_state(c).slots[{1, 0}]
    assert expired[:actual] == nil

    %{
      c: c,
      engine: engine,
      bindings: bindings,
      provider: provider,
      expired: expired,
      before: budgets(c)
    }
  end

  # The child of the expired parent ends its tool action as unknown; with no slot
  # active, the next message input invokes the root, whose next request is over the
  # cap and stops the Run (ELZ-241: the closed child's pattern asks nothing more).
  defp over_cap_run do
    run =
      expired_parent_run([request([action("slow", "tool_call")]), request([action("excess")])])

    assert {:ok, _} =
             RunEngine.input(
               run.engine,
               "child-result",
               Map.put(result("slow"), "outcome", "unknown"),
               verified(%{occurrence: {2, 0}, dispatch: "dispatched"})
             )

    assert {:ok, _} =
             RunEngine.input(
               run.engine,
               "over-cap",
               Map.put(start_input(), "kind", "message"),
               verified()
             )

    stopped = wait_for(run.engine, &(&1.phase == :terminal and &1.request_count == 3), 2_000)
    Map.put(run, :stopped, stopped)
  end

  describe "settled_parent_stays_settled" do
    test "an over-cap request after the parent expired leaves it as it was, with no outcome record" do
      %{c: c, engine: engine, provider: provider, expired: expired, before: before} =
        over_cap_run()

      assert unit_state(c).slots[{1, 0}] == expired
      assert unit_state(c).slots[{1, 0}].phase == :settled
      assert outcome_records(c, "nested") == []
      assert budgets(c) == before
      assert view(engine).request_count == 3
      assert view(engine).phase == :terminal
      send(provider, {:result, %{}})
    end
  end

  describe "unit_configures_after_the_stop" do
    test "the stop ends the Run with no open slot and a new Run with another id configures on the unit" do
      %{c: c, engine: engine, provider: provider} = over_cap_run()
      assert view(engine).phase == :terminal
      assert Enum.all?(unit_state(c).slots, fn {_, slot} -> slot.phase == :settled end)
      GenServer.stop(engine)
      {:ok, ended} = Run.status(c.run, "run")

      assert {:ok, revision, _} =
               Run.command(c.run, %{
                 kind: :create,
                 run_id: "period-two",
                 operation_id: "operation-two",
                 provider_refs: %{},
                 expected_revision: ended.revision
               })

      assert {:ok, _, _} =
               Run.command(c.run, %{
                 kind: :begin_attempt,
                 run_id: "period-two",
                 attempt_id: "third",
                 expected_revision: revision
               })

      next = {TestPattern, :step, %{requests: [request([action("again")])]}}
      engine = start(c, run_id: "period-two", pattern: next)
      assert view(engine).run_id == "period-two"
      assert view(engine).slots == %{}
      context = verified(%{run_id: "period-two", attempt_id: "third"})
      assert {:ok, :applied} = RunEngine.input(engine, "period-two-input", start_input(), context)
      assert wait_for(engine, &settled?(&1, "again"), 1_000).phase == :active
      send(provider, {:result, %{}})
    end
  end

  # running_parent_is_still_refused: no new test. The tests "charge-stopped child
  # propagates later actual without changing its settled parent outcome" and "nested
  # denial chain uses shared charge and settles its previously admitted parent" pass
  # unchanged: a parent that is still running is refused out_of_budget.

  describe "later_actual_reaches_the_settled_parent" do
    test "a child cost that is still open at the stop reaches the parent once, its outcome kept" do
      # ELZ-241: the expired parent's child callable is closed, so the over-cap stop
      # comes from a second nested child whose parent is still running.
      {c, bindings} =
        nested_setup(
          %{
            "nested" => [request([action("slow", "tool_call"), action("person", "ask_person")])],
            "nested2" => [
              request([action("x2", "tool_call")]),
              request([action("excess")])
            ]
          },
          request_cap: 3,
          pattern:
            {TestPattern, :scripted,
             %{
               name: "root",
               script: [
                 request([
                   action("nested", "nested_callable"),
                   action("nested2", "nested_callable")
                 ])
               ]
             }}
        )

      bindings =
        Map.update!(bindings, "nested_callable", fn binding ->
          %{
            binding
            | facts: fn a ->
                facts = binding.facts.(a)
                if a["id"] == "nested", do: %{facts | deadline_ms: 10_000}, else: facts
              end
          }
        end)

      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _}, 5_000
      assert_receive {:effect_started, provider2, _}, 5_000
      Agent.update(c.clock, fn _ -> 10_000 end)
      assert {:ok, :applied} = RunEngine.input(engine, "expire", start_input(), verified())
      assert view(engine).slots[{1, 0}].outcome == "expired"
      expired = unit_state(c).slots[{1, 0}]
      assert expired[:actual] == nil

      # The second nested child's tool call ends; its next request is over the cap and
      # stops the Run while the first child's slots are still open.
      assert {:ok, _} =
               RunEngine.input(
                 engine,
                 "x2-result",
                 result("x2"),
                 verified(%{occurrence: {3, 0}, actual: 1, dispatch: "dispatched"})
               )

      wait_for(engine, &(&1.request_count == 4), 2_000)

      answer = %{
        "type" => "input",
        "version" => 1,
        "kind" => "person_answer",
        "action_id" => "person",
        "person_id" => "person",
        "schema_id" => "message",
        "schema_version" => 1,
        "payload" => %{}
      }

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "person-answer",
                 answer,
                 verified(%{occurrence: {2, 1}, verified_person: "person", actual: 0})
               )

      assert unit_state(c).slots[{1, 0}] == expired
      assert unit_state(c).slots[{2, 0}].phase != :settled

      assert {:ok, _} =
               RunEngine.input(
                 engine,
                 "child-actual",
                 result("slow"),
                 verified(%{occurrence: {2, 0}, actual: 7, dispatch: "dispatched"})
               )

      wait_for(engine, &(&1.phase == :terminal), 2_000)
      assert view(engine).slots[{1, 0}].outcome == "expired"
      assert unit_state(c).slots[{1, 0}].outcome == "expired"
      assert unit_state(c).slots[{1, 0}][:actual] == 7

      assert [_] =
               Enum.filter(
                 journal(c),
                 &match?({:nested_actual, {1, 0}, _, _, _}, &1)
               )

      assert outcome_records(c, "nested") == []
      assert budget_status(c, "root") == %{committed: 8, reserved: 0}
      send(provider, {:result, %{}})
      send(provider2, {:result, %{}})
    end
  end

  describe "replay_is_equal (settled parent over the cap)" do
    test "a restart after the stop gives an equal view, slots, Budgets and record count, twice" do
      %{engine: engine, c: c, bindings: bindings, provider: provider} = over_cap_run()
      first = footprint(c, engine)
      engine = restart(c, engine, bindings: bindings)
      assert footprint(c, engine) == first
      engine = restart(c, engine, bindings: bindings)
      assert footprint(c, engine) == first
      refute_receive {:effect_started, _, _}, 300
      send(provider, {:result, %{}})
    end
  end

  # ELZ-192: a child finish is admitted only when control has room to keep it.
  #
  # Twenty-eight parents are open together. Each has a child whose tool cost stays open
  # (so its parent cannot settle at the finish) and whose finish has a payload at the
  # payload bound (65,536 JSON bytes). A parent and the tool call of its child hold two
  # of the 64 active slots each: 28 parents leave room for the request of the next
  # child at any order of the engine's own steps (30 reached the bound by chance); the
  # request cap is 100.
  @parents 28
  @finish_room_budget_ms 180_000

  # `script.(i)` is the script of the child of parent "n<i>". The parents expire at
  # 20,000 ms; their tool costs at 40,000 ms.
  defp room_run({scenario, script}) do
    started_at = System.monotonic_time(:millisecond)
    deadline = started_at + @finish_room_budget_ms
    ids = Enum.to_list(1..@parents)
    children = Map.new(ids, fn i -> {"n#{i}", script.(i)} end)

    # One parent and one quick local action in each request of the root: the root asks
    # the next parent when the quick action of the last one is done, so that the finish
    # of a child settles before the next parent is asked.
    root =
      for i <- ids,
          do: request([action("n#{i}", "nested_callable"), action("q#{i}", "local_work")])

    {c, bindings} =
      nested_setup(children,
        pattern: {TestPattern, :scripted, %{name: "root", script: root}},
        request_cap: 100,
        budget: %{cap: 10_000, unit: "credits", id: "budget", incarnation: "sealed"}
      )

    bindings =
      Map.update!(bindings, "nested_callable", fn binding ->
        %{
          binding
          | facts: fn a -> %{binding.facts.(a) | deadline_ms: 20_000} end,
            nested: fn a ->
              Map.put(%{binding.nested.(a) | mfa: {TestPattern, :waiting}}, :state_bytes, 1_024)
            end
        }
      end)

    engine = start(c, bindings: bindings)
    assert {:ok, :applied} = send_input(engine)

    wait_for_finish_status(
      engine,
      &Enum.all?(ids, fn i -> settled?(&1, "done-#{i}") end),
      started_at,
      deadline
    )

    elapsed = System.monotonic_time(:millisecond) - started_at
    IO.puts("ELZ-565 finish-room setup #{scenario} took #{elapsed} ms")

    {c, engine, bindings}
  end

  defp big_script(i), do: [{:tool_finish, "slow-#{i}", "done-#{i}", i}]

  # The callable of a parent is named by the key of its slot. Returns id => number i of
  # the parent "n<i>".
  defp parent_numbers(state) do
    for {{request, index}, slot} <- state.slots, slot.kind == "nested_callable", into: %{} do
      {"#{request}:#{index}", String.to_integer(String.trim_leading(slot.action_id, "n"))}
    end
  end

  defp kept_finishes(state) do
    for {id, node} <- state.control.callables, id != "root", node[:finish] != nil, into: %{} do
      {id, node.finish}
    end
  end

  defp open_children(state) do
    for {id, node} <- state.control.callables,
        id != "root",
        node[:finish] == nil,
        node.closed == false,
        do: id
  end

  defp slot_key(c, action_id) do
    Enum.find_value(unit_state(c).slots, fn {key, slot} ->
      if slot.action_id == action_id, do: key
    end)
  end

  # The bound holds in the form that control_headroom/1 recomputes from the unit state.
  defp bound_holds!(c), do: assert(control_headroom(unit_state(c)) >= 0)

  defp cost_known(c, engine, tool_id) do
    RunEngine.input(
      engine,
      "cost-" <> tool_id,
      result(tool_id),
      verified(%{occurrence: slot_key(c, tool_id), actual: 1, dispatch: "dispatched"})
    )
  end

  defp refusal_to_child(i) do
    name = "n#{i}"
    done = "done-#{i}"

    assert_receive {:pattern_input, ^name,
                    %{
                      "action_id" => ^done,
                      "outcome" => "refused",
                      "payload" => %{"reason" => "record_size"}
                    }},
                   5_000
  end

  describe "finish-room status wait" do
    test "the poll deadline reports the last view when the engine keeps answering" do
      view = %{phase: :running, request_count: 1}
      engine = status_proxy(view, :always)
      assert_finish_wait_failure(start_finish_wait(engine), "poll deadline exhausted", view)
    end

    test "a stalled status call reports the earlier view within the remaining deadline" do
      view = %{phase: :running, request_count: 1}
      engine = status_proxy(view, :once)
      task = start_finish_wait(engine)

      assert_receive {:status_stalled, ^engine}
      assert_finish_wait_failure(task, "status call timed out", view)
    end
  end

  defp start_finish_wait(engine) do
    Task.async(fn ->
      started_at = System.monotonic_time(:millisecond)

      assert_raise ExUnit.AssertionError, fn ->
        wait_for_finish_status(engine, fn _ -> false end, started_at, started_at + 1_000)
      end
    end)
  end

  defp assert_finish_wait_failure(task, phase, view) do
    outcome = Task.yield(task, 3_000) || Task.shutdown(task, :brutal_kill)
    assert {:ok, %ExUnit.AssertionError{message: message}} = outcome
    assert message =~ "Finish-room setup #{phase}"
    assert message =~ ~r/after \d+ ms/
    assert message =~ "Last successful view was #{inspect(view)}."
  end

  defp status_proxy(view, mode) do
    parent = self()
    pid = spawn_link(fn -> status_proxy_loop(parent, view, mode) end)
    on_exit(fn -> send(pid, :stop) end)
    pid
  end

  defp status_proxy_loop(parent, view, mode) do
    receive do
      {:"$gen_call", _caller, :status} when mode == :stalled ->
        send(parent, {:status_stalled, self()})
        status_proxy_loop(parent, view, mode)

      {:"$gen_call", caller, :status} ->
        GenServer.reply(caller, {:ok, view})
        status_proxy_loop(parent, view, if(mode == :once, do: :stalled, else: mode))

      :stop ->
        :ok
    end
  end

  describe "finish_without_room_is_refused" do
    @tag timeout: 240_000
    test "the finish that would pass the bound is refused with record_size, the earlier ones are kept, and the parent expires later" do
      {c, engine, _} = room_run({:refusal, &big_script/1})
      state = unit_state(c)
      parents = parent_numbers(state)
      bound_holds!(c)

      kept = kept_finishes(state)
      open = open_children(state)

      # How many finishes of 65,536 JSON bytes fit beside 28 open parents is printed
      # below; the test needs only that some fit and some do not.
      IO.puts("ELZ-192: #{map_size(kept)} of #{@parents} finishes fit, #{length(open)} refused")
      assert map_size(kept) + length(open) == @parents
      assert map_size(kept) >= 1
      assert open != []

      # No finish fits now: a refusal was a lack of room, not a refusal in advance.
      assert control_headroom(state) < 65_536

      # Every kept finish is exact; every refused child got the ordinary refusal.
      for {id, finish} <- kept do
        assert finish == %{
                 schema_id: "result",
                 schema_version: 1,
                 payload: TestPattern.sized_payload(parents[id])
               }
      end

      for id <- open, do: refusal_to_child(parents[id])

      # The parent of a refused finish is not completed by it: its slot is open and its
      # child callable is open.
      view = view(engine)

      for id <- open do
        i = parents[id]
        assert slot_by(view, "done-#{i}").outcome == "refused"
        parent = slot_by(view, "n#{i}")
        assert parent.phase == :running
        refute Map.has_key?(parent, :outcome)
        assert state.control.callables[id].closed == false
      end

      # The engine answers the next input, and the bound still holds.
      assert {:ok, :applied} = RunEngine.input(engine, "next", wake(), verified())
      bound_holds!(c)
      state = unit_state(c)
      assert kept_finishes(state) == kept
      assert Enum.sort(open_children(state)) == Enum.sort(open)

      # The deadline of the parents passes. An input of the same Attempt at or after it,
      # with the Run not terminal, settles each open parent by the existing expiry.
      Agent.update(c.clock, fn _ -> 20_000 end)
      assert {:ok, :applied} = RunEngine.input(engine, "expire", wake(), verified())
      view = view(engine)
      state = unit_state(c)

      for id <- open do
        i = parents[id]
        parent = slot_by(view, "n#{i}")
        assert parent.phase == :settled
        assert parent.outcome == "expired"
        assert state.slots[slot_key(c, "n#{i}")][:actual] == nil
      end

      bound_holds!(c)
      assert {:ok, :applied} = RunEngine.input(engine, "after-expiry", wake(), verified())
      bound_holds!(c)
    end
  end

  describe "room_comes_back" do
    @tag timeout: 240_000
    test "after one parent settles, a finish of the size that was refused is admitted and kept" do
      script = fn i ->
        big_script(i) ++ [:wait, {:tool_finish, "second-#{i}", "again-#{i}", "again-#{i}"}]
      end

      {c, engine, _} = room_run({:room_comes_back, script})
      state = unit_state(c)
      parents = parent_numbers(state)
      kept = kept_finishes(state)
      refused = open_children(state) |> Enum.sort() |> hd()
      settling = Map.keys(kept) |> Enum.sort() |> hd()
      refused_i = parents[refused]
      settling_i = parents[settling]
      refusal_to_child(refused_i)

      # One parent settles: its cost is known, so its outcome carries the kept finish
      # and the finish leaves control.
      assert {:ok, :applied} = cost_known(c, engine, "slow-#{settling_i}")
      wait_for(engine, &settled?(&1, "n#{settling_i}"))
      assert slot_by(view(engine), "n#{settling_i}").outcome == "completed"
      refute Map.has_key?(unit_state(c).control.callables[settling], :finish)
      bound_holds!(c)

      # The refused child asks again, on its next outcome, with a finish of the size that
      # was refused. There is room now: it is admitted and kept, whole.
      assert {:ok, :applied} = cost_known(c, engine, "slow-#{refused_i}")
      wait_unit(c, &(&1.control.callables[refused][:finish] != nil), 2_000)
      node = unit_state(c).control.callables[refused]
      assert node.closed

      assert node[:finish] == %{
               schema_id: "result",
               schema_version: 1,
               payload: TestPattern.sized_payload("again-#{refused_i}")
             }

      bound_holds!(c)

      # Its second tool call still holds the cost open: the finish stays in control
      # until that cost is known, then the parent gets it whole.
      assert slot_by(view(engine), "n#{refused_i}").phase == :running
      assert {:ok, :applied} = cost_known(c, engine, "second-#{refused_i}")
      wait_for(engine, &settled?(&1, "n#{refused_i}"))
      assert slot_by(view(engine), "n#{refused_i}").outcome == "completed"
      name = "n#{refused_i}"
      payload = TestPattern.sized_payload("again-#{refused_i}")

      assert_receive {:pattern_input, "root",
                      %{"action_id" => ^name, "outcome" => "completed", "payload" => ^payload}},
                     5_000

      bound_holds!(c)
    end
  end

  describe "smaller_finish_fits" do
    @tag timeout: 240_000
    test "after the refusal a finish with a small payload of the same child is admitted and reaches the parent" do
      small = %{"choice" => "small"}
      script = fn i -> big_script(i) ++ [{:finish_with, "small-#{i}", small}] end
      {c, engine, _} = room_run({:smaller_finish, script})
      state = unit_state(c)
      parents = parent_numbers(state)

      # Each refused child sends its small finish at once, on its refusal; it is kept.
      assert open_children(state) == []
      kept = kept_finishes(state)
      assert map_size(kept) == @parents
      smalls = for {id, %{payload: ^small}} <- kept, do: id
      assert smalls != []
      assert length(smalls) < @parents
      bound_holds!(c)

      small_id = hd(smalls)
      i = parents[small_id]
      refusal_to_child(i)
      assert slot_by(view(engine), "done-#{i}").outcome == "refused"
      assert slot_by(view(engine), "small-#{i}").outcome == "completed"
      assert unit_state(c).control.callables[small_id].closed

      # The cost of the child becomes known: the parent gets the small finish by the
      # existing rules.
      assert {:ok, :applied} = cost_known(c, engine, "slow-#{i}")
      wait_for(engine, &settled?(&1, "n#{i}"))
      assert slot_by(view(engine), "n#{i}").outcome == "completed"

      assert_receive {:pattern_input, "root", %{"action_id" => "n" <> _, "payload" => ^small}},
                     5_000

      bound_holds!(c)
    end
  end

  describe "replay_is_equal (finish without room)" do
    @tag timeout: 240_000
    test "a restart after the refusal gives an equal view and journal, and the refused finish is not asked again" do
      {c, engine, bindings} = room_run({:replay_equal, &big_script/1})
      state = unit_state(c)
      parents = parent_numbers(state)
      open = open_children(state)
      assert open != []
      for id <- open, do: refusal_to_child(parents[id])
      refused = for id <- open, do: "done-#{parents[id]}"
      records = fn -> Map.new(refused, fn id -> {id, outcome_records(c, id)} end) end
      before = records.()
      assert Enum.all?(before, fn {_, found} -> length(found) == 1 end)

      # As in the other replay tests, the Attempt changes first: every open slot is
      # closed, and a restart must give the same view, slots, Budgets and journal.
      change_attempt(engine)
      first = footprint(c, engine)
      engine = restart(c, engine, bindings: bindings)
      assert footprint(c, engine) == first
      engine = restart(c, engine, bindings: bindings)
      assert footprint(c, engine) == first
      bound_holds!(c)

      # The refused finish is not asked again: one record each and none new, and no
      # child pattern got a second refusal.
      assert records.() == before
      refute_receive {:pattern_input, "n" <> _, %{"outcome" => "refused"}}, 300
      assert length(rows(c)) == first.records
    end

    @tag timeout: 240_000
    test "the unit alone replays an equal state and journal right after the refusal" do
      {c, engine, bindings} = room_run({:unit_replay, &big_script/1})
      state = unit_state(c)
      parents = parent_numbers(state)
      open = open_children(state)
      assert open != []
      for id <- open, do: refusal_to_child(parents[id])
      refused = for id <- open, do: "done-#{parents[id]}"
      records = fn -> Map.new(refused, fn id -> {id, outcome_records(c, id)} end) end
      sent = records.()
      assert Enum.all?(sent, fn {_, found} -> length(found) == 1 end)
      before = unit_state(c)
      count = length(rows(c))

      # No engine runs, so no recovery step reconciles the sent tool calls: the unit
      # folds the journal and nothing else.
      GenServer.stop(engine)
      stop_settled_unit!(c.directory, c.prefix)
      assert {:ok, _} = DynamicUnits.start(c.directory, c.prefix)
      assert unit_state(c) == before
      assert length(rows(c)) == count
      bound_holds!(c)

      # The engine then recovers on that state and does not ask the refused finish again.
      assert :ok = DynamicUnits.stop(c.directory, c.prefix)
      Agent.update(c.host_mode, fn _ -> :recover end)
      start(c, bindings: bindings)
      assert records.() == sent
      refute_receive {:pattern_input, "n" <> _, %{"outcome" => "refused"}}, 300
      bound_holds!(c)
    end

    @tag timeout: 240_000
    test "a restart with the refusal in place changes nothing a second restart would change" do
      {c, engine, bindings} = room_run({:second_restart, &big_script/1})
      state = unit_state(c)
      parents = parent_numbers(state)
      open = open_children(state)
      for id <- open, do: refusal_to_child(parents[id])
      refused = for id <- open, do: "done-#{parents[id]}"
      records = fn -> Map.new(refused, fn id -> {id, outcome_records(c, id)} end) end
      before = records.()

      # The first restart reconciles the sent tool calls (their cost becomes unknown).
      # After it, the state is a fixed point: another restart gives the same view,
      # slots, Budgets and journal, and the refusal is not recorded or asked again.
      engine = restart(c, engine, bindings: bindings)
      first = footprint(c, engine)
      engine = restart(c, engine, bindings: bindings)
      assert footprint(c, engine) == first
      assert records.() == before
      refute_receive {:pattern_input, "n" <> _, %{"outcome" => "refused"}}, 300
      assert length(rows(c)) == first.records
      bound_holds!(c)
    end
  end

  # ELZ-232. Each callable has a state bound (`state_bytes` of its nested binding, 65,536
  # bytes when the key is absent). While the callable is open, control reserves the whole
  # bound, and a nested start is kept only when the state after it fits. The groups below
  # start parents whose children wait, so every child stays open.
  #
  # `ids` are the nested actions of the one request of the root (the callable of the
  # action at index i is "1:i"). Options: `scripts` (id => script of the child, default
  # [:wait]), `bytes` (id => `state_bytes`; the key is absent for an id that is not in it),
  # `initials` (id => initial state of the child), `estimates` (id => estimate of the
  # action, 10 when absent), `extra` (ids of children that a child starts) and `tail` (more script items of the
  # root, after its request). The parents expire at 20,000 ms and the clock stays at
  # 2,000, so they stay open; each holds an estimate of 10 of the root Budget.
  @bound_k 32

  defp bound_ids(count), do: for(i <- 1..count, do: "s#{i}")

  defp bound_run(ids, opts \\ []) do
    scripts = Keyword.get(opts, :scripts, %{})
    bytes = Keyword.get(opts, :bytes, %{})
    initials = Keyword.get(opts, :initials, %{})
    estimates = Keyword.get(opts, :estimates, %{})
    deadlines = Keyword.get(opts, :deadlines, %{})
    # `extra`: ids of children that a child starts (not in the request of the root).
    children =
      Map.new(ids ++ Keyword.get(opts, :extra, []), fn id ->
        {id, Map.get(scripts, id, [:wait])}
      end)

    root =
      [request(Enum.map(ids, &action(&1, "nested_callable")))] ++ Keyword.get(opts, :tail, [])

    {c, bindings} =
      nested_setup(children,
        pattern: {TestPattern, :waiting, %{name: "root", script: root}},
        request_cap: 100,
        budget: %{cap: 10_000, unit: "credits", id: "budget", incarnation: "sealed"}
      )

    bindings =
      Map.update!(bindings, "nested_callable", fn binding ->
        %{
          binding
          | facts: fn a ->
              facts = %{binding.facts.(a) | deadline_ms: Map.get(deadlines, a["id"], 20_000)}
              %{facts | estimate: Map.get(estimates, a["id"], facts.estimate)}
            end,
            nested: fn a ->
              facts = %{binding.nested.(a) | mfa: {TestPattern, :waiting}}

              facts =
                case Map.fetch(bytes, a["id"]) do
                  {:ok, value} -> Map.put(facts, :state_bytes, value)
                  :error -> facts
                end

              case Map.fetch(initials, a["id"]) do
                {:ok, initial} -> %{facts | initial_state: initial}
                :error -> facts
              end
            end
        }
      end)

    engine = start(c, bindings: bindings)
    assert {:ok, :applied} = bounded(fn -> send_input(engine) end, 30_000)
    {c, engine, bindings}
  end

  defp encoded(term), do: :erlang.term_to_binary(term, [:deterministic, {:minor_version, 2}])

  # A state of the pattern `waiting` whose encoding has exactly `size` bytes.
  defp padded_state(name, size) do
    base = byte_size(encoded(%{name: name, script: [:wait], pad: ""}))
    %{name: name, script: [:wait], pad: :binary.copy("p", size - base)}
  end

  defp callable_of(c, action_id) do
    {request, index} = slot_key(c, action_id)
    "#{request}:#{index}"
  end

  defp kept_ids(c, ids),
    do: Enum.filter(ids, &Map.has_key?(unit_state(c).control.callables, callable_of(c, &1)))

  # The records of the protocol input of one action: its outcome and its correlation.
  defp outcome_correlations(c, action_id) do
    for row <- rows(c),
        row.kind == "input",
        {1, {_id, %{kind: :protocol, input: %{"action_id" => ^action_id}} = rec}} <-
          [:erlang.binary_to_term(row.payload, [:safe])],
        do: rec
  end

  defp refused_to_root(id, reason) do
    assert_receive {:pattern_input, "root",
                    %{
                      "action_id" => ^id,
                      "outcome" => "refused",
                      "payload" => %{"reason" => ^reason}
                    }},
                   5_000
  end

  describe "nested_start_without_room_is_refused" do
    @tag timeout: 240_000
    test "the start that would pass the bound is refused with record_size, the earlier children are kept exactly" do
      ids = bound_ids(@bound_k)
      {c, engine, _} = bound_run(ids)
      state = unit_state(c)
      kept = kept_ids(c, ids)
      n = length(kept)
      refused = ids -- kept

      IO.puts("ELZ-232: #{n} of #{@bound_k} nested starts fit")
      IO.puts("ELZ-232: headroom after the run #{control_headroom(state)}")
      assert n >= 1
      assert refused != []
      # No start of the default bound fits now: a refusal was a lack of room.
      assert control_headroom(state) < 65_536
      # The starts are applied in the order of the request: the kept ones come first.
      assert kept == Enum.take(ids, n)
      assert refused == Enum.drop(ids, n)

      # Every kept child is in control with its exact state (its wait taken at the
      # start) and the default bound of 65,536; it has its Budget.
      for id <- kept do
        node = state.control.callables[callable_of(c, id)]
        assert node.state == %{name: id, script: []}
        assert node.state_bytes == 65_536
        assert node.closed == false
        assert Map.has_key?(state.control.budgets, callable_of(c, id))
      end

      # Nothing else is in control: the root and the kept children only.
      assert map_size(state.control.callables) == n + 1
      assert map_size(state.control.budgets) == n + 1

      # Every refused parent action got the ordinary refusal, with actual 0 and nothing
      # dispatched, and has no callable and no Budget.
      for id <- refused do
        refused_to_root(id, "record_size")
        cid = callable_of(c, id)
        refute Map.has_key?(state.control.callables, cid)
        refute Map.has_key?(state.control.budgets, cid)
        slot = state.slots[slot_key(c, id)]
        assert slot.phase == :settled
        assert slot.outcome == "refused"

        assert [rec] = outcome_correlations(c, id)
        assert rec.input["outcome"] == "refused"
        assert rec.input["payload"]["reason"] == "record_size"
        assert rec.correlation[:actual] == 0
        assert rec.correlation[:dispatch] == "not_dispatched"
      end

      # The refused starts hold no estimate: only the kept parents do; nothing is
      # committed.
      assert budget_status(c, "root") == %{committed: 0, reserved: 10 * n}

      # The bound holds, the engine answers the next input, and the bound holds again.
      bound_holds!(c)

      assert {:ok, :applied} =
               RunEngine.input(engine, "next", wake(), verified())

      bound_holds!(c)
      assert kept_ids(c, ids) == kept
    end
  end

  # The journal as {kind, term}: an "input" row holds the record, a "result" row the
  # state after the input before it.
  defp journal_terms(c) do
    for row <- rows(c) do
      {1, {_, term}} = :erlang.binary_to_term(row.payload, [:safe])
      {row.kind, term}
    end
  end

  describe "declared_bound_decides" do
    @tag timeout: 240_000
    test "a child with no state_bytes is refused at the same place as one that declares 65,536, and a smaller bound lets every child in" do
      ids = bound_ids(@bound_k)
      {a, engine_a, _} = bound_run(ids)
      kept_a = kept_ids(a, ids)
      GenServer.stop(engine_a)
      Process.unregister(:run_engine_observer)

      {b, engine_b, _} = bound_run(ids, bytes: Map.new(ids, &{&1, 65_536}))
      kept_b = kept_ids(b, ids)
      GenServer.stop(engine_b)
      Process.unregister(:run_engine_observer)

      {s, _, _} = bound_run(ids, bytes: Map.new(ids, &{&1, 1_024}))
      kept_s = kept_ids(s, ids)

      IO.puts(
        "ELZ-232: no key #{length(kept_a)}, 65,536 declared #{length(kept_b)}, 1,024 declared #{length(kept_s)} of #{@bound_k}"
      )

      assert kept_a != []
      assert length(kept_a) < @bound_k
      assert kept_b == kept_a
      assert hd(ids -- kept_a) == hd(ids -- kept_b)

      for id <- kept_b,
          do: assert(unit_state(b).control.callables[callable_of(b, id)].state_bytes == 65_536)

      # The declared bound is what decides: with 1,024 every start fits beside the rest.
      assert kept_s == ids

      for id <- ids,
          do: assert(unit_state(s).control.callables[callable_of(s, id)].state_bytes == 1_024)

      bound_holds!(a)
      bound_holds!(b)
      bound_holds!(s)
    end

    @tag timeout: 240_000
    test "beside children of the default bound that are refused, a child with state_bytes 1,024 is kept and runs" do
      defaults = bound_ids(@bound_k)

      {c, engine, _} =
        bound_run(defaults ++ ["d"],
          bytes: %{"d" => 1_024},
          scripts: %{"d" => [request([action("d-work")])]}
        )

      state = unit_state(c)
      kept = kept_ids(c, defaults)
      n = length(kept)
      IO.puts("ELZ-232: #{n} of #{@bound_k} default children fit beside a child of 1,024")
      assert n >= 1
      assert n < @bound_k

      # The children of 65,536 after the first refusal are all refused; "d" comes last and
      # is kept.
      assert kept == Enum.take(defaults, n)
      d = state.control.callables[callable_of(c, "d")]
      assert d.state_bytes == 1_024
      assert d.closed == false

      for id <- Enum.drop(defaults, n) do
        refused_to_root(id, "record_size")
        refute Map.has_key?(state.control.callables, callable_of(c, id))
      end

      # It started, asked its one action and got the outcome of it.
      assert_receive {:pattern_input, "d", %{"kind" => "start"}}, 5_000

      assert_receive {:pattern_input, "d", %{"action_id" => "d-work", "outcome" => "completed"}},
                     5_000

      bound_holds!(c)

      assert {:ok, :applied} =
               RunEngine.input(engine, "next", wake(), verified())

      bound_holds!(c)
    end
  end

  describe "root_state_can_grow" do
    @tag timeout: 240_000
    test "with control near the bound the root returns a state of exactly 65,536 bytes: it is stored and the step passes" do
      ids = bound_ids(@bound_k)
      {c, engine, _} = bound_run(ids, tail: [{:grow, 65_536}])
      state = unit_state(c)
      kept = kept_ids(c, ids)
      n = length(kept)
      assert n >= 1
      assert n < @bound_k
      assert kept == Enum.take(ids, n)

      root = state.control.callables["root"]
      assert byte_size(encoded(root.state)) == 65_536
      assert root.state.script == []
      assert root.state_bytes == 65_536

      # Control was near the bound when the root grew: the first state of the Run that
      # holds the grown root has less than two states of room, and the bound holds in
      # it and in the state before it, the same way.
      states = for {"result", %{control: _} = st} <- journal_terms(c), do: st
      grown = Enum.find_index(states, &Map.has_key?(&1.control.callables["root"].state, :pad))
      assert is_integer(grown) and grown > 0

      IO.puts(
        "ELZ-232: headroom #{control_headroom(Enum.at(states, grown - 1))} before the root grows, #{control_headroom(Enum.at(states, grown))} after"
      )

      assert control_headroom(Enum.at(states, grown)) < 131_072
      assert control_headroom(Enum.at(states, grown - 1)) >= 0
      assert control_headroom(Enum.at(states, grown)) >= 0
      refute Map.has_key?(Enum.at(states, grown - 1).control.callables["root"].state, :pad)
      refused = ids -- kept
      for id <- refused, do: refused_to_root(id, "record_size")

      bound_holds!(c)

      assert {:ok, :applied} =
               RunEngine.input(engine, "next", wake(), verified())

      bound_holds!(c)
      assert byte_size(encoded(unit_state(c).control.callables["root"].state)) == 65_536
      assert kept_ids(c, ids) == kept
    end
  end

  describe "state_over_its_bound_is_not_stored" do
    @tag timeout: 240_000
    test "a state of 1,025 bytes of a child with state_bytes 1,024 is not stored, one of 1,024 bytes is" do
      scripts = %{
        "g1" => [request([action("hold-1", "tool_call")]), {:grow, 1_025}],
        "g2" => [request([action("hold-2", "tool_call")]), {:grow, 1_024}]
      }

      {c, engine, _} =
        bound_run(["g1", "g2"], scripts: scripts, bytes: %{"g1" => 1_024, "g2" => 1_024})

      # Both children hold a tool call that the provider has not answered.
      assert_receive {:effect_started, p1, _}, 5_000
      assert_receive {:effect_started, p2, _}, 5_000

      for tool <- ["hold-1", "hold-2"] do
        wait_unit(
          c,
          fn s ->
            Enum.any?(s.slots, fn {_, sl} -> sl.action_id == tool and sl.phase == :running end)
          end,
          2_000
        )
      end

      old1 = unit_state(c).control.callables["1:0"].state
      old2 = unit_state(c).control.callables["1:1"].state
      assert old1 == %{name: "g1", script: [{:grow, 1_025}]}
      assert old2 == %{name: "g2", script: [{:grow, 1_024}]}

      # The first child grows to 1,025 bytes: its state is not stored.
      assert {:ok, :applied} = cost_known(c, engine, "hold-1")

      assert_receive {:pattern_input, "g1", %{"action_id" => "hold-1", "outcome" => "completed"}},
                     5_000

      invalid =
        for {"result", %{control: _} = st} <- journal_terms(c),
            st.control.classification == :invalid_pattern_state,
            do: st

      assert [rejected] = invalid
      assert rejected.control.callables["1:0"].state == old1
      assert unit_state(c).control.callables["1:0"].state == old1
      assert unit_state(c).control.callables["1:0"].state_bytes == 1_024
      bound_holds!(c)

      # The second child grows to exactly its bound: the state is stored.
      assert {:ok, :applied} = cost_known(c, engine, "hold-2")

      assert_receive {:pattern_input, "g2", %{"action_id" => "hold-2", "outcome" => "completed"}},
                     5_000

      stored = unit_state(c).control.callables["1:1"].state
      assert stored != old2
      assert stored.script == []
      assert byte_size(encoded(stored)) == 1_024
      assert unit_state(c).control.callables["1:0"].state == old1
      bound_holds!(c)

      for provider <- [p1, p2], do: send(provider, {:result, %{}})
    end
  end

  describe "bound_is_validated" do
    @tag timeout: 240_000
    test "a bound outside 1 to 65,536, a bound that is no integer and an initial state over its bound are refused with nested_input" do
      ids = ["z0", "z1", "z2", "z3", "ok"]
      over = padded_state("z3", 1_025)
      exact = padded_state("ok", 1_024)
      assert byte_size(encoded(over)) == 1_025
      assert byte_size(encoded(exact)) == 1_024

      {c, engine, _} =
        bound_run(ids,
          bytes: %{"z0" => 0, "z1" => 65_537, "z2" => "1024", "z3" => 1_024, "ok" => 1_024},
          initials: %{"z3" => over, "ok" => exact}
        )

      state = unit_state(c)
      refused = ["z0", "z1", "z2", "z3"]

      for id <- refused do
        refused_to_root(id, "nested_input")
        cid = callable_of(c, id)
        refute Map.has_key?(state.control.callables, cid)
        refute Map.has_key?(state.control.budgets, cid)
        assert state.slots[slot_key(c, id)].outcome == "refused"
        assert [rec] = outcome_correlations(c, id)
        assert rec.input["payload"]["reason"] == "nested_input"
        assert rec.correlation == %{actual: 0, occurrence: slot_key(c, id)}
      end

      # No :nested record of a refused action is in the journal: only the kept one.
      assert [{:nested, occurrence, _, _, _}] =
               Enum.filter(journal(c), &match?({:nested, _, _, _, _}, &1))

      assert occurrence == slot_key(c, "ok")

      # An initial state of exactly the bound is kept, with that bound.
      node = state.control.callables[callable_of(c, "ok")]
      assert node.state_bytes == 1_024
      assert node.state == %{exact | script: []}
      assert map_size(state.control.callables) == 2
      assert map_size(state.control.budgets) == 2
      bound_holds!(c)

      assert {:ok, :applied} =
               RunEngine.input(engine, "next", wake(), verified())
    end
  end

  describe "refusal_leaves_no_trace_of_the_child" do
    @tag timeout: 240_000
    test "the state after the :nested record of a refused start equals the state before it, but for the release of the parent's reservation" do
      ids = bound_ids(@bound_k)
      {c, _, _} = bound_run(ids)
      kept = kept_ids(c, ids)
      refused = ids -- kept
      assert refused != []
      name = hd(refused)
      key = slot_key(c, name)

      terms = journal_terms(c)
      position = Enum.find_index(terms, &match?({"input", %{kind: :nested, occurrence: ^key}}, &1))
      assert is_integer(position) and position > 0
      assert {"result", before_step} = Enum.at(terms, position - 1)
      assert {"result", after_step} = Enum.at(terms, position + 1)

      IO.puts(
        "ELZ-232: #{length(terms)} journal rows, the refused :nested record is row #{position}"
      )

      # The child left nothing: counts, receipts, invocations, callables, Budgets (but
      # the one of the parent callable), requests and the other slots are equal.
      assert after_step.control.count == before_step.control.count
      assert after_step.control.receipts == before_step.control.receipts
      assert after_step.control.invocations == before_step.control.invocations
      assert after_step.control.callables == before_step.control.callables
      assert after_step.requests == before_step.requests
      assert Map.delete(after_step.slots, key) == Map.delete(before_step.slots, key)

      assert Map.delete(after_step.control.budgets, "root") ==
               Map.delete(before_step.control.budgets, "root")

      # The parent's Budget changes by the release of its reservation of 10.
      status = fn state ->
        {:Transition, _, {:some, {:status, status}}} =
          Elzoo.Budget.step(state.control.budgets["root"].state, {2_000, :status})

        Map.take(status, [:committed, :reserved])
      end

      assert status.(before_step).reserved - status.(after_step).reserved == 10
      assert status.(before_step).committed == status.(after_step).committed

      # The slot of the parent is refused for the lack of room, and nothing more.
      assert before_step.slots[key].phase == :ready
      assert after_step.slots[key].phase == :refusing
      assert after_step.slots[key].refusal == "record_size"
      bound_holds!(c)

      # The pattern may have seen the dropped start; no later input reaches the child.
      assert_receive {:pattern_input, ^name, %{"kind" => "start"}}, 5_000
      refute_receive {:pattern_input, ^name, _}, 500
    end
  end

  # Waits until the tool slot of each action is :running: the tool call is sent and holds,
  # so the child that asked it gets a later input only through the outcome of that call.
  defp holds_running(c, tool_ids) do
    wait_unit(
      c,
      fn s ->
        running = for {_, slot} <- s.slots, slot.phase == :running, do: slot.action_id
        Enum.all?(tool_ids, &(&1 in running))
      end,
      2_000
    )
  end

  # The case of issue #502. Offer 31 nested starts whose default-bound child scripts
  # grow to exactly their bound on the tool outcome. At the start every state is small, so
  # without a reserve for the growth more starts are kept than the bound allows once they
  # have grown. `order` sorts the kept children for the order of their outcomes.
  defp growth_after_start(order, scenario, held? \\ false) do
    setup_started = System.monotonic_time(:millisecond)
    ids = bound_ids(31)

    scripts =
      Map.new(ids, &{&1, [request([action("hold-#{&1}", "tool_call")]), {:grow, 65_536}]})

    {c, engine, bindings} = bound_run(ids, scripts: scripts)
    kept = kept_ids(c, ids)

    # A kept child whose request for its tool call has no room asks nothing: it holds no
    # call and gets no later input. A kept child whose call's admission has no room (it
    # counts the call's Budget reservation and the wait that the call lists, ELZ-430) gets
    # the call refused and grows on that outcome. The others hold one each.
    wait_unit(c, fn s ->
      Enum.all?(s.slots, fn {_, slot} ->
        not String.starts_with?(slot.action_id, "hold-") or slot.phase in [:running, :settled]
      end)
    end)

    calls = Map.new(unit_state(c).slots, fn {_, slot} -> {slot.action_id, slot} end)
    holders = Enum.filter(kept, &match?(%{phase: :running}, calls["hold-#{&1}"]))
    refused = Enum.filter(kept, &match?(%{outcome: "refused"}, calls["hold-#{&1}"]))
    holds_running(c, Enum.map(holders, &"hold-#{&1}"))

    facts =
      "offered=#{length(ids)} kept=#{length(kept)} holders=#{length(holders)} grew_on_refusal=#{length(refused)}"

    growth_phase(scenario, :setup, setup_started, facts)
    growth_started = System.monotonic_time(:millisecond)

    # The growth comes first and the counts after it: with no reserve a step fails here.
    for id <- order.(holders) do
      assert {:ok, :applied} = bounded(fn -> cost_known(c, engine, "hold-#{id}") end, 60_000)
      bound_holds!(c)
    end

    n = length(kept)

    IO.puts(
      "ELZ-232: #{n} of #{length(ids)} children that grow after the start are kept, #{length(holders)} of them hold a tool call and grew, #{length(refused)} grew on its refusal"
    )

    assert length(holders) >= 1
    assert n < length(ids)
    assert kept_ids(c, ids) == kept

    state = unit_state(c)

    for id <- holders do
      hold = "hold-#{id}"
      assert_receive {:pattern_input, ^id, %{"action_id" => ^hold, "outcome" => "completed"}}, 5_000
      node = state.control.callables[callable_of(c, id)]
      assert node.state_bytes == 65_536
      assert node.closed == false
      assert node.state.script == []
      assert byte_size(encoded(node.state)) == 65_536
    end

    for id <- refused do
      hold = "hold-#{id}"
      assert_receive {:pattern_input, ^id, %{"action_id" => ^hold, "outcome" => "refused"}}, 5_000
      node = state.control.callables[callable_of(c, id)]
      assert node.state.script == []
      assert byte_size(encoded(node.state)) == 65_536
    end

    # A kept child that got no later input keeps its small state.
    for id <- kept -- (holders ++ refused) do
      assert state.control.callables[callable_of(c, id)].state == %{
               name: id,
               script: [{:grow, 65_536}]
             }
    end

    for id <- ids -- kept do
      refused_to_root(id, "record_size")
      refute Map.has_key?(state.control.callables, callable_of(c, id))
    end

    # The unit is alive and answers the next input; the bound holds.
    bound_holds!(c)
    facts = facts <> " headroom=#{control_headroom(state)}"
    growth_phase(scenario, :growth_and_checks, growth_started, facts)
    assert {:ok, :applied} = growth_final_wake(engine, scenario, held?, facts)
    post_started = System.monotonic_time(:millisecond)
    bound_holds!(c)
    assert kept_ids(c, ids) == kept

    for id <- holders,
        do:
          assert(
            byte_size(encoded(unit_state(c).control.callables[callable_of(c, id)].state)) == 65_536
          )

    assert [_] =
             for(
               %{kind: "input", payload: payload} <- rows(c),
               {1, {"next", %{kind: :protocol, input: %{"kind" => "wake"}}}} <-
                 [:erlang.binary_to_term(payload, [:safe])],
               do: :next
             )

    growth_phase(scenario, :post_wake_checks, post_started, facts)
    {c, engine, bindings, holders}
  end

  defp growth_phase(scenario, phase, started, facts) do
    elapsed = System.monotonic_time(:millisecond) - started
    IO.puts("ELZ-586 scenario=#{scenario} phase=#{phase} elapsed_ms=#{elapsed} #{facts}")
  end

  defp growth_final_wake(engine, scenario, held?, facts) do
    started = System.monotonic_time(:millisecond)
    call = fn -> RunEngine.input(engine, "next", wake(), verified()) end

    try do
      reply = if held?, do: hold_final_wake(engine, call), else: call.()
      outcome = if reply == {:ok, :applied}, do: :applied, else: :unexpected_reply
      growth_phase(scenario, :final_wake, started, facts <> " outcome=#{outcome}")
      reply
    catch
      kind, reason ->
        growth_phase(scenario, :final_wake, started, facts <> " outcome=#{kind}")
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  # The held scenario uses the same public call as the unheld cases. The
  # independent monitored releaser observes the exact submitted request, not
  # a delay guessed from the fixture's startup. It always resumes the engine,
  # even if the old bounded/1 wrapper kills its waiting caller.
  defp hold_final_wake(engine, call) do
    parent = self()
    :ok = :sys.suspend(engine)

    {releaser, monitor} =
      spawn_monitor(fn ->
        try do
          await_final_submission(engine, System.monotonic_time(:millisecond) + 5_000)
          submitted = System.monotonic_time(:millisecond)
          Process.sleep(3_500)
          released = System.monotonic_time(:millisecond)
          send(parent, {:final_wake_released, self(), submitted, released})
        after
          if Process.alive?(engine), do: :sys.resume(engine)
        end
      end)

    try do
      reply = call.()
      returned = System.monotonic_time(:millisecond)
      assert_receive {:final_wake_released, ^releaser, submitted, released}, 5_000
      assert released - submitted >= 3_500
      assert returned >= released

      IO.puts(
        "ELZ-586 final_wake hold_ms=#{released - submitted}, returned_after_release_ms=#{returned - released}"
      )

      reply
    after
      receive do
        {:DOWN, ^monitor, :process, ^releaser, :normal} ->
          :ok

        {:DOWN, ^monitor, :process, ^releaser, _} ->
          if Process.alive?(engine), do: :sys.resume(engine)
          flunk("final wake releaser failed")
      after
        10_000 ->
          Process.exit(releaser, :kill)
          if Process.alive?(engine), do: :sys.resume(engine)
          flunk("final wake releaser did not complete")
      end
    end
  end

  defp await_final_submission(engine, deadline) do
    assert {:messages, messages} = Process.info(engine, :messages)

    if Enum.any?(messages, &match?({:"$gen_call", _, {:input, "next", %{"kind" => "wake"}, _}}, &1)) do
      :ok
    else
      assert System.monotonic_time(:millisecond) < deadline, "final wake was not submitted"
      Process.sleep(5)
      await_final_submission(engine, deadline)
    end
  end

  describe "state_grows_after_start" do
    @tag timeout: 240_000
    test "children that grow to their bound after the start: the bound holds at every input, in ascending order" do
      growth_after_start(& &1, :ascending)
    end

    @tag timeout: 240_000
    test "children that grow to their bound after the start: the bound holds at every input, in descending order" do
      growth_after_start(&Enum.reverse/1, :descending)
    end

    @tag timeout: 240_000
    test "the same grown state holds its submitted final wake past the old caller wait and applies it once" do
      growth_after_start(& &1, :held_final_wake, true)
    end
  end

  # Group 7. In one Run: the kept children A and B come first in the request of the root,
  # then 32 default children that wait, so that the later ones are refused. B holds two
  # tool calls: on the first it grows to its bound, on the second it finishes with a small
  # finish. A holds one and on its outcome asks a nested start, "late", that waits and has
  # the default bound: the start that was refused while B was open. Returns the Run after
  # the late start was kept.
  defp room_comes_back_run do
    defaults = bound_ids(32)
    ids = ["a", "b"] ++ defaults

    scripts = %{
      "a" => [
        request([action("hold-a", "tool_call")]),
        request([action("late", "nested_callable")])
      ],
      "b" => [
        request([action("hold-b1", "tool_call"), action("hold-b2", "tool_call")]),
        {:grow, 65_536},
        {:finish_with, "fin-b", %{"small" => true}}
      ]
    }

    {c, engine, bindings} =
      bound_run(ids, scripts: scripts, extra: ["late"], estimates: %{"late" => 1})

    kept = kept_ids(c, ids)
    assert "a" in kept and "b" in kept
    refused = defaults -- kept

    IO.puts(
      "ELZ-232: #{length(kept) - 2} of #{length(defaults)} default children kept beside A and B"
    )

    assert refused != []
    # One later default start is refused for a lack of room, with record_size.
    for id <- refused, do: refused_to_root(id, "record_size")
    holds_running(c, ["hold-a", "hold-b1", "hold-b2"])
    bound_holds!(c)

    # B grows to its bound on its first outcome: control and the reserve change by the
    # same amount.
    assert {:ok, :applied} = bounded(fn -> cost_known(c, engine, "hold-b1") end, 60_000)
    b = callable_of(c, "b")
    assert byte_size(encoded(unit_state(c).control.callables[b].state)) == 65_536
    assert unit_state(c).control.callables[b].closed == false
    bound_holds!(c)

    # B finishes on its second outcome. Its parent settles once the costs of both of its
    # calls are known; its node is then closed and holds no state.
    open_headroom = control_headroom(unit_state(c))
    assert open_headroom < 65_536
    assert {:ok, :applied} = bounded(fn -> cost_known(c, engine, "hold-b2") end, 60_000)

    wait_unit(
      c,
      fn s ->
        Enum.any?(s.slots, fn {_, sl} -> sl.action_id == "b" and sl.phase == :settled end)
      end,
      2_000
    )

    node = unit_state(c).control.callables[b]
    assert node.closed == true
    refute Map.has_key?(node, :state)
    assert node.state_bytes == 65_536
    bound_holds!(c)
    headroom = control_headroom(unit_state(c))

    IO.puts(
      "ELZ-232: control_headroom #{open_headroom} while B is open, #{headroom} before A asks its nested start"
    )

    # The room of B has come back: a state of the default bound fits now, and did not
    # before.
    assert headroom >= 65_536

    # A asks the start that was refused: the room of B has come back and it is kept.
    assert {:ok, :applied} = bounded(fn -> cost_known(c, engine, "hold-a") end, 60_000)

    wait_unit(
      c,
      fn s -> Enum.any?(s.slots, fn {_, sl} -> sl.action_id == "late" end) end,
      2_000
    )

    state = unit_state(c)
    late = callable_of(c, "late")
    assert state.control.callables[late].state_bytes == 65_536
    assert state.control.callables[late].closed == false
    assert Map.has_key?(state.control.budgets, late)
    assert state.slots[slot_key(c, "late")].phase == :running
    assert state.control.callables[late].state == %{name: "late", script: []}
    bound_holds!(c)
    {c, engine, bindings}
  end

  describe "room_comes_back_at_close" do
    @tag timeout: 240_000
    test "after B finishes its node is closed with no state and the start that was refused is kept" do
      {c, engine, _} = room_comes_back_run()
      bound_holds!(c)

      assert {:ok, :applied} =
               RunEngine.input(engine, "next", wake(), verified())

      bound_holds!(c)
    end

    @tag timeout: 240_000
    test "after a change of Attempt no node but the root holds a state" do
      {c, engine, _} = room_comes_back_run()

      open =
        for {id, node} <- unit_state(c).control.callables,
            id != "root",
            Map.has_key?(node, :state),
            do: id

      assert length(open) >= 3
      change_attempt(engine)
      state = unit_state(c)
      assert Map.has_key?(state.control.callables["root"], :state)

      for {id, node} <- state.control.callables, id != "root" do
        assert node.closed == true
        refute Map.has_key?(node, :state)
      end

      bound_holds!(c)
    end

    @tag timeout: 240_000
    test "after the end of the Run no node but the root holds a state" do
      {c, engine, _} = room_comes_back_run()

      open =
        for {id, node} <- unit_state(c).control.callables,
            id != "root",
            Map.has_key?(node, :state),
            do: id

      assert length(open) >= 3
      end_run(c)
      learn_end(engine)
      state = unit_state(c)
      assert Map.has_key?(state.control.callables["root"], :state)

      for {id, node} <- state.control.callables, id != "root" do
        assert node.closed == true
        refute Map.has_key?(node, :state)
      end

      bound_holds!(c)
    end
  end

  # The records of the outcome of each refused parent action: one each.
  defp refused_records(c, ids), do: Map.new(ids, &{&1, outcome_records(c, &1)})

  # No input reaches the callable of a refused start after the point that is observed.
  defp refute_inputs_to(ids) do
    for id <- ids, do: refute_receive({:pattern_input, ^id, _}, 300)
  end

  describe "replay_is_equal (state bound)" do
    @tag timeout: 240_000
    test "a restart after the refusal of a nested start gives an equal view, Budgets and journal, and the refused start is not asked again" do
      ids = bound_ids(@bound_k)
      {c, engine, bindings} = bound_run(ids)
      kept = kept_ids(c, ids)
      refused = ids -- kept
      assert kept != [] and refused != []
      for id <- refused, do: refused_to_root(id, "record_size")
      before = refused_records(c, refused)
      assert Enum.all?(before, fn {_, found} -> length(found) == 1 end)

      # As in the other replay tests, the Attempt changes first: every open slot is
      # closed, and a restart must give the same view, slots, Budgets and journal.
      change_attempt(engine)
      first = footprint(c, engine)
      flush_observer()
      engine = restart(c, engine, bindings: bindings)
      assert footprint(c, engine) == first
      engine = restart(c, engine, bindings: bindings)
      assert footprint(c, engine) == first
      bound_holds!(c)

      # The refused start is not asked again: one record each and none new, and no
      # input reaches a refused callable or any callable but the root.
      assert refused_records(c, refused) == before
      assert length(rows(c)) == first.records
      assert kept_ids(c, ids) == kept
      refute_inputs_to(ids)

      assert {:ok, :applied} =
               RunEngine.input(engine, "next", wake(), verified())

      bound_holds!(c)
    end

    @tag timeout: 240_000
    test "the unit alone replays an equal state and journal after the growth of the children" do
      {c, engine, bindings, holders} = growth_after_start(& &1, :replay)
      ids = bound_ids(31)
      kept = kept_ids(c, ids)
      refused = ids -- kept
      assert refused != []
      sent = refused_records(c, refused)
      assert Enum.all?(sent, fn {_, found} -> length(found) == 1 end)
      before = unit_state(c)
      count = length(rows(c))

      # No engine runs, so no recovery step reconciles the sent tool calls: the unit
      # folds the journal and nothing else.
      GenServer.stop(engine)
      stop_settled_unit!(c.directory, c.prefix)
      assert {:ok, _} = DynamicUnits.start(c.directory, c.prefix)
      assert unit_state(c) == before
      assert length(rows(c)) == count
      bound_holds!(c)

      for id <- holders,
          do:
            assert(
              byte_size(encoded(unit_state(c).control.callables[callable_of(c, id)].state)) ==
                65_536
            )

      # The engine then recovers on that state and does not ask the refused start again.
      assert :ok = DynamicUnits.stop(c.directory, c.prefix)
      Agent.update(c.host_mode, fn _ -> :recover end)
      flush_observer()
      start(c, bindings: bindings)
      assert refused_records(c, refused) == sent
      assert kept_ids(c, ids) == kept
      refute_inputs_to(refused)
      bound_holds!(c)
    end

    @tag timeout: 240_000
    test "a restart after the room came back at the close changes nothing a second restart would change" do
      {c, engine, bindings} = room_comes_back_run()
      defaults = bound_ids(32)
      refused = defaults -- kept_ids(c, defaults)
      assert refused != []
      before = refused_records(c, refused)
      assert Enum.all?(before, fn {_, found} -> length(found) == 1 end)
      late = callable_of(c, "late")
      nested = Enum.count(journal(c), &match?({:nested, _, _, _, _}, &1))

      # The first restart reconciles the sent tool calls. After it, the state is a fixed
      # point: another restart gives the same view, slots, Budgets and journal.
      flush_observer()
      engine = restart(c, engine, bindings: bindings)
      first = footprint(c, engine)
      engine = restart(c, engine, bindings: bindings)
      assert footprint(c, engine) == first
      assert length(rows(c)) == first.records
      assert refused_records(c, refused) == before
      assert Enum.count(journal(c), &match?({:nested, _, _, _, _}, &1)) == nested
      node = unit_state(c).control.callables[callable_of(c, "b")]
      assert node.closed == true
      refute Map.has_key?(node, :state)
      assert unit_state(c).control.callables[late].state_bytes == 65_536
      refute_inputs_to(refused)
      bound_holds!(c)

      assert {:ok, :applied} =
               RunEngine.input(engine, "next", wake(), verified())
    end
  end

  # ELZ-212. A control that applies its Run command drains before it replies.
  defp finish_under_ask(c) do
    require_approval(c)
    Map.update!(c.opts[:bindings], "finish", &%{&1 | effect_class: "publish"})
  end

  defp approval_key(c, view, action_id) do
    assert slot_by(view, action_id).phase == :approval
    {:ok, run} = Run.status(c.run, "run")
    assert [%{request_key: key}] = run.approvals
    key
  end

  defp consent_control(engine, key) do
    bounded(
      fn ->
        RunEngine.control(
          engine,
          "consent",
          %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
          verified()
        )
      end,
      60_000
    )
  end

  describe "approved_root_finish_ends_the_run" do
    test "the consent control replies after the drain: the Run is completed with no further input" do
      root = [
        request([action("src", "local_work")]),
        request([finish_action("root-done", %{"action_id" => "src"})])
      ]

      c = fixture(pattern: {TestPattern, :scripted, %{name: "root", script: root}})
      bindings = finish_under_ask(c)
      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = bounded(fn -> send_input(engine) end, 60_000)

      view =
        wait_for(
          engine,
          &match?(%{phase: :approval}, slot_by(&1, "root-done")),
          2_000
        )

      assert view.outcome == nil
      assert slot_by(view, "src").phase == :settled
      key = approval_key(c, view, "root-done")

      assert {:ok, :applied} = consent_control(engine, key)

      # No wait and no further input: the reply came after the drain.
      view = view(engine)
      assert view.outcome == :completed
      assert view.phase == :terminal
      assert view.stop_pending == nil
      assert {:ok, %{outcome: :completed}} = Run.status(c.run, "run")
    end
  end

  describe "approved_child_finish_reaches_its_parent" do
    test "the consent control for the finish of a child replies after the parent got the outcome" do
      payload = %{"choice" => "approve", "score" => 3}

      {c, bindings} =
        nested_setup(%{
          "nested" => [
            request([action("work", "local_work")]),
            request([finish_action("done", payload)])
          ]
        })

      bindings = Map.update!(bindings, "finish", &%{&1 | effect_class: "publish"})
      require_approval(c)
      engine = start(c, bindings: bindings)
      assert {:ok, :applied} = bounded(fn -> send_input(engine) end, 60_000)

      # The finish of the child waits for consent; the parent is still running.
      wait_unit(
        c,
        fn _ -> match?({:ok, %{approvals: [_ | _]}}, Run.status(c.run, "run")) end,
        2_000
      )

      assert slot_by(view(engine), "nested").phase == :running
      {:ok, run} = Run.status(c.run, "run")
      assert [%{request_key: key}] = run.approvals
      refute_receive {:pattern_input, "root", %{"action_id" => "nested"}}, 50

      assert {:ok, :applied} = consent_control(engine, key)

      # No wait and no further input: the reply came after the drain.
      parent = slot_by(view(engine), "nested")
      assert parent.phase == :settled
      assert parent.outcome == "completed"

      assert_receive {:pattern_input, "root", %{"action_id" => "nested"} = input}, 1_000

      assert %{
               "kind" => "action_outcome",
               "outcome" => "completed",
               "schema_id" => "result",
               "schema_version" => 1,
               "payload" => ^payload
             } = input

      # The child's one local_work step was the only cost: it reached the parent.
      assert unit_state(c).slots[{1, 0}].actual == 1
      assert %{committed: 1, reserved: 0} = budget_status(c, "1:0")
    end
  end

  describe "control_id_of_a_protocol_input_is_a_conflict" do
    test "a pause or continue control with the ID of an applied input is refused and the engine goes on" do
      c = fixture(pattern: {TestPattern, :step, %{requests: [request([action("a")])]}})
      engine = start(c, bindings: c.opts[:bindings])
      assert {:ok, :applied} = bounded(fn -> send_input(engine, "x") end, 60_000)
      assert [{^engine, _}] = Registry.lookup(Elzoo.RunEngine.TestRegistry, c.prefix)

      # The local work of the input settles first, so that no record is still coming.
      view = wait_for(engine, &settled?(&1, "a"), 2_000)
      count = length(rows(c))
      phase = view.phase

      controls = [
        {%{kind: :pause, pause_deadline: 50_000}, verified()},
        {%{kind: :continue, person_id: "person", run_deadline: 60_000},
         verified(%{verified_person: "person"})}
      ]

      for {command, context} <- controls do
        assert {:error, :input_id_conflict} =
                 bounded(fn -> RunEngine.control(engine, "x", command, context) end, 60_000)

        assert Process.alive?(engine)
        assert [{^engine, _}] = Registry.lookup(Elzoo.RunEngine.TestRegistry, c.prefix)
        assert length(rows(c)) == count
        assert view(engine).phase == phase
      end

      assert {:ok, :applied} =
               bounded(fn -> RunEngine.input(engine, "next", wake(), verified()) end, 60_000)

      assert Process.alive?(engine)
    end

    test "the same control ID sent twice with equal bytes is applied twice" do
      c = fixture(pattern: {TestPattern, :step, %{requests: [request([action("a")])]}})
      engine = start(c, bindings: c.opts[:bindings])
      assert {:ok, :applied} = bounded(fn -> send_input(engine) end, 60_000)
      command = %{kind: :pause, pause_deadline: 50_000}

      assert {:ok, :applied} =
               bounded(fn -> RunEngine.control(engine, "p", command, verified()) end, 60_000)

      assert view(engine).phase == :paused
      count = length(rows(c))
      Agent.update(c.clock, &(&1 + 1))

      assert {:ok, :applied} =
               bounded(fn -> RunEngine.control(engine, "p", command, verified()) end, 60_000)

      assert length(rows(c)) == count
      assert view(engine).phase == :paused
    end
  end

  # ELZ-213: a seam between the engine and the Run owner. It forwards every call
  # to the Run, except the approval request, which `mode` decides. The engine
  # also drains for every record of its outbox, so `{:drop, reply}` answers each
  # approval request until the test calls `:resume`; the other modes act once.
  defmodule ApprovalReplyForwarder do
    use GenServer

    def init(arg), do: {:ok, arg}

    def handle_call({:command, %{kind: :approval_request}} = msg, {caller, _}, {run, mode})
        when mode != :spent do
      case mode do
        {:pass_then, reply} ->
          GenServer.call(run, msg, 60_000)
          {:reply, reply, {run, :spent}}

        {:drop, reply} ->
          {:reply, reply, {run, mode}}

        :pass_then_kill ->
          GenServer.call(run, msg, 60_000)
          Process.exit(caller, :kill)
          {:noreply, {run, :spent}}
      end
    end

    def handle_call(:resume, _from, {run, _}), do: {:reply, :ok, {run, :spent}}

    def handle_call(msg, _from, {run, _} = state),
      do: {:reply, GenServer.call(run, msg, 60_000), state}
  end

  defp forwarder(c, mode),
    do:
      start_supervised!(%{
        id: make_ref(),
        start: {GenServer, :start_link, [ApprovalReplyForwarder, {c.run, mode}]}
      })

  defp ask_fixture do
    c =
      fixture(
        pattern: {TestPattern, :step, %{requests: [request([action("publish", "tool_call")])]}}
      )

    require_approval(c)
    c
  end

  defp action_outcomes(c),
    do: Enum.filter(journal(c), &match?({:protocol, "action_outcome", _, _, _, _, {1, 0}, _}, &1))

  defp run_requests(c) do
    {:ok, run} = Run.status(c.run, "run")
    run.approvals
  end

  # The engine dies in the call that sends the request, after the Run wrote it.
  defp killed_after_request(c) do
    engine = start(c, run_owner: forwarder(c, :pass_then_kill))
    ref = Process.monitor(engine)
    catch_exit(send_input(engine))
    assert_receive {:DOWN, ^ref, :process, ^engine, _}, 5_000
    assert [%{request_key: key}] = run_requests(c)
    key
  end

  describe "request_survives_a_death" do
    test "the Run's request is held after the restart, and genuine consent dispatches once" do
      c = ask_fixture()
      key = killed_after_request(c)
      engine = start(c)

      assert view(engine).slots[{1, 0}].phase == :approval
      assert Map.get(view(engine).slots[{1, 0}], :outcome) == nil
      assert unit_state(c).slots[{1, 0}].request_key == key
      assert action_outcomes(c) == []
      assert [%{request_key: ^key}] = run_requests(c)
      refute_receive {:effect_started, _, _}, 300

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "consent",
                 %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                 verified()
               )

      assert_receive {:effect_started, task, _}, 5_000
      send(task, {:result, %{"published" => true}})

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "sink",
                 result("publish", %{"published" => true}),
                 verified(%{occurrence: {1, 0}, actual: 1, dispatch: "dispatched"})
               )

      assert view(engine).slots[{1, 0}].outcome == "completed"
      assert view(engine).joins[1].outcome == :all
      refute_receive {:effect_started, _, _}, 300
    end
  end

  describe "lost_reply_is_recovered" do
    test "a request that the Run wrote and whose reply was lost is held in the same input" do
      c = ask_fixture()
      engine = start(c, run_owner: forwarder(c, {:pass_then, {:error, :unavailable}}))
      assert {:ok, :applied} = send_input(engine)
      assert [%{request_key: key}] = run_requests(c)
      assert view(engine).slots[{1, 0}].phase == :approval
      assert unit_state(c).slots[{1, 0}].request_key == key
      assert action_outcomes(c) == []
    end
  end

  describe "uncertain_reply_is_no_refusal" do
    for reply <- [{:refused, :conflict}, {:error, :unavailable}] do
      test "#{inspect(reply)} that the Run never wrote leaves the slot waiting, and the next input asks again" do
        c = ask_fixture()
        fwd = forwarder(c, {:drop, unquote(Macro.escape(reply))})
        engine = start(c, run_owner: fwd)
        assert {:ok, :applied} = send_input(engine)

        assert view(engine).slots[{1, 0}].phase == :approval
        assert Map.get(view(engine).slots[{1, 0}], :outcome) == nil
        assert Map.get(unit_state(c).slots[{1, 0}], :request_key) == nil
        assert action_outcomes(c) == []
        assert budget_status(c, "root") == %{committed: 0, reserved: 1}
        assert run_requests(c) == []

        assert :ok = GenServer.call(fwd, :resume, 60_000)
        assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
        assert [%{request_key: key}] = run_requests(c)
        assert unit_state(c).slots[{1, 0}].request_key == key
        assert view(engine).slots[{1, 0}].phase == :approval
        assert action_outcomes(c) == []
        assert budget_status(c, "root") == %{committed: 0, reserved: 1}
      end
    end
  end

  describe "definite_refusal_still_refuses" do
    test "intent_mismatch settles the slot refused with approval_refused and releases its reservation" do
      c = ask_fixture()
      engine = start(c, run_owner: forwarder(c, {:drop, {:refused, :intent_mismatch}}))
      assert {:ok, :applied} = send_input(engine)

      assert view(engine).slots[{1, 0}].outcome == "refused"
      assert unit_state(c).slots[{1, 0}].actual == 0
      assert budget_status(c, "root") == %{committed: 0, reserved: 0}
      assert run_requests(c) == []

      assert [{:protocol, "action_outcome", "publish", "refused", _, 0, {1, 0}, "approval_refused"}] =
               action_outcomes(c)
    end
  end

  describe "replay_is_equal (approval request)" do
    test "a restart after the death leaves the view, the records and the Run's one request equal" do
      c = ask_fixture()
      key = killed_after_request(c)
      engine = start(c)
      assert unit_state(c).slots[{1, 0}].request_key == key

      # A restart records the Run's newer view once, in an uninterrupted Run too;
      # after it, a restart writes nothing.
      state_view = view(engine)
      state_rows = rows(c)

      engine = restart(c, engine, [])
      assert view(engine) == state_view
      added = Enum.drop(rows(c), length(state_rows))
      assert Enum.map(added, & &1.kind) == ["input", "result"]

      assert [{1, {_id, %{kind: :run_view}}}] =
               for(
                 %{kind: "input"} = row <- added,
                 do: :erlang.binary_to_term(row.payload, [:safe])
               )

      before_view = view(engine)
      before_rows = length(rows(c))

      engine = restart(c, engine, [])
      assert view(engine) == before_view
      assert length(rows(c)) == before_rows
      assert [%{request_key: ^key}] = run_requests(c)
      refute_receive {:effect_started, _, _}, 300
    end

    test "a restart after the second ask leaves the view, the records and the Run's one request equal" do
      c = ask_fixture()
      fwd = forwarder(c, {:drop, {:refused, :conflict}})
      engine = start(c, run_owner: fwd)
      assert {:ok, :applied} = send_input(engine)
      assert run_requests(c) == []
      assert :ok = GenServer.call(fwd, :resume, 60_000)
      assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
      assert [%{request_key: key}] = run_requests(c)
      before_view = view(engine)
      before_rows = length(rows(c))

      engine = restart(c, engine, [])
      assert view(engine) == before_view
      assert length(rows(c)) == before_rows
      assert [%{request_key: ^key}] = run_requests(c)
      assert unit_state(c).slots[{1, 0}].request_key == key
      refute_receive {:effect_started, _, _}, 300
    end
  end

  defp assert_non_settling_refused(next, before) do
    assert next.control.classification == :record_size
    assert next.control.invocations == before.control.invocations
    assert next.control.callables == before.control.callables
    assert next.control.count == before.control.count
    assert next.control.receipts == before.control.receipts
    assert next.control.trackers == before.control.trackers
    assert next.slots == before.slots
    assert next.requests == before.requests
    assert control_headroom(next) >= 0
  end

  defp non_settling_switch(state, record, expected_script, expected_classification) do
    base = pad_invocations(state, 500)
    started = System.monotonic_time(:millisecond)

    results =
      for h <- 64..266 do
        padded = pad_invocations(base, h)
        {:Transition, next, :none} = RunEngine.step(padded, record)
        assert control_headroom(next) >= 0
        called? = Map.has_key?(next.control.invocations, record.id)

        if called? do
          assert next.control.callables["root"].state.script == expected_script
          assert next.control.classification == expected_classification
        else
          assert_non_settling_refused(next, padded)
        end

        {h, called?}
      end

    elapsed_ms = System.monotonic_time(:millisecond) - started
    {refused, accepted} = Enum.split_while(results, fn {_, called?} -> not called? end)
    assert refused != []
    assert accepted != []
    assert Enum.all?(accepted, fn {_, called?} -> called? end)
    [{switch_h, true} | _] = accepted
    {switch_h, elapsed_ms}
  end

  describe "wake_without_room_is_not_given" do
    test "a wake with a 160-byte ID and 64 bytes of headroom is refused as record_size and keeps control unchanged" do
      c = fixture(pattern: {TestPattern, :waiting, %{name: "root", script: [:wait]}})
      _engine = start(c)
      state = unit_state(c)
      padded = pad_invocations(state, 64)
      id = String.duplicate("w", 160)
      record = protocol_record(id, wake())
      entry_bytes = 42 + byte_size(id)
      assert entry_bytes == 202

      assert {:Transition, next, :none} = RunEngine.step(padded, record)
      assert_non_settling_refused(next, padded)
    end
  end

  describe "the_switch_is_one_place" do
    test "sweeping headroom from 64 to 266 bytes switches from refusal to pattern call at one headroom S" do
      c = fixture(pattern: {TestPattern, :waiting, %{name: "root", script: [:wait]}})
      _engine = start(c)
      state = unit_state(c)
      id = String.duplicate("w", 160)
      record = protocol_record(id, wake())
      entry_bytes = 42 + byte_size(id)
      {switch_h, elapsed_ms} = non_settling_switch(state, record, [], :permit_new_work)

      IO.puts("ELZ-234: switch S=#{switch_h}, entry_bytes=#{entry_bytes}, sweep_ms=#{elapsed_ms}")
    end
  end

  describe "each_kind_without_a_slot" do
    test "granted resource_event, start and message each refuse at 64 bytes and switch at one S" do
      # Granted resource_event from a Run that opened a Resource ("document").
      open_action =
        action("open", "resource_open", %{
          "run_id" => "run",
          "resource_name" => "document",
          "data" => %{}
        })

      c_res =
        fixture(
          pattern: {TestPattern, :waiting, %{name: "root", script: [request([open_action]), :wait]}}
        )

      {owner, bindings} = resource(c_res)
      engine_res = start(c_res, resources: %{"document" => owner}, bindings: bindings)
      assert {:ok, :applied} = send_input(engine_res)
      assert_receive {:effect_started, opening, _req}
      identity = ["tenant", "account", "effect", "publish", "open"]

      assert {:ok, _} =
               Elzoo.RunResource.command(owner, %{
                 id: "open-evidence",
                 at_ms: 2_000,
                 body: {:observed, identity, {:completed, %{opened_at_ms: 2_000}}}
               })

      send(opening, {:result, %{}})
      assert {:ok, :applied} = RunEngine.input(engine_res, "consume", wake(), verified())
      assert view(engine_res).slots[{1, 0}].outcome == "completed"
      res_state = unit_state(c_res)
      assert Map.has_key?(res_state.control.cursors, "document")

      res_input = %{
        "type" => "input",
        "version" => 1,
        "kind" => "resource_event",
        "schema_id" => "message",
        "schema_version" => 1,
        "payload" => %{"event" => "change"}
      }

      res_record =
        protocol_record(String.duplicate("r", 160), res_input, correlation: %{resource: "document"})

      res_padded = pad_invocations(res_state, 64)
      assert {:Transition, res_next, :none} = RunEngine.step(res_padded, res_record)
      assert_non_settling_refused(res_next, res_padded)
      {s_res, ms_res} = non_settling_switch(res_state, res_record, [], :resource_event)

      # Other non-settling kinds permitted by BotRunLifecycle on a started Run: start and message.
      for {kind, prefix} <- [{"start", "s"}, {"message", "m"}] do
        c = fixture(pattern: {TestPattern, :waiting, %{name: "root", script: [:wait]}})
        _engine = start(c)
        state = unit_state(c)

        input = %{
          "type" => "input",
          "version" => 1,
          "kind" => kind,
          "schema_id" => "message",
          "schema_version" => 1,
          "payload" => %{}
        }

        record = protocol_record(String.duplicate(prefix, 160), input)
        padded = pad_invocations(state, 64)
        assert {:Transition, next, :none} = RunEngine.step(padded, record)
        assert_non_settling_refused(next, padded)
        {s_kind, ms_kind} = non_settling_switch(state, record, [], :permit_new_work)
        IO.puts("ELZ-234: kind=#{kind} S=#{s_kind} sweep_ms=#{ms_kind}")
      end

      IO.puts("ELZ-234: kind=resource_event S=#{s_res} sweep_ms=#{ms_res}")
    end
  end

  describe "settling_input_is_given_as_today" do
    test "an action_outcome for an active slot at 64 bytes of headroom settles the slot, calls the pattern and preserves the bound" do
      c =
        fixture(
          pattern:
            {TestPattern, :waiting,
             %{name: "root", script: [request([action("act", "tool_call")]), :wait]}}
        )

      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:effect_started, provider, _req}, 5_000
      wait_for(engine, &(&1.slots[{1, 0}][:phase] == :running))
      state = unit_state(c)
      padded = pad_invocations(state, 64)
      id = String.duplicate("o", 160)

      record =
        protocol_record(id, result("act", %{}),
          correlation: %{occurrence: {1, 0}, actual: 0, dispatch: "dispatched"}
        )

      assert {:Transition, next, :none} = RunEngine.step(padded, record)
      assert next.slots[{1, 0}].phase == :settled
      assert next.slots[{1, 0}].outcome == "completed"
      assert next.control.callables["root"].state.script == []
      assert Map.has_key?(next.control.invocations, id)
      assert control_headroom(next) >= 0
      send(provider, {:result, %{}})
    end
  end

  describe "request_after_the_check" do
    test "at S a pattern request is classified record_size by admit_request/5, and with room it is admitted; the bound holds in both" do
      c =
        fixture(
          pattern: {TestPattern, :waiting, %{name: "root", script: [request([action("req")])]}}
        )

      _engine = start(c)
      state = unit_state(c)
      id = String.duplicate("q", 160)
      record = protocol_record(id, wake())

      # Find S for this state (where the 202-byte entry + :permit_new_work just fits).
      base = pad_invocations(state, 500)

      {switch_h, _} =
        Enum.find(
          for(h <- 64..266, do: {h, elem(RunEngine.step(pad_invocations(base, h), record), 1)}),
          fn {_, next} -> Map.has_key?(next.control.invocations, id) end
        )

      at_s = pad_invocations(base, switch_h)
      assert {:Transition, refused_req, :none} = RunEngine.step(at_s, record)
      assert refused_req.control.classification == :record_size
      assert refused_req.control.count == 1
      assert Map.has_key?(refused_req.control.invocations, id)
      assert refused_req.control.callables["root"].state.script == []
      assert refused_req.slots == %{}
      assert refused_req.requests == %{}
      assert control_headroom(refused_req) >= 0

      with_room = pad_invocations(state, switch_h + 16_384)
      assert {:Transition, admitted, {:some, {:request, 1}}} = RunEngine.step(with_room, record)
      assert admitted.control.classification == {:request, 1}
      assert map_size(admitted.slots) == 1
      assert control_headroom(admitted) >= 0
    end
  end

  describe "engine_goes_on" do
    test "after a refusal, a second wake refuses identically, cancel updates lifecycle, and the first wake runs when padding is removed" do
      c = fixture(pattern: {TestPattern, :waiting, %{name: "root", script: [:wait]}})
      _engine = start(c)
      state = unit_state(c)
      padded = pad_invocations(state, 64)
      id1 = String.duplicate("a", 160)
      record1 = protocol_record(id1, wake())
      assert {:Transition, refused1, :none} = RunEngine.step(padded, record1)
      assert_non_settling_refused(refused1, padded)

      id2 = String.duplicate("b", 160)
      record2 = protocol_record(id2, wake())
      assert {:Transition, refused2, :none} = RunEngine.step(refused1, record2)
      assert_non_settling_refused(refused2, refused1)

      cancel_input = %{
        "type" => "input",
        "version" => 1,
        "kind" => "cancel",
        "attempt_id" => "attempt",
        "at_ms" => 2_100
      }

      cancel_record = protocol_record(String.duplicate("c", 160), cancel_input)
      assert {:Transition, cancelled, :none} = RunEngine.step(refused1, cancel_record)
      assert cancelled.control.stop_pending == :cancelled
      assert cancelled.control.cancelled_attempt == "attempt"
      assert cancelled.control.classification == {:request_outcome, :cancelled}
      assert control_headroom(cancelled) >= 0

      unpadded = put_in(refused1.control.invocations, state.control.invocations)
      assert {:Transition, accepted, :none} = RunEngine.step(unpadded, record1)
      assert accepted.control.classification == :permit_new_work
      assert Map.has_key?(accepted.control.invocations, id1)
      assert accepted.control.callables["root"].state.script == []
      assert control_headroom(accepted) >= 0
    end
  end

  describe "decision_is_pure" do
    test "two calls of step/2 with equal states and records return equal results for groups 1, 2 and 4" do
      # Group 1 (h = 64) and Group 2 (h = S - 1 and h = S)
      c1 = fixture(pattern: {TestPattern, :waiting, %{name: "root", script: [:wait]}})
      _engine1 = start(c1)
      state1 = unit_state(c1)
      base1 = pad_invocations(state1, 500)
      id1 = String.duplicate("p", 160)
      rec1 = protocol_record(id1, wake())
      {switch_h, _} = non_settling_switch(state1, rec1, [], :permit_new_work)

      for h <- [64, switch_h - 1, switch_h] do
        s = pad_invocations(base1, h)
        assert RunEngine.step(s, rec1) == RunEngine.step(s, rec1)
      end

      # Group 4 (active slot at h = 64)
      c4 =
        fixture(
          pattern:
            {TestPattern, :waiting,
             %{name: "root", script: [request([action("act", "tool_call")]), :wait]}}
        )

      engine4 = start(c4)
      assert {:ok, :applied} = send_input(engine4)
      assert_receive {:effect_started, provider, _req}, 5_000
      wait_for(engine4, &(&1.slots[{1, 0}][:phase] == :running))
      padded4 = pad_invocations(unit_state(c4), 64)

      rec4 =
        protocol_record(String.duplicate("q", 160), result("act", %{}),
          correlation: %{occurrence: {1, 0}, actual: 0, dispatch: "dispatched"}
        )

      assert RunEngine.step(padded4, rec4) == RunEngine.step(padded4, rec4)
      send(provider, {:result, %{}})
    end
  end

  describe "unit_stays_alive" do
    test "a unit started on a journal with 64 bytes of headroom applies a wake without calling the pattern, stays alive and restarts equal" do
      c = fixture(pattern: {TestPattern, :waiting, %{name: "root", script: [:wait]}})
      engine = start(c)
      padded = pad_invocations(unit_state(c), 64)
      GenServer.stop(engine)
      stop_settled_unit!(c.directory, c.prefix)

      {:ok, writer} =
        Elzoo.DurableLog.Writer.start_link(
          store: c.store,
          stream: c.prefix,
          fold: DurableUnit.fold(c.unit_opts),
          limits: DurableUnit.limits(c.unit_opts)
        )

      assert {:committed, _} =
               Elzoo.DurableLog.Writer.append(writer, [
                 {"input", 1,
                  :erlang.term_to_binary({1, {"pad-init", %{version: 1, kind: :pad}}}, [
                    :deterministic,
                    {:minor_version, 2}
                  ])}
               ])

      assert {:committed, _} =
               Elzoo.DurableLog.Writer.append(writer, [
                 {"result", 1,
                  :erlang.term_to_binary({1, {"pad-init", padded}}, [
                    :deterministic,
                    {:minor_version, 2}
                  ])}
               ])

      GenServer.stop(writer)

      engine = start(c)
      assert unit_state(c) == padded

      id = String.duplicate("u", 160)
      assert {:ok, :applied} = RunEngine.input(engine, id, wake(), verified())
      assert Process.alive?(engine)
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      assert Process.alive?(unit)
      assert view(engine).classification == :record_size

      after_state = unit_state(c)
      assert_non_settling_refused(after_state, padded)

      engine = restart(c, engine, [])
      assert Process.alive?(engine)
      assert unit_state(c) == after_state
    end
  end

  describe "read-only completed result" do
    test "returns the first local-work settlement and remains unchanged across reads and restart" do
      c = local_result_fixture()
      parent = self()

      bindings =
        Map.update!(c.opts[:bindings], "local_work", fn binding ->
          Map.put(binding, :work, fn action ->
            {Work, :run, [parent, "result", action["payload"]]}
          end)
        end)

      reader = reader_config(c)
      true = Process.register(self(), :run_engine_result_read_probe)
      pattern = {ResultReadProbe, :step, elem(c.opts[:pattern], 2)}

      gate = %{
        c.opts[:gate]
        | call: fn _, _ ->
            send(parent, {:result_read_callback, :gate})
            :allow
          end
      }

      clock = fn ->
        send(parent, {:result_read_callback, :clock})
        Agent.get(c.clock, & &1)
      end

      engine =
        start(c,
          bindings: bindings,
          result_reader: reader,
          pattern: pattern,
          gate: gate,
          clock: clock
        )

      assert {:ok, :applied} = send_input(engine)
      assert wait_for(engine, &(&1.outcome == :completed)).outcome == :completed
      assert_receive {:work_ran, "result", %{"value" => 7}}
      assert_receive {:result_read_callback, :pattern}
      assert_receive {:result_read_callback, :gate}
      assert_receive {:result_read_callback, :clock}
      clear_result_read_callbacks()

      wait_for(engine, fn _ ->
        match?({:ok, []}, Elzoo.Outbox.pending(c.store, c.prefix, 64)) and
          match?({:ok, []}, Elzoo.Outbox.pending(c.evidence_store, "evidence", 64))
      end)

      {:ok, owner} = Run.status(c.run, "run")
      before_rows = rows(c)
      before_state = unit_state(c)
      before_outbox = outbox_snapshot(c)
      before_outbox_count = before_outbox.count
      assert before_outbox_count > 0

      expected = %{
        run_id: "run",
        attempt_id: "attempt",
        operation_id: "operation",
        action_id: "work",
        schema_id: "result",
        schema_version: 1,
        payload: %{"value" => 7},
        evidence_ref: owner.evidence_ref
      }

      with_result_callback_trace(engine, fn ->
        assert {:ok, ^expected} = RunEngine.result(engine, result_scope(), result_limits())
        assert {:ok, ^expected} = RunEngine.result(engine, result_scope(), result_limits())
      end)

      {:ok, status} = RunEngine.status(engine)
      refute Map.has_key?(status, :payload)
      assert rows(c) == before_rows
      assert unit_state(c) == before_state
      after_reads_outbox = outbox_snapshot(c)
      assert after_reads_outbox.count == before_outbox_count
      assert after_reads_outbox == before_outbox
      refute_receive {:work_ran, _, _}

      engine =
        restart(c, engine,
          bindings: bindings,
          result_reader: reader,
          pattern: pattern,
          gate: gate,
          clock: clock
        )

      clear_result_read_callbacks()

      with_result_callback_trace(engine, fn ->
        assert {:ok, ^expected} = RunEngine.result(engine, result_scope(), result_limits())
      end)

      wait_for(engine, fn _ ->
        match?({:ok, []}, Elzoo.Outbox.pending(c.store, c.prefix, 64)) and
          match?({:ok, []}, Elzoo.Outbox.pending(c.evidence_store, "evidence", 64))
      end)

      assert rows(c) == before_rows
      assert unit_state(c) == before_state
      after_restart_outbox = outbox_snapshot(c)
      assert after_restart_outbox.count == before_outbox_count
      assert after_restart_outbox == before_outbox
      refute_receive {:work_ran, _, _}

      {:ok, [evidence], _} =
        Elzoo.DurableLog.read(c.evidence_store, "evidence", owner.evidence_ref.sequence, 1)

      assert {:ok,
              %{run_id: "run", attempt_id: "attempt", operation_id: "operation", action_id: "work"}} =
               Elzoo.EffectIntent.Model.decode_term(evidence.payload, 131_072)
    end

    test "returns the accepted authenticated person answer after a finish references it" do
      pattern =
        {TestPattern, :step,
         %{
           requests: [
             request([action("ask", "ask_person")]),
             request([finish_action("finish", %{"action_id" => "ask"})])
           ]
         }}

      c = fixture(pattern: pattern)

      bindings =
        Map.update!(c.opts[:bindings], "ask_person", &Map.put(&1, :result, {"message", 1}))

      reader = reader_config(c)
      engine = start(c, bindings: bindings, result_reader: reader)
      assert {:ok, :applied} = send_input(engine)

      assert wait_for(engine, &(&1.slots[{1, 0}][:phase] == :waiting)).slots[{1, 0}].phase ==
               :waiting

      answer = %{
        "type" => "input",
        "version" => 1,
        "kind" => "person_answer",
        "action_id" => "ask",
        "person_id" => "person",
        "schema_id" => "message",
        "schema_version" => 1,
        "payload" => %{"message" => "accepted answer"}
      }

      wrong_person = %{answer | "person_id" => "other"}

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "wrong-person-answer",
                 wrong_person,
                 verified(%{occurrence: {1, 0}, verified_person: "other", actual: 0})
               )

      assert view(engine).slots[{1, 0}].phase == :waiting

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "accepted-person-answer",
                 answer,
                 verified(%{occurrence: {1, 0}, verified_person: "person", actual: 0})
               )

      assert wait_for(engine, &(&1.outcome == :completed)).outcome == :completed
      {:ok, owner} = Run.status(c.run, "run")

      expected = %{
        run_id: "run",
        attempt_id: "attempt",
        operation_id: "operation",
        action_id: "ask",
        schema_id: "message",
        schema_version: 1,
        payload: %{"message" => "accepted answer"},
        evidence_ref: owner.evidence_ref
      }

      assert {:ok, ^expected} = RunEngine.result(engine, result_scope(), result_limits())
      assert {:ok, ^expected} = RunEngine.result(engine, result_scope(), result_limits())

      engine = restart(c, engine, bindings: bindings, pattern: pattern, result_reader: reader)
      assert {:ok, ^expected} = RunEngine.result(engine, result_scope(), result_limits())

      assert {:ok, :duplicate} =
               RunEngine.input(
                 engine,
                 "accepted-person-answer",
                 answer,
                 verified(%{occurrence: {1, 0}, verified_person: "person", actual: 0})
               )

      late_answer = %{answer | "payload" => %{"message" => "late answer"}}

      assert {:ok, :applied} =
               RunEngine.input(
                 engine,
                 "late-person-answer",
                 late_answer,
                 verified(%{occurrence: {1, 0}, verified_person: "person", actual: 0})
               )

      assert {:ok, ^expected} = RunEngine.result(engine, result_scope(), result_limits())

      {:ok, [evidence], _} =
        Elzoo.DurableLog.read(c.evidence_store, "evidence", owner.evidence_ref.sequence, 1)

      assert {:ok,
              %{
                run_id: "run",
                attempt_id: "attempt",
                operation_id: "operation",
                action_id: "ask"
              }} == Elzoo.EffectIntent.Model.decode_term(evidence.payload, 131_072)
    end

    test "uses the accepted nested parent outcome with a real Memory Unit and PostgreSQL Run evidence" do
      memory = memory_unit_store()

      {c, bindings} =
        nested_setup(
          %{
            "nested" => [
              request([action("child-work")]),
              request([finish_action("child-finish", %{"origin" => "first-child-finish"})])
            ]
          },
          unit_store: memory,
          pattern:
            {TestPattern, :scripted,
             %{
               name: "root",
               script: [
                 request([action("nested", "nested_callable")]),
                 request([finish_action("root-finish", %{"action_id" => "nested"})])
               ]
             }}
        )

      reader = reader_config(c)
      engine = start(c, bindings: bindings, result_reader: reader)
      assert {:ok, :applied} = send_input(engine)
      assert wait_for(engine, &(&1.outcome == :completed)).outcome == :completed

      wait_for(engine, fn _ ->
        c.store
        |> Elzoo.DurableLog.Memory.inspect_state()
        |> Map.fetch!(:items)
        |> Enum.all?(fn {_id, item} -> item.state == :acked end)
      end)

      before = Elzoo.DurableLog.Memory.inspect_state(c.store)

      assert {:ok,
              %{
                run_id: "run",
                attempt_id: "attempt",
                operation_id: "operation",
                action_id: "nested",
                schema_id: "result",
                schema_version: 1,
                payload: %{"origin" => "first-child-finish"},
                evidence_ref: %{stream: "evidence", sequence: sequence}
              }} = RunEngine.result(engine, result_scope(), result_limits())

      assert is_integer(sequence) and sequence > 0
      assert Elzoo.DurableLog.Memory.inspect_state(c.store) == before
    end

    test "selects a second Run's candidate from the same Unit history" do
      c = local_result_fixture(unit_store: memory_unit_store())
      engine = run_local_to_completion(c, result_reader: reader_config(c))
      GenServer.stop(engine, :normal, 60_000)
      {:ok, ended} = Run.status(c.run, "run")

      assert {:ok, revision, _} =
               Run.command(c.run, %{
                 kind: :create,
                 run_id: "period-two",
                 operation_id: "operation-two",
                 provider_refs: %{},
                 expected_revision: ended.revision
               })

      assert {:ok, _, _} =
               Run.command(c.run, %{
                 kind: :begin_attempt,
                 run_id: "period-two",
                 attempt_id: "third",
                 expected_revision: revision
               })

      pattern =
        {TestPattern, :step,
         %{
           requests: [
             request([action("work", "local_work", %{"value" => 9})]),
             request([finish_action("finish", %{"action_id" => "work"})])
           ]
         }}

      engine =
        start(c,
          run_id: "period-two",
          pattern: pattern,
          result_reader: reader_config(c)
        )

      context = verified(%{run_id: "period-two", attempt_id: "third"})
      assert {:ok, :applied} = RunEngine.input(engine, "period-two-input", start_input(), context)
      assert wait_for(engine, &(&1.outcome == :completed)).outcome == :completed

      assert {:ok,
              %{
                run_id: "period-two",
                attempt_id: "third",
                operation_id: "operation-two",
                payload: %{"value" => 9}
              }} = RunEngine.result(engine, result_scope("period-two"), result_limits())
    end

    test "accepts a referenced completion before later rows in the shared evidence stream" do
      c = local_result_fixture(unit_store: memory_unit_store())

      engine = run_local_to_completion(c, result_reader: reader_config(c))

      event = %{
        run_id: "later-run",
        attempt_id: "later-attempt",
        operation_id: "later-operation",
        action_id: "later-action"
      }

      assert {:committed, 2} =
               Elzoo.DurableLog.Writer.append(c.evidence, [
                 {"completion", 1, Elzoo.EffectIntent.Model.binary(event)}
               ])

      {:ok, [referenced], _} = Elzoo.DurableLog.read(c.evidence_store, "evidence", 1, 1)
      unit_rows = rows(c)

      limits = %{
        max_records: length(unit_rows) + 1,
        max_bytes:
          Enum.reduce(unit_rows ++ [referenced], 0, fn row, bytes ->
            bytes + :erlang.iolist_size(Elzoo.DurableLog.canonical_bytes(row))
          end)
      }

      assert {:ok, %{payload: %{"value" => 7}, evidence_ref: %{sequence: 1}}} =
               RunEngine.result(engine, result_scope(), limits)
    end

    test "refuses a selected completion whose recorded schema differs from its action binding" do
      c = local_result_fixture(unit_store: memory_unit_store())
      engine = run_local_to_completion(c, result_reader: reader_config(c))

      row =
        Enum.find(rows(c), fn row ->
          case :erlang.binary_to_term(row.payload, [:safe]) do
            {1,
             {_id, %{kind: :protocol, input: %{"kind" => "action_outcome", "action_id" => "work"}}}} ->
              true

            _ ->
              false
          end
        end)

      {1, {id, record}} = :erlang.binary_to_term(row.payload, [:safe])
      input = Map.merge(record.input, %{"schema_id" => "other-result", "schema_version" => 2})
      record = %{record | input: input}
      payload = :erlang.term_to_binary({1, {id, record}}, [:deterministic, {:minor_version, 2}])
      mutated = %{row | payload: payload}
      mutated = %{mutated | digest: Elzoo.DurableLog.digest(mutated)}

      assert :ok =
               Elzoo.DurableLog.Memory.corrupt(
                 c.store,
                 :records,
                 {row.stream, row.sequence},
                 %{payload: mutated.payload, digest: mutated.digest}
               )

      assert {:error, :completion_mismatch} =
               RunEngine.result(engine, result_scope(), result_limits())
    end

    test "rejects a negative evidence low-water head" do
      c = local_result_fixture(unit_store: memory_unit_store())
      evidence_store = memory_evidence_store()

      engine =
        run_local_to_completion(c,
          result_reader: %{evidence_store: evidence_store, retention_count: 1_024}
        )

      {:ok, owner} = Run.status(c.run, "run")

      {:ok, [row], _} =
        Elzoo.DurableLog.read(c.evidence_store, "evidence", owner.evidence_ref.sequence, 1)

      assert {:committed, 1} =
               Elzoo.DurableLog.Memory.append(evidence_store, "evidence", 0, [row], [])

      assert {:ok, _} = RunEngine.result(engine, result_scope(), result_limits())

      assert :ok =
               Elzoo.DurableLog.Memory.corrupt(evidence_store, :heads, "evidence", %{
                 low_water: -1
               })

      assert {:error, reason} = RunEngine.result(engine, result_scope(), result_limits())
      assert reason in [:history, :unavailable]
    end

    test "rejects a mismatched scope before Run-owner and Store reads" do
      c = local_result_fixture()
      engine = run_local_to_completion(c, result_reader: reader_config(c))

      :erlang.trace_pattern({Run, :status, 2}, true, [:global])
      :erlang.trace_pattern({Elzoo.DurableLog, :read, 4}, true, [:global])
      :erlang.trace(engine, true, [:call])

      try do
        for scope <- [
              Map.put(result_scope(), :tenant, "other-tenant"),
              Map.put(result_scope(), :principal, "other-principal"),
              Map.put(result_scope(), :run_id, "other-run"),
              Map.put(result_scope(), :extra, true)
            ] do
          assert {:error, :scope} = RunEngine.result(engine, scope, result_limits())
          delivered = :erlang.trace_delivered(engine)
          assert_receive {:trace_delivered, ^engine, ^delivered}, 5_000
          refute_received {:trace, ^engine, :call, {Run, :status, _}}
          refute_received {:trace, ^engine, :call, {Elzoo.DurableLog, :read, _}}
        end
      after
        :erlang.trace(engine, false, [:call])
        :erlang.trace_pattern({Run, :status, 2}, false, [:global])
        :erlang.trace_pattern({Elzoo.DurableLog, :read, 4}, false, [:global])
      end
    end

    test "enforces exact scope, limit, reader configuration, and shared exact budgets" do
      c = local_result_fixture()
      reader = reader_config(c)
      engine = run_local_to_completion(c, result_reader: reader)
      scope = result_scope()
      limits = result_limits()

      assert {:error, :scope} = RunEngine.result(engine, Map.put(scope, :extra, true), limits)

      assert {:error, :invalid_limits} =
               RunEngine.result(engine, scope, Map.put(limits, :extra, 1))

      assert {:error, :invalid_limits} =
               RunEngine.result(engine, scope, %{max_records: 0, max_bytes: 1})

      for invalid <- [
            %{max_records: 65_537, max_bytes: 1},
            %{max_records: 1, max_bytes: 536_870_913},
            %{max_records: "1", max_bytes: 1},
            %{max_records: 1, max_bytes: 1.5}
          ] do
        assert {:error, :invalid_limits} = RunEngine.result(engine, scope, invalid)
      end

      assert {:ok, owner} = Run.status(c.run, "run")

      {:ok, [evidence], _} =
        Elzoo.DurableLog.read(
          c.evidence_store,
          "evidence",
          owner.evidence_ref.sequence,
          1
        )

      all_rows = rows(c) ++ [evidence]
      record_count = length(all_rows)
      byte_count = Enum.reduce(all_rows, 0, &(byte_size(Elzoo.DurableLog.canonical_bytes(&1)) + &2))

      assert {:ok, _} =
               RunEngine.result(engine, scope, %{max_records: record_count, max_bytes: byte_count})

      assert {:error, :read_limit} =
               RunEngine.result(engine, scope, %{
                 max_records: record_count - 1,
                 max_bytes: byte_count
               })

      assert {:error, :read_limit} =
               RunEngine.result(engine, scope, %{
                 max_records: record_count,
                 max_bytes: byte_count - 1
               })

      assert {:ok, _} =
               RunEngine.result(engine, scope, %{max_records: 65_536, max_bytes: 536_870_912})
    end

    test "preserves no-reader compatibility and rejects malformed reader options before Unit start" do
      c = local_result_fixture()
      engine = start(c)

      assert {:error, :reader_unconfigured} =
               RunEngine.result(engine, result_scope(), result_limits())

      invalid_options = local_result_fixture()

      for invalid <- [
            %{evidence_store: invalid_options.evidence_store, retention_count: 0},
            %{evidence_store: invalid_options.evidence_store},
            %{evidence_store: nil, retention_count: 1},
            %{evidence_store: invalid_options.evidence_store, retention_count: 1, extra: true}
          ] do
        assert {:error, :invalid_options_or_recovery} =
                 RunEngine.start_link(Keyword.put(invalid_options.opts, :result_reader, invalid))

        assert :not_found = DynamicUnits.find(invalid_options.directory, invalid_options.prefix)
      end
    end

    test "returns payload-free pending, paused, ASK, and each noncompleted terminal status" do
      c = fixture()
      engine = start(c, result_reader: reader_config(c))

      assert {:pending, :not_completed} =
               RunEngine.result(engine, result_scope(), result_limits())

      assert {:ok, :applied} =
               RunEngine.control(
                 engine,
                 "pause-result",
                 %{kind: :pause, pause_deadline: 50_000},
                 verified()
               )

      assert {:pending, :not_completed} =
               RunEngine.result(engine, result_scope(), result_limits())

      ask =
        fixture(
          pattern: {TestPattern, :step, %{requests: [request([action("ask", "ask_person")])]}}
        )

      ask_engine = start(ask, result_reader: reader_config(ask))
      assert {:ok, :applied} = send_input(ask_engine)
      wait_for(ask_engine, &(&1.slots[{1, 0}][:phase] == :waiting))

      assert {:pending, :not_completed} =
               RunEngine.result(ask_engine, result_scope(), result_limits())

      approval = local_result_fixture()
      require_approval(approval)

      bindings =
        Map.update!(approval.opts[:bindings], "local_work", &%{&1 | effect_class: "publish"})

      approval_engine =
        start(approval, bindings: bindings, result_reader: reader_config(approval))

      assert {:ok, :applied} = send_input(approval_engine)
      wait_for(approval_engine, &(&1.slots[{1, 0}][:phase] == :approval))

      assert {:pending, :not_completed} =
               RunEngine.result(approval_engine, result_scope(), result_limits())

      for outcome <- [:failed, :cancelled, :out_of_budget, :out_of_time] do
        terminal = fixture()
        terminal_engine = start(terminal, result_reader: reader_config(terminal))
        {:ok, owner} = Run.status(terminal.run, "run")

        assert {:ok, _, _} =
                 Run.command(terminal.run, %{
                   kind: :complete,
                   run_id: "run",
                   attempt_id: "attempt",
                   outcome: outcome,
                   reason: "engine",
                   evidence_ref: nil,
                   expected_revision: owner.revision
                 })

        assert {:terminal, ^outcome} =
                 RunEngine.result(terminal_engine, result_scope(), result_limits())
      end
    end

    test "later wrong-scope, wrong-schema, duplicate and late records cannot replace the first settlement" do
      c = local_result_fixture()
      engine = run_local_to_completion(c, result_reader: reader_config(c))
      {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
      key = unit_state(c).control.completion

      for {id, run_id, schema_id, version, payload} <- [
            {"later-scope", "other-run", "result", 1, %{"value" => "wrong-scope"}},
            {"later-schema", "run", "wrong-schema", 2, %{"value" => "wrong-schema"}},
            {"later-duplicate", "run", "result", 1, %{"value" => "duplicate"}},
            {"later-late", "run", "result", 1, %{"value" => "late"}}
          ] do
        record = %{
          version: 1,
          kind: :protocol,
          id: id,
          run_id: run_id,
          attempt_id: "attempt",
          input: %{
            "type" => "input",
            "version" => 1,
            "kind" => "action_outcome",
            "action_id" => "work",
            "outcome" => "completed",
            "schema_id" => schema_id,
            "schema_version" => version,
            "payload" => payload,
            "at_ms" => 2_000
          },
          correlation: %{occurrence: key},
          context: %{}
        }

        assert {:ok, :applied} = DurableUnit.step(unit, id, record)
      end

      assert {:ok,
              %{
                action_id: "work",
                schema_id: "result",
                schema_version: 1,
                payload: %{"value" => 7}
              }} = RunEngine.result(engine, result_scope(), result_limits())
    end

    test "fails closed on pruned, gapped, wrong-stream, corrupt, version-invalid and over-record history" do
      c = local_result_fixture(unit_store: memory_unit_store())
      engine = run_local_to_completion(c, result_reader: reader_config(c))
      row = hd(rows(c))
      key = {c.prefix, row.sequence}
      memory = Elzoo.DurableLog.Memory

      assert :ok = memory.corrupt(c.store, :records, key, %{digest: <<0::256>>})
      assert {:error, :history} = RunEngine.result(engine, result_scope(), result_limits())
      assert :ok = memory.corrupt(c.store, :records, key, %{digest: row.digest})

      assert :ok = memory.corrupt(c.store, :records, key, %{stream: "wrong-stream"})
      assert {:error, :history} = RunEngine.result(engine, result_scope(), result_limits())
      assert :ok = memory.corrupt(c.store, :records, key, %{stream: row.stream})

      versioned = %{row | schema_version: 2}
      versioned = %{versioned | digest: Elzoo.DurableLog.digest(versioned)}

      assert :ok =
               memory.corrupt(c.store, :records, key, %{
                 schema_version: versioned.schema_version,
                 digest: versioned.digest
               })

      assert {:error, :history} = RunEngine.result(engine, result_scope(), result_limits())

      assert :ok =
               memory.corrupt(c.store, :records, key, %{
                 schema_version: row.schema_version,
                 digest: row.digest
               })

      gapped = %{row | sequence: row.sequence + 1}
      gapped = %{gapped | digest: Elzoo.DurableLog.digest(gapped)}

      assert :ok =
               memory.corrupt(c.store, :records, key, %{
                 sequence: gapped.sequence,
                 digest: gapped.digest
               })

      assert {:error, :history} = RunEngine.result(engine, result_scope(), result_limits())

      assert :ok =
               memory.corrupt(c.store, :records, key, %{
                 sequence: row.sequence,
                 digest: row.digest
               })

      heads = memory.inspect_state(c.store).heads
      low_water = heads[c.prefix].low_water
      assert :ok = memory.corrupt(c.store, :heads, c.prefix, %{low_water: 1})
      assert {:error, :history} = RunEngine.result(engine, result_scope(), result_limits())
      assert :ok = memory.corrupt(c.store, :heads, c.prefix, %{low_water: low_water})

      oversized = %{row | payload: :binary.copy(<<0>>, 16_777_217)}
      oversized = %{oversized | digest: Elzoo.DurableLog.digest(oversized)}

      assert :ok =
               memory.corrupt(c.store, :records, key, %{
                 payload: oversized.payload,
                 digest: oversized.digest
               })

      assert {:error, :history} = RunEngine.result(engine, result_scope(), result_limits())
    end

    test "maps unavailable and malformed Store reads to bounded errors" do
      c = local_result_fixture(unit_store: memory_unit_store())
      engine = run_local_to_completion(c, result_reader: reader_config(c))

      :ok = Elzoo.DurableLog.Memory.fault(c.store, :read, :unavailable)
      assert {:error, :unavailable} = RunEngine.result(engine, result_scope(), result_limits())

      :ok = Elzoo.DurableLog.Memory.fault(c.store, :read, :malformed)
      assert {:error, :unavailable} = RunEngine.result(engine, result_scope(), result_limits())

      :ok = Elzoo.DurableLog.Memory.fault(c.store, :read, :reply_loss)
      assert {:error, :unavailable} = RunEngine.result(engine, result_scope(), result_limits())
    end

    test "refuses an unpaired committed tail" do
      c = local_result_fixture(unit_store: memory_unit_store())
      engine = run_local_to_completion(c, result_reader: reader_config(c))

      writer_opts = [
        store: c.store,
        stream: c.prefix,
        fold: DurableUnit.fold(c.unit_opts),
        limits: DurableUnit.limits(c.unit_opts)
      ]

      {:ok, writer} = Elzoo.DurableLog.Writer.start_link(writer_opts)

      payload =
        :erlang.term_to_binary(
          {1, {"unpaired-tail", %{version: 1, kind: :unknown_history}}},
          [:deterministic, {:minor_version, 2}]
        )

      assert {:committed, _} =
               Elzoo.DurableLog.Writer.append(writer, [{"input", 1, payload}])

      GenServer.stop(writer)
      assert {:error, :history} = RunEngine.result(engine, result_scope(), result_limits())
    end

    test "refuses an exposed staged row without using it as a result" do
      c = local_result_fixture(unit_store: memory_unit_store())
      engine = run_local_to_completion(c, result_reader: reader_config(c))
      last = List.last(rows(c))

      staged = %{
        last
        | sequence: last.sequence + 1,
          nonce: :crypto.strong_rand_bytes(16),
          payload: "staged-result-must-not-be-read"
      }

      staged = %{staged | digest: Elzoo.DurableLog.digest(staged)}
      :ok = Elzoo.DurableLog.Memory.fault(c.store, :append, :stage)

      assert {:indeterminate, _} =
               Elzoo.DurableLog.Memory.append(c.store, c.prefix, last.sequence, [staged], [])

      assert {:error, :history} = RunEngine.result(engine, result_scope(), result_limits())
    end

    test "does not return a result when the referenced completion evidence disagrees" do
      evidence_store = memory_evidence_store()
      c = local_result_fixture()
      engine = start(c, result_reader: %{evidence_store: evidence_store, retention_count: 1_024})
      assert {:ok, :applied} = send_input(engine)
      assert wait_for(engine, &(&1.outcome == :completed)).outcome == :completed

      {:ok, owner} = Run.status(c.run, "run")

      {:ok, [row], _} =
        Elzoo.DurableLog.read(
          c.evidence_store,
          "evidence",
          owner.evidence_ref.sequence,
          1
        )

      {:ok, event} = Elzoo.EffectIntent.Model.decode_term(row.payload, 131_072)
      bad_event = %{event | action_id: "different-action"}

      bad_row = %{
        row
        | payload: Elzoo.EffectIntent.Model.binary(bad_event)
      }

      bad_row = %{bad_row | digest: Elzoo.DurableLog.digest(bad_row)}

      assert {:committed, _} =
               Elzoo.DurableLog.Memory.append(evidence_store, "evidence", 0, [bad_row], [])

      assert {:error, :completion_mismatch} =
               RunEngine.result(engine, result_scope(), result_limits())
    end
  end

  describe "native outbox acknowledgement reconciliation" do
    test "confirms the original canonical identity after committed reply loss and reopens a completed result" do
      c = local_result_fixture()
      parent = self()
      bindings = counted_local_work(c.opts[:bindings], parent, "native-ack")
      store = ack_observer_store(c, parent)
      reader = reader_config(c)
      overrides = [store: store, bindings: bindings, result_reader: reader]
      engine = start(c, overrides)
      clear_ack_trace()

      PostgresHarness.hook(c.store, :inject, [:ack, :reply_loss])
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:work_ran, "native-ack", %{"value" => 7}}, 1_000
      assert_receive {:native_ack_request, %{extra: key, nonce: nonce} = request}, 1_000
      assert_receive :native_ack_confirmation, 1_000
      assert Elzoo.DurableLog.Codec.receipt_valid?(request)
      assert {:committed, _} = Elzoo.DurableLog.confirm_ack(c.store, request)

      view =
        wait_for(engine, fn view ->
          view.outcome == :completed and is_nil(view.reconciliation) and
            match?({:ok, []}, Elzoo.Outbox.pending(c.store, c.prefix, 64))
        end)

      assert view.phase == :terminal
      assert Process.alive?(engine)

      assert {:ok, %{state: :acked, ack_nonce: ^nonce}} =
               Elzoo.DurableLog.Store.read(c.store, :read_ack, [key])

      {:ok, owner} = Run.status(c.run, "run")

      expected = %{
        run_id: "run",
        attempt_id: "attempt",
        operation_id: "operation",
        action_id: "work",
        schema_id: "result",
        schema_version: 1,
        payload: %{"value" => 7},
        evidence_ref: owner.evidence_ref
      }

      assert {:ok, ^expected} = RunEngine.result(engine, result_scope(), result_limits())
      normal = local_result_fixture()
      run_local_to_completion(normal, [])
      assert budgets(c) == budgets(normal)
      assert length(rows(c)) == length(rows(normal))

      before_rows = rows(c)
      before_unit = unit_state(c)
      before_budgets = budgets(c)
      before_outbox = outbox_snapshot(c)
      assert {:ok, []} = Elzoo.Outbox.pending(c.store, c.prefix, 64)
      assert Task.Supervisor.children(c.task_supervisor) == []

      GenServer.stop(engine)
      stop_settled_unit!(c.directory, c.prefix)
      GenServer.stop(c.run)
      PostgresHarness.hook(c.store, :reopen, [])

      {:held, held} = Elzoo.Lease.hold(c.lease, c.held.live.key, c.held.owner)

      {:ok, run} =
        Run.start_link(
          store: c.run_store,
          lease: c.lease,
          held: held,
          effect_intent: c.opts[:effect_intent]
        )

      Process.unlink(run)
      ExUnit.Callbacks.on_exit(fn -> if Process.alive?(run), do: GenServer.stop(run) end)
      c = %{c | run: run, held: held, opts: Keyword.put(c.opts, :run_owner, run)}
      Agent.update(c.host_mode, fn _ -> :recover end)
      engine = start(c, overrides)

      assert {:ok, ^expected} = RunEngine.result(engine, result_scope(), result_limits())
      {:ok, reopened_owner} = Run.status(run, "run")
      assert reopened_owner.id == owner.id
      assert reopened_owner.revision == owner.revision
      assert reopened_owner.current_attempt == owner.current_attempt
      assert reopened_owner.evidence_ref == owner.evidence_ref
      assert rows(c) == before_rows
      assert unit_state(c) == before_unit
      assert budgets(c) == before_budgets
      assert outbox_snapshot(c) == before_outbox
      assert {:ok, []} = Elzoo.Outbox.pending(c.store, c.prefix, 64)
      refute_receive {:work_ran, _, _}, 0
    end

    test "keeps noncommitted and unreadable acknowledgements halted without another offer or charge" do
      for {ack_mode, read_mode, state} <- [
            {:rollback, nil, :pending},
            {:reply_loss, :unavailable, :acked}
          ] do
        c = local_result_fixture()
        parent = self()
        bindings = counted_local_work(c.opts[:bindings], parent, "unknown-ack")
        store = ack_observer_store(c, parent)
        engine = start(c, store: store, bindings: bindings)
        clear_ack_trace()

        PostgresHarness.hook(c.store, :inject, [:ack, ack_mode])
        if read_mode, do: PostgresHarness.hook(c.store, :inject, [:read_ack, read_mode])

        assert {:ok, :applied} = send_input(engine)
        assert_receive {:work_ran, "unknown-ack", %{"value" => 7}}, 1_000
        assert_receive {:native_ack_request, %{extra: key, nonce: nonce}}, 1_000
        assert_receive :native_ack_confirmation, 1_000

        view = wait_for(engine, &(&1.reconciliation == :ack_unknown))
        assert is_nil(view.outcome)
        assert Process.alive?(engine)

        assert {:ok, %{state: ^state, ack_nonce: ack_nonce}} =
                 Elzoo.DurableLog.Store.read(c.store, :read_ack, [key])

        if state == :acked do
          assert ack_nonce == nonce
          {:ok, pending} = Elzoo.Outbox.pending(c.store, c.prefix, 64)
          refute Enum.any?(pending, &(&1.idempotency_key == key))
        else
          assert is_nil(ack_nonce)
        end

        before_rows = rows(c)
        before_unit = unit_state(c)
        before_budgets = budgets(c)
        before_outbox = outbox_snapshot(c)

        if state == :pending do
          {:ok, pending} = Elzoo.Outbox.pending(c.store, c.prefix, 64)
          item = Enum.find(pending, &(&1.idempotency_key == key))
          assert item
          item = struct(Elzoo.Outbox.Item, item)
          send(engine, item)
        end

        assert {:error, :ack_unknown} =
                 RunEngine.input(engine, "after-unknown", wake(), verified())

        :sys.get_state(engine)
        refute_receive {:native_ack_request, _}, 0
        assert rows(c) == before_rows
        assert unit_state(c) == before_unit
        assert budgets(c) == before_budgets
        assert outbox_snapshot(c) == before_outbox
        refute_receive {:work_ran, _, _}, 0
      end
    end

    test "keeps malformed confirmation evidence unknown after a committed acknowledgement" do
      c = local_result_fixture()
      parent = self()
      gate = start_supervised!({Agent, fn -> true end}, id: make_ref())
      bindings = counted_local_work(c.opts[:bindings], parent, "malformed-ack")
      store = gated_ack_read_store(c, parent, gate)
      engine = start(c, store: store, bindings: bindings)
      clear_ack_trace()

      PostgresHarness.hook(c.store, :inject, [:ack, :reply_loss])
      assert {:ok, :applied} = send_input(engine)
      assert_receive {:work_ran, "malformed-ack", %{"value" => 7}}, 1_000
      assert_receive {:native_ack_request, %{extra: key, nonce: nonce} = request}, 1_000
      assert Elzoo.DurableLog.Codec.receipt_valid?(request)
      assert_receive {:native_ack_confirmation_wait, reader}, 1_000

      assert {:ok, %{state: :acked, ack_nonce: ^nonce}} =
               Elzoo.DurableLog.Store.read(c.store, :read_ack, [key])

      assert {:ok, {stream, sequence, position}} = Elzoo.Outbox.parse_id(key)
      schema = Elzoo.DurableLog.Postgres.identifier(c.prefix)
      bad_digest = :binary.copy(<<0>>, 32)
      refute bad_digest == request.digest

      assert %{num_rows: 1} =
               Ecto.Adapters.SQL.query!(
                 Elzoo.RunEngine.TestRepo,
                 "UPDATE #{schema}.elzoo_outbox SET ack_digest = $1 WHERE stream = $2 AND sequence = $3 AND position = $4",
                 [bad_digest, stream, sequence, position],
                 log: false
               )

      send(reader, :native_ack_continue)
      assert_receive {:native_ack_confirmation_continued, ^reader}, 1_000
      view = wait_for(engine, &(&1.reconciliation == :ack_unknown))
      assert is_nil(view.outcome)
      assert Process.alive?(engine)
      assert {:unknown, :malformed} = Elzoo.DurableLog.confirm_ack(c.store, request)
      assert {:ok, []} = Elzoo.Outbox.pending(c.store, c.prefix, 64)

      before_rows = rows(c)
      before_unit = unit_state(c)
      before_budgets = budgets(c)
      before_outbox = outbox_snapshot(c)

      assert {:error, :ack_unknown} =
               RunEngine.input(engine, "after-malformed", wake(), verified())

      :sys.get_state(engine)
      refute_receive {:native_ack_request, _}, 0
      assert rows(c) == before_rows
      assert unit_state(c) == before_unit
      assert budgets(c) == before_budgets
      assert outbox_snapshot(c) == before_outbox
      refute_receive {:work_ran, _, _}, 0
    end

    test "does not treat a different winning nonce as confirmation of the original ack" do
      c = local_result_fixture()
      parent = self()
      gate = start_supervised!({Agent, fn -> false end}, id: make_ref())
      bindings = counted_local_work(c.opts[:bindings], parent, "superseded-ack")
      store = gated_ack_read_store(c, parent, gate)
      engine = start(c, store: store, bindings: bindings)
      clear_ack_trace()
      PostgresHarness.hook(c.store, :inject, [:ack, {:pause, :superseded_ack}])
      Agent.update(gate, fn _ -> true end)

      assert {:ok, :applied} = send_input(engine)
      assert_receive {:work_ran, "superseded-ack", %{"value" => 7}}, 1_000
      assert_receive {:native_ack_request, %{extra: key, nonce: nonce} = request}, 1_000
      assert_receive {:native_ack_confirmation_wait, reader}, 1_000

      {:ok, pending} = Elzoo.Outbox.pending(c.store, c.prefix, 64)
      item = Enum.find(pending, &(&1.idempotency_key == key))
      assert item
      item = struct(Elzoo.Outbox.Item, item)

      PostgresHarness.hook(c.store, :rollback, [:superseded_ack])
      winner_nonce = :crypto.strong_rand_bytes(16)
      refute winner_nonce == nonce
      assert {:committed, _} = Elzoo.Outbox.ack(c.store, key, winner_nonce)
      send(reader, :native_ack_continue)
      assert_receive {:native_ack_confirmation_continued, ^reader}, 1_000

      view = wait_for(engine, &(&1.reconciliation == :ack_unknown))
      assert is_nil(view.outcome)
      assert Process.alive?(engine)
      assert :superseded = Elzoo.DurableLog.confirm_ack(c.store, request)

      assert {:ok, %{state: :acked, ack_nonce: ^winner_nonce}} =
               Elzoo.DurableLog.Store.read(c.store, :read_ack, [key])

      before_rows = rows(c)
      before_unit = unit_state(c)
      before_budgets = budgets(c)
      before_outbox = outbox_snapshot(c)
      send(engine, item)

      assert {:error, :ack_unknown} =
               RunEngine.input(engine, "after-superseded", wake(), verified())

      :sys.get_state(engine)
      refute_receive {:native_ack_request, _}, 0
      assert rows(c) == before_rows
      assert unit_state(c) == before_unit
      assert budgets(c) == before_budgets
      assert outbox_snapshot(c) == before_outbox
      refute_receive {:work_ran, _, _}, 0
    end
  end

  defp outbox_snapshot(c) do
    schema = Elzoo.DurableLog.Postgres.identifier(c.prefix)

    result =
      Ecto.Adapters.SQL.query!(
        Elzoo.RunEngine.TestRepo,
        "SELECT stream, sequence, position, destination, payload, nonce, digest, state, ack_nonce, ack_digest FROM #{schema}.elzoo_outbox ORDER BY stream, sequence, position",
        [],
        log: false
      )

    %{count: result.num_rows, rows: result.rows}
  end

  defp counted_local_work(bindings, parent, label) do
    Map.update!(bindings, "local_work", fn binding ->
      Map.put(binding, :work, fn action -> {Work, :run, [parent, label, action["payload"]]} end)
    end)
  end

  defp ack_observer_store(c, parent) do
    {module, config} = c.store

    {module,
     %{
       config
       | test_dispatch: fn op, request, run ->
           if op == :ack, do: send(parent, {:native_ack_request, request})
           config.test_dispatch.(op, request, run)
         end,
         test_read: fn op ->
           if op == :read_ack, do: send(parent, :native_ack_confirmation)
           config.test_read.(op)
         end
     }}
  end

  defp gated_ack_read_store(c, parent, gate) do
    {module, config} = c.store

    {module,
     %{
       config
       | test_dispatch: fn op, request, run ->
           if op == :ack, do: send(parent, {:native_ack_request, request})
           config.test_dispatch.(op, request, run)
         end,
         test_read: fn op ->
           if op == :read_ack and Agent.get(gate, & &1) do
             Agent.update(gate, fn _ -> false end)
             send(parent, {:native_ack_confirmation_wait, self()})

             receive do
               :native_ack_continue ->
                 send(parent, {:native_ack_confirmation_continued, self()})
                 :ok
             after
               5_000 -> raise "native ack confirmation barrier timed out"
             end
           end

           config.test_read.(op)
         end
     }}
  end

  defp clear_ack_trace do
    receive do
      {:native_ack_request, _} -> clear_ack_trace()
      :native_ack_confirmation -> clear_ack_trace()
      {:native_ack_confirmation_wait, _} -> clear_ack_trace()
    after
      0 -> :ok
    end
  end

  defp local_result_fixture(overrides \\ []) do
    pattern =
      {TestPattern, :step,
       %{
         requests: [
           request([action("work")]),
           request([finish_action("finish", %{"action_id" => "work"})])
         ]
       }}

    fixture(Keyword.put(overrides, :pattern, pattern))
  end

  defp run_local_to_completion(c, overrides) do
    engine = start(c, overrides)
    assert {:ok, :applied} = send_input(engine)
    assert wait_for(engine, &(&1.outcome == :completed)).outcome == :completed
    engine
  end

  defp reader_config(c), do: %{evidence_store: c.evidence_store, retention_count: 1_024}

  defp result_scope(run_id \\ "run"),
    do: %{tenant: "tenant", principal: "principal", run_id: run_id}

  defp result_limits,
    do: %{max_records: 65_536, max_bytes: 536_870_912}

  defp memory_unit_store do
    unit_opts = [
      operator: {RunEngine, :step, %{version: 1, control: nil, slots: %{}, requests: %{}}},
      retention_count: 1_024,
      max_record_bytes: 16_777_216,
      max_checkpoint_bytes: 33_554_432
    ]

    pid =
      start_supervised!(%{
        id: make_ref(),
        start:
          {Elzoo.DurableLog.Memory, :start_link,
           [[fold: DurableUnit.fold(unit_opts), limits: DurableUnit.limits(unit_opts)]]}
      })

    Elzoo.DurableLog.Memory.store(pid)
  end

  defp memory_evidence_store do
    fold = %{
      initial: nil,
      kinds: %{"completion" => :state_bearing},
      versions: [1],
      destinations: [],
      reduce: fn _, _, _, bytes -> bytes end
    }

    limits = %{
      max_record_bytes: 131_072,
      max_batch_size: 1,
      max_checkpoint_bytes: 1_048_576
    }

    pid =
      start_supervised!(%{
        id: make_ref(),
        start: {Elzoo.DurableLog.Memory, :start_link, [[fold: fold, limits: limits]]}
      })

    Elzoo.DurableLog.Memory.store(pid)
  end

  defp clear_result_read_callbacks do
    receive do
      {:result_read_callback, _} -> clear_result_read_callbacks()
    after
      0 -> :ok
    end
  end

  defp with_result_callback_trace(engine, fun) do
    traced = [
      {PayloadSchema, :check, 3},
      {ResultReadProbe, :step, 2},
      {TestPattern, :step, 2}
    ]

    Enum.each(traced, &:erlang.trace_pattern(&1, true, [:global]))
    :erlang.trace(engine, true, [:call])

    try do
      fun.()

      ref = :erlang.trace_delivered(engine)
      assert_receive {:trace_delivered, ^engine, ^ref}, 1_000
      refute_receive {:trace, ^engine, :call, {PayloadSchema, :check, _}}, 0
      refute_receive {:trace, ^engine, :call, {ResultReadProbe, :step, _}}, 0
      refute_receive {:trace, ^engine, :call, {TestPattern, :step, _}}, 0
      refute_receive {:result_read_callback, _}, 0
    after
      :erlang.trace(engine, false, [:call])
      Enum.each(traced, &:erlang.trace_pattern(&1, false, [:global]))
    end
  end

  # A Run owner as before ELZ-429: every call goes to the real owner, and the replies of
  # status/2 have no `renewed_since`.
  defmodule LegacyStatusOwner do
    use GenServer

    def init(run), do: {:ok, run}

    def handle_call({:status, _} = msg, _from, run) do
      reply =
        case GenServer.call(run, msg, 60_000) do
          {:ok, view} -> {:ok, Map.delete(view, :renewed_since)}
          other -> other
        end

      {:reply, reply, run}
    end

    def handle_call(msg, _from, run), do: {:reply, GenServer.call(run, msg, 60_000), run}
  end

  # ELZ-429. A renewal of the Run owner's lease (RunApprovalRelease.renew/2) moves the
  # revision that status/2 reports, and no Run fact.
  describe "renewal_is_not_a_transition" do
    test "several renewals between the commands of a live Run: no record for a renewal, and every command applies" do
      {plain, _, plain_provider} = publication(0)
      {c, configured, provider} = publication(2)
      # The journal is the journal without renewals, and no :run_view covers renewals alone.
      assert journal(c) == journal(plain)
      each_view_follows_a_transition(c, configured)
      # Every command applied: the owner holds the same Run records, the Run is completed.
      assert run_events(c) == run_events(plain)
      assert Enum.count(owner_rows(c), &(&1.kind == "lease_renewed")) == 8
      assert {:ok, %{outcome: :completed}} = Run.status(c.run, "run")
      for p <- [plain_provider, provider], do: send(p, {:result, %{}})
    end

    test "an Approval request and its evidence among renewals: each has its :run_view as without renewals, the renewals around them none" do
      {plain, _, plain_provider} = approval_among_renewals(0)
      {c, configured, provider} = approval_among_renewals(2)
      assert journal(c) == journal(plain)
      # The same views; only the revision that the engine read differs.
      facts = fn c -> Enum.map(run_views(c), &Map.delete(&1, :revision)) end
      assert facts.(c) == facts.(plain)
      each_view_follows_a_transition(c, configured)
      for p <- [plain_provider, provider], do: send(p, {:result, %{}})
    end

    test "a release and a re-claim of the lease with no Run record between: the reopened engine journals the :run_view, as before" do
      c = fixture()
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      renew(c, 2)
      views = run_views(c)
      stop_engine(c, engine)

      c =
        replace_owner(c, fn ->
          assert {:free, _} = Elzoo.Lease.release(c.lease, "runs", "owner")
          assert {:held, _} = Elzoo.Lease.claim(c.lease, "runs", "owner", 3_600_000)
        end)

      assert {:ok, %{revision: claimed}} = Run.status(c.run, "run")
      engine = bounded_start(c)

      assert Enum.drop(run_views(c), length(views)) == [
               %{
                 id: "run",
                 operation_id: "operation",
                 current_attempt: "attempt",
                 revision: claimed,
                 outcome: nil,
                 at_ms: 2_000
               }
             ]

      assert {:ok, %{renewed_since: ^claimed}} = Run.status(c.run, "run")

      wake_as(engine, "after-claim")
      assert length(run_views(c)) == length(views) + 1
    end

    test "a replacement owner after renewals: the reopened engine journals nothing for them, a command on a freshly read revision applies and an explicit stale one conflicts" do
      c = ask_fixture()
      engine = start(c)
      assert {:ok, :applied} = send_input(engine)
      key = approval_key(c, view(engine), "publish")
      wake_as(engine, "after-request")
      assert {:ok, %{revision: recorded}} = Run.status(c.run, "run")
      assert List.last(run_views(c)).revision == recorded
      [r1, r2] = renew(c, 2)
      stop_engine(c, engine)
      before = rows(c)
      c = replace_owner(c)
      engine = bounded_start(c)
      # The startup reads only renewals since the recorded revision: it commits nothing.
      assert rows(c) == before
      assert {:ok, %{revision: ^r2, renewed_since: ^recorded}} = Run.status(c.run, "run")

      # Explicit revisions from before the replacement's start conflict, as before.
      for stale <- [recorded, r1] do
        assert {:refused, :conflict} =
                 Run.command(c.run, %{
                   kind: :begin_attempt,
                   run_id: "run",
                   attempt_id: "second",
                   expected_revision: stale
                 })
      end

      # The engine's next owner command reads the revision afresh and applies; the
      # evidence has its :run_view.
      views = run_views(c)
      assert {:ok, :applied} = consent_control(engine, key)
      assert_receive {:effect_started, provider, _}, 5_000
      assert [%{revision: evidence} | _] = Enum.drop(run_views(c), length(views))
      assert evidence == r2 + 1
      assert run_event(c, evidence) == :evidence
      send(provider, {:result, %{}})
    end

    test "a new Attempt after renewals is a Run transition with today's effects" do
      begin = fn c ->
        change_attempt_down(c)
        "second"
      end

      {plain, _, plain_provider} = changed_after_renewals(begin, 0)
      {c, engine, provider} = changed_after_renewals(begin, 2)
      assert journal(c) == journal(plain)
      assert unit_state(c).slots == unit_state(plain).slots
      assert budgets(c) == budgets(plain)
      assert %{current_attempt: "second", outcome: nil} = List.last(run_views(c))
      slot = unit_state(c).slots[{1, 0}]
      assert {slot.phase, slot.outcome, slot[:actual]} == {:settled, "unknown", nil}
      assert budget_status(c, "root") == %{committed: 0, reserved: 1}
      assert view(engine).joins[1].closed
      for p <- [plain_provider, provider], do: send(p, {:result, %{}})
    end

    test "an owner view without renewed_since keeps the :run_view of a renewal, as before, and the new owner replays that journal without another row" do
      legacy = fn c ->
        start_supervised!(%{
          id: make_ref(),
          start: {GenServer, :start_link, [LegacyStatusOwner, c.run]}
        })
      end

      {c, bindings, engine, before} = retained_run(%{"nested" => 10_000}, legacy)
      parent = key_of(before, "nested")
      tool = key_of(before, "tool-nested")
      Agent.update(c.clock, fn _ -> 15_000 end)
      journal = journal(c)
      assert {:ok, renewed, _} = Run.renew(c.run, 3_600_000)

      # As before ELZ-429: the renewal's :run_view closes the parent at 15,000 before the
      # result is folded, and a :nested_actual record follows.
      assert {:ok, :applied} = child_result(engine, before, "tool-nested", 5)
      assert %{revision: ^renewed} = List.last(run_views(c))

      assert [
               {:run_view, nil, nil, nil, nil},
               {:protocol, "action_outcome", "tool-nested", "completed", _, 5, ^tool, _},
               {:nested_actual, ^parent, 5, _, _}
             ] = Enum.drop(journal(c), length(journal))

      assert unit_state(c).slots[parent].actual == 5
      # The new owner, whose view has renewed_since, on that journal after one more
      # renewal: the restart replays the recorded settlement and writes no row, and a
      # wake adds only its own record.
      assert {:ok, _, _} = Run.renew(c.run, 3_600_000)
      recorded = rows(c)
      state = unit_state(c)
      engine = bounded_restart(c, engine, bindings: bindings)
      assert rows(c) == recorded
      assert unit_state(c) == state
      journal = journal(c)
      wake_as(engine, "after-reopen")
      assert [{:protocol, "wake", _, _, _, _, _, _}] = Enum.drop(journal(c), length(journal))
    end

    test "an outcome after renewals is a Run transition with today's effects" do
      finish = fn c ->
        end_run(c)
        "attempt"
      end

      {plain, _, plain_provider} = changed_after_renewals(finish, 0)
      {c, engine, provider} = changed_after_renewals(finish, 2)
      assert journal(c) == journal(plain)
      assert unit_state(c).slots == unit_state(plain).slots
      assert budgets(c) == budgets(plain)
      assert %{outcome: :failed} = List.last(run_views(c))
      assert view(engine).phase == :terminal
      slot = unit_state(c).slots[{1, 0}]
      assert {slot.phase, slot.outcome, slot[:actual]} == {:settled, "unknown", nil}
      assert budget_status(c, "root") == %{committed: 0, reserved: 1}
      for p <- [plain_provider, provider], do: send(p, {:result, %{}})
    end
  end

  # ELZ-429 helpers. `n` renewals of the Run owner's lease; their revisions.
  defp renew(c, n) do
    for _ <- 1..n//1 do
      assert {:ok, revision, _} = Run.renew(c.run, 3_600_000)
      revision
    end
  end

  # The view of each `:run_view` record of the journal, in commit order.
  defp run_views(c) do
    for row <- rows(c),
        row.kind == "input",
        {1, {_id, %{kind: :run_view, view: view}}} <- [
          :erlang.binary_to_term(row.payload, [:safe])
        ],
        do: view
  end

  defp owner_rows(c) do
    {:ok, rows, _} = Elzoo.DurableLog.read(c.run_store, "runs", 1, 1_000)
    rows
  end

  # The kind of the Run event at `revision` of the owner's stream, or of each in order.
  defp run_event(c, revision),
    do: c |> owner_rows() |> Enum.find(&(&1.sequence == revision)) |> event_kind()

  defp run_events(c), do: for(row <- owner_rows(c), row.kind == "run", do: event_kind(row))

  defp event_kind(%{kind: "run", payload: payload}) do
    {:ok, event} = Elzoo.EffectIntent.Model.decode_term(payload, 131_072)
    elem(event, 0)
  end

  defp event_kind(%{kind: kind}), do: kind

  # Every `:run_view` record follows a record of the owner other than a renewal, after
  # the revision that the engine recorded before it (at first, `configured`).
  defp each_view_follows_a_transition(c, configured) do
    rows = owner_rows(c)

    Enum.reduce(run_views(c), configured, fn view, recorded ->
      assert Enum.any?(
               rows,
               &(&1.sequence > recorded and &1.sequence <= view.revision and
                   &1.kind != "lease_renewed")
             )

      view.revision
    end)
  end

  defp stop_engine(c, engine) do
    GenServer.stop(engine)
    stop_settled_unit!(c.directory, c.prefix)
  end

  # Stops the Run owner, runs `between`, and starts another owner on the lease token
  # that the stream holds then.
  defp replace_owner(c, between \\ fn -> :ok end) do
    GenServer.stop(c.run)
    between.()
    {:held, held} = Elzoo.Lease.hold(c.lease, "runs", "owner")

    {:ok, run} =
      Run.start_link(
        store: c.run_store,
        lease: c.lease,
        held: held,
        effect_intent: c.opts[:effect_intent]
      )

    Process.unlink(run)
    on_exit(fn -> if Process.alive?(run), do: GenServer.stop(run) end)
    %{c | run: run, held: held, opts: Keyword.put(c.opts, :run_owner, run)}
  end

  # The root asks a tool call "publish" under ASK, then a finish that names it; the host
  # gives consent and the result. `n` renewals of the Run owner come after the start, the
  # request, the consent and the result. Gives the fixture, the revision that the engine
  # configured with and the provider, which still waits.
  defp publication(n) do
    requests = [
      request([action("publish", "tool_call")]),
      request([finish_action("done", %{"action_id" => "publish"})])
    ]

    c = fixture(pattern: {TestPattern, :step, %{requests: requests}})
    require_approval(c)
    {:ok, %{revision: configured}} = Run.status(c.run, "run")
    engine = start(c)
    renew(c, n)
    assert {:ok, :applied} = send_input(engine)
    key = approval_key(c, view(engine), "publish")
    renew(c, n)
    assert {:ok, :applied} = consent_control(engine, key)
    assert_receive {:effect_started, provider, _}, 5_000
    renew(c, n)

    assert {:ok, :applied} =
             RunEngine.input(
               engine,
               "publish-result",
               result("publish"),
               verified(%{occurrence: {1, 0}, actual: 1, dispatch: "dispatched"})
             )

    assert view(engine).outcome == :completed
    renew(c, n)
    assert {:ok, _} = RunEngine.input(engine, "after-result", wake(), verified())
    {c, configured, provider}
  end

  # A tool call "publish" under ASK. `n` renewals of the Run owner come after the start,
  # the engine's approval request, the host's consent and once more, each followed by a
  # wake; a wake after renewals alone adds no :run_view, and the request and the evidence
  # each add theirs at the engine's next read of the Run.
  defp approval_among_renewals(n) do
    c = ask_fixture()
    {:ok, %{revision: configured}} = Run.status(c.run, "run")
    engine = start(c)
    renew(c, n)
    assert {:ok, :applied} = send_input(engine)
    key = approval_key(c, view(engine), "publish")
    assert run_views(c) == []
    renew(c, n)
    wake_as(engine, "after-request")
    # The request and the intent that the dispatch path binds: one view, read after the renewals.
    assert {:ok, %{revision: read}} = Run.status(c.run, "run")
    assert [%{revision: ^read}] = run_views(c)

    assert c |> owner_rows() |> Enum.filter(&(&1.kind == "run")) |> Enum.map(&event_kind/1) ==
             [:create, :attempt, :approval, :intent]

    renew(c, n)
    wake_as(engine, "renewed-after-request")
    assert length(run_views(c)) == 1
    assert {:ok, :applied} = consent_control(engine, key)
    assert_receive {:effect_started, provider, _}, 5_000
    # The evidence: its view at its own revision, read right after the command.
    assert [_, %{revision: evidence}] = run_views(c)
    assert run_event(c, evidence) == :evidence
    renew(c, n)
    wake_as(engine, "after-consent")
    renew(c, n)
    wake_as(engine, "renewed-after-consent")
    assert length(run_views(c)) == 3
    {c, configured, provider}
  end

  # A dispatched tool call "publish"; then `n` renewals of the Run owner, the change that
  # `change` makes on the owner (it gives the Attempt of the Run after it), `n` renewals
  # more, and a wake of that Attempt, at which the engine reads the Run.
  defp changed_after_renewals(change, n) do
    c = tool_run()
    engine = start(c)
    assert {:ok, :applied} = send_input(engine)
    assert_receive {:effect_started, provider, _}, 5_000
    renew(c, n)
    attempt = change.(c)
    renew(c, n)

    assert {:ok, _} =
             bounded(
               fn -> RunEngine.input(engine, "learn", wake(), verified(%{attempt_id: attempt})) end,
               20_000
             )

    {c, engine, provider}
  end
end
