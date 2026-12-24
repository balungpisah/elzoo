# runtime/dynamic-units

One durable Unit per local binary identity, with bounded live children and idle
sleep. DynamicSupervisor remains OTP-owned; runtime/dynamic-units supplies only
bounded local identity and idle-lifecycle policy for assemblies that need it.
Assemblies retain business orchestration.

## Construction and Needs

`Elzoo.DynamicUnits.start_link(opts)` starts one serialized directory controller.
Required settings are `registry` (caller-owned, named unique-key Registry),
`supervisor` (caller-owned dedicated local DynamicSupervisor PID or name),
`unit_options` (arity-1 function of identity returning DurableUnit options), and
`idle_ms` (integer 1..4_294_967_295 milliseconds). Optional `name` is ordinary
OTP registration. There are no defaults, extra settings or hot configuration.
Invalid options return `{:error, :invalid_options}`; absent infrastructure or a
nonempty initial child supervisor returns `{:error, :unavailable}`.

Configure the dedicated DynamicSupervisor with `:one_for_one`, a positive
`max_children` and ordinary OTP restart intensity. It is the only capacity
authority; there is no second limit/counter. The caller must reset directory,
Registry and child supervisor together on infrastructure loss. No adoption or
reconstruction of surviving children is supplied. The [sleep/wake example](examples/sleep_wake.exs)
uses ordinary Supervisor with `:one_for_all`, not a new pool factory.

Identity is UTF-8 binary, 1..160 bytes, without NUL. It is both durable stream
and Registry key; there is no atom conversion or per-identity supervisor.
`unit_options.(identity)` supplies matching deterministic Store/operator,
retention, size and offer settings, **never** `stream` or `name`. The directory
sets `stream: identity` and `name: {:via, Registry, {registry, identity}}`.
Use one directory/Registry namespace per logical identity domain on the node.
Do not admit external children into its dedicated supervisor or namespace.

Direct Piece dependencies are `runtime/durable-unit`, `runtime/registry` and
`runtime/supervision`. Ready `runtime/host` is a reference, not a modified
service. Needs include the caller-owned subtree and finite supervisor cap,
matching options per durable identity, DurableUnit's Store/transition/dispatcher
Needs, and runtime monotonic timers. Providers are pinned Elixir and
OTP. No package/pin change or new Cure law is supplied for this OTP shell.

## API and idle lifecycle

- `start(server, identity)` returns `{:ok, pid}` for its existing or newly
  recovered child; for a new child the reply waits for its first answer (a
  snapshot), so `{:ok, pid}` names a Unit that has recovered. A Unit that ends
  before its first answer gives `{:error, :start_failed}` when it ended with a
  terminal reason (`:normal`, `:shutdown`, `{:shutdown, _}`), else
  `{:error, :busy}`. Duplicate start preserves state and refreshes idle time;
  a start of an identity that is starting waits for the same answer.
- `find(server, identity)` returns `{:ok, pid}` or `:not_found` without creation
  or idle refresh, and `{:error, :busy}` while the identity is starting. A PID
  is a snapshot, not a lease.
- `stop(server, identity)` is explicit sleep: `:ok` means the owned child has
  terminated and its specification is removed, or it was already absent.
  It uses `DynamicSupervisor.terminate_child/2` with the Unit's published shutdown
  policy. A stop of a starting identity stops its child as soon as the child
  exists: when the `unit_options` callback or the child's start is still in
  flight, the stop replies after it reports, and each waiting start gets
  `{:error, :busy}`. There is no tombstone, drain, deletion or checkpoint-before-stop.
- `route(server, identity, {:durable_unit_input, input_id, input})` validates
  identity/tuple/ID, wakes if absent, and sends the tuple unchanged. It then
  calls `DurableUnit.snapshot(pid, 5_000)` from the same per-route process that
  sent it. While the identity is starting, `route/3` returns `{:error, :busy}`
  and sends nothing; a route that wakes an absent identity waits for its first
  answer. Every normally
  returned term is opaque application state, including error-shaped tuples:
  discard it and reply `{:ok, :routed}`. Barrier exit/timeout returns
  `{:indeterminate, :delivery}`, without resend or replacement wake in that call.

