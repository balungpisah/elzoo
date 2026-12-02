# ELZ-530 — integration/jobs: the test database check says what failed instead of "unreachable" for every error

- Dependencies: none

This follows up #1250, which has the same misleading "unreachable" text. The
coordinator opens this task's issue from this file, or names it in #1250, and
the PR closes it. No published task changes `integration/jobs`: none in
`tasks/` on `main` (ELZ-452 to ELZ-497) or in publication pull request #1248
(ELZ-498 to ELZ-523).

## Outcome and scope

A test-only change of the ready Piece `integration/jobs` under the same Piece
ID, in `pieces/integration/jobs/test/**`, plus `piece.json`'s test claim. One
Piece directory, no shared path.

Facts checked on `main` at `7e052aeb`. Confirm each when you start.

- `setup_database!/0` (`test/support/jobs_test_helper.exs` 22-50) runs
  `TestRepo.query!("select 1")`. A `rescue _` turns every exception into
  "ELZOO_TEST_DATABASE_URL is unreachable" (line 43).
- **This hides the real failure.** With `quote_all_identifiers = on` for the
  role, the query fails in Postgrex's type bootstrap (#1250), and the message
  says "unreachable".
- **Why it cannot use the shared harness.** `integration/jobs` depends only on
  `state/event-log` and `state/outbox`, not on `integration/sql`. So its copied
  consumer does not contain `integration/sql`'s harness, and the
  `failure_message/1` that the other guards call (the integration/sql task) is
  not available here. Adding a Piece dependency only for test support would
  add a Need that the Piece's library does not have. So this Piece keeps its
  own copy of the same rules.

## The change

- The helper gets a private `failure_message/1` with the same rules as
  `integration/sql`'s:
  - a `DBConnection.ConnectionError` is "ELZOO_TEST_DATABASE_URL is
    unreachable: PostgreSQL tests fail closed (never skipped)";
  - any other exception is "PostgreSQL test database refused the first query:
    <module>: <message>";
  - a `Postgrex.QueryError` whose message says a type "can not be handled by
    the types module" adds "quote_all_identifiers may be on for this role or
    database".

  The message never includes the URL. A comment names `integration/sql`'s
  harness as the text it mirrors.
- `setup_database!/0` raises `failure_message/1` of the rescued exception.
  The tests still fail closed.
- `piece.json`: the test claim names the check. No README or `lib/` change.
  The `entries` row gets the new `manifest_sha256` and `note` (keep its
  primary `job`). Then regenerate the index files.

Paths: `pieces/integration/jobs/test/**`, `pieces/integration/jobs/piece.json`,
its `entries` row, and the generated `LEDGER.md`, `docs/plans/views.md` and
`docs/plans/dependencies.mmd`.

## Acceptance

1. **`failure_message_rules`**, in `test/elzoo/jobs_test.exs` (no database
   needed): `failure_message/1` (public with `@doc false`, so the test can call
   it) on a constructed `DBConnection.ConnectionError`, on a
   `Postgrex.QueryError` with "type `int4` can not be handled by the types
   module Postgrex.DefaultTypes", and on an `ArgumentError` gives the three
   texts above. None holds the URL.
2. **Recorded manual run (evidence, not a proof), in the PR:** on the worker's own disposable
   database, `ALTER ROLE <test role> SET quote_all_identifiers = on`, then
   `mix test pieces/integration/jobs/test`. The `setup_all` message contains
   `Postgrex.QueryError` and `quote_all_identifiers`. Then reset the role
   (`ALTER ROLE … RESET quote_all_identifiers`). Run the `RESET` in the same shell session even when the test run fails, so the disposable database is not left with the setting on.
3. Every existing test passes: `mix test pieces/integration/jobs/test` exits 0.
4. Negative control, a temporary edit that is reverted: make
   `failure_message/1` return the old fixed text. Group 1 fails. Record it.
5. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one light review (test-only).
