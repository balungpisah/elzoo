# ADR-0006: Restart and queue-ownership design for `runtime/os-isolation`

*Status:* proposed (design-first review before implementation)

*Date:* 2026-12-13

## Context

`runtime/os-isolation` currently runs under a `:one_for_one` instance supervisor (`Elzoo.OsProcess`) with two children:

1. An unnamed `DynamicSupervisor` that owns per-run `Elzoo.OsProcess.Owner` processes.
2. `Elzoo.OsProcess.Adapter`, which owns admission (`Elzoo.Backpressure`), the bounded FIFO queue, queue timers, and a lazily cached `state.dsup` pid discovered on first dispatch via `Supervisor.which_children/1`.

The instance supervisor also creates one public ETS table (`tid`) holding live owner and observer rows so a restarted `Adapter` can recover slots and observe dead owners.

### Defect on `main` (and after `#1644`)

When the owners' `DynamicSupervisor` dies and restarts, `:one_for_one` does not restart `Adapter`. `Adapter` keeps the dead `DynamicSupervisor` pid in `state.dsup` and crashes on its next `DynamicSupervisor.start_child/2`. Its restart then drops every request waiting in its in-memory queue (`state.queue` / `state.queued`): asynchronous `submit/3` callers never receive a result message, and `run/3` callers wait until `await_ms` (forever if `await_ms: :infinity`).

### Races discovered during iterative patch attempts

Six distinct failure modes were exposed while attempting to patch `:rest_for_one` + `trap_exit` + `terminate/2` onto the in-memory queue design:

1. **Lost queue on `:rest_for_one` restart (Race a):** Restarting `Adapter` with `DynamicSupervisor` drops in-memory queued requests with no answer.
2. **Observer handoff gap (Race b — fixed in `#1644`):** An observer spawned for a dead owner waited only for `:go`. If `Adapter` died after writing `{:observing, pid}` and before sending `:go`, the observer stalled forever and leaked its slot; if `Adapter` died before writing the row, the observer leaked forever. Fixed by monitoring the spawning `Adapter`, checking `observer_row?/3` on `:DOWN`, and re-sending `:go` on adoption.
3. **Double answer on callback exit (Race c):** Using `Process.flag(:trap_exit, true)` and answering `state.queue` in `terminate/2` causes OTP `gen_server` to invoke `terminate/2` with the *pre-callback* state whenever a callback crashes (e.g., settling an expired queued request and then exiting on a dead `DynamicSupervisor` for the next entry). The already-answered request is answered a second time.
4. **Supervisor-stop deadlock from `Supervisor.which_children/1` (Race d):** Discovering the `DynamicSupervisor` by calling `Supervisor.which_children/1` on the instance supervisor deadlocks if the instance supervisor is concurrently stopping `Adapter` (waiting for `Adapter` to terminate while `Adapter` blocks on the supervisor), forcing brutal kill and skipping `terminate/2`.
5. **Post-submit `:bounds` / `:cancel` call on a stopping or dead `Adapter` (Race e):** Returning `{:ok, ref}` from a stopping `Adapter` (or restarting `Adapter` during `run/3`) causes `run/3`'s subsequent `GenServer.call(adapter, :bounds)` or timeout `GenServer.call(adapter, {:cancel, ref})` on the captured `adapter` pid to exit `:noproc` / `:shutdown`, leaving any delivered result unread in the caller's mailbox.
6. **False `not_dispatched` for an in-flight `start_child` (Race f):** Answering `rejected{not_dispatched}` for an entry whose `DynamicSupervisor.start_child/2` exited is unsound. Because `Owner` traps exits, an exit of the `start_child` call (timeout or `DynamicSupervisor` death mid-call) does not prove that `Owner` did not start and launch the OS process. Answering `not_dispatched` permits the caller to retry and produce a double run.

## Design invariants

Any replacement design must uphold all five invariants:

