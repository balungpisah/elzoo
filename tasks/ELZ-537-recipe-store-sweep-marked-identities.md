# ELZ-537 — state/recipe-store: sweep_deleted/3 finishes the erase of every identity that carries a delete mark

- Dependencies: ELZ-488, ELZ-491, ELZ-527

This closes the last gap of issue #1120's repair. After ELZ-488, a `put/3`
or `delete/3` that answers reports an incomplete erase, and the next
`put/3` or `delete/3` of the same identity finishes it. One state is still
reached by no call unless a caller repeats one:
- a `put/3` stopped between its artifact write and its read of the tenant
  stream, after a `delete/3` of the same identity has already answered
  `{:ok, :deleted}`;
- an incomplete erase whose caller never calls again.

The bytes then stay under a deleted identity for good. This task adds the
operation that the host runs to reach them.

It depends on ELZ-488 (the `put/3` and `delete/3` erase results and
`artifact_delete/3` through `Artifact.delete_all/3`). It also depends on
ELZ-527, the other open task on `state/recipe-store`, which changes the
same test helper. It depends on ELZ-491 for `Artifact.sweep_unrecorded/4` (item 6) and so
that every stage records its version before its upload.

## Outcome and scope

A new operation of the ready Piece `state/recipe-store`, under its existing
Piece ID. It is an addition (a new operation), so by `AGENTS.md` section 4
it is not breaking. It still gets a `## Changes` entry, because it adds a
host Need.

Facts to confirm on the base you start from (all dependencies merged). If
one differs, stop and ask.

- **The marks are in the live generation.** The fold of the live
  generation (`load/2`, `apply_event/2`) keeps every identity ever stored,
  with `deleted: true` for a marked one. A carry keeps the marks
  (`recipe_store.ex` carry rows: `recipe_deleted` for each deleted
  version). So the marked identities of a tenant are
  `for {id, %{deleted: true}} <- loaded.state.versions`.
- **The erase.** After ELZ-488, `artifact_delete/3` runs
  `Artifact.delete_all/3` for one identity and gives `:ok` or `{:error,
  reason}`, with the reasons and order of `delete/3`. A `delete/3` of a
  marked identity finds `:Resume` and writes no record to the tenant
  stream.
- **What no other call reaches.** Recipe-store has no tenant erase.
  `Artifact.sweep_unrecorded/4` (ELZ-491) removes only keys that no record
  names. `Artifact.reap/3` keeps a version whose access expiry and retention
  are `:never`, and the host must not call it on a recipe artifact.

## The operation

1. **`sweep_deleted(rs, caller, opts)`.** It covers the identities of
   `caller.tenant` that carry a delete mark, in ascending byte order of the
   identity. It takes those after `opts[:after]` (an identity, or `nil` for
   the first call), at most `opts[:limit]` of them (an integer from 1 to
   100, default 20). It runs `artifact_delete/3` for each in turn.

   It returns `{:ok, %{results: results, next: next}}`:
   - `results` maps each identity of this call to `:deleted` or
     `{:delete_incomplete, reason}`, with the reasons and order of `delete/3`,
     and after them the reasons of item 6;
   - `next` is the last identity of this call when more marked identities
     follow it, else `nil`.

   Refusals:
   - `{:error, {:invalid, :opts}}` for unknown keys, a `limit` out of
     range, or an `after` that is not a well-formed identity;
   - otherwise the refusals of the read: `{:invalid, :caller}`,
     `{:invalid, :store}` and `{:log, reason}`.

   An identity that has no artifact has a complete recorded-version erase
   (`{:error, :not_found}` of `delete_all/3` counts as complete, as in
   `delete/3`); its final result still depends on item 6.
2. **Bounded.** One call does one read of the live generation (as every
   operation does) and at most `limit` `delete_all/3` calls. Each of those
   calls is bounded by `state/artifact`, in batches of `max_batch_size` with
   its retry budget. After a complete recorded-version erase it also walks
   the object prefix as in item 6; the number of pages is not bounded by
   `limit`, which bounds identities, not keys.
