# integration/sql

Store-only PostgreSQL translation using a consumer-owned Ecto Repo and optional prefix: atomic append CAS, immutable records/checkpoints, record lookup keys with a unique per-stream index, outbox ack and bounded retention, which also removes the stream's checkpoints below its new low-water. Migration helpers only; no shipped Repo/config/Application.

## Copy and providers

Select `integration/sql` with `mix elzoo.take`; the dependency-closed copy is
owned by the consuming application, without Elzoo.Application. See
[consuming](../../../docs/consuming.md). Piece dependencies: `state/event-log`, `state/checkpoint`, `state/outbox`.
Providers: `ecto_sql`, `postgrex`, `elixir`, `otp`; exact versions,
source lists and claim-level grounding are in [piece.json](piece.json).
Cure is a build-time compiler; the compiled replay runs without Cure.Compiler.

## Boundary and limits

The Store passes `timeout` to write transactions (including batch acknowledgements),
defaulting to 30 seconds. An explicit value overrides both read and write defaults.
Use an integer from 0 to 4,294,967,295 milliseconds. A value of `0` is an
immediate deadline. Use `:infinity` for no Store timeout. Statements inside
transactions retain the Repo timeout.

Read path: `head`, `latest_checkpoint`, `read_checkpoint`, `pending`, `read_ack`, `read_maintenance` (`:retain`) and `lookup` send one statement, with no transaction, when the calling process holds no connection of the Repo; the store `timeout` (default 5 s) bounds that statement. `read`, `read_at` and every read on a held connection run in one repeatable-read, read-only Store transaction. The Store `timeout` (default 5 s) is passed to `Repo.transaction/2`; its SQL statements use the Repo timeout. For `read` and `read_at`, that transaction captures the head and raw rows; row mapping and digest validation happen after it returns, without another query. The Store transaction timeout does not bound later validation or the end-to-end read.

