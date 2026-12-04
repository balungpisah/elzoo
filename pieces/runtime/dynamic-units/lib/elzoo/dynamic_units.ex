# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DynamicUnits do
  @moduledoc "Bounded local identity and idle lifecycle over caller-owned OTP infrastructure."
  use GenServer
  alias Elzoo.DurableUnit

  def start_link(opts) do
    if Keyword.keyword?(opts) and
         Enum.all?(
           Keyword.keys(opts),
           &(&1 in [:registry, :supervisor, :unit_options, :idle_ms, :name])
         ) and
         is_atom(opts[:registry]) and not is_nil(opts[:registry]) and
         (is_pid(opts[:supervisor]) or
            (is_atom(opts[:supervisor]) and not is_nil(opts[:supervisor]))) and
         is_function(opts[:unit_options], 1) and is_integer(opts[:idle_ms]) and
         opts[:idle_ms] in 1..4_294_967_295 do
      GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
    else
      {:error, :invalid_options}
    end
  rescue
    ArgumentError -> {:error, :invalid_options}
  end

  # The 60,000 ms limit bounds the caller's wait; the directory itself waits for no start,
  # callback, first answer or route barrier (they run in per-call processes).
  @call_limit 60_000
  # A route's barrier, as before: DurableUnit.snapshot/2 with 5,000 ms.
  @route_barrier 5_000

  def start(server, identity), do: GenServer.call(server, {:start, identity}, @call_limit)
  def find(server, identity), do: GenServer.call(server, {:find, identity}, @call_limit)
  def stop(server, identity), do: GenServer.call(server, {:stop, identity}, @call_limit)

  def route(server, identity, message),
    do: GenServer.call(server, {:route, identity, message}, @call_limit)

  @doc false
  # Only the start MFA changes; OTP retains DurableUnit's transient/shutdown policy. The spec
  # names the directory, so a restart and a start whose starter died are both announced to it.
  def start_unit(directory, identity, generation, opts) do
    with {:ok, pid} = result <- DurableUnit.start_link(opts) do
      send(directory, {:unit_started, identity, generation, pid})
      result
    end
  end

  @impl true
  def init(opts) do
    registry = opts[:registry]
    supervisor = GenServer.whereis(opts[:supervisor])
    registry_pid = Process.whereis(registry)
    # Ordinary via-name resolution also rejects a duplicate-key Registry.
    :undefined = Registry.whereis_name({registry, make_ref()})
    true = is_pid(supervisor) and is_pid(registry_pid)
    true = node(supervisor) == node()
    [] = DynamicSupervisor.which_children(supervisor)
    Enum.each([registry_pid, supervisor], &Process.monitor/1)

    {:ok,
     %{
       registry: registry,
       supervisor: supervisor,
       infrastructure: [registry_pid, supervisor],
       available: true,
       unit_options: opts[:unit_options],
       idle_ms: opts[:idle_ms],
       entries: %{},
       # route ref => %{from, identity, unit, mref}: one per outstanding route barrier
       routes: %{}
     }}
  catch
    _, _ -> {:stop, :unavailable}
  end

  @impl true
  def handle_call(request, from, state) do
    identity = elem(request, 1)

    cond do
      not identity?(identity) ->
        {:reply, {:error, :invalid_identity}, state}

      match?({:route, _, _}, request) and not message?(elem(request, 2)) ->
        {:reply, {:error, :invalid_message}, state}

      not available?(state) ->
        {:reply, {:error, :unavailable}, %{state | available: false}}

      true ->
        try do
          case operate(request, from, state) do
            {:noreply, state} -> {:noreply, state}
            {reply, state} -> {:reply, reply, state}
          end
        rescue
          ArgumentError -> {:reply, {:error, :unavailable}, %{state | available: false}}
        catch
          :exit, _ -> {:reply, {:error, :unavailable}, %{state | available: false}}
        end
    end
  end

  ## Reports. Each helper report names its sender, and only the entry's current helper is heard,
  ## so a report of an earlier start, restart or reconciliation never acts on a later one.

  @impl true
  def handle_info({:start_child, helper, result}, state) do
    case helper_entry(state, helper) do
      {identity, %{phase: :starting, stage: :child} = entry} ->
        guarded(state, fn -> child_reported(state, identity, entry, result) end)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:start_barrier, helper, outcome}, state) do
    case helper_entry(state, helper) do
      {identity, %{phase: :starting, stage: :barrier} = entry} when outcome == :ok ->
        {:noreply, answered(state, identity, entry)}

      {identity, %{phase: :starting, stage: :barrier} = entry} ->
        # The Unit ended before its first answer; its DOWN decides the reply.
        demonitor_helper(entry)
        {:noreply, put_in(state.entries[identity], %{entry | helper: nil, helper_ref: nil})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:children, helper, children}, state) do
    case helper_entry(state, helper) do
      {identity, %{phase: :reconciling} = entry} ->
        demonitor_helper(entry)
        state = put_in(state.entries[identity], %{entry | helper: nil, helper_ref: nil})
        guarded(state, fn -> reconciled(state, identity, children) end)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:settled, helper}, state) do
    case helper_entry(state, helper) do
      {identity, %{phase: :settling} = entry} ->
        demonitor_helper(entry)
        state = put_in(state.entries[identity], %{entry | helper: nil, helper_ref: nil})
        guarded(state, fn -> settled(state, identity) end)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:route_done, ref, outcome}, state) do
    case Map.pop(state.routes, ref) do
      {nil, _} ->
        {:noreply, state}

      {route, routes} ->
        Process.demonitor(route.mref, [:flush])
        {:noreply, retire(%{state | routes: routes}, ref, route, outcome)}
    end
  end

  def handle_info({:unit_started, identity, generation, pid}, state) do
    case state.entries[identity] do
      %{generation: ^generation} = entry -> unit_started(state, identity, entry, pid)
      _ -> {:noreply, state}
    end
  end

  def handle_info({:idle, identity, generation, token}, state) do
    case state.entries[identity] do
      %{phase: :live, generation: ^generation, token: ^token, routes: [_ | _]} = entry ->
        # No idle expiry acts while a route barrier is outstanding.
        {:noreply, put_in(state.entries[identity], %{entry | timer: nil, expired: true})}

      %{phase: :live, generation: ^generation, token: ^token} ->
        if available?(state) do
          try do
            {_, state} = sleep(state, identity, nil)
            {:noreply, state}
          catch
            :exit, _ -> {:noreply, %{state | available: false}}
          end
        else
          {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    cond do
      pid in state.infrastructure ->
        # Infrastructure replacement requires a fresh subtree, never adoption.
        {:noreply, %{state | available: false}}

      found = Enum.find(state.entries, fn {_, e} -> e.ref == ref and e.pid == pid end) ->
        {identity, entry} = found
        unit_down(state, identity, entry, reason)

      found = Enum.find(state.entries, fn {_, e} -> e.helper_ref == ref end) ->
        {identity, entry} = found
        helper_down(state, identity, entry, reason)

      found = Enum.find(state.routes, fn {_, r} -> r.mref == ref end) ->
        # A route worker that ended before reporting: delivery is uncertain.
        {route_ref, route} = found
        # Answers a caller the worker had not answered (a late reply to an answered call is
        # dropped by its alias); a delivery whose caller gave up has no one to answer.
        if route.from, do: GenServer.reply(route.from, {:indeterminate, :delivery})

        {:noreply,
         retire(%{state | routes: Map.delete(state.routes, route_ref)}, route_ref, route, :exit)}

      found =
          Enum.find(state.entries, fn {_, e} ->
            Enum.any?(e.waiters ++ e.cancel, fn {_, _, m} -> m == ref end)
          end) ->
        # A waiting caller is gone: its reply address goes, its pending work stays.
        {identity, entry} = found

        entry = %{
          entry
          | waiters: unaddress(entry.waiters, ref),
            cancel: unaddress(entry.cancel, ref)
        }

        {:noreply, put_in(state.entries[identity], entry)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  ## Calls

  defp operate({:find, identity}, _, state) do
    case locate(state, identity) do
      {{:live, pid}, state} -> {{:ok, pid}, state}
      {:absent, state} -> {:not_found, state}
      {_, state} -> {{:error, :busy}, state}
    end
  end

  defp operate({:start, identity}, from, state) do
    case locate(state, identity) do
      {{:live, pid}, state} ->
        {{:ok, pid}, refresh(state, identity)}

      {:starting, state} ->
        entry = state.entries[identity]

        if entry.cancel == [],
          do:
            {:noreply, put_in(state.entries[identity].waiters, join(entry.waiters, from, :start))},
          else: {{:error, :busy}, state}

      {:absent, state} ->
        {:noreply, begin_start(state, identity, from, :start)}

      {_, state} ->
        {{:error, :busy}, state}
    end
  end

  defp operate({:stop, identity}, from, state), do: sleep(state, identity, from)

  defp operate({:route, identity, message}, from, state) do
    case locate(state, identity) do
      {{:live, pid}, state} -> {:noreply, send_route(state, identity, pid, from, message)}
      {:absent, state} -> {:noreply, begin_start(state, identity, from, {:route, message})}
      # Starting, reconciling or uncertain: refuse before any send.
      {_, state} -> {{:error, :busy}, state}
    end
  end

  # Waiting work is a record {reply address, kind, caller monitor}: a waiting start (:start),
  # a pending routed delivery ({:route, message}) or a pending stop (:stop). The directory
  # monitors each caller. A caller that is gone, or that asks again, leaves no reply address:
  # its start is forgotten, while a routed delivery or a stop it asked for still happens.
  defp join(records, {pid, _} = from, kind) do
    records = Enum.flat_map(records, &if(caller(&1) == pid, do: unaddressed(&1), else: [&1]))
    # An addressed stop is the pending stop: an unaddressed one adds nothing.
    records =
      if kind == :stop, do: Enum.reject(records, &match?({nil, :stop, nil}, &1)), else: records

    records ++ [{from, kind, Process.monitor(pid)}]
  end

  defp caller({{pid, _}, _, _}), do: pid
  defp caller(_), do: nil

  defp unaddressed({_, kind, mref}) do
    if mref, do: Process.demonitor(mref, [:flush])

    case kind do
      :start -> []
      # One pending stop is enough; a delivery is its own work.
      :stop -> [{nil, :stop, nil}]
      {:route, _} -> [{nil, kind, nil}]
    end
  end

  defp unaddress(records, mref) do
    {gone, kept} = Enum.split_with(records, fn {_, _, m} -> m == mref end)
    records = kept ++ Enum.flat_map(gone, &unaddressed/1)
    {stops, rest} = Enum.split_with(records, &match?({nil, :stop, nil}, &1))
    if Enum.any?(rest, &match?({_, :stop, _}, &1)), do: rest, else: rest ++ Enum.take(stops, 1)
  end

  defp answer(records, reply) do
    for {from, _kind, mref} <- records do
      if mref, do: Process.demonitor(mref, [:flush])
      if from, do: GenServer.reply(from, reply)
    end

    :ok
  end

  ## Starting

  # The directory records the identity as starting and spawns one per-start process, which it
  # monitors and does not link. That process runs the callback and start_child/2, reports, and
  # on the directory's go runs the first-answer barrier.
  defp begin_start(state, identity, {pid, _} = from, kind) do
    generation = make_ref()
    directory = self()
    %{unit_options: callback, registry: registry, supervisor: supervisor} = state

    {helper, helper_ref} =
      spawn_monitor(fn ->
        starter(directory, identity, generation, callback, registry, supervisor)
      end)

    entry = %{
      phase: :starting,
      stage: :child,
      generation: generation,
      pid: nil,
      ref: nil,
      helper: helper,
      helper_ref: helper_ref,
      timer: nil,
      token: nil,
      terminal: false,
      expired: false,
      waiters: [{from, kind, Process.monitor(pid)}],
      cancel: [],
      routes: []
    }

    put_in(state.entries[identity], entry)
  end

  @doc false
  def starter(directory, identity, generation, callback, registry, supervisor) do
    # The starter ends with the directory, and after its report with the Unit.
    directory_ref = Process.monitor(directory)

    # A failing callback is translated here, never logged or returned verbatim.
    result =
      try do
        opts = callback.(identity)

        true =
          Keyword.keyword?(opts) and not Keyword.has_key?(opts, :name) and
            not Keyword.has_key?(opts, :stream)

        opts = opts ++ [stream: identity, name: {:via, Registry, {registry, identity}}]

        spec = %{
          DurableUnit.child_spec(opts)
          | start: {__MODULE__, :start_unit, [directory, identity, generation, opts]}
        }

        case DynamicSupervisor.start_child(supervisor, spec) do
          {:ok, pid} -> {:ok, pid}
          {:error, :max_children} -> {:error, :capacity}
          _ -> {:error, :start_failed}
        end
      catch
        _, _ -> {:error, :start_failed}
      end

    send(directory, {:start_child, self(), result})

    with {:ok, pid} <- result do
      unit_ref = Process.monitor(pid)

      receive do
        :barrier -> barrier(directory, pid)
        {:DOWN, ^unit_ref, :process, _, _} -> :ok
        {:DOWN, ^directory_ref, :process, _, _} -> :ok
      end
    end
  end

  @doc false
  def barrier(directory, pid) do
    outcome =
      try do
        DurableUnit.snapshot(pid, :infinity)
        :ok
      catch
        :exit, _ -> :exit
      end

    send(directory, {:start_barrier, self(), outcome})
  end

  defp child_reported(state, identity, entry, {:ok, pid}) do
    if entry.cancel != [] do
      # A stop came while the callback or start_child/2 was in flight.
      stop_child(state, identity, entry.generation, pid)
      kill_helper(entry)
      drop(state, identity)
    else
      entry = watch(entry, pid)
      send(entry.helper, :barrier)
      put_in(state.entries[identity], %{entry | stage: :barrier})
    end
  end

  defp child_reported(state, identity, entry, {:error, reason}) do
    reason =
      cond do
        # A start cancelled by a stop is busy, whatever its child start then reported.
        entry.cancel != [] -> :busy
        reason == :start_failed and not available?(state) -> :unavailable
        true -> reason
      end

    demonitor_helper(entry)
    drop(state, identity, {:error, reason})
  end

  # Stops a child of this admission and any replacement the supervisor announced before it
  # answered: the announcement comes from the supervisor, so it is in this mailbox already.
  defp stop_child(state, identity, generation, pid) do
    _ = DynamicSupervisor.terminate_child(state.supervisor, pid)

    receive do
      {:unit_started, ^identity, ^generation, next} -> stop_child(state, identity, generation, next)
    after
      0 -> :ok
    end
  end

  # The first answer arrived: the identity is live, waiting starts get the pid, waiting routes
  # send through route processes, and the idle deadline is armed.
  defp answered(state, identity, entry) do
    demonitor_helper(entry)
    waiters = entry.waiters

    entry = %{
      entry
      | phase: :live,
        stage: nil,
        helper: nil,
        helper_ref: nil,
        waiters: []
    }

    state = put_in(state.entries[identity], entry)

    state =
      Enum.reduce(waiters, state, fn
        {from, :start, mref}, state ->
          if mref, do: Process.demonitor(mref, [:flush])
          if from, do: GenServer.reply(from, {:ok, entry.pid})
          state

        {from, {:route, message}, mref}, state ->
          # A routed delivery happens even when its caller no longer waits.
          if mref, do: Process.demonitor(mref, [:flush])
          send_route(state, identity, entry.pid, from, message)
      end)

    refresh(state, identity)
  end

  defp unit_started(state, identity, entry, pid) do
    cond do
      entry.pid == pid ->
        {:noreply, state}

      entry.phase == :settling ->
        # The dead starter's child: stopped; the settlement then answers the stops.
        guarded(state, fn ->
          stop_child(state, identity, entry.generation, pid)
          state
        end)

      entry.cancel != [] ->
        # A cancelled start: its child is stopped when it is announced, whatever the starter
        # reports later (the supervisor has finished that start_child/2 by now).
        guarded(state, fn ->
          stop_child(state, identity, entry.generation, pid)
          kill_helper(entry)
          drop(state, identity)
        end)

      entry.phase == :starting and entry.stage == :child and entry.pid == nil ->
        # The announcement came before the per-start report: watch the child now.
        {:noreply, put_in(state.entries[identity], watch(entry, pid))}

      available?(state) and (not Process.alive?(pid) or registered?(state, identity, pid)) ->
        # A supervisor restart: a new incarnation that starts with a barrier of its own. The
        # previous incarnation ended abnormally (a restart follows only that), so what waited
        # on its first answer is busy, and its outstanding routes stay its own.
        kill_helper(entry)
        clear_unit(entry)
        reply_waiters(entry, {:error, :busy})
        directory = self()
        {helper, helper_ref} = spawn_monitor(fn -> barrier(directory, pid) end)

        entry = %{
          watch(%{entry | pid: nil, ref: nil}, pid)
          | phase: :starting,
            stage: :barrier,
            helper: helper,
            helper_ref: helper_ref,
            timer: nil,
            token: nil,
            terminal: false,
            expired: false,
            waiters: [],
            routes: []
        }

        {:noreply, put_in(state.entries[identity], entry)}

      true ->
        {:noreply, state}
    end
  end

  defp unit_down(state, identity, entry, reason) do
    terminal = reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)
    entry = %{entry | terminal: terminal}

    cond do
      entry.phase == :settling ->
        # The settlement decides. The pid stays known: the supervisor may not have processed
        # its exit yet, and the settlement stops it through the supervisor.
        {:noreply, put_in(state.entries[identity], %{entry | ref: nil})}

      entry.phase == :starting and reason == :noproc ->
        # The Unit ended before this monitor: its reason is unknown here, so the supervisor's
        # view decides (gone is a failed start; a restart or a remaining child is busy).
        reconcile(state, identity, release_helper(entry))

      entry.phase == :starting and terminal ->
        {:noreply,
         drop(
           put_in(state.entries[identity], release_helper(entry)),
           identity,
           {:error, :start_failed}
         )}

      entry.phase == :starting ->
        reply_waiters(entry, {:error, :busy})
        reconcile(state, identity, %{release_helper(entry) | waiters: []})

      true ->
        reconcile(state, identity, entry)
    end
  end

  # A Unit's exit is reconciled outside the directory: a helper reads the supervisor's
  # children, so a restart whose init runs inside the supervisor holds no other identity.
  defp reconcile(state, identity, entry) do
    if entry.timer, do: Process.cancel_timer(entry.timer)
    supervisor = state.supervisor
    directory = self()

    {helper, helper_ref} =
      spawn_monitor(fn ->
        children =
          try do
            DynamicSupervisor.which_children(supervisor)
          catch
            :exit, _ -> :unavailable
          end

        send(directory, {:children, self(), children})
      end)

    entry = %{
      entry
      | phase: :reconciling,
        stage: nil,
        helper: helper,
        helper_ref: helper_ref,
        timer: nil,
        token: nil
    }

    {:noreply, put_in(state.entries[identity], entry)}
  end

  # A starting entry's helper: a starter in its child stage is only forgotten (it ends by itself
  # once its Unit or the directory is gone); a barrier helper is killed.
  defp release_helper(entry) do
    kill_helper(entry)
    %{entry | helper: nil, helper_ref: nil}
  end

  defp reconciled(state, _identity, :unavailable), do: %{state | available: false}

  defp reconciled(state, identity, children) do
    entry = state.entries[identity]

    case decide(state, identity, entry, children) do
      :absent ->
        drop(state, identity, {:error, :start_failed})

      _ ->
        reply_waiters(entry, {:error, :busy})
        # As before a DOWN: the entry stays with its last pid until a restart announces itself
        # or a later call finds it absent. Its idle deadline is armed again, so an entry kept
        # because the supervisor had not yet processed a terminal exit is read again at expiry.
        state = put_in(state.entries[identity], %{entry | phase: :live, waiters: []})
        refresh(state, identity)
    end
  end

  defp helper_down(state, identity, entry, reason) do
    cond do
      reason == :normal ->
        {:noreply, state}

      entry.phase == :starting and entry.stage == :child ->
        # The starter died while its start_child/2 may have been in flight: the start is
        # uncertain until the supervisor has answered once more, then the Registry shows the
        # child it started, if any.
        reply_waiters(entry, {:error, :busy})
        {:noreply, settle(state, identity, %{entry | waiters: []})}

      entry.phase == :starting ->
        # A barrier helper lost while its Unit may live: a new one.
        directory = self()
        pid = entry.pid
        {helper, helper_ref} = spawn_monitor(fn -> barrier(directory, pid) end)

        {:noreply,
         put_in(state.entries[identity], %{entry | helper: helper, helper_ref: helper_ref})}

      entry.phase == :reconciling ->
        reconcile(state, identity, entry)

      entry.phase == :settling ->
        {:noreply, settle(state, identity, entry)}

      true ->
        {:noreply, state}
    end
  end

  defp settle(state, identity, entry) do
    supervisor = state.supervisor
    directory = self()

    {helper, helper_ref} =
      spawn_monitor(fn ->
        try do
          # Answered after every earlier request to the supervisor, the dead starter's included.
          DynamicSupervisor.count_children(supervisor)
        catch
          :exit, _ -> :ok
        end

        send(directory, {:settled, self()})
      end)

    entry = %{entry | phase: :settling, stage: nil, helper: helper, helper_ref: helper_ref}
    put_in(state.entries[identity], entry)
  end

  # The supervisor has answered after the dead starter's request, so it has announced any child
  # it started. Every child of this admission the directory knows of, and the registered one,
  # is stopped through the supervisor: a child that died but whose exit the supervisor has not
  # processed yet is either removed with its spec or announced again and stopped. Then the
  # waiting stops are answered.
  defp settled(state, identity) do
    entry = state.entries[identity]
    generation = entry.generation

    known =
      receive do
        {:unit_started, ^identity, ^generation, pid} -> [pid]
      after
        0 -> []
      end

    registered =
      case Registry.whereis_name({state.registry, identity}) do
        pid when is_pid(pid) -> [pid]
        :undefined -> []
      end

    for pid <- Enum.uniq(Enum.filter([entry.pid | known ++ registered], &is_pid/1)),
        do: stop_child(state, identity, generation, pid)

    drop(state, identity)
  end

  ## Routes

  # A route process sends the message and runs the barrier, so sender and barrier caller are one
  # process and OTP same-sender ordering still holds. It answers its caller when the barrier
  # ends, then reports; the directory, which monitors it, retires the route on the report or on
  # its exit (answering an unanswered caller as indeterminate).
  defp send_route(state, identity, pid, from, message) do
    ref = make_ref()
    directory = self()

    {_, mref} =
      spawn_monitor(fn ->
        send(pid, message)

        outcome =
          try do
            # Same-sender ordering, not application acceptance or durable delivery.
            DurableUnit.snapshot(pid, @route_barrier)
            :ok
          catch
            :exit, _ -> :exit
          end

        if from,
          do:
            GenServer.reply(
              from,
              if(outcome == :ok, do: {:ok, :routed}, else: {:indeterminate, :delivery})
            )

        send(directory, {:route_done, ref, outcome})
      end)

    route = %{from: from, identity: identity, unit: pid, mref: mref}
    state = %{state | routes: Map.put(state.routes, ref, route)}
    update_in(state.entries[identity].routes, &[ref | &1])
  end

  # Only a completed barrier of the Unit that is still live refreshes the deadline; a failed
  # or stale one may let a deferred expiry act, and changes nothing else.
  defp retire(state, ref, route, outcome) do
    entry = state.entries[route.identity]

    cond do
      entry == nil ->
        state

      # A route of an earlier incarnation decides nothing for the current one.
      ref not in entry.routes ->
        state

      entry.phase == :live ->
        entry = %{entry | routes: List.delete(entry.routes, ref)}
        state = put_in(state.entries[route.identity], entry)

        cond do
          outcome == :ok and entry.pid == route.unit -> refresh(state, route.identity)
          # An expiry deferred by this incarnation's routes acts once the last is retired,
          # unless a completed barrier has refreshed the deadline since.
          entry.routes == [] and entry.expired -> arm_now(state, route.identity)
          true -> state
        end

      true ->
        put_in(state.entries[route.identity], %{entry | routes: List.delete(entry.routes, ref)})
    end
  end

  ## Stopping

  defp sleep(state, identity, from) do
    case locate(state, identity) do
      {:absent, state} ->
        {:ok, state}

      {:starting, state} ->
        stop_starting(state, identity, state.entries[identity], from)

      {:settling, state} when from != nil ->
        entry = state.entries[identity]

        {:noreply,
         put_in(state.entries[identity], %{entry | cancel: join(entry.cancel, from, :stop)})}

      {{:live, pid}, state} ->
        case DynamicSupervisor.terminate_child(state.supervisor, pid) do
          :ok ->
            {:ok, drop(state, identity)}

          {:error, :not_found} ->
            # The supervisor may already have replaced this PID. Never claim
            # that its absence also stopped the replacement.
            case locate(state, identity) do
              {:absent, state} -> {:ok, state}
              {_, state} -> {{:error, :busy}, state}
            end
        end

      {_, state} ->
        {{:error, :busy}, state}
    end
  end

  # A stop of a starting identity. The directory never kills a starter whose callback or
  # start_child/2 may be in flight: it marks the start cancelled, and the starter's report
  # stops the child. With the first-answer barrier running, it stops the child now.
  defp stop_starting(state, identity, entry, from) do
    cond do
      from == nil ->
        {{:error, :busy}, state}

      entry.stage == :child and entry.pid == nil ->
        {:noreply,
         put_in(state.entries[identity], %{entry | cancel: join(entry.cancel, from, :stop)})}

      true ->
        entry = %{entry | cancel: join(entry.cancel, from, :stop)}
        stop_child(state, identity, entry.generation, entry.pid)
        kill_helper(entry)
        {:noreply, drop(put_in(state.entries[identity], entry), identity)}
    end
  end

  defp locate(state, identity) do
    case state.entries[identity] do
      nil ->
        if Registry.whereis_name({state.registry, identity}) == :undefined,
          do: {:absent, state},
          else: {:busy, state}

      %{phase: phase} when phase in [:starting, :settling] ->
        {phase, state}

      # A reconciling entry (its Unit has exited; a helper reads the supervisor's children) is
      # read here directly, as a live one is: a call about this identity waits for the
      # supervisor as before, while the DOWN itself held no other identity.

      entry ->
        children = DynamicSupervisor.which_children(state.supervisor)

        # The supervisor sends startup notifications before its snapshot reply.
        # Reconcile this admission, every announcement in order, before deciding that its spec
        # disappeared.
        state = announced(state, identity, entry.generation)

        entry = state.entries[identity]

        case entry && decide(state, identity, entry, children) do
          nil ->
            {:absent, state}

          {:live, pid} ->
            {{:live, pid}, state}

          :absent when entry.phase == :reconciling ->
            {:absent, drop(state, identity, {:error, :start_failed})}

          :absent ->
            {:absent, drop(state, identity)}

          :busy when entry.phase in [:starting, :settling] ->
            {entry.phase, state}

          :busy ->
            {:busy, state}
        end
    end
  end

  defp announced(state, identity, generation) do
    receive do
      {:unit_started, ^identity, ^generation, _} = notification ->
        {:noreply, state} = handle_info(notification, state)
        announced(state, identity, generation)
    after
      0 -> state
    end
  end

  defp decide(state, identity, entry, children) do
    cond do
      entry.phase == :live and is_pid(entry.pid) and Process.alive?(entry.pid) and
        registered?(state, identity, entry.pid) and
          Enum.any?(children, &(elem(&1, 1) == entry.pid)) ->
        {:live, entry.pid}

      Registry.whereis_name({state.registry, identity}) == :undefined and
          not Enum.any?(children, fn child ->
            pid = elem(child, 1)

            # Only a nonterminal admission can have an unlearned replacement.
            pid == entry.pid or (pid == :restarting and not entry.terminal) or
                (not entry.terminal and is_pid(pid) and
                   not Enum.any?(state.entries, fn {_, e} -> e.pid == pid end))
          end) ->
        :absent

      true ->
        :busy
    end
  end

  ## Entries

  defp helper_entry(state, helper) do
    Enum.find(state.entries, fn {_, e} -> e.helper == helper end)
  end

  defp watch(entry, pid) do
    if entry.pid == pid, do: entry, else: %{entry | pid: pid, ref: Process.monitor(pid)}
  end

  defp reply_waiters(entry, reply), do: answer(entry.waiters, reply)

  defp demonitor_helper(entry) do
    if entry.helper_ref, do: Process.demonitor(entry.helper_ref, [:flush])
  end

  # Kills a helper that is not a starter in its child stage (whose start_child/2 may be in
  # flight; that one ends by itself once its Unit or the directory is gone).
  defp kill_helper(entry) do
    demonitor_helper(entry)

    unless entry.phase == :starting and entry.stage == :child,
      do: kill(entry.helper)
  end

  defp kill(nil), do: :ok
  defp kill(pid), do: Process.exit(pid, :kill)

  defp clear_unit(entry) do
    if entry.ref, do: Process.demonitor(entry.ref, [:flush])
    if entry.timer, do: Process.cancel_timer(entry.timer)
  end

  defp guarded(state, fun) do
    if available?(state) do
      try do
        {:noreply, fun.()}
      catch
        :exit, _ -> {:noreply, %{state | available: false}}
      end
    else
      {:noreply, state}
    end
  end

  defp refresh(state, identity) do
    entry = state.entries[identity]
    if entry.timer, do: Process.cancel_timer(entry.timer)
    token = make_ref()
    deadline = System.monotonic_time(:millisecond) + state.idle_ms

    timer =
      Process.send_after(self(), {:idle, identity, entry.generation, token}, deadline, abs: true)

    put_in(state.entries[identity], %{entry | timer: timer, token: token, expired: false})
  end

  defp arm_now(state, identity) do
    entry = state.entries[identity]
    token = make_ref()
    send(self(), {:idle, identity, entry.generation, token})
    put_in(state.entries[identity], %{entry | timer: nil, token: token, expired: false})
  end

  # Removes an identity's entry, the one place that answers what still waits on it: stops get
  # :ok (the identity is gone), starts and routes get `waiting` (busy unless said otherwise).
  defp drop(state, identity, waiting \\ {:error, :busy}) do
    entry = state.entries[identity]
    clear_unit(entry)
    answer(entry.cancel, :ok)
    reply_waiters(entry, waiting)
    %{state | entries: Map.delete(state.entries, identity)}
  end

  defp registered?(state, identity, pid),
    do: Registry.lookup(state.registry, identity) == [{pid, nil}]

  defp available?(state), do: state.available and Enum.all?(state.infrastructure, &Process.alive?/1)

  defp identity?(id),
    do:
      is_binary(id) and byte_size(id) in 1..160 and String.valid?(id) and
        not String.contains?(id, <<0>>)

  defp message?({:durable_unit_input, id, _}), do: identity?(id)
  defp message?(_), do: false
end
