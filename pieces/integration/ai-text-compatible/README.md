# integration/ai-text-compatible

An OpenAI-compatible Chat Completions provider of `integration/ai-text`
(`Elzoo.AiText.Compatible`, implementing `Elzoo.AiText.Provider`), for one HTTPS
base URL per endpoint that the host or a tenant gives (a self-hosted or
regional model), through `req_llm` (Apache-2.0; adopted, not copied).
Apache-2.0.

Because the base URL may be a tenant's, it is admitted through
`integration/egress-policy` when the endpoint is built, and every call reaches
only the checked addresses through a host transport Need that pins them, as
`integration/webhook-out` does. Each model's features come from a table that
the host declares.

## Endpoint

`Elzoo.AiText.Compatible.endpoint(opts)` builds the `provider_config` term of
`Elzoo.AiText.configure/1`. `opts` is a keyword list with exactly these keys:

| Option | Value |
| --- | --- |
| `base_url` | an `https` URL of 1..2,048 bytes with no userinfo, query or fragment |
| `policy` | an `Elzoo.EgressPolicy.policy/1` value |
| `resolver` | the `integration/egress-policy` resolver Need |
| `transport` | one-arity Need given `%{host, port, addresses}`, returning `{:ok, req_options}` |
| `models` | 1..64 maps `%{id, features}`: `id` of 1..256 bytes of UTF-8 with no control character (no `\p{Cc}`: C0, DEL or C1), unique; `features` a list of members of `[:tools, :structured_output, :stop_sequences, :sampling, :image_input]` |

This Piece checks the shape first: another scheme, userinfo, a query (also an
empty one), a fragment, a URL over 2,048 bytes, a missing, extra or repeated
key, or a bad model table is `{:error, :invalid}` with no resolver call. Then it
calls `Elzoo.EgressPolicy.resolve/3` once: a refusal is `{:error, {:egress,
reason}}` with the policy's reason (`:host` for an IP literal, `:not_allowed`,
`:port`, `:dns_failed`, `:unavailable`, `:non_public_address`, `:malformed`).
On success it returns `{:ok, endpoint}`, which holds the base URL, the checked
host, port and addresses, the transport Need and the model table. The resolver
is not kept. `inspect` of the endpoint shows no Need.

The addresses are fixed for the endpoint's lifetime: they are checked when the
endpoint is built, not per call. A host that needs new addresses builds a new
endpoint and a new Config.

The host also lists each model in the interface Config's `models` allowlist;
the two lists are separate.

## Needs

- **The API key**, as the interface's injected credential Need (a zero-arity
  function returning `{:ok, key}`), passed only as `api_key:` and sent only in
  the `authorization: Bearer` header. This Piece does not call
  `integration/secrets`; the host wires the Need. `req_llm`'s application
  configuration and environment fallbacks for a key are not reached, because a
  key is always passed.
- **The resolver Need** of `integration/egress-policy`, called once by
  `endpoint/1`.
