# ELZ-540 — core/payload-schema: the untrusted worker's heap cap covers its input, the guard holds no copy of the input and owns the backstop, an externally killed guard still leaves no worker, and each lifecycle step has a test that fails without it

- Dependencies: ELZ-539

Closes #1289, #1290,
#1291, #1292,
#1293 and #1294. All six are about
`run/3` of `Elzoo.PayloadSchema.Untrusted`, its tests and the text that
describes them, so they are one task. It depends on
ELZ-539, the task before it on the same files;
confirm the facts after it has merged.

Order against the callers: none of ELZ-471 (`integration/mcp-client`),
ELZ-472 (`integration/ai-text`) or ELZ-493 (`workflow/tool-registry`) needs
this task, and this task changes no result that their task texts name: they
map `{:error, :budget_exceeded}` like the other refusals. Issue #1113 (a
cyclic `$ref` that hangs admission and exhausts memory) is closed by ELZ-471
without it.

## Outcome and scope

A change of the ready Piece `core/payload-schema` under the same Piece ID, in
`pieces/core/payload-schema/**`. One Piece directory, no shared path.

Facts checked on `main` at `aac74485`. Confirm each when you start. If one
differs, stop and ask. Line numbers are those of `main` before the two
earlier tasks.

In `lib/elzoo/payload_schema/untrusted.ex`:

- **The input is copied to the guard, uncapped.** `run/3` (114-147) starts
  the guard with `spawn_monitor(fn -> guard(caller, tag, fun, backstop,
  guard_step) end)`, so `fun` (holding the schema for `build/2`, the
  compiled root and the value for `check/3`) is copied onto the guard's
  heap. The guard has no `:max_heap_size`.
- **The worker's first copy escapes its cap.** `guard/5` (149-199) starts the
  worker with `spawn_link/1`, which copies `fun` onto the worker's
  initial heap before the worker sets `Process.flag(:max_heap_size, ...)`
  (157-162). ERTS checks the cap only at a garbage collection, so a
  `check/3` whose validation allocates little never triggers one. Probes:
  `check/3` of `%{"type" => "array"}` on a 3,000,000-element list (about
  6,000,000 words) returns `:ok`; in `run/3` with a 6,000,000-element list,
  at `:worker_known` the guard (`max_heap_size` size 0) and the worker each
  have `total_heap_size` 12,834,421 words and the call returns
  `{:ok, 6000000}`. `heap_words` is 4,194,304.
- **An externally killed guard returns before its worker ends.** The caller
  returns `:overrun` on the guard's `DOWN` (`await/6` 207-208, and 133-135
  before the worker is known). A guard killed by `Process.exit(guard,
  :kill)` sends that `DOWN` at once. Its link signal to the worker is a
  different signal to another process, so nothing orders the two. A
  worker that traps exits (possible in `run/2`, whose `fun` is any
  function) survives and keeps running after `run/2` returned (probe: alive
  50 ms after `run/2` returned `:overrun`). For a worker that does not trap
  exits, 300 probes found no worker alive when `run/2` returned, but no
  documented order makes that certain. The same
  external kill of the guard or of the worker maps to `{:error,
  :budget_exceeded}` in `build/2` and `check/3`; the README does not say
  so.
- **The backstop timer is held by the node's timer server.** The worker
  arms `:timer.kill_after(backstop, self())` (155), a call to the
  node-wide `:timer_server`, which starts that server under `kernel_sup`
  when it is not running. The worker cancels it (173) only when `fun`
  answers within the work bound. On every other path (overrun, heap kill,
  crash, caller death, caller raise) the entry stays in the server's table
  until the backstop elapses (default 30 s, up to 600 s). Probe: 25 calls
  whose worker crashed, with `backstop_ms: 600_000`, added 25 entries, 25
  answered calls added none, and 10 work overruns of `check/3` added 10.
- **Stale or missing text.** The moduledoc (12-13) says "an unlinked
  worker". `limits/0` (45-49) calls `max_bytes` and `max_depth` the
  budgets of "one build or check"; `check/3` checks neither. The `explain/1`
  comment (281-284) says no schema reaches `:jsv_copy` or `:exception`;
  `%{"type" => "not-a-type"}` reaches `:jsv_copy` (JSV refuses it) and
  `%{"dependencies" => %{"a" => [1]}}` reaches `:exception`. The comment
  above `run/3` (96-106) says the guard "ends after the worker in every
  case".

In `README.md` and `piece.json`:

- `README.md` 180-181: the work runs "in a fresh worker started with
  `spawn_monitor` (never linked)". 210: "The caller receives only the
  result, flushes the monitor". 211-212: only bound kills are named as
  `{:error, :budget_exceeded}`. 213-216 and 226-228 disagree with each other
  about the copy of the input.
