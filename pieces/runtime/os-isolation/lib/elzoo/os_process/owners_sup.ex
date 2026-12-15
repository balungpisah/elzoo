# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OsProcess.OwnersSup do
  @moduledoc false
  use DynamicSupervisor

  alias Elzoo.OsProcess.QueueHeir

  def start_link(queue_heir), do: DynamicSupervisor.start_link(__MODULE__, queue_heir)

  @impl true
  def init(queue_heir) do
    :ok = QueueHeir.set_owners_sup(queue_heir, self())
    DynamicSupervisor.init(strategy: :one_for_one, max_restarts: 1000, max_seconds: 1)
  end
end
