# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RunResource.TestProvider do
  def failure_tags, do: [:timeout, :no_send]
  def schema, do: "resource-v1"

  def validate(bytes, "resource-v1"),
    do: if(match?({:ok, _}, Jason.decode(bytes)), do: :ok, else: :error)

  def poll(_), do: {:pending, "trusted"}
  def authenticate({:pending, "trusted"}, _), do: :ok
  def authenticate(result, req), do: if(result["correlation_id"] == req.key, do: :ok, else: :error)

  def validate_result(result, req),
    do: if(result["value"]["digest"] == req.arguments_digest, do: :ok, else: :error)

  def send_effect(req) do
    send(req.context.parent, {:provider_call, self(), req})

    receive do
      {:finish, observation} ->
        args = Jason.decode!(req.arguments)

        executed =
          Agent.get_and_update(req.context.provider, fn state ->
            case args["operation"] do
              "resource_close" ->
                {true, Map.put(state, args["ref"], :closed)}

              "resource_open" ->
                {state[args["ref"]] != :closed, Map.put_new(state, args["ref"], :open)}

              "resource_use" ->
                {state[args["ref"]] == :open, state}
            end
          end)

        result =
          if executed do
            %{
              "version" => 1,
              "message_id" => req.key,
              "correlation_id" => req.key,
              "attempt_id" => req.attempt_id,
              "outcome" => "completed",
              "dispatch" => "dispatched",
              "value" => %{"digest" => req.arguments_digest},
              "value_schema_id" => "resource-result",
              "value_schema_version" => 1
            }
          else
            {:error, :no_send, :physically_fenced}
          end

        send(req.context.parent, {:provider_evidence, req, result, observation})
        result

      :unknown ->
        {:error, :timeout, :lost_result}
    end
  end
end

defmodule Elzoo.RunResource.TestBinding do
  use Elzoo.EffectIntent.Binding,
    adapter: Elzoo.RunResource.TestProvider,
    id: "resource",
    provider_account: "test-account",
    operation: "resource",
    clock: "host-unix-ms",
    failures: %{
      timeout: {"timed_out", "unknown", "retryable"},
      no_send: {"rejected", "not_dispatched", "permanent"}
    },
    no_send_attestations: [:no_send],
    replay: :none
end

