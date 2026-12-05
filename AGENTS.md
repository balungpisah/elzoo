# AGENTS.md

Elzoo is a catalogue of reusable Cure/Elixir Pieces. A developer copies a Piece
into an application and owns the copy. This file is the whole workflow for an
agent. If a file under `docs/development/` disagrees with it, this file wins.

The tools are Git, Git worktrees, GitHub issues, pull requests and Mix.

    pick -> claim -> build -> local gate -> pull request -> one review -> merge

One task is one branch, one worktree, one worker and one pull request.

## 1. Read this, and no more

1. This file.
2. [CONTEXT.md](CONTEXT.md): the vocabulary.
3. Your task: the GitHub issue body. It is the Contract of the task. If your
   pull request amends your task's text (section 4), the task file at your
   head is the text under review.
4. `piece.json` and `README.md` of each Piece that the task names.

Open one of these only when the task touches its subject:

| Subject | Document |
| --- | --- |
| Proof, test and evidence wording | [claims and evidence](docs/development/03-claims-and-evidence.md) |
| Ports, Envelopes, delivery semantics | [architecture](docs/architecture.md) |
| Telemetry, Config and Control declarations | [operational contracts](docs/operational-contracts.md) |
| Copied source, namespaces, receipts | [consuming](docs/consuming.md) |
| A new capability, or a split of one | [capability model](docs/capability-model.md) |
| Cure language traps | [Cure notes](docs/cure-notes.md) |
| A fork of a library | [upstream and forks](docs/development/08-upstream-and-forks.md) |
| Local test services | "Verify" in [workflow](docs/development/01-workflow.md), and `.agents/setup` |
| CI, workflows, the merge queue | [CI guide](docs/development/10-symbolic-ci.md) |

Do not read `PLAN.md`, `GATES.md` or `gates/` (the one-time bootstrap) or
`docs/work/` (old task logs). Do not read `LEDGER.md` or
`docs/plans/release-plan.json` from top to bottom: search them for your Piece ID.

### Choose the flow

Classify paths with `scripts/ci-change-class.py`; mixed or unclear changes take
the heavier gate. Every implementation PR gets the review that section 6
requires, an exact-head hosted check and the merge queue (section 7).
Separate publication PRs keep the coordinator merge path (section 9).

| Change | Publication and claim | Local gate → hosted check |
| --- | --- | --- |
| New or changed Piece Contract | New capability or split: coordinator publishes the new Piece ID first; then claim (sections 2–4, 9). Changed Contract of a ready Piece: a published task on the same ID (section 4) | Piece gate below; full ID rule in section 4: a breaking change keeps the ID and adds an entry to the `## Changes` section of the Piece README; a consumer's copy changes only when it takes again, and its receipt names the revision that `## Changes` is read from |
| Piece-only implementation | Published task, claim, implementation PR (sections 2–3); a test-only Piece repair may use the coordinator one-PR path below | Small gate (section 5; the exact-head hosted `check-piece` run may be its evidence) → `check-piece`; full check on main covers omitted tests |
| Documents only | Published task or coordinator one-PR path below; claim | Roadmap/claims checks and diff check → docs-only check; no executable inputs changed |
| Spike only, including dependencies or pins confined to the spike's own files (`mix.exs`, `mix.lock`, etc.) | Own task; published or coordinator one-PR path; claim | Changed spike's own checks and roadmap/diff checks → `check-spike` and Gleam when applicable; root tests do not consume spike contents, full check on main |
| Non-Piece root/shared dependency, advisory or harness repair | Own task; published or coordinator one-PR path; claim | Full/affected gate as section 5 requires → full hosted check; no selected-gate shortcut |
| CI, workflow or queue change | Same non-Piece flow; never docs-only | Relevant guard tests plus full/affected gate → full hosted check; no spike shortcut |

For a coordinator-owned non-Piece change with no output Piece ID or Piece
Contract change, publication and implementation may share one PR. So may a
coordinator-owned test-only Piece repair: it changes only files that the
`piece.json` of one ready Piece already lists under that Piece's `test/`
directory, with no output Piece ID, no Contract change and no change to
`lib/`, `cure/`, `examples/`, `README.md`, `piece.json` or an index row
(section 3), and it keeps the Piece flow's gates (small gate, exact-head
`check-piece`, section 6 review, merge queue). For either: create the
issue from the task file without `task`, claim with the section 2 API lock,
and commit the task, its published job row with live body hash and the change
on `task/ELZ-###`. Close the task issue and the reporting issue if any.
Do not offer it to another worker. All review, gate and queue rules remain.
See the coordinator guide for publication details.

