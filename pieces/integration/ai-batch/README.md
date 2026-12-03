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
call; no ordering rule against `receive_timeout_ms`), and the optional
`call_supervisor`: `nil` (the default), `:owner`, a pid or a name of a
`Task.Supervisor` (an atom other than `nil`, `true`, `false` and `:owner`,
`{:global, n}`, `{:via, mod, n}` with `mod` an atom, or `{name, node}` with
both atoms; any other value is `{:error, :configuration}`), which names where
the guard of each provider call starts (below). Fixed for the Config's
lifetime.

**Total bound of each provider call.** `submit/2`, `cancel/2`, `status/2` and
`results/3` each run in a process of their own, never in the caller (the send
task for the two writes, the host's process for the two reads), and the caller
is never linked to it. The caller starts a guard (by default with
`spawn_monitor/1`); the guard traps exits, monitors the caller and runs the callback in a process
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

- Where the guard starts.
  - **Default (`call_supervisor: nil`).** The caller starts the guard with
    `spawn_monitor/1`: the caller monitors the guard and is not linked to it.
    The guard takes no slot of any supervisor. The callback's process ends
    after the caller has ended; no supervisor's stop waits for it.
  - **With `call_supervisor`** (`:owner` is the `Task.Supervisor` at the head
    of the caller's `$ancestors`, as for a task of
    `Task.Supervisor.async_nolink/3` like the EffectIntent owner's send task):
    for each call the guard is started as a temporary child of that
    supervisor with `Task.Supervisor.start_child/3` and `shutdown: :infinity`,
    and the caller monitors it.
    - The supervisor is recognised by its `$initial_call`,
      `{:supervisor, Task.Supervisor, 1}`, read without calling it, after
      `node(pid) == node()` is tested; a remote pid, and `{name, node}` for
      another node, are used as given. A name is resolved once with
      `GenServer.whereis/1`, and `start_child` goes to the pid that was
      resolved and checked, never to the name again; a name that resolves to
      nothing, or a lookup that raises or exits, takes the fallback.
    - Single commit of the start: the guard's first act is
      `{ref, :ready, self()}` to the caller. The caller commits only when the
      pid of the `{:ok, pid}` reply is the pid that so identified itself,
      within `total_timeout_ms` of the reply; then it monitors that pid and
      sends it `{ref, :go}`. Otherwise no go was sent to anyone and no
      callback ran for that attempt: a guard that identified itself while the
      reply named another process is sent `{ref, :stop}` (a message), the
      process the reply named gets nothing, and the fallback guard, with a
      new `ref`, makes the only call. The identification guards against a
      supervisor that starts or names the wrong process by mistake, not
      against a hostile one (Limits). The guard waits up to 5,000 ms for the
      go; an `:EXIT` from its supervisor, the caller's `:DOWN`, a
      `{ref, :stop}` or the end of that wait ends it without starting the
      callback's process. So a start whose outcome is unknown never runs the
      callback, and the fallback guard makes the only call.
    - `ref` is an alias of the caller (`Process.alias/0`), new for each
      attempt, and every message of the guard to the caller goes to it. On
      every path that ends or abandons an attempt (a reply that is not
      `{:ok, pid}` of another process, a `start_child` that exits or is
      refused, a missing or foreign identification, the end of the call) the
      caller removes the alias and drops every message tagged with that
      `ref`, so a late message of that attempt leaves nothing in its mailbox.
    - Guarantee: a stop of that supervisor by `Supervisor.stop/1`, by its
      parent's stop or by its parent's death returns, and gives its `:DOWN`,
      only after the callback's process has ended. The guarantee is about the
      named supervisor only; an orderly stop of it while the caller lives on
      ends the call with a crash for the caller.
    - Cost: one child slot of that supervisor per call in flight. If the
      caller also runs under it, `max_children` caps concurrent calls at
      about half.
    - Fallback: a local value (or the `:owner` head of `$ancestors`) that
      does not name a live local `Task.Supervisor`, a name that resolves to
      nothing, a `start_child` that is refused (`max_children`), exits or
      returns anything but `{:ok, pid}` of a process other than the caller,
      and a reply whose pid did not identify itself within `total_timeout_ms`
      start the guard with `spawn_monitor/1`, as by default, and no error of the first attempt reaches the caller. A guard
      that fell back loses the guarantee: no supervisor's stop waits for its
      call.
  - Either way the caller is never linked to the guard, and its trap-exit flag
    is never read or changed.
- The guard traps exits, monitors the caller and starts the callback's process
  with `Process.spawn/2` and `[:link, :monitor]`: linked to the guard only, and
  watched by the guard through that monitor's `:DOWN`, which the callback
  cannot remove (an unlink removes only the link). The callback's process has
  the caller in `$callers`.
- The callback's process runs no provider code until the caller allows it: the
  guard reports `{ref, :call, pid}` to the caller, and the caller checks the
  pid (a local process linked to the guard, or for a guard on another node a
  process of that node), monitors it and sends it `{ref, :run}` itself. A
  report that names any other process is a crash of the call, and that
  process is never signalled.
- The callback returns: the callback's process sends the result to the guard
  and ends; the guard waits for its monitor's `:DOWN`, forwards the result and
  ends; the caller takes the result and waits at most 5,000 ms
  (`@stop_wait_ms`) for the guard's `:DOWN` (past that, as below, and the
  result is returned).
- A raise, throw or exit inside the callback: caught in the callback's process
  and reported as a crash.
- The callback's process ends before it sent a result (a crashed process linked
  to it, a kill): the guard sees its `:DOWN` and reports a crash.
