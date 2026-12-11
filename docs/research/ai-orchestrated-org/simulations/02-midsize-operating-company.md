# Simulation 02: Formal Operating Company (Preset B "Clean Enterprise" / Hybrid Ops)

Status: Working simulation draft (**v0.3** — Aligned with v0.5 & Indonesian
Jurisdictional Reality, 2026-12-11). Conceptual walkthrough only (a scripted
claim to test—not an observed field deployment and **not** recommended as the
v1 pilot wedge; see [`02-v1-pilot-wedge.md`](../02-v1-pilot-wedge.md)). All
participants below are roles-only.

---

## Jurisdictional & Legal Honesty (Indonesian SME Baseline)

Earlier drafts hand-waved generic "GDPR/PDPA" and claimed "full legal
compliance." For a 60-person Indonesian regional supply-chain firm, the real
legal baseline is **Indonesian law**:
- **UU PDP (Law 27/2022)** governs personal data processing, purpose
  limitation, retention, and erasure—requiring collective storage to split
  cleanly into **`B-ledger`** (append-only published decisions, minimal PII,
  crypto-shredding plan) and **`B-work`** (mutable drafts/Layer 2 sandboxes,
  explicit retention & legal-hold policy, explicit disclosure of exceptional
  admin/legal access).
- **PKWT labor rules** govern fixed-term contracts (non-renewal requires no
  courtroom proof).
- **LPSK** witness protection applies to criminal proceedings—not routine
  private-sector SME internal disputes. **No imaginary "Ethics Quorum" is
  assumed:** where no funded independent external anchor exists, high-stakes
  escrow/ZKP features remain **OFF by default** (Working Principle 5).

---

## The Company's Spine & Power Map

- **Power Map Explicitly Declared:** `Owner/Board`, `Procurement/Ops Manager`,
  `PKWT/Permanent Staff`, **`Operator/Admin`** (holds Plane 2 config, logs,
  prompt/model deployment, retention), **`Model Vendor`** (sees non-local
  Layer 2 text), and **`External Audit Counsel`** (named anchor where funded).
- **Protected Parameters (Working Principle 4):** Approval caps, materiality
  thresholds, receiving variance tolerances, `B-work` retention periods, and
  routing/prompt changes affecting who gets paid or reviewed require **dual-
  steward approval + cooling-off window + external audit log**.
- **Hybrid Dials:** Finance/Procurement/Legal locked to **Preset B ("Clean
  Enterprise")**; Operations/Dispatch open to **lightweight deterministic
  Friction Digests** and human-run Tier 2 pilots. *(No company-side "capacity
  shielding"—in an employment contract, unexplained automated declines create
  performance friction rather than safety.)*

---

## Walkthrough: Four Scenes (v0.5 Hardened)

### Scene 1 — Formal *Disposisi* Without Rubber-Stamp Theater
- **Trigger:** Regional site requests an urgent **Rp 450M** equipment
  replacement.
- **AI May Raise, Never Clear (Working Principle 3):**
  - Deterministic rules verify budget caps and identify **known, pre-approved
    standard contract templates** by exact hash/template match. Any unknown,
    incomplete, or altered annex/warranty clause **automatically routes to
    Legal**—never relying on an AI classifier to "auto-clear" standard terms!
  - Plane 2 AI workers assemble three vendor quotes, market benchmarks (tagged
    `ai-inferred`—advisory only, never used to auto-clear!), and budget impact
    inside **`B-work`**.
  - *Honest limitation noted:* Hashing attached PDFs establishes post-upload
    integrity, not that Procurement did not solicit rigged quotes beforehand
    (addressed by independent vendor onboarding & benchmark audits), and
    without an independent versioned source register, completeness of omitted
    amendments stays honestly marked **`coverage unknown`**.
- **Perimeter-Safe Child Helper + Human-Originated Rationale:**
  - The CEO's **Layer 2 Isolated Child Helper** runs strictly inside Plane 2's
    `B-work` perimeter (with clear notice that non-counsel Layer 2 text is
    subject to corporate retention/legal discovery—not privileged!).
  - To prevent second-order AI rubber-stamping, **the CEO originates the
    1–2 sentence rationale** (typed or spoken, explicitly allowed to state *"I
    did not evaluate Option C"* or *"insufficient data on X"*, citing at least
    one opened source artifact). AI only tidies formatting and tags sentence
    provenance (`human-originated` vs. `ai-drafted-accepted`).
  - A deterministic monitor flags if any approver accepts AI-suggested text
    unedited $N$ times in a row, and auditors sample items that *never* reached
    Legal to catch silent omission defects.
  - **`B-ledger`** issues a signed receipt covering **both** what the brief
    showed and what the CEO signed.

### Scene 2 — Active Kickback Scheme Meets **Blind Receiving + Three-Way Match**
- **Adversarial pressure:** A Procurement Manager steers spare-parts orders to
  related-party nominee CVs (splitting invoices or inflating unit price 15%)
  and pressures a junior Warehouse Clerk to attest *"50 units arrived"* when
  only 38 arrived.
- **Why v0.4's "Silent Hold" Was Retired:** Reviews 02A & 02B demonstrated
  analytically that a 10% random-audit mask fails Bayes' theorem (~82% odds
  against the clerk), risks queue overload, and forces either a false ledger
  reason or an admin-readable leak.
