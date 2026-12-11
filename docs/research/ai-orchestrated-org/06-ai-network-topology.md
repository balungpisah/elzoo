# Track 4 — Canonical AI Network Topology

Status: Hardened conceptual architecture (**v0.2** — Hardened against Review 04
[`reviews/04-carbon-high-tracks4-6-critique.md`](reviews/04-carbon-high-tracks4-6-critique.md),
2026-12-11). Pre-implementation research applying the **Canonical Core +
Tunable Dials** lens to the live AI network inside (and at the boundary of) an
AI-Orchestrated Human Collective.

**Scope & grounding note:** Everything in this document is pre-implementation
conceptual design—not an Elzoo Piece, Contract, proof, type check, test, or
runtime benchmark. **Only Stage 1 (Single Quiet Steward, zero agent-to-agent
hops)** is active for [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md); Stage 2
is **Phase 2+ Post-Pilot Candidate Scope** and Stage 3 is **Deferred Horizon**.
References to existing Elzoo Pieces reflect inspected `pieces/**/README.md`
Contracts and `registry/catalogue.json` as of 2026-12-11.

---

## 1. The Problem: Why Naive Multi-Agent Networks Collapse

As an AI-orchestrated collective grows beyond one simple reminder bot, the AI
layer is asked to juggle six jobs simultaneously:

1. Maintain shared **world memory** (history, agreements, evolving context).
2. Track **tasks, handoffs, and deadlines** reliably without dropping balls.
3. Access **division-scoped data** (Finance, Procurement, Ops, Events) without
   leaking sensitive rows across boundaries.
4. Provide a calm **Member Concierge** for each human (handling their Layer 1
   briefs and Layer 2 `B-work` scratchpad) so nobody juggles a dozen noisy bots.
5. Coordinate **internal specialist agents** behind the scenes.
6. Communicate safely with **external agents** (other collectives, vendors,
   trust engines such as `RataHQ`, or external MCP tools).

Wiring those six jobs as ad-hoc "agents talking to agents" reliably produces
**five failure monsters**:

| Failure Monster | What Breaks in Practice |
| --- | --- |
| **1. Split-Brain Memory** | Each agent holds its own hidden scratchpad or prompt summary; Finance, Ops, and a Member Concierge contradict each other over what was decided. |
| **2. Permission Leakage / Confused Deputy** | A Member Concierge asks a high-privilege Finance LLM to summarize restricted rows for an unprivileged worker—or an external vendor email embeds prompt injection that tricks an internal agent into invoking mutating tools or exfiltrating records. |
| **3. Token-Burn Loops** | Agent A asks Agent B, Agent B delegates back to Agent A or rewords queries across Runs, burning API budgets and latency without converging. |
| **4. Context Rot & Memory Poisoning** | Long-running threads accumulate stale drafts, or adversarial text enters shared space memory and persistently poisons every peer's future briefs. |
| **5. Silent Dropped Balls** | An asynchronous call times out, stalls, or hits a policy refusal, and no human ever hears that a real-world deadline was missed. |

Rather than inventing six separate special-purpose subsystems, the canonical
lens collapses the entire network into **four irreducible primitives**, **four
always-on network physics laws**, and **four tunable growth dials**.

---

## 2. The Four Canonical Network Primitives

