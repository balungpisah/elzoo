# ELZ-611 — integration/jobs: check relay delivery and acknowledgment histories

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR flow. Add the checker to the listed `pieces/integration/jobs/test/elzoo/jobs_test.exs`. Model one Relay over the shipped outbox Store. Track committed offers, the ordered page of candidates, calls actually made to a handler, acknowledgments reported by a pass, and offers still pending. Run actual GenServers and use the Store boundary to distinguish a failed write from a commit whose reply is lost. Observe handler invocations independently from readback. The relay is allowed to offer the same item more than once.

## Scenarios

Vary append, run_once, manual tick, stop, restart and handler outcomes. Check success, skip, invalid return, raise and escaped exit. After each command, compare pending offers and handler observations with the model. Model a short oldest-first page, continue within it after each skip and keep a later offer out of a full page of permanently skipped entries. A failed pending read invokes no handler. Definite acknowledgment follows a completed handler. A nondefinite acknowledgment result belongs in the skipped list, even if subsequent public readback shows the Store committed it. Interrupt a relay while it is in the handler, after its application-visible observation and before acknowledgment, then restart and see the offer again. Hold one relay inside its handler while a second relay reaches the same item, choosing both actual winner orders. Both handlers may run, only a matching successful acknowledgment may be counted in that relay's result. Use positive handshakes for slots, ticks and teardown.

## Negative controls

Allow a skipped item to be acknowledged. Abort a pass at its first skipped item. Count a lost acknowledgment reply as acknowledged. Skip or reorder an earlier offer in favor of a later page item. Acknowledge before entering the handler, using a barrier so the premature acknowledgment remains observable even when the handler is interrupted. Demonstrate each failure in a disposable copy with a runnable minimized trace.

## Acceptance

Report the alphabet, bounded exhaustive products, directed races and handler histories, real call/offer counts, mutation replays, two predeclared full rounds and hosted normal runtime. Render unsupported inputs or crashed trials as reproducible failures. Keep all test stores, relay processes and held handlers scoped to their individual trials.
