# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Binding do
  @moduledoc "Compile-time provider account, binding id and recovery grace for transcription."
  alias Elzoo.AiAudio.{Adapter, Outcome}

  defmacro __using__(opts) do
    quote do
      @audio_descriptor Elzoo.AiAudio.Binding.compile!(unquote(opts))
      def __effect_intent_binding__, do: @audio_descriptor
    end
  end

  def compile!(opts) do
    true = Enum.sort(Keyword.keys(opts)) == [:id, :provider_account, :recovery_grace_ms]

    Elzoo.EffectIntent.Binding.compile!(
      adapter: Adapter,
      id: opts[:id],
      provider_account: opts[:provider_account],
      operation: "transcribe",
      clock: "unix-ms",
      failures: Outcome.failures(),
      no_send_attestations: Outcome.no_send(),
      recovery_grace_ms: opts[:recovery_grace_ms],
      replay: :none
    )
  end

  def load(module) do
    with {:ok, %{operation: "transcribe", adapter: Adapter, replay: :none, clock: "unix-ms"} = b} <-
           Elzoo.EffectIntent.Binding.load(module),
         true <- b.failures == Outcome.failures(),
         true <- Enum.sort(b.no_send_attestations) == Enum.sort(Outcome.no_send()) do
      {:ok, b}
    else
      _ -> {:error, :binding}
    end
  end
end
