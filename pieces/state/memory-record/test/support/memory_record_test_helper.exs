# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.MemoryRecord.AdminRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.MemoryRecord.AppRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.MemoryRecord.RepeatableRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

# The connections of one test whose search_path names a schema ahead of pg_catalog.
defmodule Elzoo.MemoryRecord.ShadowRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.MemoryRecord.TestMigration do
  @moduledoc false
  use Ecto.Migration

  def up, do: Elzoo.MemoryRecord.Migration.install(:persistent_term.get({__MODULE__, :prefix}))
end

# The base revision's install/1 (before ELZ-486), kept verbatim as a test fixture: the
# upgrade case builds its schema with this DDL, not by dropping objects from a current install.
defmodule Elzoo.MemoryRecord.BaseInstall do
  @moduledoc false
  import Ecto.Migration, only: [execute: 1]
  alias Elzoo.TenantIsolation.Migration, as: Floor

  def install(prefix) do
    p = Elzoo.MemoryRecord.Migration.prefix!(prefix)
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
    CREATE INDEX elzoo_memory_records_recall
      ON #{p}.elzoo_memory_records (tenant, scope_kind, scope_id, written_at_ms DESC, memory_id)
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

    for table <- ["elzoo_memory_records", "elzoo_memory_tombstones"],
        do:
          Floor.protect({prefix, table}, prefix: prefix, tenant_column: "tenant", space_column: nil)

    :ok
  end
end

defmodule Elzoo.MemoryRecord.TestBaseMigration do
  @moduledoc false
  use Ecto.Migration

  def up,
    do:
      Elzoo.MemoryRecord.BaseInstall.install(
        :persistent_term.get({Elzoo.MemoryRecord.TestMigration, :prefix})
      )
end

defmodule Elzoo.MemoryRecord.TestUpgrade do
  @moduledoc false
  use Ecto.Migration

  # The ELZ-486 step for an install of an earlier revision.
  def up,
    do:
      Elzoo.MemoryRecord.Migration.upgrade_current(
        :persistent_term.get({Elzoo.MemoryRecord.TestMigration, :prefix})
      )
end

# The ELZ-486 step in a migration that runs outside a transaction: upgrade_current/1 refuses.
defmodule Elzoo.MemoryRecord.TestUpgradeNoTransaction do
  @moduledoc false
  use Ecto.Migration
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up,
    do:
      Elzoo.MemoryRecord.Migration.upgrade_current(
        :persistent_term.get({Elzoo.MemoryRecord.TestMigration, :prefix})
      )
end

# A consumer migration that reads at REPEATABLE READ before the step: the snapshot is fixed
# there, and the test commits a write before the step runs.
defmodule Elzoo.MemoryRecord.TestUpgradeAfterRead do
  @moduledoc false
  use Ecto.Migration

  def up do
    repo().query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", [], log: false)
    repo().query!("SELECT 1", [], log: false)
    send(:persistent_term.get({__MODULE__, :test}), {:snapshot_taken, self()})

    receive do
      :go -> :ok
    end

    Elzoo.MemoryRecord.Migration.upgrade_current(
      :persistent_term.get({Elzoo.MemoryRecord.TestMigration, :prefix})
    )
  end
end

# The third review's probe at cd5e270a: the isolation change and a read are queued before the
# step, so they run after its call and before its own statements.
defmodule Elzoo.MemoryRecord.TestUpgradeQueuedRead do
  @moduledoc false
  use Ecto.Migration

  def up do
    execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")

    execute(fn ->
      repo().query!("SELECT 1", [], log: false)
      send(:persistent_term.get({__MODULE__, :test}), {:snapshot_taken, self()})

      receive do
        :go -> :ok
      end
    end)

    Elzoo.MemoryRecord.Migration.upgrade_current(
      :persistent_term.get({Elzoo.MemoryRecord.TestMigration, :prefix})
    )
  end
end

# A migration without a transaction that wraps only the call in one: the call sees a transaction,
# but Ecto runs the queued statements after it closed.
defmodule Elzoo.MemoryRecord.TestUpgradeManualTransaction do
  @moduledoc false
  use Ecto.Migration
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    {:ok, :ok} =
      repo().transaction(fn ->
        Elzoo.MemoryRecord.Migration.upgrade_current(
          :persistent_term.get({Elzoo.MemoryRecord.TestMigration, :prefix})
        )
      end)
  end
end

defmodule Elzoo.MemoryRecord.Harness do
  @moduledoc false
  alias Ecto.Adapters.SQL

  @doc """
  Fail-closed target guard before any schema, role or data effect: ELZOO_TEST_DATABASE_URL
  must name a database and that database must be the effective current_database().
  """
  def url! do
    url =
      System.get_env("ELZOO_TEST_DATABASE_URL") ||
        raise "ELZOO_TEST_DATABASE_URL is required; tests fail closed"

    if url |> URI.parse() |> Map.get(:path, "") |> to_string() |> String.trim_leading("/") == "",
      do: raise("ELZOO_TEST_DATABASE_URL names no database; refusing")

    url
  end

  @doc "The ELZ-285 application role; the tests fail, not skip, without it."
  def app_role! do
    role =
      System.get_env("ELZOO_TEST_APP_ROLE") ||
        raise "ELZOO_TEST_APP_ROLE is required (ELZ-285); tests fail closed"

    if role =~ ~r/\A[a-z_][a-z0-9_]{0,62}\z/,
      do: role,
      else: raise("ELZOO_TEST_APP_ROLE is not a plain identifier; refusing")
  end

  def start!(repo, opts) do
    url = url!()
    configured = url |> URI.parse() |> Map.fetch!(:path) |> String.trim_leading("/")
    {:ok, pid} = repo.start_link([url: url, log: false] ++ opts)
    Process.unlink(pid)

    ExUnit.Callbacks.on_exit(fn ->
      try do
        Supervisor.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    [[effective]] = query!(repo, "SELECT current_database()").rows
    if effective != configured, do: raise("effective database differs from configured; refusing")
    pid
  end

  @doc "after_connect of every application connection: SET ROLE, then optional settings."
  def connect(conn, role, settings) do
    Postgrex.query!(conn, ~s(SET ROLE "#{role}"), [])
    for sql <- settings, do: Postgrex.query!(conn, sql, [])
  end

  def query!(repo, sql, params \\ []), do: SQL.query!(repo, sql, params, log: false)

  @doc "A random schema with the Piece's tables and only the README grants for `role`."
  def install!(repo, role) do
    prefix = "elz332_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    query!(repo, ~s(CREATE SCHEMA "#{prefix}"))
    :persistent_term.put({Elzoo.MemoryRecord.TestMigration, :prefix}, prefix)
    :ok = Ecto.Migrator.up(repo, 1, Elzoo.MemoryRecord.TestMigration, prefix: prefix, log: false)
    query!(repo, ~s(GRANT USAGE ON SCHEMA "#{prefix}" TO "#{role}"))
    query!(repo, ~s(GRANT SELECT, INSERT, DELETE ON "#{prefix}".elzoo_memory_records TO "#{role}"))
    query!(repo, ~s(GRANT SELECT, INSERT ON "#{prefix}".elzoo_memory_tombstones TO "#{role}"))
    grant_current!(repo, prefix, role)
    prefix
  end

  def grant_current!(repo, prefix, role),
    do:
      query!(
        repo,
        ~s(GRANT SELECT, INSERT, DELETE ON "#{prefix}".elzoo_memory_current TO "#{role}")
      )

  def drop!(repo, prefix), do: query!(repo, ~s(DROP SCHEMA IF EXISTS "#{prefix}" CASCADE))
end
