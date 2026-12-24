# integration/ai-embedding-openai

The OpenAI embeddings provider of `integration/ai-embedding`
(`Elzoo.AiEmbedding.OpenAI`, implementing `Elzoo.AiEmbedding.Provider`), through
`req_llm` (Apache-2.0; adopted, not copied; no gateway process). Apache-2.0.

## What the Piece owns and what it adopts

`req_llm` resolves the model from `llm_db`, encodes `POST /v1/embeddings`, sets
the bearer `authorization` header and owns the transport, through its documented
provider-callback API: `ReqLLM.Providers.OpenAI.prepare_request(:embedding, ...)`
then `Req.request/1`. The `ReqLLM.embed/3` facade is not used: it hides the HTTP
status, the `x-request-id` header and the raw usage, returns a response with
fewer vectors than inputs as success, and builds an error value that carries the
response body.

This Piece owns the translation of the neutral request (and its refusals), the
response decoding from OpenAI's documented format, usage translation, failure
mapping and the conformance stubs. The interface owns every check of the
returned vectors (count, indices, length, values, served model, norm). One Elzoo
response step is prepended so it runs before every Req and `req_llm` response
step: it copies the status, the `x-request-id` and `retry-after` headers
(bounded, printable) and the raw body, then **halts every response**. The body is
bounded while it is received: a Req `into:` function (`Elzoo.Http.BoundedBody` of
`integration/http`) stops the transfer above 256 MiB of wire bytes, and any response
over the bound, whatever its status, is `unknown{malformed_response}` with its body
never kept. One Elzoo
error step halts a transport exception unchanged. So no redirect is followed, no
retry happens and `req_llm`'s decode, usage and error steps never run.

**Retry setting.** `prepare_request(:embedding, ...)` refuses top-level
`max_retries` and `receive_timeout`; `req_llm`'s retry step reads the request's
own `max_retries`, so the Piece passes `req_http_options: [max_retries: 0,
receive_timeout: ms]`. Observed with the pinned version (probes in the task work
record): a stubbed timeout or 500 gave 4 requests without the setting and 1 with
it, with or without the halting steps. Tests check each protection on its own.
`receive_timeout` is Req's per-wait inactivity bound (one wait for socket data),
not a call bound; the interface's `total_timeout_ms`
(`integration/ai-embedding`, ELZ-478, through `runtime/bounded-call`) starts
stopping the call at that bound. An answer or crash of the call that reaches the
guard before the work is ended wins, in either form, including one queued behind
the stop; under a named supervisor that includes one given in the 500 ms window
in which the guard, under ordinary scheduling, waits for the supervisor to end
the work before killing it directly (ELZ-507 P4). Otherwise the call's process
is ended, within ELZ-507's Limits (a long native call, a remote supervisor's
distribution channel), and that stops the exchange, because `call/2` runs
`Req.request/1` synchronously in it. The same process parses a successful JSON
body before returning. The wire limit does not cap decoded heap size. The
parsed object is copied from the call process to the guard and then to the
send task. Item translation and vector checks still run in the send task
outside that bound.

## Needs

- **The OpenAI API key**, as the interface's injected credential Need (a
  zero-arity function returning `{:ok, key}`), called and shape-checked before
  `req_llm` is called and always passed as `api_key:`. `req_llm`'s application
  configuration and OS-environment fallbacks are never reached; a failing Need
  sends nothing (`refused{credentials_unavailable}`).
- **`config :req_llm, load_dotenv: false`** in every consumer's configuration,
  declared in the manifest's `install_configuration` (see "Install
  configuration"). The `req_llm` application must be started (it
  initializes the provider registry), so it is not `runtime: false`.
- Network egress to the OpenAI API.
- For tests only: `plug` (Req.Test-style function plugs) and `jsv` (schema
  validation of captured requests and stubs).

## Install configuration

