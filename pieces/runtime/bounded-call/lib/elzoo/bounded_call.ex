# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.BoundedCall do
  @moduledoc """
  Run one function in another process under a time bound, never linked to the
  caller, so the caller gets one result and keeps no trace of the call.

  `run(fun, timeout_ms)` runs `fun` in a plain process; `run(fun, timeout_ms,
  supervisor: sup)` runs it as a child of the `Task.Supervisor` `sup`, whose
  slot is free again when `run` returns. The result is `{:ok, value}`,
  `{:error, :crashed}`, `{:error, :timeout}` or, supervised only,
  `{:error, :not_started}`. See the Piece README for the properties P1 to P8.

  Mechanism: the caller starts a guard with `spawn_monitor/1` and waits for its
  report or its `:DOWN`. The guard traps exits, monitors the caller and starts
  the work process linked to itself. The work process links to the guard as
  its first act (a late start under `sup` finds the guard gone and runs
  nothing), waits for the guard's go, runs `fun` and answers with its exit
  reason. The guard reports only after the work process has ended and, under
  `sup`, after `Task.Supervisor.terminate_child/2` has returned; the caller
  returns only after the guard's `:DOWN`.
  """

  @max_timeout 4_294_967_295

  @doc """
  Runs `fun` under `timeout_ms` (0..4,294,967,295) and returns its result. The
  only option is `supervisor:`, a `Task.Supervisor` pid or name; anything else
  raises `ArgumentError` before any process starts.
  """
  def run(fun, timeout_ms, opts \\ [])
      when is_function(fun, 0) and is_integer(timeout_ms) and timeout_ms >= 0 and
             timeout_ms <= @max_timeout do
    mode = mode(opts)
    call(fun, timeout_ms, mode)
  end

  # The one place that decides who owns the work's process: every GenServer
  # name form of a Task.Supervisor (pid, atom, {:global, _}, {:via, _, _},
  # {name, node}) is accepted.
  defp mode([]), do: :plain
  defp mode(supervisor: sup) when is_pid(sup) or is_atom(sup), do: {:supervised, sup}

  defp mode(supervisor: {:global, _} = sup), do: {:supervised, sup}
  defp mode(supervisor: {:via, mod, _} = sup) when is_atom(mod), do: {:supervised, sup}
  defp mode(supervisor: {name, node} = sup) when is_atom(name) and is_atom(node), do: {:supervised, sup}

  defp mode(opts) do
    raise ArgumentError,
          "the only option is supervisor: a Task.Supervisor pid or name, got: " <>
            inspect(opts, limit: 5)
  end

  defp call(fun, timeout_ms, mode) do
    caller = self()
    tag = make_ref()
    callers = [caller | Process.get(:"$callers", [])]
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    {guard, monitor} = spawn_monitor(fn -> guard(caller, tag, fun, mode, callers) end)
    starting(guard, monitor, tag, mode, deadline)
  end

  # Before the guard reports a started work process.
  defp starting(guard, monitor, tag, mode, deadline) do
    receive do
      {^tag, :started, work} ->
        running(guard, monitor, tag, work, deadline)

      {^tag, :result, result} ->
        down(guard, monitor, result)

      {:DOWN, ^monitor, :process, ^guard, _} ->
        flush(tag)
        {:error, :crashed}
    after
      remaining(deadline) ->
        # The guard may still be in the supervisor's start. Stop it without
        # waiting for the start: a late start runs nothing.
        Process.exit(guard, :kill)
        receive do: ({:DOWN, ^monitor, :process, ^guard, _} -> :ok)

        receive do
          {^tag, :started, work} ->
            # The start returned just before the kill: end that process too.
            end_work(work, mode)

          {^tag, :result, _} ->
            :ok
        after
          0 -> :ok
        end

        flush(tag)
        {:error, :timeout}
    end
  end

  # After the guard reported the work process.
  defp running(guard, monitor, tag, _work, deadline) do
    receive do
      {^tag, :result, result} ->
        down(guard, monitor, result)

      {:DOWN, ^monitor, :process, ^guard, _} ->
        flush(tag)
        {:error, :crashed}
    after
      remaining(deadline) ->
        send(guard, {tag, :stop})

        receive do
          {^tag, :result, result} ->
            down(guard, monitor, result)

          {:DOWN, ^monitor, :process, ^guard, _} ->
            flush(tag)
            {:error, :crashed}
        end
    end
  end

  defp down(guard, monitor, result) do
    receive do: ({:DOWN, ^monitor, :process, ^guard, _} -> result)
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp flush(tag) do
    receive do
      {^tag, _, _} -> flush(tag)
    after
      0 -> :ok
    end
  end

  # Ends a work process whose start the caller learnt of only after it killed
  # the guard; the link to the dead guard is already killing it.
  defp end_work(work, mode) do
    ref = Process.monitor(work)
    Process.exit(work, :kill)
    receive do: ({:DOWN, ^ref, :process, ^work, _} -> :ok)
    release(work, mode)
  end

  ## The guard

  defp guard(caller, tag, fun, mode, callers) do
    Process.flag(:trap_exit, true)
    caller_ref = Process.monitor(caller)
    guard = self()
    body = fn -> work(guard, tag, fun, callers) end

    case start(body, mode) do
      {:ok, work} ->
        receive do
          {:DOWN, ^caller_ref, :process, _, _} ->
            # The caller died during the start: the work never gets its go.
            stop_work(work, mode)
        after
          0 ->
            send(caller, {tag, :started, work})
            send(work, {tag, :go})
            supervise(caller, caller_ref, tag, work, mode)
        end

      :not_started ->
        end_uncommitted(mode)
        send(caller, {tag, :result, {:error, :not_started}})
        # Not :normal, so that a work process that links after the scan in
        # end_uncommitted/1 ends through its link too.
        exit(:shutdown)
    end
  end

  # A start_child that exited, or answered with anything but {:ok, pid}, may
  # still have started a work process. Such a process has linked to the guard
  # and waits for a go that is never sent: end it, and free its slot, before
  # the report. The guard's only links are work processes.
  defp end_uncommitted(mode) do
    {:links, works} = Process.info(self(), :links)
    Enum.each(works, &stop_work(&1, mode))
  end

  defp start(body, :plain), do: {:ok, spawn_link(body)}

  defp start(body, {:supervised, sup}) do
    case Task.Supervisor.start_child(sup, body) do
      {:ok, work} -> {:ok, work}
      _ -> :not_started
    end
  catch
    _, _ -> :not_started
  end

  # Results and stops are taken in arrival order, so an answer that reached
  # the guard before the stop is the result.
  defp supervise(caller, caller_ref, tag, work, mode) do
    receive do
      {:EXIT, ^work, reason} ->
        release(work, mode)
        send(caller, {tag, :result, decode(reason, tag)})

      {^tag, :stop} ->
        stop_work(work, mode)
        send(caller, {tag, :result, {:error, :timeout}})

      {:DOWN, ^caller_ref, :process, _, _} ->
        stop_work(work, mode)
    end
  end

  defp stop_work(work, mode) do
    Process.exit(work, :kill)
    receive do: ({:EXIT, ^work, _} -> :ok)
    release(work, mode)
  end

  # Under a supervisor the slot is free only once terminate_child/2 returned;
  # {:error, :not_found} means the supervisor already removed the child, and a
  # supervisor that has died counts as having removed it.
  defp release(_work, :plain), do: :ok

  defp release(work, {:supervised, sup}) do
    _ = Task.Supervisor.terminate_child(sup, work)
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
        Process.put(:"$callers", callers)

        receive do
          {^tag, :go} ->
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
