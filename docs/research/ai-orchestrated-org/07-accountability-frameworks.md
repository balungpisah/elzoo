# Track 5 — Canonical Accountability Kernel & Pluggable Responsibility Frameworks

Status: Working conceptual architecture (**v0.2** — Added Pluggable Decision &
Consensus Aggregation Rules inside `DECIDE`, 2026-12-11). Pre-implementation
research applying the **Canonical Core + Pluggable Presets** lens to human and
AI role accountability inside an AI-Orchestrated Human Collective.

**Grounding note:** Everything in this document is pre-implementation
conceptual design—not an Elzoo Piece, Contract, proof, type check, test, or
runtime benchmark.

---

## 1. Why Responsibility Frameworks Must Be Pluggable & Executable

In traditional organizations, responsibility matrices (RACI, RASCI, RACI-VS,
DACI, RAPID, MOCHA, CRIB) live as static spreadsheet columns that go stale
within weeks. In an **AI-orchestrated collective**, a responsibility framework
is **executable choreography**: it instructs the Quiet Steward *who* to prompt,
*in what order*, *who can block*, *who must independently verify*, and *who
catches the handoff* when someone is unavailable or declines.

Forcing one acronym across an entire organization fails in practice:
- **Decisions** need crisp drivers, blocking vetoes, and a single accountable
  decider (**DACI** or **RAPID**).
- **Project & routine delegation** needs clear separation between manager,
  day-to-day owner, helpers, and sign-off (**MOCHA**, **RACI**, or
  **RASCI/RACI-VS**).
- **Field operations, on-call shifts, and volunteer circles** live or die by
  having an explicit standby fallback (**CRIB** or **Quiet *Amanah***).

Rather than hardcoding any single management acronym—or writing separate
workflow engines per framework—the substrate defines **one tiny Canonical
Accountability Kernel** onto which every standard (or custom) framework
compiles cleanly, even **mixed per work type inside the same collective**.

---

## 2. The Canonical Accountability Kernel (9 Atomic Verbs + Escalation Binding)

Every role across RACI, RASCI, RACI-VS, DACI, RAPID, MOCHA, CRIB, and
grassroots *Amanah / Gotong Royong* reduces without loss to **nine orthogonal
runtime verbs** plus one structural **Escalation / Sponsor** binding:

| Atomic Verb | Runtime Meaning (What the Orchestrator Does) | AI Eligibility Under Safe Defaults (Presets A–C) |
| --- | --- | --- |
| **`DRIVE`** | Assembles the brief/packet, gathers inputs, and moves the item toward decision or close. | **Eligible as Facilitator** (drafting, nudging, chasing) while a human retains named ownership where accountability applies. |
| **`PERFORM`** | Executes the actual work or real-world action. | **Digital/software tasks only** inside Spine bounds; never human physical/social duties. |
| **`ASSIST`** | Supplies resources or supports `PERFORM` without owning primary completion. | **Eligible** — maps directly to Layer 2 Child Helper (`B-work`). |
| **`INPUT`** | Non-blocking expertise, facts, or perspective solicited *before* commitment or completion. | **Eligible (advisory only)** — strictly tagged `ai-inferred` (*Clay, never Verdicts*). |
| **`VETO`** | **Blocking pre-decision gate / mandatory co-sign.** `DECIDE` cannot fire until every active `VETO` clears or formally escalates. | **May raise a flag; NEVER clear a gate** (Working Principle 3). |
| **`DECIDE`** | Binding authorization or final sign-off (carries human-originated rationale when material; resolves via a pluggable **Decision Aggregation Preset**, §4). | **Not eligible** in Presets A–C; allowed **only** in Preset D explicit opt-in tagged `ai-cleared`. |
| **`VERIFY`** | Independent check that claimed reality matches ground truth (supports `verifier ≠ performer` segregation of duties). | **Not eligible** for physical/money attestations (deterministic data checks yes; physical witness must be human). |
| **`BACKUP`** | Pre-bound standby alternate automatically offered the handoff on polite decline, timeout, or conflict recusal. | **Not eligible** for human commitments. |
| **`OBSERVE`** | Receives outcome summary, receipt, or Candlelight card; zero blocking power. | **Eligible** (scoped memory/digest indexing). |

### Structural Binding: Escalation, Sponsor & Timeout Policy
Every commitment or decision instance also declares its **Sponsor / Escalation
Target** (e.g., MOCHA's `Manager`, circle steward pair, or statutory oversight
body) and its **Silence / Timeout Rule**:
- **Silence never auto-assigns a human** and **never silently clears a `VETO`
  or `DECIDE`** (except where an explicit low-stakes **Lazy Consensus** preset
  is permitted under §4, which is forbidden on money, `VETO`, or Protected
  Parameters).
