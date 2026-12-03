# ELZ-488 — state/recipe-store: delete/3 finishes through Artifact.delete_all/3

- Dependencies: ELZ-487

Closes #1120 (with ELZ-487).

## Outcome and scope

Change `pieces/state/recipe-store/**` under the existing Piece ID
`state/recipe-store`. Today `artifact_delete/3`
(`lib/elzoo/recipe_store.ex`) lists the versions with `Artifact.versions/3`
and calls `Artifact.delete/4` on each in ascending order, halting at the
first error. A `:staging` version, which an ordinary concurrent `put/3` of
the same package leaves (not only an interrupted one), always gives
`{:invalid, :state}`, so `delete/3` returns `{:error, {:delete_incomplete,
{:invalid, :state}}}` on every retry and the committed bytes stay. The
README names `Artifact.reap/3` as the remedy and in the same section forbids
the host to call `reap` on a recipe artifact; `reap/3` would not remove the
staging version before `staging_ttl_ms` anyway. A delete also returns
`{:ok, :deleted}` when an object delete came back `:refused` or `:unknown`,
so the bytes can stay with no error at all.

1. **artifact_delete through `Artifact.delete_all/3`** (from
   ELZ-487). `delete/3`, after its delete mark, and `put/3`,
   when a mark appeared after its artifact write, call it. The delete is
   complete when it returns `{:error, :not_found}` or `{:ok, %{complete:
   true}}`. Otherwise `delete/3` returns `{:error, {:delete_incomplete,
   reason}}` with, in this order: the `delete_all/3` error reason; the
   `interrupted` reason; `{:refused, %{version => reason}}`;
   `{:uploads_unsettled, versions}` (the `unsettled` versions of
   `delete_all/3`; a `delete/3` after the artifact's `staging_ttl_ms`
   finishes it); `{:objects_pending, versions}` (ascending versions whose `object` or
   `cleanup` outcome is `:refused` or `:unknown`). A second `delete/3`
   resumes as today (the mark is not written again) and retries every
   pending object delete; it is the documented remedy. `put/3` reads the
   tenant stream after its `Artifact.put/5` returns, also when that call
   failed; when the identity carries the delete mark it calls
   `delete_all/3` for the identity and returns `{:error, :deleted}` when
   that is complete, else `{:error, {:delete_incomplete, reason}}` with the
   reasons and order above. A `put/3` of an identity that is already
   marked writes nothing and makes the same call with the same results. So
   when a `delete/3` has answered `{:ok, :deleted}` before the put's version
   existed, the put's caller is the one told that the erase is incomplete;
   `delete/3` of the identity, or the same `put/3` again, finishes it. With
   no mark, or when that read fails, an `Artifact.put/5` failure stays
   `{:error, {:artifact, reason}}`.
