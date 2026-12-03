# ELZ-552 — merge queue: every task pull request needs a covering review record and a finished automated review before the merge

- Dependencies: ELZ-543, ELZ-544, ELZ-546

Closes #1329.

## Outcome and scope

A change of shared paths: the merge queue, its tests and the documents that describe it. It is never docs-only. It
takes the full/affected local gate and the full hosted check of `AGENTS.md` sections 1 and 5 for queue changes. No
Piece, index row or Piece Contract changes.

**Why these dependencies.** This task changes `scripts/merge-queue.py`, `scripts/test-merge-queue.py`, `AGENTS.md`,
`docs/development/10-symbolic-ci.md` and `docs/development/13-coordinator.md`. Each open task that changes one of these
is already in one chain through its own Dependencies line:
- ELZ-542 changes all of them except `AGENTS.md`.
- ELZ-463 changes `AGENTS.md` and the CI guide.
- ELZ-544 changes all five and builds the review judgement that this task reuses.
- ELZ-469 changes `AGENTS.md`.
- ELZ-495 changes all five.
- ELZ-543 changes the queue, its tests and the CI guide, and comes last in that chain.

The disjoint-paths rule of the coordinator guide does not let this task run beside any of them. A place before
ELZ-495 or ELZ-543 would need an amendment of their Dependencies lines and would delay the two hosted-lane repairs; a
place before ELZ-469 is impossible, because ELZ-544, which this task needs, comes first and ELZ-469 already depends on
it. At the end of the chain this task delays none of ELZ-469, ELZ-495 and ELZ-543. ELZ-546 (the roadmap
self-test) also comes after ELZ-543 and also changes `docs/development/10-symbolic-ci.md`, so one of the two must
follow the other. This task follows it, because that task is small and its text is already final.

Facts checked on `main` at `747fe9d8`. Confirm each when you start, after ELZ-543 and ELZ-546 have merged.
If one differs in substance, stop and ask.

- **What the queue checks today.** `scripts/merge-queue.py` reads no pull request comment for a review record (no
  `Reviewer:`, `Verdict:` or `no blocker open` in the file). Of the automated reviewer it checks nothing:
  - `await_required_checks` reads the required checks of `main` from branch protection (`check-hosted` and
    `gleam-hosted`) and waits for their check runs on the exact head;
  - it reads no commit status, so it does not read the automated reviewer's status, context `Devin Review`, set by
    `devin-ai-integration[bot]`;
  - it reads no review thread.

  `AGENTS.md` section 6 requires both the record and the automated reviewer's finished pass, with every thread
  resolved, before the queue starts. Today the coordinator and the queue clerk check this by hand.
