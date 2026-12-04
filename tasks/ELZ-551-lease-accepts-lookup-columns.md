# ELZ-551 — state/lease: accept integration/sql's lookup columns, in exactly their known definitions

- Dependencies: ELZ-454

Closes #1330.

ELZ-455's Dependencies line names this task, so a prefix that ELZ-455 makes run `LookupMigration` is not refused by the lease.

ELZ-525 (published, open) changes the same OD-1a check in `lib/elzoo/lease/postgres.ex`, and also
`README.md` and `piece.json`. Under the disjoint-paths rule it follows this task: its Dependencies
line names this task. The new group is compared through the same catalog reads and the same
equality as the v1 pins, so ELZ-525's change (reading the catalog with `quote_all_identifiers` off)
covers it together with them.

## Outcome and scope

A change of the ready Piece `state/lease` under its existing ID, in its PostgreSQL Adapter only.
`Elzoo.Lease.Postgres` pins the exact column and constraint set of `integration/sql` migration
version 1 (OD-1a, `lib/elzoo/lease/postgres.ex` `@records_columns`, `@records_constraints` and
`compare_shape/3`) and returns `{:error, {:schema, detail}}` on anything else, at `new/1` and before
every lease statement. ELZ-454 adds the optional `Elzoo.DurableLog.Postgres.LookupMigration`. It
gives `elzoo_log_records`:
- the nullable column `lookup_key text`;
- the CHECK `elzoo_record_lookup_key_bounds`;
- the partial unique index `elzoo_log_records_lookup_key` on `(stream, lookup_key) WHERE lookup_key
  IS NOT NULL`.

On such a prefix the lease refuses. Lease rows stay valid there:
- the lease's insert names its columns and leaves `lookup_key` `NULL`;
- the key is outside the record digest;
- the CHECK admits `NULL`;
- the index ignores `NULL` keys;
- the lease's reads do not read the column.

Confirm on the base you start from (ELZ-454 merged) that `LookupMigration` has these three objects,
and that the PostgreSQL 19 rendering of the CHECK is
`CHECK (((lookup_key IS NULL) OR ((octet_length(lookup_key) >= 1) AND (octet_length(lookup_key) <= 512))))`.
If either differs, stop and ask.

1. **One optional group.** `compare_shape/3` keeps the exact pin of migration v1 for both tables,
   including the PostgreSQL 18+ `NOT NULL` rows of the required columns. It also knows one named
   optional group on `elzoo_log_records`:
   - the column `{"lookup_key", "text", "YES", nil}`;
   - the constraint `{"elzoo_record_lookup_key_bounds", "c", <the rendering above>}`.

   The group is accepted only as a whole and only in exactly these definitions. They are compared
   as the v1 pin is: the column through its `information_schema.columns` triple (`data_type`,
   `is_nullable`, `column_default`), and the CHECK through `pg_get_constraintdef(oid)`, byte for
   byte against the rendering above. Never compare against the migration's source text, and do not
   normalise either side. The same catalog read also takes `is_generated`, `is_identity` and
   `domain_name`, and every pinned column, of migration v1 and of the group alike, must be plain:
   `is_generated` `NEVER`, `is_identity` `NO`, `domain_name` NULL. The triple cannot tell a
   generated column, an identity column or a column of a domain type from a plain one, and each
   of them can give a lease row a value the lease does not supply (a generated or domain-default
   `lookup_key` would key every lease row). A column that is not plain equals no pin and is
   reported under `unexpected` with those three facts. For a pinned v1 column its plain pin is
   then also reported under `missing`; for `lookup_key` it is not, because the group is not whole
   and so is not expected (the group's present members are reported under `unexpected`, as below).
   The constraints are read with `search_path` pinned to `pg_catalog` for that one statement and
   the caller's value set back after it, because `pg_get_constraintdef` names a function bare when
   the session's path finds it: a function outside `pg_catalog` (a schema's own `octet_length`
   ahead of it) then renders schema-qualified and equals no pin, and the session's `search_path`
   is unchanged. Both catalog reads qualify every relation, function, type and operator they
   use with `pg_catalog` (`pg_catalog.pg_constraint`, `pg_catalog.set_config`,
   `OPERATOR(pg_catalog.=)` and the like), or name `information_schema.columns` with its
   schema: a statement is parsed under the caller's path before any pin runs, so an unqualified
   name could resolve to a temporary relation of the lease's session or to an object of a schema
   ahead of `pg_catalog`. This covers the reads' own name resolution and the function and
   operator bindings of the pinned CHECKs, not every rendered value: a temporary type of the
   lease's session stays visible ahead of `pg_catalog` when a type is rendered (a temporary type
   named `text` makes a column render as `pg_catalog.text`), which can only fail closed. When both are
   present and exact, neither is reported. In every other case each present member of the group is
   reported under `unexpected`, and the shape is refused:
   - only one member present;
   - a column of that name with another type, nullability or default;
   - a constraint of that name with another type or definition;
   - a `NOT NULL` constraint row for `lookup_key` on PostgreSQL 18+.

   Every other extra column or constraint is refused as today. The detail keeps its shape
   (`%{version: 1, heads: ..., records: ...}` with `missing`/`unexpected`), and `version` stays 1.
