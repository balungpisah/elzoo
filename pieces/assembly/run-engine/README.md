# assembly/run-engine

`Elzoo.RunEngine` composes one checked pure pattern and one ordinary OTP
dispatcher over ready owners. It is not an agent loop, model/tool binding,
recipe loader, cluster owner or replacement for those owners. There is one
serialized engine per host identity and its DurableUnit. Old Run is unchanged;
this Assembly exclusively uses `RunApprovalRelease` on its allocated Run stream.

## Host construction

Use pinned Elixir/OTP and the existing dependency closure. The
host creates ordinary Registry/DynamicSupervisor/DynamicUnits infrastructure,
a durable conforming Store, RunApprovalRelease with its exclusive Lease, an
allocated Run and current execution Attempt, AsyncWork/Task.Supervisor, fixed
EffectIntent startup bindings and any RunResource owners. No new runtime,
supervisor factory, Budget owner, Approval owner or storage service is supplied.
The engine and Run owner must receive the same fixed binding mapping. The
engine checks recorded Effect digests against its supplied startup bindings,
including ASK before Run dispatch; it does not attest Run's private mapping.
The host serializes Run cancellation/Attempt changes and engine admission;
status polling is not a concurrency fence.

The engine opens its Unit on a fresh VM without a host warm-up. Its records
include the Aggregation join and PatternStep tracker, lifecycle decisions,
authorization decisions and Budget state. The Unit still decodes with `[:safe]`;
the host remains responsible for the atoms in its own terms, including pattern
state and binding facts.

`start_link(opts)` takes these fixed required facts (no defaults or hot changes):

- `identity`: UTF-8/no-NUL 1..160-byte Unit/stream identity; `run_id`: explicit
  allocated Run/accounting-period identity; `directory` and matching `store`.
- `run_owner`, trusted `tenant` and acting `principal`; `clock`: trusted
  zero-arity positive Unix-millisecond clock; `context`: current trusted
  authority/policy/approval/resource-grant supplier. Under `budget_rule: :pause`
  the Need is that `context` gives a `pause_deadline` after the clock each time the
  engine samples it for a record that it makes itself: a local-work outcome (sampled
  when its delivery is handled for commit, not at dispatch), an engine refusal or
  loss, and a nested start. A callback that gives a passed deadline is outside the
  Need: a first excess or a Budget exhaustion in the step of such a record still
  halts the engine.
- `pattern: {module, function, initial_plain_state}`. The prompt deterministic
  Operator accepts the exact neutral PatternStep input and returns
  `{:Transition, next_state, :none | {:some, request}}`.
- `schemas`: map from `{schema_id, version}` to
  `%{compiled: compiled_token, port: checked_port_map, digest: digest32}` where
  `PayloadSchema.build/2` returned `{:ok, compiled_token}`.
  Only schema identities/digests, not compiled schemas, enter durable state.
- `gate: %{id: utf8_no_nul_1_to_128_bytes, version: positive_int32, call: arity2}`;
  `bindings`: map from action kind to a binding or to a schema map, described
  below.
- `async_work`, `resources`: name-to-owner map (may be empty), `effect_intent`:
  binding-reference-to-ready-startup-options map (may be empty).
- `request_cap`: sealed integer 1..256; `budget`: ready Budget construction
  facts `%{id, incarnation, cap, unit}`; `budget_rule: :pause | :finish`;
  `run_deadline`: positive Unix milliseconds. Pause exhaustion requires a
  verified future `pause_deadline` before evaluating the driving input.
- `evidence: %{writer: existing_writer, stream: evidence_stream}` for canonical
  completed-outcome evidence readable by Run. Ordinary OTP `name` registration
  gives AsyncWork a stable receiver, normally a Registry name rather than PID.

The directory's Unit options use
`operator: {Elzoo.RunEngine, :step, %{version: 1, control: nil, slots: %{}, requests: %{}}}`
for the default protocol. Omitted `protocol_version` and explicit `1` retain
that v1 state, fingerprint and behavior. Explicit `protocol_version: 2` opts a
fresh native Unit into `%{version: 2, control: nil, slots: %{}, requests: %{}}`
and requires an `event_source` descriptor described below. Protocol selection
is fixed to the native Unit incarnation: recovery does not infer v2 from
retained state, and a v1 Unit cannot be converted to v2. The v2 fingerprint
includes source ID and version, not callback identity; replacement callbacks
with the same descriptor retain that identity.

Optional `expiry_reports: :owner` (with `protocol_version` 1 or 2) gives each slot
that the engine settles `expired` to the callable that owns it as an action
outcome ("Expiry reports" below). `:owner` is the only value. Absent, the engine
is the engine without the option, byte for byte: the same `:configure` record,
control and fingerprint, records, Unit state, pattern calls and charges. A
second `expiry_reports` key or any other value is
`{:stop, :invalid_options_or_recovery}` (`{:error, ...}` from `start_link/1`)
before any Unit starts. The option holds for the whole Run and every callable of
it. It is recorded as one more control key, `expiry_reports: :owner`, and in the
fingerprint, so a restart of the same Run with the option added or removed is
`:incompatible_recovery`, and a new Run configured on the same Unit takes the
option of its own start. The pure `step/2` reads it from the recorded control
only. The start options may gain members in a later in-place version; a caller
matches on the ones it uses.

