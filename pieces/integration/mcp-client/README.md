# integration/mcp-client

One MCP server over the Streamable HTTP transport, through `ex_mcp` (MIT), as a
`delivery/effect-intent` Adapter admitted from a `core/effect` declaration. Tool
discovery is inert, bounded, untrusted data; a tool is called only when the caller
hands over an execution request with its exact-action release reference, and at most
once per dispatch identity. The owner's first real MCP server is not named yet; the
evidence peer is an in-process loopback server (a README update will name the first
real server).

## Interface

- `use Elzoo.McpClient.Binding, id:, server:, endpoint:, network:, recovery_grace_ms:`
  fixes the server identity, the one allowlisted endpoint URL and its network policy
  (`:loopback` accepts only `127.0.0.1`, `localhost` and `::1`; `:private` and
  `:public` require `https`). All enter the intent key.
- Runtime endpoint mode: `Elzoo.McpClient.RuntimeBinding` is the one compiled binding
  that fixes no endpoint (its own `id`, provider account `"mcp:runtime"`, the same
  failure table and no-send attestations, and a fixed recovery grace of 60,000 ms).
  `configure/1` takes it only together with
  `runtime: %{server, endpoint, network, addresses}`; either one without the other is
  `{:error, :configuration}`. `server` is the 1..128-byte server text; `endpoint`
  follows the endpoint rule for `network`, which is `:public` (`https`, non-loopback
  host) or `:loopback` (evidence support only, not an egress policy); `addresses` are
  1..32 distinct `:inet` 4- or 8-tuples that the host checked. The transport gives
  ex_mcp a `:dns_resolver` that answers exactly those addresses for the endpoint host
  (compared after ASCII lowercasing) and `{:error, :nxdomain}` for any other host; DNS
  is never consulted. ex_mcp still checks the whole answer for the network and
  connects to its smallest address; an answer it refuses is `refused{target_refused}`
  before any byte. The `:public` option list is otherwise the build-time one.
  The intent identity is `[tenant, "mcp:runtime", "mcp-client-runtime", "tools/call",
  digest]` where `digest` is `"rt1:"` and the lowercase hex SHA-256 of
  `<<byte_size(server)::32, server, byte_size(endpoint)::32, endpoint,
  byte_size(ref)::32, ref>>` (always 68 bytes), so two runtime servers, or one server
  at two endpoints, never share an intent key. The build-time identity stays
  `[tenant, provider_account, id, operation, ref]`. `list_tools/1` reports the
  runtime `server`. Every runtime intent shares the one `RuntimeBinding` descriptor
  digest, so a runtime owner's Adapter context must be bound to its admission:
  `context(session, admission, recipient)` returns `{:ok, context}` only when the
  session's Config gives that admission's identity and intent key, and the Adapter
  sends only for a request with that key. A context bound to another admission, or a
  runtime context from `context/2`, is `unknown{adapter_error}` before any send. The
  `Context` struct is not opaque: the Adapter checks the key it carries, not that
  `context/3` built it, so host code that edits a context's session or key bypasses
  the pairing.
- `Elzoo.McpClient.configure/1` — `binding`, `tenant`, `credentials` (the credential
  Need: a zero-arity function returning `{:ok, bearer_token}`), `protocol_mode`
  (`:modern_only`, `:legacy_only`, `:prefer_modern`), `call_timeout_ms`,
  `handshake_timeout_ms`, `max_request_bytes`, `max_response_bytes`, `max_pages`,
  `max_tools`, `max_descriptor_bytes`, and `runtime` with `RuntimeBinding` only.
  Nothing else is accepted; no hot update.
- `connect(config, dynamic_supervisor)` / `close(session)` — starts a `:temporary`
  `Elzoo.McpClient.Ledger` child under the caller's `DynamicSupervisor` that owns and
  tears down `ExMCP.Client`. `Ledger` monitors the caller while the handshake is in
  flight (tearing down an abandoned handshake on caller exit) and demonitors the caller
  once the handshake succeeds; established sessions remain open until `close(session)`
  is called or the supervisor/client terminates.
- `list_tools(session)` — `{:ok, %{server, protocol_version, tools, truncated}}`; each
  descriptor is `%{"trust" => "untrusted", "name", "description", "input_schema",
  "annotations"}`. Annotations (`readOnlyHint` and others) and descriptions are
  carried, never read.
