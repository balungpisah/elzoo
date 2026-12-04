# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiText.Conformance do
  @moduledoc """
  The provider conformance kit of the text interface: provider-neutral scenario
  data plus plain functions (no ExUnit macro, no test-only dependency), exported
  with the interface so every provider Piece, and every consumer that copies
  one, runs the same expectations.

  For each scenario a provider's own test supplies a stub response in the
  provider's documented format that realizes the scenario's `stub` meaning
  (the kit never sees provider formats, stub servers or fixtures), drives one
  call through `Elzoo.AiText` and the EffectIntent owner, and passes the
  delivery received by the sink and the number of HTTP requests the stub
  observed to `check/3`, which returns `:ok` or `{:error, scenario, reason}`.

  Stub meanings (`stub` field): `:text` (content `text/0`, a natural stop, full
  usage), `:length`, `:refusal`, `:other_finish` (a provider-specific stop
  reason outside the neutral set), `:tool_call` (one call of `lookup` with
  arguments `{"q": "x"}`), `:tool_invalid_json` (arguments that are not valid
  JSON or not an object), `:tool_schema_mismatch` (`{"q": 5}`),
  `:structured` (`{"answer": 42}`), `:structured_mismatch`
  (`{"answer": "forty-two"}`), `:no_usage` (a valid completion without a usage
  object), `:malformed_success` (a 2xx body without a response id or stop
  reason), `:timeout` (a transport timeout after the request was sent),
  `:throttled` (the provider's documented rate-limit status with a 7-second
  retry-after), `:overloaded` (its documented overload status) and
  `:server_error` (its documented internal-error status).

  `image_scenarios/0` (Contract amendment 2) is offered only to a provider that
  declares `:image_input`, apart from `scenarios/0`: `:image_input` sends one
  user message with a text part and one PNG image part (`image/0`, a 1×1 PNG)
  by reference; the provider's test configures `artifacts: image_need()`, the
  Need double that answers that reference, and realizes stub `:text`. The kit
  checks the completion; the provider's test checks that its wire request
  carries the `image/0` bytes.

  Deadline scenario (`deadline_scenarios/0`, apart from `scenarios/0`):
  `:stall_past_total` with stub meaning `:stall`. The provider's test merges
  `deadline_options/0` (`receive_timeout_ms` 1,000, `total_timeout_ms` 2,000)
  into its `configure/1` options. Its stub records the request, then keeps the
  response open past 10 × `total_timeout_ms`: a function plug sleeps in steps of
  `drip_interval_ms/0`; a loopback socket sends a 200 head and then one chunked
  body byte every `drip_interval_ms/0`, so no single wait reaches the receive
  timeout. The test measures `elapsed_ms` from `:dispatch` to the sink delivery
  and observes `exchange_stopped` by the time the delivery arrived: for a plug,
  the process that ran the plug is dead; for a socket, the client closed the
  connection. It passes both to `check_deadline/4`. The kit keeps no stub
  server and no process.
  """

  @text "Conformance reply."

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

  @answer_schema %{
    "type" => "object",
    "properties" => %{"answer" => %{"type" => "integer"}},
    "required" => ["answer"],
    "additionalProperties" => false
  }

  @scenarios [
    %{id: :text_completion, stub: :text, extra: %{}},
    %{id: :finish_length, stub: :length, extra: %{}},
    %{id: :finish_refusal, stub: :refusal, extra: %{}},
    %{id: :finish_other, stub: :other_finish, extra: %{}},
    %{id: :tool_well_formed, stub: :tool_call, extra: %{"tools" => [@lookup]}},
    %{id: :tool_invalid_json, stub: :tool_invalid_json, extra: %{"tools" => [@lookup]}},
    %{id: :tool_schema_invalid, stub: :tool_schema_mismatch, extra: %{"tools" => [@lookup]}},
    %{id: :structured_valid, stub: :structured, extra: %{"output_schema" => @answer_schema}},
    %{
      id: :structured_invalid,
      stub: :structured_mismatch,
      extra: %{"output_schema" => @answer_schema}
    },
    %{id: :usage_omitted, stub: :no_usage, extra: %{}},
    %{id: :malformed_success, stub: :malformed_success, extra: %{}},
    %{id: :timeout_after_send, stub: :timeout, extra: %{}},
    %{id: :throttled, stub: :throttled, extra: %{}},
    %{id: :overloaded, stub: :overloaded, extra: %{}},
    %{id: :server_error, stub: :server_error, extra: %{}}
  ]

  # A 1x1 PNG.
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
       )
  @image_id "conformance-image"

  @image_scenarios [
    %{
      id: :image_input,
      stub: :text,
      extra: %{
        "messages" => [
          %{"role" => "system", "text" => "Answer briefly."},
          %{
            "role" => "user",
            "parts" => [
              %{"type" => "text", "text" => "Describe the image."},
              %{
                "type" => "image",
                "artifact" => %{"id" => @image_id, "version" => 1},
                "media_type" => "image/png"
              }
            ]
          }
        ]
      }
    }
  ]

  @deadline_scenarios [%{id: :stall_past_total, stub: :stall, extra: %{}}]
  @deadline_options [receive_timeout_ms: 1_000, total_timeout_ms: 2_000]
  @drip_interval_ms 250
  # The total bound of `deadline_options/0` plus a margin for scheduling.
  @deadline_margin_ms 1_000

  def text, do: @text
  def scenarios, do: @scenarios
  def ids, do: Enum.map(@scenarios, & &1.id)
  def image_scenarios, do: @image_scenarios

  @doc "The image bytes of the `:image_input` scenario."
  def image, do: @png

  @doc "The artifact read Need double of `:image_input`: answers its one reference as `Elzoo.Artifact.get/4` does."
  def image_need do
    record = %{
      artifact_id: @image_id,
      version: 1,
      hash_format: 1,
      sha256: Base.encode16(:crypto.hash(:sha256, <<1, @png::binary>>), case: :lower),
      size_bytes: byte_size(@png),
      media_type: "image/png"
    }

    fn
      %{artifact_id: @image_id, version: 1} -> {:ok, %{record: record, bytes: @png}}
      _ -> {:error, :not_found}
    end
  end

  @doc "The deadline scenario, apart from `scenarios/0` (see the module documentation)."
  def deadline_scenarios, do: @deadline_scenarios

  @doc "The `configure/1` options of a deadline scenario."
  def deadline_options, do: @deadline_options

  @doc "The step, in ms, of a stalling or dripping stub; below the receive timeout of `deadline_options/0`."
  def drip_interval_ms, do: @drip_interval_ms

  def scenario(id),
    do: Enum.find(@scenarios ++ @image_scenarios ++ @deadline_scenarios, &(&1.id == id))

  @doc "The scenario's request object (the interface's request JSON) for `model`."
  def request(id, model) do
    %{extra: extra} = scenario(id)

    Map.merge(
      %{
        "version" => 1,
        "model" => model,
        "messages" => [
          %{"role" => "system", "text" => "Answer briefly."},
          %{"role" => "user", "text" => "Conformance prompt."}
        ],
        "max_output_tokens" => 256
      },
      extra
    )
  end

  @doc "A `core/effect` declaration carrying `request` for logical reference `ref`."
  def declaration(request, ref, deadline_unix_ms) do
    %{
      "capability_id" => "integration/ai-text",
      "operation" => "generate",
      "classification" => "untrusted",
      "command" => %{
        "version" => 1,
        "message_id" => "msg-" <> ref,
        "schema_id" => "elzoo/ai-text-request",
        "schema_version" => 1,
        "kind" => "command",
        "producer" => %{"unit_id" => "conformance", "port_id" => "out"},
        "idempotency_key" => ref,
        "deadline_unix_ms" => deadline_unix_ms,
        "payload" => Elzoo.AiText.Request.canonical(request)
      }
    }
  end

  @doc """
  Checks the sink delivery (`{:outcome, attempt_id, outcome}`) and the number of
  HTTP requests the provider's stub observed for scenario `id`.
  """
  def check(id, delivery, requests) do
    cond do
      Enum.find(@scenarios ++ @image_scenarios, &(&1.id == id)) == nil ->
        {:error, id, :unknown_scenario}

      requests != 1 ->
        {:error, id, {:requests, requests}}

      true ->
        expect(id, outcome(delivery)) |> result(id)
    end
  end

  @doc """
  Checks a deadline scenario: the sink delivery, the number of HTTP requests the
  stub observed, the time from `:dispatch` to the delivery and whether the
  exchange had stopped (see the module documentation). Returns `:ok` or
  `{:error, scenario, reason}`.
  """
  def check_deadline(id, delivery, requests, %{elapsed_ms: e, exchange_stopped: stopped}) do
    total = Keyword.fetch!(@deadline_options, :total_timeout_ms)

    cond do
      not Enum.any?(@deadline_scenarios, &(&1.id == id)) -> {:error, id, :unknown_scenario}
      requests != 1 -> {:error, id, {:requests, requests}}
      outcome(delivery) != {:unknown, :timeout} -> {:error, id, :outcome}
      not (is_integer(e) and e <= total + @deadline_margin_ms) -> {:error, id, :elapsed}
      stopped != true -> {:error, id, :exchange_running}
      true -> :ok
    end
  end

  def check_deadline(id, _, _, _), do: {:error, id, :observation}

  defp outcome({:outcome, _attempt, outcome}), do: outcome
  defp outcome(other), do: {:no_outcome, other}

  defp result(:ok, _), do: :ok
  defp result({:error, reason}, id), do: {:error, id, reason}

  defp expect(:text_completion, {:completed, c}) do
    with :ok <- is(c.content == @text, :content),
         :ok <- is(c.finish == :stop, :finish),
         :ok <- is(c.tool_proposals == [] and c.structured == nil, :extras),
         :ok <- is(c.usage.source == :provider_reported, :usage_source),
         :ok <- is(is_integer(Elzoo.AiModel.Usage.amount(c.usage, :output_tokens)), :usage) do
      is(is_binary(c.provenance.response_id), :provenance)
    end
  end

  defp expect(:image_input, {:completed, c}) do
    with :ok <- is(c.content == @text, :content) do
      is(c.finish == :stop, :finish)
    end
  end

  defp expect(:finish_length, {:completed, c}), do: is(c.finish == :length, :finish)
  defp expect(:finish_refusal, {:completed, c}), do: is(c.finish == :refusal, :finish)
  defp expect(:finish_other, {:completed, c}), do: is(match?({:other, _}, c.finish), :finish)

  defp expect(:tool_well_formed, {:completed, c}) do
    with :ok <- is(c.finish == :tool_calls, :finish) do
      case c.tool_proposals do
        [%{name: "lookup", arguments: %{"q" => "x"}, malformed: nil}] -> :ok
        _ -> {:error, :proposal}
      end
    end
  end

  defp expect(:tool_invalid_json, {:completed, c}) do
    case c.tool_proposals do
      [%{name: "lookup", arguments: nil, malformed: m}] when m in [:invalid_json, :not_an_object] ->
        :ok

      _ ->
        {:error, :proposal}
    end
  end

  defp expect(:tool_schema_invalid, {:completed, c}) do
    case c.tool_proposals do
      [%{name: "lookup", arguments: nil, malformed: :schema_mismatch}] -> :ok
      _ -> {:error, :proposal}
    end
  end

  defp expect(:structured_valid, {:completed, c}),
    do: is(c.structured == {:valid, %{"answer" => 42}}, :structured)

  defp expect(:structured_invalid, {:completed, c}),
    do: is(c.structured == {:invalid, :schema_mismatch}, :structured)

  defp expect(:usage_omitted, {:completed, c}) do
    with :ok <- is(c.usage.source == :unknown, :usage_source) do
      is(Elzoo.AiModel.Usage.amount(c.usage, :output_tokens) == :unknown, :usage)
    end
  end

  defp expect(:malformed_success, o), do: is(o == {:unknown, :malformed_response}, :outcome)
  defp expect(:timeout_after_send, o), do: is(o == {:unknown, :timeout}, :outcome)

  defp expect(:throttled, o),
    do: is(o == {:refused, :throttled, %{retry_after: 7}}, :outcome)

  defp expect(:overloaded, o), do: is(match?({:refused, :overloaded, _}, o), :outcome)
  defp expect(:server_error, o), do: is(o == {:unknown, :provider_error}, :outcome)
  defp expect(_, _), do: {:error, :outcome}

  defp is(true, _), do: :ok
  defp is(_, reason), do: {:error, reason}
end
