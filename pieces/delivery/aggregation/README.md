# delivery/aggregation

Bounded correlated join over declared branch delivery results. One join
declares the expected branch identities; each `core/envelope` DeliveryResult is
attributed to exactly one declared branch through a configured field path —
never by arrival order or position — and the pure `decision/2` transition
reports `pending`, `all`, `partial`, `failed` or `expired`.

## Use and Contract

```elixir
{:ok, join} =
  Elzoo.Aggregation.new(["charge", "receipt"],
    branch_key: {:field, ["correlation_id"]},
    deadline_unix_ms: 30_000,
    max_result_bytes: 16_384,
    max_branches: 8,
    now: fn -> System.os_time(:millisecond) end
  )

{:ok, join} = Elzoo.Aggregation.accept(join, result_map)
{:ok, %{ "charge" => %{status: :fulfilled}, "receipt" => %{status: :pending} }} =
  Elzoo.Aggregation.status(join)

{join, %{decision: :pending, branches: _}} = Elzoo.Aggregation.decision(join, now_ms)
```

`new(declared, config)` requires a nonempty proper list of unique identities
bounded by `max_branches`; duplicates, oversized or malformed declarations
return `{:error, :invalid_declaration}`. Every declared identity's encoded
term (`:erlang.term_to_binary/1`) must also fit `max_result_bytes`, including
structured value-carried identities; equality at the bound is accepted.
This enforces the published count × per-branch bound on retained identities.
`config` is a keyword list:

- `:branch_key` — required `{:field, path}`. `path` is exactly
  `["correlation_id"]` or `["attempt_id"]`, or `["value", key, ...]`
  descending string map keys inside the result's `value`. Identity is read
  from the validated result, never positionally.
- `:deadline_unix_ms` — optional nonnegative integer or `:unbounded`
  (default `:unbounded`).
- `:max_result_bytes` — required positive integer bound on the encoded
  incoming result term (`:erlang.term_to_binary/1`).
- `:max_branches` — required positive integer cap on `declared`.
- `:now` — optional 0-arity clock port returning unix milliseconds
  (default `System.os_time(:millisecond)`). No environment reads.

`accept(join, result)` validates through `Elzoo.Envelope.validate_result/1`.
Malformed input is `{:error, :invalid_result}` and never partially merges.
A missing configured carrier is `{:error, :invalid_branch_key}`, an
undeclared identity `{:error, :unknown_branch}`, an encoded result over the
bound `{:error, :too_large}` — all without mutation. A non-integer, negative
or raising clock reading is `{:error, :invalid_clock}`.

`mark_lost(join, branch_id, kind)` records a first-class loss
(`:timed_out`, `:killed`, `:unavailable`) — not a synthetic Envelope result.
Other kinds are `{:error, :invalid_loss_kind}`. Because losses carry no
payload, they are not held to the deadline: a loss recorded at or after
`deadline_unix_ms` still settles an unsettled branch, while after closure
they are recorded `late` like results.

Branch records carry `status`, retained redacted result metadata
(`outcome`, `dispatch`, `error_class`, `value_schema_id`,
`value_schema_version`, `value_digest`), `loss` kind, `duplicate_count`,
`conflicted`, `late_count`, `first_seen_unix_ms` and `decided_unix_ms`.
`status/1` and `decision/2` expose the same records minus the internal
`value_digest`. Accepted results are stored **redacted**: the payload is
replaced by a SHA-256 digest used only for duplicate comparison, so join
state, `inspect` output and caller persistence never hold branch data.

## Transition rules

- First accepted input settles a branch: `completed`→`fulfilled`,
  `rejected`/`failed`→`failed`, `timed_out`→`timed_out`,
  `unknown`→`unavailable`. Loss kinds map to their own statuses.
- A result at or after `deadline_unix_ms`, or any input after the join
  closes, is recorded `late` immediately inside `accept/2` — never an error,
  never merged. `:pending` branches that see only late input become `:late`.
- Later on-time inputs for a settled branch are `duplicate` records
  (`duplicate_count`); the first accepted result stands. A differing
  outcome/value digest marks the branch `conflicted` (sticky, terminal
  non-fulfilled); consistent duplicates — including a result agreeing with
  a recorded loss kind — only increment the count.