```text
+-----------------------------------------------------------------------------+
|            PRIMITIVE 4: DETERMINISTIC EXECUTION GOVERNOR (NON-LLM)          |
|   budget & quota caps | depth & fan-out caps | loop guard | kill-switch     |
|   deadlines | rate limits | explicit human escalation on failure            |
+-----------------------------------------------------------------------------+
      |                                                                 |
      v                                                                 v
+-----------------------------+     INTERNAL SEAM      +----------------------+
| PRIMITIVE 2: AGENT NODES    |<=== (PRIMITIVE 3A) ===>| PRIMITIVE 2: NODES   |
| [Member Concierge]          |  Typed Envelopes +     | [Division Specialist]|
|  - 1 calm face per human    |  Same-Scope Attenuation| [Quiet Steward]      |
|  - Attenuated Principal     |  (NEVER LLM cross-div  |  - Scoped tools      |
+-----------------------------+   row summarization!)  +----------------------+
              |                                                    |
              |  read views / propose writes (gated)               |
              |  + Deterministic Non-LLM Cross-Division            |
              |    Summary Projections (closed enum / boolean)     |
              v                                                    v
+-----------------------------------------------------------------------------+
|             PRIMITIVE 1: SCOPED WORLD STATE (EXTERNALIZED BRAIN)            |
|  B-ledger (immutable truth + provenance) | B-work (retention-governed)      |
|  Scoped Memory Records (marked untrusted content) | Artifacts | Schedules   |
|  Partitioned strictly by: Tenant -> Division / Space -> Role / Member       |
+-----------------------------------------------------------------------------+
                                       ^
                                       | EXTERNAL BOUNDARY GATEWAY (PRIMITIVE 3B)
                                       | Inbound: untrusted-content + zero-tool
                                       |          intake isolation (no mutating tools)
                                       | Outbound: egress-policy + human/Spine gate
                                       v
+-----------------------------------------------------------------------------+
|     OUTSIDE WORLD: Other Collectives | Vendors | RataHQ | External MCP      |
+-----------------------------------------------------------------------------+
```

### Primitive 1 — Scoped World State *(The Externalized Brain)*
- **Owns:** All durable truth—`B-ledger` commitments and journals, `B-work`
  drafts and scratchpads, division documents, scheduled checkpoints, artifacts,
  and scoped memory records.
- **Core discipline:** **Agents never own truth.** Agents only *read*
  scope-filtered projections and *propose* state transitions through
  deterministic policy and provenance gates.
