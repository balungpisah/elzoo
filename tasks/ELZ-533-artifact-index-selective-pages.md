# ELZ-533 — state/artifact: list pages read only their index positions, and the membership tree for the index tail

- Dependencies: ELZ-487, ELZ-491, ELZ-520, ELZ-528, ELZ-531, ELZ-532

Refers to #1262. This is task 3 of 4 for that issue;
`ELZ-534` closes it.
It is a designed change of the ready Piece `state/artifact` under its
existing ID. It makes a `list` page, and the index checkpoint writers in
`stage` and `list`, independent of the size of the tenant's index:
- **pages inside the seeded range** read only the index chunks that cover
  their positions;
- **pages that reach past it** deduplicate the index rows written since the
  checkpoint with a lookup in the hash-keyed membership tree.

It adds no stored format. The position tree and the membership tree are
both defined and written by `ELZ-531` (its item
1), so every index tree that this task reads already carries both.

## Outcome and scope

Facts to confirm on the base you start from (all dependencies merged). If
one differs, stop and ask.

- The index stream `artifact-index/<tenant>` holds one `artifact_index` row
  per `stage` call. Its view is the deduplicated id list in first-seen
  order, by position.
- After ELZ-531, the index view is stored as a position tree (kind
  `2`): the root at R under `checkpoint_version()` or `anchor_version()`,
  with the id count in its header, chunks of at most
  `checkpoint_chunk_records` ids by position, and path-copy writes at the
  constant threshold `checkpoint_rows`. Beside it, at the same R, is the
  membership tree (kind `3`, under `membership_version()` or its anchor
  key), keyed by the u64 prefix of SHA-256 of the id. Both `stage` (after
  its index append) and `list` write both trees, the membership root before
  the position root.
- After ELZ-531, `list/4` and the index writer load the whole index
  view (every node and chunk), fold the index rows after R, and
  deduplicate them against the whole id set. ELZ-531's Limits name
  this task as the one that removes that cost.
- `list(art, caller, limit, cursor)` takes the positions `o+1..o+l` of the
  deduplicated list (o = `cursor` or 0, l = `limit` ≤ 100) and returns
  `next_cursor = o + l` when `o + l` is below the total count, else `nil`.
  Each listed id is then loaded (selectively, after
  `ELZ-532`).

## The design

1. **Why a page inside the seeded range needs no tail.** Let N be the
   seeded id count, from the index root's header. Every index row after R
   comes after positions 1..N. A tail row either repeats an id in 1..N,
   which is dropped, or adds a new id at N+1 or later. So positions 1..N are
   final, whatever the tail holds.
   - **A page with o + l < N** is exactly the seeded positions o+1..o+l, and
     its `next_cursor` is o + l, because the total is at least N > o + l.
     It reads the root, the path nodes to the chunk or chunks that cover
     o+1..o+l, sharing path nodes, and no tail. The chunk count is the
     number of actual overlapping nonempty chunks, at most one per
     position.
   - **A page with o + l ≥ N** needs the total count, and the ids after N
     when o + l > N. Only then are the index rows after R read and
     deduplicated against the seeded set, with the membership lookup of
     item 2.
2. **Reading the membership family of `ELZ-531`
   item 1.** A reader that holds a usable position root at R reads the
   membership root at the same R, under the same family key, and checks it
   as that task's item 1 says: the root check with the same witness, an id
   count equal to N, the step 2.4 checks with key ranges, and the ids of
   each chunk hashing into its range. To check whether id x is in the seeded
   set, descend from the membership root by key: depth nodes and one chunk.
3. **The page read, end to end.**
   1. Store `head` and both index root keys, as ELZ-531's step 2.2
      does, then ELZ-531's root check.
   2. **If o + l < N:** when R > `low_water`, read row R alone (one `:read`
      of limit 1) and check its digest against the root's witness. Then
      descend to the position chunks covering o+1..o+l and return them, with
      `next_cursor = o + l`.
   3. **Otherwise:**
      - read from R and validate the witness when R is above `low_water`;
        otherwise read from R+1. Use the actual tail through the sampled
        revision and ELZ-531's restart rule;
      - read the membership root at R and, for each distinct tail id, look
        it up;
      - the tail ids not in the seeded set, in first-seen order, take
        positions N+1, N+2, …, and the total is N plus their count;
      - read the position chunks for any part of the page at or below N,
        take the rest from the new tail ids, and set `next_cursor` against
        the total.
   4. Each listed id is then loaded by the selective load of ELZ-532.
   5. **Fallback.** A position root with no usable membership root at R (a
      damaged membership root, node or chunk that the page reads) makes the
      page use ELZ-531's full index load. The next index write that
      meets the damage writes a membership tree, path-copied from a full
      load. Other fallbacks and restarts are ELZ-531's.
