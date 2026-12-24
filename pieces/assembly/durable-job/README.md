# assembly/durable-job

Durable tally job flow over the ELZ-009 Store and Oban: `Elzoo.DurableJob.submit/5`, `cancel/3`, `status/2`, an ELZ-010-owned Submitter per queue, the Relay and the worker shell. One exemplar of durable attempts over a pure computation; not a workflow engine.

## Copy and providers

Select `assembly/durable-job` with `mix elzoo.take`; the dependency-closed copy is
owned by the consuming application, without Elzoo.Application. See
[consuming](../../../docs/consuming.md). Piece dependencies: `workflow/state-machine`,
`integration/jobs`, `state/event-log`, `state/outbox`, `integration/sql`, `delivery/retry-timeout`.
Providers: `oban`, `jason`, `ecto_sql`, `postgrex`, `elixir`, `otp`; exact versions are in
[piece.json](piece.json). Configure the Store with `Elzoo.DurableJob.Run.store_fold/0` and
`Run.limits/0`. The Store must implement the lookup keys of `state/event-log`
(`lookup/3`): Memory does; on PostgreSQL run
`Elzoo.DurableLog.Postgres.LookupMigration` after `Elzoo.DurableLog.Postgres.Migration`,
and on a database that already holds submission streams then
`Elzoo.DurableJob.LookupBackfill` (see Changes). Start `{Elzoo.DurableJob, queue: ..., store: ..., repo: ..., oban: ...}` under
your supervisor and add the queue to your Oban config.

## Flow

`submit` (guarded) → Submitter looks the job key up in the Store's key index
and, for a new key, appends `requested` (keyed by its job key) + a `jobs` outbox
item on `jobs/<queue>` → Relay writes `accepted` on `job/<queue>/<job_key>` and inserts the
unique Oban job → each execution classifies its start (`start_input/4`), records
`attempt_started{n, oban_job_id, oban_attempt}`, runs the pure handler once and
records `succeeded` / `attempt_failed` / `failed` / `exhausted` / `expired` by CAS.
Stale results and stale starts snooze; a duplicate job yields `{:cancel, :duplicate_job}`.
`cancel` also works before the relay ran (it writes `cancelled` as the first Run
record and the relay acks it without a job).

> A submit of a stored job key is answered from the stored request,
> whatever the clock says: `{:duplicate, status}` for the same request
> and `{:error, :job_key_conflict}` for another, also after the deadline
> of the request. A submit of a job key that is not stored, with a
> deadline that is not later than the clock, is
> `{:error, {:invalid, :deadline_ms}}` and stores nothing.

Every other field and a `deadline_ms` that is not an integer of magnitude at most
2^53 are checked before the Submitter is asked; the comparison of `deadline_ms` with the clock happens
only for a key that is not stored. So a late submit reaches the Submitter and can
get the results of that call (`{:error, :unavailable}` and other Submitter errors,
and `{:indeterminate, info}` when the call exits), although a late submit of a new
key appends nothing.

## Boundary and limits

Registration and Submitter ignore unrelated messages. Registration still stops
on an exit message, and Submitter clears its Writer when that Writer exits.