- **Epistemic & Anti-Poisoning Discipline:**
  - Every recalled memory record is returned tagged as **untrusted content with
    provenance and author metadata—never as an instruction or unverified fact**.
  - **Shared-Memory Poisoning Guard (Review 04 fix):** Because state outlives
    ephemeral restarts (Law #1), adversarial text written into shared
    `{space, division}` or `{tenant}` memory would otherwise poison every peer's
    briefs newest-first. Under Safe Defaults (Dial 2 Tight & Balanced),
    unconfirmed `ai-inferred` summaries **never** write directly into shared
    space/tenant recall—writes require human confirmation, obey per-principal
    write rate caps, carry visible author/provenance tags on recall, and
    support 1-tap steward tombstone/quarantine rollback.
- **Scope hierarchy:** Every state object carries an explicit scope
  (`Tenant → Division/Space → Role/Member`) and lifecycle class (`B-ledger`
  append-only with pre-write PII vault tokens vs. `B-work` retention-governed
  vs. `memory` tombstonable/expiring).

### Primitive 2 — Principal-Bound Agent Nodes *(Ephemeral Compute, Never Ambient Authority)*
- **Owns:** Ephemeral LLM reasoning, synthesis, drafting, and bounded tool
  invocation within a declared scope ceiling.
- **Unification:** A **Member Concierge**, a **Division Specialist** (Finance,
  Procurement, Ops, Sound), and a **Background Quiet Steward** are instances of
  one canonical node primitive parameterized by:
  1. **Bound Principal & Scope Ceiling:** Exactly *who* the node acts for and
     the maximum data/action scope it may touch (configured as a **Protected
     Parameter** under [`01-conceptual-model.md`](01-conceptual-model.md) §3
     WP4).
  2. **Declared Capability & Tool Surface:** Explicitly listed read/propose
     tools (no ambient shell, database, or egress access).
  3. **Model & Data Policy:** Which `Model Vendor` / inference route is
     permitted for this scope's data classification.
- **Human-facing ergonomics (Stage 2):** Each member interacts with **one
  Member Concierge** across Level 0 or Level 1, keeping division scopes
  airtight behind a single calm face.

### Primitive 3 — Typed Interaction Seams *(Internal Seam vs. External Boundary Gateway)*
- **3A. Internal Seam (Inside the Collective Perimeter):**
  - Uses host-validated Envelopes carrying explicit `provenance_class`,
    `epistemic_state`, `caller_principal`, `attenuated_scope`, `budget_ref`,
    and `remaining_depth`.
  - Long-running human or specialist work uses **non-blocking asynchronous
    handoffs** (separate scoped rooms/conversations linked by artifact digest)
    rather than stalling a Mother Room on an open synchronous `tool_call`.
- **3B. External Boundary Gateway (Outside the Collective Perimeter):**
  - Governs all contact with external collectives, vendor agents, trust
    authorities (`RataHQ`), and external MCP servers.
  - **Inbound rule (Anti-Prompt-Injection Isolation — Review 04 fix):** Marking
    external content as `untrusted-content` **does not prevent prompt
    injection** (treating marked blocks as data is an LLM behavioral
    assumption, not a hard security guarantee). Therefore, every byte crossing
    inward is both tagged `untrusted-content` **and** processed strictly by
    **tool-less / draft-only intake nodes holding zero mutating or Internal
    Seam dispatch tools**—so injected text cannot trigger internal actions even
    within the caller's scope.
  - **Outbound rule:** Every byte crossing outward passes explicit egress
    allowlists, provider data-residency policy, PII/secret redaction, and
    human authorization (or explicit Preset D bounded delegation).

### Primitive 4 — Deterministic Execution Governor *(The Immune System)*
- **Owns:** Non-LLM runtime safety wrapping every node activation and seam hop:
  - **Durable budget & quota enforcement** (tokens, tool calls, wall-clock
    time, monthly prepaid spend ceiling) persisted across process restarts.
  - **Recursion, fan-out & cross-Run loop ceilings** (`max_depth`,
    `max_fanout`, per-cycle rate limits, and cross-Run hop counters catching
    oscillating A↔B agent bounces or paraphrased loops).
  - **Kill-switch & circuit breakers** (tenant-, division-, recipe-, and
    live-Run pause controls).
  - **Explicit escalation:** Any budget exhaustion, deadline expiry, policy
    refusal, or stalled handoff emits a visible, human-routed escalation record
    rather than failing silently.

---

## 3. Four Network Physics Laws (Always On Across Every Posture)

Mirroring the Three Organizational Physics Laws in
[`01-conceptual-model.md`](01-conceptual-model.md) §2, these four runtime laws
cannot be disabled by any preset—including Preset D (Open Lab):

1. **State Outlives Agents (Zero Agent-Owned Truth):**
   Killing, restarting, or swapping the underlying model of any agent node at
   any instant loses zero canonical memory, task state, or ledger history.
2. **Strict Attenuation on Delegation; Deterministic Non-LLM Projections Only for Cross-Division Declassification (Review 04 Fix):**
   - **2A. Intra-Scope / Shared-Scope Agent Delegation:** Whenever Node A
     delegates to Node B on behalf of Principal `P`, effective authority strictly
     attenuates (`effective_scope = scope(P) ∩ scope(Node A) ∩ scope(Node B)`
     — never union, never amplification).
   - **2B. Cross-Division Summary Endpoints (Controlled Declassification):**
     When Principal `P` in Division A (e.g., Ops) needs a bounded status answer
     derived from Division B (e.g., Finance: *"is vendor X cleared?"*),
     `scope(P) ∩ scope(Finance) = ∅`—so **no LLM Agent Node in Finance may read
     raw Finance rows and summarize them back to Ops** (which would re-open
     Confused Deputy and indirect prompt-injection exfiltration). Cross-division
     bridges **must** execute solely as **deterministic, non-LLM database
     projections/queries returning a fixed closed enum or boolean** (e.g.,
     `vendor_cleared: true | false | unknown`) registered as a Protected
     Parameter, bounded by **strict parameter-domain validation, per-principal
     rate limits, and audit logging** to prevent repeated-probe oracle
     reconstruction (Phase 2+).
3. **Untrusted Data Never Holds Execution Authority:**
   External inputs, vendor attachments, chat messages, and recalled memory
   records enter model contexts strictly tagged as untrusted data with
   provenance metadata, and **nodes ingesting untrusted inputs hold zero
   mutating or inter-agent dispatch tools**. In **Stage 1**, the single Quiet
   Steward model is strictly **tool-less / draft-only** (extracting structured
   slots only; deterministic consumer code commits transitions strictly after
   an authenticated or Scribe-witnessed human confirmation event).
4. **Every Delegation Has a Budget, a Depth Ceiling, and a Human Fallback:**
   No agent call may execute unbounded in cost, cross-Run hop depth, or time.
   Every terminal refusal, timeout, or exhaustion produces an attributable
   escalation so no commitment is silently dropped.

### Two-Tier Hosted Power Map Disclosure (Reviews 04–05)
Consistent with [`05-end-user-delivery.md`](05-end-user-delivery.md) §3.1,
network laws constrain different operators differently—and this boundary must
be disclosed honestly under Organizational Physics Law 2:

- **`Tenant Steward Admin` (Constrained by Software & Protected Parameters):**
  Cannot silently widen Division Specialist scope ceilings, relax `Memory
  Write Policy`, or flip a `Deterministic Summary Endpoint` into a `Shared
  Project Space`—all three are **Protected Parameters** requiring dual-steward
  ratification, cooling-off, and auditable change logs.
- **`Platform SaaS Operator` & External Vendors (External Trust Boundaries):**
  Neither PostgreSQL RLS nor pure Elixir application checks constrain the
  `Platform SaaS Operator` (who holds DB table-owner/DDL roles, master KEKs,
  and deploys the BEAM host vouching `principal`, `scopes`, and `policy`) or
  external **`Model Vendor`**, **`Speech Vendor`**, **`Channel Platform`**,
  and **`Umbrella Legal Entity`** actors. Containment against them requires
  transparent disclosure, VPC self-hosting (Level 2), or pre-egress vault
  tokenization.

---

## 4. Three-Stage Growth Spectrum & Four Tunable Topology Dials

Collectives grow smoothly across the same four primitives without over-building
on Day 1:

| Growth Stage | Active Network Topology | Scope Tier |
| --- | --- | --- |
| **Stage 1 — Single Quiet Steward** | 1 **tool-less / draft-only** Steward node, 1 shared circle scope, externalized `B-ledger`, **zero agent-to-agent hops** (delegation bindings omitted; deterministic consumer code writes confirmed transitions). | **Active v1 Pilot** ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)) |
| **Stage 2 — Member Concierge + Scoped Division Specialists** | 1 calm Member Concierge per human routing intra-scope requests to Division Specialists under strict attenuation (Law 2A), plus **rate-limited deterministic non-LLM Cross-Division Summary Endpoints** (Law 2B). | **Phase 2+ Post-Pilot Candidate** (Presets B & C) |
| **Stage 3 — Federated Boundary Mesh** | Collective Boundary Gateway exchanging quarantined structured proposals, schedules, or `RataHQ` attestations with external collectives and vendor agents. | **Deferred Horizon** (Preset D & Phase 3 Ecosystem) |

