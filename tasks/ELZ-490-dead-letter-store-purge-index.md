# ELZ-490 — delivery/dead-letter-store: an index for purge/3 and its migration step

- Dependencies: none

Closes #1123.

## Outcome and scope

Change `pieces/delivery/dead-letter-store/**` under the existing Piece ID
`delivery/dead-letter-store`. `purge/3` (`lib/elzoo/dead_letter_store.ex`)
selects `WHERE tenant = $1 AND state = 'resolved' AND resolved_at_ms < $2
ORDER BY resolved_at_ms, source COLLATE "C", message_id COLLATE "C" LIMIT $3`,
but the table has only the primary key `(tenant, source, message_id)` and
`elzoo_dead_letters_open (tenant, source, state, put_at_ms, message_id
COLLATE "C")`, so PostgreSQL scans the whole table, every tenant included,
and sorts, on every call. The query shape is right; the index is missing.

1. **Index.** `Migration.install/1` also creates
   `elzoo_dead_letters_resolved ON <prefix>.elzoo_dead_letters (tenant,
   resolved_at_ms, source COLLATE "C", message_id COLLATE "C") WHERE state =
   'resolved'`. The purge statement is unchanged unless the plan test below
   needs a change of its text to use the index; its results stay the same.
2. **Existing installs.** New `Migration.add_resolved_index(prefix)`: issues
   `CREATE INDEX CONCURRENTLY` of the same index. It reads the catalog
   first: when a valid index of that name with `install/1`'s definition
   (non-unique, on `elzoo_dead_letters`, same columns, collations and
   predicate) exists it does nothing and returns `:ok`; a same-named index
   with another definition makes it raise; when an invalid one exists (a failed
   concurrent build) it raises instead of skipping it; only when none exists
   does it build. So both migration histories succeed: an upgrade (the
   earlier install migration, already run, then this step, which builds the
   index) and a fresh database that replays the same history (this
   revision's `install/1` already creates the index, and the step then does
   nothing). The identity check gives the same result whatever the
   caller's `quote_all_identifiers` setting, and leaves that setting as it
   found it, inside an explicit transaction too.
   Same prefix rule and fixed message as `install/1`. It must run from a
   consumer migration with `@disable_ddl_transaction true` and
   `@disable_migration_lock true`, as the table owner; `put/3`, `resolve/3`
   and `purge/3` keep working during the build. The Piece works without the
   index (only purge is slow), so the step is not a precondition of serving
   this revision.
3. **Documents.** README `## Migration` (the new index; the step for an
   existing install with the migration flags; recovery after a failed
   concurrent build: `DROP INDEX CONCURRENTLY "<prefix>".elzoo_dead_letters_resolved`
   and run the step again; how to check `pg_index.indisvalid`), `## Limits`
   or `## Rules` (each purge call reads the calling tenant's resolved rows
   older than the cutoff in index order, at most `limit` of them, not the
   table), `piece.json` (`contract`, `grounding`), and a `## Changes` entry:
   not breaking; the step above for an existing install.

Files changed in `delivery/dead-letter-store`:
`lib/elzoo/dead_letter_store/migration.ex`, possibly
`lib/elzoo/dead_letter_store.ex` (statement text only),
`test/elzoo/dead_letter_store_test.exs`,
`test/support/dead_letter_store_test_helper.exs`, `README.md`, `piece.json`.

Paths: `pieces/delivery/dead-letter-store/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- Existing purge cases (group 8, the guarded retry after purge, the bound
  and shape refusals) pass unchanged.
- Regression (issue #1123): on a seeded table (tenant T1 with at least 5,000
  resolved and 5,000 open rows over several sources, tenant T2 with at least
  5,000 resolved rows; then `ANALYZE`), `EXPLAIN (ANALYZE, FORMAT JSON)` of
  the purge statement that `purge/3` sends (captured from the Repo's query
  telemetry), run as the application role under the T1 tenant scope inside a
  transaction that is rolled back, shows the selection as an index scan (or
  index-only scan) of `elzoo_dead_letters_resolved` with `tenant` and
  `resolved_at_ms` in its Index Cond, reading at most `limit` rows, and no
  sequential scan of `elzoo_dead_letters`; for `limit` 1,000 and for a
  cutoff that selects fewer rows than `limit`.
- Order: with equal `resolved_at_ms` on several sources and message IDs that
  differ only in byte order against the default collation, successive
  `purge/3` calls with `limit` 1 delete in `(resolved_at_ms, source bytes,
  message_id bytes)` order (the same order as the base commit).
- Upgrade: a table installed without the index (the test drops it after
  `install/1`) holding open and resolved rows of two tenants;
  `add_resolved_index/1` through `Ecto.Migrator` in a migration module with
  both flags leaves a valid index (`indisvalid`) equal in definition to the
  one `install/1` creates (`pg_get_indexdef` compared), and the plan case
  above holds; a repeat call on the valid index is a no-op and leaves the
  same valid index; a valid index of that name with another definition
  (for example without the predicate) makes it raise. Fresh database:
  `install/1` and then
  `add_resolved_index/1` through `Ecto.Migrator` succeeds and leaves the one
  valid index of `install/1`. An index left invalid by a failed concurrent
  build makes `add_resolved_index/1` raise instead of skipping it; after
  `DROP INDEX CONCURRENTLY`, the step builds a valid index.
- Setting: the identity check accepts the valid index with
  `quote_all_identifiers` on, set at session level and by `SET LOCAL`;
  after the check (index present and absent) and after
  `add_resolved_index/1` the setting reads what it read before, inside an explicit transaction too (the add-index step's no-op on a present index, run inside a migration's transaction), and `off` stays `off`. Negative controls, recorded and
  reverted: without the off step the check refuses the valid index
  (`:mismatch`); without the restore the setting reads `off` after the
  check.
- Negative control, recorded and reverted: `install/1` without the new index
  (the plan case fails with a sequential scan reading every row).
- Run `mix test pieces/delivery/dead-letter-store/test` against PostgreSQL
  19, `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff
  --check`; report the commands and exit codes (or the exact local-service
  limitation per `AGENTS.md`). Durable-state Piece: local small gate,
  independent review, green exact-head hosted `check-piece` and the automated
  review pass (or its authorized replacement) before the merge queue.
