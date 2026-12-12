# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiText.Config do
  @moduledoc "Trusted construction Config (see `Elzoo.AiText.configure/1`); Inspect shows no secret, Need or sink."
  @enforce_keys [
    :binding,
    :tenant,
    :provider,
    :provider_config,
    :credentials,
    :models,
    :max_request_bytes,
    :max_output_tokens,
    :receive_timeout_ms,
    :sink,
    :seal_key
  ]
  # Optional keys of Contract amendment 2; struct!/2 callers that name only the
  # enforced keys get no artifact Need, so a request with image parts is refused.
  # The total bound, call_supervisor (ELZ-473), and reference-only staged text
  # options are optional for the same reason: Elzoo.AiBatch.text_config/1 builds
  # this struct with struct!/2.
  defstruct @enforce_keys ++
              [
                artifacts: nil,
                image_bounds: %{max_image_bytes: 5_242_880, max_total_image_bytes: 20_971_520},
                total_timeout_ms: 600_000,
                call_supervisor: nil,
                reference_only: false,
                staged_texts: nil,
                host_scope: nil
              ]

  defimpl Inspect do
    def inspect(c, _opts) do
      "#Elzoo.AiText.Config<binding: #{Kernel.inspect(c.binding)}, provider: " <>
        "#{Kernel.inspect(c.provider)}, models: #{length(c.models)}, redacted>"
    end
  end
end
