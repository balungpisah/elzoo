# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_test_helper.exs", __DIR__)
Code.require_file("../../examples/run.exs", __DIR__)

defmodule Elzoo.RunTest do
  use ExUnit.Case, async: false
  import Elzoo.Run.TestHelper
  alias Elzoo.{Run, Approval, Lease}
  alias Elzoo.DurableLog.{Store, PostgresHarness}

  setup do
    c = Elzoo.Run.TestHelper.setup()
    on_exit(fn -> Elzoo.Run.TestHelper.cleanup(c) end)
    c
  end

  test "Restart/identity: explicit execution retry, stale commands and durable completion", c do
    p = owner(c)
    create(p, c)
    {key, ctx} = request(p)
    {:ok, decision} = Elzoo.Authorization.decide(ctx.policy, ctx.proposal, ctx.authority)
    first = snapshot(p)

    assert {:unchanged, :duplicate, revision} =
             command(p, :approval_request, %{
               attempt_id: "attempt-1",
               decision: decision,
               expected_revision: 0
             })

    assert revision == first.revision
    assert {:ok, %{revision: ^revision}} = Store.read(c.store, :head, ["runs"])
    p = restart(c, p)
    assert snapshot(p) == first
    assert {:ok, _, "attempt-2"} = command(p, :begin_attempt, %{attempt_id: "attempt-2"})
    assert snapshot(p).operation_id == first.operation_id
    assert snapshot(p).provider_refs == first.provider_refs

    assert {:refused, :conflict} =
             command(p, :approval_request, %{
               attempt_id: "attempt-2",
               decision: decision,
               expected_revision: 0
             })

    assert {:ok, _, ^key} =
             command(p, :approval_request, %{attempt_id: "attempt-2", decision: decision})

    p = restart(c, p)
    assert snapshot(p).approvals == first.approvals
    assert Approval.inspect_state(approval_state(c)).releases == []

    assert {:unchanged, :duplicate, revision} =
             command(p, :approval_request, %{
               attempt_id: "attempt-2",
               decision: decision,
               expected_revision: 0
             })

    assert {:ok, %{revision: ^revision}} = Store.read(c.store, :head, ["runs"])

    assert {:unchanged, :stale, ^revision} =
             command(p, :approval_evidence, %{
               attempt_id: "attempt-1",
               request_key: key,
               evidence: evidence(key)
             })

    assert {:unchanged, :stale, ^revision} = dispatch(p, key, ctx)

    assert {:ok, _, ^key} =
             command(p, :approval_evidence, %{
               attempt_id: "attempt-2",
               request_key: key,
               evidence: evidence(key)
             })

    p = restart(c, p)

    assert {:ok, _, %{classification: :dispatched}} =
             command(p, :dispatch_approved, %{
               attempt_id: "attempt-2",
               request_key: key,
               context: ctx,
               intent: intent()
             })

    assert_receive {:send_started, _, _}
    assert length(Approval.inspect_state(approval_state(c)).releases) == 1
    rev = snapshot(p).revision

    for kind <- [:cancel, :complete] do
      fields =
        if kind == :complete, do: %{outcome: :completed, reason: nil, evidence_ref: nil}, else: %{}

      assert {:unchanged, :stale, ^rev} =
               command(p, kind, Map.merge(fields, %{attempt_id: "attempt-1", expected_revision: 0}))
    end

    assert {:unchanged, :stale, ^rev} =
             command(p, :begin_attempt, %{attempt_id: "attempt-1", expected_revision: 0})

    assert {:unchanged, :stale, ^rev} =
             command(p, :cancel, %{attempt_id: "unknown-attempt", expected_revision: 0})

    assert {:unchanged, :stale, ^rev} =
             command(p, :effect_result, %{
               attempt_id: "attempt-1",
               action_id: "old-action",
               intent_key: "old-intent",
               evidence_ref: nil,
               expected_revision: 0
             })

    assert {:ok, %{revision: ^rev}} = Store.read(c.store, :head, ["runs"])

    assert {:refused, :conflict} =
             command(p, :cancel, %{attempt_id: "attempt-2", expected_revision: 0})

    assert {:refused, :invalid_command} =
             command(p, :cancel, %{attempt_id: "attempt-2", extra: "secret"})

    assert {:refused, :completion_evidence} =
             command(p, :complete, %{
               attempt_id: "attempt-2",
               outcome: :completed,
               reason: nil,
               evidence_ref: nil
             })

    ref =
      committed_evidence(c, %{
        run_id: "run",
        operation_id: "operation",
        attempt_id: "attempt-2",
        action_id: "work"
      })

    completion = %{attempt_id: "attempt-2", outcome: :completed, reason: nil, evidence_ref: ref}
    assert {:ok, _, :completed} = command(p, :complete, completion)
    rev = snapshot(p).revision

    assert {:unchanged, :duplicate, ^rev} =
             command(p, :complete, Map.put(completion, :expected_revision, 0))

    assert {:ok, %{revision: ^rev}} = Store.read(c.store, :head, ["runs"])
    assert {:refused, :terminal_conflict} = command(p, :complete, %{completion | outcome: :failed})
    assert snapshot(restart(c, p)).outcome == :completed
    assert Run.classify_attempt(nil, nil) == :stale
    assert Run.classify_attempt("valid", "valid") == :current
    assert Run.classify_attempt("old", "new") == :stale
  end

  test "Restart/identity: indeterminate cancellation stops ownership until confirmation", c do
    p = owner(c)
    create(p, c)
    ref = Process.monitor(p)
    fault(c, :append, "runs", snapshot(p).revision, :reply_loss)
    assert {:indeterminate, receipt} = command(p, :cancel, %{attempt_id: "attempt-1"})
    assert_receive {:DOWN, ^ref, :process, ^p, {:shutdown, {:indeterminate, _}}}
    assert {:committed, _} = Lease.confirm(c.lease, receipt)
    p = owner(c, Keyword.put(c.opts, :reconcile, receipt))
    assert snapshot(p).outcome == :cancelled
    assert {:unchanged, :terminal, _} = command(p, :begin_attempt, %{attempt_id: "attempt-2"})

    # A pending real Store write is unknown, not absent/no-write permission.
    create(p, c, "other")
    uncertain = PostgresHarness.attach(c.repo, c.prefix, Run.fold(), Run.limits(), c.controller)
    {:ok, lease} = Lease.new(store: uncertain, clock: :store)
    p = restart(c, p, Keyword.merge(c.opts, store: uncertain, lease: lease))
    :ok = PostgresHarness.hook(uncertain, :inject, [:append, {:pause, :cancel}])
    assert {:indeterminate, pending} = command(p, :cancel, %{attempt_id: "attempt-1"}, "other")
    assert {:unknown, _} = Lease.confirm(lease, pending)
    {:held, held} = Lease.hold(lease, "runs", "owner")
    Process.flag(:trap_exit, true)

    assert {:error, :unreconciled_or_invalid_startup} =
             Run.start_link(
               Keyword.merge(c.opts, store: uncertain, lease: lease, held: held, reconcile: pending)
             )

    assert {:error, :unreconciled_or_invalid_startup} =
             Run.start_link(
               Keyword.merge(c.opts,
                 store: c.store,
                 lease: c.lease,
                 held: held,
                 effect_intent: %URI{}
               )
             )

    assert {:committed, _} = PostgresHarness.hook(uncertain, :release, [:cancel])
    assert {:committed, _} = Lease.confirm(lease, pending)
  end

  test "Children: reciprocal atomic attachment, DOWN is not success, lost wakeup replay", c do
    p = owner(c)
    create(p, c)
    create(p, c, "child")

    child =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    rev = snapshot(p).revision
    attach = %{attempt_id: "attempt-1", child_run_id: "child", child_pid: child}
    assert {:ok, next, "child"} = command(p, :attach_child, attach)
    assert next == rev + 1
    assert snapshot(p, "child").parent == %{run_id: "run", attempt_id: "attempt-1"}
    assert snapshot(p).children["child"].settled == nil

    assert {:unchanged, :duplicate, ^next} =
             command(p, :attach_child, Map.put(attach, :expected_revision, 0))

    send(child, :stop)
    eventually(fn -> snapshot(p).children["child"].dead end)
    assert snapshot(p, "child").outcome == nil

    assert {:refused, :child_completion} =
             command(p, :child_result, %{
               attempt_id: "attempt-1",
               child_run_id: "child",
               child_completion_revision: next
             })

    assert {:ok, completion, :failed} =
             command(
               p,
               :complete,
               %{
                 attempt_id: "attempt-1",
                 outcome: :failed,
                 reason: "child_failed",
                 evidence_ref: nil
               },
               "child"
             )

    assert snapshot(p).children["child"].pending == completion
    p = restart(c, p)
    assert snapshot(p).children["child"].settled == completion
    rev = snapshot(p).revision

    assert {:unchanged, :duplicate, ^rev} =
             command(p, :child_result, %{
               attempt_id: "attempt-1",
               child_run_id: "child",
               child_completion_revision: completion
             })

    create(p, c, "old-parent-child")

    assert {:ok, _, _} =
             command(p, :attach_child, %{
               attempt_id: "attempt-1",
               child_run_id: "old-parent-child",
               child_pid: nil
             })

    assert {:ok, _, _} = command(p, :begin_attempt, %{attempt_id: "attempt-2"})

    assert {:ok, old_completion, _} =
             command(
               p,
               :complete,
               %{attempt_id: "attempt-1", outcome: :failed, reason: nil, evidence_ref: nil},
               "old-parent-child"
             )

    assert {:unchanged, :stale, _} =
             command(p, :child_result, %{
               attempt_id: "attempt-1",
               child_run_id: "old-parent-child",
               child_completion_revision: old_completion
             })

    p = restart(c, p)
    assert snapshot(p).children["old-parent-child"].settled == nil
    assert snapshot(p).children["old-parent-child"].pending == old_completion
  end

  test "Children: unknown spawn/cancel keeps the stable intent and never replaces it", c do
    p = owner(c)
    create(p, c)
    {key, ctx} = request(p)
    approve(p, key)
    spawn_intent = %{intent() | arguments: "spawn-child"}

    assert {:ok, _, %{classification: :dispatched, intent_key: stable}} =
             dispatch(p, key, ctx, spawn_intent)

    assert_receive {:send_started, task, req}
    send(task, :send)
    assert_receive {:physical_send, ^req}
    recover(c)
    p = restart(c, p)

    assert {:ok, _, %{classification: :unknown, intent_key: ^stable}} =
             dispatch(p, key, ctx, spawn_intent)

    assert {:refused, :intent_mismatch} =
             dispatch(p, key, ctx, %{spawn_intent | arguments: "replacement-child"})

    assert {:ok, _, :cancelled} = command(p, :cancel, %{attempt_id: "attempt-1"})
    assert snapshot(p).children == %{}
    assert snapshot(p).effects["action"].intent_key == stable
    refute_receive {:send_started, _, _}, 10
  end

  describe "missing_evidence_is_refused" do
    test "missing or unstored evidence is refused, true duplicates stay unchanged", c do
      p = owner(c)
      create(p, c)
      {key, _} = request(p)
      revision = snapshot(p).revision
      written = history(c)
      missing = put_elem(key, 1, "missing-action")
      send_evidence = &command(p, :approval_evidence, Map.merge(%{attempt_id: "attempt-1"}, &1))

      assert {:refused, :invalid_evidence} = send_evidence.(%{request_key: key, evidence: nil})
      assert {:refused, :unknown_request} = send_evidence.(%{request_key: missing, evidence: nil})

      assert {:refused, :unknown_request} =
               send_evidence.(%{request_key: missing, evidence: evidence(missing)})

      assert snapshot(p).revision == revision
      assert history(c) == written

      approve(p, key)
      stored = snapshot(p).revision
      assert stored == revision + 1

      assert {:unchanged, :duplicate, ^stored} =
               send_evidence.(%{request_key: key, evidence: evidence(key)})

      assert {:refused, :invalid_evidence} = send_evidence.(%{request_key: key, evidence: nil})
      assert snapshot(p).revision == stored
    end
  end

  describe "failed_death_write_is_kept" do
    test "a death whose write failed is written with the next command", c do
      {p, child} = attached_child(c)
      stop_repo(c)
      end_child(p, child)
      restart_repo(c)
      assert snapshot(p).children["child"].dead == false

      assert {:ok, revision, "attempt-2"} = command(p, :begin_attempt, %{attempt_id: "attempt-2"})
      assert snapshot(p).children["child"].dead == true
      assert snapshot(p).revision == revision + 1
    end

    test "a second failure keeps the death for the command after it", c do
      {p, child} = attached_child(c)
      stop_repo(c)
      end_child(p, child)
      revision = snapshot(p).revision

      assert {:unchanged, :duplicate, ^revision} =
               command(p, :begin_attempt, %{attempt_id: "attempt-1"})

      assert {:refused, :invalid_command} = Run.command(p, %{kind: :nope})
      restart_repo(c)
      assert snapshot(p).children["child"].dead == false

      assert {:refused, :conflict} =
               command(p, :begin_attempt, %{attempt_id: "x", expected_revision: 0})

      assert snapshot(p).children["child"].dead == true
      assert snapshot(p).revision == revision + 1
    end

    test "an indeterminate write of a kept death stops the owner, the command still replies", c do
      {p, child} = attached_child(c)
      stop_repo(c)
      end_child(p, child)
      restart_repo(c)
      revision = snapshot(p).revision
      fault(c, :append, "runs", revision, :unavailable)
      ref = Process.monitor(p)

      assert {:unchanged, :duplicate, ^revision} =
               command(p, :begin_attempt, %{attempt_id: "attempt-1"})

      assert_receive {:DOWN, ^ref, :process, ^p, {:shutdown, {:indeterminate, _}}}
    end
  end

  describe "death_is_best_effort" do
    test "a child that ends after a restart of the owner stays dead: false", c do
      {p, child} = attached_child(c)
      p = restart(c, p)
      ref = Process.monitor(child)
      send(child, :stop)
      assert_receive {:DOWN, ^ref, :process, ^child, _}
      :sys.get_state(p)
      assert {:ok, _, "attempt-2"} = command(p, :begin_attempt, %{attempt_id: "attempt-2"})
      assert snapshot(p).children["child"].dead == false
      assert snapshot(restart(c, p)).children["child"].dead == false
    end
  end

  for scope <- [:once, :run, :root] do
    @scope scope
    test "Open approval: #{@scope} restart without evidence never invents consent", c do
      p = owner(c)
      create(p, c)
      {key, ctx} = request(p, @scope)
      before = history(c)
      p = restart(c, p)
      assert history(c) == before

      assert {:ok, _, %{classification: :waiting_approval, reason: :no_retained_consent}} =
               dispatch(p, key, ctx)

      assert {:ok, _, "attempt-2"} = command(p, :begin_attempt, %{attempt_id: "attempt-2"})
      p = restart(c, p)
      revision = snapshot(p).revision
      {:ok, decision} = Elzoo.Authorization.decide(ctx.policy, ctx.proposal, ctx.authority)

      assert {:refused, :intent_mismatch} =
               command(p, :approval_request, %{attempt_id: "attempt-2", decision: decision})

      assert {:refused, :unknown_request} =
               command(p, :dispatch_approved, %{
                 attempt_id: "attempt-2",
                 request_key: key,
                 context: ctx,
                 intent: intent()
               })

      assert {:ok, %{revision: ^revision}} = Store.read(c.store, :head, ["runs"])
      assert Approval.inspect_state(approval_state(c)).releases == []
      refute_receive {:send_started, _, _}, 10
    end

    test "Before release commit: stored #{@scope} evidence releases after restart", c do
      p = owner(c)
      create(p, c)
      {key, ctx} = request(p, @scope)
      approve(p, key, @scope)
      p = restart(c, p)
      assert {:ok, _, %{classification: :dispatched}} = dispatch(p, key, ctx)
      assert_receive {:send_started, task, req}
      assert req.arguments == "canonical"
      send(task, :send)
      assert_receive {:physical_send, ^req}
      release_before_intent!(c)
    end
  end

  for {name, ctx} <- [expired: %{now: 20_000, max_age: 50_000}, evidence_too_old: %{now: 11_000}] do
    @reason name
    @override ctx
    test "Before release commit: stored fresh evidence refuses #{@reason}", c do
      p = owner(c)
      create(p, c)
      {key, ctx} = request(p)
      approve(p, key)
      p = restart(c, p)
      assert {:refused, @reason} = dispatch(p, key, Map.merge(ctx, @override))
      refute_receive {:send_started, _, _}, 10
      assert Approval.inspect_state(approval_state(c)).releases == []
    end
  end

  test "Before release commit: uncertain release is reconciled before admission", c do
    p = owner(c)
    create(p, c)
    {key, ctx} = request(p)
    approve(p, key)
    # First append binds the intent; the following append is the release barrier.
    fault(c, :append, "runs", snapshot(p).revision + 1, :reply_loss)
    assert {:indeterminate, receipt} = dispatch(p, key, ctx)
    refute_receive {:send_started, _, _}, 10
    assert {:committed, _} = Lease.confirm(c.lease, receipt)
    p = owner(c, Keyword.put(c.opts, :reconcile, receipt))
    assert {:ok, _, %{classification: :dispatched}} = dispatch(p, key, ctx)
    assert_receive {:send_started, _, _}
    assert length(Approval.inspect_state(approval_state(c)).releases) == 1
    release_before_intent!(c)
  end

  test "Release before intent: durable release, stable identity and exactly one first send", c do
    p = owner(c)
    create(p, c)
    {key, ctx} = request(p)
    approve(p, key)
    fault(c, :append, intent_stream(), 0, :unavailable)
    assert {:ok, _, %{classification: :reconciliation_required}} = dispatch(p, key, ctx)
    refute_receive {:send_started, _, _}, 10
    assert length(Approval.inspect_state(approval_state(c)).releases) == 1
    recover(c)

    bindings =
      Map.update!(c.opts[:effect_intent], "binding", fn opts ->
        Keyword.put(opts, :binding, Elzoo.Run.ChangedTestBinding)
      end)

    p = restart(c, p, Keyword.put(c.opts, :effect_intent, bindings))
    before = history(c)
    assert {:refused, :intent_mismatch} = dispatch(p, key, ctx)
    assert history(c) == before
    refute_receive {:send_started, _, _}, 10
    assert {:ok, %{revision: 0}} = Store.read(c.intent_store, :head, [intent_stream()])
    p = restart(c, p)

    assert {:refused, :intent_mismatch} =
             dispatch(p, key, ctx, %{
               intent()
               | identity: ["tenant", "account", "adapter", "send", "replacement"]
             })

    assert {:refused, :intent_mismatch} = dispatch(p, key, ctx, %{intent() | arguments: "drift"})
    assert {:ok, _, %{classification: :dispatched, intent_key: intent_key}} = dispatch(p, key, ctx)
    assert_receive {:send_started, task, req}
    assert req.key == intent_key and req.arguments == "canonical"
    assert {:ok, _, %{classification: :unknown}} = dispatch(p, key, ctx)
    refute_receive {:send_started, _, _}, 10
    send(task, :send)
    assert_receive {:physical_send, ^req}
    release_before_intent!(c)
  end

  test "Zero attempts: admission crash, read-only replacement and fenced first dispatch", c do
    p = owner(c)
    create(p, c)
    {key, ctx} = request(p)
    approve(p, key)
    fault(c, :append, intent_stream(), 1, :unavailable)
    assert {:ok, _, %{classification: :unknown}} = dispatch(p, key, ctx)
    refute_receive {:send_started, _, _}, 10
    p = restart(c, p)
    assert {:ok, _, %{classification: :reconciliation_required}} = dispatch(p, key, ctx)
    recover(c)
    p = restart(c, p)
    assert {:ok, _, %{classification: :dispatched}} = dispatch(p, key, ctx)
    assert_receive {:send_started, _, req}
    assert req.attempt == 1
    assert {:ok, _, %{classification: :unknown}} = dispatch(p, key, ctx)
    refute_receive {:send_started, _, _}, 10
  end

  for {name, args, now} <- [{:expired, "canonical", 10_000}, {:schema, "bad", 2000}] do
    @reason name
    @args args
    @now now
    test "Zero attempts: #{@reason} is durable not-sent without reservation", c do
      Agent.update(c.control, &Map.put(&1, :now, @now))
      p = owner(c)
      create(p, c)
      {key, ctx} = request(p)
      approve(p, key)

      assert {:ok, _, %{classification: :not_sent, reason: @reason}} =
               dispatch(p, key, ctx, %{intent() | arguments: @args})

      refute_receive {:send_started, _, _}, 10
      recover(c)
      p = restart(c, p)

      assert {:ok, _, %{classification: :not_sent}} =
               dispatch(p, key, ctx, %{intent() | arguments: @args})

      refute_receive {:send_started, _, _}, 10
    end
  end

  test "Reserved/send windows: crash before launch never permits replacement or retry", c do
    p = owner(c)
    create(p, c)
    {key, ctx} = request(p)
    approve(p, key)
    # Real reservation commits before the checkpoint/launch barrier loses its reply.
    fault(c, :put_checkpoint, intent_stream(), 2, :reply_loss)
    assert {:ok, _, %{classification: :unknown}} = dispatch(p, key, ctx)
    refute_receive {:send_started, _, _}, 10
    recover(c)
    p = restart(c, p)
    assert {:ok, _, %{classification: :unknown, reason: :reserved}} = dispatch(p, key, ctx)
    assert {:ok, _, :cancelled} = command(p, :cancel, %{attempt_id: "attempt-1"})
    assert snapshot(p).effects["action"].classification == :unknown
    refute_receive {:send_started, _, _}, 10
  end

  test "Reserved/send windows: delayed old send after cancellation/death stays unknown", c do
    p = owner(c)
    create(p, c)
    {key, ctx} = request(p)
    approve(p, key)
    assert {:ok, _, %{classification: :dispatched}} = dispatch(p, key, ctx)
    assert_receive {:send_started, task, req}
    assert {:ok, _, :cancelled} = command(p, :cancel, %{attempt_id: "attempt-1"})
    GenServer.stop(p)
    send(task, :send)
    assert_receive {:physical_send, ^req}
    recover(c)
    p = owner(c)
    assert snapshot(p).outcome == :cancelled
    assert snapshot(p).effects["action"].classification == :unknown
    assert {:unchanged, :terminal, _} = dispatch(p, key, ctx)
    refute_receive {:send_started, _, _}, 10

    ref =
      committed_evidence(c, %{
        run_id: "run",
        attempt_id: "attempt-1",
        action_id: "action",
        intent_key: req.key,
        classification: :settled
      })

    assert {:ok, _, %{classification: :settled}} =
             command(p, :effect_result, %{
               attempt_id: "attempt-1",
               action_id: "action",
               intent_key: req.key,
               evidence_ref: ref
             })

    assert snapshot(p).outcome == :cancelled
    assert snapshot(restart(c, p)).effects["action"].classification == :settled
  end

  test "Reserved/send windows: settled effect evidence is immutable, also on a terminal Run", c do
    p = owner(c)
    create(p, c)
    {key, ctx} = request(p)
    approve(p, key)
    assert {:ok, _, %{classification: :dispatched}} = dispatch(p, key, ctx)
    assert_receive {:send_started, task, req}

    settled = %{
      run_id: "run",
      attempt_id: "attempt-1",
      action_id: "action",
      intent_key: req.key,
      classification: :settled
    }

    first = committed_evidence(c, settled)
    other = committed_evidence(c, settled)

    result = fn p, ref, fields ->
      command(
        p,
        :effect_result,
        Map.merge(
          %{attempt_id: "attempt-1", action_id: "action", intent_key: req.key, evidence_ref: ref},
          fields
        )
      )
    end

    assert {:ok, _, %{classification: :settled, evidence_ref: ^first}} = result.(p, first, %{})
    revision = snapshot(p).revision
    # A second, equally valid reference never replaces the first; the refusal
    # precedes the revision check, as a conflicting completion does.
    assert {:refused, :effect_conflict} = result.(p, other, %{})
    assert {:refused, :effect_conflict} = result.(p, other, %{expected_revision: 0})
    assert {:unchanged, :duplicate, ^revision} = result.(p, first, %{})
    assert {:refused, :effect_evidence} = result.(p, other, %{intent_key: "other-intent"})
    assert {:ok, %{revision: ^revision}} = Store.read(c.store, :head, ["runs"])

    assert {:ok, _, :cancelled} = command(p, :cancel, %{attempt_id: "attempt-1"})
    assert {:refused, :effect_conflict} = result.(p, other, %{})
    assert {:unchanged, :duplicate, _} = result.(p, first, %{})
    p = restart(c, p)
    assert {:refused, :effect_conflict} = result.(p, other, %{})
    assert snapshot(p).effects["action"].evidence_ref == first
    assert snapshot(p).outcome == :cancelled
    send(task, :send)
    assert_receive {:physical_send, ^req}
  end

  test "Reserved/send windows: sent before outcome retention stays unknown after time expiry", c do
    p = owner(c)
    create(p, c)
    {key, ctx} = request(p)
    approve(p, key)
    assert {:ok, _, %{classification: :dispatched}} = dispatch(p, key, ctx)
    assert_receive {:send_started, task, req}
    fault(c, :append, intent_stream(), 2, :unavailable)
    send(task, :send)
    assert_receive {:physical_send, ^req}
    # A barrier on status waits for the ready owner's attempted retention.
    eventually(fn ->
      Enum.any?(history(c), fn {op, stream, _, _, result} ->
        op == :append and stream == intent_stream() and match?({:indeterminate, _}, result)
      end)
    end)

    recover(c)
    p = restart(c, p)
    assert {:ok, _, %{classification: :unknown}} = dispatch(p, key, ctx)

    assert {:ok, _, :out_of_time} =
             command(p, :complete, %{
               attempt_id: "attempt-1",
               outcome: :out_of_time,
               reason: nil,
               evidence_ref: nil
             })

    assert snapshot(p).effects["action"].classification == :unknown
    refute_receive {:send_started, _, _}, 10
  end

  for reason <- [
        :policy_changed,
        :requirement_changed,
        :payload_changed,
        :deny_at_release,
        :approver_not_authorized,
        :expired,
        :evidence_too_old,
        :revoked,
        :unavailable_context
      ] do
    @reason reason
    test "Bypass matrix: recorded release rejects #{@reason} without a new send", c do
      p = owner(c)
      create(p, c)
      {key, ctx} = request(p)
      approve(p, key)
      fault(c, :append, intent_stream(), 0, :unavailable)
      assert {:ok, _, %{classification: :reconciliation_required}} = dispatch(p, key, ctx)
      p = restart(c, p)

      ctx =
        case @reason do
          :policy_changed ->
            put_in(ctx.policy.version, 2)

          :requirement_changed ->
            put_in(ctx.policy.rules, [
              %{hd(ctx.policy.rules) | requirement: %{name: "other", version: 1, scope: :once}}
            ])

          :payload_changed ->
            put_in(ctx.proposal.payload, {:text, "different"})

          :deny_at_release ->
            put_in(ctx.policy.rules, [
              %{id: "deny", effect_class: "publish", verdict: :deny}
            ])

          :approver_not_authorized ->
            put_in(ctx.approver.authority, [])

          :expired ->
            %{ctx | now: 20_000, max_age: 50_000}

          :evidence_too_old ->
            %{ctx | now: 11_000}

          :revoked ->
            assert {:ok, _, _} =
                     command(p, :approval_evidence, %{
                       attempt_id: "attempt-1",
                       request_key: key,
                       revoked_evidence_key: {"verifier", "evidence"}
                     })

            ctx

          :unavailable_context ->
            Map.delete(ctx, :policy)
        end

      assert_refusal(@reason, dispatch(p, key, ctx))

      refute_receive {:send_started, _, _}, 10
      assert {:ok, %{revision: 0}} = Store.read(c.intent_store, :head, [intent_stream()])
    end
  end

  test "Bypass matrix: already_released is not dispatch permission; retained requires selection",
       c do
    p = owner(c)
    create(p, c)
    {key, ctx} = request(p, :run)
    approve(p, key, :run)
    fault(c, :append, intent_stream(), 0, :unavailable)
    assert {:ok, _, %{classification: :reconciliation_required}} = dispatch(p, key, ctx)
    state = approval_state(c)

    assert {:refused, :already_released, ^state} =
             Approval.release(state, key, evidence(key, :run), ctx)

    assert {:refused, :expired} = dispatch(p, key, %{ctx | now: 20_000, max_age: 50_000})
    {key2, _} = request(p, :run)
    assert key2 != key

    assert {:refused, :no_retained_consent} =
             Approval.select_retained(approval_state(c), key2, %{ctx | now: 20_000, max_age: 50_000})

    assert {:ok, _, %{classification: :waiting_approval, reason: :no_retained_consent}} =
             dispatch(p, key2, %{ctx | now: 20_000, max_age: 50_000})

    recover(c)
    p = restart(c, p)
    assert {:ok, _, %{classification: :dispatched}} = dispatch(p, key2, ctx)
    assert_receive {:send_started, _, _}
    assert length(Approval.inspect_state(approval_state(c)).consents) == 1
  end

  test "Outcomes/example: five terminal outcomes, durable correlation and late effects", c do
    p = owner(c)
    create(p, c)

    assert Elzoo.Run.Example.complete(p, %{stream: "missing", sequence: 1}) ==
             {:refused, :completion_evidence}

    wrong =
      committed_evidence(c, %{
        run_id: "wrong",
        operation_id: "operation",
        attempt_id: "attempt-1",
        action_id: "work"
      })

    assert {:refused, :completion_evidence} = Elzoo.Run.Example.complete(p, wrong)

    ref =
      committed_evidence(c, %{
        run_id: "run",
        operation_id: "operation",
        attempt_id: "attempt-1",
        action_id: "work"
      })

    assert {:ok, _, :completed} = Elzoo.Run.Example.complete(p, ref)

    for outcome <- [:failed, :cancelled, :out_of_budget, :out_of_time] do
      id = Atom.to_string(outcome)
      create(p, c, id)
      assert Run.outcome?(outcome)

      assert {:ok, _, ^outcome} =
               command(
                 p,
                 :complete,
                 %{attempt_id: "attempt-1", outcome: outcome, reason: nil, evidence_ref: nil},
                 id
               )
    end

    for action_class <- [
          :unknown,
          :late,
          :expired,
          :refused,
          :resource_lost,
          :retries_exhausted,
          :waiting,
          :paused
        ],
        do: refute(Run.outcome?(action_class))
  end

  test "function child_run_id and EZC1-decoded struct evidence are refused without crashing owner",
       c do
    p = owner(c)
    create(p, c)
    caller = self()

    # 1. Non-3-arity and 3-arity function child_run_id must never be invoked by get_in/2.
    assert {:refused, :child_completion} =
             command(p, :child_result, %{
               attempt_id: "attempt-1",
               child_run_id: fn -> :ok end,
               child_completion_revision: 1
             })

    assert {:refused, :child_completion} =
             command(p, :child_result, %{
               attempt_id: "attempt-1",
               child_run_id: fn :get, _data, _next ->
                 send(caller, :access_invoked)
                 1
               end,
               child_completion_revision: 1
             })

    refute_receive :access_invoked, 10
    assert Process.alive?(p)

    # 2. EZC1-decoded struct evidence must be refused on both :complete and :effect_result.
    struct_ref = committed_evidence(c, %URI{host: "example.invalid"})

    assert {:refused, :completion_evidence} =
             command(p, :complete, %{
               attempt_id: "attempt-1",
               outcome: :completed,
               reason: nil,
               evidence_ref: struct_ref
             })

    assert Process.alive?(p)

    {key, ctx} = request(p)
    approve(p, key)
    assert {:ok, _, %{classification: :dispatched}} = dispatch(p, key, ctx)
    assert_receive {:send_started, task, req}
    send(task, :send)
    assert_receive {:physical_send, ^req}

    assert {:refused, :effect_evidence} =
             command(p, :effect_result, %{
               attempt_id: "attempt-1",
               action_id: "action",
               intent_key: req.key,
               evidence_ref: struct_ref
             })

    assert Process.alive?(p)
  end

  test "R10-9: abnormal EffectIntent exit does not crash shared Run owner and evicts dead intent",
       c do
    p = owner(c)
    create(p, c, "run")
    create(p, c, "run-2")
    {key, ctx} = request(p)
    approve(p, key)
    assert {:ok, _, %{classification: :dispatched, intent_key: intent_key}} = dispatch(p, key, ctx)
    assert_receive {:send_started, task, req}
    send(task, :send)
    assert_receive {:physical_send, ^req}

    %{intents: %{^intent_key => intent_pid}} = :sys.get_state(p)
    ref = Process.monitor(intent_pid)
    Process.exit(intent_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^intent_pid, :killed}

    # The :DOWN to the test and the linked :EXIT to p have different receivers;
    # wait for p to process the :EXIT rather than relying on a single :sys.get_state.
    eventually(fn -> :sys.get_state(p).intents == %{} end)
    assert Process.alive?(p)
    assert :sys.get_state(p).intents == %{}
    assert :sys.get_state(p).intent_pids == %{}
    assert {:ok, %{id: "run-2"}} = Run.status(p, "run-2")
  end

  test "R10-9: supervisor shutdown terminates linked EffectIntent processes", c do
    {:held, held} = Lease.hold(c.lease, "runs", "owner")
    opts = Keyword.put(c.opts, :held, held)

    spec = %{
      id: :run_owner,
      start: {Run, :start_link, [opts]},
      restart: :temporary
    }

    {:ok, sup} = Supervisor.start_link([spec], strategy: :one_for_one)
    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)
    [{:run_owner, p, :worker, _}] = Supervisor.which_children(sup)

    create(p, c, "run")
    {key, ctx} = request(p)
    approve(p, key)
    assert {:ok, _, %{classification: :dispatched, intent_key: intent_key}} = dispatch(p, key, ctx)
    assert_receive {:send_started, task, req}
    send(task, :send)
    assert_receive {:physical_send, ^req}

    %{intents: %{^intent_key => intent_pid}} = :sys.get_state(p)
    ref = Process.monitor(intent_pid)

    assert :ok = Supervisor.terminate_child(sup, :run_owner)
    assert_receive {:DOWN, ^ref, :process, ^intent_pid, _reason}
  end

  test "R10-9: forced owner death terminates linked EffectIntent processes", c do
    p = owner(c)
    create(p, c, "run")
    {key, ctx} = request(p)
    approve(p, key)
    assert {:ok, _, %{classification: :dispatched, intent_key: intent_key}} = dispatch(p, key, ctx)
    assert_receive {:send_started, task, req}
    send(task, :send)
    assert_receive {:physical_send, ^req}

    %{intents: %{^intent_key => intent_pid}} = :sys.get_state(p)
    ref = Process.monitor(intent_pid)
    # Synchronize monitor installation before killing the linked owner so the
    # owner's linked :killed exit cannot beat the test's monitor signal.
    _ = Process.info(intent_pid, :monitored_by)
    Process.exit(p, :kill)
    assert_receive {:DOWN, ^ref, :process, ^intent_pid, :killed}
  end

  test "R12-4: dispatch_approved with improper intent.identity returns refused and keeps owner alive",
       c do
    p = owner(c)
    create(p, c, "run")
    {key, ctx} = request(p)
    approve(p, key)

    bad_intent = %{intent() | identity: ["t", "acct", "bind", "op" | "tail"]}
    assert {:refused, :intent_binding} = dispatch(p, key, ctx, bad_intent)
    assert Process.alive?(p)
    assert {:ok, %{id: "run"}} = Run.status(p, "run")
  end

  test "dispatch_approved refuses missing or non-0-arity clock before committing intent or consuming approval",
       c do
    base = c.opts[:effect_intent]["binding"]

    bindings =
      Map.merge(c.opts[:effect_intent], %{
        "no-clock" => Keyword.delete(base, :clock),
        "bad-clock" => Keyword.put(base, :clock, :not_a_fun),
        "arity1-clock" => Keyword.put(base, :clock, fn _ -> 2000 end)
      })

    p = owner(c, Keyword.put(c.opts, :effect_intent, bindings))
    create(p, c)
    {key, ctx} = request(p)
    approve(p, key)
    rev_before = snapshot(p).revision

    for ref <- ["no-clock", "bad-clock", "arity1-clock"] do
      assert {:refused, :intent_binding} =
               dispatch(p, key, ctx, %{intent() | binding_ref: ref})

      assert Process.alive?(p)
      assert snapshot(p).revision == rev_before
      assert snapshot(p).effects == %{}
      assert Approval.inspect_state(approval_state(c)).releases == []
    end

    assert {:ok, _, %{classification: :dispatched}} = dispatch(p, key, ctx)
    assert_receive {:send_started, _, _}
  end

  test "dispatch_approved guards failing clocks in first_dispatch without crashing owner", c do
    base = c.opts[:effect_intent]["binding"]
    calls = start_supervised!({Agent, fn -> %{} end}, id: :clock_script_calls)

    scripted_clock = fn key, responses ->
      fn ->
        idx =
          Agent.get_and_update(calls, fn map ->
            n = Map.get(map, key, 0)
            {n, Map.put(map, key, n + 1)}
          end)

        case Enum.at(responses, idx, List.last(responses)) do
          {:raise, msg} -> raise msg
          {:throw, val} -> throw(val)
          {:exit, val} -> exit(val)
          value -> value
        end
      end
    end

    # Call 1 runs inside EffectIntent.init/1 admission; call 2 hits first_dispatch/3's
    # pre-dispatch clock read; call 3 runs inside EffectIntent.advance/2; call 4 hits
    # first_dispatch/3's post-error clock read.
    bindings =
      Map.merge(c.opts[:effect_intent], %{
        "raise-clock" =>
          Keyword.put(base, :clock, scripted_clock.("raise-clock", [2000, {:raise, "clock boom"}])),
        "throw-clock" =>
          Keyword.put(base, :clock, scripted_clock.("throw-clock", [2000, {:throw, :clock_throw}])),
        "exit-clock" =>
          Keyword.put(base, :clock, scripted_clock.("exit-clock", [2000, {:exit, :clock_exit}])),
        "non-uint-clock" =>
          Keyword.put(base, :clock, scripted_clock.("non-uint-clock", [2000, -1])),
        "post-error-clock" =>
          Keyword.put(
            base,
            :clock,
            scripted_clock.("post-error-clock", [
              2000,
              2000,
              :bad_clock,
              {:raise, "post-error clock boom"}
            ])
          )
      })

    p = owner(c, Keyword.put(c.opts, :effect_intent, bindings))
    create(p, c)

    for {ref, action_id, expected_calls} <- [
          {"raise-clock", "act-raise", 2},
          {"throw-clock", "act-throw", 2},
          {"exit-clock", "act-exit", 2},
          {"non-uint-clock", "act-non-uint", 2},
          {"post-error-clock", "act-post-error", 4}
        ] do
      ctx = put_in(context().proposal.action_id, action_id)
      {:ok, decision} = Elzoo.Authorization.decide(ctx.policy, ctx.proposal, ctx.authority)

      assert {:ok, _, key} =
               command(p, :approval_request, %{attempt_id: "attempt-1", decision: decision})

      assert {:ok, _, ^key} =
               command(p, :approval_evidence, %{
                 attempt_id: "attempt-1",
                 request_key: key,
                 evidence: %{evidence(key) | evidence_id: "evidence-#{action_id}"}
               })

      bad_intent = %{
        intent()
        | identity: ["tenant", "account", "adapter", "send", action_id],
          binding_ref: ref
      }

      assert {:ok, _, %{classification: :unknown, reason: :not_dispatchable}} =
               dispatch(p, key, ctx, bad_intent)

      assert Process.alive?(p)
      assert Agent.get(calls, &Map.get(&1, ref)) == expected_calls
      refute_receive {:send_started, _, _}, 10
    end

    assert {:ok, %{id: "run"}} = Run.status(p, "run")
  end

  # A write that fails with `{:error, _}`: the Store seam only yields
  # `:indeterminate`, so the shape check of the log tables fails instead.
  defp stop_repo(c) do
    on_exit(fn -> restart_repo(c) end)
    if pid = Process.whereis(c.repo), do: Supervisor.stop(pid)
  end

  defp restart_repo(c) do
    if is_nil(Process.whereis(c.repo)) do
      {:ok, pid} =
        c.repo.start_link(url: PostgresHarness.database_url!(), pool_size: 10, log: false)

      Process.unlink(pid)
    end

    :ok
  end

  defp attached_child(c) do
    p = owner(c)
    create(p, c)
    create(p, c, "child")
    child = spawn(fn -> receive(do: (:stop -> :ok)) end)
    attach = %{attempt_id: "attempt-1", child_run_id: "child", child_pid: child}
    assert {:ok, _, "child"} = command(p, :attach_child, attach)
    {p, child}
  end

  defp end_child(p, child) do
    ref = Process.monitor(child)
    send(child, :stop)
    assert_receive {:DOWN, ^ref, :process, ^child, _}
    :sys.get_state(p)
  end

  defp assert_refusal(:deny_at_release, result),
    do: assert(match?({:refused, {:deny_at_release, _}}, result))

  defp assert_refusal(:unavailable_context, result),
    do: assert(match?({:error, {:unavailable_context, _}}, result))

  defp assert_refusal(reason, result), do: assert(result == {:refused, reason})

  defp eventually(fun, attempts \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, n) do
    if fun.(),
      do: :ok,
      else:
        (receive do
         after
           10 -> eventually(fun, n - 1)
         end)
  end
end
