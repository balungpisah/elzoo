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
- Item 4's first assertion, `assert moved >= a + 250 and moved < a + 340`
  (base line 2528), bounds a `Process.sleep(250)` plus one `lease_reading`
  call to 90 ms of overshoot. During this task's acceptance, at load 8 to 11
  on 8 cores, it failed before any changed line (`moved - a` measured 343 and
  376 ms). The repair needs only `moved >= a + 250` (it sleeps to
  `moved - 190`). The reading must still be of the claim's record, before the
  first renewal commits (about 2 s after the claim at a TTL of 4 s), or
  `held!(owner)` never sees that renewal.
- The other tests that this task touches carry upper wall-clock bounds of the
  same kind: `:late` (line 679) `lost_at <= cutoff.by + @timer` and
  `lost_at < committed_at + 1_500`; `:overtaken` (line 790)
  `lost_at < cutoff.from - @sampling` with a 1,500 ms receive limit; `:cut`
  (line 1300) `lost_at <= cutoff.by + @timer`. The run-host deadline fence
  loses a Run `:expired` with no reading (`lib/elzoo/run_host.ex` about lines
  797-803).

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
   - `renewals(env, spec) == 1` and the lower `lost_at` bounds stay as they
     are. The upper `lost_at` bounds go, by item 3.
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

3. **No upper wall-clock bound in the touched tests; events carry the claims.**
   - `:revived` (item 4): keep `moved >= a + 250`; drop `moved < a + 340`.
     Suspend the host (`:sys.suspend/1`) right after the claim's `run/2`
     read and resume it after the reading and the `hold_after_commit` cell
     are set: the host's renewal message waits in its queue, so the reading
     is of the claim's record by event. (The memory Lease calls its hook in
     the lease server, so a Lease-hook hold would block the reading.)
   - `:late`: drop `lost_at <= cutoff.by + @timer` and
     `lost_at < committed_at + 1_500`. The hook no longer sleeps 1.5 s: at the
     armed `:after_commit` it sends the test `{:renewal_committed, self()}` and
     waits for `:release`, so the renewal's reply cannot reach the host until
     the test allows it. The test sends `:release` only after
     `{:lost, :late, :expired, lost_at}` has arrived, which proves by order
     that the fence, not the reply, decided. Keep
     `lost_at >= cutoff.from - @sampling` and `renewals(env, spec) == 1`.
   - `:overtaken`: drop `lost_at < cutoff.from - @sampling` and the
     `passes/2` read it needs; raise the loss's receive limit to 5_000 ms like
     the other tests.
     The loss reason `{:lease_lost, %{holder: "operator"}}` excludes the
     fence, which loses `:expired` with no reading. It does not exclude the
     ordinary expiry check, which is armed 200 ms before the claim's until
     (`lib/elzoo/run_host.ex` about lines 1190-1194) and whose reading would
     also show the operator. So the test also traces the host's received
     messages with `:monotonic_timestamp` (native units), started before
     `seized` is taken and stopped after the loss. `seized` is taken just
     before `Lease.seize/5`, and `lost_at` in `on_lost`, both as
     `System.monotonic_time()` in native units, on the same node clock as
     the trace. The host received the pending renewal's obligation
     (`{:expiry, :overtaken, _, {:pending, _}}`), and no ordinary
     expiry-check message `{:expiry, :overtaken, _, deadline}` with an
     integer `deadline` was received at or after `seized` and at or before
     `lost_at`. A receive is stamped when the message is enqueued. The host
     handles the message that causes the loss after that, and `on_lost`
     takes `lost_at` in a task started by that handling, so the causing
     receive is stamped before `lost_at`. The same reduction tears the Run
     down and cancels its lease timers (`lib/elzoo/run_host.ex` about lines
     1500-1511), so no ordinary check is enqueued after the loss. The check
     adds no wall-clock bound of its own. It shares the scenario's one margin
     with the reason match: the loss must come before the claim's deadline
     less 200 ms (about 1.8 s after the renewal at half the 4 s TTL), and
     after the deadline itself the fence would lose `:expired`. A comment in
     the test says so and names the event that opens the window. Keep
     `lost_at >= seized`.
   - `:cut`: drop `lost_at <= cutoff.by + @timer`; keep the lower bound and
     `refute_received :renewing_again` at the loss, which decides that the
     shorter cutoff, not the renewal's own until, lost the Run.
   - Each claim keeps a negative control (acceptance 4). If one does not
     fail, stop and ask: do not keep an upper wall-clock bound instead.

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
   (one launch per test) exits 0 for each changed test, run on the shared
   host as it is (record the load average at each launch; no quiet host is
   needed). Negative controls, each a
   temporary edit that is reverted:
   - `:revived`: a temporary `Process.sleep(2_500)` before the test's reading
     passes after the repair (the suspended host's renewal waits for the
     reading). It fails when only the suspension is removed, with
     `moved < a + 340` still dropped: the renewal commits first, so the
     reading is of the renewal's record, or `held!` waits in vain.
   - `:late`: the hook does not wait for `:release` (the reply comes at
     once): the renewal is confirmed, and the test fails with no loss.
   - `:overtaken`: the host ignores a reading that shows another holder (an
     edit of `lib/elzoo/run_host.ex` that the implementer names), so only the
     fence can lose the Run, `:expired`: the test fails at the loss match.
   - `:overtaken`, second control: the host ignores only the pending
     renewal's reading (the `{:pending, _}` key), so the ordinary expiry
     check loses the Run, with the same reason. The test fails at the trace
     check (an ordinary expiry-check message reached the host before the
     loss). The first `:overtaken` control still fails at the loss match, and
     the correct code passes one `mix test <file> --repeat-until-failure
     30` launch on the host as it is, with its load recorded.
   - `:cut`: the host keeps the renewal's own until where a reading shows a
     shorter one (an edit of `lib/elzoo/run_host.ex` that the implementer
     names): the test fails at `refute_received :renewing_again` or by
     receiving no loss.
   Then `mix test pieces/assembly/run-host/test` exits 0 on
   the disposable PostgreSQL.
5. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0. Require a green exact-head `check-piece`, the review of `AGENTS.md`
   section 6 (light: test-only, though the tests cover lease fencing), and the
   automated review pass or its authorized replacement before the queue.
