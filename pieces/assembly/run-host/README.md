# assembly/run-host

`Elzoo.RunHost` is a supervised host for the `assembly/run-engine` Runs of one node,
for one profile. It owns, once, what each consumer of the engine built for itself:
the Unit directory, the Run owner with its lease, the evidence Writer, AsyncWork, the
EffectIntent startup bindings, the AI text bindings with their outcome route,
recovery with predecessor fencing, deadline wakes, lease renewal and the confirmed
teardown of every per-Run process. Apache-2.0.

## Profile

- Model calls are text-only calls of `integration/ai-text`: the host configures no
  artifact reader, so a request with an image part is refused before an intent
  exists (AI model calls, below). Any `Elzoo.AiText.Provider` implementation may be
  bound in `spec.ai`, including multiple distinct providers in one Run.
- The host owns `model_call` bindings from `spec.ai`. The spec's own `bindings` may
  hold `finish`, `ask_person`, `nested_callable`, `tool_call` and `local_work`: a
  spec with any other kind (a Resource kind, `wait_event`, or its own `model_call`)
  is refused at start with `{:error, :outside_profile}`. The engine runs protocol
  version 1 with no `expiry_reports` or `messages` option.
- Optional `spec[:effect_intent]` supplies additional EffectIntent startup bindings
  (for `tool_call` effects, for example), provisioned with the Run's lease-fenced
  `StoreHost` activation and `task_supervisor` under the Run's group leader.
- The per-Run keep-alive tracks `model_call`, `tool_call` and `local_work` slots in
  `[:ready, :running]`. `AsyncWork` runs with `max_concurrency: 1` (at most one
  concurrent `local_work` task per Run) and routes its completions through the Run's
  worker, which samples the lease before forwarding to the engine and refreshes
  immediately (plus a 200 ms refresh while `local_work` is in flight) so completions
  after a lease takeover do not append to the Unit journal and terminal completions
  reach `on_terminal` promptly. A completion that arrives after the Run is terminal is
  forwarded the same way: it settles local work that a request-cap stop retains, and the
  engine classifies the late offer of a slot that the end of the Run closed as late.
  Limit: the keep-alive and the 200 ms refresh stop at the worker's terminal observation,
  so nothing holds the Unit awake for local work that a request-cap stop retains. Such a
  task can outlive the idle Unit, and its offer can then wake a replacement Unit.
- `control/5` forwards every engine control, `:begin_attempt` and
  `:approval_evidence` included, through lease admission and Attempt refresh.

## Start

`Elzoo.RunHost.start_link(opts)` starts one host; one per node is the intended use.
Required options, with no defaults:

| Option | Value |
| --- | --- |
| `owner_id` | this node's lease owner attribution, 1..200 bytes |
| `max_runs` | positive integer: the reservation table admits a Run from its reservation (in `start_run/3` or `wake/2`) through its confirmed teardown; the Unit DynamicSupervisor has `max_children: max_runs` as a separate ceiling on live Units, and a sleeping Unit keeps its Run's reservation |
| `idle_ms` | the idle sleep of the host's `DynamicUnits` directory, 1..4,294,967,295 |
| `unit_store`, `run_store`, `evidence_store`, `intent_store`, `activation_store` | Store views of one namespace, each with the fold and limits of its owner (below) |
| `lease` | an `Elzoo.Lease` over `run_store`: `clock: :store` on PostgreSQL; on Memory one manual clock and this one backend for the whole host |
| `clock` | the engine's trusted zero-arity Unix-millisecond clock, also the EffectIntent clock (`unix-ms`) |
| `lease_ttl_ms` | 1..86,400,000 |
| `spec` | `fn run_ref -> {:ok, spec} \| {:error, reason} end`, building a Run's spec again from the caller's durable facts |

Optional: `start_timeout_ms` (1..86,400,000, default 60,000: the start deadline of every
Run, Runs), `fencing_proof` (`fn run_ref -> :fenced \| :unproven end`, Recovery),
`on_terminal` (`fn run_ref, outcome -> _ end` or `fn run_ref, outcome, incarnation -> _ end`),
`on_lost` (`fn run_ref, reason -> _ end`), `allow_volatile` (`true` passes EffectIntent's
explicit `allow_volatile: true` for a Memory namespace), `name` (non-boolean atom, or
`nil`/omitted for an unnamed host whose Registries are named after `owner_id`), and
`node_time`, a test
seam (as `Elzoo.Lease`'s `test_hook` is): a loaded module with `now/0` (milliseconds),
`send_after(pid, message, delay_ms)` returning a reference, and `cancel(reference)`. Every
read of node time by the host and every lease timer of the host goes through it (the
Run's lease deadline, the eligibility of readings, the expiry check, the fence, the
renewal and its retry, the pending renewal's reading, a reading task's bound and the
start deadline), and so do the `t0` and `sampled_by` of every lease reading: the host's
reading tasks, the worker's claim and authorization readings, and business admission's.
The retry timers of a teardown or a release, the worker's own timers and the keep-alive
are not lease time and stay on the node's clock. The default wraps
`System.monotonic_time(:millisecond)`, `Process.send_after/3` and
`Process.cancel_timer/2` exactly as before the option: a lease timer's cancel is
asynchronous, and the start deadline's synchronous. `Elzoo.RunHost.lease_reading/5`
takes a reading on a given `node_time` module (`lease_reading/3` uses the default); it
adds to the documented interface (no other arity of `lease_reading` is part of it). A
reading is only meaningful to a host on the same node time: the host does not check which
clock a reading was taken on (Limits), and the public `input/5` and `control/5` accept no
reading from a caller. Anything else, a list
that is not a keyword list, duplicate keyword keys, a boolean (`true`/`false`) or
non-atom `name`, or a missing or out-of-range option is
`{:error, :invalid_options}`. Callback delivery is not durable.

The host starts two Registries (the Unit directory's and one for the engine names: an
engine is the AsyncWork owner of its Run, which takes a Registry name), its
dedicated, initially empty Unit DynamicSupervisor, the `DynamicUnits` directory and a
Task.Supervisor for its renewals, expiry checks, teardowns and callbacks. The
Registries are named after `name`, or after `owner_id` without one, so that a host
restarted under its supervisor takes the same names (two hosts in one VM need distinct
names). When any of these processes exits, the host stops with that reason and, in
its `terminate/2`, stops every process of every Run with its group leader, then its
infrastructure. A host that is killed runs no `terminate/2`. Its exit reaches each
Run's worker through their link. If a tracked child's exit reaches the worker first
and the host is already dead when the worker handles it, OTP ends the worker with
the host's own exit reason. If the host is alive at that decision, the worker ends
with the tracked child's reason `{:shutdown, {:exited, role, reason}}`.
The processes the worker started end with it (or with the host's Registries,
whichever comes first). The Unit supervisor ends with its Units and the task
supervisor with its callbacks. An EffectIntent owner that the engine started unlinked
can outlive the host. The supervisor then starts the subtree again, and each Run
comes back through `wake/2` and its predecessor check (Recovery).

The views: PostgreSQL views share the Repo and prefix (the `integration/sql` tables
of migration version 1), Memory views share one Memory process. A view checks the
kinds, versions and limits of its records; the owners replay with their own folds,
and the engine replays the Unit view with that view's fold to read a sleeping Unit.

| View | Fold and limits |
| --- | --- |
| `unit_store` | `Elzoo.DurableUnit.fold/1` and `limits/1` of the engine's Unit options (`operator: {Elzoo.RunEngine, :step, %{version: 1, control: nil, slots: %{}, requests: %{}}}`, `retention_count`, `max_record_bytes: 16_777_216`, `max_checkpoint_bytes: 33_554_432`) |
| `run_store` | `Elzoo.RunApprovalRelease.fold/0` and `limits/0` |
| `evidence_store` | kind `"completion"`, version 1; `max_record_bytes: 131_072, max_batch_size: 1, max_checkpoint_bytes: 1_048_576` |
| `intent_store` | `Elzoo.EffectIntent.fold/1` of an AI binding module and `Elzoo.EffectIntent.limits/0` (every binding's fold has the same kind and version) |
| `activation_store` | `Elzoo.EffectIntent.StoreHost.fold/0` and `limits/0` |

A Memory process has one fold for all its streams, so for a full Memory host the one
namespace's fold holds the kinds of every owner (`input`, `result`, `run`, the four
lease kinds, `completion`, `intent`, `intent_host`), starts from the Unit fold's
initial value and folds `input` and `result` records with the Unit fold (other records
are kept as bytes; their owners use their own folds), and its limits are the largest
that any owner needs (`max_record_bytes: 16_777_216, max_batch_size: 4,
max_checkpoint_bytes: 33_554_432`). The evidence Writer writes into the namespace where
the Run owner reads evidence, so a completed or failed finish passes the owner's
evidence check.

**Store Need.** Every write of every view is a compare-and-set on its stream head
(the ready `integration/sql` PostgreSQL Store and the Memory Store are), and every
EffectIntent send follows its committed arm (`delivery/effect-intent`). The host
fences processes, not writes: a Store write that a predecessor submitted can still
commit after every process of that predecessor is gone, also after this host's own
confirmed teardown. Whether such a write can still commit is what the caller's
`fencing_proof` attests before an engine starts on an existing journal (Recovery); the
host claims nothing about outstanding writes beyond that attestation.

## The spec

A spec is a map with these required keys (and optional `effect_intent`):

| Key | Value |
| --- | --- |
| `run_id`, `operation_id`, `attempt_id` | the stable Run and operation IDs and the first Attempt, 1..200 bytes |
| `unit` | 1..155 bytes; the Run's streams are `"unit/" <> unit` (the Unit identity and journal), `"run/" <> unit` (the Run owner's stream, the lease key, one per Run) and `"evidence/" <> unit`; with the EffectIntent streams (`"intent/"`, `"intent-host/"`) no two of them can be one stream |
| `provider_refs` | the Run's provider references (`RunApprovalRelease` `create`) |
| `tenant`, `principal` | the engine's trusted tenant and acting principal |
| `pattern`, `schemas`, `gate`, `context`, `budget`, `budget_rule`, `request_cap`, `run_deadline` | the engine's start options of the same names |
| `bindings` | the engine bindings of the profile's other kinds (`finish`, `ask_person`, `nested_callable`, `tool_call`, `local_work`) |
| `ai` | the AI binding descriptors: model_call schema ID to descriptor (AI model calls) |
| `retention` | the result reader's retention, which is also the Unit's `retention_count` |
| `effect_intent` (optional) | non-empty map of 1..200 byte binding keys (no collision with `Map.keys(spec.ai)`) to keyword EffectIntent startup options (valid `Elzoo.EffectIntent.Binding` under `:binding`, no host-owned keys `:store`, `:clock`, `:host`, `:task_supervisor`, `:allow_volatile`); provisioned once at start with the Run's lease-fenced `StoreHost` activation, `intent_store`, `clock`, `task_supervisor` and `allow_volatile` |

## Runs

`start_run(host, run_ref, spec)` reserves a slot (`{:error, :capacity}` at `max_runs`),
claims the Run's lease key, provisions the EffectIntent startup bindings, starts the
Run owner, `create`s the Run and begins its Attempt with the spec's IDs, and starts the
evidence Writer, AsyncWork and the engine (with `result_reader`). It returns `:ok`;
starting the engine does not start the pattern (for AgentLoop the caller sends the
typed `start` through `input/5`). An interrupted start is retried by the same call with
identical IDs: the owner answers `{:unchanged, :duplicate, _}` to both commands and no
new Attempt begins (a Run that a `:begin_attempt` control already moved on keeps its
current Attempt). A retry that opens an existing Run or Unit journal passes the
predecessor check (Recovery) before any engine starts. A lease that another owner holds
gives `{:error, {:lease_refused, refusal}}` (the refusal of `Elzoo.Lease.claim/4`) and no
engine starts.

