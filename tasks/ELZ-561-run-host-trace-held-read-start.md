# ELZ-561 — assembly/run-host traces the held-read case before sending the start input

- Dependencies: none

Closes #1350.

## Contract and scope

Test-only repair of the ready Piece. At `0a32c72e`, the held-read test asserts that its start input applied before tracing the directory, Unit and keep-alive. Retain the documented scheduling limit, `idle_ms: 300`, the real Store and the existing transcript hold of 20 keep-alive touches. Begin observation before `RunHost.input/5` so the test can determine why a start input returned `{:error, :delivery_unknown}`.

Paths: `pieces/assembly/run-host/test/elzoo/run_host_ai_test.exs`. No runtime, Piece Contract or index change.

## Scenarios and acceptance

1. Arm monotonic receive and exit tracing for the directory and the exact registered Unit before sending start. Associate touches with the Run's keep-alive. Keep start observations distinct from the hold's touches. Flush tracing through a delivery marker before deciding from the trace. Bound receives and clean up all tracing and suspended processes even on assertion failure.
2. On `{:ok, :applied}`, run the existing held transcript sequence. Keep the quarter-idle loop interval assertion, the 20 hold touches, and the same-Unit/completed and idle-sleep/reopened-`lost_outcome` outcomes.
3. On start `{:error, :delivery_unknown}`, require the idle event for this Unit, its correlated exit, and evidence that the touch gap exceeded three quarters of `idle_ms`. A trace start timestamp can establish a lower bound only when observation covers the whole minimum gap. Require durable evidence after reopen of the corresponding failed Run and unknown settlement with reason `lost_outcome` for the in-flight call. An unrelated exit or an input uncertain before an in-flight call existed fails with the observed trace and durable state.
4. Exercise both paths against disposable PostgreSQL, using bounded synchronization to create the missed-touch condition for the exceptional path. Negative control: temporarily omit the relevant start-phase evidence or provide an unrelated exit, and show that the exceptional path fails at the idle-evidence assertion. Revert and record it.
5. Repeat the focused case in one `--repeat-until-failure` launch. Run `mix test pieces/assembly/run-host/test` and `git diff --check`. Use the section 5 small gate, exact-head `check-piece` and section 6 review covering concurrency and unknown outcomes.
