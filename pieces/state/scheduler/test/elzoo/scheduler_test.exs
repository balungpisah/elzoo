# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/scheduler_test_helper.exs", __DIR__)

defmodule Elzoo.SchedulerTest do
  @moduledoc """
  `state/scheduler` scenarios on the volatile Memory Store with a manual
  clock: schedule CRUD with generation fencing, slot evaluation and
  admission, the availability boundary and offline catch-up, overlap
  policies, bounded evaluation, watermark durability across restart, DST
  transitions and the failure taxonomy. Oban is absent here; dispatch is
  covered by the PostgreSQL suite.
  """
  use ExUnit.Case, async: false
  alias Elzoo.Scheduler
  alias Elzoo.Scheduler.{Record, Slots, TestHelper}
  alias Elzoo.DurableLog.{Memory, Store}

  @minute 60_000

  setup do
    TestHelper.memory()
  end

  defp minute(n), do: TestHelper.epoch() + n * @minute

  # ── construction ─────────────────────────────────────────────────

  test "tick reports slot decisions only, redefinition belongs to put_schedule", ctx do
    TestHelper.create!(ctx.scheduler, "keys")
    refute Map.has_key?(Scheduler.tick(ctx.scheduler, now: minute(1))["keys"], :redefined)
  end

  test "S0: new validates the Store binding, bounds and clock" do
    assert {:error, {:invalid, :store}} = Scheduler.new(clock: :system, oban: :x)

    assert {:error, {:invalid, :clock}} =
             Scheduler.new(store: {Elzoo.DurableLog.Memory, %{}}, oban: :x)

    {:ok, pid} = Memory.start_link(fold: TestHelper.fold(), limits: TestHelper.limits())

    assert {:error, {:invalid, :max_slots_per_tick}} =
             Scheduler.new(
               store: Memory.store(pid),
               clock: :system,
               oban: :x,
               max_slots_per_tick: 10_000
             )

    assert {:ok, _} =
             Scheduler.new(
               store: Memory.store(pid),
               clock: :system,
               oban: :x,
               timezone_database: Calendar.UTCOnlyTimeZoneDatabase
             )
  end

  # ── S1 CRUD and generation fencing ────────────────────────────────

  test "S1: put/get/list/status, pause/resume/delete and generation fencing", ctx do
    s = ctx.scheduler
    assert {:ok, %{created: "digest"}} = Scheduler.put_schedule(s, TestHelper.schedule("digest"))
    assert {:ok, %{generation: 1}} = Scheduler.get(s, "digest")
    assert {:ok, [%{schedule: "digest", state: :active, unsettled: 0}]} = Scheduler.list(s)

    assert {:ok, %{watermark: wm, last_tick_ok_at: at, dispatch_pending: 0}} =
             Scheduler.status(s, "digest")

    assert wm == at and at == TestHelper.epoch()

    assert {:ok, %{control: :paused}} = Scheduler.pause(s, "digest")
    assert {:ok, %{control: :active}} = Scheduler.resume(s, "digest")

    # redefine requires a strictly greater generation and records supersession
    assert {:error, :generation_conflict} =
             Scheduler.put_schedule(s, TestHelper.schedule("digest", generation: 1))

    assert {:ok, %{redefined: "digest", generation: {1, 2}}} =
             Scheduler.put_schedule(
               s,
               TestHelper.schedule("digest", generation: 2, spec: {:cron, "0 * * * *"})
             )

    assert {:ok, %{control: :deleted, released: 0}} = Scheduler.delete(s, "digest")

    assert {:error, :not_found} =
             Scheduler.put_schedule(s, TestHelper.schedule("digest", generation: 3))

    assert {:ok, []} = Scheduler.list(s)
    assert {:error, :not_found} = Scheduler.pause(s, "digest")
    assert {:error, :not_found} = Scheduler.get(s, "absent")
  end

  test "S1b: invalid definitions and specs refuse" do
    s = TestHelper.memory().scheduler

    assert {:error, :invalid_schedule} = Scheduler.put_schedule(s, %{schedule_id: "x"})
    assert {:error, :invalid_schedule} = Scheduler.put_schedule(s, TestHelper.schedule("bad id!"))

    assert {:error, :invalid_spec} =
             Scheduler.put_schedule(s, TestHelper.schedule("x", spec: {:cron, "not a cron"}))

    assert {:error, :invalid_spec} =
             Scheduler.put_schedule(s, TestHelper.schedule("x", spec: {:cron, "@reboot"}))

    assert {:error, :invalid_spec} =
             Scheduler.put_schedule(s, TestHelper.schedule("x", spec: {:at, TestHelper.epoch()}))

    assert {:error, :invalid_spec} =
             Scheduler.put_schedule(s, TestHelper.schedule("x", timezone: "Not/AZone"))

    assert {:error, :invalid_spec} =
             Scheduler.put_schedule(s, TestHelper.schedule("x", dispatch: {"", 3, %{}}))

    assert {:error, :invalid_spec} =
             Scheduler.put_schedule(s, TestHelper.schedule("x", overlap_policy: {:queue, 0}))

    assert {:error, :invalid_spec} =
             Scheduler.put_schedule(s, TestHelper.schedule("x", overlap_policy: {:queue, -2}))

    assert {:error, :invalid_schedule} =
             Scheduler.put_schedule(s, TestHelper.schedule("x", overlap_policy: {:queue, "two"}))

    assert {:error, :invalid_schedule} =
             Scheduler.put_schedule(s, TestHelper.schedule("x", occurrence_ttl_ms: 0))
  end

  # ── S2 tick admits due slots through trigger ──────────────────────

  test "S2: tick admits due slots, records decisions and advances the watermark" do
    ctx = TestHelper.memory(max_availability_gap_ms: 600_000)
    s = ctx.scheduler
    TestHelper.create!(s, "every-minute", spec: {:cron, "* * * * *"})

    results = Scheduler.tick(s, now: minute(3))
    assert %{admitted: 3, backlog: 0} = results["every-minute"]

    payloads = TestHelper.payloads(ctx.store, "scheduler/every-minute", "slot_decided")
    assert length(payloads) == 3
    assert Enum.all?(payloads, &(&1["decision"] == "admitted" and &1["origin"] == "live"))

    tick_records = TestHelper.payloads(ctx.store, "scheduler/every-minute", "tick_recorded")
    assert List.last(tick_records)["last_recorded"] == minute(3)
    assert List.last(tick_records)["unsettled_count"] == 3

    # a second tick at the same now is a no-op: occurrence ids are stable
    assert %{"every-minute" => %{admitted: 0}} = Scheduler.tick(s, now: minute(3))
    {:ok, st} = Scheduler.status(s, "every-minute")
    assert {st.watermark, st.unsettled} == {minute(3), 3}
  end

  test "S3: one-shot at-spec admits exactly once" do
    ctx = TestHelper.memory()
    s = ctx.scheduler
    TestHelper.create!(ctx.scheduler, "once", spec: {:at, minute(2)})

    assert %{"once" => %{admitted: 1}} = Scheduler.tick(s, now: minute(2))
    assert %{"once" => %{admitted: 0, backlog: 0}} = Scheduler.tick(s, now: minute(5))
  end

  # ── S4 misfire: offline catch-up vs live under the boundary ────────

  test "S4: a long gap classifies pre-boundary slots as offline catch-up", ctx do
    s = ctx.scheduler

    # creation is the last recorded tick; after a gap the boundary is `now`
    TestHelper.create!(s, "down", spec: {:cron, "* * * * *"}, overlap_policy: :skip)

    results = Scheduler.tick(s, now: minute(10))
    decision = results["down"]
    assert decision.backlog == 2
    assert decision.skipped == 8

    skipped = TestHelper.payloads(ctx.store, "scheduler/down", "slot_decided")
    assert Enum.all?(skipped, &(&1["decision"] == "skipped" and &1["reason"] == "offline_catch_up"))
    # watermark advances only over evaluated slots
    {:ok, st} = Scheduler.status(s, "down")
    assert st.watermark == minute(8)
  end

  test "S5: offline catch-up slots admit under queue(n) bound and queue-fill the rest" do
    ctx = TestHelper.memory(max_slots_per_tick: 10)
    s = ctx.scheduler
    TestHelper.create!(s, "busy", spec: {:cron, "* * * * *"}, overlap_policy: {:queue, 2})

    # an 11-minute silence exceeds max_availability_gap_ms (60s): every
    # pending slot classifies offline catch-up; queue(2) admits two and the
    # evaluated rest queue-fill, one slot stays backlog
    results = Scheduler.tick(s, now: minute(11))
    assert %{"busy" => %{admitted: 2, skipped: 8, backlog: 1}} = results

    admitted =
      ctx.store
      |> TestHelper.payloads("scheduler/busy", "slot_decided")
      |> Enum.filter(&(&1["decision"] == "admitted"))

    assert length(admitted) == 2
    assert Enum.all?(admitted, &(&1["origin"] == "offline_catch_up"))
  end

  test "S6: overlap policies skip/replace/queue are recorded" do
    # max_availability_gap_ms = 10min keeps boundary = creation instant, so
    # all four due slots classify as live and exercise the overlap policies
    ctx = TestHelper.memory(max_availability_gap_ms: 600_000)
    s = ctx.scheduler
    TestHelper.create!(s, "sk", spec: {:cron, "* * * * *"}, overlap_policy: :skip)
    TestHelper.create!(s, "rp", spec: {:cron, "* * * * *"}, overlap_policy: :replace)
    TestHelper.create!(s, "qu", spec: {:cron, "* * * * *"}, overlap_policy: {:queue, 2})

    results = Scheduler.tick(s, now: minute(4))
    assert %{"sk" => %{admitted: 1, skipped: 3}} = results
    assert %{"rp" => %{admitted: 1, replaced: 3}} = results
    assert %{"qu" => %{admitted: 2, skipped: 2}} = results

    rp = TestHelper.payloads(ctx.store, "scheduler/rp", "slot_decided")
    assert Enum.count(rp, &(&1["decision"] == "replaced")) == 3
    qu = TestHelper.payloads(ctx.store, "scheduler/qu", "slot_decided")
    assert Enum.count(qu, &(&1["decision"] == "skipped" and &1["reason"] == "queue_full")) == 2
  end

  # ── S7 restart restores trigger state ─────────────────────────────

  test "S7: restart restores watermark and unsettled; no duplicate admission", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "persist", spec: {:cron, "* * * * *"})
    assert %{"persist" => %{admitted: 3}} = Scheduler.tick(s, now: minute(3))

    # a fresh Scheduler over the same store simulates a host restart
    {:ok, s2} =
      Scheduler.new(
        store: ctx.store,
        clock: :system,
        oban: :x,
        max_slots_per_tick: 8,
        max_availability_gap_ms: 60_000
      )

    # the restart's availability gap exceeds max_availability_gap_ms, so the
    # boundary is `now`: both due slots are offline catch-up; queue(4) has
    # room for one (3 already unsettled), the other is skipped{queue_full}
    assert %{"persist" => %{admitted: 1, skipped: 1}} = Scheduler.tick(s2, now: minute(5))
    admitted = TestHelper.payloads(ctx.store, "scheduler/persist", "slot_decided")
    ids = for %{"decision" => "admitted", "id" => id} <- admitted, do: id
    assert length(ids) == length(Enum.uniq(ids))
    {:ok, st} = Scheduler.status(s2, "persist")
    assert {st.unsettled, st.watermark} == {4, minute(5)}
  end

  # ── S8 contended under CAS ─────────────────────────────────────────

  test "S8: sequential ticks restore the advanced watermark", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "race", spec: {:cron, "* * * * *"})
    assert %{"race" => %{admitted: 2}} = Scheduler.tick(s, now: minute(2))
    assert %{"race" => %{admitted: 1}} = Scheduler.tick(s, now: minute(3))
    # This is a sequential watermark scenario; S21 exercises a real CAS loss.
    {:ok, st} = Scheduler.status(s, "race")
    assert {st.watermark, st.unsettled} == {minute(3), 3}
  end

  # ── S9 boundary edges ──────────────────────────────────────────────

  test "S9: slot exactly at now is admitted; slot below watermark is not re-admitted", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "edge", spec: {:cron, "* * * * *"})

    results = Scheduler.tick(s, now: minute(1))
    assert %{admitted: 1} = results["edge"]
    results2 = Scheduler.tick(s, now: minute(2) - 1)
    assert %{admitted: 0} = results2["edge"]
    results3 = Scheduler.tick(s, now: minute(2))
    assert %{admitted: 1} = results3["edge"]
  end

  # ── S10 DST transitions (America/New_York, real 2026 dates) ────────

  test "S10: DST fall-back records first-UTC-wins and skipped{ambiguous}" do
    ctx = TestHelper.memory(timezone_database: Tz.TimeZoneDatabase)
    s = ctx.scheduler

    # every Nov 1 01:30 occurs twice in America/New_York (EDT then EST);
    # 2025's Nov 1 slot and 2026's ambiguous Nov 1 slot lie inside (epoch, now]
    TestHelper.create!(
      s,
      "dst",
      spec: {:cron, "30 1 1 11 *"},
      timezone: "America/New_York"
    )

    # now = 2026-11-01 08:00 UTC (both matches of both years elapsed)
    now_ms = 1_793_520_000_000

    # 2025's fall-back was Nov 2, so its Nov 1 slot is ordinary; only the
    # 2026 slot has a second ambiguous match
    results = Scheduler.tick(s, now: now_ms)
    decision = results["dst"]
    assert decision.admitted == 2
    assert decision.skipped == 1

    records = TestHelper.payloads(ctx.store, "scheduler/dst", "slot_decided")
    assert Enum.count(records, &(&1["decision"] == "admitted")) == 2
    assert Enum.count(records, &(&1["decision"] == "skipped" and &1["reason"] == "ambiguous")) == 1
  end

  test "S11: DST spring-forward gap produces no match for the missing slot" do
    ctx = TestHelper.memory(timezone_database: Tz.TimeZoneDatabase)
    s = ctx.scheduler

    # Mar 8 02:30 is missing in 2026 (spring forward) but real in 2025;
    # inside (epoch, now] exactly one slot realizes
    TestHelper.create!(
      s,
      "gap",
      spec: {:cron, "30 2 8 3 *"},
      timezone: "America/New_York"
    )

    # now = 2026-03-08 08:00 UTC, after the 2026 transition
    now_ms = 1_772_956_800_000
    results = Scheduler.tick(s, now: now_ms)
    decision = results["gap"]
    assert decision.admitted == 1
    assert decision.skipped == 0
    assert decision.backlog == 0
  end

  test "S12: non-UTC evaluation without a tz database refuses at definition" do
    ctx = TestHelper.memory()
    s = ctx.scheduler

    assert {:error, :invalid_spec} =
             Scheduler.put_schedule(
               s,
               TestHelper.schedule("tz", spec: {:cron, "0 9 * * *"}, timezone: "America/New_York")
             )
  end

  # ── S13 slots unit behavior ────────────────────────────────────────

  test "S13: Slots.due bounds, orders and maps gap/ambiguous" do
    {:ok, parsed} = Slots.parse_cron("* * * * *")
    assert {:error, :invalid_spec} = Slots.parse_cron("@reboot")
    assert {:error, :invalid_spec} = Slots.parse_cron("0 0 * * * *")

    db = Calendar.UTCOnlyTimeZoneDatabase
    {:ok, emissions, backlog} = Slots.due({:cron, parsed}, "Etc/UTC", db, minute(0), minute(10), 4)
    assert length(emissions) == 4
    assert backlog == 6
    assert emissions == Enum.sort(emissions)
    assert Enum.all?(emissions, &match?({_, :win}, &1))

    # New York ambiguous slot 2026-11-01 01:30: two instants, first wins
    {:ok, ny} = Slots.parse_cron("30 1 1 11 *")

    {:ok, emissions, _} =
      Slots.due(
        {:cron, ny},
        "America/New_York",
        Tz.TimeZoneDatabase,
        1_793_491_200_000,
        1_793_520_000_000,
        10
      )

    assert [{u1, :win}, {u2, :ambiguous}] = emissions
    assert u1 < u2

    # the 2026 gap slot produces nothing
    {:ok, gap} = Slots.parse_cron("30 2 8 3 *")

    {:ok, [], 0} =
      Slots.due(
        {:cron, gap},
        "America/New_York",
        Tz.TimeZoneDatabase,
        1_772_928_000_000,
        1_772_956_800_000,
        10
      )
  end

  # ── review regressions ────────────────────────────────────────────

  # Commit raw scheduler records at the current head, simulating an effect a
  # racing caller already committed.
  defp inject!(store, stream, specs) do
    {:ok, head} = Store.read(store, :head, [stream])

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

  defp utc_ms(date, time) do
    NaiveDateTime.new!(date, time)
    |> NaiveDateTime.diff(~N[1970-01-01 00:00:00], :millisecond)
  end

  defp conflict_store(mem_store) do
    opts = elem(mem_store, 1)

    {ConflictStore,
     opts
     |> Map.take([:fold, :limits, :visibility])
     |> Map.put(:inner, {Memory, opts})}
  end

  defp arm_conflict(stream) do
    :persistent_term.put({ConflictStore, :armed}, true)
    :persistent_term.put({ConflictStore, :stream}, stream)
  end

  test "S14: fall-back backlog evaluates in UTC order — no due instant skipped", _ctx do
    ctx = TestHelper.memory(timezone_database: Tz.TimeZoneDatabase, max_slots_per_tick: 2)
    s = ctx.scheduler

    TestHelper.create!(
      s,
      "dst-order",
      spec: {:cron, "30,45 1 1 11 *"},
      timezone: "America/New_York"
    )

    now_ms = 1_793_520_000_000

    # UTC order interleaves the two years' slots differently than wall-clock
    # order: the 2026-11-01 01:45 first match (05:45Z) precedes the 01:30
    # second match (06:30Z). Four bounded ticks must still admit every :win.
    for _ <- 1..4, do: Scheduler.tick(s, now: now_ms)

    ids = admitted_ids(ctx.store, "dst-order")
    assert length(ids) == 4

    instants =
      for id <- ids,
          [_gen, instant, _sid] <- [String.split(id, ":")],
          do: String.to_integer(instant)

    expected = [
      utc_ms(~D[2025-11-01], ~T[05:30:00]),
      utc_ms(~D[2025-11-01], ~T[05:45:00]),
      utc_ms(~D[2026-11-01], ~T[05:30:00]),
      utc_ms(~D[2026-11-01], ~T[05:45:00])
    ]

    assert Enum.sort(instants) == Enum.sort(expected)

    ambiguous =
      ctx.store
      |> TestHelper.payloads("scheduler/dst-order", "slot_decided")
      |> Enum.count(&(&1["decision"] == "skipped" and &1["reason"] == "ambiguous"))

    assert ambiguous == 2
  end

  test "S15: bounded-tick backlog stays live — boundary tracks evaluation coverage", _ctx do
    ctx = TestHelper.memory(max_slots_per_tick: 2, max_availability_gap_ms: 600_000)
    s = ctx.scheduler
    TestHelper.create!(s, "backlog", spec: {:cron, "* * * * *"}, overlap_policy: {:queue, 8})

    assert %{"backlog" => %{admitted: 2, backlog: 2}} = Scheduler.tick(s, now: minute(4))
    assert %{"backlog" => %{admitted: 2, backlog: 1}} = Scheduler.tick(s, now: minute(5))

    admitted =
      ctx.store
      |> TestHelper.payloads("scheduler/backlog", "slot_decided")
      |> Enum.filter(&(&1["decision"] == "admitted"))

    assert length(admitted) == 4
    # the truncated backlog was due during proven availability: every slot
    # classifies live, never offline catch-up
    assert Enum.all?(admitted, &(&1["origin"] == "live"))
  end

  test "S16: tick_recorded stays within max_record_bytes at max unsettled", _ctx do
    ctx =
      TestHelper.memory(
        limits: %{max_record_bytes: 1_024, max_batch_size: 256, max_checkpoint_bytes: 10_000},
        max_slots_per_tick: 64,
        max_unsettled_per_schedule: 64,
        max_availability_gap_ms: 600_000
      )

    s = ctx.scheduler
    TestHelper.create!(s, "fat", spec: {:cron, "* * * * *"}, overlap_policy: {:queue, 64})

    assert %{"fat" => %{admitted: 64}} = Scheduler.tick(s, now: minute(64))
    assert %{"fat" => %{admitted: 0, skipped: 1}} = Scheduler.tick(s, now: minute(65))

    raw =
      ctx.store
      |> TestHelper.rows("scheduler/fat")
      |> Enum.filter(&(&1.kind == "tick_recorded"))
      |> List.last()
      |> Map.get(:payload)

    assert byte_size(raw) < 512
    decoded = Jason.decode!(raw)
    assert decoded["unsettled_count"] == 64
    refute Map.has_key?(decoded, "unsettled")
  end

  test "S17: delete releases an unsettled set larger than max_batch_size", _ctx do
    ctx =
      TestHelper.memory(
        limits: %{max_record_bytes: 4_096, max_batch_size: 16, max_checkpoint_bytes: 10_000},
        max_slots_per_tick: 4,
        max_unsettled_per_schedule: 24,
        max_availability_gap_ms: 600_000
      )

    s = ctx.scheduler
    TestHelper.create!(s, "busy", spec: {:cron, "* * * * *"}, overlap_policy: {:queue, 24})

    for n <- [4, 8, 12, 16, 20, 24] do
      assert %{"busy" => %{admitted: 4}} = Scheduler.tick(s, now: minute(n))
    end

    assert {:ok, %{control: :deleted, released: 24}} = Scheduler.delete(s, "busy")

    settled = TestHelper.payloads(ctx.store, "scheduler/busy", "occurrence_settled")
    assert length(settled) == 24
    assert Enum.all?(settled, &(&1["kind"] == "released" and &1["via"] == "deleted"))
    assert "schedule_deleted" in TestHelper.kinds_in(ctx.store, "scheduler/busy")
    assert {:ok, %{state: :deleted, unsettled: 0}} = Scheduler.status(s, "busy")
  end

  test "S18: dispatch backoff may not carry reserved identity keys", _ctx do
    s = TestHelper.memory().scheduler

    for backoff <- [
          %{"job_key" => "x"},
          %{"queue" => "x"},
          %{"v" => 2},
          %{:job_key => "x"},
          %{"ok" => 1, "job_key" => "x"}
        ] do
      assert {:error, :invalid_schedule} =
               Scheduler.put_schedule(
                 s,
                 TestHelper.schedule("reserved", dispatch: {"q", 3, backoff})
               )
    end

    assert {:ok, _} =
             Scheduler.put_schedule(
               s,
               TestHelper.schedule("reserved-ok", dispatch: {"q", 3, %{"backoff_ms" => 5}})
             )
  end

  test "S19: a stale dispatch record cannot resurrect a settled occurrence", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "sticky", spec: {:cron, "* * * * *"})
    assert %{"sticky" => %{admitted: 1}} = Scheduler.tick(s, now: minute(1))

    [id] = admitted_ids(ctx.store, "sticky")
    stream = "scheduler/sticky"

    # the terminal record commits first; the stale dispatch lands after it
    inject!(ctx.store, stream, [
      {"occurrence_settled", Record.settled_payload(id, :acknowledged, :completed, minute(2))}
    ])

    inject!(ctx.store, stream, [
      {"occurrence_dispatch", Record.dispatch_record_payload(id, "dispatched", 999, nil)}
    ])

    assert {:ok, %{unsettled: 0}} = Scheduler.status(s, "sticky")
  end

  test "S20: a fenced effect append loses to a concurrent terminal commit", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "fence", spec: {:cron, "* * * * *"}, occurrence_ttl_ms: 1)
    assert %{"fence" => %{admitted: 1}} = Scheduler.tick(s, now: minute(1))

    [id] = admitted_ids(ctx.store, "fence")
    stream = "scheduler/fence"

    # pause the next :append inside reap's fenced effect append
    assert :ok = Memory.fault(ctx.store, :append, {:pause, :fence_race})
    assert %{"fence" => %{refused: :store_indeterminate}} = Scheduler.reap(s, now: minute(2))

    # a competing settlement commits while the effect append is held
    inject!(ctx.store, stream, [
      {"occurrence_settled", Record.settled_payload(id, :acknowledged, :completed, minute(2))}
    ])

    # releasing the held append hits the moved head: conflict, nothing written
    assert {:conflict, _} = Memory.release(ctx.store, :fence_race)

    assert TestHelper.payloads(ctx.store, stream, "occurrence_expired") == []
    assert {:ok, %{unsettled: 0}} = Scheduler.status(s, "fence")
  end

  test "S21: a real CAS conflict maps to :contended and the loser changes nothing", ctx do
    store = conflict_store(ctx.store)
    s = TestHelper.scheduler(store, ctx.clock)
    TestHelper.create!(s, "cas-race", spec: {:cron, "* * * * *"})

    arm_conflict("scheduler/cas-race")

    on_exit(fn ->
      :persistent_term.erase({ConflictStore, :armed})
      :persistent_term.erase({ConflictStore, :stream})
    end)

    assert %{"cas-race" => %{contended: true, admitted: 0}} =
             Scheduler.tick(s, now: minute(2))

    # the losing tick committed nothing: no slot decisions, watermark intact
    assert TestHelper.payloads(ctx.store, "scheduler/cas-race", "slot_decided") == []
    {:ok, st} = Scheduler.status(s, "cas-race")
    assert st.watermark == TestHelper.epoch()
  end

  test "S22: an unavailable or unreadable index fails closed", ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "idx", spec: {:cron, "* * * * *"})

    assert :ok = Memory.fault(ctx.store, :head, :unavailable)
    assert {:error, :store_unavailable} = Scheduler.tick(s, now: minute(1))

    # faults are one-shot: re-arm for reap
    assert :ok = Memory.fault(ctx.store, :head, :unavailable)
    assert {:error, :store_unavailable} = Scheduler.reap(s, now: minute(1))

    assert :ok = Memory.fault(ctx.store, :head, :malformed)
    assert {:error, :watermark_invalid} = Scheduler.tick(s, now: minute(1))
  end

  test "S31: malformed schedule heads refuse per schedule and malformed pages are unreadable",
       ctx do
    s = ctx.scheduler
    TestHelper.create!(s, "corrupt-head", spec: {:cron, "* * * * *"})
    TestHelper.create!(s, "healthy", spec: {:cron, "* * * * *"})
    assert :ok = Memory.corrupt(ctx.store, :heads, "scheduler/corrupt-head", %{revision: "bad"})

    assert %{"corrupt-head" => %{refused: :watermark_invalid}, "healthy" => %{}} =
             Scheduler.tick(s, now: minute(0))

    assert %{"corrupt-head" => %{refused: :watermark_invalid}, "healthy" => %{}} =
             Scheduler.reap(s, now: minute(0))

    assert :ok = Memory.fault(ctx.store, :read, :malformed)

    assert {:error, :unreadable} =
             Elzoo.Scheduler.Ledger.load(ctx.store, "scheduler/healthy", s.fold, s.limits)
  end

  test "S23: telemetry emits bounded tick/admission/expiry/dispatch-failure events", ctx do
    s = ctx.scheduler
    events = [:tick, :admitted, :dispatch_error, :expired]

    for event <- events do
      :telemetry.attach(
        {__MODULE__, event},
        [:elzoo, :scheduler, event],
        fn e, m, meta, _ -> send(self(), {:tlm, e, m, meta}) end,
        nil
      )
    end

    on_exit(fn ->
      for event <- events, do: :telemetry.detach({__MODULE__, event})
    end)

    TestHelper.create!(s, "tlm", spec: {:cron, "* * * * *"}, occurrence_ttl_ms: 1)
    assert %{"tlm" => %{admitted: 1, dispatch_errors: 1}} = Scheduler.tick(s, now: minute(1))
    assert %{"tlm" => %{expired: 1}} = Scheduler.reap(s, now: minute(2))

    assert_received {:tlm, [:elzoo, :scheduler, :tick], %{count: 1}, tick_meta}
    assert tick_meta.schedule_id == "tlm" and tick_meta.admitted == 1

    assert_received {:tlm, [:elzoo, :scheduler, :admitted], _, adm_meta}
    assert is_binary(adm_meta.occurrence) and adm_meta.origin == :live

    assert_received {:tlm, [:elzoo, :scheduler, :dispatch_error], _, err_meta}
    assert is_binary(err_meta.occurrence)

    assert_received {:tlm, [:elzoo, :scheduler, :expired], _, exp_meta}
    assert is_binary(exp_meta.occurrence)

    # bounded metadata only — no schedule payload, worker args or backoff
    for meta <- [tick_meta, adm_meta, err_meta, exp_meta] do
      refute Enum.any?(Map.keys(meta), &(&1 in [:args, :backoff, :payload, :spec, :dispatch]))
    end
  end

  test "S24: redefine supersedes an unsettled set larger than max_batch_size", _ctx do
    ctx =
      TestHelper.memory(
        limits: %{max_record_bytes: 4_096, max_batch_size: 16, max_checkpoint_bytes: 10_000},
        max_slots_per_tick: 4,
        max_unsettled_per_schedule: 24,
        max_availability_gap_ms: 600_000
      )

    s = ctx.scheduler
    TestHelper.create!(s, "redef", spec: {:cron, "* * * * *"}, overlap_policy: {:queue, 24})

    for n <- [4, 8, 12, 16, 20, 24] do
      assert %{"redef" => %{admitted: 4}} = Scheduler.tick(s, now: minute(n))
    end

    assert {:ok, %{redefined: "redef", generation: {1, 2}}} =
             Scheduler.put_schedule(
               s,
               TestHelper.schedule("redef", generation: 2, spec: {:cron, "*/2 * * * *"})
             )

    assert length(TestHelper.payloads(ctx.store, "scheduler/redef", "occurrence_redefined")) ==
             24

    {:ok, st} = Scheduler.status(s, "redef")
    assert st.generation == 2 and st.unsettled == 0
  end

  test "S25: a concurrent definition cannot be overwritten by a stale redefine", ctx do
    alias Elzoo.Scheduler.HookedStore
    s = %{ctx.scheduler | store: HookedStore.wrap(ctx.store)}
    TestHelper.create!(s, "generation-race")

    HookedStore.before_append(fn stream, rows ->
      if stream == "scheduler/generation-race" and hd(rows).kind == "schedule_defined" do
        HookedStore.clear()

        assert {:ok, _} =
                 Scheduler.put_schedule(
                   ctx.scheduler,
                   TestHelper.schedule("generation-race", generation: 3)
                 )
      end
    end)

    assert {:error, :contended} =
             Scheduler.put_schedule(s, TestHelper.schedule("generation-race", generation: 2))

    assert {:ok, %{generation: 3}} = Scheduler.get(s, "generation-race")
  end

  test "S26: delete never commits over a concurrent admission", ctx do
    alias Elzoo.Scheduler.HookedStore
    s = %{ctx.scheduler | store: HookedStore.wrap(ctx.store)}
    TestHelper.create!(s, "delete-race")

    HookedStore.before_append(fn stream, rows ->
      if stream == "scheduler/delete-race" and hd(rows).kind == "schedule_deleted" do
        HookedStore.clear()
        assert %{"delete-race" => %{admitted: 1}} = Scheduler.tick(ctx.scheduler, now: minute(1))
      end
    end)

    assert {:error, :contended} = Scheduler.delete(s, "delete-race")
    assert {:ok, %{state: :active, unsettled: 1}} = Scheduler.status(s, "delete-race")
    assert {:ok, %{control: :deleted, released: 1}} = Scheduler.delete(s, "delete-race")
  end

  test "S27: failed index retirement is visible and delete retries it", ctx do
    alias Elzoo.Scheduler.HookedStore
    s = %{ctx.scheduler | store: HookedStore.wrap(ctx.store)}
    TestHelper.create!(s, "retire-race")

    HookedStore.before_append(fn stream, _ ->
      if stream == "scheduler" do
        HookedStore.clear()
        :ok = Memory.fault(ctx.store, :append, :unavailable)
      end
    end)

    assert {:error, :store_indeterminate} = Scheduler.delete(s, "retire-race")
    assert {:ok, %{state: :deleted}} = Scheduler.status(s, "retire-race")
    assert {:ok, %{control: :deleted}} = Scheduler.delete(s, "retire-race")
    assert {:ok, []} = Scheduler.list(s)
  end

  test "S29: backlog caps at 1000 and a future ambiguous match never hides a due win" do
    {:ok, every_minute} = Slots.parse_cron("* * * * *")

    assert {:ok, [_], 1_000} =
             Slots.due(
               {:cron, every_minute},
               "Etc/UTC",
               Calendar.UTCOnlyTimeZoneDatabase,
               minute(0),
               minute(1_005),
               1
             )

    {:ok, fall_back} = Slots.parse_cron("30-31 1 1 11 *")
    first = utc_ms(~D[2026-11-01], ~T[05:30:00])
    second = utc_ms(~D[2026-11-01], ~T[05:31:00])

    assert {:ok, [{^first, :win}, {^second, :win}], 0} =
             Slots.due(
               {:cron, fall_back},
               "America/New_York",
               Tz.TimeZoneDatabase,
               first - 1,
               second,
               2
             )
  end

  test "S30: long-outage scans have bounded lookahead and preserve recovery prefixes" do
    {:ok, parsed} = Slots.parse_cron("* * * * *")
    first = utc_ms(~D[2026-01-01], ~T[00:00:00])

    for days <- [30, 300] do
      Process.put(:scheduler_wall_lookups, 0)
      now = first + days * 86_400_000

      assert {:ok, emissions, 1_000} =
               Slots.due({:cron, parsed}, "America/New_York", SchedulerCountingZone, first, now, 8)

      assert emissions == for(n <- 1..8, do: {first + n * @minute, :win})
      assert Process.get(:scheduler_wall_lookups) < 6_000

      watermark = emissions |> List.last() |> elem(0)
      Process.put(:scheduler_wall_lookups, 0)

      assert {:ok, next, 1_000} =
               Slots.due(
                 {:cron, parsed},
                 "America/New_York",
                 SchedulerCountingZone,
                 watermark,
                 now,
                 8
               )

      assert next == for(n <- 9..16, do: {first + n * @minute, :win})
      assert Process.get(:scheduler_wall_lookups) < 6_000
    end
  end

  test "S28: construction refuses missing and malformed Oban references", ctx do
    for oban <- [nil, false, {1, 2, 3}, {:via, nil, :name}] do
      assert {:error, {:invalid, :oban}} =
               Scheduler.new(store: ctx.store, clock: :system, oban: oban)
    end
  end

  test "S31: create samples clock once so an advancing clock never loses a one-shot at-spec" do
    # Clock advances by 5_000 ms on each read: if create read the clock twice,
    # instant = epoch + 1_000 would validate > epoch on read 1 and be buried
    # beneath watermark = epoch + 5_000 on read 2.
    counter = :counters.new(1, [])

    advancing_clock = fn ->
      n = :counters.get(counter, 1)
      :counters.add(counter, 1, 1)
      TestHelper.epoch() + n * 5_000
    end

    {:ok, mem} = Memory.start_link(fold: TestHelper.fold(), limits: TestHelper.limits())
    store = Memory.store(mem)

    {:ok, s} =
      Scheduler.new(
        store: store,
        clock: advancing_clock,
        oban: :no_oban,
        timezone_database: Calendar.UTCOnlyTimeZoneDatabase
      )

    instant = TestHelper.epoch() + 1_000

    assert {:ok, _} =
             Scheduler.put_schedule(s, TestHelper.schedule("tight-at", spec: {:at, instant}))

    assert %{"tight-at" => %{admitted: 1}} = Scheduler.tick(s, now: instant)
  end

  test "S32: redefine and delete commit definition/deletion and occurrence updates in one atomic batch",
       ctx do
    alias Elzoo.Scheduler.HookedStore
    parent = self()
    s = %{ctx.scheduler | store: HookedStore.wrap(ctx.store)}
    TestHelper.create!(s, "atomic-ops", overlap_policy: {:queue, 4})
    assert %{"atomic-ops" => %{admitted: 3}} = Scheduler.tick(s, now: minute(3))

    HookedStore.before_append(fn stream, rows ->
      if stream == "scheduler/atomic-ops" do
        send(parent, {:batch, Enum.map(rows, & &1.kind)})
      end
    end)

    assert {:ok, %{redefined: "atomic-ops", superseded: [_, _, _], audit_complete: true}} =
             Scheduler.put_schedule(
               s,
               TestHelper.schedule("atomic-ops", generation: 2, overlap_policy: {:queue, 4})
             )

    assert_received {:batch,
                     [
                       "schedule_defined",
                       "occurrence_redefined",
                       "occurrence_redefined",
                       "occurrence_redefined"
                     ]}

    refute_received {:batch, _}

    HookedStore.clear()
    assert %{"atomic-ops" => %{admitted: 2}} = Scheduler.tick(s, now: minute(5))

    HookedStore.before_append(fn stream, rows ->
      if stream == "scheduler/atomic-ops" do
        send(parent, {:batch, Enum.map(rows, & &1.kind)})
      end
    end)

    assert {:ok, %{control: :deleted, released: 2}} = Scheduler.delete(s, "atomic-ops")
    assert_received {:batch, ["schedule_deleted", "occurrence_settled", "occurrence_settled"]}
    refute_received {:batch, _}
  end

  test "Wave 4: multi-batch redefine still succeeds if a concurrent write advances the stream between batch 1 and batch 2",
       ctx do
    alias Elzoo.Scheduler.HookedStore
    # Use a small max_batch_size (3) so redefining 4 unsettled occurrences splits across
    # batch 1 ([schedule_defined, redefined#1, redefined#2]) and batch 2 ([redefined#3, redefined#4]).
    limits = %{TestHelper.limits() | max_batch_size: 3}

    mem =
      start_supervised!(
        {Elzoo.DurableLog.Memory, fold: TestHelper.fold(), limits: limits},
        id: :redefine_tail_mem
      )

    inner = Elzoo.DurableLog.Memory.store(mem)
    hooked = HookedStore.wrap(inner)

    {:ok, s} =
      Scheduler.new(
        store: hooked,
        oban: ctx.scheduler.oban,
        clock: fn -> TestHelper.epoch() end,
        timezone_database: Calendar.UTCOnlyTimeZoneDatabase,
        max_slots_per_tick: 1
      )

    on_exit(fn -> HookedStore.clear() end)

    assert {:ok, _} =
             Scheduler.put_schedule(
               s,
               TestHelper.schedule("split-redef",
                 generation: 1,
                 overlap_policy: {:queue, 5},
                 catchup: :all
               )
             )

    for m <- 1..4 do
      assert %{"split-redef" => %{admitted: 1}} = Scheduler.tick(s, now: minute(m))
    end

    # Right before batch 2 appends, simulate a concurrent tick/control write advancing the stream head.
    parent = self()
    counter = :atomics.new(1, [])

    HookedStore.before_append(fn stream, rows ->
      if stream == "scheduler/split-redef" do
        n = :atomics.add_get(counter, 1, 1)
        send(parent, {:redef_batch, n, Enum.map(rows, & &1.kind)})

        if n == 2 do
          # Advance the stream head by 1 record before batch 2 executes so batch 2 hits {:conflict, _}.
          {:ok, head} = Elzoo.DurableLog.Memory.head(inner, stream)

          {:ok, competing, _} =
            Elzoo.Scheduler.Record.records(
              stream,
              head.revision,
              [{"schedule_paused", Elzoo.Scheduler.Record.control_payload(TestHelper.epoch())}],
              TestHelper.fold(),
              limits
            )

          {:committed, _} =
            Elzoo.DurableLog.Memory.append(inner, stream, head.revision, competing, [])
        end
      end
    end)

    assert {:ok,
            %{
              redefined: "split-redef",
              generation: {1, 2},
              superseded: [_, _, _, _],
              audit_complete: true
            }} =
             Scheduler.put_schedule(
               s,
               TestHelper.schedule("split-redef", generation: 2, overlap_policy: {:queue, 5})
             )

    assert_received {:redef_batch, 1,
                     ["schedule_defined", "occurrence_redefined", "occurrence_redefined"]}

    assert_received {:redef_batch, 2, ["occurrence_redefined", "occurrence_redefined"]}
    # Batch 2 retried at the refreshed head revision and committed the remaining audit rows!
    assert_received {:redef_batch, 3, ["occurrence_redefined", "occurrence_redefined"]}
  end

  test "S33: a failing audit tail keeps the committed redefinition and reports audit_complete: false",
       ctx do
    alias Elzoo.Scheduler.HookedStore
    # max_batch_size 3: batch 1 is [schedule_defined, redefined#1, redefined#2], the tail
    # [redefined#3, redefined#4] is best-effort audit.
    limits = %{TestHelper.limits() | max_batch_size: 3}

    mem =
      start_supervised!(
        {Elzoo.DurableLog.Memory, fold: TestHelper.fold(), limits: limits},
        id: :redefine_tail_fail_mem
      )

    inner = Elzoo.DurableLog.Memory.store(mem)

    {:ok, s} =
      Scheduler.new(
        store: HookedStore.wrap(inner),
        oban: ctx.scheduler.oban,
        clock: fn -> TestHelper.epoch() end,
        timezone_database: Calendar.UTCOnlyTimeZoneDatabase,
        max_slots_per_tick: 1
      )

    on_exit(fn -> HookedStore.clear() end)

    assert {:ok, _} =
             Scheduler.put_schedule(
               s,
               TestHelper.schedule("tail-fail", overlap_policy: {:queue, 5}, catchup: :all)
             )

    for m <- 1..4 do
      assert %{"tail-fail" => %{admitted: 1}} = Scheduler.tick(s, now: minute(m))
    end

    parent = self()
    counter = :atomics.new(1, [])

    # The tail's first chunk is lost: its append is answered indeterminate.
    HookedStore.before_append(fn stream, rows ->
      if stream == "scheduler/tail-fail" do
        n = :atomics.add_get(counter, 1, 1)
        send(parent, {:redef_batch, n, Enum.map(rows, & &1.kind)})
        if n == 2, do: :ok = Elzoo.DurableLog.Memory.fault(inner, :append, :unavailable)
      end
    end)

    {:ok, before} = Elzoo.DurableLog.Memory.head(inner, "scheduler/tail-fail")

    assert {:ok,
            %{
              redefined: "tail-fail",
              generation: {1, 2},
              superseded: [_, _, _, _],
              audit_complete: false,
              revision: revision
            }} =
             Scheduler.put_schedule(
               s,
               TestHelper.schedule("tail-fail", generation: 2, overlap_policy: {:queue, 5})
             )

    assert_received {:redef_batch, 1,
                     ["schedule_defined", "occurrence_redefined", "occurrence_redefined"]}

    assert_received {:redef_batch, 2, ["occurrence_redefined", "occurrence_redefined"]}
    refute_received {:redef_batch, 3, _}
    HookedStore.clear()

    # The reply names the revision of batch 1, the last batch this call committed.
    assert revision == before.revision + 3
    {:ok, head} = Elzoo.DurableLog.Memory.head(inner, "scheduler/tail-fail")
    assert head.revision == revision
    assert length(TestHelper.payloads(inner, "scheduler/tail-fail", "occurrence_redefined")) == 2

    # The redefinition holds: generation 2 is current and every older-generation
    # occurrence is projected redefined, also those without an audit row.
    assert {:ok, %{generation: 2}} = Scheduler.get(s, "tail-fail")
    assert {:ok, status} = Scheduler.status(s, "tail-fail")
    assert status.unsettled == 0
  end

  # A rival write lands before each listed tail attempt (counted from 2, the
  # first tail chunk); `fail_at` turns that attempt into an indeterminate append.
  defp tail_rivalry(ctx, id, rival_attempts, fail_at) do
    alias Elzoo.Scheduler.HookedStore
    limits = %{TestHelper.limits() | max_batch_size: 3}

    mem =
      start_supervised!(
        {Elzoo.DurableLog.Memory, fold: TestHelper.fold(), limits: limits},
        id: {:tail_rivalry, id}
      )

    inner = Elzoo.DurableLog.Memory.store(mem)

    {:ok, s} =
      Scheduler.new(
        store: HookedStore.wrap(inner),
        oban: ctx.scheduler.oban,
        clock: fn -> TestHelper.epoch() end,
        timezone_database: Calendar.UTCOnlyTimeZoneDatabase,
        max_slots_per_tick: 1
      )

    on_exit(fn -> HookedStore.clear() end)
    stream = "scheduler/" <> id

    assert {:ok, _} =
             Scheduler.put_schedule(
               s,
               TestHelper.schedule(id, overlap_policy: {:queue, 5}, catchup: :all)
             )

    for m <- 1..4, do: assert(%{^id => %{admitted: 1}} = Scheduler.tick(s, now: minute(m)))
    parent = self()
    counter = :atomics.new(1, [])

    HookedStore.before_append(fn
      ^stream, rows ->
        n = :atomics.add_get(counter, 1, 1)
        send(parent, {:attempt, n, Enum.map(rows, & &1.kind)})

        if n in rival_attempts do
          {:ok, head} = Elzoo.DurableLog.Memory.head(inner, stream)

          {:ok, rival, _} =
            Elzoo.Scheduler.Record.records(
              stream,
              head.revision,
              [{"schedule_paused", Elzoo.Scheduler.Record.control_payload(TestHelper.epoch())}],
              TestHelper.fold(),
              limits
            )

          {:committed, _} = Elzoo.DurableLog.Memory.append(inner, stream, head.revision, rival, [])
        end

        if n == fail_at, do: :ok = Elzoo.DurableLog.Memory.fault(inner, :append, :unavailable)
        :ok

      _other, _rows ->
        :ok
    end)

    {:ok, before} = Elzoo.DurableLog.Memory.head(inner, stream)

    result =
      Scheduler.put_schedule(s, TestHelper.schedule(id, generation: 2, overlap_policy: {:queue, 5}))

    HookedStore.clear()
    {:ok, head} = Elzoo.DurableLog.Memory.head(inner, stream)

    %{
      result: result,
      rev1: before.revision + 3,
      head: head.revision,
      attempts: :atomics.get(counter, 1)
    }
  end

  test "S34: after a rival write the audit tail still reports the revision this call committed",
       ctx do
    # Tail chunk 1 conflicts with a rival write, its retry at the rival's head is
    # indeterminate: the reply names batch 1, not the rival's revision.
    r = tail_rivalry(ctx, "tail-rival", [2], 3)
    assert {:ok, %{audit_complete: false, revision: revision}} = r.result
    assert revision == r.rev1
    assert r.attempts == 3
    assert r.head == r.rev1 + 1

    # Every tail attempt (the first and its five retries) loses to a rival write.
    r = tail_rivalry(ctx, "tail-exhausted", Enum.to_list(2..7), nil)
    assert {:ok, %{audit_complete: false, revision: revision}} = r.result
    assert revision == r.rev1
    assert r.attempts == 7
    assert r.head == r.rev1 + 6
  end

  test "S35: append/4 routes through Store.write/4 and write/read :caller_transaction propagates cleanly",
       ctx do
    mem =
      start_supervised!(
        {Elzoo.DurableLog.Memory, fold: TestHelper.fold(), limits: TestHelper.limits()},
        id: :s35_mem
      )

    inner = Elzoo.DurableLog.Memory.store(mem)
    agent = start_supervised!({Agent, fn -> %{} end}, id: :s35_faults)

    fault_store =
      {FaultyAppendStore,
       %{inner: inner, faults: agent, fold: TestHelper.fold(), limits: TestHelper.limits()}}

    {:ok, s} =
      Scheduler.new(
        store: fault_store,
        oban: ctx.scheduler.oban,
        clock: fn -> TestHelper.epoch() end,
        timezone_database: Calendar.UTCOnlyTimeZoneDatabase
      )

    TestHelper.create!(s, "s35")

    # 1. append/5 raising or returning a malformed revision is caught by Store.write/4 -> :store_indeterminate.
    for mode <- [:raise, :wrong_revision] do
      Agent.update(agent, fn _ -> %{append: mode} end)
      assert {:error, :store_indeterminate} = Scheduler.pause(s, "s35")
      assert %{"s35" => %{refused: :store_indeterminate}} = Scheduler.tick(s, now: minute(1))
    end

    # 2. {:rejected, :caller_transaction} on append propagates cleanly across write operations.
    Agent.update(agent, fn _ -> %{append: {:rejected, :caller_transaction}} end)

    assert {:error, :caller_transaction} =
             Scheduler.put_schedule(s, TestHelper.schedule("s35-new"))

    assert {:error, :caller_transaction} =
             Scheduler.put_schedule(s, TestHelper.schedule("s35", generation: 2))

    assert {:error, :caller_transaction} = Scheduler.pause(s, "s35")
    assert {:error, :caller_transaction} = Scheduler.delete(s, "s35")
    assert %{"s35" => %{refused: :caller_transaction}} = Scheduler.tick(s, now: minute(1))

    # 3. :caller_transaction on compaction read/write steps (witness, put_checkpoint, verify_checkpoint, retain).
    for fault <- [
          %{read: {:error, :caller_transaction}},
          %{put_checkpoint: {:rejected, :caller_transaction}},
          %{read_checkpoint: {:error, :caller_transaction}},
          %{retain: {:rejected, :caller_transaction}}
        ] do
      Agent.update(agent, fn _ -> fault end)
      assert {:error, :caller_transaction} = Scheduler.compact(s, "s35")
    end

    Agent.update(agent, fn _ -> %{} end)
    assert {:ok, _} = Scheduler.compact(s, "s35")
  end

  test "S36: invalid clock/now refused before writing, lazy clock on explicit now, malformed witness row without :digest does not raise",
       ctx do
    mem =
      start_supervised!(
        {Elzoo.DurableLog.Memory, fold: TestHelper.fold(), limits: TestHelper.limits()},
        id: :s36_mem
      )

    inner = Elzoo.DurableLog.Memory.store(mem)
    agent = start_supervised!({Agent, fn -> %{} end}, id: :s36_faults)

    fault_store =
      {FaultyAppendStore,
       %{inner: inner, faults: agent, fold: TestHelper.fold(), limits: TestHelper.limits()}}

    {:ok, s} =
      Scheduler.new(
        store: fault_store,
        oban: ctx.scheduler.oban,
        clock: fn -> TestHelper.epoch() end,
        timezone_database: Calendar.UTCOnlyTimeZoneDatabase
      )

    TestHelper.create!(s, "s36")

    # 1. Invalid clock readings refuse before writing to schedule or global index stream.
    for bad_clock <- [
          fn -> -1 end,
          fn -> nil end,
          fn -> raise "clock down" end,
          fn -> exit(:clock_exit) end,
          fn -> throw(:clock_throw) end
        ] do
      bad = %{s | clock: bad_clock}
      assert {:error, :invalid_clock} = Scheduler.put_schedule(bad, TestHelper.schedule("s36-bad"))
      assert {:error, :invalid_clock} = Scheduler.pause(bad, "s36")
      assert {:error, :invalid_clock} = Scheduler.delete(bad, "s36")
      assert {:error, :invalid_clock} = Scheduler.tick(bad)
      assert {:error, :invalid_clock} = Scheduler.reap(bad)
    end

    # 2. Invalid opts[:now] and non-keyword opts are refused without damaging streams.
    assert {:error, :invalid_clock} = Scheduler.tick(s, now: -1)
    assert {:error, :invalid_clock} = Scheduler.tick(s, now: nil)
    assert {:error, :invalid_clock} = Scheduler.reap(s, now: -1)
    assert {:error, :invalid_clock} = Scheduler.reap(s, now: nil)
    assert {:error, :invalid_opts} = Scheduler.tick(s, [1])
    assert {:error, :invalid_opts} = Scheduler.reap(s, [{:now, minute(1)} | :bad])

    # 3. Explicit valid now: does not eagerly invoke scheduler.clock.().
    raising_clock = %{s | clock: fn -> raise "must not be called" end}
    assert %{"s36" => %{}} = Scheduler.tick(raising_clock, now: minute(1))
    assert %{"s36" => %{}} = Scheduler.reap(raising_clock, now: minute(1))

    # Global index and schedule stream remain completely healthy.
    assert {:ok, [%{schedule: "s36"}]} = Scheduler.list(s)
    assert {:ok, _} = Scheduler.get(s, "s36")

    # 4. Malformed witness row missing :digest does not raise KeyError; falls back on unpruned stream.
    assert {:ok, _} = Scheduler.compact(s, "s36")
    # Append one more record after compaction so a new checkpoint sits above low_water, then
    # inject a witness row lacking :digest on the read at the checkpoint sequence.
    assert {:ok, _} = Scheduler.pause(s, "s36")
    assert {:ok, %{as_of: rev}} = Scheduler.status(s, "s36")

    {:ok, cp} =
      Elzoo.DurableLog.Store.read(inner, :latest_checkpoint, [
        "scheduler/s36",
        Scheduler.checkpoint_version()
      ])

    # Create a new checkpoint at the latest revision without retaining (so sequence > low_water > 0).
    assert rev > cp.sequence
    Agent.update(agent, fn _ -> %{retain: {:rejected, :caller_transaction}} end)
    assert {:error, :caller_transaction} = Scheduler.compact(s, "s36")
    Agent.update(agent, fn _ -> %{strip_witness_digest: rev} end)
    assert {:error, :watermark_invalid} = Scheduler.get(s, "s36")
    Agent.update(agent, fn _ -> %{} end)
    assert {:ok, %{schedule_id: "s36"}} = Scheduler.get(s, "s36")

    # 5. new/1 refuses non-keyword opts and struct/non-keyword store options cleanly.
    assert {:error, {:invalid, :opts}} = Scheduler.new([1])
    assert {:error, {:invalid, :opts}} = Scheduler.new(nil)

    assert {:error, {:invalid, :fold}} =
             Scheduler.new(
               store: {Elzoo.DurableLog.Memory, %URI{}},
               oban: ctx.scheduler.oban,
               clock: :system
             )

    assert {:error, {:invalid, :fold}} =
             Scheduler.new(
               store: {Elzoo.DurableLog.Memory, [1]},
               oban: ctx.scheduler.oban,
               clock: :system
             )
  end

  test "R12-14.3: list/2 rejects non-keyword, improper, and non-integer limit opts", ctx do
    s = ctx.scheduler

    for bad_opts <- [
          %{limit: 5},
          :bad,
          [:not_a_pair],
          [{:limit, 5} | :tail],
          [limit: 1.5],
          [limit: :bad],
          [limit: nil],
          [limit: -1]
        ] do
      assert {:error, :invalid_opts} = Scheduler.list(s, bad_opts)
    end
  end

  test "S37: single-chunk and final-chunk append_fenced do not reload or falsely contend on concurrent follow-up writes",
       ctx do
    alias Elzoo.Scheduler.HookedStore
    s = %{ctx.scheduler | store: HookedStore.wrap(ctx.store)}
    on_exit(&HookedStore.clear/0)

    # 1. Single-chunk reap_schedule: concurrent follow-up write right after occurrence_expired commits.
    TestHelper.create!(s, "reap-post", occurrence_ttl_ms: 60_000)
    assert %{"reap-post" => %{admitted: 1}} = Scheduler.tick(ctx.scheduler, now: minute(1))

    ref = make_ref()
    parent = self()

    :telemetry.attach(
      {__MODULE__, ref},
      [:elzoo, :scheduler, :expired],
      fn _, _m, meta, _ -> send(parent, {ref, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

    stream = "scheduler/reap-post"

    HookedStore.after_append(fn
      ^stream, records, {:committed, rev} ->
        if Enum.any?(records, &(&1.kind == "occurrence_expired")) do
          HookedStore.clear()

          {:ok, follow_up, _} =
            Record.records(
              stream,
              rev,
              [{"schedule_paused", Record.control_payload(minute(5))}],
              TestHelper.fold(),
              TestHelper.limits()
            )

          assert {:committed, _} =
                   Elzoo.DurableLog.Memory.append(ctx.store, stream, rev, follow_up, [])
        end

      _, _, _ ->
        :ok
    end)

    assert %{"reap-post" => %{expired: 1, contended: false, refused: nil}} =
             Scheduler.reap(s, now: minute(5))

    assert_received {^ref, %{schedule_id: "reap-post"}}
    assert {:ok, %{state: :paused, unsettled: 0}} = Scheduler.status(ctx.scheduler, "reap-post")

    # 2. Single-chunk dispatch_one expiry: concurrent follow-up write right after occurrence_expired commits.
    TestHelper.create!(s, "disp-post",
      spec: {:at, minute(1)},
      occurrence_ttl_ms: 60_000
    )

    assert %{"disp-post" => %{admitted: 1}} = Scheduler.tick(ctx.scheduler, now: minute(1))
    disp_stream = "scheduler/disp-post"

    HookedStore.after_append(fn
      ^disp_stream, records, {:committed, rev} ->
        if Enum.any?(records, &(&1.kind == "occurrence_expired")) do
          HookedStore.clear()

          {:ok, follow_up, _} =
            Record.records(
              disp_stream,
              rev,
              [{"schedule_paused", Record.control_payload(minute(5))}],
              TestHelper.fold(),
              TestHelper.limits()
            )

          assert {:committed, _} =
                   Elzoo.DurableLog.Memory.append(ctx.store, disp_stream, rev, follow_up, [])
        end

      _, _, _ ->
        :ok
    end)

    assert %{"disp-post" => %{expired: 1, dispatch_errors: 0, contended: false, refused: nil}} =
             Scheduler.tick(s, now: minute(5))

    assert_received {^ref, %{schedule_id: "disp-post"}}
    assert {:ok, %{state: :paused, unsettled: 0}} = Scheduler.status(ctx.scheduler, "disp-post")

    # 3. Multi-chunk append_fenced still fences between chunks, and succeeds when a concurrent write lands after the final chunk.
    small_limits = %{TestHelper.limits() | max_batch_size: 3}
    env = TestHelper.memory(limits: small_limits, max_slots_per_tick: 1)
    small_s = %{env.scheduler | store: HookedStore.wrap(env.store)}

    # 3a. Concurrent write between chunk 1 (3 rows) and chunk 2 (1 row) must still return contended.
    TestHelper.create!(small_s, "multi-mid",
      spec: {:cron, "* * * * *"},
      overlap_policy: {:queue, 4},
      occurrence_ttl_ms: 300_000
    )

    for m <- 1..4 do
      assert %{"multi-mid" => %{admitted: 1}} = Scheduler.tick(env.scheduler, now: minute(m))
    end

    mid_stream = "scheduler/multi-mid"

    HookedStore.after_append(fn
      ^mid_stream, records, {:committed, rev} ->
        if Enum.any?(records, &(&1.kind == "occurrence_expired")) do
          HookedStore.clear()

          {:ok, rival, _} =
            Record.records(
              mid_stream,
              rev,
              [{"schedule_paused", Record.control_payload(minute(10))}],
              TestHelper.fold(),
              small_limits
            )

          assert {:committed, _} =
                   Elzoo.DurableLog.Memory.append(env.store, mid_stream, rev, rival, [])
        end

      _, _, _ ->
        :ok
    end)

    assert %{"multi-mid" => %{contended: true}} = Scheduler.reap(small_s, now: minute(10))

    # 3b. Concurrent write after the final chunk (chunk 2) commits must NOT falsely contend.
    TestHelper.create!(small_s, "multi-end",
      spec: {:cron, "* * * * *"},
      overlap_policy: {:queue, 4},
      occurrence_ttl_ms: 300_000
    )

    for m <- 1..4 do
      assert %{"multi-end" => %{admitted: 1}} = Scheduler.tick(env.scheduler, now: minute(m))
    end

    end_stream = "scheduler/multi-end"
    chunks = :atomics.new(1, [])

    HookedStore.after_append(fn
      ^end_stream, records, {:committed, rev} ->
        if Enum.any?(records, &(&1.kind == "occurrence_expired")) do
          if :atomics.add_get(chunks, 1, 1) == 2 do
            HookedStore.clear()

            {:ok, follow_up, _} =
              Record.records(
                end_stream,
                rev,
                [{"schedule_paused", Record.control_payload(minute(10))}],
                TestHelper.fold(),
                small_limits
              )

            assert {:committed, _} =
                     Elzoo.DurableLog.Memory.append(env.store, end_stream, rev, follow_up, [])
          end
        end

      _, _, _ ->
        :ok
    end)

    assert %{"multi-end" => %{expired: 4, contended: false, refused: nil}} =
             Scheduler.reap(small_s, now: minute(10))

    assert {:ok, %{state: :paused, unsettled: 0}} = Scheduler.status(env.scheduler, "multi-end")
  end

  test "an invalid UTF-8 queue is refused before index registration", ctx do
    schedule = TestHelper.schedule("bad-queue", dispatch: {<<255>>, 3, %{}})
    assert {:error, :invalid_schedule} = Scheduler.put_schedule(ctx.scheduler, schedule)
    assert {:ok, %{revision: 0}} = Store.read(ctx.store, :head, ["scheduler"])
  end
end

defmodule FaultyAppendStore do
  @moduledoc false
  alias Elzoo.DurableLog.Memory

  def capabilities(store), do: Memory.capabilities(inner(store))
  def head(store, stream), do: Memory.head(inner(store), stream)

  def read(store, stream, from, limit) do
    case {fault(store, :read), fault(store, :strip_witness_digest)} do
      {{:error, _} = err, _} when limit == 1 ->
        err

      {_, seq} when is_integer(seq) and from == seq ->
        case Memory.read(inner(store), stream, from, limit) do
          {:ok, [row | rest], head} -> {:ok, [Map.delete(row, :digest) | rest], head}
          other -> other
        end

      _ ->
        Memory.read(inner(store), stream, from, limit)
    end
  end

  def latest_checkpoint(store, stream, version),
    do: Memory.latest_checkpoint(inner(store), stream, version)

  def read_checkpoint(store, stream, sequence, version) do
    case fault(store, :read_checkpoint) do
      nil -> Memory.read_checkpoint(inner(store), stream, sequence, version)
      reply -> reply
    end
  end

  def put_checkpoint(store, checkpoint) do
    case fault(store, :put_checkpoint) do
      nil -> Memory.put_checkpoint(inner(store), checkpoint)
      reply -> reply
    end
  end

  def retain(store, stream, expected, through, nonce) do
    case fault(store, :retain) do
      nil -> Memory.retain(inner(store), stream, expected, through, nonce)
      reply -> reply
    end
  end

  def read_maintenance(store, stream, op),
    do: Memory.read_maintenance(inner(store), stream, op)

  def append(store, stream, expected, records, items) do
    case fault(store, :append) do
      :raise -> raise "simulated store crash"
      :wrong_revision -> {:committed, expected + length(records) + 99}
      {:rejected, _} = r -> r
      _ -> Memory.append(inner(store), stream, expected, records, items)
    end
  end

  defp inner({_, %{inner: inner}}), do: inner
  defp fault({_, %{faults: agent}}, key), do: Agent.get(agent, &Map.get(&1, key))
end

# Store facade delegate over the Memory double: reads pass through, and the
# first append to the armed stream returns a real `{:conflict, _}` so the
# `:contended` mapping is exercised end to end.
defmodule ConflictStore do
  @moduledoc false
  alias Elzoo.DurableLog.Memory

  def head(store, stream), do: Memory.head(inner(store), stream)
  def read(store, stream, from, limit), do: Memory.read(inner(store), stream, from, limit)

  def latest_checkpoint(store, stream, version),
    do: Memory.latest_checkpoint(inner(store), stream, version)

  def append(store, stream, expected, records, items) do
    if :persistent_term.get({__MODULE__, :armed}, false) and
         :persistent_term.get({__MODULE__, :stream}) == stream do
      :persistent_term.erase({__MODULE__, :armed})

      {:ok, competing, _} =
        Elzoo.Scheduler.Record.records(
          stream,
          expected,
          [
            {"schedule_paused",
             Elzoo.Scheduler.Record.control_payload(Elzoo.Scheduler.TestHelper.epoch())}
          ],
          elem(store, 1).fold,
          elem(store, 1).limits
        )

      {:committed, _} = Memory.append(inner(store), stream, expected, competing, [])
      Memory.append(inner(store), stream, expected, records, items)
    else
      Memory.append(inner(store), stream, expected, records, items)
    end
  end

  defp inner(store), do: store |> elem(1) |> Map.fetch!(:inner)
end

# Count timezone resolutions without timing-sensitive performance assertions.
defmodule SchedulerCountingZone do
  @behaviour Calendar.TimeZoneDatabase
  def time_zone_period_from_utc_iso_days(days, zone),
    do: Tz.TimeZoneDatabase.time_zone_period_from_utc_iso_days(days, zone)

  def time_zone_periods_from_wall_datetime(naive, zone) do
    Process.put(:scheduler_wall_lookups, Process.get(:scheduler_wall_lookups, 0) + 1)
    Tz.TimeZoneDatabase.time_zone_periods_from_wall_datetime(naive, zone)
  end
end
