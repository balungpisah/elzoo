# ELZ-463 — harness: compile warnings are fatal in the copied consumer, and every changed ready Piece runs in a consumer of its own

- Dependencies: ELZ-460, ELZ-461, ELZ-462, ELZ-458, ELZ-542, ELZ-547, ELZ-554

Part of the fix for #1121 (closed by ELZ-469). Closes #1302.

## Outcome and scope

A change of shared paths (root harness, root compiler task, check selection
and the documents that describe them). No Piece, index row or Piece Contract
changes.

The copied consumer is the one check that compiles a declared closure alone.
Today it lets compile warnings pass: `Elzoo.CureConsumerCase.project/3`
(`test/support/cure_consumer_case_test_helper.exs:774-787`) writes a consumer
`mix.exs` with no `elixirc_options`, `run_consumer_suite!/5` (`:472-495`) runs
`Mix.CLI.main(["test", "--no-deps-check" | inner_tests])` without
`--warnings-as-errors`, and `Mix.Tasks.Compile.Cure` only prints Cure warnings
(`lib/mix/tasks/compile_cure.ex:82-83`). A call into a module that the closure
lacks is then only an "is undefined" warning. In addition, the small gate runs
a copied consumer of its own only for a ready ID that the change adds
(`Elzoo.CheckSelection.piece/3`, `lib/elzoo/check_selection.ex:149-185`,
`new_piece_consumers` from `added`); a changed Piece that was ready at the base
and is not in the per-ID inventory (`@consumer_ids`, 28 IDs) is never compiled
alone before its merge.

1. **Elixir warnings fatal in the consumer.** `project/3` writes
   `elixirc_options: [warnings_as_errors: true]` into the consumer project, and
   `run_consumer_suite!/5` passes `--warnings-as-errors` to the inner
   `mix test`, so a warning in a copied `lib/` file or in a copied test file
   fails the consumer suite. Every consumer built through `project/3` (per-ID,
   aggregate shards and the whole-catalogue compile of ELZ-542, own consumer of a ready ID, and the helper tests) gets it.
