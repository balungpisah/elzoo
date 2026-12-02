# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/object_store_test_helper.exs", __DIR__)

defmodule Elzoo.ObjectStoreGcsTest do
  # ELZ-497: the `:gcs` dialect (Google Cloud Storage's XML API with an HMAC key) against a
  # loopback stub that answers like the provider observations of the task, and the `:s3` rows
  # that must stay as on main. Every case that reaches the stub reads the request it received.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Elzoo.ObjectStore, as: OS
  alias Elzoo.ObjectStoreTestHelper, as: H

  @ak "STUBKEYID"
  @sk "stub-secret-value"

  defp gcs(mode, overrides \\ []) do
    {port, ref} = H.stub(mode)
    {H.stub_config(port, Keyword.merge([dialect: :gcs, region: "auto"], overrides)), ref}
  end

  defp s3(mode) do
    {port, ref} = H.stub(mode)
    {H.stub_config(port), ref}
  end

  defp reply(status, headers, body \\ ""), do: {:reply, H.response(status, headers, body)}

  defp error(code), do: "<?xml version='1.0' encoding='UTF-8'?><Error><Code>#{code}</Code></Error>"

  defp request!(ref) do
    assert_receive {:stub_request, ^ref, head}, 2_000
    H.request_headers(head)
  end

  defp values(headers, name), do: for({^name, v} <- headers, do: v)

  defp md5(data), do: Base.encode64(:crypto.hash(:md5, data))
  defp hex(raw), do: Base.encode16(raw, case: :lower)

  # The delivery mapping of every row is the one of the existing table (S14), and no result
  # map carries the dialect.
  defp no_dialect(r) do
    refute Map.has_key?(r, :dialect)
    refute Enum.any?(Map.values(r), &(&1 in [:s3, :gcs]))
    r
  end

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

  defp expected_delivery(%{status: :refused, reason: :credentials_unavailable}),
    do: {"rejected", "not_dispatched"}

  defp expected_delivery(%{status: :refused, origin: :local}), do: {"rejected", "not_dispatched"}
  defp expected_delivery(%{status: :refused}), do: {"failed", "dispatched"}
  defp expected_delivery(%{status: :unknown, reason: :deadline}), do: {"timed_out", "unknown"}

  defp expected_delivery(%{status: :unknown, reason: r}) when r in [:transport, :adapter_error],
    do: {"unknown", "unknown"}

  defp expected_delivery(%{status: :unknown}), do: {"unknown", "dispatched"}

  # A GCS put response (observation 1): no SHA-256 echo, a CRC32C header and x-goog-hash.
  defp put_ok(goog_hash) do
    reply(
      200,
      [{"etag", "\"e1\""}, {"x-amz-checksum-crc32c", "AAAAAA=="}] ++
        Enum.map(goog_hash, &{"x-goog-hash", &1})
    )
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
    assert {:ok, %{dialect: :s3}} = OS.new(Keyword.put(base, :dialect, :s3))
    assert {:ok, %{dialect: :gcs} = gcs} = OS.new(Keyword.put(base, :dialect, :gcs))

    for v <- ["gcs", :azure, nil, "s3", 1] do
      assert {:error, {:invalid_config, :dialect}} = OS.new(Keyword.put(base, :dialect, v))
      assert {:error, {:invalid_config, :dialect}} = OS.new(Map.new(Keyword.put(base, :dialect, v)))
    end

    assert inspect(gcs) == inspect(s3)
    refute inspect(gcs) =~ "gcs"
  end

  test "G2 a :gcs put is committed when x-goog-hash carries the sent MD5 (two values or one list)" do
    data = "gcs body"
    sha = H.sha(data)

    for goog <- [
          ["crc32c=n03x6A==", "md5=#{md5(data)}"],
          ["crc32c=n03x6A==, md5=#{md5(data)}"],
          ["md5=#{md5(data)},crc32c=n03x6A=="]
        ] do
      {c, ref} = gcs(put_ok(goog))

      assert %{status: :committed, etag: "e1", bytes: 8, sha256: sha_hex, key: "k"} =
               checked(OS.put(c, "k", data))

      assert sha_hex == hex(sha)

      {line, headers} = request!(ref)
      assert line =~ ~r{\APUT /stub-bucket/k HTTP/1.1\z}
      assert values(headers, "content-md5") == [md5(data)]
      assert values(headers, "x-amz-meta-elzoo-sha256") == [Base.encode64(sha)]
      assert values(headers, "x-amz-checksum-sha256") == []
      assert values(headers, "if-none-match") == []
    end
  end

  test "G3 a :gcs put 200 without the sent MD5 in x-goog-hash is unknown{unverified}" do
    data = "gcs body"
    sha = H.sha(data)

    for headers <- [
          [],
          [{"x-goog-hash", "crc32c=n03x6A=="}],
          [{"x-goog-hash", "crc32c=n03x6A=="}, {"x-goog-hash", "md5=#{md5("other")}"}],
          [{"x-goog-hash", "crc32c=n03x6A==, md5=#{md5("other")}"}],
          [{"x-goog-hash", "crc32c=md5=#{md5(data)}"}],
          [{"x-goog-hash", "md5=#{md5(data)}x"}],
          # An S3-style echo of the sent SHA-256 is not the :gcs verification.
          [{"x-amz-checksum-sha256", Base.encode64(sha)}]
        ] do
      {c, ref} = gcs(reply(200, [{"etag", "\"e1\""} | headers]))
      assert %{status: :unknown, reason: :unverified} = checked(OS.put(c, "k", data))
      {_, sent} = request!(ref)
      assert values(sent, "content-md5") == [md5(data)]
    end
  end

  test "G4 a :gcs put answered 400 BadDigest is refused{checksum_mismatch} from the provider" do
    {c, ref} = gcs(reply(400, [{"content-type", "application/xml"}], error("BadDigest")))

    assert %{status: :refused, reason: :checksum_mismatch, origin: :provider} =
             checked(OS.put(c, "k", "v"))

    {line, headers} = request!(ref)
    assert line =~ ~r{\APUT }
    assert values(headers, "content-md5") == [md5("v")]
  end

  test "G5 :gcs refuses a streamed put, if_absent: true and a presigned PUT before any connection" do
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

    results = [
      OS.put(c, "k", {:stream, ["ab", "c"], 3}, content_sha256: H.sha("abc")),
      OS.put(c, "k", "v", if_absent: true),
      OS.presign(c, "k", method: :put)
    ]

    for r <- results do
      assert %{status: :refused, reason: :invalid_request, origin: :local} = checked(r)
    end

    # The existing local checks still come first.
    assert %{reason: :invalid_key} = OS.put(c, "a//b", "v", if_absent: true)
    assert %{reason: :too_large} = OS.put(c, "k", {:stream, ["x"], 17}, content_sha256: H.sha("x"))
    assert %{reason: :invalid_request} = OS.put(c, "k", {:stream, ["x"], 1})

    assert %{reason: :checksum_mismatch} =
             OS.put(c, "k", "v", content_sha256: H.sha("w"), if_absent: true)

    assert %{reason: :invalid_request} = OS.presign(c, "k", method: :put, expires_s: 0)

    refute_received :need_resolved
    refute_received {:stub_connection, ^ref}

    # The same stream is sent under :s3, and a presigned GET stays available under :gcs.
    sha = H.sha("abc")
    {s3c, s3ref} = s3(reply(200, [{"x-amz-checksum-sha256", Base.encode64(sha)}]))

    assert %{status: :committed} =
             OS.put(s3c, "k", {:stream, ["ab", "c"], 3}, content_sha256: sha)

    assert_received {:stub_connection, ^s3ref}
    {line, headers} = request!(s3ref)
    assert line =~ ~r{\APUT /stub-bucket/k HTTP/1.1\z}
    assert values(headers, "x-amz-checksum-sha256") == [Base.encode64(sha)]
    assert values(headers, "content-md5") == []
    assert {:ok, %{method: :get}} = OS.presign(c, "k", method: :get)
    assert_received :need_resolved
  end

  test "G6 a :gcs get compares the body with the metadata SHA-256, never the S3 checksum header" do
    data = "stored body"
    meta = Base.encode64(H.sha(data))

    {c, ref} = gcs(reply(200, [{"x-amz-meta-elzoo-sha256", meta}], data))
    assert %{status: :found, body: ^data, metadata: %{sha256: s}} = checked(OS.get(c, "k"))
    assert s == hex(H.sha(data))
    {line, _} = request!(ref)
    assert line =~ ~r{\AGET /stub-bucket/k HTTP/1.1\z}

    for value <- [Base.encode64(H.sha("other")), "malformed", Base.encode64("short")] do
      {c, ref} = gcs(reply(200, [{"x-amz-meta-elzoo-sha256", value}], data))
      assert %{status: :unknown, reason: :integrity} = checked(OS.get(c, "k"))
      request!(ref)
    end

    {c, ref} =
      gcs(reply(200, [{"x-amz-checksum-sha256", Base.encode64(H.sha("other"))}], data))

    assert %{status: :found, body: ^data, metadata: %{sha256: nil}} = checked(OS.get(c, "k"))
    request!(ref)
  end

  test "G7 a :gcs head returns the metadata SHA-256 even beside another valid S3 checksum header" do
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
    {line, _} = request!(ref)
    assert line =~ ~r{\AHEAD /stub-bucket/k HTTP/1.1\z}
  end

  test "G8 a :gcs head 404 without a code, then a bucket HEAD 200, is absent" do
    {c, ref} = gcs({:sequence, [H.response(404, []), H.response(200, [])]})
    assert %{status: :absent, key: "k"} = checked(OS.head(c, "k"))
    {object, _} = request!(ref)
    {bucket, _} = request!(ref)
    assert object =~ ~r{\AHEAD /stub-bucket/k HTTP/1.1\z}
    assert bucket =~ ~r{\AHEAD /stub-bucket/? HTTP/1.1\z}
    assert_received {:stub_connection, ^ref}
    assert_received {:stub_connection, ^ref}
    refute_received {:stub_connection, ^ref}
  end

  test "G9 a :gcs delete 404 NoSuchKey is committed; 404 NoSuchBucket stays refused{no_such_bucket}" do
    {c, ref} = gcs(reply(404, [{"content-type", "application/xml"}], error("NoSuchKey")))

    assert %{status: :committed, etag: nil, bytes: 0, sha256: nil, key: "k"} =
             checked(OS.delete(c, "k"))

    {line, _} = request!(ref)
    assert line =~ ~r{\ADELETE /stub-bucket/k HTTP/1.1\z}

    {c, ref} = gcs(reply(404, [{"content-type", "application/xml"}], error("NoSuchBucket")))

    assert %{status: :refused, reason: :no_such_bucket, origin: :provider} =
             checked(OS.delete(c, "k"))

    request!(ref)

    {c, ref} = gcs(reply(204, []))
    assert %{status: :committed, bytes: 0} = checked(OS.delete(c, "k"))
    request!(ref)

    # The reviewer's table of DELETE 404 bodies. Committed only for one whole, well-formed
    # document whose root is `Error` with exactly one direct `Code` child whose text content is
    # NoSuchKey; every other 404 takes the :s3 rows (body_code/1 and classify_error/4 unchanged).
    decl = "<?xml version='1.0' encoding='UTF-8'?>"
    big = String.duplicate(" ", 70 * 1024)

    committed = [
      bom: "\uFEFF" <> decl <> "<Error><Code>NoSuchKey</Code></Error>",
      attribute: decl <> "<Error id='1'><Code>NoSuchKey</Code></Error>",
      default_namespace: decl <> "<Error xmlns='urn:example'><Code>NoSuchKey</Code></Error>",
      prefix: decl <> "<s:Error xmlns:s='urn:example'><s:Code>NoSuchKey</s:Code></s:Error>",
      crlf: decl <> "\r\n<Error>\r\n  <Code>NoSuchKey</Code>\r\n</Error>\r\n",
      comment_before_root: decl <> "<!-- c --><Error><Code>NoSuchKey</Code></Error>",
      comment_before_code: decl <> "<Error><!-- c --><Code>NoSuchKey</Code></Error>",
      comment_after_code: decl <> "<Error><Code>NoSuchKey</Code><!-- c --></Error>",
      cdata: decl <> "<Error><Code><![CDATA[NoSuchKey]]></Code></Error>",
      char_reference: decl <> "<Error><Code>&#78;oSuchKey</Code></Error>",
      comment_inside_code: decl <> "<Error><Code>NoSuch<!-- c -->Key</Code></Error>",
      code_after_message: decl <> "<Error><Message>m</Message><Code>NoSuchKey</Code></Error>",
      bucket_named_in_comment:
        decl <> "<Error><!-- <Code>NoSuchBucket</Code> --><Code>NoSuchKey</Code></Error>"
    ]

    for {name, body} <- committed do
      {c, ref} = gcs(reply(404, [{"content-type", "application/xml"}], body))
      r = checked(OS.delete(c, "k"))

      assert match?(%{status: :committed, etag: nil, bytes: 0, sha256: nil}, r),
             "#{name}: #{inspect(r)}"

      request!(ref)
    end

    # {body, the row it takes}. Most fall to unknown{unexpected}: either body_code/1 finds no
    # code, or it finds a NoSuchKey text, which classify_error/4 answers unexpected for a delete.
    unexpected = %{status: :unknown, reason: :unexpected}

    not_committed = [
      truncated_after_code: {decl <> "<Error><Code>NoSuchKey</Code>", unexpected},
      second_root:
        {decl <> "<Error><Code>NoSuchKey</Code></Error><Error><Code>NoSuchBucket</Code></Error>",
         unexpected},
      trailing_text: {decl <> "<Error><Code>NoSuchKey</Code></Error>junk", unexpected},
      # The parser returns anything after the root end tag, a comment included, as leftover
      # content; only whitespace may follow the root.
      comment_after_root: {decl <> "<Error><Code>NoSuchKey</Code></Error><!-- c -->\n", unexpected},
      two_codes:
        {decl <> "<Error><Code>NoSuchKey</Code><Code>NoSuchKey</Code></Error>", unexpected},
      two_different_codes:
        {decl <> "<Error><Code>NoSuchKey</Code><Code>NoSuchBucket</Code></Error>", unexpected},
      nested_only_code:
        {decl <> "<Error><Details><Code>NoSuchKey</Code></Details></Error>", unexpected},
      element_inside_code: {decl <> "<Error><Code><b>NoSuchKey</b></Code></Error>", unexpected},
      other_text: {decl <> "<Error><Code> NoSuchKey </Code></Error>", unexpected},
      other_root: {"<Other><Code>NoSuchKey</Code></Other>", unexpected},
      entity:
        {"<!DOCTYPE Error [<!ENTITY k 'NoSuchKey'>]><Error><Code>&k;</Code></Error>", unexpected},
      empty: {"", unexpected},
      over_cap:
        {decl <> "<Error><Code>NoSuchKey</Code><Message>" <> big <> "</Message></Error>",
         unexpected},
      key_in_comment_bucket_code:
        {decl <> "<Error><!-- <Code>NoSuchKey</Code> --><Code>NoSuchBucket</Code></Error>",
         unexpected},
      key_in_comment_before_root:
        {decl <> "<!-- <Code>NoSuchKey</Code> --><Error><Code>NoSuchBucket</Code></Error>",
         unexpected},
      no_such_bucket:
        {error("NoSuchBucket"), %{status: :refused, reason: :no_such_bucket, origin: :provider}}
    ]

    for {name, {body, row}} <- not_committed do
      {c, ref} = gcs(reply(404, [{"content-type", "application/xml"}], body))
      r = checked(OS.delete(c, "k"))
      assert Map.take(r, Map.keys(row)) == row, "#{name}: #{inspect(r)}"
      request!(ref)
    end
  end

  test "G16 a :gcs delete 404 over the body cap gives the same row in one chunk or 4 KiB chunks" do
    # NoSuchKey comes first; the document is larger than the 64 KiB error-body cap.
    body =
      "<?xml version='1.0' encoding='UTF-8'?><Error><Code>NoSuchKey</Code><Message>" <>
        String.duplicate("x", 200 * 1024) <> "</Message></Error>"

    response = H.response(404, [{"content-type", "application/xml"}], body)

    results =
      for mode <- [{:reply, response}, {:reply_chunks, response, 4096}] do
        {c, ref} = gcs(mode)
        r = checked(OS.delete(c, "k"))
        request!(ref)
        Map.take(r, [:status, :reason])
      end

    assert results == [
             %{status: :unknown, reason: :unexpected},
             %{status: :unknown, reason: :unexpected}
           ]

    # Under the cap, the same document is committed whether it comes in one chunk or many.
    small = "<?xml version='1.0' encoding='UTF-8'?><Error><Code>NoSuchKey</Code></Error>"
    response = H.response(404, [{"content-type", "application/xml"}], small)

    for mode <- [{:reply, response}, {:reply_chunks, response, 7}] do
      {c, ref} = gcs(mode)
      assert %{status: :committed} = checked(OS.delete(c, "k"))
      request!(ref)
    end
  end

  test "G10 :gcs reconcile_put: match, mismatch and absent through the metadata SHA-256" do
    sha = H.sha("intended")

    {c, ref} = gcs(reply(200, [{"x-amz-meta-elzoo-sha256", Base.encode64(sha)}]))

    assert %{status: :reconciled, observation: :match, head: h} =
             no_dialect(OS.reconcile_put(c, "k", sha))

    checked(h)
    {line, _} = request!(ref)
    assert line =~ ~r{\AHEAD /stub-bucket/k }

    {c, ref} =
      gcs(
        reply(200, [
          {"x-amz-meta-elzoo-sha256", Base.encode64(H.sha("other"))},
          {"x-amz-checksum-sha256", Base.encode64(sha)}
        ])
      )

    assert %{status: :reconciled, observation: :mismatch, head: h} =
             no_dialect(OS.reconcile_put(c, "k", sha))

    checked(h)
    request!(ref)

    {c, ref} = gcs({:sequence, [H.response(404, []), H.response(200, [])]})

    assert %{status: :reconciled, observation: :absent, head: h} =
             no_dialect(OS.reconcile_put(c, "k", sha))

    assert %{status: :absent} = checked(h)
    request!(ref)
    request!(ref)
  end

  test "G11 :gcs list uses the existing ListObjectsV2 path" do
    body =
      "<?xml version='1.0' encoding='UTF-8'?><ListBucketResult><Name>stub-bucket</Name>" <>
        "<Prefix>p/</Prefix><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated>" <>
        "<Contents><Key>p/a</Key></Contents><NextContinuationToken>tok</NextContinuationToken>" <>
        "</ListBucketResult>"

    {c, ref} = gcs(reply(200, [{"content-type", "application/xml"}], body))

    assert %{status: :listed, keys: ["p/a"], truncated: true, continuation: "tok"} =
             checked(OS.list(c, "p/", page_size: 1))

    {line, _} = request!(ref)
    assert line =~ "list-type=2"
    assert line =~ "prefix=p%2F"
    assert line =~ "max-keys=1"
  end

  test "G12 :s3 unchanged: checksum header only, delete 404 NoSuchKey unexpected, S3 checksum read" do
    sha = H.sha("v")
    {c, ref} = s3(reply(200, [{"x-amz-checksum-sha256", Base.encode64(sha)}]))
    assert %{status: :committed} = checked(OS.put(c, "k", "v"))
    {_, headers} = request!(ref)
    assert values(headers, "x-amz-checksum-sha256") == [Base.encode64(sha)]
    assert values(headers, "content-md5") == []
    assert values(headers, "x-amz-meta-elzoo-sha256") == []

    # A :gcs-style response does not commit an :s3 put.
    {c, ref} = s3(put_ok(["md5=#{md5("v")}"]))
    assert %{status: :unknown, reason: :unverified} = checked(OS.put(c, "k", "v"))
    request!(ref)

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

    {port, ref} = H.stub(:silent)
    assert {:ok, %{method: :put}} = OS.presign(H.stub_config(port), "k", method: :put)
    refute_received {:stub_connection, ^ref}
  end

  test "G13 the :gcs rows carry neither the secret nor the access-key ID" do
    data = "secret-free body"
    sha = H.sha(data)
    other = Base.encode64(H.sha("other"))
    absent_then_bucket = {:sequence, [H.response(404, []), H.response(200, [])]}

    list_body =
      "<?xml version='1.0' encoding='UTF-8'?><ListBucketResult><Name>stub-bucket</Name>" <>
        "<IsTruncated>false</IsTruncated><Contents><Key>p/a</Key></Contents></ListBucketResult>"

    # {stub mode, call, expected row, requests the stub must receive}
    rows = [
      {put_ok(["crc32c=n03x6A==", "md5=#{md5(data)}"]), &OS.put(&1, "k", data),
       &match?(%{status: :committed}, &1), 1},
      {reply(200, []), &OS.put(&1, "k", data),
       &match?(%{status: :unknown, reason: :unverified}, &1), 1},
      {reply(400, [], error("BadDigest")), &OS.put(&1, "k", data),
       &match?(%{status: :refused, reason: :checksum_mismatch, origin: :provider}, &1), 1},
      {reply(200, [{"x-amz-meta-elzoo-sha256", Base.encode64(sha)}], data), &OS.get(&1, "k"),
       &match?(%{status: :found, metadata: %{sha256: s}} when is_binary(s), &1), 1},
      {reply(200, [], data), &OS.get(&1, "k"),
       &match?(%{status: :found, metadata: %{sha256: nil}}, &1), 1},
      {reply(200, [{"x-amz-meta-elzoo-sha256", other}], data), &OS.get(&1, "k"),
       &match?(%{status: :unknown, reason: :integrity}, &1), 1},
      {reply(200, [{"x-amz-meta-elzoo-sha256", "malformed"}], data), &OS.get(&1, "k"),
       &match?(%{status: :unknown, reason: :integrity}, &1), 1},
      {reply(200, [{"x-amz-meta-elzoo-sha256", Base.encode64(sha)}]), &OS.head(&1, "k"),
       &match?(%{status: :found}, &1), 1},
      {absent_then_bucket, &OS.head(&1, "k"), &match?(%{status: :absent}, &1), 2},
      {reply(200, [{"content-type", "application/xml"}], list_body), &OS.list(&1, "p/"),
       &match?(%{status: :listed, keys: ["p/a"]}, &1), 1},
      {reply(404, [], error("NoSuchKey")), &OS.delete(&1, "k"), &match?(%{status: :committed}, &1),
       1},
      {reply(204, []), &OS.delete(&1, "k"), &match?(%{status: :committed, bytes: 0}, &1), 1},
      {reply(404, [], "<?xml version='1.0'?><Error><Code>NoSuchKey</Code>"), &OS.delete(&1, "k"),
       &match?(%{status: :unknown, reason: :unexpected}, &1), 1},
      {reply(404, [], error("NoSuchBucket")), &OS.delete(&1, "k"),
       &match?(%{status: :refused, reason: :no_such_bucket}, &1), 1},
      {reply(200, [{"x-amz-meta-elzoo-sha256", Base.encode64(sha)}]),
       &OS.reconcile_put(&1, "k", sha), &match?(%{status: :reconciled, observation: :match}, &1),
       1},
      {reply(200, [{"x-amz-meta-elzoo-sha256", other}]), &OS.reconcile_put(&1, "k", sha),
       &match?(%{status: :reconciled, observation: :mismatch}, &1), 1},
      {absent_then_bucket, &OS.reconcile_put(&1, "k", sha),
       &match?(%{status: :reconciled, observation: :absent}, &1), 2},
      {:silent, &OS.put(&1, "k", {:stream, [data], byte_size(data)}, content_sha256: sha),
       &match?(%{status: :refused, reason: :invalid_request, origin: :local}, &1), 0},
      {:silent, &OS.put(&1, "k", data, if_absent: true),
       &match?(%{status: :refused, reason: :invalid_request, origin: :local}, &1), 0},
      {:silent, &OS.presign(&1, "k", method: :put),
       &match?(%{status: :refused, reason: :invalid_request, origin: :local}, &1), 0}
    ]

    {results, log} =
      with_log([level: :debug], fn ->
        for {mode, call, expected?, requests} <- rows do
          {c, ref} = gcs(mode)
          assert H.free_of?(c, [@sk, @ak])
          r = call.(c)
          assert expected?.(r), inspect(Map.take(r, [:operation, :status, :reason, :observation]))
          for _ <- List.duplicate(nil, requests), do: request!(ref)
          if requests == 0, do: refute_received({:stub_connection, ^ref})
          r
        end
      end)

    assert length(results) == length(rows)

    for r <- results do
      assert H.free_of?(r, [@sk, @ak])

      delivered =
        case r do
          %{status: :reconciled, head: h} -> h
          r -> r
        end

      {:ok, envelope, _} = OS.to_delivery_result(delivered, %{"message_id" => "m-1"})
      assert H.free_of?(envelope, [@sk, @ak])
    end

    refute String.contains?(log, @sk)
    refute String.contains?(log, @ak)

    {c, _} = gcs(:silent)
    {{:ok, pre}, log2} = with_log([level: :debug], fn -> OS.presign(c, "k") end)
    assert String.contains?(pre.url, @ak)
    refute String.contains?(pre.url, @sk)
    assert H.free_of?(inspect(pre), [@sk, @ak, pre.url])
    refute String.contains?(log2, pre.url)
    refute String.contains?(log2, @sk)
    refute String.contains?(log2, @ak)
    assert H.free_of?(c, [@sk, @ak])
  end

  test "G14 a Config struct of the revision before ELZ-497 (no dialect field) keeps the :s3 rows" do
    # The struct value an earlier revision's new/1 returned: the same struct without the field.
    added_by_elz497 =
      Enum.filter(
        Map.keys(%Elzoo.ObjectStore.Config{
          store_id: nil,
          endpoint: nil,
          bucket: nil,
          region: nil,
          credentials: nil
        }),
        &(&1 == :dialect)
      )

    assert added_by_elz497 == [:dialect]
    old = fn port -> Map.drop(H.stub_config(port), added_by_elz497) end
    sha = H.sha("v")

    {port, ref} =
      H.stub(reply(200, [{"x-amz-checksum-sha256", Base.encode64(sha)}, {"etag", "\"e\""}]))

    c = old.(port)
    refute Map.has_key?(c, :dialect)
    assert %{status: :committed, etag: "e", bytes: 1} = checked(OS.put(c, "k", "v"))
    {_, headers} = request!(ref)
    assert values(headers, "x-amz-checksum-sha256") == [Base.encode64(sha)]
    assert values(headers, "content-md5") == []
    assert values(headers, "x-amz-meta-elzoo-sha256") == []

    {port, ref} =
      H.stub(
        reply(
          200,
          [
            {"x-amz-checksum-sha256", Base.encode64(sha)},
            {"x-amz-meta-elzoo-sha256", Base.encode64(H.sha("meta"))}
          ],
          "v"
        )
      )

    assert %{status: :found, body: "v", metadata: %{sha256: s}} = checked(OS.get(old.(port), "k"))
    assert s == hex(sha)
    request!(ref)

    {port, ref} =
      H.stub(
        reply(200, [
          {"x-amz-checksum-sha256", Base.encode64(sha)},
          {"x-amz-meta-elzoo-sha256", Base.encode64(H.sha("meta"))}
        ])
      )

    assert %{status: :found, metadata: %{sha256: s}} = checked(OS.head(old.(port), "k"))
    assert s == hex(sha)
    request!(ref)

    {port, ref} = H.stub(reply(204, []))
    assert %{status: :committed, bytes: 0} = checked(OS.delete(old.(port), "k"))
    request!(ref)

    {port, ref} = H.stub(reply(404, [{"content-type", "application/xml"}], error("NoSuchKey")))
    assert %{status: :unknown, reason: :unexpected} = checked(OS.delete(old.(port), "k"))
    request!(ref)

    {port, ref} = H.stub(:silent)
    c = old.(port)

    assert %{status: :refused, reason: :invalid_request} =
             OS.put(c, "k", {:stream, ["v"], 1})

    assert {:ok, %{method: :put}} = OS.presign(c, "k", method: :put)
    refute_received {:stub_connection, ^ref}
  end

  test "G15 stub harness: the request head arrives while a :silent call waits; an exhausted sequence closes" do
    # A :silent stub never replies: the head is received while the client call still waits.
    {port, ref} = H.stub(:silent)
    c = H.stub_config(port, dialect: :gcs, region: "auto")
    task = Task.async(fn -> OS.get(c, "k", deadline_ms: 3_000) end)
    assert_receive {:stub_request, ^ref, head}, 2_000
    assert {"GET /stub-bucket/k HTTP/1.1", _} = H.request_headers(head)
    assert Task.yield(task, 0) == nil
    assert %{status: :unknown, reason: :deadline} = Task.await(task, 5_000)

    # A connection after the last reply of a sequence is reported and closed unanswered.
    {c, ref} = gcs({:sequence, [H.response(200, [], "one")]})
    assert %{status: :found, body: "one"} = OS.get(c, "k")
    request!(ref)
    assert %{status: :unknown, reason: :transport} = OS.get(c, "k", deadline_ms: 3_000)
    request!(ref)
  end
end
