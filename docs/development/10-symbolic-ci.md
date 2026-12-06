# CI on GitHub-hosted runners

Elzoo CI runs on GitHub-hosted runners: every job uses the one label `ubuntu-24.04`, the repository is public (owner
decision 2026-11-09), and GitHub provides the compute, the scheduling and the check reporting. From ELZ-019 to ELZ-066 CI ran on the
owner's own machines; "History" at the end summarises that period. ELZ-069 removed its jobs, its guard rules, the runner
roles and the lane variable. "Hosted CI" below has the job shapes, the flip record, the measured figures and the fallback.

## Current five-part full check (ELZ-129)

The sections below retain measurements of earlier CI layouts. Since ELZ-543, root-a and aggregate both use
matrices. A full run lists seven fixed jobs, the root-a shards and the aggregate shards. With four root-a and
seven aggregate shards, 16 of the 18 listed jobs run. The Piece and spike jobs are skipped.

| Job | Part / work | Success marker |
| --- | --- | --- |
| `check-plan` | Existing guards, roadmap self-test, classification and skip decision; outputs `run`, `piece`, `spike`, `ash`, `aggregate_shards`, `aggregate_count`, `root_shards` and `root_count` | Existing plan markers, spike plan line and one partition count for each matrix |
| `check-root (I/K)` | `root-a --shard I/K`: the shard’s Piece tests outside the fixed root-b files. Shard 1 adds root test files and the Ash spike | `ELZOO ROOT A SHARD PASSED I/K dirs=<digest>` |
| `check-root-b` | `root-b`: the fixed files below. Pull requests and dispatches also run changed Piece own consumers here | `ELZOO ROOT B SUITE PASSED` |
| `check-aggregate (I/K)` | `aggregate --shard I/K` (ELZ-542): a matrix of K jobs, one per aggregate shard; shard 1 also runs the whole-catalogue test | `ELZOO AGGREGATE SHARD PASSED I/K ids=<digest>` |
| `check-consumers-db` | `consumers-db`: the five PostgreSQL per-ID consumers | `ELZOO CONSUMERS DB PASSED` |
| `check-consumers` | `consumers`: the 23 database-free per-ID consumers | `ELZOO CONSUMERS PASSED` |
| `check-piece` | Unchanged small gate, only for a Piece-only pull request | Existing Piece marker, never the full marker |
| `check-spike` | Root build (`mix setup`) plus the Ash spike when Ash changed, only for a spike-only pull request | `ELZOO SPIKE CHECK PASSED` |
| `check-hosted` | Requires the complete planned result unit | `ELZOO CHECK PASSED` only for full execution |

The plan job also runs `python3 scripts/check-roadmap.py --self-test` unconditionally (ELZ-546).
Each of its nine invalid in-memory plans must trip its named roadmap rule. A publication that makes
one control unconstructible repairs that control in the same pull request, under the full check.

Every work job keeps the pinned disposable PostgreSQL service, S3 setup, runtime, four schedulers and dependency-cache
restore. Each job uses its own service database. Only root-a shard 1 saves the dependency and S3 caches on a cache miss.
`scripts/run-ci-check.sh` forwards the part and shard arguments to `mix check`.

The baseline all-file slowest-module profile selected nine root-b files: `test/export_test.exs`,
`test/install_configuration_test.exs`, `test/registry_test.exs`, `test/elzoo_take_task_test.exs`, and the primary tests of
`assembly/run-engine`, `workflow/context-selection`, `assembly/durable-job`, `assembly/http-job` and the source-copy test
of `delivery/data-stream`. The exact list is `@root_b_tests` in `Elzoo.CheckSelection`. It splits both slow synchronous
tests and the largest asynchronous modules; the serial profile is a grouping input, not a hosted speedup measurement.
Both root parts use standard all-file ExUnit loading, exclude consumer tags and exclude the other group's absolute file
names. No file-path argument narrows loading. The existing partition test parses the actual CLI arguments and checks
every loaded test identity belongs to exactly one part, preserves the consumer-module and PostgreSQL inventory checks,
and keeps the aggregate and per-ID timeouts. Unsplit full, affected and Piece selection semantics are unchanged.

The workflow guard pins nine job definitions, including the two matrices, and their steps.
Full execution requires every work job successful (each root-a and aggregate shard, `check-root-b`, `check-consumers-db`,
`check-consumers`) and Piece and spike skipped. Piece execution requires the work jobs and spike skipped and Piece
successful. Spike execution requires the work jobs and Piece skipped and spike successful. Docs-only or a qualified
push skip requires the work jobs, Piece and spike skipped. In each skipped shape GitHub lists one unexpanded
job for each matrix. Only `check-hosted` emits the full marker after checking every required result.

The queue and push-skip reader validate the exact candidate's constants and require their corresponding job shape.
The historical unit is eligible only on a legacy base and a candidate without shard constants. On the intermediate
shape, the aggregate matrix runs alongside fixed root-a, and full fixed evidence requires the same coverage inputs
as the trusted base. Once the base has both matrices, a candidate must keep both. The queue checks the canonical
base for each candidate. The push-skip reader checks the merge's first parent. Push evidence retains the existing
full and docs-only rules. An executed `check-spike` requires a full push check on main.

Exact tree/head/current-base/latest-attempt, hosted identity, green-parent/docs qualification, full-main, merge-window and
policy-refusal safeguards remain in force. A small gate is never full-main evidence.

The ELZ-129 adoption protocol calls for at least three complete attempts on each frozen arm, with matching non-CI source,
bundle blobs and workload across arms. It records failures, actual cold/warm cache state, setup/stage/test durations,
queue/wall/critical-path and summed runner time, medians and ranges. No cache hit is called a cold measurement, and no
historical timing or planning target is a promised saving.

## Aggregate shards (ELZ-542)

