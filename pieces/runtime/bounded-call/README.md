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

`Elzoo.BoundedCall.run(fun, timeout_ms)` and
`Elzoo.BoundedCall.run(fun, timeout_ms, supervisor: sup)`:

- `fun` is a zero-arity function.
- `timeout_ms` is an integer in 0..4,294,967,295. Anything else raises
  `FunctionClauseError` in the caller before any process starts.
- With `supervisor:`, `sup` is a `Task.Supervisor` (pid or name). No other
  option is accepted: anything else raises `ArgumentError`, also before any
  process starts.

The result is one of:

- `{:ok, value}`: `fun` returned `value`;
- `{:error, :crashed}`: `fun` raised, threw or exited, or its process ended
  before it answered (a kill included);
- `{:error, :timeout}`: no answer within `timeout_ms`, measured from the call,
  start included;
- `{:error, :not_started}`, supervised variant only: the supervisor was absent
  or at `max_children`, and `fun` never ran.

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
   `{:ok, value}` or `{:error, :crashed}`, not `{:error, :timeout}`.
5. **P5 The caller's death stops the work.** When the caller goes down, the
   work's process is killed.
6. **P6 Down before return.** `run` returns only after the work's process has
   ended. After `run` returns, `fun` never starts later.
   - **P6a Return time.** `run` returns within `timeout_ms` plus the time to
     kill the work and see it end, and, in the supervised variant, plus the
     time `sup` takes to answer `terminate_child/2`. A start still pending in
     `sup` at the bound is not waited for: the caller stops the guard without
     waiting for the start, and the late start runs nothing.
   - **P6b Guard death.** If the guard ends without reporting (a kill from
     outside included), `run` returns `{:error, :crashed}` at once; the work
     ends through its link to the guard. A `sup` that has died before
     `terminate_child/2` counts as having removed the child.
7. **P7 `$callers`.** The work's process has the caller at the head of
   `$callers`, as a `Task` would, so ownership-based test doubles work.
8. **Supervised variant.** The work's process is a child of `sup` while it
   runs, so `sup`'s `max_children` counts it. Before `run` returns,
   `Task.Supervisor.terminate_child/2` of that child has returned (an
   `{:error, :not_found}` answer means the supervisor already removed it), so
   the slot is free at return. A start that `sup` performs after the call has
   returned neither runs `fun` nor logs anything.

### Mechanism

- The caller starts a guard with `spawn_monitor/1` and waits for its report or
  its `:DOWN`. At the bound, if the guard has not reported a started work
  process (it may still be inside `sup`'s start), the caller kills the guard
  and waits for its `:DOWN`; otherwise it sends the guard a stop.
- The guard traps exits, monitors the caller, and starts the work process
  linked to itself (with `spawn_link/1`, or under `sup` with
  `Task.Supervisor.start_child/2`). It reports the start to the caller and only
  then sends the work its go.
- The work process links to the guard as its first act, inside a `try`: a
  start that `sup` performs after the guard is gone returns at once and runs
  nothing, and nothing is logged. It then waits for the go, sets `$callers`,
  runs `fun` inside a `try`, and answers with its exit reason
  (`{:shutdown, {tag, result}}`, which a `Task` does not log), so the guard sees
  the answer only once the work has ended.
- The guard takes answers, stops and the caller's `:DOWN` in arrival order. It
  reports only after the work has ended and, under `sup`, after
  `terminate_child/2` has returned; the caller returns only after the guard's
  `:DOWN`.
- A start that spawned a work process but did not return `{:ok, pid}` (the
  call exited, or answered anything else) gives `{:error, :not_started}`:
  before it reports, the guard kills each work process linked to it, waits for
  its end and calls `terminate_child/2`, then exits `:shutdown`, so a work
  process that links later ends too.

## Limits

- The bound stops the BEAM process, not an external effect it started.
- A failure result proves nothing about what `fun` did.
- The bound is wall-clock time on a loaded node.
- No retry, queue or result cache.
- The caller's death is seen through a monitor, so the work may run briefly
  after it.
- A supervisor that does not answer delays the supervised variant's return.
  A start that `sup` performs after the call returned holds its slot until that
  late child ends, which it does at once without running `fun`.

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
  whose child ends before the return), plus the example.
  Finite scenarios, not proofs.
- Upstream: Elixir 1.20.5 `Task.Supervisor.start_child/3` and
  `terminate_child/2`, and `Task` processes that log nothing for a
  `{:shutdown, _}` exit; OTP 29.1.3 `spawn_monitor/1`, monitors, links,
  trap-exit, kill signals and per-sender signal order.
- Assumptions: callers pass a zero-arity function and, supervised, a
  `Task.Supervisor` that answers its calls.

## Operations

Telemetry is planned (no events; the Piece logs nothing). Config and Control
are not applicable: per-call operands only, and no long-lived process.

Copy the bundle following [consuming](../../../docs/consuming.md). Providers
are Elixir 1.20.5 and OTP 29.1.3; there is no Piece dependency.
