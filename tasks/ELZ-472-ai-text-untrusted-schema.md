# ELZ-472 — integration/ai-text: check request schemas with the bounded untrusted checker

- Dependencies: ELZ-442, ELZ-470

## Outcome and scope

Reporting issue: #1113 (structural part for this Piece). The implementation
PR must include `Closes #<this task's issue>`; `#1113` is closed by the
`integration/mcp-client` task, ELZ-471.

On `main`, `Elzoo.AiText.Schema` (`pieces/integration/ai-text/lib/elzoo/ai_text/schema.ex`)
builds a request's `output_schema` and each tool `input_schema` with
`JSV.build/2` (`resolver: [], formats: false, atoms: false`) and validates
model output with `JSV.validate/3` (`cast: false`), in the calling process with
no time or heap bound. `Elzoo.AiText.Prepare` (`schemas_valid?/1`) refuses a
request whose schema does not build, and `Elzoo.AiText.Adapter` validates tool
call arguments and structured output against them; `integration/ai-batch`
calls the same `Elzoo.AiText.Schema`. A tool schema is often copied from an MCP
server's discovery (`integration/mcp-client` labels it untrusted), and a model
output is untrusted data. JSV 0.28.1 accepts `{"$ref":"#"}` and in-place
reference cycles that `integration/mcp-client` must refuse (#1113), so the
two Pieces disagree on the same tool schema, and an acyclic schema with
exponential in-place fan-out makes `JSV.validate/3` run unbounded in the
adapter's process.

Under the existing Piece ID `integration/ai-text`:

- `Elzoo.AiText.Schema.build/1` uses `Elzoo.PayloadSchema.Untrusted.build/1`
  from `core/payload-schema` (task ELZ-470); `{:error,
  :invalid_schema}` maps to the existing `{:error, :invalid_request}`.
- `Elzoo.AiText.Schema.validate/2` uses `Elzoo.PayloadSchema.Untrusted.check/2`;
  `{:error, :schema_mismatch}` and `{:error, :budget_exceeded}` both map to
  the existing `{:error, :schema_mismatch}`. Function names, arities and
  result shapes of `Elzoo.AiText.Schema` stay unchanged, so `Prepare`,
  `Adapter` and `integration/ai-batch` need no edit.
- Add `core/payload-schema` to `dependencies` in
  `pieces/integration/ai-text/piece.json`.
- Declared dialects do not change for this Piece: JSV 0.28.1 already builds
  only no `$schema`, 2020-12 and draft-07, and refuses draft-04, draft-06 and
  2019-09 (`invalid_request`, as before).
- This refuses some requests that were accepted, so add a `## Changes` entry
  to `pieces/integration/ai-text/README.md`: a request whose `output_schema`
  or tool `input_schema` has an in-place reference cycle, a `$id`, anchor or
  dynamic-reference key, more than 65,536 encoded bytes or more than 64
  levels is now refused `invalid_request` (`integration/ai-batch` items too,
  since it admits each item through `Elzoo.AiText.check/2`; no ai-batch
  edit); a validation that exceeds the checker's budget is
  `schema_mismatch` (tool proposal `malformed: :schema_mismatch`, structured
  output `{:invalid, :schema_mismatch}`). How to move: fix such schemas before
  the request; recopy `core/payload-schema` and `core/port` with this
  revision. Update the README text "`jsv`, draft 2020-12, no remote
  references" and the `piece.json` `contract`, `limits` and `grounding` to
  match, and the index files (`docs/plans/release-plan.json`
  `manifest_sha256` and `note` equal to `contract`, plus generated views).

Paths: `pieces/integration/ai-text/**`, its `entries` row in
`docs/plans/release-plan.json` (keeping primary `job`), and generated index
files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New
external dependencies: none.

## Acceptance

- Agreement with `integration/mcp-client`: a request whose tool
  `input_schema` is `{"$ref":"#"}`, or the two-node `definitions` cycle of
  #1113, is refused `invalid_request` before any send (no provider request
  recorded).
- Budget: an acyclic tool schema with exponential in-place fan-out is
  admitted; `Elzoo.AiText.Schema.validate/2` on it returns `{:error,
  :schema_mismatch}` within the checker's budget plus a small margin, and a
  dispatched tool proposal for that tool is `malformed: :schema_mismatch`.
- No over-refusal: the existing ai-text, ai-batch and provider Piece tests
  pass unchanged; a recursive `properties` self-reference output schema
  returns `{:valid, value}` for a matching value.
- Negative control (recorded and reverted): restore the direct `JSV.build/2`
  call in `Schema.build/1`, and the `{"$ref":"#"}` request is accepted.
- Run `mix test pieces/integration/ai-text/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report commands
  and exit codes. Require a green exact-head hosted `check-piece`, the
  independent review of `AGENTS.md` section 6 at full depth (untrusted input),
  and the automated review pass (or authorized replacement) before the merge
  queue.
