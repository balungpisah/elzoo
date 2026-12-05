# ELZ-587 — harness: measure and bound the catalogue-wide own-consumer timeout guard

- Dependencies: ELZ-463, ELZ-582

Closes #1515.

## Contract and scope

The ELZ-463 guard in `Elzoo.ExportTest` still checks every ready ID outside the per-ID inventory,
including those not selected by a small gate. It uses the timeout tags that ExUnit actually compiles,
not source-text estimates, and fails on any invalid own-consumer entry, unbounded/over-limit test
outside the table, missing or failed child compilation, or exceeded guard budget. Measure the
guard's own catalogue compilation cost and give only this check an evidence-sized finite budget
and surviving phase diagnostics. No blanket timeout increase, retry-to-green, cached/stale tag evidence,
catalogue reclassification, runtime change, or change to actual per-ID or inner test limits.

ELZ-582 (#1504) changes the same harness helper, its owned-process progress and failure cleanup,
ExportTest inventory and CI guide. Merge it first; reuse its observation/cleanup mechanism for the
timeout-tag child rather than adding a parallel harness. ELZ-557 (#1352) already repaired a different
actual copied consumer's timeout; its data and limit do not size the guard in this task.

## Facts checked

On main at 83dce24e, confirmed the reporting issue's two heads and both exact hosted job logs:

- `test/export_test.exs:798–862`: the guard has no own @tag timeout, so it takes
  the root test helper's 120,000 ms default. It enumerates all ready non-inventory IDs and their
  manifest-listed tests, regardless of the selection, calls `CureConsumerCase.declared_timeouts/2`,
  and calculates the maximum and ELZ-463 rule. On an ordinary full run loaded test modules supply
  tags, but a narrowed small gate loads only selected Piece and root support files.
- `test/support/cure_consumer_case_test_helper.exs:492–550`: loaded files' ExUnit metadata are read in
  the owning VM; for every missing file the guard launches **one** owned child in total:
  `mix run --no-compile --no-start --no-deps-check`. It starts ExUnit without running tests and
  requires all missing test files together using Kernel.ParallelCompiler.require/2, then serializes
  the timeout map. The map is preseeded with empty lists for the requested files by timeouts_of/2;
  its keys alone cannot demonstrate that those files compiled. This compiles test source and
  type-checks the modules even though production
  modules are already compiled. The parent waits in owned_cmd/3 and buffers child output to exit,
  so if the 120 s owner timeout kills it, neither the child phase nor file progress is recorded.
  It is not compiling or running a copied Piece consumer, and needs no database service of its own.
- The manifests at both 3ed12e0d and 433618c6 have 126 ready non-inventory IDs, 205 manifest-listed
  test files. The exact-head check-piece selection was only state/audit-log, with three such files;
  202 from 125 other IDs are candidates for the missing-file child in that narrow selection.
  The two heads have no delta in the helper, root guard, Pieces or lib; the large compiler workload
  is unchanged. The actual list should be recorded from declared_timeouts after the loaded-file
  lookup, since dependencies may already have loaded a test module.
- The hosted job's actual failed stack is in `owned_cmd/3` from `child_timeouts/2` line 535,
  called from `declared_timeouts/2` line 496 and the guard line 823. Thus the timeout is in
  waiting for the single missing-file compiler/metadata child, not in the guard's limit arithmetic,
  a PostgreSQL test assertion or the audit-log copied consumer. The child-specific compile versus
  group type-check/startup/write phases and current file were not logged.

| Exact hosted check-piece | Prior green, run 47548971718 attempt 1 (job 145764493463) | Failed, run 47550868097 attempt 1 (job 145770780212) |
| --- | ---: | ---: |
| Head | 3ed12e0d | 433618c6 |
| BEAM scheduler setting | +S 4:4 +SDcpu 1 +SDio 1 | +S 4:4 +SDcpu 1 +SDio 1 |
| One-minute load, job start -> end | 0.29 -> 2.83 | 0.99 -> 3.01 |
| Whole Piece suite | 202.2 s (34.9 async, 167.2 sync) | 301.7 s (56.4 async, 245.2 sync) |
| Audit-log own-consumer total | 28.0 s | 41.1 s, passed |
| Time between that total line and next group of output (guard failure on red) | 100.25 s | 146.06 s |

The last row brackets a portion of the sequential suite, not the exact duration of the guard:
other tests and output buffering contribute. The red guard was killed at 120 s, so its completed
duration is censored. Other stages and the audit-log own consumer were also slower on that runner;
the job-end load is not a measurement at the guard, so this supports general slowdown/insufficient
headroom as a candidate, not a proof of a particular stalled compiler or resource.

### Local diagnostic observation

One compile-only probe on the pinned Elixir 1.20.5/OTP toolchain, main 83dce24e test sources, four
online schedulers, no test execution or services, using the existing copied seed of compiled dependencies
and production modules (seed revision 4341dfbe35ce; `mix run --no-compile --no-start --no-deps-check`).
It used the same sorted 202 candidate missing files, `Kernel.ParallelCompiler.require` with file/timing
callbacks, then `timeouts_of/2`. The each_file callback observed 202 completed files and require
returned 563 modules, exit 0. The timeout map had 202 file keys, but those keys are preseeded
and are not independent evidence of compilation coverage. It took 98.321 s: compilation cycle
89.576 s, group type-check 8.740 s.
One-minute load at start/end: 7.76 -> 8.49. The slowest file compile observations (parallel, not
additive) were run_engine_test.exs 49.714 s, artifact_test.exs 19.168 s,
checked_command_test.exs 13.997 s and artifact_postgres_test.exs 13.771 s.
Those large files alone explain why this is real compiler work rather than a constant-time metadata lookup.
This is a diagnostic sample, not an exact-head gate: the seed's older root production beams give
undefined-function/module warnings for newer code, so redo the measurements with a correctly compiled
current checkout. It does not identify which file was running at the historical hosted failure.

## Change

1. Keep the loaded fast path and complete missing-file compilation in the owned child; do not narrow
   the global check to selected IDs or replace ExUnit compilation with a tag scanner. Add bounded phase
   observations for the guard: count loaded/missing files and total IDs, child launch/start, actual
   compile/require start, file completion progress (count and repository-relative test file; use the
   pinned compiler's each_file callback), completion of require including its type checking, timeout
   map collection/write and readback, guard calculation/total. Compare the actual successfully
   completed-file set from compiler callbacks to the requested missing-file set, independently
   of the returned timeout map. Refuse missing or unexpected coverage even if every map key exists:
   timeouts_of/2 pre-seeds requested files with empty lists. A legitimately compiled file with no
   explicit timeout tag is distinct from an omitted or failed compilation. Include elapsed time and limited
   last-known completed/remaining file information; if using a slow-compilation callback, report
   outstanding long compilations as observations, not that the last completed file was at fault.
   For a diagnostic profiling run use the pinned compiler's phase timings to distinguish compilation
   from group type checking. Retain progress through owner death using ELZ-582's mechanism, including
   before the child port exists. A timeout must identify the last observed phase and progress, not
   dump arbitrary buffered child output, absolute paths, contents, credentials or environment.
   Keep the exact child argv/metadata semantics, existing exit/status/result-file checks, finite
   owner and process-tree cleanup guarantees, and no test-body execution.
2. Measure the guard itself on a warmed, correctly compiled pinned checkout. Record the measured
   revision, the actual fresh/current production compilation command under the normal gate's compiler
   rules in MIX_ENV=test and its successful exit; establish that the child uses those matching test
   environment beams, not an earlier seed or a different build path. Exclude measurements with the
   stale-beam undefined-code warnings of the diagnostic probe, even if metadata and exit 0 are returned.
   Run at least three completed focused narrowed runs, including the audit-log-shaped loaded/unloaded
   selection (record actual counts), and at least three completed normal narrow-gate runs using the
   real CheckSelection.piece/3 and test_args/1 path or a correctly classified scratch Piece-only
   range. The shared harness diff itself cannot be passed to mix check --piece. Record load and
   scheduler settings, actual child
   start/require/file/type-check/map/guard durations and slow-file observations. Use a finite temporary
   diagnostic ceiling only when the 120 s tag censors a run; revert it before setting the measured
   permanent limit. Use separate successful hosted job logs and exact-head hosted phase observations
   for that environment; do not equate job/suite duration or the old-seed observation with guard
   completion. If the measured boundary is a blocked file/require or abnormal child rather than slow
   compilation, diagnose and repair that cause in this task, not just raise a ceiling; if it requires
   an unlisted shared path, stop and report per AGENTS.md. Document the actual before/after timings.
3. Set the single named guard's @tag timeout from the completed measurements and the historical 120 s
   censored failure in this unchanged workload: at least twice the slowest observed completed guard
   total and greater than twice the censored lower bound if the same workload still runs, rounded up
   to whole minutes and finite within the hosted check-piece job budget. If actual compiler work is
   reduced in a semantics-preserving repair, use the measured post-repair workload and keep 120 s if
   the measured margin supports it. Pin the exact chosen value and document the actual basis;
   do not pick a 300 s own-consumer default because this test is not an own consumer. No shared default,
   other test limit, own-consumer table/rule/cap or per-ID inventory change beyond ELZ-582.
   A genuinely stalled child still fails and is stopped within the bound, with a named phase.
4. Document the guard's work, independent measured limit and diagnosis in the ELZ-463 CI guide section.

Paths: `test/export_test.exs`, `test/support/cure_consumer_case_test_helper.exs`,
`test/cure_consumer_case_helper_test.exs`, `docs/development/10-symbolic-ci.md`. No new dependency,
Piece source, manifest, index, selector or workflow change.

## Acceptance

1. Existing compiled-tag tests for nested modules, scope, inactive conditionals/reassignments,
   module/describe/test tags, :infinity, environment-dependent tags and no tag stay exact; test
   both a mixture of loaded and unloaded files and all-loaded path (no child). Assert exact
   completed-file coverage from compiler observations against requested missing files, separately
   from timeout-map keys/values. Include a required file with no explicit timeout tag: its successful
   compilation must be observed even though its map value is empty. No test bodies execute, and
   malformed source, incomplete coverage or a failed child still refuses. The global guard still checks all ready
   non-inventory IDs even under an audit-log-only selection; it does not omit a deliberately
   excessive or unbounded tag in an unselected Piece. Preserve all ELZ-463 rule/cap diagnostics.
2. Controlled held child require/file compilation (adapt the existing ELZ-463 timeouts-owner control)
   and held pre-child phase: force finite owner timeout, verify surviving named phase, elapsed and
   bounded progress diagnostic, all child/descendants stopped and scratch removed; a normal run
   reports complete file coverage, snapshots separate compile/require completion and metadata
   readback, and returns unchanged tags. A failed compile/result still fails instead of claiming
   success. Reuse ELZ-582 controls, not an additional competing cleanup path.
3. Negative controls, temporary then reverted: omit a requested no-tag file from compilation while
   retaining its preseeded empty map entry, and show the independent completed-file coverage
   assertion/refusal detects the omission; bypass that coverage requirement and show the omitted-file
   regression fails. Separately exclude an unselected ready ID and show its planted bad bound is
   no longer caught and the regression fails; omit the retained
   progress mechanism for timeout collection and show the held-child diagnostic assertion fails
   while cleanup remains effective. Restore the old guard tag if the measured limit changes and
   show the pin/control rejects it (not random runner load alone). Keep compiled-tag and actual
   owner-death controls intact and separate from the budget pin. No mutations committed.
4. Record the completed repeated guard measurements and exact chosen finite tag, no unobserved
   increase. Include measured revision, actual current production compilation command under the
   normal gate's compiler rules and exit 0, matching MIX_ENV=test child beams/build path, and
   actual loaded/missing/completed file coverage; reject old-seed undefined-code warnings as
   sizing evidence. Record the actual selector/test arguments used for the representative narrowed
   run (CheckSelection.piece/3 and test_args/1, or a correctly classified scratch Piece-only range;
   never classify the shared harness diff as Piece-only). Run the focused guard and helper tests
   and the applicable selection check. Repeat
   the focused guard with one ExUnit launch using --repeat-until-failure, not a shell loop; a
   timeout during repeat is evidence to investigate, not a counted success. Verify both loaded
   and narrowed paths, exact count coverage and no change to consumer budgets. Require a full
   hosted exact-head check for the shared harness change; a full hosted root-b guard may take the
   loaded fast path, so also record a focused narrowed run using the real check-piece selection
   path, with phase durations (use a disposable worker database for the actual selected audit-log
   gate; pure metadata probe needs none). Record actual local/hosted evidence separately.
5. Run relevant CI/roadmap/claims/diff checks, local shared-path gate as applicable under current
   AGENTS.md section 5 and one independent review. The full hosted exact-head check must be green.
   The fact that a same-head retry of #1515 may pass unchanged is not a repair.

## Limits

The observed historical timeout was in the one catalogue-wide timeout-metadata child; the unlogged
internal phase and exact completing duration are unknown. Measured wall times and a guard-specific
finite margin are not a guarantee under arbitrary host starvation or proof of compiler behavior.
No Piece latency or consumer timeout contract changes.
