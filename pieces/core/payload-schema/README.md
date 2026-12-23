# core/payload-schema

Check a JSON payload at a Port without replacing the payload or exposing
validator diagnostics. The missing policy is Port binding and the bounded,
redacted result; JSV owns schema compilation and validation.

## Interface and Contract

`Elzoo.PayloadSchema.build(port, schema)` returns `{:ok, checked_schema}` or
`{:error, :invalid_port | :invalid_schema}`. The schema is a host-approved,
decoded JSON Schema object: no modules, callbacks, structs or raw JSON document.
The opaque immutable value belongs to the caller; do not inspect, forge or
persist its internals. Only values from `build/2` are admitted to `check/3`.

`Elzoo.PayloadSchema.check(checked_schema, port, payload)` returns `:ok`,
`{:error, :invalid_port | :port_mismatch | :version_mismatch | :invalid_payload |
:too_large | :too_deep | :validation_failed}`, or
`{:error, {:violations, list}}`.

Both calls reuse `Elzoo.Port.decode/1` for its exact four-field string-keyed
map. Checks compare direction and schema ID, then the positive version, before
inspecting the payload. Direction/schema ID disagreement is `:port_mismatch`;
unequal versions are `:version_mismatch`. Local Port IDs do not bind: different
named Ports may share the same direction/schema pair. Input and output remain
separate bindings. There is no fallback, registry or latest-version guess.

Payloads are null, booleans, integers, finite floats, UTF-8 strings, proper
lists, and non-struct maps with UTF-8 string keys. No atom-key conversion or
automatic parsing: a binary is a string, not a JSON document. Representation
and nesting are checked before Jason encodes, and size before JSV validates.
Default compact encoding must be at most **65,536 bytes**, inclusive. Container
depth is at most **32**, inclusive: scalar root depth is 0, and each map/list
adds 1, including the root container. The first container beyond 32 is refused
before descending into it. Limits are fixed, not options.

Unknown fields pass or fail as the schema declares; they never disappear.
No defaults, coercions or codec are supplied. JSV can return `{:ok, 3}` for
integer-schema `3.0` even with `cast: false`; this checker discards that value
and returns only `:ok`, leaving the caller's original value intact.

Each violation is exactly `%{path: segments, code: :schema_mismatch}`. At most
16 entries are returned, with paths of at most 32 segments. Root is `[]`;
every object key becomes `:key`, including declared names; array indices stay
nonnegative integers. A property inside the first element of a root property's
array has `[:key, 0, :key]`. These are structural paths, **not dereferenceable
JSON Pointers**; repetitions are possible. There is no exhaustive-list,
total-count or ordering guarantee. Truncation never converts failure to success.
If an admitted result cannot be produced, the result is `:validation_failed`.
No library messages, raw errors, exceptions, payload fragments, key names,
schema locations or required/additional-property arguments are returned.
No logs or telemetry are emitted.

## Untrusted schemas

`Elzoo.PayloadSchema.Untrusted` checks a decoded JSON Schema that the caller
does **not** own, for example a tool `inputSchema` announced by a remote MCP
server, a tool schema copied from one into a model request, or a model
output's requested schema. It is not bound to a Port and does not change
`build/2` or `check/3`.

**Governing rule.** Every schema the checker accepts is validated as its
canonical copy (below), and that copy validates every value as JSV
validates it against the original schema. The checker translates the HTTPS
spelling of draft-07 to the HTTP spelling that JSV recognizes. Apart from
that spelling, the checker refuses where JSV would refuse the original or
its meaning is ambiguous (two readings of a reference, resource URI or
scope). The rules
below are the cases of this rule; a seeded differential test
(`differential: an accepted schema is one JSV builds, and every instance
agrees`) checks it against JSV on generated schemas.

`Elzoo.PayloadSchema.Untrusted.build(schema)` returns `{:ok, checked}`,
`{:error, :invalid_schema}`, or `{:error, :budget_exceeded}` on a work,
heap or backstop overrun or an external kill of either process. Both `build/2` and
`check/3` of this module take one option, `backstop_ms` (default 30,000, at
least 1,000 and at most 600,000); any other option, and any other value, raises
`ArgumentError`. There is no other option, so nothing else (no test hook) is
reachable through them. `checked` is opaque and caller-owned, as for
`build/2`. Before JSV sees the schema, `build/1` refuses:

- anything that is not a non-struct map whose keys are UTF-8 strings and whose
  values are JSON values (null, booleans, integers, finite floats, UTF-8
  strings, proper lists, such maps);
- a compact JSON encoding over **1,048,576 bytes**, or container depth over
  **64** (root container depth 1; only maps and lists count, so a scalar
  inside a container at depth 64 is fine); a caller with a tighter input bound keeps
  it (for example `integration/mcp-client`'s descriptor bound);
- a root `$schema` other than absent,
  `https://json-schema.org/draft/2020-12/schema` (with or without a trailing
  `#`) or `http://json-schema.org/draft-07/schema` (with or without a trailing
  `#`; the `https://` spelling of draft-07, which JSV does not know, is
  handed to JSV as the `http://` spelling, the same dialect). A root
  `$schema` of draft-04, draft-06, 2019-09 or any other value is refused: its
  keywords can be read with a different meaning by a 2020-12 or draft-07
  validator, so it is not guessed. A `$schema` key anywhere below the root is
  refused too, including a property or definition named `$schema`: JSV would
  switch the dialect of that subschema;
- in draft-07, a subschema with a list-valued `prefixItems` beside `items`
  (in map, list or boolean form). Draft-07 has no `prefixItems`, but JSV
  lets its draft-07 vocabulary fall back to the 2020-12 one, whose
  `prefixItems` replaces the draft-07 array check
  (`JSV.Vocabulary.V202012.Applicator` `finalize_items/1`), so `["wrong"]`
  passes `items` of type integer. A `prefixItems` alone, or one that is not
  a list (JSV registers no validator for it), is ignored, as draft-07 reads
  it, and is accepted when JSV builds it; a malformed list (one that is not a
  list of schemas) is refused by JSV's own build (`:jsv_copy`). Both rules
  look into the values of keywords JSV ignores, such as an `x-` extension or
  a non-list `prefixItems`, so a guarded shape inside such a value is refused
  although JSV would ignore it, a deliberate over-refusal. Their walks differ
  only in literal data, into which no pointer may point: this rule skips
  `const`, `enum`, `default` and `examples` data; the name-map rule's walk
  also descends into `default` and `examples` data (where a `$id` is refused
  anyway), and the values of `const` and `enum` have their own check, which
  refuses a `$ref`, `$id` or `$schema` key inside them. The same
  fallback makes JSV apply the 2020-12 `dependentSchemas` and
  `dependentRequired` under draft-07, which is stricter than draft-07 (which
  ignores them), and leaves `minContains`, `maxContains` and `unevaluated*`
  unenforced there; the checker does not refuse these, and validates them as
  JSV does;
- a `$ref` whose target lies inside the value of a `const`, `enum`,
  `default` or `examples` keyword (not a property of that name): JSV builds
  such a target as a schema, while the other rules do not walk that data as
  one;
- anywhere in the document (literal data and property or definition names
  included), an `$anchor`, `$dynamicAnchor`, `$dynamicRef`, `$recursiveRef` or
  `$recursiveAnchor` key; an `x-jsv-cast` or `jsv-cast` key (JSV's Elixir cast
  extension, not a JSON Schema keyword: `JSV.build/2` loads the module such a
  key names and calls its `__jsv__/2` with the schema's arguments, whatever
  the build options); a `$id` key whose value is not a string or contains
  `#` (a draft-07 plain-name anchor); and a `$ref` key whose value is not `#`
  or `#/` followed by a JSON Pointer in its URI fragment form (RFC 6901
  section 6: percent-decode the fragment, split on `/`, then `~1` is `/` and
  `~0` is `~`; array indices are canonical decimals). JSV splits first
  and percent-decodes last, so a pointer that the two orders read differently
  (a percent-encoded `~` or `/`, such as `#/$defs/a%7E1b`) is ambiguous and
  refused; `#/$defs/x%20y` and `#/$defs/a~1b` read the same both ways and are
  fine. `#/` alone (the member named "", which JSV reads as the root) and a
  `~` not followed by `0` or `1` are refused;
- a member named `$id` or `$ref` of a name map (`properties`,
  `patternProperties`, `$defs`, `definitions`, `dependentSchemas`,
  `dependencies` in either dialect, and `dependentRequired`), whatever its
  value. This is a reserved-name policy that closes a demonstrated
  disagreement. A string `$id` member was read as the map's identity and
  dropped from the copy. JSV refuses that original under `properties`,
  `patternProperties` and `dependentSchemas`; under `dependentRequired` it
  builds it and raises when it validates an object with a `$id` property;
  under `$defs` or `definitions` it can accept an unused string member. A
  string `$ref` member was rewritten as a reference in the copy, or refused by
  JSV's own build. A schema-valued member of either name was already refused
  (as a `$id` that is not a string, or a `$ref` that is not a pointer);
- a `$ref`, `$id` or `$schema` key anywhere inside the value of a `const` or
  `enum` keyword. Only the keyword counts: a property, pattern property or
  definition merely named `const` or `enum` (a key of `properties`,
  `patternProperties`, `$defs`, `definitions`, `dependentSchemas` or
  `dependencies`) is a schema like any other, and its `$ref` is
  resolved and followed;
- a `$id` anywhere inside the value of the `examples` keyword (only the
  keyword counts, as for `const` and `enum`: a property named `examples` is a
  schema). JSV does not register a `$id` inside `examples` data, but a
  pointer into that data takes its namespace from the `$id`, so `JSV.build/2`
  refuses such a schema when a `$ref` points into it; the checker refuses the
  `$id` there whether or not a `$ref` does;
- in draft-07, a subschema whose `items` is a list and whose `additionalItems`
  holds a `$id`: JSV builds that `additionalItems` as an alias, and its
  array check then validates no element at all, not even the `items` prefix,
  while the canonical copy (no `$id`) validates them. A map-valued `items` is
  not affected (JSV ignores `additionalItems` then, and the copy does too);
- a `$id` that JSV would not register as written: an absolute `$id` that is
  not already in its parsed and reserialised form (for example
  `HTTPS://example.invalid/v`, which JSV registers raw but resolves through
  `https://...`), and a relative `$id` below the root with no enclosing base,
  under a relative root `$id`, or under a base without an authority (`urn:`,
  `tag:`, `mailto:`; JSV refuses that merge). A relative `$id` under a base
  with an authority (`https://...`, `file://...`) is resolved with
  `URI.merge/2`. A relative root `$id` with no authority (for example
  `CreateIssueInput`, as tool schemas use) is accepted as an opaque key, as JSV
  builds it; a network-path root `$id` (`//example.invalid/tool`, an authority
  without a scheme) is refused, because JSV's own namespace merge fails on it;
- two subschemas that register the same resource URI with different content;
  a second subschema with an already registered URI is accepted only when it
  is equal to the first (a bundler can inline one `$id` definition twice; JSV
  accepts equal content and refuses different content). In draft-07 an
  equal copy that has a sibling `$ref` is refused as well: JSV keeps one
  cached copy, whose `$ref` resolves against only one of the enclosing
  resources. The same relative `$id` under two different resources resolves
  to two URIs and is fine. The walk can refuse an unusual schema that JSV
  accepts: it counts every `$id` outside `const`, `enum` and `examples` data
  (a `$id` inside `examples` is refused, above), and below an absolute base
  `URI.merge/2` normalises dot segments, so `x/../b` and `b` are one URI to
  the walk while JSV keeps them apart;
- a `$ref` whose resolved target is a name map itself rather than one of its
  schemas, for example `#/properties` or `#/$defs` (the value of one of the
  name-map keywords above at a keyword position): the validator would read its
  names, such as a property named `const`, as keywords. A target one level
  further down (`#/properties/x`, or a property literally named `properties`)
  is a schema and is fine;
- a `$ref` whose resolved target is the member named `""` of the root (a `#`
  reference inside a `$id` resource that sits at the root key `""`): the only
  pointer to it, `#/`, is the root to JSV, so no canonical copy can
  name it;
- a `$ref` (at a schema position or inside other literal data such as
  `default` or `examples`) whose pointer does not resolve to a map or boolean
  in its resource: a subschema with a `$id` starts a new resource, and a `#...`
  reference below it resolves against that subschema. In draft-07, a `$ref`
  beside a nested `$id` resolves against the enclosing resource instead when
  that resource has a `$id` of its own, and against the sibling `$id`
  otherwise, as JSV reads draft-07 (`JSV.Vocabulary.V7.Core`, which
  uses the parent namespace only when it is a URI). No document is
  fetched; a reference by the `$id` URI itself is not local and is refused
  above;
- an **in-place reference cycle**: a cycle in the graph whose edges go from a
  subschema to each subschema applied to the *same* instance: its `$ref`
  target, its `allOf`/`anyOf`/`oneOf` items, `not`, `if`, `then`, `else`, the
  values of `dependentSchemas`, and the schema values of draft-07
  `dependencies`. `{"$ref":"#"}`, `{"allOf":[{"$ref":"#"}]}` and an `a -> b ->
  a` pair through `definitions` or `$defs` are such cycles. A reference reached
  only through a keyword that descends into the instance (`properties`,
  `items`, `prefixItems`, `additionalProperties`, `patternProperties`,
  `contains`, `propertyNames`, `unevaluated*`, ...) consumes one level of a
  finite value, so recursive tree schemas such as
  `{"type":"object","properties":{"child":{"$ref":"#"}}}` stay accepted.

`Elzoo.PayloadSchema.Untrusted.check(checked, value, opts \\ [])` returns `:ok`,
`{:error, :schema_mismatch}` or `{:error, :budget_exceeded}`, and raises
`ArgumentError` on invalid options (`backstop_ms` is the only option, as for
`build/2`). Anything other than a value from `build/1` is
`{:error, :schema_mismatch}` once options are validated. The caller keeps its
original value; JSV runs with `cast: false`.

JSV never resolves a reference string itself. It builds a copy of the schema
in which every `$id` is removed and every `$ref` is replaced by the canonical
root pointer of the target the scan resolved (each segment `~0`/`~1`-escaped,
then percent-encoded except unreserved characters, which JSV decodes back to
the same segment). So the validator follows exactly the edges that the cycle
scan checked. The value of a `const` or `enum` keyword is copied unchanged
(it holds no `$ref` or `$id`, as above). Changing `$ref` and `$id` inside
other literal data has no effect on validation (`default` and `examples` are
annotations, unknown keywords are ignored).

The scan, `JSV.build/2` (same options as `build/2`) and `JSV.validate/3` run
in a fresh worker. The caller starts and monitors the worker and a guard.
Neither process links to the caller. The guard links to the worker, which
waits for that link before starting work.

- **Work:** The caller samples the worker's reduction count every 5 ms while it
  waits and kills it past **20,000,000 reductions**. The worker checks the same
  bound before it answers, so work that crosses the bound between two samples
  is still an overrun.
- **Memory:** The worker starts with a **4,194,304-word** `:max_heap_size` cap
  (shared binaries included, `kill: true`, no error log). The caller sends
  the inputs directly to the worker, including the schema on a build or the
  compiled schema and value on a check. Copying the message can temporarily
  exceed the cap before garbage collection enforces it. The worker collects
  garbage with the inputs live before it starts work. The collection can hold
  the input and space for the new heap at once, so an input below the cap
  can still exceed the budget. A list of 650,000 elements (1,300,000 words by
  `:erts_debug.flat_size/1`, under a third of the cap) passes the array check
  in the tests. Larger inputs may yield `{:error, :budget_exceeded}`. The
  exact cutoff depends on how ERTS sizes the heap. The caller's own copies
  stay outside the cap.
- **Wall clock:** `backstop_ms` (default **30,000 ms**, 1,000..600,000) is a
  backstop for a starved or blocked worker. The guard owns the backstop
  timer and kills the worker when it fires. ERTS cancels the timer when the
  guard ends. The caller also checks a wall-clock deadline while it waits.
- **Lifecycle:** The worker monitors the caller while it waits to start,
  including before the guard exists. The guard monitors the caller and
  kills the worker if the caller dies. The worker replies through its exit
  reason, and the guard forwards the answer. The caller waits for both
  monitor DOWN messages before returning. If the guard dies without an
  answer, the caller kills any remaining worker. If a raise, throw or
  catchable exit interrupts the call, the caller stops the
  processes, consumes their DOWN messages and drains any pending answer
  before propagating the original failure. The caller keeps its links and
  exit-trapping flag and the call leaves no message or monitor behind.

An external kill of the worker or guard returns `{:error, :budget_exceeded}`
from `build/2` and `check/3`. A failure handled inside the scan or JSV is an
`:invalid_schema` refusal or a schema mismatch. `limits/0` returns the
bounds and default backstop. The byte and depth limits apply to the schema
passed to `build/1,2`. No logs or telemetry are emitted.

The reference scan and the cycle search are linear in the schema size: the
search visits each subschema at most once (a depth-first search that marks
finished nodes), so the 30-level `allOf` fan-out is scanned in linear time and
only its validation is exponential. The cycle rule is syntactic: it removes every schema on which JSV or a
validator that follows references eagerly can recurse without consuming the
value. An acyclic schema can still be expensive (for example nested `allOf`
pairs that double the work at each level); the work bound stops it. The bounds
cover one call's worker reductions, heap and (as a backstop) wall time. They do not
measure the scheduler time other processes lose while the worker runs.

**Refusal classes.** Each refusal belongs to one rule above, and the tests
name it (`explain/1`, `@doc false`): `:shape` and `:json` (not plain JSON
data, or too deep), `:size`, `:dialect` (also a draft-07 `prefixItems` beside
`items`), `:refs` (reserved, anchor or
dynamic keys, and the cast keys `x-jsv-cast` and `jsv-cast`; a nested
`$schema`; keys inside `const` or `enum` data; a `$id` inside `examples`
data; a `$id` value that is not a string without `#`; a `$ref` that is not a
local, unambiguous JSON Pointer, or that targets `const`, `enum`, `default` or
`examples` data), `:ids` (an `$id` that JSV would not
register as written, a relative `$id` without a base, a conflicting
duplicate, a draft-07 `additionalItems` with a `$id` beside a list-valued
`items`), `:targets` (an unresolved pointer, a name-map target or the root
member `""`), `:cycle`, `:jsv_copy` (JSV refuses the canonical copy),
`:exception` (a raise inside the scan or JSV) and `:budget`. The
differential test asserts that every schema the checker refuses while JSV
builds the original falls into one of these classes. Known over-refusals of
this kind are rare: for example an `$id` with an explicit default port
(`https://example.invalid:443/v`, which JSV accepts but registers in another
spelling) and a pointer with a percent-encoded `~` (`%7E`) that is not an
escape.

## Reuse, trust and limits

JSV is used with `resolver: [], formats: false, atoms: false,
warnings: :silence` and `cast: false` validation. Default dialect is 2020-12;
explicit `$schema` must be `https://json-schema.org/draft/2020-12/schema`.
Local fragment references and the embedded standard meta-schema work.
Because JSV always appends its Embedded/Internal resolvers, `resolver: []`
alone does not exclude executable `jsv:module:` references. A recursive map/list
scan refuses every non-fragment `$ref`/`$dynamicRef` before build, including
module references. It conservatively refuses these reserved keys inside literal
schema data too. No custom resolver or vocabulary is accepted. `build/2`
refuses JSV's cast keywords `x-jsv-cast` and `jsv-cast` anywhere in the schema
before `JSV.build/2` runs (`{:error, :invalid_schema}`), preventing JSV from
loading a named module or calling its `__jsv__/2`; `build/2` still takes only
schemas the host owns (no Untrusted resource bounds).
`Elzoo.PayloadSchema.Untrusted` also refuses the cast keywords anywhere, so no
schema input it accepts reaches a module: JSV's cast vocabulary is loaded for
every build, and `atoms: false` only turns off JSV's own atom casts. Schema data
is host-approved, not unreviewed discovery data.

The host owns truthful identities, consistent schema meaning per ID/version
pair and approved schema complexity. There is no digest or global identity
registry. Bounds cover accepted data and returned results, **not** encoding
allocation, JSV error allocation, regex/schema complexity, CPU or memory. There
is no timeout, isolation or complexity engine. No injected runtime Need or
external I/O; no process, cache, persistence, effects or delivery guarantee.
Telemetry and Control are `not_applicable`; Config is `supported` per call only
(the Untrusted `backstop_ms` option; no hot reconfiguration).

`build/2` and `check/3` are for host-approved schemas; callers that check a
schema they do not own use `Elzoo.PayloadSchema.Untrusted`. Ready ai-text still
decides structured outputs/tool proposals; ready mcp-client still decides
pre-send admission. RC-52/RC-55 own disagreement outcomes. Each caller of a
schema it does not own (`integration/mcp-client`, `integration/ai-text`,
`workflow/tool-registry`) adopts the untrusted checker in its own task; their
results are decided there. `integration/mcp-server` keeps `build/2`: its bot
start schemas come from the host's `bots` Need, so they are host-approved.
`examples/elzoo/payload_schema.exs` checks values for module-function, recipe-node,
tool-argument and model-output roles through the same API with explicit input
and output bindings; it executes none of those boundaries.

## Pinned validator fit and evidence

The test `pinned validator fit cases and integer controls have the documented
divergence` exercises JSV with the settings above and ex_json_schema
using direct resolve/validate. `invalid` means validation refusal; all builds succeed except the stated Ex
dialect refusal. (An earlier revision of this table also had a column for the
repository-only `Elzoo.McpClient.Snapshot.check/3` probe; it was never
test-backed and was removed when the untrusted checker was added.
`integration/mcp-client` states its own validator.)

| Schema JSON | Payload JSON | JSV | Ex |
| --- | --- | --- | --- |
| `{"type":"integer"}` | `3` | valid | valid |
| `{"type":"integer"}` | `"3"` | invalid | invalid |
| `{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object"}` | `{}` | valid | UnsupportedSchemaVersionError at build |
| `{"type":"object","properties":{"ok":{"type":"integer"}},"unevaluatedProperties":false}` | `{"ok":1,"extra":2}` | invalid | valid |
| `{"type":"array","prefixItems":[{"type":"integer"}]}` | `["wrong"]` | invalid | valid |
| `{"type":"string","format":"email"}` | `"not-an-email"` | valid | invalid |
| `{"$id":"urn:example:payload","type":"object"}` | `{}` | valid | valid |

Integer control `3.0` validates in both; JSV returns integer `3`, which this
Piece discards. String `"3"` is refused, not coerced. Dialect differs at build;
unevaluated properties/prefix items omit `$schema` to expose defaults; JSV
disables format assertions. These finite
observations support JSV here, not a compatibility theorem or broad benchmark.

`test/elzoo/payload_schema_test.exs` covers declared types, malformed shapes,
local/reference refusal, unknown fields, size/depth boundaries, violation bound,
version/binding refusal, redaction and the checked example. Redaction uses
distinct value/dynamic/declared key sentinels (including `/` and `~`), captures
logs and traces telemetry execution during the calls. A temporary production
mutation retaining object keys makes that scenario fail; restored code passes.
Tests ground this boundary; Port's Cure policy and pinned validators/Jason are
upstream grounding, not a new Cure law or universal proof. No monitored runtime
claim is made.

## Consumption

Use `mix elzoo.take core/payload-schema --to ../my_app` and the existing source
copy/install/receipt checks. The closure includes `core/port` and its Cure build
support. Declare recorded providers from the install snippet: ex_json_schema
and telemetry are for copied tests, not production validation. The validator
comparison is repository-only.
The copied example/test paths follow the existing bundle layout.

The application owns one coordinated revision of `Elzoo.PayloadSchema` and the
Port modules. Redistributing libraries must rename modules/MFAs and the opaque
module tag, and deliberately rename/translate Port's erased `:Descriptor` tag.
No automatic namespace isolation is supplied. Source is Apache-2.0; pins and
upstream licenses are recorded in the catalogue. See [consuming](../../../docs/consuming.md).

## Changes

- ELZ-416 (2026-11-26): updated the JSV validator pin (from 0.27.0; see
  `registry/providers.json` for the current pinned version) with the same
  options; the Piece's tests pass on it. No code or API change.
- ELZ-470 (#1113, 2026-12-02): new additive operation `Elzoo.PayloadSchema.Untrusted`
  (`build/1,2`, `check/2,3`, `limits/0`; the optional argument is
  `backstop_ms`): bounded checking of schemas the caller does not own, under
  the governing rule, the refusal rules and the work, heap and backstop bounds
  above. `build/2` and `check/3` are unchanged;
  nothing changes for an existing caller, so there is nothing to move. A
  consumer that takes this revision copies the new file
  `lib/elzoo/payload_schema/untrusted.ex` with it.
- ELZ-538 (#1285, 2026-12-03): Untrusted.build/1,2 refuses a schema with an x-jsv-cast or
  jsv-cast key anywhere ({:error, :invalid_schema}, class :refs), including
  as a map key inside literal data such as `const`, `enum`, `default` or
  `examples` (a `$ref` into that data makes JSV build it); the key's name as a
  string value is not affected. Before, JSV loaded the module that such a key
  names and called its __jsv__/2 during the build. What breaks: a schema that
  uses JSV's Elixir cast extension (not a JSON Schema keyword) is refused. How
  to move: nothing for JSON Schemas; note that as of 2026-12-10 (see below),
  `Elzoo.PayloadSchema.build/2` also refuses `x-jsv-cast` and `jsv-cast`, so
  remove cast keys from JSON Schemas passed to either checker.
- ELZ-539 (#1286, #1287, #1288, 2026-12-03): Untrusted.build/1,2 newly refuses
  ({:error, :invalid_schema}) a $ref that resolves to the root member named
  "", a draft-07 additionalItems that has a $id beside a list-valued items, a
  $id inside examples data, a member named $id or $ref of a name map
  (properties, patternProperties, $defs, definitions, dependentSchemas,
  dependencies, dependentRequired) whatever its value, a draft-07 subschema
  with a list-valued prefixItems beside items, and a $ref into const, enum,
  default or examples data. Before, the first two were
  accepted and validated differently from JSV, and the third was
  accepted although JSV refuses it. The fourth is a reserved-name policy: a
  string $id member was read as the map's identity and dropped from the copy,
  where JSV refuses the original (properties, patternProperties,
  dependentSchemas) or raises on it at validation (dependentRequired); a
  string $ref member was rewritten or refused by JSV's own build; a
  schema-valued member of either name was already refused. The fifth was
  accepted with JSV's fallback to the 2020-12 prefixItems, which drops the
  draft-07 array check. The sixth let JSV build, as a schema, data that no
  other rule walked as one. How to move: drop the $id from those places, rename a
  root key "", rename a property or definition named $id or $ref, and under
  draft-07 drop prefixItems (draft-07 ignores it) or declare 2020-12 and
  convert the array keywords (a list-valued items becomes prefixItems and
  its additionalItems becomes items; beside a map-valued items, draft-07
  ignores additionalItems, so drop it); and move a schema that a $ref targets
  inside const, enum, default or examples data under $defs or definitions,
  point the $ref there, and keep the annotation data as it was.

- ELZ-540 (#1289–#1294, 2026-12-04): The worker's input copy now counts toward
  `heap_words` from the start. In particular, a value passed to `check/3`
  or a schema passed to `build/1` whose copy exceeds a third of the worker's
  heap cap (1,398,101 words) can now return `{:error, :budget_exceeded}` where
  it previously succeeded. Garbage collection can use both the old and new
  heaps while the input is live. Only the worker receives the input
  directly, and the guard owns an ERTS timer. To move, keep inputs within a
  tighter caller-side bound, such as the descriptor bound in
  `integration/mcp-client`.

- **2026-12-10**: `Elzoo.PayloadSchema.build/2` (`local_schema?/1`) now also
  rejects schemas containing `"x-jsv-cast"` or `"jsv-cast"` keys anywhere in
  the schema (`{:error, :invalid_schema}`), preventing JSV from invoking
  arbitrary module `__jsv__/2` callbacks during build. What breaks: schemas
  carrying JSV Elixir cast extension keys are now rejected by `build/2` as well
  as `Untrusted.build/1,2`. How to move: remove `x-jsv-cast`/`jsv-cast` keys
  from JSON Schemas passed to `Elzoo.PayloadSchema.build/2`.

- **2026-12-15 (breaking, Proposal #1737, #1761):** `Elzoo.PayloadSchema.Untrusted.check/3`
  now validates `backstop(opts)` in its fallback clause for non-`build/2`
  handles (raising `ArgumentError` on unknown options or out-of-range
  `backstop_ms` values instead of returning `{:error, :schema_mismatch}`), and
  `Elzoo.PayloadSchema.Untrusted` (`json/2`) and `Elzoo.PayloadSchema`
  (`local_schema?/1`) now walk lists with proper-list tail helpers so improper
  lists classify deterministically as `{:error, :json}` (and
  `{:error, :invalid_schema}` in `build/2`) rather than raising
  `FunctionClauseError` (`:exception`). Also marked `operations.config` as
  `supported` (per-call `backstop_ms`) and synced README/docstrings. **What
  breaks:** callers passing invalid `opts` (e.g., `backstop_ms: 0` or unknown
  keys) alongside a non-`build/2` handle to `Untrusted.check/3` now receive
  `ArgumentError` instead of `{:error, :schema_mismatch}`, and
  `Untrusted.explain/1` now reports `:json` instead of `:exception` for schemas
  containing improper lists. **How to move:** pass only `[]` or valid
  `backstop_ms: 1_000..600_000` options to `Untrusted.check/3`, and pass proper
  lists in schemas.
