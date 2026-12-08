# ELZ-622 — assembly/run-host: exercise capacity with a sleeping Unit and a terminal Run

- Dependencies: none

## Outcome

The capacity test gives both Runs a 100 ms Unit idle interval. It waits for the first Unit to sleep, then starts the second Run and dispatches its first input. A consumer run received `{:error, :delivery_unknown}` at this dispatch. The log did not record which transition produced the error.

Make the first Unit's idle transition deterministic in this fixture. Exercise the real directory sleep and confirm that the first Run still holds its reservation. Give the second Run the normal fixture lifetime so its startup, model call and terminal callback can exercise the process and lease assertions.

## Acceptance

- Confirm the first Unit has actually slept and that the Run remains active. Require the second Run’s initial input to return `{:ok, :applied}` on its first submission. Keep the model call blocked while collecting its Unit and Writer, then release it and observe completion.
- Keep the capacity refusal with both reservations held. After reaping the terminal Run, check that its traced processes have exited, its lease is free, and exactly one replacement Run can enter.
- Run the affected test against disposable PostgreSQL. Verify the change through the selected Piece check and the exported consumer test.

## Paths and outputs

The implementation path is `pieces/assembly/run-host/test/elzoo/run_host_test.exs`. This is a test-only repair to the ready `assembly/run-host` Piece. It has no output Piece ID.
