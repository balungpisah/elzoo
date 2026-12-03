# ELZ-463 — harness: compile warnings are fatal in the copied consumer, and every changed ready Piece runs in a consumer of its own

- Dependencies: ELZ-460, ELZ-461, ELZ-462, ELZ-458, ELZ-542, ELZ-544

Part of the fix for #1121 (closed by ELZ-469).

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

It also merges after ELZ-544, which changes `AGENTS.md` and `docs/development/10-symbolic-ci.md`; pull request #1295 merges `main` after it.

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
  with the new settings: `mix test test/export_test.exs --only
  new_piece_consumer` (with the disposable database; a long run, one consumer
  for each of the ready IDs outside the inventory), exit code recorded. If
  any of them fails because of a Piece (a warning, or a test that needs a
  Piece outside the closure), stop and comment on the issue with each ID and
  its first error; the coordinator publishes a repair task for each, and this
  task depends on them. The three Pieces of the dependencies pass here.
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
