# CI on GitHub-hosted runners

All CI runs on GitHub-hosted `ubuntu-24.04` runners—never self-hosted runners,
because the repository is public. Branch protection on `main` requires both
`check-hosted` and `gleam-hosted` to pass on an up-to-date head with all review
conversations resolved (`enforce_admins: true`, no force pushes).

## Workflows

1. **`.github/workflows/symbolic-check.yml`** (aggregating status check: `check-hosted`)
   - Triggers: `push` to `main`, `pull_request`, and manual `workflow_dispatch`.
   - Fork pull requests are refused before running untrusted code.
   - `check-plan` runs lightweight guards (`scripts/check-claims.py`,
     `scripts/check-ci-runners.py`, Python script unit tests, PR whitespace check
     via `scripts/ci-pr-range.py`), computes shard matrices via
     `scripts/aggregate-shards.py`, and classifies the PR via
     `scripts/ci-change-class.py`.
   - **Routing on `pull_request`:**
     - **Docs only** (`docs/**`, `tasks/**`, `README.md`, `GOAL.md`, `PLAN.md`,
       `AGENTS.md`, `CLAUDE.md`—excluding `docs/consuming.md`, which
       `Elzoo.Export` reads—or strictly planned-only catalogue additions): skips
       Elixir/OTP jobs (~1 min).
     - **Piece only** (`pieces/<family>/<name>/**` plus index/doc files): runs
       `check-piece` (`mix check --piece HEAD^1`), which covers formatting,
       compilation, ledger/registry/closure checks, classifier guard, tests of
       changed and dependent Pieces, ordinary root tests, and per-ID or
       standalone copied consumers for changed ready Pieces.
     - **Spike only** (`spikes/ash_foundation/**` or `spikes/gleam_ui/**`): runs
       `check-spike` (running `mix elzoo.ash_spike` when Ash changed).
     - **Shared/full PRs** (and every `push` to `main` or `workflow_dispatch`):
       runs the full 5-part suite in parallel:
       - `check-root` (sharded `root-a` tests on PostgreSQL 19 + `pgvector` + MinIO)
       - `check-root-b` (`root-b` tests plus standalone consumers for changed ready Pieces on PRs)
       - `check-aggregate` (sharded aggregate consumers of all ready Pieces + whole-catalogue compile)
       - `check-consumers-db` (per-ID database-backed copied consumers)
       - `check-consumers` (per-ID database-free copied consumers)
   - `check-hosted` verifies that every expected job succeeded and no unexpected
     job ran.

2. **`.github/workflows/symbolic-gleam.yml`** (status check: `gleam-hosted`)
   - Builds and checks `spikes/gleam_ui` (pinned OTP, Node, Gleam, Playwright)
     and verifies `manifest.toml` and `package-lock.json` remain unchanged.

## CI safety guards

- `scripts/check-ci-runners.py` verifies both workflows exist with no extra
  workflows, every job uses `runs-on: ubuntu-24.04` with no job `container:`,
  permissions are read-only, no `pull_request_target` or `workflow_run` trigger
  is present, fork PRs are guarded, and every action (`uses:`) is pinned to a
  40-character commit SHA.
- `scripts/check-claims.py` rejects tracked files under `.claims/`.
- `scripts/test-ci-change-class.py` scans source files to ensure no executable
  code or test silently reads a file in the docs-only allowlist.

## Sharding constants

Aggregate and `root-a` shard sizing is configured in
`test/support/aggregate_shards.json` and shared between
`Elzoo.CheckSelection` and `scripts/aggregate-shards.py` (verified in
`test/check_selection_test.exs`).

## Handling transient CI flakes

If a hosted job fails on an unrelated transient issue, rerun the full workflow
on the same head (`gh run rerun <run-id> -R balungpisah/elzoo`) and open or
update an issue tracking the flake. A second failure of the same test should be
treated as a real defect.
