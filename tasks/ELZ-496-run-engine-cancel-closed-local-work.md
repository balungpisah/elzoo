# ELZ-496 — assembly/run-engine: local work closed by its Attempt or its Run ending is cancelled

- Dependencies: ELZ-482, ELZ-494

Owner decision (2026-12-02), following the drafting of ELZ-482: local work
whose Attempt or Run ends is cancelled, not left to run to its deadline.

## Outcome and scope

Change `pieces/assembly/run-engine/**` under the existing Piece ID
`assembly/run-engine`. One Piece directory; no other Piece and no shared
path. The task depends on ELZ-482 and ELZ-494 because all three change
`lib/elzoo/run_engine.ex` and `README.md`. It also builds on ELZ-482's rule
that a key leaves `s.work` when its slot settles, and on its test-fixture
option for AsyncWork `max_concurrency`.

Facts checked on `main` at 5eb2d6fd (lines of
`pieces/assembly/run-engine/lib/elzoo/run_engine.ex`; confirm each when you
start, after ELZ-482 and ELZ-494 have merged; if one differs, stop and ask):

- Every fold step that ends running local work goes through `close_local/3`
  (about lines 1147-1180). It settles each selected `local_work` slot in
  `:running` as `failed` (refusal reason `local_closed`, correlation
  `loss: :unavailable`). Its callers are:
  - the cancel control's step (about line 833, only while no stop is
    pending);
  - a Run view that changes the Attempt (`transition/2` for `:run_view`,
    about lines 503-509, then `close_attempt/3`);
  - the end of the Run (`close_run/2`, about lines 1187-1193, from a
    terminal Run view and from a protocol step that leaves the lifecycle
    `:terminal`, about line 757).
- `close_run/2` skips every slot that a request-cap stop retains
  (`retains?/3`). A retained slot stays `:running` after the Run ends, and
  its task's own outcome settles it (test "a cancel control that loses to a
  request-cap stop that its current/1 took from a Resource outcome cancels no
  work", in the `losing_cancel_keeps_the_work` describe block,
  `run_engine_stop_attempt_test.exs:658`).
- The expiry pass (`expire_waits/2`, about lines 1677-1712) settles a
  `local_work` slot whose `deadline_ms` the input's `at_ms` has reached as
  `expired` (correlation `loss: :timed_out`). It uses the engine clock. The
  task's AsyncWork deadline is monotonic time, computed at dispatch from
  `slot.deadline_ms - at` (about line 4112).
- The engine calls `AsyncWork.cancel/2` in one place only. In
  `submit_ingress/7` (about lines 2846-2853), after the drain, it cancels the
  keys that `closed_local/3` returns. Those are computed only when the
  `cancel_work` argument is true, which only the cancel control passes, and
  only while no stop is pending (about lines 2878-2893). Every other closure
  leaves the task running. This includes the Run views that `sync_run/1`
  commits through `do_commit/3` (about line 5379), which is how an Attempt
  change and a terminal Run view usually arrive. Under `assembly/run-host`
  (AsyncWork `max_concurrency: 1`), such a task fills the Run's only slot.
  Each later `local_work` dispatch then gets `{:error, :capacity}` and is
  settled `failed`/`local_unavailable` (about lines 4116-4118) until the old
  task's deadline.
- `AsyncWork.cancel/2` on an active ref kills the task at once, including a
  task that traps exits, releases its capacity, and offers
  `{:lost, :killed}` once. On an unknown or settled ref it returns
  `{:error, :late}` and offers nothing (`pieces/runtime/async-work/README.md`;
  `async_work.ex` `handle_call({:cancel, ...})`).

### The change

1. **One rule for every closure.** After each record that the engine
   commits (through `submit_ingress/7` and through `do_commit/3`, the two
   places that step the Unit), the engine cancels the held task of every
   `local_work` slot that matches all of these:
   - the slot was `:running` before the record;
   - it is no longer `:running` after the record;
   - the record is not that slot's own task outcome.
   This covers a cancel control, a change of Attempt, the end of the Run and
   the expiry pass, on every path: an input, a control, a delivered outcome,
   an outside event, a Run view from `sync_run/1`, and the records of a
   start or replacement recovery. A slot that a request-cap stop retains is
   not closed, so its task runs on and settles it, as today. A cancel that
   loses to a pending stop closes nothing, so it cancels nothing, as today.
   A duplicate (`{:ok, :unchanged}`) or a refused record cancels nothing.
   ELZ-482 drops a key from `s.work` when its slot settles, so the rule takes
   the refs of the slots that were `:running` before the record from
   `s.work` before the step, and cancels those whose slot the record closed.
