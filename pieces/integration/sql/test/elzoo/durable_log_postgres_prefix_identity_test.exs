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

  test "runtime role keeps its Store operations and cannot bypass invalidation", c do
    migrate(c)

    as_role(c, fn ->
      append(c.store, "pg", 0, 2)
      assert {:ok, [row], _, old} = attested(c.store)
      assert {:ok, [^row], _} = Log.read(c.store, "pg", 1, 1)
      assert {:committed, 1} = Postgres.put_checkpoint(c.store, checkpoint(row))
      assert {:committed, 1} = Postgres.retain(c.store, "pg", 0, 1, <<19::128>>)
      assert {:ok, [_], %{low_water: 1}, changed} = attested(c.store, 2)
      refute changed == old

      assert [[false, false, false, false]] =
               sql(
                 """
                 SELECT pg_has_role(current_user, session_user, 'MEMBER'),
                        has_schema_privilege(current_user, $1, 'CREATE'),
                        has_parameter_privilege(current_user, 'session_replication_role', 'SET'),
                        has_function_privilege(current_user, $2, 'EXECUTE')
                 """,
                 [c.prefix, c.schema <> ".elzoo_log_bump_prefix_identity()"]
               ).rows

      for statement <- [
            "UPDATE #{c.schema}.elzoo_log_prefix_identity SET generation = 0",
            "TRUNCATE #{c.schema}.elzoo_log_records, #{c.schema}.elzoo_outbox",
            "ALTER TABLE #{c.schema}.elzoo_log_records DISABLE TRIGGER elzoo_log_prefix_identity_bump",
            "CREATE TRIGGER extra AFTER UPDATE ON #{c.schema}.elzoo_log_records FOR EACH STATEMENT EXECUTE FUNCTION #{c.schema}.elzoo_log_bump_prefix_identity()",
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
    assert {:ok, [], head, ^identity} = attested(c.store, 3)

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

    sql("ALTER TABLE #{marker} ADD CHECK (generation = 0)")
    assert {:error, %Postgrex.Error{}} = SQL.query(TestRepo, delete_first(c), [], log: false)
    assert {:ok, [^row], ^public_head, ^identity} = attested(c.store)

    sql("DELETE FROM #{marker}")
    assert {:error, :malformed} = attested(c.store)
    assert {:error, %Postgrex.Error{}} = SQL.query(TestRepo, delete_first(c), [], log: false)
    assert {:ok, [^row], ^raw_head} = Postgres.read(c.store, "pg", 1, 1)
    sql("DROP TABLE #{marker}")
    assert {:error, :malformed} = attested(c.store)
  end

  test "concurrent committed mutations publish two distinct identities", c do
    migrate(c)
    append(c.store, "pg", 0, 1)
    append(c.store, "other", 0, 1)
    assert {:ok, _, head, initial} = attested(c.store)
    parent = self()
    first = Task.async(fn -> hold_mutation(c, "pg", parent) end)
    assert_receive {:mutated, "pg", first_pid}, 5_000
    second = Task.async(fn -> hold_mutation(c, "other", parent) end)
    assert_receive {:mutating, "other"}, 5_000
    send(first_pid, :commit)
    assert {:ok, :ok} = Task.await(first)
    assert_receive {:mutated, "other", second_pid}, 5_000
    assert {:ok, [], ^head, observed_first} = attested(c.store, 2)
    send(second_pid, :commit)
    assert {:ok, :ok} = Task.await(second)
    assert {:ok, [], ^head, observed_second} = attested(c.store, 2)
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
    observed = observe_truncate(writer, writer_backend, reader_backend, 500)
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
    plan = sql("EXPLAIN (FORMAT JSON) #{page_sql}", ["pg", revision + 1, 1]).rows
    assert inspect(plan) =~ "Index Scan"
    assert inspect(plan) =~ "Index Cond"

    insert(c, record("pg", revision + 1, <<91::128>>))
    assert {:ok, [%{sequence: tail}], %{revision: ^revision}, _} = attested(c.store, revision + 1)
    assert tail == revision + 1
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
      send(parent, {:mutating, stream})
      sql("UPDATE #{records(c)} SET payload = 'mutated' WHERE stream = $1", [stream])
      send(parent, {:mutated, stream, self()})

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

  defp observe_truncate(writer, waiting, reader, retries) when retries > 0 do
    cond do
      sql("SELECT $1 = ANY(pg_blocking_pids($2))", [reader, waiting]).rows == [[true]] ->
        :blocked

      Task.yield(writer, 0) ->
        :finished

      true ->
        Process.sleep(10)
        observe_truncate(writer, waiting, reader, retries - 1)
    end
  end

  defp observe_truncate(_, _, _, 0), do: flunk("TRUNCATE neither waited nor completed")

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

    assert page =~ "sequence >= $2"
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
end
