# ELZ-470 — core/payload-schema: bounded checker for untrusted JSON Schemas

- Dependencies: ELZ-416

## Outcome and scope

Reporting issue: #1113 (structural part, shared prerequisite 1 of 3).

`integration/mcp-client` checks tool arguments against an `inputSchema` that an
MCP server announced, so the schema itself is untrusted. On `main`,
`Elzoo.McpClient.Snapshot.validate/2`
(`pieces/integration/mcp-client/lib/elzoo/mcp_client/snapshot.ex`) runs
`ExJsonSchema.Schema.resolve/1` and `ExJsonSchema.Validator.validate/2` in the
caller's process with no depth, time or heap bound. A schema
`{"$ref":"#"}`, `{"allOf":[{"$ref":"#"}]}` or a two-node `definitions` cycle
makes the validation loop forever while the process heap grows by hundreds of
MB per second. `core/payload-schema` (`Elzoo.PayloadSchema`) is the
repository's JSV-based schema checker, but its Contract covers host-approved
schemas only, and its README limits say that bounds do not cover
regex/schema complexity, CPU or memory.

Add one new operation under the existing Piece ID `core/payload-schema`: a
bounded checker for **untrusted** decoded JSON Schemas that is not bound to a
Port. `integration/mcp-client` (task ELZ-471) and
`integration/ai-text` (task ELZ-472) then use it, so the
repository has one hardened validator for schemas that it does not own.
`Elzoo.PayloadSchema.build/2` and `check/3` stay unchanged.

New module `Elzoo.PayloadSchema.Untrusted` in
`pieces/core/payload-schema/lib/elzoo/payload_schema/untrusted.ex`:

- `build(schema)` returns `{:ok, checked}` or `{:error, :invalid_schema}`.
  `checked` is opaque and caller-owned, as for `build/2`. It refuses, before
  JSV sees the schema:
  - a value that is not a non-struct map with UTF-8 string keys, or a schema
    whose values are not JSON values (null, booleans, integers, finite floats,
    UTF-8 strings, proper lists, such maps);
  - a schema whose compact JSON encoding is over 65,536 bytes, or whose
    container depth is over 64 (root container depth 1);
  - a root `$schema` other than absent,
    `https://json-schema.org/draft/2020-12/schema` or
    `http://json-schema.org/draft-07/schema`, each with or without a trailing
    `#`. Draft-04, draft-06, 2019-09 and every other declared dialect are
    refused rather than read under another dialect's keyword meanings (JSV
    0.28.1 itself builds only 2020-12 and draft-07);
  - anywhere in the document, a `$id`, `$anchor`, `$dynamicAnchor`,
    `$dynamicRef`, `$recursiveRef` or `$recursiveAnchor` key, or a `$ref`
    whose value is not `#` or `#/` followed by a JSON Pointer (RFC 6901, with
    `~0`/`~1` and percent-decoding);
  - a `$ref` whose pointer does not resolve to a map or boolean in the same
    document;
  - an **in-place reference cycle**: a cycle in the graph whose edges go from a
    subschema to each subschema it applies to the *same* instance, that is the
    target of its `$ref` and its `allOf`/`anyOf`/`oneOf` items, `not`, `if`,
    `then`, `else`, the values of `dependentSchemas`, and the schema values of
    draft-07 `dependencies`. `{"$ref":"#"}`, `{"allOf":[{"$ref":"#"}]}` and
    `a -> b -> a` through `definitions` or `$defs` are such cycles. A
    reference that is reached only through a keyword that descends into the
    instance (`properties`, `items`, `prefixItems`, `additionalProperties`,
    `patternProperties`, `contains`, `propertyNames`, `unevaluated*`, ...)
    is not, so recursive tree schemas such as
    `{"type":"object","properties":{"child":{"$ref":"#"}}}` stay accepted.
  The scan and `JSV.build/2` (with `resolver: [], formats: false, atoms:
  false, warnings: :silence`) run in the budget worker below; an overrun is
  `{:error, :invalid_schema}`.
- `check(checked, value)` returns `:ok`, `{:error, :schema_mismatch}` or
  `{:error, :budget_exceeded}`. `JSV.validate/3` (`cast: false`) runs in the
  budget worker; the caller keeps its original value. Anything other than a
  value from `build/1`, and an exception inside JSV, is `{:error,
  :schema_mismatch}`.
