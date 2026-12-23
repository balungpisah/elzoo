# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiBatch.Adapter do
  @moduledoc """
  Shared parts of the two `delivery/effect-intent` Adapters of the batch
  interface (`Elzoo.AiBatch.SubmitAdapter`, `Elzoo.AiBatch.CancelAdapter`): the
  result envelope, the volatile sink delivery, the process-local seal and the
  result checks. Failure details are fixed atoms; the completed envelope carries
  only the provider job id, a digest of the typed outcome and the seal.
  Credentials, prompts, outputs and submission bytes never enter EffectIntent
  state.
  """
  alias Elzoo.AiBatch.{Config, Sink}
  alias Elzoo.AiText.Outcome

  @doc false
  def failure_tags, do: Outcome.tags()

  @doc false
  def provider_tag(tag), do: if(tag in Outcome.provider_tags(), do: tag, else: :adapter_error)

  @doc false
  def meta(m) do
    case m do
      %{retry_after: s} when is_integer(s) and s >= 0 and s <= 86_400 -> %{retry_after: s}
      _ -> %{retry_after: nil}
    end
  end

  @doc false
  def completed(c, key, attempt_id, reference, outcome, value_schema) do
    digest = digest(outcome)

    envelope = %{
      "version" => 1,
      "message_id" => key,
      "correlation_id" => key,
      "attempt_id" => attempt_id,
      "outcome" => "completed",
      "dispatch" => "dispatched",
      "value" => %{
        "reference" => reference,
        "outcome_digest" => digest,
        "seal" => seal(c, key, attempt_id, reference, digest)
      },
      "value_schema_id" => value_schema,
      "value_schema_version" => 1
    }

    # The sink is told last, so a digest or seal that cannot be built never
    # leaves a completed and an unknown delivery for one attempt.
    _ = Sink.deliver(c.sink, key, attempt_id, outcome)
    envelope
  end

  @doc false
  # The failure path: deliver the typed outcome built by `shape` from the
  # Contract outcome of `tag`, then return the declared failure tag.
  def failed(c, key, attempt_id, tag, shape) do
    {:ok, contract} = Outcome.contract(tag)
    _ = Sink.deliver(c.sink, key, attempt_id, shape.(contract))
    failure(tag)
  end

  @doc false
  def failure(tag), do: {:error, tag, :ai_batch}

  @doc false
  def validate_result(
        %{
          "outcome" => "completed",
          "value_schema_id" => schema,
          "value_schema_version" => 1,
          "value" => %{"reference" => r, "outcome_digest" => d, "seal" => s} = v
        },
        schema
      ) do
    # The reference is the provider job id (submit and cancel results).
    if map_size(v) == 3 and
         Elzoo.AiModel.text?(r, Elzoo.AiModel.Job.max_provider_job_id_bytes()) and hex64?(d) and
         hex64?(s),
       do: :ok,
       else: :error
  end

  def validate_result(_, _), do: :error

  @doc false
  def authenticate({:unavailable, :no_status_query}, _), do: :ok

  def authenticate(
        %{
          "attempt_id" => attempt_id,
          "value" => %{"reference" => r, "outcome_digest" => d, "seal" => s}
        },
        %{key: key, attempt_id: attempt_id, context: %Config{} = c}
      )
      when is_binary(s) do
    expected = seal(c, key, attempt_id, r, d)

    if byte_size(s) == byte_size(expected) and :crypto.hash_equals(s, expected),
      do: :ok,
      else: :error
  rescue
    _ -> :error
  end

  def authenticate(_, _), do: :error

  defp hex64?(v), do: is_binary(v) and byte_size(v) == 64 and v =~ ~r/\A[0-9a-f]+\z/

  defp digest(outcome),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(outcome, [:deterministic]))
      |> Base.encode16(case: :lower)

  # Process-local integrity of this Adapter's own result, not provider
  # authentication: a forged or post-restart completion fails.
  defp seal(%Config{seal_key: k}, key, attempt_id, reference, digest) do
    data = Enum.map([key, attempt_id, reference, digest], &<<byte_size(&1)::32, &1::binary>>)
    :crypto.mac(:hmac, :sha256, k, data) |> Base.encode16(case: :lower)
  end
end

