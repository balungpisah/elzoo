# ADR-0006: Restart and queue-ownership design for `runtime/os-isolation`

*Status:* proposed (design-first review before implementation)

*Date:* 2026-12-13

## Context

`runtime/os-isolation` currently runs under a `:one_for_one` instance supervisor (`Elzoo.OsProcess`) with two children:

1. An unnamed `DynamicSupervisor` that owns per-run `Elzoo.OsProcess.Owner` processes.
2. `Elzoo.OsProcess.Adapter`, which owns admission (`Elzoo.Backpressure`), the bounded FIFO queue, queue timers, and a lazily cached `state.dsup` pid discovered on first dispatch via `Supervisor.which_children/1`.

The instance supervisor also creates one public ETS table (`tid`) holding live owner and observer rows so a restarted `Adapter` can recover slots and observe dead owners.

### Defect on `main`

When the owners' `DynamicSupervisor` dies and restarts, `:one_for_one` does not restart `Adapter`. `Adapter` keeps the dead `DynamicSupervisor` pid in `state.dsup` and crashes on its next `DynamicSupervisor.start_child/2`. Its restart then drops every request waiting in its in-memory queue (`state.queue` / `state.queued`): asynchronous `submit/3` callers never receive a result message, and `run/3` callers wait until `await_ms` (forever if `await_ms: :infinity`).

### Races discovered during iterative patch attempts

Six distinct failure modes were exposed while attempting to patch `:rest_for_one` + `trap_exit` + `terminate/2` onto the in-memory queue design:

1. **Lost queue on `:rest_for_one` restart (Race a):** Restarting `Adapter` with `DynamicSupervisor` drops in-memory queued requests with no answer.
2. **Observer handoff gap (Race b — already fixed on `main`):** An observer spawned for a dead owner waited only for `:go`. If `Adapter` died after writing `{:observing, pid}` and before sending `:go`, the observer stalled forever and leaked its slot; if `Adapter` died before writing the row, the observer leaked forever. Fixed by monitoring the spawning `Adapter`, checking `observer_row?/3` on `:DOWN`, and re-sending `:go` on adoption.
3. **Double answer on callback exit (Race c):** Using `Process.flag(:trap_exit, true)` and answering `state.queue` in `terminate/2` causes OTP `gen_server` to invoke `terminate/2` with the *pre-callback* state whenever a callback crashes (e.g., settling an expired queued request and then exiting on a dead `DynamicSupervisor` for the next entry). The already-answered request is answered a second time.
4. **Supervisor-stop deadlock from `Supervisor.which_children/1` (Race d):** Discovering the `DynamicSupervisor` by calling `Supervisor.which_children/1` on the instance supervisor deadlocks if the instance supervisor is concurrently stopping `Adapter` (waiting for `Adapter` to terminate while `Adapter` blocks on the supervisor), forcing brutal kill and skipping `terminate/2`.
5. **Post-submit `:bounds` / `:cancel` call on a stopping or dead `Adapter` (Race e):** Returning `{:ok, ref}` from a stopping `Adapter` (or restarting `Adapter` during `run/3`) causes `run/3`'s subsequent `GenServer.call(adapter, :bounds)` or timeout `GenServer.call(adapter, {:cancel, ref})` on the captured `adapter` pid to exit `:noproc` / `:shutdown`, leaving any delivered result unread in the caller's mailbox.
6. **False `not_dispatched` for an in-flight `start_child` (Race f):** Answering `rejected{not_dispatched}` for an entry whose `DynamicSupervisor.start_child/2` exited is unsound. Because `Owner` traps exits, an exit of the `start_child` call (timeout or `DynamicSupervisor` death mid-call) does not prove that `Owner` did not start and launch the OS process. Answering `not_dispatched` permits the caller to retry and produce a double run.

## Design invariants

Any replacement design must uphold all five invariants:

1. **At-most-once / exactly-once answer with no false `not_dispatched`:** Only a request that has *never* been handed to `DynamicSupervisor.start_child/2` may be preserved in the queue or rejected as `not_dispatched`. Once dispatch enters `start_child`, the run is indeterminate unless an `Owner` row proves otherwise; recovery may only settle an unclaimed in-flight dispatch as `unknown`.
2. **Queue survival without `trap_exit` or `terminate/2`:** Queued requests must not depend on `terminate/2` (which never runs on `:kill` and receives stale state on callback exits).
3. **No stale `DynamicSupervisor` pid and no upward call into the instance supervisor:** `Adapter` must never cache a stale `DynamicSupervisor` pid and must never call `Supervisor.which_children/1` on its own supervisor.
4. **No post-submit `Adapter` call required for `run/3` bounds or stale pid on cancel:** `run/3` must not fail if `Adapter` restarts between `submit` and timeout/bounds lookup.
5. **Preserve existing result schema and `max_concurrent`:** No new breaking `rejected` reason is added unless strictly necessary, and recovered owners/observers keep occupying capacity slots before queued work is dispatched.

