# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.BoundedCall do
  @moduledoc """
  Run one function in another process under a time bound, never linked to the
  caller, so the caller gets one result and keeps no trace of the call.

  `run(fun, timeout_ms)` runs `fun` in a plain process. `run(fun, timeout_ms,
  supervisor: sup)` runs it as a child of the `Task.Supervisor` `sup`, whose
  slot is free again when `run` returns. `run(fun, timeout_ms, supervisor:
  :owner)` does the same under the head of the caller's `$ancestors` when that
  is a live local `Task.Supervisor`, and runs the plain variant otherwise or
  when that start is refused. The result is `{:ok, value}`,
  `{:error, :crashed}`, `{:error, :timeout}` or, with `supervisor: sup` only,
  `{:error, :not_started}`. See the Piece README for the properties P1 to P9.

  Mechanism: the caller starts a guard with `spawn_monitor/1`, waits for its
  report or its `:DOWN`, and at the bound sends it a stop; every wait of the
  caller ends by its second bound, `timeout_ms` plus 5,000 ms. The guard traps
  exits, monitors the caller and holds the deadline itself. Under `sup` a
  helper linked to the guard resolves and checks `sup` and makes the start
  call. The work process links to the guard as its first act, monitors it and
  identifies itself; the guard takes it as the work only then, monitors it and
  sends the go; the work runs `fun` and answers with its exit reason. The
  guard reports an answer as soon as the work has ended, ends a work it stops
  through `sup`'s `terminate_child/2` (no supervisor report), releases the
  slot, and ends; the caller returns after the guard's `:DOWN`. See the README.
  """

  @max_timeout 4_294_967_295
  # The caller's second bound: every wait of the caller ends by the deadline
  # plus @grace_ms, whatever the guard, the work or the supervisor does. The
  # last @kill_ms of it are kept for killing the work and the guard and seeing
  # them end.
  @grace_ms 5_000
  @kill_ms 1_000
  # How long a supervised work is given to end through its supervisor's
  # terminate_child/2 before it is killed directly.
  @stop_ms 500
  @task_supervisor {:supervisor, Task.Supervisor, 1}

  @doc """
  Runs `fun` under `timeout_ms` (0..4,294,967,295) and returns its result. The
  only option is `supervisor:`, a `Task.Supervisor` pid or name, or `:owner`;
  anything else raises `ArgumentError` before any process starts.
  """
  def run(fun, timeout_ms, opts \\ [])
      when is_function(fun, 0) and is_integer(timeout_ms) and timeout_ms >= 0 and
             timeout_ms <= @max_timeout do
    mode = mode(opts)
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    case mode do
      :owner -> owner(fun, deadline)
      mode -> call(fun, deadline, mode)
    end
  end

  # The one place that decides who owns the work's process: every GenServer
  # name form of a Task.Supervisor (pid, atom, {:global, _}, {:via, _, _},
  # {name, node}) is accepted, and :owner.
  defp mode([]), do: :plain
  defp mode(supervisor: :owner), do: :owner
  defp mode(supervisor: sup) when is_pid(sup) or is_atom(sup), do: {:supervised, sup}
  defp mode(supervisor: {:global, _} = sup), do: {:supervised, sup}
  defp mode(supervisor: {:via, mod, _} = sup) when is_atom(mod), do: {:supervised, sup}

  defp mode(supervisor: {name, node} = sup) when is_atom(name) and is_atom(node),
    do: {:supervised, sup}

  defp mode(opts) do
    raise ArgumentError,
          "the only option is supervisor: a Task.Supervisor pid or name, or :owner, got: " <>
            inspect(opts, limit: 5)
  end

  # :owner never gives :not_started: a head that is not a live local
  # Task.Supervisor, or a start that it refuses, leads to the plain variant with
  # the time that is left.
  defp owner(fun, deadline) do
    case owner_supervisor(Process.get(:"$ancestors")) do
      {:ok, sup} ->
        case call(fun, deadline, {:supervised, sup}) do
          {:error, :not_started} -> call(fun, deadline, :plain)
          result -> result
        end

      :plain ->
        call(fun, deadline, :plain)
    end
  end

  defp owner_supervisor([head | _]) when is_pid(head) do
    if task_supervisor?(head), do: {:ok, head}, else: :plain
  end

  defp owner_supervisor(_ancestors), do: :plain

  # Read, never called: only a live local Task.Supervisor has this
  # $initial_call. A remote pid raises here and counts as not one.
  defp task_supervisor?(pid) do
    match?(
      {_, @task_supervisor},
      :erlang.process_info(pid, {:dictionary, :"$initial_call"})
    )
  catch
    _, _ -> false
  end

  defp call(fun, deadline, mode) do
    caller = self()
    # `tag` is the work's (its go, its identification, its exit reason) and is
    # in the start function a supervisor receives; `ctag` is the caller's and
    # the guard's own, so no one else can forge a report to the caller.
    tag = make_ref()
    ctag = make_ref()

    callers =
      case Process.get(:"$callers") do
        list when is_list(list) -> [caller | list]
        _ -> [caller]
      end

    {guard, monitor} =
      spawn_monitor(fn -> guard(caller, tag, ctag, fun, mode, callers, deadline) end)

    result = starting(guard, monitor, ctag, deadline)
    flush(tag)
    result
  end

  # Before the guard reports a started work process. `last` is the caller's
  # second bound.
  defp starting(guard, monitor, ctag, deadline),
    do: starting(guard, monitor, ctag, deadline, deadline + @grace_ms, nil)

  # `helper` is the guard's start helper while the start is pending: it may run
  # a {:via, _, _} lookup that traps exits, so the caller ends it if the guard
  # dies.
  defp starting(guard, monitor, ctag, deadline, last, helper) do
    receive do
      {^ctag, :helper, pid} ->
        starting(guard, monitor, ctag, deadline, last, {:helper, pid})

      {^ctag, :started, work, owner} ->
        running(guard, monitor, ctag, {work, owner}, deadline, last)

      {^ctag, :result, result} ->
        down(guard, monitor, ctag, result, last)

      {:DOWN, ^monitor, :process, ^guard, _} ->
        guard_died(ctag, helper, last)
    after
      remaining(deadline) -> at_bound(guard, monitor, ctag, helper, last)
    end
  end

  @doc false
  # The caller's step when its bound passes, before or after the guard reported
  # a start: it sends the guard a stop and waits for the guard's report or its
  # :DOWN. The guard holds the deadline too and never blocks on a start (a
  # helper makes the start call), so it answers: it ends a pending start, or a
  # work it has started, and reports only once that work has ended; a report
  # it sent before it read the stop is the result (P4). A guard that dies
  # without reporting gives :crashed, and the caller ends the work it was told
  # of. Public only so that this decision can be tested with a loaded mailbox;
  # called at the bound, its second bound is @grace_ms from now.
  def at_bound(guard, monitor, ctag, work \\ nil) do
    at_bound(guard, monitor, ctag, work, System.monotonic_time(:millisecond) + @grace_ms)
  end

  defp at_bound(guard, monitor, ctag, work, last) do
    send(guard, {ctag, :stop})
    stopped(guard, monitor, ctag, work, last)
  end

  defp stopped(guard, monitor, ctag, work, last) do
    receive do
      {^ctag, :helper, pid} ->
        stopped(guard, monitor, ctag, {:helper, pid}, last)

      {^ctag, :started, pid, owner} ->
        stopped(guard, monitor, ctag, {pid, owner}, last)

      {^ctag, :result, result} ->
        down(guard, monitor, ctag, result, last)

      {:DOWN, ^monitor, :process, ^guard, _} ->
        guard_died(ctag, work, last)
    after
      remaining(last - @kill_ms) ->
        # The guard neither reported nor ended: kill the work it reported and
        # see it end first, so that the work has ended before anything can see
        # the guard gone; then kill the guard. No release is awaited.
        case work do
          {:helper, pid} -> kill_and_wait(pid, last)
          {pid, _owner} -> kill_and_wait(pid, last)
          nil -> :ok
        end

        kill_guard(guard, monitor, last)
        flush(ctag)
        {:error, :timeout}
    end
  end

  # After the guard reported the work process.
  defp running(guard, monitor, ctag, work, deadline, last) do
    receive do
      {^ctag, :result, result} ->
        down(guard, monitor, ctag, result, last)

      {:DOWN, ^monitor, :process, ^guard, _} ->
        guard_died(ctag, work, last)
    after
      remaining(deadline) -> at_bound(guard, monitor, ctag, work, last)
    end
  end

  # The guard died without reporting. The caller ends the work the guard had
  # reported (a work whose fun traps exits ignores the link's signal) and frees
  # its slot, within its second bound. A work never reported to the caller
  # never had its go and ends through its own link to, or monitor of, the
  # guard.
  defp guard_died(ctag, nil, _last) do
    flush(ctag)
    {:error, :crashed}
  end

  defp guard_died(ctag, {:helper, helper}, last) do
    kill_and_wait(helper, last)
    flush(ctag)
    {:error, :crashed}
  end

  defp guard_died(ctag, {work, owner}, last) do
    # The supervisor is asked to end its own child (no supervisor report); a
    # kill follows if the work has not ended @stop_ms later, and the release is
    # awaited only up to the second bound.
    {ender, ender_ref} = spawn_monitor(fn -> release(work, owner) end)
    ref = Process.monitor(work)

    receive do
      {:DOWN, ^ref, :process, ^work, _} -> :ok
    after
      min(@stop_ms, remaining(last - @kill_ms)) ->
        Process.exit(work, :kill)

        receive do
          {:DOWN, ^ref, :process, ^work, _} -> :ok
        after
          remaining(last) -> Process.demonitor(ref, [:flush])
        end
    end

    await_or_kill(ender, ender_ref, last)
    flush(ctag)
    {:error, :crashed}
  end

  # Waits for a monitored helper's end up to `until`; then kills it and waits
  # for that, also only up to `until`.
  defp await_or_kill(pid, ref, until) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      remaining(until) ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> :ok
        after
          remaining(until) -> Process.demonitor(ref, [:flush])
        end
    end
  end

  # The guard reports as soon as the work has ended, then releases the slot
  # and ends; the caller returns after the guard's :DOWN, so the slot is free
  # at return. Past the second bound the result is returned without the
  # release confirmed.
  defp down(guard, monitor, ctag, result, last) do
    receive do
      {:DOWN, ^monitor, :process, ^guard, _} -> :ok
    after
      remaining(last - @kill_ms) -> kill_guard(guard, monitor, last)
    end

    flush(ctag)
    result
  end

  defp kill_guard(guard, monitor, last) do
    Process.exit(guard, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^guard, _} -> :ok
    after
      remaining(last) -> Process.demonitor(monitor, [:flush])
    end
  end

  # Kills a work process and waits for its end up to the second bound; a work
  # inside a long native call ends only when that call returns (a Limit).
  defp kill_and_wait(work, last) do
    ref = Process.monitor(work)
    Process.exit(work, :kill)

    receive do
      {:DOWN, ^ref, :process, ^work, _} -> :ok
    after
      remaining(last) -> Process.demonitor(ref, [:flush])
    end
  end

  # Milliseconds left until `instant`, at least 0 and at most the largest
  # receive timeout (the second bound of the largest timeout_ms lies past it).
  defp remaining(instant),
    do: min(max(instant - System.monotonic_time(:millisecond), 0), @max_timeout)

  # Drops every message of the attempt, of any shape, that carries its tag.
  defp flush(tag) do
    receive do
      message when is_tuple(message) and tuple_size(message) > 0 and elem(message, 0) == tag ->
        flush(tag)
    after
      0 -> :ok
    end
  end

  ## The guard

  defp guard(caller, tag, ctag, fun, mode, callers, deadline) do
    Process.flag(:trap_exit, true)
    caller_ref = Process.monitor(caller)
    guard = self()
    body = fn -> work(guard, tag, fun, callers) end
    # The guard's own cleanup bound, inside the caller's second bound: no wait
    # on the supervisor holds the guard past it.
    glast = deadline + @grace_ms - 2 * @kill_ms

    case start(body, mode, caller, ctag, caller_ref, deadline) do
      {:ok, work, owner} ->
        case identify(work, owner, tag, ctag, caller_ref, deadline) do
          {:identified, ref} ->
            commit(caller, caller_ref, tag, ctag, {work, ref}, owner, deadline, glast)

          :caller_down ->
            exit(:shutdown)

          :timeout ->
            end_uncommitted(owner, glast)
            send(caller, {ctag, :result, {:error, :timeout}})
            exit(:shutdown)

          :not_identified ->
            # Not this call's work: never signalled. A child of this call that
            # has linked to the guard is ended, and its slot freed.
            end_uncommitted(owner, glast)
            send(caller, {ctag, :result, {:error, :not_started}})
            exit(:shutdown)
        end

      {:not_started, owner} ->
        end_uncommitted(owner, glast)
        send(caller, {ctag, :result, {:error, :not_started}})
        # Not :normal, so that a child that links during the scan also ends
        # through its link; its P8b monitor of the guard ends it as well.
        exit(:shutdown)

      {:ended, result, helper} ->
        # The caller died, or the bound passed, while the start was pending.
        # Report and end now. The helper is killed, which a lookup that traps
        # exits cannot stop, and seen to end; a start the supervisor performs
        # later finds the guard gone (P8).
        Process.exit(helper, :kill)
        receive do: ({:EXIT, ^helper, _} -> :ok)
        if result, do: send(caller, {ctag, :result, result})
        exit(:shutdown)
    end
  end

  # A start_child that exited, or answered with anything but {:ok, pid}, may
  # still have started a work process. One that has linked to the guard waits
  # for a go that is never sent: end it, and free its slot, before the report.
  # One that links later ends on the guard's :DOWN. The guard's only links are
  # work processes.
  defp end_uncommitted(owner, glast) do
    {:links, works} = Process.info(self(), :links)
    Enum.each(works, &end_uncommitted(&1, owner, glast))
  end

  # A work that never had its go runs only this module's code and does not
  # trap exits: a :shutdown signal ends it at once, which a supervisor does not
  # report. The slot is then released through the supervisor, within glast.
  defp end_uncommitted(pid, owner, glast) do
    ref = Process.monitor(pid)
    Process.exit(pid, :shutdown)
    receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
    finish_release(start_release(pid, owner), glast)
  end

  # Under a supervisor the start reply alone does not name the work: the work's
  # first act links to the guard and then sends it {tag, :work, self()}. The
  # guard takes a pid as its work only if that message names it and the pid is
  # linked to the guard. It watches the replied pid with a monitor meanwhile,
  # which sends nothing to it, so a work that ends before it identifies itself
  # ends the wait at once. This protects against a reply that names another
  # process by mistake; it does not make a hostile supervisor, which receives
  # the start function, safe (a trusted supervisor is an Assumption).
  # A spawn_link/1 pid is the guard's own work.
  defp identify(work, :plain, _tag, _ctag, _caller_ref, _deadline),
    do: {:identified, Process.monitor(work)}

  defp identify(work, {:supervised, _}, tag, ctag, caller_ref, deadline) do
    ref = Process.monitor(work)

    receive do
      {^tag, :work, ^work} ->
        if linked?(work), do: {:identified, ref}, else: unwatch(ref)

      {^tag, :work, _other} ->
        unwatch(ref)

      {:DOWN, ^ref, :process, _, _} ->
        :not_identified

      {^ctag, :stop} ->
        Process.demonitor(ref, [:flush])
        :timeout

      {:DOWN, ^caller_ref, :process, _, _} ->
        Process.demonitor(ref, [:flush])
        :caller_down
    after
      remaining(deadline) ->
        Process.demonitor(ref, [:flush])
        :timeout
    end
  end

  defp unwatch(ref) do
    Process.demonitor(ref, [:flush])
    :not_identified
  end

  defp linked?(pid) do
    {:links, links} = Process.info(self(), :links)
    pid in links
  end

  # The identified work: the guard's monitor of it, taken before the go, sees
  # its end and answer as a :DOWN even if the work removes its links.
  defp commit(caller, caller_ref, tag, ctag, work, owner, deadline, glast) do
    receive do
      {:DOWN, ^caller_ref, :process, _, _} ->
        # The caller died during the start: the work never gets its go.
        end_work(work, owner, glast)

      {^ctag, :stop} ->
        # The bound passed during the start: end the work before the report.
        _ = end_work(work, owner, glast)
        send(caller, {ctag, :result, {:error, :timeout}})
    after
      0 ->
        if remaining(deadline) == 0 do
          # The bound passed during the start: no go after the deadline.
          _ = end_work(work, owner, glast)
          send(caller, {ctag, :result, {:error, :timeout}})
        else
          send(caller, {ctag, :started, elem(work, 0), owner})
          send(elem(work, 0), {tag, :go})
          supervise(caller, caller_ref, tag, ctag, work, owner, deadline, glast)
        end
    end
  end

  defp start(body, :plain, _caller, _ctag, _caller_ref, _deadline),
    do: {:ok, spawn_link(body), :plain}

  # The lookup and the start call can block (a {:via, _, _} module, a busy or
  # silent supervisor), so a helper linked to the guard makes them, and the
  # guard stays free to see the caller's :DOWN, a stop and its own deadline.
  defp start(body, {:supervised, sup}, caller, ctag, caller_ref, deadline) do
    guard = self()

    helper =
      spawn_link(fn -> send(guard, {ctag, :start, resolve_and_start(sup, body, guard, ctag)}) end)

    # The caller kills the helper if the guard dies while it runs.
    send(caller, {ctag, :helper, helper})
    await_start(helper, ctag, caller_ref, deadline, :plain)
  end

  # `owner` is the supervisor the helper resolved, once it has said so: a
  # helper that dies after that leaves a start whose child is released there.
  defp await_start(helper, ctag, caller_ref, deadline, owner) do
    receive do
      {^ctag, :resolved, resolved} ->
        await_start(helper, ctag, caller_ref, deadline, resolved)

      {^ctag, :start, answer} ->
        # The helper ends right after its answer; afterwards the guard's only
        # links are work processes (end_uncommitted/2 relies on it).
        receive do: ({:EXIT, ^helper, _} -> :ok)
        answer

      {:EXIT, ^helper, _} ->
        # The helper died without an answer: the start did not commit. A
        # child it may have started is found through its link to the guard.
        {:not_started, owner}

      {^ctag, :stop} ->
        {:ended, {:error, :timeout}, helper}

      {:DOWN, ^caller_ref, :process, _, _} ->
        {:ended, nil, helper}
    after
      remaining(deadline) -> {:ended, {:error, :timeout}, helper}
    end
  end

  defp resolve_and_start(sup, body, guard, ctag) do
    case resolve(sup) do
      {:ok, target} ->
        owner = {:supervised, target}
        send(guard, {ctag, :resolved, owner})

        case start_child(target, body) do
          {:ok, work} -> {:ok, work, owner}
          :not_started -> {:not_started, owner}
        end

      :not_started ->
        {:not_started, :plain}
    end
  end

  # Check, then call: a name is resolved once, a local pid must be a live
  # Task.Supervisor (read, not called), and start_child goes to that pid. A
  # remote pid, or {name, node} for another node, is used as given.
  defp resolve(sup) do
    case GenServer.whereis(sup) do
      pid when is_pid(pid) and node(pid) == node() ->
        if task_supervisor?(pid), do: {:ok, pid}, else: :not_started

      nil ->
        :not_started

      remote ->
        {:ok, remote}
    end
  catch
    _, _ -> :not_started
  end

  # restart: :temporary overrides a supervisor's deprecated restart: default,
  # and shutdown: :brutal_kill lets the supervisor end the child at once and
  # without a report when this module asks it to.
  defp start_child(target, body) do
    case Task.Supervisor.start_child(target, body, restart: :temporary, shutdown: :brutal_kill) do
      {:ok, work} when is_pid(work) -> {:ok, work}
      _ -> :not_started
    end
  catch
    _, _ -> :not_started
  end

  # Results, stops, the caller's :DOWN and the guard's own deadline are taken
  # in arrival order. The guard reports as soon as the work has ended and then
  # releases the slot.
  defp supervise(caller, caller_ref, tag, ctag, {pid, ref} = work, owner, deadline, glast) do
    receive do
      {:DOWN, ^ref, :process, _, reason} ->
        send(caller, {ctag, :result, decode(reason, tag)})
        finish_release(start_release(pid, owner), glast)

      {^ctag, :stop} ->
        stop_and_report(caller, tag, ctag, work, owner, glast)

      {:DOWN, ^caller_ref, :process, _, _} ->
        end_work(work, owner, glast)
    after
      # The guard's own deadline: a caller that cannot act on time (suspended,
      # descheduled) does not let the work run past the bound.
      remaining(deadline) -> stop_and_report(caller, tag, ctag, work, owner, glast)
    end
  end

  # An answer that reaches the guard behind the stop, because the work ended
  # before it was ended, is still the result: end_work/3 takes a :DOWN already
  # queued first.
  defp stop_and_report(caller, tag, ctag, work, owner, glast) do
    send(caller, {ctag, :result, stopped_outcome(end_work(work, owner, glast), tag)})
  end

  # Ends the work and returns its exit reason. Under a supervisor it asks the
  # supervisor to end its child (terminate_child/2 in a linked helper: the
  # supervisor's own brutal kill, which it does not report) and kills the work
  # directly only if it has not ended @stop_ms later, so a slow supervisor
  # cannot keep the work running; in the plain variant it kills at once. The
  # release is awaited up to the guard's cleanup bound.
  defp end_work({pid, ref}, owner, glast) do
    ender = start_release(pid, owner)
    wait = if ender, do: min(@stop_ms, remaining(glast)), else: 0

    reason =
      receive do
        {:DOWN, ^ref, :process, _, reason} -> reason
      after
        wait ->
          Process.exit(pid, :kill)
          receive do: ({:DOWN, ^ref, :process, _, reason} -> reason)
      end

    finish_release(ender, glast)
    reason
  end

  # terminate_child/2 in a process linked to the guard, so that it neither
  # blocks the guard nor outlives it.
  defp start_release(_pid, :plain), do: nil
  defp start_release(pid, owner), do: spawn_link(fn -> release(pid, owner) end)

  defp finish_release(nil, _glast), do: :ok

  defp finish_release(ender, glast) do
    receive do
      {:EXIT, ^ender, _} -> :ok
    after
      remaining(glast) ->
        Process.exit(ender, :kill)
        receive do: ({:EXIT, ^ender, _} -> :ok)
    end
  end

  # The outcome of a stopped work: its own answer if it ended with one before
  # it was ended, a timeout otherwise.
  defp stopped_outcome({:shutdown, {tag, {:ok, value}}}, tag), do: {:ok, value}
  defp stopped_outcome({:shutdown, {tag, :crashed}}, tag), do: {:error, :crashed}
  defp stopped_outcome(_reason, _tag), do: {:error, :timeout}

  # Under a supervisor the slot is free only once terminate_child/2 returned;
  # {:error, :not_found} means the supervisor already removed the child, and a
  # supervisor that has died counts as having removed it.
  defp release(_work, :plain), do: :ok

  defp release(work, {:supervised, target}) do
    _ = Task.Supervisor.terminate_child(target, work)
    :ok
  catch
    _, _ -> :ok
  end

  defp decode({:shutdown, {tag, {:ok, value}}}, tag), do: {:ok, value}
  defp decode(_reason, _tag), do: {:error, :crashed}

  ## The work process

  @doc false
  # The work process's body. Public only so that its waiting loop can be
  # started in a test against a stand-in guard.
  def work(guard, tag, fun, callers) do
    # First act: link to the guard. A start the supervisor performs after the
    # call has returned finds the guard gone and returns without running fun
    # (an unguarded link to a dead process would raise and be logged).
    case link(guard) do
      :linked ->
        # Single start: fun runs only on the go, which the guard sends after
        # start_child returned {:ok, pid}. The guard's :DOWN, whatever its
        # reason, ends a work process whose start was never committed.
        guard_ref = Process.monitor(guard)
        # Identify this process as the call's work (E-1); the tag is private.
        send(guard, {tag, :work, self()})
        Process.put(:"$callers", callers)

        receive do
          {:DOWN, ^guard_ref, :process, _, _} ->
            :ok

          {^tag, :go} ->
            Process.demonitor(guard_ref, [:flush])

            result =
              try do
                {:ok, fun.()}
              catch
                _, _ -> :crashed
              end

            # The answer is the exit reason: the guard sees it only once this
            # process has ended. {:shutdown, _} is not logged by a Task.
            exit({:shutdown, {tag, result}})
        end

      :gone ->
        :ok
    end
  end

  defp link(guard) do
    Process.link(guard)
    :linked
  catch
    _, _ -> :gone
  end
end
