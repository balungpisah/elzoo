# delivery/dead-letter-store

Retained `delivery/dead-letter` records in one Piece-owned table under the
`state/tenant-isolation` floor, over a consumer-owned Ecto Repo on PostgreSQL 19. A record
is stored once per `(tenant, source, message_id)` and stays open until it is resolved once as
`:replayed` or `:discarded`. Open records are read through bounded pages and counts. Resolved
records are deleted later by `purge/3`. The Piece stores no payload (a dead-letter record has
none) and dispatches nothing. The host keeps the original work in its own storage, keyed by
`message_id` or `work_ref`, and does the replay itself.

The concrete caller is an `integration/jobs` Relay `handle`. It stores a permanent failure
and returns `:done`, so a full page of failures no longer blocks later items.

## Copy and providers

Select `delivery/dead-letter-store` with `mix elzoo.take`. The copy is owned by the consuming
application. See [consuming](../../../docs/consuming.md). Piece dependencies:
`delivery/dead-letter` and `state/tenant-isolation`. `integration/jobs` and its closure
(`state/outbox`, `state/event-log`, with Oban among its providers) are declared only so that
the copied consumer can run the tests. The library code does not call them. Providers:
`ecto_sql` 3.14.0 and `postgrex` 0.23.0 (the Repo, transactions and migrations), `jason`
(it encodes the canonical record bytes) and `otp` (its `:json` decoder reads them back, with
integers of any length), plus `elixir`. The tests also use `telemetry`. Exact
versions and claim-level grounding are in [piece.json](piece.json).

## Migration

Call `Elzoo.DeadLetterStore.Migration.install(prefix)` from the `up/0` of a consumer Ecto
migration, run by the table owner, in an existing schema `prefix`. It installs the
`state/tenant-isolation` readers in `prefix` and creates `prefix.elzoo_dead_letters` with
`PRIMARY KEY (tenant, source, message_id)`. The record is stored as its canonical JSON `text`,
not `jsonb`, with `work_ref` (`bytea`), `put_at_ms`, `state` and the resolution fields
`resolution`, `actor_ref` and `resolved_at_ms`. It adds the index
`(tenant, source, state, put_at_ms, message_id COLLATE "C")` for `list/3` and `count/2`, the
partial index `elzoo_dead_letters_resolved (tenant, resolved_at_ms, source COLLATE "C",
message_id COLLATE "C") WHERE state = 'resolved'` for `purge/3`, and protects the table with
`Elzoo.TenantIsolation.Migration.protect/2` (`tenant_column: "tenant"`,
`space_column: nil`). The prefix follows the tenant-isolation identifier rule
`^[a-z_][a-z0-9_]{0,62}$`. Anything else raises `ArgumentError` with the fixed message
`"invalid dead letter store prefix or options"` before any DDL. A `down/0` is the consumer's.

The table owns a noncycling `bigint` identity sequence that assigns a positive `generation`
on insert. For an existing installation, run this in a consumer-owned migration as the
table owner **before serving the revised Piece** (substitute the installed schema):

```sql
ALTER TABLE "<prefix>".elzoo_dead_letters
  ADD COLUMN generation bigint GENERATED ALWAYS AS IDENTITY (NO CYCLE);
```

The statement locks the table and populates every existing row, open or resolved, without
changing its other fields. Do not reinstall the table. Never reset the sequence or reuse
generation values while outstanding resolves can still reach the table, including after a
restore. Treat generation as an equality token, not a secret or count: gaps can reflect
table-wide allocations across tenants, not just committed rows.

For a table installed before ELZ-490, add the purge index with
`Elzoo.DeadLetterStore.Migration.add_resolved_index(prefix)`, run as the table owner from a
consumer migration that sets both `@disable_ddl_transaction true` and
`@disable_migration_lock true`:

```elixir
defmodule MyApp.Repo.Migrations.DeadLetterResolvedIndex do
  use Ecto.Migration
  @disable_ddl_transaction true
  @disable_migration_lock true
  def up, do: Elzoo.DeadLetterStore.Migration.add_resolved_index("<prefix>")
end
```

It runs `CREATE INDEX CONCURRENTLY`, so `put/3`, `resolve/3` and `purge/3` keep working during
the build. The Piece works without the index (only `purge/3` reads the whole table), so the
step is not a precondition of serving this revision. The step reads the catalog first:

- **Upgrade.** The consumer's history is its earlier install migration (already run) and then
  this step, which builds the index.
- **Separate migrations.** Keep the install migration and this step in two migrations: in
  one migration the step reads the catalog before `install/1`'s queued DDL has run, and the
  concurrent build cannot run inside the install migration's transaction.
