# ELZ-489 — state/audit-log: an indexed stream read and its migration step

- Dependencies: none

Closes #1129.

## Outcome and scope

Change `pieces/state/audit-log/**` under the existing Piece ID
`state/audit-log`. `read/3` with `stream:` (`lib/elzoo/audit_log.ex`) selects
the page's transactions with `EXISTS (SELECT 1 FROM <carbonite>.changes c2
WHERE c2.transaction_id = t2.id AND c2.table_pk[2] = $2)`. No index covers
`table_pk[2]` (Carbonite's are `id`, `transaction_id`, `transaction_xact_id`
and `(table_prefix, table_name, table_pk)`), so each page scans all of
`changes` and walks every transaction after the cursor.

1. **Index.** `Migration.up/1` also creates
   `elzoo_audit_changes_stream ON <carbonite>.changes ((table_pk[2]),
   transaction_id)` after Carbonite's migrations. `down/1` keeps working (the
   index goes with Carbonite's tables).
2. **Read rewrite.** Two statements instead of one with `$2 IS NULL OR`:
   without `stream`, the page is `transactions.id > after ORDER BY id LIMIT
   limit` as today. With `stream`, the page's transaction IDs come from
   `changes` filtered by the stream and `transaction_id > after`, in
   `transaction_id` order, distinct, `LIMIT limit`, through the new index;
   the outer join also keeps only changes whose `table_pk[2]` equals the
   stream, so the docstring's "only changes of that stream" holds by the
   query and not only by the trigger. The index expression and the query
   expression must be the same, so that the planner can use the index
   (asserted below). Results for every reachable data set are unchanged.
3. **Existing installs.** New `Migration.add_stream_index(carbonite_prefix:
   ...)`: `CREATE INDEX CONCURRENTLY` of the same index; from a consumer
   migration with `@disable_ddl_transaction true` and
   `@disable_migration_lock true`, as the audit owner. Store appends keep
   working during the build. It reads the catalog first: when a valid index
   of that name with `up/1`'s definition (non-unique, on
   `<carbonite>.changes`, key `((table_pk[2])::text), transaction_id`, no
   predicate) exists it does nothing and returns `:ok`; a same-named index
   with another definition makes it raise, and `verify/3` reports it as
   `:stream_index_missing`; when an invalid one exists (a failed
   concurrent build) it raises instead of skipping it; only when none exists
   does it build. So both migration histories succeed: an upgrade (the
   earlier `up/1` migration, already run, then this step, which builds the
   index) and a fresh database that replays the same history (this
   revision's `up/1` already creates the index, and the step then does
   nothing). The identity check gives the same result whatever the
   caller's `quote_all_identifiers` setting, and leaves that setting as it
   found it, inside an explicit transaction too.
4. **verify/3.** Also checks that the index exists on
   `<carbonite>.changes`, is valid (`pg_index.indisvalid`) and has `up/1`'s
   definition (the same identity check as the step of item 3); otherwise
   `{:error, :stream_index_missing}`, given after the existing checks
   (`:not_installed`, `:trigger_disabled`, `:not_secured` keep their order
   and precedence).
5. **Documents.** README `## Interface` (the step, the new `verify/3`
   result, the read cost: a page reads the changes of the stream in the
   page's transactions through the index, not the whole table), `## Evidence
   and operations`, `piece.json` (`contract`, `grounding`), and a
   `## Changes` entry. It is a **breaking change** for an install without
   the index: `verify/3` returns `{:error, :stream_index_missing}` until the
   step has run. The entry gives the step: run `add_stream_index/1` once as
   the audit owner in a migration with both flags; after a failed concurrent
   build, `DROP INDEX CONCURRENTLY <carbonite>.elzoo_audit_changes_stream`
   and run it again.

Files changed in `state/audit-log`: `lib/elzoo/audit_log.ex`,
`lib/elzoo/audit_log/migration.ex`, `test/elzoo/audit_log_postgres_test.exs`,
`test/elzoo/audit_log_test.exs` (if option validation of the new function
is unit-tested there), `test/support/audit_log_test_helper.exs`,
`README.md`, `piece.json`.

Paths: `pieces/state/audit-log/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- Existing read, retention, verify and effect-intent cases pass unchanged.
- Read results: with real bound appends to streams `quiet` and `busy` and a
  retention of `busy`, `read/3` with and without `stream:` returns the same
  transactions, changes and order as the base commit's statement on the
  same data, for `limit` 1, a full page and an `after` in the middle; a
  page boundary that falls inside a stream's transactions loses and repeats
  none.
- Outer filter: an audit transaction holding changes of two streams, made
  directly as the audit owner (the Store path cannot produce one), read with
  `stream: "quiet"` returns only the `quiet` change.
- Regression (issue #1129): after growing `changes` to at least 20,000
  `busy` transactions (copied as the audit owner, as in the issue) and
  `ANALYZE`, `EXPLAIN (ANALYZE, FORMAT JSON)` of the stream statement that
  `read/3` sends for `stream: "quiet"` and an `after` past quiet's last
  transaction shows `changes` read by an index scan of
  `elzoo_audit_changes_stream` with the stream and `transaction_id` in its
  Index Cond, reading at most the `quiet` changes after the cursor, and no
  sequential scan of `changes`; the base commit's statement shows the full
  scan (record both numbers in the PR).
- Upgrade: an install where the index was dropped after `up/1`;
  `verify/3` gives `{:error, :stream_index_missing}`;
  `add_stream_index/1` through `Ecto.Migrator` with both flags gives a valid
  index whose `pg_get_indexdef` equals the one `up/1` makes, and `verify/3`
  gives `:ok`; a repeat call on the valid index is a no-op and leaves the
  same valid index; a valid index of that name with another definition (for
  example on `transaction_id` alone) makes it raise, and `verify/3` gives
  `{:error, :stream_index_missing}` for it. Fresh database: `up/1` and then
  `add_stream_index/1`
  through `Ecto.Migrator` succeeds, leaves the one valid index of `up/1`,
  and `verify/3` gives `:ok`. An index left invalid by a cancelled
  concurrent build (for example `add_stream_index/1` under a
  `statement_timeout` too short for the grown table) gives
  `{:error, :stream_index_missing}` from `verify/3`, and a further
  `add_stream_index/1` raises instead of skipping it; the README recovery
  (drop, then run again) makes `verify/3` give `:ok`.
- Setting: the identity check accepts the valid index with
  `quote_all_identifiers` on, set at session level and by `SET LOCAL`;
  after `verify/3` (index present and absent) and after
  `add_stream_index/1` the setting reads what it read before, inside an explicit transaction too (the add-index step's no-op on a present index, run inside a migration's transaction), and `off` stays `off`. Negative controls, recorded and
  reverted: without the off step the check refuses the valid index
  (`verify/3` gives `{:error, :stream_index_missing}`); without the restore
  the setting reads `off` after the check.
- `down/1` then `up/1` round-trips with the index present.
- Negative controls, recorded and reverted: `up/1` without the index (the
  plan case and `verify/3` fail); the outer stream filter removed (the
  two-stream case fails).
- Run `mix test pieces/state/audit-log/test` against PostgreSQL 19, `mix
  check --piece "$(git merge-base origin/main HEAD)"` and `git diff
  --check`; report the commands and exit codes (or the exact local-service
  limitation per `AGENTS.md`). Durable-state and privilege Piece: local small
  gate, full independent review, green exact-head hosted `check-piece` and
  the automated review pass (or its authorized replacement) before the merge
  queue.
