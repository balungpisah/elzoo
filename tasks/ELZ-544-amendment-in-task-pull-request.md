# ELZ-544 — flow: a task pull request may amend its own task text, under a check that limits it to that text and its hash, and the queue updates the issue body at the merge

- Dependencies: ELZ-542

Closes #1307.

Owner decision (2026-12-03), in the owner's words: "YES for those 2 cuts. change the rule !". This task
is cut 2:
- **What may ride in a task pull request.** A correction of a published task's text may ride in that
  task's own pull request, where the same reviewer checks text and code together, instead of needing its
  own publication pull request first.
- **What still needs a publication.** Separate publications stay for new tasks, and for amendments of
  tasks that have no open pull request.

The decision is not open.

The order with the open tasks that touch the same paths:
- **ELZ-542** (the aggregate-consumer shards) merges first: it repairs a red `main`. It also changes
  `.github/workflows/symbolic-check.yml`, `scripts/check-ci-runners.py`, `scripts/test-ci-runners.py`,
  `scripts/merge-queue.py`, `scripts/test-merge-queue.py`, `docs/development/10-symbolic-ci.md` and
  `docs/development/13-coordinator.md`.
- **This task merges before ELZ-463**, which also changes `AGENTS.md` and
  `docs/development/10-symbolic-ci.md`. The amendment of ELZ-463 that adds this task to its
  `- Dependencies:` line, and tells pull request #1295 to merge `main` after it, is published together
  with this task.
- **ELZ-469, ELZ-495 and ELZ-543** (the root-a shards) depend on ELZ-463, so they follow this task through it. They
  also change `AGENTS.md`, the workflow, the runner guard, the queue and the CI and coordinator guides.

## Outcome and scope

A change of shared paths: the queue, a new check script, the workflow's plan job, the workflow guard,
`AGENTS.md`, the coordinator guide, the coordination rules and the CI guide, in one task, because the
rule and its enforcement must land together. It is never docs-only. It takes the full hosted check and
the full/affected local gate of `AGENTS.md` sections 1 and 5 for CI, workflow and queue changes. No
Piece, index row or Piece Contract changes.

Facts checked on `main` at `af202635`. Confirm each when you start, after ELZ-542 has merged. If one differs in substance, stop and ask.

**What forces a publication before code today:**
- **The rule as written.**
  - `AGENTS.md:17` and `:168-169`: the issue body is the Contract; if it is wrong, "stop and comment on
    the issue".
  - `AGENTS.md` section 3 (`:102-140`): a worker edits its Piece directory and listed paths, and in the
    index only its `entries` row. Its task file and job row are outside its lane.
  - `docs/development/13-coordinator.md:42-110`: the coordinator writes the issue body and a
    documents-only publication pull request, one at a time, merged only on a green `main`. `:196-201`:
    after an issue-body edit, update the task file and the hash in one commit.
  - `docs/development/11-coordination-rules.md:48-59`: a body change is proposed on the issue, and the
    coordinator decides it.
- **The checks.**
  - `scripts/check-roadmap.py:84-89` (plan job, every event; `.github/workflows/symbolic-check.yml:68-75`)
    requires each task file's `- Dependencies:` line to equal its job row.
  - `scripts/check-roadmap.py:117-127` (`--live`, run by the coordinator, not by CI) requires each live
    body's SHA-256 to equal `issue_body_sha256`. So a merged change of a task file and its hash fails
    `--live` on `main` until someone edits the issue body. An edit before the merge fails it until the
    merge. No script edits an issue body: `scripts/merge-queue.py:5` says so.
  - Nothing checks which task files or job rows a pull request changes. Only the lane rule forbids
    editing another task's text.
- **How the hashes stand.** On `main`, 479 of the 491 hashed published rows have `issue_body_sha256`
  equal to the SHA-256 of their task file's bytes. Twelve old ones differ: ELZ-001 to 008, 014, 025, 030
  and 349. For each of them the row hash equals the live issue body's hash, and the file was edited after
  publication. All twelve are merged and closed. So the check below compares only the rows that a pull
  request changes, not every row.
- **The classifier.** `scripts/ci-change-class.py:51,62-63` treats `tasks/` and the plan files as
  documentation, and as permitted in a Piece-only change. A task pull request that also changes its task
  file and plan row is classified by its code: full, or Piece-only for a Piece task. It is never
  docs-only unless nothing but documents changed. No classifier change is needed.
- **The queue** reads its own copy of the classifier (`scripts/merge-queue.py:14,99`), not the pull
  request's, and merges with `--match-head-commit` (`:940`).
