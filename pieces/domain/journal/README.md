# domain/journal

A balanced money journal in PostgreSQL over a consumer-owned Ecto Repo. Accounts keep a
stored balance in their own currency. An operation posts 2..64 postings in one currency whose
sum is zero, all or nothing, under one operation identity. A reversal posts the negation of an
earlier operation once, linked to it. An account opened with `allow_negative: false` is a
wallet: its balance never goes below zero.

Amounts are `domain/money` values. The tables are protected by the `state/tenant-isolation`
floor. Account identity is not principal identity: `account_id` and `actor_ref` are opaque host
labels. There is no platform or default currency: each account has any `domain/money` registry
currency with an integer numeric code and an integer minor unit.

A balanced journal does not prove external settlement. No Float, exchange rate, payment,
invoice or settlement claim.

## Copy and providers

Select `domain/journal` with `mix elzoo.take`; the copy is owned by the consuming application.
See [consuming](../../../docs/consuming.md). Piece dependencies: `domain/money` and
`state/tenant-isolation`. Providers: `ecto_sql` and `postgrex`, `cure` (the pure
zero-sum and balance decisions), `elixir` and OTP `crypto` (SHA-256); the tests also use
`telemetry`. Exact versions and claim-level grounding are in [piece.json](piece.json).

## Migration

Call `Elzoo.Journal.Migration.install(prefix)` from the `up/0` of a consumer Ecto migration, run
by the table owner, in an existing schema `prefix`. It installs the `state/tenant-isolation`
readers in `prefix` (`CREATE OR REPLACE`), creates three tables and protects each with the
tenant floor (`space_column: nil`):

| Table | Columns | Keys |
| --- | --- | --- |
| `elzoo_journal_accounts` | `tenant`, `account_id`, `currency_alpha`, `currency_numeric`, `currency_minor_unit`, `allow_negative`, `balance numeric(38,0)`, `version bigint` | `PRIMARY KEY (tenant, account_id)` |
| `elzoo_journal_operations` | `tenant`, `operation_id`, `actor_ref`, `reason`, `reverses`, `request_digest bytea` | `UNIQUE (tenant, operation_id)`, `UNIQUE (tenant, reverses)` |
| `elzoo_journal_postings` | `tenant`, `operation_id`, `account_id`, `minor_units numeric(38,0)`, `version bigint`, `balance numeric(38,0)` | `PRIMARY KEY (tenant, account_id, version)`, foreign keys to both other tables |

There is no sequence. `numeric(38,0)` holds every `domain/money` amount (`abs < 10^38`).
`prefix` must match `^[a-z_][a-z0-9_]{0,62}$`; anything else raises `ArgumentError` with the
fixed message `"invalid journal prefix or options"` before any DDL. Nothing is reversible by
the Piece; a `down/0` is the consumer's.

### Grants

The minimum grants for the application role:

```sql
GRANT USAGE ON SCHEMA prefix TO app_role;
GRANT SELECT, INSERT ON prefix.elzoo_journal_operations, prefix.elzoo_journal_postings TO app_role;
GRANT SELECT, INSERT, UPDATE ON prefix.elzoo_journal_accounts TO app_role;
```

Nothing else. The Piece never updates or deletes a posting or an operation.

Call `Elzoo.TenantIsolation.verify/3` for each table at startup, connected as the application
role, with `prefix: prefix, tenant_column: "tenant", space_column: nil`. `verify/3` also needs
the database `TEMP` privilege for its rolled-back rebuild of the floor; PUBLIC has it by default
(see the `state/tenant-isolation` README). Where PUBLIC lacks it, grant `TEMP` on the database to
the application role; the journal itself does not use it.

## Interface

```elixir
journal = Elzoo.Journal.new(repo: MyApp.Repo, prefix: "ledger")
{:ok, eur} = Elzoo.Money.parse("EUR")
{:ok, :applied} = Elzoo.Journal.open_account(journal, "t1", %{account_id: "wallet:alice", currency: eur, allow_negative: false})
{:ok, :applied} = Elzoo.Journal.open_account(journal, "t1", %{account_id: "revenue", currency: eur, allow_negative: true})
{:ok, amount} = Elzoo.Money.from_minor_units(eur, 500)
{:ok, minus} = Elzoo.Money.negate(amount)
{:ok, :applied} =
  Elzoo.Journal.post(journal, "t1", %{
    operation_id: "topup-1", actor_ref: "svc:billing", reason: "top-up",
    postings: [%{account_id: "wallet:alice", amount: amount}, %{account_id: "revenue", amount: minus}]
  })
{:ok, %Elzoo.Money.Amount{minor_units: 500}} = Elzoo.Journal.balance(journal, "t1", "wallet:alice")
```

