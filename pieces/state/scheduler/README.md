# state/scheduler

Durable schedule definitions plus the caller-driven driver that turns due
slots into occurrences under `delivery/trigger`'s identity and overlap
policy, and dispatches each admitted occurrence as one Oban job through
`integration/jobs`. ELZ-097.

## Contract

A schedule record `%{schedule_id, generation, spec, timezone?,
overlap_policy, dispatch, occurrence_ttl_ms?}` is durable: it survives
restart because every write goes to the ready Store, one atomic append batch
under stream-head CAS per schedule (`Store {:conflict, _}` → `:contended`,
the losing call changes nothing it had not already committed).

- `spec` is `{:cron, five_field_expression}` (minute resolution; `@reboot`
  and six-field/seconds forms refuse `:invalid_spec`) or
  `{:at, instant_unix_ms}` (one-shot; a past instant refuses).
- `timezone` defaults to `"Etc/UTC"`; any other IANA zone resolves through
  the `timezone_database` Need (a `Calendar.TimeZoneDatabase` — `tz`
  is the pinned provider; `Calendar.UTCOnlyTimeZoneDatabase` is the default
  and refuses non-UTC at definition). No global timezone state, no env reads.
- `overlap_policy` is `:skip | :replace | {:queue, n}` exactly as
  `delivery/trigger` declares (n ≤ `max_unsettled_per_schedule`).
- `dispatch` is `{queue, max_attempts, backoff_map}`. The queue is a nonempty
  UTF-8 string of at most 128 bytes. The occurrence id
  (`generation:instant:schedule_id`, encoded by trigger) is the `job_key`,
  so a re-enqueue after a crash resolves to the existing job. The backoff
  map is overlaid onto worker args, so the reserved keys `v`, `queue` and
  `job_key` refuse `:invalid_schedule` at definition — occurrence identity
  is untouchable.
- Occurrence identity keys on the UTC instant: an ambiguous local slot
  (fall-back) admits its first UTC match and records the second
  `skipped{ambiguous}`; a gap slot (spring-forward) produces no match.
  Slot evaluation is ordered by UTC instant, so a bounded tick's
  `max_slots_per_tick` truncation and its `backlog` count never skip a due
  instant that wall-clock order would have hidden. Long-outage scans stop
  after establishing the earliest bounded batch and capped backlog, with
  UTC-offset lookahead to preserve DST ordering; they do not materialize
  the full overdue interval.

`crontab` is the pinned cron evaluator. Oban's internal
`Oban.Cron.Expression` was evaluated and rejected: it is `@moduledoc false`
(not public API) and carries no ambiguity/gap semantics for the DST
contract. `tz` (Apache-2.0) is the pinned
`Calendar.TimeZoneDatabase` provider for non-UTC zones.

`tick/2` evaluates each active indexed schedule: first it reconciles
settlement of already-dispatched occurrences from Oban job state
(`:completed → acknowledged`, `:discarded`/`:cancelled → released`,
in-flight stays unsettled, unreadable or absent without durable completion
evidence increments `settlement_unknown` and leaves the occurrence unsettled) through fenced chunked appends, reloads, then restores trigger
from the durable `last_recorded_unix_ms` watermark + post-settlement
unsettled ids, boundary = the persisted last evaluated watermark
(`last_boundary`, or `last_tick_ok_at` for records predating it) when
`now - last_tick_ok_at <= max_availability_gap_ms` else `now` (a clock
regression beyond that refuses `:watermark_invalid`; bounded truncation
never reclassifies known-available backlog as offline catch-up), evaluate
at most `max_slots_per_tick` earliest due slots in UTC-instant order (rest
are `backlog`, capped at 1_000), admit through
`ScheduleOccurrence.admit_slots/3`, and atomically commit slot decisions +
watermark (the last evaluated instant only) + trigger state +
`last_tick_ok_at = now` + boundary + a bounded unsettled count. It then
enqueues admitted occurrences (`{:retry, :unique_lock_held}` records
`pending`, errors record `dispatch_error`, both retried next tick) and
persists the dispatch outcome through a fenced append. Dispatch checks the
current generation and occurrence before and after enqueue, cancels if a
terminal transition won, and expires overdue pending work before enqueue.
Every fenced effect
append re-validates the occurrence under CAS — terminal states
(`settled`, `expired`, `replaced`, `redefined`) are sticky, so a stale
dispatch or slot record can never resurrect an occurrence. Replacement and
redefinition stop future dispatch attempts for superseded occurrences.
Neither cancels previously dispatched jobs. Workers that must suppress
obsolete work need their own fence before applying effects.