## Decision

Move shared lifecycle metadata and the pending queue into supervisor-owned ETS tables, replace `Supervisor.which_children/1` with an ETS-published `OwnersSup` pid, switch the instance supervisor to `:rest_for_one`, and linearize the `Adapter` -> `Owner` dispatch handoff with atomic ETS compare-and-swap.

### 1. Supervisor layout (`Elzoo.OsProcess`, `:rest_for_one`)

`Elzoo.OsProcess.init/1` creates **two** unnamed supervisor-owned ETS tables (surviving all child restarts while the instance is alive, destroyed automatically when the instance stops):

- `runs_tid` (`:set`, `:public`, `read_concurrency: true`):
  - Existing run rows: `{ref, owner_pid, submitter, os_pid, status}` and observer rows `{ref, owner_pid, submitter, os_pid, {:observing, observer_pid}}`.
  - Dispatch-handoff rows (before `start_child`): `{ref, :starting, submitter}`.
  - Instance metadata keys (non-reference atoms, disjoint from `make_ref()` keys):
    - `{:__owners_sup__, dsup_pid}` — written by `OwnersSup.init/1`.
    - `{:__bounds__, %{queue_timeout_ms: ..., grace_ms: ..., observe_timeout_ms: ...}}` — written once in `Elzoo.OsProcess.init/1`.
- `queue_tid` (`:set`, `:public`, **never returned by `:tid` or exposed to callers**):
  - Queued request rows: `{ref, seq, submitter, request, target_mono, queue_deadline_mono}`.
  - Kept separate from `runs_tid` so `request.args` and `request.env` (which may hold secrets) are never placed in the table returned by `:tid` / `info/2`, and so `runs_tid` scans stay cleanly partitioned.

Children started strictly left-to-right under `strategy: :rest_for_one`:

1. `Supervisor.child_spec({Elzoo.OsProcess.OwnersSup, runs_tid}, id: DynamicSupervisor)` — a thin `DynamicSupervisor` module whose `init(runs_tid)` writes `:ets.insert(runs_tid, {:__owners_sup__, self()})` before returning `DynamicSupervisor.init(strategy: :one_for_one, max_restarts: 1000, max_seconds: 1)`.
2. `{Elzoo.OsProcess.Adapter, config}` — receives `runs_tid` and `queue_tid` in `config`. Does **not** set `Process.flag(:trap_exit, true)`, defines **no** `terminate/2`, and **never** calls `Supervisor.which_children/1`.

Effects of `:rest_for_one`:

- If `Adapter` dies (including `:kill`): `OwnersSup` and all running `Owner` processes continue untouched; the restarted `Adapter` reads `runs_tid` and `queue_tid` to recover live owners, observers, `:starting` handoffs, and queued requests.
- If `OwnersSup` dies: the supervisor stops `Adapter`, restarts `OwnersSup` (which immediately publishes its new pid to `runs_tid`), then restarts `Adapter` (which observes dead owners from `runs_tid`, settles any `:starting` rows via CAS, and preserves FIFO queued requests from `queue_tid` onto the fresh `OwnersSup`).

### 2. Linearized dispatch handoff (closing Race f and Race c)

Every admitted request transitions through disjoint, monotonic states:

1. **Queued (`queue_tid` only):**
   - When `Backpressure.admit/1` returns `:saturated` and `queue_size < queue_limit`, `Adapter` computes monotonic `queue_deadline_mono = mono + config.queue_timeout_ms`, inserts `{ref, seq, submitter, request, target_mono, queue_deadline_mono}` into `queue_tid`, monitors `submitter`, and arms `{:queue_timer, ref, generation}`.
   - Cancellation, expiration, queue timeout, or submitter `:DOWN` **always** deletes from `queue_tid` *before* calling `notify/3`. If `Adapter` is killed between `:ets.delete` and `notify/3`, the caller sees no duplicate (at-most-once, matching the existing adjacent-step residual of `Owner`).
2. **Handoff to `start_child` (`queue_tid` -> `runs_tid` `:starting`):**
   - Before calling `DynamicSupervisor.start_child(dsup, {Owner, args})`:
     1. If dequeued, delete `ref` from `queue_tid`.
     2. Insert `{ref, :starting, submitter}` into `runs_tid`.
     3. Read `[{:__owners_sup__, dsup}] = :ets.lookup(runs_tid, :__owners_sup__)`.
     4. Call `DynamicSupervisor.start_child(dsup, {Owner, args})`.
