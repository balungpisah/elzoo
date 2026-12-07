# ELZ-607 — state/tenant-isolation: check scoped transaction and connection reuse histories

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR path. Extend the listed `pieces/state/tenant-isolation/test/elzoo/tenant_isolation_test.exs`. Publication includes this task, its job row and generated plan views. Use the existing disposable PostgreSQL fixture, a restricted application role and synthetic tenant and space rows. The normal public API is the system under test.

## Scenarios

Model requested tenant and spaces, committed fixture rows, callback admissions and transaction outcomes. Exercise two successive tenants on the same physical connection, widening and narrowing ordinary space sets, empty spaces and independent concurrent connections. Check the installed scope at callback entry, the rows returned and affected by ordinary scoped operations, and what a fresh borrower sees after success, callback error, exception and explicit rollback. A refused nested call never runs its callback. Preserve the caller's result and error. Include bounded real deadline outcomes and verify the committed rows independently when the outer result is unavailable. Check the catalog floor using the supported verification API alongside the histories. Enumerate the stated finite event domain, then run seeded longer histories against the real database.

## Negative controls

1. Drop one requested space from a valid multi-space scope.
2. Reject a valid empty space set during admission.
3. Reject an ordinary fresh timed call after pooled connection reuse.
4. Discard the callback's explicit rollback reason.
5. Replace a successful callback's value with a generic acknowledgment.

Verify each change separately in a disposable copy. Keep the ordinary database policy and privileges intact.

## Acceptance

Report the seed, violated invariant, deletion-minimal trace and a runnable replay. Keep the normal suite bounded and expose a separate soak. Before running two hardening rounds, publish their sequence and wall-time budgets. Record the five negative-control failures, both completed rounds, exact-head hosted cost and coverage limits. Report each real defect as a separate task with a permanent regression and structural fix.