- Subset only: no general SQL API, CDC, SQLite, migration framework, database-per-service, replication or disk/fsync guarantee.
- Atomic append capability; torn-tail repair always rejected: torn_repair_unsupported, or caller_transaction inside the caller's open Ecto transaction.
- Calls inside the caller's open Ecto transaction on the same Repo are refused before any statement: writes return {:rejected, :caller_transaction}, reads {:error, :caller_transaction} (ELZ-032 bug fix, same ID). Transactions opened outside Ecto on the same connection are not detected.
- The caller-transaction check is per process: Repo.in_transaction?/0 sees only the calling process's checked-out connection.
- A Store-owned checkout is released when the snapshot transaction returns, before `read`/`read_at` validate rows. When the caller owns a `Repo.checkout/2`, the Store transaction ends but the caller-owned checkout remains checked out until the caller returns it.
- Under Ecto.Adapters.SQL.Sandbox, outside an explicit Repo.transaction, in_transaction? is false: the Store's transaction becomes a savepoint, a write can return {:committed, n} after only RELEASE SAVEPOINT and the sandbox rollback erases it, so the refusal does not apply there (inside an explicit Repo.transaction it still refuses). Consumer test suites using the Sandbox must not treat committed as a real COMMIT.
- A raw BEGIN inside Repo.checkout/2 is not detected; writes then return indeterminate(:unavailable) and reads :unavailable, and DBConnection disconnects that connection, so the caller's raw transaction is aborted (read from the DBConnection source, not tested).
- The direct read is taken only when Repo.checked_out?/0 is false: it sees a connection held through Repo.checkout/2, Repo.transaction/2 or Repo.transact/2, not a connection owned through an ownership pool (Ecto.Adapters.SQL.Sandbox, DBConnection.Ownership); under such a pool a one-statement read can run on the caller's owned connection, also inside a raw BEGIN on it (read from the Ecto SQL source, not tested). No detection is built for it.
- Calls from another process, including every Writer call, are never refused; they commit on their own connection independently of the caller's transaction, so there is no transaction-scoped atomicity.
- Static, I/O-free validation runs before the caller-transaction check, so invalid input inside a caller transaction keeps its existing result (a write's rejection or indeterminate(:malformed_reply), {:error, :malformed} from a read with an I/O-free pre-check such as read_ack key parsing or an unknown read_maintenance operation; reads that validate input during the query, such as head/read with an invalid stream, return {:error, :caller_transaction} instead); no SQL is issued in either case.
- PostgreSQL transaction/locking/storage behavior is upstream; finite local tests do not establish universal durability or exactly-once effects.
- Consumers own the Repo, schema deployment, access control, fsync/synchronous_commit, backups and operational recovery.
- The consumer's Repo must connect with `quote_all_identifiers` off (ELZ-524). Postgrex bootstraps its type table by reading pg_type's send, receive, output and input functions as text; with `quote_all_identifiers` on they print quoted, no extension matches, and every query fails (`type int4 can not be handled by the types module ...`), so no statement of this Piece runs. A host whose role or database sets it on passes `parameters: [quote_all_identifiers: "off"]` in the Repo's configuration, on every Repo or connection of the VM to that server, because Postgrex shares one type table per server and types module in the VM: a first connection that bootstraps with the setting on breaks every later one, whatever its options. The setting must also not be turned on later in a session (for example in `after_connect`): the next type reload then fails, and Postgrex crashes that connection (`FunctionClauseError` in `Postgrex.Protocol.disconnect/3`) instead of returning an error. Check with `SHOW quote_all_identifiers` on a Repo connection. Upstream limitation; not fixed in the pinned Postgrex.
- Retention deletes the checkpoints it leaves unusable (ELZ-427, same ID): a committed retain(stream, expected, through, nonce) moves the stream's low_water to through and, in one transaction, deletes its records and acked outbox rows at or below through (through the new low_water) and its elzoo_checkpoints rows of every fold version strictly below through (strictly below the new low_water). Checkpoints at or above the new low_water and those of other streams stay, and a refused, conflicting or rolled-back retain, including an exact retry of a committed one, deletes none. put_checkpoint below the locked head's low_water returns {:rejected, :checkpoint_below_low_water} and inserts nothing. A deleted checkpoint reads {:ok, :absent} and latest_checkpoint no longer returns it; confirm_checkpoint/2 then returns {:unknown, :unfenced}, which does not prove that the put failed, so a checkpoint receipt needed for Writer reconciliation must be resolved before retaining past its anchor. Checkpoints that a retention before this change left below low_water stay until the stream's next committed retain.
- The role that calls retain needs DELETE on elzoo_checkpoints (ELZ-427); without it a retain returns indeterminate(:unavailable) and commits nothing (read from the code path, not tested).
- A put_checkpoint below through that races a retain either commits first and is then deleted by it, or waits for the head-row lock and is refused after it. This assumes the Store's own transactions run at PostgreSQL's default READ COMMITTED isolation, where each statement after the lock wait sees the other transaction's commit; a server or role default of REPEATABLE READ or SERIALIZABLE is outside this guarantee.
- Lookup keys (ELZ-454, same ID): the optional Store lookup/3 and keyed appends need Elzoo.DurableLog.Postgres.LookupMigration, run from a consumer Ecto migration after Migration: a nullable lookup_key text column on elzoo_log_records with a CHECK of 1..512 octets, and the unique index elzoo_log_records_lookup_key on (stream, lookup_key) for rows with a key. Existing rows keep NULL. lookup/3 is one statement that joins the head, so the head and the row come from one snapshot; it returns the row only above low_water and at or below the head revision, and answers an invalid stream or key with {:ok, :absent} without a statement, as Memory does. A keyed append checks, after its head CAS (the head row is locked), that no committed, unpruned record of the stream holds one of its keys (a row above low_water and at or below the revision before the CAS, as Memory's key index), and otherwise returns {:rejected, :duplicate_lookup_key} with nothing written. A row outside that window cannot come from the Store's own appends and retentions; one written past the Store with the same key is refused by the unique index as a physical collision ({:conflict, %{observed: :unknown}}, nothing written), where Memory, which has no physical constraint, could only reach that state through its test hook. While such a row, invisible to lookup/3, remains, an otherwise valid append of its key on the same stream whose compare-and-set succeeds gets {:conflict, %{expected: expected, observed: :unknown}} and rolls back (a stale or refused append exits earlier); only a write past the Store causes it, and a later retention pass deletes the row if it lies at or below its through point, or the operator removes it. Without the migration, lookup/3 returns {:error, :lookup_unsupported} and a keyed append {:rejected, :lookup_unsupported}, both from the statement's undefined_column error with nothing written; every other operation, and reads, never touch the column and work unchanged. Rows read by read/read_at carry no lookup_key; only lookup/3 returns it. LookupMigration takes an ACCESS EXCLUSIVE lock on elzoo_log_records of its prefix, which blocks reads and writes of every stream on that prefix for a time proportional to the table's rows (the CHECK validation and the unique index build each scan them); run it with writers stopped. A failed run rolls back whole and can simply be run again, provided the consumer's migration keeps Ecto's DDL transaction enabled (no @disable_ddl_transaction), which the all-or-nothing rollback needs. Until state/lease accepts the lookup columns, a prefix where LookupMigration has run cannot also hold the Lease view: Elzoo.Lease.Postgres.new/2 returns {:error, {:schema, ...}} there, so a consumer keeps lookup keys and state/lease on separate prefixes.

## Evidence and operations

- `test/elzoo/durable_log_postgres_test.exs`: K1–K11 plus D11/D15/D17/D19 on a disposable PostgreSQL database: restart, late commits, backend termination, unavailable service, corruption, FK and lock ordering; ELZ-032 caller-transaction refusal for every write callback and every read callback except the static capabilities, with outer COMMIT and ROLLBACK, the outer transaction still usable, and the shell results through Outbox/Checkpoint/confirm. Missing/unreachable URL fails closed; ELZ-524: the harness's reachable!/1 names what failed through failure_message/1 (harness_names_the_type_bootstrap_failure with quote_all_identifiers on and its own types module, harness_keeps_unreachable_for_connection_errors, need_option_works with the option off, failure_message_rules, failure_message_never_copies_a_credential: the message copies no text or data from the failure, so no URL, user or password reaches it; failure_message_never_names_or_calls_a_module: three known shapes are matched by pattern and every other failure is described by its kind, with no module name taken from the failure and no module called; the only module names written are the fixed labels Postgrex.QueryError and Postgrex.Error, and a SQLSTATE condition name is given only for a code in Postgrex's table). ELZ-193 groups: one_statement_reads_are_one_query, multi_statement_reads_keep_one_snapshot, refusals_are_unchanged, held_connection_keeps_the_wrapper. ELZ-262 tests: multi_statement_reads_keep_one_snapshot checks post-transaction mapping and checkout ownership; snapshot reads keep the captured rows across append and retention checks a single captured snapshot; snapshot reads preserve empty, absent, and pruned results; invalid read rows remain plain maps; unexpected mapping exceptions are normalized without a partial result. ELZ-427 tests: committed retention deletes the stream's checkpoints below through of every version and keeps the rest; a retention rolled back after its deletes keeps every checkpoint; an exact retry keeps its conflict, deletes nothing more and its receipt confirms; refused or conflicting retention deletes none; a put below low-water is refused through Store.write; a put racing retention commits first and is deleted, or is refused after it, with the head-lock order recorded. ELZ-454: lookup_checks/0 L1–L5 on PostgreSQL (duplicate refusal, conflict before duplicate with concurrent same-key appends decided by the head CAS and racing writers where the key check refuses seven of eight, rolled-back append invisible, key freed by retention); lookup's own statement (lookup_sql/1) uses the unique key index on 40,000 analysed rows as a custom plan and as a forced generic plan (plan_cache_mode = force_generic_plan set for one transaction, the plan of a prepared statement shows $1); lookup never returns a row at or below low_water or above the head revision (keyed rows written there directly); a key held only by rows outside the committed window (below low_water, above the head, or at the sequence the append takes, inside the new revision but above the expected one) is not a duplicate: the append ends as the head CAS or the unique index decides and another key commits; eight concurrent appends of one new key at one expected revision give one commit and seven CAS conflicts observing the winner's revision; the CHECK refuses an empty key and a 257-character two-byte key (514 octets) and admits a 256-character two-byte key (512 octets); the unique key index itself refuses a second row with one key in one stream (written past the append's own check) and lets another stream reuse it; Memory and PostgreSQL both answer an invalid stream or key (NUL, malformed UTF-8, a 514-octet key, a 201-character stream) {:ok, :absent}, and PostgreSQL sends no statement for it; lookup/3 is a one-statement read and is refused inside a caller transaction; a schema with only Migration keeps append/read and refuses lookup and keyed appends as :lookup_unsupported with nothing written, and LookupMigration up/down/up round-trips; 17 recorded mutations each fail a named test.

