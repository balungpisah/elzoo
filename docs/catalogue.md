# Elzoo curated catalogue

This is a deliberately curated catalogue, not a port of Zoo's 402-row
inventory. An entry is a stable capability ID and a delivery plan. It may be
implemented by Elzoo, reused from OTP/a library, wrapped by a thin adapter, or
deferred until a working assembly needs it. The old Zoo names remain useful
research aliases, but aliases do not create duplicate implementation tasks.

The repository uses one Mix application to develop the catalogue. Consumers
take selected source bundles into their own applications. IDs are lowercase,
slash-separated and stable once used by an assembly. A rename requires an
explicit compatibility alias in the catalogue and a migration note.

## Functional coverage before implementation

Use the [capability model](capability-model.md) to choose a Piece boundary and
[coverage cases](capability-coverage.md) to test it against several products.
ELZ-014 adds 24 demand-led deferred handles where the previous inventory hid
identity, money, work/agent execution and artifact responsibilities inside broad
families. It adds no ready source or library dependency. Existing IDs remain
stable; family and provider-adapter entries do not license duplicate engines.

The generated [Piece Ledger](../LEDGER.md) is the live inventory of ready and
planned/deferred IDs. The
`demand-led` phase has no promised place in the existing P0–P3 task chain.
The earlier instruction to select a real Assembly before opening
implementation tasks is superseded on 2026-11-08 by the owner's admission
rule recorded below: a published, admitted Piece with a concrete caller,
invariant and failure paths may be selected for a product aim before a new
Assembly exists. Candidate libraries
are documented in the [reference study](research/orchestration-references.md),
with adoption tests rather than assumed compatibility.

