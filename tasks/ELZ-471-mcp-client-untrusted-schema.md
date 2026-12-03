# ELZ-471 — integration/mcp-client: check server tool schemas with the bounded untrusted checker

- Dependencies: ELZ-447, ELZ-470, ELZ-538

## Outcome and scope

Reporting issue: #1113 (tactical part, and the structural part for this Piece).
The implementation PR must include `Closes #1113` as well as
`Closes #<this task's issue>`.

This task must not merge before ELZ-538 (#1285), because until then `Untrusted.build/1` lets a schema's `x-jsv-cast` or `jsv-cast` key load a module and call its `__jsv__/2`, and this task hands that path to every MCP server through `admission/3`. It does not wait for ELZ-539: each of that task's three cases needs a `$id`, which this Piece keeps refusing.

On `main`, `Elzoo.McpClient.admission/3`
(`pieces/integration/mcp-client/lib/elzoo/mcp_client.ex`) calls
`Elzoo.McpClient.Snapshot.check/3` in the caller's process.
`Snapshot.validate/2` (`lib/elzoo/mcp_client/snapshot.ex`) runs
`ExJsonSchema.Schema.resolve/1` and `ExJsonSchema.Validator.validate/2` (ex_json_schema
0.11.5) with no depth, time or heap bound, and `local_only?/1` accepts every
`$ref` that starts with `#`. `Elzoo.McpClient.Discovery.descriptor/2` keeps any
map `inputSchema` within `max_descriptor_bytes` (256..65,536, default 16,384)
and labels it `"trust" => "untrusted"`. A server that announces
`{"name":"t","inputSchema":{"$ref":"#"}}` or a two-node `definitions` cycle
therefore makes the next `admission/3` for `t` loop forever in the caller while
its heap grows until the node runs out of memory. The `rescue`/`catch` in
`validate/2` cannot stop a loop that never raises. `integration/mcp-runtime`
(tenant-added servers) and `integration/mcp-multi` hand the same discovery
values to `admission/3`.

Under the existing Piece ID `integration/mcp-client`:

- `Snapshot.check/3` compiles and checks the snapshot `input_schema` with
  `Elzoo.PayloadSchema.Untrusted.build/1` and `check/2` from
  `core/payload-schema` (task ELZ-470). `{:error,
  :invalid_schema}`, `{:error, :schema_mismatch}` and `{:error,
  :budget_exceeded}` all map to the existing `{:error, :invalid_arguments}`,
  so `admission/3` returns `{:error, {:refused, :invalid_arguments}}` and
  sends nothing. The refusal shape and its classification row do not change.
  JSV build and validation never run in the admission's process; only the
  `$id` scan and the linear dialect-keyword walk below do, after `build/1`
  has bounded the schema's depth. The admission waits for the checker's
  worker once for build and once for check; each wait is bounded by the
  checker's work bound (20,000,000 reductions) and heap, with its
  `backstop_ms` (default 30,000 ms) as the wall-clock backstop.
- Remove `local_only?/1` and every use of `ExJsonSchema` from the Piece; the
  untrusted checker owns the reference rules of ELZ-470 (local, unambiguous
  JSON Pointer `$ref` only; no anchors or dynamic references; no `$schema`
  below the root; no `$ref` inside `const` or `enum` data; no `$ref` to a
  name map; no in-place reference cycle). `Snapshot`
  keeps this Piece's existing rule that a `$id` key anywhere is refused
  (the existing T6 case stays), checked after `build/1` has bounded the
  schema's depth.
- Add `core/payload-schema` to `dependencies` in
  `pieces/integration/mcp-client/piece.json`; replace `ex_json_schema` with
  `jsv` in `providers`. Add `"Elixir.Elzoo.PayloadSchema.Untrusted"` to
  `@fixed` in `lib/elzoo/mcp_client/credential.ex` (T32 requires every
  literal of 24 bytes or more in the Piece's modules to be listed); the two
  `ExJsonSchema` entries may be removed.
- Declared dialects, decided (owner condition: no, draft-07 and 2020-12 keep
  working, each with a test; no schema is read under another dialect's
  keyword meanings). What a host sees at `admission/3`:

  | Tool schema `$schema` | Before (ex_json_schema 0.11.5) | After |
  | --- | --- | --- |
  | absent | checked as draft-07 (ex_json_schema's default) | checked as 2020-12 (the MCP default); refused when it uses a keyword that draft-07 reads differently (see below) |
  | `https://json-schema.org/draft/2020-12/schema` (with or without `#`) | every call `refused{invalid_arguments}` (`UnsupportedSchemaVersionError`) | checked as 2020-12 |
  | `http://` or `https://json-schema.org/draft-07/schema` (with or without `#`) | checked as draft-07 | checked as draft-07 (ELZ-470 hands the `https://` spelling to JSV as the `http://` one) |
  | unversioned `http(s)://json-schema.org/schema` (with or without `#`), or any other value that starts with `http(s)://json-schema.org/draft-07/schema` and is not one of the four spellings above (for example `http://json-schema.org/draft-07/schemaXYZ`) | checked as draft-07 (ex_json_schema 0.11.5 matches the draft-07 and current-draft URLs by prefix after rewriting `https` to `http`, `deps/ex_json_schema/lib/ex_json_schema/schema.ex:165-174`) | every call `refused{invalid_arguments}` (the unversioned URL means the latest dialect, so it is not guessed) |
  | draft-04 or draft-06 | checked as that draft | every call `refused{invalid_arguments}` |
  | 2019-09, or any other value | every call `refused{invalid_arguments}` | every call `refused{invalid_arguments}` |

  A schema with no `$schema` changes reading from draft-07 to 2020-12. So that
  no draft-07 keyword is read with a different 2020-12 meaning (keywords new
  in 2020-12, and the `format` assertion, change as stated below), `Snapshot`
  refuses such a schema when any subschema (walked through `properties`,
  `patternProperties`, `definitions`, `$defs`, `dependentSchemas`,
  `allOf`/`anyOf`/`oneOf`/`prefixItems` items, `items`, `additionalProperties`,
  `not`, `if`/`then`/`else`, `contains`, `propertyNames`, `unevaluated*`, and
  from any subschema reached that way to the target of its `$ref`, wherever the
  target lives, for example `#/default/s`; each subschema is visited at most
  once, so the walk stays linear; property *names* are not keywords) has
  `dependencies`, `additionalItems`, an array-valued `items`, or a `$ref` with
  a sibling other than `$schema`, `$comment`, `title`, `description`,
  `default`, `examples`, `deprecated`, `readOnly`, `writeOnly`,
  `definitions`, `$defs` (draft-07 ignores `$ref` siblings, 2020-12 applies
  them; confirmed for ex_json_schema 0.11.5 and JSV 0.28.1). A server keeps
  the draft-07 reading by declaring the draft-07 `$schema`.

  Draft-04 and draft-06 are refused, not translated: draft-04's boolean
  `exclusiveMinimum`/`exclusiveMaximum` and `id`, and draft-06's lack of
  `if`/`then`/`else`, mean something else under draft-07 or 2020-12, and a
  keyword-by-keyword translation would be a new validator, not a fix. The
  tool is still listed by discovery; only its calls are refused.
- Other new refusals, all `refused{invalid_arguments}` with nothing sent: an
  in-place reference cycle, an `$anchor` or dynamic-reference key anywhere, a
  `$ref` that is not a local JSON Pointer resolving to a schema (`#/` alone, a
  `~` not followed by `0` or `1`, and a pointer that JSV's decoding order
  reads differently included), a `$ref` whose target is a name map itself (for
  example `#/properties`), a `$ref` or `$schema` inside the value of a
  `const` or `enum` keyword, a `$schema` key below the root, a schema
  deeper than 64 levels (its size is already bounded by
  `max_descriptor_bytes`), an `x-jsv-cast` or `jsv-cast` key anywhere (ELZ-538),
  and a check over the worker budget. A `$id` stays
  refused, as before. Validation now follows JSV for the accepted dialects
  (`prefixItems` and `unevaluatedProperties` are enforced; `format` is not
  asserted), as recorded in the `core/payload-schema` README fit table.
- Add a `## Changes` entry to `pieces/integration/mcp-client/README.md` with
  the table above in words: what breaks (draft-04/06 schemas; the unversioned
  and prefix-matched draft-07 values; schemas with no `$schema` that use the
  draft-07 keywords above; the new refusals; the JSV semantics), what now
  works (2020-12 schemas), that the refusal shape and classification are
  unchanged, and how to move (take this revision with `core/payload-schema`
  and `core/port` at the revision of ELZ-538 or later,
  replace the `ex_json_schema` provider with `jsv`; have a server declare
  exactly `http://json-schema.org/draft-07/schema#` to keep a draft-07
  reading; for a server that sends draft-04/06 schemas, check the arguments
  before `admission/3`, or drop the `$schema` line only when the keywords mean
  the same under 2020-12). Add a "Snapshot schemas" section with the same
  table to the README interface text.
- Update `pieces/integration/mcp-client/piece.json` (`contract`: the snapshot
  check is the bounded untrusted checker of `core/payload-schema`;
  `limits`; `grounding`) and the README rows that describe the snapshot
  check, and the index files (`docs/plans/release-plan.json`
  `manifest_sha256` and `note` equal to `contract`, plus generated views).

Paths: `pieces/integration/mcp-client/**`, its `entries` row in
`docs/plans/release-plan.json` (keeping primary `job`), and generated index
files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New
external dependencies: none.

## Acceptance

- Regression (#1113): with a snapshot built by `Discovery.descriptor/2` from
  `{"name":"t","inputSchema":{"$ref":"#"}}`, and separately from the two-node
  `definitions` cycle of the issue, `Snapshot.check(snapshot, "t", %{"x" =>
  1})` returns `{:error, :invalid_arguments}` and `admission/3` returns
  `{:error, {:refused, :invalid_arguments}}` with no request recorded by the
  loopback server. Each case runs in a monitored process with a deadline of
  3,000 ms, so a regression fails instead of hanging the suite.
- Budget: an acyclic tool schema with exponential in-place fan-out is refused
  `invalid_arguments` within the checker's budget plus a small margin, and
  the caller's process leaves no new message or process behind.
- No over-refusal: the existing T6 cases keep their results (strict schema
  refusals, remote `$ref` and `$id` refused, a valid call admitted), a
  recursive `properties` self-reference schema admits a matching object, and
  a draft-07 `$schema` tool admits a matching call.
- Dialects, each through `admission/3`: no `$schema`, `http://` draft-07,
  `https://` draft-07 and 2020-12 admit a matching call and refuse a
  non-matching one; draft-04, draft-06, `http://json-schema.org/schema#` and
  `http://json-schema.org/draft-07/schemaXYZ` refuse a matching call
  `invalid_arguments`. Without `$schema`, a top-level
  `dependencies`, a nested `additionalItems` and a `$ref` with a `required`
  sibling are refused; a `$ref` target outside the listed containers (for
  example `"not": {"$ref": "#/default/sub"}` where `#/default/sub` is a `$ref`
  with a `required` sibling) is refused without `$schema`, and the same schema
  with the draft-07 `$schema` keeps the draft-07 reading; an array-form `items`
  schema is refused without `$schema` and admitted with the draft-07 `$schema`;
  the same `$ref` schema with the draft-07 `$schema`, and
  a schema with a *property named* `dependencies`, are admitted.
- `integration/mcp-runtime` and `integration/mcp-multi` tests pass unchanged
  (they run as dependents in the small gate).
- Cast keywords: through `admission/3`, a tool whose schema has
  `"x-jsv-cast" => "Elixir.<Recorder>"` at the root or in a property schema, or
  `"jsv-cast" => ["Elixir.<Recorder>", "t"]` at the root, is refused
  `invalid_arguments` with no request recorded by the loopback server, and the
  test's recorder module, whose `__jsv__/2` writes to `:persistent_term`, was
  never called.
  Its control (recorded and reverted): in the worktree, remove the two cast
  keys from `core/payload-schema`'s refused set; the case then fails (the
  recorder module is called).
- Negative control (recorded and reverted): restore the ex_json_schema
  `validate/2` and the `{"$ref":"#"}` regression test fails by its deadline.
- Run `mix test pieces/integration/mcp-client/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report commands
  and exit codes. Require a green exact-head hosted `check-piece`, the
  independent review of `AGENTS.md` section 6 at full depth (untrusted input),
  and the automated review pass (or authorized replacement) before the merge
  queue.
