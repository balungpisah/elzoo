# Elzoo standing goal

Build a source catalogue of honest, composable Cure/Elixir Pieces for reliable
systems. Developers take selected pieces into their own applications and own
the copied source and wiring. A Piece has an explicit interface, Contract and evidence. Pure
decision logic belongs in Cure where it fits; Elixir/OTP and maintained
libraries provide runtime/integration behavior; Adapters perform Effects at
declared boundaries.

This is a fresh project, not a promise to recreate the old Zoo repository or
all 402 historical patterns. The bootstrap starts with one small Assembly that
demonstrates typed composition, a bounded receiver, durable-state boundaries, a
representative Effect and an OTP Host. Further admitted Pieces may be selected
for a concrete product aim before a new Assembly example exists; follow the
[product-led roadmap](docs/plans/roadmap.md). Direct-library Recipes
can be adopted independently when their concrete usage is tested and scoped
in the Piece Ledger.

The reusable capability model spans SaaS, identity, money, task management
and agent orchestration. Coverage is recorded in docs/capability-coverage.md;
these are design cases, not implemented products or a quota of pieces to build.
Use existing libraries where their Contracts fit. Write only the missing policy
needed by a selected product aim or Assembly, using docs/capability-model.md
to choose its seam. Product possibility is conditional on accepted Contracts
and evidence, not a claim of an already working product.

## Working order

1. Read [AGENTS.md](AGENTS.md), [CONTEXT.md](CONTEXT.md), and the GitHub issue
   or request for the change.
2. Open a focused branch and implement only what the task and Contract need,
   with adversarial tests and honest grounding.
3. Open a pull request, get hosted CI (`check-hosted` and `gleam-hosted`) green
   and one independent review on behavioral/Contract/CI changes, then merge via
   GitHub.

GitHub issues and pull requests track live work; `registry/catalogue.json`,
per-Piece `piece.json`, and `LEDGER.md` hold the live catalogue index.

## Done means grounded and bounded

A task is done only when the implementation and Contract match the issue, hosted
checks pass on the merged head, external contracts are named rather than
presented as proofs, and required independent review is complete.

Proof, test, monitor and upstream contract remain distinct claims. Passing a
test does not prove an unbounded property. Better wording does not upgrade
evidence. A known limitation is a successful handoff when stated clearly.

## Batch boundary

The bootstrap is intentionally narrow. A bounded receiver is not the complete
historical receiver; a storage adapter is not a replicated database; one
effect adapter is not an integrations catalogue. Open an issue when a concrete
product aim or Assembly needs a missing capability. Do not open speculative
placeholders or require proof for every external operation.

See [AGENTS.md](AGENTS.md) for workflow, verification, review, and merge rules.