ELZ-018 adds the deferred [C9](capability-coverage.md#c9--resell-an-llm-endpoint-with-metering-and-versioned-pricing)
case and distinct metering, pricing and model-routing handles before any such
implementation task. Allocation, usage, price, provider cost and settlement are
separate responsibilities.

ELZ-021 records the Raxol reference study and admits three demand-led task
bodies: ELZ-022 (budget reservation and settlement), ELZ-023 (dispatched-effect
intent with unknown-outcome recovery, the new deferred `delivery/effect-intent`
handle) and ELZ-024 (authorization decisions and exact-action approval). It
also adds design tests to ELZ-006/009/010/011. No ready source, dependency or
build order is added.

ELZ-025 records the second ecosystem study (sixteen Elixir/Gleam packages,
docs/research/ecosystem-round-2.md): no package is adopted; the distilled
Contracts become six more demand-led bodies, ELZ-026 (dependency readiness),
ELZ-027 (schedule occurrence), ELZ-028 (writer lease), ELZ-029 (OS-process
Adapter), ELZ-030 (context selection) and ELZ-031 (money amounts), plus
design tests on open tasks and reason text on deferred handles.

ELZ-050 records the owner's admission rule of 2026-11-08: every planned and
deferred entry is part of the build plan, not a parking lot; demand-led
admission applies only to gaps found outside the catalogue; adopt a maintained
library by default, and copy or clean-room only for a concrete recorded reason.

## Admission decisions

The [owner requirement of 2026-11-08](https://github.com/balungpisah/elzoo/blob/403fc7766b8082db07ab46fc21b2d20fc2685198/docs/work/research/owner-decisions-2026-11-08.md#decision-ready-documentation-owner-requirement)
still applies.

> "docs must be decision ready when pieces builder wants to build those." Every planned and
> deferred catalogue entry must carry, before a builder claims it: disposition with reason,
> chosen library and version or clean-room source of ideas, the owner decision it rests on (this
> file), dependencies on other entries, the caller and invariant it serves, and the open questions
> that remain (payments provider, broker).

The rows below summarize choices and open questions. They omit disposition
classes, dependency lists and most invariants. Some also lack a named caller,
a library version or a source of ideas. Before anyone claims an entry, check
the [ledger](../LEDGER.md) and its [historical disposition](https://github.com/balungpisah/elzoo/blob/403fc7766b8082db07ab46fc21b2d20fc2685198/docs/plans/catalogue-dispositions.md),
then complete or update that entry’s record here. The historical versions
and dependency lists may have changed.

The owner selected reuse first. The candidates below need a fresh version,
license and fit check before adoption. The [ledger](../LEDGER.md) tracks
readiness. For the bot platform the owner chose to compose model calls,
routing, usage and budgets from Pieces. Treat Jido as design material
until a concrete module and its dependency compatibility are reviewed.
The [coverage cases](capability-coverage.md) describe callers.

| Entry | Boundary or question to settle |
| --- | --- |
| `core/grounding` | Index the [evidence kinds](development/03-claims-and-evidence.md), [checks](../lib/mix/tasks/check.ex), manifests, ledger, [operational declarations](operational-contracts.md) and [receipts](consuming.md). A reusable verifier requires separate admission. |
| `domain/value-types`, `domain/saas-controls` | Keep these as indexes. Add concrete types such as units when needed. Compose membership, authorization, entitlement and quota directly. |
| `runtime/faces` | Wait for a Config schema needing executable validation before considering NimbleOptions. Keep settings, health, drain and stop distinct. |
| `delivery/pubsub`, `integration/message-broker` | Compare OTP pg and Phoenix PubSub for volatile broadcast. A broker needs a named caller and provider before evaluating Broadway. Specify loss, replay and acknowledgement separately. |
| `delivery/resequence` | Wait for an ordered join. Specify sequence identity, a bounded window and gap timeout over Envelope and deduplication. |
| `domain/policy-rules` | Require finite versioned rules, conflict policy and audit needs before comparing Ash policies and LetMe. |
| `integration/agent-runner` | Run the Claude Code and Codex CLIs through OS isolation without an Elixir SDK dependency. The owner rejected `claude_code` because it depends on Anubis (LGPL copyleft). Pin versions and operational Needs, separate session from business identity and check cancellation independently of model output. |
| `integration/identity`, `integration/auth-policy` | Login, session and tenant mapping belong to the application. An outside policy provider needs a named caller and fresh authority at the action, without widening grants. |
| `integration/payments` | The provider is open. Evaluate regional fit, verified webhook deduplication and reconciliation against payment-lifecycle before choosing a client. |
| `integration/sdk` | Exclude the Anubis MCP library because of its LGPL copyleft license. Require a real foreign consumer beyond the MCP boundary. Discovery confers no execution authority. |
| `state/crdt`, `state/replication` | Wait for a replication caller. Compare delta_crdt and Horde for merge laws and clocks, ra and Khepri for consensus. Check the Apache license option across dependencies and establish writer fencing separately. |
| `state/schema-evolution` | The CQRS stack of Commanded and EventStore was rejected. Require a real format change, pinned fixtures per version, a frozen older reader and explicit refusal of unwritable versions. |
| `ui/component` | Screens stay with the host. LiveView is the default application choice and the [Lustre experiment](research/gleam-libraries.md) remains optional. |
| `workflow/build-graph` | Require a product workload with explicit rebuild semantics. |
| `assembly/agent-product` | The owner rejected the Jido agent server as a kernel. Compose tools, model and runner with approval, authority and budget. Bound child depth, fan-out and cost without privilege escalation. |
| `assembly/consent-records` | Require a healthcare caller before FHIR work. Bind consent to purpose, scope and expiry. |
| `assembly/data-pipeline` | Require a concrete workload before comparing Explorer and Broadway. Separate storage from transformation. |
| `assembly/device-ingest` | Require device identity, protocol, broker and rollout choices before composing deduplication, windows and backpressure. |
| `assembly/task-workflow` | Compose work items, dependencies, leases, Runs and notification. Product status stays with the caller. Ash, Oban and Swoosh are comparison points. |
| `assembly/tenant-edge` | Check isolation at every authority and billing boundary. The product supplies billing semantics. |

Two composition questions remain outside the inventory. For durable operation
deduplication beyond checked commands and effect intents, first test provider
uniqueness with the domain and result transaction across restart, concurrent
claims, conflicting payloads, ambiguous commits and retention expiry. For
[HTTP publication](architecture.md#volatile-durable-and-external-state),
the host needs recovery between intent creation and job submission.

## Dispositions and grounding

| Disposition | Meaning | Who owns the risk |
| --- | --- | --- |
| **own** | New decision logic or an Elzoo contract. Cure is preferred for pure state transitions; Elixir owns the shell. | Elzoo: contract, invariants and evidence |
| **reuse** | Call a maintained OTP/platform API without copying it. | Upstream implementation; Elzoo still checks the API it relies on |
| **adapt** | Keep a small Elzoo adapter that validates, translates errors, adds correlation/redaction and runs integration checks around a reused dependency. | Split: upstream behavior plus Elzoo boundary |
| **defer** | A named capability is acknowledged but has no implementation phase yet. Since 2026-11-08 it is part of the build plan: a published task with a concrete caller, invariant and failure paths admits it, or its record marks it conditional when no caller exists; an assembly pulling it in is no longer required. | No claim until a task adopts it |

Grounding labels use `P` (Cure proof), `T` (type/contract check), `X`
(executable check), `M` (monitor/telemetry), `U` (upstream contract), and `A`
(explicit assumption). “Proof” is one suitable form of evidence, not a
catalogue-wide badge requirement.

## Phase plan

ELZ-006 supplies three ready subsets: `delivery/backpressure` (in-flight bound,
zero waiting queue, declared saturation), `delivery/dead-letter` (redacted
failure data, not storage), and `delivery/retry-timeout` (pure policy plus OTP
attempt/deadline execution). Default policy never re-dispatches a possibly
dispatched attempt. These are local volatile policies, not durable delivery or
exactly-once Effects. No shedding policy is supplied; `delivery/time` remains
the unchanged timer recipe. See their bundle Contracts and generated ledger.

ELZ-009 supplies four P2 ready subsets: `state/event-log` (validated
replay fold over Cure-classified order, the Store behaviour, an owning Writer
and a volatile Memory test double), `state/checkpoint` (bounded full-prefix
checkpoints, fail-closed recovery), `state/outbox` (committed pending offers,
nonce-bound ack CAS, no dispatcher) and `integration/sql` (Store-only
PostgreSQL translation via Ecto SQL/Postgrex; no general SQL API). They are
the state boundary for `assembly/durable-job`, not the Assembly. ELZ-010
supplies `workflow/state-machine`, `integration/jobs` and `assembly/durable-job`
(tally job over Oban 2.24.2 and the ELZ-009 Store); schema upcast is explicitly
deferred (`state/schema-evolution` stays planned) and Effect dispatch remains
ELZ-011/023. No exactly-once or disk
durability claim; see [the Store Contract](../pieces/state/event-log/README.md).

Phases end at a working assembly, not at a row count:

| Phase | Working assembly | Scope that may be claimed at the exit |
| --- | --- | --- |
| P0 · bootstrap (partial) | `assembly/ingest-dedup-accumulate` | Pure Cure composition, a minimal typed port binding, a supervised volatile unit, fused/direct and OTP execution, Jason boundary. ELZ-002/003 finish the minimal named port/wiring checks; richer resilience wiring follows in P1. |
| P1 · message resilience | `assembly/request-route-retry` (ready subset) | Owns labelled worker, exact codecs, topology and result translation; reuses Envelope, RequestReply, Routing/Transformation, WindowedIdempotency, Runner/Adapter, Selection/Wiring/Assembly and Core.accumulate unchanged. Volatile only: hop dedup may advance without accumulation (S17); Unit restart resets the window (S22). |
| P2 · durable workflow | `assembly/durable-job` | Event/input log, checkpoint/tail replay, transactional outbox, and one durable job/storage boundary (ELZ-010 ready subset); schema upcast explicitly deferred, not delivered |
| P3 · edge integration | `assembly/http-job` | One selected HTTP path, JSON/schema validation, SQL or job adapter, redacted telemetry and provider failure handling |
| P4 · scale/security/product | a product-specific assembly | OS-process or multi-host boundary, policy, tenancy, CRDT, AI, build/data and specialised adapters only as needed |
| later | none committed | Capabilities below that need a product, a security review or a missing upstream contract |

P0 and P1 are the only phases required to establish the composable runtime.
P2 is the first point at which the word durable is earned. P3 integrates the selected providers into a real effect/job Assembly. A narrow
Req client recipe is already exercised under ELZ-013; it does not complete
that Assembly. Documentation alone does not establish adoption.

## Implementations and readiness

[LEDGER.md](../LEDGER.md) is the generated, checked inventory of every stable
ID. It links usable source bundles and records the planned/deferred gaps.
`registry/catalogue.json` owns inventory/phase/disposition, per-piece
`piece.json` owns implementation/dependencies/grounding, and
`registry/providers.json` owns provider identities and checked baseline pins.
A catalogue entry may carry only `id`, `summary`, `disposition`, `phase`,
`status`, `manifest`, `reason` and `coverage`; the Registry refuses any other
key, because it merges a ready entry with its manifest.
Do not maintain a second handwritten implementation-status table here.

Ready entries are scoped subsets. Direct library recipes can be useful now
without claiming an entire capability family or later Assembly is complete.
`integration/json` uses Jason directly; `integration/cure-json` is the optional
Cure string bridge. `integration/http` uses Req directly; Finch is transitive.
The hash recipe does not promise TLS or password handling. Registry and timers
are local OTP APIs, not distributed identity or durable scheduling.

Source bundles live under `pieces/<family>/<name>/`, containing `piece.json`,
README.md and whichever of `lib/`, `cure/`, `test/`, `examples/` they actually
need. Unimplemented capabilities have inventory entries, not empty code
folders or placeholder functions. See [consuming pieces](consuming.md) and
[ADR-0004](adr/0004-source-catalogue.md).

The independent [Gleam library evaluation](research/gleam-libraries.md) records
Lustre as an optional UI candidate. `ui/component` remains deferred; its
experiment is not a ready export or a dependency of operational contracts.

## Mapping the old Zoo families

The old catalogue is useful coverage evidence. This table accounts for every
old family without creating a task for every alias:

| Old Zoo family | Elzoo treatment | Curated destinations |
| --- | --- | --- |
| EIP messaging (construction, routing, transformation, endpoints, channels, system management) | Keep the message semantics and contracts; collapse names that are the same operation; use OTP for the shell | `core/envelope`, `delivery/*`, `runtime/*`, `state/outbox` |
| ReactiveX streams | Keep selected pure operators; treat subscriptions/scheduling/threading as wiring/runtime; defer the long tail | `delivery/stream-combinators`, `delivery/time`, `core/wiring` |
| Everyday system pieces | Keep value/contract concerns needed by a product; adapt providers; defer domain breadth | `core/*`, `integration/*`, `assembly/*` |
| microservices.io | Keep database ownership, event sourcing, outbox, saga and contract-test ideas; no microservice deployment doctrine | `state/*`, `workflow/state-machine`, `core/wiring` |
| AI and agent harnesses | Keep as a future assembly and explicit untrusted-output boundary; no harness/tool registry in core | `integration/ai-model`, `assembly/agent-product` |
| primitives/protocols | Own small pure decisions; adapt codecs/security/protocol providers; defer broad parser/data libraries | `core/*`, `integration/json`, `integration/http`, `integration/crypto` |
| foreign units/adapters | Keep the adapter contract; select a maintained library per real need | `runtime/adapter`, `integration/*`, `runtime/os-isolation` |
| distributed systems | Keep idempotency, ordering, retry and durable delivery contracts; defer consensus/replication until a product needs them | `delivery/*`, `state/*`, `state/replication` |
| CRDTs | Preserve as a named future family, not a bootstrap requirement | `state/crdt` |
| Release It! stability | Keep timeout, circuit-breaker, bulkhead, load-shed and backpressure as policies; reuse OTP for restart | `delivery/retry-timeout`, `delivery/circuit-breaker`, `delivery/backpressure`, `runtime/supervision` |
| state machines/build systems | Keep state machines for workflows; defer build-system scheduling to a product | `workflow/state-machine`, `workflow/build-graph` |
| Erlang/OTP | Reuse maintained behaviours and primitives; do not rebuild GenServer, Supervisor, timers or registries | `runtime/*`, `delivery/time`, `runtime/registry` |

## Alias and drop ledger

Aliases are searchable vocabulary, not separate IDs. The following normalises
the largest old overlaps:

| Old names | One Elzoo ID | Why |
| --- | --- | --- |
| Message, Command Message, Document Message, Event Message, Format Indicator | `core/envelope` | Same envelope schema with a `kind`/version field |
| Request-Reply, Remote Procedure Invocation, Return Address, Correlation Identifier | `delivery/request-reply` + `core/envelope` | One caller state machine and envelope metadata |
| Idempotent Receiver, Idempotent Consumer | `delivery/idempotency`, `delivery/windowed-idempotency` | Unchanged unbounded exact-key baseline and separate ready bounded sequence-window/stale policy; volatile, not exactly-once Effects |
| Message Router, Content-Based Router, Filter, Recipient List, Splitter, Expiration | `delivery/routing` | One family with distinct functions and laws |
| Translator, Mapper, Content Filter, Anti-corruption Layer | `delivery/transformation` | Pure shape conversion and explicit merge |
| Message Store, Write-Ahead Log, Event Sourcing, Session Log | `state/event-log` | Same append/replay contract; domain meaning remains in the event type |
| Transactional Client, Transactional Outbox, Guaranteed Delivery | `state/outbox` plus `delivery/dead-letter` | Commit/ack and quarantine are separate concerns |
| Singular Update Queue, Event-driven Consumer, Serialize | `runtime/unit` | OTP mailbox/state serialization is the shell |
| Supervisor, Let It Crash, Supervision Tree | `runtime/supervision` | OTP owns lifecycle; Elzoo declares policy |
| Timer, Interval, Delay, Debounce, Timeout | `delivery/time` + `delivery/retry-timeout` | Clock is an input; timeout policy is separate |
| Circuit Breaker, Retry with Backoff, Catch | `delivery/circuit-breaker` + `delivery/retry-timeout` | Failure-policy family split between breaker state and retry/deadline policy |
| Scatter-Gather, API Composition | `delivery/aggregation` | Correlated fan-out/fan-in |
| Saga, Process Manager | `assembly/ledger-checkout` | One checkout saga with its own log: recorded compensations, reverse-order undo, unknown outcomes wait (no `workflow/saga` Piece until a second caller) |
| Event Bus, Messaging, Decoupling Middleware, Pipes-and-Filters | `core/wiring` | Wiring declares the topology; no second bus abstraction |

Dropped or explicitly out of scope from the old inventory:

* Architecture/team/deployment/UI styles (monolith, microservice, service per
  team/VM/container, serverless, page composition) are product/deployment
  choices, not catalogue pieces.
* Zoo's custom CLI, generated catalogue index, badge system and elaborate gate
  loop are not carried into Elzoo bootstrap. GitHub issues, Mix and this
  catalogue are enough until a real search problem appears.
* An exhaustive Rx operator list, every CRDT sequence variant, every foreign
  protocol/vendor, full AI harness, consensus alternative, and build-system
  rebuilder are deferred rather than promised.
* “Exactly once”, whole-repository lowest assurance, mandatory proof of every
  operation, and a single central engine are not Elzoo claims.

## Sources and review rule

Names and capability coverage were compared with the old Zoo documents and
their source catalogues. Current dependency candidates and authoritative API
links are in [`dependencies.md`](dependencies.md). A candidate becomes
`reuse` or `adapt` only after its exact version is locked and a runtime task
exercises the API and failure behavior; a link or a successful local
documentation fetch is not adoption evidence.

The architecture gate checks that this catalogue remains a plan for working
assemblies. It must not grow by copying rows from old Zoo without a product
boundary, owner, disposition and phase.
