# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/object_store_test_helper.exs", __DIR__)

defmodule Elzoo.ObjectStoreStubTest do
  # S13/S14 of the ELZ-053 work record: rows the real server cannot produce on demand, against a
  # loopback stub, and the delivery mapping of every row. No S3 server is needed here.
  use ExUnit.Case, async: true

  alias Elzoo.ObjectStore, as: OS
  alias Elzoo.ObjectStore.Result
  alias Elzoo.ObjectStoreTestHelper, as: H

  defp stub_reply(status, headers, body \\ "") do
    {port, ref} = H.stub({:reply, H.response(status, headers, body)})
    {H.stub_config(port), ref}
  end

  @tag timeout: 70_000
  test "caller_death_stops_request" do
    parent = self()

    c =
      H.stub_config(H.closed_port(),
        credentials: fn ->
          send(parent, {:held_request, self()})
          receive do: (:release -> :error)
        end
      )

    caller = spawn(fn -> OS.put(c, "k", "v", deadline_ms: 120_000) end)
    on_exit(fn -> Process.exit(caller, :kill) end)
    assert_receive {:held_request, request}, 30_000
    on_exit(fn -> Process.exit(request, :kill) end)
    ref = Process.monitor(request)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^request, _}, 30_000
  end

  test "request_leaves_no_message" do
    old = Process.flag(:trap_exit, true)

    try do
      {c, _} = stub_reply(200, [{"x-amz-checksum-sha256", Base.encode64(H.sha("v"))}])
      assert %{status: :committed} = OS.put(c, "k", "v")
      assert_no_call_messages()

      parent = self()

      c =
        H.stub_config(H.closed_port(),
          credentials: fn ->
            send(parent, {:deadline_request, self()})
            receive do: (:release -> :error)
          end
        )

      assert %{status: :unknown, reason: :deadline} = OS.put(c, "k", "v", deadline_ms: 1_000)
      assert_received {:deadline_request, request}
      refute Process.alive?(request)
      assert_no_call_messages()

      c = H.stub_config(H.closed_port(), credentials: fn -> Process.exit(self(), :kill) end)
      assert %{status: :unknown, reason: :adapter_error} = OS.put(c, "k", "v")
      assert_no_call_messages()

      c = H.stub_config(H.closed_port(), credentials: fn -> raise "credential failure" end)

      assert %{status: :refused, reason: :credentials_unavailable, origin: :local} =
               OS.put(c, "k", "v")

      assert_no_call_messages()
    after
      Process.flag(:trap_exit, old)
    end
  end

  defp assert_no_call_messages do
    refute_received {:EXIT, _, _}
    refute_received {:DOWN, _, _, _, _}
    {:messages, messages} = Process.info(self(), :messages)
    refute Enum.any?(messages, &match?({ref, _} when is_reference(ref), &1))
  end

  test "S13 a 200 put without the echoed checksum is unknown{unverified}, never committed" do
    {c, _} = stub_reply(200, [{"etag", "\"abc\""}])
    assert %{status: :unknown, reason: :unverified} = OS.put(c, "k", "v")

    {c, _} = stub_reply(200, [{"x-amz-checksum-sha256", Base.encode64(H.sha("other"))}])
    assert %{status: :unknown, reason: :unverified} = OS.put(c, "k", "v")

    {c, _} =
      stub_reply(200, [{"x-amz-checksum-sha256", Base.encode64(H.sha("v"))}, {"etag", "\"e\""}])

    assert %{status: :committed, etag: "e", bytes: 1} = OS.put(c, "k", "v")
  end

  test "S13 5xx is unknown{server_error}; unexpected statuses are unknown{unexpected}" do
    {c, _} = stub_reply(500, [], "<Error><Code>InternalError</Code></Error>")
    assert %{status: :unknown, reason: :server_error} = OS.put(c, "k", "v")
    {c, _} = stub_reply(500, [])
    assert %{status: :unknown, reason: :server_error} = OS.get(c, "k")
    {c, _} = stub_reply(301, [{"location", "http://elsewhere/"}])
    assert %{status: :unknown, reason: :unexpected} = OS.get(c, "k")
    {c, _} = stub_reply(404, [], "<Error><Code>NoSuchKey</Code></Error>")
    assert %{status: :unknown, reason: :unexpected} = OS.put(c, "k", "v")
    {c, _} = stub_reply(200, [{"content-type", "application/xml"}], "<NotAList/>")
    assert %{status: :unknown} = OS.list(c, "")
  end

  describe "M3: a list page body is capped before it is decoded" do
    # Default page_size 100: the cap is 65_536 + 100 * 8_192 bytes.
    @list_cap 65_536 + 100 * 8_192
    @xml [{"content-type", "application/xml"}]

    defp list_page(keys) do
      "<?xml version='1.0' encoding='UTF-8'?><ListBucketResult><Name>stub-bucket</Name>" <>
        "<IsTruncated>false</IsTruncated>" <>
        Enum.map_join(keys, "", &"<Contents><Key>#{&1}</Key></Contents>") <> "</ListBucketResult>"
    end

    test "a valid page over the cap is unknown{unexpected}, never listed" do
      page = list_page(["p/a"])
      [decl, rest] = String.split(page, "?>", parts: 2)
      # Whitespace after the XML declaration: the old buffered decode listed this page.
      body = decl <> "?>" <> String.duplicate(" ", @list_cap) <> rest
      assert byte_size(body) > @list_cap
      {c, _} = stub_reply(200, @xml, body)
      assert %{status: :unknown, reason: :unexpected} = OS.list(c, "p/")
    end

    test "a page of page_size escaped 1,024-byte keys is under the cap and listed" do
      key = String.duplicate("&quot;", 1_024)
      body = list_page(List.duplicate(key, 100))
      assert byte_size(body) < @list_cap
      {c, _} = stub_reply(200, @xml, body)

      assert %{status: :listed, keys: keys, truncated: false} = OS.list(c, "p/")
      assert keys == List.duplicate(String.duplicate(~s("), 1_024), 100)
    end

    test "an error body over the cap is classified from its first bytes" do
      prefix = "<?xml version='1.0' encoding='UTF-8'?><Error><Code>NoSuchBucket</Code>"
      body = prefix <> String.duplicate(" ", @list_cap) <> "</Error>"
      raw = H.response(404, @xml, body)
      # The head and the code first, then a pause, then the padding: the client has read the
      # prefix before the flood, so :keep_prefix keeps it whatever the socket read sizes are.
      split = byte_size(raw) - byte_size(body) + byte_size(prefix)
      parts = [binary_part(raw, 0, split), binary_part(raw, split, byte_size(raw) - split)]
      {port, _ref} = H.stub({:parts, parts, 50})
      assert %{status: :refused, reason: :no_such_bucket} = OS.list(H.stub_config(port), "p/")
    end

    test "an empty or malformed XML error body is classified by its status, never decoded" do
      for {status, body, reason} <- [
            {403, "", :denied},
            {403, "<Error><Code>AccessDenied", :denied},
            {500, "", :server_error},
            {503, "<?xml version='1.0'?><Error><Co", :server_error}
          ] do
        {c, _} = stub_reply(status, @xml, body)
        assert {^status, %{reason: ^reason}} = {status, OS.list(c, "p/")}
      end
    end
  end

  test "S13 a get whose bytes do not match the stored SHA-256 is unknown{integrity}" do
    {c, _} =
      stub_reply(200, [{"x-amz-checksum-sha256", Base.encode64(H.sha("expected"))}], "tampered")

    assert %{status: :unknown, reason: :integrity} = OS.get(c, "k")
  end

  test "Devin 2: a present but malformed stored checksum is unknown{integrity}, never found" do
    for value <- ["malformed", Base.encode64("short")] do
      {c, _} = stub_reply(200, [{"x-amz-checksum-sha256", value}], "changed")
      assert %{status: :unknown, reason: :integrity} = OS.get(c, "k")
      {c, _} = stub_reply(200, [{"x-amz-checksum-sha256", value}])
      assert %{status: :unknown, reason: :integrity} = OS.head(c, "k")
      {c, _} = stub_reply(200, [{"x-amz-checksum-sha256", value}])
      assert %{status: :unknown, reason: :integrity} = OS.reconcile_put(c, "k", H.sha("changed"))
    end

    {c, _} = stub_reply(200, [], "no checksum stored")
    assert %{status: :found, metadata: %{sha256: nil}} = OS.get(c, "k")
  end

  test "Devin 3: a put poll with a matching checksum but another stored size stays pending" do
    data = "ab"
    sha = H.sha(data)

    {c, _} =
      stub_reply(200, [{"x-amz-checksum-sha256", Base.encode64(sha)}, {"content-length", "1"}])

    req = %{
      context: Elzoo.ObjectStore.Binding.context(c),
      key: String.duplicate("a", 64),
      attempt_id: "attempt-1",
      arguments: Elzoo.ObjectStore.Binding.arguments(:put, key: "k", sha256: sha, bytes: 2)
    }

    assert {:pending, %{"observation" => "size_mismatch"} = ev} =
             Elzoo.ObjectStore.Binding.Put.poll(req)

    assert :ok = Elzoo.ObjectStore.Binding.Put.authenticate({:pending, ev}, req)

    {c, _} =
      stub_reply(200, [{"x-amz-checksum-sha256", Base.encode64(sha)}, {"content-length", "2"}])

    assert %{"outcome" => "completed", "value" => %{"bytes" => 2}} =
             Elzoo.ObjectStore.Binding.Put.poll(%{
               req
               | context: Elzoo.ObjectStore.Binding.context(c)
             })
  end

  test "S13 connection refused is unknown{transport}; a silent server is unknown{deadline}" do
    c = H.stub_config(H.closed_port())
    assert %{status: :unknown, reason: :transport} = OS.put(c, "k", "v", deadline_ms: 2_000)

    {port, _} = H.stub(:silent)
    c = H.stub_config(port)
    started = System.monotonic_time(:millisecond)
    assert %{status: :unknown, reason: :deadline} = OS.put(c, "k", "v", deadline_ms: 300)
    assert System.monotonic_time(:millisecond) - started < 2_000
    {port, _} = H.stub(:silent)

    assert %{status: :unknown, reason: :deadline} =
             OS.get(H.stub_config(port), "k", deadline_ms: 300)
  end

  test "R4: a HEAD 404 without an error code is disambiguated by one bucket HEAD" do
    # The one-shot stub answers 404 to every connection: the bucket HEAD is 404 as well.
    {c, ref} = stub_reply(404, [])
    assert %{status: :refused, reason: :no_such_bucket} = OS.head(c, "k")
    assert_received {:stub_connection, ^ref}
    assert_received {:stub_connection, ^ref}

    {c, _} = stub_reply(404, [{"x-minio-error-code", "NoSuchKey"}])
    assert %{status: :absent} = OS.head(c, "k")
  end

  test "local refusals open no connection (attested no-send)" do
    {port, ref} = H.stub(:silent)
    c = H.stub_config(port, max_object_bytes: 4)

    results = [
      OS.put(c, "k", "12345"),
      OS.put(c, "k", {:stream, ["1"], 5}, content_sha256: H.sha("1")),
      OS.put(c, "k", {:stream, ["v" | :bad], 1}, content_sha256: H.sha("v")),
      OS.put(c, "k", "v", content_sha256: H.sha("other")),
      OS.put(c, "k", {:stream, ["v"], 1}),
      OS.put(c, "a//b", "v"),
      OS.put(c, "k", "v", deadline_ms: 0),
      OS.put(c, "k", "v", content_type: "bad\ntype"),
      OS.put(c, "k", "v", if_absent: 1),
      OS.put(c, "k", "v", if_absent: "true"),
      OS.list(c, "", page_size: 1001),
      OS.list(c, "", continuation: ""),
      OS.get(c, "", []),
      OS.reconcile_put(c, "k", "short"),
      OS.put(H.stub_config(port, credentials: fn -> {:ok, %{}} end), "k", "v"),
      OS.put(H.stub_config(port, credentials: fn -> exit(:boom) end), "k", "v"),
      OS.put(H.stub_config(port, credentials: fn -> throw(:boom) end), "k", "v")
    ]

    for r <- results do
      assert %{status: :refused, origin: :local} = r
      assert {"rejected", "not_dispatched", _} = Result.failure(r)
    end

    assert Enum.map(results, & &1.reason) ==
             ~w(too_large too_large invalid_request checksum_mismatch invalid_request invalid_key invalid_request invalid_request invalid_request invalid_request invalid_request invalid_request invalid_key invalid_request credentials_unavailable credentials_unavailable credentials_unavailable)a

    refute_received {:stub_connection, ^ref}
  end

  test "malformed deadline_unix_ms clocks are local invalid_request refusals with no connection" do
    {port, ref} = H.stub(:silent)
    c = H.stub_config(port)
    at = 1_000_000

    clocks = [
      nil,
      :not_a_function,
      1_000,
      fn _ -> at end,
      fn -> "999000" end,
      fn -> 999_000.0 end,
      fn -> nil end,
      fn -> raise ArgumentError, "clock" end,
      fn -> exit(:clock) end,
      fn -> throw(:clock) end
    ]

    calls = [
      &OS.put(c, "k", "v", &1),
      &OS.get(c, "k", &1),
      &OS.head(c, "k", &1),
      &OS.list(c, "", &1),
      &OS.delete(c, "k", &1),
      &OS.reconcile_put(c, "k", H.sha("v"), &1)
    ]

    for clock <- clocks, call <- calls do
      r = call.(deadline_unix_ms: at, now_unix_ms: clock)
      assert %{status: :refused, reason: :invalid_request, origin: :local} = r
      assert {"rejected", "not_dispatched", _} = Result.failure(r)
    end

    # The other deadline refusals stay local too: a reached instant, a non-integer instant and
    # both deadlines at once.
    for opts <- [
          [deadline_unix_ms: at, now_unix_ms: fn -> at end],
          [deadline_unix_ms: at, now_unix_ms: fn -> at + 1 end],
          [deadline_unix_ms: "1000000", now_unix_ms: fn -> 0 end],
          [deadline_unix_ms: at, deadline_ms: 100, now_unix_ms: fn -> 0 end]
        ] do
      assert %{status: :refused, reason: :invalid_request, origin: :local} =
               OS.put(c, "k", "v", opts)
    end

    refute_received {:stub_connection, ^ref}

    # A valid clock still yields the remaining time: 300 ms against a silent server.
    {port, ref} = H.stub(:silent)

    assert %{status: :unknown, reason: :deadline} =
             OS.get(H.stub_config(port), "k", deadline_unix_ms: at + 300, now_unix_ms: fn -> at end)

    assert_received {:stub_connection, ^ref}
  end

  test "presign now: a non-DateTime or malformed struct is refused; a non-UTC one signs as UTC" do
    c = H.stub_config(1)

    for now <- [
          nil,
          "2026-12-13T00:00:00Z",
          1_765_584_000,
          ~N[2026-12-13 00:00:00],
          ~D[2026-12-13],
          struct(DateTime)
        ] do
      for method <- [:get, :put] do
        r = OS.presign(c, "k", method: method, now: now)
        assert %{status: :refused, reason: :invalid_request, origin: :local} = r
        assert {"rejected", "not_dispatched", _} = Result.failure(r)
      end
    end

    now = ~U[2026-12-13 00:00:00.123456Z]
    assert {:ok, pre} = OS.presign(c, "k", now: now, expires_s: 60)
    assert pre.expires_at == ~U[2026-12-13 00:01:00Z]
    assert pre.url =~ "X-Amz-Date=20261213T000000Z"

    # The same instant in other zones signs exactly as UTC: +07:00 across UTC midnight (local date
    # 2026-12-13, UTC date 2026-12-12) and a DST offset (-04:00 standard plus one hour).
    utc = ~U[2026-12-12 19:00:00Z]

    jakarta = %DateTime{
      year: 2026,
      month: 12,
      day: 13,
      hour: 2,
      minute: 0,
      second: 0,
      microsecond: {123_456, 6},
      time_zone: "Asia/Jakarta",
      zone_abbr: "WIB",
      utc_offset: 25_200,
      std_offset: 0
    }

    santiago = %DateTime{
      year: 2026,
      month: 12,
      day: 12,
      hour: 16,
      minute: 0,
      second: 0,
      microsecond: {0, 0},
      time_zone: "America/Santiago",
      zone_abbr: "-03",
      utc_offset: -14_400,
      std_offset: 3_600
    }

    for method <- [:get, :put] do
      assert {:ok, expected} = OS.presign(c, "k", method: method, now: utc, expires_s: 60)
      assert expected.url =~ "X-Amz-Date=20261212T190000Z"
      assert expected.url =~ "%2F20261212%2Fus-east-1%2Fs3%2Faws4_request"
      assert expected.expires_at == ~U[2026-12-12 19:01:00Z]

      for now <- [jakarta, santiago] do
        assert {:ok, pre} = OS.presign(c, "k", method: method, now: now, expires_s: 60)
        assert pre.url == expected.url
        assert pre.expires_at == ~U[2026-12-12 19:01:00Z]
      end
    end
  end

  test "S14 every row maps to a valid ELZ-011 delivery result" do
    base = %{operation: :put, store: "s", bucket: "b", key: "k"}

    rows =
      [
        Map.merge(base, %{status: :committed, etag: "e", bytes: 1, sha256: "ab"}),
        Map.merge(base, %{status: :committed, etag: nil, bytes: 0, sha256: nil}),
        Map.merge(base, %{
          status: :found,
          body: "secret body",
          metadata: %{etag: "e", size: 1, content_type: "t", last_modified: "x", sha256: nil}
        }),
        Map.put(base, :status, :absent),
        %{
          operation: :list,
          store: "s",
          bucket: "b",
          prefix: "p",
          status: :listed,
          keys: ["p/a"],
          truncated: true,
          continuation: "t"
        }
      ] ++
        for(
          r <- Result.refusal_reasons(),
          o <- [:local, :provider, :adapter],
          valid_refusal?(r, o),
          do: Result.refused(base, r, o)
        ) ++
        for(r <- Result.unknown_reasons(), do: Result.unknown(base, r))

    expected = fn
      %{status: s} when s in [:committed, :found, :absent, :listed] ->
        {"completed", "dispatched"}

      %{status: :refused, reason: :credentials_unavailable} ->
        {"rejected", "not_dispatched"}

      %{status: :refused, origin: :local} ->
        {"rejected", "not_dispatched"}

      %{status: :refused} ->
        {"failed", "dispatched"}

      %{status: :unknown, reason: :deadline} ->
        {"timed_out", "unknown"}

      %{status: :unknown, reason: r} when r in [:transport, :adapter_error] ->
        {"unknown", "unknown"}

      %{status: :unknown} ->
        {"unknown", "dispatched"}
    end

    for row <- rows do
      assert {:ok, env, ^row} =
               OS.to_delivery_result(row, %{
                 "message_id" => "m",
                 "attempt_id" => "a",
                 "deadline_unix_ms" => 9
               })

      assert {env["outcome"], env["dispatch"]} == expected.(row)
      assert env["correlation_id"] == "m"
      refute inspect(env) =~ "secret body"
      assert {:ok, _} = Elzoo.Envelope.validate_result(env)
    end

    assert {:error, :missing_message_id} = OS.to_delivery_result(hd(rows), %{})
    assert_raise FunctionClauseError, fn -> Result.refused(base, :invalid_request, :provider) end
    assert_raise FunctionClauseError, fn -> apply(Result, :unknown, [base, :absent]) end
  end

  defp valid_refusal?(r, o),
    do: not (r in [:invalid_request, :credentials_unavailable] and o != :local)
end

defmodule Elzoo.ObjectStoreGcsStubTest do
  # ELZ-497: the `:gcs` dialect (Google Cloud Storage's XML API with an HMAC key) against the
  # loopback stub, answering like the task's provider observations 1 to 7, and the `:s3` rows that
  # stay as on the base commit. Every case that reaches the stub reads the request it received.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Elzoo.ObjectStore, as: OS
  alias Elzoo.ObjectStoreTestHelper, as: H

  @ak "STUBKEYID"
  @sk "stub-secret-value"
  @marker "DETAILS-MARKER-ELZ497"

  # The request of each `:s3` call, recorded from the stub on the base commit (8b3fb9a1, before
  # `lib/` changed): request line and headers, with the host port, the SigV4 signature and the
  # date masked. Each call is made with a put body "v", key "k" and list prefix "p/".
  @s3_base_requests [
    put: [
      {"PUT /stub-bucket/k",
       [
         {"authorization", "<signature>"},
         {"content-length", "1"},
         {"content-type", "application/octet-stream"},
         {"host", "<host>"},
         {"user-agent", "req/0.7.5"},
         {"x-amz-checksum-sha256", "TJRIXgwhrmxBzh3+e2v6zupato5AokdvUCCOUm9QYIA="},
         {"x-amz-content-sha256",
          "4c94485e0c21ae6c41ce1dfe7b6bfaceea5ab68e40a2476f50208e526f506080"},
         {"x-amz-date", "<date>"}
       ]}
    ],
    put_if_absent: [
      {"PUT /stub-bucket/k",
       [
         {"authorization", "<signature>"},
         {"content-length", "1"},
         {"content-type", "application/octet-stream"},
         {"host", "<host>"},
         {"if-none-match", "*"},
         {"user-agent", "req/0.7.5"},
         {"x-amz-checksum-sha256", "TJRIXgwhrmxBzh3+e2v6zupato5AokdvUCCOUm9QYIA="},
         {"x-amz-content-sha256",
          "4c94485e0c21ae6c41ce1dfe7b6bfaceea5ab68e40a2476f50208e526f506080"},
         {"x-amz-date", "<date>"}
       ]}
    ],
    get: [
      {"GET /stub-bucket/k",
       [
         {"authorization", "<signature>"},
         {"host", "<host>"},
         {"user-agent", "req/0.7.5"},
         {"x-amz-checksum-mode", "ENABLED"},
         {"x-amz-content-sha256",
          "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},
         {"x-amz-date", "<date>"}
       ]}
    ],
    head: [
      {"HEAD /stub-bucket/k",
       [
         {"authorization", "<signature>"},
         {"host", "<host>"},
         {"user-agent", "req/0.7.5"},
         {"x-amz-checksum-mode", "ENABLED"},
         {"x-amz-content-sha256",
          "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},
         {"x-amz-date", "<date>"}
       ]},
      {"HEAD /stub-bucket",
       [
         {"authorization", "<signature>"},
         {"host", "<host>"},
         {"user-agent", "req/0.7.5"},
         {"x-amz-content-sha256",
          "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},
         {"x-amz-date", "<date>"}
       ]}
    ],
    delete: [
      {"DELETE /stub-bucket/k",
       [
         {"authorization", "<signature>"},
         {"host", "<host>"},
         {"user-agent", "req/0.7.5"},
         {"x-amz-content-sha256",
          "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},
         {"x-amz-date", "<date>"}
       ]}
    ],
    list: [
      {"GET /stub-bucket?list-type=2&prefix=p%2F&max-keys=100",
       [
         {"authorization", "<signature>"},
         {"host", "<host>"},
         {"user-agent", "req/0.7.5"},
         {"x-amz-content-sha256",
          "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},
         {"x-amz-date", "<date>"}
       ]}
    ]
  ]

  defp gcs(mode, overrides \\ []) do
    {port, ref} = H.stub(mode)
    {H.stub_config(port, Keyword.merge([dialect: :gcs, region: "auto"], overrides)), ref}
  end

  defp s3(mode, overrides \\ []) do
    {port, ref} = H.stub(mode)
    {H.stub_config(port, overrides), ref}
  end

  defp reply(status, headers, body \\ ""), do: {:reply, H.response(status, headers, body)}

  defp error(code), do: "<?xml version='1.0' encoding='UTF-8'?><Error><Code>#{code}</Code></Error>"

  # A GCS error body (observation 7): the <Details> element names the bucket and the key.
  defp error_details(code) do
    "<?xml version='1.0' encoding='UTF-8'?><Error><Code>#{code}</Code>" <>
      "<Message>The specified key does not exist.</Message>" <>
      "<Details>No such object: #{@marker}/k</Details></Error>"
  end

  # Observation 7: a missing-key HEAD is 404 with an XML content type and a content-length but
  # no body; the bucket HEAD is 200, chunked, with no content-length.
  @missing_head H.response(404, [
                  {"content-type", "application/xml; charset=UTF-8"},
                  {"content-length", "228"}
                ])
  @bucket_head "HTTP/1.1 200 OK\r\ncontent-type: application/xml; charset=UTF-8\r\n" <>
                 "transfer-encoding: chunked\r\nconnection: close\r\n\r\n"
  @absent_then_bucket {:sequence, [@missing_head, @bucket_head]}

  defp request!(ref) do
    assert_receive {:stub_request, ^ref, head}, 2_000
    H.request_headers(head)
  end

  defp values(headers, name), do: for({^name, v} <- headers, do: v)

  defp md5(data), do: Base.encode64(:crypto.hash(:md5, data))
  defp hex(raw), do: Base.encode16(raw, case: :lower)

  defp no_dialect(r) do
    refute Map.has_key?(r, :dialect)
    refute Enum.any?(Map.values(r), &(&1 in [:s3, :gcs]))
    r
  end

  # Each row maps as its row in the existing delivery table (S14); no result carries the dialect.
  defp checked(%{status: _} = r) do
    no_dialect(r)

    assert {:ok, env, ^r} =
             OS.to_delivery_result(r, %{"message_id" => "m", "attempt_id" => "a"})

    assert {env["outcome"], env["dispatch"]} == expected_delivery(r)
    assert {:ok, _} = Elzoo.Envelope.validate_result(env)
    r
  end

  defp expected_delivery(%{status: s}) when s in [:committed, :found, :absent, :listed],
    do: {"completed", "dispatched"}

  defp expected_delivery(%{status: :refused, origin: :local}), do: {"rejected", "not_dispatched"}
  defp expected_delivery(%{status: :refused}), do: {"failed", "dispatched"}
  defp expected_delivery(%{status: :unknown}), do: {"unknown", "dispatched"}

  # A GCS put response (observations 1 and 7): no SHA-256 echo, a CRC32C header and x-goog-hash.
  defp put_ok(goog_hash) do
    reply(
      200,
      [{"etag", "\"e1\""}, {"x-amz-checksum-crc32c", "yZRlqg=="}] ++
        Enum.map(goog_hash, &{"x-goog-hash", &1})
    )
  end

  defp masked({line, headers}) do
    {String.replace(line, ~r/ HTTP\/1\.1\z/, ""),
     headers
     |> Enum.map(fn
       {"host", _} -> {"host", "<host>"}
       {"authorization", _} -> {"authorization", "<signature>"}
       {"x-amz-date", _} -> {"x-amz-date", "<date>"}
       kv -> kv
     end)
     |> Enum.sort()}
  end

  test "G1 Config: dialect defaults to :s3, accepts :gcs, refuses anything else; inspect unchanged" do
    base = [
      store_id: "s",
      endpoint: "http://127.0.0.1:9",
      bucket: "bucket-1",
      region: "auto",
      credentials: fn -> :x end
    ]

    assert {:ok, %{dialect: :s3} = s3} = OS.new(base)
    assert OS.new(base) == OS.new(base ++ [dialect: :s3])
    assert {:ok, %{dialect: :gcs} = gcs} = OS.new(Keyword.put(base, :dialect, :gcs))

    for v <- ["gcs", :azure, nil] do
      assert {:error, {:invalid_config, :dialect}} = OS.new(Keyword.put(base, :dialect, v))
    end

    assert inspect(gcs) == inspect(s3)
  end

  test "G2 a :gcs put is committed when x-goog-hash carries the sent MD5 (two values or one list)" do
    data = "hello world"
    sha = H.sha(data)

    # Observed order: crc32c first, md5 second, so a read of the first value alone fails.
    for goog <- [["crc32c=yZRlqg==", "md5=#{md5(data)}"], ["crc32c=yZRlqg==, md5=#{md5(data)}"]] do
      {c, ref} = gcs(put_ok(goog))

      assert %{status: :committed, etag: "e1", bytes: 11, sha256: sha_hex, key: "k"} =
               checked(OS.put(c, "k", data))

      assert sha_hex == hex(sha)

      {line, headers} = request!(ref)
      assert line == "PUT /stub-bucket/k HTTP/1.1"
      assert values(headers, "content-md5") == [md5(data)]
      assert values(headers, "x-amz-meta-elzoo-sha256") == [Base.encode64(sha)]
      assert values(headers, "x-amz-content-sha256") == [hex(sha)]
      assert values(headers, "x-amz-checksum-sha256") == []
      assert values(headers, "if-none-match") == []
    end
  end

  test "G3 a :gcs put of an empty binary sends the empty MD5 and is committed when it is echoed" do
    empty_md5 = "1B2M2Y8AsgTpgAmY7PhCfg=="
    {c, ref} = gcs(put_ok(["crc32c=AAAAAA==", "md5=#{empty_md5}"]))

    assert %{status: :committed, bytes: 0, sha256: s} = checked(OS.put(c, "k", ""))
    assert s == hex(H.sha(""))
    {_, headers} = request!(ref)
    assert values(headers, "content-md5") == [empty_md5]
    assert values(headers, "content-length") == ["0"]
    assert values(headers, "x-amz-meta-elzoo-sha256") == [Base.encode64(H.sha(""))]
    assert values(headers, "x-amz-content-sha256") == [hex(H.sha(""))]
  end

  test "G4 a :gcs put 200 without the sent MD5 in x-goog-hash is unknown{unverified}" do
    data = "hello world"
    sha = H.sha(data)

    for headers <- [
          [],
          [{"x-goog-hash", "crc32c=yZRlqg=="}],
          [{"x-goog-hash", "crc32c=yZRlqg=="}, {"x-goog-hash", "md5=#{md5("other")}"}],
          [{"x-goog-hash", "crc32c=yZRlqg==, md5=#{md5("other")}"}],
          # An S3-style echo of the sent SHA-256 is not the :gcs verification.
          [{"x-amz-checksum-sha256", Base.encode64(sha)}]
        ] do
      {c, ref} = gcs(reply(200, [{"etag", "\"e1\""} | headers]))
      assert %{status: :unknown, reason: :unverified} = checked(OS.put(c, "k", data))
      {_, sent} = request!(ref)
      assert values(sent, "content-md5") == [md5(data)]
    end
  end

  test "G5 a :gcs put answered 400 BadDigest is refused{checksum_mismatch} from the provider" do
    {c, ref} = gcs(reply(400, [{"content-type", "application/xml"}], error("BadDigest")))

    assert %{status: :refused, reason: :checksum_mismatch, origin: :provider} =
             checked(OS.put(c, "k", "v"))

    {line, headers} = request!(ref)
    assert line == "PUT /stub-bucket/k HTTP/1.1"
    assert values(headers, "content-md5") == [md5("v")]
  end

  test "G6 :gcs refuses a streamed put, if_absent: true and a presigned PUT before any connection" do
    {port, ref} = H.stub(:silent)
    parent = self()

    c =
      H.stub_config(port,
        dialect: :gcs,
        region: "auto",
        max_object_bytes: 16,
        credentials: fn ->
          send(parent, :need_resolved)
          {:ok, %{access_key_id: @ak, secret_access_key: @sk}}
        end
      )

    for r <- [
          OS.put(c, "k", {:stream, ["ab", "c"], 3}, content_sha256: H.sha("abc")),
          OS.put(c, "k", "v", if_absent: true),
          OS.presign(c, "k", method: :put)
        ] do
      assert %{status: :refused, reason: :invalid_request, origin: :local} = checked(r)
    end

    # Every existing local check of put/4 comes first: its own reason wins over the :gcs refusal.
    stream = {:stream, ["ab", "c"], 3}
    assert %{reason: :invalid_key} = OS.put(c, "a//b", stream, content_sha256: H.sha("abc"))
    assert %{reason: :invalid_key} = OS.put(c, "a//b", "v", if_absent: true)

    assert %{reason: :too_large} =
             OS.put(c, "k", {:stream, ["x"], 17}, content_sha256: H.sha("x"))

    assert %{reason: :checksum_mismatch} =
             OS.put(c, "k", "v", content_sha256: H.sha("w"), if_absent: true)

    refute_received :need_resolved
    refute_received {:stub_connection, ^ref}

    # The same stream is sent under :s3, and a presigned GET stays available under :gcs.
    sha = H.sha("abc")

    {s3c, s3ref} =
      s3(reply(200, [{"x-amz-checksum-sha256", Base.encode64(sha)}]), max_object_bytes: 16)

    assert %{status: :committed} =
             OS.put(s3c, "k", {:stream, ["ab", "c"], 3}, content_sha256: sha)

    request!(s3ref)
    assert {:ok, %{method: :get}} = OS.presign(c, "k", method: :get)
  end

  test "G7 a :gcs get compares the body with the metadata SHA-256, never the S3 checksum header" do
    data = "stored body"
    meta = Base.encode64(H.sha(data))

    {c, ref} = gcs(reply(200, [{"x-amz-meta-elzoo-sha256", meta}], data))
    assert %{status: :found, body: ^data, metadata: %{sha256: s}} = checked(OS.get(c, "k"))
    assert s == hex(H.sha(data))
    {line, headers} = request!(ref)
    assert line == "GET /stub-bucket/k HTTP/1.1"
    assert values(headers, "x-amz-checksum-mode") == ["ENABLED"]

    for value <- [Base.encode64(H.sha("other")), "malformed"] do
      {c, ref} = gcs(reply(200, [{"x-amz-meta-elzoo-sha256", value}], data))
      assert %{status: :unknown, reason: :integrity} = checked(OS.get(c, "k"))
      request!(ref)
    end

    {c, ref} =
      gcs(reply(200, [{"x-amz-checksum-sha256", Base.encode64(H.sha("other"))}], data))

    assert %{status: :found, body: ^data, metadata: %{sha256: nil}} = checked(OS.get(c, "k"))
    request!(ref)
  end

  test "G8 a :gcs head returns the metadata SHA-256 even beside another valid S3 checksum header" do
    {c, ref} =
      gcs(
        reply(200, [
          {"x-amz-meta-elzoo-sha256", Base.encode64(H.sha("meta"))},
          {"x-amz-checksum-sha256", Base.encode64(H.sha("other"))},
          {"etag", "\"e2\""}
        ])
      )

    assert %{status: :found, metadata: %{sha256: s, etag: "e2"}} = checked(OS.head(c, "k"))
    assert s == hex(H.sha("meta"))
    {line, headers} = request!(ref)
    assert line == "HEAD /stub-bucket/k HTTP/1.1"
    assert values(headers, "x-amz-checksum-mode") == ["ENABLED"]
  end

  test "G9 a :gcs head 404 without a code, then a bucket HEAD 200, is absent (observed shapes)" do
    {c, ref} = gcs(@absent_then_bucket)
    assert %{status: :absent, key: "k"} = checked(OS.head(c, "k"))
    {object, _} = request!(ref)
    {bucket, _} = request!(ref)
    assert object == "HEAD /stub-bucket/k HTTP/1.1"
    assert bucket =~ ~r{\AHEAD /stub-bucket/? HTTP/1.1\z}
  end

  test "G10 :gcs delete: 204 and 404 NoSuchKey committed, 404 NoSuchBucket refused; no <Details>" do
    xml = [{"content-type", "application/xml; charset=UTF-8"}]
    committed = %{status: :committed, etag: nil, bytes: 0, sha256: nil}

    rows = [
      {H.response(204, [{"content-length", "0"}]), committed},
      {H.response(404, xml, error_details("NoSuchKey")), committed},
      {H.response(404, xml, error_details("NoSuchBucket")),
       %{status: :refused, reason: :no_such_bucket, origin: :provider}},
      {H.response(404, []), %{status: :unknown, reason: :unexpected}}
    ]

    for {response, row} <- rows do
      {c, ref} = gcs({:reply, response})
      r = checked(OS.delete(c, "k"))

      assert r ==
               Map.merge(%{operation: :delete, store: "stub", bucket: "stub-bucket", key: "k"}, row)

      {line, _} = request!(ref)
      assert line == "DELETE /stub-bucket/k HTTP/1.1"
      assert H.free_of?(r, [@marker])
      {:ok, env, _} = OS.to_delivery_result(r, %{"message_id" => "m"})
      assert H.free_of?(env, [@marker])
    end
  end

  test "G11 :gcs reconcile_put: match, mismatch and absent through the metadata SHA-256" do
    sha = H.sha("intended")

    {c, ref} = gcs(reply(200, [{"x-amz-meta-elzoo-sha256", Base.encode64(sha)}]))

    assert %{status: :reconciled, observation: :match, head: h} =
             no_dialect(OS.reconcile_put(c, "k", sha))

    checked(h)
    request!(ref)

    {c, ref} =
      gcs(
        reply(200, [
          {"x-amz-meta-elzoo-sha256", Base.encode64(H.sha("other"))},
          {"x-amz-checksum-sha256", Base.encode64(sha)}
        ])
      )

    assert %{status: :reconciled, observation: :mismatch} =
             no_dialect(OS.reconcile_put(c, "k", sha))

    request!(ref)

    {c, ref} = gcs(@absent_then_bucket)

    assert %{status: :reconciled, observation: :absent, head: %{status: :absent}} =
             no_dialect(OS.reconcile_put(c, "k", sha))

    request!(ref)
    request!(ref)
  end

  test "G12 :s3 calls send exactly the header names and values recorded on the base commit" do
    sha = Base.encode64(H.sha("v"))
    ok = reply(200, [{"x-amz-checksum-sha256", sha}])

    list =
      reply(
        200,
        [{"content-type", "application/xml"}],
        "<ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>"
      )

    calls = [
      put: {ok, &OS.put(&1, "k", "v"), 1},
      put_if_absent: {ok, &OS.put(&1, "k", "v", if_absent: true), 1},
      get: {reply(200, [], "v"), &OS.get(&1, "k"), 1},
      head: {{:sequence, [H.response(404, []), H.response(200, [])]}, &OS.head(&1, "k"), 2},
      delete: {reply(204, []), &OS.delete(&1, "k"), 1},
      list: {list, &OS.list(&1, "p/"), 1}
    ]

    for overrides <- [[], [dialect: :s3]], {name, {mode, call, n}} <- calls do
      {c, ref} = s3(mode, overrides)
      checked(call.(c))
      sent = for _ <- 1..n, do: masked(request!(ref))
      assert {name, sent} == {name, Keyword.fetch!(@s3_base_requests, name)}
    end
  end

  test "G13 :s3 unchanged: delete 404 NoSuchKey unexpected, S3 checksum read, presigned PUT" do
    {c, ref} = s3(reply(404, [{"content-type", "application/xml"}], error("NoSuchKey")))
    assert %{status: :unknown, reason: :unexpected} = checked(OS.delete(c, "k"))
    request!(ref)

    {c, ref} =
      s3(
        reply(200, [
          {"x-amz-checksum-sha256", Base.encode64(H.sha("checksum"))},
          {"x-amz-meta-elzoo-sha256", Base.encode64(H.sha("meta"))}
        ])
      )

    assert %{status: :found, metadata: %{sha256: s}} = checked(OS.head(c, "k"))
    assert s == hex(H.sha("checksum"))
    request!(ref)

    {c, ref} = s3(put_ok(["md5=#{md5("v")}"]))
    assert %{status: :unknown, reason: :unverified} = checked(OS.put(c, "k", "v"))
    request!(ref)

    {port, ref} = H.stub(:silent)
    assert {:ok, %{method: :put}} = OS.presign(H.stub_config(port), "k", method: :put)
    refute_received {:stub_connection, ^ref}
  end

  test "G14 the :gcs rows carry neither the secret nor the access-key ID" do
    data = "secret-free body"
    sha = H.sha(data)
    meta = [{"x-amz-meta-elzoo-sha256", Base.encode64(sha)}]

    list_body =
      "<?xml version='1.0' encoding='UTF-8'?><ListBucketResult><Name>stub-bucket</Name>" <>
        "<IsTruncated>false</IsTruncated><Contents><Key>p/a</Key></Contents></ListBucketResult>"

    rows = [
      {put_ok(["crc32c=AAAAAA==", "md5=#{md5(data)}"]), &OS.put(&1, "k", data)},
      {reply(200, []), &OS.put(&1, "k", data)},
      {reply(400, [], error("BadDigest")), &OS.put(&1, "k", data)},
      {reply(200, meta, data), &OS.get(&1, "k")},
      {reply(200, [{"x-amz-meta-elzoo-sha256", "malformed"}], data), &OS.get(&1, "k")},
      {reply(200, meta), &OS.head(&1, "k")},
      {@absent_then_bucket, &OS.head(&1, "k")},
      {reply(200, [{"content-type", "application/xml"}], list_body), &OS.list(&1, "p/")},
      {reply(204, [{"content-length", "0"}]), &OS.delete(&1, "k")},
      {reply(404, [], error_details("NoSuchKey")), &OS.delete(&1, "k")},
      {reply(404, [], error_details("NoSuchBucket")), &OS.delete(&1, "k")},
      {reply(200, meta), &OS.reconcile_put(&1, "k", sha)},
      {:silent, &OS.put(&1, "k", {:stream, [data], byte_size(data)}, content_sha256: sha)},
      {:silent, &OS.put(&1, "k", data, if_absent: true)},
      {:silent, &OS.presign(&1, "k", method: :put)}
    ]

    {results, log} =
      with_log([level: :debug], fn ->
        for {mode, call} <- rows do
          {c, _ref} = gcs(mode)
          assert H.free_of?(c, [@sk, @ak])
          call.(c)
        end
      end)

    for r <- results do
      assert H.free_of?(r, [@sk, @ak])
      delivered = with %{status: :reconciled, head: h} <- r, do: h
      {:ok, envelope, _} = OS.to_delivery_result(delivered, %{"message_id" => "m-1"})
      assert H.free_of?(envelope, [@sk, @ak])
    end

    refute String.contains?(log, @sk)
    refute String.contains?(log, @ak)

    {c, _} = gcs(:silent)
    {{:ok, pre}, log2} = with_log([level: :debug], fn -> OS.presign(c, "k") end)
    assert H.free_of?(inspect(pre), [@sk, @ak, pre.url])
    refute String.contains?(log2, pre.url)
  end

  test "G16 a :gcs Binding put whose body function returns a stream is a no-send invalid_request" do
    alias Elzoo.ObjectStore.Binding

    data = "streamed"

    req = %{
      arguments: Binding.arguments(:put, key: "k", sha256: H.sha(data), bytes: byte_size(data)),
      key: "m",
      attempt_id: "a",
      context: nil
    }

    body = fn _ -> {:stream, [data], byte_size(data)} end

    {c, ref} = gcs(:silent)
    req = %{req | context: Binding.context(c, body: body)}
    assert {:error, :invalid_request, :local} = Binding.Put.send_effect(req)
    assert :invalid_request in Binding.no_send_attestations()
    refute_received {:stub_connection, ^ref}

    # The same body function is sent under :s3.
    {s3c, s3ref} = s3(reply(200, [{"x-amz-checksum-sha256", Base.encode64(H.sha(data))}]))
    req = %{req | context: Binding.context(s3c, body: body)}
    assert %{"outcome" => "completed"} = Binding.Put.send_effect(req)
    {line, _} = request!(s3ref)
    assert line == "PUT /stub-bucket/k HTTP/1.1"
  end

  test "G15 stub harness: :silent reports the request head; a sequence repeats its last reply" do
    {port, ref} = H.stub(:silent)
    c = H.stub_config(port, dialect: :gcs, region: "auto")
    task = Task.async(fn -> OS.get(c, "k", deadline_ms: 3_000) end)
    assert {"GET /stub-bucket/k HTTP/1.1", _} = request!(ref)
    assert %{status: :unknown, reason: :deadline} = Task.await(task, 5_000)

    {c, ref} = gcs({:sequence, [H.response(200, [], "one"), H.response(200, [], "two")]})
    assert %{status: :found, body: "one"} = OS.get(c, "k")
    assert %{status: :found, body: "two"} = OS.get(c, "k")
    assert %{status: :found, body: "two"} = OS.get(c, "k")
    for _ <- 1..3, do: request!(ref)
  end

  test "R9-18: Config, Result, and Binding refuse structs, improper lists, and float byte counts" do
    alias Elzoo.ObjectStore.{Binding, Config, Result}

    assert {:error, {:invalid_config, :options}} = Config.new(%URI{})

    assert {:error, {:invalid_config, :options}} =
             Config.new([{:endpoint, "http://127.0.0.1:9"} | :bad])

    assert {:error, {:invalid_config, :options}} = Config.new([:not_a_pair])

    assert {:error, {:invalid_config, :credentials}} =
             Config.new(
               store_id: "stub-store",
               endpoint: "http://127.0.0.1:9",
               bucket: "stub-bucket",
               region: "us-east-1",
               credentials: {Kernel, :self, [1 | 2]}
             )

    assert {:error, :missing_message_id} =
             Result.to_delivery_result(
               %{status: :committed, bytes: 1, etag: "e", sha256: <<0::256>>},
               %URI{}
             )

    sha = H.sha("hello")
    put_args = Binding.arguments(:put, key: "k", sha256: sha, bytes: 5)
    put_req = %{arguments: put_args}

    assert :error =
             Binding.Put.validate_result(
               %{"value_schema_id" => "elzoo/object-store-intent-put", "value" => %URI{}},
               put_req
             )

    assert :error =
             Binding.Put.validate_result(
               %{
                 "value_schema_id" => "elzoo/object-store-intent-put",
                 "value" => %{
                   "key" => "k",
                   "sha256" => Base.encode16(sha, case: :lower),
                   "bytes" => 5.0
                 }
               },
               put_req
             )

    del_req = %{arguments: Binding.arguments(:delete, key: "k")}

    assert :error =
             Binding.Delete.validate_result(
               %{"value_schema_id" => "elzoo/object-store-intent-delete", "value" => %URI{}},
               del_req
             )
  end

  test "R12-14.1: all operations refuse non-keyword, improper, and unknown opts locally before any connection" do
    {port, ref} = H.stub(:silent)
    c = H.stub_config(port)
    sha = H.sha("body")

    bad_opts = [
      %{deadline_ms: 5_000},
      :not_a_list,
      [:not_a_pair],
      [{:deadline_ms, 5_000} | :tail],
      [unknown_opt: true]
    ]

    for opts <- bad_opts do
      assert %{status: :refused, reason: :invalid_request, origin: :local} =
               checked(OS.put(c, "k", "body", opts))

      assert %{status: :refused, reason: :invalid_request, origin: :local} =
               checked(OS.get(c, "k", opts))

      assert %{status: :refused, reason: :invalid_request, origin: :local} =
               checked(OS.head(c, "k", opts))

      assert %{status: :refused, reason: :invalid_request, origin: :local} =
               checked(OS.list(c, "p/", opts))

      assert %{status: :refused, reason: :invalid_request, origin: :local} =
               checked(OS.delete(c, "k", opts))

      assert %{status: :refused, reason: :invalid_request, origin: :local} =
               checked(OS.reconcile_put(c, "k", sha, opts))

      assert %{status: :refused, reason: :invalid_request, origin: :local} =
               checked(OS.presign(c, "k", opts))
    end

    # Misspelled conditional-write option (including mixed with valid options) must be refused instead of silently overwriting.
    assert %{status: :refused, reason: :invalid_request, origin: :local} =
             checked(OS.put(c, "k", "body", if_not_exists: true))

    assert %{status: :refused, reason: :invalid_request, origin: :local} =
             checked(OS.put(c, "k", "body", deadline_ms: 5_000, if_not_exists: true))

    # Operation-specific options are rejected on operations that do not accept them.
    assert %{status: :refused, reason: :invalid_request, origin: :local} =
             checked(OS.get(c, "k", if_absent: true))

    assert %{status: :refused, reason: :invalid_request, origin: :local} =
             checked(OS.head(c, "k", page_size: 10))

    assert %{status: :refused, reason: :invalid_request, origin: :local} =
             checked(OS.delete(c, "k", content_type: "text/plain"))

    assert %{status: :refused, reason: :invalid_request, origin: :local} =
             checked(OS.reconcile_put(c, "k", sha, if_absent: true))

    # presign performs no I/O; verify credentials callback is not invoked on invalid opts.
    parent = self()

    c_cred = %{
      c
      | credentials: fn ->
          send(parent, :cred_called)
          {:ok, %{access_key_id: "a", secret_access_key: "b"}}
        end
    }

    assert %{status: :refused, reason: :invalid_request, origin: :local} =
             checked(OS.presign(c_cred, "k", deadline_ms: 5_000))

    refute_received :cred_called
    refute_received {:stub_connection, ^ref}
  end

  test "R15 #1745: ListXml decodes entities, CDATA, namespaces, comments/PIs, and rejects malformed XML" do
    alias Elzoo.ObjectStore.ListXml

    bom = <<0xEF, 0xBB, 0xBF>>

    xml =
      bom <>
        ~s(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>) <>
        ~s(<!-- prolog comment --><?custom-pi data?>) <>
        ~s(<s3:ListBucketResult xmlns:s3="http://s3.amazonaws.com/doc/2006-03-01/">) <>
        ~s(<s3:Name>stub-bucket</s3:Name>) <>
        ~s(<s3:IsTruncated>true</s3:IsTruncated>) <>
        ~s(<s3:Contents>) <>
        ~s(<s3:Key> p/a &amp; &lt;b&gt; &quot;c&quot; &apos;d&apos; &#65;&#x62;&#x2603;&#128640; &amp;lt; </s3:Key>) <>
        ~s(<s3:Owner><s3:Key>ignored-nested-key</s3:Key></s3:Owner>) <>
        ~s(</s3:Contents>) <>
        ~s(<s3:Contents>) <>
        ~s(<s3:Key>p/<!-- ignored --><![CDATA[<raw&text>\r\nline2]]>&#13;end</s3:Key>) <>
        ~s(</s3:Contents>) <>
        ~s(<s3:CommonPrefixes><s3:Key>ignored-common-prefix-key</s3:Key></s3:CommonPrefixes>) <>
        ~s(<s3:NextContinuationToken>tok&amp;next&#x31;</s3:NextContinuationToken>) <>
        ~s(</s3:ListBucketResult><!-- epilog -->)

    {c, _ref} = s3(reply(200, [{"content-type", "application/xml"}], xml))

    assert %{
             status: :listed,
             keys: [
               " p/a & <b> \"c\" 'd' Ab☃🚀 &lt; ",
               "p/<raw&text>\nline2\rend"
             ],
             truncated: true,
             continuation: "tok&next1"
           } = checked(OS.list(c, "p/"))

    # Extracted keys and continuation tokens must not retain a large surrounding XML buffer.
    padded_xml =
      "<ListBucketResult><Prefix>" <>
        String.duplicate("x", 200_000) <>
        "</Prefix><IsTruncated>true</IsTruncated>" <>
        "<Contents><Key>p/small</Key></Contents>" <>
        "<NextContinuationToken>tok1</NextContinuationToken></ListBucketResult>"

    assert {:ok, %{keys: [k], next_continuation_token: tok}} = ListXml.parse(padded_xml, 10)
    assert k == "p/small"
    assert tok == "tok1"
    assert :binary.referenced_byte_size(k) < 1_024
    assert :binary.referenced_byte_size(tok) < 1_024

    # Malformed XML, DOCTYPE/DTD, invalid entities/chars, structural violations, and excess depth
    # are rejected as unknown{unexpected}.
    deep_open = for i <- 1..70, into: "", do: "<d#{i}>"
    deep_close = for i <- 70..1//-1, into: "", do: "</d#{i}>"

    malformed_bodies = [
      "",
      "   ",
      "plain text",
      <<0xFF, 0xFE>>,
      "<!DOCTYPE ListBucketResult [<!ENTITY x \"a\">]><ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated>",
      "<ListBucketResult><IsTruncated>false</Wrong></ListBucketResult>",
      "<s3:ListBucketResult><s3:IsTruncated>false</IsTruncated></s3:ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>trailing",
      "<ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult><Extra/>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&unknown;</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>a&b</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&amp</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&#;</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&#x;</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&#0;</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&#x0;</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&#11;</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&#xD800;</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&#xFFFE;</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&#x110000;</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>a" <>
        <<0>> <> "b</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>a" <>
        <<0xEF, 0xBF, 0xBE>> <> "b</Key></Contents></ListBucketResult>",
      "<ListBucketResult a=1><IsTruncated>false</IsTruncated></ListBucketResult>",
      "<ListBucketResult a=\"1\"b=\"2\"><IsTruncated>false</IsTruncated></ListBucketResult>",
      "<ListBucketResult a=\"1\" a=\"2\"><IsTruncated>false</IsTruncated></ListBucketResult>",
      "<ListBucketResult a=\"1<2\"><IsTruncated>false</IsTruncated></ListBucketResult>",
      "<ListBucketResult><!-- a -- b --><IsTruncated>false</IsTruncated></ListBucketResult>",
      "<ListBucketResult><!-- unclosed",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key><![CDATA[unclosed</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>a]]>b</Key></Contents></ListBucketResult>",
      " <?xml version=\"1.0\"?><ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>",
      "<?xml version=\"1.0\" encoding=\"UTF-16\"?><ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>",
      "<ListBucketResult>" <>
        deep_open <> deep_close <> "<IsTruncated>false</IsTruncated></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents/></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Size>1</Size></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key/></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key></Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>a</Key><Key>b</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>a<x/>b</Key></Contents></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><IsTruncated>false</IsTruncated></ListBucketResult>",
      "<ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken>a</NextContinuationToken><NextContinuationToken>b</NextContinuationToken></ListBucketResult>",
      "<ListBucketResult><IsTruncated>true</IsTruncated></ListBucketResult>",
      "<ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken/></ListBucketResult>",
      "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>1</Key></Contents><Contents><Key>2</Key></Contents><Contents><Key>3</Key></Contents></ListBucketResult>"
    ]

    for body <- malformed_bodies do
      {c, _ref} = s3(reply(200, [{"content-type", "application/xml"}], body))

      assert %{status: :unknown, reason: :unexpected} =
               checked(OS.list(c, "p/", page_size: 2)),
             "expected unknown{unexpected} for body: #{inspect(body)}"
    end
  end

  test "R15 #1745: ListXml enforces scoped XML namespaces and rejects undeclared prefixes" do
    alias Elzoo.ObjectStore.ListXml

    # Foreign-namespace elements (even with local names Key, IsTruncated, Contents,
    # NextContinuationToken) neither substitute for S3 fields nor collide as duplicates.
    foreign_ignored_xml =
      ~s(<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/" xmlns:ext="urn:other" xml:space="preserve">) <>
        ~s(<ext:IsTruncated>true</ext:IsTruncated>) <>
        ~s(<ext:NextContinuationToken>bogus-tok</ext:NextContinuationToken>) <>
        ~s(<ext:Contents><ext:Key>p/foreign-contents</ext:Key></ext:Contents>) <>
        ~s(<Contents><ext:Key>p/foreign-key</ext:Key><Key>p/real-1</Key></Contents>) <>
        ~s(<s3:Contents xmlns:s3="http://s3.amazonaws.com/doc/2006-03-01/"><Key>p/real-2</Key></s3:Contents>) <>
        ~s(<Contents><Key xmlns="urn:other">p/rebound-default</Key><Key>p/real-3</Key></Contents>) <>
        ~s(<IsTruncated>false</IsTruncated>) <>
        ~s(</ListBucketResult>)

    {c, _ref} = s3(reply(200, [{"content-type", "application/xml"}], foreign_ignored_xml))

    assert %{
             status: :listed,
             keys: ["p/real-1", "p/real-2", "p/real-3"],
             truncated: false,
             continuation: nil
           } = checked(OS.list(c, "p/", page_size: 10))

    # Undeclared prefixes, out-of-scope prefixes, foreign-only required fields, undeclared
    # default namespaces, and invalid xmlns declarations are rejected as unknown{unexpected}.
    rejected_bodies = [
      {~s(<ListBucketResult><IsTruncated>false</IsTruncated><Contents><bogus:Key>p/x</bogus:Key><Key>p/y</Key></Contents></ListBucketResult>),
       {:error, :undeclared_namespace_prefix}},
      {~s(<ListBucketResult><IsTruncated>false</IsTruncated><bogus:Other/></ListBucketResult>),
       {:error, :undeclared_namespace_prefix}},
      {~s(<ListBucketResult bogus:attr="1"><IsTruncated>false</IsTruncated></ListBucketResult>),
       {:error, :undeclared_namespace_prefix}},
      {~s(<ListBucketResult><ext:Other xmlns:ext="urn:other"/><ext:Other/><IsTruncated>false</IsTruncated></ListBucketResult>),
       {:error, :undeclared_namespace_prefix}},
      {~s(<ListBucketResult xmlns:ext="urn:other"><IsTruncated>false</IsTruncated><Contents><ext:Key>p/unrelated</ext:Key></Contents></ListBucketResult>),
       {:error, :missing_key}},
      {~s(<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/" xmlns:ext="urn:other"><ext:IsTruncated>false</ext:IsTruncated></ListBucketResult>),
       {:ok, %{keys: [], is_truncated: nil, next_continuation_token: nil}}},
      {~s(<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><IsTruncated>false</IsTruncated><Contents><Key xmlns="">p/x</Key></Contents></ListBucketResult>),
       {:error, :missing_key}},
      {~s(<ListBucketResult xmlns:ext=""><IsTruncated>false</IsTruncated></ListBucketResult>),
       {:error, :invalid_namespace_decl}},
      {~s(<ListBucketResult xmlns:xmlns="urn:x"><IsTruncated>false</IsTruncated></ListBucketResult>),
       {:error, :invalid_namespace_decl}},
      {~s(<ListBucketResult xmlns:xml="urn:wrong"><IsTruncated>false</IsTruncated></ListBucketResult>),
       {:error, :invalid_namespace_decl}},
      {~s(<ListBucketResult xmlns="http://www.w3.org/2000/xmlns/"><IsTruncated>false</IsTruncated></ListBucketResult>),
       {:error, :invalid_namespace_decl}},
      {~s(<ListBucketResult xmlns:a="urn:1" xmlns:b="urn:1" a:x="1" b:x="2"><IsTruncated>false</IsTruncated></ListBucketResult>),
       {:error, :duplicate_attribute}}
    ]

    for {body, expected_parse} <- rejected_bodies do
      {c, _ref} = s3(reply(200, [{"content-type", "application/xml"}], body))

      assert %{status: :unknown, reason: :unexpected} =
               checked(OS.list(c, "p/", page_size: 10)),
             "expected unknown{unexpected} for namespace-invalid body: #{inspect(body)}"

      assert ListXml.parse(body, 10) == expected_parse
    end
  end

  test "R15 #1745: Binding.arguments/2 enforces key, content_type, bytes uint64, and frame bounds" do
    alias Elzoo.ObjectStore.Binding

    sha = H.sha("payload")
    max_uint64 = 0xFFFFFFFFFFFFFFFF

    # Boundary valid values round-trip cleanly.
    max_key = String.duplicate("k", 1_024)
    max_ct = String.duplicate("a", 256)

    for bytes <- [0, max_uint64] do
      encoded =
        Binding.arguments(:put, key: max_key, sha256: sha, bytes: bytes, content_type: max_ct)

      assert {:ok,
              %{operation: :put, key: ^max_key, sha256: ^sha, bytes: ^bytes, content_type: ^max_ct}} =
               Binding.decode(encoded)
    end

    assert {:ok, %{operation: :delete, key: ^max_key}} =
             Binding.decode(Binding.arguments(:delete, key: max_key))

    # Overflowing bytes (2^64 would silently wrap to 0 in <<bytes::unsigned-64>>) and negative/non-int bytes fail.
    for bad_bytes <- [max_uint64 + 1, max_uint64 + 100, -1, 1.0, "1", nil] do
      assert_raise ArgumentError, fn ->
        Binding.arguments(:put, key: "k", sha256: sha, bytes: bad_bytes)
      end
    end

    # Invalid keys (including > 1024 and >= 65_536 which would wrap 16-bit frame length) fail on :put and :delete.
    for bad_key <- [
          "",
          "a//b",
          "../escape",
          "ctl\nkey",
          <<0xFF>>,
          String.duplicate("k", 1_025),
          String.duplicate("k", 65_536),
          :atom
        ] do
      assert_raise ArgumentError, fn ->
        Binding.arguments(:put, key: bad_key, sha256: sha, bytes: 1)
      end

      assert_raise ArgumentError, fn ->
        Binding.arguments(:delete, key: bad_key)
      end
    end

    # Invalid content_type (empty, control char, invalid UTF-8, > 256, >= 65_536) fails.
    for bad_ct <- [
          "",
          "text/plain\r\n",
          <<"text/", 0xFF>>,
          String.duplicate("a", 257),
          String.duplicate("a", 65_536),
          :plain
        ] do
      assert_raise ArgumentError, fn ->
        Binding.arguments(:put, key: "k", sha256: sha, bytes: 1, content_type: bad_ct)
      end
    end

    # Invalid sha256 fails.
    for bad_sha <- ["short", <<0::248>>, nil, 123] do
      assert_raise ArgumentError, fn ->
        Binding.arguments(:put, key: "k", sha256: bad_sha, bytes: 1)
      end
    end

    # Binding.decode/1 refuses forged wire payloads with invalid content_type or invalid key.
    oversized_ct = String.duplicate("a", 257)

    raw_oversized_ct =
      "elzoo/object-store-put/1" <>
        <<1::unsigned-16, "k", sha::binary, 1::unsigned-64, byte_size(oversized_ct)::unsigned-16,
          oversized_ct::binary>>

    assert :error = Binding.decode(raw_oversized_ct)
  end

  test "R15 #1745: Request.guarded/2 fails fast with unknown{transport} on stream underflow" do
    # Without underflow detection, a short stream halts cleanly after sending fewer bytes than
    # Content-Length and waits until deadline_ms (5_000 ms) returning unknown{deadline}.
    for {chunks, declared} <- [{["ab"], 5}, {[], 5}, {["a", "b"], 10}] do
      {c, ref} = s3(:silent)
      started = System.monotonic_time(:millisecond)

      assert %{status: :unknown, reason: :transport} =
               OS.put(c, "k", {:stream, chunks, declared},
                 content_sha256: H.sha("ab"),
                 deadline_ms: 5_000
               )

      assert System.monotonic_time(:millisecond) - started < 2_000
      assert_receive {:stub_connection, ^ref}, 2_000
    end

    # Overflow also fails fast as unknown{transport}.
    {c, _ref} = s3(:silent)

    assert %{status: :unknown, reason: :transport} =
             OS.put(c, "k", {:stream, ["abc", "def"], 5},
               content_sha256: H.sha("abcdef"),
               deadline_ms: 5_000
             )

    # An exact zero-byte stream succeeds cleanly without triggering underflow.
    sha_empty = H.sha("")
    {c, ref} = s3(reply(200, [{"x-amz-checksum-sha256", Base.encode64(sha_empty)}]))

    assert %{status: :committed, bytes: 0} =
             checked(OS.put(c, "k", {:stream, [], 0}, content_sha256: sha_empty))

    request!(ref)
  end

  test "R15 #1745: Config.bucket?/1 refuses consecutive dots and IPv4-formatted names" do
    base = [
      store_id: "s",
      endpoint: "http://127.0.0.1:9",
      region: "us-east-1",
      credentials: fn -> :x end
    ]

    for bad <- [
          "a..b",
          "a...b",
          "my..bucket",
          "1..2",
          "192.168.1.1",
          "127.0.0.1",
          "0.0.0.0",
          "255.255.255.255",
          "010.000.000.001",
          "999.999.999.999"
        ] do
      assert {:error, {:invalid_config, :bucket}} = OS.new(Keyword.put(base, :bucket, bad)),
             "expected invalid_config for bucket #{inspect(bad)}"
    end

    for good <- ["my.bucket.name", "my.bucket.1", "192.168.1.a", "a.168.1.1", "1.2.3.4.5"] do
      assert {:ok, %{bucket: ^good}} = OS.new(Keyword.put(base, :bucket, good)),
             "expected valid config for bucket #{inspect(good)}"
    end
  end
end

defmodule Elzoo.ObjectStoreListXmlAtomTest do
  # Isolated async: false case so concurrent tests cannot allocate unrelated BEAM atoms
  # while measuring :erlang.system_info(:atom_count).
  use ExUnit.Case, async: false

  alias Elzoo.ObjectStore, as: OS
  alias Elzoo.ObjectStore.ListXml
  alias Elzoo.ObjectStoreTestHelper, as: H

  test "R15 #1745: list/3 creates zero BEAM atoms on synthetic XML with unique tags and attributes" do
    warm_xml =
      "<?xml version='1.0' encoding='UTF-8'?><ListBucketResult><IsTruncated>false</IsTruncated>" <>
        "<Contents><Key>p/warm</Key></Contents></ListBucketResult>"

    {port, _ref} =
      H.stub({:reply, H.response(200, [{"content-type", "application/xml"}], warm_xml)})

    assert %{status: :listed, keys: ["p/warm"]} = OS.list(H.stub_config(port), "p/")
    assert {:ok, %{keys: ["p/warm"]}} = ListXml.parse(warm_xml, 100)

    nonce = System.unique_integer([:positive])

    unique_nodes =
      for i <- 1..500, into: "" do
        "<elzoo_ns_#{nonce}_#{i}:ElzooUniqueTag_#{nonce}_#{i} " <>
          "xmlns:elzoo_ns_#{nonce}_#{i}=\"urn:unique:#{nonce}:#{i}\" " <>
          "elzoo_ns_#{nonce}_#{i}:elzoo_unique_attr_#{nonce}_#{i}=\"v#{i}\">x" <>
          "</elzoo_ns_#{nonce}_#{i}:ElzooUniqueTag_#{nonce}_#{i}>"
      end

    synthetic_xml =
      "<?xml version='1.0' encoding='UTF-8'?><ListBucketResult>" <>
        unique_nodes <>
        "<IsTruncated>false</IsTruncated>" <>
        "<Contents><Key>p/ok</Key></Contents></ListBucketResult>"

    {port2, _ref2} =
      H.stub({:reply, H.response(200, [{"content-type", "application/xml"}], synthetic_xml)})

    config = H.stub_config(port2)

    atoms_before = :erlang.system_info(:atom_count)

    assert %{status: :listed, keys: ["p/ok"], truncated: false, continuation: nil} =
             OS.list(config, "p/")

    assert {:ok, %{keys: ["p/ok"], is_truncated: "false"}} = ListXml.parse(synthetic_xml, 100)
    atoms_after = :erlang.system_info(:atom_count)

    assert atoms_after == atoms_before
  end
end
