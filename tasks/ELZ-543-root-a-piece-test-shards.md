# ELZ-543 — CI: the root-a part runs as shards of the Piece test directories in parallel jobs, each with a budget warning at half its job limit, and every root test still runs exactly once

- Dependencies: ELZ-542, ELZ-556, ELZ-463, ELZ-495

Follows up #1303: its "Suggested fix" names `check-root` (root-a) as the second critical path of main's
push check.

The order with the open tasks that touch the same paths:
- **ELZ-542** (#1308) comes first. It adds the variable-count matrix for one part
  (`check-aggregate`), the plan job's shard output, the readers in the queue and the skip decision, and
  the guard pins. This task adds the second sharded part. It turns that one-part reading into a reading
  of sharded parts by name, now that there are two real uses.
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

This task merges after ELZ-542, ELZ-463 and ELZ-495, which change the same files. It only shortens main's wall time, so it does not hold back ELZ-463's warnings repair or ELZ-495's fork refusal.

## Outcome and scope

A change of shared paths: CI workflow, merge queue, skip decision, workflow guard, check selection, the
`mix check` task, root tests and the CI guide. It is never docs-only. It takes the full hosted check and
the full/affected local gate of `AGENTS.md` sections 1 and 5 for CI, workflow and queue changes. No
Piece, index row or Piece Contract changes.

Facts checked on `main` at `4341dfbe`, before ELZ-542, ELZ-463 and ELZ-495.
Confirm each when you start, after all three have merged; their line numbers will have moved. If one
differs in substance, stop and ask.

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
  - `scripts/check-ci-runners.py:39-40,164,288,300-346` (the job, its part, its cache-save steps);
  - `scripts/merge-queue.py:59-71,437,952` and `scripts/ci-skip-decision.py:56-62`, as
    ELZ-542 leaves them;
  - their tests;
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
- **One rule, generalised.** ELZ-542's rule (a `heavy` list with a shard each,
  then the rest dealt round-robin over `ceil(count / shard_size)` shards of the sorted IDs) becomes one
  function for both parts: `Elzoo.CheckSelection.piece_shards(ids, shard_size, heavy)`, with the same
  rule in `scripts/aggregate-shards.py`.
- **The constants.** Its data file gets a second pair of constants for root-a: `root_shard_size`, start
  60, and `root_heavy`, start `["assembly/checked-command"]`. The Python and Elixir cross-check covers
  both parts.