If a local service is unavailable, record the command and reason; the hosted
substitution in section 5 applies, not a lighter change class.

## 2. Pick and claim

    gh issue list -R balungpisah/elzoo --state open --label task --limit 100 --json number,title,body
    git ls-remote --heads origin 'task/ELZ-*'
    gh pr list -R balungpisah/elzoo --state merged --head task/ELZ-098 --json number

A task is ready when no remote branch `task/ELZ-###` exists for it, and each
ID on the `- Dependencies:` line of its body is merged on `main`. The third
command shows that: it must return a pull request for the dependency, or the
issue of the dependency is closed as completed. An open pull request is not
merged. Labels other than `task` are hints only. A task that asks for
something that this file forbids is not ready: comment on the issue and pick
another.

    git fetch origin --prune
    git worktree add ../elzoo-ELZ-123 -b task/ELZ-123 origin/main
    cd ../elzoo-ELZ-123
    gh api -X POST repos/balungpisah/elzoo/git/refs \
      -f ref=refs/heads/task/ELZ-123 -f sha="$(git rev-parse origin/main)"
    git fetch origin --prune
    git branch --set-upstream-to=origin/task/ELZ-123 task/ELZ-123

The `gh api` call is the lock: it refuses a branch that exists. HTTP 422 means
that another worker won. Then remove your worktree and local branch and pick
another task. Do not claim with `git push`: it is not a lock. Write no claim
file (CI rejects `.claims/`), no claim commit and no claim comment.

A claim must show work. Until your pull request is marked ready, push at
least every three hours, unfinished work included. A push starts CI only when
a pull request is open.

## 3. Lanes: how many workers stay safe

**Your lane.** `pieces/<family>/<name>/**` of your Piece, and each path that
the task body lists; and your own task file and your job row's
`issue_body_sha256`, only for an amendment under section 4.

**Shared paths.** `mix.exs`, `mix.lock`, `config/`, `lib/`, the root `test/`,
`pieces/test_helper.exs`, `scripts/`, `.github/`, the directory of another
Piece, and this file. Do not edit a shared path that the task body does not
list. If you need one, stop that part and comment on the issue with the path
and the reason. The coordinator then makes a prerequisite task. A new
dependency or a changed pin is always its own task, and it merges first.
For a spike-local dependency or pin, that task uses the spike-only gate above;
it still merges before any task that depends on it.
Never add a self-hosted runner and never change `runs-on`: the repository is
public.

**Index files.** Change them in one last commit, immediately before you ask
for the merge. This keeps the conflict window short. A later commit that does
not change `piece.json` (for example a format fix) is allowed. The rule is:
`manifest_sha256` equals the SHA-256 of the bytes of `piece.json` at the head.

1. `registry/catalogue.json`, your row: `"status": "ready"` and
   `"manifest": "pieces/<family>/<name>/piece.json"`.
2. `docs/plans/release-plan.json`, your row in `entries`: the same `manifest`,
   `manifest_sha256` (the SHA-256 of the bytes of `piece.json`), `note` (equal
   to `contract` in `piece.json`) and `"disposition": "ready-contract"`. Each
   later edit of `piece.json` needs a new hash.
3. Generate, then check:

       mix elzoo.ledger
       python3 scripts/check-roadmap.py --write
       python3 scripts/check-roadmap.py

If your Piece ID has no row in the two files, stop. The coordinator adds the
rows first (section 9).

`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd` are
generated. Do not edit or hand-merge them. On a conflict, take the version of
`main`. After each merge of `main` into your branch, run step 3 again, also
when Git reports no conflict.

**Live state.** GitHub holds it. Do not write "claimed", "PR pending" or a
pull request number into `release-plan.json`.

**Local services.** Each worker uses its own disposable PostgreSQL database
through `ELZOO_TEST_DATABASE_URL`. Never share it between two runs. Never use
a personal or production database. At most three workers run Mix on one host
at the same time, and only one full check runs on one database server at a
time (the limit is database connections).

**Git.** Do not force-push. Do not rewrite published or shared history,
including commits pushed, supplied for review, or used by another worker as a
dependency. The sole owner may amend or reorganize their own unpublished local
commits before sharing without separate permission, while preserving all
intended work and respecting uncommitted changes. Do not change Git identity,
discard another worker's work, or bypass a protection or refusal. Do not commit
on `main`. When `main` moves and you have a conflict, merge it:
`git fetch origin && git merge --no-ff origin/main`.

**Subagents.** A worker can use subagents to read and to review. Only one
agent writes in a worktree at a time.

