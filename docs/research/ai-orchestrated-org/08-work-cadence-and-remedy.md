# Track 6 — Canonical Work, Cadence, Contestability & Exchange Kernels

Status: Working conceptual architecture (**v0.1**, 2026-12-11). Pre-implementation
research closing the remaining structural gaps exposed during holistic
canonical audit—applying the same **Canonical Core + Pluggable Presets**
pattern to work shapes, dispute/remedy loops, and resource/exchange modes.

**Grounding note:** Everything in this document is pre-implementation
conceptual design—not an Elzoo Piece, Contract, proof, type check, test, or
runtime benchmark. Adding these canonical kernels clarifies interface
boundaries across Presets A–D and does **not** expand the narrow scope of
[`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md).

---

## 1. Work, Goals & Cadence Kernel (The "What & When" Layer)

Earlier drafts left recurring monthly gatherings (`Sim 01`), ad-hoc purchase
orders (`Sim 02`), annual public budgets (`Sim 03`), and `Real Needs`
(`03-societal-ecosystem-ratahq.md`) as separate ad-hoc patterns while deferring
heavy enterprise compilers (such as Zachman or full ERP modeling).

Rather than building a bloated taxonomy—or forcing every collective into rigid
tickets or OKR trees—all operational shapes compile onto **four tiny Work
Primitives**:

| Primitive | Role in the Runtime | Key Design Discipline |
| --- | --- | --- |
| **1. `Intent / Horizon`** *(Optional)* | Parent mission, quarterly objective, or annual budget line that gives meaning to child commitments. | **Strictly optional (`nil` allowed):** a grassroots circle never has to manufacture corporate OKR trees just to schedule Friday sound setup. |
| **2. `Work Unit / Commitment`** | One concrete deliverable, event, decision packet, or operational case. | **The attachment point:** every `Work Unit` binds one Track 5 Accountability + Decision Preset ([`07-accountability-frameworks.md`](07-accountability-frameworks.md)) and one Exchange Mode (§3). |
| **3. `Cadence / Trigger`** | When and why a `Work Unit` spawns: *one-off*, *recurring calendar/ritual* (explicit local IANA timezone), or *event/threshold-triggered* (e.g., PO above threshold, delivery arrival). | Shifting a recurring event date atomically shifts or cancels its child checkpoints (closing `state/scheduler` Caveat 6 in [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md)). |
| **4. `Checkpoints & Cutoffs`** | Ordered time gates attached to a `Work Unit`: prep nudge (`T-7d`), `BACKUP` failover trigger (`T-48h`), graceful scale-down cutoff (`T-24h`), completion deadline, and post-close verification/Candlelight snapshot. | Cutoffs always produce a **deterministic state transition** (promote `BACKUP`, scale down gracefully, or escalate to Sponsor)—never silent drift. |

### Ready-to-Use Pluggable Work-Shape Presets

| Work-Shape Preset | Uses `Intent`? | Typical `Cadence / Trigger` | Pairs Naturally With (Track 5) | Target Context |
| --- | --- | --- | --- | --- |
| **Circle Ritual** *(v1 Pilot)* | Optional theme | Recurring monthly/weekly (local TZ) | Quiet *Amanah* / CRIB + Timeboxed *Musyawarah* | Volunteer circles, *Sinau Bareng*, *Gotong Royong* |
| **Kanban / Sprint** | Optional epic | Continuous pull or fixed 1–2w sprint | MOCHA or RASCI + Single Decider / Consent | Product, engineering, ops teams |
| **OKR / Rocks Cascade** | Required quarterly parent | Quarterly review + weekly/biweekly check-in | DACI (goals) + MOCHA (key results) | Goal-aligned SMEs and scaling orgs |
| **Case / Approval Queue** | Budget / policy line | Event-triggered (incoming PO, vendor, contract) | RAPID + RACI-VS + `M-of-N` Dual-Control | Procurement, legal review, finance |
| **Annual Public Budget Cycle** | Statutory budget line (*RAB*) | Annual cycle + tranche/milestone triggers | RAPID + `VERIFY` (physical witness) + Quorum Vote | Village *APBDes* / municipal transparency |

*(Heavy architectural completeness compilers such as Zachman or full ERP
modeling remain **Deferred Horizon**.)*

---

## 2. Canonical Contestability & Remedy Kernel (Making Working Principle 3 Executable)

Working Principle 3 ([`01-conceptual-model.md`](01-conceptual-model.md) §3) and
Track 3 Level 0 governance parity ([`05-end-user-delivery.md`](05-end-user-delivery.md)
§2) guarantee every affected person a timely route to see, contest, and obtain
human remedy for an automated output, flag, hold, or erroneous record. To turn
that principle from a slogan into an enforceable mechanism across both Level 0
(chat/voice) and Level 1 (workspace), every dispute runs through **one 4-step
canonical kernel**:

```text
  [1. RAISE DISPUTE]          [2. SCOPED FREEZE & LEGAL HOLD]
  Affected person (incl.      • Tag record epistemic_state = `disputed`
  offboarded disputant)  ───► • Apply retention legal hold on linked B-work
  flags record / omission     • Pause automated reliance (scoped against DoS!)
  via Level 0 or Level 1                  │
                                          ▼
  [4. ATTRIBUTED RESOLUTION]  [3. ROUTE TO INDEPENDENT RESOLVER]
  • Append-only B-ledger  ◄───• Deterministic conflict check:
    `corrected` or `upheld`     resolver ≠ accused AND resolver ≠ primary actor
  • Human rationale +         • If conflicted → auto-route to named alternate
    signed receipt to both    • If no independent anchor → honest visibility-only
```

### Key Safeguards Against Both Abuse of Power and Dispute-Spam DoS

1. **Level 0 & Post-Offboarding Access:** A worker or volunteer can trigger a
   dispute directly from chat/voice (getting an immediate signed dispute
   receipt) and retains a bounded, documented contestability channel for
   disputed `B-ledger` attributions even after routine `B-work` access is
   revoked at offboarding.
2. **Scoped Freeze (Preventing Denial-of-Service by Malicious Disputes):**
   - Raising a dispute **always** immediately tags the record `disputed` in
     views/briefs, blocks automated downstream actions that rely on that
     attribution, and places a **legal hold** pausing scheduled `B-work`
     deletion of the supporting scratchpad/brief.
   - However, **halting an external third-party payment or operational release**
     cannot be triggered indefinitely by an arbitrary unverified party: payment
     or contract freezes require either a declared `VETO`/`VERIFY` role or a
     short, fixed escalation SLA (e.g., 24–72h) to the independent resolver so
     bad-faith dispute spam cannot paralyze collective operations.
3. **Recusal & No-Anchor Honesty (Working Principle 5):**
   - If the accused party *is* the default Manager or `Tenant Steward Admin`,
     the deterministic router automatically skips them and escalates to the
     declared alternate or External Anchor.
   - If a collective has **no independent external resolver** configured (e.g.,
     a small founder-owned business), the kernel **still records the `disputed`
     tag and issues a signed receipt**, while explicitly disclosing: *"No
     independent resolver configured—dispute logged for visibility only."* It
     never simulates institutional protection that does not exist.

### Ready-to-Use Pluggable Resolver Presets

| Resolver Preset | Primary Resolver | Alternate / Escalation | Fits Best |
| --- | --- | --- | --- |
| **Peer *Tabayyun* / Elder Pair** | Rotating neutral circle steward pair (`≠ disputant`, `≠ primary actor`) | Full circle gathering (*Musyawarah*) | **Preset A** (Quiet Circle / *Sinau Bareng*) |
| **Skip-Level & External Audit Counsel** | Skip-level executive / HR-independent panel (with explicit conflict recusal) | Named funded External Audit Counsel / Board Audit Committee (plus statutory labor/data regulator outside software) | **Preset B** (Clean Enterprise) |
| **Statutory Civic Oversight** | Village **BPD** / *Musdes* open forum (subject to Review 03 BPD-capture & retaliation limits) | *Inspektorat Daerah* / statutory civic channels outside the collective | **Preset C** (Hybrid Organism / Village *Desa*) |
| **Neutral Cooperative Arbitrator** | Independent cooperative / multi-collective mediation panel (operating under neutral `application_id`) | Statutory mediation / court | **Sidequest 02** / Phase 3 Ecosystem |

---

## 3. Unified Resource & Exchange Mode Presets

Across [`01-conceptual-model.md`](01-conceptual-model.md),
[`03-societal-ecosystem-ratahq.md`](03-societal-ecosystem-ratahq.md),
[`05-end-user-delivery.md`](05-end-user-delivery.md), and Simulations 01–03,
collectives handle resources under four distinct control regimes. Expressing
them as a single pluggable **Exchange Mode Preset** attached to each `Work Unit`
keeps financial controls crisp without forcing commercial procurement rules
onto volunteer circles:

| Exchange Mode Preset | Money / Value Flow | Mandatory Control Floor | Typical Pairing |
| --- | --- | --- | --- |
| **1. Pure Mutual Aid / *Swadaya*** | Zero money movement (time, gear sharing, hospitality). | Invitational claim, `BACKUP`, scale-down cutoff; optional `VERIFY` for borrowed equipment. | Preset A — **v1 Pilot default** |
| **2. Shared Commons *Kas* / *Urunan*** | Community petty cash / voluntary contributions. | **2-person distinct-principal confirmation (`VERIFY ≠ cash handler`)** + public dated Candlelight reconciliation card. | Preset A (Phase 2+) & Preset C communal branch |
| **3. Commercial Fiduciary Exchange** | Vendor POs, invoices, payroll, contracts. | **Blind Receiving + 3-way match**, RAPID `VETO` gates (Legal/Finance), human-originated rationale on material thresholds, dual-control Protected Parameters. | Preset B (Clean Enterprise) |
| **4. Statutory Treasury Coexistence** | Public funds disbursed by mandatory external government systems (e.g., Siskeudes). | Pre-disbursement transparency (public itemized budget), rotating independent physical witness (`VERIFY` + geotagged receipt photos), **explicitly never claiming payout-blocking hooks over external statutory software**. | Preset C public-fund branch |

---

## 4. Strict Sequencing Boundary (Zero v1 Pilot Bloat)

| Scope Tier | What Turns ON | What Stays OFF |
| --- | --- | --- |
| **v1 Pilot Wedge** ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)) | **Circle Ritual** (1 recurring handoff) + **Quiet *Amanah*** (1-of-N claim + `BACKUP` + cutoff) + **Pure Mutual Aid** (no cash) + basic `disputed` tagging & *Tabayyun* route. | OKRs, Kanban, Case Queues, money/kas, Blind Receiving, external arbitration, Stage 2–3 multi-agent networks, `RataHQ`. |
| **Phase 2 (Active v1 Architecture)** | Shared *Kas* (2-person confirm), Commercial Procurement (Case Queue + RAPID + Blind Receiving), Statutory Coexistence, Stage 2 Concierge + Division Specialists. | Federated Stage 3 external agents, `RataHQ` cross-app passports, Plane 1 personal vaults, Schrödinger escrow. |
| **Phase 3 / Deferred Horizon** | Cross-collective federation, `Sidequest 02` commons + neutral cooperative arbitration, `RataHQ` integration, Plane 1 vaults & Plane 3 autonomous RSI. | Always precondition- and anchor-gated (Working Principle 5). |

---

## 5. Cross-References

- Core conceptual model, Physics Laws & Working Principles: [`01-conceptual-model.md`](01-conceptual-model.md)
- Narrow falsifiable pilot: [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)
- Societal Capability–Contribution–Trust loop: [`03-societal-ecosystem-ratahq.md`](03-societal-ecosystem-ratahq.md)
- Delivery surfaces & Jurisdiction Presets: [`05-end-user-delivery.md`](05-end-user-delivery.md)
- AI Network Topology & Physics Laws: [`06-ai-network-topology.md`](06-ai-network-topology.md)
- Accountability Kernel & Decision Aggregation Presets: [`07-accountability-frameworks.md`](07-accountability-frameworks.md)
- Append-only evolution ledger (`INS-059`–`INS-062`): [`insights-log.md`](insights-log.md)
