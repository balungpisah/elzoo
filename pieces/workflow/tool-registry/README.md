# workflow/tool-registry

`Elzoo.ToolRegistry` resolves a tool name that a model proposed to one callable,
over a snapshot of tool listings that the caller passes in. It owns three things:
the model-facing alias of a tool, the version of a descriptor and the resolution.
It lists nothing, dispatches nothing and keeps no process, clock or storage
(the untrusted schema checker starts short-lived workers per call).
Finding a tool grants no permission: the engine checks authority, approval and
budget for every action. Ready `core/payload-schema` (including its bounded
`Elzoo.PayloadSchema.Untrusted` checker) and `integration/ai-text` are reused
unchanged.

## Sources and descriptors

A source is a string-keyed map with exactly `"id"` (1 to 32 bytes of
`[a-zA-Z0-9_-]`, unique), `"kind"` (`"pinned_skill"`, `"host_listing"` or
`"other"`), `"callable"` (`"adapter"` or `"nested"`) and `"tools"` (a list of
descriptors, possibly empty). The kind comes only from the caller's own captured
source set; no descriptor content and no `refresh/3` changes it.

A descriptor has the discovery shape of `integration/mcp-client` for every kind:
exactly `"trust"` (must be `"untrusted"`), `"name"` (1 to 128 bytes of
`[A-Za-z0-9_.-]`, unique in its source), `"description"` (nil or valid UTF-8
text of at most 65,536 bytes),
`"annotations"` (nil or a JSON object) and `"input_schema"` (a JSON object that
both `Elzoo.PayloadSchema.Untrusted.build/1` and `Elzoo.PayloadSchema.build/2`
accept for the argument Port; the bounded untrusted build runs first, so a
cyclic or over-budget schema is refused `invalid_descriptor` before JSV builds
it in the caller). Because `build/2` stays, the accepted dialect is draft
2020-12 only: no `$schema`, or exactly
`https://json-schema.org/draft/2020-12/schema`; a draft-07 schema, which the
untrusted checker alone would accept, is `invalid_descriptor`. Description and
annotations are carried, never interpreted. The trust stamp says that descriptor
text is data; it is not the source kind and gives no authority.

## Derived values

- **Alias.** `plain = id <> "_" <> name` when it matches `[a-zA-Z0-9_-]{1,64}`;
  otherwise the first 55 bytes of `plain` with each other byte replaced by `_`,
  then `_`, then the first 8 lowercase hex characters of
  SHA-256(`id <> <<0>> <> name`). It depends on the id and name only, never on
  other entries or listing order. Two tools with one alias refuse the call.
- **Version.** Lowercase hex SHA-256 of `Elzoo.AiText.Request.canonical/1` over
  the descriptor without `"trust"` (exactly `annotations`, `description`,
  `input_schema`, `name`; absent values are `null`).
- **Model-facing description.** nil or empty becomes the tool's own name; text
  over 4,096 bytes (up to the 65,536-byte descriptor limit) is cut to its
  longest whole-character prefix within 4,096 bytes and copied with
  `:binary.copy/1` so `tools/1` output retains no parent binary; other text
  passes unchanged. Neither the stamp nor this text enters the version.
- **Argument Port.** `%{"id" => alias, "direction" => "input", "schema_id" =>
  "elzoo.tool-registry.arguments." <> version, "schema_version" => 1}`.

## Interface

- `snapshot(sources)`: `{:ok, snapshot}` or the first failing reason in this
  order: `:invalid_source`, `:too_many_tools` (more than 64 tools in all
  sources; never cut), `:invalid_descriptor`, `:invalid_trust`,
  `:alias_collision`.
  A `"tools"` value (or `refresh/3` descriptors) that is not a list is `:invalid_source`.
- `refresh(snapshot, source_id, descriptors)`: replaces the listing of one
  declared source (`:unknown_source` otherwise; it never adds or removes a
  source). The aliases the previous listing held and the fresh one does not
  become the removed set of that source, replacing its older removed set.
- `tools(snapshot)`: `%{"name" => alias, "description" => text, "input_schema" =>
  schema}` maps sorted by alias, the tool shape of ai-text.
- `resolve(snapshot, name)` / `resolve(snapshot, name, version)`: the first rule
  that holds: a listed alias is `{:resolved, tool}`, or `{:changed,
  listed_version}` when the held version differs; a name in a removed set is
  `:removed`; a name that is the own name of tools on two or more sources is
  `{:ambiguous, sorted_aliases}`, never the first match; otherwise `:unknown`
  (an own name on one source too). `tool` is `%{alias:, source:, source_kind:,
  callable: {:adapter | :nested, source_id, name}, tool:, version:,
  input_schema:}`.
