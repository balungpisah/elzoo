# ELZ-560 — assembly/run-engine exercises committed-input eviction with a small real FIFO

- Dependencies: ELZ-504, ELZ-505

Closes #1343.

## Contract and scope

Test-only repair of the ready Piece. At `0a32c72e`, "live caller timeout reuses committed bytes, and eviction never repeats a logical invocation" commits 1,025 extra inputs through the real PostgreSQL Store to evict one ID from the fixture's 1,024-entry DurableUnit FIFO. Use an opt-in small fixture retention for this test, for example eight entries. Keep the fixture default at 1,024 and use the same retention for any result reader built by the fixture. Size the eviction inputs from the selected retention and keep the existing test timeout.

Paths: `pieces/assembly/run-engine/test/elzoo/run_engine_test.exs` and `pieces/assembly/run-engine/test/support/run_engine_test_helper.exs`. Runtime, Piece Contract and index rows are unchanged. RunEngine lane order is ELZ-504, ELZ-505, this task, then ELZ-565.

## Scenarios and acceptance

1. Use the real Store and keep the gate barrier, caller timeout, committed original input and pre-eviction duplicate. Assert that the original input ID has left the live Unit's completed-input FIFO before resubmitting it, for example by inspecting the Unit state via `:sys.get_state/1` in the test. Keep the post-eviction `{:ok, :applied}`, unchanged request count and waiting slot, and absence of another gate invocation.
2. Negative control: temporarily reduce the loop to a count that leaves the original ID in the FIFO. The focused test fails at the explicit FIFO assertion with the original ID still retained. Record the failure and revert the edit.
3. Report the new count of extra commits and the isolated test duration. Repeat the focused case in a single `--repeat-until-failure` launch. Run `mix test pieces/assembly/run-engine/test` and `git diff --check`. Use the section 5 small gate, exact-head `check-piece` and section 6 review covering committed identity and concurrency.
