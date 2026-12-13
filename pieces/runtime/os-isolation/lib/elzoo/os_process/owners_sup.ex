# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OsProcess.OwnersSup do
  @moduledoc false
  use DynamicSupervisor

  def start_link(runs_tid), do: DynamicSupervisor.start_link(__MODULE__, runs_tid)

  @impl true
  def init(runs_tid) do
    :ets.insert(runs_tid, {:__owners_sup__, self()})
    DynamicSupervisor.init(strategy: :one_for_one, max_restarts: 1000, max_seconds: 1)
  end
end
