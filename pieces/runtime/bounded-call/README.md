# runtime/bounded-call

Run one function in another process under a time bound, never linked to the
caller, so that the caller gets one result and keeps no trace of the call.

## Why a Piece

`Task.async/1` with `Task.yield/2 || Task.shutdown/2` links the task to the
caller: a caller that traps exits keeps `{:EXIT, pid, :normal}`, and a killed
task kills a caller that does not. `Task.Supervisor.async_nolink/3` has no link,
but its work outlives a caller that dies, and neither frees a bounded
supervisor's slot before the call returns. This Piece owns the missing policy
once, for its callers (`integration/ai-batch`, `integration/ai-text`,
`integration/ai-embedding`, `integration/oauth-client`,
`integration/webhook-out`, `integration/notification`, `assembly/http-job`,
`integration/object-store`, `delivery/provider-stream`). `core/payload-schema`
(which bounds work by reductions and heap) and `assembly/durable-job` keep
their own guards.

## Interface

`Elzoo.BoundedCall.run(fun, timeout_ms)`,
`Elzoo.BoundedCall.run(fun, timeout_ms, supervisor: sup)` and
`Elzoo.BoundedCall.run(fun, timeout_ms, supervisor: :owner)`:

- `fun` is a zero-arity function.
- `timeout_ms` is an integer in 0..4,294,967,295. Anything else raises
  `FunctionClauseError` in the caller before any process starts.
- With `supervisor:`, `sup` is a `Task.Supervisor` (pid or name), or `:owner`.
  No other option is accepted: anything else raises `ArgumentError`, also
  before any process starts.
- `supervisor: :owner` uses the head of the caller's `$ancestors`. If it is a
  pid of a live `Task.Supervisor` (its `$initial_call` is
  `{:supervisor, Task.Supervisor, 1}`, read with `:erlang.process_info/2`
  without calling it), `run` behaves as `supervisor: that_pid`; if that gives
  `{:error, :not_started}`, `run` runs the plain variant with the time left,
  and `fun` runs once. In every other case (no `$ancestors` list, no head, a
  name, a dead pid, a remote pid, any other process, a lookup that raises) it
  runs the plain variant. `:owner` never returns `{:error, :not_started}`.
- With `supervisor: sup`, a name is resolved once with `GenServer.whereis/1`
  (an atom, `{:global, _}`, `{:via, _, _}` or `{name, node}`). A local pid is
  then checked the same way; if it is not a live `Task.Supervisor`, or a name
  resolves to nothing, or the lookup raises or exits, the result is
  `{:error, :not_started}`, `fun` never runs and no message is sent to that
  process. A remote pid, and `{name, node}` for another node, are used as
  given, and the work runs on that node. Every atom other than `:owner`,
  `nil` included, is a name: one that is not registered gives
  `{:error, :not_started}`.
- Check, then call: `start_child` goes to the local pid that was resolved and
  checked, or to the remote value as given, never to a local name again.

The result is one of:

- `{:ok, value}`: `fun` returned `value`;
- `{:error, :crashed}`: `fun` raised, threw or exited, or its process ended
  before it answered (a kill included);
- `{:error, :timeout}`: the deadline, `timeout_ms` after the call (start
  included), passed before `fun` answered; a supervised work that answers
  inside the 500 ms window after the deadline gives its answer instead
  (P4);
- `{:error, :not_started}`, `supervisor: sup` only: the supervisor was absent
  or at `max_children`, the value did not resolve to a live `Task.Supervisor`,
  or the start did not commit before the deadline (it exited, answered anything
  but `{:ok, pid}` with a pid, or the replied pid failed identification, P8c);
  `fun` never ran. If `start_child` already returned `{:ok, pid}` and the
  deadline expires before that child identifies itself, the result is
  `{:error, :timeout}` (never `:not_started`), because the spawned process may
  already be running.

No exception text, exit reason or value is logged or returned in any failure.
When this Piece ends a supervised work it asks the supervisor to end its own
child (`terminate_child/2`, in a helper, on a child started with
`shutdown: :brutal_kill`), which a responsive supervisor does without a
supervisor report; the work is killed directly only if it has not ended
500 ms later, so a slow supervisor cannot keep it running. That kill, a `fun`
that kills itself and a work killed from outside are reported by the
supervisor on a host with `handle_sasl_reports: true` (a Limit). Run
`mix run pieces/runtime/bounded-call/examples/elzoo/bounded_call.exs` for
both variants from a caller that traps exits.