1. **At-most-once / exactly-once answer with no false `not_dispatched`:** Only a request that has *never* been handed to `DynamicSupervisor.start_child/2` may be preserved in the queue or rejected as `not_dispatched`. Once `{:ok, ref}` has been returned to the caller, at least one supervisor-owned ETS table holds `ref` until it is settled. Once dispatch enters `start_child`, the run is indeterminate unless an `Owner` row proves otherwise; recovery may only settle an unclaimed in-flight dispatch as `unknown`.
2. **Queue survival without `trap_exit` or `terminate/2`:** Queued requests must not depend on `terminate/2` (which never runs on `:kill` and receives stale state on callback exits).
3. **No stale `DynamicSupervisor` pid and no upward call into the instance supervisor:** `Adapter` must never cache a stale `DynamicSupervisor` pid and must never call `Supervisor.which_children/1` on its own supervisor.
4. **No post-submit `Adapter` call required for `run/3` bounds and no stale pid on timeout cancel:** `run/3` must not fail if `Adapter` restarts between `submit` and timeout/bounds lookup.
5. **Preserve existing result schema and `max_concurrent`:** No new breaking `rejected` reason is added, and recovered owners/observers keep occupying capacity slots before queued work is dispatched.

## Decision

Move the pending queue and `OwnersSup` pid into supervisor-owned ETS tables, switch the instance supervisor to `:rest_for_one`, stage every admitted submit in ETS before replying and dispatching in `{:continue, :drain}`, return `bounds` in the internal submit reply, and linearize the `Adapter` -> `Owner` dispatch handoff with atomic ETS compare-and-swap.

The implementation PR builds on `#1644` (preserving its three kept fixes), replaces its H6 `limits` entry with the remaining residuals below, updates `README.md` (`Processes`), and adds a dated `## Changes` entry describing queue preservation across restarts.

### 1. Supervisor layout (`Elzoo.OsProcess`, `:rest_for_one`)

`Elzoo.OsProcess.init/1` creates **two** unnamed supervisor-owned ETS tables (surviving all child restarts while the instance is alive, destroyed automatically when the instance stops):

- `runs_tid` (`:set`, `:public`, `read_concurrency: true`):
  - Existing run rows: `{ref, owner_pid, submitter, os_pid, status}` and observer rows `{ref, owner_pid, submitter, os_pid, {:observing, observer_pid}}`.
  - Dispatch-handoff rows (before `start_child`): `{ref, :starting, submitter}`.
  - Single metadata entry (non-reference atom key, disjoint from `make_ref()` keys):
    - `{:__owners_sup__, dsup_pid}` — written by `OwnersSup.init/1`.
  - Every `runs_tid` scan (`recover/1`, `info/2`) ignores keys that are not references (`is_reference(ref)`) and skips unknown/malformed row shapes so a foreign row in the `:public` table can never trigger a crash loop.
- `queue_tid` (`:set`, `:public`, **not returned by `:tid` or `info/2`**):
  - Pending request rows: `{ref, seq, mode, submitter, request, target_mono, queue_deadline_mono}`, where:
    - `seq = :erlang.unique_integer([:monotonic, :positive])` — strictly increasing for the node lifetime, preserving exact FIFO order across arbitrary `Adapter` restarts without any per-process counter reset.
    - `mode` is `:staged` (admitted when a slot was free; does not count against `queue_limit` and arms no queue timer during the synchronous call) or `:queued` (admitted while saturated; counts against `queue_limit` and arms a queue timer).
  - Keeping `queue_tid` separate from `runs_tid` keeps `request.args` and `request.env` out of the public inspection API (`:tid`, `info/2`); note that ETS read access is still VM-wide via `:ets.all/0`, matching existing in-process Adapter state (`:sys.get_state/1`) with no regression.

Children started strictly left-to-right under `strategy: :rest_for_one`:

1. `Supervisor.child_spec({Elzoo.OsProcess.OwnersSup, runs_tid}, id: DynamicSupervisor)` — a thin `DynamicSupervisor` module whose `init(runs_tid)` writes `:ets.insert(runs_tid, {:__owners_sup__, self()})` before returning `DynamicSupervisor.init(strategy: :one_for_one, max_restarts: 1000, max_seconds: 1)`.
2. `{Elzoo.OsProcess.Adapter, config}` — receives `runs_tid` and `queue_tid` in `config`. Does **not** set `Process.flag(:trap_exit, true)`, defines **no** `terminate/2`, and **never** calls `Supervisor.which_children/1`.

