# ELZ-563 — assembly/http-job distinguishes the total timer from early transport failures

- Dependencies: none

Closes #1374.

## Contract and scope

Test-only repair of the ready Piece. On main at `0a32c72e`, ELZ-511 has moved the slow-drip mutation to the `BoundedCall.run/3` call site. The synchronous test still discards the mutated Adapter result and judges it only by elapsed time. The reported early return could reflect the unmutated total timer or another failure. The fixture must distinguish those results through real loopback HTTP.

Paths: `pieces/assembly/http-job/test/elzoo/http_job_test.exs` and `pieces/assembly/http-job/test/support/http_job_test_helper.exs`. Runtime, Piece Contract and index rows are unchanged.

## Scenarios and acceptance

1. Exercise the real `Adapter.send_effect/1` twice with independent, correlated slow-drip exchanges. Set the drip cadence and test-specific deadlines so a healthy exchange progresses within the receive limit and completes after the normal total budget but inside the extended budget. Capture request entry, successful body progress and completion separately for each exchange. Include the Adapter reply and observed wire progress in failure diagnostics.
2. The ordinary call reaches the wire and reports `{:error, :transport_timeout, :unknown}` before it can consume the completed response. Use the fixture's progress signals to establish that the receive-gap and connection failures cannot explain the result. An elapsed-time sample alone is insufficient.
3. The existing source mutation extends the total bound. Require progress beyond the ordinary budget, a complete response and its expected Adapter classification, for example `{:error, :receipt_invalid, :schema}` if the drip body remains intentionally invalid. Early timeouts, socket errors and supervisor refusals fail this control. Restore the source and compiler options even on failure, and drain or stop the first exchange before starting the second.
4. Negative controls: temporarily make the source mutation a no-op and show that the extended-budget expectation fails. Force an early fixture disconnect in the mutated exchange and show that it too fails the expected response/progress checks. Record failures and revert the edits.
5. Repeat the focused test in a single `--repeat-until-failure` launch and run `mix test pieces/assembly/http-job/test` plus `git diff --check`. Use the section 5 small gate, exact-head `check-piece` and section 6 review covering the external-effect and timeout boundary.