- **GitHub** limits an issue body to 65,536 characters.

## The change

**1. The amendment check.** A new script, `scripts/check-task-amendment.py`, with two commands:
- `check-task-amendment.py range <base> <head> <branch>`: for the workflow and the queue;
- `check-task-amendment.py github`: for the plan job. It takes base and head from the pull request's
  merge commit, as `ci-change-class.py github` does, and the branch from `GITHUB_HEAD_REF`. It passes on
  any event other than `pull_request`.

The rules apply to a pull request whose branch is `task/ELZ-NNN`. A pull request from any other branch
is outside this check: it prints `ELZOO TASK AMENDMENT: not a task branch` and exits 0. Such pull requests
are publications and other coordinator pull requests, merged by the coordinator under the publication
rules of the coordinator guide. The queue already refuses a branch that is not `task/ELZ-###`.
- **Only its own task file.** Among `tasks/`, only the file that `main`'s job row of `ELZ-NNN` names in
  `paths` may change. The coordinator one-PR path of `AGENTS.md` section 1 may also add that file when
  the base has no row for `ELZ-NNN`. Any other added, deleted, renamed or modified file under `tasks/` is
  refused, with its path.
- **Only its own hash.** In `docs/plans/release-plan.json`, every `jobs` row other than `ELZ-NNN`'s is
  byte-for-byte unchanged. Use parsed JSON equality per row, plus the same row order. `ELZ-NNN`'s row may
  change only `issue_body_sha256`. In the one-PR path the row is new. Other fields of the plan file
  (`entries`, gates, and so on) are not this check's subject: the Piece flow and `check-roadmap.py` keep
  checking them.
- **What text may change.** In its own task file, line 1 (the title, equal to the issue title and to the
  row's `title`) stays byte-equal to the base. The head file has exactly one line that matches
  `^\s*-\s*dependencies\s*:` case-insensitively, and it is byte-equal to the base's single such line.
  A second such line, or one in another case or spacing, is refused, because `check-roadmap.py` and
  every reader take the first match. Everything else may change.
  The reasons:
  - the title is the issue title and the plan views' text, and the queue does not edit titles;
  - the Dependencies line decides when this task and the tasks behind it are ready, and what they rest
    on, so changing it is a publication;
  - `check-roadmap.py` already ties that line to the row, and this check ties the row.

  Paths and outputs are prose and are not parsed. A change that adds a path outside the task's listed
  paths, or changes an output, is not a correction. The reviewer refuses it (part 3).
- **The hash matches.** When the own task file or the own row changed, the row's `issue_body_sha256`
  equals the SHA-256 of the head's task-file bytes. The file is at most 65,536 characters.
- **An amendment rides with work.** A pull request that changes only its own task file, the plan file and
  the generated views (`docs/plans/views.md`, `docs/plans/dependencies.mmd`) is refused: "a text-only
  change of a task is a publication".
- **Acceptance changes.** It also prints each line of the task file's `## Acceptance` section, and each
  line that contains "negative control", that the head removes or changes:
  `ELZOO TASK AMENDMENT CHANGES ACCEPTANCE: <line>`. An added line is not printed.
- **Output.** It prints one of:
  - `ELZOO TASK AMENDMENT: not a task branch`, exit 0;
  - `ELZOO TASK AMENDMENT: none`;
  - `ELZOO TASK AMENDMENT: tasks/ELZ-NNN-<slug>.md`, with the acceptance lines above.

  On refusal it prints one line per fault, then exits 1.

**2. Where it runs.**
- **The plan job** gets two steps, before the roadmap check: `python3 scripts/check-task-amendment.py
  github`, and `python3 scripts/test-task-amendment.py` (the guard test, with the other `test-*.py`
  steps). `scripts/check-ci-runners.py` pins both, and `scripts/test-ci-runners.py` refuses their
  removal.
- **The queue** runs its own copy of the check, `main`'s (`scripts/check-task-amendment.py` next to
  `scripts/merge-queue.py`, loaded as it loads the classifier). It runs it over
  `<merge base>..<exact head>` with the pull request's branch, before it starts or reuses evidence. A
  fault refuses the pull request, naming the fault.
- **The `Amended:` line.** When the check reports an amendment, the queue also requires the pull request
  body to hold an `Amended:` line with at least one item. Otherwise it refuses: "amended task text
  without an Amended: line".
