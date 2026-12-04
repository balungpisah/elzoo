# ELZ-557 — harness: the per-ID consumer of `integration/ai-text` gets its own 300 s limit, sized from hosted runs

- Dependencies: none

Closes #1352.

Repair of a harness test limit. It changes one per-test time limit and the test that pins it. No Piece, index row,
Piece Contract or assertion about behavior changes.

## Outcome and scope

`Elzoo.CureConsumerCase.consumer_tests/2` gives each PostgreSQL per-ID consumer the default limit of 120 s. The consumer
of `integration/ai-text` copies the Piece's closure (it reaches `integration/sql` through `delivery/effect-intent`),
compiles it and runs its tests. It has now timed out on a hosted runner too: run 47209613030, job `check-consumers-db`,
on the pull request of ELZ-556, `ExUnit.TimeoutError: test timed out after 120000ms`. Issue #1352 reports the same
on the shared developer host (105.6 to 246.8 s).

After this task `integration/ai-text` and `assembly/durable-job` are defined by one call with `timeout: 300_000`;
`integration/sql`, `integration/jobs` and `state/scheduler` keep the default of 120 s. The shared default does not change.

Facts checked on `main` at `98c67899`. Confirm each when you start. If one differs in substance, stop and ask.

- `test/support/cure_consumer_case_test_helper.exs:108-112`: `consumer_tests/2` sets
  `@tag timeout: Keyword.get(opts, :timeout, 120_000)` and `@tag consumer_id: id`.
- `test/export_test.exs` (near the comment "PostgreSQL consumers share one disposable CI database"): the call
  `Elzoo.CureConsumerCase.consumer_tests(Elzoo.CureConsumerCase.postgres_consumer_ids() -- [@durable_job_id])` and the call
  `consumer_tests([@durable_job_id], timeout: 300_000)` (ELZ-062).
- The test "affected selection only filters the existing consumer tests" asserts every per-ID limit exactly: 240 s for
  tests outside `Elzoo.ExportTest`, 300 s for `assembly/durable-job`, 120 s for the rest, and `length(per_id) == 28`.
- `Elzoo.CheckSelection.postgres_consumer_ids/0` is `integration/sql integration/jobs assembly/durable-job
  integration/ai-text state/scheduler`; this task does not change it.

### The measurements

Hosted `check-consumers-db`, line `ELZOO TIMING consumer=<id> total seconds=<s>`, of the 32 newest Check runs of
2026-12-03 that ran the job and whose log could be read (19 push runs of `main`, 13 pull request runs; 31 green, 1 red;
the push run 47215945458, whose log was not readable, is left out). Each run is on a GitHub-hosted runner, the oldest
is 47098032124 and the newest 47212081817; the red run is 47209613030:

| Consumer | Runs | Min | Median | Max | Current limit | Limit / max |
| --- | --- | --- | --- | --- | --- | --- |
| `integration/ai-text` | 31 printed | 66.2 s | 75.4 s | 101.3 s | 120 s | 1.18 |
| `assembly/durable-job` | 32 | 73.1 s | 78.6 s | 97.9 s | 300 s | 3.1 |
| `state/scheduler` | 32 | 19.3 s | 24.4 s | 40.7 s | 120 s | 2.9 |
| `integration/sql` | 32 | 11.9 s | 15.6 s | 29.5 s | 120 s | 4.1 |
| `integration/jobs` | 32 | 5.6 s | 6.2 s | 8.8 s | 120 s | 13.6 |

- The red run 47209613030 is the slowest of the 32 for every other consumer (`assembly/durable-job` 97.9 s,
  `state/scheduler` 40.7 s, `integration/sql` 29.5 s, 1.25 to 1.9 times their medians). ExUnit kills a test at its
  limit and prints no total, so the time of `integration/ai-text` in that run is at least 120 s. A straight-line fit of
  the 31 printed totals against each of the other three consumers gives about 115 s for it, which the cut-off bounds
  from below at 120 s; the fit leaves the range of the data and is only a cross-check.
- The slowest hosted value is therefore 120 s or more, and the printed maximum is 101.3 s (push run 47178032107). A
  limit must be at least twice the slowest observed hosted time, so at least 240 s on the lower bound. The rule of
  ELZ-153 (the largest total decides: at most 80 s keeps 120 s, more than 80 s and at most 200 s gives 300 s) also gives
  300 s. 300 s is 2.5 times the lower bound of 120 s and 3.0 times the printed maximum.
