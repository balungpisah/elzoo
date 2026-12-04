# ELZ-531 — state/artifact: an artifact-history checkpoint as a tree of chunks, so an operation reads the version view and the rows written since it

- Dependencies: ELZ-487, ELZ-491, ELZ-520, ELZ-528

Refers to #1262; `ELZ-534`, the last of the
four tasks, closes it. This is
the first of four tasks that build the artifact history index completely:

1. this task: every stored family (the artifact version tree, the index
   position tree, the index membership tree, with incremental and anchor
   keys) (item 1), the full read from them, and the incremental path-copy
   writer;
2. `ELZ-532`: operations that need one
   version read only its path;
3. `ELZ-533`: `list` pages read only their
   positions, and the membership tree for the index tail;
4. `ELZ-534`: a recorded confirmed cleanup, so
   that `reap` and `delete_all` act only on pending and due versions.

No stored format follows this task. ELZ-534 only starts writing
the row kind `artifact_absent` that item 1 defines, whose state the chunk
field `x` and the entry aggregates of item 1 already carry.

This is a designed change of the ready Piece `state/artifact` under its
existing ID. It changes the Contract's damage rule and retention rule
(item 6), and it adds a stored record and a construction check (item 8). So
it is a **breaking** change by `AGENTS.md` section 4, with a `## Changes`
entry. ELZ-487, ELZ-491, ELZ-520 (the M7 cost declaration) and ELZ-528 (the
artifact test-helper failure message) change the same files of this Piece
and merge first. ELZ-520 pins the per-page Store counts of `list` and states
the cost in words. This task replaces its cost sentences and adds the
seeded case to its test (item 9). ELZ-532 and ELZ-533 replace them again for
their own paths.

## Outcome and scope

Facts checked on `main` at `7e052aeb` (the Piece is unchanged since
`5eb2d6fd`). ELZ-487, ELZ-491, ELZ-520 and ELZ-528 change this Piece first;
confirm each fact on the base you start from. If one differs, stop and ask.

- Every public operation calls `load/3` (`lib/elzoo/artifact.ex` 970-983):
  one Store `head`, then rows `1..revision` in 1,000-row pages
  (`store_rows/5`), `check_rows/4`, `Record.fold/2`, `check_fold/2`.
  `check_prefix/1` (1014-1015) refuses `low_water > 0`.
- `Record.fold/2` (`lib/elzoo/artifact/record.ex` 144-231) starts from
  `%{versions: %{}, damage: []}`; `apply_record/2` seeds a version from its
  first row and checks later rows against the immutable fields and the legal
  state edges; `finish/1` computes `head` and `max_version`;
  `complete?/2` requires contiguous versions `1..max_version` and
  `low_water == 0`.
- The index stream `artifact-index/<tenant>` gets one `artifact_index` row
  per `stage` (`index/4`, best-effort); `index_rows/2` reads all of it and
  deduplicates by first occurrence.
- `state/checkpoint` (`pieces/state/checkpoint/lib/elzoo/checkpoint.ex`):
  `take/4` with the tuple form `{store, state, limits}` builds a Store
  checkpoint from `state.model`, `state.cursor`, `state.seen`, encodes the
  model with the given function, refuses `:checkpoint_too_large` against
  `limits.max_checkpoint_bytes` and calls the Store's `put_checkpoint`.
  `valid?/1` is `Codec.checkpoint_valid?/1`: cursor `{sequence, damaged,
  diagnostics}` with `sequence == applied`, `seen` holding the witness of
  `applied`, and the digest.
- The Store (`state/event-log` Memory, `integration/sql` PostgreSQL):
  `put_checkpoint` refuses `:checkpoint_beyond_tail`,
  `:checkpoint_below_low_water` and a second checkpoint at the same
  `{stream, sequence, fold_version}` (conflict); `latest_checkpoint(stream,
  version)` returns the highest sequence of that version; `read_checkpoint
  (stream, sequence, version)` returns one or `:absent`; `retain(stream,
  expected, through, nonce)` needs a valid, undamaged checkpoint of any
  version at or above `through` and deletes checkpoints below `through`.
- ELZ-485 (merged) gives `state/scheduler` this exact pattern: a reserved
  fold version (`Elzoo.Scheduler.Ledger.checkpoint_version/0`), writes
  through `Elzoo.Checkpoint.take/4` in tuple form with `cursor:
  {R, false, []}` and `seen: %{R => digest_of_row_R}`, its own seed check
  (`Ledger.usable_checkpoint/4`: valid, same stream, own version,
  `low_water <= R <= revision`, exact cursor, the single witness, strict
  snapshot decode, and the witness equal to the stored row R while
  R > `low_water`), and `compact/2` that writes, reads back, verifies,
  then retains.
- The Store's checkpoint key is `(stream, sequence, fold_version)`;
  `fold_version` must satisfy `Codec.small_uint?/1` (1..2_147_483_647), and
  the PostgreSQL column is `integer` (`integration/sql` migration,
  `elzoo_checkpoints`). `Elzoo.Scheduler.Ledger` reserves the single fold
  version 1_396_918_340.
- Every artifact Store term in the repository passes the floor of item 1:
  - 8,192 / 10,000: the Piece's helper, recipe-store, knowledge-ingest,
    waves 6 and 7, and tool-result-limit through `H.memory`;
  - 131,072 / 1,048,576: waves 8 and 9.
- `Record.fold/2` returns the `committed` set of versions that were ever
  committed (ELZ-487), which `delete_all/3`'s `unsettled` rule reads.
- Shipped callers of `Artifact.put`: `state/recipe-store`
  (`recipe_store.ex:128`, one id per content hash) and
  `workflow/tool-result-limit` (`adapter.ex:147`, one id per effect key). No
  `lib/` caller uses `new_version` or `stage`.

### Why `state/checkpoint` is reused only for writing

`Elzoo.Checkpoint.take/4` (tuple form) and `Elzoo.Checkpoint.valid?/1` fit:
they store and check an opaque, digest-protected model with a one-row
witness, as ELZ-485 uses them. `Elzoo.Checkpoint.recover/5` does not fit:
it reseeds the generic `Elzoo.DurableLog.replay/3`, whose state carries a
`seen` digest for every row (so a checkpoint of it grows with every row) and
whose fold does not apply this Piece's damage rules (inconsistent version,
illegal transition, version contiguity). Its fallback also probes one
sequence at a time downward. So the Piece owns its seed check and its fold
from the seed, as the scheduler does. `state/checkpoint` becomes a declared
dependency of `state/artifact`.


## The design

