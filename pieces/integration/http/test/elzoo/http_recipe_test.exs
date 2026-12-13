# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.HttpRecipeTest do
  # The example reads ELZOO_HTTP_URL from the OS environment.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Elzoo.Http.BoundedBody

  @example Path.expand("../../examples/elzoo/http.exs", __DIR__)

  test "Req sends a real local request and returns the declared response" do
    {url, server} = serve(200, ~s({"accepted":true}))

    assert {:ok, %Req.Response{status: 200, body: ~s({"accepted":true})}} =
             Req.get(url, retry: false, redirect: false, decode_body: false, receive_timeout: 1000)

    assert Task.await(server) =~ "GET / HTTP/1.1"
  end

  test "the example runs against a local endpoint and returns the bounded body" do
    {url, server} = serve(200, "accepted")
    System.put_env("ELZOO_HTTP_URL", url)

    try do
      output = capture_io(fn -> Code.eval_file(@example) end)
      assert output =~ ~s({200, "accepted"})
    after
      System.delete_env("ELZOO_HTTP_URL")
    end

    assert Task.await(server) =~ "GET / HTTP/1.1"
  end

  test "HTTP errors remain responses" do
    {url, server} = serve(503, "unavailable")

    assert {:ok, %Req.Response{status: 503, body: "unavailable"}} =
             Req.get(url, retry: false, redirect: false, decode_body: false)

    Task.await(server)
  end

  describe "slow-drip body: every chunk inside receive_timeout, the whole body slower" do
    # 20 one-byte chunks, 100 ms apart: about 2 s for the whole body.
    @chunks 20
    @gap_ms 100

    test "request_timeout ends a slow-drip body before it completes as a transport timeout" do
      {url, server} = drip(@chunks, @gap_ms)
      started = System.monotonic_time(:millisecond)

      assert {:error, %Req.TransportError{reason: :timeout}} =
               Req.get(url,
                 retry: false,
                 redirect: false,
                 decode_body: false,
                 receive_timeout: 1_000,
                 request_timeout: 500,
                 into: BoundedBody.collector(1_024)
               )

      elapsed = System.monotonic_time(:millisecond) - started
      assert elapsed < @chunks * @gap_ms - 500
      assert {:stopped, sent} = Task.await(server, 5_000)
      assert sent < @chunks
    end

    test "receive_timeout alone is per chunk and lets the whole slow body through" do
      {url, server} = drip(@chunks, @gap_ms)
      started = System.monotonic_time(:millisecond)

      assert {:ok, %Req.Response{status: 200} = response} =
               Req.get(url,
                 retry: false,
                 redirect: false,
                 decode_body: false,
                 receive_timeout: 1_000,
                 into: BoundedBody.collector(1_024)
               )

      assert BoundedBody.body(response) == String.duplicate("x", @chunks)
      assert System.monotonic_time(:millisecond) - started >= (@chunks - 1) * @gap_ms
      assert {:done, @chunks} = Task.await(server, 5_000)
    end

    # The pinned Finch tests request_timeout after a socket read returns, and first accepts a read
    # that returns only the end of the response. A body with no content-length that is not chunked
    # ends when the server closes the connection.
    test "a close-delimited end after request_timeout is a success within one receive_timeout" do
      opts = [
        retry: false,
        redirect: false,
        decode_body: false,
        receive_timeout: 1_000,
        request_timeout: 500,
        into: BoundedBody.collector(1_024)
      ]

      # All body bytes at once, the close 900 ms later: after request_timeout (500 ms), inside
      # the read that started before it (receive_timeout 1,000 ms).
      {url, server} = close_delimited("abc", 900)
      started = System.monotonic_time(:millisecond)
      assert {:ok, %Req.Response{status: 200} = response} = Req.get(url, opts)
      elapsed = System.monotonic_time(:millisecond) - started
      assert BoundedBody.body(response) == "abc"
      assert elapsed >= 900 and elapsed < 500 + 1_000
      assert :closed = Task.await(server, 5_000)

      # The close 2,000 ms later: the read waits one receive_timeout, then the call is a timeout.
      {url, server} = close_delimited("abc", 2_000)
      started = System.monotonic_time(:millisecond)
      assert {:error, %Req.TransportError{reason: :timeout}} = Req.get(url, opts)
      assert System.monotonic_time(:millisecond) - started < 500 + 1_000 + 250
      Task.await(server, 5_000)
    end
  end

  describe "oversize body" do
    @cap 65_536
    # The declared length is far over the cap; a client that reads it all gets 64 MiB.
    @declared 64 * 1_048_576

    test "the collector halts at the cap and keeps nothing; the server stops sending early" do
      {url, server} = endless(@declared)

      assert {:ok, %Req.Response{status: 200} = response} =
               Req.get(url,
                 retry: false,
                 redirect: false,
                 decode_body: false,
                 receive_timeout: 1_000,
                 request_timeout: 5_000,
                 into: BoundedBody.collector(@cap)
               )

      assert BoundedBody.oversize?(response)
      assert BoundedBody.body(response) == nil
      assert response.body == ""
      assert BoundedBody.bytes(response) > @cap
      assert {:stopped, sent} = Task.await(server, 10_000)
      assert sent < @declared
    end

    test "on_overflow: :keep_prefix keeps at most the cap, a prefix of what was sent" do
      {url, server} = endless(@declared)

      assert {:ok, %Req.Response{status: 200} = response} =
               Req.get(url,
                 retry: false,
                 redirect: false,
                 decode_body: false,
                 receive_timeout: 1_000,
                 request_timeout: 5_000,
                 into: BoundedBody.collector(@cap, on_overflow: :keep_prefix)
               )

      assert BoundedBody.oversize?(response)
      prefix = BoundedBody.body(response)
      assert is_binary(prefix) and byte_size(prefix) in 1_024..@cap
      assert prefix == binary_part(pattern(byte_size(prefix)), 0, byte_size(prefix))
      assert {:stopped, sent} = Task.await(server, 10_000)
      assert sent < @declared
    end
  end

  # One response with a fixed body.
  defp serve(status, body) do
    respond(fn socket ->
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} Test\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}"
      )
    end)
  end

  # Headers at once, then one byte every gap_ms.
  defp drip(chunks, gap_ms) do
    respond(fn socket ->
      :ok =
        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ncontent-length: #{chunks}\r\nconnection: close\r\n\r\n"
        )

      Enum.reduce_while(1..chunks, {:done, chunks}, fn n, done ->
        Process.sleep(gap_ms)

        case :gen_tcp.send(socket, "x") do
          :ok -> {:cont, done}
          {:error, _} -> {:halt, {:stopped, n - 1}}
        end
      end)
    end)
  end

  # No content-length and not chunked: the body ends when the server closes, close_ms after it.
  defp close_delimited(body, close_ms) do
    respond(fn socket ->
      :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nconnection: close\r\n\r\n" <> body)
      Process.sleep(close_ms)
      :closed
    end)
  end

  # A declared length far over the cap; 16 KiB writes until the client closes.
  defp endless(declared) do
    respond(fn socket ->
      :ok =
        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ncontent-length: #{declared}\r\nconnection: close\r\n\r\n"
        )

      # A small first write and a pause, so the client has a prefix before the flood.
      :ok = :gen_tcp.send(socket, pattern(1_024))
      Process.sleep(50)
      write(socket, binary_part(pattern(1_024 + 16_384), 1_024, 16_384), 1_024, declared)
    end)
  end

  defp write(_socket, _chunk, sent, declared) when sent >= declared, do: {:done, sent}

  defp write(socket, chunk, sent, declared) do
    case :gen_tcp.send(socket, chunk) do
      :ok -> write(socket, chunk, sent + byte_size(chunk), declared)
      {:error, _} -> {:stopped, sent}
    end
  end

  defp pattern(n), do: :binary.copy("0123456789abcdef", div(n + 15, 16)) |> binary_part(0, n)

  defp respond(reply) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, {_, port}} = :inet.sockname(listener)

    server =
      Task.async(fn ->
        try do
          {:ok, socket} = :gen_tcp.accept(listener, 5000)

          try do
            request = headers(socket, "")
            result = reply.(socket)
            if result == :ok, do: request, else: result
          after
            :gen_tcp.close(socket)
          end
        after
          :gen_tcp.close(listener)
        end
      end)

    {"http://127.0.0.1:#{port}/", server}
  end

  defp headers(socket, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      buffer
    else
      {:ok, chunk} = :gen_tcp.recv(socket, 0, 5000)
      headers(socket, buffer <> chunk)
    end
  end
end
