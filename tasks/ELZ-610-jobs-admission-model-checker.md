# ELZ-610 — integration/jobs: check persisted job identity and admission histories

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR flow. Publication owns this task file, its job row and generated plan views. Add the checker to the existing listed `pieces/integration/jobs/test/elzoo/jobs_test.exs`. Use the Piece's disposable PostgreSQL schema, its pinned Oban implementation and public job operations. Model the database-visible admission, lookup and cancellation of logical jobs. Runner registration and relay dispatch have separate lifecycles.

## Scenarios

Exercise two queues and two job keys, duplicate admission in an active or terminal state, cancellation and reads. Observe from a separate connection while an inserter holds its transaction open, then commit or roll it back and retry. Check both caller orderings and what survives if the holder exits. A retry must never claim a persistent job ID. After a committed enqueue, its ID must identify the expected database row. Every completed step checks the complete set of fixture rows independently and the corresponding public queries. Keyed operations must distinguish queue, worker and job key. Confirm stable ordering for multiple physical jobs for a logical key, including rows seeded without Oban uniqueness; a single-state query in that case may return any matching row. Keep foreign records visible by ID and unchanged by another job's cancellation.

## Negative controls

In isolated copies, let a held unique lock report success without an ID, permit another enqueue after cancellation by omitting terminal jobs from uniqueness, drop worker scoping from keyed queries, reverse the order of rows returned by the public history lookup, and accidentally return the addressed job's state for a different ID. Demonstrate a distinct failed invariant or reproducible trace for each production mutation.

## Acceptance

Report the command alphabet, finite exhaustive depth, deterministic histories, interleavings on real independent insert transactions, two predeclared full-budget soak rounds and normal hosted runtime. Print a seed, the violated invariant and a runnable deletion-minimal trace. Database setup, interrupted transactions and failed trials must leave clean replays. Record bounds on provider scheduling, database faults and worker execution. Give any production failure its own issue and task.
