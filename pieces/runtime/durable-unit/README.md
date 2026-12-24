# runtime/durable-unit

One Unit's input-before-transition log, recovery, FIFO input-identity retention
and committed outbox offers. Ready `runtime/unit` remains volatile and unchanged.

## Use and Needs

Select `runtime/durable-unit` with `mix elzoo.take`; see
[consuming](../../../docs/consuming.md). Direct Piece dependencies are
`core/operator`, `state/event-log`, `state/checkpoint` and `state/outbox`.
Providers are pinned Elixir and OTP; the dependency closure uses
the existing pinned Cure compiler. No new Cure law is supplied for this shell.

`Elzoo.DurableUnit.start_link(opts)` and `child_spec(opts)` use ordinary OTP
startup, optional `name` registration and a **transient** restart policy.

**Startup and recovery.** `start_link/1` returns once the options are valid
(invalid options are still `{:error, :invalid_options}`). Recovery (the Writer's
start and stream replay, the model read, the replay of a pending input through
the operator and the first offer pass) runs in the started Unit, in
`handle_continue/2`, before any call or input is handled: calls and inputs that
arrive meanwhile wait in its mailbox. A recovery failure is the Unit's exit with
the reason listed below. That reason reaches a link or monitor set before the
exit, its supervisor, and a call already waiting in the Unit's mailbox; a linked
caller that does not trap exits receives that exit. A call made after the exit
to the exited pid, or to a name no process holds, exits with `:noproc`, not that
reason; a call to a name a replacement Unit holds again reaches the replacement.
A stop during recovery takes at most the shutdown policy (5,000 ms, then a
kill). To wait for recovery, make any call, for example `snapshot/2`.
Required fixed-at-start settings, with no defaults:

- `store`: conforming `{module, config}` Store configured using `fold(opts)`
  and `limits(opts)`; batch size is fixed at one record per append.
- `stream`: UTF-8 binary of 1..200 bytes without NUL.
- `operator: {module, function, initial_state}`: pure deterministic terminating
  `apply(module, function, [state, input])`, returning
  `{:Transition, next_state, :none | {:some, output}}`.
- `retention_count`: positive integer counting completed distinct inputs.
- `max_record_bytes`, `max_checkpoint_bytes`: positive integer byte bounds,
  inclusive. The record bound covers the encoded record payload and each
  encoded output; the checkpoint bound is the ready Checkpoint's full size.
- `offer`: prompt, nonblocking arity-1 callback receiving `Elzoo.Outbox.Item`;
  only `:ok` is a successful offer. Destination is fixed to `"outputs"`.

Needs: caller supervision, exclusive matching stream configuration, conforming
Store, pure terminating deterministic operator, trusted serializable plain BEAM
data, prompt offer callback and caller-owned dispatcher. Inputs, state and
outputs exclude processes, references, funs, resources and secrets. The fixed
v1 encoding is an OTP external term `{1, data}`, minor version 2, deterministic
encoding and safe decoding. Record kinds are `"input"`, `"result"` and
`"rejected"` (written only under `on_transition_failure: :quarantine`), schema
version 1, carrying `{input_id, input}`, `{input_id, next_state}` and
`{input_id, :transition_failed}`. Operator,
initial state, retention and format interpretation remain fixed for the stream's
lifetime. Application-data compatibility is the caller's responsibility; no
hostile-data, implicit migration or rolling-upgrade guarantee.

## Intake, commit and failure

`step(server, input_id, input)` returns `{:ok, :applied | :duplicate}`,
`{:error, reason}` or `{:indeterminate, info}`. The **only** business info
message is `{:durable_unit_input, input_id, input}`, with identical intake
semantics but no acknowledgement. IDs are caller-stable UTF-8 binaries of
1..160 bytes without NUL, scoped to one stream. Mailbox delivery is volatile;
only the synchronous applied/duplicate reply establishes the committed result.
A retained input that was quarantined (see below) answers
`{:error, :durable_unit_transition_failed}` again, never `:duplicate`.
The caller owns resubmission after uncertainty. Unrelated messages are ignored.

`step(server, input_id, input, timeout)` and `snapshot(server, timeout)` (ELZ-501)
take an optional call limit: `timeout` is an integer in `0..4_294_967_295`
milliseconds or `:infinity` (anything else raises `FunctionClauseError` in the
caller, before a message is sent), passed to `GenServer.call/3` unchanged.
Zero is valid. A zero-timeout exit leaves the outcome uncertain because the
request was sent. These checks apply to the public calls listed above.
A step called with a limit also waits for each of its own Writer calls (every
append and every model read) with that same limit; `step/3`, `snapshot/1` and
the info form keep GenServer's 5,000 ms default for every call. Only the bound
moves: an exit of a Writer call is still `{:indeterminate, :storage_unknown}`
with the same stop, and an exit of the caller's call is still uncertain.

