# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/scheduler_test_helper.exs", __DIR__)

defmodule Elzoo.SchedulerRetentionTest do
  @moduledoc """
  `state/scheduler` under retention on the volatile Memory Store (ELZ-485,
  issue #1124): a consumer retention through the Store fails closed instead of
  folding a pruned suffix into default state; one unreadable schedule never
  stops `tick/2` or `reap/2`; `compact/2` and `compact_index/1` bound the
  streams through the scheduler's own checkpoint and keep every observable
  result of the uncompacted history.
  """
  use ExUnit.Case, async: false
  alias Elzoo.{Checkpoint, Scheduler}
  alias Elzoo.DurableLog.{Memory, Store}
  alias Elzoo.Scheduler.{HookedStore, Ledger, Record, TestHelper}

  @minute 60_000

  setup do
    TestHelper.memory()
  end

  defp minute(n), do: TestHelper.epoch() + n * @minute

  # The consumer path of the issue: the consumer's own checkpoint of the
  # stream (fold version 1), then the Store's retain.
  defp consumer_retain(store, stream, through) do
    {:ok, head} = Store.read(store, :head, [stream])
    revision = head.revision
    assert {:committed, ^revision} = TestHelper.consumer_checkpoint(store, stream)
    Memory.retain(store, stream, head.low_water, through, :crypto.strong_rand_bytes(16))
  end

  defp head!(store, stream) do
    {:ok, head} = Store.read(store, :head, [stream])
    head
  end

  defp inject!(store, stream, specs) do
    head = head!(store, stream)

    {:ok, rows, _req} =
      Record.records(stream, head.revision, specs, TestHelper.fold(), TestHelper.limits())

    assert {:committed, _} = Memory.append(store, stream, head.revision, rows, [])
  end

  defp admitted_ids(store, schedule_id) do
    store
    |> TestHelper.payloads("scheduler/" <> schedule_id, "slot_decided")
    |> Enum.filter(&(&1["decision"] == "admitted"))
    |> Enum.map(& &1["id"])
  end

  defp occurrences(s, schedule_id) do
    {:ok, _head, projection} =
      Ledger.load(s.store, "scheduler/" <> schedule_id, s.fold, s.limits)

    projection.occurrences
  end

  # ── fail closed after a consumer retention (regressions of #1124) ──

  test "R1 (case A): a paused, redefined schedule never reads active after consumer retention",
       ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "digest")
    assert {:ok, %{control: :paused}} = Scheduler.pause(s, "digest")

    assert {:ok, %{redefined: "digest"}} =
             Scheduler.put_schedule(s, TestHelper.schedule("digest", generation: 2))

    assert {:ok, %{state: :paused, generation: 2}} = Scheduler.status(s, "digest")
    assert {:committed, 3} = consumer_retain(ctx.store, "scheduler/digest", 3)

    assert {:error, :watermark_invalid} = Scheduler.status(s, "digest")
    assert {:error, :watermark_invalid} = Scheduler.get(s, "digest")
    assert {:error, :watermark_invalid} = Scheduler.resume(s, "digest")
    assert {:error, :watermark_invalid} = Scheduler.pause(s, "digest")
    assert {:error, :watermark_invalid} = Scheduler.delete(s, "digest")

    assert {:error, :watermark_invalid} =
             Scheduler.put_schedule(s, TestHelper.schedule("digest", generation: 3))

    assert %{"digest" => %{refused: :watermark_invalid}} = Scheduler.tick(s, now: minute(5))
  end

  test "R2 (case B): a schedule pruned through its tail is reported, never not_found", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "digest")
    assert {:ok, _} = Scheduler.pause(s, "digest")
    assert {:committed, 3} = consumer_retain(ctx.store, "scheduler/digest", 3)

    assert {:error, :watermark_invalid} = Scheduler.get(s, "digest")
    assert {:error, :watermark_invalid} = Scheduler.status(s, "digest")
    assert {:ok, [%{schedule: "digest", error: :watermark_invalid}]} = Scheduler.list(s)
  end

  test "R3 (case C): one pruned schedule with admitted occurrences never stops tick or reap",
       ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "digest")
    TestHelper.create!(s, "other")

    assert %{"digest" => %{admitted: 1}, "other" => %{admitted: 1}} =
             Scheduler.tick(s, now: minute(1))

    assert {:committed, 1} = consumer_retain(ctx.store, "scheduler/digest", 1)

    assert %{"digest" => %{refused: :watermark_invalid}, "other" => %{admitted: 1}} =
             Scheduler.tick(s, now: minute(2))

    assert %{"digest" => %{refused: :watermark_invalid}, "other" => %{refused: nil}} =
             Scheduler.reap(s, now: minute(2))
  end

  test "R4: an admission before any definition is unreadable, never a nil dereference", ctx do
    stream = "scheduler/orphan"

    inject!(ctx.store, stream, [
      {"slot_decided",
       Record.slot_payload(minute(1), %{
         "decision" => "admitted",
         "id" => "orphan-id",
         "origin" => "live",
         "at" => minute(1)
       })}
    ])

    s = ctx.scheduler
    assert {:error, :unreadable} = Ledger.load(ctx.store, stream, s.fold, s.limits)

    # a stream with records but no definition is not an absent schedule
    inject!(ctx.store, "scheduler/ticks", [
      {"tick_recorded", Record.tick_payload(minute(1), minute(1), minute(1), 0, 0)}
    ])

    assert {:error, :unreadable} = Ledger.load(ctx.store, "scheduler/ticks", s.fold, s.limits)
    assert {:error, :watermark_invalid} = Scheduler.get(s, "ticks")
  end

  test "R5: an exception in one schedule is that schedule's refusal; the round continues",
       ctx do
    s = TestHelper.scheduler(ctx.store, ctx.clock, timezone_database: SchedulerThrowingZone)
    TestHelper.create!(s, "healthy")
    TestHelper.create!(s, "paris", timezone: "Europe/Paris")

    ref = make_ref()
    parent = self()

    :telemetry.attach(
      {__MODULE__, ref},
      [:elzoo, :scheduler, :tick],
      fn _, _measurements, metadata, _ -> send(parent, {ref, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

    # The declared timezone Need fails during evaluation of one schedule only.
    Process.put(:scheduler_throwing_zone, true)

    try do
      assert %{"paris" => %{refused: :exception}, "healthy" => %{admitted: 1}} =
               Scheduler.tick(s, now: minute(1))
    after
      Process.delete(:scheduler_throwing_zone)
    end

    assert_received {^ref, %{schedule_id: "paris"}}
    assert %{"paris" => %{admitted: 1}} = Scheduler.tick(s, now: minute(1))
  end

  # ── compaction ────────────────────────────────────────────────────

  # One history on two stores: `ctx` is compacted, `b` is not. A paused,
  # redefined schedule: generation 1 admits two occurrences, one settles
  # completed, the redefinition supersedes the other (`:redefined`, no job),
  # and generation 2 admits one more.
  defp twin_history(ctx) do
    b = TestHelper.memory(clock: ctx.clock)

    for env <- [ctx, b] do
      s = env.scheduler
      TestHelper.create!(s, "c1", overlap_policy: {:queue, 4})
      assert %{"c1" => %{admitted: 2}} = Scheduler.tick(s, now: minute(2))
      [first | _] = admitted_ids(env.store, "c1")

      inject!(env.store, "scheduler/c1", [
        {"occurrence_settled", Record.settled_payload(first, :acknowledged, :completed, minute(2))}
      ])

      assert {:ok, %{redefined: "c1", generation: {1, 2}, superseded: [_]}} =
               Scheduler.put_schedule(
                 s,
                 TestHelper.schedule("c1", generation: 2, overlap_policy: {:queue, 4})
               )

      assert %{"c1" => %{admitted: 1}} = Scheduler.tick(s, now: minute(3))
      assert {:ok, %{control: :paused}} = Scheduler.pause(s, "c1")
    end

    b
  end

  defp observable(s, id) do
    {Scheduler.get(s, id), Scheduler.status(s, id) |> without_as_of(),
     occurrences(s, id) |> Map.filter(fn {_, o} -> o.status not in [:settled] end)}
  end

  defp without_as_of({:ok, status}), do: {:ok, Map.delete(status, :as_of)}
  defp without_as_of(other), do: other

  test "R6: compact keeps every observable result of the uncompacted history", ctx do
    b = twin_history(ctx)
    s = ctx.scheduler
    before = observable(s, "c1")
    assert before == observable(b.scheduler, "c1")

    revision = head!(ctx.store, "scheduler/c1").revision

    assert {:ok, %{stream: "scheduler/c1", retained_through: ^revision}} =
             Scheduler.compact(s, "c1")

    assert %{low_water: ^revision} = head!(ctx.store, "scheduler/c1")
    assert observable(s, "c1") == before

    # the completed occurrence was dropped; the redefined one (no job to
    # prove finished) and the generation-2 unsettled one are kept
    [settled, superseded] = admitted_ids(b.store, "c1") |> Enum.take(2)
    kept = occurrences(s, "c1")
    refute Map.has_key?(kept, settled)
    assert %{status: :redefined, to_generation: 2} = kept[superseded]
    assert map_size(kept) == 2
    assert {:ok, %{generation: 2}} = Scheduler.get(s, "c1")

    # the same later operations give the same results on both stores
    for env <- [ctx, b] do
      assert {:ok, %{control: :active}} = Scheduler.resume(env.scheduler, "c1")
    end

    assert Scheduler.tick(s, now: minute(4)) == Scheduler.tick(b.scheduler, now: minute(4))
    assert Scheduler.reap(s, now: minute(90)) == Scheduler.reap(b.scheduler, now: minute(90))
    assert observable(s, "c1") == observable(b.scheduler, "c1")

    # compacting again after more history still matches
    assert {:ok, _} = Scheduler.compact(s, "c1")
    assert Scheduler.tick(s, now: minute(95)) == Scheduler.tick(b.scheduler, now: minute(95))
    assert observable(s, "c1") == observable(b.scheduler, "c1")

    assert {:ok, %{released: n}} = Scheduler.delete(s, "c1")
    assert {:ok, %{released: ^n}} = Scheduler.delete(b.scheduler, "c1")
    assert {:error, :not_found} = Scheduler.compact(s, "c1")
  end

  test "R7: terminal occurrences dropped by compaction stay terminal against stale records",
       ctx do
    _b = twin_history(ctx)
    s = ctx.scheduler
    [settled | _] = admitted_ids(ctx.store, "c1")
    assert {:ok, _} = Scheduler.compact(s, "c1")
    refute Map.has_key?(occurrences(s, "c1"), settled)
    {:ok, %{unsettled: unsettled, watermark: watermark}} = Scheduler.status(s, "c1")

    inject!(ctx.store, "scheduler/c1", [
      {"occurrence_settled", Record.settled_payload(settled, :released, :discarded, minute(3))},
      {"occurrence_redefined", Record.redefined_payload(settled, 3)},
      {"slot_decided",
       Record.slot_payload(watermark, %{
         "decision" => "replaced",
         "old" => settled,
         "new" => "9:#{watermark}:c1",
         "origin" => "live",
         "at" => minute(3)
       })},
      {"occurrence_dispatch", Record.dispatch_record_payload(settled, "dispatched", 999, nil)},
      {"occurrence_expired", Record.expired_payload(settled, minute(3))},
      {"slot_decided",
       Record.slot_payload(watermark, %{
         "decision" => "admitted",
         "id" => settled,
         "origin" => "live",
         "at" => minute(3)
       })}
    ])

    assert {:ok, %{unsettled: ^unsettled}} = Scheduler.status(s, "c1")
    refute Map.has_key?(occurrences(s, "c1"), settled)
    refute Map.has_key?(occurrences(s, "c1"), "9:#{watermark}:c1")
  end

  test "R8: repeated compaction is idempotent and compact_index keeps enumeration", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "a")
    TestHelper.create!(s, "b")
    assert {:ok, _} = Scheduler.delete(s, "b")
    TestHelper.create!(s, "c")
    {:ok, listed} = Scheduler.list(s)

    index = head!(ctx.store, "scheduler").revision
    assert {:ok, %{retained_through: ^index}} = Scheduler.compact_index(s)
    assert {:ok, %{retained_through: ^index}} = Scheduler.compact_index(s)
    assert %{low_water: ^index} = head!(ctx.store, "scheduler")
    assert {:ok, ^listed} = Scheduler.list(s)
    assert Map.keys(Scheduler.tick(s, now: minute(1))) == ["a", "c"]

    revision = head!(ctx.store, "scheduler/a").revision
    assert {:ok, %{retained_through: ^revision}} = Scheduler.compact(s, "a")
    assert {:ok, %{retained_through: ^revision}} = Scheduler.compact(s, "a")

    # the index keeps working after its compaction
    TestHelper.create!(s, "d")
    assert {:ok, statuses} = Scheduler.list(s)
    assert Enum.map(statuses, & &1.schedule) == ["a", "c", "d"]
  end

  test "R9: only a usable scheduler checkpoint seeds; anything else fails closed", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "seed")
    assert {:ok, _} = Scheduler.pause(s, "seed")
    stream = "scheduler/seed"
    version = Scheduler.checkpoint_version()
    assert {:ok, %{retained_through: through}} = Scheduler.compact(s, "seed")

    # damage the seed of a pruned stream: unreadable, never default state
    assert :ok =
             Memory.corrupt(ctx.store, :checkpoints, {stream, through, version}, %{
               model: "{}"
             })

    assert {:error, :watermark_invalid} = Scheduler.status(s, "seed")

    # on an unpruned stream an unusable checkpoint is ignored: full replay
    TestHelper.create!(s, "fresh")
    assert {:ok, _} = Scheduler.pause(s, "fresh")
    fresh = "scheduler/fresh"
    revision = head!(ctx.store, fresh).revision
    [row] = Enum.filter(TestHelper.rows(ctx.store, fresh), &(&1.sequence == revision))

    forged = %{
      model: ~s({"piece":"someone-else"}),
      cursor: {revision, false, []},
      seen: %{revision => row.digest}
    }

    assert {:committed, ^revision} =
             Checkpoint.take({ctx.store, forged, TestHelper.limits()}, fresh, version, & &1)

    assert {:ok, %{state: :paused}} = Scheduler.status(s, "fresh")

    # a consumer checkpoint (another version) never anchors the scheduler
    assert {:committed, _} = consumer_retain(ctx.store, fresh, revision)
    assert {:error, :watermark_invalid} = Scheduler.status(s, "fresh")
  end

  test "R10: compaction races: a concurrent append survives, a concurrent retention contends",
       ctx do
    s = %{ctx.scheduler | store: HookedStore.wrap(ctx.store)}
    TestHelper.create!(s, "race")
    stream = "scheduler/race"
    revision = head!(ctx.store, stream).revision

    HookedStore.before_retain(fn ^stream ->
      HookedStore.clear()
      inject!(ctx.store, stream, [{"schedule_paused", Record.control_payload(minute(1))}])
    end)

    on_exit(&HookedStore.clear/0)

    assert {:ok, %{retained_through: ^revision}} = Scheduler.compact(s, "race")
    assert {:ok, %{state: :paused}} = Scheduler.status(s, "race")
    assert %{low_water: ^revision} = head!(ctx.store, stream)

    inject!(ctx.store, stream, [{"schedule_resumed", Record.control_payload(minute(2))}])

    HookedStore.before_retain(fn ^stream ->
      HookedStore.clear()
      %{revision: r, low_water: low} = head!(ctx.store, stream)
      assert {:committed, _} = Memory.retain(ctx.store, stream, low, r - 1, <<9::128>>)
    end)

    assert {:error, :contended} = Scheduler.compact(s, "race")
    assert {:ok, %{state: :active}} = Scheduler.status(s, "race")
  end

  test "R12: compaction resumes over its own checkpoint after a failed retain", ctx do
    s = %{ctx.scheduler | store: HookedStore.wrap(ctx.store)}
    TestHelper.create!(s, "resume")
    assert {:ok, _} = Scheduler.pause(s, "resume")
    stream = "scheduler/resume"
    revision = head!(ctx.store, stream).revision
    on_exit(&HookedStore.clear/0)

    # The process dies between the checkpoint write and the retain.
    for target <- [stream, "scheduler"] do
      HookedStore.before_retain(fn ^target ->
        HookedStore.clear()
        raise "crash before retain"
      end)

      result =
        if target == stream, do: Scheduler.compact(s, "resume"), else: Scheduler.compact_index(s)

      assert {:error, :store_indeterminate} = result
      assert %{low_water: 0} = head!(ctx.store, target)
    end

    # The next compaction at the same revision meets its own checkpoint
    # (put_checkpoint conflict), verifies it and retains.
    assert {:ok, %{retained_through: ^revision}} = Scheduler.compact(s, "resume")
    assert %{low_water: ^revision} = head!(ctx.store, stream)
    index = head!(ctx.store, "scheduler").revision
    assert {:ok, %{retained_through: ^index}} = Scheduler.compact_index(s)
    assert {:ok, %{state: :paused}} = Scheduler.status(s, "resume")
    assert {:ok, [%{schedule: "resume"}]} = Scheduler.list(s)
  end

  test "R13: a retention during the page walk restarts the load once, then fails closed",
       ctx do
    s = %{ctx.scheduler | store: HookedStore.wrap(ctx.store)}
    TestHelper.create!(ctx.scheduler, "walk")
    assert {:ok, _} = Scheduler.pause(ctx.scheduler, "walk")
    stream = "scheduler/walk"
    on_exit(&HookedStore.clear/0)

    # One compaction lands between the head read and the first page read:
    # the read is pruned, the load restarts from the new head and its seed.
    HookedStore.before_read(fn ^stream, _from ->
      HookedStore.clear()
      assert {:ok, _} = Scheduler.compact(ctx.scheduler, "walk")
    end)

    assert {:ok, %{state: :paused}} = Scheduler.status(s, "walk")

    # A retention before every page read: the restart is pruned again, and
    # the second pruned read fails closed instead of skipping the prefix.
    inject!(ctx.store, stream, [{"schedule_resumed", Record.control_payload(minute(1))}])

    HookedStore.before_read(fn ^stream, _from ->
      inject!(ctx.store, stream, [{"schedule_resumed", Record.control_payload(minute(1))}])
      assert {:ok, _} = Scheduler.compact(ctx.scheduler, "walk")
      inject!(ctx.store, stream, [{"schedule_paused", Record.control_payload(minute(1))}])
    end)

    assert {:error, :watermark_invalid} = Scheduler.status(s, "walk")
    HookedStore.clear()
    assert {:ok, %{state: :paused}} = Scheduler.status(s, "walk")
  end

  test "R14: a consumer-pruned index stream fails closed for list, tick and reap", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "a")
    TestHelper.create!(s, "b")
    index = head!(ctx.store, "scheduler").revision
    assert {:committed, 1} = consumer_retain(ctx.store, "scheduler", 1)
    assert index == 2

    assert {:error, :watermark_invalid} = Scheduler.list(s)
    assert {:error, :watermark_invalid} = Scheduler.tick(s, now: minute(1))
    assert {:error, :watermark_invalid} = Scheduler.reap(s, now: minute(1))
    assert {:error, :watermark_invalid} = Scheduler.compact_index(s)
    # A schedule stream itself is untouched.
    assert {:ok, %{state: :active}} = Scheduler.status(s, "a")
  end

  test "R15: a checkpoint whose witness is not the stored row never seeds", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "witness")
    stream = "scheduler/witness"
    revision = head!(ctx.store, stream).revision
    version = Scheduler.checkpoint_version()
    {:ok, _head, projection} = Ledger.load(ctx.store, stream, s.fold, s.limits)

    # A well-formed snapshot that claims `paused`, bound to a wrong digest.
    forged = %{
      model: %{projection | control: :paused} |> Map.delete(:floor),
      cursor: {revision, false, []},
      seen: %{revision => :crypto.hash(:sha256, "not the row")}
    }

    assert {:committed, ^revision} =
             Checkpoint.take(
               {ctx.store, forged, TestHelper.limits()},
               stream,
               version,
               &Elzoo.Scheduler.Snapshot.encode(:schedule, &1)
             )

    # Unpruned: ignored, the full replay answers.
    assert {:ok, %{state: :active}} = Scheduler.status(s, "witness")

    # Pruned below it (the forged checkpoint anchors the Store's retain): the
    # witness row is still present and does not match, so it fails closed.
    assert {:committed, 1} = Memory.retain(ctx.store, stream, 0, 1, <<5::128>>)
    assert {:error, :watermark_invalid} = Scheduler.status(s, "witness")
  end

  test "R16: an exception in one schedule's reap is that schedule's refusal", ctx do
    {:ok, _} = Application.ensure_all_started(:oban)
    name = :scheduler_throwing_oban
    parent = self()

    {:ok, holder} =
      Task.start_link(fn ->
        {:ok, _} =
          Registry.register(Oban.Registry, name, %Oban.Config{
            name: name,
            repo: SchedulerThrowingRepo
          })

        send(parent, {:registered, name})

        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> send(holder, :stop) end)
    # Wait on the registration itself (the holder reports it), bounded.
    assert_receive {:registered, ^name}, 5_000
    assert [{^holder, %Oban.Config{}}] = Registry.lookup(Oban.Registry, name)

    s = %{ctx.scheduler | oban: name}
    TestHelper.create!(ctx.scheduler, "healthy", occurrence_ttl_ms: 60_000)
    TestHelper.create!(ctx.scheduler, "jobbed")
    assert %{"jobbed" => %{admitted: 1}} = Scheduler.tick(ctx.scheduler, now: minute(1))
    [id] = admitted_ids(ctx.store, "jobbed")

    # A recorded job id makes reap read its Oban state, and the Oban
    # boundary throws for this schedule only.
    inject!(ctx.store, "scheduler/jobbed", [
      {"occurrence_dispatch", Record.dispatch_record_payload(id, "dispatched", 7, nil)}
    ])

    assert %{"jobbed" => %{refused: :exception}, "healthy" => %{refused: nil}} =
             Scheduler.reap(s, now: minute(2))
  end

  test "R11: an oversize snapshot is refused and retains nothing" do
    limits = %{TestHelper.limits() | max_checkpoint_bytes: 300}
    env = TestHelper.memory(limits: limits)
    TestHelper.create!(env.scheduler, "big")

    assert {:error, {:invalid, :checkpoint_too_large}} = Scheduler.compact(env.scheduler, "big")
    assert %{low_water: 0} = head!(env.store, "scheduler/big")
    assert {:ok, %{state: :active}} = Scheduler.status(env.scheduler, "big")
  end

  test "R17: compact/2 and compact_index/1 fail closed on pre-existing mismatched checkpoint at head.revision",
       ctx do
    s = ctx.scheduler
    version = Scheduler.checkpoint_version()

    # 1. Forged snapshot + wrong witness digest at head.revision must never be retained.
    TestHelper.create!(s, "forge-both")
    stream_both = "scheduler/forge-both"
    rev_both = head!(ctx.store, stream_both).revision
    {:ok, _head, proj_both} = Ledger.load(ctx.store, stream_both, s.fold, s.limits)

    forged_both = %{
      model: %{proj_both | control: :paused} |> Map.delete(:floor),
      cursor: {rev_both, false, []},
      seen: %{rev_both => :crypto.hash(:sha256, "wrong witness")}
    }

    assert {:committed, ^rev_both} =
             Checkpoint.take(
               {ctx.store, forged_both, TestHelper.limits()},
               stream_both,
               version,
               &Elzoo.Scheduler.Snapshot.encode(:schedule, &1)
             )

    assert {:error, :watermark_invalid} = Scheduler.compact(s, "forge-both")
    assert %{low_water: 0} = head!(ctx.store, stream_both)
    assert {:ok, %{state: :active}} = Scheduler.status(s, "forge-both")

    # 2. Matching snapshot + wrong witness digest at head.revision must fail closed.
    TestHelper.create!(s, "forge-digest")
    stream_digest = "scheduler/forge-digest"
    rev_digest = head!(ctx.store, stream_digest).revision
    {:ok, _head, proj_digest} = Ledger.load(ctx.store, stream_digest, s.fold, s.limits)

    forged_digest = %{
      model: Map.delete(proj_digest, :floor),
      cursor: {rev_digest, false, []},
      seen: %{rev_digest => :crypto.hash(:sha256, "wrong digest")}
    }

    assert {:committed, ^rev_digest} =
             Checkpoint.take(
               {ctx.store, forged_digest, TestHelper.limits()},
               stream_digest,
               version,
               &Elzoo.Scheduler.Snapshot.encode(:schedule, &1)
             )

    assert {:error, :watermark_invalid} = Scheduler.compact(s, "forge-digest")
    assert %{low_water: 0} = head!(ctx.store, stream_digest)
    assert {:ok, %{state: :active}} = Scheduler.status(s, "forge-digest")

    # 3. Matching witness digest + mismatched snapshot state installed before put_checkpoint
    # (triggering put_checkpoint {:conflict, _} after Ledger.load projected :active) must fail closed.
    TestHelper.create!(s, "forge-state")
    stream_state = "scheduler/forge-state"
    rev_state = head!(ctx.store, stream_state).revision

    [row_state] =
      Enum.filter(TestHelper.rows(ctx.store, stream_state), &(&1.sequence == rev_state))

    {:ok, _head, proj_state} = Ledger.load(ctx.store, stream_state, s.fold, s.limits)

    forged_state = %{
      model: %{proj_state | control: :paused} |> Map.delete(:floor),
      cursor: {rev_state, false, []},
      seen: %{rev_state => row_state.digest}
    }

    hooked_s = %{s | store: HookedStore.wrap(ctx.store)}
    on_exit(&HookedStore.clear/0)

    HookedStore.before_put_checkpoint(fn _cp ->
      HookedStore.clear()

      assert {:committed, ^rev_state} =
               Checkpoint.take(
                 {ctx.store, forged_state, TestHelper.limits()},
                 stream_state,
                 version,
                 &Elzoo.Scheduler.Snapshot.encode(:schedule, &1)
               )
    end)

    assert {:error, :watermark_invalid} = Scheduler.compact(hooked_s, "forge-state")
    assert %{low_water: 0} = head!(ctx.store, stream_state)

    # 3b. Matching witness digest + conflict checkpoint that drops a live occurrence must fail closed.
    TestHelper.create!(s, "forge-drop")
    assert %{"forge-drop" => %{admitted: 1}} = Scheduler.tick(s, now: minute(1))
    stream_drop = "scheduler/forge-drop"
    rev_drop = head!(ctx.store, stream_drop).revision

    [row_drop] =
      Enum.filter(TestHelper.rows(ctx.store, stream_drop), &(&1.sequence == rev_drop))

    {:ok, _head, proj_drop} = Ledger.load(ctx.store, stream_drop, s.fold, s.limits)
    assert map_size(proj_drop.occurrences) == 1

    forged_drop = %{
      model: %{proj_drop | occurrences: %{}} |> Map.delete(:floor),
      cursor: {rev_drop, false, []},
      seen: %{rev_drop => row_drop.digest}
    }

    HookedStore.before_put_checkpoint(fn _cp ->
      HookedStore.clear()

      assert {:committed, ^rev_drop} =
               Checkpoint.take(
                 {ctx.store, forged_drop, TestHelper.limits()},
                 stream_drop,
                 version,
                 &Elzoo.Scheduler.Snapshot.encode(:schedule, &1)
               )
    end)

    assert {:error, :watermark_invalid} = Scheduler.compact(hooked_s, "forge-drop")
    assert %{low_water: 0} = head!(ctx.store, stream_drop)

    # 3c. Matching witness digest + conflict checkpoint that injects a phantom occurrence must fail closed.
    TestHelper.create!(s, "forge-extra")
    stream_extra = "scheduler/forge-extra"
    rev_extra = head!(ctx.store, stream_extra).revision

    [row_extra] =
      Enum.filter(TestHelper.rows(ctx.store, stream_extra), &(&1.sequence == rev_extra))

    {:ok, _head, proj_extra} = Ledger.load(ctx.store, stream_extra, s.fold, s.limits)

    phantom = %{
      "1:#{minute(1)}:forge-extra" => %{
        status: :admitted,
        origin: :live,
        admitted_at: minute(1),
        dispatch: proj_extra.definition.dispatch
      }
    }

    forged_extra = %{
      model: %{proj_extra | occurrences: phantom} |> Map.delete(:floor),
      cursor: {rev_extra, false, []},
      seen: %{rev_extra => row_extra.digest}
    }

    HookedStore.before_put_checkpoint(fn _cp ->
      HookedStore.clear()

      assert {:committed, ^rev_extra} =
               Checkpoint.take(
                 {ctx.store, forged_extra, TestHelper.limits()},
                 stream_extra,
                 version,
                 &Elzoo.Scheduler.Snapshot.encode(:schedule, &1)
               )
    end)

    assert {:error, :watermark_invalid} = Scheduler.compact(hooked_s, "forge-extra")
    assert %{low_water: 0} = head!(ctx.store, stream_extra)

    # 4. Index stream: pre-existing forged checkpoint at head.revision fails closed.
    idx_rev = head!(ctx.store, "scheduler").revision

    forged_index = %{
      model: [],
      cursor: {idx_rev, false, []},
      seen: %{idx_rev => :crypto.hash(:sha256, "wrong index witness")}
    }

    assert {:committed, ^idx_rev} =
             Checkpoint.take(
               {ctx.store, forged_index, TestHelper.limits()},
               "scheduler",
               version,
               &Elzoo.Scheduler.Snapshot.encode(:index, &1)
             )

    assert {:error, :watermark_invalid} = Scheduler.compact_index(s)
    assert %{low_water: 0} = head!(ctx.store, "scheduler")
    assert {:ok, statuses} = Scheduler.list(s)

    assert Enum.map(statuses, & &1.schedule) == [
             "forge-both",
             "forge-digest",
             "forge-drop",
             "forge-extra",
             "forge-state"
           ]
  end
end

# A declared timezone Need that throws for one zone while the test arms it.
defmodule SchedulerThrowingZone do
  @behaviour Calendar.TimeZoneDatabase

  def time_zone_period_from_utc_iso_days(days, zone) do
    maybe_throw(zone)
    Tz.TimeZoneDatabase.time_zone_period_from_utc_iso_days(days, zone)
  end

  def time_zone_periods_from_wall_datetime(naive, zone) do
    maybe_throw(zone)
    Tz.TimeZoneDatabase.time_zone_periods_from_wall_datetime(naive, zone)
  end

  defp maybe_throw(zone) do
    if zone == "Europe/Paris" and Process.get(:scheduler_throwing_zone), do: throw(:zone_down)
  end
end

# An Oban repository that throws: the Oban boundary rescues exceptions only.
defmodule SchedulerThrowingRepo do
  def all(_queryable, _opts), do: throw(:repo_down)
  def config, do: []
end
