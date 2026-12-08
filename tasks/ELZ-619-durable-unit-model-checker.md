# ELZ-619 — runtime/durable-unit: check input persistence, completion and FIFO identity recovery

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR flow. Publication owns this task file, its job row and generated plan views. Add the checker to the listed `pieces/runtime/durable-unit/test/elzoo/durable_unit_test.exs`. Use its published Store and operator protocols. Model the state and retained identity window reconstructed from input and result rows. A call can return, remain waiting, or exit with the Unit. A completed result and its outbox items share one append. Unit supervisor registration and the delivery of individual outbox offers are distinct lifecycles.

## Scenarios

Use three IDs, distinct input payloads, both empty and nonempty operator outputs, and a fixed small retention window. Reject a conflicting reuse while the ID is retained. Pair genuine FIFO eviction with retry of the evicted ID. A duplicate must not re-evaluate the operator, alter order or append a second result. Observe both the persisted input and the result independently of the Unit snapshot. Reopen a stream after input persistence, after evaluation and after result persistence. A pending input may be evaluated again on recovery, but it may contribute only one committed completion. Block actual Store calls, kill the caller or Unit at named boundaries, and test both writer orders on a shared stream. Use an independent observer for application replies, operator invocations, rows and pending outbox identity.

## Negative controls

Evaluate a transition before its input is durable, forget the payload digest when matching a retained ID, refresh a duplicate's FIFO age, replay an already completed input, and publish a result without its required outbox item. Demonstrate the named premise in each minimized witness. If a provider blocks a particular fault, disclose the fixture intervention and observe what it actually persisted before reopening.

## Acceptance

Publish the fixed event alphabet, finite enumerated depths, specific actor orderings and two full hardening budgets in advance. Record exact runnable controls, deterministic seed and minimal trace on failure, normal hosted timing and independent review. If a production fault is discovered, give its minimal regression, cause and fix their own task and pull request.
