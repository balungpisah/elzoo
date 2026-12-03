# ELZ-539 — core/payload-schema: the untrusted checker refuses the three `$id` placements where its canonical copy and JSV 0.28.1 disagree

- Dependencies: ELZ-538

Closes #1286, #1287 and #1288. The three share the files, the refusal
machinery and the differential test, so they are one task. It depends on
ELZ-538, which changes the same files; confirm
the facts after it has merged. ELZ-540
follows it.

Order against the callers: ELZ-471 (`integration/mcp-client`) does not
need this task. Its snapshot keeps refusing every `$id` (its T6 rule), and
each of the three defects needs a `$id`. ELZ-472 (`integration/ai-text`)
and ELZ-493 (`workflow/tool-registry`) accept `$id`. They expose the three
disagreements to server schemas until this task merges, so they should merge
after it.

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
- **Generator:** the differential test also generates draft-07 schemas with
  a list-valued `items` and an `additionalItems` with and without `$id`,
  schemas with subschemas under `examples` (with and without `$id`) and
  `$ref`s into them, and root keys `""` holding a `$id` resource with `$ref`s
  of `#`, `#/...` and `#//...`.
- **README** "Untrusted schemas": the three rules in the refusal list, with
  their reasons, and the classes in "Refusal classes"; and rewrite the
  sentence at 133-136 ("counts every `$id` outside `const` and `enum` data,
  literal data such as `examples` included") to: "counts every `$id` outside
  `const`, `enum` and `examples` data (a `$id` inside `examples` is refused,
  below)". **`piece.json`**:
  the `contract` names the three refusals; the test grounding names the new
  scenarios and the new local differential count.
- **`## Changes`** entry: `ELZ-539 (#1286,
  #1287, #1288):
  Untrusted.build/1,2 newly refuses ({:error, :invalid_schema}) a $ref that
  resolves to the root member named "", a draft-07 additionalItems that has a
  $id beside a list-valued items, and a $id inside examples data. Before,
  the first two were accepted and validated differently from JSV 0.28.1, and
  the third was accepted although JSV refuses it. How to move: drop the $id
  from those places, or rename a root key "".`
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
   without the `$id` is accepted and agrees with JSV on `1` and `"s"`. A
   property named `examples` whose schema has a relative `$id` under an
   absolute root `$id` is accepted and agrees with JSV.
4. **`every canonical $ref reads back to its target`**: for every schema
   that the differential test accepts, each `$ref` in the copy JSV builds,
   parsed with `JSV.Ref.parse/2`, is `:top` exactly when the scan's target is
   the root, and otherwise a pointer whose segments equal the target's
   segments (indices as decimal strings).
5. **Differential**: with the extended generator and the existing seed, the
   suite run has no disagreement and every over-refusal is in a named class;
   the pull request records a local run of 100,000 schemas with the counts
   of accepted schemas and of each new shape.
6. Every existing test of the Piece passes: `mix test
   pieces/core/payload-schema/test` exits 0.
7. Negative controls, temporary edits that are reverted, each recorded:
   - remove the `[""]` target refusal: group 1 fails (accepted; on the first
     schema `[1]` is refused while JSV admits it), and group 4 fails;
   - remove the `additionalItems` refusal: group 2 fails (accepted;
     `["wrong"]` refused while JSV admits it);
   - remove the `examples` refusal: group 3 fails (accepted while
     `JSV.build/2` refuses the original).
8. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff
   --check` exit 0 (local gate: untrusted input), a green exact-head
   `check-piece`, and the full review of `AGENTS.md` section 6.
