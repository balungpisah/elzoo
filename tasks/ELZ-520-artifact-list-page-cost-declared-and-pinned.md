# ELZ-520 — state/artifact: the Contract states what a list page reads, and a test pins it

- Dependencies: ELZ-487, ELZ-491

Closes #1221. A change of the ready
Piece `state/artifact` under its existing ID. No code path changes: the
repair is the Contract statement of the page cost and a test that holds the
code to it. ELZ-487 and ELZ-491 change the same `README.md`, `piece.json`
and tests of this Piece, so this task merges after both.

## Why the read itself does not change

The issue shows that `list/4` cannot answer from the index rows:

- Per listed id, `list` needs the current head (the highest version whose
  latest state is `committed`, which `commit`, `delete` and `reap` of any
  version move), that head record's access terms and
  `access_expires_at_unix_ms`, and the Contract's fail-closed validation of
  every row `1..revision` of the artifact stream. Only the artifact stream
  holds the first two, and the third needs all of it.
- The index row must not carry the head: the index and artifact streams have
  no cross-stream transaction and the index is best-effort, so a carried head
  can be stale after `delete` or `reap` and `list` would list a deleted
  version and disclose its record. A revision check against the Store head
  would catch staleness but would skip the fail-closed validation, which
  weakens the Contract.
- So each entry costs exactly what `head/4` costs on that artifact, and the
  Store has no read across streams to batch the N stream reads. The growing
  factor is an artifact's history, which every operation of the Piece pays
  (every entry point loads the stream first). Making that smaller is an
  artifact-history checkpoint for all operations, which a separate task,
  artifact-history-checkpoint (not yet published), builds after this one. This task
  states the cost as it is until then.

Do not move head data into the index and do not skip or shorten the entry
load. If you find a way to lower the page cost without either, stop and
comment on the issue before you build it.

## Outcome and scope

Facts checked on `main` at `ac5701ff`; `pieces/state/artifact` is unchanged at `087ae9a3`. ELZ-487 and ELZ-491 change this Piece
first; confirm each fact on the base you start from. If one differs, stop and
ask.

- `list/4` (`lib/elzoo/artifact.ex` 523-556) calls `index_rows/2` (whole
  tenant index, 1,097-1,128), then `list_entry/4` (558-571) for each id of
  the page, which calls `load/3` (970-983: one Store `head` read, then every
  row `1..revision` in 1,000-row `Log.read` pages, fold, damage checks) and
  uses only the head and its access terms.
- `head/4` (431-447) does the same `load/3` for one artifact.
- `README.md:223-224` declares only "`list` pages re-read the index stream
  (bounded per call by index size)". The `piece.json` limit on the index and
  `list` (the one that begins "The tenant index is a separate stream") does
  not name either cost.
- Measured on the base (Memory Store, FakeS3; see the issue): a 20-entry page
  where one artifact has 200 versions decodes 438 artifact rows (400 for that
  artifact, 2 for each of the other 19), the same rows that `head/4` decodes
  for each.

## The repair

