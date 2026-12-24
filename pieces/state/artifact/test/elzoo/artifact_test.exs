# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/artifact_test_helper.exs", __DIR__)

defmodule Elzoo.ArtifactTest do
  @moduledoc """
  `state/artifact` scenarios on the volatile Memory Store double and the
  disposable MinIO object store (`ELZOO_TEST_S3_*`, fail closed) plus loopback
  stubs for outcomes a real server cannot produce on demand. Finite named
  scenarios, not proofs.
  """
  use ExUnit.Case, async: false

  alias Elzoo.Artifact
  alias Elzoo.Artifact.{Record, TestClock}
  alias Elzoo.Artifact.TestHelper, as: H
  alias Elzoo.Artifact.TestHelper, as: S3

  @cure :"Cure.Elzoo.Artifact"
  @source File.read!(Path.expand("../../cure/elzoo/artifact.cure", __DIR__))
  @roots Mix.Project.config() |> Keyword.get(:cure_paths, ["cure"]) |> Enum.map(&Path.expand/1)
  @laws ~w(absent_principal_denies missing_scope_denies terms_passed_then_expiry
           live_before_permits expired_at_refuses expired_after_refuses
           staged_commit_commits staged_abort_deletes staged_delete_refuses staged_reap_deletes
           committed_commit_stays committed_delete_deletes committed_reap_deletes
           committed_abort_refuses deleted_refuses
           staged_erase_deletes committed_due_erase_deletes committed_live_erase_deletes)

  @tag :artifact_index_memory_history
  @tag timeout: 240_000
  test "tenant index histories preserve raw membership and visible pages" do
    fx = H.memory(object_store: H.config!())

    try do
      Elzoo.Artifact.IndexHistory.run(
        :memory,
        fx,
        "pieces/state/artifact/test/elzoo/artifact_test.exs"
      )
    after
      GenServer.stop(fx.memory)
      GenServer.stop(fx.clock)
    end
  end

  defp law_line(law) do
    @source
    |> String.split("\n")
    |> Enum.find_index(&String.contains?(&1, "fn #{law}("))
    |> Kernel.+(1)
  end

  defp s3?, do: S3.s3?()

  defp memory(opts \\ []) do
    object_store =
      Keyword.get_lazy(opts, :object_store, fn ->
        if s3?(), do: S3.config!(), else: S3.stub_config(S3.closed_port())
      end)

    H.memory(Keyword.put(opts, :object_store, object_store))
  end

  defp caller(tenant, opts \\ []), do: H.caller(tenant, opts)

  defp id(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  @tag :cleanup_memory_history
  @tag timeout: 240_000
  test "cleanup histories reconcile the journal, replies and physical bytes" do
    fx = H.memory(object_store: H.config!())

    try do
      Elzoo.Artifact.CleanupHistory.run(
        :memory,
        fx,
        "pieces/state/artifact/test/elzoo/artifact_test.exs"
      )
    after
      GenServer.stop(fx.memory)
      GenServer.stop(fx.clock)
    end
  end

  # ── construction and validation ─────────────────────────────────────

  test "A1 construction validates bindings and bounds" do
    assert {:error, {:invalid, :store}} =
             Artifact.new(store: nil, object_store: S3.stub_config(S3.closed_port()))

    m = H.memory(object_store: S3.stub_config(S3.closed_port()))
    assert {:error, {:invalid, :object_store}} = Artifact.new(store: m.store, object_store: nil)

    assert {:error, {:invalid, :max_metadata_bytes}} =
             Artifact.new(
               store: m.store,
               object_store: S3.stub_config(S3.closed_port()),
               max_metadata_bytes: 0
             )

    assert {:error, {:invalid, :hash_format}} =
             Artifact.new(
               store: m.store,
               object_store: S3.stub_config(S3.closed_port()),
               hash_format: 0
             )

    assert {:error, {:invalid, :staging_ttl_ms}} =
             Artifact.new(
               store: m.store,
               object_store: S3.stub_config(S3.closed_port()),
               staging_ttl_ms: 0
             )
  end

  test "ELZ-531 validates the checkpoint floor and construction options" do
    %{art: art, store: {module, store_opts}} =
      H.memory(object_store: S3.stub_config(S3.closed_port()))

    floor = store_opts.limits.max_record_bytes + 1_024
    below = put_in(store_opts.limits.max_checkpoint_bytes, floor - 1)
    at_floor = put_in(store_opts.limits.max_checkpoint_bytes, floor)
    opts = [object_store: art.object_store, store: {module, below}]

    assert {:error, {:invalid, :max_checkpoint_bytes}} = Artifact.new(opts)
    assert {:ok, %{checkpoint_rows: :never}} = Artifact.new(opts ++ [checkpoint_rows: :never])

    assert {:ok, %{checkpoint_rows: 64, checkpoint_chunk_records: 64, checkpoint_fanout: 64}} =
             Artifact.new(Keyword.put(opts, :store, {module, at_floor}))

    for {option, value} <- [
          checkpoint_rows: 15,
          checkpoint_rows: 100_001,
          checkpoint_chunk_records: 0,
          checkpoint_chunk_records: 4_097,
          checkpoint_fanout: 1,
          checkpoint_fanout: 257
        ] do
      assert {:error, {:invalid, ^option}} =
               Artifact.new(
                 opts
                 |> Keyword.put(:store, {module, at_floor})
                 |> Keyword.put(option, value)
               )
    end
  end

  test "A2 every entry point refuses malformed callers and subjects before effects" do
    {m, fake} = fake_memory()
    art = %{m.art | store: {Elzoo.Artifact.EffectGuard, self()}}
    c = caller("t1")

    for bad <- [
          nil,
          %{},
          Map.delete(c, :principal),
          Map.delete(c, :scopes),
          %{c | principal: nil},
          %{c | scopes: nil},
          %{c | scopes: [nil]},
          %{c | scopes: ["read" | :malformed]}
        ] do
      assert_invalid_subject(art, bad, "a1", 1)
      assert {:error, :invalid} = Artifact.list(art, bad, 10, nil)
    end

    for bad <- [nil, 1, "a/b", "..", ".", "a b", "", "x" <> String.duplicate("y", 65)] do
      assert_invalid_subject(art, c, bad, 1)
      assert_invalid_subject(art, %{c | tenant: bad}, "a1", 1)
      assert {:error, :invalid} = Artifact.list(art, %{c | tenant: bad}, 10, nil)
    end

    for bad <- [nil, 0, -1, 1.0, "1", %{}] do
      assert {:error, :invalid} = Artifact.commit(art, c, "a1", bad)
      assert {:error, :invalid} = Artifact.get(art, c, "a1", bad)
      assert {:error, :invalid} = Artifact.delete(art, c, "a1", bad)
      assert {:error, :invalid} = Artifact.abort(art, c, %{artifact_id: "a1", version: bad})
      assert {:error, :invalid} = Artifact.status(art, c, %{artifact_id: "a1", version: bad})
    end

    for bad <- [nil, %{}, %{artifact_id: "a1"}, %{version: 1}] do
      assert {:error, :invalid} = Artifact.abort(art, c, bad)
      assert {:error, :invalid} = Artifact.status(art, c, bad)
    end

    assert {:error, :invalid} = Artifact.stage(art, c, "a1", nil)
    assert {:error, :invalid} = Artifact.put(art, c, "a1", nil)
    assert {:error, :invalid} = Artifact.list(art, c, 0, nil)
    assert {:error, :invalid} = Artifact.list(art, c, 10, -1)
    refute_received :artifact_store_effect
    assert H.fake_requests(fake) == []
  end

  defp assert_invalid_subject(art, c, aid, version) do
    results = [
      Artifact.stage(art, c, aid, H.input("b")),
      Artifact.put(art, c, aid, H.input("b")),
      Artifact.new_version(art, c, aid, H.input("b")),
      Artifact.head(art, c, aid),
      Artifact.versions(art, c, aid),
      Artifact.reap(art, c, aid),
      Artifact.commit(art, c, aid, version),
      Artifact.get(art, c, aid, version),
      Artifact.delete(art, c, aid, version),
      Artifact.abort(art, c, %{artifact_id: aid, version: version}),
      Artifact.status(art, c, %{artifact_id: aid, version: version}),
      Artifact.delete_all(art, c, aid),
      Artifact.sweep_unrecorded(art, c, aid)
    ]

    assert Enum.all?(results, &(&1 == {:error, :invalid})), inspect(results)
  end

  test "A3 too_large and metadata bound" do
    %{art: art} = memory(max_bytes: 4)
    assert {:error, :too_large} = Artifact.stage(art, caller("t1"), "a1", H.input("12345"))

    assert {:error, :too_large} =
             Artifact.stage(
               art,
               caller("t1"),
               "a1",
               H.input("1234", metadata: %{"k" => String.duplicate("v", 600)})
             )
  end

  # ── lifecycle against MinIO ──────────────────────────────────────────

  test "L1 put/head/get/versions roundtrip" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, rec} = Artifact.put(art, c, aid, H.input("hello"))
    assert rec.version == 1 and rec.state == :committed
    assert {:ok, rec} = Artifact.head(art, c, aid)
    assert rec.sha256 == Record.content_hash(1, "hello")
    assert {:ok, %{bytes: "hello", record: ^rec}} = Artifact.get(art, c, aid, :head)
    assert {:ok, [%{version: 1}]} = Artifact.versions(art, c, aid)
  end

  @tag :sweep_memory_history
  @tag timeout: 240_000
  test "page walks preserve claimable and recorded objects across interruption" do
    fx = H.memory(object_store: H.config!())

    try do
      Elzoo.Artifact.PageSweepHistory.run(
        :memory,
        fx,
        "pieces/state/artifact/test/elzoo/artifact_test.exs"
      )
    after
      GenServer.stop(fx.memory)
      GenServer.stop(fx.clock)
    end
  end

  test "L2 new_version increments and head follows" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, %{version: 1}} = Artifact.put(art, c, aid, H.input("one"))
    assert {:ok, %{version: 2}} = Artifact.new_version(art, c, aid, H.input("two"))
    assert {:ok, %{version: 2}} = Artifact.head(art, c, aid)
    assert {:ok, %{bytes: "one"}} = Artifact.get(art, c, aid, 1)
    assert {:ok, [%{version: 1}, %{version: 2}]} = Artifact.versions(art, c, aid)
    assert {:error, :not_found} = Artifact.new_version(art, c, id("missing"), H.input("x"))
  end

  test "L3 cross-tenant lookup is :not_found, never :access_denied" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art} = memory()
    a = caller("ta-#{id("t")}")
    b = caller("tb-#{id("t")}")
    aid = id("art")

    assert {:ok, _} = Artifact.put(art, a, aid, H.input("data"))
    assert {:error, :not_found} = Artifact.head(art, b, aid)
    assert {:error, :not_found} = Artifact.get(art, b, aid, 1)
    assert {:error, :not_found} = Artifact.versions(art, b, aid)
    assert {:error, :not_found} = Artifact.status(art, b, %{artifact_id: aid, version: 1})
  end

  test "L4 recorded access terms deny principal and scope; a hash never grants access" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")
    access = %{tenant: c.tenant, principals: ["alice"], scopes: ["read"]}

    assert {:ok, _} = Artifact.put(art, c, aid, H.input("data", access: access))

    assert {:error, :access_denied} =
             Artifact.head(art, caller(c.tenant, principal: "bob", scopes: ["read"]), aid)

    assert {:error, :access_denied} =
             Artifact.head(art, caller(c.tenant, principal: "alice", scopes: []), aid)

    assert {:error, :access_denied} =
             Artifact.status(art, c, %{artifact_id: aid, version: 1})

    # Knowing the content hash does not help the denied caller.
    assert {:error, :access_denied} =
             Artifact.get(art, caller(c.tenant, principal: "bob", scopes: ["read"]), aid, 1)

    assert {:ok, %{version: 1}} =
             Artifact.head(art, caller(c.tenant, principal: "alice", scopes: ["read"]), aid)
  end

  test "L5 expired access is :expired on every read path" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art, clock: clock} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, _} =
             Artifact.put(
               art,
               c,
               aid,
               H.input("data", access_expires_at_unix_ms: H.epoch() + 1_000)
             )

    TestClock.advance(clock, 2_000)
    assert {:error, :expired} = Artifact.head(art, c, aid)
    assert {:error, :expired} = Artifact.get(art, c, aid, 1)
    assert {:error, :expired} = Artifact.versions(art, c, aid)
    assert {:error, :expired} = Artifact.delete(art, c, aid, 1)
    assert {:error, :expired} = Artifact.status(art, c, %{artifact_id: aid, version: 1})
    assert {:ok, %{entries: []}} = Artifact.list(art, c, 10, nil)
  end

  test "L6 tampered bytes are an integrity_mismatch, never served" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art, object_store: os} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, rec} = Artifact.put(art, c, aid, H.input("good"))
    assert %{status: :committed} = Elzoo.ObjectStore.put(os, rec.object_key, "evil")

    assert {:error, {:integrity_mismatch, %{expected: expected}}} = Artifact.get(art, c, aid, 1)
    assert expected == rec.sha256
  end

  test "L7 commit refuses absent object evidence" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art, object_store: os} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, rec} = Artifact.stage(art, c, aid, H.input("data"))
    assert %{status: :committed} = Elzoo.ObjectStore.delete(os, rec.object_key)
    assert {:error, {:commit_failed, %{evidence: :absent}}} = Artifact.commit(art, c, aid, 1)

    assert {:ok, %{record: %{state: :staging}}} =
             Artifact.status(art, c, %{artifact_id: aid, version: 1})
  end

  test "L8 unknown put persists uncertain staging; status exposes it; no blind re-put" do
    {port, _ref} = S3.stub(:silent)
    %{art: art} = memory(object_store: S3.stub_config(port, default_deadline_ms: 300))
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, rec} = Artifact.stage(art, c, aid, H.input("data"))
    assert rec.upload == :uncertain and rec.state == :staging

    assert {:ok, %{record: %{upload: :uncertain}, object: {:unknown, _}}} =
             Artifact.status(art, c, %{artifact_id: aid, version: 1})

    assert {:error, {:object_store_unknown, _}} = Artifact.commit(art, c, aid, 1)
  end

  @tag :artifact_checkpoint_memory_history
  @tag timeout: 240_000
  test "checkpoint histories preserve artifact versions through retention" do
    fx = H.memory(object_store: H.config!())

    try do
      Elzoo.Artifact.CheckpointHistory.run(
        :memory,
        fx,
        "pieces/state/artifact/test/elzoo/artifact_test.exs"
      )
    after
      GenServer.stop(fx.memory)
      GenServer.stop(fx.clock)
    end
  end

  test "L9 staging past its ttl is :staging_expired" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art, clock: clock} = memory(staging_ttl_ms: 1_000)
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, _} = Artifact.stage(art, c, aid, H.input("data"))
    TestClock.advance(clock, 1_500)
    assert {:error, :staging_expired} = Artifact.commit(art, c, aid, 1)
  end

  test "L10 abort deletes the record and best-effort the bytes" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art, object_store: os} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, rec} = Artifact.stage(art, c, aid, H.input("data"))

    assert {:ok, %{record: %{state: :deleted}, object: :deleted}} =
             Artifact.abort(art, c, %{artifact_id: aid, version: 1})

    assert %{status: :absent} = Elzoo.ObjectStore.head(os, rec.object_key)
    assert {:error, :deleted} = Artifact.abort(art, c, %{artifact_id: aid, version: 1})
  end

  test "L11 delete and reap honor retention" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art, clock: clock, object_store: os} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, rec} =
             Artifact.put(art, c, aid, H.input("data", retain_until_unix_ms: H.epoch() + 1_000))

    assert {:error, {:invalid, :state}} = Artifact.abort(art, c, %{artifact_id: aid, version: 1})
    assert {:ok, %{object: :deleted}} = Artifact.delete(art, c, aid, 1)
    assert %{status: :absent} = Elzoo.ObjectStore.head(os, rec.object_key)
    assert {:error, :deleted} = Artifact.get(art, c, aid, 1)
    assert {:error, :deleted} = Artifact.delete(art, c, aid, 1)

    # retention expiry: committed record reaped
    aid2 = id("art")

    assert {:ok, rec2} =
             Artifact.put(art, c, aid2, H.input("data2", retain_until_unix_ms: H.epoch() + 1_000))

    TestClock.advance(clock, 2_000)
    assert {:ok, %{reaped: [1], object: %{1 => :deleted}}} = Artifact.reap(art, c, aid2)
    assert %{status: :absent} = Elzoo.ObjectStore.head(os, rec2.object_key)
    assert {:error, :deleted} = Artifact.get(art, c, aid2, 1)
    assert {:ok, %{reaped: []}} = Artifact.reap(art, c, aid2)
  end

  test "L12 expired-access records are reaped too" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art, clock: clock} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, _} =
             Artifact.put(art, c, aid, H.input("data", access_expires_at_unix_ms: H.epoch() + 500))

    TestClock.advance(clock, 1_000)
    assert {:error, :expired} = Artifact.head(art, c, aid)
    assert {:ok, %{reaped: [1]}} = Artifact.reap(art, c, aid)
  end

  test "L13 list is tenant-scoped, bounded and access-filtered" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art} = memory()
    c = caller("t-#{id("t")}")
    other = caller("t-#{id("t")}")

    for i <- 1..3,
        do: assert({:ok, _} = Artifact.put(art, c, "art-#{i}-#{id("x")}", H.input("b#{i}")))

    assert {:ok, %{entries: entries, cursor: nil}} = Artifact.list(art, c, 10, nil)
    assert length(entries) == 3
    assert {:ok, %{entries: []}} = Artifact.list(art, other, 10, nil)

    # bounded page
    assert {:ok, %{entries: first, cursor: cur}} = Artifact.list(art, c, 2, nil)
    assert length(first) == 2 and is_integer(cur)
    assert {:ok, %{entries: rest}} = Artifact.list(art, c, 2, cur)
    assert length(rest) >= 1

    denied_id = id("denied")
    expired_id = id("expired")

    assert {:ok, _} =
             Artifact.put(
               art,
               c,
               denied_id,
               H.input("private", access: %{tenant: c.tenant, principals: ["alice"], scopes: :any})
             )

    assert {:ok, _} =
             Artifact.put(
               art,
               c,
               expired_id,
               H.input("expired", access_expires_at_unix_ms: H.epoch())
             )

    assert {:ok, %{entries: filtered, cursor: nil}} = Artifact.list(art, c, 100, nil)
    assert MapSet.new(filtered, & &1.artifact_id) == MapSet.new(entries, & &1.artifact_id)
    refute Enum.any?(filtered, &(&1.artifact_id in [denied_id, expired_id]))
    assert {:error, :access_denied} = Artifact.status(art, c, %{artifact_id: denied_id, version: 1})
    assert {:error, :expired} = Artifact.status(art, c, %{artifact_id: expired_id, version: 1})
  end

  test "L14 hash_format is stored and verification uses the record's format" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art1, store: store} = memory(hash_format: 1)
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, r1} = Artifact.put(art1, c, aid, H.input("data"))
    assert r1.hash_format == 1 and r1.sha256 == Record.content_hash(1, "data")

    # A declared migration: a second construction stamps format 2; the old
    # record still verifies under its stored format, never reinterpreted.
    {:ok, clock} = TestClock.start_link(H.epoch())

    {:ok, art2} =
      Artifact.new(
        store: store,
        object_store: S3.config!(),
        clock: {:manual, clock},
        hash_format: 2
      )

    assert {:ok, r2} = Artifact.new_version(art2, c, aid, H.input("data"))
    assert r2.hash_format == 2 and r2.sha256 == Record.content_hash(2, "data")
    assert r2.sha256 != r1.sha256
    assert {:ok, %{bytes: "data"}} = Artifact.get(art2, c, aid, 1)
    assert {:ok, %{bytes: "data"}} = Artifact.get(art2, c, aid, 2)
  end

  test "L15 no credential or byte content in results, errors, inspect or events" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art} = memory()
    c = caller("t-#{id("t")}")
    secret = S3.secret!()

    assert {:ok, rec} = Artifact.put(art, c, id("art"), H.input("secret-bytes"))
    text = inspect(rec, limit: :infinity, printable_limit: :infinity, structs: false)
    refute String.contains?(text, secret)
    refute String.contains?(text, "secret-bytes")

    # the Piece source never reads the environment
    lib = Path.expand("../../lib/elzoo", __DIR__)

    files =
      Path.wildcard(Path.join(lib, "artifact.ex")) ++
        Path.wildcard(Path.join(lib, "artifact/**/*.ex"))

    assert length(files) >= 3
    assert Enum.any?(files, &(Path.basename(&1) == "artifact.ex"))

    for file <- files do
      refute File.read!(file) =~ "System.get_env"
    end
  end

  test "L16 telemetry events are emitted with bounded metadata" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")

    test_pid = self()

    :telemetry.attach_many(
      {:artifact_test, self()},
      Elzoo.Artifact.Telemetry.events(),
      fn event, measurements, metadata, _ ->
        send(test_pid, {:ev, event, measurements, metadata})
      end,
      nil
    )

    assert {:ok, _} = Artifact.put(art, c, aid, H.input("data"))
    assert {:ok, %{object: :deleted}} = Artifact.delete(art, c, aid, 1)

    assert_received {:ev, [:elzoo, :artifact, :staged], %{size_bytes: 4, version: 1}, meta1}
    assert meta1.artifact_id == aid and meta1.upload == :committed
    assert_received {:ev, [:elzoo, :artifact, :committed], %{size_bytes: 4, version: 1}, _}

    assert_received {:ev, [:elzoo, :artifact, :deleted], %{version: 1},
                     %{cause: :delete, object: :deleted}}

    :telemetry.detach({:artifact_test, self()})
  end

  test "L17 integrity_failure event fires on mismatch" do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    %{art: art, object_store: os} = memory()
    c = caller("t-#{id("t")}")
    aid = id("art")
    test_pid = self()

    :telemetry.attach(
      {:artifact_test2, self()},
      [:elzoo, :artifact, :integrity_failure],
      fn event, m, d, _ -> send(test_pid, {:ev, event, m, d}) end,
      nil
    )

    assert {:ok, rec} = Artifact.put(art, c, aid, H.input("good"))
    assert %{status: :committed} = Elzoo.ObjectStore.put(os, rec.object_key, "evil")
    assert {:error, {:integrity_mismatch, _}} = Artifact.get(art, c, aid, 1)
    assert_received {:ev, [:elzoo, :artifact, :integrity_failure], %{version: 1}, %{via: :get}}

    assert {:ok, %{object: :mismatch}} =
             Artifact.status(art, c, %{artifact_id: aid, version: 1})

    assert_received {:ev, [:elzoo, :artifact, :integrity_failure], %{version: 1}, %{via: :status}}

    :telemetry.detach({:artifact_test2, self()})
  end

  test "L18 laws compile and audit clean; four negative controls are rejected" do
    assert {:module, @cure} = Code.ensure_loaded(@cure)
    assert {:ok, env} = Cure.Compiler.check_source(@source, source_roots: @roots)
    report = Cure.Audit.Ledger.audit_env(env)

    for key <- [:axioms, :holes, :unresolved, :unaudited, :opaque, :not_proven_total],
        do: assert(Map.fetch!(report, key) == [])

    assert report.absurd == 0
    exports = @cure.module_info(:exports) |> Enum.map(&elem(&1, 0))
    for law <- @laws, do: assert(String.to_atom(law) in exports, "law #{law} not exported")
    IO.puts("ELZ-096 laws compiled: #{length(@laws)}")

    negatives = [
      {"PermitExpired", "expired_after_refuses", "StampAfter() -> AccessExpired()",
       "StampAfter() -> AccessPermit()"},
      {"DeniedTermsPermit", "absent_principal_denies", "not principal_present -> AccessDenied()",
       "not principal_present -> AccessPermit()"},
      {"StagingDeletePermits", "staged_delete_refuses",
       "EvReap() -> GoTo(VDeleted())\n          EvDelete() -> RefuseInvalid()",
       "EvReap() -> GoTo(VDeleted())\n          EvDelete() -> GoTo(VCommitted())"},
      {"FalseTransition", "committed_abort_refuses",
       "step(VCommitted(), EvAbort()), RefuseInvalid()) =\n    reflexive(RefuseInvalid())",
       "step(VCommitted(), EvAbort()), GoTo(VCommitted())) =\n    reflexive(GoTo(VCommitted()))"}
    ]

    for {name, law, from, to} <- negatives do
      assert String.contains?(@source, from), "negative #{name}: pattern missing"

      wrong =
        @source
        |> String.replace("mod Elzoo.Artifact", "mod Elzoo." <> name)
        |> String.replace(from, to)

      assert {:error,
              {:codegen_error, {:source_context, {:conversion_failure, _, _}, %{line: line}}}} =
               Cure.Compiler.compile_and_load(wrong, source_roots: @roots)

      assert line in [law_line(law), law_line(law) + 1],
             "negative #{name} failed at line #{line}, law #{law} at #{law_line(law)}"

      IO.puts("ELZ-096 negative rejected in #{law}: #{name}")
    end
  end

  test "L19 pure decision tables match the law-covered Cure tables" do
    cure = :"Cure.Elzoo.Artifact"

    assert apply(cure, :decide, [true, true, :StampBefore]) == :AccessPermit
    assert apply(cure, :decide, [false, true, :StampBefore]) == :AccessDenied
    assert apply(cure, :decide, [false, true, :StampAfter]) == :AccessDenied
    assert apply(cure, :decide, [true, false, :StampBefore]) == :AccessDenied
    assert apply(cure, :decide, [true, true, :StampSame]) == :AccessExpired
    assert apply(cure, :decide, [true, true, :StampAfter]) == :AccessExpired

    assert apply(cure, :step, [:VStaging, :EvCommit]) == {:GoTo, :VCommitted}
    assert apply(cure, :step, [:VStaging, :EvDelete]) == :RefuseInvalid
    assert apply(cure, :step, [:VCommitted, :EvAbort]) == :RefuseInvalid
    assert apply(cure, :step, [:VDeleted, :EvCommit]) == :RefuseDeleted
    assert apply(cure, :step, [:VCommitted, :EvCommit]) == {:GoTo, :VCommitted}
  end

  # ── review fixes: append gate, per-version filtering, retention, damage,
  #    cleanup retry and list propagation (FakeS3 + Memory Store) ────────

  defp fake_memory do
    {config, pid} = H.fake_s3()
    {H.memory(object_store: config), pid}
  end

  test "FakeS3 releases its listener on shutdown and an independent fixture works" do
    {first_config, first} = H.fake_s3()
    first_port = Elzoo.Artifact.FakeS3.port(first)
    {second_config, second} = H.fake_s3()

    try do
      assert %{status: :committed} =
               Elzoo.ObjectStore.put(first_config, "fixture/first", "record")

      assert :ok = GenServer.stop(first)

      assert {:error, :econnrefused} =
               :gen_tcp.connect({127, 0, 0, 1}, first_port, [:binary], 500)

      assert %{status: :committed} =
               Elzoo.ObjectStore.put(second_config, "fixture/second", "record")
    after
      if Process.alive?(first), do: GenServer.stop(first)
      if Process.alive?(second), do: GenServer.stop(second)
    end
  end

  test "L20 new_version and commit enforce the committed head's recorded access" do
    {m, _pid} = fake_memory()
    %{art: art} = m
    t = "t-#{id("t")}"
    owner = caller(t, principal: "alice", scopes: ["read"])
    denied = caller(t, principal: "mallory", scopes: ["read"])
    aid = id("art")

    access = %{tenant: t, principals: ["alice"], scopes: ["read"]}
    assert {:ok, _} = Artifact.put(art, caller(t), aid, H.input("v1", access: access))

    # the early gate refuses before any byte is staged
    assert {:error, :access_denied} = Artifact.new_version(art, denied, aid, H.input("evil"))
    assert {:ok, %{version: 1}} = Artifact.head(art, owner, aid)

    # the hard gate at commit covers the manual stage+commit bypass
    assert {:ok, staged} = Artifact.stage(art, denied, aid, H.input("evil"))
    assert staged.state == :staging and staged.version == 2
    assert {:error, :access_denied} = Artifact.commit(art, denied, aid, 2)
    assert {:ok, %{version: 1, state: :committed}} = Artifact.head(art, owner, aid)

    # the head-authorized caller appends; the orphaned staging keeps v2, so
    # the new head is v3 — version numbers are never reused
    assert {:ok, %{version: 3}} = Artifact.new_version(art, owner, aid, H.input("v3"))
    assert {:ok, %{version: 3}} = Artifact.head(art, owner, aid)
  end

  test "L21 an expired committed head gates appends with :expired" do
    {m, _pid} = fake_memory()
    %{art: art, clock: clock} = m
    t = "t-#{id("t")}"
    c = caller(t)
    aid = id("art")

    assert {:ok, _} =
             Artifact.put(art, c, aid, H.input("v1", access_expires_at_unix_ms: H.epoch() + 500))

    assert {:ok, staged} = Artifact.stage(art, c, aid, H.input("v2"))
    TestClock.advance(clock, 1_000)

    assert {:error, :expired} = Artifact.new_version(art, c, aid, H.input("v3"))
    assert {:error, :expired} = Artifact.commit(art, c, aid, staged.version)
    assert {:error, :expired} = Artifact.head(art, c, aid)
  end

  test "L22 versions filters each record by its own recorded terms" do
    {m, _pid} = fake_memory()
    %{art: art} = m
    t = "t-#{id("t")}"
    aid = id("art")
    alice = caller(t, principal: "alice", scopes: ["read"])
    bob = caller(t, principal: "bob", scopes: ["read"])

    # v1 is alice-only; v2 — committed by alice, the head-authorized caller —
    # widens to alice+bob under the documented rule
    assert {:ok, _} =
             Artifact.put(
               art,
               caller(t),
               aid,
               H.input("v1", access: %{tenant: t, principals: ["alice"], scopes: ["read"]})
             )

    assert {:ok, %{version: 2}} =
             Artifact.new_version(
               art,
               alice,
               aid,
               H.input("v2", access: %{tenant: t, principals: ["alice", "bob"], scopes: ["read"]})
             )

    assert {:ok, [v1, v2]} = Artifact.versions(art, alice, aid)
    assert v1.version == 1 and v2.version == 2

    # bob passes the head gate; v1's own terms deny him and it is omitted
    # entirely — terms, keys and metadata are never disclosed
    assert {:ok, [only]} = Artifact.versions(art, bob, aid)
    assert only.version == 2
    assert {:error, :access_denied} = Artifact.get(art, bob, aid, 1)
    assert {:ok, %{bytes: "v2"}} = Artifact.get(art, bob, aid, 2)
  end

  for {state, operation} <- [
        {:staging, :abort},
        {:staging, :get},
        {:staging, :commit},
        {:committed, :abort},
        {:deleted, :abort},
        {:deleted, :get},
        {:deleted, :commit},
        {:deleted, :delete}
      ] do
    test "denied #{operation} cannot disclose #{state} or change the version" do
      assert_private_version(unquote(state), unquote(operation))
    end
  end

  defp assert_private_version(state, operation) do
    {%{art: art}, _} = fake_memory()
    t = id("tenant")
    aid = id("private")
    owner = caller(t, principal: "owner")
    denied = caller(t, principal: "other")
    request = %{artifact_id: aid, version: 1}
    input = H.input("private", access: %{tenant: t, principals: ["owner"], scopes: :any})
    assert {:ok, _} = Artifact.stage(art, owner, aid, input)
    if state != :staging, do: assert({:ok, _} = Artifact.commit(art, owner, aid, 1))
    if state == :deleted, do: assert({:ok, _} = Artifact.delete(art, owner, aid, 1))

    assert {:ok, before} = Artifact.status(art, owner, request)
    assert before.record.state == state
    args = if operation == :abort, do: [request], else: [aid, 1]
    assert {:error, :access_denied} = apply(Artifact, operation, [art, denied | args])
    assert {:ok, ^before} = Artifact.status(art, owner, request)
  end

  test "a repeated commit of a committed version passes that version's own terms" do
    {m, _pid} = fake_memory()
    %{art: art, clock: clock} = m
    t = "t-#{id("t")}"
    aid = id("art")
    alice = caller(t, principal: "alice", scopes: ["read"])
    bob = caller(t, principal: "bob", scopes: ["read"])

    assert {:ok, _} =
             Artifact.put(
               art,
               caller(t),
               aid,
               H.input("v1",
                 access: %{tenant: t, principals: ["alice"], scopes: ["read"]},
                 access_expires_at_unix_ms: H.epoch() + 500
               )
             )

    # the caller the terms admit still gets the idempotent record
    assert {:ok, %{version: 1, state: :committed}} = Artifact.commit(art, alice, aid, 1)

    # a same-tenant caller the terms deny learns no more than get/4 tells it
    assert {:error, :access_denied} = Artifact.get(art, bob, aid, 1)
    assert {:error, :access_denied} = Artifact.commit(art, bob, aid, 1)

    # another tenant sees no version at all
    assert {:error, :not_found} = Artifact.commit(art, caller("u-#{id("t")}"), aid, 1)

    TestClock.advance(clock, 1_000)
    assert {:error, :expired} = Artifact.get(art, alice, aid, 1)
    assert {:error, :expired} = Artifact.commit(art, alice, aid, 1)
    # deny precedes expiry, as on the reads
    assert {:error, :access_denied} = Artifact.get(art, bob, aid, 1)
    assert {:error, :access_denied} = Artifact.commit(art, bob, aid, 1)
  end

  test "ELZ-531 folds confirmed absence without changing the deleted version" do
    {%{art: art, store: store}, _fake} = fake_memory()
    c = caller("checkpoint-absence")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    fold = Map.put(H.fold(), :limits, H.limits())

    assert {:ok, _} = Artifact.put(art, c, id, H.input("bytes"))
    assert {:ok, %{record: deleted}} = Artifact.delete(art, c, id, 1)
    {rows, _head} = H.stream_rows(store, stream)

    assert %{
             versions: %{1 => ^deleted},
             committed: committed,
             absent_at: %{},
             damage: []
           } = before_absence = Record.fold(rows, fold)

    assert MapSet.member?(committed, 1)
    at = deleted.state_at
    payload = Record.absent_payload(deleted, :absent, at)
    H.append_foreign!(store, stream, Record.absent(), payload)
    {with_absence, _head} = H.stream_rows(store, stream)
    observed_row = List.last(with_absence)

    assert %{
             versions: %{1 => ^deleted},
             committed: ^committed,
             absent_at: %{1 => ^at},
             damage: []
           } = after_absence = Record.fold(with_absence, fold)

    assert Record.fold([observed_row], fold, before_absence) == after_absence

    assert %{damage: [{:illegal_transition, 1}]} =
             Record.fold([observed_row], fold, after_absence)

    assert %{damage: [{:illegal_transition, 1}]} =
             Record.fold(Enum.drop(rows, -1) ++ [observed_row], fold)

    for {changed_payload, damage} <- [
          {Record.absent_payload(%{deleted | object_key: "another"}, :absent, at),
           {:inconsistent_version, 1}},
          {Record.absent_payload(%{deleted | tenant: "another"}, :absent, at),
           {:inconsistent_version, 1}},
          {Record.absent_payload(%{deleted | artifact_id: "another"}, :absent, at),
           {:inconsistent_version, 1}},
          {Record.absent_payload(deleted, :absent, -1), {:unreadable, observed_row.sequence}},
          {Record.absent_payload(%{deleted | version: 2}, :absent, at),
           {:unreadable, observed_row.sequence}},
          {Record.absent_payload(deleted, :deleted, deleted.state_at - 1), {:illegal_transition, 1}}
        ] do
      changed = %{observed_row | payload: changed_payload}
      changed = %{changed | digest: Elzoo.DurableLog.digest(changed)}
      assert %{damage: [^damage]} = Record.fold([changed], fold, before_absence)
    end

    missing_kind = %{fold | kinds: Map.delete(fold.kinds, Record.absent())}
    {module, opts} = store

    assert {:error, {:invalid, :fold}} =
             Artifact.new(
               store: {module, %{opts | fold: missing_kind}},
               object_store: art.object_store
             )

    assert {:error, {:store_damaged, %{first: {:unreadable, _}}}} =
             Artifact.head(%{art | fold: missing_kind}, c, id)
  end

  test "L23 prefix, fully retained and retained highest-version histories fail closed" do
    {m, fake} = fake_memory()
    %{art: art, store: store} = m
    t = "t-#{id("t")}"
    c = caller(t)
    aid = id("art")
    stream = Record.stream(t, aid)

    assert {:ok, _} = Artifact.put(art, c, aid, H.input("one"))
    assert {:ok, _} = Artifact.put(art, c, aid, H.input("two"))
    # stream rows: 1 staged v1, 2 committed v1, 3 staged v2, 4 committed v2

    H.checkpoint(store, stream)
    H.retain!(store, stream, 1)

    # Each surviving row is still self-contained, but that does not establish
    # that another version or a later lifecycle transition was not retained.
    {rows, _} = H.stream_rows(store, stream)
    folded = Record.fold(rows, Map.put(H.fold(), :limits, H.limits()))
    assert folded.head.version == 2
    assert Map.keys(folded.versions) |> Enum.sort() == [1, 2]
    assert folded.versions[1].sha256 == Record.content_hash(1, "one")
    assert_history_refused(m, fake, c, aid, :incomplete_prefix)

    H.retain!(store, stream, 2)

    # every v1 row is retained: the fold is a partial view and must fail
    # closed on every path, never treated as absent or reused
    for op <- [
          Artifact.head(art, c, aid),
          Artifact.get(art, c, aid, 2),
          Artifact.versions(art, c, aid),
          Artifact.status(art, c, %{artifact_id: aid, version: 2})
        ] do
      assert {:error, {:store_damaged, :incomplete_prefix}} = op
    end

    assert {:error, {:store_damaged, :incomplete_prefix}} =
             Artifact.stage(art, c, aid, H.input("three"))

    assert {:error, {:store_damaged, :incomplete_prefix}} =
             Artifact.new_version(art, c, aid, H.input("three"))

    assert_history_refused(m, fake, c, aid, :incomplete_prefix)
    H.retain!(store, stream, 4)
    assert_history_refused(m, fake, c, aid, :incomplete_prefix)

    # Out-of-order commits can retain the highest version without leaving a
    # gap in the surviving version numbers: v1 is all that remains at seq4.
    aid2 = id("art")
    assert {:ok, _} = Artifact.stage(art, c, aid2, H.input("v1"))
    assert {:ok, _} = Artifact.stage(art, c, aid2, H.input("v2"))
    assert {:ok, _} = Artifact.commit(art, c, aid2, 2)
    assert {:ok, _} = Artifact.commit(art, c, aid2, 1)
    stream2 = Record.stream(t, aid2)
    H.checkpoint(store, stream2)
    H.retain!(store, stream2, 3)
    assert_history_refused(m, fake, c, aid2, :incomplete_prefix)
  end

  defp assert_history_refused(m, fake, c, aid, expected) do
    requests = H.fake_requests(fake)
    before = :sys.get_state(m.memory) |> Map.take([:records, :heads])

    results = [
      Artifact.head(m.art, c, aid),
      Artifact.get(m.art, c, aid, 1),
      Artifact.versions(m.art, c, aid),
      Artifact.status(m.art, c, %{artifact_id: aid, version: 1}),
      Artifact.list(m.art, c, 100, nil),
      Artifact.stage(m.art, c, aid, H.input("next")),
      Artifact.put(m.art, c, aid, H.input("next")),
      Artifact.new_version(m.art, c, aid, H.input("next")),
      Artifact.commit(m.art, c, aid, 1),
      Artifact.abort(m.art, c, %{artifact_id: aid, version: 1}),
      Artifact.delete(m.art, c, aid, 1),
      Artifact.reap(m.art, c, aid)
    ]

    for result <- results do
      assert {:error, {:store_damaged, detail}} = result
      if expected != :any, do: assert(detail == expected)
    end

    assert H.fake_requests(fake) == requests
    assert :sys.get_state(m.memory) |> Map.take([:records, :heads]) == before
  end

  test "L24 an unreadable persisted row fails every operation closed" do
    {m, _pid} = fake_memory()
    %{art: art, store: store} = m
    t = "t-#{id("t")}"
    c = caller(t)
    aid = id("art")
    stream = Record.stream(t, aid)

    assert {:ok, _} = Artifact.put(art, c, aid, H.input("data"))

    # corrupt the committed row's payload: its digest no longer matches
    :ok = H.corrupt_row(store, stream, 2, %{payload: "corrupted-payload"})

    for op <- [
          Artifact.head(art, c, aid),
          Artifact.get(art, c, aid, 1),
          Artifact.versions(art, c, aid),
          Artifact.status(art, c, %{artifact_id: aid, version: 1})
        ] do
      assert {:error, {:store_damaged, %{first: {:unreadable, 2}}}} = op
    end

    # staging and version allocation must not treat damaged state as absent
    assert {:error, {:store_damaged, %{first: {:unreadable, 2}}}} =
             Artifact.stage(art, c, aid, H.input("next"))

    assert {:error, {:store_damaged, %{first: {:unreadable, 2}}}} =
             Artifact.new_version(art, c, aid, H.input("next"))
  end

  test "L25 failed object deletion is retried by reap's cleanup sweep" do
    {m, pid} = fake_memory()
    %{art: art, object_store: os} = m
    t = "t-#{id("t")}"
    c = caller(t)

    # :refused on delete leaves bytes behind; reap's sweep retries them
    aid1 = id("art")
    assert {:ok, r1} = Artifact.put(art, c, aid1, H.input("one"))
    H.fake_fail(pid, :delete, 403)

    assert {:ok, %{record: %{state: :deleted}, object: :refused}} =
             Artifact.delete(art, c, aid1, 1)

    assert %{status: :found} = Elzoo.ObjectStore.head(os, r1.object_key)

    H.fake_heal(pid)

    assert {:ok, %{reaped: [], object: %{}, cleanup: %{1 => :deleted}}} =
             Artifact.reap(art, c, aid1)

    assert %{status: :absent} = Elzoo.ObjectStore.head(os, r1.object_key)

    # :unknown retries the same way through abort
    aid2 = id("art")
    assert {:ok, s2} = Artifact.stage(art, c, aid2, H.input("two"))
    H.fake_fail(pid, :delete, 500)

    assert {:ok, %{record: %{state: :deleted}, object: :unknown}} =
             Artifact.abort(art, c, %{artifact_id: aid2, version: 1})

    assert %{status: :found} = Elzoo.ObjectStore.head(os, s2.object_key)

    H.fake_heal(pid)

    assert {:ok, %{reaped: [], cleanup: %{1 => :deleted}}} = Artifact.reap(art, c, aid2)
    assert %{status: :absent} = Elzoo.ObjectStore.head(os, s2.object_key)
  end

  test "L26 list propagates storage failures instead of returning a partial page" do
    {m, _pid} = fake_memory()
    %{art: art, store: store} = m
    t = "t-#{id("t")}"
    c = caller(t)

    aid_ok = id("art")
    aid_bad = id("art")
    assert {:ok, _} = Artifact.put(art, c, aid_ok, H.input("ok"))
    assert {:ok, _} = Artifact.put(art, c, aid_bad, H.input("bad"))

    # a damaged artifact stream fails the whole page, never a skipped entry
    :ok = H.corrupt_row(store, Record.stream(t, aid_bad), 2, %{payload: "corrupted"})
    assert {:error, {:store_damaged, %{first: {:unreadable, 2}}}} = Artifact.list(art, c, 10, nil)
  end

  test "L27 a damaged index row or unavailable store fails list closed" do
    {m, _pid} = fake_memory()
    %{art: art, store: store} = m
    t = "t-#{id("t")}"
    c = caller(t)
    aid = id("art")
    assert {:ok, _} = Artifact.put(art, c, aid, H.input("data"))

    # a row of an unrelated kind on the index stream is ignored
    index_stream = Record.index_stream(t)
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [index_stream])

    {:ok, rows, request} =
      Record.rows(index_stream, head.revision, [{"added", 1, ~s({"n":1})}], H.fold(), H.limits())

    {:committed, _} =
      Elzoo.DurableLog.Store.write(store, :append, [index_stream, head.revision, rows, []], request)

    assert {:ok, %{entries: [%{artifact_id: ^aid}]}} = Artifact.list(art, c, 10, nil)

    # corrupt the tenant index row itself
    :ok = H.corrupt_row(store, index_stream, 1, %{payload: "corrupted"})
    assert {:error, {:store_damaged, _}} = Artifact.list(art, c, 10, nil)
  end

  test "L28 an unavailable store fails list with :store_unavailable" do
    {m, _pid} = fake_memory()
    %{art: art, store: store} = m
    t = "t-#{id("t")}"
    c = caller(t)
    assert {:ok, _} = Artifact.put(art, c, id("art"), H.input("data"))

    :ok = Elzoo.DurableLog.Memory.fault(store, :read, :unavailable)
    assert {:error, :store_unavailable} = Artifact.list(art, c, 10, nil)
  end

  test "L29 missing or malformed lifecycle positions fail closed before any object effect" do
    for damage <- [
          :missing,
          :nil_sequence,
          :malformed_row,
          :duplicate,
          :out_of_order,
          :wrong_stream,
          :truncated
        ] do
      {m, fake} = fake_memory()
      c = caller("history")
      aid = "damaged"
      stream = Record.stream(c.tenant, aid)
      assert {:ok, old} = Artifact.put(m.art, c, aid, H.input("deleted-bytes"))
      H.fake_fail(fake, :delete, 403)
      assert {:ok, %{object: :refused}} = Artifact.delete(m.art, c, aid, 1)
      H.fake_heal(fake)
      assert {:ok, _} = Artifact.put(m.art, c, aid, H.input("live"))
      assert Map.has_key?(H.fake_objects(fake), old.object_key)

      case damage do
        :missing ->
          :sys.replace_state(m.memory, fn state ->
            %{state | records: Map.delete(state.records, {stream, 3})}
          end)

        :nil_sequence ->
          :ok = H.corrupt_row(m.store, stream, 3, %{sequence: nil})

        :malformed_row ->
          :sys.replace_state(m.memory, fn state ->
            %{state | records: Map.put(state.records, {stream, 3}, :malformed)}
          end)

        :duplicate ->
          :ok = H.corrupt_row(m.store, stream, 3, %{sequence: 2})

        :out_of_order ->
          :ok = H.corrupt_row(m.store, stream, 3, %{sequence: 4})

        :wrong_stream ->
          :ok = H.corrupt_row(m.store, stream, 3, %{stream: "artifact/history/other"})

        :truncated ->
          :sys.replace_state(m.memory, fn state ->
            %{state | records: Map.delete(state.records, {stream, 5})}
          end)
      end

      assert_history_refused(m, fake, c, aid, :any)
    end
  end

  test "L30 stage reserves the largest lifecycle payload including timestamp width" do
    {os, fake} = H.fake_s3()
    limits = %{H.limits() | max_record_bytes: 4_096}
    {:ok, mem} = Elzoo.DurableLog.Memory.start_link(fold: H.fold(), limits: limits)
    store = Elzoo.DurableLog.Memory.store(mem)
    {:ok, clock} = TestClock.start_link(9)

    {:ok, art} =
      Artifact.new(
        store: store,
        object_store: os,
        clock: {:manual, clock},
        max_metadata_bytes: 4_096,
        staging_ttl_ms: 100
      )

    c = caller("boundary")

    assert {:ok, proto} =
             Artifact.stage(art, c, "prototype", %{bytes: "data", metadata: %{"pad" => ""}})

    probe = %{
      proto
      | artifact_id: "size",
        object_key: Record.object_key(c.tenant, "size", 1, proto.sha256, Record.stage_segment())
    }

    base = byte_size(Record.payload(probe))
    requests = H.fake_requests(fake)

    # The old guard admitted 4095 bytes, then refused the 4097-byte commit.
    assert {:error, :too_large} =
             Artifact.stage(art, c, "size", %{
               bytes: "data",
               metadata: %{"pad" => String.duplicate("x", 4_095 - base)}
             })

    assert H.fake_requests(fake) == requests
    assert {[], %{revision: 0}} = H.stream_rows(store, Record.stream(c.tenant, "size"))

    # A +2-only guard still misses the 9 -> 10 clock-width change. Reserve
    # all valid signed-bigint timestamp widths, for committed and deleted rows.
    assert {:error, :too_large} =
             Artifact.stage(art, c, "size", %{
               bytes: "data",
               metadata: %{"pad" => String.duplicate("x", 4_094 - base)}
             })

    assert H.fake_requests(fake) == requests

    widest =
      byte_size(Record.payload(%{probe | state: :committed, state_at: 9_223_372_036_854_775_807}))

    assert {:ok, staged} =
             Artifact.stage(art, c, "size", %{
               bytes: "data",
               metadata: %{"pad" => String.duplicate("x", 4_096 - widest)}
             })

    assert byte_size(
             Record.payload(%{staged | state: :committed, state_at: 9_223_372_036_854_775_807})
           ) == 4_096

    TestClock.set(clock, 10)
    assert {:ok, committed} = Artifact.commit(art, c, "size", 1)
    assert committed.state == :committed
    assert {:ok, %{record: %{state: :deleted}}} = Artifact.delete(art, c, "size", 1)

    TestClock.set(clock, 9)

    assert {:ok, last} =
             Artifact.stage(art, c, "size", %{
               bytes: "data",
               metadata: %{"pad" => String.duplicate("x", 4_096 - widest)}
             })

    TestClock.set(clock, 9_223_372_036_854_775_807)

    assert {:ok, final} =
             Artifact.commit(
               %{art | staging_ttl_ms: 9_223_372_036_854_775_807},
               c,
               "size",
               last.version
             )

    assert byte_size(Record.payload(final)) == 4_096
  end

  test "R12 the decoder refuses a current-layout key of another tenant or a malformed segment" do
    {m, _fake} = fake_memory()
    c = caller("keys")
    assert {:ok, rec} = Artifact.put(m.art, c, "keyed", %{bytes: "data"})
    spec = Map.put(H.fold(), :limits, H.limits())
    {rows, _} = H.stream_rows(m.store, Record.stream(c.tenant, "keyed"))
    sha = rec.sha256
    seg = String.duplicate("a", 32)
    dir = "artifacts/#{c.tenant}/keyed/v#{rec.version}/"

    rekey = fn row, key ->
      data = row.payload |> Jason.decode!() |> Map.put("object_key", key)
      changed = %{row | payload: Jason.encode!(data)}
      %{changed | digest: Elzoo.DurableLog.digest(changed)}
    end

    for row <- rows do
      assert {:record, %{object_key: key}} = Record.event(row, spec)
      assert key =~ ~r|\A#{Regex.escape(dir)}[0-9a-f]{32}/#{sha}\z|
      assert {:record, _} = Record.event(rekey.(row, dir <> seg <> "/" <> sha), spec)

      for bad <- [
            "artifacts/other-tenant/keyed/v#{rec.version}/#{seg}/#{sha}",
            "artifacts/other-tenant/keyed/v#{rec.version}/#{sha}",
            dir <> String.duplicate("a", 31) <> "/" <> sha,
            dir <> String.duplicate("a", 33) <> "/" <> sha,
            dir <> String.duplicate("A", 32) <> "/" <> sha,
            dir <> String.duplicate("g", 32) <> "/" <> sha,
            dir <> String.duplicate("a", 30) <> "/-/" <> sha,
            dir <> seg <> "/" <> sha <> "/x"
          ] do
        assert :unreadable = Record.event(rekey.(row, bad), spec), bad
      end
    end
  end

  test "L31 published timestamp keys roundtrip exactly and drive expiry and retention" do
    {m, fake} = fake_memory()
    c = caller("timestamps")
    expiry = H.epoch() + 100
    retain = H.epoch() + 200
    input = %{bytes: "data", access_expires_at_unix_ms: expiry, retain_until_unix_ms: retain}
    assert {:ok, rec} = Artifact.put(m.art, c, "named", input)
    assert rec.created_at_unix_ms == H.epoch()
    assert rec.access_expires_at_unix_ms == expiry
    assert rec.retain_until_unix_ms == retain
    refute Map.has_key?(rec, :created_at)
    refute Map.has_key?(rec, :access_expires_at)
    refute Map.has_key?(rec, :retain_until)
    {rows, _} = H.stream_rows(m.store, Record.stream(c.tenant, "named"))

    for row <- rows do
      data = Jason.decode!(row.payload)
      assert data["created_at_unix_ms"] == H.epoch()
      assert data["access_expires_at_unix_ms"] == expiry
      assert data["retain_until_unix_ms"] == retain
      refute Map.has_key?(data, "created_at")
      refute Map.has_key?(data, "access_expires_at")
      refute Map.has_key?(data, "retain_until")
      assert {:record, decoded} = Record.event(row, Map.put(H.fold(), :limits, H.limits()))
      assert decoded.access_expires_at_unix_ms == expiry
      assert decoded.retain_until_unix_ms == retain

      for key <- ["created_at_unix_ms", "access_expires_at_unix_ms", "retain_until_unix_ms"] do
        broken = %{row | payload: data |> Map.delete(key) |> Jason.encode!()}
        broken = %{broken | digest: Elzoo.DurableLog.digest(broken)}
        assert :unreadable = Record.event(broken, Map.put(H.fold(), :limits, H.limits()))
      end
    end

    assert {:ok, ^rec} = Artifact.head(m.art, c, "named")
    assert {:ok, %{record: ^rec}} = Artifact.get(m.art, c, "named", 1)

    assert {:ok, retained} =
             Artifact.put(m.art, c, "retained", %{bytes: "retain", retain_until_unix_ms: retain})

    assert retained.access_expires_at_unix_ms == :never
    TestClock.set(m.clock, expiry)
    assert {:error, :expired} = Artifact.head(m.art, c, "named")
    assert {:error, :expired} = Artifact.status(m.art, c, %{artifact_id: "named", version: 1})
    assert {:ok, %{reaped: [1]}} = Artifact.reap(m.art, c, "named")
    assert {:ok, %{reaped: []}} = Artifact.reap(m.art, c, "retained")
    TestClock.set(m.clock, retain)
    assert {:ok, %{reaped: [1]}} = Artifact.reap(m.art, c, "retained")
    refute Map.has_key?(H.fake_objects(fake), retained.object_key)
  end

  test "L32 commit rejects mismatched object checksum and leaves staging unchanged" do
    {m, _fake} = fake_memory()
    c = caller("mismatch")
    assert {:ok, rec} = Artifact.stage(m.art, c, "wrong", H.input("good"))
    assert %{status: :committed} = Elzoo.ObjectStore.put(m.object_store, rec.object_key, "evil")
    before = H.stream_rows(m.store, Record.stream(c.tenant, "wrong"))

    assert {:error, {:commit_failed, %{evidence: :object_mismatch}}} =
             Artifact.commit(m.art, c, "wrong", 1)

    assert H.stream_rows(m.store, Record.stream(c.tenant, "wrong")) == before

    assert {:ok, %{record: ^rec, object: :mismatch}} =
             Artifact.status(m.art, c, %{artifact_id: "wrong", version: 1})
  end

  test "L33 a real CAS race refuses the losing commit and preserves its staging row" do
    {m, _fake} = fake_memory()
    c = caller("cas")
    aid = "race"
    stream = Record.stream(c.tenant, aid)
    assert {:ok, staged} = Artifact.stage(m.art, c, aid, H.input("data"))
    {staged_rows, _} = H.stream_rows(m.store, stream)
    # commit samples its clock after load; the competing append is real Store
    # CAS between that load and commit's write, without sleeps or fake replies.
    racing = %{
      m.art
      | clock: fn ->
          H.append_foreign!(m.store, stream)
          H.epoch()
        end
    }

    assert {:error, {:commit_failed, %{expected: 1, observed: 2}}} =
             Artifact.commit(racing, c, aid, 1)

    assert {rows, %{revision: 2}} = H.stream_rows(m.store, stream)
    assert Enum.take(rows, 1) == staged_rows
    assert Enum.map(rows, & &1.kind) == [Record.staged(), "foreign"]

    assert {:ok, %{record: ^staged, object: :verified}} =
             Artifact.status(m.art, c, %{artifact_id: aid, version: 1})

    assert {:ok, %{state: :committed}} = Artifact.commit(m.art, c, aid, 1)
  end

  test "L34 sequence coverage spans pages and stops at the sampled committed revision" do
    {m, fake} = fake_memory()
    c = caller("pages")
    aid = "large"
    stream = Record.stream(c.tenant, aid)
    assert {:ok, rec} = Artifact.put(m.art, c, aid, H.input("data"))
    for _ <- 1..1_001, do: H.append_foreign!(m.store, stream)
    assert {:ok, ^rec} = Artifact.head(m.art, c, aid)
    # A valid index kind in an artifact stream remains a benign foreign row.
    H.append_foreign!(m.store, stream, Record.index_kind(), Record.index_payload(aid, H.epoch()))
    assert {:ok, ^rec} = Artifact.head(m.art, c, aid)
    # A concurrent append after the head sample is outside this snapshot; the
    # next read sees it. Neither operation falsely diagnoses missing history.
    wrapped = {Elzoo.Artifact.AppendOnRead, %{inner: m.store, stream: stream}}
    assert {:ok, ^rec} = Artifact.head(%{m.art | store: wrapped}, c, aid)

    :sys.replace_state(m.memory, fn state ->
      %{state | records: Map.delete(state.records, {stream, 1_002})}
    end)

    assert_history_refused(m, fake, c, aid, :any)
  end

  # ── ELZ-520: what a list page reads ──────────────────────────────────

  # The Store calls the process saw since the last drain: `{op, stream} => count` for head
  # reads and read calls, and `stream => rows` for the rows read.
  defp drain_store_calls(acc \\ %{calls: %{}, rows: %{}}) do
    receive do
      {:store, op, stream} when op in [:head, :latest_checkpoint, :read_checkpoint] ->
        drain_store_calls(%{acc | calls: Map.update(acc.calls, {op, stream}, 1, &(&1 + 1))})

      {:store, :read, stream, n} ->
        drain_store_calls(%{
          acc
          | calls: Map.update(acc.calls, {:read, stream}, 1, &(&1 + 1)),
            rows: Map.update(acc.rows, stream, n, &(&1 + n))
        })
    after
      0 -> acc
    end
  end

  test "L35 a list page counts index and artifact reads with and without seeds" do
    {m, _fake} = fake_memory()
    m = put_in(m.art.checkpoint_rows, :never)
    c = caller("pagecost")
    index = Record.index_stream(c.tenant)

    # The long artifact first (so it is the first index id), 200 versions, padded past 1,000
    # rows with foreign rows so that its load takes two read calls; then 20 short ones.
    for n <- 1..200, do: assert({:ok, _} = Artifact.put(m.art, c, "long", H.input("v#{n}")))
    for _ <- 1..601, do: H.append_foreign!(m.store, Record.stream(c.tenant, "long"))
    short = for n <- 1..20, do: "short-#{String.pad_leading("#{n}", 2, "0")}"
    for aid <- short, do: assert({:ok, _} = Artifact.put(m.art, c, aid, H.input(aid)))
    ids = ["long" | short]

    revision = fn aid ->
      {:ok, head} = Elzoo.DurableLog.Store.read(m.store, :head, [Record.stream(c.tenant, aid)])
      head.revision
    end

    {:ok, index_head} = Elzoo.DurableLog.Store.read(m.store, :head, [index])
    assert revision.("long") == 1_001 and index_head.revision == 220
    for aid <- short, do: assert(revision.(aid) == 2)

    counting = %{m.art | store: Elzoo.Artifact.CountingStore.wrap(m.art.store, self())}
    drain_store_calls()

    # Each listed artifact: one head read and ceil(revision / 1000) read calls of its stream;
    # the index: one head read and ceil(index rows / 1000) read calls; no other stream.
    assert {:ok, %{entries: entries, cursor: nil}} = Artifact.list(counting, c, 21, nil)
    assert Enum.map(entries, & &1.artifact_id) == ids
    page = drain_store_calls()

    expected =
      Map.new(
        [{{:head, index}, 1}, {{:latest_checkpoint, index}, 2}, {{:read, index}, 1}] ++
          Enum.flat_map(ids, fn aid ->
            stream = Record.stream(c.tenant, aid)

            [
              {{:head, stream}, 1},
              {{:latest_checkpoint, stream}, 2},
              {{:read, stream}, div(revision.(aid) + 999, 1000)}
            ]
          end)
      )

    assert page.calls == expected
    assert page.rows[index] == 220
    artifact_rows = Map.delete(page.rows, index)
    # 1,001 rows of the long artifact (400 of its own) and 2 of each short one.
    assert artifact_rows[Record.stream(c.tenant, "long")] == 1_001
    assert Enum.sum(Map.values(artifact_rows)) == 1_001 + 20 * 2

    # The rows a page decodes are the rows head/4 decodes for each listed artifact.
    per_head =
      for aid <- ids do
        assert {:ok, _} = Artifact.head(counting, c, aid)
        drain_store_calls().rows |> Map.values() |> Enum.sum()
      end

    assert Enum.sum(Map.values(artifact_rows)) == Enum.sum(per_head)

    # A page that lists only a short artifact after the long one decodes none of its rows.
    assert {:ok, %{entries: [%{artifact_id: "short-01"}], cursor: 2}} =
             Artifact.list(counting, c, 1, 1)

    later = drain_store_calls()
    refute Map.has_key?(later.rows, Record.stream(c.tenant, "long"))
    assert later.rows[Record.stream(c.tenant, "short-01")] == 2

    # A verified anchor for each stream seeds the same page. The page ends
    # exactly at the seeded count, so it reads the membership root as well
    # as the position chunks. The tail contains no membership key to look up.
    seeded = %{counting | checkpoint_chunk_records: 4}
    for aid <- ids, do: assert({:ok, _} = Artifact.compact(seeded, c, aid))
    assert {:ok, _} = Artifact.compact_index(seeded, c)
    H.append_foreign!(m.store, index)
    long = Record.stream(c.tenant, "long")
    H.append_foreign!(m.store, long)
    drain_store_calls()

    assert {:ok, %{entries: ^entries, cursor: nil}} = Artifact.list(seeded, c, 21, nil)
    calls = drain_store_calls()
    assert calls.rows == %{long => 1, index => 1}

    for stream <- [index | Enum.map(ids, &Record.stream(c.tenant, &1))] do
      assert calls.calls[{:head, stream}] == 1
      assert calls.calls[{:latest_checkpoint, stream}] == 2
    end

    assert calls.calls[{:read_checkpoint, long}] == 1
    assert calls.calls[{:read_checkpoint, index}] == 7
    for aid <- short, do: assert(calls.calls[{:read_checkpoint, Record.stream(c.tenant, aid)}] == 1)
  end

  test "ELZ-531 recovers artifact checkpoints and retains a verified full anchor" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16, checkpoint_chunk_records: 4, checkpoint_fanout: 4}
    c = caller("checkpoint")
    id = "record"
    stream = Record.stream(c.tenant, id)
    anchor = Artifact.checkpoint_version() + 0xFFFFFF

    for version <- 1..8 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("v#{version}"))
    end

    assert {:ok, %{sequence: 16, model: model}} =
             Elzoo.DurableLog.Store.read(m.store, :latest_checkpoint, [stream, anchor])

    assert <<1, 1, 0, 16::64, 8::64, 8::64, 4::16, 4::16, 2::16, entries::binary>> =
             model

    assert <<1::64, 4::64, 4::64, 16::64, 0x800000::32, digest::binary-size(32), 0::64, 4::64,
             0xFFFFFFFFFFFFFFFF::64, 0xFFFFFFFFFFFFFFFF::64, 5::64, 8::64, 8::64, 16::64,
             0x800001::32, _::binary-size(64)>> = entries

    assert {:ok, %{model: child}} =
             Elzoo.DurableLog.Store.read(m.store, :read_checkpoint, [
               stream,
               16,
               Artifact.checkpoint_version() + 0x800000
             ])

    assert digest == :crypto.hash(:sha256, child)
    assert {:ok, %{bytes: "v8"}} = Artifact.get(art, c, id, :head)

    H.append_foreign!(m.store, stream)

    assert {:ok, %{retained_through: 17, revision: 17, stream: ^stream}} =
             Artifact.compact(art, c, id)

    assert {:ok, %{low_water: 17, revision: 17}} =
             Elzoo.DurableLog.Store.read(m.store, :head, [stream])

    assert {:ok, :absent} =
             Elzoo.DurableLog.Store.read(m.store, :read_checkpoint, [stream, 16, anchor])

    assert {:ok, %{bytes: "v8"}} = Artifact.get(art, c, id, :head)
    assert {:ok, %{retained_through: 17}} = Artifact.compact(art, c, id)
    counted = %{art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self())}
    assert {:error, :not_found} = Artifact.compact(counted, caller("other-tenant"), id)

    refute Enum.any?(drain_store_calls().calls, fn {{_operation, target}, _count} ->
             target == stream
           end)
  end

  test "ELZ-531 stages maintain both index families and compact keeps list positions" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16, checkpoint_chunk_records: 4, checkpoint_fanout: 4}
    c = caller("checkpoint-index")

    for index <- 1..40 do
      assert {:ok, %{version: 1}} = Artifact.put(art, c, "id-#{index}", H.input("record"))
    end

    stream = Record.index_stream(c.tenant)
    version = Artifact.checkpoint_version()
    anchor = version + 0xFFFFFF

    assert {:ok, %{sequence: 32}} =
             Elzoo.DurableLog.Store.read(m.store, :latest_checkpoint, [stream, version])

    assert {:ok, %{sequence: 32}} =
             Elzoo.DurableLog.Store.read(m.store, :latest_checkpoint, [stream, 0x42000000])

    assert {:ok, page} = Artifact.list(art, c, 9, 28)
    assert Enum.map(page.entries, & &1.artifact_id) == Enum.map(29..37, &"id-#{&1}")
    assert {:ok, %{retained_through: 40, stream: ^stream}} = Artifact.compact_index(art, c)

    assert {:ok, %{sequence: 40}} =
             Elzoo.DurableLog.Store.read(m.store, :latest_checkpoint, [stream, anchor])

    assert {:ok, ^page} = Artifact.list(art, c, 9, 28)

    assert {:ok, all} = Artifact.list(art, c, 100, nil)
    assert length(all.entries) == 40
  end

  test "ELZ-531 seed witness distinguishes skipped damage from sampled damage" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16}
    c = caller("witness")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    store = Elzoo.DurableLog.Store

    for version <- 1..8 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("v#{version}"))
    end

    assert {:ok, %{sequence: 16}} =
             store.read(m.store, :latest_checkpoint, [
               stream,
               Artifact.checkpoint_version() + 0xFFFFFF
             ])

    assert {:ok, first, _head} = store.read(m.store, :read_at, [stream, 1])
    H.corrupt_row(m.store, stream, 1, %{digest: <<0::256>>})
    assert {:ok, %{version: 8}} = Artifact.head(art, c, id)
    H.corrupt_row(m.store, stream, 1, %{digest: first.digest})

    assert {:ok, witness, _head} = store.read(m.store, :read_at, [stream, 16])
    foreign = %{witness | kind: "foreign", payload: ~s({"v":1})}

    H.corrupt_row(m.store, stream, 16, %{
      kind: foreign.kind,
      payload: foreign.payload,
      digest: Elzoo.DurableLog.digest(foreign)
    })

    assert {:ok, %{version: 7}} = Artifact.head(art, c, id)

    H.corrupt_row(m.store, stream, 16, %{
      kind: witness.kind,
      payload: witness.payload,
      digest: witness.digest
    })

    H.append_foreign!(m.store, stream)
    H.corrupt_row(m.store, stream, 17, %{digest: <<0::256>>})

    assert {:error, {:store_damaged, %{first: {:unreadable, 17}}}} =
             Artifact.head(art, c, id)
  end

  test "ELZ-531 restarts a load whose seed children were retained during the read" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16, checkpoint_chunk_records: 4, checkpoint_fanout: 4}
    c = caller("checkpoint-race")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    root = Artifact.checkpoint_version() + 0xFFFFFF

    for version <- 1..8 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("v#{version}"))
    end

    H.append_foreign!(m.store, stream)

    hook = fn
      :read_checkpoint, [^stream, 16, child] when child != root ->
        unless Process.get(:retained_during_checkpoint_read) do
          Process.put(:retained_during_checkpoint_read, true)
          assert {:ok, %{retained_through: 17}} = Artifact.compact(art, c, id)
        end

        :pass

      _, _ ->
        :pass
    end

    wrapped = %{art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self(), hook)}
    assert {:ok, %{version: 8}} = Artifact.head(wrapped, c, id)
    assert Process.get(:retained_during_checkpoint_read)
    assert drain_store_calls().calls[{:head, stream}] == 3
  end

  test "ELZ-531 compaction verifies a child before retaining history" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: :never}
    c = caller("readback")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    root = Artifact.checkpoint_version() + 0xFFFFFF
    store = Elzoo.DurableLog.Store

    assert {:ok, %{version: 1}} = Artifact.put(art, c, id, H.input("record"))

    hook = fn
      :read_checkpoint, [^stream, 2, child] when child != root ->
        {:ok, checkpoint} = store.read(m.store, :read_checkpoint, [stream, 2, child])
        changed = %{checkpoint | model: checkpoint.model <> " "}
        digest = :crypto.hash(:sha256, Elzoo.Checkpoint.canonical_bytes(changed))
        {:reply, {:ok, %{changed | digest: digest}}}

      _, _ ->
        :pass
    end

    wrapped = %{art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self(), hook)}
    assert {:error, {:store_damaged, :checkpoint}} = Artifact.compact(wrapped, c, id)
    assert {:ok, %{low_water: 0}} = store.read(m.store, :head, [stream])
    assert {:ok, %{retained_through: 2}} = Artifact.compact(art, c, id)
    assert {:ok, %{version: 1}} = Artifact.head(art, c, id)
  end

  test "ELZ-531 seeded reads account for the actual tail at either foreign-row count" do
    for count <- [0, 3_000], mode <- [:automatic, :compact] do
      {m, _fake} = fake_memory()
      Elzoo.Artifact.CheckpointScenarios.history_cost(m, count, mode)
    end
  end

  defp drain_checkpoint_writes(stream, acc \\ []) do
    receive do
      {:checkpoint_write, %{stream: ^stream} = checkpoint} ->
        drain_checkpoint_writes(stream, [checkpoint | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp checkpoint_leaves(%{children: children}),
    do: Enum.flat_map(children, &checkpoint_leaves/1)

  defp checkpoint_leaves(%{entry: entry}), do: [entry]

  @tag timeout: 180_000
  test "ELZ-531 the threshold copies only the paths to the changed chunk and right edge" do
    {m, _fake} = fake_memory()
    base = %{m.art | checkpoint_rows: :never, checkpoint_chunk_records: 4, checkpoint_fanout: 4}
    c = caller("path-copy")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    scope = %{tenant: c.tenant, artifact_id: id}
    store = Elzoo.DurableLog.Store
    tree = Elzoo.Artifact.CheckpointTree

    for version <- 1..298 do
      assert {:ok, %{version: ^version}} = Artifact.put(base, c, id, H.input("v#{version}"))
    end

    counted = %{base | store: Elzoo.Artifact.CountingStore.wrap(m.store, self())}
    assert {:ok, %{retained_through: 596}} = Artifact.compact(counted, c, id)
    packed = drain_checkpoint_writes(stream)
    assert Enum.count(packed, &String.starts_with?(&1.model, "{")) == 75

    assert Enum.frequencies_by(Enum.reject(packed, &String.starts_with?(&1.model, "{")), fn
             %{model: <<1, 1, level, _::binary>>} -> level
           end) == %{0 => 19, 1 => 5, 2 => 2, 3 => 1}

    assert {:ok, initial} =
             store.read(m.store, :latest_checkpoint, [stream, tree.root_version(:artifact, :anchor)])

    assert {:ok, old_tree} =
             tree.load(m.store, stream, scope, :artifact, initial, %{revision: 596, low_water: 596})

    art = %{counted | checkpoint_rows: 16}

    for version <- 299..300 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("v#{version}"))
    end

    Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 11)
    assert drain_checkpoint_writes(stream) == []
    assert {:ok, _} = Artifact.delete(art, c, id, 3)
    writes = drain_checkpoint_writes(stream)
    assert Enum.count(writes, &String.starts_with?(&1.model, "{")) == 2
    assert Enum.count(writes, &(not String.starts_with?(&1.model, "{"))) == 7

    assert {:ok, %{sequence: 612} = incremental} =
             store.read(m.store, :latest_checkpoint, [
               stream,
               tree.root_version(:artifact, :incremental)
             ])

    assert {:ok, new_tree} =
             tree.load(m.store, stream, scope, :artifact, incremental, %{
               revision: 612,
               low_water: 596
             })

    assert Enum.filter(checkpoint_leaves(new_tree), &(&1.sequence == 612))
           |> Enum.map(&{&1.first, &1.last}) == [{1, 4}, {297, 300}]

    assert Enum.drop(checkpoint_leaves(new_tree), 1) |> Enum.drop(-1) ==
             Enum.drop(checkpoint_leaves(old_tree), 1) |> Enum.drop(-1)

    assert {:ok, %{retained_through: 612}} = Artifact.compact(art, c, id)

    assert {:ok, :absent} =
             store.read(m.store, :read_checkpoint, [
               stream,
               596,
               tree.root_version(:artifact, :anchor)
             ])

    assert {:ok, %{version: 300}} = Artifact.head(art, c, id)
  end

  test "ELZ-531 failed index checkpoints leave the tail readable and the next write recovers" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16, checkpoint_chunk_records: 4, checkpoint_fanout: 4}
    c = caller("long-index-tail")
    stream = Record.index_stream(c.tenant)
    tree = Elzoo.Artifact.CheckpointTree
    member_root = tree.root_version(:membership, :anchor)
    position_root = tree.root_version(:position, :anchor)
    observer = self()
    event = [:elzoo, :artifact, :checkpoint]
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _, measurements, metadata, pid ->
          send(pid, {:index_checkpoint, measurements, metadata})
        end,
        observer
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    stop_before_membership = fn
      :put_checkpoint, [%{stream: ^stream, fold_version: ^member_root}] ->
        {:reply, {:error, :unavailable}}

      _, _ ->
        :pass
    end

    failure = %{
      art
      | store: Elzoo.Artifact.CountingStore.wrap(m.store, self(), stop_before_membership)
    }

    for version <- 1..18 do
      assert {:ok, %{version: 1}} = Artifact.put(failure, c, "id-#{version}", H.input("bytes"))
    end

    assert_receive {:index_checkpoint, %{sequence: 16, rows_since: 16},
                    %{stream: :index, trigger: :automatic, outcome: :failed, artifact_id: nil}}

    store = Elzoo.DurableLog.Store
    assert {:ok, :none} = store.read(m.store, :latest_checkpoint, [stream, position_root])
    assert {:ok, %{entries: entries}} = Artifact.list(failure, c, 100, nil)
    assert length(entries) == 18
    assert {:ok, %{version: 1}} = Artifact.put(art, c, "id-19", H.input("last"))

    assert_receive {:index_checkpoint, %{sequence: 19, rows_since: 19},
                    %{stream: :index, trigger: :automatic, outcome: :written, artifact_id: nil}}

    assert {:ok, %{sequence: 19}} = store.read(m.store, :latest_checkpoint, [stream, position_root])

    assert {:ok, %{sequence: 19} = root} =
             store.read(m.store, :latest_checkpoint, [stream, member_root])

    assert {:ok, membership} =
             tree.load(m.store, stream, %{tenant: c.tenant, artifact_id: nil}, :membership, root, %{
               revision: 19,
               low_water: 0
             })

    for n <- 1..19, do: assert(tree.member?(membership, "id-#{n}"))
    for n <- 1..1_000, do: refute(tree.member?(membership, "unknown-#{n}"))
  end

  @tag :index_tree_memory_history
  @tag timeout: 240_000
  test "tenant index trees publish in order and recover within the repair limit" do
    fx = H.memory(object_store: H.config!())

    try do
      Elzoo.Artifact.IndexTreeHistory.run(
        :memory,
        fx,
        "pieces/state/artifact/test/elzoo/artifact_test.exs"
      )
    after
      GenServer.stop(fx.memory)
      GenServer.stop(fx.clock)
    end
  end

  test "ELZ-531 a membership chunk keeps all IDs whose keys collide" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_chunk_records: 1, checkpoint_fanout: 4}
    scope = %{tenant: "membership", artifact_id: nil}
    stream = Record.index_stream(scope.tenant)
    Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 3)
    {:ok, row, _head} = Elzoo.DurableLog.Store.read(m.store, :read_at, [stream, 3])
    tree = Elzoo.Artifact.CheckpointTree

    assert {:ok, :written, membership, %{chunks_written: 2}} =
             tree.write(
               art,
               stream,
               scope,
               :membership,
               3,
               row.digest,
               [{7, "a"}, {7, "b"}, {10, "c"}],
               nil,
               []
             )

    key_for = fn
      "c" -> 10
      _ -> 7
    end

    assert tree.member?(membership, "a", key_for)
    assert tree.member?(membership, "b", key_for)
    assert tree.member?(membership, "c", key_for)
    refute tree.member?(membership, "missing", key_for)
    assert [%{values: ["a", "b"]}, %{values: ["c"]}] = membership.children
  end

  test "ELZ-531 a synthetic level-255 root stays stored when a split would overflow" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_chunk_records: 1, checkpoint_fanout: 2}
    scope = %{tenant: "level-limit", artifact_id: nil}
    stream = Record.index_stream(scope.tenant)
    store = Elzoo.DurableLog.Store
    tree = Elzoo.Artifact.CheckpointTree
    Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 3)
    {:ok, row_2, _head} = store.read(m.store, :read_at, [stream, 2])
    {:ok, row_3, _head} = store.read(m.store, :read_at, [stream, 3])
    root_key = tree.root_version(:position, :incremental)

    children =
      Enum.map(1..3, fn n ->
        entry = %{
          first: n,
          last: n,
          sequence: 1,
          index: n,
          digest: <<0::256>>,
          highest_committed: 0,
          pending_cleanup: 0,
          live_count: 0,
          min_staging_at: 0,
          min_expiry: 0
        }

        %{entry: entry, values: ["id-#{n}"]}
      end)

    level = %{node: %{level: 255, fanout: 2, chunk_records: 1}, children: Enum.take(children, 2)}

    assert {:ok, :written, _, %{depth: 256}} =
             tree.write(
               art,
               stream,
               scope,
               :position,
               2,
               row_2.digest,
               [{1, "id-1"}, {2, "id-2"}],
               level,
               []
             )

    assert {:ok, %{sequence: 2, model: <<1, 2, 255, _::binary>>}} =
             store.read(m.store, :latest_checkpoint, [stream, root_key])

    assert {:error, :tree_too_deep, %{depth: 256}} =
             tree.write(
               art,
               stream,
               scope,
               :position,
               3,
               row_3.digest,
               [{1, "id-1"}, {2, "id-2"}, {3, "id-3"}],
               %{level | children: children},
               []
             )

    assert {:ok, :absent} = store.read(m.store, :read_checkpoint, [stream, 3, root_key])
    assert {:ok, %{sequence: 2}} = store.read(m.store, :latest_checkpoint, [stream, root_key])
  end

  test "ELZ-531 checkpoint failures preserve a committed append and an unresolved append writes no tree" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16}
    base = %{art | checkpoint_rows: :never}
    c = caller("checkpoint-outcomes")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    anchor = Artifact.checkpoint_version() + 0xFFFFFF
    store = Elzoo.DurableLog.Store
    event = [:elzoo, :artifact, :checkpoint]
    observer = self()
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn event, measurements, metadata, pid ->
          send(pid, {event, measurements, metadata})
        end,
        observer
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    for version <- 1..7 do
      assert {:ok, %{version: ^version}} = Artifact.put(base, c, id, H.input("v#{version}"))
    end

    assert {:ok, %{version: 8}} = Artifact.stage(base, c, id, H.input("v8"))

    unknown = fn
      :append, [^stream, _, _, _] -> {:reply, {:error, :unavailable}}
      _, _ -> :pass
    end

    wrapped = %{art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self(), unknown)}
    assert {:error, {:commit_failed, :indeterminate}} = Artifact.commit(wrapped, c, id, 8)
    assert drain_checkpoint_writes(stream) == []
    refute_received {^event, _, %{artifact_id: ^id}}

    force_conflict = fn
      :put_checkpoint, [%{stream: ^stream, fold_version: ^anchor, sequence: sequence}] ->
        {:reply, {:conflict, %{expected: sequence, observed: sequence}}}

      _, _ ->
        :pass
    end

    wrapped = %{art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self(), force_conflict)}
    assert {:ok, %{version: 8}} = Artifact.commit(wrapped, c, id, 8)
    assert_receive {^event, %{sequence: 16}, %{outcome: :exists, artifact_id: ^id}}
    assert {:ok, :none} = store.read(m.store, :latest_checkpoint, [stream, anchor])
    assert {:ok, %{version: 8}} = Artifact.head(art, c, id)
  end

  test "ELZ-531 lower handle limits refuse an incompatible artifact checkpoint" do
    for {chunks, fanout} <- [{2, 4}, {4, 2}] do
      {m, _fake} = fake_memory()
      {original, lowered} = checkpoint_handles(m, chunks, fanout)
      c = caller("artifact-layout-#{chunks}-#{fanout}")
      id = "artifact"
      stream = Record.stream(c.tenant, id)

      for version <- 1..8 do
        assert {:ok, %{version: ^version}} = Artifact.put(original, c, id, H.input("bytes"))
      end

      assert_checkpoint_layout(m.store, stream, :artifact, 16, 4, 4)
      Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 15)

      assert {:ok, %{version: 9}} = Artifact.stage(lowered, c, id, H.input("bytes"))
      assert drain_checkpoint_writes(stream) == []
      assert_checkpoint_layout(m.store, stream, :artifact, 16, 4, 4)
      assert {:ok, %{version: 8}} = Artifact.head(lowered, c, id)

      assert {:ok, %{retained_through: 32}} = Artifact.compact(lowered, c, id)
      assert_checkpoint_layout(m.store, stream, :artifact, 32, chunks, fanout)
      assert {:ok, %{version: 8}} = Artifact.head(lowered, c, id)

      Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 15)
      assert {:ok, %{version: 9}} = Artifact.commit(lowered, c, id, 9)
      assert_checkpoint_layout(m.store, stream, :artifact, 48, chunks, fanout, :incremental)
    end
  end

  test "ELZ-531 lower handle limits refuse both incompatible index checkpoints" do
    for {chunks, fanout} <- [{2, 4}, {4, 2}] do
      {m, _fake} = fake_memory()
      {original, lowered} = checkpoint_handles(m, chunks, fanout)
      c = caller("index-layout-#{chunks}-#{fanout}")
      stream = Record.index_stream(c.tenant)

      for number <- 1..16 do
        assert {:ok, %{version: 1}} = Artifact.put(original, c, "id-#{number}", H.input("bytes"))
      end

      for kind <- [:position, :membership],
          do: assert_checkpoint_layout(m.store, stream, kind, 16, 4, 4)

      Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 15)
      assert {:ok, %{version: 1}} = Artifact.stage(lowered, c, "new-id", H.input("bytes"))

      assert {:ok, %{entries: entries, cursor: 2} = page} = Artifact.list(lowered, c, 2, nil)
      assert Enum.map(entries, & &1.artifact_id) == ["id-1", "id-2"]
      assert drain_checkpoint_writes(stream) == []

      for kind <- [:position, :membership],
          do: assert_checkpoint_layout(m.store, stream, kind, 16, 4, 4)

      assert {:ok, %{retained_through: 32}} = Artifact.compact_index(lowered, c)

      for kind <- [:position, :membership],
          do: assert_checkpoint_layout(m.store, stream, kind, 32, chunks, fanout)

      assert {:ok, ^page} = Artifact.list(lowered, c, 2, nil)

      Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 15)
      assert {:ok, %{version: 1}} = Artifact.stage(lowered, c, "another-id", H.input("bytes"))

      for kind <- [:position, :membership],
          do: assert_checkpoint_layout(m.store, stream, kind, 48, chunks, fanout, :incremental)
    end
  end

  defp checkpoint_handles(m, chunks, fanout) do
    settings = [checkpoint_rows: 16, object_store: m.object_store, clock: {:manual, m.clock}]

    assert {:ok, original} =
             Artifact.new([
               {:store, m.store},
               {:checkpoint_chunk_records, 4},
               {:checkpoint_fanout, 4} | settings
             ])

    counted = Elzoo.Artifact.CountingStore.wrap(m.store, self())

    assert {:ok, lowered} =
             Artifact.new([
               {:store, counted},
               {:checkpoint_chunk_records, chunks},
               {:checkpoint_fanout, fanout} | settings
             ])

    {original, lowered}
  end

  defp assert_checkpoint_layout(store, stream, kind, sequence, chunks, fanout, family \\ :anchor) do
    root = Elzoo.Artifact.CheckpointTree.root_version(kind, family)

    assert {:ok,
            %{
              sequence: ^sequence,
              model: <<_::binary-size(27), ^chunks::16, ^fanout::16, _::binary>>
            }} =
             Elzoo.DurableLog.Store.read(store, :latest_checkpoint, [stream, root])
  end

  @tag timeout: 180_000
  test "ELZ-531 incremental checkpoints have a pinned stored model-byte total" do
    {m, _fake} = fake_memory()

    art = %{
      m.art
      | checkpoint_rows: 16,
        checkpoint_chunk_records: 4,
        checkpoint_fanout: 4,
        store: Elzoo.Artifact.CountingStore.wrap(m.store, self())
    }

    c = caller("stored-model-size")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    store = Elzoo.DurableLog.Store

    for version <- 1..300 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("v#{version}"))
    end

    models = drain_checkpoint_writes(stream)
    assert {:ok, %{revision: 600, low_water: 0}} = store.read(m.store, :head, [stream])

    assert {:ok, %{model: <<1, 1, level, _::binary>>}} =
             store.read(m.store, :latest_checkpoint, [stream, Artifact.checkpoint_version()])

    model_bytes = Enum.sum(Enum.map(models, &byte_size(&1.model)))

    max_chunk =
      models
      |> Enum.filter(&String.starts_with?(&1.model, "{"))
      |> Enum.map(&byte_size(&1.model))
      |> Enum.max()

    assert model_bytes <= 2 * 600 * (max_chunk + (level + 1) * (33 + 100 * 4))
    assert model_bytes == 375_527
  end

  test "ELZ-531 an incremental root crossing retention is replaced in full" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.CheckpointScenarios.retention_race(m)
  end

  test "ELZ-531 seeded and full views give matching lifecycle and cleanup results" do
    primary = s3_memory()
    reference = H.memory(object_store: primary.art.object_store)
    Elzoo.Artifact.CheckpointScenarios.equal_views(primary, reference)
  end

  test "ELZ-531 state and stamp changes rewrite checkpoint flags and aggregates" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16, checkpoint_chunk_records: 4, checkpoint_fanout: 4}
    c = caller("aggregate-update")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    scope = %{tenant: c.tenant, artifact_id: id}
    store = Elzoo.DurableLog.Store
    tree = Elzoo.Artifact.CheckpointTree
    expiry = H.epoch() + 100

    assert {:ok, %{version: 1}} =
             Artifact.stage(art, c, id, H.input("bytes", retain_until_unix_ms: expiry))

    assert {:ok, %{retained_through: 1}} = Artifact.compact(art, c, id)
    Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 15)
    assert {:ok, %{version: 1}} = Artifact.commit(art, c, id, 1)

    assert {:ok, root} =
             store.read(m.store, :latest_checkpoint, [stream, Artifact.checkpoint_version()])

    assert {:ok, snapshot} =
             tree.load(m.store, stream, scope, :artifact, root, %{revision: 17, low_water: 1})

    assert [%{committed: true, absent_at: nil}] = snapshot.values
    assert [%{live_count: 1, pending_cleanup: 0, min_expiry: ^expiry}] = snapshot.node.entries

    Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 15)
    assert {:ok, %{record: deleted}} = Artifact.delete(art, c, id, 1)

    assert {:ok, root} =
             store.read(m.store, :latest_checkpoint, [stream, Artifact.checkpoint_version()])

    assert {:ok, snapshot} =
             tree.load(m.store, stream, scope, :artifact, root, %{revision: 33, low_water: 1})

    assert [%{committed: true, absent_at: nil}] = snapshot.values

    assert [%{live_count: 0, pending_cleanup: 1, min_expiry: 0xFFFFFFFFFFFFFFFF}] =
             snapshot.node.entries

    payload = Record.absent_payload(deleted, :absent, deleted.state_at)
    H.append_foreign!(m.store, stream, Record.absent(), payload)
    assert {:ok, %{retained_through: 34}} = Artifact.compact(art, c, id)

    assert {:ok, anchor} =
             store.read(m.store, :latest_checkpoint, [stream, tree.root_version(:artifact, :anchor)])

    assert {:ok, snapshot} =
             tree.load(m.store, stream, scope, :artifact, anchor, %{revision: 34, low_water: 34})

    assert [%{record: ^deleted, committed: true, absent_at: at}] = snapshot.values
    assert at == deleted.state_at
    assert [%{live_count: 0, pending_cleanup: 0}] = snapshot.node.entries
  end

  test "ELZ-531 growth in a state stamp splits a formerly fitting chunk" do
    {m, _fake} = fake_memory()

    art = %{
      m.art
      | checkpoint_rows: :never,
        checkpoint_chunk_records: 4,
        checkpoint_fanout: 4,
        max_metadata_bytes: 3_000
    }

    c = caller("chunk-byte-split")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    store = Elzoo.DurableLog.Store
    anchor = Artifact.checkpoint_version() + 0xFFFFFF

    TestClock.set(m.clock, 1)

    for version <- 1..3 do
      assert {:ok, %{version: ^version}} =
               Artifact.put(
                 art,
                 c,
                 id,
                 H.input("v#{version}", metadata: %{padded: String.duplicate("a", 2_500)})
               )
    end

    assert {:ok, %{retained_through: 6}} = Artifact.compact(art, c, id)
    capacity = byte_size(stream) + 131

    assert {:ok, %{model: model}} =
             store.read(m.store, :read_checkpoint, [
               stream,
               6,
               Artifact.checkpoint_version() + 0x800000
             ])

    assert {:ok, %{model: <<1, 1, 0, 6::64, _::binary-size(20), 1::16, _::binary>>}} =
             store.read(m.store, :latest_checkpoint, [stream, anchor])

    limits = %{art.limits | max_checkpoint_bytes: byte_size(model) + capacity}
    art = %{art | checkpoint_rows: 16, limits: limits}
    Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 15)
    TestClock.set(m.clock, H.epoch())
    assert {:ok, _} = Artifact.delete(art, c, id, 1)

    assert {:ok, %{model: <<1, 1, 0, 22::64, _::binary-size(20), 2::16, _::binary>>}} =
             store.read(m.store, :latest_checkpoint, [stream, Artifact.checkpoint_version()])

    assert {:ok, %{version: 3}} = Artifact.head(art, c, id)
  end

  test "ELZ-531 rejects altered root keys, ranges, heads and linked children" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16, checkpoint_chunk_records: 4, checkpoint_fanout: 4}
    c = caller("root-validation")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    root_key = Artifact.checkpoint_version() + 0xFFFFFF
    child_key = Artifact.checkpoint_version() + 0x800000
    store = Elzoo.DurableLog.Store

    for number <- 1..8 do
      assert {:ok, %{version: ^number}} = Artifact.put(art, c, id, H.input("bytes"))
    end

    assert {:ok, root} = store.read(m.store, :read_checkpoint, [stream, 16, root_key])
    assert {:ok, child} = store.read(m.store, :read_checkpoint, [stream, 16, child_key])
    H.corrupt_row(m.store, stream, 1, %{digest: <<0::256>>})
    assert {:ok, %{version: 8}} = Artifact.head(art, c, id)

    for invalid <- [
          %{root | model: binary_replace(root.model, 19, <<7::64>>)},
          %{root | model: binary_replace(root.model, 33, <<2::64>>)},
          %{root | cursor: {16, true, []}},
          %{root | fold_version: 1}
        ] do
      alter_checkpoint(m.store, stream, 16, root_key, invalid)
      assert {:error, {:store_damaged, %{first: {:unreadable, 1}}}} = Artifact.head(art, c, id)
    end

    altered_model =
      child.model |> Jason.decode!() |> Map.put("tenant", "another") |> Jason.encode!()

    bad_child = %{child | model: altered_model}
    alter_checkpoint(m.store, stream, 16, child_key, bad_child)

    root_with_hash = %{
      root
      | model: binary_replace(root.model, 69, :crypto.hash(:sha256, altered_model))
    }

    alter_checkpoint(m.store, stream, 16, root_key, root_with_hash)
    assert {:error, {:store_damaged, %{first: {:unreadable, 1}}}} = Artifact.versions(art, c, id)

    alter_checkpoint(m.store, stream, 16, root_key, root)
    alter_checkpoint(m.store, stream, 16, child_key, %{child | seen: %{16 => <<0::256>>}})
    assert {:error, {:store_damaged, %{first: {:unreadable, 1}}}} = Artifact.versions(art, c, id)
    alter_checkpoint(m.store, stream, 16, child_key, child)
    assert {:ok, [%{version: 1} | _] = records} = Artifact.versions(art, c, id)
    assert List.last(records).version == 8
  end

  defp binary_replace(binary, offset, replacement) do
    size = byte_size(replacement)
    <<prefix::binary-size(^offset), _::binary-size(^size), suffix::binary>> = binary
    prefix <> replacement <> suffix
  end

  defp alter_checkpoint(store, stream, sequence, version, checkpoint) do
    digest = :crypto.hash(:sha256, Elzoo.Checkpoint.canonical_bytes(checkpoint))

    attrs =
      checkpoint |> Map.take([:fold_version, :model, :cursor, :seen]) |> Map.put(:digest, digest)

    :ok = Elzoo.DurableLog.Memory.corrupt(store, :checkpoints, {stream, sequence, version}, attrs)
  end

  test "ELZ-531 compact retry reuses its verified anchor and distinguishes retention races" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.CheckpointScenarios.compact_outcomes(m)
  end

  # ── ELZ-487: put/5 aborts what it abandons; delete_all/3 ────────────

  alias Elzoo.Artifact.DeleteAllScenarios, as: E

  defp s3_memory do
    if not s3?(), do: raise("ELZOO_TEST_S3_* required (fail closed)")
    memory()
  end

  test "E1 put/5 aborts the version whose commit lost the CAS (#1120)",
    do: E.put_cas_loss(s3_memory())

  test "E2 put/5 aborts every version when the retries are spent",
    do: E.put_spent_retries(s3_memory())

  test "E3 put/5 aborts after a verification failure of an acknowledged upload",
    do: E.put_verify_failures(s3_memory())

  test "E4 put/5 keeps the version after unknown outcomes" do
    {m, pid} = fake_memory()
    E.put_keeps(m, pid)
  end

  test "E11 put/5 aborts after a size mismatch at verification" do
    {m, pid} = fake_memory()
    E.put_size_mismatch(m, pid)
  end

  test "E12 put/5 aborts after staging_expired, access_denied and expired",
    do: E.put_gate_failures(s3_memory())

  test "E13 put/5 tries an abort that lost its CAS again", do: E.put_abort_retry(s3_memory())

  test "E14 delete_all/3 keeps an uncertain young upload unsettled until staging_ttl_ms" do
    {m, pid} = fake_memory()
    E.delete_all_late_upload(m, pid)
  end

  test "E16 delete_all/3 probe B: the TTL point between two passes" do
    {m, pid} = fake_memory()
    E.delete_all_probe_b(m, pid)
  end

  test "E17 delete_all/3 settled invariant across interleavings" do
    {m, pid} = fake_memory()
    E.delete_all_interleavings(m, pid)
  end

  test "E15 delete_all/3 sweeps a version staged after its last deletion append",
    do: E.delete_all_stage_after_last_append(s3_memory())

  test "E5 delete_all/3 removes staging, committed and deleted versions",
    do: E.delete_all_versions(s3_memory())

  test "E6 delete_all/3 reaps a due version and refuses a denied one",
    do: E.delete_all_due_and_refused(s3_memory())

  test "E7 delete_all/3 reports a refused object delete and retries it" do
    {m, pid} = fake_memory()
    E.delete_all_refused_object(m, pid)
  end

  test "E8 delete_all/3 reloads after a conflict and stops after the last try",
    do: E.delete_all_conflicts(s3_memory())

  test "E9 delete_all/3 moves more versions than max_batch_size in batches",
    do: E.delete_all_batches(s3_memory())

  test "E10 erase_event/2 matches the law-covered Cure table" do
    cure = :"Cure.Elzoo.Artifact"
    assert apply(cure, :erase_event, [:VStaging, true]) == :EvAbort
    assert apply(cure, :erase_event, [:VStaging, false]) == :EvAbort
    assert apply(cure, :erase_event, [:VCommitted, true]) == :EvReap
    assert apply(cure, :erase_event, [:VCommitted, false]) == :EvDelete

    for state <- [:VStaging, :VCommitted],
        due <- [true, false],
        do:
          assert(
            apply(cure, :step, [state, apply(cure, :erase_event, [state, due])]) ==
              {:GoTo, :VDeleted}
          )
  end

  # ── ELZ-491: the staging record before the object put; sweep_unrecorded/4 ─

  alias Elzoo.Artifact.RecordFirstScenarios, as: R

  test "R1 a stage that loses its record append writes no byte (#1133)",
    do: R.stage_race(s3_memory())

  test "R2 put/5 through the same race records every key", do: R.put_race(s3_memory())

  test "R3 no object put without a staging record; a landed record without an object is reaped" do
    {m, pid} = fake_memory()
    R.no_put_without_record(m, pid)
  end

  test "R4 refused, acknowledged and unknown object puts after the record" do
    {m, pid} = fake_memory()
    R.upload_outcomes(m, pid)
  end

  test "a refused put cleans up staging even when the terms exclude the writer" do
    {%{art: art}, fake} = fake_memory()
    writer = caller(id("tenant"))
    reader = caller(writer.tenant, principal: "reader")
    access = %{tenant: writer.tenant, principals: [reader.principal], scopes: :any}
    aid = id("refused")
    H.fake_fail_once(fake, :put, 403)

    assert {:error, {:object_store_refused, :denied}} =
             Artifact.put(art, writer, aid, H.input("data", access: access))

    version = %{artifact_id: aid, version: 1}
    assert {:error, :access_denied} = Artifact.status(art, writer, version)
    assert {:ok, %{record: %{state: :deleted}}} = Artifact.status(art, reader, version)
  end

  test "R5 a staged object never committed is reaped with its bytes",
    do: R.staged_never_committed(s3_memory())

  test "R6 a staging record of the base revision still commits, reads and deletes",
    do: R.old_record_shape(s3_memory())

  test "R8 a never-committed version is unsettled until staging_ttl_ms, object present or absent" do
    {m, pid} = fake_memory()
    R.never_committed_unsettled(m, pid)
  end

  test "R11 a commit before the stage's own PUT finds nothing under the stage's key",
    do: R.commit_before_own_put(s3_memory())

  test "R10 sweep_unrecorded/4 keeps a legacy orphan that a stage may still claim",
    do: R.sweep_keeps_claimable(s3_memory())

  test "R9 sweep_unrecorded/4 fails closed before it deletes anything",
    do: R.sweep_fails_closed(s3_memory())

  test "R7 sweep_unrecorded/4 removes objects with no record and keeps recorded ones",
    do: R.sweep(s3_memory())

  test "ELZ-531 incremental membership splits keep the new root usable" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16, checkpoint_chunk_records: 4, checkpoint_fanout: 4}
    tenant = "membership-insert"
    c = caller(tenant)
    stream = Record.index_stream(tenant)
    scope = %{tenant: tenant, artifact_id: nil}
    store = Elzoo.DurableLog.Store
    tree = Elzoo.Artifact.CheckpointTree

    for number <- 1..16 do
      assert {:ok, %{version: 1}} = Artifact.stage(art, c, "id-#{number}", H.input("bytes"))
    end

    assert {:ok, head} = store.read(m.store, :head, [stream])

    assert {:ok, root} =
             store.read(m.store, :latest_checkpoint, [
               stream,
               tree.root_version(:membership, :anchor)
             ])

    assert {:ok, before} = tree.load(m.store, stream, scope, :membership, root, head)
    assert length(checkpoint_leaves(before)) == 4

    for number <- 17..32 do
      assert {:ok, %{version: 1}} = Artifact.stage(art, c, "id-#{number}", H.input("bytes"))
    end

    assert {:ok, head} = store.read(m.store, :head, [stream])

    assert {:ok, root} =
             store.read(m.store, :latest_checkpoint, [
               stream,
               tree.root_version(:membership, :incremental)
             ])

    assert {:ok, current} = tree.load(m.store, stream, scope, :membership, root, head)
    assert current.node.count == 32
    assert length(checkpoint_leaves(current)) > length(checkpoint_leaves(before))
    for number <- 1..32, do: assert(tree.member?(current, "id-#{number}"))
    refute tree.member?(current, "id-33")
  end

  test "ELZ-531 rejects a non-root node whose children leave a gap" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16, checkpoint_chunk_records: 2, checkpoint_fanout: 2}
    c = caller("child-partition")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    store = Elzoo.DurableLog.Store
    root_version = Artifact.checkpoint_version() + 0xFFFFFF

    for number <- 1..8 do
      assert {:ok, %{version: ^number}} = Artifact.put(art, c, id, H.input("bytes"))
    end

    assert {:ok, %{model: model} = root} =
             store.read(m.store, :read_checkpoint, [stream, 16, root_version])

    assert <<1, 1, 1, _::binary-size(30), 1::64, 4::64, _::64, 16::64, index::32, _::binary>> =
             model

    child_version = Artifact.checkpoint_version() + index
    assert {:ok, child} = store.read(m.store, :read_checkpoint, [stream, 16, child_version])
    H.corrupt_row(m.store, stream, 1, %{digest: <<0::256>>})
    assert {:ok, [%{version: 1} | _] = records} = Artifact.versions(art, c, id)
    assert List.last(records).version == 8

    child_model = binary_replace(child.model, 33, <<2::64>>)
    alter_checkpoint(m.store, stream, 16, child_version, %{child | model: child_model})
    root_model = binary_replace(model, 69, :crypto.hash(:sha256, child_model))
    alter_checkpoint(m.store, stream, 16, root_version, %{root | model: root_model})
    assert {:error, {:store_damaged, %{first: {:unreadable, 1}}}} = Artifact.versions(art, c, id)
  end

  test "ELZ-531 an index with only foreign rows refuses compaction" do
    {m, _fake} = fake_memory()
    c = caller("foreign-only-index")
    stream = Record.index_stream(c.tenant)
    store = Elzoo.DurableLog.Store

    assert {:ok, %{stream: ^stream, revision: 0, retained_through: 0}} =
             Artifact.compact_index(m.art, c)

    H.append_foreign!(m.store, stream)

    assert {:error, {:invalid, :empty_index}} = Artifact.compact_index(m.art, c)
    assert {:ok, %{revision: 1, low_water: 0}} = store.read(m.store, :head, [stream])
    assert {:ok, [%{kind: "foreign", sequence: 1}], _} = store.read(m.store, :read, [stream, 1, 1])
    assert {:ok, %{entries: [], cursor: nil}} = Artifact.list(m.art, c, 1, nil)
  end

  test "ELZ-531 the migration guide names the Store callback arities" do
    readme =
      [
        Path.expand("../../../../../pieces/state/artifact/README.md", __DIR__),
        Path.expand("../../.elzoo/pieces/state/artifact/README.md", __DIR__)
      ]
      |> Enum.find(&File.regular?/1)
      |> File.read!()

    [_, migration | _] = String.split(readme, ~r/^(- ELZ-531 \(#1268\)|- ELZ-487 )/m)

    names = [:latest_checkpoint, :read_checkpoint, :put_checkpoint, :retain]

    expected =
      for {name, arity} <- Elzoo.DurableLog.Store.behaviour_info(:callbacks),
          name in names,
          into: MapSet.new(),
          do: "#{name}/#{arity}"

    actual =
      ~r/`((?:latest_checkpoint|read_checkpoint|put_checkpoint|retain)\/\d+)`/
      |> Regex.scan(migration, capture: :all_but_first)
      |> Enum.map(&hd/1)
      |> MapSet.new()

    assert MapSet.size(expected) == length(names)
    assert actual == expected
  end

  test "ELZ-532 selecting checkpoint paths reads shared nodes once" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: :never, checkpoint_chunk_records: 2, checkpoint_fanout: 2}
    caller = caller("selective-checkpoint")
    id = "artifact"
    stream = Record.stream(caller.tenant, id)
    scope = %{tenant: caller.tenant, artifact_id: id}
    store = Elzoo.DurableLog.Store
    tree = Elzoo.Artifact.CheckpointTree

    for version <- 1..8 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, caller, id, H.input("bytes"))
    end

    assert {:ok, %{retained_through: 16}} = Artifact.compact(art, caller, id)
    key = tree.root_version(:artifact, :anchor)
    assert {:ok, checkpoint} = store.read(m.store, :read_checkpoint, [stream, 16, key])
    assert {:ok, head} = store.read(m.store, :head, [stream])
    counted = Elzoo.Artifact.CountingStore.wrap(m.store, self())

    assert {:ok, seed} = tree.open(counted, stream, scope, :artifact, checkpoint, head)
    assert drain_store_calls().calls == %{}
    assert {:ok, first} = tree.select(seed, [1, 3])
    assert Enum.map(first.values, & &1.record.version) == [1, 2, 3, 4]
    assert drain_store_calls().calls == %{{:read_checkpoint, stream} => 3}
    assert tree.unread_head(first) == 8

    assert {:ok, cached} = tree.select(first, [1, 8])
    assert Enum.map(cached.values, & &1.record.version) == [1, 2, 3, 4, 7, 8]
    assert drain_store_calls().calls == %{{:read_checkpoint, stream} => 2}
    assert tree.unread_head(cached) == 6

    assert {:ok, _} = tree.select(cached, [2, 8])
    assert drain_store_calls().calls == %{}
  end

  test "ELZ-532 a tail that deletes the head descends to the highest untouched chunk" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: :never, checkpoint_chunk_records: 2, checkpoint_fanout: 2}
    c = caller("selective-head")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    counted = %{art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self())}

    for version <- 1..16 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("v#{version}"))
    end

    assert {:ok, %{retained_through: 32}} = Artifact.compact(art, c, id)
    assert {:ok, %{version: 16}} = Artifact.head(counted, c, id)
    assert drain_store_calls().calls[{:read_checkpoint, stream}] == 3

    for version <- 16..13//-1 do
      assert {:ok, _} = Artifact.delete(art, c, id, version)
    end

    assert {:ok, %{version: 12}} = Artifact.head(counted, c, id)
    calls = drain_store_calls()
    assert calls.calls[{:read_checkpoint, stream}] == 6
    assert calls.rows == %{stream => 4}

    for version <- 12..9//-1, do: assert({:ok, _} = Artifact.delete(art, c, id, version))
    assert {:ok, %{version: 8}} = Artifact.head(counted, c, id)
    calls = drain_store_calls()
    assert calls.calls[{:read_checkpoint, stream}] == 10
    assert calls.rows == %{stream => 8}
  end

  test "ELZ-532 head descent skips empty checkpoint branches and returns no head after deletion" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: :never, checkpoint_chunk_records: 2, checkpoint_fanout: 2}
    c = caller("empty-head-branches")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    counted = %{art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self())}

    for version <- 1..16 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("record"))
    end

    for version <- 9..15, do: assert({:ok, _} = Artifact.delete(art, c, id, version))
    assert {:ok, %{retained_through: 39}} = Artifact.compact(art, c, id)
    assert {:ok, _} = Artifact.delete(art, c, id, 16)

    assert {:ok, %{version: 8}} = Artifact.head(counted, c, id)
    assert %{calls: calls, rows: %{^stream => 1}} = drain_store_calls()
    assert calls[{:read_checkpoint, stream}] == 6

    for version <- 1..8, do: assert({:ok, _} = Artifact.delete(art, c, id, version))
    assert {:error, :not_found} = Artifact.head(counted, c, id)
    assert %{calls: calls, rows: %{^stream => 9}} = drain_store_calls()
    assert calls[{:read_checkpoint, stream}] == 10
  end

  test "ELZ-532 commit loads the access gate in a different subtree than its staging record" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: :never, checkpoint_chunk_records: 2, checkpoint_fanout: 2}
    c = caller("cross-subtree-commit", principal: "owner")
    outsider = caller(c.tenant, principal: "outsider")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    counted = %{art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self())}
    input = H.input("record", access: %{tenant: c.tenant, principals: ["owner"], scopes: :any})

    for version <- 1..7 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, input)
    end

    assert {:ok, %{version: 8, state: :staging}} = Artifact.stage(art, c, id, input)
    for version <- 5..7, do: assert({:ok, _} = Artifact.delete(art, c, id, version))
    assert {:ok, %{retained_through: 18}} = Artifact.compact(art, c, id)

    assert {:error, :access_denied} = Artifact.commit(counted, outsider, id, 8)
    assert drain_store_calls().calls[{:read_checkpoint, stream}] == 4
    assert {:ok, %{version: 8}} = Artifact.commit(counted, c, id, 8)
    assert drain_store_calls().calls[{:read_checkpoint, stream}] == 4
  end

  test "ELZ-532 seeded read costs follow requested paths at both tested depths" do
    for {versions, depth} <- [{40, 2}, {800, 4}] do
      {m, _fake} = fake_memory()
      Elzoo.Artifact.SelectiveScenarios.read_cost(m, versions, depth)
    end
  end

  test "ELZ-532 tail rows update versions on three different node paths" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: :never, checkpoint_chunk_records: 2, checkpoint_fanout: 2}
    c = caller("tail-node-paths")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    counted = %{art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self())}

    for version <- 1..16 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("record"))
    end

    assert {:ok, %{retained_through: 32}} = Artifact.compact(art, c, id)

    for version <- [2, 6, 10] do
      assert {:ok, _} = Artifact.delete(art, c, id, version)
    end

    for version <- [2, 6, 10] do
      assert {:ok, %{record: %{version: ^version, state: :deleted}}} =
               Artifact.status(counted, c, %{artifact_id: id, version: version})

      assert %{calls: calls, rows: %{^stream => 3}} = drain_store_calls()
      assert calls[{:read_checkpoint, stream}] == 8
    end
  end

  test "ELZ-532 fifteen tail rows read the union of five chunk paths" do
    for {versions, branch_nodes} <- [{40, 2}, {800, 4}] do
      {m, _fake} = fake_memory()
      Elzoo.Artifact.SelectiveScenarios.tail_cost(m, versions, branch_nodes)
    end
  end

  test "ELZ-532 MinIO sweep keeps recorded keys and only claimable legacy orphans" do
    for {versions, depth} <- [{40, 2}, {800, 4}] do
      Elzoo.Artifact.SelectiveScenarios.sweep_cost(s3_memory(), versions, depth)
    end
  end

  test "ELZ-532 selective reads and writes skip a damaged unrelated branch until full compaction" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: 16, checkpoint_chunk_records: 2, checkpoint_fanout: 2}
    c = caller("selective-damage")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    broken_key = Artifact.checkpoint_version() + 0x800000
    store = Elzoo.DurableLog.Store

    for version <- 1..8 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("v#{version}"))
    end

    assert {:ok, %{sequence: 16}} =
             store.read(m.store, :read_checkpoint, [stream, 16, broken_key])

    :ok =
      Elzoo.DurableLog.Memory.corrupt(m.store, :checkpoints, {stream, 16, broken_key}, %{
        digest: <<0::256>>
      })

    observer = self()

    observe_broken = fn
      :read_checkpoint, [^stream, 16, ^broken_key] ->
        send(observer, :broken_chunk_read)
        :pass

      _, _ ->
        :pass
    end

    counted = %{art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self(), observe_broken)}
    assert {:ok, %{version: 8}} = Artifact.head(counted, c, id)
    assert drain_store_calls().calls[{:read_checkpoint, stream}] == 2
    refute_received :broken_chunk_read

    assert {:ok, %{bytes: "v1"}} = Artifact.get(counted, c, id, 1)
    assert drain_store_calls().rows == %{stream => 17}
    assert_received :broken_chunk_read

    assert {:ok, versions} = Artifact.versions(counted, c, id)
    assert length(versions) == 8
    assert drain_store_calls().rows == %{stream => 16}
    assert_received :broken_chunk_read

    Elzoo.Artifact.CheckpointScenarios.append_foreign(m.store, stream, 15)
    assert {:ok, %{version: 9}} = Artifact.stage(counted, c, id, H.input("next"))
    refute_received :broken_chunk_read

    assert {:ok, %{sequence: 32}} =
             store.read(m.store, :latest_checkpoint, [stream, Artifact.checkpoint_version()])

    drain_store_calls()

    assert {:ok, versions} = Artifact.versions(counted, c, id)
    assert length(versions) == 9
    assert drain_store_calls().rows == %{stream => 32}
    assert_received :broken_chunk_read

    assert {:ok, %{retained_through: 32}} = Artifact.compact(art, c, id)
    assert {:ok, :absent} = store.read(m.store, :read_checkpoint, [stream, 16, broken_key])
    assert {:ok, ^versions} = Artifact.versions(counted, c, id)
    refute Map.has_key?(drain_store_calls().rows, stream)
    refute_received :broken_chunk_read

    assert {:ok, %{sequence: 32}} = store.read(m.store, :read_checkpoint, [stream, 32, broken_key])

    :ok =
      Elzoo.DurableLog.Memory.corrupt(m.store, :checkpoints, {stream, 32, broken_key}, %{
        digest: <<0::256>>
      })

    assert {:ok, %{version: 8}} = Artifact.head(art, c, id)
    assert {:error, {:store_damaged, :incomplete_prefix}} = Artifact.versions(art, c, id)
    assert {:error, {:store_damaged, :incomplete_prefix}} = Artifact.get(art, c, id, 1)
  end

  test "ELZ-532 validates tail transitions for versions outside the requested path" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: :never, checkpoint_chunk_records: 2, checkpoint_fanout: 2}
    c = caller("selective-tail-validation")
    id = "artifact"
    stream = Record.stream(c.tenant, id)

    for version <- 1..8 do
      assert {:ok, %{version: ^version}} = Artifact.put(art, c, id, H.input("bytes"))
    end

    assert {:ok, %{record: deleted}} = Artifact.delete(art, c, id, 1)
    assert {:ok, %{retained_through: 17}} = Artifact.compact(art, c, id)
    illegal = %{deleted | state: :committed}

    Elzoo.Artifact.CheckpointScenarios.append_specs(m.store, stream, [
      {Record.committed(), 1, Record.payload(illegal)}
    ])

    assert {:error, {:store_damaged, %{first: {:illegal_transition, 1}}}} =
             Artifact.head(art, c, id)
  end

  test "ELZ-532 resolves the head alias from a seed and over a lower committed tail version" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: :never}
    c = caller("selective-head-alias")
    id = "artifact"
    request = %{artifact_id: id, version: :head}

    assert {:ok, %{version: 1}} = Artifact.stage(art, c, id, H.input("older"))
    assert {:ok, %{version: 2}} = Artifact.put(art, c, id, H.input("head"))
    assert {:ok, %{retained_through: 3}} = Artifact.compact(art, c, id)
    assert {:ok, %{record: %{version: 2}, object: :verified}} = Artifact.status(art, c, request)
    assert {:error, {:invalid, :state}} = Artifact.abort(art, c, request)

    assert {:ok, %{version: 1}} = Artifact.commit(art, c, id, 1)
    assert {:ok, %{record: %{version: 2}}} = Artifact.status(art, c, request)
    assert {:ok, %{record: %{version: 2, state: :deleted}}} = Artifact.delete(art, c, id, :head)
    assert {:ok, %{version: 1}} = Artifact.head(art, c, id)

    assert {:ok, %{retained_through: 5}} = Artifact.compact(art, c, id)
    assert {:ok, %{record: %{version: 1, state: :deleted}}} = Artifact.delete(art, c, id, :head)
  end

  test "ELZ-532 rejects a gap after a verified seed" do
    {m, _fake} = fake_memory()
    art = %{m.art | checkpoint_rows: :never}
    c = caller("selective-gap")
    id = "artifact"
    stream = Record.stream(c.tenant, id)
    assert {:ok, first} = Artifact.put(art, c, id, H.input("first"))
    assert {:ok, %{retained_through: 2}} = Artifact.compact(art, c, id)
    assert {:ok, ^first} = Artifact.head(art, c, id)
    key = Record.object_key(c.tenant, id, 3, first.sha256)
    gap = %{first | version: 3, object_key: key, state: :staging}

    Elzoo.Artifact.CheckpointScenarios.append_specs(m.store, stream, [
      {Record.staged(), 1, Record.payload(gap)}
    ])

    assert {:error, {:store_damaged, :incomplete_prefix}} = Artifact.head(art, c, id)
  end

  test "ELZ-532 a transient right-edge failure is not retried after a committed append" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveScenarios.right_edge_failure(m)
  end

  test "ELZ-532 a pruned right-edge link recovers from the retained anchor" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveScenarios.right_edge_retention(m)
  end

  test "ELZ-532 the read after a threshold stage seeds from the new root" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveScenarios.threshold_root(m)
  end

  test "ELZ-533 seeded index pages read their positions and distinct tail membership paths" do
    for size <- [100, 5_000] do
      {m, _fake} = fake_memory()
      Elzoo.Artifact.SelectiveIndexScenarios.page_cost(m, size)
    end
  end

  @tag timeout: 180_000
  test "ELZ-533 seeded and root-free pages agree across tail deduplication and a threshold write" do
    for size <- [100, 5_000] do
      {m, _fake} = fake_memory()
      Elzoo.Artifact.SelectiveIndexScenarios.equal_pages(m, size)
    end
  end

  test "ELZ-533 an inside page rejects a replaced index witness" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.replaced_witness(m)
  end

  test "ELZ-533 an index page rejects a mismatched membership count" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.mismatched_membership_count(m)
  end

  test "ELZ-533 selected position chunk rejects an internal duplicate ID" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.duplicate_position(m, :within)
  end

  test "ELZ-533 selected position chunks reject a duplicate ID across chunks" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.duplicate_position(m, :across)
  end

  test "ELZ-533 selected membership chunks reject duplicate IDs" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.duplicate_membership(m)
  end

  test "ELZ-533 a checksum-valid membership omission cannot duplicate a decoded position" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.membership_omission(m)
  end

  test "ELZ-533 recovery from a membership omission stops at the position budget" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.membership_omission_budget(m)
  end

  test "ELZ-533 required membership damage rebuilds both trees from a verified retained position" do
    for damage <- [:root, :node, :chunk] do
      {m, _fake} = fake_memory()
      Elzoo.Artifact.SelectiveIndexScenarios.repair_membership(m, damage)
    end
  end

  test "ELZ-533 recovers from a pruned membership child below a readable root" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.repair_pruned_membership(m)
  end

  test "Wave 2: pruned membership child beyond position repair budget falls back to anchor" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.repair_pruned_membership_over_budget(m)
  end

  test "ELZ-533 index writes carry unread membership damage until full compaction encounters it" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.carry_membership_damage(m)
  end

  test "ELZ-533 refuses membership recovery beyond its position verification budget" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.repair_budget(m)
  end

  test "ELZ-533 a staged index write reads only its right edge and tail membership paths" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.SelectiveIndexScenarios.writer(m)
  end

  @tag timeout: 180_000
  test "ELZ-534 cleanup reads only due, live and pending paths: reap 50" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.cost(m, fake, 50, :reap)
  end

  @tag timeout: 180_000
  test "ELZ-534 cleanup reads only due, live and pending paths: delete_all 50" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.cost(m, fake, 50, :delete_all)
  end

  @tag timeout: 180_000
  test "ELZ-534 cleanup reads only due, live and pending paths: reap 500" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.cost(m, fake, 500, :reap)
  end

  @tag timeout: 180_000
  test "ELZ-534 cleanup reads only due, live and pending paths: delete_all 500" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.cost(m, fake, 500, :delete_all)
  end

  test "ELZ-534 reaps staging and expiry on distinct selected paths" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.distinct_due_paths(m, fake)
  end

  test "ELZ-534 confirms successful deletes and retries refused and unknown outcomes" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.confirmation(m, fake)
  end

  test "ELZ-534 a regressed clock leaves deletion pending until its stamp" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.regressed_clock(m)
  end

  test "ELZ-534 a clock outside the timestamp domain leaves deletion pending" do
    {m, _fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.invalid_confirmation_clock(m)
  end

  test "ELZ-534 repeat after the window records absence and only sweep touches a stray key" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.repeat_window(m, fake)
  end

  test "ELZ-534 committed versions inside the window are settled but pending" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.committed_window(m, fake)
  end

  test "ELZ-534 legacy never-committed upload is pending until confirmation" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.legacy_window(m, fake)
  end

  test "ELZ-534 failed, indeterminate and racing confirmations preserve fold validity" do
    for mode <- [:failed, :landed, :race] do
      {m, _fake} = fake_memory()
      Elzoo.Artifact.CleanupScenarios.confirmation_failure(m, mode)
    end
  end

  test "ELZ-534 confirmation batches chain revisions and stop on failure" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.batch_interruption(m, fake)
  end

  test "ELZ-534 a new stage after confirmation retries the head without losing acknowledged cleanup" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.retry_after_confirmation(m, fake)
  end

  test "ELZ-534 a cleaner confirming between deletion batches avoids duplicate object work" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.concurrent_cleaner_during_erase(m, fake)
  end

  test "ELZ-534 abort confirmation and delete-all interruption" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.abort_and_interruption(m, fake)
  end

  test "ELZ-534 pending cleanup considers a deletion in the sampled tail" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.pending_tail(m, fake)
  end

  test "ELZ-534 a previous tree seeds migration and confirms all pending versions" do
    {m, fake} = fake_memory()
    Elzoo.Artifact.CleanupScenarios.migration(m, fake)
  end

  test "R9-7 invalid clock readings refuse before corrupting streams; retain propagates :caller_transaction; malformed opts and improper access lists refuse" do
    {m, _fake} = fake_memory()
    c = caller("clock-guard")
    id = "clock-artifact"

    assert {:ok, staged} = Artifact.stage(m.art, c, id, H.input("payload"))

    for bad_clock <- [
          fn -> -1 end,
          fn -> nil end,
          fn -> 9_223_372_036_854_775_808 end,
          fn -> raise "boom" end
        ] do
      bad_art = %{m.art | clock: bad_clock}
      assert {:error, :invalid} = Artifact.stage(bad_art, c, "bad-stage", H.input("x"))
      assert {:error, :invalid} = Artifact.commit(bad_art, c, id, staged.version)

      assert {:error, :invalid} =
               Artifact.abort(bad_art, c, %{artifact_id: id, version: staged.version})

      assert {:error, :invalid} = Artifact.reap(bad_art, c, id)

      assert {:ok, %{deleted: [], complete: false, interrupted: :invalid}} =
               Artifact.delete_all(bad_art, c, id)

      assert {:error, :invalid} = Artifact.get(bad_art, c, id, staged.version)
      assert {:error, :invalid} = Artifact.versions(bad_art, c, id)
      assert {:error, :invalid} = Artifact.list(bad_art, c, 10, nil)

      assert {:error, :invalid} =
               Artifact.status(bad_art, c, %{artifact_id: id, version: staged.version})
    end

    # The stream remains intact and readable/committable with a healthy clock.
    assert {:ok, committed} = Artifact.commit(m.art, c, id, staged.version)
    assert committed.state == :committed

    bad_art = %{m.art | clock: fn -> -1 end}
    assert {:error, :invalid} = Artifact.head(bad_art, c, id)
    assert {:error, :invalid} = Artifact.delete(bad_art, c, id, committed.version)
    assert {:error, :invalid} = Artifact.new_version(bad_art, c, id, H.input("v2"))
    assert {:ok, %{version: 1, state: :committed}} = Artifact.head(m.art, c, id)

    # list/4 checks expiry against a clock reading taken after loading the index and head.
    exp_id = "expiring-during-list"
    exp_at = H.epoch() + 5_000

    assert {:ok, _} =
             Artifact.put(
               m.art,
               c,
               exp_id,
               Map.put(H.input("ephemeral"), :access_expires_at_unix_ms, exp_at)
             )

    list_hook = fn
      :read, ["artifact-index/clock-guard", _, _] ->
        TestClock.set(m.clock, exp_at)
        :pass

      _, _ ->
        :pass
    end

    advancing = %{m.art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self(), list_hook)}
    assert {:ok, %{entries: entries}} = Artifact.list(advancing, c, 10, nil)
    refute Enum.any?(entries, &(&1.artifact_id == exp_id))
    TestClock.set(m.clock, H.epoch())

    # retain/4 propagates {:rejected, :caller_transaction} during compact/3
    hook = fn
      :retain, _ -> {:reply, {:rejected, :caller_transaction}}
      _, _ -> :pass
    end

    wrapped = %{m.art | store: Elzoo.Artifact.CountingStore.wrap(m.store, self(), hook)}
    assert {:error, :caller_transaction} = Artifact.compact(wrapped, c, id)

    # Improper principals/scopes lists and non-keyword/struct opts return typed errors instead of raising
    assert {:error, :invalid} =
             Artifact.stage(m.art, c, "imp1", %{
               bytes: "x",
               access: %{tenant: c.tenant, principals: ["alice" | :bad], scopes: :any}
             })

    assert {:error, :invalid} =
             Artifact.stage(m.art, c, "imp2", %{
               bytes: "x",
               access: %{tenant: c.tenant, principals: :any, scopes: ["read" | :bad]}
             })

    assert {:error, :invalid} = Artifact.put(m.art, c, "imp3", H.input("x"), [1])

    assert {:error, :invalid} =
             Artifact.put(m.art, c, "imp4", H.input("x"), [{:deadline_ms, 100} | :bad])

    assert {:error, {:invalid, :opts}} = Artifact.new([1])
    assert {:error, {:invalid, :opts}} = Artifact.new(nil)

    assert {:error, {:invalid, :fold}} =
             Artifact.new(
               store: {Elzoo.DurableLog.Memory, %URI{}},
               object_store: m.art.object_store
             )

    assert {:error, {:invalid, :fold}} =
             Artifact.new(store: {Elzoo.DurableLog.Memory, [1]}, object_store: m.art.object_store)

    assert {:error, {:invalid, :object_opts}} =
             Artifact.new(store: m.store, object_store: m.art.object_store, object_opts: [1])
  end

  test "R12-14.1: Artifact.put/5 with if_absent: true strips put-only opts before reconcile_put and commits" do
    bytes = "conditional-upload-payload"
    sha_b64 = :crypto.hash(:sha256, bytes) |> Base.encode64()
    parent = self()

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)

    server =
      spawn(fn ->
        loop = fn loop ->
          case :gen_tcp.accept(listen, 5_000) do
            {:ok, sock} ->
              req =
                Stream.repeatedly(fn -> :gen_tcp.recv(sock, 0, 2_000) end)
                |> Enum.reduce_while("", fn
                  {:ok, chunk}, acc ->
                    next = acc <> chunk

                    case :binary.split(next, "\r\n\r\n") do
                      [head, body] ->
                        len =
                          case Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head) do
                            [_, n] -> String.to_integer(n)
                            _ -> 0
                          end

                        if byte_size(body) >= len, do: {:halt, next}, else: {:cont, next}

                      _ ->
                        {:cont, next}
                    end

                  _, acc ->
                    {:halt, acc}
                end)

              reply =
                cond do
                  String.starts_with?(req, "PUT ") ->
                    send(parent, {:put_req, req})

                    "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nETag: \"e1\"\r\nx-amz-checksum-sha256: #{sha_b64}\r\nConnection: close\r\n\r\n"

                  String.starts_with?(req, "HEAD ") ->
                    send(parent, {:head_req, req})

                    "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(bytes)}\r\nETag: \"e1\"\r\nx-amz-checksum-sha256: #{sha_b64}\r\nConnection: close\r\n\r\n"

                  String.starts_with?(req, "DELETE ") ->
                    send(parent, {:delete_req, req})

                    "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

                  true ->
                    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                end

              :gen_tcp.send(sock, reply)
              :gen_tcp.close(sock)
              loop.(loop)

            _ ->
              :gen_tcp.close(listen)
          end
        end

        loop.(loop)
      end)

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listen)
    end)

    %{art: art} = memory(object_store: S3.stub_config(port))
    c = caller("t-#{id("t")}")
    aid = id("art")

    assert {:ok, rec} =
             Artifact.put(art, c, aid, H.input(bytes), if_absent: true, deadline_ms: 5_000)

    assert rec.state == :committed
    assert_received {:put_req, put_req}
    assert String.downcase(put_req) =~ "if-none-match: *"
    assert_received {:head_req, _}

    # Constructor-supplied put-only object_opts also work through put, new_version, and delete.
    m_ctor = memory(object_store: S3.stub_config(port))

    {:ok, art_ctor} =
      Artifact.new(
        store: m_ctor.store,
        object_store: m_ctor.object_store,
        clock: {:manual, m_ctor.clock},
        object_opts: [if_absent: true]
      )

    assert art_ctor.object_opts == [if_absent: true]

    aid2 = id("art-ctor")
    assert {:ok, rec1} = Artifact.put(art_ctor, c, aid2, H.input(bytes))
    assert rec1.state == :committed
    assert {:ok, rec2} = Artifact.new_version(art_ctor, c, aid2, H.input(bytes))
    assert rec2.state == :committed
    assert rec2.version == 2
    assert {:ok, %{object: :deleted}} = Artifact.delete(art_ctor, c, aid2, 2)
    assert_received {:delete_req, _}

    # Direct reconcile_put still rejects put-only options.
    assert %{status: :refused, reason: :invalid_request, origin: :local} =
             Elzoo.ObjectStore.reconcile_put(
               art.object_store,
               rec.object_key,
               :crypto.hash(:sha256, bytes),
               if_absent: true
             )
  end

  test "put/5 strips a put declaration on internal abandon delete without hiding bad declarations" do
    bytes = "put-decl-body"
    sha_b64 = Base.encode64(:crypto.hash(:sha256, bytes))
    wrong_sha_b64 = Base.encode64(:crypto.hash(:sha256, "different"))

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    parent = self()

    server =
      spawn_link(fn ->
        loop = fn loop ->
          case :gen_tcp.accept(listen) do
            {:ok, sock} ->
              req =
                Enum.reduce_while(1..64, "", fn _, acc ->
                  case :gen_tcp.recv(sock, 0, 2_000) do
                    {:ok, chunk} ->
                      next = acc <> chunk

                      case :binary.split(next, "\r\n\r\n") do
                        [head, body] ->
                          len =
                            case Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head) do
                              [_, n] -> String.to_integer(n)
                              _ -> 0
                            end

                          if byte_size(body) >= len, do: {:halt, next}, else: {:cont, next}

                        _ ->
                          {:cont, next}
                      end

                    _ ->
                      {:halt, acc}
                  end
                end)

              reply =
                cond do
                  String.starts_with?(req, "PUT ") and String.contains?(req, "art-decl-403") ->
                    send(parent, {:decl403_put_req, req})

                    "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

                  String.starts_with?(req, "PUT ") ->
                    send(parent, {:decl_put_req, req})

                    "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nETag: \"e1\"\r\nx-amz-checksum-sha256: #{sha_b64}\r\nConnection: close\r\n\r\n"

                  String.starts_with?(req, "HEAD ") ->
                    send(parent, {:decl_head_req, req})

                    "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(bytes)}\r\nETag: \"e1\"\r\nx-amz-checksum-sha256: #{wrong_sha_b64}\r\nConnection: close\r\n\r\n"

                  String.starts_with?(req, "DELETE ") and String.contains?(req, "art-decl-403") ->
                    send(parent, {:decl403_delete_req, req})

                    "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

                  String.starts_with?(req, "DELETE ") ->
                    send(parent, {:decl_delete_req, req})

                    "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

                  true ->
                    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                end

              :gen_tcp.send(sock, reply)
              :gen_tcp.close(sock)
              loop.(loop)

            _ ->
              :gen_tcp.close(listen)
          end
        end

        loop.(loop)
      end)

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listen)
    end)

    put_decl = %{
      "capability_id" => "integration/object-store",
      "operation" => "put",
      "classification" => "untrusted",
      "command" => %{
        "version" => 1,
        "kind" => "command",
        "message_id" => "m-artifact-put",
        "schema_id" => "elzoo/object-store-put",
        "schema_version" => 1,
        "producer" => %{"unit_id" => "u", "port_id" => "p"},
        "payload" => nil
      }
    }

    %{art: art} = memory(object_store: S3.stub_config(port))
    c = caller("t-#{id("decl")}")
    aid = id("art-decl")

    # Commit fails with object_mismatch (abandonable); abandon must send DELETE instead of
    # failing locally on the caller's "put" declaration.
    assert {:error, {:commit_failed, %{evidence: :object_mismatch}}} =
             Artifact.put(art, c, aid, H.input(bytes), declaration: put_decl)

    assert_received {:decl_put_req, _}
    assert_received {:decl_head_req, _}
    assert_received {:decl_delete_req, _}

    assert {:ok, %{record: %{version: 1, state: :deleted}}} =
             Artifact.status(art, c, %{artifact_id: aid, version: 1})

    # A malformed declaration is still refused locally before PUT and sends no DELETE.
    aid_bad = id("art-bad-decl")

    assert {:error, {:object_store_refused, :invalid_request}} =
             Artifact.put(art, c, aid_bad, H.input(bytes), declaration: %{"operation" => "put"})

    refute_received {:decl_put_req, _}
    refute_received {:decl_delete_req, _}

    # A provider-refused PUT (403) with a valid "put" declaration must still send DELETE on abort.
    aid403 = id("art-decl-403")

    assert {:error, {:object_store_refused, :denied}} =
             Artifact.put(art, c, aid403, H.input(bytes), declaration: put_decl)

    assert_received {:decl403_put_req, _}
    assert_received {:decl403_delete_req, _}

    assert {:ok, %{record: %{version: 1, state: :deleted}}} =
             Artifact.status(art, c, %{artifact_id: aid403, version: 1})

    # Issue #1722: a valid "delete" declaration passed to put/5 or stage/4 is refused locally
    # before any PUT (origin: :local, attested no-send). The internal staging abort must NOT
    # dispatch an HTTP DELETE and must report object: :absent on the deleted telemetry event.
    delete_decl = %{
      "capability_id" => "integration/object-store",
      "operation" => "delete",
      "classification" => "untrusted",
      "command" => %{
        "version" => 1,
        "kind" => "command",
        "message_id" => "m-artifact-delete",
        "schema_id" => "elzoo/object-store-delete",
        "schema_version" => 1,
        "producer" => %{"unit_id" => "u", "port_id" => "p"},
        "payload" => nil
      }
    }

    handler_id = "artifact-local-refusal-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:elzoo, :artifact, :deleted],
        fn _, m, d, _ ->
          send(
            test_pid,
            {:local_refusal_deleted, d.artifact_id, m.version, d.cause, d.object, d.confirmed}
          )
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    aid_del_put = id("art-del-decl-put")

    assert {:error, {:object_store_refused, :invalid_request}} =
             Artifact.put(art, c, aid_del_put, H.input(bytes), declaration: delete_decl)

    refute_received {:decl_put_req, _}
    refute_received {:decl_delete_req, _}
    assert_received {:local_refusal_deleted, ^aid_del_put, 1, :abort, :absent, false}

    assert {:ok, %{record: %{version: 1, state: :deleted}}} =
             Artifact.status(art, c, %{artifact_id: aid_del_put, version: 1})

    aid_del_stage = id("art-del-decl-stage")
    art_with_del = %{art | object_opts: [declaration: delete_decl]}

    assert {:error, {:object_store_refused, :invalid_request}} =
             Artifact.stage(art_with_del, c, aid_del_stage, H.input(bytes))

    refute_received {:decl_put_req, _}
    refute_received {:decl_delete_req, _}
    assert_received {:local_refusal_deleted, ^aid_del_stage, 1, :abort, :absent, false}

    assert {:ok, %{record: %{version: 1, state: :deleted}}} =
             Artifact.status(art, c, %{artifact_id: aid_del_stage, version: 1})

    # Even if the clock reaches created_at_unix_ms + staging_ttl_ms before the local-refusal
    # abort runs, skipping DELETE must NOT append a synthetic durable confirmation; a later
    # delete_all/3 pass observes the pending key, issues the real DELETE, and confirms it.
    tick = :atomics.new(1, [])
    :atomics.put(tick, 1, 1_000)
    stepping_clock = fn -> :atomics.add_get(tick, 1, 10) end
    m_ttl = memory(object_store: S3.stub_config(port))

    {:ok, art_ttl} =
      Artifact.new(
        store: m_ttl.store,
        object_store: m_ttl.object_store,
        clock: stepping_clock,
        staging_ttl_ms: 1
      )

    aid_ttl = id("art-del-decl-ttl")

    assert {:error, {:object_store_refused, :invalid_request}} =
             Artifact.put(art_ttl, c, aid_ttl, H.input(bytes), declaration: delete_decl)

    refute_received {:decl_put_req, _}
    refute_received {:decl_delete_req, _}
    assert_received {:local_refusal_deleted, ^aid_ttl, 1, :abort, :absent, false}

    assert {:ok, %{deleted: [], cleanup: %{1 => :deleted}, confirmed: [1], complete: true}} =
             Artifact.delete_all(art_ttl, c, aid_ttl)

    assert_received {:decl_delete_req, _}
  end

  @tag :artifact_memory_history
  @tag timeout: 240_000
  test "bounded version histories agree with Memory and object bytes" do
    fx = H.memory(object_store: H.config!())

    try do
      Elzoo.Artifact.VersionHistory.run(
        :memory,
        fx,
        "pieces/state/artifact/test/elzoo/artifact_test.exs"
      )
    after
      GenServer.stop(fx.memory)
      GenServer.stop(fx.clock)
    end
  end
end