- **The queue checks the review record.** When the check reports an amendment, the queue requires a pull request comment whose `Reviewed:` line names the exact head SHA with `(code and amended task text)`, or a second-pass range ending at the exact head. A head that the queue itself made in this run counts as the head it started from, as `AGENTS.md` section 6 already says for a review, only when all of these hold: its SHA is the one returned by the queue's own update-branch call in this run; its first parent is the head that the review record names; its second parent is the `main` commit that the queue merged; and `git show --remerge-diff --format= <head>` is empty. Any other head (a merge pushed by anyone else, or one with a conflict resolution) needs its own review record. Otherwise it refuses: "amended task text without a review of it".
- **The queue checks narrowing.** When the check prints an `ELZOO TASK AMENDMENT CHANGES ACCEPTANCE` line (part 1), the queue requires the `Amended:` line to cite a comment URL on the task's issue (`#issuecomment-<id>`) whose author is the coordinator's identity, and reads that comment through the API. Otherwise it refuses: "acceptance changed without the coordinator's comment". Whether the change narrows is still the reviewer's judgement; the machine only makes sure the question was put.
- **The coordinator's identity** is the login that runs the queue (`GET user`), as for the freeze
  classification on #98.

**3. The rule (`AGENTS.md`, one paragraph each where it applies).**
- **Section 1, item 3.** Add: "If your pull request amends your task's text (section 4), the task file
  at your head is the text under review."
- **Section 3, "Your lane".** Add: "your own task file and your job row's `issue_body_sha256`, only for
  an amendment under section 4."
- **Section 4.** Replace "If it is wrong or incomplete, stop and comment on the issue." with the
  amendment rule:
  - **The rule.** If the text is wrong or incomplete, stop and comment on the issue with the passage and
    the reason. A correction of your own task's text may then ride in your pull request.
  - **What changes.** Only below the title and outside the `- Dependencies:` line, which stays the
    file's one and only Dependencies line. `issue_body_sha256` is set to the SHA-256 of the new file, in
    the same commit.
  - **What still needs a publication.** A change of the Dependencies line, the title, the task's paths
    or outputs, or another task's text.
  - **Narrowing needs the coordinator.** An amendment that removes or narrows an acceptance item, a
    negative control or a Contract rule needs the coordinator's decision as a comment on the issue, and
    the `Amended:` line cites it by its URL. The queue requires that citation whenever an acceptance
    line or a negative-control line is removed or changed (part 2).
  - **When.** The amendment is committed before the ready mark. A later text change needs the
    coordinator to give the branch back, and a second review pass.
  - **No self-weakening.** Never amend a text to make a failing test or a missing case pass. That is
    still "do not weaken a Contract or a test to get a green result".
- **Section 5, the pull request body.** Add a line after `Contract:`:
  `Amended: <each changed passage of the task file, quoted or named by its heading, and its reason (a finding, a fact of main with file and line, or the coordinator's comment)> | none`.
- **Section 6.**
  - **The review.** When the pull request amends its task text, the reviewer also judges every changed
    passage against its stated reason, and against the original text. A passage that weakens acceptance
    without the coordinator's comment is a `BLOCKER`.
  - **The record.** The `Reviewed:` line reads
    `Reviewed: <SHA> (code and amended task text)`, and covers that exact head. The Findings line names
    each passage it accepts or refuses. The queue refuses an amending pull request without such a record
    on its exact head, or without a second-pass range that ends there (part 2).
  - **Later changes.** A text change after the reviewed SHA is a change of reviewed code: it gets the
    second pass. The automated reviewer and the hosted checks run on the head that carries the amendment,
    because the amendment is committed before the ready mark.
- **Section 7.** Add: "After it merges a pull request that amended its task text, the queue sets the
  issue body to the merged task file."

**4. The queue updates the issue body (`scripts/merge-queue.py`).**
- **After the merge.** After it confirms a merge (`state` `MERGED`, the merge SHA), and only when part 1
  reported an amendment, the queue reads the task file at the merge SHA (`git show <merge>:<path>`). It
  sets the body of the row's `issue` with one API call:
  `PATCH repos/balungpisah/elzoo/issues/<n>`, with a JSON body field of the file's text. It reads the
  body back and compares its SHA-256 with the merged row's `issue_body_sha256`. It prints
  `ELZOO ISSUE BODY UPDATED #<n> sha256=<hash>`.
- **A failed update.** On a failed call or a different hash, the queue prints
  `ELZOO ISSUE BODY NOT UPDATED #<n>`, the exact command that repairs it, and the hash, and stops the
  run with a non-zero exit before the next pull request. The coordinator repairs the body, and
  `python3 scripts/check-roadmap.py --live` on `main` must pass before the next queue run.