- The guard ends without reporting: the caller sees its `:DOWN` and takes a
  crash, and kills the callback's process it allowed to run (one that traps
  exits or unlinked itself would outlive the guard), waiting at most
  1,000 ms (`@kill_wait_ms`). A crash is `adapter_error` for submit and cancel and
  `{:error, :provider_error}` for status and results.
- The bound runs out: the caller sends the guard a stop and waits at most
  `@stop_wait_ms` for its `:DOWN`; the guard kills the callback's process and
  waits for its monitor's `:DOWN`, which a kill always produces. (The
  check after the `:DOWN` is `Elzoo.AiBatch.after_stop/1`, `@doc false`, a
  function of its own only so that a test can load the mailbox and check each
  case.) If the guard received the
  callback's result before it read the stop, it forwards that result, which
  arrives before its `:DOWN` and is taken; a crash report the guard sent
  before it read the stop is taken the same way and gives a crash, not a
  timeout. A result that the callback sent before the kill ended it, found
  behind the stop in the guard's mailbox, is forwarded too, before the guard
  ends, and taken the same way. Otherwise submit is `{:unknown, :timeout, %{orphans: []}}`, cancel
  `{:unknown, :timeout}`, status and results `{:error, :timeout}`.
- Past the stop wait (a suspended guard, or a process that identified itself
  falsely), the caller kills the callback's process it allowed to run and
  waits for its `:DOWN`, then kills the guard, so the guard's supervisor never
  sees its child end while the provider still runs; both waits together take
  at most `@kill_wait_ms`. It then takes a result or crash report already in
  its mailbox, or else returns the timeout (after a result, the result).
- The caller ends (any reason): the guard sees the caller's `:DOWN`, kills the
  callback's process and ends.
- The named supervisor stops (only for a guard started there): the guard,
  which traps exits, receives `{:EXIT, supervisor, reason}`, kills the
  callback's process, waits for its monitor's `:DOWN` and ends with that
  reason. The
  guard takes its supervisor's pid from the head of its own `$ancestors` and
  acts only on an `:EXIT` from that pid and on its callback's process's
  `:DOWN`; a trappable exit signal from any other process, `:normal`
  included, is ignored and does not end the call, and the default guard
  ignores them likewise. A `:kill` from any process kills the guard, which is
  a crash of its own call only. A guard started there is a temporary child: it is never restarted, its crash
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
  no message of the call; the `call_supervisor` edges; by default the guard
  takes no slot of the caller's `Task.Supervisor`; with the option, a stop of
  the named supervisor (`Supervisor.stop/1` of the one running a cancel send
  with `:owner`, `Supervisor.stop/1` or a killed parent of the one named for
  a reader outside it, and under the deprecated `shutdown: :brutal_kill`)
  waits, while the guard is suspended, for a callback that traps exits, which
  is dead once the stop returns; a normal call leaves no child behind and a
  killed guard is a crash of that call only; every fallback case (`:owner`
  heads, dead pid, Agent, `DynamicSupervisor`, a false `Task.Supervisor`, a
  name, none, `max_children`) starts the guard with `spawn_monitor/1`; the
  name forms and check-then-call; a start whose outcome is unknown runs the
  callback once; on both paths the caller keeps no message or monitor of the
  call after each operation and is never linked to the guard; an exit signal
  from another process does not end the call; the `total_timeout_ms`
  edges; the
  kit's deadline check. ELZ-553 (B31-B43, each with a negative control): a
  start reply naming another live process, or one that never identifies
  itself, takes the fallback with one call and that process untouched; a
  callback that unlinks itself returns, or times out, within the bound with
  and without the option; a late identification of an abandoned attempt, the
  replies `{:ok, nil}`, `{:ok, :undefined}` and `{:ok, caller}`, and a
  supervisor that dies in `start_child` leave nothing in the caller's
  mailbox; a result behind the stop is taken; a forged identification is
  bounded and killed and runs no callback; a suspended guard and its
  callback are dead at the return; the callback dies before the guard, so a
  supervisor's stop cannot finish while it lives; a guard killed by another
  process takes a trapping callback with it; the callback runs only after the
  caller's own authorization; a forged callback report naming the caller or
  an unrelated process is a crash with that process untouched. Finite
  scenarios, not proofs; equality is claimed for the corpus only.