- On polite decline, timeout, or conflict-of-interest recusal, the deterministic
  runtime executes the preset's declared fallback: *(a)* **promote `BACKUP`**
  (CRIB / Quiet *Amanah*), *(b)* **escalate to Sponsor / Manager** (MOCHA /
  RAPID / DACI), or *(c)* **trigger a graceful scale-down cutoff** (Preset A).

---

## 3. Ready-to-Use Pluggable Framework Presets

Each pluggable framework is strictly declarative—defining **(1) human-readable
role labels mapped onto the 9 atomic verbs**, **(2) compile-time cardinality
and separation-of-duties rules**, and **(3) prompting sequence**:

| Preset | Best Fit | Verb Mapping | Built-in Deterministic Guardrails |
| --- | --- | --- | --- |
| **RACI** | General familiar baseline | `R` → `PERFORM`<br>`A` → `DECIDE` (+ Sponsor)<br>`C` → `INPUT`<br>`I` → `OBSERVE` | Exactly `1 DECIDE`; `≥ 1 PERFORM`. |
| **RASCI / RACI-VS** | Cross-functional handoffs & audited deliverables | RACI + `S` → `ASSIST`<br>RACI-VS adds `V` → `VERIFY`, `S` → `DECIDE` (Signatory) | `VERIFY ≠ PERFORM` (segregation of duties); optional `VERIFY ≠ DECIDE`. |
| **DACI** | Crisp organizational decisions | `D` → `DRIVE`<br>`A` → `DECIDE`<br>`C` → `INPUT`<br>`I` → `OBSERVE` | Exactly `1 DRIVE` and `1 DECIDE` (separates pushing the process from making the call). |
| **RAPID** | High-stakes / multi-veto cross-org decisions | `R` → `DRIVE` (Recommend)<br>`A` → `VETO` (Agree / blocking co-sign)<br>`P` → `PERFORM`<br>`I` → `INPUT`<br>`D` → `DECIDE` | Exactly `1 DECIDE`; **every `VETO` must clear before `DECIDE` unlocks** (or formally escalate to Sponsor). |
| **MOCHA** | Structured task & project delegation | `M` → Sponsor / Escalation<br>`O` → `DRIVE` (Owner)<br>`C` → `INPUT`<br>`H` → `PERFORM` / `ASSIST`<br>`A` → `DECIDE` | Separates day-to-day Owner (`DRIVE`) from Manager (Sponsor) and Helper (`PERFORM`/`ASSIST`). |
| **CRIB** | Operations, on-call shifts & continuity-critical work | `C` → `INPUT`<br>`R` → `PERFORM`<br>`I` → `OBSERVE`<br>`B` → `BACKUP` | **`BACKUP` mandatory and `≠ PERFORM`**; decline or timeout auto-offers handoff to `BACKUP`. |
| **Quiet *Amanah*** *(Preset A default)* | Volunteer circles & *Gotong Royong* | `Amanah` → `PERFORM`<br>`Cadangan` → `BACKUP`<br>`Saksi` → `VERIFY`<br>`Musyawarah` → `INPUT`/`DECIDE`<br>`Jamaah` → `OBSERVE` | Invitational 1-of-N claim (silence never assigns); `Saksi ≠ Amanah` on *kas*; hard scale-down cutoff. |
| **Custom Composite** | Hybrid branches (e.g., **RAPID + CRIB**) | Any collective-defined labels mapped onto the 9 verbs | Must preserve Physics Laws (provenance, visible power map, informed consent) and declared cardinality rules. |

### Per-Work-Type Mixing Inside One Collective
Collectives do **not** have to force a single preset onto every workflow. For
example, a single Preset B company or Preset C village can run:
- **RAPID** on high-value procurement or policy changes (Legal/Finance hold
  `VETO`, Executive/Assembly holds `DECIDE`),
- **MOCHA** or **RASCI** on internal projects and recurring administration, and
- **CRIB** or **Quiet *Amanah*** on warehouse shifts, sound setup, or communal
  *gotong royong* (where having a pre-bound `BACKUP` matters most).

---

## 4. Pluggable Decision & Consensus Aggregation Presets (How `DECIDE` Resolves)

Responsibility presets (§3) declare **who** holds `DECIDE` and `VETO`. When
`DECIDE` is held by more than one person—or by a circle or board—a second,
orthogonal declarative slot specifies **how the group resolves `DECIDE`**:

