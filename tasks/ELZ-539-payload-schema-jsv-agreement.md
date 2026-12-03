# ELZ-539 — core/payload-schema: the untrusted checker refuses the four placements where its canonical copy and JSV 0.28.1 disagree, a draft-07 `prefixItems` that JSV reads as 2020-12, and a pointer into annotation data

- Dependencies: ELZ-538

Closes #1286, #1287 and #1288. It also repairs three faults of the same class
that review found, which have no issue of their own:
- a member named `$id` or `$ref` of a name map;
- a draft-07 list-valued `prefixItems` beside `items`, which JSV reads as
  2020-12;
- a `$ref` whose target lies inside `const`, `enum`, `default` or `examples`
  data, which JSV builds as a schema while the other guards do not walk it.

All of them share the files, the refusal machinery and the differential
test, so they are one task. It depends on
ELZ-538, which changes the same files; confirm
the facts after it has merged. ELZ-540
follows it.

Order against the callers, each for the paths and dialects that can reach
each shape:
- **ELZ-471 (`integration/mcp-client`).**
  - The `$id` shapes do not concern it: its snapshot keeps refusing every
    `$id` (its T6 rule), and each of the first three defects and the `$id`
    form of the fourth needs a `$id`.
  - The `$ref` form of the fourth was already refused by JSV's own build under
    `properties`, `patternProperties` and `dependentSchemas`; under `$defs` or
    `definitions` it was rewritten as a reference in the copy, where no
    disagreement was shown.
  - It accepts draft-07 schemas, so the draft-07 `prefixItems` rule and a
    pointer into annotation data (which needs no `$id`) reach it.
- **ELZ-472 (`integration/ai-text`).** It accepts `$id` and draft-07 schemas,
  so every shape reaches it.
- **ELZ-493 (`workflow/tool-registry`).** It keeps the Port-bound checker
  beside the untrusted one, and that checker allows only the default and
  2020-12 dialects. So the draft-07 shapes cannot reach it. The `$id` shapes,
  the name-map members and a 2020-12 pointer into annotation data can.

So all three should merge after this task.

## Outcome and scope

A change of the ready Piece `core/payload-schema` under the same Piece ID, in
`pieces/core/payload-schema/**`. One Piece directory, no shared path.

Facts checked on `main` at `aac74485`. Confirm each when you start. If one
differs, stop and ask. Line numbers are those before
ELZ-538.

- The governing rule (`README.md` 61-68, `piece.json` `contract`): every
  schema the checker accepts is validated as its canonical copy, and that
  copy validates every value as JSV 0.28.1 validates it against the
  original. Where JSV would refuse the original, or its meaning is
  ambiguous, the checker refuses.
- **Member `""` at the root.** `pointer/1` (`lib/elzoo/payload_schema/untrusted.ex`
  526-527) refuses `#/` because JSV reads it as the root
  (`deps/jsv/lib/jsv/ref.ex` 108-110: `parse_fragment("/")` is
  `{:top, []}`). But `ref_to/1` (575-587) writes the target path `[""]` as
  `#/`. That target comes from a `$ref` of `#` inside a `$id` resource that
  sits at the root key `""`. Then JSV validates against the root, not
  against `schema[""]`. Reproduced in the issue in both directions (a value
  JSV admits refused, a value JSV refuses admitted). The copy can also get a
  root cycle that the cycle scan never saw.
- **Draft-07 `additionalItems` with a `$id`.** In JSV 0.28.1
  (`deps/jsv/lib/jsv/vocabulary/v7/applicator.ex` 71-91), when `items` is a
  list, the array clause requires `additionalItems` to be a map or `nil`.
  A `$id` makes the built `additionalItems` an `{:alias_of, key}` tuple, so
  JSV falls through to `passp` and validates no element: not the
  `items` prefix either. The canonical copy has no `$id`, so the checker
  validates the elements and refuses values that JSV admits.
- **`$id` inside `examples`.** JSV's resolver does not register a `$id`
  inside `examples`, `const` or `enum` (`deps/jsv/lib/jsv/resolver.ex`
  377-388), but a pointer into such data derives its namespace from that
  `$id` (603-620, 684-695), so `JSV.build/2` refuses
  `{"examples":[{"$id":"https://example.invalid/inner","type":"integer"}],"$ref":"#/examples/0"}`.
  The checker refuses `$id` inside `const` and `enum` (`refs/5` 387-388,
  `literal?/1` 511-514) but not inside `examples`, and accepts it.
