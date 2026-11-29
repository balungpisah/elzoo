# ELZ-445 — assembly/checked-command: eliminate internal compile-time module cycle

- Dependencies: ELZ-439

## Outcome and scope

Reporting issue: #1083 (4 of 4).

`mix xref graph --format cycles --only-nodes` reports an internal module cycle
in `assembly/checked-command` between `lib/elzoo/checked_command/codec.ex` and
`lib/elzoo/checked_command/projection.ex` (`Codec`'s `@vocabulary_modules`
preloads `Elzoo.CheckedCommand.Projection` for cold-BEAM `:safe` term decoding,
while `Projection` calls `Codec`).

Eliminate the internal module cycle within
`pieces/assembly/checked-command/lib/**` through strictly internal restructuring
under the existing Piece ID `assembly/checked-command`:

- Remove `Elzoo.CheckedCommand.Projection` from `Codec`'s `@vocabulary_modules`
  and preserve full cold-BEAM `:erlang.binary_to_term(bytes, [:safe])` atom
  availability by declaring the Piece's persisted atom vocabulary directly in
  `Elzoo.CheckedCommand.Codec` (or `Elzoo.CheckedCommand.Values`, which `Codec`
  already preloads), so `Codec` has no compile-time or runtime reference to
  `Projection`.
- Keep all public APIs (including the `ELZ-439` helpers), stored formats,
  deterministic ETF encodings, and cold-BEAM PostgreSQL recovery behavior
  unchanged.
- If `piece.json` changes, update `manifest_sha256` in
  `docs/plans/release-plan.json` (keeping primary `job`) and regenerate index
  files.

Paths: `pieces/assembly/checked-command/**`, its `entries` row in
`docs/plans/release-plan.json` (if `piece.json` changes, keeping primary `job`),
and generated index files (`LEDGER.md`, `docs/plans/views.md`,
`docs/plans/dependencies.mmd`). New external dependencies: none.

## Acceptance

- `mix xref graph --format cycles --only-nodes` reports zero cycles containing
  any module under `pieces/assembly/checked-command/`.
- All existing `assembly/checked-command` tests pass unchanged, including
  cold-BEAM PostgreSQL recovery of a pruned Approval checkpoint without
  preloading `Elzoo.Approval` or `Elzoo.CheckedCommand.Projection`.
- Negative control (recorded and reverted): restore
  `Elzoo.CheckedCommand.Projection` in `Codec`'s `@vocabulary_modules`;
  `mix xref graph --format cycles --only-nodes` reports the cycle again.
- `mix test pieces/assembly/checked-command/test`,
  `mix check --piece "$(git merge-base origin/main HEAD)"`, and
  `git diff --check` exit 0. Exact-head hosted `check-piece` is green, with one
  independent review (durable state Piece) and automated review (or authorized
  replacement) before the merge queue.
