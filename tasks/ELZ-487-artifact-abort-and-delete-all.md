# ELZ-487 — state/artifact: put/5 aborts the version it abandons, and delete_all/3

- Dependencies: none

Part 1 of the fix for #1120 (closed by ELZ-488).

## Outcome and scope

Change `pieces/state/artifact/**` under the existing Piece ID
`state/artifact`. Two causes of #1120 are in this Piece:

- `put/5` is stage then commit. `do_put/6` (`lib/elzoo/artifact.ex`) retries
  a commit that lost the Store CAS (`{:commit_failed, %{observed: _}}`) by
  staging a new version (`@put_retries 2`) and leaves the first one in
  `:staging`; any other commit failure after the stage leaves it the same
  way.
- `delete/4` of a `:staging` version is `{:error, {:invalid, :state}}`
  (Cure `step(VStaging(), EvDelete()) = RefuseInvalid()`), and the Piece has
  no operation that removes every version, so a caller walks
  `versions/3` + `delete/4` and stops at a staging version. `versions/3`
  also omits versions the caller may not read, so such a walk cannot even
  see every version.

1. **put/5 aborts what it abandons.** After a successful stage, when the
   commit of that version returns `{:error, reason}` with a definite reason —
   `{:commit_failed, %{expected: _, observed: _}}` (before the retry and when
   the retries are spent), `{:commit_failed, %{evidence: :object_mismatch}}`,
   `{:commit_failed, %{evidence: :size_mismatch}}`, `{:commit_failed,
   %{evidence: :absent}}` when the object put of this call's own stage was
   acknowledged (`:committed`), `:staging_expired`, `:access_denied` or `:expired` — `put` calls
   `abort/3` on that version (it reloads; a version that became committed or
   deleted meanwhile is refused by the step table and left as it is) before
   it retries or returns. The abort's outcome does not change `put`'s
   result; it is reported by the existing `[:elzoo, :artifact, :deleted]`
   event with cause `:abort`. On `{:commit_failed, %{evidence: :absent}}`
   when the object put of this call's own stage had an unknown outcome
   (`:uncertain`; the object may still land), on `{:commit_failed,
   :indeterminate}`, `{:object_store_unknown, _}`,
   `{:object_store_refused, _}`, `:store_unavailable`, `{:store_damaged, _}`
   and `:caller_transaction`, and on every other `{:error, _}` (for example
   `{:commit_failed, %{rejected: _}}`, `:too_large`, `{:invalid, _}`,
   `:deleted`, `:not_found`) the staged version is kept, because a later
   `commit/4` or `status/3` may still settle it or the version is already
   gone. `put` takes that upload outcome from its own `stage` in the same
   call (internally; the public `stage/4` result does not change), not from
   a later read of the record: on main the two agree (the record's `upload`
   is set from that outcome, `artifact.ex:228,239`), and ELZ-491 makes the
   record field always `:uncertain` while this rule stays as written; `delete_all/3` and `reap/3` (after `staging_ttl_ms`)
   remove it. `put/5`'s results are unchanged.