- **Branch protection of `main`** (read through the API at `747fe9d8`): the required checks `check-hosted` and
  `gleam-hosted`, not strict; no required review; `enforce_admins` off; no merge restriction (#1329). ELZ-495 part 2
  ("Only the queue identity merges into `main`") has the coordinator set `enforce_admins: true` and restrict merges to
  the queue's login before the queue run that merges ELZ-495. That is the settings step named below.
- **ELZ-544 builds the review judgement** (its rule A, in the text of ELZ-544 as amended; confirm that the amendment is on `main` before you start), and the queue applies it only
  to a pull request that amends its task text:
  - a record is a comment by an owner, member or collaborator with a line beginning `Reviewer:`, `Reviewed:` or
    `Verdict:` anywhere, and it must parse completely (the five lines of `AGENTS.md` section 6 once each, full SHAs,
    one of the two verdicts); a comment with such a line that does not parse refuses the merge;
  - a reviewer identity is the author login together with the `Reviewer:` line;
  - each identity's records form a chain in posting order;
  - the merge needs one identity whose newest record says `no blocker open` at the head, with the mark
    `(code and amended task text)` on each record of its chain whose range changes the task file, and no identity
    whose newest record says `blockers open`.

  For an amending pull request, only the queue's own update merge of `main` counts as the reviewed head. A pull request
  without an amendment is not held to records.
- **Real records of this campaign.** Every record below is by an owner or member, starts with `Reviewer:`, has the
  five lines once each with full SHAs, and has one of the two verdicts:
  - **#1281:** two identities. A Claude identity with a full record at `4379ae13` and a second pass
    `4379ae13..f6ff437c`, both `no blocker open`; and a Gemini Carbon identity with a full record at `f6ff437c`,
    `no blocker open`.
  - **#1206:** two identities, each with a `blockers open` first pass:
    - Claude: full at `6952009d` `blockers open`, then a second pass `6952009d..7c30703f` `no blocker open`;
    - the worker then merged `main` and added commits;
    - Gemini Carbon: full at `cdba31cb` `blockers open`, then a second pass `cdba31cb..ef5796b4` `no blocker open`;
    - between `ef5796b4` and the merged head `d0549133` lie two merges of `main` by the worker. The second
      (`d0549133`) has an empty remerge diff. The first (`1e58d87c`) has a conflict resolution in `LEDGER.md` and
      `docs/plans/views.md` only: the generated files, resolved by taking `main`'s version and regenerating, as
      `AGENTS.md` section 3 says.
  - **#1193:** one identity, whose chain crosses a merge of `main` by the worker:
    - a second pass ends at `0f3dcb26`, and the next starts at `c5f7fb92` (at the merge, not at the previous end);
    - `c5f7fb92`'s first parent is `0f3dcb26`, its second parent is on `main`, and `git show --remerge-diff` of it is
      empty;
    - the newest record (`856759a6..76741f24`) says `no blocker open`;
    - the merged head `c299748d` is past `76741f24` by merges of `main` only.

  So records written to the five-line format pass the record rule. But a chain or a head that crosses a merge of `main`
  by anyone other than the queue has no exemption today: section 6 exempts only the queue's own merge within its run,
  and it says "Re-review only when the reviewed code changed". This task writes, as a new rule of section 6, that such
  a merge changes no reviewed code when it meets item 2's conditions. The exemption also covers a merge whose only
  conflicts were in the generated files, and a pass that starts at such a merge.

## The change

1. **The review judgement for every task pull request.** The queue applies the review judgement of ELZ-544 to every
   pull request from a `task/ELZ-NNN` branch, whether it amends its task text or not, before it starts or reuses
   evidence and again right before the merge. Refusal: "no review record covers the head: <reason>". The rule stays
   the one of ELZ-544: the record format, the identity, the chain, a covering identity, and no identity whose newest
   record says `blockers open`.
2. **The exemption for a merge of `main`, as a rule.** For a pull request that does not amend its task text, a merge
   of `main` into the branch needs no new record, whoever pushed it, when all of these hold:
   - it has two parents, its first parent is the earlier head, and its second parent is an ancestor of the canonical
     `main` at the time of the check;
   - `git show --remerge-diff --no-ext-diff --format= <merge>` is empty, or touches only the generated files
     `LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`. `AGENTS.md` section 3 has a worker resolve
     a conflict there by taking `main`'s version and regenerating them, and the hosted check on the exact head
     re-verifies them (`check-roadmap.py` and the Registry tests).

   The exemption applies in three places:
   - between the end of one record and the start of the next record of the same identity: the chain continues, and
     the next record may start at the earlier end or at an exempt merge reached from it;
   - between the newest record's end and the head;
   - over a sequence of such merges.

   Every other commit needs a record. For a pull request that amends its task text, only the queue's own update merge
   counts, and a pass starts at the previous record's SHA, as ELZ-544 states, and that stays. Add this rule to
   `AGENTS.md` section 6 as a new sentence after "Re-review only when the reviewed code changed", and to the CI guide.
   It applies to review records only. It does not change the automated reviewer's rule (item 3).
3. **The automated reviewer.**
   - **Its status.** Before the merge, the queue requires the commit status of context `Devin Review`, set by
     `devin-ai-integration[bot]` (a status of that context from any other setter does not count), with state `success`
     on the exact head. The one exception is section 6's: when the exact head is the queue's own update merge of this
     run (identified as ELZ-544 identifies it: the head that the queue reads right after its update-branch call, first
     parent the head it started from, second parent the `main` it merged, empty remerge diff), `success` on the head it started
     from counts. A merge pushed by anyone else needs the status on its own head, as section 6 asks of a pushed head.
     The queue reads every page of the commit's statuses and takes the newest status of that context whose
     `creator.login` is `devin-ai-integration[bot]`. The combined status is not used, because it shows the newest
     status of a context from any setter.
   - **Pending.** The queue waits while that status is `pending`, within its usual deadline.
   - **Replacement.** A status other than `success`, no status, or a status still `pending` when the queue's wait
     ends, is accepted only with a comment on the pull request containing the line
     `Automated review replaced: <full head SHA>` for the exact head. The coordinator posts it when it records the skip
     that section 6 asks for. This line is a new rule: add it to section 6 next to "The coordinator records on the pull
     request that the automated reviewer was skipped and why". It is an attestation, not an authentication: every actor
     posts under the same login, and the queue does not check section 6's 10-minute condition. The extra review itself
     is an ordinary review record under item 1.
   - Otherwise the queue refuses: "the automated reviewer's pass on the head is not finished".
4. **No unresolved review thread.** Before the merge the queue reads the pull request's review threads (GraphQL
   `reviewThreads`, every page). It refuses when any thread is not resolved: "an unresolved review thread: <URL>".
   Section 6 asks this for the automated reviewer's threads; the queue asks it of every thread, which is stricter and
   simpler.
