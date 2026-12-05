# ELZ-579 — assembly/run-host drives renewal and paused-deadline scenarios by events and clocks

- Dependencies: ELZ-578, ELZ-506

Closes #1488.
Closes #1493.

## Contract and scope

Ordinary published task for a claimed worker; not the coordinator one-PR
publication path. AGENTS.md section 4 classification: Piece-only implementation,
test fixture repair of ready Piece `assembly/run-host` with a narrow
correction of existing claims that would become untrue, Contract unchanged.
No production code, dependencies, new option, output Piece ID or stored
format changes. The README and manifest edits below correct specific false
claims about clock and backend use; they are not a new test-evidence report.
The release-plan hash and generated indexes follow the manifest correction.
ELZ-500 armed the renewal hooks before start by counting commits; ELZ-506 added the manual host
`node_time` seam; ELZ-576 added the driven engine-clock and parked correlated
wake-timer fixture. Use those seams rather than another runtime abstraction.
ELZ-578 is an ordering dependency for the README and manifest only.

Facts on `main` at `e75983de` (confirm after claim):

- The several-TTL test in `run_host_time_test.exs` (752) uses a real
  PostgreSQL clock and 1,000 ms lease, sleeps 500 ms six times and polls
  host generations every 20 ms. A commit does not confirm a renewal:
  `RunHost.renewal/2` calls the serial Run owner, `renewed/5` installs a
  pending renewal, and `settle/3` requires a correlated reading taken after
  its reply. `deadline/1` derives a conservative node deadline from the
  last confirmed until and newest reading; `handle_info({:fence, ...}, ...)`
  fences at that deadline without reading. The README expressly allows
  loss if the renewal's reply/confirmation misses it. With a 1 s TTL the
  normal renewal/confirmation budget is only about 500 ms, less after
  sampling and scheduling cost. The eight PostgreSQL commits in #1488
  therefore do not establish eight confirmed renewals or guarantee liveness.
  Polling generations also cannot prove how many were confirmed if the
  sampler is descheduled. On the unmodified test under CPU contention
  the first input returned `:not_running` at +2,274 ms; loss was
  `:expired`, the Run was removed and three renewals had committed.
  A separate loaded run with receive/commit tracing passed four iterations:
  58 renewal-due receives, eight at least 200 ms after their scheduled due,
  maximum 295 ms late. This confirms a substantial part of the 500 ms
  margin is spent before the renewal even begins, but is not a trace of
  the failed run. A temporary probe on the unchanged policy
  logged the claim and all eight renewal commits, held the eighth renewal's
  Owner reply for 1,100 ms, and produced `:expired` with eight committed
  renewals and the Run removed. The input that failed in this controlled
  run was the first input after cold startup (`:not_running`), not the
  sixth input of #1488. The eighth commit was 500 ms after the seventh;
  the held reply could not confirm it within the old 1 s TTL.
- The overtake test (944) holds the second successful Lease transaction
  at `:after_commit` in the Owner process. The host schedules renewal
  during `:starting` as well as `:live` (once the owner exists); the same
  owner answers startup reads and commands. If the first renewal is due
  while start is in progress, this hook can block startup awaiting a release
  the test cannot send until start returns. Even without that interleaving,
  the original 4 s lease and the ~1.8 s interval from renewal to ordinary
  expiry-check leave real-time setup and seizure races. Hosted attempt 1,
  run 47521650390, aggregate shard 5, failed the initial start with
  `{:error, :lease_lost}` in 4022.7 ms, before any intended operator seizure.
  The hosted log has no per-generation timeline; it cannot distinguish
  delayed claim/confirmation from the early renewal hook or other startup
  time spent inside the lease window. A temporary 2,100 ms delay in
  `Runner.start_owner/1` immediately after the Owner was tracked reproduced
  exactly the initial `{:error, :lease_lost}`: the first renewal committed
  and its hook held the Owner while the Runner resumed and called the
  Owner; the recorded loss was `:expired` and the hook counted two commits
  (claim and renewal). No operator seizure was performed.
