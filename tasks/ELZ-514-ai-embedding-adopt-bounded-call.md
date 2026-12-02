# ELZ-514 — integration/ai-embedding: the provider call runs through runtime/bounded-call, and the Piece's own guard goes

- Dependencies: ELZ-478, ELZ-507

An adopt task, so that one implementation of the guard remains. ELZ-478
(pull request #1184, head `2c0eee8b`, open) gives `integration/ai-embedding` a
private guard for its provider call. This task replaces that guard with
`runtime/bounded-call` (task ELZ-507). Refs #1114; the
coordinator opens this task's own issue from this file, and the PR closes it.
It depends on ELZ-478, which changes the same files, and on the new Piece's
task. ELZ-479 changes `integration/ai-embedding-openai` only, so no order with
it is needed.

## Outcome and scope

A change of the ready Piece `integration/ai-embedding` under the same Piece ID,
in `pieces/integration/ai-embedding/**`. One Piece directory, no shared path.

Facts checked on the head `2c0eee8b` of pull request #1184. Confirm each after
ELZ-478 has merged: its guard may change before the merge.

- `lib/elzoo/ai_embedding/adapter.ex` runs the provider's `call/2` in a call
  process linked to a guard that the send task starts with `spawn_monitor/1`.
  The guard traps exits and monitors the send task. A crash is the tag
  `adapter_error`, and the bound `total_timeout_ms` is the tag `timeout`
  (README and `piece.json` limits, as merged).
- These are the properties of `runtime/bounded-call` with
  `timeout_ms = total_timeout_ms`.

## The change

- `piece.json` `dependencies` adds `runtime/bounded-call`.
- The provider call runs through `Elzoo.BoundedCall.run(fun, c.total_timeout_ms)`.
  `{:ok, result}` is handled as today; `{:error, :crashed}` is `adapter_error`;
  `{:error, :timeout}` is `timeout`. The private guard and its helpers are
  deleted.
- README: the guard's mechanism list is replaced by a reference to
  `runtime/bounded-call`'s properties. `piece.json`: the limits and upstream
  claims that describe the private guard become a dependency claim. No
  `## Changes` entry: no result changes.
- The `entries` row gets the new `manifest_sha256` and `note` (keep its
  primary `job`). Then regenerate the index files.

Paths: `pieces/integration/ai-embedding/**`, its `entries` row, and the
generated `LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

1. ELZ-478's deadline test file (`test/elzoo/ai_embedding_deadline_test.exs`)
   passes unchanged, its trap-exit and no-message scenarios included. So does
   every other test: `mix test pieces/integration/ai-embedding/test` exits 0.
2. **`no_private_guard`**: `pieces/integration/ai-embedding/lib/**` has no
   `spawn_monitor`, `spawn_link`, `Task.async`, `Task.yield` or `trap_exit`
   (a grep in the PR record).
3. Negative control, a temporary edit that is reverted: call `call/2` directly
   in the send task. ELZ-478's stall scenario then fails (no `timeout` at the
   bound). Record it.
4. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one review.
