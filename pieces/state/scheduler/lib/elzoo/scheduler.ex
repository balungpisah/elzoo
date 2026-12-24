# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Scheduler do
  @moduledoc """
  `state/scheduler` (ELZ-097): durable schedule definitions and the
  caller-driven driver that turns due slots into admitted occurrences under
  `delivery/trigger`'s identity and overlap policy, then dispatches each
  admitted occurrence as an Oban job through `integration/jobs`.

  Each schedule's ledger is one Store stream (`scheduler/<schedule_id>`); a
  small index stream (`scheduler`) registers schedule ids so `tick/2`,
  `reap/2` and `list/2` can enumerate them. Every write is one atomic append
  batch under head-revision CAS; `{:conflict, _}` maps to `:contended` and
  the losing call changes nothing it had not already committed.

  `tick/2` and `reap/2` run no loop or supervisor; the consumer wires the
  timer (the `delivery/time` recipe) and supplies `now` through the bound
  clock or `opts[:now]`. Dispatch is at-least-once with occurrence-id dedup,
  never exactly-once. The piece reads no environment and starts nothing.
  """
  alias Elzoo.{Checkpoint, Jobs, ScheduleOccurrence}
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Codec, Store}
  alias Elzoo.Scheduler.{Ledger, Record, Slots, Snapshot}

  @index_stream "scheduler"
  @stream_prefix "scheduler/"
  @version 1

  @max_schedules 1_000
  @max_unsettled 1_024
  @max_slots 100
  @max_gap_ms 120_000
  @default_ttl_ms 86_400_000
  @max_ttl_ms 31_536_000_000
  @max_queue_len 128
  @max_attempts 100
  @schedule_id_pattern ~r/^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$/
  @unsettled_statuses [:admitted, :dispatched, :dispatch_pending, :dispatch_error]
  @reserved_backoff_keys ["v", "queue", "job_key"]
  @decision_keys [
    :admitted,
    :skipped,
    :replaced,
    :expired,
    :dispatched,
    :dispatch_pending,
    :dispatch_errors,
    :settled,
    :settlement_unknown,
    :contended,
    :refused,
    :backlog
  ]

  defstruct [
    :store,
    :fold,
    :limits,
    :clock,
    :oban,
    :timezone_database,
    :max_schedules,
    :max_unsettled_per_schedule,
    :max_slots_per_tick,
    :max_availability_gap_ms,
    :occurrence_ttl_ms
  ]

  @typedoc "skip | replace | {:queue, n} exactly as delivery/trigger declares."
  @type overlap_policy :: :skip | :replace | {:queue, pos_integer()}
  @type spec :: {:cron, String.t()} | {:at, non_neg_integer()}
  @type dispatch :: {String.t(), pos_integer(), map()}

  @doc "Scheduler record kinds to merge into the consumer's fold (`:non_state_bearing`)."
  def kinds, do: Record.kinds()

  @doc """
  The fold version of the scheduler's own checkpoints (`compact/2`,
  `compact_index/1`). The consumer's fold and its own checkpoints never use it.
  """
  def checkpoint_version, do: Ledger.checkpoint_version()

  @doc """
  Build a scheduler. Options:

  - `store` (required): a ready Store term `{module, opts}`; its `fold.kinds`
    must contain `kinds/0`, `1` must be in `fold.versions`,
    `limits.max_record_bytes >= 1_024` and
    `limits.max_batch_size >= 2 * max_slots_per_tick + 1` (the atomic slot
    batch; settlement, expiry and dispatch effects append in fenced chunks of
    at most `max_batch_size`).
  - `clock` (required): `:system` or a 0-arity fun returning Unix ms.
  - `oban` (required): the Oban instance reference for `Elzoo.Jobs`.
  - `timezone_database`: a `Calendar.TimeZoneDatabase` module (default
    `Calendar.UTCOnlyTimeZoneDatabase` — non-UTC schedules then refuse as
    `:invalid_spec` at `put_schedule`).
  - bounds: `max_schedules` (≤ #{@max_schedules}), `max_unsettled_per_schedule`
    (≤ #{@max_unsettled}), `max_slots_per_tick` (≤ #{@max_slots}),
    `max_availability_gap_ms`, `occurrence_ttl_ms` (the default TTL applied
    to schedules that do not declare one).
  """
  def new(opts) when is_list(opts) do
    if Keyword.keyword?(opts), do: build_scheduler(opts), else: {:error, {:invalid, :opts}}
  end

  def new(_), do: {:error, {:invalid, :opts}}

  defp build_scheduler(opts) do
    store = Keyword.get(opts, :store)

    store_opts =
      case store do
        {m, o} when is_atom(m) and is_map(o) and not is_struct(o) ->
          o

        {m, o} when is_atom(m) and is_list(o) ->
          if Keyword.keyword?(o), do: Map.new(o), else: %{}

        _ ->
          %{}
      end

    fold = Map.get(store_opts, :fold)
    limits = Map.get(store_opts, :limits)
    clock = Keyword.get(opts, :clock)
    oban = Keyword.get(opts, :oban)
    tzdb = Keyword.get(opts, :timezone_database, Calendar.UTCOnlyTimeZoneDatabase)
    max_slots = Keyword.get(opts, :max_slots_per_tick, 8)

    with {:ok, clock} <- clock(clock),
         true <-
           (is_atom(tzdb) and Code.ensure_loaded?(tzdb)) || {:error, {:invalid, :timezone_database}},
         {:ok, bounds} <- bounds(opts, max_slots),
         true <- match?({m, _} when is_atom(m), store) || {:error, {:invalid, :store}},
         true <-
           (Codec.fold_valid?(fold) and Map.take(fold.kinds, Record.kind_names()) == kinds() and
              @version in fold.versions) || {:error, {:invalid, :fold}},
         true <-
           (is_map(limits) and is_integer(Map.get(limits, :max_record_bytes)) and
              limits.max_record_bytes >= 1_024 and is_integer(Map.get(limits, :max_batch_size)) and
              limits.max_batch_size >= 2 * bounds.max_slots_per_tick + 1) ||
             {:error, {:invalid, :limits}},
         true <- valid_oban?(oban) || {:error, {:invalid, :oban}} do
      {:ok,
       %__MODULE__{
         store: store,
         fold: fold,
         limits: limits,
         clock: clock,
         oban: oban,
         timezone_database: tzdb,
         max_schedules: bounds.max_schedules,
         max_unsettled_per_schedule: bounds.max_unsettled_per_schedule,
         max_slots_per_tick: bounds.max_slots_per_tick,
         max_availability_gap_ms: bounds.max_availability_gap_ms,
         occurrence_ttl_ms: bounds.occurrence_ttl_ms
       }}
    else
      false -> {:error, {:invalid, :store}}
      {:error, _} = error -> error
    end
  end

  defp clock(:system), do: {:ok, fn -> System.system_time(:millisecond) end}
  defp clock(fun) when is_function(fun, 0), do: {:ok, fun}
  defp clock(_), do: {:error, {:invalid, :clock}}

  # The Oban instance reference `Elzoo.Jobs` accepts: a registered name
  # (atom), a pid, or a `{:via, module, term}` tuple.
  defp valid_oban?(oban),
    do:
      (is_atom(oban) and oban not in [nil, true, false]) or is_pid(oban) or
        match?({:via, module, _} when is_atom(module) and not is_nil(module), oban)

  defp bounds(opts, max_slots) do
    fields = [
      max_schedules: {1, @max_schedules},
      max_unsettled_per_schedule: {1, @max_unsettled},
      max_slots_per_tick: {1, @max_slots},
      max_availability_gap_ms: {0, @max_ttl_ms},
      occurrence_ttl_ms: {1, @max_ttl_ms}
    ]

    defaults = %{
      max_schedules: @max_schedules,
      max_unsettled_per_schedule: @max_unsettled,
      max_slots_per_tick: max_slots,
      max_availability_gap_ms: @max_gap_ms,
      occurrence_ttl_ms: @default_ttl_ms
    }

    Enum.find_value(fields, :ok, fn {key, {low, high}} ->
      value = Keyword.get(opts, key, Map.get(defaults, key))

      if is_integer(value) and value >= low and value <= high,
        do: nil,
        else: {:error, {:invalid, key}}
    end)
    |> case do
      :ok ->
        {:ok,
         Map.new(fields, fn {key, _} -> {key, Keyword.get(opts, key, Map.get(defaults, key))} end)}

      error ->
        error
    end
  end

  # ── schedule CRUD ──────────────────────────────────────────────────

  @doc """
  Create or redefine a schedule. `map` is the schedule record
  `%{schedule_id, generation, spec, timezone?, overlap_policy, dispatch,
  occurrence_ttl_ms?}`; a redefine keeps `schedule_id`, requires a strictly
  greater `generation` and records trigger's `redefined` supersessions for
  pending occurrences.
  """
  def put_schedule(scheduler, map) when is_map(map) do
    with {:ok, at} <- read_clock(scheduler),
         {:ok, defn} <- validate_schedule(scheduler, map, at) do
      stream = stream(defn.schedule_id)

      case Ledger.load(scheduler.store, stream, scheduler.fold, scheduler.limits) do
        {:error, :not_found} ->
          not_found()

        {:ok, _head, %{definition: nil}} ->
          create(scheduler, defn, at)

        {:ok, _head, %{control: :deleted}} ->
          {:error, :not_found}

        {:ok, head, %{definition: current} = projection} ->
          redefine(scheduler, head, projection, current, defn, at)

        {:error, :unreadable} ->
          {:error, :watermark_invalid}

        {:error, :unavailable} ->
          {:error, :store_unavailable}

        {:error, :caller_transaction} ->
          {:error, :caller_transaction}
      end
    end
  end

  def put_schedule(_, _), do: {:error, :invalid_schedule}

  defp create(scheduler, defn, at) do
    with :ok <- ensure_registered(scheduler, defn.schedule_id, at) do
      defn = Map.put(defn, :at, at)

      specs = [
        {"schedule_defined", Record.defined_payload(defn)},
        {"tick_recorded", Record.tick_payload(at, at, at, 0, 0)}
      ]

      case append(scheduler, stream(defn.schedule_id), 0, specs) do
        {:committed, target} ->
          {:ok, %{created: defn.schedule_id, generation: defn.generation, revision: target}}

        {:conflict, _} ->
          {:error, :contended}

        {:rejected, :caller_transaction} ->
          {:error, :caller_transaction}

        {:rejected, reason} ->
          {:error, {:invalid, reason}}

        other ->
          store_error(other)
      end
    end
  end

  defp redefine(scheduler, head, projection, current, defn, at) do
    cond do
      defn.generation <= current.generation ->
        {:error, :generation_conflict}

      true ->
        with {:ok, trigger} <- restore_trigger(projection, current) do
          case ScheduleOccurrence.redefine(trigger, trigger_schedule(defn)) do
            {:ok, _next, {:redefined, old_generation, superseded}} ->
              defn = Map.put(defn, :at, at)
              redefine_commit(scheduler, head, defn, old_generation, superseded)

            _ ->
              {:error, :watermark_invalid}
          end
        end
    end
  end

  # Commit schedule_defined (and as many occurrence_redefined rows as fit in
  # max_batch_size) atomically at head.revision. Because Ledger immediately
  # projects older-generation unsettled occurrences as :redefined upon seeing
  # schedule_defined, batch 1 is the commit point; any remaining
  # occurrence_redefined rows are best-effort audit, appended in bounded chunks
  # refreshing the stream head on contention so a concurrent tick cannot turn
  # an already committed redefinition into {:error, :contended}. A tail chunk
  # that still fails ends the tail: the reply keeps {:ok, _} with
  # audit_complete: false and the revision of the last chunk this call committed.
  defp redefine_commit(scheduler, head, defn, old_generation, superseded) do
    stream = stream(defn.schedule_id)
    encoded_superseded = Enum.map(superseded, &encode!/1)

    redefined_specs =
      Enum.map(encoded_superseded, fn encoded ->
        {"occurrence_redefined", Record.redefined_payload(encoded, defn.generation)}
      end)

    specs = [{"schedule_defined", Record.defined_payload(defn)} | redefined_specs]
    {first_batch, tail_specs} = Enum.split(specs, scheduler.limits.max_batch_size)

    case append(scheduler, stream, head.revision, first_batch) do
      {:committed, rev1} ->
        {final_rev, audit_complete} =
          append_redefined_tail(scheduler, stream, tail_specs, rev1, rev1, 5)

        {:ok,
         %{
           redefined: defn.schedule_id,
           generation: {old_generation, defn.generation},
           superseded: encoded_superseded,
           revision: final_rev,
           audit_complete: audit_complete
         }}

      {:conflict, _} ->
        {:error, :contended}

      {:rejected, :caller_transaction} ->
        {:error, :caller_transaction}

      {:rejected, reason} ->
        {:error, {:invalid, reason}}

      other ->
        store_error(other)
    end
  end

  # `committed` is the revision of the last batch this call committed (the
  # reply's revision); `expected` is the head the next chunk is appended at,
  # which a conflict moves to another writer's head without changing `committed`.
  defp append_redefined_tail(_scheduler, _stream, [], committed, _expected, _retries),
    do: {committed, true}

  defp append_redefined_tail(scheduler, stream, specs, committed, expected, retries) do
    {chunk, rest} = Enum.split(specs, scheduler.limits.max_batch_size)

    case append(scheduler, stream, expected, chunk) do
      {:committed, next_revision} ->
        append_redefined_tail(scheduler, stream, rest, next_revision, next_revision, 5)

      {:conflict, _} when retries > 0 ->
        case Elzoo.DurableLog.Store.read(scheduler.store, :head, [stream]) do
          {:ok, %{revision: current_rev}} ->
            append_redefined_tail(scheduler, stream, specs, committed, current_rev, retries - 1)

          _ ->
            {committed, false}
        end

      _ ->
        {committed, false}
    end
  end

  defp restore_trigger(projection, defn) do
    restore_trigger(projection, defn, unsettled_ids(projection))
  end

  defp restore_trigger(projection, defn, unsettled_encoded) do
    last = projection.last_recorded || 0
    unsettled = Enum.map(unsettled_encoded, &decode_id!/1)

    case ScheduleOccurrence.restore(trigger_schedule(defn), last, unsettled) do
      {:ok, state} -> {:ok, state}
      _ -> {:error, :watermark_invalid}
    end
  end

  defp trigger_schedule(defn),
    do: %{
      schedule_id: defn.schedule_id,
      generation: defn.generation,
      policy: defn.overlap_policy,
      payload: "#{defn.generation}:#{defn.schedule_id}"
    }

  defp ensure_registered(scheduler, schedule_id, at) do
    case Ledger.load_index(scheduler.store, @index_stream, scheduler.fold, scheduler.limits) do
      {:ok, head, ids} ->
        cond do
          length(ids) >= scheduler.max_schedules and schedule_id not in ids ->
            {:error, :invalid_schedule}

          schedule_id in ids ->
            :ok

          true ->
            case append(scheduler, @index_stream, head.revision, [
                   {"index_registered", Record.index_payload(schedule_id, at)}
                 ]) do
              {:committed, _} -> :ok
              {:conflict, _} -> {:error, :contended}
              {:rejected, :caller_transaction} -> {:error, :caller_transaction}
              {:rejected, _} -> {:error, :invalid_schedule}
              other -> store_error(other)
            end
        end

      {:error, :not_found} ->
        case append(scheduler, @index_stream, 0, [
               {"index_registered", Record.index_payload(schedule_id, at)}
             ]) do
          {:committed, _} -> :ok
          {:conflict, _} -> {:error, :contended}
          {:rejected, :caller_transaction} -> {:error, :caller_transaction}
          {:rejected, _} -> {:error, :invalid_schedule}
          other -> store_error(other)
        end

      {:error, :unreadable} ->
        {:error, :watermark_invalid}

      {:error, :unavailable} ->
        {:error, :store_unavailable}

      {:error, :caller_transaction} ->
        {:error, :caller_transaction}
    end
  end

  @doc "Pause slot evaluation for the schedule (durable transition; in-flight occurrences are untouched)."
  def pause(scheduler, schedule_id), do: control(scheduler, schedule_id, :paused, "schedule_paused")

  @doc "Resume a paused schedule."
  def resume(scheduler, schedule_id),
    do: control(scheduler, schedule_id, :active, "schedule_resumed")

  defp control(scheduler, schedule_id, want, kind) do
    with :ok <- schedule_id(schedule_id),
         {:ok, head, projection} <- load_schedulable(scheduler, schedule_id) do
      cond do
        projection.control == :deleted ->
          {:error, :not_found}

        projection.control == want ->
          {:ok, %{schedule: schedule_id, control: want, revision: head.revision}}

        true ->
          with {:ok, at} <- read_clock(scheduler) do
            case append(scheduler, stream(schedule_id), head.revision, [
                   {kind, Record.control_payload(at)}
                 ]) do
              {:committed, target} ->
                {:ok, %{schedule: schedule_id, control: want, revision: target}}

              {:conflict, _} ->
                {:error, :contended}

              {:rejected, :caller_transaction} ->
                {:error, :caller_transaction}

              {:rejected, reason} ->
                {:error, {:invalid, reason}}

              other ->
                store_error(other)
            end
          end
      end
    end
  end

  @doc """
  Retire the schedule: unsettled occurrences are recorded `released`, their
  Oban jobs cancelled through `Elzoo.Jobs.cancel/3`, pending slots stop and
  the index entry is retired.
  """
  def delete(scheduler, schedule_id) do
    with :ok <- schedule_id(schedule_id),
         {:ok, head, projection} <- load_schedulable(scheduler, schedule_id),
         {:ok, at} <- read_clock(scheduler) do
      unsettled = unsettled_ids(projection)

      # Commit schedule_deleted and occurrence_settled together in one atomic
      # batch whenever they fit; when unsettled + 1 exceeds max_batch_size,
      # schedule_deleted commits in batch 1 so no concurrent admission or
      # dispatch can interleave, and retrying delete/2 drains any tail rows.
      with {:ok, target} <-
             delete_commit(scheduler, schedule_id, projection, unsettled, head.revision, at),
           :ok <- cancel_jobs(scheduler, projection),
           :ok <- retire_index(scheduler, schedule_id, at) do
        {:ok,
         %{schedule: schedule_id, control: :deleted, released: length(unsettled), revision: target}}
      end
    end
  end

  defp delete_commit(scheduler, schedule_id, projection, unsettled, revision, at) do
    stream = stream(schedule_id)

    settled_specs =
      Enum.map(unsettled, fn id ->
        {"occurrence_settled", Record.settled_payload(id, :released, :deleted, at)}
      end)

    specs =
      if projection.control == :deleted,
        do: settled_specs,
        else: [{"schedule_deleted", Record.control_payload(at)} | settled_specs]

    case append_specs_fenced(scheduler, stream, specs, revision) do
      {:committed, target} -> {:ok, target}
      {:conflict, _} -> {:error, :contended}
      {:rejected, :caller_transaction} -> {:error, :caller_transaction}
      {:rejected, reason} -> {:error, {:invalid, reason}}
      other -> store_error(other)
    end
  end

  defp append_specs_fenced(_scheduler, _stream, [], revision), do: {:committed, revision}

  defp append_specs_fenced(scheduler, stream, specs, revision) do
    {chunk, rest} = Enum.split(specs, scheduler.limits.max_batch_size)

    case append(scheduler, stream, revision, chunk) do
      {:committed, next_revision} -> append_specs_fenced(scheduler, stream, rest, next_revision)
      other -> other
    end
  end

  # Retry cancellation even for already released occurrences: a crash or a
  # failed cancellation after the terminal ledger commit must remain repairable
  # by repeating delete. Keep each occurrence's original dispatch queue.
  defp cancel_jobs(scheduler, projection) do
    Enum.each(projection.occurrences, fn {id, occ} ->
      {queue, _, _} = Map.get(occ, :dispatch, projection.definition.dispatch)
      Jobs.cancel(scheduler.oban, queue, id)
    end)
  end

  defp retire_index(scheduler, schedule_id, at) do
    case Ledger.load_index(scheduler.store, @index_stream, scheduler.fold, scheduler.limits) do
      {:ok, head, ids} ->
        if schedule_id in ids do
          case append(scheduler, @index_stream, head.revision, [
                 {"index_retired", Record.index_payload(schedule_id, at)}
               ]) do
            {:committed, _} -> :ok
            {:conflict, _} -> {:error, :contended}
            {:rejected, :caller_transaction} -> {:error, :caller_transaction}
            other -> store_error(other)
          end
        else
          :ok
        end

      {:error, :unavailable} ->
        {:error, :store_unavailable}

      {:error, :caller_transaction} ->
        {:error, :caller_transaction}

      {:error, _} ->
        {:error, :watermark_invalid}
    end
  end

  @doc "The schedule's durable definition record, or `:not_found`."
  def get(scheduler, schedule_id) do
    with :ok <- schedule_id(schedule_id),
         {:ok, _head, projection} <- load_schedulable(scheduler, schedule_id) do
      {:ok, Map.delete(projection.definition, :at)}
    end
  end

  @doc """
  Schedule state, watermark, `last_tick_ok_at`, unsettled count and
  dispatch-pending count `as_of` a head revision.
  """
  def status(scheduler, schedule_id) do
    with :ok <- schedule_id(schedule_id),
         {:ok, head, projection} <- load_schedulable(scheduler, schedule_id) do
      unsettled = unsettled(projection)

      {:ok,
       %{
         schedule: schedule_id,
         state: projection.control,
         generation: projection.definition.generation,
         watermark: projection.last_recorded,
         last_tick_ok_at: projection.last_tick_ok_at,
         unsettled: length(unsettled),
         dispatch_pending: Enum.count(unsettled, fn {_id, o} -> is_nil(Map.get(o, :job_id)) end),
         as_of: head.revision
       }}
    end
  end

  @doc "List the durable status of every indexed schedule (`limit` bounds the page)."
  def list(scheduler, opts \\ []) do
    with :ok <- if(Keyword.keyword?(opts), do: :ok, else: {:error, :invalid_opts}),
         limit = Keyword.get(opts, :limit, scheduler.max_schedules),
         :ok <- if(is_integer(limit) and limit >= 0, do: :ok, else: {:error, :invalid_opts}) do
      case Ledger.load_index(scheduler.store, @index_stream, scheduler.fold, scheduler.limits) do
        {:error, :not_found} ->
          {:ok, []}

        {:ok, _head, ids} ->
          result =
            ids
            |> Enum.take(min(limit, scheduler.max_schedules))
            |> Enum.map(&{&1, status(scheduler, &1)})
            |> Enum.flat_map(fn
              {_id, {:ok, status}} -> [status]
              # A phantom index entry of a crashed create (documented limit).
              {_id, {:error, :not_found}} -> []
              # Never hide a schedule the scheduler can no longer read.
              {id, {:error, reason}} -> [%{schedule: id, error: reason}]
            end)

          {:ok, result}

        {:error, :unreadable} ->
          {:error, :watermark_invalid}

        {:error, :unavailable} ->
          {:error, :store_unavailable}

        {:error, :caller_transaction} ->
          {:error, :caller_transaction}
      end
    end
  end

  defp load_schedulable(scheduler, schedule_id) do
    case Ledger.load(scheduler.store, stream(schedule_id), scheduler.fold, scheduler.limits) do
      {:error, :not_found} -> {:error, :not_found}
      {:ok, _head, %{definition: nil}} -> {:error, :not_found}
      {:ok, head, projection} -> {:ok, head, projection}
      {:error, :unreadable} -> {:error, :watermark_invalid}
      {:error, :unavailable} -> {:error, :store_unavailable}
      {:error, :caller_transaction} -> {:error, :caller_transaction}
    end
  end

  # ── tick ───────────────────────────────────────────────────────────

  @doc """
  One caller-driven evaluation round over every active indexed schedule. Each
  schedule: reconcile settlements of already-dispatched occurrences from Oban
  job state through a fenced chunked append, reload, then restore trigger
  state from durable `last_recorded` + the post-settlement unsettled ledger +
  `last_tick_ok_at`, compute the availability boundary (the persisted
  `last_boundary`, or `last_tick_ok_at` when `now - last_tick_ok_at <=
  max_availability_gap_ms`, else `now`), evaluate at most
  `max_slots_per_tick` earliest due slots in UTC-instant order, `admit_slots`,
  and commit slot decisions + watermark (last evaluated instant only) +
  trigger state + `last_tick_ok_at` + boundary + unsettled count as one
  atomic batch under stream-head CAS. Admitted occurrences then dispatch as
  Oban jobs (`job_key` = encoded occurrence id) with the outcome persisted
  through a fenced append. Returns `%{schedule_id => decisions}`, or
  `{:error, :invalid_opts}` for non-keyword `opts`, `{:error, :invalid_clock}`
  when `opts[:now]` or `clock.()` is invalid, or `{:error, reason}` when the
  index stream cannot be enumerated — an absent index reads as no schedules,
  a corrupt one fails closed.
  """
  def tick(scheduler, opts \\ []) do
    with {:ok, now} <- resolve_now(scheduler, opts),
         {:ok, ids} <- active_ids(scheduler) do
      Map.new(ids, &{&1, contained(&1, fn -> tick_schedule(scheduler, &1, now) end)})
    end
  end

  # One schedule's failure never stops the round: an exception, exit or throw
  # in its evaluation is that schedule's `refused: :exception` decision, with
  # the same bounded tick telemetry, and the other schedules still run.
  defp contained(schedule_id, fun) do
    fun.()
  rescue
    _ -> exception_decision(schedule_id)
  catch
    _, _ -> exception_decision(schedule_id)
  end

  defp exception_decision(schedule_id) do
    result = decision(refused: :exception)
    telemetry(schedule_id, :tick, Map.take(result, @decision_keys))
    result
  end

  defp tick_schedule(scheduler, schedule_id, now) do
    result =
      with {:ok, head, projection} <- tick_load(scheduler, schedule_id),
           {:ok, projection} <- tick_gate(scheduler, projection, now),
           {:spec, spec} when spec != :invalid <-
             {:spec, spec(scheduler, projection.definition.spec)},
           {:ok, emissions, backlog} <-
             Slots.due(
               spec,
               projection.definition.timezone,
               scheduler.timezone_database,
               projection.last_recorded,
               now,
               scheduler.max_slots_per_tick
             ) do
        admit_and_commit(scheduler, schedule_id, head, projection, emissions, backlog, now)
      else
        {:refused, reason} -> decision(refused: reason)
        {:error, reason} -> decision(refused: reason)
        {:spec, :invalid} -> decision(refused: :invalid_spec)
      end

    telemetry(schedule_id, :tick, Map.take(result, @decision_keys))
    result
  end

  defp tick_load(scheduler, schedule_id) do
    case Ledger.load(scheduler.store, stream(schedule_id), scheduler.fold, scheduler.limits) do
      {:ok, _head, %{control: :deleted}} -> {:error, :retired}
      {:ok, _head, %{definition: nil}} -> {:error, :not_found}
      {:ok, head, projection} -> {:ok, head, projection}
      {:error, :not_found} -> {:error, :not_found}
      {:error, :unreadable} -> {:error, :watermark_invalid}
      {:error, :unavailable} -> {:error, :store_unavailable}
      {:error, :caller_transaction} -> {:error, :caller_transaction}
    end
  end

  defp tick_gate(_scheduler, projection, now) do
    cond do
      projection.control == :paused -> {:refused, :paused}
      not is_integer(projection.last_recorded) -> {:refused, :watermark_invalid}
      not is_integer(projection.last_tick_ok_at) -> {:refused, :watermark_invalid}
      projection.last_tick_ok_at > now -> {:refused, :watermark_invalid}
      true -> {:ok, projection}
    end
  end

  # The availability boundary is the classification threshold persisted by the
  # last committed tick, not the last tick instant: slots a bounded tick left
  # unevaluated keep the live/offline classification they would have had, so
  # truncation never turns known-available backlog into offline catch-up. A
  # silence longer than `max_availability_gap_ms` is genuine downtime — every
  # still-pending slot passed while offline — so the boundary jumps to `now`.
  defp boundary(projection, now, max_gap_ms) do
    if now - projection.last_tick_ok_at <= max_gap_ms,
      do: projection.last_boundary || projection.last_tick_ok_at,
      else: now
  end

  # Derived settlement scan over Oban state, returning `[{encoded_id, kind,
  # via}]` facts. Runs BEFORE admission so a job that completed since the last
  # tick frees its overlap slot within the same tick; the facts are committed
  # through the fenced append and admission then reads post-settlement state.
  # In-flight states yield no fact; an unreadable state is
  # :settlement_unknown and never guessed.
  defp scan_settlements(scheduler, projection) do
    Enum.reduce(unsettled(projection), {[], %{settled: 0, settlement_unknown: 0}, false}, fn
      {id, %{job_id: job_id}}, {facts, counts, unavailable} when is_integer(job_id) ->
        case Jobs.state_by_id(scheduler.oban, job_id) do
          {:ok, {_id, "completed"}} ->
            {[{id, :acknowledged, :completed} | facts], %{counts | settled: counts.settled + 1},
             unavailable}

          {:ok, {_id, state}} when state in ["discarded", "cancelled"] ->
            {[{id, :released, String.to_atom(state)} | facts],
             %{counts | settled: counts.settled + 1}, unavailable}

          {:ok, {_id, _in_flight}} ->
            {facts, counts, unavailable}

          _ ->
            {facts, %{counts | settlement_unknown: counts.settlement_unknown + 1}, true}
        end

      _id_occ, acc ->
        acc
    end)
  end

  defp admit_and_commit(scheduler, schedule_id, head, projection, emissions, backlog, now) do
    b = boundary(projection, now, scheduler.max_availability_gap_ms)
    winners = for {instant, :win} <- emissions, do: instant
    ambiguous = for {instant, :ambiguous} <- emissions, do: instant

    {settle_facts, settle_counts, jobs_unavailable} = scan_settlements(scheduler, projection)

    settle_entries =
      Enum.map(settle_facts, fn {id, kind, via} ->
        {id, {"occurrence_settled", Record.settled_payload(id, kind, via, now)}, :effect}
      end)

    # Settlements commit first through the fenced chunked append, then the
    # stream is reloaded: admission sees post-settlement state (a completed
    # job's overlap slot is already free) and the slot batch gets a fresh
    # head revision. A conflict here abandons only this tick's admission.
    case commit_settlements(scheduler, schedule_id, head, projection, settle_entries) do
      {:ok, head2, projection2} ->
        with {:ok, trigger} <- restore_trigger(projection2, projection2.definition),
             {:ok, next_trigger, trigger_decisions} <-
               ScheduleOccurrence.admit_slots(
                 trigger,
                 winners,
                 %{now_unix_ms: now, available_since_unix_ms: b}
               ) do
          slot_records =
            Enum.map(trigger_decisions, &decision_record(&1, now, b)) ++
              Enum.map(
                ambiguous,
                &{"slot_decided",
                 Record.slot_payload(&1, %{"decision" => "skipped", "reason" => "ambiguous"})}
              )

          {:ok, inspected} = ScheduleOccurrence.inspect_state(next_trigger)

          new_watermark =
            case List.last(emissions) do
              nil -> projection2.last_recorded
              {instant, _} -> instant
            end

          # One atomic batch: slot decisions and the tick record commit or
          # nothing does, so the watermark never advances past an uncommitted
          # decision and a concurrent write forces :contended.
          specs =
            slot_records ++
              [
                {"tick_recorded",
                 Record.tick_payload(
                   now,
                   new_watermark,
                   b,
                   backlog,
                   length(inspected.unsettled)
                 )}
              ]

          case append(scheduler, stream(schedule_id), head2.revision, specs) do
            {:committed, _} ->
              committed =
                merge_projection(
                  projection2,
                  trigger_decisions,
                  b,
                  new_watermark,
                  now
                )

              dispatch_committed(
                scheduler,
                schedule_id,
                committed,
                trigger_decisions,
                ambiguous,
                backlog,
                settle_counts,
                jobs_unavailable,
                now
              )

            {:conflict, _} ->
              decision(contended: true, backlog: backlog)

            {:rejected, reason} ->
              decision(refused: reason)

            {:indeterminate, _} ->
              decision(refused: :store_indeterminate)
          end
        else
          {:error, :watermark_invalid} -> decision(refused: :watermark_invalid)
          {:error, _} -> decision(refused: :invalid_slots)
        end

      :contended ->
        decision(contended: true, backlog: backlog)

      {:error, reason} ->
        decision(refused: reason)
    end
  end

  # `{:ok, head, projection}` with settlements applied (a no-op reload when
  # there is nothing to settle), `:contended` or `{:error, reason}`.
  defp commit_settlements(_scheduler, _schedule_id, head, projection, []) do
    {:ok, head, projection}
  end

  defp commit_settlements(scheduler, schedule_id, head, _projection, entries) do
    stream = stream(schedule_id)

    case append_fenced(scheduler, stream, entries, head.revision) do
      {:ok, revision} ->
        case Ledger.load(scheduler.store, stream, scheduler.fold, scheduler.limits) do
          {:ok, %{revision: ^revision} = head, projection} -> {:ok, head, projection}
          {:ok, _, _} -> :contended
          {:error, :unavailable} -> {:error, :store_unavailable}
          {:error, :caller_transaction} -> {:error, :caller_transaction}
          {:error, _} -> {:error, :watermark_invalid}
        end

      {:error, :contended} ->
        :contended

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decision_record({:occurrence, id, origin}, now, _b),
    do:
      {"slot_decided",
       Record.slot_payload(elem(id, 3), %{
         "decision" => "admitted",
         "id" => encode!(id),
         "origin" => Atom.to_string(origin),
         "at" => now
       })}

  defp decision_record({:skipped, slot, reason}, _now, _b),
    do:
      {"slot_decided",
       Record.slot_payload(slot, %{"decision" => "skipped", "reason" => Atom.to_string(reason)})}

  # Trigger's `{:replaced, old, new}` carries no origin; the new occurrence's
  # classification follows the same rule trigger applies — its instant before
  # the availability boundary is `:offline_catch_up`, otherwise `:live`.
  defp decision_record({:replaced, old, new}, now, b),
    do:
      {"slot_decided",
       Record.slot_payload(elem(new, 3), %{
         "decision" => "replaced",
         "old" => encode!(old),
         "new" => encode!(new),
         "origin" => Atom.to_string(replaced_origin(new, b)),
         "at" => now
       })}

  defp decision_record({:already_recorded, slot}, _now, _b),
    do: {"slot_decided", Record.slot_payload(slot, %{"decision" => "already_recorded"})}

  defp replaced_origin(id, b), do: if(elem(id, 3) < b, do: :offline_catch_up, else: :live)

  # Apply the committed slot batch to the in-memory projection so dispatch
  # sees the post-admission world without a second durable read: slot
  # decisions admit/replace and the tick fields (watermark, boundary,
  # last_tick_ok_at) advance together. Settlements are already durable — the
  # projection was reloaded after their fenced commit.
  defp merge_projection(projection, trigger_decisions, b, new_watermark, now) do
    occurrences =
      Enum.reduce(trigger_decisions, projection.occurrences, fn
        {:occurrence, id, origin}, acc ->
          Map.put(acc, encode!(id), %{status: :admitted, origin: origin, admitted_at: now})

        {:replaced, old, new}, acc ->
          acc
          |> Map.put(encode!(old), %{status: :replaced, by: encode!(new)})
          |> Map.put(encode!(new), %{
            status: :admitted,
            origin: replaced_origin(new, b),
            admitted_at: now
          })

        _, acc ->
          acc
      end)

    %{
      projection
      | occurrences: occurrences,
        last_tick_ok_at: now,
        last_boundary: b,
        last_recorded: new_watermark
    }
  end

  # Post-commit dispatch: enqueue every still-unsettled occurrence that has no
  # recorded job, then persist the dispatch outcome through a fenced append.
  # `settle_counts`/`jobs_unavailable` come from the pre-admission scan whose
  # records already committed with the tick batch.
  defp dispatch_committed(
         scheduler,
         schedule_id,
         projection,
         trigger_decisions,
         ambiguous,
         backlog,
         settle_counts,
         jobs_unavailable,
         now
       ) do
    dispatch_results =
      unsettled(projection)
      |> Enum.reject(fn {_id, occ} -> is_integer(Map.get(occ, :job_id)) end)
      |> Enum.map(fn {id, _occ} -> dispatch_one(scheduler, schedule_id, id, now) end)

    entries =
      dispatch_results
      |> Enum.reject(&match?({:suppressed, _}, &1))
      |> Enum.reject(&match?({:expired, _}, &1))
      |> Enum.map(fn
        {:dispatched, id, job_id} ->
          {id,
           {"occurrence_dispatch", Record.dispatch_record_payload(id, "dispatched", job_id, nil)},
           {:dispatch, "dispatched", job_id}}

        {:pending, id} ->
          {id,
           {"occurrence_dispatch",
            Record.dispatch_record_payload(id, "pending", nil, "unique_lock_held")},
           {:dispatch, "pending", nil}}

        {:error, id, detail} ->
          {id, {"occurrence_dispatch", Record.dispatch_record_payload(id, "error", nil, detail)},
           {:dispatch, "error", nil}}
      end)

    {contended, append_error} =
      case entries do
        [] ->
          {false, nil}

        _ ->
          case append_fenced(scheduler, stream(schedule_id), entries) do
            {:ok, _} -> {false, nil}
            {:error, :contended} -> {true, nil}
            {:error, reason} -> {false, reason}
          end
      end

    # Cover the interval between the post-enqueue check and the dispatch
    # record append as well: if a terminal transition won there, cancellation
    # still reaches the just-enqueued job even without a persisted job id.
    case Ledger.load(scheduler.store, stream(schedule_id), scheduler.fold, scheduler.limits) do
      {:ok, _, current} ->
        Enum.each(dispatch_results, fn
          {:dispatched, id, _} ->
            if dispatchable(current, id) == :suppressed do
              {queue, _, _} = projection.definition.dispatch
              Jobs.cancel(scheduler.oban, queue, id)
            end

          _ ->
            :ok
        end)

      _ ->
        :ok
    end

    if jobs_unavailable, do: telemetry(schedule_id, :settlement_unknown, %{})

    Enum.each(trigger_decisions, fn
      {:occurrence, id, origin} ->
        telemetry(schedule_id, :admitted, %{occurrence: encode!(id), origin: origin})

      {:replaced, _old, new} ->
        telemetry(schedule_id, :admitted, %{
          occurrence: encode!(new),
          origin: replaced_origin(new, projection.last_boundary)
        })

      _ ->
        :ok
    end)

    Enum.each(dispatch_results, fn
      {:error, id, _} -> telemetry(schedule_id, :dispatch_error, %{occurrence: id})
      _ -> :ok
    end)

    admitted = Enum.count(trigger_decisions, &match?({:occurrence, _, _}, &1))

    decision(
      admitted: admitted,
      expired: Enum.count(dispatch_results, &match?({:expired, _}, &1)),
      skipped: Enum.count(trigger_decisions, &match?({:skipped, _, _}, &1)) + length(ambiguous),
      replaced: Enum.count(trigger_decisions, &match?({:replaced, _, _}, &1)),
      dispatched: Enum.count(dispatch_results, &match?({:dispatched, _, _}, &1)),
      dispatch_pending: Enum.count(dispatch_results, &match?({:pending, _}, &1)),
      dispatch_errors: Enum.count(dispatch_results, &match?({:error, _, _}, &1)),
      settled: settle_counts.settled,
      settlement_unknown: settle_counts.settlement_unknown,
      contended: contended,
      refused: append_error,
      backlog: backlog
    )
  end

  defp dispatch_one(scheduler, schedule_id, id, now) do
    stream = stream(schedule_id)

    with {:ok, head, projection} <-
           Ledger.load(scheduler.store, stream, scheduler.fold, scheduler.limits),
         {:ok, occ} <- dispatchable(projection, id) do
      {queue, max_attempts, backoff} = Map.get(occ, :dispatch, projection.definition.dispatch)

      if older_than?(occ, ttl(projection.definition), now) do
        case append_fenced(
               scheduler,
               stream,
               [
                 {id, {"occurrence_expired", Record.expired_payload(id, now)}, :effect}
               ],
               head.revision
             ) do
          {:ok, _} ->
            Jobs.cancel(scheduler.oban, queue, id)
            telemetry(schedule_id, :expired, %{occurrence: id})
            {:expired, id}

          {:error, reason} ->
            {:error, id, dispatch_detail(reason)}
        end
      else
        changeset = Jobs.changeset(queue, id, max_attempts, backoff)

        case Jobs.enqueue(scheduler.oban, changeset) do
          {:ok, job_id} ->
            # Delete/reap/redefine may win while enqueue is in progress. The
            # post-send check cancels that job instead of recording a stale
            # success. Cancellation is the jobs boundary's best-effort action;
            # it cannot undo work a runner has already performed.
            case Ledger.load(scheduler.store, stream, scheduler.fold, scheduler.limits) do
              {:ok, _, current} ->
                case dispatchable(current, id) do
                  {:ok, _} ->
                    {:dispatched, id, job_id}

                  :suppressed ->
                    Jobs.cancel(scheduler.oban, queue, id)
                    {:suppressed, id}
                end

              _ ->
                {:error, id, "store_unavailable"}
            end

          {:retry, :unique_lock_held} ->
            {:pending, id}

          {:error, reason} ->
            {:error, id, dispatch_detail(reason)}
        end
      end
    else
      :suppressed -> {:suppressed, id}
      {:error, _} -> {:error, id, "store_unavailable"}
    end
  end

  defp dispatchable(projection, id) do
    with false <- projection.control == :deleted,
         %{status: status} = occ <- Map.get(projection.occurrences, id),
         true <- status in @unsettled_statuses,
         {:ok, {:OccurrenceId, _, generation, _}} <- ScheduleOccurrence.decode_id(id),
         true <- generation == projection.definition.generation do
      {:ok, occ}
    else
      _ -> :suppressed
    end
  end

  # Provider errors may contain args or classified content. Persist only this
  # finite reason vocabulary, never inspect arbitrary changesets/exceptions.
  defp dispatch_detail(reason)
       when reason in [
              :exit,
              :unavailable,
              :timeout,
              :contended,
              :store_unavailable,
              :store_indeterminate
            ],
       do: Atom.to_string(reason)

  defp dispatch_detail({:exception, _}), do: "exception"
  defp dispatch_detail(_), do: "enqueue"

  # Fenced chunked appends carry a revision chain across all chunks. A changed
  # head is contention, never permission to rebase an old effect onto new
  # state. Only dispatch starts at a freshly read head; it also revalidates the
  # occurrence and never downgrades a recorded job to pending/error.
  defp append_fenced(scheduler, stream, entries, expected \\ nil) do
    case Ledger.load(scheduler.store, stream, scheduler.fold, scheduler.limits) do
      {:ok, head, projection} ->
        if not is_nil(expected) and head.revision != expected do
          {:error, :contended}
        else
          kept = for {id, spec, check} <- entries, keep_entry?(projection, id, check), do: spec

          case Enum.split(kept, scheduler.limits.max_batch_size) do
            {[], _} ->
              {:ok, head.revision}

            {chunk, rest} ->
              case append(scheduler, stream, head.revision, chunk) do
                {:committed, revision} when rest == [] -> {:ok, revision}
                {:committed, revision} -> append_fenced(scheduler, stream, entries, revision)
                {:conflict, _} -> {:error, :contended}
                {:rejected, reason} -> {:error, reason}
                {:indeterminate, _} -> {:error, :store_indeterminate}
              end
          end
        end

      {:error, :unavailable} ->
        {:error, :store_unavailable}

      {:error, :caller_transaction} ->
        {:error, :caller_transaction}

      {:error, _} ->
        {:error, :watermark_invalid}
    end
  end

  defp keep_entry?(projection, id, check) do
    with %{status: status} = occ <- Map.get(projection.occurrences, id),
         true <- status in @unsettled_statuses do
      case check do
        :effect ->
          true

        {:dispatch, phase, job_id} ->
          match?({:ok, _}, dispatchable(projection, id)) and
            not is_integer(Map.get(occ, :job_id)) and
            not (status == dispatch_status(phase) and Map.get(occ, :job_id) == job_id)
      end
    else
      _ -> false
    end
  end

  defp dispatch_status("dispatched"), do: :dispatched
  defp dispatch_status("pending"), do: :dispatch_pending
  defp dispatch_status("error"), do: :dispatch_error

  # ── reap ───────────────────────────────────────────────────────────

  @doc """
  Expire unsettled occurrences whose age since admission exceeds the
  schedule's `occurrence_ttl_ms`: the ledger records `occurrence_expired`
  (the released settlement that frees the overlap slot) and a live Oban job
  is cancelled so a late completion cannot resurrect the occurrence.
  Oban-state reconcile runs first, as in `tick/2`. Returns
  `%{schedule_id => decisions}`, or `{:error, :invalid_opts}` for non-keyword
  `opts`, `{:error, :invalid_clock}` when `opts[:now]` or `clock.()` is
  invalid, or `{:error, reason}` when the index stream cannot be enumerated.
  """
  def reap(scheduler, opts \\ []) do
    with {:ok, now} <- resolve_now(scheduler, opts),
         {:ok, ids} <- active_ids(scheduler) do
      Map.new(ids, &{&1, contained(&1, fn -> reap_schedule(scheduler, &1, now) end)})
    end
  end

  defp reap_schedule(scheduler, schedule_id, now) do
    case tick_load(scheduler, schedule_id) do
      {:ok, head, projection} ->
        # Recover a crash after an expiry commit but before its cancel call.
        # These are already-terminal facts, so repeating cancel is safe and
        # never reopens or double-settles an occurrence.
        Enum.each(projection.occurrences, fn
          {id, %{status: :expired} = occ} ->
            {queue, _, _} = Map.get(occ, :dispatch, projection.definition.dispatch)
            Jobs.cancel(scheduler.oban, queue, id)

          _ ->
            :ok
        end)

        {queue, _, _} = projection.definition.dispatch
        ttl = ttl(projection.definition)

        # Reconcile Oban state for ALL unsettled occurrences before the TTL
        # split: a job that reached a terminal state — even one that completed
        # before its first post-TTL reap — settles acknowledged/released and
        # must never be recorded expired.
        {settle_facts, settle_counts, jobs_unavailable} = scan_settlements(scheduler, projection)

        settled_ids = MapSet.new(for {id, _, _} <- settle_facts, do: id)

        expired =
          projection
          |> unsettled()
          |> Enum.reject(fn {id, _occ} -> MapSet.member?(settled_ids, id) end)
          |> Enum.filter(fn {_id, occ} -> older_than?(occ, ttl, now) end)

        entries =
          Enum.map(expired, fn {id, _occ} ->
            {id, {"occurrence_expired", Record.expired_payload(id, now)}, :effect}
          end) ++
            Enum.map(settle_facts, fn {id, kind, via} ->
              {id, {"occurrence_settled", Record.settled_payload(id, kind, via, now)}, :effect}
            end)

        case append_fenced(scheduler, stream(schedule_id), entries, head.revision) do
          {:ok, _} ->
            if jobs_unavailable, do: telemetry(schedule_id, :settlement_unknown, %{})

            Enum.each(expired, fn {id, _occ} ->
              Jobs.cancel(scheduler.oban, queue, id)
              telemetry(schedule_id, :expired, %{occurrence: id})
            end)

            decision(
              expired: length(expired),
              settled: settle_counts.settled,
              settlement_unknown: settle_counts.settlement_unknown
            )

          {:error, :contended} ->
            decision(contended: true)

          {:error, reason} ->
            decision(refused: reason)
        end

      {:error, reason} ->
        decision(refused: reason)
    end
  end

  defp older_than?(occ, ttl, now) do
    case Map.get(occ, :admitted_at) do
      admitted_at when is_integer(admitted_at) -> now - admitted_at > ttl
      _ -> false
    end
  end

  defp ttl(%{occurrence_ttl_ms: ttl}), do: ttl

  # ── compact (retention) ────────────────────────────────────────────

  @doc """
  Bound a schedule stream: write the scheduler's own checkpoint of the
  projection at the head revision `R`, read it back and check that it decodes
  to that snapshot, then retain the stream through `R` through the Store. This
  is the only supported retention of a `scheduler/<id>` stream; a consumer
  retention of it through the Store leaves no scheduler checkpoint and the
  schedule then fails closed as `:watermark_invalid`.

  The snapshot keeps every unsettled occurrence and drops a terminal one only
  when no job of it can still need cancelling: settled via `completed`,
  `discarded` or `cancelled`; expired once the best-effort cancellation that
  each reap repeats returns `{:ok, _}`; replaced or redefined with a recorded
  job whose Oban state is terminal or absent.

  `{:ok, %{stream, retained_through, revision}}`; `{:error, :not_found}` (also
  for a deleted schedule, whose repeatable delete needs every occurrence),
  `:watermark_invalid`, `:contended`, `:store_unavailable`, `:store_indeterminate` or
  `{:invalid, reason}` (for example `:checkpoint_too_large`).
  """
  def compact(scheduler, schedule_id) do
    with :ok <- schedule_id(schedule_id),
         {:ok, head, projection} <- load_schedulable(scheduler, schedule_id) do
      if projection.control == :deleted do
        not_found()
      else
        kept = Map.reject(projection.occurrences, &droppable?(scheduler, projection, &1))

        snapshot =
          projection |> Map.delete(:floor) |> Map.put(:occurrences, kept)

        checkpoint_and_retain(
          scheduler,
          stream(schedule_id),
          head,
          :schedule,
          snapshot,
          projection
        )
      end
    end
  end

  @doc """
  Bound the index stream `scheduler` the same way as `compact/2`: checkpoint
  the registered ids at the head revision, verify, then retain through it.
  """
  def compact_index(scheduler) do
    case Ledger.load_index(scheduler.store, @index_stream, scheduler.fold, scheduler.limits) do
      {:ok, head, ids} ->
        checkpoint_and_retain(scheduler, @index_stream, head, :index, ids, ids)

      {:error, :unavailable} ->
        {:error, :store_unavailable}

      {:error, :caller_transaction} ->
        {:error, :caller_transaction}

      {:error, :not_found} ->
        {:ok, %{stream: @index_stream, retained_through: 0, revision: 0}}

      {:error, _} ->
        {:error, :watermark_invalid}
    end
  end

  defp droppable?(scheduler, projection, {id, occ}) do
    case occ do
      %{status: :settled, via: via} when via in [:completed, :discarded, :cancelled] ->
        true

      %{status: :expired} ->
        {queue, _, _} = Map.get(occ, :dispatch, projection.definition.dispatch)
        match?({:ok, _}, Jobs.cancel(scheduler.oban, queue, id))

      %{status: status, job_id: job_id}
      when status in [:replaced, :redefined] and is_integer(job_id) ->
        case Jobs.state_by_id(scheduler.oban, job_id) do
          {:ok, :absent} -> true
          {:ok, {_id, state}} -> state in ["completed", "discarded", "cancelled"]
          _ -> false
        end

      %{status: status} when status in [:replaced, :redefined] ->
        {queue, _, _} = Map.get(occ, :dispatch, projection.definition.dispatch)

        case Jobs.states(scheduler.oban, queue, id) do
          {:ok, []} ->
            true

          {:ok, rows} ->
            Enum.all?(rows, fn {_, state} -> state in ["completed", "discarded", "cancelled"] end)

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp checkpoint_and_retain(
         _scheduler,
         stream,
         %{revision: r, low_water: r},
         _kind,
         _snapshot,
         _base
       ),
       do: {:ok, %{stream: stream, retained_through: r, revision: r}}

  defp checkpoint_and_retain(scheduler, stream, head, kind, snapshot, base) do
    through = head.revision

    with {:ok, digest} <- witness(scheduler, stream, through),
         {:ok, status} <- put_checkpoint(scheduler, stream, through, digest, kind, snapshot),
         :ok <- verify_checkpoint(scheduler, stream, head, digest, kind, snapshot, base, status) do
      retain(scheduler, stream, head.low_water, through)
    end
  end

  # The digest of the row at the checkpoint sequence: the checkpoint's witness.
  defp witness(scheduler, stream, sequence) do
    case Store.read(scheduler.store, :read, [stream, sequence, 1]) do
      {:ok, [%{sequence: ^sequence, digest: digest} | _], _} when is_binary(digest) ->
        {:ok, digest}

      {:error, {:pruned, _}} ->
        {:error, :contended}

      {:error, :unavailable} ->
        {:error, :store_unavailable}

      {:error, :caller_transaction} ->
        {:error, :caller_transaction}

      _ ->
        {:error, :watermark_invalid}
    end
  end

  defp put_checkpoint(scheduler, stream, sequence, digest, kind, snapshot) do
    state = %{model: snapshot, cursor: {sequence, false, []}, seen: %{sequence => digest}}

    case Checkpoint.take(
           {scheduler.store, state, scheduler.limits},
           stream,
           Ledger.checkpoint_version(),
           &Snapshot.encode(kind, &1)
         ) do
      {:committed, ^sequence} -> {:ok, :committed}
      # A checkpoint at this sequence already exists (an earlier compaction):
      # the read-back check below decides whether it is usable.
      {:conflict, _} -> {:ok, :conflict}
      {:rejected, :caller_transaction} -> {:error, :caller_transaction}
      {:rejected, reason} -> {:error, {:invalid, reason}}
      {:error, :encode_failure} -> {:error, {:invalid, :encode_failure}}
      {:error, :malformed} -> {:error, {:invalid, :malformed}}
      other -> store_error(other)
    end
  end

  # Retention happens only over a checkpoint that the Ledger itself would seed
  # from at `head.revision`, with a witness digest equal to the stored row and
  # a decoded snapshot consistent with this compaction. On `:committed` (or
  # `:index`), the decoded snapshot must equal `expected`; on a pre-existing
  # `:schedule` checkpoint (`:conflict`), all non-`:occurrences` fields must
  # match `expected` and `expected.occurrences <= state.occurrences <=
  # projection.occurrences` (exact key-value inclusion) so a retry after an
  # interrupted compaction succeeds even if a superseded/expired occurrence's
  # Oban job completed in the meantime.
  defp verify_checkpoint(scheduler, stream, head, digest, kind, snapshot, base, status) do
    version = Ledger.checkpoint_version()

    expected =
      if kind == :schedule,
        do: Map.put(snapshot, :floor, snapshot.last_recorded || 0),
        else: snapshot

    case Store.read(scheduler.store, :read_checkpoint, [stream, head.revision, version]) do
      {:ok, checkpoint} when is_map(checkpoint) ->
        case Ledger.usable_checkpoint(kind, checkpoint, stream, head) do
          {:ok, %{sequence: sequence, digest: seed_digest, state: state}} ->
            if sequence == head.revision and seed_digest === digest and
                 checkpoint_state_matches?(kind, status, state, expected, base),
               do: :ok,
               else: {:error, :watermark_invalid}

          :invalid ->
            {:error, :watermark_invalid}
        end

      {:ok, _absent} ->
        {:error, :watermark_invalid}

      {:error, :unavailable} ->
        {:error, :store_unavailable}

      {:error, :caller_transaction} ->
        {:error, :caller_transaction}

      {:error, _} ->
        {:error, :watermark_invalid}
    end
  end

  defp checkpoint_state_matches?(:schedule, :conflict, state, expected, projection) do
    Map.delete(state, :occurrences) == Map.delete(expected, :occurrences) and
      occurrences_subset?(expected.occurrences, state.occurrences) and
      occurrences_subset?(state.occurrences, projection.occurrences)
  end

  defp checkpoint_state_matches?(_kind, _status, state, expected, _base), do: state == expected

  defp occurrences_subset?(sub, super) do
    Enum.all?(sub, fn {id, occ} ->
      case Map.fetch(super, id) do
        {:ok, ^occ} -> true
        _ -> false
      end
    end)
  end

  @max_retain_chunk 10_000

  defp retain(_scheduler, stream, through, through),
    do: {:ok, %{stream: stream, retained_through: through, revision: through}}

  defp retain(scheduler, stream, expected, through) do
    chunk_through = min(through, expected + @max_retain_chunk)
    nonce = :crypto.strong_rand_bytes(16)
    request = Codec.receipt(:retain, stream, expected, chunk_through, nonce)

    result =
      case Store.write(
             scheduler.store,
             :retain,
             [stream, expected, chunk_through, nonce],
             request
           ) do
        {:indeterminate, _} = unknown ->
          case Log.confirm_retention(scheduler.store, request) do
            {:committed, ^chunk_through} -> {:committed, chunk_through}
            _ -> unknown
          end

        other ->
          other
      end

    case result do
      {:committed, ^chunk_through} when chunk_through == through ->
        {:ok, %{stream: stream, retained_through: through, revision: through}}

      {:committed, ^chunk_through} ->
        retain(scheduler, stream, chunk_through, through)

      {:conflict, _} ->
        {:error, :contended}

      {:rejected, :caller_transaction} ->
        {:error, :caller_transaction}

      {:rejected, reason} ->
        {:error, {:invalid, reason}}

      other ->
        store_error(other)
    end
  end

  # ── shared helpers ─────────────────────────────────────────────────

  # `{:ok, ids}`; `{:error, :not_found}` reads as an empty index (no
  # schedules registered yet). A corrupt or unavailable index fails closed —
  # returning `%{}` would be indistinguishable from "no schedules".
  defp active_ids(scheduler) do
    case Ledger.load_index(scheduler.store, @index_stream, scheduler.fold, scheduler.limits) do
      {:ok, _head, ids} -> {:ok, ids}
      {:error, :not_found} -> {:ok, []}
      {:error, :unavailable} -> {:error, :store_unavailable}
      {:error, :caller_transaction} -> {:error, :caller_transaction}
      {:error, _} -> {:error, :watermark_invalid}
    end
  end

  defp unsettled(projection),
    do:
      projection.occurrences
      |> Enum.filter(fn {_id, o} -> o.status in @unsettled_statuses end)
      |> Enum.sort_by(fn {id, _} -> id end)

  defp unsettled_ids(projection), do: Enum.map(unsettled(projection), &elem(&1, 0))

  defp append(scheduler, stream, expected, specs) do
    case Record.records(stream, expected, specs, scheduler.fold, scheduler.limits) do
      {:ok, rows, request} ->
        Store.write(
          scheduler.store,
          :append,
          [stream, expected, rows, []],
          Map.delete(request, :records)
        )

      {:error, {:rejected, reason}} ->
        {:rejected, reason}
    end
  end

  defp store_error({:indeterminate, _}), do: {:error, :store_indeterminate}
  defp store_error({:error, :unavailable}), do: {:error, :store_unavailable}
  defp store_error({:error, :caller_transaction}), do: {:error, :caller_transaction}
  defp store_error(other), do: {:error, {:store, other}}

  defp not_found, do: {:error, :not_found}

  defp schedule_id(id) when is_binary(id),
    do: if(id =~ @schedule_id_pattern, do: :ok, else: {:error, :invalid_schedule})

  defp schedule_id(_), do: {:error, :invalid_schedule}

  defp stream(id), do: @stream_prefix <> id

  defp spec(_scheduler, {:cron, expr}), do: Slots.parse_cron(expr) |> elem_wrap()
  defp spec(_scheduler, {:at, instant}), do: {:at, instant}
  defp elem_wrap({:ok, parsed}), do: {:cron, parsed}
  defp elem_wrap({:error, _}), do: :invalid

  defp read_clock(scheduler) do
    at = scheduler.clock.()
    if Record.instant?(at), do: {:ok, at}, else: {:error, :invalid_clock}
  rescue
    _ -> {:error, :invalid_clock}
  catch
    :exit, _ -> {:error, :invalid_clock}
    :throw, _ -> {:error, :invalid_clock}
  end

  defp resolve_now(scheduler, opts) do
    if Keyword.keyword?(opts) do
      case Keyword.fetch(opts, :now) do
        {:ok, at} -> if Record.instant?(at), do: {:ok, at}, else: {:error, :invalid_clock}
        :error -> read_clock(scheduler)
      end
    else
      {:error, :invalid_opts}
    end
  end

  defp encode!({:OccurrenceId, _, _, _} = id), do: elem(ScheduleOccurrence.encode_id(id), 1)

  defp decode_id!(text), do: elem(ScheduleOccurrence.decode_id(text), 1)

  defp telemetry(schedule_id, event, extra) do
    :telemetry.execute(
      [:elzoo, :scheduler, event],
      %{count: 1},
      Map.merge(%{schedule_id: schedule_id}, extra)
    )
  end

  defp decision(fields) do
    Map.merge(
      %{
        admitted: 0,
        skipped: 0,
        replaced: 0,
        expired: 0,
        dispatched: 0,
        dispatch_pending: 0,
        dispatch_errors: 0,
        settled: 0,
        settlement_unknown: 0,
        contended: false,
        refused: nil,
        backlog: 0
      },
      Map.new(fields)
    )
  end

  # ── schedule record validation ─────────────────────────────────────

  defp validate_schedule(scheduler, map, now) do
    with {:ok, id} <- field(map, :schedule_id, &schedule_id_field/1),
         {:ok, generation} <- field(map, :generation, &generation_field/1),
         {:ok, spec} <- spec_field(map),
         {:ok, zone} <- timezone_field(scheduler, map),
         {:ok, overlap} <- overlap_field(scheduler, map),
         {:ok, dispatch} <- dispatch_field(map),
         {:ok, ttl} <- ttl_field(scheduler, map),
         {:ok, _} <- at_ok(spec, now) do
      {:ok,
       %{
         schedule_id: id,
         generation: generation,
         spec: spec,
         timezone: zone,
         overlap_policy: overlap,
         dispatch: dispatch,
         occurrence_ttl_ms: ttl
       }}
    end
  end

  defp field(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} -> fun.(value)
      :error -> {:error, :invalid_schedule}
    end
  end

  defp schedule_id_field(id),
    do:
      if(is_binary(id) and id =~ @schedule_id_pattern,
        do: {:ok, id},
        else: {:error, :invalid_schedule}
      )

  defp generation_field(gen),
    do: if(is_integer(gen) and gen >= 0, do: {:ok, gen}, else: {:error, :invalid_schedule})

  defp spec_field(map) do
    case Map.get(map, :spec) do
      {:cron, expression} when is_binary(expression) and byte_size(expression) in 1..256 ->
        case Slots.parse_cron(expression) do
          {:ok, _} -> {:ok, {:cron, expression}}
          {:error, _} -> {:error, :invalid_spec}
        end

      {:cron, _} ->
        {:error, :invalid_spec}

      {:at, instant} when is_integer(instant) and instant >= 0 ->
        {:ok, {:at, instant}}

      _ ->
        {:error, :invalid_spec}
    end
  end

  defp at_ok({:at, instant}, now),
    do: if(instant > now, do: {:ok, instant}, else: {:error, :invalid_spec})

  defp at_ok(_spec, _now), do: {:ok, :ok}

  defp timezone_field(scheduler, map) do
    zone = Map.get(map, :timezone, "Etc/UTC")

    if is_binary(zone) and byte_size(zone) in 1..64 and
         Slots.zone_resolvable?(zone, scheduler.timezone_database),
       do: {:ok, zone},
       else: {:error, :invalid_spec}
  end

  defp overlap_field(scheduler, map) do
    case Map.get(map, :overlap_policy) do
      :skip ->
        {:ok, :skip}

      :replace ->
        {:ok, :replace}

      # An out-of-range queue bound is a spec violation (`:invalid_spec` —
      # the issue's "empty queue bound" case); a malformed policy shape is
      # `:invalid_schedule`.
      {:queue, n} when is_integer(n) ->
        if n >= 1 and n <= scheduler.max_unsettled_per_schedule,
          do: {:ok, {:queue, n}},
          else: {:error, :invalid_spec}

      _ ->
        {:error, :invalid_schedule}
    end
  end

  defp dispatch_field(map) do
    case Map.get(map, :dispatch) do
      {queue, max_attempts, backoff} when is_map(backoff) ->
        cond do
          is_binary(queue) and queue == "" ->
            {:error, :invalid_spec}

          not is_binary(queue) or byte_size(queue) > @max_queue_len or not String.valid?(queue) ->
            {:error, :invalid_schedule}

          not (is_integer(max_attempts) and max_attempts in 1..@max_attempts) ->
            {:error, :invalid_schedule}

          not valid_backoff?(backoff) ->
            {:error, :invalid_schedule}

          true ->
            {:ok, {queue, max_attempts, backoff}}
        end

      _ ->
        {:error, :invalid_schedule}
    end
  end

  # Backoff fields are overlaid onto the worker args by `Elzoo.Jobs.changeset/4`;
  # the reserved keys `v`, `queue` and `job_key` carry the occurrence identity
  # and schema version, so a schedule may never declare them.
  defp valid_backoff?(backoff) do
    map_size(backoff) <= 32 and byte_size(Jason.encode!(backoff)) <= 1_024 and
      Enum.all?(backoff, fn {key, _value} ->
        to_string(key) not in @reserved_backoff_keys
      end)
  rescue
    _ -> false
  end

  defp ttl_field(scheduler, map) do
    ttl = Map.get(map, :occurrence_ttl_ms, scheduler.occurrence_ttl_ms)

    if is_integer(ttl) and ttl in 1..@max_ttl_ms,
      do: {:ok, ttl},
      else: {:error, :invalid_schedule}
  end
end