Validation errors are `:invalid_input`, `:input_too_large` and
`:input_id_conflict`, with no append/transition for refused admission. Retained
same-ID/same-digest duplicates append and offer nothing new: an applied ID
answers `{:ok, :duplicate}`, a quarantined ID
`{:error, :durable_unit_transition_failed}`. A different input digest is a
collision. Distinct completion evicts the oldest completed ID;
duplicates do not refresh FIFO. **An evicted ID can apply again.** Unresolved
input is never evicted, and is finished before new admission after recovery.

Input commits before pure evaluation. Result and zero/one output commit in one
Store append before application state changes or offers. Completed transitions
are folded from results, not rerun. `snapshot(server)` returns last committed
application state; it is inspection, not monitoring.

- `{:error, {:rejected, store_reason}}`: before input commit the Unit remains
  usable; after input commit it stops with
  `{:shutdown, :durable_unit_storage_rejected}`, retaining unresolved input.
- Transition raise/throw/exit, malformed return or oversized result/output:
  `{:error, :durable_unit_transition_failed}` and matching shutdown, with no
  result/outbox. Deliberate restart retries unresolved input once; persistent
  failure is the started Unit's exit `{:shutdown, :durable_unit_transition_failed}`
  during recovery. Transient supervision does not loop on that shutdown.
  With the optional `on_transition_failure: :quarantine` (default `:stop`) the
  same failure instead appends a `"rejected"` record, the reply is
  `{:error, :durable_unit_transition_failed}` and the Unit keeps running: state
  is unchanged, nothing is offered, and the ID is retained as rejected (a
  rejected record that would exceed `max_record_bytes` stops the Unit as above).
- Append conflict: `{:error, :durable_unit_conflict}` and exactly
  `{:shutdown, :durable_unit_conflict}`. No losing state/outbox is installed or
  offered. Result-stage evaluation may already have run. Writer remains
  unchanged; no follower promotion or conflict retry is supplied.
- Indeterminate: Store's unchanged payload-free receipt, or `:storage_unknown`
  for a Writer call exit without one, and
  `{:shutdown, :durable_unit_indeterminate}`. A normal GenServer timeout/exit
  without reply is uncertain, not a safe rejection. No timeout policy layer.
  Reconcile using the existing Store confirmation contract before reopening;
  absence never proves non-commit. There is no automatic reconciliation loop.
- Unavailable storage, unknown schema version, damaged replay, or a needed
  pruned prefix without a usable checkpoint end the started Unit during
  recovery with `{:shutdown, :durable_unit_recovery_failed}`. Public errors exclude payloads
  and exception text. Apart from the opt-in `:quarantine` `"rejected"` record,
  no poison skip or repair record is supplied.

## Explicit controls and limits

`checkpoint(server)` uses ready `Checkpoint.take/4` on the Writer, fold version
1; the Writer is started with the explicit hook `recover:
&Elzoo.Checkpoint.recover/5, take: &Elzoo.Checkpoint.take/4` of
`state/event-log` (ELZ-457), and the Unit reads its model with
`Writer.query/3`, which copies only the model, not the Writer's cursor or
`seen` witnesses. It returns its result unchanged (`{:committed, revision}`,
`{:conflict, info}`, `{:rejected, reason}`, `{:error, reason}` or
`{:indeterminate, receipt}`). Indeterminate stops as above, with no retry.
Incompatible fold versions are skipped for full log replay.

With the optional `checkpoint_every: n` (positive integer, default `nil`: none),
the Unit takes the same checkpoint after every `n` applied transitions of
intake, within that step's call limit. Duplicates, refused input and quarantined
inputs do not count. An automatic checkpoint that is refused or fails
(`{:rejected, reason}`, `{:conflict, info}` or `{:error, reason}`) is not
reported: the step still answers `{:ok, :applied}`, the Unit keeps running and
the count starts again, so the next attempt is `n` applied transitions later.
An indeterminate automatic checkpoint stops the Unit with
`{:shutdown, :durable_unit_indeterminate}` and the step answers
`{:indeterminate, info}` (the checkpoint write's receipt, or
`:storage_unknown`) **although that step's
result and output already committed**; a restarted Unit has them, and a retry
of the same input answers `{:ok, :duplicate}`.

