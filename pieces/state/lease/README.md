# state/lease

Single-owner leases fenced by the record revision, over the ready Store
(`state/event-log`, `integration/sql`). A key is a Store stream; its lease is
recorded **in that same stream** as self-contained `:non_state_bearing`
records, so the stream's head revision is the one fence for lease records and
guarded state records. Decides which single owner may drive a durable Run or
job attempt for a bounded interval and lets a replacement take over after
expiry; it never decides whether a state write is valid (the revision does).

## Copy and providers

Select `state/lease` with `mix elzoo.take`; the dependency-closed copy is owned
by the consuming application, without `Elzoo.Application`. See
[consuming](../../../docs/consuming.md). Piece dependencies: `state/event-log`,
`integration/sql`. Providers: `cure`, `jason`, `ecto_sql`, `postgrex`,
`elixir`, `otp`; exact versions, source lists and claim-level grounding are in
[piece.json](piece.json). Cure is a build-time compiler; the compiled tables
run without `Cure.Compiler`.

## Use

```elixir
# the consumer's fold carries the lease kinds; schema_version 1 stays in versions
fold = %{fold | kinds: Map.merge(fold.kinds, Elzoo.Lease.kinds())}

{:ok, lease} = Elzoo.Lease.new(store: store, clock: :store)   # fold and limits are the Store term's own
# PostgreSQL Store: clock: :store (clock_timestamp() of the Store's own Repo, sampled under the head lock)
# Memory double:    clock: {:manual, pid} from Elzoo.Lease.Clock.manual/1

{:held, held0} = Elzoo.Lease.claim(lease, "job/q/42", "worker-7", 60_000)
{:held, held1} = Elzoo.Lease.write(lease, held0, [{"attempt_started", 1, payload}])  # fenced by held0.live.revision
{:renewed, %{held: %{"job/q/42" => held2}}} = Elzoo.Lease.renew(lease, "worker-7", ["job/q/42"], 60_000)
{:completed, receipt} = Elzoo.Lease.complete(lease, held2, [{"succeeded", 1, result}])  # the renewed fence; + lease_released{terminal}, one step
{:claimed, sweep} = Elzoo.Lease.claim_expired(lease, "recoverer", 60_000, 10, candidate_keys)
{:ok, %{status: status}} = Elzoo.Lease.status(lease, "job/q/42")   # :free | :active | :stale | :ambiguous, as_of a revision
```

Every lease operation is **one atomic step on the Adapter**: PostgreSQL runs
one transaction (`Elzoo.Lease.Postgres`): lock the key's head row
(`FOR UPDATE`), sample `clock_timestamp()` under that lock, read the latest
lease record, classify/decide/gate with the pure `Cure.Elzoo.Lease` tables,
insert the lease record(s) and advance the revision, commit. The Memory double
runs one serialized owner section (`Elzoo.Lease.Memory`) with the manual clock.
The holder's non-terminal `write/4` goes through the ready Store's `append` at
the fence revision. `write/4` and `complete/4` refuse caller records of a
lease kind (`lease_claimed`, `lease_renewed`, `lease_seized`,
`lease_released`) with `{:error, {:invalid, :records}}`, so lease records come
only from the lease operations. `single/3` and `sweep/5` of
`Elzoo.Lease.Memory` and `Elzoo.Lease.Postgres` are internal steps of this
Piece: like a direct Store call, they are outside the supported Contract.

## Records and statuses

| kind | payload (JSON, schema_version 1) | reading |
| --- | --- | --- |
| `lease_claimed`, `lease_renewed`, `lease_seized` | `owner, at, ttl_ms, until` | holder from store time `at` until `until` |
| `lease_released` | `owner` (prior or null), `by`, `at`, `reason` | free |

