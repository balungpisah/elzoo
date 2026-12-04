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
nonce key alone does not fix the orphan: with the upload first, it still loses
the key when the process dies between the upload and the record append, and
on an indeterminate append. Under record-first that reason no longer applies,
because the key is in the record before any byte is written; so each stage
also draws a stage segment of its own for its key (item 2), which makes a
current-layout key exist only through its own stage's PUT. Without it, an earlier revision's
orphan of equal bytes under the key a new stage computes could satisfy
another caller's `commit/4` between that stage's staging append and its own
PUT, and the stage's PUT would put the key back after a completed
`delete_all/3`. A separate intent record kind is not needed: the staging
record already carries the key, and CAS on it makes one version number owned
by exactly one record.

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
2. **Record format.** Unchanged; the `object_key` field keeps its type, and
   the key of a version staged by this revision has a stage segment:
   `artifacts/<tenant>/<id>/v<version>/<stage>/<sha256>`, `stage` being 32
   lowercase hex characters (128 bits from `:crypto.strong_rand_bytes/1`, so a
   collision of two stages of one version and hash is not a practical event)
   drawn once per stage call and written into the staging record before the
   PUT. The segment comes before the hash, so no new key lies under an
   earlier-layout key (an object store that keeps keys as paths, such as
   MinIO, cannot hold an object at a path and another under it). Records of
   earlier revisions keep `artifacts/<tenant>/<id>/v<version>/<sha256>`; the
   decoder accepts either layout for the record's own tenant, ID, version and
   hash, and every operation of this revision takes the key from the record
   and never rebuilds it. The uniqueness is of current-layout keys: copies of
   an earlier revision still compute one shared earlier-layout key for one
   version and hash. A reader of an earlier revision does not decode the new
   layout and fails closed on an artifact once a record of this revision is
   in its stream, so readers are rolled out first (item 4). Every record of a
   version staged by this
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
   staging, committed and deleted versions are kept) and that no stage can
   still claim. A key of the current layout (`v<version>/<stage>/<sha256>`)
   is written only by its own stage, after that stage's record, so an
   unrecorded one is deleted. A key of the earlier layout
   (`v<version>/<sha256>`, the version a positive integer without leading
   zeros, parsed whole) whose version is above the fresh load's
   `max_version` is kept and counted in `kept`: a copy of an earlier revision
   uploads such a key before it appends its record of that version, and that
   append can still land while no record holds the version. `max_version`
   never goes down (records are only appended; a retained prefix or a missing
   row fails every load closed), so once a load has seen it at or above the
   key's version a record holds that version, the earlier copy's append can
   no longer land, and a later sweep deletes the key. This holds while copies
   of an earlier revision still run. An earlier-layout orphan at version N is
   deleted by the first sweep, after a record holds N, whose listing page
   holds the still-unrecorded orphan and whose delete of it succeeds (a
   refused or unknown delete leaves it for the next walk); each stage records only
   the next version, so it takes N minus the current maximum stages to get
   there, and the orphan is kept for ever if the stream never reaches N (an
   ID never staged again, or a version far above the maximum). To release
   it by hand, an operator deletes the object once no copy of an earlier
   revision runs and every staging write those copies started has drained
   (no PUT or record append of one can still land); where N is only a few versions above the maximum, staging
   and deleting content under that ID until a record holds N also releases
   it for the next sweep. A key under the prefix in no layout is one that no
   stage writes, and it is deleted. The list comes before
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
   `created_at_unix_ms` and the PUT. It names the new key layout of newly
   staged versions (`.../v<version>/<stage>/<sha256>`): a consumer that builds
   keys itself takes them from the record instead; records of earlier
   revisions keep their keys and still read, commit and delete. It says to
   roll out readers first: a copy of an earlier revision does not decode the
   new layout and fails closed on an artifact once a record of this revision
   is in its stream, so this revision runs everywhere that reads or writes
   an artifact before any copy stages with it, or earlier copies are kept off
   artifacts this revision has staged. The entry
   gives the migration step: call `sweep_unrecorded/4` page by page for each
   artifact ID to remove objects that earlier revisions left with no record
   (safe while copies of an earlier revision still run, by item 3), walk
   again from `continuation: nil` when any `deleted` outcome was `:refused`
   or `:unknown`, and release an earlier-layout orphan kept above its
   artifact's versions as item 3 says (by hand after earlier staging writes
   have drained, or by staging until a record holds its version). The README example and the `piece.json` `limits` entry
   on `sweep_unrecorded/4` say the same and no longer ask to wait until every
   copy runs this revision.

Files changed in `state/artifact`: `lib/elzoo/artifact.ex`,
`lib/elzoo/artifact/record.ex` (the key of item 2 and its check in the
decoder; no change of the stored fields), `test/elzoo/artifact_test.exs`,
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
- A commit before the stage's own PUT: an earlier revision's orphan of
  equal bytes sits under the earlier-layout key of the version a new stage
  takes; between that stage's staging append and its own PUT, another
  caller's `commit/4` is `{:error, {:commit_failed, %{evidence: :absent}}}`
  (the stage's own key is not there yet), a sweep in that window deletes the
  orphan, and after the PUT the version commits, reads and `delete_all/3`
  reports `complete: true` at once with every key gone. Two stages of one
  artifact, one version and equal bytes (B winning version 1 inside A's
  staging append) get keys that differ only in their stage segments, and B's
  is the one recorded. A record whose `object_key` is in the earlier
  layout decodes, lists that key, commits, reads and deletes. Each runs on
  the Memory and the PostgreSQL Store. Negative controls, recorded and
  reverted: a stage key without its segment, and a constant segment, each
  fail the commit case or the different-segments case; a decoder that accepts only the current layout fails
  the earlier-layout case.
- `sweep_unrecorded/4` keeps what a stage may still claim: an earlier-layout
  key at the next version, uploaded by a copy of an earlier revision, is
  kept, and that copy's record appended inside the sweep's fresh load leaves
  it kept; earlier-layout orphans at or below `max_version`, an unrecorded
  current-layout key and keys of no layout (no hash, `v0`, a leading zero,
  not a number) are deleted; one at `max_version + 1` and one with a
  40-digit version are kept; an earlier-layout key and a current-layout key
  of one version and hash coexist; `delete_all/3` leaves the maximum, so the
  next put takes the next version; a later sweep deletes the kept orphan
  once the stream has passed its version. Each runs on both Stores. Negative
  control, recorded and reverted: deleting unrecorded keys regardless of
  their version fails this case.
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
