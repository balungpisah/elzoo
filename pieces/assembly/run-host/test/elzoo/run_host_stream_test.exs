# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_host_test_helper.exs", __DIR__)

defmodule Elzoo.RunHostStreamTest.StreamProvider do
  @moduledoc false
  @behaviour Elzoo.AiText.Provider

  @impl true
  def capabilities do
    %{
      piece: "integration/ai-text-stream-test",
      provider: "stream-cloud",
      wire_surface: "stream-v1",
      features: [:tools],
      reasoning: [],
      cache_ttls: [],
      convention: %{input_includes_cached: false},
      options: %{}
    }
  end

  @impl true
  def translate(request, provider_config) do
    {:ok, %{request: request, config: provider_config}}
  end

  @impl true
  def call(%{request: request, config: config}, call_opts) do
    config.handler.(request, config, call_opts)
  end

  @impl true
  def decode({:ok_body, content, tool_calls, usage}, request) do
    {:ok,
     %{
       content: content,
       tool_calls: tool_calls,
       structured: nil,
       finish: if(tool_calls == [], do: :stop, else: :tool_calls),
       usage: usage,
       response_id: "stream-resp-1",
       request_id: "stream-req-1",
       provider_model: request.model
     }}
  end

  def decode({:failure, tag}, _request), do: {:failure, tag}

  @impl true
  def classify_failure({:failure, tag}), do: tag
  def classify_failure({:transport, :timeout}), do: :timeout
  def classify_failure({:transport, _}), do: :transport
  def classify_failure(_), do: :provider_error
end

defmodule Elzoo.RunHostStreamTest.StreamBinding do
  use Elzoo.AiText.Binding,
    id: "run-host-stream",
    provider_account: "stream:test-workspace",
    recovery_grace_ms: 60_000
end

