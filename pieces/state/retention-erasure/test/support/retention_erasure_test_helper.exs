# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RetentionErasure.AdminRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.TestRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.LogRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.DownRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.IdleRepo do
  # Never started: every call on it raises.
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.RepeatableRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.ScopedAdminRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.AppRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.AppRepeatableRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.AppLogRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.SuperRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.ScopedDownRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.DynamicAppRepo do
  # Never started under its default module name: only reachable via put_dynamic_repo/1.
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.RetentionErasure.TestMigration do
  @moduledoc false
  use Ecto.Migration

  # The Piece's DDL as a consumer migration calls it, in the test's random schema.
  def up, do: Elzoo.RetentionErasure.Migration.install(:persistent_term.get({__MODULE__, :prefix}))
end

defmodule Elzoo.RetentionErasure.ScopedTestMigration do
  @moduledoc false
  use Ecto.Migration

  def up do
    Elzoo.RetentionErasure.Migration.install_scoped(:persistent_term.get({__MODULE__, :prefix}))
  end
end

defmodule Elzoo.RetentionErasure.TenantReadersOnlyMigration do
  @moduledoc false
  use Ecto.Migration

  def up do
    Elzoo.TenantIsolation.Migration.install(:persistent_term.get({__MODULE__, :prefix}))
  end
end

defmodule Elzoo.RetentionErasure.Harness do
  @moduledoc false
  alias Ecto.Adapters.SQL

  @doc """
  Fail-closed target guard before any schema or data effect: ELZOO_TEST_DATABASE_URL must name a
  database, and that database must be the effective current_database().
  """
  def url! do
    url =
      System.get_env("ELZOO_TEST_DATABASE_URL") ||
        raise "ELZOO_TEST_DATABASE_URL is required; tests fail closed"

    if url |> URI.parse() |> Map.get(:path, "") |> to_string() |> String.trim_leading("/") == "",
      do: raise("ELZOO_TEST_DATABASE_URL names no database; refusing")

    url
  end

  @doc "Non-owner, non-BYPASSRLS application role; fails closed if unset or malformed."
  def app_role! do
    role =
      System.get_env("ELZOO_TEST_APP_ROLE") ||
        raise "ELZOO_TEST_APP_ROLE is required; tests fail closed"

    if role =~ ~r/\A[a-z_][a-z0-9_]{0,62}\z/,
      do: role,
      else: raise("ELZOO_TEST_APP_ROLE is not a plain identifier; refusing")
  end

  def start!(repo, opts) do
    start_with_url!(repo, url!(), opts)
  end

  def start_app!(repo, role, opts \\ [], settings \\ []) do
    start!(
      repo,
      Keyword.put(opts, :after_connect, {__MODULE__, :connect, [role, settings]})
    )
  end

  @doc """
  Start a superuser Repo from ELZOO_TEST_ADMIN_DATABASE_URL when set (failing closed if the
  target database differs from ELZOO_TEST_DATABASE_URL). Returns `{:ok, pid}` or
  `:not_configured` when unset outside GitHub Actions.
  """
  def start_super!(repo, opts \\ []) do
    case System.get_env("ELZOO_TEST_ADMIN_DATABASE_URL") do
      nil ->
        if System.get_env("GITHUB_ACTIONS") == "true",
          do: raise("ELZOO_TEST_ADMIN_DATABASE_URL is required in hosted CI; tests fail closed")

        :not_configured

      admin_url ->
        test_db =
          url!() |> URI.parse() |> Map.get(:path, "") |> to_string() |> String.trim_leading("/")

        admin_db =
          admin_url |> URI.parse() |> Map.get(:path, "") |> to_string() |> String.trim_leading("/")

        if admin_db == "" or admin_db != test_db,
          do: raise("ELZOO_TEST_ADMIN_DATABASE_URL database target differs; refusing")

        {:ok, start_with_url!(repo, admin_url, opts)}
    end
  end

  defp start_with_url!(repo, url, opts) do
    configured = url |> URI.parse() |> Map.fetch!(:path) |> String.trim_leading("/")
    {:ok, pid} = repo.start_link([url: url] ++ Keyword.merge([log: false], opts))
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

  @doc "after_connect callback for application role connections: SET ROLE, then optional SQL."
  def connect(conn, role, settings \\ []) do
    Postgrex.query!(conn, ~s(SET ROLE "#{role}"), [])
    for sql <- settings, do: Postgrex.query!(conn, sql, [])
    :ok
  end

  @doc "Verify `repo` runs as non-owner, non-superuser, non-BYPASSRLS `role`."
  def role_guard!(repo, role) do
    [[current, session, super?, bypass?, member?]] =
      query!(
        repo,
        """
        SELECT current_user, session_user, r.rolsuper, r.rolbypassrls,
               pg_has_role(current_user, session_user, 'MEMBER')
        FROM pg_catalog.pg_roles r
        WHERE r.rolname = current_user
        """
      ).rows

    unless current == role and current != session and super? == false and bypass? == false and
             member? == false do
      raise "role guard failed: expected non-owner non-bypass role #{role}"
    end

    :ok
  end

  def query!(repo, sql, params \\ []), do: SQL.query!(repo, sql, params, log: false)

  @doc "A random schema holding the three legacy vault tables."
  def install!(repo) do
    prefix = create_schema!(repo, "elz279_")
    run_legacy_migration!(repo, prefix)
    prefix
  end

  @doc "Create a random disposable schema with the given prefix tag."
  def create_schema!(repo, tag \\ "elzsc_") do
    prefix = tag <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    query!(repo, ~s(CREATE SCHEMA "#{prefix}"))
    prefix
  end

  def run_legacy_migration!(repo, prefix, version \\ 1) do
    :persistent_term.put({Elzoo.RetentionErasure.TestMigration, :prefix}, prefix)

    :ok =
      Ecto.Migrator.up(repo, version, Elzoo.RetentionErasure.TestMigration,
        prefix: prefix,
        log: false
      )
  end

  def run_scoped_migration!(repo, prefix, version \\ 1) do
    :persistent_term.put({Elzoo.RetentionErasure.ScopedTestMigration, :prefix}, prefix)

    Ecto.Migrator.up(repo, version, Elzoo.RetentionErasure.ScopedTestMigration,
      prefix: prefix,
      log: false
    )
  end

  def run_readers_only_migration!(repo, prefix, version \\ 1) do
    :persistent_term.put({Elzoo.RetentionErasure.TenantReadersOnlyMigration, :prefix}, prefix)

    :ok =
      Ecto.Migrator.up(repo, version, Elzoo.RetentionErasure.TenantReadersOnlyMigration,
        prefix: prefix,
        log: false
      )
  end

  @doc "Least-privilege grants for the three tenant-scoped vault tables."
  def grant_scoped!(repo, prefix, role) do
    query!(repo, ~s(GRANT USAGE ON SCHEMA "#{prefix}" TO "#{role}"))
    query!(repo, ~s(GRANT SELECT, INSERT, UPDATE ON "#{prefix}".elzoo_vault_subjects TO "#{role}"))

    query!(
      repo,
      ~s(GRANT SELECT, INSERT, DELETE ON "#{prefix}".elzoo_vault_keys, "#{prefix}".elzoo_vault_entries TO "#{role}")
    )

    :ok
  end

  @doc "A random schema holding the three Format-2 tenant-scoped vault tables with grants."
  def install_scoped!(repo, role) do
    prefix = create_schema!(repo, "elzsc_")
    :ok = run_scoped_migration!(repo, prefix, 1)
    grant_scoped!(repo, prefix, role)
    prefix
  end

  def drop!(repo, prefix), do: query!(repo, ~s(DROP SCHEMA IF EXISTS "#{prefix}" CASCADE))
