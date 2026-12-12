# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Duration do
  @moduledoc "Fail-closed container timing. All comparisons and billing use rational seconds."
  alias Elzoo.AiAudio.{Ogg, Mp4, WebM, Request}

  def measure(mime, bytes, unit, reservation)
      when is_binary(bytes) and is_integer(unit) and unit in 1..120 and is_integer(reservation) and
             reservation in 1..120 do
    true = byte_size(bytes) <= Request.max_bytes()

    {n, d} =
      case mime do
        "audio/ogg" -> Ogg.duration(bytes)
        wav when wav in ["audio/wav", "audio/x-wav"] -> wave(bytes)
        mp4 when mp4 in ["audio/mp4", "audio/m4a"] -> Mp4.duration(bytes)
        "audio/webm" -> WebM.duration(bytes)
      end

    true = n > 0 and d > 0
    units = div(n + d * unit - 1, d * unit)

    cond do
      n > 120 * d -> {:error, :too_long}
      units > reservation -> {:error, :duration_exceeds_reservation}
      true -> {:ok, %{duration: {n, d}, billing_units: units}}
    end
  rescue
    _ -> {:error, :unverifiable_duration}
  end

  def measure(_, _, _, _), do: {:error, :unverifiable_duration}

  defp wave(<<"RIFF", size::little-32, "WAVE", chunks::binary>>)
       when size == byte_size(chunks) + 4 do
    %{fmt: fmt, data: bytes} = chunks(chunks, %{}, 0)

    <<tag::little-16, channels::little-16, rate::little-32, bytes_per_sec::little-32,
      align::little-16, bits::little-16, extra::binary>> = fmt

    true = pcm?(tag, extra, bits) and channels in 1..8 and bits in [8, 16, 24, 32]
    true = rate in 1..384_000 and align * 8 == bits * channels and bytes_per_sec == rate * align
    true = rem(bytes, align) == 0
    {bytes, bytes_per_sec}
  end

  defp pcm?(1, extra, _), do: extra in [<<>>, <<0, 0>>]
  # WAVE_FORMAT_EXTENSIBLE with KSDATAFORMAT_SUBTYPE_PCM.
  defp pcm?(
         0xFFFE,
         <<22::little-16, valid::little-16, _mask::32, 1::little-32, 0::16, 16::little-16,
           0x800000AA00389B71::64>>,
         bits
       ),
       do: valid in 1..bits

  defp pcm?(_, _, _), do: false

  defp chunks(<<>>, acc, _), do: acc

  defp chunks(
         <<kind::binary-size(4), n::little-32, data::binary-size(n), rest::binary>>,
         acc,
         count
       )
       when count < 1024 do
    pad = rem(n, 2)
    <<_::binary-size(^pad), tail::binary>> = rest

    updated =
      case kind do
        "fmt " when not is_map_key(acc, :fmt) -> Map.put(acc, :fmt, data)
        "data" when is_map_key(acc, :fmt) and not is_map_key(acc, :data) -> Map.put(acc, :data, n)
        tag when tag in ["JUNK", "LIST", "bext", "fact", "PAD "] -> acc
      end

    chunks(tail, updated, count + 1)
  end
end