- The differential generator (`test/elzoo/payload_schema/untrusted_test.exs`
  1015-1100) never makes a list-valued `items` with `additionalItems`, a
  schema under `examples`, or a root key `""`.

## The change

- **Target `[""]`:** `resolve_all/2` refuses a reference whose resolved
  target path is `[""]` (class `:targets`). No canonical pointer that JSV
  reads as the root member `""` exists in JSV 0.28.1, so this schema cannot
  be expressed and is refused, as `#/` already is.
- **Draft-07 `additionalItems`:** in a draft-07 schema, a subschema whose
  `items` is a list and whose `additionalItems` value holds a `$id` is
  refused (class `:ids`). A map-valued `items` is unaffected (JSV ignores
  `additionalItems` then, and the copy does too).
- **`examples`:** a `$id` anywhere inside the value of the `examples`
  keyword is refused (class `:refs`), as inside `const` and `enum`. As for
  those keywords, only the keyword counts: a property or definition merely
  named `examples` is a schema.
- **A member named `$id` or `$ref` of a name map:** in the value of
  `properties`, `patternProperties`, `$defs`, `definitions`,
  `dependentSchemas`, `dependencies` (in either dialect) or
  `dependentRequired`, a member named `$id` or `$ref` is refused whatever
  its value (class `:refs`). This is a reserved-name policy that closes a
  demonstrated disagreement:
  - a string `$id` member was read as the map's identity and dropped from the
    copy;
  - JSV refuses that original under `properties`, `patternProperties` and
    `dependentSchemas`;
  - under `dependentRequired` JSV builds it and raises when it validates an
    object with a `$id` property;
  - under `$defs` or `definitions` JSV can accept an unused string member;
  - a string `$ref` member was rewritten as a reference or refused by JSV's
    own build.

  A schema-valued member of either name was already refused.
- **Draft-07 `prefixItems` beside `items`:** in a draft-07 schema, a
  subschema with a list-valued `prefixItems` beside `items` (map or list
  form) is refused (class `:dialect`). JSV 0.28.1 lets draft-07 fall back to
  the 2020-12 `prefixItems`, whose array validator replaces the draft-07 one
  (`deps/jsv/lib/jsv/vocabulary/v202012/applicator.ex` 266-273), so
  `["wrong"]` passes `items` of type integer. `items` may be in map, list or
  boolean form.
  - `prefixItems` alone under draft-07, or one that is not a list (JSV
    registers no validator for it), is ignored, as draft-07 reads it, and is
    accepted when JSV builds it. A malformed list (not a list of schemas) is
    refused by JSV's own build (`:jsv_copy`).
  - This rule and the name-map rule both look into the values of keywords
    JSV ignores (an `x-` extension, a non-list `prefixItems`), so a guarded
    shape inside such a value is refused although JSV ignores it, a
    deliberate over-refusal. In literal data, into which no pointer may
    point, this rule skips `const`, `enum`, `default` and `examples` data.
    The name-map walk also descends into `default` and `examples` data, and
    the values of `const` and `enum` have their own check refusing a `$ref`,
    `$id` or `$schema` key inside them.
  - The same fallback applies the 2020-12 `dependentSchemas` and
    `dependentRequired` under draft-07 (stricter than draft-07, which ignores
    them) and leaves `minContains`, `maxContains` and `unevaluated*`
    unenforced. These are not refused; the README and the limits state them.
- **A pointer into annotation or literal data:** a `$ref` whose target lies
  inside the value of a `const`, `enum`, `default` or `examples` keyword (not
  a property of that name) is refused (class `:refs`). JSV builds such a
  target as a schema, while the other rules of this task do not walk that
  data as one.
- **Generator:** the differential test also generates draft-07 schemas with
  a list-valued `items` and an `additionalItems` with and without `$id`,
  schemas with subschemas under `examples` (with and without `$id`) and
  `$ref`s into them, and root keys `""` holding a `$id` resource with `$ref`s
  of `#`, `#/...` and `#//...`.
