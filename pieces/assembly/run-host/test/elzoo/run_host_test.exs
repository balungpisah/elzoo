# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_host_test_helper.exs", __DIR__)

defmodule Elzoo.RunHostTest do
  # The host on disposable PostgreSQL (and one full Memory scenario) with the scripted
  # stub of integration/ai-text-anthropic: no network, stub keys only.
  use ExUnit.Case, async: false
  import Elzoo.RunHost.TestHelper
  alias Elzoo.{Lease, RunEngine, RunHost}
  alias Elzoo.DurableLog.{Memory, PostgresHarness}

  setup_all do
    repo = database()
    on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  describe "end_to_end" do
    test "an AgentLoop Run answers; result/4 reads it before reap/2 and not after (PostgreSQL)" do
      end_to_end(postgres(), [])
    end

    test "the same Run on one Memory namespace with a manual-clock Lease, read again after its Unit sleeps" do
      env = memory()
      {host, spec} = end_to_end(env, idle_ms: 200, reap: false)
      units = state(host).units
      eventually(fn -> Registry.lookup(units, "unit/" <> spec.unit) == [] end)
      assert {:ok, %{outcome: :completed}} = RunHost.status(host, :e2e)

      assert {:ok, %{payload: %{"content" => "Hello from the model."}}} =
               RunHost.result(host, :e2e, scope(spec), limits())

      assert :ok = RunHost.reap(host, :e2e)
    end
  end

  defp end_to_end(env, opts) do
    stub = stub([answer("Hello from the model.")])
    {host, _} = host(env, notify() ++ Keyword.take(opts, [:idle_ms]))
    spec = spec("e2e", stub)

    assert :ok = RunHost.start_run(host, :e2e, spec)
    assert {:ok, :applied} = RunHost.input(host, :e2e, "start", start_input(), verified(spec))
    assert_receive {:terminal, :e2e, :completed}, 10_000

    assert {:ok, record} = RunHost.result(host, :e2e, scope(spec), limits())
    assert record.action_id == "bot:m:1"
    assert record.schema_id == "elzoo.ai-text.result"
    assert record.payload["content"] == "Hello from the model."
    assert record.payload["finish"] == "stop"

    assert {:error, :terminal} =
             RunHost.input(host, :e2e, "again", start_input(), verified(spec))

    assert length(requests(stub)) == 1

    if Keyword.get(opts, :reap, true) do
      assert :ok = RunHost.reap(host, :e2e)
      assert {:error, :not_running} = RunHost.result(host, :e2e, scope(spec), limits())

      assert {:error, :not_running} =
               RunHost.input(host, :e2e, "late", start_input(), verified(spec))
    end

    {host, spec}
  end

  describe "model_call_not_completed" do
    test "a model call that does not complete fails the Run with no host cancel" do
      env = postgres()
      stub = stub([{500, [], Elzoo.AiText.AnthropicStub.error("api_error", "overloaded upstream")}])
      {host, _} = host(env, notify())
      spec = spec("fails", stub)

      assert :ok = RunHost.start_run(host, :fails, spec)
      assert {:ok, :applied} = RunHost.input(host, :fails, "start", start_input(), verified(spec))
      assert_receive {:terminal, :fails, :failed}, 10_000

      assert {:failed, record} = RunHost.result(host, :fails, scope(spec), limits())
      assert record.action_id == "bot:finish"

      assert record.payload == %{
               "status" => "stopped",
               "reason" => "model_call_not_completed",
               "action_id" => nil,
               "turns" => 1
             }

      entries = transcript(host, :fails, spec)
      assert [%{outcome: "unknown", actual: :unknown}] = settlements(entries, "bot:m:1")

      assert [%{kind: "start"}, %{kind: "action_outcome"}] =
               for(
                 %{type: :input, input_id: id} = e <- entries,
                 not String.starts_with?(id, "out:"),
                 do: e
               )

      assert :ok = RunHost.reap(host, :fails)
      assert {:error, :not_running} = RunHost.result(host, :fails, scope(spec), limits())
    end
  end

  describe "capacity" do
    test "max_runs holds a terminal Run that is not reaped and a Run whose Unit sleeps; reap leaves no process of the Run" do
      env = postgres()
      stub = stub([{:block, answer("one")}])
      test = self()

      # The terminal callback of :done is held: a task of the host's shared supervisor
      # that only the reap of :done stops.
      on_terminal = fn
        :done, outcome ->
          send(test, {:terminal, :done, outcome})
          send(test, {:callback, self()})
          receive do: (:never -> :ok)

        ref, outcome ->
          send(test, {:terminal, ref, outcome})
      end

      # Keep the normal idle deadline for :done. The sleepy Unit is driven through the
      # directory's own live-generation idle event below, so this test does not make the
      # traced :done start race a scheduler-dependent 100 ms timer.
      {host, _} = host(env, on_terminal: on_terminal, max_runs: 2)
      sleepy = spec("sleepy", stub)
      done = spec("done", stub)

      assert :ok = RunHost.start_run(host, :sleepy, sleepy)
      units = state(host).units
      directory = state(host).directory
      _ = :sys.get_state(run(host, :sleepy).worker)
      sleepy_entry = :sys.get_state(directory).entries["unit/" <> sleepy.unit]
      sleepy_unit = sleepy_entry.pid
      sleepy_ref = Process.monitor(sleepy_unit)
      send(directory, {:idle, "unit/" <> sleepy.unit, sleepy_entry.generation, sleepy_entry.token})
      assert_receive {:DOWN, ^sleepy_ref, :process, ^sleepy_unit, _}, 5_000
      eventually(fn -> Registry.lookup(units, "unit/" <> sleepy.unit) == [] end)
      assert {:ok, %{phase: :active}} = RunHost.status(host, :sleepy)
      assert {:ok, %{status: :active}} = Lease.status(env.lease, "run/" <> sleepy.unit)

      # The processes of :done, found without the host's tracking: everything spawned
      # under its start (traced: its group leader, worker and all that the worker starts);
      # every task of the host's shared supervisor from now on (its callbacks, renewal,
      # expiry, teardown and release tasks; :sleepy starts none in this window, its lease
      # renews after 30 s); and its directory-owned Unit with the Writer, taken while its
      # model call keeps the Unit awake.
      trace_spawns(state(host).tasks)
      assert :ok = attribute(host, fn -> RunHost.start_run(host, :done, done) end)
      assert {:ok, :applied} = RunHost.input(host, :done, "start", start_input(), verified(done))
      assert_receive {:stub_entered, blocked}, 10_000
      assert [_unit, _writer | _] = unit = unit_pids(units, "unit/" <> done.unit)
      send(blocked, :release)
      assert_receive {:terminal, :done, :completed}, 5_000
      assert_receive {:callback, callback}, 5_000
      assert {:error, :capacity} = RunHost.start_run(host, :third, spec("third", stub))

      %{worker: worker, pids: %{engine: engine}} = run(host, :done)
      assert :ok = RunHost.reap(host, :done)
      pids = Enum.uniq(spawned() ++ unit)
      assert worker in pids and engine in pids and callback in pids
      assert length(pids) >= 13
      assert alive_pids(pids) == []
      assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/" <> done.unit)

      assert :ok = RunHost.start_run(host, :third, spec("third", stub))
      assert {:error, :capacity} = RunHost.start_run(host, :fourth, spec("fourth", stub))
    end

    test "a reap whose lease release is not confirmed keeps the reservation; a later reap frees it" do
      {:ok, fail} = Agent.start_link(fn -> false end)

      hook = fn
        :before_lock, _ -> if Agent.get_and_update(fail, &{&1, false}), do: raise("release fails")
        _, _ -> :ok
      end

      env = postgres(lease: [test_hook: hook])
      {host, _} = host(env, max_runs: 1)
      spec = spec("release", stub([]))

      assert :ok = RunHost.start_run(host, :release, spec)
      Agent.update(fail, fn _ -> true end)
      assert {:error, :release_unconfirmed} = RunHost.reap(host, :release)
      assert {:ok, %{status: :active}} = Lease.status(env.lease, "run/" <> spec.unit)
      assert {:error, :capacity} = RunHost.start_run(host, :other, spec("other", stub([])))
      assert :ok = RunHost.reap(host, :release)
      assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/" <> spec.unit)
      assert :ok = RunHost.start_run(host, :other, spec("other", stub([])))
    end

    test "a start and a wake waiting on an unconfirmed release are answered without a third request" do
      test = self()
      {:ok, hold} = Agent.start_link(fn -> false end)

      hook = fn
        :before_lock, %{key: "run/handover"} ->
          if Agent.get_and_update(hold, &{&1, false}) do
            send(test, {:releasing, self()})
            receive do: (:fail -> raise("the release fails"))
          end

        _, _ ->
          :ok
      end

      env = postgres(lease: [test_hook: hook])
      {cell, proof} = proof_cell()
      {host, specs} = host(env, max_runs: 1, fencing_proof: proof)
      spec = spec("handover", stub([]))
      remember(specs, :handover, spec)

      assert :ok = attribute(host, fn -> RunHost.start_run(host, :handover, spec) end)
      assert [_unit, _writer | _] = unit = unit_pids(state(host).units, "unit/" <> spec.unit)
      worker = run(host, :handover).worker
      Agent.update(hold, fn _ -> true end)
      reap = Task.async(fn -> RunHost.reap(host, :handover) end)
      assert_receive {:releasing, releaser}, 5_000

      start = Task.async(fn -> RunHost.start_run(host, :handover, spec) end)
      eventually(fn -> length(run(host, :handover).deferred) == 1 end)
      wake = Task.async(fn -> RunHost.wake(host, [:handover]) end)
      eventually(fn -> length(run(host, :handover).deferred) == 2 end)
      # Every process of the torn-down tenure is gone, its Unit and Writer included: the
      # start may open its journal.
      prove(cell, spawned() ++ unit, worker)
      send(releaser, :fail)

      assert {:error, :release_unconfirmed} = Task.await(reap)
      # The start takes the key over; the wake then finds the Run reserved.
      assert :ok = Task.await(start)
      assert [handover: {:error, :running}] = Task.await(wake)
      assert %{phase: :live} = run(host, :handover)

      assert {:ok, %{status: :active, holder: %{owner: "node-a"}}} =
               Lease.status(env.lease, "run/handover")
    end

    test "a failed start whose release is not confirmed keeps its reservation and tries the release again" do
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      # The claim passes; the release fails twice and then passes.
      hook = fn
        :before_lock, %{key: "run/failing"} ->
          if Agent.get_and_update(calls, &{&1, &1 + 1}) in [1, 2], do: raise("the release fails")

        _, _ ->
          :ok
      end

      env = postgres(lease: [test_hook: hook])
      {host, _} = host(env, max_runs: 1)
      spec = spec("failing", stub([]))

      assert {:error, {:start_failed, {:engine, :invalid_options_or_recovery}}} =
               RunHost.start_run(host, :failing, %{spec | request_cap: 0})

      # The reservation, and the responsibility for the lease, stay with the host.
      assert {:error, :capacity} = RunHost.start_run(host, :other, spec("other", stub([])))

      assert {:ok, %{status: :active, holder: %{owner: "node-a"}}} =
               Lease.status(env.lease, "run/failing")

      eventually(fn -> run(host, :failing) == nil end)
      assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/failing")
      assert Agent.get(calls, & &1) == 4
      assert :ok = RunHost.start_run(host, :other, spec("other", stub([])))
    end

    test "a reap that joins a failed start's unconfirmed release: the release is still tried until confirmed, and a start then succeeds with no other call" do
      test = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      # The claim passes; the first release waits for the test and fails; the next passes.
      hook = fn
        :before_lock, %{key: "run/joined"} ->
          if Agent.get_and_update(calls, &{&1, &1 + 1}) == 1 do
            send(test, {:releasing, self()})
            receive do: (:fail -> raise("the release fails"))
          end

        _, _ ->
          :ok
      end

      env = postgres(lease: [test_hook: hook])
      {host, _} = host(env, max_runs: 1)
      spec = spec("joined", stub([]))
      start = Task.async(fn -> RunHost.start_run(host, :joined, %{spec | request_cap: 0}) end)
      assert_receive {:releasing, releaser}, 5_000

      reap = Task.async(fn -> RunHost.reap(host, :joined) end)
      eventually(fn -> match?(%{reap: true}, run(host, :joined)) end)
      send(releaser, :fail)

      assert {:error, {:start_failed, {:engine, :invalid_options_or_recovery}}} =
               Task.await(start)

      assert {:error, :release_unconfirmed} = Task.await(reap)

      # The failed start keeps its release obligation, tried again with no other call.
      eventually(fn -> run(host, :joined) == nil end)
      assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/joined")
      assert Agent.get(calls, & &1) == 3
      assert :ok = RunHost.start_run(host, :other, spec("other", stub([])))
    end

    test "a wake that waits on an unconfirmed release and ends before its claim: the old lease is still released, so another owner can claim it" do
      test = self()
      {:ok, hold} = Agent.start_link(fn -> false end)

      hook = fn
        :before_lock, %{key: "run/orphaned"} ->
          if Agent.get_and_update(hold, &{&1, false}) do
            send(test, {:releasing, self()})
            receive do: (:fail -> raise("the release fails"))
          end

        _, _ ->
          :ok
      end

      env = postgres(lease: [test_hook: hook])
      {host, _} = host(env, max_runs: 1)
      spec = spec("orphaned", stub([]))

      assert :ok = RunHost.start_run(host, :orphaned, spec)
      Agent.update(hold, fn _ -> true end)
      reap = Task.async(fn -> RunHost.reap(host, :orphaned) end)
      assert_receive {:releasing, releaser}, 5_000

      # No spec is remembered for the Run: the wake's spec callback answers
      # {:error, :unknown_run}, so its tenure ends before it claims the key.
      wake = Task.async(fn -> RunHost.wake(host, [:orphaned]) end)
      eventually(fn -> length(run(host, :orphaned).deferred) == 1 end)
      send(releaser, :fail)

      assert {:error, :release_unconfirmed} = Task.await(reap)
      assert [orphaned: {:error, {:spec, :unknown_run}}] = Task.await(wake)

      # The release that the wake inherited is tried until confirmed: the key is free long
      # before the lease's 60 s expiry, and another owner claims it.
      eventually(fn -> run(host, :orphaned) == nil end)
      assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/orphaned")
      assert {:held, _} = Lease.claim(env.lease, "run/orphaned", "other-node", 60_000)
    end

    test "a tenure that took an old lease over reserves its key while its spec callback runs: another Run of that Unit is refused, and the failed tenure releases only its own old lease" do
      test = self()
      {:ok, hold} = Agent.start_link(fn -> false end)

      hook = fn
        :before_lock, %{key: "run/inherited"} ->
          if Agent.get_and_update(hold, &{&1, false}) do
            send(test, {:releasing, self()})
            receive do: (:fail -> raise("the release fails"))
          end

        _, _ ->
          :ok
      end

      env = postgres(lease: [test_hook: hook])

      # The wake's spec callback, in the new tenure's worker, waits for the test's answer.
      held_spec = fn :inherited ->
        send(test, {:spec_held, self()})
        receive do: ({:answer, answer} -> answer)
      end

      {host, _} = host(env, max_runs: 2, spec: held_spec)
      spec = spec("inherited", stub([]))
      assert :ok = RunHost.start_run(host, :inherited, spec)
      Agent.update(hold, fn _ -> true end)
      reap = Task.async(fn -> RunHost.reap(host, :inherited) end)
      assert_receive {:releasing, releaser}, 5_000

      wake = Task.async(fn -> RunHost.wake(host, [:inherited]) end)
      eventually(fn -> length(run(host, :inherited).deferred) == 1 end)
      send(releaser, :fail)
      assert {:error, :release_unconfirmed} = Task.await(reap)

      # The wake's tenure owes the release of the old lease, and has no Unit yet.
      assert_receive {:spec_held, callback}, 5_000
      assert %{phase: :starting, unit: nil, obligation: "run/inherited"} = run(host, :inherited)

      # Another Run that asks for the same Unit, and so the same lease key, is refused
      # before it claims anything.
      other = %{spec("other", stub([])) | unit: "inherited"}
      assert {:error, :identity_in_use} = RunHost.start_run(host, :other, other)
      assert run(host, :other) == nil

      # The callback fails: the tenure ends before its claim, and its cleanup releases the
      # old lease, which no other Run holds: the host keeps no Run, and another owner can
      # claim the key.
      send(callback, {:answer, {:error, :gone}})
      assert [inherited: {:error, {:spec, :gone}}] = Task.await(wake)
      eventually(fn -> run(host, :inherited) == nil end)
      assert state(host).runs == %{}
      assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/inherited")
      assert {:held, _} = Lease.claim(env.lease, "run/inherited", "other-node", 60_000)
    end

    test "an unconfirmed release whose result reaches the host before its task exits: nothing is freed or handed over until that exit" do
      test = self()
      {:ok, hold} = Agent.start_link(fn -> false end)

      hook = fn
        :before_lock, %{key: "run/handed"} ->
          if Agent.get_and_update(hold, &{&1, false}) do
            send(test, {:releasing, self()})
            receive do: (:fail -> raise("the release fails"))
          end

        _, _ ->
          :ok
      end

      env = postgres(lease: [test_hook: hook])
      {cell, proof} = proof_cell()
      {host, specs} = host(env, max_runs: 1, fencing_proof: proof)
      spec = spec("handed", stub([]))
      remember(specs, :handed, spec)

      assert :ok = attribute(host, fn -> RunHost.start_run(host, :handed, spec) end)
      assert [_unit, _writer | _] = unit = unit_pids(state(host).units, "unit/handed")
      %{token: token, worker: worker} = run(host, :handed)
      Agent.update(hold, fn _ -> true end)
      reap = Task.async(fn -> RunHost.reap(host, :handed) end)

      # The release task waits in the Lease backend; a start of the Run waits behind it.
      assert_receive {:releasing, releaser}, 5_000
      start = Task.async(fn -> RunHost.start_run(host, :handed, spec) end)
      eventually(fn -> length(run(host, :handed).deferred) == 1 end)
      prove(cell, spawned() ++ unit, worker)

      # The release's result, :unconfirmed, reaches the host while its task still runs (the
      # test delivers it under the job's reference, as the task delivers its result, and
      # the host has taken it once a later call returns).
      [job] = for {ref, {:release, :handed, _}} <- state(host).jobs, do: ref
      send(host, {job, :unconfirmed})
      assert %{token: ^token, phase: :releasing, deferred: [_]} = run(host, :handed)

      # Nothing frees the reservation or starts the next tenure while the task runs.
      assert Task.yield(start, 300) == nil
      assert Task.yield(reap, 0) == nil
      assert %{token: ^token, phase: :releasing} = run(host, :handed)
      assert Process.alive?(releaser)

      # Once the task has exited, the reap is answered and the start takes the key over.
      gone = Process.monitor(releaser)
      send(releaser, :fail)
      assert_receive {:DOWN, ^gone, :process, ^releaser, _}, 5_000
      assert {:error, :release_unconfirmed} = Task.await(reap)
      assert :ok = Task.await(start)
      assert %{phase: :live, token: next} = run(host, :handed)
      assert next != token

      assert {:ok, %{status: :active, holder: %{owner: "node-a"}}} =
               Lease.status(env.lease, "run/handed")
    end

    test "a callback's :DOWN that reaches the host after an unconfirmed release's result and before the release task exits frees and hands over nothing" do
      test = self()
      {:ok, hold} = Agent.start_link(fn -> false end)

      hook = fn
        :before_lock, %{key: "run/late"} ->
          if Agent.get_and_update(hold, &{&1, false}) do
            send(test, {:releasing, self()})
            receive do: (:fail -> raise("the release fails"))
          end

        _, _ ->
          :ok
      end

      env = postgres(lease: [test_hook: hook])
      {cell, proof} = proof_cell()
      {host, specs} = host(env, max_runs: 1, fencing_proof: proof)
      spec = spec("late", stub([]))
      remember(specs, :late, spec)

      assert :ok = attribute(host, fn -> RunHost.start_run(host, :late, spec) end)
      assert [_unit, _writer | _] = unit = unit_pids(state(host).units, "unit/late")
      %{token: token, worker: worker} = run(host, :late)
      Agent.update(hold, fn _ -> true end)
      reap = Task.async(fn -> RunHost.reap(host, :late) end)

      assert_receive {:releasing, releaser}, 5_000
      start = Task.async(fn -> RunHost.start_run(host, :late, spec) end)
      eventually(fn -> length(run(host, :late).deferred) == 1 end)
      prove(cell, spawned() ++ unit, worker)

      # The release's result, :unconfirmed, reaches the host while its task still runs.
      [job] = for {ref, {:release, :late, _}} <- state(host).jobs, do: ref
      send(host, {job, :unconfirmed})
      assert %{token: ^token, phase: :releasing, deferred: [_]} = run(host, :late)

      # A callback of the tenure that had exited when finish/3 filtered the callbacks (so
      # the release started), and whose :DOWN the host takes only now: its monitor is the
      # host's, under the Run's token, and its :DOWN arrives before the release task exits.
      callback = spawn(fn -> :ok end)
      monitor = make_ref()
      :sys.replace_state(host, &put_in(&1.monitors[monitor], {:late, token, :callback}))
      send(host, {:DOWN, monitor, :process, callback, :normal})
      refute Map.has_key?(state(host).monitors, monitor)

      # That :DOWN is not the release task's: nothing is freed or handed over.
      assert Task.yield(start, 300) == nil
      assert Task.yield(reap, 0) == nil
      assert %{token: ^token, phase: :releasing, busy: true} = run(host, :late)
      assert Process.alive?(releaser)

      # The release task's own exit acts on its result.
      gone = Process.monitor(releaser)
      send(releaser, :fail)
      assert_receive {:DOWN, ^gone, :process, ^releaser, _}, 5_000
      assert {:error, :release_unconfirmed} = Task.await(reap)
      assert :ok = Task.await(start)
      assert %{phase: :live, token: next} = run(host, :late)
      assert next != token
    end
  end

  describe "callbacks" do
    test "reap stops a callback that still runs before it frees the reservation; a callback may reap its own Run" do
      env = postgres()
      test = self()
      {:ok, cell} = Agent.start_link(fn -> nil end)

      on_terminal = fn
        :blocked, _ ->
          send(test, {:callback, self()})
          receive do: (:never -> :ok)

        :reaps, _ ->
          send(test, {:reaping, self()})
          RunHost.reap(Agent.get(cell, & &1), :reaps)
      end

      {host, _} = host(env, on_terminal: on_terminal, max_runs: 1)
      Agent.update(cell, fn _ -> host end)
      stub = stub([answer("one"), answer("two")])
      blocked = spec("blocked", stub)

      assert :ok = RunHost.start_run(host, :blocked, blocked)

      assert {:ok, :applied} =
               RunHost.input(host, :blocked, "start", start_input(), verified(blocked))

      assert_receive {:callback, callback}, 10_000
      assert :ok = RunHost.reap(host, :blocked)
      refute Process.alive?(callback)
      assert run(host, :blocked) == nil

      reaps = spec("reaps", stub)
      assert :ok = RunHost.start_run(host, :reaps, reaps)
      assert {:ok, :applied} = RunHost.input(host, :reaps, "start", start_input(), verified(reaps))
      assert_receive {:reaping, reaper}, 5_000
      eventually(fn -> run(host, :reaps) == nil end)
      refute Process.alive?(reaper)
      assert :ok = RunHost.start_run(host, :after, spec("after", stub))
    end

    test "a loss callback that hands the Run reference to an independent consumer: the consumer's wake waits until the callback has ended, then gets its disposition" do
      env = postgres()
      test = self()

      # The callback hands the reference to the test (a process that the Run does not
      # own), then goes on with work of its own until the test lets it end.
      on_lost = fn ref, _reason ->
        send(test, {:lost, ref, self()})
        receive do: (:end -> :ok)
      end

      {host, specs} = host(env, on_lost: on_lost, lease_ttl_ms: 1_000)
      spec = spec("handoff", stub([]))
      remember(specs, :handoff, spec)

      assert :ok = RunHost.start_run(host, :handoff, spec)

      {:held, _} =
        Lease.seize(env.lease, "run/" <> spec.unit, "operator", 60_000, :operator_takeover)

      assert_receive {:lost, :handoff, callback}, 3_000

      # The Run is being torn down and waits for its callback: the wake is deferred.
      consumer = Task.async(fn -> RunHost.wake(host, [:handoff]) end)
      eventually(fn -> match?(%{deferred: [_]}, run(host, :handoff)) end)
      assert Task.yield(consumer, 300) == nil
      assert Process.alive?(callback)

      send(callback, :end)

      assert [handoff: {:error, {:lease_refused, %{reason: :active}}}] =
               Task.await(consumer, 5_000)

      eventually(fn -> run(host, :handoff) == nil end)
    end

    test "a loss callback that calls wake/2 for its own Run waits on its own teardown until a reap stops it" do
      env = postgres()
      test = self()
      {:ok, cell} = Agent.start_link(fn -> nil end)

      on_lost = fn ref, _reason ->
        send(test, {:lost, ref, self()})
        send(test, {:callback_wake, RunHost.wake(Agent.get(cell, & &1), [ref])})
      end

      {host, specs} = host(env, on_lost: on_lost, lease_ttl_ms: 1_000)
      Agent.update(cell, fn _ -> host end)
      spec = spec("selfwait", stub([]))
      remember(specs, :selfwait, spec)

      assert :ok = RunHost.start_run(host, :selfwait, spec)

      {:held, _} =
        Lease.seize(env.lease, "run/" <> spec.unit, "operator", 60_000, :operator_takeover)

      assert_receive {:lost, :selfwait, callback}, 3_000

      # The wake is deferred until the teardown frees the reservation, and the teardown
      # waits for the callback that made the wake: neither goes on.
      eventually(fn -> match?(%{deferred: [_]}, run(host, :selfwait)) end)
      refute_receive {:callback_wake, _}, 500
      assert Process.alive?(callback)
      assert %{deferred: [_]} = run(host, :selfwait)

      # A reap stops the callback; the deferred wake then has no caller to answer.
      assert :ok = RunHost.reap(host, :selfwait)
      refute Process.alive?(callback)
      eventually(fn -> run(host, :selfwait) == nil end)
      refute_received {:callback_wake, _}
    end
  end

  describe "options_and_profile" do
    test "start_link refuses missing, out-of-range, malformed or inconsistent options" do
      env = postgres()
      {host, _} = host(env)
      base = Enum.reject(state(host).c, fn {k, v} -> is_nil(v) or k in [:allow_volatile, :name] end)

      name = fn ->
        Module.concat(Elzoo.RunHost.TestHost, "O#{System.unique_integer([:positive])}")
      end

      assert {:ok, _} = Elzoo.RunHost.start_link([name: name.()] ++ base)
      assert {:error, :invalid_options} = Elzoo.RunHost.start_link([:bad])

      assert {:ok, _} =
               Elzoo.RunHost.start_link(
                 [name: name.(), on_terminal: fn _, _, _ -> :ok end] ++
                   Keyword.delete(base, :on_terminal)
               )

      for opts <- [
            Keyword.delete(base, :owner_id),
            Keyword.put(base, :owner_id, String.duplicate("o", 201)),
            Keyword.put(base, :lease_ttl_ms, 0),
            Keyword.put(base, :max_runs, 0),
            Keyword.put(base, :on_terminal, fn _ -> :ok end),
            Keyword.put(base, :on_terminal, fn _, _, _, _ -> :ok end),
            Keyword.put(base, :on_terminal, :not_a_fun),
            Keyword.put(base, :evidence_store, Keyword.fetch!(memory().stores, :evidence_store)),
            Keyword.put(base, :lease, memory().lease),
            Keyword.put(base, :unknown, 1)
          ] do
        assert {:error, :invalid_options} = Elzoo.RunHost.start_link([name: name.()] ++ opts)
      end
    end

    test "start_link and init refuse duplicate keyword keys and boolean or non-atom :name options" do
      env = memory()
      {host, _} = host(env)
      base = Enum.reject(state(host).c, fn {k, v} -> is_nil(v) or k == :name end)

      name = fn ->
        Module.concat(Elzoo.RunHost.TestHost, "D#{System.unique_integer([:positive])}")
      end

      first_name = name.()
      second_name = name.()

      for dup_opts <- [
            [name: first_name, name: second_name] ++ base,
            [name: first_name, name: first_name] ++ base,
            [name: nil, name: second_name] ++ base,
            [name: first_name, name: nil] ++ base
          ] do
        assert {:error, :invalid_options} = RunHost.start_link(dup_opts)
        assert Process.whereis(first_name) == nil
        assert Process.whereis(second_name) == nil
        assert Process.whereis(Module.concat(second_name, Units)) == nil
        assert Process.whereis(Module.concat(second_name, Names)) == nil
        assert {:stop, :invalid_options} = RunHost.init(dup_opts)
      end

      for dup_opts <- [
            [name: first_name, owner_id: "node-a", owner_id: "node-b"] ++
              Keyword.delete(base, :owner_id),
            [name: first_name, max_runs: 1, max_runs: 2] ++ Keyword.delete(base, :max_runs)
          ] do
        assert {:error, :invalid_options} = RunHost.start_link(dup_opts)
        assert Process.whereis(first_name) == nil
        assert {:stop, :invalid_options} = RunHost.init(dup_opts)
      end

      for bad_name <- [true, false, "host", 123, {:global, :host}, {:via, Registry, {:r, :k}}] do
        bad_opts = [name: bad_name] ++ base
        assert {:error, :invalid_options} = RunHost.start_link(bad_opts)
        assert {:stop, :invalid_options} = RunHost.init(bad_opts)
      end

      assert Process.whereis(true) == nil
      assert Process.whereis(false) == nil

      improper = [{:name, first_name} | :improper]
      assert {:error, :invalid_options} = RunHost.start_link(improper)
      assert {:stop, :invalid_options} = RunHost.init(improper)

      omitted_owner = "node-omitted-#{System.unique_integer([:positive])}"
      omitted_opts = Keyword.put(base, :owner_id, omitted_owner)
      refute Keyword.has_key?(omitted_opts, :name)

      assert {:ok, unnamed} = RunHost.start_link(omitted_opts)
      on_exit(fn -> if Process.alive?(unnamed), do: GenServer.stop(unnamed) end)
      assert Process.info(unnamed, :registered_name) == {:registered_name, []}
      assert state(unnamed).units == Module.concat([RunHost, omitted_owner, Units])
      assert state(unnamed).names == Module.concat([RunHost, omitted_owner, Names])
    end

    test "Runner ETS table is :protected so external writes raise ArgumentError while reads and Run execution succeed" do
      env = memory()
      stub = stub([answer("protected table ok")])
      {host, _} = host(env, notify())
      spec = spec("ets-protected", stub)

      assert :ok = RunHost.start_run(host, :ets_protected, spec)
      %{worker: worker} = run(host, :ets_protected)
      %{table: table} = :sys.get_state(worker)

      assert :ets.info(table, :protection) == :protected
      assert :ets.info(table, :owner) == worker
      assert :ets.lookup(table, :attempt) == [{:attempt, spec.attempt_id}]
      assert :ets.lookup(table, :in_flight) == [{:in_flight, false}]

      assert_raise ArgumentError, fn ->
        :ets.insert(table, {:attempt, "tampered"})
      end

      assert_raise ArgumentError, fn ->
        :ets.insert(table, {:in_flight, true})
      end

      assert_raise ArgumentError, fn ->
        :ets.insert(table, {:stream_forwarder, self()})
      end

      assert_raise ArgumentError, fn ->
        :ets.delete(table, :attempt)
      end

      assert :ets.lookup(table, :attempt) == [{:attempt, spec.attempt_id}]
      assert :ets.lookup(table, :in_flight) == [{:in_flight, false}]
      assert :ets.lookup(table, :stream_forwarder) == []

      assert {:ok, :applied} =
               RunHost.input(host, :ets_protected, "start", start_input(), verified(spec))

      assert_receive {:terminal, :ets_protected, :completed}, 10_000

      assert {:ok, %{payload: %{"content" => "protected table ok"}}} =
               RunHost.result(host, :ets_protected, scope(spec), limits())

      assert :ok = RunHost.reap(host, :ets_protected)
    end

    test "a spec with an outside-profile binding or invalid spec is refused at start" do
      env = postgres()
      stub = stub([{:block, answer("late")}])
      {host, _} = host(env, notify())
      spec = spec("profile", stub)
      extra = %{spec.bindings["finish"] | id: "extra"}

      for kind <- ["model_call", "resource_open", "resource_use", "resource_close", "wait_event"] do
        assert {:error, :outside_profile} =
                 RunHost.start_run(host, {:outside, kind}, %{
                   spec
                   | bindings: Map.put(spec.bindings, kind, extra),
                     unit: "outside-" <> kind
                 })
      end

      assert {:error, :invalid_spec} = RunHost.start_run(host, :bad, Map.delete(spec, :ai))

      assert {:error, :invalid_spec} =
               RunHost.start_run(host, :long, %{spec | unit: String.duplicate("u", 156)})

      assert {:error, :invalid_spec} =
               RunHost.start_run(host, :extra_key, Map.put(spec, :unknown_key, 1))
    end

    test "Unit identities cannot name another Run's streams" do
      env = postgres()
      stub = stub([answer("one"), answer("two")])
      {host, _} = host(env, notify())
      x = spec("x", stub)
      y = spec("y", stub, unit: "run/x")

      for {ref, spec} <- [x: x, y: y] do
        assert :ok = RunHost.start_run(host, ref, spec)
        assert {:ok, :applied} = RunHost.input(host, ref, "start", start_input(), verified(spec))
        assert_receive {:terminal, ^ref, :completed}, 10_000
      end

      assert Enum.sort(streams(env, "%x")) == [
               "evidence/run/x",
               "evidence/x",
               "run/run/x",
               "run/x",
               "unit/run/x",
               "unit/x"
             ]
    end

    test "an exit of a Registry of the host stops the host with that reason" do
      env = postgres()
      {host, _} = host(env)
      ref = Process.monitor(host)
      Process.exit(Process.whereis(state(host).names), :kill)
      assert_receive {:DOWN, ^ref, :process, ^host, :killed}, 5_000
    end

    test "a host without a name takes the Registry names of its owner_id, the same after a restart" do
      env = postgres()
      {opts, _} = host_options(env, name: nil, owner_id: "node-stable")
      child = %{id: :stable, start: {RunHost, :start_link, [opts]}, restart: :temporary}
      names = {:"Elixir.Elzoo.RunHost.node-stable.Units", :"Elixir.Elzoo.RunHost.node-stable.Names"}

      first = start_supervised!(child)
      assert {state(first).units, state(first).names} == names
      # One host per name in a VM: a second host on the same names is refused.
      assert {:error, {:already_started, _}} = RunHost.start_link(opts)
      :ok = stop_supervised!(:stable)

      second = start_supervised!(child)
      assert {state(second).units, state(second).names} == names
    end

    test "a Run's group leader ends with its reap, and with its host when the host stops normally" do
      env = postgres()
      {host, _} = host(env)

      assert :ok = RunHost.start_run(host, :relayed, spec("relayed", stub([])))
      gl = run(host, :relayed).gl
      assert :ok = RunHost.reap(host, :relayed)
      refute Process.alive?(gl)

      assert :ok = RunHost.start_run(host, :stopped, spec("stopped", stub([])))
      gl = run(host, :stopped).gl
      assert :ok = GenServer.stop(host)
      refute Process.alive?(gl)
    end

    test "ELZ-578 a killed host ends the Run's worker with its own exit and tears down the tracked Run" do
      env = postgres()
      {host, _} = host(env)
      spec = spec("orphan", stub([]))
      assert :ok = attribute(host, fn -> RunHost.start_run(host, :orphan, spec) end)
      %{worker: worker} = run(host, :orphan)
      assert [_unit, _writer | _] = unit = unit_pids(state(host).units, "unit/orphan")
      pids = spawned() ++ unit
      assert worker in pids
      host_ref = Process.monitor(host)
      worker_ref = Process.monitor(worker)
      # Synchronize monitor installation before killing the linked host so the
      # host's linked :killed exit cannot beat the test's monitor signal.
      _ = Process.info(worker, :monitored_by)
      Process.exit(host, :kill)
      assert_receive {:DOWN, ^host_ref, :process, ^host, :killed}, 5_000
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, 5_000
      # An unlinked EffectIntent owner can outlive its host. Recovery still fences it.
      eventually(fn -> alive_pids(pids) == [] end)
    end

    test "ELZ-578 the killed host wins even if the real engine exit is queued first" do
      {host, _} = host(postgres())
      assert :ok = RunHost.start_run(host, :cascade, spec("cascade", stub([])))
      %{pids: %{engine: engine}, worker: worker} = run(host, :cascade)

      # Hold the host's engine monitor handling so the Runner sees both linked exits.
      :ok = :sys.suspend(host)

      try do
        assert_ordered_parent_exit(host, worker, engine, :killed, fn ->
          Process.exit(host, :kill)
        end)
      after
        if Process.alive?(host), do: :sys.resume(host)
      end
    end

    test "ELZ-578 a distinctive linked parent exit wins with the same order" do
      test = self()
      reason = {:shutdown, :host_exit_marker}

      host =
        spawn(fn ->
          {:ok, worker} = :proc_lib.start_link(__MODULE__, :start_exit_fixture, [self(), test])
          send(test, {:fixture_worker, self(), worker})
          receive do: (:stop -> exit(reason))
        end)

      on_exit(fn -> if Process.alive?(host), do: Process.exit(host, :kill) end)
      assert_receive {:fixture_worker, ^host, worker}, 5_000
      assert_receive {:fixture_engine, ^worker, engine}, 5_000

      assert_ordered_parent_exit(host, worker, engine, reason, fn -> send(host, :stop) end)
    end

    test "ELZ-578 a tracked engine exit keeps its reason while the host is alive" do
      {host, _} = host(postgres())
      spec = spec("tracked", stub([]))
      assert :ok = attribute(host, fn -> RunHost.start_run(host, :tracked, spec) end)
      %{pids: %{engine: engine}, worker: worker} = run(host, :tracked)
      assert [_unit, _writer | _] = unit = unit_pids(state(host).units, "unit/tracked")
      pids = spawned() ++ unit
      worker_ref = Process.monitor(worker)
      :ok = :sys.suspend(host)

      try do
        assert :ok = GenServer.stop(engine, :shutdown)

        assert_receive {:DOWN, ^worker_ref, :process, ^worker,
                        {:shutdown, {:exited, :engine, :shutdown}}},
                       5_000

        assert Process.alive?(host)
      after
        if Process.alive?(host), do: :sys.resume(host)
      end

      eventually(fn -> is_nil(run(host, :tracked)) and alive_pids(pids) == [] end)
      assert :ok = RunHost.start_run(host, :next, spec("next", stub([])))
      assert :ok = RunHost.reap(host, :next)
    end
  end

  def start_exit_fixture(host, test) do
    Process.flag(:trap_exit, true)
    # A real linked GenServer child and OTP parent exercise the production dispatch.
    {:ok, engine} = Agent.start_link(fn -> nil end)
    send(test, {:fixture_engine, self(), engine})
    :proc_lib.init_ack({:ok, self()})
    :gen_server.enter_loop(RunHost.Runner, [], %{host: host, pids: %{engine: engine}})
  end

  defp assert_ordered_parent_exit(host, worker, engine, reason, stop_host) do
    host_ref = Process.monitor(host)
    worker_ref = Process.monitor(worker)
    assert {:links, links} = Process.info(worker, :links)
    assert host in links
    assert engine in links
    assert :erlang.suspend_process(worker)

    try do
      assert :ok = GenServer.stop(engine, :shutdown)
      engine_exit = {:EXIT, engine, :shutdown}
      host_exit = {:EXIT, host, reason}

      eventually(fn -> worker_exit_messages(worker, [engine_exit]) == [engine_exit] end)
      stop_host.()
      assert_receive {:DOWN, ^host_ref, :process, ^host, ^reason}, 5_000

      eventually(fn ->
        worker_exit_messages(worker, [engine_exit, host_exit]) == [engine_exit, host_exit]
      end)
    after
      if Process.alive?(worker), do: :erlang.resume_process(worker)
    end

    assert_receive {:DOWN, ^worker_ref, :process, ^worker, ^reason}, 5_000
  end

  defp worker_exit_messages(worker, expected) do
    {:messages, messages} = Process.info(worker, :messages)
    Enum.filter(messages, &(&1 in expected))
  end

  describe "incarnation_and_conditional_reap" do
    test "status/3, arity-3 on_terminal, renewal stability, token isolation, halted status, and conditional reap/3 lifecycle" do
      env = postgres()
      stub = stub([answer("observed once")])
      test = self()

      on_terminal = fn ref, outcome, incarnation ->
        send(test, {:terminal, ref, outcome, incarnation})
      end

      {host, _} = host(env, on_terminal: on_terminal, lease_ttl_ms: 4_000)
      spec = spec("observed", stub)

      assert :ok = RunHost.start_run(host, :observed, spec)

      assert {:ok, %{phase: :active, outcome: nil}, inc} =
               RunHost.status(host, :observed, :with_incarnation)

      assert is_reference(inc)
      %{token: private_token, lease: %{generation: first_gen}} = run(host, :observed)
      assert inc != private_token

      # Public observation reference is not accepted as the internal control token.
      send(host, {:terminal, :observed, inc, :completed})
      assert {:error, :stale} = GenServer.call(host, {:runner, :observed, inc, :grant})
      assert {:error, :not_running} = RunHost.reap(host, :observed, private_token)
      refute_receive {:terminal, :observed, _, _}, 150
      assert %{phase: :live, admission: :open} = run(host, :observed)

      # Observation reference stays identical across confirmed lease renewals.
      eventually(fn ->
        case run(host, :observed) do
          nil -> flunk("observed Run was lost before lease renewal completed")
          %{lease: %{generation: gen}} -> gen != first_gen
        end
      end)

      assert {:ok, %{phase: :active}, ^inc} = RunHost.status(host, :observed, :with_incarnation)

      # Business input is still admitted and completes the Run through the real engine.
      assert {:ok, :applied} =
               RunHost.input(host, :observed, "start", start_input(), verified(spec))

      assert_receive {:terminal, :observed, :completed, ^inc}, 10_000
      refute_receive {:terminal, :observed, _, _}, 150

      assert {:ok, %{phase: :terminal, outcome: :completed}, ^inc} =
               RunHost.status(host, :observed, :with_incarnation)

      # Reap from a separate process using the observation reference frees the Run.
      assert :ok = Task.async(fn -> RunHost.reap(host, :observed, inc) end) |> Task.await()
      assert run(host, :observed) == nil
      assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/" <> spec.unit)
      assert {:error, :not_running} = RunHost.reap(host, :observed, inc)
      assert {:error, :not_running} = RunHost.status(host, :observed, :with_incarnation)
    end

    test "status/3 reports the incarnation on a halted engine without treating halt as effect evidence" do
      env = postgres(harness: true)
      stub = stub([answer("never used")])
      test = self()

      on_terminal = fn ref, outcome, incarnation ->
        send(test, {:terminal, ref, outcome, incarnation})
      end

      {host, _} = host(env, on_terminal: on_terminal)
      spec = spec("halted", stub)

      assert :ok = RunHost.start_run(host, :halted, spec)

      assert {:ok, %{phase: :active, reconciliation: nil}, inc} =
               RunHost.status(host, :halted, :with_incarnation)

      PostgresHarness.hook(env.stores[:unit_store], :inject, [:append, :unavailable])

      assert {:error, :storage_unknown} =
               RunHost.input(host, :halted, "start", start_input(), verified(spec))

      assert {:ok, %{reconciliation: :storage_unknown}, ^inc} =
               RunHost.status(host, :halted, :with_incarnation)

      refute_receive {:terminal, :halted, _, _}, 150
      assert :ok = RunHost.reap(host, :halted, inc)
      assert run(host, :halted) == nil
    end

    test "delayed observer conditional reap after fenced replacement on PostgreSQL" do
      delayed_observer_replacement(postgres())
    end

    test "delayed observer conditional reap after fenced replacement on one shared Memory namespace and Lease" do
      delayed_observer_replacement(memory())
    end

    test "stale predecessor observation reference at a lost start's on_lost barrier does not join teardown or release newer claim" do
      stale_predecessor_reap(false)
    end

    test "stale predecessor reap stays refused as confirmed teardown advances to awaiting" do
      stale_predecessor_reap(true)
    end

    test "tagged reap returning :release_unconfirmed retries with its saved reference while reservation exists without engine" do
      {:ok, fail} = Agent.start_link(fn -> false end)

      hook = fn
        :before_lock, _ -> if Agent.get_and_update(fail, &{&1, false}), do: raise("release fails")
        _, _ -> :ok
      end

      env = postgres(lease: [test_hook: hook])
      {host, _} = host(env, max_runs: 1)
      spec = spec("tagged-release", stub([]))

      assert :ok = RunHost.start_run(host, :tagged_release, spec)
      assert {:ok, _, inc} = RunHost.status(host, :tagged_release, :with_incarnation)

      Agent.update(fail, fn _ -> true end)
      assert {:error, :release_unconfirmed} = RunHost.reap(host, :tagged_release, inc)

      # Reservation stays with the same incarnation while the engine is gone.
      assert %{phase: :releasing, incarnation: ^inc} = run(host, :tagged_release)
      assert {:error, :not_running} = RunHost.status(host, :tagged_release)
      assert {:error, :not_running} = RunHost.status(host, :tagged_release, :with_incarnation)
      assert {:ok, %{status: :active}} = Lease.status(env.lease, "run/" <> spec.unit)
      assert {:error, :capacity} = RunHost.start_run(host, :other, spec("other", stub([])))

      # Retrying with the saved observation reference frees the lease and slot.
      assert :ok = RunHost.reap(host, :tagged_release, inc)
      assert run(host, :tagged_release) == nil
      assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/" <> spec.unit)
      assert :ok = RunHost.start_run(host, :other, spec("other", stub([])))
    end

    test "tagged read held after selection with reply queued returns old status and old incarnation after fenced replacement is live" do
      env = postgres()
      stub = stub([answer("replacement completed")])
      {cell, proof} = proof_cell()
      {host, specs} = host(env, notify() ++ [fencing_proof: proof])
      spec = spec("read-queued", stub)
      remember(specs, :read_queued, spec)

      assert :ok = attribute(host, fn -> RunHost.start_run(host, :read_queued, spec) end)
      unit = unit_pids(state(host).units, "unit/" <> spec.unit)
      %{worker: worker, incarnation: old_inc, pids: %{engine: old_engine}} = run(host, :read_queued)

      :sys.suspend(old_engine)
      reader = Task.async(fn -> RunHost.status(host, :read_queued, :with_incarnation) end)
      reader_pid = reader.pid

      eventually(fn ->
        queued?(old_engine, &match?({:"$gen_call", {^reader_pid, _}, :status}, &1))
      end)

      # Reader has selected old_engine and awaits its reply; hold reader while old_engine replies.
      :erlang.suspend_process(reader_pid)
      :sys.resume(old_engine)

      eventually(fn ->
        queued?(reader_pid, &match?({_, {:ok, %{phase: :active, request_count: 0}}}, &1))
      end)

      # Replace and advance the Run to completion while reader still holds the queued reply.
      assert :ok = RunHost.reap(host, :read_queued, old_inc)
      prove(cell, spawned() ++ unit, worker)
      assert [read_queued: :woken] = RunHost.wake(host, [:read_queued])
      %{phase: :live, incarnation: new_inc} = run(host, :read_queued)
      assert new_inc != old_inc

      assert {:ok, :applied} =
               RunHost.input(host, :read_queued, "start", start_input(), verified(spec))

      assert_receive {:terminal, :read_queued, :completed}, 10_000

      # Reader returns the old status paired with the old observation reference.
      :erlang.resume_process(reader_pid)

      assert {:ok, %{phase: :active, request_count: 0, outcome: nil}, ^old_inc} =
               Task.await(reader, 5_000)

      assert {:ok, %{phase: :terminal, outcome: :completed, request_count: 2}, ^new_inc} =
               RunHost.status(host, :read_queued, :with_incarnation)
    end

    test "tagged read whose selected engine dies before replying fails like status/2 without restarting on replacement" do
      env = postgres()
      stub = stub([])
      {cell, proof} = proof_cell()
      {host, specs} = host(env, fencing_proof: proof)
      spec = spec("read-died", stub)
      remember(specs, :read_died, spec)

      assert :ok = attribute(host, fn -> RunHost.start_run(host, :read_died, spec) end)
      unit = unit_pids(state(host).units, "unit/" <> spec.unit)
      %{worker: worker, pids: %{engine: old_engine}} = run(host, :read_died)

      engine_hold = suspend_bounded(old_engine, 15_000)
      reader = Task.async(fn -> RunHost.status(host, :read_died, :with_incarnation) end)
      reader_pid = reader.pid

      eventually(fn ->
        queued?(old_engine, &match?({:"$gen_call", {^reader_pid, _}, :status}, &1))
      end)

      reader_hold = suspend_bounded(reader_pid, 15_000)
      Process.exit(old_engine, :kill)
      await_suspension_end(engine_hold)
      eventually(fn -> run(host, :read_died) == nil end)
      prove(cell, spawned() ++ unit, worker)
      assert [read_died: :woken] = RunHost.wake(host, [:read_died])
      %{phase: :live, pids: %{engine: new_engine}} = run(host, :read_died)
      assert new_engine != old_engine

      trace([{RunEngine, :status, 1}])
      release_suspension(reader_hold)
      assert {:error, :not_running} = Task.await(reader, 5_000)
      delivered = :erlang.trace_delivered(reader_pid)
      assert_receive {:trace_delivered, ^reader_pid, ^delivered}, 5_000
      refute_received {:trace, ^reader_pid, :call, {RunEngine, :status, _}}
      assert :ok = RunHost.reap(host, :read_died)
    end

    test "suspension guard independently releases a held process without a test release" do
      test = self()

      target =
        spawn(fn ->
          receive do
            :ping -> send(test, {:pong, self()})
          after
            5_000 -> :ok
          end
        end)

      {guard, monitor} = suspend_bounded(target, 100)

      try do
        send(target, :ping)
        assert_receive {:DOWN, ^monitor, :process, ^guard, :suspension_timeout}, 2_000
        assert_receive {:pong, ^target}, 2_000
      after
        Process.exit(guard, :kill)
        Process.exit(target, :kill)
      end
    end
  end

  # A separate holder owns the suspension. It releases automatically when
  # the holder exits, even if the test is still alive and fails to signal it.
  defp suspend_bounded(target, timeout) do
    test = self()

    {holder, monitor} =
      spawn_monitor(fn ->
        owner = Process.monitor(test)
        target_ref = Process.monitor(target)
        :erlang.suspend_process(target)
        send(test, {:suspended, self(), target})

        receive do
          :release -> :ok
          {:DOWN, ^owner, :process, ^test, _} -> :ok
          {:DOWN, ^target_ref, :process, ^target, _} -> :ok
        after
          timeout -> exit(:suspension_timeout)
        end
      end)

    assert_receive {:suspended, ^holder, ^target}, 5_000
    {holder, monitor}
  end

  defp release_suspension({holder, _} = hold) do
    send(holder, :release)
    await_suspension_end(hold)
  end

  defp await_suspension_end({holder, monitor}) do
    assert_receive {:DOWN, ^monitor, :process, ^holder, :normal}, 5_000
  end

  defp stale_predecessor_reap(driven) do
    test = self()
    key = "run/barrier-reap"
    {:ok, armed} = Agent.start_link(fn -> false end)

    hook = fn
      :before_write, %{key: ^key} ->
        if Agent.get_and_update(armed, &{&1, false}) do
          send(test, {:claiming, self()})

          receive do
            :go -> :ok
          after
            15_000 -> exit(:barrier_timeout)
          end
        end

      _, _ ->
        :ok
    end

    on_lost = fn ref, reason ->
      send(test, {:lost, ref, reason, self()})

      receive do
        :go -> :ok
      after
        15_000 -> exit(:barrier_timeout)
      end
    end

    env = memory(lease: [test_hook: hook])
    {host, _} = host(env, on_lost: on_lost, lease_ttl_ms: 60_000)
    spec = spec("barrier-reap", stub([]))

    assert :ok = RunHost.start_run(host, :barrier_reap, spec)
    assert {:ok, _, pred_inc} = RunHost.status(host, :barrier_reap, :with_incarnation)
    assert :ok = RunHost.reap(host, :barrier_reap, pred_inc)

    Agent.update(armed, fn _ -> true end)
    start = Task.async(fn -> RunHost.start_run(host, :barrier_reap, spec) end)

    assert_receive {:claiming, backend}, 5_000
    directory = state(host).directory
    identity = "unit/" <> spec.unit

    # Only the driven variant holds the directory; the Host stays available for reap
    # and state reads while the real teardown waits for its Unit stop.
    if driven do
      assert %{unit: ^identity} = run(host, :barrier_reap)
      :erlang.suspend_process(directory)
    end

    {reclaimed, callback} =
      try do
        :sys.suspend(host)

        reclaimed =
          try do
            send(backend, :go)

            eventually(fn ->
              queued?(
                host,
                &match?({:"$gen_call", _, {:runner, :barrier_reap, _, {:held, _, _}}}, &1)
              )
            end)

            assert {:held, %{live: %{revision: reclaimed}}} =
                     Lease.claim(env.lease, key, "node-a", 60_000)

            reclaimed
          after
            :sys.resume(host)
          end

        assert_receive {:lost, :barrier_reap, {:lease_lost, %{reason: :superseded}}, callback},
                       3_000

        if driven do
          eventually(fn ->
            queued?(directory, &match?({:"$gen_call", _, {:stop, ^identity}}, &1))
          end)
        end

        assert %{phase: phase, admission: :lease_lost} = run(host, :barrier_reap)
        assert phase in [:tearing_down, :awaiting]
        if driven, do: assert(phase == :tearing_down)
        assert Process.alive?(callback)

        # Predecessor's observation reference is refused while on_lost is still held.
        assert {:error, :not_running} = RunHost.reap(host, :barrier_reap, pred_inc)
        assert Process.alive?(callback)
        {reclaimed, callback}
      after
        if driven, do: :erlang.resume_process(directory)
      end

    try do
      if driven do
        eventually(fn -> match?(%{phase: :awaiting}, run(host, :barrier_reap)) end)
      end

      assert %{phase: final_phase, admission: :lease_lost, reap: false} =
               run(host, :barrier_reap)

      assert final_phase in [:tearing_down, :awaiting]
      if driven, do: assert(final_phase == :awaiting)
      assert Process.alive?(callback)
    after
      send(callback, :go)
    end

    assert {:error, :lease_lost} = Task.await(start, 10_000)
    eventually(fn -> run(host, :barrier_reap) == nil end)

    assert {_, {:ok, %{status: :active, holder: %{owner: "node-a"}, record: ^reclaimed}}} =
             RunHost.lease_reading(env.lease, key, "node-a")
  end

  defp delayed_observer_replacement(env) do
    stub = stub([answer("completed before replacement")])
    test = self()
    {cell, proof} = proof_cell()

    on_terminal = fn ref, outcome, incarnation ->
      send(test, {:terminal, ref, outcome, incarnation})
    end

    {host, specs} = host(env, on_terminal: on_terminal, fencing_proof: proof, max_runs: 2)
    target_spec = spec("target", stub)
    other_spec = spec("other", stub)
    remember(specs, :target, target_spec)

    assert :ok = attribute(host, fn -> RunHost.start_run(host, :target, target_spec) end)
    assert :ok = RunHost.start_run(host, :other, other_spec)
    assert {:ok, _, other_inc} = RunHost.status(host, :other, :with_incarnation)

    assert [_unit, _writer | _] = unit = unit_pids(state(host).units, "unit/" <> target_spec.unit)
    worker = run(host, :target).worker

    assert {:ok, :applied} =
             RunHost.input(host, :target, "start", start_input(), verified(target_spec))

    assert_receive {:terminal, :target, :completed, old_inc}, 10_000

    assert {:ok, %{phase: :terminal, outcome: :completed}, ^old_inc} =
             RunHost.status(host, :target, :with_incarnation)

    # Remove the original reservation; neither the reference nor teardown proves fencing.
    assert :ok = RunHost.reap(host, :target, old_inc)
    assert run(host, :target) == nil
    assert [target: {:error, :fencing_unproven}] = RunHost.wake(host, [:target])

    prior = spawned() ++ unit
    assert alive_pids(prior) == []
    if env.kind == :memory, do: assert(Memory.inspect_state(env.store).paused == %{})
    prove(cell, prior, worker)

    # Replacement wakes and holds its slot, lease, and new observation reference.
    assert [target: :woken] = RunHost.wake(host, [:target])
    assert %{phase: :live, token: replacement_token} = run(host, :target)

    # Delayed observer reap with the old incarnation, another ref's tag, private token, or
    # malformed tokens returns {:error, :not_running} and changes nothing.
    for bad <- [old_inc, other_inc, replacement_token, nil, :bad, "ref", 123, {:tag, old_inc}] do
      assert {:error, :not_running} = RunHost.reap(host, :target, bad)
    end

    assert {:ok, %{phase: :terminal, outcome: :completed}, new_inc} =
             RunHost.status(host, :target, :with_incarnation)

    assert new_inc != old_inc
    assert new_inc != other_inc
    assert %{phase: :live} = run(host, :target)
    assert {:error, :capacity} = RunHost.start_run(host, :third, spec("third", stub))

    assert {:ok, %{status: :active, holder: %{owner: "node-a"}}} =
             Lease.status(env.lease, "run/" <> target_spec.unit)

    # Replacement's own conditional reap succeeds and frees the lease and slot.
    assert :ok = RunHost.reap(host, :target, new_inc)
    assert run(host, :target) == nil
    assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/" <> target_spec.unit)
    assert :ok = RunHost.reap(host, :other, other_inc)
  end

  defp queued?(pid, match) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, match)
  end
end
