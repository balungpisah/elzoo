# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_host_test_helper.exs", __DIR__)

defmodule Elzoo.RunHostStartTest.Pattern do
  # The root asks for local work "lw1" at the start; once an outcome of "lw1" arrives
  # (the loss that a wake records for it), for local work "lw2"; once "lw2" completes,
  # it finishes naming "lw2".
  def step(state, %{"kind" => "start"}), do: ask(state, "lw1")

  def step(state, %{"kind" => "action_outcome", "action_id" => "lw1"}), do: ask(state, "lw2")

  def step(state, %{"kind" => "action_outcome", "action_id" => "lw2", "outcome" => "completed"}) do
    finish = %{
      "id" => "done",
      "kind" => "finish",
      "schema_id" => "result",
      "schema_version" => 1,
      "payload" => %{"action_id" => "lw2"}
    }

    {:Transition, state, {:some, %{"type" => "request", "version" => 1, "actions" => [finish]}}}
  end

  def step(state, _), do: {:Transition, state, :none}

  defp ask(state, id) do
    action = %{
      "id" => id,
      "kind" => "local_work",
      "schema_id" => "result",
      "schema_version" => 1,
      "payload" => %{"computed" => id}
    }

    {:Transition, state, {:some, %{"type" => "request", "version" => 1, "actions" => [action]}}}
  end

  # Work of "lw1": it never ends by itself (the reap stops it).
  def blocked(test) do
    send(test, {:lw1_started, self()})
    receive do: (:never -> :ok)
  end

  # Work of "lw2": it ends once the one-shot read fault that its dispatch armed was
  # consumed (by the worker's first route read), so its outcome reaches the worker while
  # the route is unverified.
  def after_fault(store, test, payload) do
    wait_consumed(store)
    send(test, {:lw2_done, self()})
    payload
  end

  defp wait_consumed(store) do
    if Map.has_key?(Elzoo.DurableLog.Memory.inspect_state(store).faults, :read) do
      Process.sleep(1)
      wait_consumed(store)
    else
      :ok
    end
  end
end

defmodule Elzoo.RunHostStartTest.HeldReplay do
  def step(state, %{"kind" => "start"}) do
    send(Process.whereis(__MODULE__), {:held_replay, self()})

    receive do
      :release_replay -> {:Transition, state, :none}
    end
  end

  def step(state, _input), do: {:Transition, state, :none}
end