5. **Pull requests already in review when this merges.** Nothing is asked of them that section 6 did not already ask.
   Their records were written to the five-line format, and the exemption of item 2 covers the merges of `main` that
   workers and clerks pushed. The coordinator guide says that a pull request whose records do not pass gets a new
   record of its head, not a rewrite of the old ones.
6. **Which pull requests.**
   - The queue already refuses a branch that is not `task/ELZ-NNN`. Publications and other coordinator pull requests
     keep their merge path of the coordinator guide, and nothing new is asked of them.
   - A pull request of the coordinator one-PR path is a task pull request (branch `task/ELZ-NNN`), and `AGENTS.md`
     section 1 already requires its review. It gets the same checks.
7. **Documents.**
   - `AGENTS.md` sections 6 and 7 say that the queue checks the record, the automated reviewer's status and the
     threads.
   - The coordinator guide replaces the manual check before each queue run with what to do when the queue refuses
     (post the missing record, post the replacement line after the extra review, resolve the thread).
   - The CI guide describes the checks.
   - Each states that the queue binds only merges that it makes. Without ELZ-495's settings step (branch protection of
     `main` with `enforce_admins: true` and merges restricted to the queue's login, ELZ-495 part 2), a merge by hand
     bypasses every check of the queue; with it in force, only the queue's identity can merge.
   - `scripts/merge-queue.py`'s docstring says the same.
   - `AGENTS.md` section 6 says that a reviewer's later pass repeats its `Reviewer:` line exactly, because the queue
     groups records by that line: a changed line starts a new reviewer, and the old one's newest verdict still counts.

Paths: `scripts/merge-queue.py`, `scripts/test-merge-queue.py`, `AGENTS.md`, `docs/development/10-symbolic-ci.md`,
`docs/development/13-coordinator.md`. New external dependencies: none. Repository settings: none (ELZ-495 owns them).

## Acceptance

