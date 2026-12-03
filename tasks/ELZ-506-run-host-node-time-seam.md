# ELZ-506 — assembly/run-host: a node-time test seam, so the revived-reading test drives the lease deadline instead of sleeping to it

- Dependencies: ELZ-483, ELZ-500, ELZ-503

Follow-up of #1198 item 4. The time-test-arming task leaves one recorded
real-time window in the test at `run_host_time_test.exs` line 2510: a
`:sys.resume` that must land between `moved - 200` and `moved` on the node's
real clock. No test-only task can remove it, because the host reads node time
and arms its lease timers with no seam. This task adds the smallest seam that
lets a test drive that time, and rewrites that test to use it, so that the
window is gone. The PR refers to #1198 and does not close it.

The dependencies are ordering only, because all of these change the same
files:
- ELZ-483 (pull request #1196) changes `lib/elzoo/run_host.ex`, `README.md`
  and `piece.json`. Its start deadline also uses `Process.send_after`.
- The time-test-arming task changes `test/elzoo/run_host_time_test.exs`.
- The unit-awake task changes `piece.json` and `README.md`.

## Outcome and scope

A change of the ready Piece `assembly/run-host` under the same Piece ID, in
`pieces/assembly/run-host/**`. One Piece directory, no shared path. It adds one
optional construction option, a test seam, so it is not breaking. Contract
text changes only to name that option.

Facts checked on `main` at `ac5701ff`. Confirm each when you start, after the
three dependencies have merged. Line numbers move with ELZ-483: confirm the code
they name. If one differs, stop and ask.

- **The host's node time** is `now/0` = `System.monotonic_time(:millisecond)`
  (`lib/elzoo/run_host.ex` line 1741). It decides:
  - the Run's lease deadline (`arm/4`, about line 582);
  - eligibility of readings (`eligible?/2`, 1095-1096);
  - the expiry check's and the fence's delays (1135-1142);
  - the chase (1199-1221) and reader bounds (1260).
- **The host's timers** on that time are `Process.send_after/3`, at about lines
  684, 1139, 1142, 1177, 1203, 1221 and 1260 (plus the retry timers at 1480,
  1567 and 1595, which are not lease time). They are cancelled with
  `Process.cancel_timer/2` through `cancel/1` (1181-1182). ELZ-483 adds a
  start-deadline timer.
- **Every lease reading** carries node time from `Elzoo.RunHost.LeaseCheck`:
  `t0` before its status read and `sampled_by` after it (`lease_check.ex` 51-55,
  `now/0` at 84). The host compares these with its deadline. A reading is
  taken in the caller's process for business admission (`run_host.ex` 160-166),
  in host reader tasks (1249-1251), and by tests through
  `RunHost.lease_reading/3` (180).
- **What the test does today.** The revived-reading test (line 2510, as the
  time-test-arming task leaves it):
  - reads node time with `now_ms/0`;
  - sleeps to `a - 150`, and later to `moved - 190`;
  - asserts `now_ms() < a`;
  - waits for a real chase timer with `Process.read_timer/1`.
- **Lease's own store clock is already driven:** `Lease.Clock.advance/2` and
  `fail/2` on Memory. Only the node time lacks a seam.

## The change

- **The option.** One optional construction option, `node_time`, documented
  as a test seam (as `Elzoo.Lease`'s `test_hook` is). It is a module with:
  - `now/0`, giving milliseconds;
  - `send_after(pid, message, delay_ms)`, returning a reference;
  - `cancel(reference)`.

  The default module wraps `System.monotonic_time(:millisecond)`,
  `Process.send_after/3` and `Process.cancel_timer/2` exactly as today, so a
  host without the option behaves as now. An invalid value is
  `{:error, :invalid_options}`, like any other option.
- **Every read of node time and every lease timer of the host goes through
  it:**
  - `now/0`;
  - every `Process.send_after/3` and `cancel/1` of lease time listed above,
    and ELZ-483's start deadline;
  - the `t0` and `sampled_by` of every lease reading, wherever it is taken,
    including the caller-process reading of business admission.

  Pass the module to `LeaseCheck.lease_reading` explicitly, for example
  through the admission snapshot. `RunHost.lease_reading/3` keeps its arity and
  default (real node time). A new public form,
  `RunHost.lease_reading(lease, key, owner, until, node_time)`, takes the module
  explicitly: a 3-argument call cannot know a host's module without global
  state, and a test's own reading must be on the host's clock to be admitted.
  Taking a reading on the same clock as the host that it is handed to is the
  caller's precondition: the host does not check which clock a reading was
  taken on (README Limits).
- **Out of scope for the seam:** the retry timers (1480, 1567, 1595), the
  runner's timers (`runner.ex`) and the keep-alive. They are not lease time,
  and leaving them out keeps the change small. Say so in the README's option
  row.
- **Test support.** A manual node-time module in
  `test/support/run_host_test_helper.exs`:
  - it holds a time and a list of pending timers in an Agent;
  - `advance(ms)` moves the time and delivers every due timer in deadline
    order;
  - `pending(pid)` lists the pending timers of a process, as the test needs in
    place of `Process.read_timer/1`.
- **The test rewrite.** Rewrite the revived-reading test to run its host on
  the manual module:
  - each `Process.sleep` to a node time becomes `advance/1` to that time;
  - `assert now_ms() < a` becomes an assertion on the manual time, which holds
    by construction;
  - the chase timer is observed through `pending/1`;
  - the `moved - 190` window of the time-test-arming task is removed: the test
    advances to a time between `moved - 200` and `moved`, for example
    `moved - 100`, and only then resumes the host.

  Keep every order assertion on the traced messages as it is. No other test
  changes: other time tests may move to the seam in later tasks.
- **Text.**
  - README: the option row (test seam, what it covers, what it does not),
    and the test description of the revived-reading scenario.
  - `piece.json`: the `contract` and the `config` operation list the optional
    `node_time`, and the test claim names the driven scenario.
  - `## Changes`: one entry, additive and not breaking: the new optional option
    `node_time` and the new public function `Elzoo.RunHost.lease_reading/5`; no
    accepted input refused, no stored format changed.
  - The `entries` row in `docs/plans/release-plan.json` gets the new
    `manifest_sha256` (keep its primary `job`). Regenerate the index files.

Paths: `pieces/assembly/run-host/lib/elzoo/run_host.ex`,
`pieces/assembly/run-host/lib/elzoo/run_host/lease_check.ex`,
`pieces/assembly/run-host/lib/elzoo/run_host/runner.ex` (its lease readings only),
`pieces/assembly/run-host/test/elzoo/run_host_time_test.exs`,
`pieces/assembly/run-host/test/elzoo/run_host_start_test.exs`,
`pieces/assembly/run-host/test/elzoo/run_host_profile_test.exs`,
`pieces/assembly/run-host/test/support/run_host_test_helper.exs`,
`pieces/assembly/run-host/README.md`, `pieces/assembly/run-host/piece.json`, the
Piece's `entries` row in `docs/plans/release-plan.json`, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

### Not in scope

The engine clock (`clock` option) and the Lease store clock, which are already
injectable. Moving other time tests to the seam.

## Acceptance

1. **`default_node_time_unchanged`**: with no `node_time`, every existing test
   of the Piece passes: `mix test pieces/assembly/run-host/test` on the
   disposable PostgreSQL.
2. **`revived_reading_driven`**: the rewritten test passes and contains no
   `Process.sleep` to a node time and no assertion on real node time.
   - A temporary `Process.sleep(1_000)` inserted anywhere between its steps (a
     scheduler stall) does not change the result. Record three placements,
     including one between the advance to `moved - 100` and the resume, then
     revert them.
   - `mix test pieces/assembly/run-host/test/elzoo/run_host_time_test.exs:<line> --repeat-until-failure 100`
     (one launch) exits 0.
3. **`seam_covers_lease_time`**: on a host with the manual module and the real
   clock never advanced, a Run's lease deadline, its expiry check and its fence
   fire only when the test advances the manual time past them. A reading taken
   by `RunHost.lease_reading/5` with the manual module, by business admission,
   by the host's own reading tasks and by the worker (its claim reading, its
   authorization readings and `admit_lease`, the admission of an AsyncWork local
   outcome) carries manual `t0` and `sampled_by`. While real time runs
   normally, the expiry check and the start deadline are observed firing only
   when the test advances the manual time to them, and a reading task's bound
   is observed pending at its expected manual deadline.
4. **`invalid_node_time`**: a value that is not a module with the three
   functions is `{:error, :invalid_options}` and starts no host.
5. Negative control, a temporary edit that is reverted: route one of the lease
   timers (the fence) back to `Process.send_after/3`. Group 3 then fails: the
   fence fires on real time, or not at all, under the manual clock.
6. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one full independent review:
   lease fencing and time.
