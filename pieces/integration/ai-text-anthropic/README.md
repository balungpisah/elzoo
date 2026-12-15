# integration/ai-text-anthropic

The Anthropic Messages API provider of `integration/ai-text`
(`Elzoo.AiText.Anthropic`, implementing `Elzoo.AiText.Provider`), through
`req_llm` (Apache-2.0; adopted, not copied; no gateway process). Apache-2.0.

## What the Piece owns and what it adopts

`req_llm` resolves the model from `llm_db`, encodes the request body (messages,
tools, `cache_control` markers, thinking, `output_config`), sets the
`x-api-key` and `anthropic-version` headers and owns the transport, through its
documented provider-callback API: `ReqLLM.Providers.Anthropic.prepare_request/4`
then `Req.request/1` ("Advanced Req Plugin API"; the `generate_text` facade is
not used because it hides the raw usage map, the HTTP status and the request id).

This Piece owns the translation of the neutral request (and its refusals), the
response decoding from Anthropic's documented format, usage and cache-counter
translation, failure mapping and the conformance stubs. One Elzoo response step
is prepended so it runs before every Req and `req_llm` response step: it copies
the status, the `request-id` and `retry-after` headers (bounded, printable) and
the raw body, then **halts every response**. A Req `into:` collector
(`Elzoo.Http.BoundedBody` of `integration/http`) retains at
most 4 MiB of wire body bytes (after HTTP framing), stops before appending an
overflowing receive chunk, and discards an oversized body. The accumulator and
the current chunk may coexist; this is not a bound on BEAM heap, TLS or kernel
buffers. Content-encoded bodies stay encoded, as with the previous raw capture.
Oversized successes remain malformed; oversized errors retain their existing
status fallback and retry metadata. One Elzoo error step halts a
transport exception unchanged. So no redirect is followed, no retry happens and
`req_llm`'s error value (which carries the request body) is never built.

Fixed settings: `anthropic-version: 2026-10-21` (Anthropic's "Versions" page
recommends the latest version; "Migrating to API version 2026-10-21" records
that Messages requests with `temperature`, `top_p` or `top_k` receive 400),
`max_retries: 0` (the controlling `req_llm` retry setting) and Req `retry: false`
as defence in depth. `req_llm` accepts the version only as a header override (its
default is `2023-06-01`); no native support for the newer version is claimed.

## Needs

- **The Anthropic API key**, as the interface's injected credential Need (a
  zero-arity function returning `{:ok, key}`), called and shape-checked before
  `req_llm` is called and always passed as `api_key:`. `req_llm`'s application
  configuration and OS-environment fallbacks are never reached; a failing Need
  sends nothing (`refused{credentials_unavailable}`).
- **`config :req_llm, load_dotenv: false`** in every consumer's configuration
  (see "Install configuration"): otherwise `req_llm` loads a `.env` file from the
  working directory when its application starts under Mix. The `req_llm` application must be started (it
  initializes the provider registry), so it is not `runtime: false`.
- Network egress to the Anthropic API.
- For tests only: `plug` (Req.Test-style function plugs). The repository keeps it
  test-only; the exporter lists it as an ordinary provider of this Piece.

## Install configuration

This Piece declares the line below in its manifest field `install_configuration`
(`piece.json`). The exporter (`mix elzoo.take`) writes it, with its reason, into
the generated install file `.elzoo/install/<key>.md` under "Configuration".
Merge it into the consuming application's configuration (for example
`config/config.exs`) before the `req_llm` application starts:

```elixir
config :req_llm, load_dotenv: false
```

The copier (`mix elzoo.take`) merges no configuration: every consumer merges
this line itself. This repository's copied-consumer harness writes the line into
the aggregate copied consumer and checks that the value is set before `req_llm`
starts; for any other consumer it does not prove a consumer's configuration, so
a hand-copied consumer that drops the line is not checked. Without the
line, `req_llm` loads a `.env` file from the working directory when it starts
under Mix. The credential invariant holds regardless: this Piece passes only the
injected Need's key as `api_key:` and never reads a key from configuration, the
environment or a `.env` file.