- Use a strong reasoning model for coordination, admission, Contract decisions and independent review; a general coding model for implementation; and a fast, low-cost model for mechanical work. Replace an implementation worker that overbuilds with the low-cost model.

## 4. Build

- The issue body decides scope and acceptance. Do not weaken a Contract or a
  test to get a green result.
- **Amending your task's text (ELZ-544).** If the text is wrong or incomplete,
  stop and comment on the issue with the passage and the reason. A correction
  of your own task's text may then ride in your pull request.
  - **What changes.** Only text below the `- Dependencies:` line. The lines
    from the title to the Dependencies line stay as they are, and that line
    stays the file's one and only Dependencies line, in the strict form
    `- Dependencies: none` or `- Dependencies: ELZ-NNN, ELZ-NNN`. Use only `\n`
    line breaks and no control character other than tab. For fenced code use
    only a line of three or more backticks at column 0, closed by the same
    backticks alone; any other fence-like line is refused, and outside such a
    fence so is a line that starts with `<` (raw HTML) or holds an HTML
    comment marker or a details or summary tag anywhere, also in inline code. Set `issue_body_sha256` in your job
    row of `docs/plans/release-plan.json` to the SHA-256 of the new file, in
    the same pull request (the check reads the net change of the pull
    request). Change no other field of the row and no other task's file or
    row.
  - **What still needs a publication.** A change of the Dependencies line, the
    title or any line above the Dependencies line, the task's paths or outputs,
    or another task's text. A pull request
    that changes only the task file, the plan file and the generated views is
    a publication too, and is refused.
  - **Narrowing needs the coordinator.** An amendment that removes or narrows
    an acceptance item, a negative control or a Contract rule needs the
    coordinator's decision as a comment on the issue, and the `Amended:` line
    (section 5) cites it by its URL. The queue requires that citation whenever
    an acceptance line or a negative-control line is removed or changed.
  - **When.** Commit the amendment before the ready mark. A later text change
    needs the coordinator to give the branch back, and a second review pass.
  - **No self-weakening.** Never amend a text to make a failing test or a
    missing case pass. That is still "do not weaken a Contract or a test to
    get a green result".

  `scripts/check-task-amendment.py` checks in the plan job what a machine can
  check of the first two points: which task files and job-row fields change,
  the title and the Dependencies line, the hash, and that the text has no line
  break other than a newline and no control character other than tab. The task's paths and
  outputs are prose: the reviewer checks them. The queue runs its own copy of
  the check before the merge, and counts a review record only from an owner,
  member or collaborator of the repository.
- Cure owns new pure decisions when it fits. Elixir/OTP and maintained
  libraries own runtime and integration work. A pure Operator does no I/O.
  Effects go through Adapters with declared Needs.
- Use upstream releases and ordinary `Enum`/`Stream` first. Write only the
  policy that is missing. Make no wrapper around an ordinary upstream API and
  no placeholder for a planned entry. Build only what the acceptance scenarios need: no extra layers, frameworks or hooks. Reviewers flag extra layers as findings.
- Take a discovered defect or regression as its own small, scoped task without asking whether to fix it. Follow the claim and shared-path rules; do not fold the repair into unrelated work.
- Layout: `pieces/<family>/<name>/` with `lib/`, `cure/`, `test/`, `examples/`,
  `README.md` and `piece.json`. `piece.json` owns the source list, the
  dependencies, the grounding of each claim and the Telemetry, Config and
  Control declarations.
