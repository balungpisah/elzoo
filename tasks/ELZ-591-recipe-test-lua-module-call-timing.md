# ELZ-591 — runtime/recipe-test: keep the Lua module-call scenario reliable without hiding wall-time failures

- Dependencies: ELZ-407, ELZ-426, ELZ-522

Tracks #547. A completed repair closes #547; the PR must say
`Closes #547` only after the measured repair and acceptance below have
been demonstrated. Measurement alone is not a completed repair.

## Contract and scope

Test-only repair of the ready Piece, with no runtime, Contract, frozen
record bytes, manifest, README, index, dependency or pin change. Owned
path: `pieces/runtime/recipe-test/test/elzoo/recipe_test_lua_test.exs`.
The recipe harness runs the real sandbox: its wall_ms is real wall time,
not the virtual engine clock.

At main e1dd919b, lua_entry/1 still supplies wall_ms 500 and the reported
agent/module-call test (line 441) still uses that default. ELZ-407
(2cc8c8cb, merge c1508493) added a second test with the same agent spec
but wall_ms 1,000, as expressly required for the frozen record. ELZ-426
updated the golden record for the Lua release but did not repair the
500-ms scenario. Hosted full run 47569960389 root shard 2/4 passed the
original test in 380.2 ms and frozen-record test in 409.3 ms; these are
whole-test durations, not the duration of either individual sandbox run.
The original report describes repeated loaded failures, a passing focused
repeat and passing isolated suite.

## Cause and repair

The first Lua evaluation must return a pending module call and the second
replays it with the recorded reply. If the first exchange's absolute
deadline wins, the scripted agent can still finish its second model turn
without ever asking calc_add. The failure is then the missing tool call,
not a literal assumption that the model never completes. The original
report attributes it to wall_time; reproduce with evidence before calling
that attribution established. No runtime timing or scheduling guarantee
is made by this functional test.

Measure the actual sandbox exchanges of the existing scenario under the
ordinary focused gate and representative bounded load, capturing outcome
and wall elapsed time of each (e.g. temporary scoped tracing of run/2
and its returns; deliver traces before reading, do not log complete
payloads). Distinguish first pending_call from replay, elapsed full test
from sandbox wall time, and any unrelated harness failure. Use the same
real sandbox binary and payload, not a mock or virtual clock substituted
for the deadline. Record measured baseline, including successes and any
overrun, no fabricated timing estimate.

The preferred narrow repair is to consolidate the duplicate successful
scenario with the existing ELZ-407 golden-record test *if measurements
support its existing 1,000-ms fixture budget*; keep the golden-record
assertion and all named semantic assertions from the original test in
the same real run. This is not a license to increase a product deadline
or every test fixture's default. If retaining the separate original
scenario, a local budget adjustment is admissible only with measured
per-exchange evidence that the shorter budget is incidental and the
new one has meaningful observed margin; stay within the existing
maximum. If evidence instead points elsewhere, repair just the observed
test-fixture cause. If neither a concrete measured fixture repair nor
measured consolidation at the existing record budget is supported, the task is blocked: report
the finding with the issue open, not a completed task/PR that closes it.
Do not simply double all limits, retry on wall_time, accept an absent
calc_add call, or hide the failure. Inventory the default's real execution
callers separately (lua_graph_spec/1, lua_runs_spec/1 and the restart and
parallel scenarios), from admission-refusal callers that never execute
Lua. Preserve deliberate limit and frozen-record fixtures. For any other
functional success test in this lane where the identical incidental timing
problem is demonstrated, correct it only with that test's own measured
evidence or report it as a distinct finding. No wholesale default change.

## Acceptance

1. Preserve two scripted model calls and exactly one calc_add, exact
   call arguments, the canonical total 3, replay history and completed
   module outcome, child action IDs, nested input, final completion,
   unused script and non-restart assertions. Preserve the byte-identical
   golden record at its existing limit. Do not permit a successful model
   finish to stand in for the module-call evidence.
2. Report per-exchange before/after measurements and outcome counts from
   focused repeats and representative load; use a single ExUnit
   `--repeat-until-failure` launch per condition and the approved CPU
   budget. Acceptance requires documented measured before/after data
   supporting the actual fixture repair or consolidation at the existing
   1,000-ms record budget, with meaningful measured per-exchange margin
   for any chosen fixture limit and all semantic checks intact. A green
   repeat alone is not margin evidence. If evidence does not support a
   repair, including if the maximum still overruns, keep #547 open and
   report the blocker; do not publish a repair PR that closes it or mark
   the task complete.
3. Negative controls, never committed: in a temporary fixture force a
   wall-time outcome at the first sandbox call (e.g. a fake that remains
   held until the actual deadline), and verify the nominal successful
   scenario fails at the missing module call or golden record; independently
   change the scripted calc_add reply and verify replay/result assertions
   fail. Restore all temporary edits. Keep all children cleaned up.
4. Run the focused Lua module-call and golden-record tests in one repeated
   launch, the full recipe-test Piece suite, section 5 small gate and
   `git diff --check`, exact-head hosted check-piece and independent
   review. Report actual measurements and any non-reproduction, not a
   universal wall-time claim.
