# ELZ-467 — runtime/lua-sandbox: declare the OTP application crypto in the manifest

- Dependencies: none

Part of the fix for #1122 (closed by ELZ-469).

## Outcome and scope

Change `pieces/runtime/lua-sandbox/**` under the existing Piece ID `runtime/lua-sandbox`. The Piece
calls `:crypto` at run time (`SourceIdentity.verify/1`, `lib/elzoo/lua_sandbox/source_identity.ex:99`, and `Descriptor.identity/1`, `lib/elzoo/lua_sandbox/descriptor.ex:120`; the call in `lib/elzoo/lua_sandbox/build.ex:13` runs at compile time only), but its `piece.json` has no
`"applications"` key and no Piece of its dependency closure declares
`crypto`. `mix elzoo.take` builds the line "Additional OTP applications to
include in extra_applications" only from declared applications
(`lib/elzoo/export.ex:254-255,292`), so it tells a consumer to add nothing,
and a release without another source of `crypto` raises
`UndefinedFunctionError` on the first hash.

1. `piece.json`: add `"applications": ["crypto"]` (after `dependencies`,
   as other manifests place it). No other manifest field changes; `contract`
   is unchanged.
2. `README.md`: where it lists the providers, name the OTP application `crypto` as declared. Add an entry to `## Changes` (create the section
   if the README has none, in the place other READMEs use): the task, that the
   manifest now declares `crypto` and the install text lists `:crypto`
   under `extra_applications`; not a breaking change (the code already
   needed `crypto`, only the declaration was missing); how to move: a
   consumer that copied an earlier revision adds `:crypto` to
   `extra_applications` in its `mix.exs`, or takes again.
3. Index rows: `docs/plans/release-plan.json` `entries` row of `runtime/lua-sandbox`:
   new `manifest_sha256` (`note` stays equal to `contract`; primary `job`
   kept); then step 3 of the index files in `AGENTS.md` section 3.

No library, Cure, test or example file changes. A Registry check that refuses
an undeclared application comes in ELZ-469, which depends
on this task.

Paths: `pieces/runtime/lua-sandbox/piece.json`, `pieces/runtime/lua-sandbox/README.md`, its
`entries` row in `docs/plans/release-plan.json`, and the generated index
files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`).
New external dependencies: none.

## Acceptance

- `mix elzoo.take runtime/lua-sandbox --to <scratch Mix project>` writes an install file
  whose line reads `Additional OTP applications to include in
  extra_applications: [:crypto].` (record the line); before the change it
  reads `[]`.
- `python3 scripts/check-roadmap.py` passes; the `manifest_sha256` of the row
  equals the SHA-256 of the bytes of `piece.json` at the head.
- `mix test pieces/runtime/lua-sandbox/test` passes unchanged.
- Piece task: run `mix check --piece "$(git merge-base origin/main HEAD)"`
  and `git diff --check`; report the commands and exit codes. The Piece runs native code and untrusted Lua, so it keeps the local small gate (`AGENTS.md` section 5) even for this manifest-only change.
  Exact-head hosted `check-piece`, the review that `AGENTS.md` section 6
  requires (manifest and README only), and the automated review pass (or its
  authorized replacement) before the merge queue.
