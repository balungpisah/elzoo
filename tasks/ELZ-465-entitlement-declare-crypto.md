# ELZ-465 — domain/entitlement: declare the OTP application crypto in the manifest

- Dependencies: none

Part of the fix for #1122 (closed by ELZ-469).

## Outcome and scope

Change `pieces/domain/entitlement/**` under the existing Piece ID `domain/entitlement`. The Piece
calls `:crypto` at run time (`hash/1`, `lib/elzoo/entitlement.ex:141`, reached from `content_hash/1` and `resolve/3`), but its `piece.json` has no
`"applications"` key and no Piece of its dependency closure declares
`crypto`. `mix elzoo.take` builds the line "Additional OTP applications to
include in extra_applications" only from declared applications
(`lib/elzoo/export.ex:254-255,292`), so it tells a consumer to add nothing,
and a release without another source of `crypto` raises
`UndefinedFunctionError` on the first hash.

1. `piece.json`: add `"applications": ["crypto"]` (after `dependencies`,
   as other manifests place it). No other manifest field changes; `contract`
   is unchanged.
2. `README.md`: where it states the providers and the SHA-256 of `content_hash/1` (line 142), name the OTP application `crypto` as declared. Add an entry to `## Changes` (create the section
   if the README has none, in the place other READMEs use): the task, that the
   manifest now declares `crypto` and the install text lists `:crypto`
   under `extra_applications`; not a breaking change (the code already
   needed `crypto`, only the declaration was missing); how to move: a
   consumer that copied an earlier revision adds `:crypto` to
   `extra_applications` in its `mix.exs`, or takes again. The ready dependant `domain/plan`, which also calls `:crypto.hash/2` (`pieces/domain/plan/lib/elzoo/plan.ex:556`) and declares no application, gets `:crypto` in its install text through this declaration; say so in the entry. `domain/plan` itself needs no change: ELZ-469 accepts an application declared anywhere in the closure, which is what the export reads.
3. Index rows: `docs/plans/release-plan.json` `entries` row of `domain/entitlement`:
   new `manifest_sha256` (`note` stays equal to `contract`; primary `job`
   kept); then step 3 of the index files in `AGENTS.md` section 3.

No library, Cure, test or example file changes. A Registry check that refuses
an undeclared application comes in ELZ-469, which depends
on this task.

Paths: `pieces/domain/entitlement/piece.json`, `pieces/domain/entitlement/README.md`, its
`entries` row in `docs/plans/release-plan.json`, and the generated index
files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`).
New external dependencies: none.

## Acceptance

- `mix elzoo.take domain/entitlement --to <scratch Mix project>` writes an install file
  whose line reads `Additional OTP applications to include in
  extra_applications: [:crypto].` (record the line); before the change it
  reads `[]`.
- `python3 scripts/check-roadmap.py` passes; the `manifest_sha256` of the row
  equals the SHA-256 of the bytes of `piece.json` at the head.
- `mix test pieces/domain/entitlement/test` passes unchanged.
- Piece task: run `mix check --piece "$(git merge-base origin/main HEAD)"`
  and `git diff --check`; report the commands and exit codes. The Piece has no weight listed in `AGENTS.md` section 5 for this change, so the hosted `check-piece` may stand for the local small gate as that section allows.
  Exact-head hosted `check-piece`, the review that `AGENTS.md` section 6
  requires (manifest and README only), and the automated review pass (or its
  authorized replacement) before the merge queue.
