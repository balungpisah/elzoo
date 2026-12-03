# ELZ-555 — spikes/ash_foundation: the comparison support compiles integration/sql's LookupMigration

- Dependencies: none

Repair of the red `main` push run Check 47145694931 on 2eea5a39 (the merge of
pull request #1328, ELZ-454), classified `defect` on issue #98. Fix forward:
a new commit on `main`, no revert.

## Outcome and scope

Facts checked on `main` at 2eea5a39. Confirm each when you start, and stop
and ask if one differs.

- `spikes/ash_foundation/test/support/durable_log_comparison.exs:4-15`
  compiles a fixed list of Piece sources into the spike's test VM, among them
  `pieces/integration/sql/lib/elzoo/durable_log/postgres.ex` and
  `pieces/integration/sql/lib/elzoo/durable_log/postgres/migration.ex`. It
  then requires `pieces/integration/sql/test/support/durable_log_postgres_test_helper.exs`
  (`:17-19`).
- Since ELZ-454 that helper also defines `Elzoo.DurableLog.TestLookupMigration`,
  whose `up/0` and `down/0` call `Elzoo.DurableLog.Postgres.LookupMigration`
  (`durable_log_postgres_test_helper.exs:16-20`). That module lives in
  `pieces/integration/sql/lib/elzoo/durable_log/postgres/lookup_migration.ex`,
  which the list does not compile.
- So the spike's test VM compiles the helper with two calls to an unavailable
  module. Elixir reports them as warnings, and the spike's
  `mix test --warnings-as-errors` (the `ash_spike` stage of `mix check`, run
  in `check-root`) aborts after all 32 scenarios pass: `ERROR! Test suite
  aborted after successful execution due to warnings while using the
  --warnings-as-errors option`, and then `** (Mix) Ash spike failed: mix test --warnings-as-errors`.
- Reproduced on a developer host (Elixir 1.20.5, OTP 29.1.3). In
  `spikes/ash_foundation`, `MIX_ENV=test mix test --warnings-as-errors`
  exits 1 at 2eea5a39, with the `LookupMigration.up/0` and `down/0` warnings
  from `durable_log_postgres_test_helper.exs:18-19`. At d8fb1c39, the first
  parent and the last green `main`, it exits 0 (`Result: 32 passed`).
- The small gate of ELZ-454 (a Piece-only change of `integration/sql`) does not
  run the Ash spike, so the gap reached `main`.

The repair: add
`"pieces/integration/sql/lib/elzoo/durable_log/postgres/lookup_migration.ex"`
to the `files` list of `durable_log_comparison.exs`, after `migration.ex`. No
other change. The spike's scenarios stay as they are. Do not touch the SQL
helper or any Piece.

Paths: `spikes/ash_foundation/test/support/durable_log_comparison.exs` only.
This is a spike-only change.

### Not in scope

- `spikes/command-store-fit/test/command_store_fit_test.exs` also requires
  the SQL helper. That spike has no Mix project and no CI step (it is run by
  hand through `run.exs`), so it is not part of this repair.

## Acceptance

1. Before the change, on the task branch at its base: in
   `spikes/ash_foundation`, `MIX_ENV=test mix test --warnings-as-errors`
   exits 1 with the two `LookupMigration` warnings. Record the output.
2. After the change: the same command exits 0 with `Result: 32 passed` and no
   warning from Elzoo sources. `mix format --check-formatted` in the spike
   exits 0. The spike's checks follow `AGENTS.md` section 5's spike-only
   rule.
3. `git diff --check` exits 0. The hosted check on the exact head is green.
   For this path that is `check-spike`, with the Ash checks, because the
   spike changed. A light review is enough (a one-line test-support change),
   then the queue under the red-`main` exception of
   `docs/development/13-coordinator.md`. The push run of `main` after the
   merge must be green, and that run closes the repair on issue #98.
