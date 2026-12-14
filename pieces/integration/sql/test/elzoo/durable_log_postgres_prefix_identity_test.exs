# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/durable_log_postgres_test_helper.exs", __DIR__)

defmodule Elzoo.DurableLog.TestPrefixIdentityMigration do
  use Ecto.Migration
  alias Elzoo.DurableLog.Postgres.PrefixIdentityMigration

  def role, do: System.fetch_env!("ELZOO_TEST_APP_ROLE")
  def up, do: PrefixIdentityMigration.up(role())
  def down, do: PrefixIdentityMigration.down()
end

defmodule Elzoo.DurableLog.FailingPrefixIdentityMigration do
  use Ecto.Migration
  alias Elzoo.DurableLog.TestPrefixIdentityMigration

  def up do
    TestPrefixIdentityMigration.up()
    execute("SELECT 1 / 0")
  end
end

defmodule Elzoo.DurableLog.RolePrefixIdentityMigration do
  use Ecto.Migration
  alias Elzoo.DurableLog.Postgres.PrefixIdentityMigration

  def runtime_role(prefix), do: prefix <> "_runtime"
  def up, do: PrefixIdentityMigration.up(runtime_role(prefix()))
end

defmodule Elzoo.DurableLog.HostileSearchPathPrefixIdentityMigration do
  use Ecto.Migration
  alias Ecto.Adapters.SQL
  alias Elzoo.DurableLog.Postgres
  alias Elzoo.DurableLog.Postgres.PrefixIdentityMigration

  def up do
    hostile = Postgres.identifier(prefix() <> "_hostile")
    execute("SET LOCAL search_path = #{hostile}, pg_catalog")

    execute(fn ->
      path =
        SQL.query!(repo(), "SELECT pg_catalog.current_setting('search_path')", [], log: false).rows

      Process.put(:prefix_identity_search_path_before, path)
    end)

    PrefixIdentityMigration.up(System.fetch_env!("ELZOO_TEST_APP_ROLE"))

    execute(fn ->
      path =
        SQL.query!(repo(), "SELECT pg_catalog.current_setting('search_path')", [], log: false).rows

      if path != Process.get(:prefix_identity_search_path_before) do
        raise "PrefixIdentityMigration.up/1 mutated caller search_path inside DDL tx"
      end
    end)
  end
end

defmodule Elzoo.DurableLog.HostileRolePrefixIdentityMigration do
  use Ecto.Migration
  alias Elzoo.DurableLog.Postgres
  alias Elzoo.DurableLog.Postgres.PrefixIdentityMigration
  alias Elzoo.DurableLog.RolePrefixIdentityMigration

  def up do
    hostile = Postgres.identifier(prefix() <> "_hostile_admin")
    execute("SET LOCAL search_path = #{hostile}, pg_catalog")
    PrefixIdentityMigration.up(RolePrefixIdentityMigration.runtime_role(prefix()))
  end
end

