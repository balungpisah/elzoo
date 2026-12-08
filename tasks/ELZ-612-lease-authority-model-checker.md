# ELZ-612 — state/lease: check lease authority, expiry and revision fences

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR flow. Publication owns this task file, its job row and generated plan views. Use the listed `pieces/state/lease/test/elzoo/lease_test.exs`, `pieces/state/lease/test/elzoo/lease_postgres_test.exs` and, when needed for the shared test model, `pieces/state/lease/test/support/lease_test_helper.exs`. Check the public Lease operations against an independent per-key history. Use the shipped Memory adapter and manual clock for exact logical times and the disposable PostgreSQL fixture for real lock and transaction schedules.

## Scenarios

Use two keys and two owners. Cover claim, renew, seize, release, ordinary write, terminal completion, stale fences and expiry. Retain previously returned fences as the head moves. A current fence can write after expiry alone, but a superseded revision cannot write. Check exact expiry, the last live time, clock regression and recovery using the manual clock. Observe both public status/holder and the complete stream records independently, including revision changes on refused actions and idempotent release. A successful completion atomically records the terminal application event and release, and its receipt cannot authorize another write. Check the multi-key sweep’s observable outcomes for available, locked and stale candidates on an actual database. Hold a real connection at a known boundary, cover both contender orders and distinguish commit and rollback from the separate reader’s perspective. State time claims against the sample under lock.

## Negative controls

Move the expiry boundary, confuse the competing owner with the current holder at renewal, return the previous fence after a successful guarded write, admit a terminal operation with a superseded revision, and omit the terminal release record from a successful completion. Seed each change independently in executed production code and record which invariant and minimal replay detect it.

## Acceptance

Publish each bounded command alphabet, exhaustive depth, directed schedules and expected outcomes, reproducible seed and deletion-minimal traces, five production mutations, two full budgeted rounds and the runtime observed in the normal hosted check. Report physical SQL and logical-clock bounds separately. Document any unsupported cross-adapter guarantee, including different batch rollback semantics. Give a real production defect its own task.
