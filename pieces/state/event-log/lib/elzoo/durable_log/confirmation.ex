# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableLog.Confirmation do
  @moduledoc false
  alias Elzoo.DurableLog.{Codec, Store}

  @max_sequence 9_223_372_036_854_775_807

  def confirm(store, stream, expected, nonce, records) do
    cond do
      not match?({_, _}, store) ->
        {:unknown, :malformed}

      not is_list(records) or List.improper?(records) or records == [] ->
        {:unknown, :malformed}

      not Codec.uint?(expected) or not Codec.nonce?(nonce) or
          expected + length(records) > @max_sequence ->
        {:unknown, :malformed}

      true ->
        case record_fold(store, records) do
          {:ok, fold} ->
            count = length(records)

            case read_candidate_range(store, stream, expected, count) do
              {:error, :caller_transaction} ->
                {:unknown, :caller_transaction}

              {:error, :unavailable} ->
                {:unknown, :unavailable}

              {:error, {:pruned, low_water}} ->
                {:unknown, {:pruned, low_water}}

              {:error, _} ->
                {:unknown, :malformed}

              {:ok, rows, head} ->
                confirm_rows(stream, expected, nonce, records, count, fold, rows, head)
            end

          :error ->
            {:unknown, :malformed}
        end
    end
  end

  defp read_candidate_range(store, stream, expected, 1) do
    case Store.read(store, :read_at, [stream, expected + 1]) do
      {:ok, :absent, head} -> {:ok, [], head}
      {:ok, row, head} when is_map(row) -> {:ok, [row], head}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :malformed}
    end
  end

  defp read_candidate_range(store, stream, expected, count) do
    Store.read(store, :read, [stream, expected + 1, count])
  end

  defp confirm_rows(stream, expected, nonce, records, count, fold, rows, head) do
    committed = strip_staged_tail(rows, head)
    avail = max(0, min(head.revision - expected, count))

    cond do
      length(committed) != avail ->
        {:unknown, :malformed}

      avail == 0 ->
        {:unknown, :unfenced}

      not valid_committed_rows?(committed, stream, expected, head, fold) ->
        {:unknown, :malformed}

      Enum.all?(committed, &(&1.nonce != nonce)) ->
        :superseded

      avail < count ->
        {:unknown, :mismatch}

      Enum.zip(committed, records)
      |> Enum.all?(fn {actual, wanted} ->
        actual.nonce == nonce and Codec.validate_row(wanted, wanted_fold(fold)) == :ok and
          actual.digest == wanted.digest and
            Codec.canonical_bytes(actual) == Codec.canonical_bytes(wanted)
      end) ->
        {:committed, expected + count}

      true ->
        {:unknown, :mismatch}
    end
  end

  defp strip_staged_tail(rows, %{
         revision: revision,
         staged_tail: %{sequence: seq, nonce: staged_nonce, uncommitted: true}
       })
       when seq == revision + 1 and is_binary(staged_nonce) and byte_size(staged_nonce) == 16 do
    Enum.reject(rows, fn row ->
      is_map(row) and Map.get(row, :sequence) == seq and Map.get(row, :nonce) == staged_nonce
    end)
  end

  defp strip_staged_tail(rows, _head), do: rows

  defp valid_committed_rows?(committed, stream, expected, head, fold) do
    committed
    |> Enum.with_index(expected + 1)
    |> Enum.all?(fn {r, seq} ->
      is_map(r) and Map.get(r, :stream) == stream and Map.get(r, :sequence) == seq and
        seq <= head.revision and seq > head.low_water and
        validate_committed_row(r, fold) == :ok
    end)
  end

  defp validate_committed_row(r, {:store_fold, fold}), do: Codec.validate_row(r, fold)

  defp validate_committed_row(r, {:no_store_fold, _wanted_fold}) do
    kind = Map.get(r, :kind)
    version = Map.get(r, :schema_version)

    if Codec.text?(kind) and Codec.small_uint?(version) do
      Codec.validate_row(r, %{kinds: %{kind => :state_bearing}, versions: [version]})
    else
      {:error, :malformed_row}
    end
  end

  defp wanted_fold({:store_fold, fold}), do: fold
  defp wanted_fold({:no_store_fold, fold}), do: fold

  def confirm_checkpoint(store, request) do
    case Store.read(store, :read_checkpoint, [
           request.stream,
           request.sequence,
           request.fold_version
         ]) do
      {:ok, :absent} ->
        {:unknown, :unfenced}

      {:ok, row} ->
        cond do
          not Codec.checkpoint_valid?(row) or row.stream != request.stream or
            row.sequence != request.sequence or row.fold_version != request.fold_version ->
            {:unknown, :malformed}

          row.nonce != request.nonce ->
            :superseded

          Codec.checkpoint_valid?(request) and
              Codec.checkpoint_bytes(row) == Codec.checkpoint_bytes(request) ->
            {:committed, request.sequence}

          true ->
            {:unknown, :mismatch}
        end

      {:error, reason} ->
        {:unknown, reason}
    end
  end

  def confirm_retention(store, request) do
    with {:ok, receipt} <- Store.read(store, :read_maintenance, [request.stream, :retain]),
         {:ok, head} <- Store.read(store, :head, [request.stream]) do
      if Codec.receipt_valid?(receipt) and receipt === request and head.low_water === request.target,
        do: {:committed, request.target},
        else: {:unknown, :unfenced}
    else
      {:error, reason} -> {:unknown, reason}
    end
  end

  def confirm_repair(store, request) do
    case Store.read(store, :read_maintenance, [request.stream, :repair_torn_tail]) do
      {:ok, receipt} ->
        if Codec.receipt_valid?(receipt) and receipt === request,
          do: {:committed, request.target},
          else: {:unknown, :unfenced}

      {:error, reason} ->
        {:unknown, reason}
    end
  end

  def confirm_ack(store, request) do
    case Store.read(store, :read_ack, [request.extra]) do
      {:ok, :absent} ->
        {:unknown, :unfenced}

      {:ok, row} ->
        cond do
          not Codec.item_valid?(row) or row.idempotency_key != request.extra ->
            {:unknown, :malformed}

          row.state == :pending ->
            {:unknown, :unfenced}

          row.ack_nonce != request.nonce ->
            :superseded

          Codec.receipt_valid?(request) and row.ack_digest == request.digest ->
            {:committed, row.sequence}

          true ->
            {:unknown, :mismatch}
        end

      {:error, reason} ->
        {:unknown, reason}
    end
  end

  defp record_fold(store, records) do
    if Enum.all?(records, &match?(%{kind: _, schema_version: _}, &1)) do
      case store do
        {_, %{fold: fold}} ->
          {:ok, {:store_fold, fold}}

        {_, _} ->
          {:ok,
           {:no_store_fold,
            %{
              kinds: Map.new(records, &{&1.kind, :state_bearing}),
              versions: Enum.map(records, & &1.schema_version)
            }}}
      end
    else
      :error
    end
  end
end