defmodule Elzoo.AiBatch.SubmitAdapter do
  @moduledoc """
  The `delivery/effect-intent` Adapter of one batch submission. Order inside the
  send task: binding and manifest checks (the manifest's body length within
  `max_create_wire_bytes`); the host's submission store keyed by intent key
  (one fetch through `runtime/bounded-call` in the plain form on the send task's node, bounded by `store_timeout_ms`),
  binding digest and manifest digest; length and SHA-256 of the returned bytes
  against the manifest; then the credential Need (a failure is
  `credentials_unavailable`, the only result of the attested no-send set
  `Elzoo.AiText.Outcome.no_send/0` that the batch path reaches, retried after
  `:rearm`); exactly one provider `submit/2` with
  **exactly those bytes** and the manifest's provider metadata (no translation
  or encoding happens here: the body was prepared once at admission); the
  envelope; the volatile sink. A missing or mismatched body is `adapter_error`
  before the credential is read (nothing is sent, but the batch Adapter has no
  no-send tag for it, so the result is conservatively unknown). The Adapter
  never retries.

  Delivered outcomes: `{:submitted, %{job_ref, item_count, orphans}}`,
  `{:refused, reason, %{retry_after, orphans}}`, `{:unknown, reason, %{orphans}}`.
  """
  alias Elzoo.AiBatch.{Adapter, Binding, Config, Submission}

  @schema "elzoo/ai-batch-manifest-v1"
  @value_schema "elzoo/ai-batch-submitted"

  def failure_tags, do: Adapter.failure_tags()
  def schema, do: @schema

  def validate(bytes, @schema) do
    case Submission.decode_manifest(bytes) do
      {:ok, _} -> :ok
      _ -> {:error, :schema}
    end
  end

  def validate(_, _), do: {:error, :schema}

  def send_effect(req) do
    with %{context: %Config{} = c, key: key, attempt_id: attempt_id}
         when is_binary(key) and is_binary(attempt_id) <- req,
         {:ok, b} <- Binding.load(c.submit_binding, :submit),
         true <- b.digest == req.binding,
         true <- is_binary(req.arguments),
         {:ok, manifest} <- Submission.decode_manifest(req.arguments),
         true <- manifest.wire_bytes <= c.max_create_wire_bytes,
         {:ok, bytes} <- fetch(c, key, req.binding, Submission.sha256(req.arguments)),
         true <- Submission.matches?(manifest, bytes) do
      wire = %{body: bytes, meta: manifest.provider_meta}

      case Elzoo.AiBatch.credential(c) do
        {:ok, secret} ->
          c
          |> exchange(wire, secret)
          |> finish(c, key, attempt_id, manifest.item_count)

        _ ->
          finish({:failure, :credentials_unavailable, %{}}, c, key, attempt_id, 0)
      end
    else
      _ -> local_failure(req)
    end
  rescue
    _ -> local_failure(req)
  catch
    _, _ -> local_failure(req)
  end

  # The store fetch runs through `runtime/bounded-call` in the plain form
  # under `store_timeout_ms`, in a process of its own on the send task's node,
  # never linked to the caller, whatever `call_supervisor` names: this Adapter
  # invokes `module.fetch/3` on this node, so a store registered by name here
  # is found as before; where the key and digests go from there is the
  # host-supplied store's decision. A store that blocks, raises, exits, is
  # killed or answers otherwise before the fetch process is ended is the same
  # local failure as a missing body (nothing sent, no credential read), and
  # the caller keeps no message of the fetch.
  defp fetch(%Config{submissions: {module, server}} = c, key, binding_digest, manifest_digest) do
    digests = %{binding_digest: binding_digest, manifest_digest: manifest_digest}

    case Elzoo.BoundedCall.run(
           fn -> safe_fetch(module, server, key, digests) end,
           c.store_timeout_ms
         ) do
      {:ok, {:ok, bytes}} when is_binary(bytes) -> {:ok, bytes}
      _ -> :error
    end
  catch
    _, _ -> :error
  end

  defp safe_fetch(module, server, key, digests) do
    module.fetch(server, key, digests)
  catch
    _, _ -> :error
  end

  # A failure outside the exchange (binding, manifest, lookup, digest or
  # checks, or an exception in the send): the outcome is reported unknown
  # because the batch Adapter has no no-send tag for it, and the sink still
  # gets its one delivery for the attempt. Without a Config and a binary key
  # and attempt id there is no sink address, and only the tag is returned.
  defp local_failure(%{context: %Config{} = c, key: key, attempt_id: attempt_id})
       when is_binary(key) and is_binary(attempt_id) do
    finish({:failure, :adapter_error, %{}}, c, key, attempt_id, 0)
  rescue
    _ -> Adapter.failure(:adapter_error)
  catch
    _, _ -> Adapter.failure(:adapter_error)
  end

  defp local_failure(_), do: Adapter.failure(:adapter_error)

  # Exactly one provider submission. Every exception after the credential was
  # read is adapter_error (unknown): bytes may have reached transport.
  defp exchange(c, wire, secret) do
    case Elzoo.AiBatch.bounded(c, fn ->
           c.provider.submit(wire, Elzoo.AiBatch.call_opts(c, secret))
         end) do
      {:error, :timeout} ->
        {:failure, :timeout, %{orphans: []}}

      {:ok, result} ->
        submitted(result)

      _ ->
        {:failure, :adapter_error, %{}}
    end
  rescue
    _ -> {:failure, :adapter_error, %{}}
  catch
    _, _ -> {:failure, :adapter_error, %{}}
  end

  defp submitted(result) do
    case result do
      {:ok, %{provider_job_id: id, orphans: orphans}} ->
        if orphans?(orphans) and
             Elzoo.AiModel.text?(id, Elzoo.AiModel.Job.max_provider_job_id_bytes()),
           do: {:ok, id, orphans},
           else: {:failure, :malformed_response, %{orphans: valid_orphans(orphans)}}

      {:failure, tag, meta} when is_map(meta) ->
        {:failure, Adapter.provider_tag(tag), meta}

      _ ->
        {:failure, :adapter_error, %{}}
    end
  rescue
    _ -> {:failure, :adapter_error, %{}}
  catch
    _, _ -> {:failure, :adapter_error, %{}}
  end

  defp finish({:ok, id, orphans}, c, key, attempt_id, count) do
    provider = c.provider.capabilities().provider

    {:ok, job_ref} =
      Elzoo.AiModel.Job.validate_ref(%{
        provider: provider,
        provider_job_id: id,
        submitted_at: System.system_time(:millisecond)
      })

    outcome = {:submitted, %{job_ref: job_ref, item_count: count, orphans: orphans}}
    Adapter.completed(c, key, attempt_id, id, outcome, @value_schema)
  rescue
    # The provider answered but the result cannot be built or sealed: unknown,
    # with the provider's orphans kept. Nothing has reached the sink yet.
    _ -> finish({:failure, :adapter_error, %{orphans: orphans}}, c, key, attempt_id, count)
  catch
    _, _ -> finish({:failure, :adapter_error, %{orphans: orphans}}, c, key, attempt_id, count)
  end

  defp finish({:failure, tag, meta}, c, key, attempt_id, _count) do
    orphans = valid_orphans(Map.get(meta, :orphans, []))

    Adapter.failed(c, key, attempt_id, tag, fn
      {:refused, reason} -> {:refused, reason, Map.put(Adapter.meta(meta), :orphans, orphans)}
      {:unknown, reason} -> {:unknown, reason, %{orphans: orphans}}
    end)
  end

  @doc false
  def orphans?(list) do
    is_list(list) and not List.improper?(list) and length(list) <= 1024 and
      Enum.all?(list, fn o ->
        Elzoo.AiModel.exact_keys?(o, [:kind, :provider_ref]) and Elzoo.AiModel.text?(o.kind, 64) and
          Elzoo.AiModel.text?(o.provider_ref, 256)
      end)
  end

  # An orphan list that fails validation is reported as one opaque record so an
  # orphan is never silently dropped.
  defp valid_orphans([]), do: []

  defp valid_orphans(list),
    do:
      if(orphans?(list),
        do: list,
        else: [%{kind: "unreported", provider_ref: "invalid-orphan-list"}]
      )

  @doc "No provider status query for a lost submission: an unknown outcome stays unknown."
  def poll(_req), do: {:unavailable, :no_status_query}

  def validate_result(envelope, _req), do: Adapter.validate_result(envelope, @value_schema)
  def authenticate(observation, req), do: Adapter.authenticate(observation, req)
