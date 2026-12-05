# ELZ-581 — CI: bind the queue's last merge admission to the checked base, run attempt and branch head

- Dependencies: ELZ-552, ELZ-580

Closes #1447.

## Contract and scope

Keep the queue's adoption and dispatch fallback, exact-head/current-base evidence, full attempt and hosted identity
rules, freeze/window and classification rules, final review and thread checks (ELZ-552), and final existing-amendment
and new-publication provenance checks (ELZ-580). Never issue a merge based on an observed changed base, head or
superseded checked attempt. A branch update must be conditional on the exact head admitted by the queue.
Tighten queue-made review inheritance: an asynchronous server update with no identified result commit does not
establish queue authorship. Keep ELZ-552's distinct ordinary review coverage for a qualifying canonical-main
merge. No change to repository settings, the Piece catalogue or the queue's merge method.

Facts checked on main at 1fe422af and ELZ-552 PR #1501 head 1a0eaa72; recheck after ELZ-580 merges:
- `Queue.process` in `scripts/merge-queue.py` fetches fresh refs after `await_required_checks`, checks ancestry and
  `checked_base`, then performs classification, adoption/newer-run, freeze, window, amendment and settings reads.
  ELZ-552 additionally checks the final review and resolved threads; ELZ-580 adds final new-publication evidence.
  Each gives time for canonical main or the selected run to change before the merge call.
- `evidence()` validates the attempt's complete jobs including their start times, reads the same run again, and
  returns only jobs and mode. `gleam_evidence()` checks the run attempt but returns only a job; unlike the
  backend path it does not parse the attempt start or require its executed job to have started in that attempt.
  `newer_run_of_head()` compares run IDs, not attempts; required statuses do not prove a complete attempt.
- ELZ-552 distinguishes ordinary review coverage of a qualifying canonical-main merge (`main_merge_parent`)
  from queue-made amendment-text and automated-review inheritance (`queue_made`, using `self.updates`).
  The conditional server update response identifies the request, not its result commit; a subsequent
  same-lineage merge made by someone else cannot be distinguished just by its parents or remerge diff.
- On the stale-head path the queue calls `gh pr update-branch` with no expected SHA, and records the first changed
  head it sees. ELZ-552's checked parent/remerge-diff review exemption does not make that initial write conditional.
  GitHub's [update-branch API](https://docs.github.com/en/rest/pulls/pulls#update-a-pull-request-branch) accepts
  `expected_head_sha` and refuses a mismatching head; the merge API's SHA guard protects the head, not the base.

## Change

1. Collect complete initial attempt evidence for both backend and required Gleam runs. For Gleam, require
   the attempt to be a strictly positive plain integer (not a boolean), a valid run_started_at timestamp, and
   a valid started_at for its one executed job at or after that attempt start, with the applicable existing
   backend run-ID/head/status/success/hosted identity checks and Gleam identity/check step checks. The
   attempt-specific jobs query is not evidence that a job actually executed in that attempt. Use strict
   positive plain integer attempts and valid timestamps on both paths. Preserve all existing backend
   job, shape, log, range and marker checks.
   Carry exact checked run identity, attempt and attempt start with the selected jobs/mode through every
   adoption and dispatch fallback and with required Gleam evidence. Require the same checked identity,
   attempt and start, completed success, on each collection-end reread. Do not infer the attempt from a
   later read or from a status. Following existing final admission checks including ELZ-552 and ELZ-580,
   reread selected run(s) again: exact ID, workflow, event, branch, head, completed success and unchanged
   checked attempt/start. Refuse on any difference or missing/malformed field; recheck latest applicable
   run IDs (including Gleam) so an older run cannot hide a newer applicable run. Preserve the existing
   distinction between newer applicable PR runs and unrelated dispatch runs. A new complete attempt can be
   evaluated only by a new evidence collection, not by approving the old jobs.
2. Reread exact PR identity/head/eligibility and canonical main after the potentially lengthy final admission
   checks, as close as possible to the merge request. Use a non-waiting fail-closed final PR read (including
   unknown/conflicting mergeability); make the final canonical main read after it. Require canonical main
   equals the base of the checked evidence and final PR matches the admitted head/branch/base and other
   admission-relevant metadata, including the checked body with any required amendment/publication citations.
   An observed change in those fields refuses; do not silently ignore a new PR body. Fail closed with a
   diagnostic naming the changed evidence; stop before the merge, requiring a fresh queue run. Do not rebind
   evidence by merely replacing the recorded base or attempt. Retain the server-side `--match-head-commit`
   guard and merge confirmation. No new write retries. Do not enter the post-merge issue update/readback
   path on pre-merge refusal.
3. On the existing stale-head path, replace the unconditional branch-update command with the REST PUT
   `repos/<repository>/pulls/<number>/update-branch` and the validated `expected_head_sha`. Perform the canonical
   base/head and freeze preflight immediately before the request, then retain ordinary update polling, lineage
   validation, exact-head checks and applicable review checks. Refusal (including 422) or ambiguous response
   stops, with no unconditional update or write retry. The asynchronous success response does not identify
   the result commit. Treat every such observed result head as not queue-made, even if its parents and
   remerge diff match the requested update. Do not add it to `self.updates`, and give it neither the queue-made
   amendment-text review exemption nor the queue-made automated-review inheritance. Require the applicable
   ordinary review coverage, marked amendment review where required, and exact-head automated-review pass
   or authorized replacement; refuse without them even when CI is green. Preserve ELZ-552's separate
   ordinary canonical-main-merge coverage rule, including its parent/remerge-diff and generated-only
   conditions, regardless of who made that eligible merge. The positively attributable queue-made path
   needs actual result identity, not inference from the first changed head; the server updater does not
   provide it. A future queue-owned local merge/regeneration path can establish that identity and replaces
   this update path, not the final admission checks; it must retain an exact old-head conditional write,
   exact computed-head readback and the same refusal controls.