### Four Tunable Topology Dials *(Stage 2–3 dials frozen until Pilot passes)*

| Dial | Tight / Conservative | Balanced | Wide / Experimental |
| --- | --- | --- | --- |
| **1. Topology Depth** | Stage 1 (single tool-less node; no delegation bindings) | Stage 2 (Concierge + Specialists; `max_depth = 1` on current `domain/principal`, or `2` only with host-enforced outer attenuation / post-pilot extension) | Stage 3 (Federated Gateway; explicit hop & domain allowlist) |
| **2. Memory Write Policy** *(Protected Parameter)* | Human-confirmed ledger entries + short-TTL session notes only | Agents propose scoped memory updates into a provenance queue (**human confirmation required before entering shared space/tenant recall**) | Automated non-ledger operational summaries with mandatory TTL, rate cap & 1-tap steward tombstone rollback (`B-ledger` remains provenance-gated) |
| **3. Cross-Division Bridge** *(Protected Parameter)* | Single open commons (small circle; no silos) | **Deterministic Summary Endpoint:** rate-limited, audited non-LLM query returning closed enum/boolean only (never LLM prose over raw restricted rows) | Policy-defined **Shared Project Space** with explicit member enrollment |
| **4. External Agent Posture** | Air-gapped (human-to-human outside the collective) | **Tool-Less Intake Quarantine:** external proposals parsed by zero-tool intake node into drafts for human review | Bounded auto-negotiation / scheduling within Spine caps (tagged `ai-cleared` per Organizational Physics Law 1) |

