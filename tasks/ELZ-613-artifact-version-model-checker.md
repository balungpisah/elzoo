# ELZ-613 — state/artifact: check staged version and object-commit histories

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR flow. Publication owns this task file, its job row and generated plan views. Use the listed `pieces/state/artifact/test/elzoo/artifact_test.exs`, `pieces/state/artifact/test/elzoo/artifact_postgres_test.exs` and the Piece's listed `test/support/artifact_test_helper.exs` when shared fixtures are needed. Track one artifact's numbered versions, durable staging/committed/deleted records and the object bytes belonging to each stage. Exercise the real object-service boundary using the disposable MinIO fixture and the existing Store providers. Bulk erasure, paged stray-object cleanup and checkpoint/index recovery have separate lifecycles.

## Scenarios

Stage two different byte strings and try commit, repeat commit, abort, delete, read head and read a historical version across ordered events. Check the exact staging-expiry boundary using the fixture clock. Independently check the metadata history, version and identity, observable bytes, and what a caller can read. A missing object or a mismatched object cannot produce a committed version. An uncertain upload or metadata write must preserve the documented reconciliation semantics. Model the stored object key as an opaque identity assigned to a specific stage, and verify its documented scope and content evidence. Exercise competing public operations from separate callers with a positive barrier at a Store or object boundary. Observe staging before the upload, distinguish losing and winning metadata writes, and reopen from the physical Store. Include an earlier supported record layout in a directed history.

## Negative controls

Start the object upload before the staging record exists, allow a committed record despite the wrong object digest, mark an aborted version as current, allocate a new version from a prior committed head while a higher staged or deleted version exists, and let the losing commit change the previously observed stage. Use equivalent reachable structural changes when a named behavior has multiple implementation sites; record the exact change, failed invariant and runnable minimized replay for every control.

## Acceptance

Report the finite alphabet and exhaustive depth, seeded traces, held caller schedules, real object-service and SQL observations, five distinct isolated production changes detected by the checker, and two complete predeclared hardening rounds. Each trial and shrink candidate owns resettable metadata and object keys. Record normal hosted runtime and adapter limits. Publish any actual production defect and its regression as a separate task.
