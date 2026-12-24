# workflow/run-resource

One Run's live resource, with a serialized owner, one active use, a bounded
FIFO, a deadline, retained usage and one immutable cleanup intent. Run identity
and outcome are opaque. No real provider or Run engine is supplied.

## Host boundary and use

The supported public interface is `Elzoo.RunResource.start_link/1`, `command/2`
and `read/2`; GenServer callbacks are implementation plumbing, not alternate
admission interfaces. Start with exactly `%{lease: lease, held: held,
clock: clock, resource: resource}`. The existing Lease claim must exclusively
own this resource's stream, separate from the Run log. Configure its Store with:

```elixir
%{initial: nil, versions: [1], destinations: [],
  kinds: Map.merge(%{"run_resource_state" => :state_bearing}, Elzoo.Lease.kinds()),
  reduce: fn _, _, _, payload -> payload end}
```

`resource` has `run_id`, `name`, `deadline_ms`, `rate_per_minute`, required
nonnegative `max_waiting`, `budget` and `close_intent`; only `pause_policy`
may be omitted (default `:stay`, alternative `:close`). These settings are
lifetime-static and recovery requires exact equality. Names are nonempty
UTF-8 text, compared exactly. Deadlines and command times are nonnegative
signed-bigint Unix milliseconds. Rate is a positive integer. Budget is exactly
`%{budget_id: text, unit: text, cost_ref: text, generation: {text, positive_integer}}`,
identifying the host's already admitted reservation, not a new reservation.

An intent is exactly `%{identity: five_texts, arguments: canonical_binary,
binding: stable_text_reference, binding_digest: digest32, deadline_ms: ms}`.
Identity bounds and the 65,536-byte argument limit follow EffectIntent.
Open, use and cleanup identities are distinct and cannot be rebound. Cleanup
targets the stable open/resource reference, never a volatile handle, and its
deadline must extend beyond the resource deadline. Expired cleanup remains
pending in closing; no replacement identity is invented.

`command(pid, %{id: text, at_ms: ms, body: body})` accepts only:

- `{:action, action_map, trusted_context, intent}` for `resource_open`,
  `resource_use`, `resource_close` (close uses nil and the recorded cleanup).
  PatternStep validates a one-action request; action ID equals command ID.
  Schema `elzoo.run-resource.action` v1 payload is exactly string-keyed
  `run_id`, `resource_name`, `data`. Context is exactly `%{run_id: text,
  scope: :owner | :nested, resource_names: [text]}`. Run equality is required;
  nested use also requires the exact outer-supplied name. Payload grants do
  not supply authority, nor can a child Run borrow the owning Run's resource.
- `{:input, checked_run_ended}`: schema `elzoo.run-resource.run-ended` v1,
  exactly string-keyed `run_id`, `outcome`, matching Run and command time.
- `:pause`, `:continue`, `:tick`: trusted lifecycle controls, not new pattern kinds.
- `{:dispatch, identity, effect_owner}`: renew, recheck current dispatchability,
  record the decision, then call unchanged `EffectIntent.advance(owner, :dispatch)`.
  The host supplies the exact descriptor's owner and its startup activation;
  no command calls rearm. PID is excluded from durable command identity.
- `{:observed, identity, observation}`: authenticated host evidence, completed
  data, failed with `:not_dispatched | :dispatched | :unknown`, or unknown data.
  Completed open data is `%{opened_at_ms: ms}`; close additionally requires
  `closed_at_ms`, with `0 <= opened <= closed <= command time` and agreement
  with recorded opening time. Use results are portable JSON-domain data.
- `{:event, event_id, data}`: provider events retain their ID on redelivery.

Results distinguish `{:ok, %{seq: seq, disposition: :accepted | :queued |
:applied | :late}}`, `{:refused, reason}`, `{:error, reason}` and
`{:unknown, %{command_id: id}}` (`id` is nil for a command that is not a map).
Acceptance/dispatch is not provider completion.
Exact committed repeats return their original receipt; changed contents/time
under a tagged action/event/observation/dispatch/control key are `:id_conflict`.
Pre-admission refusals are not committed. A post-decision read-only refusal
is retained; a new host-granted owner may use the original cleanup descriptor
under a new dispatch command. Unknown reservations never authorize resend.
Caller timeout is unknown, not cancellation.

