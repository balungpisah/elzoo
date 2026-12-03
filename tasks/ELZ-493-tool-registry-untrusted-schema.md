# ELZ-493 — workflow/tool-registry: check untrusted MCP descriptor schemas with the bounded checker

- Dependencies: ELZ-470, ELZ-538, ELZ-539

## Outcome and scope

Reporting issue: #1113 (structural part for this Piece). The implementation
PR must include `Closes #<this task's issue>`; `#1113` is closed by the
`integration/mcp-client` task, ELZ-471.

This task merges after ELZ-538 (#1285) and ELZ-539 (#1286, #1287, #1288), because it passes MCP tool schemas, `$id` included, to the untrusted checker, which until then lets a schema's `x-jsv-cast` or `jsv-cast` key load a module and call its `__jsv__/2`, and reads three `$id` placements differently from JSV 0.28.1.

On `main`, `Elzoo.ToolRegistry` (`pieces/workflow/tool-registry/lib/elzoo/tool_registry.ex`)
accepts only descriptors with `"trust" == "untrusted"` (line 103), in the
discovery shape of `integration/mcp-client`. It accepts a descriptor when
`Elzoo.PayloadSchema.build/2` builds its `input_schema` (line 145), and
`check/2` (lines 55-64) checks arguments with `PayloadSchema.build/2` and
`PayloadSchema.check/3`. Those have no time or memory bound: the
`core/payload-schema` README limits say that bounds do not cover
regex/schema complexity, CPU or memory, and that `build/2` is for
host-approved schemas. So after ELZ-471 and ELZ-472 an MCP schema with
exponential in-place fan-out still validates without a bound in the caller's
process through `ToolRegistry.check/2` (used by `workflow/agent-loop`,
`pieces/workflow/agent-loop/lib/elzoo/agent_loop.ex` lines 174 and 433), and a
schema with an in-place reference cycle (`{"$ref":"#"}`) is accepted by the
registry and listed by `tools/1`, after which `integration/ai-text` (ELZ-472)
refuses every request that carries it.

Under the existing Piece ID `workflow/tool-registry`:

- A descriptor is accepted only when `Elzoo.PayloadSchema.Untrusted.build/1`
  (ELZ-470) returns `{:ok, _}` for its `input_schema`, checked **before** the
  existing `PayloadSchema.build/2` (which stays, so the accepted set only
  narrows). A schema that the untrusted checker refuses or that exceeds its
  budget makes `snapshot/1` and `refresh/3` return the existing `{:error,
  :invalid_descriptor}`.
- `check(tool, arguments)` first keeps the argument bounds of
  `PayloadSchema.check/3` (`pieces/core/payload-schema/lib/elzoo/payload_schema.ex`
  lines 69-75): with the tool's argument Port, it runs `PayloadSchema.check/3`
  against `PayloadSchema.build(port, %{})`, a schema that accepts any JSON
  value, so an argument value that is not a JSON value, is deeper than 32, or
  whose JSON encoding is over 65,536 bytes is `{:error,
  {:validator_disagreement, :invalid_payload | :too_deep | :too_large}}` as
  today, and `one_validation_result`'s `:too_large` assertion
  (`tool_registry_test.exs:214-215`) stays. Then it builds the tool's
  `input_schema` with `Untrusted.build/1` and checks the arguments with
  `Untrusted.check/2`, so the other reasons are `:invalid_schema`,
  `:schema_mismatch` or `:budget_exceeded`. `outcome_note/1` and the
  resolution are unchanged.
- `piece.json`: the `contract` says the argument check keeps the argument
  bounds of `PayloadSchema.check/3` and then runs through the bounded
  untrusted checker, and names the reasons, and its "No listing,
  dispatch, process, clock or storage" becomes "no long-lived process" (the
  checker starts one short-lived, unlinked worker per build or check); the
  limit "no bound on schema complexity, validation time or snapshot bytes"
  becomes a bound by the checker's budget per step, with no bound on snapshot
  bytes; the test grounding names the new group. `dependencies` already
  include `core/payload-schema`.
