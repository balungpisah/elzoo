# ELZ-589 — runtime/lua-sandbox: distinguish early exit from the absolute deadline in the caller-survival tests

- Dependencies: ELZ-386, ELZ-426, ELZ-522

Closes #669.

## Contract and scope

Test-only repair of the ready Piece; no runtime, deadline, policy, frame limit,
manifest, README, index, dependency or pin change. Owned path:
`pieces/runtime/lua-sandbox/test/elzoo/lua_sandbox_protocol_test.exs`.
Use the existing test helper. No new production clock or Port seam.

At main e1dd919b, the test at line 495 still makes 200 maximal-frame
exchanges with an executable that exits immediately and requires
`{:host_outcome, :process_exit}` for each. The reported local full gate at
e88c4247 observed one `:wall_time`; the isolated file and hosted run passed.
ELZ-386 fixes protocol outcome wording, ELZ-426 moves the Lua release, and
ELZ-522 qualifies steps, not this assertion. Hosted full run 47569960389,
root shard 3/4, passed the 200 exchanges in 7,630 ms; that is aggregate
test time, not a per-exchange latency bound.

## Cause and repair

`LuaSandbox.run/2` starts its monotonic clock before validation/encoding;
`Child.exchange/3` awaits the Port owner's reply or DOWN up to the absolute
deadline, then sends stop and still waits for the owner to finish reaping.
Child exit, the BEAM observing that exit, and the owner reporting it are
different events. Even an executable whose only action is to exit does not
guarantee its outcome is observed within 1,000 ms on a loaded scheduler.
The Contract permits wall_time when the deadline passes first. The precise
delay in the reported exchange was not recorded. Do not infer an orphan
or a wrong runtime outcome merely from the assertion.

Separate the scheduling-sensitive stress assertion from exact classification
evidence. Retain the 200 exchanges, exact maximum frame and companion
one-byte-too-large refusal. Record each exchange's caller-side monotonic
elapsed time and outcome; accept process_exit, or wall_time only with a
caller-elapsed lower bound consistent with reaching the actual deadline
(account for the clock's millisecond resolution; measure from before the
public call). This elapsed time includes cleanup: it is not evidence of
which event won. The exact classification and independently held-child
deadline scenarios supply the positive discrimination. Reject any ordinary
result, refusal or other host outcome. Record counts and elapsed range
separately for each of the three stress batches; require actual process_exit
evidence in each batch, not aggregate exit counts or an all-timeout batch.
Check caller survival and no leaked owner/child; use the existing PID-file,
caller-state and reaping checks where applicable. A PID-file not written
before a stop is not proof of absence: use owner/Port settlement evidence,
and distinguish a child that never started from a started child.

Keep a separate exact process_exit classification scenario with a small
request to the real immediately-exiting fake, with positive evidence that
this executable actually started and its exit was observed before the
deadline (e.g. its start marker and scoped Port-owner observation);
process_exit from failed launch is not that evidence. Preserve the existing
exact exit-status and malformed-frame scenarios and exact wall_time case with an independently
held child. Use a message/monitor/trace barrier if a scheduling order needs
to be forced, not sleep-and-hope. Do not retry until the outcome happens to
match. The stress test may distinguish the two legitimate outcomes; the
exact classification tests must still require their named outcome. Audit
the two neighbouring maximal-frame exit stress tests and the caller-state
matrix for the same scheduling assumption, fixing just that assumption
where present and retaining their distinct close-input/external-exit
and reaping evidence. For close-input and external-kill successes require
concrete evidence of the intended close/kill event for that child, not
a failed launch. Monitor and settle the external-kill helper (including the
caller-state matrix), with bounded completion/cleanup and no helper left
running or late mailbox messages. Do not generalize the relaxation to
protocol errors or tests whose purpose is deadline measurement.

## Acceptance and evidence

1. Repeat the old focused test under ordinary and bounded shared CPU load
   (one launch per condition, `--repeat-until-failure`); report actual
   observations or non-reproduction, elapsed times, outcomes and load
   context. Do not saturate a shared host without its coordinator's approval.
2. Run the repaired stress, exact exit and exact deadline scenarios. Show
   that the caller remains alive, retains its links/monitors/flags/mailbox
   where the existing test measures them, and that started children are
   reaped; no new timeout or production clock change. Keep existing
   maximum-frame, oversize and next-valid-call assertions.
3. Negative controls, never committed: temporarily make the stress assertion
   reject a genuine driven deadline outcome (hold the fake at an event
   until the unchanged deadline expires); the old assumption fails.
   Temporarily feed an invalid outcome and a falsely early wall_time into
   the new assertion and show each fails. Independently inject the wrong
   classification (wall_time) at the result boundary of the genuine exact
   early-exit scenario; show the unchanged precise process_exit expectation
   rejects it. All temporary fake/fixture edits are reverted; held children
   are cleaned up even on failure. No weakening the actual runtime.
4. Run the protocol file with repeated focused tests, the entire
   lua-sandbox Piece suite, section 5 selected gate, `git diff --check`,
   exact-head hosted check-piece and independent review. Report actual
   observations, not a universal scheduling or latency claim. If a real
   classification/cleanup regression is observed, report it separately
   instead of hiding it by changing the assertion.