Until ELZ-542 one ExUnit test copied every ready Piece into one consumer and ran every Piece's own tests there, under
one limit of 2,700 s. Its time is the sum of every Piece's test time, so the limit was a cliff that each new Piece or
test moved closer (#1303: up to 2,656 s green on a slow runner; push run 47034706511 timed out). The aggregate part now
runs as shards of the ready Pieces, one matrix job per shard.

**The rule (one rule, two readers).** The constants are `test/support/aggregate_shards.json`: `shard_size` and `heavy`.
From the ready IDs sorted by ID, each `heavy` ID gets a shard of its own, in list order; the other ready IDs are dealt
round-robin over `n = ceil(count / shard_size)` shards (the ID at sorted index `i` goes to shard `i rem n`); every shard
is sorted. `K = length(heavy) + n`. A `heavy` ID that is not ready, a duplicate `heavy` entry and a `shard_size` that is
not a positive integer are refused. `Elzoo.CheckSelection.aggregate_shards/1` (the tests and `mix check`) and
`scripts/aggregate-shards.py` (the plan job, the queue, the skip decision) apply the rule; a root test in
`test/check_selection_test.exs` compares the two ID for ID, and `scripts/test-aggregate-shards.py` tests the script.
As ready non-heavy IDs are added, `K` grows by one whenever their count passes a multiple of `shard_size`.
At ELZ-542 (153 ready IDs, `shard_size` 40, `heavy`
`["assembly/checked-command"]`) `K = 5`: one heavy shard and four of 38 IDs.
At ELZ-556, `shard_size` is 35 and `heavy` is `["assembly/checked-command", "assembly/run-engine"]`, giving `K = 7`,
because shard 5 warned three times (#1358) and the measured times put shard 2 over budget on a slow runner too.

**A shard.** `test/export_test.exs` generates one test per shard from the loaded Registry (`@tag aggregate_shard: I`,
limit 1,800,000 ms). It copies the closure of its IDs into one consumer, compiles it, and runs only the test files of its
own IDs (`only_tests_of:` a list), each inner test with the inner limit of 300 s; the inner run adds `--slowest-modules
20` and prints its summary on success too. `mix check --part aggregate --shard I/K` runs shard `I`; it refuses, before
any stage, a missing `--shard`, an `I` outside `1..K`, and a `K` that differs from the partition
(`aggregate shard count mismatch: plan K=<k>, registry K=<k'>`). Its marker is
`ELZOO AGGREGATE SHARD PASSED I/K ids=<sha256 of the shard's sorted IDs joined by newlines>`. The full check (`mix
check`) and affected mode with the aggregate selected run every shard and the whole-catalogue test in sequence; the
small gate runs none of them; root-a and root-b exclude the tags `aggregate_shard` and `aggregate_whole`.

A Piece test that calls a module outside its own closure, which the single aggregate hid because the module was present,
can fail in its shard. That is a defect of that Piece (as ELZ-460 to ELZ-462 were): it is reported as its own task, and
the Piece is not moved to another shard to hide it.

**The budget warning.** A shard whose `total` time is over 50 % of its limit (900 s) prints
`ELZOO AGGREGATE SHARD OVER BUDGET I/K: <s> s > 900 s`, its IDs, its slowest modules and the two cures: raise
`shard_size` or add the ID to `heavy`. It does not fail the test, because the runner classes differ by up to 1.45×; the
test's limit, 1,800,000 ms, is the only hard bound and is never raised to pass. The warning surfaces in two places: the
same line as a workflow command, `::warning title=Aggregate shard over budget::<line>` (an annotation on the run page and
in the pull request's checks), and a line appended to `$GITHUB_STEP_SUMMARY` (the run summary). `scripts/merge-queue.py`
copies every such line of the evidence run into its own output before its merge line and never refuses on one; the
skip decision ignores it. The coordinator's rule for a warning is in the [coordinator guide](13-coordinator.md).

**The whole-catalogue test** (`@tag :aggregate_whole`, limit 600,000 ms, run in shard 1's job) plans and writes every
ready ID into one consumer, compiles it with `mix compile --warnings-as-errors` in the isolated VM with only the injected
upstream code paths, and runs the install-configuration check and the runtime VM (the consumer application starts,
without the compiler and without Elzoo). It runs no inner test file. It keeps what only one consumer of every ready Piece
shows: the copies compile together outside Elzoo, the merged install configuration applies, and every Piece's
applications start together. Duplicate module names are refused by the root compile, and target or setting conflicts by
the plan-only test "every ready Piece plans into one destination". The root parts run the Piece tests under the root configuration, with separate VMs for the root-a shards and root-b.

**The workflow.** The plan job runs `python3 scripts/aggregate-shards.py github` for every event: it writes the outputs
`aggregate_shards` (`[1, ..., K]`) and `aggregate_count`, prints one line per shard and `ELZOO AGGREGATE PLAN:
shards=<K>`, and fails on a refused constant. `check-aggregate` is a matrix job over `aggregate_shards` with
`fail-fast: false`, the name `check-aggregate (I/K)` and a 60-minute limit; it runs `mix check --part aggregate --shard
I/K`. `check-hosted` keeps its name, its `needs` and its steps: the matrix's combined result is `success` only when every
shard passed. Branch protection is unchanged. The workflow guard pins the parsed matrix, the plan step and outputs and the
partition test step.

**The evidence readers.** The queue and the skip decision accept a split unit whose aggregate jobs are exactly
`check-aggregate (I/K)` for `I` in `1..K`, once each, or, when the work jobs are skipped, the one unexpanded matrix job,
skipped (GitHub lists it under the unexpanded name `check-aggregate (${{ matrix.shard }}/${{
needs.check-plan.outputs.aggregate_count }})`). They compute `K` and every shard's digest themselves, with their own copy
of the partition (the queue: `scripts/aggregate-shards.py` next to it, from `main`; the skip decision: `git show
<first parent>:scripts/aggregate-shards.py`, the push merge's first parent, which is `main` before the merge, so a
merged pull request's own rule is never its judge; a first parent without that script means the full check) over the
head's catalogue and constants. A run is no evidence unless its plan line gives that `K`, once, in every shape, and each
shard job prints exactly one marker, its own, with that digest. A full run needs every shard job, run and successful; a
docs-only, Piece or spike run needs the one unexpanded matrix job, skipped, and no expanded shard job. So a pull request that
changes the partition rule is checked against `main`'s rule: the queue refuses it until `main` carries the new rule.

**Measured** (hosted run 47084063185 of ELZ-542's pull request, head `11217272`, K = 5, 153 ready IDs). A full run
has 13 jobs: `check-plan`, `check-root`, `check-root-b`, the five shard jobs, `check-consumers-db`, `check-consumers`,
`check-hosted`, and `check-piece` and `check-spike`, skipped. The shard totals (the budget is 900 s): shard 1 (the
heavy `assembly/checked-command` alone) 278 s plus 64 s for the whole-catalogue test, shard 2 661 s, shard 3 435 s,
shard 4 418 s, shard 5 867 s; their jobs took 9.2, 15.2, 11.2, 11.4 and 18.3 minutes. No shard printed the budget
warning. The run's wall time was 38.6 minutes, set by `check-root` (36.9 minutes); the aggregate is off the critical
path. Main's push wall time before ELZ-542, with the single aggregate job: 39.9, 40.0 and 46.1 minutes (push runs
47070430883, 47075352586 and 47076609586).

**ELZ-556 measurement.** In hosted run 47209613030 at head `7280262b`, shard totals (with `mix setup` seconds)
were 254.8 (50), 617.0 (74), 377.0 (52), 234.4 (52), 471.7 (50), 574.0 (59) and 322.8 (70); shards 2 and 7
ran on slow-class runners. The largest measured or scaled slow-runner total was 832.3 s, and all seven shard jobs
passed without a budget warning. The run wall time was 50 min 26 s; the full run failed on the unrelated
`integration/ai-text` consumer timeout (#1352).

## Root-a shards (ELZ-543)

The ELZ-543 baseline covers 28 main push runs. Their fixed root-a jobs took 31.1–46.8 minutes
(median 37.7), and the full push check took a median of 45.8 minutes. This is the comparison baseline
for the activation measurements.

Root-a shards use the aggregate partition rule with `root_shard_size` (60 initially) and `root_heavy`
(initially `["assembly/checked-command"]`). A Piece contributes its directory when Mix discovers a test there
outside the fixed root-b files. Examples and dot paths are excluded by the discovery rule. The aggregate
inventory still comes from ready registry entries.

Run a shard with `mix check --part root-a --shard I/K`. The command checks the index and the repository count
before any stage. Each shard loads the full test suite and uses file exclusions to run its assigned files. Shard 1
also runs root tests outside root-b and the Ash spike. The partition test checks each loaded test identity against
the actual arguments for every shard and part. The root tests still run in the compiled root project with the
root configuration and services. Tests in separate shards run in separate VMs, so the check does not exercise
test interference across those VMs.

Each root-a job has a 40-minute limit. A `root_suite` stage over 1,200 seconds prints a non-failing budget warning
as an annotation and in the job summary. The log lists the Piece directories and the 20 slowest modules.
Lower `root_shard_size` or add a directory to `root_heavy` to rebalance. The coordinator guide gives the warning
follow-up. Shard 1 is the only cache writer when a cache save is due.

The full hosted pull request and dispatch workflow runs ELZ-569’s changed Piece own-consumer step
once after the root-b check. It uses the validated comparison base and the existing 120-minute root-b job.
The root-a shards keep the 40-minute limit.

The plan emits `ELZOO ROOT A PLAN: shards=<K>`. The queue computes the count and each shard's directory digest
with the rule in its clean main checkout. Push-skip uses the rule from the merge's first parent. Both use the
candidate's tracked test paths and constants. A full run needs every numbered shard and exactly one matching
marker in each. The digest covers the sorted directories joined by newlines. Skipped evidence needs the same
plan count and the one unexpanded root job marked skipped.

**Activation measurement (ELZ-543).** [Hosted run 47521650390](https://github.com/balungpisah/elzoo/actions/runs/47521650390) at head `ae48eaae` listed 18 jobs and executed 16 in each attempt, with four root-a shards and seven aggregate shards. Attempt 1 completed in 31 min 06 s; every root-a job passed, but aggregate shard 5 failed the unrelated RunHostTime renewal overtake start assertion (#1493). The complete same-head retry (attempt 2) passed in 23 min 34 s.

| Root-a shard | Piece directories | Attempt 1 suite s | Attempt 1 job min | Runner class (setup) | Attempt 2 suite s | Attempt 2 job min | Runner class (setup) |
| --- | ---: | ---: | ---: | --- | ---: | ---: | --- |
| 1/4 | 1 | 707.7 | 15.23 | fast (52 s) | 812.0 | 16.98 | fast (58 s) |
| 2/4 | 51 | 509.4 | 10.58 | fast (54 s) | 505.0 | 10.48 | fast (52 s) |
| 3/4 | 51 | 876.0 | 16.80 | fast (51 s) | 1160.5 | 21.72 | slow (76 s) |
| 4/4 | 50 | 922.9 | 17.58 | fast (53 s) | 961.4 | 17.97 | fast (53 s) |

The runner classes use the observed `mix setup` times. Every suite stayed below the 1,200 s warning budget and the 1,800 s acceptance ceiling. The Ash spike ran only in shard 1 in both attempts. Both caches were already available; all save steps were skipped.

| Aggregate shard | Attempt 1 job min | Attempt 2 job min |
| --- | ---: | ---: |
| 1/7 | 9.80 | 9.53 |
| 2/7 | 12.10 | 11.62 |
| 3/7 | 12.13 | 10.27 |
| 4/7 | 12.75 | 12.77 |
| 5/7 | 16.25 (failed) | 17.98 |
| 6/7 | 6.52 | 6.53 |
| 7/7 | 17.97 | 16.78 |

Work jobs waited for runners in attempt 1: their start times were 43–746 s after plan completion. The retry started every work job 2–3 s after plan completion. The wall times above are pull-request measurements; the coordinator records the first main push and permitted skipped run on #1303 after the merge.

## Spike-only pull requests (ELZ-158)

`scripts/ci-change-class.py` is the shared workflow/queue classifier. A spike-only
change has at least one regular file below `spikes/ash_foundation/` or
`spikes/gleam_ui/`, and otherwise only documentation-allowlisted files (including
`tasks/`) or `docs/plans/release-plan.json`, `docs/plans/views.md` and
`docs/plans/dependencies.mmd`. Both rename paths count. Symlinks, submodules,
malformed paths, an empty diff or any root/Piece code path refuse the shortcut.
The documentation-only and Piece-only rules are unchanged.

On pull requests only, the plan runs all guards and roadmap checks, writes
`run=false`, `piece=false`, `spike=true` and
`ELZOO SPIKE PLAN: spike=true spike_only=true`. The five work jobs and
`check-piece` are skipped. `check-spike` starts no S3 service; it keeps the
pinned disposable PostgreSQL service of the work jobs because the spike's
PostgreSQL durable-log tests fail closed without `ELZOO_TEST_DATABASE_URL`,
and the identical "Prepare disposable PostgreSQL database" step. It restores
the shared dependency cache (the `check-piece` key, restore only), then runs
`mix local.hex --force`, `mix local.rebar --force` and `mix setup`: the spike
support module loads `Cure.Elzoo.Replay` from the root test build, so the
root project must be compiled first. When Ash changed it then runs
`mix elzoo.ash_spike`, which runs `mix format --check-formatted` and
`mix test --warnings-as-errors` inside the Ash spike with `MIX_ENV=test`
and root build/dependency overrides removed. It uses the same pinned runtime,
setup and cache actions as other jobs and prints exactly one `ELZOO SPIKE CHECK PASSED` marker. Gleam paths remain
covered by the existing Gleam workflow. `check-hosted` checks the complete
spike result shape and prints no full marker. Push and dispatch runs never
select the spike gate; a spike merge runs the full check on main.

The queue independently classifies the fetched exact head, requires a successful
complete latest attempt on hosted runners, the spike plan/classification and
recording steps, the spike marker and no other success marker, with every work
job and `check-piece` skipped. Disagreement dispatches a full run. The fresh
classification is checked again before merge, with the same freeze rule and
bounded first-parent window as the Piece small gate. A partial rerun is refused.
The first spike-only PR after this merge records the duration of `check-spike`;
no hosted duration is claimed here.

No root test or Piece consumes the contents of `spikes/`. Root code names
spike paths only to run the spikes (`mix elzoo.ash_spike`,
`scripts/benchmark-ci.py`), in cache keys, and as a path fixture of the
selection test (`test/check_selection_test.exs`). The root `--affected`
fallback for spike paths stays unchanged. This isolation is why the spike-only
PR may omit root tests, not a claim that selected evidence is the full check.

## Local evidence and hosted job selection (ELZ-251)

The hosted classifier remains the fixed workflow/queue classifier above. A
new isolated spike directory outside its allowlist can select the full hosted
check even when the local change is only that spike and non-executable
reports, task or plan documents. Hosted selection alone does not require an
unrelated local root full run. For a local spike-only selection, inspect the
exact diff and establish isolation from root compilation, test and
runtime-loading paths. The spike's checks, task boundary and fault cases, and
relevant real-service evidence remain required; local runs are optional.

Durability, authorization, identity, concurrency, unknown outcomes and
external-effect boundaries need relevant adversarial and real-service
evidence where applicable. This strengthens relevant scenarios and review,
not unrelated tests by default. Shared executable paths, root dependencies or
pins, scripts/workflows, exports, transitive consumption or uncertain impact
require the full hosted check; a local full/affected run is optional. The existing `mix check --affected` root
fallback is unchanged and is not a selective spike command. Record isolation,
actual classifier result, checks and limitations in the existing PR evidence
fields. A green root suite that did not execute the spike is not spike
evidence. Do not add a checklist, approval loop or marker. Existing exact-head
hosted, current-base, freeze, main-green and queue requirements remain.

A strictly planned-only publication has the narrow shape only when the exact diff preserves
every existing catalogue row and adds only planned entries without manifests;
changes no Piece, ready entry, manifest, provider, executable input, or
generated-ledger input beyond those planned additions; and has no uncertain
impact. Check these conditions against the exact diff. Do not call it docs-only
when the classifier says otherwise; hosted classification and publication
main-green/freeze guards remain unchanged: a planned-only publication changes the
catalogue, so it is not a text-only change (`AGENTS.md` section 7) and keeps them. ELZ-277 lets the hosted classifier
recognise the strict shape; see "Planned-only publications" below.

## Redundant push runs and duplicate pull request checks (ELZ-058, ELZ-059)

A merge cost several full checks of the same content: the queue's exact-head run, then the push run on
the merge commit (23 to 29 minutes on a former self-hosted runner), and, after every `update-branch`, a pull request check
that duplicated the queue run. ELZ-058 removed two of these without weakening the evidence; ELZ-059 removed the duplicate
in the other direction: the pull request run is the exact-head run (see "Coordinator merge queue").

**Push run skip.** The `check-plan` job on a push to `main` runs
`scripts/ci-skip-decision.py` after the guard tests (since ELZ-073 the plan job turns the answer into `run=true` or
`run=false` for the work jobs: see "Parallel jobs (ELZ-073)"). It prints `skip=true` only when all of these hold:
the event is a push to `refs/heads/main`; the pushed commit is a two-parent merge commit; its tree equals
the tree of its second parent (the pull request head that the queue merged with `--match-head-commit`);
the latest run of `symbolic-check.yml` on that second parent (any branch, including non-task plan-only and publication branches, found by `head_sha`; since ELZ-059 the
same-repository `pull_request` run, or the queue's `workflow_dispatch` fallback; a fork pull request run is never evidence;
a `pull_request` run counts only when the second parent holds the whole first parent, because that run tests the merge of
the head with its base and only then has the tree of the head, and, since ELZ-222, only when GitHub says that the one pull request of that head targets `main` and never changed its base (see "Base of the pull request (ELZ-222)" below); a `workflow_dispatch` run tests the head itself; the run with the highest ID decides, so a run of a sibling pull request
from the same branch that is newer than the queue's evidence run could decide in its place. The queue closes this on
both paths: it refuses to adopt a run when a sibling exists, and right before the merge it lists the runs of the head
the same way (by `head_sha`, without an event filter) and refuses to merge when a same-repository `pull_request` run
with a higher ID than its evidence run exists. A newer `workflow_dispatch` run is not counted: it tests the head itself,
and this script accepts it only as a completed success with the full marker, else the full check runs. Only a
`pull_request` run that is created after that listing, and that is green before the decision step of the push job
(about 20 minutes of check time), could still decide)
is a completed success whose exact attempt has exactly the jobs of the evidence unit, each once (the five jobs of
ELZ-073 and the skipped `check-piece` job of the small gate when this was written; since ELZ-542 the shapes of
"Current five-part full check" and "Aggregate shards" above):
every executed job is successful on the exact head and run, on a GitHub-hosted runner (group `GitHub Actions`, label
`ubuntu-24.04`, runner name `GitHub Actions <number>`), has a successful runner identity step and started in this attempt;
the plan job printed `ELZOO PLAN: run=true`; each work job has a successful `Run mix check` step and its
part marker; the aggregating job `check-hosted` printed the full `ELZOO CHECK PASSED` log line; and no job log holds an
`ELZOO AFFECTED CHECK PASSED` marker (or, for a documentation-only merge, the short check of ELZ-071: see
"Documentation-only pull requests (ELZ-071)");
and that run is unchanged when read again. The same evidence rules as the queue apply (`scripts/merge-queue.py`).
Then the plan job reports `run=false`, the work jobs are skipped, and the aggregating job ends green. The log
of the plan job shows `ELZOO PUSH CHECK SKIPPED (identical tree; exact-head full run passed): second_parent=...
tree=... run=<id> jobs=check-plan:<id>,check-root:<id>,check-consumers-db:<id>,check-consumers:<id>,check-hosted:<id>`. That line is not `ELZOO CHECK PASSED`, which stays reserved for a run that
executed `mix check`. In every other case, including a fast-forward, squash or octopus push, a moved main (the
trees differ), a missing, red, cancelled, ambiguous or newer-failed run, an API, Git or parse error and a missing
token, the script prints `skip=false` with the reason and the full check runs. It never fails the job because it
cannot decide. A later run is not hidden by an older success: the run with the highest ID decides.
`workflow_dispatch` runs (the queue's), pull requests and anything that
is not a push to `main` are never skipped.

**Base of the pull request (ELZ-222).** A pull request of this repository into another branch makes a run on the same
head, and that run can have the highest ID. It tested the merge with another base: another tree. The run listing gives
no base after the merge (`pull_requests` is `[]`), so the script reads it from the API, never from a job log or a file
of the checkout, which the head of a pull request can write. For evidence of the event `pull_request`, after the rule on
the first parent, it reads `pulls?head=<owner>:<head branch of the run>&state=all&per_page=100` and continues only when
exactly one entry has `head.sha` equal to the second parent, that entry has `base.ref` `main`, its base and head
repository are this repository and its number is a positive integer. Then it reads
`issues/<number>/timeline?per_page=100&page=<n>`, page by page, and refuses a pull request whose timeline holds
`base_ref_changed`, `automatic_base_change_succeeded` or `automatic_base_change_failed` at any time. It does not compare
the time of the event with the time of the run: a run can have tested the old base. These are the three names of
`scripts/merge-queue.py`, and a test compares them. Every other answer runs the full check: another status than 200,
invalid JSON, a member that is missing or has another type, an empty listing, no match, more than one match, another
base or repository, a base change. There is no retry and no second way to find the pull request. A `workflow_dispatch`
run has no base and makes no such read; a run from a fork is never evidence. The short check of a documentation-only
merge goes through the same rule.

Limits of this rule: a pull request whose base ever changed, a pull request with 1,000 or more timeline events (more
than ten pages of 100) and a head branch with 100 or more pull requests (the listing is full) each cost one full run
after the merge. The two reads with the job token were not observed before ELZ-222 merged; if the first push run
after it names a lookup status in its decision line, that is a defect with its own task.

Branch names neither authorize reuse nor filter out a newer failed run on the same head. This changes only the push-skip branch restriction, not merge admission: the task queue still requires `task/ELZ-###`, and the coordinator's publication path and main-green guards are unchanged, except that a text-only change (`AGENTS.md` section 7, ELZ-554) does not wait for them. For the push run after a merge, reusing a docs-only short check still requires local docs-only classification and a completed green push run on the first parent (a text-only change merges without that green run, and its push run then runs the full check); selected Piece evidence still requires the full main check.

Why it is the same evidence: an identical tree is identical content, and the full check of that content passed on
a hosted runner at the exact head, with its run and job IDs in the push log. What it does not prove: the push run
no longer observes the merge commit itself (its path, runner, cache or toolchain state). A runner or cache fault
at merge time is invisible to a skipped push run; the next full run of `main` catches it. Acceptance on the
merge commit is therefore either its own green full run or this logged skip (see `AGENTS.md`).

Trust model: `check-plan` gets `permissions: actions: read`, `contents: read` and, since ELZ-222, `pull-requests: read` at job level (to read the exact-head
run, its jobs and its log, and the pull request of the run with its timeline); every other job gets `contents: read` only, and the top level keeps `contents: read`. The
decision step of the plan job and the S3 test server start step of each job that starts the S3 test server (the five work jobs and `check-piece`) are the only steps that receive `GITHUB_TOKEN`, and the
script refuses everything but a push to `main` before any request. The token is never sent to
the log storage redirect, which is accepted only for `github.com`, `*.github.com`, `*.githubusercontent.com` and
`productionresultssa<N>.blob.core.windows.net/actions-results/...`. `scripts/check-ci-runners.py` pins the
`permissions` lines per job role (and rejects any `write` scope, and `actions: read` or `pull-requests: read` outside the plan job), the checkout
step with `persist-credentials: false` (the default would leave the job token in `.git/config`, readable by every later
step, including dependency code, and the token of the plan job carries `actions: read`), the exact decision step and its
position after `scripts/test-ci-skip.py`, the token on that line and on the S3 start steps only, and the complete list of
step-level `if:` conditions. The five work jobs run or are skipped as a whole (`if: needs.check-plan.outputs.run ==
'true'`); `check-piece` and `check-spike` run on their own plan outputs (`piece` and `spike`). Inside the work jobs and `check-piece`
only the resource report (`always()`) carries a step condition, and in `check-root` also the cache saves
(each requires `matrix.shard == 1` as well as its cache miss). The changed Piece own-consumer step has an event
condition in `check-root-b`. In `check-spike` only the Ash spike step carries one
(`needs.check-plan.outputs.ash == 'true'`). In the plan job only the roadmap step and the docs-only
step carry one. A different `if:` on `Run mix check`, or on any other step, fails the guard. Like the other guard rules
this is a source-convention check, not proof against every YAML form.

**Duplicate pull request check (retired by ELZ-059).** ELZ-058 had the queue cancel the `pull_request` run that GitHub
starts after `gh pr update-branch`, because the queue dispatched its own exact-head run. The cancel and its tests are
removed: that `pull_request` run is now the merge evidence, the queue waits for it and never cancels it (see
"Coordinator merge queue"). A `pull_request` run that a newer push supersedes is still cancelled by the `concurrency`
group of the workflow (see "Cancellation and overlap").

Cache effect: a skipped push run saves no main-scoped dependency cache, so after a `mix.lock` or `mix.exs` change
task branches restore an older entry by prefix key until a full run of `main` saves a new one (time, not correctness).

**Transient failures of the queue's reads (ELZ-058 item 4).** On 2026-11-08 the queue stopped twice (PRs #104 and #113) on
`net/http: TLS handshake timeout` from `gh api` while waiting on a run that was still in progress. Read-only calls
(`gh api` without `-X`/`--method`, `gh pr view`, `git fetch`) are now retried on transport and gateway errors (TLS handshake
timeout, connection reset, connection refused, i/o timeout, unexpected EOF, HTTP 500, 502, 503, 504) in five attempts with waits of
10, 20, 40 and 50 seconds (two minutes in all), never past the PR deadline; each retry is logged (`Transient failure of ...
retrying in N s`). Writes are never retried by the queue (dispatch, update-branch, merge): a repeated dispatch would create
a second run. Other errors (404, 401, 403, 422, mergeability, evidence mismatches) stop at once. When evidence collection
fails it prints `Stopped while awaiting run <id> for PR #N head=<sha>` (the `Adopted ...` or `Dispatched ... run=<id>` line
names the run too), so the run can be inspected; the queue adopts it again on the next start. Only the tool's own message is
matched against the transient patterns, not the arguments of the command; `gh api` with any field, input or method flag counts
as a write and is never retried. The retry does not change what counts as evidence.

Measurement over the next five merges (runner minutes per merge: queue run, push run, pull request runs, with
run IDs) is recorded in issue #96, not here. Live observations of the decision script against real merge commits
(run locally with a read token, 2026-11-08): `ade0e45` skipped, naming run 42482549411 and job 128737440624;
`665d3e0` skipped, naming run 42484386191 and job 128742976143; `b62c26a` ran the full check, because its exact-head
run predates the job name that the evidence rule of that time accepted.

## Affected consumer checks (ELZ-038)

`mix check` defaults to the full check. Every run of the backend workflow uses that default since ELZ-059: the
`pull_request` run, every `workflow_dispatch` run and every push to `main` that is not skipped under ELZ-058. The
default runs all root tests, all 26 existing per-ID
consumers, the separate OTP-only consumer, and the aggregate over every ready
ID (40 at ELZ-038). The aggregate and per-ID consumers are tests inside the
root suite, not additional phases to add to its reported duration. The fixed
per-ID list does not cover every ready Piece independently.

Until ELZ-059 the backend workflow invoked `mix check --affected BASE` on `pull_request`. It does not any more: the
`pull_request` run is the merge evidence, so it runs the full check. Affected mode stays available as a local opt-in
(the workflow does not use it, and the guard rejects an affected step). The selector compares the base commit with the
checked-out tree, including any working changes and non-ignored
untracked files. Renames are read as deletion plus addition. Git paths are
NUL-delimited, so filenames are not split at spaces. The local opt-in is:

```sh
mix check --affected origin/main
```

`Elzoo.CheckSelection` maps paths below known ready `pieces/<family>/<name>/`
directories to IDs, including their manifests, README and test files. It
follows reverse `piece.json` dependencies transitively across all ready IDs,
then selects from the existing 26 per-ID consumers. A dependency without its
own fixed consumer still selects its dependants. The selector uses
`Registry.select!`, the same dependency closure as the exporter, to check which
affected IDs those selected consumers actually copy. If any affected ready ID
is outside those closures, it also runs the full aggregate and logs the
uncovered IDs and reason. For example, `workflow/approval` selects no fixed
consumer but still runs the aggregate on the PR. A change confined to
`delivery/transformation` and its covered dependants can omit the aggregate.
Changing a covered Piece still runs the aggregate if an affected dependant is
uncovered: currently `core/operator` affects `workflow/dependency-graph`,
`integration/json` affects `integration/cure-json`, and `runtime/unit` affects
`workflow/budget` and `workflow/dependency-graph`.
The 26 fixed consumers currently cover 31 of the 40 ready IDs through their
dependencies; 14 lack a standalone consumer, but only nine lack coverage in
every fixed consumer's closure.

Every shared harness, toolchain, `mix.exs`/`mix.lock`, registry, workflow or
unknown/unmapped path selects all 26 **and the aggregate**. There is no docs-only
exception. Missing Git history, failed Git commands, malformed paths and an empty diff also
select all 26 and the aggregate with a logged fallback reason. Shared changes
cannot rule out effects on IDs outside the fixed consumers' closures, or on
aggregate composition. A dependency or registry validation failure still fails
`mix check`; selection does not suppress it.

Affected mode excludes only unaffected tagged per-ID consumer tests and, when
every affected ID has selected-consumer closure coverage, the aggregate. It
retains all other root proofs, runtime tests, negative controls, export
assertions, the OTP-only consumer, the Ash spike,
formatting, compilation and ledger checks. No test body or time limit changes.
The log names the mode/comparison, affected ready IDs, selected/skipped consumer
IDs, ready IDs without a standalone consumer, uncovered affected IDs, and
aggregate/OTP disposition with the aggregate selection reason.
The success marker is `ELZOO AFFECTED CHECK PASSED (not full consumer acceptance; see selected consumer scope)`;
only the default full run emits `ELZOO CHECK PASSED`.

A local subset does not validate unselected consumer checks or an omitted
aggregate. Merge acceptance needs the full run (the full `pull_request` run since ELZ-059). A failure found there
is a regression to fix forward, not justification to reduce the full run.
The ELZ-038 implementation PR itself changes the shared harness and must select
all 26 consumers and the aggregate; a later genuine covered one-Piece PR supplies
the narrow-subset CI observation. Compare wall times with runner, cache state and commit differences
visible, rather than treating unrelated runs as a controlled speed experiment.
Cure source-scan caching, registry parse reuse, incremental Cure compilation
and test partitioning remain separate work.

## Coordinator merge queue (ELZ-039)

Run `python3 scripts/merge-queue.py <PR>...` from a checkout of this repository
with `origin` pointing at `balungpisah/elzoo`. It uses the coordinator's own
`gh` authentication, not CI credentials. That `gh` must list `--allow-escape-sequences` and `--slurp` in
`gh api --help`, because the queue calls `gh api` with both; checked with 2.103.3 and 2.104.0 (ELZ-224). Obtain
the review that `AGENTS.md` section 6 requires first.
No workflow, job, runner, label or token is added; CI keeps `contents: read`.
The queue only handles same-repository, open, non-draft, mergeable PRs targeting
`main` with an exact `task/ELZ-###` branch. Unknown mergeability is polled for
up to one minute, then refused if it remains unknown.

For each PR, the queue fetches main and the task branch, then reads main’s SHA
from `gh api repos/balungpisah/elzoo/git/ref/heads/main`. The canonical GitHub
repository owns the base; a misconfigured origin cannot substitute a different
main SHA. Missing commit objects fail closed. If main is not an ancestor of the
head, `gh pr update-branch` creates a merge update; it never
rebases or force-pushes. The new head must become visible before continuing.
It then **adopts the `pull_request` run of the exact head** (ELZ-059): the latest run of `symbolic-check.yml` with
event `pull_request`, the task branch, the exact `head_sha`, the workflow's ID and path, and a head repository equal to
this repository. The run must also list this pull request (its number) with the base branch `main` of this repository.
That list shows the pull requests that are open for the head now, not the one that triggered the run, so two more
rules apply: this pull request must be the only pull request (any state) from the task branch, and its base must
never have changed (timeline events `base_ref_changed`, `automatic_base_change_succeeded`, `automatic_base_change_failed`,
or an entry that the queue cannot read). When one rule fails, the queue logs why and dispatches the fallback. A
timeline or pull request listing that is not a list of lists refuses the merge. Both rules are checked again right before the merge (on the adopted run only); when a sibling pull request or a base change has appeared since, the queue refuses to merge on that run. On both paths, the queue also refuses to merge when a same-repository `pull_request` run of the workflow on the exact head has a higher ID than the evidence run (see "Push run skip"). After such a refusal, start the queue again: it adopts the newer run when that run belongs to this pull request, and it dispatches a fresh run when it belongs to a sibling pull request. The refusal repeats only when the newer run comes from another branch at the same commit; then push a commit to the branch, so that the new head gets its own run. After `update-branch` it waits (up to 300 seconds, bounded by the PR deadline) for the run that GitHub
starts on the new head. It logs `Adopted pull_request run <id> for PR #N head=<sha>` and **never cancels that run**.
The pull request job runs the full check (no affected mode), so the run is the exact-head full run, and it counts as a
pull request status for branch protection. Only when GitHub started no such run within the wait does the queue
dispatch `symbolic-check.yml` on that branch with the current base and exact head as a fallback, logs why (`No pull_request run for PR #N
head=<sha> within 300 s; dispatching ...`), records the existing run IDs before the dispatch, never chooses an old or
merely latest green run, and refuses an ambiguous match. A dispatch run is valid merge evidence but not a pull request
status. A run for another head, another branch, another workflow, a dispatch, push or fork run is never adopted.

The completed run must succeed. Its plan job must report exactly one successful comparison range with the queue’s current base and exact PR head; a stale or missing range on an adopted PR run triggers a fresh full dispatch, and a mismatching dispatch is refused. Its exact attempt must have exactly the jobs of one evidence unit, each once. At
ELZ-073 these were the five jobs `check-plan`, `check-root`, `check-consumers-db`, `check-consumers` and `check-hosted`;
since ELZ-542 they are the shapes of "Current five-part full check" and "Aggregate shards" above. The job
`check-piece` is listed once, skipped except in the small-gate shape ("Small gate for Piece-only pull requests"). Every executed job
must be successful on the same head and run, on a GitHub-hosted runner (group `GitHub Actions`, label `ubuntu-24.04`,
runner name `GitHub Actions <number>`), with a successful runner identity step, and it must have started at or after the
start of the run (a partial re-run copies the green jobs of the earlier attempt with their old start time: that is no
evidence, see "Parallel jobs (ELZ-073)"). The plan job log must contain `ELZOO PLAN: run=true`; each work job needs a
successful `Run mix check` step and its part marker (`ELZOO ROOT SUITE PASSED`, `ELZOO CONSUMERS DB PASSED`,
`ELZOO CONSUMERS PASSED`); the log of the aggregating job must contain the full `ELZOO CHECK PASSED` output line; and no
job log may contain an `ELZOO AFFECTED CHECK PASSED` marker. A run of the short documentation-only shape is
accepted instead only under the rules of "Documentation-only pull requests (ELZ-071)".
Missing logs, API/command failures, cancelled runs and reruns during evidence
collection fail closed. This validates observed evidence from trusted workflow
code, not authenticity against a hostile PR or administrator.

**Freeze rule (ELZ-059).** Before it starts a pull request and again right before the merge, the queue reads the
latest completed push run of `symbolic-check.yml` on `main`. A success (a logged skip included) leaves `main` open. Any
other conclusion (`failure`, `timed_out`, `cancelled`, and every other one) freezes the queue: it stops with `Main is
frozen: ...` and names the run, until a comment on issue #98 by the authenticated login of the queue classifies that
run. The comment is exactly `CI main status: freeze classification run=<run id> class=<class>` with the class
`infrastructure` (rerun), `defect` (fix-forward task) or `conflict` (two separately tested merges; fix-forward task). A
fix-forward pull request goes through the queue after the classification. A later green push run of `main`
unfreezes. A re-run of a run keeps its ID: while a run newer than the latest completed one has not completed and is a re-run (attempt 2 or later), or has an
attempt number that is not a plain integer, it counts as red, so an older green run does not open `main`. A first
attempt in progress does not freeze. A classification names a run ID, not an attempt, so it also covers a later failure of a re-run of that run. No revert and no force push are involved. An API failure, an unreadable listing or a missing completed push
run fails closed.

**A text-only change is not held (ELZ-554).** Before each of the two freeze reads, the queue classifies the exact head
SHA that it has just fetched and validated, against the `main` SHA read in the same fetch, with its own classifier
(`text_only_output`: files under `tasks/` and the three plan files, in canonical status and mode pairs `100644` and
`000000`, with a strict parser that refuses any output it does not fully read; `AGENTS.md` section 7). A text-only
change skips the read and logs `PR #<n> head=<sha> is a text-only change: the freeze rule does not hold it, and the
push runs of main are not read`; every other pull request reads the freeze as before. The classification uses no
network call beyond the fetch, and never the branch ref, which a concurrent fetch could move. Its merge on a red `main` gets a full push run (see "Push run" below), which tests the same code: a red result
is a new run ID that freezes the other merges until it is classified. When the red run before it was already
classified, the coordinator classifies the new run at once with the same class, so that the repair path is not held.

**Gleam gate only for Gleam paths (ELZ-059).** The queue asks Git for the paths of the pull request
(`git diff --name-only -z --no-renames <main SHA>...refs/remotes/origin/<branch>`, with the main SHA read from the
canonical repository through the API, so a rename lists both paths). It requires the Gleam run only when a path is under `spikes/gleam_ui/`, or is
`.github/workflows/symbolic-gleam.yml`, `scripts/check-ci-runners.py` or `scripts/test-ci-runners.py` (the guard cannot be
split by content). An empty, failed or odd path list (absolute, parent, newline, backslash) requires the Gleam run. When it is
not required the queue logs `Gleam run not required for PR #N: ...` and prints `ELZOO GLEAM GATE not required pr=N
head=<sha> (...)` instead of the `ELZOO GLEAM EVIDENCE` line. `gleam-hosted` has no job-level `if:`: it always runs and
reports, so branch protection can require both checks. When no Gleam path changes, the Gleam run is no evidence, but
protection still refuses the merge while `gleam-hosted` runs (#877, #881). So before the merge the queue reads the required
checks of `main` (`protection.required_status_checks.checks` of `GET repos/balungpisah/elzoo/branches/main`) and waits
until the newest check run of each one on the exact head (by name, and by app when the check names one) has completed
(ELZ-368). Any conclusion other than `success` stops it with `Required check <name> (check run <id>) on head <sha>
concluded <conclusion>; ...`; an unreadable list refuses. The re-read of the PR, the fetch, the re-classification, the
newer-run check and the freeze check follow the wait. The fallback is a `workflow_dispatch` run, and **a dispatch fallback run does not satisfy branch protection**: GitHub
does not count it as a status of the pull request (reported by the coordinator for PR #122, see "Branch protection change"),
so the merge can be refused even though the queue accepts the run. The queue says so whenever it falls back, with the log line
`Fallback for PR #N: a workflow_dispatch run is valid evidence for this queue but does NOT satisfy branch protection ...`.

When the Gleam run is required, the queue waits for a successful `symbolic-gleam.yml` **pull_request**
run on the exact same head SHA, including after `update-branch`. That update
triggers the synchronize event; no extra Gleam dispatch is added. The latest
matching run must succeed, have one successful `gleam-hosted` job on a GitHub-hosted
runner (same identity rule), a successful identity step and a successful `Run ./scripts/check.sh` step. An old
head’s green Gleam run, a missing run, or a failed/cancelled run cannot satisfy
this gate. It rechecks run identity and attempt after collecting the job.

Before merging, it re-reads the PR and fetches again. A changed head stops the
queue. Main advancing beyond the checked head triggers another merge update
and another full run of the new head. The merge command is always:

```sh
gh pr merge <PR> -R balungpisah/elzoo --merge --match-head-commit <checked-head-SHA>
```

After confirming the merge, it prints an `ELZOO GLEAM EVIDENCE` (or `ELZOO GLEAM GATE not required`) line and an
`ELZOO MERGE EVIDENCE` line with PR, run ID, the job IDs (`jobs=<name>:<id>,...`; six in mode `piece`, where
the work jobs are skipped), checked head SHA and merge SHA. Preserve those lines in the coordinator's acceptance record.
No branch deletion, issue closure or
acceptance posting is performed. A transport failure during a merge can leave
an unknown result: inspect the PR before retrying; an already merged PR is
refused rather than merged again.

`--continue-on-failure` explicitly allows the next supplied PR after a failure;
the overall exit status still fails. Malformed API object shapes are per-PR
failures too; they never authorize a merge. Default behavior stops immediately.
`--timeout SECONDS` defaults to 10800 seconds per PR, including queue time.
Run discovery is bounded to five minutes; individual commands to two minutes;
main-update/check passes to ten. Interrupting the CLI stops local processing,
but does not cancel an already dispatched run or undo a merge request.

### Cancellation and overlap

Both workflows use this policy (the Gleam group starts with `gleam-`):

```yaml
concurrency:
  group: check-${{ github.event_name == 'pull_request' && github.ref || github.run_id }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
```

PR runs share their ref group and cancel superseded PR checks. Main and manual
runs each have their own run-ID group, so they cannot replace each other's
running **or pending** checks through concurrency. Merely setting
`cancel-in-progress: false` with a shared main group would still replace a
pending run when a newer run arrived; see [GitHub concurrency semantics](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency).
This corrects the original issue's request to keep the group for all events,
with owner approval. The review correction applies it to both workflows,
so Gleam merge-commit evidence is retained too.

A's merge-commit backend check can overlap B's full pre-merge run on
two hosted runners. There is no speculative stack checking, or guarantee of
immediate capacity. Preserving pending checks
can increase queue length; this does not speed up an individual full check.

### Limits and acceptance

The queue is a serial coordinator convenience, not enforced branch protection.
It does not enforce independent review or replace merge-commit acceptance.
It requires the exact-head full backend run (the adopted `pull_request` run, or the dispatch fallback) and, when a Gleam
path changed, the current-head Gleam PR run, without a separate Gleam dispatch. The coordinator checks any other
PR checks and review before invoking it. The final fetch and GitHub merge
are separate operations: another coordinator/manual merge can advance main
between them. `--match-head-commit` protects the head, not an atomic base SHA.
Use one integration coordinator and retain full merge-commit checks; no atomic
base guard or multi-coordinator locking is claimed.

`scripts/test-merge-queue.py` uses a fake gh/git command runner and stdlib
`unittest` to exercise refusals and races without network or merges. It runs
next to `scripts/test-ci-runners.py` in backend CI. Existing runner tests and
source convention rules stay unchanged. These tests are scenario evidence,
not a proof of GitHub behavior. Acceptance additionally needs one real queue
merge with run/runner/merge SHA, and an observed pair of overlapping main
checks (or an explicit statement that the pair was not observed). Those live
observations and independent review belong to the coordinator; a local fake
run does not satisfy them.

## Task text amendments (ELZ-544)

A task pull request may amend its own task text (`AGENTS.md` section 4). `scripts/check-task-amendment.py` limits what
it may change, and the queue checks it again, checks the review of it, and sets the issue body after the merge.

**The plan job** runs two steps before the roadmap check, on every event, with no `if:`:
`python3 scripts/check-task-amendment.py github` (step "Check the task amendment") and its guard test
`python3 scripts/test-task-amendment.py`. `scripts/check-ci-runners.py` pins both and their place before the roadmap
check; `scripts/test-ci-runners.py` refuses their removal, weakening or move. On a `pull_request` run the check reads
the parents of the merge checkout (`HEAD^1` the base, `HEAD^2` the head) and the branch from `GITHUB_HEAD_REF`; on any
other event it prints `ELZOO TASK AMENDMENT: none` and passes.

**The branch.** The rules apply to a branch `task/ELZ-NNN` with three digits, or more without a leading zero (the queue
takes the same pattern). A branch that starts with `task/` and does not match is refused. Any other branch prints
`ELZOO TASK AMENDMENT: not a task branch` and passes: publications and other coordinator pull requests, which the queue
refuses anyway.

**What may change.** The change is read from the merge base of base and head to the head.

- Among `tasks/`, only the file that the base's job row of `ELZ-NNN` names in `paths` may change. Any other added,
  deleted, renamed or modified file under `tasks/` is refused with its path.
- In `docs/plans/release-plan.json` every other `jobs` row keeps its value and its place, compared as canonical JSON
  (`json.dumps(sort_keys=True)`, so `901` and `901.0`, or `1` and `true`, differ); `ELZ-NNN`'s row may change only
  `issue_body_sha256`. A plan file with a duplicate key is refused. Other fields of the plan file are not this check's
  subject.
- The own task file is read as UTF-8. A line break other than `\n` (every one that Python's `str.splitlines` knows:
  CR, VT, FF, FS, GS, RS, NEL, U+2028, U+2029) and a control character other than tab are refused, with the line
  number, so every reader sees the same lines.
- **The Dependencies line is strict and positional.** Exactly one line matches `check-roadmap.py`'s own pattern
  (`^- Dependencies: (.+)$`, the line that it reads; on `main` every task file has exactly one, on its line 3 to 9). It
  reads `- Dependencies: none` or `- Dependencies: ELZ-NNN, ELZ-NNN` exactly, names the row's `dependencies` in order,
  and, with every line from the title to it, is byte-equal to the base. Only lines below it may change.
- **A line that reads as a Dependencies line** to a person is refused as a second one. After character references are
  decoded and HTML tags, link targets, brackets and backslashes are removed, after NFKC without format characters or
  combining marks, and after leading markup (`# > | * _ ~`), list markers, whitespace and emphasis: the line starts
  with a twelve-letter label that reads `dependencies` (at least eight ASCII letters equal at their places, any case,
  every other place a non-ASCII letter) or a ten-letter label that reads `dependency` (at least seven), then optional
  whitespace (a space separator or a tab), then a colon: `:` or one of `：` (fullwidth), `∶` (ratio), `꞉` (modifier
  letter colon), `﹕` (small), `︓` (presentation form), `ː`, `։`. A line with no leading marker counts only when its
  first letter is a capital or non-ASCII; a line that starts with a code span does not count. Each of the 531 task
  files on `main` has exactly one such line, its own Dependencies line.
- When the own file or row changed, `issue_body_sha256` is the SHA-256 of the head file's bytes, and the file has at
  most 65,536 characters.
- A change of only the own task file, the plan file and the generated views is refused ("a text-only change of a task
  is a publication").
- **The coordinator one-PR path** (no row of `ELZ-NNN` at either base) may add only a new regular file
  `tasks/ELZ-NNN-<slug>.md` that exists neither at the current base nor the merge base, whose line 1 is
  `# ` and the row's title. The title starts with the branch's exact ID followed by ` — `, and the new row's positive
  integer `issue` belongs to no other row on either base. The checker retains the new-row flag and marker for
  downstream consumers.
- **Acceptance changes.** Each line of the `## Acceptance` section, and each line that contains "negative control",
  that the head removes or changes is printed: `ELZOO TASK AMENDMENT CHANGES ACCEPTANCE: <line>`. Lines are read as a
  reader of the rendered issue sees them: a line inside a fenced code block is not visible, so an acceptance line put
  inside one counts as removed. Only one fence form is read: a line of three or more backticks at column 0 (an info
  string without backticks allowed), closed by the same backticks alone. Outside such a fence the file is refused,
  naming the line, when a line is fence-like in any other way (indented, after a tab, a list or quote marker, tildes,
  a closing line with anything after it), when a fence is left open, when a line's text starts with `<` after its
  indent and any list or quote markers (an HTML block such as a pre block would make the reader and the rendered issue
  disagree), and when a line holds an HTML comment marker or a details or summary tag anywhere, after NFKC
  normalisation, removal of format characters and combining marks, and case folding. No code span is read, so such
  markup appears only inside a fence. A reader of the full Markdown rules keeps missing cases (escaped backticks,
  look-alike accents, comments that open and close again), and a refusal hides nothing. Each line is read in one
  linear pass. An added line is not printed. On `main` 17 of 554 task files are refused, all of merged tasks except
  ELZ-544's own, which amendment 72 corrects; a correction of one of the others is a publication.

It prints `ELZOO TASK AMENDMENT: none`, or `ELZOO TASK AMENDMENT: <task file>` with the acceptance lines; a refusal
prints one `ELZOO TASK AMENDMENT REFUSED: <fault>` line per fault and exits 1, which fails the plan job. Any doubt (a
Git failure, an unreadable plan file) is a refusal.

**The queue** loads its own copy of the check (next to `scripts/merge-queue.py`, as it loads the classifier; a missing
or broken copy refuses every pull request) and runs it over the merge base and the exact head before it starts or
reuses evidence, and again right before the merge on the fresh head and body. A fault refuses the pull request. When
the check reports an amendment of previously published text (not a validated new row), the queue also requires:

- **an `Amended:` line**: `Amended: <item>` in that strict ASCII form at the start of a line, read over every line
  break, one item per line; an item that reads `none` (NFKC, without format characters, any case, a final dot) is no
  item. Else "amended task text without an Amended: line".
- **review records** that reach the head (`judge_reviews`, a pure function of the comments and the commits). A record
  is a comment by an owner, member or collaborator with a line beginning `Reviewer:`, `Reviewed:` or `Verdict:`
  anywhere; it must parse completely (the
  five lines of `AGENTS.md` section 6 once each, full SHAs, a `Reviewed:` line `<SHA>[ (code and amended task text)]`
  or `<second|third|...> pass <SHA>..<SHA>[ (code and amended task text)]`, and the verdict `no blocker open` or
  `blockers open` exactly), or the merge is refused and the comment named. A reviewer is the author login together with
  the `Reviewer:` line. Each reviewer's records form a chain in posting order: a full record, then passes that start
  where its previous record ends (after a merge of `main`, still at the previous record's SHA, not at the merge);
  `blockers open` records are part of the chain; a later full record starts a new chain; a gap or a reordering breaks
  it. A reviewer covers the head when its chain is unbroken and its newest record
  says `no blocker open` and ends at the head (or at the head that this run's own update made the head from). A record
  whose range changes the task file (a full record: from the merge base with `main` to its SHA) counts for the
  amendment only with the mark. The merge needs one covering reviewer whose chain is marked wherever the task file
  changed, no reviewer whose newest record says `blockers open`, and no unmarked pass over a range that changes the
  task file in any reviewer's current chain, broken or not. A reviewer whose newest record says `no blocker open` on an older head neither helps nor blocks. Else
  "amended task text without a review of it", with the reason.
- **A positively identified queue-made merge.** A queue-owned merge can inherit marked review or automated review
  only when its exact result commit is independently identified, its first parent is the starting head, its second
  parent is the merged main and its remerge diff is empty. Since ELZ-581 the conditional asynchronous REST
  `update-branch` response does not identify the result commit; observing the first changed head is not proof of
  authorship, even if its lineage and remerge diff match. No such result gets queue-made marked-review or automated
  review inheritance. An amended task needs fresh marked review and exact-head automated review or authorized
  replacement; an ordinary task can still use the eligible canonical-main merge exemption below for its ordinary
  record, but needs the exact-head automated pass or replacement.
- **the coordinator's comment** when an acceptance line was printed: an `Amended:` item that cites a comment on the
  task's issue (`https://github.com/balungpisah/elzoo/issues/<n>#issuecomment-<id>`) whose author is the queue's login
  (`gh api user`), read through the API. Else "acceptance changed without the coordinator's comment".
**The validated new-row route (ELZ-580)** needs no nonempty `Amended:` item or special review mark; the ordinary
review rule below covers the whole new task file and code, including corrected versions. The open live issue (not
a PR) must match the row title and checked file digest. The coordinator creates it fresh without `task` and posts
`One-PR publication: ELZ-NNN, freshly created without task label` on it before claiming; the PR body includes
`One-PR: <URL of that issue comment>`. At both admissions the queue verifies the issue creator and comment author
are the queue login, the comment is on that issue with the exact own-ID line, issue creation precedes or coincides
with the unedited comment's creation, and the comment precedes or coincides with PR creation. Current labels must
not include `task`; the complete issue event history must have no rename or prior task-label event. Missing,
malformed or unreadable required evidence refuses. The API establishes chronology up to PR creation, not the
branch-claim time or historical use beyond these signals; the coordinator decides historical freshness and
eligibility before publication. The new issue is verified, never patched, after the confirmed merge.

**Review admission for every task pull request (ELZ-552).** The same five-line review record, reviewer identity,
chain and verdict rules apply even without amendments (without the mark requirement). The queue refuses with
`no review record covers the head: <reason>` before choosing evidence and again before merging. For an ordinary
task, a two-parent merge of canonical main is exempt when its first parent is the earlier head, its second parent
is an ancestor of current main, and its remerge diff is empty or touches only `LEDGER.md`, `docs/plans/views.md`
and `docs/plans/dependencies.mmd`. A chain can cross those merges, including a pass starting at the merge; the
amendment rule above is unchanged. This examines the merge's own resolution, not how main changes code meaning.

Before merging, the queue reads every page of statuses for the exact head, not the combined status, and requires
the newest `Devin Review` status from `devin-ai-integration[bot]` to be successful. Only a positively identified queue-made clean merge described above can inherit success from its starting head;
the asynchronous server update cannot. A pending status is waited on within
the PR deadline; failure, error, absence or pending at the deadline requires a comment by the queue login with
`Automated review replaced: <full head SHA>`. This is an attestation, not an authentication of which actor posted
it or whether the 10-minute condition in section 6 passed. The queue reads every page of GraphQL review threads
and refuses any unresolved thread. These checks bind only queue-made merges; without ELZ-495's main protection
(`enforce_admins: true` and merges restricted to the queue's login), hand merges bypass every queue check.
With the protection in force, only the queue's identity can merge.

**Last admission and conditional branch update (ELZ-581).** Backend and required Gleam evidence retain the checked
run ID, workflow, event, branch, head, attempt number (positive plain integer) and attempt start time. Every executed
job, including Gleam's one executed job, has a valid start at or after that attempt start. Collection-end reads and
the final reads after review, live task/issue admission, thread and settings checks require the same identity,
attempt and start, completed success. The latest applicable IDs are checked again for backend and Gleam: a later
applicable PR run refuses, while unrelated newer dispatch runs do not become a new refusal. A subsequent attempt
needs a new collection of its jobs; green required statuses do not attest to a complete rerun.

The last PR read does not wait for unknown mergeability and refuses an observed change in eligibility, head, branch,
base or checked body/citations. The final canonical-main read follows that PR read and must match the base of the
checked evidence. The queue retains the server's head-match guard on the merge. A refusal requires a fresh queue
run, not updating the stored base or attempt to fit the later observation. The merge API has no atomic predicate
on main or Actions attempt; a change after the last observation but before GitHub acts can still race.

Before the stale-head branch update the queue rechecks freeze and the canonical base/head and PR eligibility. It
uses the REST [update-branch operation](https://docs.github.com/en/rest/pulls/pulls#update-a-pull-request-branch)
with `expected_head_sha`, not an unconditional update. Refusal or an ambiguous response stops the run (no write retry).
The result must be fetched at the requested lineage and base; a mismatched result stops. Even the correct clean
lineage is not identified as authored by this run, so no queue-made review inheritance applies. Obtain any required
fresh marked/automated review before restarting the queue. One serial coordinator remains required; there is no
stronger atomic base or attempt guarantee.

**The queue's start.** It runs from a clean checkout of the current `main`: it compares the checkout's `HEAD` with the
API's `main` and refuses local changes to tracked files, because `--live` reads that checkout's plan. Run
`git fetch origin && git checkout --detach origin/main` before each run. It holds an exclusive lock file in the common
Git directory of its checkout, so a second run on the same repository refuses to start; the kernel releases the lock
when the run ends, also after a crash, so the file needs no clearing, and nobody deletes it while a run may hold it.
Then it runs its own copy of `python3 scripts/check-roadmap.py --live` and refuses to start on a failure, naming each
stale row (`ELZ-NNN (#n)`).

**After the merge** of an amendment (state `MERGED` and the merge SHA confirmed) the queue reads the task file at the
merge commit and the expected hash from the merged row of the task's own ID, sets the issue body with one call
(`gh api -X PATCH repos/balungpisah/elzoo/issues/<n> --input <JSON file>`, not as an argument), reads it back and
compares its SHA-256: `ELZOO ISSUE BODY UPDATED #<n> sha256=<hash>`. A new row's issue of the one-PR path is never set:
the queue reads it back and prints `ELZOO ISSUE BODY VERIFIED #<n> sha256=<hash>`. Once the merge call of an amendment
was issued, any failure (an error of the call, an unconfirmed merge, a failed read, a failed evidence line, a local
error such as `OSError` or a Git timeout, another hash) prints `ELZOO ISSUE BODY NOT UPDATED #<n>` (or `NOT VERIFIED`
on the one-PR path), the repair command and the hash, and stops the run before the next pull request, also with
`--continue-on-failure`. The body changes only after the merge commit is on `main`; the seconds between the merge and
the read-back are the one window left, and a queue that dies in it is found by the next run's start-up check.

**Limits.**
- Paths and outputs in a task text are prose and are not machine-checked: the reviewer refuses an amendment that
  changes them.
- An added sentence or other markup can still neutralise an acceptance item without removing a visible line ("item 2
  no longer applies", a `<div hidden>`, a `<del>`): only the reviewer sees it.
- A line that looks like the Dependencies line in a way that the reading rule does not catch (for example
  `- Depends on: ELZ-999`, `- Dependencies - ELZ-999`, a lower-case plain line, or a label with fewer than eight ASCII
  letters in place, that is five or more look-alike letters) changes nothing that a machine reads; the reviewer sees it as an added line of the change.
- Review records count by `author_association`, so they stop outside authors only: the workers and the coordinator
  post under the same login. A record edited after it was posted counts as it reads now: the queue cannot tell an edit.
  A blocker written as free prose, with no line beginning `Reviewer:`, `Reviewed:` or `Verdict:`, is not seen by the
  queue; it is the coordinator's to act on.
- Any changed path other than the own task file, the plan file and the views counts as work for the text-only rule,
  `LEDGER.md` included.
- The plan job runs the pull request's own copy of the check, the workflow step and the guard; only the queue's copy,
  on the coordinator's checkout of `main`, decides the merge, and after such a merge the next queue run uses the changed
  copy.
- The row's `acceptance` summary is not updated by an amendment.
- Until merges are locked to the queue identity, a manual merge by an administrator bypasses the queue's copy of the
  check. The queue's lock covers runs on one repository on one host, not runs on other hosts.
- The coordinator one-PR path lets a `task/ELZ-NNN` pull request add its own file and whole row; the queue verifies
  fresh-publication evidence but cannot distinguish actors of its login, verify the API branch-claim time, or prove
  historical freshness beyond the API signals. The coordinator's decision and independent review remain required.
- A task whose Dependencies line is not in the strict form cannot be amended in its pull request: its correction is a
  publication. On `main` 35 task files have such a line: 27 have no plan row, and the 8 published rows among them have
  no open issue.
- Twelve old rows (ELZ-001 to 008, 014, 025, 030, 349) have hashes equal to their live bodies but not to their files;
  the check compares only the rows that a pull request changes.

## Documentation-only pull requests (ELZ-071)

A pull request that changes only documentation (many recent merges were documentation, task bodies and plan views) does
not need the 18 to 33 minutes of `mix check`: nothing that `mix check` tests changed. ELZ-071 gives such a pull request a
short check, and lets the queue and the push-run skip accept it only when they classify the change themselves.

**The allowlist** is `scripts/ci-change-class.py`, one file for the workflow, the queue and the skip decision. A change
is documentation only when it has at least one changed path and every changed path is a regular file under `docs/` or
`tasks/`, or one of the root files `README.md`, `GOAL.md`, `PLAN.md` and `AGENTS.md`, **except `docs/consuming.md`**: `Elzoo.Export`
copies that file into every export (`lib/elzoo/export.ex`), so the export tests and the copied consumers read it. These
are never documentation: `.github/`, `scripts/`, `lib/`, `test/`, `pieces/` (their READMEs too), `config/`,
`registry/`, `mix.*` and the generated `LEDGER.md` (`test/registry_test.exs` and the `ledger` stage read it), except
the two index files of a planned-only publication (ELZ-277, below).
Git is asked with `diff --raw -z --no-renames --no-abbrev --ignore-submodules=none --no-relative` (one function,
`diff_argv`, builds it for the workflow, the queue and the skip decision; the last two options keep a host setting of
`diff.ignoreSubmodules` or `diff.relative` from hiding a gitlink or a path outside the working directory), so a rename counts both paths; a symlink or submodule entry on
either side is never documentation; an empty list, a failed Git command, malformed output and an odd path (`..`, absolute,
backslash, a look-alike such as `docs-x/`, a trailing space) mean "not documentation only". Git shortens object names in
`--raw` output unless `--no-abbrev` is given; the parser reads full names only. The first draft of this task named only
`LEDGER.md` as read by tests; a scan of `lib/` found `docs/consuming.md`.
ELZ-073 scope addition (owner, 2026-11-09): `AGENTS.md` joined the allowlist. No test or source reads it (the scan reports a
literal `AGENTS.md` now, and a scratch source with such a read fails it); `scripts/check-roadmap.py` reads it for its link
check and runs in the short check. A test-only class was considered and withdrawn: tests are code, and no shorter shape exists.

**The guard test for the allowlist** (`scripts/test-ci-change-class.py`) scans every source file of the repository that
`mix check` or the Gleam check can run (Elixir, Cure, Gleam, Erlang, templates, shell and the browser scripts of the Gleam
spike, wherever they are: `lib/`, `test/`, `config/`, `pieces/**` including `examples/` and `test/support/`, `spikes/`,
`mix.exs`, helpers; not the root `docs/` and `tasks/`, `deps/` and `_build/`). **Python sources are not scanned**: the scripts name
documentation paths on purpose, so a Python script that a test runs and that reads a root file is a read the scan cannot see, and the
review of a change that adds one is the second line (today only `scripts/check-roadmap.py` reads root files, and it runs in the
short check). Comments are scanned too: no language rule
decides here what is a comment (in Elixir a line that starts with `%{` is a map, and a heredoc line that starts with `#{` is
interpolation). Every line with one of these is a hit: a path literal `docs/…` or `tasks/…` (also after a slash or an
interpolation, as in `Path.expand("../../docs/x.md", __DIR__)` and `"#{root}/docs/x.md"`), the word `docs` or `tasks` quoted
or between slashes (`"docs"`, `'tasks'`, `"../../docs"`, so also a `Path.join` list that puts it on a line of its own, or
`@doc_dir "docs"`), `~w(docs x.md)`, `GOAL.md`, `PLAN.md`, `AGENTS.md`, `README.md` (also `"#{dir}/README.md"`), a markdown glob
(`*.md`, `*.MD`, `*.{md,json}`), a `Path.wildcard` pattern that starts at the working directory, a `Path.wildcard(Path.join(`
over `root`, `@root`, `File.cwd!()` or `"."`, and `File.ls`. The explicit README of a piece,
`pieces/<family>/<name>/README.md`, is not a hit. A hit passes only when the **line itself** is in the reviewed list of that
test, with the reason (comments, messages, fixtures, piece READMEs, Mix task paths, listings that do not reach the root,
and the one read, `docs/consuming.md`): a new read next to a reviewed line is a new line and fails the test, so a future test or module
that reads a documentation file cannot silently become unchecked on a documentation-only pull request. Take the file out of
the allowlist (`READ_BY_CODE`) in the same change. The scan is a net, not a proof: a path built from parts that its patterns
cannot see (a computed name such as `Atom.to_string(:docs)`, a variable that holds the directory and is joined later, a
directory listing that is filtered by extension, a wildcard built from other helpers) is not found, and the independent review of a change that
adds such a read is the second line.

**Workflow** (`check-plan`): the step `Classify the change` runs `python3 scripts/ci-change-class.py github` right after
the checkout. On a `pull_request` run the checkout is the merge of the head into the base, so `HEAD^1...HEAD^2` is the
change of the head; any other event, or a `HEAD` that is not a two-parent merge, is not documentation only. When
`docs_only` is `true`, the step `Plan the work jobs` writes `run=false`: the work jobs (libraries, database, S3
binary restore and start and save, `setup-beam`, BEAM report, dependency cache, hex, rebar, `mix setup`, `mix check`)
are skipped, the roadmap step of the plan job is skipped, and the step `Docs-only check`
runs `check-claims.py` and `check-roadmap.py` (links and generated views included) and prints `ELZOO DOCS-ONLY CHECK
PASSED`. The claims check, the guard and the tests of the guard, the queue, the S3 test server, the classifier and the skip
decision, which run before, keep running in the plan job. The aggregating job `check-hosted` succeeds only when the
plan job succeeded and the work jobs were skipped. Since ELZ-073 a documentation-only run starts no Postgres service
container. The guard
(`scripts/check-ci-runners.py`) pins the classify step, the classifier test step, the docs-only step, the plan step and every
step-level condition, and allows the marker on one line of the workflow only.

**Queue.** A run whose work jobs were skipped is accepted only as the docs-only shape: `Classify the change`
and `Docs-only check` green in the plan job, the log line `ELZOO DOCS-ONLY CHECK PASSED` as a line of its own (not an
echoed command) and the plan line `ELZOO PLAN: run=false ... docs_only=true` in the plan log, no
`ELZOO CHECK PASSED` and no `ELZOO AFFECTED CHECK PASSED` line, and the aggregating job green. It still needs the plan job
and the aggregating job on GitHub-hosted runners with green identity steps, and all other rules. Then the **queue's own classification** decides:
`git diff --raw -z --no-renames --no-abbrev --ignore-submodules=none --no-relative <main SHA>...<head SHA>` (the exact head
SHA that the fetch validated, never the branch ref, ELZ-554)
with the main SHA of the canonical repository, through the queue's own copy of `scripts/ci-change-class.py`, the file next
to `scripts/merge-queue.py`; the queue never reads a file of the pull request head for this. **It also needs a verified
main, except for a text-only change.** A short check runs no tests, so it must not hide a red or unfinished push run of `main` behind a green
documentation merge (the freeze rule ignores a first attempt in progress and lets the newest run decide, so the green
skipped push run of a documentation merge would otherwise replace a red run of the main before it). The queue therefore
accepts the short check of a documentation change that is not text-only only when the push run with the highest ID on the current `main` commit (`event=push`,
`head_sha=<main SHA>`, branch `main`, this workflow) has completed with success; a logged skip is a success of the job. A
run in progress, or not listed yet, is awaited for up to 600 seconds (`MAIN_RUN_WAIT`); a red, cancelled, timed-out,
missing or malformed answer is no. The classification and this rule run once after the evidence and again right before the
merge. A text-only change (ELZ-554, `AGENTS.md` section 7) is accepted on the short check without this rule: its paths
reach no code, export or test except `scripts/check-roadmap.py`, which the short check runs, and the push run of its
merge commit is a full run whenever the first parent is not green, so it cannot hide a red `main`. When the queue does not accept the short check (a code path, an empty or failed list, a missing classifier file, or
a main without a completed green push run), it logs `Run <id> passed the docs-only check, but the queue does not accept the
short check ... dispatching a full run` and takes the dispatch run as evidence, which must be a full run; that full run
tests the code of `main` that the head holds. A pull request
that changes `scripts/` (the classifier included) or `docs/consuming.md` is therefore never documentation only. The merge line
gets ` mode=docs-only` for a merge on the short check. **Stage the classifier with the queue**: when the coordinator copies
`scripts/merge-queue.py` elsewhere, it copies `scripts/ci-change-class.py` next to it; without it the queue still works
and requires the full run for every pull request.

**Push run.** `scripts/ci-skip-decision.py` accepts the same short shape for a `pull_request` run (never a dispatch run:
a dispatch run is not classified and runs the full check) when its own copy of the classifier says that the merge commit's
change against its first parent is documentation only **and the first parent has a push run that completed with success**
(no waiting here: a run in progress, a red run or none means that the full check runs, which tests the code of that first
parent). This closes the second way to hide a red `main`: a documentation pull request merged by hand in the UI, which
branch protection lets through with the short `check-hosted`, on top of a frozen or unfinished main. The log line then reads `ELZOO PUSH CHECK SKIPPED (identical tree;
exact-head docs-only check passed): ...`. Everything else of the skip decision is unchanged.

**Planned-only publications (ELZ-277).** A publication that only adds planned catalogue rows is documentation only as
well, for the workflow, the queue and the push-run skip, which all call `docs_only_output` of the classifier. Its paths are
documentation plus `registry/catalogue.json` and `LEDGER.md`, both modified regular files (mode `100644`, status `M`).
The classifier reads the base and head blob of each of the two files by the object names of the raw diff
(`git cat-file blob`, exact bytes) and requires: every top-level field and every existing entry unchanged in value
(type-strict: `1`, `1.0` and `true` differ; key order and string escaping inside an entry are ignored, as the Registry
reads the same values) and the entries in the same order; one or more added entries, each with exactly `id`, `summary`,
`disposition`, `phase`, `status` `planned` and `reason` (so no manifest), all strings with a letter or digit and no
control character, an `id` of the Registry form and unique; no duplicate JSON key and no `NaN` or `Infinity`; and a head
`LEDGER.md` that equals the base one with the row that `Elzoo.Registry.ledger/1` writes for each added entry inserted
in ID order (`|` in a reason escaped as `cell/1` does). Anything else, including an existing deferred row that becomes
planned, a Piece or provider path, a stale or hand-edited ledger, malformed JSON or UTF-8 and a failed blob read, keeps
the old class. In the short check, `check-roadmap.py` compares the catalogue IDs with the plan; the Registry test does
not run, so the classifier's own reading above stands in for the planned-row checks of `Elzoo.Registry.load!/1` (ID
form, status, non-empty reason, unique IDs) and for the ledger drift test. Those planned rows reach no export, consumer
or other root test. The queue reads the blobs from its own repository after `git fetch`, as it already runs the diff.
The guard tests in `scripts/test-ci-change-class.py` cover the accepted shape and the near misses; on real history the
pure-addition publications #559, #572 and #587 qualify, and #617 and #625, which also turned deferred rows into planned
rows, do not.

**Limits.** A documentation-only pull request is not checked by `mix test`: documentation that tests read must stay out of
the allowlist (the guard test above enforces it). **A green short `check-hosted` is evidence for the queue only.** Branch
protection accepts it for a hand merge, and a pull request that edits `scripts/ci-change-class.py` or the workflow can make
its own run take the short path; only the queue's own classification (the file next to the queue, never the pull request's)
and, except for a text-only change, its verified-main rule stop that, and after a hand merge the push run loads the classifier of the merge commit. This is
the existing trust model (a pull request controls the workflow it runs, see "Coordinator merge queue"), stated here for the
new path. The marker proves that the docs-only steps ran on the merge of the head
into the base; the queue's path check decides acceptance. A documentation-only run starts only the plan job and the
aggregating job (no libraries, database or service container), so it costs two job starts plus the short check, not zero.

## Small gate for Piece-only pull requests

A Piece-only pull request gets a small gate before the merge instead of the full check. The full check runs on `main`
after the merge (the push run), and it is the full evidence of the merge. Owner decision; the trial of three small
tasks measured 17 minutes of queue wait for each pull request behind `main`.

**The class** is in `scripts/ci-change-class.py`, the one file of the workflow, the queue, the skip decision and
`mix check --piece`. A change is Piece-only when it has at least one changed path below `pieces/<family>/<name>/`, and
each changed path is a regular file below `pieces/<family>/<name>/` (family and name in lower case letters, digits
and dashes), an index or generated file (`registry/catalogue.json`, `docs/plans/release-plan.json`, `LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`), or a path of the documentation allowlist. Each other path means
"not Piece-only": `pieces/test_helper.exs`, a file directly below `pieces/` or `pieces/<family>/`, `lib/`, `test/`,
`config/`, `scripts/`, `.github/`, `mix.*`, `docs/consuming.md`. The Git rules of the documentation class apply: a
rename counts both paths (so a rename into or out of a Piece directory is not Piece-only), a raw rename or copy entry
is refused, a symlink or submodule entry is never Piece-only, and each doubt means "not Piece-only". The class also
gives the set of changed Piece IDs. `docs_only` is unchanged, and it is decided first: a change of documents only
gets the short check, not the small gate.

**`mix check --piece BASE`** (`Elzoo.CheckSelection.piece_changes/2` and `piece/3`) takes the changed paths since
`BASE` (commits, working tree and untracked files) and refuses with a non-zero exit, before any stage, when a path is
outside the class, when the list is empty, when the working tree has a symlink or a directory at a changed path, or
when `BASE` is not a commit. It never falls back to a narrower or a wider run. It runs `format`, `compile`,
`ledger` and the registry load with the consumer-inventory validation, as the full check does. Then it runs the
classifier guard `python3 scripts/test-ci-change-class.py` as the stage `classifier_guard` (ELZ-224), which prints its
output and fails the gate before the test stage when the guard exits non-zero or `python3` is missing; the full check,
`--affected` and `--part` do not run it, because the plan job runs the same guard for every pull request. Then one `mix test`
run with these paths: the `test` directory of each changed Piece; the `test` directory of each ready Piece that
depends on a changed ready ID (transitive, as in affected mode); the entire root `test/` directory
(ELZ-603 declares every ordinary root test as potentially dependent on any Piece, including future nested
tests, using Mix's normal test discovery and ignore rules); and the per-ID consumers of the
affected ready IDs. `export_test.exs` also plans the export of every ready Piece into one destination
(`Elzoo.Export.plan!`: no write, no compile, no inner test run), so two Pieces that disagree on a target or on a
setting fail before the merge, with the message of the exporter (ELZ-152); the part `root-b` runs this test too.
A changed Piece directory that is not a ready ID (a new Piece) is valid: its own tests run. The
aggregate consumer and Ash spike do not run, also when an affected ID has no per-ID
consumer. The actual Mix arguments are checked before the test stage to refuse missing root directory
coverage or filters other than the existing consumer-unit filters. The full-suite partition test checks the
ordinary root identities against those arguments. The report says so in its `LIMIT:` line, and the success marker is
`ELZOO PIECE CHECK PASSED (all ordinary roots; selected, not full; see LIMIT)`, distinct from the full,
part and affected markers. The queue requires the new marker exactly once on check-piece; an old, missing or ambiguous
marker is not qualifying evidence. No ExUnit test reads `docs/plans/release-plan.json` or the two plan views:
`scripts/check-roadmap.py` checks them in the plan job.

**Consumer of a changed Piece (ELZ-153, owner decision on issue #328; ELZ-463).** Each ready Piece that the change
touches (a ready ID at the head) and that has no per-ID consumer in the inventory
(`Elzoo.CheckSelection.consumer_ids/0`) runs once in a copied consumer of its own, whether or not it was ready at
`BASE` (ELZ-463; before it, only an added Piece did). `piece_changes` still reports the added IDs (key `added`: no
`pieces/<id>/piece.json` at `BASE`, or a status other than `ready` there). The export of the dependency closure is
planned, written and compiled as for every consumer (`assert_cure_consumer`). The inner `mix test` gets only the test
files of the changed ID: the `*_test.exs` files below `test/` in the `files` list of its `piece.json`. The test files
of its dependencies are copied and not loaded. `export_test.exs` holds one test with the tag `new_piece_consumer` for
each ready ID outside the inventory, `test/test_helper.exs` excludes that tag, and piece mode and affected mode pass
`--include new_piece_consumer:<ID>` for the changed ready IDs of their diff (affected mode also when a shared path
selects everything). The full check and its five parts have no base and never run these tests (the aggregate shards
hold every ready Piece). A dependant gets no such consumer. The report names the IDs in its line `Changed ready IDs
without a per-ID consumer, ...`.

**Warnings in the copied consumer (ELZ-463).** Every copied consumer compiles with
`elixirc_options: [warnings_as_errors: true]` (`Elzoo.CureConsumerCase.project/3`) and runs `mix test
--warnings-as-errors` (both test commands of `run_consumer_suite!/6`, with and without `--slowest-modules`; the
compile-only run of the whole-catalogue test is `mix compile --warnings-as-errors`), and the copied Cure compiler fails
on a Cure warning under that option. So a call into a module
that the copied closure lacks, an "is undefined" warning in the root-free consumer, fails the consumer suite.

Each of these tests has a limit of 300 s, the value that ELZ-062 set for `assembly/durable-job`, unless the table of
per-ID entries in `Elzoo.CheckSelection` (`lib/elzoo/check_selection.ex`, `own_consumer_limits/0`) gives its ID its own
limit (ELZ-463, #1302). Each entry holds the ID's measured own-consumer total and its limit. The limit is the largest
of 300 s, the longest limit that one test of the Piece declares, and twice the measured total, rounded up to whole 5
minutes, and at most 3,600 s (half of the hosted `check-piece` job's 120 minutes). The comment above the table records
the measurements. A guard test in `test/export_test.exs` recomputes each entry's limit and fails when it differs, when
an ID outside the table declares a test limit above 300 s or a test without a bound, or when a limit is above the cap.
It reads each test's `:timeout` tag as ExUnit compiled it, not the source: from the loaded modules in a full check or
one of its parts, and otherwise from a child VM that compiles the test files with ExUnit started but running no test
(`Elzoo.CureConsumerCase.declared_timeouts/3`; the two-argument form remains available).

**Catalogue timeout metadata guard (ELZ-587, #1515).** The guard is not a copied consumer: even an
audit-log-only selection checks every ready ID outside the per-ID inventory. The loaded modules
supply their compiled tags without another compiler; all missing files go together into one owned
Mix child in the same test build, with no test-body execution. Its serialized map pre-seeds entries
for requested files with no explicit tag, so the map's keys alone do not show compilation.
Independently require equality of the actual pinned compiler's completed-file set with the requested
missing-file set before using its metadata. The child remains subject to the guard's owner limit
and existing process-tree cleanup. The guard's bounded retained progress covers inventory, lookup,
pre-child, launch/start, require (including group type checking), file completions, tag collection,
map write/readback and calculation. The final or owner-terminated line reports counts, elapsed
times, last observed completion and limited remaining/long-running file samples; these are
observations, not a diagnosis of a particular file. The opt-in
`ELZOO_TIMEOUT_GUARD_PROFILE=true` diagnostic adds the compiler's cycle/group timings and the
four slowest observed safe relative file labels. Neither the per-ID table nor the default or
inner-test budgets change.

The historical narrow check-piece run 47548971718 attempt 1 (3ed12e0d, job 145764493463)
passed, while 47550868097 attempt 1 (433618c6, job 145770780212) exceeded 120 s waiting for
the metadata child in `owned_cmd/3`. Both tested the same catalogue workload (126 IDs,
205 manifest-listed tests, three audit-log files selected). The earlier run's whole suite
took 202.2 s and the failed one's 301.7 s; these are not measurements of the guard itself.
The failed guard's true completed duration is unknown: 120 s is a censored lower bound,
and the internal compiler phase was not logged. The earlier older-seed probe was only
diagnostic, not sizing evidence, because it produced undefined-code warnings.

The local sizing checkout combined the ELZ-582 review head `904384d6`, main `42735d3b`
and the ELZ-587 progress/coverage implementation (measurement revision `88d9190e`).
On pinned Elixir 1.20.5 with four online schedulers the normal compiler command
`MIX_ENV=test mix compile --warnings-as-errors` rebuilt 335 production files from the seed
and regenerated the project with exit 0. The production source inputs were unchanged by the
subsequent merge of these dependency and main revisions; rerunning that exact compiler command
at the sizing revision exited 0. The child used the same test environment, project and build,
with `mix run --no-compile --no-start --no-deps-check` and no alternate build path.
All six completed sizing child compilations reported zero compiler warnings, including zero
undefined-code warnings.

The representative selection was computed with
`s = Elzoo.CheckSelection.piece(Elzoo.Registry.load!(), %{pieces: ["state/audit-log"], added: []})`.
The focused command was `mix test --warnings-as-errors --only timeout_guard --repeat-until-failure 2`
with `s.test_paths`. The normal command was `mix test --repeat-until-failure 2` with the exact
`Elzoo.CheckSelection.test_args(s)`: warnings as errors, exclusions for both aggregate tags and
all 28 skipped per-ID consumers, inclusion of `new_piece_consumer:state/audit-log`, and the
following paths: `pieces/state/audit-log/test`, `test/registry_test.exs`,
`test/install_configuration_test.exs`, `test/elzoo_take_task_test.exs`,
`test/cure_record_tags_test.exs`, `test/export_test.exs` and the three
`test/consumer_group_[abc]_test.exs` files. Both launches completed an initial run and two repeats
(exit 0); each normal repetition ran 114 tests, with a disposable PostgreSQL service and
the application role configured. No shared-harness diff was classified as Piece-only.
An earlier normal invocation omitted the application-role environment variable, invalidating
the database setup; it was not counted as a successful repetition. All six successful guard
measurements had 126 IDs, 3 loaded files and the requested 202 missing files independently
observed completed by compiler callbacks (563 modules). The child profile separated compile and
group type-check time; loads are sampled just before inventory and after calculation, while total
includes real fixture setup. Durations in the table are milliseconds.

| Run | One-minute load start → end | Fixture setup | Launch / child startup | Require | Compiler cycle / group type-check | Collect / write / child exit / readback | Guard total |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Focused 1 | 1.79 → 3.60 | 1861 | 704 / 497 | 71976 | 69859 / 2115 | 5 / 0 / 48 / 11 | 75114 |
| Focused 2 | 3.40 → 4.21 | 1754 | 708 / 477 | 73296 | 70718 / 2576 | 2 / 0 / 59 / 11 | 76320 |
| Focused 3 | 4.21 → 4.44 | 1797 | 639 / 467 | 72161 | 69757 / 2402 | 2 / 0 / 52 / 11 | 75141 |
| Normal 1 | 2.11 → 3.61 | 1796 | 692 / 457 | 72490 | 70186 / 2302 | 5 / 0 / 48 / 12 | 75513 |
| Normal 2 | 2.20 → 3.73 | 1771 | 649 / 466 | 72495 | 70262 / 2231 | 2 / 0 / 62 / 11 | 75469 |
| Normal 3 | 2.26 → 4.12 | 1784 | 655 / 470 | 72615 | 70498 / 2115 | 2 / 1 / 50 / 11 | 75600 |

Inventory, lookup, pre-child setup and calculation together took at most 13 ms.
The four slowest compile-file observations in these runs (parallel, not additive):
`pieces/assembly/run-engine/test/elzoo/run_engine_test.exs`: 43.974–46.214 s; `pieces/state/artifact/test/elzoo/artifact_test.exs`: 12.414–12.972 s; `pieces/assembly/checked-command/test/elzoo/checked_command_test.exs`: 11.537–12.204 s; `pieces/state/artifact/test/elzoo/artifact_postgres_test.exs`: 8.743–9.277 s. No long-running file remained at completion.
The samples identify compilation rather than metadata calculation as the expensive phase; they
do not diagnose which phase or file was active in the original hosted failure.

A separate all-loaded focused run of `mix test --warnings-as-errors --only timeout_guard`
with the required disposable-service environment passed (1 test, 6,256 excluded). It observed
126 IDs, 205 loaded files, zero missing files and no child launch. Its guard total was
1,905 ms (1,887 ms fixture setup, 16 ms loaded-tag lookup, 2 ms calculation); the 130.9 s
whole suite included compilation of the test suite and is not the guard's time.

The guard alone now has an explicit `@tag timeout: 300_000` ms, pinned by a separate test.
The six sizing runs above are on the revised ELZ-582 holder; none reached 120 s,
so no temporary diagnostic ceiling was used. An earlier clean focused repeat
on the previous ELZ-582 review head measured 83.631, 79.192 and 83.273 s; those completed
observations provide additional headroom, but not the final implementation measurements.
The slowest completed observation was 83.631 s (twice that is 167.262 s).
The unchanged workload also exceeded the historical 120 s bound, so the chosen whole-minute
limit must be strictly greater than 240 s as well as at least twice the slowest measured total.
The resulting 300 s is the first whole-minute limit satisfying both conditions, within
the hosted 120-minute check-piece job. It is not the copied-consumer default reused as a rule.
A post-limit focused narrow run with the real fixture-setup holder and the final tag passed:
75.579 s guard total, 72.532 s require, all 202 requested files compiled, zero compiler warnings.

When the own consumers of one small gate add up to more than 3,600 s, `mix check --piece` prints
`ELZOO OWN CONSUMERS OVER BUDGET: <s> s > 3600 s ids=<IDs>` (as a `::warning` line in a hosted run) and runs them
anyway. Inside the copied consumer each test still stops at its own declared limit; a consumer that exceeds its
own-consumer limit still fails. The ELZ-153 basis of the 300 s default follows. The basis is the rule of the task and one measurement. The rule: the largest measured total decides; at most
80 s keeps the default limit of 120 s, more than 80 s and at most 200 s gives 300 s, more than 200 s delivers nothing
(80 s and 200 s are two thirds of the limit above them: a margin for a slower hosted runner, not a measured ratio).
The measurement: five existing IDs that stand for a new Piece, three runs each, one at a time, on a developer host.
These numbers are not evidence of the hosted time. `total` is the whole consumer test (the line
`ELZOO TIMING consumer=<ID> total`); the step times are those of the first run. The two last columns come from the
summary line of the inner `mix test`, which was printed for the measurement only: the delivered code does not print it.

| ID | Pieces in the closure | total, three runs (s) | `consumer_mix_test` (s) | of it the inner tests (s) | inner tests |
| --- | --- | --- | --- | --- | --- |
| `assembly/run-engine` | 28 | 90.5, 90.7, 90.0 | 90.0 | 71.6 | 52 |
| `assembly/http-job` | 17 | 58.4, 57.4, 58.2 | 57.9 | 44.5 | 37 |
| `workflow/agent-loop` | 27 | 21.3, 21.3, 22.5 | 20.0 | 4.7 | 23 |
| `integration/ai-token-count` | 16 | 19.1, 19.8, 20.1 | 17.8 | 3.8 | 11 |
| `workflow/context-compaction` | 19 | 14.1, 14.7, 14.8 | 13.7 | 0.08 | 2 |

The largest total is 90.7 s: above 80 s and below 200 s, so the limit is 300 s. `plan_write` took 0.1 s and
`runtime_vm` 0.4 to 1.1 s in each run. With the tests of the whole closure, the same five IDs took 257.5, 132.3,
102.2, 89.6 and 84.4 s (ELZ-152, one run each). The other 61 ready IDs outside the inventory are not measured.

**Workflow.** The plan job runs the step `Classify a Piece change` (`ci-change-class.py github-piece`, output
`piece_only`) after `Classify the change`. The step `Plan the work jobs` writes `piece=true` and `run=false` only
when the full check would run, the change is Piece-only and the event is `pull_request`. A push to `main` and a
`workflow_dispatch` run never get the small gate. With `piece=true` the work jobs are skipped and the job
`check-piece` runs `sh scripts/run-ci-check.sh --piece HEAD^1` (the first parent of the merge checkout is the base).
It has the header, the PostgreSQL service, the runtime libraries, the S3 test server, `setup-beam`, the dependency
cache restore and the hosted-runner identity step of a work job; it saves no cache. `check-hosted` keeps its name
and accepts three shapes: full (every work job green, `check-piece` skipped, prints `ELZOO CHECK PASSED`), small
gate (`check-piece` green, every work job skipped, no full marker) and skipped (docs-only or a logged push skip).
The plan log has the line `ELZOO PIECE PLAN: piece=<true|false> piece_only=<...>`. The guard
(`scripts/check-ci-runners.py`) pins the new job, its step, the classification step, the plan output and the
aggregating text, and it rejects the piece marker on a workflow line.

**Queue.** `scripts/merge-queue.py` reads the whole job unit of a run (six jobs when the small gate came; since
ELZ-542 the fixed jobs and the aggregate shard jobs, see "Aggregate shards"). It accepts the small gate (mode `piece`) only for a
`pull_request` run on the exact head in which `check-piece` ran on a hosted runner in this attempt with its step
`Run the small gate` green and the piece marker as a line of its own; the work jobs were skipped; the plan job
passed both classification steps and printed `ELZOO PLAN: run=false ... docs_only=false` and `ELZOO PIECE PLAN:
piece=true piece_only=true`; and no full, part, docs-only or affected marker is present. Then the queue's own copy
of the classifier must say Piece-only for `git diff main...head` on the fetched refs (`piece_only_change`), once after
the evidence and once right before the merge. If not, the queue dispatches a full run, and a dispatched run never has
the piece shape. The merge line ends with `mode=piece (small gate; the full check is the push run on main)` and
names `check-piece`. The queue requires that `main` is not frozen (before the evidence and before the merge). It does
not wait for the push run of the current `main`, unlike the documentation-only path for a change that is not
text-only (ELZ-554).

**Outstanding window (ELZ-120).** Before accepting Piece evidence and again immediately before merging, the queue
walks canonical `main`'s first-parent chain to the nearest commit whose latest push run of `symbolic-check.yml` on
`main` completed successfully. It counts **all first-parent commits** after that covering SHA, not only Piece merges:
counts 0 through 4 allow the next small-gate merge; count 5 or greater refuses, naming the covering SHA and count.
A newer successful covering push reopens the window. Second-parent ancestry is not coverage. Missing or unreadable
evidence fails closed; a failed or unfinished latest run or rerun cannot supply coverage through an older success on
that SHA. Window refusal stops rather than dispatching a full run. Existing full-run adoption, dispatch behavior,
documentation-only checks and the red-main freeze rule are unchanged; full evidence remains usable for repairs when
the freeze rule permits them. Local queue tests exercise these decisions, not live dispatch. Production dispatch
evidence uses the separately authorized reviewed implementation PR; the PR #219 six-proof hold remains.

**Push run.** `scripts/ci-skip-decision.py` never skips the full check on the evidence of a run in which
`check-piece` ran, also when the merge is classified as documentation only. So each small-gate merge gets the full
check on `main`.

**Limits.** The small gate is a selected check, not the full check. The aggregate shards, the root tests that are
not in the list (for example a root test that loads a Piece example or module directly) and the Ash spike run only
in the full check on `main`. One thing about the export stays unseen before the merge (ELZ-153, ELZ-463): in the
consumer of a changed Piece the tests of its dependencies do not run; their sources are copied and compiled. The
aggregate shards of the full check cover it.
Measured for ELZ-219 on 2026-11-15 at commit `25d7c8edcb36` (`origin/main`): one launch of
`mix test test/export_test.exs --only new_piece_consumer` on a developer host that ran other Mix workers at the same
time (a developer-host time, not a hosted time). It selected the 80 tests that the count predicts (108 ready entries,
28 per-ID consumers). 79 passed and 1 failed: `assembly/run-engine`, a `deadlock_detected` error of the PostgreSQL
database inside its inner run (issue #505); the same ID passed alone on the same commit (141.1 s), and the tests of
its Piece pass in the root project. The largest total was 125.3 s (`runtime/lua-sandbox`); no ID is above the limit of
300 s, which is unchanged. The launch took 2088.6 s. One run on one host is not a proof of the copy.
**Residual risk:** the freeze rule ignores a first attempt of a push run in progress, so
small-gate merges can land before the first full run of `main` after them reports, within the window above. Counting
every first-parent commit is conservative and can pause earlier than counting only Piece merges. A red full run then
freezes the next merge, and the coordinator repairs forward from the pull request bodies
([coordinator](13-coordinator.md)); the coordinator also waits for a green `main` before each publication that is not a text-only change. The hosted time of `check-piece` is not measured yet. Locally the mode took 253 seconds for a one-file change
in a leaf Piece and 376 seconds for a one-file change in `core/port` (10 affected ready IDs); most of it is the root
test list.

## Timing lines in CI logs (ELZ-045)

`mix check` prints `ELZOO STAGE <name> start|end utc=... elapsed=...` around format, compile,
ledger, Ash spike, registry load and the root suite. The consumer harness (`Elzoo.CureConsumerCase`
since ELZ-049; `test/export_test.exs` before) prints
`ELZOO TIMING consumer=<id|aggregate(N)> <step> seconds=...` for each copied consumer. Steps are
`plan_write`, `consumer_mix_test`, `runtime_vm` and `total`.

Mix compiles the project before it loads the `mix check` task, and runs each task once, so the
`compile` stage brackets a no-op and reads about 0 s. The pre-task work (VM boot, `deps.loadpaths`
and the compile) is the gap between the `Run mix check` step `started_at` in the jobs API and the
`format start` stamp: 110 s on machine A, run 42404495544. The OTP-only `runtime/unit` test prints
one `consumer_mix_test` line only. Timing lines can share a line with ExUnit progress dots, so
match them without a `^` anchor.

These lines are monitored behavior from a monotonic clock. They prove nothing about correctness.
They add no stage, test or assertion. Queue time is not part of any line. Compare runs only on the
same SHA and the same runner.

One full `mix check` on a developer host (2026-11-15, main at `4306a0c`, exit 0) started 117
Erlang VMs: the `mix check` VM 1, the Ash spike 2, the copied-consumer harness 64 (32 inner Mix test
starts, 31 runtime VMs and 1 install-configuration start), helper VMs of tests inside consumers 11,
helper VMs of root tests 12, scratch-copy tests 24, one provider consumer 3. Of these, 38 start Mix
and 79 a bare VM. The median start was 0.617 s for Mix (`mix run --no-start --no-compile
--no-deps-check -e ''` in the root project) and 0.234 s for a bare VM (`elixir -e ''`), 20 runs each. The estimated share is (38 x 0.617 s + 79 x 0.234 s) / 2615.6 s, the time of the last
`ELZOO STAGE end` line, which is 1.6 percent. This is an estimate: it counts the start of a VM and not
the work that a consumer VM does to load and check its project, and the medians were taken on an idle
host after the run. Decision: under 3 percent, closed with the number; no task. The launches were
counted at `erlexec` in a copy of the toolchain, because the VM puts its own `erts/bin` before `PATH`
and an `erl` script on `PATH` sees only the first launch.

## Concurrent database-free consumers (ELZ-049)

The copied-consumer tests share one harness, `Elzoo.CureConsumerCase` in
`test/support/cure_consumer_case_test_helper.exs`. The 23 consumers whose copy closure names no PostgreSQL
provider (`postgrex`, `ecto_sql`, `oban`) include 22 defined in three modules with `async: true`:
`test/consumer_group_a_test.exs`, `_b_` and `_c_`, and one defined in the serial
`Elzoo.ExportTest` module (ELZ-582). ExUnit runs async modules at the same time
and tests inside one module in sequence. `test/test_helper.exs` sets `max_cases` to
`System.schedulers_online()`; this caps every async module in `test/` and `pieces/`, not only the
consumer groups. With `+S 4:4` on machine A the cap is 4, so all three consumer group modules run
at once (the module count is the bound there); with `+S 2:2` on machine B the cap is 2, so
at most two consumer VMs run at once (the cap is shared with the other async modules). The groups are explicit lists originally balanced by the
measured `total` seconds on main `0a42370`. The five PostgreSQL consumers and the
aggregate consumer stay in `test/export_test.exs` with `async: false`, because the CI job prepares
one disposable database. The OTP-only consumer and the plan/write tests stay there too.
ELZ-582 moves only `assembly/request-route-retry` to that module, after the async tests finish.
It remains database-free and in the `consumers` hosted part, not `consumers-db`.

Each per-ID test keeps its name and its `consumer_id` tag, so the affected mode (ELZ-038)
filters them with the same `--exclude consumer_id:<id>` arguments. The 22 concurrent tests have a
240 s limit (`Elzoo.CureConsumerCase.concurrent_timeout/0`); the serial database-free ID retains
its own measured finite limit. The sequential PostgreSQL consumers use 120 s, except the
300 s exceptions for `assembly/durable-job` and `integration/ai-text`.
Measured basis for 240 s: on machine B with three concurrent VMs, after about 30 minutes of
sustained load, `assembly/request-route-retry` rose from 35.8 s (sequential) to 99.1 s in the last
completed repeat, and two later repeats went over 120 s by an unknown amount (PR #90, run
42454973591, repeats 6 and 7). 240 s is 2x that 120 s lower bound. The same series on machine A
stayed at 123 to 125 s per repeat with 35.7 s for that consumer, which is consistent with a
slowdown of the two-core host under sustained load. The two-VM setup is to be measured by a later
repeat series, recorded in the PR. The selection test in
`test/export_test.exs` counts the 28 per-ID tests over the four modules, checks that
the concurrent groups plus the serial database-free and PostgreSQL lists equal
`Elzoo.CheckSelection.consumer_ids/0`, and checks that no database-free ID copies a Piece
with a PostgreSQL provider. It pins the serial ID's module and exact limit. That test needs the four modules loaded: run the whole suite, or name
the four files together.

Measured basis before the change, main `0a42370` on the first fast runner (job 128581094645): the 23
database-free consumers took 189.5 s in sequence; the root suite reported `Finished in 862.2
seconds`. Locally on the implementation branch, the three group files ran in 100.7 s wall time
for 205.0 s of summed consumer `total` time. Under concurrency a per-consumer `total` includes
contention, so it is not comparable with a sequential `total`; compare the root suite `Finished
in` and the stage elapsed on the same SHA and runner. CI before/after figures and the repeat
series are recorded in the ELZ-049 PR. The repeat series runs the three group files alone; in
`mix check` they also overlap the other async root and piece test modules, so the per-test
margin under full load is shown only by whole-suite runs. Three concurrent consumer VMs add
memory: compare the cgroup peak before and after on the same runner. The concurrency bound is
the module count, not a measured CPU budget; a passing repeat series is a finite sample.

### One database-free consumer in the serial lane (ELZ-582)

Issue #1461 recorded two 240 s outer timeouts in local affected gates. The preceding
planning took 1.6 s and 44.0 s; both stacks were inside the wait for the copied Mix VM.
The failed runs also overlapped the async skill differential (length-five comparison
chunks of 10,000 taking roughly 34–49 s). A successful retry took 53.0 s. The failed
runs are censored at the outer timeout; they did not identify a compile or test
deadlock, or measure a 240 s completion.

For named per-ID and own consumers, the diagnostic starts at entry to the real
CaseTemplate fixture setup, before creating/writing the destination or loading
the Registry. The other harness entry starts before export planning. It prints
monotonic phase start/end events for fixture setup, plan/write, post-plan setup,
child bootstrap, actual copied Mix compile and test execution, and the
compiler-free runtime VM (plus runtime
configuration where used). A marker at the copied Mix invocation opens the compile
phase; the real ExUnit `suite_started` event separates it from test execution. Some
test-file loading can overlap execution. The ordinary formatter, status, random
finished token, compiler checks, copied test set and PID-tree ownership remain.
The independently held bounded record keeps only phase durations, up to 16 safe
active test names and the slowest completed named test. Its holder monitors the
owner from its own initialization, reports on owner death and stops even if the
owner dies before installing its cleanup callback; the ordinary on-exit callback
joins the holder. This prints the retained diagnostic without arbitrary child
output, environment or temporary paths. The elapsed value is at the time of that
report, not an inferred duration from the outer timeout. A held actual fixture
setup checks retained progress and destination cleanup before any port or test body,
in addition to held planning, copied compilation and test execution.

Measurements (Elixir 1.20.5, pinned local checkout of 83dce24e with the same
diagnostic, four online schedulers and `max_cases: 4`, one ExUnit repeat launch
per series, three successful repetitions each). "Normal configuration" here
means the three concurrent consumer modules and the actual workflow/skill
differential module, plus the newly serial test for the after series. It is a
focused sample of the full/affected configuration, not a full gate time.
Seconds rounded to milliseconds; load is the one-minute host load at start/end.
These measurements start at export planning, before the review follow-up added
coverage of the preceding CaseTemplate fixture setup.

| Layout / run | Totals (s) | Copied compile (s) | Copied test (s) | Load start → end |
| --- | --- | --- | --- | --- |
| Old group A, alone | 38.983, 44.181, 41.471 | 13.784, 12.951, 13.602 | 23.735, 29.817, 26.581 | 3.66 → 5.36 |
| Old group A, normal configuration | 51.930, 59.233, 55.945 | 21.923, 24.290, 22.083 | 28.433, 32.233, 31.653 | 4.99 → 10.10 |
| Serial, alone | 32.317, 32.722, 32.173 | 9.834, 9.864, 9.866 | 21.590, 21.909, 21.409 | 1.59 → 2.10 |
| Serial, normal configuration | 32.433, 32.996, 32.312 | 10.139, 9.995, 10.060 | 21.410, 22.085, 21.373 | 4.60 → 2.69 |

All 45 tests in each normal-configuration repetition passed. Before the layout
change, the target's progress interval contained 18, 18 and 16 skill differential
chunk reports and four other completed consumer VMs in each repetition. After the
change every skill chunk and all 22 other consumer completions preceded the target's
plan start; zero overlap in each repetition. Host load varied, so the timing
difference is not a controlled estimate of the speedup attributable to placement.
The placement itself removes the measured in-gate overlap.

The slowest named test in all 12 repetitions was the runtime/adapter default OTP
nonreplying-server timeout case (5.000–5.001 s; its explicit 10 s test tag remains).
The closure's other inner tests keep the default ExUnit 60 s budget. Twice the
slowest post-layout total in the before/after comparison is 65.992 s. After the
review added real fixture-setup coverage, another one-launch serial repeat series
(with the actual inventory pin) passed all three repetitions: 43.423, 46.022
and 44.172 s total, including 2.469, 2.430 and 2.525 s fixture setup, respectively
(load 3.79 → 6.22, four schedulers). Each emitted the fixture-setup start/end,
plan/write, actual compile/test and runtime phases in one diagnostic. The largest
setup-inclusive measured total is 46.022 s, twice 92.044 s. The unchanged
240 s per-ID limit covers that margin and the unchanged largest individual
inner-test budget, over five times the observed maximum. It stays 240 s, not
the default 120 s; no other limit changed. This is not a guarantee under arbitrary host contention.
Separate GitHub-hosted consumer totals on recent successful runs
47402634424, 47536636036 and 47539223202 were 52.5, 68.6 and 64.6 s
respectively; the first splits into 0.5 s plan, 51.4 s copied Mix VM and 0.6 s
runtime VM. These runs precede the new compile/test diagnostic.

## Owned Cure compile fingerprint (ELZ-046)

`Mix.Tasks.Compile.Cure` writes `elzoo.cure.manifest` (format 2) with a sha256 fingerprint over
named inputs: the path and content of every owned `.cure` source, the nearest `Cure.toml` of each
source, the sorted source roots, the whole `mix.lock`, every file in the loaded Cure `ebin`, the
compiler module's own BEAM md5, and the Elixir, OTP and ERTS versions. The compile is skipped only
when the fingerprint matches, every listed BEAM exists and `--force` was not given; the log then
says `Cure sources unchanged (...); skipping N modules`. A mismatch on any named input, a missing
or malformed manifest, a missing BEAM, or `mix compile --force` recompiles everything.

Copied consumers carry the same compiler. Their first build starts from an empty `_build` and
always compiles; a later build in the same consumer skips under the same rule. The fingerprint
covers the named inputs only. It is not a proof that no other input exists. Negative controls live
in `test/compile_cure_fingerprint_test.exs`.

## Cure pin on the balungpisah fork (ELZ-047)

`mix.lock` pins Cure to `balungpisah/cure-lang` commit `208248063`, which is upstream `a004c335`
plus one import-resolution fix (see `docs/dependencies/forks/cure.md`). The first CI run on each
backend runner after this change restores the previous cache by prefix key, then `mix deps.get`
refetches Cure because `mix.lock` changed and Cure compiles from source once per runner; that run
saves a new cache. Later runs are warm. Compare consumer timings only between warm runs.

### Dependency cache (ELZ-043, ELZ-066)

The backend job restores with `actions/cache/restore` and saves with
`actions/cache/save`, both pinned at `55cc8345863c7cc4c66a329aec7e433d2d1c52a9`
(tag v6.1.0). The key is `elzoo-hosted-v1-<OS>-<ImageOS>-otp29.1.3-elixir1.20.5-<hash of the two
mix.lock/mix.exs pairs>`; the restore-keys prefix is the same without the hash. The key has no runner name: hosted
runners are interchangeable. The save step runs immediately after `mix setup`
succeeds and before `mix check`, only when the restore had no exact
primary-key hit (`cache-hit != 'true'`), using the restore step's
`cache-primary-key`. It runs on the same events as the job itself (push to
`main`, same-repository PRs, `workflow_dispatch`). A `mix check` failure, cancellation or timeout keeps the saved state;
a failed `mix setup` saves nothing. GitHub scopes caches by ref: a PR save is
visible to that PR only, while a `main` save is visible to every branch.

What is saved is the post-`mix setup` state (`deps`, `_build` and the spike's
`deps`/`_build`, `test` env). Files that `mix check` adds later are not in
a newly saved entry. Compiled Mix and Cure artifacts, including the root
application's BEAMs in `_build`, are restored only for the same OS image, OTP and Elixir versions; they are not a
substitute for the source-copy boundary.

Observed on the hosted runner (`mix setup` step; the cache restore itself took 1 to 2 s):

| Restore | Runs | `mix setup` |
|---|---|---|
| no entry for the prefix (first run after the key change) | 42517023581 (job 128842174590) | 617 s (10 min 17 s) |
| exact hit | 42520133125, 42521924097, pull request run 42518583815 | 2 s, 2 s, 5 s |

These are observations from listed runs, not a timing guarantee. A change of `mix.lock` or `mix.exs` makes one run take the
restore-keys prefix hit and pay an incremental `mix setup` plus one save (not measured here); a changed key prefix (`v1`)
or an evicted entry costs one cold run (about 10 minutes of `mix setup`).

Coordinator check after a lock change: `gh api
'repos/balungpisah/elzoo/actions/caches?per_page=50' --jq '.actions_caches[] |
select(.ref=="refs/heads/main") | {id,key,created_at}'` must list one `elzoo-hosted-v1-...` entry with the current hash
(and the pinned `elzoo-minio-...` entry of the S3 test server).

### Gleam compiler download (ELZ-060)

The Gleam job installs the pinned compiler (v1.19.2) with `spikes/gleam_ui/scripts/setup_gleam.py`, called
by `scripts/setup.sh` in the step `Install the pinned Gleam compiler` of `symbolic-gleam.yml`.
`setup-beam` installs only OTP there. Since ELZ-060 the archive comes from the release-asset API,
`GET https://api.github.com/repos/gleam-lang/gleam/releases/assets/<id>` with
`Accept: application/octet-stream` and the job's `github.token` (step `env`, read-only; the guard allows
`github.token` on that one step only, pins the step text, its position (right after `setup-node`) and its end, and
rejects `secrets`, `github.token`, `github[...]` and `toJSON(github|secrets)` spelled in any case and spacing
anywhere else in either workflow; this is a source-convention check, not proof against every YAML form;
`setup.sh` unsets `GITHUB_TOKEN` right after the download so `npm ci` and the Playwright install do not see it).
The API answers with a redirect to a
signed storage URL; the script follows it by hand, refuses any redirect that is not plain HTTPS (no user info, no
other port, no percent or backslash tricks) to `github.com`, `*.github.com` or `*.githubusercontent.com`, and sends
no `Authorization` header to the storage host. It checks
the pinned size and SHA-256 and stops on any mismatch or error; only HTTP 500, 502, 503 and 504 are retried (three
attempts, 2 s and 4 s waits). The API route can fail the same way as the browser URL: a reviewer saw HTTP 500 or
504 on about 9 of 10 requests from one machine between about 17:35 and 17:45 WIB on 2026-11-08, so a job can
still fail closed; a second source (a hash-verified mirror) is planned as ELZ-061.

| Platform | Asset ID | Size (bytes) | SHA-256 |
|---|---|---|---|
| Linux x86_64 (CI) | 633423401 | 10565692 | `2ba2afb66ca9f6dcc01a4a6e9169b6942963bad6483bec9571ddc078cfe6f41f` |
| Linux aarch64 | 633423257 | 10126116 | `d1d1a9d53f6b317c0563a4806873c8ccace54291ead023373728af379402d4f1` |
| macOS arm64 | 633423162 | 9234148 | `fa7c6113e162ab1d979f72e7dde3e907b87e4b30c518af178768e577d180324d` |
| macOS x86_64 | 633423317 | 9702221 | `c578192530507b868c4a6c8cb7ad5d2ab0830890257f41036f17c82853f19d05` |

The hashes are unchanged from the earlier browser-URL version; the asset IDs, sizes and hashes were read
from `GET /repos/gleam-lang/gleam/releases/tags/v1.19.2` on 2026-11-08 (the API `digest` fields equal the pins),
and the Linux x86_64 archive downloaded through the API had exactly the pinned size and hash. ELZ-425
re-verified v1.19.2 as the latest stable release and recomputed every SHA-256 on 2026-11-27 from the archives of
`https://github.com/gleam-lang/gleam/releases/download/v1.19.2/gleam-v1.19.2-<target>.tar.gz`; all four equalled the pins.

Reason: from about 16:20 WIB on 2026-11-08 the browser URL
`https://github.com/gleam-lang/gleam/releases/download/v1.19.2/...` answered `HTTP Error 504: Gateway Time-out`
from the job container (Gleam run 42467133717, job 128689127890, step `Run ./scripts/setup.sh`). That is the first
step of every Gleam job, and the merge queue needs a green Gleam run, so no pull request could merge. The same
URL answered 200 after 12 s from a developer machine at about 16:50 WIB, so the outage is intermittent or slow,
not proven fixed. `spikes/gleam_ui/scripts/test_setup_gleam.py` (21 tests, run by `check.sh`) covers the script with a fake
HTTP layer and a loopback redirect server (the target is never contacted): success, token only to the API host, checksum and size mismatch, 504 retries, no retry on other
errors, refused redirect hosts, network errors, archive shape and unsupported platforms.

Limits: this depends on `api.github.com` and the storage host that the redirect names; it does not show that the
browser URL works again. Without `GITHUB_TOKEN` the unauthenticated API rate limit (60 requests per hour per
address) applies. A changed pin (new Gleam version) needs new asset IDs, sizes and hashes in the script, this
table and the README. Platforms other than the four above stay unsupported.

## Runtime library fallback (ELZ-110)

`scripts/ci-install-runtime.py` keeps the existing apt update/install success
path and unchanged packages (`libncurses6 libsctp1 libssl3`). A primary apt
failure permits one fallback to `https://archive.ubuntu.com/ubuntu/`, then
`apt-get -o APT::Update::Error-Mode=any update` and one installation attempt.
A failed strict refresh never reaches installation using stale indexes; failed
fallback provisioning fails the job. This does not guarantee network availability.

The fallback update and installation read only the official Ubuntu stanzas
(ELZ-435): the helper generates them, with `URIs: https://archive.ubuntu.com/ubuntu/`
alone, into a temporary `.sources` file and passes `-o Dir::Etc::sourcelist=<that
file> -o Dir::Etc::sourceparts=<an empty temporary directory>` (`apt.conf(5)`;
`-` would resolve to `/etc/apt/-/`), so other stanzas of `ubuntu.sources`, other
URIs of an official stanza and other source files are not read, and an
unreachable third-party repository cannot fail the fallback. The update adds
`--no-list-cleanup`, so the cached indexes of the other sources are kept.

The supported configuration is Ubuntu 24.04's canonical
`/etc/apt/sources.list.d/ubuntu.sources`, read as bytes: ASCII only, LF line ends
(CRLF only when no bare CR remains), and no control byte but tab. Every line is
empty (the stanza separator), a comment (`#` and printable ASCII), a field
(`Name:` with no whitespace before the colon, then printable ASCII) or a
continuation (a space or tab, then printable ASCII); anything else, a repeated
field (names compared ASCII-case-insensitively) or any `Enabled` field is refused.
Recognized URI tokens are HTTP(S) Azure/archive Ubuntu endpoints or
`mirror+file:/etc/apt/apt-mirrors.txt` whose first mirror field is exactly such an
official URI (including the hosted `priority:N` form). No input text is copied: a
stanza with a recognized URI must have exactly single-line `Types` (`deb`,
`deb-src`), `URIs`, `Suites` and `Components` (tokens `[a-z0-9][a-z0-9.+-]*`) and
`Signed-By` (one absolute keyring path), and the helper writes a fresh stanza from
those validated tokens; any other shape, or no recognized URI, fails before the
fallback runs apt. Other stanzas are dropped. The installed source files and the
mirror file are not written.
This is not a general apt source parser. Apt retains repository/package
authentication; no insecure/trusted overrides, package pin or IP pin is added.

The helper must exist before runtime installation: backend checkout keeps its
position after database preparation, then the pinned runtime step immediately
precedes the intact S3 block. Those three libraries are not prerequisites of
database preparation. Gleam checks out before runtime installation and retains
working directory `/`, using the quoted absolute `GITHUB_WORKSPACE` helper path.
The guard pins those positions and the new simulated controls in the plan job;
runner identity, action/toolchain/container pins and required checks are unchanged.
Named local/hosted observations and limits are in [the work record](../work/ELZ-110.md).

## Hosted CI (ELZ-066, ELZ-069)

The owner decided on 2026-11-09 that the repository becomes public and that CI moves to GitHub-hosted
runners; both happened on that day (see "Flip record"). ELZ-066 added the hosted jobs next to the self-hosted ones,
chosen by a repository variable; ELZ-069 removed the self-hosted jobs, the runner roles, the `tier` input of the manual
run and the variable. There is one lane.

**Jobs.** At ELZ-069 `symbolic-check.yml` had five jobs (since ELZ-073: `check-plan`, `check-root`,
`check-consumers-db`, `check-consumers` and the aggregating job `check-hosted`, see "Parallel jobs (ELZ-073)") and a
sixth, `check-piece`, for the small gate; the current jobs are in "Current five-part full check"; `symbolic-gleam.yml` has one job, `gleam-hosted`. All run
on the one label `ubuntu-24.04`, without a job container. A push to `main`, a manual run
(`workflow_dispatch`), or a same-repository pull request follows the usual job selection. A fork pull request runs only
the two required jobs, which stop at the refusal step described below. The backend dispatch requires the current main
SHA and exact PR head SHA; it checks the head and ancestry, runs the whitespace and changed-Piece consumer checks
against that range, and the queue rechecks that main has not moved before merging. The Gleam dispatch has no inputs.
`scripts/check-ci-runners.py` pins their parsed job conditions and header values exactly: token permissions, time limit,
`ERL_FLAGS`, and for the work jobs the Postgres service container (image pinned by digest, health check; since ELZ-084
the pgvector image, see "PostgreSQL service with the pgvector extension (ELZ-084)"). It rejects
every other label (`ubuntu-latest`, larger runners, expressions), any `self-hosted` text, any `labels:` list on a job,
any workflow input beyond the pinned backend range inputs, any use of `vars` or of the former variable name `ELZOO_CI_LANE` (in any letter case, also in script
text and comments), a job container, and a job of any other name, so the removed shapes cannot return silently. The
plan job runs `python3 scripts/check-roadmap.py` (plain, offline), so a stale generated roadmap view fails
the check; the guard pins that step and the `Run mix check` step of every work job by their exact parsed values. The
first step of each job checks `RUNNER_ENVIRONMENT`, `RUNNER_OS`, `RUNNER_ARCH` and `/etc/os-release`. The dependency
cache key has no runner name: `elzoo-hosted-v1-<OS>-<ImageOS>-<OTP>-<Elixir>-<lock files hash>`.

**Structural workflow guard (ELZ-599).** The public
`python3 scripts/check-ci-runners.py` CLI re-enters the same interpreter
with `-I -S -B`, preserving its argument vector and fixture working
directory. It loads `scripts/ci-yaml-parser.py` relative to its own file
and calls ELZ-598's `load_pinned_yaml()`; verification of the exact offline
pin precedes any parser import. Missing or unusable pin is a failure.
There is no alternative parser or unvalidated line-shape path.

The guard's trusted policy fragments describe the two complete reviewed
workflows (not the candidate files). Shared step fragments, including the
root/spike BEAM pin used by Gleam, remain shared. The same safe pure-Python
YAML 1.2 parser constructs each candidate once as a single document and
constructs the fixed policy fragments. Compared values are typed: a
Boolean is not an integer or a quoted string. Compare mapping keys and
values and ordered step lists exactly, and the names and order of all
jobs (including both shard matrices); no unknown fields, jobs, steps or
workflows. The workflow must end with its jobs mapping and a job with its
steps sequence. Job conditions, dependencies, permissions, concurrency,
runner selectors, service/configuration, environment/defaults, exact
action pins, exact shell strings/expressions and all step conditions,
including the fork refusal, check-plan range and required-check
aggregation, are part of that comparison. Even the previously only
partially pinned setup/reporting steps and dependency cache are compared
as whole steps. The guard does not evaluate expressions or shell scripts.

The accepted subset is UTF-8 YAML with block mappings, scalar flow
sequences on one line, string keys, implicit string/Boolean/integer/null
scalars, single-line plain or quoted values and reviewed block scalar
content. Quoting a string value, reordering ordinary mapping keys,
moving the indentation uniformly, or adding harmless YAML comments may
preserve policy. Quoted keys, anchors, aliases, merge keys, explicit
keys/tags, flow maps, nested/multiline flow collections, double-quoted
escapes, multiline quoted/plain continuations, tab indentation, explicit block
scalar indentation indicators (not part of the reviewed scalar convention),
and explicit document markers/directives remain refused by the conservative
source convention: some distinctions are lost on construction. The
composer independently refuses unsupported tags, anchors/aliases and
non-string keys before safe construction; duplicate keys and multiple
documents are refused. Read at most 128 KiB plus one byte from each
regular workflow file, reject excess, and bound composition to depth 32
and 10,000 nodes per document; the latter bounds are checked before
unbounded construction/recursion. These bounds cover the current
workflows, not arbitrary valid YAML.

Retain intentional raw-source exclusions for `vars`, `ELZOO_CI_LANE`,
self-hosted spellings, token expressions and evidence markers (including
comments/script content); the permitted token locations and marker
scripts additionally have exact parsed pins. Source spans from the
composer identify job marker scopes using the same YAML 1.2 LF, CRLF and
CR line numbering; printable Unicode separators within comments are not
additional YAML source lines. For the two fork-refusing jobs,
retain the narrower convention of no nonblank text between the identity
script and the refusal step, even a YAML comment. This is source
restriction, not a general YAML or Actions expression evaluator.
The test suite exercises the actual CLI on disposable copies, keeps the
ELZ-598 pin/import tests and the previous policy refusal fixtures, and
adds unchanged-policy formatting, typed values, full-SHA replacement,
concurrency, input bounds and parse/pin refusal cases.

Limit: this is policy of the checked workflow structures, not proof of
GitHub-side settings, runner state, script behavior or end-to-end security.
Exact step comparison now also refuses extra workflow commands, but a
same-repository pull request still controls the called script contents;
the existing independent review, exact-head hosted gates and queue remain
necessary.

**Evidence.** The merge queue (`scripts/merge-queue.py`) and the push skip decision (`scripts/ci-skip-decision.py`)
accept a run when its job list holds exactly the jobs of one evidence unit, each once (at ELZ-069 the five jobs and
`check-piece`; since ELZ-542 see "Aggregate shards"), and every executed job has
`runner_group_name` = `GitHub Actions`, `labels` = `["ubuntu-24.04"]`, a `runner_name` of the form `GitHub Actions
<number>` and a green identity step (the other rules: "Coordinator merge queue"). The Gleam gate accepts exactly one
`gleam-hosted` job under the same rule. A run of a former shape (a job named `check-fast`, `check-any` or `gleam`, the single
`check-hosted` job of before ELZ-073, or any other job) is not evidence. Since ELZ-059 the evidence run is
the `pull_request` run of the exact head, which runs the full check; the queue dispatches (without an input) only when
GitHub started no such run.

**Flip record (executed by the coordinator on 2026-11-09 WIB, after hosted run 2 was green).** Order: the
public-surface scrub (ELZ-065) was merged first; all four self-hosted runners were unregistered, because a fork can
change a workflow file and target a runner that stays attached; the repository was made public with
`ELZOO_CI_LANE=hosted` kept set; one verification run was dispatched on `main` (run 42521924097). The coordinator
reported the flip at about 03:40 WIB; the GitHub API does not record the time of the visibility change. Settings read
back from the GitHub API on 2026-11-08 20:49 UTC (2026-11-09 03:49 WIB), except the protection row, which was read
again at 20:56 UTC (03:56 WIB) after the change described below:

| Setting | Value |
| --- | --- |
| Repository visibility | public |
| Self-hosted runners | 0 |
| `ELZOO_CI_LANE` | `hosted` at the flip; no workflow reads it after ELZ-069; deleted by the coordinator on 2026-11-09 at 08:12 WIB, after the push run on the ELZ-069 merge commit was green (reading it now returns 404) |
| Default workflow token | `read`; workflows cannot approve pull request reviews |
| Fork pull request approval | `all_external_contributors` (every outside contributor needs approval before a workflow runs) |
| Branch protection on `main` | required status checks `check-hosted` and `gleam-hosted`, strict (up-to-date) off; re-enabled by the coordinator after PR #132 (ELZ-059) merged on 2026-11-09, see below; no force pushes; no deletions; not enforced for administrators; no review requirement |

**Branch protection change (2026-11-09, between 03:49 and 03:56 WIB).** At the flip, branch protection required
`check-hosted` and `gleam-hosted` (read at 20:49 UTC). The coordinator removed that rule a short time later; the protection read at 20:56 UTC
(03:56 WIB) shows no required checks. The coordinator reported "about 04:05 WIB" for the removal; the API shows no
later time and does not record the removal itself. PR #122 was merged at 20:52:00 UTC (03:52 WIB); the API does not
show whether the rule was already gone then (administrators are not enforced). The
reason, as the coordinator reported it (the refusal is not recorded in the pull request timeline): the merge queue
cancels the duplicate `pull_request` run and relies on a `workflow_dispatch` run on the exact head as evidence, and
GitHub does not count a `workflow_dispatch` run as a status of the pull request, so the queue's merge of PR #122 was
refused with "the base branch policy prohibits the merge". ELZ-059 (#99) makes the `pull_request` run the evidence that the
queue adopts. PR #132 (ELZ-059) was merged at 04:59:22 UTC (11:59 WIB) on 2026-11-09, and the coordinator then
re-enabled branch protection requiring `check-hosted` and `gleam-hosted`. Read back through the API shortly after the
merge (before 05:02 UTC): required checks `check-hosted` and `gleam-hosted`, strict (up-to-date) off, because the queue
merges `main` into the branch itself. Between the removal (03:49 to 03:56 WIB) and the re-enabling, `main` had no
required checks, and the merge queue with its evidence rules was the only gate. Administrators are not enforced
either way. The API does not record the time of the re-enabling.

**Organisation runners.** The organisation `balungpisah` still has 2 offline self-hosted runners in its Default runner
group. The group does not allow public repositories (`allows_public_repositories: false`), which keeps them away from this
repository. Do not switch that setting on.

**Fallback (decided 2026-11-09; order corrected after the independent review).** There is no switch back: ELZ-069 removed
the self-hosted jobs. If the hosted lane fails and cannot be repaired quickly, three steps, in this order:
1. Make the repository private (the owner's action). A self-hosted runner must never be registered while the repository is
   public: a fork pull request can change a workflow and reach an attached runner.
2. Register the self-hosted runners with the roles that the documentation before ELZ-069 describes (git history), and create
   the repository variable `ELZOO_CI_LANE` with the value `self` (it was deleted on 2026-11-09).
3. Merge a revert PR of the ELZ-069 change (it restores the self-hosted jobs, the guard rules and the lane variable). Run the
   merge queue from the revert's own checkout, because the queue on `main` accepts hosted-job evidence only and would send
   no `tier` input; the revert's own `scripts/merge-queue.py` matches its workflow.
The revert is the rare path: the hosted lane carried every merge from 2026-11-09 WIB. If required checks are set again
(ELZ-059), they name the hosted jobs, so a return to the self-hosted lane also needs the required checks changed.

**Fork pull requests (ELZ-495).** The required jobs `check-hosted` and `gleam-hosted` check runner identity
first, then fail in `Refuse a fork pull request` when the head repository differs or is missing. GitHub counts
a conditionally skipped job as passing a required check. GitHub also runs the pull request's workflows, which
a fork can edit. Branch protection therefore restricts merges into `main` to the queue identity and applies
to administrators. The queue refuses forks and checks repository settings at startup and before merging.
The coordinator runs `python3 scripts/merge-queue.py --check-settings` for a standalone settings check. The queue
identity must also refuse fork pull requests when using the publication merge path.

**Current settings (ELZ-495).** The coordinator updated branch protection on 2026-12-04 and read back these settings.

| Setting | Value |
| --- | --- |
| Required status checks on `main` | `check-hosted` and `gleam-hosted`, both with GitHub Actions `app_id` 15368 |
| Require branches to be up to date | Off (`strict: false`) |
| Enforce for administrators | On |
| Restricted users | One, the authenticated queue identity returned by `GET user` |
| Restricted teams and apps | Both empty |
| Required pull request reviews | `null` |
| Allow force pushes and deletions | Both off |
| Required signatures and linear history | Both off |
| Required conversation resolution | Off |
| Branch lock and block creations | Both off |
| Allow fork syncing | Off |
| Fork pull request approval | `all_external_contributors` |

The standalone `python3 scripts/merge-queue.py --check-settings` check returned `ELZOO SETTINGS OK`.

The owner rejected a required approving review. The queue identity opens the pull requests, GitHub refuses
approval by the author, and independent reviewers record their verdicts in comments.

**Time limit.** The work jobs have `timeout-minutes: 120`, the plan job 20, the spike job 30 and the aggregating job 10. A cold-cache run on a comparable 4 to 5 vCPU machine took
72 minutes (see "History"), and the first run on `main` starts with an empty `elzoo-hosted-v1` cache.

**Resource report.** On a hosted runner there is no job container, so `scripts/sample-ci-cpu.py` reads the cgroup of
the whole VM (Postgres included) and its "job container cgroup" label is not exact; `memory.peak` is not available
there and the report prints "cgroup memory peak unavailable". Use the host lines (`/proc/meminfo`, load, `nproc`) for
hosted numbers.

**Measured figures (rehearsal and verification in this repository, 2026-11-09 WIB; times in UTC from the job records).**
All hosted jobs ran on `ubuntu-24.04`. The backend job reported `BEAM schedulers=4 online=4`; the Gleam job is set to `+S 2:2` in `symbolic-gleam.yml`.

| Run | Job | Caches | Job time | `mix setup` | `mix check` | Root suite | Result |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Run 1, dispatch on `main` at 48462d4: run 42517023581 | `check-hosted` 128842174590 | cold (S3 binary and dependencies) | 33 min 7 s | 10 min 17 s | 21 min 14 s | 1139.0 s | 641 of 642 passed; `http_job_test.exs:472` failed |
| Run 2, same commit: run 42520133125 | `check-hosted` 128851610565 | warm | 18 min 38 s | 2 s | 17 min 28 s | 932.0 s | 642 passed, `ELZOO CHECK PASSED` |
| Verification run after the flip, dispatch on `main`: run 42521924097 | `check-hosted` 128857085850 | warm | 13 min 39 s | 2 s | 12 min 46 s | 695.2 s | passed, `ELZOO CHECK PASSED` |
| Pull request check of PR #123 (affected mode): run 42518583815 | `check-hosted` 128846911946 | dependency cache warm | 22 min 19 s | 5 s | 21 min 5 s | 1132.7 s | passed (`ELZOO AFFECTED CHECK PASSED`) |
| Run 1 and run 2 Gleam: runs 42517027888, 42520136422 | `gleam-hosted` 128842186520, 128851620715 | none | 59 s, 60 s | | `./scripts/check.sh` 7 s and 5 s | | passed |

The S3 test server step took 1 s in all three dispatch runs (restore of the pinned binary 1 s on a cache hit; the cold run
saved it in 2 s). Before `mix setup` the cold run spent 1 min 26 s on the job start, service containers, runner
identity gate, host report, libraries, PostgreSQL role and database, checkout, six check and test scripts, the decision
step, the S3 steps, setup-beam, the BEAM report, the dependency cache restore and `mix local.hex`/`mix local.rebar`. The
root suite took 1139.0 s, 932.0 s and 695.2 s in the three full runs on the same commit, so expect a wide spread (the fastest was 61 percent of the slowest).
A job started 3 s after its dispatch (run 2). The self-hosted figures (see "History" and git history) were measured
in different modes and are not directly comparable.

**Limits.** The first two rows come from the rehearsal before the flip (the repository was private, as the coordinator
reported; the API does not record the time of the change), the third from the first run after the flip, all on the same
commit of `main` (48462d4); a public repository may differ. `http_job_test.exs:472` ("real Oban job completion and cancellation are job
control, not provider rollback") failed once in run 1 and passed in run 2 on the same commit: it looks timing-dependent
(one failure and two passes; not measured further) and not like a lane defect. Hosted minutes are free for public repositories. Self-hosted runners must never stay attached
to a public repository.

## Advisory native ARM64 feasibility (ELZ-600; study only)

**Recommendation (2026-12-06): no-go for activation now.** An optional hosted
ARM64 lane could expose architecture-specific failures earlier, but it does
not provide more required x64 capacity. The historical ELZ-041 pilot in #70
established feasibility for its then-current native ARM64 snapshot; neither
that result nor the artifact inventory below is evidence of present Elzoo
correctness, capacity or speed. Current Check and Gleam jobs remain exclusively
on the reviewed x64 `ubuntu-24.04` runner. AGENTS.md forbids adding a
self-hosted runner or changing `runs-on`; any advisory implementation or
pilot requires a separate owner-approved policy decision and a published
task, and #70 remains open pending that decision. No pilot was run for this
study.

Applicability to Linux AArch64 on Ubuntu 24.04, inspected against the pins at
`4c973fd8e876b5e7ed5bc4f53fa878dba1f550de` (the Check and Gleam
workflows, `mix.exs`, `mix.lock` and the spike lockfiles). **Supported**
means a documented platform or an exact artifact entry exists, not that it
was installed or passed here; **unsupported** means a current pin or helper
cannot be used as written; **unknown** means evidence is missing.

| Input / exact pin | Applicability | Evidence and prerequisite |
| --- | --- | --- |
| Standard GitHub-hosted `ubuntu-24.04-arm` | Supported | [Runner reference](https://docs.github.com/en/actions/reference/runners/github-hosted-runners) lists native arm64 public runners with 4 vCPU, 16 GB RAM and 14 GB SSD; [image inventory](https://github.com/actions/runner-images/blob/main/images/ubuntu/Ubuntu2404-Arm64-Readme.md) reports Ubuntu 24.04.5 image 20261129.199.1 and Docker, gcc, g++, make and Node. The image label is rolling, not an immutable image digest. Actual allocation, queue time and free disk are unknown. |
| `setup-beam@54075bcc5e249e4758d363f27d099f55d843f124` (v1.24.1), OTP 29.1.3, Elixir 1.20.5 (OTP 29) | Supported | The [pinned action README](https://github.com/erlef/setup-beam/blob/54075bcc5e249e4758d363f27d099f55d843f124/README.md) lists arm64 and Ubuntu 24.04. Its [source](https://github.com/erlef/setup-beam/blob/54075bcc5e249e4758d363f27d099f55d843f124/src/setup-beam.js) selects arm64 by runner architecture and understands `ubuntu24-arm64`. The [Hex Ubuntu arm64 listing](https://builds.hex.pm/builds/otp/arm64/ubuntu-24.04/builds.txt) has OTP-29.1.3 with build digest `92f62a6f1404fac2d33fb121eaa5cd1713a1d74c21be238a94c76e9b3db65f6e`; the [Elixir listing](https://builds.hex.pm/builds/elixir/builds.txt) has v1.20.5-otp-29, digest `f424d6f0bb710a1d4898f2645d8ad6cab3f5eab8d71848c0dda2579d3a8e8a06`. Native BEAM boot and actual resolved tool versions still need a smoke run. |
| Runtime libraries `libncurses6`, `libsctp1`, `libssl3` (APT package names, not binary pins) | Unknown | Ubuntu lists [ncurses](https://packages.ubuntu.com/noble/arm64/libncurses6), [SCTP](https://packages.ubuntu.com/noble/arm64/libsctp1) and [OpenSSL t64](https://packages.ubuntu.com/noble/arm64/libssl3t64) for arm64. Ubuntu [announced migration](https://discourse.ubuntu.com/t/ubuntu-on-arm-summer-26-update/84872) to the main archive including a Noble backport; current [Noble](https://archive.ubuntu.com/ubuntu/dists/noble/Release), [updates](https://archive.ubuntu.com/ubuntu/dists/noble-updates/Release) and [security](https://archive.ubuntu.com/ubuntu/dists/noble-security/Release) indices list arm64 packages. The actual hosted source form, signed metadata and installation are untested. `scripts/ci-install-runtime.py` admits only its existing official direct/designated mirror forms and five-field stanza shape; a ports URI or new Architecture field is refused. Before an ARM lane, inspect the actual source form and ground any architecture-aware helper change in a separate approved task; never broaden admission by guess. |
| Cure 0.35.0 at `208248063d64e621782cd26dd30698ee42850a89` | Unknown | The pinned [Cure mix.exs](https://github.com/balungpisah/cure-lang/blob/208248063d64e621782cd26dd30698ee42850a89/mix.exs) compiles on BEAM, specifies pure-Elixir md and pure-Erlang toml rather than a mandatory native compiler NIF; the [optional SMT port](https://github.com/balungpisah/cure-lang/blob/208248063d64e621782cd26dd30698ee42850a89/lib/cure/smt/process.ex) needs native Z3 if exercised. No exact current ARM64 Elzoo compile/law/consumer result or solver requirement/availability established. Record whether any path invokes an external solver; verify the same compile and laws, not a weaker path. |
| Native root dependency closure: MDEx 0.14.9, mdex_native 0.3.4, rustler_precompiled 0.10.1; erlexec 2.6.0; Lua source `7579fc9d7ed90240487251dfb69168f8e64e9294` | Unknown | The official [mdex_native Hex archive](https://repo.hex.pm/tarballs/mdex_native-0.3.4.tar) contains checksum entries for NIF ABI 2.15 aarch64-linux-gnu (base, lumis and syntect variants); exact loading under OTP 29 is untested. [erlexec 2.6.0 source archive](https://repo.hex.pm/tarballs/erlexec-2.6.0.tar) supplies C++17 port source and uses the target compiler; [Lua source commit](https://github.com/lua/lua/tree/7579fc9d7ed90240487251dfb69168f8e64e9294) and Elzoo's `runtime/lua-sandbox` build use native cc/ar. The hosted ARM image lists these build tools, but native port/NIF loading, sandbox/process behavior and all other root/Ash lockfile transitive native paths need a native smoke and the same respective tests. No dependency change justified by metadata alone. |
| Gleam 1.19.2 | Supported | `spikes/gleam_ui/scripts/setup_gleam.py` already pins Linux/aarch64 musl [asset 633423257](https://api.github.com/repos/gleam-lang/gleam/releases/assets/633423257), size 10,126,116, digest `d1d1a9d53f6b317c0563a4806873c8ccace54291ead023373728af379402d4f1`; official asset metadata agrees. Actual download/checksum/launch and spike run unknown. |
| Node 26.13.1; `setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1` (v7.1.0) | Supported | [Release checksums](https://nodejs.org/dist/v26.13.1/SHASUMS256.txt) include linux-arm64 tar.xz, SHA-256 `89e1853138db51e8b82d3e98ba9c0d3f2956a28e5e55ea1b7e12d25aae92d5dd`. The [pinned action](https://github.com/actions/setup-node/blob/949feb2413d6458794dcd2491c4babbbce0c15c1/action.yml) defaults to system architecture. |
| Playwright 1.65.1 (Gleam browser spike) | Unknown | [Pinned browser inventory](https://github.com/microsoft/playwright/blob/v1.65.1/packages/playwright-core/browsers.json) names Chromium revision 1255, browser 159.0.8154.6. [Pinned download mapping](https://github.com/microsoft/playwright/blob/v1.65.1/packages/playwright-core/src/server/registry/index.ts) has Ubuntu 24.04 arm64 Chrome and headless shell paths; [system requirements](https://playwright.dev/docs/intro) list arm64. Exact browser fetch, native system dependencies and browser checks remain untested; no browser pin change established. |
| pgvector service `pgvector/pgvector:0.8.7-pg19-trixie@sha256:ace863afa68a13560603dc7366fad0adb4f5ddd0a21c8f06418195f32e03fa08` | Supported | All seven PostgreSQL service declarations use this one digest. The [registry manifest index](https://registry-1.docker.io/v2/pgvector/pgvector/manifests/sha256:ace863afa68a13560603dc7366fad0adb4f5ddd0a21c8f06418195f32e03fa08) (anonymous pull token; OCI index Accept header) was fetched and its bytes matched the pinned SHA-256. It contains linux/arm64 `sha256:7238ede62e99f6a4c83341bf901084a88994f65d0ab3d7857fbe77cd7bf8df89` and linux/amd64 `sha256:454ef8175fbb888961034dd4fa3a5334a138b277176052d32ab081ddc4d9f722` plus two unknown-platform entries, not executable platform variants. No digest change needed for availability; actual pull, health, migrations and consumers untested. No current Ubuntu job-container pin or second service-image digest. |
| MinIO `RELEASE.2025-09-07T16-13-09Z` | Unsupported | `scripts/ci-minio.py` hard-pins **linux-amd64** asset 404655976, 110,989,496 bytes, SHA-256 `7c5bd8512c6e966455b1d198209358b2d191c77a83ab377c4073281065fb855f`. The [upstream release](https://github.com/minio/minio/releases/tag/RELEASE.2025-09-07T16-13-09Z) separately lists [linux-arm64 asset 404655924](https://api.github.com/repos/minio/minio/releases/assets/404655924), 105,251,000 bytes, metadata digest `5c83cd2cf151717ba0243f73e1c7802ff36e272b67144bdd7f1f7d684fd6f03d`. Not a portable x64 pin or an approved new pin. Independently check the exact ARM artifact and license/support status, publish a platform-specific pin/helper task, preserve fail-closed size/digest/download checks and native health tests; no emulation. |
| Checkout 7.0.1 `3d3c42e5aac5ba805825da76410c181273ba90b1`, cache 6.1.0 `55cc8345863c7cc4c66a329aec7e433d2d1c52a9`; cache namespaces | Unsupported as-is for sharing compiled or MinIO data | [Pinned checkout](https://github.com/actions/checkout/blob/3d3c42e5aac5ba805825da76410c181273ba90b1/action.yml) and [cache restore](https://github.com/actions/cache/blob/55cc8345863c7cc4c66a329aec7e433d2d1c52a9/restore/action.yml) use Node 24. Action execution needs testing. Current dependency key and restore prefix include OS, fixed `ImageOS: ubuntu24`, OTP/Elixir and lock/manifest hash, but **not architecture**; they contain deps and _build for root and Ash, including native outputs. MinIO key is release plus amd64 digest. An advisory lane would need disjoint architecture-qualified keys **and restore prefixes**, matching ARM ImageOS and independently pinned MinIO digest/cache path; never restore x64 build or S3 binary data. Initially disable advisory cache writes to avoid evicting required x64 caches. |

**Resource/cost and approval.** [GitHub billing](https://docs.github.com/en/actions/concepts/billing-and-usage)
makes standard hosted public-repository compute free, not preferentially
scheduled or guaranteed capacity. [Actions limits](https://docs.github.com/en/actions/reference/limits)
give standard concurrency by plan (Free 20, Pro 40, Team 60, Enterprise 500),
six-hour maximum job execution, default 10 GB cache per repository and
plan-dependent artifact storage. Actual applicable account quota and contention
are unmeasured; additional jobs take slots from other work even when compute
is free. Do not use private or larger/paid runners, increase account quotas
or settings, or allocate hardware. Owner must approve a fixed resource
budget and the separate advisory runner policy; current Check/Gleam names,
required checks, guard and queue rules remain as-is in this study.

**Proposed bounded future measurement (not authorized by this task).**
First resolve the hard MinIO and cache prerequisites, and decide the runtime
source/helper question from official ARM source evidence. Publish separate
pin/helper changes if needed; no existing x64 behavior, required workflow,
tests, failure markers or trust rules may be weakened. Use a separate
non-required workflow identity with no dependency of Check/Gleam on its
result, same-repository trusted trigger only, read-only permissions and no
additional secrets. The guard must distinguish exactly this approved advisory
shape, and the queue must still admit only exact-head canonical x64 evidence.
Use an architecture-checked fresh hosted VM, isolated disposable DB and
loopback S3, same source SHA/locks, native executables, scheduler count and
test inputs as the x64 comparison.

Propose one 15-minute provisioning smoke per architecture (runner identity,
disk/RAM, compiler, OTP/Elixir, native dependencies, DB/S3 health, Gleam/Node).
If both pass, at most three matched cold pairs of one chosen current
root-a shard (including the same native tests or separately prescribed native
test subset on both), and at most one matched pair of the current Gleam job,
each job at most 60 minutes. Run one advisory job at a time and stop on any
provisioning failure, resource limit or pressure on required checks; total
advisory running budget at most 255 minutes, including smoke (same x64
comparison budget), with no automatic retries. Measure queue/setup/test and
wall times separately, CPU/memory/disk peaks, test/law counts and failures,
actual cache state (cold means no restore), and record ranges/medians only
for comparable completed pairs. A partial shard is not full Check evidence.
If useful, a later owner decision may admit broader/warm pairs; until then
no capacity, correctness or timing parity is claimed. Stop on completion or
budget expiry, cancel only pilot runs, remove disposable services and
temporary artifacts/caches, verify no processes or enabled advisory trigger
remain; no persistent runner registration. Revert only the pilot's own
separate approved configuration through normal review.

**Design controls (walkthrough only, not executable CI evidence).**

| Future scenario | Required outcome |
| --- | --- |
| Advisory pass, required Check/Gleam absent, failed, or wrong-head | Refuse merge; advisory success never satisfies Check or Gleam. |
| Advisory failure or cancellation | Cannot skip required x64 evidence, nor affect its result. Advisory itself is not a required gate. |
| Fork PR, or stale advisory/x64 candidate | No new fork trust; same-repository admission remains; queue requires existing exact-head, base and authenticated x64 evidence. |
| Advisory lane disabled | Required checks, x64 execution and queue admission unchanged. |

The decision remains no-go for activation pending owner-approved policy and
resource limits, separately reviewed MinIO ARM pin/bootstrap, architecture
cache isolation, source-form/runtime provisioning evidence, native BEAM/Cure
and dependency loading, actual service and browser checks, and the bounded
comparison. The metadata-supported pins above need not change merely
because the architecture differs; a failed exact-pin probe is evidence for
its own scoped repair, not permission to change pins here.


## Parallel jobs (ELZ-073)

This section describes the shape of ELZ-073; "Current five-part full check" above has today's jobs. One run of
`symbolic-check.yml` had five jobs on the same tree. The three work jobs ran at the same time; the root suite no
longer holds the copied consumers. Decision rule, set before the measurement (coordinator and owner, 2026-11-09): adopt the
shape only if the median warm wall time falls by 25 percent or more and the runner time rises by less than 60 percent. The
measurement passed the rule (tables below).

| Job | Does | Marker |
| --- | --- | --- |
| `check-plan` | claims check, guard and its tests, classification (ELZ-071), push-run skip decision (ELZ-058), roadmap views or the docs-only check; writes the output `run` | `ELZOO PLAN: run=<true or false> skip=... docs_only=...` and, for a documentation change, `ELZOO DOCS-ONLY CHECK PASSED` |
| `check-root` | `mix check --part root`: format, compile, ledger, Ash spike, registry, every test that is not a copied consumer | `ELZOO ROOT SUITE PASSED` |
| `check-consumers-db` | `mix check --part consumers-db`: the aggregate consumer and the three PostgreSQL consumers (`integration/sql`, `integration/jobs`, `assembly/durable-job`) | `ELZOO CONSUMERS DB PASSED` |
| `check-consumers` | `mix check --part consumers`: the 23 database-free per-ID consumers | `ELZOO CONSUMERS PASSED` |
| `check-piece` | small gate only: `mix check --piece HEAD^1` (see "Small gate for Piece-only pull requests") | `ELZOO PIECE CHECK PASSED (...)` |
| `check-hosted` | the aggregating job (`needs` every other job, `if: always()`); step `Require every job` | `ELZOO CHECK PASSED` |

**The plan job.** A job-level `if:` can read only `needs`, so the one decision for three jobs is a job output: the step
`Plan the work jobs` writes `run=false` when the skip decision says `skip=true` or the change is documentation only, and
`run=true` otherwise. The work jobs have `needs: check-plan` and `if: needs.check-plan.outputs.run == 'true'`. A skipped
work job costs no runner time and starts no service container.

**The aggregating job keeps the name `check-hosted`** (shape A), so branch protection (`check-hosted` and `gleam-hosted`)
needs no change. It runs with `if: always()` and fails when the plan job is not `success`; with `run=true` it fails unless every
work job is `success` (three at ELZ-073), and only then prints `ELZOO CHECK PASSED`; with `run=false` it fails unless every
work job is `skipped`. A failed, cancelled or skipped work job therefore shows `check-hosted` as failed, not skipped (observed: in AFTER
run 1 `check-root` failed and `check-hosted` failed). The guard pins its `if`, its `needs`, its `contents: read` permission and the
step text, and allows `ELZOO CHECK PASSED` on that step only. `mix check --part` prints the part marker
(`Elzoo.CheckSelection.success_marker/1`) after the part passed; the guard rejects a part marker written in full on any
line of the workflow. At ELZ-073 a marker built in a shell script or a step rewriting `scripts/run-ci-check.sh` before
`Run mix check` was outside the partial pin. ELZ-599 compares all parsed step values, so extra or changed workflow steps
are refused; a same-repository pull request still controls the called scripts, which is the existing trust model
(see "Coordinator merge queue").

**The parts.** `mix check --part root|consumers-db|consumers` (`Elzoo.CheckSelection.part_filters/1`) selects exactly the tests
of one part with `--only` and `--exclude`. ExUnit lets `--only` win over `--exclude`, and `--exclude consumer_id` drops every
test with that tag, so the database-free part lists its 23 IDs one by one. `test/export_test.exs` proves the partition over every loaded test
module (not only the consumer modules): of 802 tests, 775 are in the root part, 4 in `consumers-db` and 23 in `consumers`; no test is in two parts or in
none (a new consumer ID that no part selects fails the test). `mix check` with no argument is still the full check for local
use. The same test file asserts the aggregate consumer's limits (`@tag timeout: 1_200_000`, inner limit 300 s) next to the
per-ID limits.

**Caches.** Every work job restores the dependency cache and the pinned S3 binary; only `check-root` saves them (otherwise
three jobs would race to save one key). The guard counts the save steps (`actions/cache/save` and the saving form
`actions/cache`, in any letter case, written in this form): exactly two in `check-root`, none in any other job. Other spellings (a `.` path part) and other actions that cache are not counted (follow-ups on #147). On a cold cache every work job compiles on its own: the wall time of a cold run does
not rise much, but the runner minutes triple for that run. No cold-cache AFTER run was made (the coordinator dropped it: it
needs a cache deletion); the limit is stated here and the partly cold runs of the BEFORE table (`mix setup` 24 to 55 s) are
the only cold-side data.

**Evidence unit.** The queue (`scripts/merge-queue.py`) and the skip decision (`scripts/ci-skip-decision.py`) read one
attempt as one unit: exactly the jobs of the unit once each (at ELZ-073 the five jobs); every executed job successful on the exact head and run, on a hosted
runner, with a green identity step, started in this attempt; the part and plan markers; and the aggregating marker (details
in "Coordinator merge queue"). At ELZ-073 two shapes were valid: the full shape (all five executed) and, for a documentation change, the
short shape (plan and aggregating job executed, the three work jobs skipped, see "Documentation-only pull requests"). A mixed
shape, such as one skipped work job, is no evidence.

**Partial re-run (open question 1, answered by a measurement).** Run 42590080625 was re-run for its failed job only (attempt
2). `actions/runs/<id>/attempts/2/jobs` listed all five jobs of that shape, as the green jobs of attempt 1 are copied into attempt 2: the copies get new
job IDs and the new `run_attempt`, but they keep the old `started_at`. The unit rule is therefore: every executed job has
`started_at` at or after the run's `run_started_at` (the time stamp of the attempt). A copied job fails it ("did not run in this
attempt"), so a partial re-run is no evidence and the queue says to re-run all jobs. The tests drive this with a job that
starts one second before the run.

**Measurement.** Times in seconds. BEFORE: the single job `check-hosted`, 43 successful full-mode runs of
`symbolic-check.yml` on the hosted lane since 2026-11-09 00:00 WIB (all warm or partly cold caches), from the jobs API and
the `ELZOO STAGE` and `ELZOO TIMING` lines of each log. The full list of runs is in `tasks/ELZ-073-parallel-hosted-jobs.md`.

| BEFORE (n = 43) | Median | Range |
| --- | --- | --- |
| Job wall time | 1250 | 819 to 1504 |
| `Run mix check` | 1166 | 766 to 1389 |
| Root suite stage | 1058 | 695 to 1275 |
| ExUnit async / sync | 264 / 802 | 158 to 358 / 538 to 967 |
| Aggregate consumer | 356 | 233 to 431 |

The same tree takes 1020 to 1504 s on different runners (`b076432`: 1504, 1250, 1277 and, in the sequential runs, 1020 and
1348 s). The runner time of a BEFORE run equals its job time.

AFTER: prototype branch `measure/ELZ-073-after` (never merged: the tree of this change with three work jobs and one
aggregating job, without the plan job and two guard steps of about 7 s), run one at a time, exact cache hit, sequential
stopping rule of the coordinator.

| AFTER run | Wall | `check-root` | `check-consumers-db` | `check-consumers` | `check-hosted` | Runner time (sum of jobs) |
| --- | --- | --- | --- | --- | --- | --- |
| 42587366903 | 586 | 579 | 543 | 201 | 4 | 1327 (25 min rounded) |
| 42588632529 | 698 | 692 | 488 | 301 | 3 | 1484 (28 min rounded) |
| 42590080625 (not used for the decision) | 704 | 667 | 615 | 199 | 4 | 1485 (28 min rounded) |

Stopping condition that fired: both wall times under 790 s after two runs. Median AFTER wall 642 s against the BEFORE median 1250 s:
**-48.6 percent** (rule: at least -25 percent; also -49.2 percent against the median of the recent runs and -47.3 percent
against the median of the exact-hit runs). Median runner time 1406 s against 1250 s: **+12.4 percent** (in minutes rounded up
per job 26.5 against 21: +26.2 percent; rule: below +60 percent). The slower decision run (698 s) is faster than the fastest of the
43 BEFORE runs (819 s). Decision: adopt.

**Final shape (with the plan job), the pull request runs of this change** (all `pull_request`, attempt 1, success; the
first run of the pull request, 42596025752 on cd76681, failed on an unformatted test file of mine and is not counted; its
`check-hosted` failed explicitly):

| Run (head) | Wall | `check-plan` | `check-root` | `check-consumers-db` | `check-consumers` | `check-hosted` | Runner time |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 42596829008 (cc29fde) | 618 | 40 | 570 | 466 | 301 | 4 | 1381 |
| 42598253522 (702fcc9) | 719 | 33 | 677 | 476 | 296 | 4 | 1486 |
| 42600141766 (9518a78) | 688 | 40 | 494 | 638 | 294 | 3 | 1469 |

Median wall 688 s against the BEFORE median 1250 s (**-45.0 percent**; the prototype median was 642 s); median runner time
1469 s (**+17.5 percent**). The rule (at least -25 percent wall, below +60 percent runner time) is met by the final shape
too. The longest job changes from run to run (root, then consumers-db), so the spread between runs is about 100 s. In
run 42596829008 the parts passed 775 + 4 + 23 = 802 tests (root ExUnit 429.4 s: 80.2 s async, 349.2 s sync; consumers-db
405.4 s; consumers 235.9 s), with the plan line, the three part markers and `ELZOO CHECK PASSED` in the logs.

**Findings and limits.** (1) The root suite does not stay at 15 minutes: the root part is 429 to 517 s of ExUnit plus 76 to 101
s of Ash spike, and the longest job bounds the wall time (root, then consumers-db); a better balance of the parts is a later
task. (2) The parts ran side by side without interference; the only failures on the prototype were two root tests that read the
workflow file (updated in this change). (3) AFTER n = 2 for the decision, plus one more run; the BEFORE sample spans a day and
several trees; both are warm-cache figures. (4) The prototype had no plan job; three pull request runs of this change measure the final shape (above). (5) More jobs mean more chances of one infrastructure failure per run, and a re-run must be a full re-run.
(6) GitHub's limit of concurrent jobs and overlapping runs of one pull request (after `update-branch`) were not measured.

## Disposable S3 test server (ELZ-064)

The export tests need an S3-compatible server. The workflow starts one per job with `scripts/ci-minio.py`
and passes it to `mix check` through these variables: `ELZOO_TEST_S3_URL`, `ELZOO_TEST_S3_BUCKET`
(`elzoo-test`), `ELZOO_TEST_S3_ACCESS_KEY_ID`, `ELZOO_TEST_S3_SECRET_ACCESS_KEY` (random per job, masked) and
`ELZOO_TEST_S3_REGION` (`us-east-1`). The server listens on the loopback address only; port 9000 is used when
it is free, otherwise a free port.

The Docker image is no longer published (the Docker Hub repository is gone and no Quay tag exists), so the
script runs a pinned binary: MinIO release `RELEASE.2025-09-07T16-13-09Z`, release asset id 404655976,
110,989,496 bytes, SHA-256 `7c5bd8512c6e966455b1d198209358b2d191c77a83ab377c4073281065fb855f`. The script gets
the file from the Actions cache, then from the release-asset API (job token; the redirect is followed by hand and
the token is never sent to the redirect host), then from the browser URL. `dl.min.io` answers HTTP 410 and is
not used. Every route checks the size and the SHA-256 before the file runs. The upstream project is archived
and licensed AGPL-3.0; CI runs the binary unchanged and does not redistribute it. The start step is the only
backend step besides the skip decision that receives the job token; the guard pins it.

Limit: the step duration on a hosted runner is not measured yet.

## PostgreSQL service with the pgvector extension (ELZ-084)

The work jobs (`check-root`, `check-root-b`, each `check-aggregate (I/K)`, `check-consumers-db`, `check-consumers`) run one service image, pinned in the
guard header by its index digest:
`pgvector/pgvector:0.8.7-pg19-trixie@sha256:ace863afa68a13560603dc7366fad0adb4f5ddd0a21c8f06418195f32e03fa08`
(linux/amd64 manifest `sha256:454ef8175fbb888961034dd4fa3a5334a138b277176052d32ab081ddc4d9f722`). It is the
official PostgreSQL 19 trixie image plus the pgvector extension, published by the pgvector project; ELZ-416 moved the
pin from `0.8.7-pg16-bookworm` to the newest major on the newest Debian base that the project publishes. A read of
that digest from the registry on 2026-11-26 (image configuration and layers, not a run) showed
`PG_VERSION=19.0-1.pgdg13+1`, Debian 13, `PGDATA=/var/lib/postgresql/19/docker` and `vector.control`
`default_version = '0.8.7'` with no `trusted` line. The
index digest is pinned, like the former pin: it fixes every platform manifest it lists (an index is content
addressed), GitHub-hosted runners are amd64 and resolve the amd64 manifest from it, and the guard keeps one form for
all pinned images; the amd64 manifest digest is recorded here so a reviewer can check the image the runner pulls.
The guard test rejects the same image by tag alone.

`vector` is not a trusted extension, so the job's `elzoo_test` role cannot create it. The "Prepare disposable
PostgreSQL database" step therefore runs, as the `postgres` superuser after `createdb` and before `mix setup`,
`psql -d elzoo_test -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION vector'`, prints `SHOW server_version` and the
`vector` row of `pg_extension` (name and version), and fails the step unless exactly one such row exists. The
extension is licensed under the PostgreSQL License (upstream statement); CI runs the image unchanged and does not
redistribute it.

Since ELZ-285 (owner approval 2026-11-20, recorded in `docs/plans/bot-platform.md`) the same step of every job that
has it also creates, as the superuser after `CREATE ROLE elzoo_test` and before the tests, one fixed application role
that neither owns the protected tables nor bypasses row security, and grants it to `elzoo_test` for `SET ROLE` only:
`CREATE ROLE elzoo_app NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS` and
`GRANT elzoo_app TO elzoo_test WITH INHERIT FALSE, SET TRUE`. It writes `ELZOO_TEST_APP_ROLE=elzoo_app` to
`$GITHUB_ENV` beside `ELZOO_TEST_DATABASE_URL`. `elzoo_test` gains no attribute (`CREATEROLE` would let every test
create cluster-wide roles). Then, connected as `elzoo_test`, the step prints one line

    ELZOO ROLE CHECK current_user=elzoo_test elzoo_test=f,f,f elzoo_app=f,f,f set=t usage=f app_member_of_test=f

(`rolsuper`, `rolcreaterole`, `rolbypassrls` of each role; `pg_has_role('elzoo_test', 'elzoo_app', 'SET')`;
`pg_has_role('elzoo_test', 'elzoo_app', 'USAGE')`; `pg_has_role('elzoo_app', 'elzoo_test', 'MEMBER')`) and fails
on any other line. `MEMBER` and `SET` are true whether the grant inherits or not; `USAGE` is what catches an
inheriting grant. The role is cluster-wide while grants are per database: tests grant it privileges only on their
own random schemas, which `DROP SCHEMA ... CASCADE` removes, and never run `DROP OWNED BY elzoo_app` or alter or drop
the role. `.agents/setup` and `scripts/worker-services.py` run the same statements and the same check. Limits: the
role-check line is an observation of the catalog in that job, not a proof of the row-security behavior of any Piece.

Limits: the image facts are observations of the pinned digest on the stated date, not a supply-chain proof; the
pgvector build and the extension behavior are upstream's work. The local test database is an operator action, see
`docs/development/01-workflow.md`.

## Per-test limits of two slow tests (ELZ-062)

Owner approval 2026-11-08 ("1.", relayed by the coordinator): raise the per-test limit of the two tests that timed out on
the slow VPS runner to 300 s, so that machine can take `any`-tier runs. That runner was unregistered at the flip on
2026-11-09; the coordinator's decision rule for the changed situation was: if both tests stay under 60 percent of 120 s (72 s) on
the hosted runner, close the task with no code change; otherwise raise only these two limits to 300 s (see "Hosted
measurement" below). Time limits only: no assertion, scenario or proof
changed, and no other limit changed (not the 120 s default in `test/test_helper.exs`, not the 240 s of the concurrent
consumer groups, not the inner consumer limits).

- `pieces/workflow/approval/test/elzoo/approval_test.exs`: `@tag timeout: 300_000` on "negative control: dropping g_self
  from the gate list is rejected inside self_approval_refused" (a Cure proof check).
- `test/export_test.exs`: `Elzoo.CureConsumerCase.consumer_tests/2` takes one `timeout:` for all IDs of a call, so the three
  PostgreSQL consumers are defined by two calls: `integration/sql` and `integration/jobs` keep 120 s, `assembly/durable-job`
  gets `timeout: 300_000`. The selection test "affected selection only filters the existing consumer tests" asserts the
  limits exactly (120 s, 300 s for `assembly/durable-job` in `Elzoo.ExportTest`, 240 s for the concurrent groups); it was
  updated for the one new value and fails if that value or an ID's limit is wrong (checked locally by expecting 120 s).

Measured basis. CI logs print no per-test times, so a measurement branch (`measure/ELZ-062`, never merged) ran the full root
suite as `mix check` does in full mode with `--slowest 60` and every per-test limit raised to 900 s, one run per machine on
the same tree (`main` at `f4e3283`):

| Test | the first fast runner | the second fast runner | the slow VPS runner (8 cores) |
|---|---|---|---|
| approval negative control | 39.1 s | 45.3 s | 93.1 s |
| `assembly/durable-job` consumer | 77.6 s | 91.3 s | 128.7 s |
| `integration/sql` consumer | 18.8 s | 26.1 s | 52.8 s |
| `integration/jobs` consumer | 13.9 s | 17.0 s | 37.6 s |
| root suite | 1266.5 s | 1492.2 s | 3136.7 s |

Runs 42500718766, 42497402091 and 42497486307 (jobs 128792642738, 128782613975, 128782875563). On the slow VPS the approval test
exceeded 120 s in the two earlier full runs (42484236992 and 42492726966) and took 93.1 s here, so the spread on one
machine is large; 300 s is 2.3 times the slowest measured time (128.7 s) and 3.2 times the approval test's 93.1 s. It is a
margin, not a performance target. A hung test now costs up to 300 s instead of 120 s before it fails. The measurement
runs of that branch failed two tests each, as expected there (the selection test's 120 s expectation and the test that reads
`scripts/run-ci-check.sh`, which the branch changes). Host readings on the slow VPS: no throttling in 99 samples, host load
average (1 minute) at most 2.94, cgroup memory peak 2.89 GB; peaks on the fast runners 3.45 GB (machine A) and 2.75 GB (machine B).

Hosted measurement (2026-11-09). The same measurement branch, merged with `main` at 48462d4 (the later commits of `main`
change only docs), ran once on the GitHub-hosted runner (run 42522317222, job 128858289534; the default per-test limits
raised to 900 s, the explicit tags unchanged; line numbers are those of the measurement commit): approval negative control 40.8 s (34 percent of
the 120 s default); `assembly/durable-job` consumer test 79.0 s (66 percent; inner `consumer_mix_test` 71.2 s; 74.8 s, 67.5 s and
61.9 s in the full hosted runs 42517023581, 42520133125 and 42521924097); `integration/sql` 19.0 s; `integration/jobs` 14.9 s; root
suite 1307.8 s (the two failures of that run are the two expected on the branch). The decision rule needs both tests under 72 s
(60 percent of 120 s) to close the task without a change: the durable-job test is above it, so the two limits are raised
to 300 s as approved.

Measured for ELZ-221 on 2026-11-15 at commit `25d7c8edcb36`, on a developer host that ran other Mix workers at the
same time. The root suite, `mix test --warnings-as-errors --seed <n> --exclude consumer_id --exclude aggregate_consumer`,
exited 0 with each of the seeds 101, 2024 and 31337 (2545 passed, 109 excluded each time); three seeds are a sample,
not a proof that no order dependency exists. The total of the consumer of `integration/ai-text` in the job
`check-consumers-db` of nine green push runs of `main` that ran that job (six read on 2026-11-14, and the three newest
at the time of the read on 2026-11-15): 87.8, 65.3, 71.5, 87.2, 86.7, 58.8 s (runs 43631684316, 43627504841, 43621456382, 43610606256,
43608386530, 43605594917) and 89.8, 88.9, 87.4 s (runs 43653763850, 43658838078, 43657783841). The largest is 89.8 s,
74.8 percent of the 120 s limit. Decision: no change proposed.

## Per-test limit of the `integration/ai-text` consumer (ELZ-557)

Issue #1352. The per-ID consumer of `integration/ai-text` was the one PostgreSQL consumer besides `assembly/durable-job`
that is close to the 120 s default on a hosted runner. Its closure reaches `integration/sql` through
`delivery/effect-intent`. Run 47209613030 (pull request, job `check-consumers-db`) timed out on it
(`ExUnit.TimeoutError ... after 120000ms`). Only its limit changed: `test/export_test.exs` now defines
`assembly/durable-job` and `integration/ai-text` with `timeout: 300_000` in one call; `integration/sql`,
`integration/jobs` and `state/scheduler` keep 120 s. The selection test "affected selection only filters the existing
consumer tests" asserts the limits exactly.

Measured on 2026-12-03 from the `ELZOO TIMING consumer=<id> total` lines of `check-consumers-db` in 31 green runs and the
one failed run above (the newest runs of the Check workflow that ran the job; 19 push runs of `main` and 13 pull request
runs; a push run whose log could not be read is left out):

| Consumer | Runs | Min | Median | Max | Limit | Limit / max |
|---|---|---|---|---|---|---|
| `integration/ai-text` | 31 | 66.2 s | 75.4 s | 101.3 s | 300 s | 3.0 |
| `assembly/durable-job` | 32 | 73.1 s | 78.6 s | 97.9 s | 300 s | 3.1 |
| `state/scheduler` | 32 | 19.3 s | 24.4 s | 40.7 s | 120 s | 2.9 |
| `integration/sql` | 32 | 11.9 s | 15.6 s | 29.5 s | 120 s | 4.1 |
| `integration/jobs` | 32 | 5.6 s | 6.2 s | 8.8 s | 120 s | 13.6 |

The failed run is the slowest of the 32 for every other consumer (`state/scheduler` 40.7 s, `assembly/durable-job` 97.9 s,
`integration/sql` 29.5 s). The `integration/ai-text` total is not printed there, since ExUnit kills the test at the limit,
so its time is at least 120 s. A fit of the 31 printed totals against each sibling puts it at about 115 s, which the cut-off
bounds from below at 120 s (the fit leaves the range of the data). The rule of ELZ-062 and ELZ-153 (the largest measured
total decides: at most 80 s keeps 120 s, more than 80 s and at most 200 s gives 300 s) and the rule of this task (the limit
is at least twice the slowest hosted time) both give 300 s: 2.5 times the lower bound of 120 s, 3.0 times the slowest
printed total. The other three consumers keep 120 s, at least 2.9 times their slowest total, so the shared default does
not change. On the shared developer host the consumer took 105.6 to 246.8 s (issue #1352); that is not the hosted
evidence, and 300 s covers it with 1.2 times the slowest of those.

## History

CI ran on GitHub-hosted machines before ELZ-019, on the owner's machines from ELZ-019 to ELZ-066, and runs on GitHub-hosted
runners again since 2026-11-09.

- ELZ-019 moved CI from hosted machines to the first self-hosted runner. ELZ-020 measured BEAM scheduler settings and
  split the backend and Gleam roles. ELZ-034 admitted a second backend runner (PR #61, merge `9890dee`); ELZ-040 removed its
  one-time route and hardened the guard; ELZ-042 closed the flow-style job and missing-container gaps found in the
  ELZ-040 review; ELZ-043 split the dependency cache so it is saved after `mix setup`, and added the action SHA-pin check.
- ELZ-056 added a slow rented VPS as an unrouted candidate runner. Its cold full run took 72 min 42 s (`mix setup` 22 min 2 s,
  `mix check` 47 min 16 s), and two tests exceeded the 120 s per-test default there, which led to ELZ-062. ELZ-057 added the
  fast tier (pull request and queue runs on the fast runners only) and the runner budget rules.
- ELZ-058 skipped redundant push runs; ELZ-060 moved the Gleam compiler download to the release-asset API after the
  browser URL answered 504; ELZ-064 added the disposable S3 test server; ELZ-065 removed private details before
  publication.
- ELZ-066 added the hosted jobs next to the self-hosted ones, chosen by a repository variable; the rehearsal runs, the flip
  and the verification run are in "Hosted CI". ELZ-069 removed the self-hosted jobs, the runner roles, the tier input of the
  manual run and the variable. The full text of the removed sections (runner roles and routing, runner tiers and budget, machine
  and container setup, the slow VPS runner) is in git history: `git log -- docs/development/10-symbolic-ci.md` and the version
  before ELZ-069. Published logs of past runs keep the old runner names (owner decision 2026-11-09).

### Publishing refs (ELZ-065)

Push only named branches from the owner's checkout (`git push origin <branch>`). Never use `git push --all`, `--mirror`
or `refs/t3/*`: the local-only refs `refs/t3/orchestration-v2/*` hold agent session files with local paths and a test
password, and they must stay off the remote. Git history is not rewritten for publication (owner decision 2026-11-09); older
commits keep the older text of files that were redacted later, so a secret that ever reaches a commit must be rotated, not
edited away.