## Capabilities and translation

- Features: tools, structured output, stop sequences, cache hint, reasoning
  (`low`, `medium`, `high`, passed as `req_llm`'s `reasoning_effort`, which
  encodes thinking or `output_config.effort` from the model's metadata), image
  input (see "Image input").
  **Sampling is not declared**: a request that sets it is refused
  `unsupported_feature` at admission, before any credential lookup. Declared
  provider options: none in this slice.
- Structured output uses the documented `output_config.format` (`json_schema`)
  member with the caller's schema unchanged; the returned text is validated by
  the interface. Structured output together with tools is refused
  `unsupported_feature` in this slice.
- Cache hint: `req_llm` marks tools and system together (`anthropic_prompt_cache`)
  and at most one message position (`anthropic_cache_messages`), with TTL `5m`
  or `1h` (`anthropic_prompt_cache_ttl`). The breakpoint set must be exactly
  `system` (plus `tools` when tools are present) and at most one message; any
  other set or TTL is refused `unsupported_feature`, more than four breakpoints
  `invalid_request`, all before any request. A message breakpoint names the
  `i`-th non-system message; an index past them is `invalid_request`.
  `req_llm` applies the position to its wire list, in which each run of
  consecutive tool results is one message whose last block it marks. So the
  named message is sent at its own wire index and marked exactly: a message that
  is not a tool result, or the last tool result of its run (its `tool_result`
  block in the merged message). A tool result before the end of its run is
  refused `unsupported_feature`, as `req_llm` would mark a later block. No hint
  is sent with an index that `req_llm` would drop. Anthropic's cache has no
  caller-visible key; tenants sharing one key share Anthropic's prompt cache, so
  where isolation matters configure one credential per tenant.
- A tool result's `is_error` flag is carried to the wire `tool_result` block
  (through `req_llm`'s message metadata).
- Tools are declared to `req_llm` with a callback that always refuses to run;
  `tool_use` blocks come back as proposals (data). `input` that is not an object
  is passed on as raw text for the interface to mark malformed.

## Image input

`integration/ai-text` resolves each image part of a user message through the
host's artifact Need and checks it (at most 8 images, each at most
`max_image_bytes`, together at most `max_total_image_bytes`, media type
`image/png`, `image/jpeg`, `image/webp` or `image/gif`) before it calls
`translate/2`, and only for a provider that declares `:image_input`, as this one
does. `translate/2` turns the message `%{role: :user, parts: parts}` into one
user message whose content is the parts in order: each text part a text block
and each image part an image block with a base64 source of the bytes and their
media type (`ReqLLM.Message.ContentPart.image/2`). An empty text part, which
ai-text accepts, is dropped by `req_llm` and sends no block (the reference's
text block requires at least one character); a whitespace-only part is sent. A request without image parts
translates as before; the golden test holds the wire request of each
conformance-kit scenario as recorded before this change.

Refusals, all before any byte is sent:

- A model whose `llm_db` input modalities lack `:image` is refused
  `unsupported_feature`. In `llm_db`, 6 of the 20 Anthropic records
  hold no modalities at all (for example `claude-3-5-haiku-20241022`); they count
  as lacking `:image`. `claude-sonnet-4-5` holds `[:text, :image, :pdf]`. The
  refusal follows `llm_db`'s metadata, not Anthropic's model support: the Vision
  page says vision is available on every model.
- A cache breakpoint on a parts message is refused `unsupported_feature`
  (`req_llm` would mark its last block; a breakpoint inside a parts message is
  kept open). A breakpoint on a text message of a request with image parts is
  sent at that message's wire index, as for any request (see the cache hint
  above).
- An image whose base64 encoding is over the documented per-image limit is
  refused `too_large`.

