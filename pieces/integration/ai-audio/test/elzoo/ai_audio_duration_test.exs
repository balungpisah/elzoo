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
      {"audio/webm", webm(), 108}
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