`input/5`, `control/5`, `status/2`, `status/3`, `deadlines/2`, `result/4` and
`transcript/4` take the host and the `run_ref` before the engine's operands and give the
engine's own results; a Run that is not live on this host gives `{:error, :not_running}`.
`read_result(host, run_ref, scope, limits)` and `read_transcript(host, run_ref, scope,
limits)` read directly from the host's persisted Unit, Run and evidence stores by
resolving the Run's spec through the host's `spec` callback, validating the spec and
profile identically to `start_run/3` / `wake/2` (`{:error, {:spec, reason}}`,
`{:error, :outside_profile}`, `{:error, :invalid_spec}`), and delegating to
`Elzoo.RunEngine.read_result/3` and `Elzoo.RunEngine.read_transcript/3` in the caller
process without reserving a `max_runs` slot, without claiming a `Lease`, without calling
`fencing_proof`, and without starting any `RunEngine`, `Unit`, `Runner`, `AsyncWork`, or
`EffectIntent` process. They return identical results and transcripts for completed,
reaped, and sleeping Runs (without waking a sleeping Unit), `{:error, :not_found}` when
the Run is absent, and fail closed with `{:error, :unavailable}` if called inside an open
PostgreSQL transaction; live `result/4` and `transcript/4` remain unchanged.
`status(host, run_ref, :with_incarnation)` returns `{:ok, status, incarnation}` whenever
the engine returns `{:ok, status}` (including terminal and halted status), and follows
`status/2` for errors and exits: the host selects the engine PID and its incarnation
together in one host turn and reads only from that PID (if that engine goes away, the
read never retries against or pairs with a replacement).

`reservation(host, run_ref)` tells a Run that the host has no reservation for from one
that it has reserved and that is not live, which `status/2` and the other reads of the
live engine (`status/3`, `deadlines/2`, `result/4`, `transcript/4`) answer alike with
`{:error, :not_running}`; the cold reads `read_result/4` and `read_transcript/4` need no
reservation and are not concerned. It answers, from the host's reservation table in
one host turn, with no engine call, no lease reading and no store read:

- `:none`: the host holds no reservation for `run_ref`: none was made (a start of an
  absent `run_ref` refused with `{:error, :capacity}` makes none), or it was freed. A
  refused or failed start does not by itself mean `:none`: `{:error, :running}` leaves
  the reservation that refused it, and a failed start whose lease release is not
  confirmed keeps its reservation, which reads `:stopping`.
- `{:ok, :starting}`: `start_run/3` or `wake/2` reserved the Run and its start has not
  been announced to the host yet. The start can still fail, time out or be reaped.
- `{:ok, :live}`: the Run is started and not being torn down. This says nothing about
  the engine's phase or the lease: a terminal Run stays `:live` until it is reaped, and a
  Run whose lease was just lost can read `:live` until the host has handled the loss.
- `{:ok, :stopping}`: the host is tearing the Run down, waits for a callback or a job of
  it, or has not confirmed the release of its lease (also after
  `{:error, :release_unconfirmed}`). A `start_run/3` or `wake/2` that waits behind that
  teardown reads `:stopping` until it ends; then it reads `:starting`.

The answer is a snapshot: the reservation can change before the caller acts on it, so
it is no fence and no admission. `run_ref` is any term; the call has the default 5,000 ms
call limit of `status/2` and exits as that does when the host does not answer.

Inputs and controls
are admitted by a sample of the lease clock taken for each of them (Leases: an expired
or lost lease gives `{:error, :lease_lost}`, a lease clock that cannot be read, or a
reading that the host does not accept, `{:error, :unavailable}`), then go through the
Run's worker, which serializes them with
the host's own inputs. Any engine start, input or control can end the Run (a cancel, or a
sink outcome that completes it, for example), and a control can move its current Attempt
(AI model calls, Key). So after any of them the worker forwards a caller's input or
control only once a read of the Run after it has succeeded, and after a control any input
or control: while that read fails, they give `{:error, :unavailable}`, and when it finds
the Run terminal, a caller's input or control waiting behind it gets `{:error, :terminal}`
with no engine call. The host's own inputs (a late sink outcome, a wake) wait only for the
read after a control, and a terminal reading stays confirmed for them. An engine call
that ends by the engine's call limit gives the caller the same exit. Reads go to the
engine directly.

On a terminal outcome the host stops business input (`input/5` and `control/5` give
`{:error, :terminal}`) and calls `on_terminal` once per terminal notification of that
Run's incarnation (`on_terminal.(run_ref, outcome)` or
`on_terminal.(run_ref, outcome, incarnation)`, passed the incarnation of the Run that
produced the outcome, not a later lookup; delivery is not durable). Both
`status(host, run_ref, :with_incarnation)` and the three-argument `on_terminal` return
the same opaque local observation reference (`incarnation`), distinct from the host's
private worker-control token, stable from reservation through removal (including through
lease renewals), and distinct at each new reservation. It is not a lease revision, Attempt
ID, `run_ref`, authority credential, durable identity, or evidence about an in-flight
external effect (and a halted status is not proof of whether an external effect occurred).

The engine stays live with its scoped result reader until `reap(host, run_ref)` (or
conditional `reap(host, run_ref, incarnation)`), which stops every per-Run process,
confirms that each is gone, releases the lease and frees the reservation, then returns
`:ok`. `reap(host, run_ref, incarnation)` compares `incarnation` with the current
reservation for `run_ref` in the single host turn that admits the reap (with no extra
Store reads or writes): on a match it runs the existing reap with its existing outcomes,
phase, release and teardown rules; on no reservation or any mismatch (an old reference for
the same ref, another ref's reference, a private control token, or any unrelated or
malformed value) it returns `{:error, :not_running}` and changes nothing (it does not join
teardown, stop a process, change a lease-release decision, free a slot or defer a reap
for a later reservation). When the release can be confirmed neither by the Lease
(`{:free, _}`) nor by a reading that shows the key free or held by another owner, `reap/2`
and matching `reap/3` return `{:error, :release_unconfirmed}` and the Run keeps its
reservation (and its `incarnation`). A conditional reap can be retried with that same
previously saved `incarnation` while that reservation still exists (including after the
engine is gone, until the reservation is removed or handed over). A delayed observer whose
`reap(host, run_ref, incarnation)` returns `{:error, :not_running}` must **not** fall back
to unconditional `reap(host, run_ref)`: the observed incarnation is already gone, and an
unconditional reap can reach and tear down a replacement reservation for the same `run_ref`.
Keep `reap(host, run_ref)` only for callers that intentionally mean whatever reservation
is currently held. A start that fails after its claim (other than by a loss of its lease,
below) releases the lease the same way; when that release is not confirmed, the start's
caller gets its start error (and a reap that joined the wait
`{:error, :release_unconfirmed}`) and the Run keeps its reservation, and with it the
responsibility for the lease: the host tries the release again every second until it is
confirmed, whoever joined the wait. A `start_run/3` or `wake/2` of the Run, also one
that was waiting on the release, takes the key over instead: the request goes on at
once, and its new tenure owes the old lease's release until its own claim succeeds. Until
then the key stays reserved by that tenure, also while its `spec` callback runs: another
Run that asks for the same Unit gets `{:error, :identity_in_use}`. A tenure that ends
before its claim (a `spec` callback that fails, for example) releases that lease, tried
every second until confirmed, like a failed start. A terminal Run that is not reaped
counts against `max_runs`.

Every start is bounded (ELZ-483). The host arms one start deadline, `start_timeout_ms`
after it reserves the Run (`start_run/3` or `wake/2`); a Run that has not been announced
started by then (its `spec` callback, its claim, its predecessor check through
`fencing_proof`, its Store reads, its engine start and its route verification included)
fails as a failed start: its caller gets `{:error, :start_timeout}` (`wake/2`:
`[{run_ref, {:error, :start_timeout}}]`), the teardown stops its worker and every process
of the Run, a callback that runs in the worker included, and the lease that it claimed or
inherited is released by the rules of a failed start above (tried every second until
confirmed, or taken over by a start or wake of the Run). A start that the host loses
before its deadline (`:lease_lost`, the claim's own bound included) keeps its rules
below: nothing is released. A deadline after the Run went live does nothing. A start or
wake caller therefore waits at most `start_timeout_ms` plus the teardown.

`reap/2`, and `reap/3` with the reservation's incarnation, also end a start that is still
running (phase `:starting`), the same way: the reap joins the teardown, the lease that
the start claimed or inherited is released, the reap is answered by the rules above
(`:ok` once the reservation is freed, `{:error, :release_unconfirmed}` when the release
is not confirmed; unlike a reaped live Run's, a reaped start's unconfirmed release,
claimed or inherited, is tried again every second like a failed start's, with no later
reap needed), and the start's caller gets `{:error, :reaped}` (`wake/2`:
`[{run_ref, {:error, :reaped}}]`). So every phase of a reservation (starting, live,
tearing down, awaiting, releasing) can be ended by `reap/2`, and a start ends by its
deadline without one. A start deadline or a reap also ends a start whose Unit is still
recovering, and its teardown stops the Unit within the Unit's shutdown policy.
A reap with no reservation, or `reap/3` with another incarnation, gives
`{:error, :not_running}`; `status/2` and the other reads give
`{:error, :not_running}` for a Run that is not live, a starting one included.

A start that the host loses (`:lease_lost`: a reading during the start showed the lease
lost or expired, a reading that the host processed while the claim was still pending
showed a later record of this owner, or no reading confirmed the claim within its bound,
Leases) is fenced, not failed: its start is answered `{:error, :lease_lost}` and its
reservation freed once its teardown is confirmed, and nothing is released, also when a
`reap/2` joins that teardown: the reap is answered `:ok` once the reservation is freed,
with no `Lease.release/3`, so it never waits for the lease backend to release the key; it
still waits for the teardown's confirmation, which stops the Run's Unit through the
shared Unit directory and so can wait on it. A lease that its claim left in the
Store stays there, this owner's, until it expires by its own `until` on the lease clock,
and another owner is refused until then: the host takes no node time as proof that it
expired. A newer record that a re-claim wrote and that a reading processed while the
claim was pending showed is not released by that start.

Only such a processed reading tells a re-claim apart. `Lease.release/3` releases by key
and owner, with no record to compare, so a release releases whatever record this owner
holds under the key; no release is conditional on a record. What the host protects is a
newer record that it recognizes while the claim is pending (the start is lost as
superseded, nothing is released, also by a joining reap), and any start that it has lost
first. What it cannot guarantee is a same-holder re-claim that it does not recognize, for
example one committed after the worker's last read of the lease and before the host
handles that reading, when that reading of the claim's own record confirms the claim: if
the start then reaches the Run owner before the host fences it, the owner's own startup
check (`Lease.hold/3` against the claim's revision) refuses it
(`:unreconciled_or_invalid_startup`), and that ordinary failed start can release the key,
and so the re-claim's newer record. Whether that happens depends on the schedule; it is
not tested. A re-claim committed after the confirmation can likewise
be released by a reap or a failed start of the Run. A same-owner re-claim of a Run's key
by anything but the host is therefore outside what this host protects; the Lease has no
release by record that would let it.

The confirmed teardown governs the reservation, not recovery: `reap/2`, the lease release
and freeing the reservation need no attestation (no `fencing_proof` is asked), and a
fresh Run can take the freed slot at once. A start or wake that opens the reaped Run's
journal again passes the predecessor check (Recovery).

### Processes and teardown

Each Run has a group leader of its own (a process of the host that relays I/O to the
host's group leader). The Run's worker (`Elzoo.RunHost.Runner`, linked to the host)
sets it first, so every process that the Run starts, at any depth, inherits it: the
Task.Supervisor of the Run's EffectIntent tasks and AsyncWork, every task, the Run
owner, the evidence Writer, AsyncWork, the keep-alive, the engine and every
EffectIntent owner (also one that the engine started unlinked and whose activation
stayed read-only). The Unit and its Writer are the directory's, under the host's Unit
supervisor.

A teardown (reap; an exit of the worker, the keep-alive, the engine, the Run owner, the
evidence Writer, AsyncWork or the task supervisor of a live Run; a lost lease; a failed
start) runs in a host task: it kills the engine first (so it starts nothing more), then
every process whose group leader is the Run's, again until none is left (a task whose
supervisor died, or one that traps exits, included), stops the Unit through its
directory (a confirmed `:ok`) and waits until the Unit and every process that it
started are gone; last it stops the group leader and waits until it is gone. Until then
the Run keeps its reservation; an unconfirmed teardown runs again every second. A
`start_run/3` or `wake/2` of a Run that is being torn down waits for the end of the
teardown.

The Run's renewals and expiry checks (Leases), its teardown, its release and the stop of
its callbacks run in host tasks. The host applies a task's result when it arrives (a lost
lease stops admission and calls `on_lost` at once, also when a reap reaches the host before
the task has exited) and keeps the task listed until its process has exited: a task sends
its result before it exits, and nothing that frees the reservation or hands the lease key
to a next tenure comes before that exit. The reservation is freed only once every task of
the Run has exited, and a release's result (confirmed or not) is acted on only at the
`:DOWN` of the release task itself (not at the exit of another process of the Run, such as
a callback whose `:DOWN` comes late), so a waiting start or wake takes the key over only
then. A renewal's call ends once the owner is stopped (its 5,000 ms caller limit at the
latest), and the renewal task reads nothing. Each lease reading of the host (an expiry
check, a reading again, the reading that a pending renewal obliges) is a task of its own
that reads in its own process and spawns none, so its `:DOWN` is the end of its reading.
The host keeps it as one entry until that `:DOWN`: its pid, a timer at the Run's deadline
when it starts, and whether it may still give a result. At that bound the host closes it
(a result that reaches the host later is ignored) and kills it, also when it has already
given a result but not exited, and also when a later reading has moved the deadline since;
a teardown kills it at once; a host that stops ends it with its task supervisor. Its
`:DOWN` cancels the bound timer and, when it gave no result, counts as a failed reading.
So no task of the Run outlives it, and an indeterminate receipt that such a task brings
back is still kept.

