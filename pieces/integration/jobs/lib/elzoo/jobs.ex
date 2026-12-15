# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Jobs do
  @moduledoc """
  Oban 2.24.2 translation for `integration/jobs`: a unique job per
  `(queue, job_key)`, a persisted-id rule for unique inserts, and a per-queue
  runner registration used by `Elzoo.Jobs.Worker`.

  Oban owns persistence, claim, retry staging, uniqueness, cancellation, snooze
  and rescue (upstream contracts). Oban's uniqueness sees only `oban_jobs`
  rows; `enqueue/2` also consults the `elzoo_job_completions` ledger, so the
  key stays unique after `Oban.Plugins.Pruner` deletes a finished row, for as
  long as the ledger keeps its row (`prune_completions/2` ends that).
  """
  import Ecto.Query

  @doc "Register the runner for `queue` on this node (a map with `:perform` and `:backoff` funs)."
  def register(queue, %{perform: perform, backoff: backoff} = runner)
      when is_binary(queue) and is_function(perform, 1) and is_function(backoff, 1) do
    :persistent_term.put({__MODULE__, queue}, runner)
    :ok
  end

  def unregister(queue) do
    :persistent_term.erase({__MODULE__, queue})
    :ok
  end

  def runner(queue), do: :persistent_term.get({__MODULE__, queue}, nil)

  @doc """
  Build the unique Oban job changeset for a Run. `max_attempts` is the provider
  budget (the Run budget is owned by the caller); `backoff` holds the retry
  policy fields the worker's `backoff/1` needs.
  """
  def changeset(queue, job_key, max_attempts, backoff \\ %{})
      when is_map(backoff) and not is_struct(backoff) do
    args =
      backoff
      |> Map.drop(["v", "queue", "job_key", :v, :queue, :job_key])
      |> Map.merge(%{"v" => 1, "queue" => queue, "job_key" => job_key})

    Elzoo.Jobs.Worker.new(
      args,
      queue: queue,
      max_attempts: max_attempts,
      unique: [keys: [:queue, :job_key], period: :infinity, states: :all]
    )
  end

  @doc """
  Insert a unique job. Returns `{:ok, id}` only when Oban returned a persisted
  job (new or `conflict?: true` with an id). `conflict?: true` with `id: nil`
  (the unique advisory lock is held by an uncommitted inserter) is
  `{:retry, :unique_lock_held}`: the caller must not treat it as enqueued.

  For a valid changeset of this Piece's worker whose args carry the binary
  `queue` of the job and a binary `job_key`, a terminal fact of that key in
  `elzoo_job_completions` answers `{:ok, completed_id}` and inserts nothing,
  also after Oban pruned the finished row, for as long as the ledger keeps its
  row (`prune_completions/2` ends that); such a key takes no lock, so it never
  answers `{:retry, :unique_lock_held}`. Otherwise the lookup and the insert
  run in one transaction (or the caller's) in which Oban's insert takes its
  unique advisory lock until commit; a fact that commits between the lookup and
  the insert is found by a second lookup after the insert, which then deletes
  the new row in the same transaction (not a rollback, so a caller's
  surrounding transaction is never aborted).

  With `Oban.Notifiers.Postgres` and `insert_trigger: true`, a prefix longer
  than 51 bytes refuses every insert with `{:error, :notifier_channel_too_long}`
  before Oban is called: Oban's insert notification channel
  `"<prefix>.oban_insert"` would exceed PostgreSQL's 63-byte identifier limit,
  and the failing `pg_notify` on the inserting connection aborts the enqueue
  transaction or the caller's. A key the ledger answers is still answered
  (no insert, no notification); a ledger miss is refused after only the
  lookup's reads, so a caller's transaction stays usable.
  """
  def enqueue(oban, changeset) do
    conf = Oban.config(oban)

    case ledger_key(changeset) do
      {queue, job_key} ->
        enqueue_once(conf, oban, changeset, queue, job_key)

      nil ->
        if notifier_channel_too_long?(conf),
          do: {:error, :notifier_channel_too_long},
          else: reply(Oban.insert(oban, changeset))
    end
  rescue
    exception -> {:error, {:exception, exception.__struct__}}
  catch
    :exit, _ -> {:error, :exit}
  end

  @worker Oban.Worker.to_string(Elzoo.Jobs.Worker)

  # Oban.Notifiers.Postgres sends pg_notify("<prefix>.oban_insert", ...) on the
  # inserting connection; PostgreSQL limits channel names to 63 bytes.
  defp notifier_channel_too_long?(%Oban.Config{
         notifier: {Oban.Notifiers.Postgres, _},
         insert_trigger: true,
         prefix: prefix
       })
       when is_binary(prefix),
       do: byte_size(prefix) + byte_size(".oban_insert") > 63

  defp notifier_channel_too_long?(_conf), do: false

  defp reply({:ok, %Oban.Job{id: id}}) when is_integer(id), do: {:ok, id}
  defp reply({:ok, %Oban.Job{id: nil}}), do: {:retry, :unique_lock_held}
  defp reply({:error, reason}), do: {:error, reason}

  # Only changesets whose completion facts the migration's trigger records
  # (this worker, args queue equal to the job queue, binary job_key) and that
  # insert a non-terminal job are deduplicated against the ledger; any other
  # changeset is a plain Oban.insert. A terminal insert would itself record a
  # completion that settle_insert/4 does not remove.
  defp ledger_key(%Ecto.Changeset{valid?: true} = changeset) do
    queue = Ecto.Changeset.get_field(changeset, :queue)

    with state when state in ["available", "scheduled"] <-
           Ecto.Changeset.get_field(changeset, :state),
         @worker <- Ecto.Changeset.get_field(changeset, :worker),
         %{"queue" => ^queue, "job_key" => job_key} when is_binary(queue) and is_binary(job_key) <-
           Ecto.Changeset.get_field(changeset, :args) do
      {queue, job_key}
    else
      _ -> nil
    end
  end

  defp ledger_key(_), do: nil

  # Oban's insert_unique takes pg_try_advisory_xact_lock inside this
  # transaction, so the lock is held until the outer commit and concurrent
  # enqueues of one key serialize. Nested in a caller's transaction, neither
  # transaction may retry (Oban.Repo.transaction/3 nested-transaction warning),
  # and insert_and_settle runs inside an explicit SAVEPOINT so any insert or
  # settle failure never leaves the caller's outer transaction aborted (25P02).
  defp enqueue_once(conf, oban, changeset, queue, job_key) do
    nested? = Oban.Repo.in_transaction?(conf)

    Oban.Repo.transaction(
      conf,
      fn ->
        case completion_by_key(conf, queue, job_key) do
          {id, _state} ->
            {:ok, id}

          nil ->
            if nested? do
              in_nested_savepoint(conf, fn ->
                insert_and_settle(conf, oban, changeset, queue, job_key, true)
              end)
            else
              insert_and_settle(conf, oban, changeset, queue, job_key, false)
            end
        end
      end,
      if(nested?, do: [retry: false], else: [])
    )
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp in_nested_savepoint(conf, fun) do
    case Oban.Repo.query(conf, "SAVEPOINT elzoo_jobs_insert", [], log: false) do
      {:ok, _} ->
        try do
          case fun.() do
            {:ok, _} = ok ->
              case Oban.Repo.query(conf, "RELEASE SAVEPOINT elzoo_jobs_insert", [], log: false) do
                {:ok, _} -> ok
                {:error, _} -> {:error, :unavailable}
              end

            other ->
              rollback_savepoint(conf)
              other
          end
        rescue
          e ->
            rollback_savepoint(conf)
            {:error, {:exception, e.__struct__}}
        catch
          :exit, _ ->
            rollback_savepoint(conf)
            {:error, :exit}

          :throw, _ ->
            rollback_savepoint(conf)
            {:error, :unavailable}
        end

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  defp rollback_savepoint(conf) do
    _ = Oban.Repo.query(conf, "ROLLBACK TO SAVEPOINT elzoo_jobs_insert", [], log: false)
    _ = Oban.Repo.query(conf, "RELEASE SAVEPOINT elzoo_jobs_insert", [], log: false)
    :ok
  end

  # Runs on a ledger miss; refuses before Oban.insert so no pg_notify can run.
  defp insert_and_settle(conf, oban, changeset, queue, job_key, nested?) do
    if notifier_channel_too_long?(conf) do
      {:error, :notifier_channel_too_long}
    else
      case Oban.insert(oban, changeset, retry: false) do
        {:ok, %Oban.Job{id: id, conflict?: false}} when is_integer(id) ->
          settle_insert(conf, queue, job_key, id, nested?)

        other ->
          reply(other)
      end
    end
  end

  # A terminal fact of another job of this key committed after the first lookup
  # (its row may already be pruned): delete the new row, answer the completed id.
  # If deletion is suppressed (e.g. BEFORE DELETE returning NULL so row `id`
  # still exists) or deletes an unexpected count, roll back the savepoint
  # (nested) or transaction (non-nested) so no duplicate job commits.
  defp settle_insert(conf, queue, job_key, id, nested?) do
    case completion_by_key(conf, queue, job_key, id) do
      nil ->
        {:ok, id}

      {completed_id, _state} ->
        case Oban.Repo.delete_all(conf, Oban.Job |> where([j], j.id == ^id)) do
          {1, _} ->
            {:ok, completed_id}

          {0, _} ->
            if Oban.Repo.exists?(conf, Oban.Job |> where([j], j.id == ^id)),
              do: rollback_settle(conf, nested?),
              else: {:ok, completed_id}

          {_count, _} ->
            rollback_settle(conf, nested?)
        end
    end
  end

  defp rollback_settle(_conf, true), do: {:error, :unavailable}
  defp rollback_settle(conf, false), do: Oban.Repo.rollback(conf, :unavailable)

  @doc """
  Query for the job of `(queue, job_key)` (any state); it matches only jobs of
  this Piece's worker in that Oban queue.
  """
  def query(queue, job_key),
    do:
      Oban.Job
      |> where([j], j.queue == ^queue and j.worker == @worker)
      |> where([j], fragment("? @> ?", j.args, ^%{"queue" => queue, "job_key" => job_key}))

  @doc "Current Oban state of the job (falling back to durable completion facts after pruning), or `:absent`."
  def state(oban, queue, job_key) do
    conf = Oban.config(oban)

    case Oban.Repo.all(
           conf,
           query(queue, job_key)
           |> order_by([j], desc: j.id)
           |> limit(1)
           |> select([j], {j.id, j.state})
         ) do
      [] ->
        case completion_by_key(conf, queue, job_key) do
          nil -> {:ok, :absent}
          pair -> {:ok, pair}
        end

      [{id, state}] ->
        {:ok, {id, state}}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Oban state of the job with `id` (falling back to durable completion facts after pruning), or `:absent`."
  def state_by_id(oban, id) when is_integer(id) do
    conf = Oban.config(oban)

    case Oban.Repo.all(conf, Oban.Job |> where([j], j.id == ^id) |> select([j], j.state)) do
      [] ->
        case completion_by_id(conf, id) do
          nil -> {:ok, :absent}
          state -> {:ok, {id, state}}
        end

      [state] ->
        {:ok, {id, state}}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "All `{id, state}` rows of the `(queue, job_key)` jobs (including pruned terminal facts), ordered by id."
  def states(oban, queue, job_key) do
    conf = Oban.config(oban)

    live =
      Oban.Repo.all(
        conf,
        query(queue, job_key) |> order_by([j], j.id) |> select([j], {j.id, j.state})
      )

    live_ids = MapSet.new(live, &elem(&1, 0))

    completed =
      completions_by_key(conf, queue, job_key)
      |> Enum.reject(fn {id, _} -> MapSet.member?(live_ids, id) end)

    {:ok, Enum.sort_by(live ++ completed, &elem(&1, 0))}
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Best-effort cancellation of the `(queue, job_key)` job (Oban.cancel_all_jobs/2)."
  def cancel(oban, queue, job_key) do
    Oban.cancel_all_jobs(oban, query(queue, job_key))
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @max_prune_seconds 2_147_483_647

  @doc """
  Prune durable completion records older than `older_than_seconds` (`1..2_147_483_647`)
  from `elzoo_job_completions`, computing the cutoff in PostgreSQL (`pg_catalog.now()`).
  Returns `{:ok, deleted_count}` or `{:error, :invalid_argument | :unavailable}`.
  """
  def prune_completions(oban, older_than_seconds)
      when is_integer(older_than_seconds) and older_than_seconds in 1..@max_prune_seconds do
    conf = Oban.config(oban)

    if completions_table_exists?(conf) do
      {count, _} =
        Oban.Repo.delete_all(
          conf,
          from(c in "elzoo_job_completions",
            where:
              fragment(
                "? < pg_catalog.now() - pg_catalog.make_interval(secs => ?::pg_catalog.int4)",
                c.recorded_at,
                ^older_than_seconds
              )
          )
        )

      {:ok, count}
    else
      {:ok, 0}
    end
  rescue
    e in Postgrex.Error ->
      if e.postgres && e.postgres.code == :undefined_table,
        do: {:ok, 0},
        else: {:error, :unavailable}

    _ ->
      {:error, :unavailable}
  catch
    :exit, _ ->
      {:error, :unavailable}
  end

  def prune_completions(_, _), do: {:error, :invalid_argument}

  defp completions_table_exists?(conf) do
    prefix = conf.prefix || "public"
    qualified = ~s("#{String.replace(prefix, "\"", "\"\"")}"."elzoo_job_completions")

    case Oban.Repo.query(conf, "SELECT pg_catalog.to_regclass($1) IS NOT NULL", [qualified],
           log: false
         ) do
      {:ok, %{rows: [[true]]}} -> true
      {:ok, _} -> false
      {:error, error} -> raise error
    end
  end

  defp completion_by_id(conf, id) do
    if completions_table_exists?(conf) do
      query =
        from(c in "elzoo_job_completions",
          where: c.job_id == ^id,
          select: c.state,
          limit: 1
        )

      case Oban.Repo.all(conf, query) do
        [state] -> state
        [] -> nil
      end
    else
      nil
    end
  rescue
    e in Postgrex.Error ->
      if e.postgres && e.postgres.code == :undefined_table,
        do: nil,
        else: reraise(e, __STACKTRACE__)
  end

  defp completion_by_key(conf, queue, job_key, except_id \\ nil) do
    if completions_table_exists?(conf) do
      query =
        from(c in "elzoo_job_completions",
          where: c.queue == ^queue and c.job_key == ^job_key,
          order_by: [desc: c.job_id],
          select: {c.job_id, c.state},
          limit: 1
        )

      query = if except_id, do: where(query, [c], c.job_id != ^except_id), else: query

      case Oban.Repo.all(conf, query) do
        [pair] -> pair
        [] -> nil
      end
    else
      nil
    end
  rescue
    e in Postgrex.Error ->
      if e.postgres && e.postgres.code == :undefined_table,
        do: nil,
        else: reraise(e, __STACKTRACE__)
  end

  defp completions_by_key(conf, queue, job_key) do
    if completions_table_exists?(conf) do
      query =
        from(c in "elzoo_job_completions",
          where: c.queue == ^queue and c.job_key == ^job_key,
          order_by: [asc: c.job_id],
          select: {c.job_id, c.state}
        )

      Oban.Repo.all(conf, query)
    else
      []
    end
  rescue
    e in Postgrex.Error ->
      if e.postgres && e.postgres.code == :undefined_table, do: [], else: reraise(e, __STACKTRACE__)
  end
end
