# ELZ-527 — state/recipe-store: the test database guard says what failed, through integration/sql's harness, instead of "unreachable" for every error

- Dependencies: ELZ-488, ELZ-524

This follows up #1250, which has the same misleading "unreachable" text in
`integration/sql`'s harness. The coordinator opens this task's issue from this
file, or names it in #1250, and the PR closes it. It depends on ELZ-488 (published, claimed: `task/ELZ-488`), the other published task on `state/recipe-store`, which changes the same test support, and on the integration/sql task that adds `failure_message/1`. ELZ-487 on this Piece's dependency `state/artifact` has merged.

## Outcome and scope

A test-only change of the ready Piece `state/recipe-store` under the same Piece ID, in
`pieces/state/recipe-store/test/**`, plus `piece.json`'s test claim. One Piece directory,
no shared path. It changes no `lib/`, README Contract or result.

Facts checked on `main` at `7e052aeb`. Confirm each when you start. If one
differs, stop and ask.

- ``test/support/recipe_store_test_helper.exs`` `database_guard!/1` (line 111) raises "ELZOO_TEST_DATABASE_URL
  is unreachable: PostgreSQL tests fail closed (never skipped)" at lines
  128 and 140: once for a non-matching reply to `SELECT current_database()`, and
  once in a final `rescue` for every other exception. Its own `RuntimeError`s
  (the database-name checks) are re-raised unchanged.
- **This hides the real failure.** With `quote_all_identifiers = on` for the
  role, the first query fails inside Postgrex's type bootstrap (#1250, reproduced
  twice). The guard then reports "unreachable", although the server answered.
  The text is a copy of `integration/sql`'s `PostgresHarness.reachable!/1`
  (`test/support/durable_log_postgres_test_helper.exs` 26-37).
- **A shared helper may be used.** `state/recipe-store` depends on `integration/sql`
  (`piece.json` `dependencies`), so its copied consumer contains that Piece's
  test support. `state/lease`'s tests already load the harness with a
  two-path lookup (`lease_postgres_test.exs` 1-17: the repository layout, then
  the copied consumer layout). The integration/sql task adds the pure
  `PostgresHarness.failure_message/1`, which holds the rules once.

## The change

- ``test/support/recipe_store_test_helper.exs`` loads `integration/sql`'s harness with the same two-path lookup,
  before its own module, so the call compiles without an undefined-module
  warning in every test file that loads the helper.
- In both places that raise "unreachable" today, the guard raises
  `Elzoo.DurableLog.PostgresHarness.failure_message/1` of the error or the
  exception. So:
  - a connection error still reads "unreachable";
  - a refused query is described by fixed text only: no module name taken
    from the failure and no message text (the rule of `failure_message/1`
    copies no text from the failure; its only module names are its fixed
    labels "Postgrex.QueryError" and "Postgrex.Error"), so no credential
    reaches the message;
  - a type-bootstrap failure adds the `quote_all_identifiers` hint.

  The guard's own `RuntimeError`s pass through unchanged, and the tests still
  fail closed.
- `piece.json`: the test claim names the new scenario. No README or `lib/`
  change. The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/state/recipe-store/test/**`, `pieces/state/recipe-store/piece.json`, its `entries`
row, and the generated `LEDGER.md`, `docs/plans/views.md` and
`docs/plans/dependencies.mmd`.

## Acceptance

1. **`guard_names_the_failure`**, in ``test/elzoo/recipe_store_test.exs``: `database_guard!/1` on a
   second test Repo started with `parameters: [quote_all_identifiers: "on"]`
   and its own types module (`Postgrex.Types.define/3` in the test support, so
   its type bootstrap is not shared with the suite's Repo) raises a message
   that contains `Postgrex.QueryError` and `quote_all_identifiers`, and not
   `unreachable`. A stopped Repo still gives the "unreachable" text.
2. Every existing test of the Piece passes: `mix test pieces/state/recipe-store/test`
   exits 0, on the worker's own services.
3. Negative control, a temporary edit that is reverted: restore today's
   guard. Group 1 then gets "unreachable". Record it.
4. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one light review (test-only).