- The ELZ-500 sibling fixtures `:late` (832) and `:cut` (1459) have
  the same ordering dependence: `:late` holds the first renewal before
  its lock and again after commit, while `:cut` holds it after commit;
  both wait for initial startup to return before releasing the Owner.
  Their 2 s and 4 s real TTLs respectively can therefore expire during
  startup for the same reason. Their later expiry and shortening
  assertions also depend on a real store/node-time window. This is a
  code-observed shared fixture defect, not two additional reproduced
  historical failures. Apply the same manual-node-time repair to both
  without dropping the real PostgreSQL transactions or the ELZ-500
  distinctions between a committed renewal, a confirmed renewal and a
  newer same-holder record.
- The Run-first paused deadline test (181) sets an absolute Run deadline
  600 ms before even starting its Run. It must start and apply pause in that
  window to exercise the paused ordering. A terminal Run is rightly refused
  with `{:error, :terminal}` (ELZ-567 local retry). ELZ-576's
  `hold_initial_arm/1`, `park_initial_wake/2`, `park_worker_timer/1` and
  `fire_wake/2` helpers allow this order without a real-time deadline race.
  Under CPU contention, the unmodified test failed at exactly the pause
  assertion with `{:error, :terminal}`. In a quiet run all three unmodified
  tests passed seven consecutive iterations.

These probes show the original assertions can fail with the documented
fail-closed policy intact. They do not prove which particular stall occurred
on the historical runners (their logs lack the ordering observations).
Treat the fixture's uncontrolled timing as the defect; do not relax
expiry or infer confirmation from a transaction commit.

## Change and scenarios

1. **Several-TTL progress on driven time.** With a real Run, owner, engine and
   Memory Lease, start `ManualTime` and keep both node and Lease manual
   clocks stationary through the claim, startup and the acknowledged blocked
   model call. Take the claim's confirmed generation and record/until.
   Drive the Lease clock in microseconds and node clock in milliseconds by
   matching elapsed intervals, to each actual scheduled renewal's due time.
   For each renewal, let the real Owner append, receive its reply, and drive
   the pending-reading timer at its due time (including a zero advance).
   Wait for the host to confirm a new generation, correlate it with the
   actual Store record and a later until, and assert the current deadline
   and next due are ahead. Only then advance the next interval. Keep all
   six distinct messages applied, elapsed logical lease time at least three
   original TTLs, at least four distinct committed and confirmed renewals
   (prefer six by step), completion after releasing the blocked model
   response, and no loss; keep the count and safe progress diagnostics,
   including the missing-count regression. Assert the claim and each
   confirmed generation by event or explicit state after each step, not by
   opportunistic polling or a sleep. The claim must not be counted as a
   renewal. Do not fabricate renewal results or lease readings.

   Keep an actual PostgreSQL integration scenario as well: real claim,
   real renewal transactions through the Owner, real post-reply status /
   record reads and new confirmed generation(s), applied distinct inputs
   and completion with no loss. Drive the host's actual scheduled renewal
   with `ManualTime` after startup, with a real store TTL greater than the
   test's entire bounded outer timeout and no requirement to win a short
   real-time race. PostgreSQL's clock still runs in real time and only
   Memory can advance its store clock deterministically; do not describe
   this PostgreSQL scenario as crossing several real store TTLs. Exercise
   multiple renewals and check actual lease rows and confirmed generations,
   not just a synthetic timer call. Keep timing guards for missing events,
   not for deciding correctness.

2. **Overtake after renewal commits, before its reply/reading, on PostgreSQL.**
   Keep the real transaction's `:after_commit` barrier and count the claim
   and first renewal, armed before startup. Use `ManualTime` and a
   real-store TTL larger than the bounded whole scenario. With manual node
   time still stationary, require `start_run/3 == :ok`, a live Run, claim
   confirmed, and no renewal yet. Drive exactly the actual renewal due;
   wait for the hook's commit acknowledgement, then observe the renewed
   record and perform the real `Lease.seize/5` as the operator. Verify
   that the host is still on the claim's generation and no post-reply
   reading could have confirmed the held renewal. Release the Owner's
   reply promptly after the acknowledged seizure; the real Owner call
   still has its existing 5 s service limit, not a clock seam. The
   fixture may instead perform the seizure directly in the post-commit
   barrier before returning, if that removes the round trip to the test
   without changing the order and the other-holder/commit assertions.
   Wait for the pending renewal obligation and drive its real
   scheduled timer (including zero advance), all without advancing to an
   ordinary expiry or fence. Require loss naming the operator, the pending
   reading's receipt and no ordinary expiry-check receive in the seizure
   to loss interval, no input required, later input refused as
   `:lease_lost`, teardown, one committed renewal, and one loss callback.
   The test must not pass because an ordinary expiry check detects the
   same operator. Keep the trace order assertion, not an upper wall-clock
   bound. Bound every awaited event; unwind a held Owner in cleanup.

