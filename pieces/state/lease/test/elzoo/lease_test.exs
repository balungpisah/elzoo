# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/lease_test_helper.exs", __DIR__)

defmodule Elzoo.LeaseTest do
  @moduledoc """
  `state/lease` on the volatile Memory double with the manual clock, plus the
  selected Cure laws and negative controls. Scenario IDs follow the ELZ-028
  work record (LS1–LS28). Finite scenarios, not proofs.
  """
  use ExUnit.Case, async: false
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.Memory
  alias Elzoo.Lease
  alias Elzoo.Lease.{Clock, Record, TestHelper}

  @cure :"Cure.Elzoo.Lease"
  @source File.read!(Path.expand("../../cure/elzoo/lease.cure", __DIR__))
  @roots Mix.Project.config() |> Keyword.get(:cure_paths, ["cure"]) |> Enum.map(&Path.expand/1)
  @laws ~w(no_holder_is_free unreadable_is_ambiguous holder_classifies_by_orders future_stamp_is_ambiguous
           stamp_now_classifies_by_expiry past_stamp_classifies_by_expiry expiry_passed_is_stale expiry_now_is_stale
           expiry_ahead_is_active claim_reads_holder renew_reads_holder seize_reads_holder release_reads_free
           unreadable_reads_unreadable regression_refuses same_stamp_keeps later_stamp_keeps seize_bypasses_gate
           claim_is_gated claim_expired_is_gated renew_is_gated release_is_gated complete_is_gated
           ambiguous_refuses_claim ambiguous_refuses_renew ambiguous_refuses_release ambiguous_refuses_claim_expired
           stale_refuses_renew free_refuses_renew active_other_refuses_claim active_other_refuses_renew
           active_other_refuses_release stale_permits_claim free_permits_claim active_holder_permits_renew
           seize_permits claim_expired_takes_stale claim_expired_skips_free claim_expired_refuses_active
           release_free_is_idempotent stale_other_refuses_release ambiguous_refuses_complete
           free_permits_complete active_permits_complete stale_permits_complete compare_nat_before
           compare_nat_after compare_nat_same compare_struct_before compare_struct_after compare_struct_same)
  @minute 60_000
  @epoch TestHelper.epoch()

  alias Elzoo.Lease.HistoryCheck
  @keys ["lease/a", "lease/b"]
  @owners ["first", "second"]
  @history_ttl 5
  @lease_events [
    :claim,
    :switch_key,
    :switch_owner,
    :release,
    :renew,
    :seize,
    :write,
    :write_old,
    :complete,
    :complete_old,
    :last_live,
    :expire,
    :regress,
    :restore
  ]

  @tag :lease_memory_history
  @tag timeout: 120_000
  test "ELZ-612 manual-clock leases follow a two-key authority and fence model" do
    directed = [
      [:claim, :last_live, :renew, :expire, :renew],
      [:claim, :expire, :write, :switch_owner, :claim],
      [:claim, :switch_owner, :renew],
      [:claim, :renew, :write_old, :complete_old],
      [:claim, :write, :complete, :reuse_receipt, :release],
      [:claim, :release, :release],
      [:claim, :regress, :complete, :restore, :complete],
      [:claim, :release, :regress, :claim, :seize],
      [:claim, :expire, :switch_owner, :claim, :switch_owner, :write_old],
      [:claim, :switch_key, :switch_owner, :seize, :switch_key, :renew]
    ]

    opts = [
      base: @lease_events,
      core: [:claim, :renew, :write],
      random: @lease_events ++ [:reuse_receipt],
      directed: directed,
      normal: {8, 8},
      soak: {32, 20},
      path: "pieces/state/lease/test/elzoo/lease_test.exs"
    ]

    supervisor = start_supervised!(Task.Supervisor)
    HistoryCheck.run(:memory, supervisor, opts, &lease_history/1)
  end

  defp lease_history(trace) do
    sys = TestHelper.memory()
    empty = %{holder: nil, stamp: 0, rows: [], latest: 0, fences: [], receipts: []}
    initial = %{now: @epoch, key: hd(@keys), owner: hd(@owners), keys: Map.new(@keys, &{&1, empty})}

    try do
      see_leases(sys, initial)

      Enum.reduce(trace, initial, fn event, m ->
        next = lease_event(sys, m, event)
        see_leases(sys, next)
        next
      end)
    after
      for pid <- [sys.lease.backend.owner, sys.clock, sys.memory],
          Process.alive?(pid),
          do: GenServer.stop(pid)
    end
  end

  defp alt([a, b], a), do: b
  defp alt([a, _], _), do: a
  defp lease_event(_, m, :switch_key), do: %{m | key: alt(@keys, m.key)}
  defp lease_event(_, m, :switch_owner), do: %{m | owner: alt(@owners, m.owner)}

  defp lease_event(sys, m, event) when event in [:last_live, :expire, :regress, :restore] do
    k = m.keys[m.key]
    until = if k.holder, do: k.holder.until, else: m.now

    now =
      case event do
        :last_live -> if k.holder, do: until - 1, else: m.now
        :expire -> until
        :regress -> max(0, k.stamp - 1)
        :restore -> max(@epoch, k.stamp)
      end

    :ok = Clock.set(sys.clock, now)
    %{m | now: now}
  end

  defp lease_event(sys, m, :reuse_receipt) do
    if receipt = List.first(m.keys[m.key].receipts) do
      invalid = {:error, {:invalid, :held}}

      HistoryCheck.expect(
        :receipt_write,
        invalid,
        Lease.write(sys.lease, receipt, [{"added", 1, "x"}])
      )

      HistoryCheck.expect(
        :receipt_complete,
        invalid,
        Lease.complete(sys.lease, receipt, [{"done", 1, "x"}])
      )
    end

    m
  end

  defp lease_event(sys, m, event) when event in [:claim, :seize, :renew, :release] do
    k = m.keys[m.key]
    {expected, next} = authority(m, k, event)

    actual =
      case event do
        :claim -> Lease.claim(sys.lease, m.key, m.owner, @history_ttl)
        :seize -> Lease.seize(sys.lease, m.key, m.owner, @history_ttl, :operator_takeover)
        :renew -> Lease.renew(sys.lease, m.owner, [m.key], @history_ttl)
        :release -> Lease.release(sys.lease, m.key, m.owner)
      end

    expected =
      case {event, expected} do
        {:renew, {:held, f}} ->
          {:renewed, %{keys: [m.key], held: %{m.key => f}, refused: %{}, errors: %{}}}

        {:renew, {:lease_refused, r}} ->
          {:renewed, %{keys: [], held: %{}, refused: %{m.key => r}, errors: %{}}}

        _ ->
          expected
      end

    HistoryCheck.expect({:authority, event}, expected, actual)
    put_in(m.keys[m.key], next)
  end

  defp lease_event(sys, m, event) when event in [:write, :write_old, :complete, :complete_old] do
    k = m.keys[m.key]
    owned = Enum.filter(k.fences, &(&1.owner == m.owner))
    f = if event in [:write_old, :complete_old], do: List.last(owned), else: List.first(owned)

    if f do
      complete = event in [:complete, :complete_old]
      {kind, data} = if complete, do: {"done", "end"}, else: {"added", "value"}
      {expected, next} = fence_transition(m, k, f, complete, {kind, data})

      actual =
        if complete,
          do: Lease.complete(sys.lease, f, [{kind, 1, data}]),
          else: Lease.write(sys.lease, f, [{kind, 1, data}])

      HistoryCheck.expect({:fenced_operation, event}, expected, actual)
      put_in(m.keys[m.key], next)
    else
      m
    end
  end

  defp authority(m, k, event) do
    status = lease_status(k, m.now)
    owner = k.holder && k.holder.owner

    reason =
      cond do
        event == :seize -> nil
        m.now < k.stamp -> if status == :ambiguous, do: :ambiguous, else: :regression
        event == :claim and status == :active and owner != m.owner -> :active
        event == :renew and status in [:free, :stale] -> status
        (event in [:renew, :release] and k.holder) && owner != m.owner -> :not_holder
        true -> nil
      end

    cond do
      reason ->
        {{:lease_refused,
          %{status: status, reason: reason, revision: length(k.rows), holder: owner}}, k}

      event == :release and status == :free ->
        {{:free, %{revision: length(k.rows), as_of: length(k.rows)}}, k}

      event == :release ->
        next = release_row(k, m.owner, m.now, if(status == :stale, do: :stale, else: :released))
        {{:free, %{revision: length(next.rows), as_of: length(next.rows)}}, next}

      true ->
        k =
          cond do
            event == :seize -> release_row(k, m.owner, m.now, :operator_takeover)
            event == :claim and status == :stale -> release_row(k, m.owner, m.now, :stale)
            true -> k
          end

        kind = %{claim: "lease_claimed", renew: "lease_renewed", seize: "lease_seized"}[event]
        until = m.now + 1000 * @history_ttl

        payload = %{
          "v" => 1,
          "at" => m.now,
          "until" => until,
          "ttl_ms" => @history_ttl,
          "owner" => m.owner
        }

        rows = k.rows ++ [{kind, payload}]
        f = fence_for(m.key, m.owner, length(rows), m.now, until)

        {{:held, f},
         %{
           k
           | holder: %{owner: m.owner, at: m.now, until: until},
             stamp: m.now,
             rows: rows,
             latest: length(rows),
             fences: [f | k.fences]
         }}
    end
  end

  defp release_row(k, by, now, reason) do
    data = %{
      "v" => 1,
      "owner" => k.holder && k.holder.owner,
      "by" => by,
      "at" => now,
      "reason" => Atom.to_string(reason)
    }

    rows = k.rows ++ [{"lease_released", data}]
    %{k | holder: nil, stamp: now, latest: length(rows), rows: rows}
  end

  defp fence_transition(m, k, f, complete, record) do
    rev = length(k.rows)

    cond do
      f.live.revision != rev ->
        {{:fenced, %{expected: f.live.revision, observed: rev}}, k}

      complete and m.now < k.stamp ->
        {{:lease_refused,
          %{
            reason: :regression,
            status: lease_status(k, m.now),
            holder: k.holder && k.holder.owner,
            revision: rev
          }}, k}

      complete ->
        next = release_row(%{k | rows: k.rows ++ [record]}, f.owner, m.now, :terminal)
        receipt = %{key: m.key, owner: f.owner, revision: length(next.rows)}
        {{:completed, receipt}, %{next | receipts: [receipt | k.receipts]}}

      true ->
        updated = put_in(f.live.revision, rev + 1)
        {{:held, updated}, %{k | rows: k.rows ++ [record], fences: [updated | k.fences]}}
    end
  end

  defp fence_for(key, owner, rev, at, until),
    do: %{owner: owner, live: %{key: key, revision: rev, at: at, until: until}}

  defp lease_status(%{holder: nil}, _), do: :free
  defp lease_status(%{holder: h}, now) when now < h.at, do: :ambiguous
  defp lease_status(%{holder: h}, now) when now >= h.until, do: :stale
  defp lease_status(_, _), do: :active

  defp see_leases(sys, m) do
    for key <- @keys do
      k = m.keys[key]
      rev = length(k.rows)
      status = lease_status(k, m.now)
      observed = Lease.status(sys.lease, key)
      reason = if status == :ambiguous, do: :future_stamp

      want = %{
        status: status,
        holder: k.holder,
        revision: rev,
        as_of: rev,
        low_water: 0,
        now: m.now,
        reason: reason
      }

      HistoryCheck.expect(:lease_status, {:ok, want}, observed)

      HistoryCheck.expect(
        :retention_bound,
        {:ok, %{as_of: rev, through: max(0, k.latest - 1)}},
        Lease.retention_bound(sys.lease, key)
      )

      for owner <- @owners do
        expected =
          cond do
            status == :free ->
              {:free, %{revision: rev, as_of: rev}}

            status == :active and k.holder.owner == owner ->
              {:held, fence_for(key, owner, rev, k.holder.at, k.holder.until)}

            true ->
              {:lease_refused,
               %{reason: status, status: status, revision: rev, holder: k.holder.owner}}
          end

        HistoryCheck.expect(:read_holder, expected, Lease.hold(sys.lease, key, owner))
      end

      rows =
        Enum.map(TestHelper.rows(sys.store, key), fn r ->
          data =
            if String.starts_with?(r.kind, "lease_"), do: Jason.decode!(r.payload), else: r.payload

          {r.stream, r.sequence, r.schema_version, r.kind, data}
        end)

      expected =
        for {{kind, data}, seq} <- Enum.with_index(k.rows, 1), do: {key, seq, 1, kind, data}

      HistoryCheck.expect(:lease_records, expected, rows)
    end
  end

  defp law_line(law) do
    @source
    |> String.split("\n")
    |> Enum.find_index(&String.contains?(&1, "fn #{law}("))
    |> Kernel.+(1)
  end

  test "selected laws compile and audit clean; seven negative controls are rejected in the named law" do
    assert {:module, @cure} = Code.ensure_loaded(@cure)
    assert {:ok, env} = Cure.Compiler.check_source(@source, source_roots: @roots)
    report = Cure.Audit.Ledger.audit_env(env)

    for key <- [:axioms, :holes, :unresolved, :unaudited, :opaque, :not_proven_total],
        do: assert(Map.fetch!(report, key) == [])

    assert report.absurd == 0
    exports = @cure.module_info(:exports) |> Enum.map(&elem(&1, 0))
    for law <- @laws, do: assert(String.to_atom(law) in exports, "law #{law} not exported")
    IO.puts("ELZ-028 laws compiled: #{length(@laws)}")

    negatives = [
      {"FutureStampActive", "future_stamp_is_ambiguous",
       "StampAfter() -> LeaseAmbiguous()\n      StampSame() -> by_expiry(until_vs_now)",
       "StampAfter() -> by_expiry(until_vs_now)\n      StampSame() -> by_expiry(until_vs_now)"},
      {"ExpiryNowActive", "expiry_now_is_stale",
       "StampSame() -> LeaseStale()\n      StampBefore() -> LeaseStale()",
       "StampSame() -> LeaseActive()\n      StampBefore() -> LeaseStale()"},
      {"ReleaseReadsHolder", "release_reads_free", "EvRelease(at) -> NoHolder(at)",
       "EvRelease(at) -> HolderStamp(at, at)"},
      {"RegressionPermits", "regression_refuses",
       "StampBefore() -> RefuseAmbiguous()\n      StampSame() -> decision",
       "StampBefore() -> decision\n      StampSame() -> decision"},
      {"AmbiguousReleases", "ambiguous_refuses_release",
       "LeaseAmbiguous() -> RefuseAmbiguous()\n      LeaseActive() -> by_holder(caller)",
       "LeaseAmbiguous() -> by_holder(caller)\n      LeaseActive() -> by_holder(caller)"},
      {"StaleRenews", "stale_refuses_renew", "LeaseStale() -> RefuseStale()",
       "LeaseStale() -> Permit()"},
      {"AmbiguousCompletes", "ambiguous_refuses_complete",
       "fn complete(status: LeaseStatus) -> LeaseDecision =\n    match status\n      LeaseFree() -> Permit()\n      LeaseActive() -> Permit()\n      LeaseStale() -> Permit()\n      LeaseAmbiguous() -> RefuseAmbiguous()",
       "fn complete(status: LeaseStatus) -> LeaseDecision =\n    match status\n      LeaseFree() -> Permit()\n      LeaseActive() -> Permit()\n      LeaseStale() -> Permit()\n      LeaseAmbiguous() -> Permit()"},
      {"FalseLaw", "stale_permits_claim",
       "decide(OpClaim(), LeaseStale(), caller), Permit()) =\n    reflexive(Permit())",
       "decide(OpClaim(), LeaseStale(), caller), RefuseStale()) =\n    reflexive(RefuseStale())"}
    ]

    for {name, law, from, to} <- negatives do
      assert String.contains?(@source, from), "negative #{name}: pattern missing"

      wrong =
        @source
        |> String.replace("mod Elzoo.Lease", "mod Elzoo." <> name)
        |> String.replace(from, to)

      assert {:error,
              {:codegen_error, {:source_context, {:conversion_failure, _, _}, %{line: line}}}} =
               Cure.Compiler.compile_and_load(wrong, source_roots: @roots)

      # Cure's diagnostic has proof_name nil on the pinned release; the failing line is the reflexive line of the law.
      assert line in [law_line(law), law_line(law) + 1],
             "negative #{name} failed at line #{line}, law #{law} at #{law_line(law)}"

      IO.puts("ELZ-028 negative rejected in #{law}: #{name}")
    end
  end

  test "LS19 compare/2 boundaries and agreement with the law-covered compare_struct on -32..32" do
    for a <- -32..32, b <- -32..32 do
      assert apply(@cure, :compare, [a, b]) == apply(@cure, :compare_struct, [a, b])
    end

    big = 9_223_372_036_854_775_807
    assert apply(@cure, :compare, [big, big]) == :StampSame
    assert apply(@cure, :compare, [big - 1, big]) == :StampBefore
    assert apply(@cure, :compare, [-big - 1, big]) == :StampBefore
    assert apply(@cure, :compare, [0, -1]) == :StampAfter
    assert apply(@cure, :classify, [{:HolderStamp, 10, 20}, 10]) == :LeaseActive
    assert apply(@cure, :classify, [{:HolderStamp, 10, 20}, 20]) == :LeaseStale
    assert apply(@cure, :classify, [{:HolderStamp, 10, 20}, 19]) == :LeaseActive
    assert apply(@cure, :classify, [{:HolderStamp, 11, 20}, 10]) == :LeaseAmbiguous
  end

  # ── Memory scenarios ────────────────────────────────────────────────

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  # Run `fun` in a Task while this process drives the owner's seams: for each
  # {phase, action} in order, wait for the hook, run the action, release the seam.
  defp seamed(fun, actions) do
    task = Task.async(fun)

    for {phase, action} <- actions do
      receive do
        {^phase, key, owner} ->
          action.(key)
          send(owner, {:continue, phase})
      after
        5_000 -> raise "seam #{phase} not reached"
      end
    end

    Task.await(task, 10_000)
  end

  defp seam_hook(phases) do
    test = self()

    fn phase, ctx ->
      if phase in phases do
        send(test, {phase, ctx.key, ctx.owner})

        receive do
          {:continue, ^phase} -> :ok
        after
          5_000 -> raise "seam #{phase} not released"
        end
      end

      :ok
    end
  end

  defp pass, do: fn _ -> :ok end

  test "LS1 claim free, hold by holder and other, status fields" do
    %{lease: lease, clock: clock} = TestHelper.memory()
    assert {:held, held} = Lease.claim(lease, "k1", "alice", @minute)
    assert %{owner: "alice", live: %{key: "k1", revision: 1, at: @epoch, until: until}} = held
    assert until == @epoch + @minute * 1000
    assert {:held, ^held} = Lease.hold(lease, "k1", "alice")
    assert {:lease_refused, %{reason: :active, holder: "alice"}} = Lease.hold(lease, "k1", "bob")

    assert {:ok,
            %{
              status: :active,
              holder: %{owner: "alice"},
              revision: 1,
              as_of: 1,
              now: @epoch,
              reason: nil
            }} = Lease.status(lease, "k1")

    Clock.advance(clock, @minute * 1000)
    assert {:ok, %{status: :stale, reason: nil}} = Lease.status(lease, "k1")
    assert {:lease_refused, %{reason: :stale}} = Lease.hold(lease, "k1", "alice")
    assert {:free, %{revision: 0}} = Lease.hold(lease, "never", "alice")
  end

  test "LS2 renew extends only the holder's live lease" do
    %{lease: lease, clock: clock} = TestHelper.memory()
    {:held, _} = Lease.claim(lease, "k", "alice", @minute)
    Clock.advance(clock, 1_000)

    assert {:renewed, %{keys: ["k"], held: %{"k" => %{live: %{revision: 2, at: at, until: until}}}}} =
             Lease.renew(lease, "alice", ["k"], 2 * @minute)

    assert at == @epoch + 1_000 and until == at + 2 * @minute * 1000

    assert {:renewed, %{keys: [], refused: %{"k" => %{reason: :not_holder, holder: "alice"}}}} =
             Lease.renew(lease, "bob", ["k"], @minute)

    Clock.advance(clock, 3 * @minute * 1000)

    assert {:renewed, %{refused: %{"k" => %{reason: :stale}}}} =
             Lease.renew(lease, "alice", ["k"], @minute)

    assert {:renewed, %{refused: %{"free" => %{reason: :free}}}} =
             Lease.renew(lease, "alice", ["free"], @minute)

    assert length(TestHelper.rows(lease.store, "k")) == 2
  end

  test "LS3 release is the holder's, attributable, idempotent on free" do
    %{lease: lease, clock: clock} = TestHelper.memory()
    {:held, _} = Lease.claim(lease, "k", "alice", @minute)
    assert {:lease_refused, %{reason: :not_holder}} = Lease.release(lease, "k", "bob")
    assert {:free, %{revision: 2}} = Lease.release(lease, "k", "alice")
    assert {:free, %{revision: 2}} = Lease.release(lease, "k", "alice")
    [_, released] = TestHelper.rows(lease.store, "k")

    assert %{"owner" => "alice", "by" => "alice", "reason" => "released", "at" => @epoch} =
             Jason.decode!(released.payload)

    {:held, _} = Lease.claim(lease, "s", "alice", @minute)
    Clock.advance(clock, @minute * 1000)
    assert {:free, _} = Lease.release(lease, "s", "alice")

    assert %{"reason" => "stale", "by" => "alice"} =
             Jason.decode!(List.last(TestHelper.rows(lease.store, "s")).payload)
  end

  test "LS4 the expired holder's old fence is refused by revision after a replacement; control without takeover" do
    %{lease: lease, clock: clock} = TestHelper.memory()
    {:held, a} = Lease.claim(lease, "k", "alice", @minute)
    Clock.advance(clock, @minute * 1000)
    assert {:held, b} = Lease.claim(lease, "k", "bob", @minute)
    assert b.live.revision == 3
    [_, released, claimed] = TestHelper.rows(lease.store, "k")

    assert %{"owner" => "alice", "by" => "bob", "reason" => "stale"} =
             Jason.decode!(released.payload)

    assert %{"owner" => "bob"} = Jason.decode!(claimed.payload)
    assert {:fenced, %{expected: 1, observed: 3}} = Lease.write(lease, a, [{"added", 1, "x"}])
    assert {:held, %{live: %{revision: 4}}} = Lease.write(lease, b, [{"added", 1, "x"}])

    # control: expired, no takeover -> the revision cannot see time; the old fence still is the current fence
    {:held, c} = Lease.claim(lease, "lonely", "carol", @minute)
    Clock.advance(clock, 2 * @minute * 1000)
    assert {:ok, %{status: :stale}} = Lease.status(lease, "lonely")
    assert {:held, _} = Lease.write(lease, c, [{"added", 1, "late"}])
  end

  test "LS5 expiry is judged by the store clock only; LS5b seize over active is attributable" do
    far = 946_684_800_000_000
    %{lease: lease, clock: clock} = TestHelper.memory(now: far)
    assert {:held, %{live: %{at: ^far}}} = Lease.claim(lease, "k", "alice", @minute)
    assert {:ok, %{status: :active, now: ^far}} = Lease.status(lease, "k")
    Clock.set(clock, far + @minute * 1000)
    assert {:ok, %{status: :stale}} = Lease.status(lease, "k")
    Clock.set(clock, far + 1_000)
    assert {:ok, %{status: :active}} = Lease.status(lease, "k")
    assert {:lease_refused, %{reason: :active}} = Lease.claim(lease, "k", "op", @minute)

    assert {:held, %{owner: "op", live: %{revision: 3}}} =
             Lease.seize(lease, "k", "op", @minute, :operator_takeover)

    [_, released, seized] = TestHelper.rows(lease.store, "k")

    assert %{"owner" => "alice", "by" => "op", "reason" => "operator_takeover"} =
             Jason.decode!(released.payload)

    assert seized.kind == "lease_seized"
    assert {:error, {:invalid, :reason}} = Lease.seize(lease, "k", "op", @minute, :because)
  end

  test "LS6 concurrent claims on one key: exactly one holder" do
    %{lease: lease} = TestHelper.memory()

    results =
      1..8
      |> Task.async_stream(fn i -> Lease.claim(lease, "k", "w#{i}", @minute) end,
        max_concurrency: 8
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.count(results, &match?({:held, _}, &1)) == 1
    assert Enum.count(results, &match?({:lease_refused, %{reason: :active}}, &1)) == 7
  end

  test "LS7 claim_expired on the double: stale only, limit, overlap with a return barrier, partial failure" do
    %{lease: lease, clock: clock, store: store} = TestHelper.memory()
    for k <- ~w(s1 s2 s3), do: {:held, _} = Lease.claim(lease, k, "old", 1)
    {:held, _} = Lease.claim(lease, "active", "old", @minute)
    Clock.advance(clock, 2_000)
    # LS7c limit and skipped; free keys refused, active refused
    assert {:claimed, r} =
             Lease.claim_expired(lease, "sweeper", @minute, 2, ~w(s3 free active s1 s2))

    assert Enum.map(r.held, & &1.live.key) == ~w(s1 s2)
    assert r.skipped == ~w(s3)
    assert %{reason: :active} = r.refused["active"]
    assert %{reason: :free} = r.refused["free"]
    assert r.skipped_locked == []
    assert {:ok, %{status: :active, holder: %{owner: "sweeper"}}} = Lease.status(lease, "s1")
    # LS7a: a second sweep sees s1/s2 active and takes s3
    assert {:claimed, %{held: [%{live: %{key: "s3"}}], refused: refused}} =
             Lease.claim_expired(lease, "other", @minute, 5, ~w(s1 s2 s3))

    assert %{reason: :active} = refused["s1"]
    # LS7e partial failure without rollback: the append of the second candidate fails
    for k <- ~w(p1 p2 p3), do: {:held, _} = Lease.claim(lease, k, "old", 1)
    Clock.advance(clock, 2_000)
    :ok = Memory.fault(store, :append, :unavailable)
    # the first append consumes the one-shot fault
    assert {:partial,
            %{committed: [], failed: {"p1", {:indeterminate, _}}, not_evaluated: ~w(p2 p3)}} =
             Lease.claim_expired(lease, "sweeper", @minute, 5, ~w(p1 p2 p3))

    assert {:claimed, %{held: held}} =
             Lease.claim_expired(lease, "sweeper", @minute, 5, ~w(p1 p2 p3))

    assert Enum.map(held, & &1.live.key) == ~w(p1 p2 p3)
    # LS7d overlap on the double: the owner serializes sweeps, so the pending-return
    # barrier is a PostgreSQL scenario; here A's grant expires before B's sweep and both list the key
    {:held, _} = Lease.claim(lease, "ov", "old", 1)
    Clock.advance(clock, 2_000)
    assert {:claimed, %{held: [a]}} = Lease.claim_expired(lease, "A", 1, 1, ~w(ov))
    Clock.advance(clock, 2_000)
    assert {:ok, %{status: :stale}} = Lease.status(lease, "ov")
    assert {:claimed, %{held: [b]}} = Lease.claim_expired(lease, "B", @minute, 1, ~w(ov))
    assert a.live.revision < b.live.revision and a.live.key == b.live.key
  end

  test "LS7f a sweep stopped by a clock or head failure lists only the keys after the failed one" do
    armed = :atomics.new(1, [])

    {:ok, mem} =
      Memory.start_link(
        fold: TestHelper.fold(),
        limits: TestHelper.limits(),
        append_visibility: :atomic
      )

    store = Memory.store(mem)
    {:ok, clock} = Clock.manual(@epoch)

    # Armed only for the sweep: after c1's sample the clock fails, so c1 is
    # claimed and c2's sample is the failure.
    hook = fn
      :after_clock, %{key: "c1"} ->
        if :atomics.get(armed, 1) == 1, do: Clock.fail(clock, true)
        :ok

      _, _ ->
        :ok
    end

    {:ok, lease} =
      Lease.new(
        store: store,
        fold: TestHelper.fold(),
        limits: TestHelper.limits(),
        clock: {:manual, clock},
        test_hook: hook,
        timeout_ms: 5_000
      )

    for k <- ~w(c1 c2 c3), do: {:held, _} = Lease.claim(lease, k, "old", 1)
    Clock.advance(clock, 2_000)
    :atomics.put(armed, 1, 1)

    assert {:partial,
            %{
              committed: [%{owner: "sweeper", live: %{key: "c1"}}],
              refused: refused,
              failed: {"c2", {:error, :clock_unavailable}},
              not_evaluated: ["c3"]
            }} = Lease.claim_expired(lease, "sweeper", @minute, 5, ~w(c3 c2 c1))

    assert refused == %{}
    :atomics.put(armed, 1, 0)
    Clock.fail(clock, false)
    assert {:ok, %{status: :stale}} = Lease.status(lease, "c2")

    # A head read failure on the first candidate: it is the failed key only.
    :ok = Memory.fault(store, :head, :unavailable)

    assert {:partial,
            %{committed: [], failed: {"c2", {:error, :unavailable}}, not_evaluated: ["c3"]}} =
             Lease.claim_expired(lease, "sweeper", @minute, 5, ~w(c3 c2))

    assert {:claimed, %{held: held}} = Lease.claim_expired(lease, "sweeper", @minute, 5, ~w(c3 c2))
    assert Enum.map(held, & &1.live.key) == ~w(c2 c3)
  end

  test "LS7g a record read failure stops a sweep at that key and keeps the earlier claims" do
    armed = :atomics.new(1, [])

    {:ok, mem} =
      Memory.start_link(
        fold: TestHelper.fold(),
        limits: TestHelper.limits(),
        append_visibility: :atomic
      )

    store = Memory.store(mem)
    {:ok, clock} = Clock.manual(@epoch)

    # Armed only for the sweep: after r2's clock sample its record read fails.
    hook = fn
      :after_clock, %{key: "r2"} ->
        if :atomics.get(armed, 1) == 1, do: :ok = Memory.fault(store, :read, :unavailable)
        :ok

      _, _ ->
        :ok
    end

    {:ok, lease} =
      Lease.new(
        store: store,
        fold: TestHelper.fold(),
        limits: TestHelper.limits(),
        clock: {:manual, clock},
        test_hook: hook,
        timeout_ms: 5_000
      )

    for k <- ~w(r1 r2 r3), do: {:held, _} = Lease.claim(lease, k, "old", 1)
    Clock.advance(clock, 2_000)
    :atomics.put(armed, 1, 1)

    assert {:partial,
            %{
              committed: [%{owner: "sweeper", live: %{key: "r1"}}],
              refused: refused,
              failed: {"r2", {:error, :unavailable}},
              not_evaluated: ["r3"]
            }} = Lease.claim_expired(lease, "sweeper", @minute, 5, ~w(r3 r2 r1))

    assert refused == %{}
    :atomics.put(armed, 1, 0)
    assert {:ok, %{status: :active, holder: %{owner: "sweeper"}}} = Lease.status(lease, "r1")
    assert {:ok, %{status: :stale}} = Lease.status(lease, "r2")

    assert {:claimed, %{held: held}} = Lease.claim_expired(lease, "sweeper", @minute, 5, ~w(r3 r2))
    assert Enum.map(held, & &1.live.key) == ~w(r2 r3)
  end

  test "LS8 renewal after handoff, LS8b renewal sampled after expiry, LS8c admitted late commit, LS8d lost CAS" do
    %{lease: lease, clock: clock, store: store} =
      TestHelper.memory(hook: seam_hook([:before_lock, :after_clock, :before_write]))

    all = [before_lock: pass(), after_clock: pass(), before_write: pass()]
    assert {:held, _} = seamed(fn -> Lease.claim(lease, "k", "alice", @minute) end, all)
    # LS8: B takes over after expiry; A's renewal evaluated afterwards is refused, no record from A
    Clock.advance(clock, @minute * 1000)
    assert {:held, _} = seamed(fn -> Lease.claim(lease, "k", "bob", @minute) end, all)

    assert {:renewed, %{refused: %{"k" => %{reason: :not_holder, holder: "bob"}}}} =
             seamed(fn -> Lease.renew(lease, "alice", ["k"], @minute) end,
               before_lock: pass(),
               after_clock: pass()
             )

    assert length(TestHelper.rows(store, "k")) == 3

    # LS8b: the lease expires while the renewal waits before the lock -> sampled after expiry -> refused, nothing written
    assert {:held, _} = seamed(fn -> Lease.claim(lease, "b", "alice", @minute) end, all)

    assert {:renewed, %{refused: %{"b" => %{reason: :stale}}}} =
             seamed(fn -> Lease.renew(lease, "alice", ["b"], @minute) end,
               before_lock: fn _ -> Clock.advance(clock, @minute * 1000) end,
               after_clock: pass()
             )

    assert length(TestHelper.rows(store, "b")) == 1

    # LS8c: sampled live; the clock passes expiry after the sample; the commit is accepted with the earlier sample
    assert {:held, _} = seamed(fn -> Lease.claim(lease, "c", "alice", @minute) end, all)
    sample = Clock.sample(clock) |> elem(1)

    assert {:renewed, %{held: %{"c" => %{live: %{at: ^sample, until: until}}}}} =
             seamed(fn -> Lease.renew(lease, "alice", ["c"], 10 * @minute) end,
               before_lock: pass(),
               after_clock: fn _ -> Clock.advance(clock, 2 * @minute * 1000) end,
               before_write: pass()
             )

    assert until == sample + 10 * @minute * 1000
    assert {:ok, %{status: :active}} = Lease.status(lease, "c")
    assert %{"at" => ^sample} = Jason.decode!(List.last(TestHelper.rows(store, "c")).payload)
    # LS8d: a bypassing write between the read and the append loses the CAS; no stale write lands
    assert {:held, _} = seamed(fn -> Lease.claim(lease, "d", "alice", @minute) end, all)

    assert {:renewed, %{refused: %{"d" => %{reason: :lost_race, revision: 2}}}} =
             seamed(fn -> Lease.renew(lease, "alice", ["d"], @minute) end,
               before_lock: pass(),
               after_clock: pass(),
               before_write: fn _ -> TestHelper.forge!(store, "d", 1, [{"added", "bypass"}]) end
             )

    assert length(TestHelper.rows(store, "d")) == 2
  end

  test "LS9 future stamp is ambiguous for everyone; only seize recovers" do
    %{lease: lease, clock: clock} = TestHelper.memory()
    {:held, _} = Lease.claim(lease, "k", "alice", @minute)
    Clock.set(clock, @epoch - 10)

    assert {:ok, %{status: :ambiguous, reason: :future_stamp, holder: %{owner: "alice"}}} =
             Lease.status(lease, "k")

    assert {:lease_refused, %{reason: :ambiguous}} = Lease.claim(lease, "k", "bob", @minute)
    assert {:lease_refused, %{reason: :ambiguous}} = Lease.claim(lease, "k", "alice", @minute)

    assert {:renewed, %{refused: %{"k" => %{reason: :ambiguous}}}} =
             Lease.renew(lease, "alice", ["k"], @minute)

    assert {:lease_refused, %{reason: :ambiguous}} = Lease.release(lease, "k", "alice")
    assert {:lease_refused, %{reason: :ambiguous}} = Lease.hold(lease, "k", "alice")
    assert {:held, _} = Lease.seize(lease, "k", "op", @minute, :clock_regression)
    assert {:ok, %{status: :active, holder: %{owner: "op"}}} = Lease.status(lease, "k")
  end

  test "LS10 unreadable latest record is ambiguous; unknown holder reported nil; seize recovers" do
    %{lease: lease, store: store} = TestHelper.memory()
    {:held, _} = Lease.claim(lease, "k", "alice", @minute)
    :ok = Memory.corrupt(store, :records, {"k", 1}, %{payload: "garbage"})
    assert {:ok, %{status: :ambiguous, reason: :unreadable, holder: nil}} = Lease.status(lease, "k")

    assert {:lease_refused, %{reason: :unreadable, holder: nil}} =
             Lease.claim(lease, "k", "bob", @minute)

    assert {:lease_refused, %{reason: :unreadable}} = Lease.release(lease, "k", "alice")
    assert {:held, _} = Lease.seize(lease, "k", "op", @minute, :corrupt_record)

    assert %{"owner" => nil, "reason" => "corrupt_record"} =
             Jason.decode!(Enum.at(TestHelper.rows(store, "k"), 1).payload)

    # unknown version and malformed JSON forged through the Store
    TestHelper.forge!(store, "v", 0, [
      {"lease_claimed", ~s({"v":2,"owner":"x","at":1,"ttl_ms":1,"until":1001})}
    ])

    assert {:ok, %{status: :ambiguous, reason: :unreadable}} = Lease.status(lease, "v")
    TestHelper.forge!(store, "j", 0, [{"lease_claimed", "{not json"}])
    assert {:ok, %{status: :ambiguous, reason: :unreadable}} = Lease.status(lease, "j")
  end

  test "LS11 crash between steps: lost reply then confirm, superseded, atomic terminal batch and rollback" do
    %{lease: lease, store: store} = TestHelper.memory()
    :ok = Memory.fault(store, :append, :reply_loss)
    assert {:indeterminate, info} = Lease.claim(lease, "k", "alice", @minute)
    assert {:committed, 1} = Lease.confirm(lease, info)
    assert {:held, _} = Lease.hold(lease, "k", "alice")
    :ok = Memory.fault(store, :append, :rollback)
    assert {:indeterminate, info2} = Lease.claim(lease, "s", "alice", @minute)
    assert {:unknown, :unfenced} = Lease.confirm(lease, info2)
    {:held, _} = Lease.claim(lease, "s", "bob", @minute)
    assert :superseded = Lease.confirm(lease, info2)
    # LS11c terminal batch: terminal record + release in one append; rollback leaves neither
    {:held, h} = Lease.claim(lease, "t", "alice", @minute)
    :ok = Memory.fault(store, :append, :rollback)
    assert {:indeterminate, _} = Lease.complete(lease, h, [{"done", 1, "result"}])
    assert length(TestHelper.rows(store, "t")) == 1

    assert {:completed, %{key: "t", owner: "alice", revision: 3}} =
             Lease.complete(lease, h, [{"done", 1, "result"}])

    assert [_, done, released] = TestHelper.rows(store, "t")
    assert done.kind == "done"

    assert %{"reason" => "terminal", "owner" => "alice", "by" => "alice"} =
             Jason.decode!(released.payload)

    assert {:ok, %{status: :free}} = Lease.status(lease, "t")
  end

  test "LS13 clock unavailable writes nothing" do
    %{lease: lease, clock: clock, store: store} = TestHelper.memory()
    Clock.fail(clock, true)
    assert {:error, :clock_unavailable} = Lease.claim(lease, "k", "alice", @minute)
    assert {:error, :clock_unavailable} = Lease.status(lease, "k")
    assert TestHelper.rows(store, "k") == []
    Clock.fail(clock, false)
    assert {:held, _} = Lease.claim(lease, "k", "alice", @minute)
  end

  test "LS14 input validation and construction pairing" do
    %{lease: lease, store: store, clock: clock} = TestHelper.memory()
    assert {:error, {:invalid, :key}} = Lease.claim(lease, "", "alice", @minute)

    assert {:error, {:invalid, :owner}} =
             Lease.claim(lease, "k", String.duplicate("a", 201), @minute)

    assert {:error, {:invalid, :ttl_ms}} = Lease.claim(lease, "k", "alice", 0)
    assert {:error, {:invalid, :ttl_ms}} = Lease.claim(lease, "k", "alice", Record.max_ttl_ms() + 1)
    assert {:error, {:invalid, :limit}} = Lease.claim_expired(lease, "a", @minute, 0, ["k"])

    assert {:error, {:invalid, :candidates}} =
             Lease.claim_expired(lease, "a", @minute, 1, ["k", "k"])

    assert {:error, {:invalid, :keys}} = Lease.renew(lease, "a", [], @minute)

    assert {:error, {:invalid, :reason}} =
             Lease.seize(lease, "k", "a", @minute, "operator_takeover")

    assert {:error, {:invalid, :held}} = Lease.write(lease, %{owner: "a"}, [{"added", 1, "x"}])

    assert {:error, {:invalid, :fold}} =
             Lease.new(
               store: store,
               fold: %{TestHelper.fold() | kinds: %{"added" => :state_bearing}},
               limits: TestHelper.limits(),
               clock: {:manual, clock}
             )

    assert {:error, {:invalid, :limits}} =
             Lease.new(
               store: store,
               fold: TestHelper.fold(),
               limits: %{TestHelper.limits() | max_batch_size: 1},
               clock: {:manual, clock}
             )

    assert {:error, {:invalid, :clock}} =
             Lease.new(
               store: store,
               fold: TestHelper.fold(),
               limits: TestHelper.limits(),
               clock: :store
             )
  end

  test "LS15 pruned latest record is ambiguous; retention_bound keeps it; LS17 self-contained renewal survives retention" do
    %{lease: lease, store: store, clock: clock} = TestHelper.memory()
    {:held, h} = Lease.claim(lease, "k", "alice", @minute)
    {:held, h} = Lease.write(lease, h, [{"added", 1, "x"}])
    Clock.advance(clock, 1_000)
    {:renewed, %{held: %{"k" => _}}} = Lease.renew(lease, "alice", ["k"], @minute)

    assert [
             %{sequence: 1, kind: "lease_claimed"},
             %{sequence: 2, kind: "added"},
             %{sequence: 3, kind: "lease_renewed"}
           ] = TestHelper.rows(store, "k")

    assert {:ok, %{through: 2}} = Lease.retention_bound(lease, "k")
    _ = TestHelper.checkpoint(store, "k")

    # LS17: retain through 1 (the claim) keeps the renewal visible; the self-contained renewal reads active
    :ok = TestHelper.retain!(store, "k", 2)

    assert {:ok, %{status: :active, holder: %{owner: "alice"}, low_water: 2}} =
             Lease.status(lease, "k")

    # LS15: retain through the renewal -> pruned prefix -> ambiguous; seize recovers
    :ok = TestHelper.retain!(store, "k", 3)
    assert {:ok, %{status: :ambiguous, reason: :pruned_prefix}} = Lease.status(lease, "k")
    assert {:lease_refused, %{reason: :pruned_prefix}} = Lease.claim(lease, "k", "bob", @minute)
    assert {:held, _} = Lease.seize(lease, "k", "op", @minute, :pruned_prefix)
    assert {:ok, %{status: :active}} = Lease.status(lease, "k")
    _ = h
  end

  test "LS16b Memory retention: serialized through the owner, and a bypass detected after the fact" do
    %{lease: lease, store: store, clock: clock} =
      TestHelper.memory(hook: seam_hook([:before_write]))

    seams = [before_write: pass()]
    assert {:held, h} = seamed(fn -> Lease.claim(lease, "k", "alice", @minute) end, seams)
    assert {:held, _} = seamed(fn -> Lease.write(lease, h, [{"added", 1, "x"}]) end, seams)
    {_, replay} = TestHelper.checkpoint(store, "k")
    # (a) through the owner: the Store's retain, serialized with the sections
    assert {:committed, 1} =
             Elzoo.Lease.Memory.retain(lease.backend, "k", 0, 1, :crypto.strong_rand_bytes(16))

    assert {:ok, %{status: :ambiguous, reason: :pruned_prefix, low_water: 1}} =
             Lease.status(lease, "k")

    assert {:held, _} =
             seamed(fn -> Lease.seize(lease, "k", "op", @minute, :pruned_prefix) end, seams)

    # (b) bypass: a direct Store retain between the section's read and its append prunes the latest record
    Clock.advance(clock, 1_000)
    _ = TestHelper.checkpoint(store, "k", replay)

    assert {:renewed, %{held: %{"k" => %{retention_observed: true, live: %{revision: 5}}}}} =
             seamed(fn -> Lease.renew(lease, "op", ["k"], @minute) end,
               before_write: fn _ -> :ok = TestHelper.retain!(store, "k", 4) end
             )

    assert {:ok, %{status: :active, holder: %{owner: "op"}, low_water: 4}} =
             Lease.status(lease, "k")
  end

  test "LS18 clock regression on a free key is refused by the gate; LS25 the full 100 -> 90 -> 95 terminal sequence" do
    %{lease: lease, clock: clock} = TestHelper.memory(now: 100)
    {:held, _} = Lease.claim(lease, "f", "alice", 1)
    Clock.set(clock, 100_000)
    assert {:free, _} = Lease.release(lease, "f", "alice")
    Clock.set(clock, 90_000)
    assert {:lease_refused, %{reason: :regression}} = Lease.claim(lease, "f", "bob", @minute)
    assert {:held, _} = Lease.seize(lease, "f", "op", @minute, :clock_regression)
    # LS25
    Clock.set(clock, 100)
    {:held, h} = Lease.claim(lease, "t", "alice", @minute)
    assert %{live: %{at: 100}} = h
    Clock.set(clock, 90)
    assert {:lease_refused, %{reason: :regression}} = Lease.complete(lease, h, [{"done", 1, "r"}])
    assert length(TestHelper.rows(lease.store, "t")) == 1
    Clock.set(clock, 95)

    assert {:ok, %{status: :ambiguous, reason: :future_stamp, holder: %{owner: "alice", at: 100}}} =
             Lease.status(lease, "t")

    assert {:lease_refused, %{reason: :regression}} = Lease.complete(lease, h, [{"done", 1, "r"}])

    assert {:renewed, %{refused: %{"t" => %{reason: :ambiguous}}}} =
             Lease.renew(lease, "alice", ["t"], @minute)

    assert {:lease_refused, %{reason: :ambiguous}} = Lease.release(lease, "t", "alice")
    assert {:held, s} = Lease.seize(lease, "t", "op", @minute, :clock_regression)
    assert %{live: %{at: 95, revision: 3}} = s

    assert %{"reason" => "clock_regression", "owner" => "alice", "by" => "op", "at" => 95} =
             Jason.decode!(Enum.at(TestHelper.rows(lease.store, "t"), 1).payload)

    assert {:ok, %{status: :active, holder: %{owner: "op"}}} = Lease.status(lease, "t")
    assert {:fenced, %{expected: 1, observed: 3}} = Lease.complete(lease, h, [{"done", 1, "r"}])
    assert {:completed, %{revision: 5}} = Lease.complete(lease, s, [{"done", 1, "r"}])
  end

  test "LS20 a completed receipt is not a lease; LS21 renew batch over mixed keys" do
    %{lease: lease, clock: clock} = TestHelper.memory()
    {:held, h} = Lease.claim(lease, "k", "alice", @minute)
    assert {:completed, receipt} = Lease.complete(lease, h, [{"done", 1, "r"}])
    refute Map.has_key?(receipt, :live)
    assert {:error, {:invalid, :held}} = Lease.write(lease, receipt, [{"added", 1, "x"}])
    assert {:error, {:invalid, :held}} = Lease.complete(lease, receipt, [{"done", 1, "x"}])
    assert {:fenced, _} = Lease.write(lease, h, [{"added", 1, "x"}])
    assert {:fenced, _} = Lease.complete(lease, h, [{"done", 1, "x"}])

    assert {:error, {:invalid, :items}} =
             Lease.complete(lease, h, [{"done", 1, "x"}], [{"sink", "e"}])

    {:held, _} = Lease.claim(lease, "mine", "alice", @minute)
    {:held, _} = Lease.claim(lease, "theirs", "bob", @minute)
    {:held, _} = Lease.claim(lease, "old", "alice", 1)
    Clock.advance(clock, 2_000)
    assert {:renewed, r} = Lease.renew(lease, "alice", ~w(mine theirs old missing), @minute)
    assert r.keys == ["mine"]

    assert %{
             "theirs" => %{reason: :not_holder},
             "old" => %{reason: :stale},
             "missing" => %{reason: :free}
           } = r.refused

    assert r.errors == %{}
  end

  test "Devin findings: the owner serializes the holder's write; a modifying call waits instead of failing; fold and limits come from the Store" do
    %{lease: lease, store: store, clock: clock} =
      TestHelper.memory(hook: seam_hook([:before_write]))

    seams = [before_write: pass()]
    assert {:held, a} = seamed(fn -> Lease.claim(lease, "a", "alice", @minute) end, seams)

    # a claim on another key is held at its seam; a holder write started meanwhile waits for the owner
    test = self()

    assert {:held, _} =
             seamed(fn -> Lease.claim(lease, "b", "bob", @minute) end,
               before_write: fn _ ->
                 writer = Task.async(fn -> Lease.write(lease, a, [{"added", 1, "x"}]) end)
                 Process.sleep(100)
                 refute Task.yield(writer, 0), "the holder's write bypassed the owner"
                 send(test, {:writer, writer})
               end
             )

    writer =
      receive do
        {:writer, w} -> w
      end

    # the write runs in its own owner section afterwards (and passes the seam itself)
    receive do
      {:before_write, "a", owner} -> send(owner, {:continue, :before_write})
    after
      5_000 -> raise "the holder's write did not reach the owner"
    end

    assert {:held, %{live: %{revision: 2}}} = Task.await(writer, 5_000)
    # the write itself passes the :before_write seam too
    assert {:held, %{live: %{revision: 3}}} =
             seamed(
               fn ->
                 Lease.write(lease, %{a | live: %{a.live | revision: 2}}, [{"added", 1, "y"}])
               end,
               seams
             )

    # fold and limits are the Store's: a different fold or limits is refused, equal ones are accepted
    assert {:error, {:invalid, :fold}} =
             Lease.new(
               store: store,
               fold: %{TestHelper.fold() | versions: [1, 2]},
               clock: {:manual, clock}
             )

    assert {:error, {:invalid, :limits}} =
             Lease.new(
               store: store,
               limits: %{TestHelper.limits() | max_batch_size: 3},
               clock: {:manual, clock}
             )

    GenServer.stop(lease.backend.owner)
    assert {:ok, _} = Lease.new(store: store, clock: {:manual, clock})
  end

  test "Devin finding 5: an owner exit during the holder's write is an unknown outcome; confirm stays behind that owner" do
    %{lease: lease, store: store} = TestHelper.memory(hook: seam_hook([:before_write]))
    seams = [before_write: pass()]
    assert {:held, a} = seamed(fn -> Lease.claim(lease, "a", "alice", @minute) end, seams)

    assert {:indeterminate, %{cause: :unavailable, records: [_]} = info} =
             seamed(fn -> Lease.write(lease, a, [{"added", 1, "x"}]) end,
               before_write: fn _ -> Process.exit(lease.backend.owner, :kill) end
             )

    assert {:error, :unavailable} = Lease.confirm(lease, info)
    assert length(TestHelper.rows(store, "a")) == 1
  end

  test "confirm/2 is read-only but serialized through the Memory owner" do
    %{lease: lease, store: store} =
      TestHelper.memory(hook: seam_hook([:before_write, :before_confirm]))

    assert {:held, _} =
             seamed(fn -> Lease.claim(lease, "a", "alice", @minute) end,
               before_write: pass()
             )

    [row] = TestHelper.rows(store, "a")
    test = self()

    assert {:held, _} =
             seamed(fn -> Lease.claim(lease, "b", "bob", @minute) end,
               before_write: fn _ ->
                 confirmer =
                   Task.async(fn ->
                     Lease.confirm(lease, %{
                       stream: "a",
                       expected: 0,
                       nonce: row.nonce,
                       records: [row]
                     })
                   end)

                 Process.sleep(100)
                 refute Task.yield(confirmer, 0), "confirm/2 bypassed the owner"
                 send(test, {:confirmer, confirmer})
               end
             )

    confirmer =
      receive do
        {:confirmer, task} -> task
      after
        5_000 -> raise "confirm/2 did not queue behind the owner"
      end

    receive do
      {:before_confirm, "a", owner} ->
        assert owner == lease.backend.owner
        send(owner, {:continue, :before_confirm})
    after
      5_000 -> raise "confirm/2 did not execute in the owner"
    end

    assert {:committed, 1} = Task.await(confirmer, 5_000)
  end

  test "confirm/2 is a bounded read while the Memory owner is occupied" do
    test = self()

    hook = fn
      :before_write, %{key: "b", owner: owner} ->
        send(test, {:blocked_before_write, owner})

        receive do
          :release_before_write -> :ok
        after
          10_000 -> raise "owner remained blocked after the confirmation timeout"
        end

      _, _ ->
        :ok
    end

    %{lease: lease, store: store} = TestHelper.memory(timeout_ms: 20, hook: hook)

    assert {:held, _} = Lease.claim(lease, "a", "alice", @minute)

    [row] = TestHelper.rows(store, "a")
    writer = Task.async(fn -> Lease.claim(lease, "b", "bob", @minute) end)

    owner =
      receive do
        {:blocked_before_write, owner} -> owner
      after
        5_000 -> raise "owner did not block before the competing write"
      end

    confirmer =
      Task.async(fn ->
        Lease.confirm(lease, %{stream: "a", expected: 0, nonce: row.nonce, records: [row]})
      end)

    assert {:error, :contended} = Task.await(confirmer, lease.backend.timeout + 6_000)
    send(owner, :release_before_write)
    assert {:held, _} = Task.await(writer, 5_000)
  end

  test "LS27 duplicate owners on the double are rejected; the owner's section serializes" do
    %{lease: lease, store: store, clock: clock} = TestHelper.memory()

    assert {:error, {:invalid, :duplicate_owner}} =
             Lease.new(
               store: store,
               fold: TestHelper.fold(),
               limits: TestHelper.limits(),
               clock: {:manual, clock}
             )

    GenServer.stop(lease.backend.owner)

    assert {:ok, _} =
             Lease.new(
               store: store,
               fold: TestHelper.fold(),
               limits: TestHelper.limits(),
               clock: {:manual, clock}
             )
  end

  test "config and control evidence: construction-time settings, seize and release command results, hooks optional" do
    %{lease: lease} = TestHelper.memory(timeout_ms: 1_000)
    assert lease.backend.timeout == 1_000
    assert {:held, _} = Lease.claim(lease, "k", "alice", @minute)
    assert {:held, %{owner: "op"}} = Lease.seize(lease, "k", "op", @minute, :operator_takeover)
    assert {:free, %{revision: 4}} = Lease.release(lease, "k", "op")
    assert {:free, %{revision: 4}} = Lease.release(lease, "k", "op")

    assert Lease.kinds() == %{
             "lease_claimed" => :non_state_bearing,
             "lease_renewed" => :non_state_bearing,
             "lease_released" => :non_state_bearing,
             "lease_seized" => :non_state_bearing
           }

    assert :terminal in Lease.reasons()
    # the ready replay advances over lease records without calling the consumer reducer
    rows = TestHelper.rows(lease.store, "k")
    replay = Log.replay(rows, 4, TestHelper.fold())
    assert %{model: 0, cursor: {4, false, []}} = replay
  end

  # ELZ-551: integration/sql's lookup migration (ELZ-454) adds the nullable lookup_key column and
  # its bounds CHECK. The pure OD-1a comparison accepts the two only together and only in exactly
  # their definitions; every other shape stays refused. Synthetic catalog rows, no server needed.
  test "OD-1a lookup group: accepted whole and exact; a half group, a look-alike or another extra fails closed" do
    columns =
      for {t, c, ty, n, d} <- [
            {"elzoo_log_heads", "stream", "text", "NO", nil},
            {"elzoo_log_heads", "revision", "bigint", "NO", nil},
            {"elzoo_log_heads", "low_water", "bigint", "NO", "0"},
            {"elzoo_log_heads", "last_retention_nonce", "bytea", "YES", nil},
            {"elzoo_log_heads", "last_retention_digest", "bytea", "YES", nil},
            {"elzoo_log_heads", "last_retention_expected", "bigint", "YES", nil},
            {"elzoo_log_heads", "last_retention_through", "bigint", "YES", nil},
            {"elzoo_log_records", "stream", "text", "NO", nil},
            {"elzoo_log_records", "sequence", "bigint", "NO", nil},
            {"elzoo_log_records", "kind", "text", "NO", nil},
            {"elzoo_log_records", "schema_version", "integer", "NO", nil},
            {"elzoo_log_records", "payload", "bytea", "NO", nil},
            {"elzoo_log_records", "nonce", "bytea", "NO", nil},
            {"elzoo_log_records", "digest", "bytea", "NO", nil}
          ],
          do: [t, c, ty, n, d]

    before_18 = [
      ["elzoo_log_heads", "elzoo_log_heads_pkey", "p", "PRIMARY KEY (stream)"],
      [
        "elzoo_log_heads",
        "elzoo_head_bounds",
        "c",
        "CHECK (((revision >= 0) AND (low_water >= 0) AND (low_water <= revision)))"
      ],
      ["elzoo_log_records", "elzoo_log_records_pkey", "p", "PRIMARY KEY (stream, sequence)"],
      [
        "elzoo_log_records",
        "elzoo_record_bounds",
        "c",
        "CHECK (((sequence > 0) AND (schema_version > 0) AND (octet_length(nonce) = 16) AND (octet_length(digest) = 32)))"
      ]
    ]

    since_18 =
      before_18 ++
        for [t, c, _, "NO", _] <- columns, do: [t, "#{t}_#{c}_not_null", "n", "NOT NULL #{c}"]

    column = ["elzoo_log_records", "lookup_key", "text", "YES", nil]

    check = [
      "elzoo_log_records",
      "elzoo_record_lookup_key_bounds",
      "c",
      "CHECK (((lookup_key IS NULL) OR ((octet_length(lookup_key) >= 1) AND (octet_length(lookup_key) <= 512))))"
    ]

    shape = &Elzoo.Lease.Postgres.compare_shape/3
    unexpected = fn {:schema, %{records: r}} -> {r.columns.unexpected, r.constraints.unexpected} end
    as_tuple = fn [_ | rest] -> List.to_tuple(rest) end

    # The whole group, exact: accepted on both server generations.
    assert :ok = shape.(columns ++ [column], before_18 ++ [check], 170_011)
    assert :ok = shape.(columns ++ [column], since_18 ++ [check], 190_000)

    # A half group: each present member is unexpected.
    assert unexpected.(shape.(columns ++ [column], since_18, 190_000)) == {[as_tuple.(column)], []}
    assert unexpected.(shape.(columns, since_18 ++ [check], 190_000)) == {[], [as_tuple.(check)]}

    # Look-alikes: another type, NOT NULL with a default, another bound.
    # One fact changed at a time, each with the exact CHECK: the type, the nullability, the default.
    for bad_column <- [
          ["elzoo_log_records", "lookup_key", "bytea", "YES", nil],
          ["elzoo_log_records", "lookup_key", "text", "NO", nil],
          ["elzoo_log_records", "lookup_key", "text", "YES", "'zz'::text"]
        ] do
      result = shape.(columns ++ [bad_column], since_18 ++ [check], 190_000)
      assert unexpected.(result) == {[as_tuple.(bad_column)], [as_tuple.(check)]}
      assert {:schema, %{records: %{columns: %{missing: []}, constraints: %{missing: []}}}} = result
    end

    # The exact CHECK added NOT VALID renders with " NOT VALID" appended: another definition.
    not_valid = List.replace_at(check, 3, List.last(check) <> " NOT VALID")

    assert unexpected.(shape.(columns ++ [column], since_18 ++ [not_valid], 190_000)) ==
             {[as_tuple.(column)], [as_tuple.(not_valid)]}

    wide = List.replace_at(check, 3, String.replace(List.last(check), "512", "1024"))

    assert unexpected.(shape.(columns ++ [column], since_18 ++ [wide], 190_000)) ==
             {[as_tuple.(column)], [as_tuple.(wide)]}

    # The whole group plus a NOT NULL row for lookup_key, or plus another extra column or
    # constraint: only the extra is unexpected.
    nn = ["elzoo_log_records", "elzoo_log_records_lookup_key_not_null", "n", "NOT NULL lookup_key"]

    assert unexpected.(shape.(columns ++ [column], since_18 ++ [check, nn], 190_000)) ==
             {[], [as_tuple.(nn)]}

    extra = ["elzoo_log_records", "extra", "integer", "YES", nil]

    assert unexpected.(shape.(columns ++ [column, extra], since_18 ++ [check], 190_000)) ==
             {[as_tuple.(extra)], []}

    other = ["elzoo_log_records", "elzoo_record_other", "c", "CHECK ((sequence < 10))"]

    assert unexpected.(shape.(columns ++ [column], since_18 ++ [check, other], 190_000)) ==
             {[], [as_tuple.(other)]}

    # The CHECK's name on another column's condition, with no lookup_key: refused.
    check_only = List.replace_at(check, 3, "CHECK (((kind IS NULL) OR (octet_length(kind) >= 1)))")

    assert unexpected.(shape.(columns, since_18 ++ [check_only], 190_000)) ==
             {[], [as_tuple.(check_only)]}

    # The catalog read gives is_generated, is_identity and domain_name too (ELZ-551). Plain rows
    # of all eight fields are accepted; a generated, identity or domain column equals no pin.
    plain8 = fn rows -> Enum.map(rows, &(&1 ++ ["NEVER", "NO", nil])) end
    assert :ok = shape.(plain8.(columns ++ [column]), since_18 ++ [check], 190_000)

    # One plainness fact changed at a time, each with the exact CHECK: generated, identity, domain.
    # The column is reported with its facts and the CHECK with it (the group is not whole).
    for {extra, reason} <- [
          {["ALWAYS", "NO", nil], %{is_generated: "ALWAYS", is_identity: "NO", domain_name: nil}},
          {["NEVER", "YES", nil], %{is_generated: "NEVER", is_identity: "YES", domain_name: nil}},
          {["NEVER", "NO", "lk"], %{is_generated: "NEVER", is_identity: "NO", domain_name: "lk"}}
        ] do
      look = column ++ extra

      assert {:schema,
              %{
                records: %{
                  columns: %{missing: [], unexpected: [{"lookup_key", "text", "YES", nil, ^reason}]},
                  constraints: %{missing: [], unexpected: unexpected_constraints}
                }
              }} = shape.(plain8.(columns) ++ [look], since_18 ++ [check], 190_000)

      assert unexpected_constraints == [as_tuple.(check)]
    end

    identity =
      Enum.map(plain8.(columns), fn
        ["elzoo_log_records", "sequence" | _] = row -> List.replace_at(row, 6, "YES")
        row -> row
      end)

    assert {:schema,
            %{
              records: %{
                columns: %{
                  missing: [{"sequence", "bigint", "NO", nil}],
                  unexpected: [{"sequence", "bigint", "NO", nil, %{is_identity: "YES"}}]
                }
              }
            }} =
             shape.(identity, since_18, 190_000)
  end

  # ELZ-416: PostgreSQL 18 and later also list each NOT NULL column as a pg_constraint row
  # (contype n). The pure OD-1a comparison of Elzoo.Lease.Postgres runs here over synthetic
  # catalog rows of migration v1, so no server of either version is needed.
  test "OD-1a on PostgreSQL 18+: one NOT NULL row per NOT NULL column (numeric name suffix allowed); another name, column or table, a second, missing or older-server row fails closed" do
    columns = [
      ["elzoo_log_heads", "stream", "text", "NO", nil],
      ["elzoo_log_heads", "revision", "bigint", "NO", nil],
      ["elzoo_log_heads", "low_water", "bigint", "NO", "0"],
      ["elzoo_log_heads", "last_retention_nonce", "bytea", "YES", nil],
      ["elzoo_log_heads", "last_retention_digest", "bytea", "YES", nil],
      ["elzoo_log_heads", "last_retention_expected", "bigint", "YES", nil],
      ["elzoo_log_heads", "last_retention_through", "bigint", "YES", nil],
      ["elzoo_log_records", "stream", "text", "NO", nil],
      ["elzoo_log_records", "sequence", "bigint", "NO", nil],
      ["elzoo_log_records", "kind", "text", "NO", nil],
      ["elzoo_log_records", "schema_version", "integer", "NO", nil],
      ["elzoo_log_records", "payload", "bytea", "NO", nil],
      ["elzoo_log_records", "nonce", "bytea", "NO", nil],
      ["elzoo_log_records", "digest", "bytea", "NO", nil]
    ]

    before_18 = [
      ["elzoo_log_heads", "elzoo_log_heads_pkey", "p", "PRIMARY KEY (stream)"],
      [
        "elzoo_log_heads",
        "elzoo_head_bounds",
        "c",
        "CHECK (((revision >= 0) AND (low_water >= 0) AND (low_water <= revision)))"
      ],
      ["elzoo_log_records", "elzoo_log_records_pkey", "p", "PRIMARY KEY (stream, sequence)"],
      [
        "elzoo_log_records",
        "elzoo_record_bounds",
        "c",
        "CHECK (((sequence > 0) AND (schema_version > 0) AND (octet_length(nonce) = 16) AND (octet_length(digest) = 32)))"
      ]
    ]

    not_null = fn table, column ->
      [table, "#{table}_#{column}_not_null", "n", "NOT NULL #{column}"]
    end

    since_18 = before_18 ++ for [t, c, _, "NO", _] <- columns, do: not_null.(t, c)
    assert length(since_18) == length(before_18) + 10
    shape = &Elzoo.Lease.Postgres.compare_shape/3

    # migration v1 as each server lists it
    assert :ok = shape.(columns, before_18, 170_011)
    assert :ok = shape.(columns, since_18, 180_000)
    assert :ok = shape.(columns, since_18, 190_000)

    # the rows of PostgreSQL 18 on an older server, and the rows of an older server on 19
    assert {:schema, %{records: %{constraints: %{missing: [], unexpected: unexpected}}}} =
             shape.(columns, since_18, 179_999)

    assert {"elzoo_log_records_digest_not_null", "n", "NOT NULL digest"} in unexpected
    assert length(unexpected) == 7

    assert {:schema, %{heads: %{constraints: %{missing: missing, unexpected: []}}}} =
             shape.(columns, before_18, 190_000)

    assert {"elzoo_log_heads_revision_not_null", "n", "NOT NULL revision"} in missing
    assert length(missing) == 3

    # one NOT NULL row missing, one on a nullable column, renamed, another rendering
    revision = not_null.("elzoo_log_heads", "revision")
    digest = not_null.("elzoo_log_records", "digest")

    assert {:schema,
            %{
              heads: %{
                constraints: %{
                  missing: [{"elzoo_log_heads_revision_not_null", "n", "NOT NULL revision"}],
                  unexpected: []
                }
              }
            }} = shape.(columns, since_18 -- [revision], 190_000)

    assert {:schema,
            %{
              heads: %{
                constraints: %{
                  missing: [],
                  unexpected: [
                    {"elzoo_log_heads_last_retention_nonce_not_null", "n",
                     "NOT NULL last_retention_nonce"}
                  ]
                }
              }
            }} =
             shape.(
               columns,
               since_18 ++ [not_null.("elzoo_log_heads", "last_retention_nonce")],
               190_000
             )

    for other <- [
          ["elzoo_log_records", "digest_required", "n", "NOT NULL digest"],
          [
            "elzoo_log_records",
            "elzoo_log_records_digest_not_null",
            "n",
            "NOT NULL digest NO INHERIT"
          ]
        ] do
      assert {:schema,
              %{
                records: %{
                  constraints: %{
                    missing: [{"elzoo_log_records_digest_not_null", "n", "NOT NULL digest"}],
                    unexpected: [unexpected]
                  }
                }
              }} = shape.(columns, (since_18 -- [digest]) ++ [other], 190_000)

      assert unexpected == List.to_tuple(tl(other))
    end

    # PostgreSQL appends a number when the name is taken in the schema (ChooseConstraintName)
    suffixed = ["elzoo_log_heads", "elzoo_log_heads_revision_not_null1", "n", "NOT NULL revision"]
    without_revision = since_18 -- [revision]
    assert :ok = shape.(columns, without_revision ++ [suffixed], 190_000)

    for name <- [
          "elzoo_log_heads_revision_not_null12",
          "elzoo_log_heads_revision_not_null2147483647"
        ] do
      assert :ok =
               shape.(columns, without_revision ++ [List.replace_at(suffixed, 1, name)], 190_000)
    end

    # any other name for the same definition, including the other table's prefix and a suffix
    # that PostgreSQL never generates (zero, padded, signed, beyond the int4 range)
    for name <- [
          "elzoo_log_heads_revision_not_null_1",
          "elzoo_log_heads_revision_not_nullx",
          "elzoo_log_heads_revision_notnull1",
          "elzoo_log_records_revision_not_null",
          "x_elzoo_log_heads_revision_not_null",
          "elzoo_log_heads_revision_not_null0",
          "elzoo_log_heads_revision_not_null01",
          "elzoo_log_heads_revision_not_null+1",
          "elzoo_log_heads_revision_not_null2147483648"
        ] do
      assert {:schema,
              %{
                heads: %{
                  constraints: %{
                    missing: [{"elzoo_log_heads_revision_not_null", "n", "NOT NULL revision"}],
                    unexpected: [{^name, "n", "NOT NULL revision"}]
                  }
                }
              }} =
               shape.(columns, without_revision ++ [List.replace_at(suffixed, 1, name)], 190_000)
    end

    # the right name over another column, and a second row for one column
    wrong_column = [
      "elzoo_log_heads",
      "elzoo_log_heads_revision_not_null",
      "n",
      "NOT NULL low_water"
    ]

    assert {:schema,
            %{
              heads: %{
                constraints: %{
                  missing: [{"elzoo_log_heads_revision_not_null", "n", "NOT NULL revision"}],
                  unexpected: [{"elzoo_log_heads_revision_not_null", "n", "NOT NULL low_water"}]
                }
              }
            }} = shape.(columns, without_revision ++ [wrong_column], 190_000)

    assert {:schema,
            %{
              heads: %{
                constraints: %{
                  missing: [],
                  unexpected: [{"elzoo_log_heads_revision_not_null1", "n", "NOT NULL revision"}]
                }
              }
            }} = shape.(columns, since_18 ++ [suffixed], 190_000)

    # a valid row moved to the other tracked table: missing on its own, unexpected on the other
    moved = ["elzoo_log_records" | tl(revision)]

    assert {:schema,
            %{
              heads: %{
                constraints: %{
                  missing: [{"elzoo_log_heads_revision_not_null", "n", "NOT NULL revision"}],
                  unexpected: []
                }
              },
              records: %{
                constraints: %{
                  missing: [],
                  unexpected: [{"elzoo_log_heads_revision_not_null", "n", "NOT NULL revision"}]
                }
              }
            }} = shape.(columns, without_revision ++ [moved], 190_000)

    # a suffixed row on an older server is unexpected like every other n row there
    assert {:schema,
            %{
              heads: %{
                constraints: %{
                  missing: [],
                  unexpected: [{"elzoo_log_heads_revision_not_null1", "n", "NOT NULL revision"}]
                }
              }
            }} = shape.(columns, before_18 ++ [suffixed], 170_011)

    # a NOT NULL column outside the pin, another constraint kind, a dropped NOT NULL
    extra = ["elzoo_log_heads", "extra", "integer", "NO", nil]

    assert {:schema,
            %{
              heads: %{
                columns: %{unexpected: [{"extra", "integer", "NO", nil}]},
                constraints: %{
                  missing: [],
                  unexpected: [{"elzoo_log_heads_extra_not_null", "n", "NOT NULL extra"}]
                }
              }
            }} =
             shape.(
               columns ++ [extra],
               since_18 ++ [not_null.("elzoo_log_heads", "extra")],
               190_000
             )

    unique = ["elzoo_log_heads", "elzoo_log_heads_revision_key", "u", "UNIQUE (revision)"]

    assert {:schema, %{heads: %{constraints: %{missing: [], unexpected: [{_, "u", _}]}}}} =
             shape.(columns, since_18 ++ [unique], 190_000)

    nullable =
      List.replace_at(columns, 1, ["elzoo_log_heads", "revision", "bigint", "YES", nil])

    assert {:schema,
            %{
              heads: %{
                columns: %{
                  missing: [{"revision", "bigint", "NO", nil}],
                  unexpected: [{"revision", "bigint", "YES", nil}]
                },
                constraints: %{
                  missing: [{"elzoo_log_heads_revision_not_null", "n", "NOT NULL revision"}]
                }
              }
            }} = shape.(nullable, since_18 -- [revision], 190_000)
  end

  # ── ELZ-519: the holder's write and complete refuse lease record kinds ──

  # `fun`'s result and the number of calls of `mfa` during it, in any process
  # (`:call_count` needs no process trace flag).
  defp counted(mfa, fun) do
    1 = :erlang.trace_pattern(mfa, true, [:call_count])

    try do
      result = fun.()
      {:call_count, n} = :erlang.trace_info(mfa, :call_count)
      {result, n}
    after
      :erlang.trace_pattern(mfa, false, [:call_count])
    end
  end

  defp memory_write(lease, held, records),
    do: counted({Elzoo.Lease.Memory, :store_write, 6}, fn -> Lease.write(lease, held, records) end)

  defp lease_spec("lease_released", owner, at),
    do: {"lease_released", 1, Record.release_payload(owner, owner, at, :released)}

  defp lease_spec(kind, owner, at), do: {kind, 1, Record.holder_payload(owner, at, @minute)}

  defp snapshot(lease, store, key) do
    {:ok, s} = Lease.status(lease, key)
    {Map.take(s, [:status, :holder, :revision]), TestHelper.rows(store, key)}
  end

  test "ELZ-519 write/4 refuses each lease kind and a mixed list before any adapter call; nothing is written" do
    %{lease: lease, store: store} = TestHelper.memory()
    {:held, h} = Lease.claim(lease, "k", "alice", @minute)
    before = snapshot(lease, store, "k")
    assert {%{status: :active, revision: 1}, [_]} = before

    for kind <- ~w(lease_claimed lease_renewed lease_seized lease_released) do
      assert {{:error, {:invalid, :records}}, 0} =
               memory_write(lease, h, [lease_spec(kind, "alice", @epoch)])

      assert snapshot(lease, store, "k") == before
    end

    # one lease kind refuses the whole list: the consumer record is not written
    assert {{:error, {:invalid, :records}}, 0} =
             memory_write(lease, h, [
               {"added", 1, "x"},
               lease_spec("lease_renewed", "alice", @epoch)
             ])

    assert snapshot(lease, store, "k") == before

    # a malformed list is rejected via Log.preflight/3 without raising or writing
    assert {:rejected, :unknown_kind} = Lease.write(lease, h, [:junk])
    assert snapshot(lease, store, "k") == before

    # control: a consumer write reaches the adapter once and commits
    assert {{:held, %{live: %{revision: 2}}}, 1} = memory_write(lease, h, [{"added", 1, "x"}])
  end

  test "ELZ-519 an expired holder cannot renew through write/4; a rival claim_expired takes the key" do
    %{lease: lease, store: store, clock: clock} = TestHelper.memory()
    {:held, h} = Lease.claim(lease, "k", "alice", 1_000)
    Clock.advance(clock, 2_000_000)
    {:ok, %{now: now, status: :stale}} = Lease.status(lease, "k")
    rows = TestHelper.rows(store, "k")

    assert {{:error, {:invalid, :records}}, 0} =
             memory_write(lease, h, [lease_spec("lease_renewed", "alice", now)])

    assert TestHelper.rows(store, "k") == rows
    assert {:ok, %{status: :stale, holder: %{owner: "alice"}}} = Lease.status(lease, "k")

    assert {:claimed, %{held: [%{owner: "bob", live: %{key: "k"}}]}} =
             Lease.claim_expired(lease, "bob", @minute, 1, ["k"])
  end

  test "ELZ-519 write/4 cannot release the lease; the holder stays active and a rival claim is refused" do
    %{lease: lease, store: store} = TestHelper.memory()
    {:held, h} = Lease.claim(lease, "k", "alice", @minute)
    before = snapshot(lease, store, "k")

    assert {{:error, {:invalid, :records}}, 0} =
             memory_write(lease, h, [lease_spec("lease_released", "alice", @epoch)])

    assert snapshot(lease, store, "k") == before
    assert {:ok, %{status: :active, holder: %{owner: "alice"}}} = Lease.status(lease, "k")

    assert {:lease_refused, %{reason: :active, holder: "alice"}} =
             Lease.claim(lease, "k", "bob", @minute)
  end

  test "ELZ-519 complete/4 refuses a lease kind among its records; nothing is written and the lease stays held" do
    %{lease: lease, store: store} = TestHelper.memory()
    {:held, h} = Lease.claim(lease, "k", "alice", @minute)
    before = snapshot(lease, store, "k")

    for kind <- ~w(lease_claimed lease_renewed lease_seized lease_released),
        records <- [
          [lease_spec(kind, "alice", @epoch)],
          [{"done", 1, "r"}, lease_spec(kind, "alice", @epoch)]
        ] do
      assert {:error, {:invalid, :records}} = Lease.complete(lease, h, records)
      assert snapshot(lease, store, "k") == before
    end

    assert {:ok, %{status: :active, holder: %{owner: "alice"}}} = Lease.status(lease, "k")
    assert {:held, h} = Lease.write(lease, h, [{"added", 1, "x"}])
    # the terminal complete still appends its own lease_released
    assert {:completed, %{revision: 4}} = Lease.complete(lease, h, [{"done", 1, "r"}])

    assert ~w(lease_claimed added done lease_released) ==
             Enum.map(TestHelper.rows(store, "k"), & &1.kind)
  end

  test "R9-21 Lease.new/1, renew/4, and claim_expired/5 refuse structs and improper lists without raising" do
    %{lease: lease, store: store} = TestHelper.memory()

    assert {:error, {:invalid, :opts}} = Lease.new(:not_a_list)
    assert {:error, {:invalid, :opts}} = Lease.new([{:store, store} | :bad])
    assert {:error, {:invalid, :fold}} = Lease.new(store: {Elzoo.DurableLog.Memory, %URI{}})

    assert {:error, {:invalid, :fold}} =
             Lease.new(store: {Elzoo.DurableLog.Memory, [{:fold, TestHelper.fold()} | :bad]})

    assert {:error, {:invalid, :limits}} =
             Lease.new(
               store: {Elzoo.DurableLog.Memory, %{fold: TestHelper.fold(), limits: %URI{}}},
               clock: {:manual, self()}
             )

    assert {:error, {:invalid, :keys}} = Lease.renew(lease, "alice", ["k" | :bad], @minute)

    assert {:error, {:invalid, :candidates}} =
             Lease.claim_expired(lease, "alice", @minute, 1, ["k" | :bad])
  end

  test "ELZ-519 Memory.store_write/6 called directly refuses lease-kind rows; the head revision does not move" do
    %{lease: lease, store: store} = TestHelper.memory()
    {:held, _} = Lease.claim(lease, "k", "alice", @minute)
    before = snapshot(lease, store, "k")

    direct = fn specs ->
      {:ok, rows, request} = Record.records("k", 1, specs, TestHelper.fold(), TestHelper.limits())
      Elzoo.Lease.Memory.store_write(lease.backend, "k", 1, rows, [], Map.delete(request, :records))
    end

    for kind <- ~w(lease_claimed lease_renewed lease_seized lease_released) do
      assert {:error, {:invalid, :records}} = direct.([lease_spec(kind, "alice", @epoch)])

      assert {:error, {:invalid, :records}} =
               direct.([{"added", 1, "x"}, lease_spec(kind, "alice", @epoch)])

      assert snapshot(lease, store, "k") == before
    end

    assert {:committed, 2} = direct.([{"added", 1, "x"}])
  end

  test "ELZ-519 the lease operations still write their own lease records" do
    %{lease: lease, store: store, clock: clock} = TestHelper.memory()
    {:held, _} = Lease.claim(lease, "a", "alice", 1)
    Clock.advance(clock, 2_000)
    {:claimed, %{held: [_]}} = Lease.claim_expired(lease, "bob", @minute, 1, ["a"])
    {:renewed, %{keys: ["a"]}} = Lease.renew(lease, "bob", ["a"], @minute)
    {:held, _} = Lease.seize(lease, "a", "op", @minute, :operator_takeover)
    {:free, _} = Lease.release(lease, "a", "op")
    {:held, c} = Lease.claim(lease, "a", "carol", @minute)
    {:completed, _} = Lease.complete(lease, c, [{"done", 1, "r"}])

    assert ~w(lease_claimed lease_released lease_claimed lease_renewed lease_released lease_seized
              lease_released lease_claimed done lease_released) ==
             Enum.map(TestHelper.rows(store, "a"), & &1.kind)
  end

  test "Wave 2: Lease.complete/4 refuses ambiguous keys (pruned_prefix and corrupt/unreadable latest lease record)" do
    # Pruned prefix: retaining past the latest lease record makes the key ambiguous;
    # complete/4 must refuse with :pruned_prefix instead of permitting completion.
    %{lease: lease, store: store} = TestHelper.memory()
    {:held, h} = Lease.claim(lease, "pruned-complete", "alice", @minute)
    assert {:held, h} = Lease.write(lease, h, [{"added", 1, "x"}])
    {_, _} = TestHelper.checkpoint(store, "pruned-complete")
    :ok = TestHelper.retain!(store, "pruned-complete", 2)

    assert {:lease_refused, %{reason: :pruned_prefix, status: :ambiguous, revision: 2}} =
             Lease.complete(lease, h, [{"done", 1, "r"}])

    # Unreadable/corrupt latest lease record: complete/4 must fail closed.
    %{lease: lease2, store: store2} = TestHelper.memory()
    {:held, h2} = Lease.claim(lease2, "corrupt-complete", "alice", @minute)
    Memory.corrupt(store2, :records, {"corrupt-complete", 1}, %{payload: "not-json"})

    assert {:lease_refused, %{status: :ambiguous, revision: 1}} =
             Lease.complete(lease2, h2, [{"done", 1, "r"}])
  end

  test "write/4 and complete/4 refuse malformed records/items and unwrap preflight rejections without raising" do
    %{lease: lease} = TestHelper.memory()
    {:held, h} = Lease.claim(lease, "malformed-write", "alice", @minute)

    # write/4 must unwrap {:rejected, reason} (never {:error, {:rejected, reason}}) and never raise.
    assert {:rejected, :empty_batch} = Lease.write(lease, h, [])
    assert {:rejected, :empty_batch} = Lease.write(lease, h, :not_a_list)
    assert {:rejected, :empty_batch} = Lease.write(lease, h, [{"added", 1, "x"} | :tail])
    assert {:rejected, :unknown_kind} = Lease.write(lease, h, [:not_a_tuple])
    assert {:rejected, :unknown_kind} = Lease.write(lease, h, [{:bad_kind, 1, "x"}])
    assert {:rejected, :unknown_kind} = Lease.write(lease, h, [{"unknown_kind", 1, "x"}])
    assert {:rejected, :unknown_kind} = Lease.write(lease, h, [{"added", 1, "x", "extra"}])
    assert {:rejected, :unsupported_version} = Lease.write(lease, h, [{"added", 99, "x"}])
    assert {:rejected, :record_too_large} = Lease.write(lease, h, [{"added", 1, 123}])
    assert {:error, {:invalid, :items}} = Lease.write(lease, h, [{"added", 1, "x"}], [:a | :b])

    # complete/4 must refuse improper lists and malformed tuples cleanly (never :unavailable).
    assert {:error, {:invalid, :records}} =
             Lease.complete(lease, h, [{"done", 1, "r"} | :tail])

    assert {:rejected, :unknown_kind} = Lease.complete(lease, h, [:not_a_tuple])
    assert {:rejected, :unknown_kind} = Lease.complete(lease, h, [{:bad_kind, 1, "r"}])
    assert {:rejected, :record_too_large} = Lease.complete(lease, h, [{"done", 1, 123}])
  end

  test "R11-9/R11-12: new/1 rejects non-positive or non-integer timeout_ms and fence rejects struct/bad stamps" do
    %{lease: lease, clock: clock} = TestHelper.memory()

    {:ok, mem_pid} =
      Elzoo.DurableLog.Memory.start_link(fold: TestHelper.fold(), limits: TestHelper.limits())

    fresh_store = Elzoo.DurableLog.Memory.store(mem_pid)

    for bad_timeout <- [0, -1, "100", :infinity, nil, 1.5] do
      assert {:error, {:invalid, :timeout_ms}} =
               Lease.new(
                 store: fresh_store,
                 fold: TestHelper.fold(),
                 limits: TestHelper.limits(),
                 clock: {:manual, clock},
                 timeout_ms: bad_timeout
               )
    end

    {:held, h} = Lease.claim(lease, "fence-stamps", "alice", @minute)

    for bad_held <- [
          put_in(h, [:live, :at], -1),
          put_in(h, [:live, :at], "not-int"),
          put_in(h, [:live, :until], -5),
          put_in(h, [:live, :until], 9_223_372_036_854_775_808),
          Map.put(h, :live, Map.put(h.live, :__struct__, FakeStruct)),
          Map.put(h, :__struct__, FakeStruct)
        ] do
      assert {:error, {:invalid, :held}} = Lease.write(lease, bad_held, [{"added", 1, "x"}])
      assert {:error, {:invalid, :held}} = Lease.complete(lease, bad_held, [{"done", 1, "r"}])
    end
  end

  test "R12-6: Lease.new/1 returns {:error, {:invalid, :store}} when Store tuple omits :pid or :repo" do
    {:ok, clock} = Clock.manual(1_000)
    on_exit(fn -> if Process.alive?(clock), do: Agent.stop(clock) end)

    assert {:error, {:invalid, :store}} =
             Lease.new(
               store:
                 {Elzoo.DurableLog.Memory, %{fold: TestHelper.fold(), limits: TestHelper.limits()}},
               clock: {:manual, clock}
             )

    assert {:error, {:invalid, :store}} =
             Lease.new(
               store:
                 {Elzoo.DurableLog.Postgres,
                  %{fold: TestHelper.fold(), limits: TestHelper.limits()}},
               clock: :store
             )

    assert {:error, {:invalid, :store}} =
             Elzoo.Lease.Postgres.new(
               {Elzoo.DurableLog.Postgres, %{repo: Elzoo.Repo, limits: TestHelper.limits()}},
               []
             )

    assert {:error, {:invalid, :store}} =
             Elzoo.Lease.Postgres.new(
               {Elzoo.DurableLog.Postgres, %{repo: Elzoo.Repo, fold: TestHelper.fold()}},
               []
             )
  end

  test "issue #1754: Record.reading/4 invokes Cure.Elzoo.Lease.reading_of/1 on every production event kind" do
    %{lease: lease, clock: clock, memory: mem} = TestHelper.memory()
    fold = TestHelper.fold()
    limits = TestHelper.limits()
    store = Elzoo.DurableLog.Memory.store(mem)

    assert {:module, @cure} = Code.ensure_loaded(@cure)

    # Trace calls to Cure.Elzoo.Lease.reading_of/1 via a dedicated tracer process.
    self_pid = self()

    tracer =
      spawn_link(fn ->
        Stream.repeatedly(fn ->
          receive do
            {:trace, ^self_pid, :call, mfa} ->
              send(self_pid, {:traced_call, mfa})
              :continue

            :stop ->
              :stop
          end
        end)
        |> Enum.take_while(&(&1 == :continue))
      end)

    :erlang.trace(self_pid, true, [:call, {:tracer, tracer}])
    :erlang.trace_pattern({@cure, :reading_of, 1}, true, [:local])

    try do
      assert {{:NoHolder, 0}, nil, nil} = Record.reading(nil, 0, fold, limits)
      assert_receive {:traced_call, {@cure, :reading_of, [{:EvRelease, 0}]}}

      assert {:Unreadable, nil, :pruned_prefix} = Record.reading(nil, 1, fold, limits)
      assert_receive {:traced_call, {@cure, :reading_of, [:EvUnreadable]}}

      # Produce real lease_claimed, lease_renewed, lease_released, and lease_seized rows.
      assert {:held, _} = Lease.claim(lease, "read/1", "alice", @minute)

      assert {:renewed, %{held: %{"read/1" => _}}} =
               Lease.renew(lease, "alice", ["read/1"], @minute)

      assert {:free, _} = Lease.release(lease, "read/1", "alice")
      assert {:held, _} = Lease.seize(lease, "read/1", "bob", @minute, :operator_takeover)

      {:ok, rows, _} = Log.read(store, "read/1", 1, 10)
      by_kind = Map.new(rows, &{&1.kind, &1})

      for {kind, tag, expected_owner} <- [
            {"lease_claimed", :EvClaim, "alice"},
            {"lease_renewed", :EvRenew, "alice"},
            {"lease_seized", :EvSeize, "bob"}
          ] do
        row = Map.fetch!(by_kind, kind)

        assert {{:HolderStamp, at, until}, ^expected_owner, nil} =
                 Record.reading(row, 0, fold, limits)

        assert_receive {:traced_call, {@cure, :reading_of, [{^tag, ^at, ^until}]}}
      end

      rel_row = Map.fetch!(by_kind, "lease_released")
      assert {{:NoHolder, at}, nil, nil} = Record.reading(rel_row, 0, fold, limits)
      assert_receive {:traced_call, {@cure, :reading_of, [{:EvRelease, ^at}]}}

      corrupt_row = %{rel_row | payload: "{not-json"}
      assert {:Unreadable, nil, :unreadable} = Record.reading(corrupt_row, 0, fold, limits)
      assert_receive {:traced_call, {@cure, :reading_of, [:EvUnreadable]}}
    after
      :erlang.trace(self_pid, false, [:call])
      :erlang.trace_pattern({@cure, :reading_of, 1}, false, [:local])
      send(tracer, :stop)
    end

    # Ensure clock stays usable after test
    assert {:ok, _} = Clock.sample(clock)
  end

  test "issue #1754: timeout_ms upper bound, until overflow refusal, and Clock stamp bounds" do
    max_timeout = Lease.max_timeout_ms()
    assert max_timeout == 2_147_483_647

    {:ok, clock} = Clock.manual(@epoch)
    on_exit(fn -> if Process.alive?(clock), do: Agent.stop(clock) end)

    {:ok, mem_pid} =
      Elzoo.DurableLog.Memory.start_link(fold: TestHelper.fold(), limits: TestHelper.limits())

    on_exit(fn -> if Process.alive?(mem_pid), do: GenServer.stop(mem_pid) end)
    fresh_store = Elzoo.DurableLog.Memory.store(mem_pid)

    # Above 2_147_483_647 is rejected by Lease.new/1 and both adapter constructors.
    for bad_timeout <- [max_timeout + 1, 4_294_967_296, 10_000_000_000] do
      assert {:error, {:invalid, :timeout_ms}} =
               Lease.new(
                 store: fresh_store,
                 fold: TestHelper.fold(),
                 limits: TestHelper.limits(),
                 clock: {:manual, clock},
                 timeout_ms: bad_timeout
               )

      assert {:error, {:invalid, :timeout_ms}} =
               Elzoo.Lease.Memory.new(fresh_store, clock, timeout_ms: bad_timeout)

      assert {:error, {:invalid, :timeout_ms}} =
               Elzoo.Lease.Postgres.new(
                 {Elzoo.DurableLog.Postgres,
                  %{repo: Elzoo.Repo, fold: TestHelper.fold(), limits: TestHelper.limits()}},
                 timeout_ms: bad_timeout
               )
    end

    # Exact upper bound 2_147_483_647 is accepted.
    assert {:ok, lease} =
             Lease.new(
               store: fresh_store,
               fold: TestHelper.fold(),
               limits: TestHelper.limits(),
               clock: {:manual, clock},
               timeout_ms: max_timeout
             )

    on_exit(fn ->
      if Process.alive?(lease.backend.owner), do: GenServer.stop(lease.backend.owner)
    end)

    max_stamp = Record.max_stamp()

    # Clock.manual/1, Clock.set/2, and Clock.advance/2 enforce 0..@max_stamp.
    assert_raise FunctionClauseError, fn -> Clock.manual(-1) end
    assert_raise FunctionClauseError, fn -> Clock.manual(max_stamp + 1) end
    assert_raise FunctionClauseError, fn -> Clock.set(clock, -1) end
    assert_raise FunctionClauseError, fn -> Clock.set(clock, max_stamp + 1) end

    :ok = Clock.set(clock, max_stamp)
    assert_raise ArgumentError, fn -> Clock.advance(clock, 1) end
    assert {:ok, ^max_stamp} = Clock.sample(clock)

    # At max_stamp, claim/seize/renew/claim_expired refuse before writing rather than poisoning the stream.
    assert {:error, {:invalid, :until}} = Lease.claim(lease, "overflow/claim", "alice", 1)
    assert {:ok, %{status: :free, revision: 0}} = Lease.status(lease, "overflow/claim")

    assert {:error, {:invalid, :until}} =
             Lease.seize(lease, "overflow/seize", "ops", 1, :operator_takeover)

    assert {:ok, %{status: :free, revision: 0}} = Lease.status(lease, "overflow/seize")

    # Boundary: max_stamp - 1_000 with ttl_ms = 1 produces until == max_stamp and succeeds cleanly.
    :ok = Clock.set(clock, max_stamp - 1_000)
    assert {:held, h} = Lease.claim(lease, "overflow/edge", "alice", 1)
    assert h.live.until == max_stamp
    assert {:ok, %{status: :active}} = Lease.status(lease, "overflow/edge")

    # Renewing at max_stamp - 500 with ttl_ms = 1 would overflow max_stamp -> refused, lease intact.
    :ok = Clock.set(clock, max_stamp - 500)

    assert {:renewed, %{held: %{}, errors: %{"overflow/edge" => {:error, {:invalid, :until}}}}} =
             Lease.renew(lease, "alice", ["overflow/edge"], 1)

    assert {:ok, %{status: :active}} = Lease.status(lease, "overflow/edge")

    # Once expired at max_stamp, claim_expired refuses without writing an unreadable record.
    :ok = Clock.set(clock, max_stamp)

    assert {:claimed,
            %{
              held: [],
              refused: %{"overflow/edge" => %{reason: :error, detail: {:error, {:invalid, :until}}}}
            }} = Lease.claim_expired(lease, "sweeper", 1, 5, ["overflow/edge"])

    assert {:ok, %{status: :stale}} = Lease.status(lease, "overflow/edge")
  end
end
