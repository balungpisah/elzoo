# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DeadLetterStore.Migration do
  @moduledoc """
  DDL for a consumer-owned Ecto migration (call it from `up/0` as the table owner; nothing here
  is reversible).

  `install/1` installs the `state/tenant-isolation` readers in the existing schema `prefix`,
  creates `elzoo_dead_letters` there with its indexes and protects it with the tenant floor
  (`space_column: nil`). The prefix must match `^[a-z_][a-z0-9_]{0,62}$` and is quoted;
  anything else raises `ArgumentError` with a fixed message before any DDL is queued.

  `add_resolved_index/1` adds the purge index to a table that an earlier revision installed,
  with `CREATE INDEX CONCURRENTLY`; call it from a consumer migration that sets
  `@disable_ddl_transaction true` and `@disable_migration_lock true`.
  """
  import Ecto.Migration, only: [execute: 1, repo: 0]
  alias Elzoo.TenantIsolation

  @message "invalid dead letter store prefix or options"
  @table "elzoo_dead_letters"
  @mismatched_index "elzoo_dead_letters_resolved exists with another definition than install/1's: drop it and run add_resolved_index/1 again"
  @resolved_definition ~s|btree (tenant, resolved_at_ms, source COLLATE "C", message_id COLLATE "C") WHERE (state = 'resolved'::text)|
  @invalid_index "elzoo_dead_letters_resolved is invalid (a failed concurrent build): drop it concurrently and run add_resolved_index/1 again"

  @doc "Install the readers, the table, its indexes and the tenant floor in schema `prefix`."
  def install(prefix) do
    p = prefix!(prefix)
    TenantIsolation.Migration.install(prefix)

    # The record is its canonical JSON text, not jsonb, so the stored bytes are the bytes put/3
    # compares. A resolved row carries all three resolution fields; an open row none.
    execute("""
    CREATE TABLE #{p}.#{@table} (
      tenant text NOT NULL,
      source text NOT NULL,
      message_id text NOT NULL,
      generation bigint GENERATED ALWAYS AS IDENTITY (NO CYCLE),
      record text NOT NULL,
      work_ref bytea,
      put_at_ms bigint NOT NULL,
      state text NOT NULL CHECK (state IN ('open', 'resolved')),
      resolution text,
      actor_ref text,
      resolved_at_ms bigint,
      PRIMARY KEY (tenant, source, message_id),
      CHECK ((state = 'open') = (resolution IS NULL)),
      CHECK ((resolution IS NULL) = (actor_ref IS NULL)),
      CHECK ((resolution IS NULL) = (resolved_at_ms IS NULL))
    )
    """)

    # list/3 reads the open records of one source in (put_at_ms, message_id bytes) order.
    execute(
      ~s|CREATE INDEX elzoo_dead_letters_open ON #{p}.#{@table} (tenant, source, state, put_at_ms, message_id COLLATE pg_catalog."C")|
    )

    # purge/3 reads one tenant's resolved records in (resolved_at_ms, source bytes,
    # message_id bytes) order.
    execute(resolved_index(p, ""))

    TenantIsolation.Migration.protect({prefix, @table},
      prefix: prefix,
      tenant_column: "tenant",
      space_column: nil
    )
  end

  @doc """
  Add the purge index of `install/1` to a table installed by an earlier revision, with
  `CREATE INDEX CONCURRENTLY`. Run it as the table owner from a consumer migration with
  `@disable_ddl_transaction true` and `@disable_migration_lock true`.

  It reads the catalog first: a valid index of that name already in `prefix` (the table was
  installed by this revision's `install/1`, as on a fresh database that replays the consumer's
  migrations) makes it a no-op; an invalid one, left by a failed concurrent build, raises
  `RuntimeError` with a fixed message instead of being skipped (drop it concurrently and run
  the step again).
  """
  def add_resolved_index(prefix) do
    p = prefix!(prefix)

    case resolved_index_state(&repo().query!(&1, &2, log: false).rows, prefix) do
      :valid -> :ok
      :invalid -> raise @invalid_index
      :mismatch -> raise @mismatched_index
      :missing -> execute(resolved_index(p, " CONCURRENTLY"))
    end
  end

  @doc false
  # The identity of the purge index in schema `prefix`: :missing when no index has its name;
  # :mismatch when one has its name but is not the index of install/1 (a non-unique index on
  # elzoo_dead_letters of the same schema whose pg_get_indexdef text after USING is
  # @resolved_definition: method, columns in order, collations, predicate, read with
  # quote_all_identifiers off); :invalid when it is that index but invalid; else :valid.
  # `query` runs one statement and returns the rows. The statement saves the caller's
  # quote_all_identifiers and search_path, turns quoting off and pins search_path to
  # pg_catalog, reads the definition, then sets both saved values back (each step a
  # MATERIALIZED CTE that the next one reads, so they run in that order), so after it returns
  # current_setting reads what it read before, inside an explicit transaction too. Every
  # relation, function and operator it names is pg_catalog's, so no object on the caller's
  # search_path stands in for one, and the pinned path renders the definition the same under
  # any caller path. If the statement raises, its transaction is aborted and the rollback
  # restores the settings.
  def resolved_index_state(query, prefix) do
    _ = prefix!(prefix)

    case query.(
           """
           WITH saved AS MATERIALIZED (
             SELECT pg_catalog.current_setting('quote_all_identifiers') AS quoting,
                    pg_catalog.current_setting('search_path') AS path),
           pinned AS MATERIALIZED (
             SELECT pg_catalog.set_config('quote_all_identifiers', 'off', true),
                    pg_catalog.set_config('search_path', 'pg_catalog', true)
             FROM saved),
           found AS MATERIALIZED (
             SELECT i.indisvalid AS valid,
                    t.relname OPERATOR(pg_catalog.=) 'elzoo_dead_letters'::pg_catalog.name
                      AND t.relnamespace OPERATOR(pg_catalog.=) n.oid
                      AND NOT i.indisunique
                      AND pg_catalog.split_part(pg_catalog.pg_get_indexdef(i.indexrelid),
                                                ' USING ', 2)
                          OPERATOR(pg_catalog.=) $2::pg_catalog.text AS same
             FROM pinned, pg_catalog.pg_index i
             JOIN pg_catalog.pg_class c ON c.oid OPERATOR(pg_catalog.=) i.indexrelid
             JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) c.relnamespace
             JOIN pg_catalog.pg_class t ON t.oid OPERATOR(pg_catalog.=) i.indrelid
             WHERE n.nspname OPERATOR(pg_catalog.=) $1::pg_catalog.name
               AND c.relname OPERATOR(pg_catalog.=) 'elzoo_dead_letters_resolved'::pg_catalog.name),
           restored AS MATERIALIZED (
             SELECT pg_catalog.set_config('search_path', saved.path, true),
                    pg_catalog.set_config('quote_all_identifiers', saved.quoting, true)
             FROM saved, pinned, (SELECT pg_catalog.count(*) FROM found) AS read)
           SELECT found.valid, found.same FROM restored LEFT JOIN found ON true
           """,
           [prefix, @resolved_definition]
         ) do
      [[nil, nil]] -> :missing
      [[_, false]] -> :mismatch
      [[false, true]] -> :invalid
      [[true, true]] -> :valid
    end
  end

  defp resolved_index(p, mode),
    do:
      ~s|CREATE INDEX#{mode} elzoo_dead_letters_resolved ON #{p}.#{@table} (tenant, resolved_at_ms, source COLLATE pg_catalog."C", message_id COLLATE pg_catalog."C") WHERE state OPERATOR(pg_catalog.=) 'resolved'::pg_catalog.text|

  @doc false
  # The quoted schema name, shared with Elzoo.DeadLetterStore.new/1.
  def prefix!(prefix) do
    if is_binary(prefix) and prefix =~ ~r/\A[a-z_][a-z0-9_]{0,62}\z/,
      do: ~s("#{prefix}"),
      else: raise(ArgumentError, @message)
  end

  @doc false
  # True only for a value prefix!/1 returns; Elzoo.DeadLetterStore checks its store with it on
  # every call.
  def quoted?(quoted), do: is_binary(quoted) and quoted =~ ~r/\A"[a-z_][a-z0-9_]{0,62}"\z/

  @doc false
  def message, do: @message
end
