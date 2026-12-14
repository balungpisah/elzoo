# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RunEngine do
  @moduledoc "Recorded pattern cycles composed with the existing Run and action owners."
  use GenServer

  alias Elzoo.RunEngine.{Capacity, Coordinator, Transition}

  @call_limit 60_000

  def start_link(opts) do
    if Keyword.keyword?(opts) and valid_server_name?(opts),
      do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name])),
      else: {:error, :invalid_options_or_recovery}
  end

  defp valid_server_name?(opts) do
    case Keyword.fetch(opts, :name) do
      :error -> true
      {:ok, name} when is_atom(name) and name not in [nil, true, false] -> true
      {:ok, {:global, _}} -> true
      {:ok, {:via, mod, _}} when is_atom(mod) -> true
      _ -> false
    end
  end

  def input(engine, id, input, context),
    do: GenServer.call(engine, {:input, id, input, context}, @call_limit)

  def control(engine, id, command, context),
    do: GenServer.call(engine, {:control, id, command, context}, @call_limit)

  def status(engine), do: GenServer.call(engine, :status, @call_limit)

  def deadlines(engine), do: GenServer.call(engine, :deadlines, @call_limit)

  def result(engine, scope, limits),
    do: GenServer.call(engine, {:result, scope, limits}, @call_limit)

  defdelegate read_result(opts, scope, limits), to: Coordinator

  def event_waits(engine, scope, limits),
    do: GenServer.call(engine, {:event_waits, scope, limits}, @call_limit)

  def transcript(engine, scope, limits),
    do: GenServer.call(engine, {:transcript, scope, limits}, @call_limit)

  defdelegate read_transcript(opts, scope, limits), to: Coordinator

  @impl true
  def format_status(status), do: Map.merge(status, %{state: :redacted, message: :redacted})

  @impl true
  def init(opts), do: Coordinator.init(opts)

  @impl true
  def handle_call(request, from, s), do: Coordinator.handle_call(request, from, s)

  @impl true
  def handle_info(msg, s), do: Coordinator.handle_info(msg, s)

  # The host's DynamicUnits unit_options uses `{Elzoo.RunEngine, :step, empty_state}`.
  defdelegate step(state, record), to: Transition

  @doc false
  defdelegate stop_mark?(before, after_state), to: Capacity

  @doc false
  defdelegate own_settlement?(state, record, key), to: Transition

  @doc false
  defdelegate cursor_admits?(state, record), to: Transition

  @doc false
  defdelegate actual_admits?(state, record), to: Transition

  @doc false
  defdelegate event_activation_id(run_id, attempt_id, occurrence, source_id), to: Capacity

  @doc false
  defdelegate event_ticket(tenant, principal, run_id, attempt_id, occurrence, source_id),
    to: Capacity

  @doc false
  defdelegate event_digest(
                source_id,
                event_id,
                ticket,
                sequence,
                source_version,
                schema_id,
                schema_version,
                payload
              ),
              to: Capacity

  @doc false
  defdelegate project_event_wait_transition(state, record, fold \\ :current), to: Transition

  @doc false
  defdelegate valid_event_wait_close_transition?(state, record, actual_state, fold \\ :current),
    to: Transition

  @doc false
  def option_atoms,
    do: [
      :protocol_version,
      :expiry_reports,
      :owner,
      :messages,
      :while_active,
      :event_source,
      :result_reader
    ]
end
