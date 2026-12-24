# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_engine_test_helper.exs", __DIR__)

defmodule Elzoo.RunEngineControlRetryTest.Resource do
  @moduledoc false
  # Stands between the engine and a RunResource. It keeps every pause or continue
  # command it is given. `lose/2` answers the next `n` of them as unknown without
  # giving them to the Resource; `crash/2` kills `engine` at the next one and never
  # answers it.
  use GenServer

  def start_link(target), do: GenServer.start_link(__MODULE__, target)
  def lose(proxy, n), do: GenServer.call(proxy, {:fault, {:lose, n}})
  def crash(proxy, engine), do: GenServer.call(proxy, {:fault, {:crash, engine}})
  def controls(proxy), do: GenServer.call(proxy, :controls)

  @impl true
  def init(target), do: {:ok, %{target: target, fault: nil, controls: []}}

  @impl true
  def handle_call({:fault, fault}, _from, s), do: {:reply, :ok, %{s | fault: fault}}
  def handle_call(:controls, _from, s), do: {:reply, Enum.reverse(s.controls), s}

  def handle_call({:command, %{body: body} = command} = request, _from, s)
      when body in [:pause, :continue] do
    s = %{s | controls: [command | s.controls]}

    case s.fault do
      {:lose, n} when n > 0 ->
        {:reply, {:unknown, %{command_id: command.id}}, %{s | fault: {:lose, n - 1}}}

      {:crash, engine} ->
        ref = Process.monitor(engine)
        Process.exit(engine, :kill)

        receive do
          {:DOWN, ^ref, _, _, _} -> {:noreply, %{s | fault: nil}}
        end

      _ ->
        {:reply, GenServer.call(s.target, request), s}
    end
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.target, request), s}
end

