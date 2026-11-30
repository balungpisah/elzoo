# ELZ-450 — assembly/run-engine: cold result and transcript reads without a live engine

- Dependencies: ELZ-430

## Outcome and scope

Extend `pieces/assembly/run-engine/**` under the existing Piece ID `assembly/run-engine` to expose cold read entrypoints `Elzoo.RunEngine.read_result/3` and `Elzoo.RunEngine.read_transcript/3` that read directly from the durable state and event log (Unit store and RunApprovalRelease store) without starting a `RunEngine` GenServer, without claiming a Lease, and without mutating state:

1. **Cold read entrypoints (`Elzoo.RunEngine.read_result/3` and `Elzoo.RunEngine.read_transcript/3`):**
   - Read directly from the Unit store and `RunApprovalRelease` store without starting a `RunEngine` GenServer, without claiming a Lease, and without appending or mutating any Store records.
   - Enforce the exact same scope validation, limits validation, payload bounds, retention checks, `owner_snapshot` rechecks, and error taxonomy as live `Elzoo.RunEngine.result/3` and `Elzoo.RunEngine.transcript/3`.
   - Return `{:error, :not_found}` when the Run stream or record is absent.
   - Preserve live `Elzoo.RunEngine.result/3` and `Elzoo.RunEngine.transcript/3` behavior 100% unchanged.

2. **Tests and negative control:**
   - Add tests on both disposable PostgreSQL 19 and Memory backends covering completed, terminal, failed, pending, and absent (`{:error, :not_found}`) Runs, scope/limits/payload-bound/retention/`owner_snapshot` parity with live `result/3` and `transcript/3`, and verification that no `RunEngine` GenServer is started, no Lease is claimed, and no state is mutated.
   - Record and revert a negative control (e.g., bypass `owner_snapshot` recheck, return a different error when absent, or skip scope/limits validation in cold reads; corresponding tests fail).

3. **Documentation and manifests:**
   - Update `pieces/assembly/run-engine/README.md` (including `## Changes`), `pieces/assembly/run-engine/piece.json` (`contract`, `limits`, `grounding`), and index files (`docs/plans/release-plan.json` `manifest_sha256` and `note` equal to `contract`, plus generated plan views).

Paths: `pieces/assembly/run-engine/**`, its `entries` row in `docs/plans/release-plan.json` (keeping primary `job`), and generated index files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external dependencies: none.

## Acceptance

- `Elzoo.RunEngine.read_result/3` and `Elzoo.RunEngine.read_transcript/3` read directly from the Unit store and `RunApprovalRelease` store without starting a `RunEngine` GenServer, claiming a Lease, or mutating state.
- Cold reads enforce the exact same scope, limits, payload bounds, retention, `owner_snapshot` rechecks, and error taxonomy as live `result/3` and `transcript/3`, and return `{:error, :not_found}` when the Run stream or record is absent.
- Live `Elzoo.RunEngine.result/3` and `Elzoo.RunEngine.transcript/3` remain unchanged.
- Disposable PostgreSQL 19 and Memory tests pass, and a negative control is recorded and reverted.
- `README.md`, `piece.json`, and index files are updated and consistent.
- Run `mix test pieces/assembly/run-engine/test`, `mix check --piece "$(git merge-base origin/main HEAD)"`, and `git diff --check`; report commands and exit codes (or exact local-service limitation per `AGENTS.md`). Require a green exact-head hosted `check-piece`, independent review (durable/concurrent Piece), and automated review pass (or authorized replacement) before the merge queue.
