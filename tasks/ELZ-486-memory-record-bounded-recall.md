# ELZ-486 — state/memory-record: recall bounded by max_records, a current-record table and purge_expired/3

- Dependencies: none

Closes #1119.

## Outcome and scope

Change `pieces/state/memory-record/**` under the existing Piece ID
`state/memory-record`. Today `recall/3` (`lib/elzoo/memory_record.ex`
`recall_rows/4`) runs one statement that reads every row of each named scope,
filters expiry and the two supersession anti-joins (`NOT EXISTS` over
`elzoo_memory_records` and `elzoo_memory_tombstones` on `supersedes`) and
sorts before `LIMIT`, so its cost grows with the history of the scope, not
with `max_records`. Nothing removes an expired row, and a superseded row is
kept until forgotten.

A `superseded` flag on the record row is not used: it needs an `UPDATE`
grant, and the Contract keeps records immutable with no `UPDATE` grant (the
README "Grants" and "The per-ID lock" rely on that). Instead a third,
insert/delete-only table holds exactly the current records, and the database
keeps it in step.

1. **Current-record table.** `Migration.install/1` also creates
   `elzoo_memory_current` (`tenant`, `memory_id`, `scope_kind`, `scope_id`,
   `kind`, `written_at_ms`, `expires_at_ms`; texts `COLLATE "C"`;
   `PRIMARY KEY (tenant, memory_id)`), the index
   `(tenant, scope_kind, scope_id, kind, written_at_ms DESC, memory_id)` on it,
   and protects it with the tenant floor like the other two tables. A row
   trigger `AFTER INSERT OR DELETE` on `elzoo_memory_records` (a
   `SECURITY INVOKER` plpgsql function in `prefix` with a fixed
   `search_path = pg_catalog, pg_temp`) inserts the new record's row into
   `elzoo_memory_current` and, when `supersedes` is set, deletes the
   predecessor's row; on a delete it deletes the record's own row. So the
   table holds exactly the records with no successor among records and
   tombstones (forgetting a successor does not bring its predecessor back,
   as today). `install/1` no longer creates the index
   `elzoo_memory_records_recall`; it adds
   `elzoo_memory_records_expiry (tenant, expires_at_ms, memory_id) WHERE
   expires_at_ms IS NOT NULL`.
2. **Recall rewrite.** One statement, still one snapshot: for each named
   scope and each wanted kind, a `LATERAL` subquery over
   `elzoo_memory_current` with the expiry test inside it, `ORDER BY
   written_at_ms DESC, memory_id COLLATE "C" LIMIT max_records + 1`; then
   merge, order and limit to `max_records + 1`, and only then join
   `elzoo_memory_records` by primary key for the returned columns. No
   supersession anti-join remains. Output, order, `more` and the byte
   bound are unchanged. In the same transaction, before that statement,
   `recall/3` checks that the trigger of item 1 exists on
   `elzoo_memory_records` and is enabled for ordinary writes (`tgenabled`
   `O` or `A`), and answers `{:error, :unavailable}` otherwise, so recall
   does not answer while the trigger is missing or disabled; writes made
   while it did not fire are the host Need of item 5.
3. **`purge_expired(memory, tenant, %{now_ms, actor_ref, max_batch})`.**
   Forgets one bounded batch of the tenant's records with
   `expires_at_ms <= now_ms` (exactly those that `recall/3` at `now_ms` leaves
   out as expired), superseded ones included, in `(expires_at_ms, memory_id
   bytes)` order through the expiry index: it reads at most `max_batch + 1`
   IDs, takes their per-ID locks in the lock order and buries the first
   `max_batch` the same way `forget/3` does, with `forgotten_at_ms: now_ms`
   and `reason: "expired"`. Returns `{:ok, %{forgotten: ids, more: boolean}}`
   (`ids` are the IDs it buried; `more` is whether a further expired record
   existed when it read). Checks as `forget/3`: shape (`now_ms` a time,
   `actor_ref` 1..128 bytes, `max_batch` 1..256, exactly these keys) as
   `:invalid`, then `:in_transaction`, then `:isolation`. A purged ID is
   forgotten: a later write of it is `{:error, :forgotten}`.
