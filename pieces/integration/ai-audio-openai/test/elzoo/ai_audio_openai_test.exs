# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudioOpenAITest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Elzoo.AiAudio
  alias Elzoo.AiAudio.{Adapter, Binding, Conformance, OpenAI, Outcome, Sink}

  defmodule Bound do
    use Elzoo.AiAudio.Binding, id: "audio-test", provider_account: "speech", recovery_grace_ms: 1000
  end

  setup do
    # Synthetic values only. Every request uses the in-process adapter.
    origin = "https://" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    secret = Base.url_encode64(:crypto.strong_rand_bytes(32))
    samples = Base.encode16(:crypto.strong_rand_bytes(16))

    bytes =
      <<"RIFF", 68::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        8000::little-32, 16000::little-32, 2::little-16, 16::little-16, "data", 32::little-32,
        samples::binary>>

    %{
      config: %{base_url: origin, model: "whisper-1"},
      input: %{raw_bytes: bytes, mime_type: "audio/wav"},
      opts: %{credential: secret, receive_timeout_ms: 5000},
      samples: samples
    }
  end

  defp exchange(ctx, plug) do
    {:ok, wire} = OpenAI.translate(ctx.input, Map.put(ctx.config, :plug, plug))
    {:ok, resp} = OpenAI.call(wire, ctx.opts)
    {wire, resp}
  end

  defp decoded(ctx, plug) do
    {wire, resp} = exchange(ctx, plug)
    OpenAI.decode(resp, wire)
  end

  test "real multipart fields, bearer and fixed path with redacted wire and exchange", ctx do
    secret = ctx.opts.credential
    raw = ctx.input.raw_bytes
    transcript = "synthetic transcript"
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      %{"file" => upload} = params = conn.body_params

      send(
        parent,
        {:multipart, conn.method, conn.request_path, conn.scheme,
         Plug.Conn.get_req_header(conn, "authorization") == ["Bearer " <> secret],
         File.read!(upload.path) == raw, upload.filename, upload.content_type,
         Map.delete(params, "file")}
      )

      Req.Test.json(conn, %{text: transcript, usage: %{type: "duration", seconds: 1}})
    end)

    config = Map.merge(ctx.config, %{language: "en", response_format: "json"})

    log =
      capture_log(fn ->
        {wire, resp} = exchange(%{ctx | config: config}, {Req.Test, __MODULE__})
        assert {:ok, ^transcript, 1} = OpenAI.decode(resp, wire)

        for term <- [wire, resp], value <- [secret, ctx.samples, transcript] do
          refute inspect(term, limit: :infinity, printable_limit: :infinity) =~ value
        end
      end)

    for value <- [secret, ctx.samples, transcript], do: refute(log =~ value)

    assert_received {:multipart, "POST", "/v1/audio/transcriptions", :https, true, true,
                     "audio.wav", "audio/wav",
                     %{"model" => "whisper-1", "language" => "en", "response_format" => "json"}}

    refute_received {:multipart, _, _, _, _, _, _, _, _}
  end

  test "optional fields omitted, file names are fixed and all supported media use the declared MIME",
       ctx do
    parent = self()
    assert Enum.sort(OpenAI.capabilities().mime_types) == Enum.sort(AiAudio.Request.mime_types())

    for mime <- OpenAI.capabilities().mime_types do
      input = %{ctx.input | mime_type: mime}

      assert {:ok, "", :unknown} =
               decoded(%{ctx | input: input}, fn conn ->
                 send(
                   parent,
                   {:fields, Enum.sort(Map.keys(conn.body_params)),
                    conn.body_params["file"].content_type}
                 )

                 Req.Test.json(conn, %{text: ""})
               end)

      assert_received {:fields, ["file", "model"], ^mime}
    end
  end

  test "invalid configuration never supplies a destination or overrides transport policy", ctx do
    for override <- [
          %{base_url: ""},
          %{base_url: String.replace(ctx.config.base_url, "https", "http")},
          %{base_url: ctx.config.base_url <> "/other"},
          %{base_url: ctx.config.base_url <> "?v=1"},
          %{model: "bad\nmodel"},
          %{language: "eng"},
          %{response_format: "text"},
          %{retry: true},
          %{redirect: true},
          %{plug: :bad}
        ] do
      assert {:error, :invalid_request} =
               OpenAI.translate(ctx.input, Map.merge(ctx.config, override))
    end

    assert {:error, :unsupported_feature} =
             OpenAI.translate(%{ctx.input | mime_type: "audio/other"}, ctx.config)
  end

  test "one request per response including redirects, overload and throttling", ctx do
    parent = self()

    for {status, tag} <- [
          {302, :provider_error},
          {307, :provider_error},
          {400, :provider_invalid_request},
          {401, :authentication_failed},
          {403, :permission_denied},
          {404, :not_found},
          {408, :provider_timeout},
          {413, :provider_too_large},
          {422, :provider_invalid_request},
          {429, :throttled},
          {500, :provider_error},
          {503, :overloaded},
          {504, :provider_timeout}
        ] do
      assert {:failure, ^tag} =
               decoded(ctx, fn conn ->
                 send(parent, :request)

                 conn
                 |> Plug.Conn.put_resp_header("location", "/redirected")
                 |> Plug.Conn.send_resp(status, "private detail")
               end)

      assert tag in Outcome.provider_tags()
      assert_received :request
      refute_received :request
    end
  end

  test "aborts oversized bodies including chunked responses, rejects malformed JSON and ambiguous usage",
       ctx do
    for body <- [
          "",
          "{",
          "[]",
          ~s({"text":false}),
          ~s({"text":"x","text":"y"}),
          ~s({"text":"x","usage":{"type":"duration","seconds":-1}}),
          Jason.encode!(%{text: :binary.copy("x", 1_048_576)})
        ] do
      assert {:failure, :malformed_response} = decoded(ctx, &Plug.Conn.send_resp(&1, 200, body))
    end

    assert {:failure, :malformed_response} =
             decoded(ctx, fn conn ->
               conn = Plug.Conn.send_chunked(conn, 200)
               {:ok, conn} = Plug.Conn.chunk(conn, Jason.encode!(%{text: "first"}))
               {:ok, conn} = Plug.Conn.chunk(conn, :binary.copy(" ", 1_048_576))
               conn
             end)

    assert {:ok, "speech", :unknown} =
             decoded(ctx, &Req.Test.json(&1, %{text: "speech", usage: %{type: "tokens"}}))
  end

  test "whole usage is exact, fractional usage stays unknown and oversized errors are opaque",
       ctx do
    for {seconds, expected} <- [{2.0, 2}, {1.5, :unknown}] do
      assert {:ok, "speech", ^expected} =
               decoded(
                 ctx,
                 &Req.Test.json(&1, %{text: "speech", usage: %{type: "duration", seconds: seconds}})
               )
    end

    assert {:failure, :malformed_response} =
             decoded(ctx, &Plug.Conn.send_resp(&1, 429, :binary.copy("x", 1_048_577)))
  end

  test "transport exceptions and failures lose private details without logging or retry", ctx do
    parent = self()
    detail = ctx.opts.credential <> ctx.samples <> "transcript-canary"

    log =
      capture_log(fn ->
        for {plug, expected} <- [
              {fn _ -> raise detail end, :other},
              {fn _ -> exit({:timeout, detail}) end, :timeout},
              {fn conn ->
                 Plug.Conn.put_private(conn, :req_test_exception, %Req.HTTPError{
                   protocol: :http2,
                   reason: :timeout
                 })
               end, :timeout},
              {&Req.Test.transport_error(&1, :closed), :other},
              {&Req.Test.transport_error(&1, :timeout), :timeout}
            ] do
          {:ok, wire} =
            OpenAI.translate(
              ctx.input,
              Map.put(ctx.config, :plug, fn conn ->
                send(parent, :called)
                plug.(conn)
              end)
            )

          assert {:transport, ^expected} = OpenAI.call(wire, ctx.opts)
          assert_received :called
          refute_received :called
        end
      end)

    for value <- [ctx.opts.credential, ctx.samples, "transcript-canary"], do: refute(log =~ value)
  end

  test "shared conformance through admission, credential Need, bounded provider and sink", ctx do
    for id <- Map.keys(Conformance.scenarios()) ++ [:blocked] do
      parent = self()
      raw = ctx.input.raw_bytes
      key = :crypto.strong_rand_bytes(32)

      ref = %{
        audio_staging_id: "record",
        mime_type: "audio/wav",
        byte_size: byte_size(raw),
        max_billable_seconds: 1,
        hmac_sha256: Base.encode16(:crypto.mac(:hmac, :sha256, key, raw), case: :lower)
      }

      plug = fn conn ->
        send(parent, :request)

        case id do
          :success ->
            Req.Test.json(conn, %{text: "transcript-canary"})

          :throttled ->
            Plug.Conn.send_resp(conn, 429, "limited")

          :authentication_failed ->
            Plug.Conn.send_resp(conn, 401, "private")

          :timeout ->
            Req.Test.transport_error(conn, :timeout)

          :blocked ->
            send(parent, {:blocked, self()})
            Process.sleep(:infinity)

          :malformed_response ->
            Plug.Conn.send_resp(conn, 200, "bad")
        end
      end

      {:ok, c} =
        AiAudio.configure(
          binding: Bound,
          provider: OpenAI,
          provider_config: Map.put(ctx.config, :plug, plug),
          total_timeout_ms: if(id == :blocked, do: 500, else: 10000),
          tenant: "tenant",
          host_scope: :scope,
          credentials: fn ->
            send(parent, :credential)
            {:ok, ctx.opts.credential}
          end,
          staged_audio: fn %{id: "record", tenant: "tenant"}, :scope ->
            {:ok, Map.merge(ctx.input, %{hmac_key: key, id: "record"})}
          end,
          sink: Sink.to_pid(parent)
        )

      {:ok, a} = AiAudio.admission(c, Conformance.declaration(ref, "voice", 10000))
      refute_received :request
      refute_received :credential
      {:ok, b} = Binding.load(Bound)

      result =
        Adapter.send_effect(%{
          context: c,
          binding: b.digest,
          key: a.key,
          arguments: a.arguments,
          attempt_id: "attempt"
        })

      assert_received :credential
      assert_received :request
      refute_received :credential
      refute_received :request
      assert_received {AiAudio, _, delivery}

      if id == :blocked do
        assert_received {:blocked, pid}
        refute Process.alive?(pid)
        assert :ok == Conformance.check(:timeout, delivery, 1)
      else
        assert :ok == Conformance.check(id, delivery, 1)
      end

      for value <- [ctx.opts.credential, ctx.samples, "transcript-canary"],
          do: assert(:nomatch == :binary.match(:erlang.term_to_binary(result), value))
    end
  end
end
