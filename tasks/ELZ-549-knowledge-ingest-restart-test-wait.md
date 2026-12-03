# ELZ-549 — assembly/knowledge-ingest: restart test 6 waits for the rescued job's completed row instead of reading it once at `indexed`

- Dependencies: ELZ-536

Closes #1327.

ELZ-536 (published; pull request #1321 open) changes
`pieces/assembly/knowledge-ingest/**`, including
`test/elzoo/knowledge_ingest_test.exs`. It is the only open task on this
Piece's directory. Under the disjoint-paths rule, this task follows it and
starts from a `main` that holds it.

## Outcome and scope

This is a test-only change of the ready Piece `assembly/knowledge-ingest`,
under the same Piece ID. It touches only
`pieces/assembly/knowledge-ingest/test/elzoo/knowledge_ingest_restart_test.exs`:
one Piece directory, no shared path. It changes no `lib/`, no `README.md`, no
`piece.json`, no `examples/` and no index row. It is a test-only Piece repair
(AGENTS.md section 1).

Facts checked on `main` at `dedf4313`. ELZ-536 may move lines. Confirm each
fact when you start; if one differs in substance, stop and ask.

**What the test reads**

- In `test/elzoo/knowledge_ingest_restart_test.exs`:
  - `settled/4` (lines 71-74) polls `status/3` until the document state is in
    the given list. It uses `Harness.poll(..., 1_200)`: 1,200 tries 25 ms
    apart, about 30 s.
  - Test "6 a node killed during prepare, between batches and after the index
    write resumes to indexed" (lines 76-105) waits with `settled/4` for
    `:indexed`. It then asserts, in one read, that a job row is `completed`
    at attempt 2 (lines 101-103).
- In `test/support/knowledge_ingest_test_helper.exs`:
  - `status/3` (lines 616-619) reads the document's state, not a job row.
  - `Harness.jobs/1` (lines 533-537) reads `oban_jobs` as
    `[id, state, job_key, attempt]`.
  - `Harness.poll/2` (lines 579-585) raises `"poll timeout"` when its tries
    run out.

**Why the document leads the job row**

- In `lib/elzoo/knowledge_ingest/steps.ex`, step `:index` (lines 277-312)
  commits the write, runs `finish(c, j, "indexed")`, and returns. `finish/3`
  (lines 848-860) sets the state in the Piece's own transaction.
- Oban marks the job row `completed` after the worker returns, in a separate
  write (`Oban.Engines.Basic`).
- So a reader can see the document `:indexed` while the rescued job's row is
  still `executing` at attempt 2.

**The README promises nothing about that order**

- `README.md` lines 143-169 define the ingest states, read through `status/3`.
- Line 168 says `indexed` "records that this version's guarded write
  committed". Nothing ties a job row's state to `indexed`, and job rows are
  Oban's.

This is a fault of the test, not of the Piece.

A second kill between `finish/3` and Oban's completion re-runs the index job at attempt 3. Its `tx/4` finds the ingest no longer `indexing` (`own_state?/2`, `steps.ex` line 159) and ends with `{:done, :ok}`: no `put_source` and no state write. The lifecycle test "4 an index job run again after indexed and a host delete calls no put_source" covers that path. So `indexed` before the row's completion leaves no gap in the Contract.

**Reproduced at will.** In a scratch copy of the `"index"` case, a `:start`
hook on the rescued attempt (`%{step: :index, attempt: 2}`) takes a row lock
(`SELECT ... FROM oban_jobs WHERE state = 'executing' AND attempt = 2 FOR
UPDATE`) in a separate transaction. That holds Oban's completion write.
Results:
- When the document reads `:indexed`, the rows are `[1, "completed", .../prepare/1, 1]`,
  `[2, "completed", .../embed/0/2, 1]`, `[3, "completed", .../embed/1/3, 1]`
  and `[4, "executing", .../index/4, 2]`. Today's assertion is false. These
  are the rows of #1327's natural failure.
- After the lock is released, polling `Harness.jobs/1` sees
  `[4, "completed", .../index/4, 2]`.

**The sweep**

Every assertion on a job row's state outside the restart module is in a module whose `env/2` does not run the queue. Those modules move jobs only with `Harness.drain/1` or `Harness.drain_once/1`, for example `knowledge_ingest_lifecycle_test.exs` lines 86, 295, 332 and 341-373 and `knowledge_ingest_test.exs` lines 203-256, 342-386, 483-544 and 846.

`Oban.drain_queue/2` runs each job in the test process and records its final
state before it returns, so those assertions cannot race.
- Only the restart module runs a live queue (`env(ctx, run: true)`, lines 85
  and 108).
- Its other tests read no job row after a document state: "6 the same kill during an in-flight provider call ends `:embedding_unknown`" asserts none after `settled/4`, and "6 a fresh VM decodes ..." does not run the queue. The checks of `executing` at lines 50 and 135 follow the kill, the state the dead instance leaves.

So line 102 is the one assertion in scope.

## The change

1. In the restart test module, replace the single read at lines 101-103 with
   a wait.
   - It polls `Harness.jobs(env)` with `Harness.poll/2` and the module's
     existing bound of 1,200 tries, until a row is `completed` at attempt 2.
   - It adds no `Process.sleep` and no longer bound.
   - When the bound runs out, the test fails with a message that carries the
     case name and `Harness.jobs(env)` at that moment, so the row's state is
     named. Today's `rows.()` text is that message. Rescue `Harness.poll/2`'s
     `"poll timeout"` and assert `false` with that message, or use an
     equivalent local wait that returns `false` at the bound.
   - The bound is at least 30 s: 1,200 tries, each a query and a 25 ms sleep. In a passing run the wait ends within the Oban completion write. In control 2 it adds its full bound to the `"index"` case only, and the test stays well inside the 120 s ExUnit limit (`test/test_helper.exs`).
2. The other three assertions of the case are unchanged: `:indexed`, the
   stored version `[1]`, and no staged chunks. They read state that the step
   wrote before it returned.
3. A short comment at the wait says why: the document becomes `:indexed`
   inside the rescued attempt, and Oban completes the row after the worker
   returns.

Paths: `pieces/assembly/knowledge-ingest/test/elzoo/knowledge_ingest_restart_test.exs`.

## Acceptance

1. **`rescued_job_completes`**: test 6 passes in all three cases, `"prepare"`,
   `"between"` and `"index"`. Negative control, a temporary edit that is
   reverted: in the `"index"` case, a `:start` hook on
   `%{step: :index, attempt: 2}` holds the rescued job's row lock as above, and
   releases it after `settled/4` returns.
   - Run A: today's single read, placed after `settled/4` and before the lock is released, fails with the rows showing `[_, "executing", _, 2]`.
   - Run B: the new wait alone, with the same hook, passes after the release.

   Record both runs.
2. **`wait_names_the_row`**: negative control, a temporary edit that is
   reverted: the same lock is never released, which removes the completion
   (release it in `on_exit`). The new wait fails at its bound of 1,200 tries,
   about 30 s. Its message names the case and shows the rescued row
   `[_, "executing", _, 2]`. Record it.
3. **`no_load_regression`**: run `mix test
   pieces/assembly/knowledge-ingest/test/elzoo/knowledge_ingest_restart_test.exs:<line of test 6> --repeat-until-failure 30`
   on the worker's own services (`scripts/worker-services.py`) and under the host's CPU-slot rule if the host has one. It exits 0; record the run with the host's load average.
   Every test of the Piece passes: `mix test pieces/assembly/knowledge-ingest/test`
   exits 0.
4. **Evidence and review.**
   - The hosted `check-piece` run on the exact head is the small-gate evidence
     (AGENTS.md section 5). Record `Local gate: hosted check-piece <run ID>`,
     with `mix test pieces/assembly/knowledge-ingest/test` and
     `git diff --check` run locally and their exit codes.
   - `assembly/knowledge-ingest` holds durable state and runs external effects
     through Oban jobs, which are weights listed in section 5. So it gets the
     full independent review of section 6, and the automated review pass or
     its authorized replacement, before the merge queue.

### Not in scope

- Any change of `lib/`, of the README Contract, of Oban, or of the Lifeline
  configuration that ELZ-499 set.
- The tests that drain the queue (listed above).
- The other restart test.