1. **The stored record: chunks under a tree of fixed-width nodes, root
   written last.** Every chunk and node is a Store checkpoint, written
   through
   `Elzoo.Checkpoint.take({store, state, limits}, stream, fold_version, encode)`
   with `cursor: {s, false, []}` and `seen: %{s => digest_of_row_s}`, where
   s is the sequence it is written at.
   - **The view.** For the artifact stream `artifact/<tenant>/<artifact_id>`,
     the folded version view at R is every recorded version's latest record,
     deleted ones included, because `versions/3`, `status/3`, `get/4` and the
     cleanup retries of `reap`, `delete_all/3` and `sweep_unrecorded/4` answer
     for any recorded version. For the index stream `artifact-index/<tenant>`,
     it is the deduplicated id list in first-seen order, by position.
   - **Chunks.** The view is split in version order (for the index, in
     position order) into consecutive chunks.
     - A chunk holds at most `checkpoint_chunk_records` entries (construction
       option, default 64, range 1..4_096) and must fit
       `max_checkpoint_bytes`. The writer lowers the records per chunk until
       a chunk fits.
     - Its model is canonical JSON:
       - artifact: `{"v": 1, "tenant", "artifact_id", "first", "last",
         "versions": [...]}`. Each version `first..last` is one object
         `{"r": record, "c": ever_committed, "x": absent_at}`:
         - `r` is exactly the record that `Record.payload/1` writes in a
           row, embedded as a JSON value, not as a string;
         - `c` is whether the version was ever committed (the fold's
           `committed` set, ELZ-487);
         - `x` is the stamp at which the version's bytes were recorded as
           confirmed absent: the `at` of its `artifact_absent` row (below),
           or `null`. No operation of this task writes such a row;
           `ELZ-534` starts writing them;
       - index: `{"v": 1, "tenant", "first", "last", "ids": [...]}`, for
         positions `first..last`.
   - **The row kind `artifact_absent`** (`:non_state_bearing`, schema
     version 1, added to `Record.kinds/0` and `kind_names/0`).
     - **Payload:** self-contained canonical JSON `{"v": 1, "tenant",
       "artifact_id", "version", "object_key", "observed": "deleted" |
       "absent", "at"}`, where `at` is the clock reading taken before the
       delete call whose outcome it records.
     - **Fold rules.** An `artifact_absent` row is legal only for a recorded
       version whose state is `:deleted`, whose `object_key` equals the
       payload's, whose tenant and artifact ID match the observation,
       whose deletion `state_at` is at most the row's valid `at`, and
       which has no earlier `artifact_absent` row. The decoder requires
       `Record.stamp?(at)`. A legal row sets the version's x to at.
       Any other `artifact_absent` row is fold damage:
       - `{:illegal_transition, v}` for a version that is not deleted, for an
         absent stamp before the deletion stamp, or for a second absent row;
       - `{:inconsistent_version, v}` for another key, tenant or artifact ID;
       - `{:unreadable, seq}` for an unknown version.

       The version record (`r`) is unchanged, and so is every rule for the
       existing kinds.
     - **Pending.** A version is *pending* when it is `:deleted` and its `x`
       is null.

     ELZ-531 adds the kind to `Record.kinds/0`, so `new/1` requires it in the
     fold from this task on (the existing check, `artifact.ex:126`). No
     operation of this task writes it. A fold sets the version's `x` to the
     row's `at`. The chunk check of step 2.4 then reads: `x` is null, or the
     version is `:deleted` and `x` is at least the deleted record's
     `state_at`; and `pending_cleanup` counts the deleted versions whose `x`
     is null.
   - **The membership family (index stream only).** It is a second tree on
     the index stream, at the same R as the position tree, so that a later
     task can check whether an id is already in the seeded set without
     reading it all.
     - **Key.** The first 8 bytes (a u64) of SHA-256 of the id: the id's
       bucket key.
     - **Leaf chunks.** A leaf chunk holds the ids whose keys fall in its key
       range, sorted by key then id, as canonical JSON `{"v": 1, "tenant",
       "first", "last", "ids": [...]}`. Here `first` and `last` are the key
       range.
       - A chunk holds at most `checkpoint_chunk_records` ids.
       - Ids with an equal key always stay in one chunk, so a chunk may
         exceed the count only by ids that share a 64-bit key prefix. That
         is expected never to happen, and a test forces it.
     - **Nodes** use the node format below with kind byte `3`. They partition
       the key space `0..2^64−1` by range. Each entry's aggregates (below)
       are 0.
     - **Keys.** The family has its own fold-version range, with the same
       two-family split as the version trees (item 1, **Keys**):
       - incremental root at `membership_version() = 1_107_296_256`
         (`0x42000000`);
       - anchor root at `membership_version() + 16_777_215`;
       - children at `membership_version() + child_index`, with the same
         two sub-ranges.

       The range ends at 1_124_073_471: inside `Codec.small_uint?/1` and the
       PostgreSQL `integer` column, and disjoint from the version range
       (`0x41000000`) and the scheduler's 1_396_918_340.
     - **Link.** The membership root is written at the same R as the position
       root, before it. The order is: membership chunks and nodes, then the
       membership root, then the position root last. A reader that holds a
       usable position root at R reads the membership root at the same R,
       under the same family key.
     - **Checks.** The membership root passes the root check of step 2.3
       (same witness `d` of row R), and its id count equals the position
       root's N. Each node and chunk passes step 2.4, with key ranges in
       place of version ranges. A chunk's ids must hash into its range.
   - **The manifest is a tree of fixed-width tables, root written last.**
     - **Node header.** Every node is a big-endian binary:
       - format byte `1`;
       - kind byte: `1` artifact, `2` index position, `3` index membership;
       - level byte: 0 for a node whose entries point at chunks;
       - R (u64);
       - `max_version` (u64; index: the id count), in the root only (0 in
         other nodes);
       - `head_version` (u64), the highest committed version at R (0 for
         none; 0 for the index), in the root only (0 in other nodes);
       - the `checkpoint_chunk_records` value used (u16);
       - the node fanout F (u16);
       - the entry count k ≤ F (u16).
     - **Entries.** After the 33-byte header come k entries of 100 bytes,
       in range order:
       - `first` and `last` (u64): the version or position range under the
         entry;
       - `highest_committed` (u64): the highest committed version under the
         entry at R, 0 for none (0 for the index);
       - `child_sequence` (u64): the s the child is written at;
       - `child_index` (u32): the child's offset in the reserved
         fold-version range;
       - the SHA-256 of the child's encoded model (32 bytes);
       - four subtree aggregates (u64 each) for
         `ELZ-534`, defined and checked here so
         that no stored format follows this task. They are 0 for the index
         and membership kinds:
         - `pending_cleanup`: the number of deleted versions under the entry
           whose `x` is null;
         - `live_count`: the number of versions under the entry that are not
           deleted;
         - `min_staging_at`: the least `state_at` of a staging version under
           the entry, or 2^64−1 when there is none;
         - `min_expiry`: the least `access_expires_at_unix_ms` or
           `retain_until_unix_ms` of a version under the entry that is not
           deleted, or 2^64−1 when there is none (`:never` counts as
           2^64−1).
     - **Children.** A level-0 entry's child is a chunk. A level-L entry's
       child is a node of level L−1.
     - **Fanout.** F is fixed per checkpoint: the construction option
       `checkpoint_fanout`, default 64, range 2..256, so a node of 64
       entries is 6,433 bytes before Store framing. The writer lowers F,
       never below 2, until a
       node fits `max_checkpoint_bytes`. For both chunks and nodes, the
       clean cursor, single witness and 16-byte nonce give a full checked
       size of model bytes + stream bytes + 131, including the digest.
       Pin the node layout with an exact binary fixture and reject lengths
       other than `33 + 100 × k`.
     - **Keys.** There are two root keys, and two child sub-ranges in the
       reserved range:
       - incremental roots at `checkpoint_version()`, and their new children
         at `checkpoint_version() + child_index`, with `child_index` in
         `1..8_388_607`;
       - full trees (the anchor that `compact/3` writes, and the first tree
         of a stream with no root): the root at `anchor_version() =
         checkpoint_version() + 16_777_215`, and children at `child_index`
         in `8_388_608..16_777_214`.

       A full write never meets an incremental key at the same R. An
       incremental write that path-copies from an anchor keeps the anchor's
       child keys. Every child is read at
       `checkpoint_version() + child_index`, whichever family wrote it. The
       root of either family is written last.
   - **The reserved fold-version range** is
     `checkpoint_version()..checkpoint_version() + 16_777_215`, with
     `checkpoint_version() = 1_090_519_040` (`0x41000000`). It ends at
     1_107_296_255, inside `Codec.small_uint?/1` and the PostgreSQL
     `integer` column. It is away from the scheduler's 1_396_918_340 and from
     the membership range (`0x42000000` onward). State both ranges in the
     README, so that a consumer's own fold versions stay out of them.
   - **Sizes and limits.**
     - Depth counts node levels, starting at the root and excluding the
       chunk. A packed full write with n positive chunks and effective
       fanout F uses `max(1, ceil(log_F(n)))` levels. This is a lower bound
       for incremental trees, whose path-copy splits can leave partially
       filled nodes. They may reach 256 levels (maximum level byte 255).
       A split that would exceed that representation emits
       `outcome: :failed`, retains the previous root's eligibility and
       leaves the operation result unchanged. Full compaction packs
       the tree again. A descent reads one node per level and its chunk.
     - With effective F = 64 and packed chunks of 64 records, the
       packed-tree capacities at depth 1, 2 and 3 are 4,096, 262,144
       and 16,777,216 versions, respectively.
     - **The one floor:** one version record plus framing, and one node of
       two entries, must fit `max_checkpoint_bytes`. A version record is at
       most `limits.max_record_bytes` (the stage check), so `new/1` enforces
       the floor: unless `checkpoint_rows: :never`, it refuses a Store
       whose `limits.max_checkpoint_bytes` is below
       `limits.max_record_bytes + 1_024` with
       `{:error, {:invalid, :max_checkpoint_bytes}}`. So a configured
       artifact can always checkpoint. The margin covers the chunk wrapper
       (at most 2 × 64-byte segments, plus about 70 bytes) and the checkpoint
       framing (about 260 bytes). The Piece's test limits (8,192 and 10,000)
       pass.
     - **The one capacity ceiling:** a single write puts at most 8,388,607
       children per family under one sequence. Only a full write
       (`compact/3`, or the first tree) comes near it, at about 5.4 × 10⁸
       versions of one artifact with the defaults. It is a capacity ceiling,
       not a growing cost: no operation's cost depends on it. The reason is
       that the Store key's `fold_version` is a 32-bit signed `integer`
       (`integration/sql` migration, `elzoo_checkpoints.fold_version`). The
       README states it as the Store's limit (item 10).

