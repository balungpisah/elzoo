# ELZ-621 — assembly/run-engine: exercise prefix replay across an idle Unit replacement

- Dependencies: none

## Outcome

The 50- and 200-slot cases compare a live engine with cold readers. Only the 200-slot case then appends an external owner view. Reading its settled journal can outlast the directory's idle interval. The fixture expects `DynamicUnits.find/2` to return a PID, but the observational lookup returns `:not_found` after the Unit sleeps.

Update the existing exported prefix-reader test so its deliberate Unit replacement also works after an ordinary idle sleep. Before the external append, acquire a live generation with `DynamicUnits.start/2`, stop it successfully, start a distinct replacement and submit the existing owner-view record through that replacement.

## Acceptance

- Exercise the replacement boundary with a live Unit and with a previously idle Unit on disposable PostgreSQL. Demonstrate the earlier failure for the idle case and the successful replacement after the repair.
- Retain the 50- and 200-slot decode budgets, equality of live and cold result and transcript, attested suffix advancement and fresh-engine startup replay checks.
- Run the affected test, the selected Piece check and its exported consumer check. Record the commands and results in the pull request.

## Paths and outputs

The implementation path is `pieces/assembly/run-engine/test/elzoo/run_engine_prefix_reader_test.exs`. This is a test-only repair to the ready `assembly/run-engine` Piece. It has no output Piece ID.