## Properties

1. **P1 No link.** The caller is never linked to any process of the call. The
   caller's trap-exit flag is never read or changed.
2. **P2 No trace.** When `run` returns, the caller's mailbox holds no reply,
   `:DOWN` or `:EXIT` message from the call, and no monitor of the call
   remains.
3. **P3 A failure is a result.** A raise, throw or exit in `fun`, or a kill of
   its process, is `{:error, :crashed}`, and the caller survives it.
4. **P4 Bound.** The deadline, `timeout_ms` after the call, starts the stop.
   At the deadline the caller sends the guard a stop in every phase, and the
   guard also holds the deadline itself, so a caller that cannot act on time
   does not delay the stop. The guard sends the go only if, when it decides
   to, the deadline has not passed and no stop has come; a start still
   pending at the deadline ends as `{:error, :timeout}`. A plain work is
   killed when the guard acts on the stop. A supervised work is first asked
   to end through its supervisor and is killed directly if it has not ended
   500 ms later, so under ordinary scheduling it may still run for up to
   that 500 ms window after the deadline, and an answer or crash it produces
   inside the window is returned. The guard ends the work before it
   reports. A result or crash that the guard received before it read the
   stop, or that reaches it behind the stop or inside the window, is
   returned as `{:ok, value}` or `{:error, :crashed}`. A work that ended
   without its own answer, whoever ended it, gives `{:error, :timeout}` once
   the stop has been read. An answer the guard has already reported is
   returned even when the release after it is cut by the second bound. On
   the stop path the guard reports after its release, which its cleanup
   bound ends 2,000 ms before the caller's second bound, so that answer is
   returned unless the guard is suspended past its cleanup bound or killed
   during its cleanup.
5. **P5 The caller's death stops the work.** When the caller goes down, the
   work's process is ended; a guard whose start is still pending ends at
   once, and a start the supervisor performs later runs nothing.
6. **P6 Down before return.** `run` returns only after the work's process has
   ended. After `run` returns, `fun` never starts later.
   - **P6a Return time.** `run` returns within `timeout_ms` plus 5,000 ms (the
     caller's second bound), whatever the guard, the work or the supervisor
     does. Every wait of the caller after the deadline, and its own release
     after a guard death, ends by then. If the guard has neither reported nor
     ended 4,000 ms after the stop, the caller kills the work it was told of
     and sees it end, then kills the guard, and returns `{:error, :timeout}`
     without the release confirmed: the slot is freed when `sup` reads the
     work's exit. A start still pending in `sup` at the bound is not waited
     for: the guard ends without waiting for it, and the late start runs
     nothing.
   - **P6b Guard death.** If the guard ends without reporting (a kill from
     outside included), `run` returns `{:error, :crashed}` after it has ended
     the work the guard reported: under `sup` by `terminate_child/2` in a
     process it watches, then a kill for what that did not end, each within
     the second bound. So a `fun` that traps exits ends too. A work that was
     never reported never had its go and ends through its link to, or
     monitor of, the guard. A `sup` that has died counts as having removed
     the child.
7. **P7 `$callers`.** The work's process has the caller at the head of
   `$callers`, as a `Task` would, so ownership-based test doubles work.
8. **Supervised variant.** The work's process is a child of `sup` while it
   runs, so `sup`'s `max_children` counts it. Before `run` returns,
   `Task.Supervisor.terminate_child/2` of that child has returned (an
   `{:error, :not_found}` answer means the supervisor already removed it)
   when `sup` answers within the guard's cleanup bound, so the slot is free
   at return; the work itself is killed directly if it has not ended 500 ms
   after the guard asked `sup` to end it. A start that `sup` performs after the call has
   returned neither runs `fun` nor logs anything. The start passes
   `restart: :temporary` (so a supervisor's deprecated `restart:` default
   does not refuse it) and `shutdown: :brutal_kill`.
9. **P8b Single start.** The work's process monitors the guard before it waits
   for the guard's go, and runs `fun` only on that go, which the guard sends
   only after the work has identified itself (P8c) and the guard has taken
   its monitor of it. On the guard's `:DOWN` while it waits (whatever the
   reason, `:normal` included) it returns at once without running `fun` and
   logs nothing. So a `start_child` that exits after `sup` spawned the work
   (`sup` died before it replied, a remote disconnect) gives
   `{:error, :not_started}` with `fun` never run. A work process already
   linked to the guard is ended before the return; one that links later ends
   on the guard's exit, asynchronously.
   - **P8c Identification (E-1).** Under `sup` the guard sends the go to,
     signals and waits for only a process that has identified itself as this
     call's work: the work's first act, after its link to the guard, sends
     the guard `{ref, :work, self()}` with the call's work reference, and the
     guard takes a pid as the work only if that message names it and that
     pid is linked to the guard. Meanwhile the guard watches the replied pid
     with a monitor, which sends it nothing, so a work that ends before it
     identifies itself ends the wait at once. A start reply `{:ok, pid}`
     whose `pid` is not that process (another process identifies itself,
     none does, or it ends first) is a start that did not commit:
     `{:error, :not_started}`, `fun` never ran, the named process receives
     no message and no exit signal, and an identified child is ended and its
     slot freed before the return. This protects against a reply that names
     another process by mistake. It does not make a hostile supervisor safe:
     a supervisor receives the start function, which holds the work's
     reference, and it runs the work; it is trusted (an Assumption). The
     caller's own reports from the guard carry a second reference that the
     start function does not hold, so a report forged to the caller is not
     taken, and every wait of the caller stays bounded either way (P6a).
   - **The guard's monitor (E-2).** In both variants the guard watches the
     work through a monitor that the work cannot remove, and takes the
     work's end and answer from that monitor's `:DOWN`. A `fun` that removes
     its links still has its answer reported and is still ended at the
     bound. The link to the guard serves the identification (P8c), P6b, the
     late start and the uncommitted-child scan.
