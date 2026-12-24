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

defmodule Elzoo.RunEngineControlRetryTest do
  # A pause or continue control gives each bound RunResource one command. These groups
  # count the records that the Resource wrote when the caller sends the same control
  # again: after later controls, after an internal pause, after a lost delivery, after
  # a stop of the engine between its commit and the delivery, and with two Resources.
  use ExUnit.Case, async: false
  import Elzoo.RunEngine.TestHelper
  alias Elzoo.{RunEngine, RunResource}
  alias Elzoo.RunEngine.TestPattern
  alias Elzoo.RunEngineControlRetryTest.Resource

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

  describe "a_delivered_control_sent_again_writes_nothing" do
    for {label, times} <- [
          {"different clock readings", [2_000, 3_000, 4_000, 5_000]},
          {"one clock reading", [2_000, 2_000, 2_000, 2_000]}
        ] do
      test "a pause sent again after a continue, and that continue sent again after a second pause (#{label})" do
        [first, second, third, fourth] = unquote(times)
        {c, engine, owner, proxy} = bound()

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
      {c, engine, owner, proxy} = bound()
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
      {c, engine, owner, _proxy} = bound(exhaustible())
      provider = begin_cost(engine)
      assert {:ok, :applied} = pause(engine, "pause")
      at(c, 3_000)
      assert {:ok, :applied} = continue(engine, "continue")
      assert %{state: %{paused: false}} = before = read(owner)

      # An actual of 3 over a cap of 1 pauses the Run; no control did.
      at(c, 4_000)
      exhaust(engine)
      assert view(engine).phase == :paused
      assert read(owner) == before

      at(c, 5_000)
      assert {:ok, :applied} = continue(engine, "continue")
      assert view(engine).phase == :paused
      assert read(owner) == before
      send(provider, {:result, %{}})
    end

    test "a control whose ID the Unit no longer retains is still a control sent again" do
      # The Unit keeps one completed ID, so it appends the first pause again as a new
      # input; the fold's own list of lifecycle IDs makes that step change nothing.
      {c, engine, owner, _proxy} = bound(fixture(retention_count: 1))
      assert {:ok, :applied} = pause(engine, "pause-1")
      at(c, 3_000)
      assert {:ok, :applied} = continue(engine, "continue")
      before = read(owner)
      inputs = inputs(c, "pause-1")
      assert inputs == 1

      at(c, 4_000)
      assert {:ok, :applied} = pause(engine, "pause-1")
      assert inputs(c, "pause-1") == 2
      assert view(engine).phase == :active
      assert read(owner) == before
    end
  end

  describe "a_control_whose_command_never_arrived" do
    test "a lost delivery is answered resource_control_unknown and the same control delivers it, at the time of its record" do
      {c, engine, owner, proxy} = bound()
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
      {c, engine, owner, proxy} = bound()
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
      c = fixture()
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

  describe "a_replaced_control_never_acts_against_the_phase" do
    test "a pause whose delivery was lost and that a continue replaced does not pause the Resource" do
      {c, engine, owner, proxy} = bound()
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
      {c, engine, owner, proxy} = bound()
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
  end

  describe "a_continue_that_an_exhausted_budget_leaves_paused" do
    test "does not resume the Resource, and neither does the same continue sent again" do
      {c, engine, owner, proxy} = bound(exhaustible())
      provider = begin_cost(engine)
      exhaust(engine)
      assert view(engine).phase == :paused
      assert %{state: %{paused: false}} = read(owner)

      at(c, 3_000)
      assert {:ok, :applied} = pause(engine, "pause")
      assert %{state: %{paused: true}} = read(owner)

      at(c, 4_000)
      assert {:ok, :applied} = continue(engine, "continue")
      assert view(engine).phase == :paused
      assert %{state: %{paused: true}} = before = read(owner)
      assert controls(before) == 2

      at(c, 5_000)
      assert {:ok, :applied} = continue(engine, "continue")
      assert view(engine).phase == :paused
      assert read(owner) == before
      # The Run stayed paused at the continue's own step, so its command is a pause.
      assert [_, %{body: :pause, at_ms: 4_000} = first, second] = Resource.controls(proxy)
      assert first == second
      send(provider, {:result, %{}})
    end
  end

  # An engine with one RunResource, "document", behind the proxy.
  defp bound(c \\ fixture()) do
    {owner, bindings} = resource(c)
    proxy = start_supervised!({Resource, owner}, id: make_ref())
    engine = start(c, bindings: bindings, resources: %{"document" => proxy})
    {Map.put(c, :bindings, bindings), engine, owner, proxy}
  end

  # A Run under `budget_rule: :pause` whose one tool call can spend more than the cap.
  defp exhaustible,
    do:
      fixture(
        pattern: {TestPattern, :step, %{requests: [request([action("cost", "tool_call")])]}},
        budget: %{cap: 1, unit: "credits", id: "budget", incarnation: "sealed"},
        budget_rule: :pause
      )

  defp begin_cost(engine) do
    assert {:ok, :applied} = send_input(engine)
    assert_receive {:effect_started, provider, _}
    provider
  end

  defp exhaust(engine) do
    assert {:ok, :applied} =
             RunEngine.input(
               engine,
               "actual",
               result("cost"),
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

  defp inputs(c, id) do
    Enum.count(rows(c), fn row ->
      row.kind == "input" and match?({1, {^id, _}}, :erlang.binary_to_term(row.payload, [:safe]))
    end)
  end
end