2. **Reading in this task: the newest usable root, the whole tree, then the
   rows after R.** `load/3` and `index_rows/2` become:
   1. Store `head` (revision, low_water).
   2. Store `latest_checkpoint(stream, checkpoint_version())` and
      `latest_checkpoint(stream, anchor_version())`. Take the root with the
      higher R; on a tie, take the anchor. When that root's R is below the
      current `low_water`, or step 3 rejects it, read
      `read_checkpoint(stream, low_water, anchor_version())` directly (step
      6). Checking the anchor key as well is needed because the first tree
      of a stream is written under it, and a stream may have no incremental
      root yet.
   3. **Root check**, as `Ledger.usable_checkpoint/4`:
      - it passes `Elzoo.Checkpoint.valid?/1`; same stream; fold version
        matching the incremental or anchor root key of the expected
        family, including membership, under which it was read;
        `low_water <= R <= revision`; cursor exactly `{R, false, []}`;
        `seen` exactly `%{R => d}`;
      - its binary decodes strictly: format 1, the right kind, header R
        equal to the Store sequence, 1 <= k <= F, exactly
        `33 + 100 × k` model bytes, encoded F in 2..256, and encoded
        chunk limit in 1..4,096. Artifact and position ranges partition
        `1..max_version` in order (position: id count); membership ranges
        partition the u64 key space, with the id count in the header.
        Every entry has `low_water <= child_sequence <= R` and a valid
        child index.
   4. **Node and chunk check.** For each entry, read the child with
      `read_checkpoint(stream, child_sequence, base + child_index)`
      where base is `membership_version()` for membership and
      `checkpoint_version()` otherwise. Every child must:
      - pass `valid?/1`, with the same stream, a cursor
        `{child_sequence, false, []}` and a single witness. A child written
        at `child_sequence == R` must carry the root's witness digest `d`;
      - have a model whose SHA-256 equals the parent entry's;
      - if a node: decode strictly, with the same kind and F as the root,
        level one below the parent, the header's R equal to its own
        `child_sequence`, `max_version` and `head_version` zero (only the
        root carries them), child ranges that partition the parent entry's
        range, `highest_committed` equal to the maximum over its children,
        and each of the four aggregates equal to the sum (`pending_cleanup`,
        `live_count`) or the minimum (`min_staging_at`, `min_expiry`) over
        its children;
      - if a chunk: decode strictly. The records validate with the row
        payload rules (`Record.event/2`). Tenant and `artifact_id` equal the
        stream's. The versions are exactly the entry's range. The states are
        legal. `c` is true for every committed version and for every version
        that the rows show was committed. `x` is null, or passes
        `Record.stamp?/1` and the version is
        `:deleted` and `x` is at least the deleted record's `state_at`; and
        `pending_cleanup` counts the deleted versions whose `x` is null. The
        entry's `highest_committed` and its four aggregates equal the values
        recomputed from the records.

      The root's `head_version` must equal the root's maximum
      `highest_committed`. For the index, the ids are valid segments, with no
      duplicate across chunks. In this task a full load reads every node and
      every chunk. Any absent, invalid or mismatched child makes the root
      unusable.
   5. **Tail read.** When R > `low_water`, read rows from R (not R+1). The
      first row read is row R, and its digest must equal `d`. Then fold the
      rows after R onto the decoded view, with the same row validation,
      immutable-field and transition checks as today. When R == `low_water`
      (row R was pruned by a compaction), read from R+1 and skip the witness
      check, as the scheduler does.
   6. **Fallback when the newest root is unusable.**
      - `low_water == 0`: ignore the root and read the full history from 1,
        with every damage rule exactly as today.
      - `low_water > 0`: read the root at exactly `low_water`
        (`read_checkpoint(stream, low_water, anchor_version())`). A
        compaction retains only through a root it has verified and wrote in
        full at R, so that anchor is the one known to exist at that
        sequence. If it and its tree are usable, seed from it. Otherwise
        fail closed with `{:store_damaged, :incomplete_prefix}`.
      - There is no probe of other sequences: the Store has no call that
        lists checkpoints, and a downward probe costs one read per sequence.
   7. **Fold result checks.** `check_fold` keeps its rules over the folded
      result. `complete?` becomes: contiguous versions `1..max_version`, and
      either `low_water == 0` or the load was seeded at R >= `low_water`.
   8. **A retention during the load.** In these cases, start the load once
      again from step 1, with a new head and a new newest root:
      - a page read returns `{:error, {:pruned, _}}`;
      - a page head shows `low_water` above the first sequence still to
        read;
      - a node or chunk read in step 4 returns `:absent` while the current
        head shows `low_water` above its `child_sequence`.

      Only a second such result in the same call goes to the fallback of
      step 6 (a re-sampled head then rejects every entry below `low_water`
      at step 3). Then, with no usable anchor, the result is
      `{:store_damaged, :incomplete_prefix}`. `index_rows/2` does the same.
   9. Without any root, an unpruned stream loads exactly as today: the same
      rows, the same checks and the same answers. The only extra Store calls
      are the two `latest_checkpoint` reads of step 2.2.

