# ELZ-491 — state/artifact: record the staging version before its upload, and sweep unrecorded objects

- Dependencies: ELZ-487

Closes #1133.

## Outcome and scope

Change `pieces/state/artifact/**` under the existing Piece ID
`state/artifact`. `stage/4` (`lib/elzoo/artifact.ex`) loads the stream, picks
`max_version + 1`, builds the key `artifacts/<tenant>/<id>/v<version>/<sha256>`
(`lib/elzoo/artifact/record.ex` `object_key/4`), uploads with `put_object`, and
only then appends the staging record under head-revision CAS
(`stage_record/3`). When that append does not commit (a lost CAS, any
`{:rejected, _}`, an indeterminate write that did not land, or a crash
between the two steps), the object stays with no record. Every cleanup and
read path (`abort/3`, `delete/4`, `reap/3` and its `cleanup`, `status/3`,
`versions/3`, `list/4`, and `delete_all/3` of ELZ-487) starts
from records, so nothing finds or removes it; `put/5` reaches this on its
ordinary conflict retry and still returns `{:ok, _}`. The loser cannot
delete its key blindly: a concurrent stage of the same version with equal
bytes computes the same key, and the winner's record references it.

Design: **the staging record is the intent.** It is appended before any
byte is written, so every key that the Piece writes is named by a record
first, and the existing obligations (staging past `staging_ttl_ms`, and the
`:deleted` cleanup sweep of `reap/3`) cover it. The issue's per-attempt
nonce key is not used: it still loses the key when the process dies between
the upload and the record append, and on an indeterminate append. A
separate intent record kind is not needed: the staging record already
carries the key, and CAS on it makes one version number owned by exactly one
record, so two stages never upload under one key.

1. **Record first.** `stage/4` keeps its checks and the `:too_large`
   reservation before any write, then appends the staging record with
   `upload: :uncertain` (the existing value: the record does not know the
   upload outcome, and `commit/4` or `status/3` verification resolves it,
   never a blind re-put), and only after `{:committed, _}` uploads the
   bytes. No new upload value is added, so the stored format keeps its
   shape and readers of `upload: :uncertain` (for example the
   `workflow/tool-result-limit` tests) see what they saw before. A lost CAS, a rejection
   or an indeterminate append returns as today and uploads nothing; an
   indeterminate append that did land leaves an `:uncertain` staging record
   with no object, which `commit/4` refuses as
   `{:commit_failed, %{evidence: :absent}}` and `reap/3` removes after
   `staging_ttl_ms`. Then:
   - upload `committed` or `unknown`: `{:ok, record}` with the stored record
     (`upload: :uncertain`); the observed outcome goes in the existing
     `[:elzoo, :artifact, :staged]` event's `upload` metadata
     (`:committed`/`:uncertain`), as today.
   - upload `refused`: `stage/4` aborts its own record (staging →
     `:deleted`, object delete reported in the `:deleted` event) and returns
     `{:error, {:object_store_refused, reason}}` as today; if that abort
     fails, the record stays staging and `reap/3` or `delete_all/3` remove
     it.
   The tenant index entry is written after the record, as today.