- telemetry: **inherited** — Consumer Ecto Repo emits upstream events; Elzoo adds no telemetry events.
- config: **supported** — Consumer Repo module, optional SQL prefix and optional timeout fixed at Store construction (0..4,294,967,295 ms or :infinity, default 5 s for reads and 30 s for writes).
- control: **not_applicable** — Consumer owns Repo lifecycle; no separate Elzoo database control process.

Proofs, finite tests, local monitored observations, upstream contracts and
consumer assumptions are distinct; no disk durability or exactly-once claim.

## Results

`Elzoo.DurableLog.Postgres` implements the Store of `state/event-log`: its
results are the tables in the `## Results` section of that Piece's README,
classified by `Store.write/4` and `Store.read/3` as described there, and in-doubt
writes are reconciled as described there. Written from
`lib/elzoo/durable_log/postgres.ex` and its tests, this table lists only where
PostgreSQL answers differently from or in addition to Memory.

| Case | Result |
| --- | --- |
| Any callback while the calling process has an open transaction on the Repo (after the static, I/O-free checks) | writes `{:rejected, :caller_transaction}`, reads `{:error, :caller_transaction}`; no statement is sent |
| `capabilities/1` | always `%{append_visibility: :atomic}`: no staged tail is ever read |
| `append/5` | as Memory, with the head CAS and the lookup-key check run inside one transaction under the head-row lock; a unique-index violation during the write (a row written past the Store) is `{:conflict, %{expected: expected, observed: :unknown}}`; without `LookupMigration` a keyed append is `{:rejected, :lookup_unsupported}` |
| `put_checkpoint/2` | an invalid checkpoint is `{:indeterminate, info}`, cause `:malformed_reply`, with no statement; `checkpoint_beyond_tail` and `checkpoint_below_low_water` are decided under the head-row lock; a checkpoint already stored for (stream, sequence, fold version) is `{:conflict, %{expected: sequence, observed: :unknown}}` from the unique index |
| `retain/5` | additionally `{:rejected, :invalid_retention_range}` for an invalid stream or `through - expected` above `max_retain_records/0` (10,000), before any statement |
| `ack/3` | locks only the outbox row; absent or not pending is `{:conflict, %{expected: sequence, observed: :unknown}}`; a stored item that fails validation rolls back and is `{:indeterminate, info}`, cause `:unavailable`; `ack_batch/2` is exported, so `Elzoo.Outbox.ack_batch/2` uses it |
| `repair_torn_tail/5` | always `{:rejected, :torn_repair_unsupported}`; `read_maintenance(store, stream, :repair_torn_tail)` is always `{:ok, :absent}` |
| A write transaction that fails otherwise, or a Postgrex or DBConnection error | `{:indeterminate, info}`, cause `:unavailable`; a timeout exit `:timeout`, another exit `:exit`, another raise `:exception` |
| A read whose statement or connection fails | `{:error, :unavailable}` |
| `lookup/3` without `LookupMigration` | `{:error, :lookup_unsupported}` |
| `read_with_prefix_identity/4` without `PrefixIdentityMigration` | `{:error, :prefix_identity_unsupported}`; a partly installed identity is `{:error, :malformed}` |

