# state/event-log

Validated canonical append/replay (work linear in the rows) and conservative Store confirmation boundary, owning Writer shell with a model query, an explicit checkpoint hook with a documented Writer.checkpoint/4 call and an optional head start, optional record lookup keys with a Store lookup, and volatile Memory test double. Selected supplied-decision count_step laws only; no storage engine or delivery guarantee.

## Copy and providers

Select `state/event-log` with `mix elzoo.take`; the dependency-closed copy is
owned by the consuming application, without Elzoo.Application. See
[consuming](../../../docs/consuming.md). Piece dependencies: none.
Providers: `cure`, `elixir`, `otp`; exact versions,
source lists and claim-level grounding are in [piece.json](piece.json).
Cure is a build-time compiler; the compiled replay runs without Cure.Compiler.

## Boundary and limits

- Memory is volatile. No disk/fsync/replication, WAL, lease, tamper evidence or exactly-once claim.
- L1a–L5 cover count_step with supplied decisions only, not classify, refold equivalence, reducers, the Elixir shell or providers.
- Absence never proves non-commit; indeterminate writes stop the Writer. Unknown reconciliation requires deliberate fresh-nonce CAS or read-only inspection.
- Revisions/sequences are nonnegative signed-bigint values; versions/positions are positive signed-integer values; stored text is UTF-8 without NUL.
- Checkpoint support is optional and requires state/checkpoint; no checkpoint dependency is needed for replay, Store, Memory or ordinary Writer use. The Writer's :checkpoint option names its functions (ELZ-452, same ID): %{fold_version, decode, recover: &Elzoo.Checkpoint.recover/5, take: &Elzoo.Checkpoint.take/4}, and the Writer then calls only those. No option, or checkpoint: nil, starts a Writer without checkpoints; any other value, among them the older %{fold_version, decode} shape (ELZ-459), an option with only one of recover/take, a wrong arity, a missing decode, or a fold_version that is missing or outside 1..2,147,483,647 (the versions a checkpoint can hold), stops init with :invalid_checkpoint. Writer.checkpoint(writer, stream, version, encode) (ELZ-459) is the documented call for the {:checkpoint, stream, version, encode} message that Elzoo.Checkpoint.take/4 sends to a Writer pid (GenServer's 5,000 ms default limit): on a Writer started without :checkpoint (or with checkpoint: nil) it replies {:rejected, :checkpoint_not_configured} for any stream, and the Writer keeps running; on a configured Writer it replies {:rejected, :invalid_stream} for another stream and otherwise what the option's take replies; an indeterminate write stops the Writer as before. The Writer has no snapshot/1 (ELZ-459): read the model with Writer.query/3.
- Store-only reason :caller_transaction (ELZ-032, same ID): the shell accepts the Store reply {:rejected, :caller_transaction} and the read error :caller_transaction, and confirm/5 returns {:unknown, :caller_transaction}. A third-party Store returning that reply was classed indeterminate before and is rejected now. The ID is kept because the change is strictly additive: the shell already trusts Store-only rejection reasons (:torn_repair_unsupported, :unfenced_tail), the value adds no new trust relationship, it is the only way to restore the integration/sql Contract without returning indeterminate, Memory never produces it, and no in-repo consumer matches the reasons exhaustively.
- Retention deletes the checkpoints it leaves unusable (ELZ-427, same ID): a committed Memory retain(stream, expected, through, nonce) moves the stream's low_water to through and, in one state update, deletes its records and acked outbox items at or below through (through the new low_water) and its checkpoints of every fold version strictly below through (strictly below the new low_water); checkpoints at or above the new low_water and those of other streams stay. A refused or conflicting retain, including an exact retry of a committed one, deletes nothing. put_checkpoint below the stream's low_water returns {:rejected, :checkpoint_below_low_water} and writes nothing, also for a key that retention deleted; Store.classify_write/2 accepts that reason from any Store (a third-party Store returning it was classed indeterminate before). A deleted checkpoint reads {:ok, :absent}, latest_checkpoint no longer returns it, and confirm_checkpoint/2 returns {:unknown, :unfenced}, which does not prove that the put failed: resolve a checkpoint receipt needed for Writer reconciliation before retaining past its anchor.
- Writer.query(writer, fun, timeout \\ 5_000) (ELZ-452, same ID) runs fun.(model) inside the Writer and replies with its result only, so the caller copies the answer, not the replay state (model, cursor and the per-record seen index). A fun that raises, throws or exits replies {:error, :query_failed} and the Writer keeps its state; a value that is not a 1-arity function replies {:error, :invalid_query}. A slow fun blocks the Writer for its run time. replay/3 does work linear in its rows (ELZ-452; it evaluated length(rows) once per row before), the Writer joins its 1,000-row recovery pages once, and the Memory read walks only its stream's page.
- Lookup keys (ELZ-453, same ID, additive): a keyed record carries the map entry :lookup_key (not a Record struct field, so the fields of every record and every persisted Record term are unchanged), UTF-8 text of 1..512 bytes without NUL, outside canonical_bytes/1 and digest/1 (digests of every record are unchanged, so a Store can add keys to existing rows by migration; a caller that finds a row by key checks its payload). Code reads the key only from a value not pattern-matched as %Record{} (the Elixir 1.20 type checker warns otherwise). Writer.append/4 takes {kind, version, payload, lookup_key} beside {kind, version, payload}, and refuses a batch with a keyed record as {:rejected, :lookup_unsupported}, writing nothing, when the Store module does not export lookup/3 (a Store without lookup/3 cannot keep keys, so no Store reached through Writer.append/4 can commit a keyed record and drop its key; a Store that exports lookup/3 but cannot store keys, such as integration/sql without its lookup migration, refuses the append itself; a caller that calls Store.write/4 or a provider's append/5 directly must not pass keyed records to a Store without lookup/3); preflight/3 refuses an invalid key or two records of one batch with one key as {:rejected, :invalid_lookup_key}, also when a Store is called directly (record_tuple/1 keeps the key in the preflight tuple). The optional Store callback lookup(store, stream, key) returns the committed record holding the key (at or below the head, above low_water, never a staged uncommitted tail) or {:ok, :absent}; a Store implementing it refuses an append whose key a committed, unpruned record of the stream holds as {:rejected, :duplicate_lookup_key} after the CAS check, writing nothing, and retention frees the keys of the records it deletes. Store.classify_write/2 accepts :invalid_lookup_key, :duplicate_lookup_key and :lookup_unsupported from any Store (a third-party Store returning them was classed indeterminate before; Memory never returns :lookup_unsupported), and Store.read/3 accepts a :lookup reply {:ok, row | :absent} or {:error, :lookup_unsupported}. DurableLog.lookup/5 validates the returned row (validate_row/3, same stream, same key) and returns {:error, {:damaged, reason}} otherwise, {:error, :lookup_unsupported} for a Store module without lookup/3, or {:error, :invalid_lookup_key} for an invalid key or stream, before any Store call. Memory keeps a key index, so lookup and the duplicate check are map operations.
- Writer start: :head (ELZ-453, same ID, additive; default :replay): init reconciles and repairs a staged torn tail as before, then reads only the head and the row above it and starts at cursor {head.revision, false, []} with fold.initial as the model and no seen index, and keeps none after its appends, so its state does not grow with the records it writes; a conflict re-reads the head the same way. When other writers commit between the head read and the read above it, it starts from the head that read returns and reads above that again until the two agree: after the first read above the head it re-reads at most 16 times, then stops with {:storage, :unavailable} (at start, and as {:shutdown, {:storage, :unavailable}} after a conflict), so it never replays a committed record at or below its cursor. A read pruned past its head (another writer committed and retained in between) re-reads the head within the same budget. Such a Writer does not read, validate or fold records written before its start or by another writer, so it detects no damage in them and its model covers only its own appends; it is for streams whose fold state the caller does not need, for example appends decided by lookup/5. It is refused with :invalid_start together with :checkpoint.

## Evidence and operations

- `test/elzoo/durable_log_test.exs`: Finite D1–D6/D18 replay, seed/truncation, reducer failure and validation scenarios; selected-law compilation and both negative controls, not universal recovery proofs. ELZ-452: replay reductions for 16,000 rows stay under 7x those for 4,000 (linear; the per-row length(rows) gave about 12x).
- `test/elzoo/durable_log_memory_test.exs`: Volatile CAS, uncertainty/readback and staged-tail fault scenarios; ELZ-427: retention deletes the stream's checkpoints below through and keeps the rest, an exact retry and refused retention delete nothing, a put below low-water is refused through Store.write. ELZ-452: a paged read returns only its stream's rows in order, also after retention, and its reductions do not grow with 20,000 records of another stream. ELZ-453: a lookup key is outside the digest; lookup/5 returns the row, :absent, the lookup_key_mismatch or digest damage, :lookup_unsupported and Store unavailability; Memory lookup plus keyed append with 20,000 keys stays within 3x (+2,000) the reductions with one key; read, read_at and DurableLog.read return a keyed record with its lookup_key; :lookup_unsupported passes through Store.read/3, lookup/5 and Store.write/4 from a Store that has lookup/3 but cannot store keys; lookup/5 refuses an invalid key or stream as :invalid_lookup_key.
- `test/elzoo/durable_log_writer_test.exs`: Owning init, uniform damaged-seed refusal, conflict, indeterminate shutdown and post-commit failure scenarios. ELZ-452: query/3 replies with the fun's result, survives a raising, throwing or exiting fun and refuses a non-function; the explicit checkpoint hook is the only recover/take path, and an incomplete or malformed hook stops init. ELZ-459: Writer.checkpoint/4 and the {:checkpoint, ...} message reach the hook's take and reply alike, another stream is {:rejected, :invalid_stream}; the older two-key option shape, a keyword list, an atom and fold_version 2,147,483,648 stop init with :invalid_checkpoint, and fold_version 2,147,483,647 starts; on a Writer without :checkpoint both the call and the message reply {:rejected, :checkpoint_not_configured} and a later append commits; the compiled Writer exports no snapshot/1 and imports nothing from Elzoo.Checkpoint, and a raw :snapshot call is not answered with the replay state. ELZ-453: a keyed append on a Store without lookup/3 is refused with nothing written; a deterministic interleaving that commits one or three records of another writer between the head read and the read above it starts the head-start Writer undamaged at the new head, also on the conflict path; with sixteen moving re-reads the last allowed re-read succeeds, with seventeen the start stops with {:storage, :unavailable} and a Writer after a conflict stops with {:shutdown, {:storage, :unavailable}}; a read pruned past the head re-reads the head; start: :head over 5,000 records issues exactly a head read, a capabilities read and one read above the head at start and again after a conflict, and no other read, keeps an empty seen map, commits keyed appends and refuses duplicate and in-batch duplicate keys; it repairs a staged torn tail and is refused with :checkpoint or an unknown start.
- `test/elzoo/durable_log_domain_test.exs`: Core and Memory share the portable numeric/text domain; malformed/rejected cases.
- `test/elzoo/durable_log_conformance_test.exs`: K1–K11 against volatile Memory; named checks, error and missing-hook cases, not disk persistence. ELZ-453: lookup_checks/0 L1–L5 (committed key, duplicate refusal, conflict before duplicate with concurrent same-key appends at one revision and with racing writers that re-read the head, where the key check refuses seven of eight, rolled-back append invisible, key freed by retention) against Memory in both append_visibility modes.

- telemetry: **planned** — Damaged/torn states are returned values; no telemetry events emitted.
- config: **supported** — Start-time store, stream, fold specification and limits; no hot reconfiguration.
- control: **planned** — Writer supplies OTP start/stop only; no business pause/drain/resume contract.

See [ELZ-009](../../../docs/work/ELZ-009.md) for the binding result tables,
operator reconciliation paths, selected laws, provider comparisons and limits.
Proofs, finite tests, local monitored observations, upstream contracts and
consumer assumptions are distinct; no disk durability or exactly-once claim.

## Optional prefix identity

`DurableLog.read_with_prefix_identity(store, stream, from, limit)` returns
`{:ok, rows, head, identity}` from one committed snapshot. The public head
carries the same capabilities as `read/4`. Compare the opaque identity for
byte equality. Reuse a fully verified prefix through revision R only for the
same authoritative Store installation, stream and effective row visibility,
with equal identity, a head that covers R and a prefix intact after retention.
Committed replacement or removal invalidates identity even if the head stays
the same. A Store may invalidate conservatively. Ordinary appends at fresh
revisions and rolled-back mutations keep identity equal. Verify suffix rows,
carry the charges for reused rows, and recheck the head and identity before
answering.

A Store or wrapper without the callback returns
`{:error, :prefix_identity_unsupported}`. Any error leaves no reusable
identity. Ordinary `read/4` works with either provider.

## Changes

- **2026-12-10 (breaking):** Constant-size checkpoint boundary witness, atomic confirmation, per-stream prefix identity, and bounded replay pagination:
  - `Elzoo.DurableLog.Codec` checkpoint format advances to version 2 (`seen` stores only the single boundary witness `%{applied => digest}` or `%{}` at revision 0, fixed 42 bytes when non-empty; `seen` maps with other keys are rejected by `checkpoint_valid?/1`). **To move:** re-take checkpoints on unpruned streams before upgrading readers; streams already pruned under v1 checkpoints require a fresh cutover/re-initialization (see breaking proposal #1608).
  - `Elzoo.DurableLog.Confirmation.confirm/5` reads the full candidate range in one atomic Store call (`:read_at` for 1-row batches, `:read` for multi-row batches), strips `staged_tail`, returns `:superseded` when all committed rows in the candidate range carry rival nonces (failing closed with `{:unknown, :mismatch}` on mixed-nonce ranges), and returns `{:unknown, {:pruned, low_water}}` when pruned.
  - `Elzoo.DurableLog.Store.prefix_identity?/1` expects the 32-byte per-stream v2 token (`<<installation::128, global::signed-big-64, stream::signed-big-64>>`), replacing the 24-byte global token.
  - `Elzoo.DurableLog.Store` adds optional callbacks `checkpoint_snapshot/3`, `previous_checkpoint/5`, `pending_snapshot/3`, and `read_acks/2` (batch outbox status lookup implemented by `Memory` and `Postgres`, plus snapshot callbacks in `AuditLog.Store`); `Writer` caps `read_replay` pagination at 10,000 pages.

- ELZ-568 (#1440) adds the optional Store operation
  `read_with_prefix_identity/4`. Existing providers and readers continue to use
  ordinary `read/4`. Providers that implement attestation can expose it to
  readers that reuse a verified prefix.

- ELZ-459 (#1125): breaking for a caller of the removed parts. The Writer's
  `snapshot/1` and its `:snapshot` call are removed: read the model with
  `Writer.query(writer, & &1)`. The `:checkpoint` option must hold
  `fold_version`, `decode`, `recover` and `take`; the older two-key shape now
  stops `init` with `:invalid_checkpoint`: add `recover:
  &Elzoo.Checkpoint.recover/5, take: &Elzoo.Checkpoint.take/4` to it. The
  Writer no longer calls `Elzoo.Checkpoint` by name, so a `{:checkpoint, ...}`
  call on a Writer started without `:checkpoint`, as `Elzoo.Checkpoint.take/4`
  sends it, now replies `{:rejected, :checkpoint_not_configured}` instead of
  taking a checkpoint; the Writer keeps running. Additive:
  `Writer.checkpoint(writer, stream, version, encode)` is the documented call
  for that message, with its results unchanged; call it rather than sending
  the message. No stored format changes.
- ELZ-453 (#1125): additive; nothing to move. A keyed record carries the map
  entry `:lookup_key` (the `Record` struct is unchanged), outside the digest,
  and a Store may implement the optional `lookup/3`, which finds the committed
  record holding a key; such a Store refuses a second record with the same key
  in a stream with `{:rejected, :duplicate_lookup_key}`.
  `Elzoo.DurableLog.lookup/5` validates the row it returns. Memory implements
  it with a key index. A Writer started with `start: :head` reads no record
  below the head and keeps no `seen` index, and starts consistently when
  other writers commit during its start. `Writer.append/4` refuses a keyed
  record with `{:rejected, :lookup_unsupported}` on a Store that does not
  implement `lookup/3`, so no Store reached through the Writer drops a key
  it was given; a caller that calls `Store.write/4` or a provider's append
  directly must not pass keyed records to such a Store. A third-party Store needs
  `lookup/3` only for a consumer that uses lookup keys; it may now return the
  reasons `:invalid_lookup_key`, `:duplicate_lookup_key` and
  `:lookup_unsupported`, which `Store.classify_write/2` accepts.
- ELZ-452 (#1125): additive; nothing to move. New `Writer.query/3` runs a
  function of the model inside the Writer and replies with its result only;
  use it instead of `snapshot/1` to read the model, which copies the
  whole replay state (model, cursor and the per-record `seen` index) into the
  caller. The `:checkpoint` option now also takes `recover:` and `take:`
  functions (`&Elzoo.Checkpoint.recover/5` and `&Elzoo.Checkpoint.take/4`),
  and the Writer then calls only those; add them now, because a later task
  removes the older two-key shape and `snapshot/1`. `replay/3` no longer
  evaluates `length(rows)` per row: its work is linear in the rows, so a
  Writer start over n records no longer costs O(n²). The Writer joins its
  recovery pages once, and the Memory read walks only its stream's page.
  Results are unchanged.
- ELZ-427 (2026-11-26): a committed retain of the Memory Store still deletes
  the stream's records and acked outbox items at or below `through`, the new
  `low_water`, and now also deletes, in the same state update, its checkpoints
  strictly below `through`, of every fold version; before, it kept every
  checkpoint. `put_checkpoint` below the stream's `low_water` now returns
  `{:rejected, :checkpoint_below_low_water}`
  and writes nothing; before, it committed, or conflicted on an existing key.
  `read_checkpoint` of a deleted checkpoint returns `{:ok, :absent}`,
  `latest_checkpoint` no longer returns it, and `confirm_checkpoint/2` returns
  `{:unknown, :unfenced}`, which does not prove that the put failed.
  `Store.classify_write/2` accepts the new reason, so a Store that returns it
  is no longer classed indeterminate. How to move: resolve any checkpoint
  receipt that Writer reconciliation still needs before retaining past its
  anchor, and treat `:checkpoint_below_low_water` like
  `:checkpoint_beyond_tail`: nothing was written; take a checkpoint of a
  current replay instead.
