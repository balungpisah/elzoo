# ELZ-517 — runtime/durable-unit: recovery runs in the started Unit, not in init, so a supervisor's start or stop of a recovering Unit does not wait for its pattern step

- Dependencies: ELZ-501, ELZ-516

Defect #1203, part 2 of 3 (the order is in ELZ-516). The PR refers to #1203 and does
not close it.

It depends on ELZ-501, which
changes the same files (`lib/elzoo/durable_unit.ex`, `README.md`, `piece.json`,
`test/elzoo/durable_unit_test.exs`) and itself depends on ELZ-457. It depends
on part 1: without it, `runtime/dynamic-units` would answer a start before this
task's recovery has run, and its tests (a dependent ready Piece, run by this
task's small gate) would see `{:ok, pid}` where they expect `:start_failed`.
Confirm the facts after both have merged.

## Outcome and scope

A change of the ready Piece `runtime/durable-unit` under the same Piece ID, in
`pieces/runtime/durable-unit/**`. One Piece directory, no shared path.

Facts checked on `main` at `ac5701ff`. Confirm each when you start. Line numbers
move with ELZ-457 and ELZ-501; confirm the code they name. If one differs, stop
and ask.

- `init/1` (`lib/elzoo/durable_unit.ex` 48-84) does the whole recovery before it
  returns: `Writer.start_link/1` (which replays the stream from the Store),
  the model read, `finish_pending/1` (applies the operator to a pending input
  and appends its result, 166-173) and the first `offer_pass/1` (calls the
  caller's `offer` callback). A failure returns `{:stop, {:shutdown, reason}}`,
  so `start_link/1` returns `{:error, {:shutdown, reason}}`.
- OTP runs a child's `init/1` in the child's process, and the supervisor waits
  for it synchronously, in a start and in a restart. Until `init/1` returns,
  that supervisor answers nothing: no other start, no `which_children/1`, no
  `terminate_child/2`. A stop of the
  initializing Unit is therefore impossible until `init/1` returns, while a
  stop of a Unit busy in a *live* step ends within its shutdown policy
  (`use GenServer` default, 5,000 ms, then a kill). Both reproduced on
  `ac5701ff` through `runtime/dynamic-units` (see part 1's facts): a blocked
  pending-input replay held the shared DynamicSupervisor and directory until
  the step returned; a stop of a Unit blocked in a live step returned `:ok` in
  5,001 ms.
- The README makes the operator "pure deterministic terminating" a Need (line
  21), so an operator that never returns breaks a Need. A long but finite
  replay does not: README 104 says "Input retention does **not** bound ...
  recovery time", and `runtime/dynamic-units` observed 3.0 to 4.9 s for one
  start at 834 journal rows. Either holds the shared supervisor today.
- The Unit traps exits (line 49). `terminate/2` stops the Writer (122, 241).
  The Writer is linked to the Unit and does not trap exits.
- README 69-70 and 82-84: a persistent transition failure and an unavailable
  store, unknown version or damaged replay "fail startup".
  `durable_unit_test.exs` asserts those as `start_link/1` results at lines
  250-255 (DU3, a recovery killed while evaluating), 409 (DU5), 533 and 659-664
  (DU8).

## The change

- `init/1` keeps only the trap-exit flag and option validation (an invalid
  option is still `{:stop, :invalid_options}`, so `start_link/1` still returns
  `{:error, :invalid_options}`). It returns `{:ok, state, {:continue, :recover}}`.
- `handle_continue(:recover, state)` does what `init/1` does today, in the same
  order and with the same results: Writer start, model read, `finish_pending/1`,
  first `offer_pass/1`. A failure stops the Unit with the same
  `{:shutdown, reason}` that `init/1` returns today, so the transient child is
  not restarted. `terminate/2` works when no Writer has started yet.
- Calls and info inputs that arrive during recovery wait in the mailbox and are
  handled after it, as GenServer orders a continue before any message. No new
  message, state or timer.
- README: a "Startup and recovery" paragraph: `start_link/1` returns once
  options are valid; recovery runs in the Unit before any call or input is
  handled; a recovery failure is the Unit's exit with the reason listed today,
  seen by a link or monitor set before it, a supervisor, or a call already
  waiting (a later call to the exited pid or an unbound name exits with
  `:noproc`; a rebound name reaches the replacement); a stop during recovery
  takes at most the shutdown policy. Replace "fail startup" (69-70, 82-84)
  accordingly. `## Changes`: one entry under the breaking-change rule of
  `AGENTS.md` section 4 (an output and a failure guarantee change:
  `start_link/1` returns `{:ok, pid}` for a Unit whose recovery then fails, and
  a linked caller that does not trap exits receives that exit). How to move:
  start the Unit under a supervisor (already a Need), and wait for recovery
  with any call, for example `snapshot/2` from ELZ-501.
- `piece.json`: the `contract` and the test claim. The `entries` row in
  `docs/plans/release-plan.json` gets the new `manifest_sha256` and `note`
  (keep its primary `job`). Then regenerate the index files.

Paths: `pieces/runtime/durable-unit/**`, its `entries` row in
`docs/plans/release-plan.json`, and the generated `LEDGER.md`,
`docs/plans/views.md` and `docs/plans/dependencies.mmd`.

### Not in scope

A time bound on the operator (it stays a declared Need: a step that hangs is
stopped by its supervisor, as a live step is today). `runtime/dynamic-units`
(part 1) and `assembly/run-host` (part 3).

## Acceptance

Hold a pending-input replay with the test file's probe operator (`probe(%{block: true})`,
as DU3 does), not a sleep. The test process traps exits, or starts the Unit with
`GenServer.start/3` and monitors it, wherever a Unit may exit with a
`{:shutdown, _}` reason: `start_link/1` links the test process to the Unit.

Each answer named below must arrive while the hold is still in place (the test
releases it only after every assertion). Use a wait of 30,000 ms only as the
failure bound, not as the claim. Record the measured times in the PR.

1. **`start_returns_before_recovery`**: a stream with a pending input whose
   replay is held. `DurableUnit.start_link(opts)` returns `{:ok, pid}` while the
   replay is held. In a second setup (the first Unit stopped), under a
   `DynamicSupervisor`, `start_child/2` of a stream with the same held replay
   returns `{:ok, pid}` while held, and `which_children/1` answers while held.
   `snapshot(pid, 100)` exits `{:timeout, _}` while held. After the
   release, `snapshot/1` returns the replayed state, the store has the result
   record, and the outbox item was offered once.
2. **`stop_during_recovery`**: under a `DynamicSupervisor`, with the replay held,
   `terminate_child/2` returns `:ok` while the hold is in place. The Unit and the Writer
   it started are not alive (monitor both before the stop). The input is still
   pending: a later start replays it once.
3. **`input_during_recovery_waits`**: with the replay held, `step/3` of a new
   input from another process is not answered; after the release it returns
   `{:ok, :applied}`, and the operator saw the replayed state as its base
   (ordering: pending input first, then the new one).
4. **`recovery_failure_is_the_units_exit`**: the existing recovery faults, a
   pending poison input (DU8, line 533), a pruned prefix with no usable v1
   checkpoint (DU5, line 409), an unknown schema version and an unavailable
   head (DU8, lines 659-664): the test process traps exits (or starts the Unit
   with `GenServer.start/3` and monitors it); `start_link/1` returns
   `{:ok, pid}` and the test then sees the Unit exit `{:shutdown, :durable_unit_transition_failed}` for the first and
   `{:shutdown, :durable_unit_recovery_failed}` for the others. Under a `Supervisor` it is not
   restarted. Invalid options still return `{:error, :invalid_options}`.
5. Every existing test passes. Only the asserts at 250-255, 409, 533 and
   659-664 (DU3, DU5 and DU8, as written at `ac5701ff`), and the assert of
   "#1125 a failed model query at start is a recovery failure" (added by
   ELZ-457, line 209 at `1048a5f2`), change, from a `start_link/1` error to
   the exit of the started Unit with the same reason; name each change in
   the PR. DU7 also gains one line before the winner's first step,
   `assert DurableUnit.snapshot(loser) == DurableUnit.snapshot(winner)`,
   so both Units have recovered before the winner steps, as `start_link/1`
   ensured before; its asserts do not change.
   `mix test pieces/runtime/durable-unit/test`
   exits 0, and the small gate's dependents (`runtime/dynamic-units` with part
   1's scenarios, `assembly/run-engine`, `assembly/run-host`) pass. If part 1's
   scenarios fail under this change, stop and report on the issue; do not edit
   `runtime/dynamic-units`.
6. Negative control, a temporary edit that is reverted: call the recovery from
   `init/1` again. Group 1's `start_link/1` then does not return while the
   replay is held. Record the failure.
7. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and the full review (durable state,
   concurrency).
