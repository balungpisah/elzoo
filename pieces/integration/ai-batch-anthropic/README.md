# integration/ai-batch-anthropic

The Anthropic Message Batches provider of `integration/ai-batch`
(`Elzoo.AiBatch.Anthropic`, implementing `Elzoo.AiBatch.Provider`): a thin own
Adapter on the pinned Req, because `req_llm` has no batch client.
Item bodies reuse `integration/ai-text-anthropic` so a batched item means what the
same synchronous call means. Apache-2.0.

## Endpoints (anthropic-version 2026-10-21)

- Create: `POST /v1/messages/batches` with `{"requests": [{"custom_id", "params"}]}`.
- Status: `GET /v1/messages/batches/{id}` (documented idempotent).
- Results: `GET /v1/messages/batches/{id}/results`, a streamed `.jsonl` file, one
  `{custom_id, result}` per line, not in request order.
- Cancel: `POST /v1/messages/batches/{id}/cancel`.

Caps: 100,000 requests and 256,000,000 bytes of create body (the guide's "256 MB"
read as decimal megabytes, the smaller reading).

## Item bodies

For each item: `Elzoo.AiText.Anthropic.translate/2` (the synchronous translation),
then `ReqLLM.Providers.Anthropic.prepare_request/4` with the options the
synchronous call passes (`max_retries: 0`, `anthropic_version`, `retry: false`) and
a fixed placeholder key, then `ReqLLM.Providers.Anthropic.encode_body/1`. The
encoded map becomes `params` after removing `"stream": false` (the batch guide
lists `stream` as unsupported in batches; any other value is refused). Nothing is
sent while preparing; the real key is never used for a body.

**API status and upstream risk.** In the pinned `req_llm`, `prepare_request/4` and
`encode_body/1` are documented `ReqLLM.Provider` callbacks (the README's "Advanced
Req Plugin API" and the "Adding a provider" guide; `COMPATIBILITY.md` protects
documented provider callbacks). The **location** of the encoded body, the
request's `:json` option, is not documented ("intermediate maps ... are not
contracts by themselves"). It is guarded by a drift test that compares item
`params` and headers for a fixed corpus with the pinned snapshot
`test/fixtures/anthropic/req-llm-item-bodies.json` and fails on any change.
The root `mix.exs` pins `{:req_llm, "== <pinned version>"}` (the version in
`registry/providers.json`, matching `mix.lock`), and the drift test guards future
lock updates.

**Batch-global headers.** `anthropic-version` is always the pin. The outer
`anthropic-beta` is the sorted union of the items' values, each of which must be
in the allowed set (`interleaved-thinking-2025-05-14`, `prompt-caching-2024-07-31`,
`tools-2024-05-16`, the values the pinned `req_llm` adds for reasoning, prompt
caching and tools). An item whose prepared request carries another beta, another
version or any other provider header is refused `unsupported_feature` before any
request. A beta enabled by one item is sent for the whole batch; that these values
are harmless for items that do not use the feature is an unverified assumption.

## Decoding and failure mapping

- Batch object: `in_progress` → `:running`, `canceling` → `:ending`, `ended` →
  `{:ended, %{succeeded, errored, cancelled, expired}}`; an ended batch still
  counting `processing`, an unknown status or a malformed object is
  `malformed_response`. Anthropic reports no job-level pending, expired, cancelled
  or failed state (such batches end with counts).
- Result lines: `succeeded` → the message decoded by
  `Elzoo.AiText.Anthropic.decode/2` and the interface's completion checks
  (provenance names this Piece and the `message_batches` surface); `errored` with
  `invalid_request_error` → `invalid_request`, other error types →
  `provider_error`; `canceled` → `:cancelled`; `expired` → `:expired`; any other
  line, and a blank line inside the stream, refuses the call `malformed_response`.
- An invalid provider term (an unknown key or a non-HTTPS base URL) refuses every
  operation before any request, never falling back to the default endpoint. Usage through
  `Elzoo.AiText.Anthropic.Usage.from_raw/1`; absent fields `:unknown`.
- Statuses on every endpoint by the synchronous provider's documented table (400,
  401, 403, 404, 413, 429 with `retry-after`, 529, 504 or `timeout_error`, 500 and
  others); 404 means an unknown or archived batch or results past retention.
  Transport timeout `timeout`, other transport failures `transport`.
  Even when the HTTP status is known, an interrupted error body counts as
  `transport` and a timeout while reading it counts as `timeout`.
  In either case the adapter drops the status, `retry_after` and the request ID.
- `orphans` is always `[]` (creation is a single request).
- The create body is prepared once at admission (`prepare/2` returns the exact
  body and `meta`, the outer beta value); `submit/2` sends the staged body
  unchanged and rechecks the staged beta value against the allowed set (sorted,
  deduplicated) before sending, sending nothing otherwise.
- Response bodies are read through a bounded collector (4 MiB, `Elzoo.Http.BoundedBody`
  of `integration/http`; error bodies of a results stream 64 KiB); results stream under the interface's page, line and scan bounds and stop
  as soon as the page is complete. Each page re-reads from the start (no
  provider paging).

## Needs

- **The Anthropic API key**, as the interface's injected credential Need, sent
  only as `x-api-key`; configuration and environment are never read.
- **`config :req_llm, load_dotenv: false`** (see "Install configuration"), because
  body construction goes through `req_llm`.
- Network egress to the Anthropic API.
- For tests only: `plug` (function plugs through Req's `:plug` option).

## Install configuration

Merge this line into the consuming application's configuration (for example
`config/config.exs`) before the `req_llm` application starts:

