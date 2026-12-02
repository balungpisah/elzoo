# ELZ-454 — integration/sql: PostgreSQL lookup keys with a migration

- Dependencies: ELZ-453

Part of the fix for #1125 (closed by ELZ-455).

## Outcome and scope

Change `pieces/integration/sql/**` under the existing Piece ID
`integration/sql`: implement the optional Store operation `lookup/3` and the
lookup-key rules of ELZ-453 in
`Elzoo.DurableLog.Postgres`.

1. **Migration.** New `Elzoo.DurableLog.Postgres.LookupMigration`, invoked
   from a consumer-owned Ecto migration after the existing
   `Elzoo.DurableLog.Postgres.Migration`: adds the nullable column
   `lookup_key text` to `elzoo_log_records` with a CHECK of 1..512 octets, and
   the unique index `(stream, lookup_key) WHERE lookup_key IS NOT NULL`;
   `down` drops both. It honours the migration prefix as `Migration` does.
   Existing rows keep `NULL` (digests do not cover the key).
2. **Provider.** `append` writes `lookup_key` only when a record carries one;
   it refuses a key already held by a committed, unpruned record of the
   stream with `{:rejected, :duplicate_lookup_key}` inside the same
   transaction that locks the head, after the CAS check, and writes nothing.
   `lookup/3` returns the committed row, with its `lookup_key` set, at or
   below the head and above `low_water`, never a staged tail row (it selects
   the record columns plus `lookup_key`; `@record_fields` has no key
   column). `read` and `read_at` do not select
   the new column, so a database without `LookupMigration` keeps working for
   every existing operation; `lookup/3` or a keyed append on such a database
   returns `{:error, :lookup_unsupported}` / `{:rejected, :lookup_unsupported}`:
   the statement's `undefined_column` error (SQLSTATE 42703) rolls back the
   transaction before any write, and the provider maps it to that reason.
3. **Tests.** The lookup conformance cases run on PostgreSQL 19; a database
   migrated with `Migration` only keeps append, read, read_at and head
   working; the `durable_log_postgres_test.exs` scenario that compares
   `Writer.snapshot(writer) == before` asserts
   `:sys.get_state(writer).replay == before` instead (test-only access), so
   nothing in this Piece calls `Writer.snapshot/1`.
4. **Documents.** `README.md` and `piece.json`; a `## Changes` entry with the
   migration step: add a consumer Ecto migration that calls
   `Elzoo.DurableLog.Postgres.LookupMigration.up/0` (and `down/0`); nothing
   else moves for a consumer that uses no lookup keys.

Files changed in `integration/sql`: `lib/elzoo/durable_log/postgres.ex`, new
`lib/elzoo/durable_log/postgres/lookup_migration.ex`,
`test/elzoo/durable_log_postgres_test.exs`,
`test/support/durable_log_postgres_test_helper.exs`, `README.md`,
`piece.json`.

Paths: `pieces/integration/sql/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- `Conformance.lookup_checks/0` passes on disposable PostgreSQL 19,
  including concurrent keyed appends of the same key on one stream from
  separate connections (one commits, the others are conflicts decided by the
  head CAS, never two rows with that key).
- `EXPLAIN` of the lookup statement uses the unique index (asserted in a
  test), so the cost does not grow with the number of keyed rows.
- On a schema with only `Migration`, unkeyed `append`, `read`, `read_at` and
  `head` work as before, `lookup/3` returns `{:error, :lookup_unsupported}`
  and a keyed append `{:rejected, :lookup_unsupported}` with nothing written
  (the head revision is unchanged).
- `LookupMigration.down/0` then `up/0` round-trips.
- `rg 'Writer\.snapshot' pieces/integration/sql` finds nothing.
- Negative control, recorded and reverted: drop the duplicate check in the
  append transaction; the sequential duplicate case fails (the unique index
  turns the append into `{:conflict, %{observed: :unknown}}` instead of
  `{:rejected, :duplicate_lookup_key}`). The concurrent case is decided by
  the head CAS and is not part of this control.
- Run `mix test pieces/integration/sql/test` against PostgreSQL 19, `mix check
  --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`; report
  the commands and exit codes (or the exact local-service limitation per
  `AGENTS.md`). Durable-state Piece with untrusted SQL input: local small gate,
  full independent review, green exact-head hosted `check-piece` and the
  automated review pass (or its authorized replacement) before the merge
  queue.