defmodule Elzoo.RunHostStartTest do
  # ELZ-483: a bounded, reapable start (#1126) and no dropped local_work outcome during
  # the start (#1127).
  use ExUnit.Case, async: false
  import Elzoo.RunHost.TestHelper
  alias Elzoo.{Lease, RunHost}
  alias Elzoo.DurableLog.Memory
  alias Elzoo.RunHostStartTest.{HeldReplay, Pattern}
  alias Elzoo.RunHost.ManualTime

  setup_all do
    repo = database()
    on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  describe "start_timeout_option" do
    test "start_timeout_ms is 1..86,400,000, 60,000 by default; any other value is invalid_options" do
      env = memory()

      for bad <- [0, 86_400_001, 1.5, :infinity, nil] do
        {opts, _} = host_options(env, start_timeout_ms: bad)
        assert {:error, :invalid_options} = RunHost.start_link(opts), inspect(bad)
      end

      for good <- [1, 86_400_000] do
        {opts, _} = host_options(env, start_timeout_ms: good)
        assert {:ok, host} = RunHost.start_link(opts)
        assert state(host).c.start_timeout_ms == good
        GenServer.stop(host)
      end

      {host, _} = host(env)
      assert state(host).c.start_timeout_ms == 60_000
    end
  end

  describe "start_deadline" do
    test "a wake whose spec callback never returns fails start_timeout by the real 300 ms start deadline, frees its slot and kills the callback" do
      env = memory()
      test = self()
      {specs_fun, specs} = held_specs(test, [:r1])
      {host, _} = host(env, max_runs: 1, start_timeout_ms: 300, spec: specs_fun)

      # The spec callback never returns, so only the real start deadline can answer the
      # wake; a slow host makes that later, never another answer.
      wake = Task.async(fn -> RunHost.wake(host, [:r1]) end)
      assert_receive {:spec_held, :r1, callback}, 5_000
      assert [r1: {:error, :start_timeout}] = Task.await(wake, 10_000)
      refute Process.alive?(callback)
      eventually(fn -> run(host, :r1) == nil end)
      # Nothing was claimed: the key that r1's spec would name stays free.
      assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/r1")

      # The slot is free (max_runs 1): another Run is admitted. Its own start can meet the
      # same 300 ms deadline on a slow host, so only its admission is asserted.
      spec = spec("r2", stub([]))
      remember(specs, :r2, spec)
      reply = RunHost.start_run(host, :r2, spec)
      assert reply in [:ok, {:error, :start_timeout}]
      if reply == :ok, do: assert(:ok = RunHost.reap(host, :r2))
    end

    test "on a manual node_time the start deadline is a timer on that time: real time past it ends nothing, and advancing to it fails the wake start_timeout (ELZ-506)" do
      env = memory()
      test = self()
      start_supervised!({ManualTime, 1_000_000})
      {specs_fun, _} = held_specs(test, [:r1])

      {host, _} =
        host(env, max_runs: 1, start_timeout_ms: 300, spec: specs_fun, node_time: ManualTime)

      wake = Task.async(fn -> RunHost.wake(host, [:r1]) end)
      assert_receive {:spec_held, :r1, _callback}, 5_000
      %{token: token} = run(host, :r1)
      assert {1_000_300, {:start_deadline, :r1, token}} in ManualTime.pending(host)

      # Real time passes the deadline twice over: the start is still waiting.
      assert Task.yield(wake, 600) == nil
      ManualTime.advance(300)
      assert [r1: {:error, :start_timeout}] = Task.await(wake, 10_000)
    end

    test "a wake whose fencing_proof never returns after a confirmed claim fails start_timeout and releases the lease (real renewal timer; deadline message delivered by the test), on Memory and PostgreSQL" do
      for env <- [memory(), postgres()] do
        # The renewal is the host's real timer, half the 3 s TTL in, so the claim and the
        # renewal are confirmed with wide margins under load. The start deadline is the
        # test's own message once the renewal is seen (its real timer is tested by the
        # hung-spec test), so the order cannot depend on load.
        {host, spec, mode} = proof_host(env, lease_ttl_ms: 3_000)
        Agent.update(mode, fn _ -> :hang end)

        wake = Task.async(fn -> RunHost.wake(host, [:held]) end)
        assert_receive {:proof_held, proof_pid}, 5_000
        %{lease: %{generation: first}} = run(host, :held)
        assert first != nil

        # The lease is renewed while the start hangs.
        eventually(fn ->
          match?(
            %{phase: :starting, lease: %{generation: g}} when g not in [nil, first],
            run(host, :held)
          )
        end)

        %{token: token} = run(host, :held)
        send(host, {:start_deadline, :held, token})
        assert [held: {:error, :start_timeout}] = Task.await(wake, 10_000)
        refute Process.alive?(proof_pid)
        eventually(fn -> run(host, :held) == nil end)
        assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/" <> spec.unit)
        assert {:held, _} = Lease.claim(env.lease, "run/" <> spec.unit, "other-node", 60_000)
        GenServer.stop(host)
      end
    end

    test "a start lost before its deadline keeps the lost-start rules: lease_lost, nothing released, and the later deadline does nothing (real lease fence; deadline message delivered by the test)" do
      env = memory()
      # The loss is the host's real fence at the lease deadline (3 s TTL); the start
      # deadline is the test's own message after the loss, with its real timer at 60 s.
      {host, spec, mode} = proof_host(env, lease_ttl_ms: 3_000)
      Agent.update(mode, fn _ -> :hang end)

      wake = Task.async(fn -> RunHost.wake(host, [:held]) end)
      assert_receive {:proof_held, _proof_pid}, 5_000
      eventually(fn -> match?(%{lease: %{generation: g}} when g != nil, run(host, :held)) end)
      %{token: token} = run(host, :held)

      # The lease clock cannot be read: no renewal or reading confirms the lease, and the Run
      # is fenced at its deadline (lost :expired), long before its start deadline.
      :ok = Lease.Clock.fail(env.clock, true)
      assert [held: {:error, :lease_lost}] = Task.await(wake, 10_000)
      eventually(fn -> run(host, :held) == nil end)

      # The start deadline of the lost tenure comes now and does nothing: the lost start's
      # lease is still this owner's, nothing released it.
      send(host, {:start_deadline, :held, token})
      _ = state(host)
      :ok = Lease.Clock.fail(env.clock, false)

      assert {:ok, %{status: :active, holder: %{owner: "node-a"}}} =
               Lease.status(env.lease, "run/" <> spec.unit)
    end

    test "a claim that commits after a reap of its start stays this owner's with no renewal (real 2 s watch), until its TTL on the advanced lease clock; this node re-claims it at once" do
      test = self()
      {:ok, cell} = Agent.start_link(fn -> MapSet.new() end)

      # The first claim of each listed key waits in the lease backend for the test's word.
      hook = fn
        :after_clock, %{key: "run/late-" <> _ = key} ->
          if Agent.get_and_update(cell, &{not MapSet.member?(&1, key), MapSet.put(&1, key)}) do
            send(test, {:claiming, key, self()})
            receive do: (:go -> :ok)
          end

        _, _ ->
          :ok
      end

      env = memory(lease: [test_hook: hook])
      {host, _} = host(env, lease_ttl_ms: 3_000)

      for {name, ref} <- [{"late-a", :late_a}, {"late-b", :late_b}] do
        spec = spec(name, stub([]))
        key = "run/" <> name
        start = Task.async(fn -> RunHost.start_run(host, ref, spec) end)
        assert_receive {:claiming, ^key, backend}, 5_000
        assert %{phase: :starting, held: nil} = run(host, ref)

        # The reap ends the start while its claim is in flight: the slot is freed, nothing
        # is released (the host never saw the claim).
        assert :ok = RunHost.reap(host, ref)
        assert {:error, :reaped} = Task.await(start, 10_000)
        assert run(host, ref) == nil

        # The claim commits after the reap: the key is this owner's, and nothing renews it.
        send(backend, :go)

        eventually(fn ->
          match?(
            {:ok, %{status: :active, holder: %{owner: "node-a"}}},
            Lease.status(env.lease, key)
          )
        end)

        # A renewal would be due 1.5 s in: none comes.
        {:ok, %{revision: revision}} = Lease.status(env.lease, key)
        Process.sleep(2_000)
        assert {:ok, %{revision: ^revision, status: :active}} = Lease.status(env.lease, key)
        assert {:lease_refused, %{reason: :active}} = Lease.claim(env.lease, key, "node-b", 60_000)

        case ref do
          # Another node takes the key once its TTL passed on the lease clock.
          :late_a ->
            :ok = Lease.Clock.advance(env.clock, 3_001_000)
            assert {:held, _} = Lease.claim(env.lease, key, "node-b", 60_000)

          # This node's own next start re-claims it at once and releases it at its reap.
          :late_b ->
            assert :ok = RunHost.start_run(host, ref, spec)
            assert :ok = RunHost.reap(host, ref)
            assert {:ok, %{status: :free}} = Lease.status(env.lease, key)
            assert {:held, _} = Lease.claim(env.lease, key, "node-b", 60_000)
        end
      end
    end

    test "a deadline after the Run went live does nothing (its message delivered by the test)" do
      env = memory()
      {host, _} = host(env)
      spec = spec("live", stub([]))
      assert :ok = RunHost.start_run(host, :live, spec)
      %{token: token, start_timer: timer} = run(host, :live)
      # The deadline's timer is cancelled (synchronously) before start_run/3 is answered.
      assert Process.read_timer(timer) == false
      # A deadline message of this tenure that comes after the Run went live does nothing.
      send(host, {:start_deadline, :live, token})
      assert {:ok, _} = RunHost.status(host, :live)
      assert %{phase: :live} = run(host, :live)
      assert :ok = RunHost.reap(host, :live)
    end
  end

  describe "reap_starting" do
    test "a reap of a Run whose spec callback hangs ends the start: reaped, callback killed, slot freed" do
      env = memory()
      test = self()
      {specs_fun, specs} = held_specs(test, [:r1])
      {host, _} = host(env, max_runs: 1, spec: specs_fun)

      wake = Task.async(fn -> RunHost.wake(host, [:r1]) end)
      assert_receive {:spec_held, :r1, callback}, 5_000

      assert :ok = RunHost.reap(host, :r1)
      assert [r1: {:error, :reaped}] = Task.await(wake, 10_000)
      refute Process.alive?(callback)
      assert run(host, :r1) == nil

      spec = spec("r2", stub([]))
      remember(specs, :r2, spec)
      assert :ok = RunHost.start_run(host, :r2, spec)
      assert :ok = RunHost.reap(host, :r2)
    end

    test "a reap of a Run whose fencing_proof hangs after a confirmed claim releases the lease, on Memory and PostgreSQL" do
      for env <- [memory(), postgres()] do
        {host, spec, mode} = proof_host(env, [])
        Agent.update(mode, fn _ -> :hang end)

        wake = Task.async(fn -> RunHost.wake(host, [:held]) end)
        assert_receive {:proof_held, proof_pid}, 5_000
        assert %{phase: :starting, lease: %{generation: g}} = run(host, :held)
        assert g != nil

        assert :ok = RunHost.reap(host, :held)
        assert [held: {:error, :reaped}] = Task.await(wake, 10_000)
        refute Process.alive?(proof_pid)
        assert run(host, :held) == nil
        assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/" <> spec.unit)
        GenServer.stop(host)
      end
    end

    test "a reap of a start that inherited an unconfirmed release keeps trying that release with no other call" do
      test = self()
      {:ok, mode} = Agent.start_link(fn -> :ok end)

      # The lease release of "run/inherited-reap": :hold reports itself and fails on the
      # test's word, :fail fails, :ok goes on.
      hook = fn
        :before_lock, %{key: "run/inherited-reap"} ->
          case Agent.get(mode, & &1) do
            :hold ->
              Agent.update(mode, fn _ -> :fail end)
              send(test, {:releasing, self()})
              receive do: (:fail -> raise("the release fails"))

            :fail ->
              raise("the release fails")

            :ok ->
              :ok
          end

        _, _ ->
          :ok
      end

      env = postgres(lease: [test_hook: hook])
      {specs_fun, specs} = held_specs(test, [:inherited])
      {host, _} = host(env, max_runs: 1, spec: specs_fun)
      spec = spec("inherited-reap", stub([]))
      assert :ok = RunHost.start_run(host, :inherited, spec)

      # The first reap's release waits; a wake defers behind it, then the release fails:
      # the wake's tenure takes the old lease's release over, and its spec callback hangs.
      Agent.update(mode, fn _ -> :hold end)
      reap = Task.async(fn -> RunHost.reap(host, :inherited) end)
      assert_receive {:releasing, releaser}, 5_000
      wake = Task.async(fn -> RunHost.wake(host, [:inherited]) end)
      eventually(fn -> length(run(host, :inherited).deferred) == 1 end)
      send(releaser, :fail)
      assert {:error, :release_unconfirmed} = Task.await(reap)
      assert_receive {:spec_held, :inherited, _callback}, 5_000
      assert %{phase: :starting, obligation: "run/inherited-reap"} = run(host, :inherited)

      # A reap of that start: its release fails too, the reap says so and the start's
      # caller gets reaped.
      assert {:error, :release_unconfirmed} = RunHost.reap(host, :inherited)
      assert [inherited: {:error, :reaped}] = Task.await(wake, 10_000)

      # Once the store recovers, the release is tried again with no other call: the
      # reservation is freed and the key released.
      Agent.update(mode, fn _ -> :ok end)
      eventually(fn -> run(host, :inherited) == nil end)
      assert {:ok, %{status: :free}} = Lease.status(env.lease, "run/inherited-reap")
      other = spec("other-after", stub([]))
      remember(specs, :other, other)
      assert :ok = RunHost.start_run(host, :other, other)
      assert :ok = RunHost.reap(host, :other)
    end

    test "a conditional reap of a starting Run: another incarnation changes nothing, its own ends the start" do
      env = memory()
      test = self()
      {specs_fun, _specs} = held_specs(test, [:r1])
      {host, _} = host(env, spec: specs_fun)

      wake = Task.async(fn -> RunHost.wake(host, [:r1]) end)
      assert_receive {:spec_held, :r1, callback}, 5_000
      %{incarnation: incarnation} = run(host, :r1)

      assert {:error, :not_running} = RunHost.reap(host, :r1, make_ref())
      assert %{phase: :starting} = run(host, :r1)
      assert Process.alive?(callback)

      assert :ok = RunHost.reap(host, :r1, incarnation)
      assert [r1: {:error, :reaped}] = Task.await(wake, 10_000)
      refute Process.alive?(callback)
      assert run(host, :r1) == nil
    end
  end

  describe "held_local_outcome" do
    test "a local_work outcome that reaches the worker before its route is verified is held and given once the Run is live" do
      env = memory()
      test = self()
      {host, specs} = host(env, notify() ++ [fencing_proof: fn _ -> :fenced end])
      base = spec("held-local", stub([]))
      armed = start_supervised!({Agent, fn -> false end}, id: make_ref())

      local_binding = %{
        id: "local",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn _ -> %{estimate: 1, unit: "tokens", deadline_ms: clock() + 600_000} end,
        work: fn
          %{"id" => "lw1"} ->
            {Pattern, :blocked, [test]}

          # Called by the engine while it dispatches "lw2" in its start: the next Store
          # read fails once, which is the worker's first route read.
          %{"id" => "lw2"} = action ->
            unless Agent.get_and_update(armed, &{&1, true}),
              do: :ok = Memory.fault(env.store, :read, :unavailable)

            {Pattern, :after_fault, [env.store, test, action["payload"]]}
        end
      }

      spec =
        base
        |> Map.put(:pattern, {Pattern, :step, %{}})
        |> Map.put(:bindings, Map.put(base.bindings, "local_work", local_binding))

      remember(specs, :held_local, spec)
      assert :ok = RunHost.start_run(host, :held_local, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :held_local, "start", start_input(), verified(spec))

      assert_receive {:lw1_started, _}, 5_000
      assert :ok = RunHost.reap(host, :held_local)

      # The wake records the loss of "lw1"; the pattern asks for "lw2", which the engine
      # dispatches in its start; its outcome comes while the route is read again.
      assert [held_local: :woken] = RunHost.wake(host, [:held_local])
      assert_receive {:lw2_done, _}, 5_000
      refute Map.has_key?(Memory.inspect_state(env.store).faults, :read)

      assert_receive {:terminal, :held_local, :completed}, 5_000

      assert {:ok, %{action_id: "lw2", payload: %{"computed" => "lw2"}}} =
               RunHost.result(host, :held_local, scope(spec), limits())

      assert :ok = RunHost.reap(host, :held_local)
    end
  end

  test "start_deadline_ends_a_held_replay" do
    {host, spec} = seed_pending_input(1_000)
    {start, unit} = start_held_replay(host, spec)

    try do
      writer = replay_writer(unit)
      assert %{phase: :starting, token: token} = run(host, :held)
      deadline = ManualTime.now() + 1_000
      assert {deadline, {:start_deadline, :held, token}} in ManualTime.pending(host)
      ManualTime.advance_to(deadline)

      assert {:error, :start_timeout} = held_answer(start, :start_deadline)
      assert_replay_ended(host, unit, writer)
      retry_replay(host, spec, unit)
    after
      send(unit, :release_replay)
    end
  end

  test "reap_ends_a_held_replay" do
    {host, spec} = seed_pending_input(60_000)
    {start, unit} = start_held_replay(host, spec)

    try do
      writer = replay_writer(unit)
      assert %{phase: :starting} = run(host, :held)

      reap = timed_replay_call(fn -> RunHost.reap(host, :held) end)
      assert :ok = held_answer(reap, :reap_start)
      assert {:error, :reaped} = held_answer(start, :reaped_start)
      assert_replay_ended(host, unit, writer)
      retry_replay(host, spec, unit)
    after
      send(unit, :release_replay)
    end
  end

  test "other_runs_go_on_during_a_held_replay" do
    {host, spec} = seed_pending_input(60_000)
    {start, unit} = start_held_replay(host, spec)

    try do
      assert %{phase: :starting} = run(host, :held)
      other_spec = spec("other-replay", stub([]))
      other_start = timed_replay_call(fn -> RunHost.start_run(host, :other, other_spec) end)
      assert :ok = held_answer(other_start, :other_start)

      other_reap = timed_replay_call(fn -> RunHost.reap(host, :other) end)
      assert :ok = held_answer(other_reap, :other_reap)
      assert run(host, :other) == nil
      assert Process.alive?(unit)
      assert Task.yield(start, 0) == nil

      send(unit, :release_replay)
      assert :ok = held_answer(start, :released_start)
      assert :ok = RunHost.reap(host, :held)
    after
      send(unit, :release_replay)
    end
  end

  # A live Run journals the input, then a reap stops its Unit during the step.
  # The next start must replay the input that never got a result.
  defp seed_pending_input(start_timeout_ms) do
    env = memory()
    Process.register(self(), HeldReplay)
    start_supervised!({ManualTime, 1_000_000})

    {host, _} =
      host(env,
        node_time: ManualTime,
        start_timeout_ms: start_timeout_ms,
        fencing_proof: fn _ -> :fenced end
      )

    spec = spec("held-replay", stub([]), pattern: {HeldReplay, :step, nil})
    assert :ok = RunHost.start_run(host, :held, spec)

    input =
      Task.async(fn ->
        RunHost.input(host, :held, "held-input", start_input(), verified(spec))
      end)

    assert_receive {:held_replay, unit}, 30_000

    try do
      writer = replay_writer(unit)
      assert :ok = Task.await(Task.async(fn -> RunHost.reap(host, :held) end), 30_000)
      assert_replay_ended(host, unit, writer)
      _ = Task.shutdown(input, :brutal_kill)
    after
      send(unit, :release_replay)
    end

    assert %{kind: "input", payload: payload} = List.last(rows(env, "unit/" <> spec.unit))
    assert {1, {"held-input", %{kind: :protocol}}} = :erlang.binary_to_term(payload)
    {host, spec}
  end

  defp start_held_replay(host, spec) do
    start = timed_replay_call(fn -> RunHost.start_run(host, :held, spec) end)
    assert_receive {:held_replay, unit}, 30_000
    {start, unit}
  end

  defp retry_replay(host, spec, stopped) do
    {start, unit} = start_held_replay(host, spec)
    send(unit, :release_replay)
    refute unit == stopped
    assert :ok = held_answer(start, :retry_start)
    assert :ok = RunHost.reap(host, :held)
  end

  defp replay_writer(unit) do
    assert {:links, links} = Process.info(unit, :links)

    assert [writer] =
             for(
               pid <- links,
               is_pid(pid),
               {:dictionary, dictionary} = Process.info(pid, :dictionary),
               dictionary[:"$initial_call"] == {Elzoo.DurableLog.Writer, :init, 1},
               do: pid
             )

    writer
  end

  defp assert_replay_ended(host, unit, writer) do
    assert {:error, :not_running} = RunHost.status(host, :held)
    assert run(host, :held) == nil
    refute Process.alive?(unit)
    refute Process.alive?(writer)
  end

  defp timed_replay_call(call) do
    Task.async(fn ->
      started = System.monotonic_time(:millisecond)
      result = call.()
      {result, System.monotonic_time(:millisecond) - started}
    end)
  end

  defp held_answer(task, tag) do
    assert {:ok, {result, elapsed}} = Task.yield(task, 30_000),
           "#{tag} did not answer while waiting for its result"

    IO.puts("ELZ-518 #{tag}: #{elapsed} ms")
    result
  end

  # A spec callback that answers from `specs`, except for the refs in `held`: for those it
  # reports its own process and never returns.
  defp held_specs(test, held) do
    specs = specs()

    fun = fn ref ->
      if ref in held do
        send(test, {:spec_held, ref, self()})
        receive do: (:never -> {:error, :never})
      else
        case Agent.get(specs, &Map.fetch(&1, ref)) do
          {:ok, spec} -> {:ok, spec}
          :error -> {:error, :unknown_run}
        end
      end
    end

    {fun, specs}
  end

  # A host whose Run :held exists (started, then reaped), with a fencing_proof that
  # proves (`:ok`) or reports its process and never returns (`:hang`).
  defp proof_host(env, opts) do
    test = self()
    mode = start_supervised!({Agent, fn -> :ok end}, id: make_ref())

    proof = fn _ref ->
      case Agent.get(mode, & &1) do
        :hang ->
          send(test, {:proof_held, self()})
          receive do: (:never -> :fenced)

        :ok ->
          :fenced
      end
    end

    {host, specs} = host(env, [fencing_proof: proof] ++ opts)
    spec = spec("held-#{env.kind}-#{System.unique_integer([:positive])}", stub([]))
    remember(specs, :held, spec)
    assert :ok = RunHost.start_run(host, :held, spec)
    assert :ok = RunHost.reap(host, :held)
    {host, spec, mode}
  end
end
