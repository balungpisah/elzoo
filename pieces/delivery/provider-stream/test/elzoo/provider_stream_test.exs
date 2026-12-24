# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/provider_stream_test_helper.exs", __DIR__)

defmodule Elzoo.ProviderStreamTest do
  # The recorded streams were recorded through OpenRouter's Anthropic-compatible
  # endpoint, routed to Anthropic, except the one of `direct_recording`, which
  # came from Anthropic's own endpoint (see the PROVENANCE.md of each fixture
  # directory). They are Monitored observations replayed by a loopback peer,
  # not the provider's Contract. Each case below runs over real HTTP/1.1
  # against that peer.
  use ExUnit.Case, async: true
  alias Elzoo.AiModel.{StreamChunk, Usage}
  alias Elzoo.ProviderStream.{Chunk, Fixture, Peer, Protocol, Refusal}

  # Hand-built, not recorded: an `error` event in the format of Anthropic's
  # "Streaming messages" page (Error events). No such event was recorded.
  @hand_built_error ~s(event: error\ndata: {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}\n\n)

  defp texts(frames), do: for(%{chunk: %{kind: :text_delta, payload: t}} <- frames, do: t)

  defp kinds(frames), do: Enum.map(frames, & &1.chunk.kind)

  describe "text_only" do
    test "text frames in order, each acknowledged before the next, then complete" do
      origin = Peer.start(Fixture.whole(Fixture.read("text.sse")))

      task =
        Fixture.run(
          Fixture.read("text.ai-text.json"),
          Fixture.holding_sink(),
          Fixture.settings(),
          origin
        )

      frames = Fixture.release(task, 25, fn _ -> 20 end)
      assert {:complete, result} = Task.await(task)

      assert_receive {:request, ^origin, head, body}
      assert head =~ ~r/\APOST \/v1\/messages HTTP\/1.1\r\n/
      assert Jason.decode!(body) == Fixture.upstream("text")
      refute_receive {:request, _, _, _}, 100

      assert Enum.map(frames, & &1.seq) == Enum.to_list(0..24)
      assert Enum.all?(frames, &(&1.chunk.seq == &1.seq))
      assert Enum.join(texts(frames)) == result.content

      for f <- frames do
        assert {:ok, _} = StreamChunk.validate(f.chunk)
        assert {:ok, _} = Chunk.validate(f.chunk)
      end

      assert result.tool_calls == []
      assert result.finish == :stop
      assert Usage.amount(result.usage, :input_uncached_tokens) == 37
      assert Usage.amount(result.usage, :output_tokens) == 93
      assert Usage.amount(result.usage, :cache_read_tokens) == 0
      assert result.usage.cache_writes == [%{ttl: "provider_default", amount: 0}]
      assert result.usage.source == :provider_reported

      assert result.provenance == %{
               model_ref: %{
                 provider: "anthropic",
                 model_id: "claude-haiku-5-5",
                 wire_surface: "messages"
               },
               provider_model: "anthropic/claude-haiku-5.5",
               response_id: "msg_011CgzXnzKALMgLi5HCHiogj",
               request_id: "req_loopback_1",
               provider_piece: "delivery/provider-stream"
             }
    end

    test "a refused request reaches neither the credential function nor the peer" do
      origin = Peer.start(Fixture.whole(Fixture.read("text.sse")))
      base = Jason.decode!(Fixture.read("text.ai-text.json"))
      [system, user] = base["messages"]

      cases = [
        {"{", :invalid_request},
        {Jason.encode!(Map.put(base, "messages", [%{"role" => "user", "image" => "x"}])),
         :unsupported_feature},
        {Jason.encode!(Map.put(base, "output_schema", %{"type" => "object"})),
         :unsupported_feature},
        {Jason.encode!(Map.put(base, "sampling", %{"temperature" => 0.5})), :unsupported_feature},
        {Jason.encode!(Map.put(base, "reasoning", "low")), :unsupported_feature},
        {Jason.encode!(Map.put(base, "stop_sequences", ["x"])), :unsupported_feature},
        {Jason.encode!(Map.put(base, "provider_options", %{"a" => 1})), :unsupported_feature},
        {Jason.encode!(
           Map.put(base, "cache_hint", %{
             "tenant" => "t",
             "local_key" => "k",
             "ttl" => "5m",
             "breakpoints" => ["system"]
           })
         ), :unsupported_feature},
        {Jason.encode!(Map.put(base, "messages", [user, system])), :unsupported_feature},
        {Jason.encode!(
           Map.put(base, "messages", [
             system,
             %{
               "role" => "user",
               "parts" => [
                 %{"type" => "text", "text" => "Describe it."},
                 %{
                   "type" => "image",
                   "artifact" => %{"id" => "img", "version" => 1},
                   "media_type" => "image/png"
                 }
               ]
             }
           ])
         ), :unsupported_feature},
        {Jason.encode!(Map.put(base, "model", "claude-other")), :invalid_request},
        {Jason.encode!(
           Map.put(base, "messages", [user, %{"role" => "assistant", "text" => ""}, user])
         ), :invalid_request}
      ]

      for {payload, reason} <- cases do
        task = Fixture.run(payload, Fixture.acking_sink(), Fixture.settings(), origin)
        assert Task.await(task) == {:refused, reason}
      end

      refute_received :credentials_read
      refute_receive {:request, _, _, _}, 200
    end

    test "assistant tool calls and tool results translate to the documented blocks" do
      origin = Peer.start(Fixture.whole(Fixture.read("text.sse")))
      base = Jason.decode!(Fixture.read("tool.ai-text.json"))
      [system, user] = base["messages"]
      call = %{"id" => "toolu_1", "name" => "save_note", "arguments" => %{"title" => "a"}}

      messages = [
        system,
        user,
        %{"role" => "assistant", "text" => "", "tool_calls" => [call]},
        %{
          "role" => "tool_result",
          "tool_use_id" => "toolu_1",
          "text" => "saved",
          "is_error" => true
        },
        %{"role" => "tool_result", "tool_use_id" => "toolu_1", "text" => "again"}
      ]

      payload = Jason.encode!(%{base | "messages" => messages, "tool_choice" => %{"type" => "any"}})
      task = Fixture.run(payload, Fixture.acking_sink(), Fixture.settings(), origin)
      assert {:complete, _} = Task.await(task)
      assert_receive {:request, ^origin, _, body}
      sent = Jason.decode!(body)
      assert sent["tool_choice"] == %{"type" => "any"}

      assert Enum.drop(sent["messages"], 1) == [
               %{
                 "role" => "assistant",
                 "content" => [
                   %{
                     "type" => "tool_use",
                     "id" => "toolu_1",
                     "name" => "save_note",
                     "input" => %{"title" => "a"}
                   }
                 ]
               },
               %{
                 "role" => "user",
                 "content" => [
                   %{
                     "type" => "tool_result",
                     "tool_use_id" => "toolu_1",
                     "content" => "saved",
                     "is_error" => true
                   },
                   %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "again"}
                 ]
               }
             ]
    end

    test "a first frame later than two seconds is collected" do
      origin =
        Peer.start(fn s ->
          Process.sleep(2_500)
          Fixture.whole(Fixture.read("text.sse")).(s)
        end)

      task =
        Fixture.run(
          Fixture.read("text.ai-text.json"),
          Fixture.holding_sink(),
          Fixture.settings(total_timeout_ms: 30_000, receive_timeout_ms: 10_000),
          origin
        )

      frames = Fixture.release(task, 25, fn _ -> 20 end)
      assert Enum.map(frames, & &1.seq) == Enum.to_list(0..24)
      assert {:complete, _} = Task.await(task)
    end

    test "a run that ends before the wanted frames is named" do
      origin =
        Peer.start(fn s ->
          :gen_tcp.send(s, "HTTP/1.1 529 Overloaded\r\ncontent-length: 0\r\n\r\n")
        end)

      task =
        Fixture.run(
          Fixture.read("text.ai-text.json"),
          Fixture.holding_sink(),
          Fixture.settings(),
          origin
        )

      error = assert_raise RuntimeError, fn -> Fixture.release(task, 1, fn _ -> 20 end) end
      assert error.message =~ "{:refused, :overloaded, %{"
    end
  end

  describe "tool_call_split" do
    test "pieces cut inside events give tool_start, nine deltas and a complete call" do
      sse = Fixture.read("tool.sse")
      pieces = for <<piece::binary-size(97) <- sse>>, do: piece
      pieces = pieces ++ [binary_part(sse, 97 * length(pieces), rem(byte_size(sse), 97))]
      assert Enum.any?(pieces, &(not String.ends_with?(&1, "\n\n")))

      origin =
        Peer.start(fn s ->
          Peer.head(s)
          for p <- pieces, do: Peer.chunk(s, p) && Process.sleep(1)
          Peer.finish(s)
        end)

      task =
        Fixture.run(
          Fixture.read("tool.ai-text.json"),
          Fixture.holding_sink(),
          Fixture.settings(),
          origin
        )

      # The tool_start frame is held longest: no delta may be offered meanwhile.
      frames = Fixture.release(task, 14, &if(&1.chunk.kind == :tool_start, do: 400, else: 20))
      assert {:complete, result} = Task.await(task)
      assert_receive {:request, ^origin, _, body}
      assert Jason.decode!(body) == Fixture.upstream("tool")

      assert kinds(frames) ==
               List.duplicate(:text_delta, 4) ++ [:tool_start] ++ List.duplicate(:tool_delta, 9)

      [start, first_delta | _] = Enum.drop(frames, 4)

      assert start.chunk.payload == %{
               index: 1,
               id: "toolu_01Cj23WuFfcxzpBvktwJhJET",
               name: "save_note"
             }

      assert {:ok, _} = Chunk.validate(start.chunk)
      assert {:error, :stream_chunk} = StreamChunk.validate(start.chunk)
      assert first_delta.chunk.payload.index == 1

      deltas = for %{chunk: %{kind: :tool_delta} = c} <- frames, do: c
      assert Enum.all?(deltas, &match?({:ok, _}, StreamChunk.validate(&1)))
      assert Enum.all?(deltas, &(&1.payload.index == 1 and &1.payload.delta != ""))

      assert [%{id: "toolu_01Cj23WuFfcxzpBvktwJhJET", name: "save_note", arguments_json: args}] =
               result.tool_calls

      assert args == Enum.map_join(deltas, & &1.payload.delta)
      message = Jason.decode!(Fixture.read("tool.message.json"))
      assert [%{"input" => input}] = for(%{"type" => "tool_use"} = b <- message["content"], do: b)
      assert Jason.decode!(args) == input
      assert result.content == "Saving your tomato watering reminder now."
      assert result.finish == :tool_calls
    end
  end

  describe "cut_in_tool_call" do
    setup do
      prefix = Fixture.through(Fixture.read("tool.sse"), "input_json_delta", 5)
      assert String.ends_with?(prefix, "\"}}\n\n")
      %{prefix: prefix}
    end

    test "connection closed after a tool delta is incomplete transport", %{prefix: prefix} do
      origin =
        Peer.start(fn s ->
          Peer.head(s)
          Peer.chunk(s, prefix)
          Process.sleep(50)
          :gen_tcp.close(s)
        end)

      task =
        Fixture.run(
          Fixture.read("tool.ai-text.json"),
          Fixture.acking_sink(),
          Fixture.settings(),
          origin
        )

      assert Task.await(task) == {:incomplete, :transport}
      assert :tool_start in kinds(Fixture.offered())
    end

    test "body ended normally after a tool delta is incomplete missing_completion", %{
      prefix: prefix
    } do
      origin = Peer.start(Fixture.whole(prefix))

      task =
        Fixture.run(
          Fixture.read("tool.ai-text.json"),
          Fixture.acking_sink(),
          Fixture.settings(),
          origin
        )

      assert Task.await(task) == {:incomplete, :missing_completion}
      assert Enum.count(kinds(Fixture.offered()), &(&1 == :tool_delta)) == 5
    end
  end

  describe "slow_consumer" do
    test "one unacknowledged frame holds the stream; a sink that never returns times out and closes" do
      parent = self()

      sink = fn frame ->
        send(parent, {:held, frame.seq})
        Process.sleep(:infinity)
      end

      origin = Peer.start(Fixture.open(Fixture.read("text.sse")))
      task = Fixture.run(Fixture.read("text.ai-text.json"), sink, Fixture.settings(), origin)

      assert_receive {:held, 0}, 2_000
      refute_receive {:held, _}, 400
      refute_received {:peer_close, _, _}
      assert Task.await(task) == {:incomplete, :sink_timeout}
      assert_receive {:peer_close, ^origin, {:error, :closed}}, 2_000
      refute_received {:held, _}
    end

    test "a sink that cancels, disconnects, fails, raises or acks another frame closes the request" do
      for {sink, reason} <- [
            {fn _ -> {:cancel, :caller_cancelled} end, :caller_cancelled},
            {fn _ -> {:error, :disconnected} end, :disconnected},
            {fn _ -> :ok end, :sink_failed},
            {fn f -> {:ack, make_ref(), f.seq} end, :sink_failed},
            {fn f -> {:ack, f.callback_ref, f.seq + 1} end, :sink_failed},
            {fn _ -> raise "sink" end, :sink_failed}
          ] do
        origin = Peer.start(Fixture.open(Fixture.read("text.sse")))
        task = Fixture.run(Fixture.read("text.ai-text.json"), sink, Fixture.settings(), origin)
        assert Task.await(task) == {:incomplete, reason}
        assert_receive {:peer_close, ^origin, {:error, :closed}}, 2_000
      end
    end
  end

  describe "result_over_bound" do
    for {name, size, last} <- [{"text", 283, :text_delta}, {"tool", 212, :tool_delta}] do
      test "#{name}: complete at #{size} bytes, result_limit at #{size - 1}" do
        name = unquote(name)
        size = unquote(size)
        sse = Fixture.read(name <> ".sse")
        payload = Fixture.read(name <> ".ai-text.json")

        origin = Peer.start(Fixture.whole(sse))
        settings = Fixture.settings(max_result_bytes: size)

        assert {:complete, r} =
                 Task.await(Fixture.run(payload, Fixture.acking_sink(), settings, origin))

        assert size ==
                 byte_size(r.content) +
                   Enum.sum(
                     Enum.map(r.tool_calls, &byte_size(&1.id <> &1.name <> &1.arguments_json))
                   )

        all = Fixture.offered()

        origin = Peer.start(Fixture.open(sse))
        settings = Fixture.settings(max_result_bytes: size - 1)
        task = Fixture.run(payload, Fixture.acking_sink(), settings, origin)
        assert Task.await(task) == {:incomplete, :result_limit}
        offered = Fixture.offered()
        assert length(offered) == length(all) - 1
        assert kinds(offered) == Enum.drop(kinds(all), -1)
        assert List.last(kinds(all)) == unquote(last)
        assert_receive {:peer_close, ^origin, {:error, :closed}}, 2_000
      end
    end

    test "a missing or out-of-range max_result_bytes, or another bad setting, is a configuration error and sends nothing" do
      origin = Peer.start(Fixture.whole(Fixture.read("text.sse")))
      payload = Fixture.read("text.ai-text.json")

      for settings <- [
            Keyword.delete(Fixture.settings(), :max_result_bytes),
            Fixture.settings(max_result_bytes: 0),
            Fixture.settings(max_result_bytes: 1_048_577),
            Fixture.settings(max_result_bytes: "283"),
            Fixture.settings() ++ [max_result_bytes: 283],
            Fixture.settings(unknown: 1),
            Fixture.settings(models: ["claude-haiku-5-5" | "claude-other"])
          ] do
        assert Task.await(Fixture.run(payload, Fixture.acking_sink(), settings, origin)) ==
                 {:error, :configuration}
      end

      refute_received :credentials_read
      refute_receive {:request, _, _, _}, 200
    end
  end

  describe "provider_error_mid_stream" do
    test "a hand-built error event after a recorded prefix is stream_error" do
      prefix = Fixture.through(Fixture.read("text.sse"), "text_delta", 3)
      origin = Peer.start(Fixture.open(prefix <> @hand_built_error))

      task =
        Fixture.run(
          Fixture.read("text.ai-text.json"),
          Fixture.acking_sink(),
          Fixture.settings(),
          origin
        )

      assert Task.await(task) == {:incomplete, :stream_error}
      assert length(Fixture.offered()) == 3
      assert_receive {:peer_close, ^origin, {:error, :closed}}, 2_000
    end

    test "status 529 with no stream is refused overloaded" do
      origin =
        Peer.start(fn s ->
          :gen_tcp.send(s, "HTTP/1.1 529 Overloaded\r\ncontent-length: 0\r\n\r\n")
        end)

      task =
        Fixture.run(
          Fixture.read("text.ai-text.json"),
          Fixture.acking_sink(),
          Fixture.settings(),
          origin
        )

      assert Task.await(task) == {:refused, :overloaded, %{status: 529, error_type: nil}}
      assert Fixture.offered() == []
    end
  end

  describe "refusal_detail" do
    @secret_text "never-returned provider message text"

    defp error_json(type),
      do: Jason.encode!(%{type: "error", error: %{type: type, message: @secret_text}})

    defp refuse(status, body_writer, settings \\ []) do
      origin = Peer.start(fn s -> body_writer.(s, status) end)

      Fixture.run(
        Fixture.read("text.ai-text.json"),
        Fixture.acking_sink(),
        Fixture.settings(settings),
        origin
      )
      |> Task.await()
    end

    defp whole_body(body) do
      fn s, status ->
        :gen_tcp.send(
          s,
          "HTTP/1.1 #{status} Refused\r\ncontent-type: application/json\r\n" <>
            "content-length: #{byte_size(body)}\r\n\r\n" <> body
        )
      end
    end

    for {status, reason, type} <- [
          {400, :provider_invalid_request, "invalid_request_error"},
          {401, :authentication_failed, "authentication_error"},
          {402, :billing_error, "billing_error"},
          {403, :permission_denied, "permission_error"},
          {404, :not_found, "not_found_error"},
          {409, :conflict, "conflict_error"},
          {413, :provider_too_large, "request_too_large"},
          {429, :throttled, "rate_limit_error"},
          {529, :overloaded, "overloaded_error"}
        ] do
      test "status #{status} returns the status and the error type, never the message" do
        {status, reason, type} = {unquote(status), unquote(reason), unquote(type)}
        result = refuse(status, whole_body(error_json(type)))

        assert result == {:refused, reason, %{status: status, error_type: type}}
        refute inspect(result, limit: :infinity) =~ "never-returned"
        assert Fixture.offered() == []
      end
    end

    test "an error body split over chunks is read whole" do
      body = error_json("authentication_error")
      {a, b} = String.split_at(body, 11)

      writer = fn s, status ->
        :gen_tcp.send(
          s,
          "HTTP/1.1 #{status} Refused\r\ncontent-type: application/json\r\n" <>
            "transfer-encoding: chunked\r\n\r\n"
        )

        Peer.chunk(s, a)
        Peer.chunk(s, b)
        Peer.finish(s)
      end

      assert refuse(401, writer) ==
               {:refused, :authentication_failed,
                %{status: 401, error_type: "authentication_error"}}
    end

    for {name, body} <- [
          {"not JSON", "<html>refused</html>"},
          {"a JSON value that is no object", "[1,2]"},
          {"no error member", ~s({"type":"error"})},
          {"an error type that is no string", ~s({"error":{"type":7}})},
          {"an error type with unsafe characters", ~s({"error":{"type":"Bad type: <b>"}})},
          {"an error type with a capital", ~s({"error":{"type":"Authentication_error"}})},
          {"an empty error type", ~s({"error":{"type":""}})},
          {"an error type of 65 bytes", ~s({"error":{"type":"#{String.duplicate("a", 65)}"}})},
          {"a truncated JSON body", ~s({"error":{"type":"authentication_error")}
        ] do
      test "#{name} leaves error_type nil and the refusal stands" do
        assert refuse(401, whole_body(unquote(body))) ==
                 {:refused, :authentication_failed, %{status: 401, error_type: nil}}
      end
    end

    test "an error type of 64 bytes is the longest accepted" do
      type = String.duplicate("a", 64)

      assert refuse(401, whole_body(~s({"error":{"type":"#{type}"}}))) ==
               {:refused, :authentication_failed, %{status: 401, error_type: type}}
    end

    test "a body over the size limit is not kept, also when its start names a type" do
      pad = String.duplicate(" ", 16_384)
      body = ~s({"error":{"type":"authentication_error"},"pad":"#{pad}"})

      assert refuse(401, whole_body(body)) ==
               {:refused, :authentication_failed, %{status: 401, error_type: nil}}
    end

    test "a body of exactly the size limit is read" do
      head = ~s({"error":{"type":"authentication_error"},"pad":")
      body = head <> String.duplicate("p", 16_384 - byte_size(head) - 2) <> ~s("})
      assert byte_size(body) == 16_384

      assert refuse(401, whole_body(body)) ==
               {:refused, :authentication_failed,
                %{status: 401, error_type: "authentication_error"}}
    end

    for framing <- ["content-length: 60", "transfer-encoding: chunked"],
        ending <- [:stall, :close] do
      test "#{framing} with no body byte before #{ending} keeps the refusal" do
        writer = fn s, status ->
          :ok = :gen_tcp.send(s, "HTTP/1.1 #{status} Refused\r\n#{unquote(framing)}\r\n\r\n")
          if unquote(ending) == :close, do: :gen_tcp.shutdown(s, :write)
        end

        assert refuse(401, writer, receive_timeout_ms: 300) ==
                 {:refused, :authentication_failed, %{status: 401, error_type: nil}}
      end
    end

    test "plain JSON labelled gzip is not inspected" do
      body = error_json("authentication_error")

      writer = fn s, status ->
        :gen_tcp.send(
          s,
          "HTTP/1.1 #{status} Refused\r\ncontent-encoding: gzip\r\n" <>
            "content-length: #{byte_size(body)}\r\n\r\n" <> body
        )
      end

      assert refuse(401, writer) ==
               {:refused, :authentication_failed, %{status: 401, error_type: nil}}
    end

    test "a partially received body ends at the deadline as the refusal with its status" do
      writer = fn s, status ->
        :gen_tcp.send(
          s,
          "HTTP/1.1 #{status} Refused\r\ncontent-type: application/json\r\n" <>
            "content-length: 60\r\n\r\n" <> ~s({"error":{"type":"auth)
        )
      end

      settings = [total_timeout_ms: 300, receive_timeout_ms: 300, ack_timeout_ms: 300]

      assert refuse(401, writer, settings) ==
               {:refused, :authentication_failed, %{status: 401, error_type: nil}}
    end

    test "a peer that closes inside the body gives the refusal with its status" do
      writer = fn s, status ->
        :gen_tcp.send(
          s,
          "HTTP/1.1 #{status} Refused\r\ncontent-type: application/json\r\n" <>
            "content-length: 60\r\n\r\n" <> ~s({"error":{"type":"auth)
        )

        :gen_tcp.shutdown(s, :write)
      end

      assert refuse(401, writer) ==
               {:refused, :authentication_failed, %{status: 401, error_type: nil}}
    end

    test "a refusal before any send keeps the two-element form" do
      result =
        Elzoo.ProviderStream.run(
          Fixture.read("text.ai-text.json"),
          Fixture.acking_sink(),
          Fixture.settings(credentials: fn -> :error end)
        )

      assert result == {:refused, :credentials_unavailable}
    end

    test "an error event after the stream began is incomplete, not a refusal" do
      origin =
        Peer.start(fn s ->
          Peer.head(s)

          Peer.chunk(
            s,
            "event: error\ndata: " <> error_json("overloaded_error") <> "\n\n"
          )

          Peer.finish(s)
        end)

      task =
        Fixture.run(
          Fixture.read("text.ai-text.json"),
          Fixture.acking_sink(),
          Fixture.settings(),
          origin
        )

      assert Task.await(task) == {:incomplete, :stream_error}
    end

    test "a status outside the nine stays incomplete without detail" do
      assert refuse(500, whole_body(error_json("api_error"))) == {:incomplete, :provider_error}
    end
  end

  describe "refusal_evidence" do
    # Each writer sends one raw response; `evidence/3` runs the call in a caller
    # of its own and returns {result, elapsed, messages}, then what the callback
    # was handed.
    defp evidence(writer, settings \\ [], callback \\ nil) do
      test = self()
      origin = Peer.start(writer)

      callback =
        callback ||
          fn refusal ->
            send(test, {:refusal, refusal, self()})
            :ignored
          end

      settings = Fixture.settings([on_refusal: callback] ++ settings)
      await_caller(in_caller(Fixture.acking_sink(), settings, origin, true))
    end

    defp raw(status, headers, body),
      do:
        "HTTP/1.1 #{status} Refused\r\n" <>
          Enum.map_join(headers, &(&1 <> "\r\n")) <> "\r\n" <> body

    defp sized(status, body, headers \\ []) do
      bytes = raw(status, headers ++ ["content-length: #{byte_size(body)}"], body)
      fn s -> :gen_tcp.send(s, bytes) end
    end

    defp typed(size) do
      head = ~s({"error":{"type":"billing_error"},"pad":")
      head <> String.duplicate("p", size - byte_size(head) - 2) <> ~s("})
    end

    # The one refusal handed over; a second one fails the test.
    defp handed do
      assert_received {:refusal, %Refusal{} = refusal, pid}
      refute_received {:refusal, _, _}
      refute Process.alive?(pid)
      refusal
    end

    for {status, reason} <- [
          {400, :provider_invalid_request},
          {401, :authentication_failed},
          {402, :billing_error},
          {403, :permission_denied},
          {404, :not_found},
          {409, :conflict},
          {413, :provider_too_large},
          {429, :throttled},
          {529, :overloaded}
        ] do
      test "status #{status}: the callback gets the whole answer once, the result is unchanged" do
        {status, reason} = {unquote(status), unquote(reason)}
        body = error_json("some_error")
        id = {:opaque, make_ref()}

        assert {result, _, []} = evidence(sized(status, body), attempt_id: id)
        assert result == {:refused, reason, %{status: status, error_type: "some_error"}}

        assert handed() == %Refusal{
                 attempt_id: id,
                 status: status,
                 headers: [{"content-length", "#{byte_size(body)}"}],
                 body: body,
                 body_state: :complete
               }
      end
    end

    test "headers keep their order and duplicates, with lowercase names" do
      headers = ["X-B: 2", "X-A: 1", "x-b: 1", "Retry-After: 7", "X-B: 2"]
      assert {{:refused, :throttled, _}, _, []} = evidence(sized(429, "{}", headers))
      refusal = handed()
      assert refusal.attempt_id == nil

      assert refusal.headers == [
               {"x-b", "2"},
               {"x-a", "1"},
               {"x-b", "1"},
               {"retry-after", "7"},
               {"x-b", "2"},
               {"content-length", "2"}
             ]
    end

    # The limit counts for the callback only: error_type is read from a body of
    # at most 16,384 bytes whatever the setting is.
    for {limit, size, state, type} <- [
          {16_384, 16_384, :complete, "billing_error"},
          {16_384, 16_385, :cut, nil},
          {65_536, 65_536, :complete, nil},
          {65_536, 65_537, :cut, nil},
          {100, 100, :complete, "billing_error"},
          {100, 101, :cut, "billing_error"},
          {100, 16_385, :cut, nil}
        ] do
      test "limit #{limit}, body of #{size} bytes: #{state}, error_type #{inspect(type)}" do
        {limit, size} = {unquote(limit), unquote(size)}
        body = typed(size)

        assert {{:refused, :billing_error, %{status: 402, error_type: unquote(type)}}, _, []} =
                 evidence(sized(402, body), max_error_body_bytes: limit)

        refusal = handed()
        assert refusal.body_state == unquote(state)
        assert refusal.body == binary_part(body, 0, min(size, limit))
      end
    end

    test "the default limit is 16,384 bytes" do
      evidence(sized(402, typed(16_385)))
      assert %{body_state: :cut, body: body} = handed()
      assert byte_size(body) == 16_384
    end

    test "an empty body, a chunked body and chunked trailers end complete" do
      chunked = ["transfer-encoding: chunked"]

      for {bytes, body} <- [
            {raw(429, ["content-length: 0"], ""), ""},
            {raw(429, chunked, "3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"), "abcde"},
            {raw(429, chunked, "3\r\nabc\r\n0\r\nx-t: 1\r\n\r\n"), "abc"},
            {raw(429, chunked, "0\r\nx-t: 1\r\n\r\n"), ""}
          ] do
        assert {{:refused, :throttled, %{error_type: nil}}, _, []} =
                 evidence(fn s -> :gen_tcp.send(s, bytes) end)

        assert %{body: ^body, body_state: :complete, headers: [_]} = handed()
      end
    end

    # Sends the parts 100 ms apart, so that the headers are delivered before a
    # later part fails, then closes.
    defp closing(parts) do
      fn s ->
        for part <- parts do
          :gen_tcp.send(s, part)
          Process.sleep(100)
        end

        :gen_tcp.shutdown(s, :write)
      end
    end

    # The host reads `:complete` as proof of a whole body, so an end that the
    # framing does not show is `:interrupted`, also when the client reports it.
    for {name, headers, parts} <- [
          {"no framing", [], ["{}"]},
          {"no framing and connection: close", ["connection: close"], ["{}"]},
          {"no framing and no body", [], []},
          {"a last coding other than chunked", ["transfer-encoding: gzip"], ["{}"]},
          {"a coding under chunked", ["transfer-encoding: gzip, chunked"],
           ["2\r\n{}\r\n0\r\n\r\n"]},
          {"a coding under chunked in a header of its own",
           ["transfer-encoding: gzip", "transfer-encoding: chunked"], ["2\r\n{}\r\n0\r\n\r\n"]},
          {"an empty transfer-encoding", ["transfer-encoding:"], ["{}"]},
          {"a body shorter than its content-length", ["content-length: 3"], ["{}"]},
          {"no last chunk", ["transfer-encoding: chunked"], ["2\r\n{}\r\n"]},
          {"a last chunk without its end", ["transfer-encoding: chunked"], ["2\r\n{}\r\n0\r\n"]},
          {"a trailer without its end", ["transfer-encoding: chunked"],
           ["2\r\n{}\r\n0\r\nx-t: 1\r\n"]},
          {"a malformed trailer", ["transfer-encoding: chunked"],
           ["2\r\n{}\r\n", "0\r\nno colon\r\n\r\n"]}
        ] do
      test "#{name} is interrupted, never complete" do
        {headers, parts} = {unquote(headers), unquote(parts)}

        assert {{:refused, :billing_error, %{status: 402, error_type: nil}}, _, []} =
                 evidence(closing([raw(402, headers, "") | parts]))

        body = if Enum.empty?(parts), do: "", else: "{}"
        assert %{body: ^body, body_state: :interrupted} = handed()
      end
    end

    test "a body without framing keeps its error_type and is cut over the limit" do
      body = error_json("billing_error")

      assert {{:refused, :billing_error, %{error_type: "billing_error"}}, _, []} =
               evidence(closing([raw(402, [], body)]))

      assert %{body: ^body, body_state: :interrupted} = handed()

      evidence(closing([raw(402, [], body)]), max_error_body_bytes: 5)
      assert %{body: <<_::binary-size(5)>>, body_state: :cut} = handed()
    end

    for {name, headers, body} <- [
          {"two equal lengths", ["content-length: 2", "content-length: 2"], "{}"},
          {"two different lengths", ["content-length: 1", "content-length: 2"], "{}"},
          {"a list of lengths", ["content-length: 2, 2"], "{}"},
          {"a length and chunked", ["content-length: 2", "transfer-encoding: chunked"],
           "2\r\n{}\r\n0\r\n\r\n"},
          {"chunked twice", ["transfer-encoding: chunked", "transfer-encoding: chunked"],
           "2\r\n{}\r\n0\r\n\r\n"},
          {"chunked twice in one header", ["transfer-encoding: chunked, chunked"],
           "2\r\n{}\r\n0\r\n\r\n"}
        ],
        split <- [false, true] do
      test "#{name} (body sent later: #{split}) is never complete" do
        {headers, body} = {unquote(headers), unquote(body)}

        parts =
          if unquote(split),
            do: [raw(402, headers, ""), body],
            else: [raw(402, headers, body)]

        {result, _, []} = evidence(closing(parts))

        # The client itself refuses a response with a doubtful length.
        if Enum.any?(headers, &(&1 =~ "content-length")) do
          assert result == {:incomplete, :transport}
          refute_received {:refusal, _, _}
        else
          assert {:refused, :billing_error, %{status: 402}} = result
          assert %{body: "{}", body_state: :interrupted} = handed()
        end
      end
    end

    # The client refuses most of these before the headers are handed over, so
    # the rule is tested on its own (whole?/2 is public only for this test).
    test "one plain framing is compared by bytes" do
      whole? = &Elzoo.ProviderStream.whole?/2
      length = &[{"x-a", "1"}, {"content-length", &1}]
      coding = &[{"transfer-encoding", &1}, {"x-a", "1"}]

      for value <- ["2", " 2\t", "002"], do: assert(whole?.(length.(value), "{}"))
      for value <- ["chunked", "Chunked", "\tCHUNKED "], do: assert(whole?.(coding.(value), "{}"))

      for value <- [
            "1",
            "3",
            "",
            "+2",
            "-2",
            "2.0",
            "0x2",
            "2, 2",
            "2\n",
            "2\v",
            "2\u00A0",
            "\u0662"
          ],
          do: refute(whole?.(length.(value), "{}"), inspect(value))

      for value <-
            ["", "gzip", "chunked, chunked", "chunked,", "chunked;q=1", "chun\u212Aed"] ++
              ["chunked\u00A0", "chunked\v", "chunked\n", "\u2003chunked"],
          do: refute(whole?.(coding.(value), "{}"), inspect(value))

      refute whole?.([], "{}")
      refute whole?.(length.("2") ++ length.("2"), "{}")
      refute whole?.(length.("2") ++ coding.("chunked"), "{}")
    end

    # The answer to the first request of connection n carries the id n. A second
    # request on the same connection is met by one more answer first, as from a
    # peer that sent an answer nobody asked for.
    defp extra_answer_peer do
      connections = :counters.new(1, [])
      answer = fn id -> raw(402, ["x-id: #{id}", "content-length: 2"], "{}") end

      Peer.start(fn s ->
        :counters.add(connections, 1, 1)
        :gen_tcp.send(s, answer.(:counters.get(connections, 1)))
        with {:ok, _request} <- :gen_tcp.recv(s, 0, 10_000), do: :gen_tcp.send(s, answer.("extra"))
      end)
    end

    defp ids(calls, settings) do
      test = self()
      origin = extra_answer_peer()
      settings = Fixture.settings([on_refusal: &send(test, {:refusal, &1, self()})] ++ settings)

      for _ <- 1..calls do
        task =
          Fixture.run(Fixture.read("text.ai-text.json"), Fixture.acking_sink(), settings, origin)

        assert {:refused, :billing_error, _} = Task.await(task)
        assert %{body_state: :complete, headers: [{"x-id", id} | _]} = handed()
        id
      end
    end

    test "reuse_connections: false gives each call the answer of its own connection" do
      assert ids(4, reuse_connections: false) == ["1", "2", "3", "4"]
    end

    test "the declared limit: on a reused connection an extra answer is taken as the next call's" do
      assert ids(2, []) == ["1", "extra"]
    end

    test "reuse_connections: false leaves a stream as it is" do
      origin = Peer.start(Fixture.whole(Fixture.read("text.sse")))
      payload = Fixture.read("text.ai-text.json")
      settings = Fixture.settings(reuse_connections: false)

      assert {:complete, _} =
               Task.await(Fixture.run(payload, Fixture.acking_sink(), settings, origin))
    end

    test "trailers after the last chunk change neither the state nor the headers" do
      headers = ["transfer-encoding: Chunked"]
      trailers = "0\r\nx-t: 1\r\ncontent-length: 9\r\ncontent-encoding: gzip\r\n\r\n"

      for parts <- [
            [raw(402, headers, "2\r\n{}\r\n" <> trailers)],
            [raw(402, headers, ""), "2\r\n{}\r\n", trailers]
          ] do
        evidence(closing(parts))

        assert %{body: "{}", body_state: :complete, headers: [{"transfer-encoding", "Chunked"}]} =
                 handed()
      end
    end

    for framing <- ["content-length: 60", "transfer-encoding: chunked"],
        ending <- [:stall, :close] do
      test "#{framing} and a #{ending} inside the body is interrupted with the received bytes" do
        part = if unquote(framing) =~ "chunked", do: "3c\r\n{\"err", else: "{\"err"

        writer = fn s ->
          :gen_tcp.send(s, raw(401, [unquote(framing)], part))
          if unquote(ending) == :close, do: :gen_tcp.shutdown(s, :write)
        end

        assert {{:refused, :authentication_failed, %{status: 401, error_type: nil}}, _, []} =
                 evidence(writer, receive_timeout_ms: 300)

        assert %{body: "{\"err", body_state: :interrupted} = handed()
      end
    end

    test "a stall to the deadline still leaves the callback its time" do
      writer = fn s -> :gen_tcp.send(s, raw(401, ["content-length: 60"], "{\"err")) end
      settings = [total_timeout_ms: 1_000, receive_timeout_ms: 1_000, ack_timeout_ms: 300]

      assert {{:refused, :authentication_failed, %{error_type: nil}}, elapsed, []} =
               evidence(writer, settings)

      assert elapsed in 900..2_500
      assert %{body: "{\"err", body_state: :interrupted} = handed()
    end

    test "a body that ends after the callback was called still gives error_type" do
      body = error_json("billing_error")
      {a, b} = String.split_at(body, 5)

      # The callback is called 2,000 ms before the 4,000 ms deadline.
      writer = fn s ->
        :gen_tcp.send(s, raw(402, ["content-length: #{byte_size(body)}"], a))
        Process.sleep(3_000)
        :gen_tcp.send(s, b)
      end

      assert {{:refused, :billing_error, %{status: 402, error_type: "billing_error"}}, _, []} =
               evidence(writer,
                 total_timeout_ms: 4_000,
                 receive_timeout_ms: 4_000,
                 on_refusal_timeout_ms: 2_000
               )

      assert %{body: ^a, body_state: :interrupted} = handed()
    end

    test "a content encoding gives status and headers with an empty cut body" do
      for encoding <- ["gzip", "identity, gzip"] do
        body = :zlib.gzip(error_json("authentication_error"))
        writer = sized(401, body, ["Content-Encoding: #{encoding}"])

        assert {{:refused, :authentication_failed, %{status: 401, error_type: nil}}, _, []} =
                 evidence(writer)

        assert %{status: 401, body: "", body_state: :cut, headers: headers} = handed()
        assert {"content-encoding", encoding} in headers
      end

      body = error_json("authentication_error")

      assert {{:refused, _, %{error_type: "authentication_error"}}, _, []} =
               evidence(sized(401, body, ["content-encoding: identity"]))

      assert %{body: ^body, body_state: :complete} = handed()
    end

    test "a 1xx before the final status is not handed over" do
      writer = fn s ->
        :gen_tcp.send(s, "HTTP/1.1 103 Early Hints\r\nx-early: 1\r\n\r\n")
        :gen_tcp.send(s, raw(529, ["content-length: 2"], "{}"))
      end

      assert {{:refused, :overloaded, _}, _, []} = evidence(writer)
      assert %{status: 529, headers: [{"content-length", "2"}], body: "{}"} = handed()
    end

    test "no other ending calls the callback" do
      error_first = fn s ->
        Peer.head(s)
        Peer.chunk(s, @hand_built_error)
        Peer.finish(s)
      end

      for {writer, settings, result} <- [
            {error_first, [], {:incomplete, :stream_error}},
            {sized(500, "{}"), [], {:incomplete, :provider_error}},
            {sized(504, "{}"), [], {:incomplete, :provider_timeout}},
            {&:gen_tcp.shutdown(&1, :write), [], {:incomplete, :transport}},
            {sized(401, "{}"), [credentials: fn -> :error end],
             {:refused, :credentials_unavailable}},
            {sized(401, "{}"), [models: ["other"]], {:refused, :invalid_request}}
          ] do
        assert {^result, _, []} = evidence(writer, settings)
        refute_received {:refusal, _, _}
      end

      assert {{:complete, _}, _, []} = evidence(Fixture.whole(Fixture.read("text.sse")))
      refute_received {:refusal, _, _}
    end

    test "a callback that raises, throws, exits or is killed changes nothing and logs nothing" do
      secret = "secret-in-the-body"
      body = ~s({"error":{"type":"billing_error","message":"#{secret}"}})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for callback <- [
                fn refusal -> raise refusal.body end,
                fn %{status: 0} -> :ok end,
                fn refusal -> throw(refusal) end,
                fn refusal -> exit(refusal) end,
                fn _ -> Process.exit(self(), :kill) end
              ] do
            assert {{:refused, :billing_error, %{status: 402, error_type: "billing_error"}},
                    elapsed, []} =
                     evidence(
                       sized(402, body, ["x-secret: #{secret}"]),
                       [on_refusal_timeout_ms: 5_000],
                       callback
                     )

            assert elapsed < 4_000
          end
        end)

      refute log =~ secret
      refute log =~ "ProviderStream"
    end

    for trap <- [false, true] do
      test "a hanging callback (trap_exit #{trap}) is dead at return, with nothing left behind" do
        test = self()

        hang = fn _ ->
          Process.flag(:trap_exit, unquote(trap))
          send(test, {:hanging, self()})
          Process.sleep(:infinity)
        end

        assert {{:refused, :billing_error, %{status: 402, error_type: "billing_error"}}, elapsed,
                []} =
                 evidence(
                   sized(402, error_json("billing_error")),
                   [on_refusal_timeout_ms: 300],
                   hang
                 )

        assert elapsed in 300..4_000
        assert_received {:hanging, pid}
        refute Process.alive?(pid)
      end
    end

    test "the deadline ends a callback whose own limit is longer" do
      hang = fn _ -> Process.sleep(:infinity) end

      settings = [
        total_timeout_ms: 1_500,
        receive_timeout_ms: 1_500,
        ack_timeout_ms: 300,
        on_refusal_timeout_ms: 1_500
      ]

      writer = fn s ->
        Process.sleep(1_000)
        sized(402, error_json("billing_error")).(s)
      end

      assert {{:refused, :billing_error, %{error_type: "billing_error"}}, elapsed, []} =
               evidence(writer, settings, hang)

      # Its own limit would end it only after 2,500 ms.
      assert elapsed in 1_400..2_400
    end

    test "the callback runs in a process of its own and dies with the caller" do
      test = self()

      hang = fn _ ->
        send(test, {:hanging, self()})
        Process.sleep(:infinity)
      end

      origin = Peer.start(sized(402, "{}"))

      settings =
        Fixture.settings(
          total_timeout_ms: 60_000,
          on_refusal: hang,
          on_refusal_timeout_ms: 10_000
        )

      {caller, _} = in_caller(Fixture.acking_sink(), settings, origin, false)
      assert_receive {:hanging, pid}, 5_000
      assert pid != caller
      ref = Process.monitor(pid)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    end

    test "inspecting a refusal shows no header, body or attempt value" do
      refusal = %Refusal{
        attempt_id: "hidden",
        status: 401,
        headers: [{"x", "hidden"}],
        body: "hidden",
        body_state: :complete
      }

      refute inspect(refusal) =~ "hidden"
      assert inspect(refusal) =~ "401"
    end

    test "a bad refusal setting is a configuration error; the bounds are accepted" do
      payload = Fixture.read("text.ai-text.json")

      run = fn extra ->
        settings = Fixture.settings([credentials: fn -> :error end] ++ extra)
        Elzoo.ProviderStream.run(payload, Fixture.acking_sink(), settings)
      end

      for extra <- [
            [on_refusal: fn -> :ok end],
            [on_refusal: :no],
            [max_error_body_bytes: 0],
            [max_error_body_bytes: 65_537],
            [on_refusal_timeout_ms: 0],
            [reuse_connections: nil],
            [on_refusal_timeout_ms: 5_001],
            [total_timeout_ms: 60_000, on_refusal_timeout_ms: 10_001]
          ] do
        assert run.(extra) == {:error, :configuration}, inspect(extra)
      end

      for extra <- [
            [on_refusal: nil, attempt_id: nil],
            [max_error_body_bytes: 1],
            [max_error_body_bytes: 65_536],
            [on_refusal_timeout_ms: 5_000],
            [total_timeout_ms: 60_000, on_refusal_timeout_ms: 10_000],
            # The default callback limit never makes a short call invalid.
            [total_timeout_ms: 1, receive_timeout_ms: 1, ack_timeout_ms: 1]
          ] do
        assert run.(extra) in [{:refused, :credentials_unavailable}, {:incomplete, :timeout}],
               inspect(extra)
      end
    end
  end

  describe "equals_non_stream" do
    for name <- ["text", "tool"] do
      test "#{name}: content, tool calls and finish equal the second form" do
        name = unquote(name)
        origin = Peer.start(Fixture.whole(Fixture.read(name <> ".sse")))
        payload = Fixture.read(name <> ".ai-text.json")

        assert {:complete, r} =
                 Task.await(Fixture.run(payload, Fixture.acking_sink(), Fixture.settings(), origin))

        message = Jason.decode!(Fixture.read(name <> ".message.json"))

        assert r.content ==
                 Enum.map_join(
                   for(%{"type" => "text"} = b <- message["content"], do: b),
                   & &1["text"]
                 )

        assert Enum.map(r.tool_calls, &{&1.id, &1.name, Jason.decode!(&1.arguments_json)}) ==
                 for(
                   %{"type" => "tool_use"} = b <- message["content"],
                   do: {b["id"], b["name"], b["input"]}
                 )

        assert r.finish == Protocol.finish(message["stop_reason"])
      end
    end

    test "the finish mapping is the one of Elzoo.AiText.Anthropic" do
      assert Enum.map(
               ~w(end_turn stop_sequence max_tokens tool_use refusal pause_turn),
               &Protocol.finish/1
             ) ==
               [:stop, :stop, :length, :tool_calls, :refusal, {:other, "pause_turn"}]

      assert Protocol.finish(String.duplicate("x", 65)) == {:other, "unrecognized"}
    end
  end

  describe "direct_recording" do
    # One text stream recorded from Anthropic's own endpoint; the PROVENANCE.md
    # of its directory lists the facts. The Piece did not build the request of
    # that call. The request below takes its model, limit and prompt, and the
    # POST body is not compared with it.
    @direct Path.expand("../fixtures/anthropic-direct-stream", __DIR__)

    for {name, size, count} <- [
          {"whole", 1_408, 1},
          {"in pieces of 97 bytes", 97, 15},
          {"in pieces of 1 byte", 1, 1_408}
        ] do
      test "#{name}: two text frames, none for the ping, then complete" do
        sse = File.read!(Path.join(@direct, "text.sse"))
        assert sse =~ ~s(event: ping\ndata: {"type": "ping"}\n\n)

        pieces =
          sse
          |> :binary.bin_to_list()
          |> Enum.chunk_every(unquote(size))
          |> Enum.map(&:binary.list_to_bin/1)

        assert length(pieces) == unquote(count)

        origin =
          Peer.start(fn s ->
            Peer.head(s)
            for p <- pieces, do: Peer.chunk(s, p)
            Peer.finish(s)
          end)

        sent = Jason.decode!(File.read!(Path.join(@direct, "text.upstream.json")))
        [%{"role" => "user", "content" => prompt}] = sent["messages"]

        payload =
          Jason.encode!(%{
            version: 1,
            model: sent["model"],
            max_output_tokens: sent["max_tokens"],
            messages: [%{role: "user", text: prompt}]
          })

        task = Fixture.run(payload, Fixture.holding_sink(), Fixture.settings(), origin)
        frames = Fixture.release(task, 2, fn _ -> 20 end)
        assert {:complete, result} = Task.await(task)
        refute_received {:held, _, _}

        assert Enum.map(frames, &{&1.seq, &1.chunk}) == [
                 {0, %{seq: 0, kind: :text_delta, payload: "Red"}},
                 {1, %{seq: 1, kind: :text_delta, payload: "\nOrange\nYellow"}}
               ]

        assert result.content == "Red\nOrange\nYellow"
        assert result.tool_calls == []
        assert result.finish == :stop
        assert Usage.amount(result.usage, :input_uncached_tokens) == 22
        assert Usage.amount(result.usage, :output_tokens) == 13
        assert Usage.amount(result.usage, :cache_read_tokens) == 0
        assert result.usage.cache_writes == [%{ttl: "provider_default", amount: 0}]

        assert result.provenance == %{
                 model_ref: %{
                   provider: "anthropic",
                   model_id: "claude-haiku-5-5",
                   wire_surface: "messages"
                 },
                 provider_model: "claude-haiku-5-5",
                 response_id: "msg_011Ch1BENb7LZPb4upBAsq3o",
                 request_id: "req_loopback_1",
                 provider_piece: "delivery/provider-stream"
               }
      end
    end
  end

  describe "declared paths" do
    setup do
      %{
        start: Fixture.through(Fixture.read("text.sse"), "message_start", 1),
        payload: Fixture.read("text.ai-text.json")
      }
    end

    test "more than 4,194,304 received bytes give receive_limit", %{start: start, payload: p} do
      comment = ":" <> String.duplicate("x", 65_000) <> "\n\n"

      origin =
        Peer.start(fn s ->
          Peer.head(s)
          Peer.chunk(s, start)
          for _ <- 1..65, do: Peer.chunk(s, comment)
        end)

      task = Fixture.run(p, Fixture.acking_sink(), Fixture.settings(), origin)
      assert Task.await(task) == {:incomplete, :receive_limit}
      assert_receive {:peer_close, ^origin, {:error, :closed}}, 2_000
    end

    test "total_timeout_ms ends a stream that keeps sending", %{start: start, payload: p} do
      origin =
        Peer.start(fn s ->
          Peer.head(s)
          Peer.chunk(s, start)

          Enum.reduce_while(1..30, :ok, fn _, _ ->
            Process.sleep(100)
            if Peer.chunk(s, ": ping\n\n") == :ok, do: {:cont, :ok}, else: {:halt, :ok}
          end)
        end)

      settings =
        Fixture.settings(total_timeout_ms: 600, receive_timeout_ms: 400, ack_timeout_ms: 500)

      t0 = System.monotonic_time(:millisecond)

      assert Task.await(Fixture.run(p, Fixture.acking_sink(), settings, origin)) ==
               {:incomplete, :timeout}

      assert System.monotonic_time(:millisecond) - t0 < 1_500
      assert_receive {:peer_close, ^origin, {:error, :closed}}, 3_000
    end

    test "receive_timeout_ms ends a silent stream before the total", %{start: start, payload: p} do
      origin = Peer.start(Fixture.open(start))
      settings = Fixture.settings(total_timeout_ms: 5_000, receive_timeout_ms: 300)
      t0 = System.monotonic_time(:millisecond)

      assert Task.await(Fixture.run(p, Fixture.acking_sink(), settings, origin)) ==
               {:incomplete, :timeout}

      assert System.monotonic_time(:millisecond) - t0 < 2_000
      assert_receive {:peer_close, ^origin, {:error, :closed}}, 2_000
    end

    test "a credential function that gives no key is refused and sends nothing", %{payload: p} do
      origin = Peer.start(Fixture.whole(Fixture.read("text.sse")))
      settings = Fixture.settings(credentials: fn -> :error end)

      assert Task.await(Fixture.run(p, Fixture.acking_sink(), settings, origin)) ==
               {:refused, :credentials_unavailable}

      refute_receive {:request, _, _, _}, 200
    end

    test "an HTTP worker killed by an exit signal gives adapter_error to a caller that traps exits",
         %{payload: p} do
      parent = self()
      origin = Peer.start(Fixture.whole(Fixture.read("text.sse")))

      settings =
        Fixture.settings(
          credentials: fn ->
            send(parent, {:worker, self()})
            Process.sleep(:infinity)
          end
        )

      task =
        Task.async(fn ->
          Process.flag(:trap_exit, true)
          Elzoo.ProviderStream.run(p, Fixture.acking_sink(), settings, {:loopback, origin, nil})
        end)

      assert_receive {:worker, worker}, 2_000
      Process.exit(worker, :stopped_from_outside)
      assert Task.await(task, 1_000) == {:incomplete, :adapter_error}
    end
  end

  describe "ELZ-512: runtime/bounded-call" do
    # Runs run/4 in a spawned caller (trapping exits when asked); await_caller/1
    # gives the result and the messages the caller holds 100 ms after the return.
    defp in_caller(sink, settings, origin, trap) do
      test = self()
      payload = Fixture.read("text.ai-text.json")

      spawn_monitor(fn ->
        Process.flag(:trap_exit, trap)
        started = System.monotonic_time(:millisecond)

        result =
          Elzoo.ProviderStream.run(payload, sink, settings, {:loopback, origin, nil})

        elapsed = System.monotonic_time(:millisecond) - started
        Process.sleep(100)
        {:messages, messages} = Process.info(self(), :messages)
        send(test, {:caller_done, self(), result, elapsed, messages})
      end)
    end

    defp await_caller({caller, ref}) do
      receive do
        {:caller_done, ^caller, result, elapsed, messages} ->
          assert_receive {:DOWN, ^ref, :process, ^caller, :normal}, 30_000
          {result, elapsed, messages}

        {:DOWN, ^ref, :process, ^caller, reason} ->
          flunk("the caller died: #{inspect(reason)}")
      after
        30_000 -> flunk("the caller did not return")
      end
    end

    defp trace?(message) do
      case message do
        {:EXIT, _, _} -> true
        {:DOWN, _, _, _, _} -> true
        {ref, _} when is_reference(ref) -> true
        _ -> false
      end
    end

    test "run_leaves_no_message" do
      origin = Peer.start(Fixture.whole(Fixture.read("text.sse")))
      caller = in_caller(Fixture.acking_sink(), Fixture.settings(), origin, true)
      assert {{:complete, _}, _, messages} = await_caller(caller)
      refute Enum.any?(messages, &trace?/1), inspect(messages, limit: 5)
      # One :child message per sink call (25 frames) is taken before the
      # return: the caller's mailbox is empty.
      assert messages == [], inspect(messages, limit: 5)
    end

    test "ended_sink_is_sink_failed" do
      settings = Fixture.settings(ack_timeout_ms: 10_000, total_timeout_ms: 300_000)
      sink = fn _frame -> Process.exit(self(), :kill) end

      for trap <- [false, true] do
        origin = Peer.start(Fixture.open(Fixture.read("text.sse")))
        caller = in_caller(sink, settings, origin, trap)
        # await_caller/1 fails if the caller died.
        assert {{:incomplete, :sink_failed}, elapsed, messages} = await_caller(caller)
        assert elapsed < 10_000, "trap #{trap}: #{elapsed} ms"
        refute Enum.any?(messages, &trace?/1), "trap #{trap}: #{inspect(messages)}"
        assert_receive {:peer_close, ^origin, {:error, :closed}}, 30_000
      end
    end

    # A sink that reports its process and holds its first frame.
    defp holding_sink(test) do
      fn frame ->
        send(test, {:held, frame.seq, self()})
        Process.sleep(:infinity)
      end
    end

    # The ack bound (10,000 ms, the largest) lies past the 5,000 ms window
    # below, so only the caller's death can close the request within it.
    defp caller_death_closes(settings) do
      test = self()
      origin = Peer.start(Fixture.open(Fixture.read("text.sse")))
      {caller, caller_ref} = in_caller(holding_sink(test), settings, origin, false)
      assert_receive {:held, 0, sink}, 30_000
      refute_received {:peer_close, _, _}
      sink_ref = Process.monitor(sink)
      killed_at = System.monotonic_time(:millisecond)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}, 5_000
      assert_receive {:peer_close, ^origin, {:error, :closed}}, 5_000
      assert_receive {:DOWN, ^sink_ref, :process, ^sink, _}, 5_000
      assert System.monotonic_time(:millisecond) - killed_at < 5_000
    end

    test "caller_death_closes_request" do
      caller_death_closes(Fixture.settings(ack_timeout_ms: 10_000, total_timeout_ms: 300_000))
    end

    test "caller_death_closes_request with credentials that leave the worker trapping exits" do
      trapping = fn ->
        Process.flag(:trap_exit, true)
        {:ok, "test-key"}
      end

      caller_death_closes(
        Fixture.settings(
          ack_timeout_ms: 10_000,
          total_timeout_ms: 300_000,
          credentials: trapping
        )
      )
    end

    test "no_sink_outlives_a_killed_exchange" do
      test = self()
      settings = Fixture.settings(ack_timeout_ms: 10_000, total_timeout_ms: 300_000)
      origin = Peer.start(Fixture.open(Fixture.read("text.sse")))
      caller = in_caller(holding_sink(test), settings, origin, false)
      assert_receive {:held, 0, sink}, 30_000

      # The sink runs as a child of the call's scope; its $callers are the
      # sink call's bounded-call process, then the exchange. That process's
      # only link is its bounded-call guard, which is suspended so that it
      # cannot end the sink call itself.
      [proxy, exchange | _] = callers(sink)
      {:links, links} = Process.info(proxy, :links)
      [guard] = links -- [sink]
      :erlang.suspend_process(guard)
      Process.exit(exchange, :kill)

      assert {{:incomplete, :adapter_error}, _, messages} = await_caller(caller)
      refute Enum.any?(messages, &trace?/1), inspect(messages)
      refute Process.alive?(sink)
      assert_receive {:peer_close, ^origin, {:error, :closed}}, 5_000
      :erlang.resume_process(guard)
    end

    defp callers(pid) do
      {:dictionary, dictionary} = Process.info(pid, :dictionary)
      Keyword.get(dictionary, :"$callers")
    end

    # Resumes a process the test suspended, if it is still alive.
    defp resume(pid) do
      :erlang.resume_process(pid)
    catch
      _, _ -> :ok
    end

    test "no_worker_outlives_a_killed_exchange_during_trapping_credentials" do
      test = self()

      # The credentials Need runs in the HTTP worker: it sets trap_exit and is
      # held, so the worker can neither see the exchange end nor clear the flag.
      trapping = fn ->
        Process.flag(:trap_exit, true)
        send(test, {:credentials, self()})
        receive do: (:go -> {:ok, "test-key"})
      end

      settings =
        Fixture.settings(ack_timeout_ms: 10_000, total_timeout_ms: 300_000, credentials: trapping)

      origin = Peer.start(Fixture.open(Fixture.read("text.sse")))
      caller = in_caller(holding_sink(test), settings, origin, false)
      assert_receive {:credentials, worker}, 30_000
      [exchange | _] = callers(worker)
      Process.exit(exchange, :kill)

      assert {{:incomplete, :adapter_error}, _, messages} = await_caller(caller)
      refute Enum.any?(messages, &trace?/1), inspect(messages)
      refute Process.alive?(worker)
    end

    test "no_sink_outlives_a_killed_exchange_with_its_cleanup_suspended" do
      test = self()
      settings = Fixture.settings(ack_timeout_ms: 10_000, total_timeout_ms: 300_000)
      origin = Peer.start(Fixture.open(Fixture.read("text.sse")))
      caller = in_caller(holding_sink(test), settings, origin, false)
      assert_receive {:held, 0, sink}, 30_000

      # The sink call's bounded-call guard and the call's scope (the sink's
      # only link) are both suspended.
      [proxy, exchange | _] = callers(sink)
      {:links, links} = Process.info(proxy, :links)
      [guard] = links -- [sink]
      {:links, sink_links} = Process.info(sink, :links)
      [cleanup] = sink_links -- [proxy]
      :erlang.suspend_process(guard)
      :erlang.suspend_process(cleanup)
      Process.exit(exchange, :kill)

      assert {{:incomplete, :adapter_error}, elapsed, messages} = await_caller(caller)
      assert elapsed < 10_000
      refute Enum.any?(messages, &trace?/1), inspect(messages)
      refute Process.alive?(sink)
      resume(guard)
      resume(cleanup)
    end

    # Forced close: the scope cannot act, run/3 kills it at its bound, and the
    # link's exit signal alone would leave a child that traps exits alive.

    test "forced close: an HTTP worker whose credentials Need traps exits is dead at return" do
      test = self()

      trapping = fn ->
        Process.flag(:trap_exit, true)
        send(test, {:credentials, self()})
        receive do: (:go -> {:ok, "test-key"})
      end

      settings =
        Fixture.settings(ack_timeout_ms: 10_000, total_timeout_ms: 300_000, credentials: trapping)

      origin = Peer.start(Fixture.open(Fixture.read("text.sse")))
      caller = in_caller(holding_sink(test), settings, origin, false)
      assert_receive {:credentials, worker}, 30_000
      [exchange | _] = callers(worker)
      {:links, worker_links} = Process.info(worker, :links)
      [scope] = worker_links -- [exchange]
      :erlang.suspend_process(scope)
      Process.exit(exchange, :kill)

      assert {{:incomplete, :adapter_error}, _, messages} = await_caller(caller)
      refute Enum.any?(messages, &trace?/1), inspect(messages)
      refute Process.alive?(worker)
      resume(scope)
    end

    test "forced close: a sink that traps exits is dead at return" do
      test = self()

      sink = fn frame ->
        Process.flag(:trap_exit, true)
        send(test, {:held, frame.seq, self()})
        Process.sleep(:infinity)
      end

      settings = Fixture.settings(ack_timeout_ms: 10_000, total_timeout_ms: 300_000)
      origin = Peer.start(Fixture.open(Fixture.read("text.sse")))
      caller = in_caller(sink, settings, origin, false)
      assert_receive {:held, 0, held}, 30_000
      [proxy, exchange | _] = callers(held)
      {:links, links} = Process.info(proxy, :links)
      [guard] = links -- [held]
      {:links, held_links} = Process.info(held, :links)
      [scope] = held_links -- [proxy]
      :erlang.suspend_process(guard)
      :erlang.suspend_process(scope)
      Process.exit(exchange, :kill)

      assert {{:incomplete, :adapter_error}, _, messages} = await_caller(caller)
      refute Enum.any?(messages, &trace?/1), inspect(messages)
      refute Process.alive?(held)
      resume(guard)
      resume(scope)
    end

    # The reviewer's orderings, on the scope itself (scope_start/1,
    # scope_child/2 and scope_end/1 are public only for these tests).

    test "a sink asked for after the scope began closing is refused and never runs" do
      test = self()
      {pid, _} = scope = Elzoo.ProviderStream.scope_start(self())
      ref = Process.monitor(pid)
      :erlang.suspend_process(pid)
      # The close is queued first, then a start request from a late sink call.
      _closer = spawn(fn -> Elzoo.ProviderStream.scope_end(scope) end)
      wait_until(fn -> queued?(pid, :close) end)

      _late =
        spawn(fn ->
          send(test, {:late, Elzoo.ProviderStream.scope_child(scope, fn -> send(test, :ran) end)})
        end)

      wait_until(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 2} end)
      :erlang.resume_process(pid)
      assert_receive {:late, :refused}, 5_000
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
      refute_received :ran
    end

    test "a caller that dies during the scope's cleanup leaves no child alive" do
      test = self()

      # A caller that starts a child which traps exits and holds, then ends
      # the scope; the scope is suspended so the caller dies mid-cleanup.
      caller =
        spawn(fn ->
          scope = Elzoo.ProviderStream.scope_start(self())

          {:ok, child} =
            Elzoo.ProviderStream.scope_child(scope, fn ->
              Process.flag(:trap_exit, true)
              receive do: (:never -> :ok)
            end)

          {pid, _} = scope
          send(test, {:scope, pid, child})
          receive do: (:end -> Elzoo.ProviderStream.scope_end(scope))
        end)

      assert_receive {:scope, scope, child}, 5_000
      ref = Process.monitor(child)
      :erlang.suspend_process(scope)
      send(caller, :end)
      wait_until(fn -> queued?(scope, :close) end)
      Process.exit(caller, :kill)
      :erlang.resume_process(scope)
      assert_receive {:DOWN, ^ref, :process, ^child, :killed}, 6_000
      wait_until(fn -> not Process.alive?(scope) end)
    end

    test "a scope child runs nothing before its go, and its caller is told first" do
      test = self()

      # The child body alone (scope_body/4 is public only for this test): it
      # holds until the go.
      go = make_ref()

      held =
        spawn(fn -> Elzoo.ProviderStream.scope_body(go, test, [], fn -> send(test, :acted) end) end)

      refute_receive :acted, 200
      send(held, {go, :go})
      assert_receive :acted, 5_000

      # In a scope: when a child acts, its caller already holds its pid.
      {_, ref} = scope = Elzoo.ProviderStream.scope_start(self())
      {:ok, child} = Elzoo.ProviderStream.scope_child(scope, fn -> send(test, {:acted, self()}) end)
      assert_receive {:acted, ^child}, 5_000
      assert_received {^ref, :child, ^child}
      Elzoo.ProviderStream.scope_end(scope)
    end

    test "a start queued past its requester's end runs nothing" do
      test = self()

      # The scope holds a start request while its requester (a sink call) is
      # killed, as bounded-call does at the acknowledgement bound.
      {pid, _} = scope = Elzoo.ProviderStream.scope_start(self())
      :erlang.suspend_process(pid)

      requester =
        spawn(fn -> Elzoo.ProviderStream.scope_child(scope, fn -> send(test, :ran) end) end)

      wait_until(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 1} end)
      ref = Process.monitor(requester)
      Process.exit(requester, :kill)
      assert_receive {:DOWN, ^ref, :process, ^requester, :killed}, 5_000
      :erlang.resume_process(pid)
      refute_receive :ran, 300
      Elzoo.ProviderStream.scope_end(scope)
      refute_received :ran

      # A requester that ends between the scope's check and the child's go: the
      # child body runs nothing.
      gone = spawn(fn -> :ok end)
      gone_ref = Process.monitor(gone)
      assert_receive {:DOWN, ^gone_ref, :process, ^gone, _}, 5_000
      go = make_ref()

      body =
        spawn(fn ->
          Elzoo.ProviderStream.scope_body(go, gone, [], fn -> send(test, :ran) end)
        end)

      send(body, {go, :go})
      refute_receive :ran, 300
    end

    test "a child that does not trap exits ends with its requester at once" do
      test = self()
      {pid, _} = scope = Elzoo.ProviderStream.scope_start(self())

      requester =
        spawn(fn ->
          {:ok, child} =
            Elzoo.ProviderStream.scope_child(scope, fn -> receive do: (:never -> :ok) end)

          send(test, {:child, child})
          receive do: (:never -> :ok)
        end)

      assert_receive {:child, child}, 5_000
      ref = Process.monitor(child)
      # The child runs once it has linked to its requester; the kill comes after.
      wait_until(fn -> linked_to?(child, requester) end)
      # The scope is suspended, so only the child's link to its requester can
      # end it.
      :erlang.suspend_process(pid)
      Process.exit(requester, :kill)
      assert_receive {:DOWN, ^ref, :process, ^child, :killed}, 1_000
      :erlang.resume_process(pid)
      Elzoo.ProviderStream.scope_end(scope)
    end

    test "a child that gets to run only after its requester died runs nothing" do
      test = self()
      requester = spawn(fn -> receive do: (:never -> :ok) end)
      go = make_ref()

      # The child is scheduled late: its go is already queued when its
      # requester is killed, and it reaches its link only after that.
      child =
        spawn(fn ->
          receive do: (:late -> :ok)
          Elzoo.ProviderStream.scope_body(go, requester, [], fn -> send(test, :ran) end)
        end)

      ref = Process.monitor(child)
      send(child, {go, :go})
      Process.exit(requester, :kill)
      wait_until(fn -> not Process.alive?(requester) end)
      send(child, :late)
      assert_receive {:DOWN, ^ref, :process, ^child, :normal}, 5_000
      refute_received :ran
    end

    defp linked_to?(pid, other) do
      case Process.info(pid, :links) do
        {:links, links} -> other in links
        nil -> false
      end
    end

    defp queued?(pid, message) do
      case Process.info(pid, :messages) do
        {:messages, messages} -> message in messages
        nil -> false
      end
    end

    defp wait_until(check, tries \\ 5_000) do
      cond do
        check.() ->
          :ok

        tries == 0 ->
          flunk("condition not reached")

        true ->
          Process.sleep(1)
          wait_until(check, tries - 1)
      end
    end
  end

  describe "protocol" do
    # Hand-built event sequences, applied one raw block at a time.
    defp feed(events, limit \\ 1_000) do
      Enum.reduce_while(events, Protocol.new(limit), fn e, p ->
        raw = if is_binary(e), do: e, else: "data: " <> Jason.encode!(e) <> "\n\n"

        case Protocol.block(p, raw) do
          {:ok, p, _} -> {:cont, p}
          {:stop, p} -> {:cont, p}
          {:error, r} -> {:halt, r}
        end
      end)
    end

    @start %{
      "type" => "message_start",
      "message" => %{"id" => "msg_1", "model" => "m", "extra" => 1}
    }
    @text_start %{
      "type" => "content_block_start",
      "index" => 0,
      "content_block" => %{"type" => "text", "text" => ""}
    }
    @tool_start %{
      "type" => "content_block_start",
      "index" => 0,
      "content_block" => %{"type" => "tool_use", "id" => "toolu_1", "name" => "n", "input" => %{}}
    }
    @stop0 %{"type" => "content_block_stop", "index" => 0}
    @delta %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}}
    @end_ %{"type" => "message_stop"}

    defp json(j),
      do: %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "input_json_delta", "partial_json" => j}
      }

    defp text(t),
      do: %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "text_delta", "text" => t}
      }

    test "listed order, member and type rules" do
      assert %{phase: :stopped} =
               feed([
                 ": comment\n\n",
                 %{"type" => "ping"},
                 @start,
                 %{"type" => "future_event"},
                 @text_start,
                 @stop0,
                 @delta,
                 @end_
               ])

      assert %{phase: :stopped, calls: [%{arguments_json: "{}"}]} =
               feed([@start, @tool_start, @stop0, @delta, @end_])

      for {events, reason} <- [
            {[@text_start], :malformed_response},
            {[@start, @start], :malformed_response},
            {[@start, %{@text_start | "index" => 1}], :malformed_response},
            {[@start, @text_start, @text_start], :malformed_response},
            {[@start, @text_start, json("{")], :malformed_response},
            {[@start, @tool_start, text("x")], :malformed_response},
            {[@start, @tool_start, json("[1]"), @stop0], :malformed_response},
            {[@start, @tool_start, json("{"), @stop0], :malformed_response},
            {[@start, @text_start, @delta], :malformed_response},
            {[@start, @end_], :malformed_response},
            {[@start, @delta, @end_, %{"type" => "ping"}], :malformed_response},
            {[@start, @text_start, text(1)], :malformed_response},
            {[%{@start | "message" => %{"id" => "bad id", "model" => "m"}}], :malformed_response},
            {[@start, put_in(@text_start["content_block"], %{"type" => "thinking"})],
             :unsupported_response},
            {[@start, @text_start, put_in(text("x")["delta"]["type"], "citations_delta")],
             :unsupported_response},
            {[@start, %{"type" => "error", "error" => %{}}], :stream_error},
            {[@start, @text_start, text(String.duplicate("x", 21))], :result_limit},
            {["event: ping\ndata: {\"type\":\"message_start\"}\n\n"], :malformed_response}
          ] do
        assert feed(events, 20) == reason, inspect(events)
      end
    end
  end
end
