# ELZ-580 — CI: admit a newly published one-PR task through its own review and issue checks

- Dependencies: ELZ-552

Closes #1463.

## Contract and scope

A coordinator-owned one-PR implementation that adds its own previously absent task file and published job row can
enter the merge queue when its structural checks, new-publication provenance, live issue agreement and required
review all pass. The PR may omit the `Amended:` line or use `Amended: none`. A change of an already published task
still needs the existing amendment record, marked review chain and coordinator decision for a narrowed acceptance
item. Preserve all other queue admission, evidence, current-base, freeze and merge requirements. No Piece, index or
repository settings change.

ELZ-552 follows ELZ-546 and changes the queue, its tests and the guides. It generalizes review enforcement to every
task pull request, including the one-PR path, and defines its ordinary review coverage. ELZ-580 follows ELZ-552.
Confirm the facts and the final ELZ-552 review/admission implementation on main after it merges. Reuse that review
gate; do not add an independent or weaker substitute. If a fact differs in substance, stop and ask.

Facts checked on main at 194efff9, before ELZ-552:

- Issue #1463 records a coordinator one-PR-path implementation whose new file, new row's hash and live issue body
  agree, but the queue refused its `Amended: none` before checking the live issue.
- `scripts/check-task-amendment.py` distinguishes a new row by the own task ID being absent from both canonical
  current base and merge base and the named file being absent from both. It validates the own filename, positive
  issue number unused by every row on either base, other rows/files unchanged, title, strict Dependencies line,
  text and matching body hash. Only a successful check returns `kind="amendment", new_row=True` with no removed
  acceptance. Its existing result kind and marker also drive the queue's post-merge issue verification.
- `scripts/merge-queue.py`'s `amendment()` calls the trusted checker both before selecting evidence and at the final
  fresh-head admission. It requires nonempty `amended_items` and the amended-text review before calling
  `one_pr_issue()` for a new row. The latter checks the issue is open, is not a PR and has the row's title and
  the task-file body digest. That is current content agreement, not evidence of historical newness.
- `reviewed()` passes a task-file-change predicate to `judge_reviews()`. The pure review-chain judge checks
  authorized records, head coverage, unbroken passes and outstanding blockers, and requires the special mark for
  ranges that change previously published task text. ELZ-552 generalizes this judge and adds the automated review
  and thread checks. Preserve its final definitions of coverage and the exempt merges.
- The complete queue fixture `TaskAmendment.one_pr_head()` uses the amended-task body and marked review defaults,
  so its positive test misses #1463. Its post-merge tests already require VERIFIED/NOT VERIFIED and no PATCH.

## The change

**1. Structural boundary.** Use the trusted checker's validated `new_row` distinction in the queue. The own ID and
file must be absent from both the actual current base and the merge base; the file must be a new regular file with
the own ID in its path; the row's issue number is positive and unused in both base plans. The own ID must equal the
branch task ID, and the new row's title and the file's first title line must begin with that exact ID followed by
` — `. Keep the other-row and other-file checks, text rules, and body hash checks. A refused checker result always
refuses, before considering any new-row review treatment. Keep the result kind, flag and existing markers for
the plan and post-merge consumers. Strengthen the existing checker where the ID/title binding is required.

**2. Provenance.** The coordinator creates a fresh issue from the new task file, with no `task` label, and decides
that it has never been used for another report or publication. Before the API claim and opening the PR, the
coordinator posts an issue comment with the exact line `One-PR publication: ELZ-NNN, freshly created without task label`.
The PR body includes `One-PR: <URL of that issue comment>`. The attestation identifies the task and immutable
issue, and is separate from the current file digest, which must match the live body at each admission.
That permits a later review fix to the new file only when the live body and plan hash are also updated and the
normal review chain covers it.
Posting the attestation before the API claim is the coordinator's procedural obligation. The queue verifies the
GitHub issue, comment and PR chronology below, which establishes the attestation by PR creation time but cannot
verify the branch-claim time.

The queue verifies the following from GitHub's API, both at the initial admission and on the fresh PR before the merge:

- The issue creator and attesting comment author are the coordinator identity (the queue login, as for the existing
  coordinator-comment check). The comment belongs to that exact issue in this repository and contains the exact
  own-ID line. The valid GitHub timestamps place issue creation no later than the attestation, and the attestation
  no later than PR creation; require the comment's update timestamp to equal its creation timestamp.
- The current issue is open, not a PR, has no `task` label, has the exact own-ID title and its body hash matches
  the checked file/row. A complete read of the issue's GitHub event history (all pages) must show no title rename
  and no prior `task` label addition. Unreadable, incomplete or malformed required evidence refuses. Use the
  existing trusted API identity and pagination conventions; verify the title prefix and label name literally.
- Current content, event history and timestamps provide these checks, not a complete proof of the issue's historical
  use. Historical freshness and eligibility remain the coordinator's explicit decision before publication.
  A reused issue must not receive the attestation. The queue trusts this decision by the same coordinator identity
  as other coordinator attestations; it makes no stronger authentication claim.

Document the new record and the pre-claim decision in AGENTS.md and the coordinator guide. Before this task merges,
resolve any already-open coordinator one-PR PR that would lack the pre-publication record. Do not add an exemption
for old or unverified issues. The coordinator retains the eligibility decision for the one-PR path.

