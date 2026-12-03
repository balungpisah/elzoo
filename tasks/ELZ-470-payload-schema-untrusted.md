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
`pieces/core/payload-schema/lib/elzoo/payload_schema/untrusted.ex`.

**Governing rule.** Every schema the checker accepts is validated as its
canonical copy (below), and that copy validates every value as JSV 0.28.1
validates it against the original schema. Where JSV would refuse the
original, or where the original's meaning is ambiguous (two readings of a
reference, of a resource URI or of a scope), the checker refuses. The
refusals below are the cases of this rule; a seeded differential test checks
it against JSV on generated schemas.

- `build(schema, opts \\ [])` returns `{:ok, checked}`, `{:error,
  :invalid_schema}`, or `{:error, :budget_exceeded}` when the worker below
  hits its work, heap or backstop bound. `checked` is opaque and
  caller-owned, as for `build/2`. Before JSV sees the schema it refuses
  (`:invalid_schema`), in these refusal classes (each test names the class
  through a `@doc false` `explain/1`):
  - `:shape` and `:json`: a value that is not a non-struct map with UTF-8
    string keys, or a schema whose values are not JSON values (null,
    booleans, integers, finite floats, UTF-8 strings, proper lists, such
    maps), or container depth over 64 (root container depth 1; only maps and
    lists count).
  - `:size`: a compact JSON encoding over 1,048,576 bytes. The byte bound is
    above the largest schema a ready caller compiles today (the
    `integration/ai-text-openai` test fixture
    `test/fixtures/openai/responses.schema.json`, 87,653 bytes compact, built
    through `Elzoo.AiText.Schema.build/1`); a caller with a tighter input bound
    keeps it.
  - `:dialect`: a root `$schema` other than absent,
    `https://json-schema.org/draft/2020-12/schema` (with or without `#`),
    `http://json-schema.org/draft-07/schema` or
    `https://json-schema.org/draft-07/schema` (each with or without `#`; the
    `https://` draft-07 spelling is handed to JSV as the `http://` one, the
    same dialect). Draft-04, draft-06, 2019-09, the unversioned
    `http(s)://json-schema.org/schema` and every other value are refused
    rather than read under another dialect's keyword meanings.
  - `:refs`, anywhere in the document (literal data and property or
    definition names included):
    - an `$anchor`, `$dynamicAnchor`, `$dynamicRef`, `$recursiveRef` or
      `$recursiveAnchor` key;
    - a `$schema` key below the root, including a property or definition
      named `$schema` (JSV would switch the dialect of that subschema);
    - a `$id` key whose value is not a string or contains `#` (a draft-07
      plain-name anchor);
    - a `$ref` key whose value is not `#` or `#/` followed by a JSON Pointer
      in its URI fragment form (RFC 6901 section 6: percent-decode the
      fragment, split on `/`, then `~1` is `/` and `~0` is `~`; array indices
      are canonical decimals). `#/` alone (the member named "", which JSV
      reads as the root) and a `~` not followed by `0` or `1` are refused.
      JSV 0.28.1 splits first and percent-decodes last, so a pointer that the
      two orders read differently (a percent-encoded `~` or `/`, such as
      `#/$defs/a%7E1b`) is ambiguous and refused; `#/$defs/x%20y` and
      `#/$defs/a~1b` read the same both ways and resolve;
    - a `$ref`, `$id` or `$schema` key anywhere inside the value of a `const`
      or `enum` keyword. Only the keyword counts: a property, pattern property
      or definition merely named `const` or `enum` (a key of `properties`,
      `patternProperties`, `$defs`, `definitions`, `dependentSchemas` or
      draft-07 `dependencies`) is a schema like any other, and its `$ref` is
      resolved and followed.
  - `:ids`:
    - a `$id` that JSV would not register as written: an absolute `$id` that
      is not already in its parsed and reserialised form (for example
      `HTTPS://example.invalid/v`); a relative `$id` below the root with no
      enclosing base, under a relative root `$id`, or under a base without an
      authority (`urn:`, `tag:`, `mailto:`). A relative `$id` under a base
      with an authority is resolved with `URI.merge/2`. A relative root `$id`
      with no authority (for example `CreateIssueInput`, as tool schemas use)
      is **accepted** as an opaque key, as JSV builds it; a network-path root
      `$id` (`//example.invalid/tool`, an authority without a scheme) is
      refused, because JSV's own namespace merge fails on it;
    - two subschemas that register the same resource URI with different
      content; an equal second copy is accepted (a bundler can inline one
      `$id` definition twice), except in draft-07 when the copy has a
      sibling `$ref`, which is refused because JSV keeps one cached copy whose
      `$ref` resolves against only one of the enclosing resources. The same
      relative `$id` under two different resources resolves to two URIs and is
      fine.
    `$id` is accepted, not refused outright, because ready
    `integration/ai-text` callers send nested `$id` schemas that their
    provider then judges
    (`pieces/integration/ai-text-google/test/elzoo/ai_text_google_test.exs`,
    the G3 cases with `"$id" => "https://example.invalid/inner"`).
  - `:targets`: a `$ref` (at a schema position or inside other literal data
    such as `default` or `examples`) whose pointer does not resolve to a map or
    boolean in its resource (a subschema with a `$id` starts a new resource,
    and a `#...` reference below it resolves against that subschema; in
    draft-07 a `$ref` beside a nested `$id` resolves against the enclosing
    resource when that resource has a `$id` of its own, and against the
    sibling `$id` otherwise, as `JSV.Vocabulary.V7.Core` reads it; no document
    is fetched); and a `$ref` whose resolved target is a name map itself
    rather than one of its schemas, for example `#/properties` or `#/$defs`
    (the value of one of the name-map keywords above at a keyword position;
    the validator would read its names as keywords). A target one level
    further down (`#/properties/x`) is a schema and is fine.
  - `:cycle`: an in-place reference cycle, a cycle in the graph whose edges go
    from a subschema to each subschema it applies to the *same* instance, that
    is the target of its `$ref` and its `allOf`/`anyOf`/`oneOf` items, `not`,
    `if`, `then`, `else`, the values of `dependentSchemas`, and the schema
    values of draft-07 `dependencies`. `{"$ref":"#"}`,
    `{"allOf":[{"$ref":"#"}]}` and `a -> b -> a` through `definitions` or
    `$defs` are such cycles. A reference that is reached only through a
    keyword that descends into the instance (`properties`, `items`,
    `prefixItems`, `additionalProperties`, `patternProperties`, `contains`,
    `propertyNames`, `unevaluated*`, ...) is not, so recursive tree schemas
    such as `{"type":"object","properties":{"child":{"$ref":"#"}}}` stay
    accepted. The search visits each subschema at most once (depth-first,
    finished nodes marked), so the scan is linear in the schema size; only the
    validation of an acyclic fan-out schema can be exponential, and the work
    bound stops it.
  - `:budget`: the worker overran a bound (`{:error, :budget_exceeded}`).

  Possible over-refusals of a schema that JSV accepts are stated, not fixed:
  the walk counts every `$id` outside `const` and `enum` data, literal data
  such as `examples` or unknown-keyword data included; below an absolute base
  `URI.merge/2` normalises dot segments, so `x/../b` and `b` are one URI to
  the walk while JSV keeps them apart; an `$id` with an explicit default port
  (`https://example.invalid:443/v`); and a pointer with a percent-encoded `~`
  (`%7E`) that is not an escape.

  **Canonical copy.** JSV never resolves a reference string itself. The scan
  and `JSV.build/2` (with `resolver: [], formats: false, atoms: false,
  warnings: :silence`) run in the worker below on a copy of the schema in
  which every `$id` is removed and every `$ref` is replaced by the canonical
  root pointer of the target the scan resolved (each segment
  `~0`/`~1`-escaped, then percent-encoded except unreserved characters), so
  the validator follows exactly the edges that the cycle scan checked. The
  value of a `const` or `enum` keyword is copied unchanged.
