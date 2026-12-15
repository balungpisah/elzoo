# integration/ai-text-openai

The OpenAI Responses API provider of `integration/ai-text`
(`Elzoo.AiText.OpenAI`, implementing `Elzoo.AiText.Provider`), through `req_llm`
(Apache-2.0; adopted, not copied; no gateway process). Apache-2.0.

## What the Piece owns and what it adopts

`req_llm` resolves the model from `llm_db` and routes it to a wire surface,
encodes the request body (input items, function tools, `text.format`,
`reasoning`, `prompt_cache_key`, `prompt_cache_options`, content-part
`prompt_cache_breakpoint` markers, `store`), sets the `authorization` header and
owns the transport, through its documented provider-callback API:
`ReqLLM.Providers.OpenAI.prepare_request/4` then `Req.request/1` (the
`generate_text` facade is not used because it hides the raw usage map, the HTTP
status and the request id).

This Piece owns the translation of the neutral request (and its refusals), the
response decoding from OpenAI's documented format, usage and cache-counter
translation, failure mapping and the conformance stubs. One Elzoo response step
is prepended so it runs before every Req and `req_llm` response step: it copies
the status, the `x-request-id` and `retry-after` headers (bounded, printable) and
the raw body, then **halts every response**. The body is bounded while it is
received: a Req `into:` function (`Elzoo.Http.BoundedBody` of `integration/http`) stops the transfer above 4
MiB of **wire bytes**
(as received, after HTTP framing; Req requests no compression and
decompresses nothing on the `into:` path, so a content-encoded body counts with its
encoded size and is never decoded). Any response over the bound, whatever its
status, is `unknown{malformed_response}` and its body is never kept. A
content-encoded 2xx body under the bound is not JSON to this Piece and is likewise
`unknown{malformed_response}`; a non-2xx body is never parsed beyond its error type. One Elzoo error step halts a
transport exception unchanged. So no redirect is followed, no retry happens and
`req_llm`'s error value (which carries the request body) is never built.

Fixed settings: `max_retries: 0` (the controlling `req_llm` retry setting), Req
`retry: false` as defence in depth, and `store: false` (the Responses API stores
responses by default; this Piece never chains responses, so nothing is retained
provider-side on its behalf).

## Evidenced model and wire surface

One model: **`gpt-6.1-terra`** on the **Responses** surface (`POST
/v1/responses`). `llm_db` routes it there and lists its reasoning effort
values; it is a GPT-5.6-or-later model, so the pinned document's
`prompt_cache_options` and explicit breakpoints express the neutral cache hint
exactly. Any other model, even one in the host's allowlist, is refused
`invalid_request` in the pure translation (before any credential read), and the
`req_llm` route is asserted on every call to still be the Responses surface.
Chat Completions is not supplied; adding a model or surface is a later change
with its own evidence.

## Needs

- **The OpenAI API key**, as the interface's injected credential Need (a
  zero-arity function returning `{:ok, key}`), called and shape-checked before
  `req_llm` is called and always passed as `api_key:`. `req_llm`'s application
  configuration, OS-environment and OAuth-file fallbacks are never reached; a
  failing Need sends nothing (`refused{credentials_unavailable}`).
- **`config :req_llm, load_dotenv: false`** in every consumer's configuration,
  declared in `install_configuration` (see "Install configuration"). The `req_llm` application must be started (it
  initializes the provider registry), so it is not `runtime: false`.
- Network egress to the OpenAI API.
- `plug` is used by this Piece's tests only (Req.Test-style function plugs); the
  exporter lists it as an ordinary provider of this Piece.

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

- Features: tools, structured output, cache hint, image input (see "Image
  input"), reasoning (`low`, `medium`,
  `high`, `max` sent as `reasoning.effort`; a request without reasoning sends
  `reasoning.effort: "none"` explicitly, because the model's default is
  `medium`). **Sampling and stop sequences are not declared**: `req_llm`'s
  Responses encoder drops sampling silently for this model, and the pinned
  `CreateResponse` has no stop member; a request that sets either is refused
  `unsupported_feature` at admission. Declared provider options: none (the cache
  key and cache options are derived from the neutral hint, never caller-supplied).
