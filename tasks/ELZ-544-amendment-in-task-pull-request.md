# ELZ-544 — flow: a task pull request may amend its own task text, under a check that limits it to that text and its hash, and the queue updates the issue body at the merge

- Dependencies: ELZ-542, ELZ-463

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
- This task merges after ELZ-463, which also changes `AGENTS.md` and `docs/development/10-symbolic-ci.md`.
- **ELZ-469 and ELZ-495** merge after this task: their amendments, published with it, add it to their
  `- Dependencies:` lines. ELZ-469 also changes `AGENTS.md`; ELZ-495 also changes `AGENTS.md`, the
  workflow, the runner guard, the queue and the CI and coordinator guides. **ELZ-543** (the root-a
  shards) follows through ELZ-495.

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

The rules apply to a pull request whose branch is `task/ELZ-NNN`, with three digits, or more without a leading zero
(the queue takes the same pattern; it took exactly three before). A branch that starts with `task/` and does not match
is refused. A pull request from any other branch
is outside this check: it prints `ELZOO TASK AMENDMENT: not a task branch` and exits 0. Such pull requests
are publications and other coordinator pull requests, merged by the coordinator under the publication
rules of the coordinator guide. The queue already refuses a branch that is not `task/ELZ-NNN`.
- **Only its own task file.** Among `tasks/`, only the file that `main`'s job row of `ELZ-NNN` names in
  `paths` may change. The coordinator one-PR path of `AGENTS.md` section 1 may also add that file when
  the base has no row for `ELZ-NNN`, and only as a new file: its path is `tasks/ELZ-NNN-<slug>.md`, it exists
  neither at the base nor at the merge base, its line 1 is `# ` and the row's `title`, and the new row's `issue`
  is a positive integer that no other row has. Before the merge, the queue requires that issue to be an open
  issue, not a pull request, whose title is the row's `title` and whose body is already the new file (the
  coordinator creates the issue from the file first, as for any new task); the queue never sets the body of a
  new row's issue. Any other added, deleted, renamed or modified file under `tasks/` is refused, with its path.
- **Only its own hash.** In `docs/plans/release-plan.json`, every `jobs` row other than `ELZ-NNN`'s is
  byte-for-byte unchanged. Compare each row as canonical JSON (`json.dumps(sort_keys=True)`), so that `901` and `901.0`, or `1` and
  `true`, differ; keep the same row order; and refuse a plan file with a duplicate key. `ELZ-NNN`'s row may
  change only `issue_body_sha256`. In the one-PR path the row is new. Other fields of the plan file
  (`entries`, gates, and so on) are not this check's subject: the Piece flow and `check-roadmap.py` keep
  checking them.