- `admission(config, declaration, snapshot)` — a `core/effect` declaration
  (untrusted; capability `integration/mcp-client`; operation `tools/call`; schema
  `elzoo/mcp-tool-call` v1; `idempotency_key`; `deadline_unix_ms`) whose payload is
  exactly `{"version": 1, "tool", "arguments", "release"}`. The release reference is
  shape-checked (1..256 of `[A-Za-z0-9._:/@-]`) and recorded in the declaration, never
  verified here. The caller's discovery snapshot may only narrow admission.
  The snapshot `input_schema` is untrusted server data: it is built and checked
  only by `Elzoo.PayloadSchema.Untrusted` from `core/payload-schema` (see
  "Snapshot schemas" below); JSV never runs in the caller's own process.
- `context(session, recipient)` — the EffectIntent Adapter context (build-time
  bindings); `context(session, admission, recipient)` — the context bound to one
  admission's intent key (required in runtime mode, accepted for either);
  `call_tool(session, admission, owner)` dispatches through the owner and returns the
  outcome.

### Snapshot schemas

`Elzoo.McpClient.Snapshot.check/3` builds the tool's snapshot `input_schema`
with `Elzoo.PayloadSchema.Untrusted.build/1` and checks the arguments with
`check/2` (JSV). Each step runs in a short-lived worker bounded by work,
not by load: 20,000,000 reductions and a 4,194,304-word heap, with a 30,000 ms
wall-clock backstop (`backstop_ms`) only for a starved worker. The admission
waits for that worker once for the build and once for the check. JSV build and
validation never run in the admission's own process; only this Piece's `$id`
scan and the dialect-keyword walk below run there, after `build/1` has bounded
the schema to 1,048,576 encoded bytes and 64 levels (a snapshot from discovery
is also within `max_descriptor_bytes`). The `$id` scan visits each value once. The
walk first gives every schema object an integer identifier and
turns every list into a tuple, in one pass; it then reaches a list item by
index in constant time, visits each object once, and
looks up and records visited objects by identifier only, so no server key is
read again for them. Pointer work scales with the encoded bytes of the
references: each `$ref` decodes its pointer and looks up each segment in the
schema, so a target referenced many times has its raw keys looked up once per
reference, before the identifier check removes the repeat. Any refusal or overrun is
`refused{invalid_arguments}`; nothing is sent. What a host sees for each
declared dialect (before is ex_json_schema, used before ELZ-471):