3. **Who writes a checkpoint, and when: automatically by a constant
   threshold, incrementally, and on request in full.**
   - **Automatic.** It attempts a checkpoint at a fixed threshold after
     eligible appends. With successful writes and a usable root this
     shortens the tail without consumer action.
     - Construction option `checkpoint_rows` (default 64; range
       16..100_000, or `:never`).
     - After an operation's own successful append at revision R'
       (`stage`, `commit`, `abort`, `delete`, `reap`, `delete_all` after
       each of its CAS batches, and each append inside `put`), it attempts
       a checkpoint at R' when R' minus the R of the root it loaded from (0
       when none) is at least `checkpoint_rows`. The threshold is constant:
       it does not depend on the size of the view.
   - **Incremental path-copy write.** The writer knows the tree it loaded
     and the rows after R that it folded, including its own. It writes:
     - a new chunk at R' for each chunk whose records changed. Changed means
       a version in its range was named by a row after R. A chunk whose
       re-encoding no longer fits is split in two, and its parent gains an
       entry;
     - new chunks at R' for the new versions (index: new positions). The
       last chunk is filled to `checkpoint_chunk_records`, then a new one
       is started. The tree grows only at its right edge, because versions
       and positions only grow;
     - a new node at R' for every node on the path from a written chunk to
       the root, with splits when a node exceeds F, and a new root level
       when the root splits;
     - the root last, at R', under `checkpoint_version()`.

     Every other entry is copied unchanged, with its `child_sequence`,
     `child_index` and digest. The writer never names a child whose
     `child_sequence` is below the `low_water` of the head it loaded under.
   - **Incremental storage estimate.** For a successful incremental write
     over T = R' − R rows, including the operation's appended rows, allow
     T + 1 changed or new chunks including the right edge, up to twice that
     after splits, and d ancestor nodes per chunk. An estimate per tree is
     `2 × (T + 1) × (B + d × (33 + 100 × F))` model bytes, where B is the
     largest encoded chunk model used in that write, d is resulting depth,
     and F is effective fanout. For the index add the estimates for the
     position and membership families. First or replacement full trees,
     explicit compaction and abandoned partial writes are outside this
     estimate. State its scope in the README.
   - **Conflicts.**
     - A chunk or node write that meets a conflict at the same key (an
       earlier writer at R') reads it back. It continues only if the model
       digest equals the one it would write: the view at R' is a function of
       rows 1..R', so equal views give equal children. Otherwise it stops
       with `outcome: :failed`.
     - A root conflict is `outcome: :exists`.
   - **Best-effort.** A conflict, `:checkpoint_beyond_tail`,
     `:checkpoint_below_low_water` (a slow writer whose R' is below a
     compaction's `through`) or a Store failure does not change the
     operation's result. It is reported by the event of item 7. An
     indeterminate append writes no checkpoint.
   - **The index writers.**
     - `stage` appends the index row best-effort. When that append commits
       at index revision r, and r minus the index root's R is at least
       `checkpoint_rows`, it writes the index checkpoint under the same
       rules.
     - `list` does the same at the index revision it read. Successful
       eligible writes shorten the tail whether or not anyone calls
       `list`. In this task
       the index writer loads the whole index view first; ELZ-533
       makes that load selective.
     - Each index write writes the membership tree (full, or path-copied
       from the membership root at the loaded R), then the membership root,
       then the position root last. The first index write of a stream with
       no root writes both trees in full under the anchor keys.
       Every full write uses the anchor keys: `compact/3`, `compact_index/2`,
       the first tree of a stream, and an automatic write whose load found
       no usable root to copy from. A full write is deterministic in the
       view and the options: children are numbered in range order from
       `8_388_608`. So two full writes at the same R produce the same keys
       and digests, and the conflict rule's read-back passes.
     - This makes `stage` and `list` writers of derived data. The README
       says so.
   - **On by default.** Every copy that takes this revision gets the new
     damage rule of item 6 without opting in. `checkpoint_rows: :never`
     disables the automatic writer. A root-free, unpruned stream under that
     setting keeps the old damage rule as long as no writer creates a root.
     Reads still check both root keys. The README states both.
   - **Explicit `compact(art, caller, artifact_id)` and
     `compact_index(art, caller)`.** Retention deletes rows for good and
     removes the full-history fallback of step 2.6, so only a call that the
     consumer makes does it.
     - Each call checks the tenant rule only (the caller's tenant owns the
       stream), with no access terms, because compaction changes no answer.
       So a same-tenant caller that the access terms deny can prune history.
       No answer changes, but the full-history fallback is gone. The README
       states this.
     - It loads in full (which runs the checks). It then writes a **full**
       tree at head revision R under `anchor_version()` and the full-tree
       sub-range: every chunk and node fresh at R, root last. It never meets
       an incremental key, even when the last append wrote an incremental
       root at the same R.
       It reads them back with `read_checkpoint` and requires the checks of
       steps 2.3-2.4 to give exactly the loaded view. Then it calls the
       Store's `retain(stream, low_water, R, nonce)`. An indeterminate
       `retain` is resolved by `Elzoo.DurableLog.confirm_retention/2`, as the
       scheduler does.
     - A conflict at the anchor key at R can only come from an earlier
       compaction (or a first tree) that stopped between its tree and its
       `retain`. It reads the existing anchor tree at R and continues only
       if it passes the same check and every child is at R.
     - `retain` deletes every chunk and node below `through`. The root at R
       is the anchor, and all its children are at R.
     - Results:
       - `{:ok, %{stream, retained_through: R, revision: R}}`. `R ==
         low_water` with a full tree at R is `{:ok, ...}` with no write.
       - `{:error, :not_found}` for an artifact with no recorded version.
       - For `compact_index/2`, a validated index at revision 0 returns
         `{:ok, %{stream: stream, retained_through: 0, revision: 0}}`
         without writing checkpoints or retaining. A validated index at a
         nonzero revision with no artifact IDs returns
         `{:error, {:invalid, :empty_index}}` without writing checkpoints
         or retaining.
       - Store refusals as `{:error, {:invalid, reason}}`.
       - `{:error, :contended}` on a `retain` conflict.
       - `{:error, :store_unavailable}`, and `{:store_damaged, info}` from
         the load.
   - **Direct retention.** A consumer that retains an artifact or index
     stream through the Store directly, with a checkpoint of another fold
     version as the anchor, still fails closed with `{:store_damaged,
     :incomplete_prefix}` (no usable artifact root at or above
     `low_water`), as today.

4. **Index stream.** It checkpoints in this task because the changed
   damage and retention rules cover both streams.
   - `index_rows/2` seeds from the index tree. It then reads the rows after
     it and deduplicates them against the seeded ids. The order stays
     first-seen, so `list` offsets keep their meaning.
   - For an index with artifact IDs, `compact_index/2` writes both trees
     (position and membership) in full at R under their anchor keys,
     verifies both, and retains the index through R. It may reuse a
     verified full anchor at R. For an index with no IDs, use the
     revision-zero or nonzero result in item 3.
   - The index stays best-effort; this task makes no new consistency claim.

5. **Unchanged.** The row format, the version record, the object keys, the
   access rules, every result shape of the existing operations (apart from
   the damage rule of item 6 and the construction check of item 8), `list`
   semantics and pagination, and the Cure step table.

6. **Contract change: the damage rule and the retention rule, stated
   openly.** This goes into `piece.json` `contract`, into the limit that
   begins "Self-contained artifact rows do not establish complete history
   after retention", and into the README damage paragraph (the one that
   begins "`{:store_damaged, info}` is the fail-closed answer"):
   - **New damage rule.** An artifact or index stream is read from its
     newest usable root at revision R and that root's tree. On a
     successfully seeded load, rows before R are skipped. When R is above
     `low_water`, row R is validated and its digest must match the root
     witness. When R equals `low_water`, row R was pruned. A missing,
     invalid or mismatched witness rejects the seed under item 2.6. Damage
     limited to skipped rows is undetected and leaves the seeded answer
     unchanged.
     - A tree is written only from a view that the checks accepted.
     - It is protected by the Store's checkpoint digests, by the parent
       digests, and by the witness digest of row R.
   - **Without a usable root, and for every row after R:** the fail-closed
     rules apply exactly as before.
   - **New retention rule.** Prefix retention is allowed only through a
     verified full tree, by `compact/3` and `compact_index/2`. A stream with
     `low_water > 0` and no usable artifact root at or above it fails closed
     with `{:store_damaged, :incomplete_prefix}`, as today.
   - **Removed sentences.** Replace "No artifact-specific history checkpoint
     or retention recovery is supplied." and the README sentence "A generic
     Store checkpoint does not preserve the artifact history needed to
     recover it." with the description of items 1 to 4.
   - **The cost text.** Replace ELZ-520's cost sentences (the README Limits
     clause that begins "no artifact-history checkpoint is supplied: every
     operation …", and the `piece.json` limit sentence) with the cost that
     holds after this task:
     - **Until `ELZ-532` merges,** each successful seeded load decodes the
       full selected tree and the rows after R through the sampled
       revision, plus the row R witness when R is above `low_water`. The
       unpruned full-history fallback decodes from 1. After an eligible
       successful append, the automatic writer attempts a checkpoint when
       the distance from its loaded root reaches the configured threshold.
       Failed or skipped writes, direct Store appends, concurrency, a
       rejected root or disabled automatic writes can leave a longer
       tail. Multiple loads or rejected candidate reads add their own work.
     - `versions/3` and `compact` need every record in any case.
     - `reap/3` and `delete_all/3` retry the object delete of every deleted
       version on each call, because the Contract records no confirmed
       cleanup, and they scan every version for due or live ones. Both stay
       until `ELZ-534` merges. That task records
       confirmed cleanup and uses the aggregates of item 1.
     - `sweep_unrecorded/4` becomes selective in
       `ELZ-532`.
     - **Until `ELZ-533` merges,** a `list`
       page, and the index checkpoint write, decode the whole index view.
       That task makes a page read only the index chunks covering its
       positions, plus a hash-bucketed membership lookup for the index rows
       since the checkpoint.
     - Item 3 estimates model bytes for successful incremental writes.
       `compact/3` removes old rows and checkpoints.

7. **Telemetry and Config.**
   - A new event `[:elzoo, :artifact, :checkpoint]`:
     - measurements: `sequence`, `rows_since`, `chunks_written`,
       `nodes_written`, `depth`;
     - metadata: `tenant`; `artifact_id` (nil for the index); `stream:
       :artifact | :index`; `trigger: :automatic | :compact`; `outcome:
       :written | :exists | :failed`;
     - no keys, bytes or digests.
   - Config: `checkpoint_rows`, `checkpoint_chunk_records` and
     `checkpoint_fanout`, declared in `piece.json` and in the README
     "Operations and limits", with the reserved fold-version range.

8. **`## Changes` entry and migration.**
   - **What breaks:**
     - damage in rows before a usable artifact root is no longer reported
       (an answer is given where `{:store_damaged, _}` was);
     - the automatic writer is on by default. Set `checkpoint_rows: :never`
       to disable it, including for the index. Reads still probe both root
       keys; the old damage rule holds on root-free, unpruned streams;
     - `new/1` refuses a Store whose `max_checkpoint_bytes` is below
       `max_record_bytes + 1_024`, unless `checkpoint_rows: :never`;
     - operations, `stage`'s index append and `list` write checkpoints into
       the Store's checkpoint table under the reserved fold versions;
     - a new dependency, `state/checkpoint`;
     - the new row kind `artifact_absent`, which every fold must include
       from this revision. An older copy whose supplied fold lacks the kind
       fails closed on such a row. An older copy supplied with a compatible
       fold treats the row as foreign on an unpruned stream.
   - **What is added:** `compact/3`, `compact_index/2`,
     `checkpoint_version/0`, the three options, and the telemetry event.
   - **How to move:**
     - nothing, for a copy that accepts the new damage rule and whose Store
       limits pass the floor: its existing streams have no root and read
       exactly as before until a write after the threshold adds one;
     - otherwise raise `max_checkpoint_bytes`, or for the old damage
       rule set `checkpoint_rows: :never` on root-free, unpruned streams
       and keep them so. Do not call `compact/3` or `compact_index/2` in
       that case;
     - to shorten a stream, call `compact/3`.
   - **Migration of existing streams:** none is needed.
     - A stream without an artifact root reads as today.
     - The first automatic checkpoint (a full tree under the anchor keys,
       since there is no root to copy from) is written by the first operation whose append brings
       the rows since 0 to the threshold. `compact/3` writes one at once.
     - No stored row format changes.
     - A copy that has not taken this revision ignores artifact checkpoints
       and still reads the full history of an unpruned stream.
     - A stream compacted by this revision is pruned, so an older copy fails
       closed on it with `{:store_damaged, :incomplete_prefix}`. Say so.

9. **ELZ-520's pin.** ELZ-520's test pins the per-page Store counts of
   `list` with no checkpoint. Update it here:
   - keep its counts for a run with `checkpoint_rows: :never`, unchanged
     except for two `:latest_checkpoint` (both root keys) per stream;
   - add the seeded case: per listed artifact, one `:head`, two
     `:latest_checkpoint` (both root keys), one `read_checkpoint` per node and chunk of its
     tree, and the `:read` calls for the rows since the root. The index
     likewise.

   `ELZ-532` replaces the per-entry
   counts, and `ELZ-533` replaces the index
   counts.

10. **What still grows after this task,** stated in Limits and in the
    README, each with the task that removes it or the reason it stays:
    - **Per-operation decode of every record and node:** removed by
      `ELZ-532`, except for the
      operations that act on every version.
    - **Per-page decode of the whole index view, and the index writer's full
      load:** removed by `ELZ-533`.
    - **Tree depth:** packed full writes have logarithmic depth, with a
      one-node root for a single chunk. Incremental trees use their actual
      depth, up to the level-byte limit in item 1. See the selective task's
      Limits for why depth remains a cost.
    - **The `reap`/`delete_all` cleanup of every deleted version, and their
      full scan:** removed by `ELZ-534`.
    - **The capacity ceiling of 8,388,607 children per family per
      sequence:** this is a capacity ceiling, not a growing cost; no
      operation's cost depends on it. It caps one full write at about
      5.4 × 10⁸ versions of one artifact with the defaults. The reason is
      that the Store key's `fold_version` is a 32-bit signed `integer`
      (`integration/sql` migration, `elzoo_checkpoints.fold_version`). The
      reserved ranges cannot be wider while the version, membership and
      scheduler values share the positive range. Lifting the ceiling needs
      a `bigint` column, a shared-path migration in `integration/sql`
      outside this Piece. A reviewer can test it as arithmetic on the
      reserved range.
    - **Stored history:** rows, superseded checkpoint children and index
      rows stay until the consumer calls `compact/3` or `compact_index/2`;
      only an explicit call deletes history. A successful seeded load
      skips pre-root rows and unreferenced checkpoint children. It still
      reads older-sequence children referenced by its selected paths.

Files changed in `state/artifact`:
- `lib/elzoo/artifact.ex`;
- `lib/elzoo/artifact/record.ex`;
- a new `lib/elzoo/artifact/checkpoint_tree.ex`, for the chunk and node
  codec, the checks and the path-copy writer;
- `lib/elzoo/artifact/telemetry.ex`;
- `test/elzoo/artifact_test.exs` and `test/elzoo/artifact_postgres_test.exs`;
- `test/support/artifact_test_helper.exs`, for the Store wrappers;
- `examples/elzoo/artifact.exs`, for a `compact/3` call;
- `README.md`;
- `piece.json`, which adds `state/checkpoint` to `dependencies`.

No change to `cure/`, unless the implementer moves the seed decision into
Cure, which is allowed.

Paths: `pieces/state/artifact/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). Also update
`pieces/state/recipe-store/test/support/recipe_store_test_helper.exs`:
delegate the ready Store's checkpoint reads and writes from the existing
test Store to its inner Store. Keep the hooks and assertions of the dependent
Memory and PostgreSQL tests. There is no change to `state/checkpoint`,
`state/event-log` or `integration/sql`. New external dependencies: none.

## Acceptance

The tests use the Memory Store with FakeS3 unless marked. The marked cases
also run on PostgreSQL (`ELZOO_TEST_DATABASE_URL`, a disposable database)
with MinIO (`ELZOO_TEST_S3_*`, fail closed). Counting is done with a Store
wrapper in `test/support`, as `Elzoo.Artifact.AppendOnRead` wraps the Store
for L34, or with `:erlang.trace_pattern` call counts. Every count and cost
line below is a finite scenario: in the PR body, write "listed scenarios
pass", not a general claim.

1. **The read cost depends on the rows since the checkpoint, not on the
   total row history.**
   - **Setup:** build one artifact with V = 50 versions. Pad its stream with
     K foreign rows (`H.append_foreign!/2`), for K = 0 and for K = 3,000.
   - **Two runs:** (i) let the automatic writer write a checkpoint at R
     (`checkpoint_rows: 16`, unpruned stream); (ii) call `compact/3` at R.
     Then append T = 5 more rows (two versions and a delete).
   - **What is counted:** for `head/4`, `get/4` and one `list` entry, count
     the Store calls (`:head`, `:latest_checkpoint`, `:read_checkpoint` and
     `:read`, by stream) and the decoded rows (`Record.event/2` calls).
   - **Both K values give the same counts:**
     - Run (i): one `:head`, two `:latest_checkpoint` (both root keys), one
       `:read_checkpoint` per node and chunk, and one `:read` from R. T + 1
       rows are decoded: row R as the witness, then T.
     - Run (ii): the same, except that the `:read` is from R+1 and decodes T
       rows.
     - The chunk decode is V records in both runs.
   - **On the base (no checkpoint),** the same scenario decodes every row
     and makes `ceil(rows / 1000)` `:read` calls. Record both.
   - Marked (PostgreSQL), for K = 0 and K = 3,000.
2. **Answers unchanged.** Replay the same operations onto a seeded copy and
   onto an unseeded copy (`checkpoint_rows: :never`, no compaction) of the
   same history.
   - The seeded copy runs with `checkpoint_rows: 16`,
     `checkpoint_chunk_records: 4` and `checkpoint_fanout: 4`. So the
     automatic writer writes several incremental checkpoints over a tree of
     depth ≥ 2 during the case.
   - These answers must agree:
     - `head`, `get` of every version, `versions`, `status` and `list`
       pages;
     - `new_version`'s allocation and `reap`'s cleanup set;
     - `delete_all/3`'s full result, including `complete`;
     - `sweep_unrecorded/4`: it deletes no key that a recorded version names,
       and the same unrecorded keys as the unseeded copy.
   - They must also agree after deleting the newest committed version (the
     head moves back), after reaping, and after `compact/3`.
   - Marked (PostgreSQL).
   - **Every seeded load used its root.** In this case, every load of the
     seeded copy after the first checkpoint seeds from the newest root and
     reads rows only from that root's R (or R+1); no load falls back to the
     full history. Count it with the Store wrapper (`:read` from sequence 1
     never occurs after the first checkpoint).
3. **The writer.**
   - **Threshold.** With `checkpoint_rows: 16`, the operation whose append
     crosses 16 rows since the last root writes at its own revision (event
     `outcome: :written`). Below the threshold, none is written.
   - **Path copy.** Pack a full root at 298 versions with c = F = 4
     and `checkpoint_rows: 16`. Append versions 299 and 300 and valid
     foreign rows to leave the tail one row below the threshold, then
     delete version 3. Pin the exact writes. Only version 3's range and
     the changed right edge need rewritten chunks; only their paths need
     rewritten nodes. Unrelated children keep their sequence and digest.
   - **Stored model-byte total.** With `checkpoint_rows: 16`, explicit
     fitting c and F, and a fixed clock, build 300 versions using `put`
     without `compact/3`. Let rows be the artifact stream's committed row
     count. Sum `byte_size(checkpoint.model)` for all stored checkpoints of
     that stream, including roots, prior trees and rewritten children.
     Let B be the largest chunk model in that set. Assert that the total is
     at most `2 × rows × (B + depth × (33 + 100 × F))` with the fixture's
     effective F and final depth. Pin the exact stored model-byte total.
   - **Packed full tree.** With `checkpoint_chunk_records: 4`,
     `checkpoint_fanout: 4`, and a byte limit that fits every intended
     four-record chunk and four-entry node with Store framing, build 300
     versions. The packed full write has 75 chunks and node levels of 19,
     5, 2 and 1 nodes from leaves to root;
     - a full write (`compact/3`) writes every node and chunk at R, root
       last;
     - it seeds with the base answers.
   - **Splits.** Split a chunk whose re-encoding grows past
     `max_checkpoint_bytes` (a record whose `state_at` grows in width), and
     split a node past F: both stay consistent under the checks of step 2.4.
     At the split boundary, a node level byte of 255 is representable.
     Force a split that would add a level 256 root; assert :failed,
     no wrap or newer root publication, and that the prior root remains
     eligible.
   - **The floor.** `new/1` with `max_checkpoint_bytes <
     max_record_bytes + 1_024` and checkpointing on is
     `{:error, {:invalid, :max_checkpoint_bytes}}`. With
     `checkpoint_rows: :never` it is accepted.
   - **Conflicts and failures.** A forced root conflict and a Store failure
     on `put_checkpoint` leave the operation's result unchanged and emit
     `:exists` and `:failed`. Extend the latter failure through enough
     appends to exceed the threshold since the prior usable root. Reads
     remain correct. The next successful eligible write restores a short
     tail. An indeterminate append writes no checkpoint.
   - **The membership family.**
     - **Write order.** After an index write, the membership root at R
       exists, and its id count equals N. A lookup of every seeded id finds
       it, and a lookup of 1,000 ids that are not in the set finds none.
     - **Equal keys.** Two ids forced to share the 64-bit key (with a
       test-only key function) stay in one chunk, and both are found.
     - **Leaf split.** A leaf split on insert keeps both lookups and the range
       partition.
     - The order is: chunks and nodes, then the membership root, then the
       position root last.
   - **The absent kind.** A directly appended legal `artifact_absent`
     row sets x, lowers `pending_cleanup` by one in the next checkpoint
     and seeds with the same view as the full history. A stamp equal to
     the deletion stamp checkpoints and reloads. A directly appended
     earlier stamp, a row for a committed version, a second row for a
     version, and rows with an invalid stamp, another key or another
     artifact ID are fold damage. `new/1` with a
     fold that lacks the kind returns `{:error, {:invalid, :fold}}`.
     An old reader with the old fold, or a test double with an injected
     invalid fold, fails closed on a stream holding the kind.
   - **The index writer.** 40 `stage` calls with no `list` call leave the
     index tail at most `checkpoint_rows` rows: `stage` wrote the index
     checkpoint.
4. **The seed check and the fallback.**
   - **Rejected roots.** These roots are not used:
     - a changed model byte (the Store digest fails);
     - a foreign fold version;
     - a cursor other than `{R, false, []}`;
     - entry ranges that do not partition `1..max_version`;
     - a `head_version` or a `highest_committed` (in the root or a node)
       that disagrees with its children;
     - a node whose children do not partition its range;
     - a chunk of another tenant;
     - a child at R with another witness digest.
   - **A wrong witness.** Row R is the `artifact_committed` row of the newest
     version. Replace it with a valid foreign row: `Memory.corrupt/4` with
     `kind: "foreign"`, `payload: ~s({"v":1})`, and the `digest` recomputed
     with `Elzoo.DurableLog.digest/1` for the changed record. The row
     validates, but its digest differs from the witness. The seed is not
     used. The read falls back to the full history, in which the newest
     version is still `:staging`, so `head/4` returns the previous version.
   - **Fallback.** On an unpruned stream, the read falls back to the full
     history and gives the base answer. On a pruned stream, it seeds from
     the anchor at `low_water` when that one is usable, and otherwise returns
     `{:store_damaged, :incomplete_prefix}`.
   - **Direct retention.** A consumer checkpoint of another fold version at
     or above `through`, plus a direct Store `retain`, gives
     `{:store_damaged, :incomplete_prefix}`.
5. **The damage-rule change.**
   - Corrupt a row below a usable root (with `Memory.corrupt/4`). Reads
     answer as if it were intact; that is the declared new rule.
   - Corrupt a row after R. The read fails closed exactly as on the base.
   - In a root-free, unpruned fixture with `checkpoint_rows: :never`,
     a corrupt row anywhere fails closed as on the base.
6. **Compaction.**
   - `compact/3` retains through R, and a read after it seeds from the
     anchor. Every child of the anchor is at R. `compact/3` again at the
     same revision is `{:ok, …}` with no write.
   - **Crash between tree and `retain`.** A `compact/3` whose `retain`
     fails after its tree was written leaves `low_water` unchanged. The next
     call meets the conflict at R, verifies the existing tree, and retains
     (not `:contended`).
   - **Races.**
     - A concurrent append between the tree and the `retain` keeps the new
       row.
     - A concurrent retention is `:contended`.
     - A load that sampled its head before a `compact/3`, and reads a page,
       node or chunk after the `retain`, gives the base answer, not
       `:store_damaged`. Drive it with a Store wrapper that runs
       `compact/3` before the reader's first `:read` or first
       `:read_checkpoint`, as `AppendOnRead` does for L34.
     - An incremental write that loaded before a compaction, and writes a
       root naming a child below the new `low_water`: readers restart, fall
       back to the anchor, and give the base answer. The next write is
       whole.
   - **Full tree and retention.** A depth-4 tree compacts and retains, and
     every chunk and node below `through` is gone.
   - **Tenant rule.** A caller whose tenant differs from the seeded
     artifact's tenant receives `:not_found` for that id in the caller's own
     tenant. Assert that no Store call targets the seeded artifact's stream.
   - **Index.** For an index with IDs, `compact_index/2` keeps `list`
     pages unchanged and writes both trees in full. A revision-zero index
     succeeds with both revisions zero and writes nothing. Append a valid
     foreign row to an otherwise empty index. Compaction refuses with
     `{:error, {:invalid, :empty_index}}`, `low_water` stays zero, and the
     row and the empty list page are still readable.
   - **Compaction at a revision with an incremental root.** The append at R
     crosses the threshold and writes an incremental root at R. Then
     `compact/3`, with no further append, writes the anchor at R and
     retains. A read seeds from the anchor: the incremental root at R is
     rejected because its children are below `low_water`.
   - **First tree under the anchor key.** A stream whose first tree was
     written under `anchor_version()`, with no incremental root, seeds from
     it (step 2.2 reads both root keys).
   - Marked (PostgreSQL).
7. **Migration.** A stream written by the base revision (no root) reads with
   the same answers and the same row count as on the base. The first append
   over the threshold adds a full tree.
8. **Negative controls.** Each is a temporary edit that is reverted and
   never committed. Record each output.
   - (a) Read from 1 even when seeded: case 1's K = 3,000 counts fail.
   - (b) Skip the witness check: the wrong-witness case seeds from the view,
     in which the newest version is committed. `head/4` returns the newest
     version, so the test fails.
   - (c) Fall back to "no seed" on a pruned stream instead of the anchor or
     a fail-closed result: case 4's pruned case fails.
   - (d) Drop deleted versions from the encoded view: case 2's `versions`,
     `reap` cleanup and `sweep_unrecorded/4` comparisons fail.
   - (e) Retain in `compact/3` without the read-back check. Use a Store
     wrapper that alters the model bytes of a chunk or node returned by
     `:read_checkpoint` inside `compact/3`. With the check, `compact/3`
     returns an error and `low_water` is unchanged. Without it, the stream is
     retained and a later read fails closed, so the test fails.
   - (f) Write the automatic checkpoint from the view before this
     operation's own rows: case 2 fails.
   - (g) Remove the restart of step 2.8: case 6's race cases fail.
   - (h) Write every chunk and node on each automatic checkpoint, with no
     path copy: case 3's exact path-copy counts fail. Report separately
     whether the finite storage bound also fails.
   - (i) Skip the parent-digest check of chunks and nodes in step 2.4:
     case 3's altered child (a chunk or a node whose model bytes are changed
     with a recomputed Store digest) seeds, so the test fails.
   - (j) Skip the floor check in `new/1`: case 3's floor case fails.
   - (k) Write the full tree under `checkpoint_version()` instead of the
     anchor keys: case 6's "compaction at a revision with an incremental
     root" fails with a key conflict.
   - (l) Write the position root before the membership root. A forced crash
     between them leaves a position root with no membership root, and case
     3's write-order assertion (a usable position root always has its
     membership root at the same R) fails.
   - (m) In the path-copy writer, leave `pending_cleanup` (and, as a second
     run, `min_expiry` and `c`) of a rewritten chunk's entry unchanged: case
     2's "every seeded load used its root" fails, because step 2.4 rejects
     the root and the load falls back.
9. ELZ-520's test is updated as item 9 says, and it passes in both settings.
10. `README.md` (with the `## Changes` entry of item 8, the depth figures,
    the floor, the reserved range, the storage factor, the two consumer
    statements of item 3, and the growth list of item 10), `piece.json`
    (`contract`, `limits`, `dependencies`, the Telemetry and Config
    declarations, and `grounding` for each new scenario) and the example are
    updated and consistent.
    `rg "recovery migration is supplied|No artifact-specific history checkpoint" pieces/state/artifact`
    finds nothing.
