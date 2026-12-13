# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Checkpoint do
  @moduledoc "Immutable, bounded snapshots of a complete replay prefix."
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Codec, Store}
  defstruct [:stream, :sequence, :fold_version, :model, :cursor, :seen, :nonce, :digest]

  def take(writer, stream, version, encode) when is_pid(writer),
    do: take(writer, stream, version, encode, 5_000)

  def take({store, state, limits}, stream, version, encode) do
    try do
      checkpoint = %__MODULE__{
        stream: stream,
        sequence: elem(state.cursor, 0),
        fold_version: version,
        model: encode.(state.model),
        cursor: state.cursor,
        seen: state.seen,
        nonce: :crypto.strong_rand_bytes(16)
      }

      checkpoint = %{checkpoint | digest: Codec.hash(Codec.checkpoint_bytes(checkpoint))}

      cond do
        not Codec.checkpoint_valid?(checkpoint) ->
          {:error, :malformed}

        byte_size(Codec.checkpoint_bytes(checkpoint)) + 32 > limits.max_checkpoint_bytes ->
          {:rejected, :checkpoint_too_large}

        true ->
          request = %{
            operation: :put_checkpoint,
            stream: stream,
            expected: checkpoint.sequence,
            target: checkpoint.sequence,
            nonce: checkpoint.nonce,
            digest: checkpoint.digest
          }

          Store.write(store, :put_checkpoint, [checkpoint], request)
      end
    catch
      _, _ -> {:error, :encode_failure}
    end
  end

  def take(writer, stream, version, encode, timeout) when is_pid(writer),
    do: Log.Writer.checkpoint(writer, stream, version, encode, timeout)

  def canonical_bytes(c), do: Codec.checkpoint_bytes(c)
  def valid?(c), do: Codec.checkpoint_valid?(c)

  # A tail longer than this many full 1,000-row pages is refused with
  # {:error, :tail_too_long}: a deterministic bound, never retried as
  # :unavailable. Take a checkpoint (or retain) to shorten the tail.
  @max_tail_pages 10_000

  def recover(store, stream, fold, version, decode) do
    with {:ok, head, latest} <- read_checkpoint_snapshot(store, stream, version),
         latest = bounded_latest(latest, head),
         {:ok, seed} <- select_checkpoint(store, stream, version, latest, decode, head.low_water) do
      spec = if(seed == nil, do: Map.delete(fold, :resume), else: Map.put(fold, :resume, seed))
      from = if(seed == nil, do: 1, else: elem(seed.cursor, 0) + 1)

      terminal =
        seed != nil and
          Enum.any?(elem(seed.cursor, 2), fn
            {:corrupt, _, _} -> true
            {:truncated, _, _} -> true
            _ -> false
          end)

      if terminal do
        Map.put(seed, :tail, :intact)
      else
        with {:ok, rows, head} <- read_tail(store, stream, from, [], @max_tail_pages) do
          Log.replay(rows, head, spec)
        end
      end
    end
  end

  defp read_checkpoint_snapshot({module, _} = store, stream, version) do
    if Code.ensure_loaded?(module) and function_exported?(module, :checkpoint_snapshot, 3) do
      Store.read(store, :checkpoint_snapshot, [stream, version])
    else
      with {:ok, head} <- Store.read(store, :head, [stream]),
           {:ok, latest} <- Store.read(store, :latest_checkpoint, [stream, version]) do
        {:ok, head, latest}
      end
    end
  end

  defp bounded_latest(latest, head) when is_map(latest) do
    if Codec.uint?(Map.get(latest, :sequence)) and latest.sequence > head.revision,
      do: :none,
      else: latest
  end

  defp bounded_latest(latest, _), do: latest

  defp select_checkpoint(_, _, _, :none, _, _), do: {:ok, nil}
  defp select_checkpoint(_, _, _, :absent, _, _), do: {:ok, nil}

  defp select_checkpoint(store, stream, version, c, decode, low_water) do
    seed = decode_checkpoint(c, stream, version, decode)

    cond do
      seed != nil -> {:ok, seed}
      not is_map(c) or not Codec.uint?(Map.get(c, :sequence)) -> {:ok, nil}
      true -> find_earlier(store, stream, version, c.sequence, decode, low_water)
    end
  end

  # Probes stop below low_water (ELZ-427): retention deletes every checkpoint there,
  # and a seed below it could not be followed by its pruned tail anyway.
  # When the Store exports indexed previous_checkpoint/5, each fallback step jumps
  # directly to the next stored checkpoint in [low_water, before_seq - 1].
  defp find_earlier(_, _, _, before_seq, _, low_water) when before_seq <= low_water, do: {:ok, nil}

  defp find_earlier({module, _} = store, stream, version, before_seq, decode, low_water) do
    if Code.ensure_loaded?(module) and function_exported?(module, :previous_checkpoint, 5) do
      case Store.read(store, :previous_checkpoint, [stream, before_seq, version, low_water]) do
        {:ok, :none} ->
          {:ok, nil}

        {:ok, c} ->
          case decode_checkpoint(c, stream, version, decode) do
            nil ->
              case Map.get(c, :sequence) do
                seq when is_integer(seq) and seq < before_seq and seq >= low_water ->
                  find_earlier(store, stream, version, seq, decode, low_water)

                _ ->
                  {:ok, nil}
              end

            seed ->
              {:ok, seed}
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      find_earlier_linear(store, stream, version, before_seq - 1, decode, low_water)
    end
  end

  defp find_earlier_linear(_, _, _, sequence, _, low_water) when sequence < low_water,
    do: {:ok, nil}

  defp find_earlier_linear(store, stream, version, sequence, decode, low_water) do
    case Store.read(store, :read_checkpoint, [stream, sequence, version]) do
      {:ok, c} ->
        case decode_checkpoint(c, stream, version, decode) do
          nil -> find_earlier_linear(store, stream, version, sequence - 1, decode, low_water)
          seed -> {:ok, seed}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_checkpoint(c, stream, version, decode) do
    try do
      if Codec.checkpoint_valid?(c) and c.stream == stream and c.fold_version == version do
        case decode.(c.model) do
          {:ok, model} -> %{model: model, cursor: c.cursor, seen: c.seen}
          _ -> nil
        end
      end
    catch
      _, _ -> nil
    end
  end

  defp read_tail(_store, _stream, _from, _acc, 0), do: {:error, :tail_too_long}

  defp read_tail(store, stream, from, acc, pages) do
    case Log.read(store, stream, from, 1_000) do
      {:ok, rows, head} ->
        last =
          Enum.reduce(rows, from - 1, fn row, n ->
            if is_map(row) and is_integer(Map.get(row, :sequence)),
              do: max(n, row.sequence),
              else: n
          end)

        # Pages are kept newest first and joined once: acc ++ rows per page
        # copied the whole prefix each time (#1125).
        if length(rows) == 1_000 and last >= from and last <= head.revision,
          do: read_tail(store, stream, last + 1, [rows | acc], pages - 1),
          else: {:ok, [rows | acc] |> Enum.reverse() |> Enum.concat(), head}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
