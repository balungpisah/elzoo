# ELZ-554 — flow: a text-only pull request (task texts and their plan files) merges on its own green check and review, without waiting for a green `main`

- Dependencies: ELZ-542

A process change approved by the owner on 2026-12-03, about 13:50 UTC, in the owner's words: "i agree with
that. change the repo rule and ensure no competing rule remain". The decision is not open.

## The rule

A **text-only change** is a pull request whose every changed path is a file under `tasks/`, or one of
`docs/plans/release-plan.json`, `docs/plans/views.md` and `docs/plans/dependencies.mmd` (the files that step 3
of the index files regenerates from them), and each entry's modes are `100644` or `000000` (an added or deleted
file); nothing else. `registry/catalogue.json` and `LEDGER.md` are not in
the set: a publication that adds or edits a catalogue row is not a text-only change and keeps today's rules.
Why: the catalogue is read by the Registry and the root tests, and `LEDGER.md` is generated from it; the short
check of a planned-only publication (ELZ-277) runs no Registry test, so its own classifier reading stands in for
them. A merge on a red `main` would rest that change on an unverified `main`. Task texts and plan files reach no
code, export or test except `scripts/check-roadmap.py`, which the short check runs.

A text-only change may merge as soon as its own checks on its exact head are green and its independent
review is complete. It no longer waits for the newest push run of `main` to be green, and a red push run of
`main` does not freeze it.

Unchanged for a text-only change: the independent review (`AGENTS.md` section 6); one publication or
amendment pull request open at a time; `behind_by` `0` (merge `main` first); no merge while a merge-queue run
is in progress; the coordinator merges. Every other pull request (code, CI, other documents, planned-only
publications that change the catalogue) keeps its rules unchanged.

"No competing rule remains": every place that states or enforces the old wait for a text-only change changes
in this task's pull request.

## Outcome and scope

A change of shared paths: `AGENTS.md`, the coordinator guide, the CI guide, the queue and the classifier, in
one task, because the rule and its enforcement must land together. It is never docs-only. It takes the
full/affected local gate of `AGENTS.md` sections 1 and 5 for a queue change and the full hosted check. No
Piece, index row or Piece Contract changes.

