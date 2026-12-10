# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.McpClient.Ledger do
  @moduledoc false
  # Bounded 64-token LRU redaction window of tokens the Elzoo auth provider has
  # handed to ex_mcp on one session, so long-lived rotating sessions survive
  # beyond 64 distinct tokens while redaction covers the active window (plus
  # the caller's bookend resolutions). The tokens never leave this process: the
  # only operations are record/2 (from the provider, before a token is handed
  # out) and redact/3, which returns server data with every token in the active
  # window (and the caller's bookend resolutions) replaced. There is no read
  # operation. The tokens live in a :private ETS table owned by this process
  # (any other process gets badarg; :sys.get_state/1 shows only the table id,
  # client pid and monotonic sequence counter), and format_status/1 hides the
  # state from :sys status and crash reports. Recording an already-present
  # token promotes it to most-recently-used; recording a new token when the
  # window already holds @max distinct tokens evicts the least-recently-used
  # token so table size stays <= @max. The process monitors the session's
  # client and stops when it exits for any reason, normal included.
  use GenServer
  alias Elzoo.McpClient.Redact

  @max 64

  def start_link(caller) when is_pid(caller), do: GenServer.start_link(__MODULE__, caller)

  @doc "Runs the ExMCP.Client handshake outside the DynamicSupervisor and adopts the client."
  def connect(ledger, opts, timeout) when is_pid(ledger) and is_list(opts) do
    GenServer.call(ledger, {:connect, opts}, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :handshake_timeout}
    :exit, reason -> {:error, reason}
  end

  @doc "Records a token before it is handed out; `:error` means do not send it."
  def record(ledger, token) when is_pid(ledger) and is_binary(token) do
    GenServer.call(ledger, {:record, token}, 5_000)
  catch
    _, _ -> :error
  end

  def record(_, _), do: :error

  @doc "Redacts every token in the active 64-token LRU window and the bookends from server data; `:error` if the ledger is gone."
  def redact(ledger, value, bookends) when is_pid(ledger) and is_list(bookends) do
    GenServer.call(ledger, {:redact, value, bookends}, 15_000)
  catch
    _, _ -> :error
  end

  def redact(_, _, _), do: :error

  def stop(ledger) when is_pid(ledger) do
    GenServer.stop(ledger, :normal, 1_000)
  catch
    _, _ -> :ok
  end

  def stop(_), do: :ok

  @impl true
  def init(caller) do
    Process.flag(:trap_exit, true)
    caller_ref = Process.monitor(caller)

    {:ok,
     %{
       table: :ets.new(__MODULE__, [:set, :private]),
       client: nil,
       client_ref: nil,
       caller: caller,
       caller_ref: caller_ref,
       handshake: nil,
       seq: 0
     }}
  end

  @impl true
  def handle_call({:connect, opts}, from, %{client: nil, handshake: nil} = s) do
    ledger = self()

    helper =
      spawn_link(fn ->
        case ExMCP.Client.start_link(opts) do
          {:ok, client} ->
            ledger_ref = Process.monitor(ledger)
            send(ledger, {:handshake_ok, self(), client})

            receive do
              {:handshake_adopted, ^client} ->
                Process.demonitor(ledger_ref, [:flush])
                Process.unlink(client)
                :ok

              {:DOWN, ^ledger_ref, :process, ^ledger, _} ->
                stop_client(client)
            after
              5_000 ->
                Process.demonitor(ledger_ref, [:flush])
                stop_client(client)
            end

          {:error, reason} ->
            send(ledger, {:handshake_error, self(), reason})
        end
      end)

    {:noreply, %{s | handshake: %{pid: helper, from: from}}}
  end

  def handle_call({:connect, _opts}, _from, s), do: {:reply, {:error, :already_connected}, s}

  def handle_call({:record, token}, _from, %{table: t, seq: seq} = s) do
    next = seq + 1

    cond do
      :ets.member(t, token) ->
        :ets.insert(t, {token, next})
        {:reply, :ok, %{s | seq: next}}

      :ets.info(t, :size) < @max ->
        :ets.insert(t, {token, next})
        {:reply, :ok, %{s | seq: next}}

      true ->
        evict_lru(t)
        :ets.insert(t, {token, next})
        {:reply, :ok, %{s | seq: next}}
    end
  end

  def handle_call({:redact, value, bookends}, _from, %{table: t} = s) do
    tokens = :ets.select(t, [{{:"$1", :_}, [], [:"$1"]}])
    {:reply, {:ok, Redact.value(value, bookends ++ tokens)}, s}
  rescue
    _ -> {:reply, :error, s}
  end

  @impl true
  def handle_cast(_msg, s), do: {:noreply, s}

  defp evict_lru(table) do
    case :ets.foldl(
           fn
             {tok, seq}, nil -> {tok, seq}
             {tok, seq}, {_min_tok, min_seq} when seq < min_seq -> {tok, seq}
             _entry, acc -> acc
           end,
           nil,
           table
         ) do
      {oldest, _} -> :ets.delete(table, oldest)
      nil -> :ok
    end
  end

  @impl true
  def handle_info({:handshake_ok, helper, client}, %{handshake: %{pid: helper, from: from}} = s) do
    Process.link(client)
    client_ref = Process.monitor(client)
    if s.caller_ref, do: Process.demonitor(s.caller_ref, [:flush])
    send(helper, {:handshake_adopted, client})
    GenServer.reply(from, {:ok, client})

    {:noreply,
     %{
       s
       | client: client,
         client_ref: client_ref,
         caller: nil,
         caller_ref: nil,
         handshake: nil
     }}
  end

  def handle_info({:handshake_error, helper, reason}, %{handshake: %{pid: helper, from: from}} = s) do
    GenServer.reply(from, {:error, reason})
    {:stop, :normal, %{s | handshake: nil}}
  end

  def handle_info({:EXIT, helper, reason}, %{handshake: %{pid: helper, from: from}} = s) do
    GenServer.reply(from, {:error, reason})
    {:stop, :normal, %{s | handshake: nil}}
  end

  def handle_info(
        {:DOWN, ref, :process, caller, _},
        %{caller: caller, caller_ref: ref, client: nil} = s
      ) do
    {:stop, :normal, %{s | caller: nil, caller_ref: nil}}
  end

  def handle_info({:DOWN, ref, :process, client, _}, %{client: client, client_ref: ref} = s) do
    {:stop, :normal, %{s | client: nil, client_ref: nil}}
  end

  def handle_info({:EXIT, client, _}, %{client: client} = s) do
    {:stop, :normal, %{s | client: nil, client_ref: nil}}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    case s.handshake do
      %{pid: helper} when is_pid(helper) ->
        if Process.alive?(helper), do: Process.exit(helper, :shutdown)

      _ ->
        :ok
    end

    if is_pid(s.client) and Process.alive?(s.client) do
      stop_client(s.client)
    end

    :ok
  end

  defp stop_client(client) do
    try do
      GenServer.stop(client, :shutdown, 2_000)
    catch
      _, _ ->
        if Process.alive?(client), do: Process.exit(client, :kill)
    end
  end

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, :redacted)
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, :redacted)
  end
end
