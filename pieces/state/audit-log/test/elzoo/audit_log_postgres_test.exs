# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/audit_log_test_helper.exs", __DIR__)

defmodule Elzoo.AuditLog.PostgresTest do
  use ExUnit.Case, async: false
  alias Elzoo.AuditLog
  alias Elzoo.AuditLog.{Harness, Retention, SingleTestRepo, TestRepo, TransientTestRepo}
  alias Elzoo.DurableLog, as: Log
  import Harness, only: [query!: 2, query!: 3, row: 2, refused?: 1]

  @a %{actor: "user:1", action: "refund.request", reason: "customer request"}
  @setting Elzoo.AuditLog.Store.setting()

  setup_all do
    :ok = Harness.start!(TestRepo, 8)
    :ok = Harness.start!(SingleTestRepo, 1)
    :ok
  end

  setup context do
    install =
      Harness.install!(TestRepo, Map.get(context, :install, []))

    on_exit(fn -> Harness.drop!(TestRepo, install) end)
    store = Harness.store(TestRepo, install.prefix)
    {:ok, bound} = AuditLog.bind(store, @a)
    :persistent_term.put({__MODULE__, :carbonite}, install.carbonite)
    Map.merge(install, %{store: store, bound: bound})
  end

  defp changes(c), do: Harness.changes(TestRepo, c.carbonite)
  defp transactions(c), do: Harness.transactions(TestRepo, c.carbonite)
  defp head(c, stream), do: Log.Store.read(c.store, :head, [stream])

  defp write(store, op, args) do
    {module, _} = store
    apply(module, op, [store | args])
  end

  # Sets the attribution setting by hand on a pinned connection (database-level scenarios).
  defp raw_bound(repo, value, fun) do
    repo.checkout(fn ->
      query!(repo, "SELECT set_config($1, $2, false)", [@setting, value])

      try do
        fun.()
      after
        query!(repo, "SELECT set_config($1, '', false)", [@setting])
      end
    end)
  end

  defp covering(op, stream, extra),
    do: Jason.encode!(Map.merge(@a, Map.merge(%{op: op, stream: stream}, extra)))

  defp hex(%{digest: d}), do: Base.encode16(d, case: :lower)

  test "T1 T5 commit pairs the record with exactly one audit transaction; excluded columns absent",
       c do
    r1 = row("s", 1)
    assert {:committed, 1} = write(c.bound, :append, ["s", 0, [r1], []])
    assert :ok = AuditLog.verify(TestRepo, c.prefix, c.carbonite)

    assert [[meta, "insert", ["1", "s"], data]] = changes(c)

    assert meta == %{
             "actor" => "user:1",
             "action" => "refund.request",
             "reason" => "customer request"
           }

    assert Enum.sort(Map.keys(data)) == ~w(digest kind schema_version sequence stream)
    assert data["digest"] == "\\x" <> hex(r1)
    assert transactions(c) == 1

    # a two-record batch is one transaction with two changes
    batch = [row("s", 2), row("s", 3)] |> same_nonce()
    assert {:committed, 3} = write(c.bound, :append, ["s", 1, batch, []])
    assert transactions(c) == 2

    assert {:ok, [first, second]} = AuditLog.read(TestRepo, c.carbonite, stream: "s")
    assert {first.actor, first.action} == {"user:1", "refund.request"}
    assert [%{op: "insert", stream: "s", sequence: 1}] = first.changes
    assert [%{sequence: 2}, %{sequence: 3}] = second.changes
    assert %NaiveDateTime{} = first.inserted_at
    assert is_binary(first.xact_id)
    assert {:ok, [^second]} = AuditLog.read(TestRepo, c.carbonite, after: first.transaction_id)
    assert {:ok, []} = AuditLog.read(TestRepo, c.carbonite, stream: "other")
    assert {:error, :invalid_option} = AuditLog.read(TestRepo, c.carbonite, limit: 0)
    assert {:error, :invalid_prefix} = AuditLog.read(TestRepo, "Bad", [])
  end

  @tag install: [excluded_columns: ["payload", "digest"]]
  test "T5 a configured exclusion list is applied by the migration", c do
    assert {:committed, 1} = write(c.bound, :append, ["s", 0, [row("s", 1)], []])
    assert [[_, "insert", _, data]] = changes(c)
    assert Enum.sort(Map.keys(data)) == ~w(kind nonce schema_version sequence stream)
  end

  test "T2 rollback removes both: CAS conflict and a failure inside the Store transaction", c do
    assert {:committed, 1} = write(c.bound, :append, ["s", 0, [row("s", 1)], []])

    assert {:conflict, %{expected: 0, observed: 1}} =
             write(c.bound, :append, ["s", 0, [row("s", 1)], []])

    assert transactions(c) == 1
    assert length(changes(c)) == 1

    failing =
      Harness.store(TestRepo, c.prefix,
        test_hook: fn
          :append, :before_commit, _ -> raise "injected failure before commit"
          _, _, _ -> :ok
        end
      )

    {:ok, failing} = AuditLog.bind(failing, @a)

    assert {:indeterminate, %{cause: :exception}} =
             write(failing, :append, ["s", 1, [row("s", 2)], []])

    assert {:ok, %{revision: 1}} = head(c, "s")
    assert Harness.records(TestRepo, c.prefix) == 1
    assert transactions(c) == 1
    assert length(changes(c)) == 1
    assert TestRepo.checkout(fn -> Harness.setting(TestRepo) end) == ""
  end

  test "T4 the database refuses uncovered writes: unbound, other stream, other record, override_mode, update",
       c do
    assert {:committed, 1} = write(c.bound, :append, ["s", 0, [row("s", 1)], []])
    before = changes(c)

    unchanged = fn ->
      assert {:ok, %{revision: 1}} = head(c, "s")
      assert changes(c) == before
      assert transactions(c) == 1
    end

    assert refused?(write(c.store, :append, ["s", 1, [row("s", 2)], []]))
    unchanged.()

    r2 = row("s", 2)
    other = row("s", 2)

    for value <- [
          covering("append", "other", %{digests: [hex(r2)]}),
          covering("append", "s", %{digests: [hex(other)]}),
          covering("retain", "s", %{through: 5}),
          covering("append", "s", %{digests: hex(r2)}),
          "{}"
        ] do
      assert refused?(
               raw_bound(TestRepo, value, fn -> write(c.store, :append, ["s", 1, [r2], []]) end)
             ),
             value

      unchanged.()
    end

    override =
      TestRepo.checkout(fn ->
        query!(TestRepo, "SELECT set_config($1, 'ignore', false)", ["#{c.carbonite}.override_mode"])

        try do
          write(c.bound, :append, ["s", 1, [r2], []])
        after
          query!(TestRepo, "SELECT set_config($1, '', false)", ["#{c.carbonite}.override_mode"])
        end
      end)

    assert refused?(override)
    unchanged.()

    # records are insert-only: an UPDATE is refused even with a covering setting
    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             raw_bound(TestRepo, covering("append", "s", %{digests: [hex(r2)]}), fn ->
               Ecto.Adapters.SQL.query(
                 TestRepo,
                 "UPDATE #{c.prefix}.elzoo_log_records SET kind = 'e'",
                 []
               )
             end)

    unchanged.()

    # inside the caller's open transaction the inner Store's refusal applies and no setting is made
    assert {:error, :rollback} =
             TestRepo.transaction(fn ->
               assert {:rejected, :caller_transaction} = write(c.bound, :append, ["s", 1, [r2], []])
               assert Harness.setting(TestRepo) == ""
               TestRepo.rollback(:rollback)
             end)

    unchanged.()
  end

  test "T7 concurrent bindings with distinct actors are attributed to their own actor", c do
    tasks =
      for i <- 1..16 do
        Task.async(fn ->
          {:ok, store} = AuditLog.bind(c.store, %{@a | actor: "user:#{i}"})
          stream = "c#{i}"
          {stream, write(store, :append, [stream, 0, [row(stream, 1)], []])}
        end)
      end

    results = Task.await_many(tasks, 30_000)
    assert Enum.all?(results, &match?({_, {:committed, 1}}, &1))
    attributed = for [m, "insert", ["1", stream], _] <- changes(c), do: {stream, m["actor"]}
    assert Enum.sort(attributed) == Enum.sort(for i <- 1..16, do: {"c#{i}", "user:#{i}"})
  end

  test "T11 setting is empty on six concurrently held connections after bound writes", c do
    for i <- 1..12,
        do: assert({:committed, 1} = write(c.bound, :append, ["p#{i}", 0, [row("p#{i}", 1)], []]))

    parent = self()

    holders =
      for _ <- 1..6 do
        spawn(fn ->
          TestRepo.checkout(fn ->
            [[pid]] = query!(TestRepo, "SELECT pg_backend_pid()").rows
            send(parent, {:held, self(), pid, Harness.setting(TestRepo)})
            receive do: (:release -> :ok)
          end)
        end)
      end

    observed =
      for _ <- holders do
        receive do
          {:held, _, pid, setting} -> {pid, setting}
        after
          10_000 -> flunk("a holder did not report")
        end
      end

    refs = for h <- holders, do: Process.monitor(h)
    for h <- holders, do: send(h, :release)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, _, _, :normal}, 10_000)
    assert length(Enum.uniq(Enum.map(observed, &elem(&1, 0)))) == 6
    assert Enum.all?(observed, fn {_, setting} -> setting == "" end)
  end

  for path <- [:commit, :rollback] do
    test "T11 holder killed between write and reset (#{path}): connection discarded, residue unusable",
         c do
      parent = self()
      single = Harness.store(SingleTestRepo, c.prefix)
      {:ok, bound} = AuditLog.bind(single, @a)
      assert {:committed, 1} = write(bound, :append, ["k", 0, [row("k", 1)], []])
      r2 = row("k", 2)
      phase = if unquote(path) == :commit, do: :after_commit_reply, else: :before_commit

      blocking =
        Harness.store(SingleTestRepo, c.prefix,
          test_hook: fn
            :append, ^phase, repo ->
              [[pid]] = query!(repo, "SELECT pg_backend_pid()").rows
              send(parent, {:held, pid, Harness.setting(repo)})
              Process.sleep(:infinity)

            _, _, _ ->
              :ok
          end
        )

      {:ok, blocking} = AuditLog.bind(blocking, %{@a | actor: "user:dead"})
      holder = spawn(fn -> write(blocking, :append, ["k", 1, [r2], []]) end)
      assert_receive {:held, backend, setting}, 10_000
      assert setting =~ "user:dead" and setting =~ hex(r2)
      ref = Process.monitor(holder)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}

      {next, residue} =
        SingleTestRepo.checkout(fn ->
          [[pid]] = query!(SingleTestRepo, "SELECT pg_backend_pid()").rows
          {pid, Harness.setting(SingleTestRepo)}
        end)

      assert next != backend and residue == ""
      before = changes(c)

      case unquote(path) do
        :commit ->
          assert {:ok, %{revision: 2}} = head(c, "k")
          assert refused?(write(single, :append, ["k", 2, [row("k", 3)], []]))

        :rollback ->
          assert {:ok, %{revision: 1}} = head(c, "k")
          # the very record the dead holder was bound to is not insertable without a binding
          assert refused?(write(single, :append, ["k", 1, [r2], []]))
          assert {:ok, %{revision: 1}} = head(c, "k")
      end

      assert changes(c) == before
    end
  end

  test "T13 Store retention through a binding is audited as delete; a narrower setting is refused",
       c do
    for n <- 1..3,
        do: assert({:committed, ^n} = write(c.bound, :append, ["s", n - 1, [row("s", n)], []]))

    {:ok, rows, _} = Log.Store.read(c.store, :read, ["s", 1, 10])
    snapshot = Log.replay(rows, 3, Harness.fold())
    # checkpoints are outside the audited surface: no binding needed, nothing captured
    assert {:committed, 3} =
             Elzoo.Checkpoint.take(
               {c.store, snapshot, Harness.limits()},
               "s",
               1,
               &Integer.to_string/1
             )

    assert transactions(c) == 3
    assert {:committed, 1} = write(c.bound, :retain, ["s", 0, 1, :crypto.strong_rand_bytes(16)])

    assert [[%{"actor" => "user:1"}, "delete", ["1", "s"], %{"sequence" => 1}]] =
             for(r = [_, "delete", _, _] <- changes(c), do: r)

    assert refused?(
             raw_bound(TestRepo, covering("retain", "s", %{through: 1}), fn ->
               write(c.store, :retain, ["s", 1, 2, :crypto.strong_rand_bytes(16)])
             end)
           )

    assert refused?(write(c.store, :retain, ["s", 1, 2, :crypto.strong_rand_bytes(16)]))
    assert Harness.records(TestRepo, c.prefix) == 2
  end

  test "T12 the retention query selects only transactions past the dated rule", c do
    for n <- 1..4,
        do: assert({:committed, ^n} = write(c.bound, :append, ["s", n - 1, [row("s", n)], []]))

    [[a], [b], [d], [e]] =
      query!(TestRepo, "SELECT id FROM #{c.carbonite}.transactions ORDER BY id").rows

    for {id, at} <- [
          {a, ~N[2026-09-01 00:00:00]},
          {b, ~N[2026-10-10 11:59:59.999999]},
          {d, ~N[2026-10-10 12:00:00]},
          {e, ~N[2026-11-09 00:00:00]}
        ],
        do:
          query!(
            TestRepo,
            "UPDATE #{c.carbonite}.transactions SET inserted_at = $2 WHERE id = $1",
            [id, at]
          )

    rule = %{keep_days: 30, effective_from: ~D[2026-11-01]}
    now = ~U[2026-11-09 12:00:00Z]
    assert {:ok, [^a, ^b]} = Retention.expired(TestRepo, c.carbonite, rule, now, 100)
    assert {:ok, [^a]} = Retention.expired(TestRepo, c.carbonite, rule, now, 1)
    assert {:ok, []} = Retention.expired(TestRepo, c.carbonite, rule, ~U[2026-10-31 12:00:00Z], 100)

    for {id, at} <- [
          {a, ~N[2026-09-01 00:00:00]},
          {b, ~N[2026-10-10 11:59:59.999999]},
          {d, ~N[2026-10-10 12:00:00]},
          {e, ~N[2026-11-09 00:00:00]}
        ] do
      expected = id in [a, b]
      assert Retention.expired?(rule, at, now) == {:ok, expected}
    end

    # selection only: nothing was deleted
    assert transactions(c) == 4
  end

  test "checkout failure returns the conservative Store result, never an exit", c do
    :ok = Harness.start!(TransientTestRepo, 1, queue_target: 10, queue_interval: 10)
    {:ok, bound} = AuditLog.bind(Harness.store(TransientTestRepo, c.prefix), @a)
    r1 = row("s", 1)
    parent = self()

    # pool queue timeout: the only connection is held elsewhere
    holder =
      spawn(fn ->
        TransientTestRepo.checkout(fn ->
          send(parent, :holding)
          receive do: (:release -> :ok)
        end)
      end)

    assert_receive :holding, 5_000

    assert {:indeterminate,
            %{cause: :unavailable, operation: :append, stream: "s", expected: 0, target: 1} =
              info} = write(bound, :append, ["s", 0, [r1], []])

    assert info.nonce == r1.nonce

    request = %{
      operation: :append,
      stream: "s",
      expected: 0,
      target: 1,
      nonce: info.nonce,
      digest: info.digest
    }

    assert {:indeterminate, %{cause: :unavailable}} =
             Log.Store.write(bound, :append, ["s", 0, [r1], []], request)

    assert {:indeterminate, %{cause: :unavailable, operation: :retain, target: 1}} =
             write(bound, :retain, ["s", 0, 1, :crypto.strong_rand_bytes(16)])

    ref = Process.monitor(holder)
    send(holder, :release)
    assert_receive {:DOWN, ^ref, _, _, :normal}, 5_000

    # the Repo stopped after bind
    :ok = TransientTestRepo.stop()

    assert {:indeterminate, %{cause: :exception, operation: :append, target: 1}} =
             write(bound, :append, ["s", 0, [r1], []])

    assert Harness.records(TestRepo, c.prefix) == 0
    assert transactions(c) == 0
  end

  test "T8 TRUNCATE removes records without any audit change (disclosed limit)", c do
    assert {:committed, 1} = write(c.bound, :append, ["s", 0, [row("s", 1)], []])
    before = changes(c)
    query!(TestRepo, "TRUNCATE #{c.prefix}.elzoo_log_records CASCADE")
    assert Harness.records(TestRepo, c.prefix) == 0
    assert changes(c) == before
  end

  test "T9 the table owner can disable the triggers and write without audit (disclosed limit)", c do
    assert {:committed, 1} = write(c.bound, :append, ["s", 0, [row("s", 1)], []])
    before = changes(c)
    query!(TestRepo, "ALTER TABLE #{c.prefix}.elzoo_log_records DISABLE TRIGGER USER")
    assert {:error, :trigger_disabled} = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
    assert {:committed, 2} = write(c.store, :append, ["s", 1, [row("s", 2)], []])
    assert changes(c) == before
    query!(TestRepo, "ALTER TABLE #{c.prefix}.elzoo_log_records ENABLE TRIGGER USER")
    assert :ok = AuditLog.verify(TestRepo, c.prefix, c.carbonite)

    # a superuser can also switch triggers off for the session; only shown where available
    if Harness.superuser?(TestRepo) do
      replica =
        TestRepo.checkout(fn ->
          query!(TestRepo, "SET session_replication_role = replica")

          try do
            write(c.store, :append, ["s", 2, [row("s", 3)], []])
          after
            query!(TestRepo, "RESET session_replication_role")
          end
        end)

      assert {:committed, 3} = replica
      assert changes(c) == before
    else
      IO.puts(
        "ELZOO AUDIT T9 session_replication_role NOT EXERCISED: connected role is not superuser"
      )
    end
  end

  @tag install: [audit: false]
  test "opt-in: without the migration the ready Store behaves as before and no audit object exists",
       c do
    # Bindings record nothing without the migration; verify/3 says so.
    assert {:error, :not_installed} = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
    assert {:committed, 1} = write(c.store, :append, ["s", 0, [row("s", 1)], []])

    assert {:conflict, %{expected: 0, observed: 1}} =
             write(c.store, :append, ["s", 0, [row("s", 1)], []])

    assert {:committed, 2} = write(c.bound, :append, ["s", 1, [row("s", 2)], []])

    assert query!(
             TestRepo,
             "SELECT count(*) FROM pg_trigger t JOIN pg_class r ON r.oid = t.tgrelid JOIN pg_namespace n ON n.oid = r.relnamespace WHERE n.nspname = $1 AND NOT t.tgisinternal",
             [c.prefix]
           ).rows == [[0]]

    assert query!(TestRepo, "SELECT count(*) FROM pg_namespace WHERE nspname = $1", [c.carbonite]).rows ==
             [[0]]
  end

  test "T14 T10 definer functions: fixed search_path, named non-superuser owner, every migration path; application role boundary",
       c do
    owner = owner_role!(c)
    assert_secured!(c, owner)

    # Carbonite recreates capture_changes() with CREATE OR REPLACE on a later migration: the
    # attributes are lost, verify/3 reports it, secure/1 restores them.
    run_as_migration(fn -> Carbonite.Migrations.up(12, carbonite_prefix: c.carbonite) end)
    assert {:error, :not_secured} = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
    run_as_migration(fn -> Elzoo.AuditLog.Migration.secure(c.carbonite) end)
    assert_secured!(c, owner)

    # down then up again
    run_as_migration(fn ->
      Elzoo.AuditLog.Migration.down(store_prefix: c.prefix, carbonite_prefix: c.carbonite)
    end)

    assert {:error, :not_installed} = AuditLog.verify(TestRepo, c.prefix, c.carbonite)

    run_as_migration(fn ->
      Elzoo.AuditLog.Migration.up(store_prefix: c.prefix, carbonite_prefix: c.carbonite)
    end)

    owner = owner_role!(c)
    assert_secured!(c, owner)
    assert {:committed, 1} = write(c.bound, :append, ["s", 0, [row("s", 1)], []])

    if Harness.role_capable?(TestRepo),
      do: application_role!(c),
      else:
        IO.puts(
          "ELZOO AUDIT T10 application role NOT EXERCISED: connected role cannot create roles"
        )
  end

  # The audit owner named by the fixture: the connected migration role when it is not a
  # superuser (the hosted CI role); otherwise a dedicated NOLOGIN non-superuser role that takes
  # ownership of every audit object.
  defp owner_role!(c) do
    if Harness.superuser?(TestRepo) do
      role = "elzoo_audit_owner_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

      query!(
        TestRepo,
        "CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS"
      )

      on_exit(fn -> drop_role(role) end)
      query!(TestRepo, "ALTER SCHEMA #{c.carbonite} OWNER TO #{role}")

      for [kind, name] <-
            query!(
              TestRepo,
              """
              SELECT 'TABLE', quote_ident(c.relname) FROM pg_class c
              WHERE c.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = $1) AND c.relkind IN ('r', 'p')
              UNION ALL
              SELECT 'SEQUENCE', quote_ident(c.relname) FROM pg_class c
              WHERE c.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = $1) AND c.relkind = 'S'
                AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype IN ('a', 'i'))
              UNION ALL
              SELECT 'FUNCTION', p.oid::regprocedure::text FROM pg_proc p WHERE p.pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = $1)
              """,
              [c.carbonite]
            ).rows do
        target = if kind == "FUNCTION", do: name, else: "#{c.carbonite}.#{name}"
        query!(TestRepo, "ALTER #{kind} #{target} OWNER TO #{role}")
      end

      role
    else
      [[role]] = query!(TestRepo, "SELECT current_user::text").rows
      role
    end
  end

  defp assert_secured!(c, owner) do
    assert :ok = AuditLog.verify(TestRepo, c.prefix, c.carbonite)

    rows =
      query!(
        TestRepo,
        """
        SELECT p.proname, p.prosecdef, p.proconfig, pg_get_userbyid(p.proowner), r.rolsuper
        FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
        WHERE p.pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = $1) AND p.proname IN ('capture_changes', 'elzoo_attribute')
        ORDER BY p.proname
        """,
        [c.carbonite]
      ).rows

    assert rows == [
             ["capture_changes", true, ["search_path=pg_catalog, pg_temp"], owner, false],
             ["elzoo_attribute", true, ["search_path=pg_catalog, pg_temp"], owner, false]
           ]
  end

  defp run_as_migration(fun) do
    :persistent_term.put({__MODULE__.Step, :fun}, fun)
    version = 1_000_000 + System.unique_integer([:positive, :monotonic])

    :ok =
      Ecto.Migrator.up(TestRepo, version, __MODULE__.Step, log: false, prefix: carbonite_of(fun))
  end

  defp carbonite_of(_), do: :persistent_term.get({__MODULE__, :carbonite})

  defmodule Step do
    @moduledoc false
    use Ecto.Migration
    def up, do: :persistent_term.get({__MODULE__, :fun}).()
    def down, do: :ok
  end

  defp application_role!(c) do
    role = "elzoo_audit_app_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

    query!(
      TestRepo,
      "CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS"
    )

    on_exit(fn -> drop_role(role) end)
    query!(TestRepo, "GRANT USAGE ON SCHEMA #{c.prefix} TO #{role}")

    query!(
      TestRepo,
      "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA #{c.prefix} TO #{role}"
    )

    assert query!(
             TestRepo,
             """
             SELECT r.rolsuper, r.rolcreaterole, r.rolcreatedb, r.rolcanlogin, r.rolbypassrls,
                    has_database_privilege($1, current_database(), 'CREATE'),
                    has_schema_privilege($1, $2, 'USAGE'), has_schema_privilege($1, $2, 'CREATE'),
                    EXISTS (SELECT 1 FROM pg_tables WHERE tableowner = $1)
             FROM pg_roles r WHERE r.rolname = $1
             """,
             [role, c.carbonite]
           ).rows == [[false, false, false, false, false, false, false, false, false]]

    results =
      TestRepo.checkout(fn ->
        query!(TestRepo, "SET ROLE #{role}")

        try do
          attempt = fn sql ->
            case Ecto.Adapters.SQL.query(TestRepo, sql, []) do
              {:ok, _} -> :ok
              {:error, %Postgrex.Error{postgres: %{code: code}}} -> code
            end
          end

          %{
            bound: write(c.bound, :append, ["r", 0, [row("r", 1)], []]),
            unbound: write(c.store, :append, ["r", 1, [row("r", 2)], []]),
            insert:
              attempt.(
                "INSERT INTO #{c.carbonite}.transactions (meta, inserted_at) VALUES ('{}', now())"
              ),
            update: attempt.("UPDATE #{c.carbonite}.changes SET op = 'insert'"),
            delete: attempt.("DELETE FROM #{c.carbonite}.transactions"),
            truncate: attempt.("TRUNCATE #{c.carbonite}.changes"),
            config: attempt.("UPDATE #{c.carbonite}.triggers SET mode = 'ignore'"),
            disable: attempt.("ALTER TABLE #{c.prefix}.elzoo_log_records DISABLE TRIGGER USER"),
            schema: attempt.("CREATE SCHEMA elzoo_audit_forbidden_probe")
          }
        after
          query!(TestRepo, "RESET ROLE")
        end
      end)

    assert {:committed, 1} = results.bound
    assert refused?(results.unbound)

    for key <- [:insert, :update, :delete, :truncate, :config, :disable, :schema],
        do: assert(results[key] == :insufficient_privilege, "#{key}")

    assert [%{"actor" => "user:1"}, "insert", ["1", "r"], _] = List.last(changes(c))
    reader_role!(c, role)
  end

  # Reads under the production grants: the application role cannot read the audit log; a
  # separate reader role with USAGE and SELECT can, and cannot write it.
  defp reader_role!(c, app) do
    reader = "elzoo_audit_reader_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

    query!(
      TestRepo,
      "CREATE ROLE #{reader} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS"
    )

    on_exit(fn -> drop_role(reader) end)
    query!(TestRepo, "GRANT USAGE ON SCHEMA #{c.carbonite} TO #{reader}")

    query!(
      TestRepo,
      "GRANT SELECT ON #{c.carbonite}.transactions, #{c.carbonite}.changes TO #{reader}"
    )

    rule = %{keep_days: 1, effective_from: ~D[2000-01-01]}
    now = ~U[2100-01-01 00:00:00Z]

    as = fn role, fun ->
      TestRepo.checkout(fn ->
        query!(TestRepo, "SET ROLE #{role}")

        try do
          fun.()
        after
          query!(TestRepo, "RESET ROLE")
        end
      end)
    end

    assert {:error, :insufficient_privilege} =
             as.(app, fn -> AuditLog.read(TestRepo, c.carbonite) end)

    assert {:error, :insufficient_privilege} =
             as.(app, fn -> Retention.expired(TestRepo, c.carbonite, rule, now, 10) end)

    assert {:ok, [%{actor: "user:1", changes: [%{stream: "r", sequence: 1}]}]} =
             as.(reader, fn -> AuditLog.read(TestRepo, c.carbonite, stream: "r") end)

    assert {:ok, [_ | _]} =
             as.(reader, fn -> Retention.expired(TestRepo, c.carbonite, rule, now, 10) end)

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             as.(reader, fn ->
               Ecto.Adapters.SQL.query(
                 TestRepo,
                 "DELETE FROM #{c.carbonite}.transactions",
                 []
               )
             end)
  end

  defp drop_role(role) do
    Ecto.Adapters.SQL.query(TestRepo, "DROP OWNED BY #{role}", [], log: false)
    Ecto.Adapters.SQL.query(TestRepo, "DROP ROLE IF EXISTS #{role}", [], log: false)
  end

  defp same_nonce([first | rest]) do
    [
      first
      | Enum.map(rest, fn r ->
          %{r | nonce: first.nonce} |> then(&%{&1 | digest: Log.digest(&1)})
        end)
    ]
  end

  # ── ELZ-489: the stream index and the read through it ──────────────────

  defmodule ConcurrentStep do
    @moduledoc false
    use Ecto.Migration
    @disable_ddl_transaction true
    @disable_migration_lock true
    def up, do: :persistent_term.get({__MODULE__, :fun}).()
    def down, do: :ok
  end

  defp run_concurrently(c, fun, repo \\ TestRepo) do
    :persistent_term.put({ConcurrentStep, :fun}, fun)
    version = 2_000_000 + System.unique_integer([:positive, :monotonic])
    Ecto.Migrator.up(repo, version, ConcurrentStep, log: false, prefix: c.carbonite)
  end

  # Copies the audit transaction `tx` and its changes `n` times (as the audit owner), as
  # transactions first..first + n - 1 (default: right after `tx`).
  defp grow!(c, tx, n, first \\ nil) do
    first = first || tx + 1

    query!(TestRepo, "ALTER TABLE #{c.carbonite}.transactions DISABLE TRIGGER USER")

    query!(
      TestRepo,
      """
      WITH copies AS (
        INSERT INTO #{c.carbonite}.transactions (id, xact_id, meta, inserted_at)
        SELECT $3::bigint + g - 1, ($3::bigint + g + 1000000000)::text::xid8, t.meta, t.inserted_at
        FROM #{c.carbonite}.transactions t, generate_series(1, $2::int) g WHERE t.id = $1
        RETURNING id, xact_id)
      INSERT INTO #{c.carbonite}.changes (transaction_id, transaction_xact_id, op, table_prefix,
        table_name, table_pk, data, changed, changed_from)
      SELECT copies.id, copies.xact_id, ch.op, ch.table_prefix, ch.table_name, ch.table_pk,
             ch.data, ch.changed, ch.changed_from
      FROM copies, #{c.carbonite}.changes ch WHERE ch.transaction_id = $1
      """,
      [tx, n, first]
    )

    query!(TestRepo, "ALTER TABLE #{c.carbonite}.transactions ENABLE TRIGGER USER")
    query!(TestRepo, "ANALYZE #{c.carbonite}.transactions")
    query!(TestRepo, "ANALYZE #{c.carbonite}.changes")
  end

  # The read statement of the base revision (main at 5eb2d6fd), the oracle for the results.
  defp base_read(c, cursor, stream, limit) do
    query!(
      TestRepo,
      """
      SELECT t.id, c.op, c.table_pk, c.data
      FROM #{c.carbonite}.transactions t
      JOIN #{c.carbonite}.changes c ON c.transaction_id = t.id
      WHERE t.id IN (
        SELECT t2.id FROM #{c.carbonite}.transactions t2
        WHERE t2.id > $1 AND ($2::text IS NULL OR EXISTS (
          SELECT 1 FROM #{c.carbonite}.changes c2
          WHERE c2.transaction_id = t2.id AND c2.table_pk[2] = $2))
        ORDER BY t2.id LIMIT $3)
      ORDER BY t.id, c.id
      """,
      [cursor, stream, limit]
    ).rows
  end

  defp flat(pages),
    do:
      for(
        tx <- pages,
        ch <- tx.changes,
        do: [tx.transaction_id, ch.op, [Integer.to_string(ch.sequence), ch.stream], ch.data]
      )

  defp read!(c, opts) do
    {:ok, page} = AuditLog.read(TestRepo, c.carbonite, opts)
    page
  end

  defp index_row(c),
    do:
      query!(
        TestRepo,
        """
        SELECT pg_get_indexdef(i.indexrelid), i.indisvalid FROM pg_index i
        JOIN pg_class x ON x.oid = i.indexrelid JOIN pg_namespace n ON n.oid = x.relnamespace
        WHERE n.nspname = $1 AND x.relname = 'elzoo_audit_changes_stream'
        """,
        [c.carbonite]
      ).rows

  test "ELZ-489 read results equal the base statement, with and without a stream", c do
    for n <- 1..4 do
      assert {:committed, ^n} = write(c.bound, :append, ["quiet", n - 1, [row("quiet", n)], []])
      batch = same_nonce([row("busy", 2 * n - 1), row("busy", 2 * n)])
      assert {:committed, _} = write(c.bound, :append, ["busy", 2 * n - 2, batch, []])
    end

    # A retention of busy through 3 (anchored on a checkpoint, which is not audited).
    {:ok, rows, _} = Log.Store.read(c.store, :read, ["busy", 1, 10])
    snapshot = Log.replay(rows, 8, Harness.fold())

    assert {:committed, _} =
             Elzoo.Checkpoint.take(
               {c.store, snapshot, Harness.limits()},
               "busy",
               1,
               &Integer.to_string/1
             )

    assert {:committed, _} = write(c.bound, :retain, ["busy", 0, 3, :crypto.strong_rand_bytes(16)])
    all = read!(c, limit: 1000)
    assert length(all) == 9
    middle = Enum.at(all, 4).transaction_id

    for stream <- [nil, "quiet", "busy", "absent"], limit <- [1, 3, 1000], cursor <- [0, middle] do
      opts = [limit: limit, after: cursor] ++ if(stream, do: [stream: stream], else: [])
      assert flat(read!(c, opts)) == base_read(c, cursor, stream, limit), inspect(opts)
    end

    # A walk with limit 1 visits every transaction of the stream once, in order.
    walk = fn stream ->
      Stream.unfold(0, fn cursor ->
        case read!(c, stream: stream, limit: 1, after: cursor) do
          [] -> nil
          [tx] -> {tx.transaction_id, tx.transaction_id}
        end
      end)
      |> Enum.to_list()
    end

    busy = walk.("busy")
    assert length(busy) == 5 and busy == Enum.sort(Enum.uniq(busy))

    assert walk.("quiet") ==
             for(tx <- read!(c, stream: "quiet", limit: 1000), do: tx.transaction_id)
  end

  test "ELZ-489 a transaction with changes of two streams returns only the asked stream's changes",
       c do
    assert {:committed, 1} = write(c.bound, :append, ["quiet", 0, [row("quiet", 1)], []])
    [[tx]] = query!(TestRepo, "SELECT max(id) FROM #{c.carbonite}.transactions").rows

    # As the audit owner, a second change of another stream in the same transaction.
    query!(
      TestRepo,
      """
      INSERT INTO #{c.carbonite}.changes (transaction_id, transaction_xact_id, op, table_prefix,
        table_name, table_pk, data, changed, changed_from)
      SELECT transaction_id, transaction_xact_id, op, table_prefix, table_name,
             ARRAY['9', 'busy']::varchar[], data, changed, changed_from
      FROM #{c.carbonite}.changes WHERE transaction_id = $1
      """,
      [tx]
    )

    assert [%{changes: [%{stream: "quiet", sequence: 1}]}] = read!(c, stream: "quiet")
    assert [%{changes: [%{stream: "busy", sequence: 9}]}] = read!(c, stream: "busy")
    assert [%{changes: [_, _]}] = read!(c, [])
  end

  test "ELZ-489 a stream read uses the stream index and does not scan the changes table", c do
    assert {:committed, 1} = write(c.bound, :append, ["quiet", 0, [row("quiet", 1)], []])
    assert {:committed, 1} = write(c.bound, :append, ["busy", 0, [row("busy", 1)], []])
    [[busy_tx]] = query!(TestRepo, "SELECT max(id) FROM #{c.carbonite}.transactions").rows

    # Grow the audit tables by copying the busy transaction and its change (as the owner).
    grow!(c, busy_tx, 20_000)

    [quiet] = read!(c, stream: "quiet")
    assert read!(c, stream: "quiet", after: quiet.transaction_id) == []

    # The statement read/3 sends, captured from the Repo's query telemetry.
    handler = make_ref()
    test = self()

    :telemetry.attach(
      handler,
      [:elzoo, :audit_log, :test_repo, :query],
      fn _, _, meta, _ -> send(test, {:sql, meta.query, meta.params}) end,
      nil
    )

    read!(c, stream: "quiet", after: quiet.transaction_id)
    :telemetry.detach(handler)
    assert_received {:sql, sql, params}

    [[[plan]]] =
      [query!(TestRepo, "EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params).rows]

    plan = if is_binary(plan), do: Jason.decode!(plan), else: plan
    nodes = nodes(hd(plan)["Plan"])
    changes = Enum.filter(nodes, &(&1["Relation Name"] == "changes"))
    refute Enum.any?(changes, &(&1["Node Type"] =~ "Seq Scan")), inspect(changes)

    [scan | _] = Enum.filter(nodes, &(&1["Index Name"] == "elzoo_audit_changes_stream"))
    assert scan["Node Type"] in ["Index Scan", "Index Only Scan"]
    assert scan["Index Cond"] =~ "(table_pk[2])::text"
    assert scan["Index Cond"] =~ "transaction_id >"
    assert scan["Actual Rows"] == 0
    read = rows_read(changes)
    # quiet has no change after the cursor: nothing of changes is read.
    assert read == 0

    # The base revision's statement on the same data, without the stream index (dropped in a
    # transaction that is rolled back), scans changes: the issue's cost.
    {:error, {:plan, [[base]]}} =
      TestRepo.transaction(fn ->
        query!(TestRepo, "DROP INDEX #{c.carbonite}.elzoo_audit_changes_stream")

        TestRepo.rollback(
          {:plan,
           query!(
             TestRepo,
             """
             EXPLAIN (ANALYZE, FORMAT JSON)
             SELECT t.id FROM #{c.carbonite}.transactions t
             JOIN #{c.carbonite}.changes c ON c.transaction_id = t.id
             WHERE t.id IN (
               SELECT t2.id FROM #{c.carbonite}.transactions t2
               WHERE t2.id > $1 AND ($2::text IS NULL OR EXISTS (
                 SELECT 1 FROM #{c.carbonite}.changes c2
                 WHERE c2.transaction_id = t2.id AND c2.table_pk[2] = $2))
               ORDER BY t2.id LIMIT $3)
             """,
             [quiet.transaction_id, "quiet", 100]
           ).rows}
        )
      end)

    base = if is_binary(base), do: Jason.decode!(base), else: base
    base_changes = Enum.filter(nodes(hd(base)["Plan"]), &(&1["Relation Name"] == "changes"))
    assert Enum.any?(base_changes, &(&1["Node Type"] =~ "Seq Scan"))

    IO.puts(
      "ELZ-489 stream read over 20,002 transactions: changes rows read #{read}, " <>
        "#{hd(plan)["Execution Time"]} ms; base statement #{hd(base)["Execution Time"]} ms with a sequential scan of changes"
    )
  end

  defp nodes(node), do: [node | Enum.flat_map(Map.get(node, "Plans", []), &nodes/1)]

  defp rows_read(scans),
    do:
      scans
      |> Enum.map(
        &((&1["Actual Rows"] + Map.get(&1, "Rows Removed by Filter", 0) +
             Map.get(&1, "Rows Removed by Index Recheck", 0)) * &1["Actual Loops"])
      )
      |> Enum.sum()

  test "ELZ-489 a stream page reads only the stream's changes inside the page", c do
    assert {:committed, 1} = write(c.bound, :append, ["quiet", 0, [row("quiet", 1)], []])
    [[quiet_tx]] = query!(TestRepo, "SELECT max(id) FROM #{c.carbonite}.transactions").rows
    assert {:committed, 1} = write(c.bound, :append, ["busy", 0, [row("busy", 1)], []])
    [[busy_tx]] = query!(TestRepo, "SELECT max(id) FROM #{c.carbonite}.transactions").rows

    # 20,000 busy transactions, then 40 quiet ones after them.
    grow!(c, busy_tx, 20_000)
    first = busy_tx + 20_001
    grow!(c, quiet_tx, 40, first)

    # A page of 5 from the middle of the quiet transactions: 30 quiet changes lie before the
    # cursor and 5 after the page.
    cursor = first + 29
    page = read!(c, stream: "quiet", after: cursor, limit: 5)
    assert Enum.map(page, & &1.transaction_id) == Enum.to_list((cursor + 1)..(cursor + 5))
    assert Enum.all?(page, &match?([%{stream: "quiet"}], &1.changes))

    handler = make_ref()
    test = self()

    :telemetry.attach(
      handler,
      [:elzoo, :audit_log, :test_repo, :query],
      fn _, _, meta, _ -> send(test, {:sql, meta.query, meta.params}) end,
      nil
    )

    # A page of 5, and a page whose limit (1,000) passes the 10 quiet transactions left.
    read!(c, stream: "quiet", after: cursor, limit: 5)
    assert length(read!(c, stream: "quiet", after: cursor, limit: 1000)) == 10
    :telemetry.detach(handler)
    assert_received {:sql, sql, params}
    assert_received {:sql, ^sql, params_1000}

    # The planner's own choice, a generic plan, and each join method forced in turn: the bound
    # must hold whatever join reads the outer changes.
    settings = [
      [],
      ["plan_cache_mode = force_generic_plan"],
      ["enable_nestloop = off", "enable_hashjoin = off"],
      ["enable_nestloop = off", "enable_mergejoin = off"]
    ]

    for {params, page} <- [{params, 5}, {params_1000, 10}], mode <- settings do
      {:error, {:plan, [[plan]]}} =
        TestRepo.transaction(fn ->
          for setting <- mode, do: query!(TestRepo, "SET LOCAL #{setting}")

          TestRepo.rollback(
            {:plan, query!(TestRepo, "EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params).rows}
          )
        end)

      plan = if is_binary(plan), do: Jason.decode!(plan), else: plan
      changes = Enum.filter(nodes(hd(plan)["Plan"]), &(&1["Relation Name"] == "changes"))
      refute Enum.any?(changes, &(&1["Node Type"] =~ "Seq Scan")), inspect(changes)

      # The page scan reads at most one more than the page; the outer read only the page's
      # quiet changes: never one of the 31 quiet changes before the cursor.
      assert rows_read(changes) <= page + 1 + page, inspect({mode, page, changes})
    end
  end

  test "ELZ-489 add_stream_index/1 upgrades an earlier install, and verify/3 reports a missing or invalid index",
       c do
    [installed] = index_row(c)
    assert {_, true} = List.to_tuple(installed)
    query!(TestRepo, "DROP INDEX #{c.carbonite}.elzoo_audit_changes_stream")
    assert {:error, :stream_index_missing} = AuditLog.verify(TestRepo, c.prefix, c.carbonite)

    add = fn -> Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite) end
    assert :ok = run_concurrently(c, add)
    assert index_row(c) == [installed]
    assert :ok = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
    # A repeat on the valid index is a no-op.
    assert :ok = run_concurrently(c, add)
    assert index_row(c) == [installed]

    # An index of that name on another table, or with other columns, is not the stream index.
    query!(TestRepo, "DROP INDEX #{c.carbonite}.elzoo_audit_changes_stream")

    # ... and the step refuses it instead of recording a migration over the wrong index.
    for ddl <- [
          "ON #{c.carbonite}.transactions (id)",
          "ON #{c.carbonite}.changes (transaction_id)",
          "ON #{c.carbonite}.changes (transaction_id, ((table_pk[2])::text))",
          "ON #{c.carbonite}.changes (((table_pk[2])::text), transaction_id) WHERE transaction_id > 0",
          # A UNIQUE copy of the right definition (only uniqueness differs).
          "UNIQUE ON #{c.carbonite}.changes (((table_pk[2])::text), transaction_id)"
        ] do
      create =
        case ddl do
          "UNIQUE " <> rest -> "CREATE UNIQUE INDEX elzoo_audit_changes_stream " <> rest
          _ -> "CREATE INDEX elzoo_audit_changes_stream #{ddl}"
        end

      query!(TestRepo, create)
      assert {:error, :stream_index_missing} = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
      assert_raise RuntimeError, ~r/another definition/, fn -> run_concurrently(c, add) end
      query!(TestRepo, "DROP INDEX #{c.carbonite}.elzoo_audit_changes_stream")
    end

    assert :ok = run_concurrently(c, add)

    # An index left invalid by a cancelled concurrent build: a writer's open transaction holds
    # a ROW EXCLUSIVE lock on changes, the build commits its catalog entry and then waits for
    # that writer until the statement_timeout of the one connection of SingleTestRepo ends it.
    query!(TestRepo, "DROP INDEX #{c.carbonite}.elzoo_audit_changes_stream")
    parent = self()

    holder =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          query!(TestRepo, "LOCK TABLE #{c.carbonite}.changes IN ROW EXCLUSIVE MODE")
          send(parent, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :held, 5_000

    cancelled =
      try do
        run_concurrently(
          c,
          fn ->
            Ecto.Migration.execute("SET statement_timeout = '2s'")
            add.()
          end,
          SingleTestRepo
        )
      rescue
        e in Postgrex.Error -> e.postgres.code
      after
        query!(SingleTestRepo, "RESET statement_timeout")
        send(holder.pid, :release)
        Task.await(holder)
      end

    assert cancelled == :query_canceled
    assert [[_, false]] = index_row(c)
    assert {:error, :stream_index_missing} = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
    # The step refuses the invalid index instead of skipping it.
    assert_raise RuntimeError, ~r/is invalid/, fn -> run_concurrently(c, add) end

    # The README recovery: drop the invalid index, then run the step again.
    query!(TestRepo, "DROP INDEX CONCURRENTLY #{c.carbonite}.elzoo_audit_changes_stream")
    assert :ok = run_concurrently(c, add)
    assert index_row(c) == [installed]

    assert :ok = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
  end

  test "ELZ-489 a fresh database replays up/1 then add_stream_index/1", c do
    # The consumer's history after an upgrade, replayed on an empty database: this revision's
    # up/1 (the setup ran it) already created the index; the step finds it and does nothing.
    [installed] = index_row(c)
    add = fn -> Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite) end
    assert :ok = run_concurrently(c, add)
    assert index_row(c) == [installed]
    assert :ok = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
  end

  test "ELZ-489 a same-named index with the right definition on another table is not the stream index",
       c do
    # A copy of changes in the audit schema with the same columns, and on it an index with the
    # name and the exact definition after USING; the real index is absent. Only the table and
    # schema condition tells them apart.
    query!(TestRepo, "DROP INDEX #{c.carbonite}.elzoo_audit_changes_stream")
    query!(TestRepo, "CREATE TABLE #{c.carbonite}.changes_copy (LIKE #{c.carbonite}.changes)")

    query!(
      TestRepo,
      "CREATE INDEX elzoo_audit_changes_stream ON #{c.carbonite}.changes_copy (((table_pk[2])::text), transaction_id)"
    )

    assert [[_, true]] = index_row(c)
    assert {:error, :stream_index_missing} = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
    add = fn -> Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite) end
    assert_raise RuntimeError, ~r/another definition/, fn -> run_concurrently(c, add) end
  end

  test "ELZ-489 the identity check holds under quote_all_identifiers", c do
    [installed] = index_row(c)

    assert {:error, {:ok, :ok}} =
             TestRepo.transaction(fn ->
               query!(TestRepo, "SET LOCAL quote_all_identifiers = on")
               TestRepo.rollback({:ok, AuditLog.verify(TestRepo, c.prefix, c.carbonite)})
             end)

    query!(SingleTestRepo, "SET quote_all_identifiers = on")
    add = fn -> Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite) end

    try do
      assert :ok = run_concurrently(c, add, SingleTestRepo)
      # The step leaves the session's setting as it found it.
      assert [["on"]] = query!(SingleTestRepo, "SHOW quote_all_identifiers").rows
      assert :ok = AuditLog.verify(SingleTestRepo, c.prefix, c.carbonite)
    after
      query!(SingleTestRepo, "RESET quote_all_identifiers")
    end

    assert index_row(c) == [installed]

    # Off, and with the audit schema on the search_path (which drops the table's qualification
    # from pg_get_indexdef, before USING), verify/3 is :ok too.
    assert :ok = AuditLog.verify(TestRepo, c.prefix, c.carbonite)

    assert {:error, {:ok, :ok}} =
             TestRepo.transaction(fn ->
               query!(TestRepo, "SET LOCAL search_path TO #{c.carbonite}, public")
               TestRepo.rollback({:ok, AuditLog.verify(TestRepo, c.prefix, c.carbonite)})
             end)
  end

  test "ELZ-489 the identity check sets the caller's quote_all_identifiers back", c do
    show = fn repo -> query!(repo, "SHOW quote_all_identifiers").rows end

    # verify/3 in an explicit transaction, with the value from SET LOCAL and from the session,
    # for the index that is there and for a schema with no index.
    for {repo, set_local?} <- [{TestRepo, true}, {SingleTestRepo, false}] do
      if not set_local?, do: query!(repo, "SET quote_all_identifiers = on")

      try do
        {:ok, after_check} =
          repo.transaction(fn ->
            if set_local?, do: query!(repo, "SET LOCAL quote_all_identifiers = on")
            assert [["on"]] = show.(repo)
            assert :ok = AuditLog.verify(repo, c.prefix, c.carbonite)
            assert [["on"]] = show.(repo)

            assert :missing =
                     Elzoo.AuditLog.Migration.stream_index_state(
                       &query!(repo, &1, &2).rows,
                       "elzoo_absent_schema"
                     )

            show.(repo)
          end)

        assert after_check == [["on"]]
      after
        query!(repo, "RESET quote_all_identifiers")
      end
    end

    # Off stays off.
    {:ok, off} =
      TestRepo.transaction(fn ->
        {AuditLog.verify(TestRepo, c.prefix, c.carbonite), show.(TestRepo)}
      end)

    assert off == {:ok, [["off"]]}

    # The add-index step inside the migration's transaction, after SET LOCAL.
    test = self()

    run_as_migration(fn ->
      TestRepo.query!("SET LOCAL quote_all_identifiers = on", [], log: false)
      :ok = Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite)
      send(test, {:after_step, TestRepo.query!("SHOW quote_all_identifiers", [], log: false).rows})
    end)

    assert_receive {:after_step, [["on"]]}
  end

  test "ELZ-489 down then up keeps the stream index", c do
    opts = [store_prefix: c.prefix, carbonite_prefix: c.carbonite]
    run_as_migration(fn -> Elzoo.AuditLog.Migration.down(opts) end)
    assert index_row(c) == []
    run_as_migration(fn -> Elzoo.AuditLog.Migration.up(opts) end)
    assert [[_, true]] = index_row(c)
    assert :ok = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
  end

  # ── ELZ-526: the fixed search_path in both stored forms ──

  @quoted ~s(search_path="pg_catalog", "pg_temp")

  defp proconfigs(c) do
    query!(
      TestRepo,
      """
      SELECT p.proname, p.proconfig FROM pg_proc p
      WHERE p.pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = $1)
        AND p.proname IN ('capture_changes', 'elzoo_attribute')
      ORDER BY p.proname
      """,
      [c.carbonite]
    ).rows
  end

  # verify/3 from one session with quote_all_identifiers off and from one with it on.
  defp verify_both(c) do
    assert [["off"]] = query!(TestRepo, "SHOW quote_all_identifiers").rows
    off = AuditLog.verify(TestRepo, c.prefix, c.carbonite)
    query!(SingleTestRepo, "SET quote_all_identifiers = on")

    try do
      assert [["on"]] = query!(SingleTestRepo, "SHOW quote_all_identifiers").rows
      {off, AuditLog.verify(SingleTestRepo, c.prefix, c.carbonite)}
    after
      query!(SingleTestRepo, "RESET quote_all_identifiers")
    end
  end

  # Both trigger functions altered by `clause` in a transaction with quote_all_identifiers `qai`.
  defp alter_both(c, qai, clause) do
    {:ok, _} =
      TestRepo.transaction(fn ->
        query!(TestRepo, "SET LOCAL quote_all_identifiers = #{qai}")

        for f <- ~w(capture_changes elzoo_attribute),
            do: query!(TestRepo, "ALTER FUNCTION #{c.carbonite}.#{f}() #{clause}")
      end)
  end

  test "ELZ-526 secured_under_quoted_identifiers: secure/1 in a migration with quote_all_identifiers on is verified",
       c do
    run_as_migration(fn ->
      Ecto.Migration.execute("SET LOCAL quote_all_identifiers = on")
      Elzoo.AuditLog.Migration.secure(c.carbonite)
    end)

    assert proconfigs(c) == [["capture_changes", [@quoted]], ["elzoo_attribute", [@quoted]]]
    assert verify_both(c) == {:ok, :ok}
  end

  test "ELZ-526 install_under_quoted_identifiers: up/1 in a migration with quote_all_identifiers on is verified",
       c do
    opts = [store_prefix: c.prefix, carbonite_prefix: c.carbonite]
    run_as_migration(fn -> Elzoo.AuditLog.Migration.down(opts) end)

    run_as_migration(fn ->
      Ecto.Migration.execute("SET LOCAL quote_all_identifiers = on")
      Elzoo.AuditLog.Migration.up(opts)
    end)

    assert proconfigs(c) == [["capture_changes", [@quoted]], ["elzoo_attribute", [@quoted]]]
    assert verify_both(c) == {:ok, :ok}
  end

  test "ELZ-526 other_search_paths_refused: another search_path or SECURITY INVOKER is not secured under both settings",
       c do
    # Every near miss is written under both settings and read from both sessions; the paths
    # that verify/3 does not refuse are collected, so a loosened check names each one it lets
    # through.
    near_misses = [
      "public, pg_temp",
      "pg_catalog, pg_temp, public",
      "pg_temp, pg_catalog",
      "pg_catalog",
      ~s("PG_CATALOG", pg_temp)
    ]

    accepted =
      for qai <- ~w(off on), path <- near_misses do
        alter_both(c, qai, "SET search_path = #{path}")

        refute Enum.any?(proconfigs(c), fn [_, config] ->
                 config in [["search_path=pg_catalog, pg_temp"], [@quoted]]
               end)

        {qai, path, verify_both(c)}
      end
      |> Enum.reject(fn {_, _, r} -> r == {{:error, :not_secured}, {:error, :not_secured}} end)

    assert accepted == []

    for qai <- ~w(off on) do
      # control: the right path in this setting's stored form is verified
      alter_both(c, qai, "SECURITY DEFINER SET search_path = pg_catalog, pg_temp")
      assert verify_both(c) == {:ok, :ok}
      alter_both(c, qai, "SECURITY INVOKER")
      assert [["capture_changes", [path]], ["elzoo_attribute", [path]]] = proconfigs(c)
      assert path == if(qai == "on", do: @quoted, else: "search_path=pg_catalog, pg_temp")
      assert verify_both(c) == {{:error, :not_secured}, {:error, :not_secured}}
      alter_both(c, qai, "SECURITY DEFINER")
    end
  end
end
