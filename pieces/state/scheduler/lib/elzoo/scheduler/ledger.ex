# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Scheduler.Ledger do
  @moduledoc """
  Durable projection of one scheduler stream (or the index stream) through the
  ready Store. A projection starts from the latest scheduler checkpoint of the
  stream (`checkpoint_version/0`, written by `Elzoo.Scheduler.compact/2` and
  `compact_index/1`) when that checkpoint is usable, else from sequence 1. It
  never starts a pruned stream (`low_water > 0`) from defaults: without a usable
  checkpoint at or above `low_water` the projection is `:unreadable`. Reads are
  bounded pages up to the sampled head revision; any record that fails
  validation or decode, a sequence gap, or an admission folded before any
  definition makes the projection `:unreadable` (fail closed — the scheduler
  never guesses durable state).
  """
  alias Elzoo.Checkpoint
  alias Elzoo.DurableLog.Store
  alias Elzoo.Scheduler.{Record, Snapshot}

  @page 500

  # "SCHD": a fold version no consumer fold of a scheduler stream uses, so a
  # consumer's own checkpoint of the stream is never taken for a seed.
  @checkpoint_version 1_396_918_340

  @doc "The fold version under which the scheduler writes its checkpoints."
  def checkpoint_version, do: @checkpoint_version

  @doc """
  `{:ok, head, projection}` where `projection` holds `definition`,
  `control` (`:active | :paused | :deleted`), `last_recorded`,
  `last_tick_ok_at`, `last_boundary` (the persisted availability boundary of
  the latest tick), `occurrences` (`encoded_id => %{status, job_id,
  admitted_at}`) and `floor` (the seed's `last_recorded`, nil when unseeded).
  `{:error, :not_found | :unreadable | :unavailable}`. An absent stream
  (`revision == 0`) projects with `definition: nil`.
  """
  def load(store, stream, fold, limits), do: load(store, stream, fold, limits, :schedule, 1)

  @doc "Project the index stream into `{:ok, head, registered_ids}`."
  def load_index(store, stream, fold, limits), do: load(store, stream, fold, limits, :index, 1)

  defp load(store, stream, fold, limits, kind, retries) do
    with {:ok, head} <- Store.read(store, :head, [stream]),
         {:ok, latest} <- Store.read(store, :latest_checkpoint, [stream, @checkpoint_version]),
         {:ok, seed} <- seed(kind, latest, stream, head),
         {:ok, seed, rows} <- seeded_rows(store, stream, seed, head) do
      finish(kind, head, seed, rows, fold, limits)
    else
      # A retention committed between the head read and a page read: start again
      # once from the new head (and its checkpoint), then fail closed.
      {:error, {:pruned, _}} when retries > 0 ->
        load(store, stream, fold, limits, kind, retries - 1)

      {:error, {:pruned, _}} ->
        {:error, :unreadable}

      {:error, :malformed} ->
        {:error, :unreadable}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Check a Store checkpoint row as a seed of `stream` at `head`: `{:ok, seed}`
  with `sequence`, `digest` and the decoded snapshot `state`, or `:invalid`.
  """
  def usable_checkpoint(kind, checkpoint, stream, head) do
    with true <- is_map(checkpoint) and Checkpoint.valid?(checkpoint),
         true <- checkpoint.stream == stream,
         true <- checkpoint.fold_version == @checkpoint_version,
         sequence = checkpoint.sequence,
         true <- sequence >= 1 and sequence >= head.low_water and sequence <= head.revision,
         true <- checkpoint.cursor == {sequence, false, []},
         [{^sequence, digest}] <- Map.to_list(checkpoint.seen),
         {:ok, state} <- Snapshot.decode(kind, checkpoint.model) do
      {:ok, %{sequence: sequence, digest: digest, state: state}}
    else
      _ -> :invalid
    end
  rescue
    _ -> :invalid
  end

  defp seed(_kind, latest, _stream, head) when latest in [:none, :absent], do: unseeded(head)

  defp seed(kind, latest, stream, head) do
    case usable_checkpoint(kind, latest, stream, head) do
      {:ok, seed} -> {:ok, seed}
      :invalid -> unseeded(head)
    end
  end

  defp unseeded(%{low_water: 0}), do: {:ok, nil}
  defp unseeded(_head), do: {:error, :unreadable}

  # Above low_water the checkpoint's own row is read too, only to check the
  # checkpoint's witness digest. A checkpoint whose witness is not the stored
  # row is unusable: full replay on an unpruned stream, else unreadable.
  defp seeded_rows(store, stream, nil, head) do
    with {:ok, rows} <- read_rows(store, stream, 1, head), do: {:ok, nil, rows}
  end

  defp seeded_rows(store, stream, %{sequence: sequence} = seed, head)
       when sequence > head.low_water do
    with {:ok, [row | rest]} <- read_rows(store, stream, sequence, head) do
      if Map.get(row, :digest) === seed.digest do
        {:ok, seed, rest}
      else
        with {:ok, nil} <- unseeded(head), do: seeded_rows(store, stream, nil, head)
      end
    end
  end

  defp seeded_rows(store, stream, seed, head) do
    with {:ok, rows} <- read_rows(store, stream, seed.sequence + 1, head), do: {:ok, seed, rows}
  end

  # Pages up to the sampled head revision only: the projection is the state
  # `as_of` that head, which every CAS append then uses as `expected`. Each
  # page must continue the sequence exactly; a gap or a short page is
  # malformed, a pruned page restarts the load.
  defp read_rows(store, stream, from, head), do: read_rows(store, stream, from, head, [])

  defp read_rows(_store, _stream, from, %{revision: revision}, acc) when from > revision,
    do: {:ok, acc |> Enum.reverse() |> Enum.concat()}

  defp read_rows(store, stream, from, head, acc) do
    limit = min(@page, head.revision - from + 1)

    case Store.read(store, :read, [stream, from, limit]) do
      {:ok, rows, _page_head} ->
        page = Enum.take(rows, limit)

        if page != [] and contiguous?(page, from),
          do: read_rows(store, stream, from + length(page), head, [page | acc]),
          else: {:error, :malformed}

      {:error, _} = error ->
        error
    end
  end

  defp contiguous?(rows, from) do
    rows
    |> Enum.with_index(from)
    |> Enum.all?(fn {row, sequence} -> is_map(row) and Map.get(row, :sequence) == sequence end)
  end

  defp finish(:schedule, head, seed, rows, fold, limits) do
    initial =
      case seed do
        nil ->
          %{
            definition: nil,
            control: :active,
            last_recorded: nil,
            last_tick_ok_at: nil,
            last_boundary: nil,
            occurrences: %{},
            floor: nil
          }

        %{state: state} ->
          state
      end

    case fold_rows(rows, fold, limits, initial, &project_row/2) do
      # A stream with records but no definition is not an absent schedule.
      {:ok, %{definition: nil}} when head.revision > 0 -> {:error, :unreadable}
      {:ok, projection} -> {:ok, head, projection}
      :error -> {:error, :unreadable}
    end
  end

  defp finish(:index, head, seed, rows, fold, limits) do
    initial = if seed, do: Map.new(seed.state, &{&1, true}), else: %{}

    case fold_rows(rows, fold, limits, initial, &index_row/2) do
      {:ok, ids} -> {:ok, head, Enum.sort(Map.keys(ids))}
      :error -> {:error, :unreadable}
    end
  end

  defp fold_rows(rows, fold, limits, initial, fun) do
    Enum.reduce_while(rows, {:ok, initial}, fn row, {:ok, acc} ->
      case Record.decode(row, fold, limits) do
        {:ok, event} ->
          case fun.(event, acc) do
            {:ok, acc2} -> {:cont, {:ok, acc2}}
            :error -> {:halt, :error}
          end

        :unreadable ->
          {:halt, :error}
      end
    end)
  end

  defp index_row({:registered, sid, _at}, ids), do: {:ok, Map.put(ids, sid, true)}
  defp index_row({:retired, sid, _at}, ids), do: {:ok, Map.delete(ids, sid)}
  defp index_row(_, _ids), do: :error

  # Terminal occurrence statuses are sticky: the first committed terminal
  # record (`settled`, `expired`, `replaced`, `redefined`) stands, so a stale
  # dispatch, settlement or slot record written after it can never resurrect
  # the occurrence into the unsettled set.
  @terminal_statuses [:settled, :expired, :replaced, :redefined]

  defp project_row({:defined, defn}, acc) do
    occurrences =
      if acc.definition != nil and defn.generation > acc.definition.generation do
        Map.new(acc.occurrences, fn {id, occ} ->
          if occ.status not in @terminal_statuses and older_generation?(id, defn.generation) do
            {id, Map.merge(occ, %{status: :redefined, to_generation: defn.generation})}
          else
            {id, occ}
          end
        end)
      else
        acc.occurrences
      end

    {:ok, %{acc | definition: defn, occurrences: occurrences}}
  end

  defp project_row({:control, tag, _at}, acc) do
    control = %{paused: :paused, resumed: :active, deleted: :deleted} |> Map.fetch!(tag)
    {:ok, %{acc | control: control}}
  end

  defp project_row({:tick, at, last, boundary, _backlog, _unsettled}, acc),
    do: {:ok, %{acc | last_recorded: last, last_tick_ok_at: at, last_boundary: boundary}}

  # An admission needs the definition it dispatches under: one folded before
  # any `schedule_defined` is a damaged stream, never a nil dereference.
  defp project_row({:slot, _slot, decision, _extra}, %{definition: nil})
       when decision in [:admitted, :replaced],
       do: :error

  defp project_row({:slot, slot, decision, extra}, acc) do
    case decision do
      :admitted ->
        {:ok, admit(acc, slot, extra.id, extra)}

      :replaced ->
        acc =
          if skip?(acc, extra.old),
            do: acc,
            else: put_occurrence(acc, extra.old, %{status: :replaced, by: extra.new})

        {:ok, admit(acc, slot, extra.new, extra)}

      _ ->
        {:ok, acc}
    end
  end

  defp project_row({:dispatch, id, phase, job_id}, acc) do
    if skip?(acc, id) do
      {:ok, acc}
    else
      # `pending`/`error` records carry no job id: never let them erase a
      # job id an earlier `dispatched` record committed.
      fields =
        if is_integer(job_id),
          do: %{status: phase_status(phase), job_id: job_id},
          else: %{status: phase_status(phase)}

      {:ok, put_occurrence(acc, id, fields)}
    end
  end

  defp project_row({:settled, id, kind, via, at}, acc) do
    if skip?(acc, id),
      do: {:ok, acc},
      else: {:ok, put_occurrence(acc, id, %{status: :settled, kind: kind, via: via, at: at})}
  end

  defp project_row({:expired, id, at}, acc) do
    if skip?(acc, id),
      do: {:ok, acc},
      else: {:ok, put_occurrence(acc, id, %{status: :expired, at: at})}
  end

  defp project_row({:redefined, id, gen}, acc) do
    if skip?(acc, id),
      do: {:ok, acc},
      else: {:ok, put_occurrence(acc, id, %{status: :redefined, to_generation: gen})}
  end

  defp project_row(_, _acc), do: :error

  defp older_generation?(id, generation) do
    case Elzoo.ScheduleOccurrence.decode_id(id) do
      {:ok, {:OccurrenceId, _, occ_gen, _}} -> occ_gen < generation
      _ -> false
    end
  end

  # A projection seeded from a checkpoint (`floor` set) holds only the
  # occurrences compaction kept; every dropped one was terminal. So a record
  # after the seed for an id the seed does not hold can only be stale: an
  # effect record for it is ignored, and so is an admission of a slot at or
  # below the seed's watermark (a live admission is always above it).
  defp skip?(acc, id), do: terminal?(acc, id) or dropped?(acc, id)

  defp dropped?(%{floor: nil}, _id), do: false
  defp dropped?(acc, id), do: not Map.has_key?(acc.occurrences, id)

  defp admit(acc, slot, id, extra) do
    stale = terminal?(acc, id) or (dropped?(acc, id) and slot <= acc.floor)

    if stale do
      acc
    else
      put_occurrence(acc, id, %{
        status: :admitted,
        origin: extra.origin,
        admitted_at: extra.at || slot,
        dispatch: acc.definition.dispatch
      })
    end
  end

  defp terminal?(acc, id) do
    case Map.get(acc.occurrences, id) do
      %{status: status} -> status in @terminal_statuses
      _ -> false
    end
  end

  defp phase_status(:dispatched), do: :dispatched
  defp phase_status(:pending), do: :dispatch_pending
  defp phase_status(:error), do: :dispatch_error

  defp put_occurrence(acc, id, fields) do
    existing = Map.get(acc.occurrences, id, %{})
    admitted_at = Map.get(fields, :admitted_at) || Map.get(existing, :admitted_at)

    %{
      acc
      | occurrences:
          Map.put(
            acc.occurrences,
            id,
            Map.merge(existing, fields) |> Map.put(:admitted_at, admitted_at)
          )
    }
  end
end
