# state/audit-log

Attributable audit log for records appended through the ready `integration/sql` Store. Each
committed change of `elzoo_log_records` made through a binding gets one audit transaction
(actor, action, reason, transaction identity, timestamp) and one change row (operation, record
identity, non-excluded columns), written by Carbonite triggers **inside the Store's own
transaction**: the audit row and the mutation commit or roll back together. The first audited
mutation is the ELZ-023 effect-intent decision record.

This is a new wrapper Piece. It does not change `integration/sql`, `state/event-log` or
`delivery/effect-intent`: their inputs, Needs, replies and transaction contract are unchanged.
The refusal of unattributed writes is **this** Piece's Contract and holds only where its
migration is installed; a consumer that does not install it sees those Pieces behave exactly as
before (opt-in).

## Copy and providers

Select `state/audit-log` with `mix elzoo.take`; the dependency-closed copy is owned by the
consuming application, without Elzoo.Application. See
[consuming](../../../docs/consuming.md). Piece dependencies: `integration/sql` (the Store it
wraps), `delivery/effect-intent` (the first audited caller, exercised by the tests) and
`state/event-log` (the durable-log Store behaviour it implements).
Providers: `carbonite` (Apache-2.0), `ecto_sql`, `postgrex`, `jason`, `elixir`, `otp`;
exact versions, source lists and claim-level grounding are in [piece.json](piece.json).
No Cure source; nothing here needs the Cure compiler.

## Interface

- `Elzoo.AuditLog.bind(store, %{actor:, action:, reason:})` — `store` must be an
  `Elzoo.DurableLog.Postgres` Store whose Repo is running with `DBConnection.ConnectionPool`.
  Returns `{:ok, bound_store}` or a typed refusal before any database I/O:
  `{:error, {:attribution, :shape | :actor | :action | :reason}}`,
  `{:error, {:store, :unsupported}}`, `{:error, {:store, :unsupported_pool}}`. The bound
  Store is used wherever the Store was (for example an effect-intent owner's `store` and its
  `StoreHost` store) and returns exactly the inner Store's replies.
- **Session attribution.** The attribution is fixed for the binding's lifetime. `actor` is an
  opaque reference and `action` the session's initiating business action (for example
  `refund.request`), not the action of each later command: every audited change made through
  the binding, including a settlement the effect-intent owner appends after an asynchronous
  provider result, carries it. `actor` and `action`: 1..256 bytes of UTF-8 without control
  characters; `reason`: 0..1024 bytes of the same shape. Per-command attribution is not
  offered; it would be a later change of the ready Pieces it touches, under the same IDs.
