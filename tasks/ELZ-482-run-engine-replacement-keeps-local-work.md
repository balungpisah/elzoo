# ELZ-482 — assembly/run-engine: a replacement Unit keeps the local work that the engine holds

- Dependencies: none

Closes #1128.

## Outcome and scope

Change `pieces/assembly/run-engine/**` under the existing Piece ID
`assembly/run-engine`.

On `main`, when the engine's Unit has been replaced (a Unit that started after
the engine's Unit stopped, for example after a crash), `checked_unit/1`
(`lib/elzoo/run_engine.ex`, about lines 3407-3430) resets the engine's
`work: %{}` (slot key to AsyncWork ref), `lost: %{}` and `pending_local: []`
and then runs `resume_recovery/1`, whose `recover_local/1` (about lines
3536-3549) settles every `local_work` slot in `:running` as `failed` with
reason `local_restart`. The AsyncWork tasks of those slots are not cancelled:
the only `AsyncWork.cancel/2` call (about line 2852) is the cancel control's,
and it reads `s.work`, which was just emptied. So the task keeps running and
keeps its AsyncWork capacity until its own deadline, can perform its side
effect after the engine recorded it failed, and a pattern that retries the
step performs the effect a second time. Under `assembly/run-host` AsyncWork
has `max_concurrency: 1` (`pieces/assembly/run-host/lib/elzoo/run_host/runner.ex`,
`async/1`), so every later `local_work` dispatch of that Run gets
`{:error, :capacity}` from `AsyncWork.start/4` and is settled
`failed`/`local_unavailable` (about lines 4108-4119) until the orphan's
deadline.

The root cause is that Unit-scoped state and engine-scoped state are reset
together. The AsyncWork tasks belong to the engine process (they are started
under `s.opts.async_work`, which survives the Unit), and AsyncWork offers
exactly one terminal outcome for each accepted work: `{:completed, value}`,
or `{:lost, :unavailable | :killed | :timed_out}`
(`pieces/runtime/async-work/README.md`). `recover_local/1`'s own comment
already states the intended rule: it records the loss of running local work
"whose task this engine does not hold". The fix makes the code follow it
instead of cancelling the work:

1. `checked_unit/1` keeps `work` and `pending_local` across a replacement
   Unit; it still resets the Unit-scoped fields (`unit`, `state`, `decoded`,
   `lost`, `recovering`, `released`).
2. `recover_local/1` records `local_restart` only for a `local_work` slot in
   `:running` whose key has no task in `s.work`. At a start (a new engine
   process, `work` empty) that is every running slot, as today. At a
   replacement Unit, a slot whose task this engine holds stays `:running`,
   and the task's own outcome settles it, through the existing delivery path
   (`accept_local_work_input/3`, including the keep-until-recovery-finishes
   rule of `pending_local`).
   The engine drops a key from `s.work` when its slot settles, by any path
   (the task's outcome, a cancel, an expiry pass, an Attempt change or the
   end of the Run), so `s.work` names only tasks of slots that are still
   `:running`. A held task whose single AsyncWork offer is lost (a `wrap`
   failure, an absent owner, or a delivery that raises and is dropped by the
   rescue of `handle_info({:durable_unit_input, ...})`, about lines
   2112-2131) leaves its slot `:running` until its slot deadline, at a
   replacement Unit as without one; the README states this limit.
3. An outcome kept in `pending_local` when a further replacement happens is
   kept, and is committed by its actual outcome once that recovery finishes,
   not lost and not settled `local_restart`.
4. The rest is unchanged: only a `cancel` control cancels tasks (the
   README's "First stop wins" text); a slot that recovery closes otherwise (a
   change of Attempt, the end of the Run) keeps the existing rule (its task
   runs on to its own deadline and its late outcome is refused as for an
   engine whose Unit was not replaced); the engine's fence path that stops
   the Unit and AsyncWork still clears `work`.

