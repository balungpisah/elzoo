# ELZ-472 — integration/ai-text: check request schemas with the bounded untrusted checker

- Dependencies: ELZ-442, ELZ-470, ELZ-492, ELZ-538, ELZ-539

## Outcome and scope

Reporting issue: #1113 (structural part for this Piece). The implementation
PR must include `Closes #<this task's issue>`; `#1113` is closed by the
`integration/mcp-client` task, ELZ-471.

This task merges after ELZ-538 (#1285) and ELZ-539 (#1286, #1287, #1288), because it passes MCP tool schemas, `$id` included, to the untrusted checker, which until then lets a schema's `x-jsv-cast` or `jsv-cast` key load a module and call its `__jsv__/2`, and reads three `$id` placements differently from JSV 0.28.1.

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
adapter's process. Because JSV appends its built-in resolvers even with
`resolver: []` (`core/payload-schema` README), a `$ref` of the form
`jsv:module:<Module>` to a loaded module that exports `json_schema/0` is
resolved today by calling that function during the build.

Under the existing Piece ID `integration/ai-text`:

- `Elzoo.AiText.Schema.build/1` uses `Elzoo.PayloadSchema.Untrusted.build/1`
  from `core/payload-schema` (task ELZ-470). `{:error, :invalid_schema}` maps
  to the existing `{:error, :invalid_request}`. `{:error, :budget_exceeded}`
  maps to `{:error, :schema_mismatch}`: at admission `Prepare` accepts only
  `{:ok, _}`, so the request is still refused `invalid_request`, and at
  dispatch (where the Adapter and `integration/ai-batch` rebuild a schema that
  already built at admission, `adapter.ex` lines 179 and 197) an overrun is
  reported as the mismatch it is (`malformed: :schema_mismatch`,
  `{:invalid, :schema_mismatch}`) rather than falling through to
  `:invalid_json`.
- `Elzoo.AiText.Schema.validate/2` uses `Elzoo.PayloadSchema.Untrusted.check/2`;
  `{:error, :schema_mismatch}` and `{:error, :budget_exceeded}` both map to
  the existing `{:error, :schema_mismatch}`. Function names and arities of
  `Elzoo.AiText.Schema` stay; `build/1` can also return `{:error,
  :schema_mismatch}` (a budget overrun), which `Prepare` (`prepare.ex:183`
  matches `{:ok, _}`), `Adapter` (`adapter.ex:179-205`) and
  `integration/ai-batch` (`completion.ex:84-107`) already handle, so they
  need no edit.
- Add `core/payload-schema` to `dependencies` in
  `pieces/integration/ai-text/piece.json`.
- Declared dialects: JSV 0.28.1 already builds only no `$schema`, 2020-12
  (with or without `#`) and `http://` draft-07 (with or without `#`), and
  refuses draft-04, draft-06, 2019-09, the unversioned
  `http(s)://json-schema.org/schema` and the `https://` draft-07 spelling.
  After ELZ-470 the same set is accepted plus the `https://` draft-07
  spelling (read as draft-07); no declared dialect is newly refused.
- `$id`: accepted as before, with references inside a `$id` subschema
  resolved against it (ELZ-470), so the nested `$id` cases of
  `integration/ai-text-google`'s G3 test still reach the provider and stay
  `unsupported_feature`. Newly refused are only these `$id` cases of ELZ-470
  (classes `:refs` and `:ids`): a `$id` that contains `#` or is not a string, one inside
  `const` or `enum` data, an absolute `$id` not in reserialised form, a
  relative `$id` below the root without a base that has an authority, a
  network-path root `$id`, and a second subschema that registers the same
  resolved `$id` with different content (in draft-07 also an equal copy with
  a sibling `$ref`); and the three cases of ELZ-539: a `$id` inside `examples`
  data, a draft-07 `additionalItems` with a `$id` beside a list-valued `items`,
  and a `$ref` that resolves to the root member named `""`. None of these
  occurs in the G3 cases or in the OpenAI responses schema. A relative root
  `$id` such as `CreateIssueInput` is
  accepted.
- Size: the bound is 1,048,576 encoded bytes (ELZ-470), above the
  87,653-byte OpenAI responses schema that the `integration/ai-text-openai`
  test builds through `Elzoo.AiText.Schema.build/1` (its `setup_all`), and
  above the 65,536-byte canonical request bound of this Piece, so no request
  that fits that bound is refused for schema size; a schema can still be
  `invalid_request` when its build exceeds the checker's heap budget.
- This refuses some requests that were accepted, so add a `## Changes` entry
  to `pieces/integration/ai-text/README.md`: a request whose `output_schema`
  or tool `input_schema` has an in-place reference cycle (for example
  `{"$ref":"#"}`, `{"allOf":[{"$ref":"#"}]}` or a two-node `definitions`
  cycle), a `$ref` other than a local, unambiguous JSON Pointer to a schema
  (including `jsv:module:` references, `#/` alone and a bad `~` escape), a
  `$ref` whose target is a name map itself (for example `#/properties`), an
  `$anchor` or dynamic-reference key, a `$schema` key below the root, a
  `$ref`, `$id` or `$schema` inside the value of a `const` or `enum`
  keyword, a `$id` that ELZ-470 or ELZ-539 refuses (above), an
  `x-jsv-cast` or `jsv-cast` key anywhere, more than 1,048,576 encoded
  bytes or more than 64 levels, or
  whose build exceeds the checker's budget, is now refused `invalid_request`
  (`integration/ai-batch` items too, since it admits each item through
  `Elzoo.AiText.check/2`; no ai-batch edit); a validation that exceeds the
  checker's budget is `schema_mismatch` (tool proposal `malformed:
  :schema_mismatch`, structured output `{:invalid, :schema_mismatch}`). For a
  provider with its own cycle check, `{"$ref":"#"}` is now `invalid_request`
  from this interface instead of the provider's `unsupported_feature`. The
  `https://` draft-07 `$schema` spelling is now accepted. How to move: fix such
  schemas before the request; recopy `core/payload-schema` and `core/port`
  with this revision. Update the README text "`jsv`, draft 2020-12, no remote
  references", the upstream `jsv` version (0.28.1), and the `piece.json`
  `contract`, `limits` and `grounding` to match, and the index files
  (`docs/plans/release-plan.json` `manifest_sha256` and `note` equal to
  `contract`, plus generated views).

Order: `integration/ai-text-google`'s G3 test on `main` expects
`{"output_schema":{"$ref":"#"}}` to be refused `unsupported_feature` by the
provider's own cycle check (`pieces/integration/ai-text-google/test/elzoo/ai_text_google_test.exs`
line 393); after this task ai-text refuses it first, `invalid_request`
(`Prepare` runs `schemas_valid?` before the provider's check). That test file
is another Piece's, so this task does not edit it: ELZ-492, a test-only task,
first makes that case accept either refusal, and this task depends on it, so
`main` stays green after each merge.

Paths: `pieces/integration/ai-text/**`, the `integration/ai-text` `entries`
row in `docs/plans/release-plan.json` (keeping primary `job`), and generated
index files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`).
New external dependencies: none.

## Acceptance

- Agreement with `integration/mcp-client`: a request whose tool
  `input_schema` or `output_schema` is `{"$ref":"#"}`, the two-node
  `definitions` cycle of #1113, or an `allOf` self-reference is refused
  `invalid_request` before any send (no provider request recorded); each case
  runs under a 3,000 ms deadline. Draft-04 and an unknown `$schema` stay
  `invalid_request`. A request whose tool `input_schema` has
  `"x-jsv-cast" => "Elixir.<Recorder>"` is refused `invalid_request` before
  any send, and the test's recorder module (its `__jsv__/2` writes to
  `:persistent_term`) was never called.
  Its control (recorded and reverted): in the worktree, remove the two cast
  keys from `core/payload-schema`'s refused set; the case then fails (the
  recorder module is called).
- Budget: an acyclic tool schema with exponential in-place fan-out is
  admitted; `Elzoo.AiText.Schema.validate/2` on it returns `{:error,
  :schema_mismatch}` once the checker's work bound is reached (well before
  its 30,000 ms default backstop), and a
  dispatched tool proposal for that tool is `malformed: :schema_mismatch`.
- No over-refusal: the existing ai-text, ai-batch and provider Piece tests
  pass with ELZ-492 merged; the `integration/ai-text-openai` test still
  compiles its 87,653-byte OpenAI responses schema through
  `Elzoo.AiText.Schema.build/1`; the nested `$id` G3 cases still reach the
  Google provider's `unsupported_feature`; a recursive `properties`
  self-reference output schema returns `{:valid, value}` for a matching value
  and `{:invalid, :schema_mismatch}` for a non-matching one.
- Negative control (recorded and reverted): restore the direct `JSV.build/2`
  and `JSV.validate/3` calls in `Elzoo.AiText.Schema`, and the
  `{"$ref":"#"}` request is accepted and the fan-out validation is not
  `schema_mismatch` within its deadline.
- Run `mix test pieces/integration/ai-text/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report commands
  and exit codes. Require a green exact-head hosted `check-piece`, the
  independent review of `AGENTS.md` section 6 at full depth (untrusted input),
  and the automated review pass (or authorized replacement) before the merge
  queue.