- The release commit is the merge of [ELZ-411](https://github.com/balungpisah/elzoo/pull/1004) on `main` only if the `symbolic-check.yml` push run for that exact SHA succeeds. Jobs published after the release commit take stage `later` until the owner plans the next release.
- A Piece ID names one capability. From the release commit on, a ready Piece
  keeps its ID when it improves: a raised or removed limit, a new optional
  input or output, a new operation, a new storage design, a faster path or a
  fix. A change that a copy would notice is a breaking change: an accepted
  input is refused; an output, a stored format, a delivery guarantee or a
  failure guarantee changes; or a required Need is added. A breaking change
  keeps the ID too. Its pull request adds an entry to the `## Changes` section
  of the Piece README: the task, what breaks and how to move. A changed stored
  format comes with a reader of the old format or a stated migration step. A
  new Piece ID is only for a new capability or a split; the
  [capability model](docs/capability-model.md#admission-and-splitting-rules)
  decides which. A consumer is safe because it owns a copy: the copy changes
  only when the consumer takes again, its receipt names the revision, and
  `## Changes` lists what moved since that revision.
- The toolchain pins are in `.tool-versions` and `mix.exs`. Do not change them
  in a Piece task.
- The repository is public. Standard Git author, committer and co-author
  metadata, and platform authorship attribution, are allowed; automatic
  authorship metadata alone needs no rewrite or approval. The `Amp-Thread-ID`
  trailer that Amp adds to its commits automatically is such metadata: it is
  allowed, needs no approval, and published history is not rewritten to
  remove it. It is the only exception to the session-link rule below; do not
  copy its value into commit-message prose, issue/PR prose or files.
  Authored repository content, examples, commit-message prose, and issue/PR
  prose remain roles-only: include no person's name or private environment
  details. Do not include session links or publish hostnames, addresses, local
  paths, database names, credentials or session identifiers.
- Write a file under `docs/work/` only when the task body names that file as a
  deliverable. The pull request body is the record of the task.
- Test named Contract boundaries adversarially; a first green run alone is not
  enough. To repeat a test, use one launch: `mix test <path>
  --repeat-until-failure <n>`, not a shell loop. Make a negative control by a
  temporary edit in the worktree, run the test, record the failure, then revert
  the edit. Never commit the edit. A
  scratch copy does not work when the test finds the file by its path.

## 5. Local gate, then pull request

While you build, run the tests of your Piece:

    mix test pieces/<family>/<name>/test

Before you open the pull request, run the local gate. Before a later push,
repeat a passing check only when its checked diff or relevant inputs changed;
do not repeat it solely for ceremony. Exact-head hosted checks, current-base
and merge requirements still apply. For a Piece task, the local gate is the small gate:

    mix check --piece "$(git merge-base origin/main HEAD)"
    git diff --check

A Piece task of any weight may open its draft pull request and use the hosted
`check-piece` run on the exact head as its small-gate evidence instead of the
local run, because that job runs the same `mix check --piece` on the merge
checkout against current `main` on a clean runner; a second run on a loaded
development host adds hours and timeouts, not evidence. Record `Local gate:
hosted check-piece <run ID>` with the Piece's own tests and `git diff --check`
run locally. Where a task text published before ELZ-541 asks for the local
small gate or for `mix check --piece` against the merge base, whichever words
it uses, the exact-head hosted `check-piece` run recorded as above satisfies
that line. The weight of a Piece (untrusted input, authentication,
authorization, identity, secrets, cryptography, durable state, concurrency,
unknown outcomes, external-effect boundaries or native code) still decides its
review depth in section 6 and the adversarial cases and real-service evidence
that the paragraph "Choose local evidence" below asks for.

A Piece task changes only files in Piece directories, the index and generated
files of section 3, and documents. `scripts/ci-change-class.py` decides this.
The small gate runs format, compile, the ledger and Registry checks (including
compiled Piece references against their declared closure), the
classifier guard `scripts/test-ci-change-class.py`, the tests
of each changed Piece and of each ready Piece that depends on it, the root
tests that read the index, and the per-ID consumers of those IDs. One of the
root tests plans the export of every ready Piece together. A ready Piece that
the change touches and that has no per-ID consumer runs once in a copied
consumer of its own: its dependency closure is copied and compiled, and only
its own tests run there, with a limit of 300 s for that test, or the ID's own
limit from the table in `Elzoo.CheckSelection`. Compile warnings
(Elixir and Cure) are errors in every copied consumer. The gate still does not
see one thing: the tests of the dependencies do not run in the consumer of the
changed Piece. It is a selected check, not the full check. It refuses a change
with any other path.

For a change of shared executable paths, the local gate is:

    mix check --affected origin/main
    git diff --check

For shared executable paths, `--affected` selects everything. Then it runs each test of
the full check, but its marker still says `AFFECTED`: take the one slot of the
database server (section 3). After a change of `mix.exs`, `mix.lock`,
`config/` or a toolchain pin, run `mix check` with no flag. On a new checkout,
run `mix setup` first.

If a required local command cannot run on the host (for example PostgreSQL 19
with pgvector or MinIO is unavailable), record the command and exact reason
in `Local gate:`. The hosted check is the evidence for that command.

Choose local evidence from the exact diff and its root compilation, test and
runtime-loading paths, independently of hosted job selection. Ordinary
documentation and bounded pure policy use their existing focused gates.
Durability, authorization, identity, concurrency, unknown outcomes and
external-effect boundaries need relevant adversarial cases and real-service
evidence where applicable. Higher risk adds relevant scenarios and review,
not unrelated root tests by default. Shared executable paths, root
dependencies or pins, scripts or workflows, exports, transitive root
consumption, or uncertain impact keep the existing full/affected gate. This
does not waive checks required by a task Contract or excuse a known failure.

For an isolated spike plus non-executable reports, task or plan documents,
first establish isolation from the exact diff and root compilation, test and
runtime-loading paths. Run the spike's exact checks (Ash: `MIX_ENV=test mix
deps.get`, `mix format --check-formatted` and `mix test --warnings-as-errors`
with `MIX_ENV=test` from its directory; Gleam: its setup/check scripts), the
task's boundary/fault cases and relevant real-service checks, plus roadmap,
claims and diff checks. The hosted classifier is independent: an unregistered
spike path may select the full hosted check, but that alone does not require
an unrelated local root full run. `mix check --affected origin/main` keeps
its existing root fallback when actual shared impact requires it; it is not
a selective spike command. Root/Piece executable paths, root dependencies or
pins, scripts/workflows, exports, transitive root consumption or uncertainty
require the full/affected gate. A full hosted suite that did not execute the
spike is not spike evidence.

A strictly planned-only publication may use roadmap, live-roadmap, claims,
diff and the existing Registry test locally only when the exact diff preserves
every existing catalogue row and adds only planned entries without manifests;
changes no Piece, ready entry, manifest, provider, executable input, or
generated-ledger input beyond those planned additions; and has no uncertain
impact. Check those conditions against the exact diff. This is not docs-only
when the classifier says otherwise. The hosted classifier gives the strict
shape (added planned catalogue rows and their generated ledger rows, no edit
of an existing row) the docs-only check (ELZ-277). Hosted classification, full
hosted checks when selected, and publication main-green/freeze rules remain
unchanged: a planned-only publication changes the catalogue, so it is not a
text-only change (section 7) and keeps them.

Each push to a pull request starts the hosted check on the new head:

- a Piece-only change: the small gate, in the job `check-piece`;
- a change of documents only: about 1 minute;
- a spike-only change: `check-spike` (Ash checks only when Ash changed), with
  the Gleam workflow for Gleam paths; root work jobs and `check-piece` skipped;
- each other change: the full check, about 20 minutes.

That run is the merge evidence. For a Piece-only change, the full check runs
on `main` after the merge (section 7). So push finished batches, not each
small commit.

A hosted job can fail on a test that your change cannot affect. Then rerun
the run on the same head, with no push:
`gh run rerun <run ID> -R balungpisah/elzoo`. Rerun all jobs: the queue
refuses a partial rerun (`--failed`), because the green jobs keep the start
time of the earlier attempt. Record the first failure in the pull request
body. Open an issue for the flaky test, or comment on its open issue. A second
failure of the same test is a real failure.

Open the pull request as a draft when the branch is complete in itself. Use
this body, and leave out a line that does not apply:

    ELZ-###: <outcome in one sentence>
    Closes #<issue number>
    Contract: <unchanged | what changed>
    Amended: <each changed passage of the task file, quoted or named by its heading, and its reason (a finding, a fact of main with file and line, or the coordinator's comment)> | none
    Local gate: <each command and its exit code>
    Proof: <named Cure laws that Cure checked>
    Type check: <the checker and what it checked>
    Test: <named scenarios and negative controls>
    Monitored: <the observation and its environment>
    Upstream: <pinned library behavior that the claim relies on>
    Assumptions: <what is not verified>
    Limits: <claims that this task does not make>
    Shared paths: <each path outside the Piece directory, or none>
    Friction: <a step that cost time and gave nothing, or none>

Write `Amended: ` exactly so, at the start of a line, one item per line
(repeat the line for each item); the queue reads no other form and no
continuation lines.

Keep the five kinds of grounding apart. A test is not a proof. A monitor is
not a proof. An upstream contract is not our proof. Write "selected law
passes" or "listed scenarios pass", not "verified".

## 6. Review: one round

Every change that sets or changes a Contract (including task text), a security
decision, executable code, tests or index rows that mark a Piece ready gets one
independent review. A documentation or plan change that sets no Contract and no
security decision needs none; when unsure, review. Match the depth to the risk: a Piece with any weight listed in
section 5 gets the full review of "Reviewer by risk" in the coordinator guide; a
small low-risk Piece gets one light review. Do not repeat a review of
unchanged code.

Freeze the diff for review; the local gate can run alongside that review.
When the reviewed delta is unchanged, avoid repeated main chasing and local
gate runs; this does not waive section 5's required local gates, base and
exact-head requirements, or hosted checks on a new head.

- The reviewer is a different agent session, and a model of another family
  where one is available. Give it the issue body and the diff, not your summary. The
  review comment names the model of the reviewer. When no other model
  family is available, a different session of the same model is accepted
  (owner decision), and the comment says so.
- The reviewer reports all findings in one pass. Each finding is a `BLOCKER`
  (wrong behavior, a broken Contract, a claim with no evidence) or a `NOTE`.
- Correct all blockers in one batch. The second pass reads only the commits
  made after the first pass: the range `<first reviewed SHA>..<head>`, which
  its comment names. Re-review only when the reviewed code changed; do not start another loop for an unchanged open blocker.
- A reviewer that cannot run the tests says so. Then you run the tests that it
  names, and you record each command and its exit code in the review comment.
- For a `NOTE`: correct it if that is quick. If not, open a follow-up issue or
  decline it in one line.
- **An amended task text (section 4).** When the pull request amends its task
  text, the reviewer also judges every changed passage against its stated
  reason, and against the original text. A passage that weakens acceptance
  without the coordinator's comment is a `BLOCKER`. The `Reviewed:` line then
  reads `Reviewed: <SHA> (code and amended task text)`, with the full
  40-character SHA of the exact head, and the Findings line names each passage
  it accepts or refuses. A second pass reads
  `Reviewed: second pass <SHA>..<SHA>`, with both SHAs in full, and adds
  ` (code and amended task text)` when the text changed in its range. The
  queue reads records by an owner, member or collaborator of the repository:
  every comment with a line beginning `Reviewer:`, `Reviewed:` or `Verdict:`.
  Each must have the five lines once each, full SHAs and the verdict
  `no blocker open` or `blockers open` exactly, or it refuses the merge. A
  reviewer is the comment's author login with its `Reviewer:` line. Its records
  form a chain in posting order: a full record, then passes (`second pass`,
  `third pass`, ...) that start where its previous record ends, also after a
  merge of `main` (start at the previous record's SHA, not at the merge);
  `blockers open` records are part of the chain, and a later full record
  starts a new one. The merge needs one reviewer whose
  newest record reads `no blocker open` and ends at the exact head, with the
  mark on every record of its chain whose range changes the task file; no
  reviewer whose newest record reads `blockers open`; and no unmarked pass
  over a range that changes the task file. After the last review, nobody but
  the queue merges `main` into the pull request: any other merge needs a new
  record. A text change after the reviewed
  SHA is a change of reviewed code: it gets the second pass. The automated reviewer and the
  hosted checks run on the head that carries the amendment, because the
  amendment is committed before the ready mark.
- The record is one pull request comment for each pass. Write no review file.
  Use these five lines:

      Reviewer: <role>; <model>[, same model, different session (no other model family available)]
      Reviewed: <SHA>[ (code and amended task text)] | second pass <first reviewed SHA>..<head>[ (code and amended task text)]
      Findings: <BLOCKER or NOTE, each with file and line> | none
      Tests: <commands that the reviewer ran, and exit codes> | reviewer could not run tests; worker ran <command>: exit <code>
      Verdict: <no blocker open | blockers open>
- Answer each finding of the automated reviewer in its thread, and resolve
  the thread. Before the coordinator starts the merge queue, the automated
  reviewer's pass on the exact head has finished and every one of its
  threads is resolved (owner decision). A head that the queue makes by
  merging `main` into the branch within that run needs no new pass; a head
  pushed for a repair needs a finished pass, or the extra review below,
  before the queue starts again.
- Do not wait on an unavailable automated reviewer (owner decision). It posts
  nothing when it starts, and on a later head it may post nothing at all. So
  when it has posted nothing for the exact head 10 minutes after the later
  of the ready mark and that head's push (owner decision, 2026-11-22), or
  says that it is out of quota or
  unavailable, one extra independent review in a fresh session replaces its
  pass. A reviewer of another model family does it: GPT-6.1 Terra
  (`openai/gpt-6.1-terra`) at high effort (owner decision). A fresh session
  of the same model does it only when that reviewer cannot run; its Reviewer
  line then reads `<role>; <model>, same model, different session (<why the
  other-family reviewer could not run>)` instead of the template's
  parenthesis. This
  choice covers only this extra review and the recheck below; the reviewer of
  the main review is chosen as before. That review reads the commits since the automated reviewer's last posted pass (the
  whole diff when it posted none), looks for edge cases, races, bounds and
  error paths, and records the five lines; with no blocker open it is the
  gate. Before its verdict it reads this file, the change's task file and its
  Contract (the issue body, and for a Piece its `piece.json` and README), and
  its findings cite the rule lines it checked: this file's section and line
  numbers, and the task-file or Contract lines that each finding, or its
  "none", rests on, written after each finding or after "none" in the
  Findings line. The coordinator records on the pull request that the
  automated reviewer was skipped and why, and adds the pull request and the
  skipped range to "Skipped automated reviews" in the
  [coordinator guide](docs/development/13-coordinator.md). The coordinator
  may start the extra review of the exact head at once, at the ready mark or
  that head's push, without waiting; it still replaces the automated
  reviewer's pass only once those 10 minutes have passed with nothing posted
  for the exact head, or once that reviewer says that it is out of quota or
  unavailable (owner decision, 2026-11-22). If the automated reviewer posts
  a pass on the exact head before the queue starts, that pass and its
  threads gate as the bullet above says, even when the pass comes after the
  10 minutes or after the extra review is done (owner decision, 2026-11-22).
  On the head that it reviews, the automated reviewer sets a commit status
  with context `Devin Review`, set by `devin-ai-integration[bot]`; a status
  of that context from any other setter does not count (owner decision,
  2026-11-22). A `success` state of that status on the exact head means
  that the automated pass on that head has finished: no wait and no extra
  review is needed, and its threads are answered and resolved before the
  queue starts, as the bullet above says; the pass is clean only when it
  posted no thread (owner decision, 2026-11-22). While that status is
  `pending`, wait for it. If it is still `pending` 10 minutes after the
  later of the ready mark and that head's push, the extra review applies as
  when nothing is posted for the exact head, and any state other than
  `pending` or `success` counts as the reviewer saying that it is
  unavailable; in both cases any thread that it posted still gates as the
  bullet above says (owner decision, 2026-11-22). With no such status on
  the exact head 10 minutes after the later of the ready mark and that
  head's push, the 10-minute rule above applies unchanged (owner decision,
  2026-11-22). The coordinator records the skip on the pull request and
  adds the row to "Skipped automated reviews" only when the extra review is
  the gate when the queue starts; when an automated pass gates, nothing is
  recorded as skipped (owner decision, 2026-11-22). A Piece with any
  weight listed in section 5 keeps its full review; the extra review does
  not replace it.
- The same reviewer of another model family rechecks `domain/journal`,
  `domain/metering` and `delivery/dead-letter-store` once, under the same
  reading and citation rule. Each finding becomes its own task (owner
  decision).

A local command can be impossible on your host, for example when a service is
missing. Then record the command and the reason in `Local gate:`. The hosted
check is the evidence for that command.

When the required local checks (or recorded hosted substitution), the hosted check and the review are green, mark the pull
request ready for review. That is the request to merge. The automated reviewer
reviews only a pull request that is not a draft, so its pass starts then; the
coordinator starts the queue only after that pass on the exact head has
finished with its threads resolved, or after the extra review that replaces
it (above), and gives the branch back for any fix. From the ready
mark the coordinator owns the branch: do not push to it unless the coordinator gives it
back. You can claim the next task.

## 7. Merge and cleanup

The coordinator merges, one queue run at a time. A worker does not merge. A
worker with no coordinator takes the coordinator role for its own pull request.

- Mark a pull request ready before merging it; a draft is not eligible to merge.

    git fetch origin && git checkout --detach origin/main
    python3 scripts/merge-queue.py <PR number> [<PR number> ...]

The queue runs only from a clean checkout of the current `main`: check it out
before each run, also right after one, because the run's merges move `main`.

The queue takes only a pull request that is not a draft, from a branch named
`task/ELZ-###`. It updates the branch from `main` if necessary, waits for the
hosted check on the exact head and then merges with a merge commit. After it
merges a pull request that amended its task text, the queue sets the issue
body to the merged task file (a new task's issue of the one-PR path is only
verified: its body must already be the new file before the merge). The
required checks on `main` are `check-hosted` and `gleam-hosted`. Only the
identity that runs the queue can merge into `main`, including under protection
enforced for administrators, and a fork pull request is refused because its
required checks fail. A red push run on `main` freezes all merges except a text-only change (below) and the classified repair path in the coordinator guide.

**Text-only change** (owner decision, 2026-12-03, ELZ-554). A pull request
whose every changed path is a file under `tasks/`, or one of
`docs/plans/release-plan.json`, `docs/plans/views.md` and
`docs/plans/dependencies.mmd`, each with the modes `100644` or `000000`, and
nothing else, merges as soon as its own checks on its exact head are green and
its independent review is complete. It does not wait for the newest push run
of `main` to be green, and a red push run of `main` does not freeze it. It
keeps the review of section 6, one publication or amendment pull request open
at a time, `behind_by` `0` (merge `main` first), no merge while a queue run is
in progress, and the coordinator merges (coordinator guide, step 3). A change
of `registry/catalogue.json` or `LEDGER.md` is not text-only: the Registry and
the root tests read them, and their short check runs no Registry test. Where a
task text published before ELZ-554 makes a text-only change wait for a green
`main`, this rule replaces that line.

- Reuse qualifying push-check evidence, including for non-task plan-only and publication merges; branch name does not decide reuse. Require the exact head and tree, the current base for PR evidence, the latest successful complete attempt and GitHub-hosted identity. A docs-only short check also requires local docs-only classification, and the push run after the merge skips only on a completed green push run of the first parent; a text-only change (above) merges without one. Selected Piece evidence never skips the full main check. Keep the coordinator's main-green guards and merge paths unchanged, except that a text-only change does not wait for them (see [CI guide](docs/development/10-symbolic-ci.md)).

For a spike-only pull request, the queue accepts the spike marker only when
its own classifier agrees, with hosted exact-head evidence, no other marker
and no work job or Piece job running. The same freeze rule and first-parent
window below apply. The full check runs on main after the merge.

For a Piece-only pull request, the queue accepts the small gate only when its
own classification also says Piece-only. It does not wait for the push run of
`main`. The push run on `main` after the merge is the full check. Before a small-gate merge, the queue permits at most four outstanding first-parent commits after the newest covering green push run of `main`; at five it refuses until a newer covering green run. The coordinator also waits for a green `main` before each publication
that is not a text-only change ([coordinator](docs/development/13-coordinator.md)).

If the queue stops on a conflict, or on a red check of the index files after
it updated the branch, the coordinator repairs the branch or gives it back to
its worker: merge `origin/main`, take the generated files of `main`, run step
3 of the index files again, push, wait for the hosted check and start the
queue again. A coordinator that repairs a branch comments the repair SHA on
the issue.

After the merge, GitHub deletes the remote branch and closes the issue
(`Closes #...`). Clean up from the main checkout. Remove the branch only when
the second command succeeds:

    git fetch origin --prune
    git merge-base --is-ancestor task/ELZ-123 origin/main
    git worktree remove ../elzoo-ELZ-123
    git branch -D task/ELZ-123

A task is done when its pull request is merged. Do not delete a branch that
holds work that is not merged.

## 8. Blocked, refused or stale

- If a write is refused for permissions, branch protection or policy, stop and report the refusal. Do not bypass it with another identity, token, endpoint or merge method. The push-conflict recovery below applies only to a non-fast-forward conflict, not a policy refusal.
- **Blocked.** Comment on the issue: the exact command, its output, the last
  green commit and the decision that you need. Keep the branch. A dependency
  that is not merged is not a blocker: the task is not ready.
- **Push refused.** Fetch, then list the commits that another agent made on
  your branch:

      git fetch origin
      git log --first-parent --no-merges --oneline HEAD..origin/task/ELZ-123

  No output means that only the queue merged `main` into the branch: merge
  `origin/task/ELZ-123` and push again. Do the same when a coordinator comment
  on the issue names the listed commits as a repair. If not, another worker
  holds the claim. Do not discard your work and do not merge. Push your commits
  to a salvage branch, comment on the issue with its name, and pick another
  task:

      git push origin "HEAD:refs/heads/salvage/ELZ-123-$(git rev-parse --short HEAD)"

- **Stale.** A claim is stale when no pull request is marked ready and the
  last push to its branch is more than six hours old. This shows the last push
  (or the creation of the branch):

      gh api 'repos/balungpisah/elzoo/activity?ref=refs/heads/task/ELZ-123&per_page=1' --jq '.[0].timestamp'

  Read the issue comments first. If one reports work that is not pushed, the
  claim is not stale until 24 hours after that comment: ask on the issue for a
  push, and pick another task. If not, adopt the claim with an empty commit. The random token makes the
  commit unique, so only the first push succeeds. That push is the lock:

      git fetch origin
      git worktree add ../elzoo-ELZ-123 -b task/ELZ-123 origin/task/ELZ-123
      git -C ../elzoo-ELZ-123 commit --allow-empty \
        -m "ELZ-123: adopt $(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
      git -C ../elzoo-ELZ-123 push origin task/ELZ-123

  If that push is refused, another worker holds the claim: remove your
  worktree, run `git branch -D task/ELZ-123` (it holds only your empty commit)
  and pick another task. If it succeeds, comment "adopt" with the new
  tip SHA on the issue and continue the branch.
- Only the coordinator deletes a branch that is not merged, and only after it
  pushes an archive ref of the exact tip
  ([stale claims](docs/development/05-stale-claims.md)).

## 9. Coordinator

"Coordinator" is a role, not a person or a service. It sizes and publishes
tasks, adds the rows of a new Piece ID, and merges. Its steps are in
[coordinator](docs/development/13-coordinator.md). A worker does not need them.
