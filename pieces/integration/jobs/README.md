# integration/jobs

Oban translation: a unique job per `(queue, job_key)` (also after Oban prunes a finished row, while `elzoo_job_completions` keeps its terminal fact), `Elzoo.Jobs.enqueue/2` that reports only persisted job ids, a per-queue runner registration with `Elzoo.Jobs.Worker` (traps exits, maps an escaping exit to a snooze, refuses unknown args versions), and `Elzoo.Jobs.Relay` over one ELZ-009 outbox stream.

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
- Oban's uniqueness sees only `oban_jobs` rows. For a changeset of `Elzoo.Jobs.Worker` whose args carry the job's binary `queue` and a binary `job_key` (every `changeset/4`), `enqueue/2` also consults `elzoo_job_completions` in the same transaction as the insert, under Oban's unique advisory lock: a terminal fact of the key answers `{:ok, completed_id}` (the newest fact) and inserts nothing, without taking the lock, so such a key never answers `{:retry, :unique_lock_held}`; a fact committed between that lookup and the insert is found by a second lookup after the insert, and the new row is deleted in the same transaction (a delete, not a rollback, so a caller's surrounding transaction commits). Uniqueness after pruning lasts only while `elzoo_job_completions` keeps the row: after `prune_completions/2` removed it, or without `Elzoo.Jobs.Migration`, a pruned key is inserted again. A row deleted before any terminal state leaves no fact and is inserted again. The checks rely on READ COMMITTED (each statement sees the latest committed facts).
- With `Oban.Notifiers.Postgres` and `insert_trigger: true` (Oban's defaults for a Postgres repo), `enqueue/2` refuses every insert under an Oban prefix over 51 bytes with `{:error, :notifier_channel_too_long}` before Oban is called (a plain changeset before any query; a ledger changeset after only the ledger lookup's reads, so a key with a retained completion is still answered with its id and a caller's transaction stays usable): Oban sends `pg_notify("<prefix>.oban_insert", ...)` on the inserting connection, a channel over PostgreSQL's 63-byte identifier limit errors there, and that error would abort the enqueue transaction (rolling back the insert) or the caller's surrounding transaction. Use a prefix of at most 51 bytes, `Oban.Notifiers.PG`, or `insert_trigger: false`; `Elzoo.Jobs.Migration` still accepts prefixes up to 63 bytes for those setups.
- A snooze consumes no Oban attempt (Oban Basic engine), so an exit escaping the runner and a job whose queue has no registered runner snooze 5 s without bound: `max_attempts` never ends such a job. The caller owns the deadline (for example its Run deadline) and can watch Oban's `meta["snoozed"]` count.
- The Relay acks an item only when `handle` returns `:done`, or after the `dead_letter` sink returned `:ok` for `{:dead_letter, reason}` / a listed `dead_letter_reasons` skip. Without a sink a `{:dead_letter, reason}` item stays pending as `{:skip, {:dead_letter, :no_dead_letter_sink}}`, and a non-empty `dead_letter_reasons` without a sink is refused at start (`{:error, :invalid_options}`). Unhandled `{:skip, reason}`, a failing sink (or a raise) leaves the item pending, backs off exponentially up to `max_backoff_ms`, and the pass continues with the next item of the page. `Elzoo.Outbox.pending/3` returns the oldest `limit` items without an offset, so a full page of permanently skipped non-dead-lettered items blocks later items (stated limit). Delivery is at-least-once; no exactly-once delivery is claimed.
- Oban uniqueness is an advisory lock plus query, not a constraint; Lifeline rescue is time-based and can re-run live jobs (upstream).
- No general Oban wrapper, cron, Pro feature or cross-stream outbox discovery.

## Evidence and operations

- `test/elzoo/jobs_test.exs`: unique changesets, the persisted-id rule under a held lock, durable completion facts surviving Oban row deletion after terminal transition while vanished non-terminal rows stay `:absent`, enqueue of a pruned terminal key answering the completed id without an insert attempt until `prune_completions/2`, a completion committed and pruned between the ledger lookup and the insert (directly and inside a caller's transaction that still commits), a changeset inserting a terminal job bypassing the ledger, `Oban.Notifiers.Postgres` with a 52-byte prefix refusing `enqueue/2` with no row and a caller's transaction still usable while a 51-byte prefix or `insert_trigger: false` enqueues, and with that notifier a 52-byte prefix still answering a retained completion's id while a new key is refused in a caller's transaction that stays usable, worker dispatch/exit trapping/version refusal, a real Oban execution, `query/state/states/cancel` reaching only this Piece's worker in its Oban queue (`foreign_job_is_not_reached`, `own_job_is_reached`), relay batched ack/skip/dead-letter/backoff/telemetry/in-page continuation, a `{:dead_letter, reason}` item staying pending without a sink, the full-page limit and option validation (including `dead_letter_reasons` without a sink), and `unregister/1` of an unknown queue.

- telemetry: **supported** — Oban job and plugin events plus bounded Relay events `[:elzoo, :jobs, :relay, :pass]` and `[:elzoo, :jobs, :relay, :dead_letter]`.
- config: **supported** — Construction-time Relay store, stream, handle, limit, `interval_ms`, `max_backoff_ms`, `dead_letter`, and `dead_letter_reasons`; per-insert queue, key and provider budget; no hot change.
- control: **inherited** (oban) — Oban queue pause/resume and cancellation; the Relay has OTP start/stop only.

## Changes

- **2026-12-14** (upgrade note added 2026-12-23): the trigger function
  `elzoo_record_job_completion()` that `Elzoo.Jobs.Migration` installs is now
  `SECURITY INVOKER` with `SET search_path = pg_catalog, pg_temp`, and its
  casts and `now()` are qualified with `pg_catalog`. No reply changes. A
  database that ran the migration before this revision keeps the older
  function: taking the new source does not replace it, and nothing in the
  Piece checks which one is installed. How to move: call
  `Elzoo.Jobs.Migration.install_completions/1` in a new consumer migration,
  with the Oban prefix. It replaces the function and the trigger, keeps the
  `elzoo_job_completions` table and its rows, and backfills missing matching
  Worker completions. `install_completions/1` can be run again: its
  statements are `IF NOT EXISTS`, `OR REPLACE`, drop-then-create and
  `ON CONFLICT DO NOTHING`. Leave that migration's DDL transaction on (the
  Ecto default): the trigger is dropped, created and backfilled under one
  lock on `oban_jobs`, and outside one transaction a terminal transition
  between the drop and the create records no completion. While it runs,
  PostgreSQL's table lock for the trigger change holds back Oban's own
  inserts, fetches and state updates until the backfill scan of `oban_jobs`
  ends, so pick a quiet moment on a large table (upstream locking, not
  tested here). The backfill sees only terminal rows still in `oban_jobs`; a
  row Oban pruned before any trigger existed has no completion and stays
  `:absent`.

- **2026-12-13 (breaking)**: Three changed replies and one refused setup.
  1. `enqueue/2` of a `changeset/4` key whose finished job Oban already
     pruned now answers `{:ok, completed_id}` from `elzoo_job_completions`
     and inserts nothing; before, it inserted and ran a second job of the key.
     `enqueue/2` of such a changeset now opens its own transaction (or joins
     the caller's).
  2. `Elzoo.Jobs.Relay` without a `dead_letter` sink no longer acks a
     `{:dead_letter, reason}` item (which dropped it): it stays pending and the
     pass reports it in `skipped` as `{:dead_letter, :no_dead_letter_sink}`;
     a non-empty `dead_letter_reasons` without a sink is refused at start with
     `{:error, :invalid_options}` (before, those items were acked and lost).
  3. `unregister/1` of a queue without a runner returns `:ok` (was `false`).
  4. With `Oban.Notifiers.Postgres`, `insert_trigger: true` and an Oban
     prefix over 51 bytes, an `enqueue/2` that would insert answers
     `{:error, :notifier_channel_too_long}` and inserts no row (a key with a
     retained completion still answers its id); before, the
     failing `pg_notify` aborted a caller's transaction (and, inside
     `enqueue/2`'s own transaction, would roll back the insert).
  `Elzoo.Jobs.Migration` now derives the worker name its trigger and backfill
  match from `Elzoo.Jobs.Worker`, so a renamed copy records completions.
  How to move: to run a pruned key again, use a new `job_key` or remove its
  facts with `prune_completions/2`. Configure a `dead_letter` sink wherever
  `handle` returns `{:dead_letter, reason}` or `dead_letter_reasons` is
  set, or drop the reasons. A consumer that renamed the worker module and
  installed the trigger with the old name reruns
  `Elzoo.Jobs.Migration.install_completions/1` in a new migration (it replaces
  the trigger function and backfills terminal rows still in `oban_jobs`).
  With the Postgres notifier, shorten the Oban prefix to at most 51 bytes,
  switch to `Oban.Notifiers.PG`, or set `insert_trigger: false`.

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

- **2026-12-15 (breaking):**
  - `Jobs.changeset/4` now drops reserved `"v"`, `"queue"`, `"job_key"` (and atom `:v`, `:queue`, `:job_key`) keys from `backoff` and enforces canonical values instead of letting `backoff` overwrite them, and rejects structs and non-map `backoff` arguments.
  - `Jobs.prune_completions/2` now computes the cutoff in PostgreSQL (`pg_catalog.now() - pg_catalog.make_interval(secs => ...)`) and caps `older_than_seconds` to `1..2_147_483_647` (returning `{:error, :invalid_argument}` outside that range instead of risking clock-skew premature pruning or PostgreSQL date underflow).
  - `Jobs.state/3` now orders matching jobs by `desc: j.id` with `limit(1)`, and nested `enqueue/2` runs `insert_and_settle` inside an explicit `SAVEPOINT` while handling `{count, _}` from `delete_all` without `MatchError`.
  How to move: do not pass reserved keys (`v`, `queue`, `job_key`) or structs in `backoff`, and keep `prune_completions/2` retention windows within `1..2_147_483_647` seconds.

- **2026-12-14 (breaking):** `Jobs.Relay.init/1` now rejects improper
  `:dead_letter_reasons` lists and timer values (`:interval_ms` or explicit
  `:max_backoff_ms`) above `4_294_967_295` ms at startup with
  `{:stop, :invalid_options}` instead of crashing `Enum.all?/2` or
  `Process.send_after/3` later (the computed default `max_backoff_ms` when
  omitted is clamped to `4_294_967_295` ms). How to move: keep `:interval_ms`
  and explicit `:max_backoff_ms` within `1..4_294_967_295` and pass a proper
  list of atoms for `:dead_letter_reasons`.