- `new(opts)`: exactly `repo:` and `prefix:`, optionally `registry:` (default
  `Elzoo.Money.Registry.default/0`): the default, a raw registry or a checked value of
  `Elzoo.Money.Registry.check/1`. A registry other than the default is checked once with
  `check/1` (one walk of a raw registry) and the journal keeps its checked value, never the raw
  map, so no later call walks a custom registry (see Limits for a copy of the default and code
  upgrades). Else, including a checked value forged in Elixir code,
  the fixed `ArgumentError`. Every other function checks the journal value by the same rule:
  a struct whose registry is neither the compiled default itself (`===`) nor a genuine checked
  value, a raw registry map included, is `:invalid` before any query.
- `valid?(journal)`: `true` when every call takes this value past that check (the
  `repo:` and `prefix:` of `new/1` and the registry rule), with no query. `false` for a value
  that `new/1` did not build, and for one that kept the default before a code upgrade of
  `Elzoo.Money.Registry` changed `default/0` (see Limits). A caller that holds a journal value
  (for example `assembly/ledger-checkout`'s binding) checks it here before work that must not
  stop at the journal's `:invalid`, and tells a stale value from a refused request.
- `open_account(journal, tenant, %{account_id, currency, allow_negative})`: `currency` is a
  registry member with an integer numeric code and minor unit. The account stores the identity
  `{alpha, numeric, minor_unit}`, not its registry version or status. Order: shape
  (`:invalid`), `:in_transaction`, then in one transaction the isolation check (`:isolation`),
  an existing account (`{:ok, :duplicate}` when identity and flag are equal, also after its
  currency retired; else `:conflict`), a currency retired in the newest held version
  (`:retired_currency`), else created with balance zero (`{:ok, :applied}`).
- `post(journal, tenant, %{operation_id, actor_ref, reason, postings})`: `postings` is a list of
  2..64 `%{account_id, amount}`, each account at most once, no zero amount, one currency
  identity and a zero sum. `{:ok, :applied}` or `{:ok, :duplicate}`.
- `reverse(journal, tenant, %{operation_id, reverses, actor_ref, reason})`: posts, as
  `operation_id` linked to `reverses`, the negation of every posting of that operation.
- `balance(journal, tenant, account_id)`: `{:ok, %Elzoo.Money.Amount{}}`.
- `history(journal, tenant, %{account_id, after, limit})`: `{:ok, %{entries, next}}`, at most
  `limit` (1..1000) postings after version `after` (`nil` or a version) in ascending version,
  each `%{version, operation_id, reverses, amount, balance}` (`balance` is the stored balance
  after that posting); `next` is the last version returned, or `nil` when no entry follows.
- `operation(journal, tenant, %{operation_id})`: one committed operation of the tenant by its
  key, `{:ok, %{operation_id, actor_ref, reason, reverses, reversed_by, postings}}`.
  `postings` is its 2..64 `%{account_id, amount}` in byte order of `account_id`; `reverses` is
  the operation it reverses (`nil` for a post) and `reversed_by` the operation that reverses
  it (`nil` when none does). No operation under that key, another tenant's included, is
  `{:error, :unknown_operation}`. It writes nothing and takes no lock: one statement by the
  unique operation key and the unique reversal key, so it returns one operation, at most one
  reversal and the 2..64 postings of that operation. A caller that must know whether an
  operation under a key is its own request compares `actor_ref`, `reason`, `reverses` and
  every posting; the request digest is not returned. The read is one statement snapshot:
  `:unknown_operation`, or a `nil` `reversed_by`, says only that no such operation was
  committed when the statement ran. A `post/3` or `reverse/3` still in flight can commit
  after it, so a caller must not take absence as final.

Every returned amount is built under the newest held registry version whose entry has the
stored identity; when the journal's registry holds the identity in no version, `balance/3`,
`history/3` and `operation/3` return `{:error, :registry}`.

Texts (`tenant`, `account_id`, `operation_id`, `reverses`, `actor_ref`) are 1..128 bytes of
valid UTF-8 without a C0 or C1 control character, compared by exact bytes; `reason` is 1..256
bytes under the same rule.

Errors are `{:error, reason}` with a fixed atom that never echoes an ID or amount:
`:invalid`, `:currency_mismatch`, `:unbalanced`, `:in_transaction`, `:conflict`,
`:retired_currency`, `:unknown_account`, `:unknown_operation`, `:already_reversed`,
`:not_reversible`, `:insufficient_funds`, `:amount_range`, `:isolation`, `:registry`,
`:unavailable`. The error set and the returned maps may gain members and keys in a later
in-place version; match on the members and keys you use.

## Posting rules

`post/3` stops at the first failure:

1. Before any query: shape and bounds and registry membership of every amount (`:invalid`),
   more than one currency identity (`:currency_mismatch`), a nonzero sum (`:unbalanced`).
2. `repo.in_transaction?()` is `:in_transaction`: the journal opens its own transaction
   through `Elzoo.TenantIsolation.transact/3` and never joins a caller's.
3. Inside it, before any table query, `pg_catalog.current_setting('transaction_isolation')` other than
   `read committed` is `:isolation`.
4. Insert the operation row. A committed row with the same `operation_id` and an equal request
   digest is `{:ok, :duplicate}` (nothing changes, also after its currency retired); another
   digest is `:conflict`.
5. A currency retired in the newest held version is `:retired_currency`.
6. An account the tenant scope does not show is `:unknown_account`; an account in another
   currency identity is `:currency_mismatch`.
7. Lock the account rows with `SELECT ... FOR UPDATE` one at a time in byte order of
   `account_id` (Elixir binary order, the order of `COLLATE "C"`), never in posting order.
8. A balance outside the `domain/money` range is `:amount_range`; a wallet whose new balance
   would be below zero is `:insufficient_funds`.
9. Insert the postings, add each amount to its account's balance, increment its `version` by
   one and store the new balance on the posting.

`reverse/3` checks its shape (`operation_id` equal to `reverses` is `:invalid`), then
`:in_transaction`, then in one transaction the isolation check and its own identity (steps
3–4). Then `reverses` unknown to the tenant is `:unknown_operation`, a reversal is
`:not_reversible`, and an operation already reversed by another ID is `:already_reversed` (the
unique `reverses` key decides a race; the insert names no conflict target, so an equal request
racing on both keys is still `{:ok, :duplicate}`). It skips step 5: a reversal of postings in a now-retired
currency is accepted. Step 6 applies to the negated postings, and then an accounts' currency
identity that the journal's registry holds in no version is `:registry` (the membership that
`post/3` checks in step 1, read as `balance/3` reads it). Steps 7–9 follow, so a reversal that
would take a wallet below zero is `:insufficient_funds`.

