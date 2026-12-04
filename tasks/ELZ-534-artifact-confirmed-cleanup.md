# ELZ-534 — state/artifact: record confirmed object cleanup, so reap and delete_all act only on due, live and pending versions

- Dependencies: ELZ-487, ELZ-491, ELZ-520, ELZ-528, ELZ-531, ELZ-532, ELZ-533

Closes #1262. This is task 4 of 4 for that issue.
It is a designed change of the ready Piece `state/artifact` under its
existing ID. It adds no stored format: the row kind `artifact_absent`, the
chunk field `x` and the four entry aggregates that it uses are defined,
written and checked by `ELZ-531` (item 1). It
starts writing that kind, and it changes the results of `reap/3`,
`delete_all/3` and `sweep_unrecorded/4`. So it is a **breaking** change by
`AGENTS.md` section 4, with a `## Changes` entry.

## Outcome and scope

Facts to confirm on the base you start from (all dependencies merged). If
one differs, stop and ask.

- **The retry.** `reap/3` (`lib/elzoo/artifact.ex`, its `cleanup_results`)
  and `delete_all/3` (its `sweep/6` and `result/7`) call
  `Elzoo.ObjectStore.delete/3` again for every version whose state is
  `:deleted`, on every call. They retry it because nothing records that a
  deleted version's bytes are gone: a `:refused` or `:unknown` outcome must
  be retried, and a `:deleted` or `:absent` outcome is not kept.
- **The full scan.** `reap/3` finds its due versions by checking every
  version (`due?/3`). `delete_all/3` finds every version that is not
  `:deleted`, and computes `unsettled` over every version. After ELZ-532,
  these are the only operations besides `versions/3` and `compact` that
  still load the whole tree.
- **ELZ-487's late-upload Need.** `staging_ttl_ms` exceeds the longest time
  from a version's `created_at_unix_ms` reading to the last moment the store
  can still install its upload. `delete_all/3`'s `unsettled` and `complete`
  rely on it.
- **ELZ-491.** A stage records its version (with `upload: :uncertain`)
  before it uploads, and uploads only after that record commits. So the only
  writer of a version's key is that version's own stage. Versions are
  allocated as `max_version + 1`, and `:deleted` is terminal, so a deleted
  version's key is never staged again. `sweep_unrecorded/4` deletes listed
  keys that no record names.
- **ELZ-531's tree** gives each version in a chunk the field `x`
  (`absent_at`, null so far). Each entry carries `pending_cleanup`,
  `live_count`, `min_staging_at` and `min_expiry` over its subtree, and the
  checks recompute and compare them.

## The design

1. **The row kind `artifact_absent` of `ELZ-531`
   item 1.** Its payload, fold rules, damage cases and the meaning of
   *pending* (a version that is `:deleted` with `x` null) are that task's.
   This task starts writing it, under the rules of item 2.