Invalid identity is `{:error, :invalid_identity}`; malformed route tuple/ID is
`{:error, :invalid_message}`, without sending. Exhausted supervisor capacity is
`{:error, :capacity}`; known start/stop/restart uncertainty is `{:error, :busy}`.
Callback or child-init failure is `{:error, :start_failed}`, without arbitrary
provider diagnostics. Lost infrastructure is `{:error, :unavailable}` and needs
a fresh caller-owned subtree. When the directory sees the loss (the exit of its
Registry or child supervisor, or a call to either that fails), it answers at
once every waiting start, every waiting stop and every route that waits for a
wake with `{:error, :unavailable}`, and every route whose message may be sent
with `{:indeterminate, :delivery}`; then it refuses every call. A call that sees the
loss while it reads the supervisor (a restart announcement of its identity, drained
before the decision, finds the infrastructure lost) also answers `{:error, :unavailable}`:
the cleared directory is no confirmed absence, so a stop never answers `:ok` and a
start or route starts nothing. No child is stolen or failed recovery retried.
These pre-send errors refuse without delivery; after a send, barrier failure
is indeterminate, not safe rejection.

`start/2`, `find/2`, `stop/2` and `route/3` wait up to 60,000 ms for the
directory. They take no limit operand or option. The directory waits for no
identity's `unit_options` callback, child start, first answer or route barrier:
each runs in a per-call process that the directory monitors and does not link,
and reports to it. A start's reply waits for the new Unit's first answer; how
long `DurableUnit.start_link/1` takes is `runtime/durable-unit`'s Contract. A
stop of a starting or busy Unit holds the shared child supervisor, and so every
directory call that asks it, for at most the Unit's shutdown policy (5,000 ms,
then a kill) from the moment the supervisor takes the request:
`DynamicSupervisor.terminate_child/2` waits inside the supervisor, behind any
child start or restart that already occupies it. After a Unit's exit, the
directory reads the supervisor's children in a reconcile helper, so an
unattended restart whose `init/1` occupies the supervisor holds no other
identity (that identity is `:busy` meanwhile). This holds only while no call
asks about that identity: a `find/2`, `start/2` or `route/3` of an identity
whose exit is being reconciled reads the supervisor in the directory, so it
and every call after it wait while that restart's `init/1` runs.
A Unit that never gives its first answer stays starting (`find/2` and `route/3`
`:busy`, no idle timer) until a stop ends it. A caller that needs a shorter wait
runs the call in a process of its own and gives up the wait there
(`Task.async/1`, then `Task.yield/2` and `Task.shutdown/2`). When a call ends by
the limit, or the caller stops waiting, the caller knows nothing about whether the
operation was done, and the directory goes on with it. After a start that
succeeded, a later `find/2` or `start/2` returns the Unit. The outcome of `stop`
and `route` stays uncertain.

The processing barrier uses OTP same-sender ordering, not application acceptance.
A Unit-rejected input may still be routed; only synchronous DurableUnit step's
applied/duplicate reply establishes a committed result. No second intake form,
acknowledgement protocol, persistence or duplicate step invocation is added.

The controller orders its own bookkeeping; a start's callback, child start and
first answer, and a route's send and barrier, run in per-call processes. Two
routes from different callers to one identity have no order between them; one
caller's routes are ordered, since each returns after its barrier. A route
process answers its caller itself and then reports, so the directory refreshes
the deadline after the answer. Deadlines reset
after successful creation, explicit start of an existing child, completed route
barrier and successful abnormal replacement. Find, refusal and failed route do
not refresh them. **Idle measures directory operations**, not Unit activity:
direct step/info sends, outbox work and external async work are unobserved.
Callers needing sleep coordination must route through this directory. Timers
use monotonic deadlines and per-incarnation/admission tokens; stale idle, DOWN
and startup notifications cannot remove a replacement. If stop/expiry wins,
route wakes only after confirmed termination or refuses before send. No idle
expiry acts on an identity with an outstanding route barrier; an expiry that
came meanwhile acts when the route process reports. A stop's
`terminate_child/2` and the directory's supervisor reads may still wait for a
Unit whose own start runs inside the supervisor (`DurableUnit` is not one: its
`init/1` checks the options and its recovery runs afterwards, in the started
Unit, which a stop then waits for as for any busy Unit); there is no throughput or exact wall-clock sleep guarantee. A
cancelled start, or one whose per-start process died while its child start may
have been in flight, is remembered by generation: a child it produces later is
stopped, never left without an entry.

