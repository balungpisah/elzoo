# ELZ-541 — process: the exact-head hosted `check-piece` run is the small-gate evidence for a Piece of any weight

- Dependencies: none

A process change approved by the owner on 2026-12-03. A coordinator-owned
documents-only change on the one-PR path of `AGENTS.md` section 1: the task,
its job row and the change travel in one pull request.

## Outcome and scope

Today `AGENTS.md` section 5 lets only a low-risk Piece (none of the weights it
lists: untrusted input, authentication, authorization, identity, secrets,
cryptography, durable state, concurrency, unknown outcomes, external-effect
boundaries or native code) use the hosted `check-piece` run on the exact head
as its small-gate evidence, and ends: "A Piece with any of that weight keeps
the local small gate."

After this task a Piece task of any weight may use that hosted run as its
small-gate evidence, on the same condition as before: the Piece's own tests
and `git diff --check` run locally and are recorded, the hosted run is on the
exact head, and the record names the run ID (`Local gate: hosted check-piece
<run ID>`). Reason: the hosted job runs the same `mix check --piece` on a
clean runner; a second run on a loaded development host adds hours and
timeouts, not evidence.

The change, in `AGENTS.md` only:
1. Section 5: the low-risk paragraph and its last sentence are replaced by one
   paragraph that states the rule for every Piece task, the condition and the
   reason, and keeps the list of weights because section 6 reads it.
2. Section 6: "a Piece with any weight listed for the low-risk hosted path in
   section 5" becomes "a Piece with any weight listed in section 5".
3. Section 1, the table row "Piece-only implementation": its gate cell names
   the exact-head hosted run as allowed small-gate evidence.

Unchanged: the review depth by Piece weight (section 6), the automated
reviewer, the exact-head and current-base requirements, the queue, and the
full or affected local gate (`mix check --affected`, a bare `mix check`) for
changes of shared executable paths, root dependencies, pins, scripts,
workflows and exports.

No script, workflow or test enforces the old rule: the scripts and the queue
read only hosted runs, and no test pins these sentences.

Published task texts are not amended one by one. Section 5 gains one sentence:
where a task text published before ELZ-541 asks for the local small gate or for
`mix check --piece` against the merge base, whichever words it uses, the
exact-head hosted `check-piece` run recorded as above satisfies that line. It
covers every such task text. Examples of open tasks with such a line at this
task's publication: ELZ-453, ELZ-454, ELZ-455, ELZ-459, ELZ-488, ELZ-491,
ELZ-520, ELZ-523, ELZ-532, ELZ-533, ELZ-534 and ELZ-537 ("local small gate"),
and ELZ-500 and ELZ-516 (`mix check --piece` against the merge base); many
more name only the command.

The weight of a Piece still decides its review depth (section 6) and the
adversarial cases and real-service evidence that section 5's paragraph "Choose
local evidence" asks for; that paragraph is unchanged.

`docs/development/12-change-class-flow.md` already says that `AGENTS.md` wins
where it differs; a note above its class table now says that the table's
local gates are superseded by `AGENTS.md` sections 1 and 5.

Paths: `AGENTS.md`, `docs/development/12-change-class-flow.md`, this task
file, its job row in
`docs/plans/release-plan.json` and the generated `docs/plans/views.md` and
`docs/plans/dependencies.mmd`.

## Acceptance

- `AGENTS.md` no longer contains "keeps the local small gate" or "low-risk
  hosted path"; section 5 states the hosted `check-piece` run on the exact
  head as small-gate evidence for a Piece of any weight, with the condition
  and the reason above, and the sentence that covers every task text
  published before ELZ-541 that asks for the local small gate or for `mix check
  --piece` against the merge base; the list of weights stays in section 5 and
  points to section 6 and to the paragraph "Choose local evidence".
- Nothing else in `AGENTS.md` changes.
- `python3 scripts/check-roadmap.py`, `python3 scripts/check-roadmap.py
  --live`, `python3 scripts/check-claims.py` and `git diff --check` exit 0;
  `scripts/ci-change-class.py range origin/main HEAD` gives docs-only.
- One independent review (the change sets a rule of the workflow) and the
  automated review pass or its authorized replacement before the merge queue.
