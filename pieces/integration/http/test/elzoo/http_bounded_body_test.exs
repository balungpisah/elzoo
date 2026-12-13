# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Http.BoundedBodyTest do
  use ExUnit.Case, async: true

  alias Elzoo.Http.BoundedBody

  defp start, do: {Req.new(), Req.Response.new()}

  defp feed(collector, chunks) do
    Enum.reduce_while(chunks, {:cont, start()}, fn chunk, {_, acc} ->
      case collector.({:data, chunk}, acc) do
        {:cont, acc} -> {:cont, {:cont, acc}}
        {:halt, acc} -> {:halt, {:halt, acc}}
      end
    end)
  end

  test "a body of exactly the cap is kept whole; one more byte halts" do
    collector = BoundedBody.collector(8)

    assert {:cont, {_, response}} = feed(collector, ["abc", "defgh"])
    assert BoundedBody.body(response) == "abcdefgh"
    assert BoundedBody.bytes(response) == 8
    refute BoundedBody.oversize?(response)
    assert response.body == ""

    assert {:halt, {_, over}} = collector.({:data, "i"}, {Req.new(), response})
    assert BoundedBody.oversize?(over)
    assert BoundedBody.bytes(over) == 9
  end

  test ":discard (the default) drops the kept chunks on overflow" do
    assert {:halt, {_, response}} = feed(BoundedBody.collector(4), ["ab", "cde", "never"])
    assert BoundedBody.oversize?(response)
    assert BoundedBody.body(response) == nil
    assert response.private.elzoo_chunks == nil
    assert BoundedBody.bytes(response) == 5
    assert response.body == ""
  end

  test ":keep_prefix keeps the chunks before the overflowing one" do
    collector = BoundedBody.collector(4, on_overflow: :keep_prefix)
    assert {:halt, {_, response}} = feed(collector, ["ab", "cde", "never"])
    assert BoundedBody.oversize?(response)
    assert BoundedBody.body(response) == "ab"
    assert BoundedBody.bytes(response) == 5
  end

  test "a first chunk over the cap keeps nothing under either mode" do
    for opts <- [[], [on_overflow: :keep_prefix]] do
      assert {:halt, {_, response}} = feed(BoundedBody.collector(2, opts), ["abc"])
      assert BoundedBody.oversize?(response)
      assert BoundedBody.body(response) == nil
    end
  end

  test "a response the collector never saw has no body, no bytes and no oversize mark" do
    response = Req.Response.new()
    assert BoundedBody.body(response) == nil
    assert BoundedBody.bytes(response) == 0
    refute BoundedBody.oversize?(response)
  end

  test "empty chunks are kept and count zero bytes" do
    assert {:cont, {_, response}} = feed(BoundedBody.collector(0), ["", ""])
    assert BoundedBody.body(response) == ""
    assert BoundedBody.bytes(response) == 0
  end

  test "collect/4 is the same step as the collector" do
    acc = start()

    for {cap, mode, chunk} <- [
          {3, :discard, "abc"},
          {3, :discard, "abcd"},
          {3, :keep_prefix, "abcd"}
        ] do
      assert BoundedBody.collect({:data, chunk}, acc, cap, mode) ==
               BoundedBody.collector(cap, on_overflow: mode).({:data, chunk}, acc)
    end

    assert BoundedBody.collect({:data, "abcd"}, acc, 3) ==
             BoundedBody.collector(3).({:data, "abcd"}, acc)
  end

  test "a malformed cap or option raises before any request" do
    for {cap, opts, message} <- [
          {-1, [], ~r/\Acap /},
          {1.0, [], ~r/\Acap /},
          {:infinity, [], ~r/\Acap /},
          {1, [on_overflow: :keep], ~r/\Aopts /},
          {1, [other: true], ~r/\Aopts /},
          {1, [on_overflow: :discard, on_overflow: :keep_prefix], ~r/\Aopts /},
          {1, [:discard], ~r/\Aopts /},
          {1, :discard, ~r/\Aopts /}
        ] do
      assert_raise ArgumentError, message, fn -> BoundedBody.collector(cap, opts) end
    end
  end
end
