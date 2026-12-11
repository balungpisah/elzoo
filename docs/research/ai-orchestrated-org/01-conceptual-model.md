# Conceptual Model: AI-Orchestrated Collectives (Substrate & Spectrum)

Status: Working conceptual draft (**v0.5** — Post-Second-Model Hardening &
Spectrum Architecture, 2026-12-11). Conceptual exploration only—no
implementation claims, proofs, tests, or Elzoo Piece commitments yet.
Incorporates findings from
[`reviews/01-red-team-critique.md`](reviews/01-red-team-critique.md),
[`reviews/02-second-model-critique-a.md`](reviews/02-second-model-critique-a.md),
and
[`reviews/02-second-model-critique-b.md`](reviews/02-second-model-critique-b.md).

---

## 1. Core Thesis, Quiet Stewardship & Authority Maps

Traditional AI adoption places AI at the **edges** as an individual helper
while humans still push central workflow coordination manually. This model
**inverts the coordination loop**:

- **AI runs backstage coordination (Quiet Stewardship):** assembling context,
  preparing editable drafts (**Clay**), tracking recurring rhythms, surfacing
  blind spots, and prompting humans only when human judgment, authority, or
  real-world action is needed—with minimal noise and zero spotlight-stealing.
- **Unopinionated Substrate, Reasoned Defaults:** Collectives differ wildly—
  from informal volunteer circles to fiduciary companies, villages, and open
  AI-led experiments. Rather than imposing one rigid ideology, the architecture
  provides **Three Physics Laws** (truthfulness, visibility, exit) plus a
  **Spectrum of Configurable Dials** with safe starter presets so each
  collective chooses its own posture with eyes open.

### Public Modality Split: Human vs. Deterministic Algorithm vs. AI
For communicating plainly to the public why AI assists rather than replaces or
silently rules over humans:

| Modality | Owns (under Safe Default) | Never Owns Silently |
| --- | --- | --- |
| **Humans** | Collective purpose/values, ultimate Accountability (**A**), final judgment, public voice/soul (*shaping the clay*), solidarity, and real-world institutions. | Mechanical chasing, scattered bookkeeping, and repetitive context gathering. |
| **Deterministic Algorithms** *(Code, Rules, Crypto)* | Hard guarantees that must never hallucinate: append-only `B-ledger`, provenance tags, access control, budget/threshold routing, blind-receiving three-way match, deterministic friction counts, and audited parameter logs. | Ambiguous moral judgment, cultural nuance, or creative synthesis. |
| **AI** *(Probabilistic / Semantic)* | Messy backstage synthesis: drafting editable **Clay** (briefs, summaries, options), structuring voice/chat input, interactive Child Helper brainstorming, and flagging potential anomalies for human review. | **Silent clearing** of exceptions, unreviewed public voice, fake human rationales, or hidden rule edits. |

### Design Power & Authority Map (Who Can Abuse Whom)
The three-column table above describes *modality*, not *power*. Real threats
arise between **human and institutional actors with opposing interests**. Every
mechanism must declare which actors below it trusts and which it guards
against:

1. **Owner / Board / Circle Assembly** — Sets Spine purpose, budgets, and
   posture dials.
2. **Manager / Lead / Steward** — Directs day-to-day branch or role execution;
   may exert formal or informal social pressure on peers/subordinates.
3. **Worker / Member / Volunteer** — Executes field work, originates reality
   inputs, and bears downstream operational or social risk.
4. **Operator / Admin *(Highest Technical Power)*** — Runs Plane 2
   infrastructure, deploys prompts/models, configures parameters, controls
   logs/retention, and assigns routing pools. **Never an unwatched watcher.**
5. **Model Vendor** — Sees non-local inference inputs/outputs and may change
   model behavior upstream unless pinned or self-hosted.
6. **External Institutional Anchor** — Independent human or statutory body
   (e.g., village BPD, external audit counsel, court, or cooperative custodian)
   capable of hearing disputes or holding oversight outside the Manager and
   Operator chain.

---

## 2. Three "Physics" Laws (Truthfulness, Not Ideology)