`balance/3` and `history/3` check the shape, then `:in_transaction`, then run one read under
the tenant scope (no isolation check).

A refusal commits nothing, so a retry of a refused operation is evaluated again. A database
failure, including a lost connection, is `{:error, :unavailable}` and says nothing about whether
the operation committed; a retry with the same `operation_id` and request is safe.

### Request digest

The stored digest is SHA-256 of the canonical encoding below. A field is
`<<byte_size(name)::32, name, byte_size(value)::32, value>>` (big-endian lengths). The encoding
is the ASCII tag `elzoo-journal-request/1` followed by fields in this order:

- post: `kind` = `post`, `operation_id`, `actor_ref`, `reason`, `postings`. The value of
  `postings` is the concatenation of one `posting` field per posting in byte order of
  `account_id`, whose value is the fields `account_id`, `alpha`, `numeric`, `minor_unit` and
  `minor_units` (integers as decimal ASCII, `-` for a negative).
- reverse: `kind` = `reverse`, `operation_id`, `reverses`, `actor_ref`, `reason`.

Amounts enter as their currency identity and minor units, not their registry version or
status, so a retry re-parsed under a newer registry version is still a duplicate; posting order
does not change the digest. A field that a later in-place version adds as optional is appended
only when present, so existing digests, and the duplicates they decide, stay equal.

## Consumer Needs

- PostgreSQL and READ COMMITTED, the server default. `transact/3` takes no isolation option
  and runs `set_config` first, so the Piece cannot set the level: it checks it and refuses
  every write with `:isolation` under another level (for example a role or database whose
  `default_transaction_isolation` is `repeatable read`).
- The migration runs as the table owner; the application connects as a non-owner role without
  `BYPASSRLS` or superuser, with the grants above.

## Limits

- The `state/tenant-isolation` limits apply: the table owner can turn forcing off, disable row
  security or drop the policies, and a superuser or `BYPASSRLS` role ignores them, so
  production connects as a non-owner, non-bypass application role. The consumer Repo's query
  telemetry still receives the scope parameters (the tenant).
- READ COMMITTED is a consumer Need that the Piece checks but cannot set.
- One currency per operation and no exchange; a cross-currency transfer is two operations
  through accounts the host chooses.
