# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Request do
  @moduledoc "A canonical staged reference. The wire format admits no inline media or transcript."
  @mimes ~w(audio/ogg audio/wav audio/x-wav audio/mp4 audio/m4a audio/webm)
  @max 25_000_000
  def mime_types, do: @mimes
  def max_bytes, do: @max

  def decode(bytes) when is_binary(bytes) and byte_size(bytes) <= 512 do
    with {:ok, %Jason.OrderedObject{values: pairs}} when length(pairs) == 5 <-
           Jason.decode(bytes, objects: :ordered_objects),
         %{
           "audio_staging_id" => id,
           "hmac_sha256" => mac,
           "byte_size" => n,
           "mime_type" => mime,
           "max_billable_seconds" => limit
         } = ref <- Map.new(pairs),
         true <- is_binary(id) and id =~ ~r/\A[A-Za-z0-9_:-]{1,128}\z/,
         true <- is_binary(mac) and mac =~ ~r/\A[0-9a-f]{64}\z/,
         true <- is_integer(n) and n in 1..@max and mime in @mimes,
         true <- is_integer(limit) and limit in 1..120 do
      {:ok, ref, Jason.encode!(%Jason.OrderedObject{values: Enum.sort(pairs)})}
    else
      _ -> {:error, :invalid_request}
    end
  end

  def decode(bytes) when is_binary(bytes), do: {:error, :too_large}
  def decode(_), do: {:error, :invalid_request}
end