- Upstream: the ready `core/effect`, `delivery/effect-intent`,
  `delivery/retry-timeout`, `integration/ai-model` and `integration/ai-text`
  Contracts; Cure, Elixir 1.20.5, OTP 29.1.3 (`:crypto`). The total bound
  relies on OTP `spawn_monitor/1`, links, monitors (`Process.spawn/2` with
  `[:link, :monitor]`), process aliases (`Process.alias/0`; a message sent
  to a removed alias is dropped), trap-exit in the guard and the
  ordering of signals between one pair of processes (a message sent before an
  exit arrives before that exit's `:EXIT` or `:DOWN`). `call_supervisor`
  relies on Elixir `Task.Supervisor.start_child/3` (it runs the child's
  function before the supervisor replies), `DynamicSupervisor` child
  termination (it waits for each child up to its shutdown) and the
  process-dictionary keys `$ancestors` and `$initial_call` that the check
  reads.
- Telemetry `planned`; Config `supported` at construction only; Control
  `not_applicable` (the owner's Control covers dispatch, rearm and expiry; cancel
  is a request to the provider, not a local drain).
- The total bound covers the provider call only (the submission-store fetch
  has its own `store_timeout_ms`). A multi-step provider killed during a
  submit cannot report its orphans: the overrun reports `orphans: []`. No such
  provider exists in this repository.
- With `call_supervisor`, starting the guard is a call to that supervisor and
  is not inside `total_timeout_ms`: a supervisor that does not answer delays
  the caller, and so does a process that claims the `Task.Supervisor`
  `$initial_call` and never answers. A reply that names a process that does
  not identify itself delays the call by at most `total_timeout_ms` before the
  fallback. A remote supervisor is called unchecked,
  and the guard and the callback's process then run on its node with the
  callback's arguments (the credential included). A direct kill of the named
  supervisor does not wait for the call. A guard that fell back gives the
  default behaviour: no supervisor's stop waits for its call.
- `call_supervisor` must name a trusted supervisor. The identification guards
  against a supervisor's mistake, not against a hostile process that claims
  the `Task.Supervisor` `$initial_call`: such a process receives the guard's
  function, the credential included; it can run the function, read `ref`
  from it, and forge an identification or a result. Against it the caller
  only bounds its own waits and makes no second attempt after its go: once it
  has answered `start_child`, it holds the call for at most the
  identification wait (`total_timeout_ms` from that answer), the call's bound
  (`total_timeout_ms`, armed at the go), `@stop_wait_ms` and `@kill_wait_ms`,
  and the caller then kills it. How long it takes to answer `start_child` is
  not bounded.
- Only a callback on another node (the caller monitors it but does not kill
  it, and the node may be unreachable), or one inside a long NIF or
  dirty-scheduler call (until that call returns), can keep running after the
  call returns.
- Not supplied: poll scheduling, durable job storage, webhooks, embeddings or
  other endpoints in batch, cost computation, retention beyond the provider's
  window.

## Changes

- ELZ-553 (#1340, breaking): a provider call no longer waits past its bounds
  when a `call_supervisor` target replies with the pid of a process that is
  not the guard, or when a callback unlinks itself from the guard. The guard
  identifies itself before the go and watches the callback through a monitor.
  A reply naming another process now takes the fallback, at most
  `total_timeout_ms` later. Every wait of the caller after the deadline or a
  result is bounded by `@stop_wait_ms` (5,000 ms). Past it, the caller kills
  the callback and then the guard with `:kill` and waits at most
  `@kill_wait_ms` (1,000 ms) for both. The callback runs provider code only
  after the caller has checked, monitored and allowed it, and a guard killed
  by another process takes its callback with it. Only a callback on another
  node, or one inside a long NIF or dirty-scheduler call (until that call
  returns), can keep running after the call returns. `call_supervisor` must
  name a trusted supervisor: the identification guards against its mistakes,
  not against a hostile process (README Limits). What breaks: a call whose
  callback answered just as the bound ran out, before the guard's kill ended
  it, now gives that answer (for a submit, `{:submitted, …}`) instead of the
  timeout (`{:unknown, :timeout, %{orphans: []}}` for a submit,
  `{:unknown, :timeout}` for a cancel, `{:error, :timeout}` for a read). How
  to move: nothing. A host that already treats a timeout as unknown keeps
  working, and it now gets the answer in that race.
- ELZ-480 (#1114, breaking): each provider call (submit, cancel, status,
  results) is bounded in total by the new `total_timeout_ms` (1..3,600,000,
  default 600,000), and the new optional `call_supervisor` names where its
  guard starts. What breaks:
  1. A submit, cancel, status or results call that runs longer than
     `total_timeout_ms` (600,000 by default) in total now ends at the bound.
     Before, an upload had no time bound, and a receive only had the per-wait
     bound.
  2. The four provider callbacks run in a process linked only to a guard,
     not in the caller. By default the guard is started with
     `spawn_monitor/1`: the callback ends after the caller, and no
     supervisor's stop waits for it.
  3. With `call_supervisor`, each call in flight takes one child slot of the
     named `Task.Supervisor`. If the caller also runs under it, `max_children`
     caps concurrent calls at about half.

  How to move:
  1. Set `total_timeout_ms` (up to 3,600,000) for large submissions or deep
     scans on slow links.
  2. A host-written provider does its exchange in the calling process.
  3. Recopy `integration/ai-batch-anthropic` at its revision from this set of
     tasks.
