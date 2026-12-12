# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Prepare do
  @moduledoc false
  alias Elzoo.AiAudio.Duration

  def prepare(c, ref) do
    mime = ref["mime_type"]

    with {:ok, bytes} <- resolve(c, ref),
         {:ok, timing} <-
           Duration.measure(mime, bytes, c.billing_unit_s, ref["max_billable_seconds"]),
         true <- mime in c.provider.capabilities().mime_types,
         {:ok, wire} <-
           c.provider.translate(%{raw_bytes: bytes, mime_type: mime}, c.provider_config) do
      {:ok, wire, timing}
    else
      false ->
        {:error, :unsupported_feature}

      {:error, reason}
      when reason in [
             :too_long,
             :unverifiable_duration,
             :duration_exceeds_reservation,
             :input_unavailable,
             :unsupported_feature
           ] ->
        {:error, reason}

      _ ->
        {:error, :invalid_request}
    end
  catch
    _, _ -> {:error, :invalid_request}
  end

  defp resolve(c, ref) do
    id = ref["audio_staging_id"]
    mime = ref["mime_type"]

    with {:ok, %{id: ^id, mime_type: ^mime, hmac_key: <<_::256>> = key, raw_bytes: raw}}
         when is_binary(raw) <-
           c.staged_audio.(%{id: id, tenant: c.tenant}, c.host_scope),
         true <- byte_size(raw) == ref["byte_size"],
         mac = :crypto.mac(:hmac, :sha256, key, raw),
         true <- :crypto.hash_equals(mac, Base.decode16!(ref["hmac_sha256"], case: :lower)) do
      {:ok, raw}
    else
      _ -> {:error, :input_unavailable}
    end
  catch
    _, _ -> {:error, :input_unavailable}
  end
end
