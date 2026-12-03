# ELZ-495 — CI: a fork pull request fails the required checks, and only the queue identity merges into main

- Dependencies: ELZ-463, ELZ-469, ELZ-542, ELZ-544

Closes #1115.

Owner decision (2026-12-02): `main` is locked to the merge-queue identity,
with the rules enforced on administrators. The settings step of part 2 is
that decision; it is not open.

ELZ-463 and ELZ-469 also edit `AGENTS.md`, and ELZ-463 also edits
`docs/development/10-symbolic-ci.md`, so this task merges after both.
ELZ-542 also edits `.github/workflows/symbolic-check.yml`,
`scripts/check-ci-runners.py`, `scripts/test-ci-runners.py`, `scripts/merge-queue.py`,
`scripts/test-merge-queue.py`, `docs/development/10-symbolic-ci.md` and
`docs/development/13-coordinator.md`, so this task merges after it too.
`scripts/check-ci-runners.py` then pins `check-aggregate` as a matrix job; the refusal step of item 1 is unaffected by it.
ELZ-544 also edits `.github/workflows/symbolic-check.yml` (two plan-job steps), `scripts/check-ci-runners.py`,
`scripts/test-ci-runners.py`, `scripts/merge-queue.py`, `scripts/test-merge-queue.py`, `AGENTS.md`,
`docs/development/13-coordinator.md` and `docs/development/10-symbolic-ci.md`, so this task merges after it
too. The queue's settings check of part 2 runs beside ELZ-544's amendment check, start-up `--live` check
and issue-body update; keep their fake-API cases passing.

## Outcome and scope

A change of shared paths (CI, queue, settings). No Piece, index row or Piece
Contract changes.

Today `check-hosted` (`.github/workflows/symbolic-check.yml:877`) and
`gleam-hosted` (`.github/workflows/symbolic-gleam.yml:18`), the two checks that
branch protection of `main` requires, carry an `if:` that skips them for a
pull request whose head repository is not `github.repository`. GitHub counts a
job skipped by `if:` as a passed required check. Branch protection requires no
review, has no push restriction and is not enforced for administrators. The
`if:` lines are pinned by `scripts/check-ci-runners.py:9-10` (and `AGG_IF`)
and their removal is refused by `scripts/test-ci-runners.py`
(`test_fork_pr_job_gate_cannot_be_removed`,
`test_gleam_fork_pr_job_gate_cannot_be_removed`).

A workflow change alone cannot close this: a `pull_request` run uses the
workflow files of the pull request itself, so a fork can edit or add a job
named `check-hosted` and report it green. The fix has two parts, and both are
required.

