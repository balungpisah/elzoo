# ELZ-516 — runtime/dynamic-units: a start and a route run outside the directory, so one Unit's slow start, callback or barrier holds no other identity

- Dependencies: ELZ-501

Defect #1203, part 1 of 3. The repair has three tasks, in this order:

1. this task (`runtime/dynamic-units`): the directory never waits on one
   identity's start, `unit_options` callback, first answer or route barrier,
   and a start's `{:ok, pid}` keeps its meaning;
2. task ELZ-517 (`runtime/durable-unit`):
   the Unit's recovery leaves `init/1`;
3. task ELZ-518 (`assembly/run-host`): the
   end-to-end scenario of #1203 and the removal of ELZ-483's Limit.

The order matters. Part 2 alone would make `start/2` answer `{:ok, pid}` before
the Unit has recovered, and `{:ok, pid}` for a Unit whose recovery then fails,
which breaks this Piece's Contract ("`{:ok, pid}` for its existing or newly
recovered child"; "child-init failure is `{:error, :start_failed}`"). This task
keeps that Contract with today's Unit and after part 2. The PR refers to #1203
and does not close it; the coordinator closes #1203 when part 3 merges.

It depends on ELZ-501 for
`DurableUnit.snapshot/2`, which takes a limit.

## Outcome and scope

A change of the ready Piece `runtime/dynamic-units` under the same Piece ID, in
`pieces/runtime/dynamic-units/**`. One Piece directory, no shared path.

Facts checked on `main` at `ac5701ff`. Confirm each when you start. If one
differs, stop and ask.

- `wake/3` (`lib/elzoo/dynamic_units.ex` 193-236) runs the `unit_options`
  callback (line 205) and `DynamicSupervisor.start_child/2` (line 219) inside
  the directory's call. OTP runs a child's `init/1` in the child's process, and
  the supervisor waits for it synchronously, in a start and in a restart. Until
  `init/1` returns, that supervisor answers nothing. So for the whole
  `DurableUnit.init/1` both the supervisor and the directory wait, and every
  other directory call (and every `which_children/1` or `terminate_child/2`
  that `locate/2` and `sleep/2` make, lines 270 and 247) waits behind it.
- `DurableUnit.init/1` today does the whole recovery: the Writer's start and
  journal replay, the replay of a pending input through the operator
  (`finish_pending/1`) and the first offer pass (`durable_unit.ex` 48-84).
- `operate({:route, ...})` (175-190) sends the message and then calls
  `DurableUnit.snapshot(pid)` (5,000 ms) inside the directory, so a Unit busy
  in a live step holds every other identity for up to 5 s per `route/3`. The
  Piece's own example uses `route/3` (`examples/sleep_wake.exs` 40, 48).
- The README does not ask the `unit_options` callback to be prompt
  ("Construction and Needs", 8-38). DY8 (`dynamic_units_test.exs` 717-740)
  pins "every call waits behind a start" held by that callback, and DY9
  (742-757) the same for `route/3`'s wake.