2. **Documents.** The moduledoc and the `delete/3` doc; README `## Interface
   and results` (the new `:delete_incomplete` reasons) and `## Boundary and
   limits` (a concurrent `put/3` of the same package or a failed artifact
   commit can leave a staging version; `delete/3` aborts it and deletes
   every committed version and its bytes; an incomplete delete is finished
   by calling `delete/3` again; the host still never calls `delete`,
   `delete_all` or `reap` of `state/artifact` on a recipe artifact itself),
   `piece.json` (`contract`, `limits`, `grounding`), the `put/3` doc and
   README results of `put/3` (the new `:delete_incomplete` result; the state
   that a put stopped between its artifact write and its stream read
   leaves, and that the next `delete/3` or `put/3` of the identity erases
   it; and the limit that such a leftover, or an incomplete erase whose
   caller never calls again, or a version left by a `put/3` that answered
   `:contended`, `:indeterminate` or `{:log, _}` after its artifact write,
   stays until
   ELZ-537 merges), and a `## Changes`
   entry. It is a **breaking change**: `put/3` now
   returns `{:error, {:delete_incomplete, reason}}` where it returned
   `{:error, :deleted}` (or `{:error, {:artifact, reason}}` under a mark)
   with bytes of a version of a deleted identity left; to move, treat it
   like `{:error, :deleted}` and call `delete/3` of the identity again later
   (for `:uploads_unsettled`, after the artifact's `staging_ttl_ms`). And
   `delete/3` now returns
   `{:error, {:delete_incomplete, {:objects_pending, versions}}}` or
   `{:error, {:delete_incomplete, {:uploads_unsettled, versions}}}` where it
   returned `{:ok, :deleted}` with bytes left in the object store, and it
   finishes where it used to return `{:delete_incomplete, {:invalid,
   :state}}`. To move: treat both like any `:delete_incomplete`
   and call `delete/3` again later (for `:uploads_unsettled`, after the
   artifact's `staging_ttl_ms`); nothing else.

Files changed in `state/recipe-store`: `lib/elzoo/recipe_store.ex`,
`test/elzoo/recipe_store_test.exs`,
`test/support/recipe_store_test_helper.exs`, `README.md`, `piece.json`.
The Cure decision table and the generation logic do not change.

Paths: `pieces/state/recipe-store/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- Regression (issue #1120): a recipe artifact with a staging version left
  by a lost commit (made with `Artifact.stage/4` of the package bytes before
  the recipe's own `put/3`, or by the forced interleaving of two `put/3`
  calls) and committed versions: `delete/3` returns `{:ok, :deleted}`, every
  artifact version reads `:deleted` and no recorded object key is left in
  the object store. On the base commit the same case returns
  `{:delete_incomplete, {:invalid, :state}}` on every retry (record it).
- An injected object delete `:refused` on one version gives
  `{:error, {:delete_incomplete, {:objects_pending, [v]}}}`, the version is
  `:deleted`, `get/3` is `:deleted`; a second `delete/3` returns
  `{:ok, :deleted}` and the key is gone; the mark is written once.
- A staging version whose upload outcome is unknown gives
  `{:error, {:delete_incomplete, {:uploads_unsettled, [v]}}}` until
  `staging_ttl_ms` has passed, then `delete/3` returns `{:ok, :deleted}`
  (the test helper gains an object-store binding that answers one PUT 500
  and an injectable artifact `clock` / `staging_ttl_ms`).
- The regression case (a staging version left by a lost commit) runs its
  `delete/3` after the artifact's `staging_ttl_ms` (the test helper sets a
  short `staging_ttl_ms`), so it holds both before and after ELZ-491. Before
  ELZ-491 the version's upload is `:committed` and a `delete/3` within that
  time already returns `{:ok, :deleted}`; after ELZ-491 it returns
  `{:delete_incomplete, {:uploads_unsettled, versions}}` within that time.
  The test asserts only the call after `staging_ttl_ms`.
- The existing `delete_mark_before_artifact` cases keep their results (a
  refused artifact append still gives `{:delete_incomplete, {:commit_failed,
  %{rejected: :invalid_revision}}}`, the bare `interrupted` reason of
  ELZ-487, and a second delete completes), except that the two-version case
  (`recipe_store_test.exs:593-610`) now sees one deleting append that moves
  both versions (`max_batch_size` 500 in the test helper), so its
  `length(deletes) == 2` becomes 1; every deleting append still sees the
  mark, and the mark is still committed before any artifact record
  changes.
- `put/3` after a mark that appeared during its artifact write leaves no
  version that is not `:deleted`.
- Deterministic interleaving (a Store hook): before put A's first artifact
  append, caller B stores the same package and `delete/3` answers `{:ok,
  :deleted}`; A's version is then staged and committed, and A's object
  deletes are refused (test credentials switched at A's commit append). A
  returns `{:error, {:delete_incomplete, {:objects_pending, [1, 2]}}}`
  (B's version 1, whose cleanup delete is refused too, and its own
  version 2), and version 2 reads `:deleted`; its object key is present;
  a later `delete/3` (credentials restored) returns `{:ok, :deleted}`, the
  key is gone, and one mark is written.
- Same interleaving, but A's upload goes through the object store that
  answers 500: A returns `{:error, {:delete_incomplete,
  {:uploads_unsettled, [v]}}}`, not `{:error, {:artifact, _}}`; after
  `staging_ttl_ms` (injected clock) `delete/3` returns `{:ok, :deleted}`
  and no recorded key is left.
- Same interleaving with working object deletes: A returns `{:error,
  :deleted}` and no recorded key is left.
- A put stopped between its artifact write and its stream read, made by
  B's `put/3` and `delete/3` (`{:ok, :deleted}`) followed by
  `Artifact.put/5` of the package bytes (committed) and, in a second case,
  `Artifact.stage/4` (staging, past `staging_ttl_ms` on an injected
  clock), with no recipe call after it: the version and its key are left.
  Then `put/3` of the package returns `{:error, :deleted}`, every version
  reads `:deleted` and no recorded key is left. With object deletes refused,
  that `put/3` returns `{:error, {:delete_incomplete, {:objects_pending,
  [1, 2]}}}` (B's version and the leftover), and a later `delete/3`
  returns `{:ok, :deleted}` with both keys gone and one mark. The same leftover is also erased by `delete/3` of the
  identity alone.
- `pin_and_delete_one_winner`, `reap_keeps_recipes` and the generation
  groups pass unchanged.
- Each case runs on the Memory Store and on the PostgreSQL Store over the
  disposable S3 test server; both fail closed.
- Negative control, recorded and reverted: treat `complete: false` as
  complete (the `:objects_pending` case fails with `{:ok, :deleted}`).
- Negative controls, each a temporary edit that is recorded and
  reverted: (a) `put/3` discards the `delete_all/3` result after its
  write and answers `{:error, :deleted}`: the refused put-race case
  fails with `{:error, :deleted}`; (b) `put/3` does not read the tenant
  stream after a failed `Artifact.put/5`: the 500 put-race case fails
  with `{:error, {:artifact, _}}`; (c) `put/3` of a marked identity
  skips the erase: the stopped-put case fails, its version stays
  `:committed`.
- Run `mix test pieces/state/recipe-store/test` against PostgreSQL 19 and the
  S3 test server, `mix check --piece "$(git merge-base origin/main HEAD)"`
  and `git diff --check`; report the commands and exit codes (or the exact
  local-service limitation per `AGENTS.md`). Durable-state and
  external-effect Piece: local small gate, full independent review, green
  exact-head hosted `check-piece` and the automated review pass (or its
  authorized replacement) before the merge queue.
