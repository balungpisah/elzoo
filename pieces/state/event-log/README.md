# state/event-log

Validated canonical append/replay (work linear in the rows) and conservative Store confirmation boundary, owning Writer shell with a model query, an explicit checkpoint hook with a documented Writer.checkpoint/4 call and an optional head start, optional record lookup keys with a Store lookup, and volatile Memory test double. The Cure compiler checks equalities for a counting model with supplied decisions.
Production replay calls `track` and `admits` separately and applies the supplied
reducer. It never calls `count_step`. The model establishes no storage or delivery guarantee.

## Copy and providers

Select `state/event-log` with `mix elzoo.take`; the dependency-closed copy is
owned by the consuming application, without Elzoo.Application. See
[consuming](../../../docs/consuming.md). Piece dependencies: none.
Providers: `cure`, `elixir`, `otp`; exact versions,
source lists and claim-level grounding are in [piece.json](piece.json).
Cure is a build-time compiler; the compiled replay runs without Cure.Compiler.

## Boundary and limits

- Memory is volatile. No disk/fsync/replication, WAL, lease, tamper evidence or exactly-once claim.
- L1a–L5 cover count_step with supplied decisions only, not classify, refold equivalence, reducers, the Elixir shell or providers. The replay shell calls classify, track and admits and never count_step: count_step is the composition of track and admits with an integer sum in place of the caller's reducer, defined for these laws only, so the six laws constrain track and admits and say nothing about what project/3 does with them.
- Absence never proves non-commit; indeterminate writes stop the Writer. Unknown reconciliation requires deliberate fresh-nonce CAS or read-only inspection.
- Revisions/sequences are nonnegative signed-bigint values; versions/positions are positive signed-integer values; stored text is UTF-8 without NUL.
- Checkpoint support is optional and requires state/checkpoint; no checkpoint dependency is needed for replay, Store, Memory or ordinary Writer use. The Writer's :checkpoint option names its functions (ELZ-452, same ID): %{fold_version, decode, recover: &Elzoo.Checkpoint.recover/5, take: &Elzoo.Checkpoint.take/4}, and the Writer then calls only those. No option, or checkpoint: nil, starts a Writer without checkpoints; any other value, among them the older %{fold_version, decode} shape (ELZ-459), an option with only one of recover/take, a wrong arity, a missing decode, or a fold_version that is missing or outside 1..2,147,483,647 (the versions a checkpoint can hold), stops init with :invalid_checkpoint. Writer.checkpoint(writer, stream, version, encode) (ELZ-459) is the documented call for the {:checkpoint, stream, version, encode} message that Elzoo.Checkpoint.take/4 sends to a Writer pid (GenServer's 5,000 ms default limit): on a Writer started without :checkpoint (or with checkpoint: nil) it replies {:rejected, :checkpoint_not_configured} for any stream, and the Writer keeps running; on a configured Writer it replies {:rejected, :invalid_stream} for another stream and otherwise what the option's take replies; an indeterminate write stops the Writer as before. The Writer has no snapshot/1 (ELZ-459): read the model with Writer.query/3.
- Store-only reason :caller_transaction (ELZ-032, same ID): the shell accepts the Store reply {:rejected, :caller_transaction} and the read error :caller_transaction, and confirm/5 returns {:unknown, :caller_transaction}. A third-party Store returning that reply was classed indeterminate before and is rejected now. The ID is kept because the change is strictly additive: the shell already trusts Store-only rejection reasons (:torn_repair_unsupported, :unfenced_tail), the value adds no new trust relationship, it is the only way to restore the integration/sql Contract without returning indeterminate, Memory never produces it, and no in-repo consumer matches the reasons exhaustively.
- Retention deletes the checkpoints it leaves unusable (ELZ-427, same ID): a committed Memory retain(stream, expected, through, nonce) moves the stream's low_water to through and, in one state update, deletes its records and acked outbox items at or below through (through the new low_water) and its checkpoints of every fold version strictly below through (strictly below the new low_water); checkpoints at or above the new low_water and those of other streams stay. A refused or conflicting retain, including an exact retry of a committed one, deletes nothing. put_checkpoint below the stream's low_water returns {:rejected, :checkpoint_below_low_water} and writes nothing, also for a key that retention deleted; Store.classify_write/2 accepts that reason from any Store (a third-party Store returning it was classed indeterminate before). A deleted checkpoint reads {:ok, :absent}, latest_checkpoint no longer returns it, and confirm_checkpoint/2 returns {:unknown, :unfenced}, which does not prove that the put failed: resolve a checkpoint receipt needed for Writer reconciliation before retaining past its anchor.
- Writer.query(writer, fun, timeout \\ 5_000) (ELZ-452, same ID) runs fun.(model) inside the Writer and replies with its result only, so the caller copies the answer, not the replay state (model, cursor and the per-record seen index). A fun that raises, throws or exits replies {:error, :query_failed} and the Writer keeps its state; a value that is not a 1-arity function replies {:error, :invalid_query}. A slow fun blocks the Writer for its run time. replay/3 does work linear in its rows (ELZ-452; it evaluated length(rows) once per row before), the Writer joins its 1,000-row recovery pages once, and the Memory read walks only its stream's page.
- Lookup keys (ELZ-453, same ID, additive): a keyed record carries the map entry :lookup_key (not a Record struct field, so the fields of every record and every persisted Record term are unchanged), UTF-8 text of 1..512 bytes without NUL, outside canonical_bytes/1 and digest/1 (digests of every record are unchanged, so a Store can add keys to existing rows by migration; a caller that finds a row by key checks its payload). Code reads the key only from a value not pattern-matched as %Record{} (the Elixir type checker warns otherwise). Writer.append/4 takes {kind, version, payload, lookup_key} beside {kind, version, payload}, and refuses a batch with a keyed record as {:rejected, :lookup_unsupported}, writing nothing, when the Store module does not export lookup/3 (a Store without lookup/3 cannot keep keys, so no Store reached through Writer.append/4 can commit a keyed record and drop its key; a Store that exports lookup/3 but cannot store keys, such as integration/sql without its lookup migration, refuses the append itself; a caller that calls Store.write/4 or a provider's append/5 directly must not pass keyed records to a Store without lookup/3); preflight/3 refuses an invalid key or two records of one batch with one key as {:rejected, :invalid_lookup_key}, also when a Store is called directly (record_tuple/1 keeps the key in the preflight tuple). The optional Store callback lookup(store, stream, key) returns the committed record holding the key (at or below the head, above low_water, never a staged uncommitted tail) or {:ok, :absent}; a Store implementing it refuses an append whose key a committed, unpruned record of the stream holds as {:rejected, :duplicate_lookup_key} after the CAS check, writing nothing, and retention frees the keys of the records it deletes. Store.classify_write/2 accepts :invalid_lookup_key, :duplicate_lookup_key and :lookup_unsupported from any Store (a third-party Store returning them was classed indeterminate before; Memory never returns :lookup_unsupported), and Store.read/3 accepts a :lookup reply {:ok, row | :absent} or {:error, :lookup_unsupported}. DurableLog.lookup/5 validates the returned row (validate_row/3, same stream, same key) and returns {:error, {:damaged, reason}} otherwise, {:error, :lookup_unsupported} for a Store module without lookup/3, or {:error, :invalid_lookup_key} for an invalid key or stream, before any Store call. Memory keeps a key index, so lookup and the duplicate check are map operations.
- Writer start: :head (ELZ-453, same ID, additive; default :replay): init reconciles and repairs a staged torn tail as before, then reads only the head and the row above it and starts at cursor {head.revision, false, []} with fold.initial as the model and no seen index, and keeps none after its appends, so its state does not grow with the records it writes; a conflict re-reads the head the same way. When other writers commit between the head read and the read above it, it starts from the head that read returns and reads above that again until the two agree: after the first read above the head it re-reads at most 16 times, then stops with {:storage, :unavailable} (at start, and as {:shutdown, {:storage, :unavailable}} after a conflict), so it never replays a committed record at or below its cursor. A read pruned past its head (another writer committed and retained in between) re-reads the head within the same budget. Such a Writer does not read, validate or fold records written before its start or by another writer, so it detects no damage in them and its model covers only its own appends; it is for streams whose fold state the caller does not need, for example appends decided by lookup/5. It is refused with :invalid_start together with :checkpoint.

## Evidence and operations

- `test/elzoo/durable_log_test.exs`: Finite D1–D6/D18 replay, seed/truncation, reducer failure and validation scenarios; selected-law compilation and both negative controls, not universal recovery proofs. ELZ-452: replay reductions for 16,000 rows stay under 7x those for 4,000 (linear; the per-row length(rows) gave about 12x).
- `test/elzoo/durable_log_memory_test.exs`: Volatile CAS, uncertainty/readback and staged-tail fault scenarios; ELZ-427: retention deletes the stream's checkpoints below through and keeps the rest, an exact retry and refused retention delete nothing, a put below low-water is refused through Store.write. ELZ-452: a paged read returns only its stream's rows in order, also after retention, and its reductions do not grow with 20,000 records of another stream. ELZ-453: a lookup key is outside the digest; lookup/5 returns the row, :absent, the lookup_key_mismatch or digest damage, :lookup_unsupported and Store unavailability; Memory lookup plus keyed append with 20,000 keys stays within 3x (+2,000) the reductions with one key; read, read_at and DurableLog.read return a keyed record with its lookup_key; :lookup_unsupported passes through Store.read/3, lookup/5 and Store.write/4 from a Store that has lookup/3 but cannot store keys; lookup/5 refuses an invalid key or stream as :invalid_lookup_key.
- `test/elzoo/durable_log_writer_test.exs`: Owning init, uniform damaged-seed refusal, conflict, indeterminate shutdown and post-commit failure scenarios. ELZ-452: query/3 replies with the fun's result, survives a raising, throwing or exiting fun and refuses a non-function; the explicit checkpoint hook is the only recover/take path, and an incomplete or malformed hook stops init. ELZ-459: Writer.checkpoint/4 and the {:checkpoint, ...} message reach the hook's take and reply alike, another stream is {:rejected, :invalid_stream}; the older two-key option shape, a keyword list, an atom and fold_version 2,147,483,648 stop init with :invalid_checkpoint, and fold_version 2,147,483,647 starts; on a Writer without :checkpoint both the call and the message reply {:rejected, :checkpoint_not_configured} and a later append commits; the compiled Writer exports no snapshot/1 and imports nothing from Elzoo.Checkpoint, and a raw :snapshot call is not answered with the replay state. ELZ-453: a keyed append on a Store without lookup/3 is refused with nothing written; a deterministic interleaving that commits one or three records of another writer between the head read and the read above it starts the head-start Writer undamaged at the new head, also on the conflict path; with sixteen moving re-reads the last allowed re-read succeeds, with seventeen the start stops with {:storage, :unavailable} and a Writer after a conflict stops with {:shutdown, {:storage, :unavailable}}; a read pruned past the head re-reads the head; start: :head over 5,000 records issues exactly a head read, a capabilities read and one read above the head at start and again after a conflict, and no other read, keeps an empty seen map, commits keyed appends and refuses duplicate and in-batch duplicate keys; it repairs a staged torn tail and is refused with :checkpoint or an unknown start. A stub Store whose every read is a full 1,000-row page below a far head stops a replaying Writer's init with {:storage, :replay_too_long} after exactly 10,000 reads. A call timeout above 4,294,967,295 ms raises FunctionClauseError in append/4, query/3 and checkpoint/5 with the Store and the Writer's state unchanged; the limit itself and :infinity are accepted.
- `test/elzoo/durable_log_domain_test.exs`: Core and Memory share the portable numeric/text domain; malformed/rejected cases.
- `test/elzoo/durable_log_conformance_test.exs`: K1–K11 against volatile Memory; named checks, error and missing-hook cases, not disk persistence. ELZ-453: lookup_checks/0 L1–L5 (committed key, duplicate refusal, conflict before duplicate with concurrent same-key appends at one revision and with racing writers that re-read the head, where the key check refuses seven of eight, rolled-back append invisible, key freed by retention) against Memory in both append_visibility modes.

- telemetry: **planned** — Damaged/torn states are returned values; no telemetry events emitted.
- config: **supported** — Start-time store, stream, fold specification and limits; no hot reconfiguration.
- control: **planned** — Writer supplies OTP start/stop only; no business pause/drain/resume contract.

Proofs, finite tests, local monitored observations, upstream contracts and
consumer assumptions are distinct; no disk durability or exactly-once claim.

## Results

This section is the result Contract of the Piece, written from
`lib/elzoo/durable_log/store.ex`, `durable_log.ex`, `writer.ex`,
`confirmation.ex` and `memory.ex` and their tests.

### Writes through `Store.write/4`

`Store.write/4` calls the Store and passes its reply through
`Store.classify_write/2`, which also classifies the replies of a native Store
call such as `ack_batch/2`. `info` is the request's `operation`, `stream`,
`expected`, `target`, `nonce` and `digest` plus a `cause`.

| Store reply | Result |
| --- | --- |
| `{:committed, r}`, `r` equal to the request's `target` | `{:committed, r}` |
| `{:conflict, %{expected: e, observed: o}}`, `e` the request's `expected`, `o` a revision or `:unknown` | `{:conflict, %{expected: e, observed: o}}` |
| `{:rejected, reason}`, `reason` in the list below | `{:rejected, reason}` |
| `{:indeterminate, %{cause: c}}`, `c` one of `:exception`, `:exit`, `:timeout`, `:malformed_reply`, `:unavailable` | `{:indeterminate, info}` with cause `c` |
| `{:error, :unavailable}` | `{:indeterminate, info}`, cause `:unavailable` |
| a raise or throw; an exit; a `{:timeout, _}` exit | `{:indeterminate, info}`, cause `:exception`; `:exit`; `:timeout` |
| any other reply, including a `committed` revision other than `target`, a conflict for another `expected` and an unlisted rejection | `{:indeterminate, info}`, cause `:malformed_reply` |

Accepted rejection reasons: `empty_batch`, `batch_too_large`,
`record_too_large`, `invalid_stream`, `invalid_revision`, `unknown_kind`,
`unsupported_version`, `invalid_outbox_item`, `checkpoint_too_large`,
`checkpoint_beyond_tail`, `checkpoint_below_low_water`,
`invalid_retention_range`, `retention_beyond_checkpoint`,
`retention_beyond_pending_outbox`, `torn_repair_unsupported`,
`unfenced_tail`, `caller_transaction`, `invalid_lookup_key`,
`duplicate_lookup_key`, `lookup_unsupported`.

A rejection and a conflict write nothing. `{:indeterminate, info}` never
proves that nothing was written; resolve it as in
[Reconciliation](#reconciliation).

### Memory write operations

These are the results of the public `Elzoo.DurableLog.Memory` callbacks, after
`Store.classify_write/2`: a Store reply `{:error, :malformed}` from the Memory
process reaches the caller as `{:indeterminate, info}` with cause
`:malformed_reply`. `retain/5` and `repair_torn_tail/5` build their receipt
with `Codec.receipt` before they call the Memory process, so a `stream`,
`nonce` or `staged_nonce` that is not a binary, or an `expected` or `through`
that is not an integer, is `{:indeterminate, info}` with cause
`:malformed_reply` before any other check, with nothing sent. Each row is
checked in order; the first that holds decides.

| Operation | Result |
| --- | --- |
| `append(store, stream, expected, records, items)` | `preflight/3` refusal (below; a record or item that is not a map is `:unknown_kind` or `:invalid_outbox_item`); a record map from which the request cannot be built (no `nonce`, or canonical bytes that raise): `{:indeterminate, info}`, cause `:malformed_reply`, nothing sent; head revision other than `expected`, a sequence already stored or a nonce of an aborted batch: `{:conflict, %{expected: expected, observed: head_revision}}`; records or items that do not form one valid batch with one nonce, or an item key already stored: `{:rejected, :invalid_outbox_item}`; a lookup key that a committed, unpruned record of the stream holds: `{:rejected, :duplicate_lookup_key}`; else `{:committed, expected + length(records)}` |
| `put_checkpoint(store, checkpoint)` | a checkpoint that fails `Codec.checkpoint_valid?/1`: `{:indeterminate, info}`, cause `:malformed_reply`, nothing sent; encoded size + 32 over `max_checkpoint_bytes`: `{:rejected, :checkpoint_too_large}`; sequence above the head revision: `{:rejected, :checkpoint_beyond_tail}`; below `low_water`: `{:rejected, :checkpoint_below_low_water}`; a checkpoint already stored for (stream, sequence, fold version): `{:conflict, %{expected: seq, observed: seq}}`; else `{:committed, seq}` |
| `retain(store, stream, expected, through, nonce)` | receipt not buildable: `{:indeterminate, info}`, cause `:malformed_reply`; `expected` or `through` outside 0..9,223,372,036,854,775,807, `expected >= through`, `through` above the head revision, or a nonce that is not 16 bytes: `{:rejected, :invalid_retention_range}`; `expected` other than `low_water`: `{:conflict, %{expected: expected, observed: low_water}}`; no valid, undamaged checkpoint of the stream at or above `through`: `{:rejected, :retention_beyond_checkpoint}`; a pending outbox item at or below `through`: `{:rejected, :retention_beyond_pending_outbox}`; else `{:committed, through}` (deletions in [Boundary and limits](#boundary-and-limits)) |
| `ack(store, id, nonce)` | id not an outbox key, or a nonce that is not 16 bytes: `{:rejected, :invalid_outbox_item}`, nothing sent; item absent or already acked: `{:conflict, %{expected: sequence, observed: :unknown}}`; a stored pending item that fails validation: `{:indeterminate, info}`, cause `:malformed_reply`; else `{:committed, sequence}` |
| `repair_torn_tail(store, stream, expected, staged_nonce, nonce)` | receipt not buildable: `{:indeterminate, info}`, cause `:malformed_reply`; Store not in `:staged_uncommitted_tail` visibility: `{:rejected, :torn_repair_unsupported}`; head revision other than `expected`: `{:conflict, %{expected: expected, observed: head_revision}}`; no fenced staged tail with `staged_nonce` (a call from the Writer that owns the Store fences a matching staged tail first): `{:rejected, :unfenced_tail}`; a nonce that is not 16 bytes: `{:indeterminate, info}`, cause `:malformed_reply`; else `{:committed, expected}` |

A timeout of the call to the Memory process is `{:indeterminate, info}` with
cause `:timeout`, another exit cause `:exit`.

### Reads through `Store.read/3`

A Store reply of the wrong shape for its operation is `{:error, :malformed}`; a
raise, throw or exit is `{:error, :unavailable}`. Accepted read errors are
`:unavailable`, `:malformed`, `:caller_transaction`, `{:pruned, low_water}`,
`:lookup_unsupported` (only from `lookup`) and `:prefix_identity_unsupported`
(only from `read_with_prefix_identity`). A head is `%{revision: r, low_water: l}`
with `l <= r`. Memory's `read` and `read_at` at or below `low_water` return
`{:error, {:pruned, low_water}}`.

### Public calls

| Call | Results |
| --- | --- |
| `DurableLog.read/4` | `{:ok, rows, head}`, the head carrying `capabilities: %{append_visibility: :atomic \| :staged_uncommitted_tail}` and, when the page holds a staged uncommitted row, `staged_tail`; or the read error |
| `DurableLog.preflight/3` | `:ok`; or, first failing check: `{:rejected, :invalid_stream}`, `:invalid_revision`, `:empty_batch`, `:batch_too_large`, `:invalid_revision` (batch past the maximum sequence), then per record `:invalid_lookup_key`, `:unknown_kind`, `:unsupported_version`, `:record_too_large` (also a malformed row), then `:invalid_lookup_key` (two records with one key), then `:invalid_outbox_item` (an invalid or undeclared destination, or a payload that is not a binary or is over `max_record_bytes`) |
| `DurableLog.replay/3` | a state `%{model, cursor: {applied, damaged?, diagnostics}, seen, tail: :intact \| :torn}`; diagnostics are `{seq, :gap}`, `{seq, :out_of_order}`, `{:corrupt, seq, reason}` (a `validate_row/3` reason, `:beyond_head`, `:sequence_identity_mismatch` or `:reducer_failure`) and `{:truncated, revision, applied}`; the first corrupt row stops the replay; `tail: :torn` only for a staged uncommitted last row |
| `DurableLog.lookup/5` | `{:ok, row}`, `{:ok, :absent}`, `{:error, {:damaged, reason}}`, `{:error, :lookup_unsupported}`, `{:error, :invalid_lookup_key}` or the read error (see the moduledoc) |
| `DurableLog.confirm/5` | `{:committed, expected + n}` when the n rows after `expected` carry the nonce and the canonical bytes of the records; `:superseded` when none of the committed rows carries the nonce; `{:unknown, :unfenced}` when no row after `expected` is committed; `{:unknown, :mismatch}`; `{:unknown, :malformed}` (also invalid input); `{:unknown, :unavailable \| :caller_transaction \| {:pruned, low_water}}` |
| `confirm_checkpoint/2`, `confirm_ack/2` | `{:committed, sequence}`; `:superseded` (stored with another nonce); `{:unknown, :unfenced}` (absent, or the item still pending); `{:unknown, :mismatch}`; `{:unknown, :malformed}`; `{:unknown, reason}` for a read error |
| `confirm_retention/2`, `confirm_repair/2` | `{:committed, target}` when the stored receipt equals the request (and, for retention, `low_water` equals its target); else `{:unknown, :unfenced}`; `{:unknown, reason}` for a read error |
| `Writer.start_link/1` | `{:ok, pid}`; init stops with `:invalid_fold`, `:invalid_checkpoint`, `:invalid_start`, `{:storage, :unfenced}` (a `:reconcile` request not confirmed), `{:replay_damaged, diagnostics}`, `{:storage, :replay_too_long}` (a stream that fills 10,000 full 1,000-row replay pages: deterministic, not retried as `:unavailable`), `{:storage, reason}` or, when the repair of a torn tail is indeterminate, `{:shutdown, {:indeterminate_write, info}}` |
| `Writer.append/4` | `{:committed, revision}` (when the local replay of the committed records finds damage, the Writer replies and then stops with `{:shutdown, {:replay_damaged, diagnostics}}`); `{:conflict, observed}` (the Writer reloads; when the reload fails or finds damage, it replies and then stops with `{:shutdown, reason}`); `{:rejected, reason}` (preflight, `:lookup_unsupported`, or the Store's); `{:indeterminate, info}`, after which the Writer stops with `{:shutdown, {:indeterminate_write, info}}` |
| `Writer.query/3` | `fun.(model)`; `{:error, :query_failed}`; `{:error, :invalid_query}` |
| `Writer.checkpoint/5` | `{:rejected, :checkpoint_not_configured}`; `{:rejected, :invalid_stream}`; otherwise the hook's `take` reply (an indeterminate reply stops the Writer) |

### Reconciliation

After `{:indeterminate, info}` (a Writer that receives one stops), either
inspect read-only with the confirm call for the operation (`confirm/5` for an append with its
`expected`, `nonce` and records; `confirm_checkpoint/2`, `confirm_ack/2`,
`confirm_retention/2`, `confirm_repair/2` with the request), or start a Writer
with `reconcile: request` (`%{operation: :append, stream, expected, nonce,
records}`; `%{operation: :put_checkpoint, stream, checkpoint}`; or, for `:retain`,
`:ack` and `:repair_torn_tail`, the receipt the write was sent with, from
`Codec.receipt` or `Codec.ack_receipt/2`): init continues only when the confirm
call returns `{:committed, _}` or `:superseded` and stops with `{:storage, :unfenced}`
otherwise. `{:unknown, :unfenced}` does not prove that the write failed; retry
only with a fresh nonce through the CAS.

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

- **2026-12-24 (breaking):** `Elzoo.DurableLog.Writer.append/4`, `query/3` and
  `checkpoint/5` accept `:infinity` or `0..4_294_967_295` ms as `timeout` and
  raise `FunctionClauseError` for any other value before a request is sent.
  An integer above 4,294,967,295 (the largest timer OTP accepts) used to reach
  the Writer first and then raise `ErlangError` (`:timeout_value`) in the
  caller: the append or checkpoint could commit while the caller saw a crash,
  and its reply could arrive later as a stray message. **What breaks:** a caller
  that rescued that `ErlangError` now sees `FunctionClauseError`, and nothing
  is written. `Elzoo.Checkpoint.take/5` with a Writer pid forwards its
  timeout here and follows the same rule. **To move:** pass `:infinity` or a
  value within the range; clamp a computed timeout to 4,294,967,295. No
  stored data changes.
- **2026-12-24:** the limit on L1a–L5 now states that the replay shell never
  calls `count_step`. No behaviour change.
- **2026-12-14:** Fixed `Elzoo.DurableLog.confirm/5` when given a store term without a `:fold`
  map (for example `{Elzoo.DurableLog.Memory, %{}}`) and tightened `confirm_retention/2` /
  `confirm_repair/2` receipt matching:
  - Rival committed rows on another nonce now validate structural invariants and digest via a
    per-row fold without requiring their `kind` / `schema_version` to appear in the target
    `records` list, so `confirm/5` returns `:superseded` instead of `{:unknown, :malformed}` when
    a store-less-fold stream was superseded by a different record kind or version (wanted records
    still validate against the inferred fold).
  - `confirm_retention/2` and `confirm_repair/2` now use strict identity (`===`) when comparing
    `receipt === request` and `head.low_water === request.target`.

- **2026-12-13 (breaking):** A Writer whose replay from sequence 1 fills
  10,000 full 1,000-row pages stops init with `{:storage, :replay_too_long}`
  instead of `{:storage, :unavailable}` (and after a conflict reload with
  `{:shutdown, {:storage, :replay_too_long}}`). The bound is deterministic, so
  a caller that retried `:unavailable` as a transient Store failure retried it
  forever. **To move:** treat `{:storage, :replay_too_long}` as permanent;
  use a `:checkpoint` hook (state/checkpoint) or retention to shorten the
  replay. The head-start re-read bound still stops with `:unavailable`.

- **2026-12-10 (breaking):** Constant-size checkpoint boundary witness, atomic confirmation, per-stream prefix identity, and bounded replay pagination:
  - `Elzoo.DurableLog.Codec` checkpoint format advances to version 2 (`seen` stores only the single boundary witness `%{applied => digest}` or `%{}` at revision 0, fixed 42 bytes when non-empty; `seen` maps with other keys are rejected by `checkpoint_valid?/1`). **To move:** order matters. Version 1 code writes only version 1 checkpoints, so a checkpoint taken before the upgrade does not help; upgrade the code first. The upgraded reader treats a version 1 checkpoint as invalid and replays an unpruned stream from sequence 1, and that replay refuses a stream of 10,000,000 records or more (`{:storage, :replay_too_long}`, or `{:storage, :tail_too_long}` through a `:checkpoint` hook). A version 1 checkpoint keeps its immutable slot, so the version 2 checkpoint has to be taken at a later sequence when that slot is the head. Upgrade only a stream that stays below 10,000,000 records until the first version 2 checkpoint is confirmed, counting every record appended before it; otherwise a restart in between cannot recover. Retention is refused with `:retention_beyond_checkpoint` until a valid version 2 checkpoint covers the cut. A stream already pruned under a version 1 checkpoint is not recovered by the upgraded reader (`{:pruned, low_water}`), and nothing here converts the checkpoint: keep it on the old version. Replacing it with a new stream loses the folded state and the deduplication history, and is safe only if the host refuses for good every identity issued for the old stream (breaking proposal #1608).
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
