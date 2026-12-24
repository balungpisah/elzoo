# integration/ai-batch

The batch job mode of the `integration/ai-model` family for text requests:
submit a bounded set of `integration/ai-text` requests under caller-chosen item
ids, read the job's state, read bounded result pages joined by item id, and
cancel. Provider Pieces (the first is `integration/ai-batch-anthropic`) implement
`Elzoo.AiBatch.Provider`; a consumer copies the interface plus only the providers
it uses. Uses the family core's `job_ref` and `job_state`. Apache-2.0.

## Operations

| Operation | Kind | Path |
| --- | --- | --- |
| `submit` | write | `admit_submit/2`, then the `delivery/effect-intent` owner with a submit Binding (`Elzoo.AiBatch.SubmitAdapter`) |
| `cancel` | write | `admit_cancel/2`, then the owner with a cancel Binding (`Elzoo.AiBatch.CancelAdapter`) |
| `status` | read | `status(config, job_ref)`, call-scoped |
| `results` | read | `results(config, job_ref, cursor, join)`, call-scoped |

### Construction

`Elzoo.AiBatch.configure/1` builds the trusted Config: `submit_binding` and
`cancel_binding` (modules using `Elzoo.AiBatch.Binding` with `operation: :submit`
and `:cancel`; the provider account enters the intent key), `tenant`, `provider`
and its `provider_config`, the injected credential Need, the **submission store
capability** (`submissions: {module, server}`, see below), the model allowlist, the result sink and the
bounds: `max_output_tokens` (per item), `max_items` (1 to the provider's cap),
`max_create_wire_bytes` (1 to the provider's cap, measured on the exact encoded
create body), `max_submission_bytes`, `max_item_bytes` (at most 65,536),
`page_size` (1..1,000), `max_line_bytes`, `max_scan_bytes`,
`receive_timeout_ms` (1..600,000, default 120,000: the provider's inactivity
bound of one wait for data), `store_timeout_ms` (1..60,000, default 5,000: one
submission-store fetch runs through `runtime/bounded-call` in the plain form on
the send task's node, and its stop begins at this bound) and
`total_timeout_ms` (1..3,600,000, default 600,000: the whole of each provider
call, whose stop begins at this bound; no ordering rule against
`receive_timeout_ms`), and the optional
`call_supervisor`: `nil` (the default), `:owner`, a pid or a name of a
`Task.Supervisor` (an atom other than `nil`, `true`, `false` and `:owner`,
`{:global, n}`, `{:via, mod, n}` with `mod` an atom, or `{name, node}` with
both atoms; any other value is `{:error, :configuration}`), which names where
each provider call runs (below); the store fetch always runs on the send task's
node. Fixed for the Config's lifetime.

**Total bound of each provider call.** `submit/2`, `cancel/2`, `status/2` and
`results/3` each run through `runtime/bounded-call` (ELZ-507) with
`timeout_ms` = `total_timeout_ms`, in a process of its own, never in the caller
(the send task for the two writes, the host's process for the two reads); this
Piece keeps no guard of its own. The store fetch runs through it too, with
`store_timeout_ms`, but always in the plain form on the send task's node
(Submit, below). Where a provider call runs:

- `call_supervisor: nil`: the plain form, `Elzoo.BoundedCall.run(fun,
  timeout_ms)`. It takes no slot of any supervisor, and no supervisor's stop
  waits for the call.
- `:owner`: `supervisor: :owner`, the `Task.Supervisor` at the head of the
  caller's `$ancestors` (as for a task of `Task.Supervisor.async_nolink/3` like
  the EffectIntent owner's send task); `runtime/bounded-call` runs the plain
  form itself when there is none or it refuses the start.
- A pid or a name: `supervisor:` that value. On `{:error, :not_started}` (the
  value does not name a live local `Task.Supervisor`, the supervisor is at
  `max_children` or absent, or the start did not commit; the callback never
  ran, ELZ-507 P8b, P8c), the plain form runs with the time left of
  `total_timeout_ms`, so the callback runs at most once and no error of the
  first attempt reaches the caller; after the deadline no time is left, and
  that run never starts the callback (ELZ-507 P4). Each call that runs under a
  supervisor is a temporary child of it and takes one of its slots while it
  runs; a call in the plain form takes none.
- The bound covers the start of the call under a supervisor too (ELZ-507
  P6a).

The results: `{:ok, value}` is the callback's answer, handled as before.
`{:error, :crashed}` (a raise, throw or exit inside the callback, or an end of
its process before it answered) is `adapter_error` for the writes and
`{:error, :provider_error}` for the reads. The stop of a call begins at its deadline. An answer or crash that reaches the
guard before the work is ended wins, in either form, including one queued
behind the stop; otherwise the call gives `{:error, :timeout}`:
`{:unknown, :timeout, %{orphans: []}}` for submit, `{:unknown, :timeout}` for
cancel and `{:error, :timeout}` for status and results (the caller keeps its
join unchanged). Under a named supervisor the guard ordinarily gives the
supervisor up to 500 ms to end the work before it kills it directly, so a
supervised call may still answer in that window. Crossing the deadline is
therefore not a guaranteed failure (ELZ-507 P4). The bound covers the upload of the create body
too, which a receive timeout does not.

What the caller, the call and a named supervisor get is
`runtime/bounded-call`'s, cited by its property names:
- no link to the caller, whose trap-exit flag is never read or changed (P1);
- no reply, `:DOWN` or `:EXIT` message and no monitor left in the caller (P2);
- a crash as a result (P3);
- the bound: the stop begins at the deadline, and an answer or crash that
  reaches the guard before the work is ended wins (P4);
- the call ended once the caller is down, which it may briefly outlive (P5);
- the callback's process down before a normal return, within the Limits below
  (P6, with P6a and P6b);
- `$callers` (P7);
- a single start with identification (P8b, P8c);
- the callback watched through a monitor (E-2);
- an orderly stop of the named supervisor waits for the call (P9).

A provider does its whole exchange in the callback's process (or in processes
linked to it).

### Submit

The declaration (capability `integration/ai-batch`, operation `submit`, command
schema `elzoo/ai-batch-submission` v1, explicit `idempotency_key` = the dispatch
identity, deadline) carries `{"version": 1, "model", "items": [{"item_id",
"request"}], "provider_options"?}`. Item ids match `^[A-Za-z0-9_-]{1,64}$` and are
unique; every item uses the submission's model; each request is decoded and
checked by the text interface (`Elzoo.AiText.Request.decode/2`,
`Elzoo.AiText.check/2`, the item provider's pure translation), so an item is
admitted exactly when the same synchronous request would be. Provider options
are declared by the provider and validated; anything else is `invalid_request`.

`admit_submit/2` prepares the provider's create body **once** and returns
`{:ok, %{key, identity, arguments, deadline, binding_digest, manifest_digest,
staged, submission}}` or `{:error, {:refused, reason, %{retry_after: nil,
orphans: []}}}` (`invalid_request | unsupported_feature | too_large`) **before any
intent, credential read or request**, or `{:error, :declaration}`.

**Manifest arguments and the submission store.** The EffectIntent arguments are
bounded at 65,536 bytes and its `adapter_context` lives in owner state, so the
intent arguments are a canonical manifest `{version, model, item_count,
wire_bytes, wire_sha256, provider_meta}` naming the **exact provider create
body** (`staged`) and the provider's non-secret request metadata (for Anthropic,
the outer beta header value). The host stages `staged` in its store
(`Elzoo.AiBatch.Staging.put(staging, admission)`) and configures `submissions:
{Elzoo.AiBatch.Staging, pid_or_name}`. `configure/1` accepts only `{module,
server}` with `module` implementing `Elzoo.AiBatch.SubmissionStore` and `server` a
pid or a registered name; a function or any other term is refused, so the Config
(the owner's `adapter_context`) cannot hold staged bytes or a closure capturing
them. Inside the send task, before the credential is read, the Adapter fetches
the body for its intent key, binding digest and manifest digest through
`runtime/bounded-call` under `store_timeout_ms`, always in the plain form:
the Adapter invokes `module.fetch/3` on the send task's node, whatever
`call_supervisor` names, so a store registered by name on that node is found
as before. Where the intent key and digests go from there is the
host-supplied store's decision (a remote `server` pid, for example, receives
them). The send task keeps no reply, `:DOWN` or `:EXIT` message of the fetch.
A store that blocks, raises, exits, is killed or answers anything but
`{:ok, bytes}` with binary `bytes` before its process is ended is the same
local failure as a missing body; the fetch's stop begins at
`store_timeout_ms`, and an answer that reaches the guard before the fetch
process is ended is still taken (ELZ-507 P4). With the fetched body the Adapter checks its length
and SHA-256 against the manifest and hands **exactly those bytes** to the
provider's `submit/2`; nothing is translated or encoded at dispatch. A missing or
substituted body sends nothing and is reported `unknown{provider_error}`: the
batch Adapter has no no-send tag for it. After a host restart the staged
bytes are gone unless the host persisted them. SHA-256 collision resistance is an
upstream assumption. `submission` (the canonical submission) is what the caller
keeps to build its result join.

Delivered outcome (volatile sink, once per attempt):
`{:submitted, %{job_ref, item_count, orphans}}`,
`{:refused, reason, %{retry_after, orphans}}` (`credentials_unavailable |
invalid_request | too_large | authentication_failed | permission_denied |
not_found | throttled | overloaded`) or `{:unknown, reason, %{orphans}}`
(`timeout | transport | malformed_response | provider_error`). `orphans`
(`%{kind, provider_ref}`) lists provider files a multi-step provider left behind
when creation was refused or unknown; it is present on every outcome.

### Cancel

The declaration (operation `cancel`, schema `elzoo/ai-batch-cancel` v1,
`idempotency_key` = the caller's cancel identity, at most 120 bytes) carries
`{"version": 1, "job_ref": {...}}` (provider job id 1..256 bytes, the family core's bound
`Elzoo.AiModel.Job.max_provider_job_id_bytes/0`, which submit, `status`, `results` and cancel share). The intent identity joins the provider job id
and the cancel identity, so one cancel identity names one job. Its last part has one of
two forms:

- joined, `<byte length of the job id>:<job id>:<cancel identity>`, when that text is
  at most 256 bytes (the bound of an intent identity part). Every job id of at most
  128 bytes is in this form whatever the cancel identity, with the same intent key
  as before the job id bound became 256 bytes;
- digest, `sha256:<lowercase hex SHA-256 of the job id>:<cancel identity>`, when the
  joined text would be longer (a job id over 128 bytes with a long enough cancel
  identity).

A joined part begins with a digit and a digest part with `s`, so the two forms never
name the same part. Outcomes:
`{:cancelled, job_state}` (the provider acknowledged), `{:refused, reason,
%{retry_after}}` or `{:unknown, reason}`; a timeout or connection loss after the
request was sent is `unknown`, never "not cancelled". A status observation of
`:ending` or `{:ended, _}` lets the caller decide its business state but is **not**
a ground: it does not prove that this attempt caused it.

### Failure table and retries

Submit and cancel use ELZ-079's Cure decision `Elzoo.AiTextOutcome` unchanged
(both Bindings compile its static table; `configure/1` checks it against Cure).
Both Bindings attest the text interface's no-send set
(`Elzoo.AiText.Outcome.no_send/0`, today `credentials_unavailable` and
`input_unavailable`), of which the batch path reaches only
`credentials_unavailable`, the one result that may be retried after `:rearm`
(`Elzoo.AiText.Retry.next/4`); `throttled` and `overloaded` are
failed/dispatched/retryable and **not** redispatched by default (ELZ-079
amendment 1); `unknown` is never retried. A lost submit or cancel stays unknown:
the owner refuses a second dispatch of the same identity without a ground, and no
provider in this slice offers a caller tag or receipt to reconcile by.

### Status and results

`status/2` returns `{:ok, %{state: job_state}}` or `{:error, reason}`,
`reason` in `read_reasons/0` (`timeout` when the provider call's stop, which
begins at `total_timeout_ms`, ended it before its answer reached the guard;
see "Total bound of each provider call"). `results/4` returns `{:ok, %{items, next, join}}`
or `{:error, reason}`, `reason` in `results_reasons/0` (adds `malformed_page`,
`result_line_limit`, `result_scan_limit`).

- `cursor` is the ordinal of the first result line; it must equal the join's next
  cursor (pages are contiguous). `next` is the following cursor or `:done`.
- Every byte read in one call, including lines skipped before the cursor, counts
  against `max_scan_bytes`; a line over `max_line_bytes` is `result_line_limit`.
  A provider without paging re-reads from the start each page, so under a scan
  bound smaller than the result file a deep cursor is `result_scan_limit`.
- Items: `{item_id, {:succeeded, completed} | {:errored, class} | :cancelled |
  :expired}`; `class` is `invalid_request | provider_error | malformed_response`
  (a succeeded result that fails decoding may have been billed).
- `Elzoo.AiBatch.Join` (pure, carried by the caller, built from the submitted
  submission) joins by item id only: an unknown id or one already seen in this or an
  earlier page refuses the whole page with the join unchanged. `Join.missing/2`
  returns the absent ids only after `:done` of an `{:ended, _}` job; a missing
  item is never succeeded.
- `completed` is the text interface's `completed{content, tool_proposals,
  structured, finish, usage, provenance}`, built by `Elzoo.AiBatch.Completion`
  with the same checks as the synchronous Adapter (the ready text interface is
  unchanged); per-item usage is the family usage value (`:unknown`, never zero);
  no price is computed.

## Invariants

- One request per submit, cancel, status and results call.
- The credential comes only from the injected Need and never appears, with a
  prompt or output, in a result, error, inspect value, log, owner state or event;
  the staged bytes never appear in owner state (checked on the external term
  format of the owner state, which includes function environments).
- The bytes sent on submit are byte-identical to the body the admission manifest
  names.
- Tool proposals are inert data; structured output is validated.

## Conformance kit

`Elzoo.AiBatch.Conformance` holds provider-neutral scenarios (submit accepted,
lost and throttled; a status sequence; mixed, unknown-id, duplicate-id and
missing results; cancel accepted and lost; 401 and 404) and plain checks. A
provider's own test realizes each stub meaning in its documented format.

`deadline_scenarios/0` holds `:submit_stall`, `:cancel_stall`, `:status_stall`
and `:results_stall` apart from `scenarios/0`: the provider's test configures
`deadline_options/0` (`receive_timeout_ms` 1,000, `total_timeout_ms` 2,000),
its stub keeps the response open (a plug that sleeps in steps of
`drip_interval_ms/0`, or a loopback socket that sends one body byte every
`drip_interval_ms/0`), and `check_deadline/4` requires one request, the overrun
result within 3,000 ms and the exchange stopped (the plug's process dead, or
the socket closed by the client). The kit keeps no stub server and no process.

## Grounding, operations and limits

- Type/contract check: pinned Cure compiles the reused outcome decision; both
  Bindings' static table is checked equal to it at construction.
- Tests (`test/elzoo/ai_batch_test.exs`, scripted providers, volatile Memory
  store): the operations, refusals and bounds above, orphans, lost writes and
  refused second dispatches, staging, every job state, joins, bounds, a
  completion equality corpus against the synchronous text path (text, finishes,
  tool proposals well-formed and malformed, structured valid, invalid and
  missing, usage absent, request id absent, malformed responses), redaction and
  a source audit. Tests (`test/elzoo/ai_batch_deadline_test.exs`): each of the
  four provider calls that never returns ends at `total_timeout_ms` with its
  process dead; a results call that drips below the receive timeout is ended
  too; a caller that traps exits keeps no message from a read; a caller is never
  linked to the call and its trap-exit flag is not changed during it (the
  design control); 100 exit signals sent while the call is in
  progress (the call reports that it entered) each end the caller and the call,
  100 sent after the read returned each find trap-exit false and no `:EXIT`
  message, and 500 jittered signals check the same per run (a stress, not a
  detector of a narrow trap window); calls within the
  bound give their normal results; a raise, throw or exit inside a callback, a
  crashed process linked to it and a kill of it give the existing results with
  no credential in the logs, in a trapping and a non-trapping caller; a reader
  shut down or killed takes the callback's process with it, and a trapping
  caller keeps another link's EXIT; a cancel write in a trapping process keeps
  no message of the call; the `call_supervisor` edges; by default the call
  takes no slot of the caller's `Task.Supervisor`; with the option the
  callback's process is the supervisor's child, and a stop of the named
  supervisor (`Supervisor.stop/1` of the one running a cancel send with
  `:owner`, `Supervisor.stop/1` or a killed parent of the one named for a
  reader outside it, and under the deprecated `shutdown: :brutal_kill`)
  returns with a callback that traps exits dead, also while its guard is
  suspended; a normal call leaves no child behind and a killed guard is a
  crash of that call only; every fallback case (`:owner` heads, dead pid,
  Agent, `DynamicSupervisor`, a false `Task.Supervisor`, a name, none,
  `max_children`) runs the callback once in the plain form; the name forms and
  check-then-call; a start whose outcome is unknown runs the callback once; on
  both paths the caller keeps no message or monitor of the call after each
  operation and is never linked to the guard; an exit signal from another
  process does not end the call; the store fetch leaves a trapping caller no
  message whether it answers, raises, exits or never answers, and a fetch
  killed in its process is the missing-body result with the caller alive; a
  start refused 2,400 ms into the budget leaves the plain run only the time
  left; a release that is never answered exhausts the budget with no
  callback; a start still pending in a suspended `Task.Supervisor` at the
  bound is a timeout, and the late start never invokes the callback; a store
  registered by name on the caller's node is found while the submit runs on a
  loopback peer under a remote `Task.Supervisor`; the
  review cases of the shared guard (`start_reply_names_another_process`,
  `provider_unlinks_itself`, `abandoned_start_leaves_nothing`,
  `forged_identification`, `result_behind_the_stop`,
  `suspended_guard_is_killed`, `guard_killed_mid_call`,
  `guard_killed_in_the_stop_wait`, `unlinked_then_stalls`); the
  `total_timeout_ms` edges; the
  kit's deadline check. Finite scenarios, not proofs; equality is claimed for
  the corpus only.
- Upstream: the ready `core/effect`, `delivery/effect-intent`,
  `delivery/retry-timeout`, `integration/ai-model` and `integration/ai-text`
  Contracts; Cure, Elixir, OTP (`:crypto`). The total bound and
  the store fetch's bound rely on the ready `runtime/bounded-call` Contract
  (ELZ-507: its properties P1 to P9, with P6a, P6b, P8b and P8c, E-1 and E-2,
  and its Limits).
- Telemetry `planned`; Config `supported` at construction only; Control
  `not_applicable` (the owner's Control covers dispatch, rearm and expiry; cancel
  is a request to the provider, not a local drain).
- The total bound covers the provider call only (the submission-store fetch
  has its own `store_timeout_ms`). A multi-step provider killed during a
  submit cannot report its orphans: the overrun reports `orphans: []`. No such
  provider exists in this repository.
- Return time: each `runtime/bounded-call` run returns within its own
  deadline plus its second bound of 5,000 ms (ELZ-507 P6a), whatever the
  supervisor does. The store fetch, and a provider call with `nil` or
  `:owner`, is one run. With a pid or a name, the supervised run of a provider
  call can give `:not_started` as late as about 3,000 ms after the deadline
  (the guard's cleanup bound); the caller then makes a second, plain run with
  the time left, which after the deadline is none: that run never starts the
  callback (ELZ-507 P4), and it has its own cleanup and second bound. The
  credential Need and the checks of the answer run outside these bounds. With
  a remote supervisor, a full distribution buffer can suspend the guard and
  the caller, and a receive deadline does not run during that suspension
  (ELZ-507 Limits).
- The caller's death is seen through a monitor, so the callback may run
  briefly after it (ELZ-507 P5 and Limits). The callback's process is down
  before a normal return (ELZ-507 P6) except as ELZ-507's Limits state: a
  callback inside a long native call ends only when that call returns, and
  past the second bound the caller returns without having seen it end.
- The credential on a remote node: with `call_supervisor` as a remote pid, as
  `{name, node}` for another node, or as a name that `GenServer.whereis/1`
  resolves to a pid on another node, the provider callback runs on that node,
  unchecked, with its arguments, the credential and (for submit) the create
  body included; the Adapter invokes the store fetch on the send task's
  node. A remote callback
  that traps exits can keep running there across a partition, and its slot
  release is not confirmed (ELZ-507 Limits).
- A direct kill of the named supervisor does not wait for the call, and
  `:owner` that falls back to the plain form gives no P9 (ELZ-507 P9 and
  Limits).
- Provider job id: 1..256 bytes, the family core's one bound
  (`Elzoo.AiModel.Job.max_provider_job_id_bytes/0`) at submit, `status`, `results` and
  cancel. The cancel intent identity names a job id by its joined form while that
  part fits 256 bytes and by its SHA-256 otherwise (see Cancel); two job ids in the
  digest form with one cancel identity are told apart only under SHA-256 collision
  resistance, an upstream assumption.
- Not supplied: poll scheduling, durable job storage, webhooks, embeddings or
  other endpoints in batch, cost computation, retention beyond the provider's
  window.

## Changes

- **2026-12-24 (breaking):** three changes in `SubmitAdapter.send_effect/1`
  and `CancelAdapter.send_effect/1`.
  1. An attempt that ends with the tag `adapter_error` through an exception
     outside the provider exchange (for example a request without its
     `binding`) now gives the sink its one delivery: for submit
     `{:outcome, attempt_id, {:unknown, :provider_error, %{orphans: []}}}`,
     for cancel `{:outcome, attempt_id, {:unknown, :provider_error}}`. Before,
     the sink got nothing for it. The return value and the settlement are
     unchanged.
  2. A provider answer whose result cannot be built or sealed is one
     `unknown{provider_error}` delivery; for submit it keeps the orphans the
     provider reported. Before, the sink received the completed outcome
     (`submitted` or `cancelled`) and the attempt still returned
     `adapter_error`, so the sink and the settlement disagreed. A completed
     outcome now reaches the sink only after its envelope is built.
  3. `key` and `attempt_id` must be binaries. **What breaks:** a direct call
     of `send_effect/1` with a `key` or an `attempt_id` that is not a binary
     returns `{:error, :adapter_error, :ai_batch}` with no sink delivery, no
     store fetch, no credential read and no provider call. Before, such a
     call ran on and delivered to the sink under that key.

  **To move:** pass a binary `key` and a binary `attempt_id`;
  `delivery/effect-intent` already does, so a host that sends through it has
  nothing to change. A sink that assumed an `adapter_error` attempt can be
  silent must accept its `unknown` delivery, and a sink must no longer expect
  a completed outcome for an attempt that settles `adapter_error`.

- **2026-12-15 (breaking):** Hardened `configure/1` and `Completion` (#1737, #1757):
  - `configure/1` now rejects duplicate keyword keys with `{:error, :configuration}` and caps `:max_line_bytes` to the provider's optional `capabilities.max_line_bytes` ceiling (when declared, e.g. `4_194_304` for `integration/ai-batch-anthropic`).
  - `Completion` now marks tool proposals with a missing or invalid `id` as `malformed: :invalid_id` (`arguments: nil`) instead of returning `id: nil, malformed: nil`.
  - **To move:** pass unique keys and a provider-supported `max_line_bytes` to `configure/1`, and handle `malformed: :invalid_id` in batch completion consumers.

- **2026-12-10 (breaking):** `Elzoo.AiBatch.Completion` parity with `integration/ai-text`:
  - Tool proposal and structured output validation now report `:budget_exceeded` (`malformed: :budget_exceeded` / `{:invalid, :budget_exceeded}`) instead of falling through to `:invalid_json` when `Elzoo.AiText.Schema` exceeds checker budget; tool schemas are compiled once per completion instead of once per proposal, and completions with more than 256 tool proposals are rejected as `{:failure, :malformed_response}`. **To move:** handle `:budget_exceeded` in batch completion consumers.

- ELZ-480 (#1114, breaking): each provider call (submit, cancel, status,
  results) is bounded in total by the new `total_timeout_ms` (1..3,600,000,
  default 600,000), and the new optional `call_supervisor` names where it
  runs. Described as it stands since ELZ-513 moved the bound onto
  `runtime/bounded-call` (that change added no break of its own). What breaks:
  1. The stop of a submit, cancel, status or results call now begins at
     `total_timeout_ms` (600,000 by default). An answer or crash that reaches
     the guard before the work is ended wins, in either form, including one
     queued behind the stop; otherwise the call gives the timeout result.
     Under a named supervisor the guard ordinarily gives the supervisor up to
     500 ms to end the work before it kills it directly, so crossing the
     deadline is not a guaranteed failure (ELZ-507 P4).
     Before, an upload had no time bound, and a receive only had the per-wait
     bound.
  2. The four provider callbacks run in a process of their own, not in the
     caller: `runtime/bounded-call`'s work process, linked to its guard and,
     under a named supervisor, that supervisor's child. By default (the plain
     form) no supervisor's stop waits for it. Its process is down before the
     caller returns (ELZ-507 P6, within ELZ-507's Limits); a caller that dies
     while a call is in flight is seen through a monitor, so the callback may
     briefly outlive it (ELZ-507 P5).
  3. With `call_supervisor`, each call that runs under the named
     `Task.Supervisor` takes one child slot of it while it runs. A call that
     runs in the plain form instead (the supervisor at `max_children`, among
     the fallback cases above) takes no slot, and no stop of that supervisor
     waits for it.

  How to move:
  1. Set `total_timeout_ms` (up to 3,600,000) for large submissions or deep
     scans on slow links.
  2. A host-written provider does its exchange in the calling process.
  3. Recopy `integration/ai-batch-anthropic` at its revision from this set of
     tasks.
