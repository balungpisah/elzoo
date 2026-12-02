# ELZ-518 — assembly/run-host: a start deadline and a reap end a Run whose Unit is replaying a pending input, and the ELZ-483 Limit about it goes

- Dependencies: ELZ-483, ELZ-506, ELZ-517

Defect #1203, part 3 of 3 (the order is in draft
ELZ-516). The PR closes #1203.

The dependencies:
- ELZ-483 (pull request #1196) adds the start deadline, the reap of a start, the
  start test file `test/elzoo/run_host_start_test.exs`, and the README Limit that
  this task removes.
- part 2 (task ELZ-517, after part 1)
  makes the Unit's start stoppable; this task proves it end to end in the Piece
  that reported it.
- ELZ-506 is the last of the run-host tasks before this one (it depends on
  ELZ-483, ELZ-500 and ELZ-503). They change `README.md`, `piece.json` and the
  release-plan row of the same Piece, so this task waits for it. Ordering only.

## Outcome and scope

A change of the ready Piece `assembly/run-host` under the same Piece ID, in
`pieces/assembly/run-host/**`: one test scenario and Contract text. No `lib/`
change is expected. If the scenario fails with parts 1 and 2 merged, stop and
report the failure on the issue: the fix then belongs to those Pieces, not to a
workaround here.

Facts checked on `main` at `ac5701ff` and on the head `9ed33bd5` of pull
request #1196. Confirm each after ELZ-483 and part 2 have merged.

- The Run's runner opens its Unit with `DynamicUnits.start/2` (through the
  engine's `start_unit/2`, `run_engine.ex` 3359-3367) in a process of the Run.
  The keep-alive touches it with `DynamicUnits.start/2` too (`runner.ex`
  640-647).
- The teardown stops the Unit with `stop_unit/1` (`run_host.ex` 1691-1703):
  `DynamicUnits.stop/2`, and on `:ok` it waits for the Unit and the processes
  that the Unit started (the Writer), found by `unit_processes/2`
  (1707-1716). It retries every second while the stop is not confirmed.
- The Unit and its Writer are the directory's processes, not under the Run's
  group leader, so the teardown cannot kill them directly.
- With ELZ-483, README "Limits" says: "A teardown cannot be confirmed while the
  Unit directory is still opening the Run's Unit ... Neither the start's caller
  nor the reap is answered, nor the reservation freed, until that replay returns
  (and the shared directory starts or stops no other Unit meanwhile)", and two
  other sentences point to it ("except while the directory is still opening the
  Run's Unit"). `piece.json` carries the same limit.
- After parts 1 and 2: the directory does not wait for a Unit's recovery; a stop
  of a recovering Unit ends within the Unit's shutdown policy (5,000 ms, then a
  kill), and the Writer ends with it.

## The change

- Test, in `test/elzoo/run_host_start_test.exs`: the scenarios below, with a
  Run whose stream holds a pending Unit input whose replay the test holds (a
  test pattern step that waits for a message on replay; no sleep).
- README: delete the Limit item quoted above and the two "except while the
  directory is still opening the Run's Unit" clauses. In their place, one
  sentence: a start deadline or a reap ends a start whose Unit is still
  recovering; its teardown stops the Unit within the Unit's shutdown policy.
  No `## Changes` entry: the change removes a limit and refuses nothing.
- `piece.json`: remove the limit; the test claim names the new scenarios. The
  `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/assembly/run-host/test/elzoo/run_host_start_test.exs`,
`pieces/assembly/run-host/README.md`, `pieces/assembly/run-host/piece.json`, the
Piece's `entries` row in `docs/plans/release-plan.json`, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

Each answer named below must arrive while the hold is still in place (the test
releases the replay only after every assertion). Use a wait of 30,000 ms only as
the failure bound, not as the claim. Record the measured times in the PR.

1. **`start_deadline_ends_a_held_replay`**: a Run whose Unit replay is held, with
   a `start_timeout_ms` of 1,000. `start_run/3` returns
   `{:error, :start_timeout}` while the replay is held. After it: the Run has no reservation
   (`status/2` gives `{:error, :not_running}`), the Unit and its Writer are not
   alive, and a new `start_run/3` of the same Run (replay released) succeeds.
2. **`reap_ends_a_held_replay`**: the same hold with a large
   `start_timeout_ms`; `reap/2` of the start returns its reaped result while
   the replay is held, with the same after-state as 1.
3. **`other_runs_go_on_during_a_held_replay`**: while Run A's replay is held,
   Run B starts and stops (its `start_run/3` and teardown return) while A's
   replay is held.
4. Every existing test of the Piece passes: `mix test pieces/assembly/run-host/test`
   exits 0.
5. Negative control: run groups 1–3 against `runtime/durable-unit` as before
   part 2 (a temporary revert of its `handle_continue` change in the worktree,
   then reverted). Groups 1–3 then fail: their answers do not arrive while the
   hold is in place (checked with a 10,000 ms refute). Record the failures.
6. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one review.
