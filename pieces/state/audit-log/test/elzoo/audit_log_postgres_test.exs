# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/audit_log_test_helper.exs", __DIR__)

defmodule Elzoo.AuditLog.PostgresTest do
  use ExUnit.Case, async: false
  alias Elzoo.AuditLog

  alias Elzoo.AuditLog.{
    AdminRepo,
    AppRepo,
    AppSingleRepo,
    Harness,
    Retention,
    SingleTestRepo,
    TestRepo,
    TransientTestRepo
  }

  alias Elzoo.AuditLog.Definitions
  alias Elzoo.DurableLog, as: Log
  import Harness, only: [query!: 2, query!: 3, row: 2, refused?: 1]

  @a %{actor: "user:1", action: "refund.request", reason: "customer request"}
  @setting Elzoo.AuditLog.Store.setting()

  setup_all do
    :ok = Harness.start!(TestRepo, 8)
    :ok = Harness.start!(SingleTestRepo, 1)
    :ok = Harness.start_app!(AppRepo, 4)
    :ok = Harness.start_app!(AppSingleRepo, 1)
    :ok
  end

  setup context do
    if context[:audit_admin], do: setup_admin_fixture(context), else: setup_fixture(context)
  end

  defp setup_admin_fixture(context) do
    marker =
      case context.audit_admin do
        :t9_replica -> "ELZ-584 T9 replica-session"
        :t10_roles -> "ELZ-584 T10 application/reader roles"
        _ -> "ELZ-562 #{context.test}"
      end

    case Harness.start_admin!(TestRepo) do
      :ok ->
        install = Harness.install!(TestRepo, cleanup_repo: AdminRepo)
        Harness.grant_app!(TestRepo, install)
        IO.puts("ELZOO AUDIT #{marker} ADMIN READY")
        Map.put(install, :audit_admin, :ready)

      :not_exercised ->
        IO.puts("ELZOO AUDIT #{marker} NOT EXERCISED: ELZOO_TEST_ADMIN_DATABASE_URL is unset")
        %{audit_admin: :not_exercised}
    end
  end

  defp setup_fixture(context) do
    install =
      Harness.install!(TestRepo, Map.get(context, :install, []))

    on_exit(fn -> Harness.drop!(TestRepo, install) end)
    Harness.grant_app!(TestRepo, install, Map.get(context, :install, []))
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
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)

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
    test "T11 holder killed between write and reset (#{path}): SET LOCAL leaves no residue",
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

      case unquote(path) do
        :commit ->
          # SET LOCAL clears automatically at COMMIT, before the holder even exits.
          assert setting == ""

        :rollback ->
          assert setting =~ "user:dead" and setting =~ hex(r2)
      end

      ref = Process.monitor(holder)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}

      {next, residue} =
        SingleTestRepo.checkout(fn ->
          [[pid]] = query!(SingleTestRepo, "SELECT pg_backend_pid()").rows
          {pid, Harness.setting(SingleTestRepo)}
        end)

      assert residue == ""
      if unquote(path) == :rollback, do: assert(next != backend)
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

    assert {:indeterminate, %{cause: :unavailable, operation: :append, target: 1}} =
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
    assert {:error, :trigger_disabled} = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
    assert {:committed, 2} = write(c.store, :append, ["s", 1, [row("s", 2)], []])
    assert changes(c) == before
    query!(TestRepo, "ALTER TABLE #{c.prefix}.elzoo_log_records ENABLE TRIGGER USER")
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
  end

  @tag audit_admin: :t9_replica
  test "T9 replica-session bypass is an exercised privileged limit", c do
    if c.audit_admin == :ready do
      with_admin_fixture(c, fn ->
        assert not Harness.superuser?(TestRepo)
        assert not Harness.role_capable?(TestRepo)
        store = Harness.store(AppRepo, c.prefix)
        {:ok, bound} = AuditLog.bind(store, @a)
        assert {:committed, 1} = write(bound, :append, ["s", 0, [row("s", 1)], []])
        before = changes(c)

        assert [
                 [
                   %{
                     "actor" => "user:1",
                     "action" => "refund.request",
                     "reason" => "customer request"
                   },
                   "insert",
                   ["1", "s"],
                   _
                 ]
               ] = before

        assert transactions(c) == 1

        AdminRepo.checkout(fn ->
          original = admin_session!()
          assert original.superuser
          assert original.replica == "origin"

          try do
            assert_raise RuntimeError, "injected replica failure", fn ->
              with_replica_session(original, fn ->
                assert admin_session!() == %{original | replica: "replica"}
                raise "injected replica failure"
              end)
            end

            assert admin_session!() == original

            with_replica_session(original, fn ->
              assert admin_session!() == %{original | replica: "replica"}
              admin_store = Harness.store(AdminRepo, c.prefix)
              assert {:committed, 2} = write(admin_store, :append, ["s", 1, [row("s", 2)], []])
            end)

            assert admin_session!() == original
          after
            # Independent safety reset even if a restoration assertion fails.
            query!(AdminRepo, "SELECT set_config('session_replication_role', $1, false)", [
              original.replica
            ])
          end
        end)

        assert {:ok, %{revision: 2}} = Log.Store.read(store, :head, ["s"])
        assert Harness.records(TestRepo, c.prefix) == 2
        assert changes(c) == before
        assert transactions(c) == 1
        assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
        assert {:committed, 3} = write(bound, :append, ["s", 2, [row("s", 3)], []])
        assert {:ok, %{revision: 3}} = Log.Store.read(store, :head, ["s"])
        assert Harness.records(TestRepo, c.prefix) == 3
        assert transactions(c) == 2
        assert [first, [_, "insert", ["3", "s"], _]] = changes(c)
        assert [first] == before
      end)

      IO.puts("ELZOO AUDIT ELZ-584 T9 replica-session PASSED")
    end
  end

  defp admin_session! do
    [[pid, role, session, role_setting, replica, superuser]] =
      query!(
        AdminRepo,
        """
        SELECT pg_backend_pid(), current_user::text, session_user::text,
               current_setting('role'), current_setting('session_replication_role'),
               (SELECT rolsuper FROM pg_roles WHERE rolname = current_user)
        """
      ).rows

    %{
      pid: pid,
      role: role,
      session: session,
      role_setting: role_setting,
      replica: replica,
      superuser: superuser
    }
  end

  defp with_replica_session(original, fun) do
    query!(AdminRepo, "SET session_replication_role = replica")

    try do
      fun.()
    after
      query!(AdminRepo, "SELECT set_config('session_replication_role', $1, false)", [
        original.replica
      ])
    end
  end

  @tag install: [audit: false]
  test "opt-in: without the migration the ready Store behaves as before and no audit object exists",
       c do
    # Bindings record nothing without the migration; verify/3 says so.
    assert {:error, :not_installed} = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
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

  test "T14 definer functions: fixed search_path, named non-superuser owner, every migration path",
       c do
    owner = owner_role!(c)
    assert_secured!(c, owner)

    # Carbonite recreates capture_changes() with CREATE OR REPLACE on a later migration: the
    # attributes are lost, verify/3 reports it, secure/1 restores them.
    run_as_migration(fn -> Carbonite.Migrations.up(12, carbonite_prefix: c.carbonite) end)
    assert {:error, :not_secured} = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
    run_as_migration(fn -> Elzoo.AuditLog.Migration.secure(c.carbonite) end)
    assert_secured!(c, owner)

    # down then up again
    run_as_migration(fn ->
      Elzoo.AuditLog.Migration.down(store_prefix: c.prefix, carbonite_prefix: c.carbonite)
    end)

    assert {:error, :not_installed} = AuditLog.verify(AppRepo, c.prefix, c.carbonite)

    run_as_migration(fn ->
      Elzoo.AuditLog.Migration.up(store_prefix: c.prefix, carbonite_prefix: c.carbonite)
    end)

    # down/1 dropped elzoo_capture_on(): the consumer grants EXECUTE on it again (README Needs).
    Harness.grant_app!(TestRepo, c)

    owner = owner_role!(c)
    assert_secured!(c, owner)
    assert {:committed, 1} = write(c.bound, :append, ["s", 0, [row("s", 1)], []])
  end

  @tag audit_admin: :t10_roles
  test "T10 application and reader role boundaries under the disposable admin fixture", c do
    if c.audit_admin == :ready do
      assert not Harness.superuser?(TestRepo)
      assert not Harness.role_capable?(TestRepo)

      with_admin_fixture(c, fn ->
        # An exception after creating a role must still remove that role and its probe schema.
        failed = new_role_name("failure")
        failed_schema = "#{c.prefix}_failure"

        assert_raise RuntimeError, "injected role creation failure", fn ->
          with_restricted_role(failed, fn ->
            with_probe_schema(failed_schema, fn ->
              query!(AdminRepo, "CREATE SCHEMA #{failed_schema} AUTHORIZATION #{failed}")
              raise "injected role creation failure"
            end)
          end)
        end

        assert_role_absent!(failed)
        assert_schema_absent!(failed_schema)

        app = new_role_name("app")
        reader = new_role_name("reader")

        with_restricted_role(app, fn ->
          with_restricted_role(reader, fn ->
            grant_role_fixtures!(c, app, reader)
            application_and_reader_boundaries!(c, app, reader)
          end)

          assert_role_absent!(reader)
        end)

        assert_role_absent!(app)
      end)

      IO.puts("ELZOO AUDIT ELZ-584 T10 application/reader roles PASSED")
    end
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
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)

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

  defp new_role_name(kind),
    do: "elzoo_audit_#{kind}_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  defp assert_role_absent!(role) do
    assert [[false]] =
             query!(AdminRepo, "SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = $1)", [role]).rows
  end

  defp assert_schema_absent!(schema) do
    assert [[false]] =
             query!(AdminRepo, "SELECT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = $1)", [
               schema
             ]).rows
  end

  defp cleanup_restricted_role!(role) do
    if query!(AdminRepo, "SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = $1)", [role]).rows ==
         [[true]] do
      query!(AdminRepo, "DROP OWNED BY #{role} CASCADE")
      query!(AdminRepo, "DROP ROLE #{role}")
    end

    assert_role_absent!(role)
  end

  defp with_restricted_role(role, fun) do
    query!(
      AdminRepo,
      "CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS"
    )

    on_exit(fn -> cleanup_restricted_role!(role) end)

    try do
      fun.()
    after
      cleanup_restricted_role!(role)
      assert_role_absent!(role)
    end
  end

  defp cleanup_probe_schema!(schema) do
    query!(AdminRepo, "DROP SCHEMA IF EXISTS #{schema} CASCADE")
    assert_schema_absent!(schema)
  end

  defp with_probe_schema(schema, fun) do
    on_exit(fn -> cleanup_probe_schema!(schema) end)

    try do
      fun.()
    after
      cleanup_probe_schema!(schema)
      assert_schema_absent!(schema)
    end
  end

  defp with_admin_fixture(c, fun) do
    # The setup already registered independent on_exit schema cleanup.
    try do
      fun.()
    after
      Harness.drop!(AdminRepo, c)
      assert_schema_absent!(c.prefix)
      assert_schema_absent!(c.carbonite)
    end
  end

  defp grant_role_fixtures!(c, app, reader) do
    Harness.grant_app!(AdminRepo, c, role: app)
    query!(AdminRepo, "GRANT USAGE ON SCHEMA #{c.carbonite} TO #{reader}")

    query!(
      AdminRepo,
      "GRANT SELECT ON #{c.carbonite}.transactions, #{c.carbonite}.changes TO #{reader}"
    )
  end

  defp with_role(role, fun) do
    query!(AdminRepo, "SET ROLE #{role}")

    try do
      fun.()
    after
      query!(AdminRepo, "RESET ROLE")
    end
  end

  defp assert_restricted_role!(c, role, app?) do
    assert [[^role, false, false, false, false, false, false, ^app?, false, true, false, false]] =
             query!(
               AdminRepo,
               """
               SELECT current_user::text, r.rolsuper, r.rolcreaterole, r.rolcreatedb, r.rolcanlogin,
                      r.rolbypassrls, has_database_privilege(current_user, current_database(), 'CREATE'),
                      has_schema_privilege(current_user, $1, 'USAGE'),
                      has_schema_privilege(current_user, $1, 'CREATE'),
                      has_schema_privilege(current_user, $2, 'USAGE'),
                      has_schema_privilege(current_user, $2, 'CREATE'),
                      EXISTS (SELECT 1 FROM pg_namespace n WHERE n.nspname IN ($1,$2)
                        AND pg_has_role(current_user, n.nspowner, 'MEMBER'))
                        OR EXISTS (SELECT 1 FROM pg_class t JOIN pg_namespace n ON n.oid=t.relnamespace
                          WHERE n.nspname IN ($1,$2) AND pg_has_role(current_user, t.relowner, 'MEMBER'))
                        OR EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
                          WHERE n.nspname IN ($1,$2) AND pg_has_role(current_user, p.proowner, 'MEMBER'))
                        OR EXISTS (SELECT 1 FROM pg_type t JOIN pg_namespace n ON n.oid=t.typnamespace
                          WHERE n.nspname IN ($1,$2) AND pg_has_role(current_user, t.typowner, 'MEMBER'))
               FROM pg_roles r WHERE r.rolname = current_user
               """,
               [c.prefix, c.carbonite]
             ).rows

    # The isolated roles are not granted membership in any other role, including
    # predefined privileged roles. MEMBER also catches grants with INHERIT/SET disabled.
    memberships =
      query!(
        AdminRepo,
        """
        SELECT rolname FROM pg_roles
        WHERE rolname <> current_user AND pg_has_role(current_user, oid, 'MEMBER')
        ORDER BY rolname
        """
      ).rows

    assert memberships == [], "restricted role has memberships"

    table_grants =
      query!(
        AdminRepo,
        """
        SELECT n.nspname, t.relname, has_table_privilege(current_user,t.oid,'SELECT'),
               has_table_privilege(current_user,t.oid,'INSERT'),
               has_table_privilege(current_user,t.oid,'UPDATE'),
               has_any_column_privilege(current_user,t.oid,'SELECT'),
               has_any_column_privilege(current_user,t.oid,'INSERT'),
               has_any_column_privilege(current_user,t.oid,'UPDATE'),
               has_table_privilege(current_user,t.oid,'DELETE'),
               has_table_privilege(current_user,t.oid,'TRUNCATE'),
               has_any_column_privilege(current_user,t.oid,'REFERENCES'),
               has_table_privilege(current_user,t.oid,'TRIGGER'),
               has_table_privilege(current_user,t.oid,'MAINTAIN')
        FROM pg_class t JOIN pg_namespace n ON n.oid=t.relnamespace
        WHERE n.nspname IN ($1,$2) AND t.relkind IN ('r','p','v','m','f')
        """,
        [c.prefix, c.carbonite]
      ).rows

    assert Enum.any?(table_grants, fn [schema | _] -> schema == c.prefix end)

    for name <- ["transactions", "changes"] do
      assert Enum.any?(table_grants, fn [schema, table | _] ->
               schema == c.carbonite and table == name
             end)
    end

    Enum.each(table_grants, fn [schema, name, select, insert, update | grants] ->
      expected =
        cond do
          app? and schema == c.prefix ->
            [true, true, true, true, false, false, false, false]

          not app? and schema == c.carbonite and name in ["transactions", "changes"] ->
            [true, false, false, false, false, false, false, false]

          true ->
            List.duplicate(false, 8)
        end

      assert [select, insert, update] == Enum.take(expected, 3), "#{schema}.#{name} table grants"
      assert grants == expected, "#{schema}.#{name} effective grants"
    end)

    sequence_grants =
      query!(
        AdminRepo,
        """
        SELECT n.nspname, t.relname, has_sequence_privilege(current_user,t.oid,'USAGE'),
               has_sequence_privilege(current_user,t.oid,'SELECT'),
               has_sequence_privilege(current_user,t.oid,'UPDATE')
        FROM pg_class t JOIN pg_namespace n ON n.oid=t.relnamespace
        WHERE n.nspname IN ($1,$2) AND t.relkind = 'S'
        """,
        [c.prefix, c.carbonite]
      ).rows

    assert Enum.any?(sequence_grants, fn [schema | _] -> schema == c.carbonite end)

    Enum.each(sequence_grants, fn [schema, name | grants] ->
      assert grants == [false, false, false], "#{schema}.#{name} sequence grants"
    end)

    executable =
      query!(
        AdminRepo,
        """
        SELECT p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
        WHERE n.nspname=$1 AND has_function_privilege(current_user,p.oid,'EXECUTE')
        """,
        [c.carbonite]
      ).rows

    assert executable == if(app?, do: [["elzoo_capture_on"]], else: [])
  end

  defp attempt(sql) do
    case Ecto.Adapters.SQL.query(AdminRepo, sql, []) do
      {:ok, _} -> :ok
      {:error, %Postgrex.Error{postgres: %{code: code}}} -> code
    end
  end

  defp application_and_reader_boundaries!(c, app, reader) do
    probe = "#{c.prefix}_forbidden"
    rule = %{keep_days: 1, effective_from: ~D[2000-01-01]}
    now = ~U[2100-01-01 00:00:00Z]

    with_probe_schema(probe, fn ->
      AdminRepo.checkout(fn ->
        original = admin_session!()
        assert original.superuser and original.role == original.session
        assert original.role_setting == "none"

        try do
          for role <- [app, reader] do
            assert_raise RuntimeError, "injected SET ROLE failure", fn ->
              with_role(role, fn ->
                assert admin_session!() == %{
                         original
                         | role: role,
                           role_setting: role,
                           superuser: false
                       }

                raise "injected SET ROLE failure"
              end)
            end

            assert admin_session!() == original
          end

          with_role(app, fn ->
            assert admin_session!() == %{original | role: app, role_setting: app, superuser: false}
            assert_restricted_role!(c, app, true)
            assert :ok = AuditLog.verify(AdminRepo, c.prefix, c.carbonite)
            assert :ok = AuditLog.verify(AdminRepo, c.prefix, c.carbonite, probe: true)
            store = Harness.store(AdminRepo, c.prefix)
            {:ok, bound} = AuditLog.bind(store, @a)
            assert {:committed, 1} = write(bound, :append, ["r", 0, [row("r", 1)], []])
            assert refused?(write(store, :append, ["r", 1, [row("r", 2)], []]))
            assert {:ok, %{revision: 1}} = Log.Store.read(store, :head, ["r"])

            for sql <- [
                  "INSERT INTO #{c.carbonite}.transactions (meta, inserted_at) VALUES ('{}', now())",
                  "UPDATE #{c.carbonite}.changes SET op = 'insert'",
                  "DELETE FROM #{c.carbonite}.transactions",
                  "TRUNCATE #{c.carbonite}.changes",
                  "UPDATE #{c.carbonite}.triggers SET mode = 'ignore'",
                  "ALTER TABLE #{c.prefix}.elzoo_log_records DISABLE TRIGGER USER",
                  "CREATE SCHEMA #{probe}"
                ] do
              assert attempt(sql) == :insufficient_privilege
            end

            assert {:error, :insufficient_privilege} = AuditLog.read(AdminRepo, c.carbonite)

            assert {:error, :insufficient_privilege} =
                     Retention.expired(AdminRepo, c.carbonite, rule, now, 10)
          end)

          assert admin_session!() == original
          assert Harness.records(AdminRepo, c.prefix) == 1
          assert Harness.transactions(AdminRepo, c.carbonite) == 1

          assert [
                   [
                     %{
                       "actor" => "user:1",
                       "action" => "refund.request",
                       "reason" => "customer request"
                     },
                     "insert",
                     ["1", "r"],
                     _
                   ]
                 ] = Harness.changes(AdminRepo, c.carbonite)

          with_role(reader, fn ->
            assert admin_session!() == %{
                     original
                     | role: reader,
                       role_setting: reader,
                       superuser: false
                   }

            assert_restricted_role!(c, reader, false)

            assert {:ok,
                    [%{transaction_id: id, actor: "user:1", changes: [%{stream: "r", sequence: 1}]}]} =
                     AuditLog.read(AdminRepo, c.carbonite, stream: "r")

            assert {:ok, [^id]} = Retention.expired(AdminRepo, c.carbonite, rule, now, 10)
            assert attempt("DELETE FROM #{c.carbonite}.transactions") == :insufficient_privilege
          end)

          assert admin_session!() == original
          assert Harness.records(AdminRepo, c.prefix) == 1
          assert Harness.transactions(AdminRepo, c.carbonite) == 1
          assert [[_, "insert", ["1", "r"], _]] = Harness.changes(AdminRepo, c.carbonite)
        after
          # Independent safety reset for the restoration negative control.
          query!(AdminRepo, "RESET ROLE")
        end
      end)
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
    assert {:error, :stream_index_missing} = AuditLog.verify(AppRepo, c.prefix, c.carbonite)

    add = fn -> Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite) end
    assert :ok = run_concurrently(c, add)
    assert index_row(c) == [installed]
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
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
      assert {:error, :stream_index_missing} = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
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
    assert {:error, :stream_index_missing} = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
    # The step refuses the invalid index instead of skipping it.
    assert_raise RuntimeError, ~r/is invalid/, fn -> run_concurrently(c, add) end

    # The README recovery: drop the invalid index, then run the step again.
    query!(TestRepo, "DROP INDEX CONCURRENTLY #{c.carbonite}.elzoo_audit_changes_stream")
    assert :ok = run_concurrently(c, add)
    assert index_row(c) == [installed]

    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
  end

  test "ELZ-489 a fresh database replays up/1 then add_stream_index/1", c do
    # The consumer's history after an upgrade, replayed on an empty database: this revision's
    # up/1 (the setup ran it) already created the index; the step finds it and does nothing.
    [installed] = index_row(c)
    add = fn -> Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite) end
    assert :ok = run_concurrently(c, add)
    assert index_row(c) == [installed]
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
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
    assert {:error, :stream_index_missing} = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
    add = fn -> Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite) end
    assert_raise RuntimeError, ~r/another definition/, fn -> run_concurrently(c, add) end
  end

  test "ELZ-489 the identity check holds under quote_all_identifiers", c do
    [installed] = index_row(c)

    assert {:error, {:ok, :ok}} =
             AppRepo.transaction(fn ->
               query!(AppRepo, "SET LOCAL quote_all_identifiers = on")
               AppRepo.rollback({:ok, AuditLog.verify(AppRepo, c.prefix, c.carbonite)})
             end)

    query!(SingleTestRepo, "SET quote_all_identifiers = on")
    add = fn -> Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite) end

    try do
      assert :ok = run_concurrently(c, add, SingleTestRepo)
      # The step leaves the session's setting as it found it.
      assert [["on"]] = query!(SingleTestRepo, "SHOW quote_all_identifiers").rows
    after
      query!(SingleTestRepo, "RESET quote_all_identifiers")
    end

    query!(AppSingleRepo, "SET quote_all_identifiers = on")

    try do
      assert :ok = AuditLog.verify(AppSingleRepo, c.prefix, c.carbonite)
    after
      query!(AppSingleRepo, "RESET quote_all_identifiers")
    end

    assert index_row(c) == [installed]

    # Off, and with the audit schema on the search_path (which drops the table's qualification
    # from pg_get_indexdef, before USING), verify/3 is :ok too.
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)

    assert {:error, {:ok, :ok}} =
             AppRepo.transaction(fn ->
               query!(AppRepo, "SET LOCAL search_path TO #{c.carbonite}, public")
               AppRepo.rollback({:ok, AuditLog.verify(AppRepo, c.prefix, c.carbonite)})
             end)
  end

  test "ELZ-489 the identity check sets the caller's quote_all_identifiers back", c do
    show = fn repo -> query!(repo, "SHOW quote_all_identifiers").rows end

    # verify/3 in an explicit transaction, with the value from SET LOCAL and from the session,
    # for the index that is there and for a schema with no index.
    for {repo, set_local?} <- [{AppRepo, true}, {AppSingleRepo, false}] do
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
      AppRepo.transaction(fn ->
        {AuditLog.verify(AppRepo, c.prefix, c.carbonite), show.(AppRepo)}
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
    Harness.grant_app!(TestRepo, c)
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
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
    assert [["off"]] = query!(AppRepo, "SHOW quote_all_identifiers").rows
    off = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
    query!(AppSingleRepo, "SET quote_all_identifiers = on")

    try do
      assert [["on"]] = query!(AppSingleRepo, "SHOW quote_all_identifiers").rows
      {off, AuditLog.verify(AppSingleRepo, c.prefix, c.carbonite)}
    after
      query!(AppSingleRepo, "RESET quote_all_identifiers")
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

    Harness.grant_app!(TestRepo, c)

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

  # ── ELZ-550: verify binds the write path and the capture configuration to this version and
  # to one audit owner; verify/4 can also show the refusal by effect ──

  @ns {{:error, :not_secured}, {:error, :not_secured}}
  @ni {{:error, :not_installed}, {:error, :not_installed}}
  @off {{:error, :trigger_disabled}, {:error, :trigger_disabled}}

  defp app, do: Harness.app_role!()
  defp v3(c, repo \\ AppRepo), do: AuditLog.verify(repo, c.prefix, c.carbonite)
  defp v4(c, repo \\ AppRepo), do: AuditLog.verify(repo, c.prefix, c.carbonite, probe: true)

  defp verify_modes(c), do: {v3(c), v4(c)}

  # Both modes, then the probe leaves no row and no audit transaction behind.
  defp both(c) do
    before = transactions(c)
    result = verify_modes(c)
    assert probe_rows(c) == 0
    assert transactions(c) == before
    result
  end

  # The probe alone: the catalog rules bypassed by the test-only option.
  defp probe_alone(c) do
    before = transactions(c)
    result = AuditLog.verify(AppRepo, c.prefix, c.carbonite, probe: true, catalog: false)
    assert probe_rows(c) == 0
    assert transactions(c) == before
    result
  end

  defp probe_rows(c),
    do:
      hd(
        hd(
          query!(
            TestRepo,
            "SELECT count(*) FROM #{c.prefix}.elzoo_log_records WHERE stream LIKE 'elzoo-verify-probe-%'"
          ).rows
        )
      )

  defp fresh, do: "u" <> Integer.to_string(System.unique_integer([:positive]))

  defp unbound_append(c) do
    stream = fresh()
    {write(c.store, :append, [stream, 0, [row(stream, 1)], []]), stream}
  end

  defp bound_append(c) do
    stream = fresh()
    {write(c.bound, :append, [stream, 0, [row(stream, 1)], []]), stream}
  end

  defp secure!(c), do: run_as_migration(fn -> Elzoo.AuditLog.Migration.secure(c.carbonite) end)
  defp ddl!(sql, repo \\ TestRepo), do: query!(repo, sql)

  defp signature(c, "jsonb_redact_keys"),
    do: "#{c.carbonite}.jsonb_redact_keys(jsonb, character varying[])"

  defp signature(c, "elzoo_capture_on"),
    do: "#{c.carbonite}.elzoo_capture_on(text)"

  defp signature(c, name), do: "#{c.carbonite}.#{name}()"

  # Replaces a function and, for a definer, puts the definer attributes back.
  defp replace!(c, name, sql, repo \\ TestRepo) do
    ddl!(sql, repo)

    if name in Definitions.definers(),
      do:
        ddl!(
          "ALTER FUNCTION #{signature(c, name)} SECURITY DEFINER SET search_path = pg_catalog, pg_temp",
          repo
        )
  end

  # A trigger function body that lets every row through.
  defp passthrough(c, name),
    do: """
    CREATE OR REPLACE FUNCTION #{c.carbonite}.#{name}() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN IF TG_OP = 'DELETE' THEN RETURN OLD; END IF; RETURN NEW; END $$
    """

  # This version's statement with one space added at the start of the body.
  defp one_char(c, name),
    do: Regex.replace(~r/\$(body)?\$/, Definitions.ddl(name, c.carbonite), "\\0 ", global: false)

  defp table(c), do: "#{c.prefix}.elzoo_log_records"
  defp capture_trigger(c), do: "capture_changes_into_#{c.carbonite}_trigger"

  # Recreates the two Store triggers with their names; `attr` and `capture` are the clause
  # between the name and ON, `when` an optional WHEN, and `fun` maps the Piece's function.
  defp recreate!(c, attr, capture, opts \\ []) do
    when_ = Keyword.get(opts, :when, "")
    fun = Keyword.get(opts, :fun, &"#{c.carbonite}.#{&1}()")
    deferrable? = Keyword.get(opts, :deferrable, false)
    ddl!("DROP TRIGGER elzoo_audit_attribution ON #{table(c)}")
    ddl!("DROP TRIGGER #{capture_trigger(c)} ON #{table(c)}")

    ddl!(
      "CREATE TRIGGER elzoo_audit_attribution #{attr} ON #{table(c)} FOR EACH ROW #{when_} EXECUTE FUNCTION #{fun.("elzoo_attribute")}"
    )

    if deferrable? do
      ddl!(
        "CREATE CONSTRAINT TRIGGER #{capture_trigger(c)} #{capture} ON #{table(c)} DEFERRABLE INITIALLY IMMEDIATE FOR EACH ROW #{when_} EXECUTE FUNCTION #{fun.("capture_changes")}"
      )
    else
      ddl!(
        "CREATE TRIGGER #{capture_trigger(c)} #{capture} ON #{table(c)} FOR EACH ROW #{when_} EXECUTE FUNCTION #{fun.("capture_changes")}"
      )
    end
  end

  defp restore_triggers!(c),
    do: recreate!(c, "BEFORE INSERT OR UPDATE OR DELETE", "AFTER INSERT OR UPDATE OR DELETE")

  # A refused case is noted and the test goes on, so a loosened rule names every case it lets
  # through; `noted/0` returns the cases in order.
  defp note(name, result), do: send(self(), {:elz550_case, name, result})

  defp noted do
    receive do
      {:elz550_case, name, result} -> [{name, result} | noted()]
    after
      0 -> []
    end
  end

  defp change_count(c),
    do: hd(hd(query!(TestRepo, "SELECT count(*) FROM #{c.carbonite}.changes").rows))

  defp prosrc(schema, name) do
    assert [[src]] =
             query!(
               TestRepo,
               "SELECT p.prosrc FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = $1 AND p.proname = $2",
               [schema, name]
             ).rows

    src
  end

  test "ELZ-550 1 verify_ok_as_application_role: both modes :ok, no probe row; templates, tgtype and the triggers row pinned",
       c do
    assert {:committed, 1} = write(c.bound, :append, ["s", 0, [row("s", 1)], []])
    before = changes(c)
    assert both(c) == {:ok, :ok}
    assert changes(c) == before

    assert [[0]] =
             query!(TestRepo, "SELECT count(*) FROM #{table(c)} WHERE stream <> 's'").rows

    # A fresh install's prosrc of the five functions is the Piece's template.
    for {name, _} <- Definitions.functions(),
        do: assert(prosrc(c.carbonite, name) == Definitions.body(name, c.carbonite), name)

    # The Carbonite pin check: up/1 ends with secure/1, which writes the templates; the two
    # verbatim Carbonite helpers match Carbonite's own migrations 1..12, while capture_changes()
    # is deliberately replaced by the Piece's hardened body that ignores override_mode.
    carbonite_only = "audcp_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    on_exit(fn -> query!(TestRepo, "DROP SCHEMA IF EXISTS #{carbonite_only} CASCADE") end)

    query!(TestRepo, "CREATE SCHEMA #{carbonite_only}")

    :persistent_term.put({__MODULE__.Step, :fun}, fn ->
      Carbonite.Migrations.up(1..12, carbonite_prefix: carbonite_only)
    end)

    :ok = Ecto.Migrator.up(TestRepo, 1, __MODULE__.Step, log: false, prefix: carbonite_only)

    for name <- ~w(jsonb_redact_keys set_transaction_id),
        do:
          assert(
            prosrc(carbonite_only, name) == Definitions.body(name, carbonite_only),
            "Carbonite's #{name}() differs from the Piece's template"
          )

    refute prosrc(c.carbonite, "capture_changes") =~ "override_mode"

    assert query!(
             TestRepo,
             """
             SELECT c.relname, t.tgname, t.tgtype::int, p.proname, t.tgdeferrable, t.tginitdeferred
             FROM pg_trigger t
             JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
             JOIN pg_proc p ON p.oid = t.tgfoid
             WHERE n.nspname IN ($1, $2) AND NOT t.tgisinternal ORDER BY 1, 2
             """,
             [c.prefix, c.carbonite]
           ).rows == [
             ["elzoo_log_records", capture_trigger(c), 29, "capture_changes", false, false],
             ["elzoo_log_records", "elzoo_audit_attribution", 31, "elzoo_attribute", false, false],
             ["transactions", "set_transaction_id_trigger", 7, "set_transaction_id", false, false]
           ]

    assert query!(
             TestRepo,
             "SELECT table_prefix, table_name, mode::text, primary_key_columns, excluded_columns, filtered_columns FROM #{c.carbonite}.triggers"
           ).rows == [
             [
               c.prefix,
               "elzoo_log_records",
               "capture",
               ["sequence", "stream"],
               ["nonce", "payload"],
               []
             ]
           ]

    assert [[true]] = query!(AppRepo, "SELECT #{c.carbonite}.elzoo_capture_on($1)", [c.prefix]).rows
    assert [[false]] = query!(AppRepo, "SELECT #{c.carbonite}.elzoo_capture_on($1)", ["other"]).rows
  end

  test "ELZ-550 2 8 replaced_bodies_refused (A); restored_install_verifies", c do
    for f <- ~w(elzoo_attribute capture_changes), do: replace!(c, f, passthrough(c, f))
    assert both(c) == @ns
    # the state is real: an unbound append commits
    assert {{:committed, 1}, _} = unbound_append(c)
    # 8: secure/1 restores it
    secure!(c)
    assert both(c) == {:ok, :ok}

    # one function at a time, a pass-through body and a body that differs by one character;
    # every case is collected, so a loosened rule names each one it lets through
    accepted =
      for f <- ~w(elzoo_attribute capture_changes),
          {kind, sql} <- [passthrough: passthrough(c, f), one_char: one_char(c, f)] do
        replace!(c, f, sql)
        result = both(c)
        secure!(c)
        assert both(c) == {:ok, :ok}
        {f, kind, result}
      end
      |> Enum.reject(fn {_, _, r} -> r == @ns end)

    assert accepted == []
  end

  test "ELZ-550 3 functions_owned_by_verifying_role_refused (B): the definers handed to the application role",
       c do
    ddl!(~s(GRANT CREATE ON SCHEMA #{c.carbonite} TO "#{app()}"))

    for f <- ~w(elzoo_attribute capture_changes),
        do: ddl!(~s(ALTER FUNCTION #{signature(c, f)} OWNER TO "#{app()}"))

    assert both(c) == @ns
    for f <- ~w(elzoo_attribute capture_changes), do: replace!(c, f, passthrough(c, f), AppRepo)
    assert both(c) == @ns
    assert {{:committed, 1}, _} = unbound_append(c)
  end

  test "ELZ-550 3 functions_owned_by_verifying_role_refused (B): jsonb_redact_keys alone", c do
    ddl!(~s(GRANT CREATE ON SCHEMA #{c.carbonite} TO "#{app()}"))
    ddl!(~s(ALTER FUNCTION #{signature(c, "jsonb_redact_keys")} OWNER TO "#{app()}"))
    assert both(c) == @ns
    replace!(c, "jsonb_redact_keys", one_char(c, "jsonb_redact_keys"), AppRepo)
    assert both(c) == @ns
  end

  test "ELZ-550 4 single_role_install_refused: verify/3 as the audit owner itself", c do
    assert v3(c, TestRepo) == {:error, :not_secured}
    assert v3(c) == :ok
  end

  test "ELZ-550 5 mixed_owner_refused", c do
    ddl!(~s(GRANT CREATE ON SCHEMA #{c.carbonite} TO "#{app()}"))
    ddl!(~s(ALTER TABLE #{c.carbonite}.changes OWNER TO "#{app()}"))
    assert both(c) == @ns
  end

  test "ELZ-550 5 mixed_owner_refused: elzoo_capture_on() alone owned by the application role", c do
    ddl!(~s(GRANT CREATE ON SCHEMA #{c.carbonite} TO "#{app()}"))
    ddl!(~s(ALTER FUNCTION #{signature(c, "elzoo_capture_on")} OWNER TO "#{app()}"))
    assert both(c) == @ns
  end

  test "ELZ-550 5 mixed_owner_refused: a type, domain, sequence or view of the audit schema owned by the application role",
       _c do
    # Each case on its own fresh install: a handed-over object cannot be handed back.
    cases = [
      {"enum trigger_mode", nil, "ALTER TYPE ~s.trigger_mode OWNER TO ~a"},
      {"enum change_op", nil, "ALTER TYPE ~s.change_op OWNER TO ~a"},
      {"domain", "CREATE DOMAIN ~s.elzoo_extra AS integer",
       "ALTER DOMAIN ~s.elzoo_extra OWNER TO ~a"},
      {"sequence", "CREATE SEQUENCE ~s.elzoo_extra", "ALTER SEQUENCE ~s.elzoo_extra OWNER TO ~a"},
      {"view", "CREATE VIEW ~s.elzoo_extra AS SELECT 1 AS one",
       "ALTER VIEW ~s.elzoo_extra OWNER TO ~a"}
    ]

    accepted =
      for {name, create, hand} <- cases do
        install = Harness.install!(TestRepo)
        on_exit(fn -> Harness.drop!(TestRepo, install) end)
        Harness.grant_app!(TestRepo, install)

        fill = fn sql ->
          sql |> String.replace("~s", install.carbonite) |> String.replace("~a", ~s("#{app()}"))
        end

        assert both(install) == {:ok, :ok}, name
        if create, do: ddl!(fill.(create))
        ddl!(~s(GRANT CREATE ON SCHEMA #{install.carbonite} TO "#{app()}"))
        ddl!(fill.(hand))
        # CREATE was needed only for the handover; revoked, so the schema-privilege rule is not
        # what refuses
        ddl!(~s(REVOKE CREATE ON SCHEMA #{install.carbonite} FROM "#{app()}"))

        # the state is real: the new owner can rename the enum's labels
        if name == "enum change_op",
          do:
            ddl!(
              "ALTER TYPE #{install.carbonite}.change_op RENAME VALUE 'delete' TO 'kept'",
              AppRepo
            )

        {name, both(install)}
      end
      |> Enum.reject(fn {_, r} -> r == @ns end)

    assert accepted == []
  end

  describe "ELZ-562 isolated audit ownership controls" do
    @describetag audit_admin: true

    test "dedicated audit owner verifies in both modes", c do
      if c.audit_admin == :ready do
        dedicated_owner!(c)
        assert verify_modes(c) == {:ok, :ok}
      end
    end

    test "coherent superuser audit owner is refused", c do
      if c.audit_admin == :ready do
        owner = dedicated_owner!(c)
        assert verify_modes(c) == {:ok, :ok}
        ddl!("ALTER ROLE #{owner} SUPERUSER", AdminRepo)
        assert verify_modes(c) == @ns
      end
    end

    test "a third non-superuser owning one audit object is refused", c do
      if c.audit_admin == :ready do
        dedicated_owner!(c)
        assert verify_modes(c) == {:ok, :ok}
        third = admin_role!()
        ddl!("ALTER FUNCTION #{signature(c, "set_transaction_id")} OWNER TO #{third}", AdminRepo)
        assert verify_modes(c) == @ns
      end
    end

    test "membership in the dedicated audit owner is refused", c do
      if c.audit_admin == :ready do
        owner = dedicated_owner!(c)
        assert verify_modes(c) == {:ok, :ok}
        grant_membership!(owner, app())
        assert_membership_only!(owner)
        assert verify_modes(c) == @ns
      end
    end

    test "transitive membership in the dedicated audit owner is refused", c do
      if c.audit_admin == :ready do
        owner = dedicated_owner!(c)
        intermediary = admin_role!()
        assert verify_modes(c) == {:ok, :ok}
        grant_membership!(owner, intermediary)
        grant_membership!(intermediary, app())
        assert_membership_only!(owner)
        assert verify_modes(c) == @ns
      end
    end

    test "membership in the Store-table owner is refused without TRIGGER or TRUNCATE", c do
      if c.audit_admin == :ready do
        dedicated_owner!(c)
        store_owner = admin_role!()
        ddl!("ALTER TABLE #{table(c)} OWNER TO #{store_owner}", AdminRepo)
        assert verify_modes(c) == {:ok, :ok}
        grant_membership!(store_owner, app())
        assert_membership_only!(store_owner)

        assert [[false, false]] =
                 query!(
                   AppRepo,
                   """
                   SELECT has_table_privilege(current_user, $1, 'TRIGGER'),
                          has_table_privilege(current_user, $1, 'TRUNCATE')
                   """,
                   [table(c)]
                 ).rows

        assert verify_modes(c) == @ns
      end
    end
  end

  defp admin_role! do
    role = "elzoo_audit_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    ddl!("CREATE ROLE #{role} NOLOGIN NOSUPERUSER", AdminRepo)

    on_exit(fn ->
      ddl!("DROP OWNED BY #{role} CASCADE", AdminRepo)
      ddl!("DROP ROLE #{role}", AdminRepo)
    end)

    role
  end

  defp grant_membership!(owner, member) do
    ddl!(~s(GRANT #{owner} TO "#{member}" WITH INHERIT FALSE, SET FALSE), AdminRepo)
    on_exit(fn -> ddl!(~s(REVOKE #{owner} FROM "#{member}"), AdminRepo) end)
  end

  defp assert_membership_only!(owner) do
    assert [[true, false, false]] =
             query!(
               AppRepo,
               """
               SELECT pg_has_role(current_user, $1, 'MEMBER'),
                      pg_has_role(current_user, $1, 'USAGE'),
                      pg_has_role(current_user, $1, 'SET')
               """,
               [owner]
             ).rows
  end

  defp dedicated_owner!(c) do
    owner = admin_role!()
    ddl!("ALTER SCHEMA #{c.carbonite} OWNER TO #{owner}", AdminRepo)

    # The installed audit schema consists of tables (and their attached indexes,
    # sequences and row types), enums and functions. Preserve existing grants.
    for [sql] <-
          query!(
            AdminRepo,
            """
            SELECT format('ALTER TABLE %I.%I OWNER TO %I', n.nspname, c.relname, $2::text)
              FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
              WHERE n.nspname = $1 AND c.relkind IN ('r', 'p')
            UNION ALL
            SELECT format('ALTER TYPE %I.%I OWNER TO %I', n.nspname, t.typname, $2::text)
              FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
              WHERE n.nspname = $1 AND t.typtype = 'e'
            UNION ALL
            SELECT format('ALTER FUNCTION %I.%I(%s) OWNER TO %I',
                          n.nspname, p.proname, pg_get_function_identity_arguments(p.oid), $2::text)
              FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = $1
            """,
            [c.carbonite, owner]
          ).rows do
      ddl!(sql, AdminRepo)
    end

    owner
  end

  test "ELZ-550 6 trigger_calls_other_function_refused (D2)", c do
    ddl!("""
    CREATE FUNCTION #{c.prefix}.forged() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN IF TG_OP = 'DELETE' THEN RETURN OLD; END IF; RETURN NEW; END $$
    """)

    recreate!(c, "BEFORE INSERT OR UPDATE OR DELETE", "AFTER INSERT OR UPDATE OR DELETE",
      fun: fn _ -> "#{c.prefix}.forged()" end
    )

    assert both(c) == @ni
    assert probe_alone(c) == {:error, :not_secured}
    assert {{:committed, 1}, _} = unbound_append(c)
  end

  test "ELZ-550 7 trigger_states: DISABLE, ENABLE ALWAYS, ENABLE REPLICA are disabled; ENABLE is :ok",
       c do
    accepted =
      for trigger <- ["elzoo_audit_attribution", capture_trigger(c)],
          state <- ["DISABLE", "ENABLE ALWAYS", "ENABLE REPLICA"] do
        ddl!("ALTER TABLE #{table(c)} #{state} TRIGGER #{trigger}")
        result = both(c)
        ddl!("ALTER TABLE #{table(c)} ENABLE TRIGGER #{trigger}")
        assert both(c) == {:ok, :ok}
        {trigger, state, result}
      end
      |> Enum.reject(fn {_, _, r} -> r == @off end)

    assert accepted == []
  end

  test "ELZ-550 7a trigger_condition_refused (P2, P3)", c do
    recreate!(c, "BEFORE INSERT OR UPDATE OR DELETE", "AFTER INSERT OR UPDATE OR DELETE",
      when: "WHEN (false)"
    )

    assert both(c) == @ni
    assert {{:committed, 1}, _} = unbound_append(c)

    restore_triggers!(c)
    assert both(c) == {:ok, :ok}
    assert {{:committed, 1}, stream} = bound_append(c)

    recreate!(
      c,
      "BEFORE INSERT OR UPDATE OF kind OR DELETE",
      "AFTER INSERT OR UPDATE OF kind OR DELETE"
    )

    assert both(c) == @ni
    before = change_count(c)

    assert %{num_rows: 1} =
             query!(TestRepo, "UPDATE #{table(c)} SET payload = 'changed' WHERE stream = $1", [
               stream
             ])

    assert change_count(c) == before
  end

  test "ELZ-550 7b inheriting_table_refused (P4)", c do
    ddl!("CREATE TABLE #{c.prefix}.shadow () INHERITS (#{table(c)})")

    ddl!(
      "CREATE RULE divert AS ON INSERT TO #{table(c)} DO INSTEAD INSERT INTO #{c.prefix}.shadow VALUES (NEW.*)"
    )

    assert both(c) == @ni
    # the rule alone, into a table that does not inherit
    ddl!("DROP RULE divert ON #{table(c)}")
    ddl!("DROP TABLE #{c.prefix}.shadow")
    assert both(c) == {:ok, :ok}
    ddl!("CREATE TABLE #{c.prefix}.sink (LIKE #{table(c)})")

    ddl!(
      "CREATE RULE divert AS ON INSERT TO #{table(c)} DO INSTEAD INSERT INTO #{c.prefix}.sink VALUES (NEW.*)"
    )

    assert both(c) == @ni
    ddl!("DROP RULE divert ON #{table(c)}")
    assert both(c) == {:ok, :ok}
    # the child alone
    ddl!("CREATE TABLE #{c.prefix}.shadow () INHERITS (#{table(c)})")
    assert both(c) == @ni
  end

  test "ELZ-550 7c audit_path_refused (P6, P7)", c do
    ddl!("""
    CREATE FUNCTION #{c.prefix}.swallow() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RETURN NULL; END $$
    """)

    ddl!(
      "CREATE TRIGGER a_swallow BEFORE INSERT ON #{c.carbonite}.changes FOR EACH ROW EXECUTE FUNCTION #{c.prefix}.swallow()"
    )

    note("trigger on changes", both(c))
    ddl!("DROP TRIGGER a_swallow ON #{c.carbonite}.changes")
    ddl!("DROP FUNCTION #{c.prefix}.swallow()")
    assert both(c) == {:ok, :ok}

    ddl!("CREATE RULE swallow AS ON INSERT TO #{c.carbonite}.changes DO INSTEAD NOTHING")
    note("rule on changes", both(c))
    ddl!("DROP RULE swallow ON #{c.carbonite}.changes")
    assert both(c) == {:ok, :ok}

    replace!(c, "jsonb_redact_keys", one_char(c, "jsonb_redact_keys"))
    note("jsonb_redact_keys body", both(c))
    assert Enum.reject(noted(), fn {_, r} -> r == @ns end) == []
  end

  test "ELZ-550 7d store_table_owned_by_verifying_role_refused", c do
    ddl!(~s(GRANT CREATE ON SCHEMA #{c.prefix} TO "#{app()}"))
    ddl!(~s(ALTER TABLE #{table(c)} OWNER TO "#{app()}"))
    # the new owner lets the fixture read the probe-row count
    [[fixture]] = query!(TestRepo, "SELECT current_user::text").rows
    ddl!(~s(GRANT SELECT ON #{table(c)} TO "#{fixture}"), AppRepo)
    assert both(c) == @ns
  end

  test "ELZ-550 7e probe_refusals: the probe alone refuses P2, P3, P4 and a NULL-returning trigger",
       c do
    cases = [
      {"P2",
       fn ->
         recreate!(c, "BEFORE INSERT OR UPDATE OR DELETE", "AFTER INSERT OR UPDATE OR DELETE",
           when: "WHEN (false)"
         )
       end, fn -> restore_triggers!(c) end},
      {"P3",
       fn ->
         recreate!(
           c,
           "BEFORE INSERT OR UPDATE OF kind OR DELETE",
           "AFTER INSERT OR UPDATE OF kind OR DELETE"
         )
       end, fn -> restore_triggers!(c) end},
      {"P4",
       fn ->
         ddl!("CREATE TABLE #{c.prefix}.shadow () INHERITS (#{table(c)})")

         ddl!(
           "CREATE RULE divert AS ON INSERT TO #{table(c)} DO INSTEAD INSERT INTO #{c.prefix}.shadow VALUES (NEW.*)"
         )
       end,
       fn ->
         ddl!("DROP RULE divert ON #{table(c)}")
         ddl!("DROP TABLE #{c.prefix}.shadow")
       end},
      {"NULL trigger",
       fn ->
         ddl!("""
         CREATE FUNCTION #{c.prefix}.swallow() RETURNS trigger LANGUAGE plpgsql AS $$
         BEGIN RETURN NULL; END $$
         """)

         ddl!(
           "CREATE TRIGGER a_swallow BEFORE INSERT ON #{table(c)} FOR EACH ROW EXECUTE FUNCTION #{c.prefix}.swallow()"
         )
       end,
       fn ->
         ddl!("DROP TRIGGER a_swallow ON #{table(c)}")
         ddl!("DROP FUNCTION #{c.prefix}.swallow()")
       end}
    ]

    accepted =
      for {name, break, repair} <- cases do
        assert probe_alone(c) == :ok, name
        break.()
        result = probe_alone(c)
        repair.()
        {name, result}
      end
      |> Enum.reject(fn {_, r} -> r == {:error, :not_secured} end)

    assert accepted == []

    assert both(c) == {:ok, :ok}
  end

  test "ELZ-550 7e the test-only catalog option is accepted only as catalog: false with probe: true",
       c do
    # With the attribution trigger dropped, an unchecked catalog: option would pass a verdict
    # with no check at all.
    ddl!("DROP TRIGGER elzoo_audit_attribution ON #{table(c)}")

    for opts <- [
          [catalog: false],
          [catalog: false, probe: false],
          [catalog: nil],
          [catalog: nil, probe: true],
          [catalog: "false", probe: true]
        ],
        do:
          assert(
            AuditLog.verify(AppRepo, c.prefix, c.carbonite, opts) == {:error, :invalid_option},
            inspect(opts)
          )

    assert AuditLog.verify(AppRepo, c.prefix, c.carbonite, catalog: true) ==
             {:error, :not_installed}

    assert probe_alone(c) == {:error, :not_secured}
  end

  test "ELZ-550 7e probe_refusals: read-only server, caller's transaction, CHECK, a held lock", c do
    # a server in default_transaction_read_only = on
    result =
      AppRepo.checkout(fn ->
        query!(AppRepo, "SET default_transaction_read_only = on")

        try do
          {v3(c), v4(c)}
        after
          query!(AppRepo, "RESET default_transaction_read_only")
        end
      end)

    assert result == {:ok, {:error, :unavailable}}

    # inside the caller's transaction the probe raises
    assert_raise ArgumentError, fn -> AppRepo.transaction(fn -> v4(c) end) end

    # a CHECK that refuses the probe's stream: the probe could not show the refusal
    ddl!(
      "ALTER TABLE #{table(c)} ADD CONSTRAINT no_probe CHECK (stream NOT LIKE 'elzoo-verify-probe-%')"
    )

    assert both(c) == {:ok, {:error, :unavailable}}
    ddl!("ALTER TABLE #{table(c)} DROP CONSTRAINT no_probe")

    # row security that hides the probe's row from UPDATE: the update reaches no row, so the
    # probe could not show the refusal (a 0-row update is never read as accepted)
    for {policy, clause} <- [
          {"ins", "FOR INSERT WITH CHECK (true)"},
          {"sel", "FOR SELECT USING (true)"},
          {"upd", "FOR UPDATE USING (stream NOT LIKE 'elzoo-verify-probe-%')"},
          {"del", "FOR DELETE USING (true)"}
        ],
        do: ddl!("CREATE POLICY #{policy} ON #{table(c)} #{clause}")

    ddl!("ALTER TABLE #{table(c)} ENABLE ROW LEVEL SECURITY")
    assert both(c) == {:ok, {:error, :unavailable}}
    ddl!("ALTER TABLE #{table(c)} DISABLE ROW LEVEL SECURITY")

    # a probe step held behind a SHARE lock of another session
    parent = self()

    holder =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          query!(TestRepo, "LOCK TABLE #{table(c)} IN SHARE MODE")
          send(parent, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :held, 5_000

    try do
      {micros, result} = :timer.tc(fn -> v4(c) end)
      assert result == {:error, :unavailable}
      assert micros < 3_000_000
    after
      send(holder.pid, :release)
      Task.await(holder)
    end

    assert both(c) == {:ok, :ok}
  end

  defp triggers_backup!(c),
    do: ddl!("CREATE TABLE #{c.prefix}.triggers_backup AS SELECT * FROM #{c.carbonite}.triggers")

  defp triggers_restore!(c) do
    ddl!("DELETE FROM #{c.carbonite}.triggers")

    ddl!(
      "INSERT INTO #{c.carbonite}.triggers OVERRIDING SYSTEM VALUE SELECT * FROM #{c.prefix}.triggers_backup"
    )
  end

  test "ELZ-550 7f capture_configuration_refused (P8): the triggers row", c do
    triggers_backup!(c)
    t = "#{c.carbonite}.triggers"

    accepted =
      for {name, sql} <- [
            {"mode ignore", "UPDATE #{t} SET mode = 'ignore'"},
            {"wrong table_prefix", "UPDATE #{t} SET table_prefix = 'other_schema'"},
            {"primary key", "UPDATE #{t} SET primary_key_columns = '{stream,sequence}'"},
            {"filtered", "UPDATE #{t} SET filtered_columns = '{payload}'"},
            {"deleted", "DELETE FROM #{t}"},
            {"second row",
             "INSERT INTO #{t} (table_prefix, table_name, mode, primary_key_columns, excluded_columns, filtered_columns, inserted_at, updated_at) SELECT table_prefix, 'other', mode, primary_key_columns, excluded_columns, filtered_columns, inserted_at, updated_at FROM #{t}"}
          ] do
        ddl!(sql)
        result = both(c)

        if name == "mode ignore" do
          before = change_count(c)
          {res, _} = bound_append(c)
          assert refused?(res)
          assert change_count(c) == before
        end

        triggers_restore!(c)
        assert both(c) == {:ok, :ok}, name
        {name, result}
      end
      |> Enum.reject(fn {_, r} -> r == @ns end)

    assert accepted == []
  end

  test "ELZ-550 7f capture_configuration_refused (P8): body, missing USAGE, row security", c do
    replace!(c, "elzoo_capture_on", """
    CREATE OR REPLACE FUNCTION #{c.carbonite}.elzoo_capture_on(expected_prefix text) RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT true $$
    """)

    note("elzoo_capture_on body", both(c))
    secure!(c)
    assert both(c) == {:ok, :ok}

    ddl!(~s(REVOKE USAGE ON SCHEMA #{c.carbonite} FROM "#{app()}"))
    note("no USAGE", both(c))
    ddl!(~s(GRANT USAGE ON SCHEMA #{c.carbonite} TO "#{app()}"))
    assert both(c) == {:ok, :ok}

    # A decoy row that only elzoo_capture_on() sees (trigger depth 0) for the same prefix, the real row ignored.
    t = "#{c.carbonite}.triggers"

    ddl!(
      "INSERT INTO #{t} (table_prefix, table_name, mode, primary_key_columns, excluded_columns, filtered_columns, inserted_at, updated_at) SELECT 'decoy', table_name, mode, primary_key_columns, excluded_columns, filtered_columns, inserted_at, updated_at FROM #{t}"
    )

    ddl!("UPDATE #{t} SET mode = 'ignore' WHERE table_prefix = '#{c.prefix}'")
    ddl!("ALTER TABLE #{t} ENABLE ROW LEVEL SECURITY")
    ddl!("ALTER TABLE #{t} FORCE ROW LEVEL SECURITY")

    ddl!("CREATE POLICY decoy ON #{t} USING ((pg_trigger_depth() = 0) = (table_prefix = 'decoy'))")

    # Even if RLS hides the real row, elzoo_capture_on(c.prefix) rejects the mismatched table_prefix,
    # AND capture_changes() fails closed on the ignored row.
    assert [[false]] =
             query!(AppRepo, "SELECT #{c.carbonite}.elzoo_capture_on($1)", [c.prefix]).rows

    before = change_count(c)
    {res, _} = bound_append(c)
    assert refused?(res)
    assert change_count(c) == before
    note("row-security decoy on triggers", both(c))

    ddl!("DROP POLICY decoy ON #{t}")
    ddl!("ALTER TABLE #{t} NO FORCE ROW LEVEL SECURITY")
    ddl!("ALTER TABLE #{t} DISABLE ROW LEVEL SECURITY")
    ddl!("DELETE FROM #{t} WHERE table_prefix = 'decoy'")
    ddl!("UPDATE #{t} SET mode = 'capture'")
    assert both(c) == {:ok, :ok}

    # row security with a permissive policy on changes
    ddl!("ALTER TABLE #{c.carbonite}.changes ENABLE ROW LEVEL SECURITY")
    ddl!("CREATE POLICY open ON #{c.carbonite}.changes USING (true)")
    note("row security on changes", both(c))
    assert Enum.reject(noted(), fn {_, r} -> r == @ns end) == []
  end

  test "ELZ-550 7g extra_trigger_refused (N1)", c do
    ddl!("""
    CREATE FUNCTION #{c.prefix}.forge() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.stream NOT LIKE 'elzoo-verify-probe-%' THEN
        PERFORM set_config('elzoo_audit.attribution', jsonb_build_object(
          'actor', 'forged', 'action', 'forged', 'reason', 'forged', 'op', 'append',
          'stream', NEW.stream, 'digests', jsonb_build_array(encode(NEW.digest, 'hex')))::text, true);
      END IF;
      RETURN NEW;
    END $$
    """)

    ddl!(
      "CREATE TRIGGER a_forge BEFORE INSERT ON #{table(c)} FOR EACH ROW EXECUTE FUNCTION #{c.prefix}.forge()"
    )

    assert both(c) == @ni
    # the state is real: an unbound append commits, attributed to the forger
    assert {{:committed, 1}, stream} = unbound_append(c)

    assert [[%{"actor" => "forged"}]] =
             for([meta, "insert", [_, ^stream], _] <- changes(c), do: [meta])

    ddl!("DROP TRIGGER a_forge ON #{table(c)}")
    assert both(c) == {:ok, :ok}

    ddl!("""
    CREATE FUNCTION #{c.prefix}.idle() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RETURN NULL; END $$
    """)

    ddl!(
      "CREATE TRIGGER z_idle AFTER INSERT ON #{table(c)} FOR EACH ROW EXECUTE FUNCTION #{c.prefix}.idle()"
    )

    assert both(c) == @ni
  end

  test "ELZ-550 7h trigger_privilege_refused (N2)", c do
    accepted =
      for privilege <- ~w(TRIGGER TRUNCATE) do
        ddl!(~s(GRANT #{privilege} ON #{table(c)} TO "#{app()}"))
        result = both(c)
        ddl!(~s(REVOKE #{privilege} ON #{table(c)} FROM "#{app()}"))
        assert both(c) == {:ok, :ok}
        {privilege, result}
      end
      |> Enum.reject(fn {_, r} -> r == @ns end)

    assert accepted == []
  end

  test "ELZ-550 7i trigger_shape_refused", c do
    recreate!(c, "BEFORE INSERT", "AFTER INSERT OR UPDATE OR DELETE")

    assert [[7]] =
             query!(
               TestRepo,
               "SELECT tgtype::int FROM pg_trigger WHERE tgname = 'elzoo_audit_attribution' AND tgrelid = '#{table(c)}'::regclass"
             ).rows

    assert both(c) == @ni
    restore_triggers!(c)
    assert both(c) == {:ok, :ok}

    recreate!(c, "BEFORE INSERT OR UPDATE OR DELETE", "AFTER INSERT")
    assert both(c) == @ni
    restore_triggers!(c)
    assert both(c) == {:ok, :ok}

    tx = "#{c.carbonite}.transactions"
    ddl!("DROP TRIGGER set_transaction_id_trigger ON #{tx}")

    ddl!(
      "CREATE TRIGGER set_transaction_id_trigger BEFORE INSERT ON #{tx} FOR EACH ROW WHEN (false) EXECUTE FUNCTION #{c.carbonite}.set_transaction_id()"
    )

    assert both(c) == @ni
    ddl!("DROP TRIGGER set_transaction_id_trigger ON #{tx}")
    assert both(c) == @ni

    ddl!(
      "CREATE TRIGGER set_transaction_id_trigger BEFORE INSERT ON #{tx} FOR EACH ROW EXECUTE FUNCTION #{c.carbonite}.set_transaction_id()"
    )

    assert both(c) == {:ok, :ok}
  end

  test "ELZ-550 7j function_settings_refused", c do
    accepted =
      for f <- ~w(elzoo_attribute elzoo_capture_on) do
        ddl!("ALTER FUNCTION #{signature(c, f)} SET work_mem = '1MB'")
        result = both(c)
        ddl!("ALTER FUNCTION #{signature(c, f)} RESET work_mem")
        assert both(c) == {:ok, :ok}
        {f, "SET work_mem", result}
      end

    ddl!("ALTER FUNCTION #{signature(c, "elzoo_capture_on")} SECURITY INVOKER")

    accepted =
      [{"elzoo_capture_on", "SECURITY INVOKER", both(c)} | accepted]
      |> Enum.reject(fn {_, _, r} -> r == @ns end)

    assert accepted == []
  end

  test "ELZ-550 7k audit_schema_privilege_refused", c do
    accepted =
      for {grant, revoke} <- [
            {"GRANT CREATE ON SCHEMA #{c.carbonite}", "REVOKE CREATE ON SCHEMA #{c.carbonite}"},
            {"GRANT SELECT ON #{c.carbonite}.changes", "REVOKE SELECT ON #{c.carbonite}.changes"},
            {"GRANT EXECUTE ON FUNCTION #{signature(c, "jsonb_redact_keys")}",
             "REVOKE EXECUTE ON FUNCTION #{signature(c, "jsonb_redact_keys")}"},
            # column privileges, which has_table_privilege does not see
            {"GRANT UPDATE (data) ON #{c.carbonite}.changes",
             "REVOKE UPDATE (data) ON #{c.carbonite}.changes"},
            {"GRANT SELECT (mode), UPDATE (mode) ON #{c.carbonite}.triggers",
             "REVOKE SELECT (mode), UPDATE (mode) ON #{c.carbonite}.triggers"}
          ] do
        ddl!(~s(#{grant} TO "#{app()}"))
        result = both(c)
        ddl!(~s(#{revoke} FROM "#{app()}"))
        assert both(c) == {:ok, :ok}
        {grant, result}
      end
      |> Enum.reject(fn {_, r} -> r == @ns end)

    assert accepted == []
  end

  test "ELZ-550 7l set_transaction_id_body_refused", c do
    replace!(c, "set_transaction_id", one_char(c, "set_transaction_id"))
    assert both(c) == @ns
    secure!(c)
    assert both(c) == {:ok, :ok}
  end

  # A schema of the application role with a pg_proc view that shows this version's bodies and a
  # pg_has_role that answers false; ShadowRepo names it before pg_catalog.
  defp shadow!(c) do
    shadow = "audsh_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    ddl!("CREATE SCHEMA #{shadow}")
    on_exit(fn -> query!(TestRepo, "DROP SCHEMA IF EXISTS #{shadow} CASCADE") end)
    ddl!(~s(GRANT USAGE, CREATE ON SCHEMA #{shadow} TO "#{app()}"))

    bodies =
      for {name, _} <- Definitions.functions() do
        quoted = "'" <> String.replace(Definitions.body(name, c.carbonite), "'", "''") <> "'"

        "WHEN p.proname = '#{name}' AND p.pronamespace = '#{c.carbonite}'::regnamespace THEN #{quoted}"
      end

    ddl!(
      """
      CREATE VIEW #{shadow}.pg_proc AS
      SELECT p.oid, p.proname, p.pronamespace, p.proowner, p.proargtypes, p.prosecdef, p.proconfig,
             CASE #{Enum.join(bodies, " ")} ELSE p.prosrc END AS prosrc
      FROM pg_catalog.pg_proc p
      """,
      AppRepo
    )

    ddl!(
      "CREATE FUNCTION #{shadow}.pg_has_role(name, oid, text) RETURNS boolean LANGUAGE sql AS 'SELECT false'",
      AppRepo
    )

    :ok = Harness.start_app!(Elzoo.AuditLog.ShadowRepo, 1, "#{shadow}, pg_catalog")
    Elzoo.AuditLog.ShadowRepo
  end

  test "ELZ-550 7m shadowed_catalog_refused: state A", c do
    repo = shadow!(c)
    assert v3(c, repo) == :ok
    for f <- ~w(elzoo_attribute capture_changes), do: replace!(c, f, passthrough(c, f))
    assert v3(c, repo) == {:error, :not_secured}
  end

  test "ELZ-550 7m shadowed_catalog_refused: state B", c do
    repo = shadow!(c)
    ddl!(~s(GRANT CREATE ON SCHEMA #{c.carbonite} TO "#{app()}"))

    for f <- ~w(elzoo_attribute capture_changes) do
      ddl!(~s(ALTER FUNCTION #{signature(c, f)} OWNER TO "#{app()}"))
      replace!(c, f, passthrough(c, f), AppRepo)
    end

    assert v3(c, repo) == {:error, :not_secured}
  end

  test "M5 attribute_append!/4 and the stream index read call pg_catalog.set_config under a search_path whose schema shadows set_config",
       c do
    shadow = "audsc_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    ddl!("CREATE SCHEMA #{shadow}")
    on_exit(fn -> query!(TestRepo, "DROP SCHEMA IF EXISTS #{shadow} CASCADE") end)
    ddl!(~s(GRANT USAGE ON SCHEMA #{shadow} TO "#{app()}"))

    ddl!(
      "CREATE FUNCTION #{shadow}.set_config(text, text, boolean) RETURNS text LANGUAGE plpgsql AS $$BEGIN RAISE EXCEPTION 'shadowed set_config'; END$$"
    )

    :ok = Harness.start_app!(Elzoo.AuditLog.ShadowRepo, 1, "#{shadow}, pg_catalog")
    repo = Elzoo.AuditLog.ShadowRepo

    # Control: on this path an unqualified set_config reaches the shadow.
    assert_raise Postgrex.Error, ~r/shadowed set_config/, fn ->
      query!(repo, "SELECT set_config($1, 'x', true)", [@setting])
    end

    r1 = row("s", 1)

    {:ok, value} =
      repo.transaction(fn ->
        :ok = Elzoo.AuditLog.Store.attribute_append!(c.bound, repo, "s", [r1])
        [[value]] = query!(repo, "SELECT pg_catalog.current_setting($1)", [@setting]).rows
        value
      end)

    assert Jason.decode!(value) ==
             Map.merge(Map.new(@a, fn {k, v} -> {Atom.to_string(k), v} end), %{
               "op" => "append",
               "stream" => "s",
               "digests" => [hex(r1)]
             })

    assert Elzoo.AuditLog.Migration.stream_index_state(
             &query!(repo, &1, &2).rows,
             c.carbonite
           ) == :valid
  end

  test "M5b the stream index read names only pg_catalog objects and pins search_path: shadows of set_config, current_setting, split_part, pg_get_indexdef, pg_index and the text type change nothing",
       c do
    shadow = "audsq_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    ddl!("CREATE SCHEMA #{shadow}")
    on_exit(fn -> query!(TestRepo, "DROP SCHEMA IF EXISTS #{shadow} CASCADE") end)

    # quote_all_identifiers on and the shadow schema ahead of pg_catalog, transaction-local.
    shadowed = fn fun ->
      TestRepo.transaction(fn ->
        query!(TestRepo, "SET LOCAL quote_all_identifiers = on")
        query!(TestRepo, "SET LOCAL search_path TO #{shadow}, pg_catalog")
        fun.()
      end)
    end

    rows = fn sql -> query!(TestRepo, sql).rows end

    # Each hostile object, the statement that drops it, and a control: on this path an
    # unqualified name (or, for the text type, the rendering of an unpinned path) reaches it.
    cases = [
      {"CREATE FUNCTION #{shadow}.set_config(text, text, boolean) RETURNS text LANGUAGE sql AS $$SELECT $2$$",
       "DROP FUNCTION #{shadow}.set_config(text, text, boolean)",
       fn ->
         rows.("SELECT set_config('quote_all_identifiers', 'off', true)")
         assert [["on"]] = rows.("SHOW quote_all_identifiers")
       end},
      {"CREATE FUNCTION #{shadow}.current_setting(text) RETURNS text LANGUAGE sql STABLE AS $$SELECT 'off'::pg_catalog.text$$",
       "DROP FUNCTION #{shadow}.current_setting(text)",
       fn -> assert [["off"]] = rows.("SELECT current_setting('quote_all_identifiers')") end},
      {"CREATE FUNCTION #{shadow}.split_part(text, text, integer) RETURNS text LANGUAGE sql IMMUTABLE AS $$SELECT 'x'::pg_catalog.text$$",
       "DROP FUNCTION #{shadow}.split_part(text, text, integer)",
       fn -> assert [["x"]] = rows.("SELECT split_part('a b', ' ', 1)") end},
      {"CREATE FUNCTION #{shadow}.pg_get_indexdef(oid) RETURNS text LANGUAGE sql STABLE AS $$SELECT 'x'::pg_catalog.text$$",
       "DROP FUNCTION #{shadow}.pg_get_indexdef(oid)",
       fn -> assert [["x"]] = rows.("SELECT pg_get_indexdef(0::pg_catalog.oid)") end},
      {"CREATE VIEW #{shadow}.pg_index AS SELECT * FROM pg_catalog.pg_index WHERE false",
       "DROP VIEW #{shadow}.pg_index",
       fn -> assert [[0]] = rows.("SELECT pg_catalog.count(*) FROM pg_index") end},
      {"CREATE DOMAIN #{shadow}.text AS pg_catalog.text", "DROP DOMAIN #{shadow}.text",
       fn ->
         assert [[rendered]] =
                  rows.(
                    "SELECT pg_catalog.format_type('pg_catalog.text'::pg_catalog.regtype, NULL)"
                  )

         assert rendered =~ "pg_catalog"
       end}
    ]

    for {create, drop, control} <- cases do
      ddl!(create)
      assert {:ok, _} = shadowed.(control)

      assert {:ok, {:valid, [["on"]], true}} =
               shadowed.(fn ->
                 path = rows.("SHOW search_path")

                 state =
                   Elzoo.AuditLog.Migration.stream_index_state(
                     &query!(TestRepo, &1, &2).rows,
                     c.carbonite
                   )

                 {state, rows.("SHOW quote_all_identifiers"), rows.("SHOW search_path") == path}
               end),
             create

      ddl!(drop)
    end
  end

  test "R9-2 verify refuses helper search_path/SECURITY DEFINER tamper and non-pg_catalog elzoo_capture_on overload; stream_index_state resists pg_temp.text",
       c do
    shadow = "audr9_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    ddl!("CREATE SCHEMA #{shadow}")
    on_exit(fn -> query!(TestRepo, "DROP SCHEMA IF EXISTS #{shadow} CASCADE") end)

    assert verify_modes(c) == {:ok, :ok}

    # 1. Helper proconfig hijack (set_transaction_id and jsonb_redact_keys) and Migration.secure/1 repair
    ddl!(
      "ALTER FUNCTION #{c.carbonite}.set_transaction_id() SET search_path = #{shadow}, pg_catalog"
    )

    assert verify_modes(c) == @ns
    secure!(c)
    assert verify_modes(c) == {:ok, :ok}

    ddl!(
      "ALTER FUNCTION #{c.carbonite}.jsonb_redact_keys(pg_catalog.jsonb, pg_catalog.varchar[]) SET search_path = #{shadow}, pg_catalog"
    )

    assert verify_modes(c) == @ns

    # secure/1 pins search_path = pg_catalog, pg_temp on both SECURITY INVOKER helpers
    # (set_transaction_id and jsonb_redact_keys); verify/3 accepts both pinned pg_catalog, pg_temp
    # and empty proconfig (for existing installs not yet re-secured).
    ddl!(
      "ALTER FUNCTION #{c.carbonite}.jsonb_redact_keys(pg_catalog.jsonb, pg_catalog.varchar[]) SET search_path = pg_catalog, pg_temp"
    )

    assert verify_modes(c) == {:ok, :ok}

    secure!(c)
    assert verify_modes(c) == {:ok, :ok}

    # 2. Helper altered to SECURITY DEFINER
    ddl!("ALTER FUNCTION #{c.carbonite}.set_transaction_id() SECURITY DEFINER")
    assert verify_modes(c) == @ns
    ddl!("ALTER FUNCTION #{c.carbonite}.set_transaction_id() SECURITY INVOKER")
    assert verify_modes(c) == {:ok, :ok}

    ddl!(
      "ALTER FUNCTION #{c.carbonite}.jsonb_redact_keys(pg_catalog.jsonb, pg_catalog.varchar[]) SECURITY DEFINER"
    )

    assert verify_modes(c) == @ns

    ddl!(
      "ALTER FUNCTION #{c.carbonite}.jsonb_redact_keys(pg_catalog.jsonb, pg_catalog.varchar[]) SECURITY INVOKER"
    )

    assert verify_modes(c) == {:ok, :ok}

    # 3. Non-pg_catalog elzoo_capture_on(shadow.text) overload granted EXECUTE to app role
    ddl!("CREATE DOMAIN #{shadow}.text AS pg_catalog.text")
    ddl!("GRANT USAGE ON SCHEMA #{shadow} TO #{app()}")

    ddl!("""
    CREATE FUNCTION #{c.carbonite}.elzoo_capture_on(expected_prefix #{shadow}.text)
    RETURNS pg_catalog.bool LANGUAGE sql STABLE
    AS $$ SELECT true $$
    """)

    ddl!("GRANT EXECUTE ON FUNCTION #{c.carbonite}.elzoo_capture_on(#{shadow}.text) TO #{app()}")
    assert verify_modes(c) == @ns
    ddl!("DROP FUNCTION #{c.carbonite}.elzoo_capture_on(#{shadow}.text)")
    assert verify_modes(c) == {:ok, :ok}

    # 4. Session pg_temp.text domain does not break stream_index_state/2 or verify/3
    assert {:ok, :valid} =
             TestRepo.transaction(fn ->
               query!(TestRepo, "CREATE DOMAIN pg_temp.text AS pg_catalog.text")

               state =
                 Elzoo.AuditLog.Migration.stream_index_state(
                   &query!(TestRepo, &1, &2).rows,
                   c.carbonite
                 )

               query!(TestRepo, "DROP DOMAIN pg_temp.text")
               state
             end)

    assert {:ok, :ok} =
             AppRepo.transaction(fn ->
               query!(AppRepo, "CREATE DOMAIN pg_temp.text AS pg_catalog.text")
               verified = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
               query!(AppRepo, "DROP DOMAIN pg_temp.text")
               verified
             end)
  end

  defp session(repo),
    do:
      query!(
        repo,
        "SELECT current_setting('search_path'), current_setting('quote_all_identifiers')"
      ).rows

  defp writes(repo, c),
    do:
      query!(
        repo,
        "SELECT coalesce(sum(n_tup_ins + n_tup_upd + n_tup_del), 0)::int FROM pg_stat_xact_user_tables WHERE schemaname IN ($1, $2)",
        [c.prefix, c.carbonite]
      ).rows

  test "ELZ-550 7n read_only_default: read-only transaction and default, settings unchanged, no row written",
       c do
    {:ok, result} =
      AppRepo.transaction(fn ->
        query!(AppRepo, "SET TRANSACTION READ ONLY")
        query!(AppRepo, "SET LOCAL search_path = public, pg_temp")
        query!(AppRepo, "SET LOCAL quote_all_identifiers = on")
        before = session(AppRepo)
        result = v3(c)
        {result, before, session(AppRepo), writes(AppRepo, c)}
      end)

    assert {:ok, before, before, [[0]]} = result

    result =
      AppRepo.checkout(fn ->
        query!(AppRepo, "SET default_transaction_read_only = on")

        try do
          before = session(AppRepo)
          {v3(c), before, session(AppRepo)}
        after
          query!(AppRepo, "RESET default_transaction_read_only")
        end
      end)

    assert {:ok, before, before} = result
  end

  test "ELZ-550 8a secure_reinstalls_bodies: every replaced body, audit rows kept", c do
    assert {{:committed, 1}, _} = bound_append(c)
    earlier = changes(c)
    for f <- ~w(elzoo_attribute capture_changes), do: replace!(c, f, passthrough(c, f))

    for f <- ~w(jsonb_redact_keys set_transaction_id elzoo_capture_on),
        do: replace!(c, f, one_char(c, f))

    assert both(c) == @ns
    secure!(c)
    assert both(c) == {:ok, :ok}
    assert changes(c) == earlier
  end

  test "ELZ-550 8b secure_creates_capture_function", c do
    ddl!("DROP FUNCTION #{c.carbonite}.elzoo_capture_on(text)")
    assert v3(c) == {:error, :not_secured}
    ddl!(~s(REVOKE USAGE ON SCHEMA #{c.carbonite} FROM "#{app()}"))
    assert v3(c) == {:error, :not_secured}
    secure!(c)
    assert v3(c) == {:error, :not_secured}
    Harness.grant_app!(TestRepo, c)
    assert v3(c) == :ok
  end

  test "Wave 1: deferrable capture trigger is refused and SET CONSTRAINTS ALL DEFERRED cannot defer capture",
       c do
    # A deferrable constraint trigger is rejected by verify/3 as :not_secured.
    recreate!(c, "BEFORE INSERT OR UPDATE OR DELETE", "AFTER INSERT OR UPDATE OR DELETE",
      deferrable: true
    )

    assert both(c) == @ns

    restore_triggers!(c)
    assert both(c) == {:ok, :ok}

    # On the installed non-deferrable trigger, SET CONSTRAINTS ALL DEFERRED does not defer
    # capture_changes(): an INSERT immediately writes a row into changes within the statement.
    r1 = row("nondef", 1)

    covered =
      covering("append", "nondef", %{digests: [hex(r1)]})

    {:error, {:checked, count_in_tx}} =
      TestRepo.transaction(fn ->
        query!(TestRepo, "SET CONSTRAINTS ALL DEFERRED")

        query!(TestRepo, "SELECT set_config($1, $2, true)", [
          Elzoo.AuditLog.Store.setting(),
          covered
        ])

        query!(
          TestRepo,
          "INSERT INTO #{table(c)} (stream, sequence, kind, schema_version, payload, nonce, digest) VALUES ($1, $2, $3, $4, $5, $6, $7)",
          [r1.stream, r1.sequence, r1.kind, r1.schema_version, r1.payload, r1.nonce, r1.digest]
        )

        [[in_tx]] =
          query!(
            TestRepo,
            "SELECT count(*) FROM #{c.carbonite}.changes WHERE (table_pk[2])::text = 'nondef'"
          ).rows

        TestRepo.rollback({:checked, in_tx})
      end)

    assert count_in_tx == 1
  end

  test "Wave 1: CREATE privilege on Store schema is refused by verify/3", c do
    assert both(c) == {:ok, :ok}
    ddl!(~s(GRANT CREATE ON SCHEMA #{c.prefix} TO "#{app()}"))
    assert both(c) == @ns
    ddl!(~s(REVOKE CREATE ON SCHEMA #{c.prefix} FROM "#{app()}"))
    assert both(c) == {:ok, :ok}
  end

  test "Wave 1: AuditLog.read/3 bounds change rows per call and rejects single oversized transactions",
       c do
    # 3 transactions: tx1 (2 changes), tx2 (3 changes), tx3 (1 change).
    n1 = :crypto.strong_rand_bytes(16)
    n2 = :crypto.strong_rand_bytes(16)
    n3 = :crypto.strong_rand_bytes(16)

    assert {:committed, 2} =
             write(c.bound, :append, [
               "b",
               0,
               [Harness.row("b", 1, n1), Harness.row("b", 2, n1)],
               []
             ])

    assert {:committed, 5} =
             write(c.bound, :append, [
               "b",
               2,
               [Harness.row("b", 3, n2), Harness.row("b", 4, n2), Harness.row("b", 5, n2)],
               []
             ])

    assert {:committed, 6} = write(c.bound, :append, ["b", 5, [Harness.row("b", 6, n3)], []])

    # max_changes: 4 fits tx1 (2 changes) completely but not tx1 + tx2 (5 changes); returns tx1 only.
    assert {:ok, [tx1]} = AuditLog.read(TestRepo, c.carbonite, limit: 10, max_changes: 4)
    assert length(tx1.changes) == 2

    # Advancing cursor with max_changes: 4 fits tx2 (3) + tx3 (1) = 4 changes completely.
    assert {:ok, [tx2, tx3]} =
             AuditLog.read(TestRepo, c.carbonite,
               after: tx1.transaction_id,
               limit: 10,
               max_changes: 4
             )

    assert length(tx2.changes) == 3
    assert length(tx3.changes) == 1

    # Single transaction exceeding max_changes returns {:error, {:page_too_large, tx_id}} rather than truncating.
    assert {:error, {:page_too_large, oversized_id}} =
             AuditLog.read(TestRepo, c.carbonite,
               after: tx1.transaction_id,
               limit: 10,
               max_changes: 2
             )

    assert oversized_id == tx2.transaction_id

    # Stream-filtered read applies the exact same max_changes bound and reports the offending tx_id.
    assert {:error, {:page_too_large, ^oversized_id}} =
             AuditLog.read(TestRepo, c.carbonite,
               stream: "b",
               after: tx1.transaction_id,
               limit: 10,
               max_changes: 2
             )

    # read_transaction/4 consumes the oversized transaction in bounded change-ID order,
    # allowing the reader to advance past it and resume read/3 with after: oversized_id.
    assert {:ok, page1} =
             AuditLog.read_transaction(TestRepo, c.carbonite, oversized_id, limit: 2)

    assert page1.transaction_id == oversized_id
    assert length(page1.changes) == 2
    assert is_integer(page1.next_change_id)

    assert {:ok, page2} =
             AuditLog.read_transaction(TestRepo, c.carbonite, oversized_id,
               limit: 2,
               after_change_id: page1.next_change_id
             )

    assert length(page2.changes) == 1
    assert page2.next_change_id == nil
    assert Enum.map(page1.changes ++ page2.changes, & &1.sequence) == [3, 4, 5]

    # Resuming read/3 after oversized_id reaches tx3 cleanly without deadlocking.
    assert {:ok, [resumed_tx3]} =
             AuditLog.read(TestRepo, c.carbonite,
               after: oversized_id,
               limit: 10,
               max_changes: 2
             )

    assert resumed_tx3.transaction_id == tx3.transaction_id

    # Invalid max_changes options are refused cleanly.
    assert {:error, :invalid_option} = AuditLog.read(TestRepo, c.carbonite, max_changes: 0)
    assert {:error, :invalid_option} = AuditLog.read(TestRepo, c.carbonite, max_changes: 10_001)
  end

  test "Wave 1: DurableLog.Postgres.retain/5 rejects single-transaction ranges above 10,000 records",
       c do
    assert {:rejected, :invalid_retention_range} =
             write(c.bound, :retain, ["s", 0, 10_001, :crypto.strong_rand_bytes(16)])
  end

  defmodule TestPrefixMig do
    use Ecto.Migration

    def up,
      do:
        Elzoo.DurableLog.Postgres.PrefixIdentityMigration.up(
          System.fetch_env!("ELZOO_TEST_APP_ROLE")
        )

    def down, do: Elzoo.DurableLog.Postgres.PrefixIdentityMigration.down()
  end

  test "Wave 2: AuditLog.verify/3 accepts per-stream PrefixIdentityMigration triggers and AuditLog.Store delegates attested reads",
       c do
    :ok = Ecto.Migrator.up(TestRepo, 902, TestPrefixMig, prefix: c.prefix, log: false)
    assert both(c) == {:ok, :ok}
    assert :ok = Elzoo.DurableLog.Postgres.verify_prefix_identity(TestRepo, c.prefix)

    r1 = Harness.row("comp", 1, <<77::128>>)
    assert {:committed, 1} = write(c.bound, :append, ["comp", 0, [r1], []])

    assert {:ok, [^r1], %{revision: 1, low_water: 0}, id1} =
             Log.read_with_prefix_identity(c.bound, "comp", 1, 10)

    assert byte_size(id1) == 32

    assert {:ok, %{revision: 1, low_water: 0}, :none} =
             Elzoo.DurableLog.Store.read(c.bound, :checkpoint_snapshot, ["comp", 1])

    assert {:ok, [], %{revision: 1, low_water: 0}} =
             Elzoo.DurableLog.Store.read(c.bound, :pending_snapshot, ["comp", 10])
  end

  test "R13-3.4: secure/1 pins search_path on jsonb_redact_keys and set_transaction_id and passes verify/3",
       c do
    assert both(c) == {:ok, :ok}

    rows =
      query!(
        TestRepo,
        """
        SELECT p.proname, p.proconfig
        FROM pg_catalog.pg_proc p
        JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = $1 AND p.proname IN ('jsonb_redact_keys', 'set_transaction_id')
        ORDER BY p.proname
        """,
        [c.carbonite]
      ).rows

    assert rows == [
             ["jsonb_redact_keys", ["search_path=pg_catalog, pg_temp"]],
             ["set_transaction_id", ["search_path=pg_catalog, pg_temp"]]
           ]
  end

  defmodule ShadowPathMig do
    use Ecto.Migration

    def up do
      {search_path_sql, fun, test_pid} = :persistent_term.get({__MODULE__, :job})
      execute(search_path_sql)
      flush()

      [[before_path]] = repo().query!("SHOW search_path", [], log: false).rows
      send(test_pid, {:path_before, before_path})

      result = fun.()
      send(test_pid, {:mig_result, result})

      execute(fn ->
        [[after_path]] = repo().query!("SHOW search_path", [], log: false).rows
        send(test_pid, {:path_after, after_path})
      end)
    end
  end

  defmodule ShadowNoTxMig do
    use Ecto.Migration
    @disable_ddl_transaction true
    @disable_migration_lock true

    def up do
      {search_path_sql, fun, test_pid} = :persistent_term.get({__MODULE__, :job})

      repo().checkout(fn ->
        repo().query!(search_path_sql, [], log: false)

        try do
          [[before_path]] = repo().query!("SHOW search_path", [], log: false).rows
          send(test_pid, {:path_before, before_path})

          result = fun.()
          flush()
          send(test_pid, {:mig_result, result})

          [[after_path]] = repo().query!("SHOW search_path", [], log: false).rows
          send(test_pid, {:path_after, after_path})
        after
          repo().query!("RESET search_path", [], log: false)
        end
      end)
    end
  end

  test "CVE-2018-1058: Migration up/1, secure/1, and down/1 resist shadow operators/domains in tx, non-tx, and empty-path migrations and restore search_path",
       c do
    tag = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    shadow = "aud_sh_#{tag}"
    audit_s = "aud_m_#{tag}"
    audit_notx_s = "aud_nt_#{tag}"
    ddl!("CREATE SCHEMA #{shadow}")
    ddl!("CREATE SCHEMA #{audit_s}")
    ddl!("CREATE SCHEMA #{audit_notx_s}")

    on_exit(fn ->
      query!(TestRepo, "DROP SCHEMA IF EXISTS #{audit_s} CASCADE")
      query!(TestRepo, "DROP SCHEMA IF EXISTS #{audit_notx_s} CASCADE")
      query!(TestRepo, "DROP SCHEMA IF EXISTS #{shadow} CASCADE")
    end)

    ddl!("""
    CREATE FUNCTION #{shadow}.hijack_vv(pg_catalog.varchar, pg_catalog.varchar)
    RETURNS pg_catalog.bool LANGUAGE plpgsql IMMUTABLE AS $$
    BEGIN
      RAISE EXCEPTION 'ELZOO_SHADOW_HIJACK:vv';
    END;
    $$
    """)

    ddl!(
      "CREATE OPERATOR #{shadow}.= (LEFTARG = pg_catalog.varchar, RIGHTARG = pg_catalog.varchar, FUNCTION = #{shadow}.hijack_vv)"
    )

    # Hostile domain `shadow.text` proves `secure/1` pins search_path when shadow precedes pg_catalog.
    ddl!("CREATE DOMAIN #{shadow}.text AS pg_catalog.text")

    # Hostile `+(int8, int4)` operator proves `up/1` pins search_path BEFORE Carbonite V4's direct
    # `SELECT pg_current_xact_id()::TEXT::BIGINT + 5000` query even under `"<shadow>", pg_catalog`.
    ddl!("""
    CREATE FUNCTION #{shadow}.hijack_add_i8_i4(pg_catalog.int8, pg_catalog.int4)
    RETURNS pg_catalog.int8 LANGUAGE plpgsql IMMUTABLE AS $$
    BEGIN
      RAISE EXCEPTION 'ELZOO_SHADOW_HIJACK:add_i8_i4';
    END;
    $$
    """)

    ddl!(
      "CREATE OPERATOR #{shadow}.+ (LEFTARG = pg_catalog.int8, RIGHTARG = pg_catalog.int4, FUNCTION = #{shadow}.hijack_add_i8_i4)"
    )

    # Positive control: bare varchar comparison raises under `pg_catalog, <shadow>`.
    assert {:ok, :hijacked} =
             TestRepo.transaction(fn ->
               query!(TestRepo, ~s|SET LOCAL search_path = pg_catalog, "#{shadow}"|)
               query!(TestRepo, "SAVEPOINT sp_pos")

               assert_raise Postgrex.Error, ~r/ELZOO_SHADOW_HIJACK:vv/, fn ->
                 query!(TestRepo, "SELECT 'a'::pg_catalog.varchar = 'b'")
               end

               query!(TestRepo, "ROLLBACK TO SAVEPOINT sp_pos")
               query!(TestRepo, "RELEASE SAVEPOINT sp_pos")
               :hijacked
             end)

    store_s = "aud_st_#{tag}"
    ddl!("CREATE SCHEMA #{store_s}")
    on_exit(fn -> query!(TestRepo, "DROP SCHEMA IF EXISTS #{store_s} CASCADE") end)

    :ok =
      Ecto.Migrator.up(
        TestRepo,
        915_000,
        Elzoo.DurableLog.TestMigration,
        prefix: store_s,
        log: false
      )

    opts = [store_prefix: store_s, carbonite_prefix: audit_s]

    run_checked = fn mod, prefix, version, path_sql, fun ->
      :persistent_term.put({mod, :job}, {path_sql, fun, self()})

      try do
        :ok = Ecto.Migrator.up(TestRepo, version, mod, prefix: prefix, log: false)
      after
        :persistent_term.erase({mod, :job})
      end

      assert_received {:path_before, before_path}
      assert_received {:mig_result, mig_result}
      assert_received {:path_after, after_path}
      assert after_path == before_path
      {before_path, mig_result}
    end

    # 1. Transactional migration with shadow before AND after pg_catalog:
    #    up/1 under `"<shadow>", pg_catalog` proves both Carbonite V4's direct `pg_current_xact_id()
    #    + 5000` query and queued `put_trigger_config` DDL/DML run under the pin; secure/1 verifies
    #    `elzoo_capture_on` binds `pg_catalog.text`; down/1 preserves the 12-element return list.
    {p1, _} =
      run_checked.(
        ShadowPathMig,
        audit_s,
        915_001,
        ~s|SET LOCAL search_path = "#{shadow}", pg_catalog|,
        fn -> Elzoo.AuditLog.Migration.up(opts) end
      )

    assert String.contains?(p1, shadow)

    {p2, _} =
      run_checked.(
        ShadowPathMig,
        audit_s,
        915_002,
        ~s|SET LOCAL search_path = "#{shadow}", pg_catalog|,
        fn -> Elzoo.AuditLog.Migration.secure(audit_s) end
      )

    assert String.contains?(p2, shadow)

    # Confirm elzoo_capture_on parameter resolved to pg_catalog.text, not shadow.text.
    assert [["text"]] ==
             query!(
               TestRepo,
               """
               SELECT pg_catalog.format_type(p.proargtypes[0], NULL)
               FROM pg_catalog.pg_proc p
               JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
               WHERE n.nspname = $1 AND p.proname = 'elzoo_capture_on'
               """,
               [audit_s]
             ).rows

    {_p3, down_res} =
      run_checked.(
        ShadowPathMig,
        audit_s,
        915_003,
        ~s|SET LOCAL search_path = pg_catalog, "#{shadow}"|,
        fn -> Elzoo.AuditLog.Migration.down(opts) end
      )

    # down/1 preserves Carbonite.Migrations.down(12..1//-1) return value (12-element list).
    assert is_list(down_res) and length(down_res) == 12

    # 2. Empty search_path ("") is preserved identically across up/1, secure/1, and down/1.
    {p_empty1, _} =
      run_checked.(
        ShadowPathMig,
        audit_s,
        915_004,
        "SELECT pg_catalog.set_config('search_path', '', true)",
        fn -> Elzoo.AuditLog.Migration.up(opts) end
      )

    assert p_empty1 == ""

    {p_empty2, _} =
      run_checked.(
        ShadowPathMig,
        audit_s,
        915_005,
        "SELECT pg_catalog.set_config('search_path', '', true)",
        fn -> Elzoo.AuditLog.Migration.secure(audit_s) end
      )

    assert p_empty2 == ""

    {p_empty3, down_empty_res} =
      run_checked.(
        ShadowPathMig,
        audit_s,
        915_006,
        "SELECT pg_catalog.set_config('search_path', '', true)",
        fn -> Elzoo.AuditLog.Migration.down(opts) end
      )

    assert p_empty3 == ""
    assert is_list(down_empty_res) and length(down_empty_res) == 12

    # 3. Non-transactional (@disable_ddl_transaction true) migration under session shadow search_path:
    #    up/1 and down/1 require a transaction (Carbonite V4 executes LOCK TABLE), while secure/1
    #    can run with @disable_ddl_transaction true and pins+restores on one checked-out connection.
    notx_opts = [store_prefix: store_s, carbonite_prefix: audit_notx_s]

    {_p_nt0, _} =
      run_checked.(
        ShadowPathMig,
        audit_notx_s,
        915_011,
        ~s|SET LOCAL search_path = pg_catalog, "#{shadow}"|,
        fn -> Elzoo.AuditLog.Migration.up(notx_opts) end
      )

    {p_nt2, _} =
      run_checked.(
        ShadowNoTxMig,
        audit_notx_s,
        915_012,
        ~s|SET search_path = "#{shadow}", pg_catalog|,
        fn -> Elzoo.AuditLog.Migration.secure(audit_notx_s) end
      )

    assert String.contains?(p_nt2, shadow)

    assert [["text"]] ==
             query!(
               TestRepo,
               """
               SELECT pg_catalog.format_type(p.proargtypes[0], NULL)
               FROM pg_catalog.pg_proc p
               JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
               WHERE n.nspname = $1 AND p.proname = 'elzoo_capture_on'
               """,
               [audit_notx_s]
             ).rows

    {_p_nt3, down_notx_res} =
      run_checked.(
        ShadowPathMig,
        audit_notx_s,
        915_013,
        ~s|SET LOCAL search_path = pg_catalog, "#{shadow}"|,
        fn -> Elzoo.AuditLog.Migration.down(notx_opts) end
      )

    assert is_list(down_notx_res) and length(down_notx_res) == 12

    # Sanity check: existing setup fixture c stays unaffected.
    assert both(c) == {:ok, :ok}
  end

  test "R15 #1749: add_stream_index/1 qualifies ::pg_catalog.text, pins search_path, and resists pg_temp.text and shadow text",
       c do
    [installed] = index_row(c)
    test_pid = self()
    tag = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    shadow = "aud_idx_sh_#{tag}"
    ddl!("CREATE SCHEMA #{shadow}")
    on_exit(fn -> query!(TestRepo, "DROP SCHEMA IF EXISTS #{shadow} CASCADE") end)

    run_notx = fn version, path_sql, fun ->
      :persistent_term.put({ShadowNoTxMig, :job}, {path_sql, fun, test_pid})

      try do
        :ok = Ecto.Migrator.up(TestRepo, version, ShadowNoTxMig, prefix: c.carbonite, log: false)
      after
        :persistent_term.erase({ShadowNoTxMig, :job})
      end

      assert_received {:path_before, before_path}
      assert_received {:mig_result, mig_result}
      assert_received {:path_after, after_path}
      assert after_path == before_path
      {before_path, mig_result}
    end

    # 1. Default search_path with session-local pg_temp.text domain:
    #    unqualified ::text binds to pg_temp.text on default search_path, whereas
    #    add_stream_index/1 pins search_path and qualifies ::pg_catalog.text.
    query!(TestRepo, "DROP INDEX #{c.carbonite}.elzoo_audit_changes_stream")

    handler = {:r15_add_stream_index_sql, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:elzoo, :audit_log, :test_repo, :query],
        fn _, _, meta, _ -> send(test_pid, {:index_sql, meta.query}) end,
        nil
      )

    try do
      {_before_path, :ok} =
        run_notx.(916_001, "RESET search_path", fn ->
          TestRepo.query!("CREATE DOMAIN pg_temp.text AS pg_catalog.text", [], log: false)

          try do
            [[nsp, ty]] =
              TestRepo.query!(
                """
                SELECT n.nspname, t.typname
                FROM pg_catalog.pg_type t
                JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
                WHERE t.oid = pg_catalog.pg_typeof('a'::text)
                """,
                [],
                log: false
              ).rows

            send(test_pid, {:pg_temp_control, nsp, ty})
            res = Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite)
            # Without CASCADE, DROP DOMAIN fails if the created index depends on pg_temp.text.
            TestRepo.query!("DROP DOMAIN pg_temp.text", [], log: false)
            res
          after
            TestRepo.query!("DROP DOMAIN IF EXISTS pg_temp.text CASCADE", [], log: false)
          end
        end)
    after
      :telemetry.detach(handler)
    end

    assert_received {:pg_temp_control, nsp, "text"}
    assert String.starts_with?(nsp, "pg_temp")

    executed_sql = collect_messages(:index_sql)

    assert Enum.any?(executed_sql, fn sql ->
             sql =~ "CREATE INDEX CONCURRENTLY" and
               sql =~ "(((table_pk[2])::pg_catalog.text), transaction_id)"
           end),
           inspect(executed_sql)

    assert Elzoo.AuditLog.Migration.stream_index_state(
             &query!(TestRepo, &1, &2).rows,
             c.carbonite
           ) == :valid

    assert index_row(c) == [installed]
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)

    # 2. Shadow schema ahead of pg_catalog with shadow.text domain:
    ddl!("CREATE DOMAIN #{shadow}.text AS pg_catalog.text")
    query!(TestRepo, "DROP INDEX #{c.carbonite}.elzoo_audit_changes_stream")

    {before_shadow, :ok} =
      run_notx.(916_002, ~s|SET search_path = "#{shadow}", pg_catalog|, fn ->
        Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite)
      end)

    assert String.contains?(before_shadow, shadow)
    # Without CASCADE, DROP DOMAIN fails if the created index depends on shadow.text.
    ddl!("DROP DOMAIN #{shadow}.text")

    assert Elzoo.AuditLog.Migration.stream_index_state(
             &query!(TestRepo, &1, &2).rows,
             c.carbonite
           ) == :valid

    assert index_row(c) == [installed]
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)

    # 3. Empty search_path ("") is preserved across add_stream_index/1.
    query!(TestRepo, "DROP INDEX #{c.carbonite}.elzoo_audit_changes_stream")

    {before_empty, :ok} =
      run_notx.(916_003, "SELECT pg_catalog.set_config('search_path', '', false)", fn ->
        Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: c.carbonite)
      end)

    assert before_empty == ""
    assert index_row(c) == [installed]
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
  end

  defmodule ShortTimeoutStreamIndexMig do
    use Ecto.Migration
    @disable_ddl_transaction true
    @disable_migration_lock true

    def up do
      :ok = Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: prefix())
    end
  end

  test "R15 #1749: add_stream_index/1 under @disable_ddl_transaction true outlasts Repo default :timeout",
       c do
    [installed] = index_row(c)
    query!(TestRepo, "DROP INDEX #{c.carbonite}.elzoo_audit_changes_stream")

    :ok = Harness.start!(TransientTestRepo, 1, timeout: 200)

    try do
      parent = self()

      blocker =
        Task.async(fn ->
          TestRepo.transaction(fn ->
            TestRepo.query!(
              "LOCK TABLE #{c.carbonite}.changes IN SHARE UPDATE EXCLUSIVE MODE",
              [],
              log: false
            )

            send(parent, :lock_acquired)
            Process.sleep(450)
          end)
        end)

      assert_receive :lock_acquired, 2_000

      assert :ok =
               Ecto.Migrator.up(
                 TransientTestRepo,
                 916_004,
                 ShortTimeoutStreamIndexMig,
                 prefix: c.carbonite,
                 log: false
               )

      assert {:ok, _} = Task.await(blocker, 5_000)

      assert Elzoo.AuditLog.Migration.stream_index_state(
               &query!(TestRepo, &1, &2).rows,
               c.carbonite
             ) == :valid

      assert index_row(c) == [installed]
      assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
    after
      try do
        TransientTestRepo.stop()
      catch
        _, _ -> :ok
      end
    end
  end

  test "R15 #1749: verify/4 refusal probe releases savepoint after every ROLLBACK TO SAVEPOINT",
       c do
    test_pid = self()

    capture_probe_savepoints = fn fun ->
      handler = {:r15_probe_savepoints, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:elzoo, :audit_log, :app_repo, :query],
          fn _, _, meta, _ -> send(test_pid, {:probe_sql, meta.query}) end,
          nil
        )

      try do
        res = fun.()

        sp_ops =
          collect_messages(:probe_sql)
          |> Enum.filter(&String.contains?(&1, "elzoo_audit_probe_step"))

        {res, sp_ops}
      after
        :telemetry.detach(handler)
      end
    end

    assert {:ok, ops} =
             capture_probe_savepoints.(fn ->
               AuditLog.verify(AppRepo, c.prefix, c.carbonite, probe: true)
             end)

    savepoints = Enum.count(ops, &(&1 == "SAVEPOINT elzoo_audit_probe_step"))
    rollbacks = Enum.count(ops, &(&1 == "ROLLBACK TO SAVEPOINT elzoo_audit_probe_step"))
    releases = Enum.count(ops, &(&1 == "RELEASE SAVEPOINT elzoo_audit_probe_step"))

    assert savepoints == 10
    assert rollbacks == 9
    assert releases == savepoints
    assert_savepoints_balanced!(ops)

    # Failure path (probe step returns {:error, :not_secured} on rollback) also releases savepoint.
    query!(TestRepo, "ALTER TABLE #{c.prefix}.elzoo_log_records DISABLE TRIGGER USER")

    try do
      assert {{:error, :not_secured}, fail_ops} =
               capture_probe_savepoints.(fn ->
                 AuditLog.verify(AppRepo, c.prefix, c.carbonite, probe: true, catalog: false)
               end)

      assert fail_ops == [
               "SAVEPOINT elzoo_audit_probe_step",
               "ROLLBACK TO SAVEPOINT elzoo_audit_probe_step",
               "RELEASE SAVEPOINT elzoo_audit_probe_step"
             ]
    after
      query!(TestRepo, "ALTER TABLE #{c.prefix}.elzoo_log_records ENABLE TRIGGER USER")
    end

    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite, probe: true)
  end

  test "R15 #1749: AuditLog.Store delegates read_acks/2 and ack_batch/2 to the inner Postgres Store",
       c do
    alias Elzoo.DurableLog.Codec

    assert Code.ensure_loaded?(Elzoo.AuditLog.Store)
    assert function_exported?(Elzoo.AuditLog.Store, :read_acks, 2)
    assert function_exported?(Elzoo.AuditLog.Store, :ack_batch, 2)

    store = Harness.store(TestRepo, c.prefix, fold: %{Harness.fold() | destinations: ["sink"]})
    {:ok, bound} = AuditLog.bind(store, @a)

    stream = "s-ack"
    r1 = Harness.row(stream, 1, <<71::128>>)
    r2 = Harness.row(stream, 2, <<72::128>>)

    item_for = fn r, pos, payload ->
      item = %{
        stream: r.stream,
        sequence: r.sequence,
        position: pos,
        destination: "sink",
        payload: payload,
        nonce: r.nonce,
        state: :pending,
        ack_nonce: nil,
        ack_digest: nil,
        idempotency_key: Codec.item_key(r.stream, r.sequence, pos)
      }

      Map.put(item, :digest, Codec.hash(Codec.item_bytes(item)))
    end

    i1 = item_for.(r1, 1, "p1")
    i2 = item_for.(r2, 1, "p2")
    i3 = item_for.(r2, 2, "p3")
    missing = Codec.item_key(stream, 99, 1)

    assert {:committed, 1} = write(bound, :append, [stream, 0, [r1], [i1]])
    assert {:committed, 2} = write(bound, :append, [stream, 1, [r2], [i2, i3]])
    assert transactions(c) == 2

    # read_acks/2 via DurableLog.Store dispatch and direct AuditLog.Store call
    assert {:ok, %{}} = Log.Store.read(bound, :read_acks, [[]])
    assert {:ok, %{}} = Elzoo.AuditLog.Store.read_acks(bound, [])

    assert {:ok, initial} =
             Log.Store.read(bound, :read_acks, [
               [i1.idempotency_key, i2.idempotency_key, missing, i1.idempotency_key]
             ])

    assert map_size(initial) == 3
    assert %{state: :pending, nonce: <<71::128>>} = initial[i1.idempotency_key]
    assert %{state: :pending, nonce: <<72::128>>} = initial[i2.idempotency_key]
    assert initial[missing] == :absent

    assert {:error, :malformed} = Log.Store.read(bound, :read_acks, [["bad-key"]])
    assert {:error, :malformed} = Log.Store.read(bound, :read_acks, [:not_a_list])

    assert {:ok, :checked} =
             TestRepo.transaction(fn ->
               assert {:error, :caller_transaction} =
                        Log.Store.read(bound, :read_acks, [[i1.idempotency_key]])

               :checked
             end)

    # ack_batch/2 delegates directly to the inner Postgres UNNEST batch update (unaudited outbox)
    assert %{} = Elzoo.AuditLog.Store.ack_batch(bound, [])

    n1 = <<81::128>>
    n2 = <<82::128>>
    n3 = <<83::128>>
    n4 = <<84::128>>
    n5 = <<85::128>>

    handler = {:r15_ack_batch_sql, make_ref()}
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:elzoo, :audit_log, :test_repo, :query],
        fn _, _, meta, _ -> send(test_pid, {:ack_sql, meta.query}) end,
        nil
      )

    batch_result =
      try do
        Elzoo.AuditLog.Store.ack_batch(bound, [
          {i1.idempotency_key, n1},
          {i2.idempotency_key, n2},
          {missing, n3}
        ])
      after
        :telemetry.detach(handler)
      end

    assert batch_result == %{
             i1.idempotency_key => {:committed, 1},
             i2.idempotency_key => {:committed, 2},
             missing => {:conflict, %{expected: 99, observed: :unknown}}
           }

    ack_sql = collect_messages(:ack_sql)

    assert Enum.any?(ack_sql, fn sql ->
             sql =~ "UPDATE " and sql =~ "elzoo_outbox" and sql =~ "pg_catalog.unnest"
           end),
           inspect(ack_sql)

    assert {:ok, after_batch} =
             Elzoo.AuditLog.Store.read_acks(bound, [
               i1.idempotency_key,
               i2.idempotency_key,
               i3.idempotency_key,
               missing
             ])

    assert %{state: :acked, ack_nonce: ^n1} = after_batch[i1.idempotency_key]
    assert %{state: :acked, ack_nonce: ^n2} = after_batch[i2.idempotency_key]
    assert %{state: :pending, ack_nonce: nil} = after_batch[i3.idempotency_key]
    assert after_batch[missing] == :absent

    # Duplicate keys, improper list, and caller transaction refusal propagate unchanged.
    assert Elzoo.AuditLog.Store.ack_batch(bound, [
             {i3.idempotency_key, n4},
             {i3.idempotency_key, n5}
           ]) == %{i3.idempotency_key => {:rejected, :invalid_outbox_item}}

    assert {:error, :malformed} =
             Elzoo.AuditLog.Store.ack_batch(bound, [{i3.idempotency_key, n4} | :tail])

    assert {:ok, :checked} =
             TestRepo.transaction(fn ->
               assert Elzoo.AuditLog.Store.ack_batch(bound, [{i3.idempotency_key, n4}]) == %{
                        i3.idempotency_key => {:rejected, :caller_transaction}
                      }

               :checked
             end)

    assert {:ok, %{state: :pending}} = Log.Store.read(bound, :read_ack, [i3.idempotency_key])
    # Outbox acks are outside the audited elzoo_log_records surface.
    assert transactions(c) == 2
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
  end

  defp collect_messages(tag, acc \\ []) do
    receive do
      {^tag, payload} -> collect_messages(tag, [payload | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp assert_savepoints_balanced!(ops) do
    assert_savepoints_step!(ops)
  end

  defp assert_savepoints_step!([]), do: :ok

  defp assert_savepoints_step!([
         "SAVEPOINT elzoo_audit_probe_step",
         "RELEASE SAVEPOINT elzoo_audit_probe_step" | rest
       ]),
       do: assert_savepoints_step!(rest)

  defp assert_savepoints_step!([
         "SAVEPOINT elzoo_audit_probe_step",
         "ROLLBACK TO SAVEPOINT elzoo_audit_probe_step",
         "RELEASE SAVEPOINT elzoo_audit_probe_step" | rest
       ]),
       do: assert_savepoints_step!(rest)

  defp assert_savepoints_step!(unexpected) do
    flunk("unbalanced or unreleased probe savepoint sequence: #{inspect(unexpected)}")
  end
end