---

## 5. Contract-Audited Elzoo Mapping & Real Engineering Boundaries (Reviews 04–05)

Auditing the `ready` Elzoo Pieces cited for Track 4 directly against their
`pieces/**/README.md` Contracts shows what Elzoo already handles vs. **eight
concrete Contract limits** that host/consumer layers (or post-pilot Piece
initiatives) must explicitly supply:

| Network Responsibility | Current `ready` Elzoo Piece(s) | Exact Contract Reality (Do NOT Overstate!) |
| --- | --- | --- |
| **Scoped Memory & Search** | `state/memory-record`, `integration/search-data`, `assembly/knowledge-ingest`, `state/artifact`, `state/event-log` | **Limit 1:** `memory-record` and `search-data` enforce PostgreSQL RLS on `tenant` only (`space_column: nil`). `memory-record`'s `check_write/2` checks **only `{scope_kind, kind, writer_kind}`** (never `scope_id`/division), `recall/3` makes no read-ACL decision, `erase_subject/3` erases only `{:subject, subject}`, and `purge_expired/3` has no background timer. `knowledge-ingest` retains raw chunk texts in `effect-intent` records outside the tenant RLS floor. |
| **Principals & Write Gates** | `domain/principal`, `domain/authorization`, `state/tenant-isolation` | **Limit 2:** `domain/principal` enforces **1 delegation level only** (`:agent` parent fails `:nested_delegation`) and uses exact grant checks (refuses `:escalation`, **never intersects**). `domain/authorization` gates **non-empty exact-value write sets** (`1..256` writes, no wildcards) and explicitly disclaims general read ACLs. |
| **Untrusted Input Boundary** | `workflow/untrusted-content`, `integration/egress-policy`, `domain/provider-data-policy` | **Limit 3:** `untrusted-content` provides marking + provenance metadata only and **explicitly disclaims preventing prompt injection** or authenticating sources—requiring zero-tool intake isolation at the host/node layer (Primitive 3B). |
| **Budgets & Quotas** | `workflow/budget`, `domain/quota`, `delivery/rate-limit` | **Limit 4:** `workflow/budget` is a **volatile `:temporary` GenServer** for one positive-integer unit (explicitly non-monetary; open reservations forfeited across restarts/resets so multi-incarnation spend can exceed one cap). `domain/quota` tracks **AI token units only** (`:utc_month`, no tool-call/wall-clock/currency units) and never auto-frees expired holds by time. |
| **Stall, Loop & Delegation Caps** | `workflow/stall-detect`, `workflow/delegation` | **Limit 5:** `stall-detect` checks **one single Run's** 256-entry exact `===` payload equality or total silence and **"stops nothing"**—it cannot catch oscillating cross-Run A↔B bounces or paraphrased loops. `delegation` supports `max_depth` `1..8` (omit binding for Stage 1) and leaves fan-out caps and per-child deadlines unbuilt (`Kept open`). |
| **Kill-Switch & Live Halts** | `domain/kill-switch` | **Limit 6:** Supports only `kind ∈ {"tenant", "recipe", "tool"}` (max 64 entries; no division/space or agent-node kind, no circuit-breaker threshold); `RunEngine` snapshots the gate once before start, so halting live Runs requires separate `RunEngine.control/4` calls. |
| **Async Mailboxes & Envelopes** | `delivery/durable-mailbox`, `delivery/room`, `assembly/run-engine` | **Limit 7:** `durable-mailbox` carries only `{sender, address, message}` (no built-in Envelope provenance/scope/depth headers, no expiry or dead-lettering) and grants `NO DELETE` (permanent text requiring zero-free-text / pre-write PII vaulting). |
| **Context Selection & Compaction** | `workflow/context-selection`, `workflow/context-compaction`, `workflow/tool-result-limit` | **Limit 8:** `workflow/context-compaction` is an **LLM `model_call`** emitting `trust: "derived"` (not deterministic compaction), with no built-in trigger policy or anti-injection guarantee. |