## Optional prefix identity

After the base Store migration, call
`Elzoo.DurableLog.Postgres.PrefixIdentityMigration.up(runtime_role)` from a
consumer migration's `up/0` and `PrefixIdentityMigration.down()` from `down/0`.
Use the Store's prefix and keep Ecto DDL transactions enabled. Both directions
take an ACCESS EXCLUSIVE lock on the records table through commit. Run the
migration with a trusted owner during a maintenance window. A failed install
rolls back its marker, trigger and grants together. Reinstalling creates a fresh
identity without rewriting existing records. Older schemas support ordinary
reads and return `{:error, :prefix_identity_unsupported}` for the optional read.

The runtime role gains SELECT on the marker and keeps its ordinary Store
permissions. The migration checks ownership and privileges of the role and its
memberships. Keep the runtime role unable to create objects in the schema,
write the marker, truncate records, change triggers or set
`session_replication_role`. The migration also refuses `CREATEROLE` on the
runtime role or its memberships. Earlier PostgreSQL majors allow roles with that
attribute to grant membership in other nonsuperuser roles, and the pinned major
still permits creating and administering roles.
The definer trigger updates the qualified marker using a fixed search path.
Its PUBLIC execution privilege is revoked.

To exercise the migration's inherited and assumable grant cases on a disposable
test database, set `ELZOO_TEST_ADMIN_DATABASE_URL` to an administrator connection
to the same database as `ELZOO_TEST_DATABASE_URL`. The test creates and removes
its own fixture roles.

