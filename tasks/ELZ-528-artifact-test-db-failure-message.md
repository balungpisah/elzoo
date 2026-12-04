# ELZ-528 — state/artifact: the test database guard says what failed, through integration/sql's harness, instead of "unreachable" for every error

- Dependencies: ELZ-491, ELZ-520, ELZ-524

This follows up #1250, which has the same misleading "unreachable" text in
`integration/sql`'s harness. The coordinator opens this task's issue from this
file, or names it in #1250, and the PR closes it. It depends on the published tasks on `state/artifact` that have not merged: ELZ-491 (claimed: `task/ELZ-491`), and ELZ-520 (in publication pull request #1248, which has not merged; if #1248 merges without it, drop it from this line). ELZ-487 has merged (#1193). It also depends on the integration/sql task that adds `failure_message/1`.

## Outcome and scope

A test-only change of the ready Piece `state/artifact` under the same Piece ID, in
`pieces/state/artifact/test/**`, plus `piece.json`'s test claim. One Piece directory,
no shared path. It changes no `lib/`, README Contract or result.

Facts checked on `main` at `7e052aeb`. Confirm each when you start. If one
differs, stop and ask.

- ``test/support/artifact_test_helper.exs`` `database_guard!/1` (line 332) raises "ELZOO_TEST_DATABASE_URL
  is unreachable: PostgreSQL tests fail closed (never skipped)" at lines
  349 and 364: once for a non-matching reply to `SELECT current_database()`, and
  once in a final `rescue` for every other exception. Its own `RuntimeError`s
  (the database-name checks) are re-raised unchanged.
- **This hides the real failure.** With `quote_all_identifiers = on` for the
  role, the first query fails inside Postgrex's type bootstrap (#1250, reproduced
  twice). The guard then reports "unreachable", although the server answered.
  The text is a copy of `integration/sql`'s `PostgresHarness.reachable!/1`
  (`test/support/durable_log_postgres_test_helper.exs` 26-37).
- **A shared helper may be used.** `state/artifact` depends on `integration/sql`
  (`piece.json` `dependencies`), so its copied consumer contains that Piece's
  test support. `state/lease`'s tests already load the harness with a
  two-path lookup (`lease_postgres_test.exs` 1-17: the repository layout, then
  the copied consumer layout). The integration/sql task adds the pure
  `PostgresHarness.failure_message/1`, which holds the rules once.

## The change

- ``test/support/artifact_test_helper.exs`` loads `integration/sql`'s harness with the same two-path lookup,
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

  Handle returned errors and exceptions from the first SQL query through
  `failure_message/1`. Keep the guard's environment and database-name checks
  outside that query error handling so their own `RuntimeError`s keep their
  existing messages. The guard still fails closed.
- `piece.json`: the test claim names the new scenario. No README or `lib/`
  change. The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/state/artifact/test/**`, `pieces/state/artifact/piece.json`, its `entries`
row, and the generated `LEDGER.md`, `docs/plans/views.md` and
`docs/plans/dependencies.mmd`.

## Acceptance

1. **`guard_names_the_failure`**, in ``test/elzoo/artifact_postgres_test.exs``: `database_guard!/1` on a
   second test Repo started with `parameters: [quote_all_identifiers: "on"]`
   and its own types module (`Postgrex.Types.define/3` in the test support, so
   its type bootstrap is not shared with the suite's Repo) raises a message
   that contains `Postgrex.QueryError` and `quote_all_identifiers`, and not
   `unreachable`. A running Repo whose PostgreSQL connection is refused,
   using the connection-error fixture pattern from ELZ-524, gives the fixed
   "unreachable" text.
2. Every existing test of the Piece passes: `mix test pieces/state/artifact/test`
   exits 0, on the worker's own services.
3. Negative control, a temporary edit that is reverted: restore today's
   guard. Group 1 then gets "unreachable". Record it.
4. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one light review (test-only).
