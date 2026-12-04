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

               receive do
                 {:release_append, ^ref} -> :ok
               after
                 15_000 -> exit(:append_release_missing)
               end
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
    Process.send_after(self(), {:release_append, ref}, 5_500)
    assert_receive {:release_append, ^ref}, 10_000
    send(writer, {:release_append, ref})

    assert {:ok, :applied} = Task.await(caller, 10_000)

    {:ok, [%{kind: "input", payload: bytes}], _} =
      Elzoo.DurableLog.read(c.store, c.prefix, target, 1)

    assert {1, {_, %{kind: ^kind}}} = :erlang.binary_to_term(bytes, [:safe])

    assert {:ok, %{reconciliation: nil, slots: %{{1, 0} => %{phase: :waiting}}}} =
             RunEngine.status(engine)

    assert {:ok, :applied} = RunEngine.input(engine, "wake", wake(), verified())
  end
end