Effects of `:rest_for_one`:

- If `Adapter` dies (including `:kill`): `OwnersSup` and all running `Owner` processes continue untouched; the restarted `Adapter` reads `runs_tid` and `queue_tid` to recover live owners, observers, `:starting` handoffs, and pending requests.
- If `OwnersSup` dies: the supervisor stops `Adapter`, restarts `OwnersSup` (which immediately publishes its new pid to `runs_tid`), then restarts `Adapter` (which observes dead owners from `runs_tid`, settles any `:starting` rows via CAS, and preserves FIFO pending requests from `queue_tid` onto the fresh `OwnersSup`).

### 2. Admission, staging, and linearized dispatch handoff (closing Races c and f)

Every admitted request transitions through strictly ordered ETS states so that once `{:ok, ref}` is returned, `ref` is never absent from both tables before settlement:

1. **Admission inside `handle_call({:submit, spec, opts, submitter}, _from, state)` (decided synchronous path):**
   - `handle_call` **never** calls `DynamicSupervisor.start_child/2` directly, eliminating the crash-before-reply asymmetry where a caller's `GenServer.call` exits without `ref` while recovery later delivers a result for `ref`.
   - Instead, inside `handle_call`, `Adapter` computes `seq = :erlang.unique_integer([:monotonic, :positive])`, monotonic `target_mono`, and `queue_deadline_mono = mono + config.queue_timeout_ms`:
     - If a slot is free (`in_flight + staged_count < max_concurrent`): inserts `{ref, seq, :staged, submitter, request, target_mono, queue_deadline_mono}` into `queue_tid`, monitors `submitter`, records `ref` in `state.queue`/`state.queued`, and returns `{:reply, {:ok, ref, bounds}, state, {:continue, :drain}}`. Staged rows do **not** count against `queue_limit` and arm no queue timer at admission, so `queue_limit: 0` keeps its exact meaning (refuse only when saturated).
     - Else if `queued_count < config.queue_limit`: inserts `{ref, seq, :queued, submitter, request, target_mono, queue_deadline_mono}` into `queue_tid`, monitors `submitter`, arms `{:queue_timer, ref, generation}` for `min(config.queue_timeout_ms, remaining_to_target)`, records `ref` in `state.queue`/`state.queued`, and returns `{:reply, {:ok, ref, bounds}, state}`.
     - Else: notifies `submitter` with `Result.rejected(:queue_full)` (nothing inserted in ETS) and returns `{:reply, {:ok, ref, bounds}, state}`.
   - Cancellation, expiration, queue timeout, or submitter `:DOWN` while pending **always** deletes `ref` from `queue_tid` *before* calling `notify/3`.
2. **Handoff from `queue_tid` to `start_child` (inside `handle_continue(:drain, state)` or `release/1`):**
   - Before calling `DynamicSupervisor.start_child/2` (strict write order — insert before delete so a `:kill` between lines never loses `ref`):
     1. Insert `{ref, :starting, submitter}` into `runs_tid`.
     2. Delete `ref` from `queue_tid`.
     3. Read `[{:__owners_sup__, dsup}] = :ets.lookup(runs_tid, :__owners_sup__)`.
     4. Call `DynamicSupervisor.start_child(dsup, {Owner, args})`.
   - **Why this order is lossless:** If `Adapter` is killed between step 1 and step 2, `ref` exists in *both* `runs_tid` (as `:starting`) and `queue_tid`, which proves `start_child` was **not** called yet. `recover/1` sees `ref` in both tables, removes `{ref, :starting, submitter}` via `select_delete/2`, and keeps the entry pending in `queue_tid`. Once step 2 completes, `ref` exists *only* in `runs_tid` as `:starting` and enters the CAS path below.