`on_terminal` and `on_lost` run as tasks of the Run, tracked by the host, and start only
for a Run that is live (or starting): once a teardown began, no callback starts. A reap
stops a callback that is still running before it frees the reservation; a callback that
calls `reap/2` for its own Run is stopped by that reap (it gets no reply, and nothing
waits on it). After a teardown that is not a reap, the reservation is freed when the
Run's callbacks have ended.

So recovery after a loss starts outside `on_lost`. A callback that calls `wake/2` or
`start_run/3` for its own Run waits on itself: the request is deferred until the teardown
frees the reservation, and the teardown waits for that callback to end; neither goes on
(both calls have no timeout, and a deferred request has no start deadline until it
starts) until a reap stops the callback, after which the deferred
request runs with no caller to answer. A callback instead hands the recovery off and
returns: it sends the Run reference to an independent consumer (a process that it does not
link to, for example one of the caller's own processes, which a reap or the teardown does
not stop) and does not wait for it. The consumer's `wake/2` is deferred until the
callback has ended and the reservation is freed, then runs as any wake (a predecessor
check first, Recovery).

### Consumer callbacks

The host process itself calls no consumer function. Each consumer function that a host
task or the Run's worker calls, where it runs, what bounds it and what waits on it
(ELZ-483):

| Function | Runs in | Bound | What waits on it meanwhile |
| --- | --- | --- | --- |
| `spec` at `wake/2` | the Run's worker | the start deadline (`start_timeout_ms`), or a reap | the start's caller; the Run's reservation |
| `spec` at `read_result/4`, `read_transcript/4` | the caller's own process | the caller's own time (no host state is held) | that caller only |
| `fencing_proof` | the Run's worker | the start deadline, or a reap | the start's caller; the reservation and, after the claim, the lease (renewed meanwhile) |
| `on_terminal`, `on_lost` | a task of the Run (host task supervisor) | a reap stops it; a teardown that is not a reap waits for it | after a teardown that is not a reap, the freeing of the reservation |
| `clock` | the Run's worker (pause operand, wake timer); also the engine, the EffectIntent startup bindings and the AI bindings, and the cold-read options | during a start the start deadline; for a live Run a reap (an engine call ends by the engine's own call limit) | the worker, and the caller inputs and controls that it serializes |
| `spec.context` | the Run's worker (pause operand); also the engine's `context` option | during a start the start deadline; for a live Run a reap (an engine call ends by the engine's own call limit) | the worker, and the caller inputs and controls that it serializes |
| `on_stream` | the Run's stream forwarder | isolated: the forwarder is never waited on; a teardown kills it | nothing (its mailbox grows, Limits) |

Functions that the engine calls (the gate, the bindings, the AI descriptors) are bounded
by the `assembly/run-engine` Contract (its call limit, and the slot deadline of
`local_work`). Every phase of a reservation can be ended by `reap/2`, and a start ends by
its deadline without one.

## AI model calls

An AI binding descriptor has required keys `id` and `version` (the engine binding's
identity, part of the fingerprint), `effect_class` and `proposal` (Authorization),
`estimate` (Budget units per call), `call_ms` (1..86,400,000: the call's slot and
intent deadline is the clock plus `call_ms`), `usage` (below) and `ai_text`: the
options of `Elzoo.AiText.configure/1` without `tenant`, `sink`, `artifacts` and
`image_bounds`, which the host sets (the spec's tenant, its own sink, no artifact
reader), plus optional `on_stream` (`nil` or an arity-2 function `fn meta, frame -> _
end`). When `on_stream` is set, the host starts one per-Run stream forwarder process
under the Run's group leader (stopped unconditionally on `reap/2`, `reap/3`, or lease
loss) and injects a non-blocking 1-arity emitter into `d.ai_text[:provider_config]`
(`Map.put(pc, :on_stream, emit)` for a map, `%{on_stream: emit}` when `nil`/omitted,
or `builder.(emit)` for a 1-arity builder function; unchanged when `on_stream` is
`nil`/omitted). The emitter sends `{:stream, on_stream, meta, frame}` (with `meta =
%{run_ref, run_id, schema_id, binding_id}`) to the forwarder, which isolates slow,
blocking, or raising callbacks from the provider call, EffectIntent owner, and Run
worker. Live streaming is volatile and never alters durable settlement, the
`elzoo.ai-text.result` v1 payload bound (65,536 bytes / 32 levels), or lease fencing.
The action's payload is the ai-text request (`elzoo/ai-text-request` version 1,
AgentLoop's first model call); the binding's result is `elzoo.ai-text.result` version 1.

- **Key.** The AI idempotency key of an action is the lowercase hex SHA-256 of the ETF
  of `{run_id, attempt_id, action_id}`: the stable Run ID, the Attempt that the engine
  committed for that action (the current Attempt when the engine admits it; the worker
  keeps it in a table that the gate and `facts/1` read, updated from `status/1` after
  every input and control; after a control it forwards no input or control until that
  read has succeeded, so no action is admitted under an Attempt that it has not
  confirmed) and the engine's non-reused action ID. The intent key is ai-text's key of
  `[tenant, provider_account, binding_id, "generate", key]`.
- **Admission.** The host's gate runs `Elzoo.AiText.admission/2` before the spec's gate.
  A refusal (`{:error, {:refused, reason}}`, for example `:unsupported_feature` for an
  image part or `:too_large`) is a gate denial with that reason: the engine records it
  before any intent exists, the action settles refused (actual 0), no intent starts and
  the provider is not called. `facts/1` repeats the admission that the gate passed, so it
  returns no admission error, and does no I/O. The EffectIntent startup bindings are
  provisioned once at the Run's start.
