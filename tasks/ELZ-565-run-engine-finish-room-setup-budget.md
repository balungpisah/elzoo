# ELZ-565 — assembly/run-engine bounds the finish-room fixture's status wait

- Dependencies: ELZ-504, ELZ-505, ELZ-560

Closes #1406.

## Contract and scope

Test-only repair of the ready Piece. In hosted run 47267092841, attempt 1 timed out inside a status call from `room_run/1`. Attempt 2 passed at the same head. At `0a32c72e`, the helper counts up to 20,000 polls with a 5 ms sleep and `RunEngine.status/1` can wait 60 seconds per poll. The shared fixture needs a monotonic budget that expires inside the tests' 240-second limit and leaves time for their assertions and cleanup. RunEngine lane order is ELZ-504, ELZ-505, ELZ-560, then this task. ELZ-560 edits the same test and helper.

Paths: `pieces/assembly/run-engine/test/elzoo/run_engine_test.exs` and `pieces/assembly/run-engine/test/support/run_engine_test_helper.exs`. No runtime, Piece Contract or index edit.

## Scenarios and acceptance

1. Start an absolute monotonic deadline at entry to `room_run/1` so setup already spent counts against the poll budget. For this fixture use a bounded test-only status request with a call timeout at most the remaining budget and the usual status limit. Cap sleep by the remainder. Keep the last successful view in the polling loop. On exhaustion or a stalled status, fail with the wait phase, elapsed time and the last successful view or an explicit indication that no status succeeded. Avoid a further status call in the error path. Preserve other callers of the shared polling helper.
2. Add focused controls for a responsive engine whose predicate remains false and a status request blocked beyond the remaining time after an earlier successful view. Both must fail through the fixture diagnostic within the inner bound. As a negative control, temporarily restore the full per-call timeout and demonstrate that the blocked-status case detects the missing cap with its own finite outer guard. Revert the edit.
3. Run all finish-room groups, including `finish_without_room_is_refused` and `replay_is_equal (finish without room)`, against disposable PostgreSQL. Preserve the payload, kept/refused counts and bound assertions, reopening, and replay checks. Record setup timings for the refusal and replay cases on hosted runners and explain the margin used. Record a queued database read failure separately if reproduced. Product recovery from a slow or failed database checkout belongs to a separate task.
4. Repeat the focused group in one `--repeat-until-failure` launch. Run `mix test pieces/assembly/run-engine/test` and `git diff --check`. Use the section 5 small gate, exact-head `check-piece` and section 6 review covering the time bounds and durable replay fixture.
