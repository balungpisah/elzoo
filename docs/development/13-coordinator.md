# Coordinator

`AGENTS.md` at the repository root is the workflow. This page adds the steps of the coordinator role.

"Coordinator" is a role, not a person or a service. "Step 3 of the index files" is in section 3 of `AGENTS.md`.

- One task is one Piece directory, or one change of shared paths. Never both.
  The body lists each path outside the Piece directory.
- Give parallel workers tasks with disjoint paths. Put a shared prerequisite
  in its own task and merge it first.
- **One PR for coordinator-owned non-Piece work and test-only Piece
  repairs.** If the coordinator does
  the work itself, there is no output Piece ID or Piece Contract change, and
  the task is not offered to another worker, publication and implementation
  may share one `task/ELZ-###` PR. Write the task and create a fresh issue from
  the file without `task`. The coordinator decides that the issue was never used
  for another report or publication. Before claiming or opening the PR, post the
  exact line `One-PR publication: ELZ-NNN, freshly created without task label`
  on that issue. Do not edit this attestation later or reuse a previously used
  issue. Claim with the section 2 API lock and include
  `One-PR: <URL of that issue comment>` in the PR body.
  Commit the task file, its job row (the fields in step 3 below, including the
  live issue-body hash, with no outputs) and implementation. Regenerate the
  plan views. Close the task issue and reporting issue if any in the PR.
  No separate publication PR, publication merge wait or task label is needed:
  no worker is waiting to claim it. The review that `AGENTS.md` section 6 requires, exact-head hosted
  evidence, freeze rules and the queue apply. This new task uses ordinary review
  (no nonempty `Amended:` item or special marked review). If a review correction changes
  the new file, update the live issue body and row digest and obtain covering review;
  keep the original attestation. The API checks issue creator and attestation author,
  current label and content, unedited issue-comment chronology through PR creation,
  and all pages of issue history for renames or task-label history. The API cannot
  verify the branch-claim time or prove historical freshness beyond those signals;
  the coordinator's pre-claim procedure and historical-use decision remain required.
  Classify the actual
  paths using the decision tree in `AGENTS.md` section 1. A test-only repair
  of one ready Piece may use this path too, under the conditions of
  `AGENTS.md` section 1 (listed test files only, no output, Contract, library,
  README, manifest or index change, and the Piece flow's gates); it is still
  one Piece directory.
- **Check the text before you publish it.** A task is built from its text
  alone, and a fault in it costs a review pass and an amendment, or a worker
  that meets a clause which cannot hold. Before an issue is created:
  - For each statement of the task about a ready Piece (a function, a return
    shape, a bound, a reason), open the code on `main` and confirm it. Do not
    write a shape from memory.
  - Work each acceptance group through by hand. A case that cannot occur, or
    that the Piece cannot test, is a fault of the task.
  - Faults that happened: `{:error, reason}` written as a bare reason; a
    result that only another arity of a function gives; a non-finite number
    as a case of a decoded term; a group that asks for every reason at once
    when one reason suppresses another; "exactly one version" over a store
    whose put always adds a version; a failure that the reused Piece reports
    inside a success result; a size case that an earlier check refuses.
- **What a publication carries (ELZ-544).** A publication pull request
  carries new tasks, and amendments of tasks that have no open pull request.
  A correction of a task that has an open pull request is not published:
  give it as a comment on that task's issue, and the worker applies it in its
  own pull request under `AGENTS.md` section 4 (the queue checks it and sets
  the issue body after the merge). The exception is a correction that changes
  the task's title, its Dependencies line or any line above it, its paths or
  its outputs (`AGENTS.md` section 4): it is published as for a task without
  an open pull request, with the body edit of step 4 after the merge (and
  `--title` there when the title changes). The worker then merges `main` into
  its branch and continues; its own pull request does not touch those lines.
- **After the last review of an amending pull request**, a merge of `main`
  needs a new marked review of its head unless the queue positively identifies
  its own clean result commit. The server's asynchronous update does not
  identify that commit, so it needs fresh marked review. An ordinary task may cross
  the exempt merges of main described in AGENTS.md section 6, but still
  needs the automated reviewer on the exact pushed/observed head or authorized
  replacement.
- **Queue review admission (ELZ-552).** The queue checks the record before evidence
  and again right before the merge; it also checks the automated reviewer's
  status and all review threads. If a record is missing or does not cover the
  head, obtain and post a new record of the current head; do not rewrite old
  records. When the authorized extra review replaces the automated pass, post
  `Automated review replaced: <full head SHA>` in the skip record from the queue
  login. If the queue refuses a thread, answer it and resolve it before retrying.
  The queue binds only merges it makes: without ELZ-495's main protection
  (`enforce_admins: true` and merges restricted to the queue's login), a hand merge
  bypasses every queue check; with that protection only the queue's identity can merge.
- **Late queue admission (ELZ-581).** The queue binds the final backend and required
  Gleam checks to the collected complete attempt, including executed-job
  start time, and checks for newer applicable run IDs. It reads fresh PR eligibility
  and the checked body, then canonical main, as the last observations before merging.
  If any differs, inspect the changed evidence, obtain a full exact-head check and any
  required reviewed record or replacement on the resulting head, then restart from a
  clean current main checkout. Never substitute a later green status for old jobs.
  Stale-head updates use the server's expected-head conditional REST request with
  the freeze and canonical ref preflight; a refusal or ambiguous response is not
  retried. A later matching lineage does not prove the server update's authorship.
  Inspect the actual head and get the required review before restarting. The API
  cannot atomically guard main or the run attempt at merge time; the last reads
  narrow, not eliminate, that window. Keep one serial coordinator.
- Publish the tasks that are ready to publish as one pull request, in this
  order. Only one publication is open at one time: two of them conflict in
  `docs/plans/release-plan.json` and in the generated views. Prefer opening
  it between Piece merges, since each merge makes it stale; do not hold
  a publishable task for more than one queue run.
  1. Write each `tasks/ELZ-###-<slug>.md`. It must hold one line
     `- Dependencies: ELZ-..., ELZ-...`.
  2. Create each issue from its file, without the label `task`:
     `gh issue create -R balungpisah/elzoo --title "ELZ-### — <title>" --body-file <file>`.
  3. Open one pull request with only these documents: the task files, and in
     `docs/plans/release-plan.json` one job row for each task. Copy the row
     of a recent published task and set each field: `id`, `title`, `kind`
     (`published`), `release`, `stage`, `dependencies` (equal to the line in
     the file; each one is a job of the same or an earlier release), `status`
     (`published <date>`, no live state), `owner_role`, `paths` (the one task
     file), `outputs`, `acceptance`, `product_aims` (one or more product IDs),
     `issue`, `url` and `issue_body_sha256`. Delete `observed_issue_state`
     from the copy: it is live state. Move each output Piece ID from its
     `RC-##` job to the new job, and set `job` in its `entries` row. A new
     Piece ID also needs a row in `registry/catalogue.json` (copy a planned
     row: `id`, `summary`, `disposition`, `phase`, `status` `planned`,
     `reason`) and a row in `entries` (`id`, `job`, `note`, `baseline_status`,
     `disposition`, `catalogue_reference`). Then run step 3 of the index files.
     Use a branch that is not named `task/...`. The queue does not take it.
     Merge one such pull request at a time, and not while a queue run is
     active. Before the merge, run `python3 scripts/check-roadmap.py` (without
     `--live`) on the branch as its gate. When the publication amends tasks,
     `python3 scripts/check-roadmap.py --live` on the branch fails, by design,
     on the first amended row it reaches (its new hash against the old issue
     body); it stops there, so it cannot show the other rows. Then run these
     three commands:

         main=$(gh api repos/balungpisah/elzoo/git/ref/heads/main --jq .object.sha)
         gh api "repos/balungpisah/elzoo/compare/$main...<green head SHA>" --jq .behind_by
         gh api "repos/balungpisah/elzoo/actions/workflows/symbolic-check.yml/runs?event=push&head_sha=$main&per_page=100" \
           --jq '[.workflow_runs[] | select(.head_branch == "main")] | max_by(.id) | "\(.status) \(.conclusion)"'

     - The second command must print `0`: the green head holds the current
       `main`. If it prints another number, `main` moved: run
       `gh pr update-branch <PR number> -R balungpisah/elzoo`, wait for green
       on the new head and start again.
     - For a publication that is not a text-only change, the third command
       must print `completed success`: the newest push run of the check on
       the current `main` is green. For each other output (a run in progress,
       a re-run, no run, a red run, also a classified red run): do not merge.
       Wait for a green `main`.
     - **A text-only change** (`AGENTS.md` section 7: files under `tasks/`,
       `docs/plans/release-plan.json`, `docs/plans/views.md` and
       `docs/plans/dependencies.mmd`, nothing else, each with the modes
       `100644` or `000000`; a publication or an amendment that adds or edits
       a `registry/catalogue.json` row is not one) skips the third command.
       Confirm it on the exact green head against the pinned `main` first,
       with the classifier of that `main`: run it from a clean, detached
       checkout of `$main`, never from the publication branch (a pull
       request that edits the classifier must not decide its own class). This
       must print `true`:

           (
             repo=$(pwd) && dir=$(mktemp -d) &&
             trap 'git -C "$repo" worktree remove --force "$dir/main" 2>/dev/null; rm -rf "$dir"; git -C "$repo" worktree prune' EXIT &&
             git fetch origin main "<branch>" &&
             git worktree add --quiet --detach "$dir/main" "$main" &&
             cd "$dir/main" &&
             python3 -I -B scripts/ci-change-class.py text-only "$main" "<green head SHA>"
           )

       Each run uses a fresh directory, stops at the first failed step (each
       step is chained with `&&`, which holds in any shell; `set -e` does not)
       and
       removes its checkout on success and on failure; anything but one line
       `true` (an error, `false` or no output) means: not a text-only change.

       It merges when the second command prints `0`, that check prints
       `true`, its own check on the exact head is green, its independent
       review is complete and no queue run is in progress, also on a red or
       frozen `main` (owner decision, 2026-12-03, ELZ-554).

     For a publication that is not a text-only change, this is stricter than
     the freeze rule of `AGENTS.md` section 7, except for the repair
     publication below. A publication with only
     documents (the allowlist in `scripts/ci-change-class.py`), or one that
     only adds planned catalogue rows and their generated ledger rows
     (ELZ-277), gets the short check, and the short check runs no tests. A
     publication that also edits an existing catalogue row (for example a
     deferred row that becomes planned) gets the full check.

     Also check the settings and the publication pull request's repository before merging, including for text-only
     publications. The first command must print `ELZOO SETTINGS OK` and the second must print `false`:

         python3 scripts/merge-queue.py --check-settings
         gh pr view <PR number> -R balungpisah/elzoo --json isCrossRepository --jq .isCrossRepository

     Run the applicable commands again immediately before the merge. Then merge
     with
     `gh pr merge <PR number> -R balungpisah/elzoo --merge --match-head-commit <green head SHA>`.
     `main` can still move between the commands and the merge. The queue has
     the same window. The push run of `main` after the merge covers it.

     **Repair publication.** When the red run of `main` is classified as
     `defect` or `conflict` (see the [CI guide](10-symbolic-ci.md)), the
     repair needs a new task. A repair publication that is a text-only change
     merges under the text-only rule above, with no owner question. One
     exception remains for a repair publication that is not a text-only
     change, which the rule above would block. Ask the owner unless the wave-1 advance approval below applies. With approval, publish only the repair task, and merge its
     pull request when the second command prints `0` and its own check is
     green. The queue does not accept a short check on a red `main` for a change that is not text-only, so this
     merge is a known exception. The repair task adds no new Piece ID. If its
     check cannot be green (for example the red is in the index files), stop, write the state on the issue and ask the owner.
  4. First, when the publication amended tasks, immediately after the merge
     and before you wait for its push run: for each amended task, set the
     issue body to the merged file, read it back and compare its hash with
     the row, then run `python3 scripts/check-roadmap.py --live` on `main`; it
     must pass before any queue run:

         git fetch origin && git checkout --detach origin/main
         git show <merge SHA>:<task file> > /tmp/body.md
         gh issue edit <n> -R balungpisah/elzoo --body-file /tmp/body.md   # add --title "<title>" when it changed
         gh issue view <n> -R balungpisah/elzoo --json body | python3 -c \
           "import sys,json,hashlib;print(hashlib.sha256(json.load(sys.stdin)['body'].encode()).hexdigest())"
         python3 scripts/check-roadmap.py --live

     Never edit an amended body before the merge: the queue's start-up check
     would then refuse every run until the publication merged.
     Then wait until the push run of the merge commit is green.
     Then add the label `task` to the issues. Workers then start
     from a `main` that holds their task and their rows. If that run is red,
     classify it as the CI guide says and add no label until `main` is green.
     For a repair task (above), add the label immediately after
     the merge. Then classify the red push run of that merge also, so that
     the queue takes the repair.
- **Levels.** Plan a wave of tasks in levels. A task of a level depends
  only on tasks of earlier levels. A Piece-only pull request merges on the
  small gate, and the queue does not wait for the full check of `main` between
  two such merges. Publish a task as soon as each of its dependencies is
  merged; a publication that is not a text-only change also waits until the
  third command of step 3 above prints `completed success` for the current
  `main` (a text-only publication does not wait for it); do not wait for the
  rest of its level. Tasks that
  become publishable together share one publication. A task that a later
  level needs can be in an earlier publication: its `- Dependencies:` line
  keeps it not ready. If the run is red, do the repair below first; a
  text-only publication may still merge, and its labels wait as step 4 says. Build
  tasks with no dependency between them in parallel. The serial merge queue,
  the review that `AGENTS.md` section 6 requires, the queue's limit of four outstanding first-parent
  commits before a small-gate merge and red-`main` rules remain in force.
- **Shard budget warnings (ELZ-542 and ELZ-543).** Read the run summary of every push run of `main` that you
  wait for and the output of every queue run. The queue copies `ELZOO AGGREGATE SHARD OVER BUDGET I/K` and
  `ELZOO ROOT A SHARD OVER BUDGET I/K` lines into its output. Warnings do not block merges. The aggregate test
  and the root-a job keep their hard limits. For each warning, comment on #1303 with the line, run, shard and
  runner class (`mix setup` seconds). If a shard warns on a fast runner or the same shard warns twice in seven
  days, open a follow-up issue `CI: aggregate shard <I> over budget` or `CI: root-a shard <I> over budget`.
  Publish a constant-change task using the printed slowest modules as evidence. Adjust `shard_size` or `heavy`
  for aggregate, or `root_shard_size` or `root_heavy` for root-a. Keep the limits unchanged.
- **One queue run for the ready pull requests.** When more than one pull
  request is ready, give all of them to the queue in one run, in dependency
  order: `python3 scripts/merge-queue.py <PR> <PR> ...`, from a clean
  checkout of the current `main` (ELZ-544: the queue refuses any other):
  `git fetch origin && git checkout --detach origin/main` before each run,
  also right after a run, because the run's merges move `main`. Each merge changes
  the index and generated files, so a pull request that waits goes stale. A
  worker merges `main` and runs step 3 of the index files immediately before
  it marks its pull request ready, and marks it ready only when GitHub shows
  it mergeable.
- **Reviewer by risk.** For a Piece that runs untrusted input, holds native
  code or keeps durable state, the reviewer is the strongest reasoning model
  of another family that is available, and it finds the code and a test for
  each rule of the issue body. When only a weaker model is available, do not
  hold the merge: record on the hand-over issue of the wave that a second
  review is owed, do it when the stronger model is available, and make each
  finding its own task.
- **Skipped automated reviews.** When `AGENTS.md` section 6 lets the
  coordinator skip the automated reviewer, add a row here. Each listed range
  is rechecked once, by the automated reviewer when it is available again or
  by the reviewer of another model family in `AGENTS.md` section 6; that
  reviewer works under that section's reading and citation rule. A recheck reads the pull
  request's own commits in the range (`git log --first-parent --no-merges
  <range>`, the same filter that `AGENTS.md` section 8 uses) and each merge
  of `main` into the branch in the range whose `git show --remerge-diff
  --format= <merge>` is not empty (a conflict resolution or an evil merge);
  a merge with an empty remerge diff is not reviewed again.
  - Recheck a row only after its pull request has merged, so that the
    range's first SHA is on `main`. For the automated reviewer, build a
    branch `recheck/<PR>-base` at that SHA, and build `recheck/<PR>` from it locally: cherry-pick
    the pull request's own commits in order (`git log --first-parent
    --no-merges --reverse --format=%H <range>`), and add each non-empty
    remerge diff as its own commit after the commits before it. Push both
    branches only when the build succeeds. Open a pull request from
    `recheck/<PR>` to `recheck/<PR>-base` and mark it ready promptly for
    the automated reviewer. Never merge the recheck; it is a review
    artifact, not merge evidence.
  - The recheck's Check and Gleam pull_request runs are unrelated to that
    review. Wait at most one minute for them to materialize, never past
    the review deadline below. Find them by unambiguous pull_request
    association with the recheck PR, its exact replay head and recheck
    base. Cancel only queued or running runs belonging to this recheck,
    never the original task PR, main push runs or another PR. Completed
    runs need no cancellation. If no run appears in the window, association
    is absent or ambiguous, or cancellation is refused, record that fact
    and continue; never cancel by guess or workflow name alone.
  - Observe the exact-head automated reviewer authenticated as
    `devin-ai-integration[bot]`, as in `AGENTS.md` section 6. Close the
    recheck PR unmerged when that bot posts findings or an explicit
    no-findings review result for the replay head, when it is unavailable
    or out of quota, or when the current section 6 window ends (10 minutes
    after the later of ready mark and head push). A pending status alone,
    success status without a posted review result, quota notice, or an
    unrelated head, status or thread is not a qualifying result for this
    list. Without a qualifying posted result the row stays and is eligible
    for another recheck; the other-family review path below remains available.
  - After closing unmerged, before deleting the replay branch push and
    verify an archive ref of its exact tip, as `AGENTS.md` section 8
    requires (`refs/heads/archive/recheck-<PR>-<UTC time>-<tip>`), and name
    that ref in a comment on the closed recheck pull request. If the archive
    push or verification fails, retain the unarchived replay branch and
    record incomplete cleanup, not deletion. The recheck base points to a
    commit already on main, contains no replay work and needs no separate
    archive. Delete the base and the replay branch only after the replay
    archive is verified and its ref recorded on the closed PR.
  - If a cherry-pick conflicts because a commit depends on a merge of
    `main`, or a remerge diff does not apply, abort it and push nothing for
    that row. The reviewer of another model family (`openai/gpt-6.1-terra`
    at high effort, in a fresh session) rechecks that row: it reads `git log
    --first-parent --no-merges -p <range>` and those remerge diffs.

  Each finding becomes its own task, and the row is removed only after the
  automated reviewer or that reviewer posts findings or an explicit
  no-findings result for the range, as a review on the recheck pull request
  or, for that reviewer, a five-line record on the skipped pull request that
  is posted after the row was added and whose Reviewer role begins
  `recheck of a skipped automated review`. The record that was the gate does
  not count. If neither posts a review result, including when the automated
  reviewer reports that it is unavailable or out of quota, the row stays.

  | Pull request | Skipped range | Why |
  | --- | --- | --- |

- **Repair of a red `main`.** The full check on `main` is the evidence of the
  small-gate merges. When it is red:
  1. Classify the red run on issue #98, as the
     [CI guide](10-symbolic-ci.md) says.
  2. Find the last green `main` and the pull requests merged after it:

         gh api 'repos/balungpisah/elzoo/actions/workflows/symbolic-check.yml/runs?event=push&branch=main&status=success&per_page=1' \
           --jq '.workflow_runs[0].head_sha'
         git log --merges --first-parent --format='%h %s' <last green SHA>..origin/main

  3. Give a repair agent the log of the red run and the body of each of those
     pull requests (`gh pr view <PR number> -R balungpisah/elzoo --json body`).
     The lines `Test:`, `Contract:` and `Limits:` of each body state what that
     pull request expected.
  4. The repair agent repairs forward in a new task: a new commit on top of
     `main`, not a revert and not a history rewrite. Publish the repair task as
     "Repair publication" in step 3 above says.
  5. **Wave-1 advance approval (2026-11-12).** For one red push run classified as `defect` or `conflict`, the owner approves publication and merge of the one repair task (a text-only repair publication needs no approval; see "Repair publication" above), for at most two repair attempts. Repair forward only: no revert, history rewrite or new Piece ID. Record each attempted fix and its check result on the issue. After a second failed attempt, or when red index files prevent a green check, stop and write the state on the issue for the owner. Keep unrelated merges frozen until the current `main` push run is green; a text-only change (`AGENTS.md` section 7) is not held. When `main`'s red run is already classified and a text-only merge's push run is red again, classify that new run at once with the same class, so that the repair path is not held. This approval changes no other Git or branch-protection rule.
- `python3 scripts/check-roadmap.py --live` compares each issue body on GitHub
  with `issue_body_sha256` of the rows on `main`. Two cases (ELZ-544):
  - **A new task's issue** is created from its file before its publication
    pull request, as in step 2 above. `--live` reads only rows on `main`, so
    the new row is not compared until it merges.
  - **An amended body** is edited only after the pull request that carries
    the new file and hash has merged: by the queue, for an amending task pull
    request; by the coordinator, for an amendment publication, immediately
    after the merge and before waiting for its push run (step 4 above). For
    each amended task: set the issue body to the merged file, read it back,
    and compare its hash with the row. Then run
    `python3 scripts/check-roadmap.py --live` on `main`; it must pass before
    any queue run.
  - **A forgotten edit** is found by the queue: its start-up `--live` check
    refuses and names the row. Edit the body then; nothing else is needed.

  This prints the hash of a live body:

      gh issue view 123 -R balungpisah/elzoo --json body | python3 -c \
        "import sys,json,hashlib;print(hashlib.sha256(json.load(sys.stdin)['body'].encode()).hexdigest())"

- **When the queue prints `ELZOO ISSUE BODY NOT UPDATED #<n>`** after a merge,
  (or `NOT VERIFIED` for a new task's issue of the one-PR path), it has
  stopped the run before the next pull request. First
  `git fetch origin && git checkout --detach origin/main`, so that the merge
  commit is here and the checkout is the current `main`. The queue prints a
  repair command only when it confirmed that the merge commit is on `main`:
  then run it (it sets the body from the task file at the merge commit), read
  the body back and compare its hash with the one it printed. When it printed
  "edit no issue body" instead, the merge is not confirmed on `main`: edit no
  body; check the pull request and `main`, and once the merge commit is on
  `main`, set the body of the row that `--live` names to its task file on
  `main`. In both cases run `python3 scripts/check-roadmap.py --live` last;
  start the next queue run only when it passes. **When the queue refuses to start** with
  "Queue not started: ... --live fails", set each named issue body to its task
  file on `main` in the same way, and start it again.

- Change `AGENTS.md`, this page, CI or the queue only when the owner asks. Collect the
  `Friction:` lines from pull requests and bring them to the owner.