- Reproduced on `ac5701ff` with a temporary test (removed afterwards), with the
  DY fixture `Operator` whose `{:block, add}` input waits for `:continue`:
  - a Unit killed while evaluating `{:block, 1}` is restarted by the
    supervisor; its `init` replays the pending input and blocks. For 3 s,
    `start(d, "v")`, `stop(d, "u")` and `find(d, "v")` from other processes
    were all unanswered; all answered at once after `:continue`;
  - `stop(d, "u")` of a Unit blocked in a *live* step returned `:ok` in
    5,001 ms (the Unit's shutdown policy, then a kill), leaving the input
    pending; a following `start(d, "u")` blocked in the replay, and
    `find(d, "v")` was unanswered for 2 s, until `:continue`.

  So a Unit busy in a step can be stopped in bounded time, and a Unit busy in
  its `init` cannot.
- `start_unit/4` (36-43) sends `{:unit_started, identity, generation, pid}`
  after `DurableUnit.start_link/1` returns; `install/4` (308-319) arms the idle
  timer at once.
- README 43-44 ("newly recovered child"), 60-62 (`:busy`, `:start_failed`),
  67-80 and 92-96 (a start and slow recovery hold the directory; the 834-row
  observation); `piece.json` limits line 15 says the same.

## The change

- **A start runs outside the directory.** For an identity it does not hold, the
  directory records the identity as *starting* and spawns one per-start
  process, which it monitors and does not link. That process runs the
  `unit_options` callback and `DynamicSupervisor.start_child/2`, then calls
  `DurableUnit.snapshot(pid, :infinity)` as the first-answer barrier, and
  reports each step to the directory, tagged with the generation. The
  directory never waits for it. A callback failure is `{:error, :start_failed}`
  as today; `{:error, :max_children}` is `{:error, :capacity}` as today.
- **A supervisor restart** announced by `{:unit_started, ...}` is starting too,
  with a barrier process of its own and no waiting caller.
- **A start's reply waits for the barrier**: the caller of `start/2` (and of
  each further `start/2` of the same identity while it is starting) gets
  `{:ok, pid}` when the barrier answers. When the Unit ends before the barrier
  answered: `{:error, :start_failed}` if it ended with a terminal reason
  (`:normal`, `:shutdown`, `{:shutdown, _}`), else `{:error, :busy}`.
- **While an identity is starting**: `find/2` returns `{:error, :busy}`;
  `route/3` returns `{:error, :busy}` and sends nothing. No idle timer runs
  while starting; the deadline is armed when the barrier answers (README
  "Deadlines reset after successful creation"). A report of a generation the
  directory no longer holds is not acted on, except as below.
- **A stop of a starting identity**: when the pid is known, `terminate_child/2`
  as today (bounded by the shutdown policy). When the callback or
  `start_child/2` is still in flight, the directory marks the start cancelled
  and replies to the stop when the per-start process reports: `:ok` after the
  callback failed or `start_child/2` returned an error, or after
  `terminate_child/2` of the reported pid. Each
  waiting start gets `{:error, :busy}`.
- **No kill while a start may be in flight.** The directory never kills a
  per-start process while its callback or `start_child/2` may be in flight; it
  kills it only in the barrier stage.
- **A cancelled generation's child is stopped.** A
  `{:unit_started, identity, generation, pid}` whose generation was cancelled or
  dropped is answered by `terminate_child/2` of that pid, never ignored, so no
  child is left without an entry.
- **The spec names the directory.** The child spec that the per-start process
  builds names the directory, not the per-start process, in `start_unit/4`'s
  arguments.
- **`route/3`'s barrier runs outside the directory.** After a wake (or for a
  live Unit), a route process sends the message to the Unit and then calls
  `DurableUnit.snapshot(pid, 5_000)`. Sender and caller are the same process,
  so OTP same-sender ordering, the README's barrier rule, still holds. The
  route process replies directly to its caller when the barrier returns or
  exits, with `{:ok, :routed}` or `{:indeterminate, :delivery}`, and then
  reports completion to the directory. The reply can arrive before the
  directory's idle bookkeeping. While a route barrier is outstanding, the
  identity is live for `find/2` and `start/2`, and idle expiry waits. The
  directory monitors the route process and retires the outstanding route
  when the process reports or dies, for the same Unit incarnation. Only a
  normally completed barrier of that incarnation refreshes the idle deadline.
  A route process that ends without reporting is answered
  `{:indeterminate, :delivery}` by the directory if its caller is still
  unanswered, and does not refresh the deadline. A caller that stops
  waiting does not cancel the operation, including a route that started a
  wake. A replacement Unit starts with no outstanding route of the old one,
  and a report for an old Unit cannot change a replacement's deadline. An
  expiry that came while routes were outstanding acts once the last one is
  retired, for that incarnation, if no successful refresh has superseded
  it.
