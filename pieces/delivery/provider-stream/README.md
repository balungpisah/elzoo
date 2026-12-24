# delivery/provider-stream

The partial output of one Anthropic Messages call, partial tool-call arguments
included, offered to one local sink one acknowledged frame at a time, with one
result assembled inside a declared byte bound. Namespace `Elzoo.ProviderStream`.
The complete Contract is [ELZ-143](https://github.com/balungpisah/elzoo/issues/307).
Ready `delivery/data-stream` stays text-only, with its ID and Contract unchanged.

## Use

```elixir
Elzoo.ProviderStream.run(payload, sink, settings)
```

`run/3` makes at most one POST and returns when the call has ended. It blocks
the calling process. `run/3` runs in a process that is never linked to the
caller (`runtime/bounded-call`), and each sink call runs through
`runtime/bounded-call`. One scope process per call owns the HTTP worker and
every sink: they run only as its children, started through it. The scope ends
a requester's children when that requester ends (the exchange process for the
HTTP worker, the sink call's process for a sink), and on the caller's death or
when `run/3` is about to return it refuses any later child, kills every child,
waits up to 5,000 ms for their exits, and exits. The scope tells
`run/3`'s process each child's pid before that child runs anything. That is one
small message per sink call (one per offered frame), held in `run/3`'s mailbox
until `run/3` takes them all just before it returns, so a long stream holds as
many until then; none is left after the return. A start whose requester has
ended (a sink call stopped at its acknowledgement bound while its start was
queued) is refused, and a child, after its go, links itself to its requester
and runs only if that requester is alive. So a sink never runs for a frame the
loop has stopped waiting for, and a child that does not trap exits ends with
its requester at once. A child that traps exits survives that link's signal:
if its requester ends after the child's check, it runs until the scope handles
the requester's end and kills it (one step of the scope under ordinary
scheduling), and at the latest until `run/3` kills every child before it
returns. `run/3`
returns only after the scope is gone (a scope that has not ended 1,000 ms after
that bound is killed) and after it has itself killed every child it was told
of, which a child that traps exits cannot resist, and seen each end within
5,000 ms. So the HTTP worker and every sink are dead before it returns, on every path,
also after the exchange process crashed and when the credentials Need set
`trap_exit`. No reply, `:DOWN` or `:EXIT` message is left in the caller. The
Limits of `runtime/bounded-call` apply to both calls.

**Settings**, a keyword list; an unknown, missing or duplicate key, or a sink
that is not a function of one argument, gives `{:error, :configuration}` and
sends nothing:

| Key | Meaning |
| --- | --- |
| `credentials` | required; a zero-arity function returning `{:ok, key}`, 1..1,024 printable ASCII bytes, sent only as `x-api-key` |
| `models` | required; 1..16 distinct model texts the host allows; each must accept `thinking: disabled` |
| `max_result_bytes` | required, 1..1,048,576, no default |
| `total_timeout_ms` | 1..300,000, default 60,000: the whole call |
| `receive_timeout_ms` | 1..min(30,000, total), default 5,000: socket inactivity |
| `ack_timeout_ms` | 1..min(10,000, total), default 1,000: one sink answer |

These are construction settings of one call; there is no hot update. The
endpoint is fixed (`https://api.anthropic.com/v1/messages`, HTTP/1, no retry,
no redirect) through the reused `Transport` of `delivery/data-stream`. A
private four-argument entry adds a loopback origin for tests only.

**Request.** `payload` is the bytes of one `elzoo/ai-text-request` version 1,
decoded with `Elzoo.AiText.Request.decode/1`. Refused before the credential is
read: the decoder's `:invalid_request`, `:too_large` and `:unsupported_feature`;
`:unsupported_feature` for an output schema, sampling, a reasoning level other
than none, a cache hint, stop sequences, provider options, a user message with
`parts` (image input), or a system message after a message of another role; `:invalid_request` for a model outside
`models` and for an assistant message with empty text and no tool call. The
POST body carries `model`, `max_tokens`, `stream: true`,
`thinking: {"type": "disabled"}`, `system` text blocks, `messages` (a run of
tool results becomes one user message of `tool_result` blocks) and, with tools,
`tools` and `tool_choice`.

**Sink.** `sink` is called with one `%Elzoo.ProviderStream.Frame{callback_ref,
seq, chunk}` at a time and returns `{:ack, frame.callback_ref, frame.seq}`,
`{:cancel, :caller_cancelled}` or `{:error, :disconnected}`. Each other return
or an exception is `:sink_failed`, and so is a sink whose process ends (a kill
included), at once. `seq` starts at 0 and advances on offer.
`chunk` is `%{seq, kind, payload}`:

- `:text_delta`, payload a text, and `:tool_delta`, payload `%{index, delta}`
  with a delta that is not empty: valid `Elzoo.AiModel.StreamChunk` values.
- `:tool_start`, payload `%{index, id, name}`: a shape this Piece owns,
  which `Elzoo.ProviderStream.Chunk.validate/1` describes (the Piece builds the
  frame in that shape and does not call the validator). `StreamChunk` is unchanged
  and does not accept it. The start of a call is acknowledged before its first
  delta is offered.