4. **The index writers, made selective.** `stage` (after its index append)
   and `list` attempt the index checkpoint at the constant threshold when
   eligible, as in ELZ-531. They now load selectively:
   - the position root, the right edge path of the position tree, the tail,
     and the membership root and lookups for the tail ids.

   They then write:
   - the position chunk(s) at the right edge for the new ids, and their path;
   - a membership leaf chunk for each bucket that receives a new id, split
     when it exceeds `checkpoint_chunk_records` (except equal keys), and
     the nodes on those paths, with splits when a node exceeds F;
   - the membership root, then the position root last.

   Every other entry of both trees is copied with its `child_sequence` and
   digest. Estimate successful incremental writes by the actual distinct
   tail IDs handled by each tree. For a tree with I such IDs use
   `2 × (I + 1) × (B + d × (33 + 100 × F))` model bytes, with that tree's
   largest encoded chunk model B, resulting depth d and effective F.
   Add the two estimates when reporting combined index storage.
   - `compact_index/2` writes both trees in full at R, as in ELZ-531.
   - `list` writes only on a page that read the tail (o + l ≥ N). `stage`
     covers the rest.
5. **Unchanged.** The position tree format, the artifact trees, `list`
   results and pagination, the index's best-effort consistency, and every
   other operation.
6. **Contract and cost text.**
   - **ELZ-520's cost sentences.** In `piece.json` and the README, replace
     ELZ-520's `list` page cost sentence (as ELZ-531 left it, "until
     `ELZ-533` merges") with:
     > The selective index-read path of a successful seeded `list` page reads the index root, path nodes
     > and the actual position chunks overlapping the page, with at most
     > one nonempty chunk per position. It validates the witness when
     > retained. A page reaching the tail also reads the actual rows after
     > R through the sampled revision and one membership path per distinct
     > tail ID. The page then selectively loads each listed artifact.
     > Optional index checkpoint writing has the separate cost in item 4.
     > The index path cost
     > depends on actual tree depth; packed full trees have logarithmic
     > depth and incremental trees follow ELZ-531's level-byte limit.
     > The threshold targets a short tail without imposing a hard bound.
     > A failed membership read can fall back to a full index load,
     > including the entire position tree if its root can seed the load.
     > Without a usable root, an unpruned fallback reads from sequence 1.
   - **ELZ-520's test.** Replace its index counts with the counts of
     acceptance 1. ELZ-531 added the seeded case, and ELZ-532
     replaced the per-entry counts.
   - **The damage rule,** stated for the index as ELZ-532 states it for
     artifacts:
     - a page validates the root, the nodes and chunks it reads, and the
       tail rows it reads;
     - damage elsewhere in either tree is not detected by it and is carried
       forward by path-copy writes, until a full index load
       (`compact_index/2` or the fallback) meets it.
   - **`## Changes` entry:**
     - what changes: `list` pages and the index writers read only their
       positions, the tail and the membership paths; `list` writes only on
       a page that read the tail; the damage rule for the index is
       narrowed;
     - how to move: no migration. `checkpoint_rows: :never` disables
       automatic index checkpoint writes. Reads still probe both root
       keys, and root-free, unpruned streams read from sequence 1.

Files changed in `state/artifact`: `lib/elzoo/artifact.ex`,
`lib/elzoo/artifact/checkpoint_tree.ex`, `lib/elzoo/artifact/telemetry.ex`,
`test/elzoo/artifact_test.exs`, `test/elzoo/artifact_postgres_test.exs`,
`test/support/artifact_test_helper.exs`, `README.md` and `piece.json`.