2. **`delete_all(art, caller, artifact_id)`.** Moves every recorded version
   that is not `:deleted` to `:deleted`, whatever `versions/3` would show
   the caller, and deletes its bytes:
   - Per version, the event is a new total Cure function
     `erase_event(state, due)`: `:staging` → `EvAbort` (tenant rule, as
     `abort/3`); `:committed` and due (past `access_expires_at_unix_ms` or
     `retain_until_unix_ms`, as `reap/3`) → `EvReap` (tenant rule);
     `:committed` and not due → `EvDelete`, which needs that version's own
     recorded terms like `delete/4`; a version they deny is not changed and
     is reported under `refused` with its reason.
   - The transitions are appended as `artifact_deleted` records in CAS
     batches of `max_batch_size`, chained through the expected revision as
     `reap/3` does. On a CAS conflict it reloads and recomputes the
     remaining versions (a version staged meanwhile is included), at most
     `@put_retries` more times; then it stops with `interrupted: reason`,
     where `reason` is the bare reason of the failing append (for example
     `{:commit_failed, %{rejected: r}}`), not `{:error, reason}`.
     Any other append failure stops at once the same way. After the object
     deletes of a pass it reads the stream head again; a head that moved
     since its last append reloads and runs another pass within the same
     budget, then stops with `interrupted: {:commit_failed, %{expected,
     observed}}`.
   - Then a best-effort object delete for each version it moved (event
     `[:elzoo, :artifact, :deleted]` with cause `:abort`, `:reap` or
     `:delete`), and a cleanup delete for each version that was already
     `:deleted`, as `reap/3`'s cleanup.
   - Result `{:ok, %{deleted: [version], object: %{version => outcome},
     cleanup: %{version => outcome}, refused: %{version => reason},
     unsettled: [version], complete: boolean}}`, plus `interrupted: reason`
     when it stopped. Each pass decides `unsettled` from one clock
     reading, taken before its object deletes (its moves read the clock
     separately for expiry and access), and deletes the objects of the versions it moved, again those
     of the versions earlier passes moved, and those of the versions deleted
     before the call, so every delete the result relies on follows the final
     pass's reading. `unsettled` lists each version never committed whose
     record says `upload: :uncertain` and for which that reading is before
     `created_at_unix_ms + staging_ttl_ms` on the Piece's clock (a host Need:
     `staging_ttl_ms` exceeds the longest time from that `created_at`
     reading to the last moment the store can still install the upload).
     `complete` is true exactly when no version is refused or unsettled,
     nothing interrupted, and every `object` and `cleanup` outcome of the
     final pass is `:deleted` or `:absent`; then at the final head check no
     version of the artifact is left that is not `:deleted` and no recorded
     object key is left in the object store. A repeat call retries the object
     deletes of every deleted version.
   - `{:error, :not_found}` when the artifact has no recorded version;
     caller, segment and load failures as for `reap/3`.
3. **Cure.** `erase_event/2` with laws: for every `due`,
   `step(VStaging(), erase_event(VStaging(), due)) = GoTo(VDeleted())`;
   `step(VCommitted(), erase_event(VCommitted(), True())) = GoTo(VDeleted())`;
   `step(VCommitted(), erase_event(VCommitted(), False())) = GoTo(VDeleted())`;
   a clean audit with every function `@total`.
4. **Documents.** README (`## Use` example and operation list with
   `delete_all/3`; `## Operations and limits`: which `put` failures abort
   the staged version and which keep it, and that `delete_all/3` is the way
   to remove every version), `examples/elzoo/artifact.exs`, `piece.json`
   (`contract`, `limits`, `grounding` with the new laws and tests), and a
   `## Changes` entry. `delete_all/3` is additive. The `put` change is
   **breaking** by the list in `AGENTS.md` section 4 (an output changes):
   after a definite commit failure the staged version reads `:deleted`
   where it used to read `:staging`; to move, a caller that committed such
   a version itself stages and commits with `stage/4` and `commit/4`
   instead of `put/5`.

Files changed in `state/artifact`: `cure/elzoo/artifact.cure`,
`lib/elzoo/artifact.ex`, `test/elzoo/artifact_test.exs`,
`test/elzoo/artifact_postgres_test.exs`,
`test/support/artifact_test_helper.exs`, `examples/elzoo/artifact.exs`,
`README.md`, `piece.json`.