- `README.md` 280-281 and `piece.json` `grounding` (the `jsv` entry,
  reference `https://hexdocs.pm/jsv/0.27.0/JSV.html`) name JSV 0.27.0; the
  pin is 0.28.1 (ELZ-416). `piece.json` has no upstream grounding for the
  OTP behaviour that the lifecycle relies on.
- `piece.json` `limits` (14: "starts one short-lived worker process per
  build or check and nothing else"), `operations.control` (57: "one
  short-lived, unlinked worker per call") and `contract` ("run in an
  unlinked worker") describe the design before the guard.
- The governing rule (`README.md` 61-65, `piece.json` `contract`) says that
  the checker refuses where JSV would refuse the original. The rule list
  (`README.md` 86-90) accepts the `https://` spelling of draft-07, which JSV
  0.28.1 refuses, and hands it to JSV as the `http://` spelling. The rule
  sentence does not name that exception.

In `test/elzoo/payload_schema/untrusted_test.exs` (30 tests), each of these
temporary edits of `untrusted.ex` leaves every test passing (reproduced in
the issue):

- the caller sets `Process.flag(:trap_exit, true)` and never restores it;
- the `catch` of `run/3` (137-138) catches only `:error`, so a `throw` or
  `exit` in the caller leaves the guard, the worker, the monitor and the
  messages behind;
- the `flush(tag)` after the overrun kill (222) is removed;
- the second `flush(tag)` in the `catch` (144) is removed;
- and with the caller linked to the guard (`spawn_link` + `Process.monitor`
  instead of `spawn_monitor`), every `traced/1` test passes; only the three
  tests that use the `guard_and_worker/1` helper fail (27/30), by a match or
  argument error in the helper, not by an assertion about links.
- No test kills the worker or the guard from outside, and none runs from a
  caller that traps exits or calls `throw/1` or `exit/1`.

Timing in the same file: `assert ms < 500` (79, 306) and `ms >= 900 and ms <
3_000` (1429) depend on the load of the host. The caller-death test (643-664)
kills the caller after `Process.sleep(200)`. If the test process is
stalled longer than the worker needs to reach the work bound, the test
passes without exercising the caller's death. The worker-self-check test
(1270-1297) suspends the caller only after polling for the worker. A late
poll lets the caller's own sample stop the worker, so it tests the wrong
path. `held_guard/1` (771-791) can `refute_receive` before the caller waits.
The polls in `guard_and_worker/1` (21-30) fall back to `nil`. The
`refute Process.alive?(caller)` right after `Process.exit(caller, :kill)`
(659-660) is not a race: `is_process_alive/1` delivers the caller's earlier
signals first. Keep it.

## The change

- **No input on the guard.** The guard's closure holds only the caller, the
  tag, the backstop, the worker's pid and the test hook. Once it has started
  the worker and the guard (next bullet), the caller first sends `fun` to the
  worker in one message, `{tag, :work, fun}`, and only then calls the
  `:worker_known` hook.
- **The cap covers the worker's copy, and the caller knows the worker from the start.** The caller starts the worker with `:erlang.spawn_opt/2` and `[:monitor, {:max_heap_size, %{size: heap_words, kill: true, error_logger: false, include_shared_binaries: true}}]` (not linked to the caller), then starts the guard with the worker's pid; the guard links to the worker before anything else (a worker already gone makes the link fail, which the guard treats as the worker's end). The worker's first act is `Process.monitor(caller)`; it then waits for `{tag, :work, fun}` from the caller, or for the caller's `DOWN` (it then ends at once), runs `:erlang.garbage_collect()`, then `fun`. ERTS checks `max_heap_size` only when a garbage collection is triggered; this collection, with the copy live, makes that check certain before `fun` runs, so a copy over the cap kills the worker. (On OTP 29 the runtime also starts a collection by itself after taking in a message larger than the worker's heap; the worker does not rely on that.) So a caller that dies before the guard exists leaves no worker. A copy over the cap kills the worker: `{:error, :budget_exceeded}`.
  If the caller dies or raises, the guard kills the worker, as today. The
  guard's test hook gets one more step, `:before_link`, called before the
  link, so a test can hold the guard there.
- **The guard owns the backstop.** The guard arms
  `:erlang.send_after(backstop, self(), {tag, :backstop})` (a timer that
  ERTS cancels when the guard ends) and kills the worker when the timer
  fires. The worker calls nothing in `:timer`. The caller's own deadline check
  in `await/6` stays.
- **`run/2` returns only after both have ended.** On any path without an answer, the caller kills the worker if it is alive and waits for both the worker's and the guard's `DOWN` before it returns. So the claim holds for an external kill of either process, at any moment, and for a `fun` that traps exits.
- **Text.** `limits/0` doc: `max_bytes` and `max_depth` bound `build/1,2`;
  a `check/3` value is bounded by `heap_words` (its copy included) and
  `max_reductions`. `explain/1` comment: `:jsv_copy` is a schema that
  passes every rule and that `JSV.build/2` still refuses; `:exception` is a
  raise inside the scan or JSV. Both are refusals (`:invalid_schema`), not
  overruns. Moduledoc and the `run/3` comment: the two-process lifecycle as
  built. README "Untrusted schemas" (180-228): two processes per call, both
  started and monitored by the caller and neither linked to it; the worker
  has its cap set at spawn, and the guard links to it. The worker's copy of the schema and
  value counts toward the cap; the caller's own copy does not. The collection
  that runs while the input is live holds it and the new heap at once, so an
  input is refused well under `heap_words`. An input (the schema, or the
  value, as `:erts_debug.flat_size/1` counts its words) of up to a third of
  `heap_words` (1,398,101 words) is accepted in the tests; a larger one may be
  `{:error, :budget_exceeded}`. The exact point depends on how the runtime
  sizes the heap. The backstop
  timer belongs to the guard. An external kill of the guard or the worker is
  `{:error, :budget_exceeded}`. Replace "flushes the monitor" with what the
  caller does. The governing rule names the `https://` draft-07 exception.
  JSV 0.28.1 in the fit-table paragraph (280-281).
  **`piece.json`**: `contract`, `limits` (14, 17: drop "nor the copy of the
  schema and value into the worker"; the caller's own copy is still
  outside), `operations.control`, the `jsv` grounding reference
  `https://hexdocs.pm/jsv/0.28.1/JSV.html`, and one `upstream` grounding
  for OTP (`erlang:spawn_opt/2` `max_heap_size` checked at garbage
  collection, `erlang:garbage_collect/0`, `erlang:send_after/3` cancelled
  when its pid ends, monitors and `is_process_alive/1` signal order), with
  `otp` added to `providers`. The test grounding names the new scenarios.
- **`## Changes`** entry: `ELZ-540 (#1289 and the
  others): the untrusted worker's copy of its input now counts toward
  heap_words from the start, and a collection while it is live holds the
  input twice, so check/3 of a value whose copy exceeds a third of heap_words
  (1,398,101 words), or build/1 of such a schema, can be
  {:error, :budget_exceeded} where it could be :ok before; the guard holds no copy of the input (only the worker's result while it forwards it, which the worker's cap already bounds) and the node's
  :timer_server is no longer used. What breaks: such over-large values are
  refused. How to move: keep the input under the cap (the caller's own
  bound, for example mcp-client's descriptor bound, is far below it).`
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/core/payload-schema/**`, its `entries` row, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

In `test/elzoo/payload_schema/untrusted_test.exs`. `traced/1` additionally
records the caller's `:links` and `trap_exit` flag before the call and
asserts both unchanged after it. It also asserts that no `:link` or
`:getting_linked` trace event names the caller, and that `run/2` returned
after the `:exit` trace event of every spawned process (from the trace
order, not from timing).

1. **`the worker's copy counts toward the heap cap`**: `check/3` of
   `%{"type" => "array"}` on `List.duplicate(0, 3_000_000)` is `{:error,
   :budget_exceeded}`; on `List.duplicate(0, 100_000)` it is `:ok`. In a `run/3` whose `fun` holds a 500,000-element list and then waits for a message, with a hook at `:worker_known` that waits until the worker's `total_heap_size` exceeds 1,000,000 words: the guard's `total_heap_size` is under 10,000 words. `check/3` of `%{"type" => "array"}` on `List.duplicate(0, 650_000)` (about 1,300,000 words, under a third of `heap_words`) is `:ok`. A `run/2` whose `fun` allocates nothing over a 3,000,000-element list (`fn -> if length(huge) > 0, do: :held end`) is `:overrun`: the worker's collection before `fun` finds the copy over the cap.
2. **`the lifecycle leaves the caller as it was`**: every `traced/1` path of
   the existing test (answer, overrun by sample, overrun by the worker's own
   check, backstop, heap, crash) also runs from a caller with `trap_exit`
   set to `true`. The flag is still `true` afterwards, with no `{:EXIT, _,
   _}` message.
3. **`raise, throw and exit in the caller clean up`**: the raise test at each
   hook step is repeated for `throw/1` and `exit/1`. The kind and reason
   reach the test unchanged, and nothing is left. One more case uses `fn ->
   :ok end` as `fun`: its hook at `:worker_known` waits until the
   `{tag, :result, _}` message and the guard's `DOWN` are both in the
   caller's mailbox (`Process.info(self(), :messages)`) and then raises.
   The mailbox is still empty after the call.
4. **`an answer that crosses the overrun kill is flushed`**: `run/3` with
   `backstop_ms: 1_000`, a `fun` that answers at once, and a `:sampling`
   hook that waits until `{tag, :result, _}` is in the caller's mailbox and
   then sleeps past the deadline. The call returns `:overrun`, and
   `traced/1` finds no message left.
5. **`an external kill of the worker or the guard`**: during a `check/3` of
   the 30-level fan-out schema, `Process.exit(worker, :kill)` gives `{:error,
   :budget_exceeded}`, and so does `Process.exit(guard, :kill)`. In both
   cases `traced/1` passes. With `run/2` and a `fun` that sets `trap_exit`
   and sleeps, `Process.exit(guard, :kill)` makes `run/2` return
   `:overrun` only after the worker's `:exit` trace event. A hook at `:guard_started` that kills the guard before the guard has linked (the guard held at its `:before_link` hook step): `run/2` returns `:overrun` only after the worker's `:exit` trace event. A caller killed by a hook at `:worker_spawned` (a new caller hook step, called after the worker's spawn and before the guard's): the worker ends (monitor it from the test; 30,000 ms is only the failure bound), and no guard was started.
6. **`no timer server entry`**: with `backstop_ms: 600_000`, 25 calls whose
   worker crashes and 10 work overruns leave the size of `:timer_server`'s
   table as it was, read through `:sys.get_state/1` after starting the server if it is not running (`:timer.start/0`). No call to the `:timer`
   module is traced during the calls (`:erlang.trace_pattern/3` on `:timer`).
   The backstop test (an idle worker stopped after `backstop_ms: 1_000`)
   still passes.
7. **Timing.** Replace `assert ms < 500` and `ms >= 900 and ms < 3_000` with
   the `within/2` deadline and `explain/1` `:cycle` (79, 306), and with "not
   before 1,000 ms" plus the deadline (1429). Rewrite the caller-death test
   (643-664) and the worker-self-check test (1270-1297) on the `:caller`
   hooks, as the hold at `:worker_known` already does (747-753). In each,
   assert from the trace that the intended path ran: the worker's `DOWN`
   reason is `:killed` sent by the guard after the caller's `DOWN`, or the
   worker's own exit reason `:budget_exceeded`. `held_guard/1` waits until the
   caller is in its `receive` (`Process.info(caller, :current_function)`, or
   a hook) before `refute_receive`. `guard_and_worker/1` fails with a message,
   not a match error, when it finds no pair.
8. Every existing test of the Piece passes: `mix test
   pieces/core/payload-schema/test` exits 0, and `mix test
   pieces/core/payload-schema/test --repeat-until-failure 20` exits 0 under
   the gate's scheduler limit.
9. Negative controls, temporary edits that are reverted, each recorded with
   the failing group:
   - the caller sets `trap_exit` and does not restore it: group 2 fails;
   - the `catch` catches only `:error`: group 3 fails;
   - remove the `flush(tag)` in the `catch` (one tagged message type, one flush): group 3 fails;
   - remove the `flush(tag)` after the overrun kill: group 4 fails;
   - start the guard with `spawn_link` + `Process.monitor`: the `traced/1`
     link assertion fails in group 2;
   - on the guard's `DOWN`, neither kill nor wait for the worker: group 5 fails (in the `:before_link` case the worker stays alive after `run/2` returned).
   - drop the worker's monitor of the caller: the `:worker_spawned` case of group 5 fails (the worker stays alive).
   - capture `fun` in the guard's closure again: group 1's guard `total_heap_size` assertion fails;
   - no control for the worker's `:erlang.garbage_collect()`: ERTS checks `max_heap_size` only when a garbage collection is triggered (OTP `erlang:process_flag/2`, `max_heap_size`: "The size check is only done when a garbage collection is triggered"), which is why the call stays. On OTP 29 the runtime also starts a collection by itself after taking in a message larger than the worker's heap, so an input over the cap is refused with or without the call. Without the call the outcome can change only for an input above a third of `heap_words`, which the Contract leaves open (it "may be" refused), so no group asserts it and no control on promised behaviour can fail (record the run with the call removed in the pull request, with the sizes whose outcome changed);
   - restore `:timer.kill_after/2` in the worker: group 6 fails.
10. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff
    --check` exit 0 (local gate: untrusted input, concurrency), a green
    exact-head `check-piece`, and the full review of `AGENTS.md` section 6.