3. **Owner claim via atomic `:ets.select_replace/2` (CAS):**
   - `Owner.init/1` atomically claims the handoff row **before** enabling `trap_exit` or returning `{:continue, :spawn}`:
     ```elixir
     claimed =
       :ets.select_replace(args.tid, [
         {{args.ref, :starting, args.submitter}, [],
          [{{args.ref, self(), args.submitter, nil, :spawning}}]}
       ])
     ```
   - If `claimed == 1`: `Owner` sets `Process.flag(:trap_exit, true)` and proceeds to `{:continue, :spawn}`. If `OwnersSup` dies right after `claimed == 1` and before `trap_exit`, `Owner` dies without spawning an OS process, leaving `{ref, dead_owner, submitter, nil, :spawning}` which recovery settles once as `unknown{owner_exit_before_registration}`.
   - If `claimed == 0`: `Adapter` (either recovery or error cleanup) already reclaimed `{ref, :starting, submitter}`. `Owner.init/1` returns `:ignore` immediately without calling `:exec.run/2` and without notifying `submitter`.
4. **Error or crash during `start_child` (shared settlement path):**
   - If `start_child` returns `{:error, _}` or `:ignore`: `Adapter` runs `:ets.select_delete(runs_tid, [{{ref, :starting, submitter}, [], [true]}])`:
     - If `1`: `Owner` never claimed the row -> `Adapter` notifies `submitter` once with `Result.unknown(:owner_start_failed, %{})` and calls `release/1`.
     - If `0`: `Owner` claimed the row and then died before `init/1` returned (e.g., killed externally during `init/1`). `Adapter` re-reads `runs_tid` for `ref` and passes the row to the **same shared `settle_owner_row/2` helper** used by `recover/1` (live owner -> monitor & keep slot; dead owner with `os_pid: nil` -> delete row, notify `unknown{owner_exit_before_registration}`, release slot; dead owner with `os_pid` -> spawn observer holding slot; already retired -> delete row, release slot).
   - If `start_child` exits (e.g., `OwnersSup` died mid-call): `Adapter` crashes cleanly without catching `:exit` and without `terminate/2`.
   - **OwnersSup restart-window residual:** Between `OwnersSup` death and `:rest_for_one` stopping `Adapter`, `__owners_sup__` still holds the dead pid. A drain that reaches `start_child` in that window exits `:noproc` after deleting `ref` from `queue_tid`, leaving `{ref, :starting, submitter}` in `runs_tid`; recovery conservatively settles it as `unknown{owner_exit_before_registration}` rather than preserving it in the queue (sound under invariant 1: never `not_dispatched` after entering dispatch).
   - When the restarted `Adapter` runs `recover/1` and finds `{ref, :starting, submitter}` in `runs_tid` *without* a matching `queue_tid` row:
     - Runs `:ets.select_delete(runs_tid, [{{ref, :starting, submitter}, [], [true]}])`:
       - If `1`: `recover/1` won the linearizable race; it notifies `submitter` once with `Result.unknown(:owner_exit_before_registration, %{})` (never `not_dispatched`). Any late `Owner.init/1` sees `claimed == 0` and exits `:ignore` before `:exec.run/2`.
       - If `0`: `Owner.init/1` won just before; `recover/1` re-reads `runs_tid` for `ref` and delegates to `settle_owner_row/2`.

Because single-key ETS `select_replace/2` and `select_delete/2` are strictly linearized by the BEAM, an in-flight `start_child` can never both launch the OS process and produce a competing `Adapter` settlement, and can never be misclassified as `not_dispatched`.

### 3. Crash-proof recovery without blocking `init/1`

During `Adapter.init/1`, `recover/1` must never raise on any ETS row (a crash in `init/1` causes a restart loop that trips supervisor restart intensity and destroys both tables):

1. Scan `queue_tid` into a map keyed by `ref` (`queued_refs`), skipping any row not matching the 7-tuple shape with `is_reference(ref)`.
2. Scan `runs_tid`, skipping any key where `not is_reference(ref)` (including `{:__owners_sup__, _}`) and any unrecognized row shape:
   - If `{ref, :starting, submitter}` and `Map.has_key?(queued_refs, ref)`: `start_child` was never called -> run `select_delete` on `{ref, :starting, submitter}` and leave `ref` in `queued_refs`.
   - If `{ref, :starting, submitter}` and not in `queued_refs`: run the §2.4 `select_delete` CAS path.
   - Otherwise delegate owner/observer rows to the shared `settle_owner_row/2` helper (guarding `Process.alive?/1` with `is_pid(pid) and node(pid) == node()` so a foreign pid in `:public` `runs_tid` cannot raise `ArgumentError`). Live owners and active observers admit slots into `Backpressure`, preserving `max_concurrent` across restarts.
