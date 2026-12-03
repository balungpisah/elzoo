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
- Reproduced by the reviewer of PR 1277 on its head `cdfa21d8` (native host
  unchanged from `main`) through `Elzoo.LuaSandbox.run/2`, `wall_ms: 1_000`:
  `string.find(s, ".-.-.-.-b")` over 60 KiB of `"a"` ends
  `{:host_outcome, :wall_time}` after 1,002 ms with `steps=100` and with
  `steps=1e6`; `table.sort` of a 1,000-element list is `{:refused, :steps}`
  with `steps=50` and returns with `steps=2000`, because `w_generic` runs
  `check_dense`, which charges n + 1 steps for a table of length n
  (`lua_sandbox_host.c:1313`, `:1368-1374`) before the upstream call; the
  wrapped table functions are `concat`, `insert`, `move` (also its argument
  5), `remove`, `sort` and `unpack`. `string.rep("aa", 100000)` is
  `{:refused, :value_size}` in 9 ms: its size is refused before the call.
- No sentence says that `steps` does not bound the time spent inside one
  library call. The verifier asked for exactly that line (audit verification,
  runtime-state-harness-sql-3).
- ELZ-467 (closed, merged) changed this Piece's `piece.json`; no other open published task (ELZ-452 to ELZ-523) changes this Piece.
  ELZ-469 only names it in a root test.

## The repair

1. `README.md`, directly after the limits table (after the `wall_ms` row at
   `:88`), add:

   > `steps` does not bound the C work inside a standard-library call. The
   > call instruction counts once. `table.concat`, `table.insert`,
   > `table.move`, `table.remove`, `table.sort` and `table.unpack` first charge
   > n + 1 steps for the table they work on, of length n (`table.move` also for
   > a destination table given as its fifth argument). The rest of the
   > call is not counted: for example `string.find`, `string.match`,
   > `string.gmatch` or `string.gsub` with a backtracking pattern over a long
   > subject, or the comparisons of `table.sort` without a comparator. Only
   > `wall_ms` bounds that time; such a run ends with the `wall_time` host
   > outcome, whatever `steps` allows. The ten `helpers` charge steps for
   > their own work, and Lua functions that a library calls back (a
   > `table.sort` comparator, a `gsub` replacement function) run counted
   > instructions.

2. `piece.json` `limits`: add the same statement in one sentence:
   "steps does not bound the C work inside a standard-library call: the call
   instruction counts once, table.concat, insert, move, remove, sort and
   unpack first charge n + 1 steps for the table they work on, of length n
   (table.move also for a destination given as argument 5), and
   the rest of the call (such as a backtracking string.find or string.gsub
   pattern) is not counted; only wall_ms bounds that time, ending the run
   with the wall_time host outcome."

Files changed: `pieces/runtime/lua-sandbox/README.md`,
`pieces/runtime/lua-sandbox/piece.json`.

Paths: those two files, the Piece's `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256`; `note` equal to
`contract`, unchanged; primary `job` kept), and the generated index files
(`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New
external dependencies: none.

## Acceptance

- Both sentences are present.
  `rg "does not bound the C work" pieces/runtime/lua-sandbox` finds the
  README line and the `piece.json` line, and
  `rg "one call of a standard-library|is one instruction" pieces/runtime/lua-sandbox`
  finds nothing.
- Check the statement once against the code before writing it: one
  `string.find` of a backtracking pattern such as `".-.-.-.-b"` over a
  60 KiB subject of `"a"` (no `b`) under `steps: 100, wall_ms: 1_000` ends
  `{:host_outcome, :wall_time}`, and `table.sort` of a 1,000-element list under
  `steps: 50` is `{:refused, :steps}` and returns when `steps` leaves room for
  the 1,001-step pre-charge beyond the steps that built the list (record how
  the list was built and the `steps` value used).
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
