# ELZ-616 — state/artifact: check per-artifact checkpoint publication and retention

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR flow. Publication owns this task file, its job row and generated plan views. Use the listed `pieces/state/artifact/test/elzoo/artifact_test.exs`, `pieces/state/artifact/test/elzoo/artifact_postgres_test.exs` and `pieces/state/artifact/test/support/artifact_test_helper.exs`. Check the per-artifact stream's automatic checkpoint, full compaction anchor, retention and subsequent load. Tenant index membership and cross-stream repair have separate state and are outside this task.

## Scenarios

Maintain a reference version history independent of the production fold. Check the logical version records, latest committed version and recorded object status through public reads, including after reopening, alongside the actual stream revision, retained prefix and physical checkpoint roots. Cover a stream with no checkpoint, an incremental checkpoint at the configured threshold, a full verified anchor, a retained prefix, and a later tail.

Exercise an incomplete checkpoint write, an indeterminate acknowledgement after a durable write, repeated compaction, a caller crash before retention, and a concurrent append or retention at the sampled revision. Observe the physical boundary before releasing the caller. Appends after a sample must survive compaction. A failed writer must preserve already committed application results. A damaged or absent checkpoint may fall back to eligible retained evidence only; if reconstruction is impossible, readers return the documented typed failure. Exercise both fast selective reads and the full version view, including an earlier root when a newer one is unreadable.

## Negative controls

Publish an incremental checkpoint one record late at a reachable automatic threshold, let an automatic checkpoint failure change a successful application append into a failed call, use an unverified or incomplete anchor as authority for retention, retain through a later concurrent append instead of the sampled target, and return a usable version view from a pruned stream that has no usable root. Use equivalent reachable structural changes if multiple sites implement a condition. Each replay must retain the premise that the mutation is meant to exercise.

## Acceptance

Publish bounded domains, directed schedules and hardening budgets before running them. Show actual Memory and PostgreSQL evidence for the persistence boundaries, distinguish fixture-level damage injection, detect five isolated mutations with reproducible deletion-minimal failures, run two complete fixed-budget hardening rounds and record hosted runtime. Preserve existing tests and report real production defects separately.
