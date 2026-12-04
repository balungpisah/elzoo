# ELZ-548 — runtime/os-isolation: owner-death tests do not race the observation bound, and the bound-passed branch has its own test

- Dependencies: none

Closes #1324.

No open task
or pull request changes `pieces/runtime/os-isolation/**`: no open `task`
issue names the Piece, and no open pull request does either.

## Outcome and scope

A test-only change of the ready Piece `runtime/os-isolation`, under the same
Piece ID. It touches `pieces/runtime/os-isolation/test/elzoo/os_process_test.exs`
only. This is one Piece directory, with no shared path. It changes no `lib/`,
`README.md`, `piece.json`, `examples/` and no index row. It is a test-only
Piece repair (AGENTS.md section 1).

Facts checked on `main` at `435c7e94`. Confirm each one when you start; if
one differs, stop and ask.

- **The Contract.** After an owner death, the slot is released only when the
  Adapter has observed the group empty or the observation bound passed
  (`README.md` lines 71-75). `unknown{owner_exit}` carries the `members`
  that the Adapter observed, and `unknown` never establishes cleanup (lines
  115-122).
- **The code.**
  - `lib/elzoo/os_process/adapter.ex` lines 249-253: an owner DOWN with a
    known `os_pid` keeps the slot and starts an observer.
  - Line 270: the observer's bound is `grace_s * 1000 + observe_timeout_ms`,
    counted from the owner's death.
  - Lines 278-279: when the observer ends, it notifies
    `unknown(:owner_exit, %{os_pid, members})`.
  - Lines 158-160: the observer's exit releases the slot, so the next queued
    request is admitted.
  - `lib/elzoo/os_process/owner.ex` lines 433-443: `do_observe/4` polls
    `pgrep -g` every 50 ms. It returns `[]` as soon as the group is empty,
    and the remaining pids once the deadline has passed.
- **What kills the group.** erlexec (`owner.ex` lines 71-77: `:kill_group`,
  `:link`, `{:kill_timeout, grace_s}`) sends SIGTERM to the group when the
  linked owner dies, and SIGKILL after `grace_s`. Both signals come from
  erlexec's `exec-port` program, so when they land depends on how that OS
  process is scheduled, not on the observer.
- **The test defaults.** `test/elzoo/os_process_test.exs` `start/1` (lines
  22-32) defaults to `grace_s: 1` and `observe_timeout_ms: 2_000`.
  `result/2` (lines 37-43) waits 20 000 ms. The module timeout is 60 000 ms
  (line 15).

### Tests that assert an empty group within an owner-death bound

I swept every `members: []`, `members(os_pid) == []` and `wait_empty` in the
file. Three tests assert `unknown{owner_exit, members: []}`, which is an empty
group observed by the owner-death observer before its bound:

| Test | Lines | `grace_s` | Fixture | Bound | Kill that must land in time |
| --- | --- | --- | --- | --- | --- |
| F2 | 452-468 | 1 | `ignore-term` | 3 s | the SIGKILL, after the 1 s grace |
| F6 | 492-517 | 2 | `ignore-term` | 4 s | the SIGKILL, after the 2 s grace |
| T21b | 838-855 | 1 (default) | `child`, which honours SIGTERM | 3 s | the SIGTERM |

In each of the three, the kill comes from `exec-port` after the observer
has started. The only margin is the bound minus `grace_s`: 2 s in each.

Two assertions of a live group race the same SIGKILL from the other side. They assert it within the provider's grace, not the observer's bound. F2 at `:460-462` asserts `members(os_pid) != []` 200 ms after the kill, with `grace_s: 1`. F6 at `:499-511` makes the same assertion after two `wait_until` calls of up to 2 s, an Adapter restart and a submit, all within `grace_s: 2`. A longer `observe_timeout_ms` does not widen the grace.

