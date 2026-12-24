# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OsProcess.Adapter do
  @moduledoc """
  Admission, bounded FIFO queue and dispatch. Slots are counted by `Elzoo.Backpressure`;
  the queue and its timers are Adapter-owned policy. Each dispatched run gets its own
  `Elzoo.OsProcess.Owner`, which replies to the submitter itself; the Adapter only learns
  completion from the owner's exit. Runs are recorded in the supervisor-owned public ETS table
  (`tid`) and pending requests in a private one (`queue_tid`) that `QueueHeir` holds across an
  Adapter restart, so Adapter and `OwnersSup` restarts recover live owners, report dead ones,
  settle in-flight dispatches via atomic CAS and preserve FIFO pending work.
  """
  use GenServer
  alias Elzoo.Backpressure
  alias Elzoo.OsProcess.{Config, Owner, QueueHeir, Result}

  def start_link(%Config{} = config), do: GenServer.start_link(__MODULE__, config)

  @impl true
  def init(%Config{} = config) do
    {:ok, capacity} = Backpressure.new(config.max_concurrent)

    state = %{
      config: config,
      sup: config.sup,
      tid: config.tid,
      queue_tid: nil,
      owners_sup: nil,
      capacity: capacity,
      queue: :queue.new(),
      queued: %{},
      running: %{},
      observing: %{},
      cancelled: {:queue.new(), MapSet.new()},
      generation: 0
    }

    {:ok, state, {:continue, :bootstrap}}
  end

  @impl true
  def handle_continue(:bootstrap, state) do
    children = Supervisor.which_children(state.sup)

    queue_heir =
      Enum.find_value(children, fn
        {QueueHeir, pid, _, _} when is_pid(pid) -> pid
        _ -> nil
      end)

    owners_sup =
      Enum.find_value(children, fn
        {DynamicSupervisor, pid, _, _} when is_pid(pid) -> pid
        _ -> nil
      end)

    {:ok, queue_tid} = QueueHeir.claim(queue_heir)

    state =
      %{
        state
        | config: %{state.config | queue_tid: queue_tid},
          queue_tid: queue_tid,
          owners_sup: owners_sup
      }
      |> recover()

    {:noreply, state, {:continue, :drain}}
  end

  def handle_continue(:drain, state) do
    if map_size(state.queued) > 0, do: run_hook(state, :before_drain)
    {:noreply, drain(state)}
  end

  @impl true
  def format_status(status) do
    status
    |> Map.replace(:state, redact_state(Map.get(status, :state)))
    |> Map.replace(:message, redact_message(Map.get(status, :message)))
    |> Map.replace(:log, redact_log(Map.get(status, :log)))
  end

  defp redact_state(%{} = state) do
    Map.update(state, :queued, %{}, fn queued ->
      Map.new(queued, fn {ref, entry} ->
        {ref, Map.update(entry, :request, nil, &redact_request/1)}
      end)
    end)
  end

  defp redact_state(other), do: other

  defp redact_request(%{} = request) do
    request
    |> Map.put(:args, :redacted)
    |> Map.put(:env, :redacted)
  end

  defp redact_request(other), do: other

  defp redact_message({:"$gen_call", from, {:submit, _spec, _opts, submitter}}),
    do: {:"$gen_call", from, {:submit, :redacted, :redacted, submitter}}

  defp redact_message({:submit, _spec, _opts, submitter}),
    do: {:submit, :redacted, :redacted, submitter}

  defp redact_message(other), do: other

  defp redact_log(entries) when is_list(entries), do: Enum.map(entries, &redact_log_entry/1)
  defp redact_log(other), do: other

  defp redact_log_entry({:in, msg}), do: {:in, redact_message(msg)}
  defp redact_log_entry({:in, msg, from}), do: {:in, redact_message(msg), from}

  defp redact_log_entry({:out, msg, to, state}),
    do: {:out, redact_message(msg), to, redact_state(state)}

  defp redact_log_entry({:noreply, state}), do: {:noreply, redact_state(state)}
  defp redact_log_entry(other), do: redact_message(other)

  @impl true
  def handle_call(:tid, _from, state), do: {:reply, state.tid, state}

  def handle_call(:snapshot, _from, state) do
    {:CapacityState, capacity, in_flight} = state.capacity
    {:reply, %{in_flight: in_flight, queued: map_size(state.queued), capacity: capacity}, state}
  end

  def handle_call(:bounds, _from, state), do: {:reply, bounds(state), state}

  def handle_call({:submit, spec, opts, submitter}, _from, state) do
    with {:ok, request} <- Result.validate_request(spec, opts),
         {:ok, now_unix} <- read_clock(state.config.now_unix_ms) do
      ref = make_ref()
      mono = System.monotonic_time(:millisecond)

      target =
        case request.deadline_unix_ms do
          nil -> nil
          deadline -> mono + (deadline - now_unix)
        end

      submit_bounds = Map.put(bounds(state), :now_unix_ms, now_unix)

      cond do
        target != nil and target <= mono ->
          notify(submitter, ref, Result.expired(request))
          {:reply, {:ok, ref, submit_bounds}, state}

        target != nil and target - mono > Config.max_timer() ->
          {:reply, {:error, {:invalid_spec, :deadline_too_far}}, state}

        true ->
          entry = %{ref: ref, submitter: submitter, request: request, target: target}

          case admit(state, entry, mono) do
            {:continue, state} ->
              {:reply, {:ok, ref, submit_bounds}, state, {:continue, :drain}}

            {:ok, state} ->
              {:reply, {:ok, ref, submit_bounds}, state}
          end
      end
    else
      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:cancel, ref}, _from, state) do
    cond do
      Map.has_key?(state.queued, ref) ->
        entry = state.queued[ref]
        state = drop_queued(state, ref)
        notify(entry.submitter, ref, Result.rejected(:cancelled))
        {:reply, {:ok, :requested}, remember_cancelled(state, ref)}

      Map.has_key?(state.running, ref) ->
        # Asynchronous: the owner may be inside exec:run; the Adapter never blocks on it.
        case {state.running[ref], :ets.lookup(state.tid, ref)} do
          {_, [{^ref, _owner, _submitter, _os_pid, status}]}
          when status in [:finished, {:finished, :exit_unconfirmed}] ->
            # The owner retired the row immediately before it sends the result: the run is
            # finished, whatever its live state says until the owner's exit is handled.
            {:reply, {:error, :unknown_run}, state}

          {%{cancel_requested: true}, _} ->
            {:reply, {:ok, :already_requested}, state}

          {_, [{^ref, _owner, _submitter, _os_pid, :exited}]} ->
            # The leader has exited; the provider cannot stop the group any more. The run's
            # result reports what remains (completed or unknown{group_alive}).
            {:reply, {:error, :already_exited}, state}

          {_, [{^ref, _owner, _submitter, _os_pid, {:exit_unconfirmed, _reason}}]} ->
            # The provider closed or did not report an exit. The leader may still be alive and
            # the provider cannot be relied on to stop it, so do not claim it already exited.
            {:reply, {:error, :exit_unconfirmed}, state}

          {entry, _} ->
            Owner.cancel(entry.owner)
            running = Map.put(state.running, ref, Map.put(entry, :cancel_requested, true))
            {:reply, {:ok, :requested}, %{state | running: running}}
        end

      MapSet.member?(elem(state.cancelled, 1), ref) ->
        {:reply, {:ok, :already_requested}, state}

      true ->
        {:reply, {:error, :unknown_run}, state}
    end
  end

  @impl true
  def handle_info({:queue_timer, ref, generation}, state) do
    case state.queued[ref] do
      %{generation: ^generation} = entry ->
        state = drop_queued(state, ref)
        mono = System.monotonic_time(:millisecond)

        result =
          if entry.target != nil and mono >= entry.target,
            do: Result.expired(entry.request),
            else: Result.rejected(:queue_timeout)

        notify(entry.submitter, ref, result)
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon, :process, pid, reason}, state) do
    cond do
      ref = find_running(state, mon, pid) ->
        {:noreply, owner_down(state, ref, reason)}

      ref = find_queued_submitter(state, mon, pid) ->
        {:noreply, drop_queued(state, ref)}

      match?({^pid, _}, state.observing[mon]) ->
        {^pid, ref} = state.observing[mon]
        :ets.delete(state.tid, ref)
        {:noreply, release(%{state | observing: Map.delete(state.observing, mon)})}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp bounds(state) do
    config = state.config

    %{
      queue_timeout_ms: config.queue_timeout_ms,
      grace_ms: config.grace_s * 1000,
      observe_timeout_ms: config.observe_timeout_ms
    }
  end

  defp read_clock(fun) do
    case fun.() do
      ms when is_integer(ms) -> {:ok, ms}
      _ -> {:error, :invalid_clock}
    end
  rescue
    _ -> {:error, :invalid_clock}
  catch
    _, _ -> {:error, :invalid_clock}
  end

  # Admission never calls DynamicSupervisor.start_child directly. When a slot is free, the
  # request is staged in queue_tid and dispatched in handle_continue(:drain) right after the
  # reply, so once {:ok, ref} returns to the caller, ref is present in supervisor-owned ETS
  # until settled. Staged entries do not count against queue_limit.
  defp admit(state, entry, mono) do
    {:CapacityState, capacity, in_flight} = state.capacity
    staged = count_mode(state.queued, :staged)
    queued = count_mode(state.queued, :queued)
    seq = :erlang.unique_integer([:monotonic, :positive])
    queue_deadline_mono = mono + state.config.queue_timeout_ms

    cond do
      in_flight + staged < capacity ->
        :ets.insert(
          state.queue_tid,
          {entry.ref, seq, :staged, entry.submitter, entry.request, entry.target,
           queue_deadline_mono}
        )

        mon = Process.monitor(entry.submitter)

        staged_entry =
          Map.merge(entry, %{
            seq: seq,
            mode: :staged,
            queue_deadline_mono: queue_deadline_mono,
            generation: nil,
            timer: nil,
            mon: mon
          })

        {:continue,
         %{
           state
           | queue: :queue.in(entry.ref, state.queue),
             queued: Map.put(state.queued, entry.ref, staged_entry)
         }}

      queued < state.config.queue_limit ->
        :ets.insert(
          state.queue_tid,
          {entry.ref, seq, :queued, entry.submitter, entry.request, entry.target,
           queue_deadline_mono}
        )

        wait = state.config.queue_timeout_ms
        wait = if entry.target, do: min(wait, max(entry.target - mono, 0)), else: wait
        generation = state.generation + 1
        timer = Process.send_after(self(), {:queue_timer, entry.ref, generation}, wait)
        mon = Process.monitor(entry.submitter)

        queued_entry =
          Map.merge(entry, %{
            seq: seq,
            mode: :queued,
            queue_deadline_mono: queue_deadline_mono,
            generation: generation,
            timer: timer,
            mon: mon
          })

        {:ok,
         %{
           state
           | queue: :queue.in(entry.ref, state.queue),
             queued: Map.put(state.queued, entry.ref, queued_entry),
             generation: generation
         }}

      true ->
        notify(entry.submitter, entry.ref, Result.rejected(:queue_full))
        {:ok, state}
    end
  end

  defp count_mode(queued, mode),
    do: Enum.count(queued, fn {_ref, entry} -> entry.mode == mode end)

  defp drain(state) do
    case Backpressure.admit(state.capacity) do
      {:ok, _capacity, :saturated} ->
        state

      {:ok, capacity, :admitted} ->
        case pop_pending(state) do
          {:empty, state} ->
            state

          {:ok, entry, state} ->
            state
            |> Map.put(:capacity, capacity)
            |> dispatch(entry)
            |> drain()
        end
    end
  end

  defp pop_pending(state) do
    case :queue.out(state.queue) do
      {{:value, ref}, rest} ->
        state = %{state | queue: rest}

        case state.queued[ref] do
          nil ->
            pop_pending(state)

          entry ->
            if entry.timer, do: Process.cancel_timer(entry.timer)
            Process.demonitor(entry.mon, [:flush])
            {:ok, entry, %{state | queued: Map.delete(state.queued, ref)}}
        end

      {:empty, _} ->
        {:empty, state}
    end
  end

  defp dispatch(state, entry) do
    mono = System.monotonic_time(:millisecond)

    cond do
      entry.target != nil and mono >= entry.target ->
        :ets.delete(state.queue_tid, entry.ref)
        notify(entry.submitter, entry.ref, Result.expired(entry.request))
        release_slot(state)

      # Entries armed with a queue timer (queued entries and recovered :staged entries) must not
      # start once their saved queue_deadline_mono has passed (e.g., while drain starts an earlier
      # entry before handle_info can process the fired timer). Fresh timer-free :staged entries
      # stay exempt. Execution deadline precedence above is preserved.
      entry.timer != nil and mono >= entry.queue_deadline_mono ->
        :ets.delete(state.queue_tid, entry.ref)
        notify(entry.submitter, entry.ref, Result.rejected(:queue_timeout))
        release_slot(state)

      true ->
        remaining = if entry.target, do: entry.target - mono, else: nil

        # Strict insert-before-delete handoff: a kill between these two writes leaves ref in both
        # tables (proving start_child was never called), so recovery keeps it queued. Once deleted
        # from queue_tid, ref lives only in runs_tid and Owner.init/1 vs recovery linearize via CAS.
        :ets.insert(state.tid, {entry.ref, :starting, entry.submitter})
        run_hook(state, :after_starting_insert)
        :ets.delete(state.queue_tid, entry.ref)

        dsup = state.owners_sup
        run_hook(state, :before_start_child)

        args = %{
          tid: state.tid,
          ref: entry.ref,
          submitter: entry.submitter,
          request: entry.request,
          remaining_ms: remaining,
          config: state.config
        }

        start_result =
          if is_pid(dsup),
            do: DynamicSupervisor.start_child(dsup, {Owner, args}),
            else: {:error, :owners_sup_unavailable}

        case start_result do
          {:ok, owner} ->
            mon = Process.monitor(owner)

            %{
              state
              | running:
                  Map.put(state.running, entry.ref, %{
                    owner: owner,
                    mon: mon,
                    cancel_requested: false
                  })
            }

          other when other == :ignore or (is_tuple(other) and elem(other, 0) == :error) ->
            case :ets.select_delete(state.tid, [
                   {{entry.ref, :starting, entry.submitter}, [], [true]}
                 ]) do
              1 ->
                notify(entry.submitter, entry.ref, Result.unknown(:owner_start_failed, %{}))
                release_slot(state)

              0 ->
                state = release_slot(state)

                case :ets.lookup(state.tid, entry.ref) do
                  [row] -> settle_owner_row(state, row)
                  [] -> state
                end
            end
        end
    end
  end

  defp owner_down(state, ref, _reason) do
    %{owner: owner} = state.running[ref]
    state = %{state | running: Map.delete(state.running, ref)}

    case :ets.lookup(state.tid, ref) do
      [{^ref, ^owner, _submitter, _os_pid, :finished}] ->
        :ets.delete(state.tid, ref)

      [{^ref, ^owner, _submitter, _os_pid, {:finished, :exit_unconfirmed}}] ->
        :ets.delete(state.tid, ref)

      [{^ref, ^owner, submitter, nil, _status}] ->
        :ets.delete(state.tid, ref)
        notify(submitter, ref, Result.unknown(:owner_exit_before_registration, %{}))

      [{^ref, ^owner, submitter, os_pid, _status}] when is_integer(os_pid) ->
        # The slot stands for a running OS command: it is released only when the group has been
        # observed empty or the observation bound passed, by the observer's exit (handle_info DOWN).
        # The registry row stays, marked {:observing, observer}, so a restarted Adapter counts it.
        {:observing, state_with_observer(state, ref, owner, submitter, os_pid)}

      _ ->
        :ok
    end
    |> case do
      {:observing, observing_state} -> observing_state
      _ -> release(state)
    end
  end

  # The observer is not linked to the Adapter: it survives an Adapter restart, notifies the
  # submitter exactly once, and deletes its own registry row afterwards. It starts work only after
  # its row is written, so the row can never outlive a finished observer. It starts on :go, or
  # when its Adapter ends first: with its row written it starts (a restarted Adapter counts it
  # and sends :go again, which is then ignored); without its row nobody counts it, so it ends,
  # and the restarted Adapter observes the group itself from the owner's row.
  defp state_with_observer(state, ref, owner, submitter, os_pid) do
    config = state.config
    tid = state.tid
    bound = config.grace_s * 1000 + config.observe_timeout_ms
    adapter = self()

    {pid, mon} =
      spawn_monitor(fn ->
        adapter_mon = Process.monitor(adapter)

        receive do
          :go ->
            :ok

          {:DOWN, ^adapter_mon, :process, ^adapter, _} ->
            unless observer_row?(tid, ref, self()), do: exit(:normal)
        end

        Process.demonitor(adapter_mon, [:flush])

        members = Owner.observe_until_empty(config.pgrep_path, os_pid, bound)
        notify(submitter, ref, Result.unknown(:owner_exit, %{os_pid: os_pid, members: members}))

        # The instance (and its table) may have stopped while this observer ran.
        try do
          :ets.delete(tid, ref)
        rescue
          ArgumentError -> :ok
        end
      end)

    run_hook(state, :before_observer_row)
    :ets.insert(tid, {ref, owner, submitter, os_pid, {:observing, pid}})
    run_hook(state, :after_observer_row)
    send(pid, :go)
    %{state | observing: Map.put(state.observing, mon, {pid, ref})}
  end

  defp observer_row?(tid, ref, pid) do
    match?([{^ref, _, _, _, {:observing, ^pid}}], :ets.lookup(tid, ref))
  rescue
    ArgumentError -> false
  end

  # An adopted observer may still wait for the start signal of the Adapter that created it:
  # :go is sent again (an observer that already started ignores it). Ignoring :saturated here
  # relies on the invariant that recovered live owners and active observers never exceed
  # max_concurrent (each ref held one slot before restart).
  defp adopt_observer(state, ref, pid) do
    mon = Process.monitor(pid)
    send(pid, :go)

    capacity =
      case Backpressure.admit(state.capacity) do
        {:ok, c, _} -> c
      end

    %{state | observing: Map.put(state.observing, mon, {pid, ref}), capacity: capacity}
  end

  # Bounded memory of queued requests settled by cancel, so a repeated cancel stays idempotent.
  @cancelled_limit 1024
  defp remember_cancelled(state, ref) do
    {q, set} = state.cancelled
    {q, set} = {:queue.in(ref, q), MapSet.put(set, ref)}

    {q, set} =
      if :queue.len(q) > @cancelled_limit do
        {{:value, old}, q} = :queue.out(q)
        {q, MapSet.delete(set, old)}
      else
        {q, set}
      end

    %{state | cancelled: {q, set}}
  end

  defp release(state), do: state |> release_slot() |> drain()

  defp release_slot(state) do
    case Backpressure.release(state.capacity) do
      {:ok, capacity} -> %{state | capacity: capacity}
      {:error, :release_underflow} -> state
    end
  end

  defp drop_queued(state, ref) do
    case state.queued[ref] do
      nil ->
        state

      entry ->
        if entry.timer, do: Process.cancel_timer(entry.timer)
        Process.demonitor(entry.mon, [:flush])
        :ets.delete(state.queue_tid, ref)

        %{
          state
          | queued: Map.delete(state.queued, ref),
            queue: :queue.filter(&(&1 != ref), state.queue)
        }
    end
  end

  defp find_running(state, mon, pid),
    do:
      Enum.find_value(state.running, fn
        {ref, %{owner: ^pid, mon: ^mon}} -> ref
        _ -> nil
      end)

  defp find_queued_submitter(state, mon, pid),
    do:
      Enum.find_value(state.queued, fn
        {ref, %{submitter: ^pid, mon: ^mon}} -> ref
        _ -> nil
      end)

  # Adapter / OwnersSup restart: recover live owners, observe dead owners, settle in-flight
  # :starting handoffs via atomic CAS, and restore FIFO pending work from queue_tid. Ignores
  # non-reference keys and malformed foreign rows in the public runs table.
  defp recover(state) do
    queued_refs =
      state.queue_tid
      |> :ets.tab2list()
      |> Enum.reduce(%{}, fn
        {ref, seq, mode, submitter, request, target, queue_deadline_mono} = row, acc
        when is_reference(ref) and is_integer(seq) and mode in [:staged, :queued] and
               is_pid(submitter) and is_map(request) and
               (is_nil(target) or is_integer(target)) and is_integer(queue_deadline_mono) ->
          Map.put(acc, ref, row)

        _other, acc ->
          acc
      end)

    ref_rows =
      state.tid
      |> :ets.tab2list()
      |> Enum.filter(fn row ->
        is_tuple(row) and tuple_size(row) >= 1 and is_reference(elem(row, 0))
      end)

    hook = state.config.test_hooks[:after_snapshot]
    if ref_rows != [] && hook, do: hook.()

    state =
      Enum.reduce(ref_rows, state, fn
        {ref, :starting, submitter}, acc when is_pid(submitter) ->
          if Map.has_key?(queued_refs, ref) do
            # Killed between inserting :starting and deleting from queue_tid: start_child was
            # never called, so drop the stale :starting marker and keep the queued entry.
            :ets.select_delete(acc.tid, [{{ref, :starting, submitter}, [], [true]}])
            acc
          else
            case :ets.select_delete(acc.tid, [{{ref, :starting, submitter}, [], [true]}]) do
              1 ->
                notify(submitter, ref, Result.unknown(:owner_exit_before_registration, %{}))
                acc

              0 ->
                case :ets.lookup(acc.tid, ref) do
                  [current] -> settle_owner_row(acc, current)
                  [] -> acc
                end
            end
          end

        {_ref, _owner, _submitter, _os_pid, _status} = row, acc ->
          settle_owner_row(acc, row)

        _malformed, acc ->
          acc
      end)

    queued_refs
    |> Map.values()
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.reduce(state, fn {ref, seq, mode, submitter, request, target, queue_deadline_mono},
                             acc ->
      mono = System.monotonic_time(:millisecond)
      mon = Process.monitor(submitter)

      receive do
        {:DOWN, ^mon, :process, ^submitter, _} ->
          :ets.delete(acc.queue_tid, ref)
          acc
      after
        0 ->
          cond do
            target != nil and mono >= target ->
              Process.demonitor(mon, [:flush])
              :ets.delete(acc.queue_tid, ref)
              notify(submitter, ref, Result.expired(request))
              acc

            mono >= queue_deadline_mono ->
              Process.demonitor(mon, [:flush])
              :ets.delete(acc.queue_tid, ref)
              notify(submitter, ref, Result.rejected(:queue_timeout))
              acc

            true ->
              wait = queue_deadline_mono - mono
              wait = if target != nil, do: min(wait, target - mono), else: wait
              wait = min(wait, Config.max_timer())
              generation = acc.generation + 1
              timer = Process.send_after(self(), {:queue_timer, ref, generation}, wait)

              entry = %{
                ref: ref,
                seq: seq,
                mode: mode,
                submitter: submitter,
                request: request,
                target: target,
                queue_deadline_mono: queue_deadline_mono,
                generation: generation,
                timer: timer,
                mon: mon
              }

              %{
                acc
                | queue: :queue.in(ref, acc.queue),
                  queued: Map.put(acc.queued, ref, entry),
                  generation: generation
              }
          end
      end
    end)
  end

  defp local_alive?(pid), do: is_pid(pid) and node(pid) == node() and Process.alive?(pid)

  # Shared settlement for an owner/observer row in runs_tid when no capacity slot is currently
  # held for ref (used by both recover/1 and dispatch/2 after a failed start_child whose CAS
  # saw 0). Admits a slot when keeping a live owner or observing a dead owner; leaves capacity
  # unchanged when deleting a retired/pre-registration/dead-observer row.
  defp settle_owner_row(acc, {ref, _owner, _submitter, _os_pid, status})
       when status in [:finished, {:finished, :exit_unconfirmed}] do
    :ets.delete(acc.tid, ref)
    acc
  end

  defp settle_owner_row(acc, {ref, _owner, _submitter, _os_pid, {:observing, observer}})
       when is_pid(observer) do
    if local_alive?(observer) do
      adopt_observer(acc, ref, observer)
    else
      # The observer ended between notifying and deleting its row, or was killed: it owned
      # the only notification, so nothing is sent again (at most once).
      :ets.delete(acc.tid, ref)
      acc
    end
  end

  defp settle_owner_row(acc, {ref, owner, _submitter, _os_pid, _status}) when is_pid(owner) do
    if local_alive?(owner) do
      mon = Process.monitor(owner)

      # Recovered live owners and active observers never exceed max_concurrent (each ref held
      # one slot before restart), so ignoring :saturated preserves exact slot accounting.
      capacity =
        case Backpressure.admit(acc.capacity) do
          {:ok, c, _} -> c
        end

      %{
        acc
        | running: Map.put(acc.running, ref, %{owner: owner, mon: mon, cancel_requested: false}),
          capacity: capacity
      }
    else
      # The owner could register or retire after the snapshot. Now it can no longer write.
      case :ets.lookup(acc.tid, ref) do
        [{^ref, ^owner, _, _, retired}]
        when retired in [:finished, {:finished, :exit_unconfirmed}] ->
          :ets.delete(acc.tid, ref)
          acc

        [{^ref, ^owner, submitter, nil, _}] ->
          :ets.delete(acc.tid, ref)
          notify(submitter, ref, Result.unknown(:owner_exit_before_registration, %{}))
          acc

        [{^ref, ^owner, submitter, os_pid, _}] when is_integer(os_pid) ->
          {:ok, capacity, _} = Backpressure.admit(acc.capacity)
          state_with_observer(%{acc | capacity: capacity}, ref, owner, submitter, os_pid)

        _ ->
          acc
      end
    end
  end

  defp settle_owner_row(acc, _unknown), do: acc

  defp notify(submitter, ref, result) when is_pid(submitter),
    do: send(submitter, {Elzoo.OsProcess, ref, result})

  defp notify(_submitter, _ref, _result), do: :ok

  defp run_hook(state, name) do
    case Map.get(state.config.test_hooks, name) do
      nil -> :ok
      fun -> fun.()
    end
  end
end
