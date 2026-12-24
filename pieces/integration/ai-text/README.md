# integration/ai-text

The provider-neutral text-model interface of the `integration/ai-model` family:
request, response and outcome types, validation, a typed provider-options slot,
the provider behaviour, the call path through `core/effect` admission and the
`delivery/effect-intent` owner with bounded retries from
`delivery/retry-timeout`, and a provider conformance kit. Provider Pieces (the
first is `integration/ai-text-anthropic`) implement `Elzoo.AiText.Provider`; a
consumer copies the interface plus only the providers it uses. Apache-2.0.

## Call path

1. `Elzoo.AiText.configure/1` builds the trusted Config: binding (a module using
   `Elzoo.AiText.Binding`, fixing the provider account), tenant, provider module
   and its construction term, the injected credential Need (a zero-arity
   function returning `{:ok, key}`), the model allowlist, bounds (request bytes,
   output-token cap, the receive timeout `receive_timeout_ms`, 1..600,000,
   default 120,000, the provider's inactivity bound of one wait for data, and
   the total timeout `total_timeout_ms`, 1..3,600,000, default 600,000, the
   bound of the whole provider call; no ordering rule binds the two), the
   optional `call_supervisor` (`nil` by default, `:owner`, a pid, or a
   `Task.Supervisor` name: an atom other than `nil`, `true`, `false` and
   `:owner`, `{:global, n}`, `{:via, mod, n}` or `{name, node}`; any other
   value is `{:error, :configuration}`), the result sink and, for image input,
   the optional artifact read Need and image bounds (see "Image input"), and
   for staged text references the optional `reference_only` boolean (default
   `false`; must match the compile-time `reference_only` setting of `binding`),
   two-arity `staged_texts` Need (required when `reference_only: true`), and
   redacted `host_scope` (see "Reference-only mode and staged text
   references"). Fixed for its lifetime; no hot reconfiguration.
2. `Elzoo.AiText.admission/2` takes a `core/effect` declaration (untrusted,
   capability `integration/ai-text`, operation `generate` or `generate_staged`, command schema
   `elzoo/ai-text-request` version 1, explicit idempotency key and deadline; the
   payload is the request JSON described in `Elzoo.AiText.Request`). Every
   locally decided refusal (`invalid_request`, `unsupported_feature`,
   `too_large`, `input_unavailable`, `inline_text_forbidden`) returns here:
   **no intent is created, no credential is read and the provider's transport is
   not called**; a request with image or `text_ref` parts calls the respective
   Need once per part. Otherwise it returns the intent key, identity, canonical
   argument bytes and deadline.
3. The host starts `Elzoo.EffectIntent` with `adapter_context: config` and
   advances `:dispatch`. `Elzoo.AiText.Adapter.send_effect/1` runs the neutral
   checks, resolves each image and `text_ref` part through the artifact and
   `staged_texts` Needs (any failure is the attested no-send
   `input_unavailable`), calls the provider's pure
   `translate/2`, then the credential Need, exactly one `call/2`, and
   `decode/2` or `classify_failure/1`. The Adapter never retries. The one
   `call/2` runs through `runtime/bounded-call` (ELZ-507) with `timeout_ms` =
   `total_timeout_ms`, in a process of its own, never in the send task; this
   Piece keeps no guard of its own. A provider does its whole exchange in that
   process (or in processes linked to it), so ending it stops the exchange and
   frees its connection. Where the call runs:
   - `call_supervisor: nil`: the plain form,
     `Elzoo.BoundedCall.run(fun, total_timeout_ms)`. It takes no slot of any
     supervisor, and no supervisor's stop waits for the call.
   - `:owner`: `supervisor: :owner`, the `Task.Supervisor` at the head of the
     send task's `$ancestors`; `runtime/bounded-call` runs the plain form
     itself when there is none or it refuses the start.
   - A pid or a name: `supervisor:` that value. On `{:error, :not_started}`
     (the value does not name a live local `Task.Supervisor`, the supervisor
     is at `max_children` or absent, or the start did not commit; the call
     never ran, ELZ-507 P8b, P8c), the plain form runs with the time left of
     `total_timeout_ms`, so `call/2` runs at most once (none when no time is
     left, ELZ-507 P4) and no error of the first attempt reaches the send. Each call that runs under a supervisor is a
     temporary child of it and takes one of its slots while it runs.

   `{:ok, result}` is handled as before; `{:error, :crashed}` (a raise, throw
   or exit inside `call/2`, or an end of its process before it answered) is
   the tag `adapter_error` (Contract outcome `unknown{provider_error}`,
   delivery result `unknown / unknown / unclassified`); `{:error, :timeout}`
   is the tag `timeout` (Contract outcome `unknown{timeout}`, delivery result
   `timed_out / unknown / unclassified`). The stop of the call begins at
   `total_timeout_ms`. An answer or crash of the call that reaches the guard
   before the work is ended wins, in either form, including one queued behind
   the stop; otherwise the call gives the tag `timeout`. Under a supervisor (a
   named one, or `:owner` that resolved to one) the guard ordinarily gives the
   supervisor up to 500 ms to end the work before it kills it directly, so
   crossing the deadline is not a guaranteed failure (ELZ-507 P4, subject to
   its cleanup Limits). A fallback with no time left does no provider work.
   What the send
   task, the call and a named supervisor get is `runtime/bounded-call`'s, cited
   by its property names: no link to the send task and its trap-exit flag
   untouched (P1); no message or monitor left (P2); a crash as a result (P3);
   the bound (P4); the call ended once the send task is down, which it may
   briefly outlive (P5); the call's process down before a normal return,
   within the Limits below (P6, with P6a and P6b); `$callers` (P7); a single
   start with identification (P8b, P8c); the call watched through a monitor
   (E-2); an orderly stop of the named supervisor waits for the call (P9).
   `decode/2` and the interface's checks run afterwards in the send task; the
   call options stay `%{credential, receive_timeout_ms}`.
4. The typed outcome goes to the **volatile result sink** once per attempt
   (`{:outcome, attempt_id, outcome}`, or `{:sink_failed, attempt_id}` when that
   call failed). The completed envelope holds only the response id, an outcome
   digest and a process-local seal: content, tool arguments, credentials and raw
   provider bodies never enter EffectIntent state. No durable retention, replay,
   recovery delivery or exactly-once sink delivery is supplied.
5. `Elzoo.AiText.Retry.next/4` decides with the ready
   `Elzoo.RetryTimeout.classify/1`, `decide/3` and `backoff/2`.

## Outcomes

- `{:completed, %{content, tool_proposals, structured, finish, usage,
  provenance}}`; `finish` is `:stop | :length | :tool_calls | :content_filter |
  :refusal | {:other, raw}`; `usage` and `provenance` are the family core's values.
- `{:refused, reason, %{retry_after: seconds | nil}}`, reason one of
  `credentials_unavailable | input_unavailable | invalid_request |
  unsupported_feature | too_large | authentication_failed | permission_denied |
  throttled | overloaded | not_found`.
- `{:unknown, reason}`, reason one of `timeout | transport |
  malformed_response | provider_error`: possibly dispatched and charged.

Failure tags and their delivery results are the Cure decision
`Elzoo.AiTextOutcome` (`cure/elzoo/ai_text_outcome.cure`); the Binding compiles
the same table statically and `configure/1` refuses construction if the two
differ.

| Tag | Contract outcome | outcome / dispatch / error class | No-send attested |
| --- | --- | --- | --- |
| `credentials_unavailable` | refused | timed_out / not_dispatched / unavailable | yes |
| `input_unavailable` (Contract amendment 2) | refused | timed_out / not_dispatched / unavailable | yes |
| `provider_invalid_request`, `provider_too_large`, `authentication_failed`, `permission_denied`, `not_found` | refused | failed / dispatched / permanent | no |
| `throttled`, `overloaded` | refused | failed / dispatched / retryable | no |
| `provider_error`, `malformed_response` | unknown | unknown / dispatched / unclassified | no |
| `provider_timeout`, `timeout` | unknown | timed_out / unknown / unclassified | no |
| `transport`, `adapter_error` | unknown | unknown / unknown / unclassified | no |

`Elzoo.AiText.Retry.next/4` owns only this family's failure-tag to neutral
delivery mapping (including text-only `input_unavailable`) and delegates the
shared decision, backoff and inclusive deadline check to
`Elzoo.RetryTimeout.next/4`. The delivery Piece accepts only the attested
`timed_out` / `not_dispatched` / `unavailable` triple, so the family remains
independently installable without duplicating retry policy.

**Throttling and overload (Contract amendment 1).** `throttled` and
`overloaded` are provider-reported rejections after the request reached
transport. The provider's documentation may say they come before generation;
that is an unverified upstream assumption, not a no-send attestation. They reach
the caller as retryable failures carrying the provider's `retry_after` and are
**not redispatched by default**: under the default `:redispatch_forbidden` mode
`Retry.next/4` decides `:unresolved`. A caller that retries does so explicitly
with a ground of its own: either it submits a **new logical request reference**
(a new intent), accepting and recording that the first request may have been
processed, or it reconciles the existing intent through
`delivery/effect-intent`'s grounds (Adapter no-send, provider final no-effect or
provider replay-safe). No provider ground exists in this slice, so only the
first path is available, and the interface never takes it on the caller's
behalf. Only `credentials_unavailable` and `input_unavailable` (attested: no
byte reached transport) are retried automatically, after `:rearm`, within the policy and the deadline.
`unknown` is never retried. This holds for every policy mode: even a
`:redispatch_idempotent` policy gets `:unresolved` for a dispatched or unknown
result, because no provider supplies a replay-safe ground.

