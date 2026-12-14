# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/recipe_store_test_helper.exs", __DIR__)

defmodule Elzoo.RecipeStoreTest do
  @moduledoc """
  The ten named groups of `state/recipe-store` (ELZ-171). Each scenario runs on
  the Memory Store and on the ready PostgreSQL Store (`ELZOO_TEST_DATABASE_URL`,
  a schema of its own for each test) over the disposable S3 test server
  (`ELZOO_TEST_S3_*`). A missing service fails the run: nothing is skipped.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  import Elzoo.RecipeStore.DualCase

  alias Elzoo.{Artifact, RecipeStore}
  alias Elzoo.RecipeStore.TestHelper, as: H
  alias Elzoo.RecipeStore.TestRepo

  @moduletag backend: :memory

  setup_all do
    {:ok, repo} = TestRepo.start_link(url: H.url!())
    Process.unlink(repo)
    # The module that started the Repo stops it: an idle pool must not outlive its module.
    on_exit(fn -> Supervisor.stop(repo) end)
    H.database_guard!(TestRepo)
    H.object_store!()
    :ok
  end

  setup %{backend: backend} do
    store =
      case backend do
        :memory ->
          H.memory_store()

        :postgres ->
          prefix = H.schema!(TestRepo)
          on_exit(fn -> H.drop!(TestRepo, prefix) end)
          H.pg_store(prefix)
      end

    tenant = H.tenant()
    %{store: store, tenant: tenant, c: H.caller(tenant), stream: H.stream(tenant)}
  end

  @tag capture_log: true
  test "guard_names_the_failure" do
    repo = Elzoo.RecipeStore.QuoteOnRepo

    start_supervised!(
      {repo,
       url: H.url!(),
       pool_size: 1,
       parameters: [quote_all_identifiers: "on"],
       types: Elzoo.RecipeStore.QuoteOnTypes,
       log: false}
    )

    error = assert_raise RuntimeError, fn -> H.database_guard!(repo) end
    assert error.message =~ "Postgrex.QueryError"
    assert error.message =~ "quote_all_identifiers"
    refute error.message =~ "unreachable"

    :ok = stop_supervised(repo)

    assert_raise RuntimeError, ~r/ELZOO_TEST_DATABASE_URL is unreachable/, fn ->
      H.database_guard!(repo)
    end
  end

  defp put!(rs, c, package) do
    {:ok, identity} = RecipeStore.put(rs, c, package)
    identity
  end

  defp pass!(rs, c, identity) do
    {:ok, %{identity: ^identity}} = RecipeStore.check(rs, c, identity, H.facts())
    identity
  end

  defp checked!(rs, c, package), do: put!(rs, c, package) |> then(&pass!(rs, c, &1))

  defp kind_count(store, stream, kind), do: length(H.kinds(store, stream, kind))

  defp artifact_versions(art, c, identity),
    do: Artifact.versions(art, c, H.artifact_id(identity))

  defp tenant_append?(s, records, kind),
    do: H.tenant_stream?(s) and Enum.any?(records, &(&1.kind == kind))

  # Records, for each append to an artifact stream, whether it deletes a
  # version and whether the tenant stream held the mark then.
  defp mark_probe(store, stream) do
    {:ok, probe} = Agent.start_link(fn -> %{armed: false, seen: []} end)

    hook = fn s, _expected, records ->
      if H.artifact_stream?(s) do
        deleting = Enum.any?(records, &(&1.kind == "artifact_deleted"))
        marked = Enum.any?(H.rows(store, stream), &match?({"recipe_deleted", _}, &1))
        Agent.update(probe, &%{&1 | seen: [{deleting, marked} | &1.seen]})

        if deleting and Agent.get_and_update(probe, &{&1.armed, %{&1 | armed: false}}),
          do: {:reply, {:rejected, :invalid_revision}},
          else: :pass
      else
        :pass
      end
    end

    {probe, hook}
  end

  # ── 1 ────────────────────────────────────────────────────────────────

  describe "immutable_versions" do
    dual "put then get gives the same map; access expiry and retention are :never",
         %{store: store, c: c, stream: stream} do
      %{rs: rs, art: art} = H.build(store)
      pkg = H.package()
      id = put!(rs, c, pkg)
      assert id == pkg["identity"]
      assert {:ok, ^pkg} = RecipeStore.get(rs, c, id)

      assert {:ok, %{record: %{access_expires_at_unix_ms: :never, retain_until_unix_ms: :never}}} =
               Artifact.get(art, c, H.artifact_id(id), :head)

      assert [%{"identity" => ^id}] = H.kinds(store, stream, "recipe_stored")
    end

    dual "the same package twice gives one version and one stored record",
         %{store: store, c: c, stream: stream} do
      %{rs: rs, art: art} = H.build(store)
      pkg = H.package()
      id = put!(rs, c, pkg)
      assert {:ok, ^id} = RecipeStore.put(rs, c, pkg)
      assert {:ok, [%{version: 1}]} = artifact_versions(art, c, id)
      assert kind_count(store, stream, "recipe_stored") == 1
      assert [{"recipe_stored", _}] = H.rows(store, stream)
    end

    dual "put of a deleted identity is :deleted and adds no artifact version",
         %{store: store, c: c} do
      %{rs: rs, art: art} = H.build(store)
      pkg = H.package()
      id = put!(rs, c, pkg)
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      assert {:error, :deleted} = RecipeStore.put(rs, c, pkg)
      assert {:ok, [%{version: 1, state: :deleted}]} = artifact_versions(art, c, id)
    end

    dual "a put whose stored append failed once is completed by a second put",
         %{store: store, c: c, stream: stream} do
      hook = H.refuse_once(fn s, _, recs -> tenant_append?(s, recs, "recipe_stored") end)
      %{rs: rs, art: art} = H.build(store, log_hook: hook)
      pkg = H.package()
      id = pkg["identity"]

      assert {:error, {:log, :invalid_revision}} = RecipeStore.put(rs, c, pkg)
      assert [] = H.rows(store, stream)
      assert {:error, :not_found} = RecipeStore.get(rs, c, id)

      assert {:ok, ^id} = RecipeStore.put(rs, c, pkg)
      assert {:ok, ^pkg} = RecipeStore.get(rs, c, id)
      assert kind_count(store, stream, "recipe_stored") == 1
      assert {:ok, [_, _]} = artifact_versions(art, c, id)
    end

    dual "two concurrent puts of one package give one stored record; get gives the map whatever the artifact versions",
         %{store: store, c: c, stream: stream} do
      hook = H.pause_once(self(), fn s, _, _ -> H.artifact_stream?(s) end)
      %{rs: rs, art: art} = H.build(store, artifact_hook: hook)
      pkg = H.package()
      id = pkg["identity"]

      # The first put read the empty stream and waits before its artifact write.
      first = Task.async(fn -> RecipeStore.put(rs, c, pkg) end)
      assert_receive {:paused, pid}, 10_000
      assert {:ok, ^id} = RecipeStore.put(rs, c, pkg)
      send(pid, :go)
      assert {:ok, ^id} = Task.await(first, 30_000)

      assert kind_count(store, stream, "recipe_stored") == 1
      assert {:ok, ^pkg} = RecipeStore.get(rs, c, id)
      assert {:ok, versions} = artifact_versions(art, c, id)
      assert length(versions) == 2
      assert Enum.all?(versions, &(&1.state == :committed))
    end

    dual "a put that loses against a concurrent delete is :deleted and leaves no committed artifact version",
         %{store: store, c: c, stream: stream} do
      hook = H.pause_once(self(), fn s, _, _ -> H.artifact_stream?(s) end)
      %{rs: rs, art: art} = H.build(store, artifact_hook: hook)
      pkg = H.package()
      id = pkg["identity"]

      first = Task.async(fn -> RecipeStore.put(rs, c, pkg) end)
      assert_receive {:paused, pid}, 10_000
      # Meanwhile the same package is stored and deleted.
      assert {:ok, ^id} = RecipeStore.put(rs, c, pkg)
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      send(pid, :go)

      assert {:error, :deleted} = Task.await(first, 30_000)
      assert kind_count(store, stream, "recipe_stored") == 1
      assert {:ok, versions} = artifact_versions(art, c, id)
      assert versions != []
      assert Enum.all?(versions, &(&1.state == :deleted))
      assert {:error, :deleted} = RecipeStore.get(rs, c, id)
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
    end

    dual "a changed package gives another identity and both stay readable",
         %{store: store, c: c} do
      %{rs: rs} = H.build(store)
      a = H.package()
      b = H.package(version: "2")
      refute a["identity"] == b["identity"]
      ida = put!(rs, c, a)
      idb = put!(rs, c, b)
      assert {:ok, ^a} = RecipeStore.get(rs, c, ida)
      assert {:ok, ^b} = RecipeStore.get(rs, c, idb)
      assert {:ok, [%{identity: ^ida}, %{identity: ^idb}]} = RecipeStore.versions(rs, c)
    end

    dual "a malformed package is :invalid_package and writes nothing",
         %{store: store, c: c, stream: stream} do
      %{rs: rs} = H.build(store)
      good = H.package()

      for bad <- [
            %{},
            "not a map",
            nil,
            Map.put(good, "identity", "recipe-package-v1:sha256:" <> String.duplicate("0", 64)),
            Map.put(good, "extra", 1),
            Map.delete(good, "graph"),
            %{good | "name" => "other-name"}
          ] do
        assert {:error, :invalid_package} = RecipeStore.put(rs, c, bad)
      end

      assert [] = H.rows(store, stream)
    end

    dual "bytes that do not match the identity are :integrity_mismatch",
         %{store: store, c: c} do
      %{rs: rs, art: art} = H.build(store)
      pkg = H.package()
      id = put!(rs, c, pkg)
      aid = H.artifact_id(id)
      input = fn bytes -> %{bytes: bytes, media_type: "application/json"} end

      # A newer artifact version, written around this Piece, holds another package.
      assert {:ok, _} = Artifact.put(art, c, aid, input.(Jason.encode!(H.package(version: "2"))))
      assert {:error, :integrity_mismatch} = RecipeStore.get(rs, c, id)

      assert {:ok, _} = Artifact.put(art, c, aid, input.("not json"))
      assert {:error, :integrity_mismatch} = RecipeStore.get(rs, c, id)
      assert {:error, :integrity_mismatch} = RecipeStore.check(rs, c, id, H.facts())
    end
  end

  # ── 2 ────────────────────────────────────────────────────────────────

  describe "only_checked_is_published" do
    dual "an unchecked, a refused and an unknown version are not published; a passing check publishes",
         %{store: store, c: c, stream: stream} do
      %{rs: rs} = H.build(store)
      id = put!(rs, c, H.package())
      unknown = "recipe-package-v1:sha256:" <> String.duplicate("a", 64)

      assert {:error, :not_checked} = RecipeStore.publish(rs, c, id)
      assert {:error, :not_found} = RecipeStore.publish(rs, c, unknown)

      before = H.rows(store, stream)

      assert {:refused, [%{path: ["permissions", 0], code: :permission_not_granted}]} =
               RecipeStore.check(rs, c, id, H.refusing_facts())

      assert {:error, :invalid_facts} = RecipeStore.check(rs, c, id, %{})
      assert H.rows(store, stream) == before
      assert {:error, :not_checked} = RecipeStore.publish(rs, c, id)
      assert {:ok, [%{checked: false}]} = RecipeStore.versions(rs, c)

      assert {:ok, %{identity: ^id, unit: "token", upper_cost: 42}} =
               RecipeStore.check(rs, c, id, H.facts())

      assert [%{"identity" => ^id, "upper_cost" => 42}] = H.kinds(store, stream, "recipe_checked")
      assert {:ok, [%{checked: true}]} = RecipeStore.versions(rs, c)
      assert {:ok, %{published: ^id, previous: nil}} = RecipeStore.publish(rs, c, id)
      assert {:ok, ^id} = RecipeStore.published(rs, c)
    end

    dual "a recorded pass is not undone by a later refused check", %{store: store, c: c} do
      %{rs: rs} = H.build(store)
      id = checked!(rs, c, H.package())
      assert {:refused, _} = RecipeStore.check(rs, c, id, H.refusing_facts())
      assert {:ok, %{published: ^id}} = RecipeStore.publish(rs, c, id)
    end
  end

  # ── 3 ────────────────────────────────────────────────────────────────

  describe "go_back" do
    dual "publish A, B, A: the pointer and each previous are correct and all stay readable",
         %{store: store, c: c} do
      %{rs: rs} = H.build(store)
      pa = H.package(name: "a")
      pb = H.package(name: "b")
      a = checked!(rs, c, pa)
      b = checked!(rs, c, pb)

      assert {:ok, nil} = RecipeStore.published(rs, c)
      assert {:ok, %{published: ^a, previous: nil}} = RecipeStore.publish(rs, c, a)
      assert {:ok, ^a} = RecipeStore.published(rs, c)
      assert {:ok, %{published: ^b, previous: ^a}} = RecipeStore.publish(rs, c, b)
      assert {:ok, ^b} = RecipeStore.published(rs, c)
      assert {:ok, %{published: ^a, previous: ^b}} = RecipeStore.publish(rs, c, a)
      assert {:ok, ^a} = RecipeStore.published(rs, c)

      assert {:ok, ^pa} = RecipeStore.get(rs, c, a)
      assert {:ok, ^pb} = RecipeStore.get(rs, c, b)
    end

    dual "publishing the published version changes nothing", %{store: store, c: c, stream: stream} do
      %{rs: rs} = H.build(store)
      a = checked!(rs, c, H.package())
      assert {:ok, %{published: ^a, previous: nil}} = RecipeStore.publish(rs, c, a)
      before = H.rows(store, stream)
      assert {:ok, %{published: ^a, previous: ^a}} = RecipeStore.publish(rs, c, a)
      assert H.rows(store, stream) == before
    end
  end

  # ── 4 ────────────────────────────────────────────────────────────────

  describe "two_publishes_one_order" do
    dual "a publish that reads before another publish commits is decided again; the pointer is the later record",
         %{store: store, c: c, stream: stream} do
      hook =
        H.pause_once(self(), fn s, _, recs -> tenant_append?(s, recs, "recipe_published") end)

      %{rs: rs} = H.build(store, log_hook: hook)
      a = checked!(rs, c, H.package(name: "a"))
      b = checked!(rs, c, H.package(name: "b"))

      first = Task.async(fn -> RecipeStore.publish(rs, c, a) end)
      assert_receive {:paused, pid}, 10_000
      assert {:ok, %{published: ^b, previous: nil}} = RecipeStore.publish(rs, c, b)
      send(pid, :go)

      assert {:ok, %{published: ^a, previous: ^b}} = Task.await(first, 30_000)
      assert [%{"identity" => ^b}, %{"identity" => ^a}] = H.kinds(store, stream, "recipe_published")
      assert {:ok, ^a} = RecipeStore.published(rs, c)
    end

    dual "two concurrent publishes are ok or contended, in one order, and the pointer equals the later record",
         %{store: store, c: c, stream: stream} do
      %{rs: rs} = H.build(store)
      a = checked!(rs, c, H.package(name: "a"))
      b = checked!(rs, c, H.package(name: "b"))

      results =
        [a, b]
        |> Enum.map(&Task.async(fn -> RecipeStore.publish(rs, c, &1) end))
        |> Task.await_many(30_000)

      assert Enum.all?(results, &(match?({:ok, _}, &1) or &1 == {:error, :contended}))
      published = H.kinds(store, stream, "recipe_published")
      assert published != []
      assert {:ok, last} = RecipeStore.published(rs, c)
      assert last == List.last(published)["identity"]

      # The result `previous` of each ok follows the order of the records.
      oks = for {:ok, %{published: p, previous: prev}} <- results, do: {p, prev}
      assert length(oks) == length(published)

      assert Enum.sort(Enum.map(oks, &elem(&1, 0))) ==
               Enum.sort(Enum.map(published, & &1["identity"]))
    end

    dual "with a Store that always conflicts the result is :contended after 3 tries",
         %{store: store, c: c} do
      {:ok, state} = Agent.start_link(fn -> %{on: false, appends: 0} end)

      hook = fn s, expected, recs ->
        if H.tenant_stream?(s) and Agent.get(state, & &1.on) and
             Enum.any?(recs, &(&1.kind == "recipe_published")) do
          Agent.update(state, &%{&1 | appends: &1.appends + 1})
          {:reply, {:conflict, %{expected: expected, observed: expected + 1}}}
        else
          :pass
        end
      end

      %{rs: rs} = H.build(store, log_hook: hook)
      a = checked!(rs, c, H.package())
      Agent.update(state, &%{&1 | on: true})

      assert {:error, :contended} = RecipeStore.publish(rs, c, a)
      assert Agent.get(state, & &1.appends) == 3
      assert {:ok, nil} = RecipeStore.published(rs, c)
    end

    dual "an indeterminate append is :indeterminate and is not tried again",
         %{store: store, c: c} do
      {:ok, state} = Agent.start_link(fn -> %{on: false, appends: 0} end)

      hook = fn s, _expected, recs ->
        if H.tenant_stream?(s) and Agent.get(state, & &1.on) and
             Enum.any?(recs, &(&1.kind == "recipe_published")) do
          Agent.update(state, &%{&1 | appends: &1.appends + 1})
          {:reply, {:indeterminate, %{cause: :timeout}}}
        else
          :pass
        end
      end

      %{rs: rs} = H.build(store, log_hook: hook)
      a = checked!(rs, c, H.package())
      Agent.update(state, &%{&1 | on: true})

      assert {:error, :indeterminate} = RecipeStore.publish(rs, c, a)
      assert Agent.get(state, & &1.appends) == 1
    end
  end

  # ── 5 ────────────────────────────────────────────────────────────────

  describe "pinned_is_not_deleted" do
    dual "delete of a pinned version is :pinned; after unpin it succeeds",
         %{store: store, c: c, stream: stream} do
      %{rs: rs, art: art} = H.build(store)
      id = put!(rs, c, H.package())

      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, "run-1")
      before = H.rows(store, stream)
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, "run-1")
      assert H.rows(store, stream) == before

      assert {:error, :pinned} = RecipeStore.delete(rs, c, id)
      assert {:ok, [%{state: :committed}]} = artifact_versions(art, c, id)
      assert {:ok, :unpinned} = RecipeStore.unpin(rs, c, id, "run-1")
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
    end

    dual "delete of the published version is :published; a pin is reported before it",
         %{store: store, c: c} do
      %{rs: rs} = H.build(store)
      id = checked!(rs, c, H.package())
      assert {:ok, _} = RecipeStore.publish(rs, c, id)
      assert {:error, :published} = RecipeStore.delete(rs, c, id)
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, "run-1")
      assert {:error, :pinned} = RecipeStore.delete(rs, c, id)
    end

    dual "two Runs pin one version: it is deletable only after both unpin",
         %{store: store, c: c, stream: stream} do
      %{rs: rs} = H.build(store)
      id = put!(rs, c, H.package())
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, "run-1")
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, "run-2")
      assert {:ok, [%{pins: 2}]} = RecipeStore.versions(rs, c)

      assert {:ok, :unpinned} = RecipeStore.unpin(rs, c, id, "run-1")
      assert {:error, :pinned} = RecipeStore.delete(rs, c, id)

      before = H.rows(store, stream)
      assert {:ok, :unpinned} = RecipeStore.unpin(rs, c, id, "run-1")
      assert {:ok, :unpinned} = RecipeStore.unpin(rs, c, id, "never-pinned")
      assert H.rows(store, stream) == before

      assert {:ok, :unpinned} = RecipeStore.unpin(rs, c, id, "run-2")
      assert {:ok, [%{pins: 0}]} = RecipeStore.versions(rs, c)
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
    end

    dual "get, pin, check and publish of a deleted version are :deleted; its unpin is ok",
         %{store: store, c: c} do
      %{rs: rs} = H.build(store)
      id = checked!(rs, c, H.package())
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)

      assert {:error, :deleted} = RecipeStore.get(rs, c, id)
      assert {:error, :deleted} = RecipeStore.pin(rs, c, id, "run-1")
      assert {:error, :deleted} = RecipeStore.check(rs, c, id, H.facts())
      assert {:error, :deleted} = RecipeStore.publish(rs, c, id)
      assert {:ok, :unpinned} = RecipeStore.unpin(rs, c, id, "run-1")

      assert {:ok, [%{identity: ^id, deleted: true, checked: true, pins: 0}]} =
               RecipeStore.versions(rs, c)
    end

    dual "the refusal order is not_found, deleted, not_checked, pinned, published",
         %{store: store, c: c} do
      %{rs: rs} = H.build(store)
      unchecked = put!(rs, c, H.package(name: "u"))
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, unchecked)
      # deleted before not_checked
      assert {:error, :deleted} = RecipeStore.publish(rs, c, unchecked)
      # pinned before published
      live = checked!(rs, c, H.package(name: "l"))
      assert {:ok, _} = RecipeStore.publish(rs, c, live)
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, live, "run-1")
      assert {:error, :pinned} = RecipeStore.delete(rs, c, live)
      # an unchecked version is deletable
      other = put!(rs, c, H.package(name: "o"))
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, other)
    end
  end

  # ── 6 ────────────────────────────────────────────────────────────────

  describe "pin_and_delete_one_winner" do
    dual "arrival order: the pin commits first, the delete is :pinned",
         %{store: store, c: c} do
      hook = H.pause_once(self(), fn s, _, recs -> tenant_append?(s, recs, "recipe_deleted") end)
      %{rs: rs, art: art} = H.build(store, log_hook: hook)
      id = put!(rs, c, H.package())

      # The delete reads the version unpinned and waits before its append.
      del = Task.async(fn -> RecipeStore.delete(rs, c, id) end)
      assert_receive {:paused, pid}, 10_000
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, "run-1")
      send(pid, :go)

      assert {:error, :pinned} = Task.await(del, 30_000)
      assert {:ok, [%{pins: 1, deleted: false}]} = RecipeStore.versions(rs, c)
      assert {:ok, _} = RecipeStore.get(rs, c, id)
      assert {:ok, [%{state: :committed}]} = artifact_versions(art, c, id)
    end

    dual "arrival order: the delete commits first, the pin is :deleted",
         %{store: store, c: c} do
      hook = H.pause_once(self(), fn s, _, recs -> tenant_append?(s, recs, "recipe_pinned") end)
      %{rs: rs, art: art} = H.build(store, log_hook: hook)
      id = put!(rs, c, H.package())

      pin = Task.async(fn -> RecipeStore.pin(rs, c, id, "run-1") end)
      assert_receive {:paused, pid}, 10_000
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      send(pid, :go)

      assert {:error, :deleted} = Task.await(pin, 30_000)
      assert {:ok, [%{pins: 0, deleted: true}]} = RecipeStore.versions(rs, c)
      assert {:error, :deleted} = RecipeStore.get(rs, c, id)
      assert {:ok, [%{state: :deleted}]} = artifact_versions(art, c, id)
    end

    dual "20 concurrent rounds: exactly one of pin and delete succeeds and the state agrees",
         %{store: store, c: c} do
      %{rs: rs, art: art} = H.build(store)

      outcomes =
        for round <- 1..20 do
          id = put!(rs, c, H.package(name: "round-#{round}"))

          [pin, del] =
            [
              Task.async(fn -> RecipeStore.pin(rs, c, id, "run-1") end),
              Task.async(fn -> RecipeStore.delete(rs, c, id) end)
            ]
            |> Task.await_many(30_000)

          {:ok, versions} = RecipeStore.versions(rs, c)
          entry = Enum.find(versions, &(&1.identity == id))

          case {pin, del} do
            {{:ok, :pinned}, {:error, :pinned}} ->
              assert %{pins: 1, deleted: false} = entry
              assert {:ok, _} = RecipeStore.get(rs, c, id)
              assert {:ok, [%{state: :committed}]} = artifact_versions(art, c, id)
              :pin

            {{:error, :deleted}, {:ok, :deleted}} ->
              assert %{pins: 0, deleted: true} = entry
              assert {:error, :deleted} = RecipeStore.get(rs, c, id)
              assert {:ok, [%{state: :deleted}]} = artifact_versions(art, c, id)
              :delete

            other ->
              flunk("not exactly one winner in round #{round}: #{inspect(other)}")
          end
        end

      assert length(outcomes) == 20
    end
  end

  # ── 7 ────────────────────────────────────────────────────────────────

  describe "delete_mark_before_artifact" do
    dual "a refused artifact append leaves the mark; the version reads :deleted; a second delete completes",
         %{store: store, c: c, stream: stream} do
      {probe, hook} = mark_probe(store, stream)
      %{rs: rs, art: art} = H.build(store, artifact_hook: hook)
      id = put!(rs, c, H.package())
      Agent.update(probe, &%{&1 | armed: true})

      assert {:error, {:delete_incomplete, {:commit_failed, %{rejected: :invalid_revision}}}} =
               RecipeStore.delete(rs, c, id)

      assert [%{"identity" => ^id}] = H.kinds(store, stream, "recipe_deleted")
      assert {:ok, [%{identity: ^id, deleted: true}]} = RecipeStore.versions(rs, c)
      assert {:error, :deleted} = RecipeStore.get(rs, c, id)
      assert {:ok, [%{state: :committed}]} = artifact_versions(art, c, id)

      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      assert {:ok, [%{state: :deleted}]} = artifact_versions(art, c, id)
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      assert length(H.kinds(store, stream, "recipe_deleted")) == 1

      deletes = for {true, marked} <- Agent.get(probe, & &1.seen), do: marked
      assert deletes != [] and Enum.all?(deletes, & &1)
    end

    dual "a recipe artifact with two versions has none committed after one delete",
         %{store: store, c: c, stream: stream} do
      {probe, art_hook} = mark_probe(store, stream)
      log_hook = H.refuse_once(fn s, _, recs -> tenant_append?(s, recs, "recipe_stored") end)
      %{rs: rs, art: art} = H.build(store, artifact_hook: art_hook, log_hook: log_hook)
      pkg = H.package()
      id = pkg["identity"]

      assert {:error, {:log, :invalid_revision}} = RecipeStore.put(rs, c, pkg)
      assert {:ok, ^id} = RecipeStore.put(rs, c, pkg)
      assert {:ok, [%{state: :committed}, %{state: :committed}]} = artifact_versions(art, c, id)

      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      assert {:ok, [%{state: :deleted}, %{state: :deleted}]} = artifact_versions(art, c, id)

      # ELZ-488: Artifact.delete_all/3 moves both versions in one deleting append (the batch
      # bound is 500), and that append sees the mark.
      deletes = for {true, marked} <- Agent.get(probe, & &1.seen), do: marked
      assert length(deletes) == 1 and Enum.all?(deletes, & &1)
    end

    dual "a staging version left by a lost commit no longer stops the delete (#1120)",
         %{store: store, c: c, stream: stream} do
      {probe, hook} = mark_probe(store, stream)
      # A short staging_ttl_ms: a never-committed version is unsettled until it has passed
      # (always so once the staging record precedes the upload, ELZ-491).
      %{rs: rs, art: art} = H.build(store, artifact_hook: hook, staging_ttl_ms: 200)
      pkg = H.package()
      id = pkg["identity"]

      # The package bytes staged and never committed (as a concurrent put whose commit lost its
      # CAS leaves them), then the recipe's own put commits the next version.
      canonical = H.canonical_bytes(pkg)

      assert {:ok, %{version: 1}} =
               Artifact.stage(art, c, H.artifact_id(id), %{
                 bytes: canonical,
                 media_type: "application/json"
               })

      assert {:ok, ^id} = RecipeStore.put(rs, c, pkg)
      assert {:ok, [%{state: :staging}, %{state: :committed}]} = artifact_versions(art, c, id)
      {:ok, recs} = artifact_versions(art, c, id)
      Process.sleep(250)

      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      assert {:ok, [%{state: :deleted}, %{state: :deleted}]} = artifact_versions(art, c, id)

      for rec <- recs,
          do: assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key))

      deletes = for {true, marked} <- Agent.get(probe, & &1.seen), do: marked
      assert deletes != [] and Enum.all?(deletes, & &1)
    end

    dual "a staging version whose upload is unknown is uploads_unsettled until staging_ttl_ms",
         %{store: store, c: c, stream: stream} do
      # An injected artifact clock, so that the settle time passes without waiting.
      clock = Agent.start_link(fn -> 1_800_000_000_000 end) |> elem(1)
      now = fn -> Agent.get(clock, & &1) end
      %{rs: rs, art: art} = H.build(store, clock: now, staging_ttl_ms: 60_000)
      pkg = H.package()
      id = pkg["identity"]
      assert {:ok, ^id} = RecipeStore.put(rs, c, pkg)

      # A staged version whose object PUT the server answers with 500 (an unknown outcome),
      # as an interrupted concurrent put leaves it.
      down = %{art | object_store: H.put_500_object_store!()}

      assert {:ok, %{version: 2, upload: :uncertain}} =
               Artifact.stage(down, c, H.artifact_id(id), %{
                 bytes: H.canonical_bytes(pkg),
                 media_type: "application/json"
               })

      {:ok, recs} = artifact_versions(art, c, id)
      assert [1, 2] = Enum.map(recs, & &1.version)

      assert {:error, {:delete_incomplete, {:uploads_unsettled, [2]}}} =
               RecipeStore.delete(rs, c, id)

      # One millisecond before created_at_unix_ms + staging_ttl_ms it is still unsettled.
      Agent.update(clock, &(&1 + 59_999))

      assert {:error, {:delete_incomplete, {:uploads_unsettled, [2]}}} =
               RecipeStore.delete(rs, c, id)

      Agent.update(clock, &(&1 + 1))
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      assert {:ok, [%{state: :deleted}, %{state: :deleted}]} = artifact_versions(art, c, id)

      for rec <- recs,
          do: assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key))

      assert length(H.kinds(store, stream, "recipe_deleted")) == 1
    end

    dual "the reason order is refused, uploads_unsettled, objects_pending; each delete resumes",
         %{store: store, c: c, stream: stream} do
      clock = Agent.start_link(fn -> 1_800_000_000_000 end) |> elem(1)
      now = fn -> Agent.get(clock, & &1) end
      %{rs: rs, art: art} = H.build(store, clock: now, staging_ttl_ms: 60_000)
      pkg = H.package()
      id = put!(rs, c, pkg)
      aid = H.artifact_id(id)
      {:ok, [v1]} = artifact_versions(art, c, id)

      # Version 2: committed under terms that deny the caller's principal (refused by
      # delete_all/3). Version 3: staged with an unknown upload (unsettled).
      assert {:ok, %{version: 2} = v2} =
               Artifact.put(art, c, aid, %{
                 bytes: H.canonical_bytes(pkg),
                 media_type: "application/json",
                 access: %{tenant: c.tenant, principals: ["worker-2"], scopes: :any},
                 access_expires_at_unix_ms: :never,
                 retain_until_unix_ms: :never
               })

      down = %{art | object_store: H.put_500_object_store!()}

      assert {:ok, %{version: 3, upload: :uncertain} = v3} =
               Artifact.stage(down, c, aid, %{
                 bytes: H.canonical_bytes(pkg),
                 media_type: "application/json"
               })

      # versions/3 of the caller is refused while version 2 denies it; the keys are kept here.
      recs = [v1, v2, v3]

      refusing =
        Map.put(art.object_store, :credentials, fn ->
          {:ok, %{access_key_id: "elzoo-refused", secret_access_key: "elzoo-refused-secret"}}
        end)

      %{rs: rs_refused} =
        H.build(store, clock: now, staging_ttl_ms: 60_000, object_store: refusing)

      # All three hold: refused comes first.
      assert {:error, {:delete_incomplete, {:refused, %{2 => :access_denied}}}} =
               RecipeStore.delete(rs_refused, c, id)

      # The principal that the terms name deletes version 2: unsettled comes before pending.
      c2 = H.caller(c.tenant, principal: "worker-2")

      assert {:error, {:delete_incomplete, {:uploads_unsettled, [3]}}} =
               RecipeStore.delete(rs_refused, c2, id)

      # After staging_ttl_ms only the refused object deletes are left.
      Agent.update(clock, &(&1 + 60_000))

      assert {:error, {:delete_incomplete, {:objects_pending, [1, 2, 3]}}} =
               RecipeStore.delete(rs_refused, c, id)

      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      assert {:ok, versions} = artifact_versions(art, c2, id)
      assert [1, 2, 3] = Enum.map(versions, & &1.version)
      assert Enum.all?(versions, &(&1.state == :deleted)), inspect(versions)

      for rec <- recs,
          do: assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key))

      assert length(H.kinds(store, stream, "recipe_deleted")) == 1
    end

    dual "a refused object delete is objects_pending until a second delete removes the bytes",
         %{store: store, c: c, stream: stream} do
      %{rs: rs, art: art} = H.build(store)
      id = put!(rs, c, H.package())
      {:ok, [rec]} = artifact_versions(art, c, id)

      # The same handle with credentials the test server refuses: every object call is refused.
      refusing =
        Map.put(art.object_store, :credentials, fn ->
          {:ok, %{access_key_id: "elzoo-refused", secret_access_key: "elzoo-refused-secret"}}
        end)

      %{rs: rs_refused} = H.build(store, object_store: refusing)

      assert {:error, {:delete_incomplete, {:objects_pending, [1]}}} =
               RecipeStore.delete(rs_refused, c, id)

      assert {:ok, [%{state: :deleted}]} = artifact_versions(art, c, id)
      assert {:error, :deleted} = RecipeStore.get(rs, c, id)
      assert %{status: :found} = Elzoo.ObjectStore.head(art.object_store, rec.object_key)

      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key)
      assert length(H.kinds(store, stream, "recipe_deleted")) == 1
    end

    dual "a put that sees a mark after its artifact write leaves no version that is not deleted",
         %{store: store, c: c, stream: stream} do
      pkg = H.package()
      id = pkg["identity"]
      clock = Agent.start_link(fn -> 1_800_000_000_000 end) |> elem(1)
      now = fn -> Agent.get(clock, & &1) end
      %{rs: rs0, art: art} = H.build(store, clock: now, staging_ttl_ms: 60_000)
      flag = make_ref()

      # Before this put's first artifact append, another caller stores the package and deletes
      # it: the mark appears while this put writes its artifact version. Then the package bytes
      # are staged and never committed (a lost commit) and staging_ttl_ms passes, so this put's
      # own delete meets a staging version that the other delete never saw.
      hook = fn s, _, _records ->
        if H.artifact_stream?(s) and Process.get(flag) == nil do
          Process.put(flag, true)
          assert {:ok, ^id} = RecipeStore.put(rs0, c, pkg)
          assert {:ok, :deleted} = RecipeStore.delete(rs0, c, id)

          assert {:ok, %{version: 2}} =
                   Artifact.stage(art, c, H.artifact_id(id), %{
                     bytes: H.canonical_bytes(pkg),
                     media_type: "application/json"
                   })

          Agent.update(clock, &(&1 + 60_000))
        end

        :pass
      end

      %{rs: rs} = H.build(store, artifact_hook: hook, clock: now, staging_ttl_ms: 60_000)
      assert {:error, :deleted} = RecipeStore.put(rs, c, pkg)

      {:ok, versions} = artifact_versions(art, c, id)
      assert [1, 2, 3] = Enum.map(versions, & &1.version)
      assert Enum.all?(versions, &(&1.state == :deleted)), inspect(versions)

      for rec <- versions,
          do: assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key))

      assert length(H.kinds(store, stream, "recipe_deleted")) == 1
    end

    # ELZ-488 amendment: the put that races a delete reports its own erase.

    dual "a put whose erase after a racing delete is refused is objects_pending; delete finishes it",
         %{store: store, c: c, stream: stream} do
      pkg = H.package()
      id = pkg["identity"]
      %{rs: rs0, art: art} = H.build(store)
      {:ok, refused} = Agent.start_link(fn -> false end)
      good = art.object_store.credentials

      switching =
        Map.put(art.object_store, :credentials, fn ->
          if Agent.get(refused, & &1),
            do: {:ok, %{access_key_id: "elzoo-refused", secret_access_key: "elzoo-refused-secret"}},
            else: good.()
        end)

      flag = make_ref()

      # Before A's first artifact append, B stores the package and deletes it (complete). At A's
      # commit append (its bytes are uploaded) the object calls start to be refused.
      hook = fn s, _, records ->
        cond do
          not H.artifact_stream?(s) ->
            :ok

          Process.get(flag) == nil ->
            Process.put(flag, true)
            assert {:ok, ^id} = RecipeStore.put(rs0, c, pkg)
            assert {:ok, :deleted} = RecipeStore.delete(rs0, c, id)

          Enum.any?(records, &(&1.kind == "artifact_committed")) ->
            Agent.update(refused, fn _ -> true end)

          true ->
            :ok
        end

        :pass
      end

      %{rs: rs} = H.build(store, artifact_hook: hook, object_store: switching)

      assert {:error, {:delete_incomplete, {:objects_pending, [1, 2]}}} =
               RecipeStore.put(rs, c, pkg)

      {:ok, [v1, v2]} = artifact_versions(art, c, id)
      assert %{version: 2, state: :deleted} = v2
      assert %{status: :found} = Elzoo.ObjectStore.head(art.object_store, v2.object_key)

      Agent.update(refused, fn _ -> false end)
      assert {:ok, :deleted} = RecipeStore.delete(rs0, c, id)

      for rec <- [v1, v2],
          do: assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key))

      assert length(H.kinds(store, stream, "recipe_deleted")) == 1
    end

    dual "a put whose upload is unknown after a racing delete is uploads_unsettled, not an artifact error",
         %{store: store, c: c, stream: stream} do
      pkg = H.package()
      id = pkg["identity"]
      clock = Agent.start_link(fn -> 1_800_000_000_000 end) |> elem(1)
      now = fn -> Agent.get(clock, & &1) end
      %{rs: rs0, art: art} = H.build(store, clock: now, staging_ttl_ms: 60_000)
      flag = make_ref()

      hook = fn s, _, _records ->
        if H.artifact_stream?(s) and Process.get(flag) == nil do
          Process.put(flag, true)
          assert {:ok, ^id} = RecipeStore.put(rs0, c, pkg)
          assert {:ok, :deleted} = RecipeStore.delete(rs0, c, id)
        end

        :pass
      end

      # A's object calls go to a server that answers 500: its upload outcome is unknown.
      %{rs: rs} =
        H.build(store,
          artifact_hook: hook,
          object_store: H.put_500_object_store!(),
          clock: now,
          staging_ttl_ms: 60_000
        )

      assert {:error, {:delete_incomplete, {:uploads_unsettled, [2]}}} =
               RecipeStore.put(rs, c, pkg)

      Agent.update(clock, &(&1 + 60_000))
      assert {:ok, :deleted} = RecipeStore.delete(rs0, c, id)
      {:ok, versions} = artifact_versions(art, c, id)
      assert [1, 2] = Enum.map(versions, & &1.version)
      assert Enum.all?(versions, &(&1.state == :deleted)), inspect(versions)

      for rec <- versions,
          do: assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key))

      assert length(H.kinds(store, stream, "recipe_deleted")) == 1
    end

    dual "a put stopped after its artifact write is erased by the next put or delete",
         %{store: store, c: c, stream: stream} do
      clock = Agent.start_link(fn -> 1_800_000_000_000 end) |> elem(1)
      now = fn -> Agent.get(clock, & &1) end
      %{rs: rs, art: art} = H.build(store, clock: now, staging_ttl_ms: 60_000)

      refusing =
        Map.put(art.object_store, :credentials, fn ->
          {:ok, %{access_key_id: "elzoo-refused", secret_access_key: "elzoo-refused-secret"}}
        end)

      %{rs: rs_refused} =
        H.build(store, clock: now, staging_ttl_ms: 60_000, object_store: refusing)

      input = fn pkg ->
        %{
          bytes: H.canonical_bytes(pkg),
          media_type: "application/json",
          access_expires_at_unix_ms: :never,
          retain_until_unix_ms: :never
        }
      end

      # B stores and deletes the package; then A's write lands and A stops before its stream
      # read: a committed version (or, stopped before its commit, a staging one) is left.
      leftover = fn how, n ->
        pkg = H.package(version: "#{n}")
        id = put!(rs, c, pkg)
        assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)

        case how do
          :committed ->
            assert {:ok, %{version: 2}} = Artifact.put(art, c, H.artifact_id(id), input.(pkg))

          :staging ->
            assert {:ok, %{version: 2}} =
                     Artifact.stage(
                       art,
                       c,
                       H.artifact_id(id),
                       Map.take(input.(pkg), [:bytes, :media_type])
                     )
        end

        Agent.update(clock, &(&1 + 60_000))
        {:ok, [_, v2] = recs} = artifact_versions(art, c, id)
        assert v2.state == how
        assert %{status: :found} = Elzoo.ObjectStore.head(art.object_store, v2.object_key)
        {pkg, id, recs}
      end

      all_gone = fn id, recs ->
        {:ok, versions} = artifact_versions(art, c, id)
        assert Enum.all?(versions, &(&1.state == :deleted)), inspect(versions)

        for rec <- recs,
            do:
              assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key))
      end

      for {how, n} <- [committed: 1, staging: 2] do
        {pkg, id, recs} = leftover.(how, n)
        assert {:error, :deleted} = RecipeStore.put(rs, c, pkg)
        all_gone.(id, recs)
      end

      # With object deletes refused the put reports the erase; a later delete finishes it.
      {pkg, id, recs} = leftover.(:committed, 3)

      assert {:error, {:delete_incomplete, {:objects_pending, [1, 2]}}} =
               RecipeStore.put(rs_refused, c, pkg)

      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      all_gone.(id, recs)

      # delete/3 alone erases the same leftover, committed or staging.
      for {how, n} <- [committed: 4, staging: 5] do
        {_pkg, id, recs} = leftover.(how, n)
        assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
        all_gone.(id, recs)
      end

      # One mark for each of the five identities.
      assert length(H.kinds(store, stream, "recipe_deleted")) == 5
    end

    dual "an unknown object delete is objects_pending until a second delete removes the bytes",
         %{store: store, c: c, stream: stream} do
      %{rs: rs, art: art} = H.build(store)
      id = put!(rs, c, H.package())
      {:ok, [rec]} = artifact_versions(art, c, id)

      # Every object call through this handle gets HTTP 500: the delete outcome is :unknown.
      %{rs: rs_unknown} = H.build(store, object_store: H.put_500_object_store!())

      assert {:error, {:delete_incomplete, {:objects_pending, [1]}}} =
               RecipeStore.delete(rs_unknown, c, id)

      assert {:ok, [%{state: :deleted}]} = artifact_versions(art, c, id)
      assert %{status: :found} = Elzoo.ObjectStore.head(art.object_store, rec.object_key)

      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key)
      assert length(H.kinds(store, stream, "recipe_deleted")) == 1
    end

    dual "a failed artifact write whose stream read then fails stays an artifact error",
         %{store: store, c: c, stream: stream} do
      pkg = H.package()
      id = pkg["identity"]
      clock = Agent.start_link(fn -> 1_800_000_000_000 end) |> elem(1)
      now = fn -> Agent.get(clock, & &1) end
      %{rs: rs0, art: art} = H.build(store, clock: now, staging_ttl_ms: 60_000)
      flag = make_ref()

      # During A's write B stores and deletes the package, then the tenant stream gets a record
      # that does not decode: A's read after its failed write is refused as {:log, _}.
      hook = fn s, _, _records ->
        if H.artifact_stream?(s) and Process.get(flag) == nil do
          Process.put(flag, true)
          assert {:ok, ^id} = RecipeStore.put(rs0, c, pkg)
          assert {:ok, :deleted} = RecipeStore.delete(rs0, c, id)
          :ok = H.append!(store, stream, "recipe_stored", ["not json"])
          assert {:error, {:log, _}} = RecipeStore.versions(rs0, c)
        end

        :pass
      end

      %{rs: rs} =
        H.build(store,
          artifact_hook: hook,
          object_store: H.put_500_object_store!(),
          clock: now,
          staging_ttl_ms: 60_000
        )

      assert {:error, {:artifact, {:object_store_unknown, _}}} = RecipeStore.put(rs, c, pkg)

      # No erase ran: A's version stays staging.
      assert {:ok, [%{version: 1, state: :deleted}, %{version: 2, state: :staging}]} =
               artifact_versions(art, c, id)
    end

    dual "a pinned or published version has no artifact record deleted and no mark",
         %{store: store, c: c, stream: stream} do
      {probe, hook} = mark_probe(store, stream)
      %{rs: rs, art: art} = H.build(store, artifact_hook: hook)
      id = checked!(rs, c, H.package())
      assert {:ok, _} = RecipeStore.publish(rs, c, id)
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, "run-1")
      assert {:error, :pinned} = RecipeStore.delete(rs, c, id)
      assert {:ok, :unpinned} = RecipeStore.unpin(rs, c, id, "run-1")
      assert {:error, :published} = RecipeStore.delete(rs, c, id)

      assert [] = H.kinds(store, stream, "recipe_deleted")
      assert [] = for({true, _} = seen <- Agent.get(probe, & &1.seen), do: seen)
      assert {:ok, [%{state: :committed}]} = artifact_versions(art, c, id)
    end
  end

  # ── 8 ────────────────────────────────────────────────────────────────

  describe "sweep_deleted" do
    setup _ do
      {:ok, clock} = Agent.start_link(fn -> 1_800_000_000_000 end)
      %{clock: clock, now: fn -> Agent.get(clock, & &1) end, ttl: 100}
    end

    defp sweep_handles(store, %{now: now, ttl: ttl}, opts \\ []) do
      H.build(store, [clock: now, staging_ttl_ms: ttl] ++ opts)
    end

    defp advance(%{clock: clock, ttl: ttl}), do: Agent.update(clock, &(&1 + ttl))

    defp mark!(rs, c, pkg, ctx, before_ttl? \\ false) do
      id = put!(rs, c, pkg)
      unless before_ttl?, do: advance(ctx)
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      id
    end

    defp leftover!(art, c, pkg, how) do
      input = %{bytes: H.canonical_bytes(pkg), media_type: "application/json"}
      id = H.artifact_id(pkg["identity"])

      result =
        case how do
          :committed -> Artifact.put(art, c, id, input)
          :staging -> Artifact.stage(art, c, id, input)
        end

      assert {:ok, %{version: 2} = rec} = result
      assert %{status: :found} = Elzoo.ObjectStore.head(art.object_store, rec.object_key)
      rec
    end

    defp assert_erased(art, c, id) do
      assert {:ok, [_ | _] = records} = artifact_versions(art, c, id)
      assert Enum.all?(records, &(&1.state == :deleted))

      for rec <- records,
          do: assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, rec.object_key))

      records
    end

    dual "a stopped committed put is swept; repeated cycle appends no tenant rows and changes no state",
         %{store: store, c: c, stream: stream} = ctx do
      %{rs: rs, art: art} = sweep_handles(store, ctx)
      pkg = H.package()
      id = mark!(rs, c, pkg, ctx)
      leftover!(art, c, pkg, :committed)
      assert {:ok, [%{state: :deleted}, %{state: :committed}]} = artifact_versions(art, c, id)
      before = H.rows(store, stream)
      advance(ctx)
      other = H.caller(H.tenant())
      assert {:ok, %{results: %{}, next: nil}} = RecipeStore.sweep_deleted(rs, other, [])
      assert {:ok, [%{state: :deleted}, %{state: :committed}]} = artifact_versions(art, c, id)
      assert {:ok, %{results: %{^id => :deleted}, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])
      assert 2 == length(assert_erased(art, c, id))
      assert H.rows(store, stream) == before
      {:ok, versions} = artifact_versions(art, c, id)
      advance(ctx)
      assert {:ok, %{results: %{^id => :deleted}, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])

      assert Enum.map(assert_erased(art, c, id), &{&1.version, &1.state}) ==
               Enum.map(versions, &{&1.version, &1.state})

      assert H.rows(store, stream) == before
    end

    dual "R11-7: failed stray object delete returns {:delete_incomplete, {:unrecorded_pending, 1}}, not :deleted",
         %{store: store, c: c} = ctx do
      %{rs: rs, art: art} = sweep_handles(store, ctx)
      pkg = H.package()
      id = mark!(rs, c, pkg, ctx)
      {:ok, [%{version: 1, object_key: v1_key, state: :deleted}]} = artifact_versions(art, c, id)
      assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, v1_key)

      # Recreate the confirmed-deleted object key in the object store so Artifact.sweep_unrecorded
      # returns it under :stray rather than :deleted, and fail DELETE with 500 (:unknown).
      assert %{status: :committed} = Elzoo.ObjectStore.put(art.object_store, v1_key, "stray-bytes")
      advance(ctx)

      stray_unknown =
        H.object_store_reply!(fn head ->
          case String.split(head, " ", parts: 2) do
            ["GET", _] ->
              xml = """
              <ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>#{v1_key}</Key><Size>11</Size></Contents></ListBucketResult>
              """

              sweep_response("200 OK", xml)

            ["DELETE", _] ->
              sweep_response(
                "500 Internal Server Error",
                "<Error><Code>InternalError</Code></Error>"
              )
          end
        end)

      %{rs: rs_unknown} = sweep_handles(store, ctx, object_store: stray_unknown)

      assert {:ok, %{results: %{^id => {:delete_incomplete, {:unrecorded_pending, 1}}}, next: nil}} =
               RecipeStore.sweep_deleted(rs_unknown, c, [])

      assert {:ok, %{results: %{^id => :deleted}, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])
      assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, v1_key)
    end

    dual "a stopped staging put stays unsettled until its TTL then is swept",
         %{store: store, c: c} = ctx do
      %{rs: rs, art: art} = sweep_handles(store, ctx)
      pkg = H.package()
      id = mark!(rs, c, pkg, ctx)
      leftover!(art, c, pkg, :staging)
      assert {:ok, [%{state: :deleted}, %{state: :staging}]} = artifact_versions(art, c, id)

      assert {:ok, %{results: %{^id => {:delete_incomplete, {:uploads_unsettled, [2]}}}, next: nil}} =
               RecipeStore.sweep_deleted(rs, c, [])

      advance(ctx)
      assert {:ok, %{results: %{^id => :deleted}, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])
      assert 2 == length(assert_erased(art, c, id))
    end

    dual "refused erase reports each pending identity and the next cycle finishes both",
         %{store: store, c: c} = ctx do
      %{rs: rs, art: art} = sweep_handles(store, ctx)
      pkg = H.package()
      id = mark!(rs, c, pkg, ctx, true)
      leftover!(art, c, pkg, :committed)
      id2 = mark!(rs, c, H.package(name: "second"), ctx, true)

      refuser =
        Map.put(art.object_store, :credentials, fn ->
          {:ok, %{access_key_id: "elzoo-refused", secret_access_key: "elzoo-refused-secret"}}
        end)

      %{rs: refused} = sweep_handles(store, ctx, object_store: refuser)
      advance(ctx)

      assert {:ok, %{results: results, next: nil}} = RecipeStore.sweep_deleted(refused, c, [])

      assert results == %{
               id => {:delete_incomplete, {:objects_pending, [1, 2]}},
               id2 => {:delete_incomplete, {:objects_pending, [1]}}
             }

      assert {:ok, %{results: results, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])
      assert results == %{id => :deleted, id2 => :deleted}
      assert 2 == length(assert_erased(art, c, id))
      assert 1 == length(assert_erased(art, c, id2))
    end

    dual "pages bound identities, resume from arbitrary valid cursors, and never erase live or pinned versions",
         %{store: store, c: c} = ctx do
      %{rs: rs, art: art} = sweep_handles(store, ctx)
      ids = for n <- 1..5, do: mark!(rs, c, H.package(version: "#{n}"), ctx)
      [a, b, d, e, f] = Enum.sort(ids)
      # Leave leftover versions so the pages must actually erase them.
      for n <- 1..5, do: leftover!(art, c, H.package(version: "#{n}"), :committed)
      live = put!(rs, c, H.package(name: "live"))
      pinned = put!(rs, c, H.package(name: "pinned"))
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, pinned, "run-1")
      advance(ctx)

      # Inspect the effects immediately after each page, not only at the
      # end: the implementation must not erase later-page versions early.
      check_page = fn seen ->
        for id <- [live, pinned] do
          assert {:ok, [%{state: :committed}]} = artifact_versions(art, c, id)
          assert {:ok, %{"identity" => ^id}} = RecipeStore.get(rs, c, id)
        end

        for id <- ids do
          if id in seen do
            assert 2 == length(assert_erased(art, c, id))
          else
            assert {:ok, [%{state: :deleted}, %{state: :committed} = leftover]} =
                     artifact_versions(art, c, id)

            assert %{status: :found} = Elzoo.ObjectStore.head(art.object_store, leftover.object_key)
          end
        end
      end

      assert {:ok, p1} = RecipeStore.sweep_deleted(rs, c, limit: 2)
      seen = Map.keys(p1.results)
      check_page.(seen)

      assert {:ok, p2} = RecipeStore.sweep_deleted(rs, c, limit: 2, after: p1.next)
      seen = seen ++ Map.keys(p2.results)
      check_page.(seen)

      assert {:ok, p3} = RecipeStore.sweep_deleted(rs, c, limit: 2, after: p2.next)
      check_page.(seen ++ Map.keys(p3.results))

      assert p1 == %{results: %{a => :deleted, b => :deleted}, next: b}
      assert p2 == %{results: %{d => :deleted, e => :deleted}, next: e}
      assert p3 == %{results: %{f => :deleted}, next: nil}
      for id <- ids, do: assert(2 == length(assert_erased(art, c, id)))

      never = H.package(name: "never stored")["identity"]

      for cursor <- [live, never] do
        expected = Map.new(Enum.filter(ids, &(&1 > cursor)), &{&1, :deleted})

        assert {:ok, %{results: ^expected, next: nil}} =
                 RecipeStore.sweep_deleted(rs, c, after: cursor)
      end

      for opts <- [
            [limit: 0],
            [limit: 101],
            [limit: "2"],
            [after: "bad"],
            [extra: true],
            nil,
            [limit: 1, limit: 2]
          ] do
        assert {:error, {:invalid, :opts}} = RecipeStore.sweep_deleted(rs, c, opts)
      end

      assert {:error, {:invalid, :caller}} = RecipeStore.sweep_deleted(rs, %{}, [])
      assert {:error, {:invalid, :store}} = RecipeStore.sweep_deleted(nil, c, [])
    end

    dual "one live generation read per sweep; default limit and both accepted endpoints",
         %{store: store, c: c, stream: stream} = ctx do
      ids = for n <- 1..21, do: H.package(version: "bound-#{n}")["identity"]
      sorted = Enum.sort(ids)
      payloads = Enum.map(ids, &Jason.encode!(%{"v" => 1, "identity" => &1}))
      :ok = H.append!(store, stream, "recipe_stored", payloads)
      :ok = H.append!(store, stream, "recipe_deleted", payloads)
      parent = self()

      hook = fn stream, from, limit ->
        send(parent, {:sweep_tenant_read, stream, from, limit})
      end

      %{rs: rs} = sweep_handles(store, ctx, read_hook: hook)
      advance(ctx)

      for {opts, limit} <- [{[limit: 1], 1}, {[], 20}, {[limit: 100], 100}] do
        {page, rest} = Enum.split(sorted, limit)
        expected = Map.new(page, &{&1, :deleted})
        next = if rest == [], do: nil, else: List.last(page)
        assert {:ok, %{results: ^expected, next: ^next}} = RecipeStore.sweep_deleted(rs, c, opts)

        # All 42 records fit in one range read, excluding head probes.
        assert_received {:sweep_tenant_read, ^stream, 1, 42}
        refute_received {:sweep_tenant_read, _, _, _}
      end
    end

    dual "a deterministic racing mark is left for the next cycle; live and marked puts keep their rules",
         %{store: store, c: c} = ctx do
      %{rs: rs, art: art} = sweep_handles(store, ctx)
      pkg = H.package()
      id = mark!(rs, c, pkg, ctx)
      leftover!(art, c, pkg, :committed)
      advance(ctx)

      hook =
        H.pause_once(self(), fn stream, _expected, records ->
          H.artifact_stream?(stream) and Enum.any?(records, &(&1.kind == "artifact_deleted"))
        end)

      %{rs: paused} = sweep_handles(store, ctx, artifact_hook: hook)
      sweep = Task.async(fn -> RecipeStore.sweep_deleted(paused, c, []) end)
      assert_receive {:paused, pid}, 30_000

      z = mark!(rs, c, H.package(name: "Z"), ctx)
      live = put!(rs, c, H.package(name: "live"))
      # This put resumes the erase, which may overtake the paused sweep's CAS.
      assert {:error, :deleted} = RecipeStore.put(rs, c, pkg)
      assert {:ok, [%{version: 1}, %{version: 2}]} = artifact_versions(art, c, id)
      advance(ctx)
      send(pid, :go)

      assert {:ok, %{results: %{^id => :deleted} = results, next: nil}} = Task.await(sweep, 60_000)
      refute Map.has_key?(results, z)
      assert {:ok, [%{state: :committed}]} = artifact_versions(art, c, live)
      assert {:ok, %{results: results, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])
      assert results == %{id => :deleted, z => :deleted}
      assert 2 == length(assert_erased(art, c, id))
      assert 1 == length(assert_erased(art, c, z))
    end

    defp unrecorded_mark!(store, stream, art, c) do
      id = H.package()["identity"]
      payload = Jason.encode!(%{"v" => 1, "identity" => id})
      :ok = H.append!(store, stream, "recipe_stored", [payload])
      :ok = H.append!(store, stream, "recipe_deleted", [payload])
      key = "artifacts/#{c.tenant}/#{H.artifact_id(id)}/no-record"
      assert %{status: :committed} = Elzoo.ObjectStore.put(art.object_store, key, "v")
      assert {:error, :not_found} = Artifact.delete_all(art, c, H.artifact_id(id))
      {id, key}
    end

    dual "no recorded artifact still sweeps unrecorded keys; malformed tenant log refuses the read",
         %{store: store, c: c, stream: stream} = ctx do
      %{rs: rs, art: art} = sweep_handles(store, ctx)
      {id, key} = unrecorded_mark!(store, stream, art, c)
      advance(ctx)
      assert {:ok, %{results: %{^id => :deleted}, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])
      assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, key)
      :ok = H.append!(store, stream, "recipe_stored", ["not json"])
      assert {:error, {:log, :malformed}} = RecipeStore.sweep_deleted(rs, c, [])
    end

    dual "no recorded artifact with refused listing is incomplete",
         %{store: store, c: c, stream: stream} = ctx do
      %{rs: rs, art: art} = sweep_handles(store, ctx)
      {id, key} = unrecorded_mark!(store, stream, art, c)
      advance(ctx)

      refused =
        H.object_store_reply!(fn head ->
          case String.split(head, " ", parts: 2) do
            ["GET", _] ->
              sweep_response("403 Forbidden", "<Error><Code>AccessDenied</Code></Error>")

            ["DELETE", _] ->
              sweep_response("204 No Content")
          end
        end)

      %{rs: rs_refused} = sweep_handles(store, ctx, object_store: refused)

      assert {:ok,
              %{
                results: %{^id => {:delete_incomplete, {:object_store_refused, :denied}}},
                next: nil
              }} =
               RecipeStore.sweep_deleted(rs_refused, c, [])

      assert %{status: :found} = Elzoo.ObjectStore.head(art.object_store, key)
      assert {:ok, %{results: %{^id => :deleted}, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])
      assert %{status: :absent} = Elzoo.ObjectStore.head(art.object_store, key)
    end

    dual "unrecorded keys are swept over multiple pages; refused listing is incomplete",
         %{store: store, c: c} = ctx do
      %{rs: rs, art: art} = sweep_handles(store, ctx)
      id = mark!(rs, c, H.package(), ctx)
      prefix = "artifacts/#{c.tenant}/#{H.artifact_id(id)}/"
      keys = for n <- 1..101, do: prefix <> "orphan-" <> String.pad_leading("#{n}", 3, "0")

      for key <- keys,
          do: assert(%{status: :committed} = Elzoo.ObjectStore.put(art.object_store, key, "v"))

      advance(ctx)
      assert {:ok, %{results: %{^id => :deleted}, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])

      for key <- keys,
          do: assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, key))

      for {status, reason} <- [
            {"403 Forbidden", {:object_store_refused, :denied}},
            {"500 Internal Server Error", {:object_store_unknown, :server_error}}
          ] do
        list_failure =
          H.object_store_reply!(fn head ->
            case String.split(head, " ", parts: 2) do
              ["DELETE", _] -> sweep_response("204 No Content")
              ["GET", _] -> sweep_response(status, "<Error><Code>AccessDenied</Code></Error>")
            end
          end)

        %{rs: failed} = sweep_handles(store, ctx, object_store: list_failure)

        assert {:ok, %{results: %{^id => {:delete_incomplete, ^reason}}, next: nil}} =
                 RecipeStore.sweep_deleted(failed, c, [])
      end
    end

    dual "unrecorded sweep respects a configured object-store page cap below 100",
         %{store: store, c: c} = ctx do
      object_store = %{H.object_store!() | max_page_size: 2, default_page_size: 1}
      %{rs: rs, art: art} = sweep_handles(store, ctx, object_store: object_store)
      id = mark!(rs, c, H.package(), ctx)
      prefix = "artifacts/#{c.tenant}/#{H.artifact_id(id)}/"
      keys = for n <- 1..5, do: prefix <> "orphan-#{n}"

      for key <- keys,
          do: assert(%{status: :committed} = Elzoo.ObjectStore.put(art.object_store, key, "v"))

      # A real listing confirms that the bound admits only two keys per page.
      assert %{status: :listed, keys: [_, _], truncated: true} =
               Elzoo.ObjectStore.list(art.object_store, prefix, page_size: 2)

      advance(ctx)
      assert {:ok, %{results: %{^id => :deleted}, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])

      for key <- keys,
          do: assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, key))
    end

    defp sweep_response(status, body \\ "") do
      "HTTP/1.1 #{status}\r\ncontent-type: application/xml\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}"
    end

    dual "unrecorded delete failures count across pages and a later successful cycle retries",
         %{store: store, c: c} = ctx do
      %{rs: rs, art: art} = sweep_handles(store, ctx)
      id = mark!(rs, c, H.package(), ctx)
      prefix = "artifacts/#{c.tenant}/#{H.artifact_id(id)}/"
      keys = for n <- 1..3, do: prefix <> "pending-#{n}"

      for key <- keys,
          do: assert(%{status: :committed} = Elzoo.ObjectStore.put(art.object_store, key, "v"))

      advance(ctx)
      parent = self()
      [a, b, d] = keys

      peer =
        H.object_store_reply!(fn head ->
          [method, target | _] = String.split(head, " ", parts: 3)
          send(parent, {:sweep_request, method, target})

          case method do
            "GET" ->
              # A provider may give a short truncated page. Count the failure
              # from that page as well as failures on its continuation.
              body =
                if String.contains?(target, "continuation-token=second") do
                  "<ListBucketResult><IsTruncated>false</IsTruncated>" <>
                    "<Contents><Key>#{b}</Key></Contents><Contents><Key>#{d}</Key></Contents></ListBucketResult>"
                else
                  "<ListBucketResult><IsTruncated>true</IsTruncated>" <>
                    "<NextContinuationToken>second</NextContinuationToken><Contents><Key>#{a}</Key></Contents></ListBucketResult>"
                end

              sweep_response("200 OK", body)

            "DELETE" ->
              path = URI.decode(target)

              cond do
                String.ends_with?(path, "pending-1") ->
                  sweep_response("403 Forbidden", "<Error><Code>AccessDenied</Code></Error>")

                String.ends_with?(path, "pending-2") ->
                  sweep_response("500 Internal Server Error")

                true ->
                  sweep_response("204 No Content")
              end
          end
        end)

      %{rs: faulted} = sweep_handles(store, ctx, object_store: peer)

      assert {:ok, %{results: %{^id => {:delete_incomplete, {:unrecorded_pending, 2}}}, next: nil}} =
               RecipeStore.sweep_deleted(faulted, c, [])

      assert_received {:sweep_request, "GET", first}
      assert first =~ "max-keys=100"
      assert_received {:sweep_request, "GET", second}
      assert second =~ "continuation-token=second"

      assert {:ok, %{results: %{^id => :deleted}, next: nil}} = RecipeStore.sweep_deleted(rs, c, [])

      for key <- keys,
          do: assert(%{status: :absent} = Elzoo.ObjectStore.head(art.object_store, key))
    end
  end

  describe "reap_keeps_recipes" do
    dual "Artifact.reap with the clock far in the future removes no version",
         %{store: store, c: c} do
      log_hook = H.refuse_once(fn s, _, recs -> tenant_append?(s, recs, "recipe_stored") end)
      %{rs: rs, art: art} = H.build(store, log_hook: log_hook)
      pkg = H.package()
      id = pkg["identity"]
      assert {:error, {:log, _}} = RecipeStore.put(rs, c, pkg)
      assert {:ok, ^id} = RecipeStore.put(rs, c, pkg)

      far = %{art | clock: fn -> 4_000_000_000_000 end}
      assert {:ok, %{reaped: []}} = Artifact.reap(far, c, H.artifact_id(id))
      assert {:ok, [%{state: :committed}, %{state: :committed}]} = artifact_versions(art, c, id)
      assert {:ok, ^pkg} = RecipeStore.get(rs, c, id)
    end
  end

  # ── 9 ────────────────────────────────────────────────────────────────

  describe "tenant_isolation" do
    dual "another tenant sees none of a tenant's versions and changes nothing",
         %{store: store, c: c, stream: stream} do
      %{rs: rs} = H.build(store)
      other = H.caller(H.tenant(), principal: "someone-else")

      # tenant A: stored, checked, pinned, published and deleted versions
      stored = put!(rs, c, H.package(name: "stored"))
      checked = checked!(rs, c, H.package(name: "checked"))
      pinned = put!(rs, c, H.package(name: "pinned"))
      published = checked!(rs, c, H.package(name: "published"))
      deleted = put!(rs, c, H.package(name: "deleted"))
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, pinned, "run-1")
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, pinned, "run-2")
      assert {:ok, %{previous: nil}} = RecipeStore.publish(rs, c, published)
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, deleted)

      before = H.rows(store, stream)

      for id <- [stored, checked, pinned, published, deleted] do
        assert {:error, :not_found} = RecipeStore.get(rs, other, id)
        assert {:error, :not_found} = RecipeStore.check(rs, other, id, H.facts())
        assert {:error, :not_found} = RecipeStore.publish(rs, other, id)
        assert {:error, :not_found} = RecipeStore.pin(rs, other, id, "run-1")
        assert {:error, :not_found} = RecipeStore.delete(rs, other, id)
        assert {:ok, :unpinned} = RecipeStore.unpin(rs, other, id, "run-1")
      end

      assert {:ok, []} = RecipeStore.versions(rs, other)
      assert {:ok, nil} = RecipeStore.published(rs, other)
      assert [] = H.rows(store, H.stream(other.tenant))

      assert H.rows(store, stream) == before
      assert {:ok, ^published} = RecipeStore.published(rs, c)

      assert {:ok,
              [
                %{identity: ^stored, checked: false, pins: 0, published: false, deleted: false},
                %{identity: ^checked, checked: true, pins: 0, published: false, deleted: false},
                %{identity: ^pinned, checked: false, pins: 2, published: false, deleted: false},
                %{identity: ^published, checked: true, pins: 0, published: true, deleted: false},
                %{identity: ^deleted, checked: false, pins: 0, published: false, deleted: true}
              ]} = RecipeStore.versions(rs, c)
    end

    dual "two tenants may store the same package", %{store: store, c: c} do
      %{rs: rs} = H.build(store)
      other = H.caller(H.tenant())
      pkg = H.package()
      id = put!(rs, c, pkg)
      assert {:ok, ^id} = RecipeStore.put(rs, other, pkg)
      assert {:ok, :deleted} = RecipeStore.delete(rs, c, id)
      assert {:ok, ^pkg} = RecipeStore.get(rs, other, id)
      assert {:error, :deleted} = RecipeStore.get(rs, c, id)
    end
  end

  # ── 10 ───────────────────────────────────────────────────────────────

  describe "bounds_and_redaction" do
    @tag backend: :memory
    test "a full tenant stream of settled records is carried by the next change that appends",
         %{store: store, c: c, stream: stream} do
      %{rs: rs, art: art} = H.build(store)
      id = checked!(rs, c, H.package())

      filler =
        for n <- 1..9_996,
            do: Jason.encode!(%{"v" => 1, "identity" => id, "run_id" => "filler-#{n}"})

      for chunk <- Enum.chunk_every(filler, 500),
          do: :ok = H.append!(store, stream, "recipe_unpinned", chunk)

      assert {:ok, %{published: ^id}} = RecipeStore.publish(rs, c, id)
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, "run-1")
      assert {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [stream])
      assert head.revision == 10_000

      # The settled filler is not carried: each change that appends succeeds.
      other = H.package(name: "late")
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, "run-2")
      assert {:ok, :unpinned} = RecipeStore.unpin(rs, c, id, "run-1")
      assert {:ok, _} = RecipeStore.check(rs, c, id, H.facts())
      other_id = other["identity"]
      assert {:ok, ^other_id} = RecipeStore.put(rs, c, other)
      assert {:ok, [%{state: :committed}]} = artifact_versions(art, c, other_id)
      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, "run-1")
      assert {:ok, %{revision: 10_000}} = Elzoo.DurableLog.Store.read(store, :head, [stream])

      # a call that appends nothing, and each read, still works
      generation2 = stream <> "/2"
      before = H.rows(store, generation2)
      assert {"recipe_pinned", %{"run_id" => "run-1"}} = List.last(before)
      assert {:ok, :unpinned} = RecipeStore.unpin(rs, c, id, "never-pinned")
      assert {:ok, %{previous: ^id}} = RecipeStore.publish(rs, c, id)
      assert {:ok, ^id} = RecipeStore.put(rs, c, H.package())
      assert H.rows(store, generation2) == before

      assert {:ok,
              [
                %{identity: ^id, pins: 2, published: true},
                %{identity: ^other_id, pins: 0, published: false}
              ]} = RecipeStore.versions(rs, c)

      assert {:ok, ^id} = RecipeStore.published(rs, c)
      assert {:error, :pinned} = RecipeStore.delete(rs, c, id)
      assert {:ok, _} = RecipeStore.get(rs, c, id)
    end

    dual "a Run ID is 1 to 128 bytes and each malformed operand is {:invalid, field}",
         %{store: store, c: c} do
      %{rs: rs} = H.build(store)
      id = put!(rs, c, H.package())
      long = String.duplicate("r", 128)

      assert {:ok, :pinned} = RecipeStore.pin(rs, c, id, long)
      assert {:ok, :unpinned} = RecipeStore.unpin(rs, c, id, long)

      for run <- ["", long <> "r", String.duplicate("é", 65), <<255>>, "a\0b", nil, 1, :run] do
        assert {:error, {:invalid, :run_id}} = RecipeStore.pin(rs, c, id, run)
        assert {:error, {:invalid, :run_id}} = RecipeStore.unpin(rs, c, id, run)
      end

      bad_ids = [
        "",
        nil,
        :id,
        "recipe-package-v1:sha256:" <> String.duplicate("A", 64),
        "recipe-package-v1:sha256:" <> String.duplicate("a", 63),
        "recipe-package-v1:sha256:" <> String.duplicate("a", 64) <> "\n",
        String.duplicate("a", 64)
      ]

      for bad <- bad_ids do
        assert {:error, {:invalid, :identity}} = RecipeStore.get(rs, c, bad)
        assert {:error, {:invalid, :identity}} = RecipeStore.check(rs, c, bad, H.facts())
        assert {:error, {:invalid, :identity}} = RecipeStore.publish(rs, c, bad)
        assert {:error, {:invalid, :identity}} = RecipeStore.pin(rs, c, bad, "run-1")
        assert {:error, {:invalid, :identity}} = RecipeStore.unpin(rs, c, bad, "run-1")
        assert {:error, {:invalid, :identity}} = RecipeStore.delete(rs, c, bad)
      end

      bad_callers = [
        nil,
        %{},
        %{c | tenant: ""},
        %{c | tenant: String.duplicate("t", 65)},
        %{c | tenant: "a/b"},
        %{c | tenant: ".."},
        %{c | tenant: :atom},
        %{c | principal: 1},
        %{c | scopes: "scope"},
        %{c | scopes: [1]},
        %{c | scopes: ["ok" | :bad]},
        Map.merge(%URI{}, %{tenant: c.tenant, principal: c.principal, scopes: c.scopes})
      ]

      for bad <- bad_callers do
        assert {:error, {:invalid, :caller}} = RecipeStore.put(rs, bad, H.package())
        assert {:error, {:invalid, :caller}} = RecipeStore.get(rs, bad, id)
        assert {:error, {:invalid, :caller}} = RecipeStore.check(rs, bad, id, H.facts())
        assert {:error, {:invalid, :caller}} = RecipeStore.publish(rs, bad, id)
        assert {:error, {:invalid, :caller}} = RecipeStore.published(rs, bad)
        assert {:error, {:invalid, :caller}} = RecipeStore.pin(rs, bad, id, "run-1")
        assert {:error, {:invalid, :caller}} = RecipeStore.unpin(rs, bad, id, "run-1")
        assert {:error, {:invalid, :caller}} = RecipeStore.delete(rs, bad, id)
        assert {:error, {:invalid, :caller}} = RecipeStore.versions(rs, bad)
      end

      for bad <- [nil, %{}, {:store, 1}] do
        assert {:error, {:invalid, :store}} = RecipeStore.put(bad, c, H.package())
        assert {:error, {:invalid, :store}} = RecipeStore.versions(bad, c)
      end
    end

    dual "new/1 takes exactly an artifact handle and a ready Store with the kinds",
         %{store: store} do
      %{rs: rs, art: art} = H.build(store)
      assert %RecipeStore{} = rs

      assert Map.keys(RecipeStore.kinds()) |> Enum.sort() ==
               ~w(recipe_carried recipe_checked recipe_deleted recipe_pinned recipe_published recipe_stored recipe_unpinned)

      assert Enum.all?(Map.values(RecipeStore.kinds()), &(&1 == :non_state_bearing))
      assert {:error, {:invalid, :opts}} = RecipeStore.new([])
      assert {:error, {:invalid, :opts}} = RecipeStore.new(artifact: art)
      assert {:error, {:invalid, :opts}} = RecipeStore.new(artifact: art, log: store, extra: 1)

      assert {:error, {:invalid, :log}} =
               RecipeStore.new(artifact: art, log: {Elzoo.DurableLog.Memory, %URI{}})

      assert {:error, {:invalid, :opts}} = RecipeStore.new(%{artifact: art, log: store})
      assert {:error, {:invalid, :artifact}} = RecipeStore.new(artifact: :art, log: store)
      assert {:error, {:invalid, :log}} = RecipeStore.new(artifact: art, log: :store)

      assert {:error, {:invalid, :log}} =
               RecipeStore.new(artifact: art, log: {Elzoo.DurableLog.Memory, %{}})

      assert {:error, {:invalid, :log}} =
               RecipeStore.new(artifact: art, log: {Elzoo.DurableLog.Memory, [1, 2]})

      # a Store whose fold lacks the kinds of this Piece
      {module, opts} = store
      bare = update_in(opts, [:fold, :kinds], &Map.drop(&1, Map.keys(RecipeStore.kinds())))
      assert {:error, {:invalid, :log}} = RecipeStore.new(artifact: art, log: {module, bare})
      # a Store whose fold lacks schema version 1
      no_version = put_in(opts, [:fold, :versions], [2])
      assert {:error, {:invalid, :log}} = RecipeStore.new(artifact: art, log: {module, no_version})
    end

    dual "a sentinel text in a package never appears in an error, a log or a telemetry event",
         %{store: store, c: c} do
      sentinel = "SENTINEL-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      pkg = H.package(skills: [H.skill(sentinel)])
      id = pkg["identity"]
      handler = "recipe-store-redaction-#{System.unique_integer([:positive])}"
      test_pid = self()

      :ok =
        :telemetry.attach_many(
          handler,
          Artifact.Telemetry.events(),
          &__MODULE__.forward/4,
          test_pid
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      log =
        capture_log(fn ->
          %{rs: rs} = H.build(store)
          small = H.build(store, max_bytes: 10).rs

          results = [
            RecipeStore.put(small, c, pkg),
            RecipeStore.put(rs, c, Map.put(pkg, "extra", sentinel)),
            RecipeStore.put(rs, c, put_in(pkg, ["skills", Access.at(0), "body"], sentinel <> "x")),
            RecipeStore.put(rs, c, pkg),
            RecipeStore.check(rs, c, id, H.refusing_facts()),
            RecipeStore.check(rs, c, id, %{sentinel => sentinel}),
            RecipeStore.check(rs, c, id, H.facts()),
            RecipeStore.pin(rs, c, id, "run-1"),
            RecipeStore.delete(rs, c, id),
            RecipeStore.unpin(rs, c, id, "run-1"),
            RecipeStore.delete(rs, c, id),
            RecipeStore.get(rs, c, id),
            RecipeStore.pin(rs, c, id, "run-1"),
            RecipeStore.versions(rs, c)
          ]

          assert [
                   {:error, {:artifact, :too_large}},
                   {:error, :invalid_package},
                   {:error, :invalid_package},
                   {:ok, ^id},
                   {:refused, _},
                   {:error, :invalid_facts},
                   {:ok, _},
                   {:ok, :pinned},
                   {:error, :pinned},
                   {:ok, :unpinned},
                   {:ok, :deleted},
                   {:error, :deleted},
                   {:error, :deleted},
                   {:ok, _}
                 ] = results

          refute inspect(results, limit: :infinity, printable_limit: :infinity) =~ sentinel

          # a failing Store read and a failing append carry no package content either
          failing = fn _s, _e, _r -> {:reply, {:rejected, :record_too_large}} end
          %{rs: failing_rs} = H.build(store, log_hook: failing)

          refused =
            RecipeStore.put(failing_rs, c, H.package(skills: [H.skill(sentinel)], name: "other"))

          assert {:error, {:log, :record_too_large}} = refused
          refute inspect(refused) =~ sentinel
        end)

      refute log =~ sentinel
      events = for {:telemetry, _, _, _} = event <- flush_telemetry(), do: event
      assert events != []
      refute inspect(events, limit: :infinity, printable_limit: :infinity) =~ sentinel
    end

    test "the checked example runs on the Memory Store", %{store: _} do
      path = Path.expand("../../examples/recipe_store.exs", __DIR__)

      {result, _} =
        Code.eval_string(File.read!(path), [object_store: H.object_store!()], file: path)

      assert result == :ok
    end
  end

  def forward(event, measurements, metadata, test_pid),
    do: send(test_pid, {:telemetry, event, measurements, metadata})

  defp flush_telemetry(acc \\ []) do
    receive do
      {:telemetry, _, _, _} = event -> flush_telemetry([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
