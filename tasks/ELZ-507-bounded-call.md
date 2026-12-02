# ELZ-507 — runtime/bounded-call: run one function in another process under a time bound, never linked to the caller

- Dependencies: none

## Outcome and scope

New Piece ID `runtime/bounded-call`, a runtime capability Piece. Before the
claim the coordinator publishes its `planned` `registry/catalogue.json` row
and its `docs/plans/release-plan.json` `entries` row with this task's job. This
new Piece is the job's one primary output.

It is written from the properties below. Two published tasks are its references, not its dependencies: the guards of ELZ-478 in `integration/ai-embedding` and of ELZ-480 in `integration/ai-batch`, as reading. It does not change
`integration/ai-batch`: that Piece moves to this one in its own adopt task,
whose acceptance requires ELZ-480's tests to pass unchanged on this Piece.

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

`Elzoo.BoundedCall.run(fun, timeout_ms)` and
`Elzoo.BoundedCall.run(fun, timeout_ms, supervisor: sup)`:

- `fun` is a zero-arity function.
- `timeout_ms` is an integer in 0..4_294_967_295. Anything else raises
  `FunctionClauseError` in the caller before any process starts.
- With `supervisor:`, `sup` is a `Task.Supervisor` (pid or name). No other
  option is accepted.

The result is one of:

- `{:ok, value}`: `fun` returned `value`;
- `{:error, :crashed}`: `fun` raised, threw or exited, or its process ended
  before it answered (a kill included);
- `{:error, :timeout}`: no answer within `timeout_ms`, measured from the call,
  start included;
- `{:error, :not_started}`, supervised variant only: the supervisor was absent
  or at `max_children`, and `fun` never ran.

No exception text, exit reason or value is logged or returned in any failure.

### Properties (the Contract)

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
     waiting for the start, and the late start runs nothing (below). A `sup`
     that never answers `terminate_child/2` delays the return; that is a
     Limit.
   - **P6b Guard death.** If the guard ends without reporting (a kill from
     outside included), `run` returns `{:error, :crashed}` at once; the work
     ends through its link to the guard. In the supervised variant, a `sup`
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
     `fun` and must log nothing. For example, the child's first act is
     `try do Process.link(guard) catch _, _ -> :gone end`; on `:gone` (or when
     the link's `:EXIT` arrives first) it returns at once without running
     `fun`, so `fun` never runs and nothing is logged (the child may end `:noproc` through the link's exit signal, which produces no report). (An unguarded
     `Process.link/1` to a dead guard raises `noproc`, and the Task then logs
     an error report with the reason and the function.)

One mechanism with these properties (the shape of ELZ-478's and ELZ-480's guards as reading, extended as above):

- the caller starts a guard with `spawn_monitor/1` and waits for its result or
  `:DOWN`; at the bound, if the guard has not reported a started work process,
  the caller kills the guard and waits for its `:DOWN`; otherwise it sends the
  guard a stop;
- the guard traps exits, monitors the caller and runs the work in a process
  linked to the guard (started under `sup` in the supervised variant);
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
- README Limits:
  - the bound stops the BEAM process, not an external effect it started;
  - a failure result proves nothing about what `fun` did;
  - the bound is wall-clock on a loaded node;
  - no retry, queue or result cache;
  - the caller's death is seen through a monitor, so the work may run briefly
    after it;
  - a supervisor that does not answer delays the supervised variant's return.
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
   `Process.info(self(), :monitors)` is `[]`; `:trap_exit` is still `true`.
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
6. **`timeout`**: a held `fun` with `timeout_ms` 50 gives `{:error, :timeout}`.
   At return, the work's process is not alive (monitor it from the test).
   Releasing it later sends nothing to the caller.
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
    `{:error, :not_started}`, and `fun` did not run (it would send a message).
13. **Supervised: `late_start_runs_nothing`**: a supervisor suspended
    (`:sys.suspend`) during the start, with `timeout_ms` 100. The result is
    `{:error, :timeout}`. After `:sys.resume`, `fun` does not run (no message
    within the failure bound), the supervisor has no child, and
    `capture_log` holds nothing.
14. **Negative controls**, temporary edits that are reverted, each recorded in
    the PR with its failure:
    - start the work with `spawn_link` from the caller: groups 2 and 4 fail
      (a leftover `:EXIT`; a dead non-trapping caller);
    - drop the guard's monitor of the caller: group 8 fails (the work
      outlives the caller);
    - report before the work's `:EXIT`: group 6 fails (the work is alive at
      return);
    - remove the `try` around `fun`: group 4 fails (no `:crashed`, or a
      log line with the raised text);
    - do not set `$callers`: group 9 fails;
    - make the guard read the stop before any result: group 7 gives
      `{:error, :timeout}`;
    - report on the child's `:EXIT` instead of after `terminate_child/2`:
      group 11b fails (`run` returns while `sup` is suspended), and group 11
      may fail (a `:not_started` on a free pool);
    - drop the child's first-act link to the guard: group 13 fails (`fun`
      runs after the call returned);
    - link with an unguarded `Process.link/1`: group 13 fails (an error report
      is logged).
15. **Gates.**
    - The small gate passes, including this new Piece alone in its own copied
      consumer (its tests must fit that run's 300 s limit):
      `mix check --piece "$(git merge-base origin/main HEAD)"` and
      `git diff --check` exit 0.
    - The exact-head `check-piece` is green.
    - The full review (concurrency), by a reviewer of another model family.
