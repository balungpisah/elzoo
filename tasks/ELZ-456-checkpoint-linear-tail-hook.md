# ELZ-456 — state/checkpoint: linear tail read and the explicit Writer hook

- Dependencies: ELZ-452

Part of the fix for #1125 (closed by ELZ-455).

## Outcome and scope

Change `pieces/state/checkpoint/**` under the existing Piece ID
`state/checkpoint`. ELZ-452 lets a Writer take
`recover: &Elzoo.Checkpoint.recover/5` and `take: &Elzoo.Checkpoint.take/4`
in its `:checkpoint` option instead of reaching `Elzoo.Checkpoint` through a
hidden `apply`. This task makes `state/checkpoint` the documented supplier
of that hook; no new function is added (the hook is the two existing public
functions).

1. **Linear tail read (tactical).** `read_tail/4`
   (`lib/elzoo/checkpoint.ex`) accumulates 1,000-row pages with `acc ++ rows`,
   which copies the prefix on every page; accumulate without that copy.
   Results are unchanged.
2. **Hook evidence.** A test starts an `Elzoo.DurableLog.Writer` with
   `checkpoint: %{fold_version: 1, decode: d, recover:
   &Elzoo.Checkpoint.recover/5, take: &Elzoo.Checkpoint.take/4}`, takes a
   checkpoint with `Elzoo.Checkpoint.take/4` and the Writer pid, appends a
   tail, restarts the Writer and shows that it recovers from the checkpoint
   (the recovered replay equals a full replay, and the Store saw a
   `latest_checkpoint` read and a tail read from the checkpoint sequence + 1).
3. **Documents.** `README.md` and `piece.json` state that a Writer uses this
   Piece through the explicit `recover`/`take` functions in its `:checkpoint`
   option, and that `take/4` with a Writer pid needs a Writer started with that
   option (after ELZ-459 a Writer without it
   refuses). Add a `## Changes` entry: the tail read is linear; how to
   configure a Writer for checkpoints from now on.

Files changed in `state/checkpoint`: `lib/elzoo/checkpoint.ex`,
`test/elzoo/checkpoint_test.exs`, `README.md`, `piece.json`. No change to
`take/4`, `recover/5`, the checkpoint format or the retention rule.

Paths: `pieces/state/checkpoint/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- A new test: with a checkpoint at 1,000 and 5,000 more rows, the Writer's
  recovery through `recover/5` equals a full `DurableLog.replay/3` of the
  6,000 rows (model and cursor), and the tail is read in five full pages of
  1,000 and one empty terminating read (6 `read` calls, from 1,001 to 6,001,
  counted through a counting Store), each row once. Existing tests pass
  unchanged.
- The hook scenario of item 2 passes. Negative control, recorded and
  reverted: in the test, supply a `recover` function that returns
  `{:error, :unavailable}`; the Writer refuses to start, which shows that the
  supplied function, not a hidden call, does the recovery.
- Run `mix test pieces/state/checkpoint/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report the
  commands and exit codes. Durable-state Piece: local small gate, full
  independent review, green exact-head hosted `check-piece` and the automated
  review pass (or its authorized replacement) before the merge queue.