- **Root-a's IDs** are the Piece directories that have test files outside `@root_b_tests` (`pieces/<family>/<name>`,
  found on disk), not the ready IDs. That is 153 at `4341dfbe`. It gives `K = 1 + ceil(152 / 60) = 4`
  shards.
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
  - **The queue and the skip decision** ignore the warning line.

  The heavy shard of `assembly/checked-command` may print the warning (#1302). That does not stop this
  task. It stops only if that shard's hosted `root_suite` passes 1,800 s (75 % of the job limit) on any
  runner of the hosted run. Then report the time on #1303 and wait for the #1302 decision.
- **Where the warning surfaces.** The same two places as the aggregate shards' warning:
  - **A job annotation:** `::warning title=Root-a shard over budget::<the line>`, printed at the start
    of a line;
  - **A line in the run summary:** appended to the file named by `GITHUB_STEP_SUMMARY` when it is set.

  `scripts/merge-queue.py` copies every `ELZOO ROOT A SHARD OVER BUDGET` line of the evidence run into
  its own output, and never refuses on one.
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
- **`check-root` becomes a matrix job.** It keeps its steps and services, and gets:
  - `strategy: { fail-fast: false, matrix: { shard: ${{ fromJSON(needs.check-plan.outputs.root_shards) }} } }`;
  - `name: check-root (${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }})`;
  - `timeout-minutes: 40`;
  - `run: sh scripts/run-ci-check.sh --part root-a --shard ${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }}`.
- **The caches.** The two cache-save steps add `matrix.shard == 1` to their conditions, so one shard
  stays the only writer.
- **`check-hosted`** keeps its name, `needs` and steps. `needs.check-root.result` is `success` only when
  every shard passed.

**5. Evidence readers and guards.**
- **The readers.** `scripts/merge-queue.py` and `scripts/ci-skip-decision.py` replace the one sharded
  part by a table of sharded parts: job base name, plan line and marker prefix, for `check-aggregate`
  and `check-root`. Each part needs:
  - job names `<base> (I/K)` for `I` in `1..K`, once each;
  - `K` equal to its plan line;
  - one marker per shard.

  Each shard job prints exactly one marker, its own: `ELZOO ROOT A SHARD PASSED I/K dirs=<sha256 of its sorted Piece directories joined by newlines>`, and no other shard's or part's marker. The aggregate shards keep their `ids=` digest.

  The skipped matrix job keeps the name recorded by ELZ-542.
- **The queue computes the shards itself, for both parts.** `scripts/merge-queue.py` and
  `scripts/ci-skip-decision.py` run their own copy of the partition (`scripts/aggregate-shards.py` from
  the queue's checkout of `main`, not the run's; in the skip decision, `main`'s copy is read with `git show origin/main:scripts/aggregate-shards.py`). For root-a, its root-a part runs over the head's Piece
  directories that have test files, read with `git ls-tree -r --name-only <head> pieces`, and the head's
  data file, read with `git show <head>:<path>`. They compute `K` and, for each `I`, the digest of shard `I`'s sorted IDs (aggregate) or sorted Piece directories (root-a), for both parts.
  - A run is no evidence unless its plan line gives that `K` and each shard job's marker gives that digest.
  - A pull request that changes the partition rule itself is checked against `main`'s rule. So its merge
    needs the rule change reviewed first: the queue refuses it until `main` carries the new rule.
- **The workflow guard.** `scripts/check-ci-runners.py` pins:
  - the matrix job;
  - `fail-fast: false`;
  - `timeout-minutes: 40`;
  - the shard-1 condition on both cache-save steps;
  - the plan output.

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
  - A full run then starts 13 jobs at once: 4 root-a shards, root-b, 5 aggregate shards, consumers-db,
    consumers and the plan job before them.
  - A push run of `main` and a pull-request full run together pass the free plan's 20-job limit. The
    later jobs wait for runners, which lengthens that run by up to one shard job's time. Nothing fails.
  - The constants trade jobs for time. Record the observed queueing in the guide.
  - Runner minutes rise, because each shard repeats setup and loading; hosted minutes are free for a
    public repository.

Paths:
- `lib/elzoo/check_selection.ex`, `lib/mix/tasks/check.ex`, `test/check_selection_test.exs`,
  `test/export_test.exs`;
- ELZ-542's data file (`test/support/aggregate_shards.json`) and `scripts/aggregate-shards.py`,
  `scripts/test-aggregate-shards.py`;
- `.github/workflows/symbolic-check.yml`, `scripts/check-ci-runners.py`, `scripts/test-ci-runners.py`,
  `scripts/merge-queue.py`, `scripts/test-merge-queue.py`, `scripts/ci-skip-decision.py`,
  `scripts/test-ci-skip.py`;
- `docs/development/10-symbolic-ci.md`, and `docs/development/13-coordinator.md` (the warning rule
  extended to root-a).

New external dependencies: none. Repository settings: none (branch protection is unchanged).

## Acceptance

1. **Partition.**
   - `test/check_selection_test.exs`: every Piece directory with a root-a test file is in exactly one
     root-a shard, the shards are disjoint, each `root_heavy` directory is alone, `K` follows the rule
     for 0, 1, 60, 61 and 153 directories, and a `root_heavy` entry that is no Piece directory raises.
   - The Python and Elixir cross-check passes for both parts.
2. **Negative control: a Piece test file in no shard fails.** In a temporary edit, recorded and
   reverted, make the root-a shard filter of the last shard drop one Piece directory. The extended
   ELZ-129 partition test then fails and names that file.
3. **Negative control: a shard over its budget warns and still passes.** In a temporary edit, recorded
   and reverted, set the budget to 1 % of the job limit. Then `mix check --part root-a --shard <I>/<K>`
   for a small shard, run with `GITHUB_STEP_SUMMARY` set to a scratch file:
   - prints the budget warning line (shard, time, budget, directories, the two cures) and still passes;
   - prints the `::warning title=Root-a shard over budget::` line at the start of a line;
   - appends the warning line to the scratch summary file.

   Use one database slot, and run it once. The hard bound is the job's `timeout-minutes: 40`. The
   workflow guard pins it; no local control is needed for it. With the edit on a scratch commit of the
   branch, one hosted run shows the annotation and the summary line. Record that run's number, and revert
   the commit before the review.
4. **Negative control: a count mismatch.** `mix check --part root-a --shard 1/<K+1>` and
   `mix check --part root-a` without `--shard` refuse before any stage.
5. **The Ash spike runs once.** In the hosted run, the `ash_spike` stage appears in shard 1's log only.
6. **Guards.**
   - `python3 scripts/test-ci-runners.py`, `python3 scripts/test-merge-queue.py` and
     `python3 scripts/test-ci-skip.py` pass, with new cases. For each sharded part, the queue and the skip
     decision refuse a missing, extra or duplicated shard job, a `K` that differs from that part's plan
     line, or a missing marker, and they accept the complete unit of both parts.
   - Negative controls, each recorded and reverted, after each of which
     `python3 scripts/check-ci-runners.py` exits 1:
     - remove `matrix.shard == 1` from one cache-save step;
     - remove `fail-fast: false` from `check-root`.
   - Negative control, recorded and reverted: in a scratch head, change the root-a rule in both
     `scripts/aggregate-shards.py` and `piece_shards/3` so that one Piece directory moves from shard 2 to no shard while `K` stays the same.
     The run's own checks agree, and the queue refuses the run with "root-a shard 2 differs from the
     queue's partition". A second edit that moves one Piece directory between two shards, keeping `K`, is refused the same way.
   - `scripts/test-merge-queue.py` has a case in which the evidence run holds a root-a budget warning
     line. The queue prints the line and accepts the run.
   - `python3 scripts/test-worker-services.py` passes. It still finds the `check-root:` block's
     PostgreSQL image.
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
9. **After the merge.** The coordinator records the first push run on `main` with its shard times and
   its wall time on #1303.

Limits (write them in the pull request):
- Async tests in different root-a shards no longer run at the same time in one VM.
- The partition balances by count and the `root_heavy` list, not by measured time. The budget warning and
  the printed slowest modules show a new imbalance.
- After this task and ELZ-542, no single VM runs every Piece's tests: the aggregate shards run each Piece's tests in its shard's closure, and the root-a shards run them in the root project, split across VMs. Interference between Pieces' tests through the merged install configuration or shared application state is no longer checked. The whole-catalogue test still compiles and starts every ready Piece together, without tests.
- Two full runs at once can wait for runners on the free plan's 20-job limit.

## One pull request or two

The two tasks change the same files in the same way: the selection, `mix check`, the workflow matrix,
the plan output, the queue and skip readers, the workflow guard and the CI guide. One pull request would
build the sharded-part mechanism once, with two real uses from the start. Nothing in `AGENTS.md` forbids
that: a task is one branch and one pull request, and the rule against folding applies to an unrelated
defect, not to the same mechanism.

They stay two tasks, with ELZ-463, ELZ-469 and ELZ-495 between them, for two reasons:
- **Main is red now.** ELZ-542 is the repair of #1303's red runs, a hard limit that fails on
  slow runners. Root-a has no limit near; it costs wall time only. Folding root-a in would make the
  repair larger, and its review and hosted evidence longer, while main keeps failing.
- **No hook without a use.** ELZ-542 alone has one sharded part. Making its readers generic
  for a second part that does not exist yet would be a hook for a planned entry, which `AGENTS.md`
  section 4 forbids. This task does that generalisation, now that it has its second use.

The cost of two tasks is a second edit of the same reader and guard code, and one more review.