- **Route.** The sink of every binding sends each delivery to the Run's worker. The
  worker resolves the key to the exact Run, Attempt, action and occurrence from the
  committed `model_call` actions that `transcript/3` gives (each action's own Attempt,
  action ID, occurrence and schema ID) and the stable binding configuration, never from
  `status/1` alone, and then calls `RunEngine.input/4`. At a start or a wake the
  deliveries of a Run are held until that Run's route is verified (read once its engine
  has started), and so is every local work outcome that AsyncWork offers meanwhile
  (ELZ-483: the engine's start can dispatch local work), in one buffer in their order of
  arrival; once the Run is announced started, a held local work outcome goes through the
  lease admission of any local work outcome. When the start fails instead (a route that
  cannot be read, the start deadline, a reap or a lost lease), held local work outcomes
  go with the Run, and the next start's engine records that work's loss. The worker then announces the Run as started to the host before it
  submits any held delivery, so a terminal outcome that such a delivery gives reaches the
  host after the Run is live there and calls `on_terminal`. `start_run/3` and `wake/2`
  answer only once every Run of the call has finished its route verification (verified,
  or failed for good). The answer and the submission of held deliveries have no order
  between them: for one Run the caller can have its answer before the worker submits
  them or after, and in a batch of `wake/2` a Run that is already verified can submit its
  held deliveries, and even end, while another Run of the batch still verifies. A key that
  is not in the route makes the worker read the transcript again. A read that fails for a
  moment (`{:error, :unavailable}` or an exit) keeps the deliveries, in order, and is read
  again 200 ms later; a read that cannot succeed (`:read_limit`, `:history` or another
  error of `transcript/3`) fails a start or wake with `{:error, {:route, reason}}`, also
  when reads that failed for a moment came first (the start or wake is never answered `:ok` or
  `:woken` before), and on a live Run reports each delivery that it cannot route. Once the
  route is read, each held delivery is handled by its kind: an outcome as below, a sink
  failure as one (Sink).
- **Input.** Each received outcome is one engine `action_outcome` input under the ID
  `"ai:"` and the hex SHA-256 of the ETF of `{run_id, attempt_id, occurrence}` (67 bytes
  for any action ID), with the action's own Attempt in its context. Under
  `budget_rule: :pause` the host confirms forwarding readiness before it
  samples the spec's trusted `context` for a future `pause_deadline`. A failed
  readiness read leaves the prepared frame and action correlation available for
  retry. The worker samples the context immediately before the first engine call.
  On `{:error, :unavailable}` or an unknown call exit it retries the same ID,
  frame and context, at most 20 times at 200 ms times the attempt. A definite
  pre-append `{:error, :pause_deadline_required}` allows a fresh operand at the
  next submission, again after readiness. The worker keeps the IDs that
  the engine acknowledged
  (`{:ok, _}`): a later delivery of the same outcome, and a retry that was already due,
  give no input at all (also after the ID has left the Unit's retention). A context with
  no future pause deadline is outside the engine's Need: the host reports it and submits
  nothing.
- **Sink.** ai-text sends `{:outcome, attempt_id, outcome}` or `{:sink_failed,
  attempt_id}` before the intent owner commits its own settlement. The host translates
  only outcomes received at the sink. `{:sink_failed, _}` gives no input: the host
  reports it, and the slot waits for reconciliation or the end of the Run. A missing
  delivery gives no settlement.
- **Unit kept awake.** `DynamicUnits` measures idle time from directory operations, not
  from a provider call, and a Unit reopened under a model call in flight would make its
  recovery settle the call `lost_outcome`. Each Run has a keep-alive, a process of the
  Run beside its worker: every quarter of `idle_ms` it calls `DynamicUnits.start/2` for
  the Unit from the moment the worker begins an engine start, input or control (each can
  dispatch a model call before it returns: an engine input can wait seconds, for example
  while the adapter loads its model catalog for the first model call on a node, and the
  engine's start at a wake sends an untried intent) until a later `status/1` of the
  worker shows no model call ready or running. It never waits on the worker, so a
  worker held by an engine call (a long input, a transcript read) does not let the Unit
  sleep under a call; a Run with none in flight sleeps after `idle_ms` as any idle Unit
  does.

Reports are one `Logger` warning that names the Run reference and the action, key or
input ID, never a payload: a sink failure, an outcome with no route or that cannot be
routed, no future pause deadline, and an input that the engine refused or did not take.

### Translation and `elzoo.ai-text.result` version 1

| Outcome at the sink | `outcome` | `dispatch` | `actual` | Payload |
| --- | --- | --- | --- | --- |
| `{:completed, body}` within the bound | `"completed"` | `"dispatched"` | the usage conversion, or none | completed view |
| `{:completed, body}` whose completed view is over the engine's payload bound (65,536 bytes of compact JSON or 32 levels) | `"refused"` | `"dispatched"` | none | refusal view, reason `too_large` |
| `{:refused, reason, meta}`, reason `credentials_unavailable` or `input_unavailable` (sent nothing) | `"refused"` | `"not_dispatched"` | 0 | refusal view |
| `{:refused, reason, meta}`, any other reason | `"refused"` | `"dispatched"` | none | refusal view |
| `{:unknown, :malformed_response}` (always reached the provider) | `"unknown"` | `"dispatched"` | none | refusal view |
| `{:unknown, reason}`, `timeout`, `transport` or `provider_error` | `"unknown"` | `"unknown"` | none | refusal view |
| `{:sink_failed, _}` | no input | | | |

A delivered `:provider_error` does not prove dispatch (a provider error and an adapter
error both deliver it), and the host never infers zero or a dispatch that the outcome
does not establish. An unknown outcome has no actual, so its reservation stays reserved.

- The completed view is exactly `{"content": text, "finish": finish, "tool_proposals":
  [proposal]}`: `finish` is `"stop"`, `"length"`, `"tool_calls"`, `"content_filter"`,
  `"refusal"` or `{"other": text}`, and a proposal is exactly `{"id", "name",
  "arguments", "malformed"}` (`malformed` null or the tag as text), the form that
  AgentLoop reads. The structured output and the usage are not in it.
- **The bound.** ai-text and the Anthropic provider bound no response content in bytes
  (the provider keeps up to 4 MiB of body), while the engine checks every outcome payload
  against its result schema with `core/payload-schema`: at most 65,536 bytes of compact
  JSON and 32 levels. A completed view over that bound (more than 65,536 bytes or more
  than 32 levels, checked with the same function and the spec's schema of
  `elzoo.ai-text.result` version 1 before it is submitted) cannot be an engine input and
  is never truncated: it is submitted as `"refused"` with the refusal view of reason
  `too_large`, `dispatch` `"dispatched"` (the call reached the provider) and no `actual`,
  so its reservation stays reserved.
- The refusal view is exactly `{"reason": text, "retry_after": seconds | null,
  "candidate": null}`: the reason of the outcome, the provider's `retry_after` for a
  refusal (null for an unknown) and no routing candidate.
- The usage conversion is the descriptor's trusted `usage` callback: for a completed body
  whose `usage` (an `Elzoo.AiModel.Usage` value) has source `:provider_reported`,
  `{:ok, amount}` (a non-negative integer in the spec's Budget unit) is the `actual`; any
  other answer, a raise, or a usage with source `:unknown` (no usage reported) gives no
  `actual`. The tests convert the reported `input_uncached_tokens` and `output_tokens` to
  the Budget unit `tokens` and give no actual when one is unknown.

The engine's committed slot is the Run's record of the call. The intent's durable
settlement is separate and can differ: the sink is called before the intent owner
commits, so after a crash right after the offer the slot can hold the outcome while the
intent is unknown, and with a lost delivery the intent can be settled while the slot
waits.

## Recovery

`wake(host, run_refs)` returns `[{run_ref, :woken | {:error, reason}}]`, one per Run in
the order given (a `run_ref` given twice gets the same disposition twice). It opens only
a Run that already has a current Attempt (any Attempt: a `:begin_attempt` control can
have moved it on): it rebuilds the spec through the `spec` callback, claims the lease,
starts the Run owner, checks the predecessors and starts the engine on the Run's journal.
The other Runs of a batch go on whatever one of them gives.

| Reason (`start_run/3` gives the same, but `:no_current_attempt`) | When |
| --- | --- |
| `:capacity` | `max_runs` Runs are reserved |
| `:running` | the `run_ref` is already reserved on this host |
| `{:spec, reason}` | the `spec` callback gave `{:error, reason}` (`{:spec, :invalid}` for any other answer or a raise) |
| `:invalid_spec`, `:outside_profile` | the spec's shape or an AI descriptor is wrong; a binding of another kind |
| `:identity_in_use` | another Run of this host has the same `unit`, or owes or holds the lease key of its stream (a tenure that took the key over at a handover and has not claimed or released it yet) |
| `{:lease_refused, refusal}` | another live owner holds the Run's lease key |
| `{:lease, result}` | any other result of the lease claim |
| `:no_current_attempt` | the Run owner has no current Attempt for the Run (or no Run) |
| `:incompatible_recovery` | the engine refused the journal for another fingerprint (another gate version, request cap, binding, schema, pattern, ...) |
| `:fencing_unproven` | no fresh `:fenced` from `fencing_proof` (or no `fencing_proof`) before an engine on an existing journal (below) |
| `{:route, reason}` | the route of the Run's model calls cannot be read for good at the start or wake, also after reads that failed for a moment (AI model calls) |
| `:start_timeout` | the Run was not announced started within `start_timeout_ms` of its reservation (Runs) |
| `:reaped` | a `reap/2` or matching `reap/3` ended the start (Runs) |
| `:lease_lost` | the lease was lost during the start |
| `{:start_failed, {role, reason}}` | a process of the Run did not start (`:tasks`, `:owner`, `:evidence`, `:async`, `:engine`) or a Run command or read answered otherwise (`:create`, `:begin_attempt`, `:status`, `:unit_head`); `{:start_failed, reason}` when the worker ended otherwise |

After an `:incompatible_recovery` the engine may already have started its Unit: the
teardown stops it through the directory and confirms it. Every failed start ends in the
same confirmed teardown and releases a lease that it claimed, except a start that the host
lost (`:lease_lost`), which releases nothing (Runs).

**Predecessor fencing.** A replacement lease is necessary but not sufficient: taking
over the Run lease fences the compare-and-set writes on the Run stream, not the old Unit,
an EffectIntent stream or a task between its durable arm and the provider send, and an
old process can resume after the takeover. This host's own confirmed teardown is not
enough either: it stops processes, and a Store write that one of them submitted before
the teardown can still commit after it. Engine startup recovers intents and drains work
before it returns, so after the lease and before any engine starts on an existing Run or
Unit journal (for `wake/2`, and for a `start_run/3` retry that opens one) the host
requires a fresh `:fenced` from `fencing_proof.(run_ref)`: the caller's attestation that
no predecessor process can still act and no Store write that a predecessor submitted can
still commit, on this node or another. It is asked again at each check, never cached by
`run_ref`. With no `fencing_proof`, every predecessor check fails.

A start of a Run that has no Run record and an empty Unit journal is fresh: it opens no
journal and needs no check. Absent, invalid or unproven evidence gives
`{:error, :fencing_unproven}`: no engine starts, and no activation is granted. The
activation callback of the EffectIntent owners (`StoreHost`'s `authorize`) answers
`:fresh` (an intent and marker at revision 0) or `{:recovered, generation}` only for the
current incarnation of a Run whose check passed (or that is fresh), and only when a
reading of the lease taken in the callback shows it live (Leases: held by this owner,
active, and before both its own `until` and the last confirmed one); a reading that
shows the lease lost or expired loses the Run. It answers `:refused` otherwise.

At a wake the engine recovers each running model call: an intent with a recorded attempt
settles its slot `unknown` (`lost_outcome`, dispatch unknown, no actual) and is never
sent again; an untried one (admitted, never armed) is activated as recovered and sent
once, its outcome held until the route is verified; an intent whose activation stays
read-only (the activation Store's head unreadable or its marker write lost) leaves its
slot in reconciliation (`reconciliation: :read_only` in `status/2`) until the Run ends.

## Time

The worker keeps one correlated wake timer per Run from `RunEngine.deadlines/1`: while
paused at `min(run_deadline, pause_deadline)` (a paused Run can reach its Run deadline
first), otherwise at `run_deadline`. It reads the committed deadlines again after a start,
a wake and each host, sink or caller input and control, and again when the timer fires: a
read that fails decides nothing (the timer and the reads are tried again 200 ms later),
and a replaced timer gives no input. At or after the deadline it sends one `wake` input
under `"wake:"` and the hex SHA-256 of the ETF of `{run_id, attempt_id, deadline}` (the
current Attempt), with the context `%{run_id, attempt_id}` and, under
`budget_rule: :pause`, a future `pause_deadline` sampled from the spec's trusted
context after the timer confirms the current Attempt and deadline. With no future
operand, the wake is reported and retried by the timer a second later. A definite
pre-append `{:error, :pause_deadline_required}` permits a fresh operand at the next
submission. An unavailable reply or unknown call exit keeps the sent ID, frame
and context for the same timer target. A wake
that the engine did not take (refused, or with no answer) is never sent again by the
input retry: only its timer sends a wake again, no sooner than a second later and after
it read the committed deadline and the current Attempt again, so a wake is sent only for
the current target and Attempt (a kept wake of another Attempt or deadline is dropped);
so is one whose target is still the committed deadline after it was sent. The timer
counts the engine clock's
milliseconds on the node's timer service, so a Run deadline is reached on time only with
an engine clock that runs in real time. A terminal phase is reported to `on_terminal` only
from a successful read of the outcome.

## Leases

Lease `until` is in the lease clock's Unix microseconds; the engine clock is never
compared with it. For each Run the host keeps one observation of its lease: the last
confirmed lease record (the claim's, then each confirmed renewal's) with its `until`, the
newest reading of the lease that showed it live, and a deadline on the node's monotonic
clock: the moment by which the earlier of the last confirmed `until` and the `until` that
the newest reading shows passes at the latest, for a lease clock that runs no slower than
the node's clock, taken from that reading's sample. A lease record is identified by its
sequence in the Run's stream, not by its `until`. A reading takes `Lease.status/2` with the
node time right before it (`t0`, from which its deadline counts), the node time right after
it returns (`sampled_by`: its lease clock sample was taken no later than that), and a mark
of the node's strict order of events (`System.unique_integer([:monotonic])`, strictly
increasing across processes, so two events in the same millisecond still have an order).
A status is judged for loss first,
against its own `until` and the cutoff that the reader holds (an admission's snapshot of
the last confirmed `until`; the last confirmed `until` that the host gives an activation
for its tenure; the claim's `until` for the claim's reading; the Run's last confirmed
`until` for the host's reading tasks): another holder, none, an ambiguous or an inactive
lease, or a sample at or past either, is the reading at once, with no record read, so no
failing or slow record read can hide it. A status that shows this owner's live lease is
correlated with its record by `Lease.retention_bound/2` (whose `through` is the latest
lease record's sequence less one) at the same head revision of the stream: while the head
moves between the two reads both are read again, each attempt with a node time and mark
of its own (at most five times); a status read again that fails leaves the earlier
successful status as the reading (uncorrelated). The same head revision identifies the
same latest lease record only under the host's assumption that the Store keeps the full
retained history (`piece.json`, assumption): Store retention moves `low_water` without
moving the head revision, and `Lease.retention_bound/2` gives `low_water` when no lease
record remains, so a pruned latest lease record is outside the supported profile. A live
status whose record cannot be read (an error, or a head that still moves) proves no loss
and grants and confirms nothing. An ordinary write of the Run owner moves the head and
keeps the record; a same-holder re-claim is another record, also with the same `until`.
The claim's record is its revision; a renewal's is the revision that `renew/2`
returns. Readings are ordered by the Store, not by their arrival at the host: the newest
is the one at the highest head revision of the lease's stream, then the latest lease clock
sample, then the latest node time taken before it (a lease clock that stood still while the
node's moved on gives the later deadline), and an older reading that reaches the host
later never replaces it. Every correlated live reading counts, from an expiry check, a
reading again, a caller's admission or an EffectIntent activation. So a renewal's
confirmation that arrives after a newer reading of a lease that a same-holder re-claim
shortened keeps the shorter deadline, such a newer reading that arrives after a
confirmation still shortens it, and a re-claim that an admission or an activation reads
moves the deadline as well, earlier or, on a lease clock slower than the node's, later.

What a reading can prove, in whichever order readings and results reach the host. A
reading is eligible while the Run's deadline is ahead, and after that deadline passed (its
fence not yet taken) only when its `sampled_by` is before that deadline; a reading that
is not eligible moves, grants and confirms nothing. An eligible reading is kept first (it
may move the deadline, or confirm), and an admission or activation is decided on the
state that results: it is granted only while the Run's deadline is then still ahead. So a
reading that puts an already-passed deadline in place, and an older reading behind it that
cannot move it (the newer one stays the newest), grant nothing:

| Reading | Loss | Grant (activation, admission) | Confirm a replied renewal or the claim |
| --- | --- | --- | --- |
| a status: another holder, none, ambiguous | yes | no | no |
| a status: inactive, or at or past either `until` | yes (`:expired`) | no | no |
| this owner's live status, record not read | no | no | no |
| this owner's live status with its record, not eligible | no | no (an admission: `{:error, :unavailable}`) | no |
| this owner's live status with its record, eligible | no | yes, under a confirmed generation, when the deadline is ahead once it is kept | no |
| the same, its mark after the reply mark: a renewal's record or a later one | no | as above | the renewal |
| the same, its mark after the claim's mark: the claim's own record | no | as above | the claim |
| the same, before the claim is confirmed: a record later than the claim's | yes (`{:lease_lost, %{reason: :superseded}}`) | no | no |

An admission's loss counts only while its snapshot's renewal generation is the Run's
(Runs).

**The renewal starts half the TTL before the deadline** (at least 1 ms before it, so that
the minimum TTL of 1 ms still leaves a moment before the deadline at which a renewal may
start; whether it then completes in time depends on the Store), once for each confirmed
record,
through the live owner with `Elzoo.RunApprovalRelease.renew/2`, in a host task, so that a
renewal that waits the whole 5,000 ms caller limit of `renew/2` still ends before it for a
TTL of 10 s or more. A renewal that has not started yet moves earlier when a newer reading
shortens the deadline: its timer is replaced (a replaced timer starts nothing), and it
starts once. The host starts a renewal only while the newest reading shows the lease
record that it confirmed: once a re-claim's record has replaced it, the host starts no
renewal of that other record and the Run is fenced at its deadline. A renewal that was
already submitted to the owner when the host observes the re-claim is not recalled:
`renew/2` calls `Lease.renew` before it compares the revision that it gets back, so it can
append a renewal onto the re-claim's record and only then answer
`{:refused, {:fenced, facts}}` and stop the owner; the host then loses the Run with that
reason. An expiry check reads the lease clock again `min(200 ms, TTL / 4)` before the
deadline, and a reading that shows the lease live moves the deadline to the moment that it
gives (a lease clock slower than the node's, a sample taken sooner after its node time, or
an `until` that a re-claim shortened); the timers of a deadline that moved are cancelled,
and a check or a fence that still comes for it does nothing. At the deadline itself,
unless such a reading or a confirmed renewal moved it, the host fences the Run with
`:expired` and reads nothing: a reading that blocks or fails never delays that fence, and
a reading task is bounded as above (Processes and teardown), so a `Lease.status/2` that
blocks (a Memory read can wait 35 s) holds neither the fence nor the teardown. Each input
and control reads the lease too
(Runs), against the last confirmed `until` of the snapshot that its admission took: a
reading that shows the lease expired or lost is a loss only while that snapshot is still
the Run's own; after a renewal was confirmed it decides nothing, and the input is admitted
again from a fresh snapshot. A live reading admits the input only once the host has
accepted it and its deadline is still ahead after keeping it (the admission waits for the
host's answer): one for another tenure has the input admitted again from a fresh
snapshot, and one that is not eligible, or after which the deadline has passed, gives
`{:error, :unavailable}` and reaches no worker. That wait is a `GenServer.call/2` with its
default 5 s limit: when the host takes longer to answer it (busy or suspended), the
caller of `input/5` or `control/5` exits with that call's timeout instead of getting a
result (and the input reaches no worker). An EffectIntent activation reads the lease in
its callback and is decided the same way (the host's private answer `:denied` makes the
activation refused, with no grant appended).
Every reading is judged the same way, in whatever order it arrives: the lease is live only
when it is held by this owner, active, and the sample is before both the reading's own
`until` (a re-claim can shorten it) and the last confirmed one; another holder, none, or an
ambiguous lease is a loss (`{:lease_lost, %{reason, holder}}`), and any other reading
`:expired`. So a lease clock that moves faster than the node's (a Memory manual clock, for
example) stops admission and activation at once, and so does a lease that another owner
seized. A definite no-write error (`{:error, _}`) of a renewal keeps the token: the renewal
is tried again a twelfth of the TTL later, and no later reading brings that retry earlier
(a reading that shortens the deadline can move it no earlier than that delay). A renewal
starts only while the Run's current deadline is ahead, whatever order its message and a
reading that moved the deadline reach the host in: when the deadline comes before that
delay, no retry is started, and with no further reading the fence loses the Run
(`:expired`). A renewal whose message the host takes only after the deadline passed starts
nothing and is no longer due; an eligible reading that then moves the deadline on
schedules it again. A claim is confirmed before its start goes on: the worker starts no
Run owner, engine or binding, and nothing is admitted or activated, until a reading of the
lease taken after the claim returned shows the claim's own record live; it reads again
every 100 ms (configured) while its reading confirms nothing, and a reading that shows the
lease lost or expired fences the Run at once. A reading that the host processes before
the claim is confirmed and that shows a later record of this owner (a same-holder re-claim
replaced it) loses the Run (`{:lease_lost, %{reason: :superseded}}`): the start is
answered `{:error, :lease_lost}` and the newer record is not released (Runs: a re-claim
that no such reading shows can be released). That confirmation phase is bounded by the TTL
from the moment the claim reaches the host: with no confirmation by then the Run is fenced
(`:expired`), the start answered `{:error, :lease_lost}` and the reservation freed, and the
claimed lease is left in the Store until it expires there (Runs). The
bound is not a lease deadline; the confirming reading puts the lease deadline in place
from its own sample and `until`, so a claim that waited in the Store before its sample
keeps its lease. An activation is granted only while its tenure has a confirmed
generation (the claim's or a renewal's), on an eligible live reading of this owner's lease
within the last confirmed `until`, which may show a newer same-holder record than the
confirmed one (that reading is kept like any other, and the deadline follows it); the
activation callback runs only after the claim is confirmed and the predecessor check
passed, so no activation is granted before the claim's confirmation. A renewal that
replied (or the claim) counts only when a correlated live reading taken after its reply
confirms it: the renewal task takes a mark when the owner's reply reaches it (the claim's
worker when its claim returns), and a reading whose mark is later started after that reply,
so its record is the renewal's or a later one. Such a reading confirms the renewal
whichever its source and whenever it arrives (the claim: only a reading of its own
record): one that reaches the host before the
renewal's result is kept (the latest reading by mark) and confirms the renewal as the
result is applied, and a reading taken before the reply (also one of the renewed record,
taken between its commit and the reply) confirms nothing, whenever it arrives. Until it is
confirmed, the pending renewal obliges the host to read the lease: at once, then 100 ms
after each such reading ends (configured, not measured), one at a time, whatever the last
reading was (failed, without its record, or taken before the reply), while the Run's
current deadline is ahead. The obligation belongs to that renewal: when another reading
confirms it, a reading still under way for it is no longer the Run's obligation (the
host keeps that task until its `:DOWN`, and its end does not stand for the next
renewal's reading). A reading of that obligation that finds the deadline past clears it.
A reading that is not eligible moves nothing; an eligible one moves a passed deadline
whenever it reaches the host before that deadline's fence (the fence of a moved deadline
does nothing), and the obligation is then taken up again. An
expiry check that gives no correlated reading is read again 100 ms later
(configured) under the Run's current deadline. The node's clock never stands in for a
reading: a reading at or after the last confirmed `until` stops the Run with `:expired`,
no reading by the deadline leaves the fence to stop it with `:expired`, and a reading that
shows another holder or none is that loss, at once. A confirmed renewal's record and
`until` are the last confirmed ones, and its deadline counts from the earlier of that
`until` and the `until` of the newest reading (a same-holder re-claim between its commit
and the reading can have shortened it, or replaced its record).

On `{:refused, {:lease_lost, refusal}}`, `{:refused, {:fenced, facts}}`,
`{:indeterminate, receipt}` or `{:unknown, :no_receipt}` (each stops the owner), on no
confirmed renewal by the Run's deadline (`:expired`), and on a reading of the lease
that shows another holder or none (`{:lease_lost, %{reason, holder}}`), the host stops
admission for that Run (`input/5` and `control/5` give `{:error, :lease_lost}`, also after
the teardown), fences its processes and calls `on_lost.(run_ref, reason)` with that reason,
once, whichever of the renewal result, the owner's exit and the worker's exit it learns
first. Any exit of a `renew/2` call (its caller timeout, the owner ending, or another) is
an unconfirmed renewal, treated like `{:unknown, :no_receipt}`. A late successful renewal
reopens nothing. After a teardown began (a reap, a crash, a failed start), a renewal
result or an exit is no loss of a live Run: it calls no `on_lost` and changes no
admission answer, it adds only its receipt (an exit has none), so a reap that stops the
owner during a renewal leaves no loss. Only an indeterminate result keeps a receipt, also
then, given as `reconcile:` to the next start of the Run's owner. A host that starts or
wakes a Run whose lease another live owner holds is refused and starts no engine. The
engine treats a renewal as a fence change, not a Run transition (ELZ-429).

## Grounding

Tests (disposable PostgreSQL, except the Memory scenarios named below; the scripted
Req stub of `integration/ai-text-anthropic`, no network, stub keys only; no test loads
the adapter's model catalog ahead of a call). The processes of a Run are found by the
tests without the host's tracking, each class collected in the test process that
receives the traces: spawn tracing set on the host for a start or wake (the Run's group
leader, its worker and every process spawned from them, at any depth, also later); in
the capacity test also spawn tracing on the host's shared Task.Supervisor (the Run's
renewal, expiry, teardown, release and callback tasks); the Run's Unit and its Writer
from the directory's Registry; and, for another node, the processes of its group-leader
chain. Every predecessor check that a test passes is given a proof that the test
demonstrates: the list of such processes holds one that the test saw itself and, where the
predecessor started an engine, its Unit and that Unit's Writer, taken from the directory's
Registry while the predecessor was live (a predecessor that started no engine is shown, by
tracing, to have started no Unit); for another node it holds every process whose
group-leader chain reaches that node's group leader within four group-leader hops when the
list is taken (a snapshot of those chains, not an unbounded traversal), which includes the
node's Unit and Writer (named from its Registry too). Every process in the list has ended
(and, where a write is held, the write has landed): the proof only observes that, and the
test stops the processes itself. An empty list proves nothing. Only the test of the proof
asked at each check scripts its answers.

Time is measured on both sides of a loss for the two Runs whose Memory readings
are blocked at the deadline, against the node times around each start on a lease
clock that the test does not move: no earlier than the earliest possible cutoff,
and no later than the latest plus a timer's margin (300 ms). These are bounded by events that the test controls and a
measured upper bound instead: the renewal whose first reading fails (after the test lets
it go on, before the start plus 4 s), and the two orderings of a shortened lease (no
earlier than the lease clock's move or the short deadline, whichever comes first, and no
later than that deadline plus 300 ms).
For PostgreSQL, the renewal whose reply is held and the renewal whose lease a same-holder
re-claim shortens are fenced at the driven node deadlines derived from their actual lease
records, not by waiting for the real store clock to expire. The seized-before-reading
renewal is lost on its correlated post-reply reading of the operator, not an ordinary
expiry check. Every other loss (the caller timeout, the indeterminate results, a worker's
report, a seizure seen by a later reading) is checked by its reason, receipt and order,
with no clock measurement.

- `test/elzoo/run_host_test.exs`: an AgentLoop Run answered end to end, on PostgreSQL and
  on one Memory namespace with a manual-clock Lease (the full Memory scenario, with
  `allow_volatile`, read again after its Unit slept); a model call that does not complete
  fails the Run with no host cancel; capacity with a terminal Run and a sleeping Unit
  held, and reap leaving none of the Run's processes alive (its held `on_terminal`
  callback included), the lease free and the slot reused; a reap whose release is not
  confirmed; a start and a wake that wait on an unconfirmed release, answered with no
  third request; a failed start whose release fails twice, holding its reservation
  until the third; a reap that joins a failed start's unconfirmed release, the release
  still tried until confirmed; a wake that waits on an unconfirmed release and fails
  before its claim, the old lease still released and claimed by another owner; a wake
  whose tenure took an old lease over and whose `spec` callback is held, another Run of
  that Unit refused `:identity_in_use` meanwhile and the old lease released once the
  callback fails; an unconfirmed release whose result reaches the host before its task
  exits, with no reservation freed and no handover to a waiting start until that exit,
  and the same with a callback's `:DOWN` that the host takes after that result and before
  the task's exit (a deterministic mailbox ordering: a monitor entry of the Run's tenure
  put into the host's state by the test, not a reproduced field race);
  callbacks stopped at reap and a callback that reaps its own Run; after a seized lease, an
  `on_lost` callback that calls `wake/2` for its own Run (it waits on its own teardown
  until a reap stops it) and one whose caller's process wakes the Run (deferred until the
  callback has ended, then answered); options (including duplicate keyword keys and
  boolean/non-atom `name` refusals in `start_link/1` and `init/1`, while accepting
  omitted or `nil` `name`) and profile refusals; `Runner` per-Run ETS table
  `:protected` access (allowing concurrent reads while external `:ets.insert`/delete
  fails with `ArgumentError`);
  Unit identities that would name another Run's streams; a Registry exit stopping the
  host; the Registry names of a host without `name`; a Run's group leader gone after its
  reap and after a normal stop of its host; a killed host whose link ends the Run's worker
  with the host's own exit reason and whose tracked Run processes, including the Unit
  and its writer, go down; child exits queued before a killed host's and a distinctive
  linked parent's exit, each preserving the parent's actual reason; a tracked engine's
  exit while the host is live, preserving the engine-derived reason before the host
  tears down the Run and remains available. In
  `incarnation_and_conditional_reap`: `status(host, ref, :with_incarnation)` and
  arity-3 `on_terminal` return the Run's opaque observation reference (distinct from the
  private control token, rejected by the internal terminal notification check, preserved
  across a confirmed renewal and on a halted engine, and distinct per reservation);
  conditional `reap(host, ref, incarnation)` from a separate process frees the reservation
  and a second conditional reap gives `{:error, :not_running}`; after removal and a fenced
  replacement on PostgreSQL and on one shared Memory namespace and Lease backend, the
  stale reference, another live ref's reference, a private token and malformed tokens give
  `{:error, :not_running}` without reaping or altering the replacement until its own
  conditional reap succeeds; at a lost start's `on_lost` barrier, the predecessor's
  observation reference is refused `{:error, :not_running}` without joining teardown or
  releasing the newer claim; an ordinary tagged reap returning
  `{:error, :release_unconfirmed}` retries with its saved reference while the reservation
  exists without the engine and frees the lease; and for tagged status concurrency (with
  positive mailbox and process ordering), a reader held after engine selection with the
  old engine's reply queued returns the old status with the old reference even after a
  fenced replacement is live, whereas a reader whose selected engine dies before replying
  gives `{:error, :not_running}` without restarting on the replacement.
- `test/elzoo/run_host_ai_test.exs`: an image part refused with no intent and no stub
  call; the key derivation, the input ID and context, and a duplicate delivery giving no
  second input; the same under `budget_rule: :pause` after the context would give another
  pause deadline; acknowledged inputs after Unit dedup eviction and a retry due after
  success; a timeout with dispatch unknown and no actual; a 70 KiB completion, and a
  small one whose tool arguments reach 32 levels, each refused `too_large`, dispatched,
  with no actual (each with its estimate still reserved and nothing committed), and the
  same deep completion one level shallower settled completed with its actual; a sink
  failure with no input and no settlement; an outcome that the engine did not take (a
  failed Unit read), sent
  again with its first context although the trusted context gives another pause deadline;
  an outcome kept across a failed route read; a
  call held past `idle_ms`; a `:begin_attempt` in the middle of a Run; with an `idle_ms`
  of 300 ms and no warm-up, a first model call that waits for the catalog load, keeping
  the Unit awake; a transcript read that holds the worker for 20 keep-alive
  touches with a call in flight: the keep-alive's interval is a quarter of
  `idle_ms`, and the Unit stays live and the call settles completed, unless the
  last touch before the Unit's sleep came more than three quarters of `idle_ms`
  before it, the declared limit, where the call settles `lost_outcome`; an idle
  Run whose Unit sleeps; a wake whose route cannot be read (immediately, and
  after a failed read) and a live delivery whose route cannot be read;
  a sink failure held during a wake's route verification; the translation table.
- `test/elzoo/run_host_profile_test.exs`: multi-provider `spec.ai` (two distinct
  `Elzoo.AiText.Provider` implementations in one Run with distinct `usage`
  conversions, distinct `Elzoo.RunHost.Ai.intent_key/3` keys, and refusal/unknown
  translation for a non-Anthropic provider); optional `spec[:effect_intent]`
  omission and validation refusals (empty/non-map, key bounds/NUL, collision with
  `spec.ai`, non-keyword, invalid `:binding`, host-owned keys); end-to-end
  `tool_call` with lease-fenced `StoreHost` activation, keep-alive past `idle_ms`,
  `reap/2`, `reap/3`, and lease-loss task teardown; `local_work` keep-alive past
  `idle_ms` and `refresh/1` `on_terminal` delivery when `AsyncWork` completes;
  `waiting_approval` (`:approval_evidence` approve, reject + duplicate refusal,
  post-terminal `:terminal`, and `:lease_lost`); and `waiting_person` (`ask_person`
  Unit sleep + `person_answer` wake via `input/5`, post-terminal `:terminal`, and
  `:lease_lost`).
- `test/elzoo/run_host_stream_test.exs`: optional `:on_stream` descriptor validation
  (omitted/`nil` starts no forwarder and leaves `provider_config` unchanged; invalid
  `:on_stream` arities/types and invalid/raising `provider_config` builders refused
  `:invalid_spec`); incremental `(meta, frame)` streaming while in flight for both map
  `provider_config` and 1-arity builder `provider_config`; slow/blocking and raising
  `:on_stream` callback isolation (provider and Run still settle `completed`);
  unconditional stream forwarder cleanup on `reap/2`, `reap/3`, lease loss, and
  disposable PostgreSQL; and oversized completion (>65,536 bytes and >32 JSON
  nesting levels) still refused `too_large` (`dispatched`, no actual) after frames
  were streamed.
- `test/elzoo/run_host_recovery_test.exs`: a same-node restart refused without a proof
  after the host's own teardown and woken with one, and a takeover by another host after
  lease expiry, whose proof observes that every process of the first host's node has ended
  (its list holds every process whose group-leader chain reaches that node's leader within
  four hops, the node's Unit and Writer from its Registry among them; the test stops them
  itself, outside
  the proof): one stub call, one `lost_outcome`, the Run failed with
  `model_call_not_completed`; lease expiry alone with no `fencing_proof` (no engine, no
  activation record, no new send, at a second wake too); on Memory, an EffectIntent
  settlement write held after its submission across the host's own confirmed teardown
  (no proof while it is held), then landed and read by the recovery that the proof
  allows; a `start_run/3` retry on an existing journal, and a fresh start interrupted
  after its `create`, each refused without a proof and started with one; the proof asked
  at each check; an activation after another owner seized the lease, and one on this
  owner's lease that a re-claim shortened past its sample; an untried intent recovered
  at wake, sent once with its outcome held until the route is verified, one whose first
  route read is held past `idle_ms` (the Unit kept awake), and a buffered completion that
  ends the Run after a route read retry (`on_terminal` called once); a
  read-only intent owner and a trapping send task stopped at teardown; fingerprint
  changes in a batch, refused first without a proof; wake dispositions; lease refusals
  on PostgreSQL and, with one shared Lease backend, on Memory.
- `test/elzoo/run_host_time_test.exs`: the deadline wakes (idle Run, both paused
  orderings, a continue that moves the timer, a wake refused for its passed pause
  operand and sent again with an operand sampled at that submission (a context whose
  window is always short), a refused wake sent again only by its timer for the current
  Attempt); engine
  reads that end by the engine's 60 s call limit (no wake until the deadline is read, no
  input after a `:begin_attempt` until its Attempt is read, a control and an input queued
  behind a cancel refused `:terminal` with no engine call, and an input, and separately a
  control, queued behind a sink completion that ends the Run, each refused `:terminal`
  with no engine call); the lease clock (a Memory clock moved past `until`, a claim that
  waits a TTL before its sample, a caller whose reading is older than a confirmed
  renewal) and lease renewal (on Memory, a Run through at least three logical TTLs of 1 s
  with driven lease and node clocks, six different applied messages, at least four
  committed renewals and four host-confirmed generations, and completion with no loss;
  on PostgreSQL, real claims, renewals and post-reply record reads with new confirmed
  generations, applied messages and completion with no loss, driving only the node clock;
  the due moment of a renewal (half the TTL, and at least 1 ms, before the deadline:
  scheduling only); a step that is not
  applied fails the test with the reply, the exits of the Run's processes, the callbacks,
  the host's lease state and the count of committed renewals, and no Store data; a seized
  lease, a renewal that commits but
  whose reply is held past the old confirmed node deadline derived from the PostgreSQL
  lease record, lost there before that reply, a renewal whose first reading after its
  reply fails, read again by a second reading task, one whose lease is seized before
  its reading and lost on the correlated post-reply reading rather than an ordinary
  expiry check, a renewal reply delayed past the caller timeout, an
  indeterminate renewal
  result that comes first and one that comes last, a worker's report of an indeterminate
  owner exit that comes first, a reap during a renewal, a reap that waits for the renewal
  job's exit, also after its result, a loss result acted on before a reap that comes right
  after it, Memory lease readings blocked at the deadline, behind a renewal's reply and
  behind a held renewal, each Run lost there with no blocked reading holding its
  teardown, a renewal whose lease a same-holder re-claim shortened before its reading,
  lost at the driven shorter node deadline derived from that actual PostgreSQL record,
  with no input and no renewal of the re-claim's record);
  on Memory, with each ordering fixed by the test (the Run owner or the Lease backend
  suspended, a reading task held, or the host's own message sent by the test): a renewal
  confirmed first and then a same-holder re-claim's shorter reading, and separately the
  re-claim's reading taken and applied before the owner's reply (confirming nothing) and
  the reading after the reply confirming the renewal, each keeping the shorter deadline;
  a same-holder re-claim with the same `until` as the renewal, committed before that
  renewal's reading, whose record the reading shows, so no renewal starts past the next
  renewal's moment; an expiry check reading the same head revision, lease time and record
  as the confirmation, later on the node, which moves the deadline so that a renewal held
  in the owner past the old deadline is still confirmed; a shorter same-holder re-claim
  read by a caller's admission and, separately, by an EffectIntent activation (granted,
  the renewal message that its reading scheduled traced at the host and starting no
  renewal, the deadline the re-claim's 1 s); a renewal whose deadline a newer reading of
  the confirmed record shortens after its confirmation, which then starts at once, once,
  and is confirmed with no loss; a reading of the renewed record taken between the commit
  and the owner's reply and delivered after the renewal became pending (the lease clock
  then failing), which confirms nothing, the Run lost at its deadline; a pending
  renewal's reading again that stays due when an older record's reading moves the
  deadline, confirming the renewal more than a second before the moved deadline once the
  lease clock can be read again;
  a pending renewal confirmed by a caller's admission reading while the host's own
  reading task is held in the backend, before the ordinary expiry check could come
  (elapsed time checked); the same, after which that held task is no longer the Run's
  obligation (`chase` cleared, the task still listed), a later admission reading of the
  lease clock moved 45 s makes the next renewal due at once, that renewal's own reading
  starts at once and waits in the suspended backend, the first held task then ends
  (killed by the test) leaving the second renewal's obligation to its own reading (the
  only one for it), which confirms it well before the expiry check; a caller's
  correlation read again after a
  same-holder re-claim moved the head between its two reads (the re-claim held 1 s), its
  reading timed at the second attempt; an activation whose status read shows an
  operator's seizure, the key seized back under this owner before its record read: lost
  with that holder, no activation record and no stub call; an admission whose live status
  has an unreadable record (the Store's next record read failed by the test) admitting
  nothing (`{:error, :unavailable}`, no loss), and, separately, one whose status shows the
  lease clock past the last confirmed until, lost on that status alone (`:expired`; that
  admission makes no record read); an admission, and separately an activation,
  whose status shows this owner's re-claimed lease past the host's confirmed until, lost
  on that status with no record read by that reader (traced: no `retention_bound/2`
  call); a claim whose first reading
  has no record (its record read failed by the test), its confirmation phase bounded by the
  host before that reading arrives; the worker, suspended with that reading queued at the
  suspended host, gets `:pending` for it, the start still unanswered and no Run owner or
  engine started; then, the backend suspended, the worker's second reading waits there with
  the start still unanswered, no owner or engine and the claim unconfirmed, and that
  reading (of the claim's record) is queued at the suspended host before the start is
  answered (which reading then confirms the claim, that one or a host expiry check's
  queued with it, is not identified); renewed past that bound with no
  input; a claim whose first reading hangs in the suspended
  backend, with no input or activation, fenced (`:expired`): the test's `on_lost`
  callback runs no earlier than 2 s (the TTL) after the test's own clock sample taken
  before it launched the task that calls the start, and no later than 2.3 s after the
  test received the notification sent from inside the claim's write (the bound itself
  counts from the host's receipt of the claim, which neither time observes; the callback
  is started before the teardown, so its time is neither a confirmed teardown nor the
  return of `start_run/3`), its start answered
  `{:error, :lease_lost}` and its reservation freed; once the backend goes on, the claimed
  lease is still this owner's and active in the Store (the lease clock stood still),
  another owner is refused, and it claims the key once the lease clock passes the
  claim's until; the same hung claim with its `on_lost` callback held while a public reap
  joins the teardown: the reap and the start are answered and the reservation freed with
  the lease backend still suspended (no lease release; the Unit directory idle), and the
  claimed lease is still this owner's
  afterwards; a claim that a same-holder re-claim replaces between its `Lease.claim`
  and the worker's first reading (the host suspended meanwhile), lost
  (`{:lease_lost, %{reason: :superseded}}`), its start answered `{:error, :lease_lost}`,
  and the newer record still this owner's and active, and the same with its `on_lost`
  callback held while a public reap joins the teardown: no release, the newer record still
  this owner's (a re-claim that the host does not recognize while the claim is pending is
  not tested; Runs says what is not guaranteed for it); on a manual `node_time` that only
  the test advances (no sleep to a node time and no assertion on real time), a pending
  renewal whose reading message (its timer fired by the test while the host was
  suspended, observed queued) found the deadline past, a reading taken 250 ms after the
  claim's on that time and queued behind it before the deadline moving the deadline on
  when the host resumes at 100 ms before the moved deadline, so no ordinary check is armed
  for it; the next reading
  of that renewal is received by the host after that reading (traced) and is the only
  reading task whose result reaches the host (every other reader held in the suspended
  backend is suspended), and it confirms the renewal; a renewal message that the host takes
  only after the deadline passed (the host suspended from before the real timer fired),
  followed by the test's reading taken a second before that deadline and delivered as an
  admission's call: the renewal starts nothing, and the first renewal call reaches the
  owner (its arrival time traced at the owner) between 2 s and 2.3 s after that reading's
  node time, and is confirmed; the test's reading with 100 ms left, delivered as an
  admission's call to the suspended host, and behind it its next reading sampled after
  that deadline, delivered both as an admission's call and as an activation's private
  `:authorize` call: answered `{:error, :unavailable}`, `{:error, :unavailable}` and the
  host's private `:denied` (the first
  reading kept, but leaving the deadline passed), the Run fenced (`:expired`); the same
  with an older reading of the test, sampled before that deadline, behind the newer one
  (both as admissions' calls, the older also as `:authorize`): it cannot move the deadline
  that the newer one put in place, so all are answered `{:error, :unavailable}` or
  `:denied` and the Run is fenced; a public `input/5` whose snapshot the running host gave
  and whose status read starts before such a deadline (the test's reading delivered as an
  admission's call to the suspended host) and returns after it (the backend suspended
  across it): the input is answered `{:error, :unavailable}`, none of its calls is among
  the worker's received messages (traced, checked once the worker has exited and every
  trace message has been delivered), and the Run is fenced once the host resumes, the
  deadline already
  passed; an activation's
  reading judged against an older confirmed until, denied with no loss once a newer
  generation is confirmed (the reading delivered by the test); an older, longer reading
  taken after the
  reply that reaches the host after a newer reading of a shorter same-holder re-claim (both
  delivered as admissions' calls to the suspended host, the short one observed queued
  before the long one is sent), leaving the confirmed
  renewal, the re-claim's newest reading and its 1 s deadline, lost there with one renewal
  in all; a renewal still pending after the newer, shorter re-claim's reading is applied
  first (that reading's mark set by the test to one taken before the owner's reply,
  standing for a reader that took its mark then and read the Store later), then confirmed
  by the older, longer reading taken after the reply: the reading tasks successfully
  suspended by the fixture remained suspended through confirmation; no other reader
  supplied a successful reading before the asserted confirmation; the deadline the
  re-claim's;
  a reading task
  (spawn-traced from the host's task supervisor before it starts) killed at the deadline
  at its start although a later reading moved the deadline, having spawned nothing, and
  the next reading task held across a reap, dead when the reap answers; a reading task's
  bound timer inactive once the host has removed the task's entry at its `:DOWN`, long
  before the deadline; a blocked reading task ended by its host's stop
  and, at once, by a reap; on PostgreSQL, a renewal held in the owner before its
  lock while the host observes a same-holder re-claim, which then appends a renewal onto
  the re-claim's record (its `until` extended) before the owner answers `:fenced` with
  that record's revision, after which no other renewal starts and `on_lost` was called
  once (no second loss message once the Run and its callbacks are gone).
  Results that the test delivers itself under a job's reference, standing for a Store
  outcome it did not produce: on Memory, a definite no-write renewal error (`:contended`)
  while the real renewal waits in the suspended owner, the test's real reading (taken
  first, after the lease clock moved 1.2 s, so that the deadline alone would have made the
  renewal due at once) delivered right behind it as an admission's call, answered before
  200 ms after the error was delivered, after which the next renewal reaches the owner
  (traced with its arrival time) after that answer, no sooner than 200 ms and no later
  than 200 ms plus 300 ms after the error was delivered; the same error with the test's
  reading that leaves 100 ms delivered as an admission's call to the suspended host, the
  host's received messages traced: the reading received before the retry's message, no
  call of `RunHost.renewal/2` by any process (local call tracing) and no renewal call at
  the owner from then until the Run is lost (`:expired`) and gone; a
  renewal result whose reply mark the test took itself, confirmed at once by a reading
  taken after that mark that reached the host first, the lease clock then failing; a
  reading task's result (a failed reading) delivered while the task is blocked in the
  Store, the task then killed at the deadline at its start; and a reading task's bound (the
  host's own message) followed by a real reading delivered as its result, which is ignored.
  Also on Memory: a pending renewal whose reading has its status but no record (the Store's
  next record read failed by the test), read again and confirmed more than a second before
  the deadline. Readings that the test takes itself (`RunHost.lease_reading/3` on the real
  Store) and delivers as an admission's call (`{:reading, …}`, answered by the host) are
  named as such above. Not tested: that the host frees a reservation or starts a release
  only after the `:DOWN` of a reading task that it killed at teardown; the host kills that
  task itself and a killed process (also a suspended one) is down at once, so that
  `:DOWN` cannot be held back behind a runnable release through a supported API; the
  reaped-reading-task test shows the task dead when the reap answers. Also not tested: an
  admission whose host call passes its 5 s limit, and a joining reap of a lost start while
  the shared Unit directory is busy. Finally, the
  several-TTL failure report given a Store whose renewal count cannot be read, which still
  carries the reply and the host observation.

