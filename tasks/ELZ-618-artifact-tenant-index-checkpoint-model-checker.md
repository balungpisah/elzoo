# ELZ-618 — state/artifact: check tenant index checkpoint publication and repair

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Publish this task separately before merging the test-only implementation in #1590. Publication owns this task file, its job row and generated plan views. Use the listed `pieces/state/artifact/test/elzoo/artifact_test.exs`, `pieces/state/artifact/test/elzoo/artifact_postgres_test.exs` and `pieces/state/artifact/test/support/artifact_test_helper.exs`. Check seeded tenant list reads, the coupled membership and position trees, compaction and recovery across reopen. Preserve the caller's existing public result and the recorded order of first-seen IDs.

## Scenarios

Track both root families, their published sequences, append tail, first-seen positions and retained prefix. Open persisted roots and check their values against an independent history. Exercise a bare stream, first anchor, incremental update and compacted index with a later duplicate and a new ID. Cover pages inside a seed and across its edge. Verify that the durable position tree never depends on an unavailable membership publication. Terminate a caller between the two publications, inspect both physical roots, retry and compare the resulting public pages.

Probe an unreadable or inconsistent membership path and a usable position tree. Preserve the bounded contract for full-position reconstruction, including the first child beyond its budget, the typed error and the behavior of a later retry through a healthy binding. Specify the exact representation of a fault (physical row, missing write, intercepted read or decoded damage) for each schedule. Sample retention, append a new row before retention and verify the written floor, surviving tail, both trees and public page. Explicitly identify any layout, interleaving and fault domains covered only by existing examples.

## Negative controls

Publish a position root when its membership write failed, move an ID already in the seed to a later tail position, miss an ID on a boundary-crossing page, use contradictory membership evidence without checking the position tree, and allow a full-position repair to exceed its documented child-read limit. Demonstrate each on an independently reproducible, deletion-minimal trace. Check actual read counts or durable state for mutations involving a budget or publication order.

## Acceptance

Declare finite histories, commanded read/write schedules and resources for each run before execution. Run normal and two complete bounded hardening rounds on the real adapters with deterministic seeds. Record exact mutation patches, executable replays, runtime added to the exact-head hosted check and independent review. Report any production defect under its own task and PR.