end

defmodule Elzoo.RetentionErasure.TestKek do
  @moduledoc false
  # The host's KEK store for one test: versions => 32 bytes, the current version and a log of
  # every Need call. A destroyed version answers {:error, :not_found}.
  alias Elzoo.Secrets.Credential

  def start!(versions \\ 1..1) do
    keys = Map.new(versions, &{&1, :crypto.strong_rand_bytes(32)})
    {:ok, pid} = Agent.start(fn -> %{keys: keys, current: Enum.max(versions), calls: []} end)
    ExUnit.Callbacks.on_exit(fn -> Agent.stop(pid) end)
    pid
  end

  def need(kek), do: fn arg -> answer(kek, arg) end

  @doc "A Need that reports each call to `test` and waits for `:release` before answering."
  def gated(kek, test) do
    fn arg ->
      send(test, {:kek_called, self(), arg})

      receive do
        :release -> answer(kek, arg)
      end
    end
  end

  def answer(kek, arg) do
    Agent.get_and_update(kek, fn s ->
      version = if arg == :current, do: s.current, else: arg

      reply =
        case s.keys do
          %{^version => bytes} -> {:ok, credential(bytes, version)}
          _ -> {:error, :not_found}
        end

      {reply, %{s | calls: [arg | s.calls]}}
    end)
  end

  def rotate(kek, new_version) do
    Agent.update(kek, fn s ->
      %{s | keys: Map.put(s.keys, new_version, :crypto.strong_rand_bytes(32)), current: new_version}
    end)
  end

  def calls(kek), do: Agent.get(kek, &Enum.reverse(&1.calls))
  def bytes(kek, version), do: Agent.get(kek, & &1.keys[version])
  def destroy(kek, version), do: Agent.update(kek, &%{&1 | keys: Map.delete(&1.keys, version)})

  def credential(bytes, version),
    do: %Credential{value: bytes, version: version, expires_at_unix_ms: 0}
end