`read(pid, after_seq)` returns `{:ok, %{state: view, entries: entries}}`.
View fields: phase, paused, run_ended, active_action_id, waiting_action_ids,
opened_at_ms, observed_through_ms, closed_at_ms, accrued_ms, final_actual.
Entries after the Store cursor skip lease records and expose seq, tagged
command_id, receipt, effects, inputs, budget_command. Historical descriptors
are suppressed when obsolete (sent, resolved, or of a phase that has ended). A
pause does not make an admitted open or the active use obsolete: its
descriptor stays in its entry while the dispatch is `{:refused, :paused}`.
**Read is not a dispatch permit**. Inputs are
neutral v1 PatternStep maps; decode before accept. Resource identity stays in
the result payload (`run_id`, `resource_name`, `reason`, `data`, plus event_id
for events). Lifecycle event IDs derive from stream/sequence/input index.

## Lifetime, recovery and accounting

Lease renewal occurs at startup (except for a recovered closed resource),
before commands and after dispatch returns, and halfway through the initial
TTL. A renewal or deadline timer commits only
due expiry: no tick record, no receipt and no usage update, so an idle owner
adds no state record. Closed is terminal and write-free: the owner stops
renewing and arms no timer, and a new command is answered from the state with
no renewal and no write. Pre-admission refusals still apply (a new action,
close included, is `{:refused, :closed}`); controls and Run end are
`:applied`, dispatch, observation and event are `:late`, and the receipt's seq
names the last record. The same answer goes to a command whose own clock
sample expires a never-opened resource, after the expiry record. Such an
answer is not retained, so a reused ID with changed contents is not
`:id_conflict` there. Microsecond lease stamps yield TTL in
milliseconds; each returned fence replaces the previous one. Revision fencing
alone does not detect lease expiry. Delegated-clock sampling commits expiry
before new admission/dispatch even when timer delivery or command time is old;
the deadline of an intent is compared with the same sample at admission and at
dispatch.
Timers use ordinary Process.send_after; no clock, delivery-latency or mailbox
bound is claimed. Byte-identical receipt replay does not renew or dispatch.

Unknown/possibly-sent open reports lost and enters closing, never reopens.
Unknown/possibly-sent use retains its occupied slot until authoritative
completion or cleanup; later evidence does not settle its action twice.
An intent's status (open, use and cleanup alike) records whether it was
possibly sent: reserved for dispatch, or reported failed-dispatched,
failed-unknown or unknown, even before a dispatch. Such an intent is never dispatched; authoritative
not-dispatched evidence resolves it. One transition step owns the active slot
and the FIFO: a use settled while queued leaves the FIFO in the same
transition, the active use frees its slot when its intent resolves
(completion or not-dispatched), entering closing empties the FIFO (each queued
use is settled first) and keeps the active use, entering closed frees both and
makes every intent not yet sent obsolete, and only an unsettled use starts.
Internal records (initialize, recovery, expiry) pass through the same step.
Stay pauses admission/dequeue, not active work or time. Close, Run end,
close-on-pause and deadline stop admission and share one cleanup descriptor.
Queued uses are refused (expired at deadline); confirmed close settles open
ordinary actions as resource_lost and open close actions as completed.
Already settled outcomes remain unchanged. Whether the open was possibly
sent, not the phase, decides every close. Closure (close, Run end,
close-on-pause, deadline or recovery) of a resource whose open was never
possibly sent releases without provider work: it closes at once, emits no
cleanup, settles an open action as refused (expired at the deadline;
resource_lost on recovery, which also reports lost), marks every unsent intent
obsolete and emits release. Authoritative not-dispatched evidence for the open
while it is opening or closing releases the same way and makes an emitted
cleanup obsolete. Continue cannot resurrect closed/lost resources.

