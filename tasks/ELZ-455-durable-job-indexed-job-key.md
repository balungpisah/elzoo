# ELZ-455 — assembly/durable-job: indexed job-key uniqueness, no per-submit copy and no restart replay

- Dependencies: ELZ-453, ELZ-454, ELZ-551

Part of the fix for #1125 (closed by ELZ-459).

It merges after ELZ-551: this task makes `LookupMigration` a required step for `assembly/durable-job`, and only after that task does `state/lease` accept a Store prefix on which `LookupMigration` has run, so a consumer can run durable-job and the `state/lease` users (`workflow/run`, `workflow/run-resource`, `workflow/run-approval-release`, `assembly/run-engine`, `assembly/run-host`) on one prefix.

## Outcome and scope

Change `pieces/assembly/durable-job/**` under the existing Piece ID
`assembly/durable-job`. Today `Elzoo.DurableJob.Submitter` answers every
`known?` and `submit` by `Writer.snapshot(state.writer).model`
(`lib/elzoo/durable_job/submitter.ex` `model/1`), which copies the Writer's
whole replay state (a map of every job key ever submitted to the queue, plus
the per-record `seen` index) into the Submitter for one `Map.fetch`; and every
start of the submission Writer replays the whole `jobs/<queue>` stream.
`Elzoo.DurableJob` (`lib/elzoo/durable_job.ex` `model/1`) also reads the Run
Writer through `Writer.snapshot/1`.

