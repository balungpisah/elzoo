# ELZ-523 — state/checkpoint: take/4 with a Writer pid calls Writer.checkpoint/4

- Dependencies: ELZ-459

Follow-up of ELZ-459 (as amended), which adds the documented
`Elzoo.DurableLog.Writer.checkpoint/4` and keeps the Writer's
`{:checkpoint, stream, version, encode}` message as its internal protocol.
A change of the ready Piece `state/checkpoint` under its existing ID. One
Piece directory. `main` is green before it (ELZ-459 keeps the message) and
after it.

## Outcome and scope

Facts to confirm on the base you start from (ELZ-456 and ELZ-459 merged). If
one differs, stop and ask.

- `Elzoo.Checkpoint.take/4`'s pid clause is
  `def take(writer, stream, version, encode) when is_pid(writer), do:
  GenServer.call(writer, {:checkpoint, stream, version, encode})`
  (`lib/elzoo/checkpoint.ex` 8-9 at `82c35822`).
- `Elzoo.DurableLog.Writer.checkpoint(writer, stream, version, encode)`
  exists (ELZ-459), is documented in the `state/event-log` README and
  `piece.json`, and returns the message's results, including
  `{:rejected, :checkpoint_not_configured}` for a Writer started without
  `:checkpoint`.
- The `state/checkpoint` README has a sentence on `take/4` with a Writer pid
  (added by ELZ-456).
- `state/checkpoint` declares `state/event-log` as a dependency.

1. The pid clause of `take/4` calls `Elzoo.DurableLog.Writer.checkpoint/4`
   instead of `GenServer.call/2`. Its results do not change.
2. `README.md`: the sentence on `take/4` with a Writer pid names
   `Writer.checkpoint/4`. Add a `## Changes` line for the task: no behaviour
   changes; `take/4` with a pid now goes through the documented Writer call.
   (Add the `## Changes` section if the README has none.)
3. `piece.json` and the README say what is true after ELZ-459: the limit on
   the `:checkpoint` hook says that `take/4` with a Writer pid calls
   `Writer.checkpoint/4` and that a Writer started without the hook never
   reaches this Piece (`take/4` with its pid returns
   `{:rejected, :checkpoint_not_configured}`), in place of the sentence on
   the path by name; the grounding of `test/elzoo/checkpoint_test.exs` and
   the README evidence line name the new test. The release-plan row of
   `state/checkpoint` follows: `manifest_sha256` of the new `piece.json`;
   `note` stays equal to the unchanged `contract`.

Files changed: `pieces/state/checkpoint/lib/elzoo/checkpoint.ex`,
`pieces/state/checkpoint/README.md`, `pieces/state/checkpoint/piece.json`,
and a test in `pieces/state/checkpoint/test/elzoo/checkpoint_test.exs` only
if the existing tests do not already cover both results of item 1 below.

Paths: `pieces/state/checkpoint/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256`; `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`) as the generators
write them. New external dependencies: none.

## Acceptance

- `rg -n 'call\([^)]*\{:checkpoint, ' pieces/*/*/lib --glob '!pieces/state/event-log/**'`
  finds nothing.
- `take/4` with a configured Writer pid commits a checkpoint that
  `Elzoo.Checkpoint.recover/5` then seeds from, and with an unconfigured
  Writer pid returns `{:rejected, :checkpoint_not_configured}`. These are the
  same results as before the change.
- Negative control, recorded and reverted: restore `GenServer.call/2` in the
  pid clause; the `rg` check finds the sender.
- Run `mix test pieces/state/checkpoint/test`, `mix check --piece "$(git
  merge-base origin/main HEAD)"` and `git diff --check`; report the commands
  and exit codes. Piece small gate (durable state, so local), one light
  review, a green exact-head hosted `check-piece` and the automated review
  pass (or its authorized replacement) before the merge queue.
