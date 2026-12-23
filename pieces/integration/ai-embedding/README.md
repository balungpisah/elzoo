# integration/ai-embedding

The provider-neutral embedding interface of the `integration/ai-model` family:
request, result, descriptor and outcome types, validation of every provider
response (count, indices, length, finiteness, served model, norm), a typed
provider-options slot, the provider behaviour, the call path through
`core/effect` admission and the `delivery/effect-intent` owner with bounded
retries from `delivery/retry-timeout`, and a provider conformance kit. Provider
Pieces (the first is `integration/ai-embedding-openai`) implement
`Elzoo.AiEmbedding.Provider`; a consumer copies the interface plus only the
providers it uses. It does not depend on `integration/ai-text`. Apache-2.0.

## Call path

1. `Elzoo.AiEmbedding.configure/1` builds the trusted Config: binding (a module
   using `Elzoo.AiEmbedding.Binding`, fixing the provider account), tenant,
   provider module and its construction term, the injected credential Need (a
   zero-arity function returning `{:ok, key}`), the model allowlist (each model
   declared by the provider), bounds (inputs per call, default 128, at most
   2,048; bytes per input, default 32,768; canonical request bytes, default and
   maximum 65,536), two time bounds and the result sink. The receive timeout
   (`receive_timeout_ms`, default 60,000 ms) is the provider's inactivity bound
   of one wait for data. The total timeout (`total_timeout_ms`, 1..3,600,000,
   default 600,000 ms) bounds the whole provider call; no ordering rule binds
   the two. The optional `call_supervisor` (`nil` by default, `:owner`, a pid,
   or a `Task.Supervisor` name: an atom other than `nil`, `true`, `false` and
   `:owner`, `{:global, n}`, `{:via, mod, n}` or `{name, node}`; any other
   value is `{:error, :configuration}`) names where each provider call runs
   (item 3).
   Fixed for its lifetime; no hot reconfiguration.
2. `Elzoo.AiEmbedding.admission/2` takes a `core/effect` declaration (untrusted,
   capability `integration/ai-embedding`, operation `embed`, command schema
   `elzoo/ai-embedding-request` version 1, explicit idempotency key and
   deadline; the payload is the request JSON described in
   `Elzoo.AiEmbedding.Request`). Every locally decided refusal
   (`invalid_request`, `unsupported_feature`, `too_large`) returns here: **no
   intent is created, no credential is read and the provider's transport is not
   called**.
3. The host starts `Elzoo.EffectIntent` with `adapter_context: config` and
   advances `:dispatch`. `Elzoo.AiEmbedding.Adapter.send_effect/1` calls the
   credential Need, the provider's pure `translate/2`, exactly one `call/2`,
   then `decode/2` or `classify_failure/1`, then the interface's response
   checks. The Adapter never retries. `call/2` runs through
   `runtime/bounded-call` (ELZ-507) with `timeout_ms` = `total_timeout_ms`, in
   a process of its own, never in the send task; this Piece keeps no guard of
   its own. A provider does its whole exchange in that process (or in
   processes linked to it), so ending it stops the exchange and frees its
   connection. Where the call runs:
   - `call_supervisor: nil`: the plain form,
     `Elzoo.BoundedCall.run(fun, total_timeout_ms)`. It takes no slot of any
     supervisor, and no supervisor's stop waits for the call.
   - `:owner`: `supervisor: :owner`, the `Task.Supervisor` at the head of the
     send task's `$ancestors`; `runtime/bounded-call` runs the plain form
     itself when there is none.
   - A pid or a name: `supervisor:` that value. On `{:error, :not_started}`
     (the value does not name a live local `Task.Supervisor`, the supervisor
     is at `max_children` or absent, or the start did not commit; the call
     never ran, P8b, P8c), the plain form runs with the time left of
     `total_timeout_ms`, so `call/2` runs once and no error of the first
     attempt reaches the send. Each call that runs under a supervisor is a
     temporary child of it and takes one of its slots while it runs; a
     supervisor at `max_children` (also one that the send tasks fill) gives
     `:not_started`, and the call then runs in the plain form.
   - The bound covers the start of the call under a supervisor too (P6a).

   The results: `{:ok, result}` is decoded as before; `{:error, :crashed}` (a
   raise, throw or exit inside `call/2`, or an end of its process before it
   answered) is the tag `adapter_error` (Contract outcome
   `unknown{provider_error}`); `{:error, :timeout}` is the tag `timeout`
   (Contract outcome `unknown{timeout}`). What the send task, the call and a
   named supervisor get is `runtime/bounded-call`'s: no link to the send task
   and its trap-exit flag untouched (P1), no message or monitor left (P2), a
   crash as a result (P3), the bound, with an answer held at the stop or
   given inside the 500 ms window after the deadline of a supervised call
   returned (P4), the call ended once the send task is down, which it may
   briefly outlive (P5), the call's process down before a normal return,
   within the Limits below (P6, with P6a and P6b), `$callers` (P7), a single start with identification
   (P8b, P8c), the call watched through a monitor (E-2), and an orderly stop
   of the named supervisor waits for the call (P9). `decode/2` and the
   interface's checks run afterwards in the send task; the call options stay
   `%{credential, receive_timeout_ms}`.
