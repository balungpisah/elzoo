# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Outbox do
  @moduledoc """
  Committed pending offers and nonce-bound acknowledgement CAS. No dispatch.
  Store options carry the consumer's fold.destinations table and record-size limits.
  """
  alias Elzoo.DurableLog.{Codec, Store}

  defmodule Item do
    @moduledoc "An immutable committed item plus acknowledgement state."
    defstruct [
      :stream,
      :sequence,
      :position,
      :destination,
      :idempotency_key,
      :payload,
      :nonce,
      :digest,
      :ack_nonce,
      :ack_digest,
      state: :pending
    ]
  end

  def new(stream, sequence, position, destination, payload, nonce) do
    item = %Item{
      stream: stream,
      sequence: sequence,
      position: position,
      destination: destination,
      payload: payload,
      nonce: nonce,
      idempotency_key: Codec.item_key(stream, sequence, position)
    }

    %{item | digest: Codec.hash(Codec.item_bytes(item))}
  end

  def parse_id(id), do: Codec.parse_key(id)

  def pending(store, stream, limit) do
    with {:ok, rows, head} <- read_pending_snapshot(store, stream, limit) do
      if Enum.all?(
           rows,
           &(Codec.item_valid?(&1) and &1.stream == stream and &1.state == :pending and
               &1.sequence > head.low_water and &1.sequence <= head.revision and
               declared?(store, &1))
         ) and
           length(Enum.uniq_by(rows, & &1.idempotency_key)) == length(rows) and
           length(rows) <= limit do
        {:ok, Enum.sort_by(rows, &{&1.sequence, &1.position})}
      else
        {:error, :malformed}
      end
    end
  end

  defp read_pending_snapshot({module, _} = store, stream, limit) do
    if Code.ensure_loaded?(module) and function_exported?(module, :pending_snapshot, 3) do
      Store.read(store, :pending_snapshot, [stream, limit])
    else
      with {:ok, rows} <- Store.read(store, :pending, [stream, limit]),
           {:ok, head} <- Store.read(store, :head, [stream]) do
        {:ok, rows, head}
      end
    end
  end

  defp declared?(
         {_, %{fold: %{destinations: destinations}, limits: %{max_record_bytes: max}}},
         item
       ),
       do: item.destination in destinations and byte_size(item.payload) <= max

  defp declared?(_, _), do: false

  def ack(store, id, nonce) do
    with {:ok, _} <- Codec.parse_key(id), true <- Codec.nonce?(nonce) do
      request = Codec.ack_receipt(id, nonce)
      Store.write(store, :ack, [id, nonce], request)
    else
      _ -> {:rejected, :invalid_outbox_item}
    end
  end

  @doc """
  Acknowledge a batch of `{idempotency_key, nonce}` pairs. Returns a map of
  `idempotency_key => result` matching `ack/3`, or `{:rejected, :invalid_outbox_item}`
  when `pairs` is not a proper list or `store` is not a `{module, _}` Store tuple.
  Invalid pairs and duplicate `idempotency_key` entries in the same batch are
  rejected with `{:rejected, :invalid_outbox_item}` without mutating storage. Uses
  a store's native `ack_batch/2` when exported (wrapped with `Store.classify_write/2`
  and never-raise exception/exit normalization), otherwise falls back to sequential
  `ack/3`.
  """
  def ack_batch(_store, []), do: %{}

  def ack_batch({module, _} = store, pairs) when is_list(pairs) do
    if List.improper?(pairs) do
      {:rejected, :invalid_outbox_item}
    else
      do_ack_batch(store, module, pairs)
    end
  end

  def ack_batch(_store, _pairs), do: {:rejected, :invalid_outbox_item}

  defp do_ack_batch(store, module, pairs) do
    {valid_pairs, rejected} = partition_ack_pairs(pairs)

    if valid_pairs == [] do
      rejected
    else
      if Code.ensure_loaded?(module) and function_exported?(module, :ack_batch, 2) do
        requests =
          Map.new(valid_pairs, fn {id, nonce} -> {id, Codec.ack_receipt(id, nonce)} end)

        batch_results =
          try do
            case module.ack_batch(store, valid_pairs) do
              results when is_map(results) ->
                Map.new(requests, fn {id, req} ->
                  reply =
                    case Map.fetch(results, id) do
                      {:ok, value} -> {:reply, value}
                      :error -> {:failure, :malformed_reply}
                    end

                  {id, Store.classify_write(reply, req)}
                end)

              _ ->
                unknown_batch(requests, :malformed_reply)
            end
          rescue
            _ -> unknown_batch(requests, :exception)
          catch
            :exit, {:timeout, _} -> unknown_batch(requests, :timeout)
            :exit, _ -> unknown_batch(requests, :exit)
            :throw, _ -> unknown_batch(requests, :exception)
          end

        Map.merge(rejected, batch_results)
      else
        seq_results = Map.new(valid_pairs, fn {id, nonce} -> {id, ack(store, id, nonce)} end)
        Map.merge(rejected, seq_results)
      end
    end
  end

  defp partition_ack_pairs(pairs) do
    counts =
      Enum.reduce(pairs, %{}, fn
        {id, _nonce}, acc -> Map.update(acc, id, 1, &(&1 + 1))
        other, acc -> Map.update(acc, other, 1, &(&1 + 1))
      end)

    {valid_rev, rejected} =
      Enum.reduce(pairs, {[], %{}}, fn
        {id, nonce}, {v_acc, r_acc} ->
          cond do
            Map.fetch!(counts, id) > 1 ->
              {v_acc, Map.put(r_acc, id, {:rejected, :invalid_outbox_item})}

            match?({:ok, _}, Codec.parse_key(id)) and Codec.nonce?(nonce) ->
              {[{id, nonce} | v_acc], r_acc}

            true ->
              {v_acc, Map.put(r_acc, id, {:rejected, :invalid_outbox_item})}
          end

        other, {v_acc, r_acc} ->
          {v_acc, Map.put(r_acc, other, {:rejected, :invalid_outbox_item})}
      end)

    {Enum.reverse(valid_rev), rejected}
  end

  defp unknown_batch(requests, cause) do
    Map.new(requests, fn {id, req} -> {id, Store.unknown(req, cause)} end)
  end
end