3. **Late renewal reply: fence the old confirmed deadline on PostgreSQL.**
   Use the existing first-renewal hook (before lock, then after commit)
   with `ManualTime` and a real-store TTL comfortably greater than the
   bounded whole scenario. Freeze node time through startup; require
   the live Run, the claim's confirmed generation/record/until, its
   actual renewal due and its armed node deadline/fence. Drive that
   due; await the before-lock acknowledgement and read the real claim
   record/until without the renewal holding a row lock. Release it to
   commit, await the post-commit acknowledgement, and read the real
   new renewal record and until. Require that it is distinct and later,
   while the host still has the claim's generation, record, until and
   deadline: the reply is held, not confirmed.

   Drive the original armed fence with the reply still held. Do not
   allow an ordinary expiry check sampled *before* the deadline to move
   it: PostgreSQL's clock is real and has not advanced with manual node
   time, so such a reading could legitimately extend the node deadline
   even without renewal confirmation. For example, suspend the host
   before the ordinary expiry is due, advance manual time to one ms
   before the confirmed deadline and verify the ordinary check is queued
   but the fence remains pending. Advance one ms, verify that the actual
   correlated fence message is queued, and resume the host at exactly
   the confirmed deadline. All readers dispatched then have
   `sampled_by >= deadline` and cannot revive it; no earlier reader
   may be outstanding. Always resume a suspended host in cleanup.
   Assert that the loss is `:expired` at that manual deadline and
   precedes any renewal reply (use an event trace and the loss callback,
   not real-time `lost_at` margins). Confirm the renewal really committed,
   with the Store's lease still active, and that exactly one renewal,
   one loss, later admission refusal, and teardown hold. Release the
   Owner only after loss (or observe it was stopped by teardown).
   Guard the real 5 s Owner call timeout: it must not be what caused
   the loss. This is a node-deadline fence test using actual PostgreSQL
   lease records, not a claim that the real store clock passed the
   `until`.

