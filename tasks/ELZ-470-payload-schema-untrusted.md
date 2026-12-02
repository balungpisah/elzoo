# ELZ-470 — core/payload-schema: bounded checker for untrusted JSON Schemas

- Dependencies: ELZ-416

## Outcome and scope

Reporting issue: #1113 (structural part, shared prerequisite of ELZ-471,
ELZ-472 and ELZ-493).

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
Port. Every ready Piece that checks a schema it does not own then moves onto
it in its own task: `integration/mcp-client` (ELZ-471), `integration/ai-text`
(ELZ-472) and `workflow/tool-registry` (ELZ-493, which builds and checks the
untrusted MCP descriptor schemas that `workflow/agent-loop` uses).
`Elzoo.PayloadSchema.build/2` and `check/3` stay unchanged.

Declined: `integration/mcp-server`, which #1113 names, gets no task. It
builds and checks only its bots' `start_schema`
(`pieces/integration/mcp-server/lib/elzoo/mcp_server.ex`: the `bots` Need at
line 179, `PayloadSchema.build/2` at line 187, `PayloadSchema.check/3` at
line 102). Those schemas come from the host's own `bots` Need (README
`- bots:` interface item), not from a remote server or a tenant, so they are
host-approved, which is the documented Contract of `build/2`. mcp-server
publishes them as `inputSchema` but never reads an MCP client's schema.

New module `Elzoo.PayloadSchema.Untrusted` in
`pieces/core/payload-schema/lib/elzoo/payload_schema/untrusted.ex`:

- `build(schema)` returns `{:ok, checked}`, `{:error, :invalid_schema}`, or
  `{:error, :budget_exceeded}` when the budget worker below overruns.
  `checked` is opaque and caller-owned, as for `build/2`. It refuses
  (`:invalid_schema`), before JSV sees the schema:
  - a value that is not a non-struct map with UTF-8 string keys, or a schema
    whose values are not JSON values (null, booleans, integers, finite floats,
    UTF-8 strings, proper lists, such maps);
  - a schema whose compact JSON encoding is over 1,048,576 bytes, or whose
    container depth is over 64 (root container depth 1). The byte bound is
    above the largest schema a ready caller compiles today (the
    `integration/ai-text-openai` test fixture
    `test/fixtures/openai/responses.schema.json`, 87,653 bytes compact, built
    through `Elzoo.AiText.Schema.build/1`); a caller with a tighter input bound
    keeps it. The heap budget counts the worker's copy of the schema, so a
    schema well under the byte bound can still be `:budget_exceeded`;
  - a root `$schema` other than absent,
    `https://json-schema.org/draft/2020-12/schema` (with or without `#`),
    `http://json-schema.org/draft-07/schema` or
    `https://json-schema.org/draft-07/schema` (each with or without `#`). JSV
    0.28.1 builds only 2020-12 and the `http://` draft-07 spelling, so the
    `https://` draft-07 spelling is handed to JSV as the `http://` one (the
    same dialect). Draft-04, draft-06, 2019-09, the unversioned
    `http(s)://json-schema.org/schema` and every other value are refused
    rather than read under another dialect's keyword meanings;
  - anywhere in the document, an `$anchor`, `$dynamicAnchor`, `$dynamicRef`,
    `$recursiveRef` or `$recursiveAnchor` key; a `$id` that is not a string or
    that contains `#` (a draft-07 plain-name anchor); or a `$ref` whose value
    is not `#` or `#/` followed by a JSON Pointer (RFC 6901, with `~0`/`~1`
    and percent-decoding of the fragment). The scan is conservative: it also
    looks inside literal data and at property names;
  - a `$ref` whose pointer does not resolve to a map or boolean in its
    resource: a subschema with a `$id` starts a new resource, and a `#...`
    reference below it resolves against that subschema, as JSV resolves it (no
    document is fetched; a reference by the `$id` URI itself is not local and
    is refused above). `$id` is accepted, not refused, because ready
    `integration/ai-text` callers send nested `$id` schemas that their provider
    then judges (`pieces/integration/ai-text-google/test/elzoo/ai_text_google_test.exs`,
    the G3 cases with `"$id" => "https://example.invalid/inner"`);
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
    The search visits each subschema at most once (depth-first, finished
    nodes marked), so the scan is linear in the schema size; only the
    validation of an acyclic fan-out schema can be exponential, and the
    budget stops it.
  The scan and `JSV.build/2` (with `resolver: [], formats: false, atoms:
  false, warnings: :silence`) run in the budget worker below.
- `check(checked, value)` returns `:ok`, `{:error, :schema_mismatch}` or
  `{:error, :budget_exceeded}`. `JSV.validate/3` (`cast: false`) runs in the
  budget worker; the caller keeps its original value. Anything other than a
  value from `build/1`, and an exception inside JSV, is `{:error,
  :schema_mismatch}`.
- `limits()` returns the fixed budgets `%{max_bytes: 1_048_576, max_depth: 64,
  heap_words: 4_194_304, time_ms: 1_000}`.
- Budget worker: a fresh process started with `spawn_monitor` (not linked),
  with `:max_heap_size` of 4,194,304 words (`kill: true`, `error_logger:
  false`, `include_shared_binaries: true`) and a wall-clock limit of 1,000 ms
  after which the caller kills it. The caller receives only the result term,
  flushes the monitor message and leaves no process and no message behind. A
  worker killed by either limit is `{:error, :budget_exceeded}` from both
  `build/1` and `check/2`. Budgets are fixed, not options. No logs or
  telemetry are emitted.

