# ELZ-566 — Wave 4 native-input fencing checks live engine name resolution

- Dependencies: none

Closes #1408.

## Contract and scope

Root test repair. At `0a32c72e`, "uncertain native input stays fenced until safe reopen and original-ID confirmation" requires an empty raw engine Registry row after each native-input fence. Run 47303668800 observed a row after fencing. The controlled reproduction in #1408 held the Registry partition while the PID died and the engine's via name resolved to `nil`. Registry removes the raw row asynchronously. The existing reopen helper already waits for that cleanup with a deadline.

Paths: `test/wave4_channel_test.exs` only. Runtime behavior and Piece Contracts are unchanged.

## Scenarios and acceptance

1. At both native-input fence assertions in the named test, require `GenServer.whereis({:via, Registry, {fixture.native.registry, unit_id}})` to return `nil`. Keep the exact unknown and blocked replies, DurableUnit directory and task cleanup, unchanged conversation view, no additional work, bounded reopen, original-ID duplicate confirmation and final acknowledgement assertions.
2. Against disposable PostgreSQL, temporarily hold only the engine Registry partition immediately before injecting the second read failure. Capture the engine PID first. Require the correct fencing replies, a raw row for the dead engine and no live via-name resolution while cleanup is held. Resume the partition in `after` before reopening. The complete test passes with the live-name checks. Repeat with the old raw lookup assertion restored as a negative control and record that it fails on the stale row. Revert the temporary instrumentation and the control.
3. Report separately any recurrence of `{:blocked, :native_child_exit}` in the append paths of this test or "native input append remains live and unresolved until its PostgreSQL writer is released." Those two loaded observations precede the registry assertion and need separate investigation. Keep the expected `{:blocked, :native_input}` in this repair.
4. Repeat the focused test in one `--repeat-until-failure` launch. Run `mix test test/wave4_channel_test.exs`, `mix check --affected origin/main` and `git diff --check`. Require the full exact-head hosted check and section 6 review of the fencing and cleanup assertions.