The attested read locks the records relation in ACCESS SHARE mode before its
repeatable-read snapshot. Ordinary UPDATE can commit while it reads, and
TRUNCATE waits through capture. The marker, head and page share the snapshot.
The ordinary indexed range query can return a stray physical tail row above
the head. UPDATE, DELETE and TRUNCATE advance the marker transactionally,
including retention. A mutation of another stream on the prefix may invalidate
identity. A missing or unusable marker aborts a mutation that needs to advance
it. Ordinary fresh appends keep identity equal.

Use the same authoritative installation, stream and row visibility. Fence
readers and discard folds before a restore, rewind, visibility change or
switch to a different authoritative Store. Trigger bypass by a privileged
operator and corruption outside PostgreSQL mutation processing are outside
the capability. The read relies on PostgreSQL's snapshot and lock semantics.

## Changes

- **2026-12-24 (breaking)** `Postgres.store/2` raises `ArgumentError` on an
  invalid `timeout` before a read or write can reach the driver. Omit the
  option for the defaults, pass 0..4,294,967,295 milliseconds as an integer
  or use `:infinity` for no Store timeout.

- **2026-12-14 (breaking):** `DurableLog.Postgres.write/4` and `write_batch/3` now classify a
  stopped or unstarted `Ecto.Repo` (`Ecto.Repo.Registry` lookup failure) as
  `{:indeterminate, %{cause: :unavailable, ...}}` instead of `cause: :exception`. Unrelated
  exceptions raised inside a write continue to report `cause: :exception`. **To move:** update
  callers or tests that pattern-matched `cause: :exception` for a stopped `Ecto.Repo` to match
  `cause: :unavailable`.
- **2026-12-14 (breaking on malformed inputs):** Tightened `DurableLog.Postgres` input guards:
  - `verify_prefix_identity/2` now catches `:exit` and throws in addition to rescuing exceptions, returning `{:error, :unavailable}` instead of crashing on exit/throw faults.
  - `ack_batch/2` now rejects improper `pairs` lists with `{:error, :malformed}` before indexing/reducing.
  - `append/5` (`valid_batch?/5`) now requires `items` within one batch to have distinct `idempotency_key` values, rejecting duplicate outbox keys upfront with `{:rejected, :invalid_outbox_item}` instead of hitting a PostgreSQL unique constraint failure.
- **2026-12-14 (breaking):** Hardened `DurableLog.Postgres.verify_prefix_identity/2`, batched `UNNEST` queries, and `put_checkpoint/2`:
  - `verify_prefix_identity/2` now qualifies every catalog comparison with `OPERATOR(pg_catalog.=)` and `pg_catalog.*` casts (without `SET LOCAL`, safe inside caller transactions) and joins `pg_catalog.pg_trigger` to `pg_catalog.pg_proc` to require exact `(tgname, tgfoid, tgtype, tgoldtable, tgnewtable)` bindings, `NOT tgisinternal`, `tgqual IS NULL`, empty `tgattr` (no column-filtered update triggers), `prosecdef`, a pinned safe `search_path` in `proconfig`, and no `PUBLIC` `EXECUTE` privilege on any trigger function. Tampered or weakened installations that previously passed verification now return `{:error, :malformed}`.
  - `read_acks/2` and `ack_batch/2` now qualify `pg_catalog.unnest` via `ROWS FROM (...)` with `pg_catalog.*[]` array casts.
  - `put_checkpoint/2` now guards non-map `checkpoint` values before reading metadata fields, returning `{:indeterminate, %{cause: :malformed_reply, ...}}` instead of raising `BadMapError`.
  - **To move:** if an existing installation modified prefix-identity trigger definitions, cleared `search_path` on the trigger functions, or granted `EXECUTE` to `PUBLIC`, re-run `PrefixIdentityMigration.down/0` followed by `PrefixIdentityMigration.up/1`.
