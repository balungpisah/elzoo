# ELZ-536 — assembly/knowledge-ingest: name the step's Task.Supervisor as the embedding sends' `call_supervisor`

- Dependencies: ELZ-535, ELZ-499

Refs #1114; the coordinator opens this task's own issue from this file, and
the PR closes it.

**Order:** ELZ-535, then this task, then ELZ-478. ELZ-478 depends on this task.
This task comes after ELZ-499 because both change this Piece's `README.md`,
`piece.json` and `entries` row.

## Outcome and scope

A change of the ready Piece `assembly/knowledge-ingest` under the same Piece
ID, in `pieces/assembly/knowledge-ingest/**`. One Piece directory, no shared
path.

This Piece's Contract says that nothing of a send outlives its step
(`README.md`, embed step, "The owner and the supervisor stop before the step
returns, so a send never outlives its step"). Today that holds because the
embedding provider call runs inside the send task, which is a child of the
step's `Task.Supervisor`.

ELZ-478 will run the call in a process of its own, under a guard. By default
that guard takes no slot of any supervisor, and the call then ends only after
the send task, without the step's stop waiting for it. ELZ-478 keeps the
Contract only for a send whose Config names the step's supervisor as
`call_supervisor`. This task names it, so that the Contract holds by
construction both before and after ELZ-478.

Facts checked on `main` at `78c2cc67`. Confirm each when you start, after
ELZ-535 and ELZ-499 have merged. If one differs, stop and ask.

- `lib/elzoo/knowledge_ingest/steps.ex`:
  - `configure/2` builds the embedding Config with
    `AiEmbedding.configure(c.embedding ++ [tenant: tenant, sink: Sink.to_pid(self())])`.
  - `dispatch/4` calls it inside `supervised(fn sup -> ...)`. It then takes
    `task_sup = override(c, :task_supervisor, info(j), fn -> sup end)` and
    starts the owner with `task_supervisor: task_sup`, so the send tasks run
    under `task_sup`.
  - `classify/4` starts its owner with `sup`, and that owner never
    dispatches.
- `lib/elzoo/knowledge_ingest.ex` `probe/1`:
  - It refuses a host `embedding` keyword list that has `tenant` or `sink`.
    Those keys are this Piece's own.
  - Its result is checked at construction by `new/1`.
- `test/elzoo/knowledge_ingest_test.exs`, the test "3 a send still running
  when the step's deadline kills the work is killed with it" (835-845 on
  `78c2cc67`), asserts
  `refute Process.alive?(pid)` for the call process right after the job
  returns.
- After ELZ-535, `Elzoo.AiEmbedding.configure/1` accepts `call_supervisor`
  (`nil`, `:owner`, a pid or a name).

### The change

- **`Steps.dispatch/4`.**
  - Compute `task_sup` before the Config is built.
  - Build the Config with
    `Keyword.put(c.embedding ++ [tenant: tenant, sink: ...], :call_supervisor, task_sup)`.
    `Keyword.put/3` leaves exactly one `call_supervisor`.
  - Use `task_sup` both for the owner and for `call_supervisor`.
- **`probe/1`.** Refuse a host `embedding` list that has `call_supervisor`,
  as it refuses `tenant` and `sink`. `new/1` then returns
  `{:error, :invalid}`.
- **README.**
  - In the embed step, after "The owner and the supervisor stop before the
    step returns, so a send never outlives its step", add: "The embedding
    Config names the step's task supervisor as `call_supervisor`, so the
    provider call, too, ends before that supervisor's stop returns".
  - Where the host's `embedding` options are described ("The embed step
    supplies `task_supervisor` and, per attempt, the ingest's tenant and the
    sink"), add `call_supervisor` to what the embed step supplies, and state
    that a host-given one is refused.
- **`piece.json`.**
  - `config` contract: add "embedding call_supervisor supplied by the embed
    step (a host value is refused)".
  - `grounding`: name the new tests.
  - `files`: list a new test file if you add one.
- **`## Changes` entry (breaking, narrow).** "ELZ-536 (#1114): the embed
  step now supplies the embedding `call_supervisor` itself. What breaks: a
  host `embedding` list with `call_supervisor` (accepted since ELZ-535) is
  refused with `{:error, :invalid}`. How to move: remove the key."
- **Index.** Update the `entries` row: the new `manifest_sha256`, and `note`
  equal to `contract` (keep its primary `job`). Then regenerate the index
  files.

Paths:

- `pieces/assembly/knowledge-ingest/**`.
- Its `entries` row in `docs/plans/release-plan.json`.
- The generated `LEDGER.md`, `docs/plans/views.md` and
  `docs/plans/dependencies.mmd`.

New external dependencies: none.

### Not in scope

- No change to `integration/ai-embedding`.
- No change to the step deadlines or the wait.
- The test "3 a send still running when the step's deadline kills the work is
  killed with it" stays unchanged: it holds by construction.

## Acceptance

1. **Refused host key.** `new/1` with an `embedding` list that has
   `call_supervisor` (any value) is `{:error, :invalid}`, as with `tenant`.
2. **The option is passed.**
   - Setup: a test names its own `Task.Supervisor` `sup` through the
     existing `:task_supervisor` hook (`Hooks.on(env.hooks, :task_supervisor,
     fn _ -> {:override, sup} end)`). It traces
     `Elzoo.AiEmbedding.configure/1` for all processes
     (`:erlang.trace_pattern({Elzoo.AiEmbedding, :configure, 1}, true,
     [:local])` and `:erlang.trace(:all, true, [:call])`), and turns the trace
     off at the end.
   - The configure call of the dispatch has exactly one `call_supervisor`,
     and it is `sup`.
3. **The Contract by construction.**
   - Setup: the same hook names `sup`, and the scripted provider's `call/2`
     holds (`:hang`). The test calls `Supervisor.stop(sup)` from another
     process while the call is live.
   - When the stop returns, every pid in `Script.pids(env.script)` is dead.
   - This holds on this commit, because the call runs in the send task. It
     also holds after ELZ-478, because the option is honoured.
4. **No regression.**
   - The existing knowledge-ingest tests pass unchanged, including "3 a
     send still running when the step's deadline kills the work is killed
     with it".
   - The two tests "3 an unknown outcome and a provider that never answers
     fail :embedding_unknown" and "3 a send still running when the step's
     deadline kills the work is killed with it" pass 51 of 51 runs in one
     launch with `--repeat-until-failure 50` (select them by their current
     line numbers), with the services of `scripts/worker-services.py`.
5. **Negative controls.** Each is a temporary edit that is reverted and
   recorded in the PR:
   - Drop `call_supervisor` from `Steps.configure`: acceptance 2 fails.
   - Do not refuse the key in `probe/1`: acceptance 1 fails.
   - Pass `call_supervisor: sup` but start the owner with another
     supervisor: acceptance 2 still passes and acceptance 3 fails, because
     the send no longer runs under the named supervisor.
6. **Gates.**
   - Run `mix test pieces/assembly/knowledge-ingest/test` with the services
     of `scripts/worker-services.py`.
   - Run `mix check --piece "$(git merge-base origin/main HEAD)"` with this
     worktree's own services.
   - Run `git diff --check`.

   Report each command and its exit code. Require a green exact-head
   `check-piece` and one light review: a passed option and a refused host
   key, with no change to timing or storage.
