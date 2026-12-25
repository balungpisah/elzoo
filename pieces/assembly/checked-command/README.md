# assembly/checked-command

`Elzoo.CheckedCommand` commits a schema-checked, gate-checked and authorized
command without creating a Run. The caller holds an immutable handle over an
existing atomic `Elzoo.DurableLog.Store`; the Piece starts no process and owns
no global cache, Repo, identity provider, clock or remote effect. Resource
mutation, the retained command result, Approval events and an optional pending
outbox notification share one Store append.

The public surface is `stream/1`, `decode_stream/1`, `fold/0..1`, `limits/0..1`,
`new/2`, `execute/3`, `release/4`, `result/3`, `resource/3` and `maintain/3`.
Codec and projection helpers remain internal implementation details.

This is a bounded command Assembly, not a generic workflow or transaction
engine. It uses the existing `PayloadSchema`, `PatternStep`, `Authorization`,
`Approval`, `TriggerBinding` and Store contracts directly. It does not claim
RunEngine parity: the separately owned root-consumer acceptance must invoke the
actual public RunEngine.

A tenant has no lifetime cap: no limit on its operations, rows or resources.
Terminal receipts are kept for a fixed window of trusted time and then evicted;
the live state (resources, retained receipts and the Approval state) is bounded
by the Store's checkpoint budget. Retention is optional; when `maintain/3` runs
with a self-contained checkpoint, confirmed retention keeps each load to one
checkpoint read plus a short tail of rows on a healthy sequential run.

## Bind a command

`new/2` accepts a Store tuple with atomic append visibility and a descriptor
with exactly these required atom keys and four optional ones:

```elixir
%{
  id: "trigger/install",
  version: 1,
  content_hash: <<...::256>>,
  effect_class: "publish",
  port: checked_port,
  schema: compiled_payload_schema,
  prepare: prepare_fun3,
  gate: %{call: gate_fun2},
  approval: %{verifiers: ["command-reviewer"], max_age: 60_000},
  outbox: "command-notifications", # optional; omit or set nil for no item
  window_ms: 86_400_000,           # optional, default 86_400_000 (one day)
  max_skew_ms: 60_000,             # optional, default 60_000
  checkpoint_rows: 64              # optional, default 64
}
```

The descriptor is trusted fixed host configuration. `version` is 1..2^31-1;
the id, effect class, verifier IDs and other identifiers use the Piece's
1..128-byte UTF-8/no-NUL identity bound. `content_hash` is 32 bytes. The
descriptor identity must change whenever schema or preparation meaning
changes. `schema` must be a compiled token returned by the actual
`PayloadSchema.build/2` boundary; serialized schemas and functions are not
accepted. `gate` has exactly a `call/2` function. `approval` has exactly
`verifiers` (1..64) and positive `max_age`; Approval keys use revisions
1..2^31-1. A `:once` requirement name must also fit the command key's
1..128-byte/no-NUL identity bound; `:run` and `:root` remain unsupported.
`window_ms` is 1..2^63-1, `max_skew_ms` 0..2^63-1 and `checkpoint_rows`
1..1,024. The Store's declared outbox destinations must include a configured
destination. The Piece retains neither functions nor the Store/provider
configuration in command records.

The Store's `limits.max_checkpoint_bytes` is the live-state budget, framing
included; `new/2` refuses a Store whose budget is below 2,097,152 bytes (twice
the 1,048,576-byte record bound). Size `max_checkpoint_bytes` to hold the
maximum live resources, receipts still within `window_ms`, receipts pinned by
unacknowledged outbox items, non-evictable version 1 receipts, pending ASKs
and the `Approval` state (request, release and consumed keys), plus headroom
for the next transition and Store checkpoint framing. Every Store fold that
reads a tenant stream admits the kinds `checked_command` (schema versions 1
and 2) and `checked_command_maintenance` (version 1), both state-bearing.
Use the public Store-configuration and stream-naming helpers on
`Elzoo.CheckedCommand`:

```elixir
fold = Elzoo.CheckedCommand.fold(destinations: ["command-notifications"])
limits = Elzoo.CheckedCommand.limits() # or limits(max_checkpoint_bytes: ...)
{:ok, stream} = Elzoo.CheckedCommand.stream(tenant)
{:ok, ^tenant} = Elzoo.CheckedCommand.decode_stream(stream)
```