4. Update the CI guide and coordinator guide: state the new read/write guards, complete Gleam attempt rule,
   the distinction between ordinary canonical-main review coverage and queue-made inheritance, the tightened
   requirement for an unattributable asynchronous server update, how to restart a refused queue, and the
   remaining non-atomic observation window.

Paths: `scripts/merge-queue.py`, `scripts/test-merge-queue.py`, `docs/development/10-symbolic-ci.md`,
`docs/development/13-coordinator.md`. No new external dependency.

## Acceptance

1. Complete queue-process tests with the existing fake and scratch Git where appropriate: canonical main advances
   during final amendment/provenance, review/thread, freeze or settings checking while head and required statuses
   stay unchanged. Refuse before any merge or issue PATCH. Test base mismatch even where the new base is already
   an ancestor of the checked head. A final non-waiting PR read with changed body/citation or unknown
   mergeability refuses; advancement of main during that last PR read also refuses. Unchanged base,
   head and admission metadata still reach exactly one merge.
2. A selected backend run changes its attempt during the final checks (same ID and green required statuses); cover
   both adopted PR and dispatched fallback, an in-progress rerun and a completed green partial rerun. Refuse before
   merge, even if the new run's status is green. A different newer ID arriving late, missing/invalid attempt,
   changed start, wrong identity, or changed conclusion also refuses. Required Gleam rerun/newer run refuses on
   the same basis; no Gleam read for a path that does not need it. Independently exercise the initially
   incomplete Gleam attempt: a successful completed run whose executed job started before the attempt,
   missing/malformed attempt start or job start, and absent/invalid attempt (including boolean) refuse even
   when the run never changes and required status is green. Correct-start complete Gleam evidence succeeds;
   a changed attempt start on its collection-end reread refuses. A complete new attempt actually checked
   on a fresh queue run succeeds. Keep all existing earlier backend attempt/range/identity, shape, marker
   and partial-rerun refusal tests. Applicable newer PR runs refuse; unrelated newer dispatch runs do not
   become a new refusal reason.
3. Fake a new push between stale-head fetch/preflight and the conditional update request: the fake server checks
   expected_head_sha, refuses the request, and the remote branch is unchanged by the queue. Assert no subsequent
   merge, fallback write or queue-made review exemption. Cover a deleted/mismatched branch, unsuccessful or
   ambiguous write, and a later unrelated push before update readback. For both a genuine server update and a
   same-lineage unrelated result (identical parent/remerge-diff eligibility), a successful async response
   without an identified result SHA must not register a queue-made head. With valid CI and otherwise valid
   prior review, each refuses the queue-made automated inheritance when its exact-head pass/replacement is
   missing, and on an amendment refuses the queue-made marked-review inheritance when fresh marked coverage
   is required but missing. Assert the specific review refusal and no merge; neither response can be made
   queue-authored by a fake merely labelling the changed head. With applicable review and CI on the result
   head, the genuine eligible update occurs once and the ordinary checked path reaches one merge. Retain
   ELZ-552's ordinary qualifying canonical-main-merge review coverage, including its generated-only
   exemption, and its refusals of nonqualifying merges. Update the old
   `test_automated_queue_update_can_inherit_success` expectation for this unattributable server update,
   retain `test_automated_worker_merge_needs_own_pass` and the independent review-chain, adoption and
   dispatch controls; do not demand the obsolete inheritance happy path.
4. Repeat each relevant race on an existing amendment and a valid ELZ-580 one-PR publication with all prior
   admission evidence valid; refusal makes no issue write or post-merge verification. Happy paths retain the
   existing merged-digest/issue readback and amendment update semantics.
5. Negative controls, temporary then reverted: remove final base or admission-body comparison; ignore checked
   run attempt (backend and Gleam separately); omit initial Gleam executed-job start validation; omit the
   applicable latest-run check or expected_head_sha; restore the old registration of the first changed head
   in self.updates. Each corresponding race or initially incomplete-attempt/review test must fail for the
   named unsafe acceptance, not setup. Record the commands and exits.
6. Run `python3 scripts/test-merge-queue.py`, relevant CI guards, `python3 scripts/check-roadmap.py`,
   `python3 scripts/check-claims.py`, `git diff --check`, and the shared-path gate per AGENTS.md section 5.
   Require independent review and full exact-head hosted check.

## Limits

The API does not supply an atomic predicate on main or Actions attempt in the merge request. The last reads
narrow the observation windows; a change after a read and before GitHub acts can still race. The server-side head
guard and conditional branch update are distinct upstream guarantees. Keep one serial integration coordinator and
the full merge-commit acceptance rules. No live merge or branch write is needed for these regressions, and no
server serialization or stronger atomic guarantee is claimed. An asynchronous server update does not
establish the exact result head's authorship; only ordinary applicable review coverage is admitted without
that identity, not the queue-made amendment or automated exemption.
