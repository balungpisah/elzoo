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
  tables in `prefix` and verifies that each table retains the permissive `elzoo_tenant_allow`
  (`FOR ALL TO PUBLIC USING (true) WITH CHECK (true)`) policy in a read-only catalog inspection
  (safe inside open and `SET TRANSACTION READ ONLY` transactions, with `search_path = pg_catalog, pg_temp`
  and `quote_all_identifiers = 'off'` pinned locally).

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
  vault tables in `prefix` (including any `pg_inherits` child tables or partitions) plus the
  `Elzoo.TenantIsolation` setting readers pass `Elzoo.TenantIsolation.verify/3`
  (`tenant_column: "tenant"`, `space_column: nil`), retain the permissive `elzoo_tenant_allow`
  (`FOR ALL TO PUBLIC USING (true) WITH CHECK (true)`) policy on every relation, and carry no
  extra `RESTRICTIVE` policy beyond `elzoo_tenant_floor` so key and entry deletion cannot be
  silently hidden from `erase/3`.
  Catalog inspection runs inside a rolled-back read-only transaction (or savepoint when already
  in a caller transaction) with `search_path = pg_catalog, pg_temp` and `quote_all_identifiers = 'off'`
  pinned locally.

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
            case check_allow_policy(repo, prefix, table) do
              :ok -> {:cont, :ok}
              error -> {:halt, error}
            end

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

  defp check_allow_policy(repo, prefix, table) do
    run = fn ->
      with {:ok, _} <- query(repo, "SET LOCAL search_path = pg_catalog, pg_temp"),
           {:ok, _} <- query(repo, "SET LOCAL quote_all_identifiers = 'off'"),
           {:ok, %{rows: rows}} <-
             query(
               repo,
               """
               WITH RECURSIVE tree AS (
                 SELECT c.oid, 0 AS depth
                 FROM pg_catalog.pg_class c
                 JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) c.relnamespace
                 WHERE n.nspname OPERATOR(pg_catalog.=) $1
                   AND c.relname OPERATOR(pg_catalog.=) $2
                   AND (c.relkind::pg_catalog.text OPERATOR(pg_catalog.=) 'r'::pg_catalog.text
                        OR c.relkind::pg_catalog.text OPERATOR(pg_catalog.=) 'p'::pg_catalog.text)
                 UNION
                 SELECT child.oid, t.depth + 1
                 FROM tree t
                 JOIN pg_catalog.pg_inherits i ON i.inhparent OPERATOR(pg_catalog.=) t.oid
                 JOIN pg_catalog.pg_class child ON child.oid OPERATOR(pg_catalog.=) i.inhrelid
               ),
               dedup AS (
                 SELECT oid, pg_catalog.min(depth) AS depth
                 FROM tree
                 GROUP BY oid
               )
               SELECT
                 allow_p.polpermissive,
                 allow_p.polcmd::pg_catalog.text,
                 allow_p.polroles OPERATOR(pg_catalog.=) '{0}'::pg_catalog.oid[],
                 pg_catalog.pg_get_expr(allow_p.polqual, allow_p.polrelid),
                 pg_catalog.pg_get_expr(allow_p.polwithcheck, allow_p.polrelid),
                 EXISTS (
                   SELECT 1
                   FROM pg_catalog.pg_policy extra
                   WHERE extra.polrelid OPERATOR(pg_catalog.=) t.oid
                     AND NOT extra.polpermissive
                     AND extra.polname OPERATOR(pg_catalog.<>) 'elzoo_tenant_floor'::pg_catalog.name
                 )
               FROM dedup t
               LEFT JOIN pg_catalog.pg_policy allow_p
                 ON allow_p.polrelid OPERATOR(pg_catalog.=) t.oid
                 AND allow_p.polname OPERATOR(pg_catalog.=) 'elzoo_tenant_allow'::pg_catalog.name
               ORDER BY t.depth, t.oid
               """,
               [prefix, table]
             ) do
        {:ok, rows}
      end
    end

    case run_read_only(repo, run) do
      {:ok, [_ | _] = rows} ->
        if Enum.all?(rows, &(&1 == [true, "*", true, "true", "true", false])),
          do: :ok,
          else: {:error, :floor_changed}

      {:ok, _} ->
        {:error, :floor_changed}

      :unavailable ->
        {:error, :unavailable}
    end
  end

  defp run_read_only(repo, fun) do
    if repo.in_transaction?() do
      with {:ok, _} <- query(repo, "SAVEPOINT elzoo_vault_verify") do
        result =
          try do
            fun.()
          rescue
            _ -> :unavailable
          catch
            _, _ -> :unavailable
          end

        with {:ok, _} <- query(repo, "ROLLBACK TO SAVEPOINT elzoo_vault_verify"),
             {:ok, _} <- query(repo, "RELEASE SAVEPOINT elzoo_vault_verify"),
             {:ok, value} <- result do
          {:ok, value}
        else
          _ -> :unavailable
        end
      else
        _ -> :unavailable
      end
    else
      case repo.transaction(
             fn ->
               result =
                 try do
                   fun.()
                 rescue
                   _ -> :unavailable
                 catch
                   _, _ -> :unavailable
                 end

               case result do
                 {:ok, value} -> repo.rollback({__MODULE__, {:ok, value}})
                 _ -> repo.rollback({__MODULE__, :unavailable})
               end
             end,
             log: false
           ) do
        {:error, {__MODULE__, {:ok, value}}} -> {:ok, value}
        _ -> :unavailable
      end
    end
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  defp query(repo, sql, params \\ []), do: SQL.query(repo_target(repo), sql, params, log: false)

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
  # True only for a value prefix!/1 returns; Elzoo.RetentionErasure checks its handle with it on
  # every call.
  def quoted?(quoted), do: is_binary(quoted) and quoted =~ ~r/\A"[a-z_][a-z0-9_]{0,62}"\z/

  @doc false
  def message, do: @message
end
