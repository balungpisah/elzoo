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
submission-store fetch runs in an isolated task killed at this bound) and
`total_timeout_ms` (1..3,600,000, default 600,000: the whole of each provider
call; no ordering rule against `receive_timeout_ms`). Fixed for the Config's lifetime.

**Total bound of each provider call.** `submit/2`, `cancel/2`, `status/2` and
`results/3` each run in a process of their own, never in the caller (the send
task for the two writes, the host's process for the two reads), and the caller
is never linked to it. The caller starts a guard with `spawn_monitor/1`; the
guard traps exits, monitors the caller and runs the callback in a process
linked to the guard. When the call has not returned within `total_timeout_ms`,
the caller tells the guard to stop, the guard kills the callback's process, and
submit is `{:unknown, :timeout, %{orphans: []}}`, cancel `{:unknown, :timeout}`,
and `status/2` and `results/4` return `{:error, :timeout}` (the caller keeps its
join unchanged). The bound covers the upload of the create body too, which a
receive timeout does not. A raise, throw or exit inside a callback, or an exit
of its process before the bound (a crashed process linked to it, a kill), gives
the existing results: `adapter_error` for the writes, `{:error, :provider_error}`
for the reads; the guard observes that exit and the caller survives it. When the
caller goes down, the guard kills the callback's process. The caller's
trap-exit flag is never changed and no link to it is made, so a caller keeps no
reply, `:DOWN` or `:EXIT` message from a call, and an exit signal sent to a
caller during a call acts on it exactly as without the call. A provider does its
whole exchange in the callback's process (or in processes linked to it).

The mechanism, exactly:

- Where the guard starts: when the head of the caller's `$ancestors` is a
  live `Task.Supervisor` (its `$initial_call` is
  `{:supervisor, Task.Supervisor, 1}`, read without calling it), as for a task
  of `Task.Supervisor.async_nolink/3` like the EffectIntent owner's send task,
  the guard is started there with `Task.Supervisor.start_child/3` as a
  temporary child, and the caller monitors it. Why: stopping that supervisor
  (by `Supervisor.stop/1`, or because its parent was killed) then waits for the
  guard, and the guard ends only after the callback's process ended, so a call
  never outlives the supervisor that owns its caller. Otherwise (no such head,
  not alive, not a `Task.Supervisor`, `start_child` refused or exiting) the
  guard is started with `spawn_monitor/1`, and no error of the first attempt
  reaches the caller. Either way the caller is not linked to the guard, and
  its trap-exit flag is never read or changed.
- The guard traps exits, monitors the caller and starts the callback's process
  with `spawn_link/1` (linked to the guard only). The callback's process has
  the caller in `$callers`.
- The callback returns: the callback's process sends the result to the guard
  and ends; the guard waits for its `:EXIT`, forwards the result and ends; the
  caller takes the result and waits for the guard's `:DOWN`.
- A raise, throw or exit inside the callback: caught in the callback's process
  and reported as a crash.
- The callback's process ends before it sent a result (a crashed process linked
  to it, a kill): the guard sees `{:EXIT, pid, _}` and reports a crash.
- The guard ends without reporting: the caller sees its `:DOWN` and takes a
  crash; the callback's process, linked to the guard, ends through that link
  unless it traps exits. A crash is `adapter_error` for submit and cancel and
  `{:error, :provider_error}` for status and results.
- The bound runs out: the caller sends the guard a stop and waits for its
  `:DOWN`; the guard kills the callback's process and waits for its `:EXIT`. If the guard received the
  callback's result before it read the stop, it forwards that result, which
  arrives before its `:DOWN` and is taken; a crash report the guard sent
  before it read the stop is taken the same way and gives a crash, not a
  timeout; otherwise submit is `{:unknown, :timeout, %{orphans: []}}`, cancel
  `{:unknown, :timeout}`, status and results `{:error, :timeout}`.
- The caller ends (any reason): the guard sees the caller's `:DOWN`, kills the
  callback's process and ends.
- The supervisor that owns the caller stops (only for a guard started there):
  the guard, which traps exits, receives `{:EXIT, supervisor, reason}`, kills
  the callback's process, waits for its `:EXIT` and ends with that reason. A
  guard started there is a temporary child: it is never restarted, its crash
  takes only its own call (the caller gets a crash), and after a normal call it
  leaves no child behind.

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
the body for its intent key, binding digest and manifest digest, checks its length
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
`{"version": 1, "job_ref": {...}}`. The intent identity joins the provider job id
and the cancel identity, so one cancel identity names one job. Outcomes:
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
`reason` in `read_reasons/0` (`timeout` when the provider call overran
`total_timeout_ms`). `results/4` returns `{:ok, %{items, next, join}}`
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
  no message of the call; when the `Task.Supervisor` that owns a cancel send
  or a reader stops (`Supervisor.stop/1` or its parent killed), the callback's
  process is dead by then, also with the guard's cleanup delayed; a normal
  call leaves no child behind and a killed guard is a crash of that call only;
  every fallback case starts the guard standalone; the `total_timeout_ms`
  edges; the
  kit's deadline check. Finite scenarios, not proofs; equality is claimed for
  the corpus only.
- Upstream: the ready `core/effect`, `delivery/effect-intent`,
  `delivery/retry-timeout`, `integration/ai-model` and `integration/ai-text`
  Contracts; Cure, Elixir 1.20.5, OTP 29.1.3 (`:crypto`). The total bound
  relies on OTP `spawn_monitor/1`, links, trap-exit in the guard and the
  ordering of signals between one pair of processes (a message sent before an
  exit arrives before that exit's `:EXIT` or `:DOWN`).
- Telemetry `planned`; Config `supported` at construction only; Control
  `not_applicable` (the owner's Control covers dispatch, rearm and expiry; cancel
  is a request to the provider, not a local drain).
- The total bound covers the provider call only (the submission-store fetch
  has its own `store_timeout_ms`). A multi-step provider killed during a
  submit cannot report its orphans: the overrun reports `orphans: []`. No such
  provider exists in this repository.
- Not supplied: poll scheduling, durable job storage, webhooks, embeddings or
  other endpoints in batch, cost computation, retention beyond the provider's
  window.

## Changes

- ELZ-480 (#1114, breaking): each provider call (submit, cancel, status,
  results) is bounded in total by the new `total_timeout_ms` (1..3,600,000,
  default 600,000). What breaks: a call that runs longer than
  `total_timeout_ms` in total now ends at the bound (submit
  `{:unknown, :timeout, %{orphans: []}}`, cancel `{:unknown, :timeout}`,
  `status/2` and `results/4` `{:error, :timeout}`); before, an upload of the
  create body had no time bound and a response only had the per-wait
  `receive_timeout_ms`. The four provider callbacks now run in a process
  of their own under a guard (a temporary child of the `Task.Supervisor` that
  owns the caller when it has one), not in the caller itself. How to move: set
  `total_timeout_ms` (up to 3,600,000) for large submissions or deep result
  scans on slow links; a host-written provider does its whole exchange in the
  callback's process that the interface starts for it (or in processes linked
  to that process) and does not rely on `self()` being the caller; recopy `integration/ai-batch-anthropic` at its revision
  from ELZ-481 or later, whose test uses `deadline_scenarios/0`.
