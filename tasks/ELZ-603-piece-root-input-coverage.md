# ELZ-603 — CI: cover root tests that consume Piece inputs in the selected gate

- Dependencies: ELZ-602

Closes #1553.

## Outcome and scope

ELZ-594 (PR #1544, merge 33f2040e) added a valid PostgreSQL-tagged
CheckedCommand test. Its selected check was green, but root shard 1 on
main (run 47608510613) failed at the root copy-support test, freezing the
queue. ELZ-602 repairs the immediate stale-count guard. This task repairs
the selection policy, not CheckedCommand or a particular test's count.

On main, `Elzoo.CheckSelection.piece/3` builds `test_paths` from changed
and dependant Piece test directories plus `@piece_root_tests`, an
eight-file root allowlist. `test/checked_command_copy_support_test.exs`
is outside the list although it exports and loads actual Piece test
files. Many other root integration tests use Piece code or helpers
indirectly (e.g. Wave4); a filename grep or a second list of known
readers is not a complete input inventory.

Use a conservative declared input policy: **every ordinary root test
under the configured root-test directory `test/` may depend on any Piece**.
Select all those root tests on a Piece-only change, using Mix's recursive
test discovery, not a maintained list of filenames. This is deliberately
a broad declaration until evidence can justify narrower declarations;
do not build a dependency parser or an optimization framework in
this task. If this coverage cannot be established, require the full
check rather than accepting narrower evidence.

"Ordinary root test" means an ExUnit test in `test/` whose full-check
part is root-a or root-b (including untagged tests in the consumer
modules). Aggregate shards/whole-catalogue tests, per-ID consumer tests
and own-consumer tests are separately declared evidence units; preserve
their existing explicit selection/defer rules. The aggregate's omitted
cross-Piece runtime coverage remains an explicit limitation of the
selected gate, not a claim of full equivalence.

Paths: `lib/elzoo/check_selection.ex`, `lib/mix/tasks/check.ex`,
`test/check_selection_test.exs`, `test/export_test.exs`,
`scripts/merge-queue.py`, `scripts/test-merge-queue.py`,
`AGENTS.md` (selected-gate and evidence wording only),
`docs/development/10-symbolic-ci.md` (same), ordinary publication
files and generated plan views. No Piece source/Contract/manifest,
dependency, pin, runner, required-check, publication or freeze change.
Full hosted check for this shared harness and queue change.

## Required behavior

1. Replace the hand-maintained list as root input selection. Declare the
   broad `test/` input dependency once in the selection code and use
   the configured Mix discovery for the entire directory (including
   newly added or nested root test files, respecting the repository's
   existing ignore rules for examples/helpers). Do not use a static
   scan for Piece filenames, imports or aliases as evidence of
   independence. No special case for CheckedCommand or Wave4. Any
   Piece-only change, including only test sources, manifests, multiple
   IDs, a planned/non-ready Piece or a Piece without a test directory,
   selects the complete ordinary root suite. An unrelated Piece's own
   directory is still not selected unless the existing closure selects
   it. Keep all existing changed/dependant tests, per-ID consumer
   filters, default own-consumer exclusion and changed-ready own
   consumer inclusion, registry/index and copied-consumer checks.
   Keep aggregate tests and the Ash spike excluded in piece mode.
   Any failure to establish root coverage must fail the selected gate;
   the queue may only proceed with a qualifying full check.

2. Validate selection at the real execution boundary, not just by
   testing an accessor returning its own constant. Extend the existing
   suite-partition check in `test/export_test.exs` or an equivalent
   guard to compare the ordinary root identities discovered by the full
   root suite with the paths and actual ExUnit filters of piece mode.
   Assert root-a/root-b tests under `test/` remain included; distinguish
   the tagged aggregate/per-ID/own consumers (preserve the existing
   filter tests for those). Exercise discovery/actual Mix path selection
   with a newly introduced nested ordinary root fixture, outside the
   old eight-file list, with an input from a Piece; the fixture must
   execute and fail the selected suite when its acceptance fails.
   Avoid permanent intentionally failing tests. Keep explicit regression
   assertions for the CheckedCommand root guard and at least one
   indirect Wave root test. Do not let a suite that loaded but excluded
   a root test count as coverage.

3. Update the success marker emitted by `mix check --piece` to a new
   exact, distinct version that asserts ordinary root coverage (retain
   the `ELZOO PIECE CHECK PASSED` prefix and selected-not-full wording).
   It is emitted only after the actual selected suite and guards
   succeeded. The queue's canonical `PIECE_MARKER` and its evidence
   checks require the new exact marker in the successful check-piece
   job, not the pre-ELZ-603 marker or a line elsewhere. A stale,
   missing, ambiguous or old marker is not merge evidence; a qualifying
   full check remains a valid path. Keep all existing same-attempt,
   exact-head/base, hosted identity, classifier agreement, marker
   exclusivity, freeze/window and late-admission checks. Do not alter
   the docs/spike/full evidence rules or treat the selected run as
   the full main check. Update the selection report, Mix task documentation in
   `lib/mix/tasks/check.ex`, and AGENTS/CI guide to name the broad input
   declaration and preserved exclusions.

## Acceptance

- Classifier/selection tests cover a checked-command test-only change
  equivalent to ELZ-594, a direct SQL helper input, a non-ready Piece,
  multiple changed IDs and a Piece lacking a test directory. Actual
  selected Mix test arguments include `test/` in each; all ordinary
  root tests (including checked-command copy support and an indirect
  Wave test) execute, while unrelated Piece tests and the existing
  excluded consumer units are not inadvertently included. Retain
  positive existing changed/dependant/consumer filter scenarios.
- An added nested root test that reads a Piece fixture is discovered
  without changing any selector or list. Demonstrate passing fixture
  and failing input case with the actual selected arguments; the
  failure must fail the test stage and no selected success marker
  may be issued. Record which command/fixture was used.
- Separate temporary negative controls, restored and not committed:
  restore the former narrow root allowlist (or omit the whole root
  directory); the root-coverage/discovery guard fails, including on
  the formerly missed test. Independently exclude one discovered
  ordinary root test with the actual ExUnit filters; the coverage
  check fails even if its file remains loaded. For queue evidence,
  substitute the old selected marker on an otherwise qualifying
  exact-head mocked hosted run: refuse it. Also exercise missing,
  misplaced and duplicate/ambiguous markers and prove the new
  successful marker is accepted only on the proper job; full
  evidence remains accepted. Keep existing queue refusal tests.
- Record root identity coverage and actual selected invocation,
  not a claim of arbitrary dynamic dependency detection. Measure
  the additional root-suite elapsed time on the named test
  environment (observation, not a timing assertion); report if
  the gate budget cannot accommodate the broad policy rather than
  skipping required root tests. Relevant selector, partition and
  Python queue/classifier guard tests pass; diff and roadmap checks
  pass; full exact-head hosted check, independent review and
  automated review before queue admission.
