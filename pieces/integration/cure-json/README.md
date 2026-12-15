# integration/cure-json

Optional typed Cure-to-Jason string encoder with an Elixir input/error boundary.

## Use

`Elzoo.JsonBoundary.encode(string)` accepts a valid UTF-8 Elixir binary and returns `{:ok, json}` or an explicit validation/library error by translating to and from Cure's `{:String, codepoints}` runtime ABI around `Elzoo.Adapter.encode/1`. Compiled Cure callers invoke `Elzoo.Adapter.encode(value)` directly with Cure `String` values; its `@extern` routes through `Elzoo.JsonBoundary.encode_cure_string!/1` to decode `{:String, codepoints}` to a UTF-8 binary, call `Jason.encode!/1`, and re-wrap the JSON binary as `{:String, String.to_charlist(json)}`. This bridge is optional; `integration/json` alone does not pull in Cure.

This directory is a source bundle. See [consumption instructions](../../../docs/consuming.md) for copying selected pieces into a project.

## Dependencies

- Pieces: integration/json
- Providers: cure

## Grounding

- **type**: The pinned Cure compiler checks this source before emitting its BEAM. `cure/elzoo/adapter.cure`
- **test**: The named scenarios in this ExUnit file are executable evidence, not universal proofs. `test/elzoo/cure_json_test.exs`
- **upstream** (`cure`): Relies on the pinned Cure compiler and standard library.
- **assumption**: The `Elzoo.JsonBoundary.encode_cure_string!/1` extern signature and `Jason.encode!/1` wrapper accurately describe the upstream function; Elzoo does not prove their bodies.

## Limits

- String encoding only; use Jason directly for general JSON.
- The foreign implementation and extern signature are assumptions, not local proofs.

## Changes

- **2026-12-15 (breaking):** Routed `Elzoo.Adapter`'s `@extern` through `Elzoo.JsonBoundary.encode_cure_string!/1` (decoding Cure `{:String, codepoints}` to UTF-8 binary, calling `Jason.encode!/1`, and re-wrapping as `{:String, String.to_charlist(json)}`) and updated `Elzoo.JsonBoundary.encode/1,2` to bridge `{:String, codepoints}` across the boundary (Proposal #1737, #1758). What breaks: direct Elixir callers passing a raw Elixir binary straight to `Cure.Elzoo.Adapter.encode/1` (bypassing `Elzoo.JsonBoundary`) now raise `ArgumentError` instead of passing a raw binary to `Jason.encode!/1`, and `Cure.Elzoo.Adapter.encode/1` returns `{:String, codepoints}` rather than a raw binary; custom adapter modules passed to `Elzoo.JsonBoundary.encode/2` must accept and return `{:String, codepoints}`. `Elzoo.JsonBoundary.encode/1,2` preserves its Elixir UTF-8 binary input and `{:ok, binary()} | {:error, term()}` output, and compiled Cure callers passing Cure `String` values to `Elzoo.Adapter.encode/1` now succeed instead of crashing with `Protocol.UndefinedError`. **To move:** call `Elzoo.JsonBoundary.encode/1,2` from Elixir with UTF-8 binaries, or pass and handle `{:String, codepoints}` when calling `Cure.Elzoo.Adapter.encode/1` or implementing a custom adapter module.

Copied source is Apache-2.0. External packages retain their own licenses.
Evidence describes the recorded source bytes and selected scenarios. After
customization, rerun/adapt its checks; the receipt is provenance, not a proof
of your modified application.