| Tool schema `$schema` | Before | Now |
| --- | --- | --- |
| absent | checked as draft-07 (ex_json_schema's default) | checked as 2020-12 (the MCP default); refused when a subschema uses a keyword that draft-07 reads differently (below) |
| `https://json-schema.org/draft/2020-12/schema` (with or without `#`) | every call `refused{invalid_arguments}` (unsupported by ex_json_schema) | checked as 2020-12 |
| `http://` or `https://json-schema.org/draft-07/schema` (with or without `#`) | checked as draft-07 | checked as draft-07 |
| unversioned `http(s)://json-schema.org/schema` (with or without `#`), or any other value that starts with `http(s)://json-schema.org/draft-07/schema` and is not one of the four spellings above (for example `http://json-schema.org/draft-07/schemaXYZ`) | checked as draft-07 (ex_json_schema matched by prefix) | every call `refused{invalid_arguments}` (the unversioned URL means the latest dialect, so it is not guessed) |
| draft-04 or draft-06 | checked as that draft | every call `refused{invalid_arguments}` |
| 2019-09, or any other value | every call `refused{invalid_arguments}` | every call `refused{invalid_arguments}` |

A refused dialect refuses only the tool's calls; discovery still lists the
tool. Draft-04 and draft-06 are refused, not translated. With no `$schema`, a
schema is refused when any subschema (walked through `properties`,
`patternProperties`, `definitions`, `$defs`, `dependentSchemas`, the items of
`allOf`, `anyOf`, `oneOf` and `prefixItems`, `items`, `additionalProperties`,
`not`, `if`/`then`/`else`, `contains`, `propertyNames` and `unevaluated*`,
and from any subschema reached that way to the target of its `$ref`, wherever
the target lives, for example `#/x-defs/s`; property names are not keywords)
has `dependencies`, `additionalItems`, an
array-valued `items`, or a `$ref` with a sibling other than `$schema`,
`$comment`, `title`, `description`, `default`, `examples`, `deprecated`,
`readOnly`, `writeOnly`, `definitions` or `$defs` (draft-07 ignores `$ref`
siblings, 2020-12 applies them). A server keeps the draft-07 reading by
declaring the draft-07 `$schema`.

Also refused `invalid_arguments`: a `$id` key anywhere (this Piece's own rule,
kept from before); an in-place reference cycle (for example `{"$ref":"#"}`,
`{"allOf":[{"$ref":"#"}]}` or an `a -> b -> a` pair through `definitions`); an
`$anchor` or dynamic-reference key anywhere; a `$ref` that is not a local JSON
Pointer resolving to a schema (`#/` alone, a `~` not followed by `0` or `1`,
and a pointer that JSV's decoding order reads differently included); a `$ref`
whose target is a name map itself (for example `#/properties`); a `$ref` or
`$schema` inside the value of a `const` or `enum` keyword; a `$schema` key
below the root; a schema deeper than 64 levels (its size is already bounded by
`max_descriptor_bytes`); an `x-jsv-cast` or `jsv-cast` key anywhere (ELZ-538:
JSV would load the named module and call its `__jsv__/2`); a `$ref` whose
target lies inside `const`, `enum`, `default` or `examples` data, and a
draft-07 subschema with a list-valued `prefixItems` beside `items`, which JSV
would read as 2020-12 and so skip the draft-07 `items` check (both ELZ-539);
and a check over the worker budget. Recursion through
`properties`, `items` and similar keywords that descend into the arguments is
accepted. Validation follows JSV for the accepted dialects: `prefixItems` and
`unevaluatedProperties` are enforced and `format` is not asserted, as the
`core/payload-schema` README fit table records.

## Outcomes

| Outcome | When | Envelope outcome / dispatch / error class | Attested no-send |
| --- | --- | --- | --- |
| `completed{content, is_error, structured}` | the server's tool result, including a tool-level error (`isError`) | `completed` / `dispatched` | — |
| `refused{unknown_tool}` | the tool is absent from the caller's discovery snapshot (local, possibly stale) | `rejected` / `not_dispatched` / `permanent` | yes |
| `refused{invalid_arguments}` | arguments are not an object or fail the snapshot input schema (local), or the untrusted checker refuses that schema or exceeds its budget | `rejected` / `not_dispatched` / `permanent` | yes |
| `refused{too_large}` | request over `max_request_bytes`, or refused by the transport before sending | `rejected` / `not_dispatched` / `permanent` | yes |
| `refused{target_refused}` | ex_mcp's target policy or credential-origin guard refused before sending | `rejected` / `not_dispatched` / `permanent` | yes |
| `refused{credentials_unavailable}` | the credential Need fails, raises, throws, exits or returns another shape, or the token fails the credential rule or cannot be recorded | `timed_out` / `not_dispatched` / `unavailable` | yes |
| `refused{not_connected}` | the session is closed or the connection failed before a byte | `timed_out` / `not_dispatched` / `unavailable` | yes |
| `refused{invalid_request}` | at admission only: malformed declaration payload or release reference; no intent | — | — |
| `refused{authentication_failed}` | HTTP 401 or 403 (named upstream assumption that nothing ran) | `failed` / `dispatched` / `permanent` | no |
| `unknown{{server_error, subtype}}` | any JSON-RPC error or HTTP error status after sending; subtype `invalid_arguments`, `invalid_request`, `protocol_error` or `other` | `unknown` / `dispatched` / `unclassified` | no |
| `unknown{input_required}` | an MCP 2026-07-28 `input_required` result (never continued) | `unknown` / `dispatched` / `unclassified` | no |
| `unknown{malformed_response}` | unparseable, incomplete or oversize response | `unknown` / `dispatched` / `unclassified` | no |
| `unknown{timeout}` | no answer within `call_timeout_ms` | `timed_out` / `unknown` / `retryable` | no |
| `unknown{connection_lost}` | broken connection or stream after sending, or the client stopped during the call | `unknown` / `unknown` / `unavailable` | no |
| `unknown{adapter_error}` | anything else, including an unattested pre-send failure | `unknown` / `unknown` / `unclassified` | no |

The Adapter returns `{:error, tag, :mcp}` to the owner; `Elzoo.McpClient.outcome(tag)`
gives the Contract outcome. No server text, argument or exception leaves the Adapter.
`poll/1` is `{:unavailable, :mcp_has_no_status}`: an `unknown` outcome stays unknown
until host/operator reconciliation through the EffectIntent owner.

**Result delivery.** The intent store keeps only a sealed digest (HMAC under a
process-local key; integrity of our own result, not server authentication). The full
outcome goes to the context's recipient Need by best-effort mailbox delivery. That
message is sent **before** the owner commits the settlement, so it is not a settlement:
a recipient other than `call_tool/3` must confirm through the owner
(`Elzoo.EffectIntent.status/1`) before treating a completion as settled.
`call_tool/3` returns `{:completed, _}` only after observing the owner's confirmed
phase; otherwise (within a bounded wait) `{:unknown, :settlement_unconfirmed}`. If the
recipient has exited, the content is lost and the settlement is unchanged; a consumer
that needs durable content retains it after receipt.

`call_tool/3` dispatches with `Elzoo.EffectIntent.advance(owner, {:dispatch,
reply_to})`, where `reply_to` is the calling process and a process alias made for
this one attempt. The attempt carries the address, however late it starts. When
the caller is the context's recipient, the Adapter sends only to the alias. The
Adapter trusts the dispatcher that the alias belongs to that recipient; it cannot
check it.
Returning from `call_tool/3` deactivates it, so a later reply is dropped without
cancelling work or changing settlement. The owner does not store `reply_to`, and
this Adapter returns no part of it in a result or failure, so it enters neither the
intent key nor the stored evidence digest. With a plain `:dispatch`, nobody waits
synchronously: the outcome goes to the recipient's pid under the intent key, also
when it is late. A `call_tool/3` caller that is not the context's recipient does
not get the outcome; the recipient does, and the call ends `{:unknown, :timeout}`.

**Credential rule and redaction.** The credential never appears in a result, error,
inspect value, Adapter log or event. The injected credential is accepted only if it is
at least 24 bytes and is not a substring of any Adapter-emitted fixed string
(`Elzoo.McpClient.Credential.fixed/0`: every literal of at least 24 bytes in this
Piece's compiled modules, error texts and module/struct names included; a test
enumerates them from the compiled source so a new literal cannot slip past) nor of the
binding's configured strings (server identity, endpoint URL and host, provider account,
binding id and module name; in runtime mode the `runtime` server, endpoint URL and
host); otherwise the auth provider refuses it before any send, which is
`refused{credentials_unavailable}` (at connect or at a call). Every token the provider
hands to ex_mcp is first recorded in the session's private ledger (a process that only
records and redacts, never returns a token, keeps the tokens in a `:private` ETS table
it owns, hides its state from `:sys` status and crash reports, and stops when the
client exits for any reason); a token that cannot be
recorded is not sent. One session's ledger holds a bounded 64-token LRU redaction
window: recording a token already in the window promotes it to most-recently-used
without growing the table; recording a new distinct token when the window already
holds 64 tokens evicts the least-recently-used token so long-lived rotating sessions
survive beyond 64 distinct tokens without returning `credentials_unavailable`
(T34, T34b). Every occurrence of the exact bytes of tokens in the active 64-token
window, and of the credential as resolved before and after the operation (bookends),
in server-supplied strings of a tool result or a tool listing (the negotiated
protocol version included) is replaced by `[redacted]` inside the ledger, before
delivery, before the digest and before the Adapter builds its own shapes. Tokens
evicted from the 64-token window are no longer redacted by the ledger unless supplied
as bookend resolutions. Map keys are redacted too, except MCP and JSON Schema
vocabulary words (all shorter than 24 bytes). If the ledger is gone, no content leaves
(`unknown{adapter_error}`). Two server keys equal after redaction keep one value (data
loss, never disclosure). Limit: other encodings of the credential (base64, split or
escaped forms) are not detected. Evidence limit: T32 enumerates literals only from Piece BEAM modules that expose Elixir debug_info; a module whose debug_info is unavailable contributes no literals, so this is finite test evidence for the compiled test layout, not a guarantee for stripped artifacts. Upstream limit: ex_mcp's own process state (for example transport request headers) may hold the bearer token; that is outside the Adapter's terms.