Negative controls (temporary edits, each failing its named test, then reverted) are
listed in the task's pull request. These are finite scenarios, not proofs. No Cure
decision is added: the host is an OTP shell whose decisions are lookups over ai-text's own
Cure outcome table and the engine's results.

## Limits

- A start is bounded by `start_timeout_ms` (ELZ-483): a start that legitimately takes
  longer (a slow `spec` or `fencing_proof`, an engine that replays a long journal) fails
  `{:error, :start_timeout}`; such a host sets a larger value. A start deadline or a reap
  that ends a start while its lease claim is in flight (no `{:held, ...}` has reached the
  host) releases nothing, since the host never saw the claim. A claim that commits after
  that stays in the Store, this owner's, with no renewal: the ended start has no
  reservation, Run owner or worker left, and the host renews only the lease of a
  reservation it holds. It expires by its own `until`, `lease_ttl_ms` after its commit
  on the lease clock; until then another owner's claim is refused (`:active`), while this
  node's own next start or wake of the Run re-claims it at once (the active holder's
  re-claim that `state/lease` admits) and holds and releases it as usual.
  A start or wake waiting behind a teardown or a release (deferred) has no deadline until
  it starts.
- The host fences processes of its own Runs only (by their group leader; a process that
  changes its own group leader escapes it), and no Store write: every predecessor check
  rests on the caller's `fencing_proof`, which this Piece cannot check. Two hosts in one
  VM stand for two nodes in the tests; one host per node is not enforced.