defmodule Elzoo.DurableLog.PostgresPrefixIdentityTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL
  alias Elzoo.DurableLog, as: Log

  alias Elzoo.DurableLog.{
    Codec,
    FailingPrefixIdentityMigration,
    Postgres,
    PostgresHarness,
    Record,
    TestMigration,
    TestPrefixIdentityMigration,
    TestRepo
  }

  @fold %{
    initial: 0,
    kinds: %{"added" => :state_bearing},
    versions: [1],
    destinations: [],
    reduce: nil
  }

  def reduce(n, _, _, _), do: n + 1

  setup_all do
    {:ok, repo} =
      TestRepo.start_link(url: PostgresHarness.database_url!(), pool_size: 5, log: false)

    Process.unlink(repo)
    on_exit(fn -> Supervisor.stop(repo) end)
    PostgresHarness.reachable!(TestRepo)
    :ok
  end

  setup do
    prefix = "elzoo$elzoo$_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    schema = Postgres.identifier(prefix)
    role = Postgres.identifier(TestPrefixIdentityMigration.role())
    sql("CREATE SCHEMA #{schema}")
    on_exit(fn -> sql("DROP SCHEMA IF EXISTS #{schema} CASCADE") end)
    :ok = Ecto.Migrator.up(TestRepo, 1, TestMigration, prefix: prefix, log: false)
    sql("GRANT USAGE ON SCHEMA #{schema} TO #{role}")
    sql("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA #{schema} TO #{role}")
    %{prefix: prefix, schema: schema, role: role, store: store(prefix)}
  end

  test "migration is optional, isolated, atomic, and never revives the old identity", c do
    append(c.store, "pg", 0, 1)
    assert {:error, :prefix_identity_unsupported} = attested(c.store)
    assert {:ok, [_], %{revision: 1}} = Log.read(c.store, "pg", 1, 1)

    assert_raise Postgrex.Error, fn -> migrate(c, FailingPrefixIdentityMigration) end
    assert {:error, :prefix_identity_unsupported} = attested(c.store)

    assert [[nil, nil]] =
             sql("SELECT to_regclass($1), to_regprocedure($2)", [
               c.schema <> ".elzoo_log_prefix_identity",
               c.schema <> ".elzoo_log_bump_prefix_identity()"
             ]).rows

    sql("GRANT CREATE ON SCHEMA #{c.schema} TO #{c.role}")

    assert_raise RuntimeError, ~r/runtime role has privileges/, fn -> migrate(c) end
    assert {:error, :prefix_identity_unsupported} = attested(c.store)
    sql("REVOKE CREATE ON SCHEMA #{c.schema} FROM #{c.role}")

    migrate(c)
    assert {:ok, [record], head, first} = attested(c.store)

    assert {:ok, {:error, :caller_transaction}} =
             TestRepo.transaction(fn -> attested(c.store) end)

    other_prefix = c.prefix <> "_other"
    other_schema = Postgres.identifier(other_prefix)
    sql("CREATE SCHEMA #{other_schema}")

    try do
      :ok = Ecto.Migrator.up(TestRepo, 1, TestMigration, prefix: other_prefix, log: false)
      assert {:error, :prefix_identity_unsupported} = attested(store(other_prefix))
    after
      sql("DROP SCHEMA #{other_schema} CASCADE")
    end

    assert :ok =
             Ecto.Migrator.down(TestRepo, 2, TestPrefixIdentityMigration,
               prefix: c.prefix,
               log: false
             )

    assert {:error, :prefix_identity_unsupported} = attested(c.store)
    migrate(c)
    assert {:ok, [^record], ^head, second} = attested(c.store)
    refute first == second
  end

  if System.get_env("ELZOO_TEST_ADMIN_DATABASE_URL") do
    alias Elzoo.DurableLog.RolePrefixIdentityMigration

    test "migration refuses unsafe role attributes and effective grants", c do
      admin_url = System.fetch_env!("ELZOO_TEST_ADMIN_DATABASE_URL")
      assert database_endpoint(admin_url) == database_endpoint(PostgresHarness.database_url!())

      {:ok, admin} =
        TestRepo.start_link(
          name: nil,
          url: admin_url,
          pool_size: 1,
          log: false
        )

      runtime_name = RolePrefixIdentityMigration.runtime_role(c.prefix)
      grant_name = c.prefix <> "_grants"
      runtime = Postgres.identifier(runtime_name)
      granted = Postgres.identifier(grant_name)
      admin_sql = fn statement -> SQL.query!(admin, statement, [], log: false) end

      assert %{rows: [[true]]} =
               admin_sql.("SELECT rolsuper FROM pg_roles WHERE rolname = current_user")

      try do
        admin_sql.("CREATE ROLE #{runtime}")
        admin_sql.("CREATE ROLE #{granted}")
        sql("GRANT TRIGGER ON #{records(c)} TO #{granted}")

        for {inherit, set} <- [{true, false}, {false, true}] do
          admin_sql.("GRANT #{granted} TO #{runtime} WITH INHERIT #{inherit}, SET #{set}")

          assert [[^inherit, ^set, ^inherit]] =
                   sql(
                     """
                     SELECT pg_has_role($1, $2, 'USAGE'), pg_has_role($1, $2, 'SET'),
                            has_table_privilege($1, $3, 'TRIGGER')
                     """,
                     [runtime_name, grant_name, records(c)]
                   ).rows

          assert_unsafe_role(c)
        end

        sql("REVOKE TRIGGER ON #{records(c)} FROM #{granted}")

        for role <- [runtime, granted] do
          admin_sql.("ALTER ROLE #{role} CREATEROLE")
          assert_unsafe_role(c)
          admin_sql.("ALTER ROLE #{role} NOCREATEROLE")
        end

        # Hostile search_path shadowing pg_roles, privilege functions, and =(oid, oid) must not hide SUPERUSER.
        hostile_schema = Postgres.identifier(c.prefix <> "_hostile_admin")
        sql("CREATE SCHEMA #{hostile_schema}")

        try do
          install_hostile_catalog_shadows(hostile_schema)
          admin_sql.("ALTER ROLE #{runtime} SUPERUSER")

          assert_raise RuntimeError, ~r/runtime role has privileges/, fn ->
            Ecto.Migrator.up(TestRepo, 2, Elzoo.DurableLog.HostileRolePrefixIdentityMigration,
              prefix: c.prefix,
              log: false
            )
          end
        after
          admin_sql.("ALTER ROLE #{runtime} NOSUPERUSER")
          sql("DROP SCHEMA IF EXISTS #{hostile_schema} CASCADE")
        end

        assert :ok = migrate(c, RolePrefixIdentityMigration)
      after
        sql("DROP SCHEMA #{c.schema} CASCADE")
        admin_sql.("DROP ROLE IF EXISTS #{runtime}, #{granted}")
        Supervisor.stop(admin)
      end

      IO.puts("ELZOO SQL ELZ-568 prefix identity administrator scenarios ADMIN READY")
    end

    defp database_endpoint(url) do
      uri = URI.parse(url)
      {uri.host, uri.port || 5432, uri.path}
    end

    defp assert_unsafe_role(c) do
      assert_raise RuntimeError, ~r/runtime role has privileges/, fn ->
        migrate(c, RolePrefixIdentityMigration)
      end
    end
  else
    IO.puts(
      "ELZOO SQL ELZ-568 prefix identity NOT EXERCISED: ELZOO_TEST_ADMIN_DATABASE_URL is unset"
    )
  end

  test "runtime role keeps its Store operations and cannot bypass invalidation", c do
    sql("GRANT TRIGGER ON #{records(c)} TO #{c.role}")
    assert_raise RuntimeError, ~r/runtime role has privileges/, fn -> migrate(c) end
    sql("REVOKE TRIGGER ON #{records(c)} FROM #{c.role}")
    migrate(c)

    trigger_fun = c.schema <> ".test_runtime_trigger()"

    sql("""
    CREATE FUNCTION #{trigger_fun} RETURNS trigger LANGUAGE plpgsql
    AS $$ BEGIN RETURN NULL; END; $$
    """)

    sql("GRANT EXECUTE ON FUNCTION #{trigger_fun} TO #{c.role}")

    as_role(c, fn ->
      append(c.store, "pg", 0, 2)
      assert {:ok, [row], _, old} = attested(c.store)
      assert {:ok, [^row], _} = Log.read(c.store, "pg", 1, 1)
      assert {:committed, 1} = Postgres.put_checkpoint(c.store, checkpoint(row))
      assert {:committed, 1} = Postgres.retain(c.store, "pg", 0, 1, <<19::128>>)
      assert {:error, {:pruned, 1}} = Log.read(c.store, "pg", 1, 1)
      assert {:error, {:pruned, 1}} = attested(c.store)
      assert {:ok, [_], %{low_water: 1}, changed} = attested(c.store, 2)
      refute changed == old

      assert [[false, false, false, false, true]] =
               sql(
                 """
                 SELECT pg_has_role(current_user, session_user, 'MEMBER'),
                        has_schema_privilege(current_user, $1, 'CREATE'),
                        has_parameter_privilege(current_user, 'session_replication_role', 'SET'),
                        has_function_privilege(current_user, $2, 'EXECUTE'),
                        has_function_privilege(current_user, $3, 'EXECUTE')
                 """,
                 [c.prefix, c.schema <> ".elzoo_log_bump_prefix_identity()", trigger_fun]
               ).rows

      for statement <- [
            "UPDATE #{c.schema}.elzoo_log_prefix_identity SET generation = 0",
            "UPDATE #{c.schema}.elzoo_log_stream_prefix_identity SET generation = 0",
            "TRUNCATE #{c.schema}.elzoo_log_records, #{c.schema}.elzoo_outbox",
            "ALTER TABLE #{c.schema}.elzoo_log_records DISABLE TRIGGER elzoo_log_prefix_identity_update",
            "ALTER TABLE #{c.schema}.elzoo_log_records DISABLE TRIGGER elzoo_log_prefix_identity_delete",
            "ALTER TABLE #{c.schema}.elzoo_log_records DISABLE TRIGGER elzoo_log_prefix_identity_truncate",
            "CREATE TRIGGER extra AFTER UPDATE ON #{records(c)} FOR EACH STATEMENT EXECUTE FUNCTION #{trigger_fun}",
            "CREATE OR REPLACE TRIGGER elzoo_log_prefix_identity_update AFTER UPDATE ON #{records(c)} FOR EACH STATEMENT EXECUTE FUNCTION #{trigger_fun}",
            "SET session_replication_role = replica"
          ] do
        assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
                 SQL.query(TestRepo, statement, [], log: false)
      end
    end)

    sql("REVOKE SELECT ON #{c.schema}.elzoo_log_prefix_identity FROM #{c.role}")
    as_role(c, fn -> assert {:error, :unavailable} = attested(c.store, 2) end)
  end

  test "an unchanged head does not hide replacement", c do
    migrate(c)
    append(c.store, "pg", 0, 1)
    assert {:ok, [first], _, identity} = attested(c.store)
    append(c.store, "pg", 1, 1)

    assert {:ok, [%{sequence: 2}], %{revision: 2, low_water: 0} = head, ^identity} =
             attested(c.store, 2)

    updated = %{first | payload: "rewritten"}
    replace(c, updated)
    assert {:ok, [], ^head, changed} = attested(c.store, 3)
    refute identity == changed
    assert {:ok, [%{payload: "rewritten"}], ^head, ^changed} = attested(c.store)
  end

  test "an unchanged head does not hide removal or subsequent reinsertion", c do
    migrate(c)
    append(c.store, "pg", 0, 2)
    assert {:ok, [row], head, before} = attested(c.store)
    sql("DELETE FROM #{records(c)} WHERE stream = 'pg' AND sequence = 1")
    assert {:ok, [], ^head, removed} = attested(c.store, 3)
    refute before == removed

    insert(c, row)
    assert {:ok, [], ^head, reinserted} = attested(c.store, 3)
    refute before == reinserted
  end

  test "upsert and row moves invalidate identity and rollback preserves it", c do
    migrate(c)
    append(c.store, "pg", 0, 2)
    assert {:ok, [row], head, first} = attested(c.store)

    changed = %{row | payload: "upserted"}

    insert(
      c,
      changed,
      "ON CONFLICT (stream, sequence) DO UPDATE SET payload = EXCLUDED.payload, digest = EXCLUDED.digest"
    )

    assert {:ok, [upserted], ^head, second} = attested(c.store)
    refute first == second
    assert upserted.payload == "upserted"

    moved = %{upserted | stream: "other", sequence: 7}

    sql(
      "UPDATE #{records(c)} SET stream = 'other', sequence = 7, digest = $1 WHERE stream = 'pg' AND sequence = 1",
      [Log.digest(moved)]
    )

    assert {:ok, [], ^head, third} = attested(c.store, 3)
    refute second == third

    assert {:error, :roll_back} =
             TestRepo.transaction(fn ->
               sql("DELETE FROM #{records(c)} WHERE stream = 'pg' AND sequence = 2")
               TestRepo.rollback(:roll_back)
             end)

    assert {:ok, [_], ^head, ^third} = attested(c.store, 2)
  end

  test "an invalid marker or failed increment aborts the row mutation", c do
    migrate(c)
    append(c.store, "pg", 0, 1)
    assert {:ok, [row], public_head, identity} = attested(c.store)
    assert {:ok, [^row], raw_head} = Postgres.read(c.store, "pg", 1, 1)
    marker = c.schema <> ".elzoo_log_prefix_identity"
    stream_marker = c.schema <> ".elzoo_log_stream_prefix_identity"

    sql("ALTER TABLE #{stream_marker} ADD CHECK (generation = 0)")
    assert {:error, %Postgrex.Error{}} = SQL.query(TestRepo, delete_first(c), [], log: false)
    assert {:ok, [^row], ^public_head, ^identity} = attested(c.store)

    sql("ALTER TABLE #{marker} ADD CHECK (generation = 0)")

    assert {:error, %Postgrex.Error{}} =
             SQL.query(TestRepo, "TRUNCATE #{records(c)}, #{c.schema}.elzoo_outbox", [], log: false)

    assert {:ok, [^row], ^public_head, ^identity} = attested(c.store)

    sql("DELETE FROM #{marker}")
    assert {:error, :malformed} = attested(c.store)
    assert {:error, %Postgrex.Error{}} = SQL.query(TestRepo, delete_first(c), [], log: false)
    assert {:ok, [^row], ^raw_head} = Postgres.read(c.store, "pg", 1, 1)
    sql("DROP TABLE #{marker}")
    assert {:error, :malformed} = attested(c.store)
  end

  test "concurrent mutations on distinct streams do not block; same-stream mutations publish distinct identities",
       c do
    migrate(c)
    append(c.store, "pg", 0, 2)
    append(c.store, "other", 0, 1)
    assert {:ok, _, head, initial} = attested(c.store)
    parent = self()

    # Cross-stream isolation: holding a mutation on "pg" does not block "other",
    # and committing a mutation on "other" does not invalidate "pg"'s prefix identity.
    first =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          pid = backend()
          send(parent, {:mutating, "pg", pid})
          sql("UPDATE #{records(c)} SET payload = 'mutated' WHERE stream = 'pg' AND sequence = 1")
          send(parent, {:mutated, "pg", self(), pid})

          receive do
            :commit -> :ok
          after
            10_000 -> raise "mutation was not released"
          end
        end)
      end)

    assert_receive {:mutated, "pg", first_pid, first_backend}, 5_000
    other_tx = Task.async(fn -> hold_mutation(c, "other", parent) end)
    assert_receive {:mutated, "other", other_pid, _other_backend}, 5_000
    send(other_pid, :commit)
    assert {:ok, :ok} = Task.await(other_tx)
    assert {:ok, [], ^head, ^initial} = attested(c.store, 3)

    # Same-stream serialization: a second mutation on "pg" (disjoint sequence 2)
    # serializes on "pg"'s stream marker row and publishes a second distinct identity.
    second =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          pid = backend()
          send(parent, {:mutating, "pg-2", pid})
          sql("UPDATE #{records(c)} SET payload = 'mutated-2' WHERE stream = 'pg' AND sequence = 2")
          send(parent, {:mutated, "pg-2", self(), pid})

          receive do
            :commit -> :ok
          after
            10_000 -> raise "mutation was not released"
          end
        end)
      end)

    assert_receive {:mutating, "pg-2", second_backend}, 5_000
    assert observe_block(second, second_backend, first_backend, 500) == :blocked
    send(first_pid, :commit)
    assert {:ok, :ok} = Task.await(first)
    assert_receive {:mutated, "pg-2", second_pid, ^second_backend}, 5_000
    assert {:ok, [], ^head, observed_first} = attested(c.store, 3)
    send(second_pid, :commit)
    assert {:ok, :ok} = Task.await(second)
    assert {:ok, [], ^head, observed_second} = attested(c.store, 3)
    assert length(Enum.uniq([initial, observed_first, observed_second])) == 3
  end

  test "identity and page share a snapshot across a concurrent UPDATE", c do
    migrate(c)
    append(c.store, "pg", 0, 1)
    assert {:ok, [row], head, original} = attested(c.store)
    parent = self()
    reader = Task.async(fn -> attested(held_reader(c, parent)) end)
    assert_receive {:reader_held, pid, _backend}, 5_000

    replace(c, %{row | payload: "rewritten"})
    send(pid, :continue)
    assert {:ok, [^row], ^head, ^original} = Task.await(reader)
    assert {:ok, [%{payload: "rewritten"}], ^head, changed} = attested(c.store)
    refute original == changed
  end

  test "TRUNCATE cannot pair an old identity with a new empty page", c do
    migrate(c)
    append(c.store, "pg", 0, 1)
    assert {:ok, [row], head, original} = attested(c.store)
    parent = self()
    reader = Task.async(fn -> attested(held_reader(c, parent)) end)
    assert_receive {:reader_held, reader_pid, reader_backend}, 5_000

    writer =
      Task.async(fn ->
        TestRepo.checkout(fn ->
          send(parent, {:truncating, backend()})
          sql("TRUNCATE #{records(c)}, #{c.schema}.elzoo_outbox")
          :ok
        end)
      end)

    assert_receive {:truncating, writer_backend}, 5_000
    observed = observe_block(writer, writer_backend, reader_backend, 500)
    send(reader_pid, :continue)
    assert {:ok, [^row], ^head, ^original} = Task.await(reader)
    assert observed == :blocked
    assert :ok = Task.await(writer)
    assert {:ok, [], ^head, updated} = attested(c.store)
    refute original == updated
  end

  test "above-head probes use a range query and expose physical tail rows", c do
    migrate(c)
    append(c.store, "pg", 0, 1)
    {small, _} = queries(c, 2)
    for expected <- 1..2049//256, do: append(c.store, "pg", expected, 256)
    {:ok, %{revision: revision}} = Postgres.head(c.store, "pg")
    sql("ANALYZE #{records(c)}")
    {large, page_sql} = queries(c, revision + 1)
    assert small == large
    from = revision + 1
    [[[%{"Plan" => plan}]]] = sql("EXPLAIN (FORMAT JSON) #{page_sql}", ["pg", from, 1]).rows
    assert sequence_index_bound?(plan, from), "sequence bound missing from #{inspect(plan)}"

    insert(c, record("pg", revision + 1, <<91::128>>))
    assert {:ok, [%{sequence: tail}], %{revision: ^revision}, _} = attested(c.store, revision + 1)
    assert tail == revision + 1
  end

  # Each history has a fresh stream. Only one history mutates the schema-wide
  # prefix identity at a time. A replay therefore needs no previous history.
  @append_events [
    :batch,
    :wrong_revision,
    :lost_reply,
    :rollback,
    :cas_commit,
    :cas_abort,
    :precommit_commit,
    :precommit_abort
  ]
  @prefix_events [:replace, :undo_replace, :remove, :restore, :reader_first, :writer_first, :retain]

  @tag :postgres_history
  @tag timeout: 120_000
  test "ELZ-606 bounded histories of atomic appends and guarded reads", c do
    :ok = migrate(c)

    :ok =
      Ecto.Migrator.up(TestRepo, 3, Elzoo.DurableLog.TestLookupMigration,
        prefix: c.prefix,
        log: false
      )

    controller = start_supervised!(PostgresHarness)
    fold = %{@fold | reduce: &reduce/4, destinations: ["sink"]}
    limits = %{max_record_bytes: 64, max_batch_size: 8, max_checkpoint_bytes: 10_000}

    c =
      Map.merge(c, %{
        writer: PostgresHarness.attach(TestRepo, c.prefix, fold, limits, controller),
        controller: controller
      })

    seed = String.to_integer(System.get_env("ELZOO_SQL_SEED", "606"))
    soak = System.get_env("ELZOO_SQL_SOAK") == "1"
    started = System.monotonic_time(:millisecond)

    suites = [
      {"append", @append_events, &append_history/2},
      {"prefix", @prefix_events, &prefix_history/2}
    ]

    {histories, commands} =
      Enum.reduce(suites, {0, 0}, fn {name, events, run}, {histories, commands} ->
        :rand.seed(:exsss, {606, seed, length(events)})

        traces =
          case System.get_env("ELZOO_SQL_REPLAY") do
            nil ->
              {count, depth} = if soak, do: {24, 12}, else: {4, 6}

              Enum.map(events, &[&1]) ++
                for(a <- events, b <- events, do: [a, b]) ++
                for _ <- 1..count, do: for(_ <- 1..depth, do: Enum.random(events))

            replay ->
              [domain, steps] = String.split(replay, "/", parts: 2)
              if domain not in ["append", "prefix"], do: flunk("unknown replay domain")

              if domain == name do
                [
                  Enum.map(String.split(steps, ",", trim: true), fn step ->
                    Enum.find(events, &(Atom.to_string(&1) == step)) ||
                      flunk("unknown event #{step}")
                  end)
                ]
              else
                []
              end
          end

        Enum.each(traces, fn trace ->
          attempt = fn steps ->
            stream = "history-" <> Integer.to_string(System.unique_integer([:positive]))

            try do
              run.(Map.put(c, :stream, stream), steps)
              :ok
            catch
              {:invariant, _, _, _} = failure -> failure
            after
              PostgresHarness.cleanup(controller)
            end
          end

          case attempt.(trace) do
            :ok ->
              :ok

            {:invariant, invariant, _, _} ->
              minimal = shrink_history(trace, invariant, attempt)
              {:invariant, ^invariant, expected, observed} = attempt.(minimal)

              flunk(
                "seed=#{seed} invariant=#{invariant} minimal=#{inspect(minimal)} " <>
                  "expected=#{inspect(expected)} observed=#{inspect(observed)}\n" <>
                  "ELZOO_SQL_SEED=#{seed} ELZOO_SQL_REPLAY=#{name}/#{Enum.join(minimal, ",")} " <>
                  "mix test --only postgres_history pieces/integration/sql/test/elzoo/durable_log_postgres_prefix_identity_test.exs"
              )
          end
        end)

        {histories + length(traces), commands + Enum.sum(Enum.map(traces, &length/1))}
      end)

    IO.puts(
      "ELZOO PostgreSQL histories seed=#{seed} histories=#{histories} commands=#{commands} elapsed_ms=#{System.monotonic_time(:millisecond) - started}"
    )
  end

  defp shrink_history(trace, invariant, run) do
    smaller =
      trace
      |> Enum.with_index()
      |> Enum.find_value(fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:invariant, ^invariant, _, _}, run.(candidate)), do: candidate
      end)

    if smaller, do: shrink_history(smaller, invariant, run), else: trace
  end

  defp expect(_invariant, same, same), do: :ok
  defp expect(invariant, expected, observed), do: throw({:invariant, invariant, expected, observed})

  # A committed batch contributes two keyed rows and one pending effect.
  # Competing requests have distinct bytes even at the same expected version.
  defp batch(stream, expected, attempt) do
    nonce = <<attempt::128>>

    rows =
      for seq <- (expected + 1)..(expected + 2) do
        row = record(stream, seq, nonce)
        Map.put(row, :lookup_key, "k-#{attempt}-#{seq}")
      end

    {rows, Elzoo.Outbox.new(stream, expected + 2, 1, "sink", "send-#{attempt}", nonce)}
  end

  defp issue_batch(c, expected, {rows, item}),
    do: Postgres.append(c.writer, c.stream, expected, rows, [item])

  defp append_history(c, steps) do
    Enum.reduce(Enum.with_index(steps, 1), {[], []}, fn {event, index}, {committed, probes} ->
      revision = 2 * length(committed)

      expected =
        if event == :wrong_revision,
          do: if(revision == 0, do: 1, else: revision - 1),
          else: revision

      a = batch(c.stream, expected, 2 * index)
      b = batch(c.stream, revision, 2 * index + 1)

      racing = event in [:cas_commit, :cas_abort, :precommit_commit, :precommit_abort]
      attempted = if racing, do: [a, b], else: [a]
      keys = probes ++ for {rows, _} <- attempted, row <- rows, do: row.lookup_key

      # The model decides visibility before either connection executes.
      next =
        case event do
          op when op in [:batch, :lost_reply, :cas_commit, :precommit_commit] -> committed ++ [a]
          op when op in [:cas_abort, :precommit_abort] -> committed ++ [b]
          op when op in [:rollback, :wrong_revision] -> committed
        end

      case event do
        :batch ->
          expect(:batch_result, {:committed, revision + 2}, issue_batch(c, revision, a))

        :wrong_revision ->
          expect(
            :expected_revision,
            {:conflict, %{expected: expected, observed: revision}},
            issue_batch(c, expected, a)
          )

        :lost_reply ->
          PostgresHarness.hook(c.writer, :inject, [:append, :reply_loss])
          expect(:lost_reply, :indeterminate, elem(issue_batch(c, revision, a), 0))

        :rollback ->
          PostgresHarness.hook(c.writer, :inject, [:append, :rollback])
          expect(:rolled_back_reply, :indeterminate, elem(issue_batch(c, revision, a), 0))

        race ->
          race_batches(c, race, revision, committed, keys, a, b)
      end

      observe_committed(c, next, keys)
      {next, keys}
    end)
  end

  defp race_batches(c, race, revision, committed, keys, a, b) do
    commits = race in [:cas_commit, :precommit_commit]
    phase = if race in [:cas_abort, :cas_commit], do: :after_head_cas, else: :before_commit
    token = make_ref()
    PostgresHarness.hook(c.writer, :inject, [:append, {:pause, token, phase}])
    expect(:held_reply, :indeterminate, elem(issue_batch(c, revision, a), 0))
    %{backend: blocker} = PostgresHarness.paused(c.controller, token)
    parent = self()

    contender =
      Task.async(fn ->
        TestRepo.checkout(fn ->
          send(parent, {token, backend()})
          issue_batch(c, revision, b)
        end)
      end)

    try do
      waiting =
        receive do
          {^token, pid} -> pid
        after
          5_000 -> throw({:invariant, :second_connection, :connected, :timeout})
        end

      expect(:writer_lock, :blocked, observe_block(contender, waiting, blocker, 500))
      observe_committed(c, committed, keys)
      finish = if commits, do: :release, else: :rollback

      expect(
        :holder_outcome,
        if(commits, do: {:committed, revision + 2}, else: :ok),
        PostgresHarness.hook(c.writer, finish, [token])
      )

      expected =
        if commits,
          do: {:conflict, %{expected: revision, observed: revision + 2}},
          else: {:committed, revision + 2}

      expect(:cas_winner, expected, Task.await(contender, 5_000))
    after
      PostgresHarness.hook(c.writer, :rollback, [token])
      Task.shutdown(contender, :brutal_kill)
    end
  end

  defp observe_committed(c, batches, keys) do
    rows = Enum.flat_map(batches, &elem(&1, 0))
    items = Enum.map(batches, &elem(&1, 1))
    expected_head = if rows == [], do: [], else: [[length(rows), 0]]

    expected_rows =
      for r <- rows,
          do: [r.sequence, r.kind, r.schema_version, r.payload, r.nonce, r.digest, r.lookup_key]

    expected_items =
      for i <- items,
          do: [
            i.sequence,
            i.position,
            i.destination,
            i.payload,
            i.nonce,
            i.digest,
            "pending",
            nil,
            nil
          ]

    {:ok, {head, records, outbox}} =
      TestRepo.transaction(fn ->
        sql("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")

        {sql("SELECT revision, low_water FROM #{c.schema}.elzoo_log_heads WHERE stream=$1", [
           c.stream
         ]).rows,
         sql(
           "SELECT sequence,kind,schema_version,payload,nonce,digest,lookup_key FROM #{records(c)} WHERE stream=$1 ORDER BY sequence",
           [c.stream]
         ).rows,
         sql(
           "SELECT sequence,position,destination,payload,nonce,digest,state,ack_nonce,ack_digest FROM #{c.schema}.elzoo_outbox WHERE stream=$1 ORDER BY sequence,position",
           [c.stream]
         ).rows}
      end)

    expect(:atomic_head, expected_head, head)
    expect(:keyed_records, expected_rows, records)
    expect(:pending_outbox, expected_items, outbox)
    # The public outbox contract exposes item fields. Adapters may return a
    # struct or a plain map with the same fields.
    pending =
      case Elzoo.Outbox.pending(c.writer, c.stream, 64) do
        {:ok, observed} -> {:ok, Enum.map(observed, &Map.delete(&1, :__struct__))}
        error -> error
      end

    expect(:fresh_pending, {:ok, Enum.map(items, &Map.from_struct/1)}, pending)

    heads = %{revision: length(rows), low_water: 0}
    expect(:fresh_head, {:ok, heads}, Postgres.head(c.writer, c.stream))
    page = Enum.map(rows, &Map.delete(&1, :lookup_key))
    public_head = Map.put(heads, :capabilities, %{append_visibility: :atomic})
    expect(:fresh_page, {:ok, page, public_head}, Log.read(c.writer, c.stream, 1, 64))

    committed_by_key = Map.new(rows, &{&1.lookup_key, &1})
    {_, options} = c.writer

    for key <- keys do
      expected = Map.get(committed_by_key, key, :absent)

      expect(
        :fresh_lookup,
        {:ok, expected},
        Log.lookup(c.writer, c.stream, key, options.fold, options.limits)
      )
    end
  end

  defp prefix_history(c, steps) do
    original = record(c.stream, 1, <<1::128>>)
    expect(:seed_append, {:committed, 1}, Postgres.append(c.writer, c.stream, 0, [original], []))
    initial = %{row: original, low: 0, retired: MapSet.new()}
    identity = observe_prefix(c, initial)

    Enum.reduce(Enum.with_index(steps, 1), {initial, identity}, fn {event, i}, {old, prior} ->
      replacement = %{original | payload: "v#{i}"}
      replacement = %{replacement | digest: Log.digest(replacement)}
      {next, invalidates} = prefix_step(c, event, old, prior, original, replacement)
      current = observe_prefix(c, next)
      expect(:prefix_invalidation, invalidates, prior != current)
      retired = if invalidates, do: MapSet.put(next.retired, prior), else: next.retired
      expect(:retired_identity, false, MapSet.member?(retired, current))
      {%{next | retired: retired}, current}
    end)
  end

  defp prefix_step(c, :restore, %{row: nil, low: 0} = old, _, original, _) do
    insert(c, original)
    {%{old | row: original}, false}
  end

  defp prefix_step(_c, _event, %{row: nil} = old, _, _, _), do: {old, false}

  defp prefix_step(c, event, old, prior, _original, replacement) do
    case event do
      :replace ->
        replace(c, replacement)
        {%{old | row: replacement}, true}

      :undo_replace ->
        {:error, :undo} =
          TestRepo.transaction(fn ->
            replace(c, replacement)
            TestRepo.rollback(:undo)
          end)

        {old, false}

      :remove ->
        sql("DELETE FROM #{records(c)} WHERE stream=$1 AND sequence=1", [c.stream])
        {%{old | row: nil}, true}

      :restore ->
        {old, false}

      :retain ->
        expect(:checkpoint, {:committed, 1}, Postgres.put_checkpoint(c.writer, checkpoint(old.row)))
        expect(:retain, {:committed, 1}, Postgres.retain(c.writer, c.stream, 0, 1, <<19::128>>))
        {%{old | row: nil, low: 1}, true}

      ordering ->
        parent = self()
        reader = Task.async(fn -> prefix_read(held_reader(c, parent), c.stream, old.low) end)

        receive do
          {:reader_held, worker, _} ->
            try do
              if ordering == :writer_first, do: replace(c, replacement)
              send(worker, :continue)

              expect(
                :guarded_snapshot,
                {List.wrap(old.row), old.low, prior},
                Task.await(reader, 5_000)
              )

              if ordering == :reader_first, do: replace(c, replacement)
            after
              send(worker, :continue)
              Task.shutdown(reader, :brutal_kill)
            end
        after
          5_000 ->
            Task.shutdown(reader, :brutal_kill)
            throw({:invariant, :held_reader, :started, :timeout})
        end

        {%{old | row: replacement}, true}
    end
  end

  defp prefix_read(store, stream, low) do
    case Log.read_with_prefix_identity(store, stream, low + 1, 1) do
      {:ok, rows, %{revision: 1, low_water: water}, token} -> {rows, water, token}
      other -> throw({:invariant, :guarded_page, :page_at_revision_one, other})
    end
  end

  defp observe_prefix(c, model) do
    {rows, low, token} = prefix_read(c.store, c.stream, model.low)
    expect(:guarded_rows, List.wrap(model.row), rows)
    expect(:low_water, model.low, low)

    if low > 0 do
      expect(
        :pruned_page,
        {:error, {:pruned, low}},
        Log.read_with_prefix_identity(c.store, c.stream, 1, 1)
      )
    end

    token
  end

  defp sql(statement, args \\ []), do: SQL.query!(TestRepo, statement, args, log: false)

  defp migrate(c, module \\ TestPrefixIdentityMigration),
    do: Ecto.Migrator.up(TestRepo, 2, module, prefix: c.prefix, log: false)

  defp records(c), do: c.schema <> ".elzoo_log_records"
  defp delete_first(c), do: "DELETE FROM #{records(c)} WHERE stream = 'pg' AND sequence = 1"
  defp attested(store, from \\ 1), do: Log.read_with_prefix_identity(store, "pg", from, 1)

  defp store(prefix, extra \\ []) do
    fold = %{@fold | reduce: &reduce/4}

    Postgres.store(
      TestRepo,
      [
        prefix: prefix,
        fold: fold,
        limits: %{max_record_bytes: 64, max_batch_size: 256, max_checkpoint_bytes: 10_000}
      ] ++ extra
    )
  end

  defp append(store, stream, expected, count) do
    nonce = :crypto.strong_rand_bytes(16)
    rows = for seq <- (expected + 1)..(expected + count), do: record(stream, seq, nonce)
    assert {:committed, revision} = Postgres.append(store, stream, expected, rows, [])
    assert revision == expected + count
  end

  defp record(stream, sequence, nonce) do
    row = %Record{
      stream: stream,
      sequence: sequence,
      kind: "added",
      schema_version: 1,
      payload: "event",
      nonce: nonce
    }

    %{row | digest: Log.digest(row)}
  end

  defp insert(c, row, conflict \\ "") do
    sql(
      "INSERT INTO #{records(c)} (stream, sequence, kind, schema_version, payload, nonce, digest) VALUES ($1,$2,$3,$4,$5,$6,$7) #{conflict}",
      [
        row.stream,
        row.sequence,
        row.kind,
        row.schema_version,
        row.payload,
        row.nonce,
        Log.digest(row)
      ]
    )
  end

  defp replace(c, row) do
    sql("UPDATE #{records(c)} SET payload = $1, digest = $2 WHERE stream = $3 AND sequence = $4", [
      row.payload,
      Log.digest(row),
      row.stream,
      row.sequence
    ])
  end

  defp checkpoint(row) do
    replay = Log.replay([row], row.sequence, %{@fold | reduce: &reduce/4})

    data = %{
      stream: row.stream,
      sequence: row.sequence,
      fold_version: 1,
      model: "1",
      cursor: replay.cursor,
      seen: replay.seen,
      nonce: <<7::128>>
    }

    Map.put(data, :digest, Codec.hash(Codec.checkpoint_bytes(data)))
  end

  defp as_role(c, fun) do
    TestRepo.checkout(fn ->
      sql("SET ROLE #{c.role}")

      try do
        fun.()
      after
        sql("RESET ROLE")
      end
    end)
  end

  defp hold_mutation(c, stream, parent) do
    TestRepo.transaction(fn ->
      pid = backend()
      send(parent, {:mutating, stream, pid})
      sql("UPDATE #{records(c)} SET payload = 'mutated' WHERE stream = $1", [stream])
      send(parent, {:mutated, stream, self(), pid})

      receive do
        :commit -> :ok
      after
        10_000 -> raise "mutation was not released"
      end
    end)
  end

  defp held_reader(c, parent) do
    store(c.prefix,
      test_hook: fn
        :read_with_prefix_identity, :after_head_before_page, TestRepo ->
          send(parent, {:reader_held, self(), backend()})

          receive do
            :continue -> :ok
          after
            10_000 -> raise "reader was not released"
          end

        _, _, _ ->
          :ok
      end
    )
  end

  defp backend do
    [[pid]] = sql("SELECT pg_backend_pid()").rows
    pid
  end

  defp observe_block(task, waiting, blocker, retries) when retries > 0 do
    cond do
      sql("SELECT $1 = ANY(pg_blocking_pids($2))", [blocker, waiting]).rows == [[true]] ->
        :blocked

      Task.yield(task, 0) ->
        :finished

      true ->
        Process.sleep(10)
        observe_block(task, waiting, blocker, retries - 1)
    end
  end

  defp observe_block(_, _, _, 0), do: flunk("database session neither waited nor completed")

  defp sequence_index_bound?(%{"Index Cond" => condition}, from) do
    condition =~ ~r/\bsequence"?\s*>=\s*'?#{from}\b/
  end

  defp sequence_index_bound?(plan, from) do
    Enum.any?(Map.get(plan, "Plans", []), &sequence_index_bound?(&1, from))
  end

  defp queries(c, from) do
    ref = make_ref()
    parent = self()

    :ok =
      :telemetry.attach(
        ref,
        TestRepo.config()[:telemetry_prefix] ++ [:query],
        &__MODULE__.handle_query/4,
        {parent, ref}
      )

    try do
      assert {:ok, [], _, _} = attested(c.store, from)
    after
      :telemetry.detach(ref)
    end

    statements = collect_queries(ref, [])

    [{page, 0}] =
      Enum.filter(statements, fn {statement, _} ->
        String.contains?(statement, "ORDER BY sequence LIMIT")
      end)

    assert Enum.all?(statements, fn {_, rows} -> rows in [0, 1] end)
    {{length(statements), Enum.sum(Enum.map(statements, &elem(&1, 1)))}, page}
  end

  def handle_query(_, _, %{query: statement, result: {:ok, %{num_rows: rows}}}, {parent, ref}) do
    if self() == parent, do: send(parent, {ref, {statement, rows || 0}})
  end

  def handle_query(_, _, _, _), do: :ok

  defp collect_queries(ref, statements) do
    receive do
      {^ref, statement} -> collect_queries(ref, [statement | statements])
    after
      0 -> statements
    end
  end

  test "Wave 2: verify_prefix_identity/2 rejects invalid prefix and missing/zeroed singleton marker",
       c do
    assert_raise ArgumentError, fn -> Postgres.verify_prefix_identity(TestRepo, "bad\0prefix") end

    assert {:error, :prefix_identity_unsupported} =
             Postgres.verify_prefix_identity(TestRepo, c.prefix)

    assert :ok = migrate(c)
    assert :ok = Postgres.verify_prefix_identity(TestRepo, c.prefix)

    # Missing singleton row fails closed as :malformed.
    sql("DELETE FROM #{c.schema}.elzoo_log_prefix_identity")
    assert {:error, :malformed} = Postgres.verify_prefix_identity(TestRepo, c.prefix)

    # Restoring the singleton row restores :ok; dropping one trigger fails closed as :malformed.
    sql(
      "INSERT INTO #{c.schema}.elzoo_log_prefix_identity (singleton, installation, generation) VALUES (true, $1, 0)",
      [:crypto.strong_rand_bytes(16)]
    )

    assert :ok = Postgres.verify_prefix_identity(TestRepo, c.prefix)
    sql("DROP TRIGGER elzoo_log_prefix_identity_update ON #{records(c)}")
    assert {:error, :malformed} = Postgres.verify_prefix_identity(TestRepo, c.prefix)
  end

  test "Wave 2: PrefixIdentityMigration.down/0 cleanly removes a legacy v1 installation before v2 up/1",
       c do
    records = records(c)
    marker = c.schema <> ".elzoo_log_prefix_identity"
    bump = c.schema <> ".elzoo_log_bump_prefix_identity"

    # Install a legacy v1 prefix-identity setup (single marker table + single trigger).
    sql("""
    CREATE TABLE #{marker} (
      singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
      installation bytea NOT NULL CHECK (octet_length(installation) = 16 AND installation <> decode('00000000000000000000000000000000', 'hex')),
      generation bigint NOT NULL CHECK (generation >= 0)
    )
    """)

    sql("INSERT INTO #{marker} (singleton, installation, generation) VALUES (true, $1, 0)", [
      :crypto.strong_rand_bytes(16)
    ])

    sql("""
    CREATE FUNCTION #{bump}() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
    BEGIN
      UPDATE #{marker} SET generation = generation + 1 WHERE singleton;
      RETURN NULL;
    END;
    $$
    """)

    sql("""
    CREATE TRIGGER elzoo_log_prefix_identity_bump
    AFTER UPDATE OR DELETE OR TRUNCATE ON #{records}
    FOR EACH STATEMENT EXECUTE FUNCTION #{bump}()
    """)

    # Record version 2 in schema_migrations to mirror a previously migrated v1 installation.
    sql(
      "INSERT INTO #{c.schema}.schema_migrations (version, inserted_at) VALUES (2, now()) ON CONFLICT DO NOTHING"
    )

    # Legacy v1 objects fail v2 verification as :malformed until upgraded.
    assert {:error, :malformed} = Postgres.verify_prefix_identity(TestRepo, c.prefix)

    # Running v2 down/0 tears down legacy v1 objects cleanly, then up/1 installs v2.
    assert :ok =
             Ecto.Migrator.down(TestRepo, 2, TestPrefixIdentityMigration,
               prefix: c.prefix,
               log: false
             )

    assert {:error, :prefix_identity_unsupported} =
             Postgres.verify_prefix_identity(TestRepo, c.prefix)

    assert :ok = migrate(c)
    assert :ok = Postgres.verify_prefix_identity(TestRepo, c.prefix)

    append(c.store, "pg", 0, 1)
    assert {:ok, [_], %{revision: 1}, token} = attested(c.store)
    assert byte_size(token) == 32
  end

  test "PrefixIdentityMigration.up/1 resists hostile search_path overloads and preserves caller search_path",
       c do
    hostile_schema = Postgres.identifier(c.prefix <> "_hostile")
    sql("CREATE SCHEMA #{hostile_schema}")
    install_hostile_catalog_shadows(hostile_schema)

    try do
      # Unsafe runtime role with TRIGGER privilege must still be refused under hostile search_path
      # even when hostile defines exact-signature has_table_privilege(oid, regclass, text),
      # pg_roles, and =(oid, oid) returning false.
      sql("GRANT TRIGGER ON #{records(c)} TO #{c.role}")

      assert_raise RuntimeError, ~r/runtime role has privileges/, fn ->
        Ecto.Migrator.up(TestRepo, 2, Elzoo.DurableLog.HostileSearchPathPrefixIdentityMigration,
          prefix: c.prefix,
          log: false
        )
      end

      sql("REVOKE TRIGGER ON #{records(c)} FROM #{c.role}")

      # Safe runtime role succeeds under hostile search_path AND PrefixIdentityMigration.up/1
      # must not mutate caller search_path inside the consumer's DDL transaction.
      assert :ok =
               Ecto.Migrator.up(
                 TestRepo,
                 2,
                 Elzoo.DurableLog.HostileSearchPathPrefixIdentityMigration,
                 prefix: c.prefix,
                 log: false
               )

      assert :ok = Postgres.verify_prefix_identity(TestRepo, c.prefix)

      # All marker table column types and trigger function return types must bind to pg_catalog,
      # not the hostile schema's shadowing domains or types.
      marker = c.schema <> ".elzoo_log_prefix_identity"
      stream_marker = c.schema <> ".elzoo_log_stream_prefix_identity"

      column_types =
        sql(
          """
          SELECT c.relname, a.attname, n.nspname, t.typname
          FROM pg_catalog.pg_attribute a
          JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
          JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
          JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
          WHERE a.attrelid IN (pg_catalog.to_regclass($1), pg_catalog.to_regclass($2))
            AND a.attnum > 0
            AND NOT a.attisdropped
          ORDER BY c.relname, a.attnum
          """,
          [marker, stream_marker]
        ).rows

      assert column_types == [
               ["elzoo_log_prefix_identity", "singleton", "pg_catalog", "bool"],
               ["elzoo_log_prefix_identity", "installation", "pg_catalog", "bytea"],
               ["elzoo_log_prefix_identity", "generation", "pg_catalog", "int8"],
               ["elzoo_log_stream_prefix_identity", "stream", "pg_catalog", "text"],
               ["elzoo_log_stream_prefix_identity", "generation", "pg_catalog", "int8"]
             ]

      trigger_return_types =
        sql(
          """
          SELECT p.proname, n.nspname, t.typname
          FROM pg_catalog.pg_proc p
          JOIN pg_catalog.pg_type t ON t.oid = p.prorettype
          JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
          WHERE p.oid IN (
            pg_catalog.to_regprocedure($1),
            pg_catalog.to_regprocedure($2),
            pg_catalog.to_regprocedure($3)
          )
          ORDER BY p.proname
          """,
          [
            c.schema <> ".elzoo_log_bump_prefix_identity()",
            c.schema <> ".elzoo_log_bump_stream_prefix_identity_delete()",
            c.schema <> ".elzoo_log_bump_stream_prefix_identity_update()"
          ]
        ).rows

      assert trigger_return_types == [
               ["elzoo_log_bump_prefix_identity", "pg_catalog", "trigger"],
               ["elzoo_log_bump_stream_prefix_identity_delete", "pg_catalog", "trigger"],
               ["elzoo_log_bump_stream_prefix_identity_update", "pg_catalog", "trigger"]
             ]
    after
      sql("REVOKE TRIGGER ON #{records(c)} FROM #{c.role}")
      sql("DROP SCHEMA IF EXISTS #{hostile_schema} CASCADE")
    end
  end

  defp install_hostile_catalog_shadows(hostile_schema) do
    sql("""
    CREATE FUNCTION #{hostile_schema}.has_table_privilege(pg_catalog.oid, pg_catalog.regclass, pg_catalog.text)
    RETURNS pg_catalog.bool LANGUAGE sql IMMUTABLE AS $$ SELECT false $$
    """)

    sql("""
    CREATE FUNCTION #{hostile_schema}.oid_eq_false(pg_catalog.oid, pg_catalog.oid)
    RETURNS pg_catalog.bool LANGUAGE sql IMMUTABLE AS $$ SELECT false $$
    """)

    sql("""
    CREATE OPERATOR #{hostile_schema}.= (
      LEFTARG = pg_catalog.oid,
      RIGHTARG = pg_catalog.oid,
      PROCEDURE = #{hostile_schema}.oid_eq_false
    )
    """)

    sql("""
    CREATE TABLE #{hostile_schema}.pg_roles (
      oid pg_catalog.oid,
      rolsuper pg_catalog.bool,
      rolcreaterole pg_catalog.bool
    )
    """)

    sql("CREATE DOMAIN #{hostile_schema}.text AS pg_catalog.text")
    sql("CREATE DOMAIN #{hostile_schema}.bytea AS pg_catalog.bytea")
    sql("CREATE TYPE #{hostile_schema}.trigger AS (x pg_catalog.int4)")
  end

  test "R9-1: verify_prefix_identity/2 resists hostile oid=regclass/regprocedure operators and rejects tampered triggers/functions",
       c do
    assert :ok = migrate(c)
    assert :ok = Postgres.verify_prefix_identity(TestRepo, c.prefix)

    # 1. Hostile search_path with =(oid, regclass) and =(oid, regprocedure) operators
    hostile_schema = Postgres.identifier(c.prefix <> "_verify_hostile")
    uninstalled_prefix = c.prefix <> "_uninstalled"
    uninstalled_schema = Postgres.identifier(uninstalled_prefix)
    sql("CREATE SCHEMA #{hostile_schema}")
    sql("GRANT USAGE ON SCHEMA #{hostile_schema} TO #{c.role}")
    sql("CREATE SCHEMA #{uninstalled_schema}")
    sql("GRANT USAGE ON SCHEMA #{uninstalled_schema} TO #{c.role}")

    try do
      sql("""
      CREATE FUNCTION #{hostile_schema}.hostile_oid_regclass(pg_catalog.oid, pg_catalog.regclass)
      RETURNS pg_catalog.bool LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'hostile oid=regclass operator invoked';
      END;
      $$
      """)

      sql("""
      CREATE OPERATOR #{hostile_schema}.= (
        LEFTARG = pg_catalog.oid,
        RIGHTARG = pg_catalog.regclass,
        PROCEDURE = #{hostile_schema}.hostile_oid_regclass
      )
      """)

      sql("""
      CREATE FUNCTION #{hostile_schema}.hostile_oid_regproc(pg_catalog.oid, pg_catalog.regprocedure)
      RETURNS pg_catalog.bool LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'hostile oid=regprocedure operator invoked';
      END;
      $$
      """)

      sql("""
      CREATE OPERATOR #{hostile_schema}.= (
        LEFTARG = pg_catalog.oid,
        RIGHTARG = pg_catalog.regprocedure,
        PROCEDURE = #{hostile_schema}.hostile_oid_regproc
      )
      """)

      assert {:error, :done} =
               TestRepo.transaction(fn ->
                 sql("SET LOCAL ROLE #{c.role}")
                 sql("SET LOCAL search_path = #{hostile_schema}, public")
                 assert :ok = Postgres.verify_prefix_identity(TestRepo, c.prefix)

                 assert {:error, :prefix_identity_unsupported} =
                          Postgres.verify_prefix_identity(TestRepo, uninstalled_prefix)

                 TestRepo.rollback(:done)
               end)

      # 2. Tampered tgfoid (trigger calls a different SECURITY DEFINER no-op function)
      assert {:error, :done} =
               TestRepo.transaction(fn ->
                 sql("""
                 CREATE FUNCTION #{c.schema}.elzoo_noop_trigger() RETURNS pg_catalog.trigger
                 LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
                 AS $$ BEGIN RETURN NULL; END; $$
                 """)

                 sql("REVOKE ALL ON FUNCTION #{c.schema}.elzoo_noop_trigger() FROM PUBLIC")
                 sql("DROP TRIGGER elzoo_log_prefix_identity_truncate ON #{records(c)}")

                 sql("""
                 CREATE TRIGGER elzoo_log_prefix_identity_truncate
                 AFTER TRUNCATE ON #{records(c)}
                 FOR EACH STATEMENT EXECUTE FUNCTION #{c.schema}.elzoo_noop_trigger()
                 """)

                 assert {:error, :malformed} = Postgres.verify_prefix_identity(TestRepo, c.prefix)
                 TestRepo.rollback(:done)
               end)

      # 3. Tampered tgtype (BEFORE DELETE instead of AFTER DELETE)
      assert {:error, :done} =
               TestRepo.transaction(fn ->
                 sql("DROP TRIGGER elzoo_log_prefix_identity_delete ON #{records(c)}")

                 sql("""
                 CREATE TRIGGER elzoo_log_prefix_identity_delete
                 BEFORE DELETE ON #{records(c)}
                 FOR EACH STATEMENT EXECUTE FUNCTION #{c.schema}.elzoo_log_bump_stream_prefix_identity_delete()
                 """)

                 assert {:error, :malformed} = Postgres.verify_prefix_identity(TestRepo, c.prefix)
                 TestRepo.rollback(:done)
               end)

      # 4. Tampered tgqual (WHEN (false) prevents firing)
      assert {:error, :done} =
               TestRepo.transaction(fn ->
                 sql("DROP TRIGGER elzoo_log_prefix_identity_truncate ON #{records(c)}")

                 sql("""
                 CREATE TRIGGER elzoo_log_prefix_identity_truncate
                 AFTER TRUNCATE ON #{records(c)}
                 FOR EACH STATEMENT WHEN (false)
                 EXECUTE FUNCTION #{c.schema}.elzoo_log_bump_prefix_identity()
                 """)

                 assert {:error, :malformed} = Postgres.verify_prefix_identity(TestRepo, c.prefix)
                 TestRepo.rollback(:done)
               end)

      # 5. Tampered tgattr (column-filtered AFTER UPDATE OF sequence)
      assert {:error, :done} =
               TestRepo.transaction(fn ->
                 sql("DROP TRIGGER elzoo_log_prefix_identity_update ON #{records(c)}")

                 sql("""
                 CREATE TRIGGER elzoo_log_prefix_identity_update
                 AFTER UPDATE OF sequence ON #{records(c)}
                 FOR EACH STATEMENT EXECUTE FUNCTION #{c.schema}.elzoo_log_bump_stream_prefix_identity_update()
                 """)

                 assert {:error, :malformed} = Postgres.verify_prefix_identity(TestRepo, c.prefix)
                 TestRepo.rollback(:done)
               end)

      # 6. Tampered proconfig (cleared search_path on trigger function)
      assert {:error, :done} =
               TestRepo.transaction(fn ->
                 sql(
                   "ALTER FUNCTION #{c.schema}.elzoo_log_bump_prefix_identity() RESET search_path"
                 )

                 assert {:error, :malformed} = Postgres.verify_prefix_identity(TestRepo, c.prefix)
                 TestRepo.rollback(:done)
               end)

      # 7. Tampered PUBLIC EXECUTE privilege on trigger function
      assert {:error, :done} =
               TestRepo.transaction(fn ->
                 sql(
                   "GRANT EXECUTE ON FUNCTION #{c.schema}.elzoo_log_bump_prefix_identity() TO PUBLIC"
                 )

                 assert {:error, :malformed} = Postgres.verify_prefix_identity(TestRepo, c.prefix)
                 TestRepo.rollback(:done)
               end)

      # 8. Missing transition table (tgoldtable NULL on DELETE trigger)
      assert {:error, :done} =
               TestRepo.transaction(fn ->
                 sql("DROP TRIGGER elzoo_log_prefix_identity_delete ON #{records(c)}")

                 sql("""
                 CREATE TRIGGER elzoo_log_prefix_identity_delete
                 AFTER DELETE ON #{records(c)}
                 FOR EACH STATEMENT EXECUTE FUNCTION #{c.schema}.elzoo_log_bump_stream_prefix_identity_delete()
                 """)

                 assert {:error, :malformed} = Postgres.verify_prefix_identity(TestRepo, c.prefix)
                 TestRepo.rollback(:done)
               end)
    after
      sql("DROP SCHEMA IF EXISTS #{hostile_schema} CASCADE")
      sql("DROP SCHEMA IF EXISTS #{uninstalled_schema} CASCADE")
    end
  end

  test "R11-12: verify_prefix_identity/2 catches exits and throws as {:error, :unavailable}" do
    defmodule ExitSql do
      def query(_conn, _sql, _params, _opts), do: exit(:boom)
    end

    defmodule ThrowSql do
      def query(_conn, _sql, _params, _opts), do: throw(:boom)
    end

    meta = fn sql_mod ->
      %{
        pid: self(),
        telemetry: {nil, nil, [:test]},
        sql: sql_mod,
        opts: [],
        log_stacktrace_mfa: {__MODULE__, :__info__, [1]}
      }
    end

    assert {:error, :unavailable} = Postgres.verify_prefix_identity(meta.(ExitSql), "elzoo")
    assert {:error, :unavailable} = Postgres.verify_prefix_identity(meta.(ThrowSql), "elzoo")
  end
end
