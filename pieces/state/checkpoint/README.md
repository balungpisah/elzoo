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
- `recover/5` reads `{head, latest}` in one snapshot via `checkpoint_snapshot/3` when supported, falls back from an invalid latest checkpoint via indexed `previous_checkpoint/5` (instead of linear per-sequence probing), and bounds tail replay at 10,000 pages. Probes stop below the stream's `low_water` read with the head (ELZ-427): a checkpoint at `low_water` stays eligible, and on a pruned stream (`low_water > 0`) with no usable checkpoint down to `low_water` recovery returns `{:error, {:pruned, low_water}}`; an unpruned stream replays from sequence 1.
- A Writer uses this Piece through the explicit hook of its :checkpoint option (ELZ-456): %{fold_version, decode, recover: &Elzoo.Checkpoint.recover/5, take: &Elzoo.Checkpoint.take/4}; take/4 with a Writer pid calls Elzoo.DurableLog.Writer.checkpoint/4 (ELZ-523), which asks that Writer to call its take function on its own replay state, and returns its result. A Writer started without the hook never reaches this Piece (ELZ-459): take/4 with its pid returns {:rejected, :checkpoint_not_configured}. recover/5 reads the tail after the seed in 1,000-row pages joined once (linear in the tail; before, each page copied the rows read so far).

## Evidence and operations

- `test/elzoo/checkpoint_test.exs`: Finite take/recover, version/digest fallback, complete-seed preservation, checkpoint_too_large, terminal damage, pruned recovery and reader-write audit scenarios; ELZ-427: after a retention through N, a rejected checkpoint at N gives the pruned result with no fallback read, and a checkpoint exactly at low-water still seeds, counted through the Store calls. ELZ-456: a Writer configured with the explicit recover/take hook checkpoints at 1,000 through take/4 with its pid, recovers after 5,000 more rows from that checkpoint with exactly one latest_checkpoint read and exactly six reads (five full tail pages from 1,001 and one empty terminating read at 6,001), equals the full replay of the stored rows in model and cursor, and refuses to start when the supplied recover fails. ELZ-523: take/4 with the pid of a Writer started without the hook returns {:rejected, :checkpoint_not_configured} and the Writer keeps running.

- telemetry: **not_applicable** — Callable checkpoint boundary; no events or independent instrumentation lifecycle.
- config: **supported** — Per-call fold_version and model codec; store snapshot form carries max_checkpoint_bytes.
- control: **not_applicable** — No independent runtime lifecycle to pause, drain or resume.

See [ELZ-009](../../../docs/work/ELZ-009.md) for the binding result tables,
operator reconciliation paths, selected laws, provider comparisons and limits.
Proofs, finite tests, local monitored observations, upstream contracts and
consumer assumptions are distinct; no disk durability or exactly-once claim.

## Changes

- **2026-12-10 (breaking):** Atomic recovery snapshots, indexed fallback, and O(1) `seen` witness:
  - `recover/5` reads `{head, latest}` in one snapshot via `checkpoint_snapshot/3` when supported, jumps directly to prior checkpoints via indexed `previous_checkpoint/5` instead of linear per-sequence probing, and bounds tail replay at 10,000 pages.
  - Checkpoint `seen` maps follow `state/event-log` v2 (boundary-only witness `%{applied => digest}` or `%{}` at sequence 0). **To move:** upgrade `state/event-log` and re-take checkpoints on unpruned streams; streams already pruned under v1 checkpoints cannot be rebuilt from deleted rows and require a fresh cutover/re-initialization (see breaking proposal #1608).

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
