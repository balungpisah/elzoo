# ELZ-443 — assembly/run-host: eliminate internal compile-time module cycle

- Dependencies: ELZ-438

## Outcome and scope

Reporting issue: #1083 (2 of 4).

`mix xref graph --format cycles --only-nodes` reports an internal module cycle
in `assembly/run-host` between `lib/elzoo/run_host.ex` and
`lib/elzoo/run_host/runner.ex` (`RunHost` starts `Runner`, while `Runner` calls
`RunHost.mark/0` and `RunHost.lease_reading/4`).

Eliminate the internal module cycle within `pieces/assembly/run-host/lib/**`
through strictly internal restructuring under the existing Piece ID
`assembly/run-host`:

- Extract the shared pure/lease-reading helpers (`lease_reading`, `lease_state`,
  `mark`, and monotonic time helper) downward into a leaf module under
  `lib/elzoo/run_host/` (`@moduledoc false`) so both `Elzoo.RunHost` and
  `Elzoo.RunHost.Runner` call downward.
- Keep all public APIs and existing `@doc false` helpers on `Elzoo.RunHost`
  (`lease_reading/3..6`, `lease_state/3`, `mark/0`) delegating to the leaf
  module so all existing tests and callers behave identically.
- List any new internal file in `pieces/assembly/run-host/piece.json` (`files`),
  update `manifest_sha256` in `docs/plans/release-plan.json` (keeping primary
  `job`), and regenerate index files.

Paths: `pieces/assembly/run-host/**`, its `entries` row in
`docs/plans/release-plan.json` (if `piece.json` changes, keeping primary `job`),
and generated index files (`LEDGER.md`, `docs/plans/views.md`,
`docs/plans/dependencies.mmd`). New external dependencies: none.

## Acceptance

- `mix xref graph --format cycles --only-nodes` reports zero cycles containing
  any module under `pieces/assembly/run-host/`.
- All existing `assembly/run-host` tests (Memory and PostgreSQL) pass
  unchanged, with zero public API, stored format, or behavioral changes.
- Negative control (recorded and reverted): restore an upward call from
  `Elzoo.RunHost.Runner` to `Elzoo.RunHost`; `mix xref graph --format cycles
  --only-nodes` reports the cycle again.
- `mix test pieces/assembly/run-host/test`,
  `mix check --piece "$(git merge-base origin/main HEAD)"`, and
  `git diff --check` exit 0. Exact-head hosted `check-piece` is green, with one
  independent review (concurrent/durable Piece) and automated review (or
  authorized replacement) before the merge queue.
