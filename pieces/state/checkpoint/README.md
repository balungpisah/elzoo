# state/checkpoint

Bounded immutable full-prefix checkpoints and fail-closed recovery through the Store boundary; preserves model, complete cursor and identity witnesses.

## Copy and providers

Select `state/checkpoint` with `mix elzoo.take`; the dependency-closed copy is
owned by the consuming application, without Elzoo.Application. See
[consuming](../../../docs/consuming.md). Piece dependencies: `state/event-log`.
Providers: `elixir`, `otp`; exact versions,
source lists and claim-level grounding are in [piece.json](piece.json).
Cure is a build-time compiler; the compiled replay runs without Cure.Compiler.

## Boundary and limits

- Checkpoint witness `seen` is O(1) (single boundary entry `%{applied => digest}` or `%{}` at sequence 0, codec v2); snapshot size grows only with the consumer's folded model and oversize snapshots are refused, not truncated.
- Storage guarantees are inherited from the supplied Store; no disk durability, exactly-once or universal refold-equivalence proof.
- Readers never repair or mutate storage. A damaged snapshot cannot anchor retention; pruned recovery without an anchor fails closed.
- `recover/5` reads `{head, latest}` in one snapshot via `checkpoint_snapshot/3` when supported, falls back from an invalid latest checkpoint via indexed `previous_checkpoint/5` (instead of linear per-sequence probing), and bounds tail replay at 10,000 pages (beyond: `{:error, :tail_too_long}`, a deterministic refusal, never `:unavailable`). Probes stop below the stream's `low_water` read with the head (ELZ-427): a checkpoint at `low_water` stays eligible, and on a pruned stream (`low_water > 0`) with no usable checkpoint down to `low_water` recovery returns `{:error, {:pruned, low_water}}`; an unpruned stream replays from sequence 1.
- A Writer uses this Piece through the explicit hook of its :checkpoint option (ELZ-456): %{fold_version, decode, recover: &Elzoo.Checkpoint.recover/5, take: &Elzoo.Checkpoint.take/4}; take/4 with a Writer pid calls Elzoo.DurableLog.Writer.checkpoint/4 (ELZ-523), which asks that Writer to call its take function on its own replay state, and returns its result. A Writer started without the hook never reaches this Piece (ELZ-459): take/4 with its pid returns {:rejected, :checkpoint_not_configured}. recover/5 reads the tail after the seed in 1,000-row pages joined once (linear in the tail; before, each page copied the rows read so far).

## Evidence and operations

- `test/elzoo/checkpoint_test.exs`: Finite take/recover, version/digest fallback, complete-seed preservation, checkpoint_too_large, terminal damage, pruned recovery and reader-write audit scenarios; ELZ-427: after a retention through N, a rejected checkpoint at N gives the pruned result with no fallback read, and a checkpoint exactly at low-water still seeds, counted through the Store calls. ELZ-456: a Writer configured with the explicit recover/take hook checkpoints at 1,000 through take/4 with its pid, recovers after 5,000 more rows from that checkpoint with exactly one latest_checkpoint read and exactly six reads (five full tail pages from 1,001 and one empty terminating read at 6,001), equals the full replay of the stored rows in model and cursor, and refuses to start when the supplied recover fails. ELZ-523: take/4 with the pid of a Writer started without the hook returns {:rejected, :checkpoint_not_configured} and the Writer keeps running. A stub Store whose every read is a full 1,000-row page below a far head: recover/5 returns {:error, :tail_too_long} after exactly 10,000 reads, and a Writer with the recover hook over it stops init with {:storage, :tail_too_long}.

- telemetry: **not_applicable** — Callable checkpoint boundary; no events or independent instrumentation lifecycle.
- config: **supported** — Per-call fold_version and model codec; store snapshot form carries max_checkpoint_bytes.
- control: **not_applicable** — No independent runtime lifecycle to pause, drain or resume.

Proofs, finite tests, local monitored observations, upstream contracts and
consumer assumptions are distinct; no disk durability or exactly-once claim.

## Results

Written from `lib/elzoo/checkpoint.ex` and its tests. Store write results are
classified as in the `## Results` section of `state/event-log`.

| Call | Results |
| --- | --- |
| `take({store, state, limits}, stream, version, encode)` | `{:error, :encode_failure}` when `encode` (or building the checkpoint) raises, throws or exits; `{:error, :malformed}` for a checkpoint that fails `valid?/1`; `{:rejected, :checkpoint_too_large}` when its canonical bytes + 32 exceed `limits.max_checkpoint_bytes`, nothing sent; else the `put_checkpoint` write result: `{:committed, sequence}`, `{:conflict, %{expected: sequence, observed: sequence \| :unknown}}` (a checkpoint is already stored for that stream, sequence and fold version; Memory reports the sequence, the `integration/sql` Store `:unknown` from its unique index), `{:rejected, :checkpoint_beyond_tail \| :checkpoint_below_low_water \| reason}` or `{:indeterminate, info}` |
| `take(writer_pid, stream, version, encode)`, `take/5` with a timeout (`:infinity` or `0..4_294_967_295` ms; another value raises `FunctionClauseError` in the Writer call before a request is sent) | `Elzoo.DurableLog.Writer.checkpoint/5`: `{:rejected, :checkpoint_not_configured}`, `{:rejected, :invalid_stream}`, or the reply of the Writer's `take` on its own replay state (an indeterminate reply stops the Writer) |
| `recover(store, stream, fold, version, decode)` | the `DurableLog.replay/3` state from the seed (or from sequence 1 without one) over the tail read in 1,000-row pages; the seed state itself, with `tail: :intact` and no tail read, when the seed cursor carries terminal damage (`:corrupt` or `:truncated`); `{:error, reason}` for a failed head, checkpoint or tail read, among them `{:error, {:pruned, low_water}}` for a pruned stream without a usable checkpoint; `{:error, :tail_too_long}` after 10,000 full tail pages (a deterministic bound: retrying does not help; a checkpoint nearer the head does) |

