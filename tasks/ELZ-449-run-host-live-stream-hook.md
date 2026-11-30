# ELZ-449 — assembly/run-host: non-blocking live stream hook on spec.ai descriptors

- Dependencies: ELZ-448

## Outcome and scope

Extend `pieces/assembly/run-host/**` under the existing Piece ID `assembly/run-host` to add an optional non-blocking `:on_stream` callback hook on `spec.ai` descriptors:

- In `Elzoo.RunHost.Ai` (`pieces/assembly/run-host/lib/elzoo/run_host/ai.ex`), accept optional `:on_stream` on each `spec.ai` descriptor:
  - Must be `nil` (or omitted) or an arity-2 function `fn meta, frame -> _ end`; any other value fails spec validation (`:invalid_spec`).
- Back `:on_stream` with a per-Run stream forwarder process started under the Run's group leader (and unconditionally stopped on `reap/2`, `reap/3`, or lease loss/teardown alongside the Run's other processes).
- In `Elzoo.RunHost.Ai.configure/3` (or `Runner` configuration), inject a non-blocking emitter into `d.ai_text[:provider_config]`:
  - If `provider_config` is a map, inject via `Map.put(pc, :on_stream, emit)`.
  - If `provider_config` is a 1-arity function (`fn emit -> config end`), call it with `emit` to build the `provider_config`.
  - When `:on_stream` is `nil`/omitted on the descriptor, leave `provider_config` unchanged (preserving existing callers).
- The emitter must be non-blocking (e.g., `send` / `cast` to the per-Run stream forwarder) so slow, blocking, or raising `:on_stream` callbacks never block or crash the provider call, the EffectIntent owner, or the Run worker.
- Streaming must not alter durable settlement, `elzoo.ai-text.result` v1 payload bounds (65,536 bytes of compact JSON / 32 levels), or lease fencing.
- Update `pieces/assembly/run-host/README.md` (`## The spec`, AI model calls, `## Changes`), `pieces/assembly/run-host/piece.json` (`files` if a new module is added, `contract`, `limits`, `grounding`), and index files (`docs/plans/release-plan.json` `manifest_sha256` and `note` equal to `contract`, plus generated plan views).

Paths: `pieces/assembly/run-host/**`, its `entries` row in `docs/plans/release-plan.json` (keeping primary `job`), and generated index files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external dependencies: none.

## Acceptance

- Incremental streaming: a `spec.ai` descriptor with `:on_stream` (both map `provider_config` and 1-arity builder `provider_config`) receives streamed `(meta, frame)` events incrementally while the provider call is in flight, and the Run settles `completed` normally.
- Slow/blocking/raising sink isolation: a slow, blocking, or raising `:on_stream` callback does not block or crash the provider call, EffectIntent owner, or Run worker, and the Run still completes.
- Teardown cleanup: the per-Run stream forwarder process is unconditionally stopped and gone after `reap/2`, `reap/3`, and lease loss.
- Oversized completion refusal after streaming: a completion whose `elzoo.ai-text.result` v1 payload exceeds 65,536 bytes or 32 levels is still settled `refused` with `too_large` (`dispatched`, no actual) even after frames were streamed via `:on_stream`.
- Negative control (recorded and reverted): drop or bypass the emitter injection in `Ai.configure/3` (or make the emitter invoke `:on_stream` synchronously in the provider process); the incremental streaming or blocking-sink isolation test fails.
- Run `mix test pieces/assembly/run-host/test`, `mix check --piece "$(git merge-base origin/main HEAD)"`, and `git diff --check`; report commands and exit codes (or exact local-service limitation per `AGENTS.md`). Require a green exact-head hosted `check-piece`, independent review (durable/concurrent Piece), and automated review pass (or authorized replacement) before the merge queue.
