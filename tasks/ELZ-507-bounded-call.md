# ELZ-507 — runtime/bounded-call: run one function in another process under a time bound, never linked to the caller

- Dependencies: none

## Outcome and scope

New Piece ID `runtime/bounded-call`, a runtime capability Piece. Before the
claim the coordinator publishes its `planned` `registry/catalogue.json` row
and its `docs/plans/release-plan.json` `entries` row with this task's job. This
new Piece is the job's one primary output.

It is written from the properties below. Two published tasks are its references, not its dependencies: the guards of ELZ-478 in `integration/ai-embedding` and of ELZ-480 in `integration/ai-batch`, as reading. It does not change
`integration/ai-batch`: that Piece moves to this one in its own adopt task
(ELZ-513), whose acceptance runs ELZ-480's tests on this Piece with only the
child-vs-guard adaptations named there.

### Why a Piece (capability model, admission rules 1-6)

1. **Responsibility and caller.**
   - Responsibility: run one function in another process under a time bound,
     so that a caller gets one result and keeps no trace of the call.
   - Callers, each with a published issue or task:
     - `integration/ai-batch` (#1195, ELZ-480);
     - `integration/oauth-client` (#1214);
     - `integration/webhook-out` (#1215);
     - `integration/notification` (#1216);
     - `assembly/http-job` (#1217);
     - `integration/ai-text` (ELZ-473);
     - `integration/ai-embedding` (ELZ-478);
     - `integration/object-store`;
     - `delivery/provider-stream`.

   `core/payload-schema` and `assembly/durable-job` keep their own guards,
   which have different requirements (`core/payload-schema` bounds work by reductions and heap, not time; `assembly/durable-job`'s cancel write must outlive its caller under the Assembly's Task.Supervisor).
2. **Interface and invariant.** Below.
3. **Reuse check.** OTP and Elixir give part of it, not all:
   - `Task.async/1` + `Task.yield/2 || Task.shutdown/2` links the task to the
     caller. It leaves `{:EXIT, pid, :normal}` in a caller that traps exits,
     and a killed task kills a caller that does not trap exits. Both were
     reproduced in five Pieces (#1195, #1214-#1217).
   - `Task.Supervisor.async_nolink/3` + `Task.yield || Task.shutdown` has no
     link, but the work outlives a caller that dies.
   - Neither releases a bounded supervisor's slot before the call returns
     (ELZ-274).

   The missing policy is the part Elzoo owns. It took several review rounds to
   get right in ELZ-470 and ELZ-480, and each private copy needs its own review
   and its own fix for every later defect.
4. **Split test.** One invariant (no link, no trace, bounded, stopped with the
   caller) behind one interface, in two variants that differ only in who owns
   the work's process.
5. **Failure and evidence.** The dangerous paths are each tested below with a
   negative control: a leftover message, a caller killed through a link, an
   orphan after the caller's death, a slot still held at return, and a late
   start that runs the function.
6. **Composition record.**
   - Piece dependencies: none.
   - Providers: `elixir`, `otp`.
   - Effects: none of its own. The function may do anything; the Piece claims
     nothing about what the function did when its result is a failure.

### Interface

`Elzoo.BoundedCall.run(fun, timeout_ms)`,
`Elzoo.BoundedCall.run(fun, timeout_ms, supervisor: sup)` and
`Elzoo.BoundedCall.run(fun, timeout_ms, supervisor: :owner)`:

- `fun` is a zero-arity function.
- `timeout_ms` is an integer in 0..4_294_967_295. Anything else raises
  `FunctionClauseError` in the caller before any process starts.
- With `supervisor:`, `sup` is a `Task.Supervisor` (pid or name), or the atom
  `:owner`. No other option is accepted.
- `supervisor: :owner` uses the head of the caller's `$ancestors`.
  - If that head is a pid of a live `Task.Supervisor` (its `$initial_call`
    is `{:supervisor, Task.Supervisor, 1}`, read with
    `:erlang.process_info/2` and without calling it), `run` behaves as
    `supervisor: that_pid`.
  - If that returns `{:error, :not_started}`, `run` runs the plain variant
    with the remaining time of `timeout_ms` (at least 0), and `fun` runs
    once.
  - In every other case it runs the plain variant: no `$ancestors` list (a
    value that is not a list included), no head, a head that is not a pid
    (a name), a dead pid, a remote pid (whose `$initial_call` cannot be
    read), any other process, or a lookup that raises or exits.
  - `:owner` never returns `{:error, :not_started}`.
- With `supervisor:` a pid or a name, `run` first resolves a name with
  `GenServer.whereis/1` (an atom, `{:global, _}`, `{:via, _, _}` or
  `{name, node}`). A local pid is then checked, without calling it, by the
  same `$initial_call` check; if it is not a live `Task.Supervisor`, the
  result is `{:error, :not_started}`, `fun` never runs, and no message is sent
  to that process. A name that resolves to nothing is `{:error,
  :not_started}`. A lookup that raises or exits (a `{:via, mod, _}` module's
  `whereis_name/1`) gives `{:error, :not_started}`.
  A remote pid, and `{name, node}` for another node (which
  `GenServer.whereis/1` returns unchanged), are not checked and are used as
  given. The work then runs on that node. Every atom other than `:owner`,
  `nil` included, is a name: one that is not registered gives
  `{:error, :not_started}`.
- Check, then call: `start_child` is sent to the local pid that was resolved
  and checked, or to the remote value as given, never to a local name again.
  A name registered anew in between cannot redirect the call to an unchecked
  process. A pid that dies in between gives `noproc`, which is already
  `{:error, :not_started}`; so is an exit of the call to a remote value
  (`{:nodedown, _}`).

The result is one of:

- `{:ok, value}`: `fun` returned `value`;
- `{:error, :crashed}`: `fun` raised, threw or exited, or its process ended
  before it answered (a kill included);
- `{:error, :timeout}`: the deadline, `timeout_ms` after the call (start
  included), passed before `fun` answered; a supervised work that answers
  inside the 500 ms window after the deadline gives its answer instead
  (P4);
- `{:error, :not_started}`, supervised variant only: the supervisor was absent
  or at `max_children`, the value did not resolve to a live `Task.Supervisor`
  (the rules above), or the start did not commit (`start_child` exited,
  answered anything other than `{:ok, pid}` with a pid, or the replied pid
  did not identify itself, P8c); `fun` never ran. The start passes
  `restart: :temporary` and `shutdown: :brutal_kill`, so a supervisor's
  deprecated `restart:` default does not refuse it.

No exception text, exit reason or value is logged or returned in any failure.
When the Piece ends a supervised work it asks the supervisor to end its own
child (`terminate_child/2` on a child started with `shutdown: :brutal_kill`),
which a responsive supervisor does without a supervisor report. The work is
killed directly only if it has not ended 500 ms later, so a slow supervisor
cannot keep it running; that kill, a `fun` that kills itself and a work
killed from outside are reported by the supervisor on a host with
`handle_sasl_reports: true` (a Limit).

### Properties (the Contract)

1. **P1 No link.** The caller is never linked to any process of the call. The
   caller's trap-exit flag is never read or changed.
2. **P2 No trace.** When `run` returns, the caller's mailbox holds no reply,
   `:DOWN` or `:EXIT` message from the call, and no monitor of the call
   remains.
3. **P3 A failure is a result.** A raise, throw or exit in `fun`, or a kill of
   its process, is `{:error, :crashed}`, and the caller survives it.
4. **P4 Bound.** The deadline, `timeout_ms` after the call, starts the
   stop. At the deadline the caller sends the guard a stop in every phase,
   before or after the start was reported, and the guard also holds the deadline itself in every phase
   (its start, its identification, before the go and while the work runs),
   so a caller that cannot act on time does not delay the stop. The guard
   sends the go only if, when it decides to, the deadline has not passed
   and no stop has come; a start still pending at the deadline ends as
   `{:error, :timeout}`. A plain work is killed when the guard acts on the
   stop. A supervised work is first asked to end through its supervisor
   (`terminate_child/2`, in a helper that the guard does not wait on), the
   guard takes the work's `:DOWN` (one already in its mailbox first), and
   kills the work directly if it has not ended 500 ms after asking. So under
   ordinary scheduling a supervised work may still run for up to that
   500 ms window after the deadline, and an answer or crash it produces
   inside the window is returned. The guard ends the work before it
   reports. A result or crash that the guard received before it read the
   stop, or that reaches it behind the stop or inside the window, is
   returned as `{:ok, value}` or `{:error, :crashed}`. A work that ended
   without its own answer, whoever ended it, gives `{:error, :timeout}` once
   the stop has been read. An answer the guard has already reported is
   returned even when the release after it is cut by the caller's second
   bound (P6a). On the stop path the guard reports after its release, which
   its cleanup bound ends 2,000 ms before the caller's second bound, so that
   answer is returned unless the guard is suspended past its cleanup bound
   or killed during its cleanup.
5. **P5 The caller's death stops the work.** When the caller goes down, the
   work's process is ended (by `sup`'s `terminate_child/2`, or a kill). A
   guard whose start is still pending (a slow lookup, a busy or silent
   supervisor) ends at once and kills its start helper, which a lookup that
   traps exits cannot stop, and a start that the supervisor performs later
   finds the guard gone and runs nothing. If the guard is killed from
   outside while its start is pending, the caller kills the helper once the
   guard has told it the helper's pid; a helper whose lookup traps exits
   and that was not yet reported, or whose guard and caller are both lost,
   ends only when its lookup returns (a Limit, 23m).
6. **P6 Down before return.** `run` returns only after the work's process has
   ended. After `run` returns, `fun` never starts later. In both variants
   the guard watches the work through a monitor that the work cannot
   remove, and takes the work's end and answer from that monitor's
   `:DOWN`; the link to the guard serves the identification (P8c), P6b, the
   late start and the uncommitted-child scan.
   - **P6a Return time.** `run` returns within `timeout_ms` plus the time to
     kill the work and see it end, and, in the supervised variant, plus the
     time `sup` takes to answer `terminate_child/2`. A start still pending in
     `sup` at the bound is not waited for: the guard ends without
     waiting for the start, and the late start runs nothing (below). In
     every case `run` returns within `timeout_ms` plus 5,000 ms, the caller's
     second bound, whatever the guard, the work or the supervisor does:
     every wait of the caller after the deadline, and its own release after
     a guard death (P6b), ends by then. If the guard has neither reported nor
     ended 4,000 ms after the stop, the caller kills the work it was told of
     and sees it end, then kills the guard, and returns `{:error, :timeout}`
     without the release confirmed; the slot is then freed when `sup` reads
     the work's exit, which a host that handles SASL reports sees as a
     supervisor report. A work inside a long native call ends only when that
     call returns; past the second bound the caller returns without having
     seen it end. No wait of the guard on `sup` holds it past its cleanup
     bound, 2,000 ms before the caller's second bound. A `sup` that does not
     answer `terminate_child/2` delays the return by at most the second
     bound; that is a Limit.
   - **P6b Guard death.** If the guard ends without reporting (a kill from
     outside included), `run` returns `{:error, :crashed}` after the caller
     has ended the work that the guard reported to it: under `sup` it asks
     `sup` to end the work (`terminate_child/2` in a process the caller
     watches, so a silent `sup` cannot hold it) and kills the work if it has
     not ended 500 ms later, each wait within the caller's second bound
     (P6a), so a `fun` that traps exits ends too, and
     no `:DOWN` or `:EXIT` stays in the caller. A work that was never
     reported never had its go, and it ends through its link to, or monitor
     of, the guard. A work whose caller is gone too ends through its link to
     the guard, unless its `fun` traps exits or has removed its links: then
     no process is left that ends it (a Limit). In the supervised variant, a `sup`
     that has died before `terminate_child/2` counts as having removed the
     child.
7. **P7 `$callers`.** The work's process has the caller at the head of
   `$callers`, as a `Task` would, so ownership-based test doubles (Ecto
   sandbox, `Req.Test`) work.
8. **Supervised variant.** The work's process is a child of `sup` while it
   runs, so `sup`'s `max_children` counts it. Before `run` returns,
   `Task.Supervisor.terminate_child/2` of that child has returned (an
   `{:error, :not_found}` answer means the supervisor already removed it), so
   the slot is free at return (the ELZ-274 property).
   - A start that `sup` performs after the call has returned must not run
     `fun` and must log nothing. The child's first act is
     `try do Process.link(guard) catch _, _ -> :gone end`, followed by the
     P8b monitor of the guard. A late start finds the guard gone through
     either (`:gone`, the link's exit signal, or the monitor's immediate
     `:DOWN`) and returns at once without running `fun`, and nothing is
     logged (the child may end `:noproc` through the link's exit signal,
     which produces no report). (An unguarded `Process.link/1` to a dead
     guard raises `noproc`, and the Task then logs an error report with the
     reason and the function.) The link also ends the work when the guard
     dies and no caller is left to end it (P6b), it lets the guard find an
     uncommitted child (P8b), and it is part of the work's identification
     (P8c).
   - The guard watches the replied pid with a monitor from the start reply
     on (which sends it nothing), takes it as the work once it has
     identified itself (P8c), and keeps that monitor before it sends the go,
     taking the work's end, and its answer, from that monitor's `:DOWN`. A
     work that ends before it identifies itself (for example `sup`'s
     orderly-stop `:shutdown`, a third-party `terminate_child`, or a killed
     `sup`) is a start that did not commit, and `run` returns
     `{:error, :not_started}` at once; one that ends after it gives `:noproc` or its exit reason. The
     guard monitors rather than links the work: the monitor keys its watch to
     a private reference and gives exactly one notice, where a guard-side
     link to a work that had already linked and died would add a duplicate
     `{:EXIT, work, :noproc}` behind that work's real exit.
8b. **P8b Single start (supervised variant).** The work's process monitors
   the guard before waiting for the guard's go, and runs `fun` only on that
   go (demonitoring with `:flush`), which the guard sends only after
   `start_child` returned `{:ok, pid}` with a pid, after that pid has
   identified itself (P8c) and after the guard has taken its own monitor of
   it. Any other answer of `start_child`, `{:ok, non_pid}` included, is a
   start that did not commit. On the guard's `:DOWN` while waiting,
   the work's process returns at once without running `fun` and logs nothing.
   So if `start_child` exits after `sup` spawned the work (for example
   because `sup` died before it replied, or on a remote disconnect), no go is
   sent, the work's process ends on the guard's `:DOWN` (even when the guard
   exits `:normal`) without running `fun`, and the result is
   `{:error, :not_started}`, so "fun never ran" stays true. Because
   `start_child` returned no pid, the guard finds such a child through the
   child's first-act link. Before it reports `:not_started`, the guard sends
   each work process linked to it a `:shutdown` exit signal (which a
   supervisor does not report), waits for its end and releases its slot
   with `terminate_child/2` in a helper, within its cleanup bound, through
   the supervisor that the start helper had resolved (also when that helper
   was killed before its answer). So that child is gone at return, and with
   a supervisor that answers, its slot too. A
   child that links only after that scan ends asynchronously, on the
   guard's exit (an exception to P6's synchronous wait, alongside P6b). This
   completes property 8's late-start rule for a start whose
   outcome is unknown at return, and it makes the adopters' plain run after
   `:not_started` the only run.
8c. **P8c Identification of the work (supervised variant).** The guard
   sends the go to, signals and waits for only a process that has
   identified itself as this call's work: the work's first act, after its
   link to the guard, sends the guard `{ref, :work, self()}` with the
   call's work reference, and the guard takes a pid as the work only if that
   message names it and that pid is linked to the guard. Meanwhile the guard
   watches the replied pid with a monitor, which sends it nothing, so a work
   that ends before it identifies itself ends the wait at once. A start
   reply `{:ok, pid}` whose `pid` is not the process that so identifies
   itself (another process identifies itself, none does before the deadline
   or the caller's stop, or it ends first) is a start that did not commit:
   `{:error, :not_started}`, `fun` never ran, the named process receives no
   message and no exit signal, and an identified child is ended and its slot
   freed before the return, as for P8b's uncommitted child. This protects
   against a reply that names another process by mistake. It does not make a
   hostile supervisor safe: a supervisor receives the start function, which
   holds the work's reference, and runs the work, and it is trusted (an
   Assumption). The guard's reports to the caller carry a second reference
   that the start function does not hold, so a report forged to the caller
   is not taken, and every wait of the caller stays bounded either way
   (P6a).
9. **P9 Explicit forms only: an orderly stop of `sup` waits for the work.**
   This holds with `supervisor: sup`, and with `supervisor: :owner` when it
   resolves to a supervisor.
   - The work's process is `sup`'s child. On a stop of `sup` by
     `Supervisor.stop/1`, by its parent's stop or by its parent's death,
     whatever the child shutdown, the stop returns, and `sup`'s `:DOWN`
     arrives, only after the work's process has ended.
   - Cost: one child slot of `sup` per call in flight. If the caller also
     runs under `sup`, `max_children` caps concurrent calls at about half.
   - Limits: a direct kill of `sup` does not wait (the work's process then
     gets the link signal: it ends unless it traps exits, and otherwise the
     guard stops it at the bound or on the caller's death); `:owner` that
     falls back to the plain variant gives no P9.
   - The plain form takes no slot of any supervisor, and P9 does not apply
     to it.

One mechanism with these properties (the shape of ELZ-478's and ELZ-480's guards as reading, extended as above):

- the caller starts a guard with `spawn_monitor/1` and waits for its result or
  `:DOWN`; at the bound, if the guard has not reported a started work process,
  the caller kills the guard and waits for its `:DOWN`; otherwise it sends the
  guard a stop;
- the guard traps exits, monitors the caller and runs the work in a process
  linked to the guard (started under `sup` in the supervised variant, with
  `restart: :temporary` and `shutdown: :brutal_kill`); in the supervised
  variant a helper linked to the guard resolves and checks `sup` and makes
  the start call, while the guard waits for the helper's answer, the
  helper's death (`:not_started`, released through the supervisor the
  helper had resolved, if it had), a stop, the caller's `:DOWN` or its
  deadline, and on any of the last three kills the helper (which a lookup
  that traps exits cannot stop), sees it end, and ends at once, so that a
  start `sup` performs later finds the guard gone; the guard sends the
  caller the helper's pid, and once it has, the caller kills the helper if
  the guard is killed from outside meanwhile; once the start returned `{:ok, pid}`
  the guard watches that pid with a monitor, takes it as the work only when
  it has identified itself (P8c), checks the caller, a stop and the
  deadline, and then sends the go; it takes the work's `:DOWN` (the answer),
  a stop, the caller's `:DOWN` and its own deadline in arrival order; it
  reports an answer at once and then releases the slot, and on a stop, its
  deadline or the caller's death it asks `sup` to end the child
  (`terminate_child/2` in a linked helper, which `sup` does not report),
  takes the work's `:DOWN` (one already in its mailbox first), kills the
  work directly if it has not ended 500 ms after asking, and reports; no
  wait on `sup` holds it past its cleanup bound, 2,000 ms before the
  caller's second bound; its reports to the caller
  carry a reference that the start function does not hold;
- the guard reports only after the work has ended, and, under `sup`, only after
  `terminate_child/2` has returned.

### Files and index

- `pieces/runtime/bounded-call/`:
  - `lib/elzoo/bounded_call.ex`;
  - `test/elzoo/bounded_call_test.exs`;
  - `examples/elzoo/bounded_call.exs`: both variants, with a trapping caller
    showing an empty mailbox;
  - `README.md`, with Interface, Properties, Limits and Grounding sections;
  - `piece.json`, with `kind: owned`, `providers: ["elixir", "otp"]`,
    `dependencies: []`, the contract, the limits, the test, upstream and
    assumption grounding, and operations (telemetry `planned`; config and
    control `not_applicable`).
    The `upstream` grounding names Elixir `Task.Supervisor.start_child/3` and
    `terminate_child/2`, `GenServer.whereis/1`, `DynamicSupervisor` child
    termination waiting, and the `$ancestors`, `$initial_call` and `$callers`
    dictionary keys, plus OTP `spawn_monitor/1`, links, monitors and
    `Process.exit/2` with `:kill`.
- README Limits:
  - the bound stops the BEAM process, not an external effect it started;
  - a failure result proves nothing about what `fun` did;
  - the bound is wall-clock on a loaded node;
  - no retry, queue or result cache;
  - the caller's death is seen through a monitor, so the work may run briefly
    after it;
  - a supervisor that does not answer delays the supervised variant's return.
  - a remote supervisor across a network partition: the result depends on
    when the guard sees `:noconnection`: before the start committed it is
    `{:error, :not_started}`, as the running work's `:DOWN` before a stop it
    is `{:error, :crashed}`, and as a bare `:DOWN` taken after the stop it is
    `{:error, :timeout}`; in every case a remote work whose `fun` traps exits can keep running there, and
    its slot release is not confirmed; a caller should treat that slot as
    possibly held until the node is reachable again and the supervisor has
    removed the child;
  - a remote `{name, node}` is used as given for the release too, so a name
    rebound on that node between the start and the release can make
    `terminate_child/2` reach another supervisor; for a remote supervisor
    whose name can be rebound, pass its pid, not its name;
  - sends and signals to a remote node can suspend the sender while the
    distribution buffer is full, and a receive deadline does not run
    meanwhile; with a remote supervisor the bounds hold only as far as the
    distribution channel lets the guard and the caller run;
  - these remote cases are not covered by a test, because they need a
    second node;
  - a `sup` that does not end its child within 500 ms of being asked has
    the work killed directly, which it reports as a `:killed` child exit on
    a host that handles SASL reports (as it does for a `fun` that kills
    itself or a work killed from outside); a `sup` that does not answer
    `terminate_child/2` delays the return by up to the second bound, past
    which the release is not confirmed;
  - a work inside a long native call ends only when that call returns;
  - a `fun` that traps exits or removes its links, while its guard is killed
    from outside and its caller is gone too, is ended by no one;
  - when the guard and then the caller are both lost while the caller's own
    release after the guard's death waits on a suspended supervisor, the
    process that holds that `terminate_child/2` call stays blocked until the
    supervisor answers or dies, and a work whose `fun` traps exits may keep
    running as long (the Limit above for a trapping `fun` whose guard and
    caller are gone); a work that does not trap exits has ended through its
    link to the guard. The same lifetime limit applies to a start helper whose
    lookup traps exits: if the guard is lost before it has told the caller the
    helper's pid, or the guard and the caller are both lost, no process is
    left that kills it, and it ends only when its lookup returns;
  - a hostile supervisor is out of scope: it receives the start function,
    which holds the work's reference, and runs the work (P8c);
  - the Limits of the properties above: a late start, an uncommitted child
    that links after the guard's scan, and a start still pending at the
    bound end after the return.
- In the last commit:
  - the catalogue row: `status: ready`, `manifest`;
  - the `entries` row: `manifest`, `manifest_sha256`, `note` equal to the
    `contract`, `disposition: ready-contract`;
  - the generated `LEDGER.md`, `docs/plans/views.md` and
    `docs/plans/dependencies.mmd`, regenerated from current `main`.

Paths: `pieces/runtime/bounded-call/**` (new), its catalogue row, its
`entries` row, and the generated files.

## Acceptance

Tests of this Piece. Every scenario runs for both variants unless it names
one. Holds are by message (a `fun` that waits for `:go`), not by sleep. A
30,000 ms wait is only the failure bound.

1. **`returns_value`**: `run(fn -> 42 end, 1_000)` is `{:ok, 42}`.
2. **`no_trace_after_value`**: in a process that traps exits, 500 calls that
   return. Afterwards its mailbox holds no `{:EXIT, _, _}`, no
   `{:DOWN, _, _, _, _}` and no `{reference, _}`;
   `Process.info(self(), :monitors)` is `{:monitors, []}`; `:trap_exit` is
   still `true`.
3. **`no_link`**: while `fun` is held, `Process.info(caller, :links)` contains
   no process of the call.
4. **`crash_is_result`**: a `fun` that raises, one that throws, one that runs
   `exit(:boom)`, and one that runs `Process.exit(self(), :kill)`.
   - Each gives `{:error, :crashed}`.
   - A non-trapping caller survives each.
   - A trapping caller keeps no message (as in 2).
   - Nothing with the raised text is logged (`capture_log`).
5. **`killed_from_outside`**: while `fun` is held, the test kills the work's
   process (its pid is sent by `fun`). The result is `{:error, :crashed}`, and
   a non-trapping caller survives.
6. **`timeout`**: a held `fun` with `timeout_ms` 50 gives `{:error, :timeout}`,
   with no trace in a trapping caller (as in 2). At return, the work's process
   is not alive (monitor it from the test). Releasing it later sends nothing
   to the caller.
7. **`answer_before_stop_is_taken`**: `fun` sends the test the guard's pid
   (its link) and then waits for `:go`. The test suspends the guard
   (`:erlang.suspend_process/1`) and sends `:go`, so `fun` returns `:x` into the
   suspended guard's mailbox. It waits until the caller's `timeout_ms` (100)
   has passed and its stop is queued behind the result, then resumes the
   guard. The result is `{:ok, :x}`. The same with a `fun` that raises gives
   `{:error, :crashed}`.
8. **`caller_death_stops_work`**: a caller with a held `fun` is killed. The
   work's process ends (monitor it). In the supervised variant,
   `Task.Supervisor.children(sup)` also becomes `[]`.
9. **`callers`**: `fun -> Process.get(:"$callers") end` returns a list whose
   head is the caller.
10. **`invalid_timeout`**: -1, 1.5, `:infinity` and 4_294_967_296 raise
    `FunctionClauseError`, and no process is spawned
    (`:erlang.trace(self(), true, [:procs])` shows no `spawn` event). An
    unknown option (`run(fun, 10, foo: 1)`) raises `ArgumentError` the same
    way.
11. **Supervised: `slot_free_at_return`**: on a `Task.Supervisor` with
    `max_children: 1`, 1,000 consecutive calls each return `{:ok, _}` (none
    gives `:not_started` because the last child is still exiting), and
    `Task.Supervisor.children(sup) == []` after each.
11b. **Supervised: `return_waits_for_slot_release`**: `fun` sends its pid and
    waits for `:go`. The test suspends `sup` (`:sys.suspend/1`) and sends
    `:go`, and checks that `run` has not returned while `sup` stays suspended
    (a 1,000 ms refute). After `:sys.resume`, `run` returns `{:ok, _}` and
    `Task.Supervisor.children(sup) == []`.
12. **Supervised: `not_started`**: an absent supervisor (a dead pid) and a full
    one (one held call on `max_children: 1`) each give
    `{:error, :not_started}` with no trace in a trapping caller (as in 2), and
    `fun` did not run (it would send a message).
13. **Supervised: `late_start_runs_nothing`**: a supervisor suspended
    (`:sys.suspend`) during the start, with `timeout_ms` 100. The result is
    `{:error, :timeout}` with no trace in a trapping caller (as in 2). After
    `:sys.resume`, `fun` does not run (no message within the failure bound),
    the supervisor has no child, and `capture_log` holds nothing.
13b. **`owner_stop_waits_for_the_work`** (explicit forms). The caller is a
    task of `sup` and calls `run(fun, 10_000, supervisor: :owner)`, and in a
    second run `run(fun, 10_000, supervisor: sup)`. `fun` reports `:entered`
    and its guard (the link that is not `sup`) and blocks; the test suspends
    the guard before the stop or the kill and resumes it afterwards.
    - When `Supervisor.stop/1` (from another process) returns, `fun`'s
      process is dead.
    - In a second run the supervisor's parent is killed. By `sup`'s `:DOWN`,
      `fun`'s process is dead.
    - With `:owner`, each fallback case gives `{:ok, value}` with `fun` run
      once. The head of `$ancestors` is:
      - a dead pid;
      - an Agent;
      - a `DynamicSupervisor`;
      - a process that claims the `Task.Supervisor` `$initial_call` and
        exits on a call;
      - a name;
      - absent;
      - a `Task.Supervisor` at `max_children` (the supervised attempt is
        `:not_started` and the plain variant runs).
    - Negative control: resolve `:owner` to the plain variant; the stop
      returns (or `:DOWN` arrives) with `fun`'s process alive.
13c. **`plain_form_takes_no_slot`**. A `Task.Supervisor` with
    `max_children: 2` runs a caller task that holds `run(fun, 10_000)`. A
    second task is accepted. `Task.Supervisor.children(sup)` holds only the
    two tasks, and no work process.
13d. **`explicit_form_limits`**. `run(fun, 10_000, supervisor: sup)` with a
    held `fun`, and the test kills `sup` with `Process.exit(sup, :kill)`.
    `fun`'s process may be alive at `sup`'s `:DOWN`. Assert only that it ends
    within the failure bound and that the caller gets `{:error, :crashed}` or
    `{:error, :timeout}` with no trace (as in 2). This is the documented
    limit.
13e. **`not_a_task_supervisor`**: `supervisor:` an Agent, a
    `DynamicSupervisor` and an unregistered name each give
    `{:error, :not_started}`; `fun` did not run, and the Agent and the
    `DynamicSupervisor` are still alive. Negative control: drop the check;
    the Agent dies.
13f. **`name_forms_and_check_then_call`**:
    - `{:via, mod, n}` and `{:global, n}` names that resolve to a
      `Task.Supervisor` run `fun` under it (`{:ok, _}`).
    - The same names resolving to an Agent give `{:error, :not_started}`, and
      the Agent is still alive.
    - A `{:via, mod, n}` name that resolves to nothing (`:undefined`) gives
      `{:error, :not_started}`.
    - A `{:via, mod, n}` whose `whereis_name/1` raises gives
      `{:error, :not_started}`, and `fun` did not run.
    - A `{:via, mod, n}` name whose `mod.whereis_name/1` returns a
      `Task.Supervisor` the first time and an Agent on any later call:
      `fun` runs under the `Task.Supervisor`, the Agent receives no message
      and is still alive.
    - Negative control: send `start_child` to the name instead of the checked
      pid; the re-registered case calls the Agent and it dies.
13g. **`single_start`**: a process claims the `Task.Supervisor`
    `$initial_call` and answers `{:start_task, args, _, _}` by starting the
    child with `apply(Task.Supervised, :start_link, args)`, yielding until
    that child has status `:waiting` or has ended, and then killing itself
    with `Process.exit(self(), :kill)` before it replies.
    `run(fun, 1_000, supervisor: that_pid)` gives `{:error, :not_started}`
    and `fun` did not run; with `supervisor: :owner` under that process,
    `fun` runs exactly once (the plain variant). Negative control: run `fun`
    without waiting for the go; `fun` runs before `:not_started` is returned,
    and twice with `:owner`.
13h. **`uncommitted_start_ends_its_work`**: a stand-in claims the
    `Task.Supervisor` `$initial_call` and starts the child on a real
    `Task.Supervisor` with `max_children: 1`. Once the child is blocked,
    the stand-in either answers `:ignore` or exits `:normal` without
    answering. Each run gives `{:error, :not_started}`. The child is dead at
    return. `children == []` holds at return when the stand-in answered, and
    once the supervisor has read the exit when it exited. A second call on
    that supervisor is accepted. Negative control: drop the guard's scan of
    its links, its `:shutdown` exit after `:not_started` and the child's P8b
    monitor; the child is alive at return. (Each of the three ends the
    child on its own; only the scan ends it before the return, and no test
    from outside can tell the scan from the other two, which race the
    return.)
13i. **`work_ended_before_first_act`**: a stand-in kills the child before it
    replies `{:ok, child}`. Separately, a real `Task.Supervisor` is traced
    for `spawn`, and each new child gets `Process.exit(child, :shutdown)`
    from the tracer. Every `run(fun, 200, supervisor: …)` returns within
    5,000 ms: `{:error, :not_started}` for the stand-in (the killed child
    never identifies itself), and `:not_started`, `:crashed`, `:timeout` or
    `{:ok, _}` for the real supervisor (the trace arrives asynchronously).
    With a 3,000 ms bound the stand-in case returns within 1,000 ms (the
    guard watches the replied pid, 13ab). Negative control: take the reply's
    pid without identification; the stand-in case fails. (On `e6d7eb42`,
    where the guard saw the work only through its link, `run` did not
    return.)
13j. **`guard_death`** (P6b), both variants: the test kills the guard that
    `fun` reports while `fun` is held. The result is `{:error, :crashed}`
    within 5,000 ms, also for a trapping caller with no trace (as in 2). The
    work ends, and in the supervised variant `children(sup)` becomes `[]`.
    The same holds for a guard killed while it waits in a suspended
    supervisor's start call; after `:sys.resume`, `fun` does not run.
    Negative controls: 13p (the caller's end of the work) and 13ja (the
    link).
13ja. **`link_ends_the_work`**, both variants: while `fun` is held the test
    suspends the caller, so that it cannot end the work, and kills the
    guard. The work ends (`:killed`) within 5,000 ms, and in the supervised
    variant `children(sup)` becomes `[]`. Negative control: drop the
    child's first-act link; the supervised work outlives its guard.
13k. **`ok_without_a_pid_is_not_started`**: a stand-in answers
    `{:ok, :undefined}`, and in a second run `{:ok, name}` for a registered
    bystander. Each gives `{:error, :not_started}`, nothing is logged, and
    the bystander receives no message. With `:owner`, each runs the plain
    variant once. Negative control: accept `{:ok, work}` without
    `is_pid(work)`; it gives `{:error, :crashed}` with a logged
    `ArgumentError` (it fails on `e6d7eb42`).
13l. **`owner_malformed_ancestors`**: `$ancestors` as
    `{:error, :not_started}`, `{:arbitrary, :tuple}`, an atom,
    `[:a_name, pid]` and `[]`. Each run under `:owner` runs `fun` once in the
    plain variant. Negative control: a single `with` whose `else` sees both
    the lookup and the result; a two-element tuple is returned as the result
    (it fails on `e6d7eb42`).
13m. **`remote_values`**: a pid of a node that is not connected, and
    `{name, that_node}`, each give `{:error, :not_started}`, and `fun` does
    not run. With that pid at the head of `$ancestors`, `:owner` runs the
    plain variant once.
13n. **`valid_bounds`**: `timeout_ms` 0 and 4_294_967_295 are accepted in
    both variants (no `FunctionClauseError`). A `fun` of arity 1 or 2, and a
    value that is not a function, raise `FunctionClauseError` before any
    process starts.
13o. **`at_bound`**: the caller's step at the bound is one function, public
    only for this test (`@doc false`, named in the README's internals, not
    in the interface). It is called from a process whose mailbox the test
    loads, against a stand-in guard that the process monitors. A report
    already in the mailbox, or the guard's answer to the stop
    (`{:ok, value}`, `{:error, :crashed}`, `{:error, :not_started}`,
    `{:error, :timeout}`), is the result. A reported start with its report
    returns the report and leaves the work alone. A guard that dies without
    a report gives `{:error, :crashed}`, and the reported work is killed. A
    guard that ignores the stop is killed after the 5,000 ms second bound:
    `{:error, :timeout}`, with the reported work killed, within 10,000 ms. A
    report for another tag is left in the mailbox. Past the second bound the
    caller kills the work and sees its `:DOWN` before it kills the guard
    (13aj). Negative controls: kill the guard before the work past the
    second bound; 13aj fails. Kill
    the guard at the bound instead of the stop (the `e6d7eb42` shape); the
    guard's answer to the stop is lost. Wait for the guard without the
    second bound; the ignoring guard keeps the caller waiting.
13p. **`trapping_work_ends_on_guard_death`**, both variants: `fun` sets
    `trap_exit`, reports its guard and blocks; the test kills the guard. The
    result is `{:error, :crashed}`, the work ends within 5,000 ms, and in the
    supervised variant `children(sup)` becomes `[]`. The same run from a
    trapping caller leaves no message or monitor, and `children(sup)` is
    `[]` at return. Negative control: leave the work to the link (no end by
    the caller); the trapping work stays alive (it fails on `8a28d801`).
13q. **`caller_death_during_a_pending_start`**: a stand-in starts the child
    on a real `Task.Supervisor` and holds its answer. The test kills the
    caller (bound 200 ms). The guard and the child end within 2,000 ms,
    before the answer is released. After the release `fun` does not run,
    and the real supervisor has no child. Negative control: the guard makes
    the start call itself; it stays blocked (it fails on `8a28d801`).
13r. **`no_go_after_the_deadline`**: a `{:via, mod, _}` lookup that waits for
    the test, a bound of 50 ms, and a caller suspended across the bound. The
    lookup is released 200 ms later, and the caller is resumed after the
    guard has ended (the test monitors the guard, found as the lookup
    helper's link). The result is `{:error, :timeout}`, and `fun` did not
    run. Negative control: no deadline in the guard; `fun` runs (it fails on
    `8a28d801`).
13s. **`helper_death_during_the_start`**: the start helper is killed while a
    stand-in holds the answer of a start that spawned a child. The result is
    `{:error, :not_started}` with no trace in a trapping caller. The child is
    dead at return, `fun` does not run, and the real supervisor's
    `children` becomes `[]`. The release of that child goes to the
    supervisor the helper had resolved (the stand-in sees
    `terminate_child/2` for it). Negative control: forget the resolved
    supervisor on the helper's death; the stand-in never sees the release.
13t. **`returns_after_its_processes_ended`**, both variants: 300 calls
    with `timeout_ms` 0 from a traced caller (`set_on_spawn`), so that the
    bound meets the start. After every return, whatever its result, once
    the trace is delivered, no process the call spawned (guard, helper,
    work) is alive. Negative control: at the start, report
    `{:error, :timeout}` before ending the work, and let the caller return
    without waiting for the guard's `:DOWN`; a spawned process is alive at
    some return. (Killing the guard at the bound alone does not fail it: the
    linked work dies before the trace round trip completes.)
13u. **`work_waits_on_a_silent_guard`**: the work process's body (public only
    for this test, `@doc false`, named in the README's internals) runs
    against a stand-in guard that never sends the go and then exits
    `:normal`, which the link ignores. The work ends at once, normally, and
    `fun` does not run. Negative control: drop the work's `:DOWN` clause; the
    work waits for ever.
13v. **`callers_not_a_list`**: a caller whose `$callers` is `nil` gets
    `{:ok, [caller]}` from `fun -> Process.get(:"$callers") end`.
13w. **`foreign_reply`** (P8c): a stand-in that sets the `Task.Supervisor`
    `$initial_call`, starts the real child with
    `apply(Task.Supervised, :start_link, args)` and replies `{:ok, other}`
    for an unrelated live process: `{:error, :not_started}` at once (within
    5,000 ms of a 30,000 ms bound), no trace in a trapping caller, `other`
    alive with an empty mailbox, the child dead, `fun` not run. Negative
    control: take `pid` from the reply without the identification; `other`
    receives the go and is killed at the bound.
13w2. **`forged_identification`** (P8c): a stand-in that reads the guard's
    pid and the call's reference from the start function's environment
    sends the guard `{ref, :work, victim}` for an unrelated live process and
    replies `{:ok, victim}`. The result is `{:error, :not_started}` within
    5,000 ms of a 200 ms bound, with no trace in a trapping caller, `fun`
    not run, and `victim` alive with an empty mailbox. Negative control:
    accept the message without the link; `victim` gets the go and is killed
    at the bound, and the result is `{:error, :timeout}`.
13x. **`unlinking_fun`** (P6, E-2), both variants: a `fun` that calls
    `Process.unlink/1` on each of its links and returns `:ending` gives
    `{:ok, :ending}` within 2,000 ms of a 10,000 ms bound, and the work's
    process has ended at return; in the supervised variant
    `children(sup) == []`. Negative control: the guard waits for the link's
    `:EXIT` instead of the monitor; the call is cut only by the caller's
    5,000 ms second bound.
13y. **`timeout` children** (group 6, supervised): at the return of the
    held call's `{:error, :timeout}`, `Task.Supervisor.children(sup) == []`.
13z. **`answer_behind_the_stop_is_taken`**, both variants, the reverse order
    of group 7: `fun` reports its guard and waits for `:go`; the test
    suspends the guard, waits until the caller's stop (bound 100 ms) is
    queued there, then sends `:go` and waits for the work's end, so that the
    answer reaches the guard behind the stop, and resumes the guard. The
    result is `{:ok, :x}`; the same with a `fun` that raises gives
    `{:error, :crashed}`; supervised, `children(sup) == []` after the
    return. Negative control: report a stopped work as `{:error, :timeout}`
    whatever its exit reason; both cases give `{:error, :timeout}`.
13aa. **`no_supervisor_report`**: a capturing `:logger` handler, with the
    primary filter that drops the `[:otp, :sasl]` domain lifted (as on a
    host with `handle_sasl_reports: true`). A supervised call whose `fun`
    traps exits and blocks, with a 100 ms bound, gives `{:error, :timeout}`;
    a second such call loses its caller. No event of the `[:otp, :sasl]`
    domain is logged. Negative control: end the work with a kill without
    asking the supervisor first; the supervisor reports a `:killed` child.
13ab. **`ends_the_wait_at_once`**: the stand-in of 13i with a 3,000 ms
    bound returns `{:error, :not_started}` within 1,000 ms. Negative
    control: drop the guard's monitor of the replied pid while it waits for
    the identification; the call waits for the whole bound.
13ac. **`caller_release_bounded`** (P6b, P6a): a held supervised work with a
    1,000 ms bound; the test suspends `sup` and kills the guard. `run`
    returns `{:error, :crashed}` within 8,000 ms, the work dead, although
    `sup` stays suspended. Negative control: the caller calls
    `terminate_child/2` itself, unbounded; it does not return while `sup`
    is suspended.
13ad. **`guard_deadline`**, both variants: a held work with a 200 ms bound;
    the test suspends the caller, so that it sends no stop. The work ends
    within 5,000 ms (the guard's own deadline), and the resumed caller gets
    `{:error, :timeout}`. Negative control: drop the guard's deadline after
    the go; the work runs on.
13ae. **`trapping_lookup`**: a `{:via, mod, _}` whose `whereis_name/1` traps
    exits and never answers, with a 200 ms bound: `{:error, :timeout}`, and
    the process that ran the lookup ends within 5,000 ms; `fun` does not
    run. Negative control: the guard does not kill its helper; the lookup
    process lives on.
13ak. **`slow_supervisor`**, `fun` traps exits and blocks under a supervisor
    that the test suspends once the work runs. With a 300 ms bound: kill
    bound, the work ends `:killed` within 2,500 ms of the call; return
    bound, `run` gives `{:error, :timeout}` within the second bound (the
    guard's release waits on the suspended supervisor until its cleanup
    bound, 3,000 ms past the deadline). The same `fun` with the caller
    killed instead of the bound: the work ends `:killed` within 2,500 ms of
    the caller's death. Negative control: the guard calls
    `terminate_child/2` itself and waits for it; the work runs on while the
    supervisor is suspended.
13al. **`answer_behind_the_stop_with_a_slow_supervisor`**: as 13z under a
    supervisor that the test suspends before it resumes the guard: the
    result is `{:ok, :x}`. Negative control: the guard calls
    `terminate_child/2` itself before it reads its mailbox; the answer is
    lost behind the suspended supervisor.
13am. **`trapping_lookup_guard_killed`**: a `{:via, mod, _}` whose
    `whereis_name/1` traps exits and never answers; the test kills the
    guard from outside. `run` gives `{:error, :crashed}` and the lookup
    process ends within 5,000 ms. Negative control: the caller does not
    kill the helper on the guard's death; the lookup process lives on.
13af. **`deprecated_restart`**: a `Task.Supervisor` started with the
    deprecated `restart: :transient` option: `run` gives `{:ok, :ran}` and
    the supervisor has no child afterwards. Negative control: start the
    child without `restart: :temporary`; the call is `:not_started`.
13ag. **`forged_reports_to_the_caller`**: a stand-in reads the work's
    reference and the caller's pid from the start function's environment,
    sends the caller `{ref, :result, {:ok, :forged}}` and
    `{ref, :started, victim, :plain}`, and never answers the start. The
    result is `{:error, :timeout}`, no trace in a trapping caller (the
    forged messages are dropped), `fun` not run, `victim` alive with an
    empty mailbox. Negative control: the guard reports to the caller with
    the work's reference; the forged result is taken.
13ah. **`any_shape_flushed`**: `at_bound/4` with `{ref}` and
    `{ref, :odd, 1, 2, 3}` queued before the guard's answer: the answer is
    the result and the mailbox is empty. Under `:owner`, after each fallback
    of 13b's fallback cases, the caller's mailbox and monitors are empty.
    Negative control: flush only three- and four-element tuples; the odd
    shapes are left.
13ai. **`answer_kept_when_release_cut`**: `fun` suspends `sup` and returns
    `:answer`, with a 300 ms bound. `run` gives `{:ok, :answer}` within
    8,000 ms, though the release after it waits on the suspended `sup`.
    Negative control: release before the report with the guard's cleanup
    bound also removed (two changes); the result is `{:error, :timeout}`.
    Release before the report alone no longer fails, because the cleanup
    bound ends the release 2,000 ms before the caller's second bound.
13aj. **`kill_order`**: past the second bound the caller kills the work and
    receives its `:DOWN` before it kills the guard: one tracer timestamps
    the caller's receipt of that `:DOWN` before the guard's exit, which the
    later kill causes. The test makes no claim about the order in which
    another process receives the work's `:DOWN`. Negative control: kill the
    guard first.
14. **Negative controls**, temporary edits that are reverted, each recorded in
    the PR with its failure:
    - start the work with `spawn_link` from the caller: groups 2 and 4 fail
      (a leftover `:EXIT`; a dead non-trapping caller);
    - drop the guard's monitor of the caller: group 8 fails (the work
      outlives the caller);
    - report before the work's `:DOWN`: group 6 fails (the work is alive at
      return);
    - remove the `try` around `fun`: group 4 fails (no `:crashed`, or a
      log line with the raised text);
    - do not set `$callers`: group 9 fails;
    - make the guard read the stop before any result, and report a stopped
      work as `{:error, :timeout}` whatever its exit reason: groups 7 and 13z
      give `{:error, :timeout}` (reading the stop first alone no longer
      fails, because the answer then reaches the guard behind the stop and
      is still the result, 13z);
    - report on the child's `:DOWN` instead of after `terminate_child/2`:
      group 11b fails (`run` returns while `sup` is suspended), and group 11
      may fail (a `:not_started` on a free pool);
    - drop the child's first-act link to the guard: no supervised work can
      identify itself any more (P8c takes a pid as the work only if it is
      linked to the guard), so every supervised start is
      `{:error, :not_started}` and every scenario that runs `fun` under
      `sup` fails, 13ja included; group 13 still passes, because the P8b
      monitor of the guard also ends a late start;
    - drop both the child's first-act link and its P8b monitor of the guard:
      group 13 fails (the late child waits for a go that never comes, so the
      supervisor keeps a child), and so do 13h and 13ja;
    - the guard sees the work only through the work's link, waiting for its
      `:EXIT` (no guard monitor; the `e6d7eb42` shape): 13x fails (the call
      is cut only by the second bound), and 13i fails where the work ends
      after it identified itself;
    - the caller does not end the reported work when the guard dies: 13p
      fails (a work that traps exits outlives its guard);
    - the guard makes the start call itself, with no helper: 13q fails (the
      guard stays blocked after the caller's death);
    - no deadline in the guard: 13r fails (`fun` runs after the bound);
    - kill the guard at the bound instead of the stop: 13o fails (the
      guard's answer to the stop is lost);
    - drop the work's `:DOWN` clause of its guard monitor: 13u fails;
    - wait for the guard after the stop without the second bound: 13o's
      ignoring guard keeps the caller waiting;
    - report a stopped work as `{:error, :timeout}` whatever its exit
      reason: 13z fails;
    - take the start reply's pid as the work without its identification:
      13w fails (`other` receives the go and is killed);
    - accept the identification message without the link: 13w2 fails;
    - end the work with a kill instead of `terminate_child/2`: 13aa fails
      (a supervisor report per ended work);
    - drop the guard's monitor of the replied pid while it identifies the
      work: 13ab fails (the call waits for the whole bound);
    - the caller calls `terminate_child/2` itself, unbounded, after a guard
      death: 13ac fails;
    - drop the guard's deadline after the go: 13ad fails;
    - the guard does not kill its start helper: 13ae fails;
    - start the child without `restart: :temporary`: 13af fails;
    - the guard reports to the caller with the work's reference: 13ag
      fails;
    - flush only three- and four-element tuples: 13ah fails;
    - release before the report with the guard's cleanup bound also removed:
      13ai fails (release before the report alone no longer fails);
    - kill the guard before the work past the second bound: 13aj fails;
    - the guard calls `terminate_child/2` itself and waits for it: 13ak
      fails;
    - the caller does not kill the start helper on the guard's death: 13am
      fails;
    - forget the resolved supervisor when the start helper dies: 13s fails;
    - the caller awaits its own release process after a guard death without
      a bound: 13ac fails;
    - link with an unguarded `Process.link/1`: group 13 fails (an error report
      is logged).
15. **Gates.**
    - The small gate passes, including this new Piece alone in its own copied
      consumer (its tests must fit that run's 300 s limit):
      `mix check --piece "$(git merge-base origin/main HEAD)"` and
      `git diff --check` exit 0.
    - The exact-head `check-piece` is green.
    - The full review (concurrency), by a reviewer of another model family.