Optional `messages: :while_active` (with `protocol_version` 1 or 2, with or
without `expiry_reports: :owner`) gives a `message` input to the root pattern also
while slots are active, as an input that settles no slot ("Recorded cycle and
obligations" below). `:while_active` is the only value. Absent, the engine is the
engine without the option, byte for byte: the same `:configure` record, control
and fingerprint, records, Unit state, pattern calls and charges. A second
`messages` key or any other value (`:idle`, `true` and `nil` among them) is
`{:stop, :invalid_options_or_recovery}` (`{:error, ...}` from `start_link/1`)
before any Unit starts. The option holds for the whole Run. It is recorded as one
more control key, `messages: :while_active`, and in the fingerprint, so a restart
of the same Run with the option added or removed is `:incompatible_recovery`, and
a new Run configured on the same Unit takes the option of its own start. The
fingerprint is wrapped as for `expiry_reports`, after it: the fingerprint with
`expiry_reports` applied (or without it) becomes the SHA-256 digest of the ETF of
`{:messages, :while_active, fingerprint}`. The pure `step/2` reads the option from
the recorded control only.

The native protocol is selected explicitly: authentic v2 frames decode as
`PatternStepV2` through `PatternStep.decode/2`; their
`PatternStepTrackerV2` is restored and validated as v2 history. The only
v1-to-v2 bridge is the validated RunResource-v1-to-native-v2 input envelope:
each resource input must first decode as PatternStep v1, then is tagged with the
selected native version, decoded and correlated again before ingestion. This
narrow conversion does not infer a protocol from stored frames or permit
general v1-to-v2 state conversion.

In either case, also set the Unit options `retention_count: 1024`,
`max_record_bytes: 16777216`,
`max_checkpoint_bytes: 33554432`, matching Store fold/limits and a prompt offer
callback that only sends each Outbox.Item to the dispatcher and returns `:ok`.
Call `DurableUnit.fold/1` and `limits/1` to construct that Store. Never run gate,
DU calls or outbox acknowledgement inside the offer callback or transition.

A `bindings` entry for an action kind is either a binding, or a schema map from
`schema_id` (UTF-8 text of 1 to 200 bytes, no NUL) to a binding, with at least
one entry. A binding is a map with the atom key `:id` and no binary key. A start
with any other entry value returns `{:error, :invalid_options_or_recovery}` and
starts no Unit. The engine chooses the binding of an action by its kind and,
for a schema map, by the `schema_id` of the action alone, never by
`schema_version`, payload or callable: a binding entry serves every action of
its kind, and a schema map has no default entry, so an action whose `schema_id`
is not a key is refused with `missing_binding` (after `payload_schema` and
`invalid_identity`). Every read of the binding of an occurrence, including the
expected `result` of an outcome or answer and the result that a nested finish
must match, uses the binding chosen for that action. The restart fingerprint
holds `{id, version}` of a binding entry and, for a schema map, the map from
each `schema_id` to `{id, version}`, so a changed schema map is an incompatible
restart. The test helper's `fixture/1` takes `effect_bindings`, a map from
binding reference to `{binding_module, adapter_context}` merged into the default
`"effect"` entry, and gives the same map to the engine and to the Run owner.

Each binding has stable `id`/`version`, trusted `effect_class`, `result:
{schema_id, version}`, `facts.(action)` and `proposal.(action)`. Facts supply
`estimate`, `unit`, `deadline_ms`; Effects additionally supply the immutable
`intent` with five-field identity, canonical arguments, binding reference/digest
and deadline. Resources add `resource_name`; `resource_close` has nil intent
because Resource owns its original cleanup. Local work supplies `work.(action)`
returning a bounded non-Effect MFA. Person asks supply `person.(action)`.
Nested bindings supply `nested.(action)` with typed payload/schema, pure MFA,
initial state and distinct Budget identity/incarnation; their cap is exactly
the parent's reserved share and their authority is narrowed. A nested binding
may give `state_bytes`, the state bound of the child: an integer from 1 to
65,536. With no `state_bytes` the bound is 65,536. The bound of the root is
65,536. A nested action whose `state_bytes` is outside 1 to 65,536, or whose
initial state is larger than its bound, is refused with `nested_input`. Payload cannot
select arbitrary modules, tenants, provider accounts or grants.

The host owns checked provisioning, authentication, schema/binding compatibility,
full retained history, physical fencing and confirmation of outstanding writes
before replacement. An indeterminate native outbox acknowledgement is reconciled
with the original item key and nonce through `Elzoo.DurableLog.confirm_ack/2`; only
a matching committed receipt resumes progress. Missing, pending, unavailable,
malformed, mismatched or superseded confirmation remains `ack_unknown`, and an
empty pending list is not proof of the original acknowledgement. Before replacement,
the host fences old tasks, owners, callers and connections; this ack reconciliation
does not replace confirmation of other outstanding writes. Pure pattern/gate
callbacks must terminate promptly and avoid hostile allocation; byte bounds are
not a sandbox. A receiver-only
restart keeps its AsyncWork controller; replacing that controller requires
tearing down the predecessor task subtree first.

The engine traps exits (`Process.flag(:trap_exit, true)`) and keeps each
started `EffectIntent` process linked and monitored so an early or abnormal
intent exit cleans up tracking without crashing the engine, while an engine
shutdown (`terminate/2`), kill, or unpaired-retry fence stops live intents.
When a slot reaches `:settled` (or a Resource reports `:closed`) and its
`EffectIntent.status/1` is terminal (`{:Definite, _, _}`, `{:Confirmed, _}`,
`{:Stranded, _}`, or `flags.disarmed == true`), the engine stops that intent
process and clears its monitor; non-terminal or unconfirmed-stop intents remain
tracked for later sweeps, `fence_unpaired/2`, and `terminate/2`. The host still
owns fencing of any external provider tasks, stores, and predecessor owners
before a new start.

## Input and controls

For existing v1 inputs, `input(engine, stable_id, neutral_input_without_at_ms,
verified_context)` reads the clock once, before it reconciles the owner's Run view, and
records that time. Context contains `run_id`, execution `attempt_id`, and where
applicable `occurrence: {request_ordinal, action_index}`, authenticated
`verified_person`, truthful actual cost/dispatch/loss or Resource correlation.
The same admitted ID retains its original data and time on retry. Changed bytes
are a conflict, not another invocation. Applied/duplicate means the DU result
committed, not merely that a message was sent. Other results are bounded error
or indeterminate classifications; never choose another ID to evade uncertainty.
An input whose step settles its own open slot is checked before it is written (ELZ-430,
the retained-input rule) when its step stores a positive actual (an answer, a model or
tool call's outcome) or leaves the Run paused: an input that comes while the Run is
paused, or, under `budget_rule: :pause`, one whose own step enters the pause on a Budget
that an earlier step exhausted (a Resource cursor's settlement, for one). It is written
only when the state that its step writes fits and so does each charge that the slot's
parents take later (counted at its largest, with no release that would come after it,
together with what the sweep of that charge's Budget step adds to its other held
entries), and, while no stop was pending, the room for a stop that admission keeps
(below). When the step leaves the Run paused, the input must also be kept where the fold
keeps it for continue: as the slot's pending input, while the slot's callable and the
generation are open, the slot is of the current Attempt and no stop is pending (in v2
the fold keeps it only with the room). An input that the fold would settle without
keeping it there is refused, never settled without it; one whose slot belongs to a
closed callable is applied and not kept (a tool result of a child that already
finished, for one: the child is closed, and what its parent keeps is the parent's own
outcome). A step that sets a Budget stop takes its stop and mark from the room: the
state with the mark fits with the part of the 227 bytes that no check admits which that
state can still take left free (a longer Attempt ID, the wider encodings of the Run
revision and the deadlines, the phase; what an earlier step took of them, such as a Run
revision that grew from 255 to 256, is not kept twice). A state that lacks the room for
that step (its 468 bytes and that part, after its later charges and waits) is one that
an earlier revision recorded near the bound, since every state that this revision
writes with no stop pending keeps it: there the stop is taken when the unmarked step
fits the bound, as the earlier revision took it, and marked when its mark fits too.
Otherwise `input/4` returns `{:error, :record_size}` and appends no record of the input;
a Run view that the call journaled first (when the owner had moved, before the check)
stays. The actual is neither capped nor dropped from an applied step, and the slot stays
open: the same input, sent again (nothing of it is recorded), is taken once the state
has that room, and otherwise its deadline, a change of Attempt or the end of the Run
settles the slot with no actual. The same rule decides every other record that settles
a slot. A local work's outcome, which the engine takes from its mailbox at the work's
estimate, is dropped with no append of it, and its slot stays open the same way. A
Resource entry's input is not committed, and its entry stays unconsumed for a later
pass (see the limits of the invocation entries). An outcome that the engine gives
itself (a refusal, a nested parent's outcome, whose actual admission counted when it
admitted the child, the `local_restart` loss that a start or a replacement Unit records
for running local work whose task the engine does not hold, and the `lost_outcome` of a model or tool call whose intent was
already tried) is not written, and its slot stays as it is. A refusal or a nested
outcome is given again by a later drain; a `local_restart` or `lost_outcome` loss, which
no drain selects again, is kept by the engine and given again by the drain, one loss per
round, after a pending stop and after the retained inputs and held reports that the
drain gives first, once it fits, at the latest after a continue resumes the Run, with no
second dispatch to the provider and no new intent attempt. After each append the drain
selects again, so a stop or a report that the append set comes first and a slot that its
expiry pass settled gets no loss record; a loss refused again is skipped for the rest of
that drain, so it neither blocks the other losses nor loops: each kept loss is tried at
most once per drain unless an append settles it, so a drain whose losses are all refused
ends after one try of each. Recovery that finds a loss
while a retained input or held report can already be given (a continue committed before a
crash) keeps the loss for the drain instead of recording it first. An engine that stops
forgets a kept loss; the next start or replacement Unit finds it again only by the same
recovery: running local work whose task the engine does not hold (`local_restart`), and a non-Approval model or tool call in
`:running` or `:reconcile` whose intent owner is active again with a tried attempt
(`lost_outcome`). A read-only intent owner moves the slot to `:reconcile` with
`reconciliation: :read_only` instead, which no drain selects; a call held for Approval
(`request_key`) is routed by the Run's release, not by this recovery. Observed: a v2
tool call whose active owner was recovered at an engine restart, and v2 local work at a
restart and, after a restart, at a same-Attempt replacement Unit; model calls, v1 and a read-only owner at
that point are not exercised.

A replacement Unit keeps the local work that the engine holds (ELZ-482). The engine's
AsyncWork tasks and the local-work outcomes it keeps for delivery belong to the engine
process, not to its Unit: at a replacement Unit the engine keeps both, and its recovery
records `local_restart` only for running local work whose task the engine does not hold
(at a start of a new engine process that is every running local work). A slot whose task
the engine holds stays `:running`, and the task's own outcome settles it through the
ordinary delivery (`{:completed, value}` as `completed`; an AsyncWork loss as `failed`
with reason `local_lost`), kept until an unfinished recovery finishes, also across a
further replacement Unit. A late outcome cannot settle a slot again. The replacement's release stage does
not release or dispatch again running local work whose task the engine holds (an
approved one included). The engine forgets a
task once its slot settles, by any path (its outcome, a cancel, an expiry pass, a change
of Attempt or the end of the Run). A slot that a change of Attempt or the end of the Run
closes during the recovery has its task cancelled by the rule below (ELZ-496). Observed:
`replacement_keeps_held_work` (v1 and v2, AsyncWork at `max_concurrency: 1`).

Every ingress refusal that `input/4` gives after it has
reconciled the owner's Run view and the Resources (`current/1`): a record that is too
large, an ID conflict, an invalid correlation or payload, `record_size`, writes nothing of
the refused input, and the reply is that refusal; the drain then serves what `current/1`
committed (a stop that a Resource outcome set in the same call, for one). When that drain
ends in a halt (the owner refuses completion with no terminal view:
`:terminal_commit_pending`, for one) the reply is still the refusal and `status/1` shows
the halt; when a completion stop's evidence append is not reported committed by the
evidence Writer (`{:indeterminate, info}`, a rejection or conflict), the engine sends no
`:complete` command for that stop (it comes only after a committed row; owner commands
that the same drain made before it, such as an Approval request of another slot, may
already have been sent), the halted
engine does not append again, and it halts `:delivery_unknown` with its cached state
cleared (a restart decides the stop again and may append a fresh evidence row, which its
command then names); when the drain exits or raises the engine halts
`:delivery_unknown` with its cached state cleared, and the outcome is unknown: an owner
command may already have been sent and committed (the forward-then-exit test below sees
the owner's terminal row), so the halt does not imply that nothing was sent. The raise
case is read from the source (no test makes the drain raise); the exit and the Writer's
indeterminate reply are tested. A refused outcome from
the engine's mailbox is drained the same way, and a v2
mailbox delivery whose work after `current/1` exits or raises halts the engine the same way rather
than keeping the state from before `current/1`. Approved work whose loss recovery holds
(queued behind a held report, or refused for room) is not released again by the start's
or a replacement Unit's release of approved work, so it is not dispatched a second time.
The time checks stay before
reconciliation (they write nothing). The step stores the actual twice in the Budget and
once in the slot; a slot that the step settles frees its 4,096-byte reserve and its
listed wait, while a slot that keeps the input as its pending input while paused frees
its listed wait but keeps its reserve (it stays active until continue gives the input),
so near the bound a paused Run refuses a smaller actual than a running one.

`control(engine, id, command, context)` routes begin-Attempt, Approval evidence
or revocation through Run; pause/verified-person continue through lifecycle;
targeted cancellation closes local tracking before AsyncWork cancellation. A pause, a
continue and a cancel read the clock once, before the owner's Run view is reconciled,
and record that time; a sample that is not a time from 1 to 2^63 - 1 (`nil` included)
gives `{:error, :invalid_control}` with no write. A begin-Attempt and Approval
evidence read it for no record of their own (a Run view that the engine then journals
takes its own sample). A halted engine answers every control with its stored halt
(`{:error, reason}`, the `reconciliation` of `status/1`) before it checks the control,
with no write.
Run allocation/start coordination stays with the host. No reset, rearm, retry,
generic router or child-Run action exists. `status/1` returns `{:ok, map}`
exposing committed phase, charge count, occurrence classifications/joins and
reconciliation (not payloads, credentials, raw consent or opaque work
references), or `{:error, :unavailable}` when the Unit is down and durable
recovery fails (without crashing or halting the engine).

`deadlines(engine)` returns `{:ok, %{phase: phase, run_deadline: ms,
pause_deadline: ms | nil}}` (or `{:error, :unavailable}` when the Unit is down
and durable recovery fails, without crashing or halting the engine), read from
the same committed state as `status/1`,
which shows neither deadline. `phase` is the `phase` that `status/1` gives at that
point (`:active`, `:waiting`, `:paused` or `:terminal`). `run_deadline` is the
committed Run deadline in Unix milliseconds: the `run_deadline` start option until
the first `continue` that resumes the Run, then the `run_deadline` of the last
such `continue`, in every phase, also after a terminal outcome. `pause_deadline`
is the committed pause deadline when `phase` is `:paused` and `nil` in every other
phase: the `pause_deadline` of the `pause` control, or for an internal pause (a
Budget exhaustion or an expiry report under `budget_rule: :pause`) the
`pause_deadline` of the trusted `context` of the record that paused the Run; a Run
that is already paused keeps its pause deadline, and a `continue` that resumes the
Run clears it. A timely, verified `continue` can be applied (`{:ok, :applied}`)
while an exhausted Budget keeps the Run paused: it changes neither deadline, so
the read still gives the old Run deadline and the pause deadline. After a restart on
the journal both values come from the recovered state, never from the start
options (the `run_deadline` start option at a restart is the original value, part
of the fingerprint). The engine has no timer: a host that wakes a Run at its
deadline reads the current one here after a `continue`, an internal pause or a
restart.

A begin-Attempt or Approval-evidence control whose Run command is applied runs
the release and then drains the engine, as `input/4` and pause/continue do, and
replies only after that drain. So an approved root `finish` with a completed
source ends the Run before the reply, and an approved `finish` of a nested child
gives its parent the outcome before the reply. When the drain ends in a halt, the
control replies with that error, as `input/4` does. A control whose Run command is
refused or unchanged replies `{:error, {:run_control, _}}` and does not drain. A
pause or continue control whose ID is the ID of a recorded input of another kind
gives `{:error, :input_id_conflict}`, commits nothing, and the engine goes on.

`input/4`, `control/4`, `status/1` and `deadlines/1` each wait for the engine
process for at most 60,000 ms (one fixed limit; the functions take no limit
operand or option). `status/1` and `deadlines/1` are calls to the same process, so
each replies only after an input that the engine is working on. An input at the
bounds of this Piece (64 active, 256 lifetime actions) took about 4.2 to 5.0 s
alone and beside the Piece suite in 10
runs each on a shared worker host, most of it the journal write path of the
owners below this Piece, so the 5,000 ms default of `GenServer.call/2` would be
too near for any caller. The engine uses the same limit for its Unit's steps
and its startup snapshot. An input caller's wait starts before the Unit step
starts, so if that step reaches the limit, the caller can time out with an
uncertain outcome before the engine records the halt. A caller that needs a
shorter wait runs the call in a process of its own and gives up the wait there
(`Task.async/1`, then `Task.yield/2` and `Task.shutdown/2`). When a call ends
by the limit or the caller stops waiting, the exit says nothing about whether
the input was applied. The caller's exit does not interrupt the engine's
processing. The existing rule above is the only guidance:
send the same ID again, never another; `{:ok, :applied}` or `{:ok, :duplicate}`
means the result committed, and changed bytes are `{:error, :input_id_conflict}`.

For native v2, an outside-event `wait_event` is activated from the configured
source head. The activation samples trusted time after that head read, fixes
the source cursor, ticket, source identity and deadline once committed, and is
not exposed as waiting until its input/result pair is confirmed. A fresh event
candidate is read and corroborated before its recorded time is sampled; that one
sample is read before the owner's Run view is reconciled, and the event records it
(the checks of the wait and the owner after that reconciliation take the same time).
Replay of the original paired input ID uses retained facts and does not call the
source, clock or Operator; changed bytes conflict. Fenced restart preserves a waiting
cursor and deadline. There is no automatic source polling or new Run/Attempt on
recovery.

When a fresh activation would exceed the hard state bound or spend reserved
admission room, the engine leaves the slot ready with its reservation and
deadline. It writes no activation and exposes no waiting ticket. Later
eligible slots can progress in key order. The engine reconsiders the ready
slot after a committed change or on the next drain. A size deferral alone
leaves the triggering call's applied or duplicate reply intact. Use
`status/1` to see whether the slot is still ready and `event_waits/3` to
read a waiting ticket after activation commits.

At the deadline, an eligible ready slot of the current Attempt takes the
`run_or_authority` refusal, including an approved ready event that still has its
request key after a failed or size-deferred activation. This also applies when
a successful source-head read or a definitive approval revalidation refusal
returns at or beyond the deadline and the owner and slot are still eligible.
Before that deadline, a definitive refusal when releasing or revalidating
its approval settles the selected ready event with
`approval_refused`, without activating it. A release that is still waiting
leaves the event ready for another drain and permits later eligible slots
to progress. A paused drain leaves a ready slot for the next eligible drain.
Owner, source, fenced lookup and storage errors keep their error paths.

The v2 source descriptor has exactly `id`, `version`, `head` and `read`:
`%{id: id, version: positive_integer, head: head_fun, read: read_fun}`. `id`
is nonempty UTF-8 text without NUL, 1..200 bytes; callbacks have arities one
and two. Both receive exactly `%{tenant: configured_tenant,
principal: configured_principal, run_id: allocated_run_id}`; `head/1` returns
`{:ok, %{revision: nonnegative_integer, low_water: nonnegative_integer}}`.
`read/2` receives that scope and requested event ID and returns
`{:ok, %{head: head, event: event}}`; the event has exactly `id`, `source_id`,
`sequence`, `correlation_id`, `schema_id`, `schema_version` and canonical
`payload`. Event IDs retain
PatternStep's nonempty UTF-8 rule and native ingress bound; the source
descriptor's 200-byte ID limit is not an event-ID limit. Provider I/O is
outside Budget. The host must supply stable, prompt, read-only callbacks and
truthful scope; this interface does not authenticate a production source or
enforce callback resource bounds.

Fresh-event failures are exactly `:invalid_correlation`, `:invalid_payload`,
`:source_not_found`, `:source_unavailable` and `:source_gap`; `:invalid_input` for a
clock sample that is not a time from 1 to 2^63 - 1 and `:pause_deadline_required` for
a context `pause_deadline` above 2^63 - 1, both with no write, or under
`budget_rule: :pause` one that is not after the sample; and `:unavailable`
when the lookup of the input ID in the engine's journal fails after the source
read (see Failure, size and audit limits). They append no record of the
submitted event and do not settle its wait. A failure after the source read
keeps what `current/1` committed after the read: a Run-view synchronization and,
when it recovered a replacement Unit, the records of that recovery and its drain
(running local work whose task the engine does not hold settled `local_restart`, for
one). The same
`{:error, :unavailable}` is also the reply when the event committed and the
drain after it halted on a failed winner read: `status/1` shows
`reconciliation: nil` after the failed lookup (the call added no record, and the
same input is sent again under the same ID) and `reconciliation: :unavailable`
after the halt. Oversized fresh candidates return `:invalid_payload`. Provider
errors are `{:error, :unavailable}` or `{:error, :gap}` from `head/1`, and
`{:error, :not_found}`, `{:error, :unavailable}` or `{:error, :gap}` from
`read/2`. `:unavailable` maps to `:source_unavailable`, `:gap` maps to
`:source_gap`, and `read/2`'s `:not_found` maps to `:source_not_found`. A malformed
head with `low_water > revision`, or an event sequence beyond its returned
head, is unavailable; an otherwise valid sequence at or behind the activation
cursor is `:invalid_correlation`. A valid sequence is positive and no greater
than the corroborated head. The first profile starts at low-water zero.
Low-water advancement or a cursor beyond the head is a gap, not an empty queue
or new baseline.

Before `read/2`, the Engine validates the v2 input envelope and native ingress
bound, the current waiting slot, Run/Attempt/occurrence/action/source/ticket
correlation, the selected binding's result schema and bounded payload. The
caller cannot supply `at_ms`, verification fields, nonzero actual or a claim
that work was dispatched: those context/input shapes are refused before source
I/O. After the read, the requested event ID, configured source ID, activation
ticket, selected result schema/version and canonical payload bytes must match
the returned event. An accepted event is paired with the original input ID;
replay after source loss does not perform a fresh read.

If an outside-event input arrives while paused, it settles once. The first
receipt, JSON pending input and pending order are retained for resume; the full
protocol record remains in durable history and is not duplicated in native
pending state. The Engine preflights the complete pending candidate and final
native state against the size bounds before append; an over-bound input is
refused without appending. The first accepted receipt is retained as its
original input ID and sequence, not replaced by replay.

An unpaired retry of an original outside-event input stops the Unit,
AsyncWork, and live `EffectIntent` owners before the Engine returns
`:delivery_unknown` and stops after the reply. If any stop cannot be
confirmed, `:stop_unknown` leaves the Engine halted. The host owns fencing
callers, the Run owner, source/provider and connection trees before any
replacement; this is not a general physical cancellation guarantee.

An estimate of exactly integer zero takes a no-reservation path only for a
native v2 `wait_event`: it runs Budget's public `:status` step, retains the
returned Budget state, and stores `reservation: nil`. There is no fabricated
Budget entry or charge; settlement of that nil reservation is a no-op. A
positive wait estimate reserves; settlement, expiry, cancellation, Attempt
change and Run close release its reservation with actual zero. A source failure
leaves the wait and its positive reservation pending until an authorized close. All other
actions and versions retain their existing reserve path.
Separately dispatched work after an event is charged by its own estimate.

### Read-only event waits

`event_waits(engine, scope, limits)` is a bounded read-only API with the same
60,000 ms caller limit as `result/3`. It uses the same exact optional
`result_reader: %{evidence_store: store, retention_count: positive_integer}`
configuration. Scope and limits are validated before Run-owner or Store I/O.
`scope` has exactly `tenant`, `principal` and `run_id`, each matching the
Engine's fixed configuration. `limits` has exactly positive integer
`max_records` and `max_bytes`; maxima are 65,536 records and 536,870,912 bytes. The result is
`{:ok, %{run_id: ..., attempt_id: ..., waits: [...]}}`; each wait has exactly
`occurrence`, `action_id`, `source_id`, `correlation_id`, `cursor`,
`deadline_ms`, `status`, `outcome` and `accepted_event`. Status is `:waiting`,
`:settled` or `:closed`. `accepted_event` is nil unless an outside event settled
the wait, then exactly
`%{event_id: ..., input_id: ..., sequence: ...}`; the configured event ID is
returned verbatim. `control.stop_pending`, terminal native state or a committed
terminal Run closes an unsettled wait with nil outcome and no receipt. A
settled expiry or cancellation retains its outcome and may have no receipt;
outside-event settlement retains its accepted receipt.

The reader folds complete retained Unit history with public row validation and
the DurableUnit reducer, verifies activation/input/result and original receipt
pairing, and rechecks the stable stream heads and the Run's own owner facts:
`id`, `outcome`, `operation_id`, `current_attempt`, `completion_revision` and
`evidence_ref`, not `revision`, which is the revision of the owner's whole
stream. An owner command that leaves those six facts equal, of another Run of a
shared owner or of this Run (such as an `attach_child`), does not fail the read;
one that changes one of them (such as a `begin_attempt` or `cancel` of this
Run) during the read gives `{:error, :unavailable}`. It reads no clock and calls
no source callback, Operator, pattern, gate, schema, binding or work callback;
it does not mutate, repair, acknowledge, expire or use a private cache. At most
`64 * request_cap` waits are returned; valid waits are not truncated to
`request_cap`. A v1 Engine with configured reader returns an empty wait list.
Errors are exactly `{:error, :scope}`, `{:error, :invalid_limits}`,
`{:error, :reader_unconfigured}`, `{:error, :history}`,
`{:error, :unavailable}` and `{:error, :read_limit}`; owner/identity mismatch
is not an empty result.

### Read-only Run transcript

`transcript(engine, scope, limits)` shows what one Run did, from its committed
history in commit order. It takes the same call path, 60,000 ms caller limit,
exact `scope` and `limits`, optional `result_reader` configuration, reading,
budgets, rechecks and errors as `event_waits/3` (the owner recheck compares the
Run's own six facts, so an owner command that leaves them equal, of another Run
or of this one, does not fail it; the stream heads are rechecked as there):
`{:error, :scope}`, `{:error, :invalid_limits}`,
`{:error, :reader_unconfigured}`, `{:error, :read_limit}`,
`{:error, :history}` and `{:error, :unavailable}`. There is no completion
selection, so `:completion_mismatch` does not occur. It works for every Run state;
a running, waiting, paused or ASK Run returns its history so far. The result is
`{:ok, %{run_id: run_id, entries: [entry]}}`.

Each entry is derived from the change of the folded state that one committed
record makes, together with that record. Every entry has `type`, `sequence` (the
Unit row of the input that holds the record; its result row is the next one) and
`at_ms`, the record's own time: `input["at_ms"]` of a protocol record, `at_ms` of
a gate, admission, authorization, nested, finish, nested-actual, resource-cursor
or event-activation record, `view.at_ms` of a `:run_view` record,
`command.at_ms` of a `:lifecycle` record, and `nil` for `:configure`,
`:precheck`, `:continuation` and `:resume_input`. Within one record, entries come
in this type order, then by occurrence (the engine's `{request, index}`). A `path`
lists the occurrences of the enclosing `nested_callable` actions from the root
down; it is `[]` in the root callable.

| `type` | Further fields |
| --- | --- |
| `:input` | `input_id`, `kind`: each committed protocol record of the scoped Run |
| `:gate` | `occurrence`, `verdict` (`:allow`, `:deny`), `reason`, `gate_id`, `gate_version` |
| `:action` | `occurrence`, `path`, `attempt_id`, `kind`, `action_id`, `schema_id`, `schema_version`, `payload`: the slot is admitted |
| `:authorization` | `occurrence`, `verdict` (`:allow`, `:ask`, `:deny`, or `:refused` when no decision was recorded), `policy` (`%{id, version, content_hash}` or `nil`) |
| `:nested_start` | `occurrence` of the `nested_callable` action, `schema_id`, `schema_version`, `payload` of the start |
| `:nested_finish` | `occurrence` of the `nested_callable` action, `schema_id`, `schema_version`, `payload` of the child's first admitted finish that the engine keeps |
| `:settlement` | `occurrence`, `path`, `action_id`, `outcome`, `by` (the kind of the settling record, such as `:protocol`, `:run_view` or `:finish`), `reason`, `actual` |
| `:actual` | `occurrence`, `actual`: a settled slot's actual changes later from none to an integer |
| `:terminal` | `outcome`: the Run becomes terminal |

A settlement has a `reason` only when the settling record is a protocol outcome
under the refusal schema `elzoo.run-engine.refusal` whose correlation occurrence
and `action_id` name that slot and whose own effect settled it, as the engine's
own expiry pass and protocol rule of that fold step decide (the reader reruns that
pure engine code on the folded state before the record; it calls no callback, and
like the fold it depends on the current engine code); a slot that the same
record settles by expiry (the named slot too, when its deadline had passed and the
outcome came too late) or
`run_closed`, and the closers inside a fold step (`attempt_closed`,
`run_closed`, `local_closed`), give `nil`, and `by` tells them apart. `actual` is
`0` for a `finish` action settled by its `:finish` record and `:unknown` when no
actual is recorded. Gate and precheck records settle no slot; a refusal settles
later through the engine's outcome record. A span of an action is its `:action`
entry to its `:settlement` entry in recorded time; the reader reads no clock.
A `:resume_input` record that gives a held expiry report (`expiry_reports:
:owner`) gives no entry, as for a resumed paused input: the slot's `:settlement`
entry stays in the expiring input's record with `by: :protocol` and `reason: nil`,
and the actions that the report's request opens appear from their own records.
A `message` given to the root under `messages: :while_active` adds no entry of its
own beyond its `:input` entry.
Entry types, fields and `by` kinds may gain members in a later in-place version;
a caller matches on the ones it uses.

Only the scoped Run's entries are returned: on a Unit whose history holds earlier
Runs, entries start at the record that configures the scoped `run_id`, and a
protocol record of another Run (a late input of an earlier Run) gives none. The
reader calls no Operator, pattern, gate, schema, binding, work, resource, source or
clock callback and does not start, drain, repair, append, acknowledge, checkpoint
or mutate anything; two reads of an unchanged history are equal. It is the
committed history of a Run (live via `transcript/3` or cold via
`read_transcript/3` without a running engine), not an audit record, metric,
trace export or cache, and it emits no telemetry. The payload of a host-supplied
outcome is not an entry (`result/3` / `read_result/3` give the completion
payload, `event_waits/3` the wait receipts). The host must supply full retained
history; a pruned history is refused, not summarized.

`read_transcript(opts, scope, limits)` and `read_result(opts, scope, limits)`
perform the same bounded read-only projection directly from the Unit store
(`:store`, `:identity`) and the `RunApprovalRelease` store (`:run_store`,
`:run_stream`) without starting a `RunEngine` GenServer, without starting a
`DurableUnit` or `RunApprovalRelease` process, without claiming a `Lease`, and
without mutating any store. `opts` is a keyword list containing only the
supported keys (`:store`, `:identity`, `:run_store`, `:run_stream`, `:run_id`,
`:tenant`, `:principal`, `:bindings`, plus optional `:result_reader`,
`:evidence` with `:stream` or `:stream` + `:writer`, `:protocol_version`, and
`:event_source`); malformed, duplicate, or unknown option keys return
`{:error, :invalid_options}`. Cold reads enforce the exact same scope, limits,
reader configuration, payload/read bounds, retained-history checks,
`owner_snapshot` rechecks, and error taxonomy as live `result/3` and
`transcript/3`, returning `{:error, :not_found}` when the Run stream or Run
record is absent. Each cold read replays the shared Run stream from
`low_water: 0` twice (before and after reading the Unit/evidence history),
outside `limits`; a pruned, damaged, or mid-read-shifting Run stream (including
a page-to-page head shift under a live owner's renewals) returns
`{:error, :unavailable}`. Cold reads execute in the caller process, so calling
them inside an open PostgreSQL transaction fails closed with
`{:error, :unavailable}`.

### Read-only Run result

`result(engine, scope, limits)` uses the same 60,000 ms caller limit. A caller
timeout stops waiting; it does not cancel the queued result request or its Store
reads, which may continue after the caller has returned. The exact
scope map is `%{tenant: trusted_tenant, principal: trusted_principal,
run_id: allocated_run_id}`; each value is bounded UTF-8 text and must match the
host's fixed configuration. Limits are exactly
`%{max_records: positive_integer, max_bytes: positive_integer}`, capped at
65,536 inspected rows and 536,870,912 canonical bytes. Scope and limit
validation happens before any Run-owner or Store read. A host may omit the
optional `result_reader: %{evidence_store: store, retention_count: positive_integer}`;
existing callers then keep starting normally and a valid result request returns
`{:error, :reader_unconfigured}`. Malformed reader configuration is rejected
before DynamicUnits starts a Unit. The host supplies the configured canonical
evidence Store and the same retention count used by the Unit.

The authoritative Run owner is read first. A nonterminal Run, including paused
or waiting-for-person ASK, returns `{:pending, :not_completed}`; a terminal Run
with outcome `:cancelled`, `:out_of_budget` or `:out_of_time` returns
`{:terminal, outcome}` and reads no history, in v1 and v2 alike. A `completed` or
`failed` Run causes history reads in both versions (a `failed` Run below; before
ELZ-420 a `failed` Run returned `{:terminal, :failed}` with no read). For v2, the
selected completion source may be a directly completed `wait_event` or later
`local_work` after an outside event. In either case, the reader cross-checks the
activation record and accepted event receipt against the paired input/result
history and completion evidence. The ordinary reader scans committed Unit rows from
sequence 1 in Store pages of up to 64 rows (fewer when the record budget has less
room left), folds
recorded input/result pairs with
`DurableUnit.fold/1`, and cross-checks the first accepted settlement of the
exact completion source occurrence, Run, Attempt, operation, action, slot and
canonical completion-evidence row referenced by the Run owner. It returns
`{:ok, %{run_id, attempt_id, operation_id, action_id, schema_id,
schema_version, payload, evidence_ref}}` with the original outcome payload and
schema identity. The evidence row and every Unit row share the same record and canonical-byte
budgets, including rows already verified; the 16,777,216-byte per-record limit still
applies. A row is charged after its page is read: a read that ends in `:read_limit` on
the byte budget may first have loaded one whole page, up to 64 rows of at most
16,777,216 bytes each, so `max_bytes` bounds what a read accepts, not what it holds.

For live `result/3` and `transcript/3`, an optional Store prefix identity
allows the engine to retain a verified fold, its provenance candidates,
transcript entries and cumulative charges. The engine builds it with a full
attested replay after startup recovery (including delivery of a pending stop)
and advances it after its own commits and at read
time for other committed rows. On a stable, unpruned attested prefix the Unit
verification and decode work covers only the new suffix, including the first
read after settlement. Every page and the final empty-tail observation must
agree on identity and head. The retained fold is discarded on unsupported,
unavailable or malformed attestation, a changed identity or inconsistent head;
the answer then uses the ordinary full replay from sequence 1. A mutation on
another stream of the installation may conservatively invalidate the identity.
A fresh attested fold requires a fresh verified replay; ordinary replay never
assigns a new identity. When a stable attested build would exceed its maximum record
or canonical-byte budget, the engine remembers only the exhausted budget and
its Store identity and head. Later commits check that continuity before skipping
another optional build. A changed or failed observation discards that marker.
It cannot answer a read: the public reader still uses the existing ordinary
replay and its own limits and error ordering. Owner and evidence verification and their rechecks
are unchanged. Transcript projection and returned output still scale with the
transcript; no wall-time guarantee is made. Cold `read_result/3` and `read_transcript/3`, and live `event_waits/3`,
use ordinary full verification.

A `failed` Run is read in the same way; the owner's `reason` is not read, since
it describes and proves nothing. The reader looks in the folded history for the
root failure of the owner's current Attempt: a `:finish` record with no source
(see "Recorded cycle and obligations") whose pure fold, replayed on the state
before it, gives exactly the recorded state (under a fold that can have recorded
it, below), for a root `finish` of that Attempt
whose admitted action is exactly the action of its request frame (as terms, so
`1` and `1.0` differ) and names no action. Every other step of the history into
a pending failure (a record changed to name an action, for example) is
`{:error, :history}`. While a stop is pending (any stop, ELZ-430), a record that
changes the pending stop, its mark (below), its completion or the Attempt, and a
Run view that ends the Run or changes the Attempt, are replayed the same way, also
in v1: the replay must give exactly (`===`, so `1` and `1.0` differ) the recorded
state under the current fold or under the fold before ELZ-430, else
`{:error, :history}`. The recorded state cannot show which fold wrote a step, so a
step is accepted only when it equals one of them exactly; a history that the fold
before ELZ-430 recorded (a stop kept at a change of Attempt, a lifecycle stop that
replaced a pending one, a stop without its mark) reads as recorded. The mark of each
recorded step, in v1 and v2, must be one that either fold leaves after that step (its
presence and its value), also while the stop stays pending, and protocol v2 checks
each step of its event waits under the same folds, with the mark among its close
markers. Every terminal Run view is replayed so too, with or without a pending stop, in
v1 and v2: its close as the revisions before ELZ-215 recorded it (the running local
work closed, a waiting ask left open) is `{:error, :history}`. This holds for every verified fold
of the history, the read of a `completed` Run, `event_waits/3` and `transcript/3`
included, so a completion or a root failure that the reader selects belongs to the
owner's current Attempt. With one, the Run, Attempt and
operation, the finish slot (settled `completed`, the Run's completion), the
terminal `failed` state and the canonical evidence row that the owner names (in
the configured stream, its four keys naming the finish action) must agree, and
the reply is
`{:failed, %{run_id, attempt_id, operation_id, action_id, schema_id,
schema_version, payload, evidence_ref}}` with the finish's own action ID, schema
identity and payload. Any disagreement is `{:error, :completion_mismatch}` or
`{:error, :history}`, never `{:terminal, :failed}`. With none (a failure of an
older Attempt, dropped at the change of Attempt, does not count), a history that
reads whole and whose state is the owner's Run, operation and current Attempt
gives `{:terminal, :failed}`: a failure that the owner recorded without the
pattern. A history that cannot show which (damaged, unavailable or over the
limits) gives its bounded error, never `{:terminal, :failed}`; so does a Unit that
lags an Attempt that a host began directly on the owner (`{:error, :history}`).
The evidence row and the Unit rows share the budgets as above.

This is a read-only audit path: it does not call the Operator, pattern, gate,
schema-validation, clock, binding, work or resource callbacks, use checkpoints
or state-read shortcuts, or start, drain, repair, append, acknowledge or mutate
the Unit. It refuses unavailable,
unknown, pruned, gapped, staged, unpaired, over-budget or invalid history and
rechecks the stream heads and the Run's own owner facts (the six that
`event_waits/3` compares, not the owner's stream revision) before returning, so
an owner command that leaves them equal, of another Run of a shared owner or of
this Run, does not fail it. Later duplicate,
late or otherwise non-settling records do not replace or invalidate the first
accepted outcome. The existing `status/1` remains payload-free. The host must
provide full retained history and a Store that truthfully reports committed
append visibility; this API does not repair history or create a cancellation
runtime. Bounded error results are `{:error, :scope}`,
`{:error, :invalid_limits}`, `{:error, :reader_unconfigured}`,
`{:error, :read_limit}`, `{:error, :history}`,
`{:error, :completion_mismatch}` and `{:error, :unavailable}`.

The pure `step/2` is exported only for the directory's fixed Operator binding.
Its tagged v1 and v2 plain records distinguish protocol, configuration, gate,
admission, authorization, continuation, Run/lifecycle and Resource-cursor facts.
DU wire remains `{1, {input_id, record_or_next_state}}`; no PID, reference,
function or compiled schema is durable.

## Recorded cycle and obligations

DU appends input before pure evaluation. Charge every actual pattern output
before request validation; `:none` charges nothing. Persist a <=1024-byte receipt
per output, including invalid/over-cap disposition and driving ID/digest/callable.
Root and nested callables share one sealed count. Invalid output cannot open
actions. The first excess closes generation in the same result, calls lifecycle
on the recorded input's checked content-free wake view and creates no request,
gate, join, action outcome or new pattern input for that excess. Exactly cap
still owes its entire ordinary cycle; without another output, exhaustion waits
for an explicit host wake. Continue/Attempt/restart cannot replenish the count.

A charge stop retains prior within-cap trackers, joins, identities, denial work
and actual already-started outcomes under both pause and finish. Their first
compatible settlement does not reopen generation or change the immutable Run
outcome. Ordinary stale Attempt, actual deadline, cancellation, explicit late,
restart loss and prior settlement rules still apply. A new room period needs
explicit host start of a distinct Run after terminal state and all obligations
settle. The per-Unit 256 lifetime-action limit is not reset by that period.

Within-cap requests run payload schema, Run-wide identity, gate, Budget,
Authorization, Approval in that order. Occurrence is `{request, index}` (0..63)
and keeps its originating execution Attempt. IDs from schema-refused actions
remain used. Reusing an ID settles only the new occurrence's refusal. Authentic
per-request PatternStep trackers classify before Aggregation's bounded joins.
Only first applied compatible settlement contributes; losses use `mark_lost`.
Monetary Budget state/generations persist; known zero releases, positive actual
settles once, unknown is not zero. Estimates are not provider-enforced charges.
A settled action has a final unknown cost when the Budget of its callable
still holds its entry (open, or expired at its deadline) with no settle or
release, the action has no actual, and no later record can give it one. These
are a model call, tool call, person ask, local work or finish settled with no
actual (no later outcome settles a settled action), and a nested callable
settled with no actual whose child is closed, has every action settled and has
a final unknown cost. A Resource action (its cursor can still settle the cost)
and a nested callable whose child can still give a known total are not final:
the engine waits for them as before. A local work closed by a cancel or an
Attempt change keeps its Budget entry and is final unknown. Child finish does
not settle the parent's share while a child cost can still come. When the child
is closed, every child action is settled and each cost is known or final
unknown: if all are known, `actual` is the committed child Budget amount, as
before (and a parent settled earlier with no actual gets it later); if one or
more is final unknown, the parent gets its outcome by the same finish rules and
reasons with no actual, nothing of its share is released or committed, and no
later actual follows for it. The Budget then keeps the share reserved in the
parent Budget until the deadline of the parent action; from that deadline on
the Budget no longer counts it in `reserved` (each Budget step first sweeps
open entries whose expiry has passed to expired), and nothing is ever committed
for it. The same holds for each entry of the child Budget. Unknown is not zero
at every level: nothing releases it as zero. A parent that can no longer take
an outcome is not handed one: a parent of a terminal Run is handed an outcome
only when the request-cap stop retains it and its deadline has not passed (the
engine clock is read, as the fold reads the time of the record); after its deadline
it is not selected, and the first protocol input of the current Attempt at or after
that deadline closes it (the end of the Run, below). A parent of an older Attempt is
settled at the change of Attempt (below), not handed an outcome. No record is
written for it, and `drain` goes on. A round of `drain` that changes no durable
state ends the drain. This also covers a child whose
costs are all known; before, the engine could repeat that hand-over without
end. Only a nested callable's first admitted `finish` is kept in
its closing continuation record and given to the parent when the child settles:
a finish whose `{schema_id, schema_version}` equals the `result` of the parent's
`nested_callable` binding completes the parent action with that schema and the
exact payload; any other schema fails it with the refusal schema and reason
`nested_result_invalid`, without the child payload; a child that settles with no
admitted finish keeps `completed` with reason `nested_completed`. The kept
finish is durable and replays after
restart. The payload is recipe content within the existing payload bounds: the
engine neither validates nor interprets it, and `status/1` does not expose it.
The kept finish leaves the durable control state once the parent action settles.
A nested callable's first finish is admitted only when control, with that finish
placed in it, still satisfies the bound (the control bytes, the receipt and active
reserves, at most 2,097,152): the bytes of the finish are held in the reserve from
its admission until the continuation keeps it, so no other admission between the
two can take that room. With no room, the finish is refused with the reason
`record_size`: the child pattern gets an ordinary refusal, the parent action is not
completed by it, and the child callable stays open. A root finish and every other
action kind are admitted as before.

A root `finish` is dispatched after its schema, gate, Budget, authority and
Approval checks, and ends the Run by its payload's `action_id`. One that names an
action completes the Run only when that action is settled `completed` in the
same Attempt (the action's outcome is the Run's result); otherwise it is refused
`completion_evidence` with actual 0, and the Run stays open. One that names no
action (`"action_id": null`, no `action_id` key, or a payload that is not an
object) ends the Run `failed`: its `:finish` record has no source, and its fold
settles the finish slot `completed` with the finish's own schema, version and
payload (the failure record), its Budget entry at actual 0, at the time of the
record. The failure belongs to the Attempt of that finish. The engine then appends
the completion evidence row as for a completed Run (kind `completion`, exactly
`run_id`, the finish's `attempt_id`, `operation_id` and the finish's `action_id`)
and completes the Run owner for that Attempt with `:failed`, reason `"pattern"` and
that row's reference. The reason describes; `result/3` proves the failure from the
Unit history. A crash between the evidence row and the owner command leaves the row
unreferenced: the restart replays to the same state, appends an equal row and
completes the owner once, naming the new row. The failure, once pending, is bound to
its Attempt as every pending stop is (below). A nested finish never ends a Run
(above). Records carry the decision, so a Run recorded before this rule replays as
recorded: a root finish refused there stays refused, and one admitted but not yet
dispatched when the engine stopped is dispatched by this rule at the restart.

Every pending stop belongs to the Attempt that produced it (ELZ-430), the engine's
recorded Attempt at the step that asked for it: `:completed` and `:failed` to the
Attempt of their root finish, `:cancelled`, `:out_of_time` and `:out_of_budget` to
that of their lifecycle step. The completion evidence row of `:completed` and
`:failed` (its `attempt_id`) and the owner's `complete` command carry it. This fold
records the stop's mark, the control key `stop_attempt` with the value
`{attempt_id, stop}`, in the step that sets the stop, and removes it in the step that
clears it, so a state with no stop pending holds none. The fold before ELZ-430 never
wrote the key and kept it unchanged where it replaced a stop or kept one at a change
of Attempt; a mark counts only when its value is exactly the recorded Attempt and the
pending stop. The mark proves only a different final stop or Attempt: a stop that the
earlier fold replaced with the same stop in the same Attempt still matches it, and the
rollback Need (below), not the mark, excludes that case. Admission keeps room for a
stop: while no stop is pending before the step, every check that admits growth (a
configuration, fresh or at a rollover; a request; an action's admission with its
Budget reservation; an invocation entry; a retained or held input; a nested start or
finish; an event activation; an outside event while paused; a Resource cursor
transition; an input that settles its slot at an actual) admits it only when 695 bytes
of the control bound stay free, also when the admitted growth itself asks for a stop (a
nested start whose child's first request passes the request cap: that stop's mark then
takes its bytes from the room), counting the growth that admitted work adds later with
no check of its own: the wait that the continuation of an admitted model call, tool
call or ask lists in control (its action ID, its Attempt ID and 57 bytes for an ask, 56
for a model call, 55 for a tool call: 457 bytes for an ask with two 200-byte IDs),
counted from its admission until it is listed (while another wait is listed under the
action ID, only what the action's wait adds in its place); and the charge that each
nested child's committed amount gives its parent action once the child's cost is known
(by an internal outcome while the parent is open, or by a `:nested_actual` record once
the parent settled with no actual, as at a change of Attempt): that amount stored in
the parent's Budget twice and in its slot, counted for every child whose parent holds
no actual yet, at its committed amount so far, a child whose cost ends unknown
included. Each such charge is counted at an upper bound of its growth (twice the
amount's bytes and 32 in control; the amount's bytes and 16 in the parent slot and, for
an open parent, 17 for its outcome); and, for an open parent whose child has a finish
that it keeps or can still keep (each admitted finish of its own that waits for its
authorization or Approval or is ready), the largest record that the parent keeps as its
pending input while paused, with the largest such finish, and the growth that the
settlement of that outcome gives its request's tracker and join (projected, with 32
bytes for the rest of the step), since a slot that keeps its pending input stays active
and keeps its 4,096-byte reserve. A child with no such finish cannot give its parent an
outcome while the parent is open and the Run paused with the generation open (its cost
is known only once it is closed), so that retained record is not counted for it until a
finish of its own is admitted; when the parent settles by its outcome, the 4,096-byte
reserve that the settlement frees covers the growth of its tracker and join, as for any
settling slot. Each charge counts no release (no reservation, slot reserve or kept
finish freed), and an ancestor's
charge counts every charge below it; the state that the step writes fits too, and so
does each slot and the slots map with these charges. A cancel records nothing for a
listed wait. A fresh or rollover configuration
whose state leaves less (with a long Budget ID, for one) fails `start_link/1` with
`{:error, :record_size}` and writes nothing; a Unit that an earlier revision configured
starts as recorded. A Resource cursor transition is sized whole: the cursor record with
the Budget settlement and the slot actual that its entry commits, so a same-width
advance is admitted only when its Budget settlement, slot actual and the parent charges
after them also fit; a cursor-only advance (no Budget command) that grows neither
control nor the slots is always committed, and one whose projected step
fails is never committed (the check fails closed). Every record that settles an open slot
at a positive actual, or whose step leaves the Run paused, is checked with that step
before it is written (the retained-input rule, see "Input and controls"). The charge
that a nested child gives its parent is counted with the sweep that the step of the
parent's Budget makes first: each other held entry of that Budget whose expiry has
passed turns into its expired form, one byte longer for an expiry up to 255 (60 such
entries grow 60 bytes), counted once for each Budget that a charge lands in. The 695
bytes cover what can grow with no such check from an
admitted state to the end of the step that sets a stop, each at its largest: the growth
of that step together with its mark (468 bytes, a cancel's at the Run deadline in a
200-byte Attempt, the longest that the engine and the Run owner take, from the
shortest classification: its record of the Attempt, 200 bytes, its stop
`:out_of_time`, 8, and its classification, 26, then the mark of `:out_of_time`, 234; a
cancel before the deadline takes 230 and 232, a wake or an outcome that asks for
`:out_of_budget` at most 38 and 236), a change to a longer Attempt ID at a Run view
(199 bytes), the encodings of the recorded Run revision, the pause deadline and the
Run deadline (9 bytes each, from 2 to 11) and the lifecycle phase (1 byte). Of those
last 227 bytes a state keeps only what it can still take: each is measured from where
it stands (a Run revision whose encoding grew from 255 to 256 has 3 bytes fewer to
grow, and the 3 that it took are not kept again). The room for the step that sets a
stop is its 468 bytes and that part, after the waits and charges that admission
counts, measured with the classification at its shortest (`:late`): every protocol step
replaces the classification with no check (a timely wake that calls no pattern while an
ask waits takes it from `{:gate, 1}` to `:remain_waiting`, 6 bytes more), and the 468
bytes are counted from `:late`. Every state that this revision writes keeps it: with no
stop pending (admission keeps at least that, and each growth that no check admits takes
from the free bytes what it takes from the part kept); after a step that sets a stop,
whose marked state keeps that part free and whose state with the stop dropped as a
change of Attempt drops it (the stop and its mark removed) keeps the whole room; and
while a stop is pending, where growth that is admitted (an answer's actual, a Resource
cursor) keeps the room of the state with the stop and its mark dropped (an answer that
would not is refused `record_size`, its slot open). The step that sets a stop adds the
mark when the marked state passes the state bound
and leaves the stop unmarked otherwise; from a state that this revision wrote it marks
the stop and never fails the bound. A state without that room is one that an earlier
revision recorded near the bound, and only such a state leaves a stop unmarked: its
stop is taken when the unmarked step fits the bound, with no charge counted that its
step does not make (a child's charge to its parent lands in a later step), and marked
when the mark fits too; one byte past that, the step fails after its input commits and
the Unit does not reopen, the existing limit for a state at the exact byte of the
control bound. The
engine takes no time or Run revision above 2^63 - 1 (the largest sequence of a
journal) and refuses one where it enters, with no write and before any write that
reconciles the owner's Run view: a `run_deadline` start option and a Run view at the
start fail `start_link/1`; the clock sample, the `pause_deadline` or the `run_deadline`
of a control, or the `pause_deadline` of its context, gives
`{:error, :invalid_control}`, a cancel control included, as an invalid sample does; a
`pause_deadline` in an input's context gives `{:error, :pause_deadline_required}`, as
one that is not in the future does; a clock sample at an input gives
`{:error, :invalid_input}`, as an
invalid sample does, also at a fresh version 2 outside event (a paired retry stays
`{:ok, :unchanged}`); and a later Run view, and an action binding whose facts give a
deadline above it (its `deadline_ms` or that of its effect intent), halt the engine
`:integrity_failure` before the commit. The clock and the context callback give the
engine's own records times within that bound (Needs). Under `budget_rule: :pause` an
input needs a pause deadline after its clock sample, so a wake reaches a Run deadline
of at most 2^63 - 2; a Run deadline of 2^63 - 1 ends only by another stop, such as a
cancel (a limit).
The first
pending stop wins: a lifecycle stop asked for in a later step (the Run deadline, a
cancel, a Budget or request-cap stop) does not replace it, also when a restart past
the Run deadline records the loss of local work that was running, as the input gate
already refuses new work while one is pending. A change of Attempt that the engine
takes before the owner records the stop drops it in the fold of that Run view: the
host began an Attempt on the owner while the engine was down, or after the engine
read the owner's revision for its command, which the owner then answers `stale` and
the engine follows with the new Run view (at its restart, when it stopped first).
The pending stop goes, and with it the completion and the closed generation of a
finish (a request-cap stop keeps its own) and the record of a cancel of the Attempt
that is left; an evidence row stays unreferenced, and the owner records no stop for
the older Attempt. The new Attempt is not ended by the older stop: its inputs reach
the root again after a completion, a failure, a cancel or the expiry of an older pause
deadline, and the Run-wide deadline, Budget and request cap stay as they were, so a
wake of the new Attempt past the Run deadline, with the Budget spent or at the
request cap asks for that stop again, now for the new Attempt.

A lifecycle stop asked for while a stop is pending loses and leaves no trace: a wake
at the request cap closes no generation and stops no charge (the count stays as it
is), and a cancel records no cancel and closes no local work. The pending stop alone
decides the owner's reason and what the end of the Run closes: a completion ends with
reason `"engine"` and its end closes every open slot, since only a request-cap stop
that is itself the stop retains slots.

Local work that a committed record closes is cancelled (ELZ-496). After each record
that the engine commits, on every path (an input, a control, a delivered outcome, an
outside event, a Run view that `sync_run/1` commits, the records of a start or a
replacement recovery), the engine cancels the AsyncWork task that it holds for every
`local_work` slot that was `:running` before the record and is not after it, unless
the record is that slot's own task outcome: a `cancel` control, a change of Attempt,
the end of the Run and the expiry pass alike. The cancel follows the commit of the
closing record at once, before the engine dispatches anything after it, so a new
Attempt's first local work finds the AsyncWork capacity free; it is never sent before
that record has committed. A refusal before the step (a failed lookup of the input's
ID) commits and cancels nothing, and a failed or indeterminate Unit step halts the
engine and sends no cancel. The closing record (`failed`/`local_closed`, or `expired`)
is the slot's only record; the cancel adds none. AsyncWork kills the task and offers
its one terminal outcome, `{:lost, :killed}` or a `{:completed, _}` that crossed the
cancel; that late offer is committed as a protocol input classified late, which does not
settle its own slot again: it changes neither that slot, nor its Budget, nor what the
pattern is given. Like every input it carries the time at which it was offered and the
Attempt of its slot. When that Attempt is still the Run's Attempt (a slot closed by its
expiry pass or by the end of the Run), its expiry pass settles any other wait whose
deadline that time has reached, exactly as any input at that time would. When a change of
Attempt closed the slot, the offer is an input of a stale Attempt: it is classified late
before any expiry pass and expires nothing, and the next input of the current Attempt at
that time does. A side effect that the
task had already started is neither undone nor reported: local work is trusted, bounded
computation with no external effect (AsyncWork's Need), and work with an external
effect belongs in `tool_call` with EffectIntent. The pattern of a closed Attempt or an
ended Run gets no further turn, so nothing retries in it, and the engine adds no retry.
A cancel that loses to a pending stop (one that the control's own `current/1` took
first, from a Resource outcome for one) closes and cancels nothing, and the local work
that a request-cap stop retains is not closed: its task runs on and its own outcome
settles it. A caller's context never cancels by itself: an input whose context holds
`cancel_work: true` cancels exactly what the same input without it cancels. When the
engine stops between a commit and its cancel, or AsyncWork is unavailable (its cancel
call exits: the engine neither halts nor fails, since the closing record has committed),
the task runs to its own deadline, and a late outcome of it is classified late; a cancel
call that exits on its call limit can still take effect when AsyncWork answers later. Tasks of an earlier
engine process are the host's duty: an engine that starts on an existing journal holds
none and cannot cancel one (AsyncWork has no listing, and its Contract makes the host
tear down a predecessor's task subtree before it reuses a controller);
`assembly/run-host` does so through the Run's group leader, so no such task can hold
its single AsyncWork slot. Observed, in v1 and v2: `cancel_closed_local_work` (attempt
change, also at a replacement Unit; Run end, the task alive while the terminal Run
view's append is held; expiry; context; a cancel call that exits; late offers in both
orders, and a late offer's time in the current and in a closed Attempt) and
`cancel_after_commit`.

At a start, and when the engine takes a replacement Unit, the engine decides a
pending stop before it writes anything of its own: before it takes the owner's Run
view, records the loss of running local work, writes an evidence row or sends an
owner command. That covers the engine's own writes only: the Unit has already
finished an input committed before (its `finish_pending/1`, as at every open), and
under this fold that completion changes a pending stop only at a Run view (a change
of Attempt or the end of the Run), which the start then takes. The engine first
reads the owner's committed Run view: when the Run is terminal there, or the owner
has begun an Attempt after the engine's recorded one (the owner lists the recorded
Attempt and names another as current; it begins an Attempt ID once only), no
delivery decision is left, and the engine takes that Run view, whose fold ends the
Run or drops the stop, with no owner command for it. No other change of the owner's
revision (a lease renewal, another Run's command, a fact of this Run such as an
attached child) skips the decision. Otherwise a stop whose mark is the recorded
Attempt and the stop is delivered exactly as committed: no journal, clock, Budget or
request cap is read. A stop without such a mark (the fold before ELZ-430 set it, or
replaced or kept it at a change of Attempt; or a state recorded without the room for
the mark) is delivered as committed when the owner has only ever had the recorded
Attempt, which then produced it (also when the earlier fold set it in place of
another stop of that Attempt); otherwise its Attempt is unknown, `start_link/1` gives
`{:error, :stop_origin_unknown}`, and a replacement Unit halts the engine with that
reason, with no engine write and no owner command. The host's fix is to end the Run
or begin a new Attempt on the owner, then start the engine again: it takes that Run
view as above. A stop that the drain cannot deliver (a completion or failure whose
completion slot is missing) gives `{:error, :integrity_failure}` the same way, never
a match error. Every path that can drain (an input, a control, an outbox offer, an
input that the Unit delivers) checks the engine's Unit first, and a replacement Unit
is recovered in the order of a start: this decision, the owner's Run view, then the
loss of running local work.

Each callable has a state bound. A pattern state over the bound of its callable is
not stored (`invalid_pattern_state`; for an output over the request cap the answer
stays `over_cap`). While a callable is open, control reserves its whole state bound,
so an open callable can store any state within its bound at any later input: no
input fails for the size of a pattern state. A nested start is kept only when the
state after it satisfies the bound, with the state bound of the child, its Budget and
its authority counted. With no room, the parent action is refused with `record_size`,
actual 0, nothing dispatched; no child and no Budget exist; the evaluation of the
child is dropped and charges nothing; the reservation of the parent is released; the
engine goes on. The state of a callable leaves control when the callable closes: when
its finish is kept, when the slot of its nested parent settles (the child callable
and every callable below it close in the same fold step), at a change of Attempt,
and when a terminal Run closes it. Its room comes back then. The Budget, the join
and the receipts of a closed child stay.

An input that settles no slot (a `wake`, a Resource event, and each other kind that
is neither an action outcome nor a person answer) is given to the root pattern only
when control, with the invocation entry of that input placed in it, still satisfies
the bound. With no room, what the expiry of waits, the protocol step and the close
of a terminal Run did stays, while no invocation entry, no pattern call, no charge,
no receipt and no request is kept. Its classification in `status/1` is `record_size`,
`input/4` answers as for every committed input, and the engine goes on. An input
that settles a slot is given to its pattern as before. An invocation entry stays in
control until a new Run is configured on the unit, so room comes back only when
other state leaves control. `cancel` needs no entry. Such an input (`wake`,
`start`, `message`, granted `resource_event`) is given to the root only when no
slot is active: a slot is active while it is not settled or while it holds a
pending input (a settling input kept while paused, or a held expiry report). A
`wake`, `start` or `message` also needs the lifecycle to permit new work, which a
`:waiting` Run does not (`RemainWaiting`); the paragraph below says when a Run is
`:active` again. With `messages: :while_active` there is one exception, for a
`message` only. It is
given to the root pattern when the lifecycle permits new work or decides
`RemainWaiting`, also while a slot is active (unsettled, or holding a pending
input). Everything else above still holds: generation open, no stop pending, the
Run not paused, the root callable open and room for the invocation entry. It is
given to the root only, never to a nested callable, whichever callable owns the
active slots, as one ordinary pattern call with the input exactly as committed. It
settles no slot: no slot, join, tracker, Budget entry or lifecycle wait changes, and
the phase stays what the decision left (a `:waiting` Run stays `:waiting`). `:none`
charges nothing; `{:some, request}` charges one count of the sealed request cap with
a receipt whose `input_id` is the message's ID and runs the ordinary admission,
including the 64-active bound over the slots still open and the first-excess rule.
The root is given the message in the fold step of the message's own record, after
its own expiry pass; an outcome, answer or event that commits later is given in its
own later step, and nothing is held or reordered for the message. With the option
the root is still not given a `message` when the Run is paused (`RemainPaused`; the
message is not kept for `continue`, and the same ID again after `continue` is
`{:ok, :duplicate}`, so the host sends it again under a new input ID), paused at or
after its pause deadline, terminal, or the message is at or after the Run deadline;
when the root Budget's committed amount is at its cap (`EnterPause` or
`RequestBudget`); when the record is late or a duplicate; when generation is
closed, a stop is pending or the root callable is closed; and when control has no
room for its invocation entry (`record_size`). A `wake`, `start` or granted
`resource_event` while a slot is active is not given to the root, with or without
the option. `status/1` classifies the message by the lifecycle decision, as
without the option, so neither `status/1` nor `transcript/3` says on its own
whether the root was given it.

Paused accepted results retain their pattern input until
continue, without dispatch while paused; monetary exhaustion still takes
lifecycle precedence below the request-count cap. After `continue`, the drain gives
each retained input by a `:resume_input` record. When that leaves no slot active and
no wait listed, the fold makes a `:waiting` Run `:active` again before the pattern
call, as a settlement outside a pause does, so the next permitted `wake` reaches the
root; while another slot is active the Run stays `:waiting`. This holds for every
Run, with or without `expiry_reports`.

Expiry reports (`expiry_reports: :owner`). Without the option, the expiry pass of
an input settles each slot past its deadline `expired` and tells no pattern. With
it, after the whole pass and before the input's own rule, each slot that the pass
settled (not one that it left open as `late`) and whose callable is still open
holds a report as its `pending_input`, in ascending occurrence `{request, index}`
order, each with the next `order`, when the state with it placed still satisfies
every bound; otherwise the slot settles as without the option. A slot whose
callable the same pass closed (its `nested_callable` parent expired too) gets none.
The report is the expiry input itself: an `action_outcome` with outcome
`"expired"`, the refusal schema `elzoo.run-engine.refusal` version 1, the payload
`reason` `"expired"`, `gate_id`, `gate_version`, `request` and `index`, and
`at_ms` the time of the expiring input. It is kept under the ID of the
`:resume_input` record that gives it, `"resume:"` and the hex SHA-256 of the ETF of
`{run_id, occurrence}`, with correlation `%{occurrence: key, loss: :timed_out}` and
the `pause_deadline` of the expiring input's context. Under `budget_rule: :pause` a
report is held only when that deadline is after the input's time: an input whose
`pause_deadline` is not after its time, such as an engine-made record whose sample
from the callback has passed, settles its expired slots as without the option. The settlement itself is as
without the option: its outcome, join entry, tracker acceptance, Budget step (no
actual, entry held until the Budget expires it; a `wait_event` actual 0 with its
reservation released) and the close of an expired parent's child.

A held report counts as active (one of 64 places and 4,096 reserved control
bytes), so an input that settles no slot and whose own pass holds a report is not
given to the root: the root learns of its own expired slots from their reports.
With `messages: :while_active`, a `message` is the exception: it is given to the
root before those reports. Its own pattern call is in its own fold step, and the
drain gives the reports that its pass holds after that call, in their `order`,
before `input/4` replies, unless that step drops them (the root's request for the
message is the first excess, or the view is terminal), with no record, call or
charge. So the root can be given a message before the report of a slot that the
same message's pass expired.
The drain gives the held reports, lowest `order` first, after a pending stop and
before a finished child or any slot progress, only while the Run is neither paused
nor terminal, generation is open, no stop is pending and the owning callable is
open; `input/4` and `control/4` reply after it. Each give is one ordinary call of
that callable's pattern only, never of a parent or the root in its place: `:none`
charges nothing, `{:some, request}` charges one count of the sealed request cap
with a receipt whose `input_id` is the report ID, and its request runs the ordinary
admission. A report's output is folded before the next report, and the slots that
it opens progress after every report held at that point. At a first excess the
existing rule applies (receipt `over_cap`, generation closed, the unsettled parent
refused `out_of_budget`; under `budget_rule: :pause` the Run enters the pause with
the report's `pause_deadline`, under `:finish` it stops) and every report still held
is dropped. A held report is dropped with no record, call, charge, receipt or request
at the end of the first step after which generation is closed, the view is terminal,
its Attempt is not current or its callable is closed: a request-cap stop (including
a `wake` at the cap), a cancel, the Run deadline, a `:finish` Budget exhaustion, a
change of Attempt and the close of the owner. An expiry pass while paused holds its
reports; after `continue` they are given in `order` with the inputs retained while
paused (in one paused step, reports first, then the retained input). Only the pass of
the current Attempt holds reports. The fold of a `:resume_input` record that gives a
report switches the lifecycle as one that gives a retained paused input (above): a
`:waiting` Run with no slot active and no wait listed is `:active` again before the
pattern call, so after the last report the next permitted `wake` reaches the root.

Reports replay: the hold is part of the fold of the expiring input and the give is a
`:resume_input` record; the fold reads no clock, process or start option. If the
engine dies after the expiring input committed and before its reports were given,
the startup drain gives them before any new input, in the same order, under the same
IDs and with the same pattern inputs. A record that another owner writes at startup
(a local-work loss, a Resource cursor, an intent change) comes first. After the
reports are given, a host input with a report ID is `{:error, :input_id_conflict}`;
a host input with the ID `"expire:" <> occurrence` is ordinary. The readers that
rerun pure engine code, `transcript/3` and `event_waits/3`, project a `:resume_input`
with the same phase switch, so they reach the state of the fold.

Run views. The engine keeps the revision of the Run owner's stream that it took last
as `control.run_revision`. Each time it reads the owner's `status/2` to bring its
view up to date (at startup and recovery, before an input or a control, after a
control or a completion that it sends to the owner, and before a dispatch), it
learns the owner's held (fenced) revision from `revision` and, from
`renewed_since`, the revision of the owner's latest committed record that is not a
lease renewal (ELZ-429). An equal `revision` is no change. When its recorded
revision is at or above `renewed_since` and below `revision`, everything after it
is a renewal of the owner's lease (`RunApprovalRelease.renew/2`), which changes no
Run fact: the engine commits no record, keeps its recorded revision, settles nothing
and does not close a slot for it. Its next owner command reads `revision` afresh,
so the renewals do not make it conflict (and a live owner also accepts a revision
separated from its current one by its own renewals, ELZ-422). Every other change of
`revision` is a Run transition, as before: the engine commits one `:run_view` record
with the Run ID, operation, current Attempt, `revision` and outcome read and the
engine clock as `at_ms`, and its fold takes the new facts with the closes below.
That includes a Run record that leaves those facts as they were (an Approval
request, evidence or release, an intent or effect record, a child record, a command
of another Run of a shared owner), a release, claim or seize of the lease, and any
renewals read with them; one record covers all that the read found. An owner view
without `renewed_since` is no proof: the engine then journals every change of
`revision`, as before. The owner rebuilds `renewed_since` from its whole stream
when it starts, so a replacement owner started on the token that renewals left
gives a reopened engine the same answer, and the engine's startup commits no record
for those renewals. Not every input reads the Run: the replay of a native v2
`outside_event` that is already recorded and paired answers `{:ok, :unchanged}`
without it, and a halted engine reads nothing.

At a change of Attempt the engine settles, in the same fold step and at the
time of the view record, every slot of the older Attempt that is not settled,
in the root and in each nested child, deepest callable first; every nested child
callable is closed. After the change no slot of an older Attempt is open: the
wake of the new Attempt reaches the pattern, all 64 active places are free, and
after a terminal Run a new Run configures on the unit. A slot that nothing can
have left the engine for is `refused` with reason `attempt_closed` and actual 0,
and its reservation is released. These are the phases checking, allowed,
authorizing, refusing, approval without a request key, approval with a request
key for a kind other than model/tool call, ready for every kind except the
Resource kinds, and a child finish that is running. A slot that may have been
sent is settled with outcome `unknown`, reason `attempt_closed` and no actual,
and its Budget entry stays held: unknown is not zero. Its cost is final unknown
by the rule above, except a Resource action, whose cursor still settles its
Budget. These are a model call or tool call in approval with a request key,
running or in reconcile; a Resource action ready, running or in reconcile; an
`ask_person` that waits; and a nested callable whose child was started (running,
or refusing after the over-cap deny of its child). The join records outcome
`unknown` with dispatch `unknown` (`dispatched` for a nested parent), never
`not_dispatched`. Running local work keeps its rule: `failed`, `local_closed`,
no Budget step. A nested parent settled at the change gets the committed child
amount as its actual when every child cost is known, else no actual; a child
cost that can still come (a Resource cursor) gives the parent its actual later
by `:nested_actual`. The finish that the child kept is given to no pattern and
leaves the control state. A settled slot keeps its reservation, Resource name and
intent digest, so a later cursor finds it. First settlement wins: a later outcome
of the old or the new Attempt and an expiry change nothing, and a reserved
intent is never sent again, also after a restart.

At the end of the Run the step of the terminal view, at the time of the view and
after the close of a change of Attempt in the same view, settles every open slot of
the current Attempt that the request-cap stop does not retain; in every other ending
that is every open slot. The request-cap stop retains a slot while the time of the
record is before its deadline, or while it has no deadline yet (the drain then refuses
it as before). Each later protocol input of the current Run and Attempt that is not a
duplicate settles, at its own time and after its own effect is folded, every slot that
is no longer retained. The settlement is the one of the change of Attempt, by the same
closer and the same phases, with the reason `run_closed`: refused with actual 0 and
the reservation released when nothing can have been sent; `unknown` with no actual and
the reservation held when something may have been sent; running local work `failed`
`local_closed` with no Budget step; deepest callable first; every nested child
callable is closed. A parent past its deadline whose child still holds a retained slot
is settled; the child slot keeps its own retention and settles by its own outcome or
at its own deadline; the parent gets the committed child amount once, when every child
cost is known (at the close, or later by `:nested_actual`). After this close in an
ending that is not a request-cap stop no slot is open, the drain writes no refusal and
asks no gate, and a new Run configures on the unit; in a request-cap stop the drain
works on the retained slots as before. The engine has no timer: a host that wants to
configure a new Run after a request-cap stop sends one input (a wake) at or after the
last deadline. First settlement wins as above; a Resource cursor after the close still
settles the Budget of its action.

Gate receives the checked action and trusted proposer/effect-class/tenant.
Malformed return/raise/throw/catchable exit denies with `gate_failure`, never
diagnostic text. One committed bounded verdict batch precedes any admission.
First installed verdict survives DU dedup eviction and restart. Denials produce
their own declared five-field refusal and no reservation/approval/intent.
Request outbox acknowledgement waits for committed refusals or durable allowed
continuations; ack is not business completion. Logical IDs use deterministic
ETF SHA-256: gate digests `{1, {host_identity, run_id}, request}` with `gate:`;
refusal digests `{1, {host_identity, run_id}, request, index, :gate_refusal}`
with `out:`. Answers, payloads and newly sampled time do not change these IDs.
A lost acknowledgement reply is checked with the public confirmation API and its
original item key/nonce; every result other than a matching commit stays explicitly
unknown rather than retrying or inferring success from no pending item.

ALLOW Effects use recorded descriptor bytes and existing EffectIntent activation.
ASK Effects use Run's approval/dispatch protocol; non-Effect ASK actions use
`release_approved` followed by their existing kind dispatch, with Resources
retaining Resource-owned lifetime/FIFO dispatch. A released
reply is no cached send permit. Recovery never resends a reserved intent or
replaces its identity. Read-only owners expose reconciliation; lost raw sink
values become unknown, not a fabricated completion. The trusted Adapter/host
sink routes the full outcome through `input/4` and acknowledges only after its
applied reply; EffectIntent status is not a replayable raw outcome mailbox.

A reply of the Run to an approval request that is not `{:ok, _, key}` is followed by
one read of the status view of the Run, and the engine decides in this order. (1) The
view lists a request of this Run for the action of the slot, with the name and version
of the requirement of its decision, that is not superseded: the engine records that
key as after `ok` and goes on as after `ok`. This covers a `duplicate` after a death
between the commit of the Run and the continuation of the engine, and a reply lost
after the Run wrote the request. (2) The reply was `{:refused, :conflict}`,
`{:error, :unavailable}` or `{:indeterminate, _}` and the view lists no such request:
the engine writes nothing, the slot stays in approval with no key and its reservation
held, and the next drain asks again; the same drain does not ask again and the engine
does not halt. (3) Every other reply settles the slot `refused` with reason
`approval_refused` and actual 0, and releases its reservation. The Run derives the
request from the decision, so a second ask makes no second request.

AsyncWork wraps exact `{:durable_unit_input, stable_id, record}` messages to the
registered dispatcher. A start records ordinary local loss before queued results; a
replacement Unit records it only for local work whose task the engine does not hold, and
keeps the engine's own tasks and their queued results; late completion cannot settle
again. Resources retain their
own grants, FIFO, pause/deadline, usage and immutable cleanup. A Resource that
refuses a dispatch as not open, paused, closing or closed leaves the action
with the Resource; every other reply of the dispatch halts the engine with
`resource_dispatch_unknown`. Resource cursor advance follows destination
input/Budget commit (or stable-ID dedup). All five Run endings drive that
cleanup; unknown/read-only is not closed. The cleanup is read with its entry and
the Resource's phase is read again before it is dispatched: in `:closing` it is
dispatched once; in `:closed` it is consumed with no intent owner and no dispatch
(a confirmed close ran it, or a release closed a Resource that was never opened),
and the entry's cursor is committed as for any other entry (ELZ-494); any other
phase halts `:unknown_resource_intent`. Completed and pattern-failed Run
evidence is an actual Writer-appended canonical map correlating Run, operation,
Attempt and the completed source action or the failing finish action, never DU's
tuple or an invented sequence.

At recovery a running or reconcile `resource_open` or `resource_use` slot with
no request key keeps the decision of the first dispatch and never moves to
ready: a durable running slot proves the Resource accepted the action command,
which is never sent again. The intent owner alone decides — an intent with
attempts stays untouched and open for its cursor; an untried active intent
gets only the `{:dispatch, ...}` under its deterministic ID, with the same
harmless refusals; an inactive one moves to reconcile with `read_only`. The
slot keeps a phase the drain does not select, so the outcome comes through the
Resource cursor as for a slot that was never restarted.

## Failure, size and audit limits

Definitive pre-input rejection closes intake and calls DynamicUnits.stop;
only confirmed `:ok` establishes termination/spec removal. Result rejection
leaves unresolved input and a stopped Unit. Corrected, explicit host startup
scans/drains before external intake; no incoming result, wake or outbox silently
reopens a halted engine. Repeated rejection stops again. A state read never
halts the engine for a dead Unit: when the Unit is gone — already stopped, or
stopped between the liveness check and the read — the engine answers the last
committed durable state, the same recovery read a restarted Unit replays (or
`{:error, :unavailable}` from `status/1` and `deadlines/1` when that recovery
read fails, without crashing or halting the engine), and
the next `current/1` performs the replacement recovery; only an uncertain
write, an outbox item whose payload cannot be decoded (`:storage_unknown`) or
whose state read fails (`:ack_unknown`) during `ack/2`, or a failed
reconciliation of an internal record that the Unit refused
(below), ends in the `delivery_unknown`, `ownership_unknown` or storage halts.
Unknown append/timeout,
uncertain stop/start or ownership conflict require write confirmation and
fencing, never blind append/resampling. Transition defect/oversize needs repair,
not a skip or a storage-only retry. A live caller timeout keeps the same ID.
The 60,000 ms call limit is fixed and not a bound on the work: a call that ends
by it, or a caller that stops waiting earlier, leaves the engine working on the
input. This Piece states no other way to learn what happened to the first call
than sending the same ID again, no bound on how long the engine then continues,
and no time guarantee: the measured 4.2 to 5.0 s of an input at the bounds is one
observation on one shared worker host, not a bound.

A journal lookup scans the engine's own stream from its first record: the
lookup of the ID of an input or control before it is committed, the lookup of
the admission of a settled occurrence when an outcome recorded for it is sent
again, and the read of the winner when the Unit's completed-ID check refuses an
internal record with `:input_id_conflict` (before any append). A read that fails
(`{:error, :unavailable}`, `{:error, :malformed}`, which is also the Store's
answer to a gap reply, or `{:error, {:pruned, low_water}}`), a page whose head
has `low_water` above zero, a scan that reaches the 10,000-page cap (1,000 rows
per page) or receives a non-advancing page, or an `"input"` row whose payload
cannot be decoded as `{1, {binary_id, map_record}}` cannot show the whole
history, and the lookup gives no answer (`{:error, :unavailable}`). For the first
two lookups, `input/4` and `control/4` (pause, continue
and cancel alike, never `:invalid_control` or `:cancel_unknown`) return
`{:error, :unavailable}`: the failed call adds no new record for the submitted
ID (an earlier record of the same ID, such as a recorded outcome sent again, stays as it was), the engine
goes on with no halt, `status/1` shows `reconciliation: nil`, and the caller
sends the same call again under the same ID, never another. What `current/1`
committed before the lookup stays committed: a Run-view synchronization and,
after a Unit replacement, the records of its recovery. A failed read of the
winner is a failed reconciliation: the engine cannot establish whether the
recorded winner matches its record, and it halts with the storage halt
`:unavailable`. A complete scan that finds no winner contradicts the Unit's
completed ID and is the halt `:integrity_failure`, as is a winner that differs
from the engine's record on `:kind`, `:request` or `:occurrence`. Such a halt
can also come in the
drain after the call's own input committed: `input/4` then returns the halt
reason, so `{:error, :unavailable}` there comes with
`reconciliation: :unavailable`, and a cancel returns `{:error, :cancel_unknown}`
with its record kept. A v2 local-work outcome whose delivery meets a halt in
`current/1` is not committed, and the halt stays in `reconciliation`. When any
replacement recovery in `current/1` (for `input/4`, `control/4`, the v1 or v2
local-work delivery path, the v2 outside-event path, or the `%Outbox.Item{}`
unit check) fails without a halt, the engine keeps the returned state—the live
replacement Unit PID, every recovery record committed so far, and the unfinished
recovery stage—and records that replacement recovery is unfinished. While
recovery is unfinished, every path that would take input or drain first resumes
the unfinished recovery steps without re-running `recover_local/1` or
`recover_intents/1` against the live replacement (work started by the
replacement, such as a `local_work` task whose `:running` continuation
committed, is held by the engine, so the held-work rule of ELZ-482 also keeps it
from `local_restart`). If a `local_work` task's
result arrives while a non-halting fault persists and recovery is unfinished,
the engine keeps it and settles it by its actual outcome once recovery finishes,
before taking the next call's input, also when a further replacement Unit comes
before that recovery finishes. A non-halting error on the same-Unit branch
keeps the returned state, so a Run view committed by `sync_run/1` stays visible
in `status/1`. A halted
engine answers later `input/4` and `control/4` calls with its halt, with one
exception: a halted v2 engine still looks an outside-event input up in its
journal. A paired replay of a recorded event answers `{:ok, :unchanged}` and a
changed replay `{:error, :input_id_conflict}` (an input that fails its checks,
or whose lookup cannot read the journal, gets that error instead). Neither clears
the halt: `status/1` shows it as `reconciliation` until an explicit host restart
reopens the engine, so a caller reads `reconciliation`, not a replay reply, to
learn whether intake has reopened. An unpaired replay (the input recorded, its
result not) fences instead: once the stops of the Unit and AsyncWork are
confirmed, the engine replies with its halt and then stops, so no `status/1`
call follows; when a stop cannot be confirmed, it replies
`{:error, :stop_unknown}`, which becomes its halt.

Payload/outcome JSON <=65536 bytes and depth <=32; ingress <=262144 bytes;
DU record/output <=16777216 bytes; complete active slot <=131072 bytes;
64 active/256 lifetime actions; control <=2097152 bytes (including 4096 bytes
reserved per active action and cap+1 receipt reservations); complete compact
request map <=4456448 bytes; slot map <=8 MiB; callable state within its state bound (<=65536 bytes), reserved in control while the callable is open;
an input that settles no slot needs room in control for its invocation entry (its ID
and 42 bytes: 43 bytes for a 1-byte ID and 202 bytes for a 160-byte ID), else it is
classified `record_size` and not given to a pattern. With `expiry_reports: :owner`
a held report adds at most 2,909 ETF bytes (2,923 bytes of slot growth) to its slot
when `at_ms` and `pause_deadline` are below 2^53 (a larger time adds its extra
digits and bytes; the engine bounds neither): a 200-byte Run ID, a 200-byte action ID
and a 128-byte gate ID of control characters, which the JSON text of the report
escapes as `\u00XX`, six bytes each, a 200-byte Attempt ID, the bound of
`workflow/run-approval-release`'s `id?/1`, occurrence `{257, 63}`, gate version
2,147,483,647 and `order` 256 (each slot holds at most one pending input, and a Run
has at most 256 slots, so `order` is at most 256; it takes 3 bytes more than an
`order` up to 255); with ASCII letters it is 1,269 bytes. It is
held only when the slot bound and the 8,388,608-byte slot map still hold. Its
invocation entry, 113 bytes (the 71-byte report ID and 42), is placed at the give
inside the 4,096-byte reserve that leaves with the held report, and it stays until a
new Run is configured, so a Run with the option keeps up to 256 × 113 = 28,928 bytes
more control than the same Run without it.
Whole encoded candidates remain authoritative, including JSON-to-ETF expansion
and framing. Oversized outcomes become bounded failure/loss, never truncation,
payload logging or resend. Future settlement capacity cannot fund new requests.
Checkpoints cap complete model/IDs/witnesses/framing at 33554432 bytes; a refusal
is nonfatal and full retained-log recovery remains possible. FIFO dedup does
not bound journal/witness memory or promise perpetual checkpoints.

`examples/document_publication.exs` supplies the checked non-agent flow with
typed nested validation, person material, genuine publication consent and real
completion evidence. Its `audit/2` uses only `DurableLog.read/4`, canonical row
validation and paired committed DU results. It counts first installed verdicts,
first applied occurrence settlements and committed charge dispositions, ignores
marked staged tail/unresolved input and returns explicit errors for pruned,
damaged or incompatible history. Gate/refusal JSON schemas describe the JSON
view of the version-1 plain data; runtime additionally enforces UTF-8 byte bounds.

## Grounding and limits

Limit (ELZ-482): AsyncWork offers each outcome once. A task that the engine holds whose
offer is lost (a `wrap` failure, an absent owner, or a delivery that raises and is
dropped) leaves its slot `:running` until the slot's deadline, at a replacement Unit as
without one: the engine still holds that task, so no `local_restart` loss is recorded
for it.

The PostgreSQL-backed `native outbox acknowledgement reconciliation` tests exercise
a real acknowledgement before its reply is hidden, confirmation with the original
key and nonce, a rolled-back acknowledgement, an unavailable confirmation read,
a different winning nonce, malformed confirmation evidence after a committed ack,
and repeated offers while halted. Their completed-cut
restart stops the engine, Unit and Run owner after confirming no task is active,
reopens database connections, then compares Run, Attempt, Unit, result, work, Budget
and outbox state.
This finite fixture does not establish universal process/network cancellation or
volatile-work recovery; local work keeps the `local_restart` semantics for a task that
the engine does not hold (a start), and the held-work rule at a replacement Unit.

`mix test pieces/assembly/run-engine/test` exercises the published 13 named
groups and the eight nested-result groups `nested_result_reaches_parent`,
`nested_result_wrong_schema`, `nested_without_finish`, `nested_result_bounds`,
`nested_result_survives_restart`, `first_finish_only`, `two_levels` and
`payload_not_exposed`, and the group `call_waits_past_the_default` (its test
`every_call_waits`: an input that sleeps 5,500 ms once in the gate returns
`{:ok, :applied}`, and `status/1` and `control/4` sent during it each reply after
it, more than 5,000 ms after they were sent), and the ten nested-cost groups
`nested_lost_effect_reaches_parent` (a lost Effect in a child: the parent gets
the finish with no actual and the root finishes), `unknown_is_not_zero` (both
Budgets keep their entries, committed amounts do not move, a parent with no room
refuses the next action), `known_costs_are_exact` (journal rows with no loss and
with a refused parent equal rows recorded on the unrepaired engine),
`no_second_outcome` (more inputs and a second restart write no second outcome),
`loss_two_levels_down` (a lost cost two levels down reaches both parents),
`still_waits_for_a_cost_that_can_come` (a Resource action or an open child slot
holds the parent), `local_work_closed_without_a_budget_step` (a closed running
local work is final unknown, and a late or expired parent gets no record and
`drain` goes on), `finish_rules_hold` (`nested_result_invalid` and
`nested_completed` with no actual), `expired_reservation_is_still_unknown` (an
entry swept to expired still counts as unknown at two clock values) and
`no_loop_for_a_parent_that_cannot_settle` (a parent of a terminal Run is not
handed an outcome and the call returns; the end of the Run closes it `unknown` with
actual 0 for a child of known cost 0; a parent of an older Attempt is settled at the
change), the five groups of the close of a child callable when its nested parent
settles: `expired_parent_closes_its_child` (a parent past its deadline settles
`expired` and its child callable and every callable below it close in the same
step; the child's open slot stays open and its pattern gets no more inputs),
`child_cost_still_reaches_the_parent` (the child's open slot then settles by its
own outcome and the parent gets its actual once as `nested_actual`, or none when a
cost is final unknown), `two_levels_close` (a grandchild callable closes with its
parent and the top parent in the same step, deepest first),
`over_cap_parent_closes_its_child` (a running parent refused `out_of_budget` while
its child is open closes the child callable with it) and `room_comes_back` (the
state bounds of the closed callables leave control, so a later nested start that
needed the room is admitted and a restart replays an equal state), the five groups
of the retained parent past its deadline in a Run
that the request-cap stop made terminal,
`start_returns_with_an_expired_retained_parent` (a restart after the deadline
returns inside a bounded wait; the parent is closed `unknown` with no actual and the
lost tool call is `unknown` with no actual),
`input_returns_with_an_expired_retained_parent` (the real result of the child tool
call after the deadline returns `{:ok, :applied}` inside a bounded wait; the parent is
closed `unknown` with the child amount 5 as its actual, in the same step), `nothing_more_is_written`
(after each of those two states one more input and one more restart leave the journal
records of the parent as they were, and the view equal apart from `classification`,
which names the last input; the parent stays `unknown`), `retained_parent_before_its_deadline_settles` (the same Run with the
clock before the deadline: the parent settles `completed` with the committed child
amount) and `other_work_goes_on` (two parents in one request, the first past its
deadline: the second settles `completed` with its actual and the first is closed
`unknown` with its actual 3), and the eight change-of-Attempt groups
`sent_slot_becomes_unknown` (a dispatched tool call, a slot in reconcile, a
waiting person ask and an approved slot with a request key become `unknown` with
no actual, the Budget keeps its reservation and the committed amount does not
move, no second dispatch follows after a restart, and a late result with an
actual changes nothing), `unsent_slot_is_released` (each phase in which nothing
was sent is `refused` with actual 0 and a released reservation, with no dispatch
after the change or a restart), `nested_parent_and_child_close` (every slot of
the child and the parent settle, a kept finish is given to no pattern and leaves
the control state, the parent actual is exact when every child cost is known and
absent when one is not), `new_attempt_works` (a wake of the new Attempt gets a new
request that runs to its outcome, the 64 places are free, and a second change
leaves the earlier settlements as they were), `run_ends_and_unit_configures` (the
Run ends and a new Run with another run id configures on the same unit),
`resource_cost_still_arrives` (a Resource cursor after the change settles the
Budget of its action, also inside a nested child, and the parent actual follows),
`replay_is_equal` (a restart after the change gives an equal view, equal Budgets
and an equal count of journal records, and writes nothing more) and
`first_settlement_wins` (an outcome with the old Attempt, one with the new
Attempt and an expiry leave a closed slot as settled), the six groups of a settled
parent whose child asks over the request cap: `settled_parent_stays_settled` (the
parent settled `expired` stays equal term for term, no outcome record is written
for it, the Budgets do not move and the Run stops), `unit_configures_after_the_stop`
(the stop ends the Run with no open slot, and a new Run with another run id
configures on the same unit and runs one action), `running_parent_is_still_refused`
(the two existing tests `charge-stopped child propagates later actual without
changing its settled parent outcome` and `nested denial chain uses shared charge and
settles its previously admitted parent` pass unchanged: a running parent is refused
`out_of_budget`), `later_actual_reaches_the_settled_parent` (a child cost that is
still open at the stop reaches the parent once as `nested_actual`, its outcome
`expired` is kept and the root Budget commits the amount),
`replay_is_equal (settled parent over the cap)` (two restarts after the stop give an
equal view, equal slots, equal Budgets and an equal count of journal records, and
start no Effect) and `recorded_defect_is_closed_at_a_change` (a state that already
holds a refusing parent, as the unrepaired engine recorded it, is settled again by
`step/2` at a change of Attempt with its first outcome, actual and reservation, and
the Budgets stay equal), the ten groups of the end of the Run:
`waiting_parent_closes_with_the_run` (a root finish while a nested parent runs: the
parent and every slot of its child are settled, the parent has the exact child amount
when every child cost is known and no actual with its share held when one is not, the
child callable and the join are closed, and no outcome record is written for the parent
or the unknown child), `sent_slot_becomes_unknown_at_the_end` (a dispatched tool call, a
slot in reconcile and a waiting person ask become `unknown` with no actual and the
reservation held, no outcome record is written, no Effect starts after a restart, and a
late result or answer changes nothing), `unsent_slot_is_released_at_the_end` (a slot in
checking, allowed, authorizing, refusing, approval with no request key, and a ready tool
or model slot is `refused` with actual 0 and its reservation released, no outcome record
is written, the gate of the new engine is not asked for the slot in checking, and nothing
changes after a restart), `retained_slot_stays_until_its_deadline` (in a request-cap stop
a local action and a nested parent with its tool call stay `running` at a wake before
their deadlines, and their results settle them `completed`),
`retained_slot_closes_after_its_deadline` (the first input at or after the deadline closes
a running local action `failed`, a dispatched tool call `unknown` with no actual and its
reservation held, and a retained parent with its tool call `unknown`, with no outcome
record, and a late result changes nothing), `retained_slot_closes_after_its_deadline (one
step)` (the result of a retained child after the deadline of its parent gives the parent
the exact amount in the same step, with no `nested_actual` record),
`child_keeps_its_own_deadline` (a parent past its deadline closes alone, the child result
later gives it its actual once, and after one more wake and one restart the journal holds
one `nested_actual` record for it), `unit_configures_after_the_end` (after a root finish
with a running parent, and after a request-cap stop whose retained slots closed at their
deadlines, a new Run with another run id configures on the unit and runs one action),
`resource_cost_arrives_after_run_close` (a root Resource action that is open at the end
becomes `unknown`; the cursor settles its Budget and its actual, also after a restart) and
`replay_is_equal (run close)` (for a root finish with a running parent, a sent tool action
and a request-cap stop closed at its deadlines, two restarts give an equal view apart from
`classification`, equal slots, equal Budgets and an equal count of journal records, and
start no Effect), and the four groups of the
room of a child finish: `finish_without_room_is_refused` (28 parents are open
together, each with a child that holds an open tool cost and finishes with a payload of
65,536 JSON bytes: 25 of the finishes are kept and the other 3 are refused with
`record_size`, each child gets the refusal, its parent stays open and its callable
stays open, the engine answers the next input, the bound is recomputed from the unit
state and holds after each input, and an input at the deadline of the parents settles
each open parent as `expired`), `room_comes_back` (after one parent settles, a finish
of the size that was refused is admitted and kept whole), `smaller_finish_fits`
(after the refusal a small finish of the same child is admitted and reaches the parent
once the child cost is known) and `replay_is_equal (finish without room)` (a restart
gives an equal view and an equal count of journal records, and the refused finish is
not asked again), the nine groups of the state bound:
`nested_start_without_room_is_refused` (32 nested starts of the default bound in one
request of the root, children that wait, request cap 100: 27 are kept with their exact
state and the bound 65,536, the 5 after them are refused `record_size` with actual 0
and `not_dispatched`, the root gets each refusal, no callable or Budget exists for
them, the root Budget holds 10 for each kept parent and commits nothing, and the bound
holds before and after the next input), `declared_bound_decides` (with no `state_bytes`
and with 65,536 declared the same 27 starts are kept and the first refusal is at the
same place; with 1,024 declared all 32 are kept; beside refused children of 65,536 a
child with 1,024 is kept and runs its action), `root_state_can_grow` (with less than
131,072 bytes of room the root stores a state of exactly 65,536 bytes and the step
passes), `state_over_its_bound_is_not_stored` (a child with `state_bytes` 1,024 that
returns 1,025 bytes keeps its old state and the step is classified
`invalid_pattern_state`; a state of exactly 1,024 bytes is stored), `bound_is_validated`
(`state_bytes` 0, 65,537, a string, and an initial state one byte over its bound are
each refused `nested_input` with no child, no Budget and no `:nested` record; an
initial state of exactly the bound is kept), `refusal_leaves_no_trace_of_the_child`
(the states just before and just after the `:nested` record of a refused start have
equal counts, receipts, invocations, callables, requests and other slots, the parent
Budget changes only by the release of its 10, and no later input reaches the dropped
child), `state_grows_after_start` (31 children of the default bound that each ask a
tool call: 26 are kept, 24 hold their call and grow to exactly 65,536 bytes on its
outcome, in ascending and in descending order, and one, whose call's admission has no
room for the call's Budget reservation and the wait that it lists (ELZ-430), grows on
its refusal; the bound holds after every input, no step fails and the unit answers the
next input), `room_comes_back_at_close` (a child
that grew to its bound finishes: its node is closed with no state, its room comes
back, and a nested start of the bound that was refused, asked by another open child,
is kept; after a change of Attempt and after the end of the Run no node but the root
holds a state) and `replay_is_equal (state bound)` (after the refusals a change of
Attempt and two restarts give an equal view, slots, Budgets and count of journal
records; after the growth the unit started alone on its journal gives an equal state
and record count; after the room came back a second restart changes nothing; the
refused starts are not asked again), and the four groups of the control path:
`approved_root_finish_ends_the_run` (an approved root `finish` with a completed source:
the consent control replies `{:ok, :applied}`, and with no further input the view is
`:terminal` with outcome `:completed` and no pending stop, and the Run has the outcome
`completed`), `approved_child_finish_reaches_its_parent` (an approved `finish` of a
nested child: after the reply the parent slot is settled `completed` with the payload
of the finish and its actual), `begin_attempt_leaves_nothing_to_drain` (the three
tests of `replay_is_equal` pass unchanged with the drain in place: a restart after the
change of Attempt gives an equal view, slots, Budgets and count of journal records) and
`control_id_of_a_protocol_input_is_a_conflict` (a pause and then a continue control
with the ID of an applied input each give `{:error, :input_id_conflict}`; the engine
is the same process, the count of journal records and the phase do not move and the
next input is applied; a pause control sent twice with equal bytes gives
`{:ok, :applied}` twice), and the five groups of the replies to an approval request:
`request_survives_a_death` (the engine dies after the Run wrote the request and before
its continuation: after the restart the slot is in approval with the key that the Run
lists, no outcome record exists, the Run holds one request, and consent dispatches the
action once and its result settles it `completed`), `lost_reply_is_recovered` (the Run
wrote the request and the reply was replaced by `{:error, :unavailable}`: the slot
holds the key in the same input), `uncertain_reply_is_no_refusal` (a reply
`{:refused, :conflict}` or `{:error, :unavailable}` that the Run never received: the
input is applied, the slot is in approval with no key, no outcome record exists and
the reservation is held; the next input asks again and the slot holds the key),
`definite_refusal_still_refuses` (a reply `{:refused, :intent_mismatch}` settles the
slot `refused` with reason `approval_refused`, actual 0, and releases its reservation)
and `replay_is_equal (approval request)` (after a death the first restart adds only
the Run view record and the result row that a restart of an uninterrupted Run adds,
with an equal view, and the next restart adds nothing; a restart after the second ask
gives an equal view and an equal count of journal records; the Run still holds one
request), and the eight groups of the room for invocation entries:
`wake_without_room_is_not_given` (a `wake` with a 160-byte ID at 64 bytes of
headroom, less than its 202-byte entry: `step/2` returns `:none` with classification
`record_size`, keeps `control.invocations`, callables, request count, receipts,
trackers, slots and requests equal, and the bound holds), `the_switch_is_one_place`
(sweeping headroom from 64 to 266 bytes one byte at a time: below S = 207 every step
is refused as above, from S on the pattern is called, the entry is added, and the
bound holds), `each_kind_without_a_slot` (the same refusal at 64 bytes and single
switch S for a granted `resource_event` from a Run that opened a Resource, S = 201,
and for `start` and `message`, S = 207), `settling_input_is_given_as_today` (an
active slot at 64 bytes of headroom takes its `action_outcome`, settles, calls the
pattern, keeps the entry, and the 4,096-byte slot reserve covers it),
`request_after_the_check` (at S a `wake` whose pattern answers with a request
classifies `record_size` in `admit_request/5`, and with room admits it, with the
bound holding in both), `engine_goes_on` (after a refusal, a second `wake` refuses
identically in the fields that group 1 lists, a `cancel` updates the lifecycle, and
the first `wake` with padding removed reaches the pattern rather than classifying
`duplicate`), `decision_is_pure` (for groups 1, 2 and 4 two calls of `step/2` on
equal state and record return equal results) and `unit_stays_alive` (a durable unit
started on its journal at 64 bytes of headroom applies a 160-byte `wake` with
`{:ok, :applied}`, classification `record_size`, no pattern call, stays alive and
restarts with an equal state); every earlier test of the Piece passes unchanged, except the tests whose
assertion that a parent of a terminal Run stays `running` is now that it is closed `unknown`
(`no_loop_for_a_parent_that_cannot_settle`, one test; `start_returns_with_an_expired_retained_parent`;
`input_returns_with_an_expired_retained_parent`; `nothing_more_is_written`, both tests; and
`other_work_goes_on`), the test helper `resource_cursor`, which takes the Attempt as an
optional argument, the six tests of the room of a child finish, whose children declare
`state_bytes` 1,024 in the binding override of their Run (one line; every assertion
unchanged), and the test helper `control_headroom/1`, which counts the new reserve. The tests run
with disposable PostgreSQL, existing ready owners,
ordinary OTP barriers and counting fake providers. Actual temporary engine
mutations bypassing the committed gate boundary and first settlement, giving a
finished child the old `nested_completed` outcome and skipping the result
schema comparison are negative controls, never shipped; so are the old
selector that skips a closed child with a lost cost (`nested_lost_effect_reaches_parent`
fails by the stall), an unknown cost handed to the parent as actual 0
(`unknown_is_not_zero` fails), a count of open entries only
(`expired_reservation_is_still_unknown` fails) and the selector without the
Attempt and terminal condition (`no_loop_for_a_parent_that_cannot_settle`
fails: the call does not return); so are the drain without the unchanged-state
end and the selector without the deadline term, both reverted
(`start_returns_with_an_expired_retained_parent` and
`input_returns_with_an_expired_retained_parent` fail: the start and the call do not
return in their bounded wait), and the drain with the unchanged-state end but the
selector without the deadline term (`other_work_goes_on` fails: the second parent
is not settled); so is the default
5,000 ms limit of the three calls (`call_waits_past_the_default` ends with the
time-out exit). For the change of Attempt, the release of the reservation of a
sent slot as zero (`sent_slot_becomes_unknown` fails) and the old
`close_local` alone (`run_ends_and_unit_configures` fails: the start of the new
Run is refused as `:incompatible_recovery`) are negative controls; so are a
refused slot that keeps its reservation (`unsent_slot_is_released` fails),
callables closed shallowest first (`nested_parent_and_child_close` fails: the
parent has no actual) and a hard match in the fallback of the closer
(`recorded_defect_is_closed_at_a_change` fails in `step/2`). For the over-cap request
of a child, the deny with no look at the phase of the parent is a negative control
(`settled_parent_stays_settled` fails: the slot is refusing;
`unit_configures_after_the_stop` fails: the slot of the stopped Run stays refusing and
the start of a new Run is refused as `:incompatible_recovery`;
`later_actual_reaches_the_settled_parent` and `recorded_defect_is_closed_at_a_change`
fail on the same slot). For the end of the Run, `close_run` that returns the state unchanged is a negative
control (`unit_configures_after_the_end` fails: the start of the new Run is refused as
`:incompatible_recovery` in the first test and the slots are not settled in the second;
each of the six tests of `unsent_slot_is_released_at_the_end` fails because the drain
writes an outcome record for the slot, with the reason `run_terminal`, `run_or_authority`
or `restricted`); so are the release as zero of a sent slot when the reason is
`run_closed` (`sent_slot_becomes_unknown_at_the_end` fails in its three tests: the actual
is 0 and not absent), a close that also takes the slot that the request-cap stop retains
before its deadline (`retained_slot_stays_until_its_deadline` fails in both tests: the
slot is already settled), a selector that never closes a retained slot
(`retained_slot_closes_after_its_deadline` and `child_keeps_its_own_deadline` fail: the
slot is still `running`) and the close before the effect of the input instead of after
it (`retained_slot_closes_after_its_deadline (one step)` fails: a `nested_actual` record
is written; no other group notices the order). For the room of a
child finish, the admission without the room check (`finish_without_room_is_refused`
fails: the step of the kept finish raises, the durable unit stops, and the wait for the
28 finishes ends in the test time-out) and the reserve without the bytes of the
pending finishes (`finish_without_room_is_refused` fails in the same way) are negative controls.
For the state bound, the reserve without its term for open callables
(`state_grows_after_start` fails: the bound recomputed from the unit state is broken
after the first growth; with that check only printed, the step of a later growth fails,
the unit stops with `durable_unit_transition_failed` and a new start of the unit
fails), the `:nested` fold without its check (`nested_start_without_room_is_refused`
fails: the reply is `{:error, :durable_unit_transition_failed}` and a new start of the
unit fails), the close that keeps the state (`room_comes_back_at_close` fails: the
closed node holds its state, and the later start is refused) and the checks of
`invoke/3` at 65,536 in place of the bound (`state_over_its_bound_is_not_stored` fails:
no step is classified `invalid_pattern_state`) are negative controls. For the control path, the control without the drain after the
release is a negative control (`approved_root_finish_ends_the_run` fails: the view has
no outcome after the reply; `approved_child_finish_reaches_its_parent` fails: the parent
slot is still running; the three tests of `replay_is_equal` pass), and so is the
protocol clause of the original-record match without the guard on the kind of the
candidate (`control_id_of_a_protocol_input_is_a_conflict` fails: the control call ends
with an exit and the engine process is gone). For the replies to an approval request,
the old clause that refuses every reply other than `ok` is a negative control
(`request_survives_a_death`, `lost_reply_is_recovered` and
`uncertain_reply_is_no_refusal` fail: the slot is settled where it should wait;
`definite_refusal_still_refuses` passes). For the room of invocation entries, the
fold without the check (`wake_without_room_is_not_given` fails at `step/2`'s size
assertion) and the check on the state without the entry placed
(`wake_without_room_is_not_given` and `the_switch_is_one_place` fail at the same
assertion) are negative controls; making the check on `action_outcome` still passes
`settling_input_is_given_as_today` because settling the active slot frees its
4,096-byte reserve before the check, so that point is covered by reading. These finite scenarios are not a universal proof, production monitor,
physical no-send guarantee or proof of arbitrary callbacks/providers. Reused
Cure laws retain their dependency-local scope; no new Cure proof is claimed.

The later checked-command composition may reuse the documented schema/identity/
gate/authority/approval order and existing pure APIs, not this Run-bound engine
unchanged. Engine Budget, no-reuse action IDs and post-work outcomes do not
provide Run-free command idempotency or atomic caller change/outcome persistence.
No future API or shared checking layer is added. Copies are application-owned;
retain one coordinated namespace/revision and the declared Needs.

Limits of the change of Attempt. A Run recorded before this repair, with a
change of Attempt and open slots, folds to another state after it (Elzoo is not
released). The settlement is part of the `run_view` fold step: it writes no
protocol record, and the reason `attempt_closed` is in the outcome given to the
request tracker and the join, not in a separate journal record. A Run recorded
before the repair of the over-cap deny that already holds such a slot (a settled parent that an over-cap
deny turned back to refusing) keeps it until a change of Attempt sets it settled
again with its first settlement untouched (no Budget step, no join change); Elzoo is
not released. Some rows cannot be held by a test: a running child finish
and ready for local work, `ask_person`, nested callable and finish are covered by
the code path only.

Limits of the end of the Run. A Run recorded before this repair, with a terminal
view and open slots, folds to another state after it (Elzoo is not released). The
settlement is part of the fold step of the view or of the input: it writes no protocol
record; the reason `run_closed` is in the outcome given to the request tracker and the
join, and neither keeps it (the tracker keeps a done flag, the join keeps the class), so
no state shows the reason and no test asserts it. The settlement is less exact than the
drain was, on the safe side: a Resource slot in `ready` and a model or tool slot in
approval with a request key are settled `unknown` with the reservation held, also when
the Run lists no Effect for it. A refusal that was decided but not recorded when the Run
ended loses its own reason and class (`run_closed`, `refused`). The engine has no timer:
a retained slot past its deadline stays open until the next protocol input of the
current Attempt. Some rows cannot be held by a test of the end of the Run and are
covered by the code path only: a slot in approval with a request key (a model or tool
call becomes `unknown`, any other kind `refused`), ready with an approved request key
for local work, `ask_person`, nested callable and finish, a ready Resource slot, a
refusing nested parent that has a child, and a running child finish.

Limits of the room of a child finish. A child that never sends a finish that fits
leaves its parent action waiting. Three rules settle that parent: its deadline,
only when an input of the current Attempt reaches the engine at or after the deadline
while the Run is not terminal (the engine has no timer for the deadline of a slot), a
change of Attempt, and the end of the Run with the other open slots (above).
A Run recorded before this repair, with a finish that was
admitted and not yet kept, can meet the refusal on replay where the old code had none
(Elzoo is not released).

Limits of the replies to an approval request. While the Run gives a reply of case (2),
each drain ends at that slot, so slots after it in the order of the drain wait for the
next drain; a slot whose Run never answers stays open until its deadline (reached by
an input, as above) or a change of Attempt. Case (1) is tried for every reply that is
not `ok`; a key read from the view is used only through `release_approved` and
`dispatch_approved`, which the Run accepts only for a request of its current Attempt.
When the Run owner stops after an indeterminate write, the read of the view exits, as
each other call of the engine to a gone owner does. A Run recorded before this repair
that already holds the false refusal keeps it (Elzoo is not released).

Limits of the state bound. With every child at the bound of 65,536, 27 children can
be open at once in the scenario of `nested_start_without_room_is_refused`; a binding
that gives a smaller `state_bytes` allows more, up to the 64 active actions. When the
slot of a `nested_callable` settles, its child callable and every callable below it
close in the same fold step — `closed`, without state, so their state bounds leave
control and their room comes back. The open slots of a closed child settle by their
own rules and their costs still reach the parent Budget; nothing of the child is
handed to the parent twice. The last bytes
of the bound are not reserved for small growth: every refusal adds its reason to its
slot, so a slot within a few bytes of its own bound of 131,072 can pass it; and the
refusal of a nested start releases the reservation of the parent, which turns its
Budget entry from the open form (13 bytes encoded for an expiry up to 255, at least 16 bytes
above it) into the released form (15 bytes), so control becomes 2 bytes larger only
when the expiry of the parent is below 256 ms, and smaller otherwise; such a refusal can
pass the bound only when control is within 2 bytes of it. A Run recorded before this
repair can fold to another state: a larger reserve can refuse a nested start or a
request that fitted, and the state of a closed callable is gone (Elzoo is not
released).

Limits of the invocation entries. The entries of one Run are never removed. The
entry of an input that settles a slot is taken to be covered by the 4,096 bytes of
that slot. A state at the exact byte of the control bound can still fail a step by
a change of a few bytes: a state that an earlier revision recorded without the room for
a stop (ELZ-430), one byte past the largest whose unmarked stop step fits, fails that
step after its input commits, and its Unit does not reopen. Near the bound, a Resource
entry whose cursor transition (its cursor record with the Budget settlement and the slot
actual that it commits, a same-width advance included) would cut into the room, or whose
projected transition fails (the check fails closed), stays
unconsumed: the check runs before the entry's first commit, on the state then, and
again before its cursor record, with the record that is committed. Refused at the first
check, the entry commits nothing; refused at the second, the inputs that it committed
(and their effects) stay, and neither its cursor record nor its Budget settlement is
committed. The Resource's consumption stops at it for the pass (the call goes on as if
the Resource had no new entry, with no failure and no halt), and a later pass reads it
again from the unchanged cursor. Its committed inputs are found by their stable IDs
among the input IDs that the Unit retains (`retention_count`, 1,024 as set above, in
first-in first-out order) and are not committed again; this is bounded evidence, not a
guarantee: after that many distinct later inputs (late inputs of an older Attempt that
add no invocation entry, for one) the ID has left that window, and a later pass that
then has room (after a change to a shorter Attempt ID, for one) commits the same input
again under the same ID as a second journal pair. Its fold gives it no second pattern
call where the first took one (its entry in `control.invocations` makes it a
duplicate) and none in an older Attempt (it is late), but the second pair is written.
The cursor refusal and the waiting slot's own deadline do not settle a slot that waits
on that Resource (the expiry pass does not settle a Resource slot): while its Attempt
and the Run stay open, and while no applied settlement of its own has committed, it
stays open past its own deadline until its entry is consumed. What settles the slot is an
applied settlement, not the presence of an input row or the cursor: an entry can carry
several inputs (a Resource close settles each waiting or active action and adds its
closed event), each commits on its own before the check before the cursor record, so a
slot whose own outcome committed and applied is settled while the cursor has not moved
(a crash between them leaves that state); and a committed input is not always an applied
settlement (an outcome that comes at the Run deadline asks for `out_of_time` and is
classified late, leaving the slot to the end of the Run). These two cases are the rule of
the fold, not observed: the tests commit a Resource close's closed event before a refused
cursor check, not a close action's applied settlement with the cursor unmoved, and no test
commits a Resource input at the Run deadline. The existing close rules still apply. A
change of Attempt settles a sent Resource slot of the older Attempt `unknown`, with no
actual and its Budget entry held, in the fold of the new Attempt's Run view, before any
later pass reads the Resource; the Resource's cursor does not move. A stop whose end of
the Run settles every open slot (a cancel, the Run deadline, a Budget stop, a
completion, a failure, an owner outcome) settles it as any open slot (`unknown` once its
effect may have been sent, with no actual and its reservation held), and the
request-cap stop retains it as it retains every sent Resource slot before its deadline
(unchanged by ELZ-430), so it stays open after the Run ends until its entry is consumed
or a later input of the Attempt at or after its deadline closes it. Closing the slot
does not consume the entry: a later pass that has room still reads it, and its cursor
transition settles the held Budget. The Run's stop and the Run deadline still come. An
entry that is still refused after the Run ends stays unconsumed, with its Budget
settlement. A Run recorded before this repair can fold to another state (Elzoo is not
released).

Limits of the stop bound to its Attempt (ELZ-430). A journal recorded before ELZ-430
keeps its records and reads as recorded when each step equals exactly the step of
this fold or of the fold before ELZ-430 (see "Read-only Run result"). A pending stop
without a matching mark is delivered as committed in a Run whose owner has only ever
had the recorded Attempt, also when the earlier fold set it in place of another stop
of that Attempt: the replaced stop's effects stand, and the later stop is the one
that the owner gets; in a Run with more than one Attempt the start refuses it
(`{:error, :stop_origin_unknown}`, with no engine write). This fold leaves a stop
unmarked only on a state without the room for a step that sets a stop (its 468 bytes
and what of the 227 bytes that no check admits the state can still take, after the
waits and charges that admission counts), and only when the unmarked step fits the
bound (one byte past that, the step fails after its input commits and the Unit does
not reopen, as before). Every state that this revision writes keeps that room, the
state that a change of Attempt leaves after dropping a stop of this revision included,
so only a state that an earlier revision recorded near the bound lacks it; a growth
that no check admits (a longer Run revision, for one) spends from the free bytes what
it spends from the part of the 227 that a state can still take, so it never makes a
state of this revision look like one of an earlier revision. Admission keeps 695 bytes
free while no stop is pending, and counts the wait that an admitted model call, tool
call or ask lists later and the charge that a nested child's committed amount gives its
parent (with the sweep of its Budget step); every record that settles a slot at an
actual that admission has not counted, or whose step leaves the Run paused, is checked
with that step before it is written (the retained-input rule, "Input and controls"); a
step that sets a stop takes only its stop and mark from the room, so a new Run near the
bound admits less than before (its configuration included); a history already recorded
keeps its records. A new Run that stays outside
the room records as before apart from the mark, the order of clock samples and the
order of recovered work: an
input, a pause, a continue and a cancel now read the clock before the owner's Run view
is reconciled, and a fresh v2 outside event before that reconciliation too, so where
the call journals a Run view (the owner moved) with a clock that moves, the input's
recorded time can be earlier than that Run view's, though the input is committed after
it, where before it was read after that Run view. With any room, a loss that a start or
a replacement Unit finds while a held report or retained input can already be given (a
continue that committed before a crash) is now given after it (the earlier revision
committed the loss first, so the pattern saw the loss first), kept losses are given one
per drain round, and a refusal after `current/1` now drains what `current/1` committed
in the same call (before, the next call did). These change the inputs of a new
execution, not the reading of a recorded history. The room is kept in a terminal Run
too, so a Resource entry refused near the bound after the Run ends stays unconsumed.
Times: under
`budget_rule: :pause` an input needs a pause deadline after its clock sample, so a wake
reaches a Run deadline of at most 2^63 - 2, and a Run with a Run deadline of 2^63 - 1
ends only by another stop, such as a cancel; a Run that the earlier revision started
with a `run_deadline` above 2^63 - 1 is not restarted (its start fails with no write),
and the host finishes it on that revision. How to move: a
terminal or newer
owner view is taken at the start automatically, and a Run with one Attempt needs
nothing; the host acts only after an actual `{:error, :stop_origin_unknown}`: it ends
that Run or begins a new Attempt on the owner, then starts the engine again, which
takes that Run view with no owner command for the stop. Stored format: a journal that
this revision writes holds the mark in each recorded state while a stop is pending.
Rollback, a Need: no earlier revision runs on a journal that this revision wrote. In
a fresh VM of an earlier revision, where `stop_attempt` is not an existing atom, the
safe term decoder of its Unit (`binary_to_term/2` with `[:safe]`) refuses the first
row or snapshot that holds a mark, so its Unit does not open. In a VM where the atom
exists it can run, and it can deliver a stale stop (the defect that ELZ-430 fixes); a
stop that it replaces, or keeps across a change of Attempt, no longer matches its
mark, so this revision, taken again, decides it as an unmarked stop; a replacement by
the same stop in the same Attempt still matches (the mark proves only a different final
stop or Attempt), and this Need excludes it. Its reader
replays some steps exactly and gives `{:error, :history}` at each one that this
revision records differently: a step that set or removed a mark (in v1 a root
failure's `:finish` step and the steps out of a pending failure; in v2 also each
`:configure`, `:event_activation`, `:continuation`, `:lifecycle`, `:run_view` or
`:finish` step, whose whole state it compares), a Run view that dropped a stop at a
change of Attempt, and a step that kept a pending stop against a later lifecycle
request (in v2, a protocol wake past the Run deadline that keeps a pending cancel
already fails its close-marker check, before any terminal view). A step that both
folds record alike stays readable to it: an unmarked v2 cancel that an identical
terminal view clears, and a Run that the owner failed with no root failure of the
pattern. A completion that the earlier fold kept through a timely `:pause` wake at
the request cap, which that fold let stop the charge, is delivered as committed: the
owner records `:completed` with reason `"request_cap"`, and the end of the Run
retains slots as a request-cap stop does. The wakes after a change of Attempt are
exercised for the stops of a completion, a failure, a cancel, an older pause
deadline, the Run deadline, the monetary Budget and the request cap (Elzoo is not
released).

The groups `resumed_input_reopens_the_root` and
`resumed_input_with_open_work_stays_waiting` of `test/elzoo/run_engine_test.exs`, and
the test `native_v2_resumed_input` of `test/elzoo/run_engine_v2_test.exs`, exercise
the resumed retained input without `expiry_reports` (#843): after `continue` a root
whose retained answer opens nothing is `:active`, stays so across a restart that
recovers the unit from its history, and is given the next `wake`, whose request is
admitted; with running local work or a second waiting ask the Run stays `:waiting`
and the `wake` is not given to the root; under protocol v2 `event_waits/3` and
`transcript/3` read the Run and the next `wake` reaches the root. Three temporary
negative controls each made a named test fail and were reverted: the switch kept
for `expiry_reports: :owner` only (the first group and the v2 test), no
`active_count/1` condition (the local-work test) and the event-wait projection kept
for the option only (the v2 test: `event_waits/3` returns `{:error, :history}`). A
Run recorded before this repair can fold to another phase (Elzoo is not released).

The group `local_outcome_pause_deadline` of `test/elzoo/run_engine_test.exs` and the
tests `native_v2_local_outcome_pause_deadline` and
`outcome_waiting_in_the_mailbox_takes_the_later_deadline (v2)` of
`test/elzoo/run_engine_v2_test.exs` exercise the pause deadline of a local-work
outcome under `budget_rule: :pause` without `expiry_reports` (#854): local work is
dispatched while the `context` callback gives 30,000, and its outcome comes at 35,000
while the callback gives 50,000. The committed outcome carries 50,000; a first excess
of the request cap on the outcome (`local_outcome_pauses_on_the_current_deadline`,
also across a restart) and a Budget exhaustion by its actual
(`local_outcome_exhaustion_pauses_on_the_current_deadline`: the Run pauses before
the root is given the outcome) pause the Run on 50,000, and the next input applies;
under protocol v2 `event_waits/3` and `transcript/3` read the paused Run. In
`outcome_waiting_in_the_mailbox_takes_the_later_deadline`, once in v1 and once in
v2, the engine is suspended with `:sys.suspend/1`, the work completes while the
callback still gives 30,000, and the callback gives 50,000 and the clock 36,000 before
the engine resumes: the outcome carries 50,000 and keeps the time when the work
finished (35,000). Six temporary negative controls each made a named test
fail and were reverted: the dispatch-time sample in both paths (the next input
returns `{:error, :durable_unit_transition_failed}`, and
`report_uses_the_current_deadline` holds no report), the sample in the v1 handler
only (the v2 test), the sample in the AsyncWork wrap when the work finishes (the
mailbox test in v1 and v2), that wrap sample kept in the v2 path only (the mailbox
test in v2), the outcome's `at_ms` taken from the clock when it is handled (the
mailbox test in v1 and v2) and the guard of `expire_and_report/3` removed (the
existing `:pause` test of `bound_edges` whose outcome carries a passed deadline). The deadline is the
callback's value when the delivery is handled, not when the work finished; the two
differ by the time the delivery waits in the engine's mailbox. A second delivery of
an outcome already committed has no case (only a crafted message reaches it): v1
resolves it as `:unchanged` and v2 ignores it. A Unit history that already holds a
local-work outcome with a passed dispatch-time deadline folds as before (Elzoo is
not released).

`test/elzoo/run_engine_expiry_report_test.exs` exercises `expiry_reports: :owner`
on disposable PostgreSQL with one pinned engine identity:
`default_off_is_unchanged` (a recorded scenario without the option, with a child's
three tool slots expiring while paused, a root ask, `continue`, the parent's later
expiry, one restart and the end of the Run, has the SHA-256 and byte length of its
trace, recorded on the base commit before the change; the configure control differs
only by the option key and the fingerprint; a restart with the option added or
removed is `:incompatible_recovery`; `:nested`, `true`, `nil` and a second key are
refused with no Unit started), `nested_turn_reads_its_expiries` (a child is given its
three expiries in order and finishes, charged one count; the parent completes with no
actual; the tool entries stay held; the root is not given them; three report records;
the transcript keeps the settlements in the wake's record), `several_expiries_in_one_wake`
(reports of the root, C and D in occurrence order, a request of C's first report
progressing after the last; a root whose only open slot expires gets its report and
not the wake, then the next wake), `closed_owner_gets_nothing` (a child and its parent
expiring together; reports held while paused dropped by the parent's expiry; a change
of Attempt), `ending_drops_reports` (a cancel's own step; reports held while paused
dropped by the Run deadline; an input at the Run deadline holds none), `bound_edges`
(a report's first excess under `:finish` and under `:pause`, which pauses with the
expiring input's deadline and gives no later report after `continue`; under `:pause`
a lost local work whose outcome carries a passed deadline holds no report, and the
next `wake` pauses with its own deadline; `report_uses_the_current_deadline`: a local
work dispatched while the callback gives 30,000 and lost at 35,000, after its own
deadline, while it gives 50,000 holds its report and gives it to the root; a `wake` at the cap; a give at 64 bytes of control headroom through `step/2`; a crafted slot map
within one report of its bound), `paused_reports_wait`, `replay_is_equal (expiry
reports)`, `recovery_gives_the_same_reports` (a death after a directly committed
expiring wake gives the same reports, records and Unit state as an engine that did not
die, with the clock moved 1,000 ms), `report_id_is_the_resume_id` and
`native_v2_wait_report` (also a wait held while paused and given after `continue`,
read by `event_waits/3` and `transcript/3`). Thirteen temporary negative controls each made a named test
fail and were reverted: the default flipped on, delivery to the root, descending
order, no open-owner condition, giving after generation closed (the `:pause` item; the
`:finish` item drops the report by the pending stop and the parent's deny), a held
report not counted as active, a hold with no `fits?/1` check (`step/2` raises), the
time read from the clock at the give, no lifecycle switch at `:resume_input`, the ID
`"expire:" <> occurrence` (the later host input halts the engine) and a report with an
empty context (the expiring `wake` returns `{:error, :durable_unit_transition_failed}`)
the event-wait reader without its projection of `:resume_input` (`event_waits/3`
returns `{:error, :history}`) and a hold under `:pause` whatever its deadline (the
root is given the report of the lost local work).

Limits of expiry reports. Reports come only from the expiry pass, and the engine has
no timer, so an expiry and its report need an input of the current Attempt at or after
the deadline; an input at or after the Run deadline holds none, because the lifecycle
takes the expiry itself as `Expired` and the end of the Run settles the open slots
`run_closed`. Under `:pause` an input whose `pause_deadline` is not after its time (such
as an engine-made record whose sample from the callback has passed) holds none. A report is an engine-made outcome, not a provider result: it says that
the deadline passed, not that nothing was sent, and the cost stays unknown, not zero. A
dropped report leaves no trace other than the slot's settlement. The bound edge of a
hold is shown on a crafted state through `step/2`, not on a reachable Run; the stop of a
`:finish` Budget exhaustion drops held reports by the pending-stop rule and has no case
of its own. A slot past its deadline counts as active until its report is given. A Run
with the option keeps up to 113 control bytes more per reported slot, so a later
admission can be refused `record_size` where the same Run without it fits. After a
restart, a record that another owner writes at startup comes before the held reports.
The 60,000 ms call limit covers the extra drain work (at most one pattern call and its
admission per expired slot); no time bound is claimed. The report ID is in the
engine's stable-ID space: a host that uses such an ID for an unrelated input before the
report is given is outside its Need. Per-callable choice, the expiring input given to
the root as well, reports of other closers, a report for a closed owner given to an
ancestor, more facts in the report, an engine timer, and a transcript entry or status
key for reports stay addable in place. Finite listed scenarios, not a proof.

`test/elzoo/run_engine_messages_test.exs` exercises `messages: :while_active` on
disposable PostgreSQL and through pure `step/2`: `default_off_is_unchanged` (without the option a `message`
while a tool slot runs is applied, has its `:input` entry and is not given, and the
root's inputs are its `start`, then the tool outcome; the configure control differs
only by the option key and the fingerprint, which is the wrap of the fingerprint
without it, also over `expiry_reports`; a restart with the option added or removed
is `:incompatible_recovery`; `:idle`, `true`, `nil` and a second key start no Unit;
valid with `protocol_version` 1 and 2; a new Run on the Unit takes the option of its
own start), `message_reaches_root_while_active` (the root is given the message
exactly as committed while a tool slot runs, and slots, count, receipts, Budgets,
trackers and lifecycle waits stay, the Run stays `:waiting`, the message's record
has only its `:input` entry and the tool settlement is in the outcome's record; with
only a running nested parent whose child opened nothing, `:permit_new_work`, the
child is not given it; with running local work; a duplicate and a conflict; a v2
message while a `wait_event` waits, and a v2 message whose root request is the first
excess, after which `event_waits/3` and `transcript/3` return `{:ok, _}`),
`message_opens_work` (a `local_work` request charged with the message's receipt and
admitted beside the open tool slot; at `request_cap` 1 the first excess, `over_cap`,
generation closed, `:out_of_budget`, the tool slot retained `:running`),
`root_only_message_only` (a nested child with an open tool call is not given it; a
`wake`, a later `start` and a granted `resource_event` while a slot is active are not
given, and `step/2` with the option removed from control gives the same state; a
message while paused is not given, after `continue` the same ID is a duplicate and a
new ID is given; through `step/2`, each case that stays refused, from the Run
deadline to a closed root, gives the same state as the step without the option and no
invocation entry), `ordering_with_reports` (with `expiry_reports: :owner` a message at
an ask's deadline is given before the ask's report, both before `input/4` replies,
and its record holds the ask's settlement `by: :protocol`, `reason: nil`; its
request as the first excess drops the held report, no `:resume_input` record; with
`expiry_reports` alone the root is given only the report) and `room_and_replay` (a
message without room for its invocation entry is `record_size` through `step/2`, a
sweep from 64 to 266 bytes switches at one headroom; two restarts after a message
and an outcome, and after a message and its report, give equal state, record count
and transcripts, with no pattern call and no Effect). Nine temporary negative
controls each made a named test fail and were reverted: the option ignored, the
default flipped on, the rule applied to `wake`, `start` and `resource_event`, the
accept rule in `transition/2` instead of `protocol/2` (`event_waits/3` returns
`{:error, :history}`), the message given to the owner of the newest active slot, no
room check for the message, the option left out of the fingerprint, the message
refused while a slot holds a pending input and the message accepted at every
lifecycle decision (the refused-cases case fails).

Limits of `messages: :while_active`. Root only: a bot that runs as a nested callable
is given no message while slots are active. A message while paused is not given and
not kept; the host sends it again after `continue`, under a new input ID. A pattern
whose Need is an engine that gives a message only while no action is open
(`workflow/turn-policy`, a room included) is hosted on an engine started without the
option. Neither `status/1` nor `transcript/3` says on its own whether the root was
given a message, as for `wake`; the root's request, if any, appears from its own
records. With `expiry_reports: :owner` the root can be given a message before the
report of a slot that the message's own expiry pass expired. The control key adds 24
ETF bytes to control, so at a `record_size` edge a Run with the option can be refused
where the same Run without it fits. That an agent-loop root
then takes its row "the text waits; no request" rests on agent-loop's own step
tests: these tests run the engine with a test pattern and no agent-loop composition,
and the Wave 9 acceptance harness does not turn the option on. A member for `wake`,
`start` or `resource_event`, a named nested callable, a message kept while paused,
and a transcript field or status member for it stay addable in place. Listed
scenarios on disposable PostgreSQL and pure `step/2` calls, not a proof.

`test/elzoo/run_engine_transcript_test.exs` exercises the read-only Run transcript
on disposable PostgreSQL (the bounds group on the in-memory Store): `nested_tree`
(a completed Run whose root `nested_callable` child starts its own: each action's
`path`, the nested starts and kept finishes, each settlement with its `by`, the
child cost 7 reaching both parents, the root finish with actual 0 and the terminal
entry, in commit order with the test clock's times), `ask_paused` (the `:ask`
authorization with its policy identity and no settlement), `unknown_and_attempt_closed`
(an Effect made unknown by a restart settles `unknown` with actual `:unknown`; a
change of Attempt closes a sent tool call and a waiting person ask with
`by: :run_view` and `reason: nil`), `outside_event_wait` (a native v2 wait: its
action, the outside-event input and its settlement), `gate_denial` (a denied
action has the deny verdict and its refusal reason and no action entry; an engine
refusal committed after another slot's deadline settles both in one record, and
only the refused slot has a reason), `earlier_run` (a Unit holding an earlier Run,
with a late input of that Run committed after the new configure, gives only the
new Run's entries), `scope_limits_reader` (wrong tenant, principal or Run, malformed
limits and no reader fail with no Run-owner status call and no Store read),
`later_actual` (a nested parent settled `expired` with no actual gets an `:actual`
entry from the later `:nested_actual` record when its child's tool cost arrives),
`expired_before_its_own_outcome` (local work whose timeout outcome is committed
after its deadline settles `expired` by that record with no reason, not the
late outcome's `local_lost`),
`read_bounds` (exact limits succeed, one record or one byte less is `read_limit`,
an unavailable Store is `unavailable`, pruned history is `history`) and `read_only`
(Unit, Run-owner and evidence heads and every gate, clock, binding and pattern
counter are unchanged across two reads, and the reads are equal). Temporary edits
are negative controls: a `path` without the link to the enclosing parent
(`nested_tree` fails), entries from sequence 1 regardless of the configured Run
(`earlier_run` fails), the configure check kept but a protocol record of another
Run not filtered (`earlier_run` fails), no `:actual` entry (`later_actual`
fails) and the reason taken without the own-effect check
(`expired_before_its_own_outcome` fails). Listed finite scenarios, not a proof.

`test/elzoo/run_engine_failed_finish_test.exs` exercises a root finish that names
no action on disposable PostgreSQL (the damage cases on the in-memory Store):
`null_source_fails_the_run` (`"action_id": null` beside a completed action, no
`action_id` key, and a text payload, each under a finish schema that admits it,
end the Run `failed`: `status/1` is terminal `failed`; the owner holds reason
`"pattern"` and a reference to an evidence row of exactly the four keys naming
the finish; `result/3` gives `{:failed, record}` with the finish's schema and
payload, twice, calling no gate, clock, pattern or schema check and changing no
row; the journal holds one `:finish` record with no source and no
`completion_evidence` refusal; the transcript settles the finish `completed` by
`:finish` at that record's time with actual 0, before the terminal entry; the root
Budget keeps only the other actions' actuals; the text-payload Run reads the same
after a restart; a nested finish with a text payload still completes its parent
and fails no Run), `named_source_is_unchanged` (after gate allow, admission and
authorization, a root finish naming a missing action, a gate-denied action or a
waiting ask is refused `completion_evidence` with actual 0, no evidence row,
`{:pending, :not_completed}`, and the Run stays open after a later input),
`failed_run_owner_commands` (a different `:complete` of the failed Run is
`terminal_conflict`, the exact one `{:unchanged, :duplicate, revision}`),
`plain_owner_failure` (an owner failure with reason `"pattern"` and a valid
evidence row but no root failure in the history is `{:terminal, :failed}`, also
after the engine takes the terminal view; one in an Attempt that the host began on
the owner alone is `{:error, :history}` until the engine takes it),
`failed_result_fails_closed` (a referenced row with another Run, Attempt,
operation or action ID, or a fifth key, is `completion_mismatch`; a damaged digest
is `history`, and so is the row moved to another stream with its digest made
valid; an owner reference to an equal row in another stream, to another action's
row, or no reference is `completion_mismatch`; for a plain and a journaled
failure, exact limits read, one record or byte less is `read_limit`, a damaged row,
a raised low-water or an unpaired tail is `history` and an unavailable Store is
`unavailable`; the failure record changed to name the completed action, its digest
made valid, is `history` in v1 and v2; a request frame whose finish payload `1`
became `1.0` before the failure record, its digest made valid, is `history`; after
a new Attempt begun on the owner while the engine was down and a later plain
failure of it (`{:terminal, :failed}`), the Run view that dropped the older failure
changed to name the older Attempt, its digest made valid and its recorded state
left, is `history` in v1 and v2),
`crash_before_the_owner_command` (the engine killed at its owner command after the
failure and its evidence row: the restart appends an equal row, the owner stream
holds one terminal record naming it, the journal one failure record, and
`result/3` reads the named row: an altered unreferenced row changes nothing, an
altered named row is `completion_mismatch`; the restarts change no record. A new
Attempt begun on the owner before the restart, and one begun between the evidence
row and the owner command, which the owner answers `stale`, leave the Run open in
the new Attempt with no failure pending, no terminal owner record and no other
evidence row, its wake reaches the root and the next request completes; a later
plain failure of the new Attempt is `{:terminal, :failed}`. A restart past the Run
deadline while local work runs, whose recorded loss makes the lifecycle ask for
`out_of_time`, still completes the owner `:failed` with reason `"pattern"`, naming
the retried row, and reads `{:failed, record}`, in v1 and v2; from the crashed
state, the fold of a later wake past the deadline, a cancel and a wake at the
request cap each keep the failure pending) and
`native_v2_failed_finish` (a v2 Run failed this way reads through the v2 replay
validation, `event_waits/3` and `transcript/3`, also after a restart, with no new
record). Temporary edits are negative controls: the old dispatch rule (every
failure test fails), a failed Run for every root finish without a completed source
(the `named_source_is_unchanged` tests fail), `{:terminal, :failed}` with no
history read, a reader error taken as a plain failure, the evidence row not read,
the owner's reason trusted (`plain_owner_failure` fails), the first evidence row
read instead of the named one (`crash_before_the_owner_command` fails), reason
`"engine"`, no evidence row for `:failed`, the replayed fold skipping the failure
record (the reads give `history`, v1 and v2), the history read without its check
against the owner's Run, operation and Attempt (the test of the Attempt begun on
the owner alone gets `{:terminal, :failed}`), the old payload read that raises
(the text-payload test fails: the engine process exits), the Run view that keeps
a pending failure at a change of Attempt (both new-Attempt tests fail), the owner
command that takes the owner's current Attempt (the engine halts with
`terminal_commit_pending`), the reader that also takes an older Attempt's failure
(`completion_mismatch`), no check of the steps into a pending failure (v1 gives
`{:terminal, :failed}`), no replay of the steps out of one (v1 gives
`{:terminal, :failed}` for the changed Run view; v2 alone still gives `history`
from its own replay), a lifecycle stop that replaces a pending failure (the
restart past the deadline ends the Run `:out_of_time`; the fold keeps
`out_of_time`), loose equality of the admitted and the request-frame action
(`{:failed, record}` with payload `1.0`) and the evidence row read without its
stream check (the moved row gives `{:failed, record}`). Listed finite scenarios,
not a proof.

`test/elzoo/run_engine_stop_attempt_test.exs` exercises the binding of a pending stop
to its Attempt (ELZ-430) on disposable PostgreSQL (history changes on the in-memory
Store), for seven sources of a stop: a root finish naming a completed action
(`:completed`), a root finish naming no action (`:failed`), a cancel while local work
runs (`:cancelled`), a wake past the Run deadline and a wake at the pause deadline of a
paused Run with the Run deadline ahead (`:out_of_time`), and a local-work outcome that
spends a monetary Budget of 1 and a wake at request cap 1 (`:out_of_budget`,
`budget_rule: :finish`). Each source has three cuts behind an owner seam:
`crash_before_the_owner_command` (the engine killed at its `complete` command after
the stop and, for a completion or failure, its evidence row; the host begins Attempt
`second` on the owner; the restart), `stale_answer_then_crash` (the host begins
`second` at the engine's revision read for the command, the real owner answers the
command, which names the stop's Attempt, `{:unchanged, :stale, revision}` at its
current revision, and the engine is killed at the status read that follows, before it
journals the new Run view, and restarts) and `stale_answer_syncs` (the same answer
with no kill: the engine takes the new Run view itself). In each, the Run is open in
`second` with no stop, completion or cancel record of the older Attempt pending, the
owner holds no terminal record, the evidence rows are the one row of a completion or
failure (naming Attempt `attempt`) or none, `result/3` is `{:pending,
:not_completed}`, and a wake of `second` reaches the root (completion, failure,
cancel, older pause deadline) or asks for the stop again under the unchanged limit,
which the owner records for `second` (`:out_of_time` and `:out_of_budget` with reason
`"engine"`, `:out_of_budget` with reason `"request_cap"`), with no other evidence row.

`earlier_fold_stop` builds journals as the fold before ELZ-430 recorded them from
the step that set the stop on (each result row from that step on is that fold's
projection of its input, so no stop holds a mark), in v1 and v2: a completion, a
cancel, a Run-deadline stop, and a cancel in whose place a wake past the Run deadline
set `out_of_time`; in v1 also a Budget, pause-deadline and request-cap stop. With one
Attempt on the owner each is delivered as committed (the owner records it with
reason `"engine"`; `transcript/3` and `result/3` read). With Attempt `second` begun
on the owner and that fold's Run view of `second` journaled keeping the stop, each
makes `start_link/1` give `{:error, :stop_origin_unknown}` with no new row, no
evidence row and no owner command, also after a lease renewal alone, and after
another Run's create, a lease renewal and a child attached to this Run. After the
host cancels the Run on the owner, the next start takes the terminal view
(`:cancelled`, the owner's own record; `result/3` and `transcript/3` read); after it
begins `third`, the next start is open in `third`, whose wake reaches the root, with
no evidence row.

`start_decision`: a stop that this fold set for `second` after the engine took its
Run view (a wake past the Run deadline; the engine killed at its owner command; the
mark `{second, :out_of_time}`) is delivered as committed with the clock set back
before the deadline (`:out_of_time` for `second`). A completion that this fold set
and the earlier fold kept through a timely `:pause` wake at request cap 2 that
stopped the charge is delivered as committed (`:completed`, reason
`"request_cap"`), with the v2 transcript, `event_waits/3` and `result/3` read. A
committed but unpaired wake after an earlier-fold stop in a two-Attempt Run is
finished by the Unit at the start (one result row; the stop still unmarked), and the
start is refused with no other row, evidence or owner command. A completion whose
completion slot was removed from the recorded state gives
`{:error, :integrity_failure}` with no write.

`replacement_unit`: the engine runs in `second` (it took that Run view while an ask
waited), its Unit stops, and the journal gains a wake of `second` past the Run
deadline as the earlier fold recorded it (no mark). An input, and an outbox offer
that comes before any call, each run the Unit check, and the replacement recovery
halts the engine `:stop_origin_unknown` with no row, evidence or owner command. With
local work running in `attempt`, the Unit stopped and `second` begun on the owner,
the next input's replacement recovery takes the Run view of `second` before the loss
of local work: the change of Attempt closes the work, and no `local_restart` loss is
recorded.

`pending_stop_replay`: with `second` open after a completion or a cancel, the Run
view of `second` changed to name `attempt` is `history` for `transcript/3` in v1 and
v2, and its recorded state changed to keep the older stop (exactly the earlier
fold's step, and not this fold's) reads in v1 and v2; after a completed and a failed
Run, the state recorded after the terminal Run view changed to keep the stop pending
is `history` for `transcript/3`, `event_waits/3` and `result/3` in v1 and v2, and
so is that state with only its lifecycle outcome changed to `:cancelled` (v1) or
only its Run revision changed to an equal float (v2). A cancellation whose terminal
view is projected by hand with the close before ELZ-215 (the running local work
closed, a waiting ask left open, which each fold that the reader knows closes) is
`history` for `transcript/3` and `event_waits/3`, in v1 and in v2, both when a cancel
input set the stop before the view (its step as the earlier fold recorded it, no mark)
and when the engine's start took the view from the host's own cancel on the owner, with
no stop pending. The state after a completed Run's restart past the
Run deadline with local work running, changed to hold `out_of_time` in place of the
pending completion as the earlier fold recorded it, reads in v1 and v2, `result/3`
included.

`stop_mark`: rollback, then this revision again. This revision sets a completion in
Attempt B (the mark `{B, :completed}`) while local work runs and dies at its owner
command; the earlier fold's step of the local loss at a restart past the Run deadline
replaces the completion with `out_of_time` and keeps the mark. With one Attempt on
the owner the next start delivers `out_of_time` (`result/3` gives
`{:terminal, :out_of_time}`); with two (B the second) the start is refused with no
engine write. In v1 and v2, a protocol cancel whose recorded mark alone is changed to
name another Attempt (row digest recomputed) is `history` for `transcript/3` and
`event_waits/3`, after the end of the Run and while the stop stays pending (an owner
that refuses the engine's command); so is a pending cancel whose recorded stop and mark
are both changed to `out_of_time`, a mark that agrees with the changed stop but that
neither fold gives that cancel.

`room_for_a_stop`: a Run padded to the admission limit in a 1-byte Attempt, from the
shortest classification, refuses the smallest pattern input for room; by the fold
alone, the Run view of a 200-byte Attempt with the largest Run revision and then a
cancel mark the stop and keep the bound; through the engine, the host begins a 200-byte
Attempt, whose Run view the start takes past the admission limit, and a wake past the
Run deadline and, separately, a cancel then each commit with the stop marked and the
bound kept, and the reopened Unit delivers the stop. In the 200-byte Attempt, the
largest state that an earlier revision recorded without the room from which the
unmarked wake past the Run deadline still fits (34 bytes of the bound left, which the
wake takes whole) takes it with the stop unmarked; the Unit reopens, and the start
refuses the stop of this two-Attempt Run with no write. One byte past that state, the
wake fails after its input commits (the journal ends with its unpaired input), and two
starts each fail with the journal unchanged. A fresh configuration whose Budget ID (over
65,535 characters) leaves one byte less than the room fails the start with
`{:error, :record_size}` and no row; one that leaves exactly the room is configured,
and a wake past the Run deadline and, separately, a cancel in a 200-byte Attempt that
the host began then each commit marked, and the reopened Unit delivers the stop. A
rollover configuration (after a cancelled Run, a Run `period-two`) with a Budget ID that
leaves one byte less fails with no row, and one at the limit is taken. With 200-byte
action and Attempt IDs, the admission of an ask whose admitted state (its Budget
reservation and the 457-byte wait that its continuation lists) leaves exactly the room
is taken, and one byte under it is refused `record_size` with the Budget step dropped;
through the engine the ask is admitted at that limit and waits, a cancel with the ask
still waiting commits marked, and the reopened Unit delivers `cancelled`. With a wait
of a 1-byte Attempt ID listed under the ask's action ID (a state built for the check:
no engine path lists one before the action's admission, since a Run takes each action
ID once and a change of Attempt empties the waits), the admission counts the 199 bytes
that the ask's wait adds in its place: one byte under that limit is refused
`record_size`, and at the limit the state keeps the room once the ask's wait is listed.
With the Run
view of a 200-byte Attempt at revision 2^63 - 1 (an owner seam that shows that revision
and maps the engine's command back) taken past the admission limit and the Run paused
with a pause deadline of 2^63 - 1, under `budget_rule: :finish` with a Run deadline of
2^63 - 1 a wake at it, under `:pause` with a Run deadline of 2^63 - 2 a wake at it, and
in each a cancel and a cancel at the Run deadline (`out_of_time`, with the cancel's
record of its Attempt), each commit marked with the largest revision and deadlines
recorded, and the reopened Unit delivers the stop. By the fold alone, from `:late` in a
200-byte Attempt, a cancel at the Run deadline takes 468 bytes of the bound with its
mark and one before it 462; with exactly 468 bytes left the cancel at the deadline
commits marked with none left, and with 467 it commits unmarked with 233 left. At
request cap 1, a nested start whose child's first request passes the cap (stopping the
charge and asking for `out_of_budget`) is admitted at the least headroom that admission
takes (found by search) with the stop marked and, after the mark, at least what of the
227 bytes the state can still take, and one byte under it is refused `record_size` with no child, no stop and no
mark. An ask's verified answer with an actual of about 32 KiB, at the admission limit,
fails the bound by the fold alone and is not admitted by `actual_admits?/2`; through the
engine it gives `{:error, :record_size}` with no row and the ask still waiting, and with
room the same answer settles the ask at that actual and its step marks the
`out_of_budget` that it asks for. The test helper `control_headroom/1` counts the room
of 695 bytes while no stop is pending, with the wait that each admitted model call, tool
call or ask has not listed yet placed in control (in place of a shorter wait listed
under its action ID), and not the charges of nested children (the test that needs
them measures them); the tests that use it pass unchanged. The 32 KiB answer, refused
at the limit, is refused again after the owner moved, appending only the Run view that
the call journaled; the Unit reopens with the ask waiting after the refusal and, after
the accepted settlement, delivers the marked stop. Padded states in these tests are
synthetic boundary-sized predecessors: `pad_invocations/2` adds invocation entries whose
keys are IDs (full chunks of 8,000 bytes and a final one of up to 8,099 bytes; a public
input ID is at most 160 bytes) and whose
values are the SHA-256 of that ID (the fold's own entries are keyed by the input ID with
the digest of its input and correlation as value), and its target is the free bytes left
after the padding, not the bytes added; `journal_state/3` installs such a
state with a `:pad` record; they stand for a state that an earlier revision recorded near
the bound or that admission left at its limit, not for a history that an engine recorded,
and the engine calls that follow them are real. An answer whose actual spends the
Budget and whose step grows control by 100 to 200 bytes past what its settlement frees
is admitted, on a state without the room for a step that sets a stop and within the
bound (none left, found by bisection), at the padding where its unmarked step fits with
none of the bound left, and is taken unmarked there; one byte less it is refused and its
step fails the bound; with the mark's bytes more (as a control map entry) it is admitted
and marks the stop with none left. On a state with that room it is refused at the
admission limit and admitted from the least padding at which the state, once a Run view
of a 200-byte Attempt drops its stop, keeps the room: there a cancel at the Run deadline
marks its stop. The same holds through the engine with an actual of 2,400 bytes: at
that least padding the answer commits its stop marked, the engine is killed at its
owner command, the host begins a 200-byte Attempt, the restart drops the stop, and a
cancel at the Run deadline commits marked and is delivered (no input comes while that
stop is pending). With an ask admitted at the
limit and an owner update in the same Attempt that takes the Run revision from 255 to
256 (3 bytes of the room, with no check), an answer whose step marks its stop is
admitted, and the smallest actual whose step the fold leaves unmarked (its mark does not
fit) is refused. With an ask admitted at the limit in a 1-byte Attempt, the Run revision
and a Run deadline of 250 below 256 and no pause deadline (4 of the 227 bytes spare),
a timely wake that calls no pattern takes the classification to `:remain_waiting`, and
the smallest actual whose step the fold leaves unmarked is refused (on the engine of
commit 9147a57c, which measured the room with the classification as it stood, it was
admitted unmarked). Through public calls, a Resource open's outcome that the call's
own reconciliation takes makes the root ask past request cap 1 and sets the request-cap
stop; an ask's verified answer of actual 3 in that call is then applied while the stop is
pending and the stop is delivered (`out_of_budget`, reason `"request_cap"`); in the same
setup an answer that public ingress refuses before its room check (an encoded record
above 262,144 bytes: `{:error, :input_too_large}`; the ID of the start input:
`{:error, :input_id_conflict}`) gets that refusal as its reply, writes no answer record,
and the stop is delivered in that call; with an owner that refuses the completion, the
reply to an answer under the start input's ID is still `{:error, :input_id_conflict}`,
`status/1` shows the drain's halt `:terminal_commit_pending`, the stop stays committed
and marked, and a restart with the owner answering delivers it. In v2, when the drain of
an injected mailbox record (as below) that is refused exits in its owner call after the owner took the completion, the
engine halts `:delivery_unknown` with no cached state (not the state from before
`current/1`), answers a later input with that halt, and a restart takes the owner's
terminal view. When the evidence Writer of a completion stop that such a drain sets
answers without a commit (the test's Store commits the row and answers unavailable, so
the Writer gives `{:indeterminate, info}`), the reply to an answer under the start
input's ID is still `{:error, :input_id_conflict}`, the engine halts
`:delivery_unknown` with no cached state, and no `:complete` command reaches the owner
(counted at a recording seam in front of the owner) while the halted engine appends no
second row and answers a later input with that halt; a restart with a new Writer
appends a fresh row and sends exactly one `:complete` command, which names that second
row, not the uncertain first one; with the Writer committing, one command names the
first row and the stop is delivered in that call, in v1 and v2. The same indeterminate append in the
drain of a refused injected mailbox record halts the engine the same way in v1 and v2,
with no `:complete` command before the restart and one naming the second row after it
(before, v1 died on a match error and v2 kept the state from before `current/1`).
Separately, a record injected into the engine's
mailbox in the form of a local outcome (the test constructs it: the running task did not
produce it, and the real producer uses the work's estimate, its sampled time and a derived
stable ID), whose actual the slot bound cannot hold, is refused in v1 and v2 with no
record of it, and the stop that the reconciliation of that delivery set is delivered, the
local work still running. With the engine killed at its owner command after such a
request-cap stop (the stop pending and marked, an ask waiting), a Budget-spending answer
is admitted with fewer free bytes, by the mark's bytes, than on the same state with the
mark removed (a constructed state of an earlier revision; removing the mark frees the
same bytes, so both admit the same largest added padding), and refused with one free
byte fewer: the mark of a pending stop is not counted once the stop is dropped. Approved
local work (a real Approval, release and dispatch) running beside an ask whose expiry
report is held while paused, at the cut after a continue's lifecycle row (built by the
fold): the restart dispatches no second task for it (after the synchronous start the
engine's work map has no entry for the slot; its loss, kept behind the report, owns
the slot, so the start's release of approved work does not dispatch it again) and gives
the report, then the loss, in v1 and v2; before, the release dispatched it again. Beside a nested child open at zero cost, a state without the room takes
a Budget-spending answer unmarked at exact fit: no charge of the child is counted against
that step. An answer of another Run that names the open ask's Attempt, action and
occurrence is, by the fold and its size check, late: it is admitted, its step changes
no slot or Budget, and `own_settlement?/3` is false for it (through `input/4` the
public validation of its time, ID, schema and correlation comes first). A paused v2
answer is refused with no row and the
ask waiting at a padding where the fold would settle it and drop its pending input
(`record_size`); with room it is applied, kept as the slot's pending input with its wait
removed, and continue gives it to the pattern once. Under `budget_rule: :pause`, a v2
answer with no actual whose own step pauses the Run on a Budget that an earlier Budget
step exhausted is refused the same way, and kept with room. In a paused v2 Run, a
Resource entry whose completed open the fold would settle without keeping it writes no
row and leaves the slot open and the cursor unmoved at a call while paused (its
`current/1` reads the entry and refuses it); on the same engine the continue
control itself (its lifecycle row, then its own pass over the Resource, before it
replies) commits the entry's input and cursor record, settles the slot without retaining
it and gives its outcome to the pattern once; with room a call while paused consumes the
entry and keeps the outcome as the slot's pending input, and the
continue gives it once. A running local work lost at a restart writes no
`local_restart` loss where its step could not keep it and stays running; the Unit is
then replaced in the same Attempt, whose recovery refuses the loss again, and the
continue that resumes the Run records the loss and gives it to the pattern once. A
dispatched tool call lost at a restart writes no `lost_outcome` where its step could
not keep it; the continue records it and gives it once, with no second dispatch. With
`expiry_reports: :owner`, an ask's expiry report held while paused and a running local
work whose loss could not be kept are given after continue in that order: the report,
then the loss; the same order holds at the cut after a continue's lifecycle row and
before its drain (that state built by the fold and installed as the recorded state),
where the restart's recovery finds the loss and keeps it behind the report. Two running
local works whose losses were both refused while paused, resumed by a continue at their
deadline: the first loss record's expiry pass settles both slots, and no loss record is
written for the second. A
nested start with an estimate of 4 KiB, a 60,000-byte child Budget ID and an empty child
script is stepped at the least admitted padding and the 64 above it: each admitted step
keeps the bound, and so does the Run view of a new Attempt after it, which closes the
open child (its cost known, zero) and settles the parent `unknown` at actual 0 in its
own step. A child's Resource cursor is stepped the same way, and so is one whose
parent's charge lands in a root Budget to which the test adds 60 one-credit entries
that expire at 100 (a constructed Budget state: entries put in by the Budget's own
reserve step, with no engine slot), whose sweep grows them 60 bytes: after each
admitted cursor, the charge keeps the bound and leaves the room for a stop free (on the
engine of commit 8323c705, whose bound left the sweep out, the same charge left the
room 29 bytes short). On a state that keeps the room, a
Budget-spending answer whose step and mark take part of the room (the smallest actual,
by its bytes, that does) is admitted and marks its stop; and a nested start at request
cap 1 with a fixed 300-byte child Budget ID, stepped at every padding from 64 bytes
under its least admitted padding to 64 above (that least padding measured 65,345 bytes
of headroom on the engines of commit 9147a57c and of this revision, 64,946 on that of
8323c705: a value of that fixture, not a policy), is refused at each
of the 64 paddings under it and admitted with its stop marked at it and each of the 64
above, and no padding admits it with its stop unmarked.

`bounded_times`: a `run_deadline` start option of 2^63 fails the start with no row; on
a running engine, a pause control with that `pause_deadline` and a continue control
with that `run_deadline` give `{:error, :invalid_control}`, an input whose context holds
that `pause_deadline` gives `{:error, :pause_deadline_required}` and an input with the
clock at 2^63 gives `{:error, :invalid_input}`, each with no row; a Run owner whose view
gives revision 2^63 fails the start with no row, and on a running engine the next input
halts it `:integrity_failure` with no row. With the owner's revision moved by another
Run's create and not yet taken, each of those controls and inputs, a cancel control
whose context holds that `pause_deadline` and a pause control with the clock at 2^63
write nothing, and the next input with bounded times takes the owner's Run view. A
fresh v2 outside event with the clock at 2^63 gives `{:error, :invalid_input}` and one
whose context holds that `pause_deadline` `{:error, :pause_deadline_required}`, with
the owner's revision moved and no row; delivered, its paired retry with the clock at
2^63 gives `{:ok, :unchanged}`. With the owner's revision moved and a clock that gives
a time, then the next, then 2^63, a fresh v2 outside event is applied: the Run view
records the second time and the event the first, and the third is never read. A cancel
control whose clock sample is `nil` gives `{:error, :invalid_control}` with no row and
the local work's task alive; sent again with a time, it settles that work and its task
is cancelled. A fresh v2 outside event whose sample is `nil` or 0 gives
`{:error, :invalid_input}` with no row. An `ask_person` binding whose facts give a
`deadline_ms` of 2^63 halts the engine `:integrity_failure` with no admission record
and the slot left `:allowed`; a pause control then, with a `pause_deadline` of 2^63 or a
bounded one, gives that halt with no row, and a restart fails the same way with no row. A journal
holding a configuration as the earlier revision recorded it with a `run_deadline` of
2^63 (its fingerprint computed from the start options, checked against one that the
engine recorded) fails its restart with the same options with no write. With a clock
that gives a later time at each read, an input, a pause and a continue each read it
once, for their own record, also with the owner's revision moved by another Run's create
(then the sample comes first, and the Run view that the engine journals takes the next
one); a begin-Attempt reads it only for the Run view of the new Attempt, an Approval
evidence that the owner refuses reads it not at all, and a cancel reads it once for its
input, each later read being the time of a Run view journaled as the Run ends.
`room_for_a_stop` also shows that at the admission limit a cursor record that adds the
Resource's key or lengthens its sequence's encoding (255 to 256) is not admitted and
one that grows nothing always is, and, for an opened Resource `document` whose key the
recorded state at the admission limit lacks, that its next entry writes no row (no
input and no cursor record of it) and leaves the cursor unchanged, at the start and at
the following input, and that a cancel then commits with its stop marked.

`cursor_transition`: a Resource `document` at a rate whose actual for one minute's use
encodes in 400 bytes, closed on a pause: at the admission limit, its next entry, which
gives the root the closed event and settles the open's held Budget with that actual in a
same-width cursor advance, writes no row and leaves the cursor and the Budget unchanged.
A cursor record whose projected step fails (its Budget command names a holder with no
Budget) is not admitted, also with room.
With room for that cursor transition alone, the check before its first commit passes,
the closed event commits (the root's invocation entry takes room), and the check before
its cursor record refuses it: its input and result stay, and the cursor and the Budget
are unchanged; with the padding then taken out of the recorded state, the next start
reads the entry again from the same cursor, commits no input of it again, and commits its
cursor record and the Budget settlement. A slot that waits on a blocked Resource (the
open's) stays open after a wake at its own deadline (40,000, before the Run deadline of
60,000), and the Run's stop (a cancel) settles it `unknown` with no actual; at request
cap 1 a wake at the cap ends the Run `out_of_budget` (reason `"request_cap"`) and the
stop retains that slot, still running after the Run ends with the entry unconsumed. With
that entry blocked, the host begins Attempt `second`: in the state that the start
records with its Run view, before any later cursor, the open's slot is settled
`unknown` with no actual, its Budget entry is still held and the Resource's cursor has
not moved. A
child of a nested action opens a Resource `document` with its own Budget and closes it
on a pause; the host begins Attempt `second`, whose Run view settles the parent with no
actual: the Resource's next entry settles the child's held Budget at the 400-byte
actual, after which the engine charges the parent that amount (`:nested_actual`). With
room for that cursor transition alone (the size that the check before this revision
took) the transition is not admitted, and by the fold alone the charge after it fails
the bound; with room for the transition and the charge's counted bound (twice the
amount's bytes and 32) it is admitted, one byte less it is refused, and the charge
keeps the bound; through the engine, with room for the cursor transition alone, the
entry writes no row, no charge is written, and the Unit reopens with the cursor
unchanged. The reported case: a child's Resource reservation of 2^40 settled at actual
1 in a same-width advance whose step grows neither control nor the slots (the premise,
checked) is refused at the admission limit, where a cursor-only advance with no Budget
command is still admitted, and each admitted padding keeps the bound with the parent's
charge after it. That charge's measured growth in this case is zero, within its counted
bound: the test shows the refusal of a cursor with a Budget command that grows neither
map and the cursor-only exemption, not a positive growth of that charge. The reported
paused parent: in a v1 Run under
`budget_rule: :pause`, a nested child that finished with a tool call still running,
paused, gets the tool's result with a 70 KiB actual: `{:error, :record_size}` with no
row and the tool slot open (the parent's outcome would keep the actual twice in its
slot); an actual of 7 is applied and the parent keeps its outcome as its pending input.
A nested child asks in one request for a tool call (dispatched with no Approval) and a
finish of 60,000 bytes that waits for Approval, under `budget_rule: :pause` with a root
Budget of 5; in each order (the tool's result before the Approval, and the Approval
before the result) a result with a 40,000-byte actual gives `{:error, :record_size}`,
appends no record of the result (the call adds only a Run view and its result row,
journaled before its check) and leaves the tool slot open; a result with
actual 7 is applied, and once the finish is kept the parent's outcome, which spends the
root Budget, pauses the Run and keeps that outcome as the parent's pending input with
actual 7 and the finish payload.

`completion_by_its_finish_record`: a root finish held for Approval, settled by its
correlated outcome and named as the source of another root finish, completes the
Run: the owner records `:completed` (reason `"engine"`) and `result/3` gives the
held finish's action. `losing_cancel_keeps_the_work`, through the public
`control/4`: the outcome of a Resource open, which the control's `current/1` reads
first, makes the root ask over request cap 1; the request-cap stop wins
(`out_of_budget`, reason `"request_cap"`), the cancel records no cancel, and the
retained local work `slow` keeps running, its task alive, and settles `completed`.
An input that settles a running local work in its expiry pass cancels its task, with
or without `cancel_work: true` in its context (ELZ-496, `expiry_cancels`), and one that
holds `cancel_work: true` and settles nothing leaves the task running
(`context_never_cancels`).

`first_stop_wins`, in v1 and v2: a completion pending after a crash at the owner
command while local work runs is recorded by the owner (`:completed`, naming the
retried row; `result/3` gives the completion) after a restart past the Run deadline
whose recorded loss makes the lifecycle ask for `out_of_time`, and from the crashed
state the fold of a wake past the deadline, a cancel and a wake at the request cap each
keeps it with no charge stop or cancel record (the local work still runs after the
cancel and the wake at the cap); a cancel that settled running local work in its own
step stays pending through the fold of a wake past the deadline and a wake at the
request cap with no charge stop, and the restart past the deadline records
`:cancelled`. `losing_request_leaves_no_trace`: with `:completed`, `:cancelled` and
`:failed` pending after a crash at the owner command (local work `slow` running, closed
by a pending cancel; asks `ask` and `pay` waiting), each of a wake past the Run
deadline, a cancel, an answer of `pay` whose actual 5 spends the Budget of 5 and a wake
at the request cap is journaled as the engine journals an input. The restart completes
the owner with the pending stop and its own reason (`"engine"`, `"pattern"` for a
failure), the end of the Run settles `slow`, `ask` and `pay` with no charge stop, and
the step kept the stop, its completion and its cancel record and closed no local work.

On the revision at commit 735214f8 (the round before the bounded charges), temporary
edits were negative controls, all 45 run in one batch against this file and
`test/elzoo/run_engine_read_failure_test.exs` (100 tests), the engine restored byte for
byte after each (checked with `cmp`); each made the named tests fail (that batch's
results, not evidence for this revision):
admission with no room for the mark (11: the wake and the cancel after the Run view of a
200-byte Attempt, the cursor decision, the opened Resource's entry, both configuration
tests, both ask tests, the nested start at request cap 1 and three `cursor_transition`
tests; the groups `wake_without_room_is_not_given`, `the_switch_is_one_place` and
`each_kind_without_a_slot` of `test/elzoo/run_engine_test.exs` fail too); a mark
added whether or not the state passes the bound (2: the step at the bound raises after
its input, and by the fold alone the cancel at the Run deadline with one byte less than
its 468 fails the bound); a mark of another Attempt or another stop counted as a mark
(1: the rollback-then-retake stop is delivered with two Attempts); a history read that
checks only the mark's presence (1: the changed mark reads); the close before ELZ-215
taken by the earlier fold (3: v1 and v2, and the host's own cancel); a terminal Run view
replayed only while a stop is pending (1: the host's own cancel); a stop without a
matching mark delivered in a Run with two Attempts (8: every two-Attempt refusal); an
outbox offer that drains without the Unit check (1: the engine halts
`:delivery_unknown`, not `:stop_origin_unknown`); a replacement Unit that records the
loss of local work before it takes the owner's Run view (1); the cancel intent read
from a caller's context (1); the drop of only a pending failure at a change of Attempt
(24); the owner command at the owner's current Attempt (14: every stale-answer test);
`install_lifecycle/3` replacing a pending stop other than a failure (14); a losing wake
at the request cap that stops the charge (6); the owner's `:completed` taken from the
source slot's kind (1); a cancel control that cancels the task of every running local
work (1); a replay under the current fold only (4) and a v2 validation under the
current fold only (4); the stop facts compared, with `==` in v2, in place of the whole
state with `===` (4); a Resource cursor record committed with no check (6: the opened
Resource's entry and five `cursor_transition` tests); each time bound removed, at an
input's context deadline, the clock at an input and a control's times (2 each: the
`bounded_times` refusal test and the test with the owner's revision not taken), the
`run_deadline` start option (2: the refusal test and the restart of a journal started
with 2^63), and at a later Run view and the Run view at the start (1 each); a
configuration admitted without the room (2: the fresh and the rollover configuration);
an action's admission that checks the room only for a child's first finish (2: both
ask tests); the times checked after `current/1` (2: the test with the owner's revision
not taken and the clock test); an outside event's clock above 2^63 - 1 taken as
`:source_unavailable` (1); a binding deadline above 2^63 - 1 admitted (1); the cursor
check sizing the cursor map alone (4: four `cursor_transition` tests); the v1 check of
a new mark skipped (1: the cancel changed to `out_of_time`); a Run view at the largest
revision refused at the start (1: the wake and the cancel at the largest revision and
deadlines); the cursor record committed with no second check (1: the entry refused
before its cursor record); an input that reads the clock again for its record (1: the
clock test); a cursor check that admits a transition whose projection fails (1); a
wait listed under the action ID taken to leave nothing to count (1: the ask with a
shorter wait listed); a room of 693 bytes (4: both configuration tests and both ask
tests); a nested start admitted by the state after its step alone (1: the nested start
at request cap 1); admission that leaves out the charges that nested parents take
after their children (1: the child's last Resource charge after a change of Attempt);
a verified answer's actual admitted with no check (1: the answer of about 32 KiB); a
fresh v2 outside event that reads the clock again when it is delivered (1: the
one-sample test); a control that does not give a stored halt first (1: the binding
deadline of 2^63); and a control's clock sample `nil` taken as a time (1: the cancel
whose sample is `nil`). Listed finite scenarios, not a proof.

On the revision before the bound counted a child's finish that waits for Approval
(commit 7aea5934), 52 temporary edits (the 45 above, ported to its engine by applying
their diffs, three of them rebuilt by hand where the code moved, and seven more: the
retained parent record not counted, the no-growth exemption for a cursor with a Budget
command, the room demanded in full of a step that sets a stop, no unmarked stop on a
state recorded without the room, the dropped-pending-input check removed, no check of
an answer while paused, and no per-slot bound on the deferred charges) were run in one
batch against the same two files (107 tests), each copied over the engine and the
engine restored and checked with `cmp` after each. 48 made named tests fail. Two (the
retained parent record not counted, and the answer's check always passing) failed to
compile in that batch, which shows nothing; corrected so they compile, in a second run
(109 tests) they made named tests fail (the paused v1 parent; four answer tests). One
(the room demanded in full of a step that sets a stop) failed no test in the batch; the
test of a Budget-spending answer whose step and mark take part of the room was added and
it fails in the second run. One (a nested start admitted by the state after its step
alone) failed no test in any run: with it the byte-by-byte nested start test also
passes, because that test finds its own least admitted padding (measured 68,772 bytes
with the edit and 68,815 on that revision, 43 bytes apart, values of that fixture, not
a policy) and at every padding it admits the stop is marked. The outcome differs: at a
fixed padding in that band the edit admits the nested start and marks its stop where
that revision refuses it `record_size`. No test asserts the outcome at a fixed padding
there, so the tests do not detect that edit (a limit of these tests). So 51 of the 52
edits made named tests fail across the two runs, not in one run. That inventory was not
run on a later revision as such. At commit 815d4362 one temporary edit, the bound counting only the
finish that a child keeps (not one that waits for Approval), was made in place and made
the test of the 60,000-byte finish fail (its 40,000-byte actual applied, before the
Approval); the engine was restored byte for byte and the test passed again. On the engine
of commit 350340f7 (the engine of 8323c705) three temporary edits, each made in place and
the engine restored byte for byte after it, made named tests fail: the retained parent
record counted for every open parent, also one whose child has no finish (two of the
four admission tests of `test/elzoo/run_engine_test.exs` run with it: the nested starts
refused out of order and the root's state that can grow, a refused later start
admitted), the retained record never counted (the paused v1 parent with a 70 KiB actual
and the 60,000-byte finish waiting for Approval), and a stop-setting step that keeps none
of the room after its mark (the nested start at request cap 1: 38 bytes left after the
mark, not 227). Those are results of the revisions named, not of this one. Listed finite
scenarios, not a proof.

`test/elzoo/run_engine_deadlines_test.exs` exercises `deadlines/1` in four groups
on disposable PostgreSQL, each read checked against the `phase` of `status/1`.
`deadlines_follow_the_lifecycle`: a new Run reads the start option and no pause
deadline; a `pause` control gives its `pause_deadline`, a second `pause` keeps
it, and a later `continue` gives its new Run deadline and no pause deadline; an
internal pause under `budget_rule: :pause` (the first excess at request cap 1, in
the step of a local-work outcome) gives the `pause_deadline` that the context
callback gave for that outcome record, not the start input's; a `continue` with
another Run deadline that is applied while an exhausted monetary Budget keeps the
Run paused leaves the read at the old Run deadline and the pause deadline.
`deadlines_after_restart`: after a `continue`, and separately after an internal
pause, a restart of the engine and its Unit on the same journal with the original
start options reads the committed values, also with the context callback since
changed. `deadlines_at_the_end`: a wake at the Run deadline that a `continue` set
(not the start option), and a wake at the pause deadline of a paused Run, end the
Run `:out_of_time`; the read keeps the Run deadline and gives no pause deadline.
`deadlines_wait_for_the_engine`: a read queued while the gate of an input blocks
has no reply 5,500 ms after it is queued and then gives the `:waiting` phase of
the committed input, equal to `status/1`. Four temporary negative controls each
made named tests fail and were reverted: the start option read instead of the
committed Run deadline, the pause deadline read in every phase, the pause deadline
read from a new context sample, and the 5,000 ms default call limit. Listed
finite scenarios, not a proof.

`test/elzoo/run_engine_read_failure_test.exs` exercises journal lookups that
cannot read the whole history on disposable PostgreSQL, through a Store that
only the engine reads through and that replaces one scan read on request (the
Unit writes through the plain Store): `read_fault_store` (each fault gives, for
one read, `{:error, :unavailable}`, `{:error, :malformed}` from a gap reply,
`{:error, {:pruned, 1}}` or a page whose head has low-water 1),
`input_lookup_fails` (for each fault `input/4` returns `{:error, :unavailable}`,
the journal gains only the Run view that `current/1` committed before the
lookup, the engine runs with `reconciliation: nil`, and the same input then
applies), `control_lookup_fails` (for each fault pause, continue and cancel each
return `{:error, :unavailable}` with the journal unchanged, and each applies when
sent again), `cancel_halts_after_commit` (for each fault the cancel commits,
the read of the winner of the next Run view in its drain fails, the control
returns `{:error, :cancel_unknown}`, the cancel record stays and the engine is
halted `:unavailable`), `local_work_delivery_halts` (for each fault a v2
local-work outcome whose fenced lookup reads and whose Run-view winner read in
`current/1` fails leaves the engine halted `:unavailable` with the outcome not
committed), `local_work_delivery_without_halt` (a v2 local-work outcome
delivered after the Unit was stopped: its `current/1` recovers a replacement
Unit, keeps the running local work that the engine holds (no `local_restart`) and
ends at a `wait_event` whose source head fails, with no halt; the outcome is kept,
not committed, and the next input resumes that recovery first and is not
committed), `fresh_event_lookup_fails`
(the v2 source read arms the fault, so it meets the lookup after the read: for
each fault the outside event returns
`{:error, :unavailable}`, the journal gains only the Run view that `current/1`
committed after the read and there is no halt; then the event commits, the
winner read in its drain fails, and the same reply comes with the halt
`:unavailable`, after which a paired replay is `{:ok, :unchanged}`, a changed
one `{:error, :input_id_conflict}`, the halt stays and the source is not read
again), `settled_retry_lookup_fails` (a refused outcome sent again after
its slot settled and its request left the state: the lookup of its ID reads, the
lookup of its admission fails, and the retry returns `{:error, :unavailable}`
for each fault with the journal unchanged; then the same retry on the same
engine is `{:ok, :duplicate}`), `winner_read_fails` (the ID of the engine's next
Run view already holds another Run view: a failed read of the winner halts with
`:unavailable` for each fault, also at the next call, and writes nothing; read,
the winner is taken and the input applies) and `winner_contradicts` (the whole
page and head that the Store gave just before the winner was committed, a
protocol input under the Run view's ID, a gate record naming another request
and an admission naming another occurrence each halt with `:integrity_failure`),
and `unfinished_replacement_recovery` (ELZ-434: for both the v2 ready
`wait_event` source-head fault across `input/4`, `control/4`, the v2
outside-event path with `ReadFaultStore` exposing `:fold`, and
`accept_local_work_input/3`, and the v1 pending resource `pause_deadline` fault
across `input/4`, `control/4`, and v1 `:durable_unit_input` delivery, a
non-halting replacement recovery failure commits no record for the failed call's
own ID and records the unfinished recovery stage, and clearing the fault and
sending the next call resumes and finishes recovery before committing the next
call's input without repeating recovery records; a pending `%Outbox.Item{}`
delivered between the failed recovery and the next call or hitting a replacement
recovery failure resumes recovery first without halting `:delivery_unknown` and
keeps the live replacement PID; a `local_work` task started by the replacement
Unit settles by its actual outcome both when completing after recovery and when
arriving while the fault persists; a same-Unit non-halting failure after a
committed Run view keeps `status/1` showing the committed view, and a halt in
the same position shows the halt).
Temporary edits are negative controls: the bare match restored (seven tests
fail: the engine process exits, or the local-work delivery leaves no halt), the
control error left to the existing else clause (`{:error, :invalid_control}`),
the cancel error left to `:cancel_unknown` (`control_lookup_fails` fails), the
cancel's `halted: nil` guard removed (`cancel_halts_after_commit` gets
`{:error, :unavailable}`), the halted state of a local-work delivery dropped
(`local_work_delivery_halts` sees no halt), the unfinished-recovery marker
dropped (seven tests fail, ELZ-482: `local_work_delivery_without_halt` sees the
held work settled, four `unfinished_replacement_recovery` tests commit the call's
own input before the recovery (the four-caller, outbox-between, outbox-item and
replacement-started tests), and the two kept-outcome tests find no kept outcome), `recover_local/1` run again on the live replacement with
the held-work guard of ELZ-482 removed (seven tests fail: the held local work is
settled `local_restart`; with the guard kept, running `recover_local/1` again no
longer fails any test, since the engine holds the replacement-started task), the
pre-call state restored on a replacement failure in `with_current_unit/2` (three
tests fail: the outbox-item case observes the restored stopped PID, and in the
replacement-started `local_work` test and the buffered-result test the task,
whose ref the restored state does not hold, is settled `local_restart`), the pre-call
state restored on a same-Unit failure (the same-Unit test fails: `status/1`
shows the previous view), the failed admission read taken as
no admission, in its lookup or in the recheck (`{:error, :input_id_conflict}`),
a failed winner read taken as `:integrity_failure`, and a page whose head has
low-water above zero taken as whole (seven tests fail: the `:low_water` case
applies, is a duplicate, or leaves no halt). Listed finite scenarios, not a proof.

`test/elzoo/run_engine_test.exs` exercises renewals of the Run owner (ELZ-429) on
disposable PostgreSQL. A second test of
`retained_slot_closes_after_its_deadline (one step)` renews the owner through
`RunApprovalRelease.renew/2` before the child's result at 15,000 ms: the parent
gets the child amount 5 in the same step, the child Budget commits 5, no
`:nested_actual` and no outcome record is written, and the result's own record is
the one record that the input adds. The group `renewal_is_not_a_transition` has seven
tests. `several renewals between the commands of a live Run`: an ASK tool call and a
finish that names it, with two renewals after the start, the request, the consent
and the result, give the journal (record kinds, occurrences, actuals, times and
phases) of the same Run without renewals and the same kinds of owner Run records in
the same order (not equal records: the terminal record holds its completion
revision, which the renewals move); every `:run_view` follows an owner record that
is not a renewal, and the Run is completed.
`an Approval request and its evidence among renewals`: the request, with the intent
that the dispatch path binds, gets one `:run_view` at the engine's next read after
the renewals, the evidence one at its own revision right after the command, a wake
after renewals alone none, and the journal and views equal those without renewals
but for the revision read. `a release and a re-claim`: after renewals, a released
and re-claimed lease and a new owner, the reopened engine journals one `:run_view`
at the claim revision with unchanged facts, and a later wake none.
`a replacement owner after renewals`: the replacement on the renewed token reports
the revision of the last Run record before the renewals as `renewed_since`, the
reopened engine adds no row, the replacement refuses `conflict` to commands that
name the revision before the renewals or between them, and the engine's consent
applies on a freshly read revision with its `:run_view` at the evidence revision.
`a new Attempt after renewals` and `an outcome after renewals`: a `begin_attempt` or
a completion on the owner between renewals is journaled at the next wake, with the
slots, Budgets and journal of the same change without renewals (the dispatched tool
call `unknown`, no actual, its reservation held). `an owner view without
renewed_since`: through a test owner whose `status/2` replies lack the field, a
renewal before the child's result of the one-step case gives, as before ELZ-429, a
`:run_view` at the renewed revision that closes the parent, then the result's record
and a `:nested_actual` record (parent actual 5); after one more renewal a restart of
the engine against the owner itself replays that journal to an equal state with no
new row, and a wake then adds only its own record. Four temporary negative controls
each made named tests fail and were reverted: a `:run_view` committed for a
renewal-only change (the one-step test with a renewal fails: a `nested_actual`
record is written; so do the group's tests of several renewals, of the Approval
request and evidence, of the replacement owner and of the owner view without
`renewed_since`, at its restart), the owner's `renewed_since` set from its startup
floor (the replacement test fails: the reopened engine commits a record, before its
owner-status check), `renewed_since` counted from Run records only (the release test
fails: no `:run_view` after recovery, before its owner-status check) and the
suppression without its boundary check (the document publication test, both
one-step tests and every test of the group but the one without `renewed_since`
fail). Listed finite scenarios, not a proof.

## Changes

- ELZ-416 (2026-11-26): the README names the current platform pins, Elixir
  1.20.5 and OTP 29.1.3 (before 1.20.4 and 29.1.2). No code or API change.
- ELZ-420 (2026-11-26): breaking. A root `finish` whose payload names no action
  (`"action_id": null`, no `action_id` key, or a payload that is not an object)
  ends the Run `:failed` after its checks, where it was refused
  `completion_evidence` and the Run stayed open (and a payload that is not an
  object stopped the engine process). Its `:finish` record has no source and
  settles the finish slot `completed` with the finish's own schema and payload at
  actual 0; the engine appends a completion evidence row naming the finish and its
  Attempt and completes the Run owner `:failed` for that Attempt with reason
  `"pattern"`; a lifecycle stop asked for while the failure is pending (the Run
  deadline, also at a restart, a cancel or a Budget stop) does not replace it, and
  a change of Attempt before the owner records it drops the failure, so a new
  Attempt is never failed by an older finish. `result/3` for an
  owner `:failed` now reads the history: `{:failed, record}` (the keys of the
  completed record, the finish payload) for this Run's root failure,
  `{:terminal, :failed}` for a verified history without one, and a bounded error
  where the history cannot show which, where it gave `{:terminal, :failed}` with
  no read before. A host that began an Attempt directly on the owner, bypassing
  the engine, and then failed the Run reads `{:error, :history}` instead of
  `{:terminal, :failed}` until the engine takes that Attempt. A root finish that
  names an action, a nested finish, and `:cancelled`, `:out_of_budget` and
  `:out_of_time` are unchanged. How to move: a pattern ends its Run as failed with
  a finish that names no action, with no host cancel; a caller of `result/3`
  matches `{:failed, record}`; a host that fails the owner itself sends the engine
  an input of the current Attempt first. Recorded journals replay as recorded.
- ELZ-434 (2026-11-29): breaking. When replacement recovery in `current/1` or
  `current_unit/1` fails without a halt (for example `{:error, :source_unavailable}`
  on a ready `wait_event` or `{:error, :pause_deadline_required}` on a pending
  resource input), the engine now keeps the live replacement Unit PID, every
  recovery record committed so far, and an unfinished-recovery marker instead of
  keeping a finished-looking replacement state or restoring the stopped pre-call
  PID in `accept_local_work_input/3` / `with_current_unit/2`. While recovery is
  unfinished, every path that would take input or drain (`input/4`, `control/4`,
  v1 and v2 local-work delivery, v2 `outside_event`, and `%Outbox.Item{}`)
  resumes the unfinished recovery steps before committing its own input or
  acking, without re-running `recover_local/1` or `recover_intents/1` against
  the live replacement; a `local_work` outcome arriving while recovery is still
  unfinished is held and delivered by its actual outcome once recovery finishes.
  Same-Unit non-halting failures keep the returned state (`sync_run/1` views
  stay visible in `status/1`), and halts stay in `status/1`. What breaks: after
  a replacement recovery fails without a halt, the next `input/4`, `control/4`,
  or outside event no longer commits its own input first; it returns the
  recovery's error again (for example `{:error, :source_unavailable}` or
  `{:error, :pause_deadline_required}`) until the fault clears, where it used to
  proceed with the recovery unfinished (and `accept_local_work_input/3` /
  `with_current_unit/2` no longer restore the stopped pre-call Unit PID). How
  to move: no host action; the failed call wrote no record for its ID, so the
  caller sends the same ID again later, and the engine finishes the recovery
  before it takes the input. A `local_work` outcome that arrives meanwhile is
  kept, not dropped, and delivered once recovery finishes. After a halt the
  reply is unchanged and `status/1` shows the halt. No stored format or
  fingerprint changes; recorded journals replay as recorded.
- ELZ-433 (2026-11-27): breaking. A journal lookup of the engine that cannot read
  the whole history (an unavailable or malformed read, a pruned history, or a page
  whose head has low-water above zero) no longer stops the engine process with a
  match error in the middle of a call. When it is the lookup of the ID of an
  input or control, or of the admission of a settled occurrence whose outcome is
  sent again, `input/4` and `control/4` return `{:error, :unavailable}` (control
  never `:invalid_control` or `:cancel_unknown` for it), the failed call adds no
  record and the engine goes on; when it is the read of the winner after the Unit
  refuses an internal record with `:input_id_conflict`, the engine halts with
  `:unavailable`. A complete scan with no winner still halts with
  `:integrity_failure`. A v2 local-work outcome whose delivery meets a halt in
  `current/1` is not committed and now leaves the engine halted, where the halt
  was dropped before. A v2 outside event can now return `{:error, :unavailable}`
  (its lookup after the source read). How to move: a caller that gets
  `{:error, :unavailable}` reads `reconciliation` in `status/1`: `nil` means the
  failed call added no new record for the submitted ID (an earlier record of the ID stays), and the caller
  sends the same ID again later, never another, as after an exit of the call;
  `:unavailable` is a storage halt, and the host restarts the engine. No stored
  format changes; recorded journals replay as recorded.
- ELZ-423 (2026-11-27): a new read, `deadlines/1`, gives the committed Run
  deadline and, while paused, the committed pause deadline with the phase of
  `status/1`, in one call to the engine process with the same 60,000 ms limit, from
  the recovered state after a restart. Not breaking: `status/1`, the control
  state, the journal format and the fingerprint are unchanged, so recorded
  journals replay as recorded and no move is needed.
- ELZ-429 (2026-11-27): breaking for a host that renews the Run owner through
  `RunApprovalRelease.renew/2` (ELZ-422). The engine took every change of the
  owner's revision as a Run transition, so a renewal added a `:run_view` record whose
  fold settled what was due at its time: a retained parent past its deadline closed
  before a child's result was folded, and a separate `:nested_actual` record
  followed. Now it reads the owner's new `renewed_since` and commits no record when
  only renewals came after its recorded revision (Run views); every other change is
  journaled as before, as is every change when the owner view has no
  `renewed_since`. Histories without renewals keep their journal, transcripts,
  results, frozen fixtures and cold-recovery results; the control state, the journal
  format and the fingerprint are unchanged, and journals recorded before, with their
  `:run_view` records of renewals, replay as recorded. How to move: nothing for a
  host that does not renew; a host that renews takes `workflow/run-approval-release`
  with `renewed_since` (ELZ-429) and expects no `:run_view` record, and nothing that
  its fold settled, for an interval of renewals alone.
- ELZ-430 (2026-11-27): breaking. Every pending stop is bound to the Attempt that
  produced it, as ELZ-420 bound a root failure. The owner's `complete` command of every
  stop now names the engine's recorded Attempt, where it named the owner's current
  Attempt, read just before the command; the `:completed` evidence row already named
  the engine's recorded Attempt. Before, an Attempt that a host began after that read
  left the command naming the older one: the owner answered it `stale` (it checks the
  Attempt before the revision), and the engine halted `terminal_commit_pending` for
  every stop but a failure. An Attempt begun before that read, or while the engine was
  down, was ended by the older stop with no run of it: a lifecycle stop at the next
  command; a completion once a restart had taken the new Attempt's Run view, with the
  older Attempt's source, which `result/3` could refuse `completion_mismatch` (before
  such a restart the owner refused the older Attempt's evidence row and the engine
  halted). Now the owner's answer `stale` makes the engine take the new Run view, and a
  change of Attempt before the owner records the stop drops it, with the completion and
  the closed generation of a finish and the cancel record of the Attempt that is left,
  where only a failure was dropped. This fold records the stop's mark, the control key
  `stop_attempt` with the value `{attempt_id, stop}`, set with the stop and removed
  with it; a mark counts only when its value is the recorded Attempt and the pending
  stop. Admission keeps room for it: while no stop is pending before the step, every
  check that admits growth (a configuration, fresh or at a rollover, and an action's
  admission with its Budget reservation included; a nested start whose child's first
  request asks for a stop; a Resource cursor transition sized whole, with the Budget
  settlement and the slot actual of its entry) admits it only when 695 bytes of the
  control bound stay free (a cancel's growth at the Run deadline with its mark, a change
  to a longer Attempt ID, the encodings of the Run revision, the pause deadline and the
  Run deadline, and the lifecycle phase, each at its largest), counting the wait that an
  admitted model call, tool call or ask lists later and the charge that a nested child's
  committed amount gives its parent later (with the sweep of that Budget step), so the
  step that sets a stop marks it and never fails the bound after its input commits;
  every record that settles a slot at a positive actual, or whose step leaves the Run
  paused (an input, a Resource entry's input, an outcome that the engine gives itself,
  a `local_restart` loss included), is written only when the state that step writes and
  every later parent charge fit with the room (an upper bound that counts no release; a
  step that sets a stop takes only its stop and mark from the room, leaves free what of
  the 227 bytes that no check admits the state can still take, and leaves the room once
  a change of Attempt drops its stop, and a state that lacks the room for such a step,
  which only an earlier revision records, takes it unmarked when it fits), and only when
  a step that leaves the Run paused keeps the input for continue where the slot can
  still give it (else `input/4` gives `{:error, :record_size}`, a local work's outcome
  is dropped, a Resource entry stays unconsumed, and an outcome or loss of the engine
  is left for a later drain, each with no record appended; a Run view that the call
  journaled before the check stays); every ingress refusal of `input/4` after it has
  reconciled (`current/1`), a size, an ID conflict or room, replies with that refusal and
  drains what that reconciliation committed (a halt in that drain is shown by `status/1`,
  an exit halts `:delivery_unknown`); a kept loss is given again one per drain round after
  a pending stop and the retained inputs and held reports; in the fold, an input of
  another Run is late before any settlement or size check (`input/4` validates its time,
  ID, schema and correlation first);
  the engine refuses a time or a Run revision above 2^63 - 1 where it enters (a start
  option, a control, an input's context, a clock sample, a Run view), before any write
  that reconciles the owner's Run view, and reads one clock sample for an input, a
  pause, a continue, a cancel or a fresh v2 outside event, before that reconciliation
  (a control whose sample is `nil` or not a time is `{:error, :invalid_control}`), and an
  action binding whose facts give a deadline above it halts the engine
  `:integrity_failure` before its admission commits; a halted engine answers a control
  with its stored halt before it checks the control. A
  start, and a replacement Unit, decide a pending stop before any
  engine write from the owner's committed Run view: a view that is terminal or has
  begun an Attempt after the engine's recorded one is taken (its fold ends the Run or
  drops the stop); else a marked stop, and an unmarked one in a Run whose owner has
  only ever had the recorded Attempt, is delivered as committed (no journal, clock,
  Budget or cap is read), and any other gives `{:error, :stop_origin_unknown}` with no
  engine write and no owner command; a stop that cannot be delivered (a completion
  without its completion slot) gives `{:error, :integrity_failure}`. Every path that
  can drain, an outbox offer included, checks the engine's Unit first, and a
  replacement Unit is recovered in the order of a start. The owner's `:completed` or
  `:failed` comes from the stop's `:finish` record. The first pending stop wins: a
  later lifecycle stop (the Run deadline, also at a restart past it, a cancel, a
  Budget or request-cap stop) no longer replaces a pending completion or lifecycle
  stop, and leaves no trace (no charge stop, cancel record, closed local work or
  cancelled task), so the pending stop
  decides the owner's reason and what the end of the Run closes. A read of the
  history (the read of a `completed` or `failed` Run, `event_waits/3`,
  `transcript/3`) now replays, also in v1, every record that changes the pending
  stop, its mark, its completion or the Attempt and every Run view that ends the Run
  or changes the Attempt while a stop is pending, and gives `{:error, :history}`
  unless the replay gives exactly (`===`) the recorded state under this fold or the
  fold before ELZ-430 (a root failure's step too); the mark of every step must be one
  that either fold leaves, and a mark that a step adds or changes must agree with that
  step's own record (v1 compares the close markers of its projection under either fold;
  v2 compares them at every step). Every terminal
  Run view is now replayed so, with or without a pending stop, in v1 and v2: its close as
  revisions before ELZ-215 recorded it (the running local work closed, a waiting ask left
  open) is `{:error, :history}`. A completion that the earlier fold kept
  through a `:pause` wake at the request cap that stopped the charge is delivered as
  committed, with reason `"request_cap"`. Stored format: a journal that this revision
  writes holds the mark in each recorded state while a stop is pending; a state with no
  stop pending never holds it, and the record kinds and the fingerprint are unchanged.
  Apart from the mark, a Run with no stale pending stop and no later lifecycle request
  against a pending one records what the earlier revision recorded as long as it stays
  outside the room and no loss is recovered behind a held report or retained input, and
  a history already recorded keeps its records; where a call
  journals a Run view with a moving clock, the time of its input (or control) can now be
  earlier than that Run view's, as it is sampled before the reconciliation; a recovered
  loss is now given after an eligible held report or retained input, kept losses one per
  drain round, and a refusal after `current/1` drains what it committed in that call,
  which changes the inputs of a new execution with any room. The mark proves
  only a different final stop or Attempt (a replacement by the same stop in the same
  Attempt still matches it). The cold-recovery capture of a completed Run is taken again
  for that key alone (with the key removed, its rows give the capture before). What
  breaks: in a new Run within the room, work that the earlier revision admitted within
  695 bytes of the control bound is now refused: a configuration whose state leaves less
  (a long Budget ID, for one) fails the start with `{:error, :record_size}` and no
  write, and a request, an action's admission (counting an ask's later wait and a
  child's later charge to its parent), a nested start or finish, a pattern input, a
  retained or held input was refused `record_size`. ELZ-575 defers a fresh event
  activation for room as described under native v2 above. An input whose
  actual's growth would cut into the room gives `{:error, :record_size}` (a local work's
  outcome is dropped) with no record of it appended and its slot stays open (a paused
  slot keeps its 4,096-byte reserve, so it takes a smaller actual), and a Budget stop's
  answer is taken only where its state, once a change of Attempt drops the stop, keeps
  the room; a paused Run's Resource entry or recovered `local_restart` loss that the
  step could not keep for continue waits for room or for continue; a Resource entry
  whose cursor transition would cut into the room, or whose projected transition fails,
  stays unconsumed, and a slot that waits on that Resource stays open past its own
  deadline while its Attempt and the Run stay open and no applied settlement of its own
  has committed (an entry's inputs commit one by one before its cursor record, so a slot
  can be settled with the cursor unmoved); a change of Attempt settles a sent slot
  `unknown` with its Budget held, which a later cursor can still settle; a stop settles
  it unless the request-cap stop retains it, as before); a `run_deadline` start option,
  a control or context deadline, a clock sample or a Run view revision above 2^63 - 1
  is refused, a binding deadline above it halts the engine (keep times within
  2^63 - 1), and a Run that the earlier revision started with a `run_deadline` above
  2^63 - 1 fails its restart with no write; a pre-ELZ-215 terminal close no longer
  reads; and the
  rollback cut, a Need: no earlier revision runs on a journal that this revision
  wrote. In a fresh VM of the earlier revision the mark's key is not an existing atom,
  and the safe decoder of its Unit refuses the first row or snapshot that holds a mark,
  so its Unit does not open; in a VM where the atom exists it can run and can deliver
  a stale stop, and a stop that it replaces or keeps no longer matches its mark
  ("Limits of the stop bound to its Attempt" lists the steps that its reader cannot
  read). How to move: this revision reads journals in the earlier format as recorded
  and decides an unmarked stop at the start; a terminal or newer owner view is taken
  automatically, and the host acts only after an actual
  `{:error, :stop_origin_unknown}` (a Run with more than one Attempt whose pending stop
  has no matching mark): it ends the Run or begins a new Attempt on the owner, then
  starts the engine again. A host whose Runs work near the control bound keeps 695
  bytes less for their requests, states and inputs (and a child's committed amount
  again for its parent), and for its configuration (a shorter Budget ID); an input
  refused `record_size` for its actual is sent again under the same ID once the state
  has room, or its slot settles with no actual at its deadline. Keep every time, the
  deadlines that bindings give included,
  within 2^63 - 1, and finish a Run that the earlier revision started with a
  `run_deadline` above it on that revision before taking this one. Steps with the close
  before ELZ-215 come only from revisions before ELZ-215, all before the release commit:
  read the retained history of such a Run with the revision that wrote it before taking
  this one.

- ELZ-450 (2026-11-30): additive, non-breaking. Added cold read entrypoints
  `Elzoo.RunEngine.read_result/3` and `Elzoo.RunEngine.read_transcript/3`
  reading directly from the Unit store (`:store`, `:identity`) and
  `RunApprovalRelease` store (`:run_store`, `:run_stream`) without starting a
  `RunEngine` GenServer, `DurableUnit`, or `RunApprovalRelease` process,
  without claiming a `Lease`, and without mutating any store. Enforces exact
  parity with live `result/3` and `transcript/3` on scope, limits,
  `reader_unconfigured`, payload/read bounds, retained-history checks,
  `owner_snapshot` rechecks, and error taxonomy, returning `{:error, :not_found}`
  when the Run stream or Run record is absent, and `{:error, :invalid_options}`
  for malformed, duplicate, or unknown option keys. Live `result/3` and
  `transcript/3` are unchanged. What breaks: nothing. How to move: callers may
  use `read_result/3` and `read_transcript/3` directly on persisted stores.
- ELZ-482 (2026-12-02): breaking (an output changes). A replacement Unit no
  longer settles running local work that the engine holds as
  `failed`/`local_restart`: the engine keeps its AsyncWork tasks and the
  local-work outcomes it keeps for delivery across the replacement, that work
  keeps running, and its own outcome (`completed`, or the AsyncWork loss as
  `failed`/`local_lost`) settles the slot. A start of a new engine process
  still records `local_restart` for every running local work. The engine
  forgets a task once its slot settles. Before, the orphaned task kept its
  AsyncWork capacity until its deadline (under `assembly/run-host`, one task,
  so later local work failed `local_unavailable`) and could still have its
  effect after the slot was recorded failed. How to move: nothing for a
  consumer that treats `local_restart` as a loss; a consumer that relied on a
  Unit replacement to end long local work sends a `cancel` control or bounds
  the work by its slot deadline. No stored format changes.
- ELZ-494 (2026-12-02): non-breaking. A cleanup descriptor that the engine
  reads with its entry while the Resource reports `phase: :closed` (the Resource
  closed between the entries read and the phase read, for example by a release
  of a Resource that was never opened) is consumed: no EffectIntent owner, no
  dispatch command, no halt, and the entry's cursor is committed. Such a Run
  halted `:unknown_resource_intent` before; it now continues. `:closing` keeps
  its dispatch, and any other phase still halts `:unknown_resource_intent`. What
  breaks: nothing; no input is newly refused. How to move: nothing.
- ELZ-496 (2026-12-02): breaking (a delivery guarantee changes). Local work that a
  committed record closes, by a change of Attempt, the end of the Run or its expiry
  pass, is cancelled as soon as that record commits; it used to run on to its own
  deadline, and only a `cancel` control cancelled tasks. The closing record is the
  slot's only record, as before, and the killed task's late offer is committed
  classified late and does not settle its own slot again; like every input it carries
  the time at which it was offered, and when its slot's Attempt is still the Run's
  Attempt its expiry pass settles any other wait whose deadline that time has reached
  (the late offer of an Attempt that a change of Attempt closed is an input of a stale
  Attempt and expires nothing). A slot that a request-cap stop retains keeps its
  task. How to move: a consumer whose local work must finish after its Attempt or Run
  ended moves that work out of `local_work`: an external effect into `tool_call` with
  EffectIntent, or the work outside the Run. No stored format changes.
- ELZ-504 (2026-12-04), breaking. The engine now waits up to 60,000 ms for
  each Unit step and its startup snapshot. Exceeding the old 5,000 ms limit
  alone no longer halts the Run or fails startup. Existing callers can keep
  their code and continue to retry an uncertain input with the same ID.
- ELZ-575 (#1068). A fresh v2 event activation that exceeds the hard bound or
  reserved admission room stays ready and later eligible slots can progress.
  An applied or duplicate input can leave the wait deferred. Check `status/1`
  for the slot phase and `event_waits/3` for a committed waiting ticket. An
  eligible ready wait is refused at its deadline, including when a successful
  head read or a definitive approval revalidation refusal returns at or after it.
  A definitive approval refusal before that
  deadline settles the ready event as `approval_refused`; a release still
  waiting does not block later eligible work. A paused ready slot is
  reconsidered when a drain can select it.
- **2026-12-10 (breaking):** Completion evidence rows written to the evidence stream
  and read by `ResultReader` now use canonical OTP-invariant `EZC1` binary framing via
  `Elzoo.EffectIntent.Model.binary/1` and `Elzoo.EffectIntent.Model.decode_term/2`,
  matching `workflow/run-approval-release` and replacing raw ETF. **To move:** write
  and read `"completion"` evidence rows with `Elzoo.EffectIntent.Model`.
- **2026-12-10 (breaking):** Modularized `Elzoo.RunEngine` into six acyclic modules
  (`RunEngine`, `HistoryVersion`, `Capacity`, `Transition`, `ResultReader`,
  `Coordinator`), made `step/2` total across expiry passes under `budget_rule: :pause`,
  pattern crashes, nested budget validation, and post-eviction `:lifecycle` replays
  (recording consumed `id`s in `control.lifecycle_ids` when admission room allows),
  stored deterministic `admitted_at` on resource slots so dispatch retries never suffer
  clock-skew `:id_conflict`, moved uncertain/conflicting `RunResource` dispatch replies
  to `:reconcile` holding Budget reservations instead of settling `refused` with actual
  `0`, made `consume_resource` and `Run.status` failures non-crashing, monitored cached
  `EffectIntent` processes for `:DOWN` eviction, added O(1) `lookup/3` input lookup
  with fallback for unkeyed streams, and batched `ResultReader` pagination up to 64
  records per page. **What breaks:** new journals record `id` on `:lifecycle` inputs,
  `lifecycle_ids` in `control`, `admitted_at` on resource slots, and canonical SHA-256
  `Aggregation.value_digest/1` digests; pre-existing frozen `completed-v1` fixtures and
  callers tracing private functions on `Elzoo.RunEngine` must update to the new module
  layout and stored format. **How to move:** copy all six modules listed in `piece.json`,
  regenerate any frozen record snapshots, and treat `:resource_dispatch_unknown` with a
  `:reconcile` slot as an uncertain dispatch requiring reconciliation rather than a
  zero-cost refusal.
- **2026-12-13:** Hardened Coordinator decoding, scan bounds, and recovery reads:
  - `status/1` and `deadlines/1` now return `{:error, :unavailable}` (without
    crashing or halting the engine) when the Unit is down and
    `Elzoo.Checkpoint.recover/5` fails (previously the engine process crashed).
  - Unkeyed journal scans in `find_input_scan/5` are now bounded to 10,000 pages
    of 1,000 rows (matching `Elzoo.Checkpoint`), require strict sequence
    progress (`last >= from`), and fail closed with `{:error, :unavailable}` on
    undecodable or malformed `"input"` payloads (both keyed and scan paths)
    instead of crashing or looping.
  - `ack/2` now halts cleanly with `:storage_unknown` on an undecodable or
    malformed `%Elzoo.Outbox.Item{}` payload (and `:ack_unknown` if reading
    state fails) instead of crashing the engine process.
  - **To move:** match `{:error, :unavailable}` from `status/1` and
    `deadlines/1` and send the call again.
- **2026-12-14:** Hardened Coordinator state-read, binding, admission, local-work
  loss, and operand handling:
  - Write, recovery, drain, and mailbox paths now handle state-read failures
    when the Unit is down and durable recovery fails instead of crashing the
    Coordinator process: pre-commit `input/4` and `control/4` calls return
    `{:error, :unavailable}` without halting, pre-write failures during
    local-work delivery or flushing preserve the one-shot outcome for the next
    Unit replacement, and post-commit, recovery, and drain paths halt cleanly
    with `:storage_unknown`.
  - `intent/3` now validates `check_binding/2` before looking up the binding
    startup options, halting with `:changed_binding` instead of raising
    `KeyError` when a binding is omitted on restart.
  - Zero-estimate `wait_event` admission now enforces `admits?/1`, denying with
    `"record_size"` instead of exceeding the `@stop_room` invariant.
  - `local_work` `{:lost, reason}` outcomes now preserve `"schema_version" => 1`
    for `@refusal_schema` even when the binding declares a non-`1` result schema
    version.
  - Struct operands passed to `input/4` or `control/4`—and non-map `context`
    values passed to `:begin_attempt` or `:approval_evidence` controls—now
    return `{:error, :invalid_input}` or `{:error, :invalid_control}` before
    calling `Run` instead of crashing on `Access` or accepting a non-map context.
  - **To move:** handle `{:error, :unavailable}` on pre-commit `input/4` and
    `control/4` retries, handle `:storage_unknown` halts during recovery/drain,
    pass plain maps for `:begin_attempt` / `:approval_evidence` control
    `context`, and expect `local_lost` outcomes to carry refusal schema
    version `1`.
- **2026-12-14 (breaking):** `RunEngine.control/4` now validates `id`
  (`1..160` bytes of valid UTF-8 without NUL) right after checking `s.halted`
  and before `control_time/3` or `current/1`, returning `{:error, :invalid_control}`
  with no journal writes. Previously, non-binary `id` values crashed the
  `RunEngine` GenServer (`FunctionClauseError`), invalid binary `id` values
  reached `DurableUnit.step/4` and permanently halted the engine
  (`:invalid_input`), and `:cancel` with a mismatched `attempt_id` silently
  returned `{:ok, :applied}` for an invalid `id`. **To move:** always pass a
  valid `1..160`-byte UTF-8 non-NUL binary `id` to `control/4`.
- **2026-12-15 (breaking, Proposal #1737 / #1751):** Tightened `RunEngine.start_link/1`
  and `Coordinator.init/1` option validation and hardened `EffectIntent` process
  lifecycles:
  - `Coordinator.init/1` now enforces an explicit allowlist and unique keyword
    keys across all start options (rejecting unknown or duplicate keys such as
    duplicate `:tenant`, `:principal`, `:budget_rule`, `:bindings`, `:gate`,
    `:schemas`, `:clock`, or `:context`), validates strictly from the deduplicated
    option map, guards `not is_struct(...)` on all map options (including nested
    binding and schema entries), and rescues unexpected option exceptions into
    `{:stop, :invalid_options_or_recovery}` (`{:error, :invalid_options_or_recovery}`
    from `start_link/1`) before starting a Unit.
  - `RunEngine.start_link/1` (and `Coordinator.init/1`) now reject duplicate
    `:name` keys and boolean `:name` values (`true`/`false`), while continuing to
    accept omitted `:name`, `name: nil`, non-boolean atom names, `{:global, _}`,
    and `{:via, mod, _}` with a non-nil/non-boolean atom module.
  - `RunEngine` now traps exits (`Process.flag(:trap_exit, true)`), keeps started
    `EffectIntent` processes linked and monitored (closing the `start_link` ->
    `unlink` crash window), stops terminal intents (whose `EffectIntent.status/1`
    reports `{:Definite, _, _}`, `{:Confirmed, _}`, `{:Stranded, _}`, or
    `flags.disarmed == true`) when their slot settles or a Resource reports
    `:closed` (keeping non-terminal or unconfirmed-stop intents tracked for later
    sweeps, `fence_unpaired/2`, and `terminate/2`), stops all live intents during
    `fence_unpaired/2` (returning `:stop_unknown` if any stop is unconfirmed),
    and defines `terminate/2` to stop all live intents on standalone shutdown or
    startup failure.
  - **What breaks:** callers passing unknown or duplicate keyword keys, boolean
    `:name` values, or struct maps to `RunEngine.start_link/1` now receive
    `{:error, :invalid_options_or_recovery}`; callers relying on `EffectIntent`
    processes outliving `GenServer.stop(engine)`, `Process.exit(engine, :kill)`,
    unpaired-retry fencing, or terminal slot/Resource retirement will observe
    those intent processes stopped. **How to move:** pass deduplicated allowlisted
    keyword options with plain maps and non-boolean `:name` (or omit/`nil`), and
    do not rely on stopped engines or retired terminal slots keeping `EffectIntent`
    processes alive.
- **2026-12-23:** A protocol version 2 local-work outcome whose delivery lookup
  cannot read the journal (an unavailable, malformed, pruned or low-water read)
  is now kept, once per input ID, in the memory of the engine process, as the
  2026-12-14 entry states for pre-write failures. Previously the engine dropped
  the one-shot outcome. Protocol version 1 is unchanged.
  - **What retries it:** a call or message that reaches the engine's
    reconciliation: an `input/4` or `control/4` that passes its own checks, an
    outbox offer, and a local-work outcome or Unit-delivered input that the
    engine takes from its mailbox. Each looks the kept outcome up again and
    commits it before its own work. A call that is answered before the
    reconciliation retries nothing: one that is refused as invalid, and a
    protocol version 2 `outside_event` whose ID is already recorded (a paired
    replay answers `{:ok, :unchanged}`; an unpaired one fences the Unit).
    `status/1`, `deadlines/1`, `result/3`, `transcript/3` and `event_waits/3`
    do not retry it, and no timer does.
  - **Owner first:** every retry reads the owner's Run view and records a
    changed one before it commits a kept outcome; an outbox offer and a
    Unit-delivered input did not before. An Attempt that the owner began
    before that read closes the old work first, so the kept outcome commits
    as a late one and does not complete the slot. The read is one snapshot,
    not a fence: an Attempt change after it is not seen, and the kept outcome
    can then still complete the old slot. Keeping such a change apart from
    the engine's admission stays the host's duty (Host construction).
  - **Owner not read:** the retry halts the engine and commits nothing of the
    kept outcome. An owner process that is dead, or whose call exits on its
    limit, gives `:ownership_unknown`. An owner that answers anything but a
    Run view (`{:error, :not_found}` for an unknown Run, for one) gives
    `:run_unavailable`. Both are the halts of every call in the same case.
  - **Limit:** the kept outcome survives a Unit replacement but not the engine
    process. A halted engine takes nothing, and a restart of the engine loses
    what it kept: the slot is then recorded as lost (`local_restart`). Until
    one of the retries above reaches the engine, the slot stays running, and
    an Attempt or Run that the owner closes in that time makes the outcome
    late. A retry also commits what it takes before the kept outcome (a
    Resource outcome in `input/4` or `control/4`, the recovery records of a
    replacement Unit); one of these at or past the slot's deadline expires
    the slot first. Finished local work can therefore still end as expired,
    lost or late, without its result.
  - **To move:** copy the updated source; no call, stored format or option
    changes. A host that needs a kept outcome delivered sends the engine an
    input (a `wake`, for one); polling `status/1` is not enough.
- **2026-12-23:** `status/1` and `deadlines/1` now answer the last committed
  state while the Unit is stopped and a checkpoint of its stream exists. The
  recovery read did not take the model out of the version tag that the Unit
  writes around it, so every such read ended in `{:error, :unavailable}` until
  the next `current/1` started a replacement Unit. Both protocol versions were
  affected; a stream without a checkpoint was not. **To move:** copy the
  updated source; `{:error, :unavailable}` remains the answer when the recovery
  read itself fails.
- **2026-12-24:** breaking. `start_link/1` refuses options without
  `evidence: %{writer: writer, stream: stream}` (or with `evidence: nil`) with
  `{:error, :invalid_options_or_recovery}`, before it starts a Unit. Host
  construction always listed `evidence` as a required fact, but the option check
  accepted its absence: such an engine ran until its first `:completed` or
  `:failed` stop and then stopped with a `KeyError` while it built the completion
  evidence row, at every restart again, and the Run owner never recorded the
  outcome. **What breaks:** a start without `evidence` is refused where it was
  accepted. **To move:** pass the evidence Writer and stream, as Host construction
  states; a host that already does sees no change. The cold readers
  (`read_result/3`, `read_transcript/3`) keep their optional `:evidence`.
- **2026-12-24:** the README states the reader's page size as it is since
  2026-12-10 (up to 64 rows per Store page, each row charged after its page is
  read); it still said one row per page. No code or API change.