defmodule Elzoo.RunHostStreamTest do
  use ExUnit.Case, async: false
  import Elzoo.RunHost.TestHelper
  alias Elzoo.{Lease, RunHost}
  alias Elzoo.RunHostStreamTest.{StreamBinding, StreamProvider}

  @usage %{
    source: :provider_reported,
    counters: [
      %{unit: :input_uncached_tokens, amount: 10},
      %{unit: :output_tokens, amount: 5}
    ],
    cache_writes: [],
    convention: %{input_includes_cached: false}
  }

  setup_all do
    repo = database()
    on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  describe "descriptor_validation" do
    test "omitted or nil :on_stream leaves provider_config unchanged and starts no forwarder; invalid :on_stream or provider_config is refused :invalid_spec" do
      env = memory()
      {host, _} = host(env)
      base = spec("stream-val", stub([]))

      # Omitted :on_stream starts no stream_forwarder.
      assert :ok = RunHost.start_run(host, :omitted, base)
      assert forwarder_pid(host, :omitted) == nil
      assert :ok = RunHost.reap(host, :omitted)

      # Explicit nil :on_stream starts no stream_forwarder.
      nil_ai = Map.update!(base.ai, "elzoo/ai-text-request", &Map.put(&1, :on_stream, nil))
      assert :ok = RunHost.start_run(host, :nil_stream, %{base | unit: "nil-s", ai: nil_ai})
      assert forwarder_pid(host, :nil_stream) == nil
      assert :ok = RunHost.reap(host, :nil_stream)

      # Invalid :on_stream values fail with :invalid_spec.
      for {bad, idx} <-
            Enum.with_index([
              fn _ -> :ok end,
              fn _, _, _ -> :ok end,
              :not_a_fun,
              "stream",
              123
            ]) do
        bad_ai = Map.update!(base.ai, "elzoo/ai-text-request", &Map.put(&1, :on_stream, bad))

        assert {:error, :invalid_spec} =
                 RunHost.start_run(host, {:bad_stream, idx}, %{
                   base
                   | unit: "bad-s-#{idx}",
                     ai: bad_ai
                 })
      end

      # Invalid provider_config (neither map, nil, nor 1-arity builder) or raising builder fails :invalid_spec.
      for {bad_pc, idx} <-
            Enum.with_index([
              :bad_pc,
              123,
              fn _emit -> raise "builder boom" end
            ]) do
        bad_desc =
          stream_descriptor(fn _, _, _ -> {:ok, {:ok_body, "x", [], @usage}} end,
            on_stream: fn _, _ -> :ok end,
            provider_config: bad_pc
          )

        assert {:error, :invalid_spec} =
                 RunHost.start_run(host, {:bad_pc, idx}, %{
                   base
                   | unit: "bad-pc-#{idx}",
                     ai: %{"elzoo/ai-text-request" => bad_desc}
                 })
      end
    end
  end

  describe "incremental_streaming" do
    test "map provider_config streams (meta, frame) incrementally while provider call is in flight and settles completed" do
      env = memory()
      test = self()
      {host, _} = host(env, notify())

      handler = fn _request, config, _call_opts ->
        emit = config.on_stream
        :ok = emit.({:delta, "Hel"})
        send(test, {:provider_paused, self()})
        receive do: (:continue -> :ok)
        :ok = emit.({:delta, "lo "})
        :ok = emit.({:delta, "world"})
        {:ok, {:ok_body, "Hello world", [], @usage}}
      end

      on_stream = fn meta, frame ->
        send(test, {:stream_event, meta, frame})
      end

      spec =
        stream_spec("stream-map", handler,
          on_stream: on_stream,
          provider_config: %{handler: handler}
        )

      assert :ok = RunHost.start_run(host, :stream_map, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_map, "start", start_input(), verified(spec))

      # Frame 1 arrives incrementally BEFORE the provider call finishes.
      assert_receive {:provider_paused, provider_pid}, 5_000
      assert_receive {:stream_event, meta1, {:delta, "Hel"}}, 5_000

      assert meta1 == %{
               run_ref: :stream_map,
               run_id: spec.run_id,
               schema_id: "elzoo/ai-text-request",
               binding_id: "stream-model"
             }

      send(provider_pid, :continue)
      assert_receive {:stream_event, ^meta1, {:delta, "lo "}}, 5_000
      assert_receive {:stream_event, ^meta1, {:delta, "world"}}, 5_000
      assert_receive {:terminal, :stream_map, :completed}, 5_000

      assert {:ok, %{payload: %{"content" => "Hello world"}}} =
               RunHost.result(host, :stream_map, scope(spec), limits())

      assert :ok = RunHost.reap(host, :stream_map)
    end

    test "1-arity builder provider_config receives emitter, streams incrementally, and settles completed" do
      env = memory()
      test = self()
      {host, _} = host(env, notify())

      handler = fn _request, config, _call_opts ->
        :ok = config.custom_emit.({:chunk, 1})
        send(test, {:builder_paused, self()})
        receive do: (:continue -> :ok)
        :ok = config.custom_emit.({:chunk, 2})
        {:ok, {:ok_body, "built stream", [], @usage}}
      end

      on_stream = fn meta, frame ->
        send(test, {:builder_event, meta, frame})
      end

      spec =
        stream_spec("stream-builder", handler,
          on_stream: on_stream,
          provider_config: fn emit -> %{handler: handler, custom_emit: emit} end
        )

      assert :ok = RunHost.start_run(host, :stream_builder, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_builder, "start", start_input(), verified(spec))

      assert_receive {:builder_paused, provider_pid}, 5_000
      assert_receive {:builder_event, meta, {:chunk, 1}}, 5_000
      assert meta.run_ref == :stream_builder
      assert meta.run_id == spec.run_id

      send(provider_pid, :continue)
      assert_receive {:builder_event, ^meta, {:chunk, 2}}, 5_000
      assert_receive {:terminal, :stream_builder, :completed}, 5_000

      assert {:ok, %{payload: %{"content" => "built stream"}}} =
               RunHost.result(host, :stream_builder, scope(spec), limits())

      assert :ok = RunHost.reap(host, :stream_builder)
    end
  end

  describe "sink_isolation" do
    test "blocking :on_stream does not block provider call or Run completion, and is killed on reap/2" do
      env = memory()
      test = self()
      {host, _} = host(env, notify())

      handler = fn _request, config, _call_opts ->
        :ok = config.on_stream.({:delta, "first"})
        :ok = config.on_stream.({:delta, "second"})
        {:ok, {:ok_body, "fast completion", [], @usage}}
      end

      on_stream = fn _meta, frame ->
        send(test, {:blocked_in_stream, self(), frame})
        receive do: (:never -> :ok)
      end

      spec =
        stream_spec("stream-block", handler,
          on_stream: on_stream,
          provider_config: %{handler: handler}
        )

      assert :ok = RunHost.start_run(host, :stream_block, spec)
      forwarder = forwarder_pid(host, :stream_block)
      assert Process.alive?(forwarder)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_block, "start", start_input(), verified(spec))

      assert_receive {:blocked_in_stream, ^forwarder, {:delta, "first"}}, 5_000
      # Run completes even though the stream forwarder is permanently blocked on frame 1.
      assert_receive {:terminal, :stream_block, :completed}, 5_000

      assert {:ok, %{payload: %{"content" => "fast completion"}}} =
               RunHost.result(host, :stream_block, scope(spec), limits())

      assert Process.alive?(forwarder)
      assert :ok = RunHost.reap(host, :stream_block)
      refute Process.alive?(forwarder)
    end

    test "raising :on_stream does not crash forwarder, provider, EffectIntent, or Run worker" do
      env = memory()
      test = self()
      {host, _} = host(env, notify())

      handler = fn _request, config, _call_opts ->
        :ok = config.on_stream.(:boom)
        :ok = config.on_stream.(:after_boom)
        {:ok, {:ok_body, "survived raise", [], @usage}}
      end

      on_stream = fn _meta, frame ->
        if frame == :boom, do: raise("sink exploded")
        send(test, {:survived_frame, frame})
      end

      spec =
        stream_spec("stream-raise", handler,
          on_stream: on_stream,
          provider_config: %{handler: handler}
        )

      assert :ok = RunHost.start_run(host, :stream_raise, spec)
      forwarder = forwarder_pid(host, :stream_raise)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_raise, "start", start_input(), verified(spec))

      assert_receive {:survived_frame, :after_boom}, 5_000
      assert_receive {:terminal, :stream_raise, :completed}, 5_000
      assert Process.alive?(forwarder)

      assert {:ok, %{payload: %{"content" => "survived raise"}}} =
               RunHost.result(host, :stream_raise, scope(spec), limits())

      assert :ok = RunHost.reap(host, :stream_raise)
      refute Process.alive?(forwarder)
    end

    test "linked crash and Process.exit(self(), :kill) inside :on_stream do not bring down the Run" do
      env = memory()
      test = self()
      {host, _} = host(env, notify())

      # Case 1: linked Task.async crash inside :on_stream.
      handler1 = fn _request, config, _call_opts ->
        :ok = config.on_stream.(:linked_crash)
        :ok = config.on_stream.(:after_linked_crash)
        {:ok, {:ok_body, "survived linked crash", [], @usage}}
      end

      on_stream1 = fn _meta, frame ->
        if frame == :linked_crash do
          Task.async(fn -> raise "linked helper exploded" end) |> Task.await()
        end

        send(test, {:after_linked, frame})
      end

      spec1 =
        stream_spec("stream-linked", handler1,
          on_stream: on_stream1,
          provider_config: %{handler: handler1}
        )

      assert :ok = RunHost.start_run(host, :stream_linked, spec1)
      forwarder1 = forwarder_pid(host, :stream_linked)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_linked, "start", start_input(), verified(spec1))

      assert_receive {:after_linked, :after_linked_crash}, 5_000
      assert_receive {:terminal, :stream_linked, :completed}, 5_000
      assert Process.alive?(forwarder1)

      assert {:ok, %{payload: %{"content" => "survived linked crash"}}} =
               RunHost.result(host, :stream_linked, scope(spec1), limits())

      assert :ok = RunHost.reap(host, :stream_linked)
      refute Process.alive?(forwarder1)

      # Case 2: Process.exit(self(), :kill) inside :on_stream kills only the forwarder; Run completes and respawns forwarder.
      handler2 = fn _request, config, _call_opts ->
        :ok = config.on_stream.(:kill_self)
        {:ok, {:ok_body, "survived self kill", [], @usage}}
      end

      on_stream2 = fn _meta, :kill_self ->
        send(test, {:killing_forwarder, self()})
        Process.exit(self(), :kill)
      end

      spec2 =
        stream_spec("stream-kill", handler2,
          on_stream: on_stream2,
          provider_config: %{handler: handler2}
        )

      assert :ok = RunHost.start_run(host, :stream_kill, spec2)
      forwarder2 = forwarder_pid(host, :stream_kill)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_kill, "start", start_input(), verified(spec2))

      assert_receive {:killing_forwarder, ^forwarder2}, 5_000
      assert_receive {:terminal, :stream_kill, :completed}, 5_000

      assert {:ok, %{payload: %{"content" => "survived self kill"}}} =
               RunHost.result(host, :stream_kill, scope(spec2), limits())

      assert :ok = RunHost.reap(host, :stream_kill)
      refute Process.alive?(forwarder2)
    end
  end

  describe "teardown_cleanup" do
    test "stream forwarder is unconditionally stopped on reap/3 and on lease loss" do
      env = memory()
      test = self()
      {host, _} = host(env, notify() ++ [lease_ttl_ms: 1_000])

      blocking_handler = fn _request, config, _call_opts ->
        :ok = config.on_stream.(:hold)
        {:ok, {:ok_body, "done", [], @usage}}
      end

      blocking_sink = fn _meta, _frame ->
        send(test, {:forwarder_blocked, self()})
        receive do: (:never -> :ok)
      end

      # reap/3 teardown:
      spec1 =
        stream_spec("stream-reap3", blocking_handler,
          on_stream: blocking_sink,
          provider_config: %{handler: blocking_handler}
        )

      assert :ok = RunHost.start_run(host, :stream_reap3, spec1)
      assert {:ok, _status, inc} = RunHost.status(host, :stream_reap3, :with_incarnation)
      forwarder1 = forwarder_pid(host, :stream_reap3)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_reap3, "start", start_input(), verified(spec1))

      assert_receive {:forwarder_blocked, ^forwarder1}, 5_000
      assert :ok = RunHost.reap(host, :stream_reap3, inc)
      refute Process.alive?(forwarder1)

      # Lease-loss teardown:
      spec2 =
        stream_spec("stream-lost", blocking_handler,
          on_stream: blocking_sink,
          provider_config: %{handler: blocking_handler}
        )

      assert :ok = RunHost.start_run(host, :stream_lost, spec2)
      forwarder2 = forwarder_pid(host, :stream_lost)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_lost, "start", start_input(), verified(spec2))

      assert_receive {:forwarder_blocked, ^forwarder2}, 5_000

      {:held, _} =
        Lease.seize(env.lease, "run/" <> spec2.unit, "other-node", 60_000, :operator_takeover)

      assert_receive {:lost, :stream_lost, _}, 5_000
      eventually(fn -> not Process.alive?(forwarder2) and run(host, :stream_lost) == nil end)
    end

    test "incremental streaming and forwarder cleanup on disposable PostgreSQL" do
      env = postgres()
      test = self()
      {host, _} = host(env, notify())

      handler = fn _request, config, _call_opts ->
        :ok = config.on_stream.({:delta, "pg-1"})
        :ok = config.on_stream.({:delta, "pg-2"})
        {:ok, {:ok_body, "pg streamed", [], @usage}}
      end

      spec =
        stream_spec("stream-pg", handler,
          on_stream: fn meta, frame -> send(test, {:pg_stream, meta, frame}) end,
          provider_config: %{handler: handler}
        )

      assert :ok = RunHost.start_run(host, :stream_pg, spec)
      forwarder = forwarder_pid(host, :stream_pg)
      assert Process.alive?(forwarder)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_pg, "start", start_input(), verified(spec))

      assert_receive {:pg_stream, %{run_ref: :stream_pg}, {:delta, "pg-1"}}, 5_000
      assert_receive {:pg_stream, %{run_ref: :stream_pg}, {:delta, "pg-2"}}, 5_000
      assert_receive {:terminal, :stream_pg, :completed}, 10_000

      assert {:ok, %{payload: %{"content" => "pg streamed"}}} =
               RunHost.result(host, :stream_pg, scope(spec), limits())

      assert :ok = RunHost.reap(host, :stream_pg)
      refute Process.alive?(forwarder)
    end
  end

  describe "oversized_after_streaming" do
    test "completion over 65,536 bytes is still settled refused too_large (dispatched, no actual) after streaming frames" do
      env = memory()
      test = self()
      {host, _} = host(env, notify())
      oversized = String.duplicate("x", 70_000)

      handler = fn _request, config, _call_opts ->
        :ok = config.on_stream.({:delta, "streamed-before-too-large"})
        {:ok, {:ok_body, oversized, [], @usage}}
      end

      spec =
        stream_spec("stream-big", handler,
          on_stream: fn _meta, frame -> send(test, {:big_frame, frame}) end,
          provider_config: %{handler: handler}
        )

      assert :ok = RunHost.start_run(host, :stream_big, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_big, "start", start_input(), verified(spec))

      assert_receive {:big_frame, {:delta, "streamed-before-too-large"}}, 5_000
      assert_receive {:terminal, :stream_big, :failed}, 10_000

      entries = transcript(host, :stream_big, spec)
      assert [%{outcome: "refused", actual: :unknown}] = settlements(entries, "bot:m:1")

      assert [
               {_,
                %{
                  correlation: %{dispatch: "dispatched"},
                  input: %{"outcome" => "refused", "payload" => %{"reason" => "too_large"}}
                }}
             ] = ai_inputs(env, spec)

      assert :ok = RunHost.reap(host, :stream_big)
    end

    test "completion over 32 JSON nesting levels is still settled refused too_large after streaming frames" do
      env = memory()
      test = self()
      {host, _} = host(env, notify())
      deep_args = Enum.reduce(2..33, %{"leaf" => true}, fn _, inner -> %{"next" => inner} end)

      tool_call = %{
        id: "tc-1",
        name: "lookup",
        arguments_json: Jason.encode!(deep_args)
      }

      handler = fn _request, config, _call_opts ->
        :ok = config.on_stream.({:delta, "streamed-before-too-deep"})
        {:ok, {:ok_body, "", [tool_call], @usage}}
      end

      spec =
        stream_spec("stream-deep", handler,
          on_stream: fn _meta, frame -> send(test, {:deep_frame, frame}) end,
          provider_config: %{handler: handler}
        )

      spec = %{spec | pattern: tool_call("m1")}

      assert :ok = RunHost.start_run(host, :stream_deep, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :stream_deep, "start", start_input(), verified(spec))

      assert_receive {:deep_frame, {:delta, "streamed-before-too-deep"}}, 5_000
      eventually(fn -> settlements(transcript(host, :stream_deep, spec), "m1") != [] end)

      assert [%{outcome: "refused", actual: :unknown}] =
               settlements(transcript(host, :stream_deep, spec), "m1")

      assert [
               {_,
                %{
                  correlation: %{dispatch: "dispatched"},
                  input: %{"outcome" => "refused", "payload" => %{"reason" => "too_large"}}
                }}
             ] = ai_inputs(env, spec)

      assert :ok = RunHost.reap(host, :stream_deep)
    end
  end

  defp forwarder_pid(host, ref) do
    case :sys.get_state(run(host, ref).worker).stream_forwarder do
      {pid, _ref} -> pid
      nil -> nil
    end
  end

  defp stream_descriptor(handler, opts) do
    %{
      id: "stream-model",
      version: 1,
      effect_class: "model",
      proposal: proposal("tenant"),
      estimate: 1_000,
      call_ms: 600_000,
      usage: &tokens/1,
      on_stream: Keyword.fetch!(opts, :on_stream),
      ai_text: [
        binding: StreamBinding,
        provider: StreamProvider,
        provider_config: Keyword.get(opts, :provider_config, %{handler: handler}),
        credentials: fn -> {:ok, "stream-test-cred"} end,
        models: ["claude-sonnet-4-5"],
        max_output_tokens: 4_096,
        receive_timeout_ms: 5_000
      ]
    }
  end

  defp stream_spec(name, handler, opts) do
    base = spec(name, stub([]))
    %{base | ai: %{"elzoo/ai-text-request" => stream_descriptor(handler, opts)}}
  end
end
