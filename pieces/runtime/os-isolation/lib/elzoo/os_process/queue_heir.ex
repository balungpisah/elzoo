# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OsProcess.QueueHeir do
  @moduledoc false
  # Linked to the instance Supervisor. Owns the `:private` pending-queue ETS table
  # while `Adapter` is down (via ETS `:heir`) and hands ownership back to each newly
  # started `Adapter` via `:ets.give_away/3`. Also tracks the current `OwnersSup` pid
  # so `Adapter` never looks up `OwnersSup` from the public `runs_tid` table.
  use GenServer

  def start_link do
    GenServer.start_link(__MODULE__, :ok)
  end

  def set_owners_sup(heir, pid) when is_pid(heir) and is_pid(pid) do
    GenServer.call(heir, {:set_owners_sup, pid}, :infinity)
  end

  def claim(heir) when is_pid(heir) do
    GenServer.call(heir, {:claim, self()}, :infinity)
  end

  @impl true
  def init(:ok) do
    queue_tid = :ets.new(:elzoo_os_process_queue, [:set, :private])
    {:ok, %{queue_tid: queue_tid, owners_sup: nil, pending_claim: nil}}
  end

  @impl true
  def handle_call({:set_owners_sup, pid}, _from, state) do
    {:reply, :ok, %{state | owners_sup: pid}}
  end

  def handle_call({:claim, pid}, from, state) do
    if :ets.info(state.queue_tid, :owner) == self() do
      case give_away(state.queue_tid, pid) do
        :ok -> {:reply, {:ok, state.queue_tid, state.owners_sup}, %{state | pending_claim: nil}}
        :error -> {:reply, {:error, :claim_failed}, %{state | pending_claim: nil}}
      end
    else
      # Adapter restart raced ahead of ETS-TRANSFER from the previous Adapter's exit.
      # Hold the reply until the transfer arrives.
      {:noreply, %{state | pending_claim: {pid, from}}}
    end
  end

  @impl true
  def handle_info({:"ETS-TRANSFER", tid, _old_owner, :queue_tid}, %{queue_tid: tid} = state) do
    case state.pending_claim do
      {pid, from} ->
        reply =
          case give_away(tid, pid) do
            :ok -> {:ok, tid, state.owners_sup}
            :error -> {:error, :claim_failed}
          end

        GenServer.reply(from, reply)
        {:noreply, %{state | pending_claim: nil}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp give_away(tid, pid) do
    :ets.setopts(tid, {:heir, self(), :queue_tid})
    :ets.give_away(tid, pid, :queue_tid)
    :ok
  rescue
    ArgumentError -> :error
  end
end
