# Simulation 02: Formal Operating Company (Hybrid Machine + Organism)

Status: Working simulation draft (v0.2 — Red-Team Hardened, 2026-12-10).
Conceptual stress-test of the Three-Plane Architecture + Five Canonical
Principles on a 60-person regional supply-chain / operations company with
formal hierarchy, legal liability, real budgets, *disposisi*, active kickback
pressure, and steep boss-to-subordinate power asymmetry. All participants below
are roles-only.

---

## Why This Arena Balances Simulation 01

Simulation 01 (Maiyah / *Sinau Bareng*) tested the **pure Organism / volunteer
end (Regime A)**. This simulation tests the **Fiduciary / Hybrid end**: strict
corporate IP/GDPR perimeters, real financial disbursement risk, adversarial
fraudsters, and active power asymmetry—governed by the exact same **Five
Canonical Principles**.

---

## The Company's Spine (Tier 4 — Owned by Founder/Board, Audited Openly)

- **Living Philosophy (Operational Trade-Off Compass):**
  1. Financial sustainability and healthy margin.
  2. Clean procurement (*"Never trade vendor integrity for faster delivery"*).
  3. Honest delivery promises and field safety over vanity speed.
- **Hybrid Plasticity Dials:**
  - **Finance, Procurement & Legal branches:** Locked to **Machine posture
    (Tier 0–1)** — strict RACI, deterministic approval thresholds, zero
    autonomous rule mutation.
  - **Operations & Warehouse Dispatch branch:** Open to **Organism posture
    (Tier 0–2, advisory Tier 3)** — bounded workflow experiments.
- **Anti-Priesthood Audit (Principle 4):** Every Spine rule change (budget
  caps, random-audit rate, vendor checks) is logged and attributed to named
  stewards.

---

## Walkthrough: Four Scenes + Red-Team Hardened Defenses

### Scene 1 — Formal *Disposisi* Without Inbox Drag (Perimeter-Safe + No Rubber-Stamp)
- **Trigger:** Regional site requests an urgent **Rp 450M** equipment
  replacement.