To empower collectives freely—even experimental ones that intentionally loosen
controls—without enabling silent deception, **only three invariants** act as
non-negotiable "physics" across every preset:

1. **Truthful Provenance (No Silent Lies):** Regardless of how tight or loose a
   collective sets its dials, every record truthfully tags its origin and
   epistemic state—never claiming a human verified what an AI cleared, and
   never hiding uncertainty behind a false certainty label.
2. **Visible Posture & Power Map (No Hidden Priesthood):** Every member can see
   which posture dials are active, who holds `Operator/Admin` and `Model
   Vendor` access, and whenever protected Spine parameters change.
3. **Informed Consent & Clean Exit:** Turning any dial past its safe
   precondition surfaces a plain-English risk warning and records an attributed
   human opt-in rather than paternalistically banning choice—and every
   collective or participant retains clean exit with clear data boundaries.

---

## 3. Five Working Principles (v0.5 — Ratifiable by Each Collective)

*(Explicitly labeled **Working Principles**, not "Immutable," until ratified by
real human collectives in the field.)*

1. **Data Custody, Minimisation & Exit:**
   Data stays with its legal/moral owner under explicit purpose, retention, and
   access-disclosure rules; collect only what is needed; exit without penalty.
   Split collective storage cleanly into **`B-ledger`** (append-only published
   outcomes, minimal personal data, crypto-shredding/redaction plan for
   erasure) and **`B-work`** (mutable drafts, Layer 2 Child Helper sandboxes,
   retention- and legal-hold-governed).
2. **Every Record Tells the Truth About Its Origin:**
   Every field in `B-ledger` carries:
   - **Provenance class:** `human-entered`, `computed-from-human-entered`,
     `ai-extracted-human-confirmed`, `ai-cleared` (only when explicitly enabled
     on the AI Authority dial), or `ai-inferred`.
   - **Epistemic state:** `reported`, `observed`, `verified`, `disputed`, or
     `corrected`.
   Under safe defaults, deterministic blocking/clearing rules consume **only**
   `human-entered` and `computed-from-human-entered` fields; `ai-inferred`
   values may only attach advisory flags.
3. **Asymmetric Default & Contestability *(AI May Raise, Never Clear)*:**
   By default, **AI may raise flags or prepare Clay, never silently clear
   exceptions**—unknown, incomplete, or modified legal/safety/financial terms
   route to a qualified human owner. Material decisions record a
   **human-originated rationale** (1–2 spoken/typed lines; explicitly allowing
   *"did not evaluate C"* or *"insufficient evidence"*, with sentence-level
   provenance and an unedited-acceptance streak monitor). Any person affected
   by an automated output, hold, flag, or omission has a timely route to see
   it, contest it, and obtain human remedy.
4. **No Unwatched Watchers (Separation of Powers):**
   The person who configures a control is never its sole reviewer. A short list
   of **Protected Parameters** (approval caps, materiality thresholds, audit
   rates, verifier pool rules, `B-work` retention, prompt/model routing changes
   affecting who gets heard or paid) requires dual-steward approval, a
   cooling-off window, and auditable change logs. Money entries require a
   **second confirmer who did not handle the cash**.
5. **Precondition & Anchor Gating (Off by Default Without Both):**
   Every high-stakes mechanism declares its real-world preconditions ($k$, $N$,
   operational queue capacity) and its named, funded jurisdictional human
   anchor (e.g., Indonesian UU PDP, PKWT, LPSK, village BPD—never generic
   foreign labels or phantom "Ethics Quorums"). **Default state is OFF when
   either precondition or anchor is absent**; turning it on anyway requires an
   explicit, logged risk-acceptance override under Physics Law 3.

---

## 4. Spectrum of Dials & Named Starter Presets

Instead of forcing one rigid regime—or dumping 20 raw switches on users—the
substrate exposes **five tunable posture dials** packaged into **four reasoned
starter presets** (starting defaults, never prisons):

### Five Posture Dials