- `decision(join, now)` is pure over the caller-read `now`:
  `:pending` while any branch is unsettled before the deadline;
  `:expired` at or after the deadline with branches still unsettled —
  `:pending` branches become `:missing` (no evidence ever arrived) and
  `:late` branches `:timed_out`, then the join closes; `:all` when every
  branch is `fulfilled`; `:partial` with at least one `fulfilled` and one
  terminal non-fulfilled; `:failed` with no `fulfilled` and at least one
  terminal. A closed join returns its stored outcome; `:pending` is never
  stored. The decision depends on branch identity and status, never on
  arrival order.
- Undeclared identities are refused rather than stored, keeping state
  bounded by the declared set; per-branch size is bounded by
  `max_result_bytes`.

`decision/2` is pure. `accept/2` and `mark_lost/3` are clock-reading wrappers;
their behavior depends on the injected `now` port. The join data is a plain
map the caller may serialize and persist. The clock is an executable Need,
not portable persistence data: a closure over an Agent retains that process
identity, and encoding it does not restore the Agent. Persist
`Map.delete(join, :now)`, then bind a fresh consumer-owned clock with
`Map.put(restored_data, :now, fresh_now)` before calling the join API. Tests
stop the original Agent before restoring and exercise both acceptance and
expiry with a fresh clock. The caller owns serialization and rebinding.

## Volatile runner

`Elzoo.Aggregation.Runner` fans out declared `{branch_id, fun}` pairs under
an injected `Task.Supervisor` for callers without durable branches:

```elixir
{:ok, sup} = Task.Supervisor.start_link(name: MyBranches)
{:ok, runner} =
  Elzoo.Aggregation.Runner.start_link(
    join: join,
    branches: [{"charge", &charge/1}, {"receipt", &receipt/1}],
    task_supervisor: sup
  )

{_join, %{decision: :all}} =
  Elzoo.Aggregation.Runner.decision(runner, System.os_time(:millisecond))
```

Each fun is a 1-arity function of its branch id returning an Envelope
result map; each pair is invoked at most once per runner call, with
`:brutal_kill` shutdown and no retries. A new runner call can invoke the
same functions again, including with a restored or closed join; callers
own admission and deduplication across calls. For that reason the child
spec of `{Elzoo.Aggregation.Runner, opts}` is `restart: :temporary`: a
supervisor does not start an exited runner again, because a restart would
invoke every branch function again from the start options. `start_link/1`
validates the options in the calling process, so a refusal is the return
value `{:error, :invalid_options}` and no process starts or exits.
Branch ids must be binaries present in the join declaration — duplicates,
undeclared ids, non-binary ids, non-functions, empty declarations, missing
supervisors and invalid join states are refused with
`{:error, :invalid_options}`. The join's `branch_key` must carry identity in
`correlation_id` or `attempt_id`: runner-synthesized failure results need a
carrier a failed branch can still mint, so a `value`-rooted key is refused.
Before launching **any** task, the runner checks that both synthetic failure
shapes (`failed/dispatched/unclassified` and
`rejected/not_dispatched/unavailable`) are valid Envelope results with
usable carriers and fit `max_result_bytes` for **every** run identity.
Insufficient capacity returns
`{:error, :invalid_options}` without dispatch. Thus a pure join with a small
cap (such as 64 bytes) can be valid while being unsuitable for a runner;
long identities also require capacity for the complete failure record.
This validation keeps exception → `failed` within the existing result bound.

Runner outcomes feed the same join policy: a returned result is validated
and its configured carrier must equal the originating task's declared
identity before it goes through `accept/2`. A mismatch (whether another
declared identity or an unknown one) becomes invalid-result failure for the
originating branch only. Raised/thrown failures and other exits become a
synthetic `failed`/`dispatched`/`unclassified` result; exits with `:kill`,
`:killed` or `:shutdown` retain their `mark_lost(:killed)` mapping. A result the join refuses as
`:invalid_result` becomes the same synthetic failure, while
`:invalid_branch_key` and `:too_large` become `mark_lost(:unavailable)` —
the branch was dispatched but its evidence could not be joined. At the join
deadline the runner records `mark_lost(:timed_out)` for every branch still
unsettled and kills the survivors. All deadline losses use the clock reading
that established expiry. With every branch now terminal, the next
`decision/2` yields `:failed` or `:partial` per the same decision table;
`:expired` applies when a direct decision still finds unsettled branches.
An early timer reading rearms for the remaining interval. An invalid,
negative or raising clock retries after 50 ms, without inventing a time or
discarding deadline enforcement; an indefinitely unusable clock cannot
establish expiry. Late inputs to the join remain late, never merged.
`status/1`, `join/1`, `decision/2` and `snapshot/1`
expose the live join and volatile counters. The runner keeps no queue,
starts no supervisor of its own and holds no durable state; durable branches
remain owned by `workflow/run`.

