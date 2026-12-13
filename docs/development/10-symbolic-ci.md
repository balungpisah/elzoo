# CI on GitHub-hosted runners

All CI runs on GitHub-hosted `ubuntu-24.04` runners—never self-hosted runners,
because the repository is public. Branch protection on `main` requires both
`check-hosted` and `gleam-hosted` to pass on the pull request head with all
review conversations resolved (`enforce_admins: true`, no force pushes). The head
does not have to be up to date with `main` (`strict: false`): the full suite runs
on every push to `main`, so a conflict between two merged changes shows there.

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
       standalone copied consumers for changed ready Pieces (a prose-only
       change skips its standalone consumer; see below).
     - **Spike only** (`spikes/ash_foundation/**` or `spikes/gleam_ui/**`): runs
       `check-spike` (running `mix elzoo.ash_spike` when Ash changed).
     - **Shared/full PRs** (and every `push` to `main` or `workflow_dispatch`):
       runs the full 5-part suite in parallel:
       - `check-root` (sharded `root-a` tests on PostgreSQL 19 + `pgvector` + MinIO)
       - `check-root-b` (`root-b` tests plus standalone consumers for changed ready Pieces on PRs)
       - `check-aggregate` (sharded aggregate consumers of all ready Pieces + whole-catalogue compile)
       - `check-consumers-db` (per-ID database-backed copied consumers)
       - `check-consumers` (per-ID database-free copied consumers)
   - Every job that builds Elixir sets up Mix through `scripts/ci-mix-setup.sh`:
     `mix deps.get --check-locked` for the root project and for
     `spikes/ash_foundation` fails the job when a `mix.lock` does not match its
     `mix.exs`, before `mix setup` runs. The plain `deps.get` of the `setup`
     alias would otherwise rewrite the lock on the runner and pass.
   - `check-hosted` verifies that every expected job succeeded and no unexpected
     job ran.

2. **`.github/workflows/symbolic-gleam.yml`** (status check: `gleam-hosted`)
   - Builds and checks `spikes/gleam_ui` (pinned OTP, Node, Gleam, Playwright)
     and verifies `manifest.toml` and `package-lock.json` remain unchanged.

## Standalone consumers of changed Pieces

Each changed ready Piece outside the per-ID consumer inventory gets a
standalone copied consumer (`new_piece_consumer:<id>` in
`test/export_test.exs`): `check-piece` runs it through `mix check --piece`,
and `check-root-b` runs it through
`scripts/check-changed-piece-consumers.exs`. Both select from Git
(`Elzoo.CheckSelection.prose_only_piece?/3`) and skip this consumer when the
change of the Piece since the comparison base is prose only:

- every changed or untracked path below `pieces/<id>/` is an in-place
  modification of the regular file `README.md` or `piece.json` (no new,
  deleted or renamed file, symlink or mode change); and
- the `piece.json` of the base and of the working tree both decode to JSON
  objects with `"status": "ready"`, and they are strictly equal (`1` and `1.0`
  differ) without `contract`, `limits`, `grounding` and `operations`; and
- `registry/catalogue.json` of the base and of the working tree each hold
  exactly one row for the Piece, with `"status": "ready"` and the manifest
  `pieces/<id>/piece.json`, and the two rows are strictly equal. A first
  promotion to ready, or a row that adds or changes a key, runs the consumer.

Any Git error, a missing or malformed manifest, or any other difference runs the
consumer. The log prints one `ELZOO OWN CONSUMER SKIPPED: <id> (prose-only: ...)`
line for each skipped Piece. The skip never removes the tests in
`pieces/<id>/test`, the tests of dependants, the root tests or a per-ID consumer
of the inventory. A selection from a path list alone
(`Elzoo.CheckSelection.for_changes/2`) never skips.

Residual risk (Piece-only PRs only; full-suite PRs and post-merge main still run
check-aggregate): a Piece test that branches differently when Elzoo.Registry is
absent, or reads .elzoo/pieces/<id>/{piece.json,README.md} only in an isolated
copied consumer, is not re-executed in new_piece_consumer on prose-only diffs
until post-merge main runs check-aggregate.

## CI safety guards

- `scripts/check-ci-runners.py` verifies both workflows exist with no extra
  workflows, every job uses `runs-on: ubuntu-24.04` with no job `container:`,
  permissions are read-only, no `pull_request_target` or `workflow_run` trigger
  is present, fork PRs are guarded, and every action (`uses:`) is pinned to a
  40-character commit SHA.
- `scripts/check-claims.py` rejects tracked files under `.claims/`.
- `scripts/test-ci-mix-setup.py` verifies that every job with the dependency
  cache sets up Mix only through `scripts/ci-mix-setup.sh`, and that a stale
  root or spike lock stops that script before `mix setup`.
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