- `check(checked, value, opts \\ [])` returns `:ok`, `{:error,
  :schema_mismatch}` or `{:error, :budget_exceeded}`. `JSV.validate/3`
  (`cast: false`) runs in the worker; the caller keeps its original value.
  Anything other than a value from `build/1`, and an exception inside JSV, is
  `{:error, :schema_mismatch}`.
- Options of `build` and `check`: one, `backstop_ms` (default 30,000, at least
  1,000 and at most 600,000); any other option, and any other value, raises
  `ArgumentError`, so nothing else (no test hook) is reachable through them.
- `limits()` returns the bounds and the default backstop:
  `%{max_bytes: 1_048_576, max_depth: 64, heap_words: 4_194_304,
  max_reductions: 20_000_000, backstop_ms: 30_000}`.
- The worker: a fresh process started by the guard below and linked to it,
  bounded by the work it does, not by how busy the node is:
  - **Work:** the caller samples the worker's reduction count every 5 ms while
    it waits, and kills it past 20,000,000 reductions. The worker checks its
    own reduction count against the same bound before it answers, so work
    past the bound between two samples is an overrun, never a result. A
    saturated node slows the worker but does not change its reduction count,
    so an ordinary schema is not refused because the node is busy.
  - **Memory:** `:max_heap_size` of 4,194,304 words (`kill: true`,
    `error_logger: false`, `include_shared_binaries: true`). The heap budget
    counts the worker's copy of the schema, so a schema well under the byte
    bound can still be `:budget_exceeded`.
  - **Wall clock, as a backstop only:** `backstop_ms`, for a worker that is
    starved or blocked without doing work. The worker arms its own
    `:timer.kill_after/2` for the same backstop.
  - **Lifecycle:** the caller first starts a guard (unlinked, monitored); the
    guard monitors the caller and only then starts the worker linked to
    itself, so no worker runs without a guard. The worker answers with its
    exit reason, so the guard forwards an answer only after the worker has
    ended. If the caller dies, the guard kills the worker and ends. If
    anything raises in the caller after the guard started, the caller stops
    the guard (which kills the worker and waits for its exit) and waits for
    it before raising on.

  The caller returns only after the guard's `:DOWN`, so when `build` or
  `check` returns, the worker and the guard have both ended on every path
  (answer, work bound seen by the caller or by the worker, backstop, heap,
  crash), and no process, message or monitor is left. A worker killed by any of these
  bounds is `{:error, :budget_exceeded}` from `build` and `check`. The bounds
  cover one call's worker reductions, heap and backstop wall time, not the
  scheduler time other processes lose while it runs, nor the copy of the
  schema and value into the worker. No logs or telemetry are emitted.

