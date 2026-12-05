# ELZ-578 — assembly/run-host preserves the host exit reason during a child shutdown cascade

- Dependencies: ELZ-576

Closes #1450.

## Contract and scope

On `main` at `3228b84d`, the host links each Runner as its OTP parent and
links its own infrastructure. Killing the host can shut down the engine
through the Registries while the parent's exit is still in transit to the
Runner. The Runner traps exits and immediately stops on a tracked child's
exit. The child and parent are different signal senders, so the Runner can
report `{:shutdown, {:exited, :engine, :shutdown}}` even though the host
was killed.

When the host is already dead as the Runner handles a tracked child's
exit, let OTP handle the parent's link exit. In that race the Runner
terminates with the actual parent reason, including `:killed` when the
host is killed. If the host is still alive at that decision, keep the
tracked child's existing reason
and teardown behavior. Use the existing parent link. Defer the child-driven
stop in the dead-parent case so OTP can process the real signal without
waiting inside a callback, polling, or fabricating a reason. Keep the
worker linked from creation and preserve the existing shutdown of linked
processes, dead-host recovery, and fencing requirement for independently
living EffectIntent owners.

This restores the documented exit-reason guarantee observable through OTP
monitoring. Clarify the precedence in the README and the manifest's
guarantees and test grounding. Add a README Changes entry describing the
observable bug fix. Keep the ready Piece ID and public API. ELZ-576 goes
first because both tasks edit Runner, the README and the manifest.

Paths: `pieces/assembly/run-host/**`, the Piece rows in
`registry/catalogue.json` and `docs/plans/release-plan.json`, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Scenarios and acceptance

1. Use a real started Run with the Runner's parent and tracked engine linked.
   Synchronize the Runner so the engine's real exit is ahead of the
   parent's exit in its receive order, and the host is dead before the
   Runner handles them. For example, suspend Runner scheduling using
   `:erlang.suspend_process/1`, request the engine stop, observe its linked
   exit queued using a bounded fixture, then kill the host and observe
   its exact `:DOWN` before resuming. A `:sys.suspend/1` loop can consume
   the parent's exit out of that order. Require the exact Runner monitor
   to report `:killed`. Repeat the same order with a linked OTP parent
   that actually exits for a distinctive non-kill reason such as
   `{:shutdown, :host_exit_marker}`. A minimal test parent can exercise
   the real Runner exit handler without the normal host teardown
   stopping the worker first. Require exactly the marker reason.
   Confirm the order through process observations. Resume in cleanup
   from the suspending test process.
2. Retain the ordinary killed-host cascade check with distinct monitors for
   the host and the Runner and bounded cleanup assertions for the tracked
   Run set, including the Unit and its writer. Keep the documented
   unlinked EffectIntent exception explicit. Separately exit the engine
   while the host is alive. Hold the host's handling of its own engine
   monitor until the Runner reports the tracked-child reason, then let the
   host process the queued reports and assert teardown and continued host
   availability. This orders the assertion ahead of the host's teardown,
   which can itself kill the Runner. Preserve normal stop, reap and
   restart/fencing scenarios.
3. Negative control: temporarily make the Runner stop immediately on a
   tracked child's exit regardless of parent liveness. The ordered test
   must observe the engine-derived reason and fail at the Runner's exact
   reason assertion. Temporarily return `:killed` for every dead host
   and show the non-kill marker assertion fails. Revert both edits.
4. Repeat the focused scenarios in one `--repeat-until-failure` launch
   against disposable PostgreSQL. Run the RunHost Piece tests, the section
   5 small gate and `git diff --check`. Record commands, exit codes and
   controls. Require green exact-head `check-piece` and one independent
   review of OTP signal order and teardown.
