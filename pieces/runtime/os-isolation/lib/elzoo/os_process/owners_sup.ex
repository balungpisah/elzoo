# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OsProcess.OwnersSup do
  @moduledoc false
  use DynamicSupervisor

  def start_link(_opts \\ []), do: DynamicSupervisor.start_link(__MODULE__, :ok)

  @impl true
  def init(:ok) do
    DynamicSupervisor.init(strategy: :one_for_one, max_restarts: 1000, max_seconds: 1)
  end
end
