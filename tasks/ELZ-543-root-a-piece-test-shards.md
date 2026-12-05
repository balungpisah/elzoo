# ELZ-543 — CI: the root-a part runs as shards of the Piece test directories in parallel jobs, each with a budget warning at half its job limit, and every root test still runs exactly once

- Dependencies: ELZ-542, ELZ-556, ELZ-463, ELZ-495, ELZ-570

Follows up #1303: its "Suggested fix" names `check-root` (root-a) as the second critical path of main's
push check.

The order with the open tasks that touch the same paths:
- **ELZ-542** (#1308) adds the variable-count matrix for `check-aggregate`, the plan job's aggregate shard output, the readers in the queue and the skip decision, and the guard pins.
- **ELZ-570** lands trusted validation and reporting for both fixed and matrix root-a evidence, with the fixed job still active. This task activates the second sharded part.
- **ELZ-463** (#1142) also changes `lib/elzoo/check_selection.ex`, `lib/mix/tasks/check.ex`,
  `test/check_selection_test.exs`, `test/export_test.exs` and `docs/development/10-symbolic-ci.md`.
- **ELZ-495** (#1175) also changes `.github/workflows/symbolic-check.yml`, `scripts/check-ci-runners.py`,
  `scripts/test-ci-runners.py`, `scripts/merge-queue.py`, `scripts/test-merge-queue.py` and
  `docs/development/10-symbolic-ci.md`.
- **ELZ-469** (#1148) shares no path with this task.
- **ELZ-556** (#1358, the aggregate shard 5 constant change) also changes `test/support/aggregate_shards.json`
  (`shard_size` 35 and `assembly/run-engine` in `heavy`) and `docs/development/10-symbolic-ci.md`. It merges
  first. This task keeps its `shard_size` and `heavy` values and adds `root_shard_size` and `root_heavy` beside
  them.

This task merges after its listed dependencies. It shortens main's wall time and follows the warnings repair in ELZ-463 and the fork refusal in ELZ-495.

## Outcome and scope

A change of shared paths: CI workflow and its guard, check selection, the `mix check` task, plan output, root tests and CI guides. It takes the full hosted check and full/affected local gate of `AGENTS.md` sections 1 and 5. No Piece, index row or Piece Contract changes.

Facts checked on `main` at `4341dfbe`, before ELZ-542, ELZ-463 and ELZ-495. Confirm the activation inputs on current `main` after the dependencies have merged. ELZ-570 supplies the updated reader behavior. If another fact differs in substance, stop and ask.

- **What root-a is.** `lib/elzoo/check_selection.ex:17-23,350-355`: root-a is every loaded test file
  except the nine fixed root-b files (`@root_b_tests`), with the `consumer_id` and `aggregate_consumer`
  tags excluded. ExUnit loads all files, and the part excludes the others by absolute `file:` name.
  `lib/mix/tasks/check.ex:66-69` runs the Ash spike stage only for the full check and root-a.
- **Its content.** On `main` there are 39 root test files under `test/` and 237 Piece test files in 153
  Piece directories. Five of those Piece files and four root files are root-b's. Root-a ran 4,743–4,755
  tests (551 excluded) in the push runs below.
- **The job.** `.github/workflows/symbolic-check.yml:107-233` is the job `check-root`
  (`timeout-minutes: 120`, `run-ci-check.sh --part root-a`). It is the only job that saves the dependency
  cache (`Save dependency cache after mix setup`) and the S3 test-server binary. `check-hosted`
  (`:876-950`) needs it and tests `$ROOT`.
- **What pins it.**
  - the workflow job, its part and its cache-save steps in `scripts/check-ci-runners.py`;
  - the fixed and matrix shapes, trusted partition and reporting in the evidence readers and their fixtures from ELZ-570;
  - the ELZ-129 partition test in `test/export_test.exs`;
  - `test/check_selection_test.exs:327-379`;
  - `scripts/worker-services.py:138-147` and `scripts/test-worker-services.py:233` read the `check-root:` job block for its PostgreSQL image: keep the job id `check-root`.
- **Not pinned.** Branch protection requires `check-hosted` and `gleam-hosted` only (read 2026-12-03).
  `scripts/ci-change-class.py` names no job.
- **Hosted timings** of `check-root` on push runs on `main`:

  | Runner class (`mix setup` s) | `Run mix check` s | Job min |
  | --- | --- | --- |
  | fast (48–52) | 1,817–1,969 | 31.9–35.2 |
  | slow (70–75) | 2,591–2,677 | 45.2–46.8 |

  - Inside `mix check`: the Ash spike stage takes 68–98 s.
  - The root suite took 1,860.6 s (194.6 s async, 1,665.9 s sync) in run 47025489346 and 2,549.0 s
    (243.2 s async, 2,305.8 s sync) in run 47019124472.
  - `check-root-b` took 9.6–12.2 min (`Run mix check` 487–618 s) in the same runs.
  - Over 28 push runs root-a took 31.1–46.8 min (median 37.7); main's push check took a median of 45.8
    min.
  - Per-file times are not in the hosted logs. `assembly/checked-command`'s capacity tests are in root-a.
    In a consumer of their own they take 640–980 s on a developer host (#1302).
- **The limits.** The job's 120 minutes and GitHub's 6 hours per job. No single ExUnit limit covers the
  root suite; each test has its own. The organisation is on GitHub's free plan, so at most 20 hosted jobs
  run at the same time.

## The change

**1. Partition.**
- **One rule for both parts.** Generalize the existing Elixir partition as `Elzoo.CheckSelection.piece_shards(ids, shard_size, heavy)` to mirror the shared Python rule landed by ELZ-570 in `scripts/aggregate-shards.py`: one shard per heavy entry in order, then deal the remaining sorted IDs round-robin over `ceil(count / shard_size)` shards.
- **The constants.** Add `root_shard_size`, initially 60, and `root_heavy`, initially `["assembly/checked-command"]`. Cross-check both parts in Python and Elixir.
- **Root-a's IDs.** Discover Piece tests with the same convention as the trusted ELZ-570 rule and Mix: paths under `pieces/` ending in `_test.exs`, excluding paths ending in `test_helper.exs`, paths under any `examples` directory and files in the fixed `@root_b_tests` list. Each `pieces/<family>/<name>` directory with at least one remaining test contributes one ID. The Piece inventory is independent of readiness in the registry.
- **What a shard holds.** Shard `I` holds:
  - the test files of its Piece directories, minus the root-b files;
  - for shard 1 also, every root test file under `test/` outside `@root_b_tests`, and the Ash spike.

**2. Selection and `mix check`.**
- **The part takes a shard.** `mix check --part root-a --shard I/K` runs:
  - the Ash spike only when `I == 1`;
  - the root suite with all files loaded, as today, and every root-a file outside shard `I` excluded by
    its absolute `file:` name, the way root-b excludes;
  - `--slowest-modules 20`, printed as observation for re-balancing.
- **Refusals.** It refuses, before any stage, a missing `--shard`, a value outside `1..K`, and a `K` that
  differs from the partition, with the message `root-a shard count mismatch: plan K=<k>, repository K=<k'>`.
- **The budget warning.** After the root suite, a shard whose `root_suite` stage took more than 50 % of
  the shard job's limit (1,200 s of `timeout-minutes: 40`) prints
  `ELZOO ROOT A SHARD OVER BUDGET I/K: <s> s > 1200 s`. It also prints its Piece directories with their
  slowest modules, and the two cures: lower `root_shard_size` or add a directory to `root_heavy`.
  - **It does not fail the part.** The runner classes differ by up to 1.45×, so a hard guard there would
    fail `main` by runner speed.
  - **The hard bound** is the job's `timeout-minutes: 40`, and it is never raised to pass.
  - **Evidence admission** remains valid with a warning, under the readers landed by ELZ-570.

  The heavy shard of `assembly/checked-command` may print the warning (#1302). That does not stop this
  task. It stops only if that shard's hosted `root_suite` passes 1,800 s (75 % of the job limit) on any
  runner of the hosted run. Then report the time on #1303 and wait for the #1302 decision.
- **Where the warning surfaces.** The same two places as the aggregate shards' warning:
  - **A job annotation:** `::warning title=Root-a shard over budget::<the line>`, printed at the start
    of a line;
  - **A line in the run summary:** appended to the file named by `GITHUB_STEP_SUMMARY` when it is set.

  The queue reports the evidence run's root-a budget warnings through its ELZ-570 reader.
- **What turns the warning into action.** The coordinator's rule of ELZ-542,
  in the coordinator guide, now covers both parts:
  - a comment on #1303 for each warning, with the run, the shard and the runner class;
  - a follow-up issue, `CI: root-a shard <I> over budget`, with a constant-change task
    (`root_shard_size` or `root_heavy`), when a shard warns on a fast runner, or when the same shard
    warns twice within seven days;
  - a warning never blocks a merge.
- **The marker** becomes `ELZOO ROOT A SHARD PASSED I/K dirs=<sha256 of its sorted Piece directories>`.
- **Other modes** do not change: the full check (`mix check`), affected mode, Piece mode and root-b.
  Only `--part root-a` takes shards.
- **What else follows.** Update the report and LIMIT lines, the moduledoc of `lib/mix/tasks/check.ex`,
  and `test/check_selection_test.exs`.

**3. The property kept whole.** The root job proves two things, and both stay:
- **Every test of the full check runs exactly once across the parts.** Extend the ELZ-129 partition test
  in `test/export_test.exs`. The root-a shards and root-b, the aggregate shards and the whole-catalogue
  test, consumers-db and consumers are disjoint, and together they hold every loaded test identity. It
  also checks:
  - that every Piece directory with a root-a test file is in exactly one root-a shard;
  - that the Ash spike stage belongs to shard 1 only.
- **Every Piece's tests pass in the root project.** That means one compiled root with every Piece and
  the root configuration and services. Each shard compiles the whole root, as `check-root` does today,
  and runs its files there.

What a shard does not show: async tests of files in different shards no longer run at the same time in
one VM. That is not a Contract claim, and root-b already runs its files apart.

**4. Workflow (`.github/workflows/symbolic-check.yml`).**
- **The plan job.** Its shard step also writes `root_shards` (a JSON list) and `root_count`, and prints
  `ELZOO ROOT A PLAN: shards=<K>`, for every event.
- **`check-root` becomes a matrix job.** It keeps its services and moves only ELZ-569’s changed Piece own-consumer step to `check-root-b`. It gets:
  - `strategy: { fail-fast: false, matrix: { shard: ${{ fromJSON(needs.check-plan.outputs.root_shards) }} } }`;
  - `name: check-root (${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }})`;
  - `timeout-minutes: 40`;
  - `run: sh scripts/run-ci-check.sh --part root-a --shard ${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }}`.
- **The caches.** The two cache-save steps add `matrix.shard == 1` to their conditions, so one shard
  stays the only writer.
- **Changed Piece own consumers.** Run ELZ-569’s existing step once in `check-root-b` after its root-b check, with the same pull-request and dispatch conditions and validated comparison base. The step remains required for the full hosted check. The existing 120-minute job keeps the previous allowance for copied consumers, while every root-a shard keeps its 40-minute limit. Root-b's Mix selection and services stay as they are.
- **`check-hosted`** keeps its name, `needs` and steps. `needs.check-root.result` is `success` only when
  every shard passed.

**5. Evidence rollout and workflow guard.**
- **Trusted readers on main.** Claim this task after ELZ-570 has landed its partition, readers and synthetic fixtures. The queue loads the partition rule from its clean startup checkout of canonical `main` and uses the canonical main SHA fetched for each candidate, refreshed at the merge recheck, for the shape minimum and fixed-coverage checks. The push-skip decision uses the merge commit's first parent for the rule and those checks. The exact candidate's validated constants select the required job shape within those constraints. In this activation, the new root-a constants require one plan count and the trusted directory digest in each matching matrix job. The existing readers reject mixed shapes, downgrades and digest mismatches. Admit the first matrix run with those readers from the same trusted revisions as subsequent runs.
- **Plan output.** Use the trusted partition already available in `scripts/aggregate-shards.py` to expose the root-a plan outputs and count line specified in section 4. Any revision to the rule that would change the evidence the readers expect must land on `main` before the workflow uses it.
- **The workflow guard.** `scripts/check-ci-runners.py` pins:
  - the matrix job;
  - `fail-fast: false`;
  - `timeout-minutes: 40`;
  - the shard-1 condition on both cache-save steps;
  - the plan output;
  - the changed Piece own-consumer step in `check-root-b`, including its event condition and comparison input. Its guard tests refuse the step's removal or its addition to a root-a shard.

**6. Documents.** `docs/development/10-symbolic-ci.md` gets:
- the job table;
- a "Root-a shards" section: the rule, the constants, the budget warning, where it surfaces and its
  cures, the queue's own count of shards, the cache writer, and what the root job keeps proving;
- the measured shard times of this task's hosted run, the job count of a full run and main's push wall
  time.

**Expected time** (an estimate; the hosted run of the pull request is the evidence):
- **Root-a shards.** A normal root-a shard's suite is about 1/3 of the 1,300–2,000 s left after the
  heavy directory, so 430–670 s, plus about 2–4 minutes of setup and file loading. Shard 1 adds the Ash
  spike and the root files. That gives a job of about 12–17 minutes, and the heavy shard about 13–20.
- **Main's push check after both tasks** is then the largest of:
  - the aggregate heavy shard (about 15–20 min);
  - the root-a heavy shard (about 13–20 min);
  - `check-root-b` (9.6–12.2 min).

  That is about 20 minutes (18–22) against today's median of 45.8, when no other full run competes for
  runners.
- **The cost.**
  - A full run starts the root-a shards, root-b, the aggregate shards, consumers-db and consumers after the plan job. Record the actual root-a and aggregate counts and any runner queueing from the hosted run. The final check runs after the work jobs.
  - A push run of `main` and a pull-request full run together pass the free plan's 20-job limit. The
    later jobs wait for runners, which lengthens that run by up to one shard job's time. Nothing fails.
  - The constants trade jobs for time. Record the observed queueing in the guide.
  - Runner minutes rise, because each shard repeats setup and loading; hosted minutes are free for a
    public repository.

Paths:
- `lib/elzoo/check_selection.ex`, `lib/mix/tasks/check.ex`, `test/check_selection_test.exs`, `test/export_test.exs`;
- ELZ-542's data file (`test/support/aggregate_shards.json`) and `scripts/aggregate-shards.py` and `scripts/test-aggregate-shards.py` for plan outputs and their tests;
- `.github/workflows/symbolic-check.yml`, `scripts/check-ci-runners.py`, `scripts/test-ci-runners.py`, `scripts/test-ci-change-class.py` (add only the exact scoped root-a discovery line to the reviewed documentation-read scan, with its reason);
- `docs/development/10-symbolic-ci.md` and `docs/development/13-coordinator.md` (the warning rule extended to root-a).

New external dependencies: none. Repository settings: none (branch protection is unchanged).

## Acceptance

1. **Partition.**
   - `test/check_selection_test.exs`: every Piece directory with a root-a test file is in exactly one root-a shard, the shards are disjoint, each `root_heavy` directory is alone, `K` follows the rule for 0, 1, 60, 61 and 153 directories, and a `root_heavy` entry that is no Piece directory raises.
   - The Python and Elixir cross-check compares membership and digests for both parts. Its root-a fixtures include a Piece with only an examples test, a Piece with only a fixed root-b test, and a Piece with an ordinary test and an examples test. The first two contribute no shard ID. The third contributes one.
2. **Negative control: a Piece test file in no shard fails.** In a temporary edit, recorded and
   reverted, make the root-a shard filter of the last shard drop one Piece directory. The extended
   ELZ-129 partition test then fails and names that file.
3. **Negative control: a shard over its budget warns and still passes.** In a temporary edit, recorded
   and reverted, set the budget to 1 % of the job limit. Then `mix check --part root-a --shard <I>/<K>`
   for a small shard, run with `GITHUB_STEP_SUMMARY` set to a scratch file:
   - prints the budget warning line (shard, time, budget, directories, the two cures) and still passes;
   - prints the `::warning title=Root-a shard over budget::` line at the start of a line;
   - appends the warning line to the scratch summary file.

   Use one database slot and run the temporary control once. Record its command, exit, warning annotation
   line and summary line, then restore the budget before pushing. The workflow guard pins the 40-minute
   limit. Record any warnings emitted by the exact-head hosted run with the production budget.
4. **Negative control: a count mismatch.** `mix check --part root-a --shard 1/<K+1>` and
   `mix check --part root-a` without `--shard` refuse before any stage.
5. **The Ash spike runs once.** In the hosted run, the `ash_spike` stage appears in shard 1's log only.
6. **Guards.**
   - `python3 scripts/test-aggregate-shards.py` and `python3 scripts/test-ci-runners.py` pass, including cases for the activated plan outputs and workflow. Run the existing ELZ-570 reader suites, `python3 scripts/test-merge-queue.py` and `python3 scripts/test-ci-skip.py`.
   - Negative controls, each recorded and reverted, after each of which
     `python3 scripts/check-ci-runners.py` exits 1:
     - remove `matrix.shard == 1` from one cache-save step;
     - remove `fail-fast: false` from `check-root`.
   - Negative control, recorded and reverted: temporarily edit both producers to move one non-heavy Piece directory between two non-heavy shards. Keep both non-empty and preserve `K` and every test's exactly-once coverage. The local partition and cross-check tests pass. Exercise the queue evidence validator from canonical main with the altered producer count and digest in a synthetic successful run. The queue refuses the changed digest. Record the refused shard and restore both producers before pushing.
   - `python3 scripts/test-worker-services.py` passes. It still finds the `check-root:` block's PostgreSQL image.
7. **Hosted evidence.**
   - The full hosted check on the exact head is green, with all root-a and aggregate shard jobs. The
     pull request body lists, for each root-a shard: its directory count, its `root_suite` seconds
     against the 1,200 s budget, its job minutes and the runner class.
   - Every root-a shard's `root_suite` is under 75 % of its job limit on the runner it ran on. Any budget
     warning is listed with its runner class.
   - It also records the run's wall time, and whether any job waited for a runner.
   - Exactly one root-a shard saved a cache, when a save was due.
8. **Local gate.** Shared executable paths and CI:
   - the relevant guard tests above;
   - `mix check --affected origin/main` (one database slot);
   - `git diff --check`.

   Report the commands and exit codes. Then the review that `AGENTS.md` section 6 requires (a full
   review: CI and queue), and the automated review pass or its authorized replacement, before the merge
   queue.
9. **After the merge.** The coordinator records the first push run on `main` with its shard times and wall time on #1303. The record also gives the observed root-a job name and run ID from a real permitted skipped run under the activated workflow. Check that the unexpanded name matches ELZ-570's fixtures and apply the existing push-evidence eligibility requirements.

Limits (write them in the pull request):
- Async tests in different root-a shards no longer run at the same time in one VM.
- The partition balances by count and the `root_heavy` list, not by measured time. The budget warning and
  the printed slowest modules show a new imbalance.
- After this task and ELZ-542, no single VM runs every Piece's tests: the aggregate shards run each Piece's tests in its shard's closure, and the root-a shards run them in the root project, split across VMs. Interference between Pieces' tests through the merged install configuration or shared application state is no longer checked. The whole-catalogue test still compiles and starts every ready Piece together, without tests.
- Two full runs at once can wait for runners on the free plan's 20-job limit.

## Rollout order

ELZ-542 activated the aggregate matrix. ELZ-570 then lands root-a rule, evidence admission and reporting with the fixed root-a workflow active. ELZ-543 activates the root-a matrix, and the normal queue validates its hosted run with the rule and readers already on current `main`.
