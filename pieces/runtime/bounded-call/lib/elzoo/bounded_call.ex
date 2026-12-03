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

  Mechanism: the caller starts a guard with `spawn_monitor/1` and waits for its
  report or its `:DOWN`. The guard traps exits, monitors the caller, resolves
  and checks `sup`, and starts the work process linked to itself. The work
  process links to the guard as its first act (a late start under `sup` finds
  the guard gone and runs nothing), monitors it, waits for the guard's go (sent
  only after the start returned `{:ok, pid}`), runs `fun` and answers with its
  exit reason. The guard reports only after the work process has ended and,
  under `sup`, after `Task.Supervisor.terminate_child/2` has returned; the
  caller returns only after the guard's `:DOWN`.
  """

  @max_timeout 4_294_967_295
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
    tag = make_ref()
    callers = [caller | Process.get(:"$callers", [])]

    {guard, monitor} =
      spawn_monitor(fn -> guard(caller, tag, fun, mode, callers, deadline) end)

    starting(guard, monitor, tag, deadline)
  end

  # Before the guard reports a started work process.
  defp starting(guard, monitor, tag, deadline) do
    receive do
      {^tag, :started, work, owner} ->
        running(guard, monitor, tag, {work, owner}, deadline)

      {^tag, :result, result} ->
        down(guard, monitor, result)

      {:DOWN, ^monitor, :process, ^guard, _} ->
        flush(tag)
        {:error, :crashed}
    after
      remaining(deadline) -> at_bound(guard, monitor, tag)
    end
  end

  @doc false
  # The caller's step when its bound passes before the guard reported a start.
  # The guard may still be in the supervisor's start: kill it without waiting
  # for the start (a late start runs nothing), and wait for its :DOWN. The
  # guard's messages sent before it died are in the mailbox by then (one
  # sender, in order, before its :DOWN): a report among them is the result
  # (P4), and a started work it reported without a result is killed too.
  # Public only so that this decision can be tested with a loaded mailbox.
  def at_bound(guard, monitor, tag) do
    Process.exit(guard, :kill)
    receive do: ({:DOWN, ^monitor, :process, ^guard, _} -> :ok)

    result =
      receive do
        {^tag, :started, work, owner} ->
          receive do
            {^tag, :result, result} ->
              result
          after
            0 ->
              end_work(work, owner)
              {:error, :timeout}
          end

        {^tag, :result, result} ->
          result
      after
        0 -> {:error, :timeout}
      end

    flush(tag)
    result
  end

  # After the guard reported the work process.
  defp running(guard, monitor, tag, work, deadline) do
    receive do
      {^tag, :result, result} ->
        down(guard, monitor, result)

      {:DOWN, ^monitor, :process, ^guard, _} ->
        guard_died(tag, work)
    after
      remaining(deadline) ->
        send(guard, {tag, :stop})

        receive do
          {^tag, :result, result} ->
            down(guard, monitor, result)

          {:DOWN, ^monitor, :process, ^guard, _} ->
            guard_died(tag, work)
        end
    end
  end

  # The guard died without reporting after it had reported the work: the
  # caller ends that work itself (a work whose fun traps exits ignores the
  # link's signal) and frees its slot. A work never reported to the caller
  # never had its go and ends through its own monitor of the guard.
  defp guard_died(tag, {work, owner}) do
    end_work(work, owner)
    flush(tag)
    {:error, :crashed}
  end

  defp down(guard, monitor, result) do
    receive do: ({:DOWN, ^monitor, :process, ^guard, _} -> result)
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp flush(tag) do
    receive do
      {^tag, _, _} -> flush(tag)
      {^tag, _, _, _} -> flush(tag)
    after
      0 -> :ok
    end
  end

  # Ends a work process the caller learnt of, when the guard can no longer.
  defp end_work(work, owner) do
    ref = Process.monitor(work)
    Process.exit(work, :kill)
    receive do: ({:DOWN, ^ref, :process, ^work, _} -> :ok)
    release(work, owner)
  end

  ## The guard

  defp guard(caller, tag, fun, mode, callers, deadline) do
    Process.flag(:trap_exit, true)
    caller_ref = Process.monitor(caller)
    guard = self()
    body = fn -> work(guard, tag, fun, callers) end

    case start(body, mode, tag, caller_ref, deadline) do
      {:ok, work, owner} ->
        # The guard's own watch of the work, taken before the go: it sees the
        # work end even when the work ends before its first act (its own link),
        # as a :DOWN with the exit reason, or :noproc when it is already gone.
        work = {work, Process.monitor(work)}

        receive do
          {:DOWN, ^caller_ref, :process, _, _} ->
            # The caller died during the start: the work never gets its go.
            stop_work(work, owner)
        after
          0 ->
            if remaining(deadline) == 0 do
              # The bound passed during the start: no go after the deadline.
              stop_work(work, owner)
              send(caller, {tag, :result, {:error, :timeout}})
            else
              send(caller, {tag, :started, elem(work, 0), owner})
              send(elem(work, 0), {tag, :go})
              supervise(caller, caller_ref, tag, work, owner)
            end
        end

      {:not_started, owner} ->
        end_uncommitted(owner)
        send(caller, {tag, :result, {:error, :not_started}})

      {:ended, result} ->
        # The caller died, or the bound passed, while the start was pending.
        # Report and end now; the exit signal ends the starting helper, and a
        # start the supervisor performs later finds the guard gone (P8).
        if result, do: send(caller, {tag, :result, result})
        exit(:shutdown)
    end
  end

  # A start_child that exited, or answered with anything but {:ok, pid}, may
  # still have started a work process. One that has linked to the guard waits
  # for a go that is never sent: end it, and free its slot, before the report.
  # One that links later ends on the guard's :DOWN. The guard's only links are
  # work processes.
  defp end_uncommitted(owner) do
    {:links, works} = Process.info(self(), :links)
    Enum.each(works, &stop_work({&1, Process.monitor(&1)}, owner))
  end

  defp start(body, :plain, _tag, _caller_ref, _deadline), do: {:ok, spawn_link(body), :plain}

  # The lookup and the start call can block (a {:via, _, _} module, a busy or
  # silent supervisor), so a helper linked to the guard makes them, and the
  # guard stays free to see the caller's :DOWN and its own deadline.
  defp start(body, {:supervised, sup}, tag, caller_ref, deadline) do
    guard = self()
    helper = spawn_link(fn -> send(guard, {tag, :start, resolve_and_start(sup, body)}) end)

    receive do
      {^tag, :start, answer} ->
        # The helper ends right after its answer; afterwards the guard's only
        # links are work processes (end_uncommitted/1 relies on it).
        receive do: ({:EXIT, ^helper, _} -> :ok)
        answer

      {:EXIT, ^helper, _} ->
        # The helper died without an answer: the start did not commit. A
        # child it may have started is found through its link to the guard.
        {:not_started, :plain}

      {:DOWN, ^caller_ref, :process, _, _} ->
        {:ended, nil}
    after
      remaining(deadline) -> {:ended, {:error, :timeout}}
    end
  end

  defp resolve_and_start(sup, body) do
    case resolve(sup) do
      {:ok, target} ->
        owner = {:supervised, target}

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

  defp start_child(target, body) do
    case Task.Supervisor.start_child(target, body) do
      {:ok, work} when is_pid(work) -> {:ok, work}
      _ -> :not_started
    end
  catch
    _, _ -> :not_started
  end

  # Results and stops are taken in arrival order, so an answer that reached
  # the guard before the stop is the result.
  defp supervise(caller, caller_ref, tag, {pid, ref} = work, owner) do
    receive do
      {:DOWN, ^ref, :process, _, reason} ->
        release(pid, owner)
        send(caller, {tag, :result, decode(reason, tag)})

      {^tag, :stop} ->
        stop_work(work, owner)
        send(caller, {tag, :result, {:error, :timeout}})

      {:DOWN, ^caller_ref, :process, _, _} ->
        stop_work(work, owner)
    end
  end

  defp stop_work({pid, ref}, owner) do
    Process.exit(pid, :kill)
    receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
    release(pid, owner)
  end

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

  defp work(guard, tag, fun, callers) do
    # First act: link to the guard. A start the supervisor performs after the
    # call has returned finds the guard gone and returns without running fun
    # (an unguarded link to a dead process would raise and be logged).
    case link(guard) do
      :linked ->
        # Single start: fun runs only on the go, which the guard sends after
        # start_child returned {:ok, pid}. The guard's :DOWN, whatever its
        # reason, ends a work process whose start was never committed.
        guard_ref = Process.monitor(guard)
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