- `limits()` returns the fixed budgets `%{max_bytes: 65_536, max_depth: 64,
  heap_words: 4_194_304, time_ms: 1_000}`.
- Budget worker: a fresh process started with `spawn_monitor` (not linked),
  with `:max_heap_size` of 4,194,304 words (`kill: true`, `error_logger:
  false`, `include_shared_binaries: true`) and a wall-clock limit of 1,000 ms after which the caller kills it.
  The caller receives only the result term, flushes the monitor message and
  leaves no process and no message behind. A worker killed by either limit is
  `{:error, :budget_exceeded}` (`{:error, :invalid_schema}` for `build/1`).
  Budgets are fixed, not options. No logs or telemetry are emitted.

Update `pieces/core/payload-schema/piece.json` (`files`, `contract`, `limits`,
`grounding`, and the `operations` Config and Control texts, which now mention
the fixed budget and the short-lived worker), `pieces/core/payload-schema/README.md`
(a section for the new operation; the trust/limits text that now distinguishes
host-approved `build/2` from the bounded untrusted operation; the "Pinned
validator fit" table loses its `Snapshot` column, which described
`Elzoo.McpClient.Snapshot.check/3`, was never test-backed and would go stale
when `integration/mcp-client` adopts this checker; and a `## Changes` entry: a
new additive operation, nothing changes for existing callers), and the index
files (`docs/plans/release-plan.json` `manifest_sha256` and `note` equal to
`contract`, plus generated views).

Paths: `pieces/core/payload-schema/**`, its `entries` row in
`docs/plans/release-plan.json` (keeping primary `job`), and the generated index
files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New
external dependencies: none (JSV 0.28.1 and Jason are already providers).

## Acceptance

- Cyclic refusals: `build/1` returns `{:error, :invalid_schema}` promptly for
  `{"$ref":"#"}`, `{"allOf":[{"$ref":"#"}]}`, `{"not":{"$ref":"#"}}`, a
  two-node `definitions` cycle
  (`{"definitions":{"a":{"$ref":"#/definitions/b"},"b":{"$ref":"#/definitions/a"}},"$ref":"#/definitions/a"}`),
  the same cycle under `$defs`, and an `if`/`then` cycle; each test runs in a
  monitored process with a deadline, so a regression fails instead of hanging
  the suite.
- No over-refusal: recursive schemas that descend into the instance (a
  `properties` self-reference to `#`, an `items` tree through `$defs`) build
  and validate both a matching and a non-matching value correctly; an
  ordinary object schema behaves as `JSV` does.
- Reference refusals: remote `$ref`, `$id`, `$anchor`, `$dynamicRef`, an
  anchor `$ref` (`#foo`), an unresolvable pointer and a pointer to a
  non-schema value are `{:error, :invalid_schema}`; `~0`/`~1` and
  percent-encoded pointers resolve.
- Dialects: absent, 2020-12 and draft-07 `$schema` (with and without `#`)
  build and validate; draft-04, draft-06, 2019-09, the unversioned
  `http://json-schema.org/schema#`, an unknown URI and a non-string are
  refused.
- Size and depth: a schema over 65,536 encoded bytes and one deeper than 64
  are refused; one at each bound builds.
- Budget: an acyclic schema with exponential in-place fan-out (for example 30
  `$defs` levels, each `allOf` two references to the next) returns
  `{:error, :budget_exceeded}` from `check/2` within the 1,000 ms limit plus a
  small margin; after the call the caller has no new message, no new linked or
  monitored process, and its own heap did not grow by the worker's allocation.
  The heap limit is shown through the worker's `@doc false` runner with a
  function that allocates beyond 4,194,304 words before the time limit: it is
  killed and reported as an overrun, and the caller survives.
- Existing `build/2` and `check/3` tests pass unchanged.
- Negative controls (recorded and reverted): remove the in-place cycle check,
  and the cyclic-refusal tests fail (JSV 0.28.1 builds those schemas); run
  JSV in the caller instead of the worker, and the fan-out case exceeds its
  deadline.
- Run `mix test pieces/core/payload-schema/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report commands
  and exit codes. Require a green exact-head hosted `check-piece`, the
  independent review of `AGENTS.md` section 6 at full depth (untrusted input),
  and the automated review pass (or authorized replacement) before the merge
  queue.