| Decision Aggregation Preset | Resolution Rule | Quorum / Deadline Fallback | Safety Guardrails |
| --- | --- | --- | --- |
| **1. Single Decider (`1-of-1`)** | One named accountable human signs with human-originated rationale when material. | Escalates to Sponsor or pauses; never auto-approves on silence. | Default for CEO / Manager approvals in DACI, RAPID, RACI. |
| **2. `M-of-N` Dual-Control** | Requires `M` distinct authorized principals (with optional segregation constraint, e.g., `confirmer ≠ cash handler`). | Stalls visibly and alerts Sponsor/Audit if threshold unmet before deadline. | Mandatory for Protected Spine Parameters and 2-person *kas* / treasury releases. |
| **3. Consent (*No-Objection*)** | Passes if all participating deciders confirm **"no paramount reasoned objection"** within the decision round (Sociocracy / Holacracy). | Any stated objection pauses resolution and routes back to `DRIVE` for revision or Sponsor escalation; silence does **not** count as participation toward quorum. | Requires explicit minimum participation quorum (`min_quorum`) so two people cannot pass a collective rule while everyone sleeps. |
| **4. Timeboxed *Musyawarah*** | Deliberative consensus-seeking over a declared window (Preset A / Village *Musdes*), capturing dissenting concerns cleanly in the brief. | If consensus is not reached at timebox expiry, executes the declared fallback: *defer to next gathering*, *scale down*, or *trigger Quorum Vote* (never silent pass). | Protects minorities from attrition fatigue while preventing indefinite deadlock. |
| **5. Quorum Majority / Supermajority Vote** | Formal recorded tally (`>50%`, `2/3`, etc.) once minimum quorum is met; records vote counts and abstentions truthfully in `B-ledger`. | Fails closed (`no_quorum`) if turnout falls below threshold; optionally reschedules once. | Suitable for Boards, Cooperatives, and statutory village BPD / *Musdes* votes. |
| **6. Lazy Consensus (Cooling Window)** | Low-stakes operational change passes at deadline unless any eligible member taps **Object** during the cooling window. | Single objection immediately cancels auto-pass and converts to explicit review (`Single Decider` or `Consent`). | **Hard ban on high-stakes use:** deterministically refused on money commitments, `VETO` clearances, Protected Parameters, legal/safety clauses, or personal-data policy changes. |

**Interaction with `VETO`:** A `VETO` gate always evaluates **upstream** of
`DECIDE` aggregation (a 90% vote or a Single Decider cannot silently override
an open Legal/Safety `VETO`—overriding a `VETO` requires an explicit,
attributed Sponsor escalation recorded in `B-ledger` with human rationale).

---

## 5. Choreography Patterns (How the Quiet Steward Runs Them)

1. **Decision-First Choreography (DACI / RAPID):**
   `DRIVE` (assisted by AI Clay) prepares decision packet → bounded `INPUT`
   window → blocking `VETO` clearances (any refusal or missing clause routes to
   human owner / Sponsor; AI never clears) → `DECIDE` resolves via its declared
   Aggregation Preset (§4) with human-originated rationale → `PERFORM` executes
   → `VERIFY` (if configured) → `OBSERVE` notified.
2. **Task-First Choreography (RACI / RASCI / RACI-VS / MOCHA):**
   Sponsor sets bounds → `DRIVE` / `PERFORM` accepts (with `ASSIST`) → optional
   `INPUT` → `VERIFY` checks deliverable/reality (`verifier ≠ performer`) →
   `DECIDE` accepts → `OBSERVE` notified.
3. **Continuity-First Choreography (CRIB / Quiet *Amanah*):**
   Invitational offer to `PERFORM` (or 1-of-N open circle pool) → if declined
   or unanswered by checkpoint, deterministic failover offers to `BACKUP` → if
   still unclaimed at cutoff, triggers graceful scale-down or Sponsor
   escalation → post-event `VERIFY` on money/material handoffs → `OBSERVE`
   receives Candlelight card.

---

## 6. Architecture & Hard-Cut Elzoo Implications (`INS-055`)

In [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md), current `ready`
Elzoo Pieces fragment human commitment across child-Run-only `workflow/work-item`,
single-ask/pre-named `workflow/wait-for-person`, `workflow/approval`, and
host-level glue for 1-of-N open claims and segregation of duties.

Under either a targeted new canonical Piece family or a clean **hard-cut Elzoo
overhaul** (`INS-055`), implementing this **9-Verb Canonical Accountability
Kernel + Pluggable Decision Aggregation** as one pure Cure/Elixir state machine
plus declarative preset schemas natively covers RACI, RASCI/RACI-VS, DACI,
RAPID, MOCHA, CRIB, Quiet *Amanah*, segregation of duties (`VERIFY ≠ PERFORM`),
`VETO` gates, `M-of-N` dual-control, Consent / *Musyawarah* / Quorum Votes, and
`BACKUP` failover without per-framework code forks.

---

## 7. Cross-References

- Core conceptual model, Physics Laws & Power Map: [`01-conceptual-model.md`](01-conceptual-model.md)
- Pilot wedge (Preset A / CRIB-like handoff): [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)
- Contract-audited Elzoo mapping: [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md)
- AI Network Topology & principal attenuation: [`06-ai-network-topology.md`](06-ai-network-topology.md)
- Work, Cadence & Contestability kernels: [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md)
- Append-only evolution ledger (`INS-056`–`INS-062`): [`insights-log.md`](insights-log.md)
