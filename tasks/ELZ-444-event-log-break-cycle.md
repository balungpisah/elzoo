# ELZ-444 — state/event-log: eliminate internal compile-time module cycle

- Dependencies: ELZ-427

## Outcome and scope

Reporting issue: #1083 (3 of 4).

`mix xref graph --format cycles --only-nodes` reports an internal module cycle
in `state/event-log` between `lib/elzoo/durable_log.ex` and
`lib/elzoo/durable_log/confirmation.ex` (`Elzoo.DurableLog` delegates
`confirm*` functions to `Elzoo.DurableLog.Confirmation`, while
`Confirmation` calls `Elzoo.DurableLog.validate_row/2` and
`Elzoo.DurableLog.canonical_bytes/1`).

Eliminate the internal module cycle within `pieces/state/event-log/lib/**`
through strictly internal restructuring under the existing Piece ID
`state/event-log`:

- Move canonical row serialization/digest/validation helpers
  (`canonical_bytes/1`, `digest/1`, `validate_row/2..3`, and field validation)
  downward into a leaf module (or `Elzoo.DurableLog.Codec`) so
  `Elzoo.DurableLog.Confirmation` calls downward without referencing
  `Elzoo.DurableLog`.
- Keep all public functions and structs on `Elzoo.DurableLog` (including
  `Elzoo.DurableLog.Record`, `canonical_bytes/1`, `digest/1`,
  `validate_row/2..3`, `preflight/3`, `replay/3`, `read/4`, `confirm/5`,
  `confirm_checkpoint/2`, `confirm_retention/2`, `confirm_ack/2`,
  `confirm_repair/2`) and all Cure laws/ABI unchanged.
- If a new internal `.ex` file is added under `lib/elzoo/durable_log/`, list it
  in `pieces/state/event-log/piece.json` (`files`), update `manifest_sha256` in
  `docs/plans/release-plan.json` (keeping primary `job`), and regenerate index
  files.

Paths: `pieces/state/event-log/**`, its `entries` row in
`docs/plans/release-plan.json` (if `piece.json` changes, keeping primary `job`),
and generated index files (`LEDGER.md`, `docs/plans/views.md`,
`docs/plans/dependencies.mmd`). New external dependencies: none.

## Acceptance

- `mix xref graph --format cycles --only-nodes` reports zero cycles containing
  any module under `pieces/state/event-log/`.
- All existing `state/event-log` tests (including Cure law checks and
  conformance tests) and ready dependent Piece tests pass unchanged, with zero
  public API, stored format, or behavioral changes.
- Negative control (recorded and reverted): restore an upward call from
  `Elzoo.DurableLog.Confirmation` to `Elzoo.DurableLog`; `mix xref graph
  --format cycles --only-nodes` reports the cycle again.
- `mix test pieces/state/event-log/test`,
  `mix check --piece "$(git merge-base origin/main HEAD)"`, and
  `git diff --check` exit 0. Exact-head hosted `check-piece` is green, with one
  independent review (durable state Piece) and automated review (or authorized
  replacement) before the merge queue.
