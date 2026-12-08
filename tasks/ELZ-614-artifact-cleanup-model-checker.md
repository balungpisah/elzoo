# ELZ-614 — state/artifact: check durable deletion and absence confirmation

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR flow. Publication owns this task file, its job row and generated plan views. Use the listed `pieces/state/artifact/test/elzoo/artifact_test.exs`, `pieces/state/artifact/test/elzoo/artifact_postgres_test.exs` and the listed `pieces/state/artifact/test/support/artifact_test_helper.exs`. Model one artifact's durable cleanup state per version across `abort`, `delete_all` and `reap`. The version history, cleanup eligibility, object observations, CAS conflicts, confirmation acknowledgements and repeat-call results form the scope. Paged sweeping of unrecorded keys and checkpoint/index recovery have their own lifecycles.

## Scenarios

Track staged, previously committed, deleted-pending and absence-confirmed versions in a reference model. Exercise distinct payloads and owners, including a denied committed version and an earlier supported staging record. Observe the recorded transitions, physical key set and returned per-version outcomes after every step. Exercise duplicate erasure, exact expiry and a regressed clock. Before the late-upload window closes, a delayed upload can restore a pending key. After that window, time alone cannot confirm absence. A refused or unknown delete must stay retryable.

Hold a real public caller at a Store or object boundary. Distinguish a stop after logical deletion, after physical deletion and after durable confirmation whose reply was lost. Reopen against the same Store to check which work repeats. Exercise a moved stream revision, including a caller that exhausts the public retry allowance. Observe multi-version results across a batch boundary and both contender orders. Run the model on Memory and run representative schedules on PostgreSQL, using the real disposable object service and explicit fixture failures for outcomes the service cannot reliably produce on demand.

## Negative controls

Confirm a successful deletion before the late-upload window closes, treat a refused object delete as confirmed, skip a deleted key with no durable confirmation, count a lost confirmation acknowledgement as an acknowledged success, and allow completion despite a surviving denied version. If different code sites implement the same faulty behavior, record the exact reachable mutation. Capture a deterministic deletion-minimal replay of the same failed invariant in each case.

## Acceptance

Publish the bounded alphabet, enumerated depths, directed schedules, fixed soak budgets, actual timings and coverage limits. Demonstrate five isolated production mutations and two consecutive full hardening rounds. Preserve the existing suite, check both public results and independent physical evidence, and open a separate task for any real defect and its regression.
