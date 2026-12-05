# ELZ-569 — the exact-head hosted check is the required gate

- Dependencies: none

## Contract and scope

Make the exact-head hosted check the required gate for every change, including the check on a queue-made head. A local small, affected or full gate is optional early feedback: its absence, a host-limited run or the absence of a recorded local result does not block ready or merge, including when an older task or plan asks for the local gate or its record. Keep task-specific scenarios and evidence, independent review, current-base and queue requirements. Update the workflow rules, pull request template and development guidance to remove competing live instructions.

Preserve the local gate's relevant coverage in hosted checks. Check the pull request comparison for whitespace errors. For a full hosted pull request or queue-dispatched run, run the standalone copied-consumer tests selected for changed ready Pieces outside the fixed consumer inventory, including a change that also touches shared paths. Keep required hosted job names stable. The queue dispatches the current base and exact head, verifies the successful comparison step and its single range record on both pull request and dispatch evidence, and requires fresh evidence if main moves. The post-merge skip decision may reuse range-aware evidence only when its successful comparison and single range record match the merge parents; preserve legacy handling for older heads.

Paths: `AGENTS.md`, `.github/pull_request_template.md`, `.github/workflows/symbolic-check.yml`, `docs/choices.md`, `docs/development/01-workflow.md`, `docs/development/06-toolchain.md`, `docs/development/10-symbolic-ci.md`, `docs/development/11-coordination-rules.md`, `docs/development/12-change-class-flow.md`, `scripts/check-changed-piece-consumers.exs`, `scripts/check-ci-runners.py`, `scripts/ci-pr-range.py`, `scripts/ci-skip-decision.py`, `scripts/merge-queue.py`, `scripts/test-ci-pr-range.py`, `scripts/test-ci-runners.py`, `scripts/test-ci-skip.py` and `scripts/test-merge-queue.py`. No Piece Contract or output Piece ID changes.

## Scenarios and acceptance

1. Rules and template say the exact-head hosted check is required and a local gate and its reporting are optional; old task and plan instructions do not restore that requirement. The hosted check and queue retain their existing review and current-base protections.
2. For pull request and dispatch runs, the hosted comparison uses the exact head and current base. A whitespace defect fails the check. A mixed Piece and shared-path change selects each changed ready Piece outside the fixed inventory for its own copied consumer. A failed selected consumer fails the hosted job. The workflow guard refuses removal of either dispatch check.
3. Negative controls: refuse missing, malformed, wrong-head or non-ancestor dispatch inputs and whitespace defects; refuse a dispatched run reporting the wrong base or head and duplicate range records. After main moves to another ancestor of the same head, reject the stale pull request range and require fresh evidence. For post-merge skip, wrong, missing or duplicate range records and a skipped comparison step force the full check; matching pull request and dispatch records remain eligible, and legacy heads keep their existing behavior.
4. Pass the range, CI runner, queue and push-skip script tests, roadmap, claims and diff checks. Require a full hosted check on the exact head, independent review and the merge queue.
