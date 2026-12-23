# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Adapter do
  @moduledoc "Verify again before credentials. Only a local opaque id and keyed digests survive delivery."
  alias Elzoo.AiAudio.{Binding, Config, Outcome, Prepare, Request, Sink}
  @schema "elzoo/ai-audio-request-v1"
  @value_schema "elzoo/ai-audio-completion"
  def failure_tags, do: Outcome.tags()
  def schema, do: @schema

  def validate(bytes, @schema) do
    case Request.decode(bytes) do
      {:ok, _, ^bytes} -> :ok
      _ -> {:error, :schema}
    end
  end

  def validate(_, _), do: {:error, :schema}

  def send_effect(req) do
    with %{context: %Config{} = c, key: key, attempt_id: attempt_id}
         when is_binary(key) and is_binary(attempt_id) <- req,
         {:ok, b} <- Binding.load(c.binding),
         true <- b.digest == req.binding,
         bytes = req.arguments,
         {:ok, ref, ^bytes} <- Request.decode(bytes) do
      result =
        with {:ok, wire, _} <- Prepare.prepare(c, ref),
             {:ok, secret} <- credential(c) do
          exchange(c, wire, secret)
        else
          :error -> {:failure, :credentials_unavailable, %{}}
          {:error, _} -> {:failure, :input_unavailable, %{}}
        end

      finish(c, key, attempt_id, result)
    else
      _ -> deliver_adapter_error(req)
    end
  catch
    _, _ -> deliver_adapter_error(req)
  end

  # A failure outside the exchange still owes the sink its one delivery for
  # the attempt. Without a Config and a binary key and attempt id there is no
  # sink address, and only the tag is returned.
  defp deliver_adapter_error(%{context: %Config{} = c, key: key, attempt_id: attempt_id})
       when is_binary(key) and is_binary(attempt_id) do
    finish(c, key, attempt_id, {:failure, :adapter_error, %{}})
  catch
    _, _ -> failure(:adapter_error)
  end

  defp deliver_adapter_error(_req), do: failure(:adapter_error)

  # The injected Need: {:ok, binary} of 1..1024 printable ASCII bytes, without
  # whitespace or control characters. Anything else, or a raise/throw/exit, is
  # credentials_unavailable. The value is never inspected or interpolated.
  defp credential(%Config{credentials: need}) do
    case need.() do
      {:ok, secret} when is_binary(secret) and byte_size(secret) in 1..1024 ->
        if printable?(secret), do: {:ok, secret}, else: :error

      _ ->
        :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp printable?(<<>>), do: true
  defp printable?(<<c, rest::binary>>) when c in 0x21..0x7E, do: printable?(rest)
  defp printable?(_), do: false

  defp exchange(c, wire, secret) do
    opts = %{credential: secret, receive_timeout_ms: c.receive_timeout_ms}

    case Elzoo.BoundedCall.run(fn -> invoke(c.provider, wire, opts) end, c.total_timeout_ms) do
      {:ok, result} -> result
      {:error, :timeout} -> {:failure, :timeout, %{}}
      _ -> {:failure, :adapter_error, %{}}
    end
  end

  defp invoke(provider, wire, opts) do
    case provider.call(wire, opts) do
      {:ok, exchange} ->
        case provider.decode(exchange, wire) do
          {:ok, text, seconds} -> complete(text, seconds)
          {:failure, tag} -> {:failure, provider_tag(tag), %{}}
          _ -> {:failure, :malformed_response, %{}}
        end

      {:transport, _} = error ->
        {:failure, provider_tag(provider.classify_failure(error)), %{}}

      _ ->
        {:failure, :adapter_error, %{}}
    end
  catch
    _, _ -> {:failure, :adapter_error, %{}}
  end

  defp provider_tag(tag), do: if(tag in Outcome.provider_tags(), do: tag, else: :adapter_error)

  defp complete(text, seconds) do
    usage = %{
      counters: [%{unit: :audio_seconds, amount: seconds}],
      cache_writes: [],
      convention: %{input_includes_cached: false},
      source: if(seconds == :unknown, do: :unknown, else: :provider_reported)
    }

    with true <- is_binary(text) and byte_size(text) <= 1_048_576 and String.valid?(text),
         {:ok, valid} <- Elzoo.AiModel.Usage.validate(usage) do
      {:completed, %{transcript: text, usage: valid}}
    else
      _ -> {:failure, :malformed_response, %{}}
    end
  end

  defp finish(c, key, attempt_id, {:completed, _body} = outcome) do
    digest = digest(c, outcome)
    response_id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    envelope = %{
      "version" => 1,
      "message_id" => key,
      "correlation_id" => key,
      "attempt_id" => attempt_id,
      "outcome" => "completed",
      "dispatch" => "dispatched",
      "value" => %{
        "response_id" => response_id,
        "outcome_digest" => digest,
        "seal" => seal(c, key, attempt_id, response_id, digest)
      },
      "value_schema_id" => @value_schema,
      "value_schema_version" => 1
    }

    # The sink is told last, so a digest or seal that cannot be built never
    # leaves a completed and an unknown delivery for one attempt.
    _ = Sink.deliver(c.sink, key, attempt_id, outcome)
    envelope
  end

  defp finish(c, key, attempt_id, {:failure, tag, meta}) do
    {:ok, contract} = Outcome.contract(tag)

    delivered =
      case contract do
        {:refused, reason} -> {:refused, reason, Map.merge(%{retry_after: nil}, meta)}
        {:unknown, reason} -> {:unknown, reason}
      end

    _ = Sink.deliver(c.sink, key, attempt_id, delivered)
    failure(tag)
  end

  # Detail is a fixed atom: never provider text, a body or an exception.
  defp failure(tag), do: {:error, tag, :ai_audio}

  defp digest(c, outcome),
    do:
      :crypto.mac(:hmac, :sha256, c.seal_key, :erlang.term_to_binary(outcome, [:deterministic]))
      |> Base.encode16(case: :lower)

  @doc "No provider status query in this slice: an unknown outcome stays unknown until reconciliation."
  def poll(_req), do: {:unavailable, :no_status_query}

  def validate_result(
        %{
          "outcome" => "completed",
          "value_schema_id" => @value_schema,
          "value_schema_version" => 1,
          "value" => %{"response_id" => r, "outcome_digest" => d, "seal" => s} = v
        },
        _req
      ) do
    if map_size(v) == 3 and Elzoo.AiModel.text?(r, 256) and hex64?(d) and hex64?(s),
      do: :ok,
      else: :error
  end

  def validate_result(_, _), do: :error

  def authenticate({:unavailable, :no_status_query}, _), do: :ok

  # Process-local integrity of this Adapter's own result, not provider
  # authentication: a forged or post-restart completion fails.
  def authenticate(
        %{
          "attempt_id" => attempt_id,
          "value" => %{"response_id" => r, "outcome_digest" => d, "seal" => s}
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

  defp seal(%Config{seal_key: k}, key, attempt_id, response_id, digest) do
    data =
      Enum.map([key, attempt_id, response_id, digest], &<<byte_size(&1)::32, &1::binary>>)

    :crypto.mac(:hmac, :sha256, k, data) |> Base.encode16(case: :lower)
  end
end
