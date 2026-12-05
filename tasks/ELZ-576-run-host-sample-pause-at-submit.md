# ELZ-576 — assembly/run-host samples the pause deadline after confirming engine readiness

- Dependencies: ELZ-421

Closes #1072.

## Contract and scope

On `main` at `3228b84d`, `Runner.entry/3` for a first submission and
`Runner.submit/3` for resampling both call the trusted context before
`forward/3`. For an AI outcome, a control that left the Attempt
unconfirmed can make `forward/3` block on `RunEngine.deadlines/1` and
`RunEngine.status/1`. The pause window can pass in that interval, so the
engine rejects the input before appending. The timer wake already
confirms the Attempt in its deadline and status reads before entering
`wake/2`, so it does not take the extra forwarding-time read.

Keep a prepared frame and base correlation separate from the context fixed
by an actual engine submission. Run the forwarding readiness check first.
Once admitted, sample the trusted context for a first submission or a fresh
operand and send with no intervening engine, route or Store read. Do not
sample or freeze an operand on a readiness failure. Preserve the shared
confirmation and terminal checks, keep-alive marking for actual calls,
and public input/control forwarding and replies. This applies to the
worker's AI outcomes and timer wakes. Preserve AI outcome correlation to
the action's own Attempt. Wakes use the timer's confirmed current Attempt
and deadline. A replaced timer, or a failed read in its firing, sends
nothing.

Once sent, preserve the exact ID, frame and context across an unavailable
reply or unknown call exit. Resample a sent entry only after the engine's
definite pre-append `:pause_deadline_required` refusal. Preserve initial
and subsequent invalid trusted context reporting and the existing retry
policies, including wake retries only by their timer. Under `:finish`,
make no pause-context call on account of this change.

Update the README input and time contracts, Changes entry, manifest
Contract and relevant test grounding. Consumers can observe the corrected
pause window and the removal of a spurious first-send refusal or retry.
Keep the ready Piece ID under the pre-release rule. Formats and public
signatures stay as they are.

Paths: `pieces/assembly/run-host/**`, the Piece rows in
`registry/catalogue.json` and `docs/plans/release-plan.json`, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Scenarios and acceptance

1. Drive a real host and engine. Put the worker in the unconfirmed state
   through a control and a forced failed confirmation, then hold the
   forwarding-time engine read using an acknowledged barrier. Advance a
   controlled engine/spec clock beyond the short window an early sample
   would give, then release the read. Observe context sampling, forwarding
   and the reply in order. Require a first AI outcome to reach the engine
   with a live operand, with one input under the action's original ID.
   Exercise both first submission and resampling after a real definite
   pre-append refusal. Prove that a readiness failure alone makes no
   engine input, does not call the trusted context and leaves the next
   actual submission free to take a fresh operand.
2. Keep the timer wake's existing read-before-sample behavior through the
   shared refactor. Hold the wake's own deadline/Attempt read and require a
   live operand on the first wake and after a definite pre-append refusal.
   Check a replaced target. Also fire the timer at an unchanged deadline
   after the Attempt changes. Require no submission under the obsolete
   digest ID and an applied wake using the newly confirmed Attempt and its
   own digest ID. Exercise outcomes and wakes after an ambiguous
   submission: change what
   the context would give, then assert exact replay bytes and at most one
   applied input. Keep the no-future-operand, acknowledged dedup, terminal,
   and public input/control regression assertions.
3. Negative controls: temporarily move first sampling and resampling before
   readiness independently on the unconfirmed AI outcome path. Each
   corresponding held-read scenario must
   fail at its order or actual engine result assertion. Temporarily resample
   on an ambiguous reply and show that the byte-equality check fails. Revert
   the edits. Use events and a driven clock for the race, with real-time
   waits only as outer guards.
4. Repeat the focused scenarios in one `--repeat-until-failure` launch.
   Run the RunHost Piece tests, section 5 small gate and `git diff --check`.
   Record commands, exit codes and controls. Require green exact-head
   `check-piece` and one independent review of forwarding and retry identity.
