# ELZ-522 — runtime/lua-sandbox: state that steps does not bound time inside one library call

- Dependencies: none

A documentation change of the ready Piece `runtime/lua-sandbox` under its
existing ID (audit finding runtime-state-harness-sql-3, judged declared but
only implicitly). No code, test or result changes; no `## Changes` entry is
needed, because no copy would notice it (`AGENTS.md` section 4).

## Outcome and scope

Facts checked on `main` at `087ae9a3`. Confirm each when you start. If one
differs, stop and ask.

- `README.md:84` defines `steps` as "counted VM instructions across the chunk
  and the function"; `:88` sets `wall_ms` (at most 1_000) as "absolute
  deadline held by the caller"; `:67` lists `wall_time` among the host
  outcomes; `:16` limits the helpers to "ten C helpers under the global
  `helpers`", which charge counted steps for their work. The standard
  `string` library is not a helper.
- Reproduced by the verifier on a fresh native build through
  `Elzoo.LuaSandbox.run/2`: a loop with `steps=1e6` ends `{:refused, :steps}`
  in 21 ms; one `string.find` with a costly pattern ends
  `{:host_outcome, :wall_time}` after about 1,001 ms with `steps=1e6` and
  also with `steps=100`.
- No sentence says that `steps` does not bound the time spent inside one
  library call. The verifier asked for exactly that line (audit verification,
  runtime-state-harness-sql-3).
- ELZ-467 (closed, merged) changed this Piece's `piece.json`; no open
  published task (ELZ-452 to ELZ-497) and no draft changes this Piece.
  ELZ-469 only names it in a root test.

## The repair

1. `README.md`, directly after the limits table (after the `wall_ms` row at
   `:88`), add:

   > `steps` counts VM instructions only: one call of a standard-library
   > function is one instruction, however long the C code inside it runs (for
   > example `string.find`, `string.match`, `string.gmatch` or `string.gsub`
   > with a backtracking pattern over a long subject). Only `wall_ms` bounds
   > that time; such a run ends with the `wall_time` host outcome, whatever
   > `steps` allows. The ten `helpers` charge steps for their own work, and Lua
   > functions that a library calls back (a `table.sort` comparator, a `gsub`
   > replacement function) run counted instructions.

2. `piece.json` `limits`: add the same statement in one sentence:
   "steps counts VM instructions only: one standard-library call (such as a
   backtracking string.find or string.gsub pattern) is one instruction
   whatever it costs; only wall_ms bounds its time, ending the run with the
   wall_time host outcome."

Files changed: `pieces/runtime/lua-sandbox/README.md`,
`pieces/runtime/lua-sandbox/piece.json`.

Paths: those two files, the Piece's `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256`; `note` equal to
`contract`, unchanged; primary `job` kept), and the generated index files
(`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New
external dependencies: none.

## Acceptance

- Both sentences are present.
  `rg "one call of a standard-library" pieces/runtime/lua-sandbox` finds the
  README line.
- Check the statement once against the code before writing it: one
  `string.find` of a backtracking pattern such as `".-.-.-.-b"` over a
  60 KiB subject of `"a"` (no `b`) under `steps: 100, wall_ms: 1_000` ends
  `{:host_outcome, :wall_time}`.
  Run it as a throwaway script, and record the command and output in the
  pull request body. Do not add a test: wall-time tests are slow and
  host-dependent.
- `mix test pieces/runtime/lua-sandbox/test` passes unchanged.
- `mix check --piece "$(git merge-base origin/main HEAD)"` and
  `git diff --check` exit 0. Native code is in the Piece, so keep the local
  small gate (`AGENTS.md` section 5). One light review (documentation only),
  and the automated review pass or its authorized replacement, before the
  merge queue.
- It may be grouped with ELZ-521
  in one pull request under the owner-approved grouping of small low-risk
  repairs, if the coordinator publishes them that way.
