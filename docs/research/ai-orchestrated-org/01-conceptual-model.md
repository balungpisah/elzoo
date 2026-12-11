# Conceptual Model: AI-Orchestrated Collectives (Substrate & Spectrum)

Status: Working conceptual draft (**v0.5+** — Hardened across Reviews 01–05,
2026-12-11). Conceptual exploration only—no implementation claims, proofs,
tests, or Elzoo Piece commitments yet. Incorporates findings from
[`reviews/01-red-team-critique.md`](reviews/01-red-team-critique.md),
[`reviews/02-second-model-critique-a.md`](reviews/02-second-model-critique-a.md),
[`reviews/02-second-model-critique-b.md`](reviews/02-second-model-critique-b.md),
[`reviews/03-carbon-high-critique.md`](reviews/03-carbon-high-critique.md),
[`reviews/04-carbon-high-tracks4-6-critique.md`](reviews/04-carbon-high-tracks4-6-critique.md),
and [`reviews/05-external-final-audit-a.md`](reviews/05-external-final-audit-a.md) /
[`05B`](reviews/05-external-final-audit-b.md) /
[`05C`](reviews/05-external-final-audit-c.md).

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

**Key Architecture Terms:**
- **Spine:** The collective's human-owned governance backbone—purpose, living
  values, cross-cutting rules, budgets, and Protected Parameters.
- **Three Planes:** **Plane 1** (Individual Sovereign Vault — *Deferred
  Horizon*), **Plane 2** (Collective Governed Perimeter holding `B-ledger` and
  `B-work` — *Active v1*), and **Plane 3** (Autonomous Metacognitive / RSI
  Engine — *Deferred Horizon*).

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
4. **Operator / Admin *(Two-Tier in Hosted Deployments — human systems
   operator, not an Elzoo pure Operator)*** — Splits into **`Platform SaaS
   Operator`** (DB table owner, master KEKs, global model routing) and
   **`Tenant Steward Admin`** (configures collective schedules, roles, and
   rules). **Never an unwatched watcher.**
5. **External Platform & Inference Vendors *(Disclosed Under Physics Law 2)***
   — Covers **`Model Vendor`** (sees non-local LLM prompts unless tokenized or
   self-hosted), **`Speech Vendor`** (receives raw voice audio for STT),
   **`Channel Platform`** (e.g., WhatsApp/Telegram—reads/routes chat, sets
   pricing, pauses templates, or bans accounts), and **`Umbrella Legal
   Entity`** (holds verified business-sender identity for unincorporated
   circles).
6. **External Institutional Anchor** — Independent human or statutory body
   (e.g., village BPD, external audit counsel, court, or cooperative custodian)
   capable of hearing disputes or holding oversight outside the Manager and
   Operator chain.

---

## 2. Three "Physics" Laws (Truthfulness, Not Ideology)

To empower collectives freely—even experimental ones that intentionally loosen
controls—without enabling silent deception, **only three conceptual
invariants** *(design invariants, not formal Elzoo Cure Laws)* act as
non-negotiable "physics" across every preset:

1. **Truthful Provenance (No Silent Lies):** Regardless of how tight or loose a
   collective sets its dials, every record truthfully tags its origin and
   epistemic state—never claiming a human verified what an AI cleared, and
   never hiding uncertainty behind a false certainty label.
2. **Visible Posture & Power Map (No Hidden Priesthood):** Every member can see
   which posture dials are active, who holds `Operator/Admin` and external
   vendor/channel access, and whenever protected Spine parameters change.
3. **Informed Consent & Clean Exit:** Turning any dial past its safe
   precondition surfaces a plain-English risk warning and records an attributed
   human opt-in rather than paternalistically banning choice—and every
   collective or participant retains clean exit with clear data boundaries.
   *(Employment boundary: in hierarchical employment such as fixed-term PKWT
   contracts, worker opt-in is not free consent and individual exit carries
   livelihood cost; the system therefore never treats employee opt-in as a
   legal shield, and no dial override may waive statutory labor or
   data-protection obligations.)*

---

## 3. Five Working Principles (v0.5 — Ratifiable by Each Collective)