4. **Same-holder re-claim shortens an unconfirmed renewal on PostgreSQL.**
   Freeze node time through start as above, drive exactly the first
   renewal's actual due, and hold its post-commit reply with the existing
   `:cut` hook. Require the new committed record and later renewal until
   while the host remains on the claim generation. Re-claim with the
   same owner through real `Lease.claim/4`, before releasing the reply.
   Use an initial TTL and a shorter re-claim TTL both greater than the
   entire bounded real test timeout, with the shorter TTL less than
   half the initial TTL (for example 240 s and 90 s for a 60 s guard).
   Check the real re-claim record is newer than the renewal record,
   the owner is unchanged, and its until is shorter than both the
   claim and renewal until. Release the renewal's reply, await the
   pending-read obligation, and drive that actual timer at its due
   (including zero advance). With no ordinary check or business input,
   require the real post-reply reading of the shorter record,
   confirmation of the pending renewal into a new generation
   (confirmed record/until are the renewal's, newest seen record/until
   are the re-claim's). Require exactly the deadline implied by
   `seen.t0 + div(min(confirmed_until, seen.until) - seen.now, 1_000)`,
   strictly earlier than the original deadline and the hypothetical
   deadline from the renewal until. Verify the correlated fence timer
   carries that shortened deadline.

   Arm the existing next-renewal hook after the re-claim, drive the
   scheduled new-generation renewal due (immediate with the suggested
   TTLs), and synchronize with host handling before continuing. Require
   that the host starts no renewal job against the superseding record
   (inspect jobs/trace, in addition to the hook's `:renewing_again`
   event and the committed count). A blocked incorrect renewal job must
   be detectable before teardown, not masked by it. Then drive the
   shorter fence, as in scenario 3: queue the ordinary check and fence
   under suspension and resume only at the exact shortened deadline,
   with no previously sampled reader outstanding. Require no earlier
   fence queued, exactly one `:expired` loss at that deadline, no
   renewal of the re-claim before/after loss, later input refused
   `:lease_lost`, teardown and exactly one committed renewal. Keep
   the pending-reading source and timer/event ordering assertions.
   The store lease is still live on its real clock; the test proves the
   host fences at the shorter *node* deadline derived from the real
   re-claim, not actual wall-clock store expiration.

5. **Paused Run-first deadline.** Drive the already injectable trusted
   engine clock, separate from lease/node time. Use the ELZ-576 initial
   arm barrier and parked wake correlation (retire the physical timer
   reference), start and apply pause with the clock strictly before both
   deadlines, and require the exact paused committed Run and pause
   deadlines. Require the Runner's actual timer target to be the earlier
   Run deadline, not the later pause deadline. Advance the engine clock
   to the Run deadline and fire that correlated timer, with the later
   pause deadline still in the future. Require one `:out_of_time` terminal
   notification, precisely one transcript wake with the original Run/
   Attempt/deadline digest and a timestamp at or after Run deadline and
   before pause deadline. Do not inject a synthetic engine wake or call
   the Engine directly. Check that firing an obsolete correlation, or
   before the Run deadline, does not append an early wake. As in ELZ-576,
   order parking before clock advance; when testing a rescheduled timer,
   cancel and retire its physical reference before moving time.

6. **Correct existing claims that cease to be true.** This is a narrow
   factual correction, not a request to add test evidence to the README or
   manifest. At the cited base `e75983de`, correct these passages (if line
   numbers move, find the quoted clauses):

   - `pieces/assembly/run-host/README.md`, lines 830–843: the paragraph
     beginning "Time is measured on both sides of a loss" includes the
     late-reply and same-holder-shortened renewal among real-clock margin
     measurements, and the seized-before-reading renewal among measured
     upper bounds. Remove those three scenarios from the real-clock
     classifications, replacing those specific descriptions with the
     driven node-deadline and correlated event-order distinctions in
     scenarios 2–4. Preserve the unchanged real-clock cases and their
     assertions; do not change the runtime lease Contract.
   - Same README, lines 970–987: "on PostgreSQL, a Run through several
     TTLs of 1 s with six different messages 500 ms apart" becomes
     untrue. Correct it to distinguish the driven Memory lease/node-clock
     scenario (six distinct applied messages, at least four committed
     and confirmed renewals through at least three logical TTLs) from
     real PostgreSQL claims, renewals, confirmations, writes and
     completion with a driven node clock. Qualify the late-reply and
     shorter-cutoff descriptions (977 and 986–987) as the host's
     driven node deadlines derived from actual PostgreSQL lease
     records, not the passage of real store-clock expiry; retain
     the overtake's real seizure and pending-reading order.
   - `pieces/assembly/run-host/piece.json`, line 65, the `grounding`
     test claim for `test/elzoo/run_host_time_test.exs`: correct the
     exact clauses beginning "on PostgreSQL a Run lives through three
     TTLs of 1,000 ms", "time is measured on both sides of a loss",
     "the first-reading-fails renewal, the seized-before-reading
     renewal", "a renewal that commits but whose reply would come
     1.5 s later", "a renewal that commits and whose lease an
     operator seizes before its reading", and "a renewal whose lease
     a same-holder re-claim shortened to 1 s before its reading".
     Make the same factual distinctions as the README, removing
     obsolete wall-clock or TTL-specific claims for the changed
     scenarios without changing adjacent claims for unchanged
     scenarios. Do not change `contract`, operations, dependencies,
     files, limits or any unrelated grounding. The paused Run-first
     claim does not specify literal real-time evidence; it remains
     accurate.
   - Since the manifest bytes change, update only `manifest_sha256`
     of the `assembly/run-host` entry in
     `docs/plans/release-plan.json` and regenerate the index files
     under AGENTS.md section 3 in the last index commit. No catalogue
     status, manifest path, disposition, note or Contract changes;
     the registry row is already correct. Run `mix elzoo.ledger`,
     `python3 scripts/check-roadmap.py --write` and
     `python3 scripts/check-roadmap.py`.

   Keep all particular test commands, load observations, actual
   renewal/confirmation counts and negative-control results in the
   PR body. Do not make new broader claims or describe the driven
   PostgreSQL scenarios as crossing real store TTLs.

Paths: `pieces/assembly/run-host/test/elzoo/run_host_time_test.exs`,
`pieces/assembly/run-host/test/support/run_host_test_helper.exs` if necessary
(existing listed test files); the exact claim corrections in
`pieces/assembly/run-host/README.md` and
`pieces/assembly/run-host/piece.json`; the Piece's manifest hash in
`docs/plans/release-plan.json`; generated `LEDGER.md`,
`docs/plans/views.md` and `docs/plans/dependencies.mmd`.
No other time scenarios or shared files change. Preserve all existing
late-reply, no-reading, expired, stale-reading and loss fencing scenarios,
including the original distinctions exercised by `:late` and `:cut`.
If an ordered trace shows an actual product defect with a timely correlated
reply/read before the old confirmed cutoff, stop and report it rather than
changing the safety fence or weakening assertions.

## Acceptance

**Never commit any temporary probe, stall or negative-control edit**, including
temporary edits to production code. Revert them before committing the repair;
only the permanent fixture changes and the named claim corrections and
necessary index regeneration are in scope.

- Reproduce the original three failures and the two sibling startup hazards by temporary controlled
  stalls and record observations: a delay that crosses the old renewal
  confirmation margin after a commit, a delay that permits the held
  renewal while start is still running (separately for overtake,
  `:late` and `:cut`, with the stall after Owner tracking longer than
  half the old TTL but shorter than the whole TTL), and a delay of more
  than 600 ms before pause. Record actual host generation, lease record/until and
  order of commit/reply/read/fence or terminal; do not present a committed
  count alone as a confirmation. Revert the temporary stalls. Apply the
  same delays after startup/at the equivalent barriers on the revised
  scenarios without advancing their driven clocks: they pass.
- Negative controls, one temporary edit at a time, reverted:
  - Several-TTL: disable the renewal timer/dispatch, then separately
    prevent the correlated post-reply confirmation. The required real
    renewal row or generation/deadline assertion must fail; a fake
    renewal count must not satisfy it. Advance both clocks beyond the
    last unconfirmed cutoff under a deliberately held reply, and assert
    actual expiry/no admission; the revised fixtures must not bypass
    the fence.
  - Overtake: suppress only the pending renewal's reading. With driven
    time frozen the expected loss must fail; as a second check explicitly
    drive the ordinary expiry-check timer and require the source/order
    assertion to distinguish that check's operator loss. Suppress loss
    on a reading of another holder and show the operator loss match
    fails; preserve the original ELZ-500 negative controls in substance.
  - Late reply: temporarily release the post-commit barrier before
    the old fence and let the real post-reply reading confirm the
    renewal. Require that the held-reply/old-generation assertion
    fails (and that, with the new generation confirmed, the old fence
    no longer loses the Run). Separately suppress the correlated
    fence handling while the reply remains held: the expected loss
    at the manual deadline must fail, not be satisfied by a later
    Owner timeout or ordinary check.
  - Shortened cutoff: temporarily calculate the node deadline from
    the confirmed renewal until instead of the earlier observed
    same-holder re-claim until. The exact shorter deadline/fence
    assertion must fail. Separately remove the check that the seen
    record equals the confirmed record when handling the next
    renewal due; the ordered no-renewal/job or armed hook assertion
    must fail before the shorter fence. Keep both controls separate
    and revert them.
  - Run-first: temporarily select the later pause deadline as the
    Runner target (or suppress the real correlated wake). The earlier
    target/terminal/transcript assertion must fail. Do not accept a
    direct simulated successful wake as evidence.
- Repeat each changed scenario in one launch per scenario with
  `mix test pieces/assembly/run-host/test/elzoo/run_host_time_test.exs:<line> --repeat-until-failure 30`
  on the disposable test services. Repeat under CPU contention within host
  service limits, recording load and outcome; no test should depend on
  elapsed real time being smaller than a lease/Run window. Record
  commands, exit codes and every negative control, revert all probes.
  Real service/call-timeout limits and bounded event guards still apply;
  do not claim unbounded scheduler-stall tolerance.
- Run `mix test pieces/assembly/run-host/test`,
  `mix check --piece "$(git merge-base origin/main HEAD)"`, and
  `git diff --check`; require a green exact-head `check-piece` and one
  independent review of the test evidence and preserved lease fencing.
