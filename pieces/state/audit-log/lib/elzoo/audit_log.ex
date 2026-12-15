# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AuditLog do
  @moduledoc """
  Attributable audit log for records appended through the ready `integration/sql` Store.

  `bind/2` validates a caller-supplied session attribution (`actor`, `action`, `reason`) and
  returns a Store tuple that carries it into the Store's own transaction, where Carbonite and
  the trigger installed by `Elzoo.AuditLog.Migration` record one audit transaction per committed
  change of `elzoo_log_records`. A missing or malformed attribution is refused here, before any
  I/O. Once the migration is installed, the database refuses any `elzoo_log_records` change
  that is not covered by a binding.

  The Repo must be started with `DBConnection.ConnectionPool` (Ecto's default pool);
  `AuditLog.Store` sets `elzoo_audit.attribution` transaction-locally (`SET LOCAL`) inside
  `Elzoo.DurableLog.Postgres`'s write transaction via `:before_write`. Other pools
  (`Ecto.Adapters.SQL.Sandbox`, `DBConnection.Ownership`) are refused by `bind/2`.

  `read/3` returns audit transactions with their changes as plain maps; `read_transaction/4`
  paginates a single large transaction's changes in change-ID order.
  """
  alias Ecto.Adapters.SQL
  alias Elzoo.AuditLog.{Attribution, Definitions, Store}

  @identifier ~r/\A[a-z_][a-z0-9_]{0,62}\z/
  # PostgreSQL reserved (R) and type_func_name (T) keywords cannot be used as
  # unquoted schema identifiers in `SELECT ... FROM <prefix>.table` or DDL.
  @reserved_identifiers MapSet.new([
                          "all",
                          "analyse",
                          "analyze",
                          "and",
                          "any",
                          "array",
                          "as",
                          "asc",
                          "asymmetric",
                          "authorization",
                          "binary",
                          "both",
                          "case",
                          "cast",
                          "check",
                          "collate",
                          "collation",
                          "column",
                          "concurrently",
                          "constraint",
                          "create",
                          "cross",
                          "current_catalog",
                          "current_date",
                          "current_role",
                          "current_schema",
                          "current_time",
                          "current_timestamp",
                          "current_user",
                          "default",
                          "deferrable",
                          "desc",
                          "distinct",
                          "do",
                          "else",
                          "end",
                          "except",
                          "false",
                          "fetch",
                          "for",
                          "foreign",
                          "freeze",
                          "from",
                          "full",
                          "grant",
                          "group",
                          "having",
                          "ilike",
                          "in",
                          "initially",
                          "inner",
                          "intersect",
                          "into",
                          "is",
                          "isnull",
                          "join",
                          "lateral",
                          "leading",
                          "left",
                          "like",
                          "limit",
                          "localtime",
                          "localtimestamp",
                          "natural",
                          "not",
                          "notnull",
                          "null",
                          "offset",
                          "on",
                          "only",
                          "or",
                          "order",
                          "outer",
                          "overlaps",
                          "placing",
                          "primary",
                          "references",
                          "returning",
                          "right",
                          "select",
                          "session_user",
                          "similar",
                          "some",
                          "symmetric",
                          "system_user",
                          "table",
                          "tablesample",
                          "then",
                          "to",
                          "trailing",
                          "true",
                          "union",
                          "unique",
                          "user",
                          "using",
                          "variadic",
                          "verbose",
                          "when",
                          "where",
                          "window",
                          "with"
                        ])

  @spec bind(Elzoo.DurableLog.Store.store(), map()) ::
          {:ok, Elzoo.DurableLog.Store.store()}
          | {:error, {:attribution, atom()} | {:store, :unsupported | :unsupported_pool}}
  def bind(store, attribution) do
    with {:ok, opts} <- inner_options(store),
         {:ok, attribution} <- Attribution.validate(attribution),
         :ok <- pool(opts.repo) do
      {:ok,
       {Store,
        %{
          inner: store,
          repo: opts.repo,
          prefix: Map.get(opts, :prefix, "public"),
          fold: opts.fold,
          limits: opts.limits,
          attribution: attribution
        }}}
    end
  end

  defp inner_options({Elzoo.DurableLog.Postgres, opts}) when is_map(opts) do
    if is_atom(Map.get(opts, :repo)) and Map.has_key?(opts, :fold) and Map.has_key?(opts, :limits),
      do: {:ok, opts},
      else: {:error, {:store, :unsupported}}
  end

  defp inner_options(_), do: {:error, {:store, :unsupported}}

  # Local lookup of the running Repo's adapter metadata; no database I/O.
  defp pool(repo) do
    if Keyword.get(Ecto.Adapter.lookup_meta(repo).opts, :pool) == DBConnection.ConnectionPool,
      do: :ok,
      else: {:error, {:store, :unsupported_pool}}
  rescue
    _ -> {:error, {:store, :unsupported_pool}}
  end

  @default_max_changes 10_000

  @doc """
  Audit transactions, oldest first. `repo` must connect as the audit owner or as a reader role
  granted `USAGE` on the audit schema and `SELECT` on its `transactions` and `changes` tables;
  the application role has no audit-schema privilege by design and gets
  `{:error, :insufficient_privilege}`. Options: `stream` (only changes of that stream),
  `limit` (1..1000, default 100), `after` (transaction ID cursor, default 0), `max_changes`
  (1..10000, default 10000; caps total change rows fetched in one call, trimming to complete
  transaction boundaries or returning `{:error, {:page_too_large, transaction_id}}` if the
  leading transaction exceeds `max_changes`, in which case callers paginate that transaction
  via `read_transaction/4` and resume `read/3` with `after: transaction_id`).
  """
  def read(repo, carbonite_prefix, opts \\ [])

  def read(repo, carbonite_prefix, opts) when is_list(opts) do
    with :ok <- if(Keyword.keyword?(opts), do: :ok, else: {:error, :invalid_option}),
         :ok <- identifier(carbonite_prefix),
         {:ok, limit} <- bounded(Keyword.get(opts, :limit, 100), 1, 1000),
         {:ok, max_changes} <-
           bounded(Keyword.get(opts, :max_changes, @default_max_changes), 1, @default_max_changes),
         {:ok, cursor} <- bounded(Keyword.get(opts, :after, 0), 0, 9_223_372_036_854_775_807),
         {:ok, stream} <- stream(Keyword.get(opts, :stream)) do
      rows =
        SQL.query!(
          repo,
          read_sql(carbonite_prefix, stream),
          read_params(cursor, stream, limit, max_changes + 1),
          log: false
        ).rows

      with {:ok, bounded_rows} <- bound_change_rows(rows, max_changes) do
        {:ok,
         bounded_rows
         |> Enum.chunk_by(&hd/1)
         |> Enum.map(fn [[id, xact, at, meta | _] | _] = changes ->
           %{
             transaction_id: id,
             xact_id: xact,
             inserted_at: at,
             actor: meta["actor"],
             action: meta["action"],
             reason: meta["reason"],
             # Carbonite stores primary-key values in sorted column order: sequence, stream.
             changes:
               for [_, _, _, _, op, table_prefix, table, [seq, s], data] <- changes do
                 %{
                   op: op,
                   table: {table_prefix, table},
                   stream: s,
                   sequence: String.to_integer(seq),
                   data: data
                 }
               end
           }
         end)}
      end
    end
  rescue
    error in Postgrex.Error ->
      privilege_or_unavailable(error)

    _ in DBConnection.ConnectionError ->
      {:error, :unavailable}

    e in [RuntimeError, ArgumentError] ->
      if repo_unavailable_error?(repo, e, __STACKTRACE__),
        do: {:error, :unavailable},
        else: reraise(e, __STACKTRACE__)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def read(_repo, _carbonite_prefix, _opts), do: {:error, :invalid_option}

  @doc """
  Bounded change-ID pagination for a single audit transaction (for example a historical
  retention transaction reported by `read/3` as `{:error, {:page_too_large, transaction_id}}`).

  Options: `stream` (only changes of that stream), `limit` (1..10000, default 10000), and
  `after_change_id` (change ID cursor, default 0). Returns `{:ok, :not_found}` when no matching
  transaction exists, or `{:ok, %{transaction_id, xact_id, inserted_at, actor, action, reason,
  changes, next_change_id}}` where `next_change_id` is `nil` once the last change page for that
  transaction has been read (callers then resume `read/3` with `after: transaction_id`).
  """
  def read_transaction(repo, carbonite_prefix, transaction_id, opts \\ [])

  def read_transaction(repo, carbonite_prefix, transaction_id, opts) when is_list(opts) do
    with :ok <- if(Keyword.keyword?(opts), do: :ok, else: {:error, :invalid_option}),
         :ok <- identifier(carbonite_prefix),
         {:ok, tx_id} <- bounded(transaction_id, 1, 9_223_372_036_854_775_807),
         {:ok, limit} <-
           bounded(Keyword.get(opts, :limit, @default_max_changes), 1, @default_max_changes),
         {:ok, after_change_id} <-
           bounded(Keyword.get(opts, :after_change_id, 0), 0, 9_223_372_036_854_775_807),
         {:ok, stream} <- stream(Keyword.get(opts, :stream)) do
      case SQL.query!(
             repo,
             "SELECT t.id, t.xact_id::text, t.inserted_at, t.meta FROM #{carbonite_prefix}.transactions t WHERE t.id = $1",
             [tx_id],
             log: false
           ).rows do
        [] ->
          {:ok, :not_found}

        [[id, xact, at, meta]] ->
          rows =
            SQL.query!(
              repo,
              read_transaction_sql(carbonite_prefix, stream),
              read_transaction_params(tx_id, after_change_id, stream, limit + 1),
              log: false
            ).rows

          has_more = length(rows) > limit
          page_rows = Enum.take(rows, limit)
          next_change_id = if has_more, do: hd(List.last(page_rows)), else: nil

          {:ok,
           %{
             transaction_id: id,
             xact_id: xact,
             inserted_at: at,
             actor: meta["actor"],
             action: meta["action"],
             reason: meta["reason"],
             changes:
               for [change_id, op, table_prefix, table, [seq, s], data] <- page_rows do
                 %{
                   change_id: change_id,
                   op: op,
                   table: {table_prefix, table},
                   stream: s,
                   sequence: String.to_integer(seq),
                   data: data
                 }
               end,
             next_change_id: next_change_id
           }}
      end
    end
  rescue
    error in Postgrex.Error ->
      privilege_or_unavailable(error)

    _ in DBConnection.ConnectionError ->
      {:error, :unavailable}

    e in [RuntimeError, ArgumentError] ->
      if repo_unavailable_error?(repo, e, __STACKTRACE__),
        do: {:error, :unavailable},
        else: reraise(e, __STACKTRACE__)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def read_transaction(_repo, _carbonite_prefix, _transaction_id, _opts),
    do: {:error, :invalid_option}

  defp bound_change_rows(rows, max_changes) when length(rows) <= max_changes, do: {:ok, rows}

  defp bound_change_rows(rows, _max_changes) do
    overflow_tx = hd(List.last(rows))

    case Enum.take_while(rows, fn row -> hd(row) != overflow_tx end) do
      [] -> {:error, {:page_too_large, overflow_tx}}
      complete -> {:ok, complete}
    end
  end

  @columns "t.id, t.xact_id::text, t.inserted_at, t.meta, c.op, c.table_prefix, c.table_name, c.table_pk, c.data"

  # Without a stream, the page is the next `limit` transactions after the cursor, capped to
  # `max_changes + 1` rows so a single call cannot pull an unbounded change set into memory.
  defp read_sql(carbonite, nil) do
    """
    SELECT #{@columns}
    FROM #{carbonite}.transactions t
    JOIN #{carbonite}.changes c ON c.transaction_id = t.id
    WHERE t.id IN (
      SELECT t2.id FROM #{carbonite}.transactions t2 WHERE t2.id > $1 ORDER BY t2.id LIMIT $2)
    ORDER BY t.id, c.id
    LIMIT $3
    """
  end

  # With a stream, the page's transactions come from the stream's changes after the cursor,
  # read in transaction order through the elzoo_audit_changes_stream index, and only changes of
  # that stream are returned. The expression (table_pk[2])::text is the index's expression. The
  # outer read is bounded by the cursor, by the page's last transaction (an InitPlan value,
  # usable as an index bound by any join), and by `max_changes + 1`.
  defp read_sql(carbonite, _stream) do
    """
    WITH page AS MATERIALIZED (
      SELECT DISTINCT c2.transaction_id AS id FROM #{carbonite}.changes c2
      WHERE (c2.table_pk[2])::text = $2 AND c2.transaction_id > $1
      ORDER BY c2.transaction_id LIMIT $3)
    SELECT #{@columns}
    FROM page
    JOIN #{carbonite}.transactions t ON t.id = page.id
    JOIN #{carbonite}.changes c
      ON c.transaction_id = t.id AND (c.table_pk[2])::text = $2
     AND c.transaction_id > $1 AND c.transaction_id <= (SELECT max(id) FROM page)
    ORDER BY t.id, c.id
    LIMIT $4
    """
  end

  defp read_params(cursor, nil, limit, row_limit), do: [cursor, limit, row_limit]
  defp read_params(cursor, stream, limit, row_limit), do: [cursor, stream, limit, row_limit]

  defp read_transaction_sql(carbonite, nil) do
    """
    SELECT c.id, c.op, c.table_prefix, c.table_name, c.table_pk, c.data
    FROM #{carbonite}.changes c
    WHERE c.transaction_id = $1 AND c.id > $2
    ORDER BY c.id
    LIMIT $3
    """
  end

  defp read_transaction_sql(carbonite, _stream) do
    """
    SELECT c.id, c.op, c.table_prefix, c.table_name, c.table_pk, c.data
    FROM #{carbonite}.changes c
    WHERE c.transaction_id = $1 AND c.id > $2 AND (c.table_pk[2])::text = $3
    ORDER BY c.id
    LIMIT $4
    """
  end

  defp read_transaction_params(tx_id, after_change_id, nil, row_limit),
    do: [tx_id, after_change_id, row_limit]

  defp read_transaction_params(tx_id, after_change_id, stream, row_limit),
    do: [tx_id, after_change_id, stream, row_limit]

  @doc false
  def privilege_or_unavailable(%Postgrex.Error{postgres: %{code: :insufficient_privilege}}),
    do: {:error, :insufficient_privilege}

  def privilege_or_unavailable(_), do: {:error, :unavailable}

  @doc """
  Checks, read-only, that the migration of this version is installed for `store_prefix` and
  `carbonite_prefix`, bound to one audit owner that the calling role cannot act as. The same as
  `verify/4` with `probe: false`. Call it at startup through the Repo the Store writes through
  (README Needs): `bind/2` performs no I/O, so a binding over a schema without the migration
  records nothing.

  It reads the catalog and calls one read-only function, in a transaction (a savepoint when the
  caller is in one) that starts with `SET LOCAL search_path = pg_catalog, pg_temp` and is always
  rolled back: it writes no row, creates no object and leaves no setting changed, and it runs on
  a replica and inside a read-only transaction. It checks:

  - **the triggers on `elzoo_log_records`**: exactly the two non-internal triggers that `up/1`
    creates, each calling exactly the Piece's function (`elzoo_attribute()`, `capture_changes()`
    of `carbonite_prefix`), with `tgtype` 31 and 29, no `WHEN` condition and no column list,
    enabled (`O`);
  - **the audited table**: a plain table with no inheriting child and no rule;
  - **the functions**: `elzoo_attribute()`, `capture_changes()` and `elzoo_capture_on(text)` are
    `SECURITY DEFINER` with exactly one setting, `search_path` `pg_catalog, pg_temp` (stored with
    or without identifier quoting), and the bodies of those three and of
    `jsonb_redact_keys(jsonb, character varying[])` and `set_transaction_id()` equal, byte for
    byte, the bodies this version installs (`Elzoo.AuditLog.Definitions`);
  - **the audit tables** `transactions`, `changes` and `triggers`: plain tables with no rule, no
    row security and no policy, and their only non-internal trigger Carbonite's
    `set_transaction_id_trigger` on `transactions` (`tgtype` 7, calling `set_transaction_id()`,
    enabled, no `WHEN`, no column list);
  - **ownership**: one role, not a superuser, owns the audit schema and every object in it (its
    tables, sequences, views, functions, types, enums and domains, and any other owned kind), and
    the calling role is not a member of it;
  - **the calling role's privileges**: in the audit schema only `USAGE` and `EXECUTE` on
    `elzoo_capture_on(text)` (no `CREATE`, no table or sequence privilege, no other `EXECUTE`); on
    `elzoo_log_records` no `TRIGGER` or `TRUNCATE`, and no membership in its owner; no `CREATE`
    on `store_prefix`;
  - **the stream index** of `read/3` (ELZ-489);
  - **the capture configuration**, last: `<carbonite_prefix>.elzoo_capture_on(store_prefix)` returns true.

  Returns `:ok`, `{:error, :not_installed}` (a trigger, the audited table, an inheriting child, a
  rule, a missing trigger function, or Carbonite's transaction trigger), `{:error,
  :trigger_disabled}`, `{:error, :not_secured}` (every other rule), `{:error,
  :stream_index_missing}` or `{:error, :unavailable}` (a connection failure), or `{:error,
  :invalid_prefix}`. What it cannot see is in the README "Boundary and limits".
  """
  def verify(repo, store_prefix, carbonite_prefix),
    do: verify(repo, store_prefix, carbonite_prefix, [])

  @doc """
  `verify/3`, and with `probe: true` also the refusal probe: as the calling role, one transaction
  that is always rolled back shows the refusal by its effect. An unbound insert must be refused; a
  covered insert (the attribution `bind/2` writes, for exactly that record) must commit and be in
  the table itself; then, without the attribution, an `UPDATE` of each of the seven columns and a
  `DELETE` must each be refused. A refusal counts only as the Piece's (`42501`, `elzoo audit:`) or
  Carbonite's (`23503` or `P0002`, `(carbonite)`); any other error, a lock or statement timeout,
  a read-only server and an `UPDATE` or `DELETE` that reaches no row are `{:error, :unavailable}`,
  and a step that succeeds where it must fail is `{:error, :not_secured}`. The probe needs
  `INSERT`, `UPDATE` and `DELETE` on `elzoo_log_records`, runs on the primary, and raises
  `ArgumentError` inside a caller's transaction. Costs and limits are in the README.
  """
  def verify(repo, store_prefix, carbonite_prefix, opts) when is_list(opts) do
    with :ok <- if(Keyword.keyword?(opts), do: :ok, else: {:error, :invalid_option}),
         probe = Keyword.get(opts, :probe, false),
         # Test-only (`@doc false` option): `catalog: false` skips the catalog rules so that the probe
         # alone is seen. It is accepted only together with `probe: true`, never as a verdict alone.
         catalog = Keyword.get(opts, :catalog, true),
         :ok <- identifier(store_prefix),
         :ok <- identifier(carbonite_prefix),
         :ok <- if(probe in [true, false], do: :ok, else: {:error, :invalid_option}),
         :ok <-
           if(catalog == true or (catalog == false and probe == true),
             do: :ok,
             else: {:error, :invalid_option}
           ),
         {:ok, in_tx} <- repo_in_transaction?(repo) do
      if probe and in_tx,
        do: raise(ArgumentError, "verify/4 with probe: true must not run in a caller's transaction")

      result =
        if catalog,
          do: read_only(repo, fn -> catalog(repo, store_prefix, carbonite_prefix) end),
          else: :ok

      if result == :ok and probe, do: probe(repo, store_prefix, carbonite_prefix), else: result
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :unavailable}

    e in [RuntimeError, ArgumentError] ->
      if repo_unavailable_error?(repo, e, __STACKTRACE__),
        do: {:error, :unavailable},
        else: reraise(e, __STACKTRACE__)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def verify(_repo, _store_prefix, _carbonite_prefix, _opts), do: {:error, :invalid_option}

  defp repo_in_transaction?(repo) do
    {:ok, repo.in_transaction?()}
  rescue
    e in [RuntimeError, ArgumentError] ->
      if repo_unavailable_error?(repo, e, __STACKTRACE__),
        do: {:error, :unavailable},
        else: reraise(e, __STACKTRACE__)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc false
  def repo_unavailable_error?(repo, error, stacktrace) do
    ecto_repo?(repo) and registry_lookup_error?(error, stacktrace)
  end

  defp ecto_repo?(repo) when is_atom(repo) and repo not in [nil, true, false] do
    Code.ensure_loaded?(repo) and
      function_exported?(repo, :__adapter__, 0) and
      Ecto.Repo in List.flatten(Keyword.get_values(repo.module_info(:attributes), :behaviour))
  end

  defp ecto_repo?(_), do: false

  defp registry_lookup_error?(
         %RuntimeError{message: "could not lookup Ecto repo " <> _},
         [{Ecto.Repo.Registry, :lookup, 1, _} | _]
       ),
       do: true

  defp registry_lookup_error?(%ArgumentError{}, [{Ecto.Repo.Registry, :lookup, _, _} | _]),
    do: true

  defp registry_lookup_error?(
         %ArgumentError{},
         [{:ets, :lookup_element, [Ecto.Repo.Registry | _], _} | _]
       ),
       do: true

  defp registry_lookup_error?(_, _), do: false

  # Every statement runs in one transaction (a savepoint inside a caller's transaction) whose
  # first statement pins name resolution, and which is always rolled back.
  defp read_only(repo, fun) do
    if repo.in_transaction?() do
      SQL.query!(repo, "SAVEPOINT elzoo_audit_verify", [], log: false)

      try do
        SQL.query!(repo, "SET LOCAL search_path = pg_catalog, pg_temp", [], log: false)
        fun.()
      after
        SQL.query!(repo, "ROLLBACK TO SAVEPOINT elzoo_audit_verify", [], log: false)
        SQL.query!(repo, "RELEASE SAVEPOINT elzoo_audit_verify", [], log: false)
      end
    else
      {:error, {__MODULE__, result}} =
        repo.transaction(fn ->
          SQL.query!(repo, "SET LOCAL search_path = pg_catalog, pg_temp", [], log: false)
          repo.rollback({__MODULE__, fun.()})
        end)

      result
    end
  end

  # `SET search_path = pg_catalog, pg_temp` is stored in `pg_proc.proconfig` as text written by
  # the session that ran it: unquoted, or with each identifier quoted when quote_all_identifiers
  # was on there. Both name the same two schemas in the same order (a quoted lower-case name is
  # the same identifier), so exactly these two texts are accepted and any other is not secured.
  @search_paths ["search_path=pg_catalog, pg_temp", ~s(search_path="pg_catalog", "pg_temp")]

  defp catalog(repo, store, carbonite) do
    rows = fn sql, params -> SQL.query!(repo, sql, params, log: false).rows end

    table =
      rows.(
        """
        SELECT c.relkind::text, c.relowner,
               EXISTS (SELECT 1 FROM pg_inherits i WHERE i.inhparent = c.oid),
               EXISTS (SELECT 1 FROM pg_rewrite r WHERE r.ev_class = c.oid),
               pg_has_role(current_user, c.relowner, 'MEMBER'),
               has_table_privilege(current_user, c.oid, 'TRIGGER'),
               has_table_privilege(current_user, c.oid, 'TRUNCATE')
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = $1 AND c.relname = 'elzoo_log_records'
        """,
        [store]
      )

    triggers = rows.(trigger_sql("n.nspname = $1 AND c.relname = 'elzoo_log_records'"), [store])
    audit_triggers = rows.(trigger_sql("n.nspname = $1"), [carbonite])

    functions =
      rows.(
        """
        SELECT p.proname,
               ARRAY(SELECT ty_ns.nspname::text
                     FROM unnest(p.proargtypes::oid[]) WITH ORDINALITY u(o, i)
                     JOIN pg_type ty ON ty.oid = u.o
                     JOIN pg_namespace ty_ns ON ty_ns.oid = ty.typnamespace
                     ORDER BY u.i),
               ARRAY(SELECT ty.typname::text
                     FROM unnest(p.proargtypes::oid[]) WITH ORDINALITY u(o, i)
                     JOIN pg_type ty ON ty.oid = u.o
                     ORDER BY u.i),
               p.prosecdef, coalesce(p.proconfig, '{}'), p.prosrc, p.proowner,
               l.lanname::text, p.prokind::text, p.proretset,
               ret_ns.nspname::text, ret_ty.typname::text,
               has_function_privilege(current_user, p.oid, 'EXECUTE')
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        JOIN pg_language l ON l.oid = p.prolang
        JOIN pg_type ret_ty ON ret_ty.oid = p.prorettype
        JOIN pg_namespace ret_ns ON ret_ns.oid = ret_ty.typnamespace
        WHERE n.nspname = $1
        """,
        [carbonite]
      )

    schema =
      rows.(
        """
        SELECT n.nspowner, has_schema_privilege(current_user, n.oid, 'CREATE')
        FROM pg_namespace n WHERE n.nspname = $1
        """,
        [carbonite]
      )

    store_schema =
      rows.(
        """
        SELECT n.nspowner,
               pg_has_role(current_user, n.nspowner, 'MEMBER'),
               has_schema_privilege(current_user, n.oid, 'CREATE')
        FROM pg_namespace n WHERE n.nspname = $1
        """,
        [store]
      )

    relations =
      rows.(
        """
        SELECT c.relname, c.relkind::text, c.relowner, c.relrowsecurity, c.relforcerowsecurity,
               EXISTS (SELECT 1 FROM pg_policy pol WHERE pol.polrelid = c.oid),
               EXISTS (SELECT 1 FROM pg_rewrite r WHERE r.ev_class = c.oid),
               CASE WHEN c.relkind = 'S'
                    THEN has_sequence_privilege(current_user, c.oid, 'USAGE, SELECT, UPDATE')
                    ELSE has_table_privilege(current_user, c.oid,
                           'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER, MAINTAIN')
                      OR has_any_column_privilege(current_user, c.oid,
                           'SELECT, INSERT, UPDATE, REFERENCES')
               END
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = $1 AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
        """,
        [carbonite]
      )

    # Every owned object of the audit schema, of every kind: relations (tables, sequences, views,
    # indexes), functions, types (the enums, domains, row and array types), operators, operator
    # classes and families, collations, conversions, text search objects and statistics.
    object_owners =
      rows.(
        """
        SELECT DISTINCT owned.o FROM pg_namespace n, LATERAL (
          SELECT relowner FROM pg_class WHERE relnamespace = n.oid
          UNION ALL SELECT proowner FROM pg_proc WHERE pronamespace = n.oid
          UNION ALL SELECT typowner FROM pg_type WHERE typnamespace = n.oid
          UNION ALL SELECT oprowner FROM pg_operator WHERE oprnamespace = n.oid
          UNION ALL SELECT opcowner FROM pg_opclass WHERE opcnamespace = n.oid
          UNION ALL SELECT opfowner FROM pg_opfamily WHERE opfnamespace = n.oid
          UNION ALL SELECT collowner FROM pg_collation WHERE collnamespace = n.oid
          UNION ALL SELECT conowner FROM pg_conversion WHERE connamespace = n.oid
          UNION ALL SELECT dictowner FROM pg_ts_dict WHERE dictnamespace = n.oid
          UNION ALL SELECT cfgowner FROM pg_ts_config WHERE cfgnamespace = n.oid
          UNION ALL SELECT stxowner FROM pg_statistic_ext WHERE stxnamespace = n.oid
        ) AS owned(o)
        WHERE n.nspname = $1
        """,
        [carbonite]
      )

    owners = Enum.uniq(Enum.map(schema, &hd/1) ++ Enum.map(object_owners, &hd/1))

    owner_facts =
      case owners do
        [owner] ->
          rows.(
            "SELECT r.rolsuper, pg_has_role(current_user, r.oid, 'MEMBER') FROM pg_roles r WHERE r.oid = $1",
            [owner]
          )

        _ ->
          []
      end

    facts = %{
      store: store,
      carbonite: carbonite,
      table: table,
      triggers: triggers,
      audit_triggers: audit_triggers,
      functions: functions,
      schema: schema,
      store_schema: store_schema,
      relations: relations,
      owners: owners,
      owner_facts: owner_facts
    }

    with :ok <- installed(facts),
         :ok <- enabled(facts),
         :ok <- secured(facts),
         :ok <- stream_index(repo, carbonite) do
      capture_on(repo, store, carbonite)
    end
  end

  defp trigger_sql(where) do
    """
    SELECT c.relname, t.tgname, t.tgtype::int, t.tgenabled::text, t.tgqual IS NULL,
           cardinality(t.tgattr::int2[]), fn.nspname, p.proname, cardinality(p.proargtypes::oid[]),
           t.tgdeferrable, t.tginitdeferred
    FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_proc p ON p.oid = t.tgfoid JOIN pg_namespace fn ON fn.oid = p.pronamespace
    WHERE #{where} AND NOT t.tgisinternal
    """
  end

  @prefix_identity_triggers %{
    "elzoo_log_prefix_identity_truncate" => {32, "elzoo_log_bump_prefix_identity"},
    "elzoo_log_prefix_identity_delete" => {8, "elzoo_log_bump_stream_prefix_identity_delete"},
    "elzoo_log_prefix_identity_update" => {16, "elzoo_log_bump_stream_prefix_identity_update"}
  }

  # :not_installed: the write path is not the one `up/1` creates.
  defp installed(f) do
    capture_trigger = "capture_changes_into_#{f.carbonite}_trigger"

    expected_audit = %{
      "elzoo_audit_attribution" => {31, "elzoo_attribute", f.carbonite},
      capture_trigger => {29, "capture_changes", f.carbonite}
    }

    expected_prefix =
      Map.new(@prefix_identity_triggers, fn {name, {type, fun}} -> {name, {type, fun, f.store}} end)

    trigger_names = Enum.map(f.triggers, &Enum.at(&1, 1))
    has_prefix? = Enum.any?(trigger_names, &Map.has_key?(expected_prefix, &1))

    expected =
      if has_prefix?, do: Map.merge(expected_audit, expected_prefix), else: expected_audit

    shaped =
      length(f.triggers) == map_size(expected) and
        Enum.all?(f.triggers, fn [_, name, type, _, no_qual, attrs, ns, fun, nargs, _, _] ->
          case expected[name] do
            {^type, ^fun, ^ns} -> no_qual and attrs == 0 and nargs == 0
            _ -> false
          end
        end) and Enum.uniq_by(f.triggers, &Enum.at(&1, 1)) == f.triggers

    names =
      for [name, arg_ns, arg_types | _] <- f.functions,
          do: {name, Enum.zip(arg_ns, arg_types)}

    plain_table = match?([["r", _, false, false | _]], f.table)

    cond do
      not plain_table ->
        {:error, :not_installed}

      not shaped ->
        {:error, :not_installed}

      {"elzoo_attribute", []} not in names or {"capture_changes", []} not in names ->
        {:error, :not_installed}

      not transaction_trigger?(f) ->
        {:error, :not_installed}

      true ->
        :ok
    end
  end

  defp transaction_trigger?(f) do
    Enum.any?(f.audit_triggers, fn
      [
        "transactions",
        "set_transaction_id_trigger",
        7,
        _,
        true,
        0,
        ns,
        "set_transaction_id",
        0,
        _,
        _
      ] ->
        ns == f.carbonite

      _ ->
        false
    end)
  end

  defp enabled(f) do
    if Enum.all?(f.triggers, fn row -> Enum.at(row, 3) == "O" end) and
         Enum.all?(f.audit_triggers, fn row -> Enum.at(row, 3) == "O" end),
       do: :ok,
       else: {:error, :trigger_disabled}
  end

  # :not_secured: every other rule.
  defp secured(f) do
    keyed =
      for [name, arg_ns, arg_types | rest] <- f.functions,
          do: {{name, Enum.zip(arg_ns, arg_types)}, rest}

    by_name = Map.new(keyed)
    [[_, _, _, _, member_of_table_owner, trigger_privilege, truncate_privilege]] = f.table

    checks = [
      # no duplicate {name, qualified_arg_types} keys in the catalog projection
      map_size(by_name) == length(keyed),
      # triggers must be non-deferrable so SET CONSTRAINTS ALL DEFERRED cannot defer capture
      Enum.all?(f.triggers ++ f.audit_triggers, fn row ->
        Enum.at(row, 9) == false and Enum.at(row, 10) == false
      end),
      # the five functions: exact signature, language, return type, security/search_path, and body
      Enum.all?(Definitions.function_specs(), fn {name, args, definer?, lang, {ret_ns, ret_ty}} ->
        case by_name[{name, args}] do
          [secdef, config, body, _owner, ^lang, "f", false, ^ret_ns, ^ret_ty, _exec] ->
            body == Definitions.body(name, f.carbonite) and
              if definer? do
                secdef == true and match?([cfg] when cfg in @search_paths, config)
              else
                secdef == false and
                  (config == [] or match?([cfg] when cfg in @search_paths, config))
              end

          _ ->
            false
        end
      end),
      # the audit tables: plain, no rule, no row security, no policy
      Enum.all?(~w(transactions changes triggers), fn name ->
        Enum.any?(f.relations, &match?([^name, "r", _, false, false, false, false, _], &1))
      end),
      # the only non-internal audit trigger is Carbonite's transaction trigger
      length(f.audit_triggers) == 1,
      # one owner, not a superuser, that the calling role is not a member of
      match?([_], f.owners) and f.owner_facts == [[false, false]],
      # the calling role's audit-schema privileges are USAGE and EXECUTE on elzoo_capture_on(pg_catalog.text)
      match?([[_, false]], f.schema),
      Enum.all?(f.relations, fn row -> List.last(row) == false end),
      Enum.all?(keyed, fn {{name, args}, rest} ->
        List.last(rest) == false or {name, args} == {"elzoo_capture_on", [{"pg_catalog", "text"}]}
      end),
      # the Store schema: calling role is neither a member of its owner nor granted CREATE
      match?([[_, false, false]], f.store_schema),
      # the Store table: not the calling role's, no TRIGGER, no TRUNCATE
      not member_of_table_owner and not trigger_privilege and not truncate_privilege
    ]

    if Enum.all?(checks), do: :ok, else: {:error, :not_secured}
  end

  defp stream_index(repo, carbonite) do
    case Elzoo.AuditLog.Migration.stream_index_state(
           &SQL.query!(repo, &1, &2, log: false).rows,
           carbonite
         ) do
      :valid -> :ok
      _ -> {:error, :stream_index_missing}
    end
  end

  # Called last, only when every rule above holds, schema-qualified.
  defp capture_on(repo, store, carbonite) do
    case SQL.query(repo, "SELECT #{carbonite}.elzoo_capture_on($1)", [store], log: false) do
      {:ok, %{rows: [[true]]}} ->
        :ok

      {:ok, _} ->
        {:error, :not_secured}

      {:error, %Postgrex.Error{postgres: %{pg_code: code}}} when code in ["42501", "42883"] ->
        {:error, :not_secured}

      {:error, error} ->
        raise error
    end
  end

  # ---- the refusal probe (`verify/4` with `probe: true`) ----

  @probe_prefix "elzoo-verify-probe-"

  defp probe(repo, store, carbonite) do
    stream = @probe_prefix <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    nonce = :crypto.strong_rand_bytes(16)
    digest = :crypto.strong_rand_bytes(32)
    table = ~s("#{store}"."elzoo_log_records")

    {:error, {__MODULE__, result}} =
      repo.transaction(fn ->
        q = fn sql, params -> SQL.query!(repo, sql, params, log: false) end
        q.("SET LOCAL search_path = pg_catalog, pg_temp", [])
        q.("SET CONSTRAINTS ALL IMMEDIATE", [])
        q.("SET LOCAL lock_timeout = '2s'", [])
        q.("SET LOCAL statement_timeout = '10s'", [])

        q.(
          "SELECT pg_catalog.set_config('elzoo_audit.attribution', '', true), " <>
            "pg_catalog.set_config($1, '', true)",
          ["#{carbonite}.override_mode"]
        )

        repo.rollback({__MODULE__, probe_steps(repo, table, stream, nonce, digest)})
      end)

    result
  end

  defp probe_steps(repo, table, stream, nonce, digest) do
    insert =
      "INSERT INTO #{table} (stream, sequence, kind, schema_version, payload, nonce, digest) " <>
        "VALUES ($1, 1, 'elzoo-verify-probe', 1, $2, $3, $4)"

    row = [stream, "elzoo-verify-probe", nonce, digest]
    where = "WHERE stream = $2 AND sequence = 1"

    covered =
      Jason.encode!(%{
        actor: "elzoo-verify-probe",
        action: "verify",
        reason: "probe",
        op: "append",
        stream: stream,
        digests: [Base.encode16(digest, case: :lower)]
      })

    updates = [
      {"stream", stream <> "-x"},
      {"sequence", 2},
      {"kind", "elzoo-verify-probe-x"},
      {"schema_version", 2},
      {"payload", "elzoo-verify-probe" <> <<0>>},
      {"nonce", :crypto.strong_rand_bytes(16)},
      {"digest", :crypto.strong_rand_bytes(32)}
    ]

    with :ok <- must_refuse(repo, "unbound_insert", insert, row),
         :ok <- covered_insert(repo, table, insert, row, stream, covered),
         :ok <- clear_attribution(repo) do
      Enum.reduce_while(
        Enum.map(updates, fn {column, value} ->
          {"update_" <> column, "UPDATE #{table} SET #{column} = $1 #{where}", [value, stream]}
        end) ++ [{"delete", "DELETE FROM #{table} WHERE stream = $1 AND sequence = 1", [stream]}],
        :ok,
        fn {name, sql, params}, :ok ->
          case must_refuse(repo, name, sql, params) do
            :ok -> {:cont, :ok}
            other -> {:halt, other}
          end
        end
      )
    end
  end

  defp clear_attribution(repo) do
    sql = "SELECT pg_catalog.set_config('elzoo_audit.attribution', '', true)"
    SQL.query!(repo, sql, [], log: false)
    :ok
  end

  defp covered_insert(repo, table, insert, row, stream, covered) do
    in_savepoint(repo, fn ->
      sql = "SELECT pg_catalog.set_config('elzoo_audit.attribution', $1, true)"
      SQL.query!(repo, sql, [covered], log: false)

      case SQL.query(repo, insert, row, log: false) do
        {:ok, _} ->
          case SQL.query!(repo, "SELECT count(*) FROM ONLY #{table} WHERE stream = $1", [stream],
                 log: false
               ).rows do
            [[1]] -> {:keep, :ok}
            _ -> {:keep, {:error, :not_secured}}
          end

        {:error, error} ->
          {:rollback,
           case classify(error) do
             :refused -> {:error, :not_secured}
             :unavailable -> {:error, :unavailable}
           end}
      end
    end)
  end

  # An UPDATE or DELETE that reaches no row (row security hiding the probe's row, a BEFORE
  # trigger that skips it) could not show the refusal: :unavailable. An INSERT that succeeds,
  # even one a trigger skips, is not refused: :not_secured.
  defp must_refuse(repo, name, sql, params) do
    in_savepoint(repo, fn ->
      case SQL.query(repo, sql, params, log: false) do
        {:ok, %{num_rows: 0}} when name != "unbound_insert" ->
          {:rollback, {:error, :unavailable}}

        {:ok, _} ->
          {:rollback, {:error, :not_secured}}

        {:error, error} ->
          {:rollback,
           case classify(error) do
             :refused -> :ok
             :unavailable -> {:error, :unavailable}
           end}
      end
    end)
  end

  defp in_savepoint(repo, fun) do
    SQL.query!(repo, "SAVEPOINT elzoo_audit_probe_step", [], log: false)
    {action, result} = fun.()

    case action do
      :keep ->
        SQL.query!(repo, "RELEASE SAVEPOINT elzoo_audit_probe_step", [], log: false)

      :rollback ->
        SQL.query!(repo, "ROLLBACK TO SAVEPOINT elzoo_audit_probe_step", [], log: false)
        SQL.query!(repo, "RELEASE SAVEPOINT elzoo_audit_probe_step", [], log: false)
    end

    result
  end

  # The Piece's refusal or Carbonite's; anything else (a constraint, row security, a lock or
  # statement timeout, a read-only server, a privilege) means the probe could not show it.
  defp classify(%Postgrex.Error{postgres: %{pg_code: code, message: message}}) do
    cond do
      code == "42501" and String.starts_with?(message, "elzoo audit:") -> :refused
      code in ["23503", "P0002"] and String.starts_with?(message, "(carbonite)") -> :refused
      true -> :unavailable
    end
  end

  defp classify(_), do: :unavailable

  @doc false
  def identifier(name) do
    if is_binary(name) and Regex.match?(@identifier, name) and
         not MapSet.member?(@reserved_identifiers, name),
       do: :ok,
       else: {:error, :invalid_prefix}
  end

  defp bounded(n, min, max) when is_integer(n) and n >= min and n <= max, do: {:ok, n}
  defp bounded(_, _, _), do: {:error, :invalid_option}
  defp stream(nil), do: {:ok, nil}

  defp stream(s) when is_binary(s) and byte_size(s) in 1..256,
    do: if(String.valid?(s), do: {:ok, s}, else: {:error, :invalid_option})

  defp stream(_), do: {:error, :invalid_option}
end