2. **When.** The cancel follows the commit of the closing record at once,
   before the engine dispatches anything after that record in the same call
   or drain. So a new Attempt's first `local_work` finds the capacity
   already free. The cancel is never sent before the closing record has
   committed. A refusal before the step (for example a failed lookup of the
   input's ID, `{:error, :unavailable}` with no halt) commits nothing and
   cancels nothing. A failed or indeterminate Unit step halts the engine
   (`storage_failure/2`, `run_engine.ex` about lines 5410-5424, or
   `:delivery_unknown`) and sends no cancel; that task then runs to its own
   deadline, as item 3 says under "If the cancel is lost".
   `closed_local/3` and the `cancel_work` argument are removed, and the
   cancel control uses the same rule.
3. **What "cancelled" means.** The record that closed the slot is the
   engine's only record of it: `failed`/`local_closed` with
   `loss: :unavailable`, or `expired` with `loss: :timed_out`. The cancel
   adds no record of its own; it is volatile.
   - **The task:** AsyncWork kills it. A side effect that the task already
     started is not undone and not reported. `local_work` must be a trusted,
     bounded computation with no external effect (AsyncWork's Need). Work
     with external effects belongs in `tool_call` and EffectIntent, and the
     README says so beside this rule. The engine claims nothing about how
     far a killed task got.
   - **Late outcome:** AsyncWork gives each work exactly one offer (first
     terminal decision wins). It is `{:lost, :killed}` when the cancel came
     first, or `{:completed, _}` when the completion crossed the cancel (then
     `cancel/2` returns `{:error, :late}` and offers nothing more). That one
     offer reaches a slot that is already settled. The late offer is committed
     as a protocol input classified late, which does not settle its own slot again: it changes neither that slot, nor its Budget, nor what the pattern
     is given. Like every input it carries the time at which it was offered
     and the Attempt of its slot. When that Attempt is still the Run's
     Attempt, its expiry pass settles any other wait whose deadline that time
     has reached, exactly as any input at that time would. When a change of
     Attempt closed the slot, the offer is an input of a stale Attempt: it is
     classified late before any expiry pass and expires nothing, and the next
     input of the current Attempt at that time does. The key has already left `s.work`
     (ELZ-482).
   - **Retry:** the pattern of a closed Attempt or an ended Run gets no
     further turn, so nothing retries in it. A Budget entry of the closed
     work stays final unknown (unchanged). A new Attempt's pattern may
     dispatch the same work again; that is the consumer's decision, as
     today, and the engine adds no retry of its own.
   - **If the cancel is lost:** if the engine stops between the commit and
     the cancel, or AsyncWork is unavailable, the task runs to its own
     deadline. Its late outcome is committed as a protocol input classified
     late and does not settle its own slot again (its expiry pass applies
     only while its Attempt is current, as in Late outcome above). Under
     `assembly/run-host`, the Run's teardown kills it.
4. **Tasks of an earlier engine process are the host's duty.** An engine
   that starts on an existing journal holds no task of its predecessor (it
   records `local_restart` for each running slot) and cannot cancel one:
   AsyncWork has no listing, and its Contract says "Before reestablishing a
   cap, the host must tear down the predecessor's task subtree". The README
   states this as a duty of the host that builds the engine.

   Under `assembly/run-host`, no task of an earlier engine can hold the slot
   of a new one. Checked on `main` at 5eb2d6fd; ELZ-482 and ELZ-483 change
   none of this:
   - **Each start makes its own.** Each start or wake of a Run is a new
     worker that starts its own Task.Supervisor and its own AsyncWork
     (`max_concurrency: 1`) before its engine (`run_host/runner.ex:168`,
     `:179`, `:618-627`, `:679`). There is no other path that starts an
     engine.
   - **One per Run, reservation held until teardown.** A new worker for a
     `run_ref` starts only when the Run has no reservation
     (`run_host.ex:866-886`). The reservation is freed only after a
     confirmed teardown (`run_host.ex:1472-1477`, `finish/3`, `free/3` at
     `:1575`).
   - **The teardown kills every process of the Run, tasks included.** The
     worker sets the Run's group leader first, so AsyncWork, the task
     supervisor and every task inherit it (`runner.ex:94-96`). The teardown
     kills the engine, then every member of that group until none is left,
     traps-exit tasks included (`run_host.ex:1607-1621`, `kill_group/1` at
     `:1654-1676`).
   - **An engine crash or exit tears down the whole Run.** The worker links
     the engine and AsyncWork and stops when either exits
     (`runner.ex:939-944`). The host monitors both (`{:track, ...}`) and
     tears the Run down on their exit or the worker's (`run_host.ex:834-841`;
     `down/6` at `:1392-1426`; README "Processes and teardown", line 265).
     A failed start does the same, and so do ELZ-483's start timeout and its
     reap of a starting Run.
   - **When the host stops, it stops every Run's group.** It does so in its
     `terminate/2` (`run_host.ex:854-858`).
   - **A host that is killed:** the worker ends through its link, and the
     processes that the worker started, AsyncWork and its tasks among them,
     end with it (README lines 65-71). Before a replacement host's
     wake starts an engine on that journal, the caller's `fencing_proof`
     must attest that no predecessor process can still act (README Recovery,
     line 498).
   - **Takeover by another node:** on the losing node, a lost or expired
     lease fences the Run with the same teardown.

   So the limit applies only to a host other than run-host that reuses an
   AsyncWork controller or Registry name across engine processes, and it is
   stated there as that host's duty.

### Declared rules that change

5. `README.md`, "First stop wins" (about lines 905-916). This text is
   replaced:

   > A `cancel` control cancels, after its drain, the AsyncWork tasks of only
   > the local work that its committed cancel closed; ... The cancel intent
   > comes from the cancel control itself, never from a caller's context: an
   > input whose context holds `cancel_work: true` cancels no task, also when
   > its expiry pass settles running local work.

   The new text states the rule of items 1-3. It keeps these sentences:
   - a cancel that loses to a pending stop closes and cancels nothing;
   - the local work that a request-cap stop retains runs on;
   - a caller's context never cancels anything by itself: an input with
     `cancel_work: true` cancels exactly what the same input without it
     cancels.
6. `README.md`, the text that ELZ-482 adds, "a slot that recovery closes
   otherwise (a change of Attempt, the end of the Run) keeps the existing
   rule (its task runs on to its own deadline ...)". It now reads that such
   a slot's task is cancelled by the rule of item 1.
7. `README.md`, the test descriptions that state the old rule: the
   `losing_cancel_keeps_the_work` paragraph (about lines 2508-2515: "settles
   that work in its expiry pass and cancels no task") and the summary
   (about line 2942: "only a `cancel` control cancels tasks, those of the
   local work that its committed cancel closed, never from a caller's
   context"). Add item 4: the host's duty, and the reason that `assembly/run-host`
   meets it, and the README note that `local_work`
   has no external effect.
8. `piece.json` `contract`: the clause "(no charge stop, cancel record,
   closed local work or cancelled task: only a cancel control, never a
   caller's context, cancels the tasks of the local work that its committed
   cancel closed)" becomes "(no charge stop, cancel record, closed local
   work or cancelled task)". Add one clause stating the rule of item 1 and
   item 3's meaning of a cancel. `limits`: item 4. `grounding`: the new
   test groups.
9. `## Changes` entry, **breaking**: a delivery guarantee changes. Local work
   closed by a change of Attempt, the end of the Run or its expiry pass,
   which used to run on to its own deadline, is now killed as soon as the
   closing record commits. The engine's records are unchanged. How to move:
   a consumer whose local work must finish after its Attempt or Run has
   ended moves that work out of `local_work`: an external effect into
   `tool_call` with EffectIntent, or the work outside the Run. No stored
   format changes.

Files changed: `lib/elzoo/run_engine.ex`, tests under `test/elzoo/` (and
`test/support/run_engine_test_helper.exs` if a pattern is needed),
`README.md`, `piece.json`.

Paths: `pieces/assembly/run-engine/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files
(`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New
external dependencies: none.

### Not in scope

- A request-cap stop's retained work.
- Tasks of an earlier engine process: the host's duty (item 4). `assembly/run-host`
  already meets it, so no run-host task is needed.
- Any change to `runtime/async-work` or `assembly/run-host`. Run-host
  benefits without a change, because its single slot is freed by the engine.

## Acceptance

Run each group on disposable PostgreSQL 19, with AsyncWork at
`max_concurrency: 1` (ELZ-482's fixture option), in v2 and, where the
fixture supports v1 local work, in v1.

1. **`attempt_change_cancels`.**
   - Setup: a blocked `local_work` task in Attempt `attempt`; `begin_attempt`
     to `second` on the Run owner; then the next input, so `sync_run/1`
     commits the Run view.
   - Asserts: the slot settles `failed`/`local_closed`; the task is down
     (a monitor sees `:killed`); the slot is settled once; the
     `{:lost, :killed}` offer is committed as a protocol input classified
     late and does not settle its own slot again. The new
     Attempt's first `local_work` action dispatches and completes, with no
     `local_unavailable`.
   - Second case: the same Attempt change, taken by a replacement Unit's
     recovery (ELZ-482), cancels the task the same way.
   - Negative control: restrict the cancel to the cancel control again. The
     task is still alive and the second dispatch is settled
     `local_unavailable`.
2. **`run_end_cancels`.**
   - Setup: a blocked `local_work` task while the Run ends by a completion
     that closes it (a finish of another branch, or a terminal Run view).
   - Asserts: the slot settles `failed`/`local_closed`, and the task is
     killed after the terminal record commits, not before.
   - The request-cap case, in the same group: the test "a cancel control
     that loses to a request-cap stop that its current/1 took from a
     Resource outcome cancels no work" (`losing_cancel_keeps_the_work`,
     `run_engine_stop_attempt_test.exs:658`) still passes unchanged. The
     retained task stays alive and settles `completed`.
   - Negative control: also cancel retained slots. That test fails.
3. **`expiry_cancels`.**
   - Setup: the engine clock set to a running slot's `deadline_ms` while its
     task (whose monotonic AsyncWork deadline is later) still blocks.
   - Asserts: the next input settles the slot `expired`, and the task is
     killed.
   - The test "an input whose context holds cancel_work: true, past a
     running slot's deadline, cancels no task"
     (`run_engine_stop_attempt_test.exs`, about line 700) is replaced by
     `context_never_cancels`, three cases:
     - the same input with and without `cancel_work: true` cancels the same
       task;
     - an input with `cancel_work: true` that settles nothing leaves a
       running task alive;
     - a cancel control that loses to a pending stop cancels nothing (the
       existing test at `run_engine_stop_attempt_test.exs:658`).
   - Negative control: skip the cancel for `expired` settlements. The task
     stays alive.
4. **`cancel_after_commit`.**
   - Setup: a cancel control on a running `local_work` slot whose journal
     lookup read fails (the read-fault fixture of
     `run_engine_read_failure_test.exs`, "pause, continue and cancel give
     unavailable, commit nothing and apply after the fault"). The control
     returns `{:error, :unavailable}`, the engine does not halt, and nothing
     is committed.
   - Asserts: the task is still alive and the slot `:running`. After the
     fault clears, the same cancel commits and the task is cancelled once.
   - A failed Unit step itself halts the engine (`storage_failure/2`), so it
     is not this group's setup. For an indeterminate step the cancel is not
     sent and the task runs to its deadline (item 3, "If the cancel is
     lost").
   - Negative control: cancel the slots that the input would close before
     its ingest (before the lookup). The task is dead while the slot is
     still `:running`.
5. **`late_offer_refused`.**
   - Setup: a task that completes at the moment it is cancelled (its
     completion offer crosses the cancel).
   - Asserts: the closure stands. The one late offer is committed as a
     protocol input classified late, which does not settle its own slot again: that slot, its Budget (compared with the Budget before the
     cancel) and what the pattern is given do not change. It is
     `{:completed, _}` when the completion crossed the cancel (then
     `cancel/2` returns `{:error, :late}`), otherwise `{:lost, :killed}`.
     The pattern receives the closure outcome once, or none when its
     callable is closed. Run the test for each of the two orders.
   - Second case, the offer's own time: a late offer of the current Attempt
     whose time has reached another wait's deadline expires that wait,
     exactly as any input at that time would, while its own slot stays as
     the closure left it (a wake at the local work's deadline closes it; the
     cancel takes effect later, so the offer carries a time at or past a
     sibling ask's later deadline).
   - Third case, a closed Attempt: a late offer of local work that a change
     of Attempt closed, whose time has reached another wait's deadline,
     expires nothing (it is an input of a stale Attempt, classified late
     before any expiry pass); the next input of the current Attempt at that
     time expires the wait. Negative control: run the expiry pass before the
     stale-Attempt guard: the late offer expires the wait.
   - Negative control: let the late offer through both the settled-slot
     check and the pattern-step tracker's refusal (the settled-slot check
     alone is not enough, because the tracker also refuses it): the slot's
     outcome or Budget changes.
6. Every existing test passes, except the tests that assert a closed task
   stays alive (the `cancel_work` test above, and any other that the
   implementer finds). They change to the new rule, keep their other
   assertions, and are listed in the pull request with the reason.
7. `README.md`, `piece.json` and the index rows are updated and consistent.
   No README or `piece.json` sentence still says that only a cancel control
   cancels tasks.
8. Run `mix test pieces/assembly/run-engine/test`,
   `mix check --piece "$(git merge-base origin/main HEAD)"` and
   `git diff --check`, and report the commands and exit codes. This Piece
   has durable state, concurrency and external-effect boundaries, so it
   needs the local small gate, a full independent review, a green exact-head
   hosted `check-piece` and the automated review pass (or its authorized
   replacement) before the merge queue.
