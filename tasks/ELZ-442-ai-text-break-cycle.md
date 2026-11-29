# ELZ-442 — integration/ai-text: eliminate internal compile-time module cycle

- Dependencies: ELZ-079

## Outcome and scope

Reporting issue: #1083 (1 of 4).

`mix xref graph --format cycles --only-nodes` reports an internal module cycle
in `integration/ai-text` involving `lib/elzoo/ai_text.ex`,
`lib/elzoo/ai_text/adapter.ex`, `lib/elzoo/ai_text/binding.ex`, and
`lib/elzoo/ai_text/sink.ex`. Because consumers copy exported Pieces into host
repositories, the cycle appears in host `mix xref` checks and widens
recompilation cascades.

Eliminate every internal module cycle within `pieces/integration/ai-text/lib/**`
through strictly internal restructuring under the existing Piece ID
`integration/ai-text`:

- Extract shared preparation/checking or binding-validation helpers downward so
  module dependencies form a directed acyclic graph.
- Keep every public module, function, arity, return shape, binding digest,
  message tag (`{Elzoo.AiText, key, delivery}`), traced
  `Elzoo.AiText.Sink.deliver/4` call, and `@doc false` helper used by existing
  tests or dependents unchanged.
- If a new internal `.ex` file is added under `lib/elzoo/ai_text/`, list it in
  `pieces/integration/ai-text/piece.json` (`files`), update `manifest_sha256`
  in `docs/plans/release-plan.json` (keeping primary `job`), and regenerate
  index files.

Paths: `pieces/integration/ai-text/**`, its `entries` row in
`docs/plans/release-plan.json` (if `piece.json` changes, keeping primary `job`),
and generated index files (`LEDGER.md`, `docs/plans/views.md`,
`docs/plans/dependencies.mmd`). New external dependencies: none.

## Acceptance

- `mix xref graph --format cycles --only-nodes` reports zero cycles containing
  any module under `pieces/integration/ai-text/`.
- All existing `integration/ai-text` tests and dependent Piece tests pass
  unchanged (including `Elzoo.AiText.Sink.to_pid/1` message shape
  `{Elzoo.AiText, key, delivery}`, binding digest stability, and `run-host`
  `AiText.Sink.deliver/4` tracing).
- Negative control (recorded and reverted): restore an upward module reference
  inside `pieces/integration/ai-text/lib/`; `mix xref graph --format cycles
  --only-nodes` reports the cycle again.
- `mix test pieces/integration/ai-text/test`,
  `mix check --piece "$(git merge-base origin/main HEAD)"`, and
  `git diff --check` exit 0. Exact-head hosted `check-piece` is green, with one
  independent review and automated review (or authorized replacement) before
  the merge queue.
