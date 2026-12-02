# ELZ-535 — integration/ai-embedding: accept `call_supervisor`, the Task.Supervisor a provider call must not outlive

- Dependencies: none

Refs #1114; the coordinator opens this task's own issue from this file, and
the PR closes it.

The order is: this task, then ELZ-536 (`assembly/knowledge-ingest`, which
passes the option), then ELZ-478. ELZ-478 depends on ELZ-536.

This task is a sequencing step, decided by the coordinator, so that
knowledge-ingest can name its supervisor before ELZ-478 moves the call out of
the send task. The option has a real meaning on this revision, which is
stated and tested below. State this in the PR, so that the review does not
read the option as a placeholder (`AGENTS.md` section 4).

No other open task touches `integration/ai-embedding` before this one. ELZ-478
(#1184) is open on the same files, but it merges after this task and takes its
changes in a merge of `main`.

## Outcome and scope

A change of the ready Piece `integration/ai-embedding` under the same Piece
ID, in `pieces/integration/ai-embedding/**`. One Piece directory, no shared
path.

Facts checked on `main` at `78c2cc67`. Confirm each when you start. If one
differs, stop and ask.

- `Elzoo.AiEmbedding.configure/1` (`lib/elzoo/ai_embedding.ex`) refuses every
  option that is not in `@options`, with `{:error, :configuration}`.
- `Elzoo.AiEmbedding.Config` (`lib/elzoo/ai_embedding/config.ex`) puts every
  field in `@enforce_keys`.
- `Elzoo.AiEmbedding.Adapter.exchange/4` (`lib/elzoo/ai_embedding/adapter.ex`)
  calls `provider.call/2` directly in the effect-intent send task. On this
  commit the provider call therefore runs in the send task.

### The change

- `configure/1` takes an optional `call_supervisor`. Its values:
  - `nil`, the default;
  - `:owner`;
  - a pid;
  - a name: an atom other than `nil`, `true`, `false` and `:owner`,
    `{:global, n}`, `{:via, mod, n}` with `mod` an atom, or `{name, node}`
    with both atoms (the forms `GenServer.whereis/1` resolves).

  Any other value is `{:error, :configuration}`. A pid or a name is not
  resolved at construction. Add the option to `@options`, and add the field
  to `Config` with its value.
- On this commit the option has no other effect: the provider call runs in
  the send task.
- README, Call path step 1, and the `configure/1` doc. Name the option and
  state exactly this:

  > `call_supervisor` (optional, default `nil`): a `Task.Supervisor` that a
  > provider call must not outlive, given as a pid, a name (an atom,
  > `{:global, n}`, `{:via, mod, n}` or `{name, node}`), or
  > `:owner` (the `Task.Supervisor` at the head of the send task's
  > `$ancestors`). On this revision the value is validated and kept and has
  > no other effect, because every provider call runs inside the send task.
  > So for a send that runs as a task of a `Task.Supervisor` (as the
  > EffectIntent owner's sends do), a stop of that supervisor by
  > `Supervisor.stop/1`, by its parent's stop or by its parent's death returns
  > only after the send task, and with it the call, has ended, whatever the
  > child shutdown. A direct kill of that supervisor does not wait. For a named
  > supervisor that the send does not run under, this revision gives no
  > guarantee.
- `piece.json`:
  - `config` contract: add "optional call_supervisor (nil, :owner, a pid or
    a name of a Task.Supervisor a provider call must not outlive)";
  - `limits`: add one line with the same text;
  - `grounding`: name the new test;
  - `files`: list a new test file if you add one.
- `## Changes` entry, non-breaking: "an optional input is added; nothing
  accepted before is refused, and no result changes". The section is created
  if `main` has none, and kept otherwise.
- Update the `entries` row: the new `manifest_sha256`, and `note` equal to
  `contract` (keep its primary `job`). Then regenerate the index files.

Paths:

- `pieces/integration/ai-embedding/**`.
- Its `entries` row in `docs/plans/release-plan.json`.
- The generated `LEDGER.md`, `docs/plans/views.md` and
  `docs/plans/dependencies.mmd`.

New external dependencies: none.

### Not in scope

- No guard, no new process and no change to `exchange/4`. ELZ-478 adds those.
- No change to `assembly/knowledge-ingest`. ELZ-536 makes that change.

## Acceptance

1. **Validated.**
   - Accepted: `nil`, `:owner`, a live pid, a dead pid, the atom
     `:some_name`, `{:global, :x}`, `{:via, Registry, {:reg, :x}}` and
     `{:some_name, :nonode@nohost}`.
   - Refused with `{:error, :configuration}`: `"sup"`, `{:via, "Registry",
     :x}`, `{"x", :nonode@nohost}`, `1`, `true`, `false` and `[]`.
   - Absent gives `nil`.
2. **Kept.** The returned `Config` holds the given value unchanged, and
   `inspect/1` of the `Config` still shows no secret.
3. **Guarantee by construction on this commit.**
   - Setup: a send runs as a task of a `Task.Supervisor` `sup`
     (`Task.Supervisor.async_nolink/2` around `Adapter.send_effect/1`). The
     Config has `call_supervisor: sup`, and in a second run
     `call_supervisor: :owner`. The scripted provider's `call/2` reports
     `self()` and `:entered` to the test, and blocks.
   - `Supervisor.stop(sup)` is called from another process. When it
     returns, the process that ran `call/2` is dead.
   - A second run kills the supervisor's parent. By `sup`'s `:DOWN`, that
     process is dead.
   - This holds whatever `call_supervisor` is; it pins the present design,
     which ELZ-536 relies on.
4. **No regression.** The existing ai-embedding tests pass unchanged, and so
   do the tests of `integration/ai-embedding-openai`,
   `integration/search-data` and `assembly/knowledge-ingest`. The last two
   need the services of `scripts/worker-services.py`.
5. **Negative controls.** Each is a temporary edit that is reverted and
   recorded in the PR:
   - Accept any value for `call_supervisor`: acceptance 1 fails.
   - Do not store the value in the `Config`: acceptance 2 fails.
   - Run `provider.call/2` in a process started with `spawn/1` (no link),
     and wait for its reply: acceptance 3 fails, because the call process is
     alive when the stop returns.
6. **Gates.**
   - Run `mix test pieces/integration/ai-embedding/test`.
   - Run `mix check --piece "$(git merge-base origin/main HEAD)"` with this
     worktree's own services.
   - Run `git diff --check`.

   Report each command and its exit code. Require a green exact-head
   `check-piece` and one light review: an optional input, with no runtime
   change.
