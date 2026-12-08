# ELZ-609 — state/outbox: check offer, acknowledgment and retention histories

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR flow. Publication owns this task file, its job row and generated plan views. Use the listed `pieces/state/outbox/test/elzoo/outbox_test.exs` and the shipped Memory Store. The model tracks sequence, position, committed offers, acknowledgment identity, pending acknowledgment requests, the head and low-water mark for two streams. Use public operations and the existing controllable Store fault boundary. Keep model bytes independent of the observations used for checking.

## Scenarios

Generate fresh append batches with multiple offer positions, bounded repeated pending reads, two acknowledgment callers, known conflicts, uncertain replies and retention at an anchored sequence. An offer becomes visible only after its append commits. Reading never acknowledges; a second offer carries the same payload and idempotency key and cannot cause a dispatch. Acknowledging a key consumes at most that one pending offer; a competing nonce cannot claim its receipt. A temporarily absent or still-pending observation cannot settle an uncertain acknowledgment. Check retained and pruned evidence through the documented confirmation results. Observe and release two actual callers and vary order deterministically, including acknowledgment already paused while a competitor commits. Observe wrappers through their public API and count attempted write calls during reads. Reset each replay to an independent Store.

## Negative controls

Remove stable ordering of otherwise valid offers and supply a Store reader with valid reversed rows. Drop the duplicate-key check on provider rows. Falsely confirm a losing acknowledgment nonce. Let a later acknowledgment write replace the first acknowledgment receipt. Retain through a still-pending offer when a valid checkpoint would otherwise authorize retention. Match each mutation to a specific failed invariant and recorded minimal replay in a disposable copy.

## Acceptance

Report the finite alphabet and exhaustive order/depth, actual schedules, expected logical outcomes and coverage limits. Capture distinct mutation failures, two predeclared complete hardening rounds, normal hosted runtime, and seed plus executable deletion-minimal replay. Report any production defect separately and preserve the failing seed.
