# Track 4 — Canonical AI Network Topology

Status: Working conceptual architecture (**v0.1**, 2026-12-11). Pre-implementation
research applying the **Canonical Core + Tunable Dials** lens to the live AI
network inside (and at the boundary of) an AI-Orchestrated Human Collective.

**Grounding note:** Everything in this document is pre-implementation
conceptual design—not an Elzoo Piece, Contract, proof, type check, test, or
runtime benchmark. References to existing Elzoo Pieces reflect inspected
repository READMEs and `registry/catalogue.json` as of 2026-12-11.

---

## 1. The Problem: Why Naive Multi-Agent Networks Collapse

As soon as an AI-orchestrated collective grows beyond one simple reminder bot,
the AI layer is asked to juggle six jobs simultaneously:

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
| **2. Permission Leakage / Confused Deputy** | A Member Concierge queries a high-privilege Finance Specialist on behalf of an unprivileged worker—or an external vendor email embeds prompt injection that tricks an internal agent into invoking tools or exfiltrating records. |
| **3. Token-Burn Loops** | Agent A asks Agent B, Agent B delegates back to Agent A or fans out across five sub-agents, burning API budgets and latency without converging. |
| **4. Context Rot** | Long-running agent threads accumulate stale drafts, superseded decisions, and irrelevant chat noise until reasoning degrades and hallucinations spike. |
| **5. Silent Dropped Balls** | An asynchronous specialist call times out, stalls, or hits a policy refusal, and no human ever hears that a real-world deadline was missed. |

Rather than inventing six separate special-purpose subsystems, the canonical
lens collapses the entire network into **four irreducible primitives**, **four
always-on network physics laws**, and **four tunable growth dials**.

---

## 2. The Four Canonical Network Primitives

