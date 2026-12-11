# integration/jobs

Oban 2.24.2 translation: a unique job per `(queue, job_key)`, `Elzoo.Jobs.enqueue/2` that reports only persisted job ids, a per-queue runner registration with `Elzoo.Jobs.Worker` (traps exits, maps an escaping exit to a snooze, refuses unknown args versions), and `Elzoo.Jobs.Relay` over one ELZ-009 outbox stream.

## Copy and providers

Select `integration/jobs` with `mix elzoo.take`; the dependency-closed copy is
owned by the consuming application, without Elzoo.Application. See
[consuming](../../../docs/consuming.md). Piece dependencies: `state/event-log`, `state/outbox`.
Providers: `oban`, `ecto_sql`, `postgrex`, `telemetry`, `elixir`, `otp`; exact versions, source lists
and claim-level grounding are in [piece.json](piece.json). The consumer owns the
Oban instance, queues, Lifeline settings and runs `Elzoo.Jobs.Migration` (which
runs `Oban.Migration` and installs the `elzoo_job_completions` table and trigger).

## Boundary and limits

- `enqueue/2` returns `{:ok, id}` only for a persisted job (new or `conflict?: true` with an id); `conflict?: true, id: nil` (unique advisory lock held by an uncommitted inserter) is `{:retry, :unique_lock_held}`.
- The Relay acks an item only when `handle` returns `:done` or (when configured) `{:dead_letter, reason}` / a listed `dead_letter_reasons` skip; unhandled `{:skip, reason}` (or a raise) leaves it pending, backs off exponentially up to `max_backoff_ms`, and the pass continues with the next item of the page. `Elzoo.Outbox.pending/3` returns the oldest `limit` items without an offset, so a full page of permanently skipped non-dead-lettered items blocks later items (stated limit). Delivery is at-least-once.
- Oban uniqueness is an advisory lock plus query, not a constraint; Lifeline rescue is time-based and can re-run live jobs (upstream).
- No general Oban wrapper, cron, Pro feature or cross-stream outbox discovery.

## Evidence and operations

- `test/elzoo/jobs_test.exs`: unique changesets, the persisted-id rule under a held lock, durable completion facts surviving Oban row deletion after terminal transition while vanished non-terminal rows stay `:absent`, worker dispatch/exit trapping/version refusal, a real Oban execution, `query/state/states/cancel` reaching only this Piece's worker in its Oban queue (`foreign_job_is_not_reached`, `own_job_is_reached`), relay batched ack/skip/dead-letter/backoff/telemetry/in-page continuation, the full-page limit and option validation.

- telemetry: **supported** — Oban job and plugin events plus bounded Relay events `[:elzoo, :jobs, :relay, :pass]` and `[:elzoo, :jobs, :relay, :dead_letter]`.
- config: **supported** — Construction-time Relay store, stream, handle, limit, `interval_ms`, `max_backoff_ms`, `dead_letter`, and `dead_letter_reasons`; per-insert queue, key and provider budget; no hot change.
- control: **inherited** (oban) — Oban queue pause/resume and cancellation; the Relay has OTP start/stop only.

## Changes

- **2026-12-10**: Added `Elzoo.Jobs.Migration` (`elzoo_job_completions` table
  and atomic `AFTER INSERT OR UPDATE OF state ON oban_jobs` trigger) plus
  `Jobs.prune_completions/2` so `state_by_id/2`, `state/3`, and `states/3`
  preserve terminal completion states (`completed`/`discarded`/`cancelled`)
  after `Oban.Plugins.Pruner` deletes finished `oban_jobs` rows while keeping
  vanished non-terminal rows `:absent`. Updated `Jobs.Relay` to batch acks via
  `Outbox.ack_batch/2`, apply exponential backoff (`max_backoff_ms`), support
  explicit poison-pill dead-lettering (`dead_letter`, `dead_letter_reasons`,
  `{:dead_letter, reason}`), and emit bounded telemetry events.
  How to move: run `Elzoo.Jobs.Migration.up/1` in the consuming application's
  database migrations and schedule `Jobs.prune_completions/2` on a retention
  window exceeding scheduler/durable-job settlement lag.

See [ELZ-010](../../../docs/work/ELZ-010.md). No exactly-once delivery is claimed.