The one Piece-local child-start seam calls published DurableUnit.start_link
and announces each successful PID. Only the child spec's start MFA changes;
transient restart and shutdown fields remain OTP-owned. Replacement is monitored
and checked against registration/supervisor ownership before active accounting.
Restarting identities stay reserved, even while Registry is empty. A local DOWN
does not free capacity: removal requires supervisor confirmation. Named shutdowns,
including conflict and transition failure, do not cause directory retry loops.
A later explicit start is fresh admission and retains the Unit's reconciliation
Need after uncertain Store writes.

Monitor/timer/identity bookkeeping is bounded by admitted child slots plus the
identities whose start, restart barrier, reconciliation or settlement is in
flight, and is removed after confirmed terminal stop. Per-call work (a waiting
start or stop, an outstanding route) is held only for caller processes that are
alive, one record per caller, plus one route record per outstanding barrier;
a caller that gave up its wait is dropped at the next join. A start whose
starter died while its child start may have been in flight is settled once (the
supervisor answers again, then the Registry shows its child, which is
stopped); nothing of it remains. Sleeping identities leave no directory record.
This bound excludes mailbox backlog, Store history and application state.
Sleep stops a process; it does not cancel business actions or prove an external
Effect did not run. No durable directory/mailbox, arbitrary child types, cluster
lease/discovery, authorization, sandbox, exactly-once or partition guarantee.
Memory tests demonstrate process recovery, not disk durability. Lost direct async
delivery retains RC-50's recovery and late-outcome responsibility.

## Shared runtime boundary

RC-45 owns exactly one business info-message form: `{:durable_unit_input, input_id, input}`. `input_id` is a caller-stable UTF-8 binary of 1..160 bytes without NUL, scoped to one durable stream; `input` is caller-owned data. A direct sender constructs that tuple; no second intake wrapper or Envelope is introduced. RC-45 applies the same intake semantics to `step(server, input_id, input)` and this tuple. Sending the tuple is not an acknowledgement or evidence of commit; mailbox delivery is volatile. Only the synchronous step's applied/duplicate reply establishes that the input's result is committed. The caller owns resubmission with the same identity after an uncertain outcome, and identity collisions are errors inside the retained window.

RC-46 routes that tuple unchanged to the current local Unit for the identity. It must not report a successful send as durable acceptance, and must explicitly refuse a stop/wake race it cannot resolve; no durable mailbox or exactly-once delivery is promised. RC-47 owns no durable-unit tuple: it calls the supplied `wrap.(work_ref, outcome)` and sends that returned term to the owner's registered name, resolved when sending rather than retaining an owner PID. RC-47 tests use a receiver process, not RC-45. RC-50 supplies the wrap that builds the RC-45 tuple with an RC-68 input inside; it supplies stable input identity and engine-read time. A result for an action no longer open is late and is never applied, including after durable-unit input deduplication has expired. On engine recovery RC-50 records a failed outcome with a loss class for an open volatile local-work action before admitting subsequent results; a later result is late. Neither RC-45 nor RC-47 implements this engine policy.

An append returning `{:conflict, observed}` causes RC-45 to stop with `{:shutdown, :durable_unit_conflict}`. The ready Writer normally reloads and returns conflict; RC-45, not the Writer or RC-46, owns the stop policy. No losing candidate state or outbox is installed or offered. A pure transition may already have been evaluated before a result-append conflict; “applies nothing” means no committed losing result, not that no CPU work occurred. RC-46 uses this exact stop reason for the losing Unit on another node. Local Registry uniqueness is not cluster ownership.

