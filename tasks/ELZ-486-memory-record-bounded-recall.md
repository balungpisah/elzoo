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
   `elzoo_memory_current` unless a record or a tombstone already supersedes
   it (a multi-row `INSERT` or a `COPY` may hold a successor before its
   predecessor, and a loaded tombstone may name a record that arrives
   later) and, when `supersedes` is set, deletes the predecessor's row; on
   a delete it deletes the record's own row. So the table holds exactly the
   records with no successor among records and tombstones, in any row order
   within one statement (the row trigger fires after the statement's rows
   are in), for serialized record writes under the Piece's protocol and for
   tombstones loaded before the records they name; the tombstone table has
   no trigger, so a tombstone inserted directly after its predecessor is
   current needs `upgrade_current/1` run again (forgetting a
   successor does not bring its predecessor back,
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
   bound are unchanged. The same statement, and so the same snapshot, reads
   whether the trigger of item 1 exists on `elzoo_memory_records` and fires
   for ordinary writes (`pg_catalog.pg_trigger`, `tgenabled` `O` or `A`),
   and `recall/3` answers `{:error, :unavailable}` otherwise. A trigger
   disabled or dropped after that snapshot waits for every write in flight,
   so no write that skipped it is in the snapshot; writes that the snapshot
   holds and the trigger did not see (made while it was disabled and since
   enabled again, or by a session for which it does not fire) are the host
   Need of item 5. The statement names `elzoo_memory_records` before
   `elzoo_memory_current` (the table lock order of item 4).
3. **`purge_expired(memory, tenant, %{now_ms, actor_ref, max_batch})`.**
   Forgets one bounded batch of the tenant's records with
   `expires_at_ms <= now_ms` (exactly those that `recall/3` at `now_ms` leaves
   out as expired), superseded ones included, in `(expires_at_ms, memory_id
   bytes)` order: it reads at most `max_batch + 1` IDs (through the expiry
   index where the planner finds it cheaper: `install/1` creates it in
   exactly that definition on a fresh schema, and `upgrade_current/1`
   creates it so when no index of that name exists and keeps an existing
   same-named index of another definition rather than repair it; the rows
   read are an observed plan, not a guarantee), takes the
   per-ID locks of all of them, the lookahead too, in the lock order and
   buries the first
   `max_batch` the same way `forget/3` does, with `forgotten_at_ms: now_ms`
   and `reason: "expired"`. Returns `{:ok, %{forgotten: ids, more: boolean}}`
   (`ids` are the IDs it buried; `more` is whether a further expired record
   existed when it read). Checks as `forget/3`: shape (`now_ms` a time,
   `actor_ref` 1..128 bytes, `max_batch` 1..256, exactly these keys) as
   `:invalid`, then `:in_transaction`, then `:isolation`. A purged ID is
   forgotten: a later write of it is `{:error, :forgotten}`.
4. **Upgrade of an existing install.**
   `Migration.upgrade_current(prefix)`, called from the `up/0` of a consumer
   migration run by the table owner and followed in that `up/0` by the grant
   of item 5. It checks the prefix (same rule and fixed message as
   `install/1`), then refuses a migration that runs outside a transaction
   (`@disable_ddl_transaction`) with `ArgumentError` and the fixed message
   `"memory record upgrade must run in one READ COMMITTED migration
   transaction"`, both before any DDL is queued. Ecto runs a migration's
   commands when it flushes its queue (after `up/0` returns, or earlier at
   `flush/0`), so the step also queues the check as its first command, a
   callback on the migration's connection right before the locks: it
   raises the same `ArgumentError`, before any effect, unless that moment
   is inside a transaction at READ COMMITTED. Anything that is not READ
   COMMITTED when the queue runs is refused (REPEATABLE READ or
   SERIALIZABLE however set, a `SET TRANSACTION` queued before the step
   included), and so is a transaction opened around the call alone that
   closed before the queue runs; a queued read, or `SET TRANSACTION
   ISOLATION LEVEL READ COMMITTED`, passes. A raw `COMMIT` queued by the
   caller before the step ends the transaction without Ecto knowing: the
   check runs in a new implicit transaction at the session's default
   isolation; at a REPEATABLE READ default it refuses with the fixed
   `ArgumentError`, and at a READ COMMITTED default it passes and
   `LOCK TABLE` then fails
   with an untyped Postgrex error (SQLSTATE 25P01) before any other
   effect of the step, so none of the upgrade is done (this holds for
   Postgrex's default transaction handling; SQL that the caller queued
   before that `COMMIT` is committed by it). The check reads the isolation
   with a snapshot-taking `SELECT`, which fixes the isolation for the rest
   of the transaction in the same statement, so nothing that runs after it
   (a telemetry handler of the Repo's query event included) can change it
   (at the refused levels a snapshot fixed by an earlier statement would
   make the fill miss writes committed before the step's locks). In that
   one transaction it locks
   records and tombstones `IN ACCESS EXCLUSIVE MODE`, creates the current
   table where it is missing and locks it the same way (a table must exist
   to be locked; no call reaches it without the records, which are held),
   creates its index, the trigger function and the trigger where they are
   missing (the function and the trigger are always re-created, the trigger
   enabled), sets `NO FORCE ROW LEVEL SECURITY` on the three tables so that
   the owner reads all tenants, deletes the current table's rows and fills
   it with the records that no record and no tombstone supersedes, restores
   `FORCE ROW LEVEL SECURITY`, re-creates the current table's floor (its
   policies dropped if present and protected again), creates the expiry
   index where it is missing, and drops `elzoo_memory_records_recall` if
   present. Run again on an install that has the table, it is the repair of
   item 5's Need. Table lock order: every call of this revision takes the
   tables in the order records, tombstones, current (`write/4` reads its
   record before its tombstone; the recall statement names the records
   first; a forget, an erasure and a purge delete records and insert
   tombstones, and the trigger writes the current table), so the upgrade
   waits for the calls in flight, holds later ones until its commit, and
   deadlocks with none of them (a purge waiting on a writer's per-ID lock
   behind a queued upgrade is resolved by PostgreSQL reordering the soft
   wait). A write of an earlier copy still running
   reads its tombstone first and can meet the upgrade in a deadlock
   (SQLSTATE 40P01): one side rolls back, nothing is corrupted and a retry
   is safe; the README tells the consumer to stop earlier copies' writers
   before the step or retry what fails. Writers of an older copy that write
   after the upgrade stay correct, because the trigger maintains the table.
5. **Documents.** README (`## Migration` with the new table, trigger and
   indexes; `### Grants` adds `GRANT SELECT, INSERT, DELETE ON
   prefix.elzoo_memory_current`; startup `verify/3` for all three tables;
   `## Interface` and `## Rules` with `purge_expired/3` and the table lock
   order; `## Limits`: in the tested plan each scope and kind reads its
   current rows newest first until its own `(max_records + 1)`-th unexpired
   one or the end of the scope and kind, and the records by primary key,
   so each branch also reads every unpurged expired row it passes (those
   before its own `(max_records + 1)`-th unexpired row, even when the
   merged result takes fewer rows from it, and all of them when fewer than
   `max_records + 1` are unexpired); this is an observed bound, not a guarantee (a planner may
   choose another plan, for example on small tables); recall's cost
   includes those expired rows and `purge_expired/3` is what bounds them, so
   a Need of the host: call `purge_expired/3` for each tenant whose records
   expire, repeating while `more` is `true`, often enough that the records
   of one scope and kind that expire between two runs stay within what the
   host accepts one recall to read (the interval follows the volume of
   expiring writes, not the length of their expiry); no background sweep; and a Need of the
   host: no write reaches `elzoo_memory_records` while the trigger does not
   fire for it (disabled, or a session for which it does not fire:
   `session_replication_role = replica`, a logical replication apply, a
   restore that skips triggers), or `upgrade_current/1` is run after such
   writes, and after a tombstone inserted directly whose `supersedes`
   names a record that is still current (item 1); recall refuses while the
   trigger is missing or disabled but cannot see such writes once it fires
   again), `piece.json`
   (`contract`, `limits`, `grounding`), and a `## Changes` entry. It is a
   **breaking change** (a new table, trigger and grant are required): the
   entry names this task and gives the step — run
   `Migration.upgrade_current/1` once as the table owner in a READ COMMITTED
   migration and add the grant in the same migration, after it, before
   serving this revision (after the step every write, forget, erasure and
   purge needs that grant, because the trigger runs as the writing role);
   stop the writers of earlier copies first or retry what fails; a revision
   taken without it gets `{:error, :unavailable}` from `recall/3`
   (`purge_expired/3` reads only records and tombstones and works before the
   step). The entry also names the observed-plan qualifier, the expired
   rows recall reads until they are purged, and both host Needs (regular
   purge; trigger coverage, or `upgrade_current/1` run again after writes it
   did not see). Output of every existing call is unchanged.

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
  only for replica sessions, `recall/3` gives `{:error, :unavailable}`;
  enabled always, it answers. One recall statement reads
  `pg_catalog.pg_trigger` and the current records, and names the records
  first. A successor written while the trigger is disabled leaves the table
  stale (enabling it again alone answers the superseded record, as the Need
  says), and `upgrade_current/1` run again makes the invariant hold and
  recall return the successor; with the trigger dropped, recall refuses and
  the repair re-creates it enabled and later writes keep the table; the
  application role's `SET session_replication_role = replica` fails 42501.
  On the base revision's schema, before the step, `recall/3` gives
  `{:error, :unavailable}` and `purge_expired/3` purges.
- Lock order and the upgrade: `write/4`, `recall/3` and `forget/3`, each
  started while `upgrade_current/1` waits behind another connection's read
  of the records and seen waiting on the records, finish without a deadlock
  after the upgrade. In a migration with `@disable_ddl_transaction`,
  `upgrade_current/1` raises its fixed `ArgumentError` and all three tables
  stay forced. Run again after its trigger, function, recall index, expiry
  index and the current table's policies were dropped and forcing turned
  off, it re-creates each. Bad prefixes raise the fixed message before the
  Repo is asked.
- Row order: one multi-row `INSERT` as the application role with a
  successor before its predecessor (and a three-record chain in reverse),
  and a `COPY` by the owner with the successor first, keep the invariant,
  and recall returns the successor only.
- Coverage: the trigger function is `SECURITY INVOKER` (`prosecdef` false)
  with `search_path` pinned, and without the current-table grant `write/4`
  and `forget/3` are `:unavailable` with nothing written; `install/1`
  creates `elzoo_memory_records_expiry` and not
  `elzoo_memory_records_recall`, and `EXPLAIN (ANALYZE)` of the purge
  statement reads the expiry index for at most `max_batch + 1` rows; a
  purge queued behind a `forget/3` of the same ID returns no IDs; equal
  `expires_at_ms` are purged in `memory_id` byte order; case 12 covers
  `purge_expired/3`.
- Negative controls for these, recorded and reverted: recall without the
  trigger check answers in the disabled case; `write/4` reading its
  tombstone before its record, and a recall statement that locks the
  current table first, each deadlock behind the upgrade; without the
  transaction guard, the step run outside a transaction reaches
  `LOCK TABLE` and fails with an untyped database error instead of the
  fixed `ArgumentError`; a repair without the
  recall index leaves it missing; the trigger check as a separate statement
  fails the one-statement case; the trigger inserting every new record
  leaves a superseded record current after a multi-row `INSERT`; no expiry
  index, refusing `tgenabled` `A`, `SECURITY DEFINER`, asking for the Repo
  before the prefix, returning every read ID from a purge, and a purge
  without the caller-transaction check each fail their case.
- Third review: in a consumer migration that reads at REPEATABLE READ before
  the step, with a write committed in between, `upgrade_current/1` raises
  its fixed `ArgumentError` and leaves nothing done; the step at READ
  COMMITTED then holds both records. With the lookahead ID's lock held by
  another connection, `purge_expired/3` (max_batch 1) is seen waiting on it
  in `pg_locks`, then buries the first ID only, leaves the lookahead live
  and returns `more: true`; a forget of the first ID that wins its lock
  makes the purge return `forgotten: []` with `more: true`. With 20 live and
  1,000 older expired rows in one scope and kind and `max_records` 256, the
  recall scan reads 1,020 current rows before the purge and at most 21
  after it. The catalog after `install/1`, after `upgrade_current/1` and
  after its repair (each run where the indexes were absent or of their own
  definition) holds exactly: the three tables with row security forced
  and two policies each, every index definition (the expiry and recall
  indexes included, no `elzoo_memory_records_recall`), the trigger
  definition `AFTER INSERT OR DELETE ... FOR EACH ROW` enabled, the function
  `SECURITY INVOKER` with `search_path` pinned in plpgsql, and `COLLATE "C"`
  on the current table's texts; `TenantIsolation.verify/3` passes as the
  application role for all three tables there. Upgrade parity compares the
  database projection of each entry (memory_id, scope, kind, the marked
  fields and written_at_ms) and `more` with the base statement. Before the grant that follows
  the step, the application role's write is `:unavailable`. The plan case's
  baseline is the base revision's exact statement on a schema built with the
  base DDL and the same data; each scope and kind is bounded alone and
  together, the records are read by primary key at least once and the
  tombstones not at all. Purge order crosses expiry, byte and insert order
  with a multibyte tie; each purged ID has its tombstone and refuses a later
  write; shape is refused inside a caller's transaction.
- Codex Sol review of cd5e270a: a migration that queues `SET TRANSACTION
  ISOLATION LEVEL REPEATABLE READ` and a read before the step, with a write
  committed in between, gets the fixed `ArgumentError` and nothing done,
  and the step at READ COMMITTED then holds both records; a migration
  without a transaction that wraps only the call in one gets the same
  refusal and the catalog unchanged; a plain REPEATABLE READ caller gets
  it too; READ COMMITTED passes. A telemetry handler of the Repo's query
  event that tries `SET TRANSACTION ISOLATION LEVEL REPEATABLE READ` right
  after the check is refused by PostgreSQL (SQLSTATE 25001) and the step
  fails with nothing done. A purge whose result is lost is safe to retry
  but returns a later batch, not the IDs the lost call buried (stated in
  the README and `piece.json`). A record whose successor is already a
  tombstone never becomes current. The plan case also measures two kinds,
  for one scope and for both, each branch bounded the same way. A purge
  waiting on a writer's per-ID lock behind a queued upgrade does not
  deadlock. Writes of a superuser session with `session_replication_role =
  replica` are not exercised (the test role is not a superuser); disabled
  and replica-only triggers stand in for them.
- Negative controls for these, recorded and reverted: no isolation guard
  commits an upgrade whose fill misses the write; the check judged at the
  call instead of in the queue lets the queued case commit a fill that
  misses the write, and the wrapped-transaction case then meets the untyped
  `LOCK TABLE` failure of a connection with no transaction; reading the
  isolation with `SHOW`, which takes no snapshot, lets the handler's
  `SET TRANSACTION` through; the trigger without its tombstone check makes the tombstoned
  record current; a per-branch limit dropped for more than one kind fails
  the two-kind plan case; locking only the IDs it
  buries lets the purge finish while the lookahead's lock is held; no expiry
  index fails the catalog check on both paths.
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