3. Sort `queued_refs` by `seq` ascending (FIFO) and restore each pending entry:
   - Never call `Process.alive?(submitter)` directly (it raises `ArgumentError` on a remote pid). Instead, call `mon = Process.monitor(submitter)` — if `submitter` is dead (local or remote), the VM immediately enqueues `{:DOWN, mon, :process, submitter, :noproc}`, which the normal `handle_info` handler cleans up by deleting from `queue_tid` with no notify.
   - Check deadlines against `mono = System.monotonic_time(:millisecond)`:
     - If `target_mono != nil and mono >= target_mono`: demonitor, delete from `queue_tid`, notify `Result.expired(request)`.
     - Else if `mono >= queue_deadline_mono`: demonitor, delete from `queue_tid`, notify `Result.rejected(:queue_timeout)`.
     - Else: arm `{:queue_timer, ref, generation}` for `remaining_wait = min(queue_deadline_mono - mono, target_mono - mono)` (or `queue_deadline_mono - mono` when `target_mono == nil`) and insert into `state.queue` / `state.queued`. (A recovered `:staged` entry that finds all slots temporarily occupied — e.g., while dead owners are still being observed — waits in FIFO order behind that slot without being rejected by `queue_limit: 0`, bounded by its `queue_deadline_mono` / `target_mono`.)
4. `init/1` returns `{:ok, state, {:continue, :drain}}`.
5. `handle_continue(:drain, state)` dequeues and dispatches from `state.queue` while slots are available. Because it reads `dsup` from `runs_tid` (never calling `Supervisor.which_children/1`), it cannot deadlock a supervisor stop, and `init/1` never blocks on `DynamicSupervisor.start_child/2`.

### 4. `run/3` resilience across `Adapter` restarts (closing Race e)

- `Adapter`'s internal `:submit` call returns `{:ok, ref, bounds}` in one round trip:
  - `OsProcess.submit/3` unwraps `{:ok, ref, _bounds}` to `{:ok, ref}` (public API unchanged).
  - `OsProcess.run/3` validates `await_ms` before calling `submit`, then derives `bound` from the returned `bounds` without any second `GenServer.call(adapter, :bounds)`.
- When `run/3`'s `receive after bound` fires:
  - It resolves the current live `Adapter` via `cancel(sup, ref)` (never reusing the pre-`receive` `adapter` pid), catching `:exit` (`:noproc` / `:shutdown` / `{:noproc, _}` / `{:shutdown, _}`) if the `Adapter` or instance is restarting/stopped.
  - Before returning `{:error, {:no_result, ref}}`, `run/3` checks its mailbox once (`receive do {__MODULE__, ^ref, result} -> {:ok, result} after 0 -> {:error, {:no_result, ref}} end`) so a result delivered right as `cancel` ran is not left unread.

## Consequences

### Benefits

- **No breaking result-schema change:** `Result.rejected/1` keeps its existing four reasons (`:queue_full`, `:queue_timeout`, `:spawn_failed`, `:cancelled`); no `:adapter_stopped` reason is introduced.
- **Stronger liveness:** Queued requests survive both `OwnersSup` restarts (when not concurrently entering `start_child`) and `Adapter` crashes (including `:kill`), executing in FIFO order once slots free up unless their own deadlines/queue timeouts expire.
- **Closes all six races (a)–(f) by construction:**
  - (a) Pending requests survive in `queue_tid` (and respect `max_concurrent` while dead owners are observed).
  - (b) Observer handoff from `#1644` remains intact and unchanged.
  - (c) No `trap_exit` and no `terminate/2` -> pre-callback stale-state double answer is impossible.
  - (d) No `Supervisor.which_children/1` from `Adapter` -> supervisor-stop deadlock is impossible.
  - (e) `run/3` receives `bounds` in the submit reply and cancels via `sup` (catching restart exits and checking mailbox `after 0`) -> no stale-pid exit.
  - (f) Linearized ETS CAS (`select_replace` vs `select_delete` on `{ref, :starting, submitter}`) and insert-before-delete staging -> in-flight `start_child` never loses `ref`, never produces `not_dispatched`, and never double-runs.