Paths: `pieces/state/artifact/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

The tests use the Memory Store with FakeS3 unless marked. Count with ELZ-531's Store wrapper. Every count line is a finite scenario test. In
the PR body, write "listed scenarios pass".

1. **Page cost does not grow with the index.**
   - **Setup:** `checkpoint_fanout: 4`, `checkpoint_chunk_records: 8`,
     `checkpoint_rows: 16`. Build two tenants, with N = 100 and N = 5,000
     distinct ids. Index rows may be appended through a test helper that
     writes valid `artifact_index` rows, with one-version artifacts only for
     the ids a page lists. Write packed full index roots, with limits
     that fit the intended eight-ID position chunks, membership models
     and four-entry nodes, including Store framing.
   - **Pages measured:**
     - (i) a page inside the seeded range (o = 40, l = 20);
     - (ii) a page ending exactly at N (o = N − 20, l = 20);
     - (iii) a page reaching past N after a tail of 10 rows: 6 repeats of
       seeded ids and 4 new ids, so o = N − 10, l = 20.
   - **Required:**
     - Page (i) reads the root, the path nodes and at most 4 position
       chunks. It reads no index row other than row R (the witness, when
       R > `low_water`), no membership node, and writes nothing.
     - Pages (ii) and (iii) add the tail read and one membership lookup per
       distinct tail id.
     - Page (iii) lists the 10 seeded ids and the 4 new ids in first-seen
       order, with `next_cursor` nil.
     - Pin the counts for both N. The only difference allowed is the depth
       term.
   - **Controlled sub-threshold tail.** Rerun page (iii) with a tail of
     `checkpoint_rows − 1`
     distinct ids for both N. The only difference allowed is again the
     depth term.
   - Record ELZ-531's counts (the whole index view decoded, so 100
     against 5,000).
   - Marked (PostgreSQL), for pages (i) and (iii).
2. **Answers unchanged.** Every page of both tenants, walked with
   `next_cursor` from nil to the end, equals the page of an unseeded copy
   (`checkpoint_rows: :never`). This holds:
   - after tails that repeat seeded ids;
   - after tails that add new ids;
   - after a tail that repeats an id first seen in the same tail;
   - across the threshold where the writer path-copies both trees.
3. **Writers.**
   - `stage` with no `list` call writes both trees at the threshold.
   - Its load reads no position chunk other than the right edge, and only
     the membership paths of the tail ids (count them).
   - As in ELZ-531 case 3, count the stored model-byte total across all
     checkpoints of each index family, including roots, prior trees and
     rewritten children. Compute the finite bound for each family from
     committed index rows and that family's own largest chunk model,
     final depth and effective F. Report either the individual totals
     or their sum against the sum of the bounds.
4. **Fallback and the witness.**
   - **Witness.** A page inside the seeded range whose root's witness row R
     was replaced by a valid foreign row (as in ELZ-531's case 4)
     does not seed from that root. It falls back and gives the base answer.
   - A damaged membership root, node or chunk that a page reads makes it
     fall back. Damage in an unread one is carried forward, as declared,
     until `compact_index/2`.
5. **Negative controls.** Each is a temporary edit that is reverted and
   never committed. Record each output.
   - (a) Read the whole index view on every page: case 1's counts differ
     between N = 100 and N = 5,000 beyond the depth term.
   - (b) Treat every tail id as new (skip the membership lookup): page
     (iii) lists a seeded id twice, and case 2 fails.
   - (c) Read the tail for a page with o + l < N, and dedupe it against the
     page only: case 1's count for page (i) fails.
   - (d) Skip the row-R read on a page with o + l < N: case 4's witness case
     seeds from the root, and the test fails.
   - (e) Compare the membership id count with the position root's N
     without failing on a mismatch: an injected mismatch seeds, and the
     test fails.
   - (f) Let `list` write the index checkpoint on a page with o + l < N:
     page (i)'s count, which requires no write, fails.
6. The README, `piece.json` and the `## Changes` entry of item 6 are updated
   and consistent. The dependent ready Pieces and per-ID consumers pass.
7. Run `mix test pieces/state/artifact/test`,
   `mix check --piece "$(git merge-base origin/main HEAD)"` and
   `git diff --check`, and report the commands and exit codes. This task
   touches durable state, so it needs the local small gate, a full
   independent review, a green exact-head hosted `check-piece`, and the
   automated review pass (or its authorized replacement) before the merge
   queue.

## Limits: what still grows after this task

- **Tree depth** of the position and membership trees. Packed full
  trees have logarithmic depth; incremental trees use actual depth up
  to ELZ-531's level-byte limit.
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
- **The tail** is the actual rows since the selected checkpoint, plus its
  witness when retained. Failed or skipped writes, direct appends,
  concurrency, rejected roots or disabled writes can leave a longer tail.
- **Seeded page size.** The caller's `limit` is at most 100. A full
  index fallback can decode the entire position tree from a usable
  position root. Without a usable root, an unpruned fallback reads the
  full index from sequence 1.