- `compile_schema(tool)` / `check(tool, compiled, arguments)` / `check(tool, arguments)`:
  `:ok`, or `{:error, {:validator_disagreement, reason}}`. First the argument
  bounds of `Elzoo.PayloadSchema.check/3` apply unchanged, checked against a
  schema that accepts any JSON value (`:invalid_payload`, `:too_deep` past 32
  levels, `:too_large` over 65,536 encoded bytes); then the descriptor schema,
  which is untrusted discovery data, is built and checked by
  `Elzoo.PayloadSchema.Untrusted` in a worker bounded per step by work, not by
  load (20,000,000 reductions and a 4,194,304-word heap, with a 30,000 ms
  wall-clock backstop) (`:invalid_schema`, `:schema_mismatch` or
  `:budget_exceeded`). It runs on arguments that the ai-text proposal check
  passed, so any error means the two checks disagree and the caller dispatches
  nothing. A `malformed` proposal has `arguments: nil` and is never checked
  here.
- `outcome_note(outcome)`: `:validator_disagreement` for mcp-client
  `{:refused, :invalid_arguments}` (its admission refused what
  `check/2` passed; the refusal stays the outcome and the caller records the
  note), `:none` for every other outcome, `{:unknown, {:server_error,
  :invalid_arguments}}` included. No outcome becomes `:removed` or `:changed`.

Each refusal is a fixed atom and echoes no value; a refused call leaves the
caller's snapshot as it was.

## Snapshot form (for source-copy owners)

`{:ToolRegistry, sources, entries, removed}`, plain data only: `sources` is the
list of accepted source maps as given (the current listing in `"tools"`);
`entries` maps each alias to `{tool, model_facing_description}`; `removed` maps a
source id to its sorted removed aliases. A pattern can keep it in its state.
Values not produced by `snapshot/1` or `refresh/3`, and forged `tool` maps, are
outside the Contract.

## Grounding

- Proof: `Cure.Elzoo.ToolRegistry.decide/4` in `cure/elzoo/tool_registry.cure` is
  the production decision over four supplied Booleans (`live`, `differs`,
  `removed`, `many`). Selected laws: `live_differs_changed`, `not_live_removed`,
  `not_live_ambiguous`, `not_live_unknown`; the three `not_live_` laws together
  give that no not-live row is `Resolved`.
  They cover the decision only, not lookup or validation.
- Type: the pinned Cure compiler checks types and totality; the source audit
  finds no axioms, holes or unproved-total definitions.
- Test: `mix test pieces/workflow/tool-registry/test` runs named groups covering
  resolution, alias grammar/bound, refresh, descriptor bounds (including the
  65,536-byte description bound and `:binary.referenced_byte_size/1`
  non-retention of truncated prefixes), untrusted cycles/fan-out budget refusal,
  cast-keyword refusal, draft-2020-12 dialect narrowing, `>64`-tool fast fail,
  depth/size fast fail, `compile_schema/1` + `check/3` reuse, and refusal
  precedence. Lookup, alias, digest, description rule and map validation are
  Elixir with tests only. Finite scenarios, not a universal proof.
- Upstream: JSV through `core/payload-schema`; the canonical encoding of
  `integration/ai-text`; Jason; SHA-256 of OTP `:crypto`.
- Example: `examples/tool_registry.exs` shows two sources, a fresh listing, one
  resolved call and one changed call.

## Needs and limits

Needs: a truthful source set and kinds; complete listings (a cut listing looks
like removals; the `truncated` flag of mcp-client discovery is the caller's to
read); host approval of each listed source, since a discovery schema is not
reviewed (its complexity is bounded by the untrusted checker's budget, not
approved); a record
of each listing and outcome before use; the map from `{:adapter | :nested,
source, tool}` to a real Adapter binding or nested callable; authority, approval
and budget checks for every action.

Limits: no claim about the current tool set of a source. A change or removal
after the last listing is not detected: the tool still resolves and the
dispatched call's outcome stands. `:removed` covers the latest listing of a
source only; an older removal is `:unknown`. One refused descriptor refuses the
whole call. Listings over 64 tools, descriptor descriptions over 65,536 bytes,
and descriptor annotations/schemas over 64 levels or 1 MiB fail fast before
compilation. Both descriptor schema builds and
argument checks run exclusively inside `Elzoo.PayloadSchema.Untrusted`'s
bounded worker (no unbounded caller-process `PayloadSchema.build/2`). The
digest is stable for the pinned Jason and OTP; it is not RFC 8785. No content
mark, tool-result handling or instruction loading. Telemetry, Config and Control
are not applicable: pure functions over intrinsic operands. Each bounded build
or check (in `check/2` and the descriptor check) starts a short-lived, unlinked
guard with a worker linked to it, both ended before the call returns, and arms a
wall-clock backstop timer; nothing else.

Modules are application-owned under `Elzoo.ToolRegistry` and
`Cure.Elzoo.ToolRegistry`; redistributors rename them and the `:ToolRegistry`
tag. Apache-2.0; no new dependency or pin.

## Changes

- **2026-12-10 (breaking):** Enforced `@max_tools` (`64`) and bounded JSON depth/size (`64`
  levels, `1,048,576` bytes) **before** inspecting or compiling any descriptor schema, removed
  the unguarded caller-process `PayloadSchema.build/2` call on untrusted schemas (checking the
  draft 2020-12 `$schema` dialect directly and compiling exclusively inside
  `PayloadSchema.Untrusted.build/1`), and added `compile_schema/1` + `check/3` so callers can
  reuse a compiled untrusted validator across proposals while keeping snapshot entries pure
  plain data.
  - Listings with more than 64 tools now return `{:error, :too_many_tools}` immediately, ahead
    of `:invalid_descriptor` or `:invalid_trust`.
