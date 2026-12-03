# ELZ-453 — state/event-log: indexed lookup key on records and a head-start Writer

- Dependencies: ELZ-452

Part of the fix for #1125 (closed by ELZ-455).

## Outcome and scope

Change `pieces/state/event-log/**` under the existing Piece ID
`state/event-log`. Additive: existing records, calls, Stores and Writers keep
their behaviour. This gives `assembly/durable-job` a uniqueness check whose
cost does not grow with the number of keys in a stream, and a Writer that
does not replay a stream whose fold state it does not need.

1. **Lookup key on a record.** A keyed record carries the map entry
   `:lookup_key`; it is **not** a new field of the `Elzoo.DurableLog.Record`
   struct, whose fields stay as they are (adding a struct field changes every
   Record term: persisted Record terms such as the frozen rows of
   `assembly/run-engine` stop comparing equal, and `assembly/checked-command`,
   which checks the exact keys of `Map.from_struct/1` of a row, refuses every
   request). An unkeyed record is exactly the struct it is today. Code reads
   the key only from a value that is not pattern-matched as `%Record{}` (for
   example a helper taking a plain map, a Store reply, or a `%{lookup_key:
   key}` map pattern), because the Elixir 1.20 type checker warns on
   `.lookup_key` and on `Map.get/2` of a `%Record{}`-typed value, and
   warnings are errors at the root (`mix.exs`). A key is a
   binary of 1..512 bytes, valid
   UTF-8, without NUL. It is **not** part of `canonical_bytes/1` or
   `digest/1`: digests of every existing and new record are unchanged, so a
   Store can add keys to existing rows by a migration. `Writer.append/4`
   accepts `{kind, version, payload, lookup_key}` beside
   `{kind, version, payload}`. A Store whose module does not export `lookup/3`
   (item 2) cannot keep keys: the Writer refuses a batch with a keyed record on
   it with `{:rejected, :lookup_unsupported}` and writes nothing, so no Store
   (for example integration/sql before ELZ-454) can commit a keyed record and
   drop its key. A Store that exports `lookup/3` but cannot store keys refuses
   the append itself (item 2). `preflight/3` refuses an invalid key, or two
   records of one batch with the same key, with
   `{:rejected, :invalid_lookup_key}`. New `Elzoo.DurableLog.record_tuple/1`
   gives a record's preflight tuple with its key when set; the Memory append
   (today it reduces records to 3-tuples, `memory.ex` `append_preflight/5` and
   `execute(:append, ...)`) uses it, so a duplicate key within one batch is
   `{:rejected, :invalid_lookup_key}` also when the Store is called directly.
   Across batches the reason is `{:rejected, :duplicate_lookup_key}` (item 2).
2. **Store operation `lookup(store, stream, key)`**, an optional callback of
   `Elzoo.DurableLog.Store`: `{:ok, row}` for the committed record of
   `stream` with that key (at or below the head revision, above `low_water`;
   a staged uncommitted tail is never returned), `{:ok, :absent}`, or
   `{:error, reason}`. A Store that implements it also refuses an append whose
   key is already held by a committed, unpruned record of the same stream with
   `{:rejected, :duplicate_lookup_key}` and writes nothing; the CAS check comes
   first (a stale `expected` is a conflict). Retention frees the keys of the
   records it deletes. `Store.classify_write/2` accepts
   `:invalid_lookup_key`, `:duplicate_lookup_key` and `:lookup_unsupported`
   (a Store that cannot store keys, for example a database without the
   lookup migration; Memory never returns it) from any Store. `Store.read/3`
   (today it accepts only the `:unavailable`, `:malformed` and
   `:caller_transaction` errors, `store.ex` `read_reply?/2`) accepts a
   `:lookup` reply `{:ok, row | :absent}` and `{:error, :lookup_unsupported}`.
3. **`Elzoo.DurableLog.lookup(store, stream, key, fold, limits)`**: calls the
   Store and validates the row (`validate_row/3`, same stream, same key).
   Returns `{:ok, row}`, `{:ok, :absent}`, `{:error, {:damaged, reason}}` for a
   row that fails validation, `{:error, :lookup_unsupported}` when the Store
   module does not export `lookup/3`, `{:error, :invalid_lookup_key}` for an
   invalid key or stream (before any Store call), or the Store's
   `{:error, reason}`.
4. **Memory provider.** Holds an index `{stream, key} -> sequence`, maintained
   by `append` and `retain`, so `lookup` and the duplicate check are map
   lookups. `read` and `read_at` return the stored record with its
   `lookup_key`.