- The route is read from the whole retained transcript: a Run whose history passes
  65,536 records or 536,870,912 bytes cannot be routed.
- Sink deliveries are volatile: a delivery lost with the worker leaves its slot open; no
  reconciliation of intents is supplied.
- `{:error, :lease_lost}` is admission, not a physical fence: an input already with the
  worker can reach the engine until the teardown stops it. A renewal that commits but
  whose reply comes after the Run's deadline, or whose lease cannot be read after its
  reply before that deadline, loses the Run (safe, not live). At the deadline the Run is
  fenced with no reading: a lease clock slower than the node's gets more time only from a
  live reading whose status read returned before it (`sampled_by`; the expiry check's a
  margin before it, and any admission or activation reading, which at an unchanged
  revision and lease time moves the deadline later by its later node time); a status read
  that returns after a passed deadline counts for nothing, also when it started before.
  Once a newer reading shows another lease
  record of this owner (a re-claim), the host starts no renewal of it; a renewal already
  submitted to the owner is not recalled and can still append a renewal onto the
  re-claim's record before the owner reports `:fenced` (no write-time check of the
  expected record: that would need a change of `Elzoo.Lease` or `RunApprovalRelease`).
  A live reading is correlated with its record only while the stream's head holds still
  across its two reads (five tries), and only under the full-history assumption (Leases).
