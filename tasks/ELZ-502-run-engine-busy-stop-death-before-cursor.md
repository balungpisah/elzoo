# ELZ-502 — assembly/run-engine: wait for the directory to settle the killed Unit before the stop in the death-before-cursor test

- Dependencies: ELZ-496

Defect #1198, item 2. This is a test-only repair of the ready Piece
`assembly/run-engine`. It is published as an ordinary task for a claimed worker (not the coordinator one-PR path). It changes only `test/elzoo/run_engine_test.exs`, a
file that `piece.json` already lists. It has no output Piece ID, and changes no
Contract, `lib/`, `README.md`, `piece.json` or index row.

It depends on ELZ-496 (pull request #1211) only because that task also changes
`test/elzoo/run_engine_test.exs` (another test, near line 8691). ELZ-496 is
being amended in pull request #1210: confirm its final test diff first.

Reporting issue: #1198 has four items. This task repairs item 2. The PR refers
to #1198. The coordinator closes #1198 when the last of its repair tasks merges.

## Outcome and scope

Facts checked on `main` at `ac5701ff`. Confirm each when you start, after
ELZ-496 has merged. If one differs, stop and ask (line numbers can move:
confirm the code they name).

- **The test.** "refused queued Resource intent remains ordinary after death
  before cursor commit" (`test/elzoo/run_engine_test.exs` line 2518; #1198 cites
  the describe at 2491) wraps the Store with a `test_dispatch`. Once armed, it
  sends `:died_before_cursor` and `exit(:kill)`s the append that would commit
  the cursor (lines 2539-2560). The append runs in the Unit's Writer.
- **How the Unit ends.** The Unit's `writer_call/1` catches the Writer's exit
  as `{:indeterminate, :storage_unknown}`
  (`pieces/runtime/durable-unit/lib/elzoo/durable_unit.ex` 215-219). The
  step's `handle_call` then replies and stops with `{:shutdown, :durable_unit_indeterminate}`
  (lines 101-105). A `:transient` child (line 4) is not restarted for a
  `{:shutdown, _}` reason. So the Unit ends, and the directory must learn that
  it ended.
- **The test then calls a single stop.** After `assert_receive :died_before_cursor`
  it calls `GenServer.stop(engine)`, then `assert :ok = DynamicUnits.stop(directory, c.prefix)`
  once (lines 2620-2623).
- **When the stop answers `:busy`.** `DynamicUnits.stop/2` answers
  `{:error, :busy}` whenever `locate/2` cannot yet tell the Unit as live or
  absent (`pieces/runtime/dynamic-units/lib/elzoo/dynamic_units.ex` 237-305).
  The dynamic-units README declares it: "known start/stop/restart uncertainty
  is `{:error, :busy}`" (line 60). The engine's own code treats a stop that is
  not `:ok` as declared uncertainty (`run_engine.ex` 5432-5440).
- **The same busy stop was repaired twice before.** ELZ-402 (#976) and ELZ-413
  (#1008, commit `aa46059b`) both wait for the directory before a single stop
  that must return `:ok`.
- **Evidence: likely only, not reproduced.** 100 of 100 unchanged runs passed
  on a quiet host. In a diagnostic run (a temporary edit, reverted), 2,000
  consecutive `DynamicUnits.find/2` calls straight after `GenServer.stop(engine)`
  all answered `:not_found`, and the directory held no entry for the Unit. So
  on a quiet host the directory has settled before the stop arrives. #1198 saw
  `:busy` once on a loaded host.
- **One candidate window, from the code, not reproduced.** The Unit's pid is no
  longer alive while `DynamicSupervisor.which_children/1` still lists it,
  because the supervisor has not yet handled the child's EXIT. `locate/2` then
  answers busy (`dynamic_units.ex` 284-303). A stale Registry name
  (`Registry.whereis_name/2` checks liveness) and a restart are ruled out.
- **The repair does not depend on which state gave the busy:** the Contract
  declares `:busy` for this uncertainty.

## The repair

Before `assert :ok = DynamicUnits.stop(directory, c.prefix)` (line 2623):

- Wait, under the file's existing total time bound (the `bounded/2` helper at
  about line 6209, which ELZ-413 used), until `DynamicUnits.find(directory, c.prefix)`
  answers `{:ok, _}` or `:not_found`.
- Any other answer retries until `bounded/2` fails the test.
- Then assert that the single stop is `:ok`.
- Add a comment that names #1198 and the declared `:busy`.

No other test changes. Other single stops in the file (lines 1397, 1706, 2240,
3712 and 4887) are out of scope unless they follow a Unit's end in the same
way. List any that do in the PR.

## Acceptance

1. `mix test pieces/assembly/run-engine/test/elzoo/run_engine_test.exs:<line> --repeat-until-failure 200`
   (one launch) and `mix test pieces/assembly/run-engine/test` exit 0 on the
   disposable PostgreSQL.
2. **Negative control**, a temporary edit that is reverted and never committed.
   No mechanism outside `runtime/dynamic-units` can hold the busy window:
   - a suspended directory or supervisor blocks the stop instead of answering
     busy;
   - `unit_options` is not called again on a supervisor restart
     (`dynamic_units.ex` 205, 209-216);
   - the Unit is not restarted at all here.

   So the control edits `pieces/runtime/dynamic-units/lib/elzoo/dynamic_units.ex`
   in the worktree. `operate({:find, _}, state)` and `operate({:stop, _}, state)`
   (lines 164-173) answer `{:error, :busy}` for the first two calls for this
   identity, counted in one `:persistent_term` counter shared by `find` and
   `stop`, and then behave as today. With separate counters, the stop's own
   first call would answer busy after the wait, and the repaired test would
   fail the control.
   - With the repair, the test passes: the wait sees busy, then `:not_found`,
     then the stop is `:ok`.
   - With the wait removed, the stop returns `{:error, :busy}`.

   Record both, and revert the edit.
3. Record in the PR how many `find` answers were `{:error, :busy}` over the
   group-1 repeats (a temporary counter, reverted). Zero is acceptable, and is
   the expected count on a quiet host.
4. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0. Require a green exact-head `check-piece`, the light review of
   `AGENTS.md` section 6, and the automated review pass or its authorized
   replacement before the queue.

## What would show that this did not fix the report

A failure of the same test at the new wait (`bounded/2` exhausted with the
last answer `{:error, :busy}`) would mean that the directory stays busy and
does not settle. That would be a dynamic-units defect, not a test defect.
Report it with the directory's state (`:sys.get_state(directory).entries`) and
the supervisor's children at that moment.
