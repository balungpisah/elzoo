# ELZ-529 — assembly/durable-job: the test database check says what failed, through integration/sql's harness, instead of "unreachable" for every error

- Dependencies: ELZ-455, ELZ-524

This follows up #1250, which has the same misleading "unreachable" text. The
coordinator opens this task's issue from this file, or names it in #1250, and
the PR closes it. It depends on:
- ELZ-455 (published, not yet claimed), the other published task on
  `assembly/durable-job`. It changes the same Piece's tests and `piece.json`;
- the integration/sql task, which adds `PostgresHarness.reachable!/1`'s new
  messages.

## Outcome and scope

A test-only change of the ready Piece `assembly/durable-job` under the same
Piece ID, in `pieces/assembly/durable-job/test/**`, plus `piece.json`'s test
claim. One Piece directory, no shared path.

Facts checked on `main` at `7e052aeb`. Confirm each when you start.

- `setup_database!/0` (`test/support/durable_job_test_helper.exs` 33-62) runs
  `TestRepo.query!("select 1")`. A `rescue _` turns every exception into
  "ELZOO_TEST_DATABASE_URL is unreachable" (line 55). Three test files use it.
- **This hides the real failure.** With `quote_all_identifiers = on` for the
  role, that query fails in Postgrex's type bootstrap (#1250), and the message
  says "unreachable". The text is a copy of `integration/sql`'s
  `PostgresHarness.reachable!/1`.
- **A shared helper may be used.** `assembly/durable-job` depends on
  `integration/sql`, so its copied consumer contains that Piece's test
  support. `state/lease` already loads the harness with a two-path lookup
  (repository layout, then copied consumer layout).

## The change

- The helper loads `integration/sql`'s harness with that two-path lookup,
  before its own module.
- `setup_database!/0` replaces its `select 1` and `rescue` with
  `Elzoo.DurableLog.PostgresHarness.reachable!(TestRepo)`, which runs the same
  `SELECT 1` and raises the message of `failure_message/1`:
  - "unreachable" for a connection error;
  - otherwise fixed text only: no module name taken from the failure and no
    message text (the rule of `failure_message/1` copies no text from the
    failure; its only module names are its fixed labels "Postgrex.QueryError"
    and "Postgrex.Error"), so no credential reaches the message;
  - the `quote_all_identifiers` hint for a type-bootstrap failure.

  The tests still fail closed.
- `piece.json`: the test claim names the check. No README or `lib/` change.
  The `entries` row gets the new `manifest_sha256` and `note` (keep its
  primary `job`). Then regenerate the index files.

Paths: `pieces/assembly/durable-job/test/**`,
`pieces/assembly/durable-job/piece.json`, its `entries` row, and the
generated `LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

`setup_database!/0` starts the fixed `TestRepo`, so a second Repo cannot reach
it from a test. The evidence for this call site is a recorded manual run. The message rules are tested
once, in integration/sql's `failure_message_rules`.

1. **Recorded manual run (evidence, not a proof), in the PR:** on the worker's own disposable
   database (`scripts/worker-services.py`), run
   `ALTER ROLE <test role> SET quote_all_identifiers = on`, then
   `mix test pieces/assembly/durable-job/test`. The `setup_all` failure message
   contains `Postgrex.QueryError` and `quote_all_identifiers`, not
   `unreachable`. Then `ALTER ROLE … RESET quote_all_identifiers`. Run the `RESET` in the same shell session even when the test run fails, so the disposable database is not left with the setting on. Record the
   commands and the message.
2. **Negative control:** the same run on today's helper gives "unreachable".
   Record it.
3. Every existing test passes with the setting reset:
   `mix test pieces/assembly/durable-job/test` exits 0.
4. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one light review (test-only).
