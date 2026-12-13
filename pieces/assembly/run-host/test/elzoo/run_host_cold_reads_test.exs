# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_host_test_helper.exs", __DIR__)

defmodule Elzoo.RunHostColdReadsTest do
  use ExUnit.Case, async: false
  import Elzoo.RunHost.TestHelper
  alias Elzoo.{DurableLog, DurableUnit, RunHost}
  alias Elzoo.DurableLog.Memory

  setup_all do
    repo = database()
    on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  describe "disposable PostgreSQL 19 backend" do
    test "completed, sleeping, reaped, never-started-on-host, and absent Runs with max_runs: 1 and no lease/fencing/process side effects" do
      exercise_cold_reads(postgres())
    end

    test "failed Run cold read matches live result/4 and transcript/4 after reap" do
      exercise_failed_cold_read(postgres())
    end

    test "enforces spec, profile, scope, limits, and exact read_limit parity" do
      exercise_validation_and_bounds(postgres())
    end
  end

  describe "Memory backend" do
    test "completed, sleeping, reaped, never-started-on-host, and absent Runs with max_runs: 1 and no lease/fencing/process side effects" do
      exercise_cold_reads(memory())
    end

    test "failed Run cold read matches live result/4 and transcript/4 after reap" do
      exercise_failed_cold_read(memory())
    end

    test "enforces spec, profile, scope, limits, exact read_limit, and pruned-history retention parity" do
      env = memory()
      {host, _spec, specs, _live_res, _live_tr} = exercise_validation_and_bounds(env)

      # Pruned Unit history -> {:error, :history} for BOTH read_result/4 and read_transcript/4
      # Wake or start a fresh completed Run, checkpoint its Unit before reap, then retain (prune)
      stub = stub([answer("Prune me.")])
      prune_spec = spec("prune-cold", stub)
      remember(specs, :prune, prune_spec)

      assert :ok = RunHost.start_run(host, :prune, prune_spec)

      assert {:ok, :applied} =
               RunHost.input(host, :prune, "start", start_input(), verified(prune_spec))

      assert_receive {:terminal, :prune, :completed}, 10_000

      [{unit_pid, _}] = Registry.lookup(state(host).units, "unit/" <> prune_spec.unit)
      assert {:committed, _} = DurableUnit.checkpoint(unit_pid)
      unit_rows = rows(env, "unit/" <> prune_spec.unit)
      through = length(unit_rows)
      assert :ok = RunHost.reap(host, :prune)

      assert {:committed, ^through} =
               Memory.retain(
                 env.stores[:unit_store],
                 "unit/" <> prune_spec.unit,
                 0,
                 through,
                 :crypto.strong_rand_bytes(16)
               )

      assert {:error, :history} =
               RunHost.read_result(host, :prune, scope(prune_spec), limits())

      assert {:error, :history} =
               RunHost.read_transcript(host, :prune, scope(prune_spec), limits())
    end

    test "R9-14 improper wake list and struct specs return typed errors without crashing Host or cold reads" do
      env = memory()
      {host, specs} = host(env, max_runs: 2)
      stub = stub([answer("ok")])
      valid = spec("r9-14", stub)

      # Improper list in wake/2 and direct GenServer call must not crash the shared Host
      assert {:error, :invalid_run_refs} = RunHost.wake(host, [:r1 | :r2])
      assert {:error, :invalid_run_refs} = GenServer.call(host, {:wake, [:r1 | :r2]})
      assert Process.alive?(host)

      # Struct specs / nested struct fields refuse cleanly in start_run, read_result, and read_transcript
      bad_specs = [
        %URI{},
        Map.put(valid, :gate, %URI{}),
        Map.put(valid, :effect_intent, %URI{}),
        Map.put(valid, :ai, %URI{}),
        Map.put(valid, :ai, %{"elzoo.ai-text.request" => %URI{}}),
        Map.put(valid, :bindings, %URI{}),
        Map.put(valid, :provider_refs, %URI{}),
        Map.put(valid, :budget, %URI{}),
        Map.put(valid, :schemas, %URI{})
      ]

      for {bad, idx} <- Enum.with_index(bad_specs) do
        ref = {:bad_spec, idx}
        remember(specs, ref, bad)
        assert {:error, :invalid_spec} = RunHost.start_run(host, ref, bad)
        assert {:error, :invalid_spec} = RunHost.read_result(host, ref, scope(valid), limits())
        assert {:error, :invalid_spec} = RunHost.read_transcript(host, ref, scope(valid), limits())
      end

      assert Process.alive?(host)
    end
  end

  defp exercise_cold_reads(env) do
    stub = stub([answer("Hello from cold read.")])
    fencing_calls = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

    fencing_proof = fn _ref ->
      Agent.update(fencing_calls, &(&1 + 1))
      :fenced
    end

    {host, specs} =
      host(
        env,
        notify() ++ [max_runs: 1, idle_ms: 200, fencing_proof: fencing_proof]
      )

    spec = spec("cold-e2e", stub)
    remember(specs, :e2e, spec)

    assert :ok = RunHost.start_run(host, :e2e, spec)
    assert {:ok, :applied} = RunHost.input(host, :e2e, "start", start_input(), verified(spec))
    assert_receive {:terminal, :e2e, :completed}, 10_000

    live_result = RunHost.result(host, :e2e, scope(spec), limits())
    live_transcript = RunHost.transcript(host, :e2e, scope(spec), limits())
    assert {:ok, %{payload: %{"content" => "Hello from cold read."}}} = live_result
    assert {:ok, %{run_id: _, entries: entries}} = live_transcript
    assert entries != []

    # 1. Sleeping Run (Unit went idle and stopped while host still holds Run):
    # cold reads return identical result/transcript and do NOT wake the Unit!
    units = state(host).units
    eventually(fn -> Registry.lookup(units, "unit/" <> spec.unit) == [] end)

    assert ^live_result = RunHost.read_result(host, :e2e, scope(spec), limits())
    assert ^live_transcript = RunHost.read_transcript(host, :e2e, scope(spec), limits())
    assert [] == Registry.lookup(units, "unit/" <> spec.unit)

    # 2. Reaped Run: live result/4 and transcript/4 return {:error, :not_running},
    # while cold read_result/4 and read_transcript/4 return identical result/transcript
    # with zero max_runs reservation, zero lease claims, zero fencing_proof calls,
    # and zero per-Run processes started.
    assert :ok = RunHost.reap(host, :e2e)
    assert {:error, :not_running} = RunHost.result(host, :e2e, scope(spec), limits())
    assert {:error, :not_running} = RunHost.transcript(host, :e2e, scope(spec), limits())

    before_run_rows = rows(env, "run/" <> spec.unit)
    before_unit_rows = rows(env, "unit/" <> spec.unit)
    before_ev_rows = rows(env, "evidence/" <> spec.unit)
    before_fencing = Agent.get(fencing_calls, & &1)

    # Trace spawns during cold reads to prove zero processes (even temporary ones) are started
    :erlang.trace(self(), true, [:procs])
    :erlang.trace(host, true, [:procs])

    try do
      assert ^live_result = RunHost.read_result(host, :e2e, scope(spec), limits())
      assert ^live_transcript = RunHost.read_transcript(host, :e2e, scope(spec), limits())
    after
      :erlang.trace(self(), false, [:procs])
      :erlang.trace(host, false, [:procs])
    end

    refute_received {:trace, _, :spawn, _, _}

    # Zero host slots, zero per-Run processes, zero fencing_proof calls, zero store writes/lease claims
    host_state = state(host)
    assert host_state.runs == %{}
    assert DynamicSupervisor.which_children(host_state.supervisor) == []
    assert Registry.lookup(host_state.units, "unit/" <> spec.unit) == []
    assert Registry.lookup(host_state.names, "unit/" <> spec.unit) == []
    assert Agent.get(fencing_calls, & &1) == before_fencing
    assert ^before_run_rows = rows(env, "run/" <> spec.unit)
    assert ^before_unit_rows = rows(env, "unit/" <> spec.unit)
    assert ^before_ev_rows = rows(env, "evidence/" <> spec.unit)

    # 3. max_runs: 1 slot occupancy proof:
    # Start a second Run :occupant using the ONLY slot on host (max_runs: 1).
    # Cold-reading :e2e succeeds while the single slot is occupied!
    stub2 = stub([answer("Occupant answer.")])
    spec2 = spec("cold-occ", stub2)
    remember(specs, :occupant, spec2)
    assert :ok = RunHost.start_run(host, :occupant, spec2)
    assert {:error, :capacity} = RunHost.start_run(host, :third, spec("cold-third", stub([])))

    assert ^live_result = RunHost.read_result(host, :e2e, scope(spec), limits())
    assert ^live_transcript = RunHost.read_transcript(host, :e2e, scope(spec), limits())
    assert Agent.get(fencing_calls, & &1) == before_fencing
    assert :ok = RunHost.reap(host, :occupant)

    # 4. Separate host2 that NEVER started :e2e and has fencing_proof: nil:
    {host2, specs2} = host(env, owner_id: "cold-reader-host", max_runs: 1, fencing_proof: nil)
    remember(specs2, :e2e, spec)

    assert {:error, :not_running} = RunHost.result(host2, :e2e, scope(spec), limits())
    assert {:error, :not_running} = RunHost.transcript(host2, :e2e, scope(spec), limits())
    assert ^live_result = RunHost.read_result(host2, :e2e, scope(spec), limits())
    assert ^live_transcript = RunHost.read_transcript(host2, :e2e, scope(spec), limits())
    assert state(host2).runs == %{}
    assert DynamicSupervisor.which_children(state(host2).supervisor) == []
    assert ^before_run_rows = rows(env, "run/" <> spec.unit)

    # 5. Absent Run (valid spec, stream never created) -> {:error, :not_found}
    absent_spec = spec("cold-absent", stub([]))
    remember(specs2, :absent, absent_spec)

    assert {:error, :not_running} = RunHost.result(host2, :absent, scope(absent_spec), limits())

    assert {:error, :not_running} =
             RunHost.transcript(host2, :absent, scope(absent_spec), limits())

    assert {:error, :not_found} =
             RunHost.read_result(host2, :absent, scope(absent_spec), limits())

    assert {:error, :not_found} =
             RunHost.read_transcript(host2, :absent, scope(absent_spec), limits())
  end

  defp exercise_failed_cold_read(env) do
    stub = stub([{500, [], Elzoo.AiText.AnthropicStub.error("api_error", "overloaded upstream")}])
    {host, specs} = host(env, notify())
    spec = spec("cold-fail", stub)
    remember(specs, :fails, spec)

    assert :ok = RunHost.start_run(host, :fails, spec)
    assert {:ok, :applied} = RunHost.input(host, :fails, "start", start_input(), verified(spec))
    assert_receive {:terminal, :fails, :failed}, 10_000

    live_result = RunHost.result(host, :fails, scope(spec), limits())
    live_transcript = RunHost.transcript(host, :fails, scope(spec), limits())
    assert match?({:failed, _}, live_result) or match?({:terminal, :failed}, live_result)
    assert {:ok, %{entries: entries}} = live_transcript
    assert entries != []

    assert :ok = RunHost.reap(host, :fails)
    assert {:error, :not_running} = RunHost.result(host, :fails, scope(spec), limits())
    assert {:error, :not_running} = RunHost.transcript(host, :fails, scope(spec), limits())

    assert ^live_result = RunHost.read_result(host, :fails, scope(spec), limits())
    assert ^live_transcript = RunHost.read_transcript(host, :fails, scope(spec), limits())
  end

  defp exercise_validation_and_bounds(env) do
    stub = stub([answer("Bounds check.")])
    {host, specs} = host(env, notify())
    spec = spec("cold-bounds", stub)
    remember(specs, :bounds, spec)

    assert :ok = RunHost.start_run(host, :bounds, spec)
    assert {:ok, :applied} = RunHost.input(host, :bounds, "start", start_input(), verified(spec))
    assert_receive {:terminal, :bounds, :completed}, 10_000

    live_result = RunHost.result(host, :bounds, scope(spec), limits())
    live_transcript = RunHost.transcript(host, :bounds, scope(spec), limits())
    assert :ok = RunHost.reap(host, :bounds)

    # Spec callback errors
    assert {:error, {:spec, :unknown_run}} =
             RunHost.read_result(host, :unregistered, scope(spec), limits())

    assert {:error, {:spec, :unknown_run}} =
             RunHost.read_transcript(host, :unregistered, scope(spec), limits())

    # Outside-profile binding
    outside_spec = Map.update!(spec, :bindings, &Map.put(&1, "wait_event", %{}))
    remember(specs, :outside, outside_spec)

    assert {:error, :outside_profile} =
             RunHost.read_result(host, :outside, scope(outside_spec), limits())

    assert {:error, :outside_profile} =
             RunHost.read_transcript(host, :outside, scope(outside_spec), limits())

    # Invalid spec (including RunEngine.init pure spec bounds: request_cap, pattern, budget, run_deadline, schemas)
    for bad_spec <- [
          Map.put(spec, :retention, 0),
          Map.put(spec, :extra_key, true),
          Map.put(spec, :ai, %{}),
          Map.put(spec, :request_cap, 0),
          Map.put(spec, :request_cap, 257),
          Map.put(spec, :pattern, :not_a_tuple),
          Map.put(spec, :budget, %{unit: "tokens", cap: -1, id: "b", incarnation: "i"}),
          Map.put(spec, :run_deadline, 0),
          Map.put(spec, :schemas, :not_a_map)
        ] do
      remember(specs, :bad, bad_spec)
      assert {:error, :invalid_spec} = RunHost.read_result(host, :bad, scope(spec), limits())
      assert {:error, :invalid_spec} = RunHost.read_transcript(host, :bad, scope(spec), limits())
    end

    # Scope validation
    for bad_scope <- [
          %{},
          %{scope(spec) | tenant: "wrong"},
          %{scope(spec) | principal: "wrong"},
          %{scope(spec) | run_id: "wrong"},
          Map.put(scope(spec), :extra, true)
        ] do
      assert {:error, :scope} = RunHost.read_result(host, :bounds, bad_scope, limits())
      assert {:error, :scope} = RunHost.read_transcript(host, :bounds, bad_scope, limits())
    end

    # Limits validation
    for bad_limits <- [
          %{},
          %{max_records: 0, max_bytes: 1},
          %{max_records: 65_537, max_bytes: 1},
          %{max_records: 1, max_bytes: 0},
          %{max_records: 1, max_bytes: 536_870_913}
        ] do
      assert {:error, :invalid_limits} = RunHost.read_result(host, :bounds, scope(spec), bad_limits)

      assert {:error, :invalid_limits} =
               RunHost.read_transcript(host, :bounds, scope(spec), bad_limits)
    end

    # Exact read_limit parity
    {:ok, unit_rows, _} = DurableLog.read(env.stores[:unit_store], "unit/" <> spec.unit, 1, 1_000)
    unit_bytes = Enum.sum(Enum.map(unit_rows, &:erlang.iolist_size(DurableLog.canonical_bytes(&1))))
    exact_tr = %{max_records: length(unit_rows), max_bytes: unit_bytes}

    assert ^live_transcript = RunHost.read_transcript(host, :bounds, scope(spec), exact_tr)

    assert {:error, :read_limit} =
             RunHost.read_transcript(host, :bounds, scope(spec), %{
               exact_tr
               | max_records: exact_tr.max_records - 1
             })

    assert {:error, :read_limit} =
             RunHost.read_transcript(host, :bounds, scope(spec), %{
               exact_tr
               | max_bytes: exact_tr.max_bytes - 1
             })

    {:ok, %{evidence_ref: %{sequence: ev_seq}}} = live_result

    {:ok, [ev_row], _} =
      DurableLog.read(env.stores[:evidence_store], "evidence/" <> spec.unit, ev_seq, 1)

    ev_bytes = :erlang.iolist_size(DurableLog.canonical_bytes(ev_row))
    exact_res = %{max_records: length(unit_rows) + 1, max_bytes: unit_bytes + ev_bytes}

    assert ^live_result = RunHost.read_result(host, :bounds, scope(spec), exact_res)

    assert {:error, :read_limit} =
             RunHost.read_result(host, :bounds, scope(spec), %{
               exact_res
               | max_records: exact_res.max_records - 1
             })

    assert {:error, :read_limit} =
             RunHost.read_result(host, :bounds, scope(spec), %{
               exact_res
               | max_bytes: exact_res.max_bytes - 1
             })

    {host, spec, specs, live_result, live_transcript}
  end
end