defmodule Elzoo.RunResourceTest do
  use ExUnit.Case, async: false
  alias Elzoo.{RunResource, PatternStep, Lease, EffectIntent, Budget, DurableLog}
  alias Elzoo.DurableLog.{Memory, Store}
  alias Elzoo.Lease.{Clock, Record}
  alias Elzoo.EffectIntent.StoreHost
  alias Elzoo.RunResource.TestBinding

  defp fixture(overrides \\ %{}) do
    fold = %{
      initial: nil,
      versions: [1],
      destinations: [],
      kinds: Map.merge(%{"run_resource_state" => :state_bearing}, Lease.kinds()),
      reduce: fn _, _, _, payload -> payload end
    }

    limits = %{max_record_bytes: 4_000_000, max_batch_size: 4, max_checkpoint_bytes: 8_000_000}
    {:ok, memory} = Memory.start_link(fold: fold, limits: limits)
    {:ok, lease_clock} = Clock.manual(0)
    store = Memory.store(memory)
    {:ok, inject} = Agent.start_link(fn -> 0 end)

    {:ok, lease} =
      Lease.new(
        store: store,
        clock: {:manual, lease_clock},
        test_hook: fn phase, _ ->
          if phase == :before_write do
            case Agent.get_and_update(inject, fn
                   {1, fault} -> {fault, 0}
                   {n, fault} when n > 1 -> {nil, {n - 1, fault}}
                   1 -> {:reply_loss, 0}
                   n when is_integer(n) and n > 1 -> {nil, n - 1}
                   other -> {nil, other}
                 end) do
              nil -> :ok
              fault -> Memory.fault(store, :append, fault)
            end
          end
        end
      )

    {:held, held} = Lease.claim(lease, "resource/" <> unique(), "owner", 60_000)
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    {:ok, provider} = Agent.start_link(fn -> %{} end)

    {:ok, effects} =
      Memory.start_link(fold: EffectIntent.fold(TestBinding), limits: EffectIntent.limits())

    {:ok, hosts} = Memory.start_link(fold: StoreHost.fold(), limits: StoreHost.limits())
    {:ok, tasks} = Task.Supervisor.start_link()

    resource =
      Map.merge(
        %{
          run_id: "run",
          name: "browser",
          deadline_ms: 1_000_000,
          rate_per_minute: 3,
          max_waiting: 1,
          budget: %{
            budget_id: "budget",
            unit: "credits",
            cost_ref: "resource-cost",
            generation: {"inc", 1}
          },
          close_intent: intent("cleanup", "resource_close", 2_000_000)
        },
        overrides
      )

    options = %{
      lease: lease,
      held: held,
      clock: fn -> Agent.get(clock, & &1) end,
      resource: resource
    }

    {:ok, owner} = RunResource.start_link(options)

    on_exit(fn ->
      for pid <- [owner, tasks, hosts, effects, provider, clock, lease.backend, lease_clock, memory],
          is_pid(pid),
          Process.alive?(pid) do
        try do
          GenServer.stop(pid)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    %{
      owner: owner,
      inject: inject,
      options: options,
      lease: lease,
      store: store,
      lease_clock: lease_clock,
      clock: clock,
      provider: provider,
      effects: Memory.store(effects),
      hosts: Memory.store(hosts),
      tasks: tasks
    }
  end

  defp unique, do: Integer.to_string(System.unique_integer([:positive]))

  defp intent(id, operation, deadline \\ 900_000) do
    %{
      identity: ["tenant", "test-account", "resource", "resource", operation <> "/" <> id],
      arguments: Jason.encode!(%{"operation" => operation, "ref" => "stable-open"}),
      binding: "resource-v1",
      binding_digest: TestBinding.__effect_intent_binding__().digest,
      deadline_ms: deadline
    }
  end

  defp action(f, id, kind, context \\ %{run_id: "run", scope: :owner, resource_names: []}) do
    map = %{
      "id" => id,
      "kind" => kind,
      "schema_id" => "elzoo.run-resource.action",
      "schema_version" => 1,
      "payload" => %{"run_id" => "run", "resource_name" => "browser", "data" => %{}}
    }

    %{
      id: id,
      at_ms: time(f),
      body: {:action, map, context, if(kind == "resource_close", do: nil, else: intent(id, kind))}
    }
  end

  # A resource use whose intent has the given deadline and whose command has the given at_ms.
  defp intent_use(f, id, deadline, at_ms) do
    command = action(f, id, "resource_use")
    {:action, map, context, _} = command.body
    %{command | at_ms: at_ms, body: {:action, map, context, intent(id, "resource_use", deadline)}}
  end

  defp time(f), do: Agent.get(f.clock, & &1)
  defp at(f, time), do: Agent.update(f.clock, fn _ -> time end)
  defp cmd(f, id, body), do: RunResource.command(f.owner, %{id: id, at_ms: time(f), body: body})

  defp snapshot(f) do
    assert {:ok, snapshot} = RunResource.read(f.owner, 0)
    snapshot
  end

  defp inputs(f), do: Enum.flat_map(snapshot(f).entries, & &1.inputs)
  defp effects(f), do: Enum.flat_map(snapshot(f).entries, & &1.effects)

  defp outcomes(f, id),
    do: Enum.filter(inputs(f), &(&1["kind"] == "action_outcome" and &1["action_id"] == id))

  defp observed(f, id, intent, observation),
    do: cmd(f, id, {:observed, intent.identity, observation})

  defp effect(f, descriptor, activation \\ :fresh) do
    authorize =
      case activation do
        :fresh -> fn _, _ -> :fresh end
        :reconciled -> fn _, generation -> {:recovered, generation} end
        :read_only -> fn _, _ -> :deny end
      end

    {:ok, owner} =
      EffectIntent.start_link(
        binding: TestBinding,
        identity: descriptor.identity,
        arguments: descriptor.arguments,
        deadline: descriptor.deadline_ms,
        clock: f.options.clock,
        store: f.effects,
        task_supervisor: f.tasks,
        adapter_context: %{parent: self(), provider: f.provider},
        allow_volatile: true,
        host: {StoreHost, %{store: f.hosts, authorize: authorize}}
      )

    owner
  end

  defp dispatch(f, id, descriptor, owner), do: cmd(f, id, {:dispatch, descriptor.identity, owner})

  defp finish(f, descriptor, owner, worker, observation, id) do
    send(worker, {:finish, observation})
    assert_receive {:provider_evidence, req, result, ^observation}
    assert req.arguments == descriptor.arguments
    assert {:ok, _} = EffectIntent.observe(owner, result)
    assert {:ok, _} = observed(f, id, descriptor, observation)
  end

  defp open(f) do
    command = action(f, "open", "resource_open")
    assert {:ok, %{disposition: :accepted}} = RunResource.command(f.owner, command)
    descriptor = intent("open", "resource_open")
    owner = effect(f, descriptor)
    assert {:ok, %{disposition: :accepted}} = dispatch(f, "send-open", descriptor, owner)
    assert_receive {:provider_call, worker, _}
    finish(f, descriptor, owner, worker, {:completed, %{opened_at_ms: time(f)}}, "opened")
    assert snapshot(f).state.phase == :open
    f
  end

  defp restart(f) do
    if Process.alive?(f.owner), do: GenServer.stop(f.owner)
    {:held, held} = Lease.hold(f.lease, f.options.held.live.key, "owner")
    {:ok, owner} = RunResource.start_link(%{f.options | held: held})
    %{f | owner: owner}
  end

  test "serial_use_and_bounded_wait" do
    f = fixture() |> open()
    a = action(f, "A", "resource_use")
    assert {:ok, %{disposition: :accepted}} = receipt = RunResource.command(f.owner, a)
    assert RunResource.command(f.owner, a) == receipt
    assert {:refused, :id_conflict} = RunResource.command(f.owner, %{a | at_ms: 1})

    assert {:ok, %{disposition: :queued}} =
             RunResource.command(f.owner, action(f, "B", "resource_use"))

    assert {:refused, :queue_full} = RunResource.command(f.owner, action(f, "C", "resource_use"))
    assert snapshot(f).state.waiting_action_ids == ["B"]
    owner = effect(f, intent("A", "resource_use"))
    assert {:ok, _} = dispatch(f, "send-A", intent("A", "resource_use"), owner)
    assert_receive {:provider_call, worker, _}
    # A resource caller timeout does not cancel A or release its use slot.
    :sys.suspend(f.owner)
    task = Task.async(fn -> cmd(f, "late-tick", :tick) end)
    assert {:unknown, %{command_id: "late-tick"}} = Task.await(task, 6000)
    :sys.resume(f.owner)
    assert snapshot(f).state.active_action_id == "A"
    assert {:ok, _} = cmd(f, "pause", :pause)
    finish(f, intent("A", "resource_use"), owner, worker, {:completed, %{"value" => 7}}, "A-done")
    assert snapshot(f).state.active_action_id == nil
    assert snapshot(f).state.waiting_action_ids == ["B"]
    b_owner = effect(f, intent("B", "resource_use"))
    assert {:refused, :paused} = dispatch(f, "paused-B", intent("B", "resource_use"), b_owner)
    assert {:ok, _} = cmd(f, "continue", :continue)
    assert snapshot(f).state.active_action_id == "B"
    assert {:ok, _} = dispatch(f, "send-B", intent("B", "resource_use"), b_owner)
    assert_receive {:provider_call, b_worker, _}
    assert {:ok, _} = observed(f, "B-unknown", intent("B", "resource_use"), {:unknown, nil})

    assert {:ok, %{disposition: :queued}} =
             RunResource.command(f.owner, action(f, "D", "resource_use"))

    assert snapshot(f).state.active_action_id == "B"
    finish(f, intent("B", "resource_use"), b_owner, b_worker, {:completed, [9]}, "B-late-done")
    assert [%{"outcome" => "unknown"}] = outcomes(f, "B")
    assert snapshot(f).state.active_action_id == "D"
    d_owner = effect(f, intent("D", "resource_use"))
    assert {:ok, _} = RunResource.command(f.owner, action(f, "close", "resource_close"))
    assert {:refused, :closing} = dispatch(f, "obsolete-D", intent("D", "resource_use"), d_owner)

    assert {:ok, %{disposition: :late}} =
             dispatch(f, "send-B-again", intent("B", "resource_use"), b_owner)

    refute_receive {:provider_call, _, _}
    zero = fixture(%{max_waiting: 0}) |> open()
    assert {:ok, _} = RunResource.command(zero.owner, action(zero, "zero-A", "resource_use"))

    assert {:refused, :queue_full} =
             RunResource.command(zero.owner, action(zero, "zero-B", "resource_use"))

    other = fixture() |> open()
    assert {:ok, _} = RunResource.command(other.owner, action(other, "independent", "resource_use"))
    assert snapshot(other).state.active_action_id == "independent"

    # The deadline of an intent is compared with the sampled clock, not only with the command time.
    # Group expired_intent_is_not_admitted: clock 150, intent deadline 100, command at_ms 50.
    admit = fixture() |> open()
    at(admit, 150)
    before_admit = snapshot(admit)
    stale = intent_use(admit, "stale", 100, 50)
    assert {:refused, :invalid_input} = RunResource.command(admit.owner, stale)
    assert snapshot(admit) == before_admit
    assert snapshot(admit).state.active_action_id == nil

    fresh = intent_use(admit, "fresh", 400, 150)
    assert {:ok, %{disposition: :accepted}} = RunResource.command(admit.owner, fresh)
    assert snapshot(admit).state.active_action_id == "fresh"
    fresh_intent = intent("fresh", "resource_use", 400)
    fresh_owner = effect(admit, fresh_intent)

    assert {:ok, %{disposition: :accepted}} =
             dispatch(admit, "send-fresh", fresh_intent, fresh_owner)

    assert_receive {:provider_call, fresh_worker, _}, 1000

    finish(
      admit,
      fresh_intent,
      fresh_owner,
      fresh_worker,
      {:completed, %{"value" => 1}},
      "fresh-done"
    )

    assert snapshot(admit).state.active_action_id == nil

    # Group expired_intent_is_not_reserved: admitted at 90, dispatched at clock 150 with at_ms 95.
    reserve = fixture() |> open()
    at(reserve, 90)
    soon = intent("soon", "resource_use", 100)
    soon_owner = effect(reserve, soon)
    soon_action = intent_use(reserve, "soon", 100, 90)
    assert {:ok, %{disposition: :accepted}} = RunResource.command(reserve.owner, soon_action)
    assert snapshot(reserve).state.active_action_id == "soon"
    at(reserve, 150)
    before_reserve = snapshot(reserve)
    owner_status = EffectIntent.status(soon_owner)
    assert Enum.any?(effects(reserve), &(&1.identity == soon.identity))
    soon_send = %{id: "send-soon", at_ms: 95, body: {:dispatch, soon.identity, soon_owner}}
    assert {:refused, :closing} = RunResource.command(reserve.owner, soon_send)
    assert snapshot(reserve) == before_reserve
    assert Enum.any?(effects(reserve), &(&1.identity == soon.identity))
    assert EffectIntent.status(soon_owner) == owner_status
    refute_receive {:provider_call, _, _}, 200

    # Group command_time_still_counts: the command time later than the deadline refuses as before.
    late = fixture() |> open()
    at(late, 50)
    before_late = snapshot(late)
    late_use = intent_use(late, "late", 100, 150)
    assert {:refused, :invalid_input} = RunResource.command(late.owner, late_use)
    assert snapshot(late) == before_late

    late_dispatch = fixture() |> open()
    at(late_dispatch, 50)
    near = intent("near", "resource_use", 100)
    near_owner = effect(late_dispatch, near)
    near_use = intent_use(late_dispatch, "near", 100, 50)
    assert {:ok, %{disposition: :accepted}} = RunResource.command(late_dispatch.owner, near_use)
    before_near = snapshot(late_dispatch)
    near_send = %{id: "send-near", at_ms: 150, body: {:dispatch, near.identity, near_owner}}
    assert {:refused, :closing} = RunResource.command(late_dispatch.owner, near_send)
    assert snapshot(late_dispatch) == before_near
    refute_receive {:provider_call, _, _}, 200

    # Group replay_is_equal: a retry of a stored command after the deadline gets the stored receipt.
    replay = fixture() |> open()
    at(replay, 90)
    replay_intent = intent("replay", "resource_use", 100)
    replay_owner = effect(replay, replay_intent)
    replay_use = intent_use(replay, "replay", 100, 90)

    assert {:ok, %{disposition: :accepted}} =
             use_receipt = RunResource.command(replay.owner, replay_use)

    # The dispatch carries an older time than the clock, so the sample differs from the stored at_ms.
    at(replay, 95)

    replay_send = %{
      id: "send-replay",
      at_ms: 90,
      body: {:dispatch, replay_intent.identity, replay_owner}
    }

    assert {:ok, %{disposition: :accepted}} =
             send_receipt = RunResource.command(replay.owner, replay_send)

    assert_receive {:provider_call, replay_worker, _}, 1000

    finish(
      replay,
      replay_intent,
      replay_owner,
      replay_worker,
      {:completed, %{"value" => 2}},
      "replay-done"
    )

    at(replay, 150)
    before_replay = snapshot(replay)
    assert RunResource.command(replay.owner, replay_use) == use_receipt
    assert RunResource.command(replay.owner, replay_send) == send_receipt
    assert snapshot(replay) == before_replay
    refute_receive {:provider_call, _, _}, 200

    # The sample never enters the stored records. Recovery of an opening, open or closing resource
    # is the behaviour of main: it adds its own recovery record. Effect lists follow the recovered
    # model, so the stored receipts, inputs and command ids are compared.
    stored = fn e -> Map.delete(e, :effects) end

    for {fx, lost_inputs} <- [
          {admit, ["lost"]},
          {reserve, ["lost", "resource_lost"]},
          {late, ["lost"]},
          {late_dispatch, ["lost", "resource_lost"]},
          {replay, ["lost"]}
        ] do
      before = snapshot(fx)
      recovered = snapshot(restart(fx))
      count = length(before.entries)
      assert before.state.phase == :open
      assert length(recovered.entries) == count + 1

      assert Enum.map(Enum.take(recovered.entries, count), stored) ==
               Enum.map(before.entries, stored)

      added = List.last(recovered.entries)
      assert added.seq > List.last(before.entries).seq
      assert added.command_id == {:control, ["internal", added.seq]}
      assert Enum.map(added.inputs, & &1["payload"]["reason"]) == lost_inputs
      assert recovered.state.phase == :closing
    end

    restarted = restart(replay)
    assert RunResource.command(restarted.owner, replay_use) == use_receipt
    assert RunResource.command(restarted.owner, replay_send) == send_receipt
    refute_receive {:provider_call, _, _}, 200
  end

  test "same_run_typed_name_grant" do
    f = fixture() |> open()

    for names <- [[], ["Browser"], ["other"]] do
      context = %{run_id: "run", scope: :nested, resource_names: names}
      command = action(f, "denied-" <> unique(), "resource_use", context)
      assert {:refused, :missing_name_grant} = RunResource.command(f.owner, command)
    end

    child = %{run_id: "child", scope: :nested, resource_names: ["browser"]}

    assert {:refused, :wrong_run} =
             RunResource.command(f.owner, action(f, "child", "resource_use", child))

    forged =
      action(f, "forged", "resource_use", %{run_id: "run", scope: :nested, resource_names: []})

    {:action, map, context, i} = forged.body
    map = put_in(map, ["payload", "data"], %{"resource_names" => ["browser"]})

    assert {:refused, :missing_name_grant} =
             RunResource.command(f.owner, %{forged | body: {:action, map, context, i}})

    refute Enum.any?(effects(f), &(Jason.decode!(&1.arguments)["operation"] == "resource_use"))
    refute_receive {:provider_call, _, _}
    grant = %{run_id: "run", scope: :nested, resource_names: ["browser"]}
    assert {:ok, _} = RunResource.command(f.owner, action(f, "nested", "resource_use", grant))
    i = intent("nested", "resource_use")
    owner = effect(f, i)
    assert {:ok, _} = dispatch(f, "send-nested", i, owner)
    assert_receive {:provider_call, worker, _}
    finish(f, i, owner, worker, {:completed, ["nested-result"]}, "nested-done")
    assert [%{"outcome" => "completed"}] = outcomes(f, "nested")
  end

  test "open_unknown_never_reopens" do
    f = fixture()
    i = intent("open", "resource_open")
    read_only = effect(f, i, :read_only)
    command = action(f, "open", "resource_open")
    assert {:ok, _} = first = RunResource.command(f.owner, command)
    assert {:refused, :read_only} = dispatch(f, "denied-send", i, read_only)
    refute_receive {:provider_call, _, _}
    owner = effect(f, i)
    assert {:ok, _} = dispatch(f, "send-open", i, owner)
    assert_receive {:provider_call, worker, _}
    send(worker, :unknown)
    assert {:ok, _} = observed(f, "lost-open", i, {:unknown, nil})
    assert [%{"outcome" => "unknown", "at_ms" => 0} = outcome] = outcomes(f, "open")
    {:action, map, _, _} = command.body
    {:ok, request} = PatternStep.decode(%{"type" => "request", "version" => 1, "actions" => [map]})
    {:ok, checked} = PatternStep.decode(outcome)
    {:applied, tracker} = PatternStep.accept(PatternStep.open(request), checked)
    {:ok, late} = PatternStep.decode(%{outcome | "outcome" => "late"})
    assert {:late, ^tracker} = PatternStep.accept(tracker, late)
    assert RunResource.command(f.owner, command) == first
    assert {:ok, _} = observed(f, "late-open", i, {:completed, %{opened_at_ms: 0}})
    assert snapshot(f).state.phase == :closing
    assert length(outcomes(f, "open")) == 1
    recovered = restart(f)
    assert snapshot(recovered).state.phase == :closing
    assert Enum.all?(effects(recovered), &(&1.identity == f.options.resource.close_intent.identity))
    assert RunResource.command(recovered.owner, command) == first
    refute_receive {:provider_call, _, _}
  end

  test "run_end_close_and_late_event" do
    for outcome <- [%{"opaque" => ["unfamiliar", 7]}, ["another", false]] do
      f = fixture() |> open()
      assert {:ok, _} = cmd(f, "event", {:event, "provider-event", %{"value" => 9}})
      assert {:ok, _} = RunResource.command(f.owner, action(f, "A", "resource_use"))
      assert {:ok, _} = RunResource.command(f.owner, action(f, "B", "resource_use"))
      input = end_input("run", time(f), outcome)
      assert {:ok, _} = receipt = cmd(f, "end", {:input, input})
      assert cmd(f, "end", {:input, input}) == receipt
      assert {:refused, :closing} = RunResource.command(f.owner, action(f, "new", "resource_use"))
      assert [%{"outcome" => "refused"}] = outcomes(f, "B")
      assert {:ok, %{disposition: :late}} = cmd(f, "late-event", {:event, "late-event", 9})
      assert {:ok, _} = RunResource.command(f.owner, action(f, "close-1", "resource_close"))
      assert {:ok, _} = RunResource.command(f.owner, action(f, "close-2", "resource_close"))
      cleanup = f.options.resource.close_intent
      assert Enum.count(effects(f), &(&1.identity == cleanup.identity)) == 1
      ro = effect(f, cleanup, :read_only)
      assert {:refused, :read_only} = dispatch(f, "read-only-close", cleanup, ro)
      assert snapshot(f).state.phase == :closing
      granted = effect(f, cleanup)
      assert {:ok, _} = dispatch(f, "send-close", cleanup, granted)
      assert_receive {:provider_call, worker, _}
      assert {:ok, _} = observed(f, "unknown-close", cleanup, {:unknown, nil})
      assert snapshot(f).state.phase == :closing
      at(f, 1)

      finish(
        f,
        cleanup,
        granted,
        worker,
        {:completed, %{opened_at_ms: 0, closed_at_ms: 1}},
        "closed"
      )

      assert snapshot(f).state.phase == :closed
      assert [%{"outcome" => "resource_lost"}] = outcomes(f, "A")
      assert length(outcomes(f, "close-1")) == 1

      assert {:ok, _} =
               observed(
                 f,
                 "closed-again",
                 cleanup,
                 {:completed, %{opened_at_ms: 0, closed_at_ms: 1}}
               )

      assert length(outcomes(f, "close-1")) == 1
      for input <- inputs(f), do: assert(match?({:ok, _}, PatternStep.decode(input)))

      assert Enum.count(
               inputs(f),
               &(&1["kind"] == "resource_event" and &1["payload"]["reason"] == "provider_event")
             ) == 1

      # Closed is terminal: a new close action is refused and nothing is written.
      assert {:refused, :closed} =
               RunResource.command(f.owner, action(f, "close-after", "resource_close"))

      assert outcomes(f, "close-after") == []
    end
  end

  test "orphan_cleanup_requires_host_grant" do
    malformed = fixture()
    GenServer.stop(malformed.owner)
    key = malformed.options.held.live.key

    record =
      log_rows(malformed.store, key) |> List.last() |> Map.fetch!(:payload) |> Jason.decode!()

    {:held, held} = Lease.hold(malformed.lease, key, "owner")

    {:held, held} =
      Lease.write(malformed.lease, held, [
        {"run_resource_state", 1, Jason.encode!(Map.put(record, "entry", nil))}
      ])

    Process.flag(:trap_exit, true)

    assert {:error, :incompatible_recovery} =
             RunResource.start_link(%{malformed.options | held: held})

    for mutation <- [:none, :sequence, :input, :receipt, :state, :intent, :command] do
      retained = fixture() |> open()
      GenServer.stop(retained.owner)
      key = retained.options.held.live.key

      record =
        log_rows(retained.store, key) |> List.last() |> Map.fetch!(:payload) |> Jason.decode!()

      {:held, held} = Lease.hold(retained.lease, key, "owner")
      record = put_in(record, ["entry", "seq"], held.live.revision + 1)
      receipt_key = Jason.encode!(record["entry"]["command_id"])
      intent_key = Jason.encode!(intent("open", "resource_open").identity)

      record =
        case mutation do
          :none ->
            record

          :sequence ->
            put_in(record, ["entry", "seq"], held.live.revision)

          :input ->
            put_in(record, ["entry", "inputs"], [%{"type" => "input"}])

          :receipt ->
            update_in(record, ["patch", "receipts", receipt_key], &Map.delete(&1, "receipt"))

          :state ->
            put_in(record, ["patch", "opened"], "not-a-time")

          :intent ->
            update_in(
              record,
              ["patch", "intents", intent_key, "descriptor"],
              &Map.delete(&1, "arguments")
            )

          :command ->
            put_in(record, ["patch", "receipts", receipt_key, "command"], [0, ["action"]])
        end

      {:held, held} =
        Lease.write(retained.lease, held, [{"run_resource_state", 1, Jason.encode!(record)}])

      result = RunResource.start_link(%{retained.options | held: held})

      if mutation == :none do
        assert {:ok, owner} = result
        assert {:ok, %{state: %{phase: :closing}}} = RunResource.read(owner, 0)
        GenServer.stop(owner)
      else
        assert {:error, :incompatible_recovery} = result
      end
    end

    f = fixture() |> open()
    a = intent("A", "resource_use")
    assert {:ok, _} = RunResource.command(f.owner, action(f, "A", "resource_use"))
    a_owner = effect(f, a)
    assert {:ok, _} = dispatch(f, "send-A", a, a_owner)
    assert_receive {:provider_call, old_worker, _}
    recovered = restart(f)
    recovered = restart(recovered)
    assert snapshot(recovered).state.phase == :closing
    assert Enum.count(inputs(recovered), &(&1["payload"]["reason"] == "lost")) == 1
    assert [%{"outcome" => "resource_lost"}] = outcomes(recovered, "A")
    assert Enum.all?(effects(recovered), &(&1.identity == f.options.resource.close_intent.identity))
    cleanup = f.options.resource.close_intent
    ro = effect(recovered, cleanup, :read_only)
    assert {:refused, :read_only} = dispatch(recovered, "cleanup-ro", cleanup, ro)
    granted = effect(recovered, cleanup)
    assert {:ok, _} = dispatch(recovered, "cleanup-send", cleanup, granted)
    assert_receive {:provider_call, worker, _}

    finish(
      recovered,
      cleanup,
      granted,
      worker,
      {:completed, %{opened_at_ms: 0, closed_at_ms: 0}},
      "closed"
    )

    send(old_worker, {:finish, {:completed, %{}}})
    assert_receive {:provider_evidence, _, {:error, :no_send, :physically_fenced}, _}
    # Recovered EffectIntent dispatch reservations never schedule another local send.
    GenServer.stop(a_owner)
    a_recovered = effect(recovered, a, :reconciled)
    assert {:error, :not_dispatchable} = EffectIntent.advance(a_recovered, :dispatch)
    refute_receive {:provider_call, _, _}

    fold = %{
      initial: nil,
      versions: [1],
      kinds: %{"delivery" => :state_bearing},
      reduce: fn _, _, _, p -> p end
    }

    {:ok, host_memory} = Memory.start_link(fold: fold, limits: f.lease.limits)
    host_store = Memory.store(host_memory)
    first = consume(host_store, recovered)
    # Simulate host crash after destination commit, before the source cursor acknowledgement.
    restored = consume(host_store, recovered)
    assert restored == first
    assert length(restored.inputs) == length(inputs(recovered))
    assert length(restored.budget_commands) == 1
    {_, {:status, %{reserved: 0, committed: 0}}} = budget_step(restored.budget, 1, :status)
    assert Enum.all?(log_rows(host_store, "run-log"), &(&1.kind == "delivery"))

    fenced = fixture()

    {:held, _} =
      Lease.seize(
        fenced.lease,
        fenced.options.held.live.key,
        "replacement",
        60_000,
        :operator_takeover
      )

    assert {:error, :ownership_lost} = cmd(fenced, "fenced", :tick)

    uncertain = fixture() |> open()
    # Inject at the guarded resource write, after renewal, through Lease's existing test seam.
    Agent.update(uncertain.inject, fn _ -> 2 end)
    result = cmd(uncertain, "uncertain", :tick)
    assert {:unknown, %{command_id: "uncertain"}} = result
    # Confirm the exact unknown row through the existing Lease confirmation API.
    rows = log_rows(uncertain.store, uncertain.options.held.live.key)
    row = List.last(rows)
    info = %{stream: row.stream, expected: row.sequence - 1, nonce: row.nonce, records: [row]}
    assert {:committed, _} = Lease.confirm(uncertain.lease, info)
    uncertain = restart(uncertain)
    assert {:ok, %{disposition: :applied}} = cmd(uncertain, "uncertain", :tick)
    assert snapshot(uncertain).state.phase == :closing

    Process.flag(:trap_exit, true)

    assert {:error, :incompatible_recovery} =
             RunResource.start_link(%{
               uncertain.options
               | resource: %{uncertain.options.resource | rate_per_minute: 4}
             })
  end

  test "pause_stay_close_and_deadline" do
    for recovered? <- [false, true] do
      timer = fixture(%{deadline_ms: 10_000})
      timer = if recovered?, do: timer |> open() |> restart(), else: timer
      at(timer, 10_000)
      send(timer.owner, :deadline)
      assert snapshot(timer).state.phase == if(recovered?, do: :closing, else: :closed)
      assert Enum.count(inputs(timer), &(&1["payload"]["reason"] == "expired")) == 1
    end

    fresh_timer = fixture(%{deadline_ms: 10_000})
    {:ok, before_timer} = Store.read(fresh_timer.store, :head, [fresh_timer.options.held.live.key])
    :ok = Clock.advance(fresh_timer.lease_clock, 30_000_000)
    send(fresh_timer.owner, :renew)
    assert snapshot(fresh_timer).state.phase == :new
    {:ok, after_timer} = Store.read(fresh_timer.store, :head, [fresh_timer.options.held.live.key])
    assert after_timer.revision > before_timer.revision

    recovered_timer = fixture(%{deadline_ms: 10_000}) |> open() |> restart()

    {:ok, before_timer} =
      Store.read(recovered_timer.store, :head, [recovered_timer.options.held.live.key])

    send(recovered_timer.owner, :renew)
    assert snapshot(recovered_timer).state.phase == :closing

    {:ok, after_timer} =
      Store.read(recovered_timer.store, :head, [recovered_timer.options.held.live.key])

    assert after_timer.revision > before_timer.revision

    for policy <- [:default, :stay] do
      overrides = if policy == :default, do: %{}, else: %{pause_policy: policy}
      f = fixture(Map.put(overrides, :deadline_ms, 10_000)) |> open()
      assert {:ok, _} = cmd(f, "pause", :pause)
      at(f, 9999)
      assert {:ok, _} = cmd(f, "before", :tick)
      assert snapshot(f).state.phase == :open
      assert snapshot(f).state.accrued_ms == 9999
      # No timer delivery is needed for admission to notice expiry; command time is older.
      at(f, 10_000)
      old = %{action(f, "stale-use", "resource_use") | at_ms: 1}
      assert {:refused, :closing} = RunResource.command(f.owner, old)
      send(f.owner, :deadline)
      send(f.owner, :deadline)
      assert {:ok, _} = cmd(f, "after", :tick)
      assert Enum.count(inputs(f), &(&1["payload"]["reason"] == "expired")) == 1
      assert snapshot(f).state.accrued_ms == 10_000
      assert {:ok, _} = cmd(f, "continue", :continue)
      assert snapshot(f).state.phase == :closing
    end

    close = fixture(%{pause_policy: :close}) |> open()
    assert {:ok, _} = cmd(close, "pause", :pause)
    assert snapshot(close).state.phase == :closing
    assert {:ok, _} = cmd(close, "continue", :continue)
    assert snapshot(close).state.phase == :closing
    # A renewal message samples the Store clock and retains a fresh fence.
    expired = fixture()
    :ok = Clock.advance(expired.lease_clock, 60_000_000)
    assert {:error, :ownership_lost} = cmd(expired, "lease-expired", :tick)

    for kind <- ["pause", "tick"] do
      assert {:error, :invalid_shape} =
               PatternStep.decode(%{
                 "type" => "input",
                 "version" => 1,
                 "kind" => kind,
                 "at_ms" => 0
               })
    end

    {example, _} = Code.eval_file(Path.expand("../../examples/close.exs", __DIR__))
    fresh = fixture()
    assert {:ok, _} = example.(fresh.owner, "run", 0)
    assert snapshot(fresh).state.phase == :closed
  end

  test "paused_live_intent_stays_readable" do
    # A host that follows the entries by cursor reads while the resource is
    # paused; the admitted use and the admitted open are not obsolete.
    f = fixture(%{pause_policy: :stay}) |> open()
    descriptor = intent("A", "resource_use")

    assert {:ok, %{seq: seq, disposition: :accepted}} =
             RunResource.command(f.owner, action(f, "A", "resource_use"))

    assert {:ok, %{entries: [%{seq: ^seq, effects: [shown]}]}} = RunResource.read(f.owner, seq - 1)
    assert shown.identity == descriptor.identity
    assert {:ok, %{seq: paused}} = cmd(f, "pause", :pause)
    assert {:ok, %{entries: [entry, %{seq: ^paused}]}} = RunResource.read(f.owner, seq - 1)
    assert entry.effects == [shown]
    owner = effect(f, descriptor)
    # Read is not a dispatch permit: the paused resource still refuses the send.
    assert {:refused, :paused} = dispatch(f, "paused-A", descriptor, owner)
    assert {:ok, %{seq: continued}} = cmd(f, "continue", :continue)
    assert {:ok, %{entries: after_pause}} = RunResource.read(f.owner, paused)
    assert Enum.map(after_pause, & &1.seq) == [continued]
    assert snapshot(f).state.active_action_id == "A"
    assert {:ok, %{disposition: :accepted}} = dispatch(f, "send-A", descriptor, owner)

    opening = fixture(%{pause_policy: :stay})

    assert {:ok, %{seq: open_seq, disposition: :accepted}} =
             RunResource.command(opening.owner, action(opening, "open", "resource_open"))

    assert {:ok, _} = cmd(opening, "pause", :pause)
    assert {:ok, %{entries: [open_entry | _]}} = RunResource.read(opening.owner, open_seq - 1)
    assert [%{identity: open_identity}] = open_entry.effects
    assert open_identity == intent("open", "resource_open").identity

    # An obsolete descriptor stays suppressed: close-on-pause ends the admitted open.
    closing = fixture(%{pause_policy: :close})

    assert {:ok, %{seq: closing_seq}} =
             RunResource.command(closing.owner, action(closing, "open", "resource_open"))

    assert {:ok, _} = cmd(closing, "pause", :pause)
    assert {:ok, %{entries: [closing_entry | _]}} = RunResource.read(closing.owner, closing_seq - 1)
    assert closing_entry.effects == []
  end

  test "paused_usage_survives_empty_budget" do
    for {duration, expected} <- [{0, :release}, {1, 3}, {59_999, 3}, {60_000, 3}, {60_001, 6}] do
      {:ok, initial} = Budget.initial("budget", "inc", 3, "credits")

      {reserved, {:reserved, %{generation: generation}}} =
        budget_step(
          initial,
          1,
          {:reserve, %{cap: 3, unit: "credits", cost_ref: "resource-cost", estimate: 1, expiry: 2}}
        )

      {empty, {:reserved, _}} =
        budget_step(
          reserved,
          1,
          {:reserve, %{cap: 3, unit: "credits", cost_ref: "elsewhere", estimate: 2, expiry: 2}}
        )

      {empty, {:settled, _}} =
        budget_step(
          empty,
          1,
          {:settle, %{cost_ref: "elsewhere", generation: generation, actual: 2}}
        )

      {empty, {:status, %{remaining: 0}}} = budget_step(empty, 1, :status)

      f =
        fixture(%{
          budget: %{
            budget_id: "budget",
            unit: "credits",
            cost_ref: "resource-cost",
            generation: generation
          }
        })
        |> open()

      assert {:ok, _} = cmd(f, "pause", :pause)

      if duration >= 10_000 do
        at(f, 10_000)
        assert {:ok, _} = cmd(f, "first-interval", :tick)
      end

      at(f, duration)
      assert {:ok, _} = cmd(f, "second-interval", :tick)
      assert snapshot(f).state.phase == :open
      assert snapshot(f).state.accrued_ms == duration
      at(f, duration + 100_000)
      assert {:ok, _} = RunResource.command(f.owner, action(f, "close", "resource_close"))
      cleanup = f.options.resource.close_intent

      assert {:ok, _} =
               observed(
                 f,
                 "final",
                 cleanup,
                 {:completed, %{opened_at_ms: 0, closed_at_ms: duration}}
               )

      commands = snapshot(f).entries |> Enum.map(& &1.budget_command) |> Enum.reject(&is_nil/1)
      assert [command] = commands

      if expected == :release do
        assert {:release, %{cost_ref: "resource-cost", generation: ^generation}} = command
      else
        assert {:settle, %{actual: ^expected, generation: ^generation}} = command
      end

      # Restore retained pure Budget state, not a new Budget.Owner incarnation.
      retained = empty |> :erlang.term_to_binary() |> :erlang.binary_to_term([:safe])
      {settled, result} = budget_step(retained, max(3, duration), command)
      {repeated, repeated_result} = budget_step(settled, max(3, duration), command)
      assert repeated == settled and repeated_result == result
      {_, {:status, status}} = budget_step(repeated, max(3, duration), :status)
      assert status.committed == 2 + if(expected == :release, do: 0, else: expected)

      assert {:ok, _} =
               observed(
                 f,
                 "final-repeat",
                 cleanup,
                 {:completed, %{opened_at_ms: 0, closed_at_ms: duration}}
               )

      assert Enum.count(snapshot(f).entries, &(&1.budget_command != nil)) == 1
    end

    unknown = fixture()
    assert {:ok, _} = RunResource.command(unknown.owner, action(unknown, "open", "resource_open"))
    assert {:ok, _} = observed(unknown, "unknown", intent("open", "resource_open"), {:unknown, nil})
    assert snapshot(unknown).state.final_actual == nil
    assert Enum.all?(snapshot(unknown).entries, &is_nil(&1.budget_command))
  end

  test "unsent_open_close_releases" do
    cleanup = fn f -> f.options.resource.close_intent.identity end
    open_intent = intent("open", "resource_open")

    for source <- [:close, :run_end, :pause, :deadline, :deadline_timer, :recovery] do
      overrides =
        case source do
          :pause -> %{pause_policy: :close}
          deadline when deadline in [:deadline, :deadline_timer] -> %{deadline_ms: 10_000}
          _ -> %{}
        end

      f = fixture(overrides)
      command = action(f, "open", "resource_open")
      assert {:ok, %{disposition: :accepted}} = RunResource.command(f.owner, command)
      assert snapshot(f).state.phase == :opening

      f =
        case source do
          :close ->
            assert {:ok, %{disposition: :accepted}} =
                     RunResource.command(f.owner, action(f, "close", "resource_close"))

            f

          :run_end ->
            assert {:ok, _} = cmd(f, "end", {:input, end_input("run", time(f), "done")})
            f

          :pause ->
            assert {:ok, _} = cmd(f, "pause", :pause)
            f

          :deadline ->
            at(f, 10_000)
            assert {:ok, _} = cmd(f, "after-deadline", :tick)
            f

          :deadline_timer ->
            at(f, 10_000)
            send(f.owner, :deadline)
            f

          :recovery ->
            restart(f)
        end

      # Never sent, so never opened: closed at once, the reservation released, no cleanup.
      assert snapshot(f).state.phase == :closed
      assert [{:release, %{cost_ref: "resource-cost", generation: {"inc", 1}}}] = budget_commands(f)
      refute Enum.any?(raw_effects(f), &(&1["identity"] == cleanup.(f)))

      reason =
        case source do
          deadline when deadline in [:deadline, :deadline_timer] -> "expired"
          :recovery -> "resource_lost"
          _ -> "refused"
        end

      assert [%{"outcome" => ^reason}] = outcomes(f, "open")

      lost =
        Enum.filter(
          inputs(f),
          &(&1["kind"] == "resource_event" and &1["payload"]["reason"] == "lost")
        )

      assert length(lost) == if(source == :recovery, do: 1, else: 0)
      if source == :close, do: assert([%{"outcome" => "completed"}] = outcomes(f, "close"))
      if source == :recovery, do: assert(RunResource.command(f.owner, command) |> elem(0) == :ok)

      # The open can no longer be sent; a later not-dispatched report or deadline adds nothing.
      owner = effect(f, open_intent)
      assert {:ok, %{disposition: :late}} = dispatch(f, "send-open", open_intent, owner)
      refute_receive {:provider_call, _, _}, 100

      assert {:ok, %{disposition: :late}} =
               observed(f, "open-not-sent", open_intent, {:failed, :not_dispatched, nil})

      at(f, 20_000)
      send(f.owner, :deadline)
      assert {:ok, _} = cmd(f, "later", :tick)
      assert snapshot(f).state.phase == :closed
      assert length(budget_commands(f)) == 1
      assert length(outcomes(f, "open")) == 1
      before = snapshot(f)
      assert snapshot(restart(f)) == before
    end

    # A command that crosses the deadline of a never-opened resource: the expiry closes it
    # with release, and the command itself gets the closed answer (no record, no receipt,
    # no state change), also when its ID is reused with another time.
    crossing = [
      {"tick", :tick, :applied},
      {"pause", :pause, :applied},
      {"end", {:input, end_input("run", 10_000, "done")}, :applied},
      {"event", {:event, "ev", %{"x" => 1}}, :late},
      {"opened", {:observed, open_intent.identity, {:completed, %{opened_at_ms: 5_000}}}, :late},
      {"not-sent", {:observed, open_intent.identity, {:failed, :not_dispatched, nil}}, :late}
    ]

    for {id, body, disposition} <- crossing do
      f = fixture(%{deadline_ms: 10_000})
      assert {:ok, _} = RunResource.command(f.owner, action(f, "open", "resource_open"))
      records = length(state_records(f))
      at(f, 10_000)
      assert {:ok, %{seq: seq, disposition: ^disposition}} = cmd(f, id, body)
      assert length(state_records(f)) == records + 1
      [expiry] = Enum.take(snapshot(f).entries, -1)
      assert seq == expiry.seq and expiry.command_id == {:control, ["internal", seq]}
      state = snapshot(f).state
      assert state.phase == :closed and not state.run_ended and not state.paused
      assert state.opened_at_ms == nil and state.accrued_ms == nil
      assert [{:release, _}] = budget_commands(f)
      refute Enum.any?(inputs(f), &(&1["payload"]["reason"] == "provider_event"))
      reused = %{id: id, at_ms: 10_001, body: body}

      if id == "end",
        do: assert({:ok, %{seq: ^seq}} = cmd(f, id, body)),
        else:
          assert(
            {:ok, %{seq: ^seq, disposition: ^disposition}} = RunResource.command(f.owner, reused)
          )

      assert length(state_records(f)) == records + 1
    end

    # A cleanup intent that was never reserved follows the same status rule: an unknown or
    # failed report marks it possibly sent, a not-dispatched report resolves it; either way
    # it is no longer listed, and a later dispatch is late and reaches no provider.
    for report <- [
          {:unknown, nil},
          {:failed, :dispatched, "err"},
          {:failed, :unknown, "err"},
          {:failed, :not_dispatched, "err"}
        ] do
      f = fixture() |> open()
      assert {:ok, _} = RunResource.command(f.owner, action(f, "close", "resource_close"))
      cleanup = f.options.resource.close_intent
      assert [%{identity: identity}] = effects(f)
      assert identity == cleanup.identity
      assert {:ok, %{disposition: :applied}} = observed(f, "cleanup-report", cleanup, report)
      assert snapshot(f).state.phase == :closing
      assert effects(f) == []
      assert {:ok, %{disposition: :late}} = dispatch(f, "send-close", cleanup, effect(f, cleanup))
      refute_receive {:provider_call, _, _}, 100
      assert snapshot(restart(f)).state.phase == :closing
    end

    # A possibly-sent open keeps today's path: close waits in closing for the cleanup...
    f = fixture()
    assert {:ok, _} = RunResource.command(f.owner, action(f, "open", "resource_open"))
    Agent.update(f.provider, &Map.put(&1, "stable-open", :closed))
    owner = effect(f, open_intent)
    assert {:ok, %{disposition: :accepted}} = dispatch(f, "send-open", open_intent, owner)
    assert_receive {:provider_call, worker, _}
    assert {:ok, _} = RunResource.command(f.owner, action(f, "close", "resource_close"))
    assert snapshot(f).state.phase == :closing
    assert [%{identity: identity}] = effects(f)
    assert identity == cleanup.(f)
    assert budget_commands(f) == []
    # ...and the authoritative not-dispatched report of the open then releases it.
    send(worker, {:finish, :no_send})
    assert_receive {:provider_evidence, _, {:error, :no_send, :physically_fenced}, _}

    assert {:ok, %{disposition: :applied}} =
             observed(f, "open-not-sent", open_intent, {:failed, :not_dispatched, nil})

    assert snapshot(f).state.phase == :closed
    assert [{:release, _}] = budget_commands(f)
    assert [%{"outcome" => "failed"}] = outcomes(f, "open")
    assert [%{"outcome" => "completed"}] = outcomes(f, "close")
    assert effects(f) == []
    granted = effect(f, f.options.resource.close_intent)

    assert {:ok, %{disposition: :late}} =
             dispatch(f, "send-close", f.options.resource.close_intent, granted)

    refute_receive {:provider_call, _, _}, 100

    # An unknown or failed report of an open that was never reserved still counts as possibly
    # sent: the open is never dispatched, and a close waits for the cleanup with no release.
    for report <- [{:unknown, nil}, {:failed, :dispatched, "err"}, {:failed, :unknown, "err"}] do
      unknown = fixture()

      assert {:ok, _} =
               RunResource.command(unknown.owner, action(unknown, "open", "resource_open"))

      assert {:ok, _} = observed(unknown, "open-report", open_intent, report)
      assert snapshot(unknown).state.phase == :closing

      assert {:ok, %{disposition: :late}} =
               dispatch(unknown, "send-open", open_intent, effect(unknown, open_intent))

      assert {:ok, _} =
               RunResource.command(unknown.owner, action(unknown, "close", "resource_close"))

      assert snapshot(unknown).state.phase == :closing
      assert budget_commands(unknown) == []
      refute_receive {:provider_call, _, _}, 100
    end

    # A version-1 state stored stuck in closing with an unsent open is released on recovery.
    stuck = fixture()
    assert {:ok, _} = RunResource.command(stuck.owner, action(stuck, "open", "resource_open"))
    model = :sys.get_state(stuck.owner).model
    close_intent = model["resource"]["close_intent"]

    model =
      model
      |> Map.put("phase", "closing")
      |> put_in(["intents", Jason.encode!(close_intent["identity"])], %{
        "descriptor" => close_intent,
        "action" => nil,
        "kind" => "resource_close",
        "status" => "ready"
      })

    stuck = legacy(stuck, model, [close_intent])
    assert snapshot(stuck).state.phase == :closed
    assert [{:release, _}] = budget_commands(stuck)
    assert [%{"outcome" => "resource_lost"}] = outcomes(stuck, "open")
    assert effects(stuck) == []

    # Version-1 code did not record a report's possibly-sent fact in the status. Recovery
    # derives it from the applied observation receipts with the rule of version 2.
    open_key = Jason.encode!(open_intent.identity)
    status_of = fn g, key -> :sys.get_state(g.owner).model["intents"][key]["status"] end

    # An unknown report before any dispatch: version 1 left the open ready in closing. The
    # provider may hold the resource, so recovery keeps closing, no release, cleanup listed.
    seen = fixture()
    assert {:ok, _} = RunResource.command(seen.owner, action(seen, "open", "resource_open"))
    assert {:ok, _} = observed(seen, "open-unknown", open_intent, {:unknown, nil})
    assert status_of.(seen, open_key) == "reserved"
    model = put_in(:sys.get_state(seen.owner).model, ["intents", open_key, "status"], "ready")
    seen = legacy(seen, model, [])
    assert snapshot(seen).state.phase == :closing
    assert budget_commands(seen) == []
    assert [%{identity: identity}] = effects(seen)
    assert identity == seen.options.resource.close_intent.identity
    assert status_of.(seen, open_key) == "reserved"
    # Recovered again: the first recovery record persisted the status; nothing changes.
    first = :sys.get_state(seen.owner).model["intents"]
    seen = restart(seen)
    assert :sys.get_state(seen.owner).model["intents"] == first

    refute Map.has_key?(
             List.last(state_records(seen)) |> Jason.decode!() |> Map.fetch!("patch"),
             "intents"
           )

    assert snapshot(seen).state.phase == :closing and budget_commands(seen) == []

    # A reserved open reported not dispatched while closing: version 1 stayed in closing.
    # Nothing was opened, so recovery closes with release and makes the cleanup obsolete.
    sent = fixture()
    assert {:ok, _} = RunResource.command(sent.owner, action(sent, "open", "resource_open"))
    owner = effect(sent, open_intent)
    assert {:ok, %{disposition: :accepted}} = dispatch(sent, "send-open", open_intent, owner)
    assert_receive {:provider_call, _, _}
    assert {:ok, _} = RunResource.command(sent.owner, action(sent, "close", "resource_close"))
    assert snapshot(sent).state.phase == :closing
    model = :sys.get_state(sent.owner).model
    seq = hd(:sys.get_state(sent.owner).entries)["seq"]

    report = %{
      "command" => [0, ["observed", open_intent.identity, ["failed", "not_dispatched", nil]]],
      "receipt" => ["ok", seq, "applied"]
    }

    model = put_in(model, ["receipts", Jason.encode!(["observation", "open-not-sent"])], report)
    assert model["intents"][open_key]["status"] == "reserved"
    sent = legacy(sent, model, [])
    assert snapshot(sent).state.phase == :closed
    assert [{:release, _}] = budget_commands(sent)
    assert effects(sent) == []
    before = snapshot(sent)
    assert snapshot(restart(sent)) == before

    # Mixed, in one closing state: use A reported unknown before its dispatch (version 1 left
    # it ready) and use B queued and never sent. A becomes reserved; B stays ready.
    mixed = fixture() |> open()
    use = &intent(&1, "resource_use")
    assert {:ok, _} = RunResource.command(mixed.owner, action(mixed, "A", "resource_use"))
    assert {:ok, _} = RunResource.command(mixed.owner, action(mixed, "B", "resource_use"))
    assert {:ok, _} = observed(mixed, "A-unknown", use.("A"), {:unknown, nil})
    assert {:ok, _} = RunResource.command(mixed.owner, action(mixed, "close", "resource_close"))
    a_key = Jason.encode!(use.("A").identity)
    b_key = Jason.encode!(use.("B").identity)
    model = put_in(:sys.get_state(mixed.owner).model, ["intents", a_key, "status"], "ready")
    mixed = legacy(mixed, model, [])
    assert snapshot(mixed).state.phase == :closing
    assert status_of.(mixed, a_key) == "reserved"
    assert status_of.(mixed, b_key) == "ready"
    assert status_of.(mixed, open_key) == "resolved"

    # Order: version 1 left the cleanup ready after an applied not-dispatched report, so it
    # could be dispatched afterwards. A not-dispatched report older than the cleanup's last
    # reservation never lowers it; a newer one resolves it. Unknown reports only raise.
    for {offsets, expected} <- [
          {[{-1, ["failed", "not_dispatched", nil]}], "reserved"},
          {[{-2, ["unknown", nil]}, {-1, ["failed", "not_dispatched", nil]}], "reserved"},
          {[{1, ["failed", "not_dispatched", nil]}], "resolved"},
          {[{-1, ["failed", "not_dispatched", nil]}, {1, ["failed", "not_dispatched", nil]}],
           "resolved"}
        ] do
      g = fixture() |> open()
      assert {:ok, _} = RunResource.command(g.owner, action(g, "close", "resource_close"))
      cleanup = g.options.resource.close_intent
      granted = effect(g, cleanup)
      assert {:ok, %{disposition: :accepted}} = dispatch(g, "send-close", cleanup, granted)
      assert_receive {:provider_call, _, _}
      state = :sys.get_state(g.owner)
      c_key = Jason.encode!(cleanup.identity)
      assert state.model["intents"][c_key]["status"] == "reserved"

      [reserved_at | _] =
        for e <- Enum.reverse(state.entries),
            e["command_id"] == ["dispatch", "send-close"],
            do: e["seq"]

      model =
        offsets
        |> Enum.with_index()
        |> Enum.reduce(state.model, fn {{offset, report}, n}, model ->
          receipt = %{
            "command" => [0, ["observed", cleanup.identity, report]],
            "receipt" => ["ok", reserved_at + offset, "applied"]
          }

          put_in(model, ["receipts", Jason.encode!(["observation", "report-#{n}"])], receipt)
        end)

      g = legacy(g, model, [])
      assert snapshot(g).state.phase == :closing
      assert status_of.(g, c_key) == expected
    end

    # A purely version-2 state with such receipts: the recovery record changes no status.
    # Use A reported unknown before its dispatch (reserved), the cleanup sent then reported
    # unknown (reserved), and use B reported not dispatched and then dispatched again (late,
    # so nothing was reserved after the report; B stays resolved).
    v2 = fixture() |> open()
    use = &intent(&1, "resource_use")

    for id <- ~w(A B),
        do: assert({:ok, _} = RunResource.command(v2.owner, action(v2, id, "resource_use")))

    assert {:ok, _} = observed(v2, "A-unknown", use.("A"), {:unknown, nil})
    assert {:ok, _} = observed(v2, "B-not-sent", use.("B"), {:failed, :not_dispatched, nil})

    assert {:ok, %{disposition: :late}} =
             dispatch(v2, "send-B", use.("B"), effect(v2, use.("B")))

    assert {:ok, _} = RunResource.command(v2.owner, action(v2, "close", "resource_close"))
    cleanup = v2.options.resource.close_intent
    assert {:ok, _} = dispatch(v2, "send-close", cleanup, effect(v2, cleanup))
    assert_receive {:provider_call, _, _}
    assert {:ok, _} = observed(v2, "close-unknown", cleanup, {:unknown, nil})
    before = :sys.get_state(v2.owner).model["intents"]
    assert Enum.all?(state_records(v2), &(Jason.decode!(&1)["version"] == 2))
    statuses = fn intents -> Map.new(intents, fn {k, r} -> {k, r["status"]} end) end

    assert statuses.(before)[Jason.encode!(use.("A").identity)] == "reserved"
    assert statuses.(before)[Jason.encode!(use.("B").identity)] == "resolved"
    assert statuses.(before)[Jason.encode!(cleanup.identity)] == "reserved"

    Enum.reduce(1..2, v2, fn _, v2 ->
      v2 = restart(v2)
      assert statuses.(:sys.get_state(v2.owner).model["intents"]) == statuses.(before)
      patch = List.last(state_records(v2)) |> Jason.decode!() |> Map.fetch!("patch")
      refute Map.has_key?(patch, "intents")
      v2
    end)
  end

  test "settled_queued_use_frees_fifo" do
    f = fixture(%{max_waiting: 3}) |> open()
    use = &intent(&1, "resource_use")

    assert {:ok, %{disposition: :accepted}} =
             RunResource.command(f.owner, action(f, "A", "resource_use"))

    for id <- ~w(B C D) do
      assert {:ok, %{disposition: :queued}} =
               RunResource.command(f.owner, action(f, id, "resource_use"))
    end

    assert snapshot(f).state.waiting_action_ids == ["B", "C", "D"]
    # A queued use settled while it waits leaves the FIFO in the same transition.
    assert {:ok, _} = observed(f, "B-not-sent", use.("B"), {:failed, :not_dispatched, nil})
    assert [%{"outcome" => "failed"}] = outcomes(f, "B")
    assert snapshot(f).state.waiting_action_ids == ["C", "D"]
    assert {:ok, _} = observed(f, "C-unknown", use.("C"), {:unknown, nil})
    assert snapshot(f).state.waiting_action_ids == ["D"]
    assert snapshot(f).state.active_action_id == "A"
    b_owner = effect(f, use.("B"))
    assert {:ok, %{disposition: :late}} = dispatch(f, "send-B", use.("B"), b_owner)
    # An unknown report marks C as possibly sent, so it is never dispatched.
    assert {:ok, %{disposition: :late}} = dispatch(f, "send-C", use.("C"), effect(f, use.("C")))
    a_owner = effect(f, use.("A"))
    assert {:ok, %{disposition: :accepted}} = dispatch(f, "send-A", use.("A"), a_owner)
    assert_receive {:provider_call, worker, _}
    finish(f, use.("A"), a_owner, worker, {:completed, %{"value" => 1}}, "A-done")
    # The next unsettled use, not a settled one, takes the slot and can be sent.
    assert snapshot(f).state.active_action_id == "D"
    assert snapshot(f).state.waiting_action_ids == []
    d_owner = effect(f, use.("D"))
    assert {:ok, %{disposition: :accepted}} = dispatch(f, "send-D", use.("D"), d_owner)
    assert_receive {:provider_call, d_worker, _}
    finish(f, use.("D"), d_owner, d_worker, {:completed, %{"value" => 2}}, "D-done")
    assert snapshot(f).state.active_action_id == nil

    assert {:ok, %{disposition: :accepted}} =
             RunResource.command(f.owner, action(f, "E", "resource_use"))

    assert snapshot(f).state.active_action_id == "E"

    # An unsent active use whose send is reported failed-dispatched or failed-unknown keeps
    # its slot and is never sent; so does a sent active use reported failed-dispatched.
    for report <- [{:failed, :dispatched, "err"}, {:failed, :unknown, "err"}] do
      g = fixture(%{max_waiting: 1}) |> open()
      assert {:ok, _} = RunResource.command(g.owner, action(g, "X", "resource_use"))

      assert {:ok, %{disposition: :queued}} =
               RunResource.command(g.owner, action(g, "Y", "resource_use"))

      assert {:ok, _} = observed(g, "X-report", use.("X"), report)
      assert snapshot(g).state.active_action_id == "X"
      assert {:ok, %{disposition: :late}} = dispatch(g, "send-X", use.("X"), effect(g, use.("X")))
      refute_receive {:provider_call, _, _}, 100
    end

    sent = fixture() |> open()
    assert {:ok, _} = RunResource.command(sent.owner, action(sent, "X", "resource_use"))
    assert {:ok, _} = RunResource.command(sent.owner, action(sent, "Y", "resource_use"))
    x_owner = effect(sent, use.("X"))
    assert {:ok, %{disposition: :accepted}} = dispatch(sent, "send-X", use.("X"), x_owner)
    assert_receive {:provider_call, _, _}
    assert {:ok, _} = observed(sent, "X-failed", use.("X"), {:failed, :dispatched, "err"})
    assert snapshot(sent).state.active_action_id == "X"
    assert snapshot(sent).state.waiting_action_ids == ["Y"]

    # An unsent active use whose send is reported unknown keeps its slot and is never sent.
    assert {:ok, _} = observed(f, "E-unknown", use.("E"), {:unknown, nil})

    assert {:ok, %{disposition: :queued}} =
             RunResource.command(f.owner, action(f, "F", "resource_use"))

    assert snapshot(f).state.active_action_id == "E"
    assert {:ok, %{disposition: :late}} = dispatch(f, "send-E", use.("E"), effect(f, use.("E")))
    refute_receive {:provider_call, _, _}, 100

    # A version-2 record whose FIFO holds a settled use is refused at recovery.
    GenServer.stop(f.owner)
    key = f.options.held.live.key
    record = log_rows(f.store, key) |> List.last() |> Map.fetch!(:payload) |> Jason.decode!()
    {:held, held} = Lease.hold(f.lease, key, "owner")
    record = put_in(record, ["entry", "seq"], held.live.revision + 1)
    record = put_in(record, ["patch", "waiting"], ["B", "F"])
    {:held, held} = Lease.write(f.lease, held, [{"run_resource_state", 1, Jason.encode!(record)}])
    Process.flag(:trap_exit, true)
    assert {:error, :incompatible_recovery} = RunResource.start_link(%{f.options | held: held})

    # Each other slot rule refuses a version-2 record that breaks it at recovery.
    corrupt = fn setup, change ->
      g = fixture(%{max_waiting: 2}) |> open()
      setup.(g)
      change = if is_function(change), do: change.(:sys.get_state(g.owner).model), else: change
      GenServer.stop(g.owner)
      key = g.options.held.live.key
      record = log_rows(g.store, key) |> List.last() |> Map.fetch!(:payload) |> Jason.decode!()
      {:held, held} = Lease.hold(g.lease, key, "owner")
      record = put_in(record, ["entry", "seq"], held.live.revision + 1)
      record = update_in(record, ["patch"], &Map.merge(&1, change))
      {:held, held} = Lease.write(g.lease, held, [{"run_resource_state", 1, Jason.encode!(record)}])
      RunResource.start_link(%{g.options | held: held})
    end

    admit = fn ids ->
      fn g ->
        for id <- ids,
            do: assert({:ok, _} = RunResource.command(g.owner, action(g, id, "resource_use")))
      end
    end

    completed_a = fn g ->
      admit.(["A"]).(g)
      a_owner = effect(g, use.("A"))
      assert {:ok, _} = dispatch(g, "send-A", use.("A"), a_owner)
      assert_receive {:provider_call, worker, _}
      finish(g, use.("A"), a_owner, worker, {:completed, %{"value" => 1}}, "A-done")
    end

    # A use whose request data holds integers and floats, then its completion: the record of
    # the completion carries the whole action again.
    numeric_a = fn g ->
      command = action(g, "A", "resource_use")
      {:action, map, context, i} = command.body
      data = %{"n" => 1, "f" => 1.5, "nested" => %{"m" => [2, 2.5]}}
      map = put_in(map, ["payload", "data"], data)
      assert {:ok, _} = RunResource.command(g.owner, %{command | body: {:action, map, context, i}})
      a_owner = effect(g, use.("A"))
      assert {:ok, _} = dispatch(g, "send-A", use.("A"), a_owner)
      assert_receive {:provider_call, worker, _}
      finish(g, use.("A"), a_owner, worker, {:completed, %{"value" => 1}}, "A-done")
    end

    sent_a = fn g ->
      admit.(["A"]).(g)
      assert {:ok, _} = dispatch(g, "send-A", use.("A"), effect(g, use.("A")))
      assert_receive {:provider_call, _, _}
    end

    for {setup, change} <- [
          # a resolved use in the active slot
          {completed_a, %{"active" => "A"}},
          # the active use also queued
          {admit.(["A", "B"]), %{"waiting" => ["A", "B"]}},
          # a queued use while closing
          {admit.(["A", "B"]), %{"phase" => "closing", "waiting" => ["B"]}},
          # closed with an active use
          {sent_a, %{"phase" => "closed", "active" => "A"}},
          # closed with an intent still ready
          {admit.(["A"]), %{"phase" => "closed", "active" => nil}},
          # an empty slot while an unpaused open resource has an unsettled queued use
          {admit.(["A", "B"]), %{"active" => nil}},
          # action A linked to B's intent (B's intent still names B)
          {admit.(["A", "B"]),
           fn model ->
             b_key = Jason.encode!(use.("B").identity)
             %{"actions" => %{"A" => %{model["actions"]["A"] | "intent" => b_key}}}
           end},
          # finished A (in neither slot) replaced by a valid resource_close request with the
          # same ID and no intent link, while A's intent still names A
          {completed_a,
           fn model ->
             a = model["actions"]["A"]

             request =
               update_in(a["request"], ["actions"], fn [action] ->
                 [%{action | "kind" => "resource_close"}]
               end)

             # the patch leaves A's intent untouched, so only the action side can see it
             %{
               "intents" => %{},
               "actions" => %{
                 "A" => %{a | "request" => request, "kind" => "resource_close", "intent" => nil}
               }
             }
           end},
          # an integer of A's request turned into the equal float, at the top of its data
          {numeric_a,
           fn model ->
             a = model["actions"]["A"]

             %{
               "actions" => %{
                 "A" => put_in(a, ["request", "actions", Access.at(0), "payload", "data", "n"], 1.0)
               }
             }
           end},
          # the same inside a nested value
          {numeric_a,
           fn model ->
             a = model["actions"]["A"]

             %{
               "actions" => %{
                 "A" =>
                   put_in(
                     a,
                     ["request", "actions", Access.at(0), "payload", "data", "nested", "m"],
                     [2.0, 2.5]
                   )
               }
             }
           end},
          # A's intent re-pointed: its descriptor kept, its kind changed
          {completed_a,
           fn model ->
             a_key = Jason.encode!(use.("A").identity)
             %{"intents" => %{a_key => %{model["intents"][a_key] | "kind" => "resource_open"}}}
           end},
          # intent of A linked to action B (B's action still names its own intent)
          {admit.(["A", "B"]),
           fn model ->
             a_key = Jason.encode!(use.("A").identity)
             %{"intents" => %{a_key => %{model["intents"][a_key] | "action" => "B"}}}
           end}
        ] do
      assert {:error, :incompatible_recovery} = corrupt.(setup, change)
    end

    # The same records without the breaking change recover.
    assert {:ok, _} = corrupt.(completed_a, %{})
    # an honest stream whose action holds integers and floats compares exactly equal
    assert {:ok, _} =
             corrupt.(numeric_a, fn model -> %{"actions" => %{"A" => model["actions"]["A"]}} end)

    assert {:ok, _} = corrupt.(sent_a, %{"phase" => "closed", "active" => nil})

    # A version-1 state stuck as main left it (B settled and resolved in the slot, C queued
    # behind it) is read; the recovery record heals it through slots/1, and the healed
    # version-2 record recovers again.
    stale = fixture(%{max_waiting: 2}) |> open()

    for id <- ~w(A B C),
        do: assert({:ok, _} = RunResource.command(stale.owner, action(stale, id, "resource_use")))

    assert {:ok, _} = observed(stale, "B-not-sent", use.("B"), {:failed, :not_dispatched, nil})
    a_owner = effect(stale, use.("A"))
    assert {:ok, _} = dispatch(stale, "send-A", use.("A"), a_owner)
    assert_receive {:provider_call, worker, _}
    finish(stale, use.("A"), a_owner, worker, {:completed, %{"value" => 1}}, "A-done")
    assert snapshot(stale).state.active_action_id == "C"
    model = :sys.get_state(stale.owner).model |> Map.merge(%{"active" => "B", "waiting" => ["C"]})
    stale = legacy(stale, model, [])
    healed = snapshot(stale).state
    assert healed.phase == :closing
    assert healed.active_action_id == nil
    assert healed.waiting_action_ids == []
    assert [%{"outcome" => "resource_lost"}] = outcomes(stale, "C")
    again = restart(stale)
    assert snapshot(again).state.active_action_id == nil
    assert snapshot(again).state.phase == :closing

    # An expiry record entering closing settles the queued use and empties the FIFO through
    # slots/1; the active use keeps its slot, and the record recovers.
    expiry = fixture(%{deadline_ms: 10_000}) |> open()
    assert {:ok, _} = RunResource.command(expiry.owner, action(expiry, "A", "resource_use"))
    assert {:ok, _} = RunResource.command(expiry.owner, action(expiry, "B", "resource_use"))
    at(expiry, 10_000)
    send(expiry.owner, :deadline)
    expired = snapshot(expiry).state
    assert expired.phase == :closing
    assert expired.active_action_id == "A"
    assert expired.waiting_action_ids == []
    assert [%{"outcome" => "expired"}] = outcomes(expiry, "B")
    assert snapshot(restart(expiry)).state.phase == :closing

    # After a confirmed close, every use that was never sent is obsolete: its dispatch is
    # late, not refused, and nothing is written or sent.
    done = fixture() |> open()
    assert {:ok, _} = RunResource.command(done.owner, action(done, "A", "resource_use"))
    assert {:ok, _} = RunResource.command(done.owner, action(done, "B", "resource_use"))
    assert {:ok, _} = RunResource.command(done.owner, action(done, "close", "resource_close"))
    cleanup = done.options.resource.close_intent
    granted = effect(done, cleanup)
    assert {:ok, _} = dispatch(done, "send-close", cleanup, granted)
    assert_receive {:provider_call, close_worker, _}

    finish(
      done,
      cleanup,
      granted,
      close_worker,
      {:completed, %{opened_at_ms: 0, closed_at_ms: 0}},
      "closed"
    )

    assert snapshot(done).state.phase == :closed
    records = state_records(done)

    for id <- ~w(A B) do
      assert {:ok, %{disposition: :late}} =
               dispatch(done, "late-" <> id, use.(id), effect(done, use.(id)))
    end

    refute_receive {:provider_call, _, _}, 100
    assert state_records(done) == records
    before = snapshot(done)
    done = restart(done)
    assert snapshot(done) == before

    # A version-1 closed state, as main wrote it, still holds a ready intent: recovery of a
    # closed resource writes nothing, so the dispatch itself must answer late.
    model = :sys.get_state(done.owner).model
    b_key = Jason.encode!(use.("B").identity)
    assert model["intents"][b_key]["status"] == "resolved"
    old_closed = legacy(done, put_in(model, ["intents", b_key, "status"], "ready"), [])
    assert snapshot(old_closed).state.phase == :closed
    records = state_records(old_closed)

    assert {:ok, %{disposition: :late}} =
             dispatch(old_closed, "old-B", use.("B"), effect(old_closed, use.("B")))

    refute_receive {:provider_call, _, _}, 100
    assert state_records(old_closed) == records
  end

  test "unrelated messages leave the live owner and its timers unchanged" do
    f = fixture() |> open()
    before = :sys.get_state(f.owner)
    send(f.owner, {:DOWN, make_ref(), :process, self(), :normal})
    assert :sys.get_state(f.owner) == before
    assert snapshot(f).state.phase == :open
  end

  test "an early timer message replaces only its own timer without leaving another chain" do
    f = fixture()

    for {message, timer, other} <- [
          {:renew, :renew_timer, :deadline_timer},
          {:deadline, :deadline_timer, :renew_timer}
        ] do
      before = :sys.get_state(f.owner)
      send(f.owner, message)
      state = :sys.get_state(f.owner)
      assert Process.read_timer(before[timer]) == false
      assert is_integer(Process.read_timer(state[timer]))
      assert state[other] == before[other]
    end
  end

  test "idle_timer_keeps_records_bounded" do
    for setup <- [:closed, :open, :closing] do
      f = fixture()

      f =
        case setup do
          :closed ->
            assert {:ok, _} = RunResource.command(f.owner, action(f, "close", "resource_close"))
            f

          :open ->
            open(f)

          :closing ->
            f = open(f)
            assert {:ok, _} = RunResource.command(f.owner, action(f, "close", "resource_close"))
            f
        end

      before = snapshot(f)
      records = state_records(f)
      {:ok, head} = Store.read(f.store, :head, [f.options.held.live.key])

      for n <- 1..200 do
        :ok = Clock.advance(f.lease_clock, 30_000_000)
        send(f.owner, if(rem(n, 2) == 0, do: :renew, else: :deadline))
        assert {:ok, _} = RunResource.read(f.owner, 0)
      end

      # No state record; an open or closing owner renewed its lease, a closed one wrote nothing.
      assert snapshot(f) == before
      assert state_records(f) == records
      {:ok, renewed} = Store.read(f.store, :head, [f.options.held.live.key])

      if setup == :closed,
        do: assert(renewed.revision == head.revision),
        else: assert(renewed.revision > head.revision)

      assert {:ok, _} = cmd(f, "still-held", :tick)

      if setup == :closed do
        # Whoever sends input, a closed resource answers from its state and writes nothing,
        # although its lease has long lapsed.
        cleanup = f.options.resource.close_intent
        owner = effect(f, cleanup)

        for n <- 1..50, id = "after-" <> Integer.to_string(n) do
          assert {:ok, %{disposition: :applied}} = cmd(f, id <> "-pause", :pause)
          assert {:ok, %{disposition: :applied}} = cmd(f, id <> "-continue", :continue)
          assert {:ok, %{disposition: :applied}} = cmd(f, id <> "-tick", :tick)

          assert {:ok, %{disposition: :applied}} =
                   cmd(f, id <> "-end", {:input, end_input("run", time(f), "done")})

          assert {:ok, %{disposition: :late}} = cmd(f, id <> "-event", {:event, id, 1})
          assert {:ok, %{disposition: :late}} = dispatch(f, id <> "-send", cleanup, owner)

          assert {:ok, %{disposition: :late}} =
                   observed(f, id <> "-seen", cleanup, {:unknown, nil})

          assert {:refused, :closed} =
                   RunResource.command(f.owner, action(f, id <> "-close", "resource_close"))

          assert {:refused, :wrong_run} =
                   cmd(f, id <> "-other", {:input, end_input("other", time(f), "done")})
        end

        # Each answer names the last record and is not retained: a reused ID with another
        # time or body gets the same answer, not :id_conflict. A committed ID keeps its
        # receipt and its :id_conflict.
        last = List.last(before.entries).seq
        assert {:ok, %{seq: ^last, disposition: :applied}} = cmd(f, "after-1-pause", :pause)
        at(f, 77)
        assert {:ok, %{seq: ^last, disposition: :applied}} = cmd(f, "after-1-pause", :tick)

        assert {:ok, %{seq: ^last, disposition: :applied}} =
                 cmd(f, "after-1-end", {:input, end_input("run", 77, "other")})

        assert {:ok, %{seq: ^last, disposition: :late}} =
                 cmd(f, "after-1-event", {:event, "after-1", 2})

        close_receipt =
          hd(Enum.filter(before.entries, &(&1.command_id == {:action, "close"}))).receipt

        assert RunResource.command(f.owner, %{action(f, "close", "resource_close") | at_ms: 0}) ==
                 close_receipt

        assert {:refused, :id_conflict} =
                 RunResource.command(f.owner, action(f, "close", "resource_close"))

        refute_receive {:provider_call, _, _}, 100
        assert snapshot(f) == before
        assert state_records(f) == records
        assert {:ok, ^renewed} = Store.read(f.store, :head, [f.options.held.live.key])
      end

      # A restart: a closed resource writes nothing, its startup renewal included; a closing
      # one still renews (one Lease row) besides its recovery record.
      GenServer.stop(f.owner)
      key = f.options.held.live.key
      # The host's own acquisition comes first: the timers above let the lease lapse.
      {:held, held} =
        case Lease.hold(f.lease, key, "owner") do
          {:held, _} = held -> held
          {:lease_refused, %{reason: :stale}} -> Lease.claim(f.lease, key, "owner", 60_000)
        end

      {:ok, head} = Store.read(f.store, :head, [key])
      lease_rows = fn -> Enum.count(log_rows(f.store, key), &(&1.kind != "run_resource_state")) end
      leases = lease_rows.()
      states = length(state_records(f))
      {:ok, owner} = RunResource.start_link(%{f.options | held: held})
      {:ok, after_start} = Store.read(f.store, :head, [key])

      case setup do
        :closed ->
          assert after_start == head

        :closing ->
          assert lease_rows.() == leases + 1
          assert length(state_records(f)) == states + 1

        :open ->
          assert after_start.revision > head.revision
      end

      GenServer.stop(owner)
    end

    # Each record holds only what changed, so its size does not grow with history.
    f = fixture() |> open()

    sizes =
      for n <- 1..60 do
        assert {:ok, _} = cmd(f, "tick-" <> Integer.to_string(n), :tick)
        byte_size(List.last(state_records(f)))
      end

    # Only the digits of the growing command ID and sequence differ.
    assert Enum.max(sizes) - Enum.min(sizes) <= 8
    assert Enum.all?(state_records(f), &(Jason.decode!(&1)["version"] == 2))
    assert {:ok, %{disposition: :applied}} = cmd(f, "tick-30", :tick)
    model = :sys.get_state(f.owner).model
    before = snapshot(f)
    recovered = restart(f)
    after_restart = snapshot(recovered)
    count = length(before.entries)
    stored = fn e -> Map.delete(e, :effects) end

    assert Enum.map(Enum.take(after_restart.entries, count), stored) ==
             Enum.map(before.entries, stored)

    assert length(after_restart.entries) == count + 1

    assert model["receipts"] ==
             Map.take(
               :sys.get_state(recovered.owner).model["receipts"],
               Map.keys(model["receipts"])
             )

    assert {:ok, %{disposition: :applied}} = cmd(recovered, "tick-30", :tick)

    # Version-1 records stay readable; their timer and internal receipts are dropped.
    old = fixture()
    model = :sys.get_state(old.owner).model
    assert Map.keys(model["receipts"]) == []

    legacy_receipts = %{
      Jason.encode!(["control", ["timer", 3]]) => %{
        "command" => [0, ["tick"]],
        "receipt" => ["ok", 3, "applied"]
      },
      Jason.encode!(["control", ["internal", 1]]) => %{
        "command" => [0, ["initialize"]],
        "receipt" => ["ok", 1, "applied"]
      }
    }

    old = legacy(old, Map.put(model, "receipts", legacy_receipts), [])
    assert :sys.get_state(old.owner).model["receipts"] == %{}
    assert {:ok, _} = RunResource.command(old.owner, action(old, "close", "resource_close"))
    before = snapshot(old)
    assert snapshot(restart(old)) == before
  end

  # Appends one version-1 record (complete state) as written before the patch format.
  defp legacy(f, model, effects) do
    GenServer.stop(f.owner)
    key = f.options.held.live.key
    {:held, held} = Lease.hold(f.lease, key, "owner")
    seq = held.live.revision + 1

    entry = %{
      "seq" => seq,
      "command_id" => ["control", ["internal", seq]],
      "receipt" => ["ok", seq, "applied"],
      "effects" => effects,
      "inputs" => [],
      "budget_command" => nil
    }

    payload = Jason.encode!(%{"version" => 1, "state" => model, "entry" => entry})
    {:held, held} = Lease.write(f.lease, held, [{"run_resource_state", 1, payload}])
    {:ok, owner} = RunResource.start_link(%{f.options | held: held})
    %{f | owner: owner}
  end

  defp state_records(f) do
    for row <- log_rows(f.store, f.options.held.live.key),
        row.kind == "run_resource_state",
        do: row.payload
  end

  defp raw_effects(f),
    do: Enum.flat_map(state_records(f), &Jason.decode!(&1)["entry"]["effects"])

  defp budget_commands(f),
    do: snapshot(f).entries |> Enum.map(& &1.budget_command) |> Enum.reject(&is_nil/1)

  defp end_input(run, at, outcome) do
    {:ok, checked} =
      PatternStep.decode(%{
        "type" => "input",
        "version" => 1,
        "kind" => "run_ended",
        "at_ms" => at,
        "schema_id" => "elzoo.run-resource.run-ended",
        "schema_version" => 1,
        "payload" => %{"run_id" => run, "outcome" => outcome}
      })

    checked
  end

  defp budget_step(state, at, input) do
    {:Transition, next, {:some, result}} = Budget.step(state, {at, input})
    {next, result}
  end

  defp log_rows(store, key) do
    {:ok, head} = Store.read(store, :head, [key])
    {:ok, rows, _} = DurableLog.read(store, key, 1, max(1, head.revision))
    rows
  end

  defp consume(store, resource) do
    retained =
      case log_rows(store, "run-log") do
        [] ->
          {:ok, budget} = Budget.initial("budget", "inc", 10, "credits")

          {budget, {:reserved, _}} =
            budget_step(
              budget,
              1,
              {:reserve,
               %{cap: 10, unit: "credits", cost_ref: "resource-cost", estimate: 1, expiry: 100}}
            )

          %{cursor: 0, inputs: [], budget_commands: [], budget: budget}

        rows ->
          :erlang.binary_to_term(List.last(rows).payload, [:safe])
      end

    {:ok, delivery} = RunResource.read(resource.owner, retained.cursor)

    Enum.reduce(delivery.entries, retained, fn entry, retained ->
      # Destination updates and cursor share one retained Run-log append.
      next = %{
        cursor: entry.seq,
        inputs: retained.inputs ++ entry.inputs,
        budget:
          if(entry.budget_command,
            do: elem(budget_step(retained.budget, 1, entry.budget_command), 0),
            else: retained.budget
          ),
        budget_commands:
          retained.budget_commands ++ if(entry.budget_command, do: [entry.budget_command], else: [])
      }

      {module, _} = store
      {:ok, current} = Store.read(store, :head, ["run-log"])

      {:ok, rows, _} =
        Record.records(
          "run-log",
          current.revision,
          [{"delivery", 1, :erlang.term_to_binary(next)}],
          elem(store, 1).fold,
          elem(store, 1).limits
        )

      {:committed, _} = module.append(store, "run-log", current.revision, rows, [])
      next
    end)
  end

  test "read_fences_ownership_and_expiry" do
    # Seized lease causes read/2 to fail closed with :ownership_lost and stop the stale owner.
    seized = fixture() |> open()
    ref = Process.monitor(seized.owner)

    {:held, _} =
      Lease.seize(
        seized.lease,
        seized.options.held.live.key,
        "replacement",
        60_000,
        :operator_takeover
      )

    assert {:error, :ownership_lost} = RunResource.read(seized.owner, 0)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1_000

    # Expired lease (with no seizure) also fails closed on read/2 and stops the stale owner.
    expired = fixture() |> open()
    ref2 = Process.monitor(expired.owner)
    :ok = Clock.advance(expired.lease_clock, 60_000_000)
    assert {:error, :ownership_lost} = RunResource.read(expired.owner, 0)
    assert_receive {:DOWN, ^ref2, :process, _, :normal}, 1_000
  end

  test "transient_unavailable_preserves_owner_within_ttl_and_entries_remain_ascending" do
    f = fixture() |> open()
    assert {:ok, _} = cmd(f, "tick-1", :tick)
    assert {:ok, _} = cmd(f, "tick-2", :tick)

    # Inject transient :unavailable on :head during :renew timer and command; owner stays alive.
    Memory.fault(f.store, :head, :unavailable)
    send(f.owner, :renew)
    Process.sleep(20)
    assert Process.alive?(f.owner)

    Memory.fault(f.store, :head, :unavailable)
    assert {:error, :unavailable} = cmd(f, "tick-3", :tick)
    assert Process.alive?(f.owner)

    # Once store recovers, commands and cursor reads work normally in ascending seq order.
    assert {:ok, %{seq: s3}} = cmd(f, "tick-3", :tick)
    {:ok, all} = RunResource.read(f.owner, 0)
    seqs = Enum.map(all.entries, & &1.seq)
    assert seqs == Enum.sort(seqs)
    assert List.last(seqs) == s3

    mid = Enum.at(seqs, div(length(seqs), 2))
    {:ok, tail} = RunResource.read(f.owner, mid)
    assert Enum.map(tail.entries, & &1.seq) == Enum.filter(seqs, &(&1 > mid))
  end

  test "post_renew_unavailable_on_expire_first_preserves_revision" do
    f = fixture() |> open()
    Agent.update(f.clock, fn _ -> 1_000_000 end)
    orig_limits = :sys.get_state(f.owner).lease.limits

    # Force Lease.write (client-side Record.records check in expire_first) to reject while
    # Lease.renew (evaluated inside Lease.Memory backend) succeeds and advances revision R -> R+1.
    :sys.replace_state(f.owner, fn s -> put_in(s.lease.limits.max_record_bytes, 250) end)

    # 1. Timer path: handle_info(:renew) renews R -> R+1, then expire_first fails :unavailable.
    rev_before = :sys.get_state(f.owner).held.live.revision
    send(f.owner, :renew)
    # Wait for handle_info(:renew) to finish processing before restoring limits for read/2.
    assert :sys.get_state(f.owner).held.live.revision == rev_before + 1
    assert Process.alive?(f.owner)
    :sys.replace_state(f.owner, fn s -> put_in(s.lease.limits, orig_limits) end)
    assert {:ok, %{state: %{phase: :open}}} = RunResource.read(f.owner, 0)
    rev_after_timer = rev_before + 1

    # 2. Command path: execute_new renews R+1 -> R+2, then expire_first fails :unavailable.
    :sys.replace_state(f.owner, fn s -> put_in(s.lease.limits.max_record_bytes, 250) end)
    assert {:error, :unavailable} = cmd(f, "after-deadline", :tick)
    assert Process.alive?(f.owner)
    assert :sys.get_state(f.owner).held.live.revision == rev_after_timer + 1

    # Updated post-renew revision must be preserved so read/2 does not self-fence with :ownership_lost.
    :sys.replace_state(f.owner, fn s -> put_in(s.lease.limits, orig_limits) end)
    assert {:ok, %{state: %{phase: :open}}} = RunResource.read(f.owner, 0)
    assert :sys.get_state(f.owner).model["expired"] == false

    # Confirm the retried command commits expiry cleanly.
    assert {:ok, _} = cmd(f, "after-deadline", :tick)
    assert snapshot(f).state.phase == :closing
    assert :sys.get_state(f.owner).model["expired"] == true
  end

  test "deadline_unavailable_retries_with_backoff_without_spawning_renew_chains" do
    f = fixture() |> open()
    initial_renew_timer = :sys.get_state(f.owner).renew_timer
    assert is_reference(initial_renew_timer)

    Agent.update(f.clock, fn _ -> 1_000_000 end)
    Memory.fault(f.store, :head, :unavailable)
    send(f.owner, :deadline)
    Process.sleep(15)

    assert Process.alive?(f.owner)
    state = :sys.get_state(f.owner)
    assert state.renew_timer == initial_renew_timer
    assert is_reference(state.deadline_timer)

    # Once storage is healthy, the backed-off :deadline timer fires and commits expiry cleanly.
    Process.sleep(200)
    assert snapshot(f).state.phase == :closing
    assert :sys.get_state(f.owner).model["expired"] == true
  end

  test "post_dispatch_unavailable_returns_unknown_and_stops_owner" do
    f = fixture()
    command = action(f, "open", "resource_open")
    assert {:ok, %{disposition: :accepted}} = RunResource.command(f.owner, command)
    descriptor = intent("open", "resource_open")
    intent_owner = effect(f, descriptor)
    ref = Process.monitor(f.owner)

    # #1 pre-dispatch renew, #2 pre-dispatch commit, #3 post-dispatch renew (fails :unavailable).
    Agent.update(f.inject, fn _ -> {3, :unavailable} end)

    assert {:unknown, %{command_id: "send-open"}} =
             dispatch(f, "send-open", descriptor, intent_owner)

    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1_000
    assert_receive {:provider_call, _, _}, 1_000
  end

  test "unknown_reply_keeps_any_command_shape" do
    # A call that exits other than :noproc is unknown; only a map command has an id.
    lost = fn -> spawn(fn -> receive(do: ({:"$gen_call", _, _} -> exit(:lost))) end) end
    assert {:unknown, %{command_id: nil}} = RunResource.command(lost.(), :not_a_map)
    assert {:unknown, %{command_id: nil}} = RunResource.command(lost.(), ["action", "id"])
    assert {:unknown, %{command_id: "kept"}} = RunResource.command(lost.(), %{id: "kept"})
  end

  test "R11-6: empty Enumerable structs (MapSet, Range) and improper lists are refused without crashing owner" do
    f = fixture() |> open()
    rev_before = :sys.get_state(f.owner).held.live.revision

    for bad <- [MapSet.new(), 1..0//1, ["ok" | :improper]] do
      assert {:refused, :invalid_input} =
               RunResource.command(f.owner, %{
                 id: "bad-#{:erlang.phash2(bad)}",
                 at_ms: 10,
                 body: {:event, "ev-#{:erlang.phash2(bad)}", bad}
               })

      assert Process.alive?(f.owner)
    end

    assert :sys.get_state(f.owner).held.live.revision == rev_before
    assert {:ok, %{state: %{phase: :open}}} = RunResource.read(f.owner, 0)
  end
end