4. **Upgrade of an existing install.**
   `Migration.upgrade_current(prefix)`, called from the `up/0` of a consumer
   migration run by the table owner: in that one transaction it sets
   `NO FORCE ROW LEVEL SECURITY` on records and tombstones (that lock blocks
   every write until commit and lets the owner read all tenants), creates the
   current table, fills it with the records that no record and no tombstone
   supersedes, restores `FORCE ROW LEVEL SECURITY`, protects the new table,
   creates its index, the trigger and the expiry index, and drops
   `elzoo_memory_records_recall`. Same prefix rule and fixed message as
   `install/1`. Writers of an older copy stay correct after the upgrade,
   because the trigger maintains the table. On an install that already has
   the current table, `upgrade_current/1` is the repair: in one transaction
   (`NO FORCE` on all three tables) it re-creates the function and the
   trigger, enabled, deletes the table's rows and refills them from the
   records and tombstones, then restores `FORCE`; it reads the catalog when
   called to tell the two cases apart.
5. **Documents.** README (`## Migration` with the new table, trigger and
   indexes; `### Grants` adds `GRANT SELECT, INSERT, DELETE ON
   prefix.elzoo_memory_current`; startup `verify/3` for all three tables;
   `## Interface` and `## Rules` with `purge_expired/3`; `## Limits`: recall
   reads at most `max_records + 1` current rows per scope and kind plus the
   expired rows not yet purged that lie newer than them, so the host purges
   expired records with `purge_expired/3`; no background sweep; and a Need of
   the host: no write reaches `elzoo_memory_records` while the trigger does
   not fire for the writing session (`session_replication_role = replica`, a
   logical replication apply, a restore that skips triggers), or
   `upgrade_current/1` is run after such writes; recall refuses a missing or
   disabled trigger but cannot see those writes), `piece.json`
   (`contract`, `limits`, `grounding`), and a `## Changes` entry. It is a
   **breaking change** (a new table, trigger and grant are required): the
   entry names this task and gives the step — run
   `Migration.upgrade_current/1` once as the table owner and add the grant,
   before serving this revision; a revision taken without it gets
   `{:error, :unavailable}` from `recall/3` (`purge_expired/3` reads only
   records and tombstones and works before the step). Output of every
   existing call is unchanged.

Files changed in `state/memory-record`: `lib/elzoo/memory_record.ex`,
`lib/elzoo/memory_record/migration.ex`, `test/elzoo/memory_record_test.exs`,
`test/support/memory_record_test_helper.exs`, `README.md`, `piece.json`.

Shared paths (root test of the composed memory path, which installs this
Piece's migration and writes through it as the application role with
exactly the README grants; it is not in `@piece_root_tests`, so only the full
check runs it):

- `test/support/wave7_remember_and_know_helper.exs`: grant
  `SELECT, INSERT, DELETE ON <p>.elzoo_memory_current` next to the two
  memory-record grants (lines 572-573 on main) and add
  `elzoo_memory_current` to the tables that `TenantIsolation.verify/3`
  checks as `elzoo_app` (line 541).
- `test/wave7_remember_and_know_test.exs`: add
  `"#{p}.elzoo_memory_current" => "DELETE,INSERT,SELECT"` to the expected
  grants of the setup test (lines 177-178). Nothing else in the root test
  changes.

Paths: `pieces/state/memory-record/**`, the two shared test files above, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- Invariant, checked after every case next to the existing
  record-and-tombstone check: `elzoo_memory_current` holds exactly the records
  that no record and no tombstone supersedes (computed with the old
  anti-join query as the oracle), with equal scope, kind and times.
- The existing recall cases 3, 4, 5 and 10 pass unchanged (supersession,
  expiry at `now_ms`, order and tie by `memory_id` bytes, `max_records` and
  `max_bytes` edges, scope and kind selection, context-selection).
