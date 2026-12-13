# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableLog.Store do
  @moduledoc """
  Provider callbacks and the exception-safe dispatch boundary.

  `{:rejected, :caller_transaction}` and `{:error, :caller_transaction}` are an
  adapter's refusal to run inside the caller's open transaction: nothing was
  written and no statement was issued. Memory never returns them.
  """
  alias Elzoo.DurableLog.Codec
  @type store :: {module(), term()}
  @type write_result ::
          {:committed, non_neg_integer()}
          | {:conflict, map()}
          | {:rejected, atom()}
          | {:indeterminate, map()}
  @callback capabilities(store()) :: %{append_visibility: :atomic | :staged_uncommitted_tail}
  @callback head(store(), binary()) ::
              {:ok, map()} | {:error, :unavailable | :malformed | :caller_transaction}
  @callback append(store(), binary(), non_neg_integer(), [map()], [map()]) :: write_result()
  @callback read(store(), binary(), pos_integer(), pos_integer()) ::
              {:ok, [map()], map()} | {:error, term()}
  @callback read_at(store(), binary(), pos_integer()) ::
              {:ok, map() | :absent, map()} | {:error, term()}
  @callback put_checkpoint(store(), map()) :: write_result()
  @callback latest_checkpoint(store(), binary(), pos_integer()) ::
              {:ok, map() | :none} | {:error, term()}
  @callback retain(store(), binary(), non_neg_integer(), non_neg_integer(), binary()) ::
              write_result()
  @callback pending(store(), binary(), pos_integer()) :: {:ok, [map()]} | {:error, term()}
  @callback ack(store(), binary(), binary()) :: write_result()
  @callback read_ack(store(), binary()) :: {:ok, map() | :absent} | {:error, term()}
  @callback read_checkpoint(store(), binary(), non_neg_integer(), pos_integer()) ::
              {:ok, map() | :absent} | {:error, term()}
  @callback read_maintenance(store(), binary(), atom()) :: {:ok, map() | :absent} | {:error, term()}
  @callback repair_torn_tail(store(), binary(), non_neg_integer(), binary(), binary()) ::
              write_result()
  @doc """
  The committed record of `stream` whose `lookup_key` is `key`: at or below the
  head revision, above `low_water`, never a staged uncommitted tail row. A
  Store that implements it refuses an append whose key a committed, unpruned
  record of the stream already holds with `{:rejected, :duplicate_lookup_key}`
  (after the CAS check) and frees the keys of the records that retention
  deletes. Optional: only a consumer that uses lookup keys needs it.
  """
  @callback lookup(store(), binary(), binary()) :: {:ok, map() | :absent} | {:error, term()}
  @doc """
  An ordinary page and its raw head, with an opaque prefix identity from the
  same snapshot. Callers may reuse a completely verified prefix only for the
  same authoritative Store installation, stream, and row visibility, while
  identity matches and the head still covers the unpruned prefix. The token
  must change after a committed replacement or removal in the prefix even
  if head revision and low-water are unchanged. Identity may change after
  unrelated mutations. Ordinary fresh appends and rollback keep it equal.
  """
  @callback read_with_prefix_identity(store(), binary(), pos_integer(), pos_integer()) ::
              {:ok, [map()], map(), binary()} | {:error, term()}
  @callback checkpoint_snapshot(store(), binary(), pos_integer()) ::
              {:ok, map(), map() | :none} | {:error, term()}
  @callback previous_checkpoint(
              store(),
              binary(),
              non_neg_integer(),
              pos_integer(),
              non_neg_integer()
            ) :: {:ok, map() | :none} | {:error, term()}
  @callback pending_snapshot(store(), binary(), pos_integer()) ::
              {:ok, [map()], map()} | {:error, term()}
  @callback read_acks(store(), [binary()]) ::
              {:ok, %{optional(binary()) => map() | :absent}} | {:error, term()}
  @optional_callbacks lookup: 3,
                      read_with_prefix_identity: 4,
                      checkpoint_snapshot: 3,
                      previous_checkpoint: 5,
                      pending_snapshot: 3,
                      read_acks: 2
  @rejections ~w(empty_batch batch_too_large record_too_large invalid_stream invalid_revision unknown_kind unsupported_version invalid_outbox_item checkpoint_too_large checkpoint_beyond_tail checkpoint_below_low_water invalid_retention_range retention_beyond_checkpoint retention_beyond_pending_outbox torn_repair_unsupported unfenced_tail caller_transaction invalid_lookup_key duplicate_lookup_key lookup_unsupported)a

  def read(store, operation, args) do
    case invoke(store, operation, args) do
      {:reply, reply} -> if read_reply?(operation, reply), do: reply, else: {:error, :malformed}
      {:failure, _} -> {:error, :unavailable}
    end
  end

  def write(store, operation, args, request) do
    classify_write(invoke(store, operation, args), request)
  end

  def classify_write(result, request) do
    case result do
      {:reply, {:committed, revision}} when is_integer(revision) and revision >= 0 ->
        if revision === request.target,
          do: {:committed, revision},
          else: unknown(request, :malformed_reply)

      {:reply, {:conflict, %{expected: expected, observed: observed} = conflict}} ->
        if expected === request.expected and (observed == :unknown or Codec.uint?(observed)),
          do: {:conflict, conflict},
          else: unknown(request, :malformed_reply)

      {:reply, {:rejected, reason}} when reason in @rejections ->
        {:rejected, reason}

      {:reply, {:indeterminate, %{cause: cause}}}
      when cause in [:exception, :exit, :timeout, :malformed_reply, :unavailable] ->
        unknown(request, cause)

      {:reply, {:error, :unavailable}} ->
        unknown(request, :unavailable)

      {:reply, _} ->
        unknown(request, :malformed_reply)

      {:failure, cause} ->
        unknown(request, cause)
    end
  end

  def unknown(request, cause),
    do:
      {:indeterminate,
       Map.put(
         Map.take(
           request,
           [:operation, :stream, :expected, :target, :nonce, :digest]
         ),
         :cause,
         cause
       )}

  defp invoke({module, _} = store, operation, args) do
    try do
      if operation == :read_with_prefix_identity and Code.ensure_loaded?(module) and
           not function_exported?(module, operation, 4) do
        {:reply, {:error, :prefix_identity_unsupported}}
      else
        {:reply, apply(module, operation, [store | args])}
      end
    rescue
      _ -> {:failure, :exception}
    catch
      :exit, {:timeout, _} -> {:failure, :timeout}
      :exit, _ -> {:failure, :exit}
      _, _ -> {:failure, :exception}
    end
  end

  defp read_reply?(:capabilities, %{append_visibility: v}),
    do: v in [:atomic, :staged_uncommitted_tail]

  defp read_reply?(:head, {:ok, h}), do: head?(h)
  defp read_reply?(:read, {:ok, rows, h}), do: proper_list?(rows) and head?(h)

  defp read_reply?(:read_with_prefix_identity, {:ok, rows, h, identity}),
    do: proper_list?(rows) and head?(h) and prefix_identity?(identity)

  defp read_reply?(:read_with_prefix_identity, {:error, :prefix_identity_unsupported}), do: true
  defp read_reply?(:read_at, {:ok, row, h}), do: (row == :absent or is_map(row)) and head?(h)
  defp read_reply?(:pending, {:ok, rows}), do: proper_list?(rows)
  defp read_reply?(:pending_snapshot, {:ok, rows, h}), do: proper_list?(rows) and head?(h)

  defp read_reply?(:checkpoint_snapshot, {:ok, h, c}),
    do: head?(h) and (is_map(c) or c == :none)

  defp read_reply?(:previous_checkpoint, {:ok, c}), do: is_map(c) or c == :none
  defp read_reply?(:lookup, {:ok, row}), do: is_map(row) or row == :absent
  defp read_reply?(:lookup, {:error, :lookup_unsupported}), do: true

  defp read_reply?(:read_acks, {:ok, map}) when is_map(map) and not is_struct(map),
    do: Enum.all?(map, fn {k, v} -> is_binary(k) and (is_map(v) or v == :absent) end)

  defp read_reply?(op, {:ok, row})
       when op in [:read_ack, :read_checkpoint, :read_maintenance, :latest_checkpoint],
       do: is_map(row) or row in [:none, :absent]

  defp read_reply?(_, {:error, {:pruned, low}}), do: Codec.uint?(low)

  defp read_reply?(_, {:error, reason}),
    do: reason in [:unavailable, :malformed, :caller_transaction]

  defp read_reply?(_, _), do: false

  defp prefix_identity?(<<installation::128, global::signed-big-64, stream::signed-big-64>>),
    do: installation != 0 and global >= 0 and stream >= 0

  defp prefix_identity?(_), do: false

  defp head?(%{revision: r, low_water: l}), do: Codec.uint?(r) and Codec.uint?(l) and l <= r
  defp head?(_), do: false
  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_), do: false
end