`reap/2` runs the same settlement reconcile for every unsettled occurrence
before the TTL split — a terminal Oban state wins over expiry, so a job
that completed before its first post-TTL reap settles `acknowledged`,
never `expired` — then expiry: unsettled occurrences older than
`occurrence_ttl_ms` are recorded `occurrence_expired` (the released
settlement that frees the overlap slot) and their live Oban job is
cancelled. Each reap also retries cancellation for historical expired
occurrences to recover a crash between the expiry commit and cancellation.
No durable cancellation receipt is stored: even successful cancellations
are repeated. This costs one cancellation lookup per retained expired
occurrence per reap; the unsettled-work bound does not bound these historical
lookups, and `compact/2` bounds the retained history (below). Cancellation
remains best effort and does not reopen terminal occurrences.

`pause/2`, `resume/2`, `delete/2` are durable control transitions.
`delete/2` appends `schedule_deleted` with as many released
`occurrence_settled` rows as fit `max_batch_size` in one batch at the
loaded head revision; that batch is its commit point. The remaining released
rows follow in chunks that carry the revision chain: a concurrent write stops
the delete as `:contended` without rebasing (the deletion stays committed),
and repeating delete appends the rest. It then cancels the jobs by
`(queue, job_key)` and retires the index. Index retirement failures surface;
repeating delete retries cancellation and retirement. Cancellation uses each
occurrence's original queue and remains the jobs boundary's best-effort action.

A redefinition (`put_schedule/2` with a greater `generation`) appends
`schedule_defined` with as many `occurrence_redefined` rows as fit
`max_batch_size` in one batch at the loaded head revision. That batch is the
commit point: a conflict there is `:contended` and writes nothing, and once it
commits the ledger projects every older-generation unsettled occurrence as
`redefined`. The remaining `occurrence_redefined` rows are a best-effort
audit tail: each chunk is appended at the current head, re-reading the head on
a conflict at most five times per chunk; a chunk that still fails (conflicts
exhausted, an unreadable head, a rejected or indeterminate write) ends the
tail and does not undo the redefinition. The reply is
`{:ok, %{redefined, generation: {old, new}, superseded, revision, audit_complete}}`:
`audit_complete` is `true` when every audit row was written and `false`
when the tail ended early, and `revision` is the revision of the last batch
this call committed. `get/2`, `list/2`, `status/2` report
the durable projection.

Both `tick/2` and `reap/2` are caller-driven entry points — no loop, no supervisor,
no scheduler engine. The consumer wires its own timer (`delivery/time`) and
supplies `now` via the bound `clock` or `opts[:now]`. One schedule never
stops the round: an exception, exit or throw inside its evaluation is that
schedule's `refused: :exception` decision (with the same bounded tick
telemetry), and every other schedule is still ticked or reaped.

### Retention

The scheduler owns the retention of its streams. `compact(scheduler, id)`
loads the schedule's projection at head revision `R`, writes the
scheduler's own checkpoint of it through `state/checkpoint` under the fold
version `checkpoint_version/0` (a strict, self-describing JSON snapshot:
definition, control, tick fields and the kept occurrences), reads it back
and checks that it decodes to that snapshot, and only then retains the
stream through `R`. `compact_index(scheduler)` does the same for the index
stream. Both return `{:ok, %{stream, retained_through, revision}}`; a
competing retention is `:contended`, a snapshot over the Store's
`max_checkpoint_bytes` is `{:invalid, :checkpoint_too_large}` and retains
nothing, and a deleted schedule is not compacted (`:not_found`; its
repeatable delete needs every occurrence).

The snapshot keeps every unsettled occurrence. It drops a terminal one only
when no job of it can still need cancelling: settled via `completed`,
`discarded` or `cancelled`; expired once the best-effort
`Elzoo.Jobs.cancel/3` that each reap repeats returns `{:ok, _}`; replaced or
redefined with a recorded job whose Oban state is terminal or absent. Every
other terminal occurrence is kept (with Oban unreachable, expired ones stay
until a later compaction). Dropped occurrences stay terminal: after a seed,
an effect record for an id the snapshot does not hold, or an admission of it
at or below the snapshot's watermark, is ignored.

Every projection starts from the latest usable scheduler checkpoint (valid,
same stream, undamaged cursor, `low_water <= sequence <= revision`, witness
digest equal to the stored row while that row exists) and otherwise from
sequence 1, reading only up to the sampled head revision. It never starts a
pruned stream from defaults: a stream with `low_water > 0` and no usable
scheduler checkpoint, a stream with records but no definition, an admission
before any definition or a sequence gap is unreadable, and every operation
on that schedule returns `:watermark_invalid` (never `:not_found` and never
the default `:active` state). A checkpoint under another fold version, such
as the consumer's own Writer checkpoint, is never a seed — so a consumer
retention of a `scheduler` stream through the Store fails closed. Records
below `low_water` cannot be recovered; such a schedule must be defined
again under a new id. `list/2` reports a schedule it cannot read as
`%{schedule: id, error: reason}` instead of hiding it (a phantom index
entry of a crashed create is still omitted).

