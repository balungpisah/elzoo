# state/artifact

Tenant-owned, versioned artifact *references* in the ready Store
(`state/event-log`, `integration/sql`) whose bytes live in the ready
`integration/object-store` Piece (ELZ-096). The Piece owns identity,
versioning, integrity verification, recorded access terms, expiry and
retention; it does not own byte transport (`Elzoo.ObjectStore` does) or
policy evaluation (the consumer and `domain/authorization` do). Upload and
reference commit are two explicit phases because object storage and
database writes are not implicitly atomic.

## Copy and providers

Select `state/artifact` with `mix elzoo.take`; the dependency-closed copy is
owned by the consuming application, without `Elzoo.Application`. See
[consuming](../../../docs/consuming.md). Piece dependencies:
`state/event-log`, `integration/sql`, `integration/object-store`,
`integration/crypto` (recipe), and `state/checkpoint`. Providers: `cure`, `jason`, `ecto_sql`,
`postgrex`, `req`, `req_s3`, `telemetry`, `elixir`, `otp`; exact versions,
source lists and claim-level grounding are in [piece.json](piece.json).
Cure is a build-time compiler; the compiled tables run without
`Cure.Compiler`.

## Use

```elixir
# the consumer's fold carries the artifact kinds; schema_version 1 stays in versions
fold = %{fold | kinds: Map.merge(fold.kinds, Elzoo.Artifact.kinds())}

{:ok, art} =
  Elzoo.Artifact.new(
    store: store,                       # the ready Store term {module, opts}; its own fold/limits
    object_store: object_store_config,  # %Elzoo.ObjectStore.Config{} — credentials are its injected Need
    clock: fn -> System.os_time(:millisecond) end,   # or {:manual, pid} in tests
    max_bytes: 16_777_216, max_metadata_bytes: 4_096, staging_ttl_ms: 3_600_000
  )

caller = %{tenant: "acme", principal: "alice", scopes: ["read", "write"]}

{:ok, rec} =
  Elzoo.Artifact.put(art, caller, "report-42", %{
    bytes: pdf, media_type: "application/pdf",
    access: %{tenant: "acme", principals: ["alice"], scopes: ["read"]},
    access_expires_at_unix_ms: :never, retain_until_unix_ms: 1_900_000_000_000
  })

{:ok, %{bytes: pdf, record: rec}} = Elzoo.Artifact.get(art, caller, "report-42", :head)
{:ok, head} = Elzoo.Artifact.head(art, caller, "report-42")
{:ok, %{entries: page, cursor: next}} = Elzoo.Artifact.list(art, caller, 20, nil)
{:ok, versions} = Elzoo.Artifact.versions(art, caller, "report-42")
{:ok, v2} = Elzoo.Artifact.new_version(art, caller, "report-42", %{bytes: revised_pdf})
{:ok, staged} = Elzoo.Artifact.stage(art, caller, "report-42", %{bytes: final_pdf})
{:ok, committed} = Elzoo.Artifact.commit(art, caller, "report-42", staged.version)
{:ok, %{record: _, object: outcome}} = Elzoo.Artifact.delete(art, caller, "report-42", 1)
{:ok, %{reaped: vs, object: results}} = Elzoo.Artifact.reap(art, caller, "report-42")
# every version, staging ones included, and its bytes; complete: false means call again
{:ok, %{deleted: vs, object: o, cleanup: cl, confirmed: cf, refused: rf, complete: done?}} =
  Elzoo.Artifact.delete_all(art, caller, "report-42")
# page by page for each ID: objects that earlier revisions left with no record (safe while they run)
{:ok, %{deleted: removed, kept: n, continuation: next}} =
  Elzoo.Artifact.sweep_unrecorded(art, caller, "report-42", page_size: 100, continuation: nil)
{:ok, %{record: rec, object: observation}} = Elzoo.Artifact.status(art, caller, %{artifact_id: "report-42", version: committed.version})
```

**Contract-arity note:** the issue lists operations as `stage/3`,
`commit/3`, `abort/2`, `put/4`, `new_version/4`, `head/3`, `get/3`,
`list/3`, `versions/2`, `delete/3`, `reap/2`, `status/2`, ELZ-487 adds
`delete_all/2` and ELZ-491 adds `sweep_unrecorded/3`. The consistent
reading used here counts the Piece handle plus subject arguments and treats
`caller` as the uniform presented argument (every operation presents a
caller): `stage(art, caller, artifact_id, input)`, `commit(art, caller,
artifact_id, version)`, `abort(art, caller, %{artifact_id, version})`,
`put(art, caller, artifact_id, input, opts \\ [])`, `new_version(art,
caller, artifact_id, input, opts \\ [])`, `head(art, caller, artifact_id,
opts \\ [])`, `get(art, caller, artifact_id, version)` (`:head` or an
integer), `list(art, caller, limit, cursor)`, `versions(art, caller,
artifact_id)`, `delete(art, caller, artifact_id, version)`, `reap(art,
caller, artifact_id)`, `status(art, caller, %{artifact_id, version})`,
`delete_all(art, caller, artifact_id)`, `sweep_unrecorded(art, caller,
artifact_id, opts \\ [])`.

## Records and layout

One Store stream `artifact/<tenant>/<artifact_id>` per artifact holds
self-contained `:non_state_bearing` records under head-revision CAS:
`artifact_staged`, `artifact_committed` and `artifact_deleted` each carry
the *full* version record plus its resulting `state`/`state_at`. These rows
do not establish complete history after pruning: a lost highest version or
deletion can leave contiguous surviving version numbers. Artifact loads
use a verified checkpoint tree or validate the full unpruned history.
`compact/3` creates a verified full anchor before retaining past rows.
A second stream
`artifact-index/<tenant>` holds `artifact_index` entries appended
best-effort on every `stage` and deduplicated at read.

