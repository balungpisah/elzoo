# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_host_test_helper.exs", __DIR__)

defmodule Elzoo.RunHostProfileTest.AltProvider do
  @moduledoc false
  @behaviour Elzoo.AiText.Provider

  @impl true
  def capabilities do
    %{
      piece: "integration/ai-text-alt-test",
      provider: "alt-cloud",
      wire_surface: "alt-v1",
      features: [:tools],
      reasoning: [],
      cache_ttls: [],
      convention: %{input_includes_cached: false},
      options: %{}
    }
  end

  @impl true
  def translate(request, provider_config) do
    {:ok, %{request: request, handler: provider_config.handler}}
  end

  @impl true
  def call(%{request: request, handler: handler}, call_opts) do
    handler.(request, call_opts)
  end

  @impl true
  def decode({:ok_body, content, usage}, request) do
    {:ok,
     %{
       content: content,
       tool_calls: [],
       structured: nil,
       finish: :stop,
       usage: usage,
       response_id: "alt-resp-1",
       request_id: "alt-req-1",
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

defmodule Elzoo.RunHostProfileTest.AltBinding do
  use Elzoo.AiText.Binding,
    id: "run-host-alt",
    provider_account: "alt:test-workspace",
    recovery_grace_ms: 60_000
end

defmodule Elzoo.RunHostProfileTest.ToolAdapter do
  @moduledoc false
  def failure_tags, do: [:timeout]
  def schema, do: "tool-v1"
  def validate(_, _), do: :ok
  def authenticate(_, _), do: :ok
  def validate_result(_, _), do: :ok
  def poll(_), do: {:unavailable, "trusted"}

  def send_effect(request) do
    %{test: test} = request.context
    send(test, {:tool_effect_started, self(), request})

    receive do
      {:tool_result, value} ->
        %{
          "version" => 1,
          "message_id" => request.key,
          "correlation_id" => request.key,
          "attempt_id" => request.attempt_id,
          "outcome" => "completed",
          "dispatch" => "dispatched",
          "value" => value,
          "value_schema_id" => "result",
          "value_schema_version" => 1
        }
    end
  end
end

defmodule Elzoo.RunHostProfileTest.ToolBinding do
  use Elzoo.EffectIntent.Binding,
    adapter: Elzoo.RunHostProfileTest.ToolAdapter,
    id: "run-host-tool",
    provider_account: "tool:test-workspace",
    operation: "invoke",
    clock: "unix-ms",
    failures: %{timeout: {"timed_out", "unknown", "unavailable"}}
end

defmodule Elzoo.RunHostProfileTest.ProfilePattern do
  @moduledoc false
  def step(%{phase: :new, terminal_on: trigger_id, actions: actions} = state, %{"kind" => "start"}) do
    {:Transition,
     Map.merge(state, %{phase: :waiting, seen: [], completed: [], terminal_on: trigger_id}),
     {:some, %{"type" => "request", "version" => 1, "actions" => actions}}}
  end

  def step(%{phase: :new, actions: actions} = state, %{"kind" => "start"}) do
    {:Transition, Map.merge(state, %{phase: :waiting, seen: [], completed: []}),
     {:some, %{"type" => "request", "version" => 1, "actions" => actions}}}
  end

  def step(
        %{phase: :waiting, terminal_on: id} = state,
        %{"kind" => "action_outcome", "action_id" => id} = input
      ) do
    finish = %{
      "id" => "done",
      "kind" => "finish",
      "schema_id" => "result",
      "schema_version" => 1,
      "payload" => %{"finished_on" => id, "outcome" => input["outcome"]}
    }

    {:Transition, %{state | phase: :done},
     {:some, %{"type" => "request", "version" => 1, "actions" => [finish]}}}
  end

  def step(
        %{phase: :waiting, actions: actions, seen: seen, completed: completed} = state,
        %{
          "kind" => kind,
          "action_id" => id
        } = input
      )
      when kind in ["action_outcome", "person_answer"] do
    seen = Enum.uniq(seen ++ [id])

    completed =
      if kind == "person_answer" or input["outcome"] == "completed",
        do: Enum.uniq(completed ++ [id]),
        else: completed

    expected = Enum.map(actions, & &1["id"])

    if Enum.sort(seen) == Enum.sort(expected) do
      payload =
        case completed do
          [first | _] -> %{"action_id" => first, "seen" => seen}
          [] -> %{"seen" => seen}
        end

      finish = %{
        "id" => "done",
        "kind" => "finish",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => payload
      }

      {:Transition, %{state | phase: :done, seen: seen, completed: completed},
       {:some, %{"type" => "request", "version" => 1, "actions" => [finish]}}}
    else
      {:Transition, %{state | seen: seen, completed: completed}, :none}
    end
  end

  def step(state, _), do: {:Transition, state, :none}

  # The start asks for `actions`; each later outcome asks once more, which a request cap
  # of 1 answers with the request-cap stop.
  def capped(%{phase: :new, actions: actions} = state, %{"kind" => "start"}) do
    {:Transition, %{state | phase: :asked},
     {:some, %{"type" => "request", "version" => 1, "actions" => actions}}}
  end

  def capped(%{phase: :asked, actions: actions} = state, %{"kind" => "action_outcome"}) do
    {:Transition, state, {:some, %{"type" => "request", "version" => 1, "actions" => actions}}}
  end

  def capped(state, _), do: {:Transition, state, :none}

  def blocked_work(test, payload) do
    send(test, {:local_work_started, self()})

    receive do
      :finish -> payload
    end
  end
end

defmodule Elzoo.RunHostProfileTest do
  use ExUnit.Case, async: false
  import Elzoo.RunHost.TestHelper
  alias Elzoo.{EffectIntent, Lease, PayloadSchema, RunHost}
  alias Elzoo.DurableLog.Memory
  alias Elzoo.RunApprovalRelease, as: Owner
  alias Elzoo.RunHost.{Ai, ManualTime}
  alias Elzoo.RunHostProfileTest.{AltBinding, AltProvider, ProfilePattern, ToolBinding}

  setup_all do
    repo = database()
    on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  defp traces(acc) do
    receive do
      {:trace, _, _, _} = m -> traces([m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "multi_provider_ai" do
    test "one Run exercises two distinct Elzoo.AiText.Provider bindings with distinct intent keys and usage conversions" do
      env = memory()
      test = self()
      anthropic_stub = stub([answer("from anthropic")])

      alt_usage = %{
        source: :provider_reported,
        counters: [
          %{unit: :input_uncached_tokens, amount: 11},
          %{unit: :output_tokens, amount: 19}
        ],
        cache_writes: [],
        convention: %{input_includes_cached: false}
      }

      alt_handler = fn request, call_opts ->
        send(test, {:alt_called, request.model, call_opts.credential})
        {:ok, {:ok_body, "from alt provider", alt_usage}}
      end

      alt_schema = "elzoo/ai-text-request.alt"

      alt_descriptor = %{
        id: "alt-model",
        version: 1,
        effect_class: "model",
        proposal: proposal("tenant"),
        estimate: 500,
        call_ms: 600_000,
        # Distinct usage conversion: 2x reported tokens.
        usage: fn usage ->
          case tokens(usage) do
            {:ok, n} -> {:ok, n * 2}
            other -> other
          end
        end,
        ai_text: [
          binding: AltBinding,
          provider: AltProvider,
          provider_config: %{handler: alt_handler},
          credentials: fn -> {:ok, "alt-test-cred"} end,
          models: ["alt-model-1"],
          max_output_tokens: 1_024,
          receive_timeout_ms: 5_000
        ]
      }

      actions = [
        %{
          "id" => "m-ant",
          "kind" => "model_call",
          "schema_id" => "elzoo/ai-text-request",
          "schema_version" => 1,
          "payload" => %{
            "version" => 1,
            "model" => "claude-sonnet-4-5",
            "max_output_tokens" => 64,
            "messages" => [%{"role" => "user", "text" => "hello anthropic"}]
          }
        },
        %{
          "id" => "m-alt",
          "kind" => "model_call",
          "schema_id" => alt_schema,
          "schema_version" => 1,
          "payload" => %{
            "version" => 1,
            "model" => "alt-model-1",
            "max_output_tokens" => 64,
            "messages" => [%{"role" => "user", "text" => "hello alt"}]
          }
        }
      ]

      {host, _} = host(env, notify())

      base_spec = spec("multi-ai", anthropic_stub)

      spec = %{
        base_spec
        | pattern: {ProfilePattern, :step, %{phase: :new, actions: actions}},
          schemas: add_schema(base_spec.schemas, alt_schema),
          ai: Map.put(base_spec.ai, alt_schema, alt_descriptor)
      }

      assert :ok = RunHost.start_run(host, :multi, spec)
      assert {:ok, :applied} = RunHost.input(host, :multi, "start", start_input(), verified(spec))

      assert_receive {:alt_called, "alt-model-1", "alt-test-cred"}, 5_000
      assert_receive {:terminal, :multi, :completed}, 10_000
      assert length(requests(anthropic_stub)) == 1

      entries = transcript(host, :multi, spec)
      assert [%{outcome: "completed", actual: ant_actual}] = settlements(entries, "m-ant")
      assert [%{outcome: "completed", actual: 60}] = settlements(entries, "m-alt")
      assert ant_actual != 60

      {:ok, checked_ai} = Ai.descriptors(spec.ai)
      ref_ant = Ai.ref(spec.run_id, spec.attempt_id, "m-ant")
      ref_alt = Ai.ref(spec.run_id, spec.attempt_id, "m-alt")
      key_ant = Ai.intent_key(checked_ai["elzoo/ai-text-request"], spec.tenant, ref_ant)
      key_alt = Ai.intent_key(checked_ai[alt_schema], spec.tenant, ref_alt)
      assert key_ant != key_alt

      # Even for the same ref, distinct bindings produce distinct EffectIntent keys.
      assert Ai.intent_key(checked_ai["elzoo/ai-text-request"], spec.tenant, ref_ant) !=
               Ai.intent_key(checked_ai[alt_schema], spec.tenant, ref_ant)

      assert {:ok, %{payload: %{"content" => content}}} =
               RunHost.result(host, :multi, scope(spec), limits())

      assert content in ["from anthropic", "from alt provider"]
      assert :ok = RunHost.reap(host, :multi)
    end

    test "non-Anthropic provider translates refusal and unknown outcomes" do
      env = memory()
      alt_schema = "elzoo/ai-text-request.alt"

      alt_descriptor = fn handler ->
        %{
          id: "alt-model",
          version: 1,
          effect_class: "model",
          proposal: proposal("tenant"),
          estimate: 500,
          call_ms: 600_000,
          usage: &tokens/1,
          ai_text: [
            binding: AltBinding,
            provider: AltProvider,
            provider_config: %{handler: handler},
            credentials: fn -> {:ok, "alt-test-cred"} end,
            models: ["alt-model-1"],
            max_output_tokens: 1_024,
            receive_timeout_ms: 5_000
          ]
        }
      end

      action = %{
        "id" => "m-alt",
        "kind" => "model_call",
        "schema_id" => alt_schema,
        "schema_version" => 1,
        "payload" => %{
          "version" => 1,
          "model" => "alt-model-1",
          "max_output_tokens" => 64,
          "messages" => [%{"role" => "user", "text" => "hello alt"}]
        }
      }

      {host, _} = host(env, notify())
      base = spec("alt-unknown", stub([]))

      unknown_spec = %{
        base
        | pattern: {ProfilePattern, :step, %{phase: :new, actions: [action]}},
          schemas: add_schema(base.schemas, alt_schema),
          ai: %{alt_schema => alt_descriptor.(fn _, _ -> {:transport, :timeout} end)}
      }

      assert :ok = RunHost.start_run(host, :alt_unknown, unknown_spec)

      assert {:ok, :applied} =
               RunHost.input(host, :alt_unknown, "start", start_input(), verified(unknown_spec))

      assert_receive {:terminal, :alt_unknown, :failed}, 10_000

      assert [%{outcome: "unknown", actual: :unknown}] =
               settlements(transcript(host, :alt_unknown, unknown_spec), "m-alt")

      assert :ok = RunHost.reap(host, :alt_unknown)

      refused_base = spec("alt-refused", stub([]))

      refused_spec = %{
        refused_base
        | pattern: {ProfilePattern, :step, %{phase: :new, actions: [action]}},
          schemas: add_schema(refused_base.schemas, alt_schema),
          ai: %{alt_schema => alt_descriptor.(fn _, _ -> {:ok, {:failure, :throttled}} end)}
      }

      assert :ok = RunHost.start_run(host, :alt_refused, refused_spec)

      assert {:ok, :applied} =
               RunHost.input(host, :alt_refused, "start", start_input(), verified(refused_spec))

      assert_receive {:terminal, :alt_refused, :failed}, 10_000

      assert [%{outcome: "refused", actual: :unknown}] =
               settlements(transcript(host, :alt_refused, refused_spec), "m-alt")

      assert :ok = RunHost.reap(host, :alt_refused)
    end
  end

  describe "tool_call_and_effect_intent" do
    test "validates optional spec[:effect_intent] against collisions, host-owned keys, and invalid bindings" do
      env = memory()
      {host, _} = host(env)
      base = spec("ei-valid", stub([]))

      # Omitting :effect_intent is accepted.
      refute Map.has_key?(base, :effect_intent)
      assert :ok = RunHost.start_run(host, :omitted, base)
      assert :ok = RunHost.reap(host, :omitted)

      bad_cases = [
        %{},
        nil,
        [],
        %{"" => [binding: ToolBinding]},
        %{String.duplicate("k", 201) => [binding: ToolBinding]},
        %{"bad\0key" => [binding: ToolBinding]},
        # Collision with spec.ai key:
        %{"elzoo/ai-text-request" => [binding: ToolBinding]},
        # Non-keyword options:
        %{"tool" => %{binding: ToolBinding}},
        # Missing or invalid binding:
        %{"tool" => []},
        %{"tool" => [binding: :not_a_binding_module]},
        # Host-owned keys forbidden:
        %{"tool" => [binding: ToolBinding, store: env.store]},
        %{"tool" => [binding: ToolBinding, clock: &clock/0]},
        %{"tool" => [binding: ToolBinding, host: :custom]},
        %{"tool" => [binding: ToolBinding, task_supervisor: self()]},
        %{"tool" => [binding: ToolBinding, allow_volatile: true]}
      ]

      for {bad, idx} <- Enum.with_index(bad_cases) do
        assert {:error, :invalid_spec} =
                 RunHost.start_run(
                   host,
                   {:bad_ei, idx},
                   Map.merge(base, %{unit: "bad-ei-#{idx}", effect_intent: bad})
                 ),
               "expected :invalid_spec for effect_intent=#{inspect(bad)}"
      end
    end

    test "tool_call with lease-fenced spec[:effect_intent] keeps Unit awake while in flight, completes, and cleans up on reap" do
      env = memory()
      {host, _} = host(env, notify() ++ [idle_ms: 200])
      {:ok, tool_binding_info} = EffectIntent.Binding.load(ToolBinding)
      base = spec("tool-e2e", stub([]))

      tool_binding = %{
        id: "tool",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn action ->
          %{
            estimate: 10,
            unit: "tokens",
            deadline_ms: clock() + 600_000,
            intent: %{
              identity: [
                base.tenant,
                "tool:test-workspace",
                "run-host-tool",
                "invoke",
                action["id"]
              ],
              arguments: "invoke-arg",
              binding: "tool-intent",
              binding_digest: tool_binding_info.digest,
              deadline_ms: clock() + 600_000
            }
          }
        end
      }

      action = %{
        "id" => "t1",
        "kind" => "tool_call",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"cmd" => "ping"}
      }

      spec =
        base
        |> Map.put(:pattern, {ProfilePattern, :step, %{phase: :new, actions: [action]}})
        |> Map.put(:bindings, Map.put(base.bindings, "tool_call", tool_binding))
        |> Map.put(:effect_intent, %{
          "tool-intent" => [binding: ToolBinding, adapter_context: %{test: self()}]
        })

      assert :ok = RunHost.start_run(host, :tool_e2e, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :tool_e2e, "start", start_input(), verified(spec))

      assert_receive {:tool_effect_started, effect_pid, _req}, 5_000
      # Activation record written via lease-fenced StoreHost.
      assert map_size(heads(env, "intent-host/")) > 0

      # Keep-alive keeps the Unit awake past idle_ms while tool_call is in flight.
      units = state(host).units
      [{unit_pid, _}] = Registry.lookup(units, "unit/" <> spec.unit)
      Process.sleep(500)
      assert [{^unit_pid, _}] = Registry.lookup(units, "unit/" <> spec.unit)

      # Release the tool adapter and confirm its EffectIntent stream records settlement.
      before_intent = heads(env, "intent/")
      send(effect_pid, {:tool_result, %{"ok" => true}})
      eventually(fn -> heads(env, "intent/") != before_intent end)
      occ = occurrence(transcript(host, :tool_e2e, spec), "t1")

      outcome_input = %{
        "type" => "input",
        "version" => 1,
        "kind" => "action_outcome",
        "action_id" => "t1",
        "outcome" => "completed",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"ok" => true}
      }

      assert {:ok, :applied} =
               RunHost.input(
                 host,
                 :tool_e2e,
                 "tool-outcome-t1",
                 outcome_input,
                 verified(spec, %{occurrence: occ, dispatch: "dispatched", actual: 10})
               )

      assert_receive {:terminal, :tool_e2e, :completed}, 5_000

      assert {:ok, %{payload: %{"ok" => true}}} =
               RunHost.result(host, :tool_e2e, scope(spec), limits())

      assert :ok = RunHost.reap(host, :tool_e2e)
      refute Process.alive?(effect_pid)
    end

    test "tool_call with lease-fenced spec[:effect_intent] activates and completes on disposable PostgreSQL" do
      env = postgres()
      {host, _} = host(env, notify())
      {:ok, tool_binding_info} = EffectIntent.Binding.load(ToolBinding)
      base = spec("tool-pg", stub([]))

      tool_binding = %{
        id: "tool",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn action ->
          %{
            estimate: 10,
            unit: "tokens",
            deadline_ms: clock() + 600_000,
            intent: %{
              identity: [
                base.tenant,
                "tool:test-workspace",
                "run-host-tool",
                "invoke",
                "pg-" <> action["id"]
              ],
              arguments: "invoke-pg",
              binding: "tool-intent",
              binding_digest: tool_binding_info.digest,
              deadline_ms: clock() + 600_000
            }
          }
        end
      }

      action = %{
        "id" => "t-pg",
        "kind" => "tool_call",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"cmd" => "ping"}
      }

      spec =
        base
        |> Map.put(:pattern, {ProfilePattern, :step, %{phase: :new, actions: [action]}})
        |> Map.put(:bindings, Map.put(base.bindings, "tool_call", tool_binding))
        |> Map.put(:effect_intent, %{
          "tool-intent" => [binding: ToolBinding, adapter_context: %{test: self()}]
        })

      assert :ok = RunHost.start_run(host, :tool_pg, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :tool_pg, "start", start_input(), verified(spec))

      assert_receive {:tool_effect_started, effect_pid, _req}, 5_000
      assert streams(env, "intent-host/%") != []
      assert streams(env, "intent/%") != []

      send(effect_pid, {:tool_result, %{"pg" => true}})
      occ = occurrence(transcript(host, :tool_pg, spec), "t-pg")

      outcome_input = %{
        "type" => "input",
        "version" => 1,
        "kind" => "action_outcome",
        "action_id" => "t-pg",
        "outcome" => "completed",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"pg" => true}
      }

      assert {:ok, :applied} =
               RunHost.input(
                 host,
                 :tool_pg,
                 "tool-outcome-pg",
                 outcome_input,
                 verified(spec, %{occurrence: occ, dispatch: "dispatched", actual: 10})
               )

      assert_receive {:terminal, :tool_pg, :completed}, 5_000

      assert {:ok, %{payload: %{"pg" => true}}} =
               RunHost.result(host, :tool_pg, scope(spec), limits())

      assert :ok = RunHost.reap(host, :tool_pg)
      refute Process.alive?(effect_pid)
    end

    test "reap/3 tears down an in-flight tool_call EffectIntent task and owner under the Run's group leader" do
      env = memory()
      {host, _} = host(env, notify())
      {:ok, tool_binding_info} = EffectIntent.Binding.load(ToolBinding)
      base = spec("tool-reap", stub([]))

      tool_binding = %{
        id: "tool",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn action ->
          %{
            estimate: 10,
            unit: "tokens",
            deadline_ms: clock() + 600_000,
            intent: %{
              identity: [
                base.tenant,
                "tool:test-workspace",
                "run-host-tool",
                "invoke",
                "reap-" <> action["id"]
              ],
              arguments: "invoke-arg",
              binding: "tool-intent",
              binding_digest: tool_binding_info.digest,
              deadline_ms: clock() + 600_000
            }
          }
        end
      }

      action = %{
        "id" => "t-blocked",
        "kind" => "tool_call",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"cmd" => "block"}
      }

      spec =
        base
        |> Map.put(:pattern, {ProfilePattern, :step, %{phase: :new, actions: [action]}})
        |> Map.put(:bindings, Map.put(base.bindings, "tool_call", tool_binding))
        |> Map.put(:effect_intent, %{
          "tool-intent" => [binding: ToolBinding, adapter_context: %{test: self()}]
        })

      assert :ok = RunHost.start_run(host, :tool_reap, spec)
      assert {:ok, _status, inc} = RunHost.status(host, :tool_reap, :with_incarnation)

      assert {:ok, :applied} =
               RunHost.input(host, :tool_reap, "start", start_input(), verified(spec))

      assert_receive {:tool_effect_started, effect_pid, _req}, 5_000
      assert Process.alive?(effect_pid)

      assert :ok = RunHost.reap(host, :tool_reap, inc)
      refute Process.alive?(effect_pid)
    end

    test "lease loss tears down an in-flight tool_call EffectIntent task under the Run's group leader" do
      env = memory()
      {host, _} = host(env, notify() ++ [lease_ttl_ms: 1_000])
      {:ok, tool_binding_info} = EffectIntent.Binding.load(ToolBinding)
      base = spec("tool-lost", stub([]))

      tool_binding = %{
        id: "tool",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn action ->
          %{
            estimate: 10,
            unit: "tokens",
            deadline_ms: clock() + 600_000,
            intent: %{
              identity: [
                base.tenant,
                "tool:test-workspace",
                "run-host-tool",
                "invoke",
                "lost-" <> action["id"]
              ],
              arguments: "invoke-arg",
              binding: "tool-intent",
              binding_digest: tool_binding_info.digest,
              deadline_ms: clock() + 600_000
            }
          }
        end
      }

      action = %{
        "id" => "t-lost",
        "kind" => "tool_call",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"cmd" => "block"}
      }

      spec =
        base
        |> Map.put(:pattern, {ProfilePattern, :step, %{phase: :new, actions: [action]}})
        |> Map.put(:bindings, Map.put(base.bindings, "tool_call", tool_binding))
        |> Map.put(:effect_intent, %{
          "tool-intent" => [binding: ToolBinding, adapter_context: %{test: self()}]
        })

      assert :ok = RunHost.start_run(host, :tool_lost, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :tool_lost, "start", start_input(), verified(spec))

      assert_receive {:tool_effect_started, effect_pid, _req}, 5_000
      assert Process.alive?(effect_pid)

      {:held, _} =
        Lease.seize(env.lease, "run/" <> spec.unit, "other-node", 60_000, :operator_takeover)

      assert_receive {:lost, :tool_lost, _}, 5_000
      eventually(fn -> not Process.alive?(effect_pid) and run(host, :tool_lost) == nil end)
    end
  end

  describe "local_work" do
    test "local_work keeps Unit awake while in flight and notifies on_terminal when AsyncWork completes the Run" do
      env = memory()
      test = self()
      {host, _} = host(env, notify() ++ [idle_ms: 200])
      base = spec("local-e2e", stub([]))

      local_binding = %{
        id: "local",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn _ -> %{estimate: 5, unit: "tokens", deadline_ms: clock() + 600_000} end,
        work: fn action -> {ProfilePattern, :blocked_work, [test, action["payload"]]} end
      }

      action = %{
        "id" => "lw1",
        "kind" => "local_work",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"computed" => 42}
      }

      spec =
        base
        |> Map.put(:pattern, {ProfilePattern, :step, %{phase: :new, actions: [action]}})
        |> Map.put(:bindings, Map.put(base.bindings, "local_work", local_binding))

      assert :ok = RunHost.start_run(host, :local_e2e, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :local_e2e, "start", start_input(), verified(spec))

      assert_receive {:local_work_started, work_pid}, 5_000

      # Unit stays awake past idle_ms while local_work is running.
      units = state(host).units
      [{unit_pid, _}] = Registry.lookup(units, "unit/" <> spec.unit)
      Process.sleep(500)
      assert [{^unit_pid, _}] = Registry.lookup(units, "unit/" <> spec.unit)

      # Release local_work: AsyncWork completes it and Runner's refresh observes :terminal without another caller input.
      send(work_pid, :finish)
      assert_receive {:terminal, :local_e2e, :completed}, 5_000

      assert {:ok, %{payload: %{"computed" => 42}}} =
               RunHost.result(host, :local_e2e, scope(spec), limits())

      assert :ok = RunHost.reap(host, :local_e2e)
    end

    # A Run whose first request holds the local work "slow", which blocks, and "deny", which
    # the gate denies: that refusal gives the pattern its next turn while "slow" is running.
    defp run_with_slow_local_work(ref, name, pattern, extra) do
      env = memory()
      test = self()
      {host, _} = host(env, notify())
      base = spec(name, stub([]))

      local_binding = %{
        id: "local",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn _ -> %{estimate: 5, unit: "tokens", deadline_ms: clock() + 600_000} end,
        work: fn action -> {ProfilePattern, :blocked_work, [test, action["payload"]]} end
      }

      actions =
        for id <- ["slow", "deny"] do
          %{
            "id" => id,
            "kind" => "local_work",
            "schema_id" => "result",
            "schema_version" => 1,
            "payload" => %{"computed" => 42}
          }
        end

      gate = %{
        id: "gate",
        version: 1,
        call: fn {:PatternStep, m}, _ ->
          if hd(m["actions"])["id"] == "deny", do: {:deny, "restricted"}, else: :allow
        end
      }

      {function, state} = pattern

      spec =
        base
        |> Map.put(:pattern, {ProfilePattern, function, Map.put(state, :actions, actions)})
        |> Map.put(:bindings, Map.put(base.bindings, "local_work", local_binding))
        |> Map.put(:gate, gate)
        |> Map.merge(extra)

      assert :ok = RunHost.start_run(host, ref, spec)
      assert {:ok, :applied} = RunHost.input(host, ref, "start", start_input(), verified(spec))
      {env, host, spec}
    end

    defp slow_slot(host, ref) do
      {:ok, %{phase: :terminal} = view} = RunHost.status(host, ref)
      Enum.find_value(view.slots, fn {_, slot} -> if slot.action_id == "slow", do: slot end)
    end

    test "the outcome of local work that a request-cap stop retains reaches the engine and settles its slot" do
      # Each outcome makes the pattern ask again: over the request cap of 1.
      {_env, host, _spec} =
        run_with_slow_local_work(:local_capped, "local-capped", {:capped, %{phase: :new}}, %{
          request_cap: 1
        })

      # The stop cancels nothing, so the retained task does start.
      assert_receive {:local_work_started, work_pid}, 5_000
      assert_receive {:terminal, :local_capped, :out_of_budget}, 5_000

      # The stop retains the running local work: its slot is still open.
      assert slow_slot(host, :local_capped).phase == :running
      assert Process.alive?(work_pid)

      # Its own outcome settles it (run-engine: "its task runs on and its own outcome
      # settles it"), so the worker still hands that outcome to the engine.
      send(work_pid, :finish)
      eventually(fn -> slow_slot(host, :local_capped).phase == :settled end)
      assert slow_slot(host, :local_capped).outcome == "completed"

      assert :ok = RunHost.reap(host, :local_capped)
    end

    test "the late offer of local work that an ordinary end of the Run closed reaches the engine and changes nothing" do
      # The refusal of "deny" makes the pattern finish while "slow" is running; the Run
      # ends failed, since that refused action was part of its first request.
      {env, host, spec} =
        run_with_slow_local_work(
          :local_closed,
          "local-closed",
          {:step, %{phase: :new, terminal_on: "deny"}},
          %{}
        )

      assert_receive {:terminal, :local_closed, :failed}, 5_000

      # The end of the Run closes the slot and cancels the task. The cancel can come
      # before the task's body runs, so nothing here waits for its startup message.
      assert %{phase: :settled, outcome: "failed"} = closed = slow_slot(host, :local_closed)

      # The task's one late offer is an engine input, which the engine commits and
      # classifies late: the slot and the result stay as the end of the Run left them.
      late = fn ->
        for {"local:" <> _, %{input: %{"action_id" => "slow"} = input}} <-
              protocol_inputs(env, spec),
            do: {input["outcome"], input["payload"]["reason"]}
      end

      eventually(fn -> late.() != [] end)
      assert late.() == [{"failed", "local_lost"}]
      assert slow_slot(host, :local_closed) == closed

      assert {:failed, %{payload: %{"finished_on" => "deny", "outcome" => "refused"}}} =
               RunHost.result(host, :local_closed, scope(spec), limits())

      refute_received {:terminal, :local_closed, _}
      assert :ok = RunHost.reap(host, :local_closed)
    end

    test "a local_work outcome's lease admission is taken on the host's node_time (ELZ-506)" do
      env = memory()
      test = self()
      start_supervised!({ManualTime, 1_000_000})
      {host, _} = host(env, notify() ++ [node_time: ManualTime])
      base = spec("local-time", stub([]))

      local_binding = %{
        id: "local",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn _ -> %{estimate: 5, unit: "tokens", deadline_ms: clock() + 600_000} end,
        work: fn action -> {ProfilePattern, :blocked_work, [test, action["payload"]]} end
      }

      action = %{
        "id" => "lw1",
        "kind" => "local_work",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"computed" => 7}
      }

      spec =
        base
        |> Map.put(:pattern, {ProfilePattern, :step, %{phase: :new, actions: [action]}})
        |> Map.put(:bindings, Map.put(base.bindings, "local_work", local_binding))

      :erlang.trace(host, true, [:receive, {:tracer, self()}])
      assert :ok = RunHost.start_run(host, :local_time, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :local_time, "start", start_input(), verified(spec))

      assert_receive {:local_work_started, work_pid}, 5_000

      # The outcome is admitted by the worker's reading of the lease (admit_lease), 10 ms
      # after the caller's admission on the manual time.
      ManualTime.advance(10)
      send(work_pid, :finish)
      assert_receive {:terminal, :local_time, :completed}, 5_000
      :erlang.trace(host, false, [:receive])
      delivered = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^delivered}, 1_000

      readings =
        for {:trace, ^host, :receive,
             {:"$gen_call", {from, _}, {:reading, :local_time, _, t0, {:ok, r}}}} <-
              traces([]),
            from != test,
            do: {t0, r.sampled_by}

      assert [_ | _] = readings
      assert Enum.all?(readings, &(&1 == {1_000_010, 1_000_010}))
      assert :ok = RunHost.reap(host, :local_time)
    end

    test "local_work completion after lease seizure is refused before reaching the engine and leaves the Unit journal unchanged" do
      env = memory()
      test = self()
      # 60s lease TTL so periodic renewal/expiry check does not fire before the task finishes.
      {host, _} = host(env, notify() ++ [lease_ttl_ms: 60_000])
      base = spec("local-takeover", stub([]))

      local_binding = %{
        id: "local",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn _ -> %{estimate: 5, unit: "tokens", deadline_ms: clock() + 600_000} end,
        work: fn action -> {ProfilePattern, :blocked_work, [test, action["payload"]]} end
      }

      action = %{
        "id" => "lw-lost",
        "kind" => "local_work",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"computed" => "unlogged-local-payload-sentinel"}
      }

      spec =
        base
        |> Map.put(:pattern, {ProfilePattern, :step, %{phase: :new, actions: [action]}})
        |> Map.put(:bindings, Map.put(base.bindings, "local_work", local_binding))

      assert :ok = RunHost.start_run(host, :local_lost, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :local_lost, "start", start_input(), verified(spec))

      assert_receive {:local_work_started, work_pid}, 5_000

      # Seize the lease from another node before releasing local_work.
      {:held, _} =
        Lease.seize(env.lease, "run/" <> spec.unit, "other-node", 60_000, :operator_takeover)

      unit_heads_before = heads(env, "unit/" <> spec.unit)

      # Release the local_work task: Runner's lease check rejects it and triggers loss without journaling
      # and without leaking the local_work payload into warning logs.
      suspend_at_loss(host, :local_lost)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(work_pid, :finish)
          assert_receive {:suspended, :local_lost}, 5_000
          assert_receive {:lost, :local_lost, {:lease_lost, %{holder: "other-node"}}}, 5_000
          eventually(fn -> run(host, :local_lost) == nil end)
        end)

      assert log =~ "lease admission"
      refute log =~ "computed"
      refute log =~ "unlogged-local-payload-sentinel"

      assert heads(env, "unit/" <> spec.unit) == unit_heads_before
      refute_received {:terminal, :local_lost, _}
    end

    test "local_work completion requeues on transient lease :unavailable and completes once readable" do
      env = memory()
      test = self()
      {host, _} = host(env, notify())
      base = spec("local-retry", stub([]))

      local_binding = %{
        id: "local",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn _ -> %{estimate: 5, unit: "tokens", deadline_ms: clock() + 600_000} end,
        work: fn action -> {ProfilePattern, :blocked_work, [test, action["payload"]]} end
      }

      action = %{
        "id" => "lw-retry",
        "kind" => "local_work",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"computed" => 77}
      }

      spec =
        base
        |> Map.put(:pattern, {ProfilePattern, :step, %{phase: :new, actions: [action]}})
        |> Map.put(:bindings, Map.put(base.bindings, "local_work", local_binding))

      assert :ok = RunHost.start_run(host, :local_retry, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :local_retry, "start", start_input(), verified(spec))

      assert_receive {:local_work_started, work_pid}, 5_000

      # Inject a single transient :unavailable on the next Store :head read (the lease status read).
      :ok = Memory.fault(env.store, :head, :unavailable)
      send(work_pid, :finish)

      assert_receive {:terminal, :local_retry, :completed}, 5_000

      assert {:ok, %{payload: %{"computed" => 77}}} =
               RunHost.result(host, :local_retry, scope(spec), limits())

      assert :ok = RunHost.reap(host, :local_retry)
    end
  end

  describe "waiting_approval" do
    test "ASK model call waits for approval, resumes on :approval_evidence approve, rejects post-terminal, and enforces lease admission" do
      env = memory()
      s = stub([answer("approved answer")])
      {host, _} = host(env, notify())

      spec = spec("ask-approve", s, context: ask_context("run-ask-approve"))
      assert :ok = RunHost.start_run(host, :ask_ok, spec)
      assert {:ok, :applied} = RunHost.input(host, :ask_ok, "start", start_input(), verified(spec))

      # Slot is waiting for approval; provider has not been called yet.
      assert {:ok, %{slots: slots}} = RunHost.status(host, :ask_ok)
      assert Enum.any?(slots, fn {_, slot} -> slot.phase == :approval end)
      assert requests(s) == []

      owner_pid = run(host, :ask_ok).pids.owner
      {:ok, %{approvals: [%{request_key: key}]}} = Owner.status(owner_pid, spec.run_id)

      approval = %{
        kind: :approval_evidence,
        request_key: key,
        evidence: consent(key, :approve, clock())
      }

      assert {:ok, :applied} =
               RunHost.control(host, :ask_ok, "approve-1", approval, verified(spec))

      assert_receive {:terminal, :ask_ok, :completed}, 10_000
      assert length(requests(s)) == 1

      assert {:ok, %{payload: %{"content" => "approved answer"}}} =
               RunHost.result(host, :ask_ok, scope(spec), limits())

      # Once terminal, another approval_evidence control is refused :terminal.
      assert {:error, :terminal} =
               RunHost.control(host, :ask_ok, "approve-2", approval, verified(spec))

      assert :ok = RunHost.reap(host, :ask_ok)
    end

    test "ASK model call rejected via :approval_evidence stays un-dispatched without calling provider" do
      env = memory()
      s = stub([answer("never called")])
      {host, _} = host(env, notify())

      spec = spec("ask-deny", s, context: ask_context("run-ask-deny"))
      assert :ok = RunHost.start_run(host, :ask_deny, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :ask_deny, "start", start_input(), verified(spec))

      owner_pid = run(host, :ask_deny).pids.owner
      {:ok, %{approvals: [%{request_key: key}]}} = Owner.status(owner_pid, spec.run_id)

      denial = %{
        kind: :approval_evidence,
        request_key: key,
        evidence: consent(key, :reject, clock())
      }

      assert {:ok, :applied} =
               RunHost.control(host, :ask_deny, "deny-1", denial, verified(spec))

      # Duplicate rejection control with same evidence is refused cleanly by RunApprovalRelease.
      assert {:error, {:run_control, {:unchanged, :duplicate, _}}} =
               RunHost.control(host, :ask_deny, "deny-dup", denial, verified(spec))

      # Slot remains un-dispatched and provider is never called.
      assert {:ok, %{slots: slots}} = RunHost.status(host, :ask_deny)
      assert Enum.any?(slots, fn {_, slot} -> slot.phase == :approval end)
      assert requests(s) == []
      assert :ok = RunHost.reap(host, :ask_deny)
    end

    test ":approval_evidence control is refused {:error, :lease_lost} when lease is seized" do
      env = memory()
      s = stub([answer("never called")])
      {host, _} = host(env, notify())

      spec = spec("ask-lost", s, context: ask_context("run-ask-lost"))
      assert :ok = RunHost.start_run(host, :ask_lost, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :ask_lost, "start", start_input(), verified(spec))

      owner_pid = run(host, :ask_lost).pids.owner
      {:ok, %{approvals: [%{request_key: key}]}} = Owner.status(owner_pid, spec.run_id)

      {:held, _} =
        Lease.seize(env.lease, "run/" <> spec.unit, "other-node", 60_000, :operator_takeover)

      approval = %{
        kind: :approval_evidence,
        request_key: key,
        evidence: consent(key, :approve, clock())
      }

      assert {:error, :lease_lost} =
               RunHost.control(host, :ask_lost, "approve-lost", approval, verified(spec))

      assert_receive {:lost, :ask_lost, _}, 5_000
      assert requests(s) == []
    end
  end

  describe "waiting_person" do
    test "ask_person sleeps while waiting and resumes on person_answer via RunHost.input/5; lease loss refuses person_answer" do
      env = memory()
      {host, _} = host(env, notify() ++ [idle_ms: 200])
      base = spec("person-e2e", stub([]))

      person_binding = %{
        id: "ask-person",
        version: 1,
        effect_class: "compute",
        result: {"result", 1},
        proposal: proposal(base.tenant),
        facts: fn _ -> %{estimate: 1, unit: "tokens", deadline_ms: clock() + 600_000} end,
        person: fn _ -> "alice" end
      }

      action = %{
        "id" => "ask-1",
        "kind" => "ask_person",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"question" => "proceed?"}
      }

      spec =
        base
        |> Map.put(:pattern, {ProfilePattern, :step, %{phase: :new, actions: [action]}})
        |> Map.put(:bindings, Map.put(base.bindings, "ask_person", person_binding))

      assert :ok = RunHost.start_run(host, :person_e2e, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :person_e2e, "start", start_input(), verified(spec))

      # Unit can sleep while waiting for a person (not in_flight).
      units = state(host).units
      eventually(fn -> Registry.lookup(units, "unit/" <> spec.unit) == [] end)

      answer_input = %{
        "type" => "input",
        "version" => 1,
        "kind" => "person_answer",
        "action_id" => "ask-1",
        "person_id" => "alice",
        "schema_id" => "result",
        "schema_version" => 1,
        "payload" => %{"answer" => "yes"}
      }

      occ = occurrence(transcript(host, :person_e2e, spec), "ask-1")

      assert {:ok, :applied} =
               RunHost.input(
                 host,
                 :person_e2e,
                 "person-ans-1",
                 answer_input,
                 verified(spec, %{verified_person: "alice", occurrence: occ})
               )

      assert_receive {:terminal, :person_e2e, :completed}, 5_000

      assert {:ok, %{payload: %{"answer" => "yes"}}} =
               RunHost.result(host, :person_e2e, scope(spec), limits())

      assert {:error, :terminal} =
               RunHost.input(
                 host,
                 :person_e2e,
                 "person-ans-1",
                 answer_input,
                 verified(spec, %{verified_person: "alice", occurrence: occ})
               )

      assert :ok = RunHost.reap(host, :person_e2e)

      # Lease-lost refusal for person_answer:
      lost_spec = %{spec | run_id: "run-person-lost", unit: "person-lost"}
      assert :ok = RunHost.start_run(host, :person_lost, lost_spec)

      assert {:ok, :applied} =
               RunHost.input(host, :person_lost, "start", start_input(), verified(lost_spec))

      {:held, _} =
        Lease.seize(env.lease, "run/" <> lost_spec.unit, "other-node", 60_000, :operator_takeover)

      assert {:error, :lease_lost} =
               RunHost.input(
                 host,
                 :person_lost,
                 "person-ans-lost",
                 answer_input,
                 verified(lost_spec, %{verified_person: "alice"})
               )

      assert_receive {:lost, :person_lost, _}, 5_000
    end

    test "R11-1: late host input and caller input on a terminal Run still enforce lease ownership when seized before reap" do
      env = memory()
      {host, _} = host(env, notify() ++ [lease_ttl_ms: 60_000])

      stub_pid_script = fn
        "first call" -> answer("first")
        "second call" -> {:block, answer("late")}
      end

      a1 = %{
        "id" => "m-first",
        "kind" => "model_call",
        "schema_id" => "elzoo/ai-text-request",
        "schema_version" => 1,
        "payload" => %{
          "version" => 1,
          "model" => "claude-sonnet-4-5",
          "max_output_tokens" => 64,
          "messages" => [%{"role" => "user", "text" => "first call"}]
        }
      }

      a2 = %{
        "id" => "m-late",
        "kind" => "model_call",
        "schema_id" => "elzoo/ai-text-request",
        "schema_version" => 1,
        "payload" => %{
          "version" => 1,
          "model" => "claude-sonnet-4-5",
          "max_output_tokens" => 64,
          "messages" => [%{"role" => "user", "text" => "second call"}]
        }
      }

      base_spec = spec("term-lost", stub(stub_pid_script))

      spec = %{
        base_spec
        | pattern:
            {ProfilePattern, :step, %{phase: :new, terminal_on: "m-first", actions: [a1, a2]}}
      }

      assert :ok = RunHost.start_run(host, :term_lost, spec)

      assert {:ok, :applied} =
               RunHost.input(host, :term_lost, "start", start_input(), verified(spec))

      assert_receive {:stub_entered, late_stub}, 5_000
      assert_receive {:terminal, :term_lost, _outcome}, 5_000

      # Seize the lease while the terminal Run is still live awaiting reap.
      {:held, _} =
        Lease.seize(env.lease, "run/" <> spec.unit, "other-node", 60_000, :operator_takeover)

      # Release the in-flight second model call: its late delivery arrives after :terminal + lease
      # seizure and must detect lease loss instead of bypassing LeaseCheck.
      unit_heads_before = heads(env, "unit/" <> spec.unit)

      suspend_at_loss(host, :term_lost)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(late_stub, :release)
          assert_receive {:suspended, :term_lost}, 5_000
          assert_receive {:lost, :term_lost, {:lease_lost, %{holder: "other-node"}}}, 5_000
          eventually(fn -> run(host, :term_lost) == nil end)
        end)

      assert log =~ "lease admission"
      assert heads(env, "unit/" <> spec.unit) == unit_heads_before

      # Same guarantee on caller input after terminal + seizure before host discovers it.
      {host2, _} = host(env, notify() ++ [lease_ttl_ms: 60_000])
      spec2 = spec("term-lost-caller", stub([answer("ok")]))
      assert :ok = RunHost.start_run(host2, :term_lost_caller, spec2)

      assert {:ok, :applied} =
               RunHost.input(host2, :term_lost_caller, "start", start_input(), verified(spec2))

      assert_receive {:terminal, :term_lost_caller, :completed}, 5_000

      {:held, _} =
        Lease.seize(env.lease, "run/" <> spec2.unit, "other-node", 60_000, :operator_takeover)

      assert {:error, :lease_lost} =
               RunHost.input(host2, :term_lost_caller, "late-id", start_input(), verified(spec2))

      assert_receive {:lost, :term_lost_caller, {:lease_lost, %{holder: "other-node"}}}, 5_000
    end
  end

  # Exercise the schedule where teardown kills the worker before it can process
  # the reply to its loss observation. The warning must still reach the log.
  defp suspend_at_loss(host, ref) do
    worker = run(host, ref).worker
    test = self()

    :ok =
      :sys.install(
        host,
        {fn
           _, {:in, {:"$gen_call", {^worker, _}, request}}, _ when elem(request, 0) == :observed ->
             true = :erlang.suspend_process(worker)
             send(test, {:suspended, ref})
             :done

           state, _, _ ->
             state
         end, nil}
      )
  end

  defp add_schema(schemas, id) do
    port = %{"id" => id, "direction" => "input", "schema_id" => id, "schema_version" => 1}
    {:ok, compiled} = PayloadSchema.build(port, %{})

    Map.put(schemas, {id, 1}, %{port: port, compiled: compiled, digest: :crypto.hash(:sha256, "{}")})
  end

  defp ask_context(run_id) do
    ask_policy = %{
      id: "policy-ask",
      version: 1,
      content_hash: <<1::256>>,
      effect_classes: ["compute", "model"],
      rules: [
        %{id: "compute", effect_class: "compute", verdict: :allow},
        %{
          id: "model",
          effect_class: "model",
          verdict: :ask,
          requirement: %{name: "human", version: 1, scope: :once}
        }
      ]
    }

    fn ->
      authority = [%{target: "document", field: "published", value: true}]

      %{
        policy: ask_policy,
        authority: authority,
        resource_names: ["document"],
        pause_deadline: clock() + 600_000,
        max_age: 60_000,
        verifiers: ["verifier"],
        run: %{id: run_id, root: run_id, ancestry: []},
        approver: %{identity: "reviewer", authority: authority}
      }
    end
  end

  defp consent(key, decision, now_ms) do
    %{
      verifier: "verifier",
      evidence_id: "consent-#{decision}",
      reviewer: "reviewer",
      request: key,
      decision: decision,
      scope: :once,
      issued_at: now_ms - 1_000,
      expiry: now_ms + 60_000
    }
  end
end