- `Elzoo.AuditLog.Migration.up(store_prefix:, carbonite_prefix:, excluded_columns:)` inside a
  consumer-owned Ecto migration, run by the audit owner role, without a migrator `prefix:` or
  with `prefix:` equal to `carbonite_prefix`. `up/1`, `secure/1`, `add_stream_index/1` and
  `down/1` flush prior queued migration commands, pin `search_path` to `pg_catalog, pg_temp`
  across both direct queries (including Carbonite V4's `pg_current_xact_id()` query) and queued
  DDL/DML (transaction-locally inside a migration transaction — which `up/1` and `down/1` require
  because Carbonite V4 executes `LOCK TABLE` — or on a single checked-out connection when
  `secure/1` or `add_stream_index/1` runs under `@disable_ddl_transaction true`), and restore the
  caller's `search_path` before returning.
  `Elzoo.AuditLog.Migration.secure(carbonite_prefix)`
  must run after any later Carbonite migration (Carbonite recreates `capture_changes()` and that
  resets `SECURITY DEFINER` and the fixed `search_path`). `down/1` retains the audit schema,
  because it can contain the Ecto migrator's own `schema_migrations` table; drop it yourself if
  wanted. `up/1` also creates the stream index `elzoo_audit_changes_stream` on
  `changes (((table_pk[2])::text), transaction_id)`, which `read/3` with `stream:` uses.
- **Existing installs (before ELZ-489).** Add the stream index once, as the audit owner, with
  `Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: "<audit schema>")` from a
  consumer migration that sets `@disable_ddl_transaction true` and
  `@disable_migration_lock true`. It runs `CREATE INDEX CONCURRENTLY`, so Store appends keep
  working during the build. The step reads the catalog first. On an upgrade (the earlier
  install migration already run) it builds the index. On a fresh database that replays the
  same history, this revision's `up/1` already created the index, and the step finds it valid
  and does nothing; a new consumer needs only `up/1`. The step and `verify/3` share one
  identity check: the index of that name must be a non-unique btree on `changes` of the audit
  schema with the key `(((table_pk[2])::text), transaction_id)` and no predicate. The check
  reads the definition with `quote_all_identifiers` off and sets the caller's value back in the
  same statement, so it holds whatever that setting is and leaves it as it was. A same-named
  index with another definition makes the step raise ("exists with another definition": drop it
  and run the step again) and `verify/3` give `:stream_index_missing`. A failed concurrent build leaves an
  invalid index, which the step refuses with a `RuntimeError` instead of skipping it; then run
  `DROP INDEX CONCURRENTLY <audit schema>.elzoo_audit_changes_stream` and the step again. Keep
  `up/1` and the step in two migrations: the concurrent build cannot run inside `up/1`'s
  transaction.
- `Elzoo.AuditLog.verify(repo, store_prefix, carbonite_prefix)` — call at startup, through the
  Repo the Store writes through: `:ok`, or `{:error, :not_installed | :trigger_disabled |
  :not_secured | :stream_index_missing | :unavailable}`, the first that holds in this order.
  **Catalog only, read-only.** It reads the catalog and calls one read-only function,
  `<carbonite_prefix>.elzoo_capture_on(store_prefix)`, inside a transaction (a savepoint when the
  caller is in one) that starts with `SET LOCAL search_path = pg_catalog, pg_temp` and is always
  rolled back. It writes no row, creates no object, takes no lock stronger than `ACCESS SHARE`,
  leaves no setting changed, needs no DML privilege, and runs on a replica and inside a read-only
  transaction. It checks that:
  - `elzoo_log_records` is a plain table with no inheriting child and no rule, and has exactly
    the two non-internal, non-deferrable triggers `up/1` creates, each calling exactly the Piece's
    function (`elzoo_attribute()`, `capture_changes()`), with `tgtype` 31 and 29, no `WHEN`
    condition, no column list, and enabled (`O`);
  - the audit tables `transactions`, `changes` and `triggers` are plain tables with no rule, no
    row security and no policy, and their one non-internal trigger is Carbonite's
    `set_transaction_id_trigger` (`tgtype` 7);
  - `elzoo_attribute()`, `capture_changes()` and `elzoo_capture_on(text)` are `SECURITY DEFINER`
    with exactly one setting, `search_path` `pg_catalog, pg_temp`, accepted as stored with or
    without identifier quoting (`search_path=pg_catalog, pg_temp` or
    `search_path="pg_catalog", "pg_temp"`), so `quote_all_identifiers` in the migration session
    does not matter;
  - the stored body (`prosrc`) of those three and of `jsonb_redact_keys(jsonb, character
    varying[])` and `set_transaction_id()` equals, byte for byte, the body this version
    installs (`capture_changes()` ignores Carbonite `override_mode` and fails closed when
    `triggers.mode` is not `'capture'`);
  - one role, not a superuser, owns the audit schema and every object in it (tables,
    sequences, views, functions, types such as Carbonite's enums, domains and any other owned
    kind), and the calling role is not a member of it;
  - the calling role has, in the audit schema, only `USAGE` and `EXECUTE` on
    `elzoo_capture_on(text)`; it does not own `elzoo_log_records`, is not a member of the Store
    schema's owner, has no `CREATE` on `store_prefix`, and has no `TRIGGER` or `TRUNCATE` on
    `elzoo_log_records`;
  - the stream index (below);
  - last, `elzoo_capture_on(store_prefix)` returns true: Carbonite holds exactly one
    configuration row for `store_prefix`, in capture mode, keyed on `{sequence,stream}`, with
    nothing filtered and nothing excluded beyond `kind`, `schema_version`, `payload`, `nonce`
    and `digest`.

  A trigger, table, rule, child table or missing trigger function is `:not_installed`; a
  disabled trigger `:trigger_disabled`; every other rule `:not_secured` (run `secure/1` for
  replaced bodies or lost definer attributes; see the repairs under Changes).
  `:stream_index_missing` means the stream index is absent, invalid, or not the index of `up/1`
  (on `changes`, with the key `((table_pk[2])::text), transaction_id`): run the step above. Only
  a connection failure is `:unavailable`. `bind/2` does no I/O, so a binding over a schema
  without the migration records nothing; `verify/3` is how the consumer finds out.
- `Elzoo.AuditLog.verify(repo, store_prefix, carbonite_prefix, probe: true)` — `verify/3`, then
  the **refusal probe**: as the calling role, one transaction that is always rolled back shows
  the refusal by its effect. It starts with the pinned `search_path`, `SET CONSTRAINTS ALL
  IMMEDIATE`, `lock_timeout` 2 s and `statement_timeout` 10 s, and clears the attribution and
  Carbonite's `override_mode` for itself. With a stream `elzoo-verify-probe-` plus 12 random hex
  characters and a random nonce and digest, each step in its own savepoint: an unbound `INSERT`
  must be refused; a covered `INSERT` (the attribution `bind/2` writes, for exactly that record)
  must succeed and be in the table itself; then, without the attribution, an `UPDATE` of each of
  the seven columns to another valid value and a `DELETE` must each be refused. Only the Piece's
  refusal (`42501`, `elzoo audit:`) or Carbonite's (`23503` or `P0002`, `(carbonite)`) counts. A
  step that succeeds where it must fail is `:not_secured`; an `UPDATE` or `DELETE` that reaches no
  row (row security hiding the probe's row) is `:unavailable`; any other error (a `CHECK`, `NOT
  NULL` or unique violation, row security, a column privilege), a lock or statement timeout and
  a read-only server are `:unavailable`: the probe could not show the refusal. It never
  commits. It raises `ArgumentError` inside a caller's transaction (`repo.in_transaction?()`);
  inside `checkout/2` without a transaction it runs and leaves the connection as it found it.
  The probe sees states no catalog rule names, but a trigger can tell the probe from a real
  write by its stream, settings or values, so against a role that prepares such a state the
  catalog rules carry the weight.
  **What the probe costs:** `INSERT`, `UPDATE` and `DELETE` on `elzoo_log_records` (the
  application role holds them); a `ROW EXCLUSIVE` lock, which does not conflict with Store
  writers, and row locks on its own row only; it waits at most 2 s behind a `SHARE` or stronger
  lock (a non-concurrent index build, an `ALTER TABLE`) and then answers `:unavailable`, and
  while it waits a later `ACCESS EXCLUSIVE` request queues behind it, so it can delay writers by
  up to 2 s; it must run on the primary (on a replica it answers `:unavailable`); Carbonite's
  `transactions` and `changes` sequences advance (id gaps) and the tables gain dead tuples.
- `Elzoo.AuditLog.read(repo, carbonite_prefix, stream:, limit:, after:, max_changes:)` and
  `Elzoo.AuditLog.read_transaction(repo, carbonite_prefix, transaction_id, stream:, limit:, after_change_id:)` —
  audit transactions with their changes as plain maps. `repo` must connect as the audit owner or
  as an audit reader role (`USAGE` on the audit schema, `SELECT` on `transactions` and `changes`);
  the application role gets `{:error, :insufficient_privilege}` by design. The same holds for
  `Retention.expired/5`. `read/3` caps total fetched changes at `max_changes` (`1..10000`, default
  `10000`), trimming to complete transaction boundaries or returning
  `{:error, {:page_too_large, transaction_id}}` when the leading transaction alone exceeds
  `max_changes`; callers paginate that transaction in change-ID order via `read_transaction/4` and
  then resume `read/3` with `after: transaction_id`. With `stream:`, a page takes its transactions
  from the stream's changes after the cursor in transaction order through the stream index, then
  reads the changes of that stream between the cursor and the page's last transaction. Without
  `stream:`, a page reads the next `limit` transactions by primary key.
  **`after:` is a page cursor over what has committed, not a tail cursor.** A transaction takes
  its ID from a sequence when it first writes and becomes visible when it commits, so a
  transaction with a lower ID can commit after a reader has already passed it. A reader that
  keeps its last seen ID and polls `read/3` with `after:` while writers are active can skip such
  a transaction for good, with or without `stream:`. To export or follow the audit tables,
  read only up to an ID below every transaction still in progress (the audit owner can hold
  writers out for the read, or keep a lag and re-read the last window and drop the IDs already
  seen); this Piece has no function that gives that bound.
- `Elzoo.AuditLog.Retention` — rule `%{keep_days: 1..36_500, effective_from: Date}`. From the
  UTC date `effective_from` on, a transaction inserted more than `keep_days` days before `now`
  is past the rule; before that date nothing is. `expired?/3` is the pure decision; `expired/5`
  is a caller-invoked query that **selects** transaction IDs. No deletion, job, Oban worker or
  scheduler; deletion is the consumer's, under the audit owner role.

## How the attribution reaches the Store's transaction

The ready Store refuses calls inside a caller transaction and opens its own. `AuditLog.Store`
attaches a `:before_write` callback to the inner `DurableLog.Postgres` options so that inside the
Store's own write transaction it executes `pg_catalog.set_config('elzoo_audit.attribution', ..., true)`
(`SET LOCAL`) carrying the attribution plus what it covers — the stream and the exact record
digests for an append, the stream and `through` for a retention — with zero session-level residue
and no extra connection checkout. A `BEFORE` trigger on `elzoo_log_records` refuses any INSERT or
DELETE the setting does not cover, any UPDATE (records are insert-only) and any write while
Carbonite's `override_mode` is set, and inserts the Carbonite transaction row; a non-deferrable
immediate `AFTER` trigger (`capture_changes()`) captures the change (ignoring `override_mode` and
failing closed unless `triggers.mode = 'capture'`) and refuses a change without that row. A database
refusal surfaces as the inner Store's existing `indeterminate(:unavailable)`, never as a recorded
anonymous mutation; an effect-intent owner then stays read-only.

## Needs (unverified assumptions, owned by the consumer)

- The host supplies a truthful actor reference; Elzoo validates its shape only, until
  `domain/principal` exists. The attribution is not authenticated: any code that holds the
  application role's Store-table privileges can set the setting itself and record any actor (or
  bind with any actor). The audit log records what the trusted host stated, not a verified
  identity; keep untrusted code away from the application role.
- **Production pool: `DBConnection.ConnectionPool`.** Other pools (`Ecto.Adapters.SQL.Sandbox`,
  `DBConnection.Ownership`) and dynamic repos are not supported; `bind/2` refuses a Repo whose
  pool is not `DBConnection.ConnectionPool`.
- A **dedicated non-superuser audit owner role** owns the audit schema and every object in it:
  its tables, the functions of the migration (`elzoo_attribute()`, `capture_changes()`,
  `elzoo_capture_on(text)`, `jsonb_redact_keys(jsonb, character varying[])`, `set_transaction_id()`),
  Carbonite's types (`change_op`, `trigger_mode`) and anything else created there. It runs `up/1`
  and `secure/1`. Do not own them with a superuser or with more than one role. The application role
  (the role `verify` runs as) is not a member of it.
- The **application role** gets `USAGE` on the Store schema (no `CREATE` on `store_prefix`) and
  only the Store-table privileges the Store needs (`SELECT, INSERT, UPDATE, DELETE`), **no**
  `TRIGGER` or `TRUNCATE`, no ownership of the Store tables (keep them owned by another role), and
  on the audit schema only `USAGE` and `EXECUTE` on `<carbonite_prefix>.elzoo_capture_on(text)`,
  nothing else there (the migration revokes PUBLIC's). After any `down/1` and `up/1`, grant that
  `EXECUTE` again; `secure/1` keeps it. Capture then works through the definer functions while
  direct audit-table writes are refused.
- Call `verify` through the Repo the Store writes through (the role check sees only the calling
  role), and `verify/4` with `probe: true` against the primary. That Repo logs in as the
  application role. Do not reach the application role by `SET ROLE` from a login role that is a
  member of the audit owner or of the Store-table owner: `verify` reads `current_user`, and a
  `RESET ROLE` on such a connection gives back every owner right while `verify` answered `:ok`.
- Audit readers (`read/3`, `read_transaction/4`, `Retention.expired/5`) use the audit owner or a
  separate reader role granted `USAGE` on the audit schema and `SELECT` on `transactions` and
  `changes`.
- `inserted_at` is the database host's clock at transaction start, stored as UTC.

## Boundary and limits

- Audited surface: `elzoo_log_records` INSERT (append) and DELETE (Store retention).
  Checkpoints, heads and outbox state are outside it; denied actions and no-mutation decisions
  are not captured (no mutation, no row; a separate path).
- Exclusions (default `payload`, `nonce`) are removed from every change row; `stream` and
  `sequence` identify the record and cannot be excluded; the kept `digest` binds the audit row to
  the exact record without disclosing it. Changing exclusions is a new migration.
- **TRUNCATE** is not captured (row triggers only): a role holding TRUNCATE on the Store tables
  removes records without an audit row.
- **Privileged bypass.** The owner of the trigger functions can replace them or their helpers,
  add triggers or rules to the audit tables, or change Carbonite's `triggers` row. The
  Store-table owner can disable or recreate the triggers, or add triggers, rules or inheriting
  tables. `verify` detects each of these at the moment it runs, except the audit-owner edits of
  audit rows and the excluded-column subset below. Not detected: a superuser can set
  `session_replication_role = replica`, and the audit owner (or a member of it, or a superuser)
  can edit or delete existing `transactions` and `changes` rows, or reset their sequences (the
  next capture then fails, so it fails closed). Tests show TRUNCATE and the table-owner trigger
  disable. Separate ELZ-584 fixtures exercise the T9 replica-session bypass and T10
  application/reader boundaries through the guarded disposable admin connection; the ordinary
  migration role is neither superuser nor CREATEROLE. Hosted checks require those cases;
  local absence of admin configuration prints distinct `NOT EXERCISED` markers. Audit-owner
  edits are not shown by a test.
- **Time of check against time of use.** `verify` reads, and with `probe: true` probes, once. A
  superuser, the audit owner or the Store-table owner can change any of the above after it
  returns, and change it back. An event trigger would see each change, but creating one needs a
  superuser, so it is outside this Piece.
- **Which optional columns are excluded.** `elzoo_capture_on(text)` accepts any subset of `kind`,
  `schema_version`, `payload`, `nonce` and `digest`; `verify` does not know which subset the
  consumer configured, so the audit owner can widen it within the five (for example exclude
  `digest`) unseen.
- **Who the role check covers.** It sees only the role that calls `verify`. A host that calls it
  through a Repo other than the one the Store writes through checks the wrong role. The rules
  that the calling role is not a member of the audit owner, holds only `USAGE` and one `EXECUTE`
  on the audit schema, does not own the Store table, holds no `CREATE` on `store_prefix`, and
  holds no `TRIGGER` or `TRUNCATE` hold at the moment `verify` runs, for that role.
- **What `USAGE` on the audit schema adds.** The application role can name the audit schema's
  types, so a session of it can hold a temporary object of such a type; while that session
  lives, the audit owner's `DROP TYPE` (in `down/1` or a Carbonite migration) fails with a
  dependency error. It reads and writes nothing more: `elzoo_capture_on(text)` checks only the
  named prefix's trigger row and returns one bit.
- No universal tamper-proof, completeness or non-repudiation claim; no telemetry or metering.
- Carbonite's `insert_transaction/3`, outbox and purge APIs are not used; Carbonite's outbox is
  not a second `state/outbox`.

## Evidence and operations

- `test/elzoo/audit_log_test.exs`: attribution shape and typed refusal at `bind/2` without I/O,
  unsupported Store and pool, migration option validation, dated retention boundaries.
- `test/elzoo/audit_log_postgres_test.exs` (own disposable PostgreSQL database, fail-closed
  target guard): commit pairs record and audit row; CAS conflict and an injected failure inside
  the Store transaction leave neither; unbound, other-stream, other-record, malformed and
  `override_mode` writes and UPDATE refused; configured exclusions; 16 concurrent bindings
  attributed to their own actor; six concurrently held connections carry no setting after bound
  writes; a holder killed between write and reset on the commit and the rollback path (new
  backend, empty setting, the dead holder's own record not insertable unbound); retention DELETE
  audited and a narrower setting refused; retention query; TRUNCATE and disabled-trigger limits
  (and the separate T9 replica-session limit below); without the migration nothing is
  installed and the Store behaves as before; both definer functions with the exact `search_path`
  owned by the named non-superuser audit owner after the initial migration, after a Carbonite
  re-migration plus `secure/1`, and after down/up; `secure/1` and `up/1` run in a migration
  with `quote_all_identifiers` on store the quoted `search_path` and `verify/3` is `:ok` from
  sessions with the setting off and on, while another `search_path` (another schema, another
  order, an extra schema, only `pg_catalog`, an upper-case quoted name) under either setting and
  `SECURITY INVOKER` with the right path are `:not_secured` (ELZ-526); the application-role boundary (only audit-schema USAGE and EXECUTE on
  `elzoo_capture_on()`; captured append works; direct audit DML, TRUNCATE, trigger configuration, disable
  and schema creation refused) and reader-role reads in the separate T10 admin-provisioned
  fixture below. The ordinary T9 table-owner and T14 migration cases remain unconditional.
- ELZ-562 in `test/elzoo/audit_log_postgres_test.exs`: six isolated disposable fixtures
  provisioned through the guarded admin Repo, with application-role verification in both
  catalog-only (`verify/3`) and probe (`verify/4` with `probe: true`) modes. A dedicated
  non-superuser audit owner is accepted. An otherwise acceptable baseline is refused after
  making the coherent audit owner superuser, handing one audit object to a third non-superuser,
  adding direct audit-owner membership, adding transitive audit-owner membership, or adding
  membership in the Store-table owner. The membership cases assert MEMBER without USAGE or SET;
  the Store-table member also has neither TRIGGER nor TRUNCATE. Missing
  `ELZOO_TEST_ADMIN_DATABASE_URL` locally prints `NOT EXERCISED`; a supplied invalid or mismatched
  admin endpoint or a non-superuser admin connection fails setup, as does missing admin
  configuration in GitHub Actions. Hosted PostgreSQL jobs supply the admin URL. These are
  finite observations at the instant of verification, not protection from later privileged changes.
- ELZ-584 in `test/elzoo/audit_log_postgres_test.exs`: the guarded T9 replica-session fixture
  asserts a captured baseline; on the checked-out effective admin connection the unbound
  append advances the Store record and head without changing audit transactions or changes.
  The original settings are restored on that backend and normal bound capture resumes.
  T10 creates unique restricted app and reader roles, asserts their effective identity and
  attributes, schema and ownership, absence of any other role membership (also without
  INHERIT or SET), exact table/column grants including no MAINTAIN, no sequence grants,
  and executable-function grants, and verifies in both modes as the app. The captured bound append carries the expected
  attribution; the unbound append is refused without record, head or audit side effects.
  App direct audit insert/update/delete/truncate, configuration/trigger-disable, schema
  creation, audit read and retention query are refused with the expected privilege result;
  the reader returns the real captured row and its retention transaction ID and cannot
  delete. Roles and schemas are checked absent after teardown; session and role settings are
  checked restored on the same still-open backend after success and injected failure.
  Injected failure after role creation also exercises teardown; independent safety cleanup
  remains. Both new cases require valid admin configuration on hosted checks, and explicitly
  report local absence as `NOT EXERCISED`. No resistance to privileged changes after
  verification is claimed.
- `test/elzoo/audit_log_effect_intent_test.exs`: the real `Elzoo.EffectIntent` owner and
  `StoreHost` over bound Stores — each decision record is exactly one insert change in its own
  audit transaction with the requester's attribution, host markers carry the operator's,
  checkpoints are written and not audited; an owner over the audited schema without a binding
  stays read-only and nothing is recorded.

- `ELZ-489` tests in `test/elzoo/audit_log_postgres_test.exs`: stream and non-stream reads equal
  the base statement for several limits and cursors, and a limit-1 walk visits each transaction
  once; a transaction carrying changes of two streams returns only the asked stream's changes;
  after growing `changes` to 20,000 copied transactions, `EXPLAIN ANALYZE` of the stream statement
  that `read/3` sent reads `changes` through `elzoo_audit_changes_stream` with no sequential scan;
  `add_stream_index/1` builds the index of `up/1` concurrently, a repeat on the valid index is a
  no-op, and `up/1` then the step on a fresh schema keeps the one index; an index of that name
  on another table, with other columns, in another order or with a predicate makes the step
  raise and `verify/3` report it; the check accepts the valid index with
  `quote_all_identifiers` on (session and `SET LOCAL`) and leaves the caller's setting as it
  was, inside an explicit transaction too; a cancelled build leaves an invalid index that
  `verify/3` reports, and the drop-and-rerun recovery restores it; down then up keeps the index.

- telemetry: **not_applicable** — audit rows are durable accountability records, not observations; no events are emitted.
- config: **supported** — `carbonite_prefix` and `excluded_columns` at migration time; attribution per binding; retention rule per call; no hot reconfiguration.
- control: **not_applicable** — no process or lifecycle is shipped; the consumer owns the Repo, migrations and any deletion.

Provider choice: Carbonite was adopted; `ash_paper_trail` 0.8.1 was exercised during catalogue
research and not adopted for this caller. That comparison is not part of this Piece's source.
Proofs: none. Tests, upstream contracts and Needs are distinct; finite tests over the
listed scenarios do not establish universal behavior.

## Changes

- **2026-12-14 (breaking):**
  - `identifier/1` now refuses PostgreSQL reserved and type-function keywords (such as
    `"order"`, `"user"`, `"default"`) with `{:error, :invalid_prefix}`. Because `identifier/1`
    validates `carbonite_prefix`, `store_prefix`, and the migration helpers (`up/1`, `down/1`,
    `secure/1`, `add_stream_index/1`), any install or call naming a reserved keyword is now
    rejected before SQL generation. **To move:** choose a non-reserved schema identifier (for
    example `"audit_log"` or `"store_log"`) for both `store_prefix` and `carbonite_prefix`.
  - `read/3`, `read_transaction/4`, `verify/4`, and `Retention.expired/5` now return
    `{:error, :unavailable}` when the Repo is stopped or not started instead of raising Ecto's
    lookup `RuntimeError` (while non-Repo modules, unrelated exceptions, and `verify/4` with
    `probe: true` inside a caller's transaction still raise). **To move:** handle
    `{:error, :unavailable}` instead of rescuing Ecto's Repo lookup error.
  - `Retention.cutoff/2` (and `expired?/3`, `expired/5`) now validate `%DateTime{}` and
    `effective_from` `%Date{}` calendar/time fields before comparison and arithmetic, returning
    `{:error, :invalid_rule}` on invalid fields (for example out-of-range `hour`, non-integer
    `utc_offset`, or non-ISO calendars) instead of raising or returning shifted cutoffs.
    **To move:** pass valid ISO `%DateTime{}` and `%Date{}` values and handle
    `{:error, :invalid_rule}`.
- **2026-12-14 (non-breaking guard fix):** `read/3`, `read_transaction/4`, and `verify/4`
  now validate that `opts` is a proper keyword list before calling `Keyword.get/3`, returning
  `{:error, :invalid_option}` on non-list or improper-list `opts` instead of raising
  `FunctionClauseError` or `ArgumentError`.
- **2026-12-14 (breaking for altered helper functions or non-`pg_catalog` overloads):**
  - `verify/3` (and `verify/4`) now checks `prosecdef`, `proconfig`, `prolang`, `prokind`,
    `proretset`, return-type namespace/name, and argument-type namespaces for all five audit
    functions, including the `jsonb_redact_keys(pg_catalog.jsonb, pg_catalog._varchar)` and
    `set_transaction_id()` helpers (`SECURITY INVOKER` with empty `proconfig` or pinned
    `search_path = pg_catalog, pg_temp`), rejects duplicate `{name, qualified_args}` projections,
    and admits `EXECUTE` for the verifying role only on
    `elzoo_capture_on(pg_catalog.text)` (refusing overloads taking a non-`pg_catalog` `text`
    type). **To move:** drop each extra overload as the audit owner
    (`DROP FUNCTION <carbonite>.elzoo_capture_on(<schema>.text)`), then run
    `Elzoo.AuditLog.Migration.secure(carbonite_prefix)` as the audit owner to restore helper
    attributes.
  - `Migration.stream_index_state/2` now pins `search_path` to `'pg_catalog, pg_temp'` instead
    of `'pg_catalog'`, so a session-local `pg_temp.text` object does not cause false
    `:stream_index_missing` refusals during `verify/3` or `add_stream_index/1`.

- **2026-12-10 (breaking):** Hardened audit capture triggers, attribution scoping, and read bounds:
  - `Migration.up/1` now installs `capture_changes_into_<carbonite>_trigger` as a non-deferrable
    `AFTER INSERT OR UPDATE OR DELETE FOR EACH ROW` trigger instead of Carbonite's `DEFERRABLE`
    `CONSTRAINT TRIGGER`; `verify/3` rejects any deferrable trigger (`tgdeferrable` or
    `tginitdeferred`) with `{:error, :not_secured}`.
  - `Migration.secure/1` installs a pinned hardened `capture_changes()` body that ignores
    `override_mode` and fails closed (`42501`) whenever `triggers.mode` is not `'capture'`.
  - `elzoo_capture_on()` is replaced by `elzoo_capture_on(expected_prefix text)`, asserting
    `t.table_prefix = expected_prefix`; `verify/3` also rejects a verifying role that is a
    member of the Store schema's owner or holds `CREATE` on the Store schema. **To move:**
    recreate the capture trigger as non-deferrable, run `Migration.secure(carbonite_prefix)` as
    the audit owner, and grant the application role `EXECUTE ON FUNCTION
    <carbonite>.elzoo_capture_on(text)`.
  - `AuditLog.Store` now sets `elzoo_audit.attribution` transaction-locally (`SET LOCAL`) inside
    `DurableLog.Postgres.write/3` via `:before_write`, eliminating session-level setting residue
    and extra connection checkouts.
  - `AuditLog.verify/3` accepts the optional three-trigger per-stream `PrefixIdentityMigration` group on `elzoo_log_records` only when installed whole; `AuditLog.Store` delegates `lookup/3`, `read_with_prefix_identity/4`, `checkpoint_snapshot/3`, `previous_checkpoint/5`, and `pending_snapshot/3`, and exposes `unwrap/1` + `attribute_append!/4` so adapters such as `state/lease` compose directly with an audited Store.
  - `AuditLog.read/3` accepts `max_changes:` (`1..10000`, default `10000`), trimming pages at
    complete transaction boundaries or returning `{:error, {:page_too_large, transaction_id}}`
    if the leading transaction exceeds `max_changes`; `AuditLog.read_transaction/4` paginates a
    single large transaction in change-ID order (`after_change_id:`, `limit:`) so readers can
    advance past historical oversized transactions and resume `read/3` with `after: transaction_id`.
    `DurableLog.Postgres.retain/5` bounds single-transaction retention ranges to `10,000` records.
- ELZ-550 (2026-12-03): `verify/3` binds the write path and the capture configuration to this
  version and to one audit owner (issue #1301); `verify/4` with `probe: true` is new and also
  shows the refusal by effect. `verify/3` keeps its arity and stays read-only. `up/1` and
  `secure/1` create `<carbonite_prefix>.elzoo_capture_on()`, and `secure/1` first reinstalls
  this version's five function bodies. **Breaking:** a database that verified `:ok` before can
  now be `{:error, :not_secured}`, `:not_installed` or `:unavailable`, in particular: an install
  from before this version, until `secure/1` runs again (it creates `elzoo_capture_on()`); a
  verifying role without `USAGE` on the audit schema and `EXECUTE` on that function; a
  single-role install (verifying as the audit owner); objects owned by a superuser or by more
  than one role; an application role that owns the Store table or holds `TRIGGER` or `TRUNCATE`
  on it; changed bodies; extra or altered triggers, rules or child tables; a `triggers` row not
  in capture mode; and `probe: true` against a read-only replica (`:unavailable`) or in a
  caller's transaction (raises `ArgumentError`). **To move:** create a dedicated non-superuser
  audit owner; give it the audit schema, its tables and the functions (`ALTER … OWNER TO`, as a
  role allowed to); keep the Store tables owned by a role other than the application role, and
  revoke `TRIGGER` and `TRUNCATE` from the application role; run `secure/1` as the audit owner;
  grant the application role `USAGE` on the audit schema and `EXECUTE` on
  `elzoo_capture_on()` (again after any `down/1` and `up/1`); call `verify` with the
  application Repo. **Repairs:** replaced bodies — run `secure/1` again as the audit owner; it
  reinstalls this version's bodies and keeps the audit tables (do not run `down/1` for this: it
  drops the audit history). An altered trigger, rule, child table or extra trigger — the
  Store-table owner removes the rule, child table or extra trigger, or drops the trigger and
  recreates it as `up/1` creates it: `CREATE TRIGGER elzoo_audit_attribution BEFORE INSERT OR
  UPDATE OR DELETE ON <store>.elzoo_log_records FOR EACH ROW EXECUTE FUNCTION
  <carbonite>.elzoo_attribute()` and `CREATE CONSTRAINT TRIGGER
  capture_changes_into_<carbonite>_trigger AFTER INSERT OR UPDATE OR DELETE ON
  <store>.elzoo_log_records DEFERRABLE INITIALLY IMMEDIATE FOR EACH ROW EXECUTE PROCEDURE
  <carbonite>.capture_changes()`. A `triggers` row not in capture mode — the audit owner
  restores it with Carbonite's `put_trigger_config/4`.
- ELZ-489 (2026-12-02): `read/3` with `stream:` reads through the new index
  `elzoo_audit_changes_stream` instead of scanning every change after the cursor (issue #1129),
  and returns only changes of that stream. `up/1` creates the index. **Breaking for an install
  without it:** `verify/3` returns `{:error, :stream_index_missing}` until it exists. To move:
  run `Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: ...)` once, as the audit
  owner, in a migration with `@disable_ddl_transaction true` and `@disable_migration_lock true`;
  after a failed concurrent build, drop the invalid index concurrently and run it again. On a
  fresh database that replays the install migration the step is a no-op.
- **2026-12-14 (CVE-2018-1058 DDL hardening, existing-install note):**
  `Elzoo.AuditLog.Migration.secure/1` now pins `SET search_path = pg_catalog, pg_temp` on the
  `SECURITY INVOKER` helpers `set_transaction_id()` and
  `jsonb_redact_keys(pg_catalog.jsonb, pg_catalog.varchar[])` in addition to the `SECURITY DEFINER`
  functions. Existing databases keep empty `proconfig` on those two helpers until upgraded;
  `verify/3` continues to accept both pinned `pg_catalog, pg_temp` and empty `proconfig` on them.
  **To move on an existing install:** re-run `Elzoo.AuditLog.Migration.secure/1` as the audit owner
  (keeps audit history intact).
- **2026-12-14 (breaking for malformed `%NaiveDateTime{}` structs):**
  `Elzoo.AuditLog.Retention.expired?/3` now validates `%NaiveDateTime{}` calendar fields through
  `NaiveDateTime.new/7` and returns `{:error, :invalid_option}` for malformed structs (such as
  invalid month/day/time fields) that were previously accepted or raised. **To move:** pass valid
  `NaiveDateTime` values constructed via `NaiveDateTime.new/7`, `NaiveDateTime.utc_now/0`, or
  PostgreSQL timestamps rather than manually built invalid structs.
