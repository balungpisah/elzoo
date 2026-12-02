# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_engine_test_helper.exs", __DIR__)

defmodule Elzoo.RunEngineReplacementLocalWorkTest.Pattern do
  # The root asks for local work "slow" at the start and, once the outcome of "slow"
  # arrives (whatever it is), for local work "second". Every input is reported to the
  # test process registered as :run_engine_observer.
  import Elzoo.RunEngine.TestHelper, only: [action: 1, request: 1, request_v2: 1]

  def step(state, input) do
    if observer = Process.whereis(:run_engine_observer),
      do: send(observer, {:pattern_input, input})

    case input do
      %{"kind" => "start"} ->
        {:Transition, state, {:some, ask(state, "slow")}}

      %{"kind" => "action_outcome", "action_id" => "slow"} ->
        {:Transition, state, {:some, ask(state, "second")}}

      _ ->
        {:Transition, state, :none}
    end
  end

  defp ask(%{version: 2}, id), do: request_v2([action(id)])
  defp ask(_, id), do: request([action(id)])

  # Work of "slow": reports its own process, then completes or raises on the test's word.
  def held(parent, payload) do
    send(parent, {:local_started, self()})

    receive do
      :finish -> payload
      :raise -> raise "local work failed"
    end
  end
end

defmodule Elzoo.RunEngineReplacementLocalWorkTest do
  # ELZ-482: a replacement Unit keeps the local work that the engine holds. AsyncWork runs
  # with max_concurrency 1, as under assembly/run-host.
  use ExUnit.Case, async: false
  import Elzoo.RunEngine.TestHelper
  alias Elzoo.{DynamicUnits, RunEngine}
  alias Elzoo.RunEngineReplacementLocalWorkTest.Pattern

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

  setup do
    Process.flag(:trap_exit, true)
    Process.register(self(), :run_engine_observer)
    :ok
  end

  describe "replacement_keeps_held_work" do
    test "a held task stays running across a replacement Unit, its outcome settles the slot once, and the next local work dispatches" do
      for version <- [1, 2] do
        {c, engine} = held_run(version)
        assert_receive {:local_started, task}, 5_000
        assert_receive {:pattern_input, %{"kind" => "start"}}

        # The Unit is replaced; the next input recovers it.
        assert :ok = DynamicUnits.stop(c.directory, c.prefix)
        assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(version), verified())

        assert view(engine).slots[{1, 0}].phase == :running, "v#{version}"
        assert local_reasons(c) == [], "v#{version}"
        assert Process.alive?(task)
        assert map_size(:sys.get_state(c.async).work) == 1
        assert Map.has_key?(:sys.get_state(engine).work, {1, 0})

        # Released, the task's own outcome settles the slot, given to the pattern once.
        send(task, :finish)
        slot = wait_for(engine, &(&1.slots[{1, 0}].phase == :settled)).slots[{1, 0}]
        assert slot.outcome == "completed", "v#{version}"

        assert_receive {:pattern_input,
                        %{
                          "kind" => "action_outcome",
                          "action_id" => "slow",
                          "outcome" => "completed"
                        }},
                       5_000

        # The capacity is free: the next local work dispatches and completes.
        second = wait_for(engine, &match?(%{phase: :settled}, &1.slots[{2, 0}])).slots[{2, 0}]
        assert second.outcome == "completed", "v#{version}"
        assert local_reasons(c) == [], "v#{version}"

        refute_receive {:pattern_input, %{"kind" => "action_outcome", "action_id" => "slow"}},
                       200

        GenServer.stop(engine)
      end
    end

    test "a held task that raises after a replacement Unit settles its slot by its own loss, not local_restart" do
      for version <- [1, 2] do
        {c, engine} = held_run(version)
        assert_receive {:local_started, task}, 5_000

        assert :ok = DynamicUnits.stop(c.directory, c.prefix)
        assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(version), verified())
        assert view(engine).slots[{1, 0}].phase == :running

        send(task, :raise)
        slot = wait_for(engine, &(&1.slots[{1, 0}].phase == :settled)).slots[{1, 0}]
        assert slot.outcome == "failed", "v#{version}"
        assert [{"local_lost", :unavailable}] = local_reasons(c), "v#{version}"

        assert_receive {:pattern_input,
                        %{"kind" => "action_outcome", "action_id" => "slow", "outcome" => "failed"}},
                       5_000

        refute_receive {:pattern_input, %{"kind" => "action_outcome", "action_id" => "slow"}},
                       200

        GenServer.stop(engine)
      end
    end

    test "a settled task's key leaves the engine's work, also across a replacement Unit" do
      for version <- [1, 2] do
        {c, engine} = held_run(version)
        assert_receive {:local_started, task}, 5_000
        send(task, :finish)
        wait_for(engine, &match?(%{phase: :settled}, &1.slots[{2, 0}]))

        assert :ok = DynamicUnits.stop(c.directory, c.prefix)
        assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(version), verified())

        work = :sys.get_state(engine).work
        refute Map.has_key?(work, {1, 0}), "v#{version}"
        refute Map.has_key?(work, {2, 0}), "v#{version}"
        assert local_reasons(c) == []
        GenServer.stop(engine)
      end
    end

    test "an approved local work that a replacement Unit finds running is not released or dispatched again; its own outcome settles it" do
      for version <- [1, 2] do
        {c, engine} = held_run(version, approval: true)
        {:ok, run} = Elzoo.RunApprovalRelease.status(c.run, "run")
        [%{request_key: key}] = run.approvals

        assert {:ok, :applied} =
                 RunEngine.control(
                   engine,
                   "consent",
                   %{kind: :approval_evidence, request_key: key, evidence: consent(key)},
                   verified()
                 )

        assert_receive {:local_started, task}, 5_000
        assert view(engine).slots[{1, 0}].phase == :running

        # The Unit is replaced; the next input recovers it, and its release stage leaves
        # the held work alone: no second task, no local_unavailable.
        assert :ok = DynamicUnits.stop(c.directory, c.prefix)
        assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(version), verified())
        refute_receive {:local_started, _}, 500
        assert view(engine).slots[{1, 0}].phase == :running, "v#{version}"
        assert map_size(:sys.get_state(c.async).work) == 1

        send(task, :finish)
        slot = wait_for(engine, &(&1.slots[{1, 0}].phase == :settled)).slots[{1, 0}]
        assert slot.outcome == "completed", "v#{version}"
        assert local_reasons(c) == [], "v#{version}"
        GenServer.stop(engine)
      end
    end

    test "a task whose slot a cancel control closes leaves the engine's work" do
      for version <- [1, 2] do
        {_c, engine} = held_run(version)
        assert_receive {:local_started, task}, 5_000
        assert Map.has_key?(:sys.get_state(engine).work, {1, 0})

        assert {:ok, :applied} =
                 RunEngine.control(
                   engine,
                   "cancel",
                   %{kind: :cancel, attempt_id: "attempt"},
                   verified()
                 )

        assert view(engine).slots[{1, 0}].phase == :settled, "v#{version}"
        refute Map.has_key?(:sys.get_state(engine).work, {1, 0}), "v#{version}"
        refute Process.alive?(task)
        GenServer.stop(engine)
      end
    end
  end

  defp held_run(version, opts \\ []) do
    c =
      fixture(
        protocol_version: version,
        max_concurrency: 1,
        pattern: {Pattern, :step, %{version: version}}
      )

    approval? = Keyword.get(opts, :approval, false)
    if approval?, do: require_approval(c)
    parent = self()

    bindings =
      Map.update!(c.opts[:bindings], "local_work", fn binding ->
        binding = if approval?, do: %{binding | effect_class: "publish"}, else: binding

        Map.put(binding, :work, fn
          %{"id" => "slow"} = a -> {Pattern, :held, [parent, a["payload"]]}
          a -> {Elzoo.RunEngine.TestPattern, :work, [a["payload"]]}
        end)
      end)

    engine = start(c, bindings: bindings)
    start = if version == 2, do: start_input_v2(), else: start_input()
    assert {:ok, :applied} = RunEngine.input(engine, "start", start, verified())
    {c, engine}
  end

  defp wake(2), do: Map.put(wake(), "version", 2)
  defp wake(_), do: wake()

  # The reason and loss of every failed local-work outcome record in the journal.
  defp local_reasons(c) do
    for row <- rows(c),
        row.kind == "input",
        {1, {_id, record}} = :erlang.binary_to_term(row.payload, [:safe]),
        is_map(record) and Map.get(record, :kind) == :protocol,
        reason = get_in(record, [:input, "payload", "reason"]),
        reason in ["local_restart", "local_lost", "local_unavailable"],
        do: {reason, record.correlation[:loss]}
  end
end
