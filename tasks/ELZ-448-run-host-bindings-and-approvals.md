# ELZ-448 — assembly/run-host: production host bindings, multi-provider AI adapters, and approval evidence

- Dependencies: ELZ-438

## Outcome and scope

Extend `pieces/assembly/run-host/**` under the existing Piece ID `assembly/run-host` to support production host bindings, multi-provider `integration/ai-text` adapters, and `:approval_evidence` controls:

1. **Multi-provider `integration/ai-text` adapters:**
   - Verify zero Anthropic hardcoding in `pieces/assembly/run-host/lib/`.
   - Add multi-provider `spec.ai` tests exercising distinct `Elzoo.AiText.Provider` implementations on the same host/Run with distinct providers, `usage` conversion functions, and EffectIntent keys (`Elzoo.RunHost.Ai.intent_key/3`).

2. **Expanded `spec.bindings` kinds, optional `spec[:effect_intent]`, and `observe/2` tracking:**
   - Expand admitted `spec.bindings` kinds in `Elzoo.RunHost.Runner` (`@kinds`) beyond `["finish", "ask_person", "nested_callable"]` to include `"tool_call"` and `"local_work"`. Keep any other kind (`"model_call"`, Resource kinds, `"wait_event"`, etc.) refused at start with `{:error, :outside_profile}`.
   - Add optional `spec[:effect_intent]` on `spec` (allowed as an optional key in `Elzoo.RunHost.Runner` `describe/2` without breaking callers that omit it):
     - Validate `spec[:effect_intent]` so its keys do not collide with `spec.ai` keys or host-owned keys (`:store`, `:clock`, `:host`, `:task_supervisor`, `:allow_volatile`), and each entry provides valid EffectIntent startup options.
     - Provision `spec[:effect_intent]` in `provision/1` with lease-fenced `Elzoo.EffectIntent.StoreHost` activation (`authorize/1`) and the Run's `task_supervisor` (inheriting the Run's group leader for teardown), merging with the `s.ai` intent options passed to `Elzoo.RunApprovalRelease` and `Elzoo.RunEngine` under `effect_intent:`.
   - Update `observe/2` in `Elzoo.RunHost.Runner` so `in_flight` tracks `"tool_call"` and `"local_work"` slots in `@in_flight` (`[:ready, :running]`) alongside `"model_call"`, and `refresh/1` keeps the Unit awake while any of them is in flight.

3. **Approval evidence and `waiting_approval` / `waiting_person` flow:**
   - Remove the `:approval_evidence` `{:error, :outside_profile}` refusal in `Elzoo.RunHost.Runner` (`handle_call({:control, _, %{kind: :approval_evidence}, _}, ...)`), so `Elzoo.RunHost.control/5` forwards `:approval_evidence` through full lease-admission, Attempt-refresh, and engine idempotency (`forward/3` + `Elzoo.RunEngine.control/4`).
   - Cover `waiting_approval` (via `:approval_evidence` control) and `waiting_person` (`ask_person` binding + `person_answer` input via `Elzoo.RunHost.input/5`) end-to-end.

4. **Documentation and manifests:**
   - Update `pieces/assembly/run-host/README.md` (`## Profile`, `## The spec`, `## Changes`), `pieces/assembly/run-host/piece.json` (`contract`, `limits`, `grounding`), and index files (`docs/plans/release-plan.json` `manifest_sha256` and `note` equal to `contract`, plus generated plan views).

Paths: `pieces/assembly/run-host/**`, its `entries` row in `docs/plans/release-plan.json` (keeping primary `job`), and generated index files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external dependencies: none.

## Acceptance

- Zero Anthropic hardcoding in `pieces/assembly/run-host/lib/`; multi-provider `spec.ai` test passes with at least two distinct `Elzoo.AiText.Provider` implementations, distinct `usage` conversions, and distinct `Elzoo.RunHost.Ai.intent_key/3` keys.
- `spec.bindings` admits `"tool_call"` and `"local_work"` (while still refusing `"model_call"`, Resource kinds, and `"wait_event"` with `{:error, :outside_profile}`).
- Optional `spec[:effect_intent]` is accepted when omitted, validated against collisions with `spec.ai` and host-owned keys, provisioned with lease-fenced `StoreHost` activation and Run group-leader teardown, and cleaned up on `reap/2` / `reap/3` / lease loss.
- `observe/2` reports `in_flight` for `"tool_call"` and `"local_work"` slots in `[:ready, :running]` so keep-alive keeps the Unit awake during their execution.
- `Elzoo.RunHost.control/5` forwards `:approval_evidence` through lease admission and Attempt refresh; end-to-end tests cover `waiting_approval` (with `:approval_evidence`) and `waiting_person` (`ask_person` + `person_answer` via `Elzoo.RunHost.input/5`).
- Negative controls (recorded and reverted): (1) restore `:outside_profile` refusal for `"tool_call"`/`"local_work"` or `:approval_evidence`, and (2) omit `spec[:effect_intent]` collision check; corresponding tests fail.
- Run `mix test pieces/assembly/run-host/test`, `mix check --piece "$(git merge-base origin/main HEAD)"`, and `git diff --check`; report commands and exit codes (or exact local-service limitation per `AGENTS.md`). Require a green exact-head hosted `check-piece`, independent review (durable/concurrent Piece), and automated review pass (or authorized replacement) before the merge queue.