- A start that the host loses (`:lease_lost`, also when no reading confirmed its claim in
  time) releases nothing, also when a reap joins it: the claimed lease stays this owner's
  in the Store until it expires there, and the key cannot be claimed by another owner until
  then. The joining reap does not wait for the lease backend to release the key, but it
  still waits for the confirmed teardown, which can wait on the shared Unit directory.
- Releases go through `Lease.release/3`, by key and owner, with no record to compare, and
  no release is conditional on a record. The host keeps a newer same-owner record that it
  recognizes while the claim is pending (the start lost as superseded, no release), and
  a start that it lost releases nothing; it cannot guarantee a same-owner re-claim that it
  does not recognize (for example one committed after the worker's last reading, before
  the host handles it, when that reading confirms the claim): a failed start that follows
  (the Run owner refusing with `:unreconciled_or_invalid_startup`, if the start reaches it
  before the host fences it), a reap, or a failed start after the confirmation can release
  it by key. Untested. Re-claims of a Run's key under the host's owner by anything else
  are outside the supported profile.
- The host does not check which clock a lease reading was taken on: a reading's `t0` and
  `sampled_by` are plain numbers. Every reading that the host itself, its worker or business
  admission takes is on the host's `node_time`; a reading taken on another clock and handed
  to the host by hand (`lease_reading/3` on a host with a manual `node_time`, for one) would
  be judged against the wrong deadline. No public call accepts a caller's reading.
- An admission waits for the host's answer in a `GenServer.call/2` with its default 5 s
  limit: a host that takes longer makes `input/5` or `control/5` exit with that timeout
  instead of returning `{:error, :unavailable}`.
- A provider request already on the wire is not recalled by a teardown.
- The keep-alive touches the Unit through the directory. A directory busy for longer
  than three quarters of `idle_ms`, for example while it waits for a busy Unit to
  shut down, can still let a Unit sleep under a call in flight. Reopening the Unit
  then settles that call as `lost_outcome`.
