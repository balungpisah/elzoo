# ELZ-451 — assembly/run-host: cold result and transcript reads without a live engine

- Dependencies: ELZ-450

## Outcome and scope

Extend `pieces/assembly/run-host/**` under the existing Piece ID `assembly/run-host` to expose cold read entrypoints `Elzoo.RunHost.read_result/4` and `Elzoo.RunHost.read_transcript/4` that delegate to `Elzoo.RunEngine.read_result/3` and `Elzoo.RunEngine.read_transcript/3` without starting or reserving a live Run:

1. **Cold read entrypoints (`Elzoo.RunHost.read_result/4` and `Elzoo.RunHost.read_transcript/4`):**
   - Delegate to `Elzoo.RunEngine.read_result/3` and `Elzoo.RunEngine.read_transcript/3` without reserving a `max_runs` slot, without claiming a Lease, without calling `fencing_proof`, and without starting any `RunEngine`, `Unit`, `Runner`, `AsyncWork`, or `EffectIntent` process.
   - Enforce the exact same scope, limits, payload bounds, retention, and profile/spec validation as live reads.
   - Return identical results and transcripts for completed, reaped, and sleeping Runs, and `{:error, :not_found}` when the Run is absent.
   - Preserve live `Elzoo.RunHost.result/4` and `Elzoo.RunHost.transcript/4` (including `{:error, :not_running}` when the Run is not live on the host) 100% unchanged.

2. **Tests and negative control:**
   - Add tests on both disposable PostgreSQL 19 and Memory backends covering completed, reaped, sleeping, and absent (`{:error, :not_found}`) Runs, scope/limits/payload-bound/retention/profile/spec validation parity, verification that `max_runs` slots are not reserved, no Lease is claimed, `fencing_proof` is not called, and no `RunEngine`/`Unit`/`Runner`/`AsyncWork`/`EffectIntent` process is started, and verification that live `result/4` and `transcript/4` still return `{:error, :not_running}` when not live.
   - Record and revert a negative control (e.g., bypass profile/spec validation, reserve a `max_runs` slot / claim a Lease, or alter live `result/4`/`transcript/4` behavior; corresponding tests fail).

3. **Documentation and manifests:**
   - Update `pieces/assembly/run-host/README.md` (including `## Changes`), `pieces/assembly/run-host/piece.json` (`contract`, `limits`, `grounding`), and index files (`docs/plans/release-plan.json` `manifest_sha256` and `note` equal to `contract`, plus generated plan views).

Paths: `pieces/assembly/run-host/**`, its `entries` row in `docs/plans/release-plan.json` (keeping primary `job`), and generated index files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external dependencies: none.

## Acceptance

- `Elzoo.RunHost.read_result/4` and `Elzoo.RunHost.read_transcript/4` delegate to `Elzoo.RunEngine.read_result/3` and `Elzoo.RunEngine.read_transcript/3` without reserving a `max_runs` slot, claiming a Lease, calling `fencing_proof`, or starting any `RunEngine`, `Unit`, `Runner`, `AsyncWork`, or `EffectIntent` process.
- Cold reads enforce the exact same scope, limits, payload bounds, retention, and profile/spec validation, returning identical results/transcripts for completed, reaped, and sleeping Runs and `{:error, :not_found}` when absent.
- Live `Elzoo.RunHost.result/4` and `Elzoo.RunHost.transcript/4` (including `{:error, :not_running}` when not live) remain 100% unchanged.
- Disposable PostgreSQL 19 and Memory tests pass, and a negative control is recorded and reverted.
- `README.md`, `piece.json`, and index files are updated and consistent.
- Run `mix test pieces/assembly/run-host/test`, `mix check --piece "$(git merge-base origin/main HEAD)"`, and `git diff --check`; report commands and exit codes (or exact local-service limitation per `AGENTS.md`). Require a green exact-head hosted `check-piece`, independent review (durable/concurrent Piece), and automated review pass (or authorized replacement) before the merge queue.
