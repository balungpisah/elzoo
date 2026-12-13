# integration/http

Use Req directly for an HTTP client request with explicit retry, redirect, body and timeout choices.
`Elzoo.Http.BoundedBody` is the one owned module: a Req `into:` collector that keeps at most a byte
cap of the response body.

## Use

```elixir
Req.new(
  url: url,
  retry: false,
  redirect: false,
  decode_body: false,
  receive_timeout: 5_000,
  request_timeout: 15_000,
  into: Elzoo.Http.BoundedBody.collector(1_048_576)
)
|> Req.get()
```

HTTP status errors are responses; transport failures are `{:error, exception}`. Set `ELZOO_HTTP_URL`
before running the example.

What each choice bounds:

- `receive_timeout` bounds the wait for each chunk, not the whole body: a server that sends one byte
  inside each interval never times out on it alone.
- `request_timeout` bounds the response time (default `:infinity`), with one more `receive_timeout`
  at its end. Over HTTP/1 the pinned Finch counts it from the end of the request send, only while it
  waits on the socket. Each socket read can wait a full `receive_timeout`, and Finch tests the
  deadline after the read returns. So a read that starts before the deadline can end one
  `receive_timeout` after it, and a call returns within about `request_timeout` plus one
  `receive_timeout`. When that late read returns body bytes, the call is a
  `%Req.TransportError{reason: :timeout}`. When it returns only the end of the response, Finch
  accepts it before the test, and the call is a success. Two ends arrive alone: the connection close
  that ends a body with no `content-length` that is not chunked, and the last chunk of a chunked
  body (`0\r\n\r\n` with no trailers) when it comes in its own read. For a fixed total, set
  `request_timeout` lower by one `receive_timeout`.
- `BoundedBody.collector(cap)` counts the wire body bytes (after HTTP framing, before any
  decompression). When a chunk takes the count over `cap`, it halts the transfer, so Req reads no
  more of the body, and marks the response oversize. Read the result with `BoundedBody.body/1`
  (the kept bytes, or `nil`), `BoundedBody.oversize?/1` and `BoundedBody.bytes/1`. Status and
  headers stay on the response, so the caller decides what an oversize body means for each status.
- `on_overflow: :discard` (the default) keeps nothing of an oversize body; `on_overflow:
  :keep_prefix` keeps the chunks received before the overflowing one (at most `cap` bytes), for a
  caller that reads an error code from the start of a large error body.

On the `into:` path the pinned Req does not decompress: its `compressed` step adds no
`accept-encoding` header when `into:` is set, and its `decompress_body` step skips the response. A
server can still send a content-encoded body; it stays encoded and the cap counts its encoded bytes.
The bound does not cover a decompression the caller does on `BoundedBody.body/1`: bound that
separately.

This directory is a source bundle. See [consumption instructions](../../../docs/consuming.md) for copying selected pieces into a project.

## Dependencies

- Pieces: none
- Providers: req, elixir, otp

## Grounding

- **test**: loopback rows: a real local request, the example run against a local endpoint, a 503 kept
  as a response, a slow-drip body ended by `request_timeout` before it completes while
  `receive_timeout` alone lets it through, a close-delimited body whose close comes after
  `request_timeout` accepted as a success inside one more `receive_timeout` and a timeout after it,
  and an oversize body halted at the cap under both
  `on_overflow` values with the server stopping before the declared length.
  `test/elzoo/http_recipe_test.exs`
- **test**: collector rows: the exact cap, one byte over, both `on_overflow` values, a first chunk
  over the cap, a response never collected, empty chunks and malformed options.
  `test/elzoo/http_bounded_body_test.exs`
- **upstream**: the pinned Req `into:` function contract, `receive_timeout` per chunk and
  `request_timeout` through Finch, tested after each socket read returns. https://hexdocs.pm/req/Req.html

The tests are finite observations, not proofs.

## Limits

- Chunk sizes are the transport's, so the halt comes after at most one chunk past the cap; under
  `:keep_prefix` a first chunk over the cap keeps nothing.
- Headers, status and trailers are not counted by the cap.
- Pool checkout and connect have their own timeouts.
- No server, SSE, WebSocket, SSRF policy, durable effects, circuit breaker or job integration is provided.
- Req brings Finch transitively; Elzoo does not expose a second independent HTTP abstraction.

## Changes

- **2026-12-13 (not breaking):** the Piece is now an Adapter with one owned module,
  `Elzoo.Http.BoundedBody`, and providers `req`, `elixir` and `otp`. The example now sets
  `request_timeout` and a body cap: before, it set only `receive_timeout`, which bounds each chunk,
  so a slow-drip or endless body was never timed out and was buffered whole. A copy of the earlier
  example keeps working unchanged; to take the bounds, take again and set `request_timeout` and
  `into: Elzoo.Http.BoundedBody.collector(cap)` as above.

Copied source is Apache-2.0. External packages retain their own licenses.
Evidence describes the recorded source bytes and selected scenarios. After
customization, rerun/adapt its checks; the receipt is provenance, not a proof
of your modified application.