- **README** "Untrusted schemas": the six rules in the refusal list, with
  their reasons, and the classes in "Refusal classes"; and rewrite the
  sentence at 133-136 ("counts every `$id` outside `const` and `enum` data,
  literal data such as `examples` included") to: "counts every `$id` outside
  `const`, `enum` and `examples` data (a `$id` inside `examples` is refused,
  below)". **`piece.json`**:
  the `contract` names the six refusals; the test grounding names the new
  scenarios, the new local differential count and its per-placement counts.
- **`## Changes`** entry: `ELZ-539 (#1286,
  #1287, #1288):
  Untrusted.build/1,2 newly refuses ({:error, :invalid_schema}) a $ref that
  resolves to the root member named "", a draft-07 additionalItems that has a
  $id beside a list-valued items, a $id inside examples data, a member named
  $id or $ref of a name map (properties, patternProperties, $defs,
  definitions, dependentSchemas, dependencies, dependentRequired) whatever its
  value, a draft-07 subschema with a list-valued prefixItems beside items, and
  a $ref into const, enum, default or examples data. Before, the
  first two were accepted and validated differently from JSV 0.28.1, and the
  third was accepted although JSV refuses it. The fourth is a reserved-name
  policy: a string $id member was read as the map's identity and dropped from
  the copy, where JSV refuses the original (properties, patternProperties,
  dependentSchemas) or raises on it at validation (dependentRequired); a
  string $ref member was rewritten or refused by JSV's own build; a
  schema-valued member of either name was already refused. The fifth was
  accepted with JSV's fallback to the 2020-12 prefixItems, which drops the
  draft-07 array check. The sixth let JSV build, as a schema, data that no
  other rule walked as one. How to move: drop the $id from those places,
  rename a root key "", rename a property or definition named $id or $ref,
  under draft-07 drop prefixItems (draft-07 ignores it) or declare 2020-12
  and convert the array keywords (a list-valued items becomes prefixItems
  and its additionalItems becomes items; beside a map-valued items, draft-07
  ignores additionalItems, so drop it), and move a schema that a $ref
  targets inside const, enum, default or examples data under $defs or
  definitions, point the $ref there, and keep the annotation data as it
  was.`
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/core/payload-schema/**`, its `entries` row, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

In `test/elzoo/payload_schema/untrusted_test.exs`.

1. **`a reference to the root member "" is refused`**: with
   `R = %{"$id" => "https://example.invalid/inner", "type" => "integer"}`:
   - `%{"" => Map.put(R, "x", %{"type" => "array", "items" => %{"$ref" =>
     "#"}}), "$ref" => "#//x"}`;
   - `%{"" => Map.put(R, "x", %{"allOf" => [%{"$ref" => "#"}]}), "allOf" =>
     [%{"$ref" => "#//x"}]}`.

   Each gives `{:error, :invalid_schema}` and `explain/1` `:targets`. The
   same two schemas with the resource under the key `"r"` (and `#/r/x`) are
   accepted, and agree with `JSV.validate/3` on the original for `[1]`,
   `[[]]`, `["s"]`, `"not_an_int"` and `5`.
2. **`draft-07 additionalItems with a $id beside list items is refused`**:
   `%{"$schema" => "http://json-schema.org/draft-07/schema#", "type" =>
   "array", "items" => [%{"type" => "integer"}], "additionalItems" =>
   %{"$id" => "https://example.invalid/extra", "type" => "string"}}` gives
   `{:error, :invalid_schema}` and `:ids`. Without the `$id` it is accepted
   and agrees with JSV on `["wrong"]`, `[1, 2]`, `[1, "a"]` and `[1]`. With a
   map-valued `items` and the same `additionalItems` it is accepted and
   agrees with JSV on the same values.
3. **`a $id inside examples data is refused`**: the `examples` schema of the
   facts gives `{:error, :invalid_schema}` and `:refs`, and so does a `$id`
   nested deeper in `examples` data with no `$ref` to it. The same schema
   without the `$id` is one JSV builds, and it is refused as `:refs` too: its
   `$ref` points into `examples` data (group 7). A
   property named `examples` whose schema has a relative `$id` under an
   absolute root `$id` is accepted and agrees with JSV.
4. **`every canonical $ref reads back to its target`**: for every schema
   that the differential test accepts, the checker's own scan (a `@doc false`
   `scan/1` returning the copy and the map of each `$ref`'s source path to
   the target it resolved) gives the copy that the checked root holds.
   - The copy's `$ref`s, found with the scanner's name-map rule (a property
     named `const` or `enum` is a schema), are exactly the scan's source
     paths.
   - Each `$ref`, parsed with `JSV.Ref.parse/2`, is `:top` exactly when the
     scan's target for its source path is the root, and otherwise a pointer
     whose segments equal that target's segments (indices as decimal
     strings).
   - A fixed fixture with `$ref`s under properties named `const` and `enum`
     runs the same check.
5. **`a member named $id or $ref of a name map is refused`**: for each of
   `properties`, `patternProperties`, `$defs`, `definitions`,
   `dependentSchemas`, `dependencies` (2020-12 and draft-07) and
   `dependentRequired`, a member `"$id" => "https://example.invalid/inner"`,
   `"$id" => "urn:x:v"` or `"$ref" => "#"` gives `{:error, :invalid_schema}`
   and `explain/1` `:refs`.
   - `JSV.build/2` refuses the `properties`, `patternProperties` and
     `dependentSchemas` string forms.
   - For `dependentRequired`, JSV builds the original and
     `JSV.validate/3` of `%{"$id" => "marker"}` raises.
   - A schema-valued member named `$id` is a schema JSV builds, and is
     refused as `:refs`.
6. **`draft-07 prefixItems beside items is refused`**: under draft-07, both
   of these give `{:error, :invalid_schema}` and `explain/1` `:dialect`, with
   `items` in map form and in list form:
   - `{"type":"array","items":<items>,"prefixItems":[{"type":"integer"}]}`;
   - the same nested under `properties`.

   JSV alone accepts `["wrong"]` against the first. Accepted, and agreeing
   with JSV: draft-07 `items` alone, draft-07 `prefixItems` alone, a
   draft-07 `prefixItems` that is not a list beside `items`, and 2020-12
   `prefixItems` beside `items`. The disclosed over-refusal: a draft-07
   schema with `items` of type integer and the pair
   `{"items": false, "prefixItems": [true]}` as the value of a non-list
   `prefixItems` or of `x-metadata` is refused as `:dialect`, while JSV
   builds it and enforces `items`. The same `x-metadata` without the pair is
   accepted and agrees with JSV.
7. **`no pointer may target const, enum, default or examples data`**: for
   each of `default`, `examples`, `const` and `enum`, a `$ref` into its value
   gives `{:error, :invalid_schema}` and `explain/1` `:refs`. The value
   holds, in turn:
   - a draft-07 `prefixItems` beside `items`;
   - a name map with a `$id` member;
   - a draft-07 `additionalItems` with a `$id` beside list `items`;
   - a plain schema.

   JSV alone builds the first through `default` and admits `["wrong"]`. A
   pointer to a property named `default` is accepted and agrees with JSV.
8. **Differential**: with the extended generator and the existing seed, the
   suite run has no disagreement and every over-refusal is in a named class.
   The run counts, in the final generated schemas, how many contain each
   placement:
   - a draft-07 `additionalItems` with and without a `$id` beside list `items`;
   - a `$id` inside `examples`;
   - a `$ref` into `examples`;
   - a `$id` resource at the root key `""`;
   - a `$ref` through the root member `""`;
   - a draft-07 `prefixItems` beside `items`;
   - a member named `$id` or `$ref` of a name map.

   The test fails if any count is zero. The pull request records a local run
   of 100,000 schemas with the counts of accepted schemas and of each
   placement.
9. Every existing test of the Piece passes: `mix test
   pieces/core/payload-schema/test` exits 0.
10. Negative controls, temporary edits that are reverted, each recorded:
   - remove the `[""]` target refusal: group 1 fails (accepted; on the first
     schema `[1]` is refused while JSV admits it), and group 4 fails;
   - remove the `additionalItems` refusal: group 2 fails (accepted;
     `["wrong"]` refused while JSV admits it);
   - remove the `examples` refusal: group 3 fails (accepted while
     `JSV.build/2` refuses the original);
   - remove the name-map member refusal: group 5 fails;
   - remove `dependentRequired` from the name maps: group 5 fails;
   - make the canonical copy write `#` for every `$ref` (a valid but wrong
     pointer): group 4 fails;
   - remove the draft-07 `prefixItems` refusal: group 6 fails (accepted, and
     `["wrong"]` passes);
   - refuse any `prefixItems` beside `items`, list or not: group 6 fails (the
     non-list form is refused);
   - remove the refusal of a pointer into literal data: group 7 fails, and
     group 3's pointer into `examples` data without a `$id` is accepted.
11. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff
   --check` exit 0 (local gate: untrusted input), a green exact-head
   `check-piece`, and the full review of `AGENTS.md` section 6.