1. **`python3 scripts/test-merge-queue.py` passes.** Its fake API serves comments, commit statuses and review threads.
   The commit-graph facts come from a real scratch repository with real merge commits. Each refusal below has its own
   test, and each test names the refusal message:
   - an unamended pull request with no record, with only a `blockers open` record, with a record that does not parse
     (named), with a gap in the chain, or whose newest record is on an older head reached by a commit that is not an
     exempt merge: refused;
   - an unamended pull request whose head is the reviewed head plus a merge of `main` by another identity, in each
     of these cases:
     - an empty remerge diff: accepted;
     - a remerge diff in the generated files only: accepted;
     - a remerge diff in any other file, including a generated file and one more: refused;
     - a first parent that is not the reviewed head: refused;
     - a second parent that is not on `main`: refused;
   - a chain that continues across such a merge, with the next pass starting at the earlier end or at the merge:
     accepted. The same across a merge with a conflict outside the generated files: refused;
   - an amending pull request: the rules of ELZ-544 unchanged (its tests pass unchanged). A merge of `main` by another
     identity is still refused there;
   - the automated reviewer:
     - `success` on the exact head: accepted;
     - `success` by another setter: refused;
     - `pending` past the deadline: refused;
     - `failure`, `error` or no status: refused, and accepted with the replacement line by the queue's login for
       that head;
     - the replacement line by another login, or for another head: refused;
     - `success` on the head that the queue's own update merge started from: accepted; the same with a merge of `main`
       pushed by another identity on top: refused;
     - a `success` by `devin-ai-integration[bot]` followed by a newer `failure` of the same context from another
       setter: accepted; a newer `pending` from the bot after its `success`: waits.
   - an unresolved review thread on a later page of threads: refused. All resolved: accepted;
   - a branch that is not `task/ELZ-NNN`: refused as today, before any of these reads.
2. **Real records.** A test copies the review comments of the merged pull requests #1281, #1206 and #1193 (bodies,
   authors and associations as the API returns them, kept in the test file) and judges each against the repository's
   own history, which holds those commits on `main`:
   - each is accepted at its merged head;
   - each is refused when its newest record's verdict is changed to `blockers open`.
3. **Negative controls**, each a temporary edit that is recorded and reverted:
   - accept an unamended pull request without calling the judgement: the tests of item 1's first bullet fail;
   - drop the remerge-diff condition of the exemption: the conflict-resolution test fails;
   - allow any file in a remerge diff, not only the generated ones: the "generated file and one more" test fails;
   - drop the setter check of the automated status: the other-setter test fails;
   - read only the first page of threads: the later-page test fails;
   - accept a replacement line from any login: its test fails;
   - drop the first-parent check of the exemption: the "first parent that is not the reviewed head" test fails;
   - drop the ancestor check of the second parent: the "second parent that is not on `main`" test fails;
   - judge only before the start, not again before the merge: a test that posts a `blockers open` record after the
     start fails;
   - do not wait on `pending`: a test whose status turns `success` during the wait fails.
4. **Every defined test runs.** The number of test methods defined in `scripts/test-merge-queue.py` (an AST count)
   equals the number that the run reports. Record both numbers.
5. **Local gate.** Shared executable paths (`AGENTS.md` section 5):
   - `python3 scripts/test-merge-queue.py` and the other guard tests of the plan job;
   - `python3 scripts/check-roadmap.py`;
   - `mix check --affected origin/main` (one database slot);
   - `git diff --check`.

   Report the commands and exit codes. Then the full hosted check on the exact head; the review that `AGENTS.md`
   section 6 requires (a full review: queue and rule); and the automated review pass, or its authorized replacement,
   before the merge queue. This task's own pull request is merged by the queue with these checks: its own records
   must pass them.

## Limits

Write them in the pull request.
- The queue binds only merges that it makes. Before ELZ-495's settings step is in force, or if it is undone, a merge by
  hand bypasses every check here.
- Records count by `author_association`; the workers and the coordinator post under the same login, so the record
  rule stops outside authors only. A record edited after it was posted counts as it reads now.
- The replacement line is trusted as the coordinator's statement. The queue cannot tell who of the actors under one
  login posted it, nor whether section 6's waiting time had passed.
- The automated reviewer is identified by the setter of its status, `devin-ai-integration[bot]`. If its app or context
  name changes, the queue refuses until the code follows.
- The exemption of item 2 trusts an empty remerge diff, or one in the generated files that the hosted check
  re-verifies: such a merge adds no change of its own to reviewed code. It does not judge whether the merged `main`
  changes the meaning of the reviewed code.