- **README.** Replace the hold sentences (67-80, 92-96) with what is now true:
  - the directory waits for no identity's callback, start, first answer or
    route barrier; a start's reply waits for the new Unit's first answer;
    how long `DurableUnit.start_link/1` takes is `runtime/durable-unit`'s
    Contract;
  - a stop of a starting or busy Unit holds the shared child supervisor, and
    so every directory call that asks it, for at most the Unit's shutdown
    policy (5,000 ms, then a kill). `DynamicSupervisor.terminate_child/2` waits
    inside the supervisor;
  - a Unit that never gives its first answer stays starting (`find/2` and
    `route/3` `:busy`, no idle timer) until a stop ends it.

  - replace "Start, route, stop and idle expiry serialize in the controller"
    (README 85) with: the controller orders its own bookkeeping; a start's
    callback, child start and first answer, and a route's send and barrier,
    run in per-call processes. Two routes from different callers to one
    identity have no order between them; one caller's routes are ordered,
    since each returns after its barrier.

  Keep the 60,000 ms call limit and its "the caller gives up the wait" text.
- **`## Changes`**: one entry under the breaking-change rule of `AGENTS.md`
  section 4. Outputs change: a Unit that ends before its first answer gives
  `:start_failed` or `:busy`, not `{:ok, pid}`; `find/2` and `route/3` answer
  `:busy` while an identity is starting. DY8's rule (every call waits behind a
  start) is gone: a slow `unit_options` callback or a slow route barrier no
  longer holds other identities. How to move: treat `:busy` as today's
  declared start uncertainty.
- **`piece.json`**: the limits line 15 and the `control` contract as above;
  the test claim names the new scenarios. The `entries` row in
  `docs/plans/release-plan.json` gets the new `manifest_sha256` and `note`
  (keep its primary `job`). Then regenerate the index files.

Paths: `pieces/runtime/dynamic-units/**`, its `entries` row in
`docs/plans/release-plan.json`, and the generated `LEDGER.md`,
`docs/plans/views.md` and `docs/plans/dependencies.mmd`.

### Not in scope

The Unit's own recovery (part 2).

## Acceptance

The scenarios must hold under today's Unit and after
`ELZ-517` (part 2) moves recovery into
`handle_continue/2`, because part 2's gate runs these tests. Put the hold in
one test helper that chooses by the installed Unit:

- the helper calls `Code.ensure_loaded?(Elzoo.DurableUnit)` first, because
  `function_exported?/3` is false for a module that is not loaded yet;
- when `function_exported?(Elzoo.DurableUnit, :handle_continue, 2)` is false
  (recovery in `init`): the `offer` callback, which `init` calls for a pending
  outbox item, sends the Unit itself `{:durable_unit_input, id, {:block, 1}}`
  (for group 3, `:fail`), so the barrier's call waits behind it;
- when it is true (recovery after `init`): the stream holds a pending input
  `{:block, 1}` (for group 3, a pending `:fail`), whose replay in
  `handle_continue/2` holds the Unit, so the barrier's call waits behind the
  continue.

No sleep. In the PR, record a run of groups 1-3 against a local copy of part
2's change (temporary, reverted), or state that part 2 is not yet written and
that part 2's gate will run them.

Each answer named below must arrive while the hold is still in place (the test
releases it only after every assertion). Use a wait of 30,000 ms only as the
failure bound, not as the claim. Record the measured times in the PR.

1. **`start_waits_for_first_answer_not_the_directory`**: with "held" held before
   its first answer: the first `start(d, "held")` and a second one from another
   process are not answered; while held, `start(d, "other")` returns
   `{:ok, _}`, `find(d, "held")` returns `{:error, :busy}`, and
   `route(d, "held", msg)` returns `{:error, :busy}` with no `{:evaluated, ...}`
   for `msg`. With `idle_ms` 200, "held" is still alive and starting when
   those answers have arrived. After `:continue`, both starts return the same
   `{:ok, pid}`, and `find(d, "held")` returns it.
