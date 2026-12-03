# ELZ-538 — core/payload-schema: the untrusted checker refuses JSV's cast keywords, so no schema makes the build call into a module

- Dependencies: ELZ-470

Closes #1285. ELZ-470 is merged; it is listed
because this task changes the file it added. This is the first of three
tasks on `core/payload-schema` (then
ELZ-539, then
ELZ-540). It should merge before ELZ-471
(`integration/mcp-client`), ELZ-472 (`integration/ai-text`) and ELZ-493
(`workflow/tool-registry`) start to pass server schemas to the checker:
each of them would otherwise expose the defect below to MCP servers.

## Outcome and scope

A change of the ready Piece `core/payload-schema` under the same Piece ID, in
`pieces/core/payload-schema/**`. One Piece directory, no shared path.

Facts checked on `main` at `aac74485`. Confirm each when you start. If one
differs, stop and ask.

- `Elzoo.PayloadSchema.Untrusted.compile/1`
  (`lib/elzoo/payload_schema/untrusted.ex` 251-278) hands the canonical
  copy to `JSV.build/2` with `resolver: [], formats: false, atoms: false,
  warnings: :silence` (267).
- JSV 0.28.1 always loads `JSV.Vocabulary.Cast`
  (`deps/jsv/lib/jsv/builder.ex` 518-530). For the keywords `x-jsv-cast` and
  `jsv-cast` (`deps/jsv/lib/jsv/vocabulary/cast.ex` 52-81) it turns the first
  string into a module with `String.to_existing_atom/1` and
  `Code.ensure_compiled!/1` (`deps/jsv/lib/jsv/helpers/string_ext.ex` 8-14),
  then calls `module.__jsv__({:cast, args, raw_schema}, builder)`
  (`cast.ex` 133-137) with the schema's own arguments. `atoms: false` only
  turns off JSV's three atom casts; `cast: false` applies only to
  validation.
- JSV's own `JSV.Cast` is reachable the same way:
  `"x-jsv-cast" => [["Elixir.JSV.Cast", "aprops"]]` makes its `__jsv__/2`
  create one atom per property name with `String.to_atom/1`
  (`deps/jsv/lib/jsv/cast.ex` 118-145), but only when the build's `atoms`
  option is true (`check_atoms_opt/1`, 160-165). Probe on `main` with 20
  fresh property names: `JSV.build/2` with `atoms: true` created the 20
  atoms. With the checker's options (`atoms: false`) it created none, and so
  did `Untrusted.build/1`. The first `Untrusted.build/1` call in a fresh node
  raised the atom count by 57 through code loading; a second call raised it
  by 0. So the checker's `atoms: false` closes this path today, and the
  refusal closes it a second time; the test pins both.
- The checker's refused keys are `@reserved` (`untrusted.ex` 37:
  `$anchor $dynamicAnchor $dynamicRef $recursiveRef $recursiveAnchor`),
  refused anywhere in the document by `refs/5` (381-382) and in literal data
  by `literal?/1` (511-514). The cast keywords are not among them.
- So `Untrusted.build(%{"type" => "string", "x-jsv-cast" =>
  [["Elixir.SomeModule", "tag", 42]]})` loads `SomeModule` when it is on the
  code path and not yet loaded, and calls its `__jsv__/2` with
  `["tag", 42]`, inside the worker. Reproduced in the issue: a recorder
  module's `__jsv__/2` ran with the schema's arguments, and a module that was
  on the code path but not loaded (`AbnfParsec`) was loaded by a build that
  then refused the schema, because the module has no `__jsv__/2`.
- `README.md` 251-255 says: "No custom resolver, vocabulary or executable
  schema input is accepted."
- No other JSV 0.28.1 keyword of the accepted dialects reaches host code at
  build: `jsv:module:` references are refused as non-local `$ref`s, and
  formats are off. Confirm this by reading `deps/jsv/lib/jsv/vocabulary/**`
  for `Code.ensure_compiled`, `apply`, `String.to_existing_atom` and
  `__jsv__` when you start, and list what you found in the pull request.