- **At its start.** Before it takes any pull request, the queue runs its own copy of `python3 scripts/check-roadmap.py --live`, and refuses to start on a failure, naming each row. So a body left stale by a queue run that died between its merge and its PATCH is found before the next merge.
- **When the body changes.** The body changes only after the merge commit is on `main`, never before.
  The window between the merge and the read-back is the one inconsistency left, and the queue closes it
  or stops.
- **The docstring.** The docstring's "No ... issue closure" stays true. Add that it edits the body of an
  amended task's issue.
- **The fields.** The queue's pull-request fields gain `body`.

**5. Documents.**
- **`docs/development/13-coordinator.md`.**
  - In the publication steps: separate publications stay for new tasks, and for amendments of tasks
    that have no open pull request.
  - For a task with an open pull request: give the correction as a comment on its issue, and the worker
    applies it there.
  - Replace "After you edit an issue body, update the task file and the hash in one commit" by the two
    cases:
    - **A new task's issue** is created from its file before its publication pull request, as today.
      `--live` reads only rows on `main`, so the new row is not compared until it merges.
    - **An amended body** is edited only after the pull request that carries the new file and hash has merged: by the queue, for an amending task pull request; by the coordinator, for an amendment publication, immediately after the merge and before waiting for its push run. For each amended task: set the issue body to the merged file (`gh issue edit <n> -R balungpisah/elzoo --body-file <file at the merge commit>`), read it back, and compare its hash with the row. Then run `python3 scripts/check-roadmap.py --live` on `main`; it must pass before any queue run. Editing a body before the merge would make the queue's start-up check refuse every run until the publication merged.
    - **Before the merge**, `--live` on the publication branch fails exactly for the amended rows (their new hashes against the old bodies) and must pass for every other row; run `python3 scripts/check-roadmap.py` (without `--live`) as the branch's gate. Add this to step 3's "Before the merge" commands, and the body edit above as the first action of step 4.
    - **A forgotten edit** is found by the queue: its start-up `--live` check refuses and names the row. Edit the body then; nothing else is needed.
  - What to do when the queue prints `ELZOO ISSUE BODY NOT UPDATED`, or refuses to start on `--live`.
- **`docs/development/11-coordination-rules.md:48-59`.** Mark the old rule as superseded by this task,
  and point to `AGENTS.md` section 4.
- **`docs/development/10-symbolic-ci.md`.** The plan job's two new steps, the check's rules, and the
  queue's amendment check and issue-body update.

Paths:
- new: `scripts/check-task-amendment.py`, `scripts/test-task-amendment.py`;
- `scripts/merge-queue.py`, `scripts/test-merge-queue.py`, `.github/workflows/symbolic-check.yml`,
  `scripts/check-ci-runners.py`, `scripts/test-ci-runners.py`, `scripts/test-ci-change-class.py`;
- `AGENTS.md`, `docs/development/13-coordinator.md`, `docs/development/11-coordination-rules.md`,
  `docs/development/10-symbolic-ci.md`.

New external dependencies: none. Repository settings: none.

This task's own pull request must not amend its own task text. The queue that merges it is still
`main`'s old copy, which does not update issue bodies.

## Acceptance

1. **`python3 scripts/test-task-amendment.py`** passes. It builds scratch Git repositories with a plan
   file and task files, and has these cases:
   - **Accepted:**
     - a `task/ELZ-NNN` change of its own file below the Dependencies line, with the new hash, plus a
       code file;
     - the coordinator one-PR path (own file and own row added, with the hash);
     - a change with no task file and no job row;
     - a branch that is not `task/...` and changes no task file;
     - a branch that is not `task/...` and changes task files and job rows (a publication): `not a task branch`, exit 0; `scripts/test-merge-queue.py` shows the queue refuses that branch as today;
     - a change that only adds lines to `## Acceptance`: an amendment, with no
       `ELZOO TASK AMENDMENT CHANGES ACCEPTANCE` line;
     - a change that removes one acceptance line and changes one negative-control line: an amendment,
       with exactly those two `ELZOO TASK AMENDMENT CHANGES ACCEPTANCE` lines.
   - **Refused, each with its message:**
     - another task's file modified, added, deleted or renamed;
     - another task's job row changed in any field;
     - its own row changed in a field other than `issue_body_sha256`;
     - its own title line changed;
     - its own `- Dependencies:` line changed, with the row changed to match;
     - a hash that is not the file's SHA-256;
     - a file over 65,536 characters;
     - a change of only its own task file, the plan file and the views;
     - a second `- Dependencies:` line added above or below the old one; a `- dependencies:` line in another case.
