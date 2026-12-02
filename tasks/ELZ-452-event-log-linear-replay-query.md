# ELZ-452 — state/event-log: linear replay, Writer.query/3 and an explicit checkpoint hook

- Dependencies: none

Part 1 of the fix for #1125 (closed by ELZ-455).

## Outcome and scope

Change `pieces/state/event-log/**` under the existing Piece ID
`state/event-log`. Additive only: every existing call, option and message
keeps its behaviour; `Writer.snapshot/1` stays public (it goes non-public in
ELZ-459).

1. **Linear replay (tactical).** `Elzoo.DurableLog.replay/3`
   (`lib/elzoo/durable_log.ex`) evaluates `length(rows)` inside the
   `reduce_while` for every row, so a replay of n rows costs O(n²). Compute
   the last index once before the reduce. `Writer.read_replay/3`
   (`lib/elzoo/durable_log/writer.ex`) accumulates its 1,000-row pages with
   `acc ++ rows`; accumulate without copying the prefix on each page. The
   Memory provider's `read` (`lib/elzoo/durable_log/memory.ex`
   `execute(:read, ...)`) filters every record of every stream for each page;
   read the page by key from `from` up to the head revision instead. Results
   are unchanged.
2. **`Elzoo.DurableLog.Writer.query(writer, fun, timeout \\ 5_000)`.** Runs
   `fun.(model)` inside the Writer and replies with its result only, so a
   caller does not copy the whole replay state. A `fun` that raises, throws or
   exits replies `{:error, :query_failed}` and the Writer keeps running with
   its state unchanged. A `fun` that is not a 1-arity function replies
   `{:error, :invalid_query}`.
3. **Explicit checkpoint hook.** Today the Writer calls `Elzoo.Checkpoint`
   through `apply(:"Elixir.Elzoo.Checkpoint", ...)` in `load/2` (recover) and
   in `handle_call({:checkpoint, ...})` (take), a dependency hidden from
   `piece.json`. The `:checkpoint` option now also accepts the two functions
   explicitly: `%{fold_version: v, decode: d, recover: recover, take: take}`,
   where `recover` has the arity and result of `Elzoo.Checkpoint.recover/5`
   and `take` those of `Elzoo.Checkpoint.take/4` with the tuple form
   `{store, replay, limits}`. With both functions given, the Writer calls only
   them. An option map with only one of `recover`/`take`, or one that is not
   a function of the right arity, stops `init` with `:invalid_checkpoint`.
   The old shape `%{fold_version: v, decode: d}` and a Writer started without
   `:checkpoint` keep today's path until ELZ-459.
4. **Documents.** `README.md` and `piece.json` (`contract`, `limits`,
   `grounding`) describe the query, the hook and the linear replay cost. Add a
   `## Changes` entry: additive, nothing to move.

Files changed in `state/event-log`: `lib/elzoo/durable_log.ex`,
`lib/elzoo/durable_log/writer.ex`, `lib/elzoo/durable_log/memory.ex`,
`test/elzoo/durable_log_test.exs`, `test/elzoo/durable_log_writer_test.exs`,
`test/elzoo/durable_log_memory_test.exs`, `README.md`, `piece.json`. No
change to the Store `retain` rule or to `state/checkpoint`.

Paths: `pieces/state/event-log/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- Regression (issue #1125): a test counts the process reductions of
  `DurableLog.replay/3` over 4,000 and over 16,000 valid rows (four times the
  rows) and asserts that the second count is less than 7 times the first.
  Linear work gives about 4x plus the sort's log factor; the base commit's
  per-row `length(rows)` gives about 16x for four times the rows (measured
  locally: 18,221,987 against 1,563,643 reductions, 11.7x), so the test fails
  on the base and passes after the fix. Reductions are deterministic, unlike
  wall time on hosted runners, so no wall-clock variant is kept.
- Replay results are unchanged: the existing replay, Writer and conformance
  tests pass unchanged.
- `Writer.query/3`: returns `fun.(model)`; a raising, throwing and exiting
  `fun` each return `{:error, :query_failed}` and a later `append/4` and
  `query/3` still work; a non-function returns `{:error, :invalid_query}`.
- Hook: a Writer started with `recover` and `take` functions that record their
  calls recovers through `recover` and checkpoints through `take`
  (`Elzoo.Checkpoint.take/4` with the Writer pid), with no call into
  `Elzoo.Checkpoint` other than the supplied functions; a map with one
  function, or a function of the wrong arity, stops with
  `:invalid_checkpoint`; the old two-key shape still recovers and
  checkpoints as before.
- Memory `read`: rows and heads equal the old results for multi-stream data,
  staged tails and pruned streams (existing conformance suite).
- Negative controls, recorded and reverted: restore `length(rows)` inside the
  reduce (the regression test fails); make `query/3` let a raise crash the
  Writer (the query test fails).
- Run `mix test pieces/state/event-log/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report the
  commands and exit codes. Durable-state Piece: local small gate, full
  independent review, green exact-head hosted `check-piece` and the automated
  review pass (or its authorized replacement) before the merge queue.