- Only `integration/ai-text` is close to its limit. The other three consumers on 120 s keep at least 2.9 times their
  slowest total, and `assembly/durable-job` is already at 300 s. So the shared default stays, and no other consumer gets a
  limit.
- The shared developer host is not hosted evidence. On it the consumer took 105.6 to 246.8 s (issue #1352, with
  `--trace`); 300 s covers the slowest of those with 1.2 times.

## The change

1. `test/export_test.exs`: define `integration/ai-text` with `assembly/durable-job` by one call,
   `consumer_tests([@durable_job_id, @ai_text_id], timeout: 300_000)`, and remove both from the call that keeps the default
   limit (`postgres_consumer_ids() -- [@durable_job_id, @ai_text_id]`). Add a comment next to the ELZ-062 comment with the
   measurements above in short form (range, median, the red run, the rule, and the three consumers that keep 120 s).
2. The same file, test "affected selection only filters the existing consumer tests": expect 300 s for
   `assembly/durable-job` and `integration/ai-text` in `Elzoo.ExportTest`, 120 s for the rest, 240 s outside the module.
   Keep `length(per_id) == 28` and the assertion that the per-ID IDs equal the inventory. This test is the pin of the
   limit.
3. `docs/development/10-symbolic-ci.md`: after the section "Per-test limits of two slow tests (ELZ-062)", add the section
   "Per-test limit of the `integration/ai-text` consumer (ELZ-557)" with the table above with the new limits, the red run, the rule and the
   decision.

Paths: `test/export_test.exs`, `docs/development/10-symbolic-ci.md`. This is a change of a shared executable path, never
docs-only; the hosted check is the full check.

### Not in scope

- The default limit of 120 s, the limits of the concurrent groups (240 s), the limits of the aggregate shards and of
  the consumers of added Pieces (ELZ-153, 300 s), and the inner limit of any copied consumer.
- The speed of the consumer itself (its closure, its compile time). A faster path is a separate task if the owner wants
  one.
- Any assertion, scenario or proof of a Piece. Time limits only.

## Acceptance

1. **The pin.** `mix test test/export_test.exs` passes, and the test "affected selection only filters the existing
   consumer tests" asserts 300 s for `integration/ai-text` and `assembly/durable-job`, 120 s for `integration/sql`,
   `integration/jobs` and `state/scheduler`, and 240 s for the concurrent groups.
2. **Negative control.** Change the call back so `integration/ai-text` has the default limit again (or give it
   `timeout: 120_000`), run the same test, and record that it fails and names `integration/ai-text`. Revert the edit; it
   is never committed. Record the failure message in the pull request body.
3. **The consumer.** The consumer test of `integration/ai-text` passes with its new limit:
   `mix test test/export_test.exs --only consumer_id:integration/ai-text` on a fresh worker database (record the
   `ELZOO TIMING ... total` line and the exit code; the host is not hosted evidence). The hosted check is the evidence for
   the real runner: the job `check-consumers-db` of the exact head is green and prints the `integration/ai-text` total.
4. **The other limits.** `git diff` shows no change to the limit of any other consumer or group, and
   `test/support/cure_consumer_case_test_helper.exs` is unchanged.
5. **Local gate.** The full or affected gate of `AGENTS.md` section 5 for a shared executable path:
   `mix check --affected origin/main`, then `git diff --check`. If the local gate cannot finish on the host (the
   consumers time out there for the reason of #1352 until this change is in), record the command and the reason; the full
   hosted check on the exact head is then its evidence. `python3 scripts/check-roadmap.py` exits 0.
6. **Review.** One light independent review (a time limit and its pin, no Contract and no security decision). The queue
   follows `AGENTS.md` section 7 for a non-Piece change.

## Limits

- The time of `integration/ai-text` in the red run is not measured, only bounded below at 120 s; the fit of about 115 s
  is a cross-check, not a measurement. The limit rests on that lower bound; if the red run took more than 150 s, 300 s
  is less than twice the slowest hosted time, and the rule of ELZ-153 (more than 80 s and at most 200 s gives 300 s) is
  what still holds.
- 32 runs of one day are a sample. A later growth of the closure moves these numbers; the same rule and a new task
  handle it.
- A hung consumer now takes up to 300 s instead of 120 s to fail.
