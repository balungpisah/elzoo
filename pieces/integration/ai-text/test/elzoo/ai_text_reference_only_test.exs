# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/ai_text_test_helper.exs", __DIR__)

defmodule Elzoo.AiTextReferenceOnlyTest do
  # Scenarios for the additive reference_only profile, compile-time Binding
  # separation, keyed-HMAC staged_texts resolution, UntrustedContent rendering,
  # and dispatch-time attested no-send behaviour.
  use ExUnit.Case, async: false

  alias Elzoo.AiText
  alias Elzoo.AiText.{Adapter, Binding, Config, Conformance, Request, Sink, TestHelper}
  alias Elzoo.DurableLog.Memory
  alias Elzoo.EffectIntent, as: Intent
  alias Elzoo.EffectIntent.StoreHost

  @secret "sk-ref-only-SECRET-987"
  @scope %{space_id: "space-secret-42", circle_id: "circle-secret-7", purpose: :extract}

  defmodule RefOnlyBinding do
    use Elzoo.AiText.Binding,
      id: "ai-text-test",
      provider_account: "test:account",
      recovery_grace_ms: 1000,
      reference_only: true
  end

  defmodule MapBinding do
    use Elzoo.AiText.Binding, %{
      id: "ai-text-test",
      provider_account: "test:account",
      recovery_grace_ms: 1000
    }
  end

  defmodule LegacyLastWinsBinding do
    use Elzoo.AiText.Binding,
      id: "old",
      id: "ai-text-test",
      provider_account: "test:account",
      recovery_grace_ms: 1000
  end

  defmodule ExplicitFalseBinding do
    use Elzoo.AiText.Binding,
      id: "ai-text-test",
      provider_account: "test:account",
      recovery_grace_ms: 1000,
      reference_only: false
  end

  defmodule LegacyNoMetaBinding do
    # Simulates a binding compiled before __ai_text_binding__/0 existed.
    def __effect_intent_binding__, do: Elzoo.AiText.TestBinding.__effect_intent_binding__()
  end

  defmodule ForgedRefOnlyNoMetaBinding do
    def __effect_intent_binding__, do: RefOnlyBinding.__effect_intent_binding__()
  end

  defmodule ForgedMismatchMetaBinding do
    def __effect_intent_binding__, do: Elzoo.AiText.TestBinding.__effect_intent_binding__()
    def __ai_text_binding__, do: %{reference_only: true}
  end

  setup do
    %{intents: start_supervised!({Task.Supervisor, name: nil}, id: :intent_ref_only)}
  end

  ## Helpers

  defp hmac_hex(key, raw),
    do: :crypto.mac(:hmac, :sha256, key, raw) |> Base.encode16(case: :lower)

  defp text_ref_part(id, hmac, max_bytes \\ 4_096) do
    %{
      "type" => "text_ref",
      "staging" => %{
        "id" => id,
        "hmac_sha256" => hmac,
        "max_bytes" => max_bytes
      }
    }
  end

  defp ref_request(parts, extra \\ %{}) do
    Map.merge(
      %{
        "version" => 1,
        "model" => "test-model",
        "messages" => [
          %{"role" => "system", "text" => "Extract structured fields from untrusted input."},
          %{"role" => "user", "parts" => parts}
        ],
        "max_output_tokens" => 64
      },
      extra
    )
  end

  defp ref_config(opts) do
    parent = self()
    respond = Keyword.get(opts, :respond, fn _ -> {:ok, {:raw, TestHelper.raw()}} end)

    base = [
      binding: Keyword.get(opts, :binding, RefOnlyBinding),
      tenant: Keyword.get(opts, :tenant, "tenant-a"),
      provider: Keyword.get(opts, :provider, Elzoo.AiText.TestProvider),
      provider_config: %{parent: parent, respond: respond},
      credentials: Keyword.get(opts, :credentials, fn -> {:ok, @secret} end),
      models: ["test-model"],
      max_output_tokens: 1000,
      sink: Keyword.get(opts, :sink, Sink.to_pid(parent)),
      reference_only: Keyword.get(opts, :reference_only, true),
      staged_texts: Keyword.fetch!(opts, :staged_texts),
      host_scope: Keyword.get(opts, :host_scope, @scope)
    ]

    extra = Keyword.take(opts, [:artifacts, :image_bounds, :max_request_bytes])
    {:ok, c} = AiText.configure(base ++ extra)
    c
  end

  defp staged_declaration(req, ref) do
    Map.put(Conformance.declaration(req, ref, 10_000), "operation", "generate_staged")
  end

  defp admit(c, req, ref), do: AiText.admission(c, staged_declaration(req, ref))

  defp start_owner(c, admission, ctx) do
    memory =
      start_supervised!({Memory, fold: Intent.fold(c.binding), limits: Intent.limits()},
        id: make_ref()
      )

    host =
      start_supervised!({Memory, fold: StoreHost.fold(), limits: StoreHost.limits()},
        id: make_ref()
      )

    {:ok, pid} =
      Intent.start_link(
        binding: c.binding,
        identity: admission.identity,
        arguments: admission.arguments,
        deadline: admission.deadline,
        clock: fn -> 100 end,
        store: Memory.store(memory),
        host: {StoreHost, %{store: Memory.store(host), authorize: fn _, _ -> :fresh end}},
        task_supervisor: ctx.intents,
        adapter_context: c,
        allow_volatile: true
      )

    {pid, memory, host}
  end

  defp settled(pid, tries \\ 250) do
    cond do
      :sys.get_state(pid).tasks == %{} -> Intent.status(pid)
      tries == 0 -> flunk("attempt never settled")
      true -> Process.sleep(20) && settled(pid, tries - 1)
    end
  end

  defp calls do
    receive do
      {:call, _, _} -> 1 + calls()
    after
      50 -> 0
    end
  end

  ## 1. Compile-time Binding & backwards compatibility

  test "Binding preserves 3-key digest/identity while reference_only: true produces a distinct digest and operation" do
    {:ok, legacy} = Binding.load(Elzoo.AiText.TestBinding)
    {:ok, explicit_false} = Binding.load(ExplicitFalseBinding)
    {:ok, ref_only} = Binding.load(RefOnlyBinding)

    assert legacy.operation == "generate"
    assert {:ok, ^legacy} = Binding.load(MapBinding)
    assert {:ok, ^legacy} = Binding.load(LegacyLastWinsBinding)
    assert explicit_false == legacy
    assert explicit_false.digest == legacy.digest
    refute Binding.reference_only?(Elzoo.AiText.TestBinding)
    refute Binding.reference_only?(legacy)

    assert ref_only.operation == "generate_reference_only"
    assert ref_only.digest != legacy.digest
    assert RefOnlyBinding.__ai_text_binding__() == %{reference_only: true}
    assert ExplicitFalseBinding.__ai_text_binding__() == %{reference_only: false}
    assert Binding.reference_only?(RefOnlyBinding)
    assert Binding.reference_only?(ref_only)

    # Legacy compiled module without __ai_text_binding__/0 stays valid for "generate"
    # only; forged/mismatched bindings fail closed.
    assert {:ok, legacy_loaded} = Binding.load(LegacyNoMetaBinding)
    refute Binding.reference_only?(legacy_loaded)
    assert {:error, :binding} = Binding.load(ForgedRefOnlyNoMetaBinding)
    assert {:error, :binding} = Binding.load(ForgedMismatchMetaBinding)
    refute Binding.reference_only?(ForgedMismatchMetaBinding)
    refute Binding.reference_only?(:not_a_binding)
  end

  test "use Elzoo.AiText.Binding rejects invalid compile-time options" do
    bad_opts = [
      [id: "b1", provider_account: "p:1", recovery_grace_ms: 1000, reference_only: "true"],
      [id: "b2", provider_account: "p:1", recovery_grace_ms: 1000, unknown: true],
      [
        id: "b3",
        provider_account: "p:1",
        recovery_grace_ms: 1000,
        reference_only: true,
        reference_only: false
      ],
      [id: "b4", provider_account: "p:1"]
    ]

    for {opts, i} <- Enum.with_index(bad_opts) do
      mod = Module.concat([Elzoo, AiTextReferenceOnlyTest, :"BadBinding#{i}"])

      assert_raise MatchError, fn ->
        Code.compile_quoted(
          quote do
            defmodule unquote(mod) do
              use Elzoo.AiText.Binding, unquote(opts)
            end
          end
        )
      end
    end
  end

  test "Config @enforce_keys stays 11 keys; struct!/2 callers get reference_only defaults" do
    {:ok, c} =
      AiText.configure(
        binding: Elzoo.AiText.TestBinding,
        tenant: "tenant-a",
        provider: Elzoo.AiText.TestProvider,
        credentials: fn -> {:ok, @secret} end,
        models: ["test-model"],
        sink: fn _, _ -> :ok end
      )

    enforced =
      Map.take(
        c,
        [:binding, :tenant, :provider, :provider_config, :credentials] ++
          [:models, :max_request_bytes, :max_output_tokens] ++
          [:receive_timeout_ms, :sink, :seal_key]
      )

    built = struct!(Config, enforced)
    assert built.reference_only == false
    assert built.staged_texts == nil
    assert built.host_scope == nil
  end

  ## 2. Configuration validation, Inspect redaction, and struct!/2 bypass defense

  test "configure/1 enforces Binding/Config reference_only match and staged_texts arity; Inspect redacts scope and Need" do
    staged = fn _, _ -> {:error, :not_found} end

    base = [
      binding: RefOnlyBinding,
      tenant: "tenant-a",
      provider: Elzoo.AiText.TestProvider,
      credentials: fn -> {:ok, @secret} end,
      models: ["test-model"],
      sink: fn _, _ -> :ok end
    ]

    # Valid reference_only: true config
    assert {:ok, c} =
             AiText.configure(
               base ++ [reference_only: true, staged_texts: staged, host_scope: @scope]
             )

    assert c.reference_only == true
    assert is_function(c.staged_texts, 2)
    assert c.host_scope == @scope

    inspected = inspect(c)
    refute inspected =~ inspect(staged)
    refute inspected =~ "space-secret-42"
    refute inspected =~ "circle-secret-7"
    refute inspected =~ @secret

    # Refused misconfigurations
    bad_configs = [
      # binding=true, reference_only omitted (defaults false)
      base ++ [staged_texts: staged],
      # binding=true, reference_only: false
      base ++ [reference_only: false, staged_texts: staged],
      # binding=false, reference_only: true
      Keyword.put(base, :binding, Elzoo.AiText.TestBinding) ++
        [reference_only: true, staged_texts: staged],
      # binding=true, reference_only: true, staged_texts omitted / nil / wrong arity
      base ++ [reference_only: true],
      base ++ [reference_only: true, staged_texts: nil],
      base ++ [reference_only: true, staged_texts: fn _ -> :ok end],
      base ++ [reference_only: true, staged_texts: :not_a_fun],
      # binding=false, staged_texts wrong arity
      Keyword.put(base, :binding, Elzoo.AiText.TestBinding) ++
        [staged_texts: fn _ -> :ok end],
      Keyword.put(base, :binding, Elzoo.AiText.TestBinding) ++ [staged_texts: :bad],
      # non-boolean reference_only
      base ++ [reference_only: "true", staged_texts: staged],
      base ++ [reference_only: nil, staged_texts: staged],
      base ++ [reference_only: 1, staged_texts: staged]
    ]

    for opts <- bad_configs do
      assert {:error, :configuration} = AiText.configure(opts), inspect(opts)
    end
  end

  test "struct!/2 bypasses of Binding/Config reference_only invariants fail closed in admission, check, and Adapter" do
    parent = self()
    key = :crypto.strong_rand_bytes(32)
    raw = "valid staged text"
    part = text_ref_part("ref-bypass", hmac_hex(key, raw))
    req = ref_request([part])
    {:ok, decoded, canonical} = Request.decode(Jason.encode!(req), reference_only: true)
    decl = staged_declaration(req, "bypass-1")

    cred_need = fn ->
      send(parent, :credential_read)
      {:ok, @secret}
    end

    staged = fn %{id: "ref-bypass", tenant: "tenant-a"}, _ ->
      {:ok, %{id: "ref-bypass", raw_bytes: raw, hmac_key: key, source: "intake/test"}}
    end

    valid_ref =
      ref_config(
        staged_texts: staged,
        credentials: cred_need,
        respond: fn _ ->
          send(parent, :provider_called)
          {:ok, {:raw, TestHelper.raw()}}
        end
      )

    {:ok, ref_desc} = Binding.load(RefOnlyBinding)
    {:ok, legacy_desc} = Binding.load(Elzoo.AiText.TestBinding)

    forged_cases = [
      # Downgrade RefOnlyBinding to reference_only: false
      {%{valid_ref | reference_only: false}, ref_desc.digest},
      # Upgrade legacy TestBinding to reference_only: true
      {%{valid_ref | binding: Elzoo.AiText.TestBinding, reference_only: true}, legacy_desc.digest},
      # Drop staged_texts while reference_only: true
      {%{valid_ref | staged_texts: nil}, ref_desc.digest},
      # Non-boolean reference_only
      {%{valid_ref | reference_only: :yes}, ref_desc.digest}
    ]

    for {forged, digest} <- forged_cases do
      assert {:error, :declaration} = AiText.admission(forged, decl)
      assert {:error, :invalid_request} = AiText.check(forged, decoded)

      assert {:error, :adapter_error, :ai_text} =
               Adapter.send_effect(%{
                 context: forged,
                 binding: digest,
                 key: "k-bypass",
                 attempt_id: "att-1",
                 arguments: canonical
               })
    end

    # Forged non-integer max_request_bytes rejected in check/2
    assert {:error, :invalid_request} =
             AiText.check(%{valid_ref | max_request_bytes: nil}, decoded)

    # Cross-binding digest mismatch in Adapter.send_effect/1
    assert {:error, :adapter_error, :ai_text} =
             Adapter.send_effect(%{
               context: valid_ref,
               binding: legacy_desc.digest,
               key: "k-cross",
               attempt_id: "att-1",
               arguments: canonical
             })

    refute_received :credential_read
    refute_received :provider_called
  end

  test "replayed generate admission rejects staged text before lookup even with a configured Need" do
    parent = self()
    key = :crypto.strong_rand_bytes(32)

    staged = fn %{id: id}, _ ->
      send(parent, :staged_lookup)
      {:ok, %{id: id, raw_bytes: "available", hmac_key: key, source: "input"}}
    end

    req = ref_request([text_ref_part("transient", hmac_hex(key, "available"))])
    decl = Conformance.declaration(req, "replay", 10_000)
    assert decl["operation"] == "generate"

    for config <- [
          ref_config(staged_texts: staged),
          ref_config(reference_only: false, binding: Elzoo.AiText.TestBinding, staged_texts: staged)
        ] do
      for deadline <- [10_000, 20_000] do
        assert {:error, {:refused, :unsupported_feature}} =
                 AiText.admission(config, put_in(decl, ["command", "deadline_unix_ms"], deadline))
      end

      refute_received :staged_lookup
      assert {:ok, _} = admit(config, req, "opt-in")
      assert_received :staged_lookup
    end
  end

  ## 3. Refusal tests under reference_only: true & system prompt cap

  test "reference_only: true refuses inline user, user text part, assistant, and tool_result with :inline_text_forbidden before any Need" do
    parent = self()
    key = :crypto.strong_rand_bytes(32)
    ref_part = text_ref_part("ref-1", hmac_hex(key, "hello"))

    img_part = %{
      "type" => "image",
      "artifact" => %{"id" => "img-1", "version" => 1},
      "media_type" => "image/png"
    }

    c =
      ref_config(
        provider: Elzoo.AiText.TestProviderImages,
        artifacts: fn _ ->
          send(parent, :artifact_need_called)
          {:error, :not_found}
        end,
        credentials: fn ->
          send(parent, :credential_read)
          {:ok, @secret}
        end,
        staged_texts: fn _, _ ->
          send(parent, :staged_need_called)
          {:error, :not_found}
        end
      )

    tool = %{"name" => "echo", "description" => "Echo", "input_schema" => %{}}

    for request <- [
          ref_request([img_part]),
          ref_request([ref_part, img_part]),
          ref_request([ref_part], %{"tools" => [tool]}),
          ref_request([ref_part], %{"tool_choice" => %{"type" => "any"}})
        ] do
      bytes = Jason.encode!(request)
      assert {:error, :unsupported_feature} = Request.decode(bytes, reference_only: true)
      assert {:ok, decoded, _} = Request.decode(bytes)
      assert {:error, :unsupported_feature} = AiText.check(c, decoded)
      assert {:error, {:refused, :unsupported_feature}} = admit(c, request, "disallowed")
    end

    forbidden_messages = [
      [%{"role" => "user", "text" => "inline user text"}],
      [%{"role" => "user", "text" => ""}],
      [%{"role" => "system", "text" => "ok"}, %{"role" => "user", "text" => "inline"}],
      [%{"role" => "user", "parts" => [%{"type" => "text", "text" => "inline part only"}]}],
      [
        %{
          "role" => "user",
          "parts" => [%{"type" => "text", "text" => "inline + ref"}, ref_part]
        }
      ],
      [
        %{
          "role" => "user",
          "parts" => [%{"type" => "text", "text" => "inline + img"}, img_part]
        }
      ],
      [%{"role" => "assistant", "text" => "prior assistant reply"}],
      [
        %{
          "role" => "assistant",
          "text" => "",
          "tool_calls" => [%{"id" => "tc-1", "name" => "echo", "arguments" => %{"a" => 1}}]
        }
      ],
      [%{"role" => "tool_result", "tool_use_id" => "tc-1", "text" => "tool output"}],
      # Oversized system prompt + inline user text still classifies inline text first
      [
        %{"role" => "system", "text" => String.duplicate("s", 5_000)},
        %{"role" => "user", "text" => "inline"}
      ]
    ]

    for {msgs, i} <- Enum.with_index(forbidden_messages) do
      req = %{
        "version" => 1,
        "model" => "test-model",
        "messages" => msgs,
        "max_output_tokens" => 64
      }

      assert {:error, :inline_text_forbidden} =
               Request.decode(Jason.encode!(req), reference_only: true),
             "decode case #{i}: #{inspect(msgs)}"

      assert {:error, {:refused, :inline_text_forbidden}} = admit(c, req, "forbid-#{i}"),
             "admit case #{i}: #{inspect(msgs)}"
    end

    # Direct AiText.check/2 also enforces validate_reference_only/1 even if decoded without option
    inline_req = %{
      "version" => 1,
      "model" => "test-model",
      "messages" => [%{"role" => "user", "text" => "bypass decode"}],
      "max_output_tokens" => 64
    }

    {:ok, decoded_inline, forbidden_bytes} = Request.decode(Jason.encode!(inline_req))
    {:ok, binding} = Binding.load(c.binding)

    assert {:error, :adapter_error, :ai_text} =
             Adapter.send_effect(%{
               context: c,
               binding: binding.digest,
               key: "forbidden",
               attempt_id: "att-1",
               arguments: forbidden_bytes
             })

    assert {:error, :inline_text_forbidden} = AiText.check(c, decoded_inline)

    # Direct synthetic map with both :parts and :text refused
    forged_msg = %{
      decoded_inline
      | messages: [
          %{
            role: :user,
            text: "sneaky",
            parts: [%{type: :text_ref, id: "ref-1", hmac_sha256: hmac_hex(key, "x"), max_bytes: 64}]
          }
        ]
    }

    assert {:error, :inline_text_forbidden} = AiText.check(c, forged_msg)

    {:ok, decoded, _} = Request.decode(Jason.encode!(ref_request([ref_part])))
    extra = put_in(decoded, [:messages, Access.at(1), :parts, Access.at(0), :text], "inline")
    assert {:error, :invalid_request} = AiText.check(c, extra)

    refute_received :staged_need_called
    refute_received :artifact_need_called
    refute_received :credential_read
    assert calls() == 0
  end

  test "reference_only: true bounds total system prompt bytes across all system messages to 4,096" do
    key = :crypto.strong_rand_bytes(32)
    raw = "ok"
    part = text_ref_part("sys-ref", hmac_hex(key, raw))

    c =
      ref_config(
        staged_texts: fn %{id: "sys-ref", tenant: "tenant-a"}, @scope ->
          {:ok, %{id: "sys-ref", raw_bytes: raw, hmac_key: key, source: "intake/msg"}}
        end
      )

    # Exact 4,096 bytes in a single system message -> admitted
    req_4096 = %{
      "version" => 1,
      "model" => "test-model",
      "messages" => [
        %{"role" => "system", "text" => String.duplicate("s", 4_096)},
        %{"role" => "user", "parts" => [part]}
      ],
      "max_output_tokens" => 64
    }

    assert {:ok, _} = admit(c, req_4096, "sys-4096")

    # 4,097 bytes in a single system message -> refused :too_large
    req_4097 = put_in(req_4096, ["messages", Access.at(0), "text"], String.duplicate("s", 4_097))
    assert {:error, :too_large} = Request.decode(Jason.encode!(req_4097), reference_only: true)
    assert {:error, {:refused, :too_large}} = admit(c, req_4097, "sys-4097")

    # Two system messages summing to exact 4,096 -> admitted
    req_split_ok = %{
      "version" => 1,
      "model" => "test-model",
      "messages" => [
        %{"role" => "system", "text" => String.duplicate("a", 2_048)},
        %{"role" => "system", "text" => String.duplicate("b", 2_048)},
        %{"role" => "user", "parts" => [part]}
      ],
      "max_output_tokens" => 64
    }

    assert {:ok, _} = admit(c, req_split_ok, "sys-split-ok")

    # Multi-system bypass attempt (2,049 + 2,048 = 4,097) -> refused :too_large
    req_split_over = %{
      "version" => 1,
      "model" => "test-model",
      "messages" => [
        %{"role" => "system", "text" => String.duplicate("a", 2_049)},
        %{"role" => "system", "text" => String.duplicate("b", 2_048)},
        %{"role" => "user", "parts" => [part]}
      ],
      "max_output_tokens" => 64
    }

    assert {:error, :too_large} =
             Request.decode(Jason.encode!(req_split_over), reference_only: true)

    assert {:error, {:refused, :too_large}} = admit(c, req_split_over, "sys-split-over")
  end

  ## 4. Malformed text_ref parts, count caps, and legacy staged_texts: nil refusal

  test "Request.decode validates text_ref schema, id, hex64, max_bytes, count cap, and decode options" do
    valid_hmac = String.duplicate("a", 64)
    valid_part = text_ref_part("intake:circle-1:item_01.v1", valid_hmac, 4_096)

    decode = fn parts ->
      Request.decode(Jason.encode!(ref_request(parts)))
    end

    # Valid boundary id (128 bytes) and max_bytes (1 and 4_096)
    id_128 = String.duplicate("x", 128)
    assert {:ok, r, _} = decode.([text_ref_part(id_128, valid_hmac, 1)])
    assert [_, %{role: :user, parts: [%{type: :text_ref, id: ^id_128, max_bytes: 1}]}] = r.messages

    # Invalid parts
    invalid_parts = [
      # Bad ids
      text_ref_part("", valid_hmac),
      text_ref_part(String.duplicate("x", 129), valid_hmac),
      text_ref_part(".", valid_hmac),
      text_ref_part("..", valid_hmac),
      text_ref_part("a..b", valid_hmac),
      text_ref_part("a/../b", valid_hmac),
      text_ref_part("a/b", valid_hmac),
      text_ref_part("has space", valid_hmac),
      text_ref_part("has\nnewline", valid_hmac),
      text_ref_part("has\0null", valid_hmac),
      text_ref_part(123, valid_hmac),
      # Bad hmac_sha256
      text_ref_part("ok-id", String.duplicate("A", 64)),
      text_ref_part("ok-id", String.duplicate("a", 63)),
      text_ref_part("ok-id", String.duplicate("a", 65)),
      text_ref_part("ok-id", String.duplicate("g", 64)),
      text_ref_part("ok-id", String.duplicate("a", 63) <> "\n"),
      text_ref_part("ok-id", 42),
      # Bad max_bytes
      text_ref_part("ok-id", valid_hmac, 0),
      text_ref_part("ok-id", valid_hmac, -1),
      text_ref_part("ok-id", valid_hmac, 4_097),
      text_ref_part("ok-id", valid_hmac, 4096.0),
      text_ref_part("ok-id", valid_hmac, "4096"),
      text_ref_part("ok-id", valid_hmac, nil),
      # Missing / extra keys on part or staging
      Map.put(valid_part, "extra", 1),
      Map.delete(valid_part, "staging"),
      %{"type" => "text_ref", "staging" => "not-a-map"},
      put_in(valid_part, ["staging", "extra"], 1),
      update_in(valid_part, ["staging"], &Map.delete(&1, "id")),
      update_in(valid_part, ["staging"], &Map.delete(&1, "hmac_sha256")),
      update_in(valid_part, ["staging"], &Map.delete(&1, "max_bytes"))
    ]

    for bad <- invalid_parts do
      assert {:error, :invalid_request} = decode.([bad]), inspect(bad)
    end

    # Legacy text-only parts stays :invalid_request when reference_only: false
    assert {:error, :invalid_request} = decode.([%{"type" => "text", "text" => "only text"}])

    # Max 8 text_refs accepted; 9th refused :too_large
    assert {:ok, _, _} = decode.(Enum.map(1..8, &text_ref_part("ref-#{&1}", valid_hmac)))
    assert {:error, :too_large} = decode.(Enum.map(1..9, &text_ref_part("ref-#{&1}", valid_hmac)))

    # Bad Request.decode opts refused
    raw_json = Jason.encode!(ref_request([valid_part]))
    assert {:error, :invalid_request} = Request.decode(raw_json, unknown: true)
    assert {:error, :invalid_request} = Request.decode(raw_json, reference_only: :yes)

    assert {:error, :invalid_request} =
             Request.decode(raw_json, reference_only: true, reference_only: false)

    assert {:error, :invalid_request} = Request.decode(raw_json, [1, 2])
    assert {:error, :invalid_request} = Request.decode(raw_json, 65_536, unknown: true)

    # text_ref without staged_texts Need on legacy Config -> :unsupported_feature
    {:ok, legacy_cfg} =
      AiText.configure(
        binding: Elzoo.AiText.TestBinding,
        tenant: "tenant-a",
        provider: Elzoo.AiText.TestProvider,
        credentials: fn -> {:ok, @secret} end,
        models: ["test-model"],
        sink: fn _, _ -> :ok end
      )

    assert {:error, {:refused, :unsupported_feature}} =
             admit(legacy_cfg, ref_request([valid_part]), "no-staged-need")
  end

  ## 5. Keyed-HMAC Canary Test

  test "keyed-HMAC canary: zero raw text, hmac_key, rendered wrapper, or plain SHA-256(short_reply) enters EffectIntent",
       ctx do
    parent = self()

    for {short_reply, idx} <- Enum.with_index(["siap", "yes", "ok"]) do
      hmac_key = :crypto.strong_rand_bytes(32)
      ref_id = "canary-ref-#{idx}"
      source = "intake/channel-01/msg-#{idx}"
      expected_hmac = hmac_hex(hmac_key, short_reply)

      plain_sha_raw = :crypto.hash(:sha256, short_reply)
      plain_sha_lower = Base.encode16(plain_sha_raw, case: :lower)
      plain_sha_upper = Base.encode16(plain_sha_raw, case: :upper)
      key_lower = Base.encode16(hmac_key, case: :lower)
      key_upper = Base.encode16(hmac_key, case: :upper)
      key_b64 = Base.encode64(hmac_key)

      {:ok, marked} =
        Elzoo.UntrustedContent.decode(%{
          "schema_id" => "elzoo.untrusted-content.marked",
          "schema_version" => 1,
          "sources" => [source],
          "trust" => "untrusted",
          "max_bytes" => 4_096,
          "content" => short_reply
        })

      {:ok, expected_rendered} = Elzoo.UntrustedContent.render(marked)
      assert byte_size(expected_rendered) <= 4_608

      staging_store =
        start_supervised!(
          {Agent,
           fn ->
             %{
               ref_id => %{
                 id: ref_id,
                 raw_bytes: short_reply,
                 hmac_key: hmac_key,
                 source: source
               }
             }
           end},
          id: make_ref()
        )

      c =
        ref_config(
          staged_texts: fn %{id: lookup_id} = req_ref, scope ->
            send(parent, {:staged_lookup, req_ref, scope})

            case Agent.get(staging_store, &Map.fetch(&1, lookup_id)) do
              {:ok, entry} -> {:ok, entry}
              :error -> {:error, :not_found}
            end
          end,
          respond: fn sent_request ->
            send(parent, {:provider_saw, sent_request})
            {:ok, {:raw, TestHelper.raw("{\"confirmed\":true}")}}
          end
        )

      req = ref_request([text_ref_part(ref_id, expected_hmac, 4_096)])
      {:ok, admission} = admit(c, req, "canary-#{idx}")

      # Admission called staged_texts with exact ref and host_scope, and identity
      # carries operation "generate_reference_only".
      assert_received {:staged_lookup, %{id: ^ref_id, tenant: "tenant-a"}, @scope}

      assert admission.identity == [
               "tenant-a",
               "test:account",
               "ai-text-test",
               "generate_reference_only",
               "canary-#{idx}"
             ]

      {pid, memory, host} = start_owner(c, admission, ctx)
      {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      status = settled(pid)
      intent_key = admission.key
      assert_receive {AiText, ^intent_key, {:outcome, _, {:completed, body}}}, 2000
      assert {:Confirmed, 1} = status.phase
      assert body.content == "{\"confirmed\":true}"

      # Dispatch called staged_texts again with exact ref and host_scope
      assert_received {:staged_lookup, %{id: ^ref_id, tenant: "tenant-a"}, @scope}

      # Provider received collapsed plain user text containing UntrustedContent render
      assert_received {:provider_saw, sent_request}

      assert [
               %{role: :system, text: "Extract structured fields from untrusted input."},
               %{role: :user, text: ^expected_rendered}
             ] = sent_request.messages

      assert calls() == 1

      # Inspect every durable surface: arguments, intent Memory log, host Memory log,
      # EffectIntent GenServer state, status, and Config inspect.
      intent_log_state = :sys.get_state(memory)
      host_log_state = :sys.get_state(host)
      owner_state = :sys.get_state(pid)

      durable_dump =
        inspect(
          {admission.arguments, intent_log_state, host_log_state, owner_state, status, c},
          limit: :infinity,
          printable_limit: :infinity
        )

      durable_bin =
        :erlang.term_to_binary({admission.arguments, intent_log_state, host_log_state, owner_state})

      # 1. Keyed HMAC IS stored in canonical arguments
      assert admission.arguments =~ expected_hmac
      assert admission.arguments =~ ref_id

      # 2. ZERO plain unkeyed SHA-256(short_reply) in any durable surface
      refute durable_dump =~ plain_sha_lower
      refute :binary.match(durable_bin, binary_part(plain_sha_lower, 0, 32)) != :nomatch
      refute durable_dump =~ plain_sha_upper
      refute :binary.match(durable_bin, plain_sha_raw) != :nomatch
      refute :binary.match(durable_bin, plain_sha_lower) != :nomatch

      # 3. ZERO hmac_key in any durable surface or inspect
      refute durable_dump =~ key_lower
      refute durable_dump =~ key_upper
      refute durable_dump =~ key_b64
      refute :binary.match(durable_bin, hmac_key) != :nomatch

      # 4. ZERO rendered UntrustedContent wrapper in durable state
      refute durable_dump =~ "<<<untrusted-content"
      refute :binary.match(durable_bin, "<<<untrusted-content") != :nomatch

      # 5. ZERO raw reply bytes in arguments (and for distinct reply "siap", across all durable bytes)
      refute admission.arguments =~ "\"#{short_reply}\""

      if short_reply == "siap" do
        refute durable_dump =~ short_reply
        refute :binary.match(durable_bin, short_reply) != :nomatch
      end
    end
  end

  ## 6. Resolution failures at admission AND dispatch (attested no-send before credentials)

  test "resolution failures refuse locally at admission and become attested no-send :input_unavailable at dispatch before credentials and provider",
       ctx do
    parent = self()
    hmac_key = :crypto.strong_rand_bytes(32)
    other_key = :crypto.strong_rand_bytes(32)
    ref_id = "revokable-ref"
    valid_raw = "hello world"
    valid_hmac = hmac_hex(hmac_key, valid_raw)

    valid_answer =
      {:ok, %{id: ref_id, raw_bytes: valid_raw, hmac_key: hmac_key, source: "intake/ok"}}

    invalid_utf8 = <<0xFF, 0xFE>>
    empty_hmac = hmac_hex(hmac_key, "")
    invalid_utf8_hmac = hmac_hex(hmac_key, invalid_utf8)

    # First check admission-time refusal classification for every failure mode
    admission_cases = [
      # {request_hmac, max_bytes, staged_callback, expected_admission_reason}
      {valid_hmac, 4_096,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: "tampered", hmac_key: hmac_key, source: "intake/ok"}}
       end, :input_unavailable},
      {valid_hmac, 4_096,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: valid_raw, hmac_key: other_key, source: "intake/ok"}}
       end, :input_unavailable},
      {valid_hmac, 4_096,
       fn _, _ ->
         {:ok, %{id: "other-id", raw_bytes: valid_raw, hmac_key: hmac_key, source: "intake/ok"}}
       end, :input_unavailable},
      {valid_hmac, 4_096,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: valid_raw, hmac_key: <<1::128>>, source: "intake/ok"}}
       end, :input_unavailable},
      {valid_hmac, 4_096,
       fn _, _ ->
         {:ok,
          %{
            id: ref_id,
            raw_bytes: valid_raw,
            hmac_key: :crypto.strong_rand_bytes(31),
            source: "intake/ok"
          }}
       end, :input_unavailable},
      {valid_hmac, 4_096,
       fn _, _ ->
         {:ok,
          %{
            id: ref_id,
            raw_bytes: valid_raw,
            hmac_key: :crypto.strong_rand_bytes(33),
            source: "intake/ok"
          }}
       end, :input_unavailable},
      {valid_hmac, 4_096, fn _, _ -> {:error, :not_found} end, :input_unavailable},
      # Oversized (> per-part max_bytes=10): wrong HMAC stays :input_unavailable (no length oracle),
      # while valid HMAC > part.max_bytes returns :too_large; fixed > 4_096 ceiling is checked before hashing.
      {valid_hmac, 10,
       fn _, _ ->
         {:ok,
          %{
            id: ref_id,
            raw_bytes: String.duplicate("a", 11),
            hmac_key: hmac_key,
            source: "intake/ok"
          }}
       end, :input_unavailable},
      {hmac_hex(hmac_key, String.duplicate("a", 11)), 10,
       fn _, _ ->
         {:ok,
          %{
            id: ref_id,
            raw_bytes: String.duplicate("a", 11),
            hmac_key: hmac_key,
            source: "intake/ok"
          }}
       end, :too_large},
      {valid_hmac, 4_096,
       fn _, _ ->
         {:ok,
          %{
            id: ref_id,
            raw_bytes: String.duplicate("a", 4_097),
            hmac_key: hmac_key,
            source: "intake/ok"
          }}
       end, :too_large},
      # Empty / invalid UTF-8 with VALID HMAC -> :invalid_request at admission
      {empty_hmac, 4_096,
       fn _, _ -> {:ok, %{id: ref_id, raw_bytes: "", hmac_key: hmac_key, source: "intake/ok"}} end,
       :invalid_request},
      {invalid_utf8_hmac, 4_096,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: invalid_utf8, hmac_key: hmac_key, source: "intake/ok"}}
       end, :invalid_request},
      # Tampered empty / invalid UTF-8 with WRONG HMAC -> :input_unavailable
      {valid_hmac, 4_096,
       fn _, _ -> {:ok, %{id: ref_id, raw_bytes: "", hmac_key: hmac_key, source: "intake/ok"}} end,
       :input_unavailable},
      {valid_hmac, 4_096,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: invalid_utf8, hmac_key: hmac_key, source: "intake/ok"}}
       end, :input_unavailable},
      # Invalid UntrustedContent sources -> :input_unavailable
      {valid_hmac, 4_096,
       fn _, _ -> {:ok, %{id: ref_id, raw_bytes: valid_raw, hmac_key: hmac_key, source: ""}} end,
       :input_unavailable},
      {valid_hmac, 4_096,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: valid_raw, hmac_key: hmac_key, source: "bad source"}}
       end, :input_unavailable},
      {valid_hmac, 4_096,
       fn _, _ -> {:ok, %{id: ref_id, raw_bytes: valid_raw, hmac_key: hmac_key, source: "a,b"}} end,
       :input_unavailable},
      {valid_hmac, 4_096,
       fn _, _ ->
         {:ok,
          %{
            id: ref_id,
            raw_bytes: valid_raw,
            hmac_key: hmac_key,
            source: String.duplicate("s", 257)
          }}
       end, :input_unavailable},
      # Spoofed internal with-tag tuples -> :input_unavailable
      {valid_hmac, 4_096, fn _, _ -> {:bounds, false} end, :input_unavailable},
      {valid_hmac, 4_096, fn _, _ -> {:valid_text, false} end, :input_unavailable},
      {valid_hmac, 4_096, fn _, _ -> {:rendered_bounds, false} end, :input_unavailable},
      # Crashing / throwing / exiting callback -> :input_unavailable without leaking raw/key
      {valid_hmac, 4_096, fn _, _ -> raise "secret #{valid_raw} #{Base.encode16(hmac_key)}" end,
       :input_unavailable},
      {valid_hmac, 4_096, fn _, _ -> throw({valid_raw, hmac_key}) end, :input_unavailable},
      {valid_hmac, 4_096, fn _, _ -> exit({valid_raw, hmac_key}) end, :input_unavailable}
    ]

    for {{req_hmac, max_bytes, cb, expected}, idx} <- Enum.with_index(admission_cases) do
      c =
        ref_config(
          staged_texts: cb,
          credentials: fn ->
            send(parent, :credential_read)
            {:ok, @secret}
          end
        )

      req = ref_request([text_ref_part(ref_id, req_hmac, max_bytes)])

      assert {:error, {:refused, ^expected}} = admit(c, req, "adm-fail-#{idx}"),
             "admission case #{idx} expected #{expected}"
    end

    refute_received :credential_read
    assert calls() == 0

    # Now test EVERY failure mode at DISPATCH (valid at admission, mutated/revoked before :dispatch).
    # Every single one must become attested no-send :input_unavailable BEFORE credential read and provider call!
    dispatch_mutations = [
      {:spoofed_bounds, fn _, _ -> {:bounds, false} end},
      {:spoofed_text, fn _, _ -> {:valid_text, false} end},
      {:spoofed_render, fn _, _ -> {:rendered_bounds, false} end},
      {:tampered_bytes,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: "mutated", hmac_key: hmac_key, source: "intake/ok"}}
       end},
      {:wrong_key,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: valid_raw, hmac_key: other_key, source: "intake/ok"}}
       end},
      {:mismatched_id,
       fn _, _ ->
         {:ok, %{id: "wrong-id", raw_bytes: valid_raw, hmac_key: hmac_key, source: "intake/ok"}}
       end},
      {:wrong_key_len,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: valid_raw, hmac_key: <<0::128>>, source: "intake/ok"}}
       end},
      {:revoked_not_found, fn _, _ -> {:error, :not_found} end},
      {:oversized_after_admit,
       fn _, _ ->
         {:ok,
          %{
            id: ref_id,
            raw_bytes: String.duplicate("x", 4_097),
            hmac_key: hmac_key,
            source: "intake/ok"
          }}
       end},
      {:empty_after_admit,
       fn _, _ -> {:ok, %{id: ref_id, raw_bytes: "", hmac_key: hmac_key, source: "intake/ok"}} end},
      {:invalid_utf8_after_admit,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: invalid_utf8, hmac_key: hmac_key, source: "intake/ok"}}
       end},
      {:bad_source_after_admit,
       fn _, _ ->
         {:ok, %{id: ref_id, raw_bytes: valid_raw, hmac_key: hmac_key, source: "bad source"}}
       end},
      {:raise_at_dispatch, fn _, _ -> raise "boom #{valid_raw} #{Base.encode16(hmac_key)}" end},
      {:throw_at_dispatch, fn _, _ -> throw({valid_raw, hmac_key}) end},
      {:exit_at_dispatch, fn _, _ -> exit({valid_raw, hmac_key}) end}
    ]

    for {label, mutated_cb} <- dispatch_mutations do
      agent = start_supervised!({Agent, fn -> fn _, _ -> valid_answer end end}, id: make_ref())

      c =
        ref_config(
          staged_texts: fn ref_map, scope -> Agent.get(agent, & &1).(ref_map, scope) end,
          credentials: fn ->
            send(parent, {:credential_read, label})
            {:ok, @secret}
          end,
          respond: fn _ ->
            send(parent, {:provider_called, label})
            {:ok, {:raw, TestHelper.raw("recovered")}}
          end
        )

      req = ref_request([text_ref_part(ref_id, valid_hmac, 4_096)])
      {:ok, admission} = admit(c, req, "disp-#{label}")
      {pid, _memory, _host} = start_owner(c, admission, ctx)

      # Mutate/revoke staging strictly between admission and dispatch
      Agent.update(agent, fn _ -> mutated_cb end)

      {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      status = settled(pid)
      key = admission.key

      assert_receive {AiText, ^key,
                      {:outcome, _, {:refused, :input_unavailable, %{retry_after: nil}}}},
                     2000

      refute_received {:credential_read, ^label}
      refute_received {:provider_called, ^label}
      assert calls() == 0
      refute match?({:Confirmed, _}, status.phase)

      # Ensure no leaked raw/key in status or owner state
      dumped = inspect({status, :sys.get_state(pid)}, limit: :infinity, printable_limit: :infinity)
      refute dumped =~ valid_raw
      refute dumped =~ Base.encode16(hmac_key, case: :lower)

      # Attested no-send permits :rearm; restoring valid staging lets retry succeed!
      assert {:ok, _} = Intent.advance(pid, :rearm)

      if label == :revoked_not_found do
        Agent.update(agent, fn _ -> fn _, _ -> valid_answer end end)
        {:ok, :dispatched} = Intent.advance(pid, :dispatch)
        recovered_status = settled(pid)
        assert_receive {AiText, ^key, {:outcome, _, {:completed, body}}}, 2000
        assert {:Confirmed, 2} = recovered_status.phase
        assert body.content == "recovered"
        assert_received {:credential_read, ^label}
        assert_received {:provider_called, ^label}
        assert calls() == 1
      end
    end
  end

  ## 7. Boundary, multi-text_ref, mixed image+text_ref, legacy+staged_texts, and resolved byte cap

  test "exact 4,096 B raw + 256 B source renders to 4,506 B (<= 4,608 B) and succeeds end-to-end",
       ctx do
    parent = self()
    key = :crypto.strong_rand_bytes(32)
    raw_4096 = String.duplicate("z", 4_096)
    src_256 = String.duplicate("s", 256)
    hmac = hmac_hex(key, raw_4096)

    c =
      ref_config(
        staged_texts: fn %{id: "max-ref", tenant: "tenant-a"}, @scope ->
          {:ok, %{id: "max-ref", raw_bytes: raw_4096, hmac_key: key, source: src_256}}
        end,
        respond: fn sent ->
          send(parent, {:sent_max, sent})
          {:ok, {:raw, TestHelper.raw("done")}}
        end
      )

    req = ref_request([text_ref_part("max-ref", hmac, 4_096)])
    {:ok, admission} = admit(c, req, "max-4096")
    {pid, _memory, _host} = start_owner(c, admission, ctx)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    status = settled(pid)
    intent_key = admission.key
    assert_receive {AiText, ^intent_key, {:outcome, _, {:completed, _}}}, 2000
    assert {:Confirmed, 1} = status.phase

    assert_received {:sent_max, sent}
    [_, %{role: :user, text: rendered}] = sent.messages
    assert byte_size(rendered) == 4_506
    assert byte_size(rendered) <= 4_608
    assert calls() == 1
  end

  test "multi-text_ref collapses to plain user text; legacy mixed [image, text_ref] keeps parts; legacy mode supports staged_texts",
       ctx do
    parent = self()
    k1 = :crypto.strong_rand_bytes(32)
    k2 = :crypto.strong_rand_bytes(32)
    r1 = "first note"
    r2 = "second note"

    store = %{
      "ref-1" => {:ok, %{id: "ref-1", raw_bytes: r1, hmac_key: k1, source: "intake/1"}},
      "ref-2" => {:ok, %{id: "ref-2", raw_bytes: r2, hmac_key: k2, source: "intake/2"}}
    }

    staged = fn %{id: id, tenant: "tenant-a"}, _ -> Map.get(store, id, {:error, :not_found}) end

    # A. Multi-text_ref on text-only provider collapses to %{role: :user, text: ...}
    c_multi =
      ref_config(
        staged_texts: staged,
        respond: fn sent ->
          send(parent, {:sent_multi, sent})
          {:ok, {:raw, TestHelper.raw("multi-ok")}}
        end
      )

    req_multi =
      ref_request([
        text_ref_part("ref-1", hmac_hex(k1, r1)),
        text_ref_part("ref-2", hmac_hex(k2, r2))
      ])

    {:ok, a_multi} = admit(c_multi, req_multi, "multi-1")
    {pid_m, _, _} = start_owner(c_multi, a_multi, ctx)
    {:ok, :dispatched} = Intent.advance(pid_m, :dispatch)
    assert {:Confirmed, 1} = settled(pid_m).phase
    key_m = a_multi.key
    assert_receive {AiText, ^key_m, {:outcome, _, {:completed, _}}}, 2000
    assert_received {:sent_multi, sent_multi}
    assert [%{role: :system}, %{role: :user, text: joined}] = sent_multi.messages
    assert joined =~ "first note"
    assert joined =~ "second note"
    assert joined =~ "<<<end untrusted-content"
    assert calls() == 1

    # B. Mixed [image, text_ref] under reference_only: false on image-capable provider keeps :parts
    png = Conformance.image()
    png_hash = :crypto.hash(:sha256, <<1, png::binary>>) |> Base.encode16(case: :lower)

    artifacts = fn %{artifact_id: "img-mix", version: 1} ->
      {:ok,
       %{
         record: %{
           artifact_id: "img-mix",
           version: 1,
           size_bytes: byte_size(png),
           hash_format: 1,
           sha256: png_hash,
           media_type: "image/png"
         },
         bytes: png
       }}
    end

    c_mix =
      ref_config(
        binding: Elzoo.AiText.TestBinding,
        reference_only: false,
        provider: Elzoo.AiText.TestProviderImages,
        artifacts: artifacts,
        staged_texts: staged,
        respond: fn sent ->
          send(parent, {:sent_mix, sent})
          {:ok, {:raw, TestHelper.raw("mix-ok")}}
        end
      )

    req_mix =
      ref_request([
        %{
          "type" => "image",
          "artifact" => %{"id" => "img-mix", "version" => 1},
          "media_type" => "image/png"
        },
        text_ref_part("ref-1", hmac_hex(k1, r1))
      ])

    {:ok, a_mix} = admit(c_mix, req_mix, "mix-1")
    {pid_mix, _, _} = start_owner(c_mix, a_mix, ctx)
    {:ok, :dispatched} = Intent.advance(pid_mix, :dispatch)
    assert {:Confirmed, 1} = settled(pid_mix).phase
    key_mix = a_mix.key
    assert_receive {AiText, ^key_mix, {:outcome, _, {:completed, _}}}, 2000
    assert_received {:sent_mix, sent_mix}

    assert [
             %{role: :system},
             %{
               role: :user,
               parts: [
                 %{type: :image, media_type: "image/png", bytes: ^png},
                 %{type: :text, text: rendered_mix}
               ]
             }
           ] = sent_mix.messages

    assert rendered_mix =~ "<<<untrusted-content"
    assert rendered_mix =~ "first note"
    assert calls() == 1

    # C. Legacy reference_only: false with staged_texts allows inline text + text_ref together
    c_legacy =
      ref_config(
        binding: Elzoo.AiText.TestBinding,
        reference_only: false,
        staged_texts: staged,
        respond: fn sent ->
          send(parent, {:sent_legacy, sent})
          {:ok, {:raw, TestHelper.raw("legacy-ok")}}
        end
      )

    req_legacy =
      ref_request([
        %{"type" => "text", "text" => "Prefix:"},
        text_ref_part("ref-1", hmac_hex(k1, r1))
      ])

    {:ok, a_leg} = admit(c_legacy, req_legacy, "leg-1")
    {pid_leg, _, _} = start_owner(c_legacy, a_leg, ctx)
    {:ok, :dispatched} = Intent.advance(pid_leg, :dispatch)
    assert {:Confirmed, 1} = settled(pid_leg).phase
    key_leg = a_leg.key
    assert_receive {AiText, ^key_leg, {:outcome, _, {:completed, _}}}, 2000
    assert_received {:sent_legacy, sent_leg}
    assert [%{role: :system}, %{role: :user, text: legacy_joined}] = sent_leg.messages
    assert String.starts_with?(legacy_joined, "Prefix:\n\n<<<untrusted-content")
    assert calls() == 1
  end

  test "total resolved text bytes exceeding max_request_bytes is refused :too_large at admission" do
    key = :crypto.strong_rand_bytes(32)
    raw = String.duplicate("a", 2_000)
    hmac = hmac_hex(key, raw)

    c =
      ref_config(
        max_request_bytes: 2_000,
        staged_texts: fn %{id: "cap-ref", tenant: "tenant-a"}, @scope ->
          {:ok, %{id: "cap-ref", raw_bytes: raw, hmac_key: key, source: "intake/cap"}}
        end
      )

    req = ref_request([text_ref_part("cap-ref", hmac, 4_096)])
    assert {:error, {:refused, :too_large}} = admit(c, req, "cap-1")
  end
end
