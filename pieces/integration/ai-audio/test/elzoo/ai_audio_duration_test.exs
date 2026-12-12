# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/ai_audio_test_helper.exs", __DIR__)

defmodule Elzoo.AiAudioDurationTest do
  use ExUnit.Case, async: true
  import Elzoo.AiAudio.Fixtures
  import Elzoo.AiAudio.Duration

  defp cases,
    do: [
      {"audio/ogg", ogg(), 100},
      {"audio/wav", wave(800), 100},
      {"audio/x-wav", wave(800), 100},
      {"audio/mp4", m4a(), 100},
      {"audio/m4a", m4a(), 100},
      {"audio/webm", webm(), 100}
    ]

  test "exact container timelines, including edit list, granule trim and discard padding" do
    for {mime, bytes, ms} <- cases() do
      assert {:ok, %{duration: {n, d}, billing_units: 1}} = measure(mime, bytes, 1, 1)
      assert n * 1000 == d * ms

      for bad <- [
            <<>>,
            binary_part(bytes, 0, byte_size(bytes) - 1),
            bytes <> <<0>>,
            <<0::64>> <> bytes
          ] do
        assert {:error, :unverifiable_duration} == measure(mime, bad, 1, 120)
      end
    end
  end

  test "WebM tick rounding never bills encoder delay or hides an extra sample" do
    for ticks <- [107.0, 108.0] do
      rounded = replace(webm(), <<0x44, 0x89, 0x88>>, 3, <<ticks::float-64>>)
      assert {:ok, %{duration: {4800, 48000}}} = measure("audio/webm", rounded, 1, 1)
    end

    assert {:ok, %{billing_units: 1}} = measure("audio/webm", webm_seconds(1), 1, 1)
    fractional = webm_seconds(1, <<13_510_000::32>>)
    assert {:ok, %{duration: {48000, 48000}}} = measure("audio/webm", fractional, 1, 1)
    negative = webm_seconds(120, <<-3_277_216::signed-24>>)
    assert {:error, :unverifiable_duration} = measure("audio/webm", negative, 1, 120)
    full = webm_seconds(120)
    assert {:ok, %{billing_units: 120}} = measure("audio/webm", full, 1, 120)
    extra = replace(full, <<0x75, 0xA2, 0x84>>, 3, <<13_479_167::32>>)
    assert {:error, :too_long} = measure("audio/webm", extra, 1, 120)
  end

  # Repeat the synthetic Opus silence packet in one cluster per second.
  defp webm_seconds(seconds, padding \\ <<13_500_000::32>>) do
    <<header::binary-size(40), _::64, segment::binary>> = webm()
    [prefix, _] = :binary.split(segment, <<0x1F43B675::32>>)
    info = replace(prefix, <<0x44, 0x89, 0x88>>, 3, <<seconds * 1000 + 8::float-64>>)

    clusters =
      for second <- 0..(seconds - 1), into: <<>> do
        blocks =
          for i <- 0..49, into: <<>> do
            <<0xA3, 0x87, 0x81, 20 * i::16, 0x80, 0xF8, 0xFF, 0xFE>>
          end

        last =
          if second + 1 == seconds,
            do:
              <<0xA0, 0x8C + byte_size(padding), 0xA1, 0x87, 0x81, 1001::16, 0, 0xF8, 0xFF, 0xFE,
                0x75, 0xA2, 0x80 + byte_size(padding), padding::binary>>,
            else: <<>>

        data = <<0xE7, 0x84, second * 1000::32, blocks::binary, last::binary>>
        <<0x1F43B675::32, 1::2, byte_size(data)::14, data::binary>>
      end

    <<header::binary, 1, byte_size(info <> clusters)::56, info::binary, clusters::binary>>
  end

  test "extensible PCM and high-rate AAC require consistent subtype and clocks" do
    pcm =
      <<"RIFF", 66::little-32, "WAVEfmt ", 40::little-32, 0xFFFE::little-16, 1::little-16,
        48000::little-32, 144_000::little-32, 3::little-16, 24::little-16, 22::little-16,
        24::little-16, 4::little-32, 1::little-32, 0::16, 16::little-16, 0x800000AA00389B71::64,
        "data", 6::little-32, 0::48>>

    assert {:ok, %{duration: {6, 144_000}}} = measure("audio/wav", pcm, 1, 1)

    assert {:error, :unverifiable_duration} =
             measure("audio/wav", replace(pcm, "fmt ", 32, <<3>>), 1, 1)

    high =
      m4a()
      |> replace("mvhd", 20, <<50::32>>)
      |> replace("tkhd", 24, <<50::32>>)
      |> replace("elst", 12, <<50::32>>)
      |> replace("mdhd", 16, <<96000::32>>)
      |> replace("mp4a", 28, <<0::32>>)
      |> replace(<<0x11, 0x88, 0x56, 0xE5, 0>>, 0, <<0x10, 8>>)

    assert {:ok, %{duration: {50, 1000}}} = measure("audio/m4a", high, 1, 1)

    assert {:error, :unverifiable_duration} =
             measure("audio/m4a", replace(high, "mdhd", 16, <<88200::32>>), 1, 1)
  end

  test "unknown, nonfinite, zero, inconsistent clocks, bad CRC, malformed sizes" do
    for {mime, bad} <- [
          {"audio/wav", wave(0)},
          {"audio/wav", replace(wave(1), "fmt ", 12, <<5::32>>)},
          {"audio/ogg", replace(ogg(), "OggS", 6, <<0::64>>) |> replace("OpusHead", 10, <<1, 1>>)},
          {"audio/mp4", replace(m4a(), <<0x11, 0x88, 0x56, 0xE5, 0>>, 0, <<0x15>>)},
          {"audio/mp4", replace(m4a(), "esds", 0, "free")},
          {"audio/mp4", replace(m4a(), "mvhd", 20, <<0::32>>)},
          {"audio/mp4", replace(m4a(), "mdhd", 20, <<2::32>>)},
          {"audio/mp4", replace(m4a(), "stts", 16, <<0::32>>)},
          {"audio/webm", replace(webm(), <<0x44, 0x89, 0x88>>, 3, <<0::64>>)},
          {"audio/webm", replace(webm(), <<0x44, 0x89, 0x88>>, 3, <<0x7FF8000000000001::64>>)},
          {"audio/webm", replace(webm(), <<0x44, 0x89, 0x88>>, 3, <<50.0::float-64>>)}
        ] do
      assert {:error, :unverifiable_duration} == measure(mime, bad, 1, 120)
    end
  end

  test "reject impossible Opus packet lengths before trusting their frame counts" do
    for packet <- [<<0xF2, 0xFF, 0xFE>>, <<0xF3, 0x82, 0xFF>>, <<0xF3, 2, 1>>, <<0xF3, 0x42, 255>>] do
      bytes = :binary.replace(webm(), <<0xF8, 0xFF, 0xFE>>, packet, [:global])
      assert {:error, :unverifiable_duration} == measure("audio/webm", bytes, 1, 120)
    end
  end

  test "byte cap for each media type, exact 120 seconds, and one sample beyond each boundary" do
    oversized = :binary.copy(<<0>>, 25_000_001)

    for {mime, _, _} <- cases(),
        do: assert({:error, :unverifiable_duration} == measure(mime, oversized, 1, 120))

    assert {:ok, %{billing_units: 120}} = measure("audio/wav", wave(960_000), 1, 120)
    assert {:error, :too_long} = measure("audio/wav", wave(960_001), 1, 120)
    assert {:ok, %{billing_units: 1}} = measure("audio/wav", wave(40000), 5, 1)
    assert {:ok, %{billing_units: 2}} = measure("audio/wav", wave(40001), 5, 2)
    assert {:error, :duration_exceeds_reservation} = measure("audio/wav", wave(40001), 5, 1)
  end

  defp replace(bytes, marker, offset, data) do
    {i, _} = :binary.match(bytes, marker)
    n = i + offset
    <<left::binary-size(^n), _::binary-size(byte_size(^data)), right::binary>> = bytes
    left <> data <> right
  end
end
