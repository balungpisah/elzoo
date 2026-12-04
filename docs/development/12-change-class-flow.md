> Current rule: the exact-head hosted check is required; local gates are optional and do not block ready or merge. AGENTS.md section 5 supersedes historical local-gate statements below.

# Change-class flow: the coordinator's map

> **Replaced for workflow rules.** `AGENTS.md` at the repository root is the workflow. Where this page
> differs, `AGENTS.md` wins. Do not read this page for a task. This page stays as the record of the change classes that the CI scripts compute.

Source: owner decision of 2026-11-09 ("the flow is guided by the coordinator; conditions can
alter the flow without sacrificing quality"), coordination rule 9 (evidence economy), the
redundancy audit (ELZ-075, #140), the worker gate and claim rule (ELZ-076, #142), the
documentation-only path (ELZ-071, #131) and the pull request run as merge evidence (ELZ-059,
#99). This page is the map the main coordinator reads before it orders a task; a worker
follows the order it receives. It changes no command or check.

## Two layers

1. **The coordinator decides the path.** For each task it names the change class, the
   sequence, what is combined into one PR and what is split, the review depth and the
   evidence it will accept. Judgement is the coordinator's job.
2. **The machines verify the path.** The classifier (`scripts/ci-change-class.py`), the
   workflow guard (`scripts/check-ci-runners.py`), the merge queue (`scripts/merge-queue.py`)
   and the push-skip decision (`scripts/ci-skip-decision.py`) compute the class and the
   evidence from the diff and the run, never from a message. When an order and a machine
   disagree, the machine wins and the order was wrong. A class that no machine can verify
   yet stays coordinator-only and is marked so below.

## The floor: steps no class skips

- Exact-head evidence before a merge: the pull request's own hosted run, adopted by the queue
  (dispatch only as a logged fallback). Source: `AGENTS.md`, `docs/development/10-symbolic-ci.md`.
- Every automated-review finding dispositioned and its thread resolved; the coordinator
  re-checks open threads immediately before the queue (PR #141 was queued with one open).
- Public authored repository content, examples, commit-message prose, and
  issue/PR prose remain roles-only; private details and session links stay
  forbidden. Standard Git author/committer/co-author metadata and platform
  authorship attribution are allowed. The `Amp-Thread-ID` trailer that Amp
  adds to its commits automatically is allowed metadata too: it needs no
  approval and is not rewritten out of published history. It is the only
  exception to the session-link rule; its value is not copied into prose, PR
  bodies or files. Do not force-push or rewrite
  published or shared history, including commits supplied for review or used by another
  worker as a dependency. A sole owner may amend or reorganize their own
  unpublished local commits before sharing without separate permission, while
  preserving intended work, uncommitted changes and Git identity.
- One source of truth per record; transcription is checked mechanically (rule 9).
- Branch protection: `check-hosted` and `gleam-hosted` required on `main`.

## The graph

    diff of the PR against main
      |
      +-- documentation only (docs/**, tasks/**, README.md, GOAL.md, PLAN.md; not
      |   docs/consuming.md, which the exporter reads) ------------------------------> class D
      |     machine: classifier (ELZ-071); queue accepts the docs-only marker only when its
      |     own path list agrees
      +-- tests only (test/**, pieces/*/test/**; no lib, no scripts, no workflow) -> class T
      |     coordinator-only today (the hosted run is still the full run)
      +-- one Piece (pieces/<family>/<name>/** plus its own records, shared files only in
      |   the final step) ----------------------------------------------------------> class P
      |     coordinator-only as a class: the affected selection is a safety net (any path
      |     outside the Piece selects everything), not a classifier; queue: full run
      +-- protected surface (.github/**, scripts/**, lib/mix/tasks/check.ex,
      |   lib/elzoo/check_selection.ex, test/export_test.exs, AGENTS.md acceptance text) -> class S
      |     coordinator-only as a class: the guard pins the workflow shape but does not
      |     classify protected paths; queue: full run; independent review required
      +-- Contract amendment (a live issue body, a Cure law, a typed boundary) --------> class C
      |     coordinator-only: exact before/after on the issue first
      +-- dependency or toolchain (mix.exs, mix.lock, config/**, the Cure, Elixir, OTP pins) -> class X
            machine: full hosted run; local `mix check` is optional

## The orders per class

The local commands in this historical table are optional; `AGENTS.md` sections 1 and 5 govern the current hosted gate and reporting.

| Class | Historical local checks (optional) | CI shape | Review depth | Combine or split | Queue evidence | Observed cost today |
| --- | --- | --- | --- | --- | --- | --- |
| D documentation | plain checkers (`check-roadmap.py`, `check-claims.py`, `git diff --check`) | short check, about 1 min (ELZ-071) | none independent; automated review dispositioned | combine small docs changes of one task into one PR; a task copy may travel with its implementation PR | `mode=docs-only` adoption | PR #139: 57 s |
| T tests only | the changed tests plus `mix check --affected <base>` | full run (the classifier has no test-only class yet) | one narrow independent pass when a merged test changes (owner approval of the edit stays required) | one test repair per PR | full-run adoption | ELZ-072, ELZ-074: about 20 min each |
| P single Piece | `mix check --affected <base>` plus `mix test pieces/<family>/<name>/test` (ELZ-076); a local full `mix check` when the selection cannot be computed | full run | early Contract review, then one batched review round per revision; transcription checked mechanically | shared files only in the final step; one PR | full-run adoption | ELZ-027 to ELZ-031: 17 to 25 min per run |
| S protected surface | `mix check --affected <base>` (the worker gate) plus guard and script tests, actionlint, `git diff --check`; no local full check unless the selection cannot be computed | full run | independent review required; re-review only of post-review commits that touch code | split a trust change from a mechanical change (ELZ-059 part A and ELZ-071 were split) | full-run adoption, from the branch's own queue script when the evidence rule itself changes | ELZ-059, ELZ-069, ELZ-071 |
| C Contract amendment | none (text) | as the carrying PR | exact before/after posted on the issue, decided by the coordinator, then the editing worker syncs the task copy and the pin in one commit | one amendment per approved round per task | as the carrying PR | ELZ-027, ELZ-031 |
| X dependency or toolchain | local full `mix check` (the only class that keeps it as the gate; it contains the affected gate) | full run, caches cold once | independent review (toolchain pins are protected) | never combined with a Piece change | full-run adoption | ELZ-060 (Gleam download route) |

## When the coordinator departs from the table

- Combine: two documentation changes of the same task, or a task copy with its PR.
- Split: a protected-surface change that adds a new trust decision gets its own PR and review
  (ELZ-059 part A and ELZ-071).
- Skip a step only when the table says the step is not required for the class, or when the
  evidence already exists (rule 9: a recorded run is a baseline; a reviewed claim is not
  reviewed again for its transcription).
- Never skip a floor step. A departure is written in the task record with its reason.

## Candidates for new machine checks (each needs a measured saving first)

- `AGENTS.md` and other policy text in the documentation-only allowlist: no test reads them;
  the saving is 20 minutes per policy PR (ELZ-076 paid it four times for review fixes).
  Folded into ELZ-073 (#136) on 2026-11-09 as a recorded scope addition on that issue,
  because that task already changes the classifier integration and the guard.
- A test-only CI class was considered and withdrawn: tests are code and must run, so no
  shorter CI shape exists; the class differs only in review depth, which the table states.
- Parallel job set (ELZ-073, #136): adopted by measurement (median wall 1250 s to 642 s);
  halves the full run for classes P, S, T and X.
- Combine items into one lifecycle when they share files and reviewers (one review round, one
  run, one queue step); keep them apart when they share only a calendar or carry separate
  trust decisions, because one blocking finding then delays everything in the PR.
