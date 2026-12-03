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
- `{:error, :timeout}`: no answer within `timeout_ms`, measured from the call,
  start included;
- `{:error, :not_started}`, `supervisor: sup` only: the supervisor was absent
  or at `max_children`, the value did not resolve to a live `Task.Supervisor`,
  or the start did not commit (it exited, or answered anything but
  `{:ok, pid}` with a pid, P8b); `fun` never ran.

No exception text, exit reason or value is logged or returned in any failure.
Run `mix run pieces/runtime/bounded-call/examples/elzoo/bounded_call.exs` for
both variants from a caller that traps exits.

## Properties

1. **P1 No link.** The caller is never linked to any process of the call. The
   caller's trap-exit flag is never read or changed.
2. **P2 No trace.** When `run` returns, the caller's mailbox holds no reply,
   `:DOWN` or `:EXIT` message from the call, and no monitor of the call
   remains.
3. **P3 A failure is a result.** A raise, throw or exit in `fun`, or a kill of
   its process, is `{:error, :crashed}`, and the caller survives it.
4. **P4 Bound.** `fun` is stopped when `timeout_ms` passes. A result, or a
   crash, that the guard received before it read the stop is returned as
   `{:ok, value}` or `{:error, :crashed}`, not `{:error, :timeout}`, and so
   is an answer that reaches the guard behind the stop: when the work ended
   with its answer before the guard's kill landed, that answer is the result;
   only a work still running when the kill lands gives `{:error, :timeout}`.
   At the bound the caller sends the stop in every phase, before or after the start
   was reported. The guard holds the deadline too: no go is sent after it, a
   start still pending at it ends as `{:error, :timeout}`, and a work it has
   started is ended before it reports `{:error, :timeout}`.
5. **P5 The caller's death stops the work.** When the caller goes down, the
   work's process is killed; a guard whose start is still pending ends at
   once, and a start the supervisor performs later runs nothing.
6. **P6 Down before return.** `run` returns only after the work's process has
   ended. After `run` returns, `fun` never starts later.
   - **P6a Return time.** `run` returns within `timeout_ms` plus the time to
     kill the work and see it end, and, in the supervised variant, plus the
     time `sup` takes to answer `terminate_child/2`; in every case within
     `timeout_ms` plus 5,000 ms. If the guard has neither reported nor ended
     5,000 ms after the stop, the caller kills the work it was told of and
     waits for its end, then kills the guard, and returns `{:error, :timeout}`
     without waiting for the release: the slot is then freed when `sup`
     reads the work's exit. A start still pending in `sup` at the bound is
     not waited for: the guard ends without waiting for it, and the late
     start runs nothing.
   - **P6b Guard death.** If the guard ends without reporting (a kill from
     outside included), `run` returns `{:error, :crashed}` after it has
     ended the work the guard reported (kill, its `:DOWN`, and under `sup`
     `terminate_child/2`), so a `fun` that traps exits ends too. A work that
     was never reported never had its go and ends through its link to, or
     monitor of, the guard. A `sup` that has died before
     `terminate_child/2` counts as having removed the child.
7. **P7 `$callers`.** The work's process has the caller at the head of
   `$callers`, as a `Task` would, so ownership-based test doubles work.
8. **Supervised variant.** The work's process is a child of `sup` while it
   runs, so `sup`'s `max_children` counts it. Before `run` returns,
   `Task.Supervisor.terminate_child/2` of that child has returned (an
   `{:error, :not_found}` answer means the supervisor already removed it), so
   the slot is free at return. A start that `sup` performs after the call has
   returned neither runs `fun` nor logs anything.
9. **P8b Single start.** The work's process monitors the guard before it waits
   for the guard's go, and runs `fun` only on that go, which the guard sends
   only after `start_child` returned `{:ok, pid}`. On the guard's `:DOWN`
   while it waits (whatever the reason, `:normal` included) it returns at once
   without running `fun` and logs nothing. So a `start_child` that exits after
   `sup` spawned the work (`sup` died before it replied, a remote disconnect)
   gives `{:error, :not_started}` with `fun` never run. A work process already
   linked to the guard is ended before the return; one that links later ends
   on the guard's exit, asynchronously.
   - **Identification (E-1).** Under `sup` the guard sends the go to,
     monitors, signals and waits for only a process that has identified
     itself as this call's work: the work's first act, after its link to the
     guard, sends the guard `{ref, :work, self()}` with the call's private
     reference, and the guard takes a pid as the work only if that message
     names it and the pid is linked to the guard. The message alone could be
     forged by a supervisor that reads the start function's environment; the
     link cannot be made for a process that the supervisor does not control.
     So identification protects against a reply that names another process
     by mistake, and against a forged message naming a process the
     supervisor does not control; it does not make a hostile supervisor safe
     (it runs the work and is trusted, an Assumption). Every wait of the
     caller stays bounded either way. A start reply `{:ok, pid}` whose `pid` is not that process
     (another process identifies itself, or none does before the deadline or
     the caller's stop) is a start that did not commit:
     `{:error, :not_started}`, `fun` never ran, the named process receives
     no message and no signal, and an identified child is ended and its slot
     freed before the return.
   - **The guard's monitor (E-2).** In both variants the guard watches the
     work through a monitor that the work cannot remove, and takes the
     work's end and answer from that monitor's `:DOWN`. A `fun` that removes
     its links still has its answer reported and is still ended at the
     bound; the link to the guard serves P6b, the late start and the
     uncommitted-child scan.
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
  waits for the guard's report or `:DOWN`. The guard never blocks (a start
  call runs in its helper), ends a pending start or a started work, and
  reports `{:error, :timeout}` only once that work has ended; a report it
  sent before it read the stop is the result (P4). The caller's waits after
  the stop, and for the guard's `:DOWN` after its report, have a second
  bound of 5,000 ms, so that they never rest on the guard being correct.