Version-2 Jason JSON records contain a state patch and the delivery entry
(sequence, tagged command ID, receipt, effects, inputs, budget command) in one
fenced Lease write before acknowledgement. A caller's normalized command and
its receipt are a member of the patch's receipts; an internal record
(initialize, recovery, expiry) carries its entry only, with no stored command.
The first patch is the complete state; each later patch holds the changed
top-level fields and only the changed members of actions, intents and
receipts, so record size follows the change, not the history. Version-1 records (complete state) stay readable in
any mix with version 2; their internal and timer receipts are dropped on
recovery.
Objects have string keys, tags are strings, tuple fields are arrays, argument
and digest bytes are base64. No lease handle, function, PID, provider context or opaque
checked tuple is persisted. Recovery validates Store replay and reconstructs
PatternStep trackers through decode/open/accept. Admitted open resources
report lost once and retain original cleanup, never replay open/use. Unknown
writes stop the temporary owner for Store/Lease confirmation and deliberate recovery.
Recovery folds the patches in order and validates each record's changed
members and the whole-state rules. A version-2 state is refused when its FIFO
holds a settled use, its active slot holds a resolved use, an unpaused open
resource has a free slot and a queued use, or an action and its intent do not
name each other; a record is refused when it changes an existing action other
than its outcome, or an existing intent other than its status (no writer does
either). The recovery record of an opening, open or closing resource first
applies the possibly-sent rule to every applied observation receipt, the same function
that an observation runs, and persists the result; a version-1 state, whose
code did not record that fact in the status, gets it there, and for a
version-2 state (or one with no receipts) nothing changes. A not-dispatched
report resolves an intent only when no dispatch of it was reserved later in
the stream; an unknown or failed report only raises a ready intent.
No checkpoint, retention, subscription or ownership-transfer API. Caller
receipts, actions and history grow with host commands until existing Store
capacity refuses them, fail closed. Until closure, renewal adds one small
Lease record per half TTL; after closure the stream does not grow. Recovery
reads every row once; it validates a version-2 record by what it changed and
a version-1 record by its complete state.

Provisional usage includes pause and empty-budget time. Confirmed close freezes
the authenticated physical lifetime, excluding observation lag. Round total
milliseconds once: `div(total_ms + 59_999, 60_000) * rate_per_minute`.
Emit one original-generation settle (including late overage), or release for
known zero duration. Unknown lifetime is never released as zero. The host
retains/applies pure Budget state, never restarts Budget.Owner to reset spend.

## Grounding, operations and limits

`mix test pieces/workflow/run-resource/test` runs eleven named groups:
serial_use_and_bounded_wait, same_run_typed_name_grant,
open_unknown_never_reopens, run_end_close_and_late_event,
orphan_cleanup_requires_host_grant, pause_stay_close_and_deadline,
paused_live_intent_stays_readable, paused_usage_survives_empty_budget,
unsent_open_close_releases, settled_queued_use_frees_fifo,
idle_timer_keeps_records_bounded, and seven further cases:
read_fences_ownership_and_expiry,
transient_unavailable_preserves_owner_within_ttl_and_entries_remain_ascending,
post_renew_unavailable_on_expire_first_preserves_revision,
deadline_unavailable_retries_with_backoff_without_spawning_renew_chains,
post_dispatch_unavailable_returns_unknown_and_stops_owner,
unknown_reply_keeps_any_command_shape and the refusal of structs and improper
lists (R11-6). One controllable test provider uses the
existing Binding/Adapter and StoreHost activation boundaries. Memory recovery,
host crash/replay consumption, physical-fence simulation and accounting edges
are finite tests, **not production durability or universal proofs**. The small
checked close example is exercised in the deadline group. Temporarily removing
the nested grant check makes the named grant test fail; the mutation is not shipped.

Upstream grounding: Elixir/OTP mailbox serialization, call and
timer semantics; Jason JSON encoding/decoding; unchanged Lease, Store,
EffectIntent, PatternStep and Budget contracts. Backpressure's zero-waiting
in-flight counter does not implement this resource's FIFO lifetime policy.
No new Cure law, type-checker or monitored production claim is made.

- Telemetry **planned**: no telemetry events, metrics or traces emitted;
  durable business inputs/receipts are exposed through read, not monitoring.
- Config **supported**, lifetime-static settings above; no hot updates.
- Control **supported**, only the authorized commands above, serialized and
  durably receipted; no cancel/drain/transfer or implicit retry authority.

Host Needs remain explicit: authenticated caller context and outer typed grants;
current exact-action authorization/approval; canonical arguments and exact
binding/digest/owner resolution; Run-wide action uniqueness; authenticated
provider timestamps/results; retained pure Budget state and generation;
recorded-clock domain; exclusive current resource-stream claim; reconciliation
and **physical fencing of delayed old provider work** before confirming close.
A lease map, handle, read entry or dispatch acknowledgement proves none of these.
The host durably consumes each (resource stream, sequence, input index) once
with destination updates/cursor, or destination deduplication before cursor;
it repeats the same observation after lost acknowledgement and applies Budget
commands at positive host time without rewriting input timestamps.

No authentication engine, RC-50 implementation, real provider, cross-node
clock guarantee, disk/fsync/replication guarantee or total mailbox bound.
Apache-2.0 application-owned source bundle; see [consuming](../../../docs/consuming.md).

## Changes