## Grounding and operations

The named tests DY1–DY9 cover concurrent/independent identity admission
and validation; route/stop/expiry and death interleavings with opaque snapshots;
capacity through startup/termination/recovery barriers; abnormal recovery and
named shutdown/intensity; sleep/wake and idle refresh; independent local domains
contending through Store CAS; bounded binary lifecycle/infrastructure reset; and
a held `unit_options` callback that holds no other identity (DY8, for a start,
and DY9, for a route's wake). Six more name the start and route rules:
start_waits_for_first_answer_not_the_directory, stop_ends_a_starting_unit,
unit_that_ends_before_its_first_answer, route_barrier_does_not_hold_the_directory,
stop_during_callback_leaves_no_child and orphan_of_a_dead_starter_is_stopped.
Further tests name the review cases, among them
a_replacement_does_not_answer_the_first_admissions_waiters,
a_cancelled_start_that_then_fails_is_busy,
a_stop_with_a_known_pid_does_not_wait_for_the_starter,
a_unit_down_during_settlement_keeps_it_settling,
a_waking_routes_delivery_survives_its_caller,
a_replacement_starts_with_no_routes_of_the_old_unit,
an_explicit_call_about_a_restarting_identity_and_an_unrelated_call,
repeated_stops_of_one_living_caller_hold_one_record,
a_cancelled_starts_child_announced_then_ended_terminally_is_busy,
a_settlement_read_before_a_childs_exit_keeps_it and
infrastructure_loss_answers_every_waiting_call (a killed Registry or child
supervisor; every waiting call is answered within 2,000 ms; and a stop, start, find or
route whose drained announcement meets a stopped Registry answers `{:error, :unavailable}`). The test module writes down the
directory's state table for one identity: each state (absent; starting before
the child's announcement, with or without a waiting stop; announced; first-answer
barrier; live; reconciling; settling) against each event (start and stop calls,
the supervisor's announcements, the starter's report, the barrier's report, the
Unit's DOWN, a helper's or waiting caller's DOWN, the reconcile and settle
reports), with the next state, the reply to the calling caller and the reply
owed to every other waiting start and stop; a start's `{:ok, pid}` names the
incarnation the table follows. The test process plays the directory by calling its callbacks, so it explores
branches at synchronized callback boundaries, not every legal timing. Fifteen
cases, one per template (every_explored_ordering_follows_the_state_table 1 to
15), each starting from a setup (a start with its announcement and report
pending; a start whose callback fails; a live Unit; a start whose starter dies
while its child start is in the supervisor) and a set of actions (a stop call, a
second start, the first start caller's death, the waiting stop caller's death,
the Unit's terminal or abnormal end, an abnormal end whose exit the supervisor
processes only when next asked, a terminal end likewise whose reconcile read the
supervisor serves before it processes the exit, and a live entry's idle
deadline). Before each choice the driver settles the asynchronous effects of the
last step: a running first-answer barrier's report (so the Unit's death can be
scheduled before or after that report is delivered, but not between the
barrier's snapshot and its report), the starter's report, a reconcile or settle
helper's read reaching the proxy that holds it, the DOWN of a watched Unit or a
waiting caller that has ended, a supervisor restart after an abnormal end, and
the Registry's cleanup (so, outside that one terminal template, a reconcile read
always sees the supervisor after it processed the exit); a callback may also
read the supervisor, or take queued announcements, within the step. It then
branches over the oldest pending directory message of each sender, the held
helper read, the supervisor's processing of a held exit, and each unused action
whose precondition holds. A schedule ends when no step remains enabled. An
earlier step can disable an unused template action. A message stale at the head
of its sender is delivered at once. A replayed prefix step that is not available
fails the run. The cases explore 19,608 branches in about 130 s in all. Every
transition is checked against the table and every reply against what the table
owes that caller (the Unit pid included); at the end, every caller that still
lives and waits must have been answered (a caller that died is owed nothing),
and no child is left without an entry. That is a test of these templates and
branches, not a proof, and not of other templates, several identities, routes,
or idle expiry beside a route, which the other tests cover.
They use real OTP infrastructure, DurableUnit, volatile Memory and Piece-local
barriers. The negative control temporarily bypasses the route processing barrier
in the actual production file; DY2 must fail, then the edit is reverted. With the
first-answer barrier, the `unit_options` callback or the route barrier back in
the directory, the start, DY8 and route-barrier scenarios fail; with a cancelled
generation's announcement ignored, the dead-starter scenario keeps its orphan.
Finite scenario results are tests, not universal recovery or exactly-once proofs.
Same-sender ordering, Registry, supervisor capacity/transient restart/intensity
and monotonic timers are upstream contracts, not locally proved laws.

