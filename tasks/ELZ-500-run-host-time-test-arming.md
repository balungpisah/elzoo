# ELZ-500 — assembly/run-host: time tests arm their renewal hooks by event, and the revived-reading test does its setup before the deadline window

- Dependencies: ELZ-483

Defect #1198, items 1 and 4 (see "Reporting issue" below). This is a test-only
repair of the ready Piece `assembly/run-host`. It is published as an ordinary task for a claimed worker (not the coordinator one-PR path). It changes only
`test/elzoo/run_host_time_test.exs`, a file that `piece.json` already lists. It
has no output Piece ID, and changes no Contract, `lib/`, `README.md`,
`piece.json` or index row. It changes the same Piece directory as ELZ-483 (pull
request #1196), whose task allows edits of this test file, so it depends on
ELZ-483 and merges after it.

Reporting issue: #1198 has four items in three Pieces. This task repairs items
1 and 4. Items 2 and 3 are in ELZ-502 and ELZ-505. The PR refers to #1198. The
coordinator closes #1198 when the last of its repair tasks merges.

## Outcome and scope

Facts checked on `main` at `ac5701ff`. Confirm each when you start. If one
differs, stop and ask. Line numbers are those of `ac5701ff`: ELZ-483 (pull
request #1196) adds lines to `run_host.ex`, `runner.ex` and the README. If the
numbers moved, confirm the code they name, not the number.

- `Elzoo.Lease.Postgres` runs claim, renewal and release through one
  single-key transaction (`single/3` → `transact/3`,
  `pieces/state/lease/lib/elzoo/lease/postgres.ex` 266-335). It calls the
  `test_hook` at `:before_lock`, `:after_lock`, `:after_clock` and, after a
  successful commit, `:after_commit` (line 319), in the calling process. So the
  claim of a key fires `:after_commit` before any renewal of it.
- Item 1, test "a renewal that commits but would reply only after the last
  confirmed until ..." (line 679, `lease_ttl_ms: 2_000`). It arms its one-shot
  `:after_commit` delay only after `RunHost.start_run/3` and `passes/2` (a
  `Lease.status` read, lines 3670-3675) have returned (lines 699-702). The host
  renews half the TTL before the deadline, about 1 s after the claim. When start
  plus the status read take longer, the first renewal commits undelayed. The
  delay then applies to the second renewal, and `renewals(env, spec) == 1`
  (line 719) sees 2. Reproduced by a temporary `Process.sleep(1_100)` before
  `passes/2`: `left: 2, right: 1` at that assertion.
- The same arm-after-start pattern, with `lease_ttl_ms: 4_000`, is in the test
  at line 790 (`:overtaken`: `passes/2`, then `Agent.update(armed, ...)`) and
  the test at line 1300 (`:cut`: `Agent.update(flags, &%{&1 | committed: true})`
  after `start_run`).
- Item 4, test "a pending renewal whose reading found the deadline past is read
  again ..." (line 2510). It sleeps until 150 ms before the deadline `a`
  (line 2546). Before `a` it then calls `suspend_on_chase_timer!/3`
  (lines 3519-3531; it resumes and retries every 5 ms up to 50 times), waits for
  the 100 ms chase timer to fire (`eventually` at 20 ms), checks the queue, and
  starts and waits for the reading call. Only then does it assert
  `now_ms() < a` (line 2557). The host's deadline and timers are real node time
  (`lib/elzoo/run_host.ex` `now/0` at 1741, `Process.send_after` at 1139-1142
  and 1221), so a slow host overruns the 150 ms. Item 4 failed by 15 ms.
  ELZ-483's local gate also saw this test fail.

## The repair

1. **Arm by event, not after start (lines 679, 790, 1300).** Each hook counts
   the `:after_commit` events of its key. The first is the claim. The hook acts
   on the first renewal only, so it is armed before `start_run/3`.
   - Where the test needs `passes/2` from the claim's `until` (lines 679 and
     790), the hook holds that first renewal at `:before_lock` (before it takes
     the row lock, so `Lease.status` is not blocked) and sends the test a
     message. The test reads `passes/2` and sends `:go`. Only then does the
     renewal go on to its commit and to the existing `:after_commit` behavior
     (the 1.5 s delay at line 679, the `:go` handshake at line 790).
   - `renewals(env, spec) == 1` and the `lost_at` bounds stay as they are.
2. **Item 4: take the setup out of the window before the deadline.** Suspend
   the host on its chase timer as soon as the pending renewal's chase is a timer
   (after the `eventually` at about line 2541), not 150 ms before `a`. Then wait
   on events only: the chase timer fired, the pending-expiry message queued, and
   the reading call queued. All of this then finishes with seconds of margin
   before `a`, and `assert now_ms() < a` stays as a check of that.
   - Keep the suspended backend and every order assertion on the traced
     messages (`after_reading`, `results`, `chased`).
   - The early suspension can let a message reach the host that did not reach
     it in the base run, for example the ordinary expiry check of the old
     deadline. If so, the order assertions decide. If one fails, stop and ask:
     do not loosen it.
   - The step after the deadline keeps a real-time window, and its width is
     fixed by the host, not by the test. The host must resume when the moved
     deadline is less than the expiry check's lead ahead, so that no ordinary
     check is armed for it. That lead is `min(200, div(ttl, 4))` = 200 ms
     (`run_host.ex` line 1135). So the resume must fall between `moved - 200`
     and `moved`.
   - Today the test sleeps to `a + 150` (line 2558). With `moved` from
     `a + 250` to `a + 340` (line 2528), that leaves 100 ms in the worst case.
   - Instead, sleep to `moved - 190`, computed from the test's own `moved`,
     which is known exactly. This is still after `a`, because `moved >= a + 250`.
     The full 190 ms then go to the three calls that follow
     (`Lease.Clock.fail/2`, `:sys.suspend(backend)`, `:sys.resume(host)`).
   - Record this window under `Limits:` in the PR. A test-only task cannot
     remove it. The task ELZ-506 removes it later,
     with a node-time seam in `lib/elzoo/run_host.ex`, after this task and
     ELZ-483. Name that task in the PR.

No other test changes. If item 4 cannot be made to pass without loosening an
order assertion, stop and report. The other repair is the node-time seam of
ELZ-506.

## Acceptance

1. Item 1 on the unchanged base: the temporary `Process.sleep(1_100)` before
   `passes/2` gives `renewals == 2`. After the repair, the same temporary sleep,
   placed after `start_run/3`, passes. Do the same for the tests at lines 790
   and 1300 with a sleep of half their TTL plus 100 ms. Record each run and
   revert each sleep.
2. Negative control for item 1, a temporary edit that is reverted: make the
   hook act on the first `:after_commit` (the claim) again. The test at line
   679 then fails. Record the failure.
3. Item 4: a temporary `Process.sleep(200)` between the reading call's
   admission and `assert now_ms() < a` fails on the base and passes after the
   repair. Record both, then revert.
4. `mix test pieces/assembly/run-host/test/elzoo/run_host_time_test.exs:<each changed test> --repeat-until-failure 30`
   (one launch per test) and `mix test pieces/assembly/run-host/test` exit 0 on
   the disposable PostgreSQL.
5. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0. Require a green exact-head `check-piece`, the review of `AGENTS.md`
   section 6 (light: test-only, though the tests cover lease fencing), and the
   automated review pass or its authorized replacement before the queue.
