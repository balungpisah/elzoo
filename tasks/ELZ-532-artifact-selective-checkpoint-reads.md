# ELZ-532 — state/artifact: operations that need one version read the root, its path and that version's chunk, not every record

- Dependencies: ELZ-487, ELZ-491, ELZ-520, ELZ-528, ELZ-531

Refers to #1262. This is task 2 of 4 for that issue;
`ELZ-534` closes it. It is a designed change of the ready Piece `state/artifact`
under its existing ID:
- it changes every read path except the ones that act on every version;
- it narrows the damage rule once more (item 5).

So it is a **breaking** change by `AGENTS.md` section 4, with a `## Changes`
entry. It changes no stored format. It reads and writes the tree of
`ELZ-531` item 1 exactly as that task defines
it, including that task's incremental path-copy writer and constant
threshold. It merges directly after that task, on top of a merged tree
layout.

## Outcome and scope

Facts to confirm on the base you start from (all dependencies merged). If
one differs, stop and ask.

- **Load.** After `ELZ-531`, each successful seeded load reads every node
  and chunk of its selected tree and folds the actual rows after R through
  the sampled revision. It checks the witness at R when retained. An
  unpruned load without a usable root reads from 1.
- **Node format.** A node is a fixed-width binary. Only the root carries
  `max_version` and `head_version`. Each entry has `first`, `last`,
  `highest_committed` (the maximum over its subtree), `child_sequence`,
  `child_index` and the child's digest. A child is read with
  `read_checkpoint(stream, child_sequence, checkpoint_version() +
  child_index)`.
- **Writer.** The automatic writer attempts a checkpoint at a constant
  threshold (`checkpoint_rows`). An incremental write copies unchanged
  entries and writes only changed and new chunks and their paths.
- **What each operation takes from the loaded view on main** (`artifact.ex`):
  - `stage/4`: `max_version` only;
  - `abort/3`, `delete/4` and `status/3`: the record of their version;
  - `commit/4`: the record of its version and the head (`append_gate/3`);
  - `new_version/5`: the head (its gate) and `max_version`;
  - `put/5`: `stage` and then `commit`;
  - `head/4` and a `list` entry (`list_entry/4`): the head and its access
    terms;
  - `get/4`: the record of its version (`:head` resolves to the head);
  - `versions/3`, `reap/3`, `delete_all/3` (ELZ-487) and
    `sweep_unrecorded/4` (ELZ-491): every record.

## The design

1. **Selective load.** A new internal `load/4` takes what the operation
   needs: `:max_version`, `{:version, v}`, `:head`, or a combination.
   1. **Root.** Read the Store `head` and both root keys as ELZ-531's
      step 2.2 does, then check the root as ELZ-531 does:
      `valid?/1`, same stream, fold version, `low_water <= R <= revision`,
      exact cursor, single witness, strict decode of its at most F entries.
      Each node model uses `33 + 100 × k` bytes for k entries, at most
      `33 + 100 × F`. The Store digest covers the canonical checkpoint
      bytes, including framing, of each node the load reads.
   2. **Tail.** Read the tail from R (from R+1 when R == `low_water`), with
      the witness check and the restart of ELZ-531 (step 2.8). Process the
      actual tail through the sampled revision. Automatic writes target a
      threshold; failed or skipped writes, direct appends, concurrency,
      rejected roots or disabled writes can leave a longer tail.
      - Collect the versions that the tail rows name.
      - Versions above `max_version` are new since R. They seed from their
        rows and must be contiguous from `max_version + 1`.
   3. **Descend.** Descend from the root to the chunk of each needed
      version, and to the chunk of every version the tail names, because
      the immutable-field and transition checks need that version's record
      at R. Each descent reads one node per level and then the chunk. Paths
      share nodes, and each node is read once. Every node and chunk read
      gets ELZ-531's check (step 2.4): `valid?/1`, the parent's
      digest, a strict decode, the range partition, `highest_committed`
      equal to its children's maximum, and the root's witness digest on a
      child at R.
   4. **Fold.** Fold the tail onto the chunks read and onto the new
      versions.
   5. **Head.** The head is the highest committed version among:
      - `head_version`, if the tail did not change it;
      - the committed versions of the chunks read, after the fold;
      - the committed new versions.

      If the tail moved `head_version` out of `committed`, find the highest
      committed version below it.
      - An entry whose subtree holds no chunk that the tail touched has an
        exact `highest_committed`.
      - An entry whose subtree holds such chunks was read on the way to
        them, and its value is recomputed from its children after the fold.

      Go right to left over the root's entries below the deleted version.
      Recurse into an entry when its value (recomputed or exact) is
      non-zero, and go on to the next entry to the left when the recursion
      finds none. Untouched subtrees are entered only when their exact value
      is non-zero, so the descent reads at most depth nodes and one chunk
      beyond the paths already read for the tail. The README says so.
   6. **`max_version`** is the root's value, or the highest new version from
      the tail.
   7. **Fallback.** Use ELZ-531 steps 2.6 and 2.8. A child that disappears
      with a raised `low_water` triggers one restart. If the restarted load
      cannot use its newest root on a retained stream, try the anchor at
      `low_water`. A usable anchor serves the read. Without one, return
      `{:store_damaged, :incomplete_prefix}`. On an unpruned stream the
      fallback reads from sequence 1.
