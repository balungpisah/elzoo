# ELZ-545 — workflow/skill: independently bounded differential cases preserve both samples

- Dependencies: none

Closes #1315. A test-only change of the ready Piece `workflow/skill` under its
existing ID. No code, Contract, result, README or `piece.json` change; no
`## Changes` entry is needed, because no copy would notice it (`AGENTS.md`
section 4).

## Outcome and scope

Facts checked on `main` at `d936ff86`. Confirm each when you start. If one
differs, stop and ask.

- `pieces/workflow/skill/test/elzoo/skill_differential_test.exs:264` tags
  the test "the scan and the reader agree on seeded random and exhaustive
  texts" (`describe "scan_agrees_with_the_reader"`, `:234`) with
  `@tag timeout: :infinity`, so ExUnit never stops it.
- `:265-270`: the size of the run follows the environment. Without
  `ELZOO_SCAN_DIFFERENTIAL=full` it runs `@default_run`
  (`%{random: 20_000, exhaustive_length: 5}`); with it, `@full_run`
  (`%{random: 200_000, exhaustive_length: 6}`) (`:61-62`, the comment at
  `:57-60`).
- `:170-174`: `compare/1` runs `compare_chunk/1` over chunks of 1,000 texts
  in `Task.async_stream(..., timeout: :infinity)`, so no step inside the test
  has a bound either.
- `:291-309`: the test already measures its compare work with `:timer.tc`
  and prints `scan_agrees_with_the_reader: <ms> ms` and the counts of each
  part.
- `.github/workflows/symbolic-check.yml`: the hosted root jobs and
  `check-piece` have `timeout-minutes: 120`. The copied consumer also has
  its own outer ExUnit limit since ELZ-463 merged.
- `pieces/workflow/skill/README.md` and `piece.json` state no time limit for
  this test. The `piece.json` test claim records the full run's counts
  (1,511,472 texts without a line that starts with `---`, 54,341 accepted,
  0 disagreements) and calls the default run a seeded sample of 151,477
  texts. No other open published task changes this Piece.

**Relation to ELZ-463** (merged in pull request #1295). The copied consumer
for `workflow/skill` has a current outer limit of 300 s. The table row
records a historical maximum of 96.6 s and currently gives the same limit
as the fallback. Partitioning the differential checks reduces individual
case durations while the complete copied consumer still runs the whole
default sample. Measure that complete consumer as part of acceptance.
Keep the row and shared files as they are if the measured budget fits.
If the copied consumer needs an adjusted budget under the existing table
rule, stop and report the measured totals for a separate scope decision.

## The repair

All implementation changes are in
`pieces/workflow/skill/test/elzoo/skill_differential_test.exs`.

1. **One reading of the mode.** Read `ELZOO_SCAN_DIFFERENTIAL` once while
   compiling the test file. Default mode declares the default cases. Full
   mode declares those cases plus the additional ranges for the existing
   full sample.
2. **Independent cases.** Give directed examples and each seeded alphabet
   their own named cases. Split any costly alphabet or exhaustive part
   into deterministic, disjoint ranges, with the alphabet or byte length
   and range in the case name. Use the existing sample generator and
   skip rule. A seeded split preserves the original ordered draws of the
   same seed and count. An exhaustive split indexes the existing digit
   enumeration directly. The union of each part's cases is the original
   multiset, including intentionally repeated random texts. Keep both
   oracle positive controls and the existing disagreement rule.
3. **Per-case limits.** Use an explicit 60,000 ms bound for a differential
   case that fits the copied consumer's ordinary ExUnit default. Favor a
   bounded split over raising the limit. If a part still needs a longer
   bound after partitioning, set a finite timeout on that specific case
   using at least twice its slowest measured duration, rounded up to a
   whole second. Record the durations, host class, commit, date and
   calculation next to its limit. Explain the split attempted and why
   the exception is necessary in the pull request.
4. **Chunk lifetime.** Keep `timeout: :infinity` in the
   `Task.async_stream/3` call with a comment explaining that linked chunk
   tasks end with the owning test process. ExUnit's case timeout bounds
   the comparison.
5. **Evidence.** Print generated, accepted and disagreed counts and compare
   time for each case, with its part and range. Record the per-case
   ExUnit times locally and the hosted default-mode timings in the pull
   request body. Keep the hosted run ID in the pull request body.

Paths: only the test file above. The Piece Contract, manifest and index
rows are unchanged. New external dependencies: none.

## Measurement

Profile the original default test with `--slowest 2` and temporary
per-part timings. Exclude project build and application startup from
the ExUnit case times. Measure the oracle preflight separately. Restore
the original file after the profile.

Use `--slowest` only when collecting ExUnit case timings because it
enables trace mode and disables timeouts. Run measurement commands one
at a time through the CPU-slot wrapper. For a case that needs an
exception above 60 s, use the slowest of three comparable measurements
of that case and record the corresponding compare times. Verify the
ordinary and exceptional bounds in normal ExUnit mode.

## Acceptance

1. In both modes every declared differential case has a finite limit.
   `:infinity` remains only in the linked chunk stream. Cases share no
   mutable setup. Default and full mode cover the original sample
   sizes, seeds, skip rule and oracle.
2. Run default mode three times and full mode at least once without
   `--trace` or `--slowest`. Each passes. Sum generated, accepted and
   disagreed counts over the cases for each original part. Default totals
   match the baseline. Full totals match the Piece manifest: 1,511,472
   generated, 54,341 accepted and zero disagreements. Record case
   evidence and compare times by mode.
3. Temporarily make one known default sample hang inside `compare_chunk/1`.
   ExUnit must fail on the named case with its declared timeout before any
   outer limit. Record the failure, elapsed time and exit code. Revert
   the edit and preserve both existing oracle positive controls.
4. Temporarily tighten the bound on one full-only case and make its
   first known sample hang inside `compare_chunk/1`. Run full mode in
   normal ExUnit mode, including the mutated case. The named full-only
   case times out at the selected bound. Default mode passes in the
   same edited tree. Record both results and revert the edit.
5. Run `mix test pieces/workflow/skill/test` and `git diff --check`.
   Run `mix test test/export_test.exs --include new_piece_consumer:workflow/skill --only new_piece_consumer:workflow/skill`
   without trace and the existing ELZ-463 timeout guard. Record the
   complete copied-consumer total. It must fit the existing budget and
   leave room for each case's limit plus the rest of the run. Stop and
   report if the copied consumer needs a different outer limit.
6. Use the exact-head hosted `check-piece` run as the small gate under
   `AGENTS.md` section 5. Record the run ID with the local gate results.
   The test-only change receives one light review and the automated
   review or its authorized replacement before the merge queue.

## Limits

The cases bound the duration of their individual comparisons. The
outer copied-consumer limit also includes compiling and running the
rest of the copied suite. The split preserves the original workloads
and does not establish a universal runtime bound on slower hosts.