`stream/1` validates `tenant` under the Piece's 1..128-byte UTF-8/no-NUL
identity bound (`{:error, :invalid_request}` otherwise); `decode_stream/1`
decodes a canonical `"cc1:"` stream name back to `{:ok, tenant}` or `:error`.
`fold/0..1` accepts only `:destinations` (default `[]`, valid DurableLog
destinations) and returns the fold map with a no-op `:reduce`; `limits/0..1`
defaults to `max_record_bytes: 1_048_576`, `max_batch_size: 1`, and
`max_checkpoint_bytes: 2_097_152`, refusing below-minimum bounds or unknown
options with `ArgumentError`.

The host supplies a current exact execute context:

```elixir
%{tenant: tenant, actor: actor, policy: policy,
  own: own_authority, parent: parent_authority, facts: portable_facts,
  now: unix_ms}
```

`now` is the host's trusted clock, integer Unix milliseconds 0..2^63-1.
Release adds `approver: %{identity: reviewer_id, authority: current_authority}`
and `revoked` (a proper list of fresh `{verifier, evidence_id}` keys). The
approver map has exactly those two keys, matching Approval's release
boundary. The host authenticates and vouches for tenant, actor, approver,
authority, clock and current revocations. They are Needs, not authentication
implemented by this Piece. Facts must already use Authorization's portable
values (`nil`, booleans, bounded integers, `{:text, binary}`, `{:bytes,
binary}`, `{:list, values}` or `{:record, [{name, value}]}`); raw JSON maps and
strings are not converted into facts. They are validated and normalized by
Authorization, then passed to the pure preparer as exactly
`%{tenant: context.tenant, actor: context.actor, data: normalized_facts}`.

The preparer is a pure deterministic host Need:

```elixir
prepare.(snapshot, request, facts)
# => {:ok, writes, response} | {:ok, [{:remove, resource}], response}
#    | {:refused, bounded_code}
```

