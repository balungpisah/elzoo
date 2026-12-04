# ELZ-559 — assembly/knowledge-ingest waits for the send under the selected supervisor

- Dependencies: none

Closes #1331.

## Contract and scope

The ready Piece keeps its Contract. On main at `0a32c72e`, `Steps.dispatch/4` uses the supervisor selected by the internal `:task_supervisor` hook for the embedding Config and the EffectIntent owner. Its successful dispatch still passes the step's original supervisor to `delivery/4`. Pass the selected supervisor through to `settle/3` so it waits for the actual send task within the existing settlement deadline. Ordinary dispatch still selects the step supervisor. Keep the delivery outcome, deadlines and ownership of both supervisors as they are.

Paths: `pieces/assembly/knowledge-ingest/lib/elzoo/knowledge_ingest/steps.ex`, `pieces/assembly/knowledge-ingest/test/elzoo/knowledge_ingest_test.exs` and `pieces/assembly/knowledge-ingest/test/support/knowledge_ingest_test_helper.exs`. No new dependency or index edit.

## Scenarios and acceptance

1. With the existing hook selecting a separate live supervisor, run the actual embed dispatch against disposable PostgreSQL. Use a bounded barrier that holds the send under the selected supervisor after the outcome reaches the step. Tie the observed PID to that supervisor and the owner to that dispatch. Observe that settlement is waiting with both alive, release the send within the deadline, and check that it ends before owner shutdown. Check the resulting successful attempt. Use existing hooks or tracing where possible, with any needed sink instrumentation confined to the test seam. Clean up monitors, barriers and tracing on failure.
2. Negative control: temporarily restore `delivery(c, a.key, sup, owner)`. The same test reaches the delivered, held-send state and fails on the settlement or shutdown ordering. Record the failure and revert the edit.
3. Repeat the focused test in one `--repeat-until-failure` launch. Run `mix test pieces/assembly/knowledge-ingest/test` and `git diff --check`. Use the section 5 small gate and exact-head `check-piece`, with section 6 full review of the lifecycle and external-effect boundary.