- **Schema evolution is deferred.** Only `schema_version` 1 exists. Any other record version is refused as damaged (`{:cancel, :damaged}`, `status/2` → `{:error, :damaged}`) and any other job-args version is refused with `{:cancel, :unsupported_version}`; nothing is upcast. `state/schema-evolution` stays planned. The first format change must meet ELZ-010's R6/R9 requirements in full under a new task (golden corpora written by each version, pinned bytes, mix check failing on missing/changed/unpinned corpora, a frozen older reader, `unwritable_version`), and changed accepted inputs follow the Piece-ID evolution rule. Mixed-version rolling deploys are unsupported.
- No exactly-once execution: a Lifeline rescue can run a live attempt concurrently; its results are fenced by the Store CAS and attempt identity, and the rescue consumes Run budget (a Run can reach `exhausted` without a failed attempt).
- A stalled Run (non-terminal, provider job terminal or gone) is reported by `status/2` (`stalled: true`), never repaired; its deadline is not recorded. Deadlines use the worker node's clock and are evaluated only when a worker runs.
- Writer calls are bounded by `writer_timeout_ms` (default 35_000 = the PostgreSQL Store's 30_000 ms write timeout + 5_000 margin; an integer in `1..1_431_654_098`, any other value makes `start_link/1` raise `ArgumentError`). A call that exits is a snooze in the worker and `{:indeterminate, info}` from `submit`/`cancel`; a write blocked longer than Lifeline's `rescue_after` gets the live execution rescued (one Oban attempt each), so repeated blocked writes can discard the job and stall the Run.
- Submits per queue are serialized through one Submitter and one CAS row; submission and Run streams are not retained. Job-key uniqueness is the Store's lookup key index (ELZ-455): each requested record carries its job_key as its lookup_key, a submit, known? or status of an unstarted Run is one indexed lookup, and the Store refuses a second record with the same key; the submission Writer starts at the head (start: :head) and keeps no per-key or per-record state, so neither per-call cost nor Submitter memory nor a Submitter start grows with the number of keys (a Writer start reads the head and the row above it, re-reading a bounded number of times while other writers commit, then the guard reads the head, the last record and one lookup).
- Lookup keys are a required Need (ELZ-455): the Store must implement Elzoo.DurableLog lookup/3 (Memory, or integration/sql after Elzoo.DurableLog.Postgres.LookupMigration). Records written before this change carry no key: run Elzoo.DurableJob.LookupBackfill (after LookupMigration) before starting the new code. At each start of the Submitter's Writer, the last record of the stream must be a version-1 requested record whose job_key the lookup finds at that record's own sequence; the guard passes when that record is found at its own sequence; a key absent or found at another sequence, or a Store without lookup keys, makes submit, known? (status of an unstarted Run, cancel before the relay) return {:error, :unmigrated}; a last record that is missing, fails validation, is of another kind or version, or has no valid job_key, or a lookup reply that is damaged, gives {:error, :damaged}; a Store read that fails gives {:error, :unavailable}. Nothing is appended unless it passes. The guard reads only the last record, so it certifies a stream only with intact history and a whole backfill: an unkeyed record before a keyed last one (a partial backfill, which LookupBackfill's single statement does not leave) is not detected. Once the guard passes on a healthy queue, an empty job_key given to known? is {:ok, false} and to status or cancel (with a valid requester) {:error, :not_found}, as before; other invalid keys are not promised that answer (a Run-stream read or the guard may answer first). The Submitter detects damage only in the records it reads: a record found by lookup that fails validation, is not a version-1 requested record, or whose payload names another job key, and the last record at a Submitter start, give {:error, :damaged}; damage elsewhere in the submission stream is not detected by submits (before, any damaged record refused every submit). Run.submission_fold/0 keeps no state (model nil).
- Entry points refuse with `{:error, :caller_transaction}` before any I/O only for the **configured Repo**; Store use inside a caller transaction is ELZ-032 ([#52](https://github.com/balungpisah/elzoo/issues/52)).
- The handler must be pure and deterministic (assumption); no external Effect is dispatched. An effectful step needs ELZ-023 `delivery/effect-intent` (not adopted).
- After a cancel/3 start or result timeout, a late internal reply is dropped: both replies go to a process alias of the caller that is deactivated (and any reply already delivered flushed) before cancel/3 returns, so no message of the call is left in the caller's mailbox.
- A Run stream whose replay fills the Writer's bound (10,000 full 1,000-row pages, `state/event-log`) is refused for good, never snoozed: the worker returns `{:cancel, :replay_too_long}`, `cancel/3` `{:error, :replay_too_long}` and the Relay `{:skip, :replay_too_long}` (the item stays pending unless `relay_dead_letter_reasons` names `:replay_too_long`). The Run is not marked terminal.
- While an Assembly is stopped, Oban jobs for its queue keep snoozing without charging attempts and without recording a deadline; nothing bounds that snooze loop until the Assembly starts again.

## Evidence and operations

- `test/elzoo/durable_job_test.exs`: listed scenarios DJ1–DJ8, DJ10–DJ17, DJ19–DJ22 and DJ12b on Memory and a disposable PostgreSQL with Oban.
  The same file checks that Registration and Submitter keep their state after
  an unrelated message and that a direct Submitter start, submit and lookup
  refuse a timeout above 4,294,967,295 ms before dispatch.
- `test/elzoo/durable_job_restart_test.exs`: DJ9, SIGKILL of a separate OS process mid-attempt and Lifeline resume at attempt 2.
- `test/elzoo/durable_job_lookup_test.exs`: ELZ-455 (#1125) listed scenarios: a Submitter start over a 20,000-key Memory queue reads the head, the last record and one lookup and no record page; the Submitter's Writer state has equal size at 100 and 20,000 keys and stays constant across submits, and the medians of 15 known?, duplicate and new submits at 20,000 keys stay within 4x (+2 ms) of those at 100 keys; two Submitters racing one key on Memory and PostgreSQL give one record and one duplicate; a record failing validation or naming another key is :damaged; on PostgreSQL, unkeyed pre-task records and a Store without LookupMigration are :unmigrated, a backfill over a stream holding one key twice fails whole, and after LookupBackfill old keys are duplicates or conflicts and new keys append.

- telemetry: **supported** — the `runtime/telemetry` `:job` events at the worker (`operation: :perform`) and the Relay (`operation: :relay`); see Telemetry below. Oban also emits its own job events.
- config: **supported** — Start-time queue, Store, Repo, Oban, handler, clock, slack, snooze, relay limit/interval; per-submit budget, backoff and absolute deadline fixed for the Run; no hot change.
- control: **supported** — `cancel/3` and read-only `status/2`; Submitter and Relay have OTP start/stop only (one_for_one); stop/kill releases the queue registration; no pause/drain.

`cancel/3` results (complete): `{:ok, :cancelled}`, `{:error, {:terminal, phase}}`,
`{:error, :not_found}`, `{:error, {:invalid, :requested_by}}` (UTF-8 binary of
1..200 bytes without NUL required), `{:error, :not_started}` (no live Assembly
registration for the queue), `{:error, :caller_transaction}`, `{:error, :damaged}`,
`{:error, :unmigrated}` (a cancel before the relay asks the Submitter; see Changes),
`{:error, :replay_too_long}` (the Run stream outgrew the Writer's replay bound),
`{:error, :unavailable}` (nothing was sent, including an absent Task.Supervisor),
`{:error, :contended}`, `{:error, {:rejected, reason}}`, `{:indeterminate, info}`
(a write may have been sent, including a Writer call exit or timeout, a task start
exit other than `:noproc` or the 5 s start timeout).

Lifecycle: `Elzoo.DurableJob.Registration` (first child) owns the queue's
registration and erases it when it terminates; entry points and the worker
also require its pid to be alive. After a stop or a kill the entry points
return `{:error, :not_started}` and pending jobs snooze without running a
handler; starting the same queue again re-registers.

## Telemetry (ELZ-052)

Evolution note: observation added through `runtime/telemetry` (ELZ-052,
[#108](https://github.com/balungpisah/elzoo/issues/108)); inputs, outputs,
state, delivery and failure guarantees are unchanged; **no Contract change**,
so the Piece ID is kept. Reason: operators need consistent observations of job
execution without reading code. The added Need is the `telemetry` library,
already loaded by Oban.

- `[:elzoo, :job, :start | :stop | :exception]` with `operation: :perform`
  around `Elzoo.DurableJob.perform/2` (worker execution) and
  `operation: :relay` around `Elzoo.DurableJob.relay/2` (one Relay item).
  Keys and units: `pieces/runtime/telemetry/README.md`. `request_ref` is the
  SHA-256 hex of the `job_key`; the key, input and results are never emitted.
- No emission sits inside the Writer timeout or any other Adapter timer; a
  raise or throw inside an execution emits `:exception` and is re-raised
  unchanged.
- Limit: a handler's run time is elapsed time; a handler slower than the remaining deadline makes the operation expire exactly as any other delay would.
  The worker `:start` event precedes the Run deadline readings; a handler
  slower than Lifeline's `rescue_after` lets Oban rescue the live execution, as
  any other slow execution would.
- Handlers must be fast and non-blocking: offload export or any slow work to
  another process. A handler that fails is detached by `telemetry` and does
  not change a result.

## Results

Written from `lib/elzoo/durable_job.ex`, `lib/elzoo/durable_job/run.ex` and
`lib/elzoo/durable_job/submitter.ex` and their tests. Every entry point first
returns `{:error, :not_started}` when no Assembly runs for the queue (or its
owner is dead), `{:error, :caller_transaction}` when the configured Repo is
in a transaction in the calling process, and `{:error, :unavailable}` when the
configured Repo is stopped or not started; `cancel/3` checks `requested_by`
before all three. The guard results of [Boundary and limits](#boundary-and-limits)
(`{:error, :unmigrated}`, `{:error, :damaged}`, `{:error, :unavailable}`)
apply wherever the Submitter is asked (`submit`, and `cancel` and `status` of
a Run that was not accepted yet).

| Call | Results |
| --- | --- |
| `submit(queue, job_key, input, policy, deadline_ms)` | `{:error, {:invalid, :job_key \| :input \| :max_attempts \| :backoff \| :deadline_ms}}` (first failing field; `:deadline_ms` here when it is not an integer of magnitude at most 2^53, `:backoff` also for a backoff above 2^53); `{:ok, %{phase: :submitted}}` when the `requested` record and its `jobs` outbox item commit; `{:duplicate, status}` for a stored key with the same request, `status` being what `status/2` returns; `{:error, :job_key_conflict}` for a stored key with another request; `{:error, {:invalid, :deadline_ms}}` for a key that is not stored and a deadline not later than the clock (nothing stored); `{:error, {:rejected, reason}}` for a Store refusal; `{:error, :contended}` after three conflicting rounds; `{:error, :unavailable}` when no Submitter receives the call; `{:indeterminate, info}` when the call exits or the append is indeterminate |
| `cancel(queue, job_key, requested_by)` | `{:error, {:invalid, :requested_by}}` unless `requested_by` is 1..200 bytes of UTF-8 without NUL; `{:ok, :cancelled}` when the `cancelled` record commits (the Oban job is then cancelled best-effort); `{:error, :not_found}` for a key that was never submitted; `{:error, {:terminal, phase}}`; `{:error, :damaged}` for a damaged Run stream; `{:error, :replay_too_long}` when the Run stream outgrew the Writer's replay bound; `{:error, :unavailable}` when the Run Writer cannot start otherwise or the task supervisor is gone; `{:error, {:rejected, reason}}`; `{:error, :contended}` after three conflicting rounds; `{:indeterminate, info}` when the start or the result of the cancel task times out or exits, or the write is indeterminate |
| `status(queue, job_key)` | `{:ok, %{phase, attempts_made, deadline_ms, result, stalled}}`, with `phase: :submitted`, `attempts_made: 0`, `deadline_ms: nil`, `result: nil` and `stalled: false` for a stored key whose Run is not accepted yet; `{:error, :not_found}`; `{:error, :damaged}`; `{:error, :replay_too_long}` when the Run stream outgrew the replay bound; `{:error, :unavailable}` for a failed Store read |

Worker execution results (Oban return values):

| Situation | Result |
| --- | --- |
| Run stream damaged | `{:cancel, :damaged}` |
| Run stream outgrew the Writer's replay bound (10,000 full 1,000-row pages) | `{:cancel, :replay_too_long}` |
| Run Writer cannot start for another reason or its call exits; Run not accepted yet; a stale start (`:yield_stale`); no begin after a start (`:no_change`); a write that is neither committed nor conflicting; three conflicting rounds | `{:snooze, snooze}` |
| Run already terminal | `{:cancel, phase}` |
| Start decided `:record_expired` / `:record_exhausted` and recorded | `{:cancel, :expired}` / `{:cancel, :exhausted}` |
| Another job bound to the Run (`:yield_duplicate`) | `{:cancel, :duplicate_job}` |
| `attempt_started` committed; the handler ran once and its result was recorded as `succeeded` / `attempt_failed` / `exhausted` / `failed` / `expired` | `:ok` / `{:error, :retry}` / `{:cancel, :exhausted}` / `{:cancel, :failed}` / `{:cancel, :expired}` |
| The result is stale against the refolded Run (`:no_change`) | `{:cancel, phase}` when the Run is terminal, else `{:snooze, snooze}` |

The handler's `{:ok, integer}` is a success, `{:error, :permanent}` a
permanent failure, and any other value, raise, throw or exit a retryable
failure. The decisions are those of `workflow/state-machine`'s decision table.

Relay results per outbox item (`Elzoo.Jobs.Relay` acks only `:done`):
`:done` when the `accepted` record commits and the Oban job is persisted, when
an accepted Run's job is persisted again, when the Run starts with `cancelled`,
or when it is terminal; `{:skip, :malformed}` for a payload that is not a valid
request; `{:skip, :foreign_run}` when the Run was accepted from another submission;
`{:skip, :indeterminate}`, `{:skip, :contended}`, `{:skip, {:rejected, reason}}`,
`{:skip, :damaged}`, `{:skip, :replay_too_long}`, `{:skip, :unavailable}`, `{:skip, :unique_lock_held}` and
`{:skip, {:insert, reason}}` otherwise.

## Changes

- **2026-12-24 (breaking for direct Submitter callers)** Use `0..4_294_967_295`
  milliseconds or `:infinity` for direct Submitter calls and its Writer timeout.
  Invalid limits now raise before dispatch (`ArgumentError` at startup,
  `FunctionClauseError` on calls). Reconcile earlier oversized submits by key
  before retrying. The Assembly's stricter start limit below still applies.

- **2026-12-24 (breaking):**
  - `submit/5` refuses a `deadline_ms` whose magnitude is above 2^53
    (9,007,199,254,740,992) with `{:error, {:invalid, :deadline_ms}}`, and a
    `base_backoff_ms` or `max_backoff_ms` above 2^53 with
    `{:error, {:invalid, :backoff}}`; nothing is stored. Before, any integer was
    taken, and `submit/5` answered `{:ok, %{phase: :submitted}}` for two kinds of
    request that could never be accepted:
    - one with an integer of more than 1,024 digits, which the JSON decoder
      refuses: the stored `requested` record cannot be decoded, so the Relay
      skips its item with `:malformed` and a read of that job key answers
      `{:error, :damaged}`;
    - one whose integers decode and whose `accepted` record (the request and its
      submission key) is over the Store's 4,096-byte record limit while its
      `requested` record is within it (backoffs and a deadline of 1,000 digits
      each with 51 inputs, for one): every Relay pass skipped the item with
      `{:rejected, :record_too_large}`, and the job stayed `:submitted`.

    With the bound and a clock within it, the encoded payload of an `accepted`
    record is at most 2,411 bytes, including a 19-digit submission sequence.
  - The `now_ms` clock is a Need: it returns an integer of magnitude at most
    2^53. Its value is stored as `submitted_ms` and is not checked.
  - `start_link/1` raises `ArgumentError` for a `writer_timeout_ms` that is not an
    integer in `1..1_431_654_098`. Before, a larger value started, and `submit/5`
    and `cancel/3` then raised on a wait above the runtime's 4,294,967,295 ms
    timer limit, `submit/5` after its request was already sent.
  - **What breaks:** such a submit or start is refused where it was accepted.
  - **To move:** pass a deadline and backoffs within 2^53 ms and a
    `writer_timeout_ms` within the range. Requests stored earlier are read as
    before: one of the second kind above stays `:submitted` until a `cancel/3`,
    and one of the first kind stays a damaged record of the submission stream,
    which this change does not repair.
- **2026-12-24:** `piece.json` no longer says that a timed-out `cancel/3` can
  leave a reply in the caller's mailbox (it cannot since 2026-12-13) and lists
  `{:error, :replay_too_long}` among the results of `cancel/3`. No code or API
  change.

- **2026-12-15:**
  - `DurableJob.start_link/1` now validates keyword options and required `:queue`, `:store`, `:repo`, `:oban` keys upfront and addresses children via the supervisor pid (`child_pid/2`) instead of allocating 4 dynamic `String.to_atom/1` atoms per queue.
  - `DurableJob.status/2` (`status_of/2`) now paginates Run-stream reads up to `head.revision` with the 10,000-page replay bound (`{:error, :replay_too_long}`) instead of reading only the first 1,000 rows.
  - **To move:** use `DurableJob.relay_process/1` (or `Supervisor.which_children/1`) rather than guessing registered child atom names.

- **2026-12-14 (breaking):**
  - `status/2` and `cancel/3` now guard `is_binary(job_key)` before building the Run stream name,
    returning `{:error, :not_found}` for non-binary `job_key` values instead of raising
    `ArgumentError` (`status/2`) or reporting a false `{:indeterminate, %{cause: :exit}}`
    (`cancel/3`, before any write was attempted). `""` keeps its existing behaviour.
  - `submit/5`, `cancel/3`, and `status/2` now return `{:error, :unavailable}` when the queue's
    configured `Ecto.Repo` is stopped or not started instead of raising `RuntimeError` from
    `repo.in_transaction?()` (unrelated `RuntimeError`/`ArgumentError` exceptions still raise).
  - **To move:** match `{:error, :not_found}` for non-binary `job_key` values and
    `{:error, :unavailable}` when the Repo is down instead of rescuing `ArgumentError` or
    `RuntimeError`.

- **2026-12-13:**
  - `Run.reduce_run/4` now validates stored `"accepted"` record `"request"` maps
    against `Run.request/5` invariants (`job_key`, bounded proper integer
    `input`, `max_attempts` in `1..20`, integer `deadline_ms` and
    `submitted_ms`, and valid `RetryTimeout.policy/1`) and raises on malformed
    requests so `DurableLog.replay/3` classifies such streams as `:damaged`. The
    relay applies the same validation before appending `"accepted"` to a Run
    stream, returning `{:skip, :malformed}` without creating a damaged Run.
    **To move:** repair or discard any stream containing a malformed `"accepted"`
    record (records written by `Run.request/5` already pass).
  - `relay_process/1` now returns `nil` when the queue has not been started
    instead of allocating a registered-name atom. **To move:** start the queue
    first if a registered relay process name is expected.

- **2026-12-13 (breaking):** A Run stream whose replay fills the Writer's
  bound (`state/event-log` now stops such a Writer with
  `{:storage, :replay_too_long}`) is a permanent refusal: the worker returns
  `{:cancel, :replay_too_long}` instead of snoozing forever, `cancel/3`
  returns `{:error, :replay_too_long}` instead of `{:error, :unavailable}`,
  and the Relay skips with `{:skip, :replay_too_long}` instead of
  `{:skip, :unavailable}`. A late reply after a `cancel/3` start or result
  timeout no longer reaches the caller's mailbox (process alias). The
  Assembly's process names are derived from the module name, so a consumer
  namespace rename keeps them consistent. **To move:** match the new
  `:replay_too_long` results as permanent; add `:replay_too_long` to
  `relay_dead_letter_reasons` to dead-letter such items; callers that
  drained stray cancel replies can stop doing so.

- **2026-12-10**: Added optional Relay configuration options
  `relay_dead_letter` (arity-2 callback), `relay_dead_letter_reasons` (defaults
  to `[:malformed]` only when `relay_dead_letter` is configured, else `[]` so
  malformed submissions stay pending rather than being silently acknowledged and
  dropped), and `relay_max_backoff_ms`. Narrowed `:malformed` classification in
  `relay_item/2` strictly to submission payload decoding and `job_key`
  validation so Store/Oban runtime exceptions are never misclassified as
  `:malformed`.

- ELZ-455 (#1125): job-key uniqueness moves from a map of every key in the
  Submitter's Writer to the Store's lookup key index. Before, each `submit`,
  `known?` and `status` of an unstarted Run copied the Writer's whole replay
  state (every key and a per-record index) into the Submitter, and each
  Submitter start replayed the whole `jobs/<queue>` stream (quadratic before
  the `state/event-log` replay fix), so a queue with 100,000 keys took about
  16 ms per submit and minutes per restart. Now an uncontended submit round is
  one indexed lookup and one append, and a Writer start reads the head and
  the row above it (re-read a bounded number of times while other writers
  commit), then the head, the last record and its lookup.
  What breaks: the Store must implement `lookup/3` of `state/event-log`
  (Memory, or integration/sql with `LookupMigration`); `requested` records
  carry their job key as their lookup key; `submit/5`, `status/2` and
  `cancel/3` can return `{:error, :unmigrated}`; damage in the submission
  stream is reported only for a record that is read (looked up, or the last
  record at each start of the submission Writer, also a replacement Writer
  inside one Submitter), where before any damaged record refused every
  submit; `Run.submission_fold/0` keeps no state (its model is `nil`). How to
  move, on PostgreSQL: stop every node running the old code (mixed versions
  stay unsupported); add consumer Ecto migrations that call
  `Elzoo.DurableLog.Postgres.LookupMigration.up/0` and then
  `Elzoo.DurableJob.LookupBackfill.up/0`, with the Store's prefix; start the
  new code. The backfill sets each existing `requested` record's key to the
  `job_key` of its payload; digests are unchanged. A stream that holds one key
  twice (damaged) fails the backfill and the migration changes nothing. Until
  the backfill runs, the Submitter refuses with `{:error, :unmigrated}`
  instead of accepting a duplicate of an old key. The backfill also fails
  whole on a `requested` record under a `jobs/` stream whose payload is not
  valid UTF-8 JSON (a JSON string with an escaped NUL included: those fail
  the conversion itself) or has no valid job key (missing, not a string,
  empty, over 160 bytes or holding `/`: those get the empty key, which the
  lookup key CHECK refuses). Repair such a stream in a way that keeps its
  sequence, head and outbox rows consistent (deleting one record alone can
  leave the head pointing past the last row, or fail the foreign key of an
  outbox row), then run the migration again; a second run changes nothing.
  The backfill reads only `requested` records and checks only their job
  keys: records of other kinds under `jobs/`, digests and schema versions are
  not checked by it. The Submitter's guard checks only the last record of a
  stream at each Writer start, so it cannot see an unkeyed record behind a
  keyed last one. Memory is volatile: nothing
  to move.
- ELZ-416 (2026-11-26): the telemetry Need moves from 1.4.2 to 1.4.3, the root
  pin. No code or API change.
