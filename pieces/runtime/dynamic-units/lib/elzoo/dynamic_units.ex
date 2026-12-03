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
       # route ref => {identity, generation} of each outstanding route barrier
       routes: %{},
       # generation => %{identity, starter}: a start that was cancelled or whose starter died
       # while its start_child/2 may still have been in flight; a child it produces is stopped.
       dropped: %{}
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

  ## Reports of the per-call processes

  @impl true
  def handle_info({:start_child, identity, generation, result}, state) do
    entry = state.entries[identity]

    cond do
      starting?(entry, generation) ->
        guarded(state, fn -> child_reported(state, identity, entry, result) end)

      Map.has_key?(state.dropped, generation) ->
        {%{starter: starter}, dropped} = Map.pop(state.dropped, generation)
        state = %{state | dropped: dropped}

        guarded(state, fn ->
          with {:ok, pid} <- result, do: DynamicSupervisor.terminate_child(state.supervisor, pid)
          # Its start_child/2 has returned, so the starter waits for a go: no start is in flight.
          kill(starter)
          state
        end)

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:start_barrier, identity, generation, outcome}, state) do
    entry = state.entries[identity]

    if starting?(entry, generation) and entry.stage == :barrier do
      case outcome do
        :ok -> {:noreply, answered(state, identity, entry)}
        # The Unit ended before its first answer; its DOWN decides the reply.
        :exit -> {:noreply, put_in(state.entries[identity].starter, nil)}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info({:route_done, ref, outcome}, state) do
    case Map.pop(state.routes, ref) do
      {nil, _} ->
        {:noreply, state}

      {{identity, generation}, routes} ->
        state = %{state | routes: routes}

        case state.entries[identity] do
          %{phase: :live, generation: ^generation} = entry ->
            entry = %{entry | routes: List.delete(entry.routes, ref)}
            state = put_in(state.entries[identity], entry)

            cond do
              # A completed barrier refreshes the deadline, as before.
              outcome == :ok -> {:noreply, refresh(state, identity)}
              # An expiry that came while routes were outstanding acts now.
              entry.routes == [] and entry.expired -> {:noreply, arm_now(state, identity)}
              true -> {:noreply, state}
            end

          _ ->
            {:noreply, state}
        end
    end
  end

  def handle_info({:unit_started, identity, generation, pid}, state) do
    entry = state.entries[identity]

    cond do
      entry != nil and entry.generation == generation ->
        unit_started(state, identity, entry, pid)

      Map.has_key?(state.dropped, generation) ->
        # A cancelled or abandoned generation's child is stopped, never left without an entry.
        guarded(state, fn ->
          DynamicSupervisor.terminate_child(state.supervisor, pid)
          state
        end)

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:idle, identity, generation, token}, state) do
    case state.entries[identity] do
      %{phase: :live, generation: ^generation, token: ^token, routes: [_ | _]} ->
        # No idle expiry acts while a route barrier is outstanding.
        {:noreply,
         put_in(state.entries[identity], %{state.entries[identity] | timer: nil, expired: true})}

      %{phase: :live, generation: ^generation, token: ^token} ->
        if available?(state) do
          try do
            {_, state} = sleep(state, identity)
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
        terminal = reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)
        unit_down(state, identity, entry, terminal)

      found = Enum.find(state.entries, fn {_, e} -> e.starter_ref == ref end) ->
        {identity, entry} = found
        starter_down(state, identity, entry, reason)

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

  defp operate({:start, identity}, from, state), do: wake(state, identity, {from, :start})
  defp operate({:stop, identity}, from, state), do: sleep(state, identity, from)

  defp operate({:route, identity, message}, from, state) do
    case locate(state, identity) do
      {{:live, pid}, state} -> {:noreply, send_route(state, identity, pid, from, message)}
      # Another call's start is in flight: refuse before any send.
      {:starting, state} -> {{:error, :busy}, state}
      {:busy, state} -> {{:error, :busy}, state}
      {:absent, state} -> {:noreply, begin_start(state, identity, {from, {:route, message}})}
    end
  end

  defp wake(state, identity, waiter) do
    case locate(state, identity) do
      {{:live, pid}, state} ->
        {{:ok, pid}, refresh(state, identity)}

      {:starting, state} ->
        entry = state.entries[identity]

        if entry.cancel == [],
          do: {:noreply, put_in(state.entries[identity].waiters, entry.waiters ++ [waiter])},
          else: {{:error, :busy}, state}

      {:busy, state} ->
        {{:error, :busy}, state}

      {:absent, state} ->
        {:noreply, begin_start(state, identity, waiter)}
    end
  end

  ## Starting

  # The directory records the identity as starting and spawns one per-start process, which it
  # monitors and does not link. That process runs the callback and start_child/2, reports, and
  # on the directory's go runs the first-answer barrier.
  defp begin_start(state, identity, waiter) do
    generation = make_ref()
    directory = self()
    %{unit_options: callback, registry: registry, supervisor: supervisor} = state

    {starter, starter_ref} =
      spawn_monitor(fn ->
        starter(directory, identity, generation, callback, registry, supervisor)
      end)

    entry = %{
      phase: :starting,
      stage: :child,
      generation: generation,
      pid: nil,
      ref: nil,
      timer: nil,
      token: nil,
      terminal: false,
      starter: starter,
      starter_ref: starter_ref,
      waiters: [waiter],
      cancel: [],
      routes: [],
      expired: false
    }

    put_in(state.entries[identity], entry)
  end

  @doc false
  def starter(directory, identity, generation, callback, registry, supervisor) do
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

    send(directory, {:start_child, identity, generation, result})

    with {:ok, pid} <- result do
      receive do
        {:barrier, ^generation} -> barrier(directory, identity, generation, pid)
      end
    end
  end

  @doc false
  def barrier(directory, identity, generation, pid) do
    outcome =
      try do
        DurableUnit.snapshot(pid, :infinity)
        :ok
      catch
        :exit, _ -> :exit
      end

    send(directory, {:start_barrier, identity, generation, outcome})
  end

  defp child_reported(state, identity, entry, {:ok, pid}) do
    cond do
      entry.cancel != [] ->
        # A stop came while the callback or start_child/2 was in flight.
        _ = DynamicSupervisor.terminate_child(state.supervisor, pid)
        for from <- entry.cancel, do: GenServer.reply(from, :ok)
        reply_waiters(entry, {:error, :busy})
        demonitor_starter(entry)
        kill(entry.starter)
        drop(state, identity)

      true ->
        entry = watch(entry, pid)
        send(entry.starter, {:barrier, entry.generation})
        put_in(state.entries[identity], %{entry | stage: :barrier})
    end
  end

  defp child_reported(state, identity, entry, {:error, reason}) do
    reason = if reason == :start_failed and not available?(state), do: :unavailable, else: reason
    for from <- entry.cancel, do: GenServer.reply(from, :ok)
    reply_waiters(entry, {:error, reason})
    demonitor_starter(entry)
    drop(state, identity)
  end

  # The first answer arrived: the identity is live, waiting starts get the pid, waiting routes
  # send through route processes, and the idle deadline is armed.
  defp answered(state, identity, entry) do
    demonitor_starter(entry)
    waiters = entry.waiters
    entry = %{entry | phase: :live, stage: nil, starter: nil, starter_ref: nil, waiters: []}
    state = put_in(state.entries[identity], entry)

    state =
      Enum.reduce(waiters, state, fn
        {from, :start}, state ->
          GenServer.reply(from, {:ok, entry.pid})
          state

        {from, {:route, message}}, state ->
          send_route(state, identity, entry.pid, from, message)
      end)

    refresh(state, identity)
  end

  defp unit_started(state, identity, entry, pid) do
    cond do
      entry.pid == pid ->
        {:noreply, state}

      entry.phase == :starting and entry.pid == nil ->
        # The announcement came before the per-start report: watch the child now.
        {:noreply, put_in(state.entries[identity], watch(entry, pid))}

      true ->
        # A supervisor restart: a new incarnation that starts with a barrier of its own.
        if available?(state) and
             (not Process.alive?(pid) or
                (registered?(state, identity, pid) and owned?(state, pid))) do
          state = clear_incarnation(state, identity)
          entry = state.entries[identity]
          directory = self()
          generation = entry.generation

          {starter, starter_ref} =
            spawn_monitor(fn -> barrier(directory, identity, generation, pid) end)

          entry = %{
            watch(%{entry | pid: nil, ref: nil}, pid)
            | phase: :starting,
              stage: :barrier,
              starter: starter,
              starter_ref: starter_ref,
              timer: nil,
              token: nil,
              terminal: false,
              cancel: [],
              routes: [],
              expired: false
          }

          {:noreply, put_in(state.entries[identity], entry)}
        else
          {:noreply, state}
        end
    end
  end

  defp unit_down(state, identity, %{phase: :starting} = entry, terminal) do
    # The Unit ended before its first answer.
    reply_waiters(entry, {:error, if(terminal, do: :start_failed, else: :busy)})
    demonitor_starter(entry)
    state = stopped_starter(state, entry)

    entry = %{
      entry
      | phase: :live,
        stage: nil,
        starter: nil,
        starter_ref: nil,
        waiters: [],
        terminal: terminal
    }

    state = put_in(state.entries[identity], entry)

    if terminal do
      {:noreply, drop(state, identity)}
    else
      reconcile(state, identity)
    end
  end

  defp unit_down(state, identity, _entry, terminal) do
    state = put_in(state.entries[identity].terminal, terminal)
    reconcile(state, identity)
  end

  defp reconcile(state, identity) do
    if available?(state) do
      try do
        {_, state} = locate(state, identity)
        {:noreply, state}
      catch
        :exit, _ -> {:noreply, %{state | available: false}}
      end
    else
      {:noreply, state}
    end
  end

  defp starter_down(state, identity, entry, reason) do
    if reason == :normal or entry.stage != :child do
      {:noreply, state}
    else
      # The starter died while its start_child/2 may have been in flight: the start is
      # uncertain. Its generation is remembered, so a child it produced is stopped.
      reply_waiters(entry, {:error, :busy})
      for from <- entry.cancel, do: GenServer.reply(from, :ok)
      if entry.pid, do: Process.demonitor(entry.ref, [:flush])

      state = %{
        state
        | dropped: Map.put(state.dropped, entry.generation, %{identity: identity, starter: nil})
      }

      state = %{state | entries: Map.delete(state.entries, identity)}

      if entry.pid do
        guarded(state, fn ->
          DynamicSupervisor.terminate_child(state.supervisor, entry.pid)
          state
        end)
      else
        {:noreply, state}
      end
    end
  end

  ## Routes

  # A route process sends the message and runs the barrier, so sender and barrier caller are one
  # process and OTP same-sender ordering still holds. It answers the caller itself when the
  # barrier ends, so a directory that is waiting in a supervisor call does not delay that
  # answer, and then reports to the directory, which keeps the idle deadline.
  defp send_route(state, identity, pid, from, message) do
    ref = make_ref()
    directory = self()
    entry = state.entries[identity]

    spawn(fn ->
      send(pid, message)

      outcome =
        try do
          # Same-sender ordering, not application acceptance or durable delivery.
          DurableUnit.snapshot(pid, @route_barrier)
          :ok
        catch
          :exit, _ -> :exit
        end

      GenServer.reply(
        from,
        if(outcome == :ok, do: {:ok, :routed}, else: {:indeterminate, :delivery})
      )

      send(directory, {:route_done, ref, outcome})
    end)

    state = %{state | routes: Map.put(state.routes, ref, {identity, entry.generation})}
    put_in(state.entries[identity].routes, [ref | entry.routes])
  end

  ## Stopping

  defp sleep(state, identity, from \\ nil) do
    case locate(state, identity) do
      {:absent, state} ->
        {:ok, state}

      {:busy, state} ->
        {{:error, :busy}, state}

      {:starting, state} ->
        stop_starting(state, identity, state.entries[identity], from)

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
    end
  end

  # A stop of a starting identity. The directory never kills a starter whose callback or
  # start_child/2 may be in flight: then it marks the start cancelled and replies when the
  # starter reports. With a known pid it stops the child as for a live one.
  defp stop_starting(state, identity, entry, from) do
    cond do
      entry.stage == :child and entry.pid == nil and from != nil ->
        {:noreply, put_in(state.entries[identity].cancel, entry.cancel ++ [from])}

      entry.stage == :child and entry.pid == nil ->
        # An idle expiry never acts on a starting identity; nothing waits.
        {:ok, state}

      true ->
        case DynamicSupervisor.terminate_child(state.supervisor, entry.pid) do
          :ok ->
            reply_waiters(entry, {:error, :busy})
            for waiting <- entry.cancel, do: GenServer.reply(waiting, :ok)
            demonitor_starter(entry)
            state = stopped_starter(state, entry)
            {:ok, drop(state, identity)}

          {:error, :not_found} ->
            {{:error, :busy}, state}
        end
    end
  end

  # A starter in the barrier stage is killed; one whose start_child/2 has not yet reported is
  # left to report, and its generation is remembered so the report stops its starter.
  defp stopped_starter(state, entry) do
    if entry.stage == :barrier do
      kill(entry.starter)
      state
    else
      %{
        state
        | dropped:
            Map.put(state.dropped, entry.generation, %{identity: nil, starter: entry.starter})
      }
    end
  end

  defp locate(state, identity) do
    case state.entries[identity] do
      nil ->
        if Registry.whereis_name({state.registry, identity}) == :undefined,
          do: {:absent, state},
          else: {:busy, state}

      %{phase: :starting} ->
        {:starting, state}

      entry ->
        children = DynamicSupervisor.which_children(state.supervisor)

        # The supervisor sends startup notifications before its snapshot reply.
        # Reconcile this admission before deciding that its spec disappeared.
        state =
          receive do
            {:unit_started, ^identity, generation, _} = notification
            when generation == entry.generation ->
              {:noreply, state} = handle_info(notification, state)
              state
          after
            0 -> state
          end

        entry = state.entries[identity]

        cond do
          entry.phase == :starting ->
            {:starting, state}

          Process.alive?(entry.pid) and registered?(state, identity, entry.pid) and
              Enum.any?(children, &(elem(&1, 1) == entry.pid)) ->
            {{:live, entry.pid}, state}

          Registry.whereis_name({state.registry, identity}) == :undefined and
              not Enum.any?(children, fn child ->
                pid = elem(child, 1)

                # Only a nonterminal admission can have an unlearned replacement.
                pid == entry.pid or (pid == :restarting and not entry.terminal) or
                    (not entry.terminal and is_pid(pid) and
                       not Enum.any?(state.entries, fn {_, e} -> e.pid == pid end))
              end) ->
            {:absent, drop(state, identity)}

          true ->
            {:busy, state}
        end
    end
  end

  ## Entries

  defp starting?(entry, generation),
    do: entry != nil and entry.phase == :starting and entry.generation == generation

  defp watch(entry, pid) do
    if entry.pid == pid, do: entry, else: %{entry | pid: pid, ref: Process.monitor(pid)}
  end

  defp reply_waiters(entry, reply) do
    for {from, _} <- entry.waiters, do: GenServer.reply(from, reply)
  end

  defp demonitor_starter(entry) do
    if entry.starter_ref, do: Process.demonitor(entry.starter_ref, [:flush])
  end

  defp kill(nil), do: :ok
  defp kill(pid), do: Process.exit(pid, :kill)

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

  defp clear_incarnation(state, identity) do
    entry = state.entries[identity]
    if entry.ref, do: Process.demonitor(entry.ref, [:flush])
    if entry.timer, do: Process.cancel_timer(entry.timer)
    state
  end

  defp drop(state, identity) do
    state = clear_incarnation(state, identity)
    %{state | entries: Map.delete(state.entries, identity)}
  end

  defp owned?(state, pid),
    do: Enum.any?(DynamicSupervisor.which_children(state.supervisor), &(elem(&1, 1) == pid))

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