An artifact version record is
`%{artifact_id, version, tenant, sha256, hash_format, object_sha256,
size_bytes, media_type, object_key, access, created_at_unix_ms, state_at,
access_expires_at_unix_ms | :never, retain_until_unix_ms | :never,
metadata, upload, state}` with `state ∈ {:staging, :committed, :deleted}`;
the artifact's head is its highest `committed` non-`deleted` version.
`upload ∈ {:committed, :uncertain}`. Since ELZ-491 `stage` appends the staging
record before it puts the object, so every record of a version staged by this
revision (staging, committed and deleted: a transition copies `upload`) says
`:uncertain`: the record does not know the upload outcome, and `commit` and
`status` verification resolve it, never a blind re-put. `:committed` appears
only on records of versions that earlier revisions staged, which still load,
commit, read and delete. The observed outcome of the put is the `upload` of
the `staged` event. `access` is `%{tenant, principals: [..] | :any, scopes:
[..] | :any}` with `tenant == record.tenant`. `object_sha256` is the
transport checksum (hex SHA-256 of the raw bytes) used to verify object
evidence on `commit`; it is disclosed record data, not part of the
Contract's record shape.

**No cross-stream transaction.** The tenant index and per-artifact streams
commit separately; index consistency with commits is best-effort and `list`
can miss or lag a just-committed artifact — documented, never hidden. A
Store `{:conflict, _}` maps to `{:error, {:commit_failed, %{expected,
observed}}}`; the losing commit changes nothing. An indeterminate Store
write is `{:error, {:commit_failed, :indeterminate}}` — possibly committed;
`status` (or the ready Store's `confirm/5` by nonce) reconciles.

## Content hash and object keys

`sha256 = SHA-256(<<hash_format::8, bytes>>)` (hex). `hash_format` is a
declared positive integer `1..255` stamped per record (v1 canonical form =
the raw bytes); verification always uses the record's stored format and a
format change is a declared migration — new records write the new format
and old records verify under theirs, never silent reinterpretation.
`:crypto.hash(:sha256, _)` per the ready `integration/crypto` recipe (OTP
directly; no wrapper, no new dependency).

Object keys are tenant-scoped and carry the content hash and a stage segment:
`artifacts/<tenant>/<artifact_id>/v<version>/<stage>/<sha256>`, where `stage` is
32 lowercase hex characters (128 bits from `:crypto.strong_rand_bytes/1`)
drawn once per `stage` call and written into the staging record before the
PUT, so a key exists only through its own stage's PUT (ELZ-491). The segment
comes before the hash so that no new key lies under an earlier-layout key: an
object store that keeps keys as paths (MinIO) cannot hold an object at a path
and another under it. Records of
earlier revisions carry the earlier layout
`artifacts/<tenant>/<artifact_id>/v<version>/<sha256>` and still decode, read,
commit and delete: every operation takes the key from the record and never
rebuilds it, and a record's key is checked to be one of these two layouts for
its own tenant, ID, version and hash. `tenant` and
`artifact_id` are validated to a safe segment charset (alphanumerics plus
`-_.`, no `/`, never `.`/`..`, 1..64 bytes) **before** key or stream
construction.

## Access, expiry and results

Every operation presents `caller = %{tenant, principal, scopes}` —
consumer-vouched attribution, not authentication (`state/lease` precedent).
Read paths (`head`, `get`, `list`, `versions`, `status`) and direct calls to
`commit`, `abort` and `delete` enforce the target record's terms and
`access_expires_at_unix_ms` before reporting its state. Denial takes
precedence over expiry. The tenant-scoped stream requires a matching
tenant for every operation. A content hash never grants access. Cross-tenant `artifact_id`
lookup returns `:not_found`, never `:access_denied`.

**Appending to an artifact with a committed head enforces that head's
recorded terms.** `new_version` checks the gate before staging anything;
`commit` re-checks it before every `staging → committed` transition, so a
caller denied by the current head cannot append a new head through `put`,
`new_version` or a manual `stage`+`commit`. With no committed head there is
no additional head gate. The first commit establishes the face. A caller who passes the head's terms may
declare the new version's `access` freely: narrowing or widening is the
caller's own declaration (widening policy beyond the recorded terms is
consumer-owned; the identity is vouched, not authenticated). `stage`
itself stays tenant-scoped — a staging record never becomes a head without
passing the gate, and it expires through `staging_ttl_ms`/`reap`.
A single `put` or `new_version` can still write for another principal.
Only its own staging key authorizes its internal promotion or cleanup
without the new terms. A separate `commit` or `abort` has no such authority.
Tenant maintenance (`reap` and the staging cleanup in `delete_all`) still
operates across principals. Restrict those commands to trusted maintenance callers.

`versions` enforces the head's (or latest record's) terms first, then
filters *each* returned record by its own recorded terms and expiry —
versions the caller may not access are omitted entirely, the same rule
`list` applies to denied heads; their terms, keys and metadata are never
disclosed.

Results: `{:ok, value}` or `{:error, reason}` with `reason ∈ :not_found |
:access_denied | :expired | :deleted | :too_large | :invalid | {:invalid,
field} | {:integrity_mismatch, info} | {:commit_failed, info} |
:staging_expired | :store_unavailable | :caller_transaction |
{:store_damaged, info} | {:object_store_refused, reason} |
:object_store_absent | {:object_store_unknown, reason}`, plus `:contended`
from `compact/3` and `compact_index/2` when another retention or write wins
and `:index_repair_limit` from `list` (below). Object-store
`unknown` outcomes are never converted to absent and never blind-retried;
`reconcile_put`/`commit` resolves them by verification.