11. The dependent ready Pieces pass (`state/recipe-store`,
    `workflow/tool-result-limit`, `integration/ai-text` and every other one
    that the small gate selects), and so do the per-ID consumers.
12. Run `mix test pieces/state/artifact/test`,
    `mix check --piece "$(git merge-base origin/main HEAD)"` and
    `git diff --check`, and report the commands and exit codes (or the exact
    local-service limitation per `AGENTS.md`). The task touches durable
    state, concurrency and a changed damage rule, so it needs the local small
    gate, a full independent review (`AGENTS.md` section 6), a green
    exact-head hosted `check-piece`, and the automated review pass (or its
    authorized replacement) before the merge queue.

## Limits: what still grows after this task

- **Until `ELZ-532` merges,** each successful seeded load decodes its full
  tree, its sampled tail and the witness at R when above `low_water`. An unpruned
  full-history fallback decodes from 1. The automatic writer targets a
  threshold, with no hard bound on the tail.
- **Until `ELZ-533` merges,** a `list` page
  and the index checkpoint write decode the whole index view. That task
  makes a page read only the index chunks covering its positions, plus a
  hash-bucketed membership lookup for the index rows since the checkpoint.
- **Until `ELZ-534` merges,** `reap/3` and
  `delete_all/3` retry the object delete of every deleted version on each
  call, because the Contract records no confirmed cleanup. Removing that
  needs a recorded cleanup state, which is a separate Contract change in
  that task.
- **Tree depth** remains a cost after all four tasks. Packed full trees
  have logarithmic depth. Incremental trees use their actual depth
  within the level-byte limit in item 1.
- **The capacity ceiling:** a full write is capped at 8,388,607 children
  per family per sequence by the Store key's 32-bit `fold_version` (about
  5.4 × 10⁸ versions of one artifact). It is a capacity ceiling, not a
  growing cost (item 10).
- No change to the index's best-effort consistency, to object storage, or to
  the Store's `retain` anchor rule. No background process.
