# ELZ-588 — assembly/run-engine: settle Unit shutdown before the fixtures stop it

- Dependencies: ELZ-586

## Outcome and scope

Repair the copied RunEngine test fixtures that expect one successful Unit stop immediately
after engine termination (normal stop, failed recovery or death), including the shared
fixture helpers. Test-only repair of the ready Piece, with no Contract, runtime, manifest,
README, index, pin or dependency change. All production busy, unknown-delivery and recovery
semantics stay unchanged. ELZ-586 also edits the main RunEngine test file; take its merged
version first. RunHost's test suite is included in the audit and copied-consumer evidence,
not a licence to change RunHost's runtime or unrelated tests.
Only the manifest-listed RunEngine tests in the inventory and
`test/support/run_engine_test_helper.exs` (including one existing listed test
for helper checks) are delivered paths. A temporary control in
`pieces/runtime/dynamic-units/lib/elzoo/dynamic_units.ex` is permitted solely
for Acceptances 2 and 3; restore it byte for byte before the gate and never commit it.

Reported from a copied consumer at Elzoo 657737c4: about one run in seven fails in
"answer death resamples; gate and refusal input/result reply-loss boundaries drain without
new business input" (test declaration at line 1317, actual stop at 1397) with
`DynamicUnits.stop/2` returning `{:error, :busy}` on disposable PostgreSQL 19, without
connection errors. This observation is from the reporter, not a local reproduction.
ELZ-402, ELZ-413 and ELZ-502 fixed other test paths, not this site; ELZ-585 concerns
DY3 live capacity in dynamic-units, not these fixtures.

## Cause and decision

