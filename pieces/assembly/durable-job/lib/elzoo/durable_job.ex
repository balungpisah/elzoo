# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableJob do
  @moduledoc """
  `assembly/durable-job`: the tally job flow over the ELZ-009 Store and Oban
  2.24.2. The Piece README holds the Contract, result tables and limits.

  `start_link/1` starts, for one queue, a Task.Supervisor, the Submitter and the
  Relay, and registers the worker runner for the queue on this node. Entry
  points (`submit/5`, `cancel/3`, `status/2`) refuse with
  `{:error, :caller_transaction}` before any I/O when the configured Repo is in
  a transaction in the calling process; their Store writes run in
  ELZ-010-owned processes.

  The handler must be pure and deterministic (assumption, not enforced); no
  external Effect is dispatched by this Assembly.
  """
  use Supervisor
  alias Elzoo.DurableJob.{Run, Submitter}
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.Writer
  alias Elzoo.{JobRun, Jobs, Telemetry}

  @rounds 3

  # ELZ-052 runtime/telemetry metadata templates (allowlisted keys only).
  @perform_meta %{
    adapter: "assembly/durable-job",
    operation: :perform,
    queue: nil,
    request_ref: nil,
    attempt: nil
  }
  @relay_meta %{adapter: "assembly/durable-job", operation: :relay, queue: nil, request_ref: nil}

  # Writer call timeout. It must exceed the Store's own write timeout so that
  # the Writer, not the GenServer call, reports a slow write: the ELZ-009
  # PostgreSQL Store runs each write transaction with a 30_000 ms timeout, plus
  # a 5_000 ms margin. Override per Assembly with `:writer_timeout_ms`.
  @writer_timeout_ms 35_000
  # The longest wait is @rounds * writer_timeout + 5_000 ms; a timer takes at most 4_294_967_295.
  @max_writer_timeout_ms div(4_294_967_295 - 5_000, @rounds)

  @doc "Default Writer call timeout (Store write timeout 30_000 ms + 5_000 ms margin)."
  def writer_timeout_ms, do: @writer_timeout_ms

  # -- lifecycle --------------------------------------------------------------

  @doc """
  Options: `:queue` (string, `[a-z][a-z0-9_]*`, ≤ 32 bytes), `:store`
  (ELZ-009 Store configured with `Elzoo.DurableJob.Run.store_fold/0` and
  `Run.limits/0`), `:repo` (the Ecto Repo Oban uses), `:oban` (Oban instance
  name), `:handler` (`(input -> {:ok, integer} | {:error, :transient | :permanent})`,
  default `Elzoo.DurableJob.Tally.run/1`), `:now_ms` (default
  `System.os_time(:millisecond)`; an integer of magnitude at most 2^53, a Need), `:provider_slack` (default 2),
  `:snooze_s` (default 1), `:relay_limit` (default 100), `:relay_interval_ms`
  (default 1000 or `:manual`), `:writer_timeout_ms` (default
  `writer_timeout_ms/0`; an integer in `1..1_431_654_098`, so that the longest wait
  built from it, three rounds and a 5_000 ms margin, stays a valid timer value; must
  exceed the Store's write timeout), `:test_hook` (test-only barrier
  `fn :before_begin, job -> :ok end`). All fixed at start; no hot
  reconfiguration.
  """
  def start_link(opts) do
    if not Keyword.keyword?(opts), do: raise(ArgumentError, "expected keyword options")
    queue = Keyword.fetch!(opts, :queue)
    if not Run.queue?(queue), do: raise(ArgumentError, "invalid queue")
    _ = Keyword.fetch!(opts, :store)
    _ = Keyword.fetch!(opts, :repo)
    _ = Keyword.fetch!(opts, :oban)
    timeout = Keyword.get(opts, :writer_timeout_ms, @writer_timeout_ms)

    if not (is_integer(timeout) and timeout in 1..@max_writer_timeout_ms),
      do: raise(ArgumentError, "invalid writer_timeout_ms")

    Supervisor.start_link(__MODULE__, opts, name: {:global, {__MODULE__, node(), queue}})
  end

  def child_spec(opts),
    do: %{
      id: {__MODULE__, Keyword.fetch!(opts, :queue)},
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }

  @impl true
  def init(opts) do
    queue = Keyword.fetch!(opts, :queue)

    config = %{
      sup: self(),
      queue: queue,
      store: Keyword.fetch!(opts, :store),
      repo: Keyword.fetch!(opts, :repo),
      oban: Keyword.fetch!(opts, :oban),
      handler: Keyword.get(opts, :handler, &Elzoo.DurableJob.Tally.run/1),
      now_ms: Keyword.get(opts, :now_ms, fn -> System.os_time(:millisecond) end),
      slack: Keyword.get(opts, :provider_slack, 2),
      snooze: Keyword.get(opts, :snooze_s, 1),
      test_hook: Keyword.get(opts, :test_hook, fn _event, _data -> :ok end),
      writer_timeout: Keyword.get(opts, :writer_timeout_ms, @writer_timeout_ms)
    }

    relay_opts =
      [
        store: config.store,
        stream: Run.submission_stream(queue),
        limit: Keyword.get(opts, :relay_limit, 100),
        interval_ms: Keyword.get(opts, :relay_interval_ms, 1_000),
        dead_letter: Keyword.get(opts, :relay_dead_letter),
        dead_letter_reasons:
          Keyword.get(
            opts,
            :relay_dead_letter_reasons,
            if(is_function(Keyword.get(opts, :relay_dead_letter), 2),
              do: [:malformed],
              else: []
            )
          ),
        handle: fn item -> relay(config, item) end
      ] ++
        if(Keyword.has_key?(opts, :relay_max_backoff_ms),
          do: [max_backoff_ms: Keyword.fetch!(opts, :relay_max_backoff_ms)],
          else: []
        )

    # The Registration is first: it registers the config and the worker
    # runner with itself as owner and erases them when it terminates.
    children = [
      {Elzoo.DurableJob.Registration, config},
      %{id: :tasks, start: {Task.Supervisor, :start_link, [[]]}},
      %{
        id: :submitter,
        start:
          {Submitter, :start_link,
           [[store: config.store, queue: queue, writer_timeout_ms: config.writer_timeout]]}
      },
      %{id: :relay, start: {Elzoo.Jobs.Relay, :start_link, [relay_opts]}}
    ]

    # one_for_one: a Submitter or Relay restart never restarts the other.
    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc "Relay process of `queue` (for `Elzoo.Jobs.Relay.run_once/1`), or `nil` when not started."
  def relay_process(queue), do: process(queue, :relay)

  @doc false
  def process(queue, :supervisor), do: supervisor_pid(queue)

  def process(queue, role) when role in [:tasks, :submitter, :relay] do
    case config(queue) do
      %{sup: sup} -> child_pid(sup, role)
      nil -> nil
    end
  end

  defp supervisor_pid(queue) do
    case :global.whereis_name({__MODULE__, node(), queue}) do
      sup when is_pid(sup) -> if Process.alive?(sup), do: sup
      :undefined -> nil
    end
  end

  defp child_pid(sup, id) when is_pid(sup) do
    if Process.alive?(sup) do
      case List.keyfind(Supervisor.which_children(sup), id, 0) do
        {^id, pid, _, _} when is_pid(pid) -> pid
        _ -> nil
      end
    end
  catch
    :exit, _ -> nil
  end

  defp child_pid(_, _), do: nil

  # A registration whose owner is dead (brutal kill skipped terminate/2) is
  # treated as absent: nothing is sent, the result is {:error, :not_started}.
  defp config(queue) do
    case :persistent_term.get({__MODULE__, queue}, nil) do
      %{owner: owner} = cfg when is_pid(owner) -> if Process.alive?(owner), do: cfg
      _ -> nil
    end
  end

  # -- entry points -------------------------------------------------------------

  @doc "Submit a Work Item. Results: see the Contract's result table."
  def submit(queue, job_key, input, policy, deadline_ms) do
    guarded(queue, fn cfg ->
      with {:ok, request} <- Run.request(job_key, input, policy, deadline_ms, cfg.now_ms.()) do
        case submit_call(cfg, request) do
          {:duplicate, _} -> {:duplicate, status_of(cfg, job_key)}
          other -> other
        end
      end
    end)
  end

  # The request reached the Submitter, so an exit (timeout or Submitter
  # crash) leaves the submission's commit unknown.
  defp submit_call(cfg, request) do
    case child_pid(cfg.sup, :submitter) do
      nil ->
        {:error, :unavailable}

      pid ->
        Submitter.submit(pid, request, @rounds * cfg.writer_timeout + 5_000)
    end
  catch
    # :noproc: no Submitter process received the request, so nothing was sent.
    :exit, reason ->
      if noproc?(reason),
        do: {:error, :unavailable},
        else: {:indeterminate, unknown(:submit, cfg, request["job_key"], reason)}
  end

  defp unknown(operation, cfg, job_key, reason),
    do: %{operation: operation, queue: cfg.queue, job_key: job_key, cause: exit_cause(reason)}

  defp exit_cause({:timeout, _}), do: :timeout
  defp exit_cause(:timeout), do: :timeout
  defp exit_cause(_), do: :exit

  @doc "Cancel a Work Item's Run (also before the relay ran). Results: see the Contract."
  def cancel(queue, job_key, requested_by) do
    if requested_by?(requested_by) do
      guarded(queue, fn cfg ->
        if is_binary(job_key) do
          owned(cfg, job_key, fn ->
            with_writer(cfg, job_key, &cancel_loop(cfg, job_key, requested_by, &1, @rounds))
            |> writer_init(fn reason -> {:error, reason} end)
            |> writer_exit(fn reason ->
              {:indeterminate, unknown(:cancel, cfg, job_key, reason)}
            end)
          end)
        else
          {:error, :not_found}
        end
      end)
    else
      {:error, {:invalid, :requested_by}}
    end
  end

  defp requested_by?(by),
    do:
      is_binary(by) and byte_size(by) in 1..200 and String.valid?(by) and
        not String.contains?(by, <<0>>)

  defp writer_exit({:writer_exit, reason}, fun), do: fun.(reason)
  defp writer_exit(result, _fun), do: result

  defp writer_init({:writer_init, reason}, fun), do: fun.(reason)
  defp writer_init(result, _fun), do: result

  @doc "Read-only status of a Work Item's Run."
  def status(queue, job_key) do
    guarded(queue, fn cfg ->
      if is_binary(job_key), do: status_of(cfg, job_key), else: {:error, :not_found}
    end)
  end

  defp guarded(queue, fun) do
    case config(queue) do
      nil ->
        {:error, :not_started}

      cfg ->
        case repo_in_transaction?(cfg.repo) do
          {:ok, true} -> {:error, :caller_transaction}
          {:ok, false} -> fun.(cfg)
          {:error, :unavailable} -> {:error, :unavailable}
        end
    end
  end

  defp repo_in_transaction?(repo) do
    {:ok, repo.in_transaction?()}
  rescue
    e in [RuntimeError, ArgumentError] ->
      if stopped_repo?(repo, e, __STACKTRACE__),
        do: {:error, :unavailable},
        else: reraise(e, __STACKTRACE__)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp ecto_repo?(repo) when is_atom(repo) do
    Code.ensure_loaded?(repo) and function_exported?(repo, :__adapter__, 0) and
      Ecto.Repo in List.flatten(Keyword.get_values(repo.module_info(:attributes), :behaviour))
  end

  defp ecto_repo?(_), do: false

  defp stopped_repo?(repo, %RuntimeError{message: "could not lookup Ecto repo " <> _}, [
         {Ecto.Repo.Registry, :lookup, 1, _} | _
       ]),
       do: ecto_repo?(repo)

  defp stopped_repo?(repo, %ArgumentError{}, [{Ecto.Repo.Registry, :lookup, _, _} | _]),
    do: ecto_repo?(repo)

  defp stopped_repo?(repo, %ArgumentError{}, [
         {:ets, :lookup_element, [Ecto.Repo.Registry | _], _} | _
       ]),
       do: ecto_repo?(repo)

  defp stopped_repo?(_, _, _), do: false

  # Bound on the Task.Supervisor start call (Task.Supervisor itself waits
  # with :infinity, so a suspended or overloaded supervisor would block).
  @task_start_timeout_ms 5_000

  # Runs a cancel in an ELZ-010-owned process supervised by the Assembly's
  # Task.Supervisor. The start request is made from a monitored starter
  # process so it can be bounded:
  # - the supervisor did not exist (:noproc): nothing started or sent,
  #   {:error, :unavailable};
  # - any other start exit or the start timeout: the queued start request may
  #   still run the cancel later, so {:indeterminate, info};
  # - once started, the task may have sent a write, so its exit or the result
  #   timeout is indeterminate, never a definite error.
  # Both replies go to a process alias that is deactivated when the call
  # returns, so a start or result that arrives after a timeout is dropped by
  # the runtime instead of reaching the caller's mailbox; one that arrived
  # before the deactivation is flushed.
  defp owned(cfg, job_key, fun) do
    ref = Process.alias()

    try do
      start_owned(cfg, job_key, fun, ref)
    after
      Process.unalias(ref)
      flush_owned(ref)
    end
  end

  defp start_owned(cfg, job_key, fun, ref) do
    case child_pid(cfg.sup, :tasks) do
      nil ->
        {:error, :unavailable}

      tasks ->
        body = fn ->
          Process.flag(:trap_exit, true)
          send(ref, {ref, :result, fun.()})
        end

        {starter, monitor} =
          spawn_monitor(fn ->
            {:ok, pid} = Task.Supervisor.start_child(tasks, body)
            send(ref, {ref, :started, pid})
          end)

        receive do
          {^ref, :started, pid} ->
            Process.demonitor(monitor, [:flush])
            await_owned(cfg, job_key, ref, pid)

          {:DOWN, ^monitor, :process, _, reason} ->
            if noproc?(reason),
              do: {:error, :unavailable},
              else: {:indeterminate, unknown(:cancel, cfg, job_key, reason)}
        after
          @task_start_timeout_ms ->
            Process.exit(starter, :kill)
            Process.demonitor(monitor, [:flush])
            {:indeterminate, unknown(:cancel, cfg, job_key, :timeout)}
        end
    end
  end

  defp await_owned(cfg, job_key, ref, pid) do
    monitor = Process.monitor(pid)

    receive do
      {^ref, :result, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, _, reason} ->
        {:indeterminate, unknown(:cancel, cfg, job_key, reason)}
    after
      @rounds * cfg.writer_timeout + 5_000 ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        {:indeterminate, unknown(:cancel, cfg, job_key, :timeout)}
    end
  end

  defp flush_owned(ref) do
    receive do
      {^ref, _, _} -> flush_owned(ref)
    after
      0 -> :ok
    end
  end

  defp noproc?(:noproc), do: true
  defp noproc?({:noproc, _}), do: true
  defp noproc?({{:noproc, _}, _}), do: true
  defp noproc?({:badmatch, reason}), do: noproc?(reason)
  defp noproc?(_), do: false

  defp with_writer(cfg, job_key, fun) do
    case Writer.start_link(
           store: cfg.store,
           stream: Run.run_stream(cfg.queue, job_key),
           fold: Run.run_fold(),
           limits: Run.limits()
         ) do
      {:ok, writer} ->
        try do
          fun.(writer)
        catch
          # A Writer call exited (timeout or Writer stop): the write may still be
          # in flight, so kill the Writer (its open transaction is abandoned) and
          # let the caller map this to snooze / indeterminate.
          :exit, reason ->
            Process.exit(writer, :kill)
            {:writer_exit, reason}
        after
          stop_writer(writer)
        end

      # Tagged so a caller can never confuse a Writer start failure with its
      # own fun's result (for example the worker's {:error, :retry}).
      {:error, {:replay_damaged, _}} ->
        {:writer_init, :damaged}

      # The Run stream outgrew the Writer's replay bound: deterministic, so
      # never the transient :unavailable that the worker snoozes on.
      {:error, {:storage, :replay_too_long}} ->
        {:writer_init, :replay_too_long}

      {:error, _} ->
        {:writer_init, :unavailable}
    end
  end

  # Runs on every exit path of with_writer/3, after the catch-path kill. The
  # link is kept for the Writer's whole life (owner death takes it down) and
  # removed only after the stop or kill: a Writer that stopped itself, is
  # still terminating, or was killed may otherwise deliver its EXIT after the
  # worker stops trapping exits (W5). unlink/1 makes a later EXIT from this
  # link ineffective; the receive flushes one already queued.
  defp stop_writer(writer) do
    try do
      if Process.alive?(writer), do: GenServer.stop(writer)
    catch
      :exit, _ -> :ok
    end

    Process.unlink(writer)

    receive do
      {:EXIT, ^writer, _} -> :ok
    after
      0 -> :ok
    end
  end

  # Writer.query/3 runs in the Writer and copies only the Run model back; it
  # is answered from the Writer's memory and only this process calls the
  # Writer, so it never waits on the Store (default call timeout, as
  # before). Its exits are caught in with_writer/3.
  defp model(writer), do: Writer.query(writer, & &1)

  defp append(cfg, writer, kind, data),
    do: Writer.append(writer, [{kind, Run.version(), Run.encode(data)}], [], cfg.writer_timeout)

  defp cancel_loop(_cfg, _key, _by, _writer, 0), do: {:error, :contended}

  defp cancel_loop(cfg, key, by, writer, rounds) do
    m = model(writer)

    if m.phase == :none do
      case known?(cfg, key) do
        {:ok, true} -> write_cancel(cfg, key, by, writer, m, rounds)
        {:ok, false} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    else
      {:ok, {_, action}} = JobRun.step(m.phase, :cancel, false, :retry)

      case action do
        :record_cancel -> write_cancel(cfg, key, by, writer, m, rounds)
        :no_change -> {:error, {:terminal, m.phase}}
      end
    end
  end

  defp write_cancel(cfg, key, by, writer, m, rounds) do
    case append(cfg, writer, "cancelled", %{"attempt" => m.last_attempt, "requested_by" => by}) do
      {:committed, _} ->
        _ = Jobs.cancel(cfg.oban, cfg.queue, key)
        {:ok, :cancelled}

      {:conflict, _} ->
        cancel_loop(cfg, key, by, writer, rounds - 1)

      {:indeterminate, info} ->
        {:indeterminate, info}

      {:rejected, reason} ->
        {:error, {:rejected, reason}}
    end
  end

  # Read-only Submitter query: nothing is written, so an exit is :unavailable.
  defp known?(cfg, key) do
    case child_pid(cfg.sup, :submitter) do
      nil -> {:error, :unavailable}
      pid -> Submitter.known?(pid, key, cfg.writer_timeout + 5_000)
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @max_replay_pages 10_000

  defp status_of(cfg, key) do
    stream = Run.run_stream(cfg.queue, key)

    case read_run(cfg.store, stream) do
      {:ok, rows, head} ->
        replay = Log.replay(rows, head, Map.put(Run.run_fold(), :limits, Run.limits()))
        {_, damaged, _} = replay.cursor
        m = replay.model

        cond do
          damaged ->
            {:error, :damaged}

          m.phase == :none ->
            case known?(cfg, key) do
              {:ok, true} ->
                {:ok,
                 %{
                   phase: :submitted,
                   attempts_made: 0,
                   deadline_ms: nil,
                   result: nil,
                   stalled: false
                 }}

              {:ok, false} ->
                {:error, :not_found}

              {:error, reason} ->
                {:error, reason}
            end

          true ->
            {:ok,
             %{
               phase: m.phase,
               attempts_made: m.attempts_made,
               deadline_ms: m.request["deadline_ms"],
               result: m.result,
               stalled: stalled?(cfg, key, m)
             }}
        end

      {:error, :replay_too_long} ->
        {:error, :replay_too_long}

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  defp read_run(store, stream, from \\ 1, acc \\ [], pages \\ @max_replay_pages)
  defp read_run(_store, _stream, _from, _acc, 0), do: {:error, :replay_too_long}

  defp read_run(store, stream, from, acc, pages) do
    with {:ok, rows, head} <- Log.read(store, stream, from, 1_000) do
      last =
        Enum.reduce(rows, from - 1, fn row, seq ->
          if is_map(row) and is_integer(Map.get(row, :sequence)),
            do: max(seq, row.sequence),
            else: seq
        end)

      if rows != [] and last >= from and last < head.revision do
        read_run(store, stream, last + 1, [rows | acc], pages - 1)
      else
        {:ok, [rows | acc] |> Enum.reverse() |> Enum.concat(), head}
      end
    end
  end

  # A non-terminal Run cannot progress when the job it is bound to is terminal
  # or gone, or (before any attempt) when no job of the Run is live. The bound
  # job is read by id, never by an arbitrary (queue, job_key) row. Reported,
  # never repaired (limit).
  @terminal_job_states ~w(discarded cancelled completed)

  defp stalled?(cfg, key, m) do
    cond do
      Run.terminal?(m.phase) ->
        false

      m.bound_job > 0 ->
        case Jobs.state_by_id(cfg.oban, m.bound_job) do
          {:ok, {_, state}} -> state in @terminal_job_states
          {:ok, :absent} -> true
          {:error, _} -> false
        end

      true ->
        case Jobs.states(cfg.oban, cfg.queue, key) do
          {:ok, [_ | _] = rows} ->
            Enum.all?(rows, fn {_, state} -> state in @terminal_job_states end)

          _ ->
            false
        end
    end
  end

  # -- relay ----------------------------------------------------------------------

  @doc false
  # ELZ-052: bounded :job events around one Relay item (observation only; the
  # result is unchanged). No Adapter timer surrounds this point.
  def relay(cfg, item) do
    mark = Telemetry.mark()
    meta = Telemetry.compact(%{@relay_meta | queue: cfg.queue, request_ref: relay_ref(item)})
    Telemetry.emit([:elzoo, :job, :start], %{}, meta)

    try do
      result = relay_item(cfg, item)

      Telemetry.emit(
        [:elzoo, :job, :stop],
        %{duration: Telemetry.duration(mark)},
        Map.put(meta, :outcome, relay_outcome(result))
      )

      result
    catch
      kind, reason ->
        Telemetry.emit(
          [:elzoo, :job, :exception],
          %{duration: Telemetry.duration(mark)},
          Map.put(meta, :reason, Telemetry.reason(kind))
        )

        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp relay_ref(item) do
    key = Run.decode!(item.payload)["job_key"]
    if Run.job_key?(key), do: Telemetry.ref(key)
  rescue
    _ -> nil
  end

  defp relay_outcome(:done), do: :done

  defp relay_outcome({:skip, reason})
       when reason in [
              :indeterminate,
              :contended,
              :foreign_run,
              :unique_lock_held,
              :malformed,
              :damaged,
              :unavailable
            ],
       do: String.to_existing_atom("skip_" <> Atom.to_string(reason))

  defp relay_outcome({:skip, {:rejected, _}}), do: :skip_rejected
  defp relay_outcome({:skip, {:insert, _}}), do: :skip_insert
  defp relay_outcome(_), do: :skip_other

  defp relay_item(cfg, item) do
    case decode_relay_request(item.payload) do
      {:ok, key, request} ->
        with_writer(cfg, key, &relay_loop(cfg, request, item, &1, @rounds))
        |> writer_exit(fn _ -> {:skip, :indeterminate} end)
        |> relay_result()

      :malformed ->
        {:skip, :malformed}
    end
  end

  defp decode_relay_request(payload) do
    request = Run.decode!(payload)
    if Run.valid_request?(request), do: {:ok, request["job_key"], request}, else: :malformed
  rescue
    _ -> :malformed
  end

  defp relay_result({:writer_init, reason}), do: {:skip, reason}
  defp relay_result(other), do: other

  defp relay_loop(_cfg, _request, _item, _writer, 0), do: {:skip, :contended}

  defp relay_loop(cfg, request, item, writer, rounds) do
    m = model(writer)

    cond do
      m.phase == :none ->
        case append(cfg, writer, "accepted", %{
               "request" => request,
               "submission" => item.idempotency_key
             }) do
          {:committed, _} -> enqueue(cfg, request)
          {:conflict, _} -> relay_loop(cfg, request, item, writer, rounds - 1)
          {:indeterminate, _} -> {:skip, :indeterminate}
          {:rejected, reason} -> {:skip, {:rejected, reason}}
        end

      m.first == "cancelled" ->
        :done

      m.submission != item.idempotency_key ->
        {:skip, :foreign_run}

      Run.terminal?(m.phase) ->
        :done

      true ->
        enqueue(cfg, m.request)
    end
  end

  defp enqueue(cfg, request) do
    changeset =
      Jobs.changeset(cfg.queue, request["job_key"], request["max_attempts"] + cfg.slack, %{
        "base_backoff_ms" => request["base_backoff_ms"],
        "max_backoff_ms" => request["max_backoff_ms"]
      })

    case Jobs.enqueue(cfg.oban, changeset) do
      {:ok, _id} -> :done
      {:retry, reason} -> {:skip, reason}
      {:error, reason} -> {:skip, {:insert, reason}}
    end
  end

  # -- worker ---------------------------------------------------------------------

  @doc false
  def backoff(%Oban.Job{attempt: attempt, args: args}) do
    with {:ok, policy} <-
           Elzoo.RetryTimeout.policy(
             base_backoff_ms: Map.get(args, "base_backoff_ms", 1_000),
             max_backoff_ms: Map.get(args, "max_backoff_ms", 60_000)
           ),
         {:ok, ms} <- Elzoo.RetryTimeout.backoff(policy, max(attempt, 1)) do
      div(ms + 999, 1000)
    else
      _ -> 1
    end
  end

  @doc false
  # ELZ-052: bounded :job events around one worker execution (observation
  # only; the result and any raise are unchanged). The start event precedes
  # the Run deadline readings: a handler's run time is elapsed time.
  def perform(cfg, %Oban.Job{args: %{"job_key" => key}} = job) do
    mark = Telemetry.mark()

    meta = %{
      @perform_meta
      | queue: cfg.queue,
        request_ref: Telemetry.ref(key),
        attempt: job.attempt
    }

    Telemetry.emit(
      [:elzoo, :job, :start],
      Telemetry.compact(%{queue_wait: Telemetry.queue_wait(job.attempted_at, job.scheduled_at)}),
      meta
    )

    try do
      result = execute(cfg, job, key)

      Telemetry.emit(
        [:elzoo, :job, :stop],
        %{duration: Telemetry.duration(mark)},
        Map.put(meta, :outcome, Telemetry.job_outcome(result))
      )

      result
    catch
      kind, reason ->
        Telemetry.emit(
          [:elzoo, :job, :exception],
          %{duration: Telemetry.duration(mark)},
          Map.put(meta, :reason, Telemetry.reason(kind))
        )

        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp execute(cfg, job, key) do
    snooze = {:snooze, cfg.snooze}

    case with_writer(cfg, key, &start_loop(cfg, job, &1, @rounds)) do
      {:writer_init, :damaged} -> {:cancel, :damaged}
      {:writer_init, :replay_too_long} -> {:cancel, :replay_too_long}
      {:writer_exit, _} -> snooze
      {:writer_init, :unavailable} -> snooze
      result -> result
    end
  end

  # W2: classify the start against the freshly folded Run; after this
  # execution's own attempt_started commits, no start is evaluated again.
  defp start_loop(cfg, _job, _writer, 0), do: {:snooze, cfg.snooze}

  defp start_loop(cfg, job, writer, rounds) do
    m = model(writer)

    cond do
      m.phase == :none ->
        {:snooze, cfg.snooze}

      Run.terminal?(m.phase) ->
        {:cancel, m.phase}

      true ->
        expired = cfg.now_ms.() >= m.request["deadline_ms"]
        {:ok, input} = JobRun.start_input(m.bound_job, job.id, m.last_oban_attempt, job.attempt)
        {:ok, retry} = JobRun.retry_decision(Run.policy(m.request), m.attempts_made, :retryable)
        {:ok, {_, action}} = JobRun.step(m.phase, input, expired, retry)
        start_action(cfg, job, writer, rounds, m, action)
    end
  end

  defp start_action(cfg, job, writer, rounds, m, :begin_attempt) do
    n = m.attempts_made + 1
    cfg.test_hook.(:before_begin, job)

    data = %{
      "attempt" => n,
      "oban_job_id" => job.id,
      "oban_attempt" => job.attempt,
      "started_ms" => cfg.now_ms.()
    }

    case append(cfg, writer, "attempt_started", data) do
      {:committed, _} -> attempt(cfg, writer, m.request, n)
      {:conflict, _} -> start_loop(cfg, job, writer, rounds - 1)
      _ -> {:snooze, cfg.snooze}
    end
  end

  defp start_action(cfg, job, writer, rounds, m, action)
       when action in [:record_expired, :record_exhausted] do
    kind = if action == :record_expired, do: "expired", else: "exhausted"

    case append(cfg, writer, kind, %{"attempt" => m.last_attempt, "reason" => kind}) do
      {:committed, _} -> {:cancel, String.to_existing_atom(kind)}
      {:conflict, _} -> start_loop(cfg, job, writer, rounds - 1)
      _ -> {:snooze, cfg.snooze}
    end
  end

  defp start_action(_cfg, _job, _writer, _rounds, _m, :yield_duplicate),
    do: {:cancel, :duplicate_job}

  defp start_action(cfg, _job, _writer, _rounds, _m, _no_begin), do: {:snooze, cfg.snooze}

  defp attempt(cfg, writer, request, n) do
    {completed?, outcome} =
      try do
        case cfg.handler.(request["input"]) do
          {:ok, result} when is_integer(result) -> {true, result}
          {:error, :permanent} -> {false, :permanent}
          _ -> {false, :retryable}
        end
      rescue
        _ -> {false, :retryable}
      catch
        _, _ -> {false, :retryable}
      end

    result_loop(cfg, writer, request, n, completed?, outcome, @rounds)
  end

  # W3: results are re-classified against the refolded Run after a conflict;
  # stale results snooze (the stale execution's ack is a no-op under Oban's
  # attempted_at guard).
  defp result_loop(cfg, _writer, _request, _n, _completed?, _outcome, 0), do: {:snooze, cfg.snooze}

  defp result_loop(cfg, writer, request, n, completed?, outcome, rounds) do
    m = model(writer)
    expired = cfg.now_ms.() >= request["deadline_ms"]
    {:ok, input} = JobRun.result_input(completed?, n, m.last_attempt)
    class = if completed?, do: :retryable, else: outcome
    {:ok, retry} = JobRun.retry_decision(Run.policy(request), max(m.attempts_made, 1), class)
    {:ok, {next, action}} = JobRun.step(m.phase, input, expired, retry)

    {kind, data, reply} =
      case action do
        :record_success ->
          {"succeeded", %{"attempt" => n, "result" => outcome, "finished_ms" => cfg.now_ms.()}, :ok}

        :schedule_retry ->
          {"attempt_failed", %{"attempt" => n, "class" => "transient"}, {:error, :retry}}

        :record_exhausted ->
          {"exhausted", %{"attempt" => n, "reason" => "exhausted"}, {:cancel, :exhausted}}

        :record_failure ->
          {"failed", %{"attempt" => n, "reason" => "permanent"}, {:cancel, :failed}}

        :record_expired ->
          {"expired", %{"attempt" => n, "reason" => "expired"}, {:cancel, :expired}}

        :no_change ->
          {nil, nil, if(Run.terminal?(next), do: {:cancel, next}, else: {:snooze, cfg.snooze})}
      end

    if kind == nil do
      reply
    else
      case append(cfg, writer, kind, data) do
        {:committed, _} -> reply
        {:conflict, _} -> result_loop(cfg, writer, request, n, completed?, outcome, rounds - 1)
        _ -> {:snooze, cfg.snooze}
      end
    end
  end
end
