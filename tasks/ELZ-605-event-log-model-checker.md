# ELZ-605 — state/event-log: check conflicting appends, uncertain receipts and replay against a committed-prefix model

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Exercise the actual public Writer and DurableLog API over a disposable Memory Store. Extend the already listed `pieces/state/event-log/test/elzoo/durable_log_writer_test.exs`. Use the coordinator test-only one-PR flow. Publication owns the task file, its job row and the generated plan views. Use existing Store fault and commit gates. Compare the independent model after each command through Writer.query, stored rows and head, confirm, and a fresh recoverer when the prefix is intact.

## Scenarios

Give two writer slots independent sampled heads. Track committed rows, low water, outstanding batches and their client witnesses separately. Capture each generated request's opaque nonce at the Store boundary and label it by attempt in reports. Compare independently constructed expected payloads and contiguous sequences. Hold a pending append before commit or after commit but before caller reply. Explicitly schedule the second writer, a confirm, release or rollback, then crash and reopen. An absent read alone leaves a receipt unknown even after a rollback. A competing committed row can fence a paused operation. Retention can remove a witness. Include two-row batches, two attempts with equal payload but different nonces, inconsistent or duplicate replay input, and committed damage versus a staged torn tail. Observe the winner through the Store when running a genuine race. Persist the selected race schedule for replay.

## Negative controls

1. Admit a conflicting CAS write on an already occupied revision.
2. Advance a two-row batch's head by one.
3. Confirm on canonical contents alone even though another attempt wrote identical contents.
4. Turn missing evidence into a definitive rejection when a delayed original can commit.
5. Apply an exact replay duplicate twice.

## Acceptance

Enumerate bounded command paths from fresh stores, state the alphabet and depth, and supplement with long seeded paths, two controlled concurrency schedules and directed diagnostic cases. A failure prints a seed, runnable replay and a reduced trace failing the original invariant. Record all five mutation failures on that checker, local budgets and exact-head hosted cost. Budget each hardening round before running it. Publish each genuine defect separately with a minimal regression. Keep runtime behavior and tests of existing callers intact.
