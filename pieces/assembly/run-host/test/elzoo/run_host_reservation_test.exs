# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_host_test_helper.exs", __DIR__)

defmodule Elzoo.RunHostReservationTest do
  # reservation/2: a read-only snapshot that tells a Run the host does not hold from one
  # that it holds and that is not live. Every wait below is on a message that the held
  # step itself sends, or on a condition of the host's state; none is for a fixed time.
  use ExUnit.Case, async: false
  import Elzoo.RunHost.TestHelper
  alias Elzoo.RunHost

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  # A lease whose step `held` (a hook phase) reports its process and waits for `:go`,
  # while the mode cell says so.
  defp held_lease(test) do
    mode = start_supervised!({Agent, fn -> nil end}, id: make_ref())

    hook = fn phase, %{key: key} ->
      if Agent.get(mode, & &1) == phase do
        send(test, {:lease_held, phase, key, self()})
        receive do: (:go -> :ok)
      else
        :ok
      end
    end

    {memory(lease: [test_hook: hook]), mode}
  end

  describe "reservation_phases" do
    test "no entry is :none for any term, also after a start refused for capacity, and the call changes nothing" do
      {host, _} = host(memory(), max_runs: 1)
      before = state(host)

      for ref <- [:absent, "absent", {:a, 1}, nil, 1.5, [], %{}] do
        assert RunHost.reservation(host, ref) == :none
      end

      assert state(host) == before

      spec = spec("only", stub([]))
      assert :ok = RunHost.start_run(host, :only, spec)
      assert {:error, :capacity} = RunHost.start_run(host, :refused, spec("refused", stub([])))
      assert RunHost.reservation(host, :refused) == :none
      assert RunHost.reservation(host, :only) == {:ok, :live}

      # A start refused because the Run is reserved leaves that reservation as it is.
      assert {:error, :running} = RunHost.start_run(host, :only, spec)
      assert RunHost.reservation(host, :only) == {:ok, :live}
      assert :ok = RunHost.reap(host, :only)
      assert RunHost.reservation(host, :only) == :none
    end

    test "the start race: a second caller reads :starting while start_run/3 has not returned, then :live" do
      test = self()
      {env, mode} = held_lease(test)
      {host, _} = host(env)
      spec = spec("race", stub([]))

      Agent.update(mode, fn _ -> :after_clock end)
      start = Task.async(fn -> RunHost.start_run(host, :race, spec) end)
      assert_receive {:lease_held, :after_clock, "run/race", claim}, 5_000

      # The start's caller has no answer yet. What the reads answered before is unchanged.
      assert Task.yield(start, 0) == nil
      assert RunHost.status(host, :race) == {:error, :not_running}
      assert RunHost.status(host, :race, :with_incarnation) == {:error, :not_running}

      second = Task.async(fn -> RunHost.reservation(host, :race) end)
      assert Task.await(second) == {:ok, :starting}
      assert RunHost.reservation(host, :other) == :none

      Agent.update(mode, fn _ -> nil end)
      send(claim, :go)
      assert :ok = Task.await(start, 30_000)
      assert RunHost.reservation(host, :race) == {:ok, :live}
      assert {:ok, %{phase: :active}} = RunHost.status(host, :race)
      assert :ok = RunHost.reap(host, :race)
      assert RunHost.reservation(host, :race) == :none
    end

    test "a start made by wake/2 reads :starting from its reservation on, and :none once it is reaped" do
      test = self()

      spec_callback = fn ref ->
        send(test, {:spec_held, ref, self()})
        receive do: (:never -> {:error, :never})
      end

      {host, _} = host(memory(), spec: spec_callback)

      wake = Task.async(fn -> RunHost.wake(host, [:woken]) end)
      assert_receive {:spec_held, :woken, callback}, 5_000
      assert Task.yield(wake, 0) == nil
      assert RunHost.reservation(host, :woken) == {:ok, :starting}
      assert RunHost.status(host, :woken) == {:error, :not_running}

      assert :ok = RunHost.reap(host, :woken)
      assert [woken: {:error, :reaped}] = Task.await(wake, 10_000)
      refute Process.alive?(callback)
      assert RunHost.reservation(host, :woken) == :none
    end

    test "a wake/2 start that goes live reads :live, as one made by start_run/3" do
      env = memory()
      {host, specs} = host(env, fencing_proof: fn _ -> :fenced end)
      spec = spec("again", stub([]))
      remember(specs, :again, spec)

      assert :ok = RunHost.start_run(host, :again, spec)
      assert :ok = RunHost.reap(host, :again)
      assert RunHost.reservation(host, :again) == :none

      assert [again: :woken] = RunHost.wake(host, [:again])
      assert RunHost.reservation(host, :again) == {:ok, :live}
      assert :ok = RunHost.reap(host, :again)
    end

    test "a reap whose lease release is held reads :stopping, a start behind it too, then :starting" do
      test = self()
      {env, mode} = held_lease(test)
      {host, _} = host(env, fencing_proof: fn _ -> :fenced end)
      spec = spec("stop", stub([]))

      assert :ok = RunHost.start_run(host, :stop, spec)
      assert RunHost.reservation(host, :stop) == {:ok, :live}

      Agent.update(mode, fn _ -> :before_write end)
      reap = Task.async(fn -> RunHost.reap(host, :stop) end)
      assert_receive {:lease_held, :before_write, "run/stop", release}, 10_000
      assert %{phase: :releasing, busy: true} = run(host, :stop)
      assert RunHost.reservation(host, :stop) == {:ok, :stopping}
      assert RunHost.status(host, :stop) == {:error, :not_running}

      # A start that waits behind the teardown does not change the answer.
      Agent.update(mode, fn _ -> :after_clock end)
      next = Task.async(fn -> RunHost.start_run(host, :stop, spec) end)
      eventually(fn -> match?(%{deferred: [_]}, run(host, :stop)) end)
      assert RunHost.reservation(host, :stop) == {:ok, :stopping}

      send(release, :go)
      assert :ok = Task.await(reap, 30_000)
      assert_receive {:lease_held, :after_clock, "run/stop", claim}, 10_000
      assert RunHost.reservation(host, :stop) == {:ok, :starting}

      Agent.update(mode, fn _ -> nil end)
      send(claim, :go)
      assert :ok = Task.await(next, 30_000)
      assert RunHost.reservation(host, :stop) == {:ok, :live}
      assert :ok = RunHost.reap(host, :stop)
      assert RunHost.reservation(host, :stop) == :none
    end

    test "each phase of the reservation table has its answer, in one host turn and with no change of state" do
      answers = %{
        starting: {:ok, :starting},
        live: {:ok, :live},
        tearing_down: {:ok, :stopping},
        awaiting: {:ok, :stopping},
        releasing: {:ok, :stopping}
      }

      for {phase, answer} <- answers do
        s = %{runs: %{run: %{phase: phase, pids: %{}, incarnation: make_ref()}}}

        assert RunHost.handle_call({:reservation, :run}, {self(), make_ref()}, s) ==
                 {:reply, answer, s}

        assert RunHost.handle_call({:reservation, :none}, {self(), make_ref()}, s) ==
                 {:reply, :none, s}

        # The reads that existed before answer :not_running for all but :live with an engine.
        assert {:reply, {:error, :not_running}, ^s} =
                 RunHost.handle_call({:engine, :run}, {self(), make_ref()}, s)
      end
    end
  end
end
