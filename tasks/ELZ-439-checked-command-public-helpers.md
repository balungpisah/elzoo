# ELZ-439 — assembly/checked-command: expose public stream/1, decode_stream/1, fold/1, and limits/0

- Dependencies: ELZ-418

## Outcome and scope

Reporting issue: #1080.

`Elzoo.CheckedCommand` currently exposes `new/2`, `execute/3`, `release/4`,
`result/3`, `resource/3`, and `maintain/3`, leaving hosts to call
`@moduledoc false` `Elzoo.CheckedCommand.Codec.stream/1`, reverse-engineer
`"cc1:"` deterministic ETF stream encoding for maintenance sweeps, and hardcode
internal record kinds, schema versions, and checkpoint bounds when configuring
a DurableLog Store.

Add four non-breaking, strictly additive public helpers on
`Elzoo.CheckedCommand` under the existing Piece ID `assembly/checked-command`:

- `stream(tenant)` — validates `tenant` under the Piece's identity rule (1..128
  valid UTF-8 bytes without NUL) and returns `{:ok, stream_name}` (matching the
  canonical `"cc1:"` deterministic ETF stream name used internally by
  `Elzoo.CheckedCommand.Codec.stream/1`) or `{:error, :invalid_request}`.
- `decode_stream(stream_name)` — decodes a canonical `"cc1:"` stream name back
  to `{:ok, tenant}` or `:error`. Must enforce `Elzoo.DurableLog.Codec.stream?/1`
  bounds (valid UTF-8 without NUL, 1..200 bytes), unpadded URL-safe Base64,
  safe deterministic term decoding (`:erlang.binary_to_term(bytes, [:safe])`
  with exact deterministic round-trip), `{:cc, 1, tenant}` structure, valid
  tenant identity, and exact canonical round-trip (`stream(tenant) == {:ok,
  stream_name}`). Rejects non-binaries, wrong prefixes, padded or non-canonical
  Base64, trailing/oversized bytes, non-deterministic ETF, unknown atoms, wrong
  tag/version/arity, and invalid tenant values.
- `fold(opts \\ [])` — returns the DurableLog fold map for
  `assembly/checked-command` streams:
  - `initial: nil`
  - `kinds: %{"checked_command" => :state_bearing, "checked_command_maintenance" => :state_bearing}`
  - `versions: [1, 2]`
  - `destinations`: caller-supplied `:destinations` option (default `[]`),
    validated as a proper list of `Elzoo.DurableLog.Codec.destination?/1`
    binaries
  - `reduce`: no-op reducer `fn state, _kind, _version, _payload -> state end`
  Raises `ArgumentError` on non-keyword `opts`, unknown keys, or invalid
  `:destinations`.
- `limits(opts \\ [])` — returns a valid DurableLog limits map meeting the
  Piece's record and checkpoint bounds, with defaults
  `%{max_record_bytes: 1_048_576, max_batch_size: 1, max_checkpoint_bytes:
  2_097_152}`. Accepts optional keyword overrides for `:max_record_bytes`
  (`1_048_576..9_223_372_036_854_775_807`), `:max_batch_size`
  (`1..9_223_372_036_854_775_807`), and `:max_checkpoint_bytes`
  (`2_097_152..9_223_372_036_854_775_807`). Raises `ArgumentError` on
  non-keyword `opts`, unknown keys, or out-of-range values.

Keep all existing public APIs, stored formats, and internal `Codec` behavior
unchanged. Update `pieces/assembly/checked-command/README.md`,
`pieces/assembly/checked-command/examples/elzoo/postgres_trigger_binding.exs`,
`pieces/assembly/checked-command/piece.json` (grounding as needed), the Piece's
entry in `docs/plans/release-plan.json` (`manifest_sha256` and `note`, keeping
primary `job`), and generated index files.

Paths: `pieces/assembly/checked-command/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256`, `note` equal to `contract`,
keep primary `job`), and generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- `Elzoo.CheckedCommand.stream/1` and `decode_stream/1` round-trip valid
  tenants (1-byte, 128-byte, multi-byte UTF-8) and agree with the stream written
  by `execute/3` and observed via `Elzoo.Outbox.pending/3` and
  `Elzoo.DurableLog.Store.read/3`.
- `stream/1` returns `{:error, :invalid_request}` for invalid tenants (non-binary,
  empty, 129 bytes, NUL byte, invalid UTF-8).
- `decode_stream/1` returns `:error` for non-binaries, wrong prefix, padded or
  non-canonical Base64 (including non-zero trailing bits or `+`/`/` alphabet),
  oversized strings (>200 bytes), non-deterministic ETF, unknown atoms, wrong
  tuple tag/version/arity, and encoded invalid tenants (empty, >128 bytes, NUL,
  invalid UTF-8).
- `fold/0`, `fold/1`, `limits/0`, and `limits/1` return valid DurableLog
  configurations (`Elzoo.DurableLog.Codec.fold_valid?/1` passes), raise
  `ArgumentError` on unknown keys, non-keyword options, invalid destinations,
  or below-minimum limits (including `max_checkpoint_bytes: 2_097_151` and
  `max_record_bytes: 1_048_575`), and construct both Memory and real disposable
  PostgreSQL Stores accepted by `CheckedCommand.new/2`, `execute/3`, and
  `maintain/3`.
- The PostgreSQL binding example runs and passes using `CheckedCommand.fold/1`
  and `CheckedCommand.limits/0`.
- Negative control (recorded and reverted): omit canonical re-encoding check or
  tenant validation in `decode_stream/1`; the adversarial stream decoding tests
  fail.
- `mix test pieces/assembly/checked-command/test`,
  `mix check --piece "$(git merge-base origin/main HEAD)"`, and
  `git diff --check` exit 0. Exact-head hosted `check-piece` is green, with one
  independent review (durable state Piece) and automated review (or authorized
  replacement) before the merge queue.