- `max_output_tokens` below 16 is refused `invalid_request` before any request
  (the pinned `CreateResponse` minimum).
- Structured output uses `text.format` (`json_schema`, `strict: false`) with the
  caller's schema unchanged; the interface validates the returned text.
  Structured output together with tools is refused `unsupported_feature`.
- Messages: system and user text become `input_text` input items; a user
  message of parts becomes one user input item (see "Image input"); assistant text
  and earlier tool calls are replayed as output and `function_call` items; a tool
  result becomes `function_call_output`. **A tool result with `is_error: true` is
  refused `unsupported_feature`**: `function_call_output` has no error member in
  the pinned schema, and the flag is never dropped.
- Tool choice: `auto` and `none` as is, `any` as `required`, a named tool as
  `{"type": "function", "name": ...}`. Tools are declared to `req_llm` with a
  callback that always refuses to run; `function_call` items come back as
  proposals (data), their `arguments` string passed on raw for the interface to
  mark malformed. Provider-executed tools cannot be requested; a provider-executed
  tool item in a response is `unknown{malformed_response}`.

### Cache hint

- Wire key: `prompt_cache_key` = `"ez1."` + unpadded base64url SHA-256 of the
  32-bit length-framed tenant and local key (47 bytes). The preimage is
  unambiguous and SHA-256 is a collision-resistant derivation; the tenant and
  key text never reach OpenAI. A hint whose tenant differs from the Config tenant
  is refused by the interface (`invalid_request`).
- Options: `prompt_cache_options: {"mode": "explicit", "ttl": ttl}` with TTL
  `30m` or `12h`; any other TTL is refused `unsupported_feature`.
- Breakpoints: `prompt_cache_breakpoint: {"mode": "explicit"}` on exactly the
  addressed parts. `:system` needs exactly one system message; `{:message, i}`
  indexes the **non-system** messages in order and must name a user message.
  `:tools`, a missing or ambiguous system message, an assistant or tool-result
  target, or a user message of parts (image input) is refused
  `unsupported_feature`; an index beyond the non-system
  messages `invalid_request`. All before any request or credential read.
- Without a hint: no key, no options, no markers. OpenAI's default implicit
  prefix caching then applies, **scoped by OpenAI to the organization or project,
  not to the Elzoo tenant**: tenants sharing one OpenAI credential may share that
  cache. Where isolation matters, configure one credential or project per tenant.

### Image input

The interface resolves each image part of a user message through its artifact
Need and hands this Piece the bytes. A user message of parts becomes **one user
input message with the parts in order**: a text part as `input_text`, an image
part as `input_image` whose `image_url` is a `data:<media type>;base64,<bytes>`
URL, with `detail: "auto"` (set through the `req_llm` content-part metadata).
The pinned `InputImageContent` requires `detail`, so every image validates
against it. A request without image parts translates to the same wire request
as before (method, path, headers other than the key, decoded body), shown for
the O1 scenarios by their golden wire requests, recorded before image input was
added.

- **The data URL bound.** The pinned schema bounds an input image's `image_url`
  at 20,971,520 characters, in the definition `InputImageContentParamAutoParam`
  only; `InputImageContent`, which every image is validated against, has no
  bound. The interface's largest `max_image_bytes` is 5,242,880, so a data URL
  is at most 23 + 4 × ⌈5,242,880 / 3⌉ = 6,990,531 characters (the longest
  prefix, `data:image/jpeg;base64,`, is 23). No refusal is added for it; the
  largest image is validated against both definitions.
- **OpenAI's documented limits** (images-and-vision guide,
  `https://platform.openai.com/docs/guides/images-vision`, fetched 2026-11-24):
  PNG, JPEG, WEBP and non-animated GIF; up to 512 MB total payload and up to
  1,500 images per request; up to 30,000 patches per image after the model's
  resizing for the chosen `detail`, an image over it rejected and not resized;
  image tokens count toward the model's input and context limits. The guide's
  sizing table does not list `gpt-6.1-terra`. This Piece checks none of these:
  pixel dimensions, patches and GIF animation are not checked, and the
  interface's own bounds (at most 8 images, 5,242,880 bytes each, 41,943,040 in
  all) are far below the payload and count limits.