3. **Owner claim via atomic `:ets.select_replace/2` (CAS):**
   - `Owner.init/1` atomically claims the handoff row **before** enabling `trap_exit` or returning `{:continue, :spawn}`:
     ```elixir
     claimed =
       :ets.select_replace(args.tid, [
         {{args.ref, :starting, args.submitter}, [],
          [{{args.ref, self(), args.submitter, nil, :spawning}}]}
       ])
     ```
   - If `claimed == 1`: `Owner` sets `Process.flag(:trap_exit, true)` and proceeds to `{:continue, :spawn}`. It owns the sole answer (or, if killed, `Adapter` observes/reports it from the owner row).
   - If `claimed == 0`: `Adapter` (either recovery or error cleanup) already reclaimed `{ref, :starting, submitter}`. `Owner.init/1` returns `:ignore` immediately without calling `:exec.run/2` and without notifying `submitter`.
4. **Error or crash during `start_child`:**
   - If `start_child` returns `{:error, _}` or `:ignore`: `Adapter` runs `:ets.select_delete(runs_tid, [{{ref, :starting, submitter}, [], [true]}])`. Only if `select_delete == 1` does `Adapter` send `Result.unknown(:owner_start_failed, %{})` and release the slot.
   - If `start_child` exits (e.g., `OwnersSup` died mid-call): `Adapter` crashes cleanly without catching `:exit` and without `terminate/2`.
   - When the restarted `Adapter` runs `recover/1`:
     - For any `{ref, :starting, submitter}` row in `runs_tid`, `recover/1` runs `:ets.select_delete(runs_tid, [{{ref, :starting, submitter}, [], [true]}])`.
       - If `1`: `recover/1` won the linearizable race; it notifies `submitter` once with `Result.unknown(:owner_exit_before_registration, %{})` (never `not_dispatched`). Any late `Owner.init/1` sees `claimed == 0` and exits `:ignore` before `:exec.run/2`.
       - If `0`: `Owner.init/1` won just before; `recover/1` re-reads `runs_tid` for `ref` and handles the resulting owner row normally (live -> monitor and count slot; dead -> observe/notify once).

Because single-key ETS `select_replace/2` and `select_delete/2` are strictly linearized by the BEAM, an in-flight `start_child` can never both launch the OS process and produce a competing `Adapter` settlement, and can never be misclassified as `not_dispatched`.

### 3. Queue recovery without blocking `init/1`

During `Adapter.init/1`:

1. `recover/1` processes all run/observer/`:starting` rows in `runs_tid`, admitting slots into `Backpressure` for live owners and active observers (preserving `max_concurrent` across restart).
2. `recover/1` scans `queue_tid`, sorts entries by `seq` ascending (FIFO), and for each entry:
   - If `not Process.alive?(submitter)`: deletes from `queue_tid`.
   - Else if `target_mono != nil and mono >= target_mono`: deletes from `queue_tid`, notifies `Result.expired(request)`.
   - Else if `mono >= queue_deadline_mono`: deletes from `queue_tid`, notifies `Result.rejected(:queue_timeout)`.
   - Else: monitors `submitter`, arms `{:queue_timer, ref, generation}` for `remaining_wait = min(queue_deadline_mono - mono, target_mono - mono)`, and places `ref` in `state.queue` / `state.queued`.
3. `init/1` returns `{:ok, state, {:continue, :drain}}`.
4. `handle_continue(:drain, state)` dequeues and dispatches from `state.queue` while slots are available. Because `handle_continue(:drain)` reads `dsup` from `runs_tid` (never calling `Supervisor.which_children/1`), it cannot deadlock a supervisor stop, and `init/1` never blocks on `DynamicSupervisor.start_child/2`.

### 4. `run/3` resilience across `Adapter` restarts (closing Race e)

- `run/3` validates `await_ms` before calling `submit`, then reads bounds directly from `runs_tid` (`{:__bounds__, bounds}`) — or receives `{:ok, ref, bounds}` in a single `GenServer.call` — so `run/3` never makes a second `GenServer.call(adapter, :bounds)` after submission.
- When `run/3`'s `receive after bound` fires, it calls `cancel(sup, ref)` (resolving the current live `Adapter` pid via `sup`, catching `:noproc`/`:shutdown` if the entire instance was stopped) instead of calling the stale `adapter` pid captured before `receive`.
- Notice an edge case on direct `submit/3` when a slot is immediately free and `OwnersSup` dies during that `submit`: if `Adapter.handle_call({:submit, ...})` dispatches synchronously and `start_child` exits, `Adapter` crashes and the caller's `GenServer.call` exits before receiving `{:ok, ref}` (and `recover/1` would later send `{Elzoo.OsProcess, ref, unknown}` to a caller that never saw `ref`). To eliminate even that asymmetry, `handle_call({:submit, ...})` can enqueue into `queue_tid` (or only reply `{:ok, ref}` before dispatching via `{:continue, ...}` / `GenServer.reply(from, {:ok, ref})` after inserting the row into `queue_tid`!), so once `{:ok, ref}` is returned, the request is guaranteed to be tracked in ETS and settled exactly once.

