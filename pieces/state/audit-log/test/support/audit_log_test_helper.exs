# SPDX-License-Identifier: Apache-2.0
sql_helper = Path.expand("durable_log_postgres_test_helper.exs", __DIR__)

sql_helper =
  if File.regular?(sql_helper),
    do: sql_helper,
    else:
      Path.expand(
        "../../../../integration/sql/test/support/durable_log_postgres_test_helper.exs",
        __DIR__
      )

Code.require_file(sql_helper)

defmodule Elzoo.AuditLog.TestRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.AuditLog.AdminRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.AuditLog.SingleTestRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.AuditLog.TransientTestRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

# The application connections: every connection runs SET ROLE to ELZOO_TEST_APP_ROLE (ELZ-285).
# verify/3 and verify/4 that expect :ok run here, never as the audit owner. A test convenience
# only: their session_user is the connected migration role, which is the audit owner, so a RESET
# ROLE on them gives back every owner right. A consumer's Store Repo logs in as the application
# role (README Needs).
defmodule Elzoo.AuditLog.AppRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.AuditLog.AppSingleRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

# An application connection whose search_path names a schema of the application role first.
defmodule Elzoo.AuditLog.ShadowRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.AuditLog.TestMigration do
  @moduledoc false
  use Ecto.Migration
  def up, do: Elzoo.AuditLog.Migration.up(:persistent_term.get({__MODULE__, :opts}))
  def down, do: Elzoo.AuditLog.Migration.down(:persistent_term.get({__MODULE__, :opts}))
end