2. **Indexes.** The check reads no index, as today. The lease's rows do not depend on the lookup
   index, because they hold `NULL` keys. Do not add an index read.
3. **Documents.**
   - README "OD-1 Option L schema dependency": name the optional lookup group and that it is
     accepted only whole and exact.
   - `piece.json`: the `contract`/`limits` sentence that says "any other table shape", and a
     `grounding` claim for the new test.
   - A `## Changes` entry. A shape that was refused (a prefix with the lookup group) is now
     accepted. Two shapes that were accepted before are now refused by `new/1` with
     `{:error, {:schema, detail}}`, and the entry names both with what the operator does:
     a pinned v1 column altered by hand into a generated, identity or domain column, with the
     type, nullability and default of the pin (no migration of `integration/sql` makes one; to
     move, restore the columns of migration version 1); and a v1 CHECK, `elzoo_head_bounds` or
     `elzoo_record_bounds`, that binds a function or operator outside `pg_catalog` which the lease
     session's path found bare. The unqualified v1 migration of `integration/sql` makes such a
     CHECK when it runs under a path with an application schema ahead of `pg_catalog` that holds a
     same-signature `octet_length` or comparison operator (`>=`, `<=`, `>` or `=`); to move, drop
     and re-add that CHECK under a path where `pg_catalog` comes first, so that it binds the
     built-in function or operator. A v1 migration made with the built-in bindings is unaffected.
     A lookup CHECK bound the same way is refused as a look-alike (item 2); no lookup prefix was
     accepted before, so it is not a breaking change. The migrations' DDL is not changed by this
     task.

Files changed in `state/lease`: `lib/elzoo/lease/postgres.ex`,
`test/elzoo/lease_postgres_test.exs`, `test/elzoo/lease_test.exs` (only if the pure
`compare_shape/3` cases go there), `test/support/lease_test_helper.exs` (only for a migration
module that runs `LookupMigration`), `README.md`, `piece.json`. No change to `integration/sql`.

Paths: `pieces/state/lease/**`, its `entries` row in `docs/plans/release-plan.json`
(`manifest_sha256` and `note` equal to `contract`; primary `job` kept), and the generated index
files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

1. **A prefix with the lookup migration is accepted.** On PostgreSQL 19, a prefix with `Migration`
   and then `LookupMigration`:
   - `Lease.new/1` returns `{:ok, _}`;
   - `claim/4`, `renew`, `release`, `seize/5`, `claim_expired`, the holder's `write/4`, the reads,
     `confirm/2` and `complete/4` behave as on a prefix without it;
   - every lease record row written there has `lookup_key` `NULL`;
   - a keyed record that the event log's `Writer` appends on another stream of the same prefix
     (`Writer.append/4` with a `lookup_key`, through a `Writer` started on that Store and stream)
     is found by the Store's lookup and leaves the lease working; the reads include `status`,
     `hold` and `retention_bound/2`, and `confirm/2` runs on a claim whose reply was lost after its
     commit;
   - the production catalog read returns all eight fields of every column row;
   - through a session whose `search_path` names another schema ahead of `pg_catalog`, the lookup
     prefix is accepted and that session's `search_path` is unchanged afterwards; it is also
     accepted when that schema holds a same-signature `pg_get_constraintdef` that strips the
     schema from the `octet_length` binding, a `set_config` that never pins, or an always-true `=` on `name`, and when the
     lease's session holds a temporary view named `pg_constraint`.

   Negative control, recorded and reverted: the optional group removed from `compare_shape/3` (the
   base behaviour) fails this case with `{:error, {:schema, _}}`.
