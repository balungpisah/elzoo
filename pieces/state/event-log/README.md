# state/event-log

Validated canonical append/replay (work linear in the rows) and conservative Store confirmation boundary, owning Writer shell with a model query and an explicit checkpoint hook, and volatile Memory test double. Selected supplied-decision count_step laws only; no storage engine or delivery guarantee.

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
- Checkpoint support is optional and requires state/checkpoint; no checkpoint dependency is needed for replay, Store, Memory or ordinary Writer use. The Writer's :checkpoint option names its functions (ELZ-452, same ID): %{fold_version, decode, recover: &Elzoo.Checkpoint.recover/5, take: &Elzoo.Checkpoint.take/4}, and the Writer then calls only those; an option with only one of recover/take, a wrong arity, or a missing or invalid fold_version or decode stops init with :invalid_checkpoint. The older %{fold_version, decode} shape still reaches Elzoo.Checkpoint by name until a later task removes it.
- Store-only reason :caller_transaction (ELZ-032, same ID): the shell accepts the Store reply {:rejected, :caller_transaction} and the read error :caller_transaction, and confirm/5 returns {:unknown, :caller_transaction}. A third-party Store returning that reply was classed indeterminate before and is rejected now. The ID is kept because the change is strictly additive: the shell already trusts Store-only rejection reasons (:torn_repair_unsupported, :unfenced_tail), the value adds no new trust relationship, it is the only way to restore the integration/sql Contract without returning indeterminate, Memory never produces it, and no in-repo consumer matches the reasons exhaustively.
- Retention deletes the checkpoints it leaves unusable (ELZ-427, same ID): a committed Memory retain(stream, expected, through, nonce) moves the stream's low_water to through and, in one state update, deletes its records and acked outbox items at or below through (through the new low_water) and its checkpoints of every fold version strictly below through (strictly below the new low_water); checkpoints at or above the new low_water and those of other streams stay. A refused or conflicting retain, including an exact retry of a committed one, deletes nothing. put_checkpoint below the stream's low_water returns {:rejected, :checkpoint_below_low_water} and writes nothing, also for a key that retention deleted; Store.classify_write/2 accepts that reason from any Store (a third-party Store returning it was classed indeterminate before). A deleted checkpoint reads {:ok, :absent}, latest_checkpoint no longer returns it, and confirm_checkpoint/2 returns {:unknown, :unfenced}, which does not prove that the put failed: resolve a checkpoint receipt needed for Writer reconciliation before retaining past its anchor.
- Writer.query(writer, fun, timeout \\ 5_000) (ELZ-452, same ID) runs fun.(model) inside the Writer and replies with its result only, so the caller copies the answer, not the replay state (model, cursor and the per-record seen index). A fun that raises, throws or exits replies {:error, :query_failed} and the Writer keeps its state; a value that is not a 1-arity function replies {:error, :invalid_query}. A slow fun blocks the Writer for its run time. replay/3 does work linear in its rows (ELZ-452; it evaluated length(rows) once per row before), the Writer joins its 1,000-row recovery pages once, and the Memory read walks only its stream's page.

## Evidence and operations

- `test/elzoo/durable_log_test.exs`: Finite D1–D6/D18 replay, seed/truncation, reducer failure and validation scenarios; selected-law compilation and both negative controls, not universal recovery proofs. ELZ-452: replay reductions for 16,000 rows stay under 7x those for 4,000 (linear; the per-row length(rows) gave about 12x).
- `test/elzoo/durable_log_memory_test.exs`: Volatile CAS, uncertainty/readback and staged-tail fault scenarios; ELZ-427: retention deletes the stream's checkpoints below through and keeps the rest, an exact retry and refused retention delete nothing, a put below low-water is refused through Store.write. ELZ-452: a paged read returns only its stream's rows in order, also after retention, and its reductions do not grow with 20,000 records of another stream.
- `test/elzoo/durable_log_writer_test.exs`: Owning init, uniform damaged-seed refusal, conflict, indeterminate shutdown and post-commit failure scenarios. ELZ-452: query/3 replies with the fun's result, survives a raising, throwing or exiting fun and refuses a non-function; the explicit checkpoint hook is the only recover/take path (a call trace sees no call into Elzoo.Checkpoint), and an incomplete or malformed hook stops init.
- `test/elzoo/durable_log_domain_test.exs`: Core and Memory share the portable numeric/text domain; malformed/rejected cases.
- `test/elzoo/durable_log_conformance_test.exs`: K1–K11 against volatile Memory; named checks, error and missing-hook cases, not disk persistence.

- telemetry: **planned** — Damaged/torn states are returned values; no telemetry events emitted.
- config: **supported** — Start-time store, stream, fold specification and limits; no hot reconfiguration.
- control: **planned** — Writer supplies OTP start/stop only; no business pause/drain/resume contract.

See [ELZ-009](../../../docs/work/ELZ-009.md) for the binding result tables,
operator reconciliation paths, selected laws, provider comparisons and limits.
Proofs, finite tests, local monitored observations, upstream contracts and
consumer assumptions are distinct; no disk durability or exactly-once claim.

## Changes

- ELZ-452 (#1125): additive; nothing to move. New `Writer.query/3` runs a
  function of the model inside the Writer and replies with its result only;
  use it instead of `Writer.snapshot/1` to read the model, which copies the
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