1. **No skip of a required check (workflows and guard).**
   - `check-hosted`: its `if:` becomes `${{ always() }}`. Its second step,
     immediately after the pinned "Verify the GitHub-hosted runner" step, is a
     step named
     `Refuse a fork pull request` that reads `EVENT: ${{ github.event_name }}`,
     `HEAD_REPO: ${{ github.event.pull_request.head.repo.full_name }}` and
     `REPO: ${{ github.repository }}` from `env:` and exits 1 with the message
     `fork pull requests are not checked; push the change to a task/ELZ-### branch of this repository`
     when `EVENT` is `pull_request` and `HEAD_REPO` is not equal to `REPO`
     (an empty `HEAD_REPO`, for a deleted fork, also fails). For every other
     case it exits 0.
   - `gleam-hosted`: the `if:` line is removed; the same step, with the same
     text and `working-directory: /` (as the runner check has), immediately
     follows its identity gate, before checkout.
   - The refusal step reads only `env:` values, so its place after the runner
     check changes nothing for a fork: the job fails either way. The identity
     gate stays the first step of every hosted job.
   - `check-plan` keeps its fork gate, so a fork pull request still runs no
     work job and uses no database or runner time beyond the two refusals.
   - `scripts/check-ci-runners.py`: pin the new `AGG_IF`, pin that
     `gleam-hosted` has no `if:`, and pin the refusal step's exact lines as the
     step right after the identity gate in both jobs. Keep the identity gate
     (`HOSTED_BACKEND_GATE_STEP`, `HOSTED_GLEAM_GATE_STEP`, `:645-657`) as the
     first step of every job. For `gleam-hosted`, change the pinned step prefix
     (`:683-695`) to identity gate, refusal, checkout, runtime, BEAM setup, and
     the rule "the identity gate step must end at its pinned text, right before
     checkout" to "right before the refusal step" (the refusal step then ends
     right before checkout). Remove `HOSTED_GLEAM_GATE`. A pinned job of the
     two that has an `if:` other than the pinned one, or lacks the step, is
     refused. The aggregating job (`check-hosted`) has exactly three steps, in
     this order: the identity gate, the refusal step and the pinned
     `Require every job` step (today `:766-769` allows exactly two).
   - `scripts/test-ci-runners.py`: replace `test_fork_pr_job_gate_cannot_be_removed`
     (`:145`), `test_gleam_fork_pr_job_gate_cannot_be_removed` (`:154`) and the
     `check-hosted` and `gleam-hosted` cases of `test_job_gates_are_pinned`
     (`:977`, which edit the `if:` lines that this task removes) with tests
     that refuse (a) the old skip `if:` restored on
     `check-hosted`, (b) any `if:` added to `gleam-hosted`, (c) the refusal step
     removed, moved after another step, or with its condition or `exit 1`
     changed, in each job.
     `test_every_backend_job_keeps_the_identity_gate_first` (`:1419`) and
     `test_hosted_identity_gate_cannot_change` (`:960`) stay unchanged and
     pass. Add a test that extracts the step's `run:` script
     from each workflow and runs it with `bash` under these environments:
     `pull_request` + same repository → 0; `pull_request` + another repository
     → 1 with the message; `pull_request` + empty `HEAD_REPO` → 1; `push` and
     `workflow_dispatch` with empty `HEAD_REPO` → 0. Also re-point the two
     `if:` cases of `test_the_aggregating_job_is_pinned` (`:1462-1468`), which
     edit the old `AGG_IF` text, at the new `if: ${{ always() }}` line (for
     example `always()` removed, or replaced by `!cancelled()` or
     `success()`); its other cases stay.

