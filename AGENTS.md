# AGENTS.md

Elzoo is a catalogue of reusable Cure/Elixir Pieces. A developer copies a Piece
into an application and owns the copy. This file is the workflow for all
contributors and agents.

    branch -> build & test -> pull request -> hosted CI -> one review -> merge

## 1. Read first

1. This file.
2. [CONTEXT.md](CONTEXT.md): the vocabulary.
3. The GitHub issue or request describing the task.
4. `piece.json` and `README.md` of each Piece the change touches.

Open these only when your change touches their subject:

| Subject | Document |
| --- | --- |
| Proof, test and evidence wording | [claims and evidence](docs/development/03-claims-and-evidence.md) |
| Ports, Envelopes, delivery semantics | [architecture](docs/architecture.md) |
| Telemetry, Config and Control declarations | [operational contracts](docs/operational-contracts.md) |
| Copied source, namespaces, receipts | [consuming](docs/consuming.md) |
| A new capability, or a split of one | [capability model](docs/capability-model.md) |
| Cure language traps | [Cure notes](docs/cure-notes.md) |
| A fork of a library | [upstream and forks](docs/development/08-upstream-and-forks.md) |
| Local test services (PostgreSQL / MinIO) | [local verification](docs/development/01-workflow.md) and `.agents/setup` |
| Hosted CI workflows and guards | [CI guide](docs/development/10-symbolic-ci.md) |

Do not read `PLAN.md`, `GATES.md`, `gates/`, `docs/work/`, or the frozen
historical planning files (`docs/plans/release-plan.json`, `views.md`,
`dependencies.mmd`, `tasks/`). GitHub issues and pull requests are the live
tracking system; `registry/catalogue.json`, per-Piece `piece.json`, and
`LEDGER.md` are the live catalogue index.

## 2. Branches, scope and Git hygiene

- **One focused PR per task.** Use any clear branch name (for example
  `fix/<slug>`, `feat/<slug>`, `piece/<name>`, or `task/ELZ-###`). No separate
  "publish first" PR is required for bug fixes, test updates, refactors, or
  documentation changes. Open an upfront design/proposal issue or PR only when
  introducing a new Piece ID or making a breaking public Contract change.
- **Disjoint work.** Keep root dependency or toolchain pin changes (`mix.exs`,
  `mix.lock`, `.tool-versions`) and shared infrastructure changes separate from
  unrelated Piece changes.
- **Git rules.** Never commit directly to `main`. Do not force-push shared or
  reviewed history (an author may clean up unpublished local commits before
  sharing). Merge `origin/main` into your branch only to resolve a conflict or
  to build on a change from `main`. Delete
  merged branches and remove temporary worktrees after merge. If a write is
  refused for permissions, branch protection, or policy, stop and report the
  refusal—never bypass it with another identity, token, endpoint, or merge
  method.
- **Never commit `.claims/` files** (CI rejects them). Never add a self-hosted
  runner or change `runs-on` away from GitHub-hosted `ubuntu-24.04`: the
  repository is public.

## 3. Build standards

- **Do not weaken a Contract or test to get green.** Test named Contract
  boundaries adversarially; use temporary negative controls to verify tests fail
  on broken behavior, then revert the temporary edit before committing. Repeat
  flaky-prone tests in one launch (`mix test <path> --repeat-until-failure <n>`).
- **Architecture split.** Cure owns new pure decisions when it fits. Elixir/OTP
  and maintained libraries own runtime and integration work. A pure Operator
  does no I/O; effects go through Adapters with declared Needs.
- **Reuse first.** Use upstream releases and ordinary `Enum`/`Stream` first.
  Build only what the task needs—no speculative layers, wrappers, or
  placeholders.
- **Piece layout.** `pieces/<family>/<name>/` holds `lib/`, `cure/`, `test/`,
  `examples/`, `README.md`, and `piece.json`. `piece.json` owns the source
  list, dependencies, claim groundings, and Telemetry/Config/Control
  declarations.
- **Catalogue index.** When adding a Piece or changing its status/manifest in
  `registry/catalogue.json`, regenerate `LEDGER.md` with `mix elzoo.ledger`. Do
  not hand-edit `LEDGER.md`.