This Piece declares the line below in its manifest field `install_configuration`
(`piece.json`). The exporter (`mix elzoo.take`) writes it, with its reason, into
the generated install file `.elzoo/install/<key>.md` under "Configuration" (once,
even when several selected Pieces declare it). Merge it into the consuming
application's configuration (for example `config/config.exs`) before the
`req_llm` application starts:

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

- Models (OpenAI "Vector embeddings"; `llm_db` agrees, checked by a
  test): `text-embedding-3-small`, native 1536, `dimensions` 1..1536;
  `text-embedding-3-large`, native 3072, `dimensions` 1..3072.
  `text-embedding-ada-002` is not declared. An allowlist naming an undeclared
  model is refused at construction.
- The wire request carries `model`, `input` (always an array, so the documented
  response is always a list), `encoding_format: "float"` and `dimensions` only
  when the request has it.
- `input_type`: only `unspecified` is declared (OpenAI has no query or document
  distinction); `query` or `document` is refused `unsupported_feature` at
  admission, before any credential read.
- Declared provider option: `user` (the documented end-user identifier, 1..256
  printable ASCII bytes). Any other key, or an invalid value, is
  `invalid_request`.

## Response decoding, usage and provenance

A 2xx must be the documented `CreateEmbeddingResponse`: `{"object": "list",
"data": [{"object": "embedding", "index", "embedding"}], "model", "usage"}`; any
other shape is `malformed_response`. The items are passed to the interface as
listed; the interface validates and orders them. The served `model` must equal
the requested model (the interface's rule).

Usage: `prompt_tokens` is `input_uncached_tokens` under `input_includes_cached:
false` (no prompt cache is documented for embeddings); `total_tokens`, when
present, must equal it, otherwise the input counter is `:unknown`. Cache reads,
cache writes and output are not reported: `cache_read_tokens` and
`output_tokens` are `:unknown` and the writes are one `provider_default` record
of `:unknown` (never an empty list, which would mean a reported zero), so
`prompt_input_tokens` is `:unknown`. No usage object gives source `:unknown`.

Provenance: `model_ref{provider: "openai", model_id: requested, wire_surface:
"embeddings"}`, `provider_model` the response's `model`, `response_id: :absent`
(embeddings carry no id), `request_id` the `x-request-id` header or `:absent`,
`provider_piece: "integration/ai-embedding-openai"`.

## Failure mapping

The statuses documented for `POST /embeddings` in the pinned OpenAPI document:
400 `provider_invalid_request`; 401 `authentication_failed`; 403
`permission_denied`; 429 `throttled` (with `retry-after` seconds when present);
500 `provider_error`; 503 `overloaded` (with `retry-after` when present). Not
listed for this path and mapped by their HTTP meaning: 404 `not_found`, 413
`provider_too_large`. 529 (the overload status of other providers, not listed
for this path) is `overloaded` by the family rule, like 503. Any other status, 3xx included, is `provider_error`;
transport timeout `timeout`; other transport failures `transport`. Under the
family rule (ELZ-079 amendment 1), `throttled` and `overloaded` are
failed/dispatched/retryable and not redispatched by default.

## Grounding and limits

- **Stub evidence only (R5).** Every scenario runs against an in-process
  function plug answering in OpenAI's documented formats, except one deadline
  test that uses a disposable loopback socket on 127.0.0.1; no live call, no real
  key. The stubs prove conformance to the pinned documented format only, never
  current live behaviour, embedding quality, cost, latency or rate limits.
- **Type/contract check.** Every captured request is validated with `jsv`
  against `CreateEmbeddingRequest`, and every documented-format stub against
  `CreateEmbeddingResponse` or `ErrorResponse`, from
  `test/fixtures/openai/embeddings.schema.json`: an extract of the official
  OpenAI OpenAPI document (repository `openai/openai-openapi`, commit
  `59f5565459caae84f43c49a738248cf2b268a70f`, file `openapi.json` SHA-256
  `287f2cbf81b668735c56853b5e2ec40048c8912bead00ac8118190fae9716392`, fetched
  2026-11-09), copied unchanged except for `$ref` paths, with that repository's
  MIT notice in the file. It is test data, not a runtime provider.
- **Tests** (`test/elzoo/ai_embedding_openai_test.exs`): the interface's
  conformance kit at a requested and the native dimension; usage; translation
  and refusals before any request; documented error statuses, a 529 and a redirect, one
  request each; transport timeout with one request and the retry setting on its
  own; malformed 2xx; redaction in results, inspect, owner state, debug logs and
  `req_llm` telemetry; ambient keys (environment, application configuration, a
  `.env` file across an application restart) never used; a source audit of this
  Piece's own files; the Install configuration line; the kit's deadline
  scenario with `deadline_options/0` (a plug that records the request and
  sleeps in steps of `drip_interval_ms/0` for 20 s gives `unknown{timeout}`
  with one request, within 3,000 ms, and the plug's process, registered by the
  plug itself, is observed dead inside the sink: `check_deadline/4` returns
  `:ok`); and a loopback socket that sends a 200
  chunked head and then one body byte every 250 ms: with `receive_timeout_ms`
  1,000 the call is still running after 2,000 ms (the per-wait bound does not
  end a drip), and only the kill ends it: Finch reports no receive end before
  the kill, the call is still running at the shutdown, the drip's last
  successful send is within 500 ms of the kill, and the server sees the
  connection closed after the kill and within 1,000 ms of it.
- **Upstream contracts.** OpenAI embeddings API as documented (named, not
  proved), including the unit length of its embeddings (the interface verifies
  the norm instead of assuming it); `req_llm` translation and
  provider-callback API; `llm_db`
  model metadata; Req response and error steps and
  `Req.Request.halt/2`.
- Telemetry `planned`: no Elzoo event; because every response is halted, the
  `req_llm` response-side events are not emitted. Config `supported`
  (construction only). Control `not_applicable`.

## Changes

- **2026-12-14 (breaking; entry added 2026-12-24):** `total_tokens` is
  compared with `prompt_tokens` by strict equality. **What breaks:** a usage
  object whose `total_tokens` is a JSON float equal in value to an integer
  `prompt_tokens` (`5.0` beside `5`) now reports the input count as
  `:unknown`; before, it reported the integer. The documented format carries
  integers, so a conforming response is unaffected. **To move:** nothing for
  a conforming provider; a caller that saw a count for such a response must
  accept `:unknown`.

- **2026-12-10 (breaking; entry added 2026-12-24):** the response body is
  collected under a fixed bound of 268,435,456 bytes (256 MiB) of wire bytes.
  **What breaks:** a response above the bound, whatever its status, is now
  `malformed_response` (unknown) and the transfer stops there; before, the
  whole body was read and decoded. **To move:** nothing for responses within
  the bound; the bound is not configurable.

- ELZ-479 (#1114, non-breaking): the provider is now tested against the
  interface's total deadline, which starts stopping the call (the kit's
  deadline scenario and a loopback drip). The code is unchanged. Take this revision together with the
  `integration/ai-embedding` revision from ELZ-478 or later.

- ELZ-416 (2026-11-26): the Contract names req_llm 1.31 instead of 1.30
  (`mix.lock`: req_llm 1.31.0, llm_db 2026.11.6). Catalogue change for the two
  models this Piece admits, `text-embedding-3-small` and
  `text-embedding-3-large`: only their cost and pricing sources change, which
  the Piece does not read; both resolve as before. The code is unchanged and the
  Piece's tests pass on the new lock. A consumer moves its lock to req_llm
  1.31.0 and llm_db 2026.11.6 with this revision. No API change.

- **2026-12-24 (breaking)** Parsing a successful response now counts toward
  `total_timeout_ms`. Allow time for JSON parsing when setting this budget.
  Direct users of `call/2` now get a parsed object or `nil` in the successful
  HTTP exchange's `body` field. Pass the exchange to `decode/2` unchanged.