defmodule Elzoo.AuditLog.Harness do
  @moduledoc false
  alias Ecto.Adapters.SQL
  alias Elzoo.AuditLog.AdminRepo
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{PostgresHarness, Record}

  @limits %{max_record_bytes: 64, max_batch_size: 8, max_checkpoint_bytes: 10_000}
  def limits, do: @limits

  def fold,
    do: %{
      initial: 0,
      kinds: %{"e" => :state_bearing},
      versions: [1],
      destinations: [],
      reduce: fn n, _, _, _ -> n + 1 end
    }

  @doc """
  Fail-closed target guard before any schema, role or data effect: the database named by
  ELZOO_TEST_DATABASE_URL must be the effective current_database(); if
  ELZOO_AUDIT_EXPECTED_DB is set it must name the same database.
  """
  def start!(repo, pool_size, extra \\ []) do
    url = PostgresHarness.database_url!()
    configured = url |> URI.parse() |> Map.get(:path, "") |> String.trim_leading("/")
    if configured == "", do: raise("ELZOO_TEST_DATABASE_URL names no database; refusing")

    case System.get_env("ELZOO_AUDIT_EXPECTED_DB") do
      nil -> :ok
      ^configured -> :ok
      _ -> raise "configured database differs from ELZOO_AUDIT_EXPECTED_DB; refusing"
    end

    pid =
      case repo.start_link([url: url, pool_size: pool_size, log: false] ++ extra) do
        {:ok, pid} ->
          # The module (or test) that started the Repo stops it: an idle pool must not outlive it.
          ExUnit.Callbacks.on_exit(fn ->
            try do
              Supervisor.stop(repo)
            catch
              :exit, _ -> :ok
            end
          end)

          pid

        {:error, {:already_started, pid}} ->
          pid
      end

    Process.unlink(pid)
    PostgresHarness.reachable!(repo)
    [[effective]] = SQL.query!(repo, "SELECT current_database()", [], log: false).rows
    if effective != configured, do: raise("effective database differs from configured; refusing")
    :ok
  end

  def start_admin!(test_repo) do
    case System.get_env("ELZOO_TEST_ADMIN_DATABASE_URL") do
      nil ->
        if System.get_env("GITHUB_ACTIONS") == "true",
          do: raise("ELZOO_TEST_ADMIN_DATABASE_URL is required for hosted audit ownership cases")

        :not_exercised

      url ->
        start_admin!(url, PostgresHarness.database_url!(), test_repo)
    end
  end

  defp start_admin!(url, test_url, test_repo) do
    {host, port, database} = target = admin_target!(url)
    if target != admin_target!(test_url), do: raise("audit admin and test database targets differ")

    {:ok, %URI{userinfo: userinfo}} = URI.new(url)

    {user, password} =
      case String.split(userinfo || "", ":", parts: 2) do
        [user, password] when user != "" and password != "" ->
          {URI.decode(user), URI.decode(password)}

        _ ->
          raise "ELZOO_TEST_ADMIN_DATABASE_URL must include a login and password"
      end

    options = [
      hostname: host,
      port: port,
      database: database,
      username: user,
      password: password,
      pool_size: 1,
      log: false
    ]

    case AdminRepo.start_link(options) do
      {:ok, pid} ->
        Process.unlink(pid)
        ExUnit.Callbacks.on_exit(fn -> Supervisor.stop(pid) end)

      _ ->
        raise "could not start the disposable audit admin Repo"
    end

    endpoint = "SELECT current_database(), inet_server_addr()::text, inet_server_port()"
    [[^database, address, server_port]] = query!(test_repo, endpoint).rows
    check = endpoint <> ", (SELECT rolsuper FROM pg_roles WHERE rolname = current_user)"

    case SQL.query(AdminRepo, check, [], timeout: 2_000, log: false) do
      {:ok, %{rows: [[^database, ^address, ^server_port, true]]}} ->
        :ok

      _ ->
        raise "the audit admin connection must reach the same disposable endpoint as a superuser"
    end
  end

  # Only accept direct TCP URLs: options such as socket_dir or parameters supplied in a
  # query string must not redirect either connection after comparing the targets.
  defp admin_target!(url) do
    case URI.new(url) do
      {:ok,
       %URI{
         scheme: scheme,
         host: host,
         port: port,
         path: "/" <> database,
         query: nil,
         fragment: nil
       }}
      when scheme in ["ecto", "postgres", "postgresql"] and is_binary(host) and host != "" and
             database != "" ->
        if String.contains?(database, ["/", "%"]),
          do: raise("audit database URLs must name a single database")

        {host, port || 5432, database}

      _ ->
        raise "audit ownership cases require direct PostgreSQL database URLs without options"
    end
  end

  def query!(repo, sql, params \\ []), do: SQL.query!(repo, sql, params, log: false)

  @doc "The fixed application role of ELZ-285; the test fails, not skips, when it is unset."
  def app_role! do
    role = System.get_env("ELZOO_TEST_APP_ROLE")

    if not (is_binary(role) and role =~ ~r/\A[a-z_][a-z0-9_]{0,62}\z/),
      do:
        ExUnit.Assertions.flunk(
          "ELZOO_TEST_APP_ROLE must name the application role of ELZ-285; it is unset"
        )

    role
  end

  @doc false
  # after_connect of the application Repos: SET ROLE, then the optional search_path.
  def connect(conn, role, search_path) do
    Postgrex.query!(conn, ~s(SET ROLE "#{role}"), [])
    if search_path, do: Postgrex.query!(conn, "SET search_path = #{search_path}", [])
  end

  @doc "Starts an application Repo: every connection runs SET ROLE to the application role."
  def start_app!(repo, pool_size, search_path \\ nil),
    do: start!(repo, pool_size, after_connect: {__MODULE__, :connect, [app_role!(), search_path]})

  @doc """
  The application role's grants (README Needs): USAGE on the Store schema and DML on its tables;
  USAGE on the audit schema and EXECUTE on elzoo_capture_on(), and nothing else there.
  """
  def grant_app!(repo, %{prefix: prefix, carbonite: carbonite}, opts \\ []) do
    role = Keyword.get_lazy(opts, :role, &app_role!/0)
    query!(repo, ~s(GRANT USAGE ON SCHEMA #{prefix} TO "#{role}"))

    query!(
      repo,
      ~s(GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA #{prefix} TO "#{role}")
    )

    if Keyword.get(opts, :audit, true) do
      query!(repo, ~s(GRANT USAGE ON SCHEMA #{carbonite} TO "#{role}"))
      query!(repo, ~s[GRANT EXECUTE ON FUNCTION #{carbonite}.elzoo_capture_on(text) TO "#{role}"])
    end

    :ok
  end

  @doc "Store tables in a private schema plus the audit migration in another one."
  def install!(repo, opts \\ []) do
    hex = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    prefix = "audst_" <> hex
    carbonite = "audcb_" <> hex
    query!(repo, "CREATE SCHEMA #{prefix}")
    register_schema_cleanup(opts[:cleanup_repo], prefix)
    :ok = Ecto.Migrator.up(repo, 1, Elzoo.DurableLog.TestMigration, prefix: prefix, log: false)

    if Keyword.get(opts, :audit, true) do
      query!(repo, "CREATE SCHEMA #{carbonite}")
      register_schema_cleanup(opts[:cleanup_repo], carbonite)

      migration =
        Keyword.merge(
          [store_prefix: prefix, carbonite_prefix: carbonite],
          Keyword.take(opts, [:excluded_columns])
        )

      :persistent_term.put({Elzoo.AuditLog.TestMigration, :opts}, migration)

      :ok =
        Ecto.Migrator.up(repo, 2, Elzoo.AuditLog.TestMigration, prefix: carbonite, log: false)
    end

    %{prefix: prefix, carbonite: carbonite}
  end

  defp register_schema_cleanup(nil, _schema), do: :ok

  defp register_schema_cleanup(repo, schema),
    do: ExUnit.Callbacks.on_exit(fn -> query!(repo, "DROP SCHEMA IF EXISTS #{schema} CASCADE") end)

  def drop!(repo, %{prefix: prefix, carbonite: carbonite}) do
    query!(repo, "DROP SCHEMA IF EXISTS #{prefix} CASCADE")
    query!(repo, "DROP SCHEMA IF EXISTS #{carbonite} CASCADE")
  end

  def store(repo, prefix, extra \\ []),
    do:
      Elzoo.DurableLog.Postgres.store(
        repo,
        [prefix: prefix, fold: fold(), limits: @limits] ++ extra
      )

  def row(stream, sequence, nonce \\ nil, payload \\ nil) do
    r = %Record{
      stream: stream,
      sequence: sequence,
      kind: "e",
      schema_version: 1,
      payload: payload || "secret-#{sequence}",
      nonce: nonce || :crypto.strong_rand_bytes(16)
    }

    %{r | digest: Log.digest(r)}
  end

  @doc "Every captured change, oldest first: [meta, op, table_pk, data]."
  def changes(repo, carbonite),
    do:
      query!(
        repo,
        "SELECT t.meta, c.op, c.table_pk, c.data FROM #{carbonite}.transactions t JOIN #{carbonite}.changes c ON c.transaction_id = t.id ORDER BY c.id"
      ).rows

  def transactions(repo, carbonite),
    do: hd(hd(query!(repo, "SELECT count(*) FROM #{carbonite}.transactions").rows))

  def records(repo, prefix),
    do: hd(hd(query!(repo, "SELECT count(*) FROM #{prefix}.elzoo_log_records").rows))

  def setting(repo),
    do:
      hd(
        hd(
          query!(repo, "SELECT coalesce(current_setting($1, true), '')", [
            Elzoo.AuditLog.Store.setting()
          ]).rows
        )
      )

  @doc "Whether the connected role may create roles (superuser or CREATEROLE)."
  def role_capable?(repo),
    do:
      query!(repo, "SELECT rolsuper OR rolcreaterole FROM pg_roles WHERE rolname = current_user").rows ==
        [[true]]

  def superuser?(repo),
    do: query!(repo, "SELECT rolsuper FROM pg_roles WHERE rolname = current_user").rows == [[true]]

  def refused?(reply), do: match?({:indeterminate, %{cause: :unavailable}}, reply)
end
