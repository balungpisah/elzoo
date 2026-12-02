# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Scheduler.Snapshot do
  @moduledoc """
  The model of a scheduler checkpoint: a self-describing JSON snapshot of one
  projection. A schedule snapshot holds the definition, the control state, the
  tick fields and the kept occurrences with every projected field; an index
  snapshot holds the registered schedule ids. Decoding is strict: any unknown
  value, missing field or other owner's marker is `:error`, and the Ledger then
  treats the checkpoint as unusable (fail closed on a pruned stream).
  """
  alias Elzoo.Scheduler.Record

  @marker "state/scheduler"
  @version 1

  @controls %{"active" => :active, "paused" => :paused, "deleted" => :deleted}
  @statuses ~w(admitted dispatched dispatch_pending dispatch_error settled expired replaced redefined)
  @origins %{"live" => :live, "offline_catch_up" => :offline_catch_up}
  @kinds %{"acknowledged" => :acknowledged, "released" => :released}
  @vias %{
    "completed" => :completed,
    "discarded" => :discarded,
    "cancelled" => :cancelled,
    "deleted" => :deleted
  }

  @doc "Encode a schedule projection (`:schedule`) or the index id list (`:index`)."
  def encode(:schedule, projection) do
    Jason.encode!(%{
      "piece" => @marker,
      "v" => @version,
      "kind" => "schedule",
      "definition" => Record.definition_map(projection.definition),
      "control" => Atom.to_string(projection.control),
      "last_recorded" => projection.last_recorded,
      "last_tick_ok_at" => projection.last_tick_ok_at,
      "last_boundary" => projection.last_boundary,
      "occurrences" =>
        projection.occurrences
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(fn {id, occ} -> encode_occurrence(id, occ) end)
    })
  end

  def encode(:index, ids) do
    Jason.encode!(%{
      "piece" => @marker,
      "v" => @version,
      "kind" => "index",
      "ids" => Enum.sort(ids)
    })
  end

  @doc """
  Decode a snapshot of `kind`. A schedule snapshot gives the projection map the
  Ledger folds from (`floor` set to the snapshot's `last_recorded`); an index
  snapshot gives the id list. `{:ok, value}` or `:error`.
  """
  def decode(kind, bytes) when is_binary(bytes) do
    case Jason.decode(bytes) do
      {:ok, %{"piece" => @marker, "v" => @version, "kind" => tag} = data} ->
        decode_kind(kind, tag, data)

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  def decode(_, _), do: :error

  defp decode_kind(:schedule, "schedule", data) when map_size(data) == 9 do
    with %{
           "definition" => definition,
           "control" => control,
           "last_recorded" => last,
           "last_tick_ok_at" => tick_at,
           "last_boundary" => boundary,
           "occurrences" => occurrences
         } <- data,
         {:ok, definition} <- Record.decode_definition(definition),
         {:ok, control} <- Map.fetch(@controls, control),
         true <- optional_instant?(last) and optional_instant?(tick_at),
         true <- optional_instant?(boundary),
         true <- is_list(occurrences),
         {:ok, occurrences} <- decode_occurrences(occurrences) do
      {:ok,
       %{
         definition: definition,
         control: control,
         last_recorded: last,
         last_tick_ok_at: tick_at,
         last_boundary: boundary,
         occurrences: occurrences,
         floor: last || 0
       }}
    else
      _ -> :error
    end
  end

  defp decode_kind(:index, "index", %{"ids" => ids} = data) when map_size(data) == 4 do
    if is_list(ids) and Enum.all?(ids, &(is_binary(&1) and &1 != "")) and
         ids == Enum.sort(Enum.uniq(ids)),
       do: {:ok, ids},
       else: :error
  end

  defp decode_kind(_, _, _), do: :error

  # ── occurrences ───────────────────────────────────────────────────

  defp encode_occurrence(id, occ) do
    occ
    |> Enum.map(fn {key, value} -> {Atom.to_string(key), encode_field(key, value)} end)
    |> Map.new()
    |> Map.put("id", id)
  end

  defp encode_field(:dispatch, dispatch), do: Record.dispatch_map(dispatch)

  defp encode_field(key, value) when key in [:status, :origin, :kind, :via],
    do: Atom.to_string(value)

  defp encode_field(_key, value), do: value

  defp decode_occurrences(list) do
    Enum.reduce_while(list, {:ok, %{}}, fn item, {:ok, acc} ->
      with %{"id" => id} when is_binary(id) and id != "" <- item,
           false <- Map.has_key?(acc, id),
           {:ok, occ} <- decode_occurrence(Map.delete(item, "id")) do
        {:cont, {:ok, Map.put(acc, id, occ)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  # Every projected occurrence carries `status` and `admitted_at`; the other
  # fields appear only when a record set them.
  defp decode_occurrence(%{"status" => status, "admitted_at" => admitted_at} = fields)
       when status in @statuses do
    if optional_instant?(admitted_at) do
      Enum.reduce_while(fields, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
        case decode_field(key, value) do
          {:ok, atom, decoded} -> {:cont, {:ok, Map.put(acc, atom, decoded)}}
          :error -> {:halt, :error}
        end
      end)
    else
      :error
    end
  end

  defp decode_occurrence(_), do: :error

  defp decode_field("status", value), do: {:ok, :status, String.to_existing_atom(value)}
  defp decode_field("admitted_at", value), do: {:ok, :admitted_at, value}
  defp decode_field("origin", value), do: lookup(@origins, value, :origin)
  defp decode_field("kind", value), do: lookup(@kinds, value, :kind)
  defp decode_field("via", value), do: lookup(@vias, value, :via)

  defp decode_field("dispatch", value) do
    case Record.decode_dispatch_map(value) do
      {:ok, dispatch} -> {:ok, :dispatch, dispatch}
      _ -> :error
    end
  end

  defp decode_field("job_id", value) when is_integer(value) and value >= 0,
    do: {:ok, :job_id, value}

  defp decode_field("by", value) when is_binary(value) and value != "", do: {:ok, :by, value}

  defp decode_field("at", value),
    do: if(Record.instant?(value), do: {:ok, :at, value}, else: :error)

  defp decode_field("to_generation", value) when is_integer(value) and value >= 0,
    do: {:ok, :to_generation, value}

  defp decode_field(_, _), do: :error

  defp lookup(table, value, key) do
    case Map.fetch(table, value) do
      {:ok, atom} -> {:ok, key, atom}
      :error -> :error
    end
  end

  defp optional_instant?(nil), do: true
  defp optional_instant?(n), do: Record.instant?(n)
end
