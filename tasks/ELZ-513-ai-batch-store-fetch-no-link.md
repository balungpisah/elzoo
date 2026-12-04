# ELZ-513 — integration/ai-batch: the store fetch and every provider call run through runtime/bounded-call, and the Piece's own guard goes

- Dependencies: ELZ-480, ELZ-507

Defects #1195 and #1340. The PR closes #1195 and #1340. An adopt task: `integration/ai-batch` uses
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
- **The store fetch** calls `Elzoo.BoundedCall.run(fun, c.store_timeout_ms)`,
  the plain form: the Adapter invokes `module.fetch/3` on the send task's
  node, whatever `call_supervisor` names, so a store registered by name on
  that node is found exactly as on `main`. Where the intent key and digests
  go from there is the host-supplied store's decision (a remote `server` pid
  receives them). Only the provider calls below go under `call_supervisor`.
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
  caller, and that a kill of the fetch's process is the local failure. The
  README, `piece.json` (contract and limits), the `configure/1` doc and the
  provider docs delegate exactly to ELZ-507 and state one rule: the stop of a
  call begins at its deadline; an answer or crash that reaches the guard
  before the work is ended wins, in either form, including one queued behind
  the stop; otherwise the call gives the timeout result; under a named
  supervisor the guard ordinarily gives the supervisor up to 500 ms to end the
  work before it kills it directly; crossing the deadline is therefore not a
  guaranteed failure, for a provider call or the store fetch (P4); the call
  may briefly outlive a caller
  that dies in flight (P5); the work is down before a normal return within
  ELZ-507's Limits (P6); the return time is per run (P6a), and on the
  named-supervisor path a late `:not_started` is followed by a plain run with
  the time left, none after the deadline; distribution backpressure can
  suspend the deadline handling (ELZ-507 Limits); an orderly stop of the named
  supervisor waits (P9). No new `## Changes` entry: no accepted input,
  output, stored format or guarantee of a copy changes. The Piece now does
  what it already claims. The kept ELZ-480 entry is corrected to that
  wording: the callback runs in `runtime/bounded-call`'s work process (linked
  to its guard and, under a named supervisor, its child), and a call in the
  plain form, also after a supervisor at `max_children`, takes no slot.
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
     suspended; do not assert that the stop waits for the guard;
   - the shared helpers that report a callback's guard (`held/4` and
     `observe/1`): find the guard as the callback's link that is not a
     `Task.Supervisor` (its `$initial_call` is not
     `{:supervisor, Task.Supervisor, 1}`), on every path, because in the
     supervised form the callback is linked to both its guard and the
     supervisor;
   - B27 (`:owner` with a remote head of `$ancestors`, and a remote pid given
     directly): trace `Task.Supervisor.start_child/3` on the reader with
     `:set_on_spawn` and match the call from any process, because under
     `runtime/bounded-call` the guard's start helper, not the reader, makes
     the start call;
   - B29 is removed: it loaded the mailbox and called
     `Elzoo.AiBatch.after_stop/1`, a part of the private guard that this task
     deletes. Its property, that an answer the guard finds behind the stop is
     returned rather than a timeout, is proved through the real guard by
     `result_behind_the_stop` (3e), for a read with and without
     `call_supervisor` and for a cancel write.
   `mix test pieces/integration/ai-batch/test` exits 0.
3a. **`no_private_guard`**: `pieces/integration/ai-batch/lib/**` has no
   `spawn_monitor`, `spawn_link`, `Task.async`, `Task.yield` or
   `trap_exit` (a grep in the PR record).
