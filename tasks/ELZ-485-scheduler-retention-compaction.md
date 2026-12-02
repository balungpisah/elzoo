# ELZ-485 — state/scheduler: survive retention through scheduler-owned checkpoints and compaction

- Dependencies: none

Closes #1124.

## Outcome and scope

Change `pieces/state/scheduler/**` under the existing Piece ID
`state/scheduler`. Today `Elzoo.Scheduler.Ledger` rebuilds a schedule only
from the records above the stream's `low_water`, starting from
`definition: nil, control: :active` (`ledger.ex` `project/4`), and skips a
pruned prefix in `read_all/5`. The Piece writes no checkpoint, yet its
Contract tells the consumer to bound its streams by retention (`piece.json`
limit "Streams are bounded only by consumer retention" and the assumption
"bounds retention"). The Store accepts `retain` once any valid, undamaged
checkpoint of the stream exists at or above `through`
(`state/event-log` `memory.ex` `execute(:retain, ...)`;
`integration/sql` `postgres.ex` has the same anchor rule), and a consumer
gets one from `Elzoo.Checkpoint.take/4` over a Writer, because the scheduler
kinds are `:non_state_bearing`. After such a retention a paused schedule reads
as active, a schedule pruned through its last record vanishes from `get`,
`status`, `list`, `tick` and `reap`, and a schedule with an admitted
occurrence makes `tick/2` raise `BadMapError` (`acc.definition.dispatch` on
`nil`, `ledger.ex` `project_row/2`), so no schedule is ticked.

The fix makes the scheduler the owner of its retention:

1. **Fail closed (tactical).**
   - The projection never skips a pruned prefix and never starts a pruned
     stream from defaults. A schedule stream or the index stream with
     `low_water > 0` and no usable scheduler checkpoint (item 2) at or above
     `low_water` projects as `{:error, :unreadable}`; a `{:pruned, _}` read
     during the page walk restarts the load once from a fresh head, then
     fails `:unreadable`.
   - A schedule stream with `revision > 0` whose fold ends with no
     definition, or an admission record folded before any definition, is
     `:unreadable` (no `nil` dereference in `project_row/2`).
   - `get/2`, `status/2`, `pause/2`, `resume/2`, `delete/2` and
     `put_schedule/2` on such a stream return `{:error, :watermark_invalid}`
     (the existing mapping of `:unreadable`), never `:not_found` and never a
     default `:active` state. `tick/2` and `reap/2` refuse that schedule with
     `refused: :watermark_invalid` and continue with the others.
   - `tick/2` and `reap/2` contain an exception in one schedule's evaluation
     to that schedule: its decision is `refused: :exception` with the same
     bounded `[:elzoo, :scheduler, :tick]` telemetry, and the other schedules
     are still evaluated.
   - `list/2` no longer drops an unreadable or unavailable schedule silently:
     it reports `%{schedule: id, error: :watermark_invalid | :store_unavailable}`
     for it. A phantom index entry (`:not_found`) is still omitted, as today.

2. **Scheduler-owned checkpoint (structural).**
   - The scheduler writes checkpoints of its own projection through
     `Elzoo.Checkpoint.take/4` (tuple form; `state/checkpoint` becomes a
     declared dependency) under a fold version reserved for the scheduler
     (`Elzoo.Scheduler.checkpoint_version/0`). The model is a self-describing
     JSON snapshot: for a schedule stream the definition, control state,
     `last_recorded`, `last_tick_ok_at`, `last_boundary` and the kept
     occurrences with all their projected fields; for the index stream the
     registered ids.
   - `Ledger.load` and `Ledger.load_index` seed from the latest checkpoint of
     that version when it is valid (`Elzoo.Checkpoint.valid?/1`, same stream,
     undamaged cursor, `low_water <= sequence <= revision`, digest equal to
     the stored row at `sequence` when that row is still present, strict
     snapshot decode) and fold only the records after it. An unusable
     checkpoint is ignored on an unpruned stream (full replay from 1) and
     makes a pruned stream `:unreadable`. Without a checkpoint, an unpruned
     stream projects exactly as today.
   - A checkpoint of another version (for example the consumer's own Writer
     checkpoint) is never used as a seed.

3. **Retention is a scheduler operation (structural).**
   - New `Elzoo.Scheduler.compact(scheduler, schedule_id)` and
     `Elzoo.Scheduler.compact_index(scheduler)`: load the projection at head
     revision `R`, write the scheduler checkpoint at `R`, read it back and
     verify that it decodes to the same projection, and only then call the
     Store's `retain(stream, low_water, R, nonce)`. Returns
     `{:ok, %{stream: stream, retained_through: R, revision: R}}`; nothing to retain
     (`R == low_water`) is `{:ok, ...}` with no write. A Store conflict is
     `:contended`; a Store refusal is `{:error, {:invalid, reason}}`
     (for example `:checkpoint_too_large`); unavailability is
     `:store_unavailable`. A deleted schedule refuses `:not_found` (its
     repeatable delete still needs every occurrence).
   - The snapshot keeps every unsettled occurrence. It drops a terminal
     occurrence only when no job of it can still need cancelling: settled via
     `completed`, `discarded` or `cancelled`; expired after the same
     best-effort `Elzoo.Jobs.cancel/3` that each reap repeats returns
     `{:ok, _}`; replaced or redefined with a recorded job id whose
     `Elzoo.Jobs.state_by_id/2` is `completed`, `discarded` or `cancelled`,
     or reports the job row absent (`{:ok, :absent}`).
     Every other terminal occurrence is kept. This bounds the history that
     reap's cancellation retry and replay walk.
   - Terminal occurrences stay sticky after compaction: in a projection
     seeded from a checkpoint, a dispatch, settlement, expiry or redefinition
     record, or the old side of a replacement, for an id that the snapshot
     does not hold is ignored, and an admission for an id it does not hold
     with a slot at or below the snapshot's `last_recorded` is ignored.