- **With Plane 2 (Collective Perimeter) + Deterministic Guardrails:**
  - **Plane 2 AI workers** assemble three historical vendor quotes, check
    remaining quarterly capex budget, cross-check vendor registry & market
    price benchmarks (addressing pre-upload quote rigging, not just post-upload
    PDF hashing!), and surface **any non-standard legal or safety clause
    explicitly** (banning silent AI auto-clearing on non-standard terms).
  - Deterministic Finance guardrails flag the authority gate: exceeds Rp 300M
    branch cap → requires Finance Director (**C**) + CEO (**A**) sign-off.
  - **Strict Perimeter Sovereignty (Principle 1):** The Mother Brief AND the
    CEO's **Layer 2 Isolated Child Helper Session** run **inside Plane 2's
    employer-governed, offboard-revocable private sandbox**—never copying
    corporate quotes, vendor PII, or cashflow models onto an external personal
    cloud.
  - CEO privately interrogates cashflow sensitivity and option trade-offs in
    Layer 2 without cluttering the Mother Thread.
  - **Anti-Rubber-Stamp Commit (Principle 4):** Before closing the decision,
    Layer 2 extracts a short **Human-Edited Decision Rationale + Rejected
    Alternatives summary** (*"Chose Option B over C due to warranty terms and
    lead time; added 50% milestone holdback"*). CEO reviews, edits, and signs
    **A** into **Zone B**.
  - Only a **lightweight signed receipt hash** (zero corporate IP) syncs out to
    the CEO's Plane 1 vault if desired.

### Scene 2 — Active Kickback Scheme Meets **Silent Hold / Masked Random Sampling**
- **Adversarial pressure:** A Procurement Manager steers spare-parts orders to
  nominee/related-party vendors (splitting invoices into Rp 95M chunks or
  padding unit prices 15%) and intimidates a junior Warehouse Clerk: *"Sign off
  that all 50 units arrived—don't make trouble if you want your contract
  renewed."*
- **Why v0.1's "Coerced Zone B Falsification" was killed (Principle 2):**
  Knowingly typing *"50 units"* into Zone B lets Rp 95M pay out immediately,
  creates active accounting complicity, and would give a genuinely colluding
  clerk a fake whistleblower alibi. And because only 3–4 people touch that
  dock, ZKP cannot hide the witness (`effective k ≈ 3 < 25`).
- **Hardened Defense — Silent Hold + Objective Telemetry:**
  1. **Baseline Deterministic Random Audits:** The company's deterministic
     Spine already routes **10% of incoming deliveries** to an independent
     2nd-counter / photo verification hold *before* payment clears.
  2. **Masked Exception (Silent Hold):** Instead of falsifying Zone B, the
     pressured clerk subtly taps **Silent Hold**. The system displays the
     **exact same neutral automated message** (*"Selected for routine automated
     receiving verification"*) and freezes disbursement until an independent
     Finance/Ops counter physically inspects the dock.
  3. **Objective Fraud Telemetry (Closing Sophisticated Bypasses):**
     Deterministic financial rules independently track rolling-30-day spend per
     vendor, **unit-price outliers vs. market benchmarks**, and beneficial-owner
     / bank-account overlap across newly added nominee vendors—catching schemes
     that never split same-vendor invoices or short-count boxes.
  4. **Result:** The Rp 95M payout stops **before** money walks out, Zone B
     never contains a knowingly falsified entry, and the manager sees a routine
     automated verification rather than open defiance.

### Scene 3 — Honest Boundaries: Coercion, Retaliation & External Recourse
- **What software CAN guarantee:**
  - Because corporate work stays inside Plane 2 (Principle 1) and the clerk
    holds **no unencrypted work records or plaintext flag tags** on their
    personal phone, a boss demanding *"show me your phone!"* finds no corporate
    incrimination.
  - Dual-sided signed receipt hashes in Plane 1 preserve tamper-evident proof
    of the clerk's legitimate submissions even if corporate email is later
    revoked.
  - **Zone B** keeps 100% of company contracts, receiving logs, and financial
    audit history intact when a corrupt manager is removed.
- **What software CANNOT magically guarantee (Principle 5 — Honest Boundary):**
  - If a toxic manager suspects *any* dock clerk after a surprise audit, no
    cryptography stops them from simply **declining to renew a fixed-term
    contract**.
  - Therefore, high-stakes retaliation protection requires a **real external
    institutional anchor** named explicitly at deployment (e.g., independent
    Board audit committee, external statutory ombudsman/counsel, or labor
    protection channel)—not an imaginary internal "Ethics Quorum."

### Scene 4 — Quarterly Mirror: Hybrid Plasticity & Objective Drift Detection
- **Operations (Organism branch, Tier 2 open):** Deterministic Friction Digest
  + Plane 3 review highlights 14 delivery delays caused by a redundant
  warehouse handoff; Ops Lead and warehouse team ratify a 4-week pilot.
- **Finance (Machine branch, locked at Tier 1):** Modifies nothing
  automatically; Finance Director reviews evidence and logs a human-attributed
  Spine update tightening nominee-vendor onboarding checks.
- **Living Philosophy Mirror (Objective Drift, Not Just Logged Overrides):**
  Instead of relying only on Sales *logging* overrides (which Sales could dodge
  by pressuring Dispatch verbally over coffee!), deterministic telemetry tracks
  **objective Sales-promised date vs. actual dispatch capacity & warehouse
  overtime**:
  > *"Core Value #3 states 'Honest delivery promises over vanity speed.' This
  > quarter, promised dates exceeded dispatch baseline capacity on 11 orders,
  > driving 60% of warehouse overtime. Tighten quote-time capacity verification
  > or revise Core Value #3?"*
- *(Note on Zone C burnout signals: in a 60-person firm, company-wide climate
  polls meet $k \ge 25$ only at the **whole-company** pool with separate
  nullifiers—never sliced down to 4-person teams where de-anonymization occurs.)*

---

## Key Hardening Takeaways From Simulation 02 (v0.2)

1. **Perimeter Sovereignty fixes Corporate IP & GDPR cleanly:** Keeping Layer 2
   Child Helper inside Plane 2's private sandbox gives both psychological safety
   *and* full legal compliance.
2. **Silent Hold beats Coerced Falsification:** Halts fraud *before* payout
   without polluting Zone B or creating a corrupt-insider alibi loophole.
3. **Objective Outcome Drift beats Self-Reported Overrides:** Measuring actual
   promised-vs-delivered drift catches off-system hallway pressure that manual
   override logs miss.
4. **Honest Boundaries keep the architecture credible:** Naming external human
   institutions for retaliation & statutory escrow beats pretending math alone
   defeats economic power.
