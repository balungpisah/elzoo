# ELZ-461 — integration/observability: the test compiles without warnings in a consumer that lacks the root harness modules `Elzoo.Registry` and `Elzoo.Export` and the package Jason

- Dependencies: none

Part of the fix for #1121 (closed by ELZ-469).

## Outcome and scope

A test-only repair of the ready Piece `integration/observability`: one file that `piece.json`
lists, `test/elzoo/observability_copy_test.exs`. No library, Cure, example, README, `piece.json`,
Contract or index change. It is published as an ordinary task for a
claimed worker, not through the coordinator one-PR path.

The copy test does its work only when `Code.ensure_loaded?(Elzoo.Registry)` is true (line 7), that is in the repository. Inside that branch it calls the root harness modules `Elzoo.Registry` and `Elzoo.Export`, which are never copied, and `Jason.decode!/1` (line 26), although Jason is no provider of this Piece's closure (providers `prometheus`, `ddskerl`, `telemetry`, `elixir`, `otp`; dependency `runtime/telemetry`, providers `telemetry`, `elixir`, `otp`). ELZ-463 makes compile warnings fatal in the
copied consumer, and Elixir 1.20 warns on every remote call to a module that
is not available, also behind `Code.ensure_loaded?` and also through a
variable bound to the module (`old = Elzoo.X; old.f()`). So this file would
stop every consumer whose closure holds `integration/observability` (none of them holds the root harness modules or Jason).

1. Make each guarded call to the root harness modules `Elzoo.Registry` and `Elzoo.Export` a call through `apply/3` with the same
   module, function and arguments: `Elzoo.Registry.load!()` (line 25), `Elzoo.Export.plan!/3` (line 34) and `Elzoo.Export.write!/1` (line 35); `Code.ensure_loaded?(Elzoo.Application)` at line 77 is no call and stays. Replace `Jason.decode!()` at line 26 with OTP's `:json.decode/1` (OTP 27 and later, part of `stdlib`, so no declaration is needed), which gives the same map for `piece.json`. Keep each
   `Code.ensure_loaded?` guard and the branch it selects exactly as now; no
   assertion, value or test name changes.
2. Add one comment above the first changed call: the module is optional in a
   copied consumer, so the call goes through `apply/3` to compile there
   without a warning. A library file must not do this;
   ELZ-469 refuses it in `lib/`.

Paths: `pieces/integration/observability/test/elzoo/observability_copy_test.exs` only. New external dependencies: none.

## Acceptance

- `mix test pieces/integration/observability/test` passes with the same tests at the root, where
  the guarded branch runs.
- `rg -n 'Elzoo\.(Registry|Export)\.' <the file>` prints nothing: no direct call to the optional
  module is left, and `rg -n 'Jason\.' <the file>` prints nothing. Record
  both outputs.
- The compile in a copied consumer with fatal warnings is shown by
  ELZ-463, which depends on this task and runs the
  copied consumer of this Piece; this task makes no claim about it.
- Small gate: `mix check --piece "$(git merge-base origin/main HEAD)"` and
  `git diff --check`; report the commands and exit codes. One light
  independent review (test-only); exact-head hosted `check-piece` and the
  automated review pass (or its authorized replacement) before the merge queue.