## Streams

Each schedule's ledger lives in stream `scheduler/<schedule_id>`; a small
index stream `scheduler` registers ids for enumeration. All record kinds
(`kinds/0`) are `:non_state_bearing` and decode self-contained
`schema_version` 1 JSON payloads; merge `Elzoo.Scheduler.kinds()` into the
consumer fold and keep version `1` in `fold.versions`.

## Failure taxonomy

`:not_found`, `:invalid_schedule`, `:invalid_spec`, `:invalid_clock`
(returned by `put_schedule/2`, `pause/2`, `resume/2`, `delete/2`, `tick/2`,
and `reap/2` when `clock.()` or `opts[:now]` raises/exits/throws or is not a
nonnegative integer Unix ms timestamp), `:invalid_opts` (from `tick/2` and
`reap/2` when `opts` is not a keyword list; `new/1` uses `{:invalid, :opts}`
and `{:invalid, :fold}` for invalid option/store shapes), `:generation_conflict`,
`:contended`, `:watermark_invalid`, `:invalid_slots` (trigger refused the
evaluated batch), `:paused` and `:retired` (per-schedule tick/reap refusals),
`:store_unavailable` (read failure), `:store_indeterminate` (write outcome unknown),
`:exception` (a per-schedule tick/reap refusal for an exception, exit or
throw in that schedule's evaluation), `{:invalid, reason}` from `compact/2`
and `compact_index/1` (a Store refusal such as `:checkpoint_too_large`),
`:caller_transaction` (passed through the Store).

`settlement_unknown` and `dispatch_errors` are decision counts. The
corresponding events are `:settlement_unknown` and `:dispatch_error`.
Oban unavailability contributes to those counts.

## Limits

At-least-once dispatch only — the worker must be idempotent on the
occurrence id. The index stream is a Piece detail; a crashed create can
leave a phantom index entry until delete. Replay scans the schedule stream
after the latest scheduler checkpoint (bounded pages); `compact/2` and
`compact_index/1` bound the streams — never retain a `scheduler` stream
through the Store directly. `backlog` is exact to 1_000. See `piece.json`
for the full list.

## Evidence

`test/elzoo/scheduler_test.exs` (S0–S34, Memory double + manual clock),
`test/elzoo/scheduler_retention_test.exs` (R1–R16, retention and compaction
on the Memory double) and `test/elzoo/scheduler_postgres_test.exs` (P1–P14,
disposable PostgreSQL schema + real Oban) — see `piece.json` for the claims
each scenario grounds.

## Changes

### 2026-12-24 — unknown Store writes, the redefined count and queue text

- An indeterminate Store write now returns
  `{:error, :store_indeterminate}` or sets `refused: :store_indeterminate`
  instead of reporting unavailability. Reconcile durable state before retrying.
  The best-effort redefinition tail still reports `audit_complete: false`.
  Drop the always-zero `redefined` key from tick and reap decision matches
  and tick telemetry consumers. Read `superseded` from `put_schedule/2` instead.
  Supply UTF-8 queue names. Invalid bytes now return `:invalid_schedule`
  before registration instead of raising during JSON encoding.
- The unused accessors `version/0`, `index_kinds/0`, `schedule_kinds/0`,
  `slot_decisions/0`, `skip_reasons/0`, `dispatch_phases/0`,
  `settlement_kinds/0` and `settlement_vias/0` of `Elzoo.Scheduler.Record`
  are removed. Copy the lists from the module if you called them.

### 2026-12-14 — clock/now validation, lazy clock evaluation, and witness row hardening

- `put_schedule/2`, `pause/2`, `resume/2`, `delete/2`, `tick/2`, and `reap/2` now validate the
  resolved timestamp (`Record.instant?/1`, nonnegative integer Unix ms) before writing any
  schedule or global index record, returning `{:error, :invalid_clock}` (or `{:error, :invalid_opts}`
  for non-keyword `opts` in `tick/2`/`reap/2`) instead of persisting an undecodable `"at"` field
  that permanently bricks the schedule or global `scheduler` index stream.
- `tick/2` and `reap/2` now evaluate `scheduler.clock.()` lazily only when `opts[:now]` is
  omitted, rather than eagerly before `Keyword.get/3`.
- `Ledger.seeded_rows/4` safely inspects `Map.get(row, :digest) === seed.digest` on witness rows
  missing `:digest` instead of raising `KeyError`, and `new/1` refuses non-keyword `opts` with
  `{:error, {:invalid, :opts}}` and struct/non-keyword Store options with `{:error, {:invalid, :fold}}`.

How to move: ensure custom clocks and `opts[:now]` values supply nonnegative integer Unix ms
timestamps and keyword option lists.

### ELZ-485 — retention through scheduler-owned checkpoints (issue #1124)

What changes for a copy:

- A pruned stream (`low_water > 0`) without a scheduler checkpoint no
  longer folds its surviving records into default state. `get/2`,
  `status/2`, `pause/2`, `resume/2`, `delete/2`, `put_schedule/2` return
  `{:error, :watermark_invalid}`, and `tick/2`/`reap/2` refuse the schedule
  with `refused: :watermark_invalid`, where before a paused schedule read
  `:active`, a schedule pruned through its tail read `:not_found`, and an
  admitted occurrence made `tick/2` raise for every schedule.
- `list/2` now includes `%{schedule: id, error: reason}` for a schedule it
  cannot read (`:watermark_invalid` or `:store_unavailable`) instead of
  omitting it.
- `tick/2` and `reap/2` return `refused: :exception` for a schedule whose
  evaluation raises, exits or throws, instead of failing the whole round.
- New: `compact/2`, `compact_index/1`, `checkpoint_version/0`. New source
  dependency: `state/checkpoint` (take it with the scheduler).
- The Store must answer `latest_checkpoint` and `read_checkpoint` (every
  ready Store does; a consumer wrapper Store must forward them).

How to move: replace every consumer retention of `scheduler` and
`scheduler/<id>` streams through the Store with `Scheduler.compact/2` and
`Scheduler.compact_index/1`, and keep `checkpoint_version/0` out of the
consumer's fold versions. No stored record format changes: streams without
a checkpoint keep projecting by full replay, so no migration step is
needed. A stream that a consumer already pruned cannot be recovered (its
records below `low_water` are gone); it now reads `:watermark_invalid`, and
the schedule must be defined again under a new id. The old id cannot be
cleared: `put_schedule/2` and `delete/2` on it return `:watermark_invalid`,
and the Store has no call to delete a stream. It keeps failing closed:
`list/2` reports it with its error and `tick/2`/`reap/2` refuse it, so its
unknown occurrences are never dispatched again. A pruned index stream
cannot be repaired in place: the consumer moves the scheduler to a new
Store namespace. A compaction interrupted between its checkpoint and its
retain resumes: the next `compact/2` at the same revision verifies its own
checkpoint and retains.

### 2026-12-14 — `list/2` option validation (breaking)

- `list/2` now validates that `opts` is a proper keyword list and that `:limit`
  (when given) is a non-negative integer, returning `{:error, :invalid_opts}`
  otherwise (matching `tick/2` and `reap/2`). Previously, non-keyword or
  improper `opts` and float `:limit` raised, negative `:limit` returned
  `{:ok, []}`, `limit: nil` returned the full page, and other non-integer values
  such as `limit: :bad` silently clamped to `max_schedules`.

How to move: pass a proper keyword list with a non-negative integer `:limit`
(or omit `:limit`).

### 2026-12-13 — redefine reports its audit tail

- The reply of a redefinition gains `audit_complete` (additive). Before, an
  overflow `occurrence_redefined` chunk that failed was dropped silently and
  the reply looked the same as a complete one.
- The Contract text now says what the code has done since 2026-12-10: the
  first batch is the commit point of redefine and of delete; the redefine
  audit tail is best-effort and appended at the current head (it is not fenced
  by the loaded revision). The behaviour of redefine and delete is unchanged.

How to move: nothing is required. A caller that needs every audit row checks
`audit_complete`; the redefinition itself is committed either way, and its
occurrences are projected `redefined` without the missing rows.

### 2026-12-10 — atomic redefine/delete, single-clock create, undispatched compaction, pruned-job settlement

- `put_schedule/2` now samples the clock once per call instead of twice on
  create.
- `redefine` and `delete` now commit the definition/deletion record and
  occurrence tombstones atomically in one `DurableLog.append/4` batch (within
  `max_batch_size`, with `Ledger` folding older-generation unsettled occurrences
  as `:redefined` on `schedule_defined` so larger batches remain crash-safe).
- `compact/2` can now drop undispatched (`job_id == nil`) `:replaced` and
  `:redefined` occurrences once `Jobs.states/3` confirms no live Oban job
  exists for the occurrence key.
- Settlement through `integration/jobs` now survives `Oban.Plugins.Pruner`
  row deletion when the host has applied `Elzoo.Jobs.Migration`.

How to move: apply `Elzoo.Jobs.Migration` in PostgreSQL deployments; no stored
scheduler record format changes.