Documented limits (Anthropic "Vision", "Image limits and costs", "Request
limits", fetched 2026-11-24, https://platform.claude.com/docs/en/build-with-claude/vision):
at most 100 images per API request for models with a 200k-token context window
and 600 for all other models; each image at most 8000x8000 px, with a stricter
per-image dimension limit when a request holds more than 20 images; each image
at most 10 MB base64-encoded on the Claude API (5 MB on Amazon Bedrock); a
request at most 128 MB on the first-party Claude API. This provider reads the
10 MB as 10,000,000 bytes of base64 and refuses an image whose base64 length,
4 x ceil(n / 3) for n bytes, is over it: 7,500,000 bytes is accepted and
7,500,001 refused. ai-text's largest `max_image_bytes` (its upper bound,
5,242,880 bytes) encodes to 6,990,508 bytes of base64, so the refusal cannot
occur through ai-text; it is a check of `translate/2` alone. ai-text's limit of 8
images per request is under the documented count, and the 20-image threshold is
not reached. **Pixel dimensions are not checked**: an image over the documented
dimensions reaches the API, whose answer is mapped as any other.

Image tokens are in the input token counters as the provider reports them; there
is no separate image counter. A model or size refusal comes after ai-text has
read the artifacts through the Need.

## Usage and cache counters

From the raw usage map ("Prompt caching": "Tracking cache performance" and
"1-hour cache duration"): `input_tokens` excludes cache reads and writes
(`input_includes_cached: false`); `cache_read_input_tokens` is the read;
`cache_creation.ephemeral_5m_input_tokens` and `ephemeral_1h_input_tokens` are
the `5m` and `1h` writes, or `cache_creation_input_tokens` is one
`provider_default` write when no breakdown is given. When the total and the
breakdown disagree, or a breakdown lacks one TTL field and no total is given, the
writes are `:unknown` (never counted twice, never a partial sum).
`output_tokens_details.thinking_tokens` is the reasoning counter when present. An
absent field is `:unknown`, never zero; no usage object gives source `:unknown`.

## Failure mapping (Anthropic "Errors")

400 `provider_invalid_request`; 401 `authentication_failed`; 403
`permission_denied`; 404 `not_found`; 413 `provider_too_large`; 429 `throttled`
(with `retry-after` seconds when present); 529 `overloaded`; 504, or a
`timeout_error` body with another status, `provider_timeout`; 500, other
statuses (402, 409, 3xx) `provider_error`; transport timeout `timeout`; other
transport failures `transport`. A 2xx that is not a `message` with an `id`, a
content list of text, `tool_use` or thinking blocks and a `stop_reason` is
`malformed_response`. Stop reasons: `end_turn` and `stop_sequence` `stop`,
`max_tokens` `length`, `tool_use` `tool_calls`, `refusal` `refusal`, anything
else `{:other, raw}`. Under Contract amendment 1, `throttled` and `overloaded`
are failed/dispatched/retryable and not redispatched by default (see the
interface's documentation for how a caller retries with its own ground).

## Grounding and limits

- **Stub evidence only (R5).** Every scenario runs against an in-process function
  plug that answers in Anthropic's documented formats, except the tests of
  `test/elzoo/ai_text_anthropic_bound_test.exs` that use a disposable loopback
  socket on 127.0.0.1 (the receive-cap tests and one deadline test); no live
  call, no real key.
  The stubs prove conformance to the pinned documented format only, never current
  live behaviour, cache hits or savings, output quality, latency or rate limits,
  nor image understanding, image token counts or pricing.
  A periodic live check with a capped budget is a later owner decision.
- **Type/contract check.** Every captured request is validated with `jsv` against
  `test/fixtures/anthropic/messages-request.schema.json`, hand-derived from named
  sections of Anthropic's documentation (fetched 2026-11-09: Messages API
  reference "Create a Message" and its domain types; "Prompt caching";
  "Versions"; "Migrating to API version 2026-10-21"; the image block with a
  base64 source from the Messages API reference `ImageBlockParam` and
  `Base64ImageSource` and "Vision", fetched 2026-11-24), plus method, path, the
  pinned version header, the injected key and the absence of sampling fields. No
  official machine-readable specification was found; conformance beyond the
  documented examples is not claimed. The schema caught `req_llm`'s object
  operation sending the beta `output_format` member, which is why structured
  output uses `output_config.format`.
