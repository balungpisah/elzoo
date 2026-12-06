# ELZ-596 — Coordinator guide: finish and clean up skipped automated-review rechecks

- Dependencies: ELZ-335, ELZ-552

Closes #715.

## Outcome and scope

ELZ-335 (#796, merge 3755d6d3) already specifies which commits a recheck
reads, replay of non-empty remerge diffs, fallback when replay conflicts,
and the posted-result rule. The current guide also requires merged original
PRs and archives the replay branch tip before deleting it. The remaining
two notes from #715 are real: it does not say when to close the replay PR,
or what to do with its unrelated hosted checks. Both workflows still have
unfiltered pull_request triggers; e.g. closed recheck #777 started Check
45004609292 and Gleam 45004609288. The original 30-minute recommendation
has been superseded by the owner-approved 10-minute window in AGENTS.md
section 6.

Paths: only the "Skipped automated reviews" item of
`docs/development/13-coordinator.md`, plus ordinary task publication
files and generated plan views. Coordinator one-PR documents-only path.
No CI workflow, queue, review admission or Piece changes.

## Required behavior

1. For a successfully replayed range, after opening the recheck PR, identify
   the Check and Gleam pull_request runs by that PR, exact replay head and
   recheck base, with unambiguous pull_request association. Cancellation
   is best effort: mark ready promptly and wait only within a bounded
   window of at most one minute for those runs to materialize, never
   beyond the review deadline. Cancel only its still-running/queued runs;
   never cancel the original task PR, main push runs, or another PR. An
   already-completed run needs no cancellation. The recheck is an
   automated-review artifact, not merge evidence; do not merge it. If
   cancellation is refused, no run appears in that window, or the PR/head/
   base association is absent or ambiguous, record the fact, do not cancel by guess, and continue the review procedure.
2. Mark the recheck ready, then observe the exact-head automated reviewer
   authenticated as `devin-ai-integration[bot]` (section 6). Close the replay
   PR unmerged after that bot posts a review with findings or an explicit
   no-findings result for the replay head, or after the reviewer is
   unavailable/out of quota or the current section 6 wait (10 minutes after the later of ready mark
   and head push) ends without a result. A pending status alone, a
   success status with no posted result, or quota notice is not a posted
   result for the recheck list. An unrelated head, status or thread does
   not qualify. If no qualifying result is posted, retain the row, which
   remains eligible for another recheck; optionally use the existing
   other-family review path. No new review-gate exception.
3. Preserve the current replay-range rules, conflict fallback, archive of
   the exact replay head tip and archive-ref comment before deleting that
   branch. The recheck base points to a commit already on main, contains
   no replay work and needs no separate archive. After closing unmerged,
   if the archive push or verification fails, retain the unarchived replay
   branch and record that cleanup is incomplete; do not report deletion.
   Preserve the rule that each finding becomes its own task
   and only a qualifying posted result removes the row. No stale quota
   paragraph needs reintroducing (ELZ-317 removed it).

## Acceptance

- Independent reviewer walks the documented procedure for: qualifying
  result, no post after the current deadline, unavailable/quota, pending
  status, successful status without posted review result, finished check,
  unauthenticated/wrong-head result, two PRs with simultaneous runs,
  no run, absent/ambiguous run association, refused cancellation, replay
  conflict, empty/nonempty remerge diff, failed archive push or
  verification. Record expected row retention/removal,
  cancellation scope, close and cleanup in the PR body. No live test PR
  or cancellation is needed to validate this document.
- Negative controls (temporary text edits, never commit): allow the
  timeout alone to remove a row; omit archive-before-delete; identify
  cancellation by workflow name alone. The reviewed scenario matrix must
  reject each; restore the document before the final gate.
- Documents-only classification, roadmap/claims and diff checks,
  independent review, green exact-head docs-only hosted check and the
  applicable automated review gate; merge via the coordinator path.

Limits: documentation of the lifecycle, not new automation or a guarantee
that the reviewer posts or that hosted cancellation succeeds.