- README: the descriptor rule, `check/2`, the `outcome_note/1` text (drop
  "its ex_json_schema admission", which ELZ-471 makes stale; say "its
  admission"), the "has no process" sentence, the needs text that says
  `core/payload-schema` "assumes approved schema complexity", the upstream
  JSV version (0.28.1), the limits, and a new `## Changes` section. Its
  entry says that the argument bounds (`:invalid_payload`, `:too_deep`,
  `:too_large`) stay, and what breaks: a value that fails the schema now
  gives the inner reason `:schema_mismatch` instead of `{:violations, list}`,
  and `:invalid_schema` and `:budget_exceeded` are new inner reasons; a descriptor whose schema has an in-place reference cycle, an
  anchor or dynamic reference, a non-local `$ref`, an `x-jsv-cast` or
  `jsv-cast` key, one of the three `$id` placements that
  ELZ-539 refuses, or exceeds the checker's
  budget is now `invalid_descriptor`. How to move: match only
  `{:validator_disagreement, _}`, as the ready callers do
  (`workflow/agent-loop` lines 174 and 438); take this revision with
  `core/payload-schema` at the revision of
  ELZ-539 or later. Then the index files
  (`docs/plans/release-plan.json` `manifest_sha256` and `note` equal to
  `contract`, plus generated views).

Paths: `pieces/workflow/tool-registry/**`, its `entries` row in
`docs/plans/release-plan.json` (keeping primary `job`), and generated index
files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New
external dependencies: none.

## Acceptance

- Cycles: a source whose descriptor `input_schema` is `{"$ref":"#"}`, the
  two-node `definitions` cycle of #1113, or an `allOf` self-reference makes
  `snapshot/1` return `{:error, :invalid_descriptor}`, each under a 3,000 ms
  deadline. So does a descriptor whose `input_schema` has
  `"x-jsv-cast" => "Elixir.<Recorder>"`, and the test's recorder module (its
  `__jsv__/2` writes to `:persistent_term`) was never called.
  Its control (recorded and reverted): in the worktree, remove the two cast
  keys from `core/payload-schema`'s refused set; the case then fails (the
  recorder module is called).
- No over-refusal: a recursive schema through a property
  (`{"type":"object","properties":{"child":{"$ref":"#"},"n":{"type":"integer"}}}`)
  is accepted; `check/2` returns `:ok` for a matching value and
  `{:error, {:validator_disagreement, :schema_mismatch}}` for a non-matching
  one. The existing groups pass, with `one_validation_result` asserting
  `{:error, {:validator_disagreement, :schema_mismatch}}` for a wrong type
  (the only changed assertion: it replaces the `{:violations, list}` one and
  no longer builds the Port schema itself) and still `{:error,
  {:validator_disagreement, :too_large}}` for a 65,536-byte argument; new
  assertions give `:too_deep` for an argument nested past 32 levels and
  `:invalid_payload` for a non-JSON value.
- Budget: a descriptor with exponential in-place fan-out (30 `$defs` levels,
  each `allOf` two references to the next) is accepted, and `check/2` on it
  returns `{:error, {:validator_disagreement, :budget_exceeded}}` once the
  checker's work bound is reached (well before its 30,000 ms default
  backstop).
- The tests of every ready Piece that depends on `workflow/tool-registry`
  pass (`workflow/agent-loop`, `workflow/graph-run`, `workflow/lua-tool`,
  `workflow/recipe-check`, `workflow/runtime-graph`, `workflow/version-pin`,
  `runtime/lua-binding` and any other the small gate selects).
- Negative control (recorded and reverted): restore the `main` version of
  `lib/elzoo/tool_registry.ex`, and the cycle case is accepted (the new group
  fails) and `one_validation_result` sees the old inner reason.
- Run `mix test pieces/workflow/tool-registry/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report commands
  and exit codes. Require a green exact-head hosted `check-piece`, the
  independent review of `AGENTS.md` section 6 at full depth (untrusted input),
  and the automated review pass (or authorized replacement) before the merge
  queue.