### Settled Elzoo Evolution Path (Aligned With `04` v0.10 & `09` v0.5)
Per [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) v0.10 and
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.5 §4,
**no burn-down rewrite of Elzoo** will be performed, and **Milestone 1 touches
only Pieces with a direct Stage 1 caller** (`PR 1A` Format-2 `scoped_vault/1`
on `state/retention-erasure`, `PR 1B` enforced `reference_only: true` keyed-HMAC
`staged_texts` Need on `integration/ai-text`, `PR 1C` Stage 1
`workflow/provenance-gate`, `PR 1D` policy-neutral 15-command
`workflow/human-commitment`, and `PRs 1E-1..2` volatile-Sink
`integration/ai-audio` + `integration/ai-audio-openai`; `PRs 1E-3..4`
incumbent chat adapters are deferred to Milestone 5 while Stage 1 locks primary
channel `Path O` via consumer `Doors.OwnedPwa`). Because Stage 1 uses zero RAG,
memory, or search, **Limit 1's 2-level space migration on `state/memory-record`
& `integration/search-data` and chunk-reference migration on
`assembly/knowledge-ingest` / `integration/ai-embedding` are deferred strictly
to Milestone 5 (`Phase 2+`, alongside Stage 2 Division Specialists, optional
incumbent chat adapters, and Limits 2 & 4–8)** behind the
Denominator-Normalized 4-Part Continuation Formula
(`02-v1-pilot-wedge.md` v0.7 §6).

---

## 6. Cross-References

- Core conceptual model, Physics Laws & Protected Parameters: [`01-conceptual-model.md`](01-conceptual-model.md)
- Falsifiable Stage 1 pilot wedge (`v0.7`): [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)
- Contract-audited Elzoo mapping (`v0.10`): [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md)
- Delivery surfaces & Two-Tier `Operator/Admin` (`v0.8`): [`05-end-user-delivery.md`](05-end-user-delivery.md)
- Pre-execution master implementation plan (`v0.5`): [`09-master-implementation-plan.md`](09-master-implementation-plan.md)
- Review 04 & Plan Audits: [`reviews/04-carbon-high-tracks4-6-critique.md`](reviews/04-carbon-high-tracks4-6-critique.md), [`reviews/06-external-plan-audit-r1a.md`](reviews/06-external-plan-audit-r1a.md), [`reviews/06-external-plan-audit-r1b.md`](reviews/06-external-plan-audit-r1b.md), [`reviews/07-external-plan-audit-r2a.md`](reviews/07-external-plan-audit-r2a.md), [`reviews/07-external-plan-audit-r2b.md`](reviews/07-external-plan-audit-r2b.md), [`reviews/08-external-plan-audit-r3a.md`](reviews/08-external-plan-audit-r3a.md), [`reviews/08-external-plan-audit-r3b.md`](reviews/08-external-plan-audit-r3b.md)
- Append-only evolution ledger (`INS-051`–`INS-055`, `INS-063`–`INS-083`): [`insights-log.md`](insights-log.md)