`offer_pending(server)` reads at most 64 items with ready `Outbox.pending/3`,
offering once each, and returns `{:ok, offered_count}` or
`{:error, :offer_unavailable}`. Read/callback failure or a non-`:ok` callback
ends the pass. One pass runs after recovery and each result commit; failure
does not undo state or prevent an applied reply. The caller drives further
passes and acks directly using `Outbox.ack(store, item.idempotency_key, nonce)`
with a fresh 16-byte nonce **after the dispatcher's documented commit point**.
Pending offers keep their derived idempotency key until ack CAS commits.
No timer, queue, retry scheduler, ack wrapper or external-effect confirmation.

Input retention does **not** bound the log or recovery time. Ready
recovery accumulates its 1,000-row pages. A checkpoint preserves the complete
cursor and one boundary `seen` witness (`%{applied => digest}`, or `%{}` at
sequence 0: `state/event-log` checkpoint format 2), not a witness per record;
its size grows with the folded model. Nothing prunes the log.
Oversize checkpoints refuse without truncation; ordinary log recovery
remains usable. Persistence inherits Store guarantees: Memory demonstrates
process restart, not disk durability. No exactly-once effects or delivery claim.
Destination idempotency, acknowledgement and availability remain external.

## Grounding and operations

`test/elzoo/durable_unit_test.exs` exercises DU1–DU8: both intake forms
and validation; pre-input crash; interrupted evaluation/unresolved restarts;
post-result recovery/offers/ack/64-item passes; checkpoint faults/version/pruned
prefix/size limits; FIFO retention across restart; input/result conflicts;
poison/unknown format/storage uncertainty/transient shutdown. It also runs the
#1125 scenarios (the explicit checkpoint hook, and a failed model query at
start and after an append) and the ELZ-501 scenarios (the call limit of
`step/4` and `snapshot/2`, the limit each Writer call receives, a zero limit,
and invalid limits), and the ELZ-517 scenarios (start_returns_before_recovery,
stop_during_recovery, input_during_recovery_waits and
recovery_failure_is_the_units_exit). It also covers quarantine (a retried
rejected ID answers its rejection across restart, also when recovered from a
checkpoint, and appends nothing), legacy
`{id, digest}` checkpoint entries, and `checkpoint_every` (quarantined inputs
do not count, a refused automatic checkpoint, an indeterminate one). Piece-local
instrumented fixtures place failures; production has no test hooks. The DU6
negative control temporarily bypasses deduplication and must fail, then is
reverted. These finite scenarios are not universal recovery/exactly-once proofs.
The [example](examples/restart.exs) shows apply, restart, duplicate, offer and ack.

Telemetry is **planned**: no events or payload logging are supplied. Config is
**supported** for the fixed-at-start settings above, not hot updates. Control
is **supported** for checkpoint and explicit offer passes; OTP lifecycle is
inherited, with no pause/drain/resume. Upstream assumptions are OTP GenServer,
links/monitors, transient supervision, SHA-256 and external-term encoding, plus
the ready Store CAS, Writer, Checkpoint and Outbox contracts; none is proved by
these tests. Copied source is Apache-2.0; rerun/adapt evidence after edits.

## Changes

- **2026-12-24 (breaking)** `step/4` and `snapshot/2` now raise
  `FunctionClauseError` before sending a request above the OTP timer limit.
  Use `0..4_294_967_295` ms or `:infinity`. Earlier oversized calls could
  raise `:timeout_value` after dispatch. Reconcile such steps by input ID.

- **2026-12-15** (breaking option hardening; synchronous Writer stop):
  - `start_link/1` and `init/1` now reject duplicate or unknown keyword keys and
    boolean atoms (`true`, `false`) for `:name`, `:operator`, and `:store`, returning
    `{:error, :invalid_options}` (while still accepting `name: nil` as unnamed).
    **How to move:** pass unique allowlisted keyword options and non-boolean atom
    names/modules.
  - `stop_writer/1` in `terminate/2` now monitors `state.writer` and awaits
    `:DOWN` after sending `:shutdown` (with a bounded 500 ms grace before `:kill`),
    so `GenServer.stop/1` and `DynamicSupervisor.terminate_child/2` do not return
    while the Writer is still alive.

