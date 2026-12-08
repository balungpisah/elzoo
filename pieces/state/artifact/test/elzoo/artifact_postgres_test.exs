# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/artifact_test_helper.exs", __DIR__)

defmodule Elzoo.ArtifactPostgresTest do
  @moduledoc """
  `state/artifact` scenarios on the ready PostgreSQL Store (ELZOO_TEST_DATABASE_URL,
  fail closed) and the disposable MinIO (ELZOO_TEST_S3_*, fail closed): the
  durable reference lifecycle on the real boundary, CAS conflict mapping and
  the caller-transaction refusal.
  """
  use ExUnit.Case, async: false

  alias Elzoo.Artifact
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.Artifact.TestHelper, as: S3
  alias Elzoo.Artifact.{QuoteOnRepo, QuoteOnTypes, TestRepo}
  alias Elzoo.DurableLog.UnreachableRepo

  defp s3?, do: S3.s3?()

  setup_all do
    {:ok, repo} = TestRepo.start_link(url: H.url!())
    Process.unlink(repo)
    # The module that started the Repo stops it: an idle pool must not outlive its module.
    on_exit(fn -> Supervisor.stop(repo) end)
    H.database_guard!(TestRepo)
    :ok
  end

  setup do
    prefix = H.schema!(TestRepo)
    on_exit(fn -> H.drop!(TestRepo, prefix) end)
    f = H.pg(TestRepo, prefix, S3.config!())
    %{pg: f, prefix: prefix}
  end

  defp id(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  @tag :cleanup_sql_history
  @tag capture_log: true
  @tag timeout: 240_000
  test "cleanup histories reconcile PostgreSQL rows and object bytes", ctx do
    Elzoo.Artifact.CleanupHistory.run(
      :sql,
      pg_fx(ctx),
      "pieces/state/artifact/test/elzoo/artifact_postgres_test.exs"
    )
  end

  @tag capture_log: true
  test "guard_names_the_failure" do
    start_supervised!(
      {QuoteOnRepo,
       url: H.url!(),
       pool_size: 1,
       types: QuoteOnTypes,
       parameters: [quote_all_identifiers: "on"],
       log: false}
    )

    error = assert_raise RuntimeError, fn -> H.database_guard!(QuoteOnRepo) end
    assert error.message =~ "Postgrex.QueryError"
    assert error.message =~ "quote_all_identifiers"
    refute error.message =~ "unreachable"
  end

  @tag capture_log: true
  test "guard_keeps_unreachable_for_connection_errors" do
    url =
      H.url!()
      |> URI.parse()
      |> Map.merge(%{host: "127.0.0.1", port: 1, userinfo: "unused:synthetic-password"})
      |> URI.to_string()

    start_supervised!(
      {UnreachableRepo,
       url: url,
       pool_size: 1,
       connect_timeout: 100,
       timeout: 150,
       queue_target: 10,
       queue_interval: 50,
       backoff_min: 100,
       backoff_max: 100,
       log: false}
    )

    assert_raise RuntimeError,
                 "ELZOO_TEST_DATABASE_URL is unreachable: PostgreSQL tests fail closed (never skipped)",
                 fn -> H.database_guard!(UnreachableRepo) end
  end

  @tag timeout: 180_000
  test "ELZ-531 PostgreSQL seeded reads account for the tail", %{pg: pg} do
    for count <- [0, 3_000], mode <- [:automatic, :compact] do
      Elzoo.Artifact.CheckpointScenarios.history_cost(pg, count, mode)
    end
  end

  @tag timeout: 180_000
  test "ELZ-533 PostgreSQL seeded pages use the selected index paths", ctx do
    {pg, _fake} = pg_fake(ctx)

    for size <- [100, 5_000] do
      Elzoo.Artifact.SelectiveIndexScenarios.page_cost(pg, size)
    end
  end

  test "ELZ-531 PostgreSQL retains through a full anchor during an append", %{pg: pg} do
    Elzoo.Artifact.CheckpointScenarios.retention_race(pg)
  end

  test "ELZ-531 PostgreSQL seeded and full views give matching lifecycle results", %{pg: pg} do
    prefix = H.schema!(TestRepo)
    on_exit(fn -> H.drop!(TestRepo, prefix) end)
    reference = H.pg(TestRepo, prefix, pg.art.object_store)
    Elzoo.Artifact.CheckpointScenarios.equal_views(pg, reference)
  end

  test "ELZ-531 PostgreSQL compaction tolerates append and detects retention races", %{pg: pg} do
    Elzoo.Artifact.CheckpointScenarios.compact_outcomes(pg)
  end

  @tag :index_tree_sql_history
  @tag capture_log: true
  @tag timeout: 240_000
  test "PostgreSQL index trees preserve sampled positions and membership", ctx do
    Elzoo.Artifact.IndexTreeHistory.run(
      :sql,
      pg_fx(ctx),
      "pieces/state/artifact/test/elzoo/artifact_postgres_test.exs"
    )
  end

  test "P1 durable lifecycle: put, head, get, versions, delete on the real Store", %{
    pg: %{art: art}
  } do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    c = H.caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, %{version: 1, state: :committed}} =
             Artifact.put(art, c, aid, H.input("pg-data"))

    assert {:ok, %{version: 1}} = Artifact.head(art, c, aid)
    assert {:ok, %{bytes: "pg-data"}} = Artifact.get(art, c, aid, 1)
    assert {:ok, [%{version: 1}]} = Artifact.versions(art, c, aid)
    assert {:ok, %{record: %{state: :deleted}}} = Artifact.delete(art, c, aid, 1)
    assert {:error, :not_found} = Artifact.head(art, c, aid)
  end

  test "P2 CAS conflict is a typed commit_failed", %{pg: %{art: art}} do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    c = H.caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, %{version: 1}} = Artifact.stage(art, c, aid, H.input("data"))

    # A foreign row written before load is tolerated by a fresh commit.
    stream = "artifact/#{c.tenant}/#{aid}"

    {:ok, rows, request} =
      Elzoo.Artifact.Record.rows(
        stream,
        1,
        [{"foreign", 1, Jason.encode!(%{"v" => 1})}],
        H.fold(),
        H.limits()
      )

    assert {:committed, 2} =
             Elzoo.DurableLog.Store.write(art.store, :append, [stream, 1, rows, []], request)

    # commit re-loads at revision 2, verifies and appends at the fresh head —
    # no stale CAS; the foreign row is ignored by the fold.
    assert {:ok, %{version: 1, state: :committed}} = Artifact.commit(art, c, aid, 1)
    assert {:ok, %{bytes: "data"}} = Artifact.get(art, c, aid, 1)

    # Produce a real conflict: commit reads revision 1, then the injected
    # clock appends a competing row through the actual PostgreSQL Store.
    # The losing commit must not write an artifact_committed row.
    race_id = id("race")
    race_stream = Elzoo.Artifact.Record.stream(c.tenant, race_id)
    assert {:ok, staged} = Artifact.stage(art, c, race_id, H.input("race-data"))
    {staged_rows, _} = H.stream_rows(art.store, race_stream)

    racing = %{
      art
      | clock: fn ->
          H.append_foreign!(art.store, race_stream)
          H.epoch()
        end
    }

    assert {:error, {:commit_failed, %{expected: 1, observed: 2}}} =
             Artifact.commit(racing, c, race_id, 1)

    assert {after_rows, %{revision: 2}} = H.stream_rows(art.store, race_stream)
    assert Enum.take(after_rows, 1) == staged_rows
    assert Enum.map(after_rows, & &1.kind) == ["artifact_staged", "foreign"]

    assert {:ok, %{record: ^staged, object: :verified}} =
             Artifact.status(art, c, %{artifact_id: race_id, version: 1})

    assert {:error, :not_found} = Artifact.head(art, c, race_id)
    assert {:ok, %{state: :committed}} = Artifact.commit(art, c, race_id, 1)
    assert {:ok, %{bytes: "race-data"}} = Artifact.get(art, c, race_id, 1)
  end

  @tag :artifact_index_sql_history
  @tag capture_log: true
  @tag timeout: 240_000
  test "tenant index histories preserve physical PostgreSQL appends and visible pages", ctx do
    Elzoo.Artifact.IndexHistory.run(
      :sql,
      pg_fx(ctx),
      "pieces/state/artifact/test/elzoo/artifact_postgres_test.exs"
    )
  end

  test "P3 staged and committed records are ordinary validated Store rows", %{pg: %{art: art}} do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    c = H.caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, _} = Artifact.put(art, c, aid, H.input("data"))
    {:ok, head} = Elzoo.DurableLog.Store.read(art.store, :head, ["artifact/#{c.tenant}/#{aid}"])
    assert head.revision == 2
    {:ok, rows, _} = Elzoo.DurableLog.read(art.store, "artifact/#{c.tenant}/#{aid}", 1, 10)

    for row <- rows do
      assert :ok = Elzoo.DurableLog.validate_row(row, H.fold(), H.limits())
    end
  end

  test "P4 entry points refuse inside the caller's open transaction", %{pg: %{art: art}} do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    c = H.caller("t-#{id("t")}")
    aid = id("art")

    TestRepo.transaction(fn ->
      assert {:error, :caller_transaction} = Artifact.stage(art, c, aid, H.input("data"))
      assert {:error, :caller_transaction} = Artifact.head(art, c, aid)
      assert {:error, :caller_transaction} = Artifact.delete_all(art, c, aid)
    end)

    # sweep_unrecorded/4 refuses before its list: with an object store that answers every
    # request 500, a list that ran first would give object_store_unknown instead.
    {port, _} = H.stub({:reply, H.response(500, [])})
    stub = %{art | object_store: H.stub_config(port)}

    TestRepo.transaction(fn ->
      assert {:error, :caller_transaction} = Artifact.sweep_unrecorded(stub, c, aid)
      assert {:error, :caller_transaction} = Artifact.sweep_unrecorded(stub, c, aid, page_size: 1)
    end)
  end

  @tag :sweep_sql_history
  @tag capture_log: true
  @tag timeout: 240_000
  test "page walks agree with the fresh PostgreSQL version snapshot", ctx do
    Elzoo.Artifact.PageSweepHistory.run(
      :sql,
      pg_fx(ctx),
      "pieces/state/artifact/test/elzoo/artifact_postgres_test.exs"
    )
  end

  # ── ELZ-487 on the PostgreSQL Store ──────────────────────────────────

  alias Elzoo.Artifact.DeleteAllScenarios, as: E

  defp pg_fx(%{pg: f}) do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: f.art, clock: f.clock, store: f.art.store, object_store: S3.config!()}
  end

  defp pg_fake(%{prefix: prefix}) do
    {config, pid} = H.fake_s3()
    f = H.pg(TestRepo, prefix, config)
    {%{art: f.art, clock: f.clock, store: f.art.store, object_store: config}, pid}
  end

  test("PE1 put/5 aborts the version whose commit lost the CAS", ctx,
    do: E.put_cas_loss(pg_fx(ctx))
  )

  test("PE2 put/5 aborts every version when the retries are spent", ctx,
    do: E.put_spent_retries(pg_fx(ctx))
  )

  test("PE3 put/5 aborts after a verification failure", ctx, do: E.put_verify_failures(pg_fx(ctx)))

  test "PE4 put/5 keeps the version after unknown outcomes", ctx do
    {fx, pid} = pg_fake(ctx)
    E.put_keeps(fx, pid)
  end

  test "PE11 put/5 aborts after a size mismatch at verification", ctx do
    {fx, pid} = pg_fake(ctx)
    E.put_size_mismatch(fx, pid)
  end

  test("PE12 put/5 aborts after staging_expired, access_denied and expired", ctx,
    do: E.put_gate_failures(pg_fx(ctx))
  )

  test("PE13 put/5 tries an abort that lost its CAS again", ctx, do: E.put_abort_retry(pg_fx(ctx)))

  test "PE14 delete_all/3 keeps an uncertain young upload unsettled", ctx do
    {fx, pid} = pg_fake(ctx)
    E.delete_all_late_upload(fx, pid)
  end

  test "PE16 delete_all/3 probe B: the TTL point between two passes", ctx do
    {fx, pid} = pg_fake(ctx)
    E.delete_all_probe_b(fx, pid)
  end

  test "PE17 delete_all/3 settled invariant across interleavings", ctx do
    {fx, pid} = pg_fake(ctx)
    E.delete_all_interleavings(fx, pid)
  end

  test("PE15 delete_all/3 sweeps a version staged after its last deletion append", ctx,
    do: E.delete_all_stage_after_last_append(pg_fx(ctx))
  )

  test("PE5 delete_all/3 removes every version", ctx, do: E.delete_all_versions(pg_fx(ctx)))

  test("PE6 delete_all/3 reaps a due version and refuses a denied one", ctx,
    do: E.delete_all_due_and_refused(pg_fx(ctx))
  )

  test "PE7 delete_all/3 reports a refused object delete and retries it", ctx do
    {fx, pid} = pg_fake(ctx)
    E.delete_all_refused_object(fx, pid)
  end

  test("PE8 delete_all/3 reloads after a conflict", ctx, do: E.delete_all_conflicts(pg_fx(ctx)))
  test("PE9 delete_all/3 moves versions in batches", ctx, do: E.delete_all_batches(pg_fx(ctx)))

  # ── ELZ-491 on the PostgreSQL Store ──────────────────────────────────

  @tag :artifact_checkpoint_sql_history
  @tag capture_log: true
  @tag timeout: 240_000
  test "checkpoint histories preserve PostgreSQL retention floors and tail rows", ctx do
    Elzoo.Artifact.CheckpointHistory.run(
      :sql,
      pg_fx(ctx),
      "pieces/state/artifact/test/elzoo/artifact_postgres_test.exs"
    )
  end

  alias Elzoo.Artifact.RecordFirstScenarios, as: R

  test("PR1 a stage that loses its record append writes no byte", ctx, do: R.stage_race(pg_fx(ctx)))
  test("PR2 put/5 through the same race records every key", ctx, do: R.put_race(pg_fx(ctx)))

  test "PR3 no object put without a staging record", ctx do
    {fx, pid} = pg_fake(ctx)
    R.no_put_without_record(fx, pid)
  end

  test "PR4 refused, acknowledged and unknown object puts after the record", ctx do
    {fx, pid} = pg_fake(ctx)
    R.upload_outcomes(fx, pid)
  end

  test("PR5 a staged object never committed is reaped with its bytes", ctx,
    do: R.staged_never_committed(pg_fx(ctx))
  )

  test("PR6 a staging record of the base revision still commits", ctx,
    do: R.old_record_shape(pg_fx(ctx))
  )

  test "PR8 a never-committed version is unsettled until staging_ttl_ms", ctx do
    {fx, pid} = pg_fake(ctx)
    R.never_committed_unsettled(fx, pid)
  end

  test("PR7 sweep_unrecorded/4 on the PostgreSQL Store", ctx, do: R.sweep(pg_fx(ctx)))

  test("PR11 a commit before the stage's own PUT finds nothing under the stage's key", ctx,
    do: R.commit_before_own_put(pg_fx(ctx))
  )

  test("PR10 sweep_unrecorded/4 keeps a legacy orphan that a stage may still claim", ctx,
    do: R.sweep_keeps_claimable(pg_fx(ctx))
  )

  test("PR9 sweep_unrecorded/4 fails closed before it deletes anything", ctx,
    do: R.sweep_fails_closed(pg_fx(ctx))
  )

  test "ELZ-532 PostgreSQL recovers from a pruned right-edge link", %{pg: pg} do
    Elzoo.Artifact.SelectiveScenarios.right_edge_retention(pg)
  end

  @tag timeout: 180_000
  test "ELZ-532 PostgreSQL seeded reads and threshold writes follow requested paths", %{pg: pg} do
    for {versions, depth} <- [{40, 2}, {800, 4}] do
      Elzoo.Artifact.SelectiveScenarios.read_cost(pg, versions, depth)
    end
  end

  @tag timeout: 180_000
  test "ELZ-534 PostgreSQL and MinIO selective cleanup count", %{pg: pg} do
    for count <- [50, 500], operation <- [:reap, :delete_all] do
      Elzoo.Artifact.CleanupScenarios.cost(pg, nil, count, operation)
    end
  end

  @tag :artifact_sql_history
  @tag capture_log: true
  @tag timeout: 240_000
  test "bounded version histories agree with PostgreSQL and object bytes", ctx do
    Elzoo.Artifact.VersionHistory.run(
      :sql,
      pg_fx(ctx),
      "pieces/state/artifact/test/elzoo/artifact_postgres_test.exs"
    )
  end
end