### Trade-offs and remaining `limits`

The `piece.json` `limits` entry replaces `#1644`'s stale-`DynamicSupervisor` defect with these explicit remaining residuals:

> An Adapter killed in the adjacent step between deleting a pending request from its queue table (on cancel, timeout, or expiry) and sending the result gives no result, and stopping the entire instance supervisor destroys both ETS tables so pending requests get no answer (a `run/3` with `await_ms: :infinity` waits without end; set a finite `await_ms`). A dispatch that hits a dying `OwnersSup` in the window before `:rest_for_one` stops the Adapter settles conservatively as `unknown{owner_exit_before_registration}`.

Implementation scope: builds on `#1644`, adds one small internal module (`Elzoo.OsProcess.OwnersSup`, ~15 lines), and updates `os_process.ex`, `adapter.ex`, `owner.ex`, `config.ex`, `README.md` (`Processes` + dated `## Changes`), `piece.json`, and `os_process_test.exs`.

## Required verification plan for the implementation PR

Every race (a)–(f) must have a deterministic reproduction test (with temporary negative controls verified to fail before committing) plus `--repeat-until-failure 20`:

1. **Race (a) — `OwnersSup` killed while idle in dispatch with running + queued requests (`max_concurrent: 1`, `queue_limit: 2`, one `run/3` with `await_ms: :infinity` and one `submit/3`, verifying `snapshot.queued == 2` before kill so no dispatch is in progress):** running owner reported `unknown{owner_exit}` once, OS group observed empty before slot releases, both queued requests preserved and completed in FIFO order once the slot opens, zero duplicate messages, final `in_flight == 0, queued == 0`.
2. **Adapter `:kill` with queued requests (and `:kill` between `:starting` insert and `queue_tid` delete, plus `:kill` between staging and `:drain` with `queue_limit: 0`):** running owner finishes normally; pending requests survive in `queue_tid` and complete in strict FIFO order (and already-expired / queue-timed-out entries settle with `expired` / `rejected{queue_timeout}` on recovery); verify the invariant that once `{:ok, ref}` returns, at least one ETS table holds `ref` until settlement.
3. **Race (b) — Observer handoff:** existing T32 tests (`:before_observer_row` and `:after_observer_row`) continue to pass.
4. **Race (c) — Callback settles expired queued entry then hits dead `OwnersSup` on next entry:** expired entry receives `expired` exactly once; next entry settles `unknown{owner_exit_before_registration}` once (never `not_dispatched`, never duplicate); zero duplicate messages.
5. **Race (d) — Dispatch after restart while instance supervisor is suspended (`:erlang.suspend_process(sup)`):** submit and dispatch succeed without ever calling `sup`.
6. **Race (e) — `run/3` with default derived bound (`await_ms` omitted) and with short timeout while `Adapter` restarts mid-wait:** no `:noproc` exit on bounds lookup or timeout cancel, and late result arriving before timeout return is not lost.
7. **Race (f) — In-flight `start_child` CAS and `{:error, _}` `select_delete == 0` path:**
   - Hook holding `Owner.init/1` immediately before `select_replace` while `Adapter` crashes and recovers -> `recover/1` wins `select_delete` and reports `unknown{owner_exit_before_registration}` once, while released `Owner.init/1` observes `claimed == 0`, returns `:ignore`, spawns no OS process, and sends no second message (negative control: unconditional `:ets.insert` in `Owner.init/1` launches the OS process and delivers a second result).
   - Hook killing `Owner` after `select_replace` succeeds and before `Owner.init/1` returns -> `start_child` returns `{:error, _}`, `select_delete` returns `0`, live `Adapter` delegates to `settle_owner_row/2` and reports `unknown{owner_exit_before_registration}` once.
8. **Crash-proof recovery & API isolation:** verify foreign/non-reference rows in `:public` `runs_tid` do not crash `recover/1` or `info/2`; verify `OsProcess.info/2` and `:tid` expose only `runs_tid` (never `queue_tid`); verify `:sys.get_status` redacts `args`/`env`.