**3. Review and merge.** A valid new row uses the ordinary ELZ-552 independent review chain and automated-review/thread
requirements. No previously published task text was changed, so the special `(code and amended task text)` mark
and a nonempty `Amended:` item are unnecessary on this path. The ordinary review covers the whole new file and
code, and a successive review covers later changes to them. Keep ELZ-552's exact-head and exempt-merge definitions,
chain continuity, authorized-reviewer, blocking-verdict and automated-review rules. The existing-task amendment
path retains the nonempty `Amended:` requirement, marked review and acceptance-decision protections. Ordinary PRs
with no checked task text keep ELZ-552's behavior.

Keep both admission calls, including final fresh checks of the live issue, provenance and review before the merge.
After a confirmed merge, keep the new row's issue body read-back and digest verification, without a PATCH.
Preserve stop-on-unconfirmed-merge, failed evidence and failed read-back behavior; a real amendment keeps its
existing update/read-back path. Update the queue's introductory documentation and CI guide to describe the two
routes and their distinct review, provenance and body-record rules. The coordinator's one-PR eligibility remains
that of AGENTS.md.

Paths: `scripts/check-task-amendment.py`, `scripts/test-task-amendment.py`, `scripts/merge-queue.py`,
`scripts/test-merge-queue.py`, `AGENTS.md`, `docs/development/10-symbolic-ci.md` and
`docs/development/13-coordinator.md`. New external dependencies: none.

## Acceptance

1. Complete queue-process regression on a real scratch Git repository behind the existing fake, with a new own
   task file, published job row, matching fresh open issue and valid provenance record, hosted evidence and an
   ordinary authorized independent review reaching the head. Exercise both absent `Amended:` and
   `Amended: none`. Both reach one merge, confirm the merged digest, emit `ELZOO ISSUE BODY VERIFIED`
   and perform zero issue PATCH calls. An ordinary successive unmarked pass over a change of the new file and
   matching live body/hash is accepted when all other evidence holds.
2. The ordinary new-row route refuses missing, stale or broken review coverage, an unauthorized reviewer,
   an outstanding blocker and a fresh blocker at final admission. Keep ELZ-552's automated-review and unresolved
   thread refusals. In each refusal assert the expected diagnostic and no merge or issue PATCH.
3. The structural boundary refuses through the complete queue path when the supposed new ID or file exists
   on either base, when the candidate replaces or renames an existing task file, when its issue belongs to
   another row on either base, when its title prefix names another ID, or when any unrelated task/file/row
   changes. Supply a matching live body and ordinary review so admission cannot fail merely for their absence.
   Assert the particular structural refusal (or the actual existing-task amendment requirements for an existing
   own row) and no merge or issue PATCH. Keep the existing structural unit tests.
4. The new path refuses a mismatched live body, title, wrong plan-file digest, closed/non-issue, missing/malformed
   or wrong-issue attestation, attestation by a different author, issue created by a different identity,
   attestation posted or edited after PR creation, or unreadable required history. A currently matching issue
   with a prior rename or prior `task` label addition refuses, even when the label is currently absent. A
   previously used issue without a valid fresh-publication decision refuses. A current `task` label refuses.
   The final fresh admission refuses a body, label or provenance change during the evidence wait. Assert the
   particular refusal and no merge/PATCH.
5. A real existing-task amendment with no nonempty `Amended:` remains refused even with a marked review; an
   existing-task amendment with a nonempty `Amended:` and an unmarked task-file review remains refused.
   Existing narrowed-acceptance decisions, structural checks and ordinary non-amending review are unchanged.
   The existing new-row read-back and unconfirmed-merge tests still pass with NOT VERIFIED, zero PATCH and stop;
   real-amendment update/read-back and stop tests still pass.
6. Negative controls, each temporary, recorded and reverted: restore the old unconditional nonempty amendment
   requirement and show the valid new-row regression fails; omit the new-row live body check and show the
   mismatched-body regression fails; omit its provenance requirement and show the missing-attestation regression
   fails; omit the own-ID/title binding and show its refusal regression fails; omit a current-base absence or
   other-row issue uniqueness check and show its corresponding complete-queue refusal regression fails.
   The ordinary-new-row path must still be held to review coverage. The missing-review regression fails under
   a temporary exemption from that check. Temporarily omit the existing-task nonempty amendment-item requirement,
   and separately its amended-text mark requirement; the respective existing-task refusal regressions fail.
   Each failure must be the corresponding expected behavior, not a setup error.
7. `python3 scripts/test-merge-queue.py`, `python3 scripts/test-task-amendment.py`, relevant CI guard tests,
   `python3 scripts/check-roadmap.py`, `python3 scripts/check-claims.py` and `git diff --check` pass.
   The local shared-executable check is `mix check --affected origin/main` (one database slot); under the current
   AGENTS.md section 5 its run is optional, and the full exact-head hosted check is required. Record any attempted
   local gate and exit or host limitation. Require the full focused task controls, full independent CI/queue review,
   automated review and merge queue.

## Limits

The checker does not decide whether prose changes satisfy the Contract, whether a task is eligible for the
coordinator-owned one-PR path, or whether a coherent issue has an earlier historical use outside the visible
GitHub evidence. Independent review and the explicit coordinator decision retain those responsibilities.
