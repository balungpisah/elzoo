# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/ai_batch_test_helper.exs", __DIR__)

defmodule Elzoo.AiBatchTest do
  # Interface scenarios with scripted test providers; each names its boundary.
  # EffectIntent owners run on the volatile Memory store (no database).
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Elzoo.AiBatch
  alias Elzoo.AiBatch.{Completion, Conformance, Join, Sink, Staging, Submission, TestHelper}
  alias Elzoo.AiText
  alias Elzoo.EffectIntent, as: Intent
  alias Elzoo.EffectIntent.StoreHost
  alias Elzoo.DurableLog.Memory

  @secret "sk-test-SECRET-b42"
  @model "test-model"
  @job %{provider: "test", provider_job_id: "job-1", submitted_at: 1}

  setup do
    staging = start_supervised!({Staging, []})
    %{intents: start_supervised!({Task.Supervisor, name: nil}, id: :intent), staging: staging}
  end

  ## helpers

  defp config(ctx, opts \\ []) do
    parent = self()
    respond = Keyword.get(opts, :respond, fn _, _ -> {:failure, :provider_error, %{}} end)

    base =
      [
        submit_binding: Elzoo.AiBatch.TestSubmitBinding,
        cancel_binding: Elzoo.AiBatch.TestCancelBinding,
        tenant: "tenant-a",
        provider: Elzoo.AiBatch.TestProvider,
        provider_config:
          Map.merge(%{parent: parent, respond: respond}, Keyword.get(opts, :provider_config, %{})),
        credentials: Keyword.get(opts, :credentials, fn -> {:ok, @secret} end),
        submissions: Keyword.get(opts, :submissions, {Staging, ctx.staging}),
        models: [@model],
        max_output_tokens: 1000,
        sink: Sink.to_pid(parent)
      ] ++ Keyword.get(opts, :bounds, [])

    {:ok, c} = AiBatch.configure(base)
    c
  end

  defp submission(ids \\ Conformance.ids()), do: Conformance.submission(@model, ids)

  defp admit(c, sub, ref \\ "sub-1"),
    do: AiBatch.admit_submit(c, Conformance.submit_declaration(sub, ref, 10_000))

  defp owner(binding, c, a, ctx) do
    memory =
      start_supervised!({Memory, fold: Intent.fold(binding), limits: Intent.limits()},
        id: make_ref()
      )

    host =
      start_supervised!({Memory, fold: StoreHost.fold(), limits: StoreHost.limits()},
        id: make_ref()
      )

    {:ok, pid} =
      Intent.start_link(
        binding: binding,
        identity: a.identity,
        arguments: a.arguments,
        deadline: a.deadline,
        clock: fn -> 100 end,
        store: Memory.store(memory),
        host: {StoreHost, %{store: Memory.store(host), authorize: fn _, _ -> :fresh end}},
        task_supervisor: ctx.intents,
        adapter_context: c,
        allow_volatile: true
      )

    pid
  end

  defp settled(pid, tries \\ 250) do
    cond do
      :sys.get_state(pid).tasks == %{} -> Intent.status(pid)
      tries == 0 -> flunk("attempt never settled")
      true -> Process.sleep(20) && settled(pid, tries - 1)
    end
  end

  defp submit(c, ctx, sub \\ submission(), ref \\ "sub-1", stage? \\ true) do
    {:ok, a} = admit(c, sub, ref)
    if stage?, do: :ok = Staging.put(ctx.staging, a)
    pid = owner(c.submit_binding, c, a, ctx)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    status = settled(pid)
    key = a.key
    assert_receive {AiBatch, ^key, delivery}, 2000
    {pid, a, status, delivery}
  end

  defp cancel(c, ctx, ref \\ "cancel-1", job \\ @job) do
    {:ok, a} = AiBatch.admit_cancel(c, Conformance.cancel_declaration(job, ref, 10_000))
    pid = owner(c.cancel_binding, c, a, ctx)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    status = settled(pid)
    key = a.key
    assert_receive {AiBatch, ^key, delivery}, 2000
    {pid, a, status, delivery}
  end

  defp calls(op) do
    receive do
      {:call, ^op, _} -> 1 + calls(op)
    after
      50 -> 0
    end
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  defp line(id, result), do: {id, result}

  defp ok_line(id, text \\ Conformance.text()),
    do: line(id, {:succeeded, {:raw, TestHelper.raw(text)}})

  defp join(c, sub \\ submission()) do
    {:ok, j} = Join.new(c, Elzoo.AiText.Request.canonical(sub))
    j
  end

  ## submit

  test "S1 submit accepted through admission, the owner and the Adapter; orphans empty; the job reference reaches only the sink (owner + Adapter)",
       ctx do
    c = config(ctx, respond: fn :submit, _ -> {:ok, %{provider_job_id: "job-1", orphans: []}} end)
    {pid, a, status, delivery} = submit(c, ctx)
    assert Conformance.check_write(:submit_accepted, delivery, calls(:submit)) == :ok
    assert {:outcome, _, {:submitted, %{job_ref: ref, item_count: 4, orphans: []}}} = delivery
    assert ref.provider == "test"
    assert {:Confirmed, 1} = status.phase
    # The intent arguments are the manifest naming the exact create body.
    assert {:ok, m} = Submission.decode_manifest(a.arguments)
    assert m.item_count == 4 and m.wire_bytes == byte_size(a.staged)
    assert m.wire_sha256 == Submission.sha256(a.staged)
    refute a.arguments =~ "Batch conformance prompt"
    # The provider received exactly the staged bytes the admission digest names.
    assert_received {:submitted_wire, %{body: sent, meta: %{}}}
    assert sent == a.staged
    assert Submission.sha256(sent) == m.wire_sha256
    # Neither the staged bytes, a prompt nor the credential is anywhere in the
    # owner state, including function environments (external term format, not
    # inspect, so no custom Inspect can hide it).
    state = :erlang.term_to_binary(:sys.get_state(pid))
    refute :binary.match(state, "Batch conformance prompt") != :nomatch
    refute :binary.match(state, a.staged) != :nomatch
    refute :binary.match(state, @secret) != :nomatch
    refute inspect(status) =~ "Batch conformance prompt"
    # The staging process shows sizes, not content.
    refute inspect(:sys.get_state(ctx.staging), limit: :infinity) =~ "Batch conformance prompt"
  end

  test "S2 local refusals return at admission before an intent, the credential or the provider: ids, models, counts, bytes, items, features, options (admission)",
       ctx do
    parent = self()

    need = fn ->
      send(parent, :credential_read)
      {:ok, @secret}
    end

    c = config(ctx, credentials: need, bounds: [max_items: 4])
    base = submission()
    items = base["items"]

    refusals = [
      {%{base | "items" => [hd(items), hd(items)]}, :invalid_request},
      {%{base | "items" => [put_in(hd(items), ["item_id"], "bad id!")]}, :invalid_request},
      {%{base | "items" => [put_in(hd(items), ["item_id"], String.duplicate("a", 65))]},
       :invalid_request},
      {%{base | "items" => [put_in(hd(items), ["request", "model"], "other-model")]},
       :invalid_request},
      {%{
         base
         | "model" => "other-model",
           "items" => [put_in(hd(items), ["request", "model"], "other-model")]
       }, :invalid_request},
      {%{base | "items" => []}, :invalid_request},
      {submission(["a", "b", "c", "d", "e"]), :too_large},
      {%{base | "items" => [put_in(hd(items), ["request", "max_output_tokens"], 5000)]},
       :invalid_request},
      {%{base | "items" => [put_in(hd(items), ["request", "sampling"], %{"top_p" => 0.5})]},
       :unsupported_feature},
      {%{
         base
         | "items" => [
             put_in(hd(items), ["request", "messages"], [
               %{"role" => "user", "text" => "refuse-in-translate"}
             ])
           ]
       }, :unsupported_feature},
      {Map.put(base, "provider_options", %{"unknown" => 1}), :invalid_request},
      {Map.put(base, "provider_options", %{"priority" => "urgent"}), :invalid_request},
      {Map.put(base, "extra", 1), :invalid_request}
    ]

    for {sub, reason} <- refusals do
      assert {:error, {:refused, ^reason, %{retry_after: nil, orphans: []}}} = admit(c, sub),
             inspect({sub, reason})
    end

    assert {:ok, _} = admit(c, Map.put(base, "provider_options", %{"priority" => "low"}))
    refute_received :credential_read
    assert calls(:submit) == 0

    # Duplicate JSON keys and an over-long payload.
    dup = Conformance.submit_declaration(base, "d", 10_000)

    dup =
      put_in(
        dup,
        ["command", "payload"],
        ~s({"version":1,"version":1,"model":"test-model","items":[]})
      )

    assert {:error, {:refused, :invalid_request, _}} = AiBatch.admit_submit(c, dup)

    small = config(ctx, bounds: [max_submission_bytes: 200])
    assert {:error, {:refused, :too_large, _}} = admit(small, base)

    # Malformed declarations.
    decl = Conformance.submit_declaration(base, "x", 10_000)
    assert {:error, :declaration} = AiBatch.admit_submit(c, Map.put(decl, "operation", "cancel"))

    assert {:error, :declaration} =
             AiBatch.admit_submit(c, Map.put(decl, "classification", "trusted"))

    assert {:error, :declaration} = AiBatch.admit_submit(c, %{})
  end

  test "S3 the create body bound is measured on the exact encoded body: bound - 1, bound, bound + 1 and wrapper overhead alone (admission)",
       ctx do
    c0 = config(ctx)

    {:ok, wire} =
      AiBatch.prepare(
        c0,
        elem(
          Submission.decode(Elzoo.AiText.Request.canonical(submission(["a"])), AiBatch.bounds(c0)),
          1
        )
      )

    size = byte_size(wire.body)

    for {bound, expected} <- [{size - 1, :refused}, {size, :ok}, {size + 1, :ok}] do
      c = config(ctx, bounds: [max_create_wire_bytes: bound])

      case expected do
        :ok -> assert {:ok, _} = admit(c, submission(["a"]))
        :refused -> assert {:error, {:refused, :too_large, _}} = admit(c, submission(["a"]))
      end
    end

    # Padding in the provider's wrapper alone crosses the bound.
    c = config(ctx, bounds: [max_create_wire_bytes: size + 10], provider_config: %{pad: 11})
    assert {:error, {:refused, :too_large, _}} = admit(c, submission(["a"]))

    # Item count at the bound and above.
    c = config(ctx, bounds: [max_items: 2])
    assert {:ok, _} = admit(c, submission(["a", "b"]))
    assert {:error, {:refused, :too_large, _}} = admit(c, submission(["a", "b", "c"]))
  end

  test "S4 configuration bounds are validated against the provider's caps; Config inspect carries no Need or secret (configure)",
       ctx do
    good = fn extra ->
      AiBatch.configure(
        [
          submit_binding: Elzoo.AiBatch.TestSubmitBinding,
          cancel_binding: Elzoo.AiBatch.TestCancelBinding,
          tenant: "tenant-a",
          provider: Elzoo.AiBatch.TestProvider,
          provider_config: %{},
          credentials: fn -> {:ok, @secret} end,
          submissions: {Staging, ctx.staging},
          models: [@model],
          sink: fn _, _ -> :ok end
        ]
        |> Keyword.merge(extra)
      )
    end

    assert {:ok, c} = good.([])
    assert c.max_items == 10 and c.max_create_wire_bytes == 100_000
    assert c.page_size == 100 and c.max_item_bytes == 65_536

    for bad <- [
          [max_items: 0],
          [max_items: 11],
          [max_create_wire_bytes: 100_001],
          [max_create_wire_bytes: 0],
          [max_item_bytes: 65_537],
          [page_size: 1001],
          [max_line_bytes: 16 * 1_048_576 + 1],
          [max_scan_bytes: 1024 * 1_048_576 + 1],
          [receive_timeout_ms: 600_001],
          [store_timeout_ms: 0],
          [store_timeout_ms: 60_001],
          [unknown: 1],
          [submit_binding: Elzoo.AiBatch.TestCancelBinding],
          [cancel_binding: Elzoo.AiBatch.TestSubmitBinding],
          # The lookup capability must be {store module, pid or registered name}:
          # a function (which could capture staged bytes) or a binary server is refused.
          [submissions: fn _, _ -> {:ok, "prompt bytes"} end],
          [submissions: {Staging, "prompt bytes"}],
          [submissions: {Staging, nil}],
          [submissions: {Elzoo.AiBatch.NoSuchStore, self()}],
          [submissions: {Staging, ctx.staging, :extra}]
        ] do
      assert {:error, :configuration} = good.(bad), inspect(bad)
    end

    assert {:ok, _} = good.(max_items: 10, max_create_wire_bytes: 100_000, page_size: 1000)
    refute inspect(c) =~ @secret
    refute inspect(c) =~ "Function"
  end

  test "S5 orphans are present on every outcome; a provider's non-empty orphan list is validated and delivered on refused and unknown (Adapter)",
       ctx do
    orphan = %{kind: "file", provider_ref: "file-abc"}

    for {respond, expected} <- [
          {fn :submit, _ -> {:failure, :provider_invalid_request, %{orphans: [orphan]}} end,
           {:refused, :invalid_request, %{retry_after: nil, orphans: [orphan]}}},
          {fn :submit, _ -> {:failure, :timeout, %{orphans: [orphan]}} end,
           {:unknown, :timeout, %{orphans: [orphan]}}},
          {fn :submit, _ -> {:failure, :throttled, %{retry_after: 7}} end,
           {:refused, :throttled, %{retry_after: 7, orphans: []}}},
          {fn :submit, _ -> {:failure, :provider_error, %{orphans: [%{kind: 5}]}} end,
           {:unknown, :provider_error,
            %{orphans: [%{kind: "unreported", provider_ref: "invalid-orphan-list"}]}}}
        ] do
      c = config(ctx, respond: respond)

      {_pid, _a, _status, delivery} =
        submit(c, ctx, submission(), "o-#{System.unique_integer([:positive])}")

      assert {:outcome, _, ^expected} = delivery
    end

    flush()
    c = config(ctx, respond: fn :submit, _ -> {:failure, :throttled, %{retry_after: 7}} end)
    {_, _, _, delivery} = submit(c, ctx, submission(), "thr")
    assert Conformance.check_write(:submit_throttled, delivery, calls(:submit)) == :ok
  end

  test "S6 a lost submit is unknown; a second dispatch of the same identity is refused; re-admission yields the same key; throttled is not redispatched (owner + Retry)",
       ctx do
    c = config(ctx, respond: fn :submit, _ -> {:failure, :timeout, %{}} end)
    {pid, a, _status, delivery} = submit(c, ctx)
    assert Conformance.check_write(:submit_lost, delivery, calls(:submit)) == :ok
    assert {:error, _} = Intent.advance(pid, :dispatch)
    assert {:error, _} = Intent.advance(pid, :rearm)
    assert calls(:submit) == 0
    {:ok, again} = admit(c, submission())
    assert again.key == a.key
    {:ok, other} = admit(c, submission(), "sub-2")
    refute other.key == a.key

    {:ok, policy} = Elzoo.RetryTimeout.policy(max_attempts: 3, base_backoff_ms: 10)
    assert {:stop, :unresolved} = AiText.Retry.next(policy, 1, :timeout)
    assert {:stop, :unresolved} = AiText.Retry.next(policy, 1, :throttled)
    assert {:retry, 10} = AiText.Retry.next(policy, 1, :credentials_unavailable)
  end

  test "S7 the credential Need failing is the attested no-send; nothing is submitted (Adapter)",
       ctx do
    c = config(ctx, credentials: fn -> {:error, :vault} end, respond: fn _, _ -> raise "never" end)
    {pid, _a, _status, delivery} = submit(c, ctx)

    assert {:outcome, _, {:refused, :credentials_unavailable, %{retry_after: nil, orphans: []}}} =
             delivery

    assert calls(:submit) == 0
    assert {:ok, _} = Intent.advance(pid, :rearm)
  end

  test "S8 a missing or mismatched staged submission sends nothing and reads no credential; the outcome is conservatively unknown (Adapter + lookup Need)",
       ctx do
    parent = self()

    need = fn ->
      send(parent, :credential_read)
      {:ok, @secret}
    end

    # Not staged.
    c = config(ctx, credentials: need, respond: fn _, _ -> raise "never" end)
    {:ok, a} = admit(c, submission(), "nostage")
    pid = owner(c.submit_binding, c, a, ctx)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    settled(pid)
    key = a.key
    assert_receive {AiBatch, ^key, {:outcome, _, {:unknown, :provider_error, %{orphans: []}}}}, 2000
    refute_received :credential_read
    assert calls(:submit) == 0
    assert {:error, _} = Intent.advance(pid, :dispatch)

    # A substituted body (one byte changed, or another admission's body) from a
    # host store is refused before the credential: nothing is sent.
    {:ok, other} = admit(config(ctx), submission(["a"]), "other")

    for tamper <- [fn b -> b <> " " end, fn _ -> other.staged end] do
      tampering = start_supervised!({Agent, fn -> nil end}, id: make_ref())

      c =
        config(ctx,
          credentials: need,
          submissions: {Elzoo.AiBatch.TamperingStore, tampering},
          respond: fn _, _ -> raise "never" end
        )

      {:ok, a} = admit(c, submission(), "mismatch-#{System.unique_integer([:positive])}")
      Agent.update(tampering, fn _ -> tamper.(a.staged) end)
      pid = owner(c.submit_binding, c, a, ctx)
      {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      settled(pid)
      key = a.key

      assert_receive {AiBatch, ^key, {:outcome, _, {:unknown, :provider_error, %{orphans: []}}}},
                     2000

      refute_received :credential_read
      assert calls(:submit) == 0
    end

    # A store that never answers is bounded by store_timeout_ms: the attempt
    # settles as the same local failure, with no credential read and no send.
    c =
      config(ctx,
        credentials: need,
        submissions: {Elzoo.AiBatch.SilentStore, self()},
        bounds: [store_timeout_ms: 100],
        respond: fn _, _ -> raise "never" end
      )

    {:ok, a} = admit(c, submission(), "silent")
    pid = owner(c.submit_binding, c, a, ctx)
    started = System.monotonic_time(:millisecond)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    settled(pid)
    assert System.monotonic_time(:millisecond) - started < 4_000
    key = a.key
    assert_receive {AiBatch, ^key, {:outcome, _, {:unknown, :provider_error, %{orphans: []}}}}, 2000
    refute_received :credential_read
    assert calls(:submit) == 0

    # A second put of other bytes under the same key is refused.
    {:ok, a} = admit(config(ctx), submission(), "twice")
    :ok = Staging.put(ctx.staging, a)
    assert :ok = Staging.put(ctx.staging, a)
    assert {:error, :conflict} = Staging.put(ctx.staging, %{a | staged: a.staged <> " "})
  end

  ## cancel

  test "C1 cancel acknowledged; a lost cancel is unknown and a second dispatch is refused; a later status observation is not a ground (cancel owner)",
       ctx do
    c = config(ctx, respond: fn :cancel, "job-1" -> {:ok, :ending} end)
    {_pid, _a, status, delivery} = cancel(c, ctx)
    assert Conformance.check_write(:cancel_accepted, delivery, calls(:cancel)) == :ok
    assert {:Confirmed, 1} = status.phase

    c =
      config(ctx,
        respond: fn
          :cancel, _ -> {:failure, :timeout, %{}}
          :status, _ -> {:ok, :ending}
        end
      )

    {pid, a, _status, delivery} = cancel(c, ctx, "cancel-lost")
    assert Conformance.check_write(:cancel_lost, delivery, calls(:cancel)) == :ok
    assert {:ok, %{state: :ending}} = AiBatch.status(c, @job)
    assert {:error, _} = Intent.advance(pid, :dispatch)
    assert {:error, _} = Intent.advance(pid, :rearm)
    assert calls(:cancel) == 0

    # The cancel identity names one job: same caller identity, other job, other key.
    {:ok, other} =
      AiBatch.admit_cancel(
        c,
        Conformance.cancel_declaration(%{@job | provider_job_id: "job-2"}, "cancel-lost", 10_000)
      )

    refute other.key == a.key

    # Refusals at cancel admission.
    for job <- [%{@job | provider: "other"}, %{@job | provider_job_id: String.duplicate("j", 257)}] do
      assert {:error, {:refused, :invalid_request, _}} =
               AiBatch.admit_cancel(c, Conformance.cancel_declaration(job, "x", 10_000))
    end

    # Provider rejection statuses are refusals.
    c = config(ctx, respond: fn :cancel, _ -> {:failure, :not_found, %{}} end)
    {_, _, _, delivery} = cancel(c, ctx, "cancel-404")
    assert {:outcome, _, {:refused, :not_found, %{retry_after: nil}}} = delivery
  end

  test "H7 one provider job id bound of 256 bytes: a job id submit accepts is pollable, readable and cancellable; 257 bytes is refused at each (submit, status, results, cancel)",
       ctx do
    assert Elzoo.AiModel.Job.max_provider_job_id_bytes() == 256

    for n <- [128, 129, 256, 257] do
      id = String.duplicate("j", n)
      job = %{@job | provider_job_id: id}
      ok? = n <= 256

      # submit: the provider's job id becomes the delivered job reference, or the
      # answer is malformed.
      c = config(ctx, respond: fn :submit, _ -> {:ok, %{provider_job_id: id, orphans: []}} end)
      {_, _, _, delivery} = submit(c, ctx, submission(), "sub-#{n}")

      if ok? do
        assert {:outcome, _, {:submitted, %{job_ref: %{provider_job_id: ^id}}}} = delivery
      else
        assert {:outcome, _, {:unknown, :malformed_response, %{orphans: []}}} = delivery
      end

      flush()

      # status and results take that job reference.
      c =
        config(ctx,
          respond: fn
            :status, ^id -> {:ok, :running}
            :results, {^id, %{cursor: 0}} -> {:ok, %{lines: [], done: false}}
          end
        )

      if ok? do
        assert {:ok, %{state: :running}} = AiBatch.status(c, job)
        assert {:ok, %{items: [], next: 0}} = AiBatch.results(c, job, 0, join(c))
      else
        assert {:error, :invalid_request} = AiBatch.status(c, job)
        assert {:error, :invalid_request} = AiBatch.results(c, job, 0, join(c))
        assert calls(:status) == 0 and calls(:results) == 0
      end

      flush()

      # cancel: admission, the Adapter's validation of the stored arguments and the
      # provider call.
      c = config(ctx, respond: fn :cancel, ^id -> {:ok, :ending} end)
      declaration = Conformance.cancel_declaration(job, "cancel-#{n}", 10_000)
      schema = Elzoo.AiBatch.CancelAdapter.schema()

      if ok? do
        {:ok, a} = AiBatch.admit_cancel(c, declaration)
        assert Elzoo.AiBatch.CancelAdapter.validate(a.arguments, schema) == :ok

        # The intent identity's request reference: the joined form while it fits the 256 bytes
        # of an identity part, else the job id's digest.
        plain = "#{n}:#{id}:cancel-#{n}"

        expected =
          if byte_size(plain) <= 256,
            do: plain,
            else: "sha256:" <> Submission.sha256(id) <> ":cancel-#{n}"

        assert List.last(a.identity) == expected
        assert n == 256 == String.starts_with?(expected, "sha256:")

        {_, _, status, delivery} = cancel(c, ctx, "cancel-#{n}-run", job)
        assert Conformance.check_write(:cancel_accepted, delivery, calls(:cancel)) == :ok
        assert {:Confirmed, 1} = status.phase
      else
        assert {:error, {:refused, :invalid_request, _}} = AiBatch.admit_cancel(c, declaration)

        arguments =
          Elzoo.AiText.Request.canonical(%{
            "version" => 1,
            "job_ref" => %{"provider" => "test", "provider_job_id" => id, "submitted_at" => 1}
          })

        assert Elzoo.AiBatch.CancelAdapter.validate(arguments, schema) == {:error, :schema}
      end

      flush()
    end
  end

  test "CancelAdapter.validate/2 rejects every malformed, oversized, or non-canonical cancel payload before admission" do
    schema = Elzoo.AiBatch.CancelAdapter.schema()

    valid =
      Elzoo.AiText.Request.canonical(%{
        "version" => 1,
        "job_ref" => %{"provider" => "test", "provider_job_id" => "job-1", "submitted_at" => 1}
      })

    assert Elzoo.AiBatch.CancelAdapter.validate(valid, schema) == :ok

    bad_payloads = [
      # Missing provider or submitted_at
      Elzoo.AiText.Request.canonical(%{
        "version" => 1,
        "job_ref" => %{"provider_job_id" => "job-1"}
      }),
      Elzoo.AiText.Request.canonical(%{
        "version" => 1,
        "job_ref" => %{"provider" => "test", "provider_job_id" => "job-1"}
      }),
      # Negative or non-integer submitted_at
      Elzoo.AiText.Request.canonical(%{
        "version" => 1,
        "job_ref" => %{"provider" => "test", "provider_job_id" => "job-1", "submitted_at" => -1}
      }),
      Elzoo.AiText.Request.canonical(%{
        "version" => 1,
        "job_ref" => %{"provider" => "test", "provider_job_id" => "job-1", "submitted_at" => "1"}
      }),
      # Oversized provider (> 64 bytes)
      Elzoo.AiText.Request.canonical(%{
        "version" => 1,
        "job_ref" => %{
          "provider" => String.duplicate("p", 65),
          "provider_job_id" => "job-1",
          "submitted_at" => 1
        }
      }),
      # Extra top-level or job_ref keys
      Elzoo.AiText.Request.canonical(%{
        "version" => 1,
        "extra" => true,
        "job_ref" => %{"provider" => "test", "provider_job_id" => "job-1", "submitted_at" => 1}
      }),
      Elzoo.AiText.Request.canonical(%{
        "version" => 1,
        "job_ref" => %{
          "provider" => "test",
          "provider_job_id" => "job-1",
          "submitted_at" => 1,
          "extra" => true
        }
      }),
      # Non-canonical JSON (key order / whitespace / duplicate keys)
      ~s({"version":1,"job_ref":{"provider":"test","provider_job_id":"job-1","submitted_at":1}}),
      " " <> valid,
      ~s({"job_ref":{"provider":"test","provider_job_id":"job-1","provider_job_id":"job-2","submitted_at":1},"version":1}),
      # Over 4096 bytes
      String.duplicate(" ", 4097) <> valid
    ]

    for bad <- bad_payloads do
      assert Elzoo.AiBatch.CancelAdapter.validate(bad, schema) == {:error, :schema},
             "expected {:error, :schema} for #{inspect(bad)}"
    end
  end

  # The intent keys of two cancels, printed by admit_cancel/2 of the code before the job id bound
  # was widened (the base of this change, the same configuration as config/2): a job id of 5 bytes
  # with an 8-byte cancel identity, and a job id of 128 bytes with the longest cancel identity
  # (120 bytes). A job id of at most 128 bytes keeps its key byte for byte.
  @pinned_cancel_keys [
    {"job-1", "cancel-1", "22711404d2c15e6ef93ee10aa5c2021f5024a1aded1ef490139883d687481f22"},
    {String.duplicate("j", 128), String.duplicate("r", 120),
     "fe42072ca149fa4d3398a573ef2c8c690097207bd12cd958793d97515233ad96"}
  ]

  test "H7 cancel identity: a job id of at most 128 bytes keeps the intent key of the earlier code byte for byte",
       ctx do
    c = config(ctx)

    for {id, ref, key} <- @pinned_cancel_keys do
      {:ok, a} =
        AiBatch.admit_cancel(
          c,
          Conformance.cancel_declaration(%{@job | provider_job_id: id}, ref, 10_000)
        )

      assert a.key == key

      assert a.identity == [
               "tenant-a",
               "test:account",
               "ai-batch-test-cancel",
               "cancel",
               "#{byte_size(id)}:#{id}:#{ref}"
             ]
    end
  end

  test "H7 cancel identity switch point: the longest job id whose joined part is 256 bytes keeps it, one byte more is the digest form; both submit, poll, read and cancel through a started owner",
       ctx do
    # "<len>:<id>:<ref>" is 256 bytes when len has 3 digits and id is 256 - 5 - |ref| bytes.
    for ref <- [String.duplicate("r", 120), "cancel-switch"],
        n <- [256 - 5 - byte_size(ref), 256 - 4 - byte_size(ref)] do
      id = String.duplicate("j", n)
      job = %{@job | provider_job_id: id}
      plain = "#{n}:#{id}:#{ref}"

      c = config(ctx, respond: fn :submit, _ -> {:ok, %{provider_job_id: id, orphans: []}} end)
      {_, _, _, delivery} = submit(c, ctx, submission(), "sub-switch-#{n}")
      assert {:outcome, _, {:submitted, %{job_ref: %{provider_job_id: ^id}}}} = delivery
      flush()

      c =
        config(ctx,
          respond: fn
            :status, ^id -> {:ok, :running}
            :results, {^id, %{cursor: 0}} -> {:ok, %{lines: [], done: false}}
            :cancel, ^id -> {:ok, :ending}
          end
        )

      assert {:ok, %{state: :running}} = AiBatch.status(c, job)
      assert {:ok, %{items: [], next: 0}} = AiBatch.results(c, job, 0, join(c))
      flush()

      # The owner starts (Intent.start_link with this identity), dispatches once and confirms.
      {pid, a, status, delivery} = cancel(c, ctx, ref, job)
      assert is_pid(pid)
      assert Conformance.check_write(:cancel_accepted, delivery, calls(:cancel)) == :ok
      assert {:Confirmed, 1} = status.phase

      if byte_size(plain) <= 256 do
        assert byte_size(plain) == 256
        assert List.last(a.identity) == plain
      else
        assert byte_size(plain) == 257
        assert List.last(a.identity) == "sha256:" <> Submission.sha256(id) <> ":" <> ref
      end

      flush()
    end
  end

  test "H7 cancel identity: a joined part begins with a digit and a digest part with \"sha256:\", so no joined part equals a digest part",
       ctx do
    c = config(ctx)

    # One job id names the digest text of another: its joined part still begins with its length.
    other = String.duplicate("k", 200)
    lookalike = "sha256:" <> Submission.sha256(other)

    parts =
      for n <- Enum.to_list(1..256//5) ++ [256],
          ref <- ["x", String.duplicate("r", 120)],
          id <- [String.duplicate("j", n), lookalike, other] do
        {:ok, a} =
          AiBatch.admit_cancel(
            c,
            Conformance.cancel_declaration(%{@job | provider_job_id: id}, ref, 10_000)
          )

        List.last(a.identity)
      end

    {digest, joined} = Enum.split_with(Enum.uniq(parts), &String.starts_with?(&1, "sha256:"))
    assert digest != [] and joined != []
    assert Enum.all?(joined, fn <<first, _::binary>> -> first in ?0..?9 end)
    assert Enum.all?(digest, &(&1 =~ ~r/\Asha256:[0-9a-f]{64}:/))
    assert MapSet.disjoint?(MapSet.new(joined), MapSet.new(digest))
  end

  ## status

  test "R1 status: pending to running to ending to ended; every core job state; finite errors; one call each (status read)",
       ctx do
    states = [
      :pending,
      :running,
      :ending,
      {:ended, %{succeeded: 1, errored: 1, cancelled: 1, expired: 1}},
      :expired,
      :cancelled,
      :failed
    ]

    agent = start_supervised!({Agent, fn -> states end})

    c =
      config(ctx,
        respond: fn :status, "job-1" ->
          {:ok, Agent.get_and_update(agent, fn [s | rest] -> {s, rest} end)}
        end
      )

    seen = for _ <- states, do: AiBatch.status(c, @job)
    assert seen == Enum.map(states, &{:ok, %{state: &1}})
    assert calls(:status) == length(states)

    assert Conformance.check_status(:status_sequence, Enum.slice(seen, 1..3)) == :ok

    for {tag, reason} <- [
          {:authentication_failed, :authentication_failed},
          {:not_found, :not_found},
          {:throttled, :throttled},
          {:overloaded, :overloaded},
          {:timeout, :timeout},
          {:provider_error, :provider_error},
          {:bogus, :provider_error}
        ] do
      c = config(ctx, respond: fn :status, _ -> {:failure, tag, %{}} end)
      assert {:error, ^reason} = AiBatch.status(c, @job)
      assert reason in AiBatch.read_reasons()
    end

    c = config(ctx, respond: fn :status, _ -> {:ok, :weird} end)
    assert {:error, :malformed_response} = AiBatch.status(c, @job)
    c = config(ctx, credentials: fn -> :error end)
    assert {:error, :credentials_unavailable} = AiBatch.status(c, @job)
    assert {:error, :invalid_request} = AiBatch.status(c, %{@job | provider: "other"})
    assert {:error, :invalid_request} = AiBatch.status(c, %{})
  end

  ## results

  test "R2 results joined by item id, out of order, mixed outcomes; missing only after the last page of an ended job (results + Join)",
       ctx do
    page = [
      line("item-d", :expired),
      ok_line("item-a"),
      line("item-c", :cancelled),
      line("item-b", {:errored, :invalid_request})
    ]

    c =
      config(ctx,
        respond: fn :results, {"job-1", %{cursor: 0}} -> {:ok, %{lines: page, done: true}} end
      )

    r = AiBatch.results(c, @job, 0, join(c))
    assert Conformance.check_results(:results_mixed, r) == :ok
    assert calls(:results) == 1

    # Missing: three of four ids, in two pages.
    pages = %{
      0 => {[ok_line("item-b"), ok_line("item-a")], false},
      2 => {[line("item-c", :cancelled)], true}
    }

    c =
      config(ctx,
        bounds: [page_size: 2],
        respond: fn :results, {"job-1", %{cursor: n}} ->
          {lines, done} = pages[n]
          {:ok, %{lines: lines, done: done}}
        end
      )

    j = join(c)
    assert {:ok, %{next: 2, join: j}} = AiBatch.results(c, @job, 0, j)

    assert {:error, :not_ended} =
             Join.missing(j, {:ended, %{succeeded: 2, errored: 0, cancelled: 1, expired: 0}})

    r = AiBatch.results(c, @job, 2, j)
    assert {:ok, %{next: :done, join: done}} = r
    assert {:error, :not_ended} = Join.missing(done, :running)
    state = {:ended, %{succeeded: 2, errored: 0, cancelled: 1, expired: 0}}
    assert Conformance.check_results(:results_missing, r, state) == :ok
    # A cursor other than the join's next cursor is refused without a call.
    assert {:error, :invalid_request} = AiBatch.results(c, @job, 1, j)
    assert {:error, :invalid_request} = AiBatch.results(c, @job, 3, done)
  end

  test "R3 a page naming an unknown id, or an id seen in this or an earlier page, is refused whole; an over-long page too (results + Join)",
       ctx do
    for {id, lines} <- [
          {:results_unknown_id, [ok_line("item-a"), ok_line("item-z")]},
          {:results_duplicate_id, [ok_line("item-a"), ok_line("item-a")]}
        ] do
      c = config(ctx, respond: fn :results, _ -> {:ok, %{lines: lines, done: true}} end)
      assert Conformance.check_results(id, AiBatch.results(c, @job, 0, join(c))) == :ok
    end

    pages = %{0 => [ok_line("item-a")], 1 => [ok_line("item-a")]}

    c =
      config(ctx,
        respond: fn :results, {_, %{cursor: n}} -> {:ok, %{lines: pages[n], done: false}} end
      )

    {:ok, %{join: j}} = AiBatch.results(c, @job, 0, join(c))
    assert {:error, :malformed_page} = AiBatch.results(c, @job, 1, j)

    c =
      config(ctx,
        bounds: [page_size: 1],
        respond: fn :results, _ ->
          {:ok, %{lines: [ok_line("item-a"), ok_line("item-b")], done: false}}
        end
      )

    assert {:error, :malformed_page} = AiBatch.results(c, @job, 0, join(c))

    c =
      config(ctx,
        respond: fn :results, _ -> {:ok, %{lines: [line("item-a", :weird)], done: true}} end
      )

    assert {:error, :malformed_page} = AiBatch.results(c, @job, 0, join(c))
  end

  test "R4 result bounds: page size, line limit and scan limit reach the caller as finite errors; the join is unchanged (results)",
       ctx do
    parent = self()

    c =
      config(ctx,
        bounds: [page_size: 3, max_line_bytes: 1000, max_scan_bytes: 5000],
        respond: fn :results, {_, page} ->
          send(parent, {:page_opts, page})
          {:failure, :result_scan_limit, %{}}
        end
      )

    j = join(c)
    assert {:error, :result_scan_limit} = AiBatch.results(c, @job, 0, j)

    assert_received {:page_opts,
                     %{cursor: 0, page_size: 3, max_line_bytes: 1000, max_scan_bytes: 5000}}

    assert :result_scan_limit in AiBatch.results_reasons()

    c = config(ctx, respond: fn :results, _ -> {:failure, :result_line_limit, %{}} end)
    assert {:error, :result_line_limit} = AiBatch.results(c, @job, 0, j)
    c = config(ctx, respond: fn :results, _ -> {:failure, :not_found, %{}} end)
    assert {:error, :not_found} = AiBatch.results(c, @job, 0, j)
    assert j.next == 0 and j.seen == MapSet.new()
  end

  test "R5 per-item completion: usage absent is unknown, malformed item is errored malformed_response, tool proposals are inert data (results)",
       ctx do
    {:ok, no_usage} =
      {:ok, Elzoo.AiModel.Usage.unknown(%{input_includes_cached: false})}

    lines = [
      line("item-a", {:succeeded, {:raw, TestHelper.raw("x", %{usage: no_usage})}}),
      line("item-b", {:succeeded, {:raw, TestHelper.raw("x", %{response_id: nil})}}),
      line("item-c", {:succeeded, :not_an_exchange})
    ]

    c = config(ctx, respond: fn :results, _ -> {:ok, %{lines: lines, done: true}} end)
    {:ok, %{items: items}} = AiBatch.results(c, @job, 0, join(c))
    by = Map.new(items)
    assert {:succeeded, %{usage: u}} = by["item-a"]
    assert Elzoo.AiModel.Usage.amount(u, :output_tokens) == :unknown
    assert by["item-b"] == {:errored, :malformed_response}
    assert by["item-c"] == {:errored, :malformed_response}
  end

  ## completion equality with the synchronous path

  @lookup %{
    "name" => "lookup",
    "description" => "Look up a term.",
    "input_schema" => %{
      "type" => "object",
      "properties" => %{"q" => %{"type" => "string"}},
      "required" => ["q"],
      "additionalProperties" => false
    }
  }
  @answer %{
    "type" => "object",
    "properties" => %{"answer" => %{"type" => "integer"}},
    "required" => ["answer"],
    "additionalProperties" => false
  }

  defp call(name, json), do: %{id: "toolu_1", name: name, arguments_json: json}

  defp corpus do
    tools = %{"tools" => [@lookup]}
    out = %{"output_schema" => @answer}
    raw = &TestHelper.raw/2

    [
      {:text, %{}, raw.("hello", %{})},
      {:length, %{}, raw.("x", %{finish: :length})},
      {:refusal, %{}, raw.("x", %{finish: :refusal})},
      {:content_filter, %{}, raw.("x", %{finish: :content_filter})},
      {:other_finish, %{}, raw.("x", %{finish: {:other, "pause_turn"}})},
      {:tool_ok, tools,
       raw.("", %{finish: :tool_calls, tool_calls: [call("lookup", ~s({"q":"x"}))]})},
      {:tool_invalid_json, tools, raw.("", %{tool_calls: [call("lookup", "{not json")]})},
      {:tool_not_object, tools, raw.("", %{tool_calls: [call("lookup", "[1]")]})},
      {:tool_undeclared, tools, raw.("", %{tool_calls: [call("other", ~s({"q":"x"}))]})},
      {:tool_schema_mismatch, tools, raw.("", %{tool_calls: [call("lookup", ~s({"q":5}))]})},
      {:structured_valid, out, raw.(~s({"answer":42}), %{structured_json: ~s({"answer":42})})},
      {:structured_invalid, out, raw.("x", %{structured_json: ~s({"answer":"x"})})},
      {:structured_missing, out, raw.("x", %{structured_json: nil})},
      {:structured_bad_json, out, raw.("x", %{structured_json: "{"})},
      {:usage_absent, %{},
       raw.("x", %{usage: Elzoo.AiModel.Usage.unknown(%{input_includes_cached: false})})},
      {:request_id_absent, %{}, Map.delete(raw.("x", %{}), :request_id)},
      {:malformed_no_id, %{}, raw.("x", %{response_id: nil})},
      {:malformed_finish, %{}, raw.("x", %{finish: :weird})},
      {:malformed_usage, %{}, raw.("x", %{usage: %{}})},
      {:malformed_content, %{}, raw.("x", %{content: 5})},
      {:malformed_provenance, %{}, raw.("x", %{provider_model: nil})}
    ]
  end

  test "E1 the batch completion check equals the synchronous text path over the named corpus (Completion vs ai-text owner + Adapter)",
       ctx do
    caps = Elzoo.AiBatch.TestItemProvider.capabilities()

    for {name, extra, raw} <- corpus() do
      request =
        Map.merge(
          %{
            "version" => 1,
            "model" => @model,
            "messages" => [%{"role" => "user", "text" => "p"}],
            "max_output_tokens" => 64
          },
          extra
        )

      parent = self()

      {:ok, sync} =
        AiText.configure(
          binding: Elzoo.AiBatch.TestTextBinding,
          tenant: "tenant-a",
          provider: Elzoo.AiBatch.TestItemProvider,
          provider_config: %{respond: fn -> {:ok, {:raw, raw}} end},
          credentials: fn -> {:ok, @secret} end,
          models: [@model],
          sink: fn key, d ->
            send(parent, {:sync, key, d})
            :ok
          end
        )

      ref = "eq-#{name}"
      {:ok, a} = AiText.admission(sync, AiText.Conformance.declaration(request, ref, 10_000))
      pid = owner(sync.binding, sync, a, ctx)
      {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      settled(pid)
      key = a.key
      assert_receive {:sync, ^key, {:outcome, _, sync_outcome}}, 2000

      {:ok, decoded, _} = AiText.Request.decode(AiText.Request.canonical(request))
      batch = Completion.complete(caps, decoded, raw)

      expected =
        case sync_outcome do
          {:completed, body} -> {:completed, body}
          {:unknown, :malformed_response} -> {:failure, :malformed_response}
        end

      assert batch == expected, "#{name}: #{inspect({batch, sync_outcome})}"
    end
  end

  ## redaction and audit

  test "X1 credential, prompt and output are absent from errors, deliveries, Config inspect and captured logs (redaction)",
       ctx do
    secret_text = "OUTPUT-SECRET-z9"

    log =
      capture_log(fn ->
        c =
          config(ctx,
            respond: fn
              :submit, _ ->
                {:failure, :provider_invalid_request, %{}}

              :results, _ ->
                {:ok, %{lines: [ok_line("item-a", secret_text), ok_line("item-z")], done: true}}

              :status, _ ->
                {:failure, :authentication_failed, %{}}
            end
          )

        {_, _, _, delivery} = submit(c, ctx)
        refute inspect(delivery) =~ @secret
        refute inspect(delivery) =~ "Batch conformance prompt"
        r = AiBatch.results(c, @job, 0, join(c))
        assert r == {:error, :malformed_page}
        refute inspect(r) =~ secret_text
        assert {:error, :authentication_failed} = AiBatch.status(c, @job)
        refute inspect(c) =~ @secret
        refute inspect(join(c)) =~ "Batch conformance prompt"
      end)

    refute log =~ @secret
    refute log =~ "Batch conformance prompt"
    refute log =~ secret_text
    flush()
  end

  @layouts [
    {Path.expand("../..", __DIR__), Path.expand("../../piece.json", __DIR__)},
    {Path.expand("../..", __DIR__),
     Path.expand("../../.elzoo/pieces/integration/ai-batch/piece.json", __DIR__)}
  ]

  defp own_files do
    case Enum.filter(@layouts, fn {_, manifest} -> File.regular?(manifest) end) do
      [{root, manifest}] ->
        files = Jason.decode!(File.read!(manifest))["files"]
        assert "lib/elzoo/ai_batch.ex" in files
        {root, files}

      found ->
        flunk("expected exactly one integration/ai-batch manifest, found #{length(found)}")
    end
  end

  test "A1 the interface's own files reference no provider library, transport or provider Piece (source audit of the listed files)" do
    {root, files} = own_files()
    # Built by concatenation so this file does not contain the names it forbids.
    forbidden = [
      "Req" <> "LLM",
      "req" <> "_llm",
      "Pl" <> "ug",
      "Req" <> ".",
      "Fin" <> "ch",
      "AiText." <> "Anthropic",
      "AiBatch." <> "Anthropic",
      "llm" <> "_db"
    ]

    for file <- files, not String.starts_with?(file, "test/") do
      source = File.read!(Path.join(root, file))
      for word <- forbidden, do: refute(source =~ word, "#{file} references #{word}")
    end
  end

  test "Wave 3: AiBatch.Completion reports :budget_exceeded (not :invalid_json) for tool proposals and structured outputs, and caps tool proposals at 256" do
    levels = 30

    defs =
      for i <- 0..(levels - 1), into: %{"a#{levels}" => %{"type" => "object"}} do
        next = %{"$ref" => "#/$defs/a#{i + 1}"}
        {"a#{i}", %{"allOf" => [next, next]}}
      end

    fan_schema = %{"$defs" => defs, "$ref" => "#/$defs/a0"}

    caps = %{provider: "test", wire_surface: "scripted", piece: "test/ai-text-item-provider"}

    request = %{
      model: "stub-1",
      tools: [%{name: "fan", description: "Fan out.", input_schema: fan_schema}],
      output_schema: fan_schema
    }

    raw =
      TestHelper.raw("", %{
        response_id: "resp-budget",
        provider_model: "stub-1",
        finish: :tool_calls,
        tool_calls: [%{id: "c1", name: "fan", arguments_json: "{}"}],
        structured_json: "{}"
      })

    assert {:completed, completed} = Elzoo.AiBatch.Completion.complete(caps, request, raw)

    assert [%{id: "c1", name: "fan", arguments: nil, malformed: :budget_exceeded}] =
             completed.tool_proposals

    assert {:invalid, :budget_exceeded} = completed.structured

    # > 256 tool proposals in one batch item completion fails closed as :malformed_response.
    too_many =
      for i <- 1..257, do: %{id: "c#{i}", name: "fan", arguments_json: "{}"}

    assert {:failure, :malformed_response} =
             Elzoo.AiBatch.Completion.complete(caps, %{request | output_schema: nil}, %{
               raw
               | tool_calls: too_many,
                 structured_json: nil
             })
  end

  test "R12-10: SubmitAdapter.orphans?/1 rejects improper lists and finish/5 delivers invalid-orphan-list sentinel",
       ctx do
    alias Elzoo.AiBatch.SubmitAdapter

    improper = [%{kind: "file", provider_ref: "f1"} | :bad]
    refute SubmitAdapter.orphans?(improper)

    c =
      config(ctx,
        respond: fn :submit, _ -> {:failure, :throttled, %{orphans: improper}} end
      )

    {_pid, _a, _status, delivery} =
      submit(c, ctx, submission(), "r12-10-improper-orphans")

    assert {:outcome, _,
            {:refused, :throttled,
             %{orphans: [%{kind: "unreported", provider_ref: "invalid-orphan-list"}]}}} =
             delivery
  end

  test "R15-#1757: Completion marks tool proposals with missing or invalid id as malformed: :invalid_id" do
    caps = %{provider: "test", wire_surface: "batch", piece: "integration/ai-batch-test"}

    request = %{
      model: @model,
      tools: [
        %{
          name: "lookup",
          description: "look up",
          input_schema: %{"type" => "object", "properties" => %{"q" => %{"type" => "string"}}}
        }
      ],
      output_schema: nil
    }

    bad_calls = [
      %{name: "lookup", arguments_json: ~s({"q":"x"})},
      %{id: nil, name: "lookup", arguments_json: ~s({"q":"x"})},
      %{id: "", name: "lookup", arguments_json: ~s({"q":"x"})},
      %{id: 42, name: "lookup", arguments_json: ~s({"q":"x"})},
      %{id: String.duplicate("a", 257), name: "lookup", arguments_json: ~s({"q":"x"})}
    ]

    raw = %{
      response_id: "resp_1757",
      request_id: :absent,
      provider_model: @model,
      content: "",
      tool_calls: bad_calls,
      structured_json: nil,
      finish: :tool_calls,
      usage: Elzoo.AiModel.Usage.unknown(%{input_includes_cached: false})
    }

    assert {:completed, %{tool_proposals: proposals}} =
             Elzoo.AiBatch.Completion.complete(caps, request, raw)

    assert length(proposals) == length(bad_calls)

    for proposal <- proposals do
      assert proposal.id == nil
      assert proposal.name == "lookup"
      assert proposal.arguments == nil
      assert proposal.malformed == :invalid_id
    end
  end

  test "R15-#1757: configure/1 rejects duplicate keyword keys", ctx do
    base = [
      submit_binding: Elzoo.AiBatch.TestSubmitBinding,
      cancel_binding: Elzoo.AiBatch.TestCancelBinding,
      tenant: "tenant-a",
      provider: Elzoo.AiBatch.TestProvider,
      provider_config: %{parent: self(), respond: fn _, _ -> {:ok, %{}} end},
      credentials: fn -> {:ok, @secret} end,
      submissions: {Staging, ctx.staging},
      models: [@model],
      max_output_tokens: 1000,
      sink: Sink.to_pid(self())
    ]

    assert {:ok, _} = AiBatch.configure(base)
    assert {:error, :configuration} = AiBatch.configure(base ++ [tenant: "tenant-b"])
    assert {:error, :configuration} = AiBatch.configure(base ++ [max_output_tokens: 500])
  end

  test "W1 an adapter_error outside the exchange is one unknown sink delivery, no credential read, no provider call; no sink address, no delivery (both Adapters)",
       ctx do
    alias Elzoo.AiBatch.{Binding, CancelAdapter, SubmitAdapter}
    parent = self()

    c =
      config(ctx,
        credentials: fn ->
          send(parent, :credential_read)
          {:ok, @secret}
        end,
        respond: fn _, _ -> raise "never" end
      )

    {:ok, a} = admit(c, submission(), "w1")
    :ok = Staging.put(ctx.staging, a)
    flush()
    {:ok, sb} = Binding.load(c.submit_binding, :submit)
    {:ok, cb} = Binding.load(c.cancel_binding, :cancel)
    {:ok, ca} = AiBatch.admit_cancel(c, Conformance.cancel_declaration(@job, "w1-cancel", 10_000))

    cases = [
      {SubmitAdapter, %{binding: sb.digest, arguments: a.arguments},
       {:unknown, :provider_error, %{orphans: []}}},
      {CancelAdapter, %{binding: cb.digest, arguments: ca.arguments}, {:unknown, :provider_error}}
    ]

    for {adapter, good, unknown} <- cases do
      # A binding digest that does not match, arguments that do not decode, and
      # a request without its :binding key (a KeyError inside the send).
      for {name, req} <- [
            {"digest", %{good | binding: "wrong-digest"}},
            {"decode", %{good | arguments: "not-json"}},
            {"raise", Map.delete(good, :binding)}
          ] do
        key = "w1-#{inspect(adapter)}-#{name}"
        req = Map.merge(req, %{context: c, key: key, attempt_id: "att-" <> name})
        assert {:error, :adapter_error, :ai_batch} = adapter.send_effect(req)
        attempt = "att-" <> name
        assert_received {AiBatch, ^key, {:outcome, ^attempt, ^unknown}}
        refute_received {AiBatch, ^key, _}
      end

      # No sink address: the tag is returned and nothing is delivered.
      for req <- [
            %{context: :not_a_config, key: "k", attempt_id: "a"},
            %{context: c, key: nil, attempt_id: "a"},
            %{context: c, key: "k", attempt_id: :a},
            :not_a_request
          ] do
        req = if is_map(req), do: Map.merge(good, req), else: req
        assert {:error, :adapter_error, :ai_batch} = adapter.send_effect(req)
      end

      refute_received {AiBatch, _, _}

      # A sink that raises does not escape the error path.
      raising = %{c | sink: fn _, _ -> raise "sink down" end}
      req = Map.merge(good, %{context: raising, binding: "wrong-digest", key: "k", attempt_id: "a"})
      assert {:error, :adapter_error, :ai_batch} = adapter.send_effect(req)
    end

    refute_received :credential_read
    assert calls(:submit) == 0 and calls(:cancel) == 0
  end

  test "W2 an answer that cannot be sealed is one unknown delivery, never completed and unknown; submit keeps the orphans (both Adapters)",
       ctx do
    alias Elzoo.AiBatch.{Binding, CancelAdapter, SubmitAdapter}
    orphan = %{kind: "file", provider_ref: "file-abc"}

    c =
      config(ctx,
        respond: fn
          :submit, _ -> {:ok, %{provider_job_id: "job-1", orphans: [orphan]}}
          :cancel, _ -> {:ok, :ending}
        end
      )

    {:ok, a} = admit(c, submission(), "w2")
    :ok = Staging.put(ctx.staging, a)
    flush()
    {:ok, sb} = Binding.load(c.submit_binding, :submit)
    {:ok, cb} = Binding.load(c.cancel_binding, :cancel)
    {:ok, ca} = AiBatch.admit_cancel(c, Conformance.cancel_declaration(@job, "w2-cancel", 10_000))
    unsealable = %{c | seal_key: nil}

    assert {:error, :adapter_error, :ai_batch} =
             SubmitAdapter.send_effect(%{
               context: unsealable,
               binding: sb.digest,
               key: a.key,
               attempt_id: "att-seal",
               arguments: a.arguments
             })

    key = a.key
    assert calls(:submit) == 1

    assert_received {AiBatch, ^key,
                     {:outcome, "att-seal", {:unknown, :provider_error, %{orphans: [^orphan]}}}}

    refute_received {AiBatch, ^key, _}

    assert {:error, :adapter_error, :ai_batch} =
             CancelAdapter.send_effect(%{
               context: unsealable,
               binding: cb.digest,
               key: ca.key,
               attempt_id: "att-seal",
               arguments: ca.arguments
             })

    key = ca.key
    assert calls(:cancel) == 1
    assert_received {AiBatch, ^key, {:outcome, "att-seal", {:unknown, :provider_error}}}
    refute_received {AiBatch, ^key, _}
  end

  test "W3 a submit the provider accepted keeps its orphans when capabilities/0 then raises, throws or exits: one unknown delivery (SubmitAdapter send_effect)",
       ctx do
    alias Elzoo.AiBatch.{Binding, FailingCapsProvider, SubmitAdapter}
    orphan = %{kind: "file", provider_ref: "file-abc"}
    on_exit(&FailingCapsProvider.reset/0)

    for mode <- [:raise, :throw, :exit] do
      FailingCapsProvider.reset()

      {:ok, c} =
        AiBatch.configure(
          submit_binding: Elzoo.AiBatch.TestSubmitBinding,
          cancel_binding: Elzoo.AiBatch.TestCancelBinding,
          tenant: "tenant-a",
          provider: FailingCapsProvider,
          provider_config: %{
            parent: self(),
            respond: fn :submit, _ ->
              FailingCapsProvider.fail(mode)
              {:ok, %{provider_job_id: "job-1", orphans: [orphan]}}
            end
          },
          credentials: fn -> {:ok, @secret} end,
          submissions: {Staging, ctx.staging},
          models: [@model],
          max_output_tokens: 1000,
          sink: Sink.to_pid(self())
        )

      {:ok, a} = admit(c, submission(), "w3-#{mode}")
      :ok = Staging.put(ctx.staging, a)
      {:ok, sb} = Binding.load(c.submit_binding, :submit)
      flush()

      assert {:error, :adapter_error, :ai_batch} =
               SubmitAdapter.send_effect(%{
                 context: c,
                 binding: sb.digest,
                 key: a.key,
                 attempt_id: "att-caps",
                 arguments: a.arguments
               })

      key = a.key
      assert calls(:submit) == 1

      assert_received {AiBatch, ^key,
                       {:outcome, "att-caps", {:unknown, :provider_error, %{orphans: [^orphan]}}}}

      refute_received {AiBatch, ^key, _}
    end
  end
end