## No resend (ex_mcp settings, each tested)

- Client: the Elzoo fail-closed `auth_provider` (its 401/403 callbacks always refuse,
  so ex_mcp neither resends nor starts its inline OAuth flow, which it otherwise does
  on a `WWW-Authenticate: Bearer` challenge), `reconnect: false`,
  `health_check_interval: nil`, `use_sse: false` (no standalone GET stream; server
  requests inside a response are dropped unanswered), no `:handler`, no
  `:capabilities`, no client `:retry_policy`, never `conformance_mode`.
- Every `tools/list`: `retry_policy: false, http_stream_retry: :safe_only`.
- Every `tools/call`: the same plus `max_mrtr_rounds: 0`, never `retry_safe`, sent
  through `ExMCP.Client.make_request/5`. **Upstream risk:** `make_request/5` is
  `@doc false` in the pinned `ex_mcp`; it is used because `ExMCP.Client.call_tool/4` resends
  `tools/call` after a `-32020` header-mismatch error and no option disables that.
  `ex_mcp` is pinned exactly (`registry/providers.json`), and drift tests (exactly one `tools/call`
  for `-32020`, a killed connection, a 503, a stall, `input_required` and a refused
  401/403; a broken request-owned stream under `:safe_only`) fail loudly on an upgrade
  that changes this.

