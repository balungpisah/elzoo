# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Lease.Postgres do
  @moduledoc """
  PostgreSQL Adapter of `state/lease` over the `integration/sql` Store schema
  (ownership decision OD-1, Option L). Every lease operation is **one
  transaction** on the Store's own Repo: lock the key's head row
  (`FOR UPDATE`), sample `clock_timestamp()` under that lock, read the latest
  lease record, let the pure shell decide, insert the lease record(s) and
  advance the revision, commit. The holder's non-terminal state writes keep
  using the ready Store's public `append`; the rows this Adapter writes are
  ordinary Store records (`Elzoo.DurableLog.Record`, same digest and nonce
  rules), so `read`, `replay`, `confirm` and `retain` handle them unchanged.

  OD-1a: this Adapter understands migration version 1 of
  `Elzoo.DurableLog.Postgres.Migration` only (tables `elzoo_log_heads` and
  `elzoo_log_records` under the Store's prefix) and fails closed with
  `{:error, {:schema, detail}}` on any other table shape, checked at `new/2`
  and before the first statement of every transaction. One optional group is
  accepted only whole and only in exactly its catalog rendering: the nullable
  `lookup_key` column (plain: not generated, not identity, not of a domain)
  and the `elzoo_record_lookup_key_bounds` check of `integration/sql`'s
  `LookupMigration` (ELZ-454), which lease rows leave `NULL`; the lookup
  index is not read. Every pinned column must be plain in the same sense
  (ELZ-551).

  Every entry point refuses to run inside the caller's open Ecto transaction
  (`repo.in_transaction?/0`) before any statement, for the ELZ-032 reason.
  """
  alias Ecto.Adapters.SQL
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Postgres, Store}
  alias Elzoo.Lease.{Clock, Record}

  @transaction_timeout_grace 1_000

  defstruct [:repo, :prefix, :fold, :limits, :timeout, :hook]

  # Migration v1 pin (OD-1a): columns as {name, data_type, is_nullable, column_default}
  # and constraints as {name, type, definition} exactly as PostgreSQL renders them.
  @heads_columns MapSet.new([
                   {"stream", "text", "NO", nil},
                   {"revision", "bigint", "NO", nil},
                   {"low_water", "bigint", "NO", "0"},
                   {"last_retention_nonce", "bytea", "YES", nil},
                   {"last_retention_digest", "bytea", "YES", nil},
                   {"last_retention_expected", "bigint", "YES", nil},
                   {"last_retention_through", "bigint", "YES", nil}
                 ])
  @heads_constraints MapSet.new([
                       {"elzoo_log_heads_pkey", "p", "PRIMARY KEY (stream)"},
                       {"elzoo_head_bounds", "c",
                        "CHECK (((revision >= 0) AND (low_water >= 0) AND (low_water <= revision)))"}
                     ])
  @records_columns MapSet.new([
                     {"stream", "text", "NO", nil},
                     {"sequence", "bigint", "NO", nil},
                     {"kind", "text", "NO", nil},
                     {"schema_version", "integer", "NO", nil},
                     {"payload", "bytea", "NO", nil},
                     {"nonce", "bytea", "NO", nil},
                     {"digest", "bytea", "NO", nil}
                   ])
  @records_constraints MapSet.new([
                         {"elzoo_log_records_pkey", "p", "PRIMARY KEY (stream, sequence)"},
                         {"elzoo_record_bounds", "c",
                          "CHECK (((sequence > 0) AND (schema_version > 0) AND (octet_length(nonce) = 16) AND (octet_length(digest) = 32)))"}
                       ])
  # The one optional group (ELZ-454's LookupMigration): the nullable lookup_key column and its
  # bounds CHECK, accepted only together and only in exactly these definitions. A lease row
  # leaves lookup_key NULL (the insert names its columns, the key is outside the digest, the
  # CHECK admits NULL and the partial unique index ignores NULL), so the group cannot change a
  # lease row. Any other extension of the tables stays refused.
  @lookup_column {"lookup_key", "text", "YES", nil}
  @lookup_constraint {"elzoo_record_lookup_key_bounds", "c",
                      "CHECK (((lookup_key IS NULL) OR ((octet_length(lookup_key) >= 1) AND (octet_length(lookup_key) <= 512))))"}
  @record_fields "stream, sequence, kind, schema_version, payload, nonce, digest"

  @doc "Build the Adapter from the Store term; checks the schema shape (OD-1a)."
  def new({Postgres, opts}, lease_opts) do
    opts = Map.new(opts)

    backend = %__MODULE__{
      repo: opts.repo,
      prefix: Map.get(opts, :prefix, "public"),
      fold: opts.fold,
      limits: opts.limits,
      timeout: Keyword.get(lease_opts, :timeout_ms, 30_000),
      hook: Keyword.get(lease_opts, :test_hook)
    }

    cond do
      caller_transaction?(backend) -> {:error, :caller_transaction}
      true -> with :ok <- schema_check(backend), do: {:ok, backend}
    end
  end

  @doc "OD-1a shape check of the two tables through information_schema (read-only)."
  def schema_check(backend) do
    try do
      case shape(backend) do
        :ok -> :ok
        {:schema, detail} -> {:error, {:schema, detail}}
      end
    rescue
      _ -> {:error, :unavailable}
    catch
      _, _ -> {:error, :unavailable}
    end
  end

  defp shape(backend) do
    {columns, constraints, server_version_num} = catalog(backend)
    compare_shape(columns, constraints, server_version_num)
  end

  # The catalog rows that shape/1 compares. Public only so that a test can check the production
  # read itself (eight fields per column row); not part of the Piece's API.
  @doc false
  def catalog(backend) do
    # Every relation, function, type and operator below is qualified with pg_catalog (or is
    # information_schema's view, named with its schema): the statements are parsed under the
    # caller's search_path, so an unqualified name could resolve to a temporary relation of the
    # session or to an object of a schema ahead of pg_catalog before any pin runs. This covers
    # the reads' own name resolution, not every rendered value: a temporary type of the session
    # stays visible ahead of pg_catalog when a type is rendered (which can only fail closed).
    columns =
      query(
        backend,
        """
        SELECT table_name::pg_catalog.text, column_name::pg_catalog.text,
               data_type::pg_catalog.text, is_nullable::pg_catalog.text,
               column_default::pg_catalog.text, is_generated::pg_catalog.text,
               is_identity::pg_catalog.text, domain_name::pg_catalog.text
        FROM information_schema.columns
        WHERE table_schema::pg_catalog.text OPERATOR(pg_catalog.=) $1::pg_catalog.text
          AND table_name::pg_catalog.text OPERATOR(pg_catalog.=)
              ANY (ARRAY['elzoo_log_heads', 'elzoo_log_records']::pg_catalog.text[])
        """,
        [backend.prefix]
      ).rows

    # pg_get_constraintdef names a function or operator bare when the session's search_path finds
    # it, so the same text can mean another function (a schema's own octet_length ahead of
    # pg_catalog). The read pins search_path to pg_catalog for this statement: a function or
    # operator binding of a pinned CHECK outside pg_catalog then renders schema-qualified and
    # equals no pin. The statement saves the caller's
    # search_path, pins it, reads, and sets the saved value back (each step a MATERIALIZED CTE
    # that the next reads), so the session's setting is unchanged afterwards; a statement that
    # raises aborts its transaction, whose rollback restores it.
    constraints =
      query(
        backend,
        """
        WITH saved AS MATERIALIZED (
          SELECT pg_catalog.current_setting('search_path') AS value),
        pinned AS MATERIALIZED (
          SELECT pg_catalog.set_config('search_path', 'pg_catalog', true) AS value FROM saved),
        found AS MATERIALIZED (
          SELECT cl.relname::pg_catalog.text AS relname, c.conname::pg_catalog.text AS conname,
                 c.contype::pg_catalog.text AS contype,
                 pg_catalog.pg_get_constraintdef(c.oid) AS definition
          FROM pinned, pg_catalog.pg_constraint c
          JOIN pg_catalog.pg_class cl ON cl.oid OPERATOR(pg_catalog.=) c.conrelid
          JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) cl.relnamespace
          WHERE n.nspname OPERATOR(pg_catalog.=) $1::pg_catalog.name
            AND cl.relname OPERATOR(pg_catalog.=)
                ANY (ARRAY['elzoo_log_heads', 'elzoo_log_records']::pg_catalog.name[])),
        restored AS MATERIALIZED (
          SELECT pg_catalog.set_config('search_path', saved.value, true) AS value
          FROM saved, (SELECT pg_catalog.count(*) FROM found) AS read)
        SELECT found.relname, found.conname, found.contype, found.definition
        FROM restored LEFT JOIN found ON true
        """,
        [backend.prefix]
      ).rows
      |> Enum.reject(&match?([nil | _], &1))

    [[server_version_num]] =
      query(
        backend,
        "SELECT pg_catalog.current_setting('server_version_num')::pg_catalog.int4"
      ).rows

    {columns, constraints, server_version_num}
  end

  # The pure OD-1a comparison of the catalog rows that shape/1 reads. Public only so that it
  # can be tested without a database server of each version; not part of the Piece's API.
  @doc false
  def compare_shape(columns, constraints, server_version_num) do
    actual_columns = fn table ->
      columns
      |> Enum.filter(&(hd(&1) == table))
      |> Enum.map(&column_tuple/1)
      |> MapSet.new()
    end

    actual_constraints = fn table ->
      constraints
      |> Enum.filter(&(hd(&1) == table))
      |> Enum.map(fn [_, name, type, def] -> {name, type, def} end)
      |> MapSet.new()
    end

    records_columns = actual_columns.("elzoo_log_records")
    records_constraints = actual_constraints.("elzoo_log_records")

    # With the whole lookup group present and exact, its two members are expected; otherwise
    # the pin stays migration v1 alone and any member present is reported as unexpected.
    {expected_records_columns, expected_records_constraints} =
      if MapSet.member?(records_columns, @lookup_column) and
           MapSet.member?(records_constraints, @lookup_constraint),
         do:
           {MapSet.put(@records_columns, @lookup_column),
            MapSet.put(@records_constraints, @lookup_constraint)},
         else: {@records_columns, @records_constraints}

    detail = %{
      version: 1,
      heads: %{
        columns: diff(@heads_columns, actual_columns.("elzoo_log_heads")),
        constraints:
          constraint_diff(
            "elzoo_log_heads",
            @heads_columns,
            @heads_constraints,
            actual_constraints.("elzoo_log_heads"),
            server_version_num
          )
      },
      records: %{
        columns: diff(expected_records_columns, records_columns),
        constraints:
          constraint_diff(
            "elzoo_log_records",
            expected_records_columns,
            expected_records_constraints,
            records_constraints,
            server_version_num
          )
      }
    }

    clean? =
      Enum.all?(
        [
          detail.heads.columns,
          detail.heads.constraints,
          detail.records.columns,
          detail.records.constraints
        ],
        &(&1.missing == [] and &1.unexpected == [])
      )

    if clean?, do: :ok, else: {:schema, detail}
  end

  # PostgreSQL 18 and later also store each NOT NULL column as a constraint row (contype n)
  # rendered "NOT NULL <column>" (ELZ-416). Its name is <table>_<column>_not_null, followed by
  # the unpadded decimal 1..2147483647 that ChooseConstraintName appends when that name is
  # already taken in the schema; the longest tracked name stays below the 63-byte limit, so
  # PostgreSQL never truncates it. On such a server migration v1 has exactly one such row for
  # each column it declares NOT NULL; an older server stores none, so any n row there is
  # unexpected. A missing row is reported under its unsuffixed name; every n row that is not
  # the one row of a pinned NOT NULL column of this table (another name or suffix, another
  # rendering, a second row) is unexpected.
  defp constraint_diff(table, columns, constraints, actual, server_version_num)
       when server_version_num >= 180_000 do
    {not_null, other} = Enum.split_with(actual, &match?({_, "n", _}, &1))

    {missing, unexpected} =
      for {column, _type, "NO", _default} <- Enum.sort(columns),
          reduce: {[], Enum.sort(not_null)} do
        {missing, rows} ->
          case Enum.find(rows, &not_null_row?(&1, table, column)) do
            nil -> {[{"#{table}_#{column}_not_null", "n", "NOT NULL #{column}"} | missing], rows}
            row -> {missing, List.delete(rows, row)}
          end
      end

    rest = diff(constraints, MapSet.new(other))

    %{
      missing: Enum.sort(rest.missing ++ missing),
      unexpected: Enum.sort(rest.unexpected ++ unexpected)
    }
  end

  defp constraint_diff(_table, _columns, constraints, actual, _server_version_num),
    do: diff(constraints, actual)

  defp not_null_row?({name, "n", definition}, table, column) do
    base = "#{table}_#{column}_not_null"

    definition == "NOT NULL #{column}" and String.starts_with?(name, base) and
      generated_suffix?(binary_part(name, byte_size(base), byte_size(name) - byte_size(base)))
  end

  defp generated_suffix?(""), do: true

  defp generated_suffix?(suffix) do
    case Integer.parse(suffix) do
      {n, ""} -> n in 1..2_147_483_647 and Integer.to_string(n) == suffix
      _ -> false
    end
  end

  # A plain column is {name, type, nullable, default}, as pinned. The catalog read also gives
  # is_generated, is_identity and domain_name (ELZ-551): a generated or identity column, or one
  # of a domain type, can write a value the lease does not supply (a generated or domain-default
  # lookup_key would key every lease row) while showing the same four fields. Such a column keeps
  # those facts in a fifth element, so it equals no pin and is reported as unexpected (and its
  # plain pin as missing). Rows of four fields after the table name (older test fixtures) are plain.
  # The four-field form (table, column, type, nullability, default) is for pure fixtures: the
  # ELZ-416 cases and the synthetic lookup cases of ELZ-551. shape/1's read always returns all
  # eight fields (LS30 checks that), so a production row is never taken as plain for want of them.
  defp column_tuple([_, c, t, n, d]), do: {c, t, n, d}
  defp column_tuple([_, c, t, n, d, "NEVER", "NO", nil]), do: {c, t, n, d}

  defp column_tuple([_, c, t, n, d, generated, identity, domain]),
    do: {c, t, n, d, %{is_generated: generated, is_identity: identity, domain_name: domain}}

  defp diff(expected, actual),
    do: %{
      missing: MapSet.difference(expected, actual) |> Enum.sort(),
      unexpected: MapSet.difference(actual, expected) |> Enum.sort()
    }

  @doc """
  The holder's non-terminal write on PostgreSQL: rows of a lease kind are
  refused with `{:error, {:invalid, :records}}` before any Store call, then the
  OD-1a shape check, then the ready Store's append.
  """
  def store_write(backend, store, key, revision, rows, outbox, request) do
    cond do
      lease_row?(rows) ->
        {:error, {:invalid, :records}}

      caller_transaction?(backend) ->
        {:rejected, :caller_transaction}

      true ->
        case schema_check(backend) do
          :ok -> Store.write(store, :append, [key, revision, rows, outbox], request)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # Total: rows that are not maps with a kind are left to the Store.
  defp lease_row?([%{kind: kind} | rest]), do: Record.lease_kind?(kind) or lease_row?(rest)
  defp lease_row?([_ | rest]), do: lease_row?(rest)
  defp lease_row?(_), do: false

  @doc "Confirm by nonce only after the caller and OD-1a schema fences pass."
  def confirm(backend, store, key, expected, nonce, rows) do
    cond do
      caller_transaction?(backend) ->
        {:error, :caller_transaction}

      true ->
        case schema_check(backend) do
          :ok -> Log.confirm(store, key, expected, nonce, rows)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # One single-key lease transaction. `fun.(ctx)` receives
  # `%{key, revision, low_water, latest, now}` (latest is the latest lease
  # `%Record{}` or nil) and returns `{:write, rows, request, result}` or
  # `{:refuse, result}`. An internal step of this Piece: like a direct Store
  # call, it is outside the supported Contract.
  @doc false
  def single(backend, key, fun) do
    if caller_transaction?(backend),
      do: {:error, :caller_transaction},
      else: transact(backend, key, fun)
  end

  defp transact(backend, key, fun) do
    Process.put({__MODULE__, :wrote}, nil)

    # A malformed reply inside the transaction is reported here after the
    # Repo's rollback; the post-commit hooks run outside this catch and keep
    # their own failure semantics.
    outcome =
      try do
        {:ok,
         backend.repo.transaction(
           fn ->
             check_shape!(backend)
             lock_timeout!(backend)
             hook(backend, :before_lock, key)
             insert_head(backend, key)
             head = lock_head(backend, key, "FOR UPDATE")
             hook(backend, :after_lock, key)
             now = clock(backend)
             hook(backend, :after_clock, key)
             latest = latest(backend, key, head)

             case fun.(%{
                    key: key,
                    revision: head.revision,
                    low_water: head.low_water,
                    latest: latest,
                    now: now
                  }) do
               {:refuse, result} -> backend.repo.rollback({:refuse, result})
               {:write, rows, request, result} -> write!(backend, key, head, rows, request, result)
             end
           end,
           timeout: transaction_timeout(backend)
         )}
      rescue
        e -> {:done, failure(e)}
      catch
        :throw, :malformed -> {:done, malformed_failure()}
        :exit, reason -> {:done, failure(reason)}
      end

    try do
      case outcome do
        {:done, result} ->
          result

        {:ok, result} ->
          if match?({:ok, _}, result), do: hook(backend, :after_commit, key)
          unwrap(result)
      end
    rescue
      e -> failure(e)
    catch
      :exit, reason -> failure(reason)
    end
  end

  # One sweep transaction over sorted candidate keys (`claim_expired`). Per key:
  # `FOR UPDATE SKIP LOCKED`; when no row, `SAVEPOINT` + `FOR UPDATE NOWAIT`
  # decides existence and lock state at one instant (row → evaluate it; none →
  # free; `lock_not_available` → `skipped_locked`). Never inserts a head.
  # `fun.(ctx)` returns `{:write, rows, request, held}` or `{:refuse, refusal}`;
  # `free_fun.(key)` yields the refusal for a key without a committed head.
  # An internal step of this Piece: like a direct Store call, it is outside
  # the supported Contract.
  @doc false
  def sweep(backend, keys, limit, fun, free_fun) do
    if caller_transaction?(backend),
      do: {:error, :caller_transaction},
      else: sweep_transact(backend, keys, limit, fun, free_fun)
  end

  defp sweep_transact(backend, keys, limit, fun, free_fun) do
    Process.put({__MODULE__, :wrote}, nil)
    acc0 = %{held: [], refused: %{}, skipped_locked: [], skipped: []}

    outcome =
      try do
        {:ok,
         backend.repo.transaction(
           fn ->
             check_shape!(backend)
             lock_timeout!(backend)

             Enum.reduce(Enum.sort(keys), acc0, fn key, acc ->
               if length(acc.held) >= limit do
                 %{acc | skipped: acc.skipped ++ [key]}
               else
                 case lock_or_probe(backend, key) do
                   :locked_elsewhere ->
                     %{acc | skipped_locked: acc.skipped_locked ++ [key]}

                   :absent ->
                     %{acc | refused: Map.put(acc.refused, key, free_fun.(key))}

                   {:ok, head} ->
                     now = clock(backend)
                     hook(backend, :after_clock, key)
                     latest = latest(backend, key, head)

                     case fun.(%{
                            key: key,
                            revision: head.revision,
                            low_water: head.low_water,
                            latest: latest,
                            now: now
                          }) do
                       {:refuse, refusal} ->
                         %{acc | refused: Map.put(acc.refused, key, refusal)}

                       {:write, rows, request, held} ->
                         write!(backend, key, head, rows, request, held)
                         %{acc | held: acc.held ++ [held]}
                     end
                 end
               end
             end)
           end,
           timeout: transaction_timeout(backend)
         )}
      rescue
        e -> {:done, failure(e)}
      catch
        :throw, :malformed -> {:done, malformed_failure()}
        :exit, reason -> {:done, failure(reason)}
      end

    try do
      case outcome do
        {:done, result} ->
          result

        {:ok, result} ->
          case result do
            {:ok, acc} ->
              hook(backend, :before_return, :sweep)
              {:claimed, acc}

            other ->
              unwrap(other)
          end
      end
    rescue
      e -> failure(e)
    catch
      :exit, reason -> failure(reason)
    end
  end

  defp lock_or_probe(backend, key) do
    case SQL.query(
           backend.repo,
           "SELECT revision, low_water FROM #{table(backend, "elzoo_log_heads")} WHERE stream = $1 FOR UPDATE SKIP LOCKED",
           [key],
           log: false
         ) do
      {:ok, %{rows: [row]}} ->
        {:ok, locked_head(row)}

      {:ok, %{rows: []}} ->
        probe(backend, key)

      {:error, error} ->
        raise error

      # Any other successful reply shape is not a valid lookup outcome.
      {:ok, _} ->
        throw(:malformed)
    end
  end

  # The savepoint NOWAIT probe decides existence and lock state at one instant:
  # row → evaluate it; none → free; lock_not_available → skipped_locked.
  defp probe(backend, key) do
    hook(backend, :after_skip_locked, key)
    query(backend, "SAVEPOINT lease_probe")

    case SQL.query(
           backend.repo,
           "SELECT revision, low_water FROM #{table(backend, "elzoo_log_heads")} WHERE stream = $1 FOR UPDATE NOWAIT",
           [key],
           log: false
         ) do
      {:ok, %{rows: [row]}} ->
        query(backend, "RELEASE SAVEPOINT lease_probe")
        {:ok, locked_head(row)}

      {:ok, %{rows: []}} ->
        query(backend, "RELEASE SAVEPOINT lease_probe")
        :absent

      {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} ->
        query(backend, "ROLLBACK TO SAVEPOINT lease_probe")
        :locked_elsewhere

      {:error, error} ->
        raise error

      # Any other successful reply shape is not a valid probe outcome.
      {:ok, _} ->
        throw(:malformed)
    end
  end

  # The head row of a transaction lookup must be exactly the two locked
  # values; the unlocked reads keep their own failure semantics.
  defp locked_head([_, _] = row), do: head(row)
  defp locked_head(_row), do: throw(:malformed)

  @doc """
  Unlocked read protocol (`status/2`, `hold/3`, `retention_bound/2`): head,
  clock sample, latest lease record, head again; restart when the head moved,
  at most three times, then `{:error, :contended}`.
  """
  def read(backend, key) do
    if caller_transaction?(backend),
      do: {:error, :caller_transaction},
      else: read_attempt(backend, key, 3)
  end

  defp read_attempt(_backend, _key, 0), do: {:error, :contended}

  defp read_attempt(backend, key, attempts) do
    try do
      case shape(backend) do
        :ok -> :ok
        {:schema, detail} -> throw({:schema, detail})
      end

      first = fetch_head(backend, key)
      now = clock(backend)
      latest = latest(backend, key, first)
      second = fetch_head(backend, key)

      if first == second,
        do:
          {:ok,
           %{
             key: key,
             revision: first.revision,
             low_water: first.low_water,
             latest: latest,
             now: now
           }},
        else: read_attempt(backend, key, attempts - 1)
    rescue
      _ -> {:error, :unavailable}
    catch
      :throw, :malformed -> {:error, :malformed}
      :throw, {:schema, detail} -> {:error, {:schema, detail}}
      :exit, _ -> {:error, :unavailable}
    end
  end

  # ── transaction internals ────────────────────────────────────────────

  defp write!(backend, key, head, rows, request, result) do
    hook(backend, :before_write, key)
    Process.put({__MODULE__, :wrote}, request)
    Enum.each(rows, &insert_record(backend, &1))

    updated =
      query(
        backend,
        "UPDATE #{table(backend, "elzoo_log_heads")} SET revision = $2 WHERE stream = $1 AND revision = $3",
        [key, request.target, head.revision]
      )

    if updated.num_rows != 1 do
      {:indeterminate, info} = Store.unknown(request, :malformed_reply)
      backend.repo.rollback({:indeterminate, Map.put(info, :records, request.records)})
    end

    hook(backend, :after_write, key)
    result
  end

  defp unwrap({:ok, result}), do: result
  defp unwrap({:error, {:refuse, result}}), do: result
  defp unwrap({:error, {:indeterminate, info}}), do: {:indeterminate, info}
  defp unwrap({:error, {:schema, detail}}), do: {:error, {:schema, detail}}
  defp unwrap({:error, error}), do: failure(error)

  # A failure after the first write statement is an unknown outcome; before it
  # nothing was written: only a PostgreSQL lock error is :contended. Connection,
  # pool, checkout and unrelated-query failures remain :unavailable.
  defp failure(error) do
    case Process.get({__MODULE__, :wrote}) do
      %{} = request ->
        {:indeterminate, info} = Store.unknown(request, :unavailable)
        {:indeterminate, Map.put(info, :records, request.records)}

      _ ->
        if contention?(error), do: {:error, :contended}, else: {:error, :unavailable}
    end
  end

  # A malformed reply thrown inside the transaction reaches these wrappers after
  # the Repo's rollback: before the first write statement nothing was written, so
  # it is a clean error; after it the outcome is unknown, exactly as any failure
  # past the write marker.
  defp malformed_failure do
    if match?(%{}, Process.get({__MODULE__, :wrote})),
      do: failure(:malformed),
      else: {:error, :malformed}
  end

  defp contention?(%Postgrex.Error{postgres: %{code: :lock_not_available}}), do: true
  defp contention?({:shutdown, reason}), do: contention?(reason)
  defp contention?({:error, reason}), do: contention?(reason)
  defp contention?(_), do: false

  defp check_shape!(backend) do
    case shape(backend) do
      :ok -> :ok
      {:schema, detail} -> backend.repo.rollback({:schema, detail})
    end
  end

  defp insert_head(backend, key) do
    hook(backend, :before_insert_head, key)

    query(
      backend,
      "INSERT INTO #{table(backend, "elzoo_log_heads")} (stream, revision) VALUES ($1, 0) ON CONFLICT DO NOTHING",
      [key]
    )
  end

  defp lock_head(backend, key, lock) do
    case head_rows(backend, key, lock) do
      [row] -> locked_head(row)
      _ -> throw(:malformed)
    end
  end

  # Keep the driver transaction budget strictly larger than the database lock
  # deadline. PostgreSQL then reports lock contention as 55P03 before a client
  # duration expiry can collapse it into an ambiguous disconnect.
  defp transaction_timeout(backend), do: backend.timeout + @transaction_timeout_grace

  defp lock_timeout!(backend) do
    query(backend, "SELECT set_config('lock_timeout', $1, true)", ["#{backend.timeout}ms"])
  end

  defp fetch_head(backend, key) do
    case head_rows(backend, key, "") do
      [] -> %{revision: 0, low_water: 0}
      [row] -> head(row)
    end
  end

  defp head_rows(backend, key, lock),
    do:
      query(
        backend,
        "SELECT revision, low_water FROM #{table(backend, "elzoo_log_heads")} WHERE stream = $1 #{lock}",
        [key]
      ).rows

  defp head([revision, low_water]) do
    if not Elzoo.DurableLog.Codec.uint?(revision) or not Elzoo.DurableLog.Codec.uint?(low_water) or
         low_water > revision,
       do: throw(:malformed)

    %{revision: revision, low_water: low_water}
  end

  defp clock(backend) do
    case query(backend, Clock.postgres_sql()).rows do
      [[now]] when is_integer(now) and now >= 0 -> now
      _ -> throw(:malformed)
    end
  end

  defp latest(backend, key, head) do
    rows =
      query(
        backend,
        "SELECT #{@record_fields} FROM #{table(backend, "elzoo_log_records")} WHERE stream = $1 AND sequence > $2 AND sequence <= $3 AND kind = ANY($4) ORDER BY sequence DESC LIMIT 1",
        [key, head.low_water, head.revision, Record.kind_names()]
      ).rows

    case rows do
      [] ->
        nil

      [[stream, seq, kind, version, payload, nonce, digest]] ->
        %Log.Record{
          stream: stream,
          sequence: seq,
          kind: kind,
          schema_version: version,
          payload: payload,
          nonce: nonce,
          digest: digest
        }
    end
  end

  defp insert_record(backend, r),
    do:
      query(
        backend,
        "INSERT INTO #{table(backend, "elzoo_log_records")} (#{@record_fields}) VALUES ($1,$2,$3,$4,$5,$6,$7)",
        [r.stream, r.sequence, r.kind, r.schema_version, r.payload, r.nonce, r.digest]
      )

  defp hook(%{hook: nil}, _, _), do: :ok
  defp hook(backend, phase, key), do: backend.hook.(phase, %{key: key, repo: backend.repo})

  defp table(backend, name),
    do: Postgres.identifier(backend.prefix) <> "." <> Postgres.identifier(name)

  defp query(backend, sql, params \\ []), do: SQL.query!(backend.repo, sql, params, log: false)
  # False when the Repo is not running: the next statement then reports :unavailable.
  defp caller_transaction?(backend) do
    backend.repo.in_transaction?() == true
  rescue
    _ -> false
  end
end
