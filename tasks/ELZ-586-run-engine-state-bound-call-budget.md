# ELZ-586 — assembly/run-engine: state-bound scenarios wait for the real input call contract

- Dependencies: ELZ-504, ELZ-575

Closes #1502.

## Contract and scope

Test-only repair of ready `assembly/run-engine`. The state-bound tests assert a normally applied next input
and correct durable state, not a 3-second latency guarantee. Remove the shorter artificial caller wait
from the functional input checks of the ELZ-232 state-bound scenarios. Use the existing public input/4
call with its fixed 60,000 ms limit. Keep the test case limits, input IDs and fixtures, actual state/record
sizes, ascending and descending order, refused/kept counts, recovery, and all durable-state assertions.
No runtime or Piece Contract change.

Facts checked on main at 1fe422af:
- `pieces/assembly/run-engine/test/elzoo/run_engine_test.exs:10282–10367` (`growth_after_start/1`) offers
  31 nested starts whose child scripts grow to 65,536 encoded bytes on outcome. Some starts are refused,
  and some kept children receive no later input and stay small. The helper awaits running/settled slots,
  then gives each held call its outcome in the specified order. Those outcome calls explicitly pass 60,000 ms to
  bounded/2. After the bound, state, refusal and child identity checks, the final next/wake call at
  line 10357 uses bounded/1 with its default 3,000 ms. This helper at line 6229 starts Task.async,
  waits Task.yield for that shorter interval, kills the waiting task if necessary, and flunks
  "the call did not return in 3000 ms". This is a test-side timeout, not a result from the engine;
  killing the waiting task does not cancel the application of the input.
- The production input/4 at `lib/elzoo/run_engine.ex:54–59` uses GenServer.call with 60,000 ms.
  Its ingress (`:2819–2872`) checks the original record, reads state, checks room, performs a
  DurableUnit.step with the same call limit and then drains. The README already records 4.2–5.0 s
  measured inputs at another upper bound and explicitly promises no execution latency. ELZ-504
  also moved the engine's Unit step/start-snapshot calls to the published 60,000 ms limit.
- The earlier successful hosted root-b job of #1501 (run 47536636036 attempt 1, head 2ce1de8b) and
  the failing one (47539223202 attempt 1, head 1a0eaa72) differ only in Python queue/test code,
  not this Piece or fixture. In the failing job the descending growth summary is printed at
  16:09:43.999 UTC: 26 of 31 children kept, 24 holders grown, one grown on refusal, so at least
  25 × 65,536 bytes of encoded child state at this point, with many committed journal records.
  At 16:09:48.655 UTC the test fails exactly at line 10357, after the growth phase, not on
  the 60-second outcome calls. The ascending case and the later replay case using the same
  helper reach the end in this run. The green job prints the same growth counts at 15:43:40.589
  and 15:43:50.747 UTC. No different functional outcome was reported.
- The failed root-b suite took 611.9 s (149.8 async, 462.0 sync); the prior green one 674.3 s
  (167.0 async, 507.3 sync). Their job load snapshots are only at job boundaries, not at the
  failed request. RunEngineTest is async:false. Neither these coarse timings nor the count logs
  establish a slow Store checkout, CPU starvation, or a journal defect. They do establish that the
  unsupported test wrapper's 3-second limit fired while the actual call was entitled to wait
  longer. The exact completion time and phase of work after the old caller was killed are unknown.
- The common ELZ-232 state-bound group also uses implicit bounded/1 for the same functional next/wake
  assertion in the nested-start, declared-bound, root-growth, validation, room-return and replay
  scenarios and for two cost-known inputs in state_over_its_bound_is_not_stored. These are the
  same unsupported deadline pattern in this one fixture family; no other bounded/1 caller changes.
- ELZ-575 is open and changes the same Piece's state-bound drain (a separate source-test file),
  so merge it first and confirm these facts and exact call contract on main before implementation.

## Change