2. **Record format.** Unchanged. Every record of a version staged by this
   revision (staging, committed and deleted: `transition/5` copies `upload`
   from the staging record) carries `upload: :uncertain`; `upload:
   :committed` appears only on records of versions that earlier revisions
   staged, which decode, commit, read and delete unchanged. The fold is
   unchanged (`upload` stays immutable). `put/5` decides the ELZ-487 absent
   rule from the upload outcome that its own `stage` observed in this call
   (the staged event's `upload` value: `:committed` aborts on
   `{:commit_failed, %{evidence: :absent}}`, `:uncertain` keeps), not from
   the record field; ELZ-487's acknowledged-absent abort case passes
   unchanged. Consequence for `delete_all/3`: a version staged by this
   revision and never committed is unsettled until a pass's reading is at or
   past its `created_at_unix_ms + staging_ttl_ms`, whether or not its object
   is present, because no Contract forbids a lower layer (a host Finch pool
   or network path) from replaying a PUT whose response was lost;
   `delete_all` reports `complete: false` until then, and the README says
   so, with recipe-store's `delete/3` returning `{:delete_incomplete,
   {:uploads_unsettled, versions}}` in that time. A version kept by `put/5`
   (unknown upload, object absent) stays `:staging` until `commit/4` settles
   it or `reap/3` (after `staging_ttl_ms`) or `delete_all/3` removes it.
3. **Objects written by earlier revisions.**
   `sweep_unrecorded(art, caller, artifact_id, opts \\ [])`: caller, segment
   and `opts` checks (only `page_size` and `continuation`; any other key is
   `{:error, :invalid}`), then a load of the stream with the checks of
   `reap/3`'s load, so a caller transaction, an unavailable Store and a
   damaged or retained stream fail before any object-store request; then one
   bounded page of
   `Elzoo.ObjectStore.list/3` under `artifacts/<tenant>/<artifact_id>/`
   (`page_size` and `continuation` forwarded); a page holding any key that is
   not a valid object key under that prefix (a store, proxy or gateway that
   ignored the prefix) is `{:error, {:object_store_unknown, :unexpected}}` and
   nothing is deleted; then a fresh `load` of the stream, then a best-effort
   delete of each listed key that no record of the stream names (keys of
   staging, committed and deleted versions are kept). The list comes before
   the fresh load, so under this revision any object present at list time
   already has its record in that load; a load that fails after the list
   deletes nothing. Tenant rule as `reap/3`. Result `{:ok, %{deleted: %{key =>
   outcome}, kept: count, continuation: token | nil}}`; a list result other
   than a page is `{:error, {:object_store_refused, reason}}` or
   `{:error, {:object_store_unknown, reason}}`; load failures as `reap/3`.
   It needs the object-store binding to allow `list`; that Need applies to
   this function only.
4. **Documents.** README (`stage` order; the
   `## Operations and limits` text that now says the record exists before
   any byte and which obligation covers each failure; the Limits text and
   `piece.json` `limits[0]`, which claimed that `status` exposes orphan
   states, replaced by the true statement; the meaning of `upload`, now
   `:uncertain` on every record of a version staged by this revision; `sweep_unrecorded/4` and its
   `list` Need), `examples/elzoo/artifact.exs` if it shows `upload`,
   `piece.json` (`contract`, `limits`, `grounding`), and a `## Changes`
   entry. It is a **breaking change** by `AGENTS.md` section 4 (an output
   changes): every record of a newly staged version says `upload:
   :uncertain` where a successful upload used to record `:committed`, and a refused
   upload now leaves a `:deleted` version that uses a version number where
   it left no version. To move: read the upload outcome from the staged
   event or from `status/3`, not from the record's `upload` field. The entry
   also names the other output changes: `delete_all/3` within
   `staging_ttl_ms` of a never-committed stage of this revision returns
   `complete: false` with that version under `unsettled`, even when its
   upload was acknowledged, or refused and aborted (to move: call it again
   after `staging_ttl_ms`); and after a refused first stage of a new
   artifact ID, `delete_all/3` finds that `:deleted` version instead of
   `{:error, :not_found}` and `new_version/4` stages version 2. The host
   Need of ELZ-487 (README and `piece.json` `limits`) counts the staging
   record append and the best-effort index write, which now come between
   `created_at_unix_ms` and the PUT. The entry gives the migration step:
   after every copy runs this revision, call `sweep_unrecorded/4` page by
   page for each artifact ID to remove objects that earlier revisions left
   with no record (a copy of an earlier revision still uploads before
   recording, so a sweep while one runs can delete its object between upload
   and record), and walk again from `continuation: nil` when any `deleted`
   outcome was `:refused` or `:unknown`.

Files changed in `state/artifact`: `lib/elzoo/artifact.ex`,
`lib/elzoo/artifact/record.ex` (only if a helper is needed; no format
change), `test/elzoo/artifact_test.exs`,
`test/elzoo/artifact_postgres_test.exs`,
`test/support/artifact_test_helper.exs`, `examples/elzoo/artifact.exs`,
`README.md`, `piece.json`.