- **ELZ-493** (#1113): descriptor schemas are untrusted MCP data, so `check/2`
  and the descriptor rule now build and check them with
  `core/payload-schema`'s bounded `Elzoo.PayloadSchema.Untrusted` (before:
  `build/2` and `check/3` against the descriptor schema, with no time or
  memory bound). The argument bounds of `check/3`
  (`:invalid_payload`, `:too_deep`, `:too_large`) stay. What breaks: a value
  that fails the schema now gives the inner reason `:schema_mismatch` instead
  of `{:violations, list}`, and `:invalid_schema` or `:budget_exceeded` are new
  inner reasons. A descriptor whose schema the untrusted checker refuses is now
  refused `invalid_descriptor` wherever `build/2` alone accepted it: an in-place
  reference cycle (for example `{"$ref":"#"}`), an anchor or dynamic
  reference, an `x-jsv-cast` or `jsv-cast` key anywhere (ELZ-538; JSV would
  load the named module and call its `__jsv__/2`), a `$schema` below the root, a `$ref`, `$id` or `$schema` inside
  `const` or `enum` data, a `$ref` of `#/` alone, with an ambiguous
  percent-encoded `~` or `/`, or targeting a name map such as `#/properties`,
  a `$id` that the untrusted checker refuses (`core/payload-schema` README,
  "Untrusted schemas"), including since ELZ-539 a `$ref` that resolves to the
  root member named `""` and a `$id` inside `examples` data, a member named
  `$id` or `$ref` of a name map (`properties`, `patternProperties`, `$defs`,
  `definitions`, `dependentSchemas`, `dependencies`, `dependentRequired`)
  whatever its value (ELZ-539), a `$ref` whose target lies inside `const`,
  `enum`, `default` or `examples` data (ELZ-539), a schema over 1,048,576
  encoded bytes or 64 levels, or a build over the checker's budget. The
  draft-07 refusals of ELZ-539 (a list-valued `prefixItems` beside `items`, a
  `$id` on `additionalItems` beside a list-valued `items`) cannot reach this
  Piece, because `build/2` refuses every draft-07 schema. A non-local `$ref`
  was already refused by `build/2` and stays refused. How to move: match only
  `{:validator_disagreement, _}`, as the ready callers do
  (`workflow/agent-loop`); drop a `$id` from the places above, rename a root
  key `""` and a property or definition named `$id` or `$ref`, and for a
  `$ref` that targets a schema inside `const`, `enum`, `default` or
  `examples` data, copy that schema under `$defs` or `definitions` and keep
  the literal data exactly as it was; after renaming or moving any target,
  update the `$ref`s that point at it (moving the target alone leaves the
  refusal in place); take this revision with
  `core/payload-schema` at the revision of ELZ-539 or later.
- **2026-12-15 (breaking):** Added a bounded source-count cap (`64` sources)
  and single-pass bounded list checks in `snapshot/1` and `refresh/3`. What
  breaks: a listing with more than 64 sources (including empty sources) now
  returns `{:error, :invalid_source}`, and an over-bound improper `"tools"`
  list (more than 64 elements with a non-list tail) now stops at 64 and returns
  `{:error, :too_many_tools}` instead of scanning the full list to return
  `{:error, :invalid_source}`. Every valid listing with at most 64 sources and
  at most 64 total tools behaves identically. **To move:** keep tool snapshots
  to at most 64 declared sources and do not rely on `:invalid_source` vs
  `:too_many_tools` ordering for over-bound improper tool lists.
- **2026-12-15 (breaking):** Added an explicit `65,536`-byte upper bound on
  descriptor `"description"` in `descriptor_shape?/1` (checked in O(1) before
  UTF-8 scanning, schema compilation, and `version/1` SHA-256 hashing) and
  copied truncated model-facing description prefixes (`> 4,096` bytes) with
  `:binary.copy/1` in `description/2` so `tools/1` output retains no parent
  binary (Proposal #1737, #1746). What breaks: a descriptor whose
  `"description"` exceeds `65,536` bytes is now refused with
  `{:error, :invalid_descriptor}` by `snapshot/1` and `refresh/3` (ahead of
  `:invalid_trust` and `:alias_collision`) instead of being hashed, retained
  in the snapshot, and truncated to `4,096` bytes in `tools/1`. Descriptors
  with valid UTF-8 descriptions up to `65,536` bytes (including all listings
  from `integration/mcp-client`, whose `max_descriptor_bytes` ceiling is
  `65,536`) behave identically, except truncated model-facing prefixes no
  longer pin their parent binary. **To move:** trim or reject oversized tool
  descriptions above `65,536` bytes before passing descriptors to `snapshot/1`
  or `refresh/3`.
