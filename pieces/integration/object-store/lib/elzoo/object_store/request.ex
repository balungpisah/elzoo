# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.ObjectStore.Request do
  @moduledoc false
  # The request process. It resolves the credential Need, builds the Req request (req_s3
  # attached, every credential, endpoint and region passed explicitly), performs one
  # operation and sends back one sanitized result map. Every exception, exit and throw is
  # caught here and turned into a reason atom, so no Req structure (which holds the resolved
  # credential) and no exception term leaves this process. runtime/bounded-call stops it at the
  # deadline or on caller death (no link to the caller).

  alias Elzoo.Http.BoundedBody
  alias Elzoo.ObjectStore.{Config, Result}

  @tag :elzoo_object_store_body
  @error_body_cap 65_536

  def run(%Config{} = config, op, base, remaining_ms) do
    case Config.resolve_credentials(config) do
      {:ok, ak, sk} ->
        req = build(config, ak, sk, remaining_ms)

        try do
          perform(req, config, op, base)
        rescue
          e in Req.TransportError -> Result.unknown(base, transport_reason(e))
          _ -> Result.unknown(base, :adapter_error)
        catch
          :throw, {@tag, _} -> Result.unknown(base, :transport)
          _, _ -> Result.unknown(base, :adapter_error)
        end

      :error ->
        Result.refused(base, :credentials_unavailable, :local)
    end
  catch
    _, _ -> Result.unknown(base, :adapter_error)
  end

  defp transport_reason(%Req.TransportError{reason: :timeout}), do: :deadline
  defp transport_reason(_), do: :transport

  @connect_timeout_ms 10_000

  defp build(config, ak, sk, remaining_ms) do
    base = [
      retry: false,
      redirect: false,
      compressed: false,
      decode_body: false,
      receive_timeout: remaining_ms,
      aws_sigv4: [access_key_id: ak, secret_access_key: sk, region: config.region, service: :s3]
    ]

    # Req forbids `connect_options` alongside a named `finch:` pool, and Req caches
    # dynamic Finch pools keyed by `connect_options`, so varying `remaining_ms` per call
    # would leak one supervised Finch pool per distinct millisecond.
    options =
      if config.finch do
        base ++ [finch: [name: config.finch]]
      else
        base ++ [connect_options: [timeout: @connect_timeout_ms]]
      end

    options
    |> Req.new()
    |> ReqS3.attach(aws_endpoint_url_s3: config.endpoint)
  end

  @doc false
  def object_url(config, key), do: "s3://#{config.bucket}/#{encode_key(key)}"

  @doc false
  def encode_key(key), do: URI.encode(key, &(URI.char_unreserved?(&1) or &1 == ?/))

  # ---- operations

  defp perform(req, config, {:put, key, body, opts}, base) do
    {body, length} =
      case body do
        {:binary, bin} -> {bin, byte_size(bin)}
        {:stream, enum, length} -> {guarded(enum, length), length}
      end

    {checksum_headers, verified?} = put_checksum(config.dialect, body, opts.sha256)

    headers =
      [{"content-type", opts.content_type}, {"content-length", Integer.to_string(length)}] ++
        checksum_headers ++ if(opts.if_absent, do: [{"if-none-match", "*"}], else: [])

    resp =
      Req.request!(req,
        method: :put,
        url: object_url(config, key),
        headers: headers,
        body: body,
        into: capped(@error_body_cap)
      )

    case resp.status do
      200 ->
        if verified?.(resp) do
          Map.merge(base, %{
            status: :committed,
            etag: etag(resp),
            bytes: length,
            sha256: Base.encode16(opts.sha256, case: :lower)
          })
        else
          Result.unknown(base, :unverified)
        end

      status ->
        Result.classify_error(base, status, body_code(resp), :put)
    end
  end

  defp perform(req, config, {:get, key, max}, base) do
    resp =
      Req.request!(req,
        method: :get,
        url: object_url(config, key),
        headers: [{"x-amz-checksum-mode", "ENABLED"}],
        into: capped(max)
      )

    case resp.status do
      200 ->
        if BoundedBody.oversize?(resp) do
          Result.refused(base, :too_large, :adapter)
        else
          body = collected(resp)
          meta = metadata(config, resp, byte_size(body))

          cond do
            meta.sha256 == :malformed ->
              Result.unknown(base, :integrity)

            meta.sha256 == nil or meta.sha256 == hex(:crypto.hash(:sha256, body)) ->
              Map.merge(base, %{status: :found, metadata: meta, body: body})

            true ->
              Result.unknown(base, :integrity)
          end
        end

      status ->
        Result.classify_error(base, status, body_code(resp), :get)
    end
  end

  defp perform(req, config, {:head, key}, base) do
    resp =
      Req.request!(req,
        method: :head,
        url: object_url(config, key),
        headers: [{"x-amz-checksum-mode", "ENABLED"}]
      )

    case {resp.status, header(resp, "x-minio-error-code")} do
      {200, _} ->
        case metadata(config, resp, nil) do
          %{sha256: :malformed} -> Result.unknown(base, :integrity)
          meta -> Map.merge(base, %{status: :found, metadata: meta})
        end

      {404, nil} ->
        # The provider omitted the error code: one documented bucket HEAD decides between a
        # missing key and a missing bucket before `absent` is answered.
        bucket = Req.request!(req, method: :head, url: "s3://#{config.bucket}")

        case bucket.status do
          200 -> Map.put(base, :status, :absent)
          404 -> Result.refused(base, :no_such_bucket, :provider)
          status -> Result.classify_error(base, status, nil, :head)
        end

      {status, code} ->
        Result.classify_error(base, status, code, :head)
    end
  end

  defp perform(req, config, {:list, prefix, page_size, continuation}, base) do
    params =
      [{"list-type", "2"}, {"prefix", prefix}, {"max-keys", Integer.to_string(page_size)}] ++
        if(continuation, do: [{"continuation-token", continuation}], else: [])

    resp =
      Req.request!(req,
        method: :get,
        url: "s3://#{config.bucket}",
        params: params,
        into: capped(list_body_cap(page_size))
      )

    # The body is decoded only after the cap check: an oversize page is never decoded. An
    # oversize error body keeps its prefix for body_code/1, as on the other operations.
    cond do
      resp.status == 200 and BoundedBody.oversize?(resp) ->
        Result.unknown(base, :unexpected)

      resp.status == 200 ->
        listed(list_xml(resp), page_size, base)

      BoundedBody.oversize?(resp) ->
        Result.classify_error(base, resp.status, body_code(resp), :list)

      true ->
        Result.classify_error(base, resp.status, body_code(%{resp | body: list_xml(resp)}), :list)
    end
  end

  defp perform(req, config, {:delete, key}, base) do
    resp =
      Req.request!(req,
        method: :delete,
        url: object_url(config, key),
        into: capped(@error_body_cap)
      )

    cond do
      resp.status == 204 ->
        Map.merge(base, %{status: :committed, etag: nil, bytes: 0, sha256: nil})

      # GCS answers a delete of a missing key 404 NoSuchKey where S3 answers 204. As for S3, the
      # committed row acknowledges the request, not that an object existed. Any other 404, and
      # every :s3 response, takes classify_error/4.
      config.dialect == :gcs and resp.status == 404 and body_code(resp) == "NoSuchKey" ->
        Map.merge(base, %{status: :committed, etag: nil, bytes: 0, sha256: nil})

      true ->
        Result.classify_error(base, resp.status, body_code(resp), :delete)
    end
  end

  # The checksum headers of a put and the check of a 200 response. `:s3` sends the SHA-256 as
  # `x-amz-checksum-sha256` and needs it echoed. `:gcs` sends Content-MD5 (checked by the
  # provider on upload) and the SHA-256 as object metadata, and needs the MD5 in `x-goog-hash`.
  # A `:gcs` stream never reaches this point: put/4 refuses it before any connection.
  defp put_checksum(:s3, _body, sha256) do
    sent = Base.encode64(sha256)
    {[{"x-amz-checksum-sha256", sent}], &(header(&1, "x-amz-checksum-sha256") == sent)}
  end

  defp put_checksum(:gcs, bin, sha256) when is_binary(bin) do
    md5 = Base.encode64(:crypto.hash(:md5, bin))

    {[{"content-md5", md5}, {"x-amz-meta-elzoo-sha256", Base.encode64(sha256)}],
     &goog_md5?(&1, md5)}
  end

  # `x-goog-hash` may come as several header values or as one comma-separated value
  # (`crc32c=…, md5=…`). The Base64 ends in `=` padding, so only the first `md5=` is split off.
  defp goog_md5?(resp, md5) do
    resp
    |> Req.Response.get_header("x-goog-hash")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.any?(fn item ->
      case String.trim(item) do
        "md5=" <> value -> value == md5
        _ -> false
      end
    end)
  end

  defp listed(%{"ListBucketResult" => %{} = r}, page_size, base) do
    contents = List.wrap(Map.get(r, "Contents", []))
    keys = Enum.map(contents, &(is_map(&1) && &1["Key"]))
    truncated = r["IsTruncated"]
    token = r["NextContinuationToken"]

    cond do
      not Enum.all?(keys, &is_binary/1) or length(keys) > page_size ->
        Result.unknown(base, :unexpected)

      truncated == "true" and is_binary(token) and token != "" ->
        Map.merge(base, %{status: :listed, keys: keys, truncated: true, continuation: token})

      truncated == "false" ->
        Map.merge(base, %{status: :listed, keys: keys, truncated: false, continuation: nil})

      true ->
        Result.unknown(base, :unexpected)
    end
  end

  defp listed(_, _, base), do: Result.unknown(base, :unexpected)

  # ---- bodies

  # Pull the caller's enumerable one element at a time. A failure inside it, a non-binary
  # element or more bytes than declared stops the transfer with a tagged throw (classified
  # `unknown{transport}`: the body transfer was interrupted after dispatch).
  defp guarded(enum, length) do
    Stream.resource(
      fn -> {&Enumerable.reduce(enum, &1, fn x, _ -> {:suspend, x} end), 0} end,
      fn
        :done ->
          {:halt, :done}

        {cont, sent} ->
          step =
            try do
              cont.({:cont, nil})
            catch
              _, _ -> throw({@tag, :source_failed})
            end

          case step do
            {:suspended, chunk, next} when is_binary(chunk) ->
              sent = sent + byte_size(chunk)
              if sent > length, do: throw({@tag, :overflow})
              {[chunk], {next, sent}}

            {:suspended, _chunk, _next} ->
              throw({@tag, :not_binary})

            {done, _} when done in [:done, :halted] ->
              {:halt, :done}
          end
      end,
      fn _ -> :ok end
    )
  end

  # At most max body bytes; past that the transfer halts and the prefix received before the
  # overflowing chunk is kept, so body_code/1 can read an error code from a large error body.
  defp capped(max), do: BoundedBody.collector(max, on_overflow: :keep_prefix)

  defp collected(resp), do: BoundedBody.body(resp) || ""

  # A ListObjectsV2 page of page_size entries: each entry is under 8 KiB (a key of at most
  # 1,024 bytes, at most 6 bytes each once XML-escaped, and the fixed fields), plus 64 KiB for
  # the envelope.
  defp list_body_cap(page_size), do: 65_536 + page_size * 8_192

  # The list body decoded as req_s3 decodes a bucket GET: an application/xml body through
  # ReqS3.XML.parse_s3/1; any other body stays a binary.
  defp list_xml(resp) do
    body = collected(resp)

    if match?(["application/xml" <> _], resp.headers["content-type"]),
      do: ReqS3.XML.parse_s3(body),
      else: body
  end

  defp body_code(%{body: %{"Error" => %{"Code" => code}}}) when is_binary(code), do: code

  defp body_code(resp) do
    body =
      case resp.body do
        b when is_binary(b) and b != "" -> b
        _ -> collected(resp)
      end

    case Regex.run(
           ~r/<Code>([A-Za-z0-9.]{1,64})<\/Code>/,
           binary_part(body, 0, min(byte_size(body), @error_body_cap))
         ) do
      [_, code] -> code
      _ -> nil
    end
  end

  # ---- response fields

  defp header(resp, name) do
    case Req.Response.get_header(resp, name) do
      [value | _] -> value
      _ -> nil
    end
  end

  defp etag(resp) do
    case header(resp, "etag") do
      nil -> nil
      v -> String.trim(v, "\"")
    end
  end

  defp metadata(config, resp, size) do
    size =
      size ||
        case Integer.parse(header(resp, "content-length") || "") do
          {n, ""} -> n
          _ -> nil
        end

    # An absent checksum header is nil; a present header that is not a base64 SHA-256 is
    # :malformed and never treated as absent (the caller reports unknown{integrity}). Under
    # `:gcs` the SHA-256 is the client-written metadata, never `x-amz-checksum-sha256`.
    sha256 =
      case header(resp, sha256_header(config.dialect)) do
        nil ->
          nil

        v ->
          case Base.decode64(v) do
            {:ok, raw} when byte_size(raw) == 32 -> hex(raw)
            _ -> :malformed
          end
      end

    %{
      etag: etag(resp),
      size: size,
      content_type: header(resp, "content-type"),
      last_modified: header(resp, "last-modified"),
      sha256: sha256
    }
  end

  defp sha256_header(:s3), do: "x-amz-checksum-sha256"
  defp sha256_header(:gcs), do: "x-amz-meta-elzoo-sha256"

  defp hex(raw), do: Base.encode16(raw, case: :lower)
end
