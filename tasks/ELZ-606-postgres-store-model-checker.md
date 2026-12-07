# ELZ-606 — integration/sql: check atomic append visibility and guarded prefix snapshots

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR flow. Use the listed `pieces/integration/sql/test/elzoo/durable_log_postgres_test.exs` and `pieces/integration/sql/test/elzoo/durable_log_postgres_prefix_identity_test.exs` for transaction visibility and prefix identity. Publication owns this task file, its job row and the generated plan views. Use the real disposable PostgreSQL service, the existing Store-owned transaction pause/release hooks, two writer connections, and a separate observer. Use the lookup and prefix-identity migrations where their operations are observed. Keep normal application Store semantics intact.

## Scenarios

Represent committed heads, sequence-indexed records, lookup keys, pending outbox items, low water and outstanding transactions separately. Capture the expected logical outcome before inspecting tables. For the atomicity assertion, sample all affected tables in one read-only database snapshot. Distinguish untimed absence from a definitive rejection. Schedule a second writer at the same expected revision, including creation of the initial head. Pause after the CAS and before COMMIT. Observe before and after either outcome and wait for a blocked writer to resume. Compare a published guarded page and its opaque identity together during UPDATE, rollback, deletion and reinsertion at a fixed numeric head. Compare identities for equality or inequality at supported boundaries without guessing their numeric values. Include a held reader and both legal orders for commit and read. Use a fresh stream for each history and a fresh migration namespace where global identity comparisons require isolation.

## Negative controls

1. Ignore the existing-head expected revision at CAS.
2. Drop lookup-key persistence from an otherwise committed keyed batch.
3. Omit the outbox write in an otherwise committed append.
4. Read the guarded page and its prefix identity from successive snapshots while a controlled mutation commits between them.
5. Suppress prefix invalidation for a committed in-place row replacement that preserves the numeric head.

## Acceptance

Enumerate and name the finite command domain and the two-writer schedules. Add deterministic long histories, fault injection using PostgreSQL hooks and deletion-minimal replay for the same failed invariant. Verify rolled-back or paused writes expose none of their head, record, lookup or outbox effects. Compare complete expected values and fresh reader outcomes after every command. Record five independent mutation failures, predeclared full-budget hardening rounds and the measured cost on hosted checks.