- **Piece IDs and breaking changes.** A Piece ID names one capability and stays
  stable across improvements and fixes. A breaking change (refusing previously
  accepted input, changing an output, stored format, delivery/failure guarantee,
  or adding a required Need) keeps the same ID and adds a dated entry to the
  `## Changes` section of the Piece's `README.md` describing what breaks and how
  to migrate. A new Piece ID is only for a new capability or split
  ([capability model](docs/capability-model.md#admission-and-splitting-rules)).
- **Public repository hygiene.** Keep authored repository content, examples,
  commit prose, and issue/PR prose roles-only: include no personal names,
  hostnames, addresses, local filesystem paths, database names, credentials, or
  session links. Standard Git author/committer/co-author metadata and automatic
  tool trailers (such as `Amp-Thread-ID`) are allowed, but do not copy session
  IDs into prose or files.

## 4. Checks and evidence

Hosted CI on GitHub (`check-hosted` and `gleam-hosted`) is the required merge
gate. `scripts/ci-change-class.py` routes each PR automatically:

- **Docs only** (`docs/**` excluding `docs/consuming.md`, `tasks/**`,
  `README.md`, `GOAL.md`, `PLAN.md`, `AGENTS.md`, `CLAUDE.md`, or strictly
  planned-only catalogue additions): fast docs check (~1 minute).
- **Piece only** (`pieces/<family>/<name>/**`, `registry/catalogue.json`,
  `LEDGER.md`, and docs): `check-piece` small gate on the PR; the full 5-part
  suite runs on `main` after merge.
- **Spike only** (`spikes/ash_foundation/**` or `spikes/gleam_ui/**`):
  `check-spike` (plus `gleam-hosted` for Gleam); full suite runs on `main`
  after merge.
- **Everything else** (shared `lib/`, root `test/`, `scripts/`, `.github/`,
  `mix.exs`, `mix.lock`, `config/`, `docs/consuming.md`): full 5-part hosted
  suite.

Local checks (`mix test pieces/<family>/<name>/test`,
`mix check --piece "$(git merge-base origin/main HEAD)"`,
`mix check --affected origin/main`, `mix check`) are recommended for fast
feedback and optional for merge. When running locally, isolate databases per
worktree via `ELZOO_TEST_DATABASE_URL` or `scripts/worker-services.py`
([local verification](docs/development/01-workflow.md)).

Use `.github/pull_request_template.md` (`## Change`, `## Grounding`,
`## Verification`) for PR descriptions. Keep the five grounding kinds distinct
in code, manifests, and PR prose: **proof**, **type check**, **test**,
**monitor**, and **upstream contract**. A test is not a proof; state what ran,
what passed, and any known limits.

## 5. Review and merge

- **Independent review.** Every PR that changes executable code, tests, a Piece
  Contract, security boundaries, `registry/catalogue.json`, or CI workflows gets
  one independent review before merge (a separate session—and another model
  family when available—given the issue/requirements and the diff, not a
  summary). Straightforward documentation PRs that change no Contract or
  security rule need none.
- **Review record and batch fixes.** Post the review as a concise PR comment
  naming the reviewed commit or range, findings split into `BLOCKER` (wrong
  behavior, broken Contract, security gap, or ungrounded claim) and `NOTE`,
  checks run, and a clear verdict (`no blocker open` or `blockers open`).
  Address blockers in one batch and re-review only the changed commits.
- **Automated reviewers (advisory).** If an automated review bot posts threads
  on a PR, address and resolve them before merge, but do not block merges
  waiting on an absent or silent bot and do not create post-merge replay
  branches.
- **Merge via GitHub.** Branch protection on `main` enforces the merge rules
  server-side (`check-hosted` and `gleam-hosted` green on the pull request head,
  all review conversations resolved, no force pushes, enforced for admins). Once
  review is clean and checks are green, merge with `gh pr merge <PR> --merge`
  (or the GitHub UI).

## Optional JejakNalar method

When explicitly requested, authorized contributors can load the private
`jejak-nalar` skill at tag `v0.1.0`. Obtain the approved Git URL from the
maintainer, clone that tag into a private directory outside this checkout,
and ask the agent to read its `SKILL.md`. For example, with the URL provided
through `JEJAK_NALAR_REPO`, run this in a separate private workspace.

```sh
git clone --branch v0.1.0 --depth 1 "$JEJAK_NALAR_REPO" jejak-nalar
```

Keep the skill, access details and private examples out of this public
repository. If unavailable, follow the ordinary project workflow above.
All existing contribution, evidence and review requirements still apply.
