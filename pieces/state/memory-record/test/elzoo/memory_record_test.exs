# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/memory_record_test_helper.exs", __DIR__)

defmodule Elzoo.MemoryRecordTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL
  alias Elzoo.MemoryRecord, as: MR
  alias Elzoo.MemoryRecord.{AdminRepo, AppRepo, Harness, Migration, RepeatableRepo}
  alias Elzoo.MemoryRecord.ShadowRepo
  alias Elzoo.MemoryRecord.{TestBaseMigration, TestMigration, TestUpgrade}
  alias Elzoo.MemoryRecord.{TestUpgradeAfterRead, TestUpgradeNoTransaction}
  alias Elzoo.MemoryRecord.{TestUpgradeManualTransaction, TestUpgradeQueuedRead}
  alias Elzoo.TenantIsolation, as: TI
  alias Elzoo.UntrustedContent, as: UC

  @message "invalid memory record repo or prefix"
  @rec "elzoo_memory_records"
  @tomb "elzoo_memory_tombstones"
  @cur "elzoo_memory_current"
  @max_time 9_007_199_254_740_991
  @scope_kinds [:tenant, :space, :subject, :bot]
  @kinds [:fact, :preference, :summary]
  @writer_kinds [:human, :service, :agent]
  @allow_all Map.new(
               for(s <- @scope_kinds, k <- @kinds, w <- @writer_kinds, do: {{s, k, w}, :allow})
             )

  setup_all do
    role = Harness.app_role!()
    Harness.start!(AdminRepo, pool_size: 4)
    [[version]] = Harness.query!(AdminRepo, "SELECT current_setting('server_version_num')").rows
    assert String.to_integer(version) in 190_000..199_999
    Harness.start!(AppRepo, pool_size: 6, after_connect: {Harness, :connect, [role, []]})

    Harness.start!(RepeatableRepo,
      pool_size: 1,
      after_connect:
        {Harness, :connect, [role, ["SET default_transaction_isolation = 'repeatable read'"]]}
    )

    # Every application connection is the non-owner role that does not bypass row security.
    assert [[^role, false, false]] =
             Harness.query!(
               AppRepo,
               "SELECT current_user, rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user"
             ).rows

    {:ok, role: role}
  end

  setup %{role: role} do
    p = Harness.install!(AdminRepo, role)
    on_exit(fn -> Harness.drop!(AdminRepo, p) end)

    # After every case: a record and a tombstone of one ID never both exist (the invariant
    # that recall relies on when it does not look for a tombstone of a record's own ID).
    on_exit(fn ->
      assert truth(
               p,
               "SELECT count(*) FROM \"#{p}\".#{@rec} r JOIN \"#{p}\".#{@tomb} t USING (tenant, memory_id)"
             ) == [[0]]

      # ELZ-486: the current-record table holds exactly the records that no record and no
      # tombstone supersedes, with their scope, kind and times (the old anti-join as oracle).
      assert current_rows(p) == oracle_current(p)
    end)

    {:ok, p: p, m: MR.new(repo: AppRepo, prefix: p)}
  end

  # ── values ──────────────────────────────────────────────────────────────

  defp marked(text, trust \\ "untrusted", bound \\ 4096) do
    {:ok, marked} =
      UC.decode(%{
        "schema_id" => "elzoo.untrusted-content.marked",
        "schema_version" => 1,
        "sources" => ["chat:1", "run:7"],
        "trust" => trust,
        "max_bytes" => bound,
        "content" => text
      })

    marked
  end

  defp prop(id, changes \\ %{}) do
    Map.merge(
      %{
        memory_id: id,
        scope: {:subject, "s1"},
        kind: :fact,
        content: marked("content of " <> id),
        provenance: [{:run, "run-1"}, {:message, "msg-1"}],
        written_by: "agent-1",
        writer_kind: :agent,
        written_at_ms: 1000,
        expires_at_ms: nil,
        supersedes: nil
      },
      Map.new(changes)
    )
  end

  defp req(scopes, changes \\ %{}) do
    Map.merge(
      %{
        principal: "reader",
        checked_at: 5000,
        scopes: scopes,
        max_records: 256,
        max_bytes: 1_048_576,
        now_ms: 5000
      },
      Map.new(changes)
    )
  end

  defp w(m, tenant, p), do: MR.write(m, tenant, p, %{policy: @allow_all})

  defp w!(m, tenant, p), do: {:ok, :applied} = w(m, tenant, p)

  defp forget(m, tenant, id, reason \\ "user_request"),
    do:
      MR.forget(m, tenant, %{
        memory_id: id,
        actor_ref: "ops-1",
        reason: reason,
        forgotten_at_ms: 9000
      })

  defp erase(m, tenant, subject, cursor, max_batch \\ 256),
    do:
      MR.erase_subject(m, tenant, %{
        subject: subject,
        actor_ref: "ops-1",
        forgotten_at_ms: 9000,
        cursor: cursor,
        max_batch: max_batch
      })

  defp recall!(m, tenant, scopes, changes \\ %{}) do
    {:ok, result} = MR.recall(m, tenant, req(scopes, changes))
    result
  end

  defp ids(%{entries: entries}), do: Enum.map(entries, & &1.candidate.item_id)

  # ── direct reads ────────────────────────────────────────────────────────

  # A direct read as the application role inside the tenant scope (the tables force row
  # security, so a read outside a scope sees no rows and would prove nothing).
  defp direct(tenant, sql) do
    {:ok, rows} =
      TI.transact(AppRepo, %{tenant: tenant}, fn ->
        {:ok, SQL.query!(AppRepo, sql, [], log: false).rows}
      end)

    rows
  end

  # Ground truth as the owner with FORCE dropped inside a rolled-back transaction.
  defp truth(p, sql) do
    {:error, {:rows, rows}} =
      AdminRepo.transact(fn ->
        for t <- [@rec, @tomb, @cur],
            do: Harness.query!(AdminRepo, ~s(ALTER TABLE "#{p}".#{t} NO FORCE ROW LEVEL SECURITY))

        {:error, {:rows, Harness.query!(AdminRepo, sql).rows}}
      end)

    rows
  end

  defp current_rows(p),
    do:
      truth(
        p,
        ~s(SELECT tenant, memory_id, scope_kind, scope_id, kind, written_at_ms, expires_at_ms FROM "#{p}".#{@cur} ORDER BY 1, 2)
      )

  defp oracle_current(p),
    do:
      truth(
        p,
        """
        SELECT r.tenant, r.memory_id, r.scope_kind, r.scope_id, r.kind, r.written_at_ms, r.expires_at_ms
        FROM "#{p}".#{@rec} r
        WHERE NOT EXISTS (SELECT 1 FROM "#{p}".#{@rec} s WHERE s.tenant = r.tenant AND s.supersedes = r.memory_id)
          AND NOT EXISTS (SELECT 1 FROM "#{p}".#{@tomb} s WHERE s.tenant = r.tenant AND s.supersedes = r.memory_id)
        ORDER BY 1, 2
        """
      )

  # ── the per-ID lock barrier ─────────────────────────────────────────────

  # The README lock key, rebuilt here from its documented encoding.
  defp key(p, tenant, id) do
    frame = for i <- [p, tenant, id], into: "", do: <<byte_size(i)::32>> <> i

    <<k::signed-64, _::binary>> =
      :crypto.hash(:sha256, "elzoo.memory-record.lock" <> <<0>> <> frame)

    k
  end

  # Ungranted advisory locks on one key: pg_locks shows a bigint key as its high and low
  # 32 bits in classid and objid with objsubid 1.
  defp waiting(p, tenant, id) do
    <<hi::32, lo::32>> = <<key(p, tenant, id)::signed-64>>

    [[n]] =
      Harness.query!(
        AdminRepo,
        """
        SELECT count(*) FROM pg_locks
        WHERE locktype = 'advisory' AND NOT granted AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
          AND classid = $1::bigint::oid AND objid = $2::bigint::oid AND objsubid = 1
        """,
        [hi, lo]
      ).rows

    n
  end

  defp wait_until(check, tries \\ 500) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("the barrier condition never held")
      true -> Process.sleep(10) && wait_until(check, tries - 1)
    end
  end

  # Another connection holds the per-ID lock of `id`; `fun` starts the waiting calls and
  # returns their tasks; the lock is released and their results returned in start order.
  defp behind_lock(p, tenant, id, fun) do
    parent = self()

    holder =
      Task.async(fn ->
        AdminRepo.transact(fn ->
          Harness.query!(AdminRepo, "SELECT pg_catalog.pg_advisory_xact_lock($1)", [
            key(p, tenant, id)
          ])

          send(parent, :held)

          receive do
            :release -> {:ok, :released}
          end
        end)
      end)

    assert_receive :held, 5000

    try do
      tasks = fun.()
      send(holder.pid, :release)
      assert Task.await(holder) == {:ok, :released}
      Enum.map(tasks, &Task.await(&1, 10_000))
    after
      send(holder.pid, :release)
    end
  end

  # Start calls one at a time, each seen waiting on the lock before the next starts, then
  # release it. The results are compared first, so a call that does not wait shows the result
  # it gave at once; then every call must have been seen waiting.
  defp queued(p, tenant, id, calls, expected) do
    parent = self()

    results =
      behind_lock(p, tenant, id, fn ->
        calls
        |> Enum.with_index(1)
        |> Enum.map(fn {call, n} ->
          task = Task.async(call)
          wait_until(fn -> waiting(p, tenant, id) == n or not Process.alive?(task.pid) end)
          send(parent, {:seen_waiting, n, Process.alive?(task.pid)})
          task
        end)
      end)

    assert results == expected

    for n <- 1..length(calls),
        do: assert_received({:seen_waiting, ^n, true})
  end

  # ── 1 ───────────────────────────────────────────────────────────────────

  describe "1 write, duplicate and conflict" do
    test "an equal proposal is duplicate, also at another written_at_ms; any other field conflicts",
         %{m: m, p: p} do
      x = prop("m1")
      assert w(m, "T1", x) == {:ok, :applied}
      assert w(m, "T1", x) == {:ok, :duplicate}
      assert w(m, "T1", %{x | written_at_ms: 2000}) == {:ok, :duplicate}

      changes = [
        content: marked("other content"),
        content: marked("content of m1", "derived"),
        scope: {:subject, "s2"},
        scope: {:bot, "s1"},
        scope: {:tenant},
        kind: :preference,
        provenance: [{:run, "run-1"}],
        provenance: [{:message, "msg-1"}, {:run, "run-1"}],
        provenance: [{:artifact, "run-1"}, {:message, "msg-1"}],
        written_by: "agent-2",
        writer_kind: :human,
        expires_at_ms: 3000
      ]

      for {field, value} <- changes,
          do: assert(w(m, "T1", Map.put(x, field, value)) == {:error, :conflict})

      # The same memory_id under another tenant is another record.
      assert w(m, "T2", %{x | kind: :summary}) == {:ok, :applied}

      assert truth(
               p,
               ~s(SELECT tenant, memory_id, kind, written_at_ms FROM "#{p}".#{@rec} ORDER BY 1)
             ) ==
               [["T1", "m1", "fact", 1000], ["T2", "m1", "summary", 1000]]
    end

    test "two concurrent writes of one memory_id behind the per-ID lock store one record",
         %{m: m, p: p} do
      x = prop("m1")

      results =
        behind_lock(p, "T1", "m1", fn ->
          tasks = for _ <- 1..2, do: Task.async(fn -> w(m, "T1", x) end)
          wait_until(fn -> waiting(p, "T1", "m1") == 2 end)
          tasks
        end)

      assert Enum.sort(results) == [{:ok, :applied}, {:ok, :duplicate}]
      assert truth(p, "SELECT count(*) FROM \"#{p}\".#{@rec}") == [[1]]
    end
  end

  # ── 2 ───────────────────────────────────────────────────────────────────

  describe "2 policy" do
    test "check_write/2 decisions over the triple", %{m: _m} do
      x = prop("m1")
      triple = {:subject, :fact, :agent}

      assert MR.check_write(%{triple => :allow}, x) == :allow
      assert MR.check_write(%{triple => :ask}, x) == {:ask, :policy}
      assert MR.check_write(%{triple => :deny}, x) == {:deny, :policy}
      assert MR.check_write(%{{:subject, :fact, :human} => :allow}, x) == {:deny, :unlisted}
      assert MR.check_write(%{{:bot, :fact, :agent} => :allow}, x) == {:deny, :unlisted}
      assert MR.check_write(%{}, x) == {:deny, :unlisted}
      assert MR.check_write(@allow_all, %{x | scope: {:tenant}, kind: :summary}) == :allow

      for bad <- [
            %{{:conversation, :fact, :agent} => :allow},
            %{{:subject, :note, :agent} => :allow},
            %{{:subject, :fact, :model} => :allow},
            %{triple => :maybe},
            %{{:subject, :fact} => :allow},
            Map.put(@allow_all, :extra, :allow),
            [{triple, :allow}],
            nil
          ],
          do: assert(MR.check_write(bad, x) == {:error, :invalid})

      assert MR.check_write(%{triple => :allow}, Map.delete(x, :kind)) == {:error, :invalid}
    end

    test "write/4 stores only on allow or an approved ask", %{m: m, p: p} do
      triple = {:subject, :fact, :agent}
      x = prop("m1")
      {:ok, digest} = MR.digest("T1", x)

      # An approval of an edited proposal, or of another tenant's, does not admit this one.
      {:ok, edited} = MR.digest("T1", %{x | content: marked("edited")})
      {:ok, other_tenant} = MR.digest("T2", x)
      ask = %{triple => :ask}
      deny = %{triple => :deny}

      # Each refusal on its own ID, so one result does not hide another.
      refused = [
        MR.write(m, "T1", %{x | memory_id: "d1"}, %{policy: deny}),
        MR.write(m, "T1", %{x | memory_id: "d2"}, %{
          policy: deny,
          approval: %{ref: "a1", digest: digest}
        }),
        MR.write(m, "T1", %{x | memory_id: "d3"}, %{policy: %{}}),
        MR.write(m, "T1", x, %{policy: ask}),
        MR.write(m, "T1", x, %{policy: ask, approval: %{ref: "a1", digest: edited}}),
        MR.write(m, "T1", x, %{policy: ask, approval: %{ref: "a1", digest: other_tenant}})
      ]

      assert refused == [
               {:error, :denied},
               {:error, :denied},
               {:error, :denied},
               {:error, :approval_required},
               {:error, :approval_mismatch},
               {:error, :approval_mismatch}
             ]

      assert truth(p, "SELECT count(*) FROM \"#{p}\".#{@rec}") == [[0]]

      assert MR.write(m, "T1", x, %{
               policy: %{triple => :ask},
               approval: %{ref: "a1", digest: digest}
             }) ==
               {:ok, :applied}

      # An approval given on an allow is checked the same way and kept.
      y = prop("m2")
      {:ok, dy} = MR.digest("T1", y)

      assert MR.write(m, "T1", y, %{
               policy: %{triple => :allow},
               approval: %{ref: "a2", digest: digest}
             }) ==
               {:error, :approval_mismatch}

      assert MR.write(m, "T1", y, %{policy: %{triple => :allow}, approval: %{ref: "a2", digest: dy}}) ==
               {:ok, :applied}

      assert MR.write(m, "T1", prop("m3"), %{policy: %{triple => :allow}}) == {:ok, :applied}

      assert truth(p, ~s(SELECT memory_id, approval_ref FROM "#{p}".#{@rec} ORDER BY 1)) ==
               [["m1", "a1"], ["m2", "a2"], ["m3", nil]]
    end

    test "bad policy or approval in write/4 is invalid", %{m: m} do
      x = prop("m1")
      {:ok, digest} = MR.digest("T1", x)

      for opts <- [
            %{policy: %{{:conversation, :fact, :agent} => :allow}},
            %{policy: %{{:subject, :fact, :agent} => :yes}},
            %{policy: @allow_all, approval: %{ref: "a1"}},
            %{policy: @allow_all, approval: %{ref: "", digest: digest}},
            %{policy: @allow_all, approval: %{ref: String.duplicate("a", 257), digest: digest}},
            %{policy: @allow_all, approval: %{ref: "a1", digest: binary_part(digest, 0, 31)}},
            %{policy: @allow_all, approval: %{ref: "a1", digest: digest, extra: 1}},
            %{policy: @allow_all, extra: 1},
            %{}
          ],
          do: assert(MR.write(m, "T1", x, opts) == {:error, :invalid})

      assert MR.write(m, "T1", x, %{
               policy: @allow_all,
               approval: %{ref: String.duplicate("a", 256), digest: digest}
             }) == {:ok, :applied}
    end
  end

  # ── 3 ───────────────────────────────────────────────────────────────────

  describe "3 supersede" do
    test "one successor per record, of the same scope", %{m: m} do
      w!(m, "T1", prop("a"))
      assert w(m, "T1", prop("b", supersedes: "a", written_at_ms: 1100)) == {:ok, :applied}
      assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["b"]

      assert w(m, "T1", prop("c", supersedes: "a")) == {:error, :already_superseded}
      assert w(m, "T1", prop("c", supersedes: "b")) == {:ok, :applied}

      w!(m, "T1", prop("o", scope: {:subject, "s2"}))
      assert w(m, "T1", prop("d", supersedes: "o")) == {:error, :unknown_supersedes}
      assert w(m, "T1", prop("d", supersedes: "absent")) == {:error, :unknown_supersedes}
      assert w(m, "T2", prop("d", supersedes: "c")) == {:error, :unknown_supersedes}

      w!(m, "T1", prop("f"))
      assert forget(m, "T1", "f") == {:ok, :applied}
      assert w(m, "T1", prop("d", supersedes: "f")) == {:error, :unknown_supersedes}

      # Forgetting a successor does not make its predecessor current again.
      assert forget(m, "T1", "c") == {:ok, :applied}
      assert ids(recall!(m, "T1", [{:subject, "s1"}])) == []
      assert w(m, "T1", prop("e", supersedes: "b")) == {:error, :already_superseded}
    end

    test "two concurrent supersedes of one record behind its lock commit one", %{m: m, p: p} do
      w!(m, "T1", prop("a"))

      results =
        behind_lock(p, "T1", "a", fn ->
          tasks =
            for id <- ["b1", "b2"],
                do: Task.async(fn -> w(m, "T1", prop(id, supersedes: "a")) end)

          wait_until(fn -> waiting(p, "T1", "a") == 2 end)
          tasks
        end)

      assert Enum.sort(results) == [{:error, :already_superseded}, {:ok, :applied}]
      assert [_] = ids(recall!(m, "T1", [{:subject, "s1"}]))

      assert truth(p, "SELECT count(*) FROM \"#{p}\".#{@rec} WHERE supersedes = 'a'") == [[1]]
    end
  end

  # ── 4 ───────────────────────────────────────────────────────────────────

  describe "4 recall" do
    test "scope, kind, expiry at now_ms, order and the bounds", %{m: m} do
      w!(m, "T1", prop("old", written_at_ms: 1000))
      w!(m, "T1", prop("pref", kind: :preference, written_at_ms: 1500))
      w!(m, "T1", prop("tb", written_at_ms: 2000))
      w!(m, "T1", prop("ta", written_at_ms: 2000))
      w!(m, "T1", prop("tB", written_at_ms: 2000))
      w!(m, "T1", prop("exp", written_at_ms: 3000, expires_at_ms: 5000))
      w!(m, "T1", prop("live", written_at_ms: 3000, expires_at_ms: 5001))
      w!(m, "T1", prop("other", scope: {:subject, "s2"}, written_at_ms: 4000))
      w!(m, "T1", prop("gone", written_at_ms: 4000))
      {:ok, :applied} = forget(m, "T1", "gone")
      w!(m, "T1", prop("succ", supersedes: "old", written_at_ms: 900))

      # Newest first; a written_at_ms tie broken by memory_id bytes ("B" < "a" < "b").
      all = ["live", "tB", "ta", "tb", "pref", "succ"]
      assert %{more: false} = r = recall!(m, "T1", [{:subject, "s1"}])
      assert ids(r) == all
      assert Enum.map(r.entries, & &1.updated_at) == [3000, 2000, 2000, 2000, 1500, 900]

      # expires_at_ms equal to now_ms is expired; one more is current.
      assert "exp" in ids(recall!(m, "T1", [{:subject, "s1"}], now_ms: 4999))
      assert ids(recall!(m, "T1", [{:subject, "s1"}], now_ms: 5001)) -- all == []
      refute "live" in ids(recall!(m, "T1", [{:subject, "s1"}], now_ms: 5001))

      assert ids(recall!(m, "T1", [{:subject, "s1"}], kinds: [:preference])) == ["pref"]
      assert ids(recall!(m, "T1", [{:subject, "s1"}], kinds: [:summary])) == []
      assert ids(recall!(m, "T1", [{:subject, "s2"}])) == ["other"]

      assert %{entries: [%{candidate: %{item_id: "live"}}], more: true} =
               recall!(m, "T1", [{:subject, "s1"}], max_records: 1)

      assert %{more: false} = r = recall!(m, "T1", [{:subject, "s1"}], max_records: 6)
      assert length(r.entries) == 6
      assert %{more: true} = recall!(m, "T1", [{:subject, "s1"}], max_records: 5)

      # max_bytes at the edge: the sum of the first three fits exactly; the fourth passes it.
      size = fn id -> byte_size("content of " <> id) end
      edge = size.("live") + size.("tB") + size.("ta")
      assert %{more: true} = r = recall!(m, "T1", [{:subject, "s1"}], max_bytes: edge)
      assert ids(r) == ["live", "tB", "ta"]
      assert %{more: true} = r = recall!(m, "T1", [{:subject, "s1"}], max_bytes: edge - 1)
      assert ids(r) == ["live", "tB"]
      total = Enum.sum(Enum.map(all, size))
      assert %{more: false} = r = recall!(m, "T1", [{:subject, "s1"}], max_bytes: total)
      assert ids(r) == all
      assert %{entries: [], more: true} = recall!(m, "T1", [{:subject, "s1"}], max_bytes: 1)
    end

    test "max_records 256 returns 256 records and more when one more exists", %{m: m} do
      for n <- 1..257, do: w!(m, "T1", prop("m" <> String.pad_leading("#{n}", 3, "0")))

      assert %{more: true} = r = recall!(m, "T1", [{:subject, "s1"}], max_records: 256)
      assert length(r.entries) == 256
      assert hd(ids(r)) == "m001"

      {:ok, :applied} = forget(m, "T1", "m257")
      assert %{more: false} = r = recall!(m, "T1", [{:subject, "s1"}], max_records: 256)
      assert length(r.entries) == 256
    end

    test "request bounds at both edges", %{m: m} do
      w!(m, "T1", prop("m1"))
      ok = fn changes -> match?({:ok, _}, MR.recall(m, "T1", req([{:subject, "s1"}], changes))) end
      scopes = fn n -> for i <- 1..n, do: {:space, "sp#{i}"} end

      for {changes, expected} <- [
            {%{max_records: 0}, false},
            {%{max_records: 1}, true},
            {%{max_records: 256}, true},
            {%{max_records: 257}, false},
            {%{max_bytes: 0}, false},
            {%{max_bytes: 1}, true},
            {%{max_bytes: 1_048_576}, true},
            {%{max_bytes: 1_048_577}, false},
            {%{now_ms: -1}, false},
            {%{now_ms: 0}, true},
            {%{now_ms: @max_time}, true},
            {%{now_ms: @max_time + 1}, false},
            {%{checked_at: -1}, false},
            {%{checked_at: 0}, true},
            {%{checked_at: @max_time}, true},
            {%{checked_at: @max_time + 1}, false},
            {%{scopes: []}, false},
            {%{scopes: scopes.(1)}, true},
            {%{scopes: scopes.(16)}, true},
            {%{scopes: scopes.(17)}, false},
            {%{scopes: [{:tenant}, {:tenant}]}, false},
            {%{scopes: [{:conversation, "c"}]}, false},
            {%{scopes: [{:space, ""}]}, false},
            {%{kinds: []}, false},
            {%{kinds: [:fact]}, true},
            {%{kinds: @kinds}, true},
            {%{kinds: [:fact, :fact]}, false},
            {%{kinds: [:note]}, false},
            {%{kinds: @kinds ++ [:fact]}, false},
            {%{principal: ""}, false},
            {%{principal: "p"}, true},
            {%{principal: String.duplicate("p", 128)}, true},
            {%{principal: String.duplicate("p", 129)}, false},
            {%{extra: 1}, false}
          ],
          do: assert(ok.(changes) == expected, inspect(changes))

      assert MR.recall(m, "T1", Map.delete(req([{:tenant}]), :now_ms)) == {:error, :invalid}
    end
  end

  # ── 5 ───────────────────────────────────────────────────────────────────

  test "5 mixed scopes and kinds return exactly the named scopes and kinds", %{m: m} do
    scopes = [
      {:tenant},
      {:space, "x"},
      {:space, "y"},
      {:subject, "x"},
      {:subject, "s2"},
      {:bot, "x"},
      {:bot, "b2"}
    ]

    for {scope, i} <- Enum.with_index(scopes), kind <- @kinds do
      w!(m, "T1", prop("#{i}-#{kind}", scope: scope, kind: kind, written_at_ms: 1000 + i))
    end

    # A superseded record of a named scope and kind is not current.
    w!(m, "T1", prop("3-fact-2", scope: {:subject, "x"}, supersedes: "3-fact", written_at_ms: 2000))

    r = recall!(m, "T1", [{:subject, "x"}, {:tenant}], kinds: [:fact, :preference])

    assert Enum.map(r.entries, &{&1.candidate.item_id, &1.scope, &1.kind}) == [
             {"3-fact-2", {:subject, "x"}, :fact},
             {"3-preference", {:subject, "x"}, :preference},
             {"0-fact", {:tenant}, :fact},
             {"0-preference", {:tenant}, :preference}
           ]

    assert r.more == false

    for scope <- scopes,
        do: assert(Enum.all?(recall!(m, "T1", [scope]).entries, &(&1.scope == scope)))

    assert length(recall!(m, "T1", [{:space, "x"}]).entries) == 3
    assert length(recall!(m, "T1", [{:bot, "x"}]).entries) == 3
  end

  # ── 6 ───────────────────────────────────────────────────────────────────

  test "6 forget deletes content and provenance and keeps a tombstone", %{m: m, p: p} do
    secret = "the user's private preference"
    w!(m, "T1", prop("m1", content: marked(secret), provenance: [{:person, "person-secret"}]))
    w!(m, "T1", prop("m2", supersedes: nil))
    w!(m, "T1", prop("m3", supersedes: "m2"))

    assert forget(m, "T1", "m1") == {:ok, :applied}

    records = direct("T1", ~s(SELECT * FROM "#{p}".#{@rec}))
    tombstones = direct("T1", ~s(SELECT * FROM "#{p}".#{@tomb}))
    everything = inspect({records, tombstones}, limit: :infinity, printable_limit: :infinity)

    refute everything =~ secret
    refute everything =~ "person-secret"
    assert everything =~ "content of m2"
    assert length(records) == 2

    assert direct(
             "T1",
             ~s(SELECT memory_id, scope_kind, scope_id, supersedes, forgotten_at_ms, actor_ref, reason FROM "#{p}".#{@tomb})
           ) == [["m1", "subject", "s1", nil, 9000, "ops-1", "user_request"]]

    # Forgetting a successor keeps its supersedes on the tombstone.
    assert forget(m, "T1", "m3") == {:ok, :applied}

    assert direct("T1", ~s(SELECT memory_id, supersedes FROM "#{p}".#{@tomb} ORDER BY 1)) ==
             [["m1", nil], ["m3", "m2"]]

    # The first tombstone stays on a repeat.
    assert forget(m, "T1", "m1", "other_reason") == {:ok, :duplicate}

    assert direct("T1", ~s(SELECT reason FROM "#{p}".#{@tomb} WHERE memory_id = 'm1')) == [
             ["user_request"]
           ]

    assert w(m, "T1", prop("m1", content: marked(secret), provenance: [{:person, "person-secret"}])) ==
             {:error, :forgotten}

    assert w(m, "T1", prop("m1")) == {:error, :forgotten}
    assert forget(m, "T1", "absent") == {:error, :unknown_memory}
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == []
  end

  # ── 7 ───────────────────────────────────────────────────────────────────

  describe "7 write against forget and erase" do
    test "forget queued first: the write is forgotten", %{m: m, p: p} do
      x = prop("m1")
      w!(m, "T1", x)

      queued(p, "T1", "m1", [fn -> forget(m, "T1", "m1") end, fn -> w(m, "T1", x) end], [
        {:ok, :applied},
        {:error, :forgotten}
      ])

      assert_buried(p, "m1")
    end

    test "write queued first: the write is duplicate, then the forget applies", %{m: m, p: p} do
      x = prop("m1")
      w!(m, "T1", x)

      queued(p, "T1", "m1", [fn -> w(m, "T1", x) end, fn -> forget(m, "T1", "m1") end], [
        {:ok, :duplicate},
        {:ok, :applied}
      ])

      assert_buried(p, "m1")
    end

    test "erase queued first: the write is forgotten", %{m: m, p: p} do
      x = prop("m1")
      w!(m, "T1", x)

      queued(p, "T1", "m1", [fn -> erase(m, "T1", "s1", nil) end, fn -> w(m, "T1", x) end], [
        {:ok, %{forgotten: ["m1"], cursor: nil}},
        {:error, :forgotten}
      ])

      assert_buried(p, "m1")
    end

    test "write queued first: the write is duplicate, then erase forgets it", %{m: m, p: p} do
      x = prop("m1")
      w!(m, "T1", x)

      queued(p, "T1", "m1", [fn -> w(m, "T1", x) end, fn -> erase(m, "T1", "s1", nil) end], [
        {:ok, :duplicate},
        {:ok, %{forgotten: ["m1"], cursor: nil}}
      ])

      assert_buried(p, "m1")
    end

    test "two calls that list one pair of IDs in opposite orders take their locks in key order",
         %{m: m, p: p} do
      # A repeated write of "b" locks [b, a] (its ID, then its predecessor); erase_subject/3
      # over s1 locks its batch [a, b]. Another connection holds the higher of the two keys,
      # one call queues first and the other second, once in each order (one tenant each).
      # With both calls taking keys in ascending order, the first holds the lower key and the
      # second waits for it. A call that takes its keys in another order lists the held key
      # first in one of the two runs; then it waits for that key holding nothing while the
      # other call takes the lower one: a deadlock that PostgreSQL ends as :unavailable. The
      # second tenant is chosen so that the higher key is on the same ID in both runs, so
      # every run covers both cases.
      erased = {:ok, %{forgotten: ["a", "b"], cursor: nil}}
      high = fn tenant -> Enum.max_by(["a", "b"], &key(p, tenant, &1)) end
      second = Enum.find(Enum.map(2..64, &"T#{&1}"), &(high.(&1) == high.("T1")))

      for {tenant, order, expected} <- [
            {"T1", [:write, :erase], [{:ok, :duplicate}, erased]},
            {second, [:erase, :write], [erased, {:error, :forgotten}]}
          ] do
        w!(m, tenant, prop("a"))
        b = prop("b", supersedes: "a")
        w!(m, tenant, b)
        call = %{write: fn -> w(m, tenant, b) end, erase: fn -> erase(m, tenant, "s1", nil) end}
        both = fn -> waiting(p, tenant, "a") + waiting(p, tenant, "b") end

        results =
          behind_lock(p, tenant, high.(tenant), fn ->
            [first, second] = order
            t1 = Task.async(call[first])
            wait_until(fn -> both.() == 1 end)
            t2 = Task.async(call[second])
            wait_until(fn -> both.() == 2 end)
            [t1, t2]
          end)

        assert {tenant, order, results} == {tenant, order, expected}

        for id <- ["a", "b"] do
          sql = &"SELECT count(*) FROM \"#{p}\".#{&1} WHERE memory_id = '#{id}'"
          assert direct(tenant, sql.(@rec)) == [[0]]
          assert direct(tenant, sql.(@tomb)) == [[1]]
        end
      end
    end

    test "a new record written after erase read its batch stays until a repeat", %{m: m, p: p} do
      w!(m, "T1", prop("m1"))

      [erased] =
        behind_lock(p, "T1", "m1", fn ->
          task = Task.async(fn -> erase(m, "T1", "s1", nil) end)
          wait_until(fn -> waiting(p, "T1", "m1") == 1 end)
          assert w(m, "T1", prop("m2")) == {:ok, :applied}
          [task]
        end)

      assert erased == {:ok, %{forgotten: ["m1"], cursor: nil}}
      assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["m2"]
      assert erase(m, "T1", "s1", nil) == {:ok, %{forgotten: ["m1", "m2"], cursor: nil}}
      assert ids(recall!(m, "T1", [{:subject, "s1"}])) == []
    end
  end

  defp assert_buried(p, id) do
    assert direct("T1", "SELECT count(*) FROM \"#{p}\".#{@rec} WHERE memory_id = '#{id}'") == [[0]]
    assert direct("T1", "SELECT count(*) FROM \"#{p}\".#{@tomb} WHERE memory_id = '#{id}'") == [[1]]
  end

  # ── 8 ───────────────────────────────────────────────────────────────────

  test "8 erase walks resumable batches of one subject only", %{m: m, p: p} do
    for id <- ["e", "a", "d", "b", "c"], do: w!(m, "T1", prop("s1-" <> id))
    w!(m, "T1", prop("s2-a", scope: {:subject, "s2"}))
    w!(m, "T1", prop("s1-space", scope: {:space, "s1"}))
    w!(m, "T1", prop("s1-bot", scope: {:bot, "s1"}))
    w!(m, "T2", prop("s1-z"))

    batches = [
      {:ok, %{forgotten: ["s1-a", "s1-b"], cursor: "s1-b"}},
      {:ok, %{forgotten: ["s1-c", "s1-d"], cursor: "s1-d"}},
      {:ok, %{forgotten: ["s1-e"], cursor: nil}}
    ]

    # A stop after the first batch, then a repeat from cursor nil returns the same batches.
    assert erase(m, "T1", "s1", nil, 2) == hd(batches)
    assert walk(m, nil, []) == batches

    assert direct("T1", ~s(SELECT memory_id, reason FROM "#{p}".#{@tomb} ORDER BY 1)) ==
             for(id <- ~w(a b c d e), do: ["s1-" <> id, "subject_erasure"])

    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == []
    assert ids(recall!(m, "T1", [{:subject, "s2"}])) == ["s2-a"]
    assert ids(recall!(m, "T1", [{:space, "s1"}, {:bot, "s1"}])) == ["s1-bot", "s1-space"]
    assert ids(recall!(m, "T2", [{:subject, "s1"}])) == ["s1-z"]

    assert erase(m, "T1", "nobody", nil, 2) == {:ok, %{forgotten: [], cursor: nil}}
    assert erase(m, "T1", "s1", "s1-e", 2) == {:ok, %{forgotten: [], cursor: nil}}
  end

  test "8 an erase batch reads at most max_batch + 1 rows of each table", %{m: m, p: p} do
    # 1,000 records and 1,000 tombstones of s1 and 1,000 records of s2, written by the owner.
    {:ok, _} =
      TI.transact(AdminRepo, %{tenant: "T1"}, fn ->
        for {table, subject, prefix} <- [{@rec, "s1", "r"}, {@tomb, "s1", "t"}, {@rec, "s2", "o"}] do
          columns =
            if table == @rec,
              do:
                "kind, schema_id, schema_version, sources, trust, max_bytes, content, provenance_kinds, provenance_ids, written_by, writer_kind, written_at_ms, digest",
              else: "forgotten_at_ms, actor_ref, reason"

          values =
            if table == @rec,
              do:
                "'fact', 'elzoo.untrusted-content.marked', 1, '{a}', 'untrusted', 4096, 'c', '{run}', '{r}', 'w', 'agent', 1, 'd'",
              else: "1, 'ops', 'r'"

          Harness.query!(
            AdminRepo,
            "INSERT INTO \"#{p}\".#{table} (tenant, memory_id, scope_kind, scope_id, #{columns}) SELECT 'T1', $1 || lpad(n::text, 4, '0'), 'subject', $2, #{values} FROM generate_series(1, 1000) n",
            [prefix, subject]
          )
        end

        {:ok, :inserted}
      end)

    for t <- [@rec, @tomb], do: Harness.query!(AdminRepo, "ANALYZE \"#{p}\".#{t}")

    handler = "elzoo-memory-record-plan-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:elzoo, :memory_record, :app_repo, :query],
      &__MODULE__.handle_statement/4,
      self()
    )

    try do
      # The first batch, a batch from the middle of the records and one past the records,
      # where only tombstones follow.
      for cursor <- [nil, "r0500", "r1000"] do
        flush_statements()
        assert {:ok, %{forgotten: [_, _]}} = erase(m, "T1", "s1", cursor, 2)

        [{sql, params}] =
          for {sql, params} <- received_statements([]), sql =~ "UNION", do: {sql, params}

        # The plan that PostgreSQL chooses for the statement and its parameters on this
        # fixture; other plans are a stated limit (README, Limits).
        {:ok, [[plan]]} =
          TI.transact(AppRepo, %{tenant: "T1"}, fn ->
            {:ok,
             SQL.query!(AppRepo, "EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params, log: false).rows}
          end)

        plan = if is_binary(plan), do: Jason.decode!(plan), else: plan
        nodes = scans(hd(plan)["Plan"])

        # Each table is read by one index scan that reads at most max_batch + 1 = 3 rows,
        # counting the rows a filter or recheck discards, and the cursor is part of its
        # Index Cond, so the scan starts after the cursor instead of skipping up to it.
        assert Enum.sort(Enum.map(nodes, & &1.table)) == [@rec, @tomb], inspect({cursor, nodes})

        for n <- nodes do
          assert n.type in ["Index Scan", "Index Only Scan"], inspect({cursor, n})
          assert n.read <= 3, inspect({cursor, n})
          if cursor, do: assert(n.cond =~ "memory_id >", inspect({cursor, n}))
        end
      end
    after
      :telemetry.detach(handler)
    end
  end

  def handle_statement(_event, _measurements, meta, parent),
    do: send(parent, {:statement, meta.query, meta.params})

  defp flush_statements do
    receive do
      {:statement, _, _} -> flush_statements()
    after
      0 -> :ok
    end
  end

  defp received_statements(acc) do
    receive do
      {:statement, sql, params} -> received_statements([{sql, params} | acc])
    after
      0 -> acc
    end
  end

  # The scan nodes of the Piece tables in an EXPLAIN ANALYZE plan, by table: each node's type,
  # its Index Cond and the rows it read, those it returned plus those its filter or index
  # recheck discarded, over all loops. A bitmap index scan names only its index, whose name
  # starts with its table's.
  defp scans(node) do
    table =
      Enum.find([@rec, @tomb], fn t ->
        node["Relation Name"] == t or String.starts_with?(node["Index Name"] || "", t <> "_")
      end)

    read =
      (node["Actual Rows"] + (node["Rows Removed by Filter"] || 0) +
         (node["Rows Removed by Index Recheck"] || 0)) * node["Actual Loops"]

    own =
      if table,
        do: [
          %{
            table: table,
            type: node["Node Type"],
            cond: node["Index Cond"] || "",
            filter: node["Filter"],
            read: read
          }
        ],
        else: []

    own ++ Enum.flat_map(Map.get(node, "Plans", []), &scans/1)
  end

  defp walk(m, cursor, acc) do
    {:ok, %{cursor: next}} = result = erase(m, "T1", "s1", cursor, 2)
    if next == nil, do: Enum.reverse([result | acc]), else: walk(m, next, [result | acc])
  end

  # ── 9 ───────────────────────────────────────────────────────────────────

  test "9 the marked value survives a round trip", %{m: m} do
    for {trust, id} <- [{"untrusted", "u"}, {"derived", "d"}] do
      content = marked("café \u0000 #{trust}", trust, 64)
      w!(m, "T1", prop(id, content: content))

      [entry] =
        recall!(m, "T1", [{:subject, "s1"}]).entries |> Enum.filter(&(&1.candidate.item_id == id))

      assert entry.marked == UC.encode(content)
      assert UC.decode(entry.marked) == {:ok, content}
      assert entry.candidate.content == UC.encode(content)["content"]
    end

    assert w(m, "T1", prop("e0", content: marked(""))) == {:error, :invalid}

    assert w(
             m,
             "T1",
             prop("e4097", content: marked(String.duplicate("a", 4097), "untrusted", 8192))
           ) ==
             {:error, :invalid}

    assert w(m, "T1", prop("e1", content: marked("a"))) == {:ok, :applied}

    assert w(m, "T1", prop("e4096", content: marked(String.duplicate("a", 4096)))) ==
             {:ok, :applied}

    for bad <- [UC.encode(marked("a")), {:UntrustedContent, %{}}, "text", nil],
        do: assert(w(m, "T1", prop("bad", content: bad)) == {:error, :invalid})
  end

  # ── 10 ──────────────────────────────────────────────────────────────────

  test "10 completed candidates pass context selection and a denied check vetoes", %{m: m} do
    w!(m, "T1", prop("keep", written_at_ms: 2000))
    w!(m, "T1", prop("deny", scope: {:space, "team"}, written_at_ms: 1000))
    r = recall!(m, "T1", [{:subject, "s1"}, {:space, "team"}])

    candidates =
      for e <- r.entries,
          do: Map.merge(e.candidate, %{estimate: byte_size(e.candidate.content), priority: 0})

    # The host's own current reading: the reader may not read the team space.
    nodes =
      for e <- r.entries do
        check =
          e.node
          |> Map.take([:item_id, :version, :tenant, :source, :content_hash])
          |> Map.merge(%{
            principal: "reader",
            checked_at: 5000,
            result: if(e.scope == {:space, "team"}, do: :denied, else: :allowed)
          })

        %{e.node | check: check}
      end

    window = %{
      provider_id: "anthropic",
      model_id: "model-a",
      size: 100_000,
      unit: :bytes,
      estimator_id: "bytes",
      estimator_version: 1
    }

    context = %{
      principal: "reader",
      tenant: "T1",
      now: 5000,
      snapshot_at: 5000,
      window: window,
      windows: [window],
      reservations: [],
      policy: %{
        max_age: 100,
        allow_derived: false,
        priority: :input,
        recency: :input,
        max_selected_count: 10,
        max_selected_bytes: 100_000
      },
      provenance: nodes
    }

    assert {:ok, %{selected: [selected], dropped: [dropped]}} =
             Elzoo.ContextSelection.select(%{candidates: candidates}, context)

    assert selected.item_id == "keep"
    assert %{item_id: "deny", reason: :access_denied} = dropped

    # With every check allowed, both pass.
    allowed = for n <- nodes, do: put_in(n, [:check, :result], :allowed)

    assert {:ok, %{selected: [_, _], dropped: []}} =
             Elzoo.ContextSelection.select(%{candidates: candidates}, %{
               context
               | provenance: allowed
             })
  end

  # ── 11 ──────────────────────────────────────────────────────────────────

  test "11 row security as the application role", %{m: m, p: p, role: role} do
    assert [[^role]] = Harness.query!(AppRepo, "SELECT current_user").rows

    for t <- [@rec, @tomb, @cur],
        do:
          assert(
            TI.verify(AppRepo, {p, t}, prefix: p, tenant_column: "tenant", space_column: nil) == :ok
          )

    w!(m, "T2", prop("t2-1"))
    w!(m, "T2", prop("t2-2"))
    w!(m, "T1", prop("t1-1"))
    assert w(m, "T1", prop("t1-2", supersedes: "t1-1")) == {:ok, :applied}

    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["t1-2"]
    assert forget(m, "T1", "t2-1") == {:error, :unknown_memory}
    assert erase(m, "T1", "s1", nil) == {:ok, %{forgotten: ["t1-1", "t1-2"], cursor: nil}}
    assert ids(recall!(m, "T2", [{:subject, "s1"}])) == ["t2-1", "t2-2"]
    assert forget(m, "T2", "t2-1") == {:ok, :applied}

    insert = fn table, sql ->
      TI.transact(AppRepo, %{tenant: "T1"}, fn ->
        SQL.query(AppRepo, ~s(INSERT INTO "#{p}".#{table} #{sql}), [], log: false)
      end)
    end

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             insert.(
               @rec,
               "(tenant, memory_id, scope_kind, scope_id, kind, schema_id, schema_version, sources, trust, max_bytes, content, provenance_kinds, provenance_ids, written_by, writer_kind, written_at_ms, digest) VALUES ('T2', 'x', 'tenant', '', 'fact', 's', 1, '{a}', 'untrusted', 1, 'a', '{run}', '{r}', 'w', 'agent', 1, 'd')"
             )

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             insert.(
               @tomb,
               "(tenant, memory_id, scope_kind, scope_id, forgotten_at_ms, actor_ref, reason) VALUES ('T2', 'x', 'tenant', '', 1, 'a', 'r')"
             )

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             insert.(
               @cur,
               "(tenant, memory_id, scope_kind, scope_id, kind, written_at_ms) VALUES ('T2', 'x', 'tenant', '', 'fact', 1)"
             )

    # No T2 current row is visible under T1.
    assert direct("T1", ~s(SELECT DISTINCT tenant FROM "#{p}".#{@cur})) == []
    assert direct("T2", ~s(SELECT DISTINCT tenant FROM "#{p}".#{@cur})) == [["T2"]]

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             TI.transact(AppRepo, %{tenant: "T2"}, fn ->
               SQL.query(AppRepo, ~s(UPDATE "#{p}".#{@rec} SET kind = 'summary'), [], log: false)
             end)

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             TI.transact(AppRepo, %{tenant: "T2"}, fn ->
               SQL.query(AppRepo, ~s(DELETE FROM "#{p}".#{@tomb}), [], log: false)
             end)

    # Outside a scope, nothing is visible.
    assert Harness.query!(AppRepo, "SELECT count(*) FROM \"#{p}\".#{@rec}").rows == [[0]]
    assert truth(p, ~s(SELECT tenant, memory_id FROM "#{p}".#{@rec})) == [["T2", "t2-2"]]
  end

  # ── 12 ──────────────────────────────────────────────────────────────────

  # A search_path that names a schema with its own current_setting(text) ahead of pg_catalog:
  # inside a REPEATABLE READ transaction the unqualified call reads that schema's answer. The
  # isolation check reads pg_catalog.current_setting and still refuses the write.
  test "12 a current_setting ahead of pg_catalog does not pass the isolation check", %{
    p: p,
    role: role
  } do
    shadow = "elzoo_shadow_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    Harness.query!(AdminRepo, ~s(CREATE SCHEMA "#{shadow}"))
    on_exit(fn -> Harness.query!(AdminRepo, ~s(DROP SCHEMA "#{shadow}" CASCADE)) end)

    Harness.query!(
      AdminRepo,
      ~s|CREATE FUNCTION "#{shadow}".current_setting(text) RETURNS text LANGUAGE sql AS $$SELECT 'read committed'::text$$|
    )

    Harness.query!(AdminRepo, ~s(GRANT USAGE ON SCHEMA "#{shadow}" TO "#{role}"))

    Harness.start!(ShadowRepo,
      pool_size: 1,
      parameters: [search_path: ~s("#{shadow}", pg_catalog)],
      after_connect:
        {Harness, :connect, [role, ["SET default_transaction_isolation = 'repeatable read'"]]}
    )

    levels =
      "SELECT current_setting('transaction_isolation'), pg_catalog.current_setting('transaction_isolation')"

    # The control: the shadow answers the unqualified call; the level is REPEATABLE READ.
    assert {:ok, [["read committed", "repeatable read"]]} =
             ShadowRepo.transaction(fn -> Harness.query!(ShadowRepo, levels).rows end)

    sr = MR.new(repo: ShadowRepo, prefix: p)
    assert w(sr, "T1", prop("m1")) == {:error, :isolation}
    assert truth(p, ~s(SELECT memory_id FROM "#{p}".#{@rec})) == []
  end

  test "12 a caller transaction and a repeatable read Repo are refused", %{m: m, p: p} do
    w!(m, "T1", prop("m1"))
    handler = "elzoo-memory-record-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:elzoo, :memory_record, :app_repo, :query],
      &__MODULE__.handle_query/4,
      self()
    )

    try do
      {:ok, results} =
        AppRepo.transact(fn ->
          flush_queries()

          results = [
            w(m, "T1", prop("m2")),
            MR.recall(m, "T1", req([{:subject, "s1"}])),
            forget(m, "T1", "m1"),
            erase(m, "T1", "s1", nil),
            purge(m, "T1", 1, 1)
          ]

          refute_received {:query, _}
          {:ok, results}
        end)

      assert results == List.duplicate({:error, :in_transaction}, 5)

      # Invalid calls make no query either.
      flush_queries()
      assert w(m, "T1", prop("")) == {:error, :invalid}
      assert MR.recall(m, "T1", req([])) == {:error, :invalid}
      assert MR.write(m, "T1", prop("m9"), %{policy: %{}}) == {:error, :denied}
      refute_received {:query, _}
    after
      :telemetry.detach(handler)
    end

    rr = MR.new(repo: RepeatableRepo, prefix: p)
    assert w(rr, "T1", prop("m2")) == {:error, :isolation}
    assert forget(rr, "T1", "m1") == {:error, :isolation}
    assert erase(rr, "T1", "s1", nil) == {:error, :isolation}
    assert {:ok, %{entries: [_]}} = MR.recall(rr, "T1", req([{:subject, "s1"}]))

    assert truth(p, ~s(SELECT memory_id FROM "#{p}".#{@rec})) == [["m1"]]
    assert truth(p, "SELECT count(*) FROM \"#{p}\".#{@tomb}") == [[0]]

    # A missing schema is unavailable.
    missing = MR.new(repo: AppRepo, prefix: "elz332_missing")
    assert w(missing, "T1", prop("m1")) == {:error, :unavailable}
    assert MR.recall(missing, "T1", req([{:tenant}])) == {:error, :unavailable}
    assert forget(missing, "T1", "m1") == {:error, :unavailable}
    assert erase(missing, "T1", "s1", nil) == {:error, :unavailable}
    assert purge(missing, "T1", 1, 1) == {:error, :unavailable}
  end

  def handle_query(_event, _measurements, meta, parent), do: send(parent, {:query, meta.query})

  defp flush_queries do
    receive do
      {:query, _} -> flush_queries()
    after
      0 -> :ok
    end
  end

  # ── 13 ──────────────────────────────────────────────────────────────────

  test "13 bounds at their edges", %{m: m} do
    t = fn n -> String.duplicate("a", n) end
    bad_texts = ["", t.(129), <<0xFF>>, "a\u0007", "a\u0085", 1, nil]
    good_texts = [t.(1), t.(128), "é"]
    ok? = fn p -> MR.digest("T1", p) != {:error, :invalid} end

    erase_with = fn changes ->
      MR.erase_subject(
        m,
        "T1",
        Map.merge(
          %{subject: "s1", actor_ref: "ops", forgotten_at_ms: 1, cursor: nil, max_batch: 1},
          changes
        )
      )
    end

    forget_actor = fn v ->
      MR.forget(m, "T1", %{memory_id: "m", actor_ref: v, reason: "r", forgotten_at_ms: 1})
    end

    for field <- [:memory_id, :written_by] do
      for v <- bad_texts, do: refute(ok?.(prop("m", %{field => v})), inspect({field, v}))
      for v <- good_texts, do: assert(ok?.(prop("m", %{field => v})), inspect({field, v}))
    end

    # nil is a valid supersedes and cursor ("none"), checked apart.
    for v <- bad_texts -- [nil], do: refute(ok?.(prop("m", supersedes: v)))
    for v <- bad_texts -- [nil], do: assert(erase(m, "T1", "s1", v) == {:error, :invalid})

    for v <- bad_texts do
      refute ok?.(prop("m", scope: {:subject, v}))
      refute ok?.(prop("m", provenance: [{:run, v}]))
      assert MR.digest(v, prop("m")) == {:error, :invalid}
      assert forget(m, v, "m") == {:error, :invalid}

      assert forget_actor.(v) == {:error, :invalid}
      assert erase(m, "T1", v, nil) == {:error, :invalid}
      assert erase_with.(%{actor_ref: v}) == {:error, :invalid}
      assert MR.recall(m, "T1", req([{:tenant}], principal: v)) == {:error, :invalid}
    end

    # Every text field accepts 1 and 128 bytes and a multibyte character.
    for v <- good_texts do
      for kind <- [:space, :subject, :bot], do: assert(ok?.(prop("m", scope: {kind, v})))
      assert ok?.(prop("m", provenance: [{:artifact, v}]))
      assert ok?.(prop("m", supersedes: v))
      assert MR.digest(v, prop("m")) |> elem(0) == :ok
      assert forget_actor.(v) == {:error, :unknown_memory}
      assert forget(m, "T1", v) == {:error, :unknown_memory}
      assert erase_with.(%{subject: v}) == {:ok, %{forgotten: [], cursor: nil}}
      assert erase_with.(%{actor_ref: v}) == {:ok, %{forgotten: [], cursor: nil}}
      assert erase_with.(%{cursor: v}) == {:ok, %{forgotten: [], cursor: nil}}
      assert {:ok, _} = MR.recall(m, "T1", req([{:tenant}], principal: v))
    end

    assert ok?.(prop("m", scope: {:tenant}))
    refute ok?.(prop("m", scope: {:tenant, "x"}))
    refute ok?.(prop("m", scope: {:conversation, "c"}))
    refute ok?.(prop("m", scope: :tenant))
    refute ok?.(prop("m", kind: :note))
    refute ok?.(prop("m", writer_kind: :model))
    refute ok?.(prop("m", supersedes: "m"))
    refute ok?.(prop("m", provenance: [{:tool, "x"}]))
    refute ok?.(prop("m", provenance: [{:run, "x"}, {:run, "x"}]))
    refute ok?.(prop("m", provenance: []))
    refute ok?.(prop("m", provenance: [:run]))
    assert ok?.(prop("m", provenance: [{:person, "p"}]))
    assert ok?.(prop("m", provenance: for(i <- 1..16, do: {:run, "r#{i}"})))
    refute ok?.(prop("m", provenance: for(i <- 1..17, do: {:run, "r#{i}"})))
    refute ok?.(Map.put(prop("m"), :extra, 1))
    refute ok?.(Map.delete(prop("m"), :supersedes))

    for field <- [:written_at_ms, :expires_at_ms] do
      refute ok?.(prop("m", %{field => -1}))
      refute ok?.(prop("m", %{field => @max_time + 1}))
      refute ok?.(prop("m", %{field => 1.0}))
      assert ok?.(prop("m", %{field => 0}))
      assert ok?.(prop("m", %{field => @max_time}))
    end

    forget_req = fn changes ->
      Map.merge(%{memory_id: "m", actor_ref: "ops", reason: "r", forgotten_at_ms: 1}, changes)
    end

    for {changes, valid} <- [
          {%{reason: String.duplicate("r", 64)}, true},
          {%{reason: String.duplicate("r", 65)}, false},
          {%{reason: "Capital"}, false},
          {%{reason: ""}, false},
          {%{reason: "a b"}, false},
          {%{reason: "a_z.0:9-"}, true},
          {%{forgotten_at_ms: -1}, false},
          {%{forgotten_at_ms: @max_time + 1}, false},
          {%{forgotten_at_ms: @max_time}, true}
        ] do
      result = MR.forget(m, "T1", forget_req.(changes))

      if valid,
        do: assert(result == {:error, :unknown_memory}),
        else: assert(result == {:error, :invalid})
    end

    erase_req = fn changes ->
      Map.merge(
        %{subject: "s1", actor_ref: "ops", forgotten_at_ms: 1, cursor: nil, max_batch: 1},
        changes
      )
    end

    for {changes, valid} <- [
          {%{max_batch: 0}, false},
          {%{max_batch: 1}, true},
          {%{max_batch: 256}, true},
          {%{max_batch: 257}, false},
          {%{forgotten_at_ms: -1}, false},
          {%{cursor: t.(128)}, true},
          {%{extra: 1}, false}
        ] do
      result = MR.erase_subject(m, "T1", erase_req.(changes))
      if valid, do: assert(match?({:ok, _}, result)), else: assert(result == {:error, :invalid})
    end

    # New, the migration and every function refuse a bad memory value.
    for opts <- [
          [repo: AppRepo],
          [repo: AppRepo, prefix: "Bad"],
          [repo: AppRepo, prefix: "a-b"],
          [repo: nil, prefix: "ok"],
          [repo: AppRepo, prefix: "ok", extra: 1],
          %{repo: AppRepo, prefix: "ok"}
        ],
        do: assert_raise(ArgumentError, @message, fn -> MR.new(opts) end)

    for prefix <- ["Bad", "a-b", "", nil, :atom, String.duplicate("a", 64)],
        do: assert_raise(ArgumentError, @message, fn -> Migration.install(prefix) end)

    # upgrade_current/1 checks the prefix first, before it asks for the migration's Repo (which
    # outside a migration would raise another error).
    for prefix <- ["Bad", "a-b", "", nil, :atom, String.duplicate("a", 64)],
        do: assert_raise(ArgumentError, @message, fn -> Migration.upgrade_current(prefix) end)

    assert w(%{repo: AppRepo, prefix: "ok"}, "T1", prop("m")) == {:error, :invalid}
  end

  # ── digest ──────────────────────────────────────────────────────────────

  test "the digest is SHA-256 of the README encoding and decides duplicates", %{m: m, p: p} do
    x = prop("m1", scope: {:space, "sp"}, expires_at_ms: 7000, supersedes: nil)
    frame = fn items -> for i <- items, into: "", do: <<byte_size(i)::32>> <> i end

    # The neutral map's six keys in byte order; an integer as decimal text, a list framed.
    content =
      frame.(["content", "content of m1"]) <>
        frame.(["max_bytes", "4096"]) <>
        frame.(["schema_id", "elzoo.untrusted-content.marked"]) <>
        frame.(["schema_version", "1"]) <>
        frame.(["sources", frame.(["chat:1", "run:7"])]) <>
        frame.(["trust", "untrusted"])

    fields = [
      {"content", content},
      {"expires_at_ms", "7000"},
      {"kind", "fact"},
      {"memory_id", "m1"},
      {"provenance", frame.([frame.(["run", "run-1"]), frame.(["message", "msg-1"])])},
      {"scope", frame.(["space", "sp"])},
      {"supersedes", ""},
      {"tenant", "T1"},
      {"written_by", "agent-1"},
      {"writer_kind", "agent"}
    ]

    body = for {k, v} <- Enum.sort(fields), into: "", do: frame.([k, v])
    expected = :crypto.hash(:sha256, "elzoo.memory-record.proposal" <> <<0>> <> body)

    assert MR.digest("T1", x) == {:ok, expected}
    assert MR.digest("T1", %{x | written_at_ms: 1}) == {:ok, expected}
    {:ok, :applied} = w(m, "T1", x)
    assert truth(p, ~s(SELECT digest FROM "#{p}".#{@rec})) == [[expected]]

    # Framing: moving bytes between adjacent fields gives another digest.
    {:ok, a} = MR.digest("T1", prop("m1", provenance: [{:run, "ab"}, {:run, "c"}]))
    {:ok, b} = MR.digest("T1", prop("m1", provenance: [{:run, "a"}, {:run, "bc"}]))
    assert a != b
    {:ok, c} = MR.digest("T1", prop("m1", scope: {:tenant}))
    {:ok, d} = MR.digest("T1", prop("m1", scope: {:space, "tenant"}))
    assert c != d

    assert MR.digest("T1", prop("m1", supersedes: nil)) !=
             MR.digest("T1", prop("m1", supersedes: "x"))
  end

  # ── Cure ────────────────────────────────────────────────────────────────

  test "selected Cure laws, a clean audit and the production decisions" do
    source = File.read!(Path.expand("../../cure/elzoo/memory_record.cure", __DIR__))
    roots = Mix.Project.config() |> Keyword.fetch!(:cure_paths) |> Enum.map(&Path.expand/1)
    assert {:ok, _} = Cure.Compiler.compile_and_load(source, source_roots: roots)
    assert {:ok, env} = Cure.Compiler.check_source(source, source_roots: roots)
    audit = Cure.Audit.Ledger.audit_env(env)

    for key <- [:axioms, :holes, :unresolved, :unaudited, :opaque, :not_proven_total],
        do: assert(Map.fetch!(audit, key) == [])

    for law <- [
          :unlisted_denied,
          :deny_never_writes,
          :ask_writes_only_approved,
          :mismatch_never_writes
        ],
        do: assert(source =~ "fn #{law}(")

    cure = :"Cure.Elzoo.MemoryRecord"
    assert apply(cure, :decide, [:MemoryUnlisted]) == :MemoryDenyUnlisted
    assert apply(cure, :decide, [{:MemoryListed, :MemoryAllow}]) == :MemoryAllowed
    assert apply(cure, :decide, [{:MemoryListed, :MemoryAsk}]) == :MemoryAskPolicy
    assert apply(cure, :decide, [{:MemoryListed, :MemoryDeny}]) == :MemoryDenyPolicy

    table = [
      {:MemoryAllowed, :MemoryNoApproval, :MemoryWrite},
      {:MemoryAllowed, :MemoryMatching, :MemoryWrite},
      {:MemoryAllowed, :MemoryMismatching, :MemoryApprovalMismatch},
      {:MemoryAskPolicy, :MemoryNoApproval, :MemoryApprovalRequired},
      {:MemoryAskPolicy, :MemoryMatching, :MemoryWrite},
      {:MemoryAskPolicy, :MemoryMismatching, :MemoryApprovalMismatch},
      {:MemoryDenyPolicy, :MemoryMatching, :MemoryDenied},
      {:MemoryDenyUnlisted, :MemoryMatching, :MemoryDenied}
    ]

    for {d, a, expected} <- table, do: assert(apply(cure, :admit, [d, a]) == expected)
  end

  # ── ELZ-486: bounded recall, purge_expired/3 and the upgrade ──────────────

  defp purge(m, tenant, now_ms, max_batch),
    do: MR.purge_expired(m, tenant, %{now_ms: now_ms, actor_ref: "sweeper", max_batch: max_batch})

  # Every scan node of a plan: table, type, index, Index Cond and the rows read over all loops.
  defp plan_nodes(node) do
    read =
      (node["Actual Rows"] + (node["Rows Removed by Filter"] || 0) +
         (node["Rows Removed by Index Recheck"] || 0)) * node["Actual Loops"]

    own =
      if node["Relation Name"],
        do: [
          %{
            table: node["Relation Name"],
            type: node["Node Type"],
            index: node["Index Name"],
            cond: node["Index Cond"] || "",
            read: read,
            loops: node["Actual Loops"]
          }
        ],
        else: []

    own ++ Enum.flat_map(Map.get(node, "Plans", []), &plan_nodes/1)
  end

  # The recall statement that recall/3 sent, then its EXPLAIN ANALYZE as the application role
  # under the tenant scope.
  defp recall_plan(m, tenant, request) do
    handler = "elzoo-memory-record-recall-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:elzoo, :memory_record, :app_repo, :query],
      &__MODULE__.handle_statement/4,
      self()
    )

    try do
      flush_statements()
      {:ok, result} = MR.recall(m, tenant, request)

      [{sql, params}] =
        for {sql, params} <- received_statements([]), sql =~ "LATERAL", do: {sql, params}

      {:ok, [[plan]]} =
        TI.transact(AppRepo, %{tenant: tenant}, fn ->
          {:ok,
           SQL.query!(AppRepo, "EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params, log: false).rows}
        end)

      plan = if is_binary(plan), do: Jason.decode!(plan), else: plan
      {result, plan_nodes(hd(plan)["Plan"])}
    after
      :telemetry.detach(handler)
    end
  end

  # Rows written by the owner under the tenant scope: n records of `scope_id`, ids
  # `prefix0001`.., written_at_ms from `at`; `supersede: true` makes each supersede the
  # previous one; `expires` sets every expires_at_ms.
  defp bulk!(p, tenant, opts) do
    prefix = Keyword.fetch!(opts, :prefix)
    n = Keyword.fetch!(opts, :n)
    kind = Keyword.get(opts, :kind, "fact")
    scope = Keyword.get(opts, :scope, "s1")
    at = Keyword.get(opts, :at, 1)
    expires = Keyword.get(opts, :expires)

    supersedes =
      if Keyword.get(opts, :supersede),
        do: "CASE WHEN i > 1 THEN $1 || lpad((i - 1)::text, 4, '0') END",
        else: "NULL"

    {:ok, _} =
      TI.transact(AdminRepo, %{tenant: tenant}, fn ->
        Harness.query!(
          AdminRepo,
          """
          INSERT INTO "#{p}".#{@rec} (tenant, memory_id, scope_kind, scope_id, kind, schema_id,
            schema_version, sources, trust, max_bytes, content, provenance_kinds, provenance_ids,
            written_by, writer_kind, written_at_ms, expires_at_ms, supersedes, digest)
          SELECT $2, $1 || lpad(i::text, 4, '0'), 'subject', $3, $4,
                 'elzoo.untrusted-content.marked', 1, '{a}', 'untrusted', 4096, 'c', '{run}',
                 '{r}', 'w', 'agent', $5 + i, $6, #{supersedes}, 'd'
          FROM generate_series(1, $7::int) i ORDER BY i
          """,
          [prefix, tenant, scope, kind, at, expires, n]
        )

        {:ok, :inserted}
      end)
  end

  # s1 of T1: a 1,000-long supersession chain, 1,000 records of another kind, 1,000 expired
  # records newer than everything else and 20 live ones; s2 and T2 as background.
  defp plan_fixture!(p) do
    bulk!(p, "T1", prefix: "c", n: 1000, supersede: true, at: 0)
    bulk!(p, "T1", prefix: "k", n: 1000, kind: "summary", at: 0)
    bulk!(p, "T1", prefix: "x", n: 1000, at: 50_000, expires: 4000)
    bulk!(p, "T1", prefix: "l", n: 20, at: 10_000)
    bulk!(p, "T1", prefix: "o", n: 1000, scope: "s2", at: 0)
    bulk!(p, "T2", prefix: "t", n: 1000, at: 0)

    # The base schema has no current table.
    for [t] <-
          Harness.query!(AdminRepo, "SELECT tablename FROM pg_tables WHERE schemaname = $1", [p]).rows,
        do: Harness.query!(AdminRepo, ~s(ANALYZE "#{p}"."#{t}"))
  end

  # The base revision's recall statement, verbatim (main at 5ef5e068).
  defp base_recall_sql(p) do
    """
    SELECT r.memory_id, r.scope_kind, r.scope_id, r.kind, r.schema_id, r.schema_version,
           r.sources, r.trust, r.max_bytes, r.content, r.written_at_ms
    FROM "#{p}".#{@rec} r
    WHERE r.tenant = $1
      AND (r.scope_kind, r.scope_id) IN (SELECT * FROM unnest($2::text[], $3::text[]))
      AND r.kind = ANY($4::text[])
      AND (r.expires_at_ms IS NULL OR r.expires_at_ms > $5)
      AND NOT EXISTS (SELECT 1 FROM "#{p}".#{@rec} s WHERE s.tenant = r.tenant AND s.supersedes = r.memory_id)
      AND NOT EXISTS (SELECT 1 FROM "#{p}".#{@tomb} s WHERE s.tenant = r.tenant AND s.supersedes = r.memory_id)
    ORDER BY r.written_at_ms DESC, r.memory_id COLLATE "C"
    LIMIT $6
    """
  end

  # The rows of a recall entry in the column order of the base statement.
  defp entry_row(e) do
    {sk, si} =
      case e.scope do
        {:tenant} -> {"tenant", ""}
        {k, id} -> {Atom.to_string(k), id}
      end

    m = e.marked

    [e.candidate.item_id, sk, si, Atom.to_string(e.kind), m["schema_id"], m["schema_version"]] ++
      [m["sources"], m["trust"], m["max_bytes"], m["content"], e.updated_at]
  end

  # A schema built with the base revision's install/1 and its README grants, dropped afterwards.
  defp base_install!(role) do
    b = "elz486b_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    Harness.query!(AdminRepo, ~s(CREATE SCHEMA "#{b}"))
    on_exit(fn -> Harness.drop!(AdminRepo, b) end)
    :persistent_term.put({TestMigration, :prefix}, b)
    :ok = Ecto.Migrator.up(AdminRepo, 1, TestBaseMigration, prefix: b, log: false)
    Harness.query!(AdminRepo, ~s(GRANT USAGE ON SCHEMA "#{b}" TO "#{role}"))
    Harness.query!(AdminRepo, ~s(GRANT SELECT, INSERT, DELETE ON "#{b}".#{@rec} TO "#{role}"))
    Harness.query!(AdminRepo, ~s(GRANT SELECT, INSERT ON "#{b}".#{@tomb} TO "#{role}"))
    b
  end

  defp explain_app(tenant, sql, params) do
    {:ok, [[plan]]} =
      TI.transact(AppRepo, %{tenant: tenant}, fn ->
        {:ok,
         SQL.query!(AppRepo, "EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params, log: false).rows}
      end)

    plan = if is_binary(plan), do: Jason.decode!(plan), else: plan
    plan |> hd() |> Map.fetch!("Plan") |> plan_nodes()
  end

  test "ELZ-486 recall reads at most max_records + 1 current rows per scope and kind",
       %{m: m, p: p, role: role} do
    plan_fixture!(p)
    request = req([{:subject, "s1"}, {:subject, "s2"}], kinds: [:fact], max_records: 5)
    expected = ["l0020", "l0019", "l0018", "l0017", "l0016"]

    # The scans of one recall: the current table only through its recall index, each branch at
    # most `bound`; the records only by primary key, at least one row and at most 6; no tombstone.
    scans = fn request, ids_expected, bound ->
      {result, nodes} = recall_plan(m, "T1", request)
      assert ids(result) == ids_expected and result.more

      current = Enum.filter(nodes, &(&1.table == @cur))
      assert current != [] and Enum.all?(current, &(&1.type in ["Index Scan", "Index Only Scan"]))
      assert Enum.all?(current, &(&1.index == "#{@cur}_recall")), inspect(current)
      assert Enum.all?(current, &(&1.read <= bound.(&1.loops))), inspect(current)

      records = Enum.filter(nodes, &(&1.table == @rec))
      assert records != [] and Enum.all?(records, &(&1.index == "#{@rec}_pkey")), inspect(records)
      sum = Enum.sum(Enum.map(records, & &1.read))
      assert sum >= 1 and sum <= 6, inspect(records)
      assert Enum.filter(nodes, &(&1.table == @tomb)) == []
      current
    end

    # `expired`: the expired rows newer than the live ones, all in the (s1, fact) branch. Each
    # branch alone (one loop), then both together.
    check = fn expired ->
      s1 =
        scans.(
          req([{:subject, "s1"}], kinds: [:fact], max_records: 5),
          expected,
          &(6 * &1 + expired)
        )

      s2 = req([{:subject, "s2"}], kinds: [:fact], max_records: 5)
      scans.(s2, ["o1000", "o0999", "o0998", "o0997", "o0996"], &(6 * &1))
      both = scans.(request, expected, &(6 * &1 + expired))

      # Two kinds: one branch per (scope, kind), each bounded the same way; the summary branch
      # of s1 holds 1,000 records older than the live facts, the fact branch the expired ones.
      summary = req([{:subject, "s1"}], kinds: [:summary], max_records: 5)
      scans.(summary, ["k1000", "k0999", "k0998", "k0997", "k0996"], &(6 * &1))
      kinds = [:fact, :summary]
      s1_two = req([{:subject, "s1"}], kinds: kinds, max_records: 5)
      scans.(s1_two, expected, &(6 * &1 + expired))
      both_two = req([{:subject, "s1"}, {:subject, "s2"}], kinds: kinds, max_records: 5)
      scans.(both_two, expected, &(6 * &1 + expired))
      {s1, both}
    end

    {[%{read: s1_read}], both} = check.(1000)
    assert s1_read > 6

    # The base revision's exact statement, on a schema built with its DDL (with its recall index)
    # and the same data, as the application role: it reads every row of the scope.
    b = base_install!(role)
    plan_fixture!(b)
    params = ["T1", ["subject", "subject"], ["s1", "s2"], ["fact"], 5000, 6]
    base_nodes = explain_app("T1", base_recall_sql(b), params)

    base_read =
      base_nodes |> Enum.filter(&(&1.table in [@rec, @tomb])) |> Enum.map(& &1.read) |> Enum.sum()

    base_rows = direct_params("T1", base_recall_sql(b), params)
    {:ok, new} = MR.recall(m, "T1", request)
    assert Enum.take(base_rows, 5) == Enum.map(new.entries, &entry_row/1)
    new_read = both |> Enum.map(& &1.read) |> Enum.sum()
    assert base_read > 3_000

    IO.puts(
      "ELZ-486 recall of 2 scopes, max_records 5: base statement on the base DDL reads " <>
        "#{base_read} record and tombstone rows; this revision reads #{new_read} current rows " <>
        "before the purge"
    )

    drain = fn drain, acc ->
      {:ok, %{forgotten: ids, more: more}} = purge(m, "T1", 5000, 256)
      if more, do: drain.(drain, acc ++ ids), else: acc ++ ids
    end

    assert length(drain.(drain, [])) == 1000
    check.(0)
  end

  test "ELZ-486 purge_expired/3 batches, edges, supersession and tenants", %{m: m, p: p} do
    for {id, exp} <- [{"e1", 100}, {"e2", 200}, {"e3", 300}, {"e4", 400}, {"e5", 500}],
        do: w!(m, "T1", prop(id, expires_at_ms: exp, written_at_ms: 10))

    w!(m, "T2", prop("other", expires_at_ms: 100))
    assert {:ok, %{forgotten: ["e1", "e2"], more: true}} = purge(m, "T1", 1000, 2)
    assert {:ok, %{forgotten: ["e3", "e4"], more: true}} = purge(m, "T1", 1000, 2)
    assert {:ok, %{forgotten: ["e5"], more: false}} = purge(m, "T1", 1000, 2)
    assert {:ok, %{forgotten: [], more: false}} = purge(m, "T1", 1000, 2)
    assert ids(recall!(m, "T2", [{:subject, "s1"}], now_ms: 50)) == ["other"]

    # expires_at_ms equal to now_ms is purged; one more is not.
    w!(m, "T1", prop("at", expires_at_ms: 2000))
    w!(m, "T1", prop("after", expires_at_ms: 2001))
    assert {:ok, %{forgotten: ["at"], more: false}} = purge(m, "T1", 2000, 10)

    # An expired predecessor is purged and its live successor stays recalled; an expired
    # successor is purged and its predecessor stays left out.
    w!(m, "T1", prop("pred", expires_at_ms: 3000, scope: {:subject, "s3"}))
    w!(m, "T1", prop("succ", supersedes: "pred", scope: {:subject, "s3"}, written_at_ms: 2000))
    w!(m, "T1", prop("p2", scope: {:subject, "s4"}))
    w!(m, "T1", prop("s2x", supersedes: "p2", expires_at_ms: 3000, scope: {:subject, "s4"}))
    assert {:ok, %{forgotten: ["after", "pred", "s2x"], more: false}} = purge(m, "T1", 3000, 10)
    assert ids(recall!(m, "T1", [{:subject, "s3"}], now_ms: 3500)) == ["succ"]
    assert ids(recall!(m, "T1", [{:subject, "s4"}], now_ms: 3500)) == []

    # Each purged ID has a tombstone with reason "expired"; a later write of it is forgotten.
    assert truth(
             p,
             ~s|SELECT reason, actor_ref, forgotten_at_ms FROM "#{p}".#{@tomb} WHERE memory_id = 'pred'|
           ) ==
             [["expired", "sweeper", 3000]]

    assert w(m, "T1", prop("pred")) == {:error, :forgotten}
    assert truth(p, ~s(SELECT memory_id FROM "#{p}".#{@rec} WHERE tenant = 'T2')) == [["other"]]

    # Equal expires_at_ms: memory_id bytes decide ("B" 0x42 < "a" 0x61 < "b" 0x62), not a
    # locale order.
    for id <- ["tb", "ta", "tB"], do: w!(m, "T1", prop(id, expires_at_ms: 4000))
    assert {:ok, %{forgotten: ["tB", "ta"], more: true}} = purge(m, "T1", 4000, 2)
    assert {:ok, %{forgotten: ["tb"], more: false}} = purge(m, "T1", 4000, 2)
  end

  test "ELZ-486 purge_expired/3 and forget of one ID queued behind its lock leave one tombstone",
       %{m: m, p: p} do
    w!(m, "T1", prop("q", expires_at_ms: 100))

    queued(
      p,
      "T1",
      "q",
      [fn -> purge(m, "T1", 1000, 10) end, fn -> forget(m, "T1", "q") end],
      [{:ok, %{forgotten: ["q"], more: false}}, {:ok, :duplicate}]
    )

    assert truth(p, ~s(SELECT reason FROM "#{p}".#{@tomb} WHERE memory_id = 'q')) == [["expired"]]

    # The other order: forget/3 takes the lock first; purge_expired/3 read the ID, waited, and
    # returns only the IDs it buried itself (none).
    w!(m, "T1", prop("r", expires_at_ms: 100))

    queued(
      p,
      "T1",
      "r",
      [fn -> forget(m, "T1", "r") end, fn -> purge(m, "T1", 1000, 10) end],
      [{:ok, :applied}, {:ok, %{forgotten: [], more: false}}]
    )

    assert truth(p, ~s(SELECT reason FROM "#{p}".#{@tomb} WHERE memory_id = 'r')) ==
             [["user_request"]]
  end

  test "ELZ-486 purge_expired/3 refusals", %{m: m, p: p} do
    ok = %{now_ms: 1, actor_ref: "a", max_batch: 1}
    assert {:ok, %{forgotten: [], more: false}} = MR.purge_expired(m, "T1", ok)

    for bad <- [
          Map.delete(ok, :actor_ref),
          Map.put(ok, :extra, 1),
          %{ok | now_ms: -1},
          %{ok | now_ms: @max_time + 1},
          %{ok | actor_ref: ""},
          %{ok | actor_ref: String.duplicate("a", 129)},
          %{ok | actor_ref: "c\n"},
          %{ok | max_batch: 0},
          %{ok | max_batch: 257},
          nil
        ],
        do: assert(MR.purge_expired(m, "T1", bad) == {:error, :invalid})

    assert MR.purge_expired(m, "", ok) == {:error, :invalid}
    assert {:ok, %{forgotten: [], more: false}} = MR.purge_expired(m, "T1", %{ok | max_batch: 256})

    assert {:ok, {:error, :in_transaction}} =
             AppRepo.transact(fn -> {:ok, MR.purge_expired(m, "T1", ok)} end)

    iso = MR.new(repo: RepeatableRepo, prefix: p)
    assert MR.purge_expired(iso, "T1", ok) == {:error, :isolation}
  end

  # The base revision's recall statement (main at 0f7313d7), the oracle of the upgrade case.
  defp base_recall(p, tenant, scopes, kinds, now_ms, limit) do
    {skinds, sids} =
      Enum.unzip(
        for s <- scopes,
            do:
              if(s == {:tenant}, do: {"tenant", ""}, else: {Atom.to_string(elem(s, 0)), elem(s, 1)})
      )

    direct_params(tenant, base_recall_sql(p), [
      tenant,
      skinds,
      sids,
      Enum.map(kinds, &Atom.to_string/1),
      now_ms,
      limit
    ])
  end

  defp direct_params(tenant, sql, params) do
    {:ok, rows} =
      TI.transact(AppRepo, %{tenant: tenant}, fn ->
        {:ok, SQL.query!(AppRepo, sql, params, log: false).rows}
      end)

    rows
  end

  test "ELZ-486 upgrade_current/1 brings an earlier install to the current-record table",
       %{m: m, p: p, role: role} do
    # The schema rebuilt with the base revision's DDL (the BaseInstall fixture) and the base
    # README grants: no current table, trigger or expiry index, and the old recall index.
    Harness.query!(AdminRepo, ~s(DROP TABLE "#{p}".#{@rec}, "#{p}".#{@tomb}, "#{p}".#{@cur}))
    Harness.query!(AdminRepo, ~s|DROP FUNCTION "#{p}".elzoo_memory_current_sync()|)
    :persistent_term.put({TestMigration, :prefix}, p)
    :ok = Ecto.Migrator.up(AdminRepo, 2, TestBaseMigration, prefix: p, log: false)
    Harness.query!(AdminRepo, ~s(GRANT SELECT, INSERT, DELETE ON "#{p}".#{@rec} TO "#{role}"))
    Harness.query!(AdminRepo, ~s(GRANT SELECT, INSERT ON "#{p}".#{@tomb} TO "#{role}"))

    assert Harness.query!(
             AdminRepo,
             "SELECT count(*) FROM pg_indexes WHERE schemaname = '#{p}' AND indexname = 'elzoo_memory_records_recall'"
           ).rows == [[1]]

    assert {:error, :unavailable} = MR.recall(m, "T1", req([{:subject, "s1"}]))

    # Data written through write/4 and forget/3, whose statements ELZ-486 does not change (the
    # base revision's write path: plain inserts, deletes into tombstones).
    for tenant <- ["T1", "T2"] do
      w!(m, tenant, prop("a", written_at_ms: 1))
      w!(m, tenant, prop("b", supersedes: "a", written_at_ms: 2))
      w!(m, tenant, prop("c", written_at_ms: 3))
      w!(m, tenant, prop("d", supersedes: "c", written_at_ms: 4))
      {:ok, :applied} = forget(m, tenant, "d")
      w!(m, tenant, prop("e", written_at_ms: 5, expires_at_ms: 100))
      w!(m, tenant, prop("f", written_at_ms: 6, kind: :summary))
      w!(m, tenant, prop("g", written_at_ms: 7, scope: {:tenant}))
      w!(m, tenant, prop("h", written_at_ms: 8))
      {:ok, :applied} = forget(m, tenant, "h")
    end

    # purge_expired/3 reads and writes only records and tombstones: it works before the step.
    w!(m, "T1", prop("x", written_at_ms: 9, expires_at_ms: 10))
    assert {:ok, %{forgotten: ["x"], more: false}} = purge(m, "T1", 10, 10)

    :persistent_term.put({TestMigration, :prefix}, p)
    :ok = Ecto.Migrator.up(AdminRepo, 3, TestUpgrade, prefix: p, log: false)

    # Before the grant that belongs in the same migration, the application role cannot write:
    # the trigger runs as that role.
    assert w(m, "T1", prop("ng")) == {:error, :unavailable}
    Harness.grant_current!(AdminRepo, p, role)

    assert current_rows(p) == oracle_current(p)
    assert_catalog!(p)

    assert truth(
             p,
             "SELECT count(*) FROM pg_indexes WHERE schemaname = '#{p}' AND indexname = 'elzoo_memory_records_recall'"
           ) ==
             [[0]]

    for tenant <- ["T1", "T2"],
        scopes <- [[{:subject, "s1"}], [{:subject, "s1"}, {:tenant}]],
        kinds <- [[:fact], [:fact, :preference, :summary]],
        now <- [50, 200],
        limit <- [1, 3, 256] do
      # The whole entries, not only their IDs, and `more`.
      new = recall!(m, tenant, scopes, kinds: kinds, now_ms: now, max_records: limit)
      base = base_recall(p, tenant, scopes, kinds, now, limit + 1)
      assert Enum.map(new.entries, &entry_row/1) == Enum.take(base, limit)
      assert new.more == length(base) > limit
    end

    # Later writes, supersessions, forgets and erasures keep the table (checked after the case);
    # a superseding insert through the base revision's path (a plain INSERT) keeps it too.
    w!(m, "T1", prop("i", supersedes: "g", scope: {:tenant}, written_at_ms: 9))
    {:ok, :applied} = forget(m, "T1", "b")
    {:ok, _} = erase(m, "T2", "s1", nil)

    direct_params(
      "T1",
      """
      INSERT INTO "#{p}".#{@rec} (tenant, memory_id, scope_kind, scope_id, kind, schema_id,
        schema_version, sources, trust, max_bytes, content, provenance_kinds, provenance_ids,
        written_by, writer_kind, written_at_ms, supersedes, digest)
      VALUES ('T1', 'j', 'tenant', '', 'fact', 's', 1, '{a}', 'untrusted', 1, 'a', '{run}', '{r}',
        'w', 'agent', 10, 'i', 'd')
      """,
      []
    )

    assert ids(recall!(m, "T1", [{:tenant}])) == ["j"]
  end

  test "ELZ-486 recall refuses a missing or disabled trigger; upgrade_current/1 repairs the table",
       %{m: m, p: p} do
    :persistent_term.put({TestMigration, :prefix}, p)
    trigger = ~s(elzoo_memory_current_sync ON "#{p}".#{@rec})
    w!(m, "T1", prop("a", written_at_ms: 1))
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["a"]

    # Disabled, or enabled only for replica sessions: recall refuses instead of answering from a
    # table that the trigger no longer keeps.
    # Enabled always ('A') fires for every session: recall answers.
    Harness.query!(
      AdminRepo,
      ~s(ALTER TABLE "#{p}".#{@rec} ENABLE ALWAYS TRIGGER elzoo_memory_current_sync)
    )

    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["a"]

    for mode <- ["DISABLE", "ENABLE REPLICA"] do
      Harness.query!(
        AdminRepo,
        ~s(ALTER TABLE "#{p}".#{@rec} #{mode} TRIGGER elzoo_memory_current_sync)
      )

      assert {:error, :unavailable} = MR.recall(m, "T1", req([{:subject, "s1"}]))
    end

    # The application role cannot make its own writes skip the trigger: session_replication_role
    # is a superuser setting, so only an owner-side path (a superuser session, a logical
    # replication apply, a restore) writes past it; the README names that Need.
    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             SQL.query(AppRepo, "SET session_replication_role = replica", [], log: false)

    # A successor written while the trigger does not fire leaves the table stale. Re-enabling
    # alone answers from it again (the Need of the README: such writes cannot be seen);
    # upgrade_current/1 run again rebuilds the table and the successor is the current record.
    Harness.query!(
      AdminRepo,
      ~s(ALTER TABLE "#{p}".#{@rec} DISABLE TRIGGER elzoo_memory_current_sync)
    )

    w!(m, "T1", prop("b", supersedes: "a", written_at_ms: 2))

    Harness.query!(
      AdminRepo,
      ~s(ALTER TABLE "#{p}".#{@rec} ENABLE TRIGGER elzoo_memory_current_sync)
    )

    assert current_rows(p) != oracle_current(p)
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["a"]

    Harness.query!(
      AdminRepo,
      ~s(ALTER TABLE "#{p}".#{@rec} DISABLE TRIGGER elzoo_memory_current_sync)
    )

    :ok = Ecto.Migrator.up(AdminRepo, 4, TestUpgrade, prefix: p, log: false)
    assert current_rows(p) == oracle_current(p)
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["b"]

    # A dropped trigger: recall refuses; the repair re-creates it, enabled, and later writes
    # keep the table.
    Harness.query!(AdminRepo, ~s(DROP TRIGGER #{trigger}))
    assert {:error, :unavailable} = MR.recall(m, "T1", req([{:subject, "s1"}]))
    :ok = Ecto.Migrator.up(AdminRepo, 5, TestUpgrade, prefix: p, log: false)
    w!(m, "T1", prop("c", supersedes: "b", written_at_ms: 3))
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["c"]

    assert truth(
             p,
             "SELECT tgenabled FROM pg_trigger WHERE tgname = 'elzoo_memory_current_sync' AND tgrelid = '\"#{p}\".#{@rec}'::regclass"
           ) == [["O"]]
  end

  # ── ELZ-486 second review: lock order, transaction guard, repair, one statement ──

  defp rel_waiters(p) do
    [[n]] =
      Harness.query!(
        AdminRepo,
        ~s|SELECT count(*) FROM pg_locks WHERE relation = '"#{p}".#{@rec}'::regclass AND NOT granted|
      ).rows

    n
  end

  # Another connection reads the records in an open transaction; upgrade_current/1 (the repair)
  # starts and waits for its ACCESS EXCLUSIVE lock on the records; then `op` starts and waits
  # on the records too; then the reader commits. Every path takes the tables in one order
  # (records, tombstones, current), so `op` holds none of them while it waits, and neither side
  # can deadlock: the upgrade finishes, then `op`.
  defp behind_upgrade(p, op) do
    parent = self()
    version = System.unique_integer([:positive, :monotonic]) + 1_000_000

    reader =
      Task.async(fn ->
        AdminRepo.transact(fn ->
          Harness.query!(AdminRepo, ~s(SELECT 1 FROM "#{p}".#{@rec} LIMIT 0))
          send(parent, :reading)

          receive do
            :release -> {:ok, :released}
          end
        end)
      end)

    assert_receive :reading, 5000
    :persistent_term.put({TestMigration, :prefix}, p)

    upgrade =
      Task.async(fn ->
        try do
          Ecto.Migrator.up(AdminRepo, version, TestUpgrade, prefix: p, log: false)
        rescue
          e -> {:raised, e}
        end
      end)

    try do
      wait_until(fn -> rel_waiters(p) == 1 end)
      task = Task.async(op)
      wait_until(fn -> rel_waiters(p) == 2 or not Process.alive?(task.pid) end)
      waited = Process.alive?(task.pid)
      send(reader.pid, :release)
      assert Task.await(reader) == {:ok, :released}
      {Task.await(upgrade, 30_000), Task.await(task, 30_000), waited}
    after
      send(reader.pid, :release)
    end
  end

  test "ELZ-486 write/4 behind a concurrent upgrade_current/1 keeps the lock order", %{m: m, p: p} do
    w!(m, "T1", prop("a", written_at_ms: 1))

    assert {:ok, {:ok, :applied}, true} =
             behind_upgrade(p, fn -> w(m, "T1", prop("b", supersedes: "a", written_at_ms: 2)) end)

    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["b"]
  end

  test "ELZ-486 recall/3 behind a concurrent upgrade_current/1 keeps the lock order", %{m: m, p: p} do
    w!(m, "T1", prop("a"))

    assert {:ok, {:ok, %{entries: [%{candidate: %{item_id: "a"}}]}}, true} =
             behind_upgrade(p, fn -> MR.recall(m, "T1", req([{:subject, "s1"}])) end)
  end

  test "ELZ-486 forget/3 behind a concurrent upgrade_current/1 keeps the lock order", %{m: m, p: p} do
    w!(m, "T1", prop("a"))
    assert {:ok, {:ok, :applied}, true} = behind_upgrade(p, fn -> forget(m, "T1", "a") end)
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == []
  end

  test "ELZ-486 upgrade_current/1 refuses to run outside a transaction and changes nothing",
       %{m: m, p: p} do
    w!(m, "T1", prop("a"))
    :persistent_term.put({TestMigration, :prefix}, p)

    assert_raise ArgumentError,
                 "memory record upgrade must run in one READ COMMITTED migration transaction",
                 fn ->
                   Ecto.Migrator.up(AdminRepo, 7, TestUpgradeNoTransaction, prefix: p, log: false)
                 end

    assert Harness.query!(
             AdminRepo,
             ~s|SELECT c.relname, c.relforcerowsecurity FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = $1 AND c.relkind = 'r' AND c.relname LIKE 'elzoo_memory_%' ORDER BY 1|,
             [p]
           ).rows == [[@cur, true], [@rec, true], [@tomb, true]]

    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["a"]
  end

  test "ELZ-486 upgrade_current/1 run again re-creates every object that it creates", %{m: m, p: p} do
    w!(m, "T1", prop("a", written_at_ms: 1))

    for sql <- [
          ~s(DROP TRIGGER elzoo_memory_current_sync ON "#{p}".#{@rec}),
          ~s|DROP FUNCTION "#{p}".elzoo_memory_current_sync()|,
          ~s(DROP INDEX "#{p}".elzoo_memory_current_recall),
          ~s(DROP INDEX "#{p}".elzoo_memory_records_expiry),
          ~s(DROP POLICY elzoo_tenant_floor ON "#{p}".#{@cur}),
          ~s(DROP POLICY elzoo_tenant_allow ON "#{p}".#{@cur}),
          ~s(ALTER TABLE "#{p}".#{@cur} NO FORCE ROW LEVEL SECURITY)
        ],
        do: Harness.query!(AdminRepo, sql)

    :persistent_term.put({TestMigration, :prefix}, p)
    :ok = Ecto.Migrator.up(AdminRepo, 8, TestUpgrade, prefix: p, log: false)
    assert_catalog!(p)

    assert Harness.query!(
             AdminRepo,
             "SELECT indexname FROM pg_indexes WHERE schemaname = $1 ORDER BY 1",
             [p]
           ).rows
           |> List.flatten()
           |> Enum.filter(&(&1 in ["elzoo_memory_current_recall", "elzoo_memory_records_expiry"])) ==
             ["elzoo_memory_current_recall", "elzoo_memory_records_expiry"]

    assert Harness.query!(
             AdminRepo,
             ~s|SELECT relforcerowsecurity, (SELECT count(*) FROM pg_policies WHERE schemaname = $1 AND tablename = $2) FROM pg_class WHERE oid = ('"' \|\| $1 \|\| '".' \|\| $2)::regclass|,
             [p, @cur]
           ).rows == [[true, 2]]

    assert truth(
             p,
             ~s|SELECT tgenabled FROM pg_trigger WHERE tgname = 'elzoo_memory_current_sync' AND tgrelid = '"#{p}".#{@rec}'::regclass|
           ) == [["O"]]

    w!(m, "T1", prop("b", supersedes: "a", written_at_ms: 2))
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["b"]
  end

  test "ELZ-486 recall checks the trigger in its one statement", %{m: m} do
    w!(m, "T1", prop("a"))
    handler = "elzoo-memory-record-one-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:elzoo, :memory_record, :app_repo, :query],
      &__MODULE__.handle_statement/4,
      self()
    )

    try do
      flush_statements()
      assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["a"]

      reads =
        for {sql, _} <- received_statements([]),
            sql =~ "elzoo_memory" or sql =~ "pg_trigger",
            do: sql

      # One statement reads the trigger's state and the current records, so both come from one
      # snapshot; the records are named before the current table (the lock order).
      assert [sql] = reads
      assert sql =~ "pg_catalog.pg_trigger"
      {at_rec, _} = :binary.match(sql, ".#{@rec}")
      {at_cur, _} = :binary.match(sql, ".#{@cur}")
      assert at_rec < at_cur
    after
      :telemetry.detach(handler)
    end
  end

  # One multi-row INSERT as the application role, successor before or after its predecessor.
  defp insert_rows!(p, tenant, rows) do
    values =
      for {id, supersedes, at} <- rows do
        sup = if supersedes, do: "'#{supersedes}'", else: "NULL"

        "('#{tenant}', '#{id}', 'subject', 's1', 'fact', 's', 1, '{a}', 'untrusted', 1, 'a', " <>
          "'{run}', '{r}', 'w', 'agent', #{at}, #{sup}, 'd')"
      end

    direct_params(
      tenant,
      """
      INSERT INTO "#{p}".#{@rec} (tenant, memory_id, scope_kind, scope_id, kind, schema_id,
        schema_version, sources, trust, max_bytes, content, provenance_kinds, provenance_ids,
        written_by, writer_kind, written_at_ms, supersedes, digest)
      VALUES #{Enum.join(values, ", ")}
      """,
      []
    )
  end

  test "ELZ-486 the trigger keeps the table for multi-row inserts and COPY in any row order",
       %{m: m, p: p} do
    # Successor first, then predecessor; and a chain z <- y <- x given in reverse.
    insert_rows!(p, "T1", [{"a", "z", 2}, {"z", nil, 1}])
    insert_rows!(p, "T2", [{"x", "y", 3}, {"y", "w", 2}, {"w", nil, 1}])
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["a"]
    assert ids(recall!(m, "T2", [{:subject, "s1"}])) == ["x"]
    assert current_rows(p) == oracle_current(p)

    # Predecessor first, then successor.
    insert_rows!(p, "T1", [{"p", nil, 3}, {"q", "p", 4}])
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["q", "a"]

    # COPY by the owner (row security does not allow COPY FROM, so the owner turns forcing off
    # for its own transaction), successor first.
    line = fn id, sup, at ->
      Enum.join(
        ["T1", id, "subject", "s1", "fact", "s", "1", "{a}", "untrusted", "1", "\\\\x61", "{run}"] ++
          ["{r}", "w", "agent", Integer.to_string(at), sup || "\\N", "\\\\x64"],
        "\t"
      ) <> "\n"
    end

    {:ok, _} =
      TI.transact(AdminRepo, %{tenant: "T1"}, fn ->
        Harness.query!(AdminRepo, ~s(ALTER TABLE "#{p}".#{@rec} NO FORCE ROW LEVEL SECURITY))

        stream =
          SQL.stream(
            AdminRepo,
            """
            COPY "#{p}".#{@rec} (tenant, memory_id, scope_kind, scope_id, kind, schema_id,
              schema_version, sources, trust, max_bytes, content, provenance_kinds,
              provenance_ids, written_by, writer_kind, written_at_ms, supersedes, digest)
            FROM STDIN
            """,
            [],
            log: false
          )

        Enum.into([line.("cb", "ca", 6), line.("ca", nil, 5)], stream)
        Harness.query!(AdminRepo, ~s(ALTER TABLE "#{p}".#{@rec} FORCE ROW LEVEL SECURITY))
        {:ok, :copied}
      end)

    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["cb", "q", "a"]
  end

  test "ELZ-486 the trigger function runs as the writing role with a fixed search_path",
       %{m: m, p: p, role: role} do
    assert_catalog!(p)

    assert truth(
             p,
             ~s|SELECT prosecdef, proconfig FROM pg_proc WHERE oid = '"#{p}".elzoo_memory_current_sync()'::regprocedure|
           ) == [[false, ["search_path=pg_catalog, pg_temp"]]]

    w!(m, "T1", prop("a"))

    # Without its grant on the current table the application role cannot write or forget: the
    # trigger runs as that role, and the record's write rolls back with it.
    Harness.query!(AdminRepo, ~s(REVOKE ALL ON "#{p}".#{@cur} FROM "#{role}"))
    assert w(m, "T1", prop("b")) == {:error, :unavailable}
    assert forget(m, "T1", "a") == {:error, :unavailable}
    Harness.grant_current!(AdminRepo, p, role)
    assert truth(p, ~s(SELECT memory_id FROM "#{p}".#{@rec})) == [["a"]]
  end

  test "ELZ-486 install/1 creates the expiry index, and purge_expired/3 reads through it",
       %{m: m, p: p} do
    assert Harness.query!(
             AdminRepo,
             "SELECT indexname FROM pg_indexes WHERE schemaname = $1 AND indexname LIKE 'elzoo_memory_records_%' ORDER BY 1",
             [p]
           ).rows ==
             [
               ["elzoo_memory_records_expiry"],
               ["elzoo_memory_records_pkey"],
               ["elzoo_memory_records_scope_id"],
               ["elzoo_memory_records_supersedes"]
             ]

    bulk!(p, "T1", prefix: "x", n: 1000, at: 0, expires: 100)
    bulk!(p, "T1", prefix: "l", n: 1000, at: 0)
    bulk!(p, "T2", prefix: "t", n: 1000, at: 0, expires: 100)
    for t <- [@rec, @tomb, @cur], do: Harness.query!(AdminRepo, ~s(ANALYZE "#{p}".#{t}))

    handler = "elzoo-memory-record-purge-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:elzoo, :memory_record, :app_repo, :query],
      &__MODULE__.handle_statement/4,
      self()
    )

    try do
      flush_statements()
      assert {:ok, %{forgotten: forgotten, more: true}} = purge(m, "T1", 1000, 10)
      assert length(forgotten) == 10

      [{sql, params}] =
        for {sql, params} <- received_statements([]), sql =~ "expires_at_ms <=", do: {sql, params}

      {:ok, [[plan]]} =
        TI.transact(AppRepo, %{tenant: "T1"}, fn ->
          {:ok,
           SQL.query!(AppRepo, "EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params, log: false).rows}
        end)

      plan = if is_binary(plan), do: Jason.decode!(plan), else: plan
      nodes = plan |> hd() |> Map.fetch!("Plan") |> plan_nodes() |> Enum.filter(&(&1.table == @rec))
      assert [%{index: "elzoo_memory_records_expiry", read: read}] = nodes, inspect(nodes)
      assert read <= 11, inspect(nodes)
    after
      :telemetry.detach(handler)
    end
  end

  # ── ELZ-486 third review (on 2964ea2e, checked on be8c84e1) ─────────────────

  # The schema rebuilt with the base revision's DDL and grants (as in the upgrade case).
  defp base_schema!(p, role) do
    Harness.query!(AdminRepo, ~s(DROP TABLE "#{p}".#{@rec}, "#{p}".#{@tomb}, "#{p}".#{@cur}))
    Harness.query!(AdminRepo, ~s|DROP FUNCTION "#{p}".elzoo_memory_current_sync()|)
    :persistent_term.put({TestMigration, :prefix}, p)
    :ok = Ecto.Migrator.up(AdminRepo, 2, TestBaseMigration, prefix: p, log: false)
    Harness.query!(AdminRepo, ~s(GRANT SELECT, INSERT, DELETE ON "#{p}".#{@rec} TO "#{role}"))
    Harness.query!(AdminRepo, ~s(GRANT SELECT, INSERT ON "#{p}".#{@tomb} TO "#{role}"))
  end

  test "ELZ-486 upgrade_current/1 refuses a transaction that is not READ COMMITTED",
       %{m: m, p: p, role: role} do
    base_schema!(p, role)
    w!(m, "T1", prop("early"))
    :persistent_term.put({TestUpgradeAfterRead, :test}, self())

    migration =
      Task.async(fn ->
        try do
          Ecto.Migrator.up(AdminRepo, 3, TestUpgradeAfterRead, prefix: p, log: false)
        rescue
          e -> {:raised, e}
        end
      end)

    # The migration's snapshot is fixed; a write commits before the step runs.
    assert_receive {:snapshot_taken, runner}, 10_000
    w!(m, "T1", prop("late"))
    send(runner, :go)

    assert {:raised,
            %ArgumentError{
              message: "memory record upgrade must run in one READ COMMITTED migration transaction"
            }} =
             Task.await(migration, 30_000)

    # Nothing was done; the step at READ COMMITTED then fills the table with both records.
    assert Harness.query!(AdminRepo, "SELECT to_regclass($1)", ["#{p}.#{@cur}"]).rows == [[nil]]
    :ok = Ecto.Migrator.up(AdminRepo, 4, TestUpgrade, prefix: p, log: false)
    Harness.grant_current!(AdminRepo, p, role)
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) |> Enum.sort() == ["early", "late"]
  end

  test "ELZ-486 purge_expired/3 locks the IDs it read, the lookahead too", %{m: m, p: p} do
    w!(m, "T1", prop("a", expires_at_ms: 100))
    w!(m, "T1", prop("b", expires_at_ms: 200))

    queued(p, "T1", "b", [fn -> purge(m, "T1", 1000, 1) end], [
      {:ok, %{forgotten: ["a"], more: true}}
    ])

    assert truth(p, ~s(SELECT memory_id FROM "#{p}".#{@rec})) == [["b"]]
  end

  test "ELZ-486 recall reads the expired rows it passes, older ones too, until they are purged",
       %{m: m, p: p} do
    bulk!(p, "T1", prefix: "x", n: 1000, at: 0, expires: 4000)
    bulk!(p, "T1", prefix: "l", n: 20, at: 10_000)
    bulk!(p, "T1", prefix: "o", n: 3000, scope: "s2", at: 0)
    for t <- [@rec, @tomb, @cur], do: Harness.query!(AdminRepo, ~s(ANALYZE "#{p}".#{t}))

    # With fewer than max_records + 1 live rows the scan runs to the end of the scope and kind,
    # so it reads every unpurged expired row of it, older ones too; purge_expired/3 bounds that.
    request = req([{:subject, "s1"}], kinds: [:fact], max_records: 256)
    {result, nodes} = recall_plan(m, "T1", request)
    assert length(ids(result)) == 20 and not result.more
    [%{read: read}] = Enum.filter(nodes, &(&1.table == @cur))
    assert read == 1020
    {:ok, %{more: false}} = purge_all(m, "T1", 5000)
    {_, nodes} = recall_plan(m, "T1", request)
    [%{read: read}] = Enum.filter(nodes, &(&1.table == @cur))
    assert read <= 21
  end

  defp purge_all(m, tenant, now) do
    case purge(m, tenant, now, 256) do
      {:ok, %{more: true}} -> purge_all(m, tenant, now)
      done -> done
    end
  end

  test "ELZ-486 a purge waiting on a writer's per-ID lock and a queued upgrade do not deadlock",
       %{m: m, p: p} do
    w!(m, "T1", prop("x", expires_at_ms: 100))
    parent = self()

    writer =
      Task.async(fn ->
        TI.transact(AppRepo, %{tenant: "T1"}, fn ->
          Harness.query!(AppRepo, "SELECT pg_catalog.pg_advisory_xact_lock($1)", [key(p, "T1", "x")])

          send(parent, :held)

          receive do
            :go -> :ok
          end

          Harness.query!(
            AppRepo,
            ~s(SELECT digest FROM "#{p}".#{@rec} WHERE tenant = 'T1' AND memory_id = 'x')
          )

          {:ok, :read}
        end)
      end)

    assert_receive :held, 5000
    purge_task = Task.async(fn -> purge(m, "T1", 1000, 10) end)
    wait_until(fn -> waiting(p, "T1", "x") == 1 end)
    :persistent_term.put({TestMigration, :prefix}, p)

    upgrade =
      Task.async(fn ->
        try do
          Ecto.Migrator.up(AdminRepo, 9, TestUpgrade, prefix: p, log: false)
        rescue
          e -> {:raised, e}
        end
      end)

    wait_until(fn -> rel_waiters(p) == 1 end)
    send(writer.pid, :go)
    assert Task.await(writer, 30_000) == {:ok, :read}
    assert Task.await(purge_task, 30_000) == {:ok, %{forgotten: ["x"], more: false}}
    assert Task.await(upgrade, 30_000) == :ok
  end

  # The Piece's catalog in schema p: tables with row security, forcing and policy count; every
  # index definition; the trigger definition and state; the trigger function's security,
  # settings and language; the collation of every column of the current table.
  defp catalog(p) do
    q = fn sql -> Harness.query!(AdminRepo, sql, [p]).rows end

    %{
      tables:
        q.(
          "SELECT c.relname, c.relrowsecurity, c.relforcerowsecurity, (SELECT count(*) FROM pg_policies x WHERE x.schemaname = n.nspname AND x.tablename = c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = $1 AND c.relkind = 'r' AND c.relname LIKE 'elzoo_memory_%' ORDER BY 1"
        ),
      indexes:
        q.(
          "SELECT indexdef FROM pg_indexes WHERE schemaname = $1 AND tablename LIKE 'elzoo_memory_%' ORDER BY indexname"
        )
        |> List.flatten(),
      trigger:
        q.(
          "SELECT pg_get_triggerdef(g.oid), g.tgenabled FROM pg_trigger g JOIN pg_class c ON c.oid = g.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = $1 AND NOT g.tgisinternal"
        ),
      function:
        q.(
          "SELECT f.prosecdef, f.proconfig, l.lanname FROM pg_proc f JOIN pg_namespace n ON n.oid = f.pronamespace JOIN pg_language l ON l.oid = f.prolang WHERE n.nspname = $1 AND f.proname = 'elzoo_memory_current_sync'"
        ),
      collations:
        q.(
          "SELECT a.attname, co.collname FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace LEFT JOIN pg_collation co ON co.oid = a.attcollation WHERE n.nspname = $1 AND c.relname = 'elzoo_memory_current' AND a.attnum > 0 ORDER BY a.attnum"
        )
    }
  end

  # The catalog that install/1, upgrade_current/1 and its repair must all leave, and the floor
  # verified as the application role for all three tables.
  defp assert_catalog!(p) do
    assert catalog(p) == %{
             tables: [[@cur, true, true, 2], [@rec, true, true, 2], [@tomb, true, true, 2]],
             indexes: [
               "CREATE UNIQUE INDEX elzoo_memory_current_pkey ON #{p}.elzoo_memory_current USING btree (tenant, memory_id)",
               "CREATE INDEX elzoo_memory_current_recall ON #{p}.elzoo_memory_current USING btree (tenant, scope_kind, scope_id, kind, written_at_ms DESC, memory_id)",
               "CREATE INDEX elzoo_memory_records_expiry ON #{p}.elzoo_memory_records USING btree (tenant, expires_at_ms, memory_id) WHERE (expires_at_ms IS NOT NULL)",
               "CREATE UNIQUE INDEX elzoo_memory_records_pkey ON #{p}.elzoo_memory_records USING btree (tenant, memory_id)",
               "CREATE INDEX elzoo_memory_records_scope_id ON #{p}.elzoo_memory_records USING btree (tenant, scope_kind, scope_id, memory_id)",
               "CREATE INDEX elzoo_memory_records_supersedes ON #{p}.elzoo_memory_records USING btree (tenant, supersedes) WHERE (supersedes IS NOT NULL)",
               "CREATE UNIQUE INDEX elzoo_memory_tombstones_pkey ON #{p}.elzoo_memory_tombstones USING btree (tenant, memory_id)",
               "CREATE INDEX elzoo_memory_tombstones_scope_id ON #{p}.elzoo_memory_tombstones USING btree (tenant, scope_kind, scope_id, memory_id)",
               "CREATE INDEX elzoo_memory_tombstones_supersedes ON #{p}.elzoo_memory_tombstones USING btree (tenant, supersedes) WHERE (supersedes IS NOT NULL)"
             ],
             trigger: [
               [
                 "CREATE TRIGGER elzoo_memory_current_sync AFTER INSERT OR DELETE ON #{p}.elzoo_memory_records FOR EACH ROW EXECUTE FUNCTION #{p}.elzoo_memory_current_sync()",
                 "O"
               ]
             ],
             function: [[false, ["search_path=pg_catalog, pg_temp"], "plpgsql"]],
             collations: [
               ["tenant", "C"],
               ["memory_id", "C"],
               ["scope_kind", "C"],
               ["scope_id", "C"],
               ["kind", "C"],
               ["written_at_ms", nil],
               ["expires_at_ms", nil]
             ]
           }

    for t <- [@rec, @tomb, @cur],
        do:
          assert(
            TI.verify(AppRepo, {p, t}, prefix: p, tenant_column: "tenant", space_column: nil) == :ok
          )
  end

  test "ELZ-486 purge_expired/3 order, ties, every purged ID, a forget first and refusal order",
       %{m: m, p: p} do
    # Expiry first, then memory_id bytes; byte order crosses expiry and insert order, and a tie
    # holds a multibyte ID ("Z" 0x5A < "z" 0x7A < "é" 0xC3A9), inserted in reverse.
    for {id, exp} <- [{"a1", 300}, {"z1", 100}, {"m1", 200}, {"é", 400}, {"z", 400}, {"Z", 400}],
        do: w!(m, "T1", prop(id, expires_at_ms: exp))

    assert {:ok, %{forgotten: ["z1", "m1"], more: true}} = purge(m, "T1", 1000, 2)
    assert {:ok, %{forgotten: ["a1", "Z"], more: true}} = purge(m, "T1", 1000, 2)
    assert {:ok, %{forgotten: ["z", "é"], more: false}} = purge(m, "T1", 1000, 2)

    for id <- ["z1", "m1", "a1", "Z", "z", "é"] do
      assert direct(
               "T1",
               ~s|SELECT reason, actor_ref, forgotten_at_ms FROM "#{p}".#{@tomb} WHERE memory_id = '#{id}'|
             ) ==
               [["expired", "sweeper", 1000]]

      assert w(m, "T1", prop(id)) == {:error, :forgotten}
    end

    # A forget of the first ID wins its lock; the purge read it and the lookahead, waited, buries
    # nothing and keeps `more` from its read; the lookahead stays live.
    w!(m, "T1", prop("fa", expires_at_ms: 100))
    w!(m, "T1", prop("fb", expires_at_ms: 200))

    queued(
      p,
      "T1",
      "fa",
      [fn -> forget(m, "T1", "fa") end, fn -> purge(m, "T1", 1000, 1) end],
      [{:ok, :applied}, {:ok, %{forgotten: [], more: true}}]
    )

    assert direct("T1", ~s|SELECT memory_id FROM "#{p}".#{@rec} WHERE memory_id LIKE 'f%'|) == [
             ["fb"]
           ]

    # Shape is checked before the caller's transaction; the edges of each field.
    bad = %{now_ms: -1, actor_ref: "a", max_batch: 1}

    assert {:ok, {:error, :invalid}} =
             AppRepo.transact(fn -> {:ok, MR.purge_expired(m, "T1", bad)} end)

    ok = %{now_ms: 0, actor_ref: String.duplicate("a", 128), max_batch: 1}
    assert {:ok, %{forgotten: [], more: false}} = MR.purge_expired(m, "T1", ok)
    assert {:ok, _} = MR.purge_expired(m, "T1", %{ok | now_ms: @max_time})

    for batch <- [1.0, "1", nil],
        do: assert(MR.purge_expired(m, "T1", %{ok | max_batch: batch}) == {:error, :invalid})
  end

  # A migration whose statements are queued: the isolation change and a read run after the call
  # of upgrade_current/1 and before its statements.
  defp queued_isolation_case!(m, p, role) do
    base_schema!(p, role)
    w!(m, "T1", prop("early"))
    :persistent_term.put({TestUpgradeQueuedRead, :test}, self())

    migration =
      Task.async(fn ->
        try do
          Ecto.Migrator.up(AdminRepo, 3, TestUpgradeQueuedRead, prefix: p, log: false)
        rescue
          e -> {:raised, e}
        end
      end)

    assert_receive {:snapshot_taken, runner}, 10_000
    w!(m, "T1", prop("late"))
    send(runner, :go)
    Task.await(migration, 30_000)
  end

  test "ELZ-486 upgrade_current/1 checks the isolation in the queue, after queued statements",
       %{m: m, p: p, role: role} do
    assert {:raised,
            %ArgumentError{
              message: "memory record upgrade must run in one READ COMMITTED migration transaction"
            }} = queued_isolation_case!(m, p, role)

    # Nothing was done; the step at READ COMMITTED then holds both records.
    assert Harness.query!(AdminRepo, "SELECT to_regclass($1)", ["#{p}.#{@cur}"]).rows == [[nil]]
    :ok = Ecto.Migrator.up(AdminRepo, 4, TestUpgrade, prefix: p, log: false)
    Harness.grant_current!(AdminRepo, p, role)
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) |> Enum.sort() == ["early", "late"]
  end

  test "ELZ-486 upgrade_current/1 whose statements run after the caller's transaction closed refuses",
       %{m: m, p: p} do
    w!(m, "T1", prop("a"))
    :persistent_term.put({TestMigration, :prefix}, p)
    before = catalog(p)

    assert_raise ArgumentError,
                 "memory record upgrade must run in one READ COMMITTED migration transaction",
                 fn ->
                   Ecto.Migrator.up(AdminRepo, 5, TestUpgradeManualTransaction,
                     prefix: p,
                     log: false
                   )
                 end

    assert catalog(p) == before
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["a"]
  end

  test "ELZ-486 a record whose successor is already a tombstone never becomes current", %{
    m: m,
    p: p
  } do
    # The successor y of x was forgotten before x arrives (a load of tombstones, then records):
    # the trigger leaves x out, as the oracle does.
    direct_params(
      "T1",
      ~s|INSERT INTO "#{p}".#{@tomb} (tenant, memory_id, scope_kind, scope_id, supersedes, forgotten_at_ms, actor_ref, reason) VALUES ('T1', 'y', 'subject', 's1', 'x', 1, 'a', 'user_request')|,
      []
    )

    insert_rows!(p, "T1", [{"x", nil, 1}])
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == []
    assert current_rows(p) == oracle_current(p)
  end

  # A handler of the Repo's query event runs synchronously on the migration's connection right
  # after the isolation check: it tries to switch the transaction to REPEATABLE READ there.
  def handle_guard(_event, _measurements, meta, parent) do
    if meta.query =~ "transaction_isolation" and
         Process.get(:elz486_guard_seen) == nil do
      Process.put(:elz486_guard_seen, true)

      send(
        parent,
        {:set_after_guard,
         SQL.query(AdminRepo, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", [], log: false)}
      )
    end
  end

  test "ELZ-486 the isolation check fixes the isolation: nothing after it can change it",
       %{m: m, p: p} do
    w!(m, "T1", prop("a"))
    :persistent_term.put({TestMigration, :prefix}, p)
    before = catalog(p)
    handler = "elzoo-memory-record-guard-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:elzoo, :memory_record, :admin_repo, :query],
      &__MODULE__.handle_guard/4,
      self()
    )

    try do
      # The check reads the isolation with a snapshot-taking SELECT, so PostgreSQL refuses the
      # handler's SET TRANSACTION; the failed statement aborts the transaction and nothing is
      # done.
      assert_raise Postgrex.Error, fn ->
        Ecto.Migrator.up(AdminRepo, 6, TestUpgrade, prefix: p, log: false)
      end

      assert_received {:set_after_guard,
                       {:error, %Postgrex.Error{postgres: %{code: :active_sql_transaction}}}}
    after
      :telemetry.detach(handler)
    end

    assert catalog(p) == before
    assert ids(recall!(m, "T1", [{:subject, "s1"}])) == ["a"]
  end

  test "R12-8: stopped/unstarted Repo returns {:error, :unavailable} while unrelated errors raise" do
    defmodule UnstartedMemoryRecordRepo do
      use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
    end

    defmodule MidStopMemoryRecordRepo do
      def in_transaction?, do: false
      def transact(fun), do: UnstartedMemoryRecordRepo.transact(fun)
    end

    defmodule FaultMemoryRecordRepo do
      def in_transaction?, do: false
      def transact(_fun), do: raise(ArgumentError, "bad configuration")
    end

    defmodule PrefixSpoofMemoryRecordRepo do
      def in_transaction?, do: false
      def transact(_fun), do: raise(RuntimeError, "could not lookup Ecto repo unrelated failure")
    end

    stopped = Elzoo.MemoryRecord.new(repo: UnstartedMemoryRecordRepo, prefix: "public")

    assert {:error, :unavailable} =
             Elzoo.MemoryRecord.recall(stopped, "T1", req([{:subject, "s1"}]))

    assert {:error, :unavailable} =
             Elzoo.MemoryRecord.forget(stopped, "T1", %{
               memory_id: "m1",
               forgotten_at_ms: 1_000,
               actor_ref: "op",
               reason: "cleanup"
             })

    assert {:error, :unavailable} =
             Elzoo.MemoryRecord.recall(
               %{stopped | repo: MidStopMemoryRecordRepo},
               "T1",
               req([{:subject, "s1"}])
             )

    assert_raise ArgumentError, "bad configuration", fn ->
      Elzoo.MemoryRecord.recall(
        %{stopped | repo: FaultMemoryRecordRepo},
        "T1",
        req([{:subject, "s1"}])
      )
    end

    assert_raise RuntimeError, "could not lookup Ecto repo unrelated failure", fn ->
      Elzoo.MemoryRecord.recall(
        %{stopped | repo: PrefixSpoofMemoryRecordRepo},
        "T1",
        req([{:subject, "s1"}])
      )
    end

    assert_raise UndefinedFunctionError, fn ->
      Elzoo.MemoryRecord.recall(%{stopped | repo: String}, "T1", req([{:subject, "s1"}]))
    end
  end

  test "R13-1: recall/3 resists CVE-2018-1058 single-arg unnest shadowing under pg_catalog, shadow",
       %{
         m: m,
         p: p,
         role: role
       } do
    w!(m, "T1", prop("m1"))
    shadow = "elzoo_r13_mr_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    Harness.query!(AdminRepo, ~s(CREATE SCHEMA "#{shadow}"))
    on_exit(fn -> Harness.query!(AdminRepo, ~s(DROP SCHEMA IF EXISTS "#{shadow}" CASCADE)) end)

    Harness.query!(
      AdminRepo,
      ~s|CREATE FUNCTION "#{shadow}".unnest(text[]) RETURNS SETOF text LANGUAGE sql IMMUTABLE AS $$SELECT 'hijacked'::text$$|
    )

    Harness.query!(AdminRepo, ~s(GRANT USAGE ON SCHEMA "#{shadow}" TO "#{role}"))

    Harness.start!(ShadowRepo,
      pool_size: 1,
      parameters: [search_path: ~s(pg_catalog, "#{shadow}")],
      after_connect: {Harness, :connect, [role, []]}
    )

    assert {:ok, [["hijacked"]]} =
             ShadowRepo.transaction(fn ->
               Harness.query!(ShadowRepo, "SELECT w.kind FROM unnest($1::text[]) AS w(kind)", [
                 ["fact"]
               ]).rows
             end)

    sr = MR.new(repo: ShadowRepo, prefix: p)
    assert ids(recall!(sr, "T1", [{:subject, "s1"}])) == ["m1"]
  end
end