- ELZ-484: a close of an unsent open releases, a settled queued use frees the
  FIFO, and idle timers write nothing (issues #1116, #1117, #1118). Breaking:
  - A close, Run end, close-on-pause, deadline or recovery while the open is
    admitted but not yet sent now closes at once with `release` and no cleanup
    effect, and settles the open as `refused` (`expired` at the deadline,
    `resource_lost` on recovery). A later dispatch of that open is `:late`, not
    `{:refused, :closing}`. Authoritative `failed :not_dispatched` for the open
    while closing now closes and releases instead of staying in closing.
  - A failed-dispatched, failed-unknown or unknown report on an intent that
    was never reserved (open, use or cleanup) marks it possibly sent, and a
    not-dispatched report resolves it: a later dispatch is `:late`; an open so
    reported closes through cleanup, never with a zero release.
  - A use settled while queued leaves `waiting_action_ids` at once and is
    never made active.
  - Renewal and deadline timers no longer add `{:control, ["timer", n]}`
    entries or advance `observed_through_ms`; a host `:tick` still does.
  - A closed resource writes nothing more: it stops renewing its lease, a new
    `resource_close` action is `{:refused, :closed}` (was accepted and settled
    `completed`), a Run end no longer sets `run_ended` once closed, a provider
    event is `:late`, and other commands answer from the state without a
    receipt. Hosts settle a refused close themselves (`assembly/run-engine`
    already does).
  - New state records are payload version 2 (a state patch) inside the same
    Store record kind and version (`run_resource_state`, 1); code before this
    change cannot recover a stream that holds them.
  To move: no host configuration changes. Hosts that counted timer entries or
  relied on the closing phase for an unsent open read the release instead.
  Stored version-1 streams need no migration step: recovery reads them, drops
  their unretryable receipts, heals a FIFO that kept a settled use and derives
  each intent's possibly-sent status from its applied observation receipts
  (so an open reported unknown before its dispatch keeps its cleanup); the
  next write is version 2. Do not roll back to earlier code after a version-2
  record is written.
- **2026-12-24 (breaking):** `read/2` no longer hides the descriptor of an
  admitted open or of the active use while the resource is paused with
  `pause_policy: :stay`. Before, a read during the pause gave that entry with
  `effects: []`, and `:continue` wrote no entry that held the descriptor
  again, so a host that follows the entries by cursor and read during the
  pause never saw it: the use kept its slot, or the open stayed in `opening`,
  until the deadline. **What breaks:** an entry read during a pause can now
  hold a descriptor whose dispatch is `{:refused, :paused}`. **How to move:**
  treat `{:refused, :paused}` as "not yet" and dispatch again after
  `:continue` (`assembly/run-engine` already takes that refusal as not yet).
  Dispatch rules, stored records and every other suppression (sent, resolved,
  closing, closed, lost) are unchanged.
- **2026-12-14 (breaking):** `Elzoo.RunResource.json?/1` now rejects structs
  (including empty `Enumerable` structs such as `MapSet.new()` and empty ranges)
  and improper lists in command payloads instead of accepting empty `Enumerable`
  structs on closed resources or raising `Protocol.UndefinedError` in
  `Jason.encode!/1` on open/closing resources (which crashed the owner and forced
  `:lost` recovery). **What breaks:** commands passing a struct or improper list
  in JSON-domain fields (`{:event, ...}`, `{:observed, ...}`, `action["payload"]["data"]`,
  or `{:input, ...}`) now return `{:refused, :invalid_input}`. **How to move:**
  convert structs/improper lists to plain string-keyed maps and proper lists before
  calling `command/2`.
- **2026-12-10 (breaking):** `read/2` now checks live lease ownership and exact
  stream revision (`Lease.status/2` while open, head revision match when closed)
  and stops the stale owner with `{:error, :ownership_lost}` if fenced or expired;
  transient `:unavailable` store errors during commands or `:renew`/`:deadline`
  timers within the remaining lease TTL no longer kill the owner process (timers
  reschedule with bounded backoff); and committed entries are stored in O(1)
  newest-first prepend order internally while `read/2` returns matching entries in
  ascending sequence order. **What breaks:** callers reading from a fenced or
  lease-expired owner now receive `{:error, :ownership_lost}` instead of stale
  state, and callers inspecting internal GenServer state directly will observe
  newest-first `entries`. **How to move:** handle `{:error, :ownership_lost}` on
  `read/2` by re-acquiring/restarting the owner and read entries only through
  `read/2`.