2. **`stop_ends_a_starting_unit`**: with "held" held as in 1, `stop(d, "held")`
   returns `:ok` while the hold is in place. Each waiting start returns
   `{:error, :busy}`. The Unit and the Writer it linked are not alive, the
   supervisor counts no active child and the Registry has no "held" entry. A
   later `start(d, "held")` returns `{:ok, pid2}`.
3. **`unit_that_ends_before_its_first_answer`**: the held input is `:fail`, so
   the Unit stops `{:shutdown, :durable_unit_transition_failed}` before the
   barrier's answer. `start(d, id)` returns `{:error, :start_failed}`, and the
   directory has no entry and no timer for `id`. On the base the start returns
   `{:ok, pid}`.
4. **DY8 rewritten**: with the `unit_options` callback held for "held",
   `find(d, "other")` and `stop(d, "other")` return while it is held, and both
   starts of "held" return the same `{:ok, pid}` after the release.
5. **DY9 rewritten**: the same for `route/3`'s wake: while the callback is held,
   `find(d, "other")` returns; after the release the route returns
   `{:ok, :routed}` and the input is evaluated once.
6. **`route_barrier_does_not_hold_the_directory`**: with a live Unit held in a
   step, `route(d, "held", msg)` is unanswered while `start(d, "other")` and
   `find(d, "other")` return. After 5,000 ms the route returns
   `{:indeterminate, :delivery}`, as today.
   The route answers from its route process; the test establishes that the
   route's snapshot call is queued at the held Unit before it starts the other
   calls. While the barrier is outstanding, `start(d, "held")` returns
   `{:ok, unit}` as well, and the route's `{:indeterminate, :delivery}`
   arrives with the directory suspended.
7. **`stop_during_callback_leaves_no_child`**: with the `unit_options` callback
   held for "held" (DY8's hold), `stop(d, "held")` from another process, then
   release the callback. The stop returns `:ok`, each waiting start returns
   `{:error, :busy}`, and afterwards the supervisor has no child and the
   Registry has no "held" entry; a later `start(d, "held")` returns `{:ok, _}`.
7a. **`orphan_of_a_dead_starter_is_stopped`**: with the supervisor suspended
   (`:sys.suspend(sup)`) after the `unit_options` callback for "held" has
   returned, so that the per-start process is blocked in `start_child/2`, the
   test kills the per-start process (its pid is sent by the callback), calls `stop(d, "held")` from another process, and then resumes the supervisor; the stop returns `:ok`. Afterwards the
   supervisor has no child and the Registry has no "held" entry, and a later
   `start(d, "held")` returns `{:ok, _}`.
8. Every other existing test of the Piece (DY1–DY7) passes:
   `mix test pieces/runtime/dynamic-units/test` exits 0. The small gate runs
   `assembly/run-engine` and `assembly/run-host`. Any of their tests that calls
   `DynamicUnits.find/2` right after a Unit's supervisor restart can now meet
   `{:error, :busy}` for one barrier round-trip. If one fails that way, stop and
   report: do not edit another Piece's test here.
9. Negative controls, temporary edits that are reverted, each recorded:
   - call `DurableUnit.snapshot(pid, :infinity)` inline in the directory instead
     of in the per-start process: group 1's `start(d, "other")` is then not
     answered while the hold is in place (checked with a 10,000 ms refute);
   - run the `unit_options` callback in the directory again: group 4's
     `find(d, "other")` is not answered while the callback is held;
   - put `route/3`'s snapshot back inline: group 6's `start(d, "other")` is not
     answered while the route waits;
   - ignore a `{:unit_started, ...}` of a cancelled or dropped generation, as
     today's `handle_info` does: group 7a then keeps the orphan (a Registry
     "held" entry; `start(d, "held")` is `{:error, :busy}`).
10. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one review (concurrency).