1. **Indexed uniqueness (structural).** Each `"requested"` record carries its
   `job_key` as its `lookup_key` (ELZ-453). The Submitter
   decides a submit with `Elzoo.DurableLog.lookup/5` on `jobs/<queue>`:
   a found record with an equal request digest is `{:duplicate, key}`, a
   different digest `{:error, :job_key_conflict}`, an absent key is appended
   (after today's deadline check) with its `lookup_key`. A
   `{:rejected, :duplicate_lookup_key}` append (another Submitter won) runs
   the next round of the existing three-round loop, which then finds the
   record. `known?` is one lookup. A lookup that finds a record failing
   validation, a record that is not a version-1 `requested` record, or one
   whose payload `job_key` differs from the key, returns
   `{:error, :damaged}`. Once the migration guard passes on a healthy queue,
   an empty `job_key` given to `known?` is `{:ok, false}`, and to `status/2`
   or `cancel/3` (with a valid requester) `{:error, :not_found}`, as before
   this task; no answer is promised for other invalid keys (a Run-stream read
   or the migration guard may answer first).
2. **No restart replay (structural).** The submission Writer starts with
   `start: :head`: its start reads the head and repairs a torn tail, and does
   not read earlier records, and it keeps no `seen` index after its appends
   (ELZ-453), so its state does not grow with the submits it writes.
   `Run.submission_fold/0` keeps validating each
   appended request but no longer accumulates keys (its model is `nil`).
   No submission checkpoint is written and `Run.limits/0` is unchanged.
3. **Migration guard.** Each time its submission Writer starts on a stream
   with records (also a replacement Writer inside one Submitter), the
   Submitter reads the last record (`read_at` of the head revision) and looks
   its `job_key` up. If the lookup returns a validated row with the head
   revision as its `sequence` (one row per sequence, so the same record), the
   guard passes. If the key is absent or found at another sequence, or the
   Store has no lookup keys, `known?` and `submit` return
   `{:error, :unmigrated}`. If the last record is missing, fails validation,
   is not a version-1 `requested` record or has no valid `job_key`, or the
   lookup reply is damaged, they return `{:error, :damaged}`; a Store read
   that fails gives `{:error, :unavailable}`. Nothing is appended unless the
   guard passes. This refuses a stream written before this task whose keys
   were not backfilled. A backfill sets every key in one statement, so for
   intact history and a whole backfill the last record decides; the guard
   reads only the last record and cannot certify a stream that is already
   partly keyed.
4. **Backfill for PostgreSQL.** New `Elzoo.DurableJob.LookupBackfill`, an
   Ecto migration body run after `Elzoo.DurableLog.Postgres.LookupMigration`
   (ELZ-454): sets `lookup_key` to the payload's `job_key` for
   every `requested` record of every `jobs/%` stream with a `NULL` key, in one
   statement; it fails, and changes nothing, if two records of one stream
   share a key (the unique index refuses), if a targeted payload is not valid
   UTF-8 JSON (the conversion fails, also for a JSON string with an escaped
   NUL), or if its `job_key` is not valid (missing, not a string, empty, over
   160 bytes or holding `/`: the statement gives it the empty key, which the
   lookup key CHECK refuses). It reads only `requested` records and checks
   only their job keys, not other kinds, digests or schema versions. A second
   run changes nothing. Memory is volatile and needs none.
5. **Run Writer.** `Elzoo.DurableJob` reads the Run model with
   `Writer.query(writer, & &1)` instead of `Writer.snapshot/1`
   (`defp model(writer)` keeps its signature; the default 5,000 ms call
   timeout is the one `Writer.snapshot/1` used, and only this process calls
   the Writer); exits keep today's mapping in `with_writer/3`.
6. **Contract and documents.** `piece.json` (`contract`, `limits`,
   `grounding`, the `state/event-log` and `integration/sql` Needs) and
   `README.md`: replace "Submitter memory grows with distinct job keys" by the
   bounded cost (one indexed lookup and one append per uncontended submit
   round; a submission Writer start reads the head and the row above it, then
   the head, the last record and its lookup); state that a damaged submission
   record is reported when its key is looked up, or when it is the last
   record at a start of the submission Writer (before, any damage in the
   stream refused every submit), and the `:unmigrated` refusal. `## Changes`
   entry: what breaks (a Store must implement `lookup/3`: Memory, or
   integration/sql with `LookupMigration`; `Run.submission_fold/0` model is
   `nil`; damage scope as above; new `{:error, :unmigrated}`), and how to
   move (run `LookupMigration`, then `LookupBackfill`, in a consumer Ecto
   migration before starting the new code; stop every old-code node first:
   mixed-version deploys stay unsupported).

Files changed in `assembly/durable-job`: `lib/elzoo/durable_job.ex`,
`lib/elzoo/durable_job/submitter.ex`, `lib/elzoo/durable_job/run.ex`, new
`lib/elzoo/durable_job/lookup_backfill.ex`, the tests under `test/elzoo/`
(a new `test/elzoo/durable_job_lookup_test.exs` listed in `files`),
`test/support/durable_job_test_helper.exs` (its `TestMigration` also runs
`Elzoo.DurableLog.Postgres.LookupMigration.up/0`), `README.md`,
`piece.json`.

Paths: `pieces/assembly/durable-job/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- Regression, restart (issue #1125): a counting Store over a queue with
  20,000 submissions; a fresh Submitter's first `known?` issues no `read`
  below the head revision: its only `read` is the one from 20,001 that finds a
  staged torn tail, besides the head, one `read_at` of the last record and
  lookups. Fails on the base commit (it reads every page: 21 `read` calls,
  and replays them).
- Regression, per-call copy (issue #1125): with 20,000 keys in the queue, the
  median of 15 `known?`, new `submit` and duplicate `submit` calls is below
  4 times the same median at 100 keys plus 2 ms, and the Submitter's Writer
  state size (`:erts_debug.flat_size/1` of `:sys.get_state/1`) is equal at
  100 and at 20,000 keys and equal before and after the 15 new submits of
  that Submitter (no growth per submit). Fails on the base commit.
- Semantics kept: duplicate, conflict, deadline, invalid, contended,
  indeterminate and `status` of an unstarted Run return what they return
  today (existing tests pass unchanged except where they assert the removed
  key map).
- Two Submitters for one queue submit the same key concurrently: one
  `{:ok, %{phase: :submitted}}`, the other `{:duplicate, key}`, one record.
- Migration on PostgreSQL 19: records written without keys (the pre-task
  format) make `submit` and `known?` return `{:error, :unmigrated}`; after
  `LookupMigration` and `LookupBackfill`, an old key is `{:duplicate, key}` or
  `:job_key_conflict` as before, and a new key is appended; the backfill on a
  stream with a duplicated key fails and changes nothing.
- A damaged record found by lookup is `{:error, :damaged}`.
- A record of another kind (a digest-valid `accepted` record with a request
  payload and a lookup key) is `{:error, :damaged}` when its key is looked up
  and when it is the last record at a Writer start.
- After the Submitter's Writer exits, the next Writer start runs the guard
  again (an unkeyed last record written meanwhile gives `:unmigrated`).
- Two Submitters both miss one key before either appends: one record; the
  other gets `{:duplicate, key}` or `{:error, :job_key_conflict}` by digest,
  with no further append after its stale one. A
  `{:rejected, :duplicate_lookup_key}` refusal after another Submitter's
  record committed starts a new round whose lookup classifies it, with no
  further append.
- On a healthy, migrated queue, `status/2` and `cancel/3` (valid requester)
  with an empty `job_key` are `{:error, :not_found}`.
- `LookupBackfill` fails whole on each malformed job key, including 161
  bytes in 81 characters (80 two-byte characters and one ASCII character),
  and keys a 160-byte job key of two-byte characters.
- `LookupBackfill` run twice changes nothing the second time, and during an
  uncommitted backfill a Submitter is `:unmigrated` for `known?` and for a
  submit of a fresh key, which appends nothing.
- `rg 'Writer\.snapshot' pieces/assembly/durable-job` finds nothing.
- Negative controls, recorded and reverted: restore the full-replay start
  (the restart regression fails); skip the migration guard (the unmigrated
  case accepts a duplicate of an old key and fails); compare digests on the
  wrong record (the conflict case fails).
- Run `mix test pieces/assembly/durable-job/test` (Memory and PostgreSQL 19),
  `mix check --piece "$(git merge-base origin/main HEAD)"` and
  `git diff --check`; report the commands and exit codes (or the exact
  local-service limitation per `AGENTS.md`). Durable-state Piece with
  concurrency: local small gate, full independent review, green exact-head
  hosted `check-piece` and the automated review pass (or its authorized
  replacement) before the merge queue.