defmodule Elzoo.RunEngineControlRetryTest.Store do
  @moduledoc false
  # An in-memory Store with a switch for lookup keys. While `keys` holds false,
  # lookup/3 answers that the Store keeps none, so the Unit appends inputs without a key.
  def new(store, keys), do: {__MODULE__, %{store: store, keys: keys}}

  for {operation, arity} <- [
        capabilities: 1,
        head: 2,
        read: 4,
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

    def unquote(operation)({__MODULE__, %{store: {module, _} = store}}, unquote_splicing(args)),
      do: apply(module, unquote(operation), [store | [unquote_splicing(args)]])
  end

  def lookup({__MODULE__, %{store: {module, _} = store, keys: keys}}, stream, key) do
    if Agent.get(keys, & &1),
      do: module.lookup(store, stream, key),
      else: {:error, :lookup_unsupported}
  end
end

defmodule Elzoo.RunEngineControlRetryTest.Refusing do
  @moduledoc false
  # The engine's fold, except that the lifecycle record of the ID "rejected" raises, as a
  # step whose state does not fit would. A Unit that quarantines then writes a rejection.
  def step(_state, %{kind: :lifecycle, id: "rejected"}), do: raise("no room")
  def step(state, record), do: Elzoo.RunEngine.step(state, record)
end

defmodule Elzoo.RunEngineControlRetryTest do
  # A pause or continue control gives each bound RunResource one command. These groups
  # count the records that the Resource wrote when the caller sends the same control
  # again: after later controls, after an internal pause, after a lost delivery, after
  # a stop of the engine between its commit and the delivery, with two Resources, on a
  # terminal Run, and on a journal whose rows for the control changed. Every group runs
  # under protocol versions 1 and 2.
  use ExUnit.Case, async: false
  import Elzoo.RunEngine.TestHelper
  alias Elzoo.{DurableLog, DurableUnit, DynamicUnits, RunEngine, RunResource}
  alias Elzoo.DurableLog.Memory
  alias Elzoo.RunEngine.TestPattern
  alias Elzoo.DurableLog.Postgres
  alias Elzoo.RunEngineControlRetryTest.{Resource, Store}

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

  for version <- [1, 2] do
    @version version

    describe "a_delivered_control_sent_again_writes_nothing (protocol version #{version})" do
      for {label, times} <- [
            {"different clock readings", [2_000, 3_000, 4_000, 5_000]},
            {"one clock reading", [2_000, 2_000, 2_000, 2_000]}
          ] do
        test "a pause sent again after a continue, and that continue sent again after a second pause (#{label})" do
          [first, second, third, fourth] = unquote(times)
          {c, engine, owner, proxy} = bound(fixture(protocol_version: @version))

          at(c, first)
          assert {:ok, :applied} = pause(engine, "pause-1")
          at(c, second)
          assert {:ok, :applied} = continue(engine, "continue")
          assert %{state: %{paused: false}} = before = read(owner)
          assert controls(before) == 2

          at(c, third)
          assert {:ok, :applied} = pause(engine, "pause-1")
          assert view(engine).phase == :active
          assert read(owner) == before

          assert {:ok, :applied} = pause(engine, "pause-2")
          assert %{state: %{paused: true}} = before = read(owner)
          assert controls(before) == 3

          at(c, fourth)
          assert {:ok, :applied} = continue(engine, "continue")
          assert view(engine).phase == :paused
          assert read(owner) == before

          # The first pause agrees with the phase again: its own command is sent as it was
          # the first time, and the Resource answers it from the receipt it kept.
          assert {:ok, :applied} = pause(engine, "pause-1")
          assert read(owner) == before
          sent = Resource.controls(proxy)
          assert length(sent) == 4
          assert List.last(sent) == hd(sent)
        end
      end

      test "a control that still decides the phase is sent again as the same command, under the ID of the first delivery" do
        {c, engine, owner, proxy} = bound(fixture(protocol_version: @version))
        assert {:ok, :applied} = pause(engine, "pause")
        before = read(owner)
        at(c, 7_000)
        assert {:ok, :applied} = pause(engine, "pause")
        assert read(owner) == before

        # The ID is the one that the engine has built since it began to name the Run and
        # the control in it: the digest of {run_id, name, control ID, body, at_ms}.
        command = %{
          id: "control:393264c3856f5532b7f18449c7a7fc7c36b2858ac0e993896d406d710d3e3b0e",
          at_ms: 2_000,
          body: :pause
        }

        assert command.id ==
                 "control:" <>
                   Base.encode16(
                     :crypto.hash(
                       :sha256,
                       :erlang.term_to_binary({"run", "document", "pause", :pause, 2_000}, [
                         :deterministic,
                         {:minor_version, 2}
                       ])
                     ),
                     case: :lower
                   )

        assert Resource.controls(proxy) == [command, command]
      end

      test "a continue sent again after an internal pause does not pause the Resource" do
        {c, engine, owner, _proxy} = bound(exhaustible(@version))
        provider = begin_cost(engine, @version)
        assert {:ok, :applied} = pause(engine, "pause")
        at(c, 3_000)
        assert {:ok, :applied} = continue(engine, "continue")
        assert %{state: %{paused: false}} = before = read(owner)

        # An actual of 3 over a cap of 1 pauses the Run; no control did.
        at(c, 4_000)
        exhaust(engine, @version)
        assert view(engine).phase == :paused
        assert read(owner) == before

        at(c, 5_000)
        assert {:ok, :applied} = continue(engine, "continue")
        assert view(engine).phase == :paused
        assert read(owner) == before
        send(provider, {:result, %{}})
      end

      test "a control whose ID the Unit no longer retains is not given to the Unit again" do
        # The Unit keeps one completed ID. Given the first pause again, it would append
        # it as a new input and step it a second time; the engine does not give it.
        {c, engine, owner, _proxy} = bound(fixture(protocol_version: @version, retention_count: 1))
        assert {:ok, :applied} = pause(engine, "pause-1")
        at(c, 3_000)
        assert {:ok, :applied} = continue(engine, "continue")
        before = read(owner)
        journal = rows(c)
        assert inputs(journal, "pause-1") == 1

        at(c, 4_000)
        assert {:ok, :applied} = pause(engine, "pause-1")
        assert rows(c) == journal
        assert view(engine).phase == :active
        assert read(owner) == before

        at(c, 5_000)
        assert {:ok, :applied} = continue(engine, "continue")
        assert {:ok, :applied} = pause(engine, "pause-1")
        assert read(owner) == before
      end
    end

    describe "a_control_whose_command_never_arrived (protocol version #{version})" do
      test "a lost delivery is answered resource_control_unknown and the same control delivers it, at the time of its record" do
        {c, engine, owner, proxy} = bound(fixture(protocol_version: @version))
        Resource.lose(proxy, 1)
        assert {:error, :resource_control_unknown} = pause(engine, "pause")
        assert view(engine).phase == :paused
        assert %{state: %{paused: false}} = lost = read(owner)
        assert controls(lost) == 0

        at(c, 3_000)
        assert {:ok, :applied} = pause(engine, "pause")
        assert %{state: %{paused: true}} = delivered = read(owner)
        assert controls(delivered) == 1
        assert [%{at_ms: 2_000, body: :pause} = first, second] = Resource.controls(proxy)
        assert first == second

        at(c, 4_000)
        assert {:ok, :applied} = pause(engine, "pause")
        assert read(owner) == delivered
      end

      test "an engine that stops between the commit and the delivery delivers the command when the control comes again" do
        {c, engine, owner, proxy} = bound(fixture(protocol_version: @version))
        Resource.crash(proxy, engine)
        assert {:killed, _} = catch_exit(pause(engine, "pause"))
        refute Process.alive?(engine)
        assert controls(read(owner)) == 0

        stop_settled_unit!(c.directory, c.prefix)
        Agent.update(c.host_mode, fn _ -> :recover end)
        at(c, 3_000)
        engine = start(c, bindings: c.bindings, resources: %{"document" => proxy})
        assert view(engine).phase == :paused
        assert %{state: %{paused: false}} = read(owner)

        assert {:ok, :applied} = pause(engine, "pause")
        assert %{state: %{paused: true}} = delivered = read(owner)
        assert controls(delivered) == 1
        assert [%{at_ms: 2_000, body: :pause} = first, second] = Resource.controls(proxy)
        assert first == second

        assert {:ok, :applied} = pause(engine, "pause")
        assert read(owner) == delivered
      end

      test "two Resources: a failure at the second leaves the first delivered, and the control sent again completes only the second" do
        c = fixture(protocol_version: @version)
        {first, bindings} = resource(c)
        {second, _} = resource(c, :stay, nil, %{name: "second", lease_key: "second"})
        proxy = start_supervised!({Resource, second}, id: make_ref())
        engine = start(c, bindings: bindings, resources: %{"document" => first, "second" => proxy})

        Resource.lose(proxy, 1)
        assert {:error, :resource_control_unknown} = pause(engine, "pause")
        assert %{state: %{paused: true}} = delivered = read(first)
        assert controls(delivered) == 1
        assert %{state: %{paused: false}} = lost = read(second)
        assert controls(lost) == 0

        at(c, 3_000)
        assert {:ok, :applied} = pause(engine, "pause")
        assert read(first) == delivered
        assert %{state: %{paused: true}} = completed = read(second)
        assert controls(completed) == 1
      end
    end

    describe "a_recorded_control_is_not_decided_again (protocol version #{version})" do
      test "a continue lost at the second Resource is delivered after the cost of the first used up the Budget" do
        open = %{
          "id" => "open",
          "kind" => "resource_open",
          "schema_id" => "elzoo.run-resource.action",
          "schema_version" => 1,
          "payload" => %{"run_id" => "run", "resource_name" => "document", "data" => %{}}
        }

        c =
          fixture(
            protocol_version: @version,
            pattern:
              {TestPattern, :step,
               %{requests: [%{"type" => "request", "version" => @version, "actions" => [open]}]}},
            budget: %{cap: 1, unit: "credits", id: "budget", incarnation: "sealed"},
            budget_rule: :pause
          )

        {first, bindings} = resource(c)

        {second, _} =
          resource(c, :stay, nil, %{name: "second", lease_key: "second", deadline_ms: 50_000})

        proxy = start_supervised!({Resource, second}, id: make_ref())
        engine = start(c, bindings: bindings, resources: %{"document" => first, "second" => proxy})

        assert {:ok, :applied} = RunEngine.input(engine, "start", start_of(@version), verified())
        assert_receive {:effect_started, opener, _}, 5_000
        opener_ref = Process.monitor(opener)

        assert {:ok, _} =
                 RunResource.command(first, %{
                   id: "open-evidence",
                   at_ms: 2_000,
                   body:
                     {:observed, ["tenant", "account", "effect", "publish", "open"],
                      {:completed, %{opened_at_ms: 2_000}}}
                 })

        send(opener, {:result, %{}})
        assert_receive {:DOWN, ^opener_ref, :process, ^opener, _}, 5_000

        assert {:ok, :applied} =
                 RunEngine.input(engine, "consume-open", wake_of(@version), verified())

        assert %{state: %{phase: :open}} = read(first)

        at(c, 3_000)
        assert {:ok, :applied} = pause(engine, "pause")
        assert %{state: %{paused: true}} = read(second)

        # A continue with a verified person and no pause deadline in its context: accepted,
        # delivered to the first Resource, lost at the second.
        person = %{run_id: "run", attempt_id: "attempt", verified_person: "person"}
        continue = %{kind: :continue, person_id: "person", run_deadline: 60_000}
        Resource.lose(proxy, 1)
        at(c, 4_000)

        assert {:error, :resource_control_unknown} =
                 RunEngine.control(engine, "continue", continue, person)

        assert view(engine).phase != :paused
        assert %{state: %{paused: false}} = read(first)
        assert %{state: %{paused: true}} = lost = read(second)

        # The first Resource reaches its deadline, the engine dispatches its cleanup, and
        # it closes: its cost is the Budget's cap.
        at(c, 41_000)
        assert {:ok, _} = RunResource.command(first, %{id: "tick", at_ms: 41_000, body: :tick})
        assert %{state: %{phase: :closing}} = read(first)
        assert {:ok, _} = RunEngine.input(engine, "see-closing", wake_of(@version), verified())
        assert_receive {:effect_started, closing, _}, 5_000

        assert {:ok, _} =
                 RunResource.command(first, %{
                   id: "close-evidence",
                   at_ms: 41_000,
                   body:
                     {:observed, ["tenant", "account", "effect", "publish", "cleanup"],
                      {:completed, %{opened_at_ms: 2_000, closed_at_ms: 41_000}}}
                 })

        send(closing, {:result, %{}})
        assert %{state: %{phase: :closed, final_actual: 1}} = closed = read(first)
        assert view(engine).phase != :paused

        # The same continue again: the engine first takes the cost, which exhausts the
        # Budget. A new continue would now need a pause deadline; the recorded one does not.
        assert {:ok, :applied} = RunEngine.control(engine, "continue", continue, person)
        assert view(engine).phase != :paused
        assert %{state: %{paused: false}} = delivered = read(second)
        assert controls(delivered) == controls(lost) + 1
        assert controls(read(first)) == controls(closed)

        assert {:error, :invalid_control} =
                 RunEngine.control(engine, "continue-new", continue, person)

        assert {:error, :input_id_conflict} =
                 RunEngine.control(
                   engine,
                   "continue",
                   continue,
                   Map.put(person, :pause_deadline, 50_000)
                 )

        assert read(second) == delivered
      end
    end

    describe "a_rejected_control_is_not_an_accepted_one (protocol version #{version})" do
      for {label, retention} <- [{"retained", 1_024}, {"dropped", 1}] do
        test "a pause that the Unit quarantined, sent again after a restart with its ID #{label}" do
          c = fixture(protocol_version: @version, retention_count: unquote(retention))
          {_, _, initial} = c.unit_opts[:operator]

          unit_opts =
            Keyword.merge(c.unit_opts,
              operator: {Elzoo.RunEngineControlRetryTest.Refusing, :step, initial},
              on_transition_failure: :quarantine
            )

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
               unit_options: fn _ -> unit_opts end},
              id: make_ref()
            )

          {owner, bindings} = resource(c)
          proxy = start_supervised!({Resource, owner}, id: make_ref())
          opts = [directory: directory, bindings: bindings, resources: %{"document" => proxy}]
          engine = start(c, opts)

          # The Run is paused by an accepted pause, so a pause command would agree with it.
          assert {:ok, :applied} = pause(engine, "pause")
          assert %{state: %{paused: true}} = before = read(owner)
          sent = Resource.controls(proxy)

          at(c, 3_000)
          assert {:error, :durable_unit_transition_failed} = pause(engine, "rejected")
          assert Enum.count(rows(c), &(&1.kind == "rejected")) == 1
          assert inputs(c, "rejected") == 1

          GenServer.stop(engine)
          stop_settled_unit!(directory, c.prefix)
          Agent.update(c.host_mode, fn _ -> :recover end)
          engine = start(c, opts)

          # With retention 1 the wake's ID replaces the rejected one in the Unit.
          at(c, 4_000)
          assert {:ok, _} = RunEngine.input(engine, "wake", wake_of(@version), verified())

          at(c, 5_000)
          assert {:error, :durable_unit_transition_failed} = pause(engine, "rejected")
          assert inputs(c, "rejected") == if(unquote(retention) == 1, do: 2, else: 1)
          assert read(owner) == before
          assert Resource.controls(proxy) == sent
        end
      end
    end

    describe "a_replaced_control_never_acts_against_the_phase (protocol version #{version})" do
      test "a pause whose delivery was lost and that a continue replaced does not pause the Resource" do
        {c, engine, owner, proxy} = bound(fixture(protocol_version: @version))
        Resource.lose(proxy, 1)
        assert {:error, :resource_control_unknown} = pause(engine, "pause")
        at(c, 3_000)
        assert {:ok, :applied} = continue(engine, "continue")
        assert %{state: %{paused: false}} = before = read(owner)
        assert controls(before) == 1

        at(c, 4_000)
        assert {:ok, :applied} = pause(engine, "pause")
        assert view(engine).phase == :active
        assert read(owner) == before
        assert length(Resource.controls(proxy)) == 2
      end

      test "a continue whose delivery was lost and that a pause replaced does not resume the Resource" do
        {c, engine, owner, proxy} = bound(fixture(protocol_version: @version))
        assert {:ok, :applied} = pause(engine, "pause-1")
        Resource.lose(proxy, 1)
        at(c, 3_000)
        assert {:error, :resource_control_unknown} = continue(engine, "continue")
        at(c, 4_000)
        assert {:ok, :applied} = pause(engine, "pause-2")
        assert %{state: %{paused: true}} = before = read(owner)
        assert controls(before) == 2

        at(c, 5_000)
        assert {:ok, :applied} = continue(engine, "continue")
        assert view(engine).phase == :paused
        assert read(owner) == before
        assert length(Resource.controls(proxy)) == 3
      end

      test "a pause whose delivery was lost is delivered when it is sent again after the phase became its own again" do
        # The rule matches the phase, not the history: a continue replaced the pause, then
        # a Budget exhaustion paused the Run, and the pause sent again pauses the Resource.
        {c, engine, owner, proxy} = bound(exhaustible(@version))
        provider = begin_cost(engine, @version)
        Resource.lose(proxy, 1)
        assert {:error, :resource_control_unknown} = pause(engine, "pause")
        at(c, 3_000)
        assert {:ok, :applied} = continue(engine, "continue")
        at(c, 4_000)
        exhaust(engine, @version)
        assert view(engine).phase == :paused
        assert %{state: %{paused: false}} = read(owner)

        at(c, 5_000)
        assert {:ok, :applied} = pause(engine, "pause")
        assert %{state: %{paused: true}} = delivered = read(owner)
        assert controls(delivered) == 2
        assert [%{at_ms: 2_000, body: :pause} = first, _, second] = Resource.controls(proxy)
        assert first == second
        send(provider, {:result, %{}})
      end
    end

    describe "a_control_whose_step_leaves_another_phase_gives_no_command (protocol version #{version})" do
      test "a continue that an exhausted Budget leaves paused, the first time and sent again" do
        {c, engine, owner, proxy} = bound(exhaustible(@version))
        provider = begin_cost(engine, @version)
        exhaust(engine, @version)
        assert view(engine).phase == :paused
        assert %{state: %{paused: false}} = unpaused = read(owner)

        # The Budget paused the Run and no control paused the Resource: the continue
        # leaves the Run paused and gives the Resource nothing.
        at(c, 3_000)
        assert {:ok, :applied} = continue(engine, "continue-1")
        assert view(engine).phase == :paused
        assert read(owner) == unpaused

        assert {:ok, :applied} = pause(engine, "pause")
        assert %{state: %{paused: true}} = before = read(owner)
        assert controls(before) == 1

        at(c, 4_000)
        assert {:ok, :applied} = continue(engine, "continue-2")
        assert view(engine).phase == :paused
        assert read(owner) == before

        at(c, 5_000)
        assert {:ok, :applied} = continue(engine, "continue-2")
        assert {:ok, :applied} = continue(engine, "continue-1")
        assert read(owner) == before
        assert [%{body: :pause}] = Resource.controls(proxy)
        send(provider, {:result, %{}})
      end

      test "a terminal Run whose Resource cleanup is pending: a lost continue sent again, and a new pause" do
        open = %{
          "id" => "open",
          "kind" => "resource_open",
          "schema_id" => "elzoo.run-resource.action",
          "schema_version" => 1,
          "payload" => %{"run_id" => "run", "resource_name" => "document", "data" => %{}}
        }

        requests = [%{"type" => "request", "version" => @version, "actions" => [open]}]

        {c, engine, owner, proxy} =
          bound(
            fixture(
              protocol_version: @version,
              pattern: {TestPattern, :step, %{requests: requests}}
            )
          )

        assert {:ok, :applied} = RunEngine.input(engine, "start", start_of(@version), verified())
        assert_receive {:effect_started, opener, _}, 5_000
        opener_ref = Process.monitor(opener)

        assert {:ok, _} =
                 RunResource.command(owner, %{
                   id: "open-evidence",
                   at_ms: 2_000,
                   body:
                     {:observed, ["tenant", "account", "effect", "publish", "open"],
                      {:completed, %{opened_at_ms: 2_000}}}
                 })

        send(opener, {:result, %{}})
        assert_receive {:DOWN, ^opener_ref, :process, ^opener, _}, 5_000

        assert {:ok, :applied} =
                 RunEngine.input(engine, "consume-open", wake_of(@version), verified())

        assert %{state: %{phase: :open}} = read(owner)

        # The Resource is held and paused; the continue's delivery is lost.
        at(c, 3_000)
        assert {:ok, :applied} = pause(engine, "pause")
        Resource.lose(proxy, 1)
        at(c, 4_000)
        assert {:error, :resource_control_unknown} = continue(engine, "continue")
        assert %{state: %{phase: :open, paused: true}} = read(owner)

        # The Run ends on its owner; the engine sees it and dispatches the Resource's cleanup.
        {:ok, run_view} = Elzoo.RunApprovalRelease.status(c.run, "run")

        assert {:ok, _, _} =
                 Elzoo.RunApprovalRelease.command(c.run, %{
                   kind: :complete,
                   run_id: "run",
                   attempt_id: "attempt",
                   expected_revision: run_view.revision,
                   outcome: :failed,
                   reason: "control_retry_test",
                   evidence_ref: nil
                 })

        at(c, 5_000)
        assert {:ok, _} = RunEngine.input(engine, "observe-ending", wake_of(@version), verified())
        assert_receive {:effect_started, closing, _}, 5_000
        assert view(engine).phase == :terminal
        assert %{state: %{phase: :closing, paused: true}} = before = read(owner)
        sent = Resource.controls(proxy)
        assert length(sent) == 2

        at(c, 6_000)
        assert {:ok, :applied} = continue(engine, "continue")
        assert {:ok, :applied} = pause(engine, "pause")
        assert {:ok, :applied} = pause(engine, "pause-late")
        assert {:ok, :applied} = continue(engine, "continue-late")
        assert read(owner) == before
        assert Resource.controls(proxy) == sent
        send(closing, {:result, %{}})
      end
    end

    describe "the_command_does_not_depend_on_which_journal_row_is_found (protocol version #{version})" do
      test "a control recorded without a lookup key, sent again after the index is enabled" do
        # An in-memory journal whose Store keeps lookup keys only once `keys` holds true,
        # and a Unit that retains one completed ID.
        keys = start_supervised!({Agent, fn -> false end}, id: make_ref())
        c = fixture(protocol_version: @version, retention_count: 1)

        memory =
          start_supervised!(
            {Memory,
             [fold: DurableUnit.fold(c.unit_opts), limits: DurableUnit.limits(c.unit_opts)]},
            id: make_ref()
          )

        store = Store.new(Memory.store(memory), keys)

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
             unit_options: fn _ -> Keyword.put(c.unit_opts, :store, store) end},
            id: make_ref()
          )

        {owner, bindings} = resource(c)
        proxy = start_supervised!({Resource, owner}, id: make_ref())

        opts = [
          store: store,
          directory: directory,
          bindings: bindings,
          resources: %{"document" => proxy}
        ]

        engine = start(c, opts)

        keyed = fn ->
          for %{kind: "input", lookup_key: "in:pause"} = row <- journal(store, c), do: row
        end

        unkeyed = fn -> inputs(journal(store, c), "pause") - length(keyed.()) end

        assert {:ok, :applied} = pause(engine, "pause")
        at(c, 3_000)
        assert {:ok, :applied} = continue(engine, "continue")
        assert %{state: %{paused: false}} = before = read(owner)
        assert controls(before) == 2
        assert {unkeyed.(), length(keyed.())} == {1, 0}

        # The Store keeps lookup keys from here on; a new Unit sees that.
        Agent.update(keys, fn _ -> true end)
        GenServer.stop(engine)
        stop_settled_unit!(directory, c.prefix)
        Agent.update(c.host_mode, fn _ -> :recover end)
        engine = start(c, opts)

        # The Unit no longer retains the pause and would append it again with a key, so
        # that a lookup by key found a later row than a scan. No row is added.
        at(c, 4_000)
        assert {:ok, :applied} = pause(engine, "pause")
        assert {unkeyed.(), length(keyed.())} == {1, 0}
        assert read(owner) == before

        at(c, 5_000)
        assert {:ok, :applied} = pause(engine, "pause")
        assert view(engine).phase == :active
        assert read(owner) == before
        assert length(Resource.controls(proxy)) == 2
      end

      test "a result row of the control whose stored state names the other phase" do
        {c, engine, owner, proxy} = bound(fixture(protocol_version: @version))
        assert {:ok, :applied} = pause(engine, "pause")
        assert %{state: %{paused: true}} = before = read(owner)

        # Rewrite the state after the pause's step as active, in place, digest unchanged.
        [input] =
          for %{kind: "input"} = row <- rows(c),
              match?({1, {"pause", _}}, :erlang.binary_to_term(row.payload, [:safe])),
              do: row

        result = Enum.find(rows(c), &(&1.sequence == input.sequence + 1))
        assert result.kind == "result"
        {1, {"pause", state}} = :erlang.binary_to_term(result.payload, [:safe])
        assert state.control.lifecycle.phase == :paused

        changed =
          state
          |> put_in([:control, :lifecycle, :phase], :active)
          |> put_in([:control, :lifecycle, :pause_deadline], nil)

        bytes =
          :erlang.term_to_binary({1, {"pause", changed}}, [:deterministic, {:minor_version, 2}])

        table = Postgres.identifier(c.prefix) <> ".elzoo_log_records"

        assert %{num_rows: 1} =
                 c.repo.query!(
                   "UPDATE #{table} SET payload = $1 WHERE stream = $2 AND sequence = $3",
                   [bytes, c.prefix, result.sequence]
                 )

        at(c, 3_000)
        assert {:ok, :applied} = pause(engine, "pause")
        assert view(engine).phase == :paused
        assert read(owner) == before
        assert [first, second] = Resource.controls(proxy)
        assert first == second
      end
    end
  end

  # An engine with one RunResource, "document", behind the proxy.
  defp bound(c) do
    {owner, bindings} = resource(c)
    proxy = start_supervised!({Resource, owner}, id: make_ref())
    engine = start(c, bindings: bindings, resources: %{"document" => proxy})
    {Map.put(c, :bindings, bindings), engine, owner, proxy}
  end

  # A Run under `budget_rule: :pause` whose one tool call can spend more than the cap.
  defp exhaustible(version) do
    cost = %{"type" => "request", "version" => version, "actions" => [action("cost", "tool_call")]}

    fixture(
      protocol_version: version,
      pattern: {TestPattern, :step, %{requests: [cost]}},
      budget: %{cap: 1, unit: "credits", id: "budget", incarnation: "sealed"},
      budget_rule: :pause
    )
  end

  defp start_of(version), do: Map.put(start_input(), "version", version)
  defp wake_of(version), do: Map.put(wake(), "version", version)

  defp begin_cost(engine, version) do
    assert {:ok, :applied} = RunEngine.input(engine, "start", start_of(version), verified())
    assert_receive {:effect_started, provider, _}
    provider
  end

  defp exhaust(engine, version) do
    assert {:ok, :applied} =
             RunEngine.input(
               engine,
               "actual",
               Map.put(result("cost"), "version", version),
               verified(%{occurrence: {1, 0}, actual: 3, dispatch: "dispatched"})
             )
  end

  defp at(c, time), do: Agent.update(c.clock, fn _ -> time end)

  defp pause(engine, id),
    do: RunEngine.control(engine, id, %{kind: :pause, pause_deadline: 50_000}, verified())

  defp continue(engine, id),
    do:
      RunEngine.control(
        engine,
        id,
        %{kind: :continue, person_id: "person", run_deadline: 60_000},
        verified(%{verified_person: "person"})
      )

  # The Resource's whole view: its state and every entry it wrote.
  defp read(owner) do
    assert {:ok, view} = RunResource.read(owner, 0)
    view
  end

  # The entries of commands that a caller gave (a caller's ID is text).
  defp controls(view),
    do: Enum.count(view.entries, &match?(%{command_id: {:control, id}} when is_binary(id), &1))

  defp journal(store, c) do
    {:ok, rows, _} = DurableLog.read(store, c.prefix, 1, 1_000)
    rows
  end

  defp inputs(%{store: _} = c, id), do: inputs(rows(c), id)

  defp inputs(rows, id) do
    Enum.count(rows, fn row ->
      row.kind == "input" and match?({1, {^id, _}}, :erlang.binary_to_term(row.payload, [:safe]))
    end)
  end
end
