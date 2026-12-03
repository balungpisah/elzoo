# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.MemoryRecord.Migration do
  @moduledoc """
  DDL for a consumer-owned Ecto migration, run by the table owner (call it from `up/0`;
  nothing here is reversible).

  `install/1` installs the `state/tenant-isolation` readers in the existing schema `prefix`,
  creates `elzoo_memory_records`, `elzoo_memory_tombstones` and `elzoo_memory_current` there,
  protects each with the tenant floor (`space_column: nil`), and installs the row trigger that
  keeps `elzoo_memory_current` equal to the records that no record and no tombstone supersedes.
  `upgrade_current/1` adds the current-record table, its index, trigger and floor and the
  expiry index to an install of an earlier revision; run again, it re-creates each of them
  that is missing, re-creates the trigger enabled and rebuilds the table's rows (the repair
  after writes made while the trigger did not fire). `prefix` must match
  `^[a-z_][a-z0-9_]{0,62}$`; anything else raises `ArgumentError` with a fixed message before
  any DDL is queued.

  Table lock order: every path of `Elzoo.MemoryRecord` takes the tables in one order, records, then
  tombstones, then current records, and `upgrade_current/1` locks them in that order first, so
  the upgrade never deadlocks with a write, forget, erase, purge or recall of this revision in
  flight. A write of an earlier revision reads its tombstone first and can meet the upgrade in a
  deadlock (SQLSTATE 40P01; one side rolls back, a retry is safe).
  """
  import Ecto.Migration, only: [execute: 1, repo: 0]
  alias Elzoo.TenantIsolation.Migration, as: Floor

  @message "invalid memory record repo or prefix"
  @transaction "memory record upgrade must run in one READ COMMITTED migration transaction"
  @tables ["elzoo_memory_records", "elzoo_memory_tombstones", "elzoo_memory_current"]

  @doc "Install the readers, the three tables, their tenant floors and the trigger in schema `prefix`."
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

    current_table(p, "")
    current_objects(p, "")
    expiry_index(p)

    for table <- @tables,
        do:
          Floor.protect({prefix, table}, prefix: prefix, tenant_column: "tenant", space_column: nil)

    :ok
  end

  @doc """
  Add the current-record table, its index, trigger and floor and the expiry index to an install
  of an earlier revision, in one transaction of a consumer migration run by the table owner;
  `ArgumentError` with a fixed message when the migration runs outside a transaction
  (`@disable_ddl_transaction`), before any DDL is queued, and its first queued command raises
  the same error, before any effect, unless the queue runs inside a transaction at READ
  COMMITTED. Writes of every revision stay correct
  afterwards, because the trigger keeps the table. Run again, it is the repair: it re-creates
  whatever of these is missing, re-creates the function and the trigger (enabled), and refills
  the table from the records and tombstones, so writes made while the trigger did not fire
  (disabled, `session_replication_role = replica`, a logical replication apply, a restore) are
  counted again. Same prefix rule and fixed message as `install/1`; nothing here is reversible.
  """
  def upgrade_current(prefix) do
    p = prefix!(prefix)
    unless repo().in_transaction?(), do: raise(ArgumentError, @transaction)

    # Ecto runs a migration's commands when it flushes its queue (after up/0 returns, or earlier
    # at flush/0), so the check above judges only the moment of the call. The check that holds is
    # queued first, as a callback that runs on the migration's connection right before the locks:
    # it refuses unless that moment is inside a transaction at READ COMMITTED. So anything that is
    # not READ COMMITTED when the queue runs (REPEATABLE READ or SERIALIZABLE however set,
    # including by a SET TRANSACTION queued before the step), and a transaction of the caller's
    # own that closed before the queue runs, get the same refusal before any effect; a queued
    # read or SET TRANSACTION ISOLATION LEVEL READ COMMITTED passes. The check reads the
    # isolation with a SELECT, which takes a snapshot and so fixes the isolation for the rest of
    # the transaction in the same statement: nothing that runs after it (a telemetry handler of
    # the Repo's query event included) can SET TRANSACTION. So at READ COMMITTED every step below
    # reads after the locks and the fill holds every write committed before them.
    execute(fn -> read_committed_transaction!() end)

    # The lock order of every path (records, tombstones, current): the upgrade waits for the
    # calls in flight and holds every later one until its commit. The current table is created
    # where missing before it is locked (a table must exist to be locked); with the records held,
    # no call can reach it in between. NO FORCE lets the owner read and write every tenant for
    # the fill; FORCE comes back in the same transaction.
    execute(
      "LOCK TABLE #{p}.elzoo_memory_records, #{p}.elzoo_memory_tombstones IN ACCESS EXCLUSIVE MODE"
    )

    current_table(p, "IF NOT EXISTS ")
    execute("LOCK TABLE #{p}.elzoo_memory_current IN ACCESS EXCLUSIVE MODE")
    current_objects(p, "IF NOT EXISTS ")

    for t <- @tables, do: execute("ALTER TABLE #{p}.#{t} NO FORCE ROW LEVEL SECURITY")

    execute("DELETE FROM #{p}.elzoo_memory_current")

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

    for t <- @tables, do: execute("ALTER TABLE #{p}.#{t} FORCE ROW LEVEL SECURITY")

    # The current table's floor, whole: a policy dropped by hand comes back.
    for policy <- ["elzoo_tenant_floor", "elzoo_tenant_allow"],
        do: execute("DROP POLICY IF EXISTS #{policy} ON #{p}.elzoo_memory_current")

    Floor.protect({prefix, "elzoo_memory_current"},
      prefix: prefix,
      tenant_column: "tenant",
      space_column: nil
    )

    expiry_index(p, "IF NOT EXISTS ")
    execute("DROP INDEX IF EXISTS #{p}.elzoo_memory_records_recall")
    :ok
  end

  defp read_committed_transaction! do
    unless repo().in_transaction?() and
             match?(
               %{rows: [["read committed"]]},
               repo().query!(
                 "SELECT pg_catalog.current_setting('transaction_isolation')",
                 [],
                 log: false
               )
             ),
           do: raise(ArgumentError, @transaction)
  end

  # The current records: one row per record that no record and no tombstone supersedes,
  # inserted and deleted only, kept by a row trigger on elzoo_memory_records (SECURITY INVOKER,
  # so the application role needs SELECT, INSERT and DELETE on it). On an insert the new record
  # is current and its predecessor no longer is; on a delete the record's own row goes, and a
  # forgotten successor does not make its predecessor current again (the tombstone keeps it).
  defp current_table(p, if_not_exists) do
    execute("""
    CREATE TABLE #{if_not_exists}#{p}.elzoo_memory_current (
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
  end

  # The recall index, the trigger function and the trigger, made again by every upgrade_current/1.
  defp current_objects(p, if_not_exists) do
    execute("""
    CREATE INDEX #{if_not_exists}elzoo_memory_current_recall
      ON #{p}.elzoo_memory_current (tenant, scope_kind, scope_id, kind, written_at_ms DESC, memory_id)
    """)

    execute("""
    CREATE OR REPLACE FUNCTION #{p}.elzoo_memory_current_sync() RETURNS trigger
    LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog, pg_temp AS $$
    BEGIN
      IF TG_OP = 'INSERT' THEN
        INSERT INTO #{p}.elzoo_memory_current
          (tenant, memory_id, scope_kind, scope_id, kind, written_at_ms, expires_at_ms)
        SELECT NEW.tenant, NEW.memory_id, NEW.scope_kind, NEW.scope_id, NEW.kind,
               NEW.written_at_ms, NEW.expires_at_ms
        WHERE NOT EXISTS (SELECT 1 FROM #{p}.elzoo_memory_records s
                          WHERE s.tenant = NEW.tenant AND s.supersedes = NEW.memory_id)
          AND NOT EXISTS (SELECT 1 FROM #{p}.elzoo_memory_tombstones s
                          WHERE s.tenant = NEW.tenant AND s.supersedes = NEW.memory_id);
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

    execute("DROP TRIGGER IF EXISTS elzoo_memory_current_sync ON #{p}.elzoo_memory_records")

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
