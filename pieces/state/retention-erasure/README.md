# state/retention-erasure

A per-subject personal-data vault in PostgreSQL whose erasure makes the subject's data
unreadable (ELZ-279, [issue #643](https://github.com/balungpisah/elzoo/issues/643)). Personal
data lives in the vault, sealed under one key per subject; command, event and audit logs carry
only the vault's opaque references. Erasing a subject destroys its key and its entries in one
transaction, so a copy of an envelope taken earlier (an export, a cache or a row restored from
backup) has no key in the vault.

One Adapter over a consumer-owned Ecto Repo, in plain Elixir: no Ash, no Oban job and no
process. The Piece never reads, deletes or rewrites a row of `elzoo_log_records`, so
`assembly/checked-command` recovery and `state/audit-log` history stay intact; the root
acceptance test (ELZ-286) exercises that composition, and this Piece's tests do not use the Store.

## Copy and providers

`mix elzoo.take state/retention-erasure --to <consumer>` copies this Piece with
`integration/encryption` (every seal and open), `integration/secrets`
(`%Elzoo.Secrets.Credential{}` for the KEK), and `state/tenant-isolation` (forced
row-level security and scoped transactions for `scoped_vault/1`). Add `:crypto` to
`extra_applications`. Providers: `ecto_sql` and `postgrex`, `elixir` and
`otp` (`:crypto.strong_rand_bytes/1`). Source is Apache-2.0; see
[consuming](../../../docs/consuming.md). Grounding per claim is in [piece.json](piece.json).

## Tables

The Piece supports two mutually exclusive table layouts in an existing schema `prefix`. `prefix`
follows the `state/tenant-isolation` identifier rule `^[a-z_][a-z0-9_]{0,62}$` and is quoted;
anything else raises `ArgumentError` with the fixed message
`"invalid retention erasure prefix or options"` before any DDL or query runs. Nothing is
reversible by the Piece; a `down/0` is the consumer's.

### Legacy unscoped tables (`Migration.install/1`)

`Elzoo.RetentionErasure.Migration.install(prefix)`, called from the `up/0` of a consumer Ecto
migration, creates in `prefix`:

- `elzoo_vault_subjects`: `subject text PRIMARY KEY`, `state text NOT NULL CHECK (state IN
  ('active','erased'))`, `erased_at bigint` (Unix seconds from the database clock);
- `elzoo_vault_keys`: `subject` referencing the subjects table, `version bigint`,
  `wrapped bytea NOT NULL`, `PRIMARY KEY (subject, version)`;
- `elzoo_vault_entries`: `ref text PRIMARY KEY`, `subject` referencing the subjects table,
  `key_version bigint NOT NULL`, composite foreign key `(subject, key_version)` referencing
  `elzoo_vault_keys(subject, version) ON DELETE CASCADE`, `envelope bytea NOT NULL`, with an
  index on `subject`.

### Format-2 tenant-scoped tables (`Migration.install_scoped/1` and `Migration.verify_scoped/2`)

`Elzoo.RetentionErasure.Migration.install_scoped(prefix)`, called from `up/0` as the table
owner, first checks `pg_catalog.to_regclass/1` for `elzoo_vault_subjects`, `elzoo_vault_keys`,
and `elzoo_vault_entries` in `prefix` and **fails closed** (raising a PostgreSQL exception
before installing functions or creating tables) if any of those three tables already exist in
`prefix`. It then installs `Elzoo.TenantIsolation.Migration.install(prefix)` (idempotent
`CREATE OR REPLACE FUNCTION` for `elzoo_tenant_id()` and `elzoo_space_ids()`), creates:

- `elzoo_vault_subjects`: `tenant text NOT NULL`, `subject text NOT NULL`, `state text NOT NULL
  CHECK (state IN ('active','erased'))`, `erased_at bigint`, `PRIMARY KEY (tenant, subject)`;
- `elzoo_vault_keys`: `tenant text NOT NULL`, `subject text NOT NULL`, `version bigint NOT NULL`,
  `wrapped bytea NOT NULL`, `PRIMARY KEY (tenant, subject, version)`, foreign key
  `(tenant, subject)` referencing `elzoo_vault_subjects (tenant, subject)`;
- `elzoo_vault_entries`: `tenant text NOT NULL`, `ref text NOT NULL`, `subject text NOT NULL`,
  `key_version bigint NOT NULL`, `envelope bytea NOT NULL`, `PRIMARY KEY (tenant, ref)`,
  foreign key `(tenant, subject)` referencing `elzoo_vault_subjects (tenant, subject)`,
  composite foreign key `(tenant, subject, key_version)` referencing
  `elzoo_vault_keys (tenant, subject, version) ON DELETE CASCADE`, with an index
  `elzoo_vault_entries_tenant_subject` on `(tenant, subject)`;

and protects all three tables via `Elzoo.TenantIsolation.Migration.protect({prefix, table},
prefix: prefix, tenant_column: "tenant", space_column: nil)` (enabling and forcing restrictive
`elzoo_tenant_floor` RLS).

Least-privilege runtime grants for a non-owner, non-`BYPASSRLS` application role:

```sql
GRANT USAGE ON SCHEMA "<prefix>" TO "<app_role>";
GRANT SELECT, INSERT, UPDATE ON "<prefix>".elzoo_vault_subjects TO "<app_role>";
GRANT SELECT, INSERT, DELETE ON "<prefix>".elzoo_vault_keys, "<prefix>".elzoo_vault_entries TO "<app_role>";
```

At startup, call `Elzoo.RetentionErasure.Migration.verify_scoped(repo, prefix)` on the
application Repo. It runs `Elzoo.TenantIsolation.verify/3` across all three tables in `prefix`
and verifies that each table retains the permissive `elzoo_tenant_allow` (`FOR ALL TO PUBLIC
USING (true) WITH CHECK (true)`) policy so key and entry deletion cannot be silently hidden by
a narrowed permissive policy. Catalog inspection executes inside a rolled-back read-only
transaction (or savepoint when already in a caller transaction, safe inside `SET TRANSACTION
READ ONLY`) with `search_path = pg_catalog, pg_temp` and `quote_all_identifiers = 'off'` pinned locally.
Returns `:ok` or `{:error, :unavailable | :bypass_role | :not_enabled | :not_forced |
:floor_missing | :floor_changed}` (raising the fixed `ArgumentError` on an invalid `repo` or
`prefix`).

## API

Both constructors take exact keys `repo:` (a module atom other than `nil`, `true` and
`false`), `prefix:` and `kek:` (an arity-1 Need called as `kek.(:current)` or
`kek.(version)`) and return an opaque vault whose `Inspect` is
`#Elzoo.RetentionErasure<redacted>`, or raise the fixed `ArgumentError`:

- `Elzoo.RetentionErasure.vault(repo: repo, prefix: prefix, kek: kek)` constructs a **legacy
  unscoped** handle for `put/3`, `fetch/2`, `erase/2`, `status/2`.
- `Elzoo.RetentionErasure.scoped_vault(repo: repo, prefix: prefix, kek: kek)` constructs a
  **Format-2 tenant-scoped** handle for `put/4`, `fetch/3`, `erase/3`, `status/3`.

Handles are strictly mode-bound: calling scoped operations on a `vault/1` handle or legacy
operations on a `scoped_vault/1` handle returns `{:error, :malformed}` before any transaction
check, query, or KEK Need call.

`kek` returns `{:ok, credential}` with a 32-byte value whose `version` is the current or the
requested one, or `{:error, _}`; a destroyed version must answer `{:error, :not_found}`.

```elixir
kek = fn version ->
  case MyApp.Kms.vault_kek(version) do
    {:ok, bytes, v} -> {:ok, %Elzoo.Secrets.Credential{value: bytes, version: v, expires_at_unix_ms: 0}}
    :destroyed -> {:error, :not_found}
    _ -> {:error, :unavailable}
  end
end

# Legacy unscoped mode
vault = Elzoo.RetentionErasure.vault(repo: MyApp.Repo, prefix: "vault", kek: kek)
{:ok, ref} = Elzoo.RetentionErasure.put(vault, "principal:42", "+62 812 3456 7890")

# Format-2 tenant-scoped mode (non-owner, non-BYPASSRLS Repo)
:ok = Elzoo.RetentionErasure.Migration.verify_scoped(MyApp.AppRepo, "public")
scoped = Elzoo.RetentionErasure.scoped_vault(repo: MyApp.AppRepo, prefix: "public", kek: kek)
{:ok, scoped_ref} = Elzoo.RetentionErasure.put(scoped, "tenant:t1", "principal:42", "+62 812 3456 7890")
```

`MyApp.Kms` is consumer-owned.

### Legacy unscoped operations

- `put(vault, subject, plaintext)` returns `{:ok, ref}` or
  `{:error, :malformed | :in_transaction | :unavailable | :erased}`. `ref` is `"v1_"` and 22
  base64url characters of 16 random bytes (the `integration/pii-redaction` reference rule). In
  one `READ COMMITTED` transaction it inserts the subject as `active` if absent, locks the subject
  row `FOR UPDATE` and gives `:erased` for an erased subject, takes the newest key version (or
  makes version 1 from 32 random bytes, sealed under the current KEK; two concurrent first puts
  store one version 1 by `ON CONFLICT DO NOTHING` and a re-read), and inserts the entry sealed
  under key ID `subject` with `aad` equal to `ref`. Any non-`READ COMMITTED` session, KEK, or seal
  failure rolls back and is `:unavailable`.
- `fetch(vault, ref)` returns `{:ok, plaintext}` or
  `{:error, :malformed | :in_transaction | :not_found | :unavailable | :invalid}`. It reads the
  entry and its stored key version in one statement and opens it with `Elzoo.Encryption.open/3`
  and a keys Need that unwraps that subject's key version through the KEK. A missing entry,
  which includes every entry of an erased subject, is `:not_found`; `:invalid` from Encryption
  stays `:invalid`; anything else is `:unavailable`.
- `erase(vault, subject)` returns `:ok` or `{:error, :malformed | :in_transaction |
  :unavailable}`. In one `READ COMMITTED` transaction it upserts the subject as `erased` (taking
  the row lock that conflicts with `put`'s `FOR UPDATE`; the first `erased_at` is kept) and
  deletes the subject's entry and key rows. An absent or already erased subject is `:ok`, and it
  stays erased: a later `put` is `:erased` and creates no key.
- `status(vault, subject)` returns `{:ok, :absent | :active | :erased}` or
  `{:error, :malformed | :in_transaction | :unavailable}`.

### Format-2 tenant-scoped operations

Every scoped operation executes inside a single `Elzoo.TenantIsolation.transact(repo, %{tenant:
tenant}, ...)` transaction (no nested `repo.transact/2`), honors Ecto dynamic repos via
`get_dynamic_repo/0`, operates over forced-RLS tables, and explicitly filters, joins, and locks
on `(tenant, ...)`:

- `put(scoped, tenant, subject, plaintext)` returns `{:ok, ref}` (same `"v1_"` ref format) or
  `{:error, :malformed | :in_transaction | :unavailable | :erased}`. Enforces `READ COMMITTED`,
  locks `(tenant, subject)` `FOR UPDATE`, refuses erased subjects with 0 KEK calls, and seals
  both subject key and entry with Format-2 tenant-bound AADs.
- `fetch(scoped, tenant, ref)` returns `{:ok, plaintext}` or
  `{:error, :malformed | :in_transaction | :not_found | :unavailable | :invalid}`. Reads the
  entry and wrapped key in one statement inside `TenantIsolation.transact/3`, releases the
  database connection, and opens the envelope using Format-2 AADs.
- `erase(scoped, tenant, subject)` returns `:ok` or
  `{:error, :malformed | :in_transaction | :unavailable}`. Enforces `READ COMMITTED`, upserts
  `(tenant, subject)` as `erased` (preserving the first `erased_at`), deletes that tenant
  subject's entries and keys, and fails closed (rolling back as `:unavailable`) if any visible
  entry or wrapped key remains after `DELETE`.
- `status(scoped, tenant, subject)` returns `{:ok, :absent | :active | :erased}` or
  `{:error, :malformed | :in_transaction | :unavailable}`.

Order of refusals: handle mode and input shape (`:malformed`), then `repo.in_transaction?()`
(`:in_transaction`), both before any query or Need call, so the Piece keeps its own lock order.
The handle is part of the shape: every call checks its repo and prefix again against the
constructors' rules, so a handle that `vault/1` or `scoped_vault/1` did not build (for example a
struct updated with another prefix) is `:malformed` and its prefix never reaches SQL.
Both `tenant` and `subject` follow the `domain/principal` / `state/tenant-isolation` /
`integration/encryption` text rule: 1..128 bytes of valid UTF-8 without a C0 or C1 control
character (U+0000–U+001F, U+007F–U+009F). `plaintext` is a binary of 0..65,536 bytes. A Repo,
database or driver failure is `:unavailable`; nothing raised reaches the caller.

## Storage format

### Format-1 (legacy `vault/1`)

- Entry envelope: `Elzoo.Encryption.seal(plaintext, ref, subject, subject_key)`, so the header
  names the subject and key version and the `aad` binds the ref. An envelope moved to another
  ref is `:invalid`; one moved to another subject's ref names the wrong key and is
  `:unavailable`.
- Wrapped key: `Elzoo.Encryption.seal(key, <<version::64, subject::binary>>,
  "elzoo-vault-kek", kek_credential)`. A wrapped key moved to another subject or version fails
  its `aad` and is `:unavailable`; it never opens another subject's plaintext.

### Format-2 (tenant-scoped `scoped_vault/1`)

- Entry envelope: `Elzoo.Encryption.seal(plaintext, <<"elzoo.vault.entry.v2", 0,
  byte_size(tenant)::16, tenant::binary, ref::binary>>, subject, subject_key)`. Moving an
  envelope across tenants fails AEAD authentication (`:invalid`) even if the destination tenant
  has the exact same `subject`, `ref`, and 32-byte subject key.
- Wrapped key: `Elzoo.Encryption.seal(key, <<"elzoo.vault.key.v2", 0, byte_size(tenant)::16,
  tenant::binary, version::64, subject::binary>>, "elzoo-vault-kek", kek_credential)`. Moving a
  wrapped key across tenants, subjects, or versions fails AEAD authentication (`:unavailable`).
- Length-prefixing `tenant` with `byte_size(tenant)::16` prevents boundary-shift collisions
  between `(tenant, subject)` or `(tenant, ref)` pairs (such as `"ab"+"cd"` vs `"a"+"bcd"`).

## Limits

- Dead tuples, WAL and backups keep wrapped keys until the database reclaims them. A restored
  backup can open old envelopes only while its KEK version still exists (a wrapped key's key ID
  is `"elzoo-vault-kek"`, not the subject).
- Destroying a KEK version also makes live data unreadable. A subject key is wrapped once,
  under the KEK version current at the subject's first `put`, and is never re-wrapped, so every
  live subject first stored under a destroyed version answers `:unavailable` from `fetch` and
  `put` from then on (the scoped KEK rotation test shows it for `fetch`). The end of a backup
  retention period does not make the destruction safe. The Piece provides no re-wrap, no
  inventory of which KEK version wraps which key, and no tested way to move a live subject to
  another version; a `scoped_vault/1` query sees only its own tenant's keys, so an empty result
  does not show that a version is unused. Before destroying a version, the host must: rotate
  and drain old writers first. Inventory every vault and tenant sharing the KEK with complete
  visibility. Stop on unreadable headers. Freeze writes and erasure during migration, verify
  every replacement and durably redirect references before erasing. Keep the key if immutable
  references still require the original data. Recheck globally before destruction and account
  for required restores.
- No subject-key rotation (one key version should seal fewer than 2^32 envelopes, as
  `integration/encryption` states), no KEK re-wrap, no artifact or object tombstones, no
  retention schedule, and no migration or reseal path from legacy unscoped rows to scoped
  tables. Legacy `vault/1` tables have no tenant column or row-level security; `scoped_vault/1`
  enforces single-level tenant RLS (`space_column: nil`) and has no space column.
- The Piece emits no telemetry and no log; errors are fixed atoms that never echo a tenant,
  subject, plaintext, key or envelope. All vault queries and legacy `vault/1` transactions
  (`BEGIN`, `COMMIT`, `ROLLBACK`) pass `log: false`. Scoped `scoped_vault/1` operations run
  inside `Elzoo.TenantIsolation.transact/3`, whose `set_config` queries pass `log: false` while
  its `BEGIN`/`COMMIT`/`ROLLBACK` transaction boundaries follow the consumer Repo's log level.
  In both modes, `log: false` silences only the Logger: the consumer Repo's query telemetry
  event receives tenants, subjects, refs, envelopes and wrapped keys as parameters.
- `:unavailable` can be an unknown outcome: a connection lost during `COMMIT` may have
  committed. `erase` is idempotent, so retry it until `:ok`. A `put` may have stored an entry
  whose ref the caller never received; it stays sealed until the subject is erased.
- The KEK Need runs synchronously inside `put/3` and `put/4`'s transaction while the subject row
  is locked (`fetch/3` releases its transaction before unwrapping); the host bounds it. No memory
  erasure of keys or plaintext.

Telemetry, Config and Control are `not_applicable`: no events, fixed bounds, the Repo, prefix
and KEK Need are vault operands, and there is no process.

## Evidence

[test/elzoo/retention_erasure_test.exs](test/elzoo/retention_erasure_test.exs) (legacy unscoped
mode) and [test/elzoo/retention_erasure_scoped_test.exs](test/elzoo/retention_erasure_scoped_test.exs)
(Format-2 tenant-scoped mode) run on the worker's own disposable PostgreSQL database
(`ELZOO_TEST_DATABASE_URL`, plus `ELZOO_TEST_APP_ROLE` for scoped non-owner non-`BYPASSRLS`
role verification) behind fail-closed target guards, in random schemas dropped afterwards:

### Legacy unscoped suite (`retention_erasure_test.exs`)

1. Round trip of 0-, 1- and 65,536-byte plaintexts for 1- and 128-byte subjects and two
   subjects; many entries share key version 1; the raw `envelope` and `wrapped` columns hold no
   plaintext, subject key or KEK bytes.
2. Erasure: every ref of A `:not_found`, B still opens, `status` `:erased`, a later put
   `:erased` with no key and no Need call; a pre-erase envelope copy opened over the current
   key rows gives `:no_key`; the limit case: the copied wrapped key unwraps under KEK version 1
   until the test's KEK Need answers `{:error, :not_found}`, then `:no_key`; erase of an absent
   subject blocks a later put.
3. Swaps by direct SQL: envelope to another ref, to another subject, wrapped key to another
   subject and to another version: `:invalid` or `:unavailable`, never another plaintext.
4. Barrier-controlled races: two first puts of one new subject (one waiting on the other's
   subject row, and both serialized under `FOR UPDATE`) store one key row; a put holding
   `FOR UPDATE` makes the erase wait (observed in `pg_stat_activity`), so the put commits first
   and its entry is gone; an erase stopped after its upsert, for an existing and for an absent
   subject, makes the waiting put `:erased`; 30 free races leave no key or entry.
5. KEK Need: raise, throw, exit, `{:error, :not_found}`, `{:ok, "raw"}`, a 31-byte value and a
   wrong version each `:unavailable` with no row written; counted calls, none for `:malformed`
   or `:in_transaction`.
6. Shape and bounds: subjects of 0 and 129 bytes, invalid UTF-8, NUL, DEL, U+001F and U+0085;
   a 65,537-byte plaintext; malformed refs, all before any query (on a Repo that was never
   started); a vault whose prefix (the bare name, an injected tail, other values) or repo
   (`nil`, `true`, `false`, a string) was replaced after `vault/1` is `:malformed` for all
   four calls with no query and no Need call; every call inside `repo.transact/2`; an
   unreachable Repo; bad prefixes and options, `repo: nil`, `true` and `false` included.
7. Secrecy: no plaintext, subject, subject key or KEK byte in results, raised messages,
   `Inspect` or a debug-level logging Repo's captured log, which also holds no vault table name
   and no `BEGIN`, `COMMIT` or `ROLLBACK` of the Piece.
8. Isolation and composite FK invariants: `REPEATABLE READ` refuses `put/3` and `erase/2` with
   `:unavailable`; composite FK rejects orphan entries and cascades key deletion.

### Format-2 tenant-scoped suite (`retention_erasure_scoped_test.exs`)

1. Non-`BYPASSRLS` role verification (`AppRepo` role guard + `Migration.verify_scoped/2`) and
   round trip across 0..65,536-byte plaintexts and 1..128-byte UTF-8 tenants and subjects,
   verifying Format-1 AAD rejection on Format-2 ciphertexts.
2. Cross-tenant RLS isolation and erasure isolation: Tenant B cannot read, inspect, or erase
   Tenant A; raw `AppRepo` `SELECT` outside `TenantIsolation.transact/3` sees 0 rows on all
   three tables; cross-tenant writes and `SET LOCAL row_security = off` fail; identical subjects
   across tenants receive distinct keys and independent erasures.
3. Format-2 cryptographic binding beyond RLS: cross-tenant entry envelope swap fails `:invalid`
   even when the destination tenant holds the identical 32-byte subject key, `subject`, and
   `ref` (with positive control proving the same key opens under the destination tenant's AAD);
   cross-tenant wrapped-key swap fails `:unavailable`; length-prefix non-ambiguity (`"ab"+"cd"`
   vs `"a"+"bcd"`); same-tenant swaps, tampered ciphertext, and composite FK cascade.
4. `Migration.install_scoped/1` fail-closed `to_regclass` guard: refuses legacy installs, single
   pre-existing tables (`subjects`, `keys`, or `entries` alone with zero partial objects left),
   and repeated `install_scoped/1`, while succeeding when `TenantIsolation.Migration.install/1`
   already ran in `prefix`.
5. `Migration.verify_scoped/2` positive and negative controls independently on every one of the
   three tables (`NO FORCE` -> `:not_forced`, `DISABLE RLS` -> `:not_enabled`, dropped floor ->
   `:floor_missing`, tampered floor -> `:floor_changed`, dropped or narrowed
   `elzoo_tenant_allow` -> `:floor_changed`), `erase/3` rollback when a narrowed permissive
   policy hides rows from `DELETE`, Ecto dynamic Repo routing (`get_dynamic_repo/0`) across
   `verify_scoped/2` and all four scoped ops, immunity to hostile `search_path` `=` operator
   shadowing (both true-returning and raising) and `quote_all_identifiers = 'on'` while
   preserving caller settings, open `SET TRANSACTION READ ONLY` caller-transaction savepoint
   preservation and error recovery (`AppRepo` and `DynamicAppRepo`), tampered `elzoo_tenant_id()`
   reader (`:floor_changed`), superuser `:bypass_role`, missing schema `USAGE` / unstarted /
   unreachable Repo (`:unavailable`), and invalid arguments (`ArgumentError`).
6. Cross-mode refusal (`vault/1` vs `scoped_vault/1` -> `:malformed` before `in_transaction?()`
   or KEK calls), malformed `tenant` / `subject` / `plaintext` / `ref`, `scoped_vault/1`
   option validation, and a scoped vault whose prefix or repo was replaced after
   `scoped_vault/1` (`:malformed` for all four calls with no query and no Need call).
7. Caller-owned `AppRepo.transaction` refusal (`:in_transaction`), `REPEATABLE READ` refusal on
   `put/4` and `erase/3` while `fetch/3` and `status/3` succeed, KEK rotation (`v1` -> `v2`) and
   KEK faults, `Inspect` redaction, and `AppLogRepo` debug-log secrecy (zero tenant, subject,
   plaintext, ref, KEK, `set_config`, or `elzoo_vault` table names logged).
8. Barrier-controlled concurrent `put/4` and `erase/3` races on PostgreSQL with lock waits
   observed in `pg_stat_activity`, cross-tenant lock non-interference on identical subjects, and
   20 free races leaving 0 keys and 0 entries.

Finite scenarios, not proofs; row locks, `ON CONFLICT`, forced RLS, and transactions are
PostgreSQL's, AES-GCM is OTP's via `integration/encryption`. No Cure law is selected.

## Changes

- **2026-12-14 (breaking):** `Migration.verify_scoped/2` now traverses `pg_inherits`
  child tables/partitions for all three vault tables, requires `elzoo_tenant_allow`
  (`FOR ALL TO PUBLIC USING (true) WITH CHECK (true)`) on every relation in the
  hierarchy, and refuses any extra `RESTRICTIVE` RLS policy beyond
  `elzoo_tenant_floor` with `{:error, :floor_changed}` (an extra `RESTRICTIVE`
  policy could silently hide vault keys or entries from `erase/3` while still
  returning `:ok`). **To move:** remove any extra `RESTRICTIVE` policies from vault
  tables and install `elzoo_tenant_allow` on any inherited child tables or partitions.

- **2026-12-13 (breaking):** every call checks the handle's repo and prefix again, as
  `domain/metering` and `domain/quota` do, because the prefix is interpolated into SQL. A
  handle that `vault/1` or `scoped_vault/1` did not build, with a prefix other than the quoted
  schema they make or a repo of `nil`, `true`, `false` or a non-atom, is now
  `{:error, :malformed}` before any query or Need call (before, its prefix reached the SQL text,
  or a bad repo was `:unavailable`). `vault/1` now raises the fixed `ArgumentError` for
  `repo: nil`, `true` or `false`, as `scoped_vault/1` already did. **To move:** build every
  vault with `vault/1` or `scoped_vault/1` from a Repo module and never update its fields.

- **2026-12-11 (additive):** Format-2 tenant-scoped RLS vault mode (Proposal Issue #1617):
  - Added `"state/tenant-isolation"` dependency in `piece.json`.
  - Added `Migration.install_scoped/1` (fail-closed `pg_catalog.to_regclass/1` collision guard
    across all three vault tables, `tenant text NOT NULL` + composite PKs/FKs, forced
    `elzoo_tenant_floor` RLS with `space_column: nil`) and `Migration.verify_scoped/2`.
  - Added `scoped_vault/1` and tenant-scoped `put/4`, `fetch/3`, `erase/3`, `status/3` running
    each operation inside a single `Elzoo.TenantIsolation.transact/3` transaction with Format-2
    length-prefixed tenant-bound AADs (`elzoo.vault.entry.v2` and `elzoo.vault.key.v2`), while
    preserving `"v1_"` refs and strict cross-mode `:malformed` refusal.
  - Legacy `Migration.install/1`, `vault/1`, `put/3`, `fetch/2`, `erase/2`, and `status/2`
    remain unchanged; no legacy-to-scoped reseal or migration path is provided.

- **2026-12-10 (breaking):** `READ COMMITTED` isolation enforcement, `FOR UPDATE` subject locking, and composite key foreign-key integrity:
  - `put/3` and `erase/2` now verify `transaction_isolation = 'read committed'` and fail closed with `{:error, :unavailable}` under higher isolation levels.
  - `put/3` locks `elzoo_vault_subjects` with `FOR UPDATE` instead of `FOR SHARE`, preventing concurrent lock-upgrade deadlocks with `erase/2` and serializing first subject-key creation.
  - `Migration.install/1` adds `FOREIGN KEY (subject, key_version) REFERENCES elzoo_vault_keys (subject, version) ON DELETE CASCADE` on `elzoo_vault_entries`. **To move:** add the composite FK on existing tables (after verifying no orphan entries exist) and ensure vault Repos use `READ COMMITTED`.

- ELZ-416 (2026-11-26): the server this Piece states and is tested on moves from
  PostgreSQL 16 to PostgreSQL 19; its tests now require a PostgreSQL 19 server.
  A host on an older server upgrades to PostgreSQL 19 before taking this
  revision. No code or API change: only the module documentation names the new
  server and the README names the current provider pins.