Paths: `pieces/state/artifact/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- Regression (issue #1120, put): two `put/5` of one new `artifact_id`
  interleaved so that A stages v1, B stages v2 and A's commit of v1 loses
  the CAS (forced with the injected clock, as the existing P2 conflict case
  does): A's `put` returns the committed later version, v1 is `:deleted`
  with object outcome `:deleted` in the telemetry event, and no version that
  A staged is left `:staging`. Same for a commit that fails verification
  (`{:commit_failed, %{evidence: :object_mismatch}}`, and
  `{:commit_failed, %{evidence: :absent}}` on a version whose upload was
  acknowledged, made by deleting the object before the commit) and for
  spent retries.
- `put/5` keeps the staged version on `{:commit_failed, :indeterminate}`,
  on `{:object_store_unknown, _}` (injected) and on `{:commit_failed,
  %{evidence: :absent}}` after an unknown object put (`upload:
  :uncertain`, injected as a PUT 500), and its result is unchanged in every
  case.
- `delete_all/3`: an artifact with a staging v1, committed v2 and v3, and a
  deleted v4 gives `deleted: [1, 2, 3]`, `cleanup` for v4, `complete: true`;
  then every version is `:deleted` and `ObjectStore.head` of every recorded
  key is absent; a repeat gives `deleted: []`, cleanup outcomes `:absent`,
  `complete: true`. A committed version past `access_expires_at_unix_ms` is
  deleted with cause `:reap`; a committed version whose own terms deny the
  caller is in `refused` with `:access_denied`, stays committed, and
  `complete` is false. An injected object delete `:refused` gives `complete:
  false`; the next call retries it and gives `complete: true`. A concurrent
  stage between the load and the append (forced) makes the first batch
  conflict; the reload includes the new staging version and the call ends
  `complete: true`; conflicts on every try end with `interrupted` and
  `complete: false`. More versions than `max_batch_size` are moved in
  several batches. Another tenant's artifact of the same ID is untouched;
  an unknown ID is `{:error, :not_found}`. A PUT with an unknown outcome
  (PUT 500) leaves the version under `unsettled` with `complete: false`, also
  with a clock that passes the TTL point after the pass's reading; after
  `staging_ttl_ms` a repeat's cleanup is final and complete; a version
  committed after an unknown PUT is settled. With a second pass forced by a
  concurrent stage and the TTL point between the passes, a PUT that lands
  after the first pass's delete is deleted again by the second pass; across
  interleavings of the late PUT, the passes and the clock, `complete` is true
  exactly when the final pass's reading is past the TTL point. A version
  staged after the last deletion append and before the object deletes is
  swept by another pass (`complete: true`); a writer that stages after every
  pass ends `interrupted` and incomplete. Negative controls: no head recheck
  fails the stage case; no `unsettled`, or a second clock reading, fails the
  late-upload case.
- The Cure laws above are checked by the pinned Cure with a clean audit.
- Each `delete_all/3` and `put/5` case runs on the Memory Store and on the
  PostgreSQL Store over the disposable S3 test server; both fail closed.
- Negative controls, recorded and reverted: `do_put/6` retrying without the
  abort (the put regression fails with v1 `:staging`); `delete_all/3`
  calling `EvDelete` for a staging version (the staging case fails with
  `{:invalid, :state}`); `complete` ignoring cleanup outcomes (the refused
  object case fails).
- The tests of the dependent ready Pieces that the small gate selects
  (`state/recipe-store`, `workflow/tool-result-limit` and the others it
  lists) pass unchanged. `workflow/tool-result-limit`'s
  `store_refused_unknown_or_too_large` (a PUT 500, then `status/3` of
  version 1 as `%{state: :staging, upload: :uncertain}`,
  `tool_result_limit_test.exs:404-413`) holds because an absent object
  after an unknown put keeps the version.
- Run `mix test pieces/state/artifact/test` against PostgreSQL 19 and the S3
  test server, `mix check --piece "$(git merge-base origin/main HEAD)"` and
  `git diff --check`; report the commands and exit codes (or the exact
  local-service limitation per `AGENTS.md`). Durable-state, concurrency and
  external-effect Piece: local small gate, full independent review, green
  exact-head hosted `check-piece` and the automated review pass (or its
  authorized replacement) before the merge queue.