- **2026-12-10 (breaking):** Per-stream prefix identity, hot-path SQL indexes, uncontended outbox acks, and paginated retention validation:
  - `PrefixIdentityMigration` replaces the single global row lock with per-stream generations in `elzoo_log_stream_prefix_identity` plus a `TRUNCATE`-only singleton in `elzoo_log_prefix_identity`, maintained by three statement-level `SECURITY DEFINER` triggers (`AFTER TRUNCATE`, `AFTER DELETE`, `AFTER UPDATE` with transition tables ordered by `stream`). Prefix identity tokens are now 32 bytes (`<<installation::128, global::64, stream::64>>`). `read_with_prefix_identity/4` reads via one `LEFT JOIN` query without per-read `pg_trigger` catalog polling; call `verify_prefix_identity/2` at startup. **To move:** run `PrefixIdentityMigration.down/0` (which now uses `IF EXISTS` and also cleans up legacy v1 `elzoo_log_prefix_identity_bump`) then `up/1`, and update consumers to 32-byte prefix identity tokens.
  - `Migration.up/0` adds three indexes: `elzoo_outbox_pending_idx`, `elzoo_checkpoints_stream_version_seq_idx`, and `elzoo_log_records_lease_kind_idx`.
  - **To move (upgrade note added 2026-12-23):** `Migration.up/0` cannot be run again on a database that already has the Store tables: its `create table` and `CREATE INDEX` statements have no `IF NOT EXISTS`, so a second run fails on the first table and adds nothing. A database installed before this change does not have the three indexes, and no Store call checks for them: it keeps working without them, since they only change query plans (for the pending outbox rows, the checkpoints of a stream and the lease records). To add them, write a new consumer migration that runs exactly these, with `<schema>` the Store's quoted prefix (`public` when none is set):
    - `CREATE INDEX IF NOT EXISTS elzoo_outbox_pending_idx ON <schema>.elzoo_outbox (stream, sequence, position) WHERE state = 'pending'`
    - `CREATE INDEX IF NOT EXISTS elzoo_checkpoints_stream_version_seq_idx ON <schema>.elzoo_checkpoints (stream, fold_version, sequence DESC)`
    - `CREATE INDEX IF NOT EXISTS elzoo_log_records_lease_kind_idx ON <schema>.elzoo_log_records (stream, sequence DESC) WHERE kind IN ('lease_claimed', 'lease_renewed', 'lease_released', 'lease_seized')`

    Keep `IF NOT EXISTS`: a database created later from the current `Migration.up/0` already has the three indexes when this consumer migration reaches it, and a plain `CREATE INDEX` of an existing name fails there with `relation ... already exists` (checked on PostgreSQL by hand, not by a test of this Piece). `IF NOT EXISTS` compares the index name only, not its definition. `Migration.up/0` itself keeps the plain form.

    A plain `CREATE INDEX` blocks writes to its table while it builds; on a large table PostgreSQL's `CREATE INDEX CONCURRENTLY`, outside a transaction, is the consumer's choice (upstream behaviour, not tested here). Do not call `Migration.down/0` to get a clean rerun: it drops the four Store tables and their data.
  - `ack/3` locks only the target outbox row instead of taking `FOR UPDATE` on `elzoo_log_heads`; `retain/5` validates checkpoint anchors in keyset-paginated batches of 100 rows; `checkpoint_snapshot/3`, `previous_checkpoint/5`, and `pending_snapshot/3` provide single-snapshot reads; `read_acks/2` fetches batched outbox states in one `UNNEST` query.
