# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiText.Prepare do
  @moduledoc false
  # Shared neutral request checking, image resolution, provider translation,
  # and binding validation used by both `Elzoo.AiText` and `Elzoo.AiText.Adapter`.

  alias Elzoo.AiModel.CacheHint
  alias Elzoo.AiText.{Config, Outcome, Schema}

  def load_binding(module, expected_adapter) do
    with {:ok, b} <- Elzoo.EffectIntent.Binding.load(module),
         true <- b.adapter == expected_adapter and b.replay == :none,
         true <- b.operation == "generate",
         true <- b.failures == Outcome.failures(),
         true <- Enum.sort(b.no_send_attestations) == Enum.sort(Outcome.no_send()) do
      {:ok, b}
    else
      _ -> {:error, :binding}
    end
  rescue
    _ -> {:error, :binding}
  end

  def check(%Config{} = c, request) do
    case prepare(c, request) do
      {:error, {:resolve, reason}} -> {:error, reason}
      other -> other
    end
  end

  def prepare(%Config{} = c, request) do
    with :ok <- neutral(c, request),
         {:ok, resolved} <- resolve(c, request) do
      translate(c, resolved)
    end
  end

  defp neutral(c, request) do
    caps = c.provider.capabilities()
    features = caps.features

    cond do
      request.model not in c.models ->
        {:error, :invalid_request}

      request.max_output_tokens > c.max_output_tokens ->
        {:error, :invalid_request}

      request.cache_hint != nil and
          not match?({:ok, _}, CacheHint.validate(request.cache_hint, c.tenant)) ->
        {:error, :invalid_request}

      not options_valid?(request.provider_options, caps.options) ->
        {:error, :invalid_request}

      not schemas_valid?(request) ->
        {:error, :invalid_request}

      unsupported?(request, caps, features) ->
        {:error, :unsupported_feature}

      images(request) != [] and (:image_input not in features or c.artifacts == nil) ->
        {:error, :unsupported_feature}

      true ->
        :ok
    end
  rescue
    _ -> {:error, :invalid_request}
  end

  defp translate(c, request) do
    case c.provider.translate(request, c.provider_config) do
      {:ok, wire} ->
        {:ok, wire}

      {:refused, r} when r in [:invalid_request, :unsupported_feature, :too_large] ->
        {:error, r}

      _ ->
        {:error, :invalid_request}
    end
  rescue
    _ -> {:error, :invalid_request}
  end

  defp images(request),
    do: for(%{parts: parts} <- request.messages, %{type: :image} = p <- parts, do: p)

  # Resolves the image parts in message order; a request without image parts
  # is returned unchanged without a Need call.
  defp resolve(c, request) do
    if images(request) == [] do
      {:ok, request}
    else
      request.messages
      |> Enum.map_reduce({:ok, 0}, fn
        %{parts: parts} = m, acc ->
          {parts, acc} = Enum.map_reduce(parts, acc, &resolve_part(c, &1, &2))
          {%{m | parts: parts}, acc}

        m, acc ->
          {m, acc}
      end)
      |> case do
        {messages, {:ok, _total}} -> {:ok, %{request | messages: messages}}
        {_, {:error, reason}} -> {:error, {:resolve, reason}}
      end
    end
  end

  defp resolve_part(_c, part, {:error, _} = failed), do: {part, failed}
  defp resolve_part(_c, %{type: :text} = part, acc), do: {part, acc}

  defp resolve_part(c, %{type: :image} = part, {:ok, total}) do
    case read(c, part, total) do
      {:ok, bytes} ->
        {%{type: :image, media_type: part.media_type, bytes: bytes},
         {:ok, total + byte_size(bytes)}}

      {:error, reason} ->
        {part, {:error, reason}}
    end
  end

  # One Need call; the answer must be the referenced version, with bytes that
  # match its recorded size and content hash. The bounds are checked before the
  # hash, so an oversized answer is never hashed.
  defp read(c, part, total) do
    bounds = c.image_bounds

    with {:ok, %{record: %{} = r, bytes: bytes}} when is_binary(bytes) <-
           c.artifacts.(%{artifact_id: part.artifact_id, version: part.version}),
         true <- Map.get(r, :artifact_id) == part.artifact_id,
         true <- Map.get(r, :version) == part.version,
         true <- Map.get(r, :size_bytes) == byte_size(bytes),
         {:bounds, true} <-
           {:bounds,
            byte_size(bytes) <= bounds.max_image_bytes and
              total + byte_size(bytes) <= bounds.max_total_image_bytes},
         format when is_integer(format) and format in 1..255 <- Map.get(r, :hash_format),
         true <- Map.get(r, :sha256) == content_hash(format, bytes) do
      # A media type mismatch or an empty image is the caller's fault; it is
      # decided after the hash, so a mismatched empty answer stays unavailable.
      if Map.get(r, :media_type) == part.media_type and bytes != "",
        do: {:ok, bytes},
        else: {:error, :invalid_request}
    else
      {:bounds, false} -> {:error, :too_large}
      _ -> {:error, :input_unavailable}
    end
  rescue
    _ -> {:error, :input_unavailable}
  catch
    _, _ -> {:error, :input_unavailable}
  end

  defp content_hash(format, bytes),
    do: :crypto.hash(:sha256, <<format::8, bytes::binary>>) |> Base.encode16(case: :lower)

  defp unsupported?(r, caps, features) do
    (r.tools != [] and :tools not in features) or
      (r.output_schema != nil and :structured_output not in features) or
      (r.sampling != nil and :sampling not in features) or
      (r.stop_sequences != [] and :stop_sequences not in features) or
      (r.cache_hint != nil and
         (:cache_hint not in features or r.cache_hint.ttl not in caps.cache_ttls)) or
      (r.reasoning != :none and (:reasoning not in features or r.reasoning not in caps.reasoning))
  end

  defp options_valid?(options, declared) do
    Enum.all?(options, fn {k, v} ->
      case Map.fetch(declared, k) do
        {:ok, validator} -> validator.(v) == :ok
        :error -> false
      end
    end)
  end

  defp schemas_valid?(r) do
    Enum.all?([r.output_schema | Enum.map(r.tools, & &1.input_schema)], fn
      nil -> true
      s -> match?({:ok, _}, Schema.build(s))
    end)
  end
end
