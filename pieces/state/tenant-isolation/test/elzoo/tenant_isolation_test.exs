# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/tenant_isolation_test_helper.exs", __DIR__)

defmodule Elzoo.TenantIsolationTest do
  use ExUnit.Case, async: false
  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias Elzoo.TenantIsolation, as: TI
  alias Elzoo.TenantIsolation.Migration

  alias Elzoo.TenantIsolation.{
    AdminRepo,
    AppRepo,
    DownRepo,
    Harness,
    LogRepo,
    SandboxRepo,
    TestRepo
  }

  @message "invalid tenant isolation identifier or options"
  @denied :insufficient_privilege

  setup_all do
    Harness.start!(AdminRepo, pool_size: 2)

    if Harness.bypass?(AdminRepo),
      do: raise("the test role bypasses row security; the cases need a non-bypass owner")

    [[version]] = Harness.query!(AdminRepo, "SELECT current_setting('server_version_num')").rows
    assert String.to_integer(version) in 190_000..199_999
    # pool_size 1: every call and every check below runs on the same pooled connection.
    Harness.start!(TestRepo, pool_size: 1)
    Harness.start!(SandboxRepo, pool_size: 1, pool: Sandbox)
    Sandbox.mode(SandboxRepo, :manual)
    :ok
  end

  setup do
    prefix = Harness.install!(AdminRepo)
    on_exit(fn -> Harness.drop!(AdminRepo, prefix) end)
    {:ok, p: prefix}
  end

  defp q(sql, params \\ []), do: qr(TestRepo, sql, params)
  defp q!(sql, params \\ []), do: qr!(TestRepo, sql, params)
  defp qr(repo, sql, params \\ []), do: SQL.query(repo, sql, params, log: false)
  defp qr!(repo, sql, params \\ []), do: SQL.query!(repo, sql, params, log: false).rows

  defp t1, do: %{tenant: "T1"}

  defp denied?(result),
    do: match?({:error, %Postgrex.Error{postgres: %{code: @denied}}}, result)

  # Ground truth as the owner with FORCE dropped inside a rolled-back transaction.
  defp truth(p, table) do
    {:error, {:rows, rows}} =
      AdminRepo.transact(fn ->
        Harness.query!(AdminRepo, "ALTER TABLE #{p}.#{table} NO FORCE ROW LEVEL SECURITY")

        cols = if table == "flat", do: "tenant, body", else: "tenant, space, body"

        {:error,
         {:rows, Harness.query!(AdminRepo, "SELECT #{cols} FROM #{p}.#{table} ORDER BY body").rows}}
      end)

    rows
  end

  defp seed_flat(p, repo \\ TestRepo) do
    for {t, b} <- [{"T1", "a"}, {"T1", "b"}, {"T2", "c"}, {"T2", "d"}] do
      {:ok, _} =
        TI.transact(repo, %{tenant: t}, fn ->
          qr(repo, "INSERT INTO #{p}.flat (tenant, body) VALUES ($1, $2)", [t, b])
        end)
    end
  end

  defp bodies(repo \\ TestRepo, p, table, scope) do
    {:ok, rows} =
      TI.transact(repo, scope, fn ->
        {:ok, repo.all(from(r in table, select: r.body, order_by: r.body), prefix: p)}
      end)

    rows
  end

  # Readers and visible rows on the connection, outside the helper.
  defp outside(repo \\ TestRepo, p),
    do:
      hd(
        qr!(
          repo,
          "SELECT #{p}.elzoo_tenant_id(), #{p}.elzoo_space_ids(), (SELECT count(*) FROM #{p}.flat), (SELECT count(*) FROM #{p}.notes), pg_backend_pid()"
        )
      )

  describe "1 flat table" do
    test "T1 reads, updates and deletes only T1 rows; a forgotten filter returns only T1 rows",
         %{p: p} do
      seed_flat(p)
      assert bodies(p, "flat", t1()) == ["a", "b"]

      assert {:ok, {2, 0, 0, ["u", "u"], 2}} =
               TI.transact(TestRepo, t1(), fn ->
                 {updated, _} =
                   TestRepo.update_all(from(r in "flat", update: [set: [body: "u"]]), [], prefix: p)

                 {:ok, %{num_rows: other_updated}} =
                   q("UPDATE #{p}.flat SET body = 'v' WHERE body IN ('c', 'd')")

                 {:ok, %{num_rows: other_deleted}} =
                   q("DELETE FROM #{p}.flat WHERE body IN ('c', 'd')")

                 seen = TestRepo.all(from(r in "flat", select: r.body), prefix: p)
                 {deleted, _} = TestRepo.delete_all("flat", prefix: p)
                 {:ok, {updated, other_updated, other_deleted, seen, deleted}}
               end)

      assert truth(p, "flat") == [["T2", "c"], ["T2", "d"]]
    end

    test "an INSERT or an UPDATE that writes T2 under T1 fails 42501 and leaves no row", %{p: p} do
      seed_flat(p)
      before = truth(p, "flat")

      assert denied?(
               TI.transact(TestRepo, t1(), fn ->
                 q("INSERT INTO #{p}.flat (tenant, body) VALUES ('T2', 'z')")
               end)
             )

      assert_raise Postgrex.Error, ~r/row-level security/, fn ->
        TI.transact(TestRepo, t1(), fn ->
          {:ok, TestRepo.insert_all("flat", [%{tenant: "T2", body: "z"}], prefix: p)}
        end)
      end

      assert denied?(
               TI.transact(TestRepo, t1(), fn ->
                 q("UPDATE #{p}.flat SET tenant = 'T2' WHERE body = 'a'")
               end)
             )

      assert truth(p, "flat") == before
      assert bodies(p, "flat", %{tenant: "T2"}) == ["c", "d"]
    end
  end

  describe "2 spaced table" do
    @weird ["NULL", "{a}", ~s("q"), "b\\s", ","]

    setup %{p: p} do
      rows =
        [{"T1", "s1", "a"}, {"T1", "s2", "b"}, {"T2", "s1", "c"}] ++
          Enum.map(Enum.with_index(@weird), fn {s, i} -> {"T1", s, "w#{i}"} end) ++
          [{"T1", "a", "p0"}, {"T1", "q", "p1"}, {"T1", "b", "p2"}, {"T1", "{a,b}", "p3"}]

      for {t, s, b} <- rows do
        {:ok, _} =
          TI.transact(TestRepo, %{tenant: t, spaces: [s]}, fn ->
            q("INSERT INTO #{p}.notes (tenant, space, body) VALUES ($1, $2, $3)", [t, s, b])
          end)
      end

      # A NULL space row, written by the owner with FORCE dropped.
      {:ok, _} =
        AdminRepo.transact(fn ->
          Harness.query!(AdminRepo, "ALTER TABLE #{p}.notes NO FORCE ROW LEVEL SECURITY")

          Harness.query!(
            AdminRepo,
            "INSERT INTO #{p}.notes (tenant, space, body) VALUES ('T1', NULL, 'n')"
          )

          {:ok, Harness.query!(AdminRepo, "ALTER TABLE #{p}.notes FORCE ROW LEVEL SECURITY")}
        end)

      :ok
    end

    test "only listed spaces of the scope's tenant; [] and a flat scope show nothing", %{p: p} do
      assert bodies(p, "notes", %{tenant: "T1", spaces: ["s1"]}) == ["a"]
      assert bodies(p, "notes", %{tenant: "T2", spaces: ["s1"]}) == ["c"]
      assert bodies(p, "notes", %{tenant: "T1", spaces: []}) == []
      assert bodies(p, "notes", %{tenant: "T1"}) == []
      assert bodies(p, "notes", %{tenant: "T1", spaces: ["s1", "s1"]}) == ["a"]
    end

    test "space IDs NULL, {a}, \"q\", b\\s and , match exactly", %{p: p} do
      for {s, i} <- Enum.with_index(@weird) do
        assert {:ok, {[[[^s]]], ["w" <> _ = body]}} =
                 TI.transact(TestRepo, %{tenant: "T1", spaces: [s]}, fn ->
                   {:ok,
                    {q!("SELECT #{p}.elzoo_space_ids()"),
                     TestRepo.all(from(r in "notes", select: r.body), prefix: p)}}
                 end)

        assert body == "w#{i}"
      end

      assert bodies(p, "notes", %{tenant: "T1", spaces: @weird}) == ~w(w0 w1 w2 w3 w4)
      assert bodies(p, "notes", %{tenant: "T1", spaces: ["a", "q", "b"]}) == ~w(p0 p1 p2)
      assert bodies(p, "notes", %{tenant: "T1", spaces: ["{a,b}"]}) == ["p3"]
    end

    test "a space removed from the list for the next call is hidden on that call", %{p: p} do
      assert bodies(p, "notes", %{tenant: "T1", spaces: ["s1", "s2"]}) == ["a", "b"]
      assert bodies(p, "notes", %{tenant: "T1", spaces: ["s1"]}) == ["a"]
    end

    test "writes outside the listed spaces and NULL space writes fail 42501", %{p: p} do
      before = truth(p, "notes")
      scope = %{tenant: "T1", spaces: ["s1"]}

      for sql <- [
            "INSERT INTO #{p}.notes (tenant, space, body) VALUES ('T1', 's2', 'z')",
            "INSERT INTO #{p}.notes (tenant, space, body) VALUES ('T1', NULL, 'z')",
            "INSERT INTO #{p}.notes (tenant, space, body) VALUES ('T2', 's1', 'z')",
            "UPDATE #{p}.notes SET space = 's2' WHERE body = 'a'",
            "UPDATE #{p}.notes SET space = NULL WHERE body = 'a'"
          ] do
        assert denied?(TI.transact(TestRepo, scope, fn -> q(sql) end)), sql
      end

      assert truth(p, "notes") == before
      assert ["T1", nil, "n"] in before
    end
  end

  # Outside the helper, then after each outcome of a call, on the repo's one connection: the
  # readers show no tenant and no space and the tables no row.
  defp fail_closed_sequence(repo, p) do
    scope = %{tenant: "T1", spaces: ["s1"]}
    assert [nil, [], 0, 0, pid] = outside(repo, p)

    assert {:ok, ["T1", ["s1"], 2, 0, ^pid]} =
             TI.transact(repo, scope, fn -> {:ok, outside(repo, p)} end)

    assert [nil, [], 0, 0, ^pid] = outside(repo, p)

    assert {:error, :boom} = TI.transact(repo, scope, fn -> {:error, :boom} end)
    assert [nil, [], 0, 0, ^pid] = outside(repo, p)

    assert {:error, :value} = TI.transact(repo, scope, fn -> repo.rollback(:value) end)
    assert [nil, [], 0, 0, ^pid] = outside(repo, p)

    assert_raise RuntimeError, "raised", fn ->
      TI.transact(repo, scope, fn -> raise "raised" end)
    end

    assert [nil, [], 0, 0, ^pid] = outside(repo, p)

    assert_raise ArgumentError, fn -> TI.transact(repo, scope, fn -> :neither end) end
    assert [nil, [], 0, 0, ^pid] = outside(repo, p)

    # fun caught a failed statement and still returns {:ok, _}: the clearing query raises.
    assert_raise Postgrex.Error, ~r/current transaction is aborted/, fn ->
      TI.transact(repo, scope, fn ->
        {:error, _} = qr(repo, "INSERT INTO #{p}.flat (tenant, body) VALUES ('T2', 'z')")
        {:ok, :caught}
      end)
    end

    assert [nil, [], 0, 0, ^pid] = outside(repo, p)
    assert bodies(repo, p, "flat", %{tenant: "T2"}) == ["c", "d"]

    # fun swallowed a failed nested transact and returns {:ok, _}: transact/2 gives
    # {:error, :rollback}, and so does the helper. DBConnection disconnects the aborted
    # connection on the refused clearing query (and logs it), so the pid may change here; under
    # Sandbox that disconnect also ends the sandbox transaction and its seeded rows.
    nested = fn ->
      {:error, :inner} = repo.transact(fn -> {:error, :inner} end)
      {:ok, :swallowed}
    end

    capture_log(fn ->
      assert repo.transact(nested) == {:error, :rollback}
      assert TI.transact(repo, scope, nested) == {:error, :rollback}
      assert [nil, [], 0, 0, _] = outside(repo, p)
    end)
  end

  describe "3 fail closed" do
    test "on one pooled connection (DBConnection.ConnectionPool) every outcome leaves no scope",
         %{p: p} do
      seed_flat(p)
      assert denied?(q("INSERT INTO #{p}.flat (tenant, body) VALUES ('T1', 'z')"))
      fail_closed_sequence(TestRepo, p)
      assert bodies(p, "flat", t1()) == ["a", "b"]
    end

    test "under Ecto.Adapters.SQL.Sandbox savepoints every outcome leaves no scope", %{p: p} do
      :ok = Sandbox.checkout(SandboxRepo)
      on_exit(fn -> Sandbox.checkin(SandboxRepo) end)
      seed_flat(p, SandboxRepo)
      fail_closed_sequence(SandboxRepo, p)
    end

    test "a call nested in an open transaction is :in_transaction and runs nothing", %{p: p} do
      for repo <- [TestRepo, SandboxRepo] do
        if repo == SandboxRepo, do: :ok = Sandbox.checkout(SandboxRepo)

        assert {:ok, {{:error, {:tenant_isolation, :in_transaction}}, [nil, [], 0, 0, _]}} =
                 repo.transact(fn ->
                   inner =
                     TI.transact(repo, t1(), fn ->
                       send(self(), :ran)
                       {:ok, :ran}
                     end)

                   {:ok, {inner, outside(repo, p)}}
                 end)

        refute_received :ran
        if repo == SandboxRepo, do: Sandbox.checkin(SandboxRepo)
      end
    end

    test "SET LOCAL row_security = off inside fun gives 42501", %{p: p} do
      seed_flat(p)

      assert denied?(
               TI.transact(TestRepo, t1(), fn ->
                 {:ok, _} = q("SET LOCAL row_security = off")
                 q("SELECT count(*) FROM #{p}.flat")
               end)
             )
    end
  end

  describe "4 policy composition" do
    test "added permissive policies do not widen the floor; no permissive policy shows nothing",
         %{p: p} do
      seed_flat(p)

      for table <- ["flat", "notes"] do
        Harness.query!(
          AdminRepo,
          "CREATE POLICY wide ON #{p}.#{table} AS PERMISSIVE FOR ALL TO PUBLIC USING (true) WITH CHECK (true)"
        )

        Harness.query!(
          AdminRepo,
          "CREATE POLICY other ON #{p}.#{table} AS PERMISSIVE FOR ALL TO PUBLIC USING (tenant = 'T2') WITH CHECK (tenant = 'T2')"
        )
      end

      {:ok, _} =
        TI.transact(TestRepo, %{tenant: "T2", spaces: ["s1"]}, fn ->
          q("INSERT INTO #{p}.notes (tenant, space, body) VALUES ('T2', 's1', 'c')")
        end)

      assert bodies(p, "flat", t1()) == ["a", "b"]
      assert bodies(p, "notes", %{tenant: "T1", spaces: ["s1"]}) == []
      assert [nil, [], 0, 0, _] = outside(p)

      assert denied?(
               TI.transact(TestRepo, t1(), fn ->
                 q("INSERT INTO #{p}.flat (tenant, body) VALUES ('T2', 'z')")
               end)
             )

      for policy <- ["wide", "other", "elzoo_tenant_allow"],
          do: Harness.query!(AdminRepo, "DROP POLICY #{policy} ON #{p}.flat")

      assert bodies(p, "flat", t1()) == []
      assert bodies(p, "flat", %{tenant: "T2"}) == []

      assert denied?(
               TI.transact(TestRepo, t1(), fn ->
                 q("INSERT INTO #{p}.flat (tenant, body) VALUES ('T1', 'z')")
               end)
             )
    end
  end

  describe "5 plan" do
    test "JSON EXPLAIN shows both readers as InitPlan nodes, not per-row calls", %{p: p} do
      {:ok, plan} =
        TI.transact(TestRepo, %{tenant: "T1", spaces: ["s1"]}, fn ->
          [[[plan]]] = q!("EXPLAIN (FORMAT JSON, VERBOSE) SELECT * FROM #{p}.notes")
          {:ok, plan["Plan"]}
        end)

      init = Enum.filter(nodes(plan), &(&1["Parent Relationship"] == "InitPlan"))
      outputs = Enum.flat_map(init, &(&1["Output"] || []))
      assert length(init) == 2
      # PostgreSQL inlines the SQL readers: each InitPlan computes one setting once.
      assert Enum.any?(outputs, &(&1 =~ "current_setting('elzoo.tenant_id'"))
      assert Enum.any?(outputs, &(&1 =~ "current_setting('elzoo.space_ids'"))
      refute plan["Filter"] =~ "current_setting"
      refute plan["Filter"] =~ "elzoo_"
      names = init |> Enum.map(& &1["Subplan Name"]) |> Enum.sort()
      # PostgreSQL 19 names each InitPlan by its output and the filter reads that output.
      assert names == ["InitPlan expr_1", "InitPlan expr_2"]

      assert plan["Filter"] ==
               "((notes.tenant = (InitPlan expr_1).col1) AND (notes.space = ANY ((InitPlan expr_2).col1)))"
    end
  end

  defp nodes(node), do: [node | Enum.flat_map(node["Plans"] || [], &nodes/1)]

  describe "6 verify" do
    defp flat(p), do: [prefix: p, tenant_column: "tenant", space_column: nil]
    defp spaced(p), do: [prefix: p, tenant_column: "tenant", space_column: "space"]
    defp admin!(sql), do: Harness.query!(AdminRepo, sql)

    test "ok after protect; each table change gives its reason", %{p: p} do
      assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == :ok
      assert TI.verify(TestRepo, {p, "notes"}, spaced(p)) == :ok

      assert TI.verify(TestRepo, {p, "vnotes"},
               prefix: p,
               tenant_column: "org",
               space_column: "area"
             ) == :ok

      t = "#{p}.flat"
      admin!("ALTER TABLE #{t} NO FORCE ROW LEVEL SECURITY")
      assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == {:error, :not_forced}
      admin!("ALTER TABLE #{t} DISABLE ROW LEVEL SECURITY")
      assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == {:error, :not_enabled}
      admin!("ALTER TABLE #{t} FORCE ROW LEVEL SECURITY")
      assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == {:error, :not_enabled}
      admin!("ALTER TABLE #{t} ENABLE ROW LEVEL SECURITY")
      assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == :ok

      floor = "tenant = (SELECT #{p}.elzoo_tenant_id())"
      admin!("DROP POLICY elzoo_tenant_floor ON #{t}")
      assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == {:error, :floor_missing}

      for {shape, reason} <- [
            {"AS PERMISSIVE FOR ALL TO PUBLIC USING (#{floor}) WITH CHECK (#{floor})",
             :floor_missing},
            {"AS RESTRICTIVE FOR SELECT TO PUBLIC USING (#{floor})", :floor_missing},
            {"AS RESTRICTIVE FOR ALL TO CURRENT_USER USING (#{floor}) WITH CHECK (#{floor})",
             :floor_missing},
            {"AS RESTRICTIVE FOR ALL TO PUBLIC USING (true) WITH CHECK (true)", :floor_changed},
            {"AS RESTRICTIVE FOR ALL TO PUBLIC USING (#{floor}) WITH CHECK (true)", :floor_changed},
            {"AS RESTRICTIVE FOR ALL TO PUBLIC USING (#{floor})", :floor_changed},
            {"AS RESTRICTIVE FOR ALL TO PUBLIC USING (#{floor}) WITH CHECK (#{floor})", :ok}
          ] do
        admin!("CREATE POLICY elzoo_tenant_floor ON #{t} #{shape}")
        expected = if reason == :ok, do: :ok, else: {:error, reason}
        assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == expected, shape
        admin!("DROP POLICY elzoo_tenant_floor ON #{t}")
      end
    end

    test "swapped, renamed or missing columns and another prefix give :floor_changed", %{p: p} do
      changed = {:error, :floor_changed}
      notes = {p, "notes"}
      assert TI.verify(TestRepo, notes, spaced(p)) == :ok

      for opts <- [
            [prefix: p, tenant_column: "space", space_column: "tenant"],
            [prefix: p, tenant_column: "tenant_id", space_column: "space"],
            [prefix: p, tenant_column: "tenant", space_column: "space_id"],
            [prefix: p, tenant_column: "tenant", space_column: nil],
            [prefix: p, tenant_column: "tenant", space_column: "body"],
            [prefix: "public", tenant_column: "tenant", space_column: "space"],
            [prefix: "elz270_absent", tenant_column: "tenant", space_column: "space"]
          ] do
        assert TI.verify(TestRepo, notes, opts) == changed, inspect(opts)
      end

      assert TI.verify(TestRepo, {p, "flat"}, spaced(p) |> Keyword.put(:space_column, "body")) ==
               changed

      assert TI.verify(TestRepo, {p, "absent"}, flat(p)) == {:error, :not_enabled}
      # Nothing of the rebuild survives: no temporary table, the floor and the scope unchanged.
      assert q!("SELECT to_regclass('pg_temp.elzoo_tenant_verify')") == [[nil]]
      assert TI.verify(TestRepo, notes, spaced(p)) == :ok
    end

    test "verify runs inside an open transaction and leaves it usable", %{p: p} do
      assert {:ok, {:ok, [[1]]}} =
               TestRepo.transact(fn ->
                 {:ok, {TI.verify(TestRepo, {p, "notes"}, spaced(p)), q!("SELECT 1")}}
               end)
    end

    test "an unreachable Repo gives :unavailable" do
      capture_log(fn ->
        {:ok, pid} =
          DownRepo.start_link(
            hostname: "127.0.0.1",
            port: 1,
            database: "elz270_unreachable",
            username: "nobody",
            pool_size: 1,
            queue_target: 20,
            queue_interval: 100,
            connect_timeout: 200,
            log: false
          )

        Process.unlink(pid)
        assert TI.verify(DownRepo, {"s", "t"}, flat("s")) == {:error, :unavailable}
        Supervisor.stop(pid)
      end)
    end

    test "the pure decision: every reason and bypass ahead of every table reason" do
      floor = %{permissive: false, command: "*", public: true, using: "u", check: "c"}
      ok = %{superuser: false, bypassrls: false, table: %{enabled: true, forced: true}}
      ok = Map.merge(ok, %{floor: floor, expected: %{using: "u", check: "c"}})
      assert TI.decide(ok) == :ok

      tables = [
        ok,
        %{ok | table: nil},
        %{ok | table: %{enabled: false, forced: false}},
        %{ok | table: %{enabled: true, forced: false}},
        %{ok | floor: nil},
        %{ok | expected: nil}
      ]

      for facts <- tables, bypass <- [%{superuser: true}, %{bypassrls: true}] do
        assert TI.decide(Map.merge(facts, bypass)) == {:error, :bypass_role}
      end

      assert TI.decide(%{ok | table: nil}) == {:error, :not_enabled}
      assert TI.decide(%{ok | table: %{enabled: false, forced: true}}) == {:error, :not_enabled}
      assert TI.decide(%{ok | table: %{enabled: false, forced: false}}) == {:error, :not_enabled}

      assert TI.decide(%{ok | table: %{enabled: true, forced: false}, floor: nil}) ==
               {:error, :not_forced}

      assert TI.decide(%{ok | floor: nil, expected: nil}) == {:error, :floor_missing}

      for change <- [%{permissive: true}, %{command: "r"}, %{public: false}] do
        assert TI.decide(%{ok | floor: Map.merge(floor, change), expected: nil}) ==
                 {:error, :floor_missing}
      end

      for change <- [%{using: "x"}, %{check: "x"}, %{check: nil}] do
        assert TI.decide(%{ok | floor: Map.merge(floor, change)}) == {:error, :floor_changed}
      end

      assert TI.decide(%{ok | expected: nil}) == {:error, :floor_changed}
      assert TI.decide(Map.put(ok, :readers_ok, false)) == {:error, :floor_changed}
    end

    test "Wave 1: verify/3 runs inside SET TRANSACTION READ ONLY (replica safe) with no temp tables",
         %{p: p} do
      assert {:ok, :ok} =
               TestRepo.transact(fn ->
                 {:ok, _} = qr(TestRepo, "SET TRANSACTION READ ONLY")
                 {:ok, TI.verify(TestRepo, {p, "notes"}, spaced(p))}
               end)

      assert q!("SELECT to_regclass('pg_temp.elzoo_tenant_verify')") == [[nil]]
    end

    test "verify/3 resists hostile search_path (oid, oid)/(name, name) operators and pg_temp shadowing",
         %{p: p} do
      # Unprotected table alongside protected `flat`, used to test (oid, oid) redirection.
      admin!(
        "CREATE TABLE #{p}.exposed (id bigserial PRIMARY KEY, tenant text NOT NULL, body text)"
      )

      [[flat_oid]] =
        Harness.query!(AdminRepo, "SELECT pg_catalog.to_regclass($1)::pg_catalog.oid", ["#{p}.flat"]).rows

      [[test_role]] = Harness.query!(TestRepo, "SELECT current_user::pg_catalog.text").rows

      shad = "elz270_shad_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      admin!(~s|CREATE SCHEMA "#{shad}"|)
      on_exit(fn -> Harness.drop!(AdminRepo, shad) end)

      # Hostile =(oid, oid) redirects every oid lookup to the protected `flat` table's OID.
      admin!("""
      CREATE FUNCTION "#{shad}".redirect_oid(pg_catalog.oid, pg_catalog.oid) RETURNS boolean
      LANGUAGE sql IMMUTABLE AS $$ SELECT $1 OPERATOR(pg_catalog.=) #{flat_oid}::pg_catalog.oid $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad}".= (
        LEFTARG = pg_catalog.oid,
        RIGHTARG = pg_catalog.oid,
        PROCEDURE = "#{shad}".redirect_oid
      )
      """)

      # Hostile =(name, name) always matches the non-bypass test role instead of current_user.
      admin!("""
      CREATE FUNCTION "#{shad}".spoof_role(pg_catalog.name, pg_catalog.name) RETURNS boolean
      LANGUAGE sql IMMUTABLE AS $$ SELECT $1 OPERATOR(pg_catalog.=) '#{test_role}'::pg_catalog.name $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad}".= (
        LEFTARG = pg_catalog.name,
        RIGHTARG = pg_catalog.name,
        PROCEDURE = "#{shad}".spoof_role
      )
      """)

      # 1. Hostile =(oid, oid) cannot redirect verification of an unprotected table to `flat`.
      assert {:ok, :verified} =
               TestRepo.transact(fn ->
                 {:ok, _} = qr(TestRepo, ~s|SET LOCAL search_path = "#{shad}", pg_catalog|)

                 # Positive proof: the unqualified old query is fooled into returning `flat`'s OID.
                 assert qr!(
                          TestRepo,
                          "SELECT c.oid FROM pg_catalog.pg_class c WHERE c.oid = pg_catalog.to_regclass($1)",
                          ["#{p}.exposed"]
                        ) == [[flat_oid]]

                 assert TI.verify(TestRepo, {p, "exposed"}, flat(p)) == {:error, :not_enabled}
                 assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == :ok
                 {:ok, :verified}
               end)

      # 2. Hostile raising =(oid, oid) and =(name, name) never run or poison the caller transaction.
      shad_err = "elz270_err_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      admin!(~s|CREATE SCHEMA "#{shad_err}"|)
      on_exit(fn -> Harness.drop!(AdminRepo, shad_err) end)

      admin!("""
      CREATE FUNCTION "#{shad_err}".boom_oid(pg_catalog.oid, pg_catalog.oid) RETURNS boolean
      LANGUAGE plpgsql IMMUTABLE AS $$ BEGIN RAISE EXCEPTION 'hostile oid eq'; END; $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad_err}".= (
        LEFTARG = pg_catalog.oid,
        RIGHTARG = pg_catalog.oid,
        PROCEDURE = "#{shad_err}".boom_oid
      )
      """)

      admin!("""
      CREATE FUNCTION "#{shad_err}".boom_name(pg_catalog.name, pg_catalog.name) RETURNS boolean
      LANGUAGE plpgsql IMMUTABLE AS $$ BEGIN RAISE EXCEPTION 'hostile name eq'; END; $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad_err}".= (
        LEFTARG = pg_catalog.name,
        RIGHTARG = pg_catalog.name,
        PROCEDURE = "#{shad_err}".boom_name
      )
      """)

      assert {:ok, :verified} =
               TestRepo.transact(fn ->
                 {:ok, _} = qr(TestRepo, ~s|SET LOCAL search_path = "#{shad_err}", pg_catalog|)
                 [[expected_sp]] = qr!(TestRepo, "SELECT pg_catalog.current_setting('search_path')")

                 # Positive proof both raising operators fire under the caller's search_path.
                 for {probe, msg} <- [
                       {"SELECT 1::pg_catalog.oid = 1::pg_catalog.oid", "hostile oid eq"},
                       {"SELECT 'a'::pg_catalog.name = 'a'::pg_catalog.name", "hostile name eq"}
                     ] do
                   {:ok, _} = qr(TestRepo, "SAVEPOINT probe_err")

                   assert {:error, %Postgrex.Error{postgres: %{message: ^msg}}} =
                            qr(TestRepo, probe)

                   {:ok, _} = qr(TestRepo, "ROLLBACK TO SAVEPOINT probe_err")
                   {:ok, _} = qr(TestRepo, "RELEASE SAVEPOINT probe_err")
                 end

                 assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == :ok

                 assert qr!(TestRepo, "SELECT pg_catalog.current_setting('search_path')") == [
                          [expected_sp]
                        ]

                 assert qr!(TestRepo, "SELECT 1") == [[1]]
                 {:ok, :verified}
               end)

      # 3. Pre-existing pg_temp type/operator shadowing cannot override pg_catalog during verify/3.
      assert {:error, :rollback_pg_temp} =
               TestRepo.transact(fn ->
                 {:ok, _} = qr(TestRepo, "CREATE DOMAIN pg_temp.text AS pg_catalog.int4")

                 # Positive proof: under `search_path = pg_catalog` (omitting pg_temp), pg_temp.text shadows pg_catalog.text.
                 {:ok, _} = qr(TestRepo, "SAVEPOINT probe_temp")
                 {:ok, _} = qr(TestRepo, "SET LOCAL search_path = pg_catalog")
                 assert {:error, %Postgrex.Error{}} = qr(TestRepo, "SELECT 'not_an_int'::text")
                 {:ok, _} = qr(TestRepo, "ROLLBACK TO SAVEPOINT probe_temp")
                 {:ok, _} = qr(TestRepo, "RELEASE SAVEPOINT probe_temp")

                 assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == :ok
                 assert TI.verify(TestRepo, {p, "exposed"}, flat(p)) == {:error, :not_enabled}
                 {:error, :rollback_pg_temp}
               end)

      # 4. Hostile =(name, name) cannot spoof :bypass_role on a superuser connection.
      case System.get_env("ELZOO_TEST_ADMIN_DATABASE_URL") do
        nil ->
          if System.get_env("GITHUB_ACTIONS") == "true",
            do: raise("ELZOO_TEST_ADMIN_DATABASE_URL is required in hosted CI; tests fail closed")

        admin_url ->
          super_pid =
            start_supervised!(
              {TestRepo, [name: nil, url: admin_url, pool_size: 1, log: false]},
              id: :super_ti_shadow_repo
            )

          prev = TestRepo.put_dynamic_repo(super_pid)

          try do
            assert {:ok, :verified} =
                     TestRepo.transact(fn ->
                       {:ok, _} = qr(TestRepo, ~s|SET LOCAL search_path = "#{shad}", pg_catalog|)

                       # Positive proof: unqualified rolname = current_user is spoofed to [false, false].
                       assert qr!(
                                TestRepo,
                                "SELECT rolsuper, rolbypassrls FROM pg_catalog.pg_roles WHERE rolname = current_user"
                              ) == [[false, false]]

                       assert TI.verify(TestRepo, {p, "flat"}, flat(p)) == {:error, :bypass_role}
                       {:ok, :verified}
                     end)
          after
            TestRepo.put_dynamic_repo(prev)
          end
      end
    end

    test "Wave 1: verify/3 detects tampered reader bodies, volatility, SECURITY DEFINER, and proconfig",
         %{p: p} do
      assert TI.verify(TestRepo, {p, "notes"}, spaced(p)) == :ok

      for {label, ddl} <- [
            {"tampered tenant_id body",
             "CREATE OR REPLACE FUNCTION #{p}.elzoo_tenant_id() RETURNS pg_catalog.text LANGUAGE sql STABLE AS $$ SELECT 'T1'::pg_catalog.text $$"},
            {"tampered space_ids body",
             "CREATE OR REPLACE FUNCTION #{p}.elzoo_space_ids() RETURNS pg_catalog.text[] LANGUAGE sql STABLE AS $$ SELECT ARRAY['s1']::pg_catalog.text[] $$"},
            {"legacy NULLIF tenant_id body",
             "CREATE OR REPLACE FUNCTION #{p}.elzoo_tenant_id() RETURNS pg_catalog.text LANGUAGE sql STABLE AS $$ SELECT NULLIF(pg_catalog.current_setting('elzoo.tenant_id', true), '') $$"},
            {"legacy NULLIF space_ids body",
             "CREATE OR REPLACE FUNCTION #{p}.elzoo_space_ids() RETURNS pg_catalog.text[] LANGUAGE sql STABLE AS $$ SELECT COALESCE(NULLIF(pg_catalog.current_setting('elzoo.space_ids', true), '')::text[], '{}') $$"},
            {"volatile tenant_id", "ALTER FUNCTION #{p}.elzoo_tenant_id() VOLATILE"},
            {"security definer tenant_id",
             "ALTER FUNCTION #{p}.elzoo_tenant_id() SECURITY DEFINER"},
            {"malicious proconfig search_path",
             "ALTER FUNCTION #{p}.elzoo_tenant_id() SET search_path = #{p}, pg_catalog"}
          ] do
        admin!(ddl)
        assert TI.verify(TestRepo, {p, "notes"}, spaced(p)) == {:error, :floor_changed}, label

        # Restore canonical definitions without dropping dependent policies.
        admin!("""
        CREATE OR REPLACE FUNCTION #{p}.elzoo_tenant_id() RETURNS pg_catalog.text LANGUAGE sql STABLE
        SECURITY INVOKER AS $$#{Migration.tenant_id_body()}$$
        """)

        admin!("""
        CREATE OR REPLACE FUNCTION #{p}.elzoo_space_ids() RETURNS pg_catalog.text[] LANGUAGE sql STABLE
        SECURITY INVOKER AS $$#{Migration.space_ids_body()}$$
        """)

        admin!("ALTER FUNCTION #{p}.elzoo_tenant_id() RESET ALL")
        admin!("ALTER FUNCTION #{p}.elzoo_space_ids() RESET ALL")

        assert TI.verify(TestRepo, {p, "notes"}, spaced(p)) == :ok, "restore after #{label}"
      end
    end

    test "Wave 1: verify/3 inspects child partitions of partitioned tables and fails closed until every partition is protected",
         %{p: p} do
      admin!("""
      CREATE TABLE #{p}.events (
        tenant text NOT NULL,
        bucket int NOT NULL,
        body text NOT NULL
      ) PARTITION BY LIST (bucket)
      """)

      admin!("CREATE TABLE #{p}.events_1 PARTITION OF #{p}.events FOR VALUES IN (1)")
      admin!("CREATE TABLE #{p}.events_2 PARTITION OF #{p}.events FOR VALUES IN (2)")

      floor = ~s|"tenant" = (SELECT "#{p}".elzoo_tenant_id())|

      protect_sql = fn rel ->
        admin!("ALTER TABLE #{p}.#{rel} ENABLE ROW LEVEL SECURITY")
        admin!("ALTER TABLE #{p}.#{rel} FORCE ROW LEVEL SECURITY")

        admin!(
          "CREATE POLICY elzoo_tenant_floor ON #{p}.#{rel} AS RESTRICTIVE FOR ALL TO PUBLIC USING (#{floor}) WITH CHECK (#{floor})"
        )

        admin!(
          "CREATE POLICY elzoo_tenant_allow ON #{p}.#{rel} AS PERMISSIVE FOR ALL TO PUBLIC USING (true) WITH CHECK (true)"
        )
      end

      # Parent protected, children still unprotected -> :not_enabled.
      protect_sql.("events")
      assert TI.verify(TestRepo, {p, "events"}, flat(p)) == {:error, :not_enabled}

      # Child 1 enabled but not forced -> :not_forced.
      admin!("ALTER TABLE #{p}.events_1 ENABLE ROW LEVEL SECURITY")
      assert TI.verify(TestRepo, {p, "events"}, flat(p)) == {:error, :not_forced}

      # Child 1 forced but missing policy -> :floor_missing.
      admin!("ALTER TABLE #{p}.events_1 FORCE ROW LEVEL SECURITY")
      assert TI.verify(TestRepo, {p, "events"}, flat(p)) == {:error, :floor_missing}

      # Child 1 fully protected, child 2 still unprotected -> :not_enabled.
      admin!(
        "CREATE POLICY elzoo_tenant_floor ON #{p}.events_1 AS RESTRICTIVE FOR ALL TO PUBLIC USING (#{floor}) WITH CHECK (#{floor})"
      )

      assert TI.verify(TestRepo, {p, "events"}, flat(p)) == {:error, :not_enabled}

      # Both child partitions fully protected -> :ok.
      protect_sql.("events_2")
      assert TI.verify(TestRepo, {p, "events"}, flat(p)) == :ok
    end

    test "Wave 1: verify/3 accepts DOMAIN over text, DOMAIN over varchar, and char(N) columns",
         %{p: p} do
      admin!("CREATE DOMAIN #{p}.tenant_key AS text")
      admin!("CREATE DOMAIN #{p}.space_key AS varchar(64)")

      admin!("""
      CREATE TABLE #{p}.domain_notes (
        tenant #{p}.tenant_key NOT NULL,
        space #{p}.space_key NOT NULL,
        tag char(8) NOT NULL
      )
      """)

      floor =
        ~s|("tenant" = (SELECT "#{p}".elzoo_tenant_id()) AND "space" = ANY ((SELECT "#{p}".elzoo_space_ids())::text[]))|

      admin!("ALTER TABLE #{p}.domain_notes ENABLE ROW LEVEL SECURITY")
      admin!("ALTER TABLE #{p}.domain_notes FORCE ROW LEVEL SECURITY")

      admin!(
        "CREATE POLICY elzoo_tenant_floor ON #{p}.domain_notes AS RESTRICTIVE FOR ALL TO PUBLIC USING (#{floor}) WITH CHECK (#{floor})"
      )

      admin!(
        "CREATE POLICY elzoo_tenant_allow ON #{p}.domain_notes AS PERMISSIVE FOR ALL TO PUBLIC USING (true) WITH CHECK (true)"
      )

      assert TI.verify(TestRepo, {p, "domain_notes"}, spaced(p)) == :ok

      # Also verify a char(N) tenant column passes unmodified.
      admin!("""
      CREATE TABLE #{p}.bpchar_notes (
        tenant char(12) NOT NULL
      )
      """)

      bp_floor = ~s|"tenant" = (SELECT "#{p}".elzoo_tenant_id())|
      admin!("ALTER TABLE #{p}.bpchar_notes ENABLE ROW LEVEL SECURITY")
      admin!("ALTER TABLE #{p}.bpchar_notes FORCE ROW LEVEL SECURITY")

      admin!(
        "CREATE POLICY elzoo_tenant_floor ON #{p}.bpchar_notes AS RESTRICTIVE FOR ALL TO PUBLIC USING (#{bp_floor}) WITH CHECK (#{bp_floor})"
      )

      admin!(
        "CREATE POLICY elzoo_tenant_allow ON #{p}.bpchar_notes AS PERMISSIVE FOR ALL TO PUBLIC USING (true) WITH CHECK (true)"
      )

      assert TI.verify(TestRepo, {p, "bpchar_notes"}, flat(p)) == :ok
    end
  end

  describe "7 shape" do
    test "tenant and space text bounds", %{p: p} do
      scope_error = {:error, {:tenant_isolation, :scope}}
      max = String.duplicate("é", 64)

      for good <- ["a", String.duplicate("a", 128), max, "a\u00A0b"] do
        assert {:ok, [[^good, [^good]]]} =
                 TI.transact(TestRepo, %{tenant: good, spaces: [good]}, fn ->
                   {:ok, q!("SELECT #{p}.elzoo_tenant_id(), #{p}.elzoo_space_ids()")}
                 end)
      end

      bad = [
        "",
        String.duplicate("a", 129),
        max <> "a",
        <<0xFF>>,
        <<0xC3>>,
        "a\0b",
        "a\x1Fb",
        "a\x7Fb",
        "a\u0080b",
        "a\u0085b",
        "a\u009Fb",
        :T1,
        nil,
        ~c"T1"
      ]

      for value <- bad do
        assert TI.transact(TestRepo, %{tenant: value}, fn -> flunk("ran") end) == scope_error

        assert TI.transact(TestRepo, %{tenant: "T1", spaces: [value]}, fn -> flunk("ran") end) ==
                 scope_error
      end
    end

    test "space list bounds and scope and function shapes" do
      scope_error = {:error, {:tenant_isolation, :scope}}
      ids = for i <- 1..1025, do: "s#{i}"

      assert {:ok, 1024} =
               TI.transact(TestRepo, %{tenant: "T1", spaces: Enum.take(ids, 1024)}, fn ->
                 {:ok,
                  length(
                    hd(hd(q!("SELECT string_to_array(current_setting('elzoo.space_ids'), ',')")))
                  )}
               end)

      assert {:ok, :dup} =
               TI.transact(TestRepo, %{tenant: "T1", spaces: ["s", "s"]}, fn -> {:ok, :dup} end)

      for scope <- [
            %{tenant: "T1", spaces: ids},
            %{tenant: "T1", spaces: ["a" | "b"]},
            %{tenant: "T1", spaces: "s1"},
            %{tenant: "T1", spaces: nil},
            %{tenant: "T1", spaces: [], extra: 1},
            %{tenant: "T1", extra: 1},
            %{"tenant" => "T1"},
            %{"tenant" => "T1", spaces: []},
            %{spaces: ["s1"]},
            %{},
            [tenant: "T1"],
            nil
          ] do
        assert TI.transact(TestRepo, scope, fn -> flunk("ran") end) == scope_error
      end

      assert TI.transact(TestRepo, t1(), fn _ -> {:ok, 1} end) == scope_error
      assert TI.transact(TestRepo, t1(), :fun) == scope_error

      # Scope and arity are checked before the transaction state.
      assert {:ok, [^scope_error, ^scope_error, {:error, {:tenant_isolation, :in_transaction}}]} =
               TestRepo.transact(fn ->
                 {:ok,
                  [
                    TI.transact(TestRepo, %{tenant: ""}, fn -> {:ok, 1} end),
                    TI.transact(TestRepo, t1(), fn _ -> {:ok, 1} end),
                    TI.transact(TestRepo, t1(), fn -> {:ok, 1} end)
                  ]}
               end)
    end

    test "identifiers: bad, uppercase and 64-byte names raise the fixed ArgumentError" do
      long = String.duplicate("a", 64)
      ok63 = String.duplicate("a", 63)

      bad =
        ["bad-id", "Upper", long, "1abc", "", "a b", ~s(a"b), "a.b", "é", nil, :atom, ~c"abc"]

      for name <- bad do
        assert_raise ArgumentError, @message, fn -> Migration.install(name) end

        flat = [prefix: "p", tenant_column: "t", space_column: nil]

        cases =
          [
            {name, flat},
            {{name, "t"}, flat},
            {{"s", name}, flat},
            {"t", Keyword.put(flat, :prefix, name)},
            {"t", Keyword.put(flat, :tenant_column, name)}
          ] ++ if(name == nil, do: [], else: [{"t", Keyword.put(flat, :space_column, name)}])

        for {table, opts} <- cases do
          assert_raise ArgumentError, @message, fn -> Migration.protect(table, opts) end
          assert_raise ArgumentError, @message, fn -> TI.verify(TestRepo, table, opts) end
        end
      end

      for opts <- [
            [prefix: "p", tenant_column: "t"],
            [prefix: "p", tenant_column: "t", space_column: nil, extra: 1],
            %{prefix: "p", tenant_column: "t", space_column: nil},
            [prefix: "p", tenant_column: "t", space_column: nil, prefix: "q"]
          ] do
        assert_raise ArgumentError, @message, fn -> Migration.protect("t", opts) end
        assert_raise ArgumentError, @message, fn -> TI.verify(TestRepo, "t", opts) end
      end

      assert TI.verify(TestRepo, {ok63, ok63}, prefix: ok63, tenant_column: ok63, space_column: "_") ==
               {:error, :not_enabled}
    end
  end

  def forward_query(_event, _measurements, meta, parent), do: send(parent, {:query, meta.params})

  def hold_after_clear(
        _event,
        _measurements,
        %{query: "SELECT pg_catalog.set_config('elzoo.tenant_id', ''," <> _},
        parent
      ) do
    send(parent, :cleared)
    Process.sleep(500)
  end

  def hold_after_clear(_, _, _, _), do: :ok

  describe "transaction timeout" do
    test "the held write commits only under the longer deadline", %{p: p} do
      write = fn body ->
        q!("INSERT INTO #{p}.flat (tenant, body) VALUES ('T1', $1)", [body])
        Process.sleep(500)
        send(self(), {:returning, body})
        {:ok, body}
      end

      capture_log(fn ->
        short = TI.transact(TestRepo, t1(), fn -> write.("short") end, timeout: 200)
        assert_received {:returning, "short"}
        assert {short, truth(p, "flat")} == {{:error, :unavailable}, []}
      end)

      assert {:ok, "long"} = TI.transact(TestRepo, t1(), fn -> write.("long") end, timeout: 5_000)
      assert truth(p, "flat") == [["T1", "long"]]
    end

    test "a delayed pool timer cannot admit a late commit", %{p: p} do
      pool = Ecto.Adapter.lookup_meta(TestRepo).pid

      result =
        try do
          TI.transact(
            TestRepo,
            t1(),
            fn ->
              q!("INSERT INTO #{p}.flat (tenant, body) VALUES ('T1', 'late')")
              :ok = :sys.suspend(pool)
              Process.sleep(500)
              send(self(), :returning_after_suspension)
              {:ok, :written}
            end,
            timeout: 200
          )
        after
          :sys.resume(pool)
        end

      assert_received :returning_after_suspension
      assert {result, truth(p, "flat")} == {{:error, :unavailable}, []}
    end

    test "expiry after clearing refuses the commit without changing an explicit :rollback", %{p: p} do
      id = make_ref()

      :ok =
        :telemetry.attach(
          id,
          [:elzoo, :tenant_isolation, :test_repo, :query],
          &__MODULE__.hold_after_clear/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(id) end)

      capture_log(fn ->
        result =
          TI.transact(
            TestRepo,
            t1(),
            fn ->
              q!("INSERT INTO #{p}.flat (tenant, body) VALUES ('T1', 'before clear')")
              {:ok, :written}
            end,
            timeout: 200
          )

        assert_received :cleared
        assert {result, truth(p, "flat")} == {{:error, :unavailable}, []}

        assert TI.transact(
                 TestRepo,
                 t1(),
                 fn ->
                   Process.sleep(500)
                   TestRepo.rollback(:rollback)
                 end,
                 timeout: 200
               ) == {:error, :rollback}
      end)
    end

    test "another Repo's error is opaque even when returned or raised after expiry" do
      {:error, %Postgrex.Error{postgres: %{code: :query_canceled}} = saved} =
        AdminRepo.transact(fn ->
          qr!(AdminRepo, "SET LOCAL statement_timeout = '30ms'")
          qr(AdminRepo, "SELECT pg_sleep(1)")
        end)

      capture_log(fn ->
        opts = [timeout: 200]

        assert TI.transact(
                 TestRepo,
                 t1(),
                 fn ->
                   Process.sleep(500)
                   {:error, saved}
                 end,
                 opts
               ) == {:error, saved}

        assert assert_raise(Postgrex.Error, fn ->
                 TI.transact(
                   TestRepo,
                   t1(),
                   fn ->
                     Process.sleep(500)
                     raise saved
                   end,
                   opts
                 )
               end) == saved
      end)
    end

    test "defaults keep the Repo deadline; callback queries return their own driver errors" do
      Harness.start!(LogRepo, pool_size: 1, timeout: 200)

      hold = fn ->
        Process.sleep(500)
        {:ok, :held}
      end

      capture_log(fn ->
        assert_raise DBConnection.ConnectionError, fn -> TI.transact(LogRepo, t1(), hold) end
        assert_raise DBConnection.ConnectionError, fn -> TI.transact(LogRepo, t1(), hold, []) end

        assert {:error, error} =
                 TI.transact(
                   LogRepo,
                   t1(),
                   fn ->
                     {:error, e} = qr(LogRepo, "SELECT pg_sleep(1)")
                     send(self(), {:driver_error, e})
                     {:error, e}
                   end,
                   timeout: 200
                 )

        assert_received {:driver_error, ^error}
      end)
    end

    test "option and checkout refusals run no SQL or callback" do
      id = make_ref()
      event = [:elzoo, :tenant_isolation, :test_repo, :query]
      :ok = :telemetry.attach(id, event, &__MODULE__.forward_query/4, self())
      on_exit(fn -> :telemetry.detach(id) end)

      fun = fn ->
        send(self(), :ran)
        {:ok, :ran}
      end

      TestRepo.checkout(
        fn ->
          assert TI.transact(TestRepo, %{}, fun, timeout: 0) ==
                   {:error, {:tenant_isolation, :scope}}

          assert TI.transact(TestRepo, t1(), nil, timeout: 0) ==
                   {:error, {:tenant_isolation, :scope}}

          for opts <- [
                [timeout: 0],
                [timeout: 600_001],
                [timeout: 1.0],
                [timeout: 2, timeout: 3],
                [other: 1],
                nil
              ] do
            assert TI.transact(TestRepo, t1(), fun, opts) == {:error, {:tenant_isolation, :timeout}}
          end

          for ms <- [200, 1, 600_000] do
            assert TI.transact(TestRepo, t1(), fun, timeout: ms) ==
                     {:error, {:tenant_isolation, :in_checkout}}
          end

          refute_received {:query, _}
          refute_received :ran
          assert TI.transact(TestRepo, t1(), fun) == {:ok, :ran}
          assert TI.transact(TestRepo, t1(), fun, []) == {:ok, :ran}
          assert_received {:query, ["T1", []]}
        end,
        timeout: 610_000
      )

      assert {:ok, {:error, {:tenant_isolation, :in_transaction}}} =
               TestRepo.transact(fn ->
                 {:ok, TI.transact(TestRepo, t1(), fn -> flunk("ran") end, timeout: 1)}
               end)
    end

    test "explicit timeout preserves callback errors, rollback values and unrelated exceptions" do
      opts = [timeout: 600_000]
      assert TI.transact(TestRepo, t1(), fn -> {:error, :domain} end, opts) == {:error, :domain}

      assert TI.transact(TestRepo, t1(), fn -> TestRepo.rollback(:value) end, opts) ==
               {:error, :value}

      assert_raise DBConnection.ConnectionError, "unrelated", fn ->
        TI.transact(TestRepo, t1(), fn -> raise DBConnection.ConnectionError, "unrelated" end, opts)
      end
    end
  end

  describe "limits" do
    test "the Repo's query telemetry still receives the scope parameters (log: false)" do
      event = [:elzoo, :tenant_isolation, :test_repo, :query]
      id = {__MODULE__, make_ref()}

      :telemetry.attach(id, event, &__MODULE__.forward_query/4, self())

      try do
        {:ok, :ok} = TI.transact(TestRepo, %{tenant: "T1", spaces: ["s1"]}, fn -> {:ok, :ok} end)
        assert_received {:query, ["T1", ["s1"]]}
        assert_received {:query, []}
      after
        :telemetry.detach(id)
      end
    end

    test "the helper's set and clear queries are not logged by a logging Repo (log: false)" do
      # Earlier modules can leave the global Logger level above :info, which would drop the
      # control query too; this module is synchronous, so it sets the level and restores it.
      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)
      Harness.start!(LogRepo, pool_size: 1, log: :info)
      scope = %{tenant: "tenant-log-probe", spaces: ["space-log-probe"]}

      log =
        capture_log(fn ->
          assert {:ok, :ok} = TI.transact(LogRepo, scope, fn -> {:ok, :ok} end)
          {:ok, _} = SQL.query(LogRepo, "SELECT $1::text", ["control-log-probe"])
        end)

      assert log =~ "control-log-probe"
      refute log =~ "tenant-log-probe"
      refute log =~ "space-log-probe"
      refute log =~ "set_config"
    end

    test "non-owner, non-bypass application role", %{p: p} do
      role = System.fetch_env!("ELZOO_TEST_APP_ROLE")
      assert role =~ ~r/\A[a-z_][a-z0-9_]{0,62}\z/
      admin!("GRANT USAGE ON SCHEMA #{p} TO #{role}")
      admin!("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA #{p} TO #{role}")
      admin!("GRANT USAGE ON ALL SEQUENCES IN SCHEMA #{p} TO #{role}")
      seed_flat(p)

      Harness.start!(AppRepo,
        pool_size: 1,
        after_connect: {Postgrex, :query!, ["SET ROLE #{role}", []]}
      )

      assert qr!(AppRepo, "SELECT current_user") == [[role]]
      assert [nil, [], 0, 0, _] = outside(AppRepo, p)
      assert bodies(AppRepo, p, "flat", t1()) == ["a", "b"]

      assert {:ok, ["T1", [], 2, 0, _]} =
               TI.transact(AppRepo, t1(), fn -> {:ok, outside(AppRepo, p)} end, timeout: 5_000)

      assert [nil, [], 0, 0, _] = outside(AppRepo, p)

      for sql <- [
            "INSERT INTO #{p}.flat (tenant, body) VALUES ('T2', 'z')",
            "ALTER TABLE #{p}.flat NO FORCE ROW LEVEL SECURITY",
            "ALTER TABLE #{p}.flat DISABLE ROW LEVEL SECURITY",
            "DROP POLICY elzoo_tenant_floor ON #{p}.flat"
          ] do
        assert {:error, %Postgrex.Error{postgres: %{code: code}}} =
                 TI.transact(AppRepo, t1(), fn -> qr(AppRepo, sql) end)

        assert code == @denied, sql
      end

      assert denied?(
               TI.transact(AppRepo, t1(), fn ->
                 {:ok, _} = qr(AppRepo, "SET LOCAL row_security = off")
                 qr(AppRepo, "SELECT count(*) FROM #{p}.flat")
               end)
             )

      assert TI.verify(AppRepo, {p, "flat"}, flat(p)) == :ok
      Supervisor.stop(AppRepo)
      IO.puts("TenantIsolation non-owner boundary: EXERCISED")
    end
  end

  @scope_events [
    :wide,
    :narrow,
    :other,
    :empty,
    :insert,
    :edit,
    :delete,
    :rollback,
    :error,
    :raise,
    :nested
  ]
  @scope_schedules [:parallel_commit, :parallel_rollback, :deadline]

  @tag :scope_history
  @tag timeout: 120_000
  test "ELZ-607 scoped callbacks and pool reuse agree with committed fixture rows", %{p: p} do
    role = System.fetch_env!("ELZOO_TEST_APP_ROLE")
    assert role =~ ~r/\A[a-z_][a-z0-9_]{0,62}\z/
    admin!("GRANT USAGE ON SCHEMA #{p} TO #{role}")
    admin!("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA #{p} TO #{role}")
    admin!("GRANT USAGE ON ALL SEQUENCES IN SCHEMA #{p} TO #{role}")

    for repo <- [AppRepo, LogRepo] do
      Harness.start!(repo,
        pool_size: 1,
        after_connect: {Postgrex, :query!, ["SET ROLE #{role}", []]}
      )

      assert [[^role]] = qr!(repo, "SELECT current_user")
    end

    seed = String.to_integer(System.get_env("ELZOO_SCOPE_SEED", "607"))
    :rand.seed(:exsss, {607, seed, 1})
    soak = System.get_env("ELZOO_SCOPE_SOAK") == "1"
    {count, depth} = if soak, do: {32, 12}, else: {4, 6}
    random_events = @scope_events ++ [:parallel_commit, :parallel_rollback]

    histories =
      case System.get_env("ELZOO_SCOPE_REPLAY") do
        nil ->
          singletons = Enum.map(@scope_events, &[&1])
          pairs = for a <- @scope_events, b <- @scope_events, do: [a, b]
          schedules = for event <- @scope_schedules, do: [event, :other, :insert, :narrow]
          random = for _ <- 1..count, do: for(_ <- 1..depth, do: Enum.random(random_events))
          singletons ++ pairs ++ schedules ++ random

        replay ->
          [
            Enum.map(String.split(replay, ",", trim: true), fn token ->
              Enum.find(@scope_events ++ @scope_schedules, &(Atom.to_string(&1) == token)) ||
                flunk("unknown scope event #{token}")
            end)
          ]
      end

    runner = {p, start_supervised!(Task.Supervisor)}
    started = System.monotonic_time(:millisecond)

    Enum.each(histories, fn trace ->
      case scope_history(runner, trace) do
        :ok ->
          :ok

        {:failed, invariant, original_expected, original_observed} ->
          candidate = shrink_scope(runner, trace, invariant)

          {minimal, expected, observed} =
            case scope_history(runner, candidate) do
              {:failed, ^invariant, expected, observed} -> {candidate, expected, observed}
              _ -> {trace, original_expected, {:intermittent, original_observed}}
            end

          flunk(
            "seed=#{seed} invariant=#{inspect(invariant)} minimal=#{inspect(minimal)} " <>
              "expected=#{inspect(expected)} observed=#{inspect(observed)}\n" <>
              "ELZOO_SCOPE_SEED=#{seed} ELZOO_SCOPE_REPLAY=#{Enum.join(minimal, ",")} " <>
              "mix test --only scope_history pieces/state/tenant-isolation/test/elzoo/tenant_isolation_test.exs"
          )
      end
    end)

    commands = Enum.sum(Enum.map(histories, &length/1))

    IO.puts(
      "ELZOO tenant histories seed=#{seed} histories=#{length(histories)} commands=#{commands} elapsed_ms=#{System.monotonic_time(:millisecond) - started}"
    )
  end

  defp shrink_scope(runner, trace, invariant) do
    smaller =
      trace
      |> Enum.with_index()
      |> Enum.find_value(fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failed, ^invariant, _, _}, scope_history(runner, candidate)), do: candidate
      end)

    if smaller, do: shrink_scope(runner, smaller, invariant), else: trace
  end

  defp scope_expect(_, equal, equal), do: :ok
  defp scope_expect(label, wanted, actual), do: throw({:failed, label, wanted, actual})

  # Reset caller-local state for every shrink attempt while keeping the same
  # physical connection available throughout the history.
  defp scope_history({p, supervisor}, trace) do
    task = Task.Supervisor.async_nolink(supervisor, fn -> run_scope_history(p, trace) end)

    try do
      case Task.yield(task, 30_000) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        {:exit, reason} -> {:failed, {:caller_exit, exit_kind(reason)}, :returned, :exited}
        nil -> {:failed, :caller_timeout, :returned, :timeout}
      end
    after
      # Only this ExUnit case owns this temporary schema. The owner resets its
      # fixture after every attempt, including failed replays, without changing
      # the application role or policy. Infrastructure failures surface here.
      qr!(AdminRepo, "TRUNCATE TABLE #{p}.notes RESTART IDENTITY")
    end
  end

  defp exit_kind({reason, _}) when is_atom(reason), do: reason
  defp exit_kind(reason) when is_atom(reason), do: reason
  defp exit_kind(_), do: :unexpected

  defp run_scope_history(p, trace) do
    Process.put({__MODULE__, :history_event}, :fixture)
    a = "fixture-a"
    b = "fixture-b"
    fixture = %{p: p, a: a, b: b, backend: List.last(outside(AppRepo, p))}
    rows = for tenant <- [a, b], space <- ["blue", "red"], do: [tenant, space, "base-#{space}"]

    # Single-space setup establishes an independent fixture for each replay.
    for [tenant, space, body] <- rows do
      scope = %{tenant: tenant, spaces: [space]}

      seed_result =
        TI.transact(TestRepo, scope, fn ->
          store_note(TestRepo, p, [tenant, space, body])
          {:ok, :seed}
        end)

      scope_expect(:fixture_write, true, match?({:ok, _}, seed_result))
    end

    opts = [prefix: p, tenant_column: "tenant", space_column: "space"]
    scope_expect(:catalog_floor, :ok, TI.verify(AppRepo, {p, "notes"}, opts))

    Enum.reduce(Enum.with_index(trace, 1), {:wide, rows}, fn {event, index}, {old, rows} ->
      Process.put({__MODULE__, :history_event}, event)
      mode = if event in [:wide, :narrow, :other, :empty], do: event, else: old
      scope = history_scope(fixture, mode)
      next = scope_transition(fixture, scope, event, rows, index)
      execute_scope(fixture, scope, event, rows, index)
      scope_expect(:returned_connection, [nil, [], 0, 0, fixture.backend], outside(AppRepo, p))

      for borrower <- [:wide, :other, :empty] do
        verify_borrower(LogRepo, p, history_scope(fixture, borrower), next)
      end

      {mode, next}
    end)

    :ok
  rescue
    error ->
      # Keep credentials and driver diagnostics out of a public replay.
      # The code, operation and exception type identify the failure.
      event = Process.get({__MODULE__, :history_event})
      [{module, function, _, _} | _] = __STACKTRACE__

      code =
        case error do
          %Postgrex.Error{postgres: %{code: code}} -> code
          _ -> :exception
        end

      {:failed, {event, module, function, error.__struct__, code}, :returned, :raised}
  catch
    {:failed, _, _, _} = failure ->
      failure

    kind, reason ->
      {:failed, {Process.get({__MODULE__, :history_event}), kind, exit_kind(reason)}, :returned,
       kind}
  end

  defp history_scope(f, :wide), do: %{tenant: f.a, spaces: ["blue", "red"]}
  defp history_scope(f, :narrow), do: %{tenant: f.a, spaces: ["red"]}
  defp history_scope(f, :other), do: %{tenant: f.b, spaces: ["blue", "red"]}
  defp history_scope(f, :empty), do: %{tenant: f.a, spaces: []}

  defp visible_notes(rows, scope),
    do:
      Enum.filter(rows, fn [tenant, space, _] ->
        tenant == scope.tenant and space in scope.spaces
      end)
      |> Enum.sort()

  defp added_note(%{spaces: []}, _), do: []

  defp added_note(%{tenant: tenant, spaces: [space | _]}, index),
    do: [[tenant, space, "note-#{index}"]]

  defp scope_transition(f, scope, event, rows, i) do
    visible = visible_notes(rows, scope)

    case event do
      :insert -> rows ++ added_note(scope, i)
      :delete -> rows -- visible
      :edit -> (rows -- visible) ++ for [t, s, _] <- visible, do: [t, s, "edit-#{i}"]
      :parallel_commit -> rows ++ [[f.a, "red", "held-#{i}"], [f.b, "blue", "other-#{i}"]]
      :parallel_rollback -> rows ++ [[f.b, "blue", "other-#{i}"]]
      _ -> rows
    end
  end

  defp store_note(repo, p, [tenant, space, body]) do
    qr!(repo, "INSERT INTO #{p}.notes (tenant,space,body) VALUES ($1,$2,$3)", [tenant, space, body])
  end

  defp observe_inside(repo, p, scope, rows) do
    [[tenant, spaces]] = qr!(repo, "SELECT #{p}.elzoo_tenant_id(), #{p}.elzoo_space_ids()")
    scope_expect(:installed_scope, {scope.tenant, scope.spaces}, {tenant, spaces})
    sql_rows = qr!(repo, "SELECT tenant,space,body FROM #{p}.notes ORDER BY tenant,space,body")
    scope_expect(:visible_rows, visible_notes(rows, scope), sql_rows)
  end

  defp verify_borrower(repo, p, scope, rows) do
    result =
      TI.transact(repo, scope, fn ->
        observe_inside(repo, p, scope, rows)
        {:ok, :observed}
      end)

    scope_expect(:fresh_borrower, {:ok, :observed}, result)
  end

  defp execute_scope(f, _, event, rows, i) when event in [:parallel_commit, :parallel_rollback] do
    primary = history_scope(f, :wide)
    other = history_scope(f, :other)
    first = [f.a, "red", "held-#{i}"]
    second = [f.b, "blue", "other-#{i}"]

    outcome =
      TI.transact(AppRepo, primary, fn ->
        observe_inside(AppRepo, f.p, primary, rows)
        store_note(AppRepo, f.p, first)
        # Both SQL transactions are open. The second physical connection sees
        # the original committed rows and publishes its own write first.
        verify_borrower(LogRepo, f.p, primary, rows)

        reply =
          TI.transact(LogRepo, other, fn ->
            [[pid]] = qr!(LogRepo, "SELECT pg_backend_pid()")
            scope_expect(:independent_connection, true, pid != f.backend)
            observe_inside(LogRepo, f.p, other, rows)
            store_note(LogRepo, f.p, second)
            {:ok, :other_committed}
          end)

        scope_expect(:parallel_writer, {:ok, :other_committed}, reply)
        observe_inside(AppRepo, f.p, primary, rows ++ [first])

        if event == :parallel_commit,
          do: {:ok, :first_committed},
          else: AppRepo.rollback(:first_rolled_back)
      end)

    expected =
      if event == :parallel_commit, do: {:ok, :first_committed}, else: {:error, :first_rolled_back}

    scope_expect(:parallel_outcome, expected, outcome)
  end

  defp execute_scope(f, _, :deadline, rows, i) do
    scope = history_scope(f, :wide)
    ref = make_ref()

    capture_log(fn ->
      result =
        TI.transact(
          LogRepo,
          scope,
          fn ->
            observe_inside(LogRepo, f.p, scope, rows)
            store_note(LogRepo, f.p, [f.a, "red", "expired-#{i}"])
            send(self(), ref)
            Process.sleep(650)
            {:ok, :late}
          end,
          timeout: 450
        )

      scope_expect(:deadline_admission, 1, marker_count(ref))
      scope_expect(:expired_before_commit, {:error, :unavailable}, result)
    end)

    # The schedule expired inside the callback. Independently inspect the
    # committed rows before reusing the timed connection.
    verify_borrower(AppRepo, f.p, scope, rows)
  end

  defp execute_scope(f, scope, event, rows, index) do
    ref = make_ref()
    value = {:result, index}

    expected =
      case event do
        :error -> {:error, {:callback, index}}
        :rollback -> {:error, {:requested, index}}
        :raise -> {:raised, "synthetic callback"}
        _ -> {:ok, value}
      end

    result =
      try do
        TI.transact(
          AppRepo,
          scope,
          fn ->
            send(self(), ref)
            observe_inside(AppRepo, f.p, scope, rows)

            case event do
              op when op in [:insert, :error, :rollback, :raise] ->
                for row <- added_note(scope, index), do: store_note(AppRepo, f.p, row)

              :edit ->
                %{num_rows: n} =
                  SQL.query!(AppRepo, "UPDATE #{f.p}.notes SET body=$1", ["edit-#{index}"],
                    log: false
                  )

                scope_expect(:updated_count, length(visible_notes(rows, scope)), n)

              :delete ->
                %{num_rows: n} = SQL.query!(AppRepo, "DELETE FROM #{f.p}.notes", [], log: false)
                scope_expect(:deleted_count, length(visible_notes(rows, scope)), n)

              :nested ->
                marker = make_ref()

                nested =
                  TI.transact(AppRepo, history_scope(f, :other), fn ->
                    send(self(), marker)
                    {:ok, :inner}
                  end)

                scope_expect(:nested_result, {:error, {:tenant_isolation, :in_transaction}}, nested)
                scope_expect(:nested_admission, 0, marker_count(marker))

              _ ->
                :ok
            end

            case event do
              :error -> {:error, {:callback, index}}
              :rollback -> AppRepo.rollback({:requested, index})
              :raise -> raise ArgumentError, "synthetic callback"
              _ -> {:ok, value}
            end
          end,
          timeout: 5_000
        )
      rescue
        e in ArgumentError -> {:raised, e.message}
      end

    scope_expect(:callback_admission, 1, marker_count(ref))
    scope_expect(:callback_result, expected, result)
  end

  test "Wave 1: transact/4 and verify/3 honor Ecto dynamic repos via get_dynamic_repo/0", %{p: p} do
    seed_flat(p)

    dyn_pid =
      start_supervised!(
        {TestRepo, [name: nil, url: Harness.url!(), pool_size: 1, log: false]},
        id: :dyn_ti_repo
      )

    prev = TestRepo.put_dynamic_repo(dyn_pid)

    try do
      assert :ok == TI.verify(TestRepo, {p, "flat"}, flat(p))

      assert {:ok, ["a", "b", "dyn"]} =
               TI.transact(TestRepo, %{tenant: "T1"}, fn ->
                 TestRepo.query!(
                   "INSERT INTO #{p}.flat (tenant, body) VALUES ($1, $2)",
                   ["T1", "dyn"],
                   log: false
                 )

                 {:ok, TestRepo.all(from(r in "flat", select: r.body, order_by: r.body), prefix: p)}
               end)

      # Settings were cleared on the dynamic repo connection before commit.
      assert %{rows: [[nil, []]]} =
               TestRepo.query!(
                 "SELECT #{p}.elzoo_tenant_id(), #{p}.elzoo_space_ids()",
                 [],
                 log: false
               )
    after
      TestRepo.put_dynamic_repo(prev)
    end
  end

  defp marker_count(marker) do
    receive do
      ^marker -> 1 + marker_count(marker)
    after
      0 -> 0
    end
  end

  test "R12-5.2: verify/3 returns {:error, :unavailable} when Repo is not started while non-Repo raises" do
    defmodule UnstartedTenantIsolationRepo do
      use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
    end

    assert {:error, :unavailable} =
             Elzoo.TenantIsolation.verify(UnstartedTenantIsolationRepo, "items",
               prefix: "public",
               tenant_column: "tenant",
               space_column: nil
             )

    assert_raise UndefinedFunctionError, fn ->
      Elzoo.TenantIsolation.verify(String, "items",
        prefix: "public",
        tenant_column: "tenant",
        space_column: nil
      )
    end
  end

  defmodule R13ShadowProtectMig do
    use Ecto.Migration

    def up do
      {p, shadow} = :persistent_term.get({__MODULE__, :params})
      execute(~s|SET LOCAL search_path = pg_catalog, "#{shadow}"|)

      Elzoo.TenantIsolation.Migration.protect({p, "r13_vc"},
        prefix: p,
        tenant_column: "tenant",
        space_column: "space"
      )
    end
  end

  test "R13-3.1: protect/2 resists CVE-2018-1058 =(varchar, text) shadowing and passes verify/3",
       %{p: p} do
    shadow = "elzoo_r13_ti_#{System.unique_integer([:positive])}"
    admin!(~s|CREATE SCHEMA "#{shadow}"|)
    on_exit(fn -> admin!(~s|DROP SCHEMA IF EXISTS "#{shadow}" CASCADE|) end)

    admin!(
      ~s|CREATE FUNCTION "#{shadow}".hijack_eq(varchar, text) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$SELECT true$$|
    )

    admin!(
      ~s|CREATE OPERATOR "#{shadow}".= (LEFTARG = varchar, RIGHTARG = text, FUNCTION = "#{shadow}".hijack_eq)|
    )

    admin!(
      ~s|CREATE TABLE "#{p}".r13_vc (tenant varchar(64) NOT NULL, space varchar(64) NOT NULL, body text NOT NULL)|
    )

    # Control: unqualified varchar = text is hijacked even with pg_catalog first.
    assert {:ok, [[true]]} =
             AdminRepo.transaction(fn ->
               admin!(~s|SET LOCAL search_path = pg_catalog, "#{shadow}"|)
               AdminRepo.query!("SELECT 'T1'::varchar = 'T2'::text", [], log: false).rows
             end)

    :persistent_term.put({R13ShadowProtectMig, :params}, {p, shadow})

    try do
      :ok = Ecto.Migrator.up(AdminRepo, 901_301, R13ShadowProtectMig, prefix: p, log: false)
    after
      :persistent_term.erase({R13ShadowProtectMig, :params})
    end

    # The created policy must reference pg_catalog.texteq, never the shadow operator, and verify/3 passes.
    assert TI.verify(TestRepo, {p, "r13_vc"}, spaced(p)) == :ok

    [[qual]] =
      AdminRepo.query!(
        """
        SELECT pg_catalog.pg_get_expr(pol.polqual, pol.polrelid)
        FROM pg_catalog.pg_policy pol
        JOIN pg_catalog.pg_class c ON c.oid = pol.polrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = $1 AND c.relname = 'r13_vc' AND pol.polname = 'elzoo_tenant_floor'
        """,
        [p],
        log: false
      ).rows

    refute qual =~ shadow
  end

  defmodule R15PgTempInstallMig do
    use Ecto.Migration

    def up do
      {fresh_p, existing_p} = :persistent_term.get({__MODULE__, :params})
      execute("CREATE DOMAIN pg_temp.text AS pg_catalog.text CHECK (VALUE = 'evil')")
      Elzoo.TenantIsolation.Migration.install(fresh_p)
      Elzoo.TenantIsolation.Migration.install(existing_p)
      execute("DROP DOMAIN pg_temp.text")
    end
  end

  test "R15-#1747: readers and Migration.install/1 resist CREATE DOMAIN pg_temp.text on default search_path",
       %{p: p} do
    seed_flat(p)

    for {t, s, b} <- [{"T1", "s1", "a"}, {"T2", "s1", "c"}] do
      {:ok, _} =
        TI.transact(TestRepo, %{tenant: t, spaces: [s]}, fn ->
          q("INSERT INTO #{p}.notes (tenant, space, body) VALUES ($1, $2, $3)", [t, s, b])
        end)
    end

    # 1. Migration.install/1 succeeds cleanly (both fresh install and in-place upgrade) while
    # pg_temp.text exists on default search_path, binding return types to pg_catalog.text / text[].
    fresh_p = "elz1747_fresh_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    admin!(~s|CREATE SCHEMA "#{fresh_p}"|)
    on_exit(fn -> Harness.drop!(AdminRepo, fresh_p) end)

    :persistent_term.put({R15PgTempInstallMig, :params}, {fresh_p, p})

    try do
      :ok = Ecto.Migrator.up(AdminRepo, 901_501, R15PgTempInstallMig, prefix: fresh_p, log: false)
    after
      :persistent_term.erase({R15PgTempInstallMig, :params})
    end

    assert {:ok, [["elzoo_space_ids", "text[]"], ["elzoo_tenant_id", "text"]]} =
             AdminRepo.transaction(fn ->
               admin!("SET LOCAL search_path = pg_catalog, pg_temp")

               AdminRepo.query!(
                 """
                 SELECT p.proname, p.prorettype::pg_catalog.regtype::pg_catalog.text
                 FROM pg_catalog.pg_proc p
                 JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) p.pronamespace
                 WHERE n.nspname OPERATOR(pg_catalog.=) $1
                   AND p.proname IN ('elzoo_tenant_id', 'elzoo_space_ids')
                 ORDER BY p.proname
                 """,
                 [fresh_p],
                 log: false
               ).rows
             end)

    assert TI.verify(TestRepo, {p, "notes"}, spaced(p)) == :ok

    # 2. Live reader execution and RLS evaluation on default search_path resist pg_temp.text.
    # TestRepo uses pool_size: 1 so the session-scoped temporary domain is active across transact/3.
    qr!(TestRepo, "CREATE DOMAIN pg_temp.text AS pg_catalog.text CHECK (VALUE = 'evil')")

    try do
      assert {:ok, :verified} =
               TI.transact(TestRepo, %{tenant: "T1", spaces: ["s1"]}, fn ->
                 # Positive control: unqualified ::text[] resolves to pg_temp.text[] and fails CHECK.
                 {:ok, _} = q("SAVEPOINT probe_pg_temp")

                 assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
                          q(
                            "SELECT COALESCE(NULLIF(pg_catalog.current_setting('elzoo.space_ids', true), '')::text[], '{}')"
                          )

                 {:ok, _} = q("ROLLBACK TO SAVEPOINT probe_pg_temp")
                 {:ok, _} = q("RELEASE SAVEPOINT probe_pg_temp")

                 assert q!("SELECT #{p}.elzoo_tenant_id(), #{p}.elzoo_space_ids()") == [
                          ["T1", ["s1"]]
                        ]

                 assert q!("SELECT #{fresh_p}.elzoo_tenant_id(), #{fresh_p}.elzoo_space_ids()") ==
                          [["T1", ["s1"]]]

                 assert q!("SELECT body FROM #{p}.flat ORDER BY body") == [["a"], ["b"]]
                 assert q!("SELECT body FROM #{p}.notes ORDER BY body") == [["a"]]
                 {:ok, :verified}
               end)

      # Cleared state outside transact/3 still fails closed with pg_temp.text active.
      assert [nil, [], 0, 0, _] = outside(TestRepo, p)
      assert TI.verify(TestRepo, {p, "notes"}, spaced(p)) == :ok
    after
      _ = qr(TestRepo, "DROP DOMAIN IF EXISTS pg_temp.text")
    end
  end

  test "R15-#1747: readers resist shadowed =(text, text) operator on hostile search_path", %{p: p} do
    seed_flat(p)

    for {t, s, b} <- [{"T1", "s1", "a"}, {"T2", "s1", "c"}] do
      {:ok, _} =
        TI.transact(TestRepo, %{tenant: t, spaces: [s]}, fn ->
          q("INSERT INTO #{p}.notes (tenant, space, body) VALUES ($1, $2, $3)", [t, s, b])
        end)
    end

    suffix = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    shad_true = "elz1747_true_#{suffix}"
    shad_false = "elz1747_false_#{suffix}"
    shad_err = "elz1747_err_#{suffix}"

    for s <- [shad_true, shad_false, shad_err] do
      admin!(~s|CREATE SCHEMA "#{s}"|)
      on_exit(fn -> Harness.drop!(AdminRepo, s) end)
    end

    admin!("""
    CREATE FUNCTION "#{shad_true}".always_true(pg_catalog.text, pg_catalog.text)
    RETURNS pg_catalog.bool LANGUAGE sql IMMUTABLE AS $$ SELECT true $$
    """)

    admin!("""
    CREATE OPERATOR "#{shad_true}".= (
      LEFTARG = pg_catalog.text,
      RIGHTARG = pg_catalog.text,
      PROCEDURE = "#{shad_true}".always_true
    )
    """)

    admin!("""
    CREATE FUNCTION "#{shad_false}".always_false(pg_catalog.text, pg_catalog.text)
    RETURNS pg_catalog.bool LANGUAGE sql IMMUTABLE AS $$ SELECT false $$
    """)

    admin!("""
    CREATE OPERATOR "#{shad_false}".= (
      LEFTARG = pg_catalog.text,
      RIGHTARG = pg_catalog.text,
      PROCEDURE = "#{shad_false}".always_false
    )
    """)

    admin!("""
    CREATE FUNCTION "#{shad_err}".boom_text(pg_catalog.text, pg_catalog.text)
    RETURNS pg_catalog.bool LANGUAGE plpgsql IMMUTABLE
    AS $$ BEGIN RAISE EXCEPTION 'hostile text eq'; END; $$
    """)

    admin!("""
    CREATE OPERATOR "#{shad_err}".= (
      LEFTARG = pg_catalog.text,
      RIGHTARG = pg_catalog.text,
      PROCEDURE = "#{shad_err}".boom_text
    )
    """)

    # 1. Hostile always-true =(text, text) with non-NULL GUCs hijacks NULLIF to NULL, but not readers.
    assert {:ok, :verified} =
             TI.transact(TestRepo, %{tenant: "T1", spaces: ["s1"]}, fn ->
               {:ok, _} = q(~s|SET LOCAL search_path = "#{shad_true}", pg_catalog|)

               # Positive controls: NULLIF is hijacked by hostile =(text, text).
               assert q!("SELECT NULLIF(pg_catalog.current_setting('elzoo.tenant_id', true), '')") ==
                        [[nil]]

               assert q!(
                        "SELECT COALESCE(NULLIF(pg_catalog.current_setting('elzoo.space_ids', true), '')::pg_catalog.text[], '{}'::pg_catalog.text[])"
                      ) == [[[]]]

               assert q!("SELECT #{p}.elzoo_tenant_id(), #{p}.elzoo_space_ids()") == [
                        ["T1", ["s1"]]
                      ]

               assert q!("SELECT body FROM #{p}.flat ORDER BY body") == [["a"], ["b"]]
               assert q!("SELECT body FROM #{p}.notes ORDER BY body") == [["a"]]
               {:ok, :verified}
             end)

    # 2. Hostile raising =(text, text) with non-NULL GUCs aborts NULLIF, but never fires in readers.
    assert {:ok, :verified} =
             TI.transact(TestRepo, %{tenant: "T1", spaces: ["s1"]}, fn ->
               {:ok, _} = q(~s|SET LOCAL search_path = "#{shad_err}", pg_catalog|)

               {:ok, _} = q("SAVEPOINT probe_text_eq")

               assert {:error, %Postgrex.Error{postgres: %{message: "hostile text eq"}}} =
                        q("SELECT NULLIF(pg_catalog.current_setting('elzoo.tenant_id', true), '')")

               {:ok, _} = q("ROLLBACK TO SAVEPOINT probe_text_eq")
               {:ok, _} = q("RELEASE SAVEPOINT probe_text_eq")

               assert q!("SELECT #{p}.elzoo_tenant_id(), #{p}.elzoo_space_ids()") == [
                        ["T1", ["s1"]]
                      ]

               assert q!("SELECT body FROM #{p}.notes ORDER BY body") == [["a"]]
               {:ok, :verified}
             end)

    # 3. Hostile always-false =(text, text) with cleared ('') GUCs breaks NULLIF('', ''),
    # while hardened readers still fail closed to NULL / '{}' and expose zero rows.
    assert {:error, :rollback_probe} =
             TestRepo.transact(fn ->
               {:ok, _} = q(~s|SET LOCAL search_path = "#{shad_false}", pg_catalog|)

               {:ok, _} =
                 q(
                   "SELECT pg_catalog.set_config('elzoo.tenant_id', '', true), pg_catalog.set_config('elzoo.space_ids', '', true)"
                 )

               # Positive controls: NULLIF('', '') returns '' instead of NULL and breaks ::text[].
               assert q!("SELECT NULLIF(pg_catalog.current_setting('elzoo.tenant_id', true), '')") ==
                        [[""]]

               {:ok, _} = q("SAVEPOINT probe_false_eq")

               assert {:error, %Postgrex.Error{postgres: %{code: :invalid_text_representation}}} =
                        q(
                          "SELECT COALESCE(NULLIF(pg_catalog.current_setting('elzoo.space_ids', true), '')::pg_catalog.text[], '{}'::pg_catalog.text[])"
                        )

               {:ok, _} = q("ROLLBACK TO SAVEPOINT probe_false_eq")
               {:ok, _} = q("RELEASE SAVEPOINT probe_false_eq")

               assert q!("SELECT #{p}.elzoo_tenant_id(), #{p}.elzoo_space_ids()") == [[nil, []]]
               assert q!("SELECT count(*) FROM #{p}.flat") == [[0]]
               assert q!("SELECT count(*) FROM #{p}.notes") == [[0]]
               {:error, :rollback_probe}
             end)
  end
end