```elixir
config :req_llm, load_dotenv: false
```

The copier merges no configuration, so every consumer adds this line by hand; this
Piece's test asserts only that this section carries the exact line. The credential
invariant holds regardless: only the injected key is sent.

## Grounding and limits

- **Stub evidence only (R5).** Every scenario runs against an in-process function
  plug answering in Anthropic's documented formats; no live call, no real key. No
  claim about turnaround, the batch discount, billing of result types, retention,
  rate limits or live behaviour.
- **Type/contract check.** Every captured create request validates with `jsv`
  against `test/fixtures/anthropic/message-batch-create.schema.json`, hand-derived
  from "Create a Message Batch" (Body: `requests`, `custom_id`, `params`) and "Batch
  processing" (Batch limitations; the FAQ on supported features) fetched
  2026-11-09, with the Messages request members of ELZ-079's hand-derived schema
  (without `stream` and `speed`, `max_tokens` at least 1); plus the outer version
  and exact beta union, the injected key, unique `custom_id` and absent `stream`,
  `speed`, `fallbacks` and sampling fields. Not an official specification.
- **Tests** (`test/elzoo/ai_batch_anthropic_test.exs`), through the interface's
  conformance kit: submit accepted, lost and mapped statuses; beta union and
  refusal; the drift test; body equivalence with the synchronous call over the
  fixed corpus (claimed for that corpus only); body bounds; status sequence and
  errors; cancel acknowledged, lost and refused; streamed results with mixed
  types out of order, absent usage, errored types, malformed messages, unknown,
  duplicate and missing ids, contiguous pages, deep-cursor scan limit and line
  limit; redaction with ambient keys set; the Install configuration line; a source
  audit; and the kit's four deadline scenarios (`:submit_stall`, `:cancel_stall`,
  `:status_stall`, `:results_stall`) with `deadline_options/0`: a plug that
  records the request and sleeps in steps of `drip_interval_ms/0` for 20 s gives
  submit `{:unknown, :timeout, %{orphans: []}}`, cancel `{:unknown, :timeout}`
  and both reads `{:error, :timeout}`, each with one request, within 3,000 ms
  and with the plug's process dead (`check_deadline/4` returns `:ok`).
- **Bounds.** `receive_timeout_ms` is passed to Req as `receive_timeout`, the
  bound of one wait for socket data. The interface's `total_timeout_ms`
  (`integration/ai-batch`, ELZ-480) ends each call, the upload of the create
  body included: every callback calls `Req.request/1` synchronously in the
  process that the interface kills at the bound.
- **No socket case.** `provider_config/1` accepts only an `https://` base URL
  (or the test plug), so no loopback socket is reached and no test seam is
  added. The per-wait meaning of Req's `receive_timeout`, and the closing of the
  connection when the call's process is killed, are upstream Req and
  Finch behaviour, not tested here over a socket; the socket tests of the text
  providers of the same set of tasks show them for the same Req pipeline
  shape.
- **Upstream contracts.** Anthropic Message Batches semantics, limits, windows (24
  hours), retention (29 days), billing of result types and ordering as documented
  (named, not proved); `req_llm` callbacks; Req options and `into:` streaming.
- **Batch ids.** A batch id is sent as a path segment: only URL-safe id
  characters (`A-Z`, `a-z`, `0-9`, `_`, `-`), 1 byte up to the interface's one
  provider job id bound (`Elzoo.AiModel.Job.max_provider_job_id_bytes/0`, 256 bytes), the
  same bound that create answers are read with. Any other id is refused before a
  request (`provider_invalid_request`); a create answer naming one is
  `malformed_response`. Anthropic documents no length for batch ids; the bound is the
  interface's, not the provider's.
- Telemetry `planned`; Config `supported` (construction only); Control
  `not_applicable`.

## Changes

- **2026-12-15 (breaking):** `capabilities/0` now declares `max_line_bytes: 4_194_304` (aligned with `Elzoo.AiText.Anthropic.max_raw_bytes/0`) so `Elzoo.AiBatch.configure/1` refuses `max_line_bytes` values above 4 MiB instead of accepting lines that `Elzoo.AiText.Anthropic.decode/2` would later reject as `:malformed_response`. `piece.json` now also declares `install_configuration` directly (`config :req_llm, load_dotenv: false`) (#1737, #1757). **To move:** configure `max_line_bytes` at or below `4_194_304`.

- 2026-12-10: upgraded the pinned `req_llm` lock to `== 1.32.0` (matching
  `mix.lock`, keeping `llm_db 2026.11.6`). The drift test over the fixed corpus
  passes on `1.32.0`; item params and headers remain unchanged.

- ELZ-481 (#1114, non-breaking): the provider is now tested against the
  interface's total deadline (the kit's four deadline scenarios). The code is
  unchanged. Take this revision together with the `integration/ai-batch`
  revision from ELZ-480 or later.

- ELZ-416 (2026-11-26): the lock that the limit names moves from req_llm 1.30.0
  to 1.31.0 (`mix.exs` keeps `~> 1.30`). The drift test over the fixed corpus
  passes on 1.31.0: item params and headers equal the recorded 1.30.0 snapshot.
  Batch admission gives `AiText.check/2` no artifact Need, so an item with image
  parts is refused `unsupported_feature` before translation, for
  `claude-fable-5-2` as before: the newer catalogue's image input for that
  model reaches synchronous requests of `integration/ai-text-anthropic` only,
  and batch behavior does not change. The code is unchanged. A consumer moves
  its lock to req_llm 1.31.0 and llm_db 2026.11.6 with this revision. No API
  change.