1. In growth_after_start, remove the test-only shortened wait around the final wake input. Await the actual
   public call directly, assert exactly {:ok, :applied}, and retain headroom, exact kept identities and state
   bytes immediately afterwards. Repeat the same correction for the other ELZ-232 functional next/wake
   calls (line locations on 1fe422af: 9951, 10045, 10089, 10205, 10485, 10577, 10650) and its two
   cost-known assertions (10128, 10145). These calls assert function, not a promise of 3-second completion.
   Preserve the existing 60-second explicit outcome calls and the initial setup's bounded 30-second
   wait, other test groups, bounded/2's default, existing deliberately timed controls and test case limits.
   Do not increase a global/per-module timeout, shorten the fixture or make new public timeout options.
   A call exit or unexpected result still fails; do not resubmit the same input to make the test green.
2. Observe the final wake in growth_after_start separately from setup/growth and subsequent assertions:
   record monotonic elapsed time with scenario and phase, success/exit, and safe numeric fixture counts/
   headroom (not payload, journal contents, destination or private connection information). Measure the
   unheld ascending and descending cases and the shared replay case; record focused repeated local
   durations/load and exact-head hosted values. If the public call still fails or the 240-second test
   budget is actually exhausted, diagnose the observed boundary rather than relaxing the assertion or
   timeout. A diagnostic on failure must not issue another blocking call to the same engine.
3. Add a deterministic test-only held-final-wake control using the same state-bound fixture and the actual
   input/4 path. Once the grown-state assertions are complete, arrange a held engine (e.g. suspend it,
   with a supervised/monitored releaser) and observe the specific final request has been submitted before
   starting a hold greater than 3 seconds (e.g. 3.5 s), but release well before its real call limit.
   The caller must not return an applied result while held. On release the same single call returns
   {:ok, :applied} and the exact bound/kept-state assertions pass. Use a release barrier/monotonic duration
   from the observed submission, not a sleep guessing when a slow fixture started. Guarantee finite
   waits and unconditional resume/cleanup on success, failure and the negative control; do not query
   the held engine for diagnostics. Keep both unheld growth order tests and the real replay test.
   Reuse existing test-only observation facilities; no production hook or extra Store implementation.

Path: `pieces/assembly/run-engine/test/elzoo/run_engine_test.exs` only. No source, README, manifest,
index or shared-path changes. No external dependency.

## Acceptance

1. The ascending and descending tests, `replay_is_equal (state bound)` and the other affected
   ELZ-232 fixture scenarios pass on the existing disposable PostgreSQL fixture. The same exact
   payloads, 31 offered nested starts, actual grown subset, 65,536-byte state bounds, order, expected applied/refused outcomes,
   kept identities, bound checks and journal/restart equality remain. Assert one application of the
   final input, no retry, and still no further work or oversize state than previously allowed.
2. The held-final-wake control reaches the observed submitted call and holds it for more than 3,000 ms
   without an applied reply, then releases and sees the real call apply, followed by the same assertions.
   Temporarily restore the implicit bounded/1 wrapper at that exact shared call site; the held control
   fails with "the call did not return in 3000 ms" (not setup failure, ExUnit case timeout or a rejected
   engine result). Revert the mutation and confirm the control passes; unconditional release/cleanup
   works even when the wrapper kills its waiting task. Keep the existing call_waits_past_the_default
   and existing state-bound negative controls unchanged.
3. Use one ExUnit launch with --repeat-until-failure for at least five completed repetitions of the
   growth scenarios, including both unheld orders, on the pinned toolchain with an isolated worker
   database. Record phase durations and host load rather than claiming every future call fits a measured
   time. Run the shared replay and other affected functional scenarios, and the whole Piece suite;
   record exit codes. A run that fails is evidence to investigate, not a counted successful repeat.
4. Run the Piece gate per AGENTS.md section 5, diff/checks and independent review. The exact-head hosted
   check-piece must exercise all changed tests and print phase durations for both orders and replay.
   Root-b is the historical failing environment; no assertion that the Piece gate is a full root-b run.
   When the full hosted main run follows merge, check its root-b evidence as the normal coordinator
   merge-followup; do not treat success of the unchanged #1501 retry alone as a fix.

## Limits

The specific historical delay inside the engine was not captured; this repair addresses a known artificial
short wait that the API and existing evidence do not promise. It changes no product timeout, durability
or performance guarantee. The public 60-second wait is still not a bound on engine processing or a
cancellation guarantee. Observed test times are measurements, not proofs.
