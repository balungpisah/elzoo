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
   normalise either side. When both are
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
   - A `## Changes` entry. It is not breaking: a shape that was refused is now accepted, and
     nothing accepted is refused.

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
   - a keyed record that the Store appends on another stream of the same prefix
     (`Writer.append/4` with a `lookup_key`) leaves the lease working.

   Negative control, recorded and reverted: the optional group removed from `compare_shape/3` (the
   base behaviour) fails this case with `{:error, {:schema, _}}`.
2. **A look-alike is refused.** Each case below, made by DDL on a prefix with `Migration` only,
   gives `{:error, {:schema, detail}}` from `new/1` and from a lease operation, writes nothing,
   and reports the member under `unexpected`:
   - a `lookup_key` column of type `bytea` together with the exact CHECK;
   - a `lookup_key text NOT NULL DEFAULT ''`;
   - a `lookup_key text` with a CHECK of that name and another bound (1..1024);
   - a `lookup_key text` with no CHECK;
   - the exact CHECK's name on another column's condition, with no `lookup_key`;
   - a `lookup_key text` with the exact CHECK added `NOT VALID` (its rendering ends in ` NOT VALID`).

   Negative controls, recorded and reverted:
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
   - each look-alike of item 2 as catalog rows: refused with the same detail as on the server.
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