4. **Contract and documents.**
   - `piece.json` `contract`, `limits` and the assumption replace "bounded
     only by consumer retention" / "bounds retention" with: streams are
     bounded by `compact/2` and `compact_index/1`; the consumer never retains
     a `scheduler` stream through the Store directly; such a retention, or any
     pruned stream without a usable scheduler checkpoint, fails closed as
     `:watermark_invalid` and the schedule must be defined again (data below
     `low_water` cannot be recovered). Add the `state/checkpoint` dependency,
     the new grounding and the `refused: :exception` / `list/2` error entries.
   - `README.md`: the same text, and a new `## Changes` section with an
     entry for this task: what changes for a copy (a pruned stream now
     reads `:watermark_invalid` instead of wrong state or `:not_found`;
     `list/2` reports unreadable schedules; new `compact/2`,
     `compact_index/1`, `checkpoint_version/0`; new dependency
     `state/checkpoint`) and how to move (replace direct Store retention of
     `scheduler` streams with `compact/2` and `compact_index/1`; a stream
     already pruned that way must be redefined with `put_schedule/2` after
     the stale stream is handled by the consumer). No stored record format
     changes: existing streams without a checkpoint keep projecting by full
     replay, so no migration step is needed for them.

Paths: `pieces/state/scheduler/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). No change to
`state/event-log`, `state/checkpoint`, `integration/sql` or the Store
`retain` rule: the shared anchor rule stays, and the scheduler stops relying
on it for correctness. New external dependencies: none.

## Acceptance

- Regression, case A (issue #1124): `put_schedule("digest")`, `pause`,
  `put_schedule` generation 2, a consumer Writer checkpoint through
  `Elzoo.Checkpoint.take/4` and a Store `retain` through 3: `status/2` returns
  `{:error, :watermark_invalid}`, never `state: :active`. The test fails on
  the base commit.
- Regression, case B: the same retention through the stream tail: `get/2`
  and `status/2` return `{:error, :watermark_invalid}` and `list/2` reports
  the schedule with `error: :watermark_invalid`. Fails on the base commit.
- Regression, case C: two schedules with admitted occurrences, one retained
  through 1 by the consumer path: `tick/2` returns a map with
  `refused: :watermark_invalid` for that schedule and a normal decision for
  the other, with no raise; `reap/2` likewise. Fails on the base commit.
- `refused: :exception`: a schedule whose evaluation throws (forced through
  a test timezone Need that throws for that schedule's zone) yields that
  decision and its tick telemetry while the other schedule is ticked.
- `compact/2`: after compaction of a paused, redefined schedule with
  unsettled and terminal occurrences, `get/2`, `status/2` and the projected
  occurrences equal the values before compaction; a later `tick/2`,
  `resume/2`, `reap/2` and `delete/2` behave as on an uncompacted copy of the
  same history; dropped terminal ids stay terminal against forged stale
  records appended after the checkpoint; repeated compaction is idempotent;
  `compact_index/1` keeps `list/2` and tick enumeration unchanged.
- Fail-closed seeding: a damaged scheduler checkpoint on a pruned stream is
  `:watermark_invalid`; on an unpruned stream it is ignored and the full
  replay result is returned; a foreign-version checkpoint is never a seed.
- Compaction races: a concurrent append between checkpoint and retain keeps
  the new record and the projection; a concurrent retention conflict is
  `:contended`; an oversize snapshot is `{:error, {:invalid,
  :checkpoint_too_large}}` and retains nothing.
- PostgreSQL with real Oban: compaction drops a completed occurrence, keeps
  an in-flight one, and keeps an expired one whose cancellation fails; tick
  and reap after compaction match the uncompacted behaviour; consumer
  retention without a scheduler checkpoint fails closed on PostgreSQL too.
- Negative controls, recorded and reverted: restore the pruned-prefix skip
  (cases A–C fail); seed from a checkpoint of any version (foreign-seed case
  fails); drop all terminal occurrences without the cancellation/state check
  (the PostgreSQL keep case fails).
- `README.md` (with `## Changes`), `piece.json` and the index files are
  updated and consistent.
- Run `mix test pieces/state/scheduler/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report the
  commands and exit codes (or the exact local-service limitation per
  `AGENTS.md`). The Piece keeps durable state and concurrency: local small
  gate, full independent review, green exact-head hosted `check-piece` and
  the automated review pass (or its authorized replacement) before the merge
  queue.