`{:store_damaged, info}` is the fail-closed answer to unreadable persisted
state. `info` is `:incomplete_prefix` when the Store has a retained prefix
and no usable seed, or
`:incomplete_history` for a truncated read through the sampled committed
revision, `:malformed_reply` for a malformed Store reply, or
`%{count, first}` naming a sequence/validation or fold diagnostic
(`{:unreadable, seq}`, `{:inconsistent_version, v}`,
`{:illegal_transition, v}`) when an artifact or index row cannot be
decoded, disagrees with its version's immutable fields or breaks a legal
state edge. Reads, staging, version allocation and `list` treat damaged
state as a typed failure — never as absent, never as a valid filtered
page. Malformed, missing, duplicated, reordered or wrong-stream rows are
refused before object reads, uploads or Store writes. A concurrent append
after the sampled revision belongs to the next load. A seeded load skips
rows before the selected root R. It validates row R against the witness if
R is above `low_water`. When R equals `low_water`, row R was pruned. A
missing, invalid or mismatched witness rejects the seed. With no usable
seed an unpruned load reads from sequence 1. Damage limited to skipped
rows leaves the seeded answer unchanged. A selective load validates the
root, the nodes and chunks on the paths it reads, and the sampled tail.
Damage in an unread node or chunk leaves its answer unchanged. An
incremental write carries forward unread links, including links to damaged
children. Full-view operations detect that damage and apply the same
fallback rule. Full compaction rewrites the tree from a usable view.

`new_version` requires at least one recorded version (any state) of the
artifact, else `:not_found`; `put` allocates `max_version + 1` (`v1` for a
new artifact). `delete` applies to committed versions, `abort` to staging
— a wrong state is `{:error, {:invalid, :state}}`. `reap` is caller-driven
only: records past `access_expires_at_unix_ms` or `retain_until_unix_ms`, and staging past
`staging_ttl_ms`, move to `:deleted` and their bytes are deleted
best-effort and reported. A deleted version remains pending until a
successful object delete observed in this call is recorded after the late-upload
window and deletion stamp (see below). Only pending versions are deletion-attempted
again under `cleanup`; `confirmed` lists the versions whose confirmation appends
were acknowledged in this call. A stopped confirmation append adds
`confirm_interrupted: reason`, and a lost acknowledgement may still have
landed. `abort` and `delete` also attempt eligible confirmation
without changing their public results if the append fails. `:refused` or
`:unknown` leaves cleanup pending. There is no background process.
`media_type` is a bounded opaque tag (UTF-8, no NUL, ≤ 256 bytes, default
`application/octet-stream`).

## Operations and limits

- telemetry: **supported** — declared in-bundle family `[:elzoo, :artifact,
  staged | committed | deleted | integrity_failure | checkpoint]`.
  Checkpoint attempts report `sequence`, `rows_since`, `chunks_written`,
  `nodes_written` and `depth`, with tenant, artifact ID (nil for the index),
  stream, trigger and outcome. Deleted events include `confirmed` (boolean),
  whether the delete pass acknowledged a confirmation for that transition. A
  retry which sees that a concurrent cleaner confirmed a moved version skips
  its object call and has no observed outcome event for it. Events
  carry no bytes, keys, credentials or hashes. See `Elzoo.Artifact.Telemetry`.
- config: **supported** — construction-time bindings and bounds
  (`max_bytes`, `max_metadata_bytes`, `staging_ttl_ms`, `hash_format`,
  `object_opts`, `checkpoint_rows`, `checkpoint_chunk_records`,
  `checkpoint_fanout`). Create a new value to change a setting.
- control: **supported** — `delete`, `reap` and `abort` are recorded
  durable state transitions with applied/refused/failed results; no pause
  or drain claims.
- Data classification: artifact bytes are consumer data — never logged and
  returned only by successful `get`, never in errors, record inspect values or events; metadata (ids,
  hashes, sizes, terms) may appear.

