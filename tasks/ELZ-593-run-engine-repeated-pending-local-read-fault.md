# ELZ-593 — assembly/run-engine: preserve the buffered local outcome through repeated journal scan failures

- Dependencies: ELZ-434, ELZ-482, ELZ-586, ELZ-588

Closes #1077.

## Contract and scope

Test-only coverage of existing buffered local work semantics. Owned path:
`pieces/assembly/run-engine/test/elzoo/run_engine_read_failure_test.exs`.
No runtime, manifest, README, Contract, index, dependency or pin change.
A temporary negative control in
`pieces/assembly/run-engine/lib/elzoo/run_engine.ex` is allowed only
for the check below; restore and never commit it.

At origin/main e1dd919b the ELZ-434 scenario at line 965 still arms
ReadFaultStore.fail_all_scans(:unavailable), rejects next-1, checks
pending_local, clears the fault and retries next-1. ELZ-434 merged at
004a94ac (PR #1069); later ELZ-482 changed replacement ownership of
local tasks and ELZ-588 settled other shutdown fixtures; neither adds
the missing second failure. Hosted full run 47569960389, root shard 3/4,
passed that original 224.6-ms test. This is a review-discovered coverage
gap, not an observed production loss.

## Cause and repair

ReadFaultStore wraps only the engine journal scans (not the Unit's Store);
the persistent fault is not consumed by one read. After recovery drain
activates w2, flush_pending_local must preserve the exact queued record
when find_input_fenced returns an error; current runtime returns
{:error, reason, s} with the original queue. A single failure followed by
success cannot show preservation across more than one rejected input.
The comment/test title calling this a one-shot failure is inaccurate.

Extend just that scenario. Capture the full pending record for local_id
after the work task's normal DOWN and buffered observation. Keep the
persistent scan fault armed after the first rejected next-1; issue a
second input with a distinct ID next-2 under the same verified context.
For both inputs require the stated :source_unavailable result, armed
fault, uncommitted local_id and caller IDs, exactly the original single
event activation, cleared reconciliation and running local slot, and
the exact buffered record (not merely another entry with the same ID).
Use the normal Store's journal helpers, independent of the fault wrapper,
for committed evidence. Ensure the second attempt actually hits a
failed scan while flushing that queued outcome; observe actual flush entry
and its failed find_input_fenced for the exact queued ID (a scoped trace or
temporary test-only control if necessary), not merely count all wrapper
reads, since current/1 can perform other lookups first. Do not simulate a
second rejection by invoking an unrelated failing branch.

## Acceptance

1. Before clearing the fault, both rejected input IDs and the local ID
   are absent from the journal, the same pending record is still held
   exactly once, the slot remains running and the same engine is alive.
   No additional local work is started or event activated. The persistent
   fault remains armed.
2. Clear the fault once. Retry next-1 and then next-2 by their original
   IDs; require applied replies, settled/completed local outcome, empty
   pending entry, exactly one committed local outcome and one each of
   the two input IDs in durable journal order local_id < next-1 < next-2.
   Preserve the resource-open fixture and other original assertions;
   release the held opening task with its original result and bounded
   cleanup independent of whether the assertions pass. Update the test name/comment to describe the persistent
   fault; keep the original first-rejection and recovery-drain evidence.
3. Temporary negative control, never committed: at the precise
   find_input_fenced error branch of flush_pending_local, pop the
   queue on the *second* failed lookup of this exact fixture ID, scoped
   to the actual flush entry and lookup so the original single-failure
   assertion still passes. A first-failure pop is not an adequate control. Demonstrate failure at the new preservation assertion;
   also show an early-clear control fails the second rejection/armed
   assertion. Restore byte-for-byte before the gate. Do not change
   the Contract if a real bug is found: report a separate scoped
   runtime repair with its own task.
4. Run the focused scenario repeatedly in one
   `--repeat-until-failure` invocation on disposable PostgreSQL,
   the read-failure file, entire run-engine Piece suite, section 5
   small gate, `git diff --check`, exact-head hosted check-piece
   and independent review. Record actual observations and controls;
   no new proof or universal recovery claim.