Facts checked at main 5d6abc50 (confirm locations against the dependency's merge).

- The reported test injects a committed append reply loss at each of targets 5–8
  via the real SQL dispatch seam; it expects `{:error, :storage_unknown}`, sees the
  gate sample, stops the engine, and immediately expects the directory stop to be
  `:ok`. It then opens the same journal with a gate that fails if recalled. The
  four targets and the original assertions are essential.
- DurableUnit's `append/5` and `writer_call/1` map the uncertain outcome to
  indeterminate; `handle_call({:step, ...}, ...)` replies and stops with
  `{:shutdown, reason}`. Its transient child does not restart for that terminal
  reason. For other nonterminal exits the directory can be reconciling a
  replacement. GenServer.stop of the separate engine (or its DOWN) is not a
  synchronization of the Unit, registry or directory's supervisor observation.
- DynamicUnits `locate/2`/ `decide/4` distinguish confirmed live, confirmed
  absent, starting/settling and uncertainty, including a stale supervisor child
  or an unlearned replacement. `find/2` is observational (no wake or idle
  refresh); a PID is not a lease. `sleep/3` can return busy on an uncertain
  identity, including a stop racing replacement of the PID. The README declares
  this. The precise intermediate state for the reported failure was not recorded;
  do not claim that a supervisor restart necessarily occurred for the reply-loss
  case.
- A fixture expecting an immediate :ok without a settlement barrier is defective,
  even when the product answers the documented :busy correctly. Treat persistent
  busy past a finite settlement bound, a wrong identity, or failure of the single
  stop after a stable fixture's settlement as a new observation, not something
  to retry away. Record the last find answer, directory entry and supervisor
  observation (bounded independently; if blocked, report unavailable, no private values), and report if actual runtime behaviour
  contradicts the published Contract.

## Inventory

Paths below are relative to `pieces/assembly/run-engine/test/`; each listed number is
the call site on 5d6abc50, not the test declaration. Re-audit every stop on the final
base, including aliases, fixture helper invocations and indirect or multiline calls.
Repair these unsynchronized post-engine-termination boundaries:

| File | Sites and boundary |
| --- | --- |
| elzoo/run_engine_test.exs | 1224 (checkpoint then engine stop), 1397 (four first-verdict reply-loss windows), 1633 (unknown pre-input append), 2245 (ASK binding recovery), 3705 and 3731 (request-map overflow and checkpoint refusal), 6144 (restart helper), 7067 (bounded_restart helper), 7313 (halt_engine killed/DOWN), 9748 (refusal replay), 10597 (children-growth replay), 11342 (64-byte headroom), 12252 (canonical reply loss), 12891 (stop_engine helper) |
| elzoo/run_engine_cold_reads_test.exs | 538, 622 (owner snapshot rechecks), 998 (stop_all_processes helper currently discards the stop reply; require successful removal before cold reads) |
| elzoo/run_engine_cold_recovery_test.exs | 101 (recover helper, frozen journal) |
| elzoo/run_engine_deadlines_test.exs | 241 (restart helper) |
| elzoo/run_engine_expiry_report_test.exs | 56 (failed incompatible recovery after engine stop), 587 (committed report reference), 788 (restart helper) |
| elzoo/run_engine_failed_finish_test.exs | 930 (restart helper) |
| elzoo/run_engine_messages_test.exs | 55 (failed incompatible recovery after engine stop), 746 (restart helper) |
| elzoo/run_engine_prefix_reader_test.exs | 84 (attested suffix startup replay) |
| elzoo/run_engine_stop_attempt_test.exs | 514 (crashed helper returned), 1374, 1404, 1489, 1533, 1586, 1754, 1772, 3150, 3160, 3560 (post-stop or monitored engine death), 4204 (earlier via crashed), 4273 and 4298 (append_legacy and append_input used after crash), 4790 (journal_state, repeatedly called after engine stop/crash, e.g. 1757/1761 and 3269/3270; also called with an already stable Unit) |
| elzoo/run_engine_v2_source_test.exs | 1304 (deferred activation), 1446 (unfenced activation recovery), 1817 (packed approved ready fixture) |
| support/run_engine_cold_reader_test_helper.exs | 74 (fresh OS-process cold recovery, loaded as copied support file) |

The three repaired sites in run_engine_test.exs at 1711 (ELZ-402), 2642
(ELZ-502), and 4907 (ELZ-413) already wait for directory settlement. Preserve
that behaviour; do not weaken any of their stronger absent-before-stop
assertions. The second stops at 9755 and 10611 follow a successful synchronous
Unit start and snapshot with no engine; they are not immediate engine termination
sites. The live-Engine replacement tests (run_engine_test.exs 2040;
run_engine_read_failure_test.exs 351, 623, 686, 757, 879, 892, 1028, 1204,
1328, 1482; run_engine_replacement_local_work_test.exs 75, 114, 141, 171;
run_engine_stop_attempt_test.exs 556, 785, 2321; run_engine_v2_source_test.exs
2785; run_engine_prefix_reader_test.exs 773) deliberately stop the live Unit
to exercise recovery with its engine still alive, or already observe a live PID.
Keep these unchanged unless the final audit establishes a distinct unsynchronized
termination path. Do not make a blanket replacement of every DynamicUnits.stop.

There are no direct DynamicUnits.stop calls or equivalent direct Unit stop
helpers in `pieces/assembly/run-host/test/` at the audited head. RunHost
normally reaps through its own public API; do not add an external busy retry
that hides the Host's answer. Its ELZ-578 engine shutdown paths
(run_host_test.exs 818 and 853) assert worker/host exit order and eventual
cleanup, not a single raw Unit stop. Confirm this on the final base and record
the inventory in the PR.

## Repair

Use one narrow test-only fixture helper in the already manifest-listed
`support/run_engine_test_helper.exs` (the tests and the cold reader already
load it), or the equivalent existing local helper when necessary. For a fixture
with no live engine and no further producer of its Unit, observe
`DynamicUnits.find(directory, identity)` under one finite total bound.

- **Known terminal Unit shutdown:** require confirmed directory absence
  (`:not_found`, or terminal Unit DOWN followed by directory absence);
  even a live PID observed after the indeterminate reply is not stable, since
  the process may still be terminating. The reported append reply-loss targets
  at 1397, unknown append at 1633, ASK reply-loss at 2245 and unfenced activation
  append at run_engine_v2_source_test.exs:1446 have this property; inspect
  their actual fault results and classify any other terminal paths the same
  way. A live PID and busy are observations to wait through, not success.
  Preserve the three existing stronger absence barriers.
- **Stable survivor/replacement legitimate:** for ordinary normal stop, engine-only
  crash or other fixtures whose Unit can legitimately remain live, accept
  `{:ok, pid}` or `:not_found` once confirmed by the directory. Only known
  `{:error, :busy}` is otherwise retryable. In both classes fail unexpected
  replies, and never promote a terminal path to the stable class to get green.
 Use a finite total bound including
the time spent in a call (the existing bounded task/yield idiom with cleanup,
not an unbounded Stream.interval or a new per-attempt 60-second timeout).
Use the directory and identity belonging to that actual fixture, not another
directory or the default identity. Then assert that a single
`DynamicUnits.stop(directory, identity)` returns `:ok`. Do not wrap the
effectful stop in retry-until-ok, accept busy as success, add arbitrary sleeps,
start a replacement yourself, or change the original recovery assertions.
Use a bounded observation of absence after stop where cold-read evidence
requires it. Keep killed-engine/DOWN, reply-loss targets, owner rollovers,
record/row equality and no-recall/no-second-business-input checks intact.

## Acceptance

1. Reproduce the reported case on disposable PostgreSQL with one launch
   `mix test pieces/assembly/run-engine/test/elzoo/run_engine_test.exs:<line> --repeat-until-failure 100`
   on the old fixture, or explicitly record that it did not reproduce and the
   number of passes. Record busy observations and actual runtime context when
   possible; never assume a narrow intermediate state or a product failure
   from the reported rate. Repeat the repaired case at least 100 times in one
   launch on the real Store, covering all four append boundaries.
2. Drive the busy observation deterministically with the existing directory
   boundary in a temporary control, following ELZ-502: at the intended stop
   only, for the actual fixture identity and directory, make the first two
   find-or-stop operations answer busy using one shared counter; then delegate
   to the real implementation. Arm after engine termination and before the
   settlement observation, so earlier lookups do not consume it. Show repaired
   fixture reaches real successful stop and all original assertions pass;
   temporarily remove the settlement barrier so the old single stop fails at
   `{:error, :busy}`. Exercise at least the reported four boundaries, a shared
   restart helper, a killed-engine case, and the cold-read helper. Verify the
   control is reached at each selected site and counts are scoped/reset per
   identity. Restore every temporary edit. The injected reply proves fixture
   behaviour at the declared boundary, not that the original failure used a
   particular internal directory state. If a deterministic real busy state can
   be held without blocking the directory/Unit calls, prefer it and record the
   actual transition; do not use timing as the control.
3. A driven terminal-path scenario includes an actual live Unit whose terminal
   shutdown is held (or a deliberately scripted live-then-busy-then-absent
   observation at the temporary boundary, backed by the real terminal
   reply-loss fixture). Observe the still-live PID before release/delegation;
   no stop is made before confirmed absence. With terminal policy mutated to
   accept that first live PID, the test fails at the premature stop; the
   correct stable-live fixture still succeeds without waiting for absence.
   The one shared counter control for busy is not sufficient for this test.
   Also check persistent busy fails under the total bound, a held observation
   cannot outlive the bound, an unexpected error fails immediately, and
   neither class makes a stop before its required stable observation.
   Negative controls bypassing the bound and treating busy as stable fail
   their corresponding checks; all held processes/calls have independent
   finite outer safety release/cleanup, including on failure. Bound any
   failure diagnostics independently (never block on a suspended supervisor
   or directory). Revert controls. No swallowing `:unavailable`, unknown
   exits or stop errors.
4. Run the full RunEngine and RunHost Piece suites on the disposable Store,
   the fresh OS-process cold-reader scenario and the selected Piece/copy
   consumer checks. The changed RunEngine's own copied consumer runs in
   check-piece; record its actual execution. RunHost is a dependent ready
   Piece outside the per-ID consumer inventory, so its ordinary suite is
   selected, not its own copied consumer. Run the latter explicitly with
   `mix test test/export_test.exs --trace --include new_piece_consumer:assembly/run-host --only new_piece_consumer:assembly/run-host`
   (or exact-head full copied aggregate evidence that actually executes its
   tests), using the disposable Store. Record actual executions of both
   copied consumers, counts, commands, exit codes, deterministic controls
   and any remaining busy failure. No selector change. `git diff --check` and exact-head hosted `check-piece` green
   (AGENTS.md section 5 local gate substitution allowed). Light independent
   test-only review and exact-head automated pass or authorized replacement
   before the queue. No production changes or claims of a universal latency
   guarantee.
