# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.MemoryRecord.Migration do
  @moduledoc """
  DDL for a consumer-owned Ecto migration, run by the table owner (call it from `up/0`;
  nothing here is reversible).

  `install/1` installs the `state/tenant-isolation` readers in the existing schema `prefix`,
  creates `elzoo_memory_records`, `elzoo_memory_tombstones` and `elzoo_memory_current` there,
  protects each with the tenant floor (`space_column: nil`), and installs the row trigger that
  keeps `elzoo_memory_current` equal to the records that no record and no tombstone supersedes.
  `upgrade_current/1` adds the current-record table, its trigger and the expiry index to an
  install of an earlier revision, and on an install that has them rebuilds the table's rows
  and re-creates the trigger enabled (the repair after writes made while the trigger did not
  fire). `prefix` must match `^[a-z_][a-z0-9_]{0,62}$`;
  anything else raises `ArgumentError` with a fixed message before any DDL is queued.
  """
  import Ecto.Migration, only: [execute: 1, repo: 0]
  alias Elzoo.TenantIsolation.Migration, as: Floor

  @message "invalid memory record repo or prefix"
  @tables ["elzoo_memory_records", "elzoo_memory_tombstones", "elzoo_memory_current"]

  @doc "Install the readers, both tables and their tenant floors in schema `prefix`."
  def install(prefix) do
    p = prefix!(prefix)
    Floor.install(prefix)

    # Texts compare by bytes (COLLATE "C"). scope_id is '' for {:tenant}; every other scope
    # ID has 1..128 bytes. content is bytea: valid UTF-8 may hold U+0000, which text refuses.
    execute("""
    CREATE TABLE #{p}.elzoo_memory_records (
      tenant text COLLATE "C" NOT NULL,
      memory_id text COLLATE "C" NOT NULL,
      scope_kind text COLLATE "C" NOT NULL,
      scope_id text COLLATE "C" NOT NULL,
      kind text NOT NULL,
      schema_id text NOT NULL,
      schema_version integer NOT NULL,
      sources text[] NOT NULL,
      trust text NOT NULL,
      max_bytes integer NOT NULL,
      content bytea NOT NULL,
      provenance_kinds text[] NOT NULL,
      provenance_ids text[] NOT NULL,
      written_by text COLLATE "C" NOT NULL,
      writer_kind text NOT NULL,
      written_at_ms bigint NOT NULL,
      expires_at_ms bigint,
      supersedes text COLLATE "C",
      approval_ref text COLLATE "C",
      digest bytea NOT NULL,
      PRIMARY KEY (tenant, memory_id)
    )
    """)

    execute("""
    CREATE INDEX elzoo_memory_records_scope_id
      ON #{p}.elzoo_memory_records (tenant, scope_kind, scope_id, memory_id)
    """)

    execute("""
    CREATE INDEX elzoo_memory_records_supersedes
      ON #{p}.elzoo_memory_records (tenant, supersedes) WHERE supersedes IS NOT NULL
    """)

    # A tombstone keeps no content and no provenance.
    execute("""
    CREATE TABLE #{p}.elzoo_memory_tombstones (
      tenant text COLLATE "C" NOT NULL,
      memory_id text COLLATE "C" NOT NULL,
      scope_kind text COLLATE "C" NOT NULL,
      scope_id text COLLATE "C" NOT NULL,
      supersedes text COLLATE "C",
      forgotten_at_ms bigint NOT NULL,
      actor_ref text COLLATE "C" NOT NULL,
      reason text NOT NULL,
      PRIMARY KEY (tenant, memory_id)
    )
    """)

    execute("""
    CREATE INDEX elzoo_memory_tombstones_scope_id
      ON #{p}.elzoo_memory_tombstones (tenant, scope_kind, scope_id, memory_id)
    """)

    execute("""
    CREATE INDEX elzoo_memory_tombstones_supersedes
      ON #{p}.elzoo_memory_tombstones (tenant, supersedes) WHERE supersedes IS NOT NULL
    """)

    current(p)
    expiry_index(p)

    for table <- @tables,
        do:
          Floor.protect({prefix, table}, prefix: prefix, tenant_column: "tenant", space_column: nil)

    :ok
  end

  @doc """
  Add the current-record table, its trigger and the expiry index to an install of an earlier
  revision, in one transaction of a consumer migration run by the table owner. Writes of every
  revision stay correct afterwards, because the trigger keeps the table. On an install that
  already has the table it is the repair: it re-creates the function and the trigger, enabled,
  and refills the table from the records and tombstones, so writes made while the trigger did
  not fire (disabled, `session_replication_role = replica`, a logical replication apply, a
  restore) are counted again. It reads the catalog when called: keep it in a migration of its
  own, after the one that installed the tables. Same prefix rule and fixed message as
  `install/1`; nothing here is reversible.
  """
  def upgrade_current(prefix) do
    p = prefix!(prefix)

    installed? =
      match?(
        %{rows: [[true]]},
        repo().query!(
          "SELECT to_regclass(format('%I.%I', $1::text, 'elzoo_memory_current')) IS NOT NULL",
          [prefix],
          log: false
        )
      )

    # NO FORCE lets the owner read and write every tenant for the fill, and its lock holds every
    # write until the commit; FORCE comes back in the same transaction.
    forced =
      ["elzoo_memory_records", "elzoo_memory_tombstones"] ++
        if installed?, do: ["elzoo_memory_current"], else: []

    for t <- forced, do: execute("ALTER TABLE #{p}.#{t} NO FORCE ROW LEVEL SECURITY")

    if installed? do
      sync_function(p, "CREATE OR REPLACE FUNCTION")
      execute("DROP TRIGGER IF EXISTS elzoo_memory_current_sync ON #{p}.elzoo_memory_records")
      sync_trigger(p)
      execute("DELETE FROM #{p}.elzoo_memory_current")
    else
      current(p)
    end

    execute("""
    INSERT INTO #{p}.elzoo_memory_current
      (tenant, memory_id, scope_kind, scope_id, kind, written_at_ms, expires_at_ms)
    SELECT r.tenant, r.memory_id, r.scope_kind, r.scope_id, r.kind, r.written_at_ms, r.expires_at_ms
    FROM #{p}.elzoo_memory_records r
    WHERE NOT EXISTS (SELECT 1 FROM #{p}.elzoo_memory_records s
                      WHERE s.tenant = r.tenant AND s.supersedes = r.memory_id)
      AND NOT EXISTS (SELECT 1 FROM #{p}.elzoo_memory_tombstones s
                      WHERE s.tenant = r.tenant AND s.supersedes = r.memory_id)
    """)

    for t <- forced, do: execute("ALTER TABLE #{p}.#{t} FORCE ROW LEVEL SECURITY")

    unless installed? do
      Floor.protect({prefix, "elzoo_memory_current"},
        prefix: prefix,
        tenant_column: "tenant",
        space_column: nil
      )
    end

    expiry_index(p, "IF NOT EXISTS ")
    execute("DROP INDEX IF EXISTS #{p}.elzoo_memory_records_recall")
    :ok
  end

  @doc false
  # The statement that tells whether the trigger that keeps elzoo_memory_current is present and
  # fires for ordinary writes (enabled 'O' or 'A'); recall/3 answers :unavailable otherwise.
  # $1 is the schema name.
  def trigger_check_sql,
    do: """
    SELECT EXISTS (
      SELECT 1 FROM pg_trigger g
      JOIN pg_class c ON c.oid = g.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = $1 AND c.relname = 'elzoo_memory_records'
        AND g.tgname = 'elzoo_memory_current_sync' AND g.tgenabled IN ('O', 'A'))
    """

  # The current records: one row per record that no record and no tombstone supersedes,
  # inserted and deleted only, kept by a row trigger on elzoo_memory_records (SECURITY INVOKER,
  # so the application role needs SELECT, INSERT and DELETE on it). On an insert the new record
  # is current and its predecessor no longer is; on a delete the record's own row goes, and a
  # forgotten successor does not make its predecessor current again (the tombstone keeps it).
  defp current(p) do
    execute("""
    CREATE TABLE #{p}.elzoo_memory_current (
      tenant text COLLATE "C" NOT NULL,
      memory_id text COLLATE "C" NOT NULL,
      scope_kind text COLLATE "C" NOT NULL,
      scope_id text COLLATE "C" NOT NULL,
      kind text COLLATE "C" NOT NULL,
      written_at_ms bigint NOT NULL,
      expires_at_ms bigint,
      PRIMARY KEY (tenant, memory_id)
    )
    """)

    execute("""
    CREATE INDEX elzoo_memory_current_recall
      ON #{p}.elzoo_memory_current (tenant, scope_kind, scope_id, kind, written_at_ms DESC, memory_id)
    """)

    sync_function(p, "CREATE FUNCTION")
    sync_trigger(p)
  end

  defp sync_function(p, create) do
    execute("""
    #{create} #{p}.elzoo_memory_current_sync() RETURNS trigger
    LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog, pg_temp AS $$
    BEGIN
      IF TG_OP = 'INSERT' THEN
        INSERT INTO #{p}.elzoo_memory_current
          (tenant, memory_id, scope_kind, scope_id, kind, written_at_ms, expires_at_ms)
        VALUES (NEW.tenant, NEW.memory_id, NEW.scope_kind, NEW.scope_id, NEW.kind,
                NEW.written_at_ms, NEW.expires_at_ms);
        IF NEW.supersedes IS NOT NULL THEN
          DELETE FROM #{p}.elzoo_memory_current
          WHERE tenant = NEW.tenant AND memory_id = NEW.supersedes;
        END IF;
        RETURN NEW;
      END IF;
      DELETE FROM #{p}.elzoo_memory_current WHERE tenant = OLD.tenant AND memory_id = OLD.memory_id;
      RETURN OLD;
    END $$
    """)
  end

  defp sync_trigger(p) do
    execute("""
    CREATE TRIGGER elzoo_memory_current_sync AFTER INSERT OR DELETE
    ON #{p}.elzoo_memory_records FOR EACH ROW EXECUTE FUNCTION #{p}.elzoo_memory_current_sync()
    """)
  end

  # purge_expired/3 walks a tenant's expired records in (expires_at_ms, memory_id) order.
  defp expiry_index(p, if_not_exists \\ "") do
    execute("""
    CREATE INDEX #{if_not_exists}elzoo_memory_records_expiry
      ON #{p}.elzoo_memory_records (tenant, expires_at_ms, memory_id) WHERE expires_at_ms IS NOT NULL
    """)
  end

  @doc false
  # The quoted schema name; prefix?/1 and message/0 are shared with Elzoo.MemoryRecord.
  def prefix!(prefix) do
    if prefix?(prefix), do: ~s("#{prefix}"), else: raise(ArgumentError, @message)
  end

  @doc false
  def prefix?(prefix), do: is_binary(prefix) and prefix =~ ~r/\A[a-z_][a-z0-9_]{0,62}\z/

  @doc false
  def message, do: @message
end