The task invocation catches raise/throw/exit before OTP's Task failure
logger sees them; exception contents and stacktraces are discarded, never
included in result metadata, errors or inspection. Consumer functions own
any logging they explicitly perform. On normal stop or supervised shutdown,
the runner's termination callback kills its tracked tasks, including tasks
trapping exits, while the injected supervisor may stay alive. This callback
does not run on an untrappable kill of the runner or VM loss; no cleanup
guarantee is made for those cases. Process cleanup does not reverse external
Effects and is not business cancellation.

## Dependencies and standalone copying

Pieces: `core/envelope` (result validation), `delivery/time` (clock/deadline
vocabulary the caller wires). Providers: pinned Cure (via `core/envelope`),
Elixir/OTP, and the OTP application `crypto`, declared in `piece.json`
(add `:crypto` to `extra_applications`). Copy this source bundle with its dependencies using
[the consumption instructions](../../../docs/consuming.md). Isolated consumer
tests compile and run without `Elzoo.Application`; the runner needs only a
caller-supplied `Task.Supervisor`. No new Hex dependency.

## Grounding and limits

- **Type/contract check:** `core/envelope`'s pinned Cure `validate_result`
  is the actual schema gate for every accepted result; branch-key paths,
  bounds and deadline values are validated at construction.
- **Proof:** none required by ELZ-098 and none claimed. The decision table
  and runtime translation are grounded by finite ExUnit scenarios.
- **Tests:** named ExUnit scenarios cover construction refusal, every
  outcome mapping, all three identity carriers, refusal without mutation,
  oversize bounds, late/expired/closed transitions, duplicate/conflict and
  loss records, arrival-order independence, fresh-clock state restoration, payload
  non-retention, corrupt-state refusal, and runner success/exception/
  invalid-return/deadline-kill/single-run/refusal scenarios over real
  `Task`s, plus identity mismatches, failure-capacity boundaries, log
  sanitization, early/invalid-clock timer rearming and shutdown cleanup.
  These are executable scenarios, not universal proofs.
- **Upstream:** Cure compiler/kernel
  (through `core/envelope`), Elixir, OTP `Task.Supervisor`,
  `:crypto` SHA-256. No compiler soundness proof is claimed.
- **Limits:** volatile only — no durable join state, exactly-once branch
  execution, ordering across branches, workflow timers, saga semantics,
  branch retry policy, provider adoption, Reactor, ordered/streaming join,
  payload aggregation/map-reduce or cross-join queries. A timeout records
  evidence unreadable/lost; it never proves an external branch did not
  run. `:missing` means no evidence ever arrived for that branch — distinct
  from a recorded `:unavailable`/zero. Runner branch keys must be
  `correlation_id`/`attempt_id`-rooted. Telemetry is `planned`: only
  bounded decision/outcome events without payloads could ever be added.

## Operational applicability

- Telemetry: `planned`; no events supplied. `snapshot/1` is test-observed
  inspection, not monitoring; any future events carry branch ids, statuses
  and counts only — never payloads.
- Config: `supported`; construction-time `branch_key`, `deadline_unix_ms`,
  `max_result_bytes`, `max_branches` and `now` validated by `new/2` and
  fixed in state; no ambient configuration or hot reconfiguration.
- Control: `not_applicable`; no lifecycle to pause, drain or resume. OTP
  stop of the runner is not business cancellation.

Apache-2.0 covers this copied source; upstream packages retain their licenses.
Evidence concerns these recorded bytes and named claims, not downstream edits.

## Changes

