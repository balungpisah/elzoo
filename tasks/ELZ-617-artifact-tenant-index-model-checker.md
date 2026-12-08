# ELZ-617 — state/artifact: check cross-stream indexing and tenant list pages

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Publish this task separately before merging the test-only implementation in #1588. Publication owns this task file, its job row and generated plan views. Use the listed `pieces/state/artifact/test/elzoo/artifact_test.exs`, `pieces/state/artifact/test/elzoo/artifact_postgres_test.exs` and `pieces/state/artifact/test/support/artifact_test_helper.exs`. Model the best-effort tenant index append, independent per-artifact state, and caller-visible paged listing. Use root-free streams so index checkpoint publication, membership tree repair and path-copy compaction remain separate lifecycles.

## Scenarios

Use a small, reusable set of artifact IDs and two caller roles in one fresh tenant per trace. Model first-seen index order, repeated appends, committed heads, staged-only artifacts, deleted heads, recorded access terms and the caller's list offset. Check both physical streams for every relevant operation and independently predict visible entries and the next cursor, including an empty filtered page with more indexed IDs remaining.

Hold the real metadata and best-effort index boundaries. Exercise an index append rejected before writing and a lost acknowledgement after it landed. In each case check what stage actually returned, what a fresh list sees and which durable evidence another stage can add. Race two distinct public stage callers in both first-index orders and inspect their append conflict outcome. Terminate a caller between the durable artifact write and its index append. Reopen and distinguish the surviving artifact from the recorded listing. Check an unavailable indexed detail or index read fails the whole page and a later healthy call recovers.

## Negative controls

Fail the public staging operation on a best-effort index write failure, silently omit entries whose detail Store failed to answer, count returned visible entries instead of consumed index positions when forming the next cursor, list repeated index rows as duplicate IDs, and change first-seen ordering when an ID appears again. Record the exact source edits and self-contained replays whose event histories preserve each named premise.

## Acceptance

Report the finite command alphabet, selected visibility and failure schedules, physical evidence from Memory and PostgreSQL and actual object-provider observations. Use fixed-budget hardening, five disposable source mutations, deletion-minimal same-invariant replays, exact-head hosted timings and independent review. Preserve existing tests and publish any real defect as its own task and PR.