The issue's tactical suggestion (cancel every held task in `checked_unit/1`,
then record `local_restart`) is not chosen: it frees the capacity, but still
kills work that was running correctly, records it failed although it may
already have had its effect (AsyncWork: "Loss neither proves that work never
ran nor undoes an Effect"), and so keeps the duplicate-effect path for a
pattern that retries.

### Contract and records

5. `README.md`: every statement that a replacement Unit records
   `local_restart` for running local work is changed to the rule of items
   1-3 (among them the paragraph on losses an outcome the engine gives
   itself, the "Observed" sentence after it, the recovery-order text, the
   unfinished-replacement-recovery text and the descriptions of the tests
   changed below); the lost-offer limit of item 2 in Limits; a `## Changes`
   entry.
6. `piece.json`: `contract`, `limits` and `grounding` for the same rule and
   the new tests.
7. `## Changes` entry, **breaking** (an output changes): a replacement Unit
   no longer settles running local work that the engine holds as
   `failed`/`local_restart`; that work keeps running and its own outcome
   (`completed`, or the AsyncWork loss) settles the slot. A start of a new
   engine process still records `local_restart` for every running local
   work. How to move: nothing for a consumer that treats `local_restart` as
   a loss; a consumer that relied on a Unit replacement to end long local
   work sends a `cancel` control or bounds the work by its slot deadline. No
   stored format changes.

### Tests

8. New tests (PostgreSQL, the existing fixture; AsyncWork started with
   `max_concurrency: 1` through a fixture option in
   `test/support/run_engine_test_helper.exs`), for protocol v2 and, where the
   fixture supports v1 local work, v1:
   - a blocked `local_work` task; `DynamicUnits.stop/2` of the Unit; the next
     input recovers the replacement. No `local_restart` record is written,
     the slot is `:running`, the task is alive and AsyncWork still tracks it.
     Released, the task's outcome settles the slot `completed` and the
     pattern receives that outcome once. A second `local_work` action then
     dispatches (no `local_unavailable`).
   - the same, with the task raising after the replacement: the slot settles
     by AsyncWork's `{:lost, :unavailable}` (the dispatch's `wrap`: `failed`
     with reason `local_lost`, correlation `loss: :unavailable`), not by
     `local_restart`, and no second outcome follows.
   - an outcome kept in `pending_local` while a replacement recovery is
     unfinished (the existing read-fault Store), then a second Unit stop
     before that recovery finishes: the outcome is committed by its actual
     outcome once recovery finishes.
   - a held task whose outcome was settled (completed), then a replacement
     Unit: its key is no longer in `s.work` (read with `:sys.get_state/1`,
     test-only access).
9. Existing tests that assert a `local_restart` at a replacement Unit for a
   task that the same engine process started change to the new rule; each
   keeps its other assertions (recovery order, no halt, uncommitted input,
   no repeated recovery record), using another recovery record as the order
   marker where the `local_restart` record served as one. The rule decides
   which tests change: a test changes when the same engine process started a
   `local_work` task, its Unit was then replaced while that slot was
   `:running`, and the test asserts `local_restart` (or `failed`) for that
   slot. The pull request lists every test it changed and why. Found on
   `main` (not a closed list; the implementer checks every test that calls
   `DynamicUnits.stop/2` while a local task runs):
   - `run_engine_test.exs`, "targeted cancel closes before controller
     cancellation; Unit replacement records loss before queued result" (the
     `:replace` branch: the slot stays `:running` after the wake and settles
     by the task's own outcome once `:finish` is sent; the `:cancel` branch is
     unchanged);
   - `run_engine_v2_source_test.exs`, "fresh outside events recover a
     replacement Unit before admission" (its expected map has
     `local_restart_record?: true` with `local_task_alive?: true`: the orphan
     of #1128);
   - `run_engine_read_failure_test.exs`: `local_work_delivery_without_halt`,
     "outbox item hitting a replacement recovery failure keeps the live
     replacement PID and unfinished recovery", and the `accept_local_work`
     and `v1_local_work` callers of `unfinished_replacement_recovery`.
   Tests where the engine process itself restarts keep `local_restart`
   unchanged (for example `run_engine_stop_attempt_test.exs`, "a paused v2
   Run lost at a restart, then at a replacement Unit of the same Attempt",
   and the `restart_after` scenarios of `runtime/recipe-test`, which stop the
   engine before the Unit).

Files changed in `assembly/run-engine`: `lib/elzoo/run_engine.ex`, tests
under `test/elzoo/` and `test/support/run_engine_test_helper.exs`,
`README.md`, `piece.json`.

Paths: `pieces/assembly/run-engine/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). Shared paths: none
beyond those. New external dependencies: none.

## Acceptance

- The three new test groups of item 8 pass on disposable PostgreSQL 19, with
  AsyncWork at `max_concurrency: 1`.
- The changed tests of item 9 pass and assert the new rule; no assertion of
  theirs other than the `local_restart` one is removed.
- Every run-engine test that does not meet the condition of item 9 passes
  unchanged, and the tests of the ready Pieces that depend on
  `assembly/run-engine` (`assembly/run-host`, `delivery/room`,
  `runtime/recipe-test`, and their dependents such as `workflow/eval`) pass
  in the small gate.
- `rg 'work: %\{\}' pieces/assembly/run-engine/lib` finds the engine's
  initial state and its fence path only, not `checked_unit/1`.
- Negative controls, recorded and reverted: (a) reset `work` in
  `checked_unit/1` again: the first new test fails (a `local_restart` record,
  then a `local_unavailable` at the second dispatch); (b) reset
  `pending_local` there again: the third new test fails; (c) stop dropping
  the key at settlement: the fourth new test fails.
- `README.md`, `piece.json` and the index rows are updated and consistent;
  no README sentence still says that a replacement Unit records
  `local_restart` for work the engine holds.
- Run `mix test pieces/assembly/run-engine/test`,
  `mix check --piece "$(git merge-base origin/main HEAD)"` and
  `git diff --check`; report the commands and exit codes. Durable state,
  concurrency and external-effect boundaries: local small gate, full
  independent review, green exact-head hosted `check-piece` and the
  automated review pass (or its authorized replacement) before the merge
  queue.