A frame is partial output and data only. A tool call is usable only from a
complete result.

## Result

```elixir
{:complete, %{content: text, tool_calls: [%{id: id, name: name, arguments_json: json}],
              finish: finish, usage: usage, provenance: provenance}}
{:incomplete, reason}
{:refused, reason}
{:refused, reason, %{status: status, error_type: error_type}}
```

`:complete` needs a valid `message_stop`, an HTTP worker that ended normally
with it, and an acknowledgement of each frame. `arguments_json` is the deltas
joined, or `{}` when there were none, and decodes to a JSON object. `finish`
is the mapping of `Elzoo.AiText.Anthropic`. `usage` is an `Elzoo.AiModel.Usage`
(`input_includes_cached: false`, `:provider_reported`; the last report naming a
counter counts, an unnamed counter is `:unknown`). `provenance` is an
`Elzoo.AiModel.Provenance` with `provider_piece: "delivery/provider-stream"`.

The byte bound: the bytes of `content` plus the `id`, `name` and
`arguments_json` of each call stay at most `max_result_bytes`. It is checked
when a delta is accepted, before its frame is offered. A delta that would pass
it is not offered: the HTTP worker is killed and the result is
`{:incomplete, :result_limit}`. The Piece refuses to hold the result; the
provider did the work.

`:incomplete` means sent or possibly sent: output partial, charges unknown, no
tool call. Reasons: `:missing_completion`, `:transport`, `:timeout`,
`:provider_timeout`, `:provider_error`, `:stream_error`, `:malformed_response`,
`:unsupported_response`, `:receive_limit`, `:block_limit`, `:event_limit`,
`:result_limit`, `:sink_timeout`, `:sink_failed`, `:caller_cancelled`,
`:disconnected`, `:adapter_error`. Each reason is a fixed atom.

`:refused` has two forms. `{:refused, reason}` means not sent: the request
reasons and `:credentials_unavailable`. `{:refused, reason, %{status: status,
error_type: error_type}}` means the provider answered with one of nine
statuses (400, 401, 402, 403, 404, 409, 413, 429, 529) before any stream:
`status` is that integer and `error_type` is the `error.type` member of the
JSON error body, or `nil`. No frame was offered. The error body is read up to
16,384 bytes inside the call's deadline; its message text and raw bytes are
never returned or logged. `error_type` is kept only when it is a string of 1
to 64 bytes matching `[a-z][a-z0-9_]*`; a body that is missing, slow, cut,
larger than the limit, not JSON, labelled with a content encoding other than
`identity`, or without such a member gives `nil`, and
the refusal stands with its status. `error_type` is the provider's word, not
checked against the status. Any other non-200 status stays
`{:incomplete, reason}` with no detail, and an `error` event after the stream
began is `{:incomplete, :stream_error}`: a failure after the start never has
the refused form.

## Protocol and flow

Each raw block from the reused `Framer` (at most 65,536 bytes, at most 65,536
blocks; total received at most 4,194,304 bytes plus one chunk) holds at most
one event. It is parsed with `ServerSentEvents.Parser.parse/1` and its data
decoded with Jason. The Piece reads only the members of the Contract, checks
their types and ignores each other member, each other event type and comment
blocks: Anthropic's "API versions" page says that values may be added to the
output and new streaming event types may appear. A missing or mistyped member
or an event out of order is `:malformed_response`; another block or delta type
is `:unsupported_response`; an `error` event after status 200 is
`:stream_error`.

At most one frame is unacknowledged. While it is, the HTTP worker waits inside
its body callback: nothing more is read from the socket or decoded. When
`ack_timeout_ms` passes, the workers are killed, the local HTTP request closes
and the result is `{:incomplete, :sink_timeout}`. A sink that cancels,
disconnects or fails closes the request the same way, and so does the end of
`total_timeout_ms`. No remote cancellation is claimed: provider work and
charges after the close are unknown.

The total deadline bounds each wait of the call. It is not compared once more when the stream ends: a block or the end of the stream that the call has already received when `total_timeout_ms` ends is still handled, so a call can return `complete`, or another fixed result, shortly after the deadline. Nothing waits for the peer or for the sink after the deadline.

## Needs

The caller holds the `delivery/effect-intent` custody of the call; `run/3` is
the one send of one admitted attempt. This Piece keeps no intent, call or
outcome record and cannot stop a caller that calls it twice; for that caller an
`:incomplete` result is an unknown outcome with no automatic retry. Other
Needs: a workspace API key from the injected `credentials`, TLS and network
egress, a host-chosen model that accepts `thinking: disabled`, and a trusted
sink. The host keeps the result and the usage.

Direct Pieces: `delivery/data-stream` (its private `Framer` and
`Transport.request/5`, `headers/2`, `endpoint/1`, unchanged),
`integration/ai-text` (`Request.decode/1`), `integration/ai-model`,
`runtime/bounded-call` (`run/2`). Direct
providers: Req, Finch, Jason, server_sent_events, Elixir, OTP.

