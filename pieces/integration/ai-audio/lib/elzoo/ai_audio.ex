# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio do
  @moduledoc """
  Reference-only transcription. Start EffectIntent with the admitted identity,
  arguments and deadline and the same trusted Config as adapter_context.
  The host supplies isolated ephemeral staging and a volatile sink.
  """
  alias Elzoo.AiAudio.{Binding, Config, Outcome, Prepare, Provider, Request}

  def configure(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts),
         keys = Keyword.keys(opts),
         true <- length(Enum.uniq(keys)) == length(keys) and :seal_key not in keys,
         c = struct!(Config, Keyword.put(opts, :seal_key, :crypto.strong_rand_bytes(32))),
         {:ok, _} <- Binding.load(c.binding),
         true <- Outcome.verify(),
         true <- Elzoo.AiModel.text?(c.tenant, 256) and not is_nil(c.host_scope),
         true <-
           is_function(c.staged_audio, 2) and is_function(c.sink, 2) and
             is_function(c.credentials, 0),
         true <-
           c.billing_unit_s in 1..120 and c.total_timeout_ms in 1..3_600_000 and
             c.receive_timeout_ms in 1..3_600_000,
         true <- Code.ensure_loaded?(c.provider),
         true <-
           Enum.all?(Provider.behaviour_info(:callbacks), fn {name, n} ->
             function_exported?(c.provider, name, n)
           end) do
      {:ok, c}
    else
      _ -> {:error, :config}
    end
  catch
    _, _ -> {:error, :config}
  end

  def configure(_), do: {:error, :config}

  def admission(%Config{} = c, declaration) do
    with {:ok, _} <- Elzoo.Effect.validate(declaration),
         %{
           "classification" => "untrusted",
           "capability_id" => "integration/ai-audio",
           "operation" => "transcribe",
           "command" => %{
             "schema_id" => "elzoo/ai-audio-request",
             "schema_version" => 1,
             "idempotency_key" => ref,
             "deadline_unix_ms" => deadline,
             "payload" => payload
           }
         } <- declaration,
         true <- Elzoo.AiModel.text?(ref, 256),
         true <- is_integer(deadline) and deadline >= 0,
         {:ok, b} <- Binding.load(c.binding),
         {:ok, _} <- Elzoo.EffectIntent.Binding.recovery_deadline(deadline, b.recovery_grace_ms) do
      with {:ok, request, canonical} <- Request.decode(payload),
           {:ok, _, timing} <- Prepare.prepare(c, request) do
        identity = [c.tenant, b.provider_account, b.id, b.operation, ref]

        {:ok,
         %{
           key: Elzoo.EffectIntent.Model.key(identity),
           identity: identity,
           arguments: canonical,
           deadline: deadline,
           billing_units: timing.billing_units
         }}
      else
        {:error, reason} -> {:error, {:refused, reason}}
      end
    else
      _ -> {:error, :declaration}
    end
  end

  def admission(_, _), do: {:error, :declaration}
end
