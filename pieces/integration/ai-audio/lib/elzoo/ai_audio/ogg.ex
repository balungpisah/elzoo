# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Ogg do
  @moduledoc false
  import Bitwise

  # A single Opus logical stream, mapping family zero. Reject continuation
  # pages, chained streams and missing EOS rather than infer a duration.
  def duration(bytes) do
    {2, 0, serial, 0, [head], rest} = page(bytes)
    skip = pre_skip(head)

    {0, 0, ^serial, 1,
     [<<"OpusTags", n::little-32, _::binary-size(n), count::little-32, comments::binary>>], audio} =
      page(rest)

    :ok = tags(comments, count)
    {audio_pages(audio, serial, 2, 0) - skip, 48_000}
  end

  def pre_skip(<<"OpusHead", 1, ch, skip::little-16, _rate::little-32, _gain::little-16, 0>>)
      when ch in [1, 2] and skip <= 3840, do: skip

  defp tags(_, 0), do: :ok

  defp tags(<<n::little-32, _::binary-size(n), rest::binary>>, count) when count <= 1024,
    do: tags(rest, count - 1)

  defp audio_pages(bytes, serial, seq, previous) when seq <= 65536 do
    {flags, granule, ^serial, ^seq, packets, rest} = page(bytes)
    lengths = Enum.map(packets, &samples/1)
    total = previous + Enum.sum(lengths)

    case flags do
      0 when granule == total ->
        audio_pages(rest, serial, seq + 1, total)

      4 when rest == <<>> and granule <= total ->
        true = granule > total - List.last(lengths)
        granule
    end
  end

  # RFC 6716 TOC durations, in samples at 48 kHz. No bitrate estimates.
  def samples(<<config::5, _::1, code::2, body::binary>>) do
    frame =
      cond do
        config < 12 -> elem({480, 960, 1920, 2880}, rem(config, 4))
        config < 16 -> elem({480, 960}, rem(config, 2))
        true -> elem({120, 240, 480, 960}, rem(config, 4))
      end

    count =
      case code do
        0 when byte_size(body) <= 1275 ->
          1

        1 ->
          cbr(body, 2)

        2 ->
          vbr(body, 2, 0)

        3 ->
          <<variable::1, padded::1, n::6, data::binary>> = body
          true = n in 1..48
          frames = if padded == 1, do: unpad(data, 0), else: data
          if variable == 1, do: vbr(frames, n, 0), else: cbr(frames, n)
      end

    true = frame * count <= 5760
    frame * count
  end

  # Validate the complete frame layout before trusting the TOC. A zero
  # length frame represents discontinuous transmission.
  defp cbr(bytes, n) when rem(byte_size(bytes), n) == 0 and byte_size(bytes) <= n * 1275, do: n

  defp unpad(<<255, tail::binary>>, acc), do: unpad(tail, acc + 254)

  defp unpad(<<n, data::binary>>, acc) do
    size = byte_size(data) - acc - n
    true = size >= 0
    binary_part(data, 0, size)
  end

  defp vbr(data, 1, used) when (byte_size(data) - used) in 0..1275, do: 1

  defp vbr(<<n, tail::binary>>, count, used) when count > 1 and n < 252,
    do: 1 + vbr(tail, count - 1, used + n)

  defp vbr(<<n, m, tail::binary>>, count, used) when count > 1 and n >= 252,
    do: 1 + vbr(tail, count - 1, used + n + 4 * m)

  defp page(
         <<"OggS", 0, flags, granule::little-64, serial::little-32, seq::little-32,
           checksum::little-32, count, lacing::binary-size(count), data::binary>> = bytes
       )
       when count > 0 do
    sizes = :binary.bin_to_list(lacing)
    n = Enum.sum(sizes)
    <<payload::binary-size(^n), rest::binary>> = data
    <<prefix::binary-size(22), _::32, _::binary>> = bytes
    ^checksum = crc(<<prefix::binary, 0::32, count, lacing::binary, payload::binary>>, 0)
    {flags, granule, serial, seq, packets(sizes, payload, 0, []), rest}
  end

  defp packets([], <<>>, 0, acc), do: Enum.reverse(acc)
  defp packets([255 | tail], bytes, n, acc), do: packets(tail, bytes, n + 255, acc)

  defp packets([last | tail], bytes, n, acc) do
    <<packet::binary-size(^n + ^last), rest::binary>> = bytes
    packets(tail, rest, 0, [packet | acc])
  end

  @table List.to_tuple(
           for byte <- 0..255 do
             Enum.reduce(1..8, byte <<< 24, fn _, r ->
               poly = if (r &&& 0x80000000) != 0, do: 0x04C11DB7, else: 0
               bxor(r <<< 1, poly) &&& 0xFFFFFFFF
             end)
           end
         )
  defp crc(<<>>, acc), do: acc

  defp crc(<<byte, rest::binary>>, acc),
    do: crc(rest, bxor(acc <<< 8 &&& 0xFFFFFFFF, elem(@table, bxor(acc >>> 24, byte))))
end
