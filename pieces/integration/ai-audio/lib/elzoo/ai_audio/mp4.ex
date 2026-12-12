# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Mp4 do
  @moduledoc false

  # Single-track, non-fragmented AAC. Cross-check the presentation timeline
  # against the media clock and sample tables, including a priming edit.
  def duration(<<_::32, "ftyp", _::binary>> = bytes) do
    root = boxes(bytes)
    <<_brand::32, _version::32, _::binary>> = root["ftyp"]
    false = Map.has_key?(root, "moof")
    movie = boxes(root["moov"])
    false = Map.has_key?(movie, "mvex")
    {units, ticks, <<0x10000::32, _::binary-size(76)>>} = timing(movie["mvhd"])
    track = boxes(movie["trak"])
    ^ticks = track_ticks(track["tkhd"])
    mdia = boxes(track["mdia"])
    <<0::64, "soun", _::binary>> = mdia["hdlr"]
    {rate, length, <<_::32>>} = timing(mdia["mdhd"])
    skip = priming(track["edts"], ticks)
    true = skip <= 4096 and length > skip
    true = ticks == div((length - skip) * units + rate - 1, rate)
    minf = boxes(mdia["minf"])
    <<0::32, 1::32, 12::32, "url ", 1::32>> = boxes(minf["dinf"])["dref"]
    table = boxes(minf["stbl"])
    false = Map.has_key?(table, "ctts")

    <<0::32, 1::32, size::32, "mp4a", 0::48, 1::16, 0::16, _::binary-size(14), sample_rate::16,
      0::16, rest::binary>> =
      table["stsd"]

    true = size == 36 + byte_size(rest)
    # The legacy unsigned 16.16 field uses zero at rates above 65535 Hz.
    true = sample_rate == rate or (rate > 65535 and sample_rate == 0)
    ^rate = aac_rate(boxes(rest)["esds"])
    <<0::32, count::32, deltas::binary>> = table["stts"]
    {samples, ^length} = sum_times(deltas, count, 0, 0)
    <<0::32, 1::32, 1::32, ^samples::32, 1::32>> = table["stsc"]
    <<0::32, 1::32, offset::32>> = table["stco"]
    ^offset = media_offset(bytes, 0)
    <<0::32, fixed::32, ^samples::32, sizes::binary>> = table["stsz"]

    total =
      if fixed == 0 do
        true = byte_size(sizes) == samples * 4

        for <<n::32 <- sizes>>, reduce: 0 do
          acc when n > 0 -> acc + n
        end
      else
        <<>> = sizes
        fixed * samples
      end

    true = total == byte_size(root["mdat"])
    {ticks, units}
  end

  # MPEG-4 Systems descriptors have a one-to-four byte expandable length.
  # Accept AAC-LC with 1024 sample frames, no core dependency or active SBR.
  @rates {96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350}
  defp aac_rate(<<0::32, 3, es::binary>>) do
    {<<_id::16, 0::3, _priority::5, 4, config::binary>>, <<>>} = descriptor(es)
    {<<0x40, 0x15, _buffer_and_rates::88, 5, asc::binary>>, <<6, sl::binary>>} = descriptor(config)
    {<<2>>, <<>>} = descriptor(sl)
    {<<2::5, index::4, channels::4, 0::3, extension::binary>>, <<>>} = descriptor(asc)
    true = channels in [1, 2] and extension in [<<>>, <<0x56, 0xE5, 0>>]
    elem(@rates, index)
  end

  defp descriptor(bytes), do: descriptor(bytes, 0, 0)

  defp descriptor(<<1::1, n::7, tail::binary>>, acc, i) when i < 3,
    do: descriptor(tail, acc * 128 + n, i + 1)

  defp descriptor(<<0::1, n::7, tail::binary>>, acc, _) do
    length = acc * 128 + n
    <<data::binary-size(^length), rest::binary>> = tail
    {data, rest}
  end

  defp media_offset(<<_::32, "mdat", _::binary>>, offset), do: offset + 8

  defp media_offset(<<n::32, _::binary-size(n - 4), rest::binary>>, offset),
    do: media_offset(rest, offset + n)

  defp sum_times(<<>>, 0, n, t), do: {n, t}

  defp sum_times(<<count::32, delta::32, rest::binary>>, left, n, t)
       when left in 1..65536 and n + count <= 65536 and count > 0 and delta in 1..1024 do
    true = delta == 1024 or (count == 1 and left == 1)
    sum_times(rest, left - 1, n + count, t + count * delta)
  end

  defp track_ticks(<<0, _::binary-size(19), n::32, _::binary-size(60)>>), do: n
  defp track_ticks(<<1, _::binary-size(27), n::64, _::binary-size(60)>>), do: n

  defp timing(<<0::32, _::64, scale::32, n::32, rest::binary>>)
       when scale > 0 and n in 1..0xFFFFFFFE, do: {scale, n, rest}

  defp timing(<<1, 0::24, _::128, scale::32, n::64, rest::binary>>)
       when scale > 0 and n in 1..0xFFFFFFFFFFFFFFFE, do: {scale, n, rest}

  defp priming(nil, _), do: 0

  defp priming(edit, ticks) do
    case boxes(edit)["elst"] do
      <<0::32, 1::32, ^ticks::32, skip::32, 1::16, 0::16>> -> skip
      <<1, 0::24, 1::32, ^ticks::64, skip::64, 1::16, 0::16>> -> skip
    end
  end

  defp boxes(bytes), do: boxes(bytes, %{}, 0)
  defp boxes(<<>>, acc, _), do: acc

  defp boxes(<<n::32, type::binary-size(4), value::binary-size(n - 8), rest::binary>>, acc, count)
       when count < 1024 and not is_map_key(acc, type),
       do: boxes(rest, Map.put(acc, type, value), count + 1)
end
