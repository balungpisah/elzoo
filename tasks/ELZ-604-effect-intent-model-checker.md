# ELZ-604 — delivery/effect-intent: check reservation, send and recovery histories against an independent model

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Test the public EffectIntent owner and the physical sends observed by its test Adapter. Use the existing listed files `pieces/delivery/effect-intent/test/elzoo/effect_intent_test.exs` and `pieces/delivery/effect-intent/test/support/effect_intent_test_helper.exs`. Keep the Piece Contract and dependencies. Use the coordinator test-only one-PR flow. Publication owns this task file, its job row and generated plan views.

## Scenarios

Represent admission, reservation and its checkpoint, active/read-only ownership, attempt identities, decisive grounds, expiry, contradiction and recovery in a small pure model independent of production decisions. Exercise real owners over disposable stores. Observe the Store at the send boundary. Make an uncertain checkpoint commit visible after the original call returns. Include competing activation/dispatch, old and duplicate observations, owner death and replacement. Drive allowed callback orders using barriers or explicit releases. A recovered reservation alone gives no authority to send.

Enumerate every path of a stated small alphabet and depth, and run longer generated histories using explicit seeds. Compare after each step. On failure, print the seed, replay command, and a minimized sequence that still fails the same invariant. Document the extent of enumeration and shrinking. Keep normal tests bounded and provide a longer opt-in soak.

## Negative controls

On separate disposable copies, make each change below in isolation. Restore the original bytes between runs. Require the checker itself to fail on the relevant invariant and retain the seed and shrunk history.

1. Drop an otherwise permitted reservation transition.
2. Permit a physical send across a failed checkpoint barrier.
3. On owner replacement, launch work for an already reserved attempt.
4. Allow a fresh dispatch at its exclusive admission deadline.
5. Lose attempt identity when a delayed result competes with settlement for another attempt.

## Acceptance

1. Exercise the first map row's invariants. Compare attempts, grounds, activation, quarantine, send counts and checkpoint evidence against independent expectations. Keep replay-window and attempt-count boundaries explicit. Use finite fixtures for provider evidence.
2. Report normal and soak budgets, explored histories, transition coverage, wall time and all mutation results. Measure the normal checker in the hosted check. Run two bounded hardening rounds after repairs, recording budgets before each.
3. Preserve existing tests. A genuine discrepancy gets its own issue, seed, regression and repair PR. Keep the checker independent of that repair. Require independent review, exact-head hosted check-piece and merge queue.
