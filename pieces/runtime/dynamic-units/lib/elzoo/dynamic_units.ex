# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DynamicUnits do
  @moduledoc "Bounded local identity and idle lifecycle over caller-owned OTP infrastructure."
  use GenServer
  alias Elzoo.DurableUnit

  @allowed_options [:registry, :supervisor, :unit_options, :idle_ms, :name]

  def start_link(opts) do
    if valid_options?(opts) do
      GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
    else
      {:error, :invalid_options}
    end
  rescue
    ArgumentError -> {:error, :invalid_options}
  end

  defp valid_options?(opts) do
    valid_keyword_opts?(opts, @allowed_options) and valid_server_name?(opts) and
      plain_atom?(opts[:registry]) and
      (is_pid(opts[:supervisor]) or plain_atom?(opts[:supervisor])) and
      is_function(opts[:unit_options], 1) and is_integer(opts[:idle_ms]) and
      opts[:idle_ms] in 1..4_294_967_295
  end

  defp valid_keyword_opts?(opts, allowed) do
    is_list(opts) and proper_list?(opts) and Keyword.keyword?(opts) and
      unique_keys?(opts) and Enum.all?(Keyword.keys(opts), &(&1 in allowed))
  end

  defp unique_keys?(opts) do
    keys = Keyword.keys(opts)
    length(keys) == length(Enum.uniq(keys))
  end

  defp valid_server_name?(opts) do
    case Keyword.fetch(opts, :name) do
      :error -> true
      {:ok, nil} -> true
      {:ok, name} when is_atom(name) and not is_boolean(name) -> true
      {:ok, {:global, _}} -> true
      {:ok, {:via, mod, _}} when is_atom(mod) and mod not in [nil, true, false] -> true
      _ -> false
    end
  end

  defp plain_atom?(term), do: is_atom(term) and term not in [nil, true, false]

  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_), do: false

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

  # Bounded retries for non-normal helper exits so a persistently failing helper
  # fails closed instead of looping indefinitely.
  @max_helper_retries 3

  @impl true
  def init(opts) do
    if valid_options?(opts), do: initialize(opts), else: {:stop, :invalid_options}
  end

  defp initialize(opts) do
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
       routes: %{},
       # O(1) reverse indexes for monitor refs, helper pids, and unit pids
       monitors: %{},
       helpers: %{},
       pids: %{}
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
        {:reply, {:error, :unavailable}, mark_unavailable(state)}

      true ->
        try do
          case operate(request, from, state) do
            {:noreply, state} -> {:noreply, state}
            {reply, state} -> {:reply, reply, state}
          end
        rescue
          ArgumentError -> {:reply, {:error, :unavailable}, mark_unavailable(state)}
        catch
          :exit, _ -> {:reply, {:error, :unavailable}, mark_unavailable(state)}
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

      {identity, %{phase: :starting, stage: :barrier}} ->
        # The Unit ended before its first answer; its DOWN decides the reply.
        state = clear_helper(state, identity, false)
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:children, helper, children}, state) do
    case helper_entry(state, helper) do
      {identity, %{phase: :reconciling}} ->
        state = clear_helper(state, identity, false)
        guarded(state, fn -> reconciled(state, identity, children) end)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:settled, helper}, state) do
    case helper_entry(state, helper) do
      {identity, %{phase: :settling}} ->
        state = clear_helper(state, identity, false)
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
        monitors = Map.delete(state.monitors, route.mref)
        {:noreply, retire(%{state | routes: routes, monitors: monitors}, ref, route, outcome)}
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
          rescue
            ArgumentError -> {:noreply, mark_unavailable(state)}
          catch
            :exit, _ -> {:noreply, mark_unavailable(state)}
          end
        else
          {:noreply, mark_unavailable(state)}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    if pid in state.infrastructure do
      # Infrastructure replacement requires a fresh subtree, never adoption.
      {:noreply, mark_unavailable(state)}
    else
      case Map.pop(state.monitors, ref) do
        {{:unit, identity}, monitors} ->
          state = %{state | monitors: monitors}

          case state.entries[identity] do
            %{ref: ^ref, pid: ^pid} = entry -> unit_down(state, identity, entry, reason)
            _ -> {:noreply, state}
          end

        {{:helper, identity}, monitors} ->
          state = %{state | monitors: monitors}

          case state.entries[identity] do
            %{helper_ref: ^ref} = entry ->
              helpers = Map.delete(state.helpers, entry.helper)
              entry = %{entry | helper: nil, helper_ref: nil}
              state = %{state | helpers: helpers} |> put_in([:entries, identity], entry)
              helper_down(state, identity, entry, reason)

            _ ->
              {:noreply, state}
          end

        {{:route, route_ref}, monitors} ->
          state = %{state | monitors: monitors}

          case Map.pop(state.routes, route_ref) do
            {nil, _} ->
              {:noreply, state}

            {route, routes} ->
              # A route worker that ended before reporting: delivery is uncertain.
              if route.from, do: GenServer.reply(route.from, {:indeterminate, :delivery})
              {:noreply, retire(%{state | routes: routes}, route_ref, route, :exit)}
          end

        {{:waiter, identity}, monitors} ->
          state = %{state | monitors: monitors}

          case state.entries[identity] do
            nil ->
              {:noreply, state}

            entry ->
              {waiters, state} = unaddress(state, entry.waiters, ref)
              {cancel, state} = unaddress(state, entry.cancel, ref)
              entry = %{entry | waiters: waiters, cancel: cancel}
              {:noreply, put_in(state.entries[identity], entry)}
          end

        {nil, _} ->
          {:noreply, state}
      end
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  ## Calls

  defp operate({:find, identity}, _, state) do
    case locate(state, identity) do
      {{:live, pid}, state} -> {{:ok, pid}, state}
      {:absent, state} -> {:not_found, state}
      {:unavailable, state} -> {{:error, :unavailable}, state}
      {_, state} -> {{:error, :busy}, state}
    end
  end

  defp operate({:start, identity}, from, state) do
    case locate(state, identity) do
      {{:live, pid}, state} ->
        {{:ok, pid}, refresh(state, identity)}

      {:starting, state} ->
        entry = state.entries[identity]

        if entry.cancel == [] do
          {waiters, state} = join(state, identity, entry.waiters, from, :start)
          {:noreply, put_in(state.entries[identity].waiters, waiters)}
        else
          {{:error, :busy}, state}
        end

      {:absent, state} ->
        {:noreply, begin_start(state, identity, from, :start)}

      {:unavailable, state} ->
        {{:error, :unavailable}, state}

      {_, state} ->
        {{:error, :busy}, state}
    end
  end

  defp operate({:stop, identity}, from, state), do: sleep(state, identity, from)

  defp operate({:route, identity, message}, from, state) do
    case locate(state, identity) do
      {{:live, pid}, state} -> {:noreply, send_route(state, identity, pid, from, message)}
      {:absent, state} -> {:noreply, begin_start(state, identity, from, {:route, message})}
      {:unavailable, state} -> {{:error, :unavailable}, state}
      # Starting, reconciling or uncertain: refuse before any send.
      {_, state} -> {{:error, :busy}, state}
    end
  end

  # Waiting work is a record {reply address, kind, caller monitor}: a waiting start (:start),
  # a pending routed delivery ({:route, message}) or a pending stop (:stop). The directory
  # monitors each caller. A caller that is gone, or that asks again, leaves no reply address:
  # its start is forgotten, while a routed delivery or a stop it asked for still happens.
  defp join(state, identity, records, {pid, _} = from, kind) do
    {records, state} =
      Enum.reduce(records, {[], state}, fn rec, {acc, st} ->
        if caller(rec) == pid do
          {items, st} = unaddressed(st, rec)
          {Enum.reverse(items) ++ acc, st}
        else
          {[rec | acc], st}
        end
      end)

    records = Enum.reverse(records)
    # An addressed stop is the pending stop: an unaddressed one adds nothing.
    records =
      if kind == :stop, do: Enum.reject(records, &match?({nil, :stop, nil}, &1)), else: records

    mref = Process.monitor(pid)
    state = put_in(state.monitors[mref], {:waiter, identity})
    {records ++ [{from, kind, mref}], state}
  end

  defp caller({{pid, _}, _, _}), do: pid
  defp caller(_), do: nil

  defp unaddressed(state, {_, kind, mref}) do
    state =
      if mref do
        Process.demonitor(mref, [:flush])
        %{state | monitors: Map.delete(state.monitors, mref)}
      else
        state
      end

    items =
      case kind do
        :start -> []
        # One pending stop is enough; a delivery is its own work.
        :stop -> [{nil, :stop, nil}]
        {:route, _} -> [{nil, kind, nil}]
      end

    {items, state}
  end

  defp unaddress(state, records, mref) do
    {gone, kept} = Enum.split_with(records, fn {_, _, m} -> m == mref end)

    {unaddr, state} =
      Enum.reduce(gone, {[], state}, fn rec, {acc, st} ->
        {items, st} = unaddressed(st, rec)
        {acc ++ items, st}
      end)

    records = kept ++ unaddr
    {stops, rest} = Enum.split_with(records, &match?({nil, :stop, nil}, &1))

    result =
      if Enum.any?(rest, &match?({_, :stop, _}, &1)), do: rest, else: rest ++ Enum.take(stops, 1)

    {result, state}
  end

  defp answer(state, records, reply) do
    Enum.reduce(records, state, fn {from, _kind, mref}, st ->
      st =
        if mref do
          Process.demonitor(mref, [:flush])
          %{st | monitors: Map.delete(st.monitors, mref)}
        else
          st
        end

      if from, do: GenServer.reply(from, reply)
      st
    end)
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

    wref = Process.monitor(pid)

    entry = %{
      phase: :starting,
      stage: :child,
      generation: generation,
      pid: nil,
      ref: nil,
      helper: helper,
      helper_ref: helper_ref,
      helper_retries: 0,
      timer: nil,
      token: nil,
      terminal: false,
      expired: false,
      waiters: [{from, kind, wref}],
      cancel: [],
      routes: []
    }

    state
    |> put_in([:entries, identity], entry)
    |> put_in([:helpers, helper], identity)
    |> put_in([:monitors, helper_ref], {:helper, identity})
    |> put_in([:monitors, wref], {:waiter, identity})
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
      state = clear_helper(state, identity, true)
      drop(state, identity)
    else
      state = watch_unit(state, identity, pid)
      entry = state.entries[identity]
      send(entry.helper, :barrier)
      put_in(state.entries[identity], %{entry | stage: :barrier, helper_retries: 0})
    end
  end

  defp child_reported(state, identity, entry, {:error, reason}) do
    # A start cancelled by a stop is busy, whatever its child start then reported.
    reason = if entry.cancel != [], do: :busy, else: reason

    state = clear_helper(state, identity, false)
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
    state = clear_helper(state, identity, false)
    waiters = entry.waiters
    entry = state.entries[identity]

    entry = %{
      entry
      | phase: :live,
        stage: nil,
        helper_retries: 0,
        waiters: []
    }

    state = put_in(state.entries[identity], entry)

    state =
      Enum.reduce(waiters, state, fn
        {from, :start, mref}, st ->
          st = demonitor_waiter(st, mref)
          if from, do: GenServer.reply(from, {:ok, entry.pid})
          st

        {from, {:route, message}, mref}, st ->
          # A routed delivery happens even when its caller no longer waits.
          st = demonitor_waiter(st, mref)
          send_route(st, identity, entry.pid, from, message)
      end)

    refresh(state, identity)
  end

  defp demonitor_waiter(state, nil), do: state

  defp demonitor_waiter(state, mref) do
    Process.demonitor(mref, [:flush])
    %{state | monitors: Map.delete(state.monitors, mref)}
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
          state = clear_helper(state, identity, true)
          drop(state, identity)
        end)

      entry.phase == :starting and entry.stage == :child and entry.pid == nil ->
        # The announcement came before the per-start report: watch the child now.
        {:noreply, watch_unit(state, identity, pid)}

      not available?(state) ->
        {:noreply, mark_unavailable(state)}

      true ->
        # A supervisor restart (the pid is dead, or the registered one), checked against the
        # Registry: a lost Registry is the unavailable path, as in guarded/2.
        case restarted?(state, identity, pid) do
          true -> restart_unit(state, identity, entry, pid)
          false -> {:noreply, state}
          :unavailable -> {:noreply, mark_unavailable(state)}
        end
    end
  end

  defp restart_unit(state, identity, entry, pid) do
    # A supervisor restart: a new incarnation that starts with a barrier of its own. The
    # previous incarnation ended abnormally (a restart follows only that), so what waited
    # on its first answer is busy, and its outstanding routes stay its own.
    state = clear_helper(state, identity, true)
    state = clear_unit(state, identity, true)
    state = answer(state, entry.waiters, {:error, :busy})
    directory = self()
    {helper, helper_ref} = spawn_monitor(fn -> barrier(directory, pid) end)

    state = watch_unit(state, identity, pid)
    updated = state.entries[identity]

    updated = %{
      updated
      | phase: :starting,
        stage: :barrier,
        helper: helper,
        helper_ref: helper_ref,
        helper_retries: 0,
        timer: nil,
        token: nil,
        terminal: false,
        expired: false,
        waiters: [],
        routes: []
    }

    state =
      state
      |> put_in([:entries, identity], updated)
      |> put_in([:helpers, helper], identity)
      |> put_in([:monitors, helper_ref], {:helper, identity})

    {:noreply, state}
  end

  defp unit_down(state, identity, entry, reason) do
    terminal = reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)
    entry = %{entry | terminal: terminal, ref: nil}
    state = put_in(state.entries[identity], entry)

    cond do
      entry.phase == :settling ->
        # The settlement decides. The pid stays known: the supervisor may not have processed
        # its exit yet, and the settlement stops it through the supervisor.
        {:noreply, state}

      entry.phase == :starting and reason == :noproc ->
        # The Unit ended before this monitor: its reason is unknown here, so the supervisor's
        # view decides (gone is a failed start; a restart or a remaining child is busy).
        state = clear_helper(state, identity, true)
        reconcile(state, identity, state.entries[identity], 0)

      entry.phase == :starting and terminal ->
        state = clear_helper(state, identity, true)
        {:noreply, drop(state, identity, {:error, :start_failed})}

      entry.phase == :starting ->
        state = clear_helper(state, identity, true)
        state = answer(state, entry.waiters, {:error, :busy})
        entry = %{state.entries[identity] | waiters: []}
        state = put_in(state.entries[identity], entry)
        reconcile(state, identity, entry, 0)

      true ->
        reconcile(state, identity, entry, 0)
    end
  end

  # A Unit's exit is reconciled outside the directory: a helper reads the supervisor's
  # children, so a restart whose init runs inside the supervisor holds no other identity.
  defp reconcile(state, identity, _entry, retries) do
    state = clear_helper(state, identity, true)
    entry = state.entries[identity]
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
        helper_retries: retries,
        timer: nil,
        token: nil
    }

    state =
      state
      |> put_in([:entries, identity], entry)
      |> put_in([:helpers, helper], identity)
      |> put_in([:monitors, helper_ref], {:helper, identity})

    {:noreply, state}
  end

  defp reconciled(state, _identity, :unavailable), do: mark_unavailable(state)

  defp reconciled(state, identity, children) do
    entry = state.entries[identity]

    case decide(state, identity, entry, children) do
      :absent ->
        drop(state, identity, {:error, :start_failed})

      _ ->
        state = answer(state, entry.waiters, {:error, :busy})
        # As before a DOWN: the entry stays with its last pid until a restart announces itself
        # or a later call finds it absent. Its idle deadline is armed again, so an entry kept
        # because the supervisor had not yet processed a terminal exit is read again at expiry.
        state =
          put_in(state.entries[identity], %{entry | phase: :live, helper_retries: 0, waiters: []})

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
        state = answer(state, entry.waiters, {:error, :busy})
        entry = %{state.entries[identity] | waiters: []}
        state = put_in(state.entries[identity], entry)
        {:noreply, settle(state, identity, entry, 0)}

      entry.helper_retries >= @max_helper_retries ->
        # Bounded helper restart cap exceeded: fail closed and tear down the entry.
        case stop_admission(state, identity, entry) do
          :ok ->
            waiting_reply =
              if entry.phase == :starting, do: {:error, :start_failed}, else: {:error, :busy}

            cancel_reply = if entry.phase == :settling, do: {:error, :busy}, else: :ok
            {:noreply, drop(state, identity, waiting_reply, cancel_reply)}

          :unavailable ->
            {:noreply, mark_unavailable(state)}
        end

      entry.phase == :starting ->
        # A barrier helper lost while its Unit may live: spawn a bounded replacement.
        directory = self()
        pid = entry.pid
        {helper, helper_ref} = spawn_monitor(fn -> barrier(directory, pid) end)

        updated = %{
          entry
          | helper: helper,
            helper_ref: helper_ref,
            helper_retries: entry.helper_retries + 1
        }

        state =
          state
          |> put_in([:entries, identity], updated)
          |> put_in([:helpers, helper], identity)
          |> put_in([:monitors, helper_ref], {:helper, identity})

        {:noreply, state}

      entry.phase == :reconciling ->
        reconcile(state, identity, entry, entry.helper_retries + 1)

      entry.phase == :settling ->
        {:noreply, settle(state, identity, entry, entry.helper_retries + 1)}

      true ->
        {:noreply, state}
    end
  end

  # Stops every child of this admission that the directory knows of and the registered one;
  # :unavailable when the infrastructure is lost or a stop could not be confirmed.
  defp stop_admission(state, identity, entry) do
    with true <- available?(state),
         {:ok, registered} <- safe_whereis(state.registry, identity) do
      stopped =
        for pid <- Enum.uniq(Enum.filter([entry.pid | registered], &is_pid/1)) do
          try do
            stop_child(state, identity, entry.generation, pid)
            :ok
          catch
            :exit, _ -> :unavailable
          end
        end

      if Enum.all?(stopped, &(&1 == :ok)) and available?(state), do: :ok, else: :unavailable
    else
      _ -> :unavailable
    end
  end

  defp settle(state, identity, entry, retries) do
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

    entry = %{
      entry
      | phase: :settling,
        stage: nil,
        helper: helper,
        helper_ref: helper_ref,
        helper_retries: retries
    }

    state
    |> put_in([:entries, identity], entry)
    |> put_in([:helpers, helper], identity)
    |> put_in([:monitors, helper_ref], {:helper, identity})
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

    {worker, mref} =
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

    route = %{from: from, identity: identity, unit: pid, mref: mref, worker: worker}

    state = %{
      state
      | routes: Map.put(state.routes, ref, route),
        monitors: Map.put(state.monitors, mref, {:route, ref})
    }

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

      {:unavailable, state} ->
        {{:error, :unavailable}, state}

      {:starting, state} ->
        stop_starting(state, identity, state.entries[identity], from)

      {:settling, state} when from != nil ->
        entry = state.entries[identity]
        {cancel, state} = join(state, identity, entry.cancel, from, :stop)
        {:noreply, put_in(state.entries[identity].cancel, cancel)}

      {{:live, pid}, state} ->
        case DynamicSupervisor.terminate_child(state.supervisor, pid) do
          :ok ->
            {:ok, drop(state, identity)}

          {:error, :not_found} ->
            # The supervisor may already have replaced this PID. Never claim
            # that its absence also stopped the replacement.
            case locate(state, identity) do
              {:absent, state} -> {:ok, state}
              {:unavailable, state} -> {{:error, :unavailable}, state}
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
        {cancel, state} = join(state, identity, entry.cancel, from, :stop)
        {:noreply, put_in(state.entries[identity].cancel, cancel)}

      true ->
        {cancel, state} = join(state, identity, entry.cancel, from, :stop)
        state = put_in(state.entries[identity].cancel, cancel)
        entry = state.entries[identity]
        stop_child(state, identity, entry.generation, entry.pid)
        state = clear_helper(state, identity, true)
        {:noreply, drop(state, identity)}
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

        if available?(state) do
          located(state, identity, children)
        else
          # A drained announcement found the infrastructure lost and cleared the entries: a
          # missing entry is then no confirmed absence, and nothing may start.
          {:unavailable, mark_unavailable(state)}
        end
    end
  end

  defp located(state, identity, children) do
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
                (not entry.terminal and is_pid(pid) and not Map.has_key?(state.pids, pid))
          end) ->
        :absent

      true ->
        :busy
    end
  end

  ## Entries

  defp helper_entry(state, helper) do
    case Map.fetch(state.helpers, helper) do
      {:ok, identity} ->
        case state.entries[identity] do
          %{helper: ^helper} = entry -> {identity, entry}
          _ -> nil
        end

      :error ->
        nil
    end
  end

  defp watch_unit(state, identity, pid) do
    entry = state.entries[identity]

    if entry.pid == pid do
      state
    else
      state = clear_unit(state, identity, false)
      entry = state.entries[identity]
      ref = Process.monitor(pid)
      entry = %{entry | pid: pid, ref: ref}

      state
      |> put_in([:entries, identity], entry)
      |> put_in([:monitors, ref], {:unit, identity})
      |> put_in([:pids, pid], identity)
    end
  end

  # Clears the entry's helper tracking; when `kill?` is true, kills any helper that is not
  # a starter in its child stage (whose start_child/2 may be in flight; that one ends by
  # itself once its Unit or the directory is gone).
  defp clear_helper(state, identity, kill?) do
    case state.entries[identity] do
      nil ->
        state

      entry ->
        monitors =
          if entry.helper_ref do
            Process.demonitor(entry.helper_ref, [:flush])
            Map.delete(state.monitors, entry.helper_ref)
          else
            state.monitors
          end

        helpers =
          if entry.helper do
            Map.delete(state.helpers, entry.helper)
          else
            state.helpers
          end

        if kill? and not (entry.phase == :starting and entry.stage == :child) do
          kill(entry.helper)
        end

        entry = %{entry | helper: nil, helper_ref: nil}

        %{state | monitors: monitors, helpers: helpers}
        |> put_in([:entries, identity], entry)
    end
  end

  defp kill(nil), do: :ok
  defp kill(pid), do: Process.exit(pid, :kill)

  defp clear_unit(state, identity, cancel_timer?) do
    case state.entries[identity] do
      nil ->
        state

      entry ->
        monitors =
          if entry.ref do
            Process.demonitor(entry.ref, [:flush])
            Map.delete(state.monitors, entry.ref)
          else
            state.monitors
          end

        pids =
          if entry.pid && Map.get(state.pids, entry.pid) == identity do
            Map.delete(state.pids, entry.pid)
          else
            state.pids
          end

        if cancel_timer? and entry.timer, do: Process.cancel_timer(entry.timer)

        entry = %{
          entry
          | pid: nil,
            ref: nil,
            timer: if(cancel_timer?, do: nil, else: entry.timer)
        }

        %{state | monitors: monitors, pids: pids}
        |> put_in([:entries, identity], entry)
    end
  end

  defp guarded(state, fun) do
    if available?(state) do
      try do
        {:noreply, fun.()}
      rescue
        ArgumentError -> {:noreply, mark_unavailable(state)}
      catch
        :exit, _ -> {:noreply, mark_unavailable(state)}
      end
    else
      {:noreply, mark_unavailable(state)}
    end
  end

  # The one transition to unavailable (lost infrastructure). Before the directory refuses
  # every later call, it answers everything that still waits on it: each waiting start, stop
  # and route that waits for a start gets {:error, :unavailable} (nothing was sent), and each
  # route whose message may be sent gets {:indeterminate, :delivery}. Its helpers and route
  # processes are stopped (a starter whose child start may be in flight ends by itself) and
  # its timers and monitors cleared, so no caller waits for the call limit and no later
  # report acts. Idempotent.
  defp mark_unavailable(state) do
    state =
      Enum.reduce(Map.keys(state.entries), state, fn identity, st ->
        drop(st, identity, {:error, :unavailable}, {:error, :unavailable})
      end)

    Enum.each(state.routes, fn {_ref, route} ->
      Process.demonitor(route.mref, [:flush])
      kill(route.worker)
      if route.from, do: GenServer.reply(route.from, {:indeterminate, :delivery})
    end)

    %{state | available: false, entries: %{}, routes: %{}, monitors: %{}, helpers: %{}, pids: %{}}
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
  # `cancel_reply` (:ok when the identity is confirmed gone, or :busy/:unavailable when cleanup
  # could not confirm shutdown), starts and routes get `waiting` (busy unless said otherwise).
  defp drop(state, identity, waiting \\ {:error, :busy}, cancel_reply \\ :ok) do
    case state.entries[identity] do
      nil ->
        state

      entry ->
        state = clear_helper(state, identity, true)
        state = clear_unit(state, identity, true)
        state = answer(state, entry.cancel, cancel_reply)
        state = answer(state, entry.waiters, waiting)
        %{state | entries: Map.delete(state.entries, identity)}
    end
  end

  defp safe_whereis(registry, identity) do
    case Registry.whereis_name({registry, identity}) do
      pid when is_pid(pid) -> {:ok, [pid]}
      :undefined -> {:ok, []}
    end
  rescue
    ArgumentError -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  defp registered?(state, identity, pid),
    do: Registry.lookup(state.registry, identity) == [{pid, nil}]

  # true when pid is a restarted incarnation of identity; :unavailable when the Registry is
  # gone between available?/1 and the lookup (Registry.lookup raises then)
  defp restarted?(state, identity, pid) do
    not Process.alive?(pid) or registered?(state, identity, pid)
  rescue
    ArgumentError -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  defp available?(state), do: state.available and Enum.all?(state.infrastructure, &Process.alive?/1)

  defp identity?(id),
    do:
      is_binary(id) and byte_size(id) in 1..160 and String.valid?(id) and
        not String.contains?(id, <<0>>)

  defp message?({:durable_unit_input, id, _}), do: identity?(id)
  defp message?(_), do: false
end