- **2026-12-24 (breaking):** the child spec of `Elzoo.Aggregation.Runner` is
  now `restart: :temporary`. Before, it was the `use GenServer` default
  `:permanent`, so a supervisor restarted an exited runner (also after a
  normal stop) and every branch function was invoked again with the original
  join, against "invoked at most once per runner call, no retries".
  `Runner.start_link/1` now validates the options in the caller and returns
  `{:error, :invalid_options}`; before, the refusal came from `init/1` as an
  exit signal that killed a linked caller that does not trap exits.
  **To move:** a consumer that wants a restart overrides the spec with
  `Supervisor.child_spec({Elzoo.Aggregation.Runner, opts}, restart: ...)`
  and owns the repeated branch calls. A caller that trapped exits to read
  the refusal now reads the return value; no `{:EXIT, _, :invalid_options}`
  message arrives.

- **2026-12-15 (breaking):** `Runner.init/1` now rejects duplicate or unknown
  keyword keys and invalid `:task_supervisor` references (including booleans)
  with `:invalid_options`. Additionally, closing a join cancels `state.timer`
  once no active tasks remain (never re-arming on clock errors after close),
  active tasks on a closed join remain bounded by the finite deadline timer
  (stopping remaining tasks at deadline without mutating join evidence or
  outcome), and `Runner.decision/2` terminates remaining branch tasks when
  closing an `:expired` join.
  **To move:** pass unique allowlisted keyword options (`:join`, `:branches`,
  `:task_supervisor`) with a valid `pid`, non-boolean atom, `{:global, _}`, or
  `{:via, mod, _}` supervisor reference.

- ELZ-464 (2026-12-02): `piece.json` now declares the OTP application
  `crypto` (`"applications": ["crypto"]`), so the install text of
  `mix elzoo.take` lists `:crypto` under `extra_applications`. The code
  already called `:crypto`; only the declaration was missing, so this is not
  a breaking change. To move: a consumer that copied an earlier revision adds
  `:crypto` to `extra_applications` in its `mix.exs`, or takes again.
- **2026-12-10** (breaking): `value_digest/1` now hashes an OTP-invariant
  canonical length-prefixed encoding with sorted map keys instead of
  non-deterministic `:erlang.term_to_binary/1`, preventing false `:conflicted`
  branches when joins holding atom-keyed or large (>32-key) maps are persisted
  and restored across VMs. **To move:** drain or discard pre-change serialized
  volatile join snapshots before upgrading.
- **2026-12-13** (breaking): negative clock readings (`< 0`) are now refused as
  `{:error, :invalid_clock}` in `accept/2` and `mark_lost/3` (matching
  `valid_state?/1` non-negative timestamp invariants) and `{:error, :invalid_now}`
  in `decision/2`; raising or throwing clocks in `accept/2` and `mark_lost/3`
  return `{:error, :invalid_clock}` without crashing the caller or `Runner`.
  **To move:** pass non-negative Unix millisecond timestamps (`>= 0`) to `now`
  and `decision/2`.
- **2026-12-14** (breaking): `valid_state?/1` (and therefore `accept/2`,
  `mark_lost/3`, `status/1`, `decision/2`, and `Runner`) now also rejects open
  joins (`closed: false`) containing a `:missing` branch (which previously
  caused `accept/2`/`mark_lost/3`/`Runner` to crash in `conflict?/2` and
  `decision/2` to close prematurely), and requires `:missing` branches on closed
  joins to have `result: nil` and `loss: nil`. **To move:** only construct
  `:missing` branches via `expire/2` (which closes the join).
- **2026-12-14** (breaking): `valid_state?/1` (and therefore `accept/2`,
  `mark_lost/3`, `status/1`, and `decision/2`) now refuses Elixir structs for
  the join map, `branches`, branch records, `result`, and `loss`, requires
  stored `result` maps to carry a valid `"outcome"`, and requires settled
  branches (`:fulfilled`, `:failed`, `:killed`, `:unavailable`, and `:timed_out`
  on an open join) to carry either `result` or `loss` so duplicate handling
  cannot raise `FunctionClauseError` or `UndefinedFunctionError`. **To move:**
  pass plain join maps produced by `new/2`, `accept/2`, `mark_lost/3`, and
  `decision/2`.