`snapshot` is `%{tenant: ..., resource: ..., revision: ..., fields: ...}`;
fields are a string-keyed map of normalized Authorization values, or `%{}` for
an absent resource. `request` is exactly the four-field command
`%{operation_id: id, resource: id, expected_revision: revision, payload: map}`
(the issue time is not passed), on execute and on release. The payload is the
original JSON-shaped map, not the portable Authorization encoding. A write is
`%{target: id, field: name, value: portable_value}`. Every target must equal
the requested resource; there must be 1..16 normalized, nonconflicting writes.
Bounded raw writes are normalized by Authorization: unsorted writes and
duplicate-identical writes are accepted, while conflicting values for one
field are refused. Write values and `response` must already be Authorization
portable values; raw JSON maps and strings are not converted. A removal is the
only entry of its list and names the requested resource (see
[Resources and removal](#resources-and-removal)). Domain exceptions, invalid
returns and oversized values become bounded refusals; exception text is not
returned. Callbacks run outside Store transactions and must not perform I/O or
effects.

The gate receives the exact one-action decoded PatternStep check frame used by
the RunEngine gate and `%{proposer: actor, effect_class: class, tenant: tenant}`.
The frame's action id is `operation_id`, kind is `local_work`, schema id/version
come from the checked Port, and payload is unchanged. This is only a check
frame: it starts no Run and invokes no local-work callback.

`execute/3` takes an exact plain atom-keyed request
`%{operation_id: id, resource: id, expected_revision: revision, payload: map,
issued_at_ms: unix_ms}`. `issued_at_ms` (0..2^63-1) is the trusted issue time
of the operation ID (Issuing Need). JSON payloads admit UTF-8 text, bounded
integers, booleans, null, lists and string-keyed objects; floats, structs and
runtime terms are refused. The host must reject duplicate JSON object keys
before conversion to an Elixir map. Schema-approved object keys use
Authorization's portable field-name bound of 0..4,096 UTF-8 bytes; the
separate resource write-field bound is 1..128 bytes. JSON payload content never
overrides host context. Portable facts, writes and responses reject duplicate
record-field names through Authorization. Schema/representation preflight,
caller context and read scopes are validated before reading command history.
Result scope is exactly `%{tenant: tenant, actor: actor}`. Resource scope is
exactly `%{tenant: tenant, actor: actor, resources: readable_ids}`
(1..64 ids); it must list the requested resource. Scope mismatch returns
`:not_found` without disclosing a receipt.

## Identity, replay and approval

Each tenant has one versioned, collision-free stream. Canonical request bytes
bind tenant, actor, operation id, descriptor identity, resource, expected
revision, normalized payload, immutable portable facts and, for a version 2
identity, its issue time. Their SHA-256 is retained. Gate verdict, policy,
authority, clock and approver are current dynamic inputs, not identity. A
retained equal request returns the first result even if today's gate or
policy verdict changed; the current context must still validate. Reuse of the
same `{tenant, actor, operation_id}` for different request bytes (another
issue time included), descriptor or resource returns `{:conflict, :identity}`
before new gate or prepare work.

Authorization decides directly from the checked proposal and trusted current
context. DENY and stale/domain outcomes are retained without mutation or
outbox. ALLOW applies exactly the normalized permitted writes. ASK supports
only `:once`; its exact request and decision are retained without mutation.
Each operation opens its own Approval request line. The Approval request event
is regenerated from that exact ASK decision during replay; release transitions
must retain the same action, policy identity, escrow and requirement. Replay
also rejects foreign release events and previously consumed
`{verifier, evidence_id}` keys.

Release reads the pending entry, checks current descriptor/facts/schema/gate
and resource revision, re-prepares, and requires exact write/response binding
before calling `Approval.release/4` with current policy and authority. A
permanently stale resource becomes a terminal stale result without consuming
evidence. Successful consumption, release event, exact mutation, terminal
result and optional outbox item are one append. Failed release attempts leave
the pending record and consumed-key state unchanged. A `release/4` retry of a
terminal receipt compares descriptor and facts with the receipt (kept in the
checkpoint) and returns `{:release_refused, :binding_mismatch}` on a change.

The release argument is a host-vouched envelope:

```elixir
%{purpose: :command, tenant: tenant, evidence: approval_evidence}
```

The evidence is the existing Approval evidence map with the exact fields
`verifier`, `evidence_id`, `reviewer`, `request`, `decision`, `scope`,
`issued_at`, and `expiry`; only `scope: :once` is accepted. This Elixir map is
not authentication. The host MUST verify purpose, tenant, command owner/key and
reviewer provenance before passing it, and MUST keep command verifier IDs
separate from Run verifier IDs. Run-purpose, wrong-tenant and non-once
evidence are refused even when textual owner fields happen to match. The
versioned opaque command owner is not proof that all Run IDs are disjoint.
The host must provide evidence only after authenticated provenance is checked
by a command-dedicated verifier; this verifier and its trust material are host
Needs, not supplied or simulated by this Piece.

The host supplies fresh revocation keys on each release. This Piece has no
revocation service and cannot make a stale host feed fresh. Pending Approval
and consumed command evidence survive Store restart through the checkpoint and
the rows after it; no process-local revocation feed is persisted.

## Trusted time: window, skew and watermark

The first version 2 row of a stream records the descriptor's `window_ms` and
`max_skew_ms`. A later `execute/3`, `release/4` or `maintain/3` whose
descriptor has other values is refused before any effect:
`{:refused, :window_changed}`, `{:release_refused, :window_changed}` or
`{:error, :window_changed}`. Changing them needs a new stream.

Each version 2 row records the stream watermark `W`, the highest effective time
that the stream accepted, in the same append as its command. For each call:

- `now < W - max_skew_ms` is `{:refused, :clock_behind}`,
  `{:release_refused, :clock_behind}` or `{:error, :clock_behind}`, before any
  effect;
- `E = max(now, W)` is the effective time of every check below and the `now`
  given to `workflow/approval`, so the Approval clock never moves back;
- a retained identity returns its first result on the matching canonical
  request and `{:conflict, :identity}` otherwise;
- a new identity with `issued_at_ms > E + max_skew_ms` is
  `{:refused, :issued_in_future}`; with `issued_at_ms <= E - window_ms` it is
  `{:refused, :expired}`. Neither writes a row.

A terminal version 2 receipt can be evicted once `issued_at_ms <= W -
window_ms` and its outbox item, if any, no longer blocks eviction: it reads
acknowledged with the receipt's key and nonce, or it is absent at or below
`low_water` (confirmed retention removed it). An absent item above `low_water`
proves nothing. A pending ASK is never evicted. A retry returns the first
result until its receipt is evicted, never a second execution. After eviction,
`execute/3` with the original issue time is `{:refused, :expired}`,
`release/4` (which has no issue time) is `:not_found` and `result/3` is
`{:unknown, :not_observed}`, as for an identity never seen. A host reconciles
an unknown outcome within `window_ms` of its issue. A pending ASK, of either
version, stays releasable at any later time with fresh evidence; its release
appends a row and advances `W`.

## Resources and removal

There is no lifetime count of resources; a resource keeps the 64-field and
65,536-byte bounds. A version 2 identity removes its requested resource when
the preparer returns `{:ok, [{:remove, resource}], response}`. CheckedCommand
authorizes it as the exact reserved write
`%{target: resource, field: "$checked_command.remove", value: true}` under the
host's removal policy; an ordinary write to `"$checked_command.remove"` by a
version 2 identity is a domain failure (`{:refused, :domain_failure}`). A
pending ASK of version 1 origin can still release an ordinary write to that
field; replay applies it as a field write, never as a removal.

The stream keeps one number `L`, the sequence of its newest removal row (0
before any removal); no tombstone is kept per removed ID. An absent resource
reads as revision `L` with empty fields:
`{:ok, %{tenant: t, resource: r, revision: L, fields: %{}}}`, and a create is
accepted only at `expected_revision == L`. A create gives revision `L + 1` and
each write adds one. Every revision is at most the sequence of the row that
wrote it, so a later incarnation never reuses one, and a removal makes every
create prepared before it stale, also for other resource IDs. A stream with no
removal behaves as before. A committed removal returns
`{:completed, %{revision: L, response: response}}` with the new `L`, and its
outbox item is the removal notification

```json
{"type": "checked_command_removal", "version": 1, "tenant": "...",
 "actor": "...", "operation_id": "...", "resource": "...", "revision": L}
```

A write keeps the write notification, unchanged:
`{"type": "checked_command", "version": 1, "tenant", "actor", "operation_id",
"resource", "revision"}` with the new revision.

## Checkpoints, maintenance and recovery

The Piece writes its own checkpoint of the projection through the Store's
`put_checkpoint` (fold version 2; stock `Elzoo.Checkpoint` is not used). The
checkpoint is self-contained: live resources, `L`, `W`, the stream's window
and skew, the retained receipts (a terminal receipt keeps its outcome,
issuance, descriptor, digests of its canonical request and facts, its outbox
key and nonce and its ASK requirement; a pending ASK keeps everything its
release needs) and the Approval state after retirement and prune. It has one
witness, its anchor row, and must fit the Store's `max_checkpoint_bytes`,
framing included. A put is confirmed by `{:committed, anchor}` or by
`Elzoo.DurableLog.confirm_checkpoint/2` for the attempted checkpoint.

Loading reads the newest checkpoint of fold version 2 (one call), validates
it, requires its anchor at or above `low_water` and its witness equal to the
stored anchor row, and replays only the rows after the anchor. Validation
covers the model encoding, tenant, bounds, resources and every receipt, and
the stored Approval state, which `workflow/approval` does not validate: every
entry must be the canonical entry that the Piece's own transitions produce,
with one request line per retained ASK receipt and its status and binding,
release records only on released lines with their consumed keys in order, no
consent and no revocation. A checkpoint of another kind, version or content
is never used. With no usable checkpoint, a stream whose `low_water` is 0
replays from sequence 1, and a pruned stream fails closed with
`{:unknown, :unresolved}`.

The Piece runs steps 1–4 below after a committed append once the tail since
the loaded checkpoint reaches `checkpoint_rows`, and before a transition that
needs room. Step 5, retention, runs only when the host calls
`maintain(handle, tenant, now)` (for example after acknowledging outbox items;
`Elzoo.Outbox.ack/3` does not retain). Retention deletes rows that readers
outside this Piece may still need (an event source, an audit reader, an ack
confirmation), so the host that owns those readers decides when it runs. A host
that never calls `maintain/3` keeps every row and every checkpoint, so unretained
rows and checkpoints accumulate. A cycle:

1. loads the projection from the newest checkpoint plus the tail;
2. when `now > W` and `W := now` makes at least one more receipt evictable,
   appends a maintenance marker row that records the new `W` (it changes no
   resource, result or outbox item);
3. evicts each evictable receipt at the committed `W`, retires the Approval
   lines of exactly those operations (`Approval.retire/2`) and prunes the
   Approval state at `W` (`Approval.prune/2`); a pending ASK is never retired;
4. reuses a checkpoint at the head when it already holds this projection; when
   the head's checkpoint holds another one (for example after an ack), appends
   a marker with the unchanged `W` for a new anchor (returning `:contended` if
   step 2 already appended a marker and another writer checkpointed that head);
   then validates and confirms the checkpoint;
5. (`maintain/3` only) retains through
   `min(checkpoint, first pending outbox item - 1)` when that is above
   `low_water`, with the observed `low_water` and a fresh nonce (`first_needed_original_row`
   is none because the checkpoint is self-contained). Retention deletes the
   rows, acknowledged items and checkpoints below it.

`maintain/3` returns `{:ok, %{checkpoint: sequence, low_water: low_water}}`
(`%{checkpoint: 0, low_water: 0}` on an empty stream) or `{:error, reason}`:
`:invalid_request` (handle, tenant or time), `:window_changed`, `:clock_behind`,
`:contended` (another append, checkpoint or retention won), `:capacity` (the
compacted projection exceeds the budget), `:storage` or `:unresolved`. A
failed cycle leaves the stream valid; it is retried by the next call while the
threshold remains exceeded. A pending item pins retention, so newer checkpoints
accumulate until it is acknowledged.

Before an append, the projection after the row must fit the checkpoint budget
and the Approval state must have room. Otherwise the call runs one cycle,
reloads from the Store and decides again; if the row still does not fit it
returns `{:refused, :capacity}` or `{:release_refused, :capacity}` with no
command or release row, resource change or new outbox item (a maintenance
marker may already have committed). No admission depends on a reclamation that
exists only in process memory.

Races: at the same expected head exactly one append wins, and a losing call
reloads (at most three times) and may commit a later, separately valid row (a
lost CAS returns `{:refused, :contended}` on both `execute/3` and `release/4`);
at the same checkpoint key only one insert wins; at the same expected `low_water`
only one retain wins; an append and a cycle on an earlier anchor may both
succeed. An indeterminate append is checked with the nonce/record confirmation
API. Unresolved, superseded or unavailable append status returns
`{:unknown, reason}` and never triggers automatic re-append. A committed
command keeps its result when its cycle fails. Retention deletes acknowledged
outbox rows, so a later ack confirmation can be `{:unknown, :unfenced}`: that is
not proof that the ack did not commit. Absence is not proof of abort. This
Piece never executes the remote effect and does not claim exactly-once
delivery.

The tenant-wide stream name is intentionally derivable without inspecting the
handle or calling an Assembly helper. For a tenant already validated as a
1..128-byte UTF-8/no-NUL identity, the exact versioned encoding is:

```elixir
"cc1:" <>
  Base.url_encode64(
    <<"cc", 1, byte_size(tenant)::unsigned-big-16, tenant::binary>>,
    padding: false
  )
```

The same stream holds that tenant's receipts, resource projection, Approval
events, maintenance markers and outbox items. A host that already owns the
Store can use the ordinary Outbox/Store pending and acknowledgement
boundaries; no private handle inspection or adapter wrapper is needed:

```elixir
stream =
  "cc1:" <>
    Base.url_encode64(
      <<"cc", 1, byte_size(tenant)::unsigned-big-16, tenant::binary>>,
      padding: false
    )

{:ok, items} = Elzoo.Outbox.pending(store, stream, 64)

Enum.each(items, fn item ->
  case host_effect_commit(item.idempotency_key, item.destination, item.payload) do
    :committed ->
      case Elzoo.Outbox.ack(store, item.idempotency_key, item.nonce) do
        {:committed, _revision} -> :ok
        {:conflict, _} -> reconcile_ack(item)
        {:indeterminate, _} -> reconcile_ack(item)
        {:rejected, _} -> reconcile_ack(item)
      end

    :unknown ->
      reconcile_effect(item)

    :failed ->
      leave_pending(item)
  end
end)

{:ok, _} = Elzoo.CheckedCommand.maintain(handle, tenant, trusted_now_ms)
```

`host_effect_commit/3` and reconciliation above are host-owned placeholders,
not Assembly APIs. Dispatch must use the committed idempotency key according to
the destination's contract; acknowledge only after the host's effect commit
point. An unknown effect or acknowledgement is not proof of failure and must
not be replaced with a new key. The runnable PostgreSQL example derives this
same stream and reads its pending items; it deliberately neither dispatches
nor acknowledges a remote effect.

## Bounds

Finite bounds are enforced before append: identities and resource write-field
names 1..128 UTF-8 bytes without NUL; expected resource revisions 0..2^63-2;
issue and clock times 0..2^63-1; 64 fields per resource; canonical request and
encoded resource at most 65,536 bytes each. Encoded resource size is the
deterministic Erlang term encoding of exactly `%{revision: revision, fields:
fields}` (tenant and resource identifiers are not part of that
representation); response at most 8,192 encoded bytes; record at most
1,048,576 bytes; read scopes at most 64 resource IDs. The live state is bounded
by the Store's `max_checkpoint_bytes` (at least 2,097,152), not by a count of
operations, rows or resources. Store sequences stay bounded by the signed
64-bit integer. Existing Authorization and Approval bounds also apply. Values
are refused, never truncated; only expired terminal receipts are evicted. These
finite byte bounds do not prove allocation safety against a hostile host
callback or production scalability. On a healthy sequential run the cadence
bounds the checkpoint calls and tail rows of each load, not the tenant's age;
provider work inside the Store is not claimed bounded (the Memory Store scans
its maps).

**Clock bound:** Hosts calling one tenant stream must keep their trusted
clocks within `max_skew_ms` of each other. `max_skew_ms` refuses a clock that
trails `W` by more than `max_skew_ms` (`:clock_behind`), but it cannot cap a
clock that runs ahead; an accepted ahead clock advances `W` and shortens every
caller's retention window. Safety does not rest on that bound, because once a
receipt is evicted the identity receives `{:refused, :expired}` on `execute/3`
or `{:release_refused, :clock_behind}` / `:not_found` on `release/4` instead
of re-executing as fresh.

## Needs

- **Issuing Need:** the trusted boundary that assigns an operation ID assigns
  its issue time once, stores them together, and never issues that operation
  ID again with another time. A retry repeats both.
- **Clock Need** (of `workflow/approval`): `now` is a trusted clock in Unix
  milliseconds; the Piece gives Approval `E = max(now, W)`, never an earlier
  time than a prune used.
- **Verifier Need** (of `workflow/approval`): the command verifier binds each
  evidence key permanently to one evidence record and never reissues a key or
  extends an expiry.
- **Retirement Need** (of `workflow/approval`): it holds through the Issuing
  Need. The Piece retires only the lines of evicted terminal receipts; an
  evicted identity can only come back with its original issue time, which is
  `{:refused, :expired}` before it reaches Approval. The pruned or retired
  state is stored in the checkpoint with `W` and its anchor, and only later
  rows replay onto it.
- The host authenticates tenant, actor, approver and scopes, supplies current
  authority, policy and revocations, rejects duplicate JSON keys, keeps
  descriptors immutable, acknowledges outbox items, calls `maintain/3` after
  acknowledgements only when external readers no longer require the covered
  prefix (hosts with unretained event-source readers such as the wave 4
  channel never call `maintain/3`), and reconciles unknown outcomes within
  `window_ms`.

## Migration from version 1 rows

These steps apply only between versions that share one record framing and one
tenant stream name. Since the 2026-12-10 framing change (see Changes) the
upgraded code names a different stream and does not read rows in the older
framing, so these steps do not carry such a stream forward.

Version 1 command rows (written before ELZ-418) load through the version 2
fold. The first row of an identity decides its provenance: a receipt first
written by a version 1 row has no issue time and is never evicted (the old
caps bound these to 1,024 identities per stream), also when a version 2 row
releases its ASK, and its retry is compared with its version 1 canonical bytes
whatever `issued_at_ms` the retry carries. A version 1 pending ASK stays
releasable with fresh evidence; a version 1 unacknowledged outbox item stays
pending until it is acknowledged, and retention never passes it. To move:

1. Stop every writer of the old code for the tenant streams.
2. Upgrade every Store fold that reads these streams to the kinds and versions
   above (`checked_command` versions 1 and 2, `checked_command_maintenance`
   version 1); supplying the new request and context fields alone is not
   enough.
3. Raise the Store's `max_checkpoint_bytes` to at least 2,097,152 and size it
   for the stream's maximum live resources, receipts within `window_ms` or
   pinned by unacknowledged outbox items, non-evictable version 1 receipts,
   pending ASKs, `Approval` state, next-transition room and checkpoint framing
   before enabling version 2 writers and `maintain/3`.
4. Add `now` to every context and `issued_at_ms` to every request, assigned by
   the issuing boundary (Issuing Need).

After the first version 2 row a version 1 row is refused, and the stream's
window and skew are fixed. A code-only rollback to version 1 code is possible
only before the first version 2 command or maintenance marker row is appended
and before `maintain/3` prunes original rows behind a version 2 checkpoint
(`low_water > 0`); once either happens, version 1 readers cannot decode the
version 2 rows or load from the pruned prefix.

## PostgreSQL binding example

`examples/elzoo/postgres_trigger_binding.exs` is a runnable, bounded binding
caller. From the repository root, configure `ELZOO_TEST_DATABASE_URL` to a
disposable PostgreSQL database and run:

```sh
mix run pieces/assembly/checked-command/examples/elzoo/postgres_trigger_binding.exs
```

The example creates a temporary schema, invokes the existing SQL migration
helper through the consumer-owned Repo, installs and CAS-updates a
TriggerBinding, reads it back, and calls the real
`TriggerBinding.validate_declaration/1` and `select/3`. It checks declaration
ID/tenant/source/revision mismatches and a stale expected revision without
changing the resource or outbox. A deliberately different payload tenant/source
does not replace the trusted tenant/source facts. Its local Approval evidence
is a purpose/key-bound demonstration fixture, not authenticated evidence; a
production host must supply a command-verifier-authenticated receipt. The
example drops its temporary schema on completion, never dispatches the pending
outbox notification, and creates no Run or budget.

Copied-source/provider closure includes `integration/sql` (consumer-owned Repo
and migrations; `ecto_sql`/`postgrex`), `state/event-log`, `state/outbox`,
`core/payload-schema`, `workflow/pattern-step`, `domain/authorization`,
`workflow/approval`, `domain/trigger-binding`, and `Elixir`/OTP plus Jason for
the fixed notification encoding. The consumer owns its Repo, schema lifecycle,
database permissions, PostgreSQL durability settings, backups and operational
reconciliation. Local tests use a disposable PostgreSQL database and never
substitute Memory for those SQL checks.

## Evidence

With the SQL test helper available, the CheckedCommand test files
(`test/elzoo/checked_command_test.exs`,
`test/elzoo/checked_command_ten_thousand_ops_test.exs`,
`test/elzoo/checked_command_approval_checkpoint_test.exs`, and
`test/elzoo/checked_command_pending_approval_postgres_test.exs`, sharing
`test/support/checked_command_test_helper.exs`, alongside
`test/elzoo/checked_command_hardening_test.exs`) run 94 finite Piece tests
(89 across the four split files, including 39 against real PostgreSQL, plus 5
hardening tests, including 2 against real PostgreSQL). The scenarios cover public `stream/1`,
`decode_stream/1`, `fold/0..1`, and `limits/0..1` helpers (canonical round-trip,
malformed/non-canonical stream rejection, and Memory/PostgreSQL Store
construction), message duplicate refusal,
identity and revision races, ASK key bounds and self-approval refusal, Store
response-loss and paused-transaction boundaries, 10,000 operations with
expiring receipts and a bounded load, compaction of a checkpoint of 65,536 ASK
lines before the next ASK, a full 65,535-pending-ASK queue leaving release room,
a cut before a checkpoint, 1,000 resources and removal staleness, retries,
eviction and the skew boundary, a pending ASK through retention, pinned and
acknowledged outbox items, window changes, append/checkpoint/retention races,
the concurrent `maintain/3` vs automatic checkpoint barrier, the live-state
budget, time freeing room, checkpoint retention, rejected checkpoints (another
version, a tampered model or Approval state, a wrong witness), a version 1
stream migration (including max-size legacy retries and v1-released ASKs), and
cold-BEAM PostgreSQL recovery of a pruned Approval checkpoint without preloading
`Elzoo.Approval`. The copied dependency closure includes
`integration/sql` and its helper at
`test/support/durable_log_postgres_test_helper.exs`; the CheckedCommand tests
load that helper and run all 39 tagged PostgreSQL cases of the four split files against the disposable
consumer database. The per-ID consumer runs the CheckedCommand tests, not the
dependency Piece's own tests. The selected Piece gate is still a selected
check, not the full repository check. Tests and local PostgreSQL observations
are finite evidence, not proofs of production durability, host identity,
external effects or universally exactly-once behavior.

## Changes

- **2026-12-25 (non-breaking, test organization):** Split `test/elzoo/checked_command_test.exs` into four balanced test files sharing one support helper so each test file runs in a balanced time budget in its own VM without changing the library, Contract, or any test case. A manual copy replaces `test/elzoo/checked_command_test.exs` with the new version, because the old file defines the same helper module and tests again, and adds:
  - `test/support/checked_command_test_helper.exs`
  - `test/elzoo/checked_command_ten_thousand_ops_test.exs`
  - `test/elzoo/checked_command_approval_checkpoint_test.exs`
  - `test/elzoo/checked_command_pending_approval_postgres_test.exs`

- **2026-12-10 (additive):** Eliminated multi-page read livelock under concurrent writes, batched outbox ack verification during maintenance, and added optional per-resource stream sharding:
  - `Projection.load/2..3` accepts monotonic `page_head.revision >= head.revision` with `page_head.low_water < from` across pages instead of failing with `:changed` on every concurrent append.
  - `maintain/3..4` and automatic compaction batch outbox ack lookups in chunks of 500 via `Elzoo.DurableLog.Store.read(store, :read_acks, [keys])` when supported by the Store (falling back to `:read_ack` on Stores without `read_acks/2`) and fetch `:head` at most once lazily for absent items above `projection.low_water`.
  - Descriptor accepts optional `stream_scope: :tenant | :resource` (default `:tenant`). Under `stream_scope: :resource`, streams are sharded per `{tenant, resource}` (`stream/2`, `"cc2:" <> sha256`), approval owners bind cryptographically to the `"cc2:"` stream (`{:checked_command_owner, 2, stream, tenant, actor, operation_id}`) so one-time approval evidence cannot cross resource shards, `execute/3` and `resource/3` route automatically, and `result/4`, `release/5`, and `maintain/4` take `resource_id`; mismatched arities fail closed.

- **2026-12-10 (breaking):** Replaced `:erlang.term_to_binary` / `:erlang.binary_to_term` across records, canonical requests, mutation bindings, checkpoints, approval owner digests, resource/response bounds, and tenant stream names with canonical OTP-invariant `EZC1` binary framing (including compact byte-list tag `<<11>>` for non-empty `0..255` integer lists, rejecting non-canonical tag `<<8>>` byte lists and empty `<<11, 0>>`) and deterministic length-prefixed stream framing (`"cc1:" <> Base.url_encode64(<<"cc", 1, byte_size(tenant)::unsigned-big-16, tenant::binary>>, padding: false)`). Rejects raw ETF (`131`), non-canonical varints/integers, unknown atoms, unsorted/duplicate map keys, nesting depth above 64, and trailing bytes. **To move:** there is no in-place move, and this Piece provides no migration. The tenant stream name itself changed, so after the upgrade `stream/1` names a new, empty stream for every tenant and nothing refuses. The old stream is not read: its resources, receipts, Approval state and outbox items are not carried over. A deployment that has issued no operation or evidence identity yet is unaffected. Any other deployment upgrades only when both conditions below hold for every tenant; otherwise it stays on the old copy (breaking proposal #1608).
  - Nothing is left to carry forward. Check this under the old copy after its writers have stopped; there is no listing call, so the host works from its own records of resource and operation identities. `resource/3` shows no resource that is still needed. `result/3` shows no pending ASK, and every outcome the host holds as unknown is reconciled. `Elzoo.Outbox.pending/3` on the old stream returns no item.
  - After the upgrade the host refuses for good every `operation_id` and every approval evidence issued before the cutover; new work gets new identities. Waiting out the retry window is not a substitute, because the new stream may be configured with a longer one.

- ELZ-418: no lifetime cap for a tenant. Breaking:
  - `execute/3` requires `now` in the context and `issued_at_ms` in the request;
    the issue time is part of a version 2 identity. New refusals
    `:window_changed`, `:clock_behind`, `:issued_in_future` and `:expired`
    (`release/4` also `:window_changed` and `:clock_behind`).
  - New command rows are `checked_command` schema version 2, and a new row kind
    `checked_command_maintenance` (version 1) shares the tenant stream; every
    Store fold must admit both (see [Migration](#migration-from-version-1-rows)).
  - `new/2` refuses a Store whose `max_checkpoint_bytes` is below 2,097,152.
  - The caps of 1,024 operations, 4,096 records and 64 resources are gone; the
    live state is bounded by the checkpoint budget, and an append that does not
    fit is `:capacity` after one maintenance cycle.
  - Terminal version 2 receipts are evicted `window_ms` after their issue time
    (default one day); afterwards a retry is `{:refused, :expired}`,
    `release/4` is `:not_found` and `result/3` is `{:unknown, :not_observed}`.
  - A preparer may remove a resource; an absent resource reads as revision `L`
    (0 until the first removal), an ordinary write to
    `"$checked_command.remove"` by a version 2 identity is refused, and a
    removal emits the `checked_command_removal` notification.
  - Recovery uses this Piece's checkpoints and accepts a pruned prefix behind a
    valid checkpoint; `maintain/3` is new and is the only path that retains
    rows and old checkpoints (automatic cycles compact and checkpoint only).
  - `result/3` and `resource/3` on a Store read failure now return
    `{:unknown, :storage}` (where earlier code returned
    `{:unknown, :unresolved}`).
  To move: follow [Migration](#migration-from-version-1-rows). The preparer
  still receives the four-field request; the stream name, outbox item key and
  write notification are unchanged.
