# Track 5 — Canonical Accountability Kernel & Pluggable Responsibility Frameworks

Status: Hardened conceptual architecture (**v0.4** — Hardened against Review 04
[`reviews/04-carbon-high-tracks4-6-critique.md`](reviews/04-carbon-high-tracks4-6-critique.md)
and aligned with [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) v0.10 &
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.5,
2026-12-11). Pre-implementation research applying the **Canonical Core +
Pluggable Presets** lens to human and AI role accountability inside an
AI-Orchestrated Human Collective.

**Scope & grounding note:** Everything in this document is pre-implementation
conceptual design—not an Elzoo Piece, Contract, proof, type check, test, or
runtime benchmark. **Only the Preset A Quiet *Amanah* 1-of-N handoff +
post-confirmation Event-Night backup** is active in
[`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.7 (via policy-neutral
15-command `workflow/human-commitment` outside open Runs). All other framework presets
(RACI, RASCI/RACI-VS, DACI, RAPID, MOCHA, CRIB) and multi-person Decision
Aggregation presets (Consent, Quorum Vote, Lazy Consensus) are frozen in
**Phase 2+ Post-Pilot Candidate Scope (`Milestone 5`)**.

---

## 1. Why Responsibility Frameworks Must Be Pluggable & Executable

In traditional organizations, responsibility matrices (RACI, RASCI, RACI-VS,
DACI, RAPID, MOCHA, CRIB) live as static spreadsheet columns that go stale
within weeks. In an **AI-orchestrated collective**, a responsibility framework
is **executable choreography**: it instructs the Quiet Steward *who* to prompt,
*in what order*, *who can block*, *who must independently verify*, and *who
catches the handoff* when someone is unavailable.

Forcing one acronym across an entire organization fails in practice:
- **Decisions** need crisp drivers, blocking vetoes, and accountable deciders
  (**DACI** or **RAPID**).
- **Project & routine delegation** needs clear separation between manager,
  day-to-day owner, helpers, and sign-off (**MOCHA**, **RACI**, or
  **RASCI/RACI-VS**).
- **Operational shifts** need contracted standby failover (**CRIB**), while
  **volunteer circles** need guilt-free invitational claims with hard
  scale-down cutoffs (**Quiet *Amanah***).

Rather than hardcoding any single management acronym, the substrate defines
**one tiny Canonical Accountability Kernel** onto which every standard (or
custom) framework compiles cleanly, even **mixed per work type inside the same
collective**.

---

## 2. The Canonical Accountability Kernel (9 Atomic Verbs + Escalation Binding)

Every role across RACI, RASCI, RACI-VS, DACI, RAPID, MOCHA, CRIB, and
grassroots *Amanah / Gotong Royong* reduces without loss to **nine orthogonal
runtime verbs** plus one structural **Escalation / Sponsor** binding:

| Atomic Verb | Runtime Meaning (What the Orchestrator Does) | AI Eligibility Under Safe Defaults (Presets A–C) |
| --- | --- | --- |
| **`DRIVE`** | Assembles the brief/packet, gathers inputs, and moves the item toward decision or close. | **Eligible as Facilitator** (drafting, nudging, chasing) while a human retains named ownership where accountability applies. |
| **`PERFORM`** | Executes the actual work or real-world action. | **Reversible / non-binding digital drafting & preparation only** under Safe Defaults. Any external or state-mutating digital execution requires an explicit human `DECIDE` or `VERIFY` gate *(AI may never execute unguarded mutating `PERFORM` in gate-less presets such as `CRIB`)*; never human physical/social duties. |
| **`ASSIST`** | Supplies resources or supports `PERFORM` without owning primary completion. | **Eligible** — maps directly to Layer 2 Child Helper (`B-work`). |
| **`INPUT`** | Non-blocking expertise, facts, or perspective solicited *before* commitment or completion. | **Eligible (advisory only)** — strictly tagged `ai-inferred` (*Clay, never Verdicts*). |
| **`VETO`** | **Blocking pre-decision gate**, split into **`HARD_VETO`** *(non-overridable)* and **`ESCALATABLE_OBJECTION`** *(dual-control override only)* (§4). | **May raise an advisory flag; NEVER clear a gate** (Working Principle 3). |
| **`DECIDE`** | Binding authorization or final sign-off (carries human-originated rationale when material; resolves via a pluggable **Decision Aggregation Preset**, §4). | **Not eligible** in Presets A–C; allowed **only** in Preset D explicit opt-in tagged `ai-cleared`. |
| **`VERIFY`** | Independent check that claimed reality matches ground truth (supports `verifier ≠ performer` segregation of duties). | **Not eligible** *(deterministic rule/data checks belong to Deterministic Algorithms per [`01-conceptual-model.md`](01-conceptual-model.md) §1, never probabilistic AI; physical/money attestations must be human)*. |
| **`BACKUP`** | Pre-bound standby alternate for post-confirmation no-show failover (Preset A) or contracted shift/on-call decline/timeout failover (CRIB). | **Not eligible** for human commitments. |
| **`OBSERVE`** | Receives outcome summary, receipt, or Candlelight card; zero blocking power. | **Eligible** (scoped memory/digest indexing). |

### Structural Binding: Escalation, Sponsor & Timeout Policy
Every commitment or decision instance also declares its **Sponsor / Escalation
Target** and its **Silence / Timeout Rule**:
- **Silence never auto-assigns a human** and **never silently clears a `VETO`
  or `DECIDE`** (except where an explicit low-stakes **Lazy Consensus** preset
  is permitted under §4 with verified delivery receipts).
- **Crucial Preset A vs. CRIB Distinction (Review 04 Fix):**
  - In **Quiet *Amanah*** (Preset A volunteer circles), an **unclaimed open
    1-of-N invitation** NEVER auto-routes to a pre-named `Cadangan` (which
    would re-introduce *pekewuh* guilt-shaming on one known volunteer); instead
    it hits the **`T-48h` hard guilt-free scale-down cutoff** (*acoustic
    circle*). `Cadangan` (`BACKUP`) in Preset A activates **strictly for
    post-confirmation Event-Night no-show** of an already-confirmed steward.
  - In **CRIB** (contracted operational shifts / on-call), pre-assigned
    `BACKUP` failover on decline or timeout *is* an explicit operational duty.

---

## 3. Ready-to-Use Pluggable Framework Presets *(Phase 2+ except Quiet Amanah)*

Each pluggable framework is strictly declarative—defining **(1) human-readable
role labels mapped onto the 9 atomic verbs**, **(2) compile-time cardinality
and separation-of-duties rules**, and **(3) prompting sequence**:

| Preset | Scope Tier | Verb Mapping | Built-in Deterministic Guardrails |
| --- | --- | --- | --- |
| **Quiet *Amanah*** *(Preset A default)* | **Active v1 Pilot** *(Amanah + Backup subset only)* | `Amanah` → `PERFORM` *(v1)*<br>`Cadangan` → `BACKUP` *(v1: explicit acceptance; post-confirm no-show only)*<br>`Saksi` → `VERIFY` *(Phase 2+)*<br>`Musyawarah` → `INPUT`/`DECIDE` *(Phase 2+)*<br>`Jamaah` → `OBSERVE` *(v1)* | Invitational 1-of-N claim (silence never assigns); **`T-48h` hard scale-down cutoff** on unclaimed invites (guarded against undelivered `T-7d` dispatch); `Saksi ≠ Amanah` on *kas* (Phase 2+). |
| **RACI** | Phase 2+ | `R` → `PERFORM`<br>`A` → `DECIDE` (+ Sponsor)<br>`C` → `INPUT`<br>`I` → `OBSERVE` | Exactly `1 DECIDE`; `≥ 1 PERFORM`; optional `DECIDE ≠ PERFORM` in fiduciary mode. |
| **RASCI / RACI-VS** | Phase 2+ | RACI + `S` → `ASSIST`<br>RACI-VS adds `V` → `VERIFY`, `S` → `DECIDE` (Signatory) | `VERIFY ≠ PERFORM`; **`VERIFY ≠ DECIDE` mandatory** in fiduciary mode; rotating/randomized `VERIFY` peer selection when $N \ge 4$ (preventing 2-person reciprocal rings). |
| **DACI** | Phase 2+ | `D` → `DRIVE`<br>`A` → `DECIDE`<br>`C` → `INPUT`<br>`I` → `OBSERVE` | Exactly `1 DRIVE` and `1 DECIDE` (separates pushing the process from making the call). |
| **RAPID** | Phase 2+ | `R` → `DRIVE` (Recommend)<br>`A` → `VETO` (`HARD_VETO` or `ESCALATABLE_OBJECTION`)<br>`P` → `PERFORM`<br>`I` → `INPUT`<br>`D` → `DECIDE` | Exactly `1 DECIDE`; **`Sponsor ≠ DECIDE` and `Sponsor ≠ DRIVE`**; every `VETO` must clear per §4 before `DECIDE` unlocks. |
| **MOCHA** | Phase 2+ | `M` → Sponsor / Escalation<br>`O` → `DRIVE` (Owner)<br>`C` → `INPUT`<br>`H` → `PERFORM` / `ASSIST`<br>`A` → `DECIDE` | Separates day-to-day Owner (`DRIVE`) from Manager (Sponsor) and Helper (`PERFORM`/`ASSIST`); `M ≠ O` when escalation independence is required. |
| **CRIB** | Phase 2+ | `C` → `INPUT`<br>`R` → `PERFORM`<br>`I` → `OBSERVE`<br>`B` → `BACKUP` | **`BACKUP` mandatory and `≠ PERFORM`**; decline or timeout triggers an explicit handoff **offer** to pre-enrolled `BACKUP` (requiring acceptance, never silent coercion); AI may not hold mutating `PERFORM` without a human gate. |
| **Custom Composite** | Phase 2+ | Any collective-defined labels mapped onto the 9 verbs | Must preserve Physics Laws, `HARD_VETO` non-override rules, and declared cardinality rules. |

---

## 4. `VETO` Split & Pluggable Decision Aggregation Presets *(Phase 2+)*

### 4.1 Two-Class `VETO` Gate (Closes Sponsor Override & Statutory Bypass — Reviews 04–05)
A `VETO` always evaluates **upstream** of `DECIDE` aggregation, with its class
bound **deterministically by Spine rule category** (never arbitrarily
reclassified mid-flight by a Manager or Sponsor):

1. **`HARD_VETO` *(Non-Overridable)*:** Covers statutory legal/safety
   baselines, mandatory licensing, three-way-match variances, and Protected
   Parameter invariants. **Never overridable by Sponsor rationale.**
   - **Statutory / licensing defects:** Resolve **only** with verifiable
     evidence that the statutory obligation was cured (no Spine amendment or
     steward vote may waive statutory law — [`01-conceptual-model.md`](01-conceptual-model.md)
     §2 Law 3).
   - **Internal collective Spine rules:** Resolve by curing the defect or
     amending the internal rule via dual-steward approval + cooling-off.
   - **Anti-bottleneck deputy:** Every `HARD_VETO` holder names a designated
     qualified deputy/alternate with a bounded review SLA so one absent person
     cannot silently freeze operations indefinitely.
2. **`ESCALATABLE_OBJECTION` *(Dual-Control Override Only)*:** Covers
   non-statutory policy or cross-functional objections. Blocks `DECIDE` until
   cleared by the objector **or** overridden by an **`M-of-N` distinct-principal
   escalation panel where `overriders ∩ {DRIVE, PERFORM, DECIDE, Sponsor} = ∅`**
   (excluding the Sponsor as well as operational actors), recorded with
   human-originated rationale in `B-ledger`.

### 4.2 Six Pluggable Decision Aggregation Presets (How `DECIDE` Resolves)

| Decision Aggregation Preset | Resolution Rule | Quorum / Deadline Fallback | Safety & Anti-Abuse Guardrails (Reviews 04–05) |
| --- | --- | --- | --- |
| **1. Single Decider (`1-of-1`)** | One named accountable human signs with human-originated rationale when material. | Escalates to Sponsor or pauses; never auto-approves on silence. | Default for CEO / Manager approvals in DACI, RAPID, RACI. |
| **2. `M-of-N` Dual-Control** | Requires `M` distinct authorized principals (with optional segregation constraint, e.g., `confirmer ≠ cash handler`). | Stalls visibly and alerts Sponsor/Audit if threshold unmet before deadline. | Mandatory for Protected Spine Parameters, `ESCALATABLE_OBJECTION` overrides, and 2-person *kas* releases. |
| **3. Consent (*No-Objection*)** | Passes if all participating deciders confirm **"no paramount reasoned objection"** within the decision round (Sociocracy). | Any stated objection pauses resolution and routes back to `DRIVE`; silence never counts toward `min_quorum`. | **Requires full-pool notice + mandatory `min_open_window`** before early close (blocking midnight friendly-quorum packing). *Honest trade-off:* high `min_quorum` allows silent pocket-veto; repeated obstruction routes to timeboxed facilitation or Quorum Vote—never unilateral Sponsor override. |
| **4. Timeboxed *Musyawarah*** | Deliberative consensus-seeking over a declared window (Preset A / Village *Musdes*), capturing dissenting concerns cleanly in the brief. | At timebox expiry, executes the declared fallback: *defer to next gathering*, *scale down*, or *trigger Quorum Vote* (never silent pass). | Protects minorities from attrition fatigue while preventing indefinite deadlock. |
| **5. Quorum Majority / Supermajority Vote** | Formal recorded tally (`>50%`, `2/3`, etc.) once minimum quorum is met; records vote counts and abstentions truthfully in `B-ledger`. | Fails closed (`no_quorum`) if turnout falls below threshold; optionally reschedules once. | Suitable for Boards, Cooperatives, and statutory village BPD / *Musdes* votes. |
| **6. Lazy Consensus (Cooling Window)** | Strictly low-stakes operational housekeeping passes at deadline unless any eligible member taps **Object** during the cooling window. | Single objection cancels auto-pass and converts to explicit review (`Single Decider` or `Consent`). | **Hard ban** on money commitments, `VETO` clearances, Protected Parameters, legal/safety clauses, PII policy, **AND fairness-sensitive Tier 1 shift schedules, routing, or meeting times/venues** (`01` §6). Eligibility itself is a **Protected Parameter**. **Must fail closed (abort auto-pass)** unless verified per-recipient outbound delivery receipts confirm notice—making this preset **unavailable on group-bot channels that lack per-recipient receipts**. |

---

## 5. Choreography Patterns (How the Quiet Steward Runs Them)

1. **Volunteer Circle Choreography (Quiet *Amanah* — Active v1 Pilot, governed by `02-v1-pilot-wedge.md` §4):**
   `T-7d` invitational 1-of-N offer (`revision = 1`; if `T-7d` dispatch fails,
   `T-48h` alerts Maintainer/Scribe rather than silently scaling down!) → if
   unclaimed at **`T-48h`**, deterministic **hard guilt-free scale-down cutoff**
   (`system-recorded`: *acoustic circle*, never auto-shaming `Cadangan`) →
   provisional contact-free **Candlelight** card at confirmation + refreshed at
   **`T-24h`** → late withdrawal (`T-48h` to Event Night) or material shift
   inside `T-48h` defaults to acoustic scale-down unless replacement explicitly
   reconfirms new `revision` and a Steward notifies offline holders → on Event
   Night, explicitly accepted `Cadangan` (`BACKUP`) activates if the confirmed
   steward drops out.
2. **Operational Shift Choreography (CRIB — Phase 2+):**
   Offer to `PERFORM` → on polite decline or timeout, deterministic failover
   offers handoff to pre-enrolled `BACKUP` (`≠ PERFORM`) for explicit
   acceptance → `OBSERVE` notified.
3. **Decision-First Choreography (DACI / RAPID — Phase 2+):**
   `DRIVE` prepares Clay packet → bounded `INPUT` window → blocking `HARD_VETO`
   / `ESCALATABLE_OBJECTION` clearance (§4.1) → `DECIDE` resolves via declared
   Aggregation Preset (§4.2) with human-originated rationale → `PERFORM` →
   `VERIFY` (rotating/randomized when $N \ge 4$) → `OBSERVE` notified.
4. **Task-First Choreography (RACI / RASCI / RACI-VS / MOCHA — Phase 2+):**
   Sponsor sets bounds → `DRIVE` / `PERFORM` accepts (with `ASSIST`) → optional
   `INPUT` → `VERIFY` (`≠ PERFORM`, and `≠ DECIDE` in fiduciary mode) →
   `DECIDE` accepts → `OBSERVE` notified.

---

## 6. Architecture & Elzoo Alignment (Aligned With `04` v0.10 & `09` v0.5)

Per [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) v0.10,
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.5 §4,
and `docs/capability-model.md`, Elzoo will **not** merge `workflow/work-item`,
`workflow/wait-for-person`, and `workflow/approval` into one universal 9-verb
mega-Piece (`INS-058` refined)—preserving `workflow/approval`'s Cure-checked
exact-write escrow boundary and distinct capability semantics. Instead:
- **v1 Pilot (`Milestone 1` & `Milestone 2`):** Uses the narrow, policy-neutral
  15-command `workflow/human-commitment` pure Cure state machine (`PR 1D`)
  persisted in consumer host tables **outside** open `delivery/room` Runs (so
  multi-day 1-of-N handoffs never stall rooms), paired with Stage 1
  `workflow/provenance-gate` (`PR 1C`).
- **Post-Pilot (`Milestone 5` / Phase 2+, frozen behind `02` §6):** Extends
  `workflow/wait-for-person` with explicit `route_correlated/3` `ask_id` reply
  correlation (`{:refused, :unknown_or_closed_ask}`) for in-Run multi-ask flows
  and `domain/authorization` + `workflow/approval` with `M-of-N`
  distinct-approver support in-place under stable Piece IDs, leaving
  declarative framework presets (RAPID, DACI, MOCHA, CRIB) in the
  product/assembly layer until multi-product reuse earns admission.

---

## 7. Cross-References

- Core conceptual model, Physics Laws & Protected Parameters: [`01-conceptual-model.md`](01-conceptual-model.md)
- Pilot wedge (`v0.7`): [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)
- Contract-audited Elzoo mapping (`v0.10`): [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md)
- Pre-execution master implementation plan (`v0.5`): [`09-master-implementation-plan.md`](09-master-implementation-plan.md)
- AI Network Topology & principal attenuation: [`06-ai-network-topology.md`](06-ai-network-topology.md)
- Work, Cadence & Contestability kernels: [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md)
- Review 04 & Plan Audits: [`reviews/04-carbon-high-tracks4-6-critique.md`](reviews/04-carbon-high-tracks4-6-critique.md), [`reviews/06-external-plan-audit-r1a.md`](reviews/06-external-plan-audit-r1a.md), [`reviews/06-external-plan-audit-r1b.md`](reviews/06-external-plan-audit-r1b.md), [`reviews/07-external-plan-audit-r2a.md`](reviews/07-external-plan-audit-r2a.md), [`reviews/07-external-plan-audit-r2b.md`](reviews/07-external-plan-audit-r2b.md), [`reviews/08-external-plan-audit-r3a.md`](reviews/08-external-plan-audit-r3a.md), [`reviews/08-external-plan-audit-r3b.md`](reviews/08-external-plan-audit-r3b.md)
- Append-only evolution ledger (`INS-056`–`INS-059`, `INS-063`–`INS-083`): [`insights-log.md`](insights-log.md)