3. **Safe beside `put/3` and `delete/3`.** `sweep_deleted/3` appends nothing
   to the tenant stream and writes no new record kind. Its only writes are
   those of `delete_all/3` and `sweep_unrecorded/4` on identities that
   already carry the mark, and a mark is never removed. Concretely:
   - it never touches an identity without a mark;
   - an identity marked after the call read the stream is left to the
     `delete/3` that marked it, and to the next cycle;
   - a `put/3` of a marked identity writes nothing (ELZ-488);
   - a version that a racing `put/3` writes is erased by that put, by this
     sweep, or by the next cycle. `delete_all/3`'s CAS and head recheck
     keep each pair of erases consistent.
4. **Idempotent.** It keeps no record of what it did. A repeated call over
   identities already erased gives `:deleted` for each, and no artifact
   version changes state (`state/artifact` may append its own cleanup
   records). A cursor that names an identity no longer present still
   works, because the call takes the identities that sort after it.
5. **Host Need, in README `## Boundary and limits` and `piece.json`
   (`limits` and a `host` assumption in `grounding`).** The host runs full
   cycles for each tenant that has ever called `delete/3`. A full cycle
   runs from `after: nil` until `next` is `nil`, and the host repeats any
   identity whose result is incomplete in a later cycle. The cycles run:
   - after any `put/3` or `delete/3` that gave no answer (a crash, a
     timeout, a node restart), at least `staging_ttl_ms` of the artifact
     handle after it;
   - otherwise at an interval that the host chooses and states. Eligible
     bytes may stay until the next successful cycle reaches their identity;
     the interval schedules cycles, rather than bounding cycle duration,
     unsettled uploads or the time to recover from a failed erase.

   One cycle reads the live generation once per call, so its cost grows
   with the marked identities of the tenant (at most 5,000 marks, since
   each needs a stored and a deleted record in the generation of at most
   10,000 records).
6. **Keys that no record names.** For each identity whose erase is
   complete in this call, `sweep_deleted/3` then calls
   `Artifact.sweep_unrecorded/4` on its artifact, with page size the smaller
   of 100 and the configured object-store `max_page_size`, until
   `continuation` is `nil`. The identity's result stays `:deleted` only
   when every listed unrecorded key's delete is `:deleted` or `:absent`;
   otherwise it is `{:delete_incomplete, {:unrecorded_pending, count}}`,
   and a refused or unknown list gives `{:delete_incomplete,
   {:object_store_refused, reason}}` or `{:delete_incomplete,
   {:object_store_unknown, reason}}`. Any other error of
   `Artifact.sweep_unrecorded/4` gives `{:delete_incomplete, reason}` with
   its reason unchanged. Its own legacy-key exception applies: a legacy
   key whose version is greater than the highest recorded version is kept,
   because an earlier copy could still claim it. This adds the host Need
   that the object-store binding allows `list`.
7. **Documents.** The moduledoc and the `sweep_deleted/3` doc; README `##
   Use` and `## Interface and results` (the operation, its options and its
   results), `## Boundary and limits` (the Needs of items 5 and 6, and what stays until
   the next cycle); `piece.json` (`contract`, `limits`, `grounding`); and a
   `## Changes` entry: "ELZ-537: new `sweep_deleted/3`, and the host Needs to
   run it and to allow `list` on the object-store binding; no existing
   result changes".