## Consequences

### Benefits

- **No breaking result-schema change:** `Result.rejected/1` keeps its existing four reasons (`:queue_full`, `:queue_timeout`, `:spawn_failed`, `:cancelled`); no `:adapter_stopped` reason is introduced.
- **Stronger liveness:** Queued requests survive both `OwnersSup` restarts and `Adapter` crashes (including `:kill`), executing in FIFO order once slots free up unless their own deadlines/queue timeouts expire.
- **Closes all six races (a)–(f) by construction:**
  - (a) Queue survives in `queue_tid` (and respects `max_concurrent` while dead owners are observed).
  - (b) Observer handoff remains intact and unchanged.
  - (c) No `trap_exit` and no `terminate/2` -> pre-callback stale-state double answer is impossible.
  - (d) No `Supervisor.which_children/1` from `Adapter` -> supervisor-stop deadlock is impossible.
  - (e) `run/3` reads bounds without a post-submit `:bounds` call and cancels via `sup` -> no stale-pid exit.
  - (f) Linearized ETS CAS (`select_replace` vs `select_delete` on `{ref, :starting, submitter}`) -> in-flight `start_child` never produces `not_dispatched` and never double-runs.
- **Removes the declared defect** from `pieces/runtime/os-isolation/piece.json` and `README.md`.

### Trade-offs and residuals

- **Adjacent-step residual remains:** Killing `Adapter` between deleting a queued entry from `queue_tid` (on cancel/timeout/expiry) and sending the notification message loses that notification (at-most-once, never double-answer), matching the existing owner retirement residual.
- **Whole-instance stop:** Stopping the entire `Elzoo.OsProcess` supervisor destroys both ETS tables and exits all children; queued requests receive no answer when the instance itself is shut down (callers using `run/3` with finite `await_ms` receive `{:error, {:no_result, ref}}`).
- **Implementation scope:** Adds one small internal module (`Elzoo.OsProcess.OwnersSup`, ~15 lines) and updates `os_process.ex`, `adapter.ex`, `owner.ex`, `config.ex`, `README.md`, `piece.json`, and `os_process_test.exs`.

## Required verification plan for the implementation PR

Every race (a)–(f) must have a deterministic reproduction test (with temporary negative controls verified to fail before committing) plus `--repeat-until-failure 20`:

1. **Race (a) — `OwnersSup` killed with running + queued requests (`max_concurrent: 1`, `queue_limit: 2`, one `run/3` with `await_ms: :infinity` and one `submit/3`):** running owner reported `unknown{owner_exit}` once, OS group observed empty before slot releases, both queued requests preserved and completed in FIFO order once the slot opens, zero duplicate messages, final `in_flight == 0, queued == 0`.
2. **Adapter `:kill` with queued requests:** running owner finishes normally, queued requests survive in `queue_tid` and complete in FIFO order (and already-expired / queue-timed-out entries settle with `expired` / `rejected{queue_timeout}` on recovery).
3. **Race (b) — Observer handoff:** existing T32 tests (`:before_observer_row` and `:after_observer_row`) continue to pass.
4. **Race (c) — Callback settles expired queued entry then hits dead `OwnersSup` on next entry:** expired entry receives `expired` exactly once; next entry survives or settles `unknown{owner_exit_before_registration}` exactly once; zero duplicate messages.
5. **Race (d) — Dispatch after restart while instance supervisor is suspended (`:erlang.suspend_process(sup)`):** submit and dispatch succeed without ever calling `sup`.
6. **Race (e) — `run/3` with default derived bound (`await_ms` omitted) and with short timeout when `Adapter` restarts mid-wait:** no `:noproc` exit on bounds or timeout cancel.
7. **Race (f) — In-flight `start_child` CAS:** test hook holding `Owner.init/1` immediately before `select_replace` while `Adapter` crashes and recovers -> `recover/1` wins `select_delete` and reports `unknown{owner_exit_before_registration}` once, while released `Owner.init/1` observes `claimed == 0`, returns `:ignore`, spawns no OS process, and sends no second message (negative control: unconditional `:ets.insert` in `Owner.init/1` launches the OS process and delivers a second result).
8. **Secret isolation:** verify `OsProcess.info/2` and `GenServer.call(adapter, :tid)` expose only `runs_tid`, never `queue_tid`, and `:sys.get_status` redacts `args`/`env`.