3b. **`start_reply_names_another_process`** (#1340, case 1): with
   `receive_timeout_ms` 1,000 and `total_timeout_ms` 1,000, `call_supervisor`
   names a stand-in that sets `$initial_call` to
   `{:supervisor, Task.Supervisor, 1}`, answers `{:start_task, args, _, _}`
   by `apply(Task.Supervised, :start_link, args)` (keeping the child's pid)
   and replies `{:ok, other}`, `other` an unrelated live process that the
   test owns and that records every message it receives. The stand-in then
   answers `runtime/bounded-call`'s release, `{:terminate_child, pid}` (with
   `:ok`, or `{:error, :not_found}` for a pid it does not hold), or exits on
   it; a stand-in that never answers it delays `:not_started` to about the
   deadline + 3,000 ms, and the read then gives `{:error, :timeout}` with no
   call.
   `Elzoo.AiBatch.status/2`, run in a `Task`, returns within
   `total_timeout_ms` + 1,000 ms (`Task.yield/2` gives a reply). By
   `runtime/bounded-call`'s identification rule (ELZ-507) the start did not
   commit, so the read runs the plain form once: the result is the read's
   normal result, and the provider's `status` callback ran exactly once.
   `other` is alive and received no message, the stand-in's child is dead,
   and the `Task`'s mailbox and monitors are empty at return.
3c. **`provider_unlinks_itself`** (#1340, case 2): a provider `status`
   callback that reports `self()` to the test, calls `Process.unlink/1` on
   each of its links and returns `{:ok, :ending}`. With the same bounds,
   without `call_supervisor`, and with it naming a live `Task.Supervisor`:
   `status/2` returns within `total_timeout_ms` + 1,000 ms with exactly
   `{:ok, %{state: :ending}}`, the callback ran exactly once, the reported
   process is dead at return, the `Task`'s mailbox and monitors are empty,
   and with the option `Task.Supervisor.children(sup) == []`.
3d. Negative controls for 3b and 3c, temporary edits of
   `pieces/runtime/bounded-call/lib/**` in the worktree, each reverted:
   - the guard takes the work's pid from the start reply without the work's
     identification: 3b fails (`other` receives the go, or is killed at the
     bound, and the read does not run in the plain form);
   - the guard watches the work through its link's `:EXIT` instead of its
     monitor: 3c fails in both forms (no return within `total_timeout_ms` +
     1,000 ms).
   Record both failures.
3e. **The cases of ELZ-553's reviews** (ELZ-553, issue #1348, was withdrawn
   for this task by the owner's decision; its pull request #1357 holds the
   stand-ins). Each runs `Elzoo.AiBatch.status/2` with `receive_timeout_ms`
   1,000 and `total_timeout_ms` 1,000 in a process that reports its result,
   elapsed time, `Process.info(self(), :messages)` and
   `Process.info(self(), :monitors)`, and the test waits for that report
   with its own bound, so a regression fails at the bound and never hangs
   the suite:
   - **`abandoned_start_leaves_nothing`** (P2, P8b, P8c): a stand-in starts
     the real child and lets it identify itself, then replies
     `{:ok, nil}`, `{:ok, :undefined}` or `{:ok, caller}`; a fourth stand-in
     kills itself before it replies. Every stand-in that lives on answers
     the release, `{:terminate_child, pid}`, as in 3b, or exits on it. Each
     read gives its normal result with
     exactly one provider call (the plain run after `:not_started`), and
     the reader has no message and no monitor left.
   - **`forged_identification`** (P8c, P6a): a stand-in starts no child,
     reads the call's reference from the start function's environment
     (`:erlang.fun_info/2`), identifies itself with its own pid and replies
     `{:ok, self()}`, then never answers. The forger is not linked to the
     guard, so the start does not commit (P8c): the read gives its normal
     result through the plain fallback, at once, with exactly one provider
     call, and nothing is left in the reader.
   - **`result_behind_the_stop`** (P4): the provider callback holds until
     the test has suspended its guard and seen the stop queued, then answers
     and ends; the guard is resumed. The read gives the provider's answer,
     not `{:error, :timeout}`, with and without `call_supervisor`, and once
     for a cancel write.
   - **`suspended_guard_is_killed`** (P6a): the callback blocks for ever and
     its guard is suspended for good. The read returns `{:error, :timeout}`
     within `total_timeout_ms` + 5,000 ms + 1,000 ms, and the callback's
     process and the guard are dead at the return, with and without
     `call_supervisor`.
   - **`guard_killed_mid_call`** and **`guard_killed_in_the_stop_wait`**
     (P6b, 13p): the callback traps exits; the test kills its guard while
     the call is in flight, and in a second run after the stop is queued in
     the suspended guard. The read returns `{:error, :provider_error}`
     within 2,000 ms of the kill, in flight and after the stop alike (a guard
     killed after the stop is `{:error, :crashed}` in ELZ-507), and the
     callback is dead at the return, with and without `call_supervisor`.
   - **`unlinked_then_stalls`** (P6, 23o): a callback that unlinks itself
     from each of its links and then blocks gives `{:error, :timeout}`
     within 2,000 ms, with the callback dead at the return, in both forms.
   If a case gives an outcome that ELZ-507 as merged does not promise, stop
   and ask; do not weaken the test, and do not change an output without a
   `## Changes` entry.
3f. Negative controls for 3e, temporary edits of
   `pieces/runtime/bounded-call/lib/**` in the worktree, each reverted:
   - the caller's wait for the guard after the stop without the second
     bound: `suspended_guard_is_killed` fails at its bound;
   - the guard drops an answer found behind the stop:
     `result_behind_the_stop` fails;
   - the work left to its link on the guard's death:
     `guard_killed_in_the_stop_wait` fails (the trapping callback is alive);
   - the guard watches the work through its link instead of its monitor:
     `unlinked_then_stalls` fails at its bound.
   No kill-order case or control is listed: ELZ-507 starts the work with
   `shutdown: :brutal_kill`, so a stop of the named supervisor kills it at
   once whatever order the caller kills in, and such a case could not fail;
   P9 and ELZ-507's own test cover the order. No flush control is listed:
   on the `:not_started` path every message the reader gets is taken by a
   receive before the flush, so it could not fail
   `abandoned_start_leaves_nothing`; ELZ-507's own P2 tests cover the flush.
   Record each failure.
3g. **The budget and the store's node** (the review of pull request 1389).
   With `receive_timeout_ms` 1,000 and `total_timeout_ms` 1,000, each read
   runs in a probe as in 3e:
   - a stand-in that starts the child and refuses the start 800 ms into the
     budget: the plain run gets only the time left, so a stalling callback
     gives `{:error, :timeout}` in 1,000 to 1,400 ms (a full new budget would
     give about 1,800 ms), with one callback;
   - a stand-in that replies `{:ok, nil}` and never answers the release: the
     late `:not_started` leaves no time, so the read gives `{:error, :timeout}`
     within 7,000 ms with no callback, the release asked and the child dead;
   - a real `Task.Supervisor` suspended while the start is pending: the read
     gives `{:error, :timeout}` within 2,000 ms with no callback, the
     `{:start_task, ...}` request is queued in the suspended supervisor's
     mailbox before it is resumed, and once it is resumed the late child ends
     without running it (its children are empty within 2,000 ms);
   - a store registered by name on the caller's node and `call_supervisor`
     `{name, node}` of a `Task.Supervisor` on a loopback peer node: the submit
     finds the staged body on the caller's node, the provider's `submit` runs
     on the peer, and the outcome is `submitted`.
   The stand-ins of 3b, 3e and 3g trap exits, so they live through their
   child's exit, and report each release. Where a stand-in replies with
   something other than a commit and stays alive (3b, the three live
   stand-ins of `abandoned_start_leaves_nothing`, and the silent release
   above), the test asserts the release and that the child is dead at the
   return; the deliberately dying stand-in of `abandoned_start_leaves_nothing`
   answers no release, and the test asserts that its real child has ended. The waits for the stop in `result_behind_the_stop`
   and `guard_killed_in_the_stop_wait` are bounded and match the guard's
   `{ref, :stop}`. Negative controls, each a temporary edit reverted: the
   plain run after `:not_started` with the full `total_timeout_ms`, or with at
   least 1,000 ms, fails the first two; a start helper that stalls before it
   sends the request fails the third (no queued request); the store fetch
   under `call_supervisor` fails the last.
4. Negative control, a temporary edit that is reverted: restore the
   `Task.async` / `Task.yield || Task.shutdown` body of `fetch/4`. Group 1's
   answered case then finds one `{:EXIT, pid, :normal}`, and group 2's caller
   dies with `:killed`. Record both failures.
5. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: the Piece reads a credential and sends an external effect), a
   green exact-head `check-piece`, and one review.