end

defmodule Elzoo.AiBatch.CancelAdapter do
  @moduledoc """
  The `delivery/effect-intent` Adapter of one cancel request. Order: binding and
  argument checks; the credential Need (a failure is `credentials_unavailable`,
  the only result of the attested no-send set `Elzoo.AiText.Outcome.no_send/0`
  that the batch path reaches, retried after `:rearm`);
  exactly one provider `cancel/2`; the envelope; the volatile sink. Delivered
  outcomes: `{:cancelled, job_state}` (the provider acknowledged the request),
  `{:refused, reason, %{retry_after}}`, `{:unknown, reason}`. A later status
  observation of `:ending` or `{:ended, _}` is not a ground for this attempt.
  """
  alias Elzoo.AiBatch.{Adapter, Binding, Config}

  @schema "elzoo/ai-batch-cancel-v1"
  @value_schema "elzoo/ai-batch-cancelled"

  def failure_tags, do: Adapter.failure_tags()
  def schema, do: @schema

  def validate(bytes, @schema) when is_binary(bytes) do
    case Elzoo.AiBatch.decode_cancel_arguments(bytes) do
      {:ok, _job_ref, ^bytes} -> :ok
      _ -> {:error, :schema}
    end
  end

  def validate(_, _), do: {:error, :schema}

  def send_effect(req) do
    with %{context: %Config{} = c, key: key, attempt_id: attempt_id}
         when is_binary(key) and is_binary(attempt_id) <- req,
         {:ok, b} <- Binding.load(c.cancel_binding, :cancel),
         true <- b.digest == req.binding,
         {:ok, job_ref, canonical} <- Elzoo.AiBatch.cancel_arguments(c, req.arguments),
         true <- canonical == req.arguments do
      case Elzoo.AiBatch.credential(c) do
        {:ok, secret} ->
          c |> exchange(job_ref.provider_job_id, secret) |> finish(c, key, attempt_id, job_ref)

        _ ->
          finish({:failure, :credentials_unavailable, %{}}, c, key, attempt_id, job_ref)
      end
    else
      _ -> local_failure(req)
    end
  rescue
    _ -> local_failure(req)
  catch
    _, _ -> local_failure(req)
  end

  # As in the submit Adapter: a failure outside the exchange still owes the
  # sink its one delivery when the request names a sink address.
  defp local_failure(%{context: %Config{} = c, key: key, attempt_id: attempt_id})
       when is_binary(key) and is_binary(attempt_id) do
    finish({:failure, :adapter_error, %{}}, c, key, attempt_id, nil)
  rescue
    _ -> Adapter.failure(:adapter_error)
  catch
    _, _ -> Adapter.failure(:adapter_error)
  end

  defp local_failure(_), do: Adapter.failure(:adapter_error)

  defp exchange(c, id, secret) do
    case Elzoo.AiBatch.bounded(c, fn ->
           c.provider.cancel(id, Elzoo.AiBatch.call_opts(c, secret))
         end) do
      {:error, :timeout} -> {:failure, :timeout, %{}}
      {:ok, result} -> cancelled(result)
      _ -> {:failure, :adapter_error, %{}}
    end
  rescue
    _ -> {:failure, :adapter_error, %{}}
  catch
    _, _ -> {:failure, :adapter_error, %{}}
  end

  defp cancelled(result) do
    case result do
      {:ok, state} ->
        case Elzoo.AiModel.Job.validate_state(state) do
          {:ok, state} -> {:ok, state}
          _ -> {:failure, :malformed_response, %{}}
        end

      {:failure, tag, meta} when is_map(meta) ->
        {:failure, Adapter.provider_tag(tag), meta}

      _ ->
        {:failure, :adapter_error, %{}}
    end
  rescue
    _ -> {:failure, :adapter_error, %{}}
  catch
    _, _ -> {:failure, :adapter_error, %{}}
  end

  defp finish({:ok, state}, c, key, attempt_id, job_ref),
    do:
      Adapter.completed(
        c,
        key,
        attempt_id,
        job_ref.provider_job_id,
        {:cancelled, state},
        @value_schema
      )

  defp finish({:failure, tag, meta}, c, key, attempt_id, _job_ref) do
    Adapter.failed(c, key, attempt_id, tag, fn
      {:refused, reason} -> {:refused, reason, Adapter.meta(meta)}
      {:unknown, reason} -> {:unknown, reason}
    end)
  end

  @doc "No cancel receipt exists: an unknown cancel stays unknown."
  def poll(_req), do: {:unavailable, :no_status_query}

  def validate_result(envelope, _req), do: Adapter.validate_result(envelope, @value_schema)
  def authenticate(observation, req), do: Adapter.authenticate(observation, req)
end