2. **Which operation reads what.**
   - `stage/4`: the root and the tail only. It reads a chunk only when the
     tail names a version in it.
   - `abort/3`, `delete/4`, `status/3`, and `get/4` with a version number:
     the path to the version's chunk.
   - `get(art, caller, id, :head)`, `head/4` and each `list` entry: the path
     to the head chunk.
   - `commit/4`: the paths to the version's chunk and the head chunk.
   - `new_version/5`: the path to the head chunk.
   - `put/5`: as `stage`, then as `commit`.
   - **Plus:** each operation reads the paths to the chunks the tail names,
     and the head descent of step 1.5 when it needs the head and the tail
     deleted it.
   - **Still the whole tree:** `versions/3`, `reap/3`, `delete_all/3`,
     `compact/3` and `compact_index/2` keep ELZ-531's full load. Say
     so in the README. `reap/3` and `delete_all/3` become selective in
     `ELZ-534`.
   - **`sweep_unrecorded/4`** first loads the stream with the existing
     fail-closed ordering, then lists one page and validates every key
     against the caller's prefix. Its fresh load uses the sampled
     `max_version` and reads the requested version paths for both
     supported layouts, `v<version>/<hex>` and
     `v<version>/<stage>/<hex>`, when the version is at or below that
     maximum. Compare each listed key with the stored record's
     `object_key`, including staging and deleted records. Keep both the
     recorded keys and any earlier-layout key above `max_version` that
     an older copy may still record. Delete the other page keys.
     Successful seeded costs include the actual tail, tail paths and
     listed-key paths. Item 1's fallback can add a full read.
   - **Unchanged:** the index load. `list`'s id set and the index writer
     belong to `ELZ-533`.
3. **The writer from a selective load.** ELZ-531's incremental
   path-copy writer runs unchanged, from what a selective load holds:
   - it writes the chunks it read whose records changed, and the new chunks
     for new versions;
   - it writes the nodes on their paths, which it read on the way down, and
     the root last;
   - it copies every other entry.

   When the write adds new versions, it first reads the right-edge path
   (depth nodes) and the last chunk, with the checks of step 1.3, unless the
   load already read them. That adds at most depth nodes and one chunk to a
   writing operation.

   The constant threshold stays `checkpoint_rows`. For an incremental
   write, use ELZ-531's storage estimate with actual T = R' − R, the
   largest chunk model the write uses, resulting depth and effective
   fanout. The writer never names a child below the `low_water` of the head
   it loaded under. If compaction intervenes, see step 1.7.