4. The typed outcome goes to the **volatile result sink** once per attempt
   (`{:outcome, attempt_id, outcome}`, or `{:sink_failed, attempt_id}`). The
   completed envelope holds only an outcome digest and a process-local seal:
   vectors, credentials and raw provider bodies never enter EffectIntent state.
   The input texts are part of the canonical request, which is the intent's
   `arguments`: `delivery/effect-intent` persists those as classified durable
   data whose access control belongs to the host's store (as for the text
   interface's prompts). Results, errors, inspect values, Adapter logs and
   events never carry them.
5. `Elzoo.AiEmbedding.Retry.next/4` decides with the ready
   `Elzoo.RetryTimeout.classify/1`, `decide/3` and `backoff/2`.

## Request

`{"version": 1, "model", "inputs": [text, ...], "dimensions"?, "input_type"?,
"provider_options"?}`. `inputs` holds 1..`max_inputs` nonempty UTF-8 strings,
each at most `max_input_bytes`. `dimensions`, when present, must be in the range
the provider declares for the model; absent means the model's native
dimension. `input_type` is `query | document | unspecified` (default
`unspecified`); a provider declares the values it honours and a value it does
not declare is refused `unsupported_feature` before any credential read (no
silent hint). `provider_options` keys must be declared by the provider and pass
its validator, otherwise `invalid_request`.

**The request bound.** The exact UTF-8 bytes of the canonical JSON command
payload (object keys sorted, no insignificant whitespace, Jason's string
escaping), which are the EffectIntent `arguments`, must be 1..65,536 bytes
(`max_request_bytes` may narrow it): the `delivery/effect-intent` argument
bound. Every member and all JSON escaping count; a larger request is refused
`too_large` before any intent, credential read or transport call. This is not an
HTTP-body limit. A raw payload over 1 MiB is refused `too_large` without parsing.

### Worked example: how many chunks fit in one call

With `"model": "text-embedding-3-small"` and no optional member, the canonical
payload is `{"inputs":[...],"model":"text-embedding-3-small","version":1}`: 58
bytes of overhead, plus for each input its UTF-8 bytes (after JSON escaping),
two quotes and one comma between inputs (`57 + k × (bytes + 3)` for `k`
inputs). For chunks of 2,000 graphemes (the `integration/text-chunking`
default):

| Chunk text | Bytes per chunk in the payload | Chunks per call |
| --- | --- | --- |
| ASCII without escapes | 2,003 | 32 |
| ASCII, every grapheme a newline (`\n` is escaped to 2 bytes) | 4,003 | 16 |
| Three-byte UTF-8 (most CJK) | 6,003 | 10 |
| Four-byte UTF-8 (for example emoji) | 8,003 | 8 |

