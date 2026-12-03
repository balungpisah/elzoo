# ELZ-459 — state/event-log: Writer.snapshot/1 non-public, no hidden call into Elzoo.Checkpoint, and a documented Writer.checkpoint/4

- Dependencies: ELZ-456, ELZ-457, ELZ-455, ELZ-454, ELZ-458

Part of the fix for #1125 (closed by ELZ-455).

## Outcome and scope

Change `pieces/state/event-log/**` under the existing Piece ID
`state/event-log`. A breaking change of the Writer interface, after every
caller in the repository has moved (the dependencies above). One Piece
directory: `Elzoo.Checkpoint.take/4`'s pid clause keeps sending the
`{:checkpoint, …}` message, which this task keeps, so `state/checkpoint`
stays green; the follow-up task
ELZ-523 moves that clause onto
`Writer.checkpoint/4` after this task merges.

1. Remove `Elzoo.DurableLog.Writer.snapshot/1` and its `:snapshot` call
   handler. A caller reads the model with `Writer.query/3`
   (ELZ-452).
2. Remove both `apply(:"Elixir.Elzoo.Checkpoint", ...)` calls of
   `lib/elzoo/durable_log/writer.ex`. The `:checkpoint` option must hold
   `fold_version`, `decode`, `recover` and `take`; the old two-key shape stops
   `init` with `:invalid_checkpoint`. A `{:checkpoint, stream, version,
   encode}` call (what `Elzoo.Checkpoint.take/4` sends to a Writer pid) on a
   Writer started without `:checkpoint` replies
   `{:rejected, :checkpoint_not_configured}` and the Writer keeps running.
   Add `Elzoo.DurableLog.Writer.checkpoint(writer, stream, version,
   encode)` as the documented call for that message (a `GenServer.call/2`,
   so the same 5,000 ms default timeout as today), and name it in the
   README and `piece.json`. Its results are the message's results,
   unchanged. The message stays the Writer's internal protocol;
   `Writer.checkpoint/4` is its documented call.
3. The event-log tests read the Writer state with `:sys.get_state/1`
   (test-only access).
4. `README.md` and `piece.json` (`contract`, `limits` "Checkpoint support is
   optional and requires state/checkpoint", `grounding`; both name
   `Writer.checkpoint/4` and its results, including
   `{:rejected, :checkpoint_not_configured}`); `## Changes` entry:
   what breaks (`snapshot/1` removed; old `:checkpoint` shape refused;
   `Checkpoint.take/4` on an unconfigured Writer refused) and how to move
   (`Writer.query(writer, & &1)` for the model; add `recover:
   &Elzoo.Checkpoint.recover/5, take: &Elzoo.Checkpoint.take/4` to the
   option; call `Writer.checkpoint/4` rather than sending the message).
   `Writer.checkpoint/4` is additive. No stored format changes.
Files changed in `state/event-log`: `lib/elzoo/durable_log/writer.ex`,
`test/elzoo/durable_log_writer_test.exs`, `README.md`, `piece.json`.

Paths: `pieces/state/event-log/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- `rg 'Writer\.snapshot|Elixir\.Elzoo\.Checkpoint' pieces lib test` finds
  nothing; `mix xref graph` shows no call from `state/event-log` into
  `Elzoo.Checkpoint`.
- The old option shape stops with `:invalid_checkpoint`; the hook shape
  recovers and checkpoints as before; `Checkpoint.take/4` on a Writer without
  `:checkpoint` returns `{:rejected, :checkpoint_not_configured}` and a later
  `append/4` works.
- `Writer.checkpoint/4` on a configured Writer returns the same result as
  the message (a committed checkpoint that `Elzoo.Checkpoint.recover/5`
  then seeds from), and on an unconfigured Writer
  `{:rejected, :checkpoint_not_configured}`.
- Tests of every ready Piece that depends on `state/event-log` pass (the small
  gate's dependent tests and per-ID consumers).
- Negative control, recorded and reverted: restore the old-shape fallback;
  the `:invalid_checkpoint` test fails.
- Run `mix test pieces/state/event-log/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report the
  commands and exit codes. Durable-state Piece: local small gate, full
  independent review, green exact-head hosted `check-piece` and the automated
  review pass (or its authorized replacement) before the merge queue.