10. **P9 Orderly stop of `sup` waits for the work** (`supervisor: sup`, and
    `:owner` when it resolves to a supervisor). The work's process is `sup`'s
    child, so a stop of `sup` by `Supervisor.stop/1`, by its parent's stop or
    by its parent's death returns, and `sup`'s `:DOWN` arrives, only after the
    work's process has ended. Cost: one child slot of `sup` per call in
    flight; with the caller under the same `sup`, `max_children` caps
    concurrent calls at about half. A direct kill of `sup` does not wait (the
    work then gets the link signal and ends unless it traps exits; otherwise
    the guard stops it at the bound or on the caller's death). The plain form
    takes no slot, and `:owner` that falls back to it gives no P9.

### Mechanism

- The caller starts a guard with `spawn_monitor/1` and waits for its report or
  its `:DOWN`. At the bound, in every phase, it sends the guard a stop and
  waits for the guard's report or `:DOWN`. The guard never blocks on a start
  (a helper makes the start call), ends a pending start or a started work,
  and reports only once that work has ended. Every wait of the caller ends by
  its second bound, `timeout_ms` plus 5,000 ms, so that none rests on the
  guard, the work or the supervisor being correct.
- Two references: the work's (its go, its identification, its exit reason),
  which the start function given to a supervisor holds, and the caller's
  (the guard's reports and the stop), which it does not. When `run` returns,
  every message of the attempt, of any shape, that carries either reference
  has been dropped.
- Internals, not part of the interface: `Elzoo.BoundedCall.at_bound/4` (the
  caller's step at the bound) and `Elzoo.BoundedCall.work/4` (the work
  process's body) are `@doc false` and public only so that tests can call
  them directly: the first from a process whose mailbox the test has loaded,
  against a stand-in guard; the second against a stand-in guard that never
  sends the go.
- The guard traps exits, monitors the caller, holds the deadline, and starts
  the work process linked to itself (with `spawn_link/1`, or under `sup`
  with `Task.Supervisor.start_child/3`, which spawns the child inside `sup`'s
  start call, before the reply). Under `sup` a helper linked to the guard
  resolves and checks `sup` and makes the start call, because a lookup or a
  silent supervisor can block; the guard waits for the helper's answer, the
  helper's death (`:not_started`, released through the supervisor the
  helper had resolved, if it had), a stop, the caller's `:DOWN` or its
  deadline, and on any of the last three it kills the helper (which a lookup
  that traps exits cannot stop), sees it end, and ends at once; a start that
  `sup` performs later finds the guard gone. The caller also learns the
  helper's pid, once the guard has sent it, and kills the helper if the
  guard dies from outside meanwhile. The guard then identifies the work
  (P8c), checks the caller, a stop and the deadline, reports the start to the
  caller and only then sends the work its go.
- The work process links to the guard as its first act, inside a `try`: a
  start that `sup` performs after the guard is gone returns at once and runs
  nothing, and nothing is logged. It then monitors the guard, identifies
  itself to the guard, sets `$callers` and waits for the go (or the guard's
  `:DOWN`, on which it returns without running `fun`), runs `fun` inside a
  `try`, and answers with its exit reason (`{:shutdown, {ref, result}}`,
  which a `Task` does not log), so the guard sees the answer only once the
  work has ended.
- The guard takes the work's `:DOWN` (the answer), a stop, the caller's
  `:DOWN` and its own deadline in arrival order. On the answer it reports at
  once and then releases the slot with `terminate_child/2`; on a stop, its
  deadline or the caller's death it asks the supervisor to end the child
  (`terminate_child/2` in a linked helper, no report), takes the work's
  `:DOWN` (one already queued first, so an answer behind the stop is kept),
  and kills the work directly if it has not ended 500 ms after asking. No
  wait on the supervisor holds the guard past its cleanup bound (2,000 ms
  before the caller's second bound). The caller returns only after the
  guard's `:DOWN`, so with a responsive supervisor the slot is free at
  return.
- A start that spawned a work process but did not commit gives
  `{:error, :not_started}`: before it reports, the guard ends each work
  process linked to it with a `:shutdown` signal (which a supervisor does
  not report), waits for its end, and releases its slot through the
  supervisor, within its cleanup bound. The guard then exits `:shutdown`; a work process that links later
  finds the guard gone, or gets the link's signal or its monitor's `:DOWN`,
  and returns without running `fun`.

## Limits

- The bound stops the BEAM process, not an external effect it started.
- A failure result proves nothing about what `fun` did.
- The bound is wall-clock time on a loaded node.
- No retry, queue or result cache.
- The caller's death is seen through a monitor, so the work may run briefly
  after it.
- A supervisor that does not end its child within 500 ms of being asked has
  the work killed directly, which it reports as a `:killed` child exit on a
  host that handles SASL reports (as for a `fun` that kills itself or a work
  killed from outside). A supervisor that does not answer
  `terminate_child/2` delays the return by up to the second bound; past it
  the caller returns without the release confirmed.
- A work inside a long native call ends only when that call returns; past
  the second bound the caller returns without having seen it end.
- A start that `sup` performs after the call returned holds its slot until
  that late child ends, which it does at once without running `fun`.
- A start whose outcome is unknown ends a work process that links to the
  guard after the guard's scan asynchronously, on the guard's exit.
- A `fun` that traps exits, or removes its links, while its guard is killed
  from outside and its caller is gone too, is ended by no one: no process is
  left that holds it.
- When the guard and then the caller are both lost while the caller's own
  release after the guard's death waits on a suspended supervisor, the process
  that holds that `terminate_child/2` call stays blocked until the supervisor
  answers or dies, and a work whose `fun` traps exits may keep running as long
  (the Limit above for a trapping `fun` whose guard and caller are gone); a
  work that does not trap exits has ended through its link to the guard. The
  same lifetime limit applies to a start helper whose lookup traps exits: if
  the guard is lost before it has told the caller the helper's pid, or the
  guard and the caller are both lost, no process is left that kills it, and it
  ends only when its lookup returns.
- A remote pid or `{name, node}` for another node is not checked; the work
  runs on that node.
- A remote supervisor across a network partition: the result depends on when
  the guard sees `:noconnection`. Before the start committed it is
  `{:error, :not_started}`; as the running work's `:DOWN` before a stop it is
  `{:error, :crashed}`; as a bare `:DOWN` taken after the stop it is
  `{:error, :timeout}`. In every case a remote work whose `fun` traps exits
  can keep running there, and its slot release is not confirmed
  (`terminate_child/2` cannot reach the node). A caller should treat that slot
  as possibly held until the node is reachable again and the supervisor has
  removed the child.
- A remote `{name, node}` is used as given for the release too, so a name
  rebound on that node between the start and the release can make
  `terminate_child/2` reach another supervisor, which answers
  `{:error, :not_found}` while the first still holds the slot. For a remote
  supervisor whose name can be rebound, pass its pid, not its name.
- Sends and signals to a remote node can suspend the sender while the
  distribution buffer is full, and a receive deadline does not run during
  that suspension; with a remote supervisor the bounds hold only as far as
  the distribution channel lets the guard and the caller run.
- These remote cases are not covered by a test: they need a second node,
  and the tests run on one.
- A direct kill of `sup` does not wait for the work, and `:owner` that falls
  back to the plain variant gives no P9.
- A hostile supervisor is out of scope: it receives the start function and
  runs the work (see P8c).

## Changes

- **2026-12-14 (breaking):** Supervised `BoundedCall.run/3` now returns
  `{:error, :timeout}` instead of `{:error, :not_started}` when `start_child`
  already returned `{:ok, pid}` and the deadline (or `{ctag, :stop}`) expires
  before the spawned child sends its `{tag, :work, pid}` identification.
  Because the child has already been started in the supervisor and could begin
  running, reporting `:not_started` would falsely invite the caller to retry
  as if nothing started. **What breaks:** callers under tight deadlines that
  previously matched `{:error, :not_started}` when identification timed out
  now receive `{:error, :timeout}`. **How to move:** handle `{:error, :timeout}`
  as an uncertain outcome after `start_child`, reserving `{:error, :not_started}`
  for definite non-start failures.

## Grounding

- Proof: none.
- Test: `test/elzoo/bounded_call_test.exs`, the named scenarios of the task for
  both variants (value, no trace after 500 calls from a trapping caller, no
  link, crash as result without logging, a kill from outside, timeout,
  answer before stop, caller death, `$callers`, invalid timeout and option
  with no process spawned) and the supervised ones (slot free at return over
  1,000 calls on `max_children: 1`, return waits for the slot release,
  `:not_started`, a late start that runs and logs nothing, a start whose
  supervisor dies after spawning the child and before replying, which runs
  nothing, and a start that spawns the child but does not return its pid,
  whose child ends before the return) and the explicit forms (an orderly
  stop of `sup` or a killed parent waits for the work under `:owner` and
  `sup`, each `:owner` fallback runs `fun` once, the plain form takes no slot,
  a killed `sup`, a `supervisor:` that is not a `Task.Supervisor`, and the
  name forms with check-then-call), and the cases found in review: a work
  that ends before its first act, guard death (with a `fun` that traps exits,
  and during the start), a reply without a pid or naming a foreign live
  process, a malformed `$ancestors`, remote values on an unconnected node,
  the valid timeout bounds, a caller that dies while the start is pending,
  no go after the deadline, the helper's death, the caller's step at the
  bound against a stand-in guard (including one that ignores the stop), a
  timeout that returns only after the work ended, the work's wait against a
  silent guard, a `fun` that removes its links, and `$callers` that is not a
  list; plus the example. piece.json names each test. Finite scenarios, not
  proofs.
- Upstream: Elixir `Task.Supervisor.start_child/3` (the child is
  spawned inside the start call, before the reply) and `terminate_child/2`,
  `GenServer.whereis/1`, `DynamicSupervisor` child termination that waits for
  each child on a stop, `Task` processes that log nothing for a
  `{:shutdown, _}` exit, and the `$ancestors`, `$initial_call` and `$callers`
  dictionary keys; OTP `spawn_monitor/1`, links, monitors, trap-exit,
  `Process.exit/2` with `:kill`, `:erlang.process_info/2` and per-sender
  signal order.
- Assumptions: callers pass a zero-arity function and, with
  `supervisor: sup`, a `Task.Supervisor` that answers its calls; a remote
  supervisor is trusted as given.

## Operations

Telemetry is planned (no events; the Piece logs nothing). Config and Control
are not applicable: per-call operands only, and no long-lived process.

Copy the bundle following [consuming](../../../docs/consuming.md). Providers
are Elixir and OTP; there is no Piece dependency.