Paths: `pieces/state/artifact/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- Invariant, checked after every stage, put, abort, delete, `delete_all`,
  reap and sweep case: every key under the artifact's prefix in the object
  store is the `object_key` of a record of its stream.
- Regression (issue #1133, stage): a delegating Store wrapper runs a
  competing `stage/4` with other bytes just before A's staging append; A
  gets `{:error, {:commit_failed, %{expected: 0, observed: 1}}}` and the
  object store holds exactly B's v1 object. Same with equal bytes: one
  object, B's record names it, A wrote nothing. On the base commit the
  different-bytes case leaves two objects under `v1/` (record it).
- Regression (put): the same race through `put/5` returns `{:ok, %{version:
  2}}` and the invariant holds.
- An injected `{:rejected, _}` and an injected `{:indeterminate, _}` staging
  append upload nothing (the object store sees no put); an indeterminate
  append that did land leaves an `:uncertain` record whose `commit/4` is
  `{:commit_failed, %{evidence: :absent}}` and which `reap/3` past
  `staging_ttl_ms` moves to `:deleted` with object outcome `:absent`.
- A refused upload: `stage/4` returns `{:error, {:object_store_refused,
  _}}`, the version reads `:deleted` and nothing is left in the object
  store; a committed and an unknown upload both return `{:ok, %{upload:
  :uncertain}}`, the staged event says `:committed` and `:uncertain`
  respectively, and `status/3` gives the object evidence.
- A process that stops after the staging append and before the upload
  (forced) leaves an `:uncertain` record that `reap/3` removes after
  `staging_ttl_ms`; one that stops after the upload leaves an object that
  the record names and that `reap/3` deletes.
- ELZ-487's `put/5` cases pass unchanged: an acknowledged upload whose
  object is gone before the commit (`{:commit_failed, %{evidence: :absent}}`)
  still aborts the staged version, although its record now says `upload:
  :uncertain`; an unknown upload (PUT 500) whose object is absent still
  keeps it.
- Records with `upload` `"committed"` written by the base revision still
  load, commit, read and delete.
- `delete_all/3` on a version staged by this revision and never committed
  (object present, and object absent) reports it unsettled with
  `complete: false` before `created_at_unix_ms + staging_ttl_ms`, and
  `complete: true` with the object absent from a call whose reading is past
  it; ELZ-487's `delete_all` cases that stage a version and expect
  `complete: true` run their call after `staging_ttl_ms`; a case that stages
  during the call (E15, the conflict case) advances the clock past the new
  version's `created_at_unix_ms + staging_ttl_ms` before the final pass's
  reading.
- `sweep_unrecorded/4` fails closed: inside a caller transaction it is
  `{:error, :caller_transaction}`, and on an unavailable or retained stream
  the Store error, before any object-store request (shown with an object
  store that answers every request 500); a load that fails after the list
  deletes nothing; a list answered unknown is
  `{:error, {:object_store_unknown, _}}`; a page holding a key of another
  tenant, of a longer artifact ID or the bare prefix deletes nothing and is
  `{:error, {:object_store_unknown, :unexpected}}`; options other than
  `page_size` and `continuation` are `{:error, :invalid}`; a malformed
  caller or artifact ID is `{:error, :invalid}` before any effect (as for
  every entry point). Negative controls, recorded and reverted: no prefix
  check, no caller and segment checks, an unknown list read as an empty
  page, a failing load read as an empty stream, and the list before the
  first load each fail a case above.
- `sweep_unrecorded/4`: objects put directly under the prefix with no
  record (as an earlier revision left them) are deleted and reported;
  recorded objects of every state are kept; `page_size` 1 over three keys
  walks three calls to `continuation: nil`; another artifact whose ID
  extends this one (`a` and `ab`) is untouched; another tenant is
  untouched; a binding that does not allow `list` gives the refusal; a
  stage that records and uploads after the sweep's first load (the one
  before the list) has read the stream's head and before the list, so that
  only the fresh load after the list names its key, and a stage that records
  and uploads between the list and that fresh load (both forced) each keep
  their object.
- Each case runs on the Memory Store and on the PostgreSQL Store over the
  disposable S3 test server; both fail closed.
- Negative controls, recorded and reverted: upload before the staging
  append again (the stage and put regressions and the invariant fail);
  `sweep_unrecorded/4` deciding from its load before the list, without the
  fresh load after it (the first of the two forced stage cases loses its
  object); no abort after a refused upload (that case fails
  with a staging version left).
- The tests of the dependent ready Pieces that the small gate selects
  (`state/recipe-store`, `workflow/tool-result-limit` and the others it
  lists) pass unchanged. `workflow/tool-result-limit`'s
  `store_refused_unknown_or_too_large` (`tool_result_limit_test.exs:404-413`)
  injects a PUT 500 and then reads version 1 as `%{state: :staging, upload:
  :uncertain}`: under this design the record is appended with `upload:
  :uncertain` before the one PUT, the commit finds the object absent, and
  ELZ-487's `put/5` keeps that version, so the assertion and the PUT count
  hold. A dependent test that this change
  would break is another Piece's directory: stop and comment on the issue
  instead of editing it.
- Run `mix test pieces/state/artifact/test` against PostgreSQL 19 and the S3
  test server, `mix check --piece "$(git merge-base origin/main HEAD)"` and
  `git diff --check`; report the commands and exit codes (or the exact
  local-service limitation per `AGENTS.md`). Durable-state, concurrency and
  external-effect Piece: local small gate, full independent review, green
  exact-head hosted `check-piece` and the automated review pass (or its
  authorized replacement) before the merge queue.