- Regression (issue #1119), on a fixture of one tenant with a scope holding a
  1,000-long supersession chain, 1,000 records of another kind, 1,000 expired
  records and 20 live ones, other scopes and another tenant: `EXPLAIN
  (ANALYZE, FORMAT JSON)` of the recall statement that `recall/3` sent
  (captured from the Repo's query telemetry), run as the application role
  under the tenant scope, shows each scan of `elzoo_memory_current` as an
  index scan reading at most `max_records + 1` rows plus the expired rows
  above the live ones, and `elzoo_memory_records` read only by primary key;
  after `purge_expired/3` has drained the expired records, each branch reads
  at most `max_records + 1` rows. The same statement on the base commit's
  plan reads every row of the scope (record the numbers in the PR).
- `purge_expired/3`: `max_batch` 2 over five expired records walks three
  calls (`more` true, true, false); a record with `expires_at_ms` equal to
  `now_ms` is purged and one at `now_ms + 1` is not; superseded expired
  records are purged and their live successor stays recalled; an expired
  successor is purged and its predecessor stays left out; each purged ID has
  a tombstone with reason `"expired"` and a later write of it is
  `:forgotten`; another tenant's expired records stay; a purge queued behind
  another connection's per-ID lock (seen waiting in `pg_locks`) and a
  concurrent `forget/3` of the same ID leave one tombstone; shape, caller
  transaction and isolation refusals as for `forget/3`.
- Upgrade: a schema built with the base revision's DDL (kept as a test
  fixture) holding current, superseded (by a record and by a tombstone),
  expired and forgotten records of two tenants: after
  `upgrade_current/1` the invariant holds, recall returns the entries that
  the base revision's statement returns on the same data, and later writes,
  supersessions, forgets and erasures keep the invariant; an insert through
  the base revision's write path (a superseding record) after the upgrade
  keeps it too.
- Grants and row security (case 11 extended): as the application role,
  `verify/3` passes for all three tables; no T2 current row is visible under
  T1; a direct insert of a T2 row into `elzoo_memory_current` fails 42501;
  writes, forgets, erasures and purges succeed with only the README grants;
  an `UPDATE` of a record still fails 42501.
- Trigger check and repair: with the trigger disabled, and with it enabled
  only for replica sessions, `recall/3` gives `{:error, :unavailable}`; a
  successor written while the trigger is disabled leaves the table stale
  (re-enabling alone answers the superseded record, as the Need says), and
  `upgrade_current/1` run again makes the invariant hold and recall return
  the successor; with the trigger dropped, recall refuses and the repair
  re-creates it enabled and later writes keep the table; the application
  role's `SET session_replication_role = replica` fails 42501. On the base
  revision's schema, before the step, `recall/3` gives
  `{:error, :unavailable}` and `purge_expired/3` purges. Negative control,
  recorded and reverted: recall without the trigger check answers in the
  disabled case.
- Negative controls, recorded and reverted: the trigger not deleting the
  predecessor's row (case 3 and the invariant fail); the trigger not deleting
  on a record delete (the invariant fails after a forget); recall without the
  per-branch `LIMIT` (the plan bound fails); `purge_expired/3` deleting
  without a tombstone (the `:forgotten` case fails); `upgrade_current/1`
  without `NO FORCE` (the backfill finds no rows; the upgrade case fails).
- Concurrency cases pass one `mix test <file> --repeat-until-failure 100`
  launch.
- `test/wave7_remember_and_know_test.exs` passes with the two shared-path
  changes: the setup test's grant map holds the new table, and every write,
  recall, forget and erasure in it runs as `elzoo_app`.
- Run `mix test pieces/state/memory-record/test` and `mix test
  test/wave7_remember_and_know_test.exs` against PostgreSQL 19, then the
  shared-path gate `mix check --affected origin/main` (it selects the full
  check; take the one database-server slot) and `git diff --check`; report
  the commands and exit codes (or the exact local-service limitation per
  `AGENTS.md`). The change touches a root test path, so the hosted check is
  the full check, not `check-piece`. Durable-state, row-security and
  concurrency Piece: full independent review, green exact-head hosted full
  check and the automated review pass (or its authorized replacement) before
  the merge queue.
