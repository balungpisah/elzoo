# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableLog do
  @moduledoc "Canonical records and a read-only deterministic replay boundary."
  @replay :"Cure.Elzoo.Replay"
  @max_sequence 9_223_372_036_854_775_807
  alias Elzoo.DurableLog.Codec

  defdelegate confirm(store, stream, expected, nonce, records), to: Elzoo.DurableLog.Confirmation
  defdelegate confirm_checkpoint(store, request), to: Elzoo.DurableLog.Confirmation
  defdelegate confirm_retention(store, request), to: Elzoo.DurableLog.Confirmation
  defdelegate confirm_ack(store, request), to: Elzoo.DurableLog.Confirmation
  defdelegate confirm_repair(store, request), to: Elzoo.DurableLog.Confirmation

  def read(store, stream, from, limit) do
    alias Elzoo.DurableLog.Store

    with %{append_visibility: capability} <- Store.read(store, :capabilities, []),
         {:ok, rows, head} <- Store.read(store, :read, [stream, from, limit]) do
      {:ok, rows, Map.put(head, :capabilities, %{append_visibility: capability})}
    end
  end

  @doc """
  Reads a page with its head and the Store's prefix identity from the same
  snapshot. See `Elzoo.DurableLog.Store` for when a client may reuse a prefix.
  Returns `{:error, :prefix_identity_unsupported}` on a Store without the
  optional operation. Any read error leaves no reusable identity.
  """
  def read_with_prefix_identity(store, stream, from, limit) do
    alias Elzoo.DurableLog.Store

    with %{append_visibility: capability} <- Store.read(store, :capabilities, []),
         {:ok, rows, head, identity} <-
           Store.read(store, :read_with_prefix_identity, [stream, from, limit]) do
      {:ok, rows, Map.put(head, :capabilities, %{append_visibility: capability}), identity}
    end
  end

  defmodule Record do
    @moduledoc """
    An immutable record with a format-version-1 SHA-256 digest.

    A keyed record also carries the map entry `:lookup_key` (not a struct
    field, so the fields of every record are unchanged), which names it for
    `Elzoo.DurableLog.lookup/5`. The key is not part of `canonical_bytes/1` or
    `digest/1`, so a Store can add keys to existing rows; a caller that finds a
    row by key checks its payload.
    """
    defstruct [:stream, :sequence, :kind, :schema_version, :payload, :nonce, :digest]
  end

  @doc "The preflight tuple of a record: `{kind, version, payload}`, with its lookup key when set."
  def record_tuple(record) do
    case Map.get(record, :lookup_key) do
      nil ->
        {Map.get(record, :kind), Map.get(record, :schema_version), Map.get(record, :payload)}

      key ->
        {Map.get(record, :kind), Map.get(record, :schema_version), Map.get(record, :payload), key}
    end
  end

  @doc """
  The committed record of `stream` whose `lookup_key` is `key`, validated.

  Returns `{:ok, row}`, `{:ok, :absent}`, `{:error, {:damaged, reason}}` for a
  row that fails `validate_row/3` or names another stream or key,
  `{:error, :lookup_unsupported}` when the Store has no `lookup/3`,
  `{:error, :invalid_lookup_key}` for an invalid key or stream (before any
  Store call), or the Store's `{:error, reason}`.
  """
  def lookup({module, _} = store, stream, key, fold, limits) do
    alias Elzoo.DurableLog.Store

    cond do
      not (Code.ensure_loaded?(module) and function_exported?(module, :lookup, 3)) ->
        {:error, :lookup_unsupported}

      not (valid_stream?(stream) and Codec.lookup_key?(key)) ->
        {:error, :invalid_lookup_key}

      true ->
        case Store.read(store, :lookup, [stream, key]) do
          {:ok, :absent} ->
            {:ok, :absent}

          {:ok, row} ->
            with :ok <- validate_row(row, fold, limits),
                 true <- row.stream == stream and Map.get(row, :lookup_key) == key do
              {:ok, row}
            else
              false -> {:error, {:damaged, :lookup_key_mismatch}}
              {:error, reason} -> {:error, {:damaged, reason}}
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defdelegate canonical_bytes(row), to: Codec
  defdelegate digest(row), to: Codec
  defdelegate validate_row(row, fold, limits \\ %{}), to: Codec

  @doc "Static append validation; request has stream, expected, records and outbox fields."
  def preflight(request, fold, limits) when is_map(request) do
    cond do
      not valid_stream?(Map.get(request, :stream)) ->
        {:rejected, :invalid_stream}

      not uint?(Map.get(request, :expected), 0, @max_sequence) ->
        {:rejected, :invalid_revision}

      not proper_list?(Map.get(request, :records)) ->
        {:rejected, :empty_batch}

      request.records == [] ->
        {:rejected, :empty_batch}

      length(request.records) > limits.max_batch_size ->
        {:rejected, :batch_too_large}

      request.expected + length(request.records) > @max_sequence ->
        {:rejected, :invalid_revision}

      true ->
        preflight_records(request, fold, limits)
    end
  end

  def preflight(_, _, _), do: {:rejected, :invalid_stream}

  defp preflight_records(request, fold, limits) do
    error =
      request.records
      |> Enum.with_index(1)
      |> Enum.find_value(fn
        {{kind, version, payload, key}, offset} ->
          if Codec.lookup_key?(key),
            do: record_error(request, {kind, version, payload}, offset, fold, limits),
            else: :invalid_lookup_key

        {{kind, version, payload}, offset} ->
          record_error(request, {kind, version, payload}, offset, fold, limits)

        _ ->
          :unknown_kind
      end)

    keys = for {_, _, _, key} <- request.records, do: key

    error =
      if error == nil and length(keys) != length(Enum.uniq(keys)),
        do: :invalid_lookup_key,
        else: error

    preflight_outbox(error, request, fold, limits)
  end

  defp record_error(request, {kind, version, payload}, offset, fold, limits) do
    row = %Record{
      stream: request.stream,
      sequence: request.expected + offset,
      kind: kind,
      schema_version: version,
      payload: payload,
      nonce: <<0::128>>
    }

    case Codec.validate_row_fields(row, fold, limits) do
      :ok -> nil
      {:error, :malformed_row} -> :record_too_large
      {:error, reason} -> reason
    end
  end

  defp preflight_outbox(error, request, fold, limits) do
    cond do
      error != nil ->
        {:rejected, error}

      not proper_list?(Map.get(request, :outbox)) or
          not Enum.all?(request.outbox, fn
            {destination, payload} ->
              Codec.destination?(destination) and destination in Map.get(fold, :destinations, []) and
                is_binary(payload) and byte_size(payload) <= limits.max_record_bytes

            _ ->
              false
          end) ->
        {:rejected, :invalid_outbox_item}

      true ->
        :ok
    end
  end

  @doc "Replay rows against a head revision (or a head map), optionally from fold.resume."
  def replay(rows, head, fold) do
    state = Map.get(fold, :resume, %{model: fold.initial, cursor: {0, false, []}, seen: %{}})
    state = Map.put(state, :tail, :intact)
    revision = if is_map(head), do: head.revision, else: head

    terminal =
      Enum.any?(elem(state.cursor, 2), fn
        {:corrupt, _, _} -> true
        {:truncated, _, _} -> true
        _ -> false
      end)

    # Computed once: evaluating length(rows) per row made replay O(n²) (#1125).
    last = length(rows) - 1

    {result, stopped} =
      if(terminal, do: [], else: rows)
      |> Enum.with_index()
      |> Enum.sort_by(fn {row, index} -> {sequence(row), index} end)
      |> Enum.with_index()
      |> Enum.reduce_while({state, terminal}, fn {{row, _}, index}, {state, _} ->
        cond do
          torn?(row, head, index == last) ->
            {:halt, {%{state | tail: :torn}, false}}

          true ->
            case replay_row(row, state, fold, revision) do
              {:ok, next} -> {:cont, {next, false}}
              {:error, next} -> {:halt, {next, true}}
            end
        end
      end)

    {applied, _, _} = result.cursor

    if not stopped and revision > applied do
      damage(result, {:truncated, revision, applied})
    else
      result
    end
  end

  defp replay_row(row, state, fold, revision) do
    seq = sequence(row)

    with :ok <- validate_row(row, fold, Map.get(fold, :limits, %{})),
         :ok <- within_head(seq, revision),
         :ok <- identity(state, seq, row.digest) do
      role = Map.fetch!(fold.kinds, row.kind)
      {cursor, admitted} = project(state.cursor, seq, role)

      try do
        model =
          if admitted,
            do: fold.reduce.(state.model, row.kind, row.schema_version, row.payload),
            else: state.model

        {applied, _, _} = state.cursor
        seen = if seq > applied, do: Map.put(state.seen, seq, row.digest), else: state.seen
        {:ok, %{state | model: model, cursor: cursor, seen: seen}}
      catch
        _, _ -> {:error, damage(state, {:corrupt, seq, :reducer_failure})}
      end
    else
      {:error, reason} -> {:error, damage(state, {:corrupt, seq, reason})}
    end
  end

  defp identity(state, seq, digest) do
    case Map.fetch(state.seen, seq) do
      {:ok, other} when other != digest -> {:error, :sequence_identity_mismatch}
      :error when seq == elem(state.cursor, 0) -> {:error, :sequence_identity_mismatch}
      _ -> :ok
    end
  end

  defp project({applied, damaged, diagnostics}, sequence, role) do
    cursor = {:ReplayCursor, applied, damaged, []}

    order =
      if sequence < applied,
        do: :ReplayOutOfOrder,
        else: apply(@replay, :classify, [cursor, sequence])

    {:ReplayCursor, next, damaged, added} = apply(@replay, :track, [cursor, sequence, order])

    added =
      Enum.map(added, fn {:ReplayDiagnostic, seq, tag} ->
        {seq, Map.fetch!(%{ReplayGap: :gap, ReplayOutOfOrder: :out_of_order}, tag)}
      end)

    role = Map.fetch!(%{state_bearing: :StateBearing, non_state_bearing: :NonStateBearing}, role)
    {{next, damaged, added ++ diagnostics}, apply(@replay, :admits, [order, role])}
  end

  defp torn?(
         row,
         %{
           revision: revision,
           capabilities: %{append_visibility: :staged_uncommitted_tail},
           staged_tail: %{sequence: seq, nonce: nonce, uncommitted: true}
         },
         true
       ) do
    is_map(row) and seq == revision + 1 and sequence(row) == seq and
      is_binary(nonce) and byte_size(nonce) == 16 and Map.get(row, :nonce) == nonce
  end

  defp torn?(_, _, _), do: false

  # The committed head is authoritative: a row above it without staged-tail
  # provenance (handled by torn?/3 before this) is never committed state.
  defp within_head(seq, revision) when seq > revision, do: {:error, :beyond_head}
  defp within_head(_, _), do: :ok

  defp damage(state, diagnostic) do
    {applied, _, diagnostics} = state.cursor
    %{state | cursor: {applied, true, [diagnostic | diagnostics]}}
  end

  defp sequence(row) when is_map(row) do
    case Map.get(row, :sequence) do
      seq when is_integer(seq) and seq >= 1 -> seq
      _ -> 0
    end
  end

  defp sequence(_), do: 0
  defp uint?(n, low, high), do: is_integer(n) and n >= low and n <= high
  defp valid_stream?(s), do: Codec.stream?(s)
  defp proper_list?([]), do: true
  defp proper_list?([_ | rest]), do: proper_list?(rest)
  defp proper_list?(_), do: false
end