- Internals, not part of the interface: `Elzoo.BoundedCall.at_bound/4` (the
  caller's step at the bound) and `Elzoo.BoundedCall.work/4` (the work
  process's body) are `@doc false` and public only so that tests can call
  them directly: the first from a process whose mailbox the test has loaded,
  against a stand-in guard; the second against a stand-in guard that never
  sends the go.
- The guard traps exits, monitors the caller, holds the deadline, and starts
  the work process linked to itself (with `spawn_link/1`, or under `sup`
  with `Task.Supervisor.start_child/2`, which spawns the child inside `sup`'s
  start call, before the reply). Under `sup` a helper linked to the guard
  resolves and checks `sup` and makes the start call, because a lookup or a
  silent supervisor can block; the guard waits for the helper's answer, the
  helper's death (`:not_started`), the caller's `:DOWN` or the deadline
  (`{:error, :timeout}`), and on either of the last two it ends at once:
  its exit ends the helper, and a start that `sup` performs later finds the
  guard gone. Only `{:ok, pid}` with a pid can commit the start, and under
  `sup` only once that pid has identified itself (E-1); no go is sent once
  the deadline has passed. The guard then monitors the identified work
  before anything else (E-2), so it sees the work end even when the work
  removes its links, reports the start to the caller and only then sends the
  work its go. The guard waits only on that monitor's `:DOWN`, a
  stop and the caller's `:DOWN`, each of which arrives.
- The work process links to the guard as its first act, inside a `try`: a
  start that `sup` performs after the guard is gone returns at once and runs
  nothing, and nothing is logged. It then monitors the guard, identifies
  itself to the guard with `{ref, :work, self()}`, sets
  `$callers` and waits for the go (or the guard's `:DOWN`, on which it returns
  without running `fun`), runs `fun` inside a `try`, and answers with its
  exit reason
  (`{:shutdown, {tag, result}}`, which a `Task` does not log), so the guard sees
  the answer only once the work has ended.
- The guard takes the work's `:DOWN` (the answer), stops and the caller's
  `:DOWN` in arrival order. It
  reports only after the work has ended and, under `sup`, after
  `terminate_child/2` has returned; the caller returns only after the guard's
  `:DOWN`.
- A start that spawned a work process but did not return `{:ok, pid}` (the
  call exited, or answered anything else) gives `{:error, :not_started}`:
  before it reports, the guard kills each work process linked to it, waits for
  its end and calls `terminate_child/2`. The guard then exits `:normal`; a
  work process that links later finds the guard gone, or gets its `:DOWN`
  through the P8b monitor, and returns without running `fun`.
- The work's first-act link carries three jobs: a late start finds the guard
  gone through it; a guard that dies after the go ends the work through it
  (P6b); and the guard finds an uncommitted work through it.

## Limits

- The bound stops the BEAM process, not an external effect it started.
- A failure result proves nothing about what `fun` did.
- The bound is wall-clock time on a loaded node.
- No retry, queue or result cache.
- The caller's death is seen through a monitor, so the work may run briefly
  after it.
- A supervisor that does not answer `terminate_child/2` delays the return by
  up to the 5,000 ms second bound; past it the caller returns without the
  release confirmed. A start that `sup` performs after the call returned
  holds its slot until that late child ends, which it does at once without
  running `fun`.
- A start whose outcome is unknown ends a work process that links to the guard
  after the guard's scan asynchronously, on the guard's exit.
- A remote pid or `{name, node}` for another node is not checked; the work
  runs on that node.
- A remote supervisor across a network partition: the guard sees the link
  or monitor report `:noconnection` and the result is `{:error, :crashed}`,
  but a remote work whose `fun` traps exits can keep running there, and its
  slot release is not confirmed (`terminate_child/2` cannot reach the
  node). A caller should treat that slot as possibly held until the node is
  reachable again and the supervisor has removed the child.
- A remote `{name, node}` is used as given for the release too, so a name
  rebound on that node between the start and the release can make
  `terminate_child/2` reach another supervisor, which answers
  `{:error, :not_found}` while the first still holds the slot. For a remote
  supervisor whose name can be rebound, pass its pid, not its name.
- These two remote cases are not covered by a test: they need a second
  node, and the tests run on one.
- A direct kill of `sup` does not wait for the work, and `:owner` that falls
  back to the plain variant gives no P9.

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
- Upstream: Elixir 1.20.5 `Task.Supervisor.start_child/3` (the child is
  spawned inside the start call, before the reply) and `terminate_child/2`,
  `GenServer.whereis/1`, `DynamicSupervisor` child termination that waits for
  each child on a stop, `Task` processes that log nothing for a
  `{:shutdown, _}` exit, and the `$ancestors`, `$initial_call` and `$callers`
  dictionary keys; OTP 29.1.3 `spawn_monitor/1`, links, monitors, trap-exit,
  `Process.exit/2` with `:kill`, `:erlang.process_info/2` and per-sender
  signal order.
- Assumptions: callers pass a zero-arity function and, with
  `supervisor: sup`, a `Task.Supervisor` that answers its calls; a remote
  supervisor is trusted as given.

## Operations

Telemetry is planned (no events; the Piece logs nothing). Config and Control
are not applicable: per-call operands only, and no long-lived process.

Copy the bundle following [consuming](../../../docs/consuming.md). Providers
are Elixir 1.20.5 and OTP 29.1.3; there is no Piece dependency.
