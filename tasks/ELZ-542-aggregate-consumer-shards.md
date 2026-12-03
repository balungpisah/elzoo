# ELZ-542 — CI: the aggregate consumer runs as shards of the ready Pieces in parallel jobs, each with a budget warning at half its limit, and the whole catalogue still compiles in one consumer

- Dependencies: none

Closes #1303.

Order with the open tasks that touch the same paths:
- **ELZ-463** (#1142, draft pull request #1295; its text is being amended for #1302) also changes
  `test/export_test.exs`, `test/support/cure_consumer_case_test_helper.exs`,
  `lib/elzoo/check_selection.ex`, `lib/mix/tasks/check.ex`, `test/check_selection_test.exs` and
  `docs/development/10-symbolic-ci.md`.
- **ELZ-495** (#1175) also changes `.github/workflows/symbolic-check.yml`, `scripts/check-ci-runners.py`,
  `scripts/test-ci-runners.py`, `scripts/merge-queue.py`, `scripts/test-merge-queue.py` and
  `docs/development/10-symbolic-ci.md`.
- **ELZ-469** (#1148) shares no path with this task.

This task merges first, because main is red on a slow runner without it. The order is: this task, then
ELZ-463, ELZ-469 and ELZ-495, then ELZ-543. The coordinator publishes the
amendments of ELZ-463 and ELZ-495 with this task. They add this task to their `- Dependencies:` lines
(ELZ-495 already follows ELZ-463). ELZ-463 then merges `main` and moves its own edits onto the sharded
code.

## Outcome and scope

A change of shared paths: CI workflow, merge queue, skip decision, workflow guard, root harness, check
selection and the CI guide. It is never docs-only. It takes the full hosted check and the full/affected
local gate of `AGENTS.md` sections 1 and 5 for CI, workflow and queue changes. No Piece, index row or
Piece Contract changes.

Facts checked on `main` at `4341dfbe`. Confirm each when you start. If one differs, stop and ask.

- **The aggregate test.** `test/export_test.exs:164-178`:
  - `@tag timeout: 2_700_000` and `@tag :aggregate_consumer`;
  - `assert_cure_consumer(ctx, ids, inner_timeout: 300_000)` over all 153 ready IDs;
  - the comment at `:150-161` records the earlier limit raises (ELZ-253, ELZ-343) and calls splitting "a
    separate decision".
- **The consumer steps.** `test/support/cure_consumer_case_test_helper.exs:137-470`:
  - plan and write of all IDs;
  - consumer `mix.exs`;
  - one inner `mix test` over every copied test file (`run_consumer_suite!/5`, `:478-505`);
  - the install-configuration check;
  - the runtime VM.

  `only_tests_of:` takes one ID (`own_test_files!/2`). The inner output is printed only on failure.
- **The part and the job.**
  - `lib/elzoo/check_selection.ex:14` lists the parts; `:368` holds
    `part_filters("aggregate") == %{include: ["aggregate_consumer"], exclude: []}`; `:437` holds the
    marker `ELZOO AGGREGATE CONSUMER PASSED`.
  - `lib/mix/tasks/check.ex:19-43` parses `--part`.
  - `.github/workflows/symbolic-check.yml:345-455` is the job `check-aggregate`
    (`timeout-minutes: 120`, `run-ci-check.sh --part aggregate`). `check-hosted` (`:876-950`) needs it
    and tests `$AGGREGATE`.
- **What pins the job.**
  - `scripts/check-ci-runners.py:39-40,164,288,300-346,369`;
  - `scripts/merge-queue.py:59-71` (`SPLIT_WORK_PARTS`, the fixed eight-job unit), `:437`, `:952`;
  - `scripts/ci-skip-decision.py:56-62`;
  - `scripts/test-ci-runners.py`, `scripts/test-merge-queue.py:54` and `scripts/test-ci-skip.py:106`;
  - `test/export_test.exs` (the ELZ-129 partition test: one aggregate test, `per_part.("aggregate")` of
    length 1) and `test/check_selection_test.exs:327-379`.
- **Branch protection** requires `check-hosted` and `gleam-hosted` only (read 2026-12-03). The
  classifier `scripts/ci-change-class.py` names no job.
- **Hosted timings** (#1303):
  - green `consumer_mix_test` 1,869–2,230 s on fast runners and 2,205–2,656 s on slow runners
    (`mix setup` 59–72 s), with 153 ready Pieces;
  - push run 47034706511 attempt 1 timed out at 2,700.4 s;
  - in run 46921189360 attempt 1 the inner run took 2,274.6 s for 4,577 tests, 2,118.8 s of them
    synchronous, plus about 77 s of consumer compile and load;
  - root test loading before the test starts takes 95–143 s, job setup about 3–4 minutes;
  - `assembly/checked-command` alone needs 640–980 s in its own consumer on a developer host (#1302).
- **Limits.**
  - The organisation is on GitHub's free plan, so at most 20 hosted jobs run at the same time.
  - A hosted job may run 6 hours.

## The change

**1. Partition (one rule, two readers).**
- **The constants.** A new data file `test/support/aggregate_shards.json` holds two values:
  - `shard_size`: start at 40;
  - `heavy`: a sorted list of ready IDs that each get a shard of their own; start with
    `["assembly/checked-command"]`.
- **The rule.** `Elzoo.CheckSelection.aggregate_shards(registry)` returns the shards as a list of sorted
  ID lists, from the ready IDs sorted by ID:
  - first one shard for each `heavy` ID, in list order;
  - then the other IDs dealt round-robin over `ceil(count / shard_size)` shards (the ID at sorted
    index `i` goes to shard `i rem n`).
  - The shard count is `K = length(heavy) + n`. A `heavy` ID that is not ready raises. So do a duplicate `heavy` entry and a `shard_size` that is not a positive integer.
- **The second reader.** A new `scripts/aggregate-shards.py` applies the same rule to
  `registry/catalogue.json` and prints `K` and the matrix list `[1, ..., K]`. The plan job uses it. A root
  test runs it and asserts that its partition equals the Elixir one, ID for ID.

**2. Shard tests (`test/export_test.exs`).**
- **The aggregate test is replaced.** One test per shard, generated at compile time from the loaded
  Registry, the way the `new_piece_consumer` tests are generated. Each has:
  - `@tag aggregate_shard: i` and `@tag timeout: 1_800_000`;
  - the name `"aggregate shard #{i} of #{k} compiles and runs outside Elzoo with only upstream code paths"`.
- **What a shard runs.** It runs `assert_cure_consumer(ctx, ids_of_shard, only_tests_of: ids_of_shard,
  inner_timeout: 300_000)`:
  - `only_tests_of` takes a list, so the closure of the shard is copied and compiled, and only the test
    files of the shard's own IDs run;
  - the inner run adds `--slowest-modules 20`, and its summary lines are printed on success too, which
    is observation for re-balancing.

  A Piece test that calls a module outside its own closure, which the aggregate hid because the module was present, can fail in its shard. That is a defect of that Piece (as ELZ-460 to ELZ-462 were): report it as its own task, and do not move the Piece to another shard to hide it.
- **The budget warning.** After the consumer passes, a shard whose `total` time is over 50 % of its limit (900 s of 1,800,000 ms) prints `ELZOO AGGREGATE SHARD OVER BUDGET I/K: <s> s > 900 s` and its IDs with their slowest modules, and the two cures: raise `shard_size` or add the ID to `heavy`. It does not fail the test: the runner classes differ by up to 1.45×, so a hard guard there would fail `main` by runner speed. The test's own limit, 1,800,000 ms (2× the budget), is the only hard bound, and it is never raised to pass. The queue and the skip decision ignore the warning line. The coordinator records every warning on #1303 and makes the constant change (`shard_size` or `heavy`) as a task.

  The heavy shard of `assembly/checked-command` may print the warning (640–980 s in a consumer of its own on a developer host, #1302). That does not stop this task: it stops only if that shard's hosted `total` passes 1,350 s (75 % of the limit) on any runner of the hosted run. Then report the time on #1303 and wait for the #1302 decision.
- **Where the warning surfaces.** A warning that nobody reads is no guard, so the same check writes it to
  two places:
  - **A job annotation.** It prints the line as a GitHub workflow command,
    `::warning title=Aggregate shard over budget::<the line>`, at the start of a line. GitHub shows it as
    an annotation on the run page and in the pull request's checks.
  - **A line in the run summary.** When `GITHUB_STEP_SUMMARY` is set, it appends the line to that file,
    so it appears in the run's summary.

  `scripts/merge-queue.py` copies every `ELZOO AGGREGATE SHARD OVER BUDGET` line of the evidence run
  into its own output, before its merge line. It never refuses on one.
- **What turns the warning into action.** This is the coordinator's rule, written in the coordinator
  guide (part 6).
  - The coordinator reads the run summary of every push run of `main` that it waits for, and the queue's
    output of every merge.
  - For each warning, it comments on #1303 with the line, the run, the shard and the runner class
    (`mix setup` seconds).
  - It opens a follow-up issue, `CI: aggregate shard <I> over budget`, and publishes the constant change
    (`shard_size` or `heavy`, with the printed slowest modules as the evidence) as a task in two cases:
    when a shard warns on a fast runner, or when the same shard warns twice within seven days on any
    runner.
  - A warning never blocks a merge. The test limit stays the hard bound.
- **The whole-catalogue test.** It is tagged `aggregate_whole` and runs in shard 1's job (see part 4):
  - it plans and writes every ready ID into one consumer;
  - it compiles that consumer with `mix compile --warnings-as-errors` in the isolated VM, with the same
    injected upstream code paths;
  - it runs the install-configuration check and the runtime VM (the application starts, with no compiler
    on the path);
  - it runs no inner test files, and has a limit of 600,000 ms.

  It keeps what only one consumer of all Pieces shows. The copies of every ready Piece compile together
  outside Elzoo with only upstream code paths. The merged install configuration of all Pieces applies.
  The consumer application, with every Piece's applications, starts without the compiler and without
  Elzoo. Duplicate module names are already refused by the root compile, and target or setting conflicts
  by the plan-only test.
  Running every Piece's tests in one VM is not a Contract claim, because a consumer copies a closure. Until the root-a sharding task, the root parts run all Piece tests in one VM, under the root configuration. The existing plan-only test "every ready Piece plans
  into one destination" stays as it is.

**3. Selection and `mix check`.**
- **The part takes a shard.** `mix check --part aggregate --shard I/K` includes `aggregate_shard:I`, and
  for `I == 1` also `aggregate_whole`. It refuses, before any stage, a missing `--shard`, a value outside
  `1..K`, and a `K` that differs from the Elixir partition's count. The last refusal gives the message
  `aggregate shard count mismatch: plan K=<k>, registry K=<k'>`.
- **The success marker** becomes `ELZOO AGGREGATE SHARD PASSED I/K ids=<digest>` (part 5).
- **Other modes.** Full mode (`mix check`) and affected mode with the aggregate selected include every
  shard tag and `aggregate_whole`, so they run in sequence there. Piece mode keeps excluding all of them.
- **What else follows.** Update:
  - the report and LIMIT lines;
  - the moduledoc of `lib/mix/tasks/check.ex`;
  - the ELZ-129 partition test (the aggregate part is the union of the shards plus the whole test, and
    every loaded test still belongs to exactly one part);
  - the consumer-module count assertions;
  - `test/check_selection_test.exs`;
  - `part_filters("root-a")` and `part_filters("root-b")` exclude the tags `aggregate_shard` and `aggregate_whole` in place of `aggregate_consumer`.

**4. Workflow (`.github/workflows/symbolic-check.yml`).**
- **The plan job** gets a step that runs `python3 scripts/aggregate-shards.py github` and writes the
  outputs `aggregate_shards` (a JSON list) and `aggregate_count`. It prints
  `ELZOO AGGREGATE PLAN: shards=<K>`. It runs for every event, so the matrix is never empty, even in a
  docs-only or Piece run where the work jobs are skipped.
- **`check-aggregate` becomes a matrix job.** It keeps its steps and services, and gets:
  - `strategy: { fail-fast: false, matrix: { shard: ${{ fromJSON(needs.check-plan.outputs.aggregate_shards) }} } }`;
  - `name: check-aggregate (${{ matrix.shard }}/${{ needs.check-plan.outputs.aggregate_count }})`;
  - `timeout-minutes: 60`;
  - `run: sh scripts/run-ci-check.sh --part aggregate --shard ${{ matrix.shard }}/${{ needs.check-plan.outputs.aggregate_count }}`.
- **`check-hosted`** keeps its name, `needs` and steps. `needs.check-aggregate.result` is the matrix's
  combined result: `success` only when every shard passed. The workflow guard pins the new lines, the
  matrix expression and `fail-fast: false`.

**5. Evidence readers.** `scripts/merge-queue.py` and `scripts/ci-skip-decision.py` accept the split unit
with a variable aggregate:
- **The names.** The job names are `check-aggregate (I/K)` for `I` in `1..K`, once each, with `K` equal
  to the plan job's `ELZOO AGGREGATE PLAN: shards=<K>` line.
- **The markers.** Each shard job prints exactly one marker, its own: `ELZOO AGGREGATE SHARD PASSED I/K ids=<sha256 of its sorted IDs joined by newlines>`, and no other shard's or part's marker.
- **The rest** of the unit is as today. A missing, extra or duplicated shard, a `K` that differs between
  plan and shards, or a missing marker is no evidence. A full run needs every shard job, run and successful; a
  docs-only, Piece or spike run needs the one unexpanded matrix job, skipped, and no expanded shard job. The plan
  line gives `K` exactly once, in every shape. The retired marker `ELZOO AGGREGATE CONSUMER PASSED` is refused with
  the other part markers. The legacy six-job unit is evidence only for a head without
  `test/support/aggregate_shards.json`.
- **The queue computes the shards itself.** `scripts/merge-queue.py` and `scripts/ci-skip-decision.py` run their own copy of the partition (`scripts/aggregate-shards.py`: the merge queue reads it from its checkout of `main`, not the run's; the skip decision reads it from the push merge's first parent, `git show <first parent>:scripts/aggregate-shards.py`) over the head's `registry/catalogue.json` and `test/support/aggregate_shards.json` (read with `git show <head>:<path>`). They compute `K` and, for each `I`, the digest of shard `I`'s sorted IDs. A run is no evidence unless its plan line gives that `K` and each shard job's marker gives that digest. A pull request that changes the partition rule itself is checked against `main`'s rule, so its merge needs the rule change reviewed first: the queue refuses it until `main` carries the new rule. The first parent is `main` before the merge: in a push run `origin/main` already holds the merged pull request, whose own rule must not judge it. A first parent without that script means the full check.
- **The skipped shape.** Record from real runs the job name GitHub gives the skipped matrix job (Piece,
  spike and docs-only runs), and accept exactly that.
- **The guards.** `scripts/check-ci-runners.py` pins the matrix job.

**6. Documents.** `docs/development/10-symbolic-ci.md`:
- the job table;
- an "Aggregate shards" section: the rule, the constants, the budget warning and where it surfaces,
  the coordinator's rule for it, the queue's own count of shards, and the whole-catalogue test and what
  it keeps;
- the job count of a full run, the measured shard times of this task's hosted run, and main's push wall
  time.

`docs/development/13-coordinator.md`: the coordinator's rule for budget warnings (part 2), in the step
where it waits for main's push run and reads the queue's output.

Replace the growth comment in `test/export_test.exs` by a pointer to that section.

**Expected time** (an estimate; the hosted run of the pull request is the evidence):
- With `K = 5` (one heavy shard plus four of 38 IDs), a normal shard's inner run is 1/4 of about
  1,300–2,000 s. Adding compile and load, a shard test takes about 6–10 minutes and a shard job about
  12–16 minutes. The heavy shard takes about 15–20 minutes.
- At 40 more ready Pieces, `K` grows by one by itself.
- Main's push check is then set by `check-root` (root-a, 31–47 minutes, which runs the same Piece tests in
  the root): a median of about 39 instead of 45.8 minutes. Sharding root-a's Piece tests by the same
  partition is ELZ-543, which merges after ELZ-495.
- A full run starts 4 more jobs than today (about 11 at once). With a concurrent full pull-request run,
  jobs can queue at the free plan's 20-job limit; they wait, and nothing fails.

Paths:
- new: `test/support/aggregate_shards.json`, `scripts/aggregate-shards.py`,
  `scripts/test-aggregate-shards.py`;
- `test/export_test.exs`, `test/support/cure_consumer_case_test_helper.exs`,
  `lib/elzoo/check_selection.ex`, `lib/mix/tasks/check.ex`, `test/check_selection_test.exs`;
- `.github/workflows/symbolic-check.yml`, `scripts/check-ci-runners.py`, `scripts/test-ci-runners.py`,
  `scripts/merge-queue.py`, `scripts/test-merge-queue.py`, `scripts/ci-skip-decision.py`,
  `scripts/test-ci-skip.py`, `scripts/test-ci-change-class.py` (one reviewed entry in its documentation
  guard, for the synthetic guide that the new export tests write in their temporary source root);
- `docs/development/10-symbolic-ci.md`, `docs/development/13-coordinator.md`.

New external dependencies: none. Repository settings: none (branch protection is unchanged).

## Acceptance

1. **Partition.**
   - `test/check_selection_test.exs`: every ready ID is in exactly one shard, the shards are disjoint,
     each `heavy` ID is alone in its shard, `K` follows the rule for 0, 1, 40, 41 and 153 non-heavy IDs,
     and a non-ready `heavy` ID, a duplicate `heavy` entry and a `shard_size` of 0 or less each raise.
   - `python3 scripts/test-aggregate-shards.py` passes.
   - The root test that compares the Python and Elixir partitions passes.
2. **Negative control: a Piece missing from every shard fails.** In a temporary edit, recorded and
   reverted, make `aggregate_shards/1` drop the last ID of the last shard. Both of these fail and name the
   ID:
   - the partition test in `test/check_selection_test.exs`;
   - the Python and Elixir comparison.
3. **Negative control: a shard over its budget warns, and only the limit fails.** In a temporary edit,
   recorded and reverted, set the budget to 1 % of the limit. Then
   `mix test test/export_test.exs --only aggregate_shard:<a small shard>`, run with `GITHUB_STEP_SUMMARY`
   set to a scratch file:
   - prints the budget warning line (shard, time, budget, IDs, the two cures) and still passes;
   - prints the `::warning title=Aggregate shard over budget::` line at the start of a line;
   - appends the warning line to the scratch summary file.

   A second temporary edit that sets the test's limit to 1 % fails the test with ExUnit's timeout. Record
   both. With the first edit on a scratch commit of the branch, one hosted run shows the annotation on the
   run page and the line in the run summary. Record that run's number, and revert the commit before the
   review.
4. **Negative control: a count mismatch.** `mix check --part aggregate --shard 1/<K+1>` refuses with the
   mismatch message before any stage. `--part aggregate` without `--shard` refuses too.
5. **The whole-catalogue test passes.** Negative control, recorded and reverted. It controls what only this
   test shows: the copies of all ready Pieces compile together outside Elzoo. Choose two ready Pieces `A`
   and `B`, at the base you build on, such that:
   - `scripts/aggregate-shards.py list` puts them in different shards;
   - neither is in the closure of the other's shard;
   - no ready Piece depends on either.

   At `dedf4313`, `A` = `delivery/debounce` (shard 2, `Elzoo.Debounce`) and `B` = `delivery/rate-limit`
   (shard 4, `Elzoo.RateLimit`) meet these conditions; check them again at your base and record the shard
   numbers. In a temporary edit, a module of `A` raises at compile time when
   `Code.ensure_compiled(<module of B>)` returns `{:module, _}` and `Code.ensure_compiled(Elzoo.Registry)`
   does not. `Elzoo.Registry` exists only in the root project, which compiles every Piece with it, so the
   root compile is unaffected. No ready Piece has an application callback, so a raise at the start of `A`
   cannot be built, and the consumer's start runs no Piece code; this control covers the compile half of
   the test.
   - Deterministic in the whole catalogue: the parallel compiler makes `Code.ensure_compiled/1` wait until
     a module of the same project is compiled. Run the whole test three times: each run fails, and the
     record names the whole-catalogue test and the raise.
   - Deterministic in the shards: `B` is in no closure of `A`'s shard, and each consumer is a fresh
     destination with its own `_build` and only the provider applications' ebins injected. With the same
     edit in place, the shards of `A` and of `B` both pass (on the hosted run of that temporary commit).
   A duplicate module name is not a usable control: the root compile already refuses it.
6. **Guards.**
   - `python3 scripts/test-ci-runners.py`, `python3 scripts/test-merge-queue.py` and
     `python3 scripts/test-ci-skip.py` pass, with new cases. The queue and the skip decision refuse a run
     whose shard jobs are missing one `I`, have one extra, have a duplicate, have a `K` that differs from
     the plan line, or lack a marker, and they accept the complete unit.
   - Negative control, recorded and reverted: remove `fail-fast: false` from the workflow; then
     `python3 scripts/check-ci-runners.py` exits 1.
   - Negative control, recorded and reverted: in a scratch head, change the rule in both `scripts/aggregate-shards.py` and `aggregate_shards/1` so that one ID moves from shard 2 to no shard while `K` stays the same. The run's own checks agree, and the queue refuses the run with "aggregate shard 2 differs from the queue's partition". A second edit that moves one ID between two shards, keeping `K`, is refused the same way.
   - `scripts/test-merge-queue.py` has a case in which the evidence run holds a budget warning line. The
     queue prints that line and accepts the run.
7. **Hosted evidence.**
   - The full hosted check on the exact head is green, with all `K` shard jobs. The pull request body
     lists, for each shard: its IDs count, `total` seconds against the 900 s budget, its job minutes, and
     the runner class (`mix setup` seconds).
   - Every shard's `total` is under 75 % of its limit on the runner it ran on. Any budget warning is listed with its runner class. The run's wall time is recorded.
   - One Piece-only or docs-only pull-request run (any open one, or a scratch branch) shows the skipped
     matrix job's name. Its exact text is in the readers and in the guide.
8. **Local gate.** Shared executable paths and CI:
   - the relevant guard tests above;
   - `mix check --affected origin/main` (one database slot; it runs every shard in sequence, about 40
     minutes);
   - `git diff --check`.

   Report the commands and exit codes. Then the review that `AGENTS.md` section 6 requires (a full
   review: CI and queue), and the automated review pass or its authorized replacement, before the merge
   queue.
9. **After the merge.** The coordinator records the first push run on `main` with its shard times in the
   issue. Any budget warning follows the coordinator's rule of part 2: a comment on #1303, and a follow-up
   issue with a constant-change task (`shard_size` or `heavy`), never a limit change.

Limits (write them in the pull request):
- Shards prove each Piece's tests in a consumer of its shard's closure, not in one consumer with every
  other Piece's tests. Every ready Piece is compiled and started together in one consumer only by the
  whole-catalogue test, without inner tests.
- The partition balances by count and the `heavy` list, not by measured time. The budget warning and the
  printed slowest modules are how a new imbalance is found.
- Main's push wall time stays bounded by `check-root` (root-a) until its Piece tests are sharded too.
