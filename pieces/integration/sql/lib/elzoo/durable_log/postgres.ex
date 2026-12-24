# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableLog.Postgres do
  @moduledoc """
  Atomic Store over a consumer-owned Ecto Repo. Options: `repo`, optional `prefix`
  (default public), optional `timeout` (5 s reads, 30 s writes), fixed `fold` and `limits`. No Repo or application is shipped.
  `test_dispatch` and `test_hook` are explicit test-only injection seams.
  Invalid record rows remain visible to replay as damaged input, never repaired;
  checkpoint decoding failures remain invalid snapshots for recovery fallback.

  Every callback refuses to run inside the calling process's open Ecto transaction
  on `repo` (`repo.in_transaction?/0`), before any statement: writes return
  `{:rejected, :caller_transaction}` and reads `{:error, :caller_transaction}`. A
  nested `repo.transaction/2` would join the caller's transaction, so no COMMIT
  would back a `committed` reply. Static, I/O-free validation runs first, so invalid
  input inside a caller transaction keeps its existing result (a write's rejection
  or `indeterminate(:malformed_reply)`, `{:error, :malformed}` from a read with an I/O-free pre-check such as `read_ack` key parsing or an unknown `read_maintenance` operation; reads that validate input during the query, such as `head`/`read` with an invalid stream, return `{:error, :caller_transaction}` instead); no SQL is issued in either case. The
  check is per process and is false under `Ecto.Adapters.SQL.Sandbox` outside an
  explicit `Repo.transaction`; see the
  README limits.
  """
  @behaviour Elzoo.DurableLog.Store
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Codec, Record, Store}
  alias Ecto.Adapters.SQL
  @record_fields "stream, sequence, kind, schema_version, payload, nonce, digest"
  @item_fields "stream, sequence, position, destination, payload, nonce, digest, state, ack_nonce, ack_digest"
  @checkpoint_fields "stream, sequence, fold_version, model, cursor, seen, nonce, digest"

  def store(repo, opts) do
    opts = opts |> Map.new() |> Map.put(:repo, repo)
    if not Codec.fold_valid?(opts.fold), do: raise(ArgumentError, "invalid fold tables")
    identifier(Map.get(opts, :prefix, "public"))

    case Map.fetch(opts, :timeout) do
      :error -> :ok
      {:ok, :infinity} -> :ok
      {:ok, ms} when ms in 0..4_294_967_295 -> :ok
      _ -> raise ArgumentError, "invalid store timeout"
    end

    {__MODULE__, opts}
  end

  def identifier(name) when is_binary(name) do
    if byte_size(name) in 1..63 and String.valid?(name) and not String.contains?(name, <<0>>),
      do: "\"" <> String.replace(name, "\"", "\"\"") <> "\"",
      else: raise(ArgumentError, "invalid SQL identifier")
  end

  # The internal key :direct_read_timeout is set only by read/3 for its own call,
  # so a key that a consumer passes to store/2 never reaches a statement.
  defp options({__MODULE__, opts}), do: opts |> Map.new() |> Map.delete(:direct_read_timeout)

  defp table(opts, name),
    do: identifier(Map.get(opts, :prefix, "public")) <> "." <> identifier(name)

  defp query(opts, sql, params \\ []) do
    case opts do
      %{direct_read_timeout: timeout} ->
        SQL.query!(opts.repo, sql, params, log: false, timeout: timeout)

      _ ->
        SQL.query!(opts.repo, sql, params, log: false)
    end
  end

  @impl true
  def capabilities(_), do: %{append_visibility: :atomic}
  @impl true
  def repair_torn_tail(store, _, _, _, _),
    do: refuse_in_caller_transaction(store, {:rejected, :torn_repair_unsupported})

  @impl true
  def append(store, stream, expected, records, items) do
    info = %{
      operation: :append,
      stream: stream,
      expected: expected,
      target: nil,
      nonce: nil,
      digest: nil
    }

    try do
      opts = options(store)

      tuples = Enum.map(records, &Log.record_tuple/1)

      outbox = Enum.map(items, &{Map.get(&1, :destination), Map.get(&1, :payload)})

      with :ok <-
             Log.preflight(
               %{stream: stream, expected: expected, records: tuples, outbox: outbox},
               opts.fold,
               opts.limits
             ) do
        if valid_batch?(opts, stream, expected, records, items) do
          info = %{
            info
            | target: expected + length(records),
              nonce: hd(records).nonce,
              digest: Codec.hash(Enum.map(records, &Log.canonical_bytes/1))
          }

          write(opts, info, fn ->
            if expected == 0, do: insert_head(opts, stream)

            result =
              query(
                opts,
                "UPDATE #{table(opts, "elzoo_log_heads")} SET revision = $2 WHERE stream = $1 AND revision = $3",
                [stream, info.target, expected]
              )

            if result.num_rows == 0,
              do:
                opts.repo.rollback(
                  {:conflict, %{expected: expected, observed: fetch_head(opts, stream).revision}}
                )

            barrier(opts, :append, :after_head_cas)
            refuse_held_keys(opts, stream, expected, records)
            Enum.each(records, &insert_record(opts, &1))
            Enum.each(items, &insert_item(opts, &1))
            {:committed, info.target}
          end)
        else
          {:rejected, :invalid_outbox_item}
        end
      end
    catch
      _, _ -> Store.unknown(info, :malformed_reply)
    end
  end

  @impl true
  def head(store, stream), do: read(store, :head, fn opts -> {:ok, fetch_head(opts, stream)} end)
  @impl true
  def read(store, stream, from, limit) do
    read(store, :read, fn opts ->
      h = fetch_head(opts, stream)

      if from <= h.low_water do
        {:error, {:pruned, h.low_water}}
      else
        {:read_snapshot, read_rows(opts, stream, from, limit), h}
      end
    end)
  end

  @impl true
  def read_with_prefix_identity(store, stream, from, limit) do
    read(store, :read_with_prefix_identity, fn opts ->
      # TRUNCATE can expose an empty relation to a pre-existing snapshot that
      # has not locked the relation. Lock before the first snapshot query.
      query(opts, "LOCK TABLE #{table(opts, "elzoo_log_records")} IN ACCESS SHARE MODE")
      identity = read_prefix_identity(opts, stream)
      head = fetch_head(opts, stream)
      barrier(opts, :read_with_prefix_identity, :after_head_before_page)

      if from <= head.low_water do
        {:error, {:pruned, head.low_water}}
      else
        {:prefix_snapshot, read_rows(opts, stream, from, limit), head, identity}
      end
    end)
  end

  @doc """
  Read-only check that the per-stream prefix-identity migration objects (both
  marker tables, a valid singleton row, all three non-deferrable triggers with
  exact event/transition/target definitions, and all three SECURITY DEFINER
  functions with pinned `search_path` and no PUBLIC `EXECUTE` privilege) are
  installed and enabled under `prefix`.
  """
  def verify_prefix_identity(repo, prefix \\ "public") do
    identifier(prefix)
    opts = %{repo: repo, prefix: prefix}

    try do
      case prefix_identity_catalog(opts) do
        {true, true, 3, 3, 3} ->
          marker = table(opts, "elzoo_log_prefix_identity")

          case query(opts, "SELECT installation, generation FROM #{marker} WHERE singleton", []).rows do
            [[<<installation::binary-size(16)>>, global_gen]]
            when installation != <<0::128>> and is_integer(global_gen) and global_gen >= 0 ->
              :ok

            _ ->
              {:error, :malformed}
          end

        {false, false, 0, 0, 0} ->
          {:error, :prefix_identity_unsupported}

        _ ->
          {:error, :malformed}
      end
    rescue
      _ -> {:error, :unavailable}
    catch
      _, _ -> {:error, :unavailable}
    end
  end

  defp read_rows(opts, stream, from, limit) do
    query(
      opts,
      "SELECT #{@record_fields} FROM #{table(opts, "elzoo_log_records")} WHERE stream = $1 AND sequence >= $2 ORDER BY sequence LIMIT $3",
      [stream, from, limit]
    ).rows
  end

  # Hot path: one index lookup joining the singleton TRUNCATE marker with the
  # target stream's generation row — no pg_trigger catalog scan per read.
  # Only when a marker table is absent (undefined_table) do we inspect the
  # catalog to distinguish uninstalled (:prefix_identity_unsupported) from a
  # partially dropped installation (:malformed).
  defp read_prefix_identity(opts, stream) do
    marker = table(opts, "elzoo_log_prefix_identity")
    stream_marker = table(opts, "elzoo_log_stream_prefix_identity")

    try do
      case query(
             opts,
             """
             SELECT m.installation, m.generation, COALESCE(s.generation, 0)
             FROM #{marker} m
             LEFT JOIN #{stream_marker} s ON s.stream = $1
             WHERE m.singleton
             """,
             [stream]
           ).rows do
        [[<<installation::binary-size(16)>>, global_gen, stream_gen]]
        when installation != <<0::128>> and is_integer(global_gen) and global_gen >= 0 and
               is_integer(stream_gen) and stream_gen >= 0 ->
          <<installation::binary, global_gen::signed-big-64, stream_gen::signed-big-64>>

        _ ->
          throw(:malformed)
      end
    rescue
      e in Postgrex.Error ->
        if e.postgres && e.postgres.code == :undefined_table do
          # Transaction is aborted after undefined_table; roll back cleanly
          # before checking catalog state on a fresh read.
          throw(:prefix_identity_missing_table)
        else
          reraise(e, __STACKTRACE__)
        end
    end
  end

  defp prefix_identity_catalog(opts) do
    marker = table(opts, "elzoo_log_prefix_identity")
    stream_marker = table(opts, "elzoo_log_stream_prefix_identity")
    records = table(opts, "elzoo_log_records")
    bump_truncate = table(opts, "elzoo_log_bump_prefix_identity") <> "()"
    bump_delete = table(opts, "elzoo_log_bump_stream_prefix_identity_delete") <> "()"
    bump_update = table(opts, "elzoo_log_bump_stream_prefix_identity_update") <> "()"

    [[marker_exists, stream_marker_exists, valid_pairs, any_triggers, any_functions]] =
      query(
        opts,
        """
        SELECT pg_catalog.to_regclass($1) IS NOT NULL,
               pg_catalog.to_regclass($2) IS NOT NULL,
               (SELECT pg_catalog.count(*)::pg_catalog.int4
                FROM pg_catalog.pg_trigger t
                JOIN pg_catalog.pg_proc p ON p.oid OPERATOR(pg_catalog.=) t.tgfoid
                WHERE t.tgrelid OPERATOR(pg_catalog.=) pg_catalog.to_regclass($3)::pg_catalog.oid
                  AND NOT t.tgisinternal
                  AND t.tgqual IS NULL
                  AND (t.tgenabled OPERATOR(pg_catalog.=) 'O'::pg_catalog."char"
                       OR t.tgenabled OPERATOR(pg_catalog.=) 'A'::pg_catalog."char")
                  AND NOT t.tgdeferrable
                  AND NOT t.tginitdeferred
                  AND t.tgattr OPERATOR(pg_catalog.=) ''::pg_catalog.int2vector
                  AND p.prosecdef
                  AND EXISTS (
                    SELECT 1
                    FROM pg_catalog.unnest(p.proconfig) AS cfg
                    WHERE cfg OPERATOR(pg_catalog.=) 'search_path=pg_catalog, pg_temp'::pg_catalog.text
                       OR cfg OPERATOR(pg_catalog.=) 'search_path=pg_catalog'::pg_catalog.text
                  )
                  AND NOT pg_catalog.has_function_privilege(
                    'public'::pg_catalog.text,
                    p.oid,
                    'EXECUTE'::pg_catalog.text
                  )
                  AND (
                    (t.tgname OPERATOR(pg_catalog.=) 'elzoo_log_prefix_identity_truncate'::pg_catalog.name
                     AND t.tgfoid OPERATOR(pg_catalog.=) pg_catalog.to_regprocedure($4)::pg_catalog.oid
                     AND t.tgtype OPERATOR(pg_catalog.=) 32::pg_catalog.int2
                     AND t.tgoldtable IS NULL
                     AND t.tgnewtable IS NULL)
                    OR
                    (t.tgname OPERATOR(pg_catalog.=) 'elzoo_log_prefix_identity_delete'::pg_catalog.name
                     AND t.tgfoid OPERATOR(pg_catalog.=) pg_catalog.to_regprocedure($5)::pg_catalog.oid
                     AND t.tgtype OPERATOR(pg_catalog.=) 8::pg_catalog.int2
                     AND t.tgoldtable OPERATOR(pg_catalog.=) 'old_rows'::pg_catalog.name
                     AND t.tgnewtable IS NULL)
                    OR
                    (t.tgname OPERATOR(pg_catalog.=) 'elzoo_log_prefix_identity_update'::pg_catalog.name
                     AND t.tgfoid OPERATOR(pg_catalog.=) pg_catalog.to_regprocedure($6)::pg_catalog.oid
                     AND t.tgtype OPERATOR(pg_catalog.=) 16::pg_catalog.int2
                     AND t.tgoldtable OPERATOR(pg_catalog.=) 'old_rows'::pg_catalog.name
                     AND t.tgnewtable OPERATOR(pg_catalog.=) 'new_rows'::pg_catalog.name)
                  )),
               (SELECT pg_catalog.count(*)::pg_catalog.int4
                FROM pg_catalog.pg_trigger t
                WHERE t.tgrelid OPERATOR(pg_catalog.=) pg_catalog.to_regclass($3)::pg_catalog.oid
                  AND (
                    t.tgname OPERATOR(pg_catalog.=) 'elzoo_log_prefix_identity_truncate'::pg_catalog.name
                    OR t.tgname OPERATOR(pg_catalog.=) 'elzoo_log_prefix_identity_delete'::pg_catalog.name
                    OR t.tgname OPERATOR(pg_catalog.=) 'elzoo_log_prefix_identity_update'::pg_catalog.name
                    OR t.tgname OPERATOR(pg_catalog.=) 'elzoo_log_prefix_identity_bump'::pg_catalog.name
                  )),
               (SELECT pg_catalog.count(*)::pg_catalog.int4
                FROM pg_catalog.pg_proc p
                WHERE p.oid OPERATOR(pg_catalog.=) pg_catalog.to_regprocedure($4)::pg_catalog.oid
                   OR p.oid OPERATOR(pg_catalog.=) pg_catalog.to_regprocedure($5)::pg_catalog.oid
                   OR p.oid OPERATOR(pg_catalog.=) pg_catalog.to_regprocedure($6)::pg_catalog.oid)
        """,
        [marker, stream_marker, records, bump_truncate, bump_delete, bump_update]
      ).rows

    {marker_exists, stream_marker_exists, valid_pairs, any_triggers, any_functions}
  end

  @impl true
  def read_at(store, stream, sequence) do
    read(store, :read_at, fn opts ->
      h = fetch_head(opts, stream)

      if sequence <= h.low_water do
        {:error, {:pruned, h.low_water}}
      else
        rows =
          query(
            opts,
            "SELECT #{@record_fields} FROM #{table(opts, "elzoo_log_records")} WHERE stream = $1 AND sequence = $2",
            [stream, sequence]
          ).rows

        {:read_at_snapshot, rows, h}
      end
    end)
  end

  @doc """
  The committed record of `stream` holding `key` (needs `LookupMigration`):
  above `low_water` and at or below the head revision, read in one statement
  that joins the head, so the head and the row come from one snapshot.
  Without the migration's column it returns `{:error, :lookup_unsupported}`.
  An invalid stream or key cannot be held by any record: `{:ok, :absent}`,
  with no statement, as Memory answers.
  """
  @impl true
  def lookup(store, stream, key) do
    if Codec.stream?(stream) and Codec.lookup_key?(key) do
      read(store, :lookup, fn opts ->
        rows = key_statement(fn -> query(opts, lookup_sql(opts), [stream, key]).rows end)

        case rows do
          [] -> {:ok, :absent}
          [[_, _, _, _, _, _, _, _] = row] -> {:ok, record(opts, row)}
          _ -> throw(:malformed)
        end
      end)
    else
      {:ok, :absent}
    end
  end

  @doc false
  # The one statement of lookup/3; public only so its plan can be tested.
  def lookup_sql(opts) do
    fields = @record_fields |> String.split(", ") |> Enum.map_join(", ", &"r.#{&1}")

    "SELECT #{fields}, r.lookup_key FROM #{table(opts, "elzoo_log_records")} r " <>
      "JOIN #{table(opts, "elzoo_log_heads")} h ON h.stream = r.stream " <>
      "WHERE r.stream = $1 AND r.lookup_key = $2 " <>
      "AND r.sequence > h.low_water AND r.sequence <= h.revision"
  end

  @impl true
  def put_checkpoint(store, checkpoint) do
    info =
      if is_map(checkpoint) do
        %{
          operation: :put_checkpoint,
          stream: Map.get(checkpoint, :stream),
          expected: Map.get(checkpoint, :sequence),
          target: Map.get(checkpoint, :sequence),
          nonce: Map.get(checkpoint, :nonce),
          digest: Map.get(checkpoint, :digest)
        }
      else
        %{
          operation: :put_checkpoint,
          stream: nil,
          expected: nil,
          target: nil,
          nonce: nil,
          digest: nil
        }
      end

    opts = options(store)

    cond do
      not Codec.checkpoint_valid?(checkpoint) ->
        Store.unknown(info, :malformed_reply)

      byte_size(Codec.checkpoint_bytes(checkpoint)) + 32 > opts.limits.max_checkpoint_bytes ->
        {:rejected, :checkpoint_too_large}

      true ->
        write(opts, info, fn ->
          h = lock_head(opts, checkpoint.stream)

          if checkpoint.sequence > h.revision,
            do: opts.repo.rollback({:rejected, :checkpoint_beyond_tail})

          if checkpoint.sequence < h.low_water,
            do: opts.repo.rollback({:rejected, :checkpoint_below_low_water})

          c = checkpoint

          query(
            opts,
            "INSERT INTO #{table(opts, "elzoo_checkpoints")} (#{@checkpoint_fields}) VALUES ($1,$2,$3,$4,$5,$6,$7,$8)",
            [
              c.stream,
              c.sequence,
              c.fold_version,
              c.model,
              Codec.cursor_bytes(c.cursor),
              Codec.seen_bytes(c.seen),
              c.nonce,
              c.digest
            ]
          )

          {:committed, c.sequence}
        end)
    end
  end

  @impl true
  def latest_checkpoint(store, stream, version) do
    read(store, :latest_checkpoint, fn opts ->
      {:ok, fetch_latest_checkpoint(opts, stream, version)}
    end)
  end

  @impl true
  def checkpoint_snapshot(store, stream, version) do
    read(store, :checkpoint_snapshot, fn opts ->
      head = fetch_head(opts, stream)
      latest = fetch_latest_checkpoint(opts, stream, version)
      {:ok, head, latest}
    end)
  end

  @impl true
  def previous_checkpoint(store, stream, before_sequence, version, min_sequence) do
    read(store, :previous_checkpoint, fn opts ->
      rows =
        query(
          opts,
          "SELECT #{@checkpoint_fields} FROM #{table(opts, "elzoo_checkpoints")} WHERE stream = $1 AND fold_version = $2 AND sequence < $3 AND sequence >= $4 ORDER BY sequence DESC LIMIT 1",
          [stream, version, before_sequence, min_sequence]
        ).rows

      {:ok,
       case rows do
         [] -> :none
         [c] -> checkpoint(c)
       end}
    end)
  end

  defp fetch_latest_checkpoint(opts, stream, version) do
    rows =
      query(
        opts,
        "SELECT #{@checkpoint_fields} FROM #{table(opts, "elzoo_checkpoints")} WHERE stream = $1 AND fold_version = $2 ORDER BY sequence DESC LIMIT 1",
        [stream, version]
      ).rows

    case rows do
      [] -> :none
      [c] -> checkpoint(c)
    end
  end

  @impl true
  def read_checkpoint(store, stream, sequence, version) do
    read(store, :read_checkpoint, fn opts ->
      rows =
        query(
          opts,
          "SELECT #{@checkpoint_fields} FROM #{table(opts, "elzoo_checkpoints")} WHERE stream = $1 AND sequence = $2 AND fold_version = $3",
          [stream, sequence, version]
        ).rows

      {:ok,
       case rows do
         [] -> :absent
         [c] -> checkpoint(c)
       end}
    end)
  end

  @impl true
  def pending(store, stream, limit) do
    read(store, :pending, fn opts ->
      fetch_pending_items(opts, stream, limit)
    end)
  end

  @impl true
  def pending_snapshot(store, stream, limit) do
    read(store, :pending_snapshot, fn opts ->
      head = fetch_head(opts, stream)

      case fetch_pending_items(opts, stream, limit) do
        {:ok, decoded} -> {:ok, decoded, head}
        error -> error
      end
    end)
  end

  defp fetch_pending_items(opts, stream, limit) do
    rows =
      query(
        opts,
        "SELECT #{@item_fields} FROM #{table(opts, "elzoo_outbox")} WHERE stream = $1 AND state = 'pending' ORDER BY sequence, position LIMIT $2",
        [stream, limit]
      ).rows

    decoded = Enum.map(rows, &item/1)
    if Enum.all?(decoded, &valid_item?(opts, &1)), do: {:ok, decoded}, else: {:error, :malformed}
  end

  @impl true
  def read_ack(store, id) do
    with {:ok, {stream, sequence, position}} <- Codec.parse_key(id) do
      read(store, :read_ack, fn opts ->
        rows =
          query(
            opts,
            "SELECT #{@item_fields} FROM #{table(opts, "elzoo_outbox")} WHERE stream=$1 AND sequence=$2 AND position=$3",
            [stream, sequence, position]
          ).rows

        case rows do
          [] ->
            {:ok, :absent}

          [row] ->
            i = item(row)
            if valid_item?(opts, i), do: {:ok, i}, else: {:error, :malformed}
        end
      end)
    else
      _ -> {:error, :malformed}
    end
  end

  @impl true
  def read_acks(store, []) do
    read(store, :read_acks, fn _opts -> {:ok, %{}} end)
  end

  def read_acks(store, ids) when is_list(ids) do
    case parse_ack_keys(ids, MapSet.new(), [], [], [], []) do
      {:ok, unique_ids, streams, seqs, positions} ->
        read(store, :read_acks, fn opts ->
          rows =
            query(
              opts,
              "SELECT #{@item_fields} FROM #{table(opts, "elzoo_outbox")} o " <>
                "JOIN ROWS FROM (pg_catalog.UNNEST($1::pg_catalog.text[]), pg_catalog.UNNEST($2::pg_catalog.int8[]), pg_catalog.UNNEST($3::pg_catalog.int4[])) AS k(k_stream, k_sequence, k_position) " <>
                "ON o.stream = k.k_stream AND o.sequence = k.k_sequence AND o.position = k.k_position",
              [Enum.reverse(streams), Enum.reverse(seqs), Enum.reverse(positions)]
            ).rows

          decoded = Enum.map(rows, &item/1)

          if Enum.all?(decoded, &valid_item?(opts, &1)) do
            by_id = Map.new(decoded, &{&1.idempotency_key, &1})
            {:ok, Map.new(unique_ids, &{&1, Map.get(by_id, &1, :absent)})}
          else
            {:error, :malformed}
          end
        end)

      :error ->
        {:error, :malformed}
    end
  end

  def read_acks(_store, _), do: {:error, :malformed}

  defp parse_ack_keys([], _seen, unique_ids, streams, seqs, positions),
    do: {:ok, unique_ids, streams, seqs, positions}

  defp parse_ack_keys([id | rest], seen, unique_ids, streams, seqs, positions) do
    case Codec.parse_key(id) do
      {:ok, {stream, seq, pos}} ->
        if MapSet.member?(seen, id) do
          parse_ack_keys(rest, seen, unique_ids, streams, seqs, positions)
        else
          parse_ack_keys(
            rest,
            MapSet.put(seen, id),
            [id | unique_ids],
            [stream | streams],
            [seq | seqs],
            [pos | positions]
          )
        end

      _ ->
        :error
    end
  end

  defp parse_ack_keys(_, _, _, _, _, _), do: :error

  @impl true
  def ack(store, id, nonce) do
    with {:ok, {stream, sequence, position}} <- Codec.parse_key(id), true <- Codec.nonce?(nonce) do
      opts = options(store)
      request = Codec.ack_receipt(id, nonce)

      write(opts, request, fn ->
        # Lock only the target outbox row, never elzoo_log_heads: appends write
        # new sequences and retain only deletes acked rows after verifying no
        # pending row exists <= through, so ack never contends with appends.
        rows =
          query(
            opts,
            "SELECT #{@item_fields} FROM #{table(opts, "elzoo_outbox")} WHERE stream=$1 AND sequence=$2 AND position=$3 FOR UPDATE",
            [stream, sequence, position]
          ).rows

        barrier(opts, :ack, :after_item_lock)

        case rows do
          [row] ->
            i = item(row)
            if not valid_item?(opts, i), do: opts.repo.rollback(:malformed)

            if i.state != :pending,
              do: opts.repo.rollback({:conflict, %{expected: sequence, observed: :unknown}})

          [] ->
            opts.repo.rollback({:conflict, %{expected: sequence, observed: :unknown}})
        end

        query(
          opts,
          "UPDATE #{table(opts, "elzoo_outbox")} SET state='acked', ack_nonce=$4, ack_digest=$5 WHERE stream=$1 AND sequence=$2 AND position=$3 AND state='pending'",
          [stream, sequence, position, nonce, request.digest]
        )

        {:committed, sequence}
      end)
    else
      _ -> {:rejected, :invalid_outbox_item}
    end
  end

  @doc """
  Acknowledge a batch of `{idempotency_key, nonce}` outbox items in one
  PostgreSQL transaction using canonical `(stream, sequence, position)` lock
  ordering and a single `UNNEST` update. Falls back to sequential `ack/3` when
  test hooks or barriers are attached.
  """
  def ack_batch(store, pairs) when is_list(pairs) do
    opts = options(store)

    cond do
      List.improper?(pairs) ->
        {:error, :malformed}

      pairs == [] ->
        %{}

      Map.get(opts, :test_dispatch) != nil or Map.get(opts, :before_write) != nil or
          Map.get(opts, :test_hook) != nil ->
        {valid_pairs, rejected} = partition_ack_batch(pairs)

        seq =
          Map.new(valid_pairs, fn {id, _, _, _, nonce, _} -> {id, ack(store, id, nonce)} end)

        Map.merge(rejected, seq)

      true ->
        do_ack_batch(opts, pairs)
    end
  end

  def ack_batch(_store, _pairs), do: {:error, :malformed}

  defp partition_ack_batch(pairs) do
    counts =
      Enum.reduce(pairs, %{}, fn
        {id, _nonce}, acc -> Map.update(acc, id, 1, &(&1 + 1))
        other, acc -> Map.update(acc, other, 1, &(&1 + 1))
      end)

    {valid_rev, invalid} =
      Enum.reduce(pairs, {[], %{}}, fn
        {id, nonce}, {v_acc, inv_acc} ->
          cond do
            Map.fetch!(counts, id) > 1 ->
              {v_acc, Map.put(inv_acc, id, {:rejected, :invalid_outbox_item})}

            true ->
              with {:ok, {stream, sequence, position}} <- Codec.parse_key(id),
                   true <- Codec.nonce?(nonce) do
                request = Codec.ack_receipt(id, nonce)
                {[{id, stream, sequence, position, nonce, request} | v_acc], inv_acc}
              else
                _ -> {v_acc, Map.put(inv_acc, id, {:rejected, :invalid_outbox_item})}
              end
          end

        other, {v_acc, inv_acc} ->
          {v_acc, Map.put(inv_acc, other, {:rejected, :invalid_outbox_item})}
      end)

    {Enum.reverse(valid_rev), invalid}
  end

  defp do_ack_batch(opts, pairs) do
    {valid, invalid} = partition_ack_batch(pairs)

    if valid == [] do
      invalid
    else
      ordered = Enum.sort_by(valid, fn {_, s, seq, pos, _, _} -> {s, seq, pos} end)

      case safe_caller_transaction(opts) do
        {:ok, true} ->
          Map.merge(
            invalid,
            Map.new(ordered, fn {id, _, _, _, _, _} -> {id, {:rejected, :caller_transaction}} end)
          )

        {:error, cause} ->
          Map.merge(
            invalid,
            Map.new(ordered, fn {id, _, _, _, _, req} -> {id, Store.unknown(req, cause)} end)
          )

        {:ok, false} ->
          run_ack_batch_tx(opts, ordered, invalid)
      end
    end
  end

  defp safe_caller_transaction(opts) do
    {:ok, caller_transaction?(opts)}
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :unavailable}
    _ -> {:error, :unavailable}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  defp run_ack_batch_tx(opts, ordered, invalid) do
    streams = Enum.map(ordered, &elem(&1, 1))
    seqs = Enum.map(ordered, &elem(&1, 2))
    positions = Enum.map(ordered, &elem(&1, 3))

    batch_results =
      try do
        case opts.repo.transaction(
               fn ->
                 rows =
                   query(
                     opts,
                     "SELECT #{@item_fields} FROM #{table(opts, "elzoo_outbox")} WHERE (stream, sequence, position) IN (SELECT * FROM ROWS FROM (pg_catalog.unnest($1::pg_catalog.text[]), pg_catalog.unnest($2::pg_catalog.int8[]), pg_catalog.unnest($3::pg_catalog.int4[]))) ORDER BY stream, sequence, position FOR UPDATE",
                     [streams, seqs, positions]
                   ).rows

                 locked =
                   Map.new(rows, fn row ->
                     i = item(row)
                     {{i.stream, i.sequence, i.position}, i}
                   end)

                 {to_update, early} =
                   Enum.reduce(ordered, {[], %{}}, fn {id, s, seq, pos, nonce, req}, {upd, res} ->
                     case Map.get(locked, {s, seq, pos}) do
                       nil ->
                         {upd, Map.put(res, id, {:conflict, %{expected: seq, observed: :unknown}})}

                       i ->
                         cond do
                           not valid_item?(opts, i) ->
                             {upd, Map.put(res, id, Store.unknown(req, :unavailable))}

                           i.state != :pending ->
                             {upd,
                              Map.put(
                                res,
                                id,
                                {:conflict, %{expected: seq, observed: :unknown}}
                              )}

                           true ->
                             {[{id, s, seq, pos, nonce, req.digest} | upd], res}
                         end
                     end
                   end)

                 if to_update != [] do
                   upd_ordered = Enum.reverse(to_update)

                   query(
                     opts,
                     "UPDATE #{table(opts, "elzoo_outbox")} AS o SET state='acked', ack_nonce=v.ack_nonce, ack_digest=v.ack_digest FROM ROWS FROM (pg_catalog.unnest($1::pg_catalog.text[]), pg_catalog.unnest($2::pg_catalog.int8[]), pg_catalog.unnest($3::pg_catalog.int4[]), pg_catalog.unnest($4::pg_catalog.bytea[]), pg_catalog.unnest($5::pg_catalog.bytea[])) AS v(stream, sequence, position, ack_nonce, ack_digest) WHERE o.stream=v.stream AND o.sequence=v.sequence AND o.position=v.position AND o.state='pending'",
                     [
                       Enum.map(upd_ordered, &elem(&1, 1)),
                       Enum.map(upd_ordered, &elem(&1, 2)),
                       Enum.map(upd_ordered, &elem(&1, 3)),
                       Enum.map(upd_ordered, &elem(&1, 4)),
                       Enum.map(upd_ordered, &elem(&1, 5))
                     ]
                   )
                 end

                 Enum.reduce(to_update, early, fn {id, _s, seq, _pos, _n, _d}, acc ->
                   Map.put(acc, id, {:committed, seq})
                 end)
               end,
               timeout: Map.get(opts, :timeout, 30_000)
             ) do
          {:ok, results} ->
            results

          {:error, _} ->
            Map.new(ordered, fn {id, _, _, _, _, req} ->
              {id, Store.unknown(req, :unavailable)}
            end)
        end
      rescue
        _ in [Postgrex.Error, DBConnection.ConnectionError] ->
          Map.new(ordered, fn {id, _, _, _, _, req} -> {id, Store.unknown(req, :unavailable)} end)

        e in [RuntimeError, ArgumentError] ->
          cause = if stopped_repo?(e, __STACKTRACE__), do: :unavailable, else: :exception
          Map.new(ordered, fn {id, _, _, _, _, req} -> {id, Store.unknown(req, cause)} end)

        _ ->
          Map.new(ordered, fn {id, _, _, _, _, req} -> {id, Store.unknown(req, :exception)} end)
      catch
        :exit, {:timeout, _} ->
          Map.new(ordered, fn {id, _, _, _, _, req} -> {id, Store.unknown(req, :timeout)} end)

        :exit, _ ->
          Map.new(ordered, fn {id, _, _, _, _, req} -> {id, Store.unknown(req, :exit)} end)

        _, _ ->
          Map.new(ordered, fn {id, _, _, _, _, req} -> {id, Store.unknown(req, :exception)} end)
      end

    Map.merge(invalid, batch_results)
  end

  @max_retain_records 10_000
  @anchor_page_size 100

  @doc "Maximum number of log records deleted in a single `retain/5` transaction."
  @spec max_retain_records() :: pos_integer()
  def max_retain_records, do: @max_retain_records

  @impl true
  def retain(store, stream, expected, through, nonce) do
    if Codec.stream?(stream) and Codec.uint?(expected) and Codec.uint?(through) and
         expected < through and through - expected <= @max_retain_records and Codec.nonce?(nonce) do
      opts = options(store)
      request = Codec.receipt(:retain, stream, expected, through, nonce)

      write(opts, request, fn ->
        h = lock_head(opts, stream)

        cond do
          through > h.revision ->
            opts.repo.rollback({:rejected, :invalid_retention_range})

          expected != h.low_water ->
            opts.repo.rollback({:conflict, %{expected: expected, observed: h.low_water}})

          true ->
            :ok
        end

        if not has_valid_anchor?(opts, stream, through, nil),
          do: opts.repo.rollback({:rejected, :retention_beyond_checkpoint})

        pending =
          query(
            opts,
            "SELECT 1 FROM #{table(opts, "elzoo_outbox")} WHERE stream=$1 AND sequence <= $2 AND state='pending' LIMIT 1",
            [stream, through]
          ).rows

        if pending != [], do: opts.repo.rollback({:rejected, :retention_beyond_pending_outbox})

        query(
          opts,
          "DELETE FROM #{table(opts, "elzoo_outbox")} WHERE stream=$1 AND sequence <= $2 AND state='acked'",
          [stream, through]
        )

        query(
          opts,
          "DELETE FROM #{table(opts, "elzoo_log_records")} WHERE stream=$1 AND sequence <= $2",
          [stream, through]
        )

        query(
          opts,
          "DELETE FROM #{table(opts, "elzoo_checkpoints")} WHERE stream=$1 AND sequence < $2",
          [stream, through]
        )

        query(
          opts,
          "UPDATE #{table(opts, "elzoo_log_heads")} SET low_water=$2, last_retention_nonce=$3, last_retention_digest=$4, last_retention_expected=$5, last_retention_through=$2 WHERE stream=$1",
          [stream, through, nonce, request.digest, expected]
        )

        {:committed, through}
      end)
    else
      {:rejected, :invalid_retention_range}
    end
  end

  defp has_valid_anchor?(opts, stream, through, cursor) do
    {sql, params} =
      case cursor do
        nil ->
          {"SELECT #{@checkpoint_fields} FROM #{table(opts, "elzoo_checkpoints")} WHERE stream=$1 AND sequence >= $2 ORDER BY sequence DESC, fold_version DESC LIMIT $3",
           [stream, through, @anchor_page_size]}

        {last_seq, last_ver} ->
          {"SELECT #{@checkpoint_fields} FROM #{table(opts, "elzoo_checkpoints")} WHERE stream=$1 AND sequence >= $2 AND (sequence < $3 OR (sequence = $3 AND fold_version < $4)) ORDER BY sequence DESC, fold_version DESC LIMIT $5",
           [stream, through, last_seq, last_ver, @anchor_page_size]}
      end

    rows = query(opts, sql, params).rows

    cond do
      Enum.any?(rows, fn row ->
        c = checkpoint(row)
        Codec.checkpoint_valid?(c) and not elem(c.cursor, 1)
      end) ->
        true

      length(rows) < @anchor_page_size ->
        false

      true ->
        [_, last_seq, last_ver | _] = List.last(rows)
        has_valid_anchor?(opts, stream, through, {last_seq, last_ver})
    end
  end

  @impl true
  def read_maintenance(store, stream, :retain),
    do:
      read(store, :read_maintenance, fn opts ->
        {:ok, Map.get(fetch_head(opts, stream), :last_retention, :absent)}
      end)

  def read_maintenance(store, _, :repair_torn_tail),
    do: refuse_in_caller_transaction(store, {:ok, :absent})

  def read_maintenance(_, _, _), do: {:error, :malformed}

  defp write(opts, request, transaction) do
    run = fn ->
      result =
        opts.repo.transaction(
          fn ->
            try do
              if is_function(before = Map.get(opts, :before_write), 2),
                do: before.(opts, request)

              result = transaction.()
              barrier(opts, request.operation, :before_commit)
              result
            rescue
              e in Postgrex.Error ->
                if e.postgres && e.postgres.code == :unique_violation,
                  do:
                    opts.repo.rollback(
                      {:conflict, %{expected: request.expected, observed: :unknown}}
                    ),
                  else: reraise(e, __STACKTRACE__)
            catch
              :throw, :lookup_unsupported -> opts.repo.rollback({:rejected, :lookup_unsupported})
            end
          end,
          timeout: Map.get(opts, :timeout, 30_000)
        )

      case result do
        {:ok, reply} ->
          barrier(opts, request.operation, :after_commit_reply)
          reply

        {:error, {:conflict, _} = reply} ->
          reply

        {:error, {:rejected, _} = reply} ->
          reply

        {:error, _} ->
          Store.unknown(request, :unavailable)
      end
    end

    try do
      result =
        case {caller_transaction?(opts), Map.get(opts, :test_dispatch)} do
          {true, _} -> {:rejected, :caller_transaction}
          {false, nil} -> run.()
          {false, dispatch} -> dispatch.(request.operation, request, run)
        end

      Store.classify_write({:reply, result}, request)
    rescue
      _ in [Postgrex.Error, DBConnection.ConnectionError] ->
        Store.unknown(request, :unavailable)

      e in [RuntimeError, ArgumentError] ->
        cause = if stopped_repo?(e, __STACKTRACE__), do: :unavailable, else: :exception
        Store.unknown(request, cause)

      _ ->
        Store.unknown(request, :exception)
    catch
      :exit, {:timeout, _} -> Store.unknown(request, :timeout)
      :exit, _ -> Store.unknown(request, :exit)
      _, _ -> Store.unknown(request, :exception)
    end
  end

  defp stopped_repo?(%RuntimeError{message: "could not lookup Ecto repo " <> _}, [
         {Ecto.Repo.Registry, :lookup, 1, _} | _
       ]),
       do: true

  defp stopped_repo?(%ArgumentError{}, [{Ecto.Repo.Registry, :lookup, _, _} | _]), do: true

  defp stopped_repo?(%ArgumentError{}, [
         {:ets, :lookup_element, [Ecto.Repo.Registry | _], _} | _
       ]),
       do: true

  defp stopped_repo?(_, _), do: false

  # These read callbacks send exactly one SELECT on every path.
  @one_statement_reads [
    :head,
    :lookup,
    :latest_checkpoint,
    :previous_checkpoint,
    :read_checkpoint,
    :pending,
    :read_ack,
    :read_maintenance
  ]

  defp read(store, operation, fun) do
    opts =
      try do
        options(store)
      rescue
        _ -> nil
      catch
        _, _ -> nil
      end

    if opts == nil do
      {:error, :unavailable}
    else
      run_read(opts, operation, fun)
    end
  end

  defp run_read(opts, operation, fun) do
    try do
      if caller_transaction?(opts), do: throw(:caller_transaction)

      case Map.get(opts, :test_read) do
        nil ->
          :ok

        hook ->
          case hook.(operation) do
            :ok -> :ok
            {:error, reason} -> throw(reason)
          end
      end

      if operation in @one_statement_reads and not opts.repo.checked_out?() do
        # One statement sees one snapshot: no transaction, one round trip. The
        # store timeout bounds the statement.
        fun.(Map.put(opts, :direct_read_timeout, Map.get(opts, :timeout, 5_000)))
      else
        case opts.repo.transaction(
               fn ->
                 query(opts, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
                 fun.(opts)
               end,
               timeout: Map.get(opts, :timeout, 5_000)
             ) do
          {:ok, {:read_snapshot, rows, head}} when operation == :read ->
            finish_read(opts, rows, head)

          {:ok, {:prefix_snapshot, rows, head, identity}}
          when operation == :read_with_prefix_identity ->
            barrier(opts, operation, :after_snapshot_before_validation)
            {:ok, Enum.map(rows, &record(opts, &1)), head, identity}

          {:ok, {:read_at_snapshot, rows, head}} when operation == :read_at ->
            finish_read_at(opts, rows, head)

          {:ok, result} ->
            result

          _ ->
            {:error, :unavailable}
        end
      end
    rescue
      _ -> {:error, :unavailable}
    catch
      :throw, :malformed ->
        {:error, :malformed}

      :throw, :caller_transaction ->
        {:error, :caller_transaction}

      :throw, :lookup_unsupported ->
        {:error, :lookup_unsupported}

      :throw, :prefix_identity_unsupported ->
        {:error, :prefix_identity_unsupported}

      :throw, :prefix_identity_missing_table ->
        classify_missing_prefix_identity(opts)

      _, _ ->
        {:error, :unavailable}
    end
  end

  defp classify_missing_prefix_identity(opts) do
    case prefix_identity_catalog(
           Map.put(opts, :direct_read_timeout, Map.get(opts, :timeout, 5_000))
         ) do
      {false, false, 0, 0, 0} -> {:error, :prefix_identity_unsupported}
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp finish_read(opts, rows, head) do
    barrier(opts, :read, :after_snapshot_before_validation)
    {:ok, Enum.map(rows, &record(opts, &1)), head}
  end

  defp finish_read_at(opts, rows, head) do
    barrier(opts, :read_at, :after_snapshot_before_validation)

    record =
      case rows do
        [] -> :absent
        [row] -> record(opts, row)
      end

    {:ok, record, head}
  end

  # Process-local check (Ecto SQL 3.14.0 reads the conn from the process dictionary);
  # it issues no statement. Callers keep it inside their never-raise handling.
  defp caller_transaction?(opts), do: opts.repo.in_transaction?() == true

  # Callbacks that otherwise answer without I/O. If the Repo cannot be looked up,
  # no caller transaction can be open on it, so the fixed reply stands.
  defp refuse_in_caller_transaction(store, reply) do
    caller? =
      try do
        caller_transaction?(options(store))
      rescue
        _ -> false
      catch
        _, _ -> false
      end

    cond do
      not caller? -> reply
      match?({:rejected, _}, reply) -> {:rejected, :caller_transaction}
      true -> {:error, :caller_transaction}
    end
  end

  defp insert_head(opts, stream),
    do:
      query(
        opts,
        "INSERT INTO #{table(opts, "elzoo_log_heads")} (stream,revision) VALUES ($1,0) ON CONFLICT DO NOTHING",
        [stream]
      )

  defp lock_head(opts, stream) do
    insert_head(opts, stream)
    h = fetch_head(opts, stream, " FOR UPDATE")
    barrier(opts, :maintenance, :after_head_lock)
    h
  end

  defp fetch_head(opts, stream, lock \\ "") do
    rows =
      query(
        opts,
        "SELECT revision, low_water, last_retention_nonce, last_retention_digest, last_retention_expected, last_retention_through FROM #{table(opts, "elzoo_log_heads")} WHERE stream=$1#{lock}",
        [stream]
      ).rows

    case rows do
      [] ->
        %{revision: 0, low_water: 0}

      [[revision, low_water, nonce, digest, expected, through]] ->
        if not Codec.uint?(revision) or not Codec.uint?(low_water) or low_water > revision,
          do: throw(:malformed)

        h = %{revision: revision, low_water: low_water}

        if [nonce, digest, expected, through] == [nil, nil, nil, nil] do
          h
        else
          if not Codec.uint?(expected) or not Codec.uint?(through) or not Codec.nonce?(nonce) or
               not is_binary(digest),
             do: throw(:malformed)

          receipt = Codec.receipt(:retain, stream, expected, through, nonce)
          if not Codec.receipt_valid?(receipt) or receipt.digest != digest, do: throw(:malformed)
          Map.put(h, :last_retention, receipt)
        end
    end
  end

  defp barrier(opts, operation, phase) do
    if hook = Map.get(opts, :test_hook), do: hook.(operation, phase, opts.repo)
    :ok
  end

  defp insert_record(opts, r) do
    case Map.get(r, :lookup_key) do
      nil ->
        query(
          opts,
          "INSERT INTO #{table(opts, "elzoo_log_records")} (#{@record_fields}) VALUES ($1,$2,$3,$4,$5,$6,$7)",
          [r.stream, r.sequence, r.kind, r.schema_version, r.payload, r.nonce, r.digest]
        )

      key ->
        key_statement(fn ->
          query(
            opts,
            "INSERT INTO #{table(opts, "elzoo_log_records")} (#{@record_fields}, lookup_key) VALUES ($1,$2,$3,$4,$5,$6,$7,$8)",
            [r.stream, r.sequence, r.kind, r.schema_version, r.payload, r.nonce, r.digest, key]
          )
        end)
    end
  end

  # After the head CAS (the head row is locked), so no other append of the
  # stream can commit a key between this check and the insert.
  # Only a committed, unpruned record holds a key: a row above low_water and at
  # or below the revision before this append's CAS (`expected`), as Memory's
  # key index. A row outside that window (written past the Store) does not
  # make the append a duplicate; if it has the same key, the unique index
  # refuses the insert as a physical collision (a conflict), and nothing is
  # written.
  defp refuse_held_keys(opts, stream, expected, records) do
    case for %{lookup_key: key} when key != nil <- records, do: key do
      [] ->
        :ok

      keys ->
        held =
          key_statement(fn ->
            query(
              opts,
              "SELECT 1 FROM #{table(opts, "elzoo_log_records")} r " <>
                "JOIN #{table(opts, "elzoo_log_heads")} h ON h.stream = r.stream " <>
                "WHERE r.stream = $1 AND r.lookup_key = ANY($2) " <>
                "AND r.sequence > h.low_water AND r.sequence <= $3 LIMIT 1",
              [stream, keys, expected]
            ).rows
          end)

        if held != [], do: opts.repo.rollback({:rejected, :duplicate_lookup_key})
    end
  end

  # A statement on the lookup_key column of a database without LookupMigration
  # fails with undefined_column before any write of its transaction commits.
  defp key_statement(fun) do
    fun.()
  rescue
    e in Postgrex.Error ->
      if e.postgres && e.postgres.code == :undefined_column,
        do: throw(:lookup_unsupported),
        else: reraise(e, __STACKTRACE__)
  end

  defp insert_item(opts, i),
    do:
      query(
        opts,
        "INSERT INTO #{table(opts, "elzoo_outbox")} (#{@item_fields}) VALUES ($1,$2,$3,$4,$5,$6,$7,'pending',NULL,NULL)",
        [i.stream, i.sequence, i.position, i.destination, i.payload, i.nonce, i.digest]
      )

  defp record(opts, [stream, seq, kind, version, payload, nonce, digest, key]),
    do:
      opts
      |> record([stream, seq, kind, version, payload, nonce, digest])
      |> Map.put(:lookup_key, key)

  defp record(opts, [stream, seq, kind, version, payload, nonce, digest]) do
    row = %Record{
      stream: stream,
      sequence: seq,
      kind: kind,
      schema_version: version,
      payload: payload,
      nonce: nonce,
      digest: digest
    }

    case Log.validate_row(row, opts.fold, opts.limits) do
      :ok -> row
      {:error, _} -> Map.from_struct(row)
    end
  end

  defp item([stream, seq, pos, dest, payload, nonce, digest, state, ack_nonce, ack_digest]) do
    state =
      case state do
        "pending" -> :pending
        "acked" -> :acked
        _ -> :invalid
      end

    %{
      stream: stream,
      sequence: seq,
      position: pos,
      destination: dest,
      payload: payload,
      nonce: nonce,
      digest: digest,
      state: state,
      ack_nonce: ack_nonce,
      ack_digest: ack_digest,
      idempotency_key: Codec.item_key(stream, seq, pos)
    }
  end

  defp checkpoint([stream, seq, version, model, cursor, seen, nonce, digest]) do
    c = %{
      stream: stream,
      sequence: seq,
      fold_version: version,
      model: model,
      nonce: nonce,
      digest: digest
    }

    with {:ok, cursor} <- Codec.decode_cursor(cursor), {:ok, seen} <- Codec.decode_seen(seen) do
      decoded = Map.merge(c, %{cursor: cursor, seen: seen})
      if Codec.checkpoint_valid?(decoded), do: decoded, else: Map.delete(decoded, :digest)
    else
      _ -> c
    end
  end

  defp valid_item?(opts, i),
    do:
      Codec.item_valid?(i) and i.destination in Map.get(opts.fold, :destinations, []) and
        byte_size(i.payload) <= opts.limits.max_record_bytes

  defp valid_batch?(opts, stream, expected, records, items) do
    nonce = hd(records).nonce

    Enum.with_index(records, expected + 1)
    |> Enum.all?(fn {r, seq} ->
      r.stream == stream and r.sequence == seq and r.nonce == nonce and
        Log.validate_row(r, opts.fold, opts.limits) == :ok
    end) and
      Enum.all?(items, fn i ->
        valid_item?(opts, i) and i.stream == stream and i.nonce == nonce and i.state == :pending and
          i.sequence > expected and i.sequence <= expected + length(records)
      end) and length(Enum.uniq_by(items, & &1.idempotency_key)) == length(items)
  end
end