**Protocol traffic.** `connect/2` sends only the handshake: `server/discover` when the
mode probes the modern era; `initialize` and `notifications/initialized` on a legacy
revision. Afterwards only `tools/list` and `tools/call`; after a legacy timeout ex_mcp
may send `notifications/cancelled`; `close/1` on a legacy session sends the session
`DELETE`. **Server-initiated requests** embedded in the response to one of the
Adapter's own requests (with `use_sse: false`, the only way one can arrive) are
dropped unanswered by ex_mcp, `ping` included, and disclose no host data. Only where a
server request reaches a receiving stream (which the Adapter never opens) are
`roots/list`, `sampling/createMessage`, `elicitation/create` and custom methods
refused (no handler, no capabilities) without disclosing any path, model or
credential, and a `ping` acknowledged with `{}`.

**No library text in outputs.** No text from ex_mcp (or any other library) is passed
into a result, error or event: library errors are reduced to the bounded reasons above,
and `call_tool/3`'s intent refusal is the fixed `{:error, {:intent, :refused}}`. Server
data is the result by design and is redacted.

## Needs

- **Credential Need** (bearer token): called before each request, inside ex_mcp's
  client process; never stored by this Piece, never logged; `integration/secrets` is
  deferred, so the host supplies it. One session's ledger keeps a bounded 64-token
  LRU redaction window so rotating credentials survive beyond 64 distinct tokens
  without reconnecting; tokens evicted from the window are no longer redacted by the
  ledger unless returned as bookends.
- **Recipient Need**: a trusted local process for tool results.
- **Application**: the consumer starts `ex_mcp`'s application (it starts its own
  supervisors, and needs `plug_cowboy`/`cowboy` even for client use).

## Grounding

- Proof: none.
- Type/contract check: pinned Cure compiles `cure/elzoo/mcp_client_outcome.cure`;
  `Elzoo.EffectIntent.Binding.compile!/1` checks the failure table and attestation set.