- **2026-12-10 (breaking):** `DurableLog.Postgres.retain/5` now enforces a per-transaction cap of
  `10,000` records (`max_retain_records/0`), returning `{:rejected, :invalid_retention_range}` when
  `through - expected > 10_000` so single retention transactions stay bounded for PostgreSQL lock
  duration and `state/audit-log` change capture. Maintenance callers (`state/scheduler`,
  `state/artifact`, `assembly/checked-command`) now advance retention in bounded chunks of at most
  `10,000` records per transaction. Also adds the internal `:before_write` option invoked inside
  `write/3` transactions (used by `state/audit-log` for `SET LOCAL` attribution). **To move:**
  custom `retain/5` callers with spans over `10,000` records must loop in chunks of at most
  `Elzoo.DurableLog.Postgres.max_retain_records/0`.

- ELZ-568 (#1440) adds an optional migration for same-snapshot pages with a
  committed prefix identity. Existing consumers can keep using ordinary reads.
  To opt in, use the migration and runtime role described above.

- ELZ-454 (#1125): additive for a consumer that uses no lookup keys; nothing
  to move. New `Elzoo.DurableLog.Postgres.LookupMigration` and the Store
  operation `lookup/3`. Migration step for a consumer that uses lookup keys
  (for example `assembly/durable-job`): add a consumer Ecto migration that runs
  after the one calling `Elzoo.DurableLog.Postgres.Migration` and calls
  `Elzoo.DurableLog.Postgres.LookupMigration.up/0` (and `down/0` in its
  `down`), with the same prefix. It adds the nullable `lookup_key` column and
  its unique index; existing rows keep `NULL`. Until it runs, `lookup/3`
  returns `{:error, :lookup_unsupported}` and a keyed append
  `{:rejected, :lookup_unsupported}`. The migration takes an ACCESS EXCLUSIVE
  lock on `elzoo_log_records` of that prefix, which blocks reads and writes of
  every stream on it for a time proportional to the table's rows (the CHECK
  validation and the unique index build each scan them): run it with writers
  stopped. A failed run rolls back whole and can simply be run again, provided
  the consumer's migration keeps Ecto's DDL transaction enabled (no
  `@disable_ddl_transaction`), which the all-or-nothing rollback needs. Until
  `state/lease` accepts the lookup columns, keep lookup keys and `state/lease`
  on separate prefixes: on a prefix where `LookupMigration` has run,
  `Elzoo.Lease.Postgres.new/2` returns `{:error, {:schema, ...}}`.
- ELZ-427 (2026-11-26): a committed retain still deletes the stream's records
  and acked outbox rows at or below `through`, the new `low_water`, and now
  also deletes, in the same transaction, its rows of `elzoo_checkpoints`
  strictly below `through`, of every fold version; before, every checkpoint
  was kept.
  `put_checkpoint` below the locked head's `low_water` now returns
  `{:rejected, :checkpoint_below_low_water}` and inserts nothing; before, it
  committed, or conflicted on an existing key. `read_checkpoint` of a deleted
  checkpoint returns `{:ok, :absent}`, `latest_checkpoint` no longer returns
  it, and `confirm_checkpoint/2` returns `{:unknown, :unfenced}`, which does
  not prove that the put failed. The stored format is unchanged. How to move:
  grant DELETE on `<prefix>.elzoo_checkpoints` to the role that calls `retain`
  (without it a retain returns `indeterminate(:unavailable)` and commits
  nothing); resolve any checkpoint receipt that Writer reconciliation still
  needs before retaining past its anchor; keep the Store's transactions at
  PostgreSQL's default READ COMMITTED isolation. Checkpoints that earlier
  retentions left below `low_water` go at the stream's next committed retain;
  to remove them at once, run
  `DELETE FROM <prefix>.elzoo_checkpoints c USING <prefix>.elzoo_log_heads h WHERE c.stream = h.stream AND c.sequence < h.low_water`.
  Move every copy of the Store that writes to one database to this revision
  before relying on the rule: an older copy's `put_checkpoint` does not check
  `low_water`, so during a mixed-version rollout it can still write a
  checkpoint below `low_water`; the next committed retain of that stream
  deletes it.
