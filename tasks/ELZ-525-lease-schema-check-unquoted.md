# ELZ-525 — state/lease: the OD-1a schema check reads the catalog with quote_all_identifiers off, whatever the caller's session has, and leaves the caller's setting as it was

- Dependencies: ELZ-519, ELZ-524, ELZ-551

Closes #1251. It depends on
ELZ-519 (published in pull request #1248), the other published task on
`state/lease`. Both change `lib/elzoo/lease/postgres.ex`, `README.md` and
`piece.json`. It also depends on the integration/sql task
(ELZ-524), whose
`PostgresHarness.failure_message/1` the guard calls. Confirm the facts after
both have merged.

## Outcome and scope

A change of the ready Piece `state/lease` under the same Piece ID, in
`pieces/state/lease/**`. One Piece directory, no shared path.

Facts checked after ELZ-551 merged. Confirm each when you start. If one
differs, stop and ask.

- `Elzoo.Lease.Postgres` pins migration v1's shape as text as PostgreSQL renders it.
  `shape/1` calls `catalog/1`, which reads eight column fields (including
  `information_schema.columns.data_type` and `column_default`), reads constraints
  via `pg_get_constraintdef(c.oid)`, and reads `server_version_num`.
  The column and constraint reads qualify their catalog names and operators.
  The constraint statement pins `search_path` to `pg_catalog` while it renders
  constraints and restores it inside the statement. `compare_shape/3` uses
  the resulting text and the server version to check the pins and the optional
  lookup group.
- The check runs in `new/2` (79), in `schema_check/1` (84, public), and
  before every holder write (`store_write/7`, 239) and every `confirm/6`
  (253).
- `format_type` and `pg_get_constraintdef` render identifiers through
  `quote_identifier`, which honours the session's `quote_all_identifiers`.
  Reproduced twice (#1251). With `SET
  quote_all_identifiers = on` on the Repo connection, `new/2` returns
  `{:error, {:schema, …}}` for a correct v1 schema:
  - `text` and `bytea` come back as `"text"` and `"bytea"`;
  - `bigint` and `integer`, which are keywords, stay unquoted;
  - every constraint definition comes back quoted.
- With a role- or database-level setting, Postgrex fails before this code runs
  (#1250). The defect is reached through a
  session-level `SET` (for example a Repo `after_connect`).
- The test helper's `database_guard!/1` reports failed
  `SELECT current_database()` replies and rescued exceptions other than
  RuntimeError as "ELZOO_TEST_DATABASE_URL is unreachable". It re-raises
  RuntimeErrors, including its own database-name refusals. ELZ-524's
  integration/sql harness distinguishes a connection error from a rejected
  first query with `PostgresHarness.failure_message/1`.

## The change

- **Both shape reads become one statement.** Keep the catalog name and operator
  qualifications, the eight column fields and the `catalog/1` return shape.
  Save both session settings in a materialized CTE, then turn off
  `quote_all_identifiers` in a dependent materialized CTE. Materialize the columns
  under the caller's `search_path` before a dependent CTE pins `search_path` to
  `pg_catalog`. Materialize the constraints after the pin. Restore both saved
  settings after consuming the constraints, and make the final result consume
  the restoration even if either or both catalog reads are empty. Use
  transaction-local settings so rollback restores them if the statement fails.
  Keep the pins, including the optional lookup group, and `compare_shape/3`
  unchanged.
- **The test helper's guard** formats errors and exceptions from
  `SELECT current_database()` with
  `Elzoo.DurableLog.PostgresHarness.failure_message/1`. Ecto repository lookup
  raises a RuntimeError for a stopped Repo, so resolve the Repo before the
  query and classify its absence as a connection failure. The guard's own
  database-name RuntimeErrors pass through unchanged. Move the existing
  two-path harness lookup to the shared helper before its module is compiled,
  so both test files can load it without an undefined-module warning.
  The diagnostic never includes the URL or a credential.
- **README** "Boundary and limits", at the OD-1a paragraph (about line 100):
  the check reads the catalog with `quote_all_identifiers` off inside its own
  statement and leaves the caller's setting unchanged, so a session that sets
  it on is checked the same as one that does not. **`piece.json`**: the test
  claim names the new scenarios. No `## Changes` entry: a correct schema that
  was refused is now accepted, and nothing that was accepted is refused.
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256`, the `note` equal to the manifest Contract, and
  `disposition: ready-contract` per AGENTS.md (keep its primary `job`).
  Then regenerate the index files.

Paths: `pieces/state/lease/**`, its `entries` row, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

In `test/elzoo/lease_postgres_test.exs`. Cases 1 and 3 use
`TestRepo.checkout/1` and end with `RESET quote_all_identifiers`. Case 2
uses the connection checked out by `TestRepo.transaction/1` and its
transaction-local setting. Case 4 uses a dedicated Repo.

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
   - restore the pre-change `catalog/1`, including ELZ-551's constraint
    statement with its `search_path` pin: group 1 gives `{:error, {:schema, _}}`;
  - omit only the `quote_all_identifiers` restoration, retaining the
    `search_path` restoration: group 2's `SHOW` inside the caller's transaction
    is `off` after `schema_check/1`. Autocommit ends the local setting with
    the statement.
7. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: durable state, concurrency), a green exact-head
   `check-piece`, and one review.