- **The transport Need**: the host's pinning of the checked addresses
  (production `connect_options` or the host's own `finch` pool, or a `Req.Test`
  plug in tests), as in `integration/webhook-out`. The host connects only to the
  given `addresses`, and uses the original hostname for SNI and verification,
  and the original authority including any nondefault port for `Host`. This Piece
  checks only that the answer is a keyword list that Req accepts: an answer
  with no connection options (for example `{:ok, []}`) is not pinned, and Req
  then connects through its default pool after its own DNS lookup. The Piece
  cannot detect that; the pinning is the host's.

  `connect_options: [hostname: host]` alone does not pin either. It sets the
  name used for TLS SNI and certificate verification; the connection target
  still comes from the request URL, which carries the endpoint's hostname, so
  Finch resolves that name through DNS again at connect time and the answer
  need not be one of the checked `addresses`. A host `finch` pool by itself
  changes the pool, not the target. Unlike `integration/webhook-out`, this
  Piece does not rewrite the URL to a pinned address and does not set the
  `Host` header: it merges the Need's options as given. What the host must do:
  - return options under which the connection target is one of `addresses`.
    With Req's Finch transport that is a `base_url` whose host is one of the
    addresses, with the given `port` and the base path of the endpoint (the
    Need receives only `host`, `port` and `addresses`, so the host supplies
    the path from its own base URL; the Need's `base_url` replaces the
    endpoint's), together with `connect_options: [hostname: host]` so that TLS
    still verifies the certificate for `host`, and a `host` header carrying
    the original authority: `host`, or `host:port` for a nondefault port. An
    `adapter` of the host's that connects only to those addresses is the
    other way;
  - test its own transport Need against a listener, and show that the
    connection goes to a given address and not to a fresh lookup of `host`.
    This Piece's tests do not show that: the `connect_options` test uses the
    hostname-only form with a recording adapter and shows only that the option
    reaches the request.
- **`config :req_llm, load_dotenv: false`** in every consumer's configuration,
  declared in `install_configuration` (`piece.json`), as for
  `integration/ai-text-openai`: without it `req_llm` loads a `.env` file from
  the working directory when it starts under Mix. The copier merges no
  configuration; each consumer merges the line itself.
- `plug` is used by this Piece's tests only.

## What the Piece owns and what it adopts

`req_llm` encodes the Chat Completions body (messages, image parts as `data:`
URLs, function tools, `tool_choice`, `stop`, `temperature`, `top_p`,
`max_tokens`, `response_format`) and sets the `authorization` header, through
its documented provider-callback API: `ReqLLM.Providers.LMStudio.prepare_request(:chat,
...)` with the model `%{provider: :lmstudio, id: id}`, then `Req.request/1`.

This Piece uses `ReqLLM.Providers.LMStudio`, not `ReqLLM.Providers.VLLM`
(amended in the Contract by coordinator decision, 2026-11-24), because in the
`req_llm` release pinned at that decision the vLLM provider declares no provider option, so it refuses `response_format` (both under `provider_options` and as a top-level
option, checked by a probe), and structured output could not be sent. The LM
Studio provider is `req_llm`'s other OpenAI-compatible Chat Completions provider
with the same default encoding (`ReqLLM.Provider.Defaults`), the same `POST
<base_url>/chat/completions` and bearer header, and a declared `response_format`
provider option. Its own additions (`ttl`, `repeat_penalty`, `reasoning_effort`)
are sent only when set, and this Piece never sets them.

This Piece owns the endpoint and its egress decision, the per-model feature
table, the translation of the neutral request (and its refusals), the
connection options, the response decoding from the documented Chat Completions
format, the usage translation, the failure mapping and the stubs.

### Connection options

`call/2` first calls the transport Need with the endpoint's `%{host, port,
addresses}`. A Need that returns an error, raises, throws or exits, or answers
with anything but `{:ok, keyword}`, is `{:transport, :unavailable}` before any
byte; so is an answer that Req refuses as an option. Then it prepares the
request and:

1. drops `req_llm`'s own `finch` option (`Req.Request.drop_options/2`), so the
   transport Need's options are the only connection options (Req refuses
   `connect_options` beside a `finch` option);
2. merges the transport Need's options;
3. merges `retry: false`, `redirect: false` and the interface's receive timeout
   (Req's per-wait inactivity bound; the interface runs the call through
   `runtime/bounded-call`, the first run with `timeout_ms` =
   `total_timeout_ms` and, after a named supervisor's `:not_started`, a plain
   run with the time left, which after the deadline never starts the call: the
   stop begins at the run's deadline, an answer or crash of the call that
   reaches the guard before its process is ended wins, including one queued
   behind the stop, and otherwise the call is `unknown{timeout}` and its
   process is ended (ELZ-507 P4); each run's process is down before that run
   returns (ELZ-507 P6), and each `runtime/bounded-call` run returns within its
   own deadline plus its second bound of 5,000 ms (ELZ-507 P6a), whatever the
   supervisor does, within ELZ-507's Limits; the `integration/ai-text` README
   gives the return time of the call part of the send and those Limits) last,
   and never sets `connect_options` (`Req.merge/2` would replace the
   host's as a whole). A keyword `finch` option from the host keeps its pool
   name and settings but loses its own `receive_timeout`: Req merges that
   one after the top-level timeout (`Req.Finch.build/1`), so it would override
   the interface's. Every `finch` entry is rewritten in place, so a repeated key keeps
   `Req.merge/2`'s last-wins order.

`max_retries: 0` is passed to `req_llm`. One Elzoo response step, prepended so
it runs before every Req and `req_llm` response step, copies the status, the
`x-request-id` and `retry-after` headers (bounded, printable) and the raw body,
then halts every response; one Elzoo error step halts a transport exception
unchanged. So exactly one exchange happens, no redirect is followed and no retry
happens. The body is bounded while it is received (`Elzoo.Http.BoundedBody` of `integration/http`) to 4
MiB of wire bytes, as in
`integration/ai-text-openai`: the chunk that crosses the bound halts the
transfer and the received body is dropped, so a larger response of any status
(also a 429 or 503) is `unknown{malformed_response}`, never classified by
status.

`call/2` cannot report an attested no-send to the interface: a
`{:transport, :unavailable}` from the transport Need is classified `transport`
(unknown) by `integration/ai-text`, as every transport result is.

## Capabilities and translation

`capabilities/0`: features `[:tools, :structured_output, :stop_sequences,
:sampling, :image_input]` (what this Piece can translate), provider
`"openai-compatible"`, wire surface `"chat_completions"`, no reasoning levels,
no cache TTLs, convention `input_includes_cached: true` and no provider
options. The interface refuses reasoning and a cache hint before this Piece is
called.

`translate(request, endpoint)`, pure, in order:

- a value that is not an endpoint is `invalid_request`;
- a model not in the endpoint's table is `invalid_request`;
- a request that needs a feature the table does not declare for its model is
  `unsupported_feature`: tools (offered tools, or replayed assistant tool calls
  or tool results), an output schema, image parts, stop sequences or sampling;
- a tool result with `is_error: true` is `unsupported_feature`: the Chat
  Completions tool message has no error member, and the flag is never dropped;
- more than 4 stop sequences is `invalid_request`: the reference documents at
  most 4 (the interface allows 16).

Then the body: `max_output_tokens` as `max_tokens`; system and user text as
messages; a user message with parts as its parts in order, each image as an
`image_url` part with a `data:<media type>;base64,<data>` URL; assistant text
and earlier tool calls replayed; a tool result as a `tool` message; tools as
function tools whose callback refuses to run; tool choice `auto`, `none`, `any`
as `required`, a named tool as `{"type": "function", "function": {"name":
...}}`; stop sequences as `stop`; sampling as `temperature` and `top_p`
(floats); an output schema as `response_format` `json_schema` with `strict:
false` and the caller's schema unchanged (the interface validates the reply).

## Response and failure mapping

A 2xx is decoded only as a `chat.completion` object with an `id`, a `model` and
exactly one choice with a string `finish_reason` and a `message` whose `role` is
`assistant` and which has the `content` key (null allowed); `content` and
`refusal` are each a string or null, and `tool_calls` are `function` calls with
an `id`, a `name` and an `arguments` string (passed on raw for the interface to
mark malformed). Anything else is `unknown{malformed_response}`. Finish: a
refusal → `refusal` (its text is the content, after any content text, as
`integration/ai-text-openai` joins its text and refusal parts; neither is
dropped), `stop`, `length`, `tool_calls`,
`content_filter` as named, another reason → `{:other, reason}`.

Statuses, the table of `integration/ai-text-openai`: 400
`provider_invalid_request`; 401 `authentication_failed`; 403
`permission_denied`; 404 `not_found`; 413 `provider_too_large`; 429
`throttled`; 503 `overloaded` (each with a `Retry-After` in seconds when
present, 0..86,400); 504 `provider_timeout`; every other status
`provider_error`; transport timeout `timeout`; other transport failures
`transport`.

## Usage

From the documented `usage` object (`CompletionUsage`), whose
`prompt_tokens_details.cached_tokens` are "cached tokens present in the prompt",
so `input_includes_cached: true`:

| Core value | Field |
| --- | --- |
| input | `usage.prompt_tokens` |
| `cache_read_tokens` | `usage.prompt_tokens_details.cached_tokens` |
| cache write `provider_default` | `usage.prompt_tokens_details.cache_write_tokens` |
| `output_tokens` | `usage.completion_tokens` |
| `reasoning_tokens` | `usage.completion_tokens_details.reasoning_tokens` |

An absent field is `:unknown`, never zero, so `input_uncached_tokens` is
`:unknown` unless the endpoint reports both cache fields. No usage object gives
source `:unknown`. `total_tokens` is not used.

## Grounding and limits

- **Stub evidence only.** Every scenario runs against an in-process function
  plug (or a recording Req adapter) that the transport Need returns, with a
  resolver double; four tests use a disposable loopback socket on 127.0.0.1 (the
  receive-bound test, and the three deadline tests, whose transport Need runs
  real Finch to it); no live call, no real key. The endpoint's actual
  behaviour is the host's or tenant's: the stubs show conformance to the
  documented Chat Completions shape only. A compatible endpoint may differ from
  it.
- **Type check.** `test/fixtures/openai/chat_completions_request.schema.json`
  is hand-derived from `CreateChatCompletionRequest` of OpenAI's OpenAPI
  document (`openai/openai-openapi` `openapi.json`, commit
  `59f5565459caae84f43c49a738248cf2b268a70f`, fetched 2026-11-24, source
  SHA-256 `287f2cbf81b668735c56853b5e2ec40048c8912bead00ac8118190fae9716392`,
  MIT, Copyright (c) OpenAI), closed to the documented members this Piece may
  send. Every captured request validates against it; listed negative controls
  are rejected by it.
- **Tests** (`test/elzoo/ai_text_compatible_test.exs`): the interface's
  conformance kit and image scenario; per-model feature refusals with no
  request and the declaring model sending; a model outside the table; the
  endpoint's egress reasons and shape refusals with the resolver call count; the
  64/65-model, 2,048/2,049-byte bounds; the transport Need's argument, its
  failures with no request, and the `connect_options` case without `finch`; 4
  stop sequences sent and 5 refused, a tool-result error flag refused, with no
  request; each status, a timeout and malformed bodies with one request each; a
  body over 4 MiB stopped while received for a 200, 400, 429 and 503, with one
  request each, and a live chunked transfer stopped by Req/Finch on a
  disposable loopback socket; replayed tool
  history refused for a model without tools; the output schema and tools on
  the wire; a host `finch` pool's own `receive_timeout` removed; malformed
  messages (empty, no `content`, not `assistant`); usage fields; redaction.
  The interface's total deadline (#1114's reproduction, through the owner
  path, `total_timeout_ms` 2,000): the endpoint keeps its `https` base URL and
  resolver double, and the transport Need returns an `adapter` that sends the
  request over real Finch (`Req.Finch.run/1`) to a loopback socket at the same
  path. A sink stamps each delivery's time, and the test waits for it at most
  3,000 ms after `:dispatch`. The server reports the request of every
  connection it accepts, so a second request on any connection is counted,
  and the first client close it sees with its time and the body bytes it had
  sent. Every case requires exactly one request, the delivery 2,000 to
  3,000 ms after `:dispatch`, and the body still dripping up to the deadline.
  - Kit deadline scenario: one body byte every 250 ms and
    `receive_timeout_ms` 600,000, far above the total, so in this fixture
    Req's inactivity timeout cannot beat the configured total. The result is `unknown{timeout}` with one request,
    delivered 2,000 to 3,000 ms after `:dispatch`, after the body kept dripping
    up to the deadline. The server saw the client close at or after the
    deadline and within 1,000 ms of the delivery. `check_deadline/4` returns
    `:ok`.
  - The issue's shape: 20 chunks 400 ms apart with `receive_timeout_ms` 1,000.
    The result is `unknown{timeout}` 2,000 to 3,000 ms after `:dispatch`, not
    after about 8,000 ms, with the same close observation.
  - Host pool: the transport Need also returns `finch: [name: pool]` for a
    Finch pool of one connection that the test starts. Finch's
    `[:finch, :queue, :stop]` event shows the stalled request checked out of
    that pool and of no other. The shared checks and the kit check pass as
    above. A follow-up
    request to the same server through that pool, with `pool_timeout` 1,000,
    then gets the one slot, so the stalled call kept no slot of the host's
    pool. The follow-up starts after the request count is taken.

  The three run in one launch with `--repeat-until-failure 10`. Negative
  controls under temporary edits:
  - skipping the table's feature check sends a request;
  - keeping `req_llm`'s `finch` option fails the `connect_options` case;
  - running `call/2` directly in `integration/ai-text`'s send task (no bound)
    gives no delivery within the 3,000 ms wait in all three cases;
  - the same plus a 100 ms Req receive timeout gives an early
    `unknown{timeout}` (111 to 240 ms) that all three cases refuse;
  - dropping the host's `finch` option after the transport Need's options
    fails the host-pool case on the pool's checkout;
  - a second HTTP request sent 100 ms into the call fails the first two
    cases on the request count, and the host-pool case on a second checkout
    of its one-slot pool, where the duplicate waits for the slot;
  - a server that sends one body byte and then only waits for the close fails
    all three cases on the bytes sent up to the deadline.
- **Upstream.** `req_llm` Chat Completions encoding through the LM
  Studio provider and its documented provider-callback API; Req steps,
  `Req.Request.drop_options/2`, `Req.merge/2` option validation and the `:plug`
  and `:adapter` test transports.
- The address pinning is the host's transport Need; the resolver, the policy and
  the model table are the host's. Addresses are checked when the endpoint is
  built, not per call. No successful public connect is shown; the `finch`
  removal is shown by a recording adapter, not through Finch.
- `integration/ai-text` reads the image artifacts before `translate/2`, so a
  per-model refusal of image input comes after those reads.
- The provider name `openai-compatible` is the same for every endpoint, so an
  outcome's provenance does not tell two endpoints apart; a host that routes
  between endpoints names each by its route candidate.
- Not supplied: per-endpoint quirks as declared options, reasoning and cache
  hints per declared model, streaming, a refresh of the checked addresses inside
  one endpoint.
- Telemetry `planned`: no Elzoo event; `req_llm` may emit its request start
  event. Config `supported` (construction only). Control `not_applicable`.

## Changes

- **2026-12-15:** `decode/2` now guards non-2xx responses with `when is_integer(status)` and adds a catch-all returning `{:failure, :malformed_response}` instead of raising `CaseClauseError` on non-integer `status` values (#1737, #1757).

- ELZ-475 (#1114, non-breaking): when a call to a dripping or stalled endpoint
  reaches the interface's `total_timeout_ms`, its stop begins there (ELZ-507
  P4; the per-run return time and the other limits, named fallback and
  distribution backpressure among them, are in the `integration/ai-text`
  README), and that is evidenced here (the issue's
  reproduction through the owner path over real Finch, the kit's deadline
  scenario and a host Finch pool). No behavior of this Piece changes; the code
  is unchanged. Take this revision together with the `integration/ai-text`
  revision from ELZ-473 or later.

- ELZ-416 (2026-11-26): the Contract names req_llm 1.31 instead of 1.30
  (`mix.lock`: req_llm 1.31.0). The Piece builds its LM Studio model from the
  endpoint declaration and reads no llm_db record: a model built that way
  carries no llm_db metadata (its input modalities stay unset even for an id
  that llm_db lists). llm_db 2026.11.6 changes two LM Studio records (an output
  limit and a family label); neither reaches this Piece. The code is unchanged
  and the Piece's tests pass on the new lock. A consumer moves its lock to
  req_llm 1.31.0 with this revision. No API change.