*(Explicitly labeled **Working Principles**, not "Immutable," until ratified by
real human collectives in the field.)*

1. **Data Custody, Minimisation & Exit:**
   Data stays with its legal/moral owner under explicit purpose, retention, and
   access-disclosure rules; collect only what is needed; exit without software
   lock-in or data-export penalty *(noting that in employment hierarchies,
   software cannot remove livelihood or contract-renewal costs—see Physics Law
   3)*. Split collective storage cleanly into **`B-ledger`** (append-only
   published outcomes, minimal personal data, crypto-shredding/redaction plan
   for erasure) and **`B-work`** (mutable drafts, Layer 2 Child Helper
   sandboxes, retention- and legal-hold-governed).
2. **Every Record Tells the Truth About Its Origin:**
   Every field in `B-ledger` carries:
   - **Provenance class:** `human-entered`, `computed-from-human-entered`,
     `system-recorded` (for deterministic runtime observations such as cutoff
     ticks, schedule firings, and verified delivery receipts),
     `ai-extracted-human-confirmed`, `ai-cleared` (only when explicitly enabled
     on the AI Authority dial), or `ai-inferred`.
   - **Epistemic state (strictly closed 5-state enum):** `reported`,
     `observed`, `verified`, `disputed`, or `corrected` *(kept strictly
     separate from operational workflow statuses such as `count unverified`,
     `scaled_down_acoustic`, or `dispute_outcome: upheld`)*.
   Under safe defaults, deterministic blocking/clearing rules consume **only**
   `human-entered`, `computed-from-human-entered`, and `system-recorded`
   events. When a member confirms a voice-extracted draft via discrete-slot
   read-back, the **confirming tap or Scribe-witnessed attestation is itself a
   `human-entered` commitment event** (allowing deterministic cutoff rules to
   consume it cleanly) while the underlying parsed draft fields retain
   `ai-extracted-human-confirmed` provenance; money entries still require
   confirmation by a second steward who did not handle cash; `ai-inferred`
   values may only attach advisory flags; and `ai-cleared` requires an explicit
   Preset D opt-in under Physics Law 3.