4. **Unchanged.** The stored formats, the row format, result shapes, access
   rules, `list` pagination, the index, and the threshold.
5. **Contract change, stated openly.**
   - **A selective operation** validates the root, the nodes and chunks on
     the paths it reads, and the rows after R. A damaged or missing node or
     chunk that it does not read is not detected by it and does not affect
     its answer.
   - **An incremental write** copies the entries of chunks and nodes it did
     not read. So such damage is carried into later trees until a
     full-view operation meets it (and falls back) or `compact/3` rewrites
     every chunk.
   - **The full-view operations** (item 2) still read every node and chunk,
     detect such damage, and fall back as ELZ-531 says.
   - **Where it is written:** `piece.json` `contract` and the damage
     paragraph of the README.
   - **The cost text.** Replace ELZ-531's per-operation cost
     sentence (the one that holds "until
     `ELZ-532` merges") with:
     > A successful selective seeded load reads the root, the remaining
     > nodes and chunk on each required path, and the actual rows since
     > the root through the sampled revision, plus the witness at R when
     > retained. Paths depend on the requested version, head and versions
     > named by tail rows. Their cost depends on effective fanout, chunk
     > size and actual depth. Packed full trees have logarithmic depth;
     > incremental trees follow ELZ-531's level-byte limit. Unpruned
     > fallback reads from 1. The threshold targets a short tail without
     > imposing a hard bound.
     > `sweep_unrecorded/4` reads the paths for distinct versions at or
     > below the sampled maximum named by listed keys in either supported
     > layout. It shares the paths with the fresh load's tail paths.
     > `versions/3` and `compact` decode every record.
     > Until `ELZ-534` merges, `reap/3` and
     > `delete_all/3` also decode every record and retry the object delete
     > of every deleted version, because the Contract records no confirmed
     > cleanup.
   - **ELZ-520's test:** replace the per-entry counts of the seeded case
     with the selective counts (root, path nodes, one chunk, tail).
   - **`## Changes` entry:**
     - what breaks: a selective operation does not report damage in a node
       or chunk it does not read, and an incremental write carries such
       damage forward;
     - how to move: no migration. `checkpoint_rows: :never` disables
       automatic writes; a root-free, unpruned stream keeps the
       full-history rule. Reads continue probing both root keys.
   - **No migration:** trees written by ELZ-531 are read as they
     are.

Files changed in `state/artifact`: `lib/elzoo/artifact.ex`,
`lib/elzoo/artifact/checkpoint_tree.ex`, `test/elzoo/artifact_test.exs`,
`test/elzoo/artifact_postgres_test.exs`,
`test/support/artifact_test_helper.exs`, `README.md` and `piece.json`. No
change to `cure/` or `examples/`.

Paths: `pieces/state/artifact/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

The tests use the Memory Store with FakeS3 unless marked. Count with ELZ-531's Store wrapper or with `:erlang.trace_pattern` call counts. Every
count line is a finite scenario test, not a proof. In the PR body, write
"listed scenarios pass" (`AGENTS.md` section 5).

1. **Seeded cost depends on chunk size, fanout, actual tail length
   and depth.**
   - **Setup:** `checkpoint_fanout: 4`, `checkpoint_chunk_records: 8`,
     `checkpoint_rows: 16`. Build one artifact with V = 40 versions (depth
     2) and one with V = 800 (depth 4). Versions may be built with `put`, or,
     for speed, with a test helper that appends valid lifecycle rows
     through the Store. Uploads are then needed only for the versions that
     `get` reads.
   - **Tail:** write packed full roots at R using `compact/3` and
     limits that fit every intended eight-record chunk and four-entry
     node including Store framing.
     Then append T = 3 rows: stage and commit a new version, and delete
     version 2.
   - **Calls measured:** `head/4`, `get/4` of version 1 and of `:head`,
     `status/3` of version 5, `commit/4`, `delete/4` and `abort/3` of a
     fresh version, `stage/4`, `new_version/5`, `put/5`, and one `list`
     entry.
   - **What is counted:** decoded version records (`Record.event/2` and the
     chunk decode), the nodes decoded, and the Store calls by kind (`:head`,
     `:latest_checkpoint`, `:read_checkpoint`, `:read`).
   - **Required:**
     - Count each distinct checkpoint node or chunk on the paths
       required by item 2 and the tail once, including the root once.
       Include any extra right-edge path when testing a write at the
       threshold.
     - Its decoded records are at most 8 × (chunks read) plus the tail rows.
     - Pin the counts for both V. The only difference allowed between them
       is the depth term.
     - `stage/4` at the threshold reads the right-edge path and the last
       chunk, and nothing else beyond its tail paths (count it).
     - `sweep_unrecorded/4` with `page_size: 10` reads at most 10 paths for
       both V = 40 and V = 800.
   - **Controlled sub-threshold tail.** Rerun with
     15 rows touching the same five selected chunks in each tree, three
     valid tail rows per chunk, using distinct versions where needed.
     Count the union of node reads over the selected paths.
     The tail term is the same for both, and the only difference is again
     the depth term.
   - Record ELZ-531's counts for the same scenario (every record and
     node decoded, so 40 against 800).
   - Marked (PostgreSQL), for `head/4` and `get/4`.
2. **Answers unchanged.** ELZ-531's case 2, run with
   `checkpoint_fanout: 4`, `checkpoint_chunk_records: 8` and
   `checkpoint_rows: 16`, gives the same answers as the unseeded copy for
   every operation. It must also hold in these cases:
   - **Head deleted in the tail:** the tail deletes the head version, and
     the next committed version lies two chunks and one node below. The
     descent reads at most depth nodes and one chunk (count it).
   - **Every version below deleted:** the head descent finds no committed
     version and gives no head.
   - **Stale maximum.** The tail deletes the head version and every
     committed version of the next subtree to its left. The head is found
     in the subtree after that, and the reads beyond the tail paths are at
     most depth nodes and one chunk.
   - **`sweep_unrecorded/4`.** It deletes the same keys as ELZ-531's
     full-view sweep, for a page that mixes recorded keys, keys of deleted
     versions, unparseable keys and keys of versions above `max_version`.
   - The tail touches versions in three different chunks under different
     nodes.
   - A `commit/4` whose head lies in another subtree than its version.
3. **Damage.**
   - **Unread node or chunk.** A node or chunk that a selective operation
     does not read is removed or altered. That operation answers as on an
     intact stream: the declared rule.
     - `versions/3` falls back (unpruned), or fails closed (pruned, with no
       usable anchor), as ELZ-531 says.
     - An incremental write after it still names the damaged child (the
       declared carry-forward), until `compact/3` rewrites it. Check both.
   - **Read node or chunk altered:** the tree is unusable, and the read
     falls back.
   - **A corrupt row after R** fails closed as before.
4. **Incremental writer from a selective load.**
   - After a selective operation writes a root, unchanged entries keep
     their earlier `child_sequence` and digest. A later full-view load
     (`versions/3`) seeds from that new root: its Store `:read` starts at
     the new root's R′ (or R′+1), not at 1. It agrees with the unseeded
     copy.
   - **Compaction race.** A `compact/3` runs between a selective load and
     its automatic write, so the root written after retention names a
     removed child. A read that sampled the new floor rejects that link
     and falls back to the compaction's anchor. A read whose sampled
     floor predates retention restarts once if a required child has
     since disappeared. Both give the base answer when the anchor is
     usable. The next automatic write produces a usable tree.
5. **Negative controls.** Each is a temporary edit that is reverted and
   never committed. Record each output.
   - (a) `head/4` reads the whole tree: case 1's counts differ between
     V = 40 and V = 800 beyond the depth term.
   - (b) Use `head_version` without checking whether the tail changed it:
     case 2's head-deleted case returns the deleted version.
   - (c) Skip reading the chunks the tail touches, so a tail row is folded
     without its version's prior record. Case 2's three-chunk case answers
     `status/3` of a tail-touched version wrongly. Or it misses an illegal
     transition that case 3 injects: a `committed` row for a version that
     is `deleted` at R.
   - (d) Fail closed instead of falling back when a referenced child was
     removed below `low_water`: case 4's race fails.
   - (e) Copy an unchanged entry with a new `child_sequence`: case 4's first
     bullet fails on its assertion that the full-view `:read` starts at R′.
   - (f) In the head descent, take the right-most entry without checking
     `highest_committed`: case 2's head-deleted case reads a chunk with no
     committed version and gives a wrong head.
   - (g) Use each entry's stored `highest_committed` without recomputing it
     for tail-touched subtrees: the stale-maximum case gives no head, or the
     wrong one.
   - (h) In `sweep_unrecorded/4`, treat a listed key as recorded by its
     version number alone, without comparing it with the record's
     `object_key`: a key of a recorded version with another hash is kept,
     and the sweep case fails.
   - (i) Let a writing `stage/4` skip the right-edge read and build the new
     root from what it read. The new version's range is then not under the
     root's entries, so the root check (ranges partition
     `1..max_version`) rejects the tree. The next read falls back, and case
     1's `stage/4` count, which requires the next `head/4` to seed from the
     tree written at the threshold, fails.
6. The README, `piece.json` (`contract`, `limits`, `grounding`) and the
   `## Changes` entry of item 5 are updated and consistent. The dependent
   ready Pieces and per-ID consumers pass.
7. Run `mix test pieces/state/artifact/test`,
   `mix check --piece "$(git merge-base origin/main HEAD)"` and
   `git diff --check`, and report the commands and exit codes. This task
   changes the read paths of a durable-state Piece, so it needs the local
   small gate, a full independent review, a green exact-head hosted
   `check-piece`, and the automated review pass (or its authorized
   replacement) before the merge queue.

## Limits: what still grows after this task

- **`versions/3`** decodes every version record, because its answer holds
  V records. A reviewer can test that it returns V records.
- **`compact/3`** writes and reads a whole tree, because `retain` deletes
  every checkpoint below `through`, so the anchor must be whole at R.
- **Until `ELZ-534` merges,** `reap/3` and
  `delete_all/3` retry the object delete of every deleted version on each
  call, because the Contract records no confirmed cleanup. Removing that
  needs a recorded cleanup state, which is a separate Contract change in
  that task.
- **Tree depth.** Each seeded descent reads one node per level and its
  chunk. Packed full trees use logarithmic depth. Incremental trees can
  grow deeper through splits, up to ELZ-531's level-byte limit.
  - **Why it stays: the Store's read model.** A child must be read as of
    the root's revision R. `latest_checkpoint` returns the newest child of a
    fold version, which a later write can have replaced, so it is not a read
    as of R. The only read as of R is `read_checkpoint(stream, s, version)`
    with the child's exact sequence s.
    - Children are rewritten at different sequences, so s must be recorded
      by a parent that is itself read as of R.
    - The Store reads a value whole, with no partial read, so a parent that
      records more than a bounded number F of children costs more than a
      bounded read.
    - So reaching one of n children as of R needs a chain of parents from
      the root of length at least `log_F(n)`. A packed full tree reaches
      `max(1, ceil(log_F(n)))` node levels.
  - **How a reviewer can test it:** case 1 pins the counts at two depths,
    and they differ only by the depth term. Four packed levels at
    effective F = 64 can address 16,777,216 chunks by fanout, subject to
    ELZ-531's lower Store child-count ceiling.
  - **The head descent:** "the highest committed version below v" uses the
    same path, through `highest_committed` on every entry, so it adds no
    other growing term.
- **The tail** is the actual rows since the selected checkpoint, plus the
  witness when retained. The constant write threshold targets a short
  tail. It does not bound failed or skipped writes, direct appends,
  concurrency, rejected roots or disabled automatic writes.
- **The index** is ELZ-533's.
