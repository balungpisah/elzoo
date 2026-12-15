# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiText.Prepare do
  @moduledoc false
  # Shared neutral request checking, image and staged-text resolution, provider
  # translation, and binding validation used by both `Elzoo.AiText` and
  # `Elzoo.AiText.Adapter`.

  alias Elzoo.AiModel.CacheHint
  alias Elzoo.AiText.{Binding, Config, Outcome, Request, Schema}

  @max_text_ref_bytes 4_096
  @max_rendered_text_ref_bytes 4_608
  @text_ref_id ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @hex64 ~r/\A[0-9a-f]{64}\z/

  def load_binding(module, expected_adapter) do
    with {:ok, b} <- Elzoo.EffectIntent.Binding.load(module),
         true <- b.adapter == expected_adapter and b.replay == :none,
         true <- b.operation in ["generate", "generate_reference_only"],
         true <- binding_profile_matches?(module, b),
         true <- b.failures == Outcome.failures(),
         true <- Enum.sort(b.no_send_attestations) == Enum.sort(Outcome.no_send()) do
      {:ok, b}
    else
      _ -> {:error, :binding}
    end
  rescue
    _ -> {:error, :binding}
  end

  def valid_reference_config?(%Config{} = c, b) do
    is_boolean(c.reference_only) and
      Binding.reference_only?(b) == c.reference_only and
      if(c.reference_only,
        do: is_function(c.staged_texts, 2),
        else: c.staged_texts == nil or is_function(c.staged_texts, 2)
      )
  end

  def valid_reference_config?(_, _), do: false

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

  defp binding_profile_matches?(module, %{operation: operation}) do
    if function_exported?(module, :__ai_text_binding__, 0) do
      module.__ai_text_binding__() == %{reference_only: operation == "generate_reference_only"}
    else
      operation == "generate"
    end
  end

  defp neutral(c, request) do
    caps = c.provider.capabilities()
    features = caps.features
    refs = text_refs(request)

    with :ok <- check_config_invariants(c),
         :ok <- if(c.reference_only, do: Request.validate_reference_only(request), else: :ok) do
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

        length(refs) > Request.max_text_refs() ->
          {:error, :too_large}

        not Enum.all?(refs, &valid_text_ref_part?/1) ->
          {:error, :invalid_request}

        unsupported?(request, caps, features) ->
          {:error, :unsupported_feature}

        images(request) != [] and (:image_input not in features or c.artifacts == nil) ->
          {:error, :unsupported_feature}

        refs != [] and not is_function(c.staged_texts, 2) ->
          {:error, :unsupported_feature}

        true ->
          :ok
      end
    end
  rescue
    _ -> {:error, :invalid_request}
  end

  defp check_config_invariants(c) do
    cond do
      not is_boolean(c.reference_only) ->
        {:error, :invalid_request}

      not (is_integer(c.max_request_bytes) and c.max_request_bytes in 1..Request.max_bytes()) ->
        {:error, :invalid_request}

      c.binding != nil and not binding_matches_config?(c) ->
        {:error, :invalid_request}

      c.reference_only and not is_function(c.staged_texts, 2) ->
        {:error, :invalid_request}

      not c.reference_only and c.staged_texts != nil and not is_function(c.staged_texts, 2) ->
        {:error, :invalid_request}

      true ->
        :ok
    end
  end

  defp binding_matches_config?(%Config{binding: binding} = c) do
    case load_binding(binding, Elzoo.AiText.Adapter) do
      {:ok, b} -> valid_reference_config?(c, b)
      _ -> false
    end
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

  defp text_refs(request),
    do: for(%{parts: parts} <- request.messages, %{type: :text_ref} = p <- parts, do: p)

  defp valid_text_ref_part?(
         %{type: :text_ref, id: id, hmac_sha256: hmac, max_bytes: max_bytes} = part
       ) do
    map_size(part) == 4 and is_binary(id) and byte_size(id) in 1..128 and
      Regex.match?(@text_ref_id, id) and
      id not in [".", ".."] and not String.contains?(id, "..") and
      is_binary(hmac) and byte_size(hmac) == 64 and Regex.match?(@hex64, hmac) and
      is_integer(max_bytes) and max_bytes in 1..@max_text_ref_bytes
  end

  defp valid_text_ref_part?(_), do: false

  # Resolves image and text_ref parts in message order; a request without
  # reference parts is returned unchanged without a Need call.
  defp resolve(c, request) do
    has_text_refs = text_refs(request) != []

    if images(request) == [] and not has_text_refs do
      {:ok, request}
    else
      request.messages
      |> Enum.map_reduce({:ok, 0}, fn
        %{parts: parts} = m, {:ok, _} = acc ->
          case Enum.map_reduce(parts, acc, &resolve_part(c, &1, &2)) do
            {resolved_parts, {:ok, _} = next_acc} ->
              {finalize_parts_message(m, resolved_parts), next_acc}

            {resolved_parts, {:error, _} = failed} ->
              {%{m | parts: resolved_parts}, failed}
          end

        m, acc ->
          {m, acc}
      end)
      |> case do
        {messages, {:ok, _total}} ->
          if has_text_refs and resolved_text_bytes(messages) > c.max_request_bytes do
            {:error, {:resolve, :too_large}}
          else
            {:ok, %{request | messages: messages}}
          end

        {_, {:error, reason}} ->
          {:error, {:resolve, reason}}
      end
    end
  end

  # Collapse text-only resolved parts into a plain user text message so
  # text-only providers and message cache breakpoints handle resolved text_refs
  # without requiring :image_input. Keep :parts when images are present.
  defp finalize_parts_message(%{role: :user} = m, resolved_parts) do
    if Enum.all?(resolved_parts, &match?(%{type: :text, text: t} when is_binary(t), &1)) do
      %{role: :user, text: Enum.map_join(resolved_parts, "\n\n", & &1.text)}
    else
      %{m | parts: resolved_parts}
    end
  end

  defp resolved_text_bytes(messages) do
    Enum.reduce(messages, 0, fn
      %{text: text}, acc when is_binary(text) ->
        acc + byte_size(text)

      %{parts: parts}, acc when is_list(parts) ->
        acc +
          Enum.reduce(parts, 0, fn
            %{type: :text, text: text}, pacc when is_binary(text) -> pacc + byte_size(text)
            _, pacc -> pacc
          end)

      _, acc ->
        acc
    end)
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

  defp resolve_part(c, %{type: :text_ref} = part, {:ok, total}) do
    case read_text_ref(c, part) do
      {:ok, rendered} ->
        {%{type: :text, text: rendered}, {:ok, total}}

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

  # One staged_texts Need call; only the fixed @max_text_ref_bytes ceiling is
  # checked before computing the keyed HMAC so oversized payloads are never
  # hashed without leaking exact byte lengths via caller-controlled max_bytes.
  # Constant-time MAC verification runs before per-part max_bytes, emptiness and
  # UTF-8 checks so unauthenticated or tampered records stay :input_unavailable.
  # Raw bytes and hmac_key never escape this function.
  defp read_text_ref(c, part) do
    limit = min(part.max_bytes, @max_text_ref_bytes)

    with {:staged, {:ok, %{id: id, raw_bytes: raw, hmac_key: key, source: src}}}
         when is_binary(raw) and is_binary(key) and byte_size(key) == 32 and is_binary(src) <-
           {:staged, c.staged_texts.(%{id: part.id, tenant: c.tenant}, c.host_scope)},
         true <- id == part.id,
         {:bounds, true} <- {:bounds, byte_size(raw) <= @max_text_ref_bytes},
         {:ok, expected_mac} <- Base.decode16(part.hmac_sha256, case: :lower),
         true <- byte_size(expected_mac) == 32,
         computed_mac = :crypto.mac(:hmac, :sha256, key, raw),
         true <-
           byte_size(computed_mac) == 32 and :crypto.hash_equals(computed_mac, expected_mac),
         {:bounds, true} <- {:bounds, byte_size(raw) <= part.max_bytes},
         {:valid_text, true} <- {:valid_text, byte_size(raw) >= 1 and String.valid?(raw)},
         {:ok, marked} <-
           Elzoo.UntrustedContent.decode(%{
             "schema_id" => "elzoo.untrusted-content.marked",
             "schema_version" => 1,
             "sources" => [src],
             "trust" => "untrusted",
             "max_bytes" => limit,
             "content" => raw
           }),
         {:ok, rendered} <- Elzoo.UntrustedContent.render(marked),
         {:rendered_bounds, true} <-
           {:rendered_bounds, byte_size(rendered) <= @max_rendered_text_ref_bytes} do
      {:ok, rendered}
    else
      {:bounds, false} -> {:error, :too_large}
      {:valid_text, false} -> {:error, :invalid_request}
      {:rendered_bounds, false} -> {:error, :too_large}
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