#1324 reports one natural failure of F2 at host load about 14: `members:
[3140446, 3140447]` at line 465. It also reports a reproduction at will: a
SIGSTOP of the `exec-port` right after the owner's kill gives
`unknown{owner_exit}` with two live members after 3079 ms, with the queued
request already admitted.

No other assertion in the file depends on the owner-death observer's bound.
The other `members: []` and `members(os_pid) == []` assertions follow a
result for which the provider had already delivered the stop before the
leader's exit was reported. These are T11, T14, T15, B1, T16, T12, T17/T18,
R2, T26 and T3/T4. There, the observation starts after the signal and only
waits for the kernel to reap. `wait_empty` calls (default 4 s) follow the
test's own `kill -KILL`. These are out of scope.

## The change

1. **F2, F6 and T21b no longer race the bound.** Each `start/1` call gets
   `observe_timeout_ms: 15_000`. Their assertions stay as they are. The
   number is grounded as follows:
   - **The bound costs nothing in a passing run.** The observer returns at
     the first empty `pgrep`, 50 ms polling after the kill lands
     (`owner.ex` 433-443). So in a passing run the observation takes
     `grace_s` plus the kill path, never the bound.
   - **The bound is reached only if the kill path is slower than 15 s.** In
     a passing run, the kill path is erlexec's message from the BEAM link,
     plus the `exec-port` timer for `grace_s` and the kernel's delivery.
     The bound is reached only when that path takes more than 15 s beyond
     the grace. That is 7.5 times the 2 s margin that failed at load about
     14.
   - **The bound fits the module's other waits.** With grace, the bound is
     16-17 s. That stays below `result/2`'s 20 000 ms, so a provider slower
     than the bound fails at the assertion on `members` and not at a
     timeout. It also stays well below the 60 s module timeout.
   - **The cost on a failing run.** A host so loaded that `exec-port` cannot
     send a signal for 15 s also fails the module's own 2 s and 5 s waits on
     process events (`wait_until`, `os_pid_of`). So the wider bound adds no
     new failure mode, and it costs at most 15 s on such a run.
   - **F2 and F6 also widen the grace.** F2 gets `grace_s: 5` and F6 `grace_s: 6`, so each live-group assertion has at least 4 s beyond the steps before it. Their bound is then 20 s and 21 s, so each `result(first)` in those two tests gets an explicit wait of `30_000`. A passing run costs the grace: about 5 s and 6 s instead of 1 s and 2 s. T21b keeps `grace_s: 1`: its fixture honours SIGTERM, and it asserts no live group.
2. **New test: the bound-passed branch.** It goes in the same file as
   **`F2 bound passed: an owner death whose group outlives the observation
   bound is unknown{owner_exit} with its members, and the slot is
   released`**. It is one of the file's review-finding tests, so the
   `piece.json` test claim ("review findings F1-F7") already covers it.
   - **Setup.** `start(max_concurrent: 1, queue_limit: 1, queue_timeout_ms:
     30_000, grace_s: 1)`, which uses the default `observe_timeout_ms:
     2_000`. Submit `first` = `ignore-term 30` and `second` = `exit 0`.
   - **Pause the provider.** Find the `exec-port` OS process of this BEAM: among `pgrep -f exec-port`, the pid whose `/proc/<pid>/stat` parent chain reaches `System.pid()`. Assert that exactly one pid qualifies. In this order:
     1. register `on_exit` with `kill -CONT` for it;
     2. start a detached OS watchdog, `sh -c 'sleep 20; kill -CONT <pid>'`, so a BEAM that is killed cannot leave the port program stopped;
     3. send it `kill -STOP`;
     4. only then call `Process.exit(owner, :kill)`.

     A stop before the kill means `exec-port` cannot send the group's SIGTERM or SIGKILL until it is resumed, whatever the host's load.
   - **Assert.**
     - `result(first)` matches
       `%{status: :unknown, reason: :owner_exit, members: [_, _ | _] = pids}`,
       and every pid in `pids` is alive at that moment
       (`members(os_pid) -- pids == []`, and `pids -- members(os_pid) == []`).
     - The result arrives no earlier than 3 000 ms after the owner's kill
       (`grace_s * 1000 + observe_timeout_ms`). The time is read just before `Process.exit(owner, :kill)`. The observer's deadline starts after the Adapter has handled the owner's DOWN, so this lower bound cannot fail early on a loaded host.
     - `wait_until(fn -> OsProcess.snapshot(sup) == %{in_flight: 1, queued: 0, capacity: 1} end, 2_000)` returns `:ok`: the observer's DOWN released the slot, and `second` holds it. The observer notifies before it exits, so the snapshot must not be read once, right after the result.
   - **Resume the provider.** Send `kill -CONT`. Then `result(second)` is
     `%{status: :completed, exit_code: 0}`, and `wait_empty(os_pid)`
     returns `:ok`.
3. **The README and the `piece.json` claim stay unchanged.** README lines
   71-75 and 115-122 already promise this branch, and the new test pins it.

Paths: `pieces/runtime/os-isolation/test/elzoo/os_process_test.exs`.

## Acceptance

1. **`owner_death_bound`**: F2, F6 and T21b, with `observe_timeout_ms:
   15_000`, pass. Negative control, with a temporary edit that is reverted:
   - Add the same `exec-port` SIGSTOP to F2, with its `on_exit`, its watchdog, the stop just before the owner's kill, and a `kill -CONT` 4 s after the kill. With `observe_timeout_ms: 15_000`,
     F2 still passes: the slot is held through the pause, and the group is
     then observed empty.
   - With the old 2 s it fails at line 465 with live `members`.

   Record both runs.

   Negative control for the grace window, a temporary edit that is reverted: in F2, with `grace_s: 1`, replace `Process.sleep(200)` with `Process.sleep(1_500)`; the assertion `members(os_pid) != []` fails. With `grace_s: 5`, the same edit passes. Record both runs.
2. **`owner_death_bound_passed`**: the new test passes. Negative control, a
   temporary edit that is reverted: without the SIGSTOP, its `members:
   [_, _ | _]` assertion fails (the group is observed empty). Record it.
3. **`no_load_regression`**: run `mix test
   pieces/runtime/os-isolation/test/elzoo/os_process_test.exs --repeat-until-failure 20`
   under the shared CPU slot. It exits 0, and the run is recorded with the
   host's load average. Every other test of the Piece passes: `mix test
   pieces/runtime/os-isolation/test` exits 0.
4. **Evidence and review.** The hosted `check-piece` run on the exact head is the small-gate evidence (`AGENTS.md` section 5). Record `Local gate: hosted check-piece <run ID>`, with `mix test pieces/runtime/os-isolation/test` and `git diff --check` run locally and their exit codes. `runtime/os-isolation` runs OS processes, a weight listed in section 5, so it gets the full independent review of section 6, and the automated review pass or its authorized replacement, before the merge queue.

### Not in scope

The following are out of scope:
- Any change of `lib/`, the README Contract, the observation bound's
  defaults, or erlexec.
- The tests whose empty-group assertion follows a stop that the provider had
  already delivered (listed above).
- `os_process_provider_failure_test.exs` and `os_process_mapping_test.exs`.
