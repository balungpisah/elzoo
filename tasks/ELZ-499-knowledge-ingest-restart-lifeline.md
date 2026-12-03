# ELZ-499 — assembly/knowledge-ingest: group 6 rescues only the orphaned job, within the Lifeline Need

- Dependencies: none

Defect #1194. A repair of the ready Piece `assembly/knowledge-ingest` under the
same Piece ID. It changes a test file, and the test `grounding` claim of
`piece.json` and one README sentence that describe that test. So it is **not**
the test-only one-PR path: it is a Piece task with the Piece gates and its
index row. Contract unchanged. The PR closes #1194 and the task issue.

## Outcome and scope

Facts checked on `main` at `ac5701ff`. Confirm each when you start. If one
differs, stop and ask.

- `test/elzoo/knowledge_ingest_restart_test.exs` `kill_at/3` (lines 22-53)
  kills the Oban instance while a step is held. It then starts a new instance
  with `lifeline: [rescue_after: 200, interval: 100]` (line 52). The
  in-flight test does the same at line 123.
- Oban 2.24.2 Lifeline is purely time-based. `Oban.Engines.Basic.rescue_jobs/3`
  (`deps/oban/lib/oban/engines/basic.ex` 194-214) moves every `executing` job
  whose `attempted_at` is older than `rescue_after` to `available`, or to
  `discarded` when `attempt >= max_attempts`. That includes a job that is
  really running (the `Oban.Lifeline` moduledoc says so).
- The Piece's Lifeline Need (`README.md` 240-242, `piece.json` limits):
  `rescue_after` must exceed the largest step deadline plus 60 s (3 minutes with
  the defaults). The test's 200 ms breaks it.
- Cause of #1194, reproduced with a temporary 600 ms delay of the second attempt
  at `:index_committed`: Lifeline rescued the running second attempt of the
  index job again. The job reached attempt 3 and was `discarded`. The ingest
  still ended `:indexed`, but no job is `completed` with attempt 2, so the
  assertion at line 85 failed with only the message `index`. A loaded host
  makes the second attempt run past 200 ms in the same way.
- `piece.json` grounding for `test/elzoo/knowledge_ingest_restart_test.exs`
  says "a new instance on the same Repo with Lifeline rescue_after 200 ms rescues
  the job". `README.md` line 265 says group 6 "runs the queue and a short
  Lifeline".

## The repair

- In `kill_at/3`, and in the in-flight test at line 123, start the new instance
  with a Lifeline that meets the Need. Use `rescue_after` of at least the
  largest step deadline of the test config plus 60 s (compute it from the
  config, or use Oban's default of 60 minutes) and keep `interval: 100`.
- Drive Lifeline's clock instead of shortening the rescue. After the old
  instance is dead and its job row is checked `executing`, and before the new
  instance starts, move that job's `attempted_at` back past `rescue_after`.
  For example
  `UPDATE "<prefix>".oban_jobs SET attempted_at = attempted_at - interval '2 hours' WHERE state = 'executing'`,
  through the test's existing SQL helper. The first Lifeline pass then rescues
  the orphan. A live attempt, whose `attempted_at` is fresh, is never rescued
  during the test.
- To make the next failure readable, add the job rows (`Harness.jobs(env)`) to
  the messages of the four `name` assertions (lines 81-85).
- Update the `piece.json` claim ("a new instance ... whose Lifeline meets the
  Need, the orphaned job's attempted_at moved back past rescue_after, rescues
  the job ...") and the README sentence at line 265. Also correct the two test
  comments that describe the short Lifeline: the moduledoc comment
  ("Lifeline's rescue_after short", lines 5-9) and the `kill_at/3` comment
  ("a short Lifeline", lines 20-21). Set the new
  `manifest_sha256` in the Piece's `entries` row of
  `docs/plans/release-plan.json` (keep its primary `job`), then regenerate the
  index files (`AGENTS.md` section 3). Leave `contract` and the Piece ID
  unchanged.

Paths: `pieces/assembly/knowledge-ingest/test/elzoo/knowledge_ingest_restart_test.exs`,
`pieces/assembly/knowledge-ingest/piece.json`, `pieces/assembly/knowledge-ingest/README.md`,
the Piece's `entries` row in `docs/plans/release-plan.json`, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

### Not in scope

No `lib/` change. Do not raise the `settled/4` poll bound.

## Acceptance

1. On the unchanged base, record the failure with the jobs printed: the
   temporary 600 ms delay of the second attempt at `:index_committed` shows the
   index job `discarded` at attempt 3. Revert it.
2. After the repair, the same temporary delay (a slow live second attempt) no
   longer fails: the index job is `completed` at attempt 2. Record it, then
   revert the delay.
3. Negative control, a temporary edit that is reverted: drop the
   `attempted_at` update. The new instance then does not rescue the orphan
   before the `settled/4` poll times out (`poll timeout`).
4. `mix test pieces/assembly/knowledge-ingest/test/elzoo/knowledge_ingest_restart_test.exs --repeat-until-failure 50`
   (one launch) and `mix test pieces/assembly/knowledge-ingest/test` exit 0 with
   the services of `scripts/worker-services.py`.
5. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one light review (a test and
   manifest-text change, no runtime change).