## Evidence

- Test: `test/elzoo/provider_stream_test.exs`, the eight groups `text_only`,
  `tool_call_split`, `cut_in_tool_call`, `slow_consumer`, `result_over_bound`,
  `provider_error_mid_stream`, `equals_non_stream` and `direct_recording`, the
  group `refusal_detail` (each of the nine statuses with a hand-built error
  body, and the bodies that give `error_type: nil`), plus
  a table of protocol order and type rules. Finite loopback scenarios over real
  HTTP/1.1 on the recorded files and on bytes the test cuts or adds. The
  `error` event is hand-built in the documented format and labelled so.
- Monitored: the two recorded streams in `test/fixtures/openrouter-anthropic-stream/`
  were recorded on 2026-11-13 through OpenRouter's Anthropic-compatible
  endpoint, routed to Anthropic, for the model `claude-haiku-5-5`. They are
  observations of one model on one day, not a proof and not the provider's
  Contract. `PROVENANCE.md` there lists how the route was pinned, the members
  that Anthropic's streaming examples do not show, and each difference from a
  direct call. The `.message.json` files are the Message that Anthropic's
  TypeScript SDK built afterwards from those same bytes, not a second
  observation. `not-a-pair/` holds separate calls; no test uses it.
- Monitored: the one recorded stream in `test/fixtures/anthropic-direct-stream/`
  was recorded on 2026-11-13 from Anthropic's own endpoint, in one call, for
  the model `claude-haiku-5-5`. It shows a text answer only: eight events, one
  of them a `ping`, two text deltas, and spaces before the last brace of six
  `data:` lines. `direct_recording` replays it whole, in pieces of 97 bytes and
  in pieces of 1 byte. It does not show another model, a second call, a tool
  call, thinking, an `error` event, a cut stream or HTTP/1.1 on the live
  endpoint: the live response came over HTTP/2. It is an observation of one
  model on one day, not a proof and not the provider's Contract.
  `PROVENANCE.md` there lists the request, the members and the form. The Piece
  did not build the recorded request body.
- Upstream: Req builds the request through the reused `Transport`. Finch
  runs `stream_while/5` synchronously, reporting status and headers
  before data. This assumes the pinned Req pool naming and supervisor internals.
  Recheck these and the Finch callback contract when updating dependencies.
  The request skips Req's request steps, so Mint supplies the default user
  agent and the loopback seam does not auto-select IPv6 for literal addresses.
  The Piece uses server_sent_events
  on each raw block; Anthropic's
  [Streaming messages](https://platform.claude.com/docs/en/build-with-claude/streaming),
  [Claude API errors](https://platform.claude.com/docs/en/api/errors) and
  [API versions](https://platform.claude.com/docs/en/api/versioning) pages,
  read 2026-11-13.
- Cure law: none; tests only.

## Telemetry, Config, Control

Telemetry is planned: no Elzoo event. Finch emits its own upstream
telemetry, including transport request metadata; a host that installs handlers
must redact it. Config is the settings above, for the construction of one call.
Control is the sink's return: cancel or disconnect closes the local request.

## Limits

One provider and one wire surface. Two of the three recorded streams came
through OpenRouter. The third came from Anthropic's own endpoint: one text
answer of one model on one day, with one `ping`, received over HTTP/2. So no
test shows, from Anthropic's own endpoint, another model, a second call, a tool
call, thinking, an `error` event or a cut stream, and no test shows HTTP/1.1,
the transport of this Piece, on the live endpoint. No thinking blocks,
structured output, cache hint, stop sequences or server tools. No claim about
memory beyond the retained raw block, the current receive chunk and the
assembled result. Tool arguments are not checked against the tool's schema;
`integration/ai-text` owns that check. No remote cancellation, retry, replay,
delivery durability or billing claim. Reading stops at `message_stop`, as in
`delivery/data-stream`: bytes after it in the same receive chunk are not read,
so they do not change a `:complete` result.

## Changes

- **2026-12-03 (breaking)**. A sink process that exits without replying,
  including one killed during a call, now returns
  `{:incomplete, :sink_failed}` immediately instead of waiting for
  `{:incomplete, :sink_timeout}`. Handle both reasons and include
  `runtime/bounded-call` when updating a manual copy. The call now runs
  without linking the exchange to the caller.

- **2026-12-24 (breaking):** a call the provider answers with one of the nine
  refusing statuses now returns `{:refused, reason, %{status: status,
  error_type: error_type}}` instead of `{:refused, reason}`. Before, the
  status was dropped and the error body was not read, so a caller could not
  tell which status refused the call. `{:refused, reason}` remains for a
  request that was not sent. The reasons are unchanged.
  **To move:** a match on `{:refused, reason}` that must cover a provider
  refusal adds a clause for the three-element form, for example
  `{:refused, reason, %{status: _, error_type: _}}`. A match on the reason
  alone for the request reasons and `:credentials_unavailable` needs no
  change.
