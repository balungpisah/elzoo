# ELZ-575 — assembly/run-engine lets later slots progress when an event wait cannot activate within the state bound

- Dependencies: ELZ-430, ELZ-505

Closes #1068.

## Contract and scope

On `main` at `3228b84d`, a fresh v2 event activation can fail before
append in two ways. If the projected state still fits the hard bound but
would spend reserved admission room, `admits?/1` returns false and the
drain returns `:record_size`. If the projection exceeds the hard bound,
the replay transition asserts `fits?/1` before the live admission check.
The surrounding rescue reports `:source_unavailable`. In both cases the
wait stays ready and the next drain can pick it ahead of every later slot.
ELZ-430 sets the admission reserve. ELZ-505 goes first because it also
changes the engine, README, manifest and manifest hash.

Use one pure, validated activation projection for live preflight and the
historical fold. Let the live path check the projected hard fit and the
admission reserve explicitly before committing. Preserve the replay
assertion at its existing point in the projection and preserve the fold's
invalid-record classification and restoration of waiting state. A live
invalid projection still follows its error path. A live hard-fit or
admission-room refusal skips the occurrence for the committed state used
by the projection. It writes no activation, keeps the slot ready with
its reservation and deadline, and exposes no waiting ticket.

Other eligible slots progress in key order. Reconsider skipped occurrences
after a committed state change or on the next drain. End the drain when
no eligible step can progress. A size deferral alone leaves the triggering
operation's normal disposition, including an actual duplicate that enters
the drain. Keep skip keys local to this drain. If ready-slot processing
appends an owner view before preflight refuses, discard marks for the old
state, retain the refusal for the newly projected state and restart
priority selection there. After any other append, select pending stops,
retained inputs, held reports, kept losses and finished children through
the existing priority path before choosing another slot. Keep recorded
activation IDs, source failures, fenced lookup failures, storage rejection
and uncertain commits outside the skip. Use the same drain path for
startup, replacement recovery, inputs and controls.

A deferred ready wait at or beyond its deadline takes the existing
`run_or_authority` refusal when the normal drain selects it and the
current Attempt still owns it. If the deadline is reached during a
successful source-head read, take the same refusal after revalidating the
owner, Attempt and otherwise eligible ready slot. Real source and owner-read failures
still report their errors. The paused drain does not select a ready wait.
It stays ready until a drain can select it again, unless existing Run
closure or Attempt rules settle it first. The ordinary expiry pass for
waiting, running and approval slots is unchanged.

Update the manifest Contract, test grounding and README event-wait and
failure descriptions. Add a README Changes entry for the observable
progress, deadline and reply behavior, including how to check wait status
after an applied input. Keep the ready Piece ID under the pre-release rule
and keep the current record formats and historical folds.

Paths: `pieces/assembly/run-engine/**`, the Piece rows in
`registry/catalogue.json` and `docs/plans/release-plan.json`, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Scenarios and acceptance

1. Drive the public engine before the wait's deadline with an early ready
   v2 event wait and later eligible work. Use separate fixtures for a real
   activation candidate that fits the hard bound but consumes reserved
   admission room and one that exceeds the hard bound. In both fixtures,
   assert no activation row or ticket, the same ready slot and reservation,
   and durable progress for later work that fits. Check the applied reply
   and run a genuinely repeated committed input ID through the drain to
   check the duplicate reply. A candidate inside both bounds activates.
2. Establish state A with a size-deferred wait. While selecting another
   ready wait, arrange a real owner-view append to state B before the
   second wait's activation also fails preflight. Observe the append and
   the two keys' source calls. Higher-priority drain work gets its turn
   first in B. The first wait can be selected again in B, and the second
   wait is not projected against B a second time. In a separate no-append
   case, each blocked occurrence is tried once and the drain returns.
   Then free room with an ordinary committed step before the deadline
   and require the wait to activate once with its stable ID and a fresh
   source head, with the input/result pair recorded before ticket exposure.
   Exercise startup or replacement recovery as well as live input. Use
   a replayable fixture for reopen and check the recovered view and
   ordering against committed records.
3. Leave a size-deferred wait ready until the deadline. With a driven
   clock, show its next eligible drain refuses it once with
   `run_or_authority`. Independently cross the deadline inside a successful
   head read and require the same refusal. While paused, drive an input
   at or beyond the wait deadline and assert the slot remains ready
   without a ticket or a settlement. Resume before the Run or pause
   deadline and assert exactly one ready-slot refusal, with no activation.
4. Inject genuine source failure, a failed fenced lookup, and uncertain
   activation append separately. Require the existing error, halt or
   replay behavior and show that none becomes a size skip. Keep v1
   dispatch, both v2 historical reader folds and existing v2 source
   cases green.
5. Negative controls: independently restore the raising live projection
   for the hard-fit case, and the original drain error for the
   admission-room case. Each must fail its later-slot progress check.
   Clear the just-recorded refusal on the owner-view append and show the
   duplicate projection assertion fails. Keep old skips after a
   state-changing append and show reconsideration fails. Restore the
   source-error fallthrough after a successful head read crosses the
   deadline and show the refusal assertion fails. Revert each edit.
6. Run the focused scenarios, the RunEngine Piece tests, the section 5
   small gate and `git diff --check`. Record exit codes and negative
   controls. Require green exact-head `check-piece` and one independent
   review of progress, error boundaries and historical replay.