- **What text may change.** In its own task file, line 1 (the title, equal to the issue title and to the
  row's `title`) stays byte-equal to the base. The file is read as UTF-8 at one boundary:
  a line break other than `\n` (each one that Python's `str.splitlines` knows: CR, VT, FF, FS, GS, RS, NEL,
  U+2028, U+2029) and a control character other than tab are refused, with the line number, so that every
  reader (`check-roadmap.py`'s `read_text`, CommonMark, GitHub) sees the same lines.
  The machine truth is strict and positional. Exactly one line of the file matches `check-roadmap.py`'s own
  pattern, `^- Dependencies: (.+)$` (the line that it reads; on `main` every task file has exactly one, on its
  line 3 to 9). That line reads `- Dependencies: none` or `- Dependencies: ELZ-NNN, ELZ-NNN` exactly, names
  the row's `dependencies` in order, and, with every line from the title to it, is byte-equal to the base. A
  line that only looks like the Dependencies line has no machine effect.
  As a second line of defence for a human reader, a line that reads as a Dependencies line is refused. After
  character references are decoded and HTML tags, link targets, brackets and backslashes are removed, after NFKC
  without format characters or combining marks, and after leading markup (`# > | * _ ~`), list markers, whitespace
  and emphasis, such a line starts with a twelve-letter label that reads `dependencies` (at least eight ASCII
  letters equal at their places in any case, every other place a non-ASCII letter) or a ten-letter label that
  reads `dependency` (at least seven), then optional whitespace (a space separator or a tab), then a colon: `:`
  or one of `：`, `∶`, `꞉`, `﹕`, `︓`, `ː`, `։`. A line with no leading marker counts only when its first letter is
  a capital or non-ASCII, and a line that starts with a code span does not count. Each of the 531 task files on
  `main` has exactly one such line, its own Dependencies line. Everything below the Dependencies line may change.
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
  `ELZOO TASK AMENDMENT CHANGES ACCEPTANCE: <line>`. The lines are read as a reader of the rendered issue
  sees them: a line inside a fenced code block is not visible, so an acceptance line put inside one counts
  as removed and is printed. Only one fence form is read: a line of three or more backticks at column 0 (an
  info string without a backtick allowed), closed by the same backticks alone. Outside such a fence the
  file is refused, naming the line, when a line is fence-like in any other way (indented, after a tab, a
  list or quote marker, tildes, a closing line with anything after it), when a fence is left open, when a
  line's text starts with `<` after its indent and any list or quote markers (an HTML block such as a pre
  block makes a fence literal), and when a line holds an HTML comment marker or a details or summary tag
  anywhere, also inside inline code, after NFKC normalisation, removal of format characters and combining
  marks, and case folding. These are the comment markers and the tags, which a task file shows only inside
  such a fence:

```text
<!--  -->  <details>  </details>  <summary>  </summary>
```

  No code span is read: a reader of the full Markdown rules keeps missing cases (escaped backticks,
  look-alike accents, comments that open and close again), and a refusal hides nothing. Each line is read
  in one linear pass, never by a regex that can backtrack. An added line is not printed.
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
  body to hold an `Amended:` line with at least one item. The line has one strict ASCII form, `Amended: <item>`
  at the start of a line, read over every line break that `str.splitlines` knows; one item per line, and the
  line repeats for each item; anything else is not an `Amended:` line. An item that reads `none` (after NFKC,
  without format characters, in any case, with a final dot) is no item. Otherwise it refuses: "amended task
  text without an Amended: line".
- **The queue checks the review record.** When the check reports an amendment, the queue requires review records that reach the exact head (rule A). A record is a pull request comment by an owner, member or collaborator of the repository (its `author_association`) with a line beginning `Reviewer:`, `Reviewed:` or `Verdict:` anywhere. It must parse completely: the five lines of `AGENTS.md` section 6 once each, a non-empty `Reviewer:` line, a `Reviewed:` line `<SHA>[ (code and amended task text)]` or `<second|third|...> pass <SHA>..<SHA>[ (code and amended task text)]` with full 40-character SHAs, and the verdict `no blocker open` or `blockers open` exactly; a comment with such a line that does not parse refuses the merge and is named by its URL. A reviewer identity is the comment's author login together with its `Reviewer:` line. Each identity's records form a chain in posting order: a full record, then passes whose start is the end of that identity's previous record (after a merge of `main`, still that record's SHA, not the merge); records with `blockers open` are part of the chain; a later full record starts a new chain, and the earlier records then no longer count; a gap or a reordering breaks the chain. An identity covers the head when its chain is unbroken and its newest record reads `no blocker open` and ends at the exact head (or at the head that the queue's own update made it from, below). A record whose range changes the task file (for a full record, from the merge base with `main` to its SHA) counts for the amendment only with the mark `(code and amended task text)`. The merge needs at least one identity that covers the head with the mark on every record of its chain whose range changes the task file, no identity whose newest record reads `blockers open`, and no unmarked pass over a range that changes the task file in any identity's current chain, broken or not; an identity whose newest record reads `no blocker open` on an older head neither helps nor blocks. The queue holds only an amending pull request to these records; a pull request without an amendment is merged as before. A head that the queue itself made in this run counts as the head it started from, as `AGENTS.md` section 6 already says for a review, only when all of these hold: its SHA is the head that the queue reads from the pull request right after its own update-branch call in this run (`gh pr update-branch` returns no SHA), recorded with the head it started from and the `main` SHA read just before the call; its first parent is the head that the review record names; its second parent is the `main` commit that the queue merged; and `git show --remerge-diff --format= <head>` is empty. Any other head (a merge pushed by anyone else, or one with a conflict resolution) needs its own review record. Otherwise it refuses: "amended task text without a review of it".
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
  - **What changes.** Only below the `- Dependencies:` line. The lines from the title to it stay as they are,
    and it stays the file's one and only Dependencies line, in the strict form. `issue_body_sha256` is set to
    the SHA-256 of the new file, in the same pull request (the check reads its net change).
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
    `Reviewed: <SHA> (code and amended task text)`, with the full 40-character SHA, and covers that exact head.
    A second pass reads `Reviewed: second pass <SHA>..<SHA>`, with both SHAs in full, and adds
    ` (code and amended task text)` when the text changed in its range. The Findings line names each passage
    it accepts or refuses, and the one `Verdict:` line reads `no blocker open` or `blockers open`. A pass
    (`second pass`, `third pass`, ...) starts at the end of the reviewer's previous record, also after a merge of
    `main`. A comment with a line beginning `Reviewer:`, `Reviewed:` or `Verdict:` is a record. The queue refuses an
    amending pull request when a record does not parse, when the newest record of any reviewer reads
    `blockers open`, when no reviewer's chain reaches its exact head with the amended text marked, or when an
    unmarked pass changes the task file (part 2). After the last review, nobody but the queue merges `main`
    into the pull request.
  - **Later changes.** A text change after the reviewed SHA is a change of reviewed code: it gets the
    second pass. The automated reviewer and the hosted checks run on the head that carries the amendment,
    because the amendment is committed before the ready mark.
- **Section 7.** Add: "After it merges a pull request that amended its task text, the queue sets the
  issue body to the merged task file (a new task's issue of the one-PR path is only verified: its body must
  already be the new file before the merge)." Add the step before each queue run:
  `git fetch origin && git checkout --detach origin/main`.

**4. The queue updates the issue body (`scripts/merge-queue.py`).**
- **After the merge.** After it confirms a merge (`state` `MERGED`, the merge SHA), and only when part 1
  reported an amendment, the queue reads the task file at the merge SHA (`git show <merge>:<path>`). It
  sets the body of the row's `issue` with one API call:
  `PATCH repos/balungpisah/elzoo/issues/<n>`, with a JSON body field of the file's text, sent as an input
  file (`gh api -X PATCH ... --input <file>`), not as an argument (a new row's issue of the one-PR path is
  not set: the queue only reads it back and prints `ELZOO ISSUE BODY VERIFIED #<n> sha256=<hash>`, or
  `ELZOO ISSUE BODY NOT VERIFIED #<n>` and the repair when the read-back differs, and stops as below). The
  expected hash is the merged row of the task's own ID, never a row found by its issue number. It reads the
  body back and compares its SHA-256 with the merged row's `issue_body_sha256`. It prints
  `ELZOO ISSUE BODY UPDATED #<n> sha256=<hash>`.
- **A failed update.** Once the merge call of an amending pull request was issued, any failure (an error of
  the call, an unconfirmed merge, a failed read of the pull request, a failure while it prints the merge
  evidence, a local error such as `OSError`) counts as a failed update (on the one-PR path the line reads
  `NOT VERIFIED` instead of `NOT UPDATED`). On a failed call or a different hash,
  the queue prints
  `ELZOO ISSUE BODY NOT UPDATED #<n>`, the exact command that repairs it, and the hash, and stops the
  run with a non-zero exit before the next pull request. The coordinator repairs the body, and
  `python3 scripts/check-roadmap.py --live` on `main` must pass before the next queue run.
- **At its start.** Before it takes any pull request, the queue requires that its checkout is the current `main` (its `HEAD` equals the API's `main`) with no local change to a tracked file, because `--live` reads that checkout's plan; the coordinator runs `git fetch origin && git checkout --detach origin/main` before each run. It takes an exclusive lock file in the common Git directory of its checkout, so that a second run on the same repository refuses to start; the kernel releases the lock when the run ends, also after a crash, so the file needs no clearing, and nobody deletes it while a run may hold it. Then it runs its own copy of `python3 scripts/check-roadmap.py --live`, and refuses to start on a failure, naming each row. So a body left stale by a queue run that died between its merge and its PATCH is found before the next merge.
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
    applies it there; except a correction of its title, its Dependencies line or any line above it, its
    paths or its outputs, which stays a publication (with `--title` in the body edit when the title
    changes), after which the worker merges `main` into its branch.
  - After the last review of an amending pull request, nobody but the queue merges `main` into it.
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
     - a second `- Dependencies:` line added above or below the old one; a `- dependencies:` line in another case;
     - a Dependencies line that is not in the strict form, or names the row's dependencies in another order, or a
       change of any line from the title to it (an inserted line, the line moved, the line put in a comment);
     - each line break other than `\n` that `str.splitlines` knows, and a control character, in its own file;
     - a line that reads as a Dependencies line (another list marker, a heading, a quote, a table row, a plain
       line, a no-break space, a look-alike letter, a combining mark, bold markup, a format character);
     - a one-PR row that names another task's file, a file outside `tasks/`, a file that exists at the base,
       another row's issue, or an issue that is not a positive integer; a one-PR file whose line 1 is not the
       row's title; a branch under `task/` that does not match, or a padded ID;
     - a plan file with a duplicate key;
     - a fence other than backticks at column 0 (tildes, indented three spaces, four spaces, after a tab, in a
       list item, after a list marker, in a block quote, a backtick in the info string), a fence-like line inside
       a fence that is not its closing line (a shorter or longer delimiter, the other character, a four-space or
       quote-prefixed delimiter, a delimiter with a no-break space, text or spaces after it), and a fence left
       open (naming its opening line);
     - a line that starts with raw HTML: a pre block around a fence, a comment line, a details element,
       indented, after a list or quote marker, after a tab;
     - outside a fence, an HTML comment marker or a details or summary tag anywhere on a line: an acceptance
       line put inside a comment, a comment within a line, a closing marker alone, a details element or a
       closing summary tag within a line, a comment opener in inline code, after an escaped backtick, between
       fullwidth grave accents, a fullwidth or small look-alike less-than sign, a format character inside the
       opener, comments that open and close again on one line, and upper case.
   - **Accepted, with an acceptance line printed:** an acceptance line put inside a column-0 backtick fence (with
     or without an info string). Accepted with no existing acceptance line printed (each an addition that
     leaves the existing acceptance lines intact): comment markers and details tags inside an added fence, and
     inline HTML within an added line that is no comment marker and no details or summary tag.
   - **Read in linear time:** fourteen adversarial lines (thirteen of about 60,000 characters and one short:
     thematic breaks, list and quote markers with spaces and tabs, a long digit run, `<` and spaces, many `<`,
     backticks, many comment openers, many closed comments, many tag openers, many details tags) are each read
     in under one second.
   - **Queue cases** (`scripts/test-merge-queue.py`): an `Amended:` line in another form, empty, or `none`, with
     each line break that `str.splitlines` knows, is refused; a review record by an author who is not an owner,
     member or collaborator, with the verdict `blockers open`, with a newer `blockers open` record of the same
     reviewer, with a range that is not a second pass, a short SHA, a gap in the chain, or no pass over the
     amended text, is refused; a one-PR issue that is a pull request, closed, with another title or another body
     is refused before the merge, and a right one is verified and not set; an unconfirmed merge of an amendment,
     an error of the merge call or of the following read, an `OSError` or a failed evidence line after the merge
     stop the run, also with `--continue-on-failure`; a checkout that is not the current `main`, or has local
     changes, refuses to start (on a real checkout, after a crash between merge and update and after a good
     update); a second run under the lock refuses to start; the body of 65,536 three-byte characters is sent as
     an input file; the queue-made head is read from real merge commits (clean, with a conflict resolution,
     with another first parent, pushed by another identity); the review judgement over a table of hand-made
     record sets (the normal two-pass flow with a `blockers open` first pass, a third pass, two reviewers in
     each combination of verdicts and heads, the same `Reviewer:` text from two logins, a gap, a reordering, a
     later full record, an unmarked pass over a range that changes the text, records that do not parse) and,
     on real commits, the normal two-pass flow and an unmarked pass over a second rewrite; and a pull request
     without an amendment whose head is a merge of `main` by another identity, merged without review records.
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
- An added sentence or other markup can still neutralise an acceptance item without removing a visible line ("item 2 no longer applies", a `<div hidden>`, a `<del>`): only the reviewer sees it.
- A line that looks like the Dependencies line in a way that the reading rule does not catch (for example `- Depends on: ELZ-999`, `- Dependencies - ELZ-999`, a lower-case plain line, or a label with fewer than eight ASCII letters in place, that is five or more look-alike letters) changes nothing that a machine reads; the reviewer sees it as an added line of the change.
- Review records count by `author_association`, so they stop outside authors only: the workers and the coordinator post under the same login. A blocker written as free prose, with no line beginning `Reviewer:`, `Reviewed:` or `Verdict:`, is not seen by the queue; it is the coordinator's to act on.
- Any changed path other than the own task file, the plan file and the views counts as work for the text-only rule, `LEDGER.md` included.
- The plan job runs the pull request's own copy of the check and the guard; only the queue's copy, on the coordinator's checkout of `main`, decides the merge.
- The queue's lock covers runs on one repository on one host, not runs on other hosts.
- A task whose Dependencies line is not in the strict form cannot be amended in its pull request: its correction is a publication. On `main` 35 task files have such a line: 27 have no plan row, and the 8 published rows among them have no open issue.
- A review record edited after it was posted counts as it reads now: the queue cannot tell an edit, and any holder of write access can edit a comment.
- Twelve old rows (ELZ-001 to 008, 014, 025, 030, 349) have hashes equal to their live issue bodies but not to their files, which were edited after publication (ELZ-349 differs only in trailing whitespace). All are merged and closed, and the check compares only rows that a pull request changes.