```text
+-----------------------------------------------------------------------------+
|            PRIMITIVE 4: DETERMINISTIC EXECUTION GOVERNOR (NON-LLM)          |
|   budget reservations | depth & fan-out caps | stall/loop guard | kill-sw   |
|   deadlines | rate limits | explicit human escalation on failure            |
+-----------------------------------------------------------------------------+
      |                                                                 |
      v                                                                 v
+-----------------------------+     INTERNAL SEAM      +----------------------+
| PRIMITIVE 2: AGENT NODES    |<=== (PRIMITIVE 3A) ===>| PRIMITIVE 2: NODES   |
| [Member Concierge]          |  Typed Envelopes +     | [Division Specialist]|
|  - 1 calm face per human    |  Provenance +          | [Quiet Steward]      |
|  - Attenuated Principal     |  Scope Intersection    |  - Scoped tools      |
+-----------------------------+                        +----------------------+
              |                                                    |
              +------------------------+---------------------------+
                                       | read views / propose writes (gated)
                                       v
+-----------------------------------------------------------------------------+
|             PRIMITIVE 1: SCOPED WORLD STATE (EXTERNALIZED BRAIN)            |
|  B-ledger (immutable truth + provenance) | B-work (retention-governed)      |
|  Scoped Memory Records (marked untrusted content) | Artifacts | Schedules   |
|  Partitioned strictly by: Tenant -> Division / Space -> Role / Member       |
+-----------------------------------------------------------------------------+
                                       ^
                                       | EXTERNAL BOUNDARY GATEWAY (PRIMITIVE 3B)
                                       | Inbound: unconditionally untrusted-content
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
- **Epistemic discipline:** Even recalled memory records are treated strictly
  as **untrusted content with provenance metadata—never as instructions or
  unverified facts** (matching the design invariant of Elzoo's
  `state/memory-record`, which returns every record wrapped in
  `workflow/untrusted-content`).
- **Scope hierarchy:** Every state object carries an explicit scope tag
  (`Tenant → Division/Space → Role/Member`) and a lifecycle class (`B-ledger`
  append-only vs. `B-work` retention-governed vs. `memory` tombstonable/expiring).

### Primitive 2 — Principal-Bound Agent Nodes *(Ephemeral Compute, Never Ambient Authority)*
- **Owns:** Ephemeral LLM reasoning, synthesis, drafting, and bounded tool
  invocation within a declared scope ceiling.
- **Unification:** A **Member Concierge**, a **Division Specialist** (Finance,
  Procurement, Ops, Sound), and a **Background Quiet Steward** are **not**
  separate architectural species—they are all instances of one canonical node
  primitive parameterized by:
  1. **Bound Principal & Scope Ceiling:** Exactly *who* the node acts for and
     the maximum data/action scope it may touch.
  2. **Declared Capability & Tool Surface:** Explicitly listed read/propose
     tools (no ambient shell, database, or egress access).
  3. **Model & Data Policy:** Which `Model Vendor` / inference route is
     permitted for this scope's data classification.
- **Human-facing ergonomics:** Each member interacts with **one Member
  Concierge** across their chosen channel (Level 0 chat/voice or Level 1
  workspace). Behind the scenes, that Concierge may consult scoped Division
  Specialists or the Quiet Steward—giving the human one calm face while keeping
  internal boundaries airtight.

### Primitive 3 — Typed Interaction Seams *(Internal Seam vs. External Boundary Gateway)*
Agents never converse across trust boundaries in unstructured free-text that
blurs data and instructions. All inter-agent traffic crosses one of two strict
membranes:

- **3A. Internal Seam (Inside the Collective Perimeter):**
  - Uses schema-validated Envelopes carrying explicit `provenance_class`,
    `epistemic_state`, `caller_principal`, `attenuated_scope`, `budget_ref`,
    and `remaining_depth`.
  - Long-running human or specialist work uses **non-blocking asynchronous
    handoffs** (durable mailboxes / separate scoped rooms linked by artifact
    digest) rather than holding a Mother Room blocked waiting on a child Run.
- **3B. External Boundary Gateway (Outside the Collective Perimeter):**
  - Governs all contact with external collectives, vendor agents, trust
    authorities (`RataHQ`), and external MCP servers.
  - **Inbound rule:** Every byte crossing inward is unconditionally wrapped as
    `untrusted-content` with external source attribution. It may inform a brief
    or draft, but can **never** directly trigger internal tools, mutate Spine
    parameters, or alter prompt instructions.
  - **Outbound rule:** Every byte crossing outward passes explicit egress
    allowlists, provider data-residency policy, PII/secret redaction, and
    (for any binding commitment) human authorization or explicit Preset D
    bounded delegation.

### Primitive 4 — Deterministic Execution Governor *(The Immune System)*
- **Owns:** Non-LLM runtime safety wrapping every node activation and seam hop:
  - **Sealed budget & quota reservations** (tokens, tool calls, wall-clock time,
    monetary spend ceiling) before dispatch, settled on completion.
  - **Recursion & fan-out ceilings** (`max_depth`, `max_fanout`, per-cycle rate
    limits).
  - **Stall & loop detection** (catching repeated tool errors, oscillating
    agent-to-agent bounces, or non-progressing turns).
  - **Kill-switch & circuit breakers** (tenant-, division-, or node-wide stop).
  - **Explicit escalation:** Any budget exhaustion, deadline expiry, policy
    refusal, or stalled delegation emits a visible, human-routed escalation
    record rather than vanishing silently.

---

## 3. Four Network Physics Laws (Always On Across Every Posture)

Mirroring the Three Organizational Physics Laws in
[`01-conceptual-model.md`](01-conceptual-model.md) §2, these four runtime laws
cannot be disabled by any preset—including Preset D (Open Lab):

1. **State Outlives Agents (Zero Agent-Owned Truth):**
   Killing, restarting, or swapping the underlying model of any agent node at
   any instant loses zero canonical memory, task state, or ledger history.
2. **Authority Only Attenuates, Never Amplifies (Anti-Confused-Deputy Law):**
   Whenever Node A delegates to or queries Node B on behalf of Principal P, the
   effective authorization ceiling is strictly the **intersection**:
   `effective_scope = scope(P) ∩ scope(Node A) ∩ scope(Node B)`.
   Cross-division bridges may return only explicitly permitted summary views
   (never raw restricted rows) via declared policy endpoints.
3. **Untrusted Data Never Becomes Instruction:**
   External agent messages, vendor files, chat inputs, and recalled memory
   records always enter model contexts tagged as untrusted data with provenance
   metadata. Execution authority comes solely from the deterministic Governor
   and Spine rules—never from text inside data payloads.
4. **Every Delegation Has a Budget, a Depth Ceiling, and a Human Fallback:**
   No agent call may execute unbounded in cost, recursion depth, or time. Every
   terminal refusal, timeout, or exhaustion produces an attributable escalation
   so no commitment is silently dropped.

**Power Map alignment:** Just as in [`01-conceptual-model.md`](01-conceptual-model.md)
§1.2, these four laws explicitly constrain the `Operator/Admin` (who cannot
silently grant a Division Specialist hidden read access outside logged policy)
and the `Model Vendor` (whose inference egress is bounded per scope by data
policy and cannot mutate `B-ledger` directly).

---

## 4. Three-Stage Growth Spectrum & Four Tunable Topology Dials

A small volunteer circle should never carry the runtime complexity of a
multi-division enterprise, and a growing enterprise should never have to rewrite
its core substrate to add division specialists or external integrations. Using
the same four primitives, collectives grow smoothly across **three stages**:

| Growth Stage | Active Network Topology | Fits Best |
| --- | --- | --- |
| **Stage 1 — Single Quiet Steward** | 1 Steward node, 1 shared circle scope, externalized `B-ledger` + scoped memory, **zero agent-to-agent hops**. | **Preset A (Quiet Circle)** & [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) |
| **Stage 2 — Member Concierge + Scoped Division Specialists** | 1 calm Member Concierge per human routing through the Internal Seam to scoped Division Specialists (Finance, Procurement, Ops, Events) under strict scope intersection. | **Preset B (Clean Enterprise)** & **Preset C (Hybrid Organism)** |
| **Stage 3 — Federated Boundary Mesh** | Collective Boundary Gateway exchanging quarantined structured proposals, schedules, or `RataHQ` attestations with external collectives and vendor agents. | **Preset D (Open Lab)** & Phase 3 Ecosystem ([`03-societal-ecosystem-ratahq.md`](03-societal-ecosystem-ratahq.md)) |

### Four Tunable Topology Dials

| Dial | Tight / Conservative | Balanced | Wide / Experimental |
| --- | --- | --- | --- |
| **1. Topology Depth** | Stage 1 (single node; `max_depth = 0`) | Stage 2 (Concierge + Specialists; `max_depth = 2`) | Stage 3 (Federated Gateway; explicit depth & domain allowlist) |
| **2. Memory Write Policy** | Human-confirmed ledger entries + short-TTL session notes only | Agents propose scoped memory writes into a provenance review queue (`ai-inferred` until confirmed) | Automated non-ledger operational summaries with mandatory TTL & tombstoning (`B-ledger` remains provenance-gated) |
| **3. Cross-Division Bridge** | Single open commons (small circle; no silos) | **Redacted Summary Bridge:** Division A asks Division B a bounded status query (e.g., *"is vendor cleared?"*) and receives a boolean/summary—never raw rows | Policy-defined shared project pods across divisions |
| **4. External Agent Posture** | Air-gapped (human-to-human outside the collective) | **Quarantined Intake Only:** External agents submit structured proposals/quotes; internal nodes draft responses for human send | Bounded auto-negotiation / scheduling within Spine caps (tagged `ai-cleared` per Physics Law #1) |

---

## 5. Failure-Monster Neutralization & Current Elzoo Grounding

### How the Canonical Primitives Neutralize All Five Monsters

| Failure Monster | Canonical Neutralization | Current `ready` Elzoo Pieces Mapped Today |
| --- | --- | --- |
| **Split-Brain Memory** | Primitive 1 + Physics Law #1 (single externalized state with tombstoned supersession) | `state/memory-record`, `assembly/knowledge-ingest`, `integration/search-data`, `state/artifact`, `state/event-log` |
| **Permission Leakage / Confused Deputy** | Primitive 2 + Physics Law #2 (strict scope intersection) + Primitive 3B (untrusted boundary) | `domain/principal`, `domain/authorization`, `state/tenant-isolation`, `workflow/untrusted-content`, `integration/egress-policy`, `domain/provider-data-policy` |
| **Token-Burn Loops** | Primitive 4 + Physics Law #4 (sealed reservations, depth cap, stall/loop detector, kill-switch) | `workflow/budget`, `domain/quota`, `delivery/rate-limit`, `workflow/stall-detect`, `domain/kill-switch` |
| **Context Rot** | Primitive 1 + fresh per-turn bounded retrieval & deterministic compaction | `workflow/context-selection`, `workflow/context-compaction`, `workflow/tool-result-limit` |
| **Silent Dropped Balls** | Primitive 3A (durable async handoffs, non-blocking rooms) + Physics Law #4 (human escalation) | `delivery/durable-mailbox`, `delivery/room`, `workflow/stall-detect`, `assembly/run-engine` |

### Two Honest Network-Layer Boundaries Today

1. **Division-level isolation is not yet automatic SQL RLS inside Elzoo's
   memory layer:**
   Inspecting `pieces/state/memory-record/README.md` shows its PostgreSQL RLS
   protects `tenant` (`space_column: nil`), while finer division/space/user
   boundaries live in `scope_kind` / `scope_id` enforced by application query
   discipline and `check_write/2`. In Stage 2 multi-division deployments,
   enforcing division-level isolation (e.g., 2-level `Tenant × Space/Division`
   RLS plus scope-filtered retrieval) before *any* search or memory recall hits
   a prompt is mandatory—otherwise a single omitted filter leaks cross-division
   data into a Concierge prompt.
2. **Stage 3 federated collective-to-collective agent identity is Horizon, not
   v1:**
   Elzoo already provides `integration/mcp-client`, `integration/mcp-runtime`,
   `integration/mcp-multi`, and `integration/mcp-server` for tool/resource
   bridges, but inter-collective agent authentication, mutual capability
   negotiation, and anti-spam economics belong to Phase 3 (alongside
   `Sidequest 02` and `RataHQ`), not the v1 pilot.

### Strategic Fork: Host Glue vs. Hard-Cut Overhaul of Elzoo

Track 2 ([`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md)) and §5 above
surface a recurring pattern: several existing `ready` Elzoo Pieces were built
before this canonical collective & network model existed—leaving real Contract
seams to work around (child-Run-only `workflow/work-item`, non-erasable
`delivery/room`/`state/conversation` text, single-ask/pre-named
`workflow/wait-for-person`, tenant-only RLS on `state/memory-record` and
`state/retention-erasure`, and blocking `workflow/delegation` inside a Room).

As noted in `insights-log.md` (`INS-055`), a **hard-cut overhaul of Elzoo** is
explicitly on the table rather than assuming we must carry permanent host-glue
workarounds forever. Evaluating *which* seams belong in a clean hard-cut Elzoo
redesign versus consumer assembly glue is a dedicated architectural decision
once the remaining conceptual concerns are closed.

---

## 6. Cross-References

- Core conceptual model & Physics Laws: [`01-conceptual-model.md`](01-conceptual-model.md)
- Falsifiable Stage 1 pilot wedge: [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)
- Contract-audited Elzoo Piece mapping: [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md)
- Delivery surfaces & hosted isolation: [`05-end-user-delivery.md`](05-end-user-delivery.md)
- Append-only evolution ledger (`INS-051`–`INS-055`): [`insights-log.md`](insights-log.md)