- **Standard Control That Removes the Coercion Point — Blind Receiving:**
  1. **Blind Receiving:** The clerk's receiving screen **does not display the
     PO quantity (50)**. The clerk enters the observed physical count (`38`,
     tagged `human-entered` / `observed`)—or selects the truthful workflow
     status **`count unverified` / `verification pending`** if interrupted or
     unable to finish counting safely.
  2. **Deterministic Three-Way Match:** Payment release authority checks
     `PO (50) == Blind Receipt (38) == Invoice (50)`. The mismatch halts
     disbursement deterministically **before money leaves**, routing to an
     independent Finance/Audit verifier outside Procurement's chain of
     command—with a named backup verifier and aged-case escalation, never
     silent payment release on timeout.
  3. **Objective Fraud Controls (Beyond Box Counting):** Blind receiving
     defeats one-sided *coercion*, while active clerk-manager *collusion* still
     requires independent physical inventory counts and objective controls:
     deterministic vendor onboarding checking beneficial ownership /
     bank-account overlap across nominee CVs, rolling-30-day spend per vendor
     group, and independent periodic price-benchmark audits (catching 15% price
     padding on exact 50-unit deliveries).

### Scene 3 — Honest Boundaries: Economic Power & Contestability
- **What software CAN guarantee:**
  - `B-ledger` stays truthful (canonical epistemic states `observed` /
    `disputed` paired with workflow statuses such as `verification pending`—
    never knowingly falsified), and retains 100% of company contracts and audit
    history after staff departure.
  - Workers hold signed receipts of what they submitted and what briefs showed
    (narrowly acknowledging two limits: receipts survive post-departure
    disputes only with preserved preimages or an external witnessed log, and
    even valid receipts establish acknowledgment of what was shown—not
    undisclosed company omissions absent an independent versioned source
    register).
  - Every prompt, hold, variance flag, or routing action names its accountable
    human owner or deterministic rule source so software never acts as an
    unattributed algorithmic boss or a two-way accountability sink (*"the
    system routed it / flagged you"*).
  - Any person affected by a hold, variance flag, or routing decision has a
    visible **Contestability & Remedy** path (Working Principle 3) to appeal to
    a named human authority outside their immediate supervisor—including a
    documented, bounded post-departure dispute route for `B-ledger` records.
- **What software CANNOT guarantee:**
  - If a corrupt supervisor suspects dock staff after a variance hold, no
    software prevents silent **PKWT contract non-renewal** or collective shift
    reassignment. In employment hierarchies, worker opt-in is never treated as
    free consent or a legal shield waiving UU PDP or labor law; real protection
    requires labor law, Board/Owner audit ownership, and funded external
    counsel—not hidden cryptographic theater.

### Scene 4 — Quarterly Review: Deterministic Friction Digest & Hypothesis Labeling
- Operations reviews plain deterministic counts (handoff queues, delivery
  variance, Tier 1 fair-allocation summary so office politics cannot hide
  inside "load balancing").
- **Hypothesis Labeling (No Fake Causality):** Rather than claiming *"11
  over-capacity Sales promises caused 60% of warehouse overtime"* (which could
  equally reflect an external demand shock), the quarterly brief labels the
  correlation explicitly as a **hypothesis for human investigation**, naming
  the unit of observation and comparison period.
- Any Spine parameter edit (e.g., tightening nominee-vendor checks or changing
  approval caps) goes through the **Protected Parameter** dual-steward +
  cooling-off log.
