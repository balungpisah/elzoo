# ELZ-615 — state/artifact: check paged stray-object sweeping and resumption

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR flow. Publication owns this task file, its job row and generated plan views. Use the listed `pieces/state/artifact/test/elzoo/artifact_test.exs`, `pieces/state/artifact/test/elzoo/artifact_postgres_test.exs` and the listed `pieces/state/artifact/test/support/artifact_test_helper.exs`. Check the caller-driven lifecycle of a one-page sweep, a resumed walk and a new walk after an unfinished deletion. Use only disposable fixtures. Version allocation, bulk deletion and the internal checkpoint/index protocol have separate checkers.

## Scenarios

Track the metadata high-water version, exact recorded object keys, durable confirmations, currently present bytes and the last page a caller consumed. Generate recorded current and earlier-layout objects, unrecorded objects, claimable earlier-layout uploads and a reappeared confirmed key. Compare the page's kept count, ordinary deletion outcomes, stray outcomes and continuation with an independent object-list observation and the reference model. Verify surviving physical keys and bytes and show that sweeping does not change the artifact journal. Walk through the last page, repeat from the beginning and recover after an unknown or refused delete.

Exercise one-page and multi-page listings with both providers. Stage or confirm a selected version on either side of the list-to-metadata reload boundary, check the observed ordering and run the resulting walk to exhaustion. Interrupt a caller between per-key deletes, then reopen and restart from the beginning. Check that a failed metadata load or unavailable list has no deletion effects. Distinguish the actual disposable providers from scripted outcomes.

## Negative controls

Discard a truncated page's continuation, remove an earlier-layout object while it is still claimable, keep an earlier-layout orphan after a different key has claimed its version, report a reappeared confirmed key as an ordinary orphan, and classify listed objects using metadata from before the listing when a version was recorded in between. Each targeted change must fail a runnable deletion-minimal history that preserves the named premise.

## Acceptance

Publish the finite domains and the precise interleavings, five isolated and independently replayable production mutations, normal hosted times, and two complete hardening rounds at fixed budgets. Include actual provider evidence for pagination under deletion and explicit limits on enumeration and token semantics. Preserve existing tests. Publish any confirmed production defect as a separate task and PR.
