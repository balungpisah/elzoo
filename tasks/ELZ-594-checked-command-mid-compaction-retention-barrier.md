# ELZ-594 — assembly/checked-command: exercise explicit retention inside an in-flight automatic checkpoint

- Dependencies: ELZ-418, ELZ-439, ELZ-445

Closes #1078.

## Contract and scope

Test-only coverage of the existing concurrency Contract. Owned path:
`pieces/assembly/checked-command/test/elzoo/checked_command_test.exs`.
Temporary negative controls only in
`pieces/assembly/checked-command/lib/elzoo/checked_command.ex`;
restore byte-for-byte, never commit them. No production helper, API,
Contract, README, manifest, index, dependency or pin change.

At origin/main e1dd919b, exercise_concurrent_maintain_barrier/1 at line
4966 (Memory and PostgreSQL) holds op-4 before append; maintain/3
evicts op-1 and retains through row 3. The later after_commit reload
sees the newer anchor and skips the automatic cycle. ELZ-418 merged
at 32924896 (PR #1075); ELZ-439 exposes public codecs and ELZ-445
removes a module cycle, not this coverage gap. Hosted full run
47569960389 root shard 1/4 executed the existing Memory (14.7 ms)
and PostgreSQL (65.3 ms) tests successfully. No production failure
reported, and passing these tests does not exercise the mid-cycle guards.

## Cause and repair

after_commit/3 reloads the current projection once threshold is reached,
then calls cycle_with/4. item_free?/4 accepts a missing outbox item only
at or below known low_water, refreshing :head when the old projection's
low_water does not cover it. anchor/4 re-reads head and refuses an
otherwise valid stale projection when its low_water differs. The existing
barrier exercises neither because it is before the automatic cycle's
reload.

Add a second shared scenario and run it against both real Memory and
disposable PostgreSQL stores via the existing Probe. Use the existing
window 100, skew 10, checkpoint_rows 4, op-1 issued at 50, op-2..4 at 200,
and ack rows 1..3. Hold op-4's *automatic cycle*, not its append or
projection load, at the first read_ack for the expired op-1 item after
the successful row-4 append, and before delegation to the Store. Scope
the one-shot hook to the automatic caller and relevant item/stream.
Probe.call invokes the hook outside the Agent and before the real
operation, so concurrent maintain need not block on it. Explicitly
unhook/disarm before letting maintain execute. Record the arriving PID,
operation/key and evidence that row 4 is already committed, with the
automatic projection loaded against low_water 0. Do not hold a
transaction lock or suspend the Store Agent itself.

While held, capture the actual acknowledged op-1 item key and nonce
before retention, then perform real CheckedCommand.maintain(handle, tenant,
200). At this fixed watermark and with no preexisting checkpoint at row 4,
require exactly checkpoint 4 and low_water 3 with row 4 pending; verify
the genuinely absent ack reply for that same op-1 key (not a hidden test
reply), and result(op-1) is not_observed. Use a different
marker sequence only if a demonstrated valid fixture reason makes one
necessary; explain it and require the corresponding exact checkpoint and
floor, never merely some advancement through row 1. Verify
the current checkpoint, resource revision 4 and pending row-4 item.
Then release the blocked read_ack: the automatic cycle must receive
:absent for op-1 and refresh the real head because its initial low_water
was 0. Its subsequent anchor_head read sees the advanced low_water and
the stale cycle stops before read_checkpoint, put_checkpoint, marker
append or retain. The command itself remains completed (after_commit
does not change its committed outcome).

Use Probe.calls/reset and narrowly scoped separate observations of
the actual read_ack/head replies and caller at this barrier; the existing
summary omits replies, so preserve its shape for all existing consumers.
Isolate the automatic caller's post-release operations from maintain and from the
test's own queries, e.g. reset after all maintain/assertion reads and
before release, then snapshot the trace before querying again.
Assert the precise read_ack(:absent) for the known op-1 key -> head
refresh -> anchor-head sequence, with two distinct actual head reads
returning the new floor, and no attempted checkpoint lookup/write or
retention by the stale cycle, all before the test's own inspection reads,
not only the eventual correct public result. Do not assert exact incidental
full query counts or require a different
Store implementation. No synthetic absent reply as the main scenario.

## Acceptance

1. Both Store variants execute the mid-cycle barrier and the original
   pre-append barrier. Assert the actual advancing low_water and
   absent ack item while the automatic caller remains held. Require
   committed op-4, retained live-state resource and pending outbox,
   no additional append/checkpoint/retain from stale automatic cycle,
   no resurrection of op-1, including on a reopened handle, and refusal
   of re-execution with its original expired issue time. Check that
   maintain still works normally after this interleaving. Use bounded
   message handshakes with release/cancellation on failed assertions;
   no sleeps or latency thresholds as ordering evidence.
2. Separate temporary negative controls: remove the :head refresh
   for an absent item above the stale projection floor (return false);
   the required refresh observation must fail, even if the later
   anchor guard prevents corruption. Then restore and independently
   bypass the low_water equality guard in anchor/4; the forbidden
   checkpoint lookup/write attempt must be observed and fail even if
   the Store ultimately refuses the stale write. Show the controls
   fail for both Memory and PostgreSQL, at the named assertions.
   Revert all temporary edits before running the gate.
3. Run both new scenarios repeatedly in one ExUnit launch per
   condition, the existing two barrier scenarios and the full
   checked-command Piece suite using disposable PostgreSQL, section 5
   small gate, `git diff --check`, exact-head hosted check-piece and
   independent review. Record traces at the declared boundaries,
   actual control failures and observed state; do not claim a general
   proof of linearizability.
