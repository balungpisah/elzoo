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
  defp checked(%{status: _} = r) do
    refute Map.has_key?(r, :dialect)
    refute Enum.any?(Map.values(r), &(&1 in [:s3, :gcs]))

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
  end

  test "G10 :gcs reconcile_put: match, mismatch and absent through the metadata SHA-256" do
    sha = H.sha("intended")

    {c, ref} = gcs(reply(200, [{"x-amz-meta-elzoo-sha256", Base.encode64(sha)}]))
    assert %{status: :reconciled, observation: :match, head: h} = OS.reconcile_put(c, "k", sha)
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

    assert %{status: :reconciled, observation: :mismatch} = OS.reconcile_put(c, "k", sha)
    request!(ref)

    {c, ref} = gcs({:sequence, [H.response(404, []), H.response(200, [])]})
    assert %{status: :reconciled, observation: :absent, head: h} = OS.reconcile_put(c, "k", sha)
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

    {results, log} =
      with_log([level: :debug], fn ->
        rows = [
          {put_ok(["crc32c=n03x6A==", "md5=#{md5(data)}"]), &OS.put(&1, "k", data)},
          {reply(200, []), &OS.put(&1, "k", data)},
          {reply(400, [], error("BadDigest")), &OS.put(&1, "k", data)},
          {reply(200, [{"x-amz-meta-elzoo-sha256", Base.encode64(sha)}], data), &OS.get(&1, "k")},
          {reply(200, [{"x-amz-meta-elzoo-sha256", "malformed"}], data), &OS.get(&1, "k")},
          {reply(200, [{"x-amz-meta-elzoo-sha256", Base.encode64(sha)}]), &OS.head(&1, "k")},
          {{:sequence, [H.response(404, []), H.response(200, [])]}, &OS.head(&1, "k")},
          {reply(404, [], error("NoSuchKey")), &OS.delete(&1, "k")},
          {reply(404, [], error("NoSuchBucket")), &OS.delete(&1, "k")},
          {reply(200, [{"x-amz-meta-elzoo-sha256", Base.encode64(sha)}]),
           &OS.reconcile_put(&1, "k", sha)},
          {:silent, &OS.put(&1, "k", {:stream, [data], byte_size(data)}, content_sha256: sha)},
          {:silent, &OS.put(&1, "k", data, if_absent: true)},
          {:silent, &OS.presign(&1, "k", method: :put)}
        ]

        for {mode, call} <- rows do
          {c, _} = gcs(mode)
          assert H.free_of?(c, [@sk, @ak])
          call.(c)
        end
      end)

    assert length(results) == 13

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
    assert H.free_of?(inspect(pre), [@sk, @ak, pre.url])
    refute String.contains?(log2, pre.url)
    assert H.free_of?(c, [@sk, @ak])
  end
end