Reason codes (closed): `released`, `stale`, `terminal`, `operator_takeover`,
`crashed_owner`, `pruned_prefix`, `corrupt_record`, `clock_regression`.
Statuses against the store-clock sample `now`: `free`; `active` when
`at <= now < until`; `stale` when `until <= now`; `ambiguous` when the stamp
is later than the sample (`future_stamp`), the latest record is unreadable, or
the prefix was pruned past the latest lease record (`pruned_prefix`).
Ambiguous keys admit only `seize`. A sample earlier than the latest recorded
stamp (clock regression) refuses every operation except `seize`.

## Results

| call | results |
| --- | --- |
| `claim/4`, `seize/5` | `{:held, %{owner, live: %{key, revision, at, until}}}`; `{:lease_refused, %{reason: :active \| :stale \| :ambiguous \| :unreadable \| :pruned_prefix \| :not_holder \| :free \| :regression \| :lost_race, holder, status, revision}}`; `{:error, {:invalid, field}}`; `{:error, :caller_transaction}`; `{:error, :contended}`; `{:error, :unavailable}`; `{:error, :malformed}`; `{:error, :clock_unavailable}` (Memory); `{:error, {:schema, detail}}`; `{:indeterminate, info}` |
| `renew/4` | `{:renewed, %{keys, held: %{key => held}, refused: %{key => refusal}, errors: %{key => error}}}` (one atomic step per key) |
| `release/3` | `{:free, %{revision, as_of}}` (idempotent on free, no write); refusals and errors as above |
| `hold/3`, `status/2` | read-only, `as_of` a revision, information not authority; `status` adds `reason`; `{:error, :contended}` when the head moved during the unlocked read three times |
| `claim_expired/5` | PostgreSQL: `{:claimed, %{held, refused, skipped_locked, skipped}}` or `{:error, …}` (nothing committed) or `{:indeterminate, info}`; Memory: the same or `{:partial, %{committed, refused, failed, not_evaluated}}` (no rollback of earlier per-key commits) |
| `write/4` | `{:held, held'}` (fence advanced); `{:fenced, %{expected, observed}}`; `{:error, {:invalid, :records}}` (a record of a lease kind; nothing written); `{:rejected, reason}`; `{:error, :caller_transaction}`; `{:error, :unavailable}`; `{:indeterminate, info}` |
| `complete/4` | `{:completed, %{key, owner, revision}}` (a receipt without a fence; `write/4`/`complete/4` refuse it with `{:error, {:invalid, :held}}`); `{:fenced, …}`; `{:lease_refused, %{reason: :regression}}`; `{:rejected, reason}`; `{:error, {:invalid, :items}}`; `{:error, {:invalid, :records}}` (no records, or a caller record of a lease kind; nothing written); `{:error, :caller_transaction}`; `{:error, :contended}`; `{:indeterminate, info}` |
| `confirm/2` | `{:committed, target}`; `:superseded`; `{:unknown, reason}` (the ready Store's `confirm/5` by nonce); `{:error, :caller_transaction \| :contended \| :unavailable \| {:schema, detail}}`; on Memory it is a bounded read queued through the owner |
| `retention_bound/2` | `{:ok, %{through, as_of}}`: the highest `retain/5` `through` that keeps the latest lease record |

## Boundary and limits

- **Sampled-time liveness** (issue #45 as amended): a renewal, or the active
  holder's re-claim, is admitted only if the lease is live at the store-clock
  sample taken under the head lock within the transaction that records the
  change; a renewal sampled before expiry may commit after expiry, and an
  unlocked `status`/`hold` may report the prior lease stale before that commit
  and the renewed lease active afterwards; a renewal sampled at or after
  expiry records nothing. No claim of liveness at the physical commit instant.
- **Revision fencing, not identity:** a write using the fence of a superseded
  lease is refused once any record moved the head; the revision cannot
  authenticate how a current fence was obtained (`held` maps are
  transferable, `hold/3` has no authentication, owner strings are
  attribution), and expiry alone is not detected by the revision. Code that
  owns the Store term can still append any record, a lease kind included,
  through the Store's own `append`; this Piece does not and cannot fence that
  path.
- **`claim_expired`** never grants one key to two concurrently live owners;
  overlapping invocations may both list a key whose grant ceased to be live,
  with different fence revisions. PostgreSQL: one transaction, per-key
  `FOR UPDATE SKIP LOCKED` then a savepoint `FOR UPDATE NOWAIT` probe, no head
  insert, locks held until commit. Memory: one owner section, no batch rollback
  (`{:partial, …}`), a finite approximation of the provider's law.
- **OD-1 Option L schema dependency:** `Elzoo.Lease.Postgres` acts on the
  `integration/sql` tables of migration version 1 under the Store's prefix and
  fails closed on any other table shape: columns with type, nullability and
  default, each one plain (not generated, not an identity column, not of a
  domain type); primary keys; the `elzoo_head_bounds` and `elzoo_record_bounds`
  checks. One optional group is accepted only whole and only in exactly its
  definitions: `integration/sql`'s lookup migration (ELZ-454), the plain
  nullable `text` column `lookup_key` with no default and the
  `elzoo_record_lookup_key_bounds` check. A lease row leaves `lookup_key`
  `NULL`, so the group cannot change one; the lookup index is not read. A half
  group, a look-alike (another type, nullability or default, generated,
  identity, a domain, another or `NOT VALID` check) and any other extra column
  or constraint still fail closed. The check runs at `new/1` and on explicit
  `Elzoo.Lease.Postgres.schema_check/1` calls (per-operation hot-path catalog
  polling was removed; re-run `schema_check/1` or rebuild the adapter after DDL
  changes). It reads columns and constraints only: it never
  read triggers, rules, row-level security policies or collations, and it
  still does not (a trigger can rewrite any column a lease row writes, the
  lookup column included; that is the owner's to keep away). The check turns
  `quote_all_identifiers` off inside its catalog statement and restores the
  caller's setting before returning, so a session that sets it on after
  connecting is checked the same way. The statement pins `search_path` to
  `pg_catalog` while reading constraints and restores the caller's value.
  A function or operator outside `pg_catalog` that a CHECK binds (such as a
  schema's own `octet_length`) renders schema-qualified and is refused.
  Both catalog reads qualify every relation, function, type and operator
  they use with `pg_catalog` (or name
  `information_schema.columns` with its schema), so a temporary relation of
  the lease's session or an object of a schema ahead of `pg_catalog` cannot
  stand in for the names they resolve. This covers the reads' own name
  resolution and the function and operator bindings of the pinned CHECKs;
  it does not make every rendered value independent of the session: a
  temporary type in the lease's session stays visible ahead of `pg_catalog`
  (for example a temporary type named `text` makes a column render as
  `pg_catalog.text`, which fails closed). The lease's other statements resolve their names under
  the session's `search_path`, as before: hostile objects ahead of
  `pg_catalog` on the lease's session path, or temporary objects in its
  session, are the owner's to keep away, as triggers are. Its rows are
  ordinary Store records (the lease's fold and limits are the Store term's
  own). No outbox items on `complete/4`.
- **Retention:** only the latest lease record is read; pruning it makes the key
  `pruned_prefix` ambiguous until a `seize`; `retention_bound/2` is advisory.
  PostgreSQL serializes retention with the lease step by the head lock; on the
  Memory double every call of this Piece (lease steps, `confirm/2`, `write/4`,
  `complete/4`, `Elzoo.Lease.Memory.retain/5`) goes through the single owner,
  a second owner is rejected, direct Store calls are outside the Contract,
  `retention_observed` is after-the-fact. A modifying Memory call waits for
  the owner without a timeout (a call timeout would not cancel the queued
  request); only read-only calls can return `{:error, :contended}`.
- **PostgreSQL lock deadline:** before the lease locks,
  `Elzoo.Lease.Postgres` sets transaction-local `lock_timeout` equal to
  `timeout_ms`. Its client transaction budget starts at transaction start and
  is exactly `timeout_ms + 1_000` ms. When the schema probe and lock setup
  complete within that 1,000-ms grace, PostgreSQL reports the lock deadline as
  SQLSTATE 55P03 (`lock_not_available`) before the first write, yielding
  `{:error, :contended}`. If the client budget expires first (for example,
  during a slow schema probe), the result is `{:error, :unavailable}`—never
  `{:error, :contended}` and never a false grant; connection, pool, query and
  transport-close failures are likewise `{:error, :unavailable}`.
- **Proof scope:** selected laws cover the classification over ordering
  outcomes and the specification of the comparison; the production comparison
  is finite-test-grounded against the law-covered structural mirror, not
  proved.
- PostgreSQL adapter construction and lease operations refuse inside the
  caller's open Ecto transaction before any statement. The read-only
  `Elzoo.Lease.Postgres.schema_check/1` accepts a caller transaction. Its
  catalog statement restores the caller's `quote_all_identifiers` and
  `search_path` before returning, including transaction-local values.
  Bounds: owner 1..200 bytes, `ttl_ms` 1..86_400_000, `timeout_ms`
  1..2_147_483_647, `until <= 9_223_372_036_854_775_807`, `limit`
  1..1_000, at most 1_000 candidates, `max_record_bytes >= 1_024`,
  `max_batch_size >= 2`.
- Non-goals: distributed lock service, consensus, cross-store agreement,
  authorization, TTL policy, sweeper cadence, key discovery, job scheduling.

## Evidence and operations

- `cure/elzoo/lease.cure`: 51 checked equalities. C1–C9, R1–R5
  and G1–G9 cover the classification, reading and clock tables. D1–D19
  mix quantified decisions with five fixed cases (D7–D9, D12 and D18).
  S1–S6 check the structural comparison model. The audit is clean and
  the negative controls fail at the named equality.
- `test/elzoo/lease_test.exs`: Memory scenarios LS1–LS21, LS25, LS27, the
  adapter-routed `confirm/2` owner seam, the law test and the OD-1a comparison
  over synthetic older and current PostgreSQL pg_constraint catalog rows (ELZ-416);
  `test/elzoo/lease_postgres_test.exs`: PostgreSQL scenarios incl. LS22
  (guard), LS23 (OD-1a, including post-mutation `confirm/2`), LS24 (OD-1b
  conformance K1–K11 over lease records on both harnesses), LS26, LS28,
  and ELZ-525 (session and transaction-local quoting, schema drift with
  quoting on, and the database guard's bootstrap and stopped-Repo diagnostics);
  both files: the ELZ-519 refusal of lease kinds by `write/4`, `complete/4`
  and the adapters' `store_write`, with no adapter call counted for a refused
  `write/4`.
- telemetry: **planned** — no events; decisions are return values and records.
- config: **supported** — construction-time Store, fold, limits, clock
  binding, timeout; per-call bounds; no hot reconfiguration.
- control: **supported** — `seize/5` and `release/3` with applied, refused,
  failed and unknown results; authority external; no pause or drain.

## Changes

- **2026-12-15 (breaking):** `Lease.new/1` (and adapter `new`) now enforces an
  upper bound on `:timeout_ms` (`1..2_147_483_647` ms, within PostgreSQL
  `lock_timeout` and OTP `GenServer.call/3` bounds), returning
  `{:error, {:invalid, :timeout_ms}}` above `2_147_483_647`; lease writes whose
  computed `until` (`now + ttl_ms * 1000`) exceeds `@max_stamp`
  (`9_223_372_036_854_775_807`) are refused before appending with
  `{:error, {:invalid, :until}}` (instead of writing a row that reads back as
  `:ambiguous`); and `Elzoo.Lease.Clock` bounds manual timestamps (`manual/1`,
  `set/2`, `advance/2`) to `0..9_223_372_036_854_775_807`. Also releases
  `SAVEPOINT lease_probe` after `ROLLBACK TO SAVEPOINT lease_probe` on
  `lock_not_available` in `Elzoo.Lease.Postgres.probe/2`, routes
  `Elzoo.Lease.Record.reading/4` through `Cure.Elzoo.Lease.reading_of/1`, and
  adds `@total true` to the recursive Cure specification helpers/proofs.
  **To move:** keep `:timeout_ms` within `1..2_147_483_647` ms, ensure manual
  clock timestamps plus `ttl_ms * 1000` stay within `0..9_223_372_036_854_775_807`,
  and handle `{:error, {:invalid, :until}}` if operating near the int64
  microsecond ceiling.
- **2026-12-14 (breaking):** `Lease.new/1` now rejects invalid `:timeout_ms`
  values (must be a positive integer `>= 1`) with `{:error, {:invalid, :timeout_ms}}`
  instead of deferring to a `GenServer.call/3` or `Ecto` failure, and `write/4`
  / `complete/4` now require plain (non-struct) `held` and `live` maps whose
  `:at` and `:until` fields satisfy `Record.stamp?/1` (`0..@max_stamp`), returning
  `{:error, {:invalid, :held}}` otherwise. **To move:** pass a positive integer
  `:timeout_ms` to `Lease.new/1` and pass the unmodified plain held-lease handle
  returned by `claim/4`, `renew/4`, `seize/5`, or `write/4`.
- **2026-12-14 (breaking):** `Lease.new/1` now refuses struct `limits` maps and
  struct `opts` with `{:error, {:invalid, :limits}}` / `{:error, {:invalid, :opts}}`,
  and returns `{:error, {:invalid, :opts}}` for non-keyword or improper `opts`
  lists (previously struct `limits` was accepted via `Map.get/3`, non-keyword
  lists could return a different error reason, and struct or improper `opts`
  raised). **To move:** pass a keyword list for `opts` and a plain map for
  `limits`.
- **2026-12-13:** `write/4` preflight rejections (such as an empty batch, an
  unsupported version, or an oversized record) now return `{:rejected, reason}`
  as documented instead of `{:error, {:rejected, reason}}`, and malformed
  record lists (non-list, improper list, or non-tuple element) are refused
  instead of raising. **To move:** match `{:rejected, reason}` on `write/4`
  preflight rejections.

- **2026-12-13:** On the Memory double, a `claim_expired/5` sweep stopped by a
  clock or head read failure no longer lists the failed key in
  `not_evaluated` as well as in `failed`; `not_evaluated` now holds exactly
  the candidates after the failed one, as it already did for an append
  failure. A failed record read of a candidate is now that key's failure too
  (`{:partial, ...}` keeping the claims already committed), where before it
  ended the whole sweep as `{:error, :unavailable}` and hid those claims.
  Nothing to move unless a caller relied on the duplicate key or on
  `{:error, :unavailable}` after committed claims.

- **2026-12-10 (breaking):** Ambiguous completion refusal, hot-path schema check removal, multi-key sweep receipts, and wrapped-Store composition:
  - `complete/4` now refuses `LeaseAmbiguous` keys (such as `:pruned_prefix` or unreadable/corrupt latest lease records) with `{:lease_refused, %{reason: ..., status: :ambiguous, ...}}` instead of permitting completion, proved in Cure by `ambiguous_refuses_complete`, `free_permits_complete`, `active_permits_complete`, and `stale_permits_complete` (replacing `complete_permits`). **To move:** resolve ambiguous keys via `seize/5` before calling `complete/4`.
  - `Elzoo.Lease.Postgres` runs the OD-1a `schema_check/1` at `new/2` and on demand via `schema_check/1`, removing per-call `information_schema` polling from hot-path transactions, and uses a repo-availability guard so stopped Repos return `{:error, :unavailable}` before write attempts.
  - Indeterminate `claim_expired/5` sweeps return `info.receipts` covering every key written inside the sweep transaction so callers can confirm all keys individually.
  - `Lease.new/1` and `Elzoo.Lease.Postgres` accept wrapped Stores implementing `unwrap/1` and `attribute_append!/4` (such as `Elzoo.AuditLog.Store`), applying transaction-local attribution to single-key and multi-key lease writes.

- ELZ-551 (2026-12-03): the OD-1a schema check accepts `integration/sql`'s
  lookup migration (ELZ-454) on the Store's prefix: the `lookup_key` column
  and its bounds check, only together and only in exactly their definitions
  (issue #1330), and every pinned column must now be plain (not generated,
  not identity, not of a domain type). Two shapes that were accepted before
  are now refused by `new/1` with `{:error, {:schema, detail}}`:
  - a pinned v1 column altered by hand into a generated, identity or domain
    column (no migration of `integration/sql` makes one). To move: restore
    the columns of migration version 1;
  - a v1 CHECK, `elzoo_head_bounds` or `elzoo_record_bounds`, that binds a
    function or operator outside `pg_catalog` which the lease's session path
    found bare. The unqualified v1 migration of `integration/sql` makes one
    when it runs under a path with an application schema ahead of
    `pg_catalog` that holds a same-signature `octet_length` or comparison
    operator (`>=`, `<=`, `>` or `=`). To move: drop and re-add that CHECK
    under a path where `pg_catalog` comes first (or remove the overload and
    re-add it), so that it binds the built-in function or operator; the DDL
    of the migrations is unchanged. A v1 migration created with the built-in
    bindings is unaffected.

  A lookup CHECK bound the same way is refused as a look-alike; no lookup
  prefix was accepted before this change.
- ELZ-519 (2026-12-02): `write/4`, `complete/4`,
  `Elzoo.Lease.Memory.store_write/6` and `Elzoo.Lease.Postgres.store_write/7`
  refuse records of a lease kind (`lease_claimed`, `lease_renewed`,
  `lease_seized`, `lease_released`) with `{:error, {:invalid, :records}}`,
  before any Store call; one lease kind refuses the whole list and nothing is
  written. Before, they appended them and changed the lease state without the
  gate (an expired holder could renew itself, a holder could free the key).
  To move: change lease state only with `claim/4`, `renew/4`, `release/3` or
  `seize/5`. No shipped caller passes a lease kind and none changes; no stored
  format changes. `single/3` and `sweep/5` of both adapters are now
  `@doc false` internal steps, outside the supported Contract.

- ELZ-428 (2026-11-26): a malformed head or clock reply inside the write
  transaction of `Elzoo.Lease.Postgres` or inside its sweep transaction no
  longer crashes the caller. Before the first lease-record write both
  transactions return `{:error, :malformed}` after rollback, including
  rollback of the provisional head insert; after the write marker they return
  `{:indeterminate, info}` through the existing write-failure path. The
  sweep's `FOR UPDATE SKIP LOCKED` lookup and its `FOR UPDATE NOWAIT` probe
  now treat any unexpected successful reply shape (row count or row shape) as
  malformed instead of raising a match error. No other outcome changes; the
  pinned table shape makes such replies unreachable through stored data.

- ELZ-416 (2026-11-26): on PostgreSQL 18 and later the catalog also lists each
  NOT NULL column as a constraint row (contype `n`) rendered `NOT NULL <column>`
  and named `<table>_<column>_not_null`, followed by the unpadded decimal
  1 to 2147483647 that PostgreSQL appends when that name is already taken in
  the schema. The OD-1a schema check of `Elzoo.Lease.Postgres` now takes, on
  such a server, exactly one such row for each NOT NULL column of migration
  version 1, named with or without that suffix,
  as part of the pinned shape, and still fails closed on any other name, another
  column or table, a second or a missing row, and on such rows on a server
  before 18. Before this fix every lease operation on PostgreSQL 18 or 19
  returned `{:error, {:schema, detail}}`; on PostgreSQL 17 and earlier nothing
  changes. The check reads `server_version_num` once more per call. No API
  change; a copy without the fix refuses every lease on PostgreSQL 18 and later.
