# ELZ-525 — state/lease: the OD-1a schema check reads the catalog with quote_all_identifiers off, whatever the caller's session has, and leaves the caller's setting as it was

- Dependencies: ELZ-519, ELZ-524

Closes #1251, filed from `reports/issues/qai-lease.md`. It depends on
ELZ-519 (published in pull request #1248), the other published task on
`state/lease`. Both change `lib/elzoo/lease/postgres.ex`, `README.md` and
`piece.json`. It also depends on the integration/sql task
(ELZ-524), whose
`PostgresHarness.failure_message/1` the guard calls. Confirm the facts after
both have merged.

## Outcome and scope

A change of the ready Piece `state/lease` under the same Piece ID, in
`pieces/state/lease/**`. One Piece directory, no shared path.

Facts checked on `main` at `8b3fb9a1`. Confirm each when you start. If one
differs, stop and ask.

- `Elzoo.Lease.Postgres` pins migration v1's shape as text "exactly as
  PostgreSQL renders them" (`lib/elzoo/lease/postgres.ex` 32-60). `shape/1`
  (97-115) reads it in two statements:
  - `information_schema.columns.data_type` and `column_default`;
  - `pg_get_constraintdef(c.oid)`.

  `compare_shape/3` (121-) compares by equality.
- The check runs in `new/2` (79), in `schema_check/1` (84, public), and
  before every holder write (`store_write/7`, 239) and every `confirm/6`
  (253).
- `format_type` and `pg_get_constraintdef` render identifiers through
  `quote_identifier`, which honours the session's `quote_all_identifiers`.
  Reproduced twice (`reports/issues/qai-lease.md`). With `SET
  quote_all_identifiers = on` on the Repo connection, `new/2` returns
  `{:error, {:schema, …}}` for a correct v1 schema:
  - `text` and `bytea` come back as `"text"` and `"bytea"`;
  - `bigint` and `integer`, which are keywords, stay unquoted;
  - every constraint definition comes back quoted.
- With a role- or database-level setting, Postgrex fails before this code runs
  (`reports/issues/qai-integration-sql.md`). The defect is reached through a
  session-level `SET` (for example a Repo `after_connect`).
- The test helper's `database_guard!/1`
  (`test/support/lease_test_helper.exs` 63-96) turns every error into
  "ELZOO_TEST_DATABASE_URL is unreachable", the same misleading message as
  integration/sql's harness.

## The change

- **Both shape reads become one statement** that saves the caller's
  `quote_all_identifiers`, sets it off, reads, and sets the saved value back.
  Each step is a `MATERIALIZED` CTE that the next one reads, the shape of
  ELZ-489's `stream_index_state/2` (pull request #1185) and ELZ-490's (pull
  request #1182):

  ```
  WITH saved AS MATERIALIZED (SELECT current_setting('quote_all_identifiers') AS value),
       unquoted AS MATERIALIZED (SELECT set_config('quote_all_identifiers', 'off', true) FROM saved),
       cols AS MATERIALIZED (SELECT … FROM unquoted, information_schema.columns c WHERE …),
       cons AS MATERIALIZED (SELECT … pg_get_constraintdef(c.oid) … FROM unquoted, pg_constraint c … WHERE …),
       restored AS MATERIALIZED (SELECT set_config('quote_all_identifiers', saved.value, true)
                                 FROM saved, (SELECT count(*) FROM cols) a, (SELECT count(*) FROM cons) b)
  SELECT … FROM restored, …
  ```

  Checked by hand on PostgreSQL 19.0 with a session `SET … = on`: the CTE
  reads `text`, `PRIMARY KEY (stream)` and `CHECK ((n >= 0))` unquoted, and
  `SHOW quote_all_identifiers` is still `on` afterwards. It also stays `on`
  inside an explicit transaction with `SET LOCAL … = on`. If the statement
  raises, its transaction is aborted and the rollback restores the setting.
  The pins and `compare_shape/3` are unchanged.
- **The test helper's guard** names what failed. In both places where it
  raises "unreachable" today (the `SELECT current_database()` reply and the
  final `rescue`), it raises
  `Elzoo.DurableLog.PostgresHarness.failure_message/1` of the error or
  exception instead. `lease_postgres_test.exs` already loads that harness (it
  looks in the repository layout, then in the copied consumer layout). The
  helper must load it itself, with the same two-path lookup, before its own
  module is compiled. Otherwise the call is an undefined-module warning in
  `lease_test.exs`, which loads the helper but not the harness, and warnings
  are errors in the gate. Its own
  `RuntimeError`s (the database-name checks) pass through unchanged. The
  message never includes the URL or a credential.
- **README** "Boundary and limits", at the OD-1a paragraph (about line 100):
  the check reads the catalog with `quote_all_identifiers` off inside its own
  statement and leaves the caller's setting unchanged, so a session that sets
  it on is checked the same as one that does not. **`piece.json`**: the test
  claim names the new scenarios. No `## Changes` entry: a correct schema that
  was refused is now accepted, and nothing that was accepted is refused.
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/state/lease/**`, its `entries` row, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

In `test/elzoo/lease_postgres_test.exs`, on a checked-out connection of the
test Repo (`TestRepo.checkout/1`), which ends with `RESET
quote_all_identifiers`.

1. **`schema_check_ignores_session_quoting`**: with `SET quote_all_identifiers
   = on` on the connection:
   - `Elzoo.Lease.Postgres.new/2` returns `{:ok, _}`;
   - `schema_check/1` returns `:ok`;
   - a claim, a renewal and a `confirm/6` succeed as with the setting off;
   - `SHOW quote_all_identifiers` is `on` after each call.
2. **`schema_check_inside_caller_transaction`**: inside `TestRepo.transaction`
   with `SET LOCAL quote_all_identifiers = on`, `schema_check/1` returns `:ok`
   and `SHOW` is still `on` afterwards in that transaction.
3. **`schema_check_still_refuses`**: with the setting on, a schema with one
   changed column type (for example `low_water integer`) and one with a
   dropped constraint each return `{:error, {:schema, _}}`.
4. **`guard_names_the_failure`**: the guard on a Repo started with
   `parameters: [quote_all_identifiers: "on"]` and its own types module
   (`Postgrex.Types.define/3`, so its type bootstrap is not shared) raises a
   message that names `Postgrex.QueryError` and the `quote_all_identifiers`
   hint, not "unreachable". A stopped Repo still gives "unreachable".
5. Every existing test of the Piece passes: `mix test pieces/state/lease/test`
   exits 0, on the worker's own PostgreSQL.
6. Negative controls, temporary edits that are reverted, each recorded:
   - restore today's two plain shape reads: group 1 gives
     `{:error, {:schema, _}}`;
   - drop the `restored` step: group 2's `SHOW` inside the caller's
     transaction is `off` after `schema_check/1` (group 1, in autocommit, does
     not show it: a `set_config(…, true)` ends with its statement).
7. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: durable state, concurrency), a green exact-head
   `check-piece`, and one review.
