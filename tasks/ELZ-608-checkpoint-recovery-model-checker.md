# ELZ-608 — state/checkpoint: check checkpoint selection and recovery histories

- Dependencies: none

Part of #1560. Keep the map issue open.

## Contract and scope

Use the coordinator test-only one-PR path. The only implementation path is the listed `pieces/state/checkpoint/test/elzoo/checkpoint_test.exs`. Publication includes the task file, its job row and generated plan views. Exercise Checkpoint.take and Checkpoint.recover over Memory via the existing listed checkpoint test file and its counting Store. Compare with an independent fold, cursor and per-sequence identity map. Retain full expected logical history separately from the rows physically retained by the Store. Keep data and process state fresh on every replay.

## Scenarios

Drive append, snapshot with either fold version, reply loss, retain through a chosen anchor, selectively rejected decoding, damaged checkpoint, replacement, and recover. Keep terminal corruption and truncation distinct from gap-only diagnostics. Once a terminal checkpoint is accepted the model and cursor stay terminal even if additional rows exist. Check recovery reads at the Store boundary, including descending fallback at exactly low-water and bounds on rejected seed selection. Confirm stable histories against the independently folded whole stream. For interleavings, explicitly specify when the sampled head, the newest checkpoint, the tail read and retention occur and compare against only the client observation contract. Ensure an empty stream, pruned prefix, zero-length tail and post-checkpoint append have separate witnesses. Include a directed full-page boundary once. Observe zero mutating Store calls during every recovery. Preserve the caller’s fold and output contract.

## Negative controls

Accept a checkpoint above the sampled head. Drop per-sequence witnesses when resuming. Skip an otherwise eligible checkpoint exactly at low-water. Turn a pruned prefix with no valid anchor into a healthy empty stream. Resume folding over terminal damage. Exercise each mutated production path and require the intended invariant to fail.

## Acceptance

Name the finite enumerated domain, report normal and seeded longer histories and hosted wall time. Shrink to a deletion-minimal same-invariant failure and print an executable replay. Prove each seeded mutation fails the new checker. Budget two consecutive hardening rounds before they start. Report real defects separately through the full repair workflow.
