# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RetentionErasure.Migration do
  @moduledoc """
  DDL and verification helpers for a consumer-owned Ecto migration (call `install/1` or
  `install_scoped/1` from `up/0`; nothing here is reversible).

  `install/1` creates the legacy unscoped `elzoo_vault_subjects`, `elzoo_vault_keys` and
  `elzoo_vault_entries` tables in the existing schema `prefix`.

  `install_scoped/1` fails closed via `pg_catalog.to_regclass/1` if any of the three vault
  tables already exist in `prefix`, installs the `Elzoo.TenantIsolation` setting readers in
  `prefix`, creates the three tenant-scoped vault tables (`tenant text NOT NULL` with composite
  primary and foreign keys), and enables and forces `elzoo_tenant_floor` row-level security on
  all three tables (`space_column: nil`).

  `verify_scoped/2` runs `Elzoo.TenantIsolation.verify/3` across all three tenant-scoped vault
  tables in `prefix`.

  The prefix must match `^[a-z_][a-z0-9_]{0,62}$` and is quoted; anything else raises
  `ArgumentError` with a fixed message before any DDL or query runs.
  """
  import Ecto.Migration, only: [execute: 1]

  alias Ecto.Adapters.SQL
  alias Elzoo.TenantIsolation
  alias Elzoo.TenantIsolation.Migration, as: Floor

  @message "invalid retention erasure prefix or options"
  @scoped_tables ["elzoo_vault_subjects", "elzoo_vault_keys", "elzoo_vault_entries"]

  @type verify_error ::
          :unavailable
          | :bypass_role
          | :not_enabled
          | :not_forced
          | :floor_missing
          | :floor_changed

  @doc "Create the three legacy unscoped vault tables in schema `prefix`."
  @spec install(String.t()) :: :ok
  def install(prefix) do
    p = prefix!(prefix)

    execute("""
    CREATE TABLE #{p}.elzoo_vault_subjects (
      subject text PRIMARY KEY,
      state text NOT NULL CHECK (state IN ('active', 'erased')),
      erased_at bigint
    )
    """)

    execute("""
    CREATE TABLE #{p}.elzoo_vault_keys (
      subject text NOT NULL REFERENCES #{p}.elzoo_vault_subjects (subject),
      version bigint NOT NULL,
      wrapped bytea NOT NULL,
      PRIMARY KEY (subject, version)
    )
    """)

    execute("""
    CREATE TABLE #{p}.elzoo_vault_entries (
      ref text PRIMARY KEY,
      subject text NOT NULL REFERENCES #{p}.elzoo_vault_subjects (subject),
      key_version bigint NOT NULL,
      envelope bytea NOT NULL,
      FOREIGN KEY (subject, key_version) REFERENCES #{p}.elzoo_vault_keys (subject, version) ON DELETE CASCADE
    )
    """)

    # erase/2 deletes a subject's entries by subject.
    execute("CREATE INDEX elzoo_vault_entries_subject ON #{p}.elzoo_vault_entries (subject)")
  end

  @doc """
  Fail closed if any vault table already exists in `prefix`, then install the
  `Elzoo.TenantIsolation` setting readers, create the three tenant-scoped vault tables, and
  protect all three tables with forced `elzoo_tenant_floor` RLS (`tenant_column: "tenant"`,
  `space_column: nil`).
  """
  @spec install_scoped(String.t()) :: :ok
  def install_scoped(prefix) do
    p = prefix!(prefix)

    execute("""
    DO $$
    BEGIN
      IF pg_catalog.to_regclass('#{p}.elzoo_vault_subjects') IS NOT NULL
         OR pg_catalog.to_regclass('#{p}.elzoo_vault_keys') IS NOT NULL
         OR pg_catalog.to_regclass('#{p}.elzoo_vault_entries') IS NOT NULL THEN
        RAISE EXCEPTION 'retention erasure vault tables already exist in prefix';
      END IF;
    END $$;
    """)

    Floor.install(prefix)

    execute("""
    CREATE TABLE #{p}.elzoo_vault_subjects (
      tenant text NOT NULL,
      subject text NOT NULL,
      state text NOT NULL CHECK (state IN ('active', 'erased')),
      erased_at bigint,
      PRIMARY KEY (tenant, subject)
    )
    """)

    execute("""
    CREATE TABLE #{p}.elzoo_vault_keys (
      tenant text NOT NULL,
      subject text NOT NULL,
      version bigint NOT NULL,
      wrapped bytea NOT NULL,
      PRIMARY KEY (tenant, subject, version),
      FOREIGN KEY (tenant, subject) REFERENCES #{p}.elzoo_vault_subjects (tenant, subject)
    )
    """)

    execute("""
    CREATE TABLE #{p}.elzoo_vault_entries (
      tenant text NOT NULL,
      ref text NOT NULL,
      subject text NOT NULL,
      key_version bigint NOT NULL,
      envelope bytea NOT NULL,
      PRIMARY KEY (tenant, ref),
      FOREIGN KEY (tenant, subject) REFERENCES #{p}.elzoo_vault_subjects (tenant, subject),
      FOREIGN KEY (tenant, subject, key_version) REFERENCES #{p}.elzoo_vault_keys (tenant, subject, version) ON DELETE CASCADE
    )
    """)

    # erase/3 deletes a tenant subject's entries by (tenant, subject).
    execute(
      "CREATE INDEX elzoo_vault_entries_tenant_subject ON #{p}.elzoo_vault_entries (tenant, subject)"
    )

    for table <- @scoped_tables do
      Floor.protect({prefix, table},
        prefix: prefix,
        tenant_column: "tenant",
        space_column: nil
      )
    end

    :ok
  end

  @doc """
  Verify at startup that `repo` connects as a non-bypass role and that all three tenant-scoped
  vault tables in `prefix` plus the `Elzoo.TenantIsolation` setting readers pass
  `Elzoo.TenantIsolation.verify/3` (`tenant_column: "tenant"`, `space_column: nil`) and retain
  the permissive `elzoo_tenant_allow` (`FOR ALL TO PUBLIC USING (true) WITH CHECK (true)`)
  policy so key and entry deletion cannot be silently hidden by a narrowed permissive policy.

  Raises `ArgumentError` with a fixed message if `repo` is not a module atom or `prefix` is
  malformed. Returns `:ok` or the first `{:error, reason}` (`:unavailable`, `:bypass_role`,
  `:not_enabled`, `:not_forced`, `:floor_missing`, or `:floor_changed`).
  """
  @spec verify_scoped(module(), String.t()) :: :ok | {:error, verify_error()}
  def verify_scoped(repo, prefix) do
    unless is_atom(repo) and not is_nil(repo) and not is_boolean(repo) do
      raise ArgumentError, @message
    end

    _ = prefix!(prefix)

    try do
      Enum.reduce_while(@scoped_tables, :ok, fn table, :ok ->
        case TenantIsolation.verify(repo, {prefix, table},
               prefix: prefix,
               tenant_column: "tenant",
               space_column: nil
             ) do
          :ok ->
            if allow_policy_ok?(repo, prefix, table),
              do: {:cont, :ok},
              else: {:halt, {:error, :floor_changed}}

          error ->
            {:halt, error}
        end
      end)
    rescue
      _ -> {:error, :unavailable}
    catch
      :exit, _ -> {:error, :unavailable}
    end
  end

  defp allow_policy_ok?(repo, prefix, table) do
    SQL.query!(
      repo_target(repo),
      """
      SELECT pg_catalog.pg_get_expr(p.polqual, p.polrelid),
             pg_catalog.pg_get_expr(p.polwithcheck, p.polrelid)
      FROM pg_catalog.pg_policy p
      JOIN pg_catalog.pg_class c ON c.oid = p.polrelid
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = $1
        AND c.relname = $2
        AND p.polname = 'elzoo_tenant_allow'
        AND p.polpermissive = true
        AND p.polcmd::text = '*'
        AND p.polroles = '{0}'::oid[]
      """,
      [prefix, table],
      log: false
    ).rows == [["true", "true"]]
  end

  defp repo_target(repo) do
    if is_atom(repo) and Code.ensure_loaded?(repo) and
         function_exported?(repo, :get_dynamic_repo, 0),
       do: repo.get_dynamic_repo(),
       else: repo
  end

  @doc false
  # The quoted schema name, shared with Elzoo.RetentionErasure.vault/1 and scoped_vault/1.
  def prefix!(prefix) do
    if is_binary(prefix) and prefix =~ ~r/\A[a-z_][a-z0-9_]{0,62}\z/,
      do: ~s("#{prefix}"),
      else: raise(ArgumentError, @message)
  end

  @doc false
  def message, do: @message
end
