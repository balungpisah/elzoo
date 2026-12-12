# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.WebM do
  @moduledoc false

  alias Elzoo.AiAudio.Ogg
  @ns 1_000_000_000

  # A sized segment, one Opus track, no lacing. Check the declared
  # duration against both packet timestamps and the decoded sample clock.
  def duration(bytes) do
    [{0x1A45DFA3, header}, {0x18538067, segment}] = fields(bytes)
    "webm" = one(fields(header), 0x4282)
    children = fields(segment)
    info = fields(one(children, 0x1549A966))
    scale = uint(one(info, 0x2AD7B1, <<1_000_000::24>>))
    true = scale in 1..1_000_000
    {n, d} = Float.ratio(ticks(one(info, 0x4489)))
    entry = fields(one(fields(one(children, 0x1654AE6B)), 0xAE))
    2 = uint(one(entry, 0x83))
    "A_OPUS" = one(entry, 0x86)
    track = uint(one(entry, 0xD7))
    true = track > 0
    skip = Ogg.pre_skip(one(entry, 0x63A2))
    delay = uint(one(entry, 0x56AA, <<0>>))
    true = delay * 48000 == skip * @ns

    {samples, padding, last, frame} =
      for {0x1F43B675, cluster} <- children, reduce: {0, 0, 0, 0} do
        acc ->
          data = fields(cluster)
          base = uint(one(data, 0xE7))
          blocks = Enum.filter(data, fn {id, _} -> id in [0xA3, 0xA0] end)
          true = blocks != []

          Enum.reduce(blocks, acc, fn block, {total, 0, prev, _} ->
            {packet, pad} = unpack(block)
            {^track, <<offset::signed-16, flags, opus::binary>>} = vint(packet, :size)
            0 = Bitwise.band(flags, 6)
            timestamp = (base + offset) * scale
            true = timestamp >= prev and abs(timestamp * 48000 - total * @ns) <= scale * 48000
            size = Ogg.samples(opus)
            true = pad * 48000 < size * @ns
            {total + size, pad, timestamp, size}
          end)
      end

    true = samples > skip and n * scale >= last * d
    actual = frame * @ns + (last - padding) * 48000
    excess = n * scale * 48000 - actual * d
    # Info.Duration can round the packet end in either direction.
    # Bill only playable samples after CodecDelay and DiscardPadding.
    true = abs(excess) < scale * 48000 * d
    discarded = div(padding * 48000 + div(@ns, 2), @ns)
    {samples - skip - discarded, 48000}
  end

  defp unpack({0xA3, packet}), do: {packet, 0}

  defp unpack({0xA0, group}) do
    parts = fields(group)
    # DiscardPadding is signed. Only a trailing (nonnegative) trim is supported.
    <<0::1, _::bitstring>> = padding = one(parts, 0x75A2, <<0>>)
    {one(parts, 0xA1), uint(padding)}
  end

  defp ticks(<<n::float-32>>) when n > 0, do: n
  defp ticks(<<n::float-64>>) when n > 0, do: n
  defp uint(bytes) when byte_size(bytes) in 1..8, do: :binary.decode_unsigned(bytes)

  defp one(fields, tag, default \\ nil) do
    case for({^tag, value} <- fields, do: value) do
      [v] -> v
      [] when not is_nil(default) -> default
    end
  end

  defp fields(bytes), do: fields(bytes, [], 0)
  defp fields(<<>>, acc, _), do: Enum.reverse(acc)

  defp fields(bytes, acc, n) when n < 16384 do
    {tag, tail} = vint(bytes, :id)
    {size, data} = vint(tail, :size)
    <<value::binary-size(^size), rest::binary>> = data
    fields(rest, [{tag, value} | acc], n + 1)
  end

  for width <- 1..8 do
    bits = width * 7
    marker = Bitwise.bsl(1, bits)

    defp vint(<<0::size(unquote(width - 1)), 1::1, value::size(unquote(bits)), rest::binary>>, kind) do
      case kind do
        :size when value < unquote(marker - 1) -> {value, rest}
        :id -> {unquote(marker) + value, rest}
      end
    end
  end
end