5. **Head-start Writer.** `Writer.start_link/1` option `start: :head`
   (default `:replay`): `init` reconciles and repairs a torn staged tail as
   today, then reads only the head and starts at `cursor:
   {head.revision, false, []}` with `fold.initial` as the model, without
   reading earlier records, and after each of its appends it keeps no `seen`
   index (it never replays a record below its cursor again), so its state
   does not grow with the records it writes. A conflict re-reads the head the
   same way. The head read and the read above it are two Store calls, so
   other writers can commit between them; the Writer then starts from the
   head that the read above it returns (it reads above that head again,
   until the two agree, at most 16 times, and stops with
   `{:storage, :unavailable}` otherwise), and never replays a committed record
   at or below its cursor, which it could not tell from damage without a
   witness. It is
   refused with `:invalid_start` together with `:checkpoint`. Such a Writer
   does not detect damage in records written before it started; that is
   stated in the README.
6. **Conformance.** New `Elzoo.DurableLog.Conformance.lookup_checks/0`,
   separate from `checks/0` (which every Store must pass, so an existing
   provider is not failed by it), for a Store exporting `lookup/3`: lookup of
   a committed key, an absent key and another stream; duplicate refusal across
   batches (`:duplicate_lookup_key`), within one batch and for an invalid key
   (`:invalid_lookup_key`); conflict before duplicate, and concurrent
   same-key appends commit once; an append rolled back by the `:rollback`
   fault hook is invisible to lookup; a key freed by retention (the pruned
   record reads `:absent` and the key can be appended again).
7. **Documents.** `README.md` and `piece.json` (`contract`, `limits`,
   `grounding`); a `## Changes` entry: additive, nothing to move; a
   third-party Store needs `lookup/3` only for a consumer that uses lookup
   keys.

Files changed in `state/event-log`: `lib/elzoo/durable_log.ex`,
`lib/elzoo/durable_log/codec.ex`, `lib/elzoo/durable_log/store.ex`,
`lib/elzoo/durable_log/memory.ex`, `lib/elzoo/durable_log/writer.ex`,
`lib/elzoo/durable_log/conformance.ex`, the tests under
`test/elzoo/`, `README.md`, `piece.json`. The `retain` anchor rule is
unchanged; only the key index follows the deleted records.

Paths: `pieces/state/event-log/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- `lookup_checks/0` of item 6 passes on Memory, in both `append_visibility`
  modes.
- Digest stability: a record with a `lookup_key` has the same
  `canonical_bytes/1` and `digest/1` as the same record without one.
- Cost: on Memory with 1 and with 20,000 keyed records in a stream, one
  `lookup` and one keyed append each perform a bounded number of map
  operations (asserted by reductions of the Store process within a fixed
  factor), not a scan.
- Head-start Writer: started on a stream of 5,000 records it issues one head
  read and one `read` from 5,001 (the read above the head that finds a staged
  torn tail) and no `read` of records 1..5,000 (counting Store); `append/4`
  then commits at 5,001; a conflict caused by another writer re-reads the head
  the same way and the retry commits; after its appends its replay state holds
  an empty `seen` map; a torn staged tail is repaired as with `:replay`;
  `start: :head` with `:checkpoint` stops with `:invalid_start`.
- A keyed `Writer.append/4` on a Store whose module does not export
  `lookup/3` returns `{:rejected, :lookup_unsupported}` and the head is
  unchanged; an unkeyed append on the same Writer commits.
- A deterministic interleaving (a test Store that commits one, and in a
  second case three, records of another writer between the head read and
  the read above it) starts the head-start Writer, undamaged, at the new head
  and the next keyed append commits; the same interleaving on the conflict
  path keeps the Writer running at the new head. Both cases fail on
  d1a5eab2.
- Existing event-log tests pass unchanged, and the tests of every ready Piece
  that depends on `state/event-log` pass (in particular
  `assembly/checked-command`, `domain/kill-switch`,
  `workflow/tenant-lifecycle` and the frozen rows of `assembly/run-engine`,
  which a new Record struct field breaks).
- Negative controls, recorded and reverted: put `lookup_key` into
  `canonical_bytes/1` (digest stability fails); drop the duplicate check in
  Memory (the duplicate conformance case fails); let the head-start Writer
  replay (the counting test fails).
- Run `mix test pieces/state/event-log/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report the
  commands and exit codes. Durable-state Piece: local small gate, full
  independent review, green exact-head hosted `check-piece` and the automated
  review pass (or its authorized replacement) before the merge queue.
