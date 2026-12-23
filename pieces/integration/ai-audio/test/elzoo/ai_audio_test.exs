# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/ai_audio_test_helper.exs", __DIR__)

defmodule Elzoo.AiAudioTest do
  use ExUnit.Case, async: true
  import Elzoo.AiAudio.Fixtures
  alias Elzoo.AiAudio
  alias Elzoo.AiAudio.{Adapter, Binding, Conformance, Outcome, Request, Retry, Sink}
  alias Elzoo.DurableLog.Memory
  alias Elzoo.EffectIntent, as: Intent
  alias Elzoo.EffectIntent.StoreHost

  defmodule Bound do
    use Elzoo.AiAudio.Binding, id: "voice", provider_account: "test", recovery_grace_ms: 1000
  end

  defmodule Script do
    @behaviour Elzoo.AiAudio.Provider
    def capabilities, do: %{mime_types: Request.mime_types()}
    def translate(input, script), do: {:ok, {input, script}}

    def call({input, {pid, answer}}, _) do
      send(pid, {:called, input.raw_bytes, self()})
      if answer == :hang, do: Process.sleep(:infinity)
      {:ok, answer}
    end

    def decode(:success, _), do: {:ok, "transcript-canary", 1}
    def decode(tag, _), do: {:failure, tag}
    def classify_failure(_), do: :transport
  end

  setup do
    parent = self()
    key = :crypto.strong_rand_bytes(32)
    secret = Base.url_encode64(:crypto.strong_rand_bytes(32))
    raw = wave(8000)
    stage = %{id: "voice-1", mime_type: "audio/wav", raw_bytes: raw, hmac_key: key}

    settings = [
      binding: Bound,
      provider: Script,
      provider_config: {parent, :success},
      credentials: fn ->
        send(parent, :read)
        {:ok, secret}
      end,
      tenant: "tenant",
      host_scope: :scope,
      staged_audio: fn %{id: "voice-1", tenant: "tenant"}, :scope ->
        send(parent, :resolved)
        {:ok, stage}
      end,
      sink: Sink.to_pid(parent)
    ]

    {:ok, c} = AiAudio.configure(settings)

    %{
      c: c,
      stage: stage,
      secret: secret,
      settings: settings,
      intents: start_supervised!({Task.Supervisor, name: nil})
    }
  end

  defp reference(s) do
    %{
      audio_staging_id: s.id,
      mime_type: s.mime_type,
      byte_size: byte_size(s.raw_bytes),
      max_billable_seconds: 1,
      hmac_sha256: Base.encode16(:crypto.mac(:hmac, :sha256, s.hmac_key, s.raw_bytes), case: :lower)
    }
  end

  defp admit(c, ref), do: AiAudio.admission(c, Conformance.declaration(ref, "ref", 10000))

  defp dispatch(c, a) do
    {:ok, b} = Binding.load(c.binding)

    Adapter.send_effect(%{
      binding: b.digest,
      arguments: a.arguments,
      key: a.key,
      context: c,
      attempt_id: "attempt"
    })
  end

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

  test "requires scoped staging, canonical bounded references and exact digest", ctx do
    assert Outcome.verify()

    for {field, value} <- [
          host_scope: nil,
          billing_unit_s: 0,
          staged_audio: nil,
          credentials: nil,
          total_timeout_ms: 0
        ] do
      assert {:error, :config} = AiAudio.configure(Keyword.put(ctx.settings, field, value))
    end

    ref = reference(ctx.stage)
    assert {:error, {:refused, :invalid_request}} = admit(ctx.c, Map.put(ref, :raw_bytes, "inline"))
    assert {:error, :too_large} = Request.decode(:binary.copy(" ", 513))
    bytes = Jason.encode!(ref)

    assert {:error, :invalid_request} =
             Request.decode(~s({"byte_size":1,) <> binary_part(bytes, 1, byte_size(bytes) - 1))

    assert {:error, {:refused, :input_unavailable}} =
             admit(ctx.c, %{ref | hmac_sha256: String.duplicate("0", 64)})

    refute_received :read
    refute_received {:called, _, _}
  end

  test "local refusals precede intent, credentials and provider", ctx do
    for {raw, reason} <- [
          {wave(960_001), :too_long},
          {wave(8001), :duration_exceeds_reservation},
          {wave(0), :unverifiable_duration},
          {ogg(), :unverifiable_duration}
        ] do
      stage = %{ctx.stage | raw_bytes: raw}
      c = %{ctx.c | staged_audio: fn _, _ -> {:ok, stage} end}
      assert {:error, {:refused, ^reason}} = admit(c, reference(stage))
    end

    refute_received :read
    refute_received {:called, _, _}
  end

  test "only the sink receives content, even with real intent settlement", ctx do
    {:ok, a} = admit(ctx.c, reference(ctx.stage))
    assert byte_size(a.arguments) <= 512
    assert map_size(Jason.decode!(a.arguments)) == 5
    assert_received :resolved
    refute_received :read
    {pid, memory, host} = start_owner(ctx.c, a, ctx)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    status = settled(pid)
    assert {:Confirmed, 1} = status.phase
    assert_received :resolved
    assert_received :read
    assert_received {:called, raw, _}
    assert raw == ctx.stage.raw_bytes
    refute_received {:called, _, _}

    assert_received {AiAudio, _,
                     {:outcome, _,
                      {:completed,
                       %{
                         transcript: "transcript-canary",
                         usage: %{counters: [%{unit: :audio_seconds, amount: 1}]}
                       }}}}

    log = :erlang.term_to_binary({status, :sys.get_state(memory), :sys.get_state(host)})

    for canary <- [raw, ctx.stage.hmac_key, ctx.secret, "transcript-canary"],
        do: assert(:nomatch == :binary.match(log, canary))

    refute inspect(ctx.c) =~ ctx.secret
  end

  test "completion contains only opaque fields bound to the attempt", ctx do
    {:ok, a} = admit(ctx.c, reference(ctx.stage))
    envelope = dispatch(ctx.c, a)
    request = %{context: ctx.c, key: a.key, attempt_id: "attempt"}
    assert :ok == Adapter.validate_result(envelope, request)
    assert :ok == Adapter.authenticate(envelope, request)
    assert :error == Adapter.authenticate(envelope, %{request | key: "other"})
    forged = put_in(envelope, ["value", "response_id"], "forged")
    assert :error == Adapter.authenticate(forged, request)
    value = envelope["value"]
    assert Enum.sort(Map.keys(value)) == ~w(outcome_digest response_id seal)

    for canary <- [ctx.stage.raw_bytes, ctx.stage.hmac_key, ctx.secret, "transcript-canary"] do
      assert :nomatch == :binary.match(:erlang.term_to_binary(envelope), canary)
    end

    assert value["response_id"] =~ ~r/\A[0-9a-f]{32}\z/
  end

  test "revoked or changed content attests no-send and permits rearm", ctx do
    stage = ctx.stage
    {:ok, store} = Agent.start_link(fn -> {:ok, stage} end)
    c = %{ctx.c | staged_audio: fn _, _ -> Agent.get(store, & &1) end}
    {:ok, a} = admit(c, reference(stage))
    {pid, _, _} = start_owner(c, a, ctx)

    for bad <- [
          :gone,
          {:ok, %{stage | id: "other"}},
          {:ok, %{stage | mime_type: "audio/ogg"}},
          {:ok, %{stage | raw_bytes: :binary.copy("x", byte_size(stage.raw_bytes))}},
          {:ok, %{stage | hmac_key: <<0::256>>}}
        ] do
      Agent.update(store, fn _ -> bad end)
      {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      settled(pid)
      assert_received {AiAudio, _, {:outcome, _, {:refused, :input_unavailable, _}}}
      refute_received :read
      refute_received {:called, _, _}
      assert {:ok, _} = Intent.advance(pid, :rearm)
    end

    Agent.stop(store)
  end

  test "bounded provider and retry decisions, including forged no-send", ctx do
    {:ok, a} = admit(ctx.c, reference(ctx.stage))

    assert {:error, :credentials_unavailable, _} =
             dispatch(%{ctx.c | credentials: fn -> raise "unavailable" end}, a)

    refute_received {:called, _, _}

    assert {:error, :timeout, _} =
             dispatch(%{ctx.c | provider_config: {self(), :hang}, total_timeout_ms: 100}, a)

    assert_received {:called, _, pid}
    refute Process.alive?(pid)

    assert {:error, :adapter_error, _} =
             dispatch(%{ctx.c | provider_config: {self(), :input_unavailable}}, a)

    {:ok, policy} = Elzoo.RetryTimeout.policy(max_attempts: 3, base_backoff_ms: 10)
    for tag <- Outcome.no_send(), do: assert({:retry, _} = Retry.next(policy, 1, tag))

    for tag <- [:timeout, :transport, :overloaded, :throttled, :malformed_response],
        do: assert({:stop, :unresolved} = Retry.next(policy, 1, tag))
  end

  test "sink refusal reasons decide permanent stops", ctx do
    {:ok, policy} = Elzoo.RetryTimeout.policy(max_attempts: 3, base_backoff_ms: 10)

    for tag <- [:provider_invalid_request, :provider_too_large] do
      c = %{ctx.c | provider_config: {self(), tag}}
      {:ok, a} = admit(c, reference(ctx.stage))
      assert {:error, ^tag, _} = dispatch(c, a)
      assert_received {AiAudio, _, {:outcome, _, {:refused, reason, _}}}
      assert {:stop, :permanent} == Retry.next(policy, 1, reason)
    end
  end

  test "shared provider scenarios verify delivery and attempt count", ctx do
    for id <- Map.keys(Conformance.scenarios()) do
      c = %{ctx.c | provider_config: {self(), id}}
      {:ok, a} = admit(c, reference(ctx.stage))
      dispatch(c, a)
      assert_received {:called, _, _}
      refute_received {:called, _, _}
      assert_received {AiAudio, _, delivery}
      assert :ok = Conformance.check(id, delivery, 1)
      assert :error = Conformance.check(id, delivery, 2)
    end
  end

  test "production source is transport-independent" do
    # A copied consumer shares lib with its entire dependency closure.
    root = Path.expand("../../lib/elzoo", __DIR__)
    files = Path.wildcard(Path.expand("../../lib/elzoo/ai_audio/**/*.ex", __DIR__))
    assert Path.join(root, "ai_audio/adapter.ex") in files

    for file <- [Path.join(root, "ai_audio.ex") | files] do
      refute File.read!(file) =~
               ~r/\b(Req|Finch|Plug|HTTPoison|OpenAI|Anthropic|Tesla|Mint)\b|:httpc/
    end
  end

  test "R12-15.1: admission/2 returns {:error, :declaration} for non-%Config{} values" do
    for bad <- [nil, :bad, %{}, %URI{}] do
      assert {:error, :declaration} = Elzoo.AiAudio.admission(bad, %{})
    end
  end

  test "R15-#1757: configure/1 rejects duplicate keyword keys, non-keyword lists, and :seal_key",
       ctx do
    assert {:ok, _} = AiAudio.configure(ctx.settings)
    assert {:error, :config} = AiAudio.configure(ctx.settings ++ [tenant: "tenant-other"])

    assert {:error, :config} =
             AiAudio.configure(ctx.settings ++ [billing_unit_s: 1, billing_unit_s: 2])

    assert {:error, :config} =
             AiAudio.configure(ctx.settings ++ [seal_key: :crypto.strong_rand_bytes(32)])

    assert {:error, :config} = AiAudio.configure(%{})
    assert {:error, :config} = AiAudio.configure([{:tenant, "t"} | :improper])
  end

  test "pre-exchange adapter_error delivers unknown{provider_error} to the sink once, before staging, credentials or provider",
       ctx do
    {:ok, a} = admit(ctx.c, reference(ctx.stage))
    {:ok, b} = Binding.load(ctx.c.binding)
    assert_received :resolved

    base = %{binding: b.digest, arguments: a.arguments, context: ctx.c}

    # 1. Arguments that fail Request.decode.
    assert {:error, :adapter_error, :ai_audio} =
             Adapter.send_effect(%{base | arguments: "not-json"} |> address("decode"))

    assert_received {AiAudio, "key-decode", {:outcome, "att-decode", {:unknown, :provider_error}}}

    # 2. Binding digest mismatch.
    assert {:error, :adapter_error, :ai_audio} =
             Adapter.send_effect(%{base | binding: "wrong-digest"} |> address("binding"))

    assert_received {AiAudio, "key-binding", {:outcome, "att-binding", {:unknown, :provider_error}}}

    # 3. Caught exception (a missing :binding key raises KeyError).
    assert {:error, :adapter_error, :ai_audio} =
             Adapter.send_effect(base |> Map.delete(:binding) |> address("raise"))

    assert_received {AiAudio, "key-raise", {:outcome, "att-raise", {:unknown, :provider_error}}}
    refute_received {AiAudio, _, _}

    # 4. Without a Config, or with a non-binary key or attempt_id, there is no
    # sink address: the tag is returned and nothing is delivered or raised.
    for req <- [
          %{base | context: :not_a_config} |> address("x"),
          %{(base |> address("x")) | key: nil},
          %{(base |> address("x")) | attempt_id: :a},
          :not_a_request
        ] do
      assert {:error, :adapter_error, :ai_audio} = Adapter.send_effect(req)
    end

    refute_received {AiAudio, _, _}
    refute_received :resolved
    refute_received :read
    refute_received {:called, _, _}

    # 5. A sink that raises does not escape the error path.
    raising = %{ctx.c | sink: fn _, _ -> raise "sink down" end}

    assert {:error, :adapter_error, :ai_audio} =
             Adapter.send_effect(
               %{base | context: raising, binding: "wrong-digest"}
               |> address("sink")
             )

    # 6. A completed call whose envelope cannot be sealed fails closed with one
    # sink delivery, never a completed and an unknown outcome for one attempt.
    assert {:error, :adapter_error, :ai_audio} =
             Adapter.send_effect(%{base | context: %{ctx.c | seal_key: nil}} |> address("seal"))

    assert_received {:called, _, _}
    assert_received {AiAudio, "key-seal", {:outcome, "att-seal", {:unknown, :provider_error}}}
    refute_received {AiAudio, "key-seal", _}
  end

  defp address(req, name), do: Map.merge(req, %{key: "key-" <> name, attempt_id: "att-" <> name})
end
