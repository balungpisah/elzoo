# SPDX-License-Identifier: Apache-2.0
defmodule TranscriptionExample do
  def options(origin) do
    [
      provider: Elzoo.AiAudio.OpenAI,
      provider_config: %{base_url: origin, model: "whisper-1", response_format: "json"}
    ]
  end
end
