# ELZ-592 — assembly/run-host: synchronize the ELZ-438 teardown and tagged-reader assertions

- Dependencies: ELZ-438, ELZ-578, ELZ-579

Closes #1076.

## Contract and scope

Test-only repair. Owned path:
`pieces/assembly/run-host/test/elzoo/run_host_test.exs`.
No committed production changes, new clock seam, Contract, manifest,
README, index, dependency or pin change. If there is no supported existing
fixture seam for the driven phase transition below, a temporary bounded
barrier in `pieces/assembly/run-host/lib/elzoo/run_host.ex` at confirm/1
is permitted only for the paired positive and negative controls; restore
byte-for-byte before the gate and never commit it.

At origin/main e1dd919b, both review findings remain:
the stale predecessor observation test (line 965, assertion 1023) pins
`^phase`, and the tagged read whose selected engine dies (line 1115,
assertion 1146) calls refute_received without a trace-delivery barrier.
ELZ-438 merged at 5bf01557 (PR #1074). ELZ-561, ELZ-578 and ELZ-579
address other RunHost test or lifecycle boundaries, not these two.
Hosted full run 47569960389 root shard 4/4 passed both unchanged tests
(17.3 and 159.6 ms); the review identified correctness of test evidence,
not a recorded test failure.

## Cause and repair

1. During a lost start, on_lost holds its callback alive. The independent
   confirm task can report teardown complete between the two reads.
   RunHost.finish/3 then changes the reservation from :tearing_down to
   :awaiting while the callback remains alive. Stale tagged reap must
   still return {:error, :not_running}, not join teardown or terminate
   the callback. In both snapshots require the allowed phase set
   [:tearing_down, :awaiting], admission :lease_lost, and after the stale
   reap require reap: false. Keep the preexisting predicate on phase,
   callback liveness checks, lease revision/ownership checks, eventual
   reservation removal and start's :lease_lost reply. Do not accept a
   missing reservation, :releasing, or other unrelated phase.
2. The tagged reader queues a call to a suspended old engine, is suspended
   itself while that engine is killed, and is resumed after the replacement
   starts. Task.await proves its result, not delivery of trace messages.
   Install the existing RunEngine.status/1 call tracing before resuming
   the exact reader PID; after Task.await, call
   `:erlang.trace_delivered(reader_pid)` and await the matching
   `{:trace_delivered, ^reader_pid, ^ref}` with a finite timeout before
   refuting any status call from that PID. Use that exact marker if pinned
   OTP accepts the exited PID; otherwise use the existing :all idiom,
   awaiting its matching finite delivery marker and still filtering by
   exact reader PID. Do not
   consume status traces while waiting for the delivery marker.
   Keep the old-engine queue evidence, replacement identity difference,
   exact :not_running result and successful reap.

## Acceptance

- The ordinary held-callback test must accept either allowed phase at
  each snapshot. In addition, a mandatory driven positive scenario
  must observe the actual Run phase change from :tearing_down to
  :awaiting between those same snapshots, with the same on_lost callback
  held alive throughout. The worker registers the Unit before claim;
  investigate holding the exact Unit-directory stop in
  RunHost.confirm/1 / stop_unit/1 (e.g. suspend the fixture directory
  once the second claim is held and Unit registered, before resuming
  the Host, and observe the queued stop for that Unit). Do not hold
  a process needed by the Host itself to serve run state reads or
  reap. Use the existing state and queued-message helpers with finite
  bounds to establish the hold is reached. If the directory hold is
  unsupported, use an equivalent existing fixture seam, or the authorized
  temporary confirm/1 barrier before returning its real confirmed result,
  scoped to this Run/Unit only and installed before resuming the Host.
  Use an independently bounded release/cleanup on every failure path;
  no process may stay suspended or wait indefinitely. No committed
  production hook.
- With confirm held and on_lost blocked, observe first snapshot
  :tearing_down and admission :lease_lost, and check callback liveness.
  Exercise the original stale predecessor reap and its exact :not_running
  reply. Release confirm while retaining the callback hold, wait for
  the real Host state to become :awaiting (via observed state/event,
  not elapsed time), then take the second snapshot. Assert the repaired
  predicate accepts this actual transition with reap:false and the
  callback still alive; complete the original start, cleanup, and
  lease assertions. Record both exact states, confirmation arrival/
  release, and the ordering relative to the stale reap. No fabricated
  phase snapshots. Never release the callback before the second snapshot.
- Negative controls, never committed: temporarily restore the old
  pinned phase assertion under the same driven real two-snapshot
  order, and demonstrate it fails on the actual :awaiting observation.
  This paired positive/negative exercise is required even if all ordinary
  repeats begin at :awaiting. Independently check an invalid final phase
  and reap:true are each rejected by the new predicate (a predicate
  control is not evidence of a real phase transition). Temporarily make
  the tagged reader call RunEngine.status/1 on the live replacement
  after the original failure and before returning that same :not_running
  reply (from the same reader PID); identify the actual traced call to
  the replacement. The post-marker refutation must fail on that trace,
  not on a different reply, and the trace must not be consumed while
  awaiting the marker. Restore all edits, including any temporary
  confirm barrier. No fabricated trace messages as the only control.
- All holds, suspensions and tracing have bounded independent cleanup on
  failure; no timing sleeps; keep the existing real Memory and PostgreSQL
  fixture boundaries. Repeat each focused scenario in a single
  `--repeat-until-failure` invocation, run the full Piece suite against
  disposable PostgreSQL, section 5 small gate and `git diff --check`,
  exact-head hosted check-piece and independent review. Record actual
  observations and negative-control failures.
