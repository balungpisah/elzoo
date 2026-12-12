# SPDX-License-Identifier: Apache-2.0
defmodule AudioExampleBinding do
  use Elzoo.AiAudio.Binding, id: "voice-v1", provider_account: "speech", recovery_grace_ms: 1000
end