2. **When a version is recorded as confirmed absent.** All four conditions
   must hold:
   1. **An observed outcome.** In this call, `Elzoo.ObjectStore.delete/3`
      on exactly the record's `object_key` returned `%{status: :committed}`
      (`observed: "deleted"`) or `%{status: :absent}`
      (`observed: "absent"`).
   2. **After the late-upload window and the deletion stamp.** The actual
      clock reading taken before that delete (the same reading
      `delete_all/3`'s `unsettled` uses for that pass) must pass
      `Record.stamp?/1` and be at or after both
      `created_at_unix_ms + staging_ttl_ms` and the version's deletion
      `state_at`. Record that reading as the row's `at`. If the clock
      regresses below `state_at`, preserve the observed delete outcome
      and leave the version pending without a confirmation append.
      - This holds for every version, committed or not. After ELZ-491 every
        record carries `upload: :uncertain`, and a delivered-late PUT is
        bounded only by this Need.
      - A version deleted earlier than that stays pending. In
        `delete_all/3`, it is the existing `unsettled`.
      - A version that was ever committed (`c` true; the fold's `committed`
        set) and is deleted inside its window is not `unsettled`, as on the
        base (ELZ-487 `result/7`): `delete_all/3` counts it as settled for
        `complete` once this call observed its delete `:deleted` or
        `:absent`. It stays pending, so later `reap` and `delete_all` calls
        delete its key again, as every base call does, until a call past its
        window records it. The wait is kept because a lower layer may replay
        a PUT whose response was lost (ELZ-491); a committed version's first
        delivery being verified does not exclude a later replay of it.
   3. **Not on `:refused` or `:unknown`.** Such an outcome leaves the
      version pending, to be retried by the next `reap` or `delete_all`.
   4. **The row is appended after the delete.** The record is appended only
      after the delete call has returned, never before. The appends go in
      CAS batches of `max_batch_size`, chained from the operation's own last
      revision. The rules:
      - a conflict or a Store failure stops the remaining appends;
      - an indeterminate append counts as not recorded;
      - in each case, the versions not recorded stay pending.

   Which operations record:
   - `reap/3` and `delete_all/3`, for every version they delete or clean up
     in this call;
   - `abort/3` and `delete/4`, for their own version, best-effort after the
     transition. Their results do not change, and a failed append leaves
     the version pending for the next `reap`.
3. **How it stays correct with the erasure rules.**
   - **A crash between the delete and the record** leaves the version
     pending. The next `reap` or `delete_all` deletes again. Deleting an
     absent key returns `:absent`, so it then records the version.
   - **A crash before the delete** writes nothing, by rule 2.4.
   - **A re-put of the same key after confirmation.** The only writer of the
     key is the version's own stage (ELZ-491). Under the late-upload Need it
     cannot install the upload after `created_at + staging_ttl_ms`, which
     rule 2.2 waits for. Deleted versions are never staged again.
   - **Defence in depth.** If the Need is broken and the key reappears,
     `sweep_unrecorded/4` finds a listed key whose version is confirmed
     absent. It deletes that key and reports it under a new `stray` map,
     `%{key => outcome}`. It never records the key, and the version stays
     confirmed.
   - **`delete_all/3`'s `complete`:** confirmed absence means the key was
     observed absent after the late-upload window and stays absent under
     the Need. A committed version deleted inside its window can count as
     settled in this call and stays pending for later cleanup. Past the
     window, a successful object deletion can still leave `complete: false`
     when the clock is behind the deletion stamp or confirmation fails.
4. **Selective `reap` and `delete_all` through ELZ-531's aggregates.** Both
   load selectively (ELZ-532's root, paths and tail) and descend only into
   the entries they need.
   - **`reap/3`** descends into entries where:
     - `min_expiry <= now`;
     - or `min_staging_at + staging_ttl_ms <= now`, which gives the due
       versions;
     - or `pending_cleanup > 0`, which gives the pending versions.
   - **`delete_all/3`** descends into entries with `live_count > 0` or
     `pending_cleanup > 0`. Its `unsettled` is computed over the pending
     versions it reads: a version can be unsettled only while pending.
   - **Tail-touched subtrees.** An entry whose subtree holds a chunk that
     the tail touched was read on the way to it. Its aggregates are
     recomputed from its children after the fold, as ELZ-532 does for
     `highest_committed`. An untouched subtree's stored aggregates are
     exact.
   - **The writer.** The path-copy writer updates `x` and the aggregates of
     every chunk an `artifact_absent` row names, like any other row.
   - **The cost** of `reap/3` and `delete_all/3` is then: the root, depth −
     1 nodes per path, the chunks that hold due, live (for `delete_all`) or
     pending versions and the chunks the tail touches, the tail, one object
     delete per due, live or pending version, and at most
     `ceil(acted versions / max_batch_size)` confirmation appends. It
     depends on the versions they act on, not on the versions already
     confirmed.
5. **Results: an open Contract change.**
   - **`reap/3`:**
     - `cleanup` covers only pending versions, not every deleted version;
     - new key `confirmed: [version]` lists the versions whose absence this
       call recorded;
     - a stopped confirmation append adds `confirm_interrupted: reason`.
   - **`delete_all/3`:**
     - `cleanup` covers only pending versions, and `confirmed` is added as
       in `reap`;
     - a stopped confirmation append is reported under the existing
       `interrupted` key (`interrupted: reason`, the bare reason, as for its
       other appends), not under a new key. So a dependent that maps
       `interrupted` (as `state/recipe-store`'s `delete/3` does, ELZ-488)
       reports it as that reason, and not as `{:objects_pending, []}`;
     - `complete` is true exactly when nothing is refused or interrupted
       (confirmation appends included), `unsettled` is empty, and every
       version of the artifact is `:deleted` with either its absence
       recorded (earlier or in this call) or, for a version ever committed
       and still inside its window, a `:deleted` or `:absent` outcome
       observed in this call. Past the window, a clock behind the
       deletion stamp leaves the version pending without an append
       interruption. An unsuccessful confirmation append can also leave
       the version pending. Either case keeps `complete: false` even if
       the object outcome was successful;
     - a repeat call makes no object-store call and reads no chunk other than
       those that the rows since the root touch, exactly when no version is
       live or pending: the root's `live_count` and `pending_cleanup` are 0 and
       the rows since the root (folded onto the subtrees they touch) add no
       live or pending version, or there is no root and the loaded view has
       none. It reads the root and those rows, as every selective load does.
       Neither an earlier
       `complete: true` nor elapsed time gives that on its own. A committed
       version deleted inside its window stays pending after
       `complete: true`. The first call past its window still deletes its
       key (a replay inside the window may have installed it again).
       The fast path applies after an eligible call successfully records
       confirmation and no live or pending versions remain. Inside the
       window, a repeat deletes again every version still pending: the
       committed versions, and the versions never committed, which keep
       `complete` false under `unsettled` until their window has passed.
   - **`sweep_unrecorded/4`:** the new `stray` map (item 3).
   - **`abort/3` and `delete/4`:** results unchanged.
   - **Telemetry:** the `[:elzoo, :artifact, :deleted]` event gains the
     metadata `confirmed: boolean`.
6. **Migration.**
   - **Streams with deleted versions and no `artifact_absent` rows** read as
     having every deleted version pending. That matches ELZ-531's trees,
     where `x` is null and `pending_cleanup` counts every deleted version.
     So no tree is rewritten.
   - **The first cleanup** attempts deletion of each pending version.
     It records confirmation only when item 2 is satisfied and the
     confirmation append succeeds. Other versions remain pending for a
     later retry.
   - **The fold** already includes the kind since ELZ-531, so no
     fold change follows.
7. **`## Changes` entry.**
   - **What breaks:**
     - the result changes of item 5;
     - operations now write `artifact_absent` rows (the kind is ELZ-531's).
   - **How to move:**
     - read `confirmed` and `complete` rather than expecting every deleted
       version in `cleanup`;
     - treat `stray` as a broken late-upload Need.

Files changed in `state/artifact`: `lib/elzoo/artifact.ex`,
`lib/elzoo/artifact/record.ex`, `lib/elzoo/artifact/checkpoint_tree.ex`,
`lib/elzoo/artifact/telemetry.ex`, `cure/elzoo/artifact.cure` (only if the
absent transition goes into the step table; it may stay an Elixir fold
rule), `test/elzoo/artifact_test.exs`,
`test/elzoo/artifact_postgres_test.exs`,
`test/support/artifact_test_helper.exs`, `examples/elzoo/artifact.exs`,
`README.md` and `piece.json`.

Paths: `pieces/state/artifact/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). Dependent Pieces
whose tests read `reap` or `delete_all` results move with this task only if
they assert the old `cleanup` set. No dependent Piece changes:
- `state/recipe-store` (after ELZ-488, PR #1266) is the only caller of
  `delete_all/3` or `reap/3` outside this Piece (`git grep` on main).
  `recipe_store_test.exs` matches only `reaped: []` from `reap`.
  `delete/3` returns `:ok` only on `complete: true`. With rule 2.2,
  `complete` is unchanged for its committed versions, so its tests that
  assert `{:ok, :deleted}` right after `put/3`, inside its 3,600,000 ms
  `staging_ttl_ms`, stay green at this task's merge. A failed confirmation
  append arrives as `interrupted`, which `delete/3` maps to
  `{:error, reason}`.
- `workflow/tool-result-limit` calls neither.

Confirm both on the base. If one does match, stop and comment: that is a
shared-path change. New external dependencies: none.

## Acceptance

The tests use the Memory Store with FakeS3 unless marked. Count with ELZ-531's Store wrapper and FakeS3's request log (`H.fake_requests/1`). Every
count line is a finite scenario. In the PR body, write "listed scenarios
pass".

1. **Cleanup cost depends on pending versions only.**
   - **Setup:** `checkpoint_fanout: 4`, `checkpoint_chunk_records: 8`.
     - Artifact A has 50 deleted versions recorded absent. Artifact B has
       500.
     - Each also has 3 pending versions (an earlier delete was `:refused`),
       2 due versions and 5 live versions that are not due.
     - Advance the clock past every `created_at + staging_ttl_ms`.
   - **`reap/3`** makes exactly 5 object-store deletes (2 due and 3
     pending) for both. It records 5. Its chunk reads are the root, the
     paths, and the chunks that hold those versions plus the tail chunks.
     The counts of A and B differ only by the depth term.
   - **`delete_all/3`** makes 10 deletes (5 live, 2 due and 3 pending) for
     both, with the same depth-only difference.
   - **On the base** (ELZ-533 merged, without this task), record 505 and 510
     deletes for B.
   - Marked (PostgreSQL) with MinIO.
2. **Confirmation rule.**
   - `:deleted` and `:absent` outcomes are recorded when the reading
     satisfies both bounds and the confirmation append succeeds.
   - Seed a previously deleted version whose deletion happened after the
     upload window. Set the clock past the TTL point but below its
     deletion stamp and call `delete_all/3`. Assert the observed success,
     `complete: false`, no confirmation row and no append interruption.
     Repeat at the deletion stamp and assert a stored confirmation,
     `complete: true` and a valid reload. Temporarily removing the
     deletion-stamp check fails this regression.
   - `:refused` and `:unknown` (FakeS3 failure injection) are not recorded,
     and the next `reap` retries exactly them.
   - A version never committed, whose record says `upload: :uncertain`,
     deleted before `created_at + staging_ttl_ms` is not recorded. In
     `delete_all/3` it is under `unsettled`, and `complete` is false. After
     the window, a repeat records it, and `complete` becomes true.
   - A committed version deleted inside its window: `delete_all/3` returns
     `complete: true` in the same call, as on the base, and the version is
     not recorded (still pending). A `put/5` followed at once by
     `delete_all/3` is complete.
   - Replay inside the window: after that delete, FakeS3 installs the key
     again (a replayed PUT). A `reap` inside the window deletes it again
     (one delete request in `H.fake_requests/1`). A `reap` past the window
     observes `:absent`, records the version, and a further `reap` makes no
     object-store call.
   - A confirmation append that fails inside `delete_all/3` gives
     `complete: false` with `interrupted: reason`.
3. **Crash between delete and record.** A Store wrapper fails the
   confirmation append of a `reap` after the deletes. The versions stay pending, and
   the result carries `confirm_interrupted`. The next `reap` gets `:absent`
   and records them.
   - **Two cleaners.** Two `reap` calls on the same pending versions, the
     second forced to append after the first (a Store wrapper): every
     version has exactly one `artifact_absent` row, the second call reports
     `confirm_interrupted` (a CAS conflict), and the next load shows no fold
     damage.
4. **Repeat after complete.** Build a committed version and a version
   never committed, and `delete_all/3` them inside the window. It reports
   the never-committed version under `unsettled`, with `complete: false`.
   - **Inside the window.** A second `delete_all/3` deletes both pending
     versions again (two delete requests in `H.fake_requests/1`), records
     nothing, and again reports the never-committed version under
     `unsettled`, with `complete: false`.
   - **The first call past the window.** FakeS3 has installed the committed
     version's key again (a replayed PUT) before the window ends. The first
     `delete_all/3` past the window deletes both keys (two delete requests,
     one of them the replayed key, which is then absent), records both
     versions, and returns `complete: true`.
   - **After confirmation.** Call `compact/3`, so that the root is at the
     head with no row after it. The next `delete_all/3` makes no
     object-store call, reads the root only (its `live_count` and
     `pending_cleanup` are 0), and returns `complete: true`. Without the
     `compact/3`, it reads the root (if any) and the rows since it, and
     still makes no object-store call.
5. **Stray key.** PUT a confirmed version's key again directly in FakeS3.
   - `reap` and `delete_all` do not touch it.
   - `sweep_unrecorded/4` deletes it and reports it under `stray`.
   - The version stays confirmed.
6. **`abort/3` and `delete/4`** record their version when the observed
   outcome and pre-delete reading meet item 2 and the confirmation
   append succeeds. Otherwise the version stays pending, and the
   public results are unchanged.
7. **Migration.** A stream written without this task has 30 deleted
   versions and no absent rows, and a task-1 tree.
   - Set the clock at or above both the TTL point and deletion stamp
     of each version. The first `reap` observes 30 `:absent` outcomes
     and records all 30 with successful appends, rewriting only the
     paths of those chunks.
   - A second `reap` makes no object-store call.
   - The tree before the first `reap` seeds unchanged.
8. **Negative controls.** Each is a temporary edit that is reverted and
    never committed. Record each output.
    - (a) Record on `:unknown`: case 2 fails.
    - (b) Drop the window rule 2.2: case 2's early never-committed version
      is recorded, and the case fails.
    - (b2) Require recorded absence of committed versions for `complete`:
      case 2's committed version leaves `delete_all/3` incomplete inside the
      window, and the case fails.
    - (b3) Record a committed version at once, without the wait: case 2's
      replay case fails, because the reap inside the window skips the
      version and the replayed key stays.
    - (b4) Take the fast path on an earlier `complete: true` or on elapsed
      time instead of on `live_count` and `pending_cleanup` being 0: case
      4's first call past the window makes no delete, the replayed key
      stays, the version is never recorded, and the case fails.
    - (c) Clean up every deleted version, ignoring `x`: case 1's delete
      counts fail (500 against 50).
    - (d) Scan every chunk instead of descending by the aggregates: case 1's
      chunk-read counts differ between A and B beyond the depth term.
    - (e) Append the record before the delete call, with FakeS3 then
      refusing the delete: the version is recorded while its object is
      present, and case 2's `:refused` case fails, because the version is
      recorded absent while FakeS3 still holds its object.
    - (f) Let `sweep_unrecorded/4` treat a confirmed version's key as
      recorded: case 5 fails.
    - (g) Use the stored `pending_cleanup` of a tail-touched subtree without
      recomputing it. A version deleted with a refused outcome in the tail,
      after the last tree, is then missed by the next `reap`. Add that case
      to case 2.
9. The README, `piece.json` (`contract`, `limits`, `grounding`, Telemetry)
    and the example are updated and consistent. The cost sentences that
    ELZ-531 and ELZ-532 left "until `ELZ-534`
    merges" are replaced with the cost of item 4. The dependent ready Pieces
    and per-ID consumers pass.
10. Run `mix test pieces/state/artifact/test`,
    `mix check --piece "$(git merge-base origin/main HEAD)"` and
    `git diff --check`, and report the commands and exit codes. This task
    touches durable state, external effects and unknown outcomes, so it
    needs the local small gate, a full independent review, a green
    exact-head hosted `check-piece`, and the automated review pass (or its
    authorized replacement) before the merge queue.

## Limits: what still grows after all four tasks

- **Stored history:** rows, superseded checkpoint children and index rows
  stay until the consumer calls `compact/3` or `compact_index/2`; only an
  explicit call deletes history. Successful seeded loads skip pre-root
  rows and unreferenced checkpoint children; a selected path can still
  read an older-sequence child referenced by its root.
- **`versions/3`** decodes every version record, because its answer holds V
  records.
- **`compact/3`** writes and reads a whole tree, because `retain` deletes
  every checkpoint below `through`, so the anchor must be whole at R.
- **Tree depth** remains a cost because the Store reads a child as of R
  through the exact sequence placed in its bounded parent. Packed full
  trees have logarithmic depth; incremental trees use actual depth up
  to ELZ-531's level-byte limit.
- **Tail and opt-out.** A successful seeded load processes the actual
  sampled tail plus the witness when retained. Automatic writes target a
  threshold with no hard tail bound. `checkpoint_rows: :never` disables
  automatic writes, not the root probes or reads from existing roots.
  An unpruned stream without a usable root reads from sequence 1.
- **The capacity ceiling** of one full write: 8,388,607 children per family
  per sequence (ELZ-531, item 10). It is not a growing cost.
- **One-time costs:**
  - cleanup retries each pending version until an eligible call records
    confirmation (item 6);
  - ELZ-531's first checkpoint of a pre-existing stream reads its rows once,
    because they are the only copy of the history.
- **Correctness rests on the late-upload Need** of ELZ-487 (`staging_ttl_ms`
  bounds a late PUT). A broken Need is detected and repaired by
  `sweep_unrecorded/4` (`stray`), not prevented.
