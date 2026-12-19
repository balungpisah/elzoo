# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_host_test_helper.exs", __DIR__)

defmodule Elzoo.RunHostAiTest do
  # The AI text bindings of the host on disposable PostgreSQL with the scripted stub of
  # integration/ai-text-anthropic: admission refusals, the sink route, the outcome
  # translation and the pause operand. The engine inputs and sink calls are observed
  # by call tracing.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  import Elzoo.RunHost.TestHelper
  alias Elzoo.{AiText, DynamicUnits, RunEngine, RunHost}
  alias Elzoo.DurableLog.PostgresHarness
  alias Elzoo.EffectIntent.Model
  alias Elzoo.RunHost.{Ai, TestAgent}

  setup_all do
    repo = database()
    on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  describe "admission_refusal" do
    test "a request with an image part is settled refused, with no intent and no stub call" do
      env = postgres()
      stub = stub([answer("never sent")])
      {host, _} = host(env, notify())
      spec = spec("image", stub, pattern: agent(image_input: true))
      image = %{"artifact" => %{"id" => "img-1", "version" => 1}, "media_type" => "image/png"}

      assert :ok = RunHost.start_run(host, :image, spec)

      assert {:ok, :applied} =
               RunHost.input(
                 host,
                 :image,
                 "start",
                 start_input("Look.", %{"images" => [image]}),
                 verified(spec)
               )

      assert_receive {:terminal, :image, :failed}, 5_000
      entries = transcript(host, :image, spec)
      occurrence = hd(for %{type: :gate, occurrence: o} <- entries, do: o)

      assert [%{verdict: :deny, reason: "unsupported_feature"}] =
               for(%{type: :gate, occurrence: ^occurrence} = e <- entries, do: e)

      assert [%{outcome: "refused", reason: "unsupported_feature", actual: 0}] =
               settlements(entries, "bot:m:1")

      assert requests(stub) == []
      assert streams(env, "intent/%") == []
      assert streams(env, "intent-host/%") == []
      assert :ok = RunHost.reap(host, :image)
    end
  end

  describe "sink_route" do
    test "the key derives from the Run, the action's Attempt and its ID; a duplicate delivery gives no second input" do
      env = postgres()
      stub = stub([answer("once")])
      {host, _} = host(env, notify())
      clock = pause_probe_clock()
      spec = spec("dup", stub, budget_rule: :finish, context: clock.context)
      trace([{AiText.Sink, :deliver, 4}, {RunEngine, :input, 4}])

      assert :ok = RunHost.start_run(host, :dup, spec)
      worker = run(host, :dup).worker
      Agent.update(clock.probe, &%{&1 | worker: worker})
      assert {:ok, :applied} = RunHost.input(host, :dup, "start", start_input(), verified(spec))
      assert_receive {:terminal, :dup, :completed}, 5_000
      assert_receive {:trace, _, :call, {AiText.Sink, :deliver, [sink, key, attempt, outcome]}}

      reference =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary({spec.run_id, spec.attempt_id, "bot:m:1"}, [:deterministic])
        )
        |> Base.encode16(case: :lower)

      assert key ==
               Model.key([
                 "tenant",
                 "anthropic:test-workspace",
                 "run-host-test",
                 "generate",
                 reference
               ])

      assert streams(env, "intent/%") == [Model.stream(key)]

      first = engine_input(&ai_input?/1)
      assert first.reply == {:ok, :applied}
      occurrence = occurrence(transcript(host, :dup, spec), "bot:m:1")
      assert first.id == Ai.input_id(spec.run_id, spec.attempt_id, occurrence)
      assert byte_size(first.id) == 67

      assert first.context == %{
               run_id: spec.run_id,
               attempt_id: spec.attempt_id,
               occurrence: occurrence,
               dispatch: "dispatched",
               actual: 2_598
             }

      assert first.frame["outcome"] == "completed"
      assert first.frame["schema_id"] == "elzoo.ai-text.result"

      assert Map.keys(first.frame["payload"]) |> Enum.sort() == [
               "content",
               "finish",
               "tool_proposals"
             ]

      assert :ok = AiText.Sink.deliver(sink, key, attempt, outcome)
      _ = :sys.get_state(run(host, :dup).worker)
      id = first.id
      refute_receive {:trace, _, :call, {RunEngine, :input, [_, ^id | _]}}, 300

      assert [%{outcome: "completed", actual: 2_598}] =
               settlements(transcript(host, :dup, spec), "bot:m:1")

      assert length(ai_inputs(env, spec)) == 1
      assert length(requests(stub)) == 1
      assert Agent.get(clock.probe, & &1.samples) == []
    end

    test "under budget_rule :pause the duplicate is recognized after the context gives another pause deadline" do
      env = postgres()
      stub = stub([answer("paused rule")])
      {host, _} = host(env, notify())
      {:ok, samples} = Agent.start_link(fn -> 0 end)

      context = fn ->
        n = Agent.get_and_update(samples, &{&1, &1 + 1})

        %{
          policy: policy(),
          authority: [%{target: "document", field: "published", value: true}],
          resource_names: ["document"],
          pause_deadline: clock() + 600_000 + n
        }
      end

      spec = spec("pause", stub, budget_rule: :pause, context: context)
      trace([{AiText.Sink, :deliver, 4}, {RunEngine, :input, 4}])

      assert :ok = RunHost.start_run(host, :pause, spec)

      assert {:ok, :applied} =
               RunHost.input(
                 host,
                 :pause,
                 "start",
                 start_input(),
                 verified(spec, %{pause_deadline: clock() + 600_000})
               )

      assert_receive {:terminal, :pause, :completed}, 5_000
      assert_receive {:trace, _, :call, {AiText.Sink, :deliver, [sink, key, attempt, outcome]}}
      first = engine_input(&ai_input?/1)
      assert first.reply == {:ok, :applied}
      assert is_integer(first.context.pause_deadline)
      assert context.().pause_deadline != first.context.pause_deadline

      assert :ok = AiText.Sink.deliver(sink, key, attempt, outcome)
      _ = :sys.get_state(run(host, :pause).worker)
      id = first.id
      refute_receive {:trace, _, :call, {RunEngine, :input, [_, ^id | _]}}, 300
      assert [{_, record}] = ai_inputs(env, spec)
      assert record.context.pause_deadline == first.context.pause_deadline
      assert [%{outcome: "completed"}] = settlements(transcript(host, :pause, spec), "bot:m:1")
    end

    test "under budget_rule :pause an outcome that the engine did not take is sent again with the context of its first submission, whatever the context gives now" do
      env = postgres(harness: true)

      stub =
        stub(fn
          "call a" -> answer("a")
          "call b" -> {:block, answer("b")}
        end)

      {host, _} = host(env, notify())
      {:ok, samples} = Agent.start_link(fn -> 0 end)

      # Every sample gives another future pause deadline.
      context = fn ->
        n = Agent.get_and_update(samples, &{&1, &1 + 1})

        %{
          policy: policy(),
          authority: [%{target: "document", field: "published", value: true}],
          resource_names: ["document"],
          pause_deadline: clock() + 600_000 + 1_000 * n
        }
      end

      spec =
        spec("kept", stub,
          pattern: two_calls(),
          retention: 1,
          budget_rule: :pause,
          context: context
        )

      trace([{RunEngine, :input, 4}])

      assert :ok = RunHost.start_run(host, :kept, spec)

      assert {:ok, :applied} =
               RunHost.input(
                 host,
                 :kept,
                 "start",
                 start_input(),
                 verified(spec, %{pause_deadline: clock() + 600_000})
               )

      assert_receive {:stub_entered, blocked}, 5_000
      _a = engine_input(&ai_input?/1)
      eventually(fn -> length(settlements(transcript(host, :kept, spec), "a")) == 1 end)

      # The next Unit read fails: the outcome of b is not taken (nothing is known about it)
      # and is sent again with its first context.
      PostgresHarness.hook(env.stores[:unit_store], :inject, [:read, :unavailable])
      send(blocked, :release)

      first = engine_input(&ai_input?/1)
      assert first.reply == {:error, :unavailable}
      second = engine_input(&ai_input?/1)
      assert second.id == first.id
      assert second.reply == {:ok, :applied}

      assert :erlang.term_to_binary({second.id, second.frame, second.context}, [:deterministic]) ==
               :erlang.term_to_binary({first.id, first.frame, first.context}, [:deterministic])

      assert_receive {:terminal, :kept, :completed}, 5_000
      assert [{_, _a}, {_, _b}] = ai_inputs(env, spec)
      assert Enum.count(ai_inputs(env, spec), &(elem(&1, 0) == first.id)) == 1
      assert context.().pause_deadline != first.context.pause_deadline
    end

    for scenario <- [:first, :failed_readiness, :resample] do
      test "ELZ-576 outcome #{scenario} samples the pause deadline after readiness" do
        outcome_samples_after_readiness(unquote(scenario))
      end
    end

    for scenario <- [:first, :resample] do
      test "ELZ-576 outcome #{scenario} with no future pause operand follows its retry policy" do
        outcome_samples_after_readiness(unquote(scenario), true)
      end
    end

    test "ELZ-576 outcome retries the same bytes after an unknown input call exit" do
      {host, env, spec, clock, worker, engine, provider} = held_pause_outcome()
      trace([{RunEngine, :input, 4}])
      test = self()

      probe =
        engine_probe(worker, engine, fn
          {:input, "ai:" <> _, _, _}, _ ->
            send(test, {:outcome_exit_held, self()})
            wait_to_exit_input_probe()

          _, forward ->
            forward.()
        end)

      send(provider, :release)
      assert_receive {:outcome_exit_held, ^probe}, 5_000

      assert_receive {:trace, ^worker, :call, {RunEngine, :input, [^probe, id, frame, context]}},
                     5_000

      assert ai_inputs(env, spec) == []
      Agent.update(clock.probe, &%{&1 | window: 800})

      assert %{inputs: %{^id => %{context: ^context}}} =
               restore_engine_after_exit(worker, probe, engine)

      retry = engine_input(&(&1 == id))
      assert retry.reply == {:ok, :applied}

      assert :erlang.term_to_binary({retry.id, retry.frame, retry.context}, [:deterministic]) ==
               :erlang.term_to_binary({id, frame, context}, [:deterministic])

      assert_receive {:terminal, :probe, :completed}, 5_000
      assert [{^id, _}] = ai_inputs(env, spec)
      assert Agent.get(clock.probe, & &1.samples) == [context.pause_deadline]
      assert {:ok, %{outcome: :completed}} = RunHost.status(host, :probe)
    end

    test "acknowledged inputs: no second journal input after Unit dedup eviction, no submission by a retry after success" do
      env = postgres(harness: true)

      stub =
        stub(fn
          "call a" -> answer("a")
          "call b" -> {:block, answer("b")}
        end)

      {host, _} = host(env, notify())
      spec = spec("acked", stub, pattern: two_calls(), retention: 1)
      trace([{AiText.Sink, :deliver, 4}, {RunEngine, :input, 4}])

      assert :ok = RunHost.start_run(host, :acked, spec)
      assert {:ok, :applied} = RunHost.input(host, :acked, "start", start_input(), verified(spec))
      assert_receive {:stub_entered, blocked}, 5_000
      a = delivery!("a")
      eventually(fn -> length(settlements(transcript(host, :acked, spec), "a")) == 1 end)

      # The next Unit read fails: the outcome of b is not taken and is retried.
      PostgresHarness.hook(env.stores[:unit_store], :inject, [:read, :unavailable])
      send(blocked, :release)
      b = delivery!("b")
      worker = run(host, :acked).worker
      eventually(fn -> map_size(:sys.get_state(worker).retries) == 1 end)
      apply(AiText.Sink, :deliver, b)
      assert_receive {:terminal, :acked, :completed}, 5_000
      Process.sleep(500)
      [_, key_b | _] = b
      id_b = input_of(host, :acked, spec, key_b)
      b_calls = for {:trace, _, :call, {RunEngine, :input, [_, ^id_b | _]}} <- messages(), do: id_b
      assert length(b_calls) == 2

      # After the finish, a's input ID left the Unit's retention of 1.
      apply(AiText.Sink, :deliver, a)
      _ = :sys.get_state(worker)
      assert length(ai_inputs(env, spec)) == 2
      assert [%{outcome: "completed"}] = settlements(transcript(host, :acked, spec), "a")
    end

    test "a timeout is dispatch unknown with no actual" do
      env = postgres()
      stub = stub([{:transport_error, :timeout}])
      {host, _} = host(env, notify())
      spec = spec("timeout", stub)

      assert :ok = RunHost.start_run(host, :timeout, spec)
      assert {:ok, :applied} = RunHost.input(host, :timeout, "start", start_input(), verified(spec))
      assert_receive {:terminal, :timeout, :failed}, 5_000

      assert [{_, record}] = ai_inputs(env, spec)
      assert record.input["outcome"] == "unknown"

      assert record.input["payload"] == %{
               "reason" => "timeout",
               "retry_after" => nil,
               "candidate" => nil
             }

      assert record.correlation == %{occurrence: record.correlation.occurrence, dispatch: "unknown"}

      assert [%{outcome: "unknown", actual: :unknown}] =
               settlements(transcript(host, :timeout, spec), "bot:m:1")
    end

    test "a completion over the engine's payload bound is refused too_large, dispatched, with no actual" do
      env = postgres()
      stub = stub([answer(String.duplicate("x", 70 * 1_024))])
      {host, _} = host(env, notify())
      spec = spec("large", stub)

      assert :ok = RunHost.start_run(host, :large, spec)
      assert {:ok, :applied} = RunHost.input(host, :large, "start", start_input(), verified(spec))
      assert_receive {:terminal, :large, :failed}, 5_000

      assert [{_, record}] = ai_inputs(env, spec)
      assert record.input["outcome"] == "refused"
      assert record.input["schema_id"] == "elzoo.ai-text.result"

      assert record.input["payload"] == %{
               "reason" => "too_large",
               "retry_after" => nil,
               "candidate" => nil
             }

      assert record.correlation == %{
               occurrence: record.correlation.occurrence,
               dispatch: "dispatched"
             }

      # No actual: the call's estimate of 1,000 stays reserved, and nothing is committed
      # for it.
      assert [%{outcome: "refused", actual: :unknown}] =
               settlements(transcript(host, :large, spec), "bot:m:1")

      assert %{reserved: 1_000, committed: 0} = budget(host, spec)

      assert {:failed, %{payload: %{"reason" => "model_call_not_completed"}}} =
               RunHost.result(host, :large, scope(spec), limits())

      assert length(requests(stub)) == 1
    end

    test "a small completion whose tool arguments reach the engine's 32 levels is refused too_large, dispatched, with no actual; its reservation stays reserved" do
      # 30 nested objects in the arguments: the deepest sits at level 32 of the
      # completed view (view 0, tool_proposals 1, proposal 2, arguments 3).
      {host, env, spec, stub} = deep_call("deep", 30)

      assert [{_, record}] = ai_inputs(env, spec)
      assert record.input["kind"] == "action_outcome"
      assert record.input["action_id"] == "deep"
      assert record.input["outcome"] == "refused"
      assert record.input["schema_id"] == "elzoo.ai-text.result"
      assert record.input["schema_version"] == 1

      assert record.input["payload"] == %{
               "reason" => "too_large",
               "retry_after" => nil,
               "candidate" => nil
             }

      # Dispatched, and no actual although the provider reported a usage that converts.
      assert record.correlation == %{
               occurrence: record.correlation.occurrence,
               dispatch: "dispatched"
             }

      assert [%{outcome: "refused", actual: :unknown}] =
               settlements(transcript(host, :deep, spec), "deep")

      # The call's reservation (its estimate of 1,000) stays reserved; nothing committed.
      assert %{reserved: 1_000, committed: 0} = budget(host, spec)
      assert length(requests(stub)) == 1
    end

    test "the same completion one level shallower settles completed with its actual" do
      {host, env, spec, _} = deep_call("shallow", 29)
      assert_receive {:terminal, :shallow, :completed}, 5_000

      assert [{_, record}] = ai_inputs(env, spec)
      assert record.input["outcome"] == "completed"

      assert [%{"arguments" => arguments, "malformed" => nil}] =
               record.input["payload"]["tool_proposals"]

      assert arguments == nested(29)

      assert record.correlation == %{
               occurrence: record.correlation.occurrence,
               dispatch: "dispatched",
               actual: 2_598
             }

      assert [%{outcome: "completed", actual: 2_598}] =
               settlements(transcript(host, :shallow, spec), "shallow")

      assert %{reserved: 0} = budget(host, spec)
    end

    test "a sink failure gives no input, and no delivery gives no settlement" do
      env = postgres()
      stub = stub([{:block, answer("held")}])
      {host, _} = host(env, notify())
      spec = spec("silent", stub)
      trace([{AiText.Adapter, :send_effect, 1}])

      assert :ok = RunHost.start_run(host, :silent, spec)
      assert {:ok, :applied} = RunHost.input(host, :silent, "start", start_input(), verified(spec))
      assert_receive {:stub_entered, _}, 5_000
      assert_receive {:trace, _, :call, {AiText.Adapter, :send_effect, [request]}}
      worker = run(host, :silent).worker

      log =
        capture_log(fn ->
          assert :ok = request.context.sink.(request.key, {:sink_failed, request.attempt_id})
          _ = :sys.get_state(worker)
        end)

      assert log =~ "a sink failure"
      Process.sleep(200)
      assert ai_inputs(env, spec) == []
      assert {:ok, %{slots: slots, outcome: nil}} = RunHost.status(host, :silent)
      assert [%{phase: :running}] = for({_, %{action_id: "bot:m:1"} = slot} <- slots, do: slot)
      assert settlements(transcript(host, :silent, spec), "bot:m:1") == []
      assert :ok = RunHost.reap(host, :silent)
      assert length(requests(stub)) == 1
    end

    test "an outcome is kept when the route cannot be read for a moment, and settles once" do
      env = postgres(harness: true)
      stub = stub([{:block, answer("after a failed read")}])
      {host, _} = host(env, notify())
      spec = spec("transient", stub)

      assert :ok = RunHost.start_run(host, :transient, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :transient, "start", start_input(), verified(spec))

      assert_receive {:stub_entered, blocked}, 5_000
      PostgresHarness.hook(env.stores[:unit_store], :inject, [:read, :unavailable])
      send(blocked, :release)
      assert_receive {:terminal, :transient, :completed}, 5_000
      assert [%{outcome: "completed"}] = settlements(transcript(host, :transient, spec), "bot:m:1")
    end

    test "a successful call held past idle_ms keeps its Unit awake and settles completed" do
      env = postgres()
      stub = stub([{:block, answer("slow but complete")}])
      {host, _} = host(env, notify() ++ [idle_ms: 300])
      spec = spec("awake", stub)

      assert :ok = RunHost.start_run(host, :awake, spec)
      assert {:ok, :applied} = RunHost.input(host, :awake, "start", start_input(), verified(spec))
      assert_receive {:stub_entered, blocked}, 5_000
      Process.sleep(1_200)
      send(blocked, :release)
      assert_receive {:terminal, :awake, :completed}, 5_000
      assert [%{outcome: "completed"}] = settlements(transcript(host, :awake, spec), "bot:m:1")
    end

    test "a begin_attempt in the middle of a Run: an old-Attempt delivery and a new-Attempt call each route and settle once" do
      env = postgres()

      stub =
        stub(fn
          "call m1" -> {:block, answer("old Attempt")}
          "call m2" -> answer("new Attempt")
        end)

      {host, _} = host(env, notify())
      trace([{RunEngine, :input, 4}])
      spec = spec("attempts", stub, pattern: starts())

      assert :ok = RunHost.start_run(host, :attempts, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :attempts, "start", start_input(), verified(spec))

      assert_receive {:stub_entered, blocked}, 5_000

      assert {:ok, :applied} =
               RunHost.control(
                 host,
                 :attempts,
                 "second",
                 %{kind: :begin_attempt, attempt_id: "second"},
                 verified(spec)
               )

      second = %{spec | attempt_id: "second"}

      assert {:ok, :applied} =
               RunHost.input(host, :attempts, "start-2", start_input(), verified(second))

      eventually(fn -> length(settlements(transcript(host, :attempts, spec), "m2")) == 1 end)

      {context, log} =
        with_log(fn ->
          send(blocked, :release)

          receive do
            {:trace, _, :call,
             {RunEngine, :input, [_, "ai:" <> _, %{"action_id" => "m1"}, context]}} ->
              context
          after
            5_000 -> flunk("the old-Attempt delivery reached no engine input")
          end
          |> tap(fn _ -> _ = :sys.get_state(run(host, :attempts).worker) end)
        end)

      refute log =~ "no route"
      assert context.attempt_id == spec.attempt_id
      entries = transcript(host, :attempts, spec)
      assert [%{outcome: "unknown"}] = settlements(entries, "m1")
      assert [%{outcome: "completed"}] = settlements(entries, "m2")

      d = descriptor(stub)
      {:ok, b} = AiText.Binding.load(d.ai_text[:binding])

      for {action, attempt} <- [{"m1", spec.attempt_id}, {"m2", "second"}] do
        key =
          Model.key([
            "tenant",
            b.provider_account,
            b.id,
            "generate",
            Ai.ref(spec.run_id, attempt, action)
          ])

        assert Model.stream(key) in streams(env, "intent/%")
      end

      assert :ok = RunHost.reap(host, :attempts)
    end
  end

  describe "unit_awake" do
    test "a cold first dispatch with a short idle_ms: the Unit stays awake through the catalog load, with no caller warm-up" do
      env = postgres()
      stub = stub([answer("cold")])
      {host, _} = host(env, notify() ++ [idle_ms: 300])
      spec = spec("cold", stub)
      assert :ok = RunHost.start_run(host, :cold, spec)

      # The adapter's model catalog is unloaded: the first admission loads it again
      # while the engine's input waits, far longer than idle_ms.
      LLMDB.Store.clear!()

      {micros, reply} =
        :timer.tc(fn -> RunHost.input(host, :cold, "start", start_input(), verified(spec)) end)

      assert reply == {:ok, :applied}
      assert micros > 300_000
      assert_receive {:terminal, :cold, :completed}, 5_000
      assert [%{outcome: "completed"}] = settlements(transcript(host, :cold, spec), "bot:m:1")
    end

    test "a transcript read that holds the worker for 20 keep-alive touches while a call is in flight: the Unit stays awake and the call settles completed, unless the declared limit applies" do
      idle_ms = 300
      env = postgres()
      stub = stub([{:block, answer("after the held read")}])
      {proof_cell, proof} = proof_cell()
      {host, specs} = host(env, notify() ++ [idle_ms: idle_ms, fencing_proof: proof])
      spec = spec("held-read", stub)
      remember(specs, :held_read, spec)

      assert :ok = RunHost.start_run(host, :held_read, spec)

      with_idle_trace(host, spec, idle_ms, fn trace ->
        reply = RunHost.input(host, :held_read, "start", start_input(), verified(spec))
        start_events = idle_trace_events(trace)

        case reply do
          {:ok, :applied} ->
            hold_transcript_read(host, spec, trace, start_events)

          {:error, :delivery_unknown} ->
            assert_start_idle_loss(host, spec, trace, start_events, "bot:m:1", proof_cell)

          other ->
            flunk("unexpected start reply: #{inspect(other)}; trace: #{inspect(start_events)}")
        end
      end)
    end

    test "a missed keep-alive touch during start settles the in-flight call as lost after reopen" do
      idle_ms = 300
      stub = stub([{:block, answer("never delivered")}, answer("second call")])
      {TestAgent, :step, state} = agent()
      spec = spec("held-read-start", stub, pattern: {__MODULE__, :held_start_step, state})
      {env, barrier} = hold_second_intent(postgres(), spec, stub)
      {proof_cell, proof} = proof_cell()
      {host, specs} = host(env, notify() ++ [idle_ms: idle_ms, fencing_proof: proof])
      remember(specs, :held_read, spec)
      assert :ok = RunHost.start_run(host, :held_read, spec)

      with_idle_trace(host, spec, idle_ms, fn trace ->
        starter =
          Task.async(fn ->
            RunHost.input(host, :held_read, "start", start_input(), verified(spec))
          end)

        try do
          assert_receive {:stub_entered, _provider}, 25_000
          assert_receive {^barrier, intent}, 5_000

          # The second intent holds the same start input open after the first
          # call reached the provider. The directory's real idle timer can now
          # expire while this Run's keep-alive misses its touches.
          deadline = System.monotonic_time(:millisecond) + 5_000
          initial_events = held_for_touches(trace, {1, trace.from}, deadline, 1, [])
          monitor = Process.monitor(trace.unit)

          events =
            try do
              assert :erlang.suspend_process(trace.keep_alive)

              try do
                assert_receive {:DOWN, ^monitor, :process, _, :shutdown}, 5_000
                send(intent, {barrier, :release})
                assert Task.await(starter, 5_000) == {:error, :delivery_unknown}
                initial_events ++ idle_trace_events(trace)
              after
                if Process.alive?(trace.keep_alive), do: :erlang.resume_process(trace.keep_alive)
              end
            after
              send(intent, {barrier, :release})
              Process.demonitor(monitor, [:flush])
            end

          assert_start_idle_loss(host, spec, trace, events, "bot:m:1", proof_cell)
        after
          Task.shutdown(starter, :brutal_kill)
        end
      end)
    end

    test "an idle Run sleeps: with no input in progress and no call in flight its keep-alive touches nothing" do
      env = postgres()
      {host, _} = host(env, notify() ++ [idle_ms: 200])
      spec = spec("idle", stub([]))
      units = state(host).units

      assert :ok = RunHost.start_run(host, :idle_unit, spec)
      %{pids: %{keep_alive: keep_alive}} = run(host, :idle_unit)
      eventually(fn -> Registry.lookup(units, "unit/idle") == [] end)
      assert Process.alive?(keep_alive)
      assert {:ok, %{phase: :active}} = RunHost.status(host, :idle_unit)
      assert :ok = RunHost.reap(host, :idle_unit)
    end
  end

  describe "route_verification" do
    test "a wake whose route cannot be read is {:route, :history}, never woken, and leaves no Run" do
      {host, env, _} = woken_once("unread")
      hold_engine(state(host).names, "unit/unread")
      wake = Task.async(fn -> RunHost.wake(host, [:unread]) end)
      assert_receive {:engine_held, engine}, 10_000
      prune!(env, "unit/unread")
      :sys.resume(engine)
      assert [unread: {:error, {:route, :history}}] = Task.await(wake)
      assert run(host, :unread) == nil
    end

    test "a wake whose route read fails for a moment and then for good is {:route, :history}, never woken" do
      {host, env, _} = woken_once("flaky", harness: true)
      hold_engine(state(host).names, "unit/flaky")
      wake = Task.async(fn -> RunHost.wake(host, [:flaky]) end)
      assert_receive {:engine_held, engine}, 10_000
      # The first read finds the Unit view unavailable; the next one a pruned history.
      PostgresHarness.hook(env.stores[:unit_store], :inject, [:read, :unavailable])
      prune!(env, "unit/flaky")
      :sys.resume(engine)
      assert [flaky: {:error, {:route, :history}}] = Task.await(wake)
      assert run(host, :flaky) == nil
    end

    test "a live Run whose route cannot be read for good reports its delivery and gives no input" do
      env = postgres()
      stub = stub([{:block, answer("unroutable")}])
      {host, _} = host(env, notify())
      spec = spec("lost-route", stub)
      trace([{AiText.Sink, :deliver, 4}])
      assert :ok = RunHost.start_run(host, :lost_route, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :lost_route, "start", start_input(), verified(spec))

      assert_receive {:stub_entered, blocked}, 5_000
      prune!(env, "unit/lost-route")

      log =
        capture_log(fn ->
          send(blocked, :release)
          assert_receive {:trace, _, :return_from, {AiText.Sink, :deliver, 4}, :ok}, 5_000
          _ = :sys.get_state(run(host, :lost_route).worker)
        end)

      assert log =~ "an outcome that cannot be routed (:history)"
      assert ai_inputs(env, spec) == []
      assert {:ok, %{slots: slots, outcome: nil}} = RunHost.status(host, :lost_route)
      assert [%{phase: :running}] = for({_, %{action_id: "bot:m:1"} = slot} <- slots, do: slot)
      assert %{phase: :live} = run(host, :lost_route)
    end

    test "a sink failure held during a wake's route verification is reported once the route is read; the worker goes on" do
      {host, env, spec} = woken_once("buffered", harness: true)
      inputs = ai_inputs(env, spec)
      hold_engine(state(host).names, "unit/buffered")
      trace([{AiText, :configure, 1}])
      {:ok, binding} = AiText.Binding.load(Elzoo.RunHost.TestBinding)

      key =
        Model.key([
          "tenant",
          binding.provider_account,
          binding.id,
          "generate",
          Ai.ref(spec.run_id, spec.attempt_id, "bot:m:1")
        ])

      log =
        capture_log(fn ->
          wake = Task.async(fn -> RunHost.wake(host, [:buffered]) end)

          assert_receive {:trace, _, :return_from, {AiText, :configure, 1}, {:ok, config}},
                         5_000

          assert_receive {:engine_held, engine}, 10_000
          # The worker waits in its first route read; the Run's own sink hands it a sink
          # failure for the routed call, and the read then fails for a moment.
          assert :ok = config.sink.(key, {:sink_failed, "attempt-1"})
          PostgresHarness.hook(env.stores[:unit_store], :inject, [:read, :unavailable])
          :sys.resume(engine)
          assert [buffered: :woken] = Task.await(wake)
          _ = :sys.get_state(run(host, :buffered).worker)
        end)

      assert log =~ "a sink failure"
      %{phase: :live, worker: worker} = run(host, :buffered)
      assert Process.alive?(worker)
      assert ai_inputs(env, spec) == inputs
    end

    test "flush refreshes a stale route for an outcome queued while pending instead of dropping it" do
      env = postgres(harness: true)

      stub =
        stub(fn
          "call a" -> {:block, answer("a")}
          "call b" -> {:block, answer("b")}
        end)

      {host, _} = host(env, notify())

      sequential =
        {Elzoo.RunHost.TestPattern, :sequential,
         %{phase: :new, first: nil, current: nil, pending: ["a", "b"]}}

      spec = spec("flush-stale", stub, pattern: sequential)
      trace([{AiText, :configure, 1}])
      {:ok, binding} = AiText.Binding.load(Elzoo.RunHost.TestBinding)

      key_b =
        Model.key([
          "tenant",
          binding.provider_account,
          binding.id,
          "generate",
          Ai.ref(spec.run_id, spec.attempt_id, "b")
        ])

      assert :ok = RunHost.start_run(host, :flush_stale, spec)
      assert_receive {:trace, _, :return_from, {AiText, :configure, 1}, {:ok, config}}, 5_000

      assert {:ok, :applied} =
               RunHost.input(host, :flush_stale, "start", start_input(), verified(spec))

      # Only call a is dispatched on start; call b does not exist in the transcript yet.
      assert_receive {:stub_entered, blocked_a}, 5_000
      refute_receive {:stub_entered, _}, 100
      worker = run(host, :flush_stale).worker

      # Force a transient route read failure when call a completes so a's outcome is held in
      # pending; queue call b's outcome behind it before the :route retry fires. When :route
      # succeeds, route(s) genuinely contains only call a; flushing call a commits call b, and
      # flushing call b must refresh the route via deliver/3 rather than dropping it as unrouted.
      PostgresHarness.hook(env.stores[:unit_store], :inject, [:read, :unavailable])
      send(blocked_a, :release)
      eventually(fn -> length(:sys.get_state(worker).pending) == 1 end)

      assert :ok = config.sink.(key_b, {:outcome, "att-b", {:unknown, :timeout}})

      assert_receive {:stub_entered, _blocked_b}, 5_000
      assert_receive {:terminal, :flush_stale, :completed}, 5_000
      assert length(ai_inputs(env, spec)) == 2
      assert [%{outcome: "completed"}] = settlements(transcript(host, :flush_stale, spec), "a")
      assert [%{outcome: "unknown"}] = settlements(transcript(host, :flush_stale, spec), "b")
    end
  end

  # A Run answered once and reaped, its every process gone (attributed without the
  # host): a wake of it passes the predecessor check with that demonstrated proof, whose
  # list holds the Run's processes found by spawn tracing and its Unit with the Unit's
  # Writer, taken from the directory's Registry while the Run was live.
  defp woken_once(name, opts \\ []) do
    env = postgres(Keyword.take(opts, [:harness]))
    stub = stub([answer("first")])
    {cell, proof} = proof_cell()
    {host, specs} = host(env, notify() ++ [fencing_proof: proof])
    ref = String.to_atom(name)
    spec = spec(name, stub)
    remember(specs, ref, spec)

    assert :ok = attribute(host, fn -> RunHost.start_run(host, ref, spec) end)
    assert [_unit, _writer | _] = unit = unit_pids(state(host).units, "unit/" <> name)
    worker = run(host, ref).worker
    assert {:ok, :applied} = RunHost.input(host, ref, "start", start_input(), verified(spec))
    assert_receive {:terminal, ^ref, :completed}, 5_000
    assert :ok = RunHost.reap(host, ref)
    prove(cell, spawned() ++ unit, worker)
    {host, env, spec}
  end

  defp with_idle_trace(host, spec, idle_ms, fun) do
    identity = "unit/" <> spec.unit
    %{units: units, directory: directory} = state(host)
    %{worker: worker, pids: %{engine: engine, keep_alive: keep_alive}} = run(host, :held_read)
    [{unit, _}] = Registry.lookup(units, identity)
    prior_unit = unit_pids(units, identity)
    session = :trace.session_create(:held_read, self(), [])

    try do
      :trace.function(session, {Elzoo.RunHost.Runner, :keep_alive, 4}, true, [:local])
      # Emit only the generation and token of an idle message that matches the
      # live, unbarriered entry. A stale timer must not corroborate a shutdown.
      live = %{phase: :live, generation: :"$1", token: :"$2", routes: []}

      idle =
        {[{:idle, identity, :"$1", :"$2"}, %{entries: %{identity => live}}], [],
         [{:message, {{:"$1", :"$2"}}}]}

      :trace.function(session, {DynamicUnits, :handle_info, 2}, [idle], [:local])

      :trace.function(
        session,
        {DynamicSupervisor, :terminate_child, 2},
        [{[:_, unit], [], []}],
        [:local]
      )

      :trace.process(session, directory, true, [:receive, :call, :arity, :monotonic_timestamp])
      :trace.process(session, unit, true, [:procs, :monotonic_timestamp])
      :trace.process(session, keep_alive, true, [:call, :monotonic_timestamp])

      fun.(%{
        session: session,
        from: System.monotonic_time(),
        identity: identity,
        idle_ms: idle_ms,
        directory: directory,
        unit: unit,
        keep_alive: keep_alive,
        units: units,
        worker: worker,
        engine: engine,
        prior_unit: prior_unit
      })
    after
      :trace.session_destroy(session)
    end
  end

  defp hold_transcript_read(host, spec, trace, start_events) do
    assert_receive {:stub_entered, blocked}, 5_000
    %{engine: engine, worker: worker, keep_alive: keep_alive} = trace

    # The delivery key is absent from the route read at start. The worker's
    # transcript read waits in the suspended engine while the touches continue.
    {held_unit, events} =
      try do
        :ok = :sys.suspend(engine, 5_000)
        send(blocked, :release)

        eventually(fn ->
          case Process.info(engine, :messages) do
            {:messages, messages} ->
              Enum.any?(messages, &match?({:"$gen_call", {^worker, _}, {:transcript, _, _}}, &1))

            nil ->
              flunk("the engine exited before holding the transcript read")
          end
        end)

        held_from = System.monotonic_time()
        deadline = System.monotonic_time(:millisecond) + 10_000
        held_events = held_for_touches(trace, {20, held_from}, deadline, 20, [])
        held_unit = Registry.lookup(trace.units, trace.identity)
        {held_unit, held_events ++ idle_trace_events(trace)}
      after
        if Process.alive?(engine), do: :sys.resume(engine, 5_000)
      end

    intervals =
      for {:trace_ts, ^keep_alive, :call, {_, :keep_alive, [_, _, _, interval]}, _} <- events,
          do: interval

    assert [_ | _] = intervals
    assert Enum.all?(intervals, &(&1 == div(trace.idle_ms, 4)))

    case held_unit do
      [{unit, _}] when unit == trace.unit ->
        assert_receive {:terminal, :held_read, :completed}, 5_000

        assert [%{outcome: "completed"}] =
                 settlements(transcript(host, :held_read, spec), "bot:m:1")

      _ ->
        assert_idle_evidence(trace, start_events ++ events, fn ->
          RunHost.transcript(host, :held_read, scope(spec), limits())
        end)

        assert_receive {:terminal, :held_read, :failed}, 5_000

        assert [%{outcome: "unknown", reason: "lost_outcome"}] =
                 settlements(transcript(host, :held_read, spec), "bot:m:1")
    end
  end

  defp assert_start_idle_loss(host, spec, trace, events, action, proof_cell) do
    assert_idle_evidence(trace, events, fn ->
      RunHost.transcript(host, :held_read, scope(spec), limits())
    end)

    {:group_leader, leader} = Process.info(trace.worker, :group_leader)

    prior =
      [leader | node_processes(leader)] ++
        trace.prior_unit ++ unit_pids(trace.units, trace.identity)

    prove(proof_cell, prior, trace.worker)
    assert :ok = RunHost.reap(host, :held_read)
    assert alive_pids(prior) == []
    assert [held_read: :woken] = RunHost.wake(host, [:held_read])

    terminal =
      receive do
        {:terminal, :held_read, outcome} -> outcome
      after
        5_000 -> :missing
      end

    result = RunHost.result(host, :held_read, scope(spec), limits())
    settled = settlements(transcript(host, :held_read, spec), action)

    assert terminal == :failed and match?({:failed, _}, result) and
             match?([%{outcome: "unknown", reason: "lost_outcome"}], settled),
           "start lost outcome missing after reopen: #{inspect({terminal, result, settled})}; trace: #{inspect(events)}"
  end

  defp assert_idle_evidence(trace, events, durable) do
    %{unit: unit, directory: directory, identity: identity} = trace

    handled =
      for {:trace_ts, ^directory, :call, {DynamicUnits, :handle_info, 2}, timer, at} <- events,
          do: {at, timer}

    stops =
      for {:trace_ts, ^directory, :call, {DynamicSupervisor, :terminate_child, 2}, at} <- events,
          do: at

    exits = for {:trace_ts, ^unit, :exit, :shutdown, at} <- events, do: at

    touches =
      for {:trace_ts, ^directory, :receive, message, at} <- events, touch?(message, trace), do: at

    limit = System.convert_time_unit(div(trace.idle_ms * 3, 4), :millisecond, :native)

    observed =
      with [exit_at] <- exits,
           [stop_at] <- stops,
           true <- stop_at <= exit_at,
           {handled_at, {generation, token}} <-
             handled |> Enum.filter(&(elem(&1, 0) <= stop_at)) |> Enum.max(fn -> nil end),
           [idle_at] <-
             for(
               {:trace_ts, ^directory, :receive, {:idle, ^identity, ^generation, ^token}, at}
               when at <= handled_at <- events,
               do: at
             ) do
        last_touch = touches |> Enum.filter(&(&1 <= idle_at)) |> Enum.max(fn -> trace.from end)
        idle_at - last_touch > limit
      end

    assert observed == true,
           "missing idle evidence for the Unit exit: #{inspect(events)}; durable: #{inspect(durable.())}"
  end

  defp idle_trace_events(trace) do
    delivered = :trace.delivered(trace.session, :all)
    assert_receive {:trace_delivered, :all, ^delivered}, 5_000
    drain_trace_ts()
  end

  defp held_for_touches(_, _, _, 0, acc), do: Enum.reverse(acc)

  defp held_for_touches(trace, {goal, from} = count, deadline, remaining, acc) do
    %{directory: directory} = trace

    receive do
      {:trace_ts, ^directory, :receive, message, at} = event ->
        remaining = if at >= from and touch?(message, trace), do: remaining - 1, else: remaining
        held_for_touches(trace, count, deadline, remaining, [event | acc])

      event when elem(event, 0) == :trace_ts ->
        held_for_touches(trace, count, deadline, remaining, [event | acc])
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        flunk("observed #{goal - remaining} of #{goal} keep-alive touches before the deadline")
    end
  end

  defp touch?({:"$gen_call", {keep_alive, _}, {:start, identity}}, trace),
    do: keep_alive == trace.keep_alive and identity == trace.identity

  defp touch?(_, _), do: false

  defp drain_trace_ts do
    receive do
      event when elem(event, 0) == :trace_ts -> [event | drain_trace_ts()]
    after
      0 -> []
    end
  end

  @doc false
  def held_start_step(state, %{"kind" => "start"} = input) do
    {:Transition, next, {:some, %{"actions" => [call]} = request}} = TestAgent.step(state, input)
    {:Transition, next, {:some, %{request | "actions" => [call, %{call | "id" => "b"}]}}}
  end

  def held_start_step(state, input), do: TestAgent.step(state, input)

  defp held_pause_outcome do
    env = postgres()
    clock = pause_probe_clock()
    {host, _} = host(env, notify() ++ [clock: clock.clock])
    stub = stub([{:block, answer("sampled at submission")}])
    spec = spec("pause-at-submit", stub, budget_rule: :pause, context: clock.context)
    assert :ok = RunHost.start_run(host, :probe, spec)

    assert {:ok, :applied} =
             RunHost.input(
               host,
               :probe,
               "start",
               start_input(),
               verified(spec, %{pause_deadline: clock.now + 20_000})
             )

    assert_receive {:stub_entered, provider}, 5_000
    %{worker: worker, pids: %{engine: engine}} = run(host, :probe)
    Agent.update(clock.probe, &%{&1 | worker: worker})
    {host, env, spec, clock, worker, engine, provider}
  end

  defp outcome_samples_after_readiness(scenario, invalid? \\ false) do
    {host, env, spec, clock, worker, engine, provider} = held_pause_outcome()
    :sys.replace_state(worker, &%{&1 | refreshing: true})
    {probe, mode} = pause_outcome_probe(worker, engine, clock, scenario)
    if invalid? and scenario == :first, do: trace([{AiText.Sink, :deliver, 4}])

    control = fn ->
      RunHost.control(
        host,
        :probe,
        "pause",
        %{kind: :pause, pause_deadline: clock.now + 20_000},
        verified(spec)
      )
    end

    case scenario do
      :resample ->
        send(provider, :release)
        assert_receive {:outcome_input_held, ^probe, id, first}, 5_000
        assert first.pause_deadline == clock.now + 100
        Agent.update(clock.probe, &%{&1 | now: clock.now + 200})
        send(probe, :forward_held_input)
        assert_receive {:outcome_refused, ^probe, {:error, :pause_deadline_required}}
        assert ai_inputs(env, spec) == []

        control_call = Task.async(control)

        eventually(fn ->
          {:messages, messages} = Process.info(worker, :messages)
          Enum.any?(messages, &match?({:"$gen_call", _, {:control, "pause", _, _}}, &1))
        end)

        send(probe, :release_refusal)
        assert {:ok, :applied} = Task.await(control_call)
        assert_receive {:outcome_read_failed, ^probe}
        assert %{confirmed: false} = :sys.get_state(worker)
        Agent.update(mode, &%{&1 | read: :hold})
        send(worker, {:retry, id})

      :first ->
        assert {:ok, :applied} = control.()
        assert_receive {:outcome_read_failed, ^probe}
        assert %{confirmed: false} = :sys.get_state(worker)
        Agent.update(mode, &%{&1 | read: :hold})
        send(provider, :release)

      :failed_readiness ->
        assert {:ok, :applied} = control.()
        assert_receive {:outcome_read_failed, ^probe}
        send(provider, :release)
        assert_receive {:outcome_read_failed, ^probe}
        assert %{confirmed: false, inputs: inputs} = :sys.get_state(worker)
        assert [{id, %{context: nil}}] = Map.to_list(inputs)
        assert Agent.get(clock.probe, & &1.samples) == []
        assert ai_inputs(env, spec) == []
        refute_received {:outcome_submitted, ^probe, _, _, _}

        Agent.update(mode, &%{&1 | read: :hold})
        send(worker, {:retry, id})
    end

    assert_receive {:outcome_read_held, ^probe}, 5_000
    prior_samples = if scenario == :resample, do: [clock.now + 100], else: []
    assert Agent.get(clock.probe, & &1.samples) == prior_samples
    refute_received {:outcome_submitted, ^probe, _, _, _}

    later = clock.now + 500
    Agent.update(clock.probe, &%{&1 | now: later})

    if invalid? do
      assert_invalid_outcome(host, env, spec, clock, worker, probe, scenario, later)
    else
      send(probe, :release_outcome_read)
    end

    assert_receive {:outcome_submitted, ^probe, id, context, {:ok, :applied}}, 5_000

    unless invalid?,
      do: assert(Agent.get(clock.probe, & &1.samples) == prior_samples ++ [later + 100])

    assert context.pause_deadline == later + 100
    assert_submission_follows_sample(clock, later + 100, id)
    assert context.attempt_id == spec.attempt_id
    assert id == Ai.input_id(spec.run_id, spec.attempt_id, context.occurrence)
    assert [{^id, %{context: %{pause_deadline: deadline}}}] = ai_inputs(env, spec)
    assert deadline == later + 100
  end

  defp assert_invalid_outcome(host, env, spec, clock, worker, probe, scenario, sampled_at) do
    action_id = "bot:m:1"

    id =
      Ai.input_id(
        spec.run_id,
        spec.attempt_id,
        occurrence(transcript(host, :probe, spec), action_id)
      )

    subject = if scenario == :first, do: action_id, else: id
    Agent.update(clock.probe, &%{&1 | window: 0})

    {state, log} =
      with_log(fn ->
        after_held_engine_call(worker, fn -> send(probe, :release_outcome_read) end, & &1)
      end)

    assert log =~ "no future pause deadline for an input"
    assert log =~ inspect(subject)
    assert List.last(Agent.get(clock.probe, & &1.samples)) == sampled_at
    refute_received {:outcome_submitted, ^probe, _, _, _}
    assert ai_inputs(env, spec) == []

    case scenario do
      :first ->
        refute Map.has_key?(state.inputs, id)
        refute Map.has_key?(state.retries, id)

        assert_receive {:trace, _, :call, {AiText.Sink, :deliver, [sink, key, attempt, outcome]}},
                       5_000

        Agent.update(clock.probe, &%{&1 | window: 100})
        assert :ok = AiText.Sink.deliver(sink, key, attempt, outcome)

      :resample ->
        assert %{resample: true} = state.inputs[id]
        assert state.retries[id] >= 2
        Agent.update(clock.probe, &%{&1 | window: 100})
    end
  end

  defp pause_outcome_probe(worker, engine, clock, scenario) do
    parent = self()
    {:ok, mode} = Agent.start_link(fn -> %{read: :pass, hold_input: scenario == :resample} end)

    probe =
      submission_probe(worker, engine, clock, fn
        {:control, "pause", _, _}, forward ->
          reply = forward.()
          Agent.update(mode, &%{&1 | read: :fail})
          reply

        :deadlines, forward ->
          if Agent.get(mode, &(&1.read == :fail)) do
            send(parent, {:outcome_read_failed, self()})
            {:error, :unavailable}
          else
            forward.()
          end

        :status, forward ->
          case Agent.get_and_update(mode, fn state ->
                 {state.read, if(state.read == :hold, do: %{state | read: :pass}, else: state)}
               end) do
            :hold ->
              send(parent, {:outcome_read_held, self()})

              receive do
                :release_outcome_read -> forward.()
              after
                8_000 -> raise "outcome readiness barrier was not released"
              end

            _ ->
              forward.()
          end

        {:input, "ai:" <> _ = id, _, context}, forward ->
          if Agent.get_and_update(mode, &{&1.hold_input, %{&1 | hold_input: false}}) do
            send(parent, {:outcome_input_held, self(), id, context})

            receive do
              :forward_held_input -> :ok
            after
              8_000 -> raise "outcome submission barrier was not released"
            end

            result = forward.()
            send(parent, {:outcome_refused, self(), result})

            receive do
              :release_refusal -> result
            after
              8_000 -> raise "outcome refusal barrier was not released"
            end
          else
            result = forward.()
            send(parent, {:outcome_submitted, self(), id, context, result})
            result
          end

        _, forward ->
          forward.()
      end)

    {probe, mode}
  end

  defp hold_second_intent(env, spec, stub) do
    {:ok, binding} = AiText.Binding.load(descriptor(stub).ai_text[:binding])

    stream =
      Model.key([
        spec.tenant,
        binding.provider_account,
        binding.id,
        "generate",
        Ai.ref(spec.run_id, spec.attempt_id, "b")
      ])
      |> Model.stream()

    test = self()
    barrier = make_ref()
    once = :atomics.new(1, [])
    {module, opts} = env.stores[:intent_store]

    dispatch = fn op, request, run ->
      if op == :append and request.stream == stream and request.expected == 0 and
           :atomics.compare_exchange(once, 1, 0, 1) == :ok do
        send(test, {barrier, self()})

        receive do
          {^barrier, :release} -> :ok
        after
          8_000 -> raise "second intent barrier timed out"
        end
      end

      run.()
    end

    stores =
      Keyword.put(env.stores, :intent_store, {module, Map.put(opts, :test_dispatch, dispatch)})

    {%{env | stores: stores}, barrier}
  end

  # One model call `name` whose provider answers a tool proposal with `depth` nested
  # objects as its arguments (with the stub's default usage, 2,598 tokens): the Run
  # once its call has settled.
  defp deep_call(name, depth) do
    env = postgres()
    body = AiText.AnthropicStub.message([AiText.AnthropicStub.tool_use(nested(depth))], "tool_use")
    stub = stub([AiText.AnthropicStub.ok(body)])
    {host, _} = host(env, notify())
    ref = String.to_atom(name)
    spec = spec(name, stub, pattern: tool_call(name))

    assert :ok = RunHost.start_run(host, ref, spec)
    assert {:ok, :applied} = RunHost.input(host, ref, "start", start_input(), verified(spec))
    eventually(fn -> settlements(transcript(host, ref, spec), name) != [] end)
    {host, env, spec, stub}
  end

  # `depth` objects, each the only member of the one around it.
  defp nested(depth),
    do: Enum.reduce(2..depth//1, %{"leaf" => true}, fn _, inner -> %{"next" => inner} end)

  describe "translation" do
    @usage %{
      counters: [
        %{unit: :input_uncached_tokens, amount: 5},
        %{unit: :output_tokens, amount: 2},
        %{unit: :cache_read_tokens, amount: :unknown}
      ],
      cache_writes: [],
      convention: %{input_includes_cached: false},
      source: :provider_reported
    }

    test "every outcome of ai-text has one input form, and only a reported usage gives an actual" do
      body = %{
        content: "text",
        finish: :tool_calls,
        tool_proposals: [%{id: "t1", name: "lookup", arguments: %{"q" => 1}, malformed: nil}],
        structured: nil,
        usage: @usage,
        provenance: %{}
      }

      view = %{
        "content" => "text",
        "finish" => "tool_calls",
        "tool_proposals" => [
          %{"id" => "t1", "name" => "lookup", "arguments" => %{"q" => 1}, "malformed" => nil}
        ]
      }

      assert {:input, "completed", "dispatched", 7, ^view} =
               Ai.translate({:completed, body}, &tokens/1)

      assert {:input, "completed", "dispatched", nil, _} =
               Ai.translate({:completed, %{body | usage: %{@usage | source: :unknown}}}, &tokens/1)

      assert {:input, "completed", "dispatched", nil, _} =
               Ai.translate({:completed, body}, fn _ -> raise "conversion" end)

      assert {:input, "completed", _, _,
              %{"finish" => %{"other" => "pause_turn"}, "tool_proposals" => [p]}} =
               Ai.translate(
                 {:completed,
                  %{
                    body
                    | finish: {:other, "pause_turn"},
                      tool_proposals: [
                        %{id: nil, name: "x", arguments: nil, malformed: :invalid_json}
                      ]
                  }},
                 &tokens/1
               )

      assert p == %{"id" => nil, "name" => "x", "arguments" => nil, "malformed" => "invalid_json"}

      for reason <- [:credentials_unavailable, :input_unavailable] do
        assert {:input, "refused", "not_dispatched", 0,
                %{"reason" => _, "retry_after" => nil, "candidate" => nil}} =
                 Ai.translate({:refused, reason, %{retry_after: nil}}, &tokens/1)
      end

      for reason <- [:throttled, :overloaded, :authentication_failed, :invalid_request, :not_found] do
        assert {:input, "refused", "dispatched", nil, %{"reason" => r, "retry_after" => 30}} =
                 Ai.translate({:refused, reason, %{retry_after: 30}}, &tokens/1)

        assert r == Atom.to_string(reason)
      end

      for reason <- [:timeout, :transport, :provider_error] do
        assert {:input, "unknown", "unknown", nil, %{"reason" => r}} =
                 Ai.translate({:unknown, reason}, &tokens/1)

        assert r == Atom.to_string(reason)
      end

      assert {:input, "unknown", "dispatched", nil, %{"reason" => "malformed_response"}} =
               Ai.translate({:unknown, :malformed_response}, &tokens/1)

      assert :none = Ai.translate({:sink_failed, "attempt"}, &tokens/1)
    end
  end

  # The traced arguments of the delivery of the call whose request text is "call <id>".
  defp delivery!(id) do
    receive do
      {:trace, _, :call, {AiText.Sink, :deliver, [_, _, _, {:completed, %{content: ^id}}] = args}} ->
        args
    after
      5_000 -> flunk("no delivery of #{id}")
    end
  end

  defp messages do
    {:messages, messages} = Process.info(self(), :messages)
    messages
  end

  # The engine input ID of the outcome of the call whose intent key is `key`.
  defp input_of(host, ref, spec, key) do
    {:ok, b} = AiText.Binding.load(Elzoo.RunHost.TestBinding)

    hd(
      for %{type: :action, kind: "model_call"} = e <- transcript(host, ref, spec),
          Model.key([
            "tenant",
            b.provider_account,
            b.id,
            "generate",
            Ai.ref(spec.run_id, e.attempt_id, e.action_id)
          ]) == key,
          do: Ai.input_id(spec.run_id, e.attempt_id, e.occurrence)
    )
  end
end