**Record before upload (ELZ-491).** `stage` appends the staging record under
the head-revision CAS before it writes any byte, so every object key this
Piece writes is named by a record first. A lost CAS, a rejected append or an
indeterminate append writes no byte. An indeterminate append that did land
leaves a staging record with no object: `commit` refuses it as
`{:commit_failed, %{evidence: :absent}}` and `reap` removes it after
`staging_ttl_ms`. A refused object put aborts the record it just wrote
(a `:deleted` version that uses its version number); if that abort fails, the
version stays staging for `reap` or `delete_all`. One version number belongs to
one record, and each key of the current layout carries its own stage's segment,
so no stage puts under the current-layout key of another stage (copies of an
earlier revision still compute one shared earlier-layout key for one version
and hash, as before), and a `commit` of a version staged by this revision can
verify only bytes that this version's own stage put. `put` decides the absent
rule of ELZ-487 from the outcome its own stage observed in the call, not from
the record field. Because every new record says `:uncertain`, a version
staged by this revision and never committed is `unsettled` in `delete_all`
until a pass's reading is at or past its `created_at_unix_ms +
staging_ttl_ms`, whether or not its object is present: the Adapter makes one
PUT attempt (`retry: false`), but no Contract forbids a lower layer (a host
Finch pool or network path) from replaying a PUT whose response was lost, so a
present object does not prove that nothing more can land. Nothing is
recorded about it and the fold is unchanged. What a caller sees: a
`delete_all` within that time reports `complete: false` with the version under
`unsettled`, a repeat within it reports the same, and the first call past it
completes; a `state/recipe-store` that finishes its `delete/3` through
`delete_all` (ELZ-488) returns `{:error, {:delete_incomplete,
{:uploads_unsettled, versions}}}` in that time and `{:ok, :deleted}` from a
call after it. Committed versions are never affected.
This is the stated time bound, not a regression.

`sweep_unrecorded(art, caller, artifact_id, opts \\ [])` removes objects that
earlier revisions uploaded before a record append that never landed, and
confirmed recorded keys that reappeared. It takes
only `page_size` and `continuation` (any other option is `{:error,
:invalid}`) and the caller's tenant rule of `reap/3` (the caller's own tenant;
recorded principals and scopes are not consulted). It first loads the
stream's maximum version. A caller transaction, a Store failure, or a
retained prefix with no usable seed fails before the object listing. It
lists one bounded page under `artifacts/<tenant>/<artifact_id>/`. A page
holding a key outside that prefix or an invalid object key returns
`{:error, {:object_store_unknown, :unexpected}}` before any delete. After a
fresh load of the maximum and listed-key paths, it attempts to delete each
key no record names and that no stage can still claim, and each exact
recorded key whose version is confirmed absent. Keys of staging, committed
and pending deleted versions are kept. The result is
`{:ok, %{deleted: %{key => outcome}, stray: %{key => outcome}, kept, continuation}}`;
`stray` reports confirmed keys that reappeared (without changing their
confirmation). A key of the current layout
(`v<version>/<stage>/<sha256>`) is written only by its own stage, after that
stage's record, so an unrecorded one is deleted. A key of the earlier layout
(`v<version>/<sha256>`) whose version is above the fresh load's `max_version`
is kept and counted in `kept`: a copy of an earlier revision uploads such a key
before it appends its record of that version, and that append can still land
while no record holds the version. The maximum never goes down: records are
only appended (`delete`, `reap` and `delete_all` append `:deleted` records),
and a retained prefix without a usable seed or a missing row in the sampled
tail fails the load closed. So once a load
has seen `max_version` at or above a key's version, a record holds that
version, the earlier copy's append can no longer land, and a later sweep
deletes the key. This holds while copies of an earlier revision still run. A
key under the prefix in any other shape (no hash, `v0`, a leading zero, not a
number) is one that no stage writes, and it is deleted. The list comes before the fresh load, so under this revision a
key present at list time is named by that load; a load that fails after the
list deletes nothing. An outcome other than `:deleted` or `:absent` leaves that
key: once the store is healed, walk again from `continuation: nil`. It needs
the object-store binding to allow `list` (only this function does); a refused or
unknown list is `{:object_store_refused, _}` or `{:object_store_unknown, _}`. Run it page by page for each artifact ID; it is
safe while copies of an earlier revision still run (their keys above the
recorded versions are kept, as above).

Limits: no atomic object+record commit (impossible across the two
boundaries): the record comes first, and an object that never arrived or a
record that never committed is a staging version that `status` exposes and
`reap`/`delete_all` remove; no presigned-URL lifecycle management, malware scanning,
streaming upload (single-shot `put`), cross-store replication or
cross-tenant sharing. The tenant index is best-effort.

### History checkpoints

`checkpoint_rows` defaults to 64 and accepts 16 through 100,000 or
`:never`. After an eligible committed append, the writer attempts a
checkpoint at the configured distance from its loaded root. `stage` also
attempts an index checkpoint after its index append commits. A `list` page
that reads the tail can write an index checkpoint at its sampled revision. Failed or skipped
writes, direct Store appends, concurrency, rejected roots and disabled
writes can leave a longer tail. `:never` disables the automatic writers.
Reads still probe both root keys, so the old damage rule holds only on a
root-free, unpruned stream.

`checkpoint_chunk_records` defaults to 64 and accepts 1 through 4,096.
`checkpoint_fanout` defaults to 64 and accepts 2 through 256. The writer
fits each leaf and node within the Store's `max_checkpoint_bytes`.
Automatic checkpointing requires `max_checkpoint_bytes` of at least
`max_record_bytes + 1_024`. The full checked size includes model bytes,
stream bytes and 131 bytes of Store framing and digest. If a new handle
lowers either layout limit below the loaded tree's limit, an automatic
path-copy attempt fails and the committed operation retains its result.
Existing checkpoints remain readable. After the stream advances,
`compact/3` and `compact_index/2` can write full trees under the new limits.

An artifact checkpoint contains every version's latest record, including
deleted records, the ever-committed flag and the confirmation stamp.
Index checkpoints contain the first-seen position tree and a membership
tree keyed by the first eight bytes of SHA-256, with equal keys in the
same leaf. Membership is published before the position root. Keep fold
versions `0x41000000..0x41FFFFFF` and `0x42000000..0x42FFFFFF` reserved
for Artifact. The former serves artifacts and index positions, the
latter index membership.

A successful selective artifact load reads the root and the remaining
nodes and chunk on each path required by the requested version, the head
or a version named in the tail. It reads the actual rows through the sampled
revision, plus the witness at R when retained. Shared paths read each
checkpoint once. If the tail deletes the head, finding its successor adds
at most one descent and one chunk beyond the paths already read. An
automatic write that adds versions can also read the right-edge path and
its last chunk. The cost depends on effective fanout, chunk size and actual
depth. Packed trees have logarithmic depth, and incremental trees follow
their encoded 256-level cap. An unpruned fallback reads from sequence 1.
A retained fallback can read the full anchor. If a checkpoint writer
reaches a child below the sampled floor, it can use that anchor to
attempt a full replacement at its committed append revision. A transient
right-edge failure skips that checkpoint attempt. The append still uses
its sampled revision.

`sweep_unrecorded/4` loads the root and tail before listing. Its fresh load
also reads the paths for distinct versions at or below the sampled
maximum named by listed keys in either supported layout. These paths share
checkpoints with each other and with the fresh load's tail paths.

A successful seeded `list` page reads the position root, the path nodes
and the nonempty position chunks that overlap the page, at most one
chunk per position. It validates the witness at R when retained. When a
page ends at or beyond the seeded ID count, it also reads the actual
tail through the sampled revision and a membership path for each
distinct tail ID, sharing checkpoints across paths. The page then loads
each ID as `head/4` does. An eligible writer with a usable seed reads
the tail and its membership paths, plus the right edge when it adds
positions.
It rewrites the affected paths and publishes the membership root first.
Depth, fanout and path sharing affect the cost. The checkpoint threshold
targets a short tail without a hard bound.

An index page validates the roots, nodes, chunks and rows it reads.
Path-copy writes can carry damage in unread children until a full load
encounters it. If a required membership read fails, or the decoded
position records contradict a membership miss, recovery verifies the
complete position tree and deduplicates the sampled tail using its IDs.
This traversal reads at most 2,048 position child checkpoints. A needed
2,049th child makes `list` return `{:error, :index_repair_limit}` without
replaying rows or writing checkpoints. `stage` still tries its best-effort
index append and skips the checkpoint. An eligible write from a fully
verified recovery view attempts to rebuild both trees, with membership
published first. An unusable position seed within the budget uses the retained
anchor fallback or replays an unpruned index from sequence 1.

`versions/3` and `compact/3` read the full selected artifact tree.
`compact_index/2` reads the full index and verifies both full anchors
before retention.
`reap/3` and `delete_all/3` load selectively. For a usable seed, they read
the root, sampled tail and witness if retained, chunks touched by the tail
and paths and chunks containing due or pending versions (plus all live
versions for `delete_all`). Untouched branches use their checked aggregates;
tail-touched leaves are evaluated after folding the tail. Each visited path
costs at most depth minus one child nodes plus its chunk; shared
checkpoints are reused. Each pass attempts one object delete per acted
version, and at most `ceil(acted versions / max_batch_size)` confirmation
appends. Confirmed versions need no delete; without live or pending versions,
`delete_all` performs no object call and visits only tail-touched paths.
The unpruned replay and retained-anchor fallback rules still apply.

Depth counts node levels, including the root. With packed 64-entry nodes
and 64 records per chunk, depths one, two and three cover 4,096, 262,144
and 16,777,216 artifact versions. Incremental trees can be deeper than a
packed full tree. Their encoded level cap permits 256 node levels.
Overflow fails the checkpoint attempt and preserves the previous root.
Every successful incremental tree write over T actual rows has a
model-byte estimate of `2 × (T + 1) × (B + d × (33 + 100 × F))`, where B
is its largest written chunk model, d is resulting depth and F is
effective fanout. For the index, use the actual distinct tail IDs handled
by each tree in place of T and add the two family estimates. This estimate
excludes full writes and abandoned partial writes. The Store's signed
32-bit fold version and the reserved sub-ranges cap a single write at
8,388,607 children per family and sequence.

`compact(art, caller, artifact_id)` and `compact_index(art, caller)` write
full anchors and verify them before pruning through their sampled revision
R. They return `{:ok, %{stream: stream, retained_through: R, revision: R}}`
on success. A revision-zero index has no history to compact. An index
with committed rows but no artifact IDs returns
`{:error, {:invalid, :empty_index}}` and leaves its history intact.
The caller's tenant selects the stream. Artifact access terms
do not gate compaction, so a same-tenant caller denied on content can
still prune. The full-history fallback is then gone. Rows and superseded
checkpoints stay until explicit compaction. Current roots can still
reference older-sequence children.

`put` aborts the version it staged when the commit fails definitely: a lost
commit CAS (before its bounded retry stages the next version and when the
retries are spent), an object mismatch or size mismatch at verification, an
absent object after this call's own upload was acknowledged, `:staging_expired`,
`:access_denied` and `:expired` (the abort is reported by the `deleted` event
with cause `abort`; `put`'s result is unchanged; an abort that loses its own
CAS to another writer is tried again, at most twice more, and then the version
stays staging for `delete_all` or `reap`). It keeps the staged version
after an absent object whose upload outcome was unknown (it may still land),
an indeterminate commit, an unknown or refused object-store verification,
`:store_unavailable`, `{:store_damaged, _}`, `:caller_transaction` and every
other error, because a later `commit` or `status` may still settle it;
`status`, `abort`, `delete_all` and caller-driven `reap` expose or remove
that version. `delete_all` is the way to remove every version of an
artifact: it aborts staging versions, reaps due committed versions and
deletes the others under their own recorded terms (a version they deny is
reported under `refused` and left), in CAS batches of `max_batch_size` with
at most two reloads after a conflict (then `interrupted`), and retries the
bytes of pending deleted versions under `cleanup`. Both object maps contain
actual delete outcomes of this call; a reload that sees a concurrent
confirmation can skip the object delete of a version it moved earlier. It
reports the versions whose confirmation append was acknowledged under `confirmed`, and stops
on an unsuccessful confirmation append with the bare reason under
`interrupted`. After object deletes it checks the stream head, and checks again if it
acknowledges confirmations; a head that moved reloads and runs another
pass within the same retry budget, then reports
`interrupted: {:commit_failed, %{expected, observed}}`.

A version never committed with `upload: :uncertain` inside its window is
listed under `unsettled`. Every version, including those ever committed,
needs an acknowledged confirmation after its window before later calls
skip its key. `complete: true` requires no refusal, interruption or
unsettled version, and every version deleted with either a recorded
confirmation or (for a version ever committed still inside its window)
a successful object delete observed in this call. A legacy never-committed
version marked `upload: :committed` is not `unsettled` but still needs
confirmation for completion. A clock behind the deletion stamp prevents
confirmation; a post-window success then remains pending and incomplete.
An earlier completion or elapsed time alone does not skip a pending key.

**Need of the host (late uploads).** Before its object deletes, each pass
takes a clock reading. A confirmation records that reading only if it is
a valid timestamp at or after both `created_at_unix_ms + staging_ttl_ms`
and the deletion's `state_at`, and the exact recorded key's delete returned
`:deleted` or `:absent`. An S3 DELETE of an absent key returns 204; the
binding reports `:deleted`, not evidence of prior presence. Confirmation
is appended afterwards in CAS batches; a lost acknowledgement may have
landed. A crash before the delete writes no confirmation; a crash after
it but before the append leaves cleanup pending. An eligible repeat may
confirm a key already absent.

The Need: `staging_ttl_ms` exceeds the longest time from that creation
reading to the last moment the store can install the upload, including
all outstanding PUTs from earlier revisions. For a record-first stage
this includes the load, hashing, staging record append and best-effort
index write before the PUT, the request deadline (`deadline_ms` in
`object_opts` or the binding's default), and the time the store or proxy
may still apply an accepted request (the host's estimate). This Piece
uses no presigned uploads. Under this Need a confirmed key stays absent;
a later reappearance from a broken Need is detectable on a listed page
by `sweep_unrecorded` under `stray`. A committed version's completion
inside the window means the delete succeeded in this call, not that no
late PUT can arrive. A version staged after the final head check is a new
write. `list` propagates any storage or
damage failure as an error — a storage failure never looks like a valid
filtered page; Memory is volatile test evidence only; PostgreSQL
durability/fsync is the provider's contract. Access terms and the artifact
head come from each artifact stream.
The index and artifact streams continue to commit independently.

Before uploading, `stage` measures every encoded lifecycle state and upload
outcome with the maximum valid `state_at` timestamp (`2^63 - 1`). The Store
record bound therefore reserves both state-name and timestamp-width growth;
an oversized version is refused as `:too_large` without upload or a staging row.
Timestamps use nonnegative signed-bigint Unix milliseconds.

## Evidence and grounding

- `cure/elzoo/artifact.cure`: 18 equalities that together exhaust the access-decision and
  state-transition tables (access: A1–A6; transitions: T1–T9; `delete_all`
  events E1–E3: every event that `erase_event/2` gives for a staging or a
  committed version, due or not, steps to `VDeleted`); checked by the pinned
  Cure. The production integer comparison is finite-test-grounded
  (same scoped claim as `state/lease`).
- `test/elzoo/artifact_test.exs`: 38 scenarios (A1–A3, L1–L35) on the volatile
  Memory Store, the disposable MinIO (`ELZOO_TEST_S3_*`, fail closed) and
  loopback stubs — construction/segment/bounds validation, roundtrip,
  cross-tenant `:not_found`, recorded-terms denial, expiry, integrity
  mismatch, absent-evidence commit refusal, unknown-put staging, staging
  expiry, abort/delete/reap, list, hash-format migration, credential-free
  values, telemetry events, pure-table agreement, append access gates,
  per-version filtering, deletion retry, storage/damage propagation,
  prefix/middle/fully-retained and malformed history refusal, lifecycle-size
  admission, exact timestamp-key roundtrip, commit-time checksum mismatch,
  a deterministic real Memory CAS conflict and paged sequence coverage; and
  E1–E13 (ELZ-487): `put` aborts the version whose commit lost the CAS, every
  version when the retries are spent, and after a mismatch or an absent
  object following an acknowledged upload; it keeps the version after an
  indeterminate commit, an unknown verification and an absent object after
  an unknown upload; `delete_all` removes staging, committed and deleted
  versions and their bytes, reaps a due version, refuses a denied one,
  reports and retries a refused object delete, reloads after a concurrent
  stage, stops after the last conflict, and moves versions in batches; the
  `erase_event/2` table; `put` also aborts after a size mismatch,
  `:staging_expired`, `:access_denied` and `:expired`, and tries an abort that
  lost its CAS again; and R1–R11 (ELZ-491): a stage that loses its record
  append writes no byte (with other and with equal bytes), `put` through the
  same race records every key, a rejected or indeterminate staging append puts
  no object, a landed record without an object (an indeterminate append that
  landed, and a staging process killed after its append and before its put)
  is refused by `commit` and reaped, refused, acknowledged and unknown puts
  after the record (a refused put's abort, its deleted event and no staged
  event; an abort that fails leaves the version staging for reap), a staged
  object never committed is reaped with its bytes, a base-revision staging
  record (`upload: :committed`) still commits, reads and deletes, and
  a never-committed version is unsettled until its `created_at_unix_ms +
  staging_ttl_ms`, `sweep_unrecorded/4` removes objects with no record, keeps
  live and pending recorded keys, pages, leaves a longer ID and another tenant,
  keeps the objects of stages forced before and after its list, refuses other
  options, and is refused without a listing binding, and it fails closed
  before deleting anything: an unavailable or retained stream fails before the
  list, a load failing after the list deletes nothing, an unknown list is the
  unknown error, and a page with a key outside the caller's prefix deletes
  nothing.
- `test/elzoo/artifact_postgres_test.exs`: P1–P4 on the ready PostgreSQL
  Store (`ELZOO_TEST_DATABASE_URL`, fail closed) — durable lifecycle, CAS
  conflict mapping with unchanged staging after a deterministic competing
  PostgreSQL append between load and commit, ordinary Store rows and
  caller-transaction refusal. The pre-load foreign-row success case is
  retained as a separate positive control within P2. PE1–PE9 run the
  ELZ-487 scenarios on this Store; PR1–PR11 the ELZ-491 ones; P4 also shows
  `delete_all` and `sweep_unrecorded` refusing a caller transaction before any
  object-store request.
- ELZ-531 lists finite checkpoint cases in the manifest. PostgreSQL and
  MinIO exercise the seed and tail counts, lifecycle equivalence and a
  retention race. Memory cases exercise the binary layout, path-copy
  writes, model bytes, membership, rejected seeds and bounded splits.
- ELZ-533 pins visited index paths and sampled rows at 100 and 5,000 IDs
  on Memory and PostgreSQL. Memory cases also exercise pagination across
  the write threshold, the stage writer, witness and membership damage,
  and the position verification budget.
- ELZ-534 tests: counted cleanup paths and object deletes at 50 and 500
  confirmed records, with Memory/FakeS3 and PostgreSQL/MinIO. Memory
  scenarios also exercise clock regression, refused/unknown outcomes,
  late-upload replay, failed and racing confirmation batches, tail-touched
  pending versions, migration of an existing tree and stray exact keys.
- Upstream: `Elzoo.ObjectStore` finite results and checksum contract;
  `:crypto` SHA-256; the ready Store's CAS and transaction boundary;
  Jason encoding; `telemetry` synchronous `execute/3`.

## Changes

- **2026-12-24, breaking.** Direct `commit` and `abort` now require the target version's
  access terms and expiry, including the first direct commit. This supersedes
  the earlier first-commit guidance below. These operations, `get` and `delete` may return
  `:access_denied` or `:expired` before a state error such as `:deleted`.
  Use an admitted principal for a separate commit or abort. For a write
  granting access only to someone else, use `put` or `new_version`.
  Use trusted tenant maintenance for expired staging records.
  The unused `Record.max_segment/0`, `Record.states/0` and
  `CheckpointTree.membership_version/0` accessors were removed. If you used
  them, keep the corresponding constants from your previous copy.

- **2026-12-24:** `status/3` now emits the declared
  `[:elzoo, :artifact, :integrity_failure]` event with `via: :status` when it
  reports `object: :mismatch`. The event and that `via` value were declared
  but never emitted from `status/3`; its result is unchanged. The result
  vocabulary names `:object_store_absent` as the atom the code returns (the
  text said `{:object_store_absent}`) and lists `:contended` and
  `:index_repair_limit`. Nothing to migrate.
- **2026-12-24, breaking:** `commit/4` on an already committed version now
  applies that version's own recorded terms and expiry before it returns the
  record. Before, any caller of the tenant got `{:ok, record}` (access
  terms, object key, hashes and metadata) for a version `get/4`, `head/4`,
  `versions/3` and `status/3` refuse to it. **What breaks:** a caller the
  version's terms deny now gets `{:error, :access_denied}`, before and after
  the expiry (deny precedes expiry), and a caller the terms admit gets
  `{:error, :expired}` once `access_expires_at_unix_ms` has passed. The
  first `staging → committed` commit is unchanged, also for a writer whose
  own declared terms exclude it. **To migrate:** treat the first `{:ok, _}`
  as the commit result. A refusal on a repeated `commit/4` confirms nothing
  about the target version: the head gate gives the same `:access_denied`
  and `:expired` while the target is still staging. To learn whether an
  earlier commit landed, read the version with `status/3` or `get/4` as a
  caller its terms admit. No stored data changes.

- **2026-12-10:** When `seed_index/6` hits `:pruned_child` on an incremental membership read and position-tree recovery exceeds the `2,048`-child `recover_index/1` cap, it now bubbles `:pruned_child` to `load_stream/6`'s anchor fallback at `head.low_water` instead of returning `{:error, :index_repair_limit}` (which remains reserved for `:invalid` membership damage).

- ELZ-534 (#1262), **breaking**. Cleanup maps contain only pending versions,
  not all deleted versions. Read the new `confirmed` lists in `reap` and
  `delete_all`, and handle `confirm_interrupted` in `reap` (existing
  `interrupted` in `delete_all`). Completion now requires recorded
  confirmation except for ever-committed versions with a successful
  delete inside their window. Read `stray` from `sweep_unrecorded` for
  reappeared confirmed keys. Existing roots and deleted records need no
  format migration: eligible cleanup records confirmations when their
  object deletes and confirmation appends succeed. Ensure the host's
  late-upload Need covers outstanding legacy uploads too; retain
  `artifact_absent` in the Store fold.

- ELZ-533 (#1270), **breaking**. Index pages check the roots, nodes,
  chunks and rows the page reads. Seeded pages read their positions and
  read tail rows and membership paths when they end at or beyond the
  seeded ID count. Automatic index checkpoint writers use the affected
  paths. Only a page that reads the tail can attempt an automatic
  checkpoint. Membership recovery can return `{:error, :index_repair_limit}`
  at the position verification cap. No data migration is needed. Set
  `checkpoint_rows: :never`
  to disable automatic writes. Reads still probe both root keys. A
  root-free, unpruned stream reads from sequence 1.

- ELZ-532 (#1269), **breaking**. A selective operation detects damage in
  the root, the children it reads and the sampled tail. An incremental
  write carries unread links forward, including links to damaged children.
  Trees from ELZ-531 require no migration. To keep the older full-history
  rule, use a root-free, unpruned stream and disable automatic writes with
  `checkpoint_rows: :never`. Reads continue probing both root keys.

- ELZ-531 (#1268), **breaking**. An artifact or index checkpoint changes
  damage detection for its skipped prefix. Verified full compaction can
  retain old rows, which earlier copies refuse to read. Automatic writes
  are on by default. Add the `state/checkpoint` dependency and merge the
  new `artifact_absent` kind from `Artifact.kinds/0` into the fold. An
  older copy whose fold lacks that kind refuses a stream that contains it.
  Every Store supplied to Artifact must implement `latest_checkpoint/3`.
  Artifact calls it for both root keys on every load, including with
  `checkpoint_rows: :never`. A Store with no root returns `{:ok, :none}`.
  The ready Memory and PostgreSQL Stores already implement the checkpoint
  callbacks. In a custom Store or test wrapper, implement or forward
  `latest_checkpoint/3`, `read_checkpoint/4`, and `put_checkpoint/2`.
  Explicit compaction also uses `retain/5`. The Store term is the first
  argument to each callback. Existing unpruned streams
  need no migration. Raise the Store checkpoint limit to the floor, or
  disable automatic writes with
  `checkpoint_rows: :never`. To preserve the old damage rule, keep streams
  root-free and unpruned and avoid both compact calls.

- ELZ-487 (2026-12-02): new `delete_all/3` removes every version of an
  artifact, staging ones included, and its bytes, with a `complete` flag;
  additive. `put/5` now aborts the version it staged when its commit fails
  definitely (see "Operations and limits"), so that version reads `:deleted`
  where it used to stay `:staging` (issue #1120). **Breaking** by the list in
  `AGENTS.md` section 4, because that output changes. To move: a caller
  that committed such a leftover version itself stages and commits with
  `stage/4` and `commit/4` instead of `put/5`.
- ELZ-491 (2026-12-02): `stage` appends the staging record before it puts the
  object (issue #1133), so every object key is named by a record first and
  reap's obligations cover every byte; new `sweep_unrecorded/4` removes objects
  that earlier revisions left with no record. **Breaking** by the list in
  `AGENTS.md` section 4 (an output changes): every record of a newly staged
  version says `upload: :uncertain` where a successful upload used to record
  `:committed`, and a refused upload now leaves a `:deleted` version that uses a
  version number where it left no version. To move: read the upload outcome
  from the `staged` event or from `status/3`, not from the record's `upload`
  field. The object key of a newly staged version gains a segment,
  `.../v<version>/<stage>/<sha256>` (`stage` 32 hex characters, random per stage): a
  consumer that builds keys itself must take them from the record instead
  (`object_key`); records of earlier revisions keep their earlier keys and
  still read, commit and delete. A copy of an earlier revision does not
  decode the new layout: it refuses (fails closed on) an artifact once a
  record of this revision exists in its stream. Roll out readers first: run
  this revision everywhere that reads or writes an artifact before any copy
  stages with it, or keep copies of an earlier revision off artifacts that
  this revision has staged. Also changed: `delete_all/3` within `staging_ttl_ms` of a stage that
  this revision recorded and that was never committed returns `complete:
  false` with that version under `unsettled`, even when its upload was
  acknowledged or refused and aborted; and after a refused first stage of a
  new artifact ID, `delete_all/3` finds that `:deleted` version instead of
  `{:error, :not_found}`, and `new_version/4` stages version 2. To move: when
  `unsettled` is not empty, call `delete_all/3` again after `staging_ttl_ms`;
  treat a `:deleted` first version like any deleted version. Migration step:
  call `sweep_unrecorded/4` page by page for each artifact ID (it is safe
  while copies of an earlier revision still run), and walk again from
  `continuation: nil` if any `deleted` outcome was `:refused` or `:unknown`.
  Only an orphan in the earlier key layout whose version N is above the
  artifact's recorded versions is kept. It is deleted by the first sweep,
  after a record holds version N (the stream's maximum is at or above N),
  whose listing page holds the still-unrecorded orphan and whose delete of
  it succeeds; each `stage`
  under that artifact ID records the next version, so it takes
  N minus the current maximum stages to get there. It is kept for ever if the
  stream never reaches N (an ID that is never staged again, or a version far
  above the maximum, such as a 40-digit one). To release it by hand: once no
  copy of an earlier revision runs and every staging write those copies
  started has drained (no PUT or record append of one can still land),
  delete the object; where N is only a few
  versions above the maximum, staging and deleting content under that ID
  until a record holds N also releases it for the next sweep.
- ELZ-520 (2026-12-03): the Contract now states what a `list` page reads (the
  whole tenant index, then the full stream of each listed artifact, as
  `head/4` reads it) and that every operation on an artifact reads its whole
  history; test L35 pins the Store calls and decoded rows of a page. Nothing
  breaks: no code change.
- 2026-12-14 (breaking for invalid clock readings and `retain/4` `:caller_transaction`):
  - Every operation reading `art.clock.()` (`stage`, `commit`, `abort`, `delete`, `reap`,
    `delete_all`, `new_version`, `head`, `get`, `list`, `versions`, `status`) now validates the
    clock reading as a nonnegative signed-bigint Unix millisecond timestamp before any write or
    comparison, returning `{:error, :invalid}` (or interrupting `delete_all` with
    `interrupted: :invalid`) instead of persisting an undecodable `state_at` row that permanently
    damages the stream. `versions/4` now reads the clock once (after loading the stream) instead of
    twice so the access check and per-version filter evaluate the same instant. **To move:** ensure
    the configured clock returns valid nonnegative Unix ms integers.
  - `retain/4` (used by `compact/3` and `compact_index/2`) now returns `{:error, :caller_transaction}`
    when the Store rejects or reports `{:unknown, :caller_transaction}` instead of
    `{:error, {:invalid, :caller_transaction}}` or `{:error, :store_unavailable}`.
  - `new/1`, `put/5`, and `input_access/2` now refuse non-keyword `opts`/`object_opts`, struct/non-keyword
    `store` options, and improper `principals`/`scopes` lists with typed `{:error, ...}` replies
    instead of raising.
- **2026-12-15 (breaking):** Local `Elzoo.ObjectStore.put/4` refusals (`origin: :local`,
  attested no-send) now abort the staging record without dispatching an HTTP `DELETE` and without
  appending a durable `artifact_absent` confirmation, reporting `object: :absent` and
  `confirmed: false` on the `[:elzoo, :artifact, :deleted]` telemetry event. What breaks: even for
  a valid caller with no `:declaration` option, a local put refusal now (1) sends no cleanup
  `DELETE` request, (2) emits `object: :absent` and `confirmed: false` on
  `[:elzoo, :artifact, :deleted]` where previously `object` carried the `delete_object/2` outcome
  (`:deleted`, `:refused`, `:unknown`, or `:absent`) and `confirmed` could be `true` once the
  staging TTL had elapsed, and (3) leaves durable absence confirmation for a subsequent delete
  pass such as `delete_all/3`. Previously, the internal abort called `Elzoo.ObjectStore.delete/3`
  with the caller's `object_opts`, which could dispatch an HTTP `DELETE` when a caller supplied a
  valid `"delete"` Effect declaration to `put/5` or `stage/4`. Post-dispatch refusals
  (`origin: :provider` and `:adapter`, the latter defensively) strip `:declaration` and put-only
  options before issuing the cleanup `DELETE`. **To move:** update telemetry consumers and tests
  that assert a cleanup `DELETE` request, a non-`:absent` `object` value, or immediate
  `confirmed: true` after a local `ObjectStore.put/4` refusal to expect `object: :absent` and
  `confirmed: false`, and rely on `delete_all/3` (or `reap/3`) when durable confirmation is
  required.
