# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AuditLog.Migration do
  @moduledoc """
  DDL invoked from a consumer-owned Ecto migration, run by the audit owner role.

  Options: `store_prefix` (schema of the ready Store tables, default `"public"`),
  `carbonite_prefix` (required; schema of the audit tables) and `excluded_columns`
  (default `["payload", "nonce"]`; a subset of `kind schema_version payload nonce digest`;
  `stream` and `sequence` identify the record and cannot be excluded). Both prefixes are
  lower-case SQL identifiers. Run the migration without a migrator `prefix:` or with
  `prefix:` equal to `carbonite_prefix` (Carbonite's own migrations create tables there).

  Installs Carbonite 0.17.0 migrations 1..12, Carbonite's capture trigger on
  `elzoo_log_records` (primary key `stream, sequence`, the excluded columns), the Elzoo
  attribution trigger, both trigger functions `SECURITY DEFINER` with
  `search_path = pg_catalog, pg_temp`, and revokes every PUBLIC privilege on the audit schema.
  Grants to the application role are the consumer's (README). It also creates the stream index
  `elzoo_audit_changes_stream` on `changes ((table_pk[2])::text, transaction_id)` that
  `Elzoo.AuditLog.read/3` uses with `stream:`; `add_stream_index/1` adds it concurrently to an
  audit schema installed by an earlier revision. `up/1`, `secure/1` and `down/1` pin
  `search_path` to `pg_catalog, pg_temp` during their queued DDL/DML execution (transaction-locally
  inside a migration transaction — which `up/1` and `down/1` require because Carbonite V4
  executes `LOCK TABLE` — or via a single checked-out connection when `secure/1` runs under
  `@disable_ddl_transaction true`, protecting upstream Carbonite statements against
  `search_path = pg_catalog, <untrusted>` operator hijacks) and restore the caller's
  `search_path` once their queued statements finish. `down/1` removes
  both triggers, the attribution function and Carbonite's objects; the audit schema itself is
  retained because it can contain the Ecto migrator's own `schema_migrations` table.
  """
  use Ecto.Migration
  alias Elzoo.AuditLog.Definitions

  @columns ~w(kind schema_version payload nonce digest)
  @definer "SECURITY DEFINER SET search_path = pg_catalog, pg_temp"

  def up(opts \\ []) do
    {store, carbonite, excluded} = options!(opts)

    with_pinned_search_path(fn ->
      Carbonite.Migrations.up(1..12, carbonite_prefix: carbonite)

      Carbonite.Migrations.create_trigger(:elzoo_log_records,
        table_prefix: store,
        carbonite_prefix: carbonite
      )

      trigger_options = [table_prefix: store, carbonite_prefix: carbonite]

      Carbonite.Migrations.put_trigger_config(
        :elzoo_log_records,
        :primary_key_columns,
        ["stream", "sequence"],
        trigger_options
      )

      Carbonite.Migrations.put_trigger_config(
        :elzoo_log_records,
        :excluded_columns,
        excluded,
        trigger_options
      )

      # Replace Carbonite's DEFERRABLE CONSTRAINT TRIGGER with a non-deferrable AFTER trigger so
      # SET CONSTRAINTS ALL DEFERRED can never defer or alter capture firing order.
      execute(
        ~s(DROP TRIGGER capture_changes_into_#{carbonite}_trigger ON "#{store}"."elzoo_log_records")
      )

      execute("""
      CREATE TRIGGER capture_changes_into_#{carbonite}_trigger AFTER INSERT OR UPDATE OR DELETE
      ON "#{store}"."elzoo_log_records" FOR EACH ROW EXECUTE FUNCTION #{carbonite}.capture_changes()
      """)

      execute(Definitions.ddl("elzoo_attribute", carbonite, "CREATE"))
      execute(stream_index(carbonite, ""))

      execute("""
      CREATE TRIGGER elzoo_audit_attribution BEFORE INSERT OR UPDATE OR DELETE
      ON "#{store}"."elzoo_log_records" FOR EACH ROW EXECUTE FUNCTION #{carbonite}.elzoo_attribute()
      """)

      secure_pinned(carbonite)
    end)
  end

  @doc """
  Reinstalls this version's bodies of the five functions on the write path (`elzoo_attribute()`,
  `capture_changes()`, `jsonb_redact_keys(jsonb, character varying[])`, `set_transaction_id()` and
  `elzoo_capture_on(text)`, which it creates when missing) with `CREATE OR REPLACE`, which keeps each
  owner and grant, then re-applies `SECURITY DEFINER` and the fixed `search_path` to the definer
  functions and the PUBLIC revocations. Call it after any later Carbonite migration (Carbonite
  recreates `capture_changes()` with `CREATE OR REPLACE`, which resets those attributes), and to
  repair a replaced body. It keeps the audit tables and their rows. It is safe to run again.
  """
  def secure(carbonite) do
    :ok = Elzoo.AuditLog.identifier(carbonite) |> ok!("carbonite_prefix")
    with_pinned_search_path(fn -> secure_pinned(carbonite) end)
  end

  defp secure_pinned(carbonite) do
    execute("DROP FUNCTION IF EXISTS #{carbonite}.elzoo_capture_on()")

    for {name, _args} <- Definitions.functions(),
        do: execute(Definitions.ddl(name, carbonite, "CREATE OR REPLACE"))

    execute("ALTER FUNCTION #{carbonite}.capture_changes() #{@definer}")
    execute("ALTER FUNCTION #{carbonite}.elzoo_attribute() #{@definer}")
    execute("ALTER FUNCTION #{carbonite}.elzoo_capture_on(text) #{@definer}")

    execute(
      "ALTER FUNCTION #{carbonite}.jsonb_redact_keys(pg_catalog.jsonb, pg_catalog.varchar[]) SET search_path = pg_catalog, pg_temp"
    )

    execute(
      "ALTER FUNCTION #{carbonite}.set_transaction_id() SET search_path = pg_catalog, pg_temp"
    )

    execute("REVOKE ALL ON SCHEMA #{carbonite} FROM PUBLIC")
    execute("REVOKE ALL ON ALL TABLES IN SCHEMA #{carbonite} FROM PUBLIC")
    execute("REVOKE ALL ON ALL SEQUENCES IN SCHEMA #{carbonite} FROM PUBLIC")
    execute("REVOKE ALL ON ALL FUNCTIONS IN SCHEMA #{carbonite} FROM PUBLIC")
  end

  @doc """
  Adds the stream index of `up/1` to an audit schema installed by an earlier revision, with
  `CREATE INDEX CONCURRENTLY`. Option: `carbonite_prefix` (required). Run it as the audit owner
  from a consumer migration with `@disable_ddl_transaction true` and
  `@disable_migration_lock true`; Store appends keep working during the build.

  It reads the catalog first: a valid index of that name already in the audit schema (as on a
  fresh database that replays the consumer's migrations, where this revision's `up/1` already
  created it) makes it a no-op; an invalid one, left by a failed concurrent build, raises
  `RuntimeError` with a fixed message instead of being skipped (drop it concurrently and run
  the step again).
  """
  def add_stream_index(opts) do
    carbonite = Keyword.get(opts, :carbonite_prefix)
    :ok = Elzoo.AuditLog.identifier(carbonite) |> ok!("carbonite_prefix")

    case stream_index_state(&repo().query!(&1, &2, log: false).rows, carbonite) do
      :valid ->
        :ok

      :invalid ->
        raise "elzoo_audit_changes_stream is invalid (a failed concurrent build): drop it concurrently and run add_stream_index/1 again"

      :mismatch ->
        raise "elzoo_audit_changes_stream exists with another definition than up/1's: drop it and run add_stream_index/1 again"

      :missing ->
        execute(stream_index(carbonite, " CONCURRENTLY"))
    end
  end

  @doc false
  # The identity of the stream index in the audit schema `carbonite`, shared by
  # `add_stream_index/1` and `Elzoo.AuditLog.verify/3`. `:missing` when no index has its name;
  # `:mismatch` when one has its name but is not the index of `up/1`: it must be a non-unique
  # index on `changes` of the same schema whose `pg_get_indexdef` text after `USING` (method,
  # key expressions and columns in order, collations, predicate) is
  # `btree (((table_pk[2])::text), transaction_id)`, read with quote_all_identifiers off;
  # `:invalid` when it is that index but invalid; else `:valid`. `query` runs one statement with
  # its parameters and returns the rows. The statement saves the caller's
  # quote_all_identifiers and search_path, turns quoting off and pins search_path to pg_catalog,
  # reads the definition, then sets both saved values back (each step a MATERIALIZED CTE that
  # the next one reads, so they run in that order), so after it returns current_setting reads
  # what it read before, inside an explicit transaction too. Every relation, function and
  # operator it names is pg_catalog's, so no object on the caller's search_path stands in for
  # one, and the pinned path renders the definition the same under any caller path. If the
  # statement raises, its transaction is aborted and the rollback restores the settings.
  def stream_index_state(query, carbonite) do
    case query.(
           """
           WITH saved AS MATERIALIZED (
             SELECT pg_catalog.current_setting('quote_all_identifiers') AS quoting,
                    pg_catalog.current_setting('search_path') AS path),
           pinned AS MATERIALIZED (
             SELECT pg_catalog.set_config('quote_all_identifiers', 'off', true),
                    pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true)
             FROM saved),
           found AS MATERIALIZED (
             SELECT i.indisvalid AS valid,
                    t.relname OPERATOR(pg_catalog.=) 'changes'::pg_catalog.name
                      AND t.relnamespace OPERATOR(pg_catalog.=) n.oid
                      AND NOT i.indisunique
                      AND pg_catalog.split_part(pg_catalog.pg_get_indexdef(i.indexrelid),
                                                ' USING ', 2)
                          OPERATOR(pg_catalog.=)
                            'btree (((table_pk[2])::text), transaction_id)'::pg_catalog.text
                        AS same
             FROM pinned, pg_catalog.pg_index i
             JOIN pg_catalog.pg_class c ON c.oid OPERATOR(pg_catalog.=) i.indexrelid
             JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) c.relnamespace
             JOIN pg_catalog.pg_class t ON t.oid OPERATOR(pg_catalog.=) i.indrelid
             WHERE n.nspname OPERATOR(pg_catalog.=) $1::pg_catalog.name
               AND c.relname OPERATOR(pg_catalog.=) $2::pg_catalog.name),
           restored AS MATERIALIZED (
             SELECT pg_catalog.set_config('search_path', saved.path, true),
                    pg_catalog.set_config('quote_all_identifiers', saved.quoting, true)
             FROM saved, pinned, (SELECT pg_catalog.count(*) FROM found) AS read)
           SELECT found.valid, found.same FROM restored LEFT JOIN found ON true
           """,
           [carbonite, stream_index_name()]
         ) do
      [[nil, nil]] -> :missing
      [[_, false]] -> :mismatch
      [[false, true]] -> :invalid
      [[true, true]] -> :valid
    end
  end

  @doc false
  def stream_index_name, do: "elzoo_audit_changes_stream"

  # The stream is the second primary-key value (sequence, stream); read/3 compares the same
  # expression, so the planner can use this index.
  defp stream_index(carbonite, mode),
    do:
      "CREATE INDEX#{mode} #{stream_index_name()} ON #{carbonite}.changes (((table_pk[2])::text), transaction_id)"

  def down(opts \\ []) do
    {store, carbonite, _} = options!(opts)

    with_pinned_search_path(fn ->
      execute(~s(DROP TRIGGER elzoo_audit_attribution ON "#{store}"."elzoo_log_records"))
      execute("DROP FUNCTION #{carbonite}.elzoo_attribute()")
      execute("DROP FUNCTION IF EXISTS #{carbonite}.elzoo_capture_on(text)")
      execute("DROP FUNCTION IF EXISTS #{carbonite}.elzoo_capture_on()")

      Carbonite.Migrations.drop_trigger(:elzoo_log_records,
        table_prefix: store,
        carbonite_prefix: carbonite
      )

      # The audit schema is retained: it can contain the Ecto migrator's own schema_migrations
      # table, which Carbonite's schema drop would remove under the migrator's lock.
      Carbonite.Migrations.down(12..1//-1, carbonite_prefix: carbonite, drop_schema: false)
    end)
  end

  # Pin search_path to `pg_catalog, pg_temp` around upstream Carbonite DDL/DML (which compares
  # varchar columns `triggers.table_prefix`/`table_name` with unqualified `=`) and restore the
  # caller's search_path once the queued statements finish, preserving `fun.()`'s return value.
  #
  # In a transactional migration, save/pin and restore run as sequential queued callbacks with a
  # Runner-local stack (so nested pins compose and evaluation order never depends on a single
  # SELECT target list). Under `@disable_ddl_transaction true`, flush prior commands and pin one
  # checked-out DBConnection for the duration of `fun.()` + `flush()`, restoring in `after`.
  defp with_pinned_search_path(fun) do
    if repo().in_transaction?() do
      execute(fn ->
        %{rows: [[saved]]} =
          repo().query!("SELECT pg_catalog.current_setting('search_path')", [], log: false)

        stack = Process.get({__MODULE__, :saved_search_path}, [])
        Process.put({__MODULE__, :saved_search_path}, [saved | stack])

        repo().query!(
          "SELECT pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true)",
          [],
          log: false
        )
      end)

      result = fun.()

      execute(fn ->
        case Process.get({__MODULE__, :saved_search_path}, []) do
          [saved | rest] ->
            if rest == [],
              do: Process.delete({__MODULE__, :saved_search_path}),
              else: Process.put({__MODULE__, :saved_search_path}, rest)

            repo().query!(
              "SELECT pg_catalog.set_config('search_path', $1, true)",
              [saved],
              log: false
            )

          [] ->
            :ok
        end
      end)

      result
    else
      flush()

      repo().checkout(fn ->
        %{rows: [[saved]]} =
          repo().query!("SELECT pg_catalog.current_setting('search_path')", [], log: false)

        repo().query!(
          "SELECT pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', false)",
          [],
          log: false
        )

        try do
          result = fun.()
          flush()
          result
        after
          repo().query!(
            "SELECT pg_catalog.set_config('search_path', $1, false)",
            [saved],
            log: false
          )
        end
      end)
    end
  end

  @doc false
  def options!(opts) do
    store = Keyword.get(opts, :store_prefix, "public")
    carbonite = Keyword.get(opts, :carbonite_prefix)
    excluded = Keyword.get(opts, :excluded_columns, ["payload", "nonce"])
    :ok = Elzoo.AuditLog.identifier(store) |> ok!("store_prefix")
    :ok = Elzoo.AuditLog.identifier(carbonite) |> ok!("carbonite_prefix")

    if store == carbonite, do: raise(ArgumentError, "store_prefix and carbonite_prefix must differ")

    unless is_list(excluded) and excluded == Enum.uniq(excluded) and
             Enum.all?(excluded, &(&1 in @columns)),
           do:
             raise(
               ArgumentError,
               "excluded_columns must be distinct names from #{Enum.join(@columns, ", ")}"
             )

    {store, carbonite, excluded}
  end

  defp ok!(:ok, _), do: :ok
  defp ok!(_, name), do: raise(ArgumentError, "#{name} must be a lower-case SQL identifier")
end
