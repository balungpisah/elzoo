# ELZ-458 — root tests: move the durable-state test and the consumer runtime script off Writer.snapshot/1 and onto the explicit checkpoint hook

- Dependencies: ELZ-452

Part of the fix for #1125 (closed by ELZ-455).

## Outcome and scope

A change of two shared paths, `test/durable_state_test.exs` and
`test/support/cure_consumer_case_test_helper.exs`.
ELZ-459 makes `Writer.snapshot/1` non-public,
refuses the old two-key `:checkpoint` option with `:invalid_checkpoint`, and
answers `Elzoo.Checkpoint.take/4` on a Writer started without `:checkpoint`
with `{:rejected, :checkpoint_not_configured}`. Both files depend on the
behaviour that goes away; ELZ-452 already accepts the
four-key option that replaces it.

1. `test/durable_state_test.exs`:
   - It calls `Elzoo.DurableLog.Writer.snapshot/1` (eight times) to compare a
     Writer's replay state before and after a restart or reconciliation. Read
     the same state with `:sys.get_state(writer).replay` (test-only access to
     the Writer's state) through one local helper. The assertions and their
     values do not change.
   - `start_writer/2` starts the Writer with `checkpoint: %{fold_version: 1,
     decode: &decode/1}`. Add `recover: &Elzoo.Checkpoint.recover/5` and
     `take: &Elzoo.Checkpoint.take/4` to that map. The test's
     `Checkpoint.take/4` calls with the Writer pid keep their results.
2. `test/support/cure_consumer_case_test_helper.exs`, the runtime script that
   a copied durable-state consumer runs (the block guarded by
   `:code.which(Elzoo.DurableLog.Memory)`): it starts a Writer without
   `:checkpoint` and, when `Elzoo.Checkpoint` is present, calls
   `Elzoo.Checkpoint.take(writer, "consumer", 1, &Integer.to_string/1)` and
   matches `{:committed, 1}`. When `Elzoo.Checkpoint` is present, start that
   Writer with `checkpoint: %{fold_version: 1, decode: fn bytes -> {:ok,
   String.to_integer(bytes)} end, recover: Function.capture(Elzoo.Checkpoint,
   :recover, 5), take: Function.capture(Elzoo.Checkpoint, :take, 4)}`
   (`Function.capture/3`, so a consumer without `state/checkpoint` does not
   reference the module); without it, start the Writer as today. Every other
   line of the script stays.

Paths: `test/durable_state_test.exs` and
`test/support/cure_consumer_case_test_helper.exs` only. No Piece, index or
generated file changes. New external dependencies: none.

## Acceptance

- `rg 'Writer\.snapshot' test/` finds nothing.
- `rg 'checkpoint: %\{fold_version: 1, decode: &decode/1\}' test/` finds
  nothing: no root test starts a Writer with the two-key option.
- `mix test test/durable_state_test.exs` passes with the same assertions.
- The copied consumers whose closure holds `state/event-log` and
  `state/checkpoint` (the per-ID consumers of `state/event-log`,
  `state/checkpoint` and `state/outbox`) pass: run `mix test
  test/consumer_group_a_test.exs test/consumer_group_b_test.exs
  test/consumer_group_c_test.exs --only consumer_id:state/event-log --only
  consumer_id:state/checkpoint --only consumer_id:state/outbox` with a
  disposable database, and record the exit code.
- Negative controls, recorded and reverted: change one compared value in the
  durable-state helper's result (the test fails); in the consumer script,
  drop the `recover:`/`take:` keys and make the Writer's checkpoint path
  refuse an option without them (a temporary edit of `writer.ex`), so the
  `state/checkpoint` consumer fails.
- Shared executable path: run `mix check --affected origin/main` (one database
  slot) and `git diff --check`; report the commands and exit codes. One light
  independent review (test-only); full hosted check on the exact head and the
  automated review pass (or its authorized replacement) before the merge
  queue.