## Invariants

- One call sends at most one HTTP request (the provider's `call/2`).
- Each provider call's stop begins at `total_timeout_ms`. An answer or crash
  of the call that reaches the guard before the work is ended wins, in either
  form, including one queued behind the stop; otherwise the call is
  `unknown{timeout}` and its process is ended (ELZ-507 P4, above); the return
  time is under "Grounding, operations and limits".
- The credential comes only from the injected Need, is shape-checked before the
  provider is called, and never appears in a result, error, inspect value, log,
  event or EffectIntent state; prompts and outputs never appear in errors or
  logs.
- Tool proposals are data: no Piece executes, resolves or loads a tool. A
  completion with more than 256 tool proposals is rejected as
  `unknown{malformed_response}`. A proposal whose arguments are not valid JSON,
  not an object, for an undeclared tool, not matching the declared schema, or
  exceeding checker budget is returned with `malformed` set and `arguments: nil`
  (the raw text is kept), never dropped or repaired.
- A structured output is returned `{:valid, value}` only after validation
  against the requested schema, otherwise `{:invalid, reason}`.
- Request schemas (`output_schema` and each tool `input_schema`) are treated as
  untrusted, because a tool schema is often copied from an MCP server's
  discovery: they are built and checked only by `Elzoo.PayloadSchema.Untrusted`
  from `core/payload-schema` (JSV; no `$schema` or 2020-12 is checked as
  2020-12, draft-07 as draft-07; only local JSON Pointer references; no
  in-place reference cycle such as `{"$ref":"#"}`; no anchors or dynamic
  references; at most 1,048,576 encoded bytes and 64 levels), in a short-lived
  worker bounded by work, not by load (20,000,000 reductions and a
  4,194,304-word heap, with a 30,000 ms wall-clock backstop only for a starved
  worker). A schema it refuses is `refused{invalid_request}` at
  admission; a build or validation over the budget at completion is reported
  distinctly as `budget_exceeded` (`malformed: :budget_exceeded`,
  `{:invalid, :budget_exceeded}`).
- A 2xx without a response id or a recognized stop reason, or with an invalid
  usage value, is `unknown{malformed_response}`.
- A usage counter the provider did not report is `:unknown`, never zero.
- A cache hint whose tenant differs from the Config tenant is refused
  `invalid_request`; a hint the provider cannot express exactly is refused
  `unsupported_feature`, never dropped. Tenants sharing one provider credential
  share that provider's prompt cache: where isolation matters, configure one
  credential per tenant.
- Provider options: a key the provider does not declare, or a value its
  validator refuses, is `invalid_request`, never ignored. API version,
  credential, retry and timeout settings are construction settings, not options.
- Optional neutral features (`tools`, `structured_output`, `sampling`,
  `stop_sequences`, `cache_hint`, `reasoning`, `image_input`) are declared by
  the provider's `capabilities/0`; an undeclared one is refused
  `unsupported_feature` at admission. Document parts and members, audio and
  video input and provider-executed tools are refused `unsupported_feature`.

## Image input (Contract amendment 2)

- A `"user"` message may be `{"role": "user", "parts": parts}` instead of
  `{"role": "user", "text": ...}`: 1..64 parts, each `{"type": "text", "text":
  string}` or `{"type": "image", "artifact": {"id": artifact_id, "version":
  1..2^31-1}, "media_type": media_type}`, at least one an image, at most 8
  image parts in the request. `artifact_id` is as in `state/artifact` (1..64
  bytes of letters, digits and `-_.`); `media_type` is one of `image/png`,
  `image/jpeg`, `image/webp`, `image/gif`. The canonical request holds
  references only and keeps its 65,536-byte bound.
- `Request.decode/2` and `check/2` decide, before any Need call: a part of
  another type (`"document"` among them), `parts` on another role and an
  `"image"` or `"document"` member are `unsupported_feature`; `text` with
  `parts`, text parts only, more than 64 parts and a part with a missing or
  extra member are `invalid_request`; a ninth image part is `too_large`; a media
  type outside the set is `unsupported_feature`; image parts to a provider
  without `:image_input`, or to a Config without an `artifacts` Need, are
  `unsupported_feature`.
- `configure/1` takes `artifacts`, a one-arity Need given `%{artifact_id,
  version}` that returns what `Elzoo.Artifact.get/4` returns (the host wraps it
  with its own store and caller), and `image_bounds`, `%{max_image_bytes:
  1..5,242,880, max_total_image_bytes: 1..41,943,040}` (default 5,242,880 and
  20,971,520). This Piece does not call `state/artifact` itself.
- After the neutral checks and before `translate/2`, the interface calls the
  Need once per image part, in order. It accepts `{:ok, %{record, bytes}}` only
  when the record names the referenced `artifact_id` and `version`,
  `byte_size(bytes)` equals `size_bytes` and `sha256` equals the lowercase hex
  SHA-256 of `<<hash_format::8, bytes>>`. A record media type other than the
  part's, or an image of zero bytes, is `invalid_request`, decided after the
  hash, so an empty answer whose record or hash does not match stays
  `input_unavailable`, and no provider is sent an empty image. An image over
  `max_image_bytes`, or all images over `max_total_image_bytes`, is
  `too_large`; any other failure (an error, a raise, another shape, a
  mismatch) is `input_unavailable`. At admission these
  are local refusals before any intent; in the Adapter any of them is the tag
  `input_unavailable`, attested no-send, before the credential Need.
- The provider's `translate/2` gets each image part as `%{type: :image,
  media_type: m, bytes: bytes}`. Image bytes never enter the intent's
  arguments, its Store, an outcome, an error or `inspect`.
- Usage: the interface adds no counter. A provider that reports an image count
  reports it in the existing `:images` unit; image input tokens are in the
  input token counters as the provider reports them.
- Limits: the Need, its caller and its access check are the host's; the
  interface checks only that the bytes match the record it is given. A changed
  artifact cannot change an admitted request, because versions are immutable,
  but a deleted one makes the dispatch fail `input_unavailable`. The interface
  bounds an image only after the Need returns its bytes: an accepted call
  hands `translate/2` at most the total image bound (20 MiB by default), read
  twice (admission and dispatch), but before a refusal the interface may
  already hold whatever the Need returned. What the Need downloads is the
  host's to bound, for example by the record's `size_bytes` before it reads
  the object. No image-capable provider is part of this Piece, so no
  provider's image handling is evidenced here.

## Reference-only mode and staged text references

- **Compile-time `Binding` option (`Elzoo.AiText.Binding`):** `use
  Elzoo.AiText.Binding` accepts an optional boolean `reference_only: false |
  true` alongside `id`, `provider_account`, and `recovery_grace_ms`. Legacy
  3-key bindings default to `reference_only: false` (`operation: "generate"`,
  byte-identical descriptor and digest). Setting `reference_only: true` compiles
  `operation: "generate_reference_only"` into the `EffectIntent` binding digest
  and intent identity, preventing cross-mode replay or dispatch.
- **Runtime `Config` options (`Elzoo.AiText.Config` & `configure/1`):**
  optional defaults `reference_only: false`, `staged_texts: nil`, and
  `host_scope: nil` sit outside `@enforce_keys` so existing `struct!/2` callers
  (such as `Elzoo.AiBatch.text_config/1`) stay compatible. `configure/1`
  requires `Binding.reference_only?(binding) == reference_only`, requires a
  2-arity `staged_texts` Need when `reference_only: true` (and allows `nil` or
  a 2-arity function when `reference_only: false`), and keeps `staged_texts`
  and `host_scope` redacted from `Inspect`.
- **Opt in at the effect boundary.** Use operation `generate_staged` exactly
  when a request contains `text_ref` parts. A mismatch returns a local
  `:unsupported_feature` refusal before any lookup. The effect operation selects
  admission behavior, while the compiled binding operation selects intent identity.
  Keep the successful admission arguments for dispatch. Never repeat admission
  to reconstruct facts after committing an allow decision, since staging can
  expire. Existing callers that replay `generate` admission, including
  `assembly/run-host`, cannot opt in implicitly through configuration.
- **`text_ref` user part schema (`Elzoo.AiText.Request`):** inside a `"user"`
  message's `"parts"` list, a part may be `{"type": "text_ref", "staging":
  {"id": ref_id, "hmac_sha256": lowercase_hex64, "max_bytes": 1..4096}}` where
  `ref_id` is 1..128 bytes of `[A-Za-z0-9._:-]` (never `.`, `..`, or containing
  `..`). At most 8 `text_ref` parts are allowed per request (a ninth is
  `:too_large`). Without a `staged_texts` Need, any request with a `text_ref`
  part is refused `:unsupported_feature`.
- **Enforced `reference_only: true` refusal rules:** Inline user text (including
  text parts), assistant messages and tool results return
  `{:error, :inline_text_forbidden}` from `Request.decode/2,3` with the option,
  `Request.validate_reference_only/1` and `AiText.check/2`. Admission returns
  `{:error, {:refused, :inline_text_forbidden}}` before any Need. The host must
  start an intent only with the bytes from successful admission. The owner
  persists arguments before dispatch, so the Adapter's defensive refusal
  (`{:error, :adapter_error, :ai_text}`) cannot protect improperly stored input.
  Total bytes across all `"system"` messages in the
  request are bounded to `4,096` bytes (`:too_large`). Only system messages
  and user `text_ref` parts are admitted. Images, tool definitions and forced
  tool choices return `:unsupported_feature`. The host must supply reviewed
  static system prompts and static request metadata, keep dynamic input in
  staged references, and authorize each lookup against tenant, space, circle
  and purpose. The byte cap alone cannot establish that a prompt was reviewed.
- **In-memory keyed-HMAC verification and `UntrustedContent` rendering:** at
  admission and inside `Adapter.send_effect/1` **before credential lookup**,
  the interface calls `staged_texts.(%{id: ref_id, tenant: tenant}, host_scope)`
  expecting `{:ok, %{id: ^ref_id, raw_bytes: raw, hmac_key: <<_::256>>, source:
  src}}`. It checks only the fixed `4_096`-byte ceiling before hashing,
  verifies constant-time `:crypto.mac(:hmac, :sha256, hmac_key, raw_bytes)`
  with `:crypto.hash_equals/2` against the decoded 32-byte `hmac_sha256`,
  then checks `byte_size(raw) <= max_bytes` and non-empty valid UTF-8, wraps `raw_bytes` via
  `Elzoo.UntrustedContent.decode/1` → `render/1` (`<= 4,608` rendered bytes),
  collapses text-only resolved user `parts` into `%{role: :user, text: ...}`
  (keeping `parts` for mixed legacy image requests), and checks total
  resolved text bytes against `max_request_bytes`. The Piece never copies
  staged bytes, the key, rendered delimiters or an unkeyed input digest into
  intent arguments or error details. Treat the resolved wire from `check/2`
  and volatile model output (which may echo input) as sensitive. The host and
  provider must keep metadata and response identifiers free of content. Any
  dispatch-time resolution failure (including revoked or purged staging) is
  reported as attested no-send `:input_unavailable` before reading credentials
  or calling the provider.

## Conformance kit

`Elzoo.AiText.Conformance` holds provider-neutral scenarios (text completion,
each finish reason, tool proposal well-formed, invalid JSON and schema-invalid,
structured valid and invalid, usage omitted, malformed 2xx, timeout after send,
throttled, overloaded, server error) and plain check functions returning `:ok`
or `{:error, scenario, reason}`. `image_scenarios/0` holds `:image_input`, for
a provider that declares `:image_input` only: a text part and a PNG image part
(`image/0`) from the Need double `image_need/0`, with a stub completion;
`scenarios/0` keeps the 15 above. A provider's own test supplies documented-format
stub responses and the observed request count; the kit has no ExUnit or
test-only dependency and imports no provider fixture.

`deadline_scenarios/0` holds `:stall_past_total` apart from `scenarios/0`: the
provider's test merges `deadline_options/0` (`receive_timeout_ms` 1,000,
`total_timeout_ms` 2,000) into its `configure/1` options, its stub keeps the
response open past 10 × `total_timeout_ms` (a plug that sleeps in steps of
`drip_interval_ms/0`, 250, or a loopback socket that sends a 200 head and one
chunked body byte every `drip_interval_ms/0`), and `check_deadline/4` requires
one request, `{:unknown, :timeout}` within 3,000 ms of `:dispatch` and the
exchange stopped (the plug's process dead, or the socket closed by the
client). `scenario/1` and `request/2` resolve the deadline id too; `check/3`
refuses it.

## Grounding, operations and limits

- Type/contract check: pinned Cure compiles the outcome decision; the
  `delivery/effect-intent` Binding checks the failure table and the no-send set
  at build time. Not a proof of provider behaviour.
- Tests (`test/elzoo/ai_text_test.exs`, scripted test provider, volatile Memory
  store): call path, local refusals before intent and credential, provider
  options, retries (credential retried, throttled and overloaded not), one
  identity one send, the classification table against Cure, sink failures, tool
  and structured-output checks, request codec, a golden text-only request
  recorded before amendment 2, image parts (references only at admission,
  resolution in order, capability and Need refusals, bounds at their edges,
  integrity failures, the dispatch-time no-send and its retry, parts refusals,
  the `:image_input` conformance scenario), configuration and redaction.
  Tests (`test/elzoo/ai_text_deadline_test.exs`), through the adapter: a call
  that never returns and a call that ticks below the receive timeout both end
  `unknown{timeout}` within 3,000 ms of `:dispatch`, with the call's process
  observed dead inside the sink, the drip's ticks made before the delivery and
  none after it; a call within the bound gives the completed envelope (the
  seal aside, each authenticated by its own Config) and sink outcome of an
  immediate answer; a raise, throw or exit inside the call and a kill of its
  process are the tag `adapter_error` with no credential in the logs, and a
  sender with either trap-exit flag keeps it and an empty mailbox; the
  `total_timeout_ms` and `call_supervisor` edges, and a `struct!/2` Config
  that names only the enforced keys; the kit's deadline scenario, constants
  and check; by default the call takes no slot; with `call_supervisor:
  :owner`, and with a named supervisor that the send does not run under,
  `Supervisor.stop/1` returns with the call's process dead while its guard is
  suspended; a pid or a name that does not start the call runs it once in the
  plain form; a start refused 2,400 ms into the budget leaves the plain run only
  the time left; a start request queued in a suspended supervisor at the
  bound is a timeout whose late start never calls the provider; a release
  that the supervisor never answers exhausts the budget with no provider
  call. Tests (`test/elzoo/ai_text_reference_only_test.exs`), with the scripted
  test provider and volatile Memory store: compile-time `Binding` digest
  separation, `Config` validation/redaction/`struct!/2` bypass defense,
  `reference_only: true` `:inline_text_forbidden` and 4,096-byte system cap
  refusals, `text_ref` schema validation, a keyed-HMAC canary confirming zero
  raw text, `hmac_key`, rendered wrapper, or plain `SHA-256(short_reply)` in
  durable `EffectIntent` records, admission and dispatch-time attested no-send
  `:input_unavailable` failures before credentials/provider calls with retry
  recovery, and multi-part/mixed-part/boundary cases. Finite scenarios, not
  proofs.
- Upstream contracts: the ready `core/effect`, `delivery/effect-intent`,
  `delivery/retry-timeout`, `runtime/bounded-call` (ELZ-507: its properties P1
  to P9, with P6a, P6b, P8b and P8c, E-1 and E-2, and its Limits), and
  `workflow/untrusted-content` Contracts; `jsv` through
  `core/payload-schema`; Jason; Cure, Elixir and OTP
  (`:crypto` HMAC-SHA-256, `hash_equals/2`, and SHA-256).
- Telemetry `planned` (no Elzoo event; provider libraries may emit their own).
  Config `supported` at construction only. Control `not_applicable`: dispatch,
  rearm and expiry are the EffectIntent owner's Control; a deadline cannot erase
  a dispatched call.
- The total bound covers `call/2` only. Credential reading, artifact and
  `staged_texts` resolution, `translate/2`, `decode/2` and the interface's
  checks run outside it, so a send task can last longer than `total_timeout_ms`
  by the time of ELZ-470's checker per tool proposal and per structured output
  (bounded by its work bound of 20,000,000 reductions, with a 30,000 ms default
  `backstop_ms` per build and per check as the wall-clock limit), plus the time
  of the credential, artifact and `staged_texts` Needs.
- Return time: each `runtime/bounded-call` run returns within its own deadline
  plus its second bound of 5,000 ms (ELZ-507 P6a), whatever the supervisor
  does. With `nil` and `:owner` the send makes one run, so the call part of
  the send returns within `total_timeout_ms` + 5,000 ms. With a pid or a name,
  the supervised run can give `:not_started` as late as about 3,000 ms after
  the deadline (the guard's cleanup bound); the send then makes a second,
  plain run with the time left, which after the deadline is none: that run
  never starts the call (ELZ-507 P4), and it has its own cleanup and second
  bound. With a remote supervisor, a full distribution buffer can suspend the
  guard and the send task, and a receive deadline does not run during that
  suspension (ELZ-507 Limits).
- Under a supervisor (a named one, or `:owner` that resolved to one) the guard
  ordinarily gives the supervisor up to 500 ms to end the work before it kills
  it directly, so a supervised call may still answer in that window (ELZ-507
  P4 and its cleanup Limits).
- The send task's death is seen through a monitor, so the call may run briefly
  after it (ELZ-507 P5 and Limits). The call's process is down before a normal
  return (ELZ-507 P6) except as ELZ-507's Limits state: a call inside a long
  native call ends only when that call returns, and past the second bound the
  send returns without having seen it end.
- The credential on a remote node: with `call_supervisor` as a remote pid, as
  `{name, node}` for another node, or as a name (`{:global, n}`,
  `{:via, mod, n}`) that `GenServer.whereis/1` resolves to a pid on another
  node, the call runs on that node, unchecked, with the call's arguments, the
  credential included. A remote call that traps exits can keep running there
  across a partition, and its slot release is not confirmed (ELZ-507 Limits).
  A host that keeps the credential on its own node names a local supervisor.
- What does not wait: a direct kill of the named supervisor does not wait for
  the call, and `:owner` that falls back to the plain form gives no P9
  (ELZ-507 P9 and Limits).
- Not supplied: streaming (the chunk shape is fixed in the core), batch,
  document, audio and video input and image output, inline image bytes,
  provider-executed tools, routing, fallback, pricing,
  metering, conversation storage, agent loops.

## Changes

- **2026-12-19 (breaking; entry added 2026-12-24):** two changes in
  `Elzoo.AiText.Adapter.send_effect/1`.
  1. An attempt that ends with the tag `adapter_error` outside the provider
     exchange (a binding digest that does not match, arguments that do not
     decode, a failed dispatch-time check, or an exception in the send) now
     gives the sink its one delivery,
     `{:outcome, attempt_id, {:unknown, :provider_error}}`; before, the sink
     got nothing for it. The return value and the settlement are unchanged.
     A failure of the checks before the credential is read still reads no
     credential and calls no provider. An exception can also come after the
     provider call (a completion whose envelope cannot be built or sealed):
     that attempt is the same `unknown` delivery, and the provider may
     already have acted. A completed outcome reaches the sink only after its
     envelope is built.
  2. `key` and `attempt_id` must be binaries. **What breaks:** a direct call
     of `send_effect/1` with a `key` or an `attempt_id` that is not a binary
     returns `{:error, :adapter_error, :ai_text}` with no sink delivery, no
     credential read and no provider call; before, such a call ran on.

  **To move:** pass a binary `key` and a binary `attempt_id`;
  `delivery/effect-intent` already does, so a host that sends through it has
  nothing to change. A sink that assumed an `adapter_error` attempt is silent
  must now accept its `unknown` delivery.

- **2026-12-14 (breaking):** `Elzoo.AiText.Request.decode/2,3` now checks
  `"version"` with strict integer equality (`=== 1`) instead of `== 1`,
  refusing JSON float `"version": 1.0` with `{:error, :invalid_request}`.
  **To move:** encode `"version"` as integer `1` in text request payloads.
- **2026-12-12 (additive):** Enforced `reference_only: true` profile and
  in-memory keyed-HMAC `staged_texts` resolution (Proposal Issue #1617):
  - Added `"workflow/untrusted-content"` dependency in `piece.json` (zero new
    providers; source audit preserved).
  - Added optional compile-time `reference_only: false | true` option to `use
    Elzoo.AiText.Binding` (encoding `reference_only: true` as `operation:
    "generate_reference_only"` in the compiled binding digest and intent
    identity, plus `__ai_text_binding__/0` and `Binding.reference_only?/1`),
    preserving 3-key compatibility and byte-identical digests for existing
    bindings.
  - Added optional `reference_only: false`, `staged_texts: nil`, and redacted
    `host_scope: nil` defaults outside `@enforce_keys` on `Elzoo.AiText.Config`
    so existing `struct!/2` callers (such as `Elzoo.AiBatch.text_config/1`)
    stay source- and behavior-compatible.
  - Added the `generate_staged` effect operation for `"text_ref"` user parts (`%{"type" => "text_ref", "staging" => %{"id"
    => id, "hmac_sha256" => hex64, "max_bytes" => 1..4096}}`, capped at 8 per
    request), `Request.decode/2,3` `reference_only` option, and
    `Request.validate_reference_only/1` refusing inline user, assistant, and
    tool_result text locally with `{:error, :inline_text_forbidden}`
    and bounding total system prompt bytes to `4,096`.
  - Resolved `text_ref` parts in memory via `staged_texts.(%{id: id, tenant:
    tenant}, host_scope)` at admission and in `Adapter.send_effect/1` before
    credential lookup, verifying upper bounds before hashing, constant-time
    `HMAC-SHA-256(hmac_key, raw_bytes)`, non-empty UTF-8, and
    `Elzoo.UntrustedContent.decode/1` → `render/1` (`<= 4,608` B), collapsing
    text-only resolved parts into `%{role: :user, text: ...}`, and reporting
    dispatch-time failures as attested no-send `:input_unavailable`.
  - Legacy `reference_only: false` behavior and golden requests remain
    unchanged.
- **ELZ-472** (#1113): request schemas are built and checked by
  `core/payload-schema`'s bounded `Elzoo.PayloadSchema.Untrusted` checker
  (new dependency) instead of direct, unbounded JSV calls in the caller's
  process; `Elzoo.AiText.Schema` keeps its functions, arities and result
  shapes. Declared dialects: the same set is accepted (no `$schema`, 2020-12
  and `http://` draft-07, each with or without `#`), plus the `https://`
  draft-07 spelling, now read as draft-07; draft-04, draft-06, 2019-09 and the
  unversioned `http(s)://json-schema.org/schema` stay refused. What breaks: a
  request whose `output_schema` or a tool `input_schema` has any of the
  following is now `refused{invalid_request}` at admission
  (`integration/ai-batch` items too, since it admits each item through
  `Elzoo.AiText.check/2`):
  - an in-place reference cycle, for example `{"$ref":"#"}`,
    `{"allOf":[{"$ref":"#"}]}` or a two-node `definitions` cycle (JSV alone
    accepted these);
  - a `$ref` other than a local, unambiguous JSON Pointer to a schema,
    including `jsv:module:` references (which JSV's built-in resolvers would
    resolve by calling the module), `#/` alone and a `~` not followed by `0`
    or `1`;
  - a `$ref` whose target is a name map itself, for example `#/properties`;
  - an `$anchor` or dynamic-reference key, or a `$schema` key below the root;
  - an `x-jsv-cast` or `jsv-cast` key anywhere (ELZ-538; JSV would load the
    named module and call its `__jsv__/2`);
  - a `$ref`, `$id` or `$schema` inside the value of a `const` or `enum`
    keyword;
  - a `$id` that contains `#` or is not a string, an absolute `$id` not in
    reserialised form, a relative `$id` below the root without an enclosing
    base that has an authority, a network-path root `$id`, or a second
    subschema registering the same resolved `$id` with different content (in
    draft-07 also an equal copy with a sibling `$ref`); and, since ELZ-539, a
    `$ref` that resolves to the root member named `""`, a draft-07
    `additionalItems` that has a `$id` beside a list-valued `items`, and a
    `$id` inside `examples` data. Other `$id` uses are accepted as before,
    with references inside a `$id` subschema resolved against it; a relative
    root `$id` such as `CreateIssueInput` is accepted;
  - a member named `$id` or `$ref` of a name map (`properties`,
    `patternProperties`, `$defs`, `definitions`, `dependentSchemas`,
    `dependencies`, `dependentRequired`), whatever its value (ELZ-539);
  - a draft-07 subschema with a list-valued `prefixItems` beside `items`
    (ELZ-539: JSV would read it as 2020-12 and skip the draft-07 `items`
    check);
  - a `$ref` whose target lies inside `const`, `enum`, `default` or
    `examples` data (ELZ-539: JSV would build that data as a schema);
  - more than 1,048,576 encoded bytes (above this Piece's 65,536-byte
    canonical request bound, so no request within that bound is refused for
    schema size) or more than 64 levels;
  - a build that exceeds the checker's budget.

  A validation that exceeds the checker's budget is `schema_mismatch`: a tool
  proposal is `malformed: :schema_mismatch`, a structured output
  `{:invalid, :schema_mismatch}`. A build over budget where the Adapter or
  `integration/ai-batch` rebuilds a schema that built at admission is also
  reported as that mismatch. For a provider with its own cycle check,
  `{"$ref":"#"}` is now `invalid_request` from this interface instead of the
  provider's `unsupported_feature` (the `integration/ai-text-google` G3 case
  accepts either, ELZ-492). How to move: fix such schemas before the request
  (drop a `$id` from the places above, rename a root key `""`, rename a
  property or definition named `$id` or `$ref`, under draft-07 drop
  `prefixItems`, which draft-07 ignores, or declare 2020-12 and convert the
  array keywords, and for a `$ref` that targets a schema inside `const`,
  `enum`, `default` or `examples` data, copy that schema under `$defs` or
  `definitions`, point the `$ref` at the copy, and keep the `const`, `enum`,
  `default` or `examples` value exactly as it was, so the values it admits do
  not change; after renaming or moving any target, update the `$ref`s that
  point at it);
  recopy `core/payload-schema` and `core/port` at this revision (ELZ-539 or
  later), together with this Piece.
