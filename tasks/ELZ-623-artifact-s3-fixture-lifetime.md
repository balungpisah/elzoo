# ELZ-623 — state/artifact: keep the loopback object-store fixture available for its owner

- Dependencies: none

## Outcome

The PostgreSQL index-page test materializes objects through the artifact Piece's loopback S3 fixture. The fixture closes its listening socket after thirty seconds without a new connection. Its owner can still be running SQL and subsequently needs to write more objects.

Keep the fixture available across idle intervals while its owner is alive. End the listener when the fixture ends, including during teardown after a failed test. Keep individual connection and request handling bounded.

## Acceptance

- Show that the original listener can stop accepting connections while its owner remains alive. Exercise a successful signed object operation after the same idle interval with the repaired fixture.
- Verify that stopping the fixture releases its listener. Keep separate fixture instances independent.
- Exercise the existing 100-row and 5,000-row PostgreSQL scenarios and retain their index-path, page, and read-count assertions. Keep production object-store behavior and the single attempt for each materialized object.
- Verify the selected Piece and its copied consumer. Record the commands and results in the pull request.

## Paths and outputs

The permitted implementation paths are `pieces/state/artifact/test/support/artifact_test_helper.exs`, `pieces/state/artifact/test/elzoo/artifact_test.exs`, and `pieces/state/artifact/test/elzoo/artifact_postgres_test.exs`. All three are existing test files exported by the ready `state/artifact` Piece. This repair has no output Piece ID.