- A cache breakpoint on a parts message is refused `unsupported_feature`.
- Not supplied: a `detail` other than `auto`, file-ID or URL images, documents.

## Usage and cache counters

Each counter is tied to a named field of the pinned `ResponseUsage`
(`input_includes_cached: true`: OpenAI's input tokens include cached and written
tokens):

| Core value | Pinned field |
| --- | --- |
| input | `usage.input_tokens` |
| `cache_read_tokens` | `usage.input_tokens_details.cached_tokens` |
| cache write `30m` / `12h` | `usage.input_tokens_details.cache_write_tokens_details.ttl_30m_tokens` / `ttl_12h_tokens` |
| cache write `provider_default` | `usage.input_tokens_details.cache_write_tokens` (no breakdown given) |
| `output_tokens` | `usage.output_tokens` |
| `reasoning_tokens` | `usage.output_tokens_details.reasoning_tokens` |

`input_uncached_tokens = input − cached − Σwrites` (the core's identity); a
negative difference is `:unknown`. When the total and the breakdown disagree, or
a breakdown lacks one TTL field without a matching total, the writes are one
`provider_default` record of `:unknown` (never counted twice, never a partial
sum). An absent field is `:unknown`, never zero; no usage object gives source
`:unknown`. `total_tokens` is not used.

## Response and failure mapping

A 2xx is decoded only as a `response` object with an `id`, a `status` and an
`output` list of `message` (`output_text`, `refusal`), `function_call` or
`reasoning` items; anything else is `unknown{malformed_response}`. Finish:
`completed` → `refusal` if a refusal part is present, else `tool_calls` if a
function call is present, else `stop`; `incomplete` with `max_output_tokens` →
`length`, `content_filter` → `content_filter`, another reason → `{:other,
reason}`; `cancelled`, `queued`, `in_progress` → `{:other, status}`; `failed` →
`unknown{provider_error}`.

Statuses: 400 `provider_invalid_request`; 401 `authentication_failed`; 403
`permission_denied`; 404 `not_found`; 413 `provider_too_large`; 429 `throttled`;
503 `overloaded` (each with `retry-after` seconds when present); 504
`provider_timeout`; 500, 502, other statuses and 3xx `provider_error`; transport
timeout `timeout`; other transport failures `transport`. The pinned `POST
/responses` declares only 200, 400, 404, 429 and 503: the other statuses, and 503
meaning overload, are upstream assumptions and policy exercised on stubs. Under
Contract amendment 1 of the interface, `throttled` and `overloaded` are
failed/dispatched/retryable and not redispatched by default.

## Grounding and limits

- **Stub evidence only (R5).** Every scenario runs against an in-process function
  plug, except two tests that use a disposable loopback socket on 127.0.0.1
  (O16, the receive bound, and O19, the deadline test); no live call, no real
  key. The stubs prove conformance to the pinned
  documented format only, never current live behaviour, cache hits or savings,
  output quality, latency or rate limits.
- **Type/contract check.** `test/fixtures/openai/responses.schema.json` is a
  mechanical extract of the official OpenAI OpenAPI document
  (`openai/openai-openapi` `openapi.json`, commit
  `59f5565459caae84f43c49a738248cf2b268a70f`, fetched 2026-11-09, source SHA-256
  `287f2cbf81b668735c56853b5e2ec40048c8912bead00ac8118190fae9716392`, MIT,
  Copyright (c) OpenAI): the closure of `CreateResponse`, `Response` and
  `ErrorResponse`, references rewritten to `$defs`, the annotation keys
  `description`, `example`, `discriminator` and `x-*` removed, and every `oneOf`
  renamed `anyOf` (fixture SHA-256
  `a0e396861dfbf1472aeccfa132c5bfcb6fa016d9b00d7dc35ad14333efe41e80`). The
  rename is a recorded weakening: the document's `oneOf` branches overlap (for
  example `InputItem` accepts a role/content message as both `EasyInputMessage`
  and `Item`) and OpenAPI tooling picks a branch by discriminator, so strict
  JSON Schema exclusivity rejects even the document's minimal request shape. A
  value must still satisfy at least one documented branch; exclusivity is not
  checked. Every
  captured request validates as `CreateResponse` (each image part also as
  `InputImageContent`), every documented-format stub as
  `Response` or `ErrorResponse`; the malformed and partial-usage fixtures are
  negative controls that the schema rejects.