| Dial | Tight / Conservative End | Loose / Experimental End | Safe Default |
| --- | --- | --- | --- |
| **1. AI Authority** | Human-only; AI prepares editable Clay only | AI auto-clears bounded rules → **Full AI-directed experiment** (tagged `ai-cleared`) | *AI raises, never clears* |
| **2. Structure & Plasticity** | Rigid Machine (formal hierarchy, fixed cadence, Tier 0–1) | Living Organism (fluid cells, open trials, Tier 2–3) | *Light rhythm + Deterministic Friction Digest* |
| **3. Data Custody & Perimeter** | Strict collective perimeter (`B-ledger` / `B-work`, offboard-revocable) | Shared commons ↔ Deferred Plane 1 sovereign sync | *Collective perimeter (`B-ledger` + `B-work`)* |
| **4. Integrity & Money Controls** | Blind receiving + 3-way match + 2-person money confirm + named external anchor | High-trust informal (fact-only checks, minimal friction) | *Fact-only checks + 2-person money confirm* |
| **5. Deliberation & Oversight** | Human-originated rationale + dual-steward protected params + external log witness | Fast one-tap confirms, single steward | *Human rationale on material items + protected params* |

### Four Named Starter Presets

1. **Preset A — "Quiet Circle" *(Volunteer / Grassroots / Maiyah-style Collectives)***:
   - *Posture:* Invitational prompts, rotating voluntary stewardship
     (*amanah*), **Visible Solidarity + hard scale-down cutoff** (e.g.,
     acoustic gathering if sound unclaimed by T-48h), Zero-App Inclusion with
     **read-back confirmation** for elders/non-app members, observable
     fact-only checks (with dead-check detector), 2-person *kas* confirmation,
     1-page **Candlelight** offline sheet + voice reconciliation, and
     Deterministic Friction Digest. Zero ZKP/crypto theater.
   - *Trade-off accepted:* Prioritizes brotherhood (*seduluran*), human voice,
     and low friction over adversarial courtroom forensics.
2. **Preset B — "Clean Enterprise" *(SMEs / Fiduciary Organizations / Agencies)***:
   - *Posture:* Strict collective perimeter (`B-ledger` + `B-work`), **AI
     raises / never clears** (unknown/changed clauses always route to Legal),
     **blind receiving + three-way match** (replacing fragile Silent Hold),
     human-originated rationale on material spends, protected Spine parameters
     with dual-steward approval, explicit jurisdictional rules (e.g.,
     Indonesian UU PDP / PKWT / LPSK), and named external audit anchor.
   - *Trade-off accepted:* Higher upfront discipline and review latency in
     exchange for IP protection, auditability, and fraud resistance.
3. **Preset C — "Hybrid Organism" *(Mixed Branches — e.g., Village Desa: Clean Dana Desa + Quiet Gotong Royong)***:
   - *Posture:* Different dials per domain inside one collective—for example,
     Preset B locked onto public funds (*Dana Desa / APBDes / BUMDes*) backed
     by statutory village oversight (**BPD + *Musdes***), side-by-side with
     Preset A for harmonious communal *gotong royong / kerja bakti / ronda*
     (see [`simulations/03-village-gotong-royong.md`](simulations/03-village-gotong-royong.md)).
4. **Preset D — "Open Lab / Custom Experiment"**:
   - *Posture:* Every dial unlocked—allowing consenting collectives to test
     AI-led routing, bounded auto-clearing, or experimental self-governance—
     while preserving the **Three Physics Laws** (truthful `ai-cleared`
     provenance, visible posture/power map, and clean exit).

---

## 5. Three-Layer Human-AI Communication Abstraction

Reconciles **"AI as Orchestrator"** with **"AI as Human Helper"** while
strictly keeping collective work inside the collective's governed perimeter:

```text
[ COLLECTIVE PERIMETER — Governed, Access-Controlled, Offboard-Revocable ]
  ┌─────────────────────────────────────────────────────────────────────────┐
  │ LAYER 1: MOTHER THREAD (`B-ledger` — Append-Only, Minimal PII)          │
  │   • Crisp Disposition Briefs + provenance-tagged source links           │
  │   • Signed decisions with Human-Originated Rationale & epistemic state  │
  │   • Signed receipt over BOTH what the brief showed AND what was signed  │
  └───────────────────────────┬──────────────────────────▲──────────────────┘
                              │ Spawns per prompt        │ Commits clean
                              ▼                          │ human decision
  ┌─────────────────────────────────────────────────────────────────────────┐
  │ LAYER 2: ISOLATED CHILD HELPER (`B-work` — Mutable, Retention-Governed) │
  │   • Lives INSIDE collective perimeter (no corporate IP leak!)           │
  │   • Access-controlled: private from routine peer/manager snooping,      │
  │     with explicit written disclosure of exceptional legal/admin access  │
  │   • Pre-loaded with brief context & sources (zero copy-pasting)         │
  │   • Human originates rationale; AI only tidies & tags sentence origin   │
  └─────────────────────────────────────────────────────────────────────────┘

[ DEFERRED HORIZON — SOVEREIGN INDIVIDUAL PERIMETER (Off by Default in v1) ]
  ┌─────────────────────────────────────────────────────────────────────────┐
  │ LAYER 3: PERSONAL VAULT (Plane 1 — Deferred)                            │
  │   Private life journal, portable ergonomic preferences, and signed      │
  │   receipt hashes (explicitly noting: hashes without preimages or an     │
  │   independent source register prove acknowledgment, not omissions).     │
  └─────────────────────────────────────────────────────────────────────────┘
```

---

## 6. Governance Tiers (v1 Active vs. Deferred Horizon)

- **Tier 0 — Personal Ergonomics** *(Active v1, opt-in)*: Summary depth, timing,
  chat/voice channel preference, instant 1-click undo.
- **Tier 1 — Tactical Coordination** *(Active v1, transparent)*: Draft Clay
  preparation, agreed reminders, open-role visibility, Candlelight export.
  *(In fiduciary settings, any load-balancing or routing affecting fairness
  publishes a monthly allocation summary to prevent hidden office politics.)*
- **Tier 2 — Routine / Process Changes** *(Human-run in v1 via Deterministic
  Friction Digest)*: Humans inspect plain deterministic counts over coffee or
  retrospectives and decide directly whether to pilot a tweak for 2 cycles.
- **Tier 3–4 — Structure, Protected Parameters & Spine DNA** *(Strictly
  Human-Owned)*: Protected Spine parameters require dual-steward ratification
  and cooling-off; Tier 4 values/mandate stay strictly human-governed.

---

## 7. v1 Active Scope vs. Deferred Horizon (The 45% Cut)

To build real-world confidence without collapsing under unproven complexity,
the conceptual corpus splits explicitly into **Active v1 Scope** (tested first
via [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)) and **Deferred Horizon**
(preserved in research docs and [`insights-log.md`](insights-log.md), turned
OFF until its preconditions, payers, and real anchors exist):

| Active v1 Scope (Defensible Now) | Deferred Horizon (Preserved, Off in v1) |
| --- | --- |
| Inverted Quiet Stewardship (briefs, reminders, Clay-not-Verdicts) | Plane 1 Sovereign Personal Agent, personal vaults & pairwise sync |
| Split `B-ledger` / `B-work` with provenance & epistemic classes | Schrödinger Record escrow, blind indexing & ZKP Zone C pools |
| Mother Thread + perimeter-safe Layer 2 Child Helper | Silent Hold *(superseded by Blind Receiving + 3-way match)* |
| Human-originated rationale + unedited-acceptance streak monitor | Autonomous Plane 3 5-contract RSI engine & personal coaching |
| Invitational prompts + Visible Solidarity + hard scale-down cutoff | Automated worker profiling / talent placement |
| Zero-App Inclusion (chat/voice) + **elder read-back confirmation** | Universal ORGANIZE kernel & framework compilers (Zachman/OKR/etc.) |
| 1-page Candlelight sheet + voice reconciliation (2-person *kas*) | Automated qualitative Value-Drift Mirroring |
| Deterministic Friction Digest + fact-only checks (dead-check alert) | Cross-collective federation protocols |
| Power Map + Protected Spine Parameters + Bus Factor $\ge 2$ | |