- Test: `test/elzoo/mcp_client_test.exs`, named scenarios against the in-process
  loopback server (ex_mcp's own server behind a recording Plug); finite evidence.
- Monitored behavior: none.
- Upstream contract: ex_mcp as read at the pin; MCP 2025-11-25 and 2026-07-28
  semantics named, not proved; OTP `crypto`; JSV through `core/payload-schema`.
- Assumptions: an HTTP 401/403 means nothing ran; ex_mcp's `:not_sent` attestation
  holds for the reasons it lists; the host keeps its Needs truthful.

## Operations

Telemetry `planned` (no Elzoo events; ex_mcp's upstream `[:ex_mcp, ...]` events and
debug logs reach consumer handlers, the consumer's responsibility). Config `supported`
(build-time binding, or the runtime endpoint map with `RuntimeBinding`, and
construction options; no hot update). Control `not_applicable`
beyond `close/1` (in-flight calls end `unknown`; no pause or drain).

## Limits

One transport; no stdio (that slice belongs with `runtime/os-isolation`), OAuth,
resources, prompts, subscriptions, tasks or sampling; no claim about what a tool does;
no TLS or public endpoint in the evidence; content is not durably retained. One
session's ledger holds a bounded 64-token LRU redaction window: tokens evicted from
the active 64-token window are no longer redacted by the ledger unless supplied as
bookend resolutions, including an earlier in-flight token if concurrent traffic or
a multi-page listing rotates more than 64 distinct tokens before that operation's
redaction runs. Runtime
mode: the addresses are as fresh as the host's check, and a reconnect needs new ones
(a new `configure/1`); the `:loopback` runtime network is evidence support, not an
egress policy; no run-time change of a configured endpoint. The ex_mcp facts it
relies on (`TargetPolicy.resolve/2` with `:dns_resolver`, Mint never following a
redirect on the `BoundedClient` path) are pinned observations of `@moduledoc false`
code at the `ex_mcp` pin, held by drift tests.

## Changes

- **2026-12-24 (breaking):** An attempt that first ran after `call_tool/3` had
  returned `{:unknown, :timeout}`, or whose caller had set the OTP sensitive flag,
  still left its result in the caller's mailbox, because the Adapter looked for
  the alias in the caller's process dictionary. The dispatch now carries the
  alias, so these results are dropped too, and the lookup is gone. Direct
  dispatch, the intent key and stored data are unchanged. **To move:** take
  `delivery/effect-intent` at this revision together with this Piece; an older
  owner refuses the dispatch (`{:error, {:intent, :refused}}`, nothing sent). For
  late content, dispatch directly as the entry below describes.

- **2026-12-24 (breaking):** A result sent to the temporary alias after
  `call_tool/3` returns (for example after `{:unknown, :timeout}`) is no
  longer left in the caller's mailbox as
  `{:elzoo_mcp_result, key, attempt_id, outcome}`. The result is dropped and
  its content cannot be recovered from the sealed digest. Settlement is
  unchanged. **To move:** If you need late content, name your process as the
  context's recipient, dispatch through the owner with
  `Elzoo.EffectIntent.advance(owner, :dispatch)` and receive the message
  yourself instead of calling `call_tool/3`. After `{:unknown, :timeout}`,
  read the settlement with `Elzoo.EffectIntent.status(owner)`.

- **2026-12-15 (breaking):** `Elzoo.McpClient.configure/1` now rejects
  duplicate keyword option keys with `{:error, :configuration}` instead of
  silently accepting them. `Wire.origin/1` now brackets IPv6 hosts containing
  `:` so `trusted_origins` / `Origin` values remain valid URLs, and
  `Wire.local_addr?/1` now blocks RFC 2765 IPv4-translated loopback and
  unspecified addresses (`::ffff:0:127.0.0.0/96` and `::ffff:0:0.0.0.0/96`).
  **To move:** pass each option key at most once to `configure/1`.
- **ELZ-447**: Replaced the 64-token hard refusal in `Elzoo.McpClient.Ledger` with a
  bounded 64-token LRU redaction window so long-lived rotating sessions survive beyond
  64 distinct tokens without returning `credentials_unavailable`. Behavioral change:
  tokens evicted from the active 64-token LRU window are no longer redacted by the
  ledger unless supplied as bookend resolutions; consumers that require redaction of
  every token ever sent on a session must still reconnect (`close/1`, then
  `connect/2`) within 64 distinct tokens.
- **ELZ-471** (#1113): a server tool schema with a cyclic local `$ref` (for example
  `{"$ref":"#"}` or a two-node `definitions` cycle) made `admission/3` loop in the
  caller's process until the node ran out of memory. The snapshot schema is now
  built and checked by `core/payload-schema`'s bounded
  `Elzoo.PayloadSchema.Untrusted` checker (new dependency) instead of
  ex_json_schema 0.11.5 in the caller. What breaks: a tool whose schema declares
  `$schema` draft-04, draft-06, 2019-09 or any value other than 2020-12 or
  draft-07 is now refused `invalid_arguments` on every call (before: draft-04/06
  were checked by ex_json_schema, and ex_json_schema also read the unversioned
  `http(s)://json-schema.org/schema` and any value starting with
  `http(s)://json-schema.org/draft-07/schema`, such as
  `http://json-schema.org/draft-07/schemaXYZ`, as draft-07; those are now
  refused too, while `http://` and `https://json-schema.org/draft-07/schema`
  with or without `#` stay draft-07); so is a schema with an in-place reference
  cycle, an `$anchor` or dynamic-reference key, a `$ref` that is not a local
  JSON Pointer resolving to a schema, a `$ref` to a name map such as
  `#/properties`, a `$ref` or `$schema` inside `const` or `enum` data, a
  `$schema` below the root, an `x-jsv-cast` or `jsv-cast` key anywhere
  (ELZ-538), a `$ref` into `const`, `enum`, `default` or `examples` data or a
  draft-07 list-valued `prefixItems` beside `items` (ELZ-539), or over 64
  levels, and a check over the worker budget (a `$id` stays refused, as before; see "Snapshot schemas"). Validation semantics follow
  JSV: `prefixItems` and `unevaluatedProperties` are now enforced and `format`
  is not asserted. What now works: a tool whose schema declares the 2020-12
  `$schema` (refused before, because ex_json_schema does not support that
  dialect). A schema with no `$schema` is now read as 2020-12 (the MCP default)
  instead of draft-07; when it uses `dependencies`, `additionalItems`,
  array-form `items` or a `$ref` with an assertion beside it (keywords the two
  dialects read differently) it is refused `invalid_arguments` rather than
  given a new meaning; add `"$schema": "http://json-schema.org/draft-07/schema#"`
  on the server to keep the draft-07 reading. The refusal shape `refused{invalid_arguments}` and its
  classification are unchanged. How to move: take this revision together with
  `core/payload-schema` (and its `core/port`) at the revision of ELZ-538 or
  later (ELZ-539 or later for the two refusals marked ELZ-539; under draft-07
  drop `prefixItems`, which draft-07 ignores, and move a `$ref` target out of
  annotation data under `definitions`); replace the `ex_json_schema` provider with
  `jsv`; for a server that declares an unversioned or misspelled draft-07
  `$schema`, have it declare exactly `http://json-schema.org/draft-07/schema#`;
  for a server that sends draft-04/06 schemas, check the arguments
  yourself before `admission/3` or remove the `$schema` line only when the
  keywords mean the same under 2020-12.
- **2026-12-14 (breaking)**: Hardened `Wire.endpoint/2` and runtime pinned
  address resolution against loopback/unspecified SSRF bypasses on `:public` and
  `:private` network policies:
  - `Wire.endpoint/2` now parses hosts with `:inet.parse_address/1` and refuses
    all loopback (`127.0.0.0/8`, `::1`, non-canonical IPv4/IPv6 forms such as
    `127.1` / `0177.0.0.1` / `2130706433` / `[0::1]`, IPv4-mapped/compatible
    loopback, `localhost`, `localhost.`, `*.localhost`) and unspecified
    (`0.0.0.0/8`, `::`) hosts under `:public` and `:private`.
  - `Transport` pinned runtime resolution enforces the same loopback/unspecified
    boundary at the address level before handing addresses to `ex_mcp`'s
    `TargetPolicy` (`{:error, :target_refused}`).
  - **To move:** use `network: :loopback` with a canonical loopback host
    (`127.0.0.1`, `localhost`, or `::1`) and loopback `addresses` for local
    targets, and non-loopback endpoints/addresses for `:public` and `:private`.
- **2026-12-10**: Supervised `Elzoo.McpClient.Ledger` as the `:temporary` child
  of the caller's `DynamicSupervisor` and moved `ExMCP.Client` handshake out of
  `DynamicSupervisor.start_child/2` into a linked helper owned by the ledger,
  removing the supervisor head-of-line blocking and orphaned-ledger leak on
  caller exit. `call_tool/3` now pins the active `attempt_id` and discards stale
  mailbox results for earlier attempts of the same intent key. `Redact.value/2`
  precompiles `:binary.compile_pattern/1` once per call. How to move: callers
  inspecting the caller-owned `DynamicSupervisor` children now observe
  `Elzoo.McpClient.Ledger` (which owns and tears down `ExMCP.Client` on exit or
  supervisor shutdown); the public `connect/2`, `close/1`, `list_tools/1`, and
  `call_tool/3` APIs are unchanged.