2. **A look-alike is refused.** Each case below, made by DDL on a prefix with `Migration` only,
   gives `{:error, {:schema, detail}}` from `new/1` and from a lease operation, writes nothing,
   and reports the member under `unexpected`:
   - a `lookup_key` column of type `bytea` together with the exact CHECK;
   - a `lookup_key text` with a CHECK of that name and another bound (1..1024);
   - a `lookup_key text` with no CHECK;
   - the exact CHECK's name on another column's condition, with no `lookup_key`;
   - a `lookup_key text` with the exact CHECK added `NOT VALID` (its rendering ends in ` NOT VALID`);
   - each column fact changed alone, with the exact CHECK: `lookup_key text NOT NULL` (no default),
     `lookup_key text DEFAULT 'zz'` (nullable), `lookup_key text GENERATED ALWAYS AS (kind) STORED`
     and the same `VIRTUAL`, and a `lookup_key` of a domain over `text` with a default;
   - a CHECK of the exact text bound, through the session's `search_path`, to a schema's own
     `octet_length(text)` ahead of `pg_catalog`, read through a session with that path; a lease
     built on that prefix before the change is refused afterwards too, and neither table gains
     a row; in that schema a same-signature `pg_get_constraintdef` that strips the
     schema from that binding, a `set_config` that never pins, an always-true `=` on `name`, and a temporary view
     named `pg_constraint` in the lease's session each leave that CHECK refused;
   - `elzoo_head_bounds` of the exact text re-added through the session's `search_path` so that
     it binds a schema's own `>=(bigint, integer)` ahead of `pg_catalog`: refused, the heads
     CHECK under `unexpected` with `OPERATOR(<schema>.>=)` in its rendering and its pin under
     `missing` (a v1 CHECK, so its pin is expected); a lease built on that prefix before the
     change is refused afterwards too, and neither table gains a row.

   Each case of this item gives `{:error, {:schema, detail}}` from `new/1`; the cases in which
   the real lookup prefix is accepted beside a hostile object are in item 1. Each look-alike
   of the lookup group asserts the exact names under `unexpected` and an empty `missing`; the
   v1 operator case has the v1 pin under `missing`, as above. The domain
   case's CHECK uses the same SQL expression, but its catalog rendering adds a cast
   (`octet_length((lookup_key)::text)`), so it is refused by the CHECK as well as by the
   column; the pure domain case isolates the column fact.

   Negative controls, recorded and reverted:
   - one control per column fact, each ignoring that fact alone (type, nullability, default,
     `is_generated`, `is_identity`, `domain_name`): each fails the case that changes that fact
     (the pure case where the live one is also refused by the CHECK's rendering, as for a domain,
     whose CHECK renders a cast);
   - reading the constraints without pinning `search_path` fails the `search_path` cases;
   - the catalog statement with its names unqualified fails the hostile-reader cases, and with
     only its operators unqualified it fails the `=` operator case;
   - the column compared by name only fails the type, nullability and default cases;
   - the CHECK compared by name only fails the bound case and the `NOT VALID` case;
   - the group accepted member by member, not as a whole, fails the column-only case.
3. **An unknown extra column is still refused.** A prefix with `LookupMigration` and then
   `ALTER TABLE ... ADD COLUMN extra integer` on `elzoo_log_records` (and, separately, on
   `elzoo_log_heads`) is refused with `extra` under `unexpected`. So is an extra constraint of
   another name. Negative control, recorded and reverted: a rule that accepts any nullable extra
   column fails this case.
4. **Pure comparison.** `compare_shape/3` cases for server versions 170000 and 190000:
   - exact v1 with and without the group: `:ok`;
   - the group with a `NOT NULL` row for `lookup_key` (190000): refused;
   - each look-alike of item 2 as catalog rows: refused, each present member under `unexpected`;
   - with the exact CHECK, a generated, an identity and a domain `lookup_key` row, each changing
     one fact: refused, the column under `unexpected` with its three facts and the CHECK under
     `unexpected` with it; a v1 column marked as an identity column: refused, under `unexpected`
     with its facts and its plain pin under `missing`;
   - plain rows that carry the three facts (`NEVER`, `NO`, NULL): accepted as four-field rows
     are. The four-field form is supported for pure fixtures (the ELZ-416 cases and the synthetic
     lookup cases); the production read always returns eight fields (Acceptance 1). The
     shadowed-function case and the v1 operator-binding case are live cases only: their name
     resolution and session behaviour cannot be shown with catalog rows.
5. **Existing tests pass unchanged.** LS23, its post-construction refusals, and the ELZ-416
   PostgreSQL 18+ `NOT NULL` cases. The dependent ready Pieces' tests that the small gate selects
   (`workflow/run`, `workflow/run-resource`, `workflow/run-approval-release`, `assembly/run-engine`,
   `assembly/run-host`) pass unchanged.
6. **Evidence.**
   - Run `mix test pieces/state/lease/test` against PostgreSQL 19 and `git diff --check`, and
     record the commands and exit codes.
   - The small gate is the hosted `check-piece` run on the exact head (`AGENTS.md` section 5).
   - It is a fail-closed schema rule on durable state: the full independent review of section 6 and
     the automated review pass (or its authorized replacement) before the merge queue.

## Limits

- Only the lookup group of ELZ-454 is known. Any later optional extension of the Store tables needs
  its own named group in a task of its own.
- The lookup index is not checked. A prefix with the column and CHECK but without the index is
  accepted by the lease. The lease's rows do not depend on that index, and the Store's own lookup
  and duplicate check are `integration/sql`'s concern.
- The CHECK is compared in its PostgreSQL 19 rendering, the server this Piece states. Another
  rendering fails closed, as the v1 pin does today.
- The check reads columns and constraints only. It never read triggers, rules, row-level security
  policies or collations, and it still does not: a trigger can rewrite any column a lease row
  writes, the lookup column included, as it could before. Keeping such objects off the Store's
  tables is the owner's. Column order is not compared: the lease's statements name their columns.
- The two catalog reads qualify their own names; the lease's other statements resolve their
  names under the session's `search_path`, as before. Hostile objects ahead of `pg_catalog` on
  the lease's session path, or temporary objects in its session, are the owner's to keep away,
  as triggers are.
- With `quote_all_identifiers` on, the catalog renders quoted names and types, so every prefix,
  with or without the group, is refused alike (fail closed). ELZ-525 reads the catalog with it
  off; the group goes through the same read and comparison.