- **Tests** (`test/elzoo/ai_text_openai_test.exs`): the interface's conformance
  kit, each request equal to its golden wire request
  (`test/fixtures/openai/o1_wire.json`: method, path, headers other than the
  key, decoded body, recorded before image input); the interface's
  `:image_input` scenario (one user message of `input_text` and an
  `input_image` data URL of the PNG with `detail: "auto"`, valid as
  `InputImageContent`); each media type's data URL prefix and eight images in
  order with interleaved text; a cache breakpoint on a parts message refused
  with no request; an image of the largest `max_image_bytes` valid against both
  image definitions; usage and cache scenarios; cache-key vectors; cache-hint mapping and
  refusals; reasoning, sampling, stop, model and tool-result refusals; structured
  output and tool choice; finish and status mapping; error statuses and a
  redirect with one request each; timeout with one request; malformed 2xx;
  redaction in results, inspect, owner state, debug logs and `req_llm`
  telemetry; ambient keys never used; a source audit of this Piece's own files;
  the kit's deadline scenario (O18) through the owner path, with
  `deadline_options/0`: a plug that records the request, puts its process
  where the sink can see it and sleeps in steps of `drip_interval_ms/0` for
  20 s gives `unknown{timeout}` with one request, and the sink, when it runs,
  stamps the time (within 3,000 ms of `:dispatch`, the receive bounded by
  that) and sees the plug's process ended: `check_deadline/4` returns `:ok`.
  Separately, a direct `call/2` on a loopback socket (O19) that sends a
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
- **Upstream contracts.** OpenAI Responses API semantics as documented in the
  pinned document (named, not proved); `req_llm` encoding, routing and
  provider-callback API; `llm_db` model metadata; Req steps and
  `Req.Request.halt/2`.
- **Observations of the pinned version** (probe transcript in the task work
  record): given `max_tokens`, `req_llm` logs a rename warning for reasoning
  models, so this Piece passes `max_completion_tokens`, which it encodes as
  `max_output_tokens`.
- Telemetry `planned`: no Elzoo event; `req_llm` may emit its request start
  event (payload capture off by default). Config `supported` (construction only).
  Control `not_applicable`.

## Changes

- **2026-12-15:** `decode/2` now guards non-2xx responses with `when is_integer(status)` and adds a catch-all returning `{:failure, :malformed_response}` instead of raising `CaseClauseError` on non-integer `status` values (#1737, #1757).

- **2026-12-14 (non-breaking bugfix):** `Elzoo.AiText.OpenAI.Usage.from_raw/1` now rejects
  structs at the top level and in nested `input_tokens_details`, `output_tokens_details`,
  and `cache_write_tokens_details` using plain-map guards and `Map.get/2` instead of
  `Access` (`[...]`), avoiding `UndefinedFunctionError` if a caller supplies a struct.

- ELZ-477 (#1114, non-breaking): the provider is now tested against the
  interface's total deadline (the kit's deadline scenario through the owner
  path, and a direct call on a dripping loopback socket that the test kills).
  No behavior of this Piece changes; the code is unchanged. Take this
  revision together with the `integration/ai-text` revision from ELZ-473 or
  later: the test uses `deadline_scenarios/0`.

- ELZ-416 (2026-11-26): the Contract names req_llm 1.31 instead of 1.30
  (`mix.lock`: req_llm 1.31.0, llm_db 2026.11.6). Catalogue change for the one
  model this Piece admits, `gpt-6.1-terra`: llm_db 2026.11.6 adds flex-tier
  metadata and marks temperature as supported. The Piece declares no sampling
  and selects no tier, so what it reads (the record and its Responses route) is
  unchanged, and the wire body of a basic request is identical. Models that
  llm_db adds or removes for OpenAI are refused as before. The code is unchanged
  and the Piece's tests pass on the new lock. A consumer moves its lock to
  req_llm 1.31.0 and llm_db 2026.11.6 with this revision. No API change.