3. **Asymmetric Default & Contestability *(AI May Raise, Never Clear)*:**
   By default, **AI may raise flags or prepare Clay, never silently clear
   exceptions**—unknown, incomplete, or modified legal/safety/financial terms
   route to a qualified human owner. Material decisions record a
   **human-originated rationale** (1–2 spoken/typed lines; explicitly allowing
   *"did not evaluate C"* or *"insufficient evidence"*, with sentence-level
   provenance tags `human-originated` vs. `ai-drafted-accepted` and an
   unedited-acceptance streak monitor that alerts board/oversight). Every
   prompt, routing action, or flag names its accountable human owner or
   deterministic rule source so software never acts as an unattributed
   algorithmic boss or a two-way accountability sink (*"the system routed it /
   flagged you"*). Any person affected by an automated output, hold, flag, or
   omission has a timely route to see it, contest it, and obtain human remedy.
4. **No Unwatched Watchers (Separation of Powers):**
   The person who configures a control is never its sole reviewer. A short list
   of **Protected Parameters** (approval caps, materiality thresholds, audit
   rates, verifier pool rules, `B-work` retention, prompt/model routing changes
   affecting who gets heard or paid, Division Specialist scope ceilings,
   `Memory Write Policy`, `Cross-Division Bridge` mode, and `Lazy Consensus`
   eligibility) requires dual-steward approval, a cooling-off window, and
   auditable change logs. Money entries require a **second confirmer who did
   not handle the cash**.
5. **Precondition & Anchor Gating (Off by Default Without Both):**
   Every high-stakes mechanism declares its real-world preconditions ($k$, $N$,
   operational queue capacity), its applicable jurisdictional legal baseline
   (e.g., Indonesian UU PDP, PKWT labor rules—never generic foreign labels),
   and its named, funded external human anchor (e.g., statutory village BPD /
   *Musdes* / Inspektorat Daerah, funded external audit counsel, or LPSK
   strictly for criminal proceedings—never phantom internal "Ethics Quorums").
   **Default state is OFF when either precondition or human anchor is absent**;
   turning it on anyway requires an explicit, logged risk-acceptance override
   under Physics Law 3 (and never waives statutory law).

**Precedence when principles collide:** The Three Physics Laws outrank all
Working Principles; applicable statutory law and physical/reporter safety
outrank routine transparency; and offboarding revokes routine `B-work` access
while preserving a documented, bounded contestability route for disputed
`B-ledger` records.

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

1. **Preset A — "Quiet Circle" *(Volunteer / Grassroots / *Sinau Bareng*-Inspired Collectives)***:
   - *Posture:* Invitational prompts, rotating voluntary stewardship
     (*amanah*), **Visible Solidarity + hard scale-down cutoff** (e.g.,
     acoustic gathering if sound unclaimed by T-48h), Zero-App Inclusion with
     **read-back confirmation** for elders/non-app members, observable
     fact-only checks (with dead-check detector), 2-person *kas* confirmation,
     1-page **Candlelight** offline sheet + voice reconciliation, and
     Deterministic Friction Digest. Zero ZKP/crypto theater
     (see fictionalized composite [`simulations/01-maiyah-sinau-bareng.md`](simulations/01-maiyah-sinau-bareng.md)—inspired by public *Sinau Bareng* literature, with no affiliation to any real chapter).
   - *Trade-off accepted:* Prioritizes brotherhood (*seduluran*), human voice,
     and low friction over adversarial courtroom forensics.
2. **Preset B — "Clean Enterprise" *(SMEs / Fiduciary Organizations / Agencies)***:
   - *Posture:* Strict collective perimeter (`B-ledger` + `B-work`), **AI
     raises / never clears** (unknown/changed clauses always route to Legal),
     **blind receiving + three-way match** (replacing fragile Silent Hold),
     human-originated rationale on material spends, protected Spine parameters
     with dual-steward approval, explicit jurisdictional rules (e.g.,
     Indonesian UU PDP / PKWT / LPSK), and named external audit anchor
     (see [`simulations/02-midsize-operating-company.md`](simulations/02-midsize-operating-company.md)).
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
[ COLLECTIVE PERIMETER — Plane 2, Governed, Access-Controlled, Offboard-Revocable ]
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
  │   receipt hashes (explicitly noting two limits: without preserved       │
  │   preimages or an external witnessed log, hashes become unverifiable    │
  │   if Plane 2 deletes the artifact; even valid receipts establish        │
  │   acknowledgment of what was shown, not completeness/omissions without  │
  │   an independent versioned source register).                            │
  └─────────────────────────────────────────────────────────────────────────┘
```

---

## 6. Governance Tiers (v1 Active vs. Deferred Horizon)

Changes are classified by **real-world consequence**, not merely technical
reversibility (for example, a Tier 1 queue shift can expire a time-sensitive
opportunity or skew fairness).

- **Tier 0 — Personal Ergonomics** *(Active v1, opt-in; never treated as free
  consent in employment hierarchies)*: Summary depth, timing, chat/voice
  channel preference, instant 1-click undo.
- **Tier 1 — Tactical Coordination** *(Active v1, transparent)*: Draft Clay
  preparation, agreed reminders, open-role visibility, Candlelight export.
  *(In fiduciary settings, any load-balancing or routing affecting fairness
  publishes a monthly allocation summary to prevent hidden office politics.)*
- **Tier 2 — Routine / Process Changes** *(Human-run in v1 via Deterministic
  Friction Digest)*: Humans inspect plain deterministic counts over coffee or
  retrospectives and decide directly whether to pilot a tweak for 2 cycles.
  **Tier 2 human trials may never bypass Protected Parameters or Tier 3–4 Spine
  approval thresholds.**
- **Tier 3–4 — Structure, Protected Parameters & Spine DNA** *(Strictly
  Human-Owned)*: Protected Spine parameters require dual-steward ratification
  and cooling-off; Tier 4 values/mandate stay strictly human-governed.

---

## 7. Frozen Scope Boundaries: v1 Pilot vs. Phase 2+ Candidate vs. Deferred Horizon

To preserve the Review 02A 45% cut (9 of 20 earlier mechanisms trimmed) and
enforce strict Stage-1-caller discipline (Reviews 04–08 & `INS-083`), the corpus
separates **three strictly distinct tiers**. During the circle's 1 un-scored
human-only `Path O` run-in cycle and ~60-day human-only Baseline Cycles 1–2
runway, Milestone 1
([`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.5 §4)
lands **only** Elzoo Pieces with a direct Stage 1 caller (`PRs 1A`–`1E-2`, with
zero incumbent third-party chat providers in Milestone 1), while **100% of
Tier 2 (Phase 2+ / `M5`) and Tier 3 (Horizon) machinery remains strictly
frozen** until [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.7 evaluates to
`:pass` under its **Denominator-Normalized 4-Part Continuation Formula** (§6):

| Tier | What Is Included |
| --- | --- |
| **1. Active v1 Pilot Wedge** *(Single Authoritative Spec: [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.7; Master Plan: [`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.5)* | Strict subset of Preset A only: Stage 1 tool-less, keyed-HMAC `reference_only` single Quiet Steward (`06`), one **Circle Ritual** handoff (`08` / `07` `Quiet Amanah` claim + Event-Night 1st/2nd no-show via policy-neutral 15-command `workflow/human-commitment` outside Runs), primary Stage 1 locked channel **`Path O`** (Owned Sovereign Collective PWA via consumer `Doors.OwnedPwa`, with 1 un-scored human-only run-in cycle before Baseline Cycles 1–2; incumbent `Path T` / `Path W` optional/deferred to future cohorts), Scribe-witnessed elder read-back & backup promotion, contact-free `Edition M.C` `SVG + PNG` Candlelight card (plus atomic `CacheStorage` offline card), split audio/text 24h staging with 1-day bucket lifecycle backstop, Format-2 vaulted `call_sign` & `handle`, separate-origin Level 1 Control Desk with WebAuthn/TOTP step-up verifications, and the exact Level 0 governance surface in `02-v1-pilot-wedge.md` §5. |
| **2. Phase 2+ Post-Pilot Candidate Scope (`Milestone 5`)** *(Conceptually Hardened, Frozen Until Pilot Evaluates `:pass` on `02` v0.7 §6)* | Optional/deferred incumbent chat adapters (`PRs 1E-3..4`: `integration/chat-channel`, `integration/chat-telegram`, `integration/chat-whatsapp-cloud` for future cohorts electing `Path T`/`Path W`); `workflow/wait-for-person` `route_correlated/3`; 2-level space migration on `state/memory-record` & `integration/search-data` + reference-bearing `assembly/knowledge-ingest`/`ai-embedding`; Preset B/C fiduciary controls (2-person *kas* confirm, Blind Receiving + 3-way match, Statutory Treasury Coexistence, `M-of-N` distinct-approver dual-control); perimeter-safe Layer 2 Child Helper (`B-work`); human-originated rationale + unedited-acceptance streak monitor; Preset D `ai_cleared` overrides; fact-only checks with dead-check alert; Stage 2 Member Concierge + Division Specialists + rate-limited deterministic non-LLM Cross-Division Summary Endpoints ([`06-ai-network-topology.md`](06-ai-network-topology.md)); enterprise Accountability & Decision Aggregation presets ([`07-accountability-frameworks.md`](07-accountability-frameworks.md)); OKR, Kanban, Case Queue & Annual Public Budget presets + Receipt-Bound Offboarding Dispute Tokens ([`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md)). |
| **3. Deferred Horizon** *(Preserved, Strictly OFF)* | Plane 1 Sovereign Personal Agent, personal vaults & pairwise sync; [Schrödinger Record escrow](sidequests/01-schrodinger-note.md), blind indexing & ZKP Zone C pools; Silent Hold *(superseded by Blind Receiving + 3-way match)*; Autonomous Plane 3 5-contract RSI engine & personal coaching; automated worker profiling / talent placement; heavy architectural compilers (Zachman / full ERP modeling); automated qualitative Value-Drift Mirroring; Stage 3 federated cross-collective agent protocols, `integration/ratahq` cross-app passports & `Sidequest 02`. |