- **ELZ-473** (#1114, breaking): each provider call is bounded in total by
  the new `total_timeout_ms` (1..3,600,000, default 600,000), and the new
  optional `call_supervisor` names where it runs. What breaks:
  1. The stop of a provider call now begins at `total_timeout_ms` (600,000
     by default). An answer or crash of the call that reaches the guard
     before the work is ended wins, in either form, including one queued
     behind the stop; otherwise the call gives `{:unknown, :timeout}`,
     delivery result `timed_out / unknown / unclassified`. Under a supervisor
     the guard ordinarily gives it up to 500 ms to end the work before it
     kills it directly, so crossing the deadline is not a guaranteed failure
     (ELZ-507 P4). Before, a call ran on while each wait for data stayed
     shorter than `receive_timeout_ms`.
  2. `call/2` now runs through `runtime/bounded-call` in a process of its
     own, not in the send task itself. By default (the plain form) no
     supervisor's stop waits for it. Its process is down before the send
     returns (ELZ-507 P6, within ELZ-507's Limits); a send task that dies
     while the call is in flight is seen through a monitor, so the call may
     briefly outlive it (ELZ-507 P5). With `call_supervisor`, a call that runs
     under the named `Task.Supervisor` is its child and takes one of its
     slots while it runs; when that supervisor is at `max_children`, the call
     runs in the plain form with the time left of `total_timeout_ms` (after
     the deadline none, and the call does not start).

  How to move:
  1. A host whose calls legitimately run longer than 600,000 ms (for example
     a provider that streams through `on_stream`) sets `total_timeout_ms`, up
     to 3,600,000.
  2. A host-written provider that does its HTTP exchange in a process it
     starts without a link, or that depends on `self()` being the send task,
     moves that work into the calling process.
  3. Recopy each provider Piece at its revision from this set of tasks.
- **2026-12-10 (breaking):** `Elzoo.AiText.Schema.build/1` and `validate/2` now
  return `{:error, :budget_exceeded}` instead of conflating checker work/heap
  budget exhaustion with `:schema_mismatch`. `Elzoo.AiText.Adapter` precompiles
  declared tool schemas once per completion, caps tool proposals at `256` per
  completion (excess proposals return `{:unknown, :malformed_response}`), and
  marks budget-exhausted proposals/structured output with `:budget_exceeded`.
  **To move:** handle `:budget_exceeded` alongside `:schema_mismatch` when
  inspecting malformed tool proposals or invalid structured outputs.
- **2026-12-15 (breaking):** Hardened `text_ref` resolution, tool proposal
  validation, and `configure/1` option validation (#1737, #1757):
  - `Prepare.read_text_ref/2` now checks only the fixed `4_096`-byte ceiling
    before HMAC-SHA-256 verification and checks caller-controlled `part.max_bytes`
    only after the MAC verifies, closing the unauthenticated length oracle
    (unauthenticated records exceeding `part.max_bytes` now return
    `:input_unavailable` instead of `:too_large`).
  - `Adapter` now marks tool proposals with a missing or invalid `id` as
    `malformed: :invalid_id` (`arguments: nil`) instead of returning
    `id: nil, malformed: nil`.
  - `configure/1` now rejects duplicate keyword keys with `{:error, :configuration}`.
  - **To move:** handle `malformed: :invalid_id` when inspecting tool proposals,
    expect `:input_unavailable` for unauthenticated `text_ref` records whose size
    exceeds `part.max_bytes` (within `4_096` bytes), and pass unique keys to
    `configure/1`.