A chunk of mixed text lies in between; quotes, backslashes and control
characters cost 2 bytes or more each once escaped. A caller sizes each group by
measuring the canonical payload (`Elzoo.AiEmbedding.Request.canonical/1`), not
by counting chunks, and treats a `too_large` refusal as its own signal to
split. A single chunk whose canonical text exceeds 65,476 bytes (with this model name) cannot be
embedded in one call. The table is checked by the "batch-size example" test.

## Outcomes

- `{:completed, %{embeddings: [%{index, vector}], descriptor, usage,
  provenance}}`; `vector` is a list of floats; `usage` and `provenance` are the
  family core's values (`provenance.model_ref.model_id` is the requested model,
  `provenance.provider_model` the served one).
- `{:refused, reason, %{retry_after: seconds | nil}}`, reason one of
  `credentials_unavailable | invalid_request | unsupported_feature | too_large |
  authentication_failed | permission_denied | throttled | overloaded |
  not_found`.
- `{:unknown, reason}`, reason one of `timeout | transport | malformed_response
  | provider_error`: possibly dispatched and charged.

## Response checks and the descriptor

Before any vector is delivered the Adapter requires exactly one item per input,
the indices exactly `0..length(inputs)-1` (no missing, duplicated or
out-of-range index), every vector exactly the expected dimension (the requested
`dimensions` or the model's native one), every element a finite number within
the float32 range (integers are taken as floats), and a nonempty served model
equal to the requested model. Any defect is `unknown{malformed_response}` with
no vectors, never a shorter or partial list. Only then are the items sorted by
their validated index, so input order is list order.

`descriptor = %{provider, model, dimensions, dtype: :float32, normalization}`
(`Elzoo.AiEmbedding.Descriptor`): `provider` is the provider name (for example
`"openai"`), `model` the requested model identifier, `dimensions` the validated
length. `normalization` is `:unit_l2_verified` when every vector of the call
satisfies `abs(norm_l2(v) - 1) <= 1.0e-3`; the tolerance is fixed by the
Contract and is not a setting, so the value has one meaning in every
descriptor. Otherwise the call completes with `normalization: :none`; a store
binding that requires unit vectors (such as a cosine index) refuses it. Two
descriptors are compatible only when all five fields are equal
(`Descriptor.compatible?/2`). `input_type` is not part of the descriptor. Model
aliases and snapshots are not supported: a served model other than the
requested identifier is malformed.

## Failure tags and delivery results

The Cure decision `Elzoo.AiEmbeddingOutcome`
(`cure/elzoo/ai_embedding_outcome.cure`) maps each failure tag to its Contract
outcome and to the delivery result; the Binding compiles the same table
statically and `configure/1` refuses construction if the two differ. The table
is the same as `integration/ai-text`'s, duplicated so the two interfaces stay
independently copyable:

| Tag | Contract outcome | outcome / dispatch / error class | No-send attested |
| --- | --- | --- | --- |
| `credentials_unavailable` | refused | timed_out / not_dispatched / unavailable | yes |
| `provider_invalid_request`, `provider_too_large`, `authentication_failed`, `permission_denied`, `not_found` | refused | failed / dispatched / permanent | no |
| `throttled`, `overloaded` | refused | failed / dispatched / retryable | no |
| `provider_error`, `malformed_response` | unknown | unknown / dispatched / unclassified | no |
| `provider_timeout`, `timeout` | unknown | timed_out / unknown / unclassified | no |
| `transport`, `adapter_error` | unknown | unknown / unknown / unclassified | no |

`Elzoo.AiEmbedding.Retry.next/4` owns only this family's failure-tag to
neutral delivery mapping and delegates the shared decision, backoff and
inclusive deadline check to `Elzoo.RetryTimeout.next/4`. The embedding
family's no-send set remains credentials-only, and the two Pieces stay
independently installable without duplicating retry policy.

`throttled` and `overloaded` are provider-reported rejections after the request
reached transport (the family rule of ELZ-079 amendment 1): they reach the
caller with the provider's `retry_after` and are **not redispatched by
default**. A caller that retries submits a new logical request reference,
accepting that the first request may have been processed. Only
`credentials_unavailable` is retried automatically, after `:rearm`, within the
policy and the deadline; `unknown` is never retried, in every policy mode.

The stop of a provider call begins at `total_timeout_ms`. A call whose answer
or crash has not reached its guard when the guard acts on the stop is ended and
is the tag `timeout`, like a transport timeout after the request was sent. An
answer or crash that reaches the guard before it acts on the stop, or behind
the stop, is returned instead, in both forms; under a named supervisor, so is
one that the call gives inside the 500 ms window after the deadline, while the
supervisor ends it (ELZ-507 P4).

## Conformance kit

`Elzoo.AiEmbedding.Conformance` holds provider-neutral scenarios (single and
multiple inputs, reversed indices, fewer, more, duplicated and out-of-range
indices, wrong length, a null element, an element beyond float32, non-unit
vectors, another served model, usage omitted, malformed 2xx, timeout after send,
throttled, overloaded, server error), the neutral items each success stub lists
(`items/2`) and plain check functions returning `:ok` or `{:error, scenario,
reason}`. A provider's own test encodes the items in its documented format and
passes the observed request count; the kit has no ExUnit or test-only
dependency.

`deadline_scenarios/0` holds `:stall_past_total` apart from `scenarios/0`: the
provider's test configures `deadline_options/0` (`receive_timeout_ms` 1,000,
`total_timeout_ms` 2,000), its stub keeps the response open (a plug that sleeps
in steps of `drip_interval_ms/0`, or a loopback socket that sends one body byte
every `drip_interval_ms/0`), and `check_deadline/4` requires one request,
`{:unknown, :timeout}` within 3,000 ms of `:dispatch` and the exchange stopped
(the plug's process dead, or the socket closed by the client). `scenario/1`,
`request/3`, `stub/2` and `items/2` resolve the deadline id too; the kit keeps
no stub server and no process.

## Grounding, operations and limits

- Type/contract check: pinned Cure compiles the outcome decision; the
  `delivery/effect-intent` Binding checks the failure table and the no-send set
  at build time. Not a proof of provider behaviour.
- Tests (`test/elzoo/ai_embedding_call_supervisor_test.exs`): `call_supervisor`
  accepts `nil`, `:owner`, a pid and the name forms and refuses every other
  value; the Config keeps it; a stop of the `Task.Supervisor` that runs the send
  (`Supervisor.stop/1`, or its parent killed) ends only after the provider call
  has ended, for every accepted form naming that supervisor (its pid, an atom
  name, `{:global, n}`, `{:via, Registry, n}`, `{name, node()}`) and `:owner`.
  Finite scenarios, not proofs.
- Tests (`test/elzoo/ai_embedding_test.exs`, scripted test provider, volatile
  Memory store): call path, the conformance kit, local refusals, the payload
  bound at exactly 65,536 and 65,537 bytes, response defects, the tolerance edge,
  retries, one identity one send, the classification table against Cure, sink
  failures, descriptor compatibility, configuration and redaction, the
  batch-size example and a source audit of this Piece's own files.
- Tests (`test/elzoo/ai_embedding_deadline_test.exs`), through the adapter: a
  call that never returns and a call that drips below the receive timeout both
  end `unknown{timeout}` at `total_timeout_ms` with the call's process dead; a
  call within the bound completes; a raise, throw or exit inside it, a crashed
  process linked to it and a kill of it are the tag `adapter_error` with no
  credential in the logs; a send task shut down or killed during the call takes
  the call with it; the send task is never linked to the call and its trap-exit
  flag is not changed (with an exit-signal stress); by default the call takes no
  slot; with `call_supervisor: :owner` and `call_supervisor: sup` the call is
  the supervisor's child, and `Supervisor.stop/1` or the parent's death ends
  only with a trapping call dead (also under the deprecated
  `shutdown: :brutal_kill`); every fallback (`:owner` heads, values that do not
  commit a start, a start reply naming another process) runs the call once in
  the plain form; the name forms; the caller invariants on all paths for a
  normal call, a crash, an overrun and a killed call; `decode/2` runs in the
  send task; an exit signal from a third process to the guard does not end the
  call; no credential in the logs on the supervised paths, with SASL reports on
  and shown to be captured; the review cases of the shared guard
  (`abandoned_start_leaves_nothing`, `start_reply_names_another_process`,
  `forged_identification`, `result_behind_the_stop`,
  `suspended_guard_is_killed`, `guard_killed_mid_call`,
  `guard_killed_in_the_stop_wait`, `unlinked_then_stalls`,
  `provider_unlinks_itself`), with the sender's elapsed time, mailbox and
  monitors and stand-ins that are asked for the child's release; a start
  refused late and a slow supervisor lookup leave the call only the time left;
  a start still pending at the bound, and a release that the supervisor never
  answers, are a timeout with no provider call; a connected loopback peer by
  name and by pid; the `total_timeout_ms` edges; the kit's deadline check.
  Finite scenarios, not proofs.
- Upstream contracts: the ready `core/effect`, `delivery/effect-intent`,
  `delivery/retry-timeout`, `integration/ai-model` and `runtime/bounded-call`
  Contracts (its properties P1 to P9, with P6a, P6b, P8b and P8c, E-1 and E-2,
  and its Limits); Jason; Cure, Elixir and OTP (`:crypto` HMAC).
- Telemetry `planned` (no Elzoo event). Config `supported` at construction only.
  Control `not_applicable`: dispatch, rearm and expiry are the EffectIntent
  owner's Control; a deadline cannot erase a dispatched call.
- The total bound covers `call/2` only: the credential Need, `translate/2`,
  `decode/2` and the response checks run outside it.
- Return time: each `runtime/bounded-call` run returns within its own
  deadline plus its second bound of 5,000 ms (ELZ-507 P6a), whatever the
  supervisor does. With `nil` and `:owner` the send makes one run, so the call
  part of the send returns within `total_timeout_ms` + 5,000 ms. With a pid or
  a name, the supervised run can give `:not_started` as late as about
  3,000 ms after the deadline (the guard's cleanup bound); the send then makes
  a second, plain run with the time left, which after the deadline is none:
  that run never starts the call (ELZ-507 P4), and it has its own cleanup and
  second bound. The credential Need, `translate/2`, `decode/2` and the
  response checks run outside these bounds. With a remote supervisor, a full
  distribution buffer can suspend the guard and the send task, and a receive
  deadline does not run during that suspension, so the bounds hold only as far
  as the distribution channel lets them run (ELZ-507 Limits).
- Under a named supervisor the call may still run, and its answer or crash be
  returned, for up to 500 ms after `total_timeout_ms` (ELZ-507 P4).
- The send task's death is seen through a monitor, so the call may run briefly
  after it (ELZ-507 P5 and Limits).
- The call's process is down before a normal return (ELZ-507 P6) except as
  ELZ-507's Limits state: a call inside a long native call ends only when that
  call returns, and past the second bound the send returns without having seen
  it end.
- The credential on a remote node: with `call_supervisor` as a remote pid, as
  `{name, node}` for another node, or as a name (`{:global, n}`,
  `{:via, mod, n}`) that `GenServer.whereis/1` resolves to a pid on another
  node, the call runs on that node, unchecked, with the call's arguments, the
  credential included (ELZ-507: a remote value is used as given and the work
  runs on that node). A host that keeps the credential on its own node names a
  local supervisor.
- A remote partition: a remote call that traps exits can keep running there,
  holding its provider connection and the credential, and its slot release is
  not confirmed (ELZ-507 Limits).
- What does not wait: a direct kill of the named supervisor does not wait for
  the call, and `:owner` that falls back to the plain form gives no P9 (ELZ-507
  P9 and Limits).
- Not supplied: chunking, storage, similarity, int8 or binary dtypes, base64
  encoding, batch-mode submission, caching, model aliases.

## Changes

- **2026-12-23 (breaking):** two changes in `Adapter.send_effect/1`.
  1. An attempt that ends with the tag `adapter_error` outside the provider
     exchange (a binding digest that does not match, arguments that do not
     decode, a failed dispatch-time check, or an exception in the send) now
     gives the sink its one delivery,
     `{:outcome, attempt_id, {:unknown, :provider_error}}`; before, the sink
     got nothing for it. The return value and the settlement are
     unchanged, and a failure before the exchange still reads no credential
     and calls no provider. A completed outcome reaches the sink only after
     its envelope is built, so one attempt never delivers both a completed and
     an unknown outcome.
  2. `key` and `attempt_id` must be binaries. **What breaks:** a direct call
     of `send_effect/1` with a `key` or an `attempt_id` that is not a binary
     (`nil` or an atom, for example) is now refused first: it returns
     `{:error, :adapter_error, _}` with no sink delivery, no credential read
     and no provider call. Before, such a call ran on: with the credential
     unavailable it returned `credentials_unavailable` and delivered that
     refusal, and with a provider that answered the sink received the
     completed outcome before the envelope failed to seal. A request without
     a Config returns the tag with no delivery, as before.

  **To move:** pass a binary `key` and a binary `attempt_id`;
  `delivery/effect-intent` already does, so a host that sends through it has
  nothing to change. A sink that assumed an `adapter_error` attempt is silent
  must now accept its `unknown` delivery.

- **2026-12-15 (breaking):** `configure/1` now rejects duplicate keyword keys with `{:error, :configuration}`, and `Elzoo.AiEmbedding.Descriptor.normalization/1` short-circuits extreme component/sum magnitudes with conservative overflow-safe cutoffs (`abs(x) > 2.0` / partial sum `> 4.0`) and validates proper lists so extreme float64 magnitudes (e.g. `1.0e200`) or improper lists return `:none` instead of raising (#1737, #1757). **To move:** pass unique keyword keys to `configure/1`.

- **2026-12-14 (breaking):** `Elzoo.AiEmbedding.Request.decode/2` now checks
  `"version"` with strict integer equality (`=== 1`) instead of `== 1`,
  refusing JSON float `"version": 1.0` with `{:error, :invalid_request}`.
  **To move:** encode `"version"` as integer `1` in embedding request payloads.
- ELZ-535 (#1114, non-breaking): an optional input is added; nothing accepted
  before is refused, and no result changes. `configure/1` takes
  `call_supervisor` (`nil` by default, `:owner`, a pid, or a name: an atom,
  `{:global, n}`, `{:via, mod, n}` or `{name, node}`) and keeps it in the
  Config. On this revision it has no other effect, because every provider call
  runs inside the send task. It is the sequencing step that lets
  `assembly/knowledge-ingest` (ELZ-536) name its supervisor before ELZ-478
  moves the call out of the send task. How to move: nothing to do.
- ELZ-478 (#1114, breaking): each provider call is bounded in total by the new
  `total_timeout_ms` (1..3,600,000, default 600,000), and `call_supervisor`
  takes effect. What breaks:
  1. A provider call that has not answered when its stop begins, at
     `total_timeout_ms` (600,000 by default), is ended and is now
     `{:unknown, :timeout}`, unless its answer or crash reaches the guard
     before the guard has ended it: one queued before the guard acts on the
     stop (in both forms), or under a named supervisor one given inside the
     500 ms window after the deadline, is returned instead (ELZ-507 P4).
  2. `call/2` runs in a process of its own through `runtime/bounded-call`,
     not in the send task itself. By default (the plain form) no
     supervisor's stop waits for it. Its process is down before the send
     returns (ELZ-507 P6, within ELZ-507's Limits); a send task that dies
     while the call is in flight is seen through a monitor, so the call may
     briefly outlive it (ELZ-507 P5).
  3. With `call_supervisor`, each call that runs under the named
     `Task.Supervisor` takes one child slot of it while it runs. When that
     supervisor is at `max_children` (also when the send tasks under it fill
     it), the call runs in the plain form instead, with the time left of
     `total_timeout_ms` (after the deadline none, and the call does not
     start): no slot, and no stop of that supervisor waits for it.

  How to move:
  1. Set `total_timeout_ms` (up to 3,600,000) if calls legitimately run
     longer.
  2. A host-written provider does its exchange in the calling process.
  3. Recopy `integration/ai-embedding-openai` at its revision from this set of
     tasks.
