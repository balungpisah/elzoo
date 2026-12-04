# ELZ-550 — state/audit-log: verify/3 binds the write path and the capture configuration to this version and to one audit owner; verify/4 can also prove the refusal by effect

- Dependencies: ELZ-526

Closes #1301. It depends on ELZ-526 (pull request #1281, merged as `747fe9d8`), the other
task on `state/audit-log`. Both change `lib/elzoo/audit_log.ex`
(`verify/3` and `secured?/1`), `README.md`, `piece.json` and
`test/elzoo/audit_log_postgres_test.exs`. This task keeps ELZ-526's two
accepted `search_path` forms. ELZ-489 has merged. Confirm the facts after
ELZ-526 has merged.

## Outcome and scope

A change of the ready Piece `state/audit-log` under the same Piece ID, in
`pieces/state/audit-log/**`, and one shared path:
`test/wave6_count_and_see_test.exs`. Its step 6 calls `verify/3` as the audit
owner (`OwnerRepo`, line 610), and must call it as the application role
(`AppRepo`) instead.

Facts checked on `main` at `435c7e94`; the Piece is unchanged since
`6a384c2f`. Confirm each when you start. If one differs, stop and ask.

- **What `verify/3` reads today** (`lib/elzoo/audit_log.ex` 161-208):
  - the two triggers on `elzoo_log_records`, by `tgname` and `tgenabled` only
    (168);
  - the two functions, by `proname`, `prosecdef` and `proconfig` only (184).

  It reads no `proowner`, `prosrc`, `tgfoid`, `tgqual` or `tgattr`, no rule,
  no inheritance, no other trigger and nothing about the audit tables.
- **What `verify/3` answers today.** A trigger whose `tgenabled` is not `'O'`
  is `:trigger_disabled` (200). A function that is not `SECURITY DEFINER` with
  the fixed `search_path` is `:not_secured` (201, 210).
- **The migration.**
  - It creates `elzoo_attribute()` from the Piece's own text
    (`lib/elzoo/audit_log/migration.ex` 207-).
  - Through Carbonite 0.17.0's migrations 1..12 it creates `capture_changes()`
    (last body in V12), `jsonb_redact_keys(jsonb, character varying[])` (V8),
    `set_transaction_id()` (V9) and the `set_transaction_id_trigger` on
    `transactions` (V1).
  - Carbonite runs each statement through `squish_and_execute/1`, which
    collapses whitespace.
  - `put_trigger_config/4` writes one row of `<carbonite>.triggers` for
    `elzoo_log_records`. On a fresh install that row is: mode `capture`,
    primary key `{sequence,stream}`, excluded `{nonce,payload}` by default,
    filtered `{}`.
  - Carbonite's migrations cannot run twice into one schema, so one audit
    schema serves one Store table.
  - `secure/1` (71-79) sets the definer attributes and changes no owner, so
    the owner is whatever role ran the migration.
- **What `capture_changes()` reads.**
  - The `triggers` row for the table: its `mode`, `primary_key_columns`,
    `excluded_columns` and `filtered_columns`. It raises when there is no row,
    and does nothing when `mode` is `ignore`.
  - It calls `jsonb_redact_keys`, which is `SECURITY INVOKER`. Called from the
    definer, it runs with the audit owner's privileges, so its owner and body
    matter as much as the definer's.
  - It reads the `override_mode` setting.

  It writes `changes` and reads `transactions`.
- **What the Piece promises:**
  - the docstring (154-160);
  - `piece.json` `limits` (line 23): "verify/3 reports a missing, disabled or
    unsecured installation";
  - README 73: "`verify/3` is how the consumer finds out".
- **What the Piece declares as the consumer's Needs:**
  - README 117-119: a dedicated non-superuser audit owner owns the audit
    schema, its tables and both functions;
  - README 120-124: the application role holds DML on the Store tables, owns
    none of them, has no `TRUNCATE` and no privilege on the audit schema;
  - the disclosed privileged bypasses (README 137-142).
- **A root consumer verifies as the owner.**
  `test/wave6_count_and_see_test.exs:610` asserts
  `AuditLog.verify(OwnerRepo, p, fx.audit) == :ok`. Its `AppRepo` already runs
  `SET ROLE` to `ELZOO_TEST_APP_ROLE`.
