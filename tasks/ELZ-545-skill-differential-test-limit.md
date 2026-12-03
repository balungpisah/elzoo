# ELZ-545 — workflow/skill: the differential test declares a finite time limit in both modes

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
  `check-piece` have `timeout-minutes: 120`. Today that is the only limit on
  the default run in a hosted check.
- `pieces/workflow/skill/README.md` and `piece.json` state no time limit for
  this test. The `piece.json` test claim records the full run's counts
  (1,511,472 texts without a line that starts with `---`, 54,341 accepted,
  0 disagreements) and calls the default run a seeded sample of 151,477
  texts. No other open published task changes this Piece.

**Relation to ELZ-463** (pull request #1295, open). ELZ-463 runs every
changed ready Piece outside the per-ID inventory in a copied consumer of its
own, with a limit for that consumer test (`test/export_test.exs`, 300 s
today). Issue #1315 says that ELZ-463's own-consumer limits name
`workflow/skill`, and that this ID's limit there rests only on a measured
total, because this test declares no bound. The two tasks change disjoint
files: this task changes only the Piece test file named below, and ELZ-463
changes only root files. Neither needs the other, and either may merge
first. Write the two limits as integer module attributes (`@default_limit_ms` and `@full_limit_ms`), and choose between them by the one reading of item 1. The full-mode limit is for the opt-in local run: no consumer and no hosted check sets `ELZOO_SCAN_DIFFERENTIAL`. This task does not change ELZ-463's files. If ELZ-463 has merged first, its entry for `workflow/skill` stays as it is, because its guard accepts an entry above the test's declared limit. Dropping the entry is a change of `test/export_test.exs`, left to a task that lists that path. The pull request body states the new limits and measurements.

## The repair

All changes are in `pieces/workflow/skill/test/elzoo/skill_differential_test.exs`.

1. **One reading of the mode.** Read `ELZOO_SCAN_DIFFERENTIAL` once, in a
   module attribute (the `.exs` file is compiled in the same `mix test` run,
   so it is that run's value). Both the run size (`@default_run` or
   `@full_run`) and the time limit follow that one reading. A test must not
   be able to run the full size under the default limit.
2. **A finite test limit for each mode.** Replace `@tag timeout: :infinity`
   with the limit of the mode that was read:
   - Default mode: three times the largest of the three measured default
     runs (the ExUnit time of the test, not only the printed compare time),
     rounded up to the next 10 s. Stop and ask if that limit plus the rest of `workflow/skill`'s own consumer (its measured total, `mix test test/export_test.exs --include new_piece_consumer:workflow/skill --only new_piece_consumer:workflow/skill`, minus this test's time) is more than that consumer's limit (300 s, or its ELZ-463 table value once ELZ-463 has merged): this test, not the consumer, must fail first.
   - Full mode (`ELZOO_SCAN_DIFFERENTIAL=full`): three times the largest of
     the three measured full runs, rounded up to the next minute. If that is
     more than 100 minutes, stop and ask: it must stay below the 120-minute
     hosted job limit.
3. **The chunks.** Keep `timeout: :infinity` in the `Task.async_stream` of `compare/1`, with a comment: the chunk tasks are linked to the test process through the stream and die with it, so the test limit of item 2 is the bound of every chunk.
4. **The measurements next to the limit.** In a comment directly above the
   limit attribute, record:
   - for each mode, the three ExUnit times and printed compare times;
   - the host they were measured on (the shared developer host, or "hosted
     runner"), the commit, and the date;
   - the factor and the rounding that gave each limit.

   Also add the hosted `check-piece` run of the pull request's head as a
   fourth default-mode point: its log prints the timing line. Record its run
   ID in the pull request body, not in the file.

Files changed: `pieces/workflow/skill/test/elzoo/skill_differential_test.exs`.

Paths: that file only. No index row changes: `piece.json` is unchanged, so
its `manifest_sha256` is unchanged. New external dependencies: none.

## Measurement

The builder measures. Measure each mode alone, three runs, one at a time, with
no other test command of the builder running. Run each command through the
host's CPU-slot rule if the host has one.

    mix test pieces/workflow/skill/test/elzoo/skill_differential_test.exs
    ELZOO_SCAN_DIFFERENTIAL=full mix test pieces/workflow/skill/test/elzoo/skill_differential_test.exs

Measure on `main` before the change, so the change cannot affect the sizing.
Run each command with `--slowest 1` and record each run's time for this test as printed there, the `Finished in` time, the printed
`scan_agrees_with_the_reader: <ms> ms` line, and the printed counts of each
part.

## Acceptance

1. `rg -n "infinity" pieces/workflow/skill/test/elzoo/skill_differential_test.exs`
   finds `:infinity` only in the `Task.async_stream` of `compare/1`, next to the comment of item 3. The test's `@tag timeout:` is the limit of the mode that was read, and the comment above it holds the
   measurements of the repair, item 4.
2. Default mode, three runs after the change: each passes. The printed counts
   of each part (generated, accepted, disagreed) equal the measured base
   runs. The pull request body records the three times.
3. Full mode, one run after the change: it passes. Its totals equal those of the full base runs and the `piece.json` claim (if the base runs differ from the claim, stop and ask): 1,511,472 texts, 54,341 accepted and 0 disagreements
   across the parts. The pull request body records the time.
4. Negative control, default mode. It is a temporary edit that is reverted
   and never committed. Make `compare_chunk/1` loop forever on one generated
   text of the random part (for example, a recursive function that never
   returns, entered when the text equals the first text of seed `{1, 2, 3}`).
   Run the default-mode command.
   - The run fails at the declared default limit, not at an outer limit.
   - ExUnit's failure names the test "the scan and the reader agree on
     seeded random and exhaustive texts" and says that it timed out after the
     default limit in ms.
   - The elapsed time is within 10 s of that limit.

   Record the command, the failure lines, the elapsed time and the exit code.
5. Negative control, full mode: a temporary edit that is reverted and never committed sets only the full-mode limit to 5,000 ms. `ELZOO_SCAN_DIFFERENTIAL=full` fails after 5,000 ms and names the test. The default-mode command passes in the same edited tree. Record both, as in item 4.
6. `mix test pieces/workflow/skill/test` passes unchanged, and
   `git diff --check` exits 0.
7. Piece-only change: the hosted `check-piece` run on the exact head of the
   pull request is the small gate (`AGENTS.md` section 5). Record its run ID
   in `Local gate:`, together with the local Piece tests and
   `git diff --check`. The Piece is low risk (a test-only change), so it gets
   one light review (`AGENTS.md` section 6) and the automated review pass, or
   its authorized replacement, before the merge queue.

## Limits

- This bounds the time of this one test. It does not change what the test
  compares, its sample sizes, its seeds or its oracle.
- The limits are sized from runs on the measured hosts. A much slower host
  can fail the test by timeout. Such a failure names this test and its
  limit, which is the purpose of the change.
