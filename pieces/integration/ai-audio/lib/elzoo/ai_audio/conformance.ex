# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Conformance do
  @moduledoc "Shared declaration and scripted provider checks. Count actual transport attempts."
  def declaration(request, ref, deadline) do
    %{
      "capability_id" => "integration/ai-audio",
      "operation" => "transcribe",
      "classification" => "untrusted",
      "command" => %{
        "version" => 1,
        "message_id" => "msg-" <> ref,
        "schema_id" => "elzoo/ai-audio-request",
        "schema_version" => 1,
        "kind" => "command",
        "producer" => %{"unit_id" => "conformance", "port_id" => "out"},
        "idempotency_key" => ref,
        "deadline_unix_ms" => deadline,
        "payload" => Jason.encode!(request)
      }
    }
  end

  def scenarios,
    do: %{
      success: :completed,
      throttled: {:refused, :throttled},
      timeout: {:unknown, :timeout},
      malformed_response: {:unknown, :malformed_response},
      authentication_failed: {:refused, :authentication_failed}
    }

  def check(:success, {:outcome, _, {:completed, %{transcript: text, usage: usage}}}, 1)
      when is_binary(text) do
    case Elzoo.AiModel.Usage.validate(usage) do
      {:ok, %{counters: [%{unit: :audio_seconds}]}} -> :ok
      _ -> :error
    end
  end

  def check(id, {:outcome, _, {:refused, r, _}}, 1), do: match_scenario(id, {:refused, r})
  def check(id, {:outcome, _, {:unknown, r}}, 1), do: match_scenario(id, {:unknown, r})
  def check(_, _, _), do: :error
  defp match_scenario(id, result), do: if(scenarios()[id] == result, do: :ok, else: :error)
end
