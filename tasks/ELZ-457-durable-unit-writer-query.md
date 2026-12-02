# ELZ-457 — runtime/durable-unit: read the model through Writer.query/3 and configure the explicit checkpoint hook

- Dependencies: ELZ-452

Part of the fix for #1125 (closed by ELZ-455).

## Outcome and scope

Change `pieces/runtime/durable-unit/**` under the existing Piece ID
`runtime/durable-unit`. `Elzoo.DurableUnit` reads its model with
`Writer.snapshot(writer).model` in `init/1` and after each committed append
(`lib/elzoo/durable_unit.ex`), which copies the Writer's whole replay state
(model, cursor and the per-record `seen` index) into the Unit on every step.
It starts its Writer with `checkpoint: %{fold_version: 1, decode: ...}`, which
reaches `Elzoo.Checkpoint` only through the Writer's hidden `apply`.

1. Read the model with `Writer.query(writer, & &1)` (default 5,000 ms call
   timeout, the one `Writer.snapshot/1` used; the model only,
   not the cursor or `seen`). An exit of that call keeps today's mapping
   (`{:indeterminate, :storage_unknown}` in `append/4`; recovery failure in
   `init/1`); `{:error, :query_failed}` cannot occur for the identity
   function and is mapped the same way.
2. Start the Writer with `checkpoint: %{fold_version: 1, decode: ..., recover:
   &Checkpoint.recover/5, take: &Checkpoint.take/4}`.
3. Tests stop calling `Writer.snapshot/1`
   (`test/elzoo/durable_unit_test.exs`, the snapshot-gap scenario): read the
   cursor with `:sys.get_state(writer).replay`, which is test-only access.
4. `README.md` and `piece.json`: no Contract change (inputs, outputs, stored
   format and guarantees unchanged); record the internal change in the
   grounding text.

Files changed in `runtime/durable-unit`: `lib/elzoo/durable_unit.ex`,
`test/elzoo/durable_unit_test.exs`, `README.md`, `piece.json`.

Paths: `pieces/runtime/durable-unit/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- `rg 'Writer\.snapshot' pieces/runtime/durable-unit` finds nothing.
- All existing durable-unit tests pass, including checkpoint, recovery,
  pruned-recovery and snapshot-gap scenarios.
- A test asserts that the Unit's Writer was started with the hook:
  `:sys.get_state(writer).checkpoint` holds `recover:
  &Elzoo.Checkpoint.recover/5` and `take: &Elzoo.Checkpoint.take/4`.
- Negative control, recorded and reverted: temporarily pass `recover: fn _,
  _, _, _, _ -> {:error, :unavailable} end` in `durable_unit.ex`; the Unit's
  start and restart fail with the recovery-failure reason
  (`{:shutdown, :durable_unit_recovery_failed}`), so the scenarios fail.
- Run `mix test pieces/runtime/durable-unit/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report the
  commands and exit codes. Durable-state Piece: local small gate, full
  independent review, green exact-head hosted `check-piece` and the automated
  review pass (or its authorized replacement) before the merge queue.
