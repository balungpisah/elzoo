# ELZ-466 — domain/recipe-package: declare the OTP application crypto in the manifest

- Dependencies: none

Part of the fix for #1122 (closed by ELZ-469).

## Outcome and scope

Change `pieces/domain/recipe-package/**` under the existing Piece ID `domain/recipe-package`. The Piece
calls `:crypto` at run time (`compute_identity/1`, `lib/elzoo/recipe_package.ex:204-205`, reached from `identity/1` and `decode/1`), but its `piece.json` has no
`"applications"` key and no Piece of its dependency closure declares
`crypto`. `mix elzoo.take` builds the line "Additional OTP applications to
include in extra_applications" only from declared applications
(`lib/elzoo/export.ex:254-255,292`), so it tells a consumer to add nothing,
and a release without another source of `crypto` raises
`UndefinedFunctionError` on the first hash.

1. `piece.json`: add `"applications": ["crypto"]` (after `dependencies`,
   as other manifests place it). No other manifest field changes; `contract`
   is unchanged.
2. `README.md`: line 137 already says that the providers include OTP crypto for hashing; make it say that the manifest declares the application `crypto` and the install text lists it. Add an entry to `## Changes` (create the section
   if the README has none, in the place other READMEs use): the task, that the
   manifest now declares `crypto` and the install text lists `:crypto`
   under `extra_applications`; not a breaking change (the code already
   needed `crypto`, only the declaration was missing); how to move: a
   consumer that copied an earlier revision adds `:crypto` to
   `extra_applications` in its `mix.exs`, or takes again.
3. Index rows: `docs/plans/release-plan.json` `entries` row of `domain/recipe-package`:
   new `manifest_sha256` (`note` stays equal to `contract`; primary `job`
   kept); then step 3 of the index files in `AGENTS.md` section 3.

No library, Cure, test or example file changes. A Registry check that refuses
an undeclared application comes in ELZ-469, which depends
on this task.

Paths: `pieces/domain/recipe-package/piece.json`, `pieces/domain/recipe-package/README.md`, its
`entries` row in `docs/plans/release-plan.json`, and the generated index
files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`).
New external dependencies: none.

## Acceptance

- `mix elzoo.take domain/recipe-package --to <scratch Mix project>` writes an install file
  whose line reads `Additional OTP applications to include in
  extra_applications: [:crypto].` (record the line); before the change it
  reads `[]`.
- `python3 scripts/check-roadmap.py` passes; the `manifest_sha256` of the row
  equals the SHA-256 of the bytes of `piece.json` at the head.
- `mix test pieces/domain/recipe-package/test` passes unchanged.
- Piece task: run `mix check --piece "$(git merge-base origin/main HEAD)"`
  and `git diff --check`; report the commands and exit codes. The Piece carries `AGENTS.md` section 5 weight (`decode/1` checks package declarations from outside the host), and section 5 judges the Piece, not the change, so it keeps the local small gate.
  Exact-head hosted `check-piece`, the review that `AGENTS.md` section 6
  requires (manifest and README only), and the automated review pass (or its
  authorized replacement) before the merge queue.
