# ELZ-526 — state/audit-log: verify/3 accepts the fixed search_path in both stored forms, so a secure/1 run with quote_all_identifiers on is verified

- Dependencies: ELZ-489

Closes #1252, filed from `reports/issues/qai-audit-log.md`. It
depends on ELZ-489 (pull request #1185, open), the other published task on
`state/audit-log`. Both change `lib/elzoo/audit_log.ex`, `README.md`,
`piece.json` and the PostgreSQL test file. Confirm the facts after ELZ-489 has
merged.

## Outcome and scope

A change of the ready Piece `state/audit-log` under the same Piece ID, in
`pieces/state/audit-log/**`. One Piece directory, no shared path.

Facts checked on `main` at `8b3fb9a1`. Confirm each when you start. If one
differs, stop and ask.

- `Migration.secure/1` and the creation of `elzoo_attribute()` write
  `SECURITY DEFINER SET search_path = pg_catalog, pg_temp`
  (`lib/elzoo/audit_log/migration.ex` 25, 69-70, 121). PostgreSQL stores the
  function's setting as text in `pg_proc.proconfig` when the statement runs,
  and it quotes the identifiers if `quote_all_identifiers` is on in that
  session.
- `verify/3` reads `proconfig` (`lib/elzoo/audit_log.ex` about 160) and
  requires the exact element `"search_path=pg_catalog, pg_temp"` (`secured?/1`,
  179).
- Reproduced twice (`reports/issues/qai-audit-log.md`):
  - after a normal install, `verify/3` is `:ok`;
  - `secure/1` run as a migration with `SET LOCAL quote_all_identifiers = on`
    stores `search_path="pg_catalog", "pg_temp"` for both functions, and
    `verify/3` is then `{:error, :not_secured}` in every session;
  - a later `secure/1` with the setting off restores `:ok`.
- The stored text depends only on the session that wrote it. The reading
  session's setting does not change `proconfig`, so `verify/3` itself does not
  depend on the caller's session.

## The change

**Decision: `verify/3` accepts both stored forms. No migration step, and no
change of `secure/1`.**

For `SET search_path = pg_catalog, pg_temp`, PostgreSQL writes exactly one of
two texts, depending on `quote_all_identifiers` in the writing session:
- `search_path=pg_catalog, pg_temp`;
- `search_path="pg_catalog", "pg_temp"`.

Both denote the same two schemas in the same order: a quoted lower-case name
is the same identifier. So accepting the second form accepts no weaker
configuration. The reasons for this choice:

- **It repairs existing databases with no action.** A database where
  `secure/1` or the migration already ran with the setting on verifies `:ok`
  at once, with no migration step to ship, order or forget.
- **It keeps one exact check.** Exactly these two strings are accepted. Any
  other `search_path` (another schema, another order, a missing `pg_temp`, an
  upper-case quoted name) stays `:not_secured`.
- **The other option is worse.** Making `secure/1` write the unquoted form
  needs the setting forced off around `ALTER FUNCTION`. Those are DDL
  statements in the consumer's migration, so they cannot use the one-statement
  save, off, read and restore shape of ELZ-489 and ELZ-490. A `SET LOCAL`
  inside the migration would change the consumer's migration session, and has
  no effect when the migration runs without a DDL transaction. And it would
  still leave the already-written databases needing a migration.

The change:
- `secured?/1` accepts `[_, true, config]` when `config` contains
  `"search_path=pg_catalog, pg_temp"` or `~s(search_path="pg_catalog", "pg_temp")`.
  The two strings are a module attribute with a comment that names this
  reason.
- README "Interface" (`verify/3`, about 49-51) and the definer description
  (about 91, 133): `:not_secured` means the functions are not
  `SECURITY DEFINER` with `search_path` `pg_catalog, pg_temp`. The search path
  is accepted as stored with or without identifier quoting, so
  `quote_all_identifiers` in the migration session does not matter.
  `piece.json`: the test claim names the new scenarios. No `## Changes`
  entry: a correctly secured install that was refused is now accepted, and
  nothing that was accepted is refused.
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/state/audit-log/**`, its `entries` row, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

In `test/elzoo/audit_log_postgres_test.exs`, with `run_as_migration/1` (the
file's helper).

1. **`secured_under_quoted_identifiers`**: run `Migration.secure/1` in a
   migration whose first statement is `SET LOCAL quote_all_identifiers = on`.
   - The two functions' `proconfig` is `["search_path=\"pg_catalog\", \"pg_temp\""]`
     (assert the stored text, so the test shows it reached the quoted form).
   - `verify/3` is `:ok` from a session with the setting off and from one with
     it on.
2. **`install_under_quoted_identifiers`**: `Migration.up/1` run with the same
   `SET LOCAL` gives `verify/3` `:ok`. This covers `elzoo_attribute()`'s
   `CREATE FUNCTION … SET`.
3. **`other_search_paths_refused`**: `ALTER FUNCTION … SET search_path` to each
   of `public, pg_temp`, `pg_temp, pg_catalog`, `pg_catalog` and
   `"PG_CATALOG", pg_temp` (each under both settings) gives
   `{:error, :not_secured}`. So does `SECURITY INVOKER` with the right path.
4. Every existing test of the Piece passes (T14's `secure/1` round trip
   included): `mix test pieces/state/audit-log/test` exits 0, on the worker's
   own PostgreSQL.
5. Negative control, a temporary edit that is reverted: accept only the
   unquoted string (today's `secured?/1`). Group 1 gives
   `{:error, :not_secured}`. Record it.
6. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: authorization, durable state), a green exact-head
   `check-piece`, and the full review (it changes a security check).