- **Reproduced (#1301).** Today's `verify/3` is `:ok` in each of these states,
  while capture or the refusal of uncovered writes is off.

  By the audit owner:
  - **A:** the function bodies replaced;
  - **P6:** `jsonb_redact_keys` replaced;
  - **P7:** a NULL-returning trigger on `changes`;
  - **P8:** `triggers.mode = 'ignore'`.

  By the application role:
  - **B:** the functions handed to it, or a single-role install, then
    replaced;
  - **N2:** holding `TRIGGER`, it adds its own trigger to the table.

  By the Store-table owner:
  - **D2:** both triggers repointed;
  - **P2:** `WHEN (false)`;
  - **P3:** `UPDATE OF kind`;
  - **P4:** an inheriting child and an `INSTEAD` rule;
  - **N1:** an extra `BEFORE INSERT` trigger that sets a covering attribution
    for every row (except a probe's), which turns the refusal off for every
    writer.
- **States that already fail closed today, so they need no rule:**
  - functions made `STABLE`;
  - `FORCE ROW LEVEL SECURITY` on `transactions`;
  - `ALTER FUNCTION … SET "<carbonite>.override_mode"`, which a non-superuser
    owner cannot set.
- **The test roles exist everywhere.** The hosted check and
  `scripts/worker-services.py` both create the application role `elzoo_app`
  (`ELZOO_TEST_APP_ROLE`, ELZ-285). The test role may `SET ROLE` to it but does
  not inherit it.

## The change

There are two modes. Each states exactly what it proves:
- **`verify/3`** (the same as `verify/4` with `probe: false`) reads the catalog and calls one read-only function, inside a transaction (or savepoint) that it always rolls back. It writes no row, creates no object, takes no advisory lock and no lock stronger than `ACCESS SHARE`, and leaves no setting changed when it returns: its only settings are the transaction-local `search_path` of section 2 and ELZ-489's statement-local `quote_all_identifiers`, both undone. It needs no DML privilege and runs on a replica and inside a read-only transaction.
- **`verify/4` with `probe: true`** also runs the refusal probe of section 3,
  which writes in a transaction that is always rolled back.

A function named `verify` writes to a consumer's table only when asked to.

### 1. The capture configuration, in reach: `elzoo_capture_on()`

`up/1` and `secure/1` create
`<carbonite>.elzoo_capture_on() RETURNS boolean`, with these properties:
- **Owner and attributes.** It is owned by the audit owner, `SECURITY DEFINER`,
  `SET search_path = pg_catalog, pg_temp`, `LANGUAGE sql`, `STABLE`, with no
  argument. Its body is:

  ```
  SELECT count(*) = 1 AND coalesce(bool_and(
           t.table_name = 'elzoo_log_records' AND t.mode = 'capture'
           AND t.primary_key_columns = ARRAY['sequence','stream']::varchar[]
           AND t.filtered_columns = '{}'::varchar[]
           AND t.excluded_columns <@ ARRAY['kind','schema_version','payload','nonce','digest']::varchar[]), false)
  FROM <carbonite>.triggers t
  ```

  (Confirm at start the stored primary-key order and the column types.)
- **What it states.** It is the smallest true statement that capture is on
  and keyed for this Store: Carbonite holds exactly one configuration row, the
  Piece's own, in capture mode, keyed on the record, with nothing filtered,
  and with nothing excluded beyond the five columns the Piece lets the
  consumer exclude. If that one row is another table's, `capture_changes()`
  raises on every write (no row for the table), so nothing is lost silently.
- **Privileges.** `REVOKE ALL … FROM PUBLIC`. The consumer grants the
  verifying role `USAGE` on the audit schema and `EXECUTE` on this one
  function (README Needs).

**What it leaks: one bit, whether that statement holds.**
- **No redirection.** It takes no argument, so a caller cannot point it at
  another row, prefix or table.
- **No other read.** `USAGE` on the schema gives no table access, and every
  other audit-schema privilege of the verifying role is checked to be absent
  (section 2).
- **No hijack.** Its `search_path` is pinned with `pg_temp` last, and the
  table is schema-qualified, so no object of the caller is resolved.
- **No tampering unseen.** Its owner and body are bound by the same rules as
  the other functions. `triggers` must be a plain table, so a view cannot
  stand in for it. Row security on `triggers`, which could show the function another row than `capture_changes()` reads, is refused by the audit-table rule (section 2).

**It makes nothing readable or writable.**
- **Before.** The verifying role had no privilege on the audit schema.
- **After.** It has `USAGE` and one `EXECUTE`. `USAGE` lets a role resolve
  names and call functions it may execute. The trigger functions refuse a
  direct call, `jsonb_redact_keys` and `set_transaction_id` keep no `EXECUTE`
  for it (checked), and table privileges are still none (checked).
- **Net.** One bit of configuration, which `verify/3` needs, in exchange for P8 coming into reach in both modes. One side effect: with `USAGE` the role can name the audit schema's types, so a session of it can hold a temporary object of such a type, and while that session lives the audit owner's `DROP TYPE` (in `down/1` or a Carbonite migration) fails with a dependency error. It reads and writes nothing more.

### 2. The catalog rules (both modes)

All read as the verifying role from world-readable catalogs. Audit-schema objects are found through `pg_class` and `pg_namespace` joins, never through `'<carbonite>.<name>'::regclass`.

**Name resolution is pinned.** The verifying role may own a schema and may set its own `search_path` (`ALTER ROLE … SET`), and PostgreSQL searches `pg_catalog` after any schema named before it. A view named `pg_proc`, a function `pg_has_role` or an operator `=` in such a schema would answer `verify`'s queries. So `verify` runs all its statements in one transaction (a savepoint when the caller is in a transaction) that starts with `SET LOCAL search_path = pg_catalog, pg_temp` and always ends with a rollback, which also undoes that setting. Relations and functions of the audit and Store schemas are written schema-qualified, and the capture function is called as `<carbonite>.elzoo_capture_on()`.

**Triggers on `<store_prefix>.elzoo_log_records`.**
- Exactly two non-internal triggers exist, the two the Piece installs.
- Each calls exactly the Piece's function: `tgfoid` is the oid of
  `<carbonite_prefix>.elzoo_attribute()` or of `capture_changes()`.
- Each has the `tgtype` that `up/1` creates (31 for the attribution trigger,
  29 for Carbonite's).
- Each has no `WHEN` condition (`tgqual IS NULL`) and no column list (`tgattr`
  empty).
- Each is enabled with `tgenabled = 'O'`, as today.

Any other trigger fires on every write. One that fires before the attribution
trigger can set the attribution for the row and so turns the refusal off for
every writer. One that fires after it can change the row after the check.

**The audited table.** It is a plain table (`relkind = 'r'`), with no
inheritance child (no `pg_inherits` row with it as parent) and no rule (no
`pg_rewrite` row for it).

**Functions.**
- `elzoo_attribute()`, `capture_changes()` and `elzoo_capture_on()` are
  `SECURITY DEFINER`. Each `proconfig` has exactly one element, the fixed
  `search_path` in either of ELZ-526's forms.
- **Bodies.** `prosrc` of five functions equals, byte for byte, the body this
  version installs, with the prefix substituted:
  - `elzoo_attribute()`;
  - `capture_changes()`;
  - `jsonb_redact_keys(jsonb, character varying[])`;
  - `set_transaction_id()`;
  - `elzoo_capture_on()`.

**Audit tables.**
- `transactions`, `changes` and `triggers` are plain tables with no rule, no row security (`relrowsecurity` and `relforcerowsecurity` false) and no policy (no `pg_policy` row). With row security on `triggers` and a policy on `pg_trigger_depth()`, `elzoo_capture_on()` and `capture_changes()`, both running as the audit owner, see different rows: the function reports capture on while capture is off. On `transactions` and `changes` a policy can hide rows from readers.
- Their non-internal triggers are exactly Carbonite's
  `set_transaction_id_trigger` on `transactions`: name, `tgtype` 7, calling
  `set_transaction_id()`, enabled, no `WHEN`, `tgattr` empty.

**Capture configuration.** `<carbonite>.elzoo_capture_on()`, called schema-qualified as the verifying role, returns true. It is called last, only when every catalog rule above holds, so a missing or altered function is refused by those rules and is never executed. False, or the error of a missing grant (`42501`), is `{:error, :not_secured}`; so is `42883` (function missing). Only a connection failure is `:unavailable`.

**Ownership and privileges.**
- **Same owner throughout.** One role owns the three definer functions,
  `jsonb_redact_keys`, `set_transaction_id`, the audit schema and its three
  tables. That role is not a superuser (`rolsuper`).
- **The verifying role cannot act as the audit owner.**
  `pg_has_role(current_user, owner, 'MEMBER')` is false. It is true, so the
  call is refused, when the verifying role is a superuser, is a member
  through an indirect grant with `INHERIT FALSE, SET FALSE`, or is the
  `CREATEROLE` creator of the owner.
- **The verifying role's audit-schema privileges are exactly two.** `USAGE` on
  the schema and `EXECUTE` on `elzoo_capture_on()`. In detail:
  - no `CREATE` on the schema;
  - no privilege on any table or sequence in it;
  - no `EXECUTE` on any other function of it.
- **The verifying role does not own the audited table.** `current_user` is not
  the owner of `elzoo_log_records` and not a member of it.
- **The verifying role cannot add triggers or empty the table.**
  `has_table_privilege(current_user, <store>.elzoo_log_records, 'TRIGGER')`
  and `'TRUNCATE'` are false. A role with `TRIGGER` can add a trigger after
  `verify/3` returns. `TRUNCATE` is the disclosed bypass that README Needs
  already withholds.

**How the bodies are checked: compared with this version's definition, not
with a digest recorded at install.**
- **A recorded digest blesses whatever was installed.** The audit owner could
  rewrite a record it owns.
- **The comparison needs no new state.** The Piece generates its own two
  bodies. Carbonite is pinned at 0.17.0, so its three bodies are fixed
  templates with the prefix as their one parameter.
- **The template is the stored text.** It is the text as PostgreSQL stores it:
  Carbonite squishes whitespace before it executes the statement, so `prosrc`
  of its functions is one line beginning with a space, while the Piece's own
  functions keep their line breaks.
- **A pin change is caught.** A test compares a fresh install's `prosrc` with
  the templates, so a change of the Carbonite pin fails until the templates
  change with it.

**Three cautions.**
- Compare `prosrc` and catalog columns, never `pg_get_functiondef` or
  `pg_get_triggerdef` text. That text depends on `quote_all_identifiers`;
  `prosrc` and the columns do not.
- Read `proconfig` through ELZ-526's two forms.
- Resolve audit-schema objects through `pg_class` and `pg_namespace` joins,
  never with `'<carbonite>.<name>'::regclass`. The cast needs `USAGE` on the
  schema and raises `42501` without it; the verifying role's `USAGE` must not
  be what makes the catalog rules work.

**Result.** No new atom is added.
- A trigger, table, rule or inheritance mismatch is `:not_installed`.
- A disabled trigger is `:trigger_disabled`, as today.
- Every other refusal is `{:error, :not_secured}`.
- The docstring lists what is checked.

### 3. The refusal probe: an option, shown by effect

`verify/4` with `probe: true` also runs, as its own role, one transaction that
is always rolled back.

**Setup.**
- **Never in a caller's transaction.** It refuses to run inside a caller's transaction: when `repo.in_transaction?()` it raises `ArgumentError`. Inside a `checkout/2` without a transaction it runs; its own transaction and `set_config(…, true)` settings leave the connection as they found it. A probe in the caller's transaction would run the caller's
  deferred constraints at once and change its settings.
- **Pinned names.** The probe's transaction starts with `SET LOCAL search_path = pg_catalog, pg_temp`, like the read path.
- **Its own settings.** It starts with `SET CONSTRAINTS ALL IMMEDIATE`,
  `SET LOCAL lock_timeout = '2s'` and `SET LOCAL statement_timeout = '10s'`.
  It sets `elzoo_audit.attribution` and `<carbonite>.override_mode` to `''`
  with `set_config(…, true)`, so a setting left on the pooled connection does
  not cover or refuse the probe.
- **Its own values.** It uses a stream name `elzoo-verify-probe-` followed by
  12 random hex characters, a random 16-byte nonce and a 32-byte digest.
- **Savepoints.** Each step runs in its own savepoint, the covered insert
  included.

**Steps.**
1. **An unbound `INSERT`** of one record must fail.
2. **A covered `INSERT`** must succeed, and must then be in the table itself
   (`SELECT count(*) FROM ONLY … WHERE stream = <probe>` is 1). "Covered"
   means the attribution setting is set locally to an append of exactly that
   stream and digest, the form `bind/2` writes.
3. With the attribution setting cleared and the row present, **one `UPDATE`
   per column** must each fail. The column list is the Piece's own seven
   columns of `elzoo_log_records`, not the catalog's. Each update changes its
   column to another valid value:
   - `stream` and `kind` get a suffix;
   - `sequence` and `schema_version` get + 1;
   - `payload` gets a byte appended;
   - `nonce` and `digest` get new random values of their length.

   A no-op `SET col = col` is not enough, because a trigger condition
   `OLD IS NOT DISTINCT FROM NEW` would fire only for it. So must **one
   `DELETE`** of the row.

**Result.**
- **What counts as a refusal.** A step "fails" only with the Piece's refusal:
  SQLSTATE `42501` and a message starting with `elzoo audit:`, or Carbonite's
  `23503` (or `P0002`) starting with `(carbonite)`.
- **Any other error gives `{:error, :unavailable}`:** a `CHECK`, `NOT NULL` or
  unique violation, row security, a column privilege, a generated column. The
  probe could not show the refusal, and the README says so. The probe stops
  at the first such step.
- **A step that succeeds where it must fail** gives `{:error, :not_secured}`.
  So does a covered insert that is not in the table itself, or that the
  Piece or Carbonite refuses.
- **A lock or statement timeout, or a read-only server** (SQLSTATE `25006`),
  gives `{:error, :unavailable}`.
- **The probe never commits.**

**What the probe adds, and what it does not.** It checks the refusal by its
effect, so it also catches a state that no catalog rule names. It is not
proof against a role that prepares a state to spare it: a trigger can tell
the probe from a real write by its stream, its settings or its values.
Against such a role the catalog rules carry the weight. They leave no
trigger, rule, child table or function body on the write path that this
version did not install. The probe alone refused D2, P2, P3 and P4, a
NULL-returning extra trigger, a missing `triggers` row, and a changed
`tgtype` (`INSERT` only). It did not refuse N1, N1b or N2: the forging
trigger spared it.

**What the probe costs (stated in the README):**
- **Privileges.** `INSERT`, `UPDATE` and `DELETE` on `elzoo_log_records`,
  which the application role already holds (Needs). `elzoo_log_records` has
  no foreign key, so no head row is written.
- **Locks.** A `ROW EXCLUSIVE` table lock, which does not conflict with Store
  writers, and row locks on the probe's own row only. It waits at most
  `lock_timeout` behind a `SHARE` or stronger lock (a non-concurrent index
  build, an `ALTER TABLE`), and then answers `:unavailable`. While it waits, a
  later `ACCESS EXCLUSIVE` request queues behind it, so it can delay writers
  by up to `lock_timeout`.
- **A read-only server.** On a replica it cannot write, so `probe: true` must
  run against the primary; on a replica it answers `:unavailable`.
- **Side effects.** Carbonite's `transactions` and `changes` sequences
  advance, so their ids gain gaps, and the tables gain dead tuples. With the
  "exactly two triggers" rule, no consumer trigger fires.

### 4. `secure/1` reinstalls the bodies

`secure/1` first runs `CREATE OR REPLACE` with this version's texts for five
functions:
- `elzoo_attribute()`;
- `capture_changes()`;
- `jsonb_redact_keys()`;
- `set_transaction_id()`;
- `elzoo_capture_on()`, created if missing, so an existing install gains it.

Then it applies the attributes and the revocations, as today. `CREATE OR
REPLACE` keeps the owner and the ACL. It is safe to run again.

`down/1` drops `elzoo_capture_on()` with the other Elzoo function. After a later `up/1`, the consumer grants `EXECUTE` on it again; `CREATE OR REPLACE` in `secure/1` keeps the grant.

### 5. What `verify/3` and `verify/4` cannot see, and who can cause it

The README "Boundary and limits" states these.

**Time of check against time of use.**
- `verify` reads, and in probe mode probes, once. A superuser, the audit owner
  or the Store-table owner can change any of the above after it returns, and
  change it back.
- An event trigger would see each change, but creating one needs a superuser
  (PostgreSQL), so it is outside this Piece.
- A check inside each bound write would narrow the window without a
  superuser, but it covers only writes made through a binding, not a change
  by an owner between two writes. It is not part of this task.

**Audit data other than the configuration row: the audit owner, a member of
it, or a superuser.**
- Existing `transactions` and `changes` rows can be edited or deleted. This
  is the disclosed "the audit owner can edit audit rows".
- Sequences can be reset, which makes the next capture fail, so it fails
  closed.

**Which optional columns are excluded.** `elzoo_capture_on()` accepts any
subset of the five columns the Piece lets the consumer exclude. `verify`
does not know which subset the consumer configured, so the audit owner can
widen it within the five (for example exclude `digest`) unseen. Passing the
expected list to `verify` would close this; this task does not add that
option.

**Who the role check covers.** It sees only the role that calls it. A host
that calls `verify` through a Repo other than the one the Store writes
through checks the wrong role. The README says to call it with the Store's
Repo.

**Why the application role cannot be the one.** The rules that the verifying
role is not a member of the audit owner, holds only `USAGE` and one
`EXECUTE` on the audit schema, does not own the Store table, and holds no
`TRIGGER` or `TRUNCATE` show this at the moment `verify` runs. This holds
when the application role is the verifying role.

**The disclosed bypasses stay:**
- `session_replication_role = replica` (a superuser);
- audit-owner edits of audit rows.

### README, `piece.json` and Changes

**README.**
- "Interface": `verify/3` (catalog only) and `verify/4` with `probe: true`,
  with what each proves and the probe's costs.
- "Needs":
  - call `verify` through the Repo the Store writes through, and the probe on
    the primary;
  - the audit owner is a role this Repo's role is not a member of;
  - the verifying role gets `USAGE` on the audit schema and `EXECUTE` on
    `<carbonite>.elzoo_capture_on()`, and nothing else there;
  - no `TRIGGER` or `TRUNCATE` on the Store tables.
- "Boundary and limits": section 5.
- "Privileged bypass":
  - the owner of the trigger functions can replace them or their helpers, add
    triggers or rules to the audit tables, or change Carbonite's `triggers`
    row;
  - the Store-table owner can recreate the triggers, or add triggers, rules
    or inheriting tables;
  - `verify` detects each of these at the moment it runs, except the edits
    of audit rows and the excluded-column subset named in section 5.

**`## Changes`.** One entry under the breaking-change rule of `AGENTS.md`
section 4, because an output changes.

`verify/4` is new. `verify/3` keeps its arity and stays read-only. A database
that verified `:ok` before can now be `{:error, :not_secured}`,
`:not_installed` or `:unavailable`. In particular:
- an install from before this version, until `secure/1` is run again, which
  creates `elzoo_capture_on()`;
- a verifying role without `USAGE` on the audit schema and `EXECUTE` on that
  function;
- a single-role install;
- objects owned by a superuser, or by more than one role;
- an application role that owns the Store table, or holds `TRIGGER` or
  `TRUNCATE` on it;
- changed bodies;
- extra or altered triggers, rules or child tables;
- a `triggers` row not in capture mode;
- `probe: true` against a read-only replica, or in a caller's transaction
  (raises).

How to move:
- create a dedicated non-superuser audit owner (README Needs);
- give it the audit schema, its tables and the functions (`ALTER … OWNER TO`,
  as a role allowed to);
- keep the Store tables owned by a role other than the application role, and
  revoke `TRIGGER` and `TRUNCATE` from the application role;
- run `secure/1` as the audit owner;
- after any `down/1` and `up/1`, grant the `EXECUTE` again;
- grant the application role `USAGE` on the audit schema and `EXECUTE` on
  `elzoo_capture_on()`;
- call `verify` with the application Repo.

Repairs:
- **Replaced bodies:** run `secure/1` again as the audit owner. It reinstalls
  this version's bodies and keeps the audit tables. Do not run `down/1` for
  this: it drops the audit history.
- **An altered trigger, rule, child table or extra trigger:** the Store-table
  owner removes the rule, child table or extra trigger, or drops the trigger
  and recreates it with the definition the README gives, which is the one
  `up/1` creates.
- **A `triggers` row not in capture mode:** the audit owner restores it with
  Carbonite's `put_trigger_config/4`.

**`piece.json`:** the `limits` line 23, the assumption claim (87) and the test
claim. The `entries` row in `docs/plans/release-plan.json` gets the new
`manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
index files.

Paths: `pieces/state/audit-log/**`, `test/wave6_count_and_see_test.exs` (the
`verify/3` call of step 6 only), its `entries` row, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

In `test/elzoo/audit_log_postgres_test.exs`, on the worker's own PostgreSQL.

- **Which role verifies.** Every `verify` call that expects `:ok` runs as the
  application role: an application Repo whose `after_connect` runs `SET ROLE`
  to `ELZOO_TEST_APP_ROLE`, the pattern of `domain/journal`'s test support.
  That role is granted:
  - `USAGE` on the Store schema and DML on its tables;
  - `USAGE` on the audit schema and `EXECUTE` on `elzoo_capture_on()`, and
    nothing else there.

  The test fails, and is never skipped, when the variable is unset.
- **Which role owns.** The fixture's audit owner stays the connected migration
  role, which owns the audit objects and the Store tables and is not a
  superuser in the hosted check.

Each group checks `verify/3`, and `verify/4` with `probe: true`, unless it
names one.

1. **`verify_ok_as_application_role`**: after `up/1`, `verify/3` and
   `verify/4` with `probe: true` are `:ok`, and afterwards the Store table
   holds no probe row. A test also pins:
   - that a fresh install's `prosrc` of the five functions equals the Piece's
     templates (the Carbonite pin check);
   - the `tgtype` values 31, 29 and 7;
   - the `triggers` row that `up/1` writes.
2. **`replaced_bodies_refused` (A)**: as the audit owner, `CREATE OR REPLACE`
   both definer functions with a body that returns `NEW`/`OLD`, keeping the
   attributes. Refused with `{:error, :not_secured}`, and an unbound append
   still commits (the state is real). The same for one function at a time,
   and for a body that differs by one character.
3. **`functions_owned_by_verifying_role_refused` (B)**: `ALTER FUNCTION … OWNER
   TO <application role>` (with `GRANT CREATE ON SCHEMA` to it). Refused,
   before and after that role replaces the bodies. The same for
   `jsonb_redact_keys(jsonb, character varying[])` alone, handed to the
   application role and replaced by it while the two definers stay intact:
   refused before and after the replacement.
4. **`single_role_install_refused`**: `verify/3` called as the audit owner
   itself (the migration role) is `{:error, :not_secured}`.
5. **`mixed_owner_refused`**: `ALTER TABLE <carbonite>.changes OWNER TO
   <application role>` (with `GRANT CREATE ON SCHEMA` to it) is
   `{:error, :not_secured}`. Where the test role may create roles, also one
   function owned by a third non-superuser role (otherwise `IO.puts` "NOT
   EXERCISED" for that part). `elzoo_capture_on()` alone owned by the application role (after `GRANT CREATE ON SCHEMA`) gives `{:error, :not_secured}`.

   The superuser-owner rule cannot be exercised where the test role is not a
   superuser (the hosted check, worker services). The test prints
   `NOT EXERCISED` for it, as T9 does, and the pull request records it under
   `Limits:`.
6. **`trigger_calls_other_function_refused` (D2)**: both triggers recreated
   with their names, timing and events, calling another function, give
   `{:error, :not_installed}`. With the catalog rules removed, the probe alone
   gives `:not_secured`.
7. **`trigger_states`**: `DISABLE`, `ENABLE ALWAYS` and `ENABLE REPLICA` each
   give `{:error, :trigger_disabled}`; `ENABLE` gives `:ok`. This pins today's
   behaviour.
   - 7a. **`trigger_condition_refused` (P2, P3)**: both triggers recreated with
     `WHEN (false)` give `{:error, :not_installed}`, and an unbound append
     still commits. The same with `UPDATE OF kind`, where an `UPDATE` of
     `payload` commits with no change row.
   - 7b. **`inheriting_table_refused` (P4)**: `CREATE TABLE <store>.shadow ()
     INHERITS (<store>.elzoo_log_records)` and an `ON INSERT … DO INSTEAD`
     rule into it give `{:error, :not_installed}`. The same for the rule alone
     and for the child alone.
   - 7c. **`audit_path_refused` (P6, P7)**: a `BEFORE INSERT` trigger on
     `changes` that returns NULL, a rule on `changes`, and a replaced
     `jsonb_redact_keys` each give `{:error, :not_secured}`.
   - 7d. **`store_table_owned_by_verifying_role_refused`**: `ALTER TABLE
     <store>.elzoo_log_records OWNER TO <application role>` (with
     `GRANT CREATE ON SCHEMA` to it) gives `{:error, :not_secured}`.
   - 7e. **`probe_refusals` (refusal by effect)**: with `probe: true` and the
     catalog rules temporarily bypassed by a test-only option (`@doc false`),
     each of these gives `{:error, :not_secured}`:
     - P2;
     - P3, where the per-column `UPDATE` of `payload` is accepted;
     - P4, where the covered insert is not in the table itself;
     - a `BEFORE INSERT` trigger on `elzoo_log_records` that returns NULL.

     Also:
     - a server in `default_transaction_read_only = on` gives `:unavailable`;
     - `verify/4` with `probe: true` inside `Repo.transaction/1` raises
       `ArgumentError`;
     - a `CHECK (stream NOT LIKE 'elzoo-verify-probe-%')` added to the table
       gives `{:error, :unavailable}`, not `:ok` and not `:not_secured`;
     - a probe step held behind `LOCK TABLE … IN SHARE MODE` in another
       session gives `{:error, :unavailable}` within 3 s;
     - after any probe, no probe row is left and the audit `transactions`
       count is unchanged.
   - 7f. **`capture_configuration_refused` (P8)**: as the audit owner, each of
     these is `{:error, :not_secured}` in both modes, while a bound append
     commits with no change row in the first:
     - `UPDATE <carbonite>.triggers SET mode = 'ignore'`;
     - a changed primary key;
     - `filtered_columns` set;
     - the row deleted;
     - a second row added.

     So is:
     - a replaced `elzoo_capture_on()` body;
     - the application role without `USAGE` on the audit schema;
     - a decoy `triggers` row for another prefix, the real row set to `ignore`, `ENABLE` and `FORCE ROW LEVEL SECURITY` on `triggers` and a policy `USING ((pg_trigger_depth() = 0) = (table_prefix = '<decoy>'))`. `elzoo_capture_on()` alone still returns true (the state is real), and a bound append commits with no change row. `verify` gives `{:error, :not_secured}`. The same for `ENABLE ROW LEVEL SECURITY` with a permissive policy on `changes`.
   - 7g. **`extra_trigger_refused` (N1)**: a `BEFORE INSERT` trigger `a_forge`
     on `elzoo_log_records` that sets a covering attribution for rows whose
     stream does not start with the probe's prefix gives
     `{:error, :not_installed}`, and a real unbound append then commits with
     actor `forged` (the state is real). The same for an `AFTER` trigger that
     does nothing.
   - 7h. **`trigger_privilege_refused` (N2)**: `GRANT TRIGGER ON
     <store>.elzoo_log_records TO <application role>` gives
     `{:error, :not_secured}`; the same for `TRUNCATE`.
   - 7i. **`trigger_shape_refused`**: the attribution trigger recreated with
     its name and function but `BEFORE INSERT` only (`tgtype` 7) gives
     `{:error, :not_installed}`. So does Carbonite's capture trigger recreated
     with its name and function as `AFTER INSERT` only. So does Carbonite's
     `set_transaction_id_trigger` recreated with `WHEN (false)`, and dropped.
   - 7j. **`function_settings_refused`**: `ALTER FUNCTION
     <carbonite>.elzoo_attribute() SET work_mem = '1MB'` (a second `proconfig`
     element) gives `{:error, :not_secured}`. The same `SET work_mem` on `elzoo_capture_on()`, and `elzoo_capture_on()` made `SECURITY INVOKER`, each give `{:error, :not_secured}`.
   - 7k. **`audit_schema_privilege_refused`**: `GRANT CREATE ON SCHEMA
     <carbonite>` to the application role gives `{:error, :not_secured}`. So
     do `GRANT SELECT ON <carbonite>.changes` and `GRANT EXECUTE ON FUNCTION
     <carbonite>.jsonb_redact_keys(…)` to it.
   - 7l. **`set_transaction_id_body_refused`**: `set_transaction_id()` replaced
     by a body that differs by one character gives `{:error, :not_secured}`;
     `secure/1` restores `:ok`.
   - 7m. **`shadowed_catalog_refused`**: the application role gets `CREATE` on a schema `<shadow>` (and, for state B, the handover of group 3). It creates `<shadow>.pg_proc`, a view over `pg_catalog.pg_proc` that returns the installed bodies for every function, and `<shadow>.pg_has_role(name, oid, text)` returning false. The application Repo connects with `search_path = <shadow>, pg_catalog`. With the bodies replaced as in group 3, `verify/3` is `{:error, :not_secured}`.
   - 7n. **`read_only_default`**: `verify/3` is `:ok` inside a `SET TRANSACTION READ ONLY` transaction of the caller and under `default_transaction_read_only = on`. Afterwards the caller's `search_path` and `quote_all_identifiers` read what they read before, and no row was written. (`pg_stat_xact_user_tables` for the audit and Store tables shows no insert, update or delete in the transaction.)
8. **`restored_install_verifies`**: after group 2, `secure/1` gives `:ok`.
   - 8a. **`secure_reinstalls_bodies`**: after group 2, and after a replaced
     `jsonb_redact_keys`, `set_transaction_id()` and `elzoo_capture_on()`,
     `secure/1` run as a migration gives `:ok` as the application role, and
     the earlier audit rows are still there.
   - 8b. **`secure_creates_capture_function`**: on an install without `elzoo_capture_on()` (dropped), with and without the audit-schema `USAGE`, `verify/3` is `{:error, :not_secured}`, never `:unavailable`; `secure/1`
     creates it, and `verify/3` is `:ok` once the grant is given.
9. Every existing test of the Piece passes, with its `verify/3` calls moved to
   the application role: `mix test pieces/state/audit-log/test` exits 0.
   `test/wave6_count_and_see_test.exs` step 6 passes with `verify/3` called
   through `AppRepo`, after the fixture grants `AppRepo`'s role the
   audit-schema `USAGE` and the one `EXECUTE`.
10. Negative controls, temporary edits that are reverted, each recorded:
    - drop the body comparison: groups 2 and 7c (the replaced
      `jsonb_redact_keys`) give `:ok`;
    - drop the owner-membership check together with the same-owner, audit-schema privilege and Store-table
      rules: groups 3 (the `jsonb_redact_keys` handover before its replacement included) give `verify/3` `:ok`;
      the owner-membership check alone is not the only rule in reach of groups 3 and 4 (an owner holds its
      objects' privileges), so dropping it alone leaves them refused, which the pull request records;
    - drop the same-owner check together with the owner-membership and audit-schema privilege rules: the
      `changes` case of group 5 gives `verify/3` `:ok` (an object handed to the application role is also its
      own object, so the same-owner check alone is not the only rule in reach; the pull request records the
      single-rule result);
    - drop the `tgfoid` comparison and the probe: group 6 gives `:ok`;
    - drop the `tgqual`/`tgattr` comparison and the probe: group 7a gives
      `:ok`;
    - drop the inheritance and rule check and the probe: group 7b gives `:ok`;
    - drop the audit-table trigger and rule check: group 7c gives `:ok`;
    - drop the table-owner membership check together with the `TRIGGER`/`TRUNCATE` check: group 7d gives `:ok`
      (the owner holds both privileges, so the membership check alone is not the only rule in reach; the pull
      request records the single-rule result). The state that the table-owner membership check alone refuses is
      a Store-table owner role that the application role is a member of `WITH INHERIT FALSE, SET FALSE`: there
      `TRIGGER` and `TRUNCATE` are both false. Building it needs a role that may grant that membership, so the
      tests cannot build it; the pull request records it as the reviewer's control, run with the database
      superuser, refused at the head and `:ok` with the check removed;
    - make each probe step accept any outcome: group 7e gives `:ok`;
    - drop the `elzoo_capture_on()` call: the five `triggers`-row cases of 7f give `:ok` (the replaced-body case stays refused by the body rule);
    - drop the row-security rule: the row-security case of 7f gives `:ok`;
    - run `verify`'s statements without the pinned `search_path`: group 7m gives `:ok`;
    - leave out the final rollback: group 7n finds the caller's `search_path` changed.
    - drop the "exactly two triggers" rule: group 7g gives `:ok` (the probe
      alone also gives `:ok`, because the trigger spares it);
    - drop the `TRIGGER`/`TRUNCATE` privilege check: group 7h gives `:ok`;
    - drop the `tgtype` comparison and the probe: group 7i gives `:ok`;
    - accept extra `proconfig` elements: group 7j gives `:ok`;
    - drop the audit-schema privilege check: group 7k gives `:ok`;
    - drop `set_transaction_id()` from the body comparison: group 7l gives
      `:ok`.
11. `mix check --affected origin/main` and `git diff --check` exit 0 (a root
    test changes, so the small gate does not apply), the hosted full check is
    green on the exact head, and the full review is done by a reviewer of
    another model family (a security check).
