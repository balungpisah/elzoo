# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_engine_test_helper.exs", __DIR__)

defmodule Elzoo.RunEngineUnitLimitTest do
  use ExUnit.Case, async: false

  import Elzoo.RunEngine.TestHelper
  alias Elzoo.{DynamicUnits, RunEngine}
  alias Elzoo.RunEngine.TestPattern

  setup_all do
    database = database()
    {:ok, units} = Registry.start_link(keys: :unique, name: Elzoo.RunEngine.UnitRegistry)
    {:ok, engines} = Registry.start_link(keys: :unique, name: Elzoo.RunEngine.TestRegistry)

    for pid <- [units, engines], do: Process.unlink(pid)
    on_exit(fn -> for pid <- [units, engines, database], do: Supervisor.stop(pid) end)
  end

  # Each step appends its input and result separately. Configure occupies
  # revisions 1–2, ingress 3–4 and the first gate verdict in the drain 5–6.
  test "slow_drain_step_applies" do
    assert_slow_append_applies(5, :gate)
  end

  test "slow_ingress_step_applies" do
    assert_slow_append_applies(3, :protocol)
  end

  test "slow_startup_snapshot_succeeds" do
    c = fixture()
    parent = self()
    ref = make_ref()

    # Finish the directory's first-answer barrier before arming the Unit, so
    # the next snapshot is the engine's own startup call.
    assert {:ok, unit} = DynamicUnits.start(c.directory, c.prefix)

    :ok =
      :sys.install(
        unit,
        {fn
           _, {:in, {:"$gen_call", _, :snapshot}}, _ ->
             send(parent, {:snapshot_held, ref})
             await_release(ref)
             :done

           state, _, _ ->
             state
         end, nil}
      )

    starter =
      Task.async(fn ->
        Process.flag(:trap_exit, true)

        case RunEngine.start_link(c.opts) do
          {:ok, engine} = started ->
            Process.unlink(engine)
            started

          error ->
            error
        end
      end)

    assert_receive {:snapshot_held, ^ref}, 10_000
    release_after_default_limit(unit, ref)

    assert {:ok, engine} = Task.await(starter, 10_000)
    on_exit(fn -> if Process.alive?(engine), do: GenServer.stop(engine) end)
    assert {:ok, %{phase: :active, reconciliation: nil}} = RunEngine.status(engine)
  end

  defp assert_slow_append_applies(target, kind) do
    parent = self()
    ref = make_ref()

    c =
      fixture(pattern: {TestPattern, :step, %{requests: [request([action("ask", "ask_person")])]}})

    {module, config} = c.store

    store =
      {module,
       %{
         config
         | test_dispatch: fn op, request, run ->
             if op == :append and request.stream == c.prefix and request.target == target do
               send(parent, {:append_held, ref, self()})

               await_release(ref)
             end

             config.test_dispatch.(op, request, run)
           end
       }}

    directory =
      start_supervised!(
        {DynamicUnits,
         registry: Elzoo.RunEngine.UnitRegistry,
         supervisor: c.supervisor,
         idle_ms: 60_000,
         unit_options: fn _ -> Keyword.put(c.unit_opts, :store, store) end}
      )

    engine = start(c, store: store, directory: directory)
    caller = Task.async(fn -> send_input(engine) end)

    assert_receive {:append_held, ^ref, writer}, 10_000
    release_after_default_limit(writer, ref)

    assert {:ok, :applied} = Task.await(caller, 10_000)

    {:ok, [%{kind: "input", payload: bytes}], _} =
      Elzoo.DurableLog.read(c.store, c.prefix, target, 1)

    assert {1, {_, %{kind: ^kind}}} = :erlang.binary_to_term(bytes, [:safe])

    assert {:ok, %{reconciliation: nil, slots: %{{1, 0} => %{phase: :waiting}}}} =
             RunEngine.status(engine)

    assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
  end

  defp await_release(ref) do
    receive do
      {:release, ^ref} -> :ok
    after
      15_000 -> exit(:release_missing)
    end
  end

  defp release_after_default_limit(process, ref) do
    Process.send_after(self(), {:release, ref}, 5_500)
    assert_receive {:release, ^ref}, 10_000
    send(process, {:release, ref})
  end
end
