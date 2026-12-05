# ELZ-577 — delivery/data-stream keeps admission deadline coverage when a sample misses its time window

- Dependencies: ELZ-154

Closes #1438.

## Contract and scope

Test-only repair. On `main` at `3228b84d`, the PostgreSQL sweep retries each
100 µs step at most ten times. Scheduler delay can consume all ten attempts
without reaching that step. The report observed that at 500 µs, with every
terminal reason still `:timeout`. `Session.intent_failed/1` already chooses
`:timeout` once the lifetime has ended and `:intent_unavailable` before it ends.

Keep all 17 steps, -300 through 1300 µs, and require a conclusive observation
at each. Replace the fixed attempt count with one monotonic budget for the
sweep (30 seconds to start, justified by measured healthy runtime and the
test's outer limit). Give every missing step an attempt before retrying any
of them. Retry only missing steps, in order, while budget remains. Include
attempts already spent in the budget. Bound an in-flight attempt and its
cleanup, and document the sweep cutoff and separate cleanup allowance.
This replaces ELZ-154's ten-second runtime criterion for the sweep. Keep
the 150 ms stream lifetime in the sweep and record healthy runtime.

Use unique sample identities and bind hold, release, request and terminal
evidence to that sample. A release counts only in the target interval.
For a nonnegative step, also credit a hold that cleanup interrupted
across expiry. Positively observe the matching worker entering the
checkpoint hold before the deadline and cleanup stopping that same
worker at or after the deadline while it is still held, before any
release. Correlate the checkpoint and cleanup events with the terminal
observer's sample. An absent release or a dead worker alone gives no
credit. Preserve these distinctions in diagnostics.
Require `:timeout` and clean shutdown for every attempt, including timing
misses. Keep the no-HTTP-request assertion for nonnegative steps. Close the
sample's owner and peer and release or stop held processes before another
attempt, also on assertion failure. On exhaustion report all missing steps,
attempt counts, and the timing or cleanup outcome of each missing step.

Paths: `pieces/delivery/data-stream/test/elzoo/data_stream_postgres_test.exs`
and `pieces/delivery/data-stream/test/support/data_stream_test_helper.exs`.

## Scenarios and acceptance

1. Run the complete sweep against disposable PostgreSQL. Exercise the
   retry and exhaustion paths using controlled sample results and a driven
   budget clock. Assert the exact round-robin sequence, including that all
   17 steps get a first attempt before any retry and later rounds visit
   only outstanding steps. One step must miss ten times then succeed on
   its eleventh attempt with budget left. An always-missing step must appear
   in the failure, and an unexpected terminal reason must fail even on a
   missed sample. Exercise a missing release with no positive cleanup
   evidence and show it gives no coverage. Assert that retrying leaves no
   prior owner, peer or held worker live.
2. Add a synchronized PostgreSQL boundary case that independently checks
   the reason priority without needing a scheduler to hit a 100 µs bin.
   Hold the real first admission checkpoint and arrange for the correlated
   bootstrap failure or rejected registration to reach the Session after
   the lifetime but before any deadline message sets a reason. Use
   test-process control of the Session's prepared deadline while the real
   timer is still later, with positive observation that the failure won
   that ordering. It must end with `:timeout`, make no HTTP request and
   clean up. Check an admission failure while the lifetime runs separately
   and require `:intent_unavailable`.
3. Negative controls: temporarily restore the old ten-attempt cap and
   show the controlled eleventh-attempt case fails. Temporarily treat a
   missed sample as held and show the exhaustion test fails. Temporarily
   restore the old unconditional
   `:intent_unavailable` in `Session.intent_failed/1` and show the
   synchronized post-lifetime case fails with that reason. Revert the edits.
4. Repeat the focused cases in one `--repeat-until-failure` launch and run
   the DataStream Piece tests, section 5 small gate and `git diff --check`.
   Record commands and exit codes. Require green exact-head `check-piece`,
   one independent review, and a run of the PostgreSQL test in a copied
   consumer showing coverage of every step.
