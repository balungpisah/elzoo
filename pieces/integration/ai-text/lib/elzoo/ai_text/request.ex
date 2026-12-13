# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiText.Request do
  @moduledoc """
  The text request carried as the Effect command payload (schema
  `elzoo/ai-text-request` version 1): a JSON object with exactly these members.

  - `"version"`: `1`.
  - `"model"`: model identifier, 1..256 bytes.
  - `"messages"`: 1..256 ordered messages. Each is `{"role": "system" | "user" |
    "assistant", "text": string}`, an assistant message may add `"tool_calls":
    [{"id", "name", "arguments": object}]` (earlier proposals echoed back), or
    `{"role": "tool_result", "tool_use_id": id, "text": string, "is_error"?:
    boolean}`. A user message may instead be `{"role": "user", "parts":
    parts}`: 1..64 parts, each `{"type": "text", "text": string}`, `{"type":
    "image", "artifact": {"id": artifact_id, "version": 1..2^31-1},
    "media_type": "image/png" | "image/jpeg" | "image/webp" | "image/gif"}`
    (Contract amendment 2), or `{"type": "text_ref", "staging": {"id": ref_id,
    "hmac_sha256": lowercase_hex64, "max_bytes": 1..4096}}`, at least one an
    image or `text_ref`, at most 8 image parts and at most 8 `text_ref` parts
    in the request (a ninth is `:too_large`). An `artifact_id` is 1..64 bytes
    of letters, digits and `-_.`, never `.` or `..`; a staging `ref_id` is
    1..128 bytes of `[A-Za-z0-9._:-]`, never `.`, `..`, or containing `..`. A
    part of another type, `"parts"` on another role, an `"image"` or
    `"document"` member, and a media type outside the set are
    `:unsupported_feature`; `"text"` with `"parts"`, text parts only (when
    `reference_only: false`), more than 64 parts or a part with a missing or
    extra member are `:invalid_request`. Normalized, a part is
    `%{type: :text, text: t}`, `%{type: :image, artifact_id: id, version: v,
    media_type: m}`, or `%{type: :text_ref, id: id, hmac_sha256: hex64,
    max_bytes: max_bytes}` and the message `%{role: :user, parts: parts}`. The
    request holds references only; `Elzoo.AiText.check/2` resolves them.

    When decoded or validated with `reference_only: true`, any inline user
    text, inline user `text` part, `assistant` message, or `tool_result`
    message is refused `:inline_text_forbidden`, and the sum of `:system`
    message bytes across the request must be at most `4,096` (`:too_large`).
  - `"tools"` (optional): up to 64 `{"name", "description", "input_schema"}`.
    A tool with a `"type"` member (a provider-executed tool) is refused
    `:unsupported_feature`.
  - `"tool_choice"` (optional): `{"type": "auto" | "none" | "any"}` or
    `{"type": "tool", "name": name}`.
  - `"output_schema"` (optional): a JSON Schema object for structured output.
  - `"max_output_tokens"`: 1..1_000_000.
  - `"stop_sequences"` (optional): up to 16 strings of 1..256 bytes.
  - `"sampling"` (optional): `{"temperature"?: 0..2, "top_p"?: 0..1}`, an
    optional neutral feature (providers declare it or refuse it).
  - `"reasoning"` (optional): `"none" | "low" | "medium" | "high" | "max"`.
  - `"cache_hint"` (optional): `{"tenant", "local_key", "ttl", "breakpoints":
    ["tools" | "system" | {"message": index}]}`.
  - `"provider_options"` (optional): an object, validated by the provider.

  `decode/2` and `decode/3` refuse duplicate keys, unknown members, invalid
  UTF-8 and payloads over the byte bound, and return the normalized request
  (atom keys) and the canonical encoding (sorted keys, no whitespace), which is
  the EffectIntent argument bytes. Errors are fixed atoms; nothing is echoed.
  """
  @max_bytes 65_536
  @top ~w(version model messages tools tool_choice output_schema max_output_tokens stop_sequences sampling reasoning cache_hint provider_options)
  @required ~w(version model messages max_output_tokens)
  @reasoning %{"none" => :none, "low" => :low, "medium" => :medium, "high" => :high, "max" => :max}
  @unsupported_members ~w(image document)
  @media_types ~w(image/png image/jpeg image/webp image/gif)
  @max_parts 64
  @max_images 8
  @max_text_refs 8
  @max_text_ref_bytes 4_096
  @max_reference_only_system_bytes 4_096
  @max_version 2_147_483_647
  @text_ref_id ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @hex64 ~r/\A[0-9a-f]{64}\z/

  def max_bytes, do: @max_bytes
  def max_text_refs, do: @max_text_refs
  def max_text_ref_bytes, do: @max_text_ref_bytes
  def max_reference_only_system_bytes, do: @max_reference_only_system_bytes

  @doc """
  Decodes and normalizes payload bytes; `{:ok, request, canonical}` or
  `{:error, reason}`. Accepts `decode(bytes)`, `decode(bytes, max_bytes)`,
  `decode(bytes, opts)` (keyword list with `:reference_only`), or
  `decode(bytes, max_bytes, opts)`.
  """
  def decode(bytes, max_or_opts \\ @max_bytes)

  def decode(bytes, opts) when is_list(opts), do: decode(bytes, @max_bytes, opts)
  def decode(bytes, max), do: decode(bytes, max, [])

  def decode(bytes, max, opts) when is_binary(bytes) and is_integer(max) and is_list(opts) do
    with {:ok, reference_only} <- decode_opts(opts) do
      cond do
        byte_size(bytes) > max ->
          {:error, :too_large}

        not String.valid?(bytes) ->
          {:error, :invalid_request}

        true ->
          with {:ok, ordered} <- json(bytes),
               {:ok, value} <- plain(ordered),
               {:ok, request} <- normalize(value, reference_only),
               :ok <- if(reference_only, do: validate_reference_only(request), else: :ok) do
            canonical = canonical(value)

            if byte_size(canonical) > max,
              do: {:error, :too_large},
              else: {:ok, request, canonical}
          end
      end
    end
  rescue
    _ -> {:error, :invalid_request}
  end

  def decode(_, _, _), do: {:error, :invalid_request}

  @doc """
  Enforces the `reference_only: true` request profile on a decoded request:
  refuses any inline user text, inline user `text` part, `assistant` message,
  or `tool_result` message with `{:error, :inline_text_forbidden}`, and bounds
  total `:system` prompt bytes across all `:system` messages to `4,096` bytes
  (`{:error, :too_large}`).
  Images, tool definitions and forced tool use return `{:error, :unsupported_feature}`.
  """
  def validate_reference_only(%{messages: messages, tools: tools, tool_choice: choice} = req)
      when not is_struct(req) and is_list(messages) and length(messages) > 0 do
    with :ok <- check_no_inline_text(messages) do
      if tools == [] and choice in [:auto, :none],
        do: check_system_bytes(messages),
        else: {:error, :unsupported_feature}
    end
  end

  def validate_reference_only(_), do: {:error, :invalid_request}

  defp check_no_inline_text(messages) do
    Enum.reduce_while(messages, :ok, fn
      %{role: :user, text: _} = m, :ok when not is_struct(m) ->
        {:halt, {:error, :inline_text_forbidden}}

      %{role: :assistant} = m, :ok when not is_struct(m) ->
        {:halt, {:error, :inline_text_forbidden}}

      %{role: :tool_result} = m, :ok when not is_struct(m) ->
        {:halt, {:error, :inline_text_forbidden}}

      %{role: :system, text: text} = m, :ok
      when not is_struct(m) and map_size(m) == 2 and is_binary(text) ->
        {:cont, :ok}

      %{role: :user, parts: parts} = m, :ok
      when not is_struct(m) and map_size(m) == 2 and is_list(parts) and length(parts) > 0 ->
        cond do
          not Enum.all?(parts, &(is_map(&1) and not is_struct(&1))) ->
            {:halt, {:error, :invalid_request}}

          Enum.any?(parts, &match?(%{type: :text}, &1)) ->
            {:halt, {:error, :inline_text_forbidden}}

          Enum.any?(parts, &match?(%{type: :image}, &1)) ->
            {:halt, {:error, :unsupported_feature}}

          Enum.all?(parts, &match?(%{type: :text_ref}, &1)) ->
            {:cont, :ok}

          true ->
            {:halt, {:error, :invalid_request}}
        end

      _, :ok ->
        {:halt, {:error, :invalid_request}}
    end)
  end

  defp check_system_bytes(messages) do
    total =
      Enum.reduce(messages, 0, fn
        %{role: :system, text: text}, acc -> acc + byte_size(text)
        _, acc -> acc
      end)

    if total <= @max_reference_only_system_bytes, do: :ok, else: {:error, :too_large}
  end

  defp decode_opts(opts) do
    with true <- Keyword.keyword?(opts),
         keys = Keyword.keys(opts),
         true <- length(Enum.uniq(keys)) == length(keys),
         true <- Enum.all?(keys, &(&1 == :reference_only)),
         reference_only = Keyword.get(opts, :reference_only, false),
         true <- is_boolean(reference_only) do
      {:ok, reference_only}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp json(bytes) do
    case Jason.decode(bytes, objects: :ordered_objects) do
      {:ok, v} -> {:ok, v}
      _ -> {:error, :invalid_request}
    end
  end

  # Ordered objects to maps, refusing duplicate keys at any depth.
  defp plain(%Jason.OrderedObject{values: kvs}) do
    keys = Enum.map(kvs, &elem(&1, 0))

    if length(Enum.uniq(keys)) == length(keys) do
      Enum.reduce_while(kvs, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
        case plain(v) do
          {:ok, pv} -> {:cont, {:ok, Map.put(acc, k, pv)}}
          e -> {:halt, e}
        end
      end)
    else
      {:error, :invalid_request}
    end
  end

  defp plain(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn v, {:ok, acc} ->
      case plain(v) do
        {:ok, pv} -> {:cont, {:ok, [pv | acc]}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, l} -> {:ok, Enum.reverse(l)}
      e -> e
    end
  end

  defp plain(v), do: {:ok, v}

  @doc "Canonical JSON: object keys sorted, no insignificant whitespace."
  def canonical(map) when is_map(map) do
    inner =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {k, v} -> Jason.encode!(k) <> ":" <> canonical(v) end)

    "{" <> inner <> "}"
  end

  def canonical(list) when is_list(list), do: "[" <> Enum.map_join(list, ",", &canonical/1) <> "]"
  def canonical(v), do: Jason.encode!(v)

  defp normalize(%{} = v, reference_only) do
    cond do
      not Enum.all?(Map.keys(v), &(&1 in @top)) -> {:error, :invalid_request}
      not Enum.all?(@required, &Map.has_key?(v, &1)) -> {:error, :invalid_request}
      v["version"] !== 1 -> {:error, :invalid_request}
      not text?(v["model"], 256) -> {:error, :invalid_request}
      true -> build(v, reference_only)
    end
  end

  defp normalize(_, _), do: {:error, :invalid_request}

  defp build(v, reference_only) do
    with {:ok, messages} <- messages(v["messages"], reference_only),
         :ok <- image_count(messages),
         :ok <- text_ref_count(messages),
         {:ok, tools} <- tools(Map.get(v, "tools", [])),
         {:ok, choice} <- tool_choice(Map.get(v, "tool_choice")),
         {:ok, output} <- object_or_nil(Map.get(v, "output_schema")),
         {:ok, max} <- max_tokens(v["max_output_tokens"]),
         {:ok, stops} <- stops(Map.get(v, "stop_sequences", [])),
         {:ok, sampling} <- sampling(Map.get(v, "sampling")),
         {:ok, reasoning} <- Map.fetch(@reasoning, Map.get(v, "reasoning", "none")),
         {:ok, hint} <- cache_hint(Map.get(v, "cache_hint")),
         {:ok, options} <- object_or_empty(Map.get(v, "provider_options")) do
      {:ok,
       %{
         model: v["model"],
         messages: messages,
         tools: tools,
         tool_choice: choice,
         output_schema: output,
         max_output_tokens: max,
         stop_sequences: stops,
         sampling: sampling,
         reasoning: reasoning,
         cache_hint: hint,
         provider_options: options
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_request}
    end
  end

  defp messages(list, reference_only) when is_list(list) and length(list) in 1..256 do
    collect(list, &message(&1, reference_only))
  end

  defp messages(_, _), do: {:error, :invalid_request}

  defp message(%{} = m, reference_only) do
    cond do
      Enum.any?(@unsupported_members, &Map.has_key?(m, &1)) ->
        {:error, :unsupported_feature}

      Map.has_key?(m, "parts") and m["role"] != "user" ->
        {:error, :unsupported_feature}

      Map.has_key?(m, "parts") ->
        parts_message(m, reference_only)

      m["role"] in ["system", "user"] and keys?(m, ~w(role text)) and text_body?(m["text"]) ->
        {:ok, %{role: String.to_existing_atom(m["role"]), text: m["text"]}}

      m["role"] == "assistant" and keys?(m, ~w(role text), ~w(tool_calls)) and
          text_body?(m["text"]) ->
        with {:ok, calls} <- collect(Map.get(m, "tool_calls", []), &echoed_call/1),
             true <- length(calls) <= 64 do
          {:ok, %{role: :assistant, text: m["text"], tool_calls: calls}}
        else
          _ -> {:error, :invalid_request}
        end

      m["role"] == "tool_result" and keys?(m, ~w(role tool_use_id text), ~w(is_error)) and
        text?(m["tool_use_id"], 256) and text_body?(m["text"]) and
          is_boolean(Map.get(m, "is_error", false)) ->
        {:ok,
         %{
           role: :tool_result,
           tool_use_id: m["tool_use_id"],
           text: m["text"],
           is_error: Map.get(m, "is_error", false)
         }}

      true ->
        {:error, :invalid_request}
    end
  end

  defp message(_, _), do: {:error, :invalid_request}

  defp parts_message(m, reference_only) do
    with true <- keys?(m, ~w(role parts)),
         list when is_list(list) and length(list) in 1..@max_parts <- m["parts"],
         {:ok, parts} <- collect(list, &part/1) do
      cond do
        reference_only and Enum.any?(parts, &(&1.type == :text)) ->
          {:error, :inline_text_forbidden}

        Enum.any?(parts, &(&1.type in [:image, :text_ref])) ->
          {:ok, %{role: :user, parts: parts}}

        true ->
          {:error, :invalid_request}
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_request}
    end
  end

  defp part(%{"type" => "text"} = p) do
    if keys?(p, ~w(type text)) and text_body?(p["text"]),
      do: {:ok, %{type: :text, text: p["text"]}},
      else: {:error, :invalid_request}
  end

  defp part(%{"type" => "image"} = p) do
    with true <- keys?(p, ~w(type artifact media_type)),
         %{"id" => id, "version" => v} = a when map_size(a) == 2 <- p["artifact"],
         true <- artifact_id?(id) and is_integer(v) and v in 1..@max_version,
         m when is_binary(m) <- p["media_type"] do
      if m in @media_types,
        do: {:ok, %{type: :image, artifact_id: id, version: v, media_type: m}},
        else: {:error, :unsupported_feature}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp part(%{"type" => "text_ref"} = p) do
    with true <- keys?(p, ~w(type staging)),
         %{"id" => id, "hmac_sha256" => hmac, "max_bytes" => max_bytes} = s
         when map_size(s) == 3 <- p["staging"],
         true <- text_ref_id?(id),
         true <- hex64?(hmac),
         true <- is_integer(max_bytes) and max_bytes in 1..@max_text_ref_bytes do
      {:ok, %{type: :text_ref, id: id, hmac_sha256: hmac, max_bytes: max_bytes}}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp part(%{"type" => t}) when is_binary(t), do: {:error, :unsupported_feature}
  defp part(_), do: {:error, :invalid_request}

  defp image_count(messages) do
    n =
      messages
      |> Enum.flat_map(&Map.get(&1, :parts, []))
      |> Enum.count(&(&1.type == :image))

    if n <= @max_images, do: :ok, else: {:error, :too_large}
  end

  defp text_ref_count(messages) do
    n =
      messages
      |> Enum.flat_map(&Map.get(&1, :parts, []))
      |> Enum.count(&(&1.type == :text_ref))

    if n <= @max_text_refs, do: :ok, else: {:error, :too_large}
  end

  defp artifact_id?(id),
    do:
      is_binary(id) and byte_size(id) in 1..64 and Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, id) and
        id not in [".", ".."]

  defp text_ref_id?(id),
    do:
      is_binary(id) and byte_size(id) in 1..128 and Regex.match?(@text_ref_id, id) and
        id not in [".", ".."] and not String.contains?(id, "..")

  defp hex64?(v), do: is_binary(v) and byte_size(v) == 64 and Regex.match?(@hex64, v)

  defp echoed_call(%{"id" => id, "name" => name, "arguments" => args} = c)
       when map_size(c) == 3 and is_map(args) do
    if text?(id, 256) and tool_name?(name),
      do: {:ok, %{id: id, name: name, arguments: args}},
      else: {:error, :invalid_request}
  end

  defp echoed_call(_), do: {:error, :invalid_request}

  defp tools(list) when is_list(list) and length(list) <= 64 do
    with {:ok, tools} <- collect(list, &tool/1),
         names = Enum.map(tools, & &1.name),
         true <- length(Enum.uniq(names)) == length(names) do
      {:ok, tools}
    else
      {:error, r} -> {:error, r}
      _ -> {:error, :invalid_request}
    end
  end

  defp tools(_), do: {:error, :invalid_request}

  defp tool(%{"type" => _}), do: {:error, :unsupported_feature}

  defp tool(%{"name" => n, "description" => d, "input_schema" => s} = t)
       when map_size(t) == 3 and is_map(s) do
    if tool_name?(n) and text_body?(d) and byte_size(d) <= 4096,
      do: {:ok, %{name: n, description: d, input_schema: s}},
      else: {:error, :invalid_request}
  end

  defp tool(_), do: {:error, :invalid_request}

  defp tool_choice(nil), do: {:ok, :auto}
  defp tool_choice(%{"type" => "auto"} = c) when map_size(c) == 1, do: {:ok, :auto}
  defp tool_choice(%{"type" => "none"} = c) when map_size(c) == 1, do: {:ok, :none}
  defp tool_choice(%{"type" => "any"} = c) when map_size(c) == 1, do: {:ok, :any}

  defp tool_choice(%{"type" => "tool", "name" => n} = c) when map_size(c) == 2,
    do: if(tool_name?(n), do: {:ok, {:tool, n}}, else: {:error, :invalid_request})

  defp tool_choice(_), do: {:error, :invalid_request}

  defp max_tokens(n) when is_integer(n) and n in 1..1_000_000, do: {:ok, n}
  defp max_tokens(_), do: {:error, :invalid_request}

  defp stops(list) when is_list(list) and length(list) <= 16 do
    if Enum.all?(list, &(is_binary(&1) and byte_size(&1) in 1..256)),
      do: {:ok, list},
      else: {:error, :invalid_request}
  end

  defp stops(_), do: {:error, :invalid_request}

  defp sampling(nil), do: {:ok, nil}

  defp sampling(%{} = s) when map_size(s) in 1..2 do
    ok =
      Enum.all?(s, fn
        {"temperature", t} -> is_number(t) and t >= 0 and t <= 2
        {"top_p", p} -> is_number(p) and p >= 0 and p <= 1
        _ -> false
      end)

    if ok,
      do: {:ok, %{temperature: s["temperature"], top_p: s["top_p"]}},
      else: {:error, :invalid_request}
  end

  defp sampling(_), do: {:error, :invalid_request}

  defp cache_hint(nil), do: {:ok, nil}

  defp cache_hint(%{"tenant" => t, "local_key" => k, "ttl" => ttl, "breakpoints" => bps} = h)
       when map_size(h) == 4 and is_list(bps) do
    with {:ok, points} <- collect(bps, &breakpoint/1) do
      {:ok, %{tenant: t, local_key: k, ttl: ttl, breakpoints: points}}
    end
  end

  defp cache_hint(_), do: {:error, :invalid_request}

  defp breakpoint("tools"), do: {:ok, :tools}
  defp breakpoint("system"), do: {:ok, :system}

  defp breakpoint(%{"message" => i} = b) when map_size(b) == 1 and is_integer(i) and i >= 0,
    do: {:ok, {:message, i}}

  defp breakpoint(_), do: {:error, :invalid_request}

  defp object_or_nil(nil), do: {:ok, nil}
  defp object_or_nil(%{} = o), do: {:ok, o}
  defp object_or_nil(_), do: {:error, :invalid_request}

  defp object_or_empty(nil), do: {:ok, %{}}
  defp object_or_empty(%{} = o) when map_size(o) <= 32, do: {:ok, o}
  defp object_or_empty(_), do: {:error, :invalid_request}

  defp collect(list, fun) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        {:error, r} -> {:halt, {:error, r}}
      end
    end)
    |> case do
      {:ok, l} -> {:ok, Enum.reverse(l)}
      e -> e
    end
  end

  defp collect(_, _), do: {:error, :invalid_request}

  defp keys?(m, required, optional \\ []) do
    keys = Map.keys(m)
    Enum.all?(required, &(&1 in keys)) and Enum.all?(keys, &(&1 in required or &1 in optional))
  end

  defp text?(v, max), do: Elzoo.AiModel.text?(v, max)

  # Message bodies: valid UTF-8, may contain newlines and tabs, at most the payload bound.
  defp text_body?(v), do: is_binary(v) and String.valid?(v) and byte_size(v) <= @max_bytes

  defp tool_name?(n), do: is_binary(n) and Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, n)
end
