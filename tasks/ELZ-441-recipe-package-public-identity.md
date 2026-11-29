# ELZ-441 — domain/recipe-package: expose public identity/1 for canonical content identity

- Dependencies: ELZ-164

## Outcome and scope

Reporting issue: #1082.

`Elzoo.RecipePackage` computes the canonical content identity
(`"recipe-package-v1:sha256:<64-lowercase-hex>"` over compact UTF-8-byte-sorted
JSON excluding `"identity"`) privately inside `decode/1`. Hosts constructing
neutral recipe package maps before calling `Elzoo.RecipePackage.decode/1` or
`Elzoo.RecipeStore.put/3` currently have to reimplement UTF-8-byte-sorted JSON
canonicalization and SHA-256 prefix formatting, risking subtle drift (such as
UTF-16 vs UTF-8 key order).

Add one non-breaking, strictly additive public function on
`Elzoo.RecipePackage` under the existing Piece ID `domain/recipe-package`:

- `identity(map)` — validates that `map` is a non-struct map (`{:error,
  :invalid_shape}` otherwise), removes any `"identity"` key, validates the
  remaining map using the exact `plain/3` bounds check used by `decode/1`
  (plain JSON-compatible values only, valid UTF-8 string keys and strings,
  signed 64-bit integers, finite floats, proper lists, max container depth 32,
  max compact JSON bytes 2,097,152 -> `{:error, :invalid_shape | :too_large}`),
  and returns `{:ok, "recipe-package-v1:sha256:<64-lowercase-hex>"}` computed
  with the exact same `canonical/1` UTF-8-byte-sorted JSON encoder and SHA-256
  hash used by `decode/1`.

Keep `decode/1` and `encode/1` behavior, redaction (no caller-controlled values
in error reasons), and zero logs/telemetry/effects unchanged. Update
`pieces/domain/recipe-package/README.md`,
`pieces/domain/recipe-package/examples/recipe_package.exs` (to use
`Elzoo.RecipePackage.identity/1`), `pieces/domain/recipe-package/piece.json`
(grounding as needed), the Piece's entry in `docs/plans/release-plan.json`
(`manifest_sha256` and `note`, keeping primary `job`), and generated index
files.

Paths: `pieces/domain/recipe-package/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256`, `note` equal to `contract`,
keep primary `job`), and generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- For valid neutral package maps `base`, `{:ok, id} =
  Elzoo.RecipePackage.identity(base)` produces a valid
  `"recipe-package-v1:sha256:<64-lowercase-hex>"` string such that
  `Map.put(base, "identity", id)` passes `Elzoo.RecipePackage.decode/1` and
  agrees with the independent test oracle.
- Calling `identity/1` on a map that already carries an `"identity"` key
  (including a stale or mismatched value) excludes `"identity"` and returns the
  same `{:ok, id}`.
- UTF-8 byte-order sorting is exercised explicitly against a pair of keys where
  UTF-8 byte order differs from UTF-16 code-unit order (e.g., `"\u{E000}"` vs
  `"\u{10000}"`), confirming `identity/1` matches `decode/1` and is invariant
  under map key order while sensitive to list order.
- Adversarial inputs fail closed with fixed redacted reasons:
  - non-maps, structs, atom keys, tuples, arbitrary atoms, functions, improper
    lists, invalid UTF-8 binaries, and out-of-range integers ->
    `{:error, :invalid_shape}`;
  - container nesting > 32 levels and compact JSON byte size > 2,097,152 ->
    `{:error, :too_large}`.
- No logs, telemetry, or side effects are emitted by `identity/1`.
- `mix run pieces/domain/recipe-package/examples/recipe_package.exs` passes.
- Negative control (recorded and reverted): skip `plain/3` or swap UTF-8 key
  ordering in `identity/1`; the tests fail.
- `mix test pieces/domain/recipe-package/test`,
  `mix check --piece "$(git merge-base origin/main HEAD)"`, and
  `git diff --check` exit 0. Exact-head hosted `check-piece` is green, with one
  independent review and automated review (or authorized replacement) before
  the merge queue.