Update `pieces/core/payload-schema/piece.json` (`files`, `contract`, `limits`,
`grounding`, and the `operations` Config and Control texts, which now mention
the work bound, the `backstop_ms` option and the short-lived worker), `pieces/core/payload-schema/README.md`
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
  root has one are `{:error, :invalid_schema}`; `~0`/`~1`, array-index and
  percent-encoded pointers that both decoding orders read the same
  (`#/$defs/x%20y`, `#/$defs/a~1b`) resolve, while `#/$defs/a%7E1b`, `#/`
  alone and a `~` not followed by `0` or `1` are refused.
- Further refusals, each named by its class through `explain/1`: a `$schema`
  key below the root (also a property named `$schema`), a `$ref`, `$id` or
  `$schema` inside the value of a `const` or `enum` keyword, a `$ref` to a
  name map itself (`#/properties`, `#/$defs`), an absolute `$id` not in
  reserialised form (`HTTPS://example.invalid/v`), a relative `$id` below the
  root with no base or under a base without an authority, a network-path root
  `$id`, two subschemas that register the same resolved `$id` with different
  content, and in draft-07 an equal copy with a sibling `$ref`. Accepted: a
  property or definition named `const` or `enum` (resolved as a schema),
  `#/properties/x`, two equal subschemas with the same `$id`, and a relative
  root `$id` such as `CreateIssueInput`.
- Canonical copy and differential: the schema handed to JSV has no `$id` and
  every `$ref` is the canonical root pointer of the target that the scan
  resolved. A seeded differential test over generated schemas shows that every
  accepted schema is one JSV builds, that every instance gets the same answer
  from the canonical copy as from JSV on the original, and that every schema
  the checker refuses while JSV builds the original falls into one of the
  named refusal classes.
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
  returns `{:error, :budget_exceeded}` by the work bound (20,000,000
  reductions), well before the backstop; no log is written and no process is
  left. Work that crosses the bound between two samples is an overrun, not a
  result (the worker's own check before it answers). An ordinary schema of
  300 properties builds while the node is saturated by busy processes,
  because the bound counts the worker's reductions, not wall time. The heap
  limit is shown through the worker's `@doc false` runner with a function that
  allocates beyond 4,194,304 words: it is reported as an overrun, no message is
  left in the caller, and a following small run returns its result. A worker
  blocked without doing work is ended by `backstop_ms`; a caller that dies
  during a call leaves no worker behind, nor its guard, also when it is
  killed right after the guard started, after the worker is known, or while
  sampling; `run/2` does not return while its guard is alive, on the answer
  and on the overrun path (shown by holding the guard before it ends); a
  raise in the caller at any of those steps leaves no worker, guard, monitor
  or message; an option other than `backstop_ms` raises `ArgumentError`. `backstop_ms` 999, 600,001 and a
  non-integer raise `ArgumentError`; 1,000 and 600,000 are accepted; the
  default is 30,000.
- Existing `build/2` and `check/3` tests pass unchanged, and so do the tests
  of every ready Piece that depends on `core/payload-schema`.
- Negative controls (recorded and reverted): remove the in-place cycle check,
  and the cyclic-refusal test fails (JSV 0.28.1 builds those schemas); run
  JSV validation in the caller instead of the worker, and the fan-out case
  exceeds its deadline; remove the worker's own reduction check before it
  answers, and the crossing-the-bound case returns a result.
- Run `mix test pieces/core/payload-schema/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report commands
  and exit codes. Require a green exact-head hosted `check-piece`, the
  independent review of `AGENTS.md` section 6 at full depth (untrusted input),
  and the automated review pass (or authorized replacement) before the merge
  queue.
