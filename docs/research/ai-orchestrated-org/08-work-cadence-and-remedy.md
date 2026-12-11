# Track 6 — Canonical Work, Cadence, Contestability & Exchange Kernels

Status: Hardened conceptual architecture (**v0.2** — Hardened against Review 04
[`reviews/04-carbon-high-tracks4-6-critique.md`](reviews/04-carbon-high-tracks4-6-critique.md),
2026-12-11). Pre-implementation research applying the **Canonical Core +
Pluggable Presets** lens to work shapes, dispute/remedy loops, and
resource/exchange modes.

**Scope & grounding note:** Everything in this document is pre-implementation
conceptual design—not an Elzoo Piece, Contract, proof, type check, test, or
runtime benchmark. **Only the Preset A Circle Ritual (`T-7d` nudge, `T-48h`
hard scale-down cutoff, `T-24h` pre-event Candlelight card, Pure Mutual Aid,
and basic `disputed` tagging)** is active in
[`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md). All enterprise work-shape,
exchange, and resolver presets below are frozen in **Phase 2+ Post-Pilot
Candidate Scope**.

---

## 1. Work, Goals & Cadence Kernel (The "What & When" Layer)

Rather than building heavy enterprise compilers (Zachman / full ERP modeling)
or forcing volunteer circles into rigid tickets or OKR trees, all operational
shapes compile onto **four tiny Work Primitives**:

| Primitive | Role in the Runtime | Key Design Discipline |
| --- | --- | --- |
| **1. `Intent / Horizon`** *(Optional)* | Parent mission, quarterly objective, or annual budget line that gives meaning to child commitments. | **Strictly optional (`nil` allowed):** a grassroots circle never manufactures OKR trees just to coordinate Friday sound setup. |
| **2. `Work Unit / Commitment`** | One concrete deliverable, event, decision packet, or operational case. | **The attachment point:** binds one Track 5 Accountability + Decision Preset ([`07-accountability-frameworks.md`](07-accountability-frameworks.md)) and one Exchange Mode (§3). |
| **3. `Cadence / Trigger`** | When and why a `Work Unit` spawns: *one-off*, *recurring calendar/ritual* (explicit local IANA timezone), or *event/threshold-triggered*. | **Atomic Rescheduling + Revision Fencing (Reviews 04–05):** Material fields are defined deterministically (in Stage 1: `{date, time, venue, gear_requirement}`; typo edits do not bump revision). A material shift **before `T-48h`** increments **`revision + 1`**, marks prior claims/votes **`:superseded`**, omits any past-clock checkpoints (`state/scheduler` refuses past `{:at, instant}`), and re-confirms explicitly. A material shift or withdrawal **inside `T-48h`** defaults to the agreed acoustic scale-down unless explicitly reconfirmed for the new `revision` and communicated to offline card holders (`02-v1-pilot-wedge.md` §4). |
| **4. `Checkpoints & Cutoffs`** | Ordered time gates attached to a `Work Unit` (scheduled with `{:queue, n}` catch-up for cutoff/card jobs and fenced by `{event_id, revision}`). | **Preset A Circle Ritual sequence (governed by `02-v1-pilot-wedge.md` §4):** `T-7d` nudge (guarded so undelivered invites alert Maintainer/Scribe rather than silently scaling down!) → **`T-48h` hard guilt-free scale-down cutoff** (`system-recorded` provenance) → provisional contact-free **Candlelight** card at confirmation + refreshed at **`T-24h`** → Event Night (**post-confirmation `BACKUP` failover strictly if a confirmed steward drops out**) → post-event reconciliation. |

### Ready-to-Use Pluggable Work-Shape Presets

| Work-Shape Preset | Scope Tier | Uses `Intent`? | Typical `Cadence / Trigger` | Pairs Naturally With (Track 5) |
| --- | --- | --- | --- | --- |
| **Circle Ritual** | **Active v1 Pilot** | Optional theme | Recurring monthly/weekly (local TZ) | Quiet *Amanah* (`T-48h` cutoff + `T-24h` pre-event Candlelight) |
| **Kanban / Sprint** | Phase 2+ | Optional epic | Continuous pull or fixed 1–2w sprint | MOCHA or RASCI + Single Decider / Consent |
| **OKR / Rocks Cascade** | Phase 2+ | Required quarterly parent | Quarterly review + weekly check-in | DACI (goals) + MOCHA (key results) |
| **Case / Approval Queue** | Phase 2+ | Budget / policy line | Event-triggered (PO, vendor, contract) | RAPID (`HARD_VETO`) + RACI-VS + `M-of-N` Dual-Control |
| **Annual Public Budget Cycle** | Phase 2+ | Statutory budget line (*RAB*) | Annual cycle + tranche triggers | RAPID + rotating `VERIFY` witness + Quorum Vote |

*(Heavy architectural completeness compilers such as Zachman or full ERP
modeling remain **Deferred Horizon**.)*

---

## 2. Canonical Contestability & Remedy Kernel (Making Working Principle 3 Executable)

Working Principle 3 ([`01-conceptual-model.md`](01-conceptual-model.md) §3) and
Track 3 Level 0 governance parity ([`05-end-user-delivery.md`](05-end-user-delivery.md)
§2) guarantee every affected person a timely route to see, contest, and obtain
human remedy for an automated output, flag, hold, or erroneous record. Every
dispute runs through **one 4-step canonical kernel**:

```text
  [1. RAISE DISPUTE]          [2. SCOPED FREEZE & BOUNDED HOLD]
  Affected person flags       • Tag record epistemic_state = `disputed`
  record / omission via  ───► • Bounded legal hold on THAT item's metadata
  Level 0/1 or Receipt-Bound    & brief snapshot (never peers' broad B-work)
  Offboarding Dispute Token   • Role-gated payment freeze (see Safeguard #2)
                                          │
                                          ▼
  [4. ATTRIBUTED RESOLUTION]  [3. ROUTE TO INDEPENDENT RESOLVER]
  • Append-only B-ledger: ◄───• Deterministic conflict check:
    epistemic `corrected` or    resolver ≠ accused AND resolver ≠ primary actor
    `verified` (`dispute_     • Conflicted Manager / Tenant Admin -> alternate
    outcome: upheld`)         • No independent anchor -> visibility-only notice
```

### Hardened Safeguards Against Both Power Abuse and Dispute-Spam DoS (Reviews 04–05)

1. **Post-Offboarding Dispute Capability Token *(Phase 2+)*:**
   At offboarding, revoking the departed member's `Elzoo.Principal`
   (`revoked_ids` / `auth_epoch`) immediately revokes all operational and
   `B-work` access—and **never leaves a departed phone handle active** (which
   would expose internal dispute packets to strangers after 60–90 day prepaid
   SIM recycling, *kartu hangus*). Instead, Phase 2+ offboarding packets issue
   a **separate, non-phone-assumed, receipt-bound Dispute Capability Token**
   delivered out-of-band (printed/exported receipt or non-phone web link, not
   over the untrusted phone SIM), bounded by **fixed expiry, revocability,
   rate limits**, and scoped either to `{tenant, subject_token_ref,
   ledger_entry_id}` or `{tenant, subject_token_ref, period}` (supporting
   omission disputes while surviving subject PII erasure via opaque token ref).
2. **Explicit Payment-Freeze, v1 Non-Blocking & SLA Semantics (Reviews 04–05):**
   - **v1 Pilot (`02-v1-pilot-wedge.md` §5):** Basic `disputed` tagging marks
     the entry visibly and alerts the neutral steward pair privately for
     *Tabayyun* **without halting the `T-48h` cutoff or `T-24h` Candlelight
     card export** (preventing unguarded v1 DoS!).
   - **Authorized `VETO` / `VERIFY` dispute on an uncommitted internal payout
     *(Phase 2+)*:** **Fails closed**—payout stays held until cleared by the
     independent resolver. Missing the primary resolver SLA (e.g., 24–72h)
     **never silently releases funds**; it automatically escalates to the named
     alternate or Board Audit Committee.
   - **Non-`VETO` / Non-`VERIFY` dispute on an external third-party payout
     *(Phase 2+)*:** Does **not** unilaterally block disbursement; instead it
     tags the record `disputed` and dispatches an expedited mandatory review
     alert to `DECIDE` and `VERIFY`.
   - **Personal attribution / rationale / flag disputes *(Phase 2+)*:** Tag the
     record `disputed` and pause automated downstream actions relying on that
     attribution.
3. **Bounded Legal Hold & Statutory Erasure Precedence (`UU PDP`):**
   Unilateral dispute holds freeze deletion **only** of the disputed item's own
   metadata and brief snapshot for a finite `max_hold_days` review window
   (renewable only by the independent resolver or legal counsel)—never freezing
   unrelated peers' Layer 2 `B-work` scratchpads. Where a third party's
   statutory erasure request (e.g., UU PDP) collides with an active legal hold,
   **human legal counsel—not automated `state/retention-erasure` `erase/2`—
   adjudicates the statutory exception**.
4. **Two-Tier `Operator/Admin`, External Vendors & No-Anchor Honesty:**
   - Automatic conflict recusal routes around implicated `Manager` and `Tenant
     Steward Admin` actors to the named alternate or External Anchor.
   - Consistent with [`05-end-user-delivery.md`](05-end-user-delivery.md) §3.1
     and [`06-ai-network-topology.md`](06-ai-network-topology.md) §3, software
     recusal **cannot override a compromised `Platform SaaS Operator` or
     external `Model Vendor` / `Speech Vendor` / `Channel Platform`**—disputes
     implicating external providers rely on contractual/statutory channels
     outside the app, disclosed plainly under Physics Law 2.
   - Where a collective has **no independent resolver** configured, the kernel
     still tags the record `disputed` and issues a signed receipt while stating
     explicitly: *"No independent resolver configured—dispute logged for
     visibility only."*

### Ready-to-Use Pluggable Resolver Presets

| Resolver Preset | Scope Tier | Primary Resolver | Alternate / Escalation |
| --- | --- | --- | --- |
| **Peer *Tabayyun* / Elder Pair** | **Active v1 Pilot** *(light)* | Rotating neutral circle steward pair (`≠ disputant`, `≠ primary actor`) | Informal in-person circle conversation *(formal Timeboxed Musyawarah aggregation is Phase 2+)* |
| **Skip-Level & External Audit Counsel** | Phase 2+ | Skip-level executive / HR-independent panel (with recusal) | Named funded External Audit Counsel / Board Audit Committee (plus statutory labor/data regulator outside software) |
| **Statutory Civic Oversight** | Phase 2+ | Village **BPD** / *Musdes* open forum (subject to Review 03 BPD-capture & retaliation limits) | *Inspektorat Daerah* / statutory civic channels outside the collective |
| **Neutral Cooperative Arbitrator** | Deferred Horizon | Independent cooperative mediation panel (neutral `application_id`) | Statutory mediation / court |

---

## 3. Unified Resource & Exchange Mode Presets

Every `Work Unit` attaches one pluggable **Exchange Mode Preset** setting its
mandatory control floor:

| Exchange Mode Preset | Scope Tier | Money / Value Flow | Mandatory Control Floor |
| --- | --- | --- | --- |
| **1. Pure Mutual Aid / *Swadaya*** | **Active v1 Pilot** | Zero money movement (time, gear sharing, hospitality). | 1-of-N invitational claim, `T-48h` scale-down cutoff, `T-24h` pre-event Candlelight card, Event-Night `BACKUP` for confirmed no-show. |
| **2. Shared Commons *Kas* / *Urunan*** | Phase 2+ | Community petty cash / voluntary contributions. | **2-person distinct-principal confirmation (`VERIFY ≠ cash handler`)** + public dated Candlelight reconciliation card. |
| **3. Commercial Fiduciary Exchange** | Phase 2+ | Vendor POs, invoices, payroll, contracts. | **Blind Receiving + 3-way match**, RAPID `HARD_VETO` gates (Legal/Finance), human-originated rationale on material thresholds, dual-control Protected Parameters. |
| **4. Statutory Treasury Coexistence** | Phase 2+ | Public funds disbursed by mandatory external government systems (e.g., Siskeudes). | Pre-disbursement transparency (public itemized budget), rotating independent physical witness (`VERIFY` + geotagged receipt photos), **explicitly never claiming payout-blocking hooks over external statutory software**. |

---

## 4. Strict Sequencing Boundary (Frozen Research Baseline)

| Scope Tier | What Turns ON | What Stays Frozen / OFF |
| --- | --- | --- |
| **v1 Pilot Wedge** ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)) | **Circle Ritual** (`T-7d` nudge, `T-48h` scale-down, `T-24h` pre-event Candlelight) + **Quiet *Amanah*** (1-of-N claim + Event-Night backup) + **Pure Mutual Aid** (zero cash) + basic `disputed` tagging & *Tabayyun* route. | OKRs, Kanban, Case Queues, Annual Public Budgets, money/*kas*, Blind Receiving, Stage 2–3 networks, RAPID/DACI/MOCHA/CRIB/Consent/Lazy Consensus, `RataHQ`. |
| **Phase 2+ Post-Pilot Candidate** | Shared *Kas* (2-person confirm), Commercial Procurement (Case Queue + RAPID `HARD_VETO` + Blind Receiving), Statutory Coexistence, Stage 2 Concierge + deterministic Cross-Division Summary Endpoints, Receipt-Bound Offboarding Dispute Tokens. | Federated Stage 3 external agents, `RataHQ` cross-app passports, Plane 1 personal vaults, Schrödinger escrow. |
| **Deferred Horizon** | Cross-collective federation, `Sidequest 02` commons + neutral cooperative arbitration, `RataHQ` integration, Plane 1 vaults & Plane 3 autonomous RSI. | Always precondition- and anchor-gated (Working Principle 5). |

---

## 5. Cross-References

- Core conceptual model, Physics Laws & frozen 3-tier scope: [`01-conceptual-model.md`](01-conceptual-model.md)
- Narrow falsifiable pilot: [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)
- Societal Capability–Contribution–Trust loop: [`03-societal-ecosystem-ratahq.md`](03-societal-ecosystem-ratahq.md)
- Delivery surfaces, Two-Tier `Operator/Admin` & Indonesia Field Preset: [`05-end-user-delivery.md`](05-end-user-delivery.md)
- AI Network Topology & Contract-audited Elzoo limits: [`06-ai-network-topology.md`](06-ai-network-topology.md)
- Accountability Kernel, `HARD_VETO` & Decision Aggregation Presets: [`07-accountability-frameworks.md`](07-accountability-frameworks.md)
- Review 04 cold-read critique: [`reviews/04-carbon-high-tracks4-6-critique.md`](reviews/04-carbon-high-tracks4-6-critique.md)
- Append-only evolution ledger (`INS-059`–`INS-067`): [`insights-log.md`](insights-log.md)