## The change

- Add `x-jsv-cast` and `jsv-cast` to the keys that the reference scan
  refuses anywhere in the document (literal data and property names
  included, as for the anchor and dynamic keys), with class `:refs`, and to
  the keys `literal?/1` refuses inside `const` and `enum` data. JSV never
  sees a schema that holds either key.
- **README** "Untrusted schemas", the refused-key bullet (96-108): name the
  two keys and say why (JSV's cast extension makes the build load the named
  module and call its `__jsv__/2`). "Refusal classes" (230-237): `:refs`
  includes them. "Reuse, trust and limits" (251-255): the untrusted checker
  refuses the cast keywords, so no schema input reaches a module.
  **`piece.json`** `contract`: add the two keys to "any anchor or
  dynamic-reference key anywhere"; the test grounding names the new
  scenario.
- **`## Changes`** entry: `ELZ-538 (#1285):
  Untrusted.build/1,2 refuses a schema with an x-jsv-cast or jsv-cast key
  anywhere ({:error, :invalid_schema}, class :refs). Before, JSV loaded the
  module that such a key names and called its __jsv__/2 during the build.
  What breaks: a schema that uses JSV's Elixir cast extension (not a JSON
  Schema keyword) is refused. How to move: nothing for JSON Schemas; a schema
  the host owns and that needs casts uses `Elzoo.PayloadSchema.build/2` (the
  Port-bound checker of caller-owned schemas), not
  `Elzoo.PayloadSchema.Untrusted`.`
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/core/payload-schema/**`, its `entries` row, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

In `test/elzoo/payload_schema/untrusted_test.exs`. The test defines a
recorder module whose `__jsv__/2` writes its arguments to a
`:persistent_term` key (the worker is another process) and returns
`{:nocast, builder}`; the test erases the key before each case.

1. **`cast keywords are refused before JSV sees the schema`**: each of these
   returns `{:error, :invalid_schema}` from `build/1`, `explain/1` returns
   `:refs`, and the recorder key is still unset:
   - root `"x-jsv-cast" => "Elixir.<Recorder>"`;
   - root `"x-jsv-cast" => [["Elixir.<Recorder>", "tag", 42]]`;
   - root `"jsv-cast" => ["Elixir.<Recorder>", "tag"]`;
   - the same key in `properties.x`, in an `allOf` item, in a `$defs`
     entry, and in an `items` schema;
   - the key inside `examples`, `default`, `const` and `enum` data;
   - a property named `x-jsv-cast`;
   - root `"x-jsv-cast" => [["Elixir.JSV.Cast", "aprops"]]` with
     `properties` of 20 names that are not atoms yet: refused, and none of
     the 20 names exists as an atom after the call
     (`String.to_existing_atom/1` raises for each). Assert the names, not
     `:erlang.system_info(:atom_count)`, which code loading can raise on a
     first call.
2. **`JSV would call the recorder`** (the control that keeps group 1
   honest): `JSV.build(%{"x-jsv-cast" => "Elixir.<Recorder>"}, resolver: [],
   formats: false, atoms: false, warnings: :silence)` returns `{:ok, _}` and
   the recorder key is set. And the same `aprops` schema with 20 other fresh
   names, built by `JSV.build/2` with `atoms: true`, makes all 20 names
   atoms, so the case in group 1 watches a real path.
3. Every existing test of the Piece passes: `mix test
   pieces/core/payload-schema/test` exits 0.
4. Negative control, a temporary edit that is reverted and recorded: remove
   the two keys from the refused set; group 1 fails (`build/1` returns
   `{:ok, _}` and the recorder key is set for the root cases).
5. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff
   --check` exit 0 (local gate: untrusted input), a green exact-head
   `check-piece`, and the full review of `AGENTS.md` section 6.