Update `pieces/core/payload-schema/piece.json` (`files`, `contract`, `limits`,
`grounding`, and the `operations` Config and Control texts, which now mention
the fixed budget and the short-lived worker), `pieces/core/payload-schema/README.md`
(a section for the new operation; the trust/limits text that now distinguishes
host-approved `build/2` from the bounded untrusted operation and names the
callers above and the mcp-server decline; the "Pinned validator fit" table
loses its `Snapshot` column, which described `Elzoo.McpClient.Snapshot.check/3`,
was never test-backed and would go stale when `integration/mcp-client` adopts
this checker; and a `## Changes` entry: a new additive operation, nothing
changes for existing callers, nothing to move). Update the `reason` of the
`core/payload-schema` row in `registry/catalogue.json`, which says today that
"ready integration/ai-text (jsv) and integration/mcp-client (ex_json_schema)
keep their own validators and results": write that
`Elzoo.PayloadSchema.Untrusted` is the bounded checker for schemas a caller
does not own and that mcp-client, ai-text and tool-registry move onto it in
their own tasks and keep their own results. That text stays true in every
merge order of ELZ-471, ELZ-472 and ELZ-493. Then the index files
(`docs/plans/release-plan.json` `manifest_sha256` and `note` equal to
`contract`, plus generated views).

Paths: `pieces/core/payload-schema/**`, the `core/payload-schema` row of
`registry/catalogue.json` (`reason` only), its `entries` row in
`docs/plans/release-plan.json` (keeping primary `job`), and the generated index
files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New
external dependencies: none (JSV 0.28.1 and Jason are already providers).

## Acceptance

- Cyclic refusals: `build/1` returns `{:error, :invalid_schema}` promptly for
  `{"$ref":"#"}`, `{"allOf":[{"$ref":"#"}]}`, `{"anyOf":...}`, `{"oneOf":...}`,
  `{"not":{"$ref":"#"}}`, `if`, `then` and `else` cycles, `dependentSchemas`
  and draft-07 `dependencies` cycles, a two-node `definitions` cycle
  (`{"definitions":{"a":{"$ref":"#/definitions/b"},"b":{"$ref":"#/definitions/a"}},"$ref":"#/definitions/a"}`),
  a `$defs` pair reached through a property, and an `allOf` self-reference
  under a property; each test runs in a monitored process with a deadline, so
  a regression fails instead of hanging the suite.
- No over-refusal: recursive schemas that descend into the instance (a
  `properties` self-reference to `#`, an `items` tree through `$defs`) and a
  non-cyclic in-place DAG (two references to one definition) build and
  validate both a matching and a non-matching value correctly; an ordinary
  object schema behaves as JSV does and the caller's value is unchanged.
- Reference refusals: remote `$ref`, `jsv:module:` `$ref`, a non-string
  `$ref`, `$anchor`, `$dynamicRef`, `$dynamicAnchor`, `$recursiveRef`, a `$id`
  containing `#` or not a string, an anchor `$ref` (`#foo`), an unresolvable
  pointer, a pointer to a non-schema value, a non-canonical array index, and
  `#/$defs/a` inside a nested `$id` resource that has no such entry while the
  root has one are `{:error, :invalid_schema}`; `~0`/`~1`, percent-encoded and
  array-index pointers resolve.
- `$id` scoping: in a schema whose root and a nested `$id` subschema both
  define `$defs/a` with different types, a reference inside the nested
  resource validates against its own `a` and one outside against the root's;
  a root `$id` builds; an in-place cycle inside a nested resource is refused.
- Dialects: absent, 2020-12 (with and without `#`) and draft-07 in both
  spellings (with and without `#`) build and validate; draft-04, draft-06,
  2019-09, the unversioned `http://json-schema.org/schema#` and
  `https://json-schema.org/schema`, `http://json-schema.org/draft-07/schemaXYZ`,
  an unknown URI and a non-string are refused.
- Size and depth: a schema over 1,048,576 encoded bytes and one deeper than
  64 are refused; one at each bound builds. The byte and depth checks run
  inside the budget worker after the schema is copied there, so a schema whose
  copy or encoding exceeds the heap budget is `{:error, :budget_exceeded}`
  before its byte count is known (about 1.6 MB of small nested objects is,
  in the test), while a schema over the byte bound that fits the heap is
  `{:error, :invalid_schema}`.
- Budget: an acyclic schema with exponential in-place fan-out (30 `$defs`
  levels, each `allOf` two references to the next) builds, and `check/2`
  returns `{:error, :budget_exceeded}` after at least the 1,000 ms limit and
  within it plus 1,000 ms; no log is written and no process is left. The heap
  limit is shown through the worker's `@doc false` runner with a function that
  allocates beyond 4,194,304 words: it is reported as an overrun before the
  time limit, no message is left in the caller, and a following small run
  returns its result.
- Existing `build/2` and `check/3` tests pass unchanged, and so do the tests
  of every ready Piece that depends on `core/payload-schema`.
- Negative controls (recorded and reverted): remove the in-place cycle check,
  and the cyclic-refusal test fails (JSV 0.28.1 builds those schemas); run
  JSV validation in the caller instead of the worker, and the fan-out case
  exceeds its deadline.
- Run `mix test pieces/core/payload-schema/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report commands
  and exit codes. Require a green exact-head hosted `check-piece`, the
  independent review of `AGENTS.md` section 6 at full depth (untrusted input),
  and the automated review pass (or authorized replacement) before the merge
  queue.