- An engine call that ends only by the engine's 60 s call limit holds the worker that
  long: a due wake, an input after a control, and a caller's input or control after any
  engine input whose read failed, wait for it.
- A Run waits until a deadline on the node's timers; the engine clock must run in real
  time for the wake to come on time.
- Telemetry is OTP diagnostics and the Logger warnings above; no event, no payload.
- Observation references from `status(host, run_ref, :with_incarnation)` and arity-3
  `on_terminal` are local and volatile (not durable; callback delivery is not durable),
  and are not lease revisions, Attempt IDs, `run_ref`, authority credentials, transport or
  write fences, or evidence about an in-flight external effect (nor does a halted status
  prove whether an external effect occurred).
- Live `:on_stream` delivery is volatile and non-blocking via an unlinked per-Run stream
  forwarder under the Run's group leader (trapping exits and respawned if killed while
  non-terminal). While a slow or blocking `:on_stream` sink holds the forwarder, its
  process mailbox is unbounded until teardown (`reap/2`, `reap/3`, or lease loss) kills
  the forwarder.

## Changes

- **2026-12-24:** added `reservation(host, run_ref)`, a read-only snapshot of the
  host's reservation for a Run: `:none`, `{:ok, :starting}`, `{:ok, :live}` or
  `{:ok, :stopping}`. Before, a caller could not tell a Run that the host is still
  starting (by `start_run/3` or by `wake/2`) or still tearing down from one that it
  does not hold: every read of the live engine answered `{:error, :not_running}` for
  both. Additive: no
  existing call, answer, option or stored format changes.
- **2026-12-23 (breaking):** the Run's worker hands a local work outcome to the engine
  on a terminal Run too, after the same lease admission, as it already does for AI
  outcomes and wakes. Before, `Runner.local/2` gave no input once the worker had seen the
  Run terminal, so local work that a request-cap stop retains (run-engine: its task runs
  on and its own outcome settles it) kept its slot `running` until its deadline, and its
  result was lost. **What breaks:** after any terminal outcome a local work outcome that
  arrives while the Run is still live in the host is one more engine input. For a slot
  that a request-cap stop retains it settles the slot. For a slot that the end of the Run
  closed (the engine cancels its task) the task's one late offer is now committed to the
  Unit journal as a protocol input that the engine classifies late; it changes no slot,
  Budget or result. **How to move:** nothing, unless you count Unit journal rows after a
  terminal outcome: expect that one late input per local work task that was running at
  the end of the Run.

- ELZ-578 (2026-12-05). When a tracked child's exit reaches the Run worker first
  and the host is already dead, the worker monitor reports the host's exit reason.
  Consumers that interpreted the child-derived reason in this race can handle the
  host's actual reason instead, including `:killed` for a killed host.

- ELZ-506 (2026-12-03): additive, non-breaking. A new optional host option `node_time`,
  a test seam for the host's node time and lease timers (Start), and a new public
  function `Elzoo.RunHost.lease_reading/5`, which takes a reading on a given `node_time`
  module; `lease_reading/3` is unchanged. No accepted input is refused and no stored
  format changes. How to move: nothing.
- ELZ-483 (2026-12-02): breaking. A start or wake is bounded: the new optional
  `start_timeout_ms` (1..86,400,000, default 60,000) ends a Run that has not been
  announced started by then as a failed start, `{:error, :start_timeout}`, releasing
  what it claimed or inherited; a start used to wait for ever (a `spec` or
  `fencing_proof` callback that blocks, a route read that stays transient), holding its
  slot, its caller and, after the claim, its lease. `reap/2` and a matching `reap/3` of a
  starting Run, which answered `{:error, :not_running}` and changed nothing, now end it
  by the same teardown, and the start's caller gets `{:error, :reaped}`. A local work
  outcome that AsyncWork offers before the Run is announced started is now held with the
  AI deliveries and given once the Run is live; it was dropped, leaving its slot running
  until its deadline. README "Consumer callbacks" lists the bound of every consumer
  function. What breaks: a start slower than `start_timeout_ms` now fails, and a reap
  during a start now tears it down. How to move: a host whose starts can legitimately
  take longer (a slow `spec` or `fencing_proof`, a very long journal) sets
  `start_timeout_ms`; a caller that reaped while a start was running and relied on
  `:not_running` to leave it alone checks `status/2` first. No stored format changes.
- ELZ-451 (2026-11-30): additive, non-breaking. Added cold read entrypoints
  `Elzoo.RunHost.read_result/4` and `Elzoo.RunHost.read_transcript/4` delegating to
  `Elzoo.RunEngine.read_result/3` and `Elzoo.RunEngine.read_transcript/3` without
  reserving a `max_runs` slot, claiming a `Lease`, calling `fencing_proof`, or starting
  any `RunEngine`, `Unit`, `Runner`, `AsyncWork`, or `EffectIntent` process. Enforces
  exact spec, profile, scope, limits, payload-bound, and retention validation parity,
  returns identical results/transcripts for completed, reaped, and sleeping Runs and
  `{:error, :not_found}` when absent, and leaves live `result/4` and `transcript/4`
  (including `{:error, :not_running}` when not live) unchanged. What breaks: nothing.
  How to move: call `RunHost.read_result/4` and `RunHost.read_transcript/4` to read
  persisted Runs without waking or reserving a host slot.
- ELZ-449 (2026-11-30): added optional non-blocking `:on_stream` (arity-2 `fn meta,
  frame -> _ end`) callback hook on `spec.ai` descriptors, backed by a per-Run stream
  forwarder process under the Run's group leader (unconditionally stopped on `reap/2`,
  `reap/3`, and lease loss), injecting a non-blocking emitter into map or 1-arity
  builder `provider_config` while leaving `provider_config` unchanged when `:on_stream`
  is omitted/`nil`, isolating slow/blocking/raising callbacks without altering durable
  settlement, 65,536-byte / 32-level payload bounds, or lease fencing. What breaks:
  nothing (`:on_stream` is optional and defaults to `nil`). How to move: add
  `on_stream: fn meta, frame -> ... end` to any `spec.ai` descriptor.
- ELZ-448 (2026-11-30): expanded the admitted `spec.bindings` kinds to include
  `tool_call` and `local_work` (still refusing `model_call`, Resource kinds and
  `wait_event` with `{:error, :outside_profile}`); added optional
  `spec[:effect_intent]` (validated against `spec.ai` key collisions, host-owned
  keys and invalid bindings, and provisioned with lease-fenced `StoreHost`
  activation and the Run's `task_supervisor`); extended `observe/2` `in_flight`
  tracking to `tool_call` and `local_work` and scheduled `refresh/1` polling while
  `local_work` is in flight; forwarded `:approval_evidence` through `control/5`
  (removing the `:outside_profile` refusal); and added multi-provider `spec.ai`,
  `tool_call`/`local_work`, `waiting_approval` and `waiting_person` end-to-end
  tests. What breaks: nothing (existing specs without `:effect_intent`, existing
  bindings, and all lease-fencing, incarnation-bound `reap/3`, route-verification
  and `fencing_proof` contracts are unchanged; callers that previously relied on
  `control/5` returning `{:error, :outside_profile}` for `:approval_evidence` or
  `start_run/3` refusing `tool_call`/`local_work` now get them admitted). How to
  move: pass `"tool_call"` / `"local_work"` in `spec.bindings`, optional
  `effect_intent` startup options in `spec[:effect_intent]`, and submit
  `:approval_evidence` via `control/5` or `person_answer` via `input/5`.
- ELZ-438 (2026-11-29): added `status(host, run_ref, :with_incarnation)`, optional
  arity-3 `on_terminal.(run_ref, outcome, incarnation)`, and conditional
  `reap(host, run_ref, incarnation)` using a per-reservation opaque local observation
  reference distinct from the private worker-control token. What breaks: nothing
  (`status/2`, `reap/2`, arity-2 `on_terminal`, `start_run/3`, `wake/2`, `on_lost`, and
  existing deferred-release and reconciliation keys are unchanged). How to move: pass an
  arity-3 `on_terminal` callback or call `status(host, run_ref, :with_incarnation)` and
  pass the returned reference to `reap(host, run_ref, incarnation)` when reaping from a
  delayed observer instead of falling back to unconditional `reap/2`.
- ELZ-576 (#1072). AI outcomes and timer wakes under `budget_rule: :pause`
  sample the trusted pause deadline after forwarding readiness and immediately
  before submission. The pause window now starts after a confirmation read,
  which can prevent a first-send refusal or retry. An uncertain submission
  retains the exact ID, frame and context. A definite pre-append pause deadline
  refusal permits a fresh operand at the next submission.
- **2026-12-10 (breaking):** `RunHost.terminate/2` now batches group-leader teardown
  into single-pass `Process.list/0` scans across all live Runs rather than O(Runs *
  Processes), `RunHost.unit_processes/2` recursively collects linked descendant
  processes (including Unit `Writer` children) so `stop_unit/1` awaits the whole
  Unit subtree, `Runner.submit/3` now enforces lease admission before forwarding AI
  outcomes and wake inputs (still permitting late host inputs on `:terminal` Runs
  while blocking `:lease_lost`), `Runner.admit_lease/1` classifies host call timeouts
  as retryable `:unavailable` rather than silently dropping outcomes, and
  `Runner.local/2` logs non-terminal lease-admission refusals. **What breaks:** host
  inputs (AI outcomes and timer wakes) now take a lease-admission reading through the
  host before calling `RunEngine.input/4`, and are refused if the lease is lost.
  **How to move:** expect lease-admission readings on host-forwarded inputs and rely
  on recovery (`wake/2`) after lease loss.
- **2026-12-14 (breaking):** `wake/2` now refuses improper `run_refs` lists with
  `{:error, :invalid_run_refs}` instead of crashing the shared Host process,
  `start_run/3`, `read_result/4`, and `read_transcript/4` refuse struct `spec` or
  struct nested fields (`gate`, `effect_intent`, `ai`, `bindings`, `provider_refs`,
  `budget`, `schemas`) with `{:error, :invalid_spec}`, and `{:admission, run_ref}`
  now returns the lease snapshot for terminal Runs (`admission: :terminal`) so both
  `Runner.submit/3` and `RunHost.input/5`/`control/5` verify lease ownership instead
  of bypassing `LeaseCheck` (`Runner.submit/3` previously forwarded late inputs even
  after lease seizure); if the worker has already exited while the host still holds
  the Run as `:terminal`, caller `input/5` and `control/5` now return
  `{:error, :not_running}` rather than `{:error, :terminal}`. **How to move:** pass
  proper lists to `wake/2` and plain maps for Run specs; expect `{:error, :lease_lost}`
  (and Run loss) or `{:error, :not_running}` (when the worker has exited) rather than
  `:terminal` / unguarded submission when a terminal Run's lease was seized before
  `reap/2`.
- **2026-12-15 (breaking, Proposal #1737, #1750):** `Elzoo.RunHost.Runner` now creates
  its per-Run ETS table `:protected` (matching `Elzoo.RunHost`) so only the owning
  `Runner` process can insert or delete `:attempt`, `:stream_forwarder`, and
  `:in_flight` entries while readers keep concurrent read access, and
  `Elzoo.RunHost.start_link/1` and `init/1` now refuse duplicate keyword keys
  (including duplicate `:name`, eliminating the GenServer vs. Registry name
  split-brain) and boolean (`true`/`false`) or non-atom `:name` options with
  `{:error, :invalid_options}` (omitted `:name` and `name: nil` remain accepted for an
  unnamed host whose Registries are named after `owner_id`). **What breaks:** callers
  passing duplicate keyword keys or `name: true`/`name: false` to
  `Elzoo.RunHost.start_link/1` (or `Elzoo.RunHost.init/1`), and same-VM processes
  attempting to mutate a `Runner` ETS table directly, are now refused (or raise
  `ArgumentError` on external ETS writes). **How to move:** pass unique keyword option
  keys with a non-boolean atom `:name` (or omit `:name` / pass `name: nil`), and
  observe Run state through `Elzoo.RunHost` APIs instead of mutating internal ETS
  tables.
