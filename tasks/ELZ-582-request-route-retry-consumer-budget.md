# ELZ-582 — harness: diagnose and repair the copied request-route-retry consumer's local timeout

- Dependencies: none

Closes #1461.

## Contract and scope

Keep the independent consumer of `assembly/request-route-retry` (the same dependency closure, all copied Piece
tests, the selected Cure laws/audit and three compiler negative controls, and the compiler-free runtime VM).
The consumer must finish within an evidence-sized finite test budget on the supported local gate configuration,
or fail with a bounded, phase-specific diagnostic; no retry-to-green, lost test or skipped compiler check.
No runtime Contract changes, toolchain/pin changes, or blanket increase to the other consumer limits.

Facts checked on main at 1fe422af:
- Twice the same outer test was killed at 240 s during local affected gates (#1461, heads da9cf25b and 4a121a23).
  A retry on the former head completed in 53.0 s and its hosted consumer completed in 52.5 s. These are
  censored failures, not measurements of 240 s completion or evidence of a product deadlock.
  The preserved local gate logs give more evidence: the failed plan_write times are 1.6 s and 44.0 s,
  respectively, and both timeout stacks are inside owned_cmd/3 waiting for the copied Mix-test VM
  (run_consumer_suite!/6), not planning or the compiler-free runtime VM. The successful retry splits into
  plan_write 0.6 s, consumer_mix_test 51.8 s, runtime_vm 0.6 s, total 53.0 s. Both failed runs interleave
  the CPU-heavy workflow/skill scan_agrees_with_the_reader differential test (length-five chunks of 10,000
  comparisons taking roughly 34–49 s each). It is an async module, as is the consumer group. In particular
  the 44 s planning time versus 0.6 s on retry demonstrates severe local contention even before the child
  VM starts. The logs do not expose the child's compile-versus-test phase; they cannot establish an inner
  deadlock. The existing harness supplies all the ingredients for the outer false timeout under contention.
- `test/support/cure_consumer_case_test_helper.exs` defines the 240 s group limit based on old two-core concurrent
  measurements (35.8 s sequential, 99.1 s completed repeat, two killed at 120 s). `ConsumerGroupATest`
  applies it uniformly. `test/test_helper.exs` allows concurrent groups according to scheduler count;
  local full/affected gates also run other root tests. `run_consumer_suite!` launches one fresh VM which runs
  Mix test (compile plus test) and buffers all port output until exit; `timed/2` emits its duration in an
  after clause that does not run when ExUnit kills the owner. Thus an outer timeout loses the current phase
  and its accumulated logs. There is also a compiler-free runtime VM in the same outer budget.
- The copied closure contains many Cure sources; the Piece test
  `selected supplied-decision laws compile/audit; three executable negative controls` itself calls
  `Cure.Compiler.check_source` and three `compile_and_load` calls. ELZ-037 observed this test timing out in
  Cure source-root traversal in a historical aggregate consumer. That does not establish the phase of either
  #1461 failure. The inner tests have a finite per-test budget independent of the outer whole-consumer timer.
- ELZ-557 already pins a measured per-ID exception for a different consumer; the inventory guard in
  `test/export_test.exs` asserts exact per-ID timeouts. Use the same per-ID discipline, not a new framework.

## Change

1. Instrument the existing owned consumer VM, not the Piece runtime. Emit monotonic start/end records for
   export/setup, copied compilation, copied test execution (with identifiable slow test/module), and
   compiler-free runtime. The compile and test phases must be distinguishable even when one is killed; obtain
   the boundary from the actual Mix compile/test execution, not by estimating from a total. Retain a bounded
   safe progress record accessible after owner termination, established before planning/setup begins (not
   only when the child port exists), so a timeout reports the last phase and elapsed time for every phase,
   including planning/setup, even if the ExUnit owner's after clause never runs. Do not dump environment,
   credentials, temp directories or arbitrary consumer output on timeout. Keep the existing output/status/finished-marker checks, dependency
   injection, source isolation, warnings-as-errors, and PID-tree cleanup on every exit.
2. In one scratch run series on the pinned toolchain, measure the unchanged request-route-retry copied consumer
   alone and with the normal simultaneous consumer groups, at least three completed repetitions of each
   (one ExUnit launch with repeat-until-failure per series), recording scheduler/concurrency setting,
   phase timings, inner slow modules/tests and host load at start/end. Use comparable recent successful hosted
   timing records as a separate environment. If the 240 s ceiling censors a measurement, use a temporary
   bounded diagnostic limit to get the phase/actual elapsed time, revert it afterwards. If no completed run
   or the evidence identifies a blocked assertion instead of slow computation, do not claim insufficient
   budget as the cause: investigate and fix that boundary within this task; if it requires an unlisted shared
   path, stop and report under AGENTS.md rather than weakening an assertion. Record actual evidence for
   the repair, including a failed run if observed.
3. Remove the demonstrated in-gate contention: move only this ID from the async group-a declarations into
   the existing async:false `Elzoo.ExportTest` lane. Explicitly represent this one database-free serial ID in
   the existing inventory, separate from PostgreSQL IDs; do not misclassify it as requiring a database.
   Keep it in the database-free hosted part and full, affected and selected gates, exactly once.
   In the full/affected local gate the async skill differential and other async suites now finish before
   the consumer starts. No new job or VM. Measure completed post-layout serial totals both in isolation
   and under the normal full/affected configuration, at least three completed repetitions of each as in
   step 2. Keep the current 240 s per-ID budget if those measurements, the justified margin (at least
   twice the slowest completed post-layout total) and unchanged inner-test budgets fit it; do not drop to
   the 120 s sequential default or prescribe any increase before measurement. Only when the measurements
   establish that 240 s is inadequate, select a higher finite per-ID value covering the measured margin
   and inner budgets, rounded up to whole minutes and within the hosted job budget. Record the observed
   totals, margin, inner-budget rationale and resulting exact value; pin that value. The two historical
   censored observations were under a different layout, not measurements of serial time. If the diagnostic series identifies an inner-test bottleneck unrelated
   to contention, repair its measured source of unnecessary work or give only that named test an
   evidence-sized limit and ensure the outer budget covers it before closing the issue. Do not weaken
   the three compiler negative controls, positive law/audit or runtime checks.
4. Update the per-ID inventory/selection pin to check the repaired placement and exact limits; every other
   consumer retains its identity/coverage and limit. Publish the phase timing and measured repair in the CI
   guide. The same fix applies to full, affected and selected gates, not just a special manual invocation.

Paths: `test/support/cure_consumer_case_test_helper.exs`, `test/cure_consumer_case_helper_test.exs`,
`test/consumer_group_a_test.exs`, `test/export_test.exs`, `lib/elzoo/check_selection.ex`,
`test/check_selection_test.exs`, `pieces/assembly/request-route-retry/test/elzoo/request_route_retry_test.exs`,
`docs/development/10-symbolic-ci.md`. No dependency changes. Use only the paths needed by the measured result.

## Acceptance

1. Controlled harness tests with held planning/setup before any port exists, held copied compilation,
   and separately held copied tests: allow the owner to time out and assert the surviving diagnostic
   names the actual held phase with positive elapsed duration and bounded content. For port phases verify
   real descendants were stopped; for planning/setup verify no orphan child or progress holder. Compile
   failure, assertion failure, false early success and missing finished token remain refused. A normal run
   records all phases and executes the same copied assertions. Keep ELZ-289/291 cleanup regression tests.
2. The diagnosis and repair are both in this PR. Record actual timings and the phase/bottleneck, the
   before/after repeated consumer runs, and demonstrate the selected repair under the normal full/affected
   configuration that exposed the failure (include the skill differential module in a focused before/after
   run and show serial placement prevents overlap after the change). No retry after failure is counted as
   success. A timeout during repeat is evidence to investigate, not a successful repeat. Record the completed
   post-layout serial and normal-gate measurements and justified margin against the unchanged inner budgets;
   assert the resulting exact finite per-ID value in the inventory test (240 s if sufficient, increase only
   if measurements justify it). Full and selected filters still choose the ID
   exactly once and include the same closure/test set. The exact-head hosted run must print the completed
   consumer's phase/total lines and keep the expected checks.
3. Negative controls: remove the retained-progress mechanism and fail the timeout-phase assertions,
   including the planning/setup assertion. Temporarily restore the former async placement and, only if the
   measured budget changed, restore the old per-ID value or demonstrated bottleneck; show the corresponding
   deterministic pin/control fails. Retain the existing compiler-controlled negative cases. The inventory
   mutation checks selection and the chosen limit, not by itself a timeout repair; retain the measured
   before/after overlap evidence in Acceptance 2. Do not rely on random host load as the only negative control.
4. Run the focused helper, selection and consumer tests; `mix test test/consumer_group_a_test.exs test/export_test.exs
   --only consumer_id:assembly/request-route-retry` (both files included to catch accidental duplicate
   selection; include all four inventory modules for the inventory pin),
   local shared-path gate per AGENTS.md section 5, roadmap/claims/diff checks, full hosted check and independent
   review. Record commands, exit codes and host service limitations if any.

## Limits

No root-cause claim about historical timeouts beyond their observed outer timeout until a measured phase or
deterministic control supplies it. A wall-clock test budget does not guarantee progress under arbitrary load;
it is not a Piece delivery or latency guarantee. No cold dependency-fetch or release-assembly evidence.