2. **Negative control: a pull request that amends another task's file fails.** On this task's own branch, push one temporary commit that changes one sentence of another task's file. Record the failing run, then push a commit that reverts it (no force push). Two
   things then fail:
   - the hosted plan job's `check-task-amendment.py github` step, with the path;
   - a `scripts/test-merge-queue.py` case with the same diff: the queue refuses it before any merge
     call. The queue has no dry-run mode.
3. **Negative control: a pull request that changes a dependency line fails.** With one more temporary commit on this task's own branch, reverted the same way, change its own `- Dependencies:` line and its row together. `check-roadmap.py` passes, and
   `check-task-amendment.py` fails, naming the line. After both reverts, the head changes neither this
   task's file nor its row, as the rule above for this task's own pull request requires.
4. **Main's issue body and file agree right after the queue's merge.**
   - `python3 scripts/test-merge-queue.py` passes. With the fake API:
     - an amending pull request's merge is followed by exactly one PATCH of its issue, with the merged
       file's text, and one read-back;
     - a read-back with another hash makes the queue print `ELZOO ISSUE BODY NOT UPDATED` and stop
       before the next pull request;
     - no PATCH happens for a pull request without an amendment, or before the merge is confirmed;
     - an amending pull request without an `Amended:` line is refused before its merge;
     - a queue started while one merged row's live body differs from its hash refuses to start and names the row;
     - an amending pull request without the review line is refused; a review of the head that the queue's
       own update merge started from, in the same run, is accepted; one that removes an acceptance line without a cited coordinator comment is refused; one that only adds acceptance lines needs no comment;
     - a cited comment whose author is not the queue's login is refused the same way;
     - a head whose merge commit was pushed by another identity, or whose first parent is not the reviewed head, is refused although its tree equals the queue's would-be merge.
   - **The publication order is in the coordinator guide.** `docs/development/13-coordinator.md` holds,
     in step 3's "Before the merge" commands, `python3 scripts/check-roadmap.py` as the branch's gate and
     the statement that `--live` on the publication branch fails exactly for the amended rows, by
     design; and, as the first action of step 4, the body edit, read-back and `--live` run on `main`.
   - **After this task merges:** the coordinator records, on the issue of this task, the first queue run
     that merges an amending task pull request. It records the `ELZOO ISSUE BODY UPDATED` line and an
     exit 0 of `python3 scripts/check-roadmap.py --live` on `main` right after it.
5. **A task pull request with an amendment is not classified docs-only.**
   `python3 scripts/test-ci-change-class.py` passes, with new cases:
   - a change of `lib/elzoo/x.ex` plus its own task file and the plan file is not docs-only;
   - a change of `pieces/<family>/<name>/lib/x.ex` plus its own task file and the plan file is
     Piece-only;
   - both keep the gates of their code.

   Negative control, recorded and reverted: add `tasks/` handling that makes the first case docs-only.
   The test then fails.
6. **Guards.**
   - `python3 scripts/test-ci-runners.py` passes.
   - Negative control, recorded and reverted: remove the plan job's `check-task-amendment.py github`
     step. Then `python3 scripts/check-ci-runners.py` exits 1.
7. **Local gate.** Shared executable paths, scripts and workflow:
   - the guard tests above;
   - `python3 scripts/check-roadmap.py`;
   - `mix check --affected origin/main` (one database slot);
   - `git diff --check`.

   Report the commands and exit codes. Then the full hosted check on the exact head; the review that
   `AGENTS.md` section 6 requires (a full review: queue and rule); and the automated review pass, or its
   authorized replacement, before the merge queue.

Limits (write them in the pull request):
- Paths and outputs in the task text are prose and are not machine-checked. The reviewer refuses an amendment that changes them.
- The row's `acceptance` summary is not updated by an amendment (only `issue_body_sha256` may change); the task file and the issue body are the Contract.
- Between the merge commit and the queue's read-back, the live body still holds the old text for seconds. A failed update stops the queue, and the queue's start-up `--live` check finds a body left stale by a queue that died.
- Until ELZ-495 locks merges to the queue identity, a manual merge by an administrator bypasses the queue's own copy of the check.
- The coordinator one-PR path lets a `task/ELZ-NNN` pull request add its own file and whole row. The check cannot tell the coordinator from a worker; the rule that only the coordinator uses that path, and runs the queue, is what limits it.
- Twelve old rows (ELZ-001 to 008, 014, 025, 030, 349) have hashes equal to their live issue bodies but not to their files, which were edited after publication (ELZ-349 differs only in trailing whitespace). All are merged and closed, and the check compares only rows that a pull request changes.