- **2026-12-13** (breaking: changed reply and stored model):
  - Under `on_transition_failure: :quarantine`, a retry of a quarantined input
    ID (same input) now answers `{:error, :durable_unit_transition_failed}`
    instead of `{:ok, :duplicate}`, which claimed an applied result that never
    happened. A different input under that ID is still
    `{:error, :input_id_conflict}`. Nothing is appended either way.
  - The folded model's `completed` entries are now
    `{input_id, digest, :applied | :rejected}` (before `{input_id, digest}`), so
    checkpoints written from now on carry the outcome. A `{input_id, digest}`
    entry from an earlier fold version 1 checkpoint is read as applied. Records in
    the log are unchanged, so a Unit that recovers from the log alone gets the
    right outcome; a quarantined ID held only in such an earlier checkpoint still
    answers `{:ok, :duplicate}` until it is evicted. Earlier code stops with a
    `CaseClauseError` on a retained ID recovered from a checkpoint written by
    this version (no rolling downgrade).
  - `checkpoint_every` now counts applied transitions only; quarantined inputs no
    longer count. Refused or failed automatic checkpoints and the indeterminate
    stop are now documented (above).
  - How to move: treat `{:error, :durable_unit_transition_failed}` on a retry
    as the final rejection of that input (it will not apply under that ID while
    retained); code that read `model.completed` directly must accept both tuple
    shapes.

- **2026-12-10** (stored-format & interface extension):
  - On Stores that export `lookup/3` (`Memory`, `Postgres`), `"input"` records now
    attach `lookup_key = DurableUnit.input_lookup_key(id)` (`"in:" <> id`) for the
    first occurrence of each input ID, enabling $O(1)$ input lookup via
    `DurableLog.lookup/5`; evicted IDs that re-apply fall back to unkeyed appends
    so the first occurrence remains indexed.
  - Added `"rejected"` v1 state-bearing records to `fold/1` and optional
    `on_transition_failure: :stop | :quarantine` (default `:stop`): under
    `:quarantine`, a transition failure appends a `"rejected"` record that clears
    `pending`, preserves state, records the ID in `completed`, and keeps the Unit
    running instead of wedging recovery.
  - Added optional `checkpoint_every: pos_integer()` for automatic periodic
    checkpoints after every `N` applied transitions.

- ELZ-517 (#1203, part 2 of 3): recovery runs in the started Unit
  (`handle_continue/2`), not in `init/1`, so a supervisor's start, restart or
  stop of a recovering Unit does not wait for its pattern step. Breaking under
  the rule of AGENTS.md section 4: an output and a failure guarantee change.
  `start_link/1` returns `{:ok, pid}` for a Unit whose recovery then fails
  (before, `{:error, {:shutdown, reason}}`), and a linked caller that does not
  trap exits receives that exit; a call made during recovery waits for it. How
  to move: start the Unit under a supervisor (already a Need), and wait for
  recovery with any call, for example `snapshot/2`.

- ELZ-501 (#1191): new `step/4` and `snapshot/2` with an optional call limit,
  which a step also uses for each of its own Writer calls. Breaking under the
  rule of AGENTS.md section 4, because a failure guarantee moves for a caller
  that passes a limit: a Writer call that takes between 5 s and that limit now
  returns its own result (an append still commits, conflicts, is rejected or
  is uncertain as the Store answers; a model read returns the model) instead
  of ending `{:indeterminate, :storage_unknown}`. The other
  way round, a limit under 5,000 ms now also bounds the Unit's Writer calls:
  a Writer call slower than that limit, which `step/3` would have let commit,
  ends `{:indeterminate, :storage_unknown}` and stops the Unit
  (`{:shutdown, :durable_unit_indeterminate}`); its commit is unknown, so
  reconcile before reopening, as for any indeterminate result. How to move:
  nothing for `step/3` and `snapshot/1`, which are unchanged and keep the
  5,000 ms bound for every call; a caller of `step/4` chooses a limit no
  shorter than its Store's write path.
- ELZ-457 (#1125): internal; no Contract change and nothing to move. The Unit
  reads its model through `Writer.query/3` instead of the Writer's snapshot
  call, which copied the Writer's whole replay state (model, cursor and the
  per-record `seen` index) into the Unit after every append; a query that
  fails inside the Writer is handled as a failed read (a recovery failure at
  start, `{:indeterminate, :storage_unknown}` after an append). It starts its
  Writer with the explicit `recover`/`take` checkpoint hook instead of the
  Writer's hidden call into `Elzoo.Checkpoint`. Inputs, outputs, records,
  checkpoints and failure results are unchanged.
- ELZ-416 (2026-11-26): the README names the current platform pins, Elixir
  1.20.5 and OTP 29.1.3 (before 1.20.4 and 29.1.2). No code or API change.
