# ELZ-513 — integration/ai-batch: the store fetch and every provider call run through runtime/bounded-call, and the Piece's own guard goes

- Dependencies: ELZ-480, ELZ-507

Defect #1195. The PR closes #1195. An adopt task: `integration/ai-batch` uses
`runtime/bounded-call` (task ELZ-507) for its store fetch
and its four provider calls. It removes the private guard that ELZ-480 adds,
so no private copy remains in this Piece. It depends on ELZ-480 (pull request
#1188): both change `lib/elzoo/ai_batch.ex`, `lib/elzoo/ai_batch/adapter.ex`,
`README.md` and `piece.json`. It also depends on the new Piece's task,
because it calls that Piece. ELZ-480's acceptance tests must pass on the
shared Piece, with only the child-vs-guard adaptations in acceptance 3 below,
which catches any property that ELZ-480 merges and the shared Piece lacks.
Confirm the facts after both have merged.

## Outcome and scope

A change of the ready Piece `integration/ai-batch` under the same Piece ID, in
`pieces/integration/ai-batch/**`. One Piece directory, no shared path.

Facts checked on `main` at `ac5701ff`, and on the head `8aeb23f2` of pull
request #1188. Confirm each when you start.

- `Elzoo.AiBatch.SubmitAdapter.send_effect/1` reads the staged create body with
  `fetch/4` (`lib/elzoo/ai_batch/adapter.ex` 184-198):
  `Task.async(fn -> safe_fetch(...) end)`, then
  `Task.yield(task, c.store_timeout_ms) || Task.shutdown(task, :brutal_kill)`.
  The cancel write has no store fetch.
- `Task.async/1` links the task to the caller (the send task, or any process
  that calls `send_effect/1`). `Task.yield/2` takes the reply and demonitors
  the task, but does not unlink it. The task's `:normal` exit then reaches the
  still-linked caller. `Task.shutdown/2` unlinks first, so only the
  answered-in-time path leaves a signal.
- Two observable failures follow, both reproduced on `ac5701ff` with a
  temporary test file (removed afterwards):
  1. A caller that traps exits keeps `{:EXIT, pid, :normal}` in its mailbox
     after `send_effect/1` returns, `pid` being the fetch task (the #1195
     report). A GenServer caller logs it or crashes on it.
  2. A store fetch whose process is killed (a store module whose `fetch/3` runs
     `Process.exit(self(), :kill)`, or any kill of that process from outside)
     sends the `:killed` exit signal through the link. A caller that does not
     trap exits dies with `:killed`: the reproduction's caller ended
     `{:DOWN, _, :process, _, :killed}` and `send_effect/1` never returned. The
     `catch` in `fetch/4` cannot catch an exit signal. This breaks the Piece's
     own claim (`adapter.ex` comment at 184-187, README line 31, `piece.json`
     line 26) that a store that "blocks, raises, exits or answers otherwise is
     the same local failure as a missing body".
- ELZ-480 adds one guard for the provider calls (`Elzoo.AiBatch.bounded/2`).
  By default it is started with `spawn_monitor/1`. With the Config option
  `call_supervisor` it is a temporary child of the named `Task.Supervisor`,
  or started with `spawn_monitor/1` when that supervisor is not found or
  refuses it. It runs
  `submit/2`, `cancel/2`, `status/2` and `results/3` under `total_timeout_ms`,
  and maps a crash to `adapter_error` (writes) or `{:error, :provider_error}`
  (reads), and the bound to the `timeout` results. ELZ-480 leaves `fetch/4`
  unchanged.

## The change

- `piece.json` `dependencies` adds `runtime/bounded-call`.
- **The store fetch** calls `Elzoo.BoundedCall.run(fun, c.store_timeout_ms)`
  by default, and with `call_supervisor` the explicit form, as for the
  provider calls below.
  A returned `{:ok, {:ok, bytes}}` with a binary `bytes` is the body. Every
  other result (`{:error, :crashed}`, `{:error, :timeout}`, any other return)
  is today's local failure, with nothing sent and no credential read.
  `Task.async/1`, `Task.yield/2` and `Task.shutdown/2` leave `fetch/4`.
- **The four provider calls** run through `runtime/bounded-call` with
  `c.total_timeout_ms`:
  - with `call_supervisor: nil`, the plain form;
  - with `:owner`, `supervisor: :owner`;
  - with a pid or a name, `supervisor:` that value, and the plain form with
    the remaining time of `c.total_timeout_ms` (at least 0) after an
    `{:error, :not_started}` (ELZ-507 P8b: `fun` never ran,
    so the plain run is the only provider call).

  This replaces the Piece's own guard. The adoption
  brings the start of the work under a named supervisor inside
  `total_timeout_ms` (ELZ-507 P6a and scenario 13: a start still pending at
  the bound gives `{:error, :timeout}` and the late start runs nothing);
  remove the README sentence that puts the guard start outside
  `total_timeout_ms`. The results keep
  ELZ-480's mapping: `{:error, :crashed}` is the crash result, and
  `{:error, :timeout}` the timeout result. The private guard, with its
  `guard/4`, `stop/1` and `await_down/1` helpers in whatever form ELZ-480
  merged them, is deleted. Its README "mechanism, exactly" list is replaced by
  a reference to `runtime/bounded-call`'s properties.
- README: the `store_timeout_ms` line (line 31 on `main`), the store-fetch
  paragraph, and ELZ-480's total-bound paragraph name `runtime/bounded-call`.
  They say that every call leaves no reply, `:DOWN` or `:EXIT` message in its
  caller, and that a kill of the fetch's process is the local failure. No
  `## Changes` entry: no accepted input, output, stored format or guarantee
  of a copy changes. The Piece now does what it already claims.
- `piece.json`: the limits line (line 26 on `main`) and ELZ-480's guard limit
  and upstream claim name the dependency instead of the private mechanism;
  the test claim names the new scenarios. The Piece's `entries` row in
  `docs/plans/release-plan.json` gets the new `manifest_sha256` and `note`
  (keep its primary `job`). Then regenerate the index files.

Paths: `pieces/integration/ai-batch/**`, its `entries` row in
`docs/plans/release-plan.json`, and the generated `LEDGER.md`,
`docs/plans/views.md` and `docs/plans/dependencies.mmd`.

### Not in scope

ELZ-480's acceptance tests stay, with only the adaptations listed in
acceptance 3 below.

The same linked-task shape is in `integration/oauth-client`
(`lib/elzoo/oauth_client.ex` 735-758), `integration/webhook-out`
(`lib/elzoo/webhook_out/adapter.ex` 175-189), `integration/notification`
(`lib/elzoo/notification/transport.ex` 15-38) and `assembly/http-job`
(`lib/elzoo/http_job/call.ex` 18-31). They are other Pieces, each with its own
issue (#1214, #1215, #1216, #1217) and its own adopt task, not this task.

## Acceptance

Put the scenarios in the test file that ELZ-480 adds
(`test/elzoo/ai_batch_deadline_test.exs`), beside its B12.

1. **`submit_store_fetch_leaves_no_message`**: in a spawned process that traps
   exits, `Elzoo.AiBatch.SubmitAdapter.send_effect/1` for a staged submission
   in each of these cases: the fetch answers in time (the provider then
   answers); a store whose `fetch/3` raises; one that exits; one that never
   answers (`store_timeout_ms` 50). Each returns its existing result. After the
   return and 100 ms, the process holds no `{:EXIT, _, _}`, no
   `{:DOWN, _, _, _, _}` and no `{reference, _}` message, and its trap-exit flag
   is still `true`.
2. **`submit_store_fetch_killed`**: a store whose `fetch/3` runs
   `Process.exit(self(), :kill)`. In a process that does not trap exits,
   `send_effect/1` returns the same result as for a missing staged body (the
   existing scenario). The calling process is alive, the provider's `submit`
   was not called (`calls(:submit) == 0`) and the credential function was not
   called.
3. Every existing test of the Piece passes, ELZ-480's deadline, B12,
   default-takes-no-slot and fallback scenarios unchanged, now on the shared
   Piece. Under `runtime/bounded-call` the callback's process (the work), not
   the guard, is the supervisor's child and is linked to both. Adapt only
   these in `test/elzoo/ai_batch_deadline_test.exs`, and record each in the
   PR:
   - child hygiene: look up the callback's process, not the guard, among the
     children;
   - guard shutdown: under `runtime/bounded-call` the work is the child, and
     P9 holds whatever its child shutdown is, so keep the brutal-kill
     supervisor case and assert only that the stop returns with the
     callback's process dead;
   - the explicit-form invariant: find the guard as the link that is not the
     supervisor, and assert that when the stop returns (or the `:DOWN`
     arrives) the callback's process is dead, also while the guard is
     suspended; do not assert that the stop waits for the guard.
   `mix test pieces/integration/ai-batch/test` exits 0.
3a. **`no_private_guard`**: `pieces/integration/ai-batch/lib/**` has no
   `spawn_monitor`, `spawn_link`, `Task.async`, `Task.yield` or
   `trap_exit` (a grep in the PR record).
4. Negative control, a temporary edit that is reverted: restore the
   `Task.async` / `Task.yield || Task.shutdown` body of `fetch/4`. Group 1's
   answered case then finds one `{:EXIT, pid, :normal}`, and group 2's caller
   dies with `:killed`. Record both failures.
5. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: the Piece reads a credential and sends an external effect), a
   green exact-head `check-piece`, and one review.
