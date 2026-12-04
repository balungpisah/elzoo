# ELZ-567 — Wave 4 preserves the native-input block reason while fencing its children

- Dependencies: ELZ-566

Closes #1409.

## Contract and scope

Repair the Wave 4 channel example's non-reply profile. When the native-input append reports uncertainty in that profile, the channel returns `{:unknown, :native_input}` and later advances remain `{:blocked, :native_input}` until safe reopen. An exit from an owned native child during containment of that same uncertainty still runs the existing fence and records its outcome. The exit must preserve the native-input block reason. A child failure with no native-input fence still reports `{:blocked, :native_child_exit}` on that path. Keep the existing safe reopen and original-ID confirmation rules. Reply profiles retain their existing reconciliation through `reconcile_v2_native_uncertainty/1`. No ready Piece Contract or index changes.

Paths: `examples/support/wave4_channel.ex` and `test/wave4_channel_test.exs`. ELZ-566 edits the same reply-loss test.

## Observed ordering

On `0a32c72e`, the two focused cases ran with seed 0 on disposable PostgreSQL 19, with four CPU-bound processes sharing the four BEAM scheduler CPUs. With temporary traces for fence attempts and their resulting state, the paused-writer case failed on iteration 8 (exit 2). The trace shows:

1. `native_input_unknown/2` began fencing after `:storage_unknown`. The fence stopped the engine and the Unit stop returned `{:error, :busy}`. The host recorded `{:native_input, :fencing}`, kept the child references and returned `{:unknown, :native_input}`.
2. About 2.7 ms after the first fence returned, `contain_native_exit/4` consumed the normal `:DOWN` for the same engine. Its retry returned `:ok`, cleared the child references and replaced the poison with `{:native_child_exit, :engine}`.
3. The next advance reported `{:blocked, :native_child_exit}`. The independently paused PostgreSQL writer was alive, and the journal snapshot still matched the one before the append.

The runtime drops the native-input fence reason when it handles a child exit from its own cleanup. This is a Wave 4 example runtime defect in the reported reason. The loaded reproduction still blocked progress. The source of the directory's transient `:busy` was outside the trace.

The reply-loss case passed the loaded run. A separate controlled run reproduced the overwrite in both cases (two block-reason assertion failures, exit 2). Suspend the real AsyncWork child before injecting the append fault and resume it immediately after the unknown reply. The first fence stops the engine and reaches the existing five-second AsyncWork stop timeout. The queued normal engine `:DOWN` then retries cleanup successfully and overwrites the stored native-input reason before the next advance. In the paused case the observed writer was still alive and the journal snapshot was unchanged at the wrong reply. In the reply-loss case the append had changed the journal. The controlled suspension supplies a different first-fence error and tests the same overwrite with the real callbacks and Store.

## Scenarios and acceptance

1. Exercise both append faults against disposable PostgreSQL in the non-reply profile. Use bounded tracing or synchronization to observe the initial reply `{:unknown, :native_input}`, the callback's input state with `{:native_input, :fencing}` and the retained child identities, and the real owned-child exit that triggers `contain_native_exit/4`. Assert each public advance reply after the synchronous callback returns.
   - **Retry succeeds.** In each append case, suspend AsyncWork for the first fence, then resume it after the unknown reply. Observe the exit-triggered retry returning `:ok`. Assert that the callback has cleared the engine, AsyncWork and evidence-writer PID and monitor fields, that the directory no longer resolves the Unit, and that the next advance returns `{:blocked, :native_input}`.
   - **Retry fails, then cleanup succeeds.** In a separate run of a named append case, hold AsyncWork through the next fence attempt so the exit-triggered retry itself returns `{:error, :stop_failed}`. Observe that return before releasing the barrier. Check that the callback retains the tracked PID and monitor fields and that the next advance returns `{:blocked, :native_input}`. Release AsyncWork and observe a subsequent real owned-child exit and successful fence. If needed, stop a remaining tracked child to drive that callback. Check that successful cleanup clears the tracked fields and the directory entry, and that the next advance still returns `{:blocked, :native_input}`.
   - Release held processes and disable tracing on failure. Exercise a child exit outside native-input containment and check that the non-reply profile still reports `{:blocked, :native_child_exit}`.
2. In the reply-loss case the first journal change remains committed, and the original ID is confirmed on safe reopen with no repeated application or extra work. Keep final acknowledgement. In the paused case the PostgreSQL writer remains alive and its append remains unresolved until release, the committed write is recognized by original ID, and the existing work occurs only once. Keep the exact block-reason assertions.
3. Negative controls: temporarily restore the old child-exit overwrite in the successful-retry branch and run both success cases. Separately restore only the overwrite in the failed-retry branch and run the forced-failure case. Each control must reach its intended retry outcome and fail at the corresponding block-reason assertion with `{:blocked, :native_child_exit}`. Record the traces, failing commands and exit codes and revert both edits.
4. Repeat the focused tests in one `--repeat-until-failure` launch. Run `mix test test/wave4_channel_test.exs`, `mix check --affected origin/main` and `git diff --check`. Require the full hosted check at the exact head and section 6 full review of fencing and durable uncertainty.