- **Tests** (`test/elzoo/ai_text_anthropic_test.exs`): the interface's
  conformance kit; the golden wire request of each kit scenario, recorded before
  image input; the image scenarios (the kit's `:image_input` with its PNG decoded
  from the wire, each media type, eight images in order, a ninth and oversized
  images refused by ai-text with no request, a model without image input and a
  breakpoint on the parts message refused with no request, the documented size
  limit on both sides through `translate/2`, ai-text's largest image sent);
  usage and cache scenarios (cold write, warm read, mixed TTL,
  below minimum, absent fields, disagreeing totals); cache-hint and reasoning
  translation and refusals before any request; a message breakpoint on and after
  a run of tool results, with and without image parts, marked at its wire index,
  and one inside the run refused with no request; documented error statuses and a
  redirect, one request each; transport timeout with one request; malformed 2xx;
  redaction in results, inspect, owner state, debug logs and `req_llm` telemetry;
  ambient keys (environment, application configuration, a `.env` file across an
  application restart) never used; a source audit of this Piece's own files;
  the kit's deadline scenario through the owner path, with
  `deadline_options/0`: a plug that records the request, puts its process
  where the sink can see it and sleeps in steps of `drip_interval_ms/0` for
  20 s gives `unknown{timeout}` with one request, and the sink, when it runs,
  stamps the time (within 3,000 ms of `:dispatch`, the receive bounded by
  that) and sees the plug's process ended: `check_deadline/4` returns `:ok`.
  Separately, a direct `call/2` on a loopback socket (in `test/elzoo/ai_text_anthropic_bound_test.exs`) that sends a
  200 chunked head and then one body byte every 250 ms: with
  `receive_timeout_ms` 1,000 the call is still running after 2,000 ms while
  the body keeps dripping (the per-wait bound does not end a drip), and once
  the test kills the call's process the server sees the connection closed
  after the kill began and within 1,000 ms of it (native monotonic time).
- **The bound.** `receive_timeout_ms` is the per-wait inactivity bound that Req
  applies (one wait for socket data), not a call bound. `call/2` runs
  `Req.request/1` synchronously in its own process, which `integration/ai-text`
  (ELZ-473) runs through `runtime/bounded-call`: the first run with
  `timeout_ms` = `total_timeout_ms` and, after a named supervisor's
  `:not_started`, a plain run with the time left, which after the deadline
  never starts the call. The stop of the call begins at the run's deadline. An
  answer or crash of the call that reaches the guard before the process is
  ended wins, including one queued behind the stop; otherwise the call is
  `unknown{timeout}` and its process is ended (ELZ-507 P4). Each run's process
  is down before that run returns (ELZ-507 P6), and each
  `runtime/bounded-call` run returns within its own deadline plus its second
  bound of 5,000 ms (ELZ-507 P6a), whatever the supervisor does, within
  ELZ-507's Limits; the `integration/ai-text` README gives the return time of
  the call part of the send and those Limits. The two observations above are
  this Piece's evidence: the owner path ends a stalled plug's process, and
  ending the process of a direct call closes its connection. No test here
  observes a socket that the interface's deadline itself closed.
- **Upstream contracts.** Anthropic Messages API, prompt caching, errors and
  versioning semantics as documented (named, not proved); `req_llm`
  translation and provider-callback API;
  `llm_db` model metadata; Req response and error steps and
  `Req.Request.halt/2`.
- **Observations of the pinned version** (probe transcripts in the task work
  record and the pinned source): `req_llm` adds `anthropic-beta` headers for tools
  and prompt caching (its `beta_features/2`);
  it adjusts sampling silently (not reachable here) and encodes reasoning from
  model metadata. The message breakpoint's wire index models its merge of
  consecutive tool results (`merge_consecutive_tool_results/1`) and its marking
  of a message's last block; a later `req_llm` that encodes differently needs
  this rule checked again.
- Telemetry `planned`: no Elzoo event. Because every response is halted, the
  `req_llm` response-side events of these calls are not emitted; its request
  start event may be, with payload capture off by default. Config `supported`
  (construction only). Control `not_applicable`.

## Changes

- **2026-12-15 (breaking):** Hardened `decode/2` and `tool_use` block decoding (#1737, #1757):
  - `blocks/1` now unconditionally `Jason.encode!/1`s `tool_use.input` (so string-typed `input` values are never double-decoded into valid tool proposals and are classified as `:not_an_object` by `integration/ai-text`) and requires binary `id` and `name` (non-binary values return `{:failure, :malformed_response}`).
  - `decode/2` guards non-2xx responses with `when is_integer(status)` and adds a catch-all returning `{:failure, :malformed_response}` instead of raising `CaseClauseError` on non-integer statuses.
  - Exposes `max_raw_bytes/0` (`4_194_304`) so `integration/ai-batch-anthropic` aligns its `max_line_bytes` ceiling with synchronous decoding.
  - **To move:** Ensure stub/provider `tool_use` blocks supply JSON-object `input` and binary `id`/`name`, and handle `{:failure, :malformed_response}` for malformed non-integer `status` maps.

- **2026-12-14 (breaking):** `Elzoo.AiText.Anthropic.Usage.from_raw/1` now
  pattern-matches `"output_tokens_details"` instead of calling `get_in/2` and
  rejects Elixir structs on the usage and `"cache_creation"` maps. A 2xx
  completion whose `"usage"` object contains a non-object
  `"output_tokens_details"` value (for example a string, list, or integer) now
  decodes its remaining usage fields (leaving reasoning omitted) rather than
  raising and turning the completion into a failure. **To move:** callers that
  relied on malformed `"output_tokens_details"` failing decoding should expect a
  decoded completion with reasoning omitted; pass plain maps to
  `Usage.from_raw/1`.

- ELZ-474 (#1114, non-breaking): the provider is now tested against the
  interface's total deadline (the kit's deadline scenario through the owner
  path, and a direct call on a dripping loopback socket that the test kills).
  No behavior of this Piece changes; the code is unchanged. Take this
  revision together with the `integration/ai-text` revision from ELZ-473 or
  later: the test uses `deadline_scenarios/0`.

- ELZ-416 (2026-11-26): the Contract names req_llm 1.31 instead of 1.30
  (`mix.lock`: req_llm 1.31.0, llm_db 2026.11.6). Catalogue change: llm_db
  2026.11.6 adds the Anthropic model `claude-fable-5-2` with input modalities
  text, image and pdf, where req_llm 1.30.0 resolved the same id without
  modalities. A request with image parts for `claude-fable-5-2`, before
  `{:refused, :unsupported_feature}`, is now sent; the image test for
  `claude-fable-5-2` pins it. Its text requests are admitted as before, with the
  same wire body for a basic request. Every other Anthropic record keeps its
  input modalities (the six without image input are the same, now 6 of 21
  records); `claude-sonnet-4-5-20250929` only gains a deprecated status label
  that the Piece does not read. The code is unchanged and the Piece's tests pass
  on the new lock. The message breakpoint rule was checked again on req_llm
  1.31.0 by the captured-request tests of a breakpoint on the last tool result
  of a run, on the message after a run (also with image parts) and on a tool
  result inside its run; it holds unchanged, so the limit now names 1.31.0. A
  consumer moves its lock to req_llm 1.31.0 and llm_db 2026.11.6 with this
  revision. No API change.