- History and balances are bounded reads, not reports.
- The journal tables are Piece-owned and are not captured by `state/audit-log`.
- A database failure leaves the outcome to a retry with the same ID.
- Every call first checks the journal value's registry: it is the compiled default (`===`
  `Elzoo.Money.Registry.default/0`) or a genuine checked value (`Elzoo.Money.Registry.valid?/1`,
  constant time), else `:invalid`. Each registry resolution, by `Elzoo.Money.parse/2`,
  `current_status/2` or `from_minor_units/3` (in `open_account/3`, `post/3`, `reverse/3`,
  `balance/3` and `history/3`), takes constant time while the journal value holds the compiled
  default itself or a checked value. A copy of the default (for example one read back from ETS)
  is equal, so it passes, but it is compared in full by that check and on each such resolution
  (about 30–45 µs each in one local session). The unit is the resolution, not the call: for
  example, `history/3` resolves twice per returned entry (its amount and balance), and
  `balance/3`, `history/3` and `reverse/3` resolve at most once per held version to find the
  account's currency.
- After a code upgrade of `Elzoo.Money.Registry`, a journal value built earlier holds the old
  registry. A default one that no longer equals the new default is refused with `:invalid` on
  every call. A custom one holds a checked value and has its `domain/money` limits: it works only
  with the code that made it (after a purge of that code every call refuses it with `:invalid`).
  So the host builds every journal value again with `new/1` after such an upgrade, and does not
  send one between nodes. Like any checked value, one decoded from untrusted bytes with
  `:erlang.binary_to_term/2`, `:safe` included, can be accepted, so the host never decodes a
  registry from untrusted bytes.
- The Piece emits no telemetry event and has no process; the consumer owns the Repo, the
  migrations and the roles.

## Changes

- **2026-12-23:** adds `operation/3`, a read of one operation by its key with its postings,
  `actor_ref`, `reason`, `reverses` and `reversed_by`. Read-only, under the same tenant scope,
  grants and Needs as `balance/3` and `history/3`; no schema change and no change to an
  existing function. One statement snapshot: absence does not rule out a write still in
  flight. Not breaking.
- **2026-12-15:** Runtime SQL array and scalar casts in `Elzoo.Journal` now qualify
  `pg_catalog` types (`::pg_catalog.text[]`, `::pg_catalog.numeric[]`, `::pg_catalog.int8[]`,
  and `::pg_catalog.text`) so `pg_temp` domains on the default `search_path` cannot shadow
  them. Not breaking; no migration required.
- **2026-12-13 (breaking):** every call checks the journal value's registry by the rule of
  `new/1`: the compiled default itself or a genuine checked value of
  `Elzoo.Money.Registry.check/1`. Before, any map with a `versions` list and a `snapshots`
  map passed, and `reverse/3` wrote with it. So a journal value that holds the compiled default
  of an earlier code revision, kept across a code upgrade that changed
  `Elzoo.Money.Registry.default/0`, is now `:invalid` on every call; before, it was walked on
  each registry resolution. And `reverse/3` refuses, with `:registry` and nothing committed, a
  reversal whose accounts' currency identity the journal's registry holds in no version (it
  resolves the identity at most once per held version, as `balance/3` does); before, it posted
  the negation. **To move:** build every journal value with `new/1`, never update its registry,
  and build it again with `new/1` after a code upgrade of `Elzoo.Money.Registry`; reverse with a
  journal whose registry holds the account's currency (a registry is append-only, so one that
  opened the account holds it).
- **2026-12-14 (breaking):** An unstarted or stopped Ecto Repo now returns
  `{:error, :unavailable}` from `repo.in_transaction?()` and inside `TenantIsolation.transact/3`
  instead of raising Ecto's lookup `RuntimeError`. Non-Repo modules and unrelated exceptions
  still raise. **To move:** handle `{:error, :unavailable}` rather than rescuing Ecto's Repo
  lookup error.
- **2026-12-14 (CVE-2018-1058 DDL hardening, existing-install note):** `Journal.Migration.install/1`
  now qualifies `OPERATOR(pg_catalog.<>)` and `0::pg_catalog.numeric` in the
  `elzoo_journal_postings.minor_units` `CHECK` constraint so `numeric <> integer` cannot resolve
  via an untrusted schema in `search_path`. Existing databases installed by earlier revisions keep
  their earlier `CHECK` constraint definition until upgraded. **To move on an existing install:**
  as the table owner, drop the existing `minor_units` `CHECK` constraint on
  `elzoo_journal_postings` and add
  `CHECK (minor_units OPERATOR(pg_catalog.<>) 0::pg_catalog.numeric)`.
- **2026-12-13:** adds `valid?/1`, the per-call value check without a query, so a caller
  that holds a journal value finds a stale one before any work. Not breaking.
- ELZ-416 (2026-11-26): the server this Piece states and is tested on moves from
  PostgreSQL 16 to PostgreSQL 19; its tests now require a PostgreSQL 19 server.
  A host on an older server upgrades to PostgreSQL 19 before taking this
  revision. No code or API change: only the module documentation names the new
  server and the README names the current provider pins.
