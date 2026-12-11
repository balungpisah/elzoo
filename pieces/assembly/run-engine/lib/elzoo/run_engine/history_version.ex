# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RunEngine.HistoryVersion do
  def valid_state?(
        %{version: version, control: nil, slots: slots, requests: requests} = state,
        version
      )
      when version in [1, 2] do
    map_size(state) == 4 and is_map(slots) and map_size(slots) == 0 and is_map(requests) and
      map_size(requests) == 0
  end

  def valid_state?(
        %{version: version, control: control, slots: slots, requests: requests} = state,
        version
      )
      when version in [1, 2] and is_map(control) do
    map_size(state) == 4 and not is_struct(control) and is_map(slots) and not is_struct(slots) and
      is_map(requests) and not is_struct(requests) and valid_control?(control, version) and
      valid_request_cache?(requests, version) and valid_pending_inputs?(slots, version)
  end

  def valid_state?(_, _), do: false

  def valid_record?(%{version: version, kind: kind} = record, input_id, expected_version)
      when is_binary(input_id) do
    version == expected_version and
      case kind do
        :protocol ->
          is_map(record.input) and Map.get(record.input, "version") == expected_version and
            (expected_version != 2 or Map.get(record, :id) == input_id)

        :event_activation ->
          expected_version == 2 and Map.get(record, :id) == input_id

        :configure ->
          valid_control?(Map.get(record, :control), expected_version)

        _ ->
          true
      end
  end

  def valid_record?(_, _, _), do: false

  def valid_request_frame?(frame, version) when version in [1, 2] and is_map(frame) do
    Map.get(frame, "type") == "request" and Map.get(frame, "version") == version and
      match?({:ok, _}, Elzoo.PatternStep.decode(frame, version))
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def valid_request_frame?(_, _), do: false

  def valid_input_frame?(frame, version) when version in [1, 2] and is_map(frame) do
    Map.get(frame, "type") == "input" and Map.get(frame, "version") == version and
      match?({:ok, _}, Elzoo.PatternStep.decode(frame, version))
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def valid_input_frame?(_, _), do: false

  defp valid_request_cache?(requests, version) do
    Enum.all?(requests, fn
      {_ordinal, encoded} when is_binary(encoded) ->
        case Jason.decode(encoded) do
          {:ok, frame} -> valid_request_frame?(frame, version)
          _ -> false
        end

      _ ->
        false
    end)
  rescue
    _ -> false
  end

  defp valid_pending_inputs?(slots, version) do
    Enum.all?(slots, fn
      {_key, slot} when is_map(slot) and not is_struct(slot) ->
        case Map.get(slot, :pending_input) do
          nil ->
            true

          %{record: %{kind: :protocol, input: encoded} = record} when is_binary(encoded) ->
            with {:ok, frame} <- Jason.decode(encoded),
                 true <- valid_input_frame?(frame, version),
                 input_id when is_binary(input_id) <- Map.get(record, :id),
                 true <- valid_record?(%{record | input: frame}, input_id, version) do
              true
            else
              _ -> false
            end

          _ ->
            false
        end

      _ ->
        false
    end)
  rescue
    _ -> false
  end

  defp valid_control?(control, version) when is_map(control) and not is_struct(control) do
    lifecycle = Map.get(control, :lifecycle)
    trackers = Map.get(control, :trackers)

    valid_control_version?(control, version) and valid_control_cap?(control) and
      is_map(lifecycle) and not is_struct(lifecycle) and
      valid_tracker?(Map.get(lifecycle, :tracker), version) and is_map(trackers) and
      not is_struct(trackers) and
      Enum.all?(trackers, fn
        {_ordinal, %{tracker: tracker}} -> valid_tracker?(tracker, version)
        _ -> false
      end)
  end

  defp valid_control?(_, _), do: false

  defp valid_control_version?(control, 1), do: not Map.has_key?(control, :protocol_version)
  defp valid_control_version?(control, 2), do: Map.get(control, :protocol_version) == 2
  defp valid_control_version?(_, _), do: false

  defp valid_control_cap?(%{cap: cap}), do: is_integer(cap) and cap in 1..256
  defp valid_control_cap?(_), do: false

  defp valid_tracker?({:PatternStepTracker, actions}, 1),
    do: is_map(actions) and not is_struct(actions)

  defp valid_tracker?({:PatternStepTrackerV2, actions}, 2),
    do: is_map(actions) and not is_struct(actions)

  defp valid_tracker?(_, _), do: false
end
