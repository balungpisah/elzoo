# ELZ-462 — workflow/run-approval-release: the test compiles without warnings in a consumer that lacks `Elzoo.Run` (Piece `workflow/run`)

- Dependencies: none

Part of the fix for #1121 (closed by ELZ-469).

## Outcome and scope

A test-only repair of the ready Piece `workflow/run-approval-release`: one file that `piece.json`
lists, `test/elzoo/run_approval_release_test.exs`. No library, Cure, example, README, `piece.json`,
Contract or index change. It is published as an ordinary task for a
claimed worker, not through the coordinator one-PR path.

The test "Isolation, copy and checked example: separate owners and release then Resource" (line 1283) binds `old_module = Elzoo.Run` (line 1286) and exercises it only when it is loaded: `workflow/run` is not in the declared closure of this Piece by design (the comment at lines 1284-1285). ELZ-463 makes compile warnings fatal in the
copied consumer, and Elixir 1.20 warns on every remote call to a module that
is not available, also behind `Code.ensure_loaded?` and also through a
variable bound to the module (`old = Elzoo.X; old.f()`). So this file would
stop every consumer whose closure holds `workflow/run-approval-release` but not `Elzoo.Run` (Piece `workflow/run`).

1. Make each guarded call to `Elzoo.Run` (Piece `workflow/run`) a call through `apply/3` with the same
   module, function and arguments: `old_module.fold()` and `old_module.limits()` (lines 1293-1294), `old_module.start_link/1` (line 1301), `old_module.command/2` (line 1312) and `old_module.status/2` (lines 1321 and 1377). Keep each
   `Code.ensure_loaded?` guard and the branch it selects exactly as now; no
   assertion, value or test name changes.
2. Add one comment above the first changed call: the module is optional in a
   copied consumer, so the call goes through `apply/3` to compile there
   without a warning. A library file must not do this;
   ELZ-469 refuses it in `lib/`.

Paths: `pieces/workflow/run-approval-release/test/elzoo/run_approval_release_test.exs` only. New external dependencies: none.

## Acceptance

- `mix test pieces/workflow/run-approval-release/test` passes with the same tests at the root, where
  the guarded branch runs.
- `rg -n 'old_module\.' <the file>` prints nothing: no direct call to the optional
  module is left. Record the output.
- The compile in a copied consumer with fatal warnings is shown by
  ELZ-463, which depends on this task and runs the
  copied consumer of this Piece; this task makes no claim about it.
- Small gate: `mix check --piece "$(git merge-base origin/main HEAD)"` and
  `git diff --check`; report the commands and exit codes. One light
  independent review (test-only); exact-head hosted `check-piece` and the
  automated review pass (or its authorized replacement) before the merge queue.