**Order.** ELZ-542 (#1319) merges first: it also changes `scripts/merge-queue.py`, `scripts/test-merge-queue.py`,
`docs/development/10-symbolic-ci.md` and `docs/development/13-coordinator.md`. Build on `main` after it; the line
numbers below are those before it and move with it. This task merges before ELZ-463, whose amendment, published
with this task, adds it to its Dependencies line; ELZ-469, ELZ-495, ELZ-543, ELZ-544, ELZ-546 and ELZ-552 follow
through ELZ-463.

Facts checked on `main` at `9ec01229`. Confirm each when you start; if one differs in substance, stop and ask.
Line numbers are those of that commit.

**Statements and checks of the old wait, and what changes:**

1. `docs/development/13-coordinator.md:66-96`, step 3: the three commands, "The third command must print
   `completed success` ... do not merge. Wait for a green `main`." — **changes.** The third command and its
   bullet apply only to a publication that is not a text-only change. A text-only publication or amendment
   merges when the second command prints `0`, its own check on the exact head is green, its review is
   complete and no queue run is in progress; the merge command (`--match-head-commit`) is unchanged. Lines
   83-89 ("This is stricter than the freeze rule ...") are scoped the same way.
2. `docs/development/13-coordinator.md:97-103`, the exception for a repair task on a red `main` (ask the owner,
   "the rule above would block it") — **changes.** A repair-task publication that is a text-only change
   merges under the rule above with no owner question. The exception, with its owner question, stays only for
   a repair publication that is not a text-only change.
3. `docs/development/13-coordinator.md:104-110`, step 4 (add the label `task` only after the push run of the
   merge commit is green; the repair task's label at once) — **unchanged** in substance; this is a wait for
   the label, not for the merge. The reference to "the exception" is reworded to name the repair task.
4. `docs/development/13-coordinator.md:111-122`, **Levels**: "Publish a task as soon as ... the third command
   of step 3 above prints `completed success` for the current `main`" and "If the run is red, do the repair
   below first" — **changes**: a text-only publication does not wait for that; a publication that is not
   text-only still does.
5. `docs/development/13-coordinator.md:192-195`, repair of a red `main`, step 4 ("Publish the repair task as
   the exception in step 3 above says") and step 5 (wave-1 advance approval: "approves publication and merge
   of the one repair task through the exception above" and "Keep unrelated merges frozen until the current
   `main` push run is green") — **changes**: step 4 points to item 2 above; step 5 keeps the repair-attempt
   limits and says that a text-only change is not an "unrelated merge" that stays frozen.
6. `AGENTS.md:487` (section 7): "A red push run on `main` freezes all merges except the classified repair
   path in the coordinator guide." — **changes**: "... except a text-only change (below) and the classified
   repair path ...". Section 7 gains the definition and the rule of "The rule" above, in a few lines, with a
   pointer to coordinator step 3.
7. `AGENTS.md:489`: "Keep the coordinator's main-green guards and merge paths unchanged" — **changes**: the
   guards stay, except that a text-only change does not wait for them (section 7). The earlier sentence of the
   same line, "A docs-only short check also requires local docs-only classification and a completed green push
   run on the first parent", states the push-run skip of item 14, which stays; it **changes** so that it cannot
   be read as a merge condition: "A docs-only short check also requires local docs-only classification, and the
   push run after the merge skips only on a completed green push run of the first parent; a text-only change
   (below) merges without one."
8. `AGENTS.md:498-499`: "The coordinator also waits for a green `main` before each publication" —
   **changes**: "before each publication that is not a text-only change".
9. `AGENTS.md:314`: "publication main-green/freeze rules remain unchanged" (planned-only publications) —
   **changes by one clause**: a planned-only publication changes the catalogue, so it is not a text-only
   change and keeps those rules; the sentence says so, so that it cannot be read as covering a text-only
   change. `docs/development/10-symbolic-ci.md:131` ("hosted classification and publication main-green/freeze
   guards remain unchanged") changes the same way.
10. `docs/development/10-symbolic-ci.md:197`: "the coordinator's publication path and main-green guards are
    unchanged" — **changes** as item 7.
11. `docs/development/10-symbolic-ci.md:545-551` (queue, "It also needs a verified main") and `:591-593`
    (Limits, "its verified-main rule") — **changes**: the queue accepts the short check of a text-only change
    without the verified-main rule (item 13). The reason stated at `:545-547` is kept for every other
    documentation change.
11a. `docs/development/10-symbolic-ci.md:368-377` (Freeze rule, ELZ-059: "Before it starts a pull request and
    again right before the merge, the queue reads the latest completed push run ... freezes the queue") —
    **changes**: the queue does not apply it to a pull request that its own classifier finds text-only (item
    13); every other pull request keeps it.
12. `docs/development/10-symbolic-ci.md:731`: "the coordinator also waits for a green `main` before each
    publication" — **changes** as item 8.
13. `scripts/merge-queue.py`: **it gates a text-only change, and it changes, because the owner asked that no
    competing rule remain.** The queue takes only a `task/ELZ-###` branch,
    so a publication from another branch never reaches it, but a task-branch pull request whose change is
    text-only does: `docs_only_change` (`:616-629`) requires `main_verified` (`:602-614`, the newest push run
    of the current `main` completed with success, waited for up to `MAIN_RUN_WAIT` = 600 s, `:40`), else the
    queue dispatches a full run (`:874-882`), which a red `main` fails; and `process` calls
    `check_main_not_frozen` (`:733-775`) at the start (`:850`) and before the merge (`:936`). **Changes:**
    - `scripts/ci-change-class.py` gains one function that says whether `git diff --raw` output is a
      text-only change (the paths of "The rule", each entry's modes `100644` or `000000`, at least one path; a
      symlink, a submodule, an executable mode, a rename into or out of the set, or any doubt is "no"), next to
      `docs_only_output`. Nothing else in the classifier or the workflow changes.
    - `docs_only_change` accepts a text-only change without `main_verified`; every other documentation change
      keeps it.
    - `process` classifies the fetched head first, then skips `check_main_not_frozen` for a text-only change,
      at the start and before the merge; every other pull request keeps both calls. The text-only answer is
      taken on the fetched refs, as the docs-only answer is, and asked again right before the merge.
    - The module docstring (`:12-24`) and the `MAIN_RUN_WAIT` comment say so.
14. `scripts/ci-skip-decision.py:384` (push run of a merge commit: the short skip needs a green push run of
    the first parent, else the full check runs) — **unchanged**: it decides the push run after a merge, not
    whether a pull request may merge, and it waits for nothing. See Limits.

**Hits that do not change, with the reason:**

- `AGENTS.md:498` "the newest covering green push run" and `docs/development/10-symbolic-ci.md:701`: the
  small-gate window of Piece merges, not a text-only change.
- `docs/development/13-coordinator.md:182-186` (find the last green `main`): repair procedure, no wait.
- `docs/development/13-coordinator.md:22` ("freeze rules and the queue are unchanged" on the one-PR path): that
  path always carries a change beyond text, so it is never a text-only change.
- `AGENTS.md:493` and `docs/development/10-symbolic-ci.md:89,122` (spike: "the same freeze rule", "freeze,
  main-green and queue requirements remain"): spike changes, not text-only.
- `docs/development/10-symbolic-ci.md:565-566` (the push-run skip closes a hand merge "on top of a frozen or
  unfinished main"): stays true; a text-only merge there gets a full push run (item 14).
- `docs/development/10-symbolic-ci.md:706,727-730`: the Piece window, not a text-only change.
- `scripts/merge-queue.py:24,40,337,637,746,879` other than item 13: Piece, adoption and freeze wording that
  item 13 does not touch, or messages that stay true for non-text-only changes.
- `scripts/test-merge-queue.py:105,1334,1640,2277`, `scripts/test-ci-skip.py:136,446`: tests of the unchanged
  rules; they keep passing.
- `docs/plans/bot-platform.md:190`, `docs/plans/bot-platform-wave5.md:105,112`: plans of closed waves; a
  record, not a live rule.
- Task texts that restate a green-`main` merge: ELZ-116, 117, 118, 124, 125, 135, 147, 148, 158, 255, 276,
  287-296, 306-310, 312, 317, 325-328, 335, 337, 339, 341, 342, 355, 388, 410 and 411, and ELZ-071 (the
  verified-main rule). Their issues are all closed; their texts are records and are not amended. `AGENTS.md`
  section 7 gains one sentence: where a task text published before this task makes a text-only change wait
  for a green `main`, this rule replaces that line.
- `tasks/ELZ-544-amendment-in-task-pull-request.md:44-45` (open, not claimed): it describes the coordinator
  guide's publication merge "only on a green `main`" as a fact of `main` at `af202635`. This task makes that
  fact stale for a text-only publication; it is not a rule of ELZ-544 and is not amended here. ELZ-544
  merges after this task (through ELZ-463) and keeps this task's text-only clauses in step 3.
- `docs/development/01-workflow.md`, `04-review-and-merge.md`, `11-coordination-rules.md`,
  `12-change-class-flow.md`: no statement of the wait; they already yield to `AGENTS.md`.
- Search done with: `grep -rniE "newest push run|completed success|main is green|main green|green main|green
  \`main\`|main_verified|verified main|verified-main|third command|step 3 above|freezes all merges|push run of
  the current main|wait for a green"` and a search of "publication|amendment" with "green|frozen|freeze|wait"
  over `AGENTS.md`, `docs/`, `tasks/`, `scripts/` and `.github/` (not `deps/`, `_build/`, `docs/work/`,
  `gates/`, `PLAN.md`, `GATES.md`, `LEDGER.md`).

Paths: `AGENTS.md`, `docs/development/13-coordinator.md`, `docs/development/10-symbolic-ci.md`,
`scripts/merge-queue.py`, `scripts/test-merge-queue.py`, `scripts/ci-change-class.py`,
`scripts/test-ci-change-class.py`.

## Acceptance

- The search above, run again on the head, finds no statement or check that makes a text-only change wait
  for a green `main` or holds it in a freeze; the pull request body lists each remaining hit with its reason.
- `AGENTS.md` section 7 defines a text-only change and states the rule and what stays (review, one open
  publication or amendment, `behind_by` `0`, no merge during a queue run, the coordinator merges); coordinator
  step 3 states the merge of a text-only change without the third command.
- Classifier tests: `tasks/a.md` (added, modified, deleted); `docs/plans/release-plan.json` alone; a task file
  with the three plan files are text-only. `docs/x.md`, `AGENTS.md`, `LEDGER.md`, `registry/catalogue.json`,
  `docs/consuming.md`, a task file next to any of them, a symlink (`120000`) or submodule (`160000`) under
  `tasks/`, a file under `tasks/` with mode `100755`, a mode change `100644`→`100755`, a rename from `docs/`
  into `tasks/`, and empty or malformed output are not.
- Queue tests, each failing on `main`'s queue (record the negative control):
  - a text-only task-branch pull request with a green docs-only run merges with `mode=docs-only` when the
    newest push run of `main` is red, in progress, or missing, with no dispatch and no wait;
  - the same pull request merges when the latest completed push run of `main` is red and not classified
    (`test_the_frozen_main_still_stops_a_docs_only_pull_request` keeps a non-text documentation path and keeps
    refusing);
  - a text-only head that `main` has moved past is updated first, as today.
  Existing tests for other documentation changes (red, in-progress or missing main run, frozen main) keep
  passing unchanged.
- `python3 scripts/test-merge-queue.py`, `python3 scripts/test-ci-change-class.py`, `python3
  scripts/test-ci-skip.py`, `python3 scripts/check-roadmap.py`, `python3 scripts/check-claims.py` and `git
  diff --check` exit 0; the full/affected local gate of `AGENTS.md` section 5, or its recorded hosted
  substitution, and the full hosted check on the exact head are green.
- One independent review (the change sets a rule of the workflow and changes the queue) and the automated
  review pass or its authorized replacement before the merge queue.

## Limits

- **A text-only change merged on a red `main`.** Its own check is the short docs-only check, which runs no
  tests, and its paths reach no code, export or test except `scripts/check-roadmap.py`, which the short check
  runs. So it cannot make `main` redder, and it cannot hide the red run: the push run of its merge commit
  runs the full check (`scripts/ci-skip-decision.py` skips only on a green first parent), which tests the
  same code as the red `main`. If that run is red, it is a new run ID: the freeze holds every other merge
  until the coordinator classifies the new run on issue #98, as for any red push run. When `main`'s red run is
  already classified, the coordinator classifies the merge's new red run at once with the same class, so the
  repair path is not held. If it is green, the full check of the same code passed, and the freeze ends on
  evidence.
- Each text-only merge on a non-green `main` costs one full push run instead of a skipped one.
- The label `task` still waits for a green push run of the merge commit (coordinator step 4), so a worker
  never starts from a red `main`; the exception for a repair task is unchanged. Publishing on a red `main`
  lands the texts and frees the one publication slot; it does not start workers.
- A planned-only publication (catalogue rows, ELZ-277) and any other publication outside the text-only set
  keep the green-`main` wait and the freeze.
- Branch protection is unchanged: it never required a green `main`.