2. **Only the queue identity merges into `main` (settings and their pin).**
   - Coordinator step (repository settings; the worker does not change
     settings). After the review is green and before the queue run that merges
     this task, the coordinator sets branch protection of `main` with one
     `gh api -X PUT repos/balungpisah/elzoo/branches/main/protection` call
     whose body keeps every current value and changes two:
     `enforce_admins: true`, and `restrictions` with `users` equal to the one
     login that runs the merge queue, `teams: []`, `apps: []`. The kept values:
     required status checks `check-hosted` and `gleam-hosted`, each with
     `app_id` 15368 (GitHub Actions), `strict: false`;
     `required_pull_request_reviews: null`; force pushes and deletions off;
     required signatures, linear history, conversation resolution, branch
     lock, block creations and fork syncing off (the values on `main` at
     0f7313d7). The coordinator reads the protection back and records
     the values (roles only, no login) in the settings table of
     `docs/development/10-symbolic-ci.md` in a commit on this branch. If GitHub
     refuses the call or a value on this repository's plan (for example,
     push restrictions unavailable), stop: report the exact response on the
     issue, do not start the queue for this task (its `--check-settings`
     would refuse every later queue run), and do not try another method (no
     ruleset, no other identity, no other endpoint). The owner decides the
     next step.
   - Rejected design, recorded in the CI guide: a required approving review.
     Every pull request is opened by the queue identity, GitHub refuses an
     approval by the author, and the reviewers post comments, so every merge
     would stop.
   - `scripts/merge-queue.py`: before any merge, the queue reads
     `GET repos/balungpisah/elzoo/branches/main/protection` and
     `GET repos/balungpisah/elzoo/actions/permissions/fork-pr-contributor-approval`
     and refuses to run, naming the field, unless: the required checks are
     exactly `check-hosted` and `gleam-hosted`, both with `app_id` 15368, and
     `strict` is false; `enforce_admins.enabled` is true; `restrictions.users`
     is exactly one login, equal to the login of the authenticated identity
     (`GET user`), and `restrictions.teams` and `restrictions.apps` are empty;
     `allow_force_pushes.enabled` and `allow_deletions.enabled` are false; and
     the approval policy is `all_external_contributors`. A failed read
     (including 403 or 404 for an identity that is not an administrator)
     refuses. The same check runs alone with
     `python3 scripts/merge-queue.py --check-settings` and prints one line
     `ELZOO SETTINGS OK` on success. The existing fork refusal of the queue
     (`scripts/merge-queue.py:240-243`, "Fork or unknown head repository
     refused") stays.
   - `scripts/test-merge-queue.py`: with the fake API, the matching settings
     pass; each listed field changed on its own, a second restricted user, a
     team, an app, another approval policy and a failed read each refuse with
     the field named, and no merge call is made.
   - `docs/development/13-coordinator.md`, publication step 3: the commands
     before the merge add `python3 scripts/merge-queue.py --check-settings`
     (must print `ELZOO SETTINGS OK`) and
     `gh pr view <PR number> -R balungpisah/elzoo --json isCrossRepository --jq .isCrossRepository`
     (must print `false`).
   - `docs/development/10-symbolic-ci.md`: a "Fork pull requests" paragraph
     (the refusal step, why a skip is not used, why the workflow alone is not
     enough, the merge restriction and the queue's settings check), the
     updated settings table and the rejected review design.
   - `AGENTS.md` section 7: one sentence after the required-checks sentence:
     only the identity that runs the queue can merge into `main` (enforced for
     administrators), and a fork pull request is never merged; its required
     checks fail.

Paths: `.github/workflows/symbolic-check.yml`, `.github/workflows/symbolic-gleam.yml`,
`scripts/check-ci-runners.py`, `scripts/test-ci-runners.py`,
`scripts/merge-queue.py`, `scripts/test-merge-queue.py`,
`docs/development/10-symbolic-ci.md`, `docs/development/13-coordinator.md`,
`AGENTS.md`. Repository settings: branch protection of `main` (coordinator
step above). New external dependencies: none.

## Acceptance

- On a same-repository pull request of this task, the hosted run shows the
  `Refuse a fork pull request` step passing in `check-hosted` and
  `gleam-hosted`, and both checks report as before.
- `python3 scripts/test-ci-runners.py` passes, including the tests of part 1;
  negative control, recorded and reverted: restore the old `if:` line on
  `check-hosted` in a temporary edit; `python3 scripts/check-ci-runners.py`
  exits 1.
- `python3 scripts/test-merge-queue.py` passes, including the settings cases
  of part 2; negative control, recorded and reverted: make the settings check
  accept `enforce_admins` false in a temporary edit; the matching test fails.
- After the coordinator step, `gh api repos/balungpisah/elzoo/branches/main/protection`
  shows the values of part 2, and `python3 scripts/merge-queue.py --check-settings`
  on the task branch prints `ELZOO SETTINGS OK`.
- Limits (write them in the pull request): no fork pull request is opened to
  observe the refusal live; the evidence is the step script run by the guard
  test. The identity that runs the queue can still merge a fork pull request by
  hand; the queue refuses forks and the coordinator guide forbids it.
- CI, workflow and queue change: relevant guard tests plus
  `mix check --affected origin/main` (one database slot) and
  `git diff --check`; report the commands and exit codes. Full hosted check on
  the exact head, the review that `AGENTS.md` section 6 requires, and the
  automated review pass (or its authorized replacement) before the merge queue.