- **Fresh database.** The same history replayed on an empty database runs the install
  migration with this revision's `install/1`, which already creates the index; the step then
  finds it valid and does nothing. A new consumer needs only the install migration.
- **Same name, other definition.** The step is a no-op only on the index of `install/1`:
  a non-unique btree on `elzoo_dead_letters` of the same schema with the columns `(tenant,
  resolved_at_ms, source COLLATE "C", message_id COLLATE "C")` and the predicate `WHERE state =
  'resolved'`. Any other index of that name makes it raise `RuntimeError` ("exists with
  another definition"): drop it and run the step again. The check reads the definition with
  `quote_all_identifiers` off and sets the caller's value back in the same statement, so it
  holds whatever that setting is and leaves it as it was.
- **Failed build.** A failed concurrent build leaves an invalid index of that name; the step
  then raises `RuntimeError` ("elzoo_dead_letters_resolved is invalid ...") instead of skipping
  it. Check with `SELECT indisvalid FROM pg_index WHERE indexrelid =
  '"<prefix>".elzoo_dead_letters_resolved'::regclass`; when it is `false`, run
  `DROP INDEX CONCURRENTLY "<prefix>".elzoo_dead_letters_resolved` and the step again.

Minimum grants for the application role, which must not own the table or bypass row
security:

```sql
GRANT USAGE ON SCHEMA <prefix> TO <app role>;
GRANT SELECT, INSERT, UPDATE, DELETE ON <prefix>.elzoo_dead_letters TO <app role>;
```

Run `Elzoo.TenantIsolation.verify(repo, {prefix, "elzoo_dead_letters"}, prefix: prefix,
tenant_column: "tenant", space_column: nil)` as that role at startup.

## Interface

`store = Elzoo.DeadLetterStore.new(repo: MyApp.Repo, prefix: "app")` takes exactly `repo:` (a
module atom other than `nil`, `true` and `false`) and `prefix:`. Anything else raises the same
`ArgumentError`.

| Call | Result |
| --- | --- |
| `put(store, tenant, %{source, record, work_ref, at_ms})` | `{:ok, :applied}`; `{:ok, :duplicate}` for the same key with equal canonical record bytes and `work_ref`, whether open or resolved (a duplicate never reopens a record); `{:error, :conflict}` for the same key with others |
| `resolve(store, tenant, %{source, message_id, resolution, actor_ref, at_ms})` | `{:ok, :applied}` once; `{:ok, :duplicate}` when already resolved with equal resolution, actor and time; `{:error, :already_resolved}` with others; `{:error, :unknown_record}` |
| `list(store, tenant, %{source, after, limit})` | `{:ok, %{entries, next}}`: open records of one source, oldest first by `(put_at_ms, message_id bytes)`, at most `limit` (1..1000) after the opaque cursor `after` (`nil` or a `next`); `next` is `nil` when no entry follows. Each entry is `%{message_id, record, work_ref, put_at_ms, generation}` |
| `count(store, tenant)` | `{:ok, [%{source, open}]}` for sources with at least one open record, sorted by source bytes; `{:error, :read_limit}` over 1,000 sources |
| `purge(store, tenant, %{before_ms, limit})` | `{:ok, deleted_count}`: up to `limit` (1..1000) resolved records with `resolved_at_ms < before_ms`, oldest `resolved_at_ms` first; open records are never purged |

- `record` must pass `Elzoo.DeadLetter.validate/1`; its `message_id` is the key. Because that
  validator bounds no text, `put/3` also refuses as `:record` a `message_id` over 256 bytes,
  a record whose canonical bytes exceed 16,384 and a record any of whose texts holds U+0000
  (PostgreSQL text cannot hold it). The canonical bytes are `Elzoo.DeadLetter.encode/1` of
  the decoded record as JSON, keys in byte order, no white space.
- `work_ref` is `nil` or an opaque binary of 1..256 bytes.
- `resolve/3` accepts an optional `generation` key: supply the integer from `list/3`
  to bind both the update and the duplicate/already-resolved lookup to that insertion.
  A missing row or a generation mismatch gives `:unknown_record`. A supplied value other
  than an integer in 1..2^63−1 (including `nil`) is `:invalid` before any query.
- Texts (`tenant`, `source`, `actor_ref`) are 1..128 bytes of valid UTF-8 without a C0 or C1
  control character, compared by exact bytes. Times are integers 0..2^63−1 supplied by the
  host. The Piece reads no clock.
- Errors are fixed atoms that never echo an ID: `:invalid`, `:record`, `:in_transaction`,
  `:isolation`, `:conflict`, `:already_resolved`, `:unknown_record`, `:read_limit`,
  `:unavailable`. The resolution and error sets and the returned maps may gain members and
  keys in a later in-place version. Match on the members and keys you use.

## Rules

Each function checks shape (`:invalid`, then `:record` for `put/3`), then
`repo.in_transaction?()` (`:in_transaction`), both before any query. Shape includes the store:
every call checks its repo and prefix again against the rules of `new/1`, so a store that
`new/1` did not build (for example a struct updated with another prefix) is `:invalid` and its
prefix never reaches SQL. It then runs one
transaction through `Elzoo.TenantIsolation.transact/3` with the scope `%{tenant: tenant}`.
Its first query reads `current_setting('transaction_isolation')` and refuses any level other
than `read committed` as `:isolation`. Read committed is a consumer Need that the Piece checks
but does not set.

- `put/3` inserts with `ON CONFLICT DO NOTHING`. On a conflict it reads the row and compares
  bytes. A duplicate leaves the row's generation unchanged. A concurrent insert of the same
  key waits for that insert's commit.
- `resolve/3` updates only an open row (`UPDATE ... WHERE state = 'open'`). Of two concurrent
  resolves one commits. The other re-reads the result and is `:duplicate` or
  `:already_resolved`.
- A database or Repo failure is `{:error, :unavailable}`. It says nothing about whether the
  write committed. Until that record is purged, retrying the same `put/3` or `resolve/3`
  request is safe: a committed put or resolve returns `:duplicate` on retry. After a purge,
  a retried put stores the record again as open. A resolve retried with its original generation
  returns `:unknown_record`, even when another record now has its key. Retry an unconfirmed
  put or a resolve **without** a generation before purging that record.
- `purge/3` reads the calling tenant's resolved records older than `before_ms` in the order
  of `elzoo_dead_letters_resolved`, at most `limit` of them, not the whole table; other
  tenants' rows and open rows are not read.
- `purge/3` has no write-retry guarantee. After an unknown outcome, the same request can
  delete up to another `limit` records for that tenant resolved strictly before `before_ms`.
  It never deletes open records. The retry reports only its own deletion count; it cannot
  recover the first call's result.
- Queries run with `log: false`.

## Limits

- The `state/tenant-isolation` limits apply, including that the consumer Repo's query
  telemetry receives the tenant and every parameter (record bytes, `work_ref`, `actor_ref`).
- No payload storage, replay dispatch, alerting or retention policy beyond `purge/3`. The
  host chooses when to purge and supplies every time.
- `list/3` pages by position. A record put later with an earlier `put_at_ms` than the cursor
  is not returned by the remaining pages of that walk.
- A key purged and put again is a new open record. An unguarded resolve identifies it only by
  `(tenant, source, message_id)`: a retried unconfirmed resolve after that record was purged
  and its key put again can resolve the new record.

## Evidence

[test/elzoo/dead_letter_store_test.exs](test/elzoo/dead_letter_store_test.exs) runs on the
worker's own disposable PostgreSQL 19 database (`ELZOO_TEST_DATABASE_URL`) behind a
fail-closed target guard. It uses `DBConnection.ConnectionPool` Repos, not the Sandbox, in
random schemas dropped afterwards. The application connections `SET ROLE` to
`ELZOO_TEST_APP_ROLE` with only the grants above. The tests fail, not skip, when that variable
is unset. These are finite scenarios, not proofs. Row security, `ON CONFLICT`, row locks and
read-committed re-reads are PostgreSQL's.

## Changes

- 2026-12-13 (breaking): every call checks the store's repo and prefix again, as
  `domain/metering` and `domain/quota` do, because the prefix is interpolated into SQL. A
  store that `new/1` did not build, with a prefix other than the quoted schema `new/1` makes or
  a repo of `nil`, `true`, `false` or a non-atom, is now `{:error, :invalid}` before any query
  (before, its prefix reached the SQL text, or a bad repo was `:unavailable`). `new/1` now
  raises the fixed `ArgumentError` for `repo: nil`, `true` or `false`, which it accepted
  before into a store whose every call was `:unavailable`. How to move: build every store with
  `new/1` from a Repo module and never update its fields.

- ELZ-490 (2026-12-02): `install/1` adds the partial index `elzoo_dead_letters_resolved`, so
  `purge/3` reads only the calling tenant's oldest resolved rows instead of scanning and
  sorting the whole table on every call (issue #1123); its statement deletes the selected rows
  by row address (`ctid`), so the delete itself reads no other row. Not breaking: no call, result or
  stored field changes. For a table installed earlier, run
  `Migration.add_resolved_index/1` once as described under Migration; on a fresh database
  that replays the install migration it is a no-op.

- ELZ-416 (2026-11-26): the server this Piece states and is tested on moves from
  PostgreSQL 16 to PostgreSQL 19. A host on an older server upgrades to
  PostgreSQL 19 before taking this revision. No code or API change: only the
  module documentation names the new server and the README names the current
  provider pins.
