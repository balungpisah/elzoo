# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Config do
  @moduledoc "Trusted construction settings. Use Elzoo.AiAudio.configure/1."
  @derive {Inspect, only: []}
  @enforce_keys [
    :binding,
    :provider,
    :provider_config,
    :tenant,
    :host_scope,
    :staged_audio,
    :sink,
    :credentials,
    :seal_key
  ]
  defstruct @enforce_keys ++
              [billing_unit_s: 1, receive_timeout_ms: 30_000, total_timeout_ms: 90_000]
end