1. **Documents.**
   - `README.md`, replacing the sentence at 223-224: a `list` page reads the
     whole tenant index stream (every `artifact_index` row of the tenant, one
     per `stage` call, deduplicated at read), then loads the full stream of
     each id on the page exactly as `head/4` does (one Store head read and
     one read per 1,000 rows, every row decoded and validated), so a page
     costs up to `limit` artifact loads, each linear in that artifact's
     recorded history (two or three rows per version), plus the index read;
     the streams are never pruned (the existing retention rule), so both
     costs only grow. Add one sentence on why: the head and its access terms
     live only in the artifact stream, and the fail-closed rule needs every
     row of it; the index does not carry them because it commits separately.
   - `README.md`, replacing the Limits clause "no artifact-history checkpoint
     or recovery migration is supplied in this slice." (216-217) with:
     "no artifact-history checkpoint is supplied: every operation on an
     artifact (`stage`, `commit`, `abort`, `put`, `new_version`, `head`,
     `get`, `versions`, `delete`, `reap`, `status` and each `list` entry)
     reads and validates every row ever written to that artifact's stream,
     at most three rows per version (staged, committed, deleted), and the
     stream never shrinks: `delete` and `reap` add rows, and prefix retention
     fails closed. The cost of one operation therefore grows linearly with
     the number of versions ever written under that `artifact_id`. Use a new
     `artifact_id` for an unbounded series of contents, as
     `state/recipe-store` (one id per content hash) and
     `workflow/tool-result-limit` (one id per effect key) do."
   - `piece.json`: the `list` limit (the one that begins "The tenant index is
     a separate stream") gets the page-cost statement in one sentence; the
     limit that begins "Self-contained artifact rows do not establish complete
     history after retention" replaces its last sentence ("No
     artifact-specific history checkpoint or retention recovery is
     supplied.") with the cost sentence above; add a `grounding` claim for
     the new test. `contract` keeps its text.
   - `## Changes` entry: the task ID; nothing breaks (no code change); the
     page cost is now stated and tested.
2. **Test.** A new scenario in `test/elzoo/artifact_test.exs` on the Memory
   Store and FakeS3 that counts Store calls through the Store term (a
   counting Store module that forwards to the Memory Store, kept in
   `test/support/artifact_test_helper.exs`, or `:erlang.trace_pattern`
   call counts as the issue's probe did), and decoded artifact rows:
   - one tenant with 20 artifacts of one version and one artifact of 200
     versions; `list(art, caller, 21, nil)` returns all 21 entries. Pad the
     long artifact's stream past 1,000 rows with foreign rows
     (`H.append_foreign!/2`, as L34 does) so that its load takes two `:read`
     calls; this keeps the setup fast;
   - per listed artifact, exactly one Store `:head` read of its stream and
     `ceil(revision / 1000)` Store `:read` calls on it; for the index, one
     `:head` read and `ceil(index_rows / 1000)` `:read` calls; no `:head` or
     `:read` call on any other stream. Count only the `:head` and `:read`
     operations by stream. Do not count `:capabilities`: it belongs to
     `state/event-log`'s `Log.read/4`, not to this Piece;
   - the rows decoded for the page equal the sum of the rows that `head/4`
     decodes for each listed artifact;
   - a page that lists only short artifacts after the long one
     (`list(art, caller, 1, 1)` or similar) decodes none of the long
     artifact's rows.
   Pin the exact counts that the base produces; the repair changes none of
   them.

Files changed in `state/artifact`: `test/elzoo/artifact_test.exs`,
`test/support/artifact_test_helper.exs` (only if the counting Store goes
there), `README.md`, `piece.json`. No change to `lib/`, `cure/` or
`examples/`.

Paths: `pieces/state/artifact/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

1. The new scenario passes on the branch and records its counts in the PR
   body. It passes on the unchanged base as well (it pins behaviour; the
   repair is the declaration), and the PR says so.
2. Negative controls, each a temporary edit in `lib/elzoo/artifact.ex` that is
   reverted and never committed, each failing the new scenario: (a) in
   `list_entry/4`, call `load/3` twice (the count of reads per entry fails);
   (b) in `list_entry/4`, return `:skip` for an id without loading it (the
   entry count and the decoded-row sum fail); (c) in `index_rows/2`, read
   the index twice (the index read count fails). Record the outputs.
3. Existing tests pass unchanged, including the `list` damage and
   propagation scenarios (`list` still fails the whole page on a damaged or
   unreadable entry).
4. The README and `piece.json` sentences above are present;
   `rg "bounded per call by index size|recovery migration is supplied in this slice" pieces/state/artifact`
   finds nothing.
5. Run `mix test pieces/state/artifact/test` (the MinIO scenarios need
   `ELZOO_TEST_S3_*`; if they cannot run, record the command and reason),
   `mix check --piece "$(git merge-base origin/main HEAD)"` and
   `git diff --check`; report the commands and exit codes. The Piece holds
   durable state, so it keeps the local small gate; one independent review
   (`AGENTS.md` section 6), a green exact-head hosted `check-piece` and the
   automated review pass (or its authorized replacement) before the merge
   queue.

## Limits

- No change to what `list` reads, returns or refuses, to the index, or to the
  stored format.
- No artifact-history checkpoint; the per-artifact cost stays linear in its
  history for every operation of the Piece, as stated, until
  the artifact-history-checkpoint task (not yet published; it depends on
  this task) adds one. That task replaces the cost sentences and updates the counts this
  test pins.