2. **Cure warnings fatal when the project asks for it.**
   `Mix.Tasks.Compile.Cure` fails the compile (after all sources of the run are
   compiled, listing each warning with its source file) when a Cure source
   gives a warning and either `--warnings-as-errors` is in its arguments or the
   project sets `elixirc_options: [warnings_as_errors: true]`; otherwise it
   prints them as today. A failed compile writes no manifest, so the next run
   compiles again. Whether warnings are fatal is an input of the fingerprint
   (`lib/mix/tasks/compile_cure.ex:11-18` lists the inputs today; add it there
   and in the moduledoc), so a passing run without the setting cannot make a
   later run with it look up to date. The root project already sets that option (`mix.exs:21`),
   so root Cure warnings become fatal as well. This file is copied into every
   consumer of a Cure Piece (`lib/elzoo/export.ex:43`): record the behaviour in
   `docs/consuming.md` ("the copied Cure compiler treats Cure warnings as errors
   when your project sets `warnings_as_errors`").
3. **A consumer of its own for every changed ready Piece.** In piece mode,
   every changed ID that is ready at the head and is not in `@consumer_ids`
   gets its own consumer (the existing `new_piece_consumer` tests of
   `test/export_test.exs`, 300 s limit), whether or not it was ready at the
   base. Affected mode (`mix check --affected BASE`) includes the same tests
   for the changed ready IDs of its diff. Full and part modes have no base and
   do not add them; the full check keeps the per-ID consumers, the aggregate shards and the whole-catalogue test,
   and ELZ-469 checks every ready Piece's closure in every
   mode. Update the report and LIMIT lines of `Elzoo.CheckSelection`, the
   moduledoc of `lib/mix/tasks/check.ex`, the test names and comments in
   `test/export_test.exs` and `test/test_helper.exs`, and
   `test/check_selection_test.exs` (a changed ID ready at the base and outside
   the inventory is included; an inventory ID, a non-ready directory and an
   unchanged ID are not). The tag name `new_piece_consumer` may stay.

   **The limit of an own consumer (#1302).** First measurements, taken on
   unchanged `main` (76520267) on the shared 8-core developer host. Each run
   was alone and without the outer limit (`mix test test/export_test.exs
   --trace --include new_piece_consumer:<ID> --only new_piece_consumer:<ID>`),
   at a one-minute load of 11 to 27, which is above the core count:

   | ID | Own-consumer total | Load | Longest test limit it declares |
   | --- | --- | --- | --- |
   | `assembly/checked-command` | 644.7, 717.9 and 998.5 s | 14 to 17 | 1,800,000 ms (`@tag`) |
   | `assembly/run-engine` | 1,602.4 s | 27 | 240,000 ms (`@tag`) |
   | `assembly/run-host` | 392.9 s | 12 | 180,000 ms (`@tag`) |
   | `delivery/room` | 613.5 s | 14 to 17 | 600,000 ms (`@moduletag`) |
   | `integration/text-chunking` | 15.8 s | 13 to 15 | 600,000 ms (`@tag`) |
   | `state/conversation` | failed at 635.9 s: its PostgreSQL test of 100,000 messages ran past its own 600,000 ms limit | 12 to 15 | 600,000 ms (`@tag`) |
   | `state/recipe-store` | 285.6 s | 12 to 14 | 900,000 ms (`@tag`) |
   | `workflow/skill` | 96.6 s | 14 | `:infinity` (`@tag`, `skill_differential_test.exs:264`) |

   Where the time goes, for `assembly/checked-command`: its compile takes
   22 s. With `--slowest 15` the inner suite takes 972.6 s, and 15 capacity
   tests take 97.6 % of that: the 10,000-operation runs (PostgreSQL 337.7 s,
   Memory 105.1 s) and the 65,535-pending-ASK runs (156.3 and 156.0 s).
   Those tests declare limits of 600 and 1,800 s, and the copied suite runs
   them in one outer test of 300 s. On the hosted runner, the whole Piece
   suite of `assembly/checked-command`, with the root tests of the small
   gate, took 294.6 s, and the whole `check-piece` job took 7 min 8 s
   (ELZ-439, run 46264697002). ELZ-153 measured `assembly/run-engine` at 90
   to 141 s on a quieter host. These first totals were taken under load.
   They show which IDs need an own limit. The values come from the
   measurements below.

   The repair:
   - The default limit stays 300 s. One table of per-ID entries is added to
     `Elzoo.CheckSelection` (`lib/elzoo/check_selection.ex`, next to the
     per-ID inventory), so that `mix check --piece` and `test/export_test.exs`
     read the same values. The per-ID limit that ELZ-062 keeps in
     `test/export_test.exs` for `assembly/durable-job` stays there. Each entry
     holds the ID, its measured own-consumer total and its limit, both in
     milliseconds. Each own-consumer test takes its ID's limit from the
     entry, and the default otherwise.
   - Measurement: each entry's total is the largest of three runs of the
     ID's own consumer, alone and one at a time, while the host's one-minute
     load stays below its core count. Record the load and the core count, as
     ELZ-153 did. Where a hosted `check-piece` run prints the ID's
     own-consumer total, that total is a fourth point. If the load does not
     fall below the core count during this task, record the three runs at the
     lowest load seen, and say so in the comment and in the pull request
     body. If under that fallback an ID's limit would exceed the cap, stop
     and ask the coordinator: a total measured above the core count does not
     decide that a suite must shrink. The comment next to the table names,
     for each entry, the commit, the host (cores and load) and the three
     totals. An entry needs three passing runs. An ID whose own consumer
     fails because one of its own tests runs past that test's declared limit
     is not a timeout of the harness: run it once more alone, at the lowest
     load available. If it passes, measure it as above. If it fails again,
     it takes the Piece-failure path of the acceptance (stop, comment on the
     issue, and a repair task of that Piece, which this task then depends
     on), and it has no entry until that task has merged. For
     `state/conversation` that repair task is ELZ-547
     (issue #1322); after it merges, measure `state/conversation` with its
     new test limit.
   - The rule: an ID's limit is the largest of 300 s, the longest limit that
     one test of the Piece declares, and twice the entry's measured total,
     rounded up to whole 5 minutes. No limit may exceed 3,600 s, half of the
     hosted `check-piece` job's `timeout-minutes: 120` in
     `.github/workflows/symbolic-check.yml`. Own consumers run only in
     `check-piece`, because `test/test_helper.exs` excludes their tag
     everywhere else. A Piece whose limit would exceed the cap must shrink
     its suite. Its limit is not raised past the cap.
   - Declared limits: the guard takes each test's `:timeout` tag as ExUnit
     compiled it, for every test in the test files (`test/**/*_test.exs`)
     that the Piece's `piece.json` lists. So `@tag`, `@moduletag` and
     `@describetag`, module attribute scope, nested modules and conditionals
     count as Elixir evaluates them, not as the source reads. A file that
     the running suite has loaded (a full check and each of its parts load
     every test file) is read from its loaded modules. A file it has not
     loaded (a run narrowed to some files, such as a small gate) is
     compiled in a child VM that starts ExUnit but runs no test, with the
     root test support helper loaded and no test service, before the guard
     reads its modules. The child is a process that the guard's test owns:
     it ends when that test ends, also when ExUnit kills the test on its
     limit. A file that does not compile fails the guard. A test limit
     chosen by an environment variable (`workflow/skill`'s differential
     test, issue #1315) counts with the value it compiles to in that run;
     an own consumer runs without that variable, so this is its
     default-mode value. An integer counts as declared; `:infinity` counts
     as no bound declared. For such a test the entry rests on the measured
     total alone: the test gives no bound of its own, so only the
     own-consumer limit cuts off a hang in it. If the task for #1315 merges
     before this one, `workflow/skill` gets a table entry only when the rule
     requires one (its declared default-mode limit, or twice its measured
     own-consumer total, above 300 s).
   - The guard test in `test/export_test.exs` checks, for every ready ID
     outside the inventory:
     - an ID outside the table declares no test limit above the default and
       no test without a bound;
     - a table entry's limit is not shorter than the ID's longest declared
       limit;
     - the limit is the one the rule gives from the entry's measured total
       (the guard recomputes it and fails when it differs);
     - the limit does not exceed the cap;
     - the table names only ready IDs outside the inventory.
   - Each failure message names the ID, the test file, and the evidence a
     new entry needs: the measured total, with the command it came from, the
     commit and the host's load. So nobody can satisfy the guard by adding a
     number without a measurement. The table is in `lib/elzoo/check_selection.ex`, a
     shared path. Only a task that lists that path may change an entry, and
     its pull request body records the runs.
   - A small gate runs the own consumers of the changed IDs one after
     another. When their limits add up to more than 3,600 s,
     `mix check --piece` prints, before it runs any test,
     `ELZOO OWN CONSUMERS OVER BUDGET: <s> s > 3600 s ids=<IDs>` (in a hosted
     run as a `::warning` line), and then runs them. It does not refuse: the
     limits are ceilings well above the hosted totals, and a change that must
     touch two slow Pieces together has no other check. If such a run
     reaches the job's 120 minutes, the job fails, and the line has named
     the IDs.
   - Why not the sum of the declared limits: inside the copied consumer the
     inner ExUnit already stops each test at its own declared limit, so a
     hang inside a test fails the inner suite and is reported. The outer
     limit only bounds the whole run. The sum (for `assembly/checked-command`
     about 10,200 s) is longer than the hosted job, so the outer limit could
     not report a hang outside a test before the job is killed.
   - No test is excluded from an own-consumer run. A consumer that runs past
     its limit still fails with `ExUnit.TimeoutError` and is reported.
   - Update the comment above `@new_piece_consumer_timeout`, and the limit
     paragraph of `docs/development/10-symbolic-ci.md` ("Each of these tests
     has a limit of 300 s"), to say the same.
4. **Documents.** `AGENTS.md` section 5, the paragraph that starts "A Piece
   task changes only files": a ready Piece that the change touches and that
   has no per-ID consumer runs once in a copied consumer of its own, and
   compile warnings (Elixir and Cure) are errors in every copied consumer;
   remove the sentence that a changed Piece that was ready at the base is not
   exported on its own. `docs/development/10-symbolic-ci.md`: the same, where
   it describes the small gate.

**Pieces that warn today** (checked on `main` at 5eb2d6fd, not by a consumer
run): no Piece `lib/` file references a module outside its closure in a way
that warns (the one out-of-closure reference, `state/event-log` →
`Elzoo.Checkpoint`, is an `apply` literal and gives no warning; it is removed
by ELZ-459). The 64 Cure sources compile with no
Cure warning. Three Piece test files call modules that a consumer of that
Piece lacks, through a guard or a variable, which Elixir 1.20 still reports as
a warning: `delivery/data-stream` (the root `Elzoo.Registry` and `Elzoo.Export`),
`integration/observability` (the root `Elzoo.Registry` and `Elzoo.Export`,
and `Jason.decode!/1`, as Jason is no provider of its closure) and `workflow/run-approval-release`
(`Elzoo.Run`). The three dependencies of this task repair them. The
aggregate consumer holds the first two today, so this task must merge after
them. ELZ-458 also edits
`test/support/cure_consumer_case_test_helper.exs` (its consumer runtime
script), so this task merges after it too.

Paths: `test/support/cure_consumer_case_test_helper.exs`,
`test/cure_consumer_case_helper_test.exs`, `lib/mix/tasks/compile_cure.ex`,
`test/compile_cure_fingerprint_test.exs`, `lib/elzoo/check_selection.ex`,
`test/check_selection_test.exs`, `lib/mix/tasks/check.ex`,
`test/export_test.exs`, `test/test_helper.exs`, `AGENTS.md`,
`docs/development/10-symbolic-ci.md`, `docs/consuming.md`. New external
dependencies: none.

It merges after ELZ-542, which changes `test/export_test.exs`, `test/support/cure_consumer_case_test_helper.exs`, `lib/elzoo/check_selection.ex`, `lib/mix/tasks/check.ex`, `test/check_selection_test.exs` and `docs/development/10-symbolic-ci.md`; pull request #1295 merges `main` after it and applies item 1 to the shard consumers and the whole-catalogue compile.

It also merges after ELZ-554, which changes `AGENTS.md` and `docs/development/10-symbolic-ci.md`; pull request #1295 merges `main` after it.

## Acceptance

- Helper tests in `test/cure_consumer_case_helper_test.exs`, each with a
  consumer written by `project/3` and run by `run_consumer_suite!/5`:
  - a `lib/` module with `def rare(x), do: Elzoo.NotCopied.go(x)` that no test
    calls: the suite fails, and the output names `Elzoo.NotCopied.go/1`;
  - a test file with the same call in an unexecuted branch: the suite fails;
  - the same project without the call: the suite passes.
- `test/compile_cure_fingerprint_test.exs` (or a new root test next to it): a
  Cure source for which the pinned Cure returns a warning fails
  `mix compile.cure` with `warnings_as_errors` set and with
  `--warnings-as-errors`, and passes with a printed warning without both; no
  manifest is written by the failed run. Find such a source first; if the
  pinned Cure gives no warning for any source you try, record the sources
  tried and use, as the negative control instead, a temporary edit of
  `compile_cure.ex` that adds one warning to a successful compile result
  (recorded and reverted), and say so in `Limits:`.
- `test/check_selection_test.exs`: the cases of part 3 pass.
- Every ready ID outside the per-ID inventory runs once in its own consumer
  with the new settings and the repaired limits: `mix test test/export_test.exs --only
  new_piece_consumer` (with the disposable database; a long run, one consumer
  for each of the ready IDs outside the inventory). It may run in parts (by
  family, one part at a time, each holding the one database-server slot).
  Record each ID's command, exit code and total in the pull request body.
  An ID that fails only while the host load is high (a timeout, or a test
  that passes alone) is run once more alone before it counts. Record both
  runs, and report a test that fails only under load to the coordinator by
  name and output. This task repairs a timeout of the harness limit (the
  limit table above). If an ID fails because of a Piece (a warning, or a
  test that needs a Piece outside the closure, or a test that fails again
  alone, including a test that runs past its own declared limit), stop and comment on the issue with each ID and its first error;
  the coordinator publishes a repair task for each, and this task depends
  on them. The three Pieces of the dependencies pass here.
- The measurements of the limit table are recorded as the repair says, with
  the commit, the host's cores and load, and the three totals of each entry.
- The guard test of the limit table passes. Negative controls, each a
  temporary edit that is reverted and never committed. Record each output.
  - (a) Remove `assembly/checked-command` from the table: the guard fails
    and names it, its test file with the 1,800,000 ms limit, and the
    evidence a new entry needs.
  - (b) Change one entry's measured total, so that the rule gives another
    limit, without changing the entry's limit: the guard fails, because the
    recomputed limit differs.
  - (c) Add, to a test file of a small ready ID outside the table (for
    example `core/effect`), a test with `@tag timeout: :infinity` that
    calls `Process.sleep(:infinity)`. The guard fails and names that ID.
    Run that ID's own consumer alone: it fails with `ExUnit.TimeoutError`
    after the default limit of 300 s. So a consumer that really hangs is
    still cut off and reported.
  - (d) In a test file of a small ready ID outside the table, set a module
    attribute to 600,000 and use it in a `@tag timeout:` in two places:
    after a nested module that sets the same attribute to 1,000, and after
    an `if` that would set it to 1,000 but does not run. The guard fails
    and names the 600,000 ms limit. A fixture test of the reader covers
    the same two cases and the tag forms; with the child compiling
    nothing, it fails.
  - (e) The reader's child ends with its owner: an owner test that ExUnit
    kills on its limit while the child compiles leaves no child process
    running. Negative control: with the child started without the owned
    cleanup, it keeps running after its owner is killed.
- The over-budget line of `mix check --piece`: in `test/check_selection_test.exs`, a
  Piece-only change of two table IDs whose limits add up to more than
  3,600 s selects both own consumers and prints the line naming both IDs. A
  change of one of them prints no line. Negative control: with the check
  removed, the first case prints no line and fails.
- Negative control, recorded and reverted: in a temporary edit, add
  `def rare(x), do: Elzoo.Checkpoint.take(x)` to a `lib/` file of a ready
  Piece outside the inventory whose closure lacks `state/checkpoint`, and run
  `mix test test/export_test.exs --only new_piece_consumer:<that ID>`: its own
  consumer fails with the warning.
- Shared executable paths: run `mix check --affected origin/main` (one
  database slot) and `git diff --check`; report the commands and exit codes.
  Full hosted check on the exact head, the review that `AGENTS.md` section 6
  requires, and the automated review pass (or its authorized replacement)
  before the merge queue.