Telemetry is **planned**, with no new events or payload logs. Config is
**supported** for construction settings, caller supervisor cap and idle
milliseconds, with no live changes. Control is **supported** for start/stop/route
with the results above; find is inspection, not monitoring. Inherited OTP crash
diagnostics remain caller Logger policy and may include payloads. Copied source
is Apache-2.0; rerun/adapt evidence after customization.

## Changes

- **2026-12-24 (breaking):** Invalid options now stop initialization before any infrastructure lookup.
  Direct `init/1` calls with invalid options return `{:stop, :invalid_options}`.
  Use `start_link/1` with the documented keyword options.

- **2026-12-24:** the README no longer says that `DurableUnit.init/1` recovers
  inside the supervisor; `runtime/durable-unit` moved its recovery behind the
  start. No code or API change.

- **2026-12-15 (breaking):** `start_link/1` now rejects duplicate keyword keys and
  boolean atoms (`true`, `false`) for `:name`, `:registry`, and `:supervisor`,
  and validates `:name` shapes (`nil`, non-boolean atom, `{:global, _}`, or
  `{:via, mod, _}` with non-boolean atom `mod`), returning `{:error, :invalid_options}`
  (while accepting `name: nil` as unnamed). **How to move:** pass unique
  allowlisted keyword options and non-boolean atom names/modules.

- 2026-12-14 (not breaking): `Directory` now catches `ArgumentError` when
  reading or updating a dead Registry table and marks the directory unavailable
  (`{:error, :unavailable}`) instead of crashing the shared directory process.

- 2026-12-13 (breaking): lost infrastructure answers every waiting call at once.
  Before, a start or stop that waited (on a start in flight) and a route that
  waited for a wake got no reply after the Registry or the child supervisor was
  lost, and their call ended by the 60,000 ms limit with an exit; they now get
  `{:error, :unavailable}` at once. A route whose barrier was outstanding now
  gets `{:indeterminate, :delivery}` at once from the directory, not the later
  answer of its route process. To move: handle `{:error, :unavailable}` as for
  any call after the loss (reset the subtree), and expect
  `{:indeterminate, :delivery}` for a route that was in flight.

- ELZ-416 (2026-11-26): the README names the current platform pins, Elixir
  1.20.5 and OTP 29.1.3 (before 1.20.4 and 29.1.2). No code or API change.
- ELZ-516: a start and a route run outside the directory, so one Unit's slow
  start, callback or barrier holds no other identity (#1203, part 1 of 3).
  Breaking:
  - A Unit that ends before its first answer gives `{:error, :start_failed}`
    (terminal end) or `{:error, :busy}`, not `{:ok, pid}`; `start/2` replies
    after the new Unit's first answer.
  - `find/2` and `route/3` answer `{:error, :busy}` while an identity is
    starting, including a supervisor restart until its first answer; `route/3`
    then sends nothing.
  - DY8's rule (every call waits behind a start) is gone: a slow
    `unit_options` callback or a slow route barrier no longer holds other
    identities. Two routes from different callers to one identity have no
    order between them.
  To move: treat `:busy` as today's declared start uncertainty and retry a
  start, find or route later.
