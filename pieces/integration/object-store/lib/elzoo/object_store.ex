# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.ObjectStore do
  @moduledoc """
  Object-store Adapter (`integration/object-store`, ELZ-053) for the S3 API on `req_s3` 0.2.5 and
  the pinned Req. One `Elzoo.ObjectStore.Config` binds one endpoint and one bucket under a
  backing-store identity. Each call performs one operation and returns one result of the finite
  table in `Elzoo.ObjectStore.Result`; nothing is retried by the Adapter.

  The Config's `dialect` selects the provider's wire behaviour: `:s3` (the default; the pinned
  MinIO) or `:gcs` (Google Cloud Storage's XML API with an HMAC key, region `auto`). Under `:gcs`
  a put sends `Content-MD5` and the SHA-256 as the object metadata `x-amz-meta-elzoo-sha256`
  instead of `x-amz-checksum-sha256`; get and head read the SHA-256 from that metadata; a delete
  answered 404 with the error code `NoSuchKey` is `committed`; a streamed put, `if_absent: true` and a presigned PUT
  are refused before any connection.

  Local checks (key, body, bounds, arguments, deadline) are decided in the caller before any
  connection is opened. The request itself runs through runtime/bounded-call, which stops it at
  the deadline or on caller death; a deadline reached after dispatch is `unknown{deadline}`,
  never `absent` or
  `committed`. `presign/3` performs no I/O.

  Deadline options of every call that performs I/O: `deadline_ms` (the remaining time, 1..
  4_294_967_295 ms; default the Config's `default_deadline_ms`) or `deadline_unix_ms` (an absolute
  integer UTC Unix-millisecond instant, converted to the remaining time against `now_unix_ms`).
  `now_unix_ms` is the clock read for `deadline_unix_ms` only: a 0-arity function returning integer
  Unix milliseconds (default the OS clock). Both deadlines given, a remaining time outside the
  bound, a non-integer `deadline_unix_ms`, a `now_unix_ms` that is not a 0-arity function, returns
  a non-integer or raises, exits or throws are `refused{invalid_request}` before any connection.
  """

  alias Elzoo.ObjectStore.{Config, Presigned, Request, Result}

  @max_key 1024
  @deadline_opts [:deadline_ms, :deadline_unix_ms, :now_unix_ms]
  @put_opts [:content_sha256, :content_type, :if_absent, :declaration | @deadline_opts]
  @get_opts [:declaration | @deadline_opts]
  @head_opts [:declaration | @deadline_opts]
  @list_opts [:page_size, :continuation, :declaration | @deadline_opts]
  @delete_opts [:declaration | @deadline_opts]
  @reconcile_put_opts [:declaration | @deadline_opts]
  @presign_opts [:method, :expires_s, :now, :declaration]

  defdelegate new(opts), to: Config
  defdelegate to_delivery_result(result, request), to: Result

  @doc """
  Store `body` at `key`. `body` is a binary or `{:stream, enumerable, length}` (an enumerable of
  binaries with the exact declared byte length). Options: `content_sha256` (32 raw bytes;
  required for a stream, checked against a binary before dispatch), `content_type` (default
  `application/octet-stream`), `if_absent` (`If-None-Match: *`), the deadline options and
  `declaration`. Under `:s3`, `committed` only when the provider echoes the SHA-256 that was sent.
  Under `:gcs`, the put sends `Content-MD5` and `x-amz-meta-elzoo-sha256` (the SHA-256 as object
  metadata), and is `committed` only when the provider's `x-goog-hash` carries the MD5 that was
  sent; a `{:stream, _, _}` body and `if_absent: true` are `refused{invalid_request}` before any
  connection.
  """
  def put(%Config{} = c, key, body, opts \\ []) do
    base = Result.base(c, :put, %{key: key})

    with :ok <- check_key(key, base),
         :ok <- check_opts(opts, @put_opts, base),
         :ok <- check_declaration(opts, :put, base),
         {:ok, deadline} <- deadline(c, opts, base),
         {:ok, content_type} <- content_type(opts, base),
         {:ok, if_absent} <- if_absent(opts, base),
         {:ok, body, sha} <- check_body(c, body, opts, base),
         :ok <- check_dialect_put(c, body, if_absent, base) do
      execute(
        c,
        {:put, key, body, %{sha256: sha, content_type: content_type, if_absent: if_absent}},
        base,
        deadline
      )
    end
  end

  @doc "Read the object at `key` into memory, bounded by `max_object_bytes`."
  def get(%Config{} = c, key, opts \\ []) do
    base = Result.base(c, :get, %{key: key})

    with :ok <- check_key(key, base),
         :ok <- check_opts(opts, @get_opts, base),
         :ok <- check_declaration(opts, :get, base),
         {:ok, deadline} <- deadline(c, opts, base) do
      execute(c, {:get, key, c.max_object_bytes}, base, deadline)
    end
  end

  @doc "Read the metadata of the object at `key`."
  def head(%Config{} = c, key, opts \\ []) do
    base = Result.base(c, :head, %{key: key})

    with :ok <- check_key(key, base),
         :ok <- check_opts(opts, @head_opts, base),
         :ok <- check_declaration(opts, :head, base),
         {:ok, deadline} <- deadline(c, opts, base) do
      execute(c, {:head, key}, base, deadline)
    end
  end

  @doc """
  One bounded page of keys under `prefix` (required; `""` allowed). Options: `page_size`
  (1..`max_page_size`, default `default_page_size`), `continuation` (the previous page's token).
  """
  def list(%Config{} = c, prefix, opts \\ []) do
    base = Result.base(c, :list, %{prefix: prefix})

    with :ok <- if(prefix?(prefix), do: :ok, else: Result.refused(base, :invalid_request, :local)),
         :ok <- check_opts(opts, @list_opts, base),
         :ok <- check_declaration(opts, :list, base),
         {:ok, page_size, continuation} <- list_page_opts(c, opts, base),
         {:ok, deadline} <- deadline(c, opts, base) do
      execute(c, {:list, prefix, page_size, continuation}, base, deadline)
    end
  end

  defp list_page_opts(c, opts, base) do
    page_size = Keyword.get(opts, :page_size, c.default_page_size)
    continuation = Keyword.get(opts, :continuation)

    if is_integer(page_size) and page_size >= 1 and page_size <= c.max_page_size and
         (is_nil(continuation) or token?(continuation)) do
      {:ok, page_size, continuation}
    else
      Result.refused(base, :invalid_request, :local)
    end
  end

  @doc """
  Delete the object at `key`. `committed` on the provider's 204, which acknowledges the delete
  request, not that an object existed or that absence persists. Under `:gcs`, a 404 whose error
  code is `NoSuchKey` is `committed` with the fields of the 204 row; any other 404 keeps its `:s3`
  row (`NoSuchBucket` is `refused{no_such_bucket}`, no code or another code `unknown{unexpected}`).
  """
  def delete(%Config{} = c, key, opts \\ []) do
    base = Result.base(c, :delete, %{key: key})

    with :ok <- check_key(key, base),
         :ok <- check_opts(opts, @delete_opts, base),
         :ok <- check_declaration(opts, :delete, base),
         {:ok, deadline} <- deadline(c, opts, base) do
      execute(c, {:delete, key}, base, deadline)
    end
  end

  @doc """
  Explicit reconciliation after an `unknown` put: a `head` whose stored SHA-256 is compared
  with `intended_sha256` (32 raw bytes). Returns the head's refused/unknown result unchanged, or
  `%{status: :reconciled, observation: :match | :mismatch | :absent, head: head_result}`.
  `:absent` is an observation at that moment, never proof that the write had no effect.

  A supplied `declaration` is checked here, at the reconciliation boundary: it must name
  `integration/object-store` and the operation `reconcile_put` or `put` (the uncertain write being
  reconciled). The inner `head` then runs without it.
  """
  def reconcile_put(%Config{} = c, key, intended_sha256, opts \\ []) do
    base = Result.base(c, :reconcile, %{key: key})

    with :ok <-
           if(is_binary(intended_sha256) and byte_size(intended_sha256) == 32,
             do: :ok,
             else: Result.refused(base, :invalid_request, :local)
           ),
         :ok <- check_opts(opts, @reconcile_put_opts, base),
         :ok <- check_declaration(opts, [:reconcile_put, :put], base) do
      reconcile_head(c, key, intended_sha256, Keyword.delete(opts, :declaration), base)
    end
  end

  defp reconcile_head(c, key, intended_sha256, opts, base) do
    case head(c, key, opts) do
      %{status: :absent} = h ->
        Map.merge(base, %{status: :reconciled, observation: :absent, head: h})

      %{status: :found, metadata: m} = h ->
        obs = if m.sha256 == hex(intended_sha256), do: :match, else: :mismatch
        Map.merge(base, %{status: :reconciled, observation: obs, head: h})

      other ->
        other
    end
  end

  @doc """
  A presigned URL for `key` (no I/O). Options: `method` (`:get` default, or `:put`; under the
  `:gcs` dialect `:put` is `refused{invalid_request}`: an object uploaded through such a URL would
  carry no `x-amz-meta-elzoo-sha256`),
  `expires_s` (1..`presign_max_s`, default `presign_default_s`), `now` (a `%DateTime{}`, default
  the current UTC time; a non-UTC value is converted to UTC and truncated to whole seconds before
  signing and computing `expires_at`; any other value, or one that cannot be converted, is
  `refused{invalid_request}`). Returns `{:ok, %Elzoo.ObjectStore.Presigned{}}` or a refused
  result.
  """
  def presign(%Config{} = c, key, opts \\ []) do
    base = Result.base(c, :presign, %{key: key})

    with :ok <- check_key(key, base),
         :ok <- check_opts(opts, @presign_opts, base),
         :ok <- check_declaration(opts, :presign, base),
         {:ok, method, expires, now} <- presign_opts(c, opts, base) do
      case Config.resolve_credentials(c) do
        {:ok, ak, sk} ->
          presigned(c, key, method, expires, now, ak, sk, base)

        :error ->
          Result.refused(base, :credentials_unavailable, :local)
      end
    end
  end

  defp presign_opts(c, opts, base) do
    method = Keyword.get(opts, :method, :get)
    expires = Keyword.get(opts, :expires_s, c.presign_default_s)
    now = presign_now(Keyword.get(opts, :now, DateTime.utc_now()))

    if method in presign_methods(c) and is_integer(expires) and expires in 1..c.presign_max_s and
         match?({:ok, _}, now) do
      {:ok, utc} = now
      {:ok, method, expires, utc}
    else
      Result.refused(base, :invalid_request, :local)
    end
  end

  defp presign_methods(c) do
    case c.dialect do
      :gcs -> [:get]
      _ -> [:get, :put]
    end
  end

  # The signing instant. SigV4's X-Amz-Date and credential-scope date are UTC, and Req formats the
  # given DateTime as it is, so a %DateTime{} in another zone is shifted to UTC (from its own offsets;
  # no time-zone database is consulted) and truncated to whole seconds. Anything else, or a struct
  # the shift cannot read, is :error.
  defp presign_now(%DateTime{calendar: Calendar.ISO} = now) do
    case DateTime.shift_zone(now, "Etc/UTC", Calendar.UTCOnlyTimeZoneDatabase) do
      {:ok, utc} -> {:ok, DateTime.truncate(utc, :second)}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp presign_now(_), do: :error

  defp presigned(c, key, method, expires, now, ak, sk, base) do
    url =
      ReqS3.presign_url(
        access_key_id: ak,
        secret_access_key: sk,
        region: c.region,
        endpoint_url: c.endpoint,
        bucket: c.bucket,
        key: Request.encode_key(key),
        method: method,
        expires: expires,
        datetime: now
      )

    {:ok,
     %Presigned{
       url: url,
       method: method,
       expires_at: DateTime.add(now, expires, :second),
       store: c.store_id,
       bucket: c.bucket,
       key: key
     }}
  rescue
    _ -> Result.unknown(base, :adapter_error)
  end

  # ---- execution

  defp execute(c, op, base, deadline_ms) do
    case Elzoo.BoundedCall.run(fn -> Request.run(c, op, base, deadline_ms) end, deadline_ms) do
      {:ok, result} -> result
      {:error, :crashed} -> Result.unknown(base, :adapter_error)
      {:error, :timeout} -> Result.unknown(base, :deadline)
    end
  end

  # ---- local checks (before any connection)

  @doc false
  def key?(key),
    do:
      is_binary(key) and byte_size(key) in 1..@max_key and String.valid?(key) and
        not String.match?(key, ~r/[\x00-\x1f\x7f]/u) and
        Enum.all?(String.split(key, "/"), &(&1 not in ["", ".", ".."]))

  defp check_key(key, base) do
    if key?(key), do: :ok, else: Result.refused(base, :invalid_key, :local)
  end

  defp check_opts(opts, allowed, base) do
    if Keyword.keyword?(opts) and Enum.all?(opts, fn {k, _} -> k in allowed end),
      do: :ok,
      else: Result.refused(base, :invalid_request, :local)
  end

  defp prefix?(p),
    do:
      is_binary(p) and byte_size(p) <= @max_key and String.valid?(p) and
        not String.match?(p, ~r/[\x00-\x1f\x7f]/u)

  defp token?(t),
    do: is_binary(t) and byte_size(t) in 1..1024 and String.match?(t, ~r/\A[\x21-\x7e]+\z/)

  defp deadline(c, opts, base) do
    ms =
      case {Keyword.get(opts, :deadline_ms), Keyword.get(opts, :deadline_unix_ms)} do
        {nil, nil} ->
          c.default_deadline_ms

        {ms, nil} ->
          ms

        {nil, at} when is_integer(at) ->
          case now_unix_ms(opts) do
            {:ok, now} -> at - now
            :error -> :invalid
          end

        _ ->
          :invalid
      end

    if is_integer(ms) and ms >= 1 and ms <= Config.timer_max(),
      do: {:ok, ms},
      else: Result.refused(base, :invalid_request, :local)
  end

  # The clock behind deadline_unix_ms: a 0-arity function returning integer Unix milliseconds
  # (default the OS clock). Any other value, another result or a raise, exit or throw from the
  # function is a local invalid_request, never a crash of the caller.
  defp now_unix_ms(opts) do
    case Keyword.get(opts, :now_unix_ms, fn -> System.os_time(:millisecond) end) do
      clock when is_function(clock, 0) ->
        try do
          case clock.() do
            now when is_integer(now) -> {:ok, now}
            _ -> :error
          end
        catch
          _, _ -> :error
        end

      _ ->
        :error
    end
  end

  defp content_type(opts, base) do
    ct = Keyword.get(opts, :content_type, "application/octet-stream")

    if Config.text?(ct, 256), do: {:ok, ct}, else: Result.refused(base, :invalid_request, :local)
  end

  # Only a boolean enables or disables the conditional write; anything else is refused before
  # dispatch, so a mistaken value never turns into an unconditional overwrite.
  defp if_absent(opts, base) do
    case Keyword.get(opts, :if_absent, false) do
      v when is_boolean(v) -> {:ok, v}
      _ -> Result.refused(base, :invalid_request, :local)
    end
  end

  defp check_body(c, body, opts, base) do
    sha = Keyword.get(opts, :content_sha256)
    sha_ok = is_nil(sha) or (is_binary(sha) and byte_size(sha) == 32)

    case body do
      _ when not sha_ok ->
        Result.refused(base, :invalid_request, :local)

      bin when is_binary(bin) and byte_size(bin) > c.max_object_bytes ->
        Result.refused(base, :too_large, :local)

      bin when is_binary(bin) ->
        actual = :crypto.hash(:sha256, bin)

        if is_nil(sha) or sha == actual,
          do: {:ok, {:binary, bin}, actual},
          else: Result.refused(base, :checksum_mismatch, :local)

      {:stream, _enum, length} when is_integer(length) and length > c.max_object_bytes ->
        Result.refused(base, :too_large, :local)

      {:stream, enum, length} when is_integer(length) and length >= 0 and is_binary(sha) ->
        if not (is_list(enum) and List.improper?(enum)) and Enumerable.impl_for(enum),
          do: {:ok, {:stream, enum, length}, sha},
          else: Result.refused(base, :invalid_request, :local)

      _ ->
        Result.refused(base, :invalid_request, :local)
    end
  end

  # The GCS XML API under SigV4 has no create-only put header (`If-None-Match: *` overwrites and
  # `x-goog-if-generation-match` cannot be combined with `x-amz-*` headers), and its upload check is
  # Content-MD5, which is not known before a streamed body is sent. Both are refused here, after
  # every other local check of put/4.
  defp check_dialect_put(c, body, if_absent, base) do
    case {c.dialect, body, if_absent} do
      {:gcs, {:stream, _, _}, _} -> Result.refused(base, :invalid_request, :local)
      {:gcs, _, true} -> Result.refused(base, :invalid_request, :local)
      _ -> :ok
    end
  end

  # An ELZ-011 Effect declaration, when given, must validate, name this capability and the
  # called operation; otherwise nothing is dispatched.
  defp check_declaration(opts, operation, base) when is_atom(operation),
    do: check_declaration(opts, [operation], base)

  defp check_declaration(opts, operations, base) do
    case Keyword.fetch(opts, :declaration) do
      :error ->
        :ok

      {:ok, decl} ->
        case Elzoo.Effect.validate(decl) do
          {:ok, %{"capability_id" => "integration/object-store", "operation" => op}} ->
            if op in Enum.map(operations, &Atom.to_string/1),
              do: :ok,
              else: Result.refused(base, :invalid_request, :local)

          _ ->
            Result.refused(base, :invalid_request, :local)
        end
    end
  end

  defp hex(raw), do: Base.encode16(raw, case: :lower)
end