Paths: `pieces/state/recipe-store/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). The Cure decision
table does not change. New external dependencies: none.

## Acceptance

Each case runs on the Memory Store and on the PostgreSQL Store over the
disposable S3 test server, in a new named group `sweep_deleted`; both fail
closed. Every case uses an injected artifact clock and a short
`staging_ttl_ms`, and every asserting call runs after `staging_ttl_ms`
has passed for every version written before it, except case 2's call before
that time and case 3's marking `delete/3` calls, so the results hold whether or
not ELZ-534 (confirmed cleanup) has merged.

1. **Stopped put, committed.** `put/3` and `delete/3` (`{:ok, :deleted}`)
   of a package, then `Artifact.put/5` of the package bytes on its artifact
   (committed, as a put stopped after its commit leaves it). No recipe call
   follows, so the version reads `:committed` and its key is present. Then
   `sweep_deleted(rs, c, [])` returns `{:ok, %{results: %{id => :deleted},
   next: nil}}`; every version reads `:deleted` and no recorded key is
   left.
2. **Stopped put, staging.** The same, with `Artifact.stage/4` in place of
   `Artifact.put/5` (an injected artifact clock and `staging_ttl_ms`).
   Before `staging_ttl_ms` has passed, the result is `{:delete_incomplete,
   {:uploads_unsettled, versions}}` with the staged leftover version (2) in
   `versions`. From that time on it is
   `:deleted` and no recorded key is left.
3. **Incomplete, then finished.** A handle whose object calls are refused
   gives `{:delete_incomplete, {:objects_pending, [1, 2]}}` for the
   identity with the leftover (its deleted version 1 and the leftover
   version 2) and `{:delete_incomplete, {:objects_pending, [1]}}` for a
   second marked identity without a leftover (the cleanup delete of its deleted
   version is refused too). Each identity's `delete/3` (`{:ok, :deleted}`) runs
   before its version 1's `created_at_unix_ms + staging_ttl_ms`, so version 1
   is still pending when the sweep runs, also after ELZ-534 (it records a
   version as confirmed absent only from a delete past its window). A second
   call with a working handle
   gives `:deleted` for both, and every recorded key is gone.
4. **Bounded and resumable.** Five marked identities, one stored identity
   without a mark, and one pinned identity, with `limit: 2`. The calls
   return 2, 2 and 1 identities, with `next` the last identity of each call
   and `nil` on the third. The union is exactly the five, in ascending
   order. The unmarked and pinned identities keep a `:committed` version,
   and `get/3` reads them. An `after` that names an unmarked or a never stored
   identity resumes after it. A bad `limit` (0, 101, not an integer), an
   unknown option and a malformed `after` give `{:error, {:invalid,
   :opts}}`.
5. **Concurrent, deterministic.** A Store hook runs at the sweep's first
   `delete_all/3` append:
   - another caller stores and marks a new identity Z (`delete/3` gives
     `{:ok, :deleted}`); Z is not in this call's results, and the next cycle
     gives `:deleted` for Z;
   - a `put/3` of an identity without a mark commits during the sweep; its
     version stays `:committed`;
   - a `put/3` of an identity under sweep (marked) gives `{:error,
     :deleted}` and writes no version.
6. **Idempotent.** A second full cycle after case 1 gives `:deleted` for
   every identity. The tenant stream has the same records as before (no
   append), and no artifact version changes state.
7. **Negative controls**, each a temporary edit that is reverted and
   recorded with its command and exit code:
   - the sweep returns `:deleted` without calling `artifact_delete/3`
     (cases 1, 2 and 3 fail: the version stays `:committed`, or the result
     is `:deleted` where `objects_pending` is asserted);
   - the sweep takes every identity rather than only the marked ones
     (case 4 fails: the unmarked identity's version is deleted).
8. **Unrecorded key.** A key written directly under the artifact's
   prefix of a marked identity (no record) is gone after a full cycle,
   and the identity's result is `:deleted`. With `list` refused, the
   result is `{:delete_incomplete, {:object_store_refused, _}}`.
   Negative control: skip item 6; the key stays.
9. Every existing test of the Piece passes. `mix test
   pieces/state/recipe-store/test` against PostgreSQL 19 and the S3 test
   server, `mix check --piece "$(git merge-base origin/main HEAD)"` and
   `git diff --check` exit 0; report the commands and exit codes, or the
   exact local-service limitation per `AGENTS.md`. This is a durable-state
   and external-effect Piece, so it needs the local small gate, a full
   independent review, a green exact-head hosted `check-piece` and the
   automated review pass (or its authorized replacement) before the merge
   queue.