Seed selection in `recover/5`:

| Latest checkpoint of the fold version | Seed |
| --- | --- |
| `:none` or `:absent`, or a sequence above the head revision | none: replay from sequence 1 |
| valid, same stream and fold version, and `decode.(model)` returns `{:ok, model}` | that checkpoint's model, cursor and `seen` |
| not usable, but a map whose `sequence` is an integer in 0..9,223,372,036,854,775,807 | the next earlier stored checkpoint of the fold version at or above `low_water` that is usable, probed through `previous_checkpoint/5` when the Store exports it, else one `read_checkpoint` per sequence; none: no seed |
| not usable otherwise (not a map, or no such `sequence`) | none |

A decode that raises or returns anything but `{:ok, model}` makes a checkpoint
unusable; it is never repaired or deleted by recovery.

## Changes

- **2026-12-24 (breaking, with state/event-log):** `take/5` with a Writer pid
  forwards its timeout to `Elzoo.DurableLog.Writer.checkpoint/5`, which now
  refuses an integer above 4,294,967,295 ms with `FunctionClauseError` before
  a request is sent, where the checkpoint could be written while the caller
  saw `ErlangError` (`:timeout_value`). No source of this Piece changed.
  **To move:** take this change of `state/event-log` and pass `:infinity` or
  `0..4_294_967_295`.
- **2026-12-13 (breaking):** `recover/5` returns `{:error, :tail_too_long}`
  instead of `{:error, :unavailable}` when the tail after the seed fills
  10,000 full 1,000-row pages. The bound is deterministic, so a caller that
  retried `:unavailable` as a transient Store failure retried it forever. A
  Writer whose `:checkpoint` hook recovers through `recover/5` now stops
  with `{:storage, :tail_too_long}` instead of `{:storage, :unavailable}`.
  **To move:** match `{:error, :tail_too_long}` (and
  `{:storage, :tail_too_long}` from a Writer start) as a permanent refusal;
  take a checkpoint of the stream, or retain it, to shorten the tail.
- **2026-12-10 (breaking):** Atomic recovery snapshots, indexed fallback, and O(1) `seen` witness:
  - `recover/5` reads `{head, latest}` in one snapshot via `checkpoint_snapshot/3` when supported, jumps directly to prior checkpoints via indexed `previous_checkpoint/5` instead of linear per-sequence probing, and bounds tail replay at 10,000 pages.
  - Checkpoint `seen` maps follow `state/event-log` v2 (boundary-only witness `%{applied => digest}` or `%{}` at sequence 0). **To move:** upgrade `state/event-log` and this Piece together; a checkpoint taken by the old version does not help. `recover/5` skips a version 1 checkpoint and replays an unpruned stream from sequence 1, and returns `{:error, :tail_too_long}` for 10,000,000 records or more. A version 1 checkpoint keeps its immutable slot: `take/4` at the same stream, sequence and fold version returns `{:conflict, _}`, so the version 2 checkpoint has to be taken at a later sequence. Upgrade only a stream that stays below 10,000,000 records until the first version 2 checkpoint is confirmed, counting every record appended before it. A stream already pruned under a version 1 checkpoint cannot be rebuilt (`{:error, {:pruned, low_water}}`) and nothing here converts the checkpoint: keep it on the old version. Replacing it with a new stream loses the state and the deduplication history, and is safe only if the host refuses for good every identity issued for the old stream (breaking proposal #1608).

- ELZ-523 (#1125): no behaviour change. `take/4` with a Writer pid now goes
  through the documented `Elzoo.DurableLog.Writer.checkpoint/4` instead of
  sending the Writer's message itself; its results are unchanged, including
  `{:rejected, :checkpoint_not_configured}` for a Writer started without the
  `:checkpoint` hook.
- ELZ-456 (#1125): no API change. Configure a Writer for checkpoints with the
  explicit hook `checkpoint: %{fold_version: v, decode: d, recover:
  &Elzoo.Checkpoint.recover/5, take: &Elzoo.Checkpoint.take/4}` from now on:
  a later `state/event-log` task removes the Writer's hidden call into this
  module, and then `take/4` with the pid of a Writer started without the hook
  is refused. `recover/5` joins its tail pages once instead of copying the
  rows read so far on every page; results are unchanged.
- ELZ-427 (2026-11-26): `recover/5` stops its fallback to an earlier
  checkpoint below the stream's `low_water`, which it reads with the head; a
  checkpoint exactly at `low_water` still seeds recovery. Before, after an
  invalid or undecodable latest checkpoint it read one checkpoint per sequence
  down to 0. Retention now deletes the checkpoints below `low_water`
  (state/event-log and integration/sql, same task), so that walk would cost one
  Store call per pruned sequence. On a pruned stream (`low_water > 0`) with no
  usable checkpoint from the failed one down to `low_water`, recovery returns
  `{:error, {:pruned, low_water}}`, as before; an unpruned stream still
  replays from sequence 1. One result changes, on the fallback only: it no
  longer reaches a checkpoint below `low_water` that an earlier retention left
  in a PostgreSQL table, so such a checkpoint with terminal damage (corrupt or
  truncated) is no longer returned as the damaged model through the fallback;
  recovery returns the pruned result instead. If such a checkpoint is still
  the latest of its fold version, recovery reads it as before. Nothing to
  move; to remove such rows, see the `## Changes` entry of integration/sql.
