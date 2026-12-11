# Insight & Evolution Log

Status: Reconciled (**v0.5+**, 2026-12-11 — across Core Model & Tracks 1–6).
Append-only ledger of conceptual insights from design discussions. Earlier
ideas are **never silently deleted** when refined, deferred, or superseded;
their progression and rationale are preserved here so reasoning remains
traceable.

Status values:
- `active` — Currently active in the v0.5+ working model and v1 scope.
- `refined` — Preserved in spirit, sharpened or constrained by later insight.
- `deferred` — Valid long-term horizon concept, explicitly **OFF by default in
  v1** until preconditions, payers, and real institutional anchors exist.
- `superseded` — Replaced or lifted into a broader framing (original preserved).

---

### INS-001 — Inversion of Prompting ("AI Prompts Humans")
- **Status:** `refined` *(scoped to backstage coordination & editable Clay in v0.5 by `INS-027` and `INS-036`)*
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** Today AI acts as an edge assistant while humans manually
  manage central workflow coordination. Invert the loop: apply multi-agent
  swarm patterns to the central flow and disposition layer so AI handles most
  execution, preparation, tracking, and routing, and **prompts humans** with
  prepared context when human judgment, authority, or action is required.
- **Refinement (v0.5):** Preserved the inverted backstage-coordination loop,
  but strictly scoped AI to backstage synthesis, tracking, and editable **Clay**
  (`INS-025`, `INS-027`, `INS-036`)—never silent clearing/execution or
  unattributed algorithmic bossing.

### INS-002 — Human-Owned Spine & Active Cross-Cutting Concerns
- **Status:** `refined` *(auto-clear clause removed in v0.5 by `INS-036`)*
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** The Spine is owned by humans (founders/governance) and
  encompasses not just hierarchy/vision but **cross-cutting concerns**
  (finance, legal, compliance, security, quality, HR, risk). AI turns
  cross-cutting rules from passive shelfware or manual bottlenecks into active
  runtime guardrails that auto-clear compliant work and escalate exceptions to
  cross-cutting owners.
- **Refinement (v0.5):** Kept active Spine guardrails, but **removed AI
  "auto-clear"** as the safe default (`INS-036`: **AI may raise, never
  clear**). Only deterministic rules over positively identified `human-entered`
  or `computed-from-human-entered` inputs may clear standard bounds; unknown or
  AI-classified terms always route to humans unless a collective explicitly
  unlocks bounded AI clearing under Preset D with truthful `ai-cleared`
  provenance.

### INS-003 — Branch Workers, Context/Stake Delivery & RACI Retention
- **Status:** `refined` *(generalized into the 9-verb Canonical Accountability Kernel & pluggable framework presets in `INS-056`–`INS-059`)*
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** Organizations may be hierarchical or simply divided by
  labor. Branch workers receive targeted prompts carrying their relevant
  context and stake so they can act effectively. Accountability structures like
  RACI remain necessary—especially keeping ultimate **A (Accountable)**
  human-owned even when AI handles much of **R** and orchestrates **C/I**.
- **Refinement (Track 5):** Generalized RACI into one canonical 9-verb kernel
  compiling RACI, RASCI/RACI-VS, DACI, RAPID, MOCHA, CRIB, Quiet *Amanah*, and
  pluggable Decision Aggregation rules ([`07-accountability-frameworks.md`](07-accountability-frameworks.md)),
  with strict AI-eligibility limits per verb.

### INS-004 — AI Worker Profiling for Adaptive Prompting & Talent Placement
- **Status:** `deferred` *(refined in v0.1; deferred out of v1 in v0.5)*
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** Observing how humans interact with prompted work enables AI
  to profile each worker to prompt them more effectively and potentially place
  them in better positions matching their talent.
- **Refinement & Deferral:** Split into ergonomic preferences (opt-in Tier 0)
  vs. capability/placement insights; automated worker profiling & talent
  placement carry the highest surveillance-perception risk for the lowest v1
  value and are explicitly deferred out of v1.

### INS-005 — Structured Goal Hierarchy, Recurring Work & Spine Framework Placeholder (e.g., Zachman)
- **Status:** `superseded` *(lifted into `INS-006`, `INS-007`, `INS-039`, and `INS-060`)*
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** Organizations need structured alignment across vision,
  long-term goals, short-term goals, recurring tasks, and ad-hoc work. Maybe
  adopt Zachman (or another framework) on the Spine, or provide a placeholder
  letting organizations choose their framework.
- **Why evolved:** Hardcoding or centering on existing frameworks risked
  inheriting their rigidity and cornering the system (`INS-007`). Re-framed
  into a Kernel + Lenses model (`INS-006`), lifted into a configurable Spectrum
  of Dials + Starter Presets (`INS-039`), and distilled into a lightweight
  4-primitive Work & Cadence Kernel (`INS-060`).

### INS-006 — Universal "ORGANIZE" Kernel + Pluggable Framework Lenses
- **Status:** `refined` *(heavy Zachman/ERP compilers remain deferred; lightweight operational kernels matured in `INS-056`–`INS-062`)*
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** Separate six universal organizational invariants (Intent
  Tree, 4 Work Modes, Topology & Actors, Authority/Accountability,
  Spine/Policies, Flow/Disposition Engine) from selectable methodology lenses
  (Zachman as Spine completeness lens, OKR/EOS for intent, RACI/DACI/Holacracy
  for authority, Disposisi/SOP/Kanban for flows).
- **Refinement & Deferral (v0.5 → Tracks 5–6):** Reviews 02A & 02B showed that
  heavy architectural completeness compilers (Zachman / full ERP modeling) are
  premature and remain deferred. However, the lean runtime interfaces did
  crystallize cleanly into two tiny canonical kernels—Track 5 Accountability &
  Decision Aggregation ([`07-accountability-frameworks.md`](07-accountability-frameworks.md))
  and Track 6 Work/Cadence, Contestability & Exchange
  ([`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md))—while
  keeping the v1 Pilot Wedge strictly bounded to one recurring Circle Ritual.

### INS-007 — The Organization (Machine) ↔ Organism Spectrum
- **Status:** `active` *(integrated into Dial 2 & Starter Presets in `INS-039`)*
- **Origin:** Session 1 (2026-12-10)
- **Idea:** Existing frameworks are rigid largely because historical technology
  and manual human coordination made continuous structural evolution impossible.
  An AI back-layer allows a collective to sit anywhere on a **Machine ↔
  Organism** spectrum—keeping rigid prescribed frameworks where desired, or
  evolving organically to discover its optimal shape (and supporting hybrid
  plasticity per branch).

### INS-008 — Human-AI Recursive Self-Improvement (Co-Evolution) & Pace Layering
- **Status:** `deferred` *(replaced in v1 by human-led Friction Digests)*
- **Origin:** Session 1 (2026-12-10)
- **Idea:** Extend the concept of Recursive Self-Improvement (RSI) to
  human-AI collaboration so a collective continuously improves how its people,
  AI agents, workflows, and resources fit together. Stabilized via biological
  **pace layering** (Fast nervous system / Medium human-ratified structure /
  Slow human-owned DNA Spine) so adaptation does not devolve into chaos.
- **Why deferred:** Small-$N$ collectives do not have the statistical volume
  for autonomous RSI; v1 uses deterministic Friction Digests reviewed by humans.

### INS-009 — Standalone, Pluggable Metacognitive (RSI) Engine
- **Status:** `deferred` *(preserved for high-$N$ collectives & technical services)*
- **Origin:** Session 1 (2026-12-10)
- **Idea:** The metacognitive evolution loop deserves to be its own decoupled,
  reusable system—not buried inside the org workflow—so it can plug into many
  targets (human collectives, servers, services, operational topologies) via
  five standard contracts: Observation/Signals, Fitness & Invariants, Mutable
  Surface, Bounded Experimentation, and Ratification Gate.

### INS-010 — Micro-Incremental Adaptation ("Boiling Frog" → Consent-Bounded Micro-Adaptation)
- **Status:** `refined` *(psychologically paced automation deferred in v0.5)*
- **Origin:** Session 1 (2026-12-10)
- **Original intuition:** Use AI's psychological understanding of workers to
  introduce changes in very small increments—like the "boiling frog" metaphor—so
  humans adapt smoothly without big-bang resistance or whiplash.
- **Refinement:** Kept the core mechanism (**small, psychologically paced,
  tested micro-increments / Kaizen**), but explicitly rejected covert
  manipulation. All micro-adaptations must be **consent-bounded, transparent
  (changelog visible), and reversible (1-click undo/freeze)** to preserve human
  sovereignty and long-term trust.
- **Refinement (v0.5):** Psychologically paced automated adaptation is deferred
  alongside automated worker profiling (`INS-004`) and autonomous RSI
  (`INS-008`, `INS-009`). Active v1 retains only opt-in Tier 0 personal
  ergonomics (1-click undo, never treated as free consent in employment
  hierarchies) and transparent, human-run 2-cycle trials (`INS-023`).

### INS-011 — Living Philosophy: Core Values as Operational Fitness Function
- **Status:** `deferred` *(qualitative compilation deferred in v0.5)*
- **Origin:** Session 1 (2026-12-10)
- **Idea:** Many organizations post "Core Values" without understanding why they
  exist because values are disconnected from daily operations. Here, a
  collective starts with pragmatic baseline goals (profit, community impact,
  service reliability) while remaining open to unique human values—encoding
  philosophy directly as **operational trade-off rules**, surfacing value
  tensions in human briefs, and **mirroring value drift** when actions diverge
  from stated principles.
- **Why deferred:** Reviews 01 and 02A/02B showed that qualitative virtues
  (*ikhlas*, *seduluran*) do not safely compile into automated drift detectors
  without Goodhart gaming; automated Value-Drift Mirroring is deferred until
  values are explicitly paired with human-chosen operational metrics and
  hypothesis labeling.

### INS-012 — Unified 5-Tier Adaptation & Governance Ladder (Tiers 0–4)
- **Status:** `refined` *(Tiers 0–1 active in v1; Tiers 2–4 human-run / deferred automation)*
- **Origin:** Session 1 (2026-12-10)
- **Idea:** Unify blast radius, pacing/reversibility, and mutation authority
  into five tiers: Tier 0 (Personal Ergonomics), Tier 1 (Tactical Flow), Tier 2
  (Local Process), Tier 3 (Structure & Roles), and Tier 4 (DNA / Spine,
  strictly human-owned).
- **Refinement (v0.5):** Classify changes by **consequence** (not just
  reversibility—a Tier 1 queue shift can expire a real opportunity), publish
  monthly Tier 1 allocation summaries in fiduciary settings, and guard
  Protected Parameters with dual-steward approval (`INS-037`).

### INS-013 — Day-0 Bootstrap: Discover (Scrape + Interview + Verify) → Shadow → Wedge
- **Status:** `refined`
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** Onboard messy real-world organizations through
  human-friendly interfaces: scrape digital material + interview humans to
  draft an inferred Spine for verification, calibrate in Shadow Mode, then
  activate one bounded Wedge.
- **Refinement (v0.5):** Reviews 01 & 02A noted that messy SMEs and grassroots
  circles run on verbal habits (scraping captures aspirational shelfware;
  interviews receive polite deflection). Start directly with **one consented
  observable handoff wedge** ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md))
  measured honestly against a plain pinned chat baseline.

### INS-014 — "Schrödinger Note" → "Schrödinger Record" (Reality Grounding, Deterrence & Accountability)
- **Status:** `deferred` *(demoted to Deferred Horizon in v0.5 after Reviews 01, 02A & 02B)*
- **Origin:** Session 1 (2026-12-10)
- **Original placeholder:** User-originated deep concept addressing how the
  system stays grounded in messy real-world human/physical reality, with a
  working hypothesis that it also integrates with failure modes and
  accountability.
- **Matured concept (v0.2):** Flip risk asymmetry via superposition: one
  private raw channel producing an immutable locked vault, curated work
  reports, and anonymous pre-emptive Spine nudges.
- **Why deferred (v0.5):** Perimeter Sovereignty (corporate IP / UU PDP)
  removed bulk work routing through personal vaults; small incident witness
  pools break ZKP anonymity ($k < 25$); and real institutional custodians,
  blind-indexing policy, and Plane 1 funding remain prerequisites. Preserved in
  [`sidequests/01-schrodinger-note.md`](sidequests/01-schrodinger-note.md).

### INS-015 — Dual-Agent Trust Boundary (Personal Trusted Agent ↔ Organizational AI)
- **Status:** `deferred` *(contradicted by Perimeter Sovereignty for corporate briefs; deferred in v0.5)*
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** Give each individual their own **Personal Trusted Agent**
  that holds raw reality locally, seals the vault, distills safe reports on the
  worker's side, and cross-checks incoming Organizational AI briefs via signed
  source provenance.
- **Why deferred (v0.5):** Reviews 01, 02A & 02B exposed that under Perimeter
  Sovereignty, an off-perimeter Personal Agent cannot access corporate sources
  to cross-check briefs. Furthermore, without preserved preimages or an
  external witnessed log, receipt hashes become unverifiable if Plane 2 deletes
  the artifact—and even valid receipts establish acknowledgment of *what was
  shown*, not completeness (`coverage unknown` on omitted clauses absent an
  independent versioned source register). Preserved for Preset D / future
  funded Plane 1 architectures.

### INS-016 — Honest ZKP & Cryptographic Split
- **Status:** `deferred` *(chaffing & incident ZKP deferred in v0.5)*
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** Separate semantic distillation from math: Hash + Merkle
  timestamps with steady **chaffing**, **ZKP Set-Membership + Nullifiers**,
  **$k$-anonymity pools + temporal jitter**, and **M-of-N threshold unsealing**.
- **Why deferred (v0.5):** Media/timing spikes broke chaffing; removing
  chaffing with separate risk nullifiers restored timing correlation; and real
  incident witness sets are almost always $k < 25$ (while diffuse climate
  surveys do not require ZKP). Deferred until preconditions hold.

### INS-017 — Two Seal Classes (Personal Shield vs. Coercion-Resistant Escrow)
- **Status:** `deferred` *(blocked on external anchor & blind-indexing policy in v0.5)*
- **Origin:** Session 1 (2026-12-10)
- **Idea:** Split sealed records into **Class A** (owner-readable shield) and
  **Class B** (M-of-N threshold-locked escrow resistant to on-the-spot boss
  coercion).
- **Why deferred (v0.5):** Requires a real funded external custodian (no
  phantom SME "Ethics Quorum") and a solved blind-indexing metadata policy;
  Class A remains exposed under unlocked-phone inspection.

### INS-018 — Independent Person-Owned Service & 3-Plane Society Architecture
- **Status:** `deferred` *(Plane 1 deferred out of v1; linkage caveat logged)*
- **Origin:** Session 1 (2026-12-10)
- **Idea:** **Personal Trusted Agent + Schrödinger Record** as an independent
  person-owned service syncing selectively across workplace, school, community,
  and civic collectives under pairwise cryptographic unlinkability.
- **Refinement & Deferral (v0.5):** Requires a sustainable non-employer payer
  and must honestly state that a shared Plane 1 host or chat phone number
  remains a linkage point outside pairwise collective keys. Deferred out of v1.

### INS-019 — Symmetric RSI on the Individual (Personal Self-Development / Life Coach)
- **Status:** `deferred` *(deferred out of v1 in v0.5)*
- **Origin:** Session 1 (2026-12-10)
- **Idea:** Plugging Plane 3 into Plane 1 naturally produces an opt-in private
  self-development / life-coaching loop aligned with the individual's own
  values and whole-life load.
- **Why deferred:** Out of v1 scope and a consent minefield if ever adjacent to
  employment; deferred alongside Plane 1 and Plane 3.

### INS-020 — Crystal-Clear Three-Zone Data Ownership & Publication Gate Boundary
- **Status:** `refined` *(Zone B split into `B-ledger` and `B-work` in v0.5; Zones A & C deferred)*
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** Split Zone A (Personal Vault, 100% individual-owned),
  Zone B (Published Collective Ledger, 100% collective-owned with dual-sided
  receipts), and Zone C (Anonymous Systemic Signals).
- **Refinement (v0.5):** Review 02A & 02B caught that a single Zone B cannot be
  both append-only/permanent and mutable/erasable under UU PDP retention rules,
  and that "100% owned" leaves disputed/multi-party disclosures unassigned.
  Zone B is split cleanly into **`B-ledger`** (append-only, minimal PII,
  provenance-tagged) and **`B-work`** (mutable drafts/Layer 2, retention- and
  legal-hold-governed, with explicit exceptional-access disclosure). Zones A
  (Plane 1 personal vaults) and C (ZKP anonymous pools) are deferred out of v1.

### INS-021 — Cultural Superpower of Schrödinger Record: Solving *Pekewuh / Sungkan*
- **Status:** `refined` *(anonymous bot flagging retired for small circles; replaced by observable fact checks + rotating pair + warm *tabayyun*)*
- **Origin:** Session 1 — Simulation 01 (2026-12-10)
- **Original idea:** Use Schrödinger Record in harmony-first / *pekewuh*
  cultures so people can raise discomfort without playing "the bad loud mouth."
- **Refinement (v0.5):** Reviews 01 & 02A/02B showed that anonymous bot alerts
  in a 15-person *Reboan* breed instant paranoia (*"who snitched to the bot?"*)
  and fail at answer time. Small circles instead use **observable fact-only
  checks** (rotating pair + dead-check detector), a private reopen path, and
  warm human *tabayyun* for interpersonal judgment.

### INS-022 — Invitational Prompting, Capacity Shielding & Rotating *Amanah*
- **Status:** `refined` *(hardened with Visible Solidarity, hard scale-down cutoff & Preset A scoping in v0.5)*
- **Origin:** Session 1 — Simulation 01 (2026-12-10)
- **Original idea:** Shift volunteer prompts to invitational, guilt-free,
  capacity-shielded briefs with rotating voluntary stewardship (*amanah*).
- **Refinement (v0.5):** Restricted capacity shielding strictly to Preset A
  (volunteer circles—never employment hierarchies); added **Visible
  Solidarity** + a **hard scale-down cutoff** (e.g., acoustic gathering if
  sound unclaimed by T-48h) so declining is genuinely guilt-free without
  leaving events unstaffed or implicitly shaming one known gear owner.

### INS-023 — "Experiment While Laughing" (Playful, Immediate-Feedback Tier 2 RSI)
- **Status:** `active` *(powered in v1 by plain Deterministic Friction Digests; automated RSI deferred)*
- **Origin:** Session 1 — Simulation 01 (2026-12-10)
- **Idea:** Process evolution works best in living collectives when framed as
  lightweight, transparent, reversible human trials whose real outcome everyone
  experiences on the very next cycle.

### INS-024 — Zero-App Inclusion (Software Never Gatekeeps Belonging)
- **Status:** `refined` *(hardened with elder read-back confirmation in v0.5)*
- **Origin:** Session 1 — Simulation 01, Bad Day 1 (2026-12-10)
- **Original idea:** Meet elders and non-app members on existing chat/voice
  channels without forcing new app installs.
- **Refinement (v0.5):** Review 02B highlighted that input access alone is not
  equal voice—non-app elders must **hear the recorded summary back and be able
  to correct mistakes before anyone acts**.

### INS-025 — AI Outputs Are Always "Clay," Never "Verdicts"
- **Status:** `active` *(strengthened into `INS-036`: AI may raise, never clear)*
- **Origin:** Session 1 — Simulation 01, Bad Day 2 (2026-12-10)
- **Idea:** AI prepares raw structural clay while humans keep authentic public
  voice and final meaning; nudges never accuse or act as verdicts.

### INS-026 — Warm Handoff Ledger & "Candlelight Mode" (Graceful Offline Degradation)
- **Status:** `refined` *(paired with voice reconciliation, 2-person money confirmation & paper PII limits in v0.5)*
- **Origin:** Session 1 — Simulation 01, Bad Day 3 (2026-12-10)
- **Idea:** Shared operational state enables instant Warm Handoffs; critical
  events export a dated **1-page offline/printable Candlelight sheet** with
  explicit privacy limits on printed personal details, reconciled afterward via
  a short human-confirmed voice note (and 2-person confirmation for money).

### INS-027 — Core Design Ethos: Quiet Stewardship (*Pamomong* / Calm Backstage Caretaker)
- **Status:** `active`
- **Origin:** Session 1 — Simulation 01 Reflection (2026-12-10)
- **Idea:** The defining UX and behavioral invariant: AI works quietly in the
  background—remembering forgotten details, surfacing plain facts, and gently
  nudging collectives toward their purpose—with zero obnoxiousness and zero
  spotlight-stealing, freeing humans to stay human with one another.

### INS-028 — Signal Fusion (Anonymous ZKP Human Corroboration + Objective Telemetry)
- **Status:** `deferred` *(objective fraud telemetry active under Preset B; ZKP fusion deferred in v0.5)*
- **Origin:** Session 1 — Simulation 02 (2026-12-10)
- **Idea:** Combine anonymous ZKP witness signals with objective financial or
  operational anomalies to cut false positives. Objective telemetry (vendor
  beneficial-owner overlap, price benchmarks, rolling spend) stays active in
  Preset B; ZKP fusion is deferred until $k \ge 25$ incident pools exist.

### INS-029 — Coerced-Compliance Shield (Class B Contemporaneous Dissent)
- **Status:** `superseded` *(superseded by `INS-033`, then `INS-038`)*
- **Origin:** Session 1 — Simulation 02 v0.1 (2026-12-10)
- **Original idea:** Allow a coerced worker to sign a false Zone B receiving
  log while sealing a timestamped Class B coercion note.
- **Why superseded:** Red-Team Review 01 showed this causes immediate bad
  payout, active legal complicity, and a pre-baked alibi loophole for colluding
  insiders.

### INS-030 — Three-Layer Human-AI Communication Abstraction & Isolated Child Helper Sessions
- **Status:** `refined` *(hardened across Reviews 01, 02A & 02B)*
- **Origin:** Session 1 (2026-12-10)
- **Original idea:** Mother Thread (Layer 1) + Isolated Child Helper Session
  under Plane 1 (Layer 2) + Raw Sovereign Stream (Layer 3).
- **Refinement (v0.5):** Layer 2 Child Helper lives strictly inside the
  collective's governed `B-work` perimeter (explicitly disclosing retention and
  non-privileged discovery status); Layer 1 commits require **human-originated
  rationale** (`INS-038`) rather than AI-extracted rationales; Layer 3 Personal
  Vault is deferred out of v1.

### INS-031 — Five Canonical Principles → Three Physics Laws + Five Working Principles
- **Status:** `refined` *(evolved into `INS-039` in v0.5)*
- **Origin:** Session 1 — Post-Red-Team Synthesis (2026-12-10)
- **Original idea:** Five "immutable" canonical principles resolving situational
  custom hacks vs. universal architecture.
- **Refinement (v0.5):** Dropped premature "immutable" label; separated **Three
  Physics Laws** (Truthful Provenance, Visible Posture/Power Map, Informed
  Consent & Exit) from **Five Ratifiable Working Principles** incorporating
  Contestability, Separation of Powers, and `AI may raise, never clear` so the
  substrate stays empowering rather than paternalistic (`INS-039`).

### INS-032 — Clear Tri-Partite Separation: Human vs. Deterministic Algorithm vs. AI
- **Status:** `refined` *(paired with Design Power & Authority Map in `INS-037`)*
- **Origin:** Session 1 — Post-Red-Team Synthesis (2026-12-10)
- **Idea:** Publicly narrate three clean spheres—Humans, Deterministic
  Algorithms, and AI—answering fear of AI replacing or silently ruling over
  humans. Paired in v0.5 with a **Power Map** (`INS-037`) because modality
  alone hides opposing human powers (especially `Operator/Admin`).

### INS-033 — Silent Hold / Masked Exception
- **Status:** `superseded` *(superseded by `INS-038` Blind Receiving after Reviews 02A & 02B)*
- **Origin:** Session 1 — Post-Red-Team Synthesis (2026-12-10)
- **Original idea:** Disguise a pressured clerk's hold inside a 10% random
  automated audit queue.
- **Why superseded:** Reviews 02A & 02B demonstrated analytically that Bayes'
  theorem breaks the 10% mask (~82% odds against the clerk; masking requires an
  unsustainable 33%+ physical recount rate), count/reason fields contradict
  truthful ledgers or leak to admins, and queues can be overloaded. Replaced by
  **Blind Receiving + Three-Way Match** (`INS-038`).

### INS-034 — Regime-Matched Safeguards ($k \ge 25$ ZKP Floor, Universal Routine Checks & Visible Solidarity)
- **Status:** `refined` *(refined into fact-only checks, scale-down cutoff & independent per-mechanism gates in v0.5)*
- **Origin:** Session 1 — Post-Red-Team Synthesis (2026-12-10)
- **Refinement (v0.5):** Dropped whole-organization "Regime A/B" labels (each
  mechanism gates independently on its own preconditions & anchor); narrowed
  universal checks to observable facts with dead-check detection; paired
  Visible Solidarity with a hard scale-down cutoff.

### INS-035 — Human Rationale Commit & Anti-Priesthood Spine Audit
- **Status:** `refined` *(strengthened to human-originated rationale & protected parameters in `INS-037`/`INS-038`)*
- **Origin:** Session 1 — Post-Red-Team Synthesis (2026-12-10)
- **Refinement (v0.5):** AI-extracted rationales move the rubber stamp one step
  later; rationales must be **human-originated** with sentence provenance and
  unedited-acceptance monitoring, and Spine audits must protect a named list of
  **Protected Parameters** via dual-steward approval + cooling-off.

### INS-036 — Asymmetric Automation ("AI May Raise, Never Clear") & Record Provenance Classes
- **Status:** `active`
- **Origin:** Session 1 — Post-Review 02A/02B Synthesis (2026-12-11)
- **Idea:** Ban silent AI auto-clearing as the safe default—if an AI classifier
  misses a changed legal clause, deterministic gates never fire. Tag every
  `B-ledger` field with explicit provenance (`human-entered`,
  `computed-from-human-entered`, `ai-extracted-human-confirmed`, `ai-cleared`,
  `ai-inferred`) and epistemic state (`reported`, `observed`, `verified`,
  `disputed`, `corrected`), kept distinct from workflow statuses such as
  `verification pending`. Under safe defaults, deterministic blocking/clearing
  rules consume only the first two provenance classes;
  `ai-extracted-human-confirmed` may inform operational coordination (requiring
  a second non-cash-handling confirmer for money) but may not unilaterally
  clear fiduciary/legal gates; `ai-inferred` stays advisory only; and
  `ai-cleared` requires an explicit Preset D opt-in.

### INS-037 — Power & Authority Map (`Operator/Admin`, `Model Vendor`), Protected Parameters & Contestability
- **Status:** `active`
- **Origin:** Session 1 — Post-Review 02A/02B Synthesis (2026-12-11)
- **Idea:** Complement the public Human/Algorithm/AI split with an explicit
  **Power Map** (`Owner/Board`, `Manager`, `Worker/Volunteer`,
  `Operator/Admin`, `Model Vendor`, `External Anchor`). Protect critical Spine
  parameters via dual-steward approval and cooling-off ("No Unwatched
  Watchers"), require 2-person confirmation on money, and grant every affected
  person a timely **Contestability & Human Remedy** path.

### INS-038 — Human-Originated Rationales & Blind Receiving + Three-Way Match
- **Status:** `active`
- **Origin:** Session 1 — Post-Review 02A/02B Synthesis (2026-12-11)
- **Idea:** (1) On material fiduciary decisions, the human originates 1–2 lines
  of rationale (permitting *"did not evaluate C"* / *"insufficient evidence"*),
  AI only tidies, and unedited-acceptance streaks are monitored. (2) In
  physical/procurement receiving, replace fragile Silent Hold theater with
  standard **blind receiving + three-way match** (or truthful `count
  unverified` / `verification pending`) so coercion cannot force a false
  attestation.

### INS-039 — Three Physics Laws + Spectrum of Dials + Named Starter Presets
- **Status:** `active`
- **Origin:** Session 1 — User Spectrum Insight (2026-12-11)
- **Idea:** Avoid building a paternalistic, over-opinionated system while
  preserving full red-team rigor. Enforce only **Three Physics Laws**
  (Truthful Provenance, Visible Posture & Power Map, Informed Consent & Clean
  Exit), expose five tunable posture dials with plain-English risk warnings
  when loosened, and ship **Four Starter Presets** (*Preset A: Quiet Circle*,
  *Preset B: Clean Enterprise*, *Preset C: Hybrid Organism*, *Preset D: Open
  Lab / Custom Experiment*—allowing even consenting AI-led experiments with
  honest `ai-cleared` provenance).

### INS-040 — Village *Gotong Royong* Hybrid (Preset C Archetype — Modernizing Old Wisdom)
- **Status:** `active`
- **Origin:** Session 1 — User Village Inquiry (2026-12-11)
- **Idea:** An Indonesian village (*Desa*) is the quintessential Preset C
  hybrid: strict Preset B fiduciary dials on *Dana Desa / APBDes / BUMDes*
  (blind receiving for infrastructure materials, 2-person disbursement confirm,
  backed by real statutory oversight anchors **BPD + *Musdes***) living
  harmoniously alongside Preset A Quiet Circle dials for *gotong royong / kerja
  bakti / ronda / sambatan* (Zero-App elder read-back, printed noticeboard
  Candlelight sheets, commuter-youth inclusion, scale-down cutoffs, and warm
  human *rembug warga*).

### INS-041 — Integrate `RataHQ` via Elzoo Adapter Piece (Do Not Port)
- **Status:** `active` *(architectural boundary for Track 2; OFF in v1 pilot)*
- **Origin:** Session 1 — Track 1 & `balungpisah/ratahq` Review (2026-12-11)
- **Idea:** Keep `balungpisah/ratahq` as an independent exact-rational Rust
  trust-authority service rather than porting its 16 crates into Elzoo. Doing
  so honors Elzoo's reuse check (`docs/capability-model.md`), preserves
  `RataHQ`'s certified interval arithmetic and conformance gates, and preserves
  separation of powers + cross-app passport portability. Expose it to Elzoo
  apps through a consolidated Integration Adapter Piece wrapping
  `ratahq/sdk/elixir`.

### INS-042 — One Canonical 4-Primitive Societal Loop (Replacing Old-World Silos)
- **Status:** `active` *(horizon north star; v1 pilot remains narrow)*
- **Origin:** Session 1 — Track 1 Societal Expansion (2026-12-11)
- **Idea:** Education, Personal Trackers, Collectives/*Gotong Royong*, and Job
  Markets were separate silos forced by pre-AI coordination and Dunbar's-number
  limits. Unify them as postures on one 4-primitive cycle: **Real Needs**
  (spanning micro-contributions through stable multi-year retainers, with
  formal safety licensing where required) → **Living Humans** (proven craft,
  growth edges, capacity, direction) → **Shared Activity** (Quiet Steward +
  honest `B-ledger`) → **Optional Contextual Memory (`RataHQ`)** (two-way
  functional + referral trust, anti-blacklist abstentions). See
  [`03-societal-ecosystem-ratahq.md`](03-societal-ecosystem-ratahq.md).

### INS-043 — Two-Loops System Change & Paced Choice
- **Status:** `active`
- **Origin:** Session 1 — Track 1 Societal Expansion (2026-12-11)
- **Idea:** Apply the Two-Loops model of system change: honor and coexist with
  Loop 1 (stable salaried employment, formal audits, statutory licensing) while
  growing Loop 2 (organism collectives, scaffolded real *amanah*, contextual
  trust) beside it—letting every individual and collective choose their posture
  and pace freely.

### INS-044 — Honest Boundary on *Ikhlas* (Never Score the Heart; Protect Sincerity Structurally)
- **Status:** `active`
- **Origin:** Session 1 — Track 1 Societal Expansion (2026-12-11)
- **Idea:** No machine can detect *niat* (sincerity of the heart), and an "AI
  Sincerity Score" or public badge would trigger Goodhart's Law (*riya'* /
  performative farming). Protect *ikhlas* structurally (no virtue scores or
  leaderboards, pure mutual-aid circles default `RataHQ` export OFF, double
  opt-in craft-only contexts) while letting genuine character naturally earn
  human peer trust, referrals, and organic *rezeki* over seasons.

### INS-045 — Unsolicited Peer Witnessing ("Thank You in the Right Place") → Event-Anchored Peer Witnessing
- **Status:** `refined` *(silent ambient chat scraping retired after Review 03; replaced with event-anchored human-confirmed witnessing at activity close)*
- **Origin:** Session 1 — Track 1 *Ikhlas* Refinement (2026-12-11)
- **Original idea:** Quietly capture unsolicited, context-grounded peer
  gratitude passively from chat ("silent harvest") while filtering out
  reflexive `"thx"` noise and avoiding public leaderboards.
- **Refinement (Review 03):** Passive ambient chat scraping violates Working
  Principle 1 (data minimisation / surveillance), Working Principles 2–3
  (acting on `ai-inferred` sarcasm/banter), Contestability (hidden shadow
  dossiers), and `RataHQ`'s write-time grant/epoch/roster rules. Replaced with
  **Event-Anchored Peer Witnessing at Activity Close**: optional, craft-scoped,
  human-confirmed (`ai-extracted-human-confirmed`) peer acknowledgment prompted
  only at explicit activity close/reconciliation for double-opted-in members—
  still zero self-evidence, zero leaderboards, and never labeled an "Ikhlas
  Score."

### INS-046 — Elzoo Catalogue Audit: Contract-Audited Reusable Core, 5 Canonical Piece Families & 4 Host Glue Gaps (v0.3)
- **Status:** `refined` *(hardened against 14 real Piece READMEs and `docs/capability-model.md` after Review 03)*
- **Origin:** Session 1 — Track 2 Catalogue Inspection (2026-12-11)
- **Original idea:** Claimed "~85% ready" with 6 (then 11) missing Piece
  candidates across Phases 1–3.
- **Refinement (Review 03):** Dropped ungrounded `"~85%"` percentage and
  documented **six real Contract caveats** on cited `ready` Pieces
  (`workflow/work-item` child-Run-only & non-erasable; `delivery/room` &
  `state/conversation` non-erasable text requiring pre-write PII vaulting;
  `workflow/wait-for-person` `:ambiguous_ask` + 1-of-N limit; separate scoped
  Room for Layer 2 `B-work` so `delegation` does not stall Mother Room;
  caller-ticked `tz`-injected `state/scheduler`; `ratahq_consumer` git/`:mint`
  vs. Elzoo `integration/http` + `egress-policy`). Trimmed candidates to **5
  canonical Elzoo Piece families** (`workflow/provenance-gate`, split
  `integration/chat-*`, split `integration/ai-audio*`, unbundled
  `domain/dual-control`, protocol-faithful `integration/ratahq`), moving the
  remaining 6 cleanly to the **Consumer Product / Assembly layer**, and added
  4 critical host glue requirements (SIM-recycle `auth_epoch`, 1-of-N open
  claims, pre-write PII/audio staging, 1-page Candlelight visual card
  renderer). See [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md).

### INS-047 — Delivery Strategy: Elevate Existing Virtual Office + Zero-Proxy Platform (Hardened Governance & Egress)
- **Status:** `refined` *(hardened after Review 03)*
- **Origin:** Session 1 — Track 3 Delivery & Platform Fit Analysis (2026-12-11)
- **Idea:** Elevate an existing Elzoo-based Virtual Office + Zero-Proxy Embed
  platform for Plane 2 rather than building a second competing backend.
- **Refinement (Review 03):** Added **Level 0 chat-native governance parity**
  (Power Map, receipts, contestability, erasure on chat/voice—not web console
  only), split Hosted `Operator/Admin` into **Platform SaaS Operator vs. Tenant
  Steward Admin**, qualified Level 2 Zero-Proxy VPC claims with explicit
  **Model Vendor inference egress**, and required discrete-slot voice
  read-back + immediate raw-audio TTL expiry. See
  [`05-end-user-delivery.md`](05-end-user-delivery.md).

### INS-048 — Keep Cross-Collective Social Discovery Separate From Tenant-Isolated Workspaces (`Sidequest 02`)
- **Status:** `deferred` *(parked for dedicated Sidequest 02 discussion)*
- **Origin:** Session 1 — Track 3 Scope Clarification (2026-12-11)
- **Idea:** Do not pollute a tenant-isolated Virtual Office's strict RLS with a
  public social-media feed. Park cross-collective social discovery, open
  *gotong royong* Needs browsing, and personal commons UX as a separate future
  sidequest (`Sidequest 02`) built as a distinct thin layer alongside `RataHQ`.

### INS-049 — Pluggable Jurisdiction & Field Presets (Canonical Universal Core, Local Reality as a Preset)
- **Status:** `active`
- **Origin:** Session 1 — Post-Review 03 Synthesis (2026-12-11)
- **Idea:** Keep the canonical conceptual model, Elzoo Piece contracts, and
  delivery architecture strictly **universal and country-neutral**, while
  packaging regional legal baselines, statutory treasury coexistence, PII
  tokenizers, messaging-channel economics, dialect voice tuning, local payment
  rails, and time zones into pluggable **Jurisdiction & Field Presets** (with
  **Indonesia**—UU PDP, PKWT, LPSK, Siskeudes/BPD, `08xx`/NIK, *kartu hangus*,
  WhatsApp Cloud API vs. Telegram, Bahasa/Javanese code-switching, QRIS,
  *APBDes* *Pagu Anggaran*—documented as the first concrete reference preset in
  [`05-end-user-delivery.md`](05-end-user-delivery.md) §5 and
  [`simulations/03-village-gotong-royong.md`](simulations/03-village-gotong-royong.md)).

### INS-050 — Channel & Identity Grounding (Windowed 1-to-1 vs. Group Bots, Pre-Write PII Vaulting & SIM-Recycle `auth_epoch`)
- **Status:** `active`
- **Origin:** Session 1 — Review 03 Operational Hardening (2026-12-11)
- **Idea:** Proactive Quiet Stewardship faces fundamentally different delivery
  contracts on group-bot channels vs. 1-to-1 windowed template APIs (such as
  official WhatsApp Business Cloud API, which forbids normal group bots and
  requires paid Utility Templates + legal-entity verification outside 24h;
  unofficial scrapers are banned). Equally, because Elzoo rooms/conversations
  retain text permanently, jurisdiction-aware PII tokenization into
  `state/retention-erasure` must execute *before* room writes, and phone-bound
  principals require `auth_epoch` revocation against recycled prepaid SIMs.

### INS-051 — Canonical AI Network Primitives (Externalized State, Principal-Bound Nodes, Typed Seams, Deterministic Governor)
- **Status:** `active`
- **Origin:** Session 1 — Track 4 AI Network Topology (2026-12-11)
- **Idea:** Rather than wiring ad-hoc specialized bots for world memory, tasks,
  division data, member concierges, internal specialists, and external agents,
  reduce the entire live AI network to **four irreducible primitives**:
  (1) **Scoped World State** (externalized brain; agents never own truth, and
  recalled memory is marked untrusted content with provenance),
  (2) **Principal-Bound Agent Nodes** (ephemeral compute unifying Member
  Concierge, Division Specialists, and Quiet Stewards behind one scope-bound
  primitive), (3) **Typed Interaction Seams** (schema-checked async Internal
  Seam vs. hard-quarantined External Boundary Gateway), and (4) **Deterministic
  Execution Governor** (non-LLM budget, depth/fan-out, stall/loop, kill-switch,
  and human escalation layer). See
  [`06-ai-network-topology.md`](06-ai-network-topology.md).

### INS-052 — Four AI Network Physics Laws (Always On Across Every Posture)
- **Status:** `refined` *(Law #2 split into delegation attenuation vs. deterministic non-LLM summary endpoints & Law #3 strengthened with zero-tool intake isolation in Review 04; see `INS-063`)*
- **Origin:** Session 1 — Track 4 AI Network Topology (2026-12-11)
- **Original idea:** Companion runtime invariants to the Three Organizational
  Physics Laws: (1) **State Outlives Agents** (killing/swapping any node loses
  zero canonical state), (2) **Authority Only Attenuates, Never Amplifies**
  (`scope(caller) ∩ scope(node A) ∩ scope(node B)`, blocking Confused Deputy
  leaks by construction), (3) **Untrusted Data Never Becomes Instruction**
  (external inputs and recalled memory enter prompts strictly as untrusted
  data), and (4) **Every Delegation Has a Budget, a Depth Ceiling, and a Human
  Fallback** (no infinite loops, runaway spend, or silent dropped balls).
- **Refinement (Review 04):** Because `scope(Ops) ∩ scope(Finance) = ∅`,
  cross-division status queries cannot be LLM-to-LLM summarization (which
  re-opens Confused Deputy / prompt-injection exfiltration) and must instead
  run as **deterministic non-LLM database projections returning closed
  enums/booleans**. Also restored Two-Tier `Platform SaaS Operator` vs.
  `Tenant Steward Admin` disclosure and added shared-memory poisoning guards
  (`06-ai-network-topology.md` v0.2).

### INS-053 — Three-Stage Network Growth Spectrum & Four Topology Dials
- **Status:** `refined` *(Stage 1 active in v1 Pilot; Stage 2 frozen in Phase 2+ Candidate Scope; Stage 3 Deferred Horizon per Review 04)*
- **Origin:** Session 1 — Track 4 AI Network Topology (2026-12-11)
- **Idea:** Collectives scale smoothly across the same four primitives without
  rewriting their substrate: **Stage 1 — Single Quiet Steward** (Preset A / v1
  pilot; zero agent-to-agent hops) → **Stage 2 — Member Concierge + Scoped
  Division Specialists** (Presets B & C; one calm human face with airtight
  division scopes behind it) → **Stage 3 — Federated Boundary Mesh** (Preset D
  / Phase 3 ecosystem), configured through four tunable dials: Topology Depth,
  Memory Write Policy, Cross-Division Bridge, and External Agent Posture.

### INS-054 — Network-Layer Grounding Caveats (Division-Scope Isolation & Horizon Federated Identity)
- **Status:** `refined` *(expanded to all 8 Contract-audited `ready` Elzoo Piece limits in `06-ai-network-topology.md` v0.2 §5 after Review 04)*
- **Origin:** Session 1 — Track 4 Elzoo Grounding Check (2026-12-11)
- **Original idea:** Document two concrete runtime boundaries upfront: (1)
  Elzoo's `state/memory-record` enforces PostgreSQL RLS on `tenant`
  (`space_column: nil`), relying on application-enforced `scope_kind`/`scope_id`
  filtering for finer boundaries—Stage 2 multi-division deployments must enforce
  strict division-level isolation (e.g., `Tenant × Space/Division` RLS plus
  scoped retrieval) before any memory or search result reaches an LLM prompt;
  (2) Stage 3 cross-collective agent identity, mutual negotiation, and
  anti-spam economics remain Phase 3 Horizon alongside `Sidequest 02` and
  `RataHQ`, not v1.
- **Refinement (Review 04):** Corrected 8 overstated Elzoo Piece claims in
  `06` §5 (`memory-record` `check_write/2` ignores `scope_id`; `principal` is
  1-level exact-grant & `authorization` gates exact-value write sets only;
  `untrusted-content` disclaims preventing prompt injection; `budget` is
  volatile/non-monetary & `quota` token-only/non-expiring; `stall-detect` is
  single-Run exact-match; `kill-switch` is `tenant|recipe|tool`-only;
  `durable-mailbox` is un-erasable `{sender, address, message}`;
  `context-compaction` is an LLM `model_call`).

### INS-055 — Strategic Option: Hard-Cut Overhaul of Elzoo Is on the Table
- **Status:** `refined` *(burn-down overhaul rejected; surgical Stage 1 Elzoo foundation during plain-chat Baseline Cycles 1–2 + hard Phase 2+ freeze adopted in `04-elzoo-piece-mapping.md` v0.6 & `09-master-implementation-plan.md` via `INS-073`)*
- **Origin:** Session 1 — Post-Track 4 Strategic Direction (2026-12-11)
- **Original idea:** Architecture and capability design are explicitly **not**
  locked into working permanently around legacy Elzoo Piece Contract friction
  (such as child-Run-only `workflow/work-item`, non-erasable `delivery/room` /
  `state/conversation` text, single-ask/pre-named `workflow/wait-for-person`,
  blocking Room `workflow/delegation`, or tenant-only RLS on
  `state/memory-record` and `state/retention-erasure`). A clean **hard-cut
  overhaul of Elzoo** to natively embody these canonical collective and AI
  network primitives is on the table once conceptual closure is reached.
- **Refinement (Review 04):** Cold-read audit against `docs/capability-model.md`
  and 24 Piece READMEs showed that tearing down Elzoo before running Cycle 1 of
  the v1 Pilot is a second-system trap, and three cited seams (separate Room
  for Layer 2 `B-work`, immutable streams + pre-write `state/retention-erasure`
  vaulting, and keeping `work-item`/`wait-for-person`/`approval` distinct) are
  intentional sound Elzoo invariants. Settled plan: keep Elzoo intact for the
  v1 Pilot consumer assembly, then evolve only 3 targeted seams in-place under
  stable Piece IDs post-pilot (`04-elzoo-piece-mapping.md` §4).
- **Refinement (Master Plan `09` / `INS-073`):** Because Baseline Cycles 1–2
  run for ~60 days on plain pinned chat with zero software, we neither tear down
  Elzoo's core runtime nor ship throwaway consumer duct tape over un-floored
  vaults: Milestone 1 lands the surgical Stage 1 Elzoo foundation (`Waves
  1A–1E`) cleanly during the Baseline runway while keeping 100% of Phase 2–3
  scope (`M5`) frozen behind `02` §6.

### INS-056 — Canonical Accountability Kernel (9 Atomic Verbs + Escalation Binding)
- **Status:** `refined` *(hardened against Review 04: `VETO` split, `PERFORM` safety bound, `VERIFY` modality split, Preset A vs. CRIB `BACKUP` split; see `INS-064`–`INS-065`)*
- **Origin:** Session 1 — Track 5 Accountability Frameworks (2026-12-11)
- **Original idea:** Rather than hardcoding RACI or building separate engines
  per management framework, compile every responsibility system onto **nine
  orthogonal runtime verbs** (`DRIVE`, `PERFORM`, `ASSIST`, `INPUT`, `VETO`,
  `DECIDE`, `VERIFY`, `BACKUP`, `OBSERVE`) plus one structural **Sponsor /
  Escalation & Timeout Binding**. Each verb carries explicit AI-eligibility
  bounds enforcing the Three Physics Laws (AI may facilitate `DRIVE`, `ASSIST`,
  and advisory `INPUT`, may raise flags but never clear `VETO`, and may never
  hold `DECIDE` outside explicit Preset D `ai-cleared` opt-in or physical
  `VERIFY`). See [`07-accountability-frameworks.md`](07-accountability-frameworks.md).
- **Refinement (Review 04):** Clarified that AI `PERFORM` under Safe Defaults
  is strictly reversible/non-binding drafting unless gated by human
  `DECIDE`/`VERIFY` (blocking silent mutating AI execution in `CRIB`), moved
  deterministic data checks out of `VERIFY` AI eligibility, and separated
  Preset A post-confirmation Event-Night `BACKUP` from CRIB contracted shift
  failover.

### INS-057 — Ready-to-Use Pluggable Accountability Presets & Per-Work-Type Mixing
- **Status:** `refined` *(Quiet *Amanah* active in v1 Pilot; RACI/RASCI/RACI-VS/DACI/RAPID/MOCHA/CRIB frozen in Phase 2+ Candidate Scope per Review 04)*
- **Origin:** Session 1 — Track 5 Accountability Frameworks (2026-12-11)
- **Idea:** Package **RACI**, **RASCI / RACI-VS**, **DACI**, **RAPID**,
  **MOCHA**, **CRIB**, **Quiet *Amanah***, and **Custom Composites** (e.g.,
  RAPID + CRIB) as declarative presets over the 9-verb kernel—each specifying
  role labels, compile-time cardinality/segregation-of-duties rules (e.g.,
  `exactly 1 DECIDE`, `VERIFY ≠ PERFORM`, mandatory `BACKUP ≠ PERFORM`), and
  prompting sequence. Collectives can mix presets per work type inside the same
  organization (e.g., RAPID for major decisions, MOCHA for tasks, CRIB for
  shifts/handoffs).

### INS-058 — Unifying Human Commitment Primitives for a Potential Elzoo Overhaul
- **Status:** `superseded` *(replaced by in-place Piece extensions + consumer assembly per Review 04 & `docs/capability-model.md`)*
- **Origin:** Session 1 — Track 5 Elzoo Synthesis (2026-12-11)
- **Original idea:** Expressing responsibility frameworks via the 9-verb kernel
  directly illuminates how a hard-cut Elzoo redesign (`INS-055`) could replace
  today's fragmented `workflow/work-item` + `workflow/wait-for-person` +
  `workflow/approval` + host-glue split with one pure, schema-driven
  human/agent commitment kernel supporting 1-of-N claims, `BACKUP` failover,
  `VETO` gates, dual-control, and segregation of duties natively.
- **Why evolved (Review 04):** Merging distinct capability semantics into one
  universal mega-Piece violates `docs/capability-model.md` and destabilizes
  `workflow/approval`'s Cure-verified exact-write escrow reducer. Superseded by
  consumer assembly for v1 + targeted in-place extensions (`ask_id` on
  `wait-for-person`, `M-of-N` on `authorization`/`approval`) post-pilot
  (`04-elzoo-piece-mapping.md` §4, `07-accountability-frameworks.md` §6).

### INS-059 — Pluggable Decision & Consensus Aggregation Presets Inside `DECIDE`
- **Status:** `refined` *(hardened against Review 04 in `INS-064`; multi-person presets frozen in Phase 2+ Candidate Scope)*
- **Origin:** Session 1 — Holistic Canonical Audit / Track 5 v0.2 (2026-12-11)
- **Idea:** Complement the 9-verb accountability kernel with an orthogonal
  declarative **Decision Aggregation** slot defining how a group resolves
  `DECIDE`: `Single Decider (1-of-1)`, `M-of-N Dual-Control`,
  `Consent (No-Objection)` with `min_quorum`, `Timeboxed Musyawarah` with
  explicit non-silent fallback, `Quorum Majority/Supermajority Vote`, and
  bounded `Lazy Consensus` (deterministically forbidden on money, `VETO`,
  Protected Parameters, legal/safety clauses, or personal-data policy changes).
  `VETO` always evaluates upstream of `DECIDE` aggregation. See
  [`07-accountability-frameworks.md`](07-accountability-frameworks.md) §4.

### INS-060 — Lightweight 4-Primitive Work, Goals & Cadence Kernel
- **Status:** `refined` *(Preset A `T-48h`/`T-24h` sequence restored & `revision + 1` commitment supersession added in Review 04; enterprise Work-Shape presets frozen in Phase 2+)*
- **Origin:** Session 1 — Holistic Canonical Audit / Track 6 (2026-12-11)
- **Idea:** Replace ad-hoc operational shapes without building heavy Zachman or
  ERP compilers by compiling **Circle Ritual**, **Kanban / Sprint**, **OKR /
  Rocks Cascade**, **Case / Approval Queue**, and **Annual Public Budget
  Cycle** onto four tiny primitives: optional `Intent / Horizon` (`nil` allowed
  for small circles), `Work Unit / Commitment`, `Cadence / Trigger` (with local
  IANA timezone and atomic checkpoint shift), and `Checkpoints & Cutoffs`. See
  [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md) §1.

### INS-061 — Canonical 4-Step Contestability & Remedy Kernel (Anti-Abuse + Anti-DoS)
- **Status:** `refined` *(hardened against Review 04 in `INS-066`: receipt-bound offboarding dispute tokens, explicit fail-closed/escalation SLA & bounded legal holds)*
- **Origin:** Session 1 — Holistic Canonical Audit / Track 6 (2026-12-11)
- **Idea:** Make Working Principle 3 and Level 0 governance parity executable
  through one 4-step loop: `Raise Dispute (epistemic_state → disputed)` →
  `Scoped Freeze & Legal Hold` (pausing automated reliance and `B-work`
  deletion while requiring `VETO`/`VERIFY` role or bounded escalation SLA
  before freezing external payments so bad-faith disputes cannot DoS
  operations) → `Route to Independent Resolver (resolver ≠ accused & ≠ primary
  actor)` with recusal and honest visibility-only degradation when no external
  anchor exists → `Attributed Resolution (corrected or upheld)` in `B-ledger`.
  Pluggable Resolver Presets cover *Peer Tabayyun*, *Skip-Level / External
  Audit Counsel*, *Statutory BPD/Musdes/Inspektorat*, and *Neutral Cooperative
  Arbitrator*. See [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md) §2.

### INS-062 — Unified Resource & Exchange Mode Presets
- **Status:** `active` *(Pure Mutual Aid active in v1 Pilot; Shared Kas, Commercial Exchange & Statutory Coexistence frozen in Phase 2+)*
- **Origin:** Session 1 — Holistic Canonical Audit / Track 6 (2026-12-11)
- **Idea:** Unify the four recurring financial/value regimes across the corpus
  into one pluggable **Exchange Mode Preset** per `Work Unit`: `Pure Mutual Aid
  / Swadaya` (v1 Pilot default, zero cash), `Shared Commons Kas / Urunan`
  (2-person distinct-principal confirm + Candlelight card), `Commercial
  Fiduciary Exchange` (Blind Receiving + 3-way match + RAPID `HARD_VETO`), and
  `Statutory Treasury Coexistence` (pre-*SPP* transparency + physical witness
  without claiming payout-blocking hooks over external government systems). See
  [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md) §3.

### INS-063 — Deterministic Non-LLM Cross-Division Summary Endpoints & Zero-Tool Untrusted Intake
- **Status:** `active`
- **Origin:** Session 1 — Review 04 Hardening (2026-12-11)
- **Idea:** Resolve Network Physics Law #2's empty-intersection contradiction
  by forbidding LLM-to-LLM summarization across restricted divisions: any
  cross-division status query (e.g., Ops checking Finance vendor clearance)
  must run through a **deterministic, non-LLM database projection returning a
  fixed closed enum/boolean**. Pair this with **zero-tool intake isolation** on
  external untrusted inputs (since `workflow/untrusted-content` does not
  prevent prompt injection) and **shared-memory poisoning guards** (human
  confirmation before shared space/tenant recall, per-principal write rate
  caps, and 1-tap steward tombstone rollback). See
  [`06-ai-network-topology.md`](06-ai-network-topology.md) v0.2.

### INS-064 — Two-Class `VETO`, Hardened Voting & Mid-Flight Revision Supersession
- **Status:** `active` *(Phase 2+ guardrails locked on paper before research freeze)*
- **Origin:** Session 1 — Review 04 Hardening (2026-12-11)
- **Idea:** Close four game-theoretic exploits in Tracks 5–6: (1) split `VETO`
  into non-overridable **`HARD_VETO`** (statutory/3-way-match/safety/Protected
  Parameters) vs. **`ESCALATABLE_OBJECTION`** (overridable only by `M-of-N`
  dual-control panel disjoint from `{DRIVE, PERFORM, DECIDE}`); (2) require
  full-pool notice + **`min_open_window`** on Sociocratic `Consent`; (3) expand
  `Lazy Consensus` bans to fairness-sensitive Tier 1 shift/routing/schedule
  changes, make eligibility a Protected Parameter, and **fail closed without
  verified outbound delivery receipts** (blocking silent auto-pass during
  spend-cap or channel outages); (4) increment **`revision + 1`** and mark
  prior claims/votes **`:superseded`** whenever a schedule or material scope
  shifts, and rotate/randomize `VERIFY` peer selection when $N \ge 4$. See
  [`07-accountability-frameworks.md`](07-accountability-frameworks.md) v0.3 &
  [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md) v0.2.

### INS-065 — Preset A `T-48h` Scale-Down & Event-Night-Only `BACKUP` Restoration
- **Status:** `active`
- **Origin:** Session 1 — Review 04 Hardening (2026-12-11)
- **Idea:** Restore [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)'s exact
  guilt-free Preset A Circle Ritual sequence (`T-7d` nudge → **`T-48h` hard
  scale-down cutoff** → **`T-24h` pre-event 1-page Candlelight offline sheet
  export**) and strictly limit Preset A `Cadangan` (`BACKUP`) to
  **post-confirmation Event-Night no-show** so unclaimed 1-of-N open
  invitations never auto-route to shame a pre-named volunteer.

### INS-066 — Receipt-Bound Offboarding Dispute Tokens & Bounded Legal-Hold / Payment-Freeze Semantics
- **Status:** `active`
- **Origin:** Session 1 — Review 04 Hardening (2026-12-11)
- **Idea:** Close three contestability exploits in
  [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md) v0.2:
  (1) issue separate **non-phone-assumed, receipt-bound Dispute Capability
  Tokens** (`{tenant, subject_id, ledger_entry_id}`) at receipt/offboarding so
  revoked principals and recycled prepaid SIMs (*kartu hangus*) never leak
  post-departure dispute channels; (2) fail closed with alternate/Audit
  escalation on authorized `VETO`/`VERIFY` payment disputes while routing
  non-`VETO` external-payment disputes as visible `DISPUTED` alerts (avoiding
  both hour-73 fail-open and payout DoS); and (3) bound unilateral legal holds
  strictly to the disputed item's own metadata/brief snapshot for a finite
  review window, with human legal counsel adjudicating any collision against
  statutory erasure (UU PDP).

### INS-067 — Frozen Research Baseline & Pre-Build Validation Discipline
- **Status:** `refined` *(conceptual baseline frozen; Stage 1 surgical Elzoo foundation `M1` scheduled during zero-software Baseline Cycles 1–2 via `INS-073`, while 100% of Phase 2–3 scope `M5` stays gated behind `02` §6)*
- **Origin:** Session 1 — Review 04 Synthesis (2026-12-11)
- **Idea:** Freeze `docs/research/ai-orchestrated-org/` (`01`–`08`, `INS-001`–
  `INS-072`) keeping **Active v1 Pilot** strictly governed by
  [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.2 (Stage 1 tool-less Quiet
  Steward + one Circle Ritual handoff in consumer assembly with Elzoo intact),
  while holding Tracks 4–6's Stage 2 and enterprise presets cleanly in
  **Phase 2+ Post-Pilot Candidate Scope** until the **Full Continuation Rule**
  (`02` §6) passes.
- **Refinement (`09-master-implementation-plan.md` / `INS-073`):** Use the
  ~60-day zero-software Baseline Cycles 1–2 runway to land Milestone 1's narrow
  surgical Stage 1 foundation in Elzoo (`Waves 1A–1E`, leaving Elzoo's core
  runtime intact), and hold **two rounds of independent external cold-read
  review** on `09-master-implementation-plan.md` before writing production code.

### INS-068 — Locked Pre-Cycle-1 Channel Gate & Tool-Less Stage 1 Model Boundary
- **Status:** `refined` *(expanded to 3 locked channel options `Path T`, `Path W`, or `Path O` Owned Sovereign Collective PWA via `INS-075`, preserving the strict single-channel non-confounding A/B rule)*
- **Origin:** Session 1 — Reviews 05A/05B/05C Pilot Closure (2026-12-11)
- **Idea:** Do not migrate a consenting circle off its existing app; lock
  exactly one end-to-end channel path before Baseline Cycle 1 (`Path T`
  Telegram-native direct-reply/addressed return path vs. `Path W` official
  WhatsApp 1-to-1 DM Utility templates + authorized Human Relay + direct DM or
  Scribe-witnessed return path), disclosing unvalidated limits and keeping the
  Stage 1 AI model strictly **tool-less / draft-only** while deterministic
  consumer code commits authenticated transitions. See
  [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) §2.
- **Refinement (`INS-075`):** Added `Path O` (Owned Sovereign Collective PWA) as
  the third locked option (`02` v0.3 §2), requiring any `Path O` pilot circle
  to run **both** Baseline Cycles 1–2 and Quiet Steward Cycles 3–4 on `Path O`
  so channel choice never confounds the A/B comparison.

### INS-069 — Shared Phones, Scribe-Witnessed Elder Read-Back & Out-of-Band Re-Binding
- **Status:** `active`
- **Origin:** Session 1 — Reviews 05A/05B/05C Pilot Closure (2026-12-11)
- **Idea:** Close the shared-phone and recycled-SIM provenance gap without
  excluding non-reading elders: bind direct replies to `{enrolled_member,
  event_id, revision, ask_id, exact_slots_shown}` (treating the confirming tap
  as a `human-entered` event while retaining `ai-extracted` draft provenance),
  allow identified Scribes to read discrete slots aloud and record elder
  confirmations truthfully as **`witnessed_by: scribe_id, attested_for:
  member_id`**, and require **out-of-band verification** (monthly in-person
  roll-call / maintainer check) rather than in-band phone checks or
  elder-dropping inactivity auto-revocation. See
  [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) §3.

### INS-070 — Revision-Fenced Claim Lifecycle, Undelivered-Invite Guard & Contact-Free Early Candlelight Cards
- **Status:** `active`
- **Origin:** Session 1 — Reviews 05A/05B/05C Pilot Closure (2026-12-11)
- **Idea:** Fence every claim, explicit `Backup` acceptance, `{:queue, n}`
  scheduler job, reply, and Candlelight card by `{event_id, revision}` (with
  material fields deterministically defined as `{date, time, venue,
  gear_requirement}`): (1) undelivered `T-7d` invites alert Maintainer/Scribe
  instead of silently scaling down at `T-48h`; (2) late withdrawals (`T-48h`
  to Event Night) or material shifts inside `T-48h` default to acoustic
  scale-down unless reconfirmed for the new `revision` and communicated to
  offline holders; (3) provisional **contact-free, revision-stamped** cards
  generate at confirmation (refreshed at `T-24h`), stay readable across
  spend-cap halts, and pair with a plain-chat/paper Scribe fallback from
  Cycle 1. See [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) §4.

### INS-071 — Hard 24h Audio/Draft TTL, Zero-Free-Text Permanent Streams & Individual Opt-In + Controller
- **Status:** `active`
- **Origin:** Session 1 — Reviews 05A/05B/05C Pilot Closure (2026-12-11)
- **Idea:** Auto-delete raw voice audio and unconfirmed transcripts at **24h
  max from intake** (and immediately on confirmation, rejection, withdrawal,
  or STT failure); write **zero free-form chat/STT text** to permanent Elzoo
  streams (`delivery/room`, `state/conversation`, `durable-mailbox`) and keep
  multi-day open claims outside open Runs; require **individual per-member
  opt-in**, a named human **Data Controller**, full Power Map disclosure
  including **Channel Platform, Umbrella Legal Entity & Speech Vendor**, and a
  written Clean-Exit Data Destruction Procedure before Day 1. See
  [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) §5.

### INS-072 — Un-Gameable A/B Protocol, Neutral Stop-Signal Collector & Full Continuation Rule
- **Status:** `active`
- **Origin:** Session 1 — Reviews 05A/05B/05C Pilot Closure (2026-12-11)
- **Idea:** Run the **exact same `T-48h` cutoff, backup, and acoustic
  scale-down social protocol in both arms**, log completed handoffs,
  scale-downs, and missed handoffs separately (preventing abandonment from
  masquerading as lower effort), include Human Relay and maintainer labor in
  total coordination minutes, collect private `"please stop"` signals via a
  **neutral circle member other than the builder**, and require the **Full
  Continuation Rule** (`02-v1-pilot-wedge.md` §6 — never the bare 25%
  shorthand) to unlock any post-pilot Phase 2 or Elzoo Piece work.
- **Refinement (`INS-073`):** Clarified that while Milestone 1 lands the narrow
  Stage 1 foundation Pieces during Baseline Cycles 1–2, **all Phase 2+ /
  Milestone 5 enterprise, multi-agent, `M-of-N` dual-control, and
  `integration/ratahq` work** remains strictly gated behind all four criteria
  of `02` §6.

### INS-073 — Surgical Stage 1 Elzoo Foundation Upgrade During Plain-Chat Baseline Runway
- **Status:** `refined` *(trimmed strictly to direct Stage-1-caller Pieces in `09` v0.2 via `INS-076`, moving `wait-for-person` correlation, `memory-record`/`search-data`/`knowledge-ingest` space migrations, rationale streaks, and Preset D overrides to `M5`)*
- **Origin:** Session 1 — Master Implementation Planning (2026-12-11)
- **Idea:** Reject both extreme build strategies—(A) a burn-down rewrite of
  Elzoo's tested runtime / universal mega-Piece and (B) shipping permanent
  consumer duct tape over un-floored vaults and `:ambiguous_ask` limits. Use
  the ~60-day zero-software plain-chat Baseline Cycles 1–2 runway to land five
  surgical Stage 1 foundation waves in Elzoo (`1A` `workflow/provenance-gate`,
  `1B` `workflow/wait-for-person` `route_correlated/3`, `1C` tenant-floored
  `retention-erasure` + 2-level `space_column` `memory-record`/`search-data` +
  `knowledge-ingest` digest-only effect intents, `1D`
  `workflow/human-commitment`, and `1E` provider-split `integration/ai-audio` +
  `integration/chat-channel`), while keeping 100% of Phase 2–3 scope (`M5`)
  frozen behind `02-v1-pilot-wedge.md` §6. See
  [`09-master-implementation-plan.md`](09-master-implementation-plan.md) §§1 & 4.
- **Refinement (`Reviews 06A/06B` / `INS-076`):** Enforced strict Stage-1-caller
  discipline and one-focused-PR-per-capability governance: Milestone 1 lands
  only `PR 1A` (`state/retention-erasure` versioned `aad_format`/`key_format`
  reseal), `PR 1B` (`integration/ai-text` `staged_texts` `text_ref` Need so zero
  user text enters durable `EffectIntent` arguments), `PR 1C` (minimal Stage 1
  `workflow/provenance-gate`), `PR 1D` (policy-neutral 12-command
  `workflow/human-commitment`), and `PRs 1E-1..1E-4` (reference-only
  `integration/ai-audio` + `integration/chat-channel` providers).

### INS-074 — 6-Band × Bounded-Context × Acyclic Port-and-Edge Graph Weld & Design-First Level 1 UI Overhaul
- **Status:** `refined` *(hardened in `09` v0.2 via `INS-077`–`INS-078` with `SELECT ... FOR UPDATE` + dual `Rev M.S` sequencing, pre-auth non-PII routing tables, pre-dispatch currency reservations, and server-enforced step-up challenge tokens)*
- **Origin:** Session 1 — Master Implementation Planning (2026-12-11)
- **Idea:** Weld three complementary architectural lenses so growing capability
  never degrades into spaghetti: (1) **Six Downward Security & Dependency
  Bands** (`Around` → `Edge` → `Center` → `Callable` → `Gate` → `Foundation`),
  (2) **Domain Bounded Contexts** with acyclic compile dependencies, and (3) an
  **Acyclic Port-and-Edge Graph** separating synchronous `Fused` pure Cure
  transitions from `{handoff_id, expected_revision}`-fenced asynchronous `Hop`
  boundaries, paired with pure-BEAM `SVG + PNG` Candlelight rendering and a
  **from-scratch, design-first (`M3.0` prototype-before-code) Level 1 Control
  Desk**. See [`09-master-implementation-plan.md`](09-master-implementation-plan.md)
  §§2, 5 & 7.

### INS-075 — Greenfield Owned Sovereign Collective PWA Channel (`Path O`)
- **Status:** `refined` *(excluded from Cohort A's immediate `M0` channel lock to prevent A/B app-migration confounding, kept in consumer `Doors.OwnedPwa`, and hardened with multi-device revocable key lifecycle & 13-field canonical signatures in `09` v0.2 §6 via `INS-078`)*
- **Origin:** Session 1 — Owned Channel Planning (2026-12-11)
- **Idea:** Build a purpose-built, zero-install **Offline-First Collective PWA
  & Signed Channel Service (`Path O`)** in a clean greenfield repository
  (`Milestone 2.5`, non-blocking to `Path T`/`Path W`) behind
  `integration/chat-webhook-pwa`: (1) in-person QR enrollment creates a
  phone-number-free WebCrypto `ECDSA P-256` / `Ed25519` device keypair (killing
  60–90 day prepaid SIM-recycle hijacking) with explicit Scribe Mode for shared
  family phones; (2) zero-PII VAPID WebPush wakeups trigger TLS prompt fetches
  and device-signed `delivery_ack` receipts (degrading safely to
  `invite_delivered = false` → `T-48h` Maintainer alert if iOS home-screen
  install is skipped or OEM battery savers throttle wakeups, with FCM/APNs
  push-wake relays disclosed in the Power Map); and (3) a Service Worker
  automatically caches confirmed `Rev N` `SVG + PNG` Candlelight cards for
  zero-signal Event-Night offline viewing. See
  [`09-master-implementation-plan.md`](09-master-implementation-plan.md) §6.

### INS-076 — Stage-1-Caller-Only Milestone 1 Trim, Reference-Only `ai-text`/`ai-audio` Intents & Versioned Vault Reseal
- **Status:** `refined` *(sharpened in `09` v0.3 via `INS-079`: fresh Format-2 `scoped_vault/1` since Consumer Host has zero legacy vault rows; enforced `reference_only: true` + keyed `HMAC-SHA-256` on `ai-text`; volatile `Sink` on `ai-audio`; and only Cohort A's one M0-locked chat provider on M1 critical path)*
- **Origin:** Session 1 — Round 1 External Plan Audit Closure (2026-12-11)
- **Idea:** Close four Piece-layer traps before writing code: (1) cut every
  Milestone 1 change lacking a direct Stage 1 caller (`wait-for-person`
  `route_correlated/3`, `memory-record`/`search-data`/`knowledge-ingest` space
  migrations, rationale streaks, Preset D overrides, and single-product
  `chat-webhook-pwa`) out of `M1` into `M5` / Consumer Assembly, backed by an
  explicit Rule #3 Reuse Table; (2) add `staged_texts` `text_ref` Need
  resolution to `integration/ai-text` (`PR 1B`) and `staged_audio` reference
  resolution to `integration/ai-audio` (`PR 1E-1`) so **zero** raw chat,
  transcript, or 4 MiB audio bytes enter 65,536-byte durable `EffectIntent`
  `arguments`, using `UntrustedContent.decode/1` → `render/1`; and (3) upgrade
  `state/retention-erasure` (`PR 1A`) with versioned `aad_format` /
  `key_format` columns (`1 -> 2` resumable reseal binding `tenant` into both
  entry AAD and wrapped-key AAD while preserving `"v1_..."` refs and a single
  `TenantIsolation.transact` owner).

### INS-077 — Dual `Rev M.S` Sequencing, Row-Locked Outbox Serialization, Write-Ahead Audio Tombstones & Pre-Dispatch Spend Reservations
- **Status:** `refined` *(sharpened in `09` v0.3 via `INS-080`: split `audio_state` vs. `text_state` staging so `'text_ready'` & `'slots_ready'` survive immediate audio deletion; separated `{material_rev, card_rev, event_seq}` counters (`Edition M.C`); added `T24FinalizeTick`, Event-Night 2nd no-show / `BackupActive` withdrawal, fresh Backup assent on promotion, once-only `cutoff_decision`, and `logical_operation_id` spend reservations)*
- **Origin:** Session 1 — Round 1 External Plan Audit Closure (2026-12-11)
- **Idea:** Close distributed race and crash windows in Milestone 2: (1) split
  `material_rev` (`M`, material event shifts) from monotonic `state_seq` (`S`,
  every accepted transition, printed as `Rev M.S`), serializing same-revision
  claims and cutoffs under `SELECT ... FOR UPDATE` + transactional inbound dedup
  + outbox + conditional `WHERE material_rev = M AND state_seq = S` card
  updates + host-clock cutoff checks; (2) specify the complete precedence-ordered
  12-command `workflow/human-commitment` table (including post-cutoff
  replacement with `offline_notice_committed`, `ReportEventNightNoShow`,
  per-recipient delivery quorum, and exhaustive reachable-state BFS); (3) write
  ahead `intake_staging` rows with per-intake ephemeral keys *before*
  `ObjectStore.put` and wipe keys/text *before* `ObjectStore.delete` (`purging_audio`
  tombstone); and (4) reserve conservative max currency spend (`STT + LLM +
  templates`) in SQL *before* dispatch while keeping cutoffs, cards, `/receipt`,
  and free out-of-band Maintainer alerts operational at zero balance and
  making `CleanExit` restartable (`active → closing → closed`) with vaulted
  `call_sign`.

### INS-078 — Non-Confounding Incumbent Cohort Rule, Sealed Neutral-Collector Sheet, Server Step-Up Tokens & Multi-Device `Path O` Keys
- **Status:** `refined` *(sharpened in `09` v0.3 & `02` v0.5 via `INS-081`: `M0` pre-Baseline consent/roster/matched-route freeze, denominator-normalized $E_B, E_T \ge 2$ formula, WebAuthn/TOTP fresh human presence proof + pre-submit UUIDv7 reload recovery, 5-step `STOP` with `Artifact.delete_all/3`, dual-maintainer `CleanExit`, and 18-field length-framed binary `Path O` signatures)*
- **Origin:** Session 1 — Round 1 External Plan Audit Closure (2026-12-11)
- **Idea:** Harden experimental validity, Control Desk security, and `Path O`
  cryptography: (1) lock Cohort A strictly onto an already-provisioned incumbent
  channel (`Path T` or `Path W`, with matched reach/return routes across arms),
  reserving `Path O` (`M2.5`) for future Cohort B after 1 human-only
  announcement cycle; (2) use one unified **Neutral-Collector Cycle Sheet**
  across all 4 cycles, keeping individual steward votes off-system until Cycle
  4 close and pre-registering the 4-part formula (`voluntary` vs. `involuntary`
  scale-downs, response completeness, `resolved` vs. `unresolved` stops,
  `:indeterminate` guard); (3) enforce server-issued single-use 300s human
  step-up challenge tokens (`principal.kind == :human`) + `Idempotency-Key`
  reload recovery on separate-origin `/stewardship/*` endpoints (`M3.0` failure
  prototype *before* API freeze); and (4) give `Path O` a revocable multi-device
  key table (`1..3` devices, out-of-band lost-phone recovery, P1363→DER test
  vectors), 13-field domain-separated signatures for both direct and mandatory
  shared-device Scribe witnessing, and `"LAST SYNCHRONIZED: Rev M.S"` offline
  `CacheStorage` cards.

### INS-079 — Split Audio vs. Text/Slots Staging, Keyed-HMAC Reference-Only Intents & Fresh Format-2 Scoped Vaults
- **Status:** `refined` *(sharpened in `09` v0.4 via `INS-082`: >5m `put_uncertain` object-key reconciliation + 1-day `intake/` bucket lifecycle rule, in-memory `hmac_key` verification inside `ai-text`, and explicit Assumption `[A]` `to_regclass` fail-closed guard on `install_scoped/1`)*
- **Origin:** Session 1 — Round 2 External Plan Audit Closure (2026-12-11)
- **Idea:** Close three subtle intake & Piece-boundary defects: (1) split
  `intake_staging` into distinct `audio_state`/`audio_key` and
  `text_state`/`text_key` lifecycles so STT completion (via `ai-audio`'s
  volatile `Sink`) commits encrypted `'text_ready'` *before* wiping `audio_key`
  and deleting the `ObjectStore` blob, `'text_ready'` survives for
  `SlotExtractor` to write `'slots_ready'`, `'slots_ready'` survives for human
  `1. Confirm` / `2. Fix`, and a content-free tombstone persists across the
  5-minute late-PUT fence window; (2) enforce `reference_only: true` on
  `integration/ai-text` (`PR 1B`) using keyed `HMAC-SHA-256(text_key, raw)`
  rather than plain SHA-256 (blocking short-reply dictionary confirmation from
  retained `EffectIntent` rows); and (3) install fresh Format-2
  `scoped_vault/1` in `PR 1A` (since the Consumer Host has zero legacy
  `elzoo_vault_*` rows) and build only Cohort A's M0-locked chat provider on
  `M1`'s critical path.

### INS-080 — Three-Counter (`{M, C, E}`) Edition Model, Complete Commitment Table & Once-Only Cutoff Settlement
- **Status:** `refined` *(sharpened in `09` v0.4 via `INS-082`: exact `15-command` count, `assenting_member_is_current_backup` for Scribe-witnessed shared-phone backup promotion, exact `(material_rev, card_rev)` card-pointer match, `CompleteHandoff` at `clock_at_or_past_event_start`, and phase-filtered 60s SQL scanner)*
- **Origin:** Session 1 — Round 2 External Plan Audit Closure (2026-12-11)
- **Idea:** Separate `material_rev` (`M`), `card_rev` (`C`, incremented **iff**
  `PublishCard` is emitted, printed as `Edition M.C`), and `event_seq` (`E`,
  append-only `B-ledger` counter) so background delivery receipts, claimed
  cutoffs, and disputes never invalidate printed cards or strand card renders
  without a successor. Complete `workflow/human-commitment` (`PR 1D`) with
  `ConfirmMode` attestation on every holder assignment (including fresh Backup
  assent on `PromoteBackupToSteward`, distinct `DirectConfirm` vs.
  `WitnessedConfirm` preserving manual `HumanEntered` Scribe slot edits),
  `backup == Unoccupied` guard, `BackupActive` withdrawal & 2nd no-show
  (`ReportActiveBackupNoShow`), once-only `cutoff_decision` settlement (with 72h
  `occurrence_ttl_ms` + independent 60s SQL due-cutoff scanner), and
  `T24FinalizeTick` (`ScaledDown(UndeliveredAtCutoff)`).

### INS-081 — Pre-Baseline `M0` Freeze, Denominator-Normalized $E_B, E_T \ge 2$ Formula, WebAuthn/TOTP Step-Up & 5-Step `STOP`
- **Status:** `refined` *(sharpened in `09` v0.4 & `02` v0.6 via `INS-082`: restored `Path T`/`Path W` incumbent delivery-quorum rules, exhaustive post-`T-7d` cancellation / outcome partition, terminating `STOP` post-commit dispatch boundary & `Completed`-handoff card retirement, parsed-duration-only `<= 120.0s` STT admission, 21-key JCS receipts, and 20-field `Path O` binary signatures)*
- **Origin:** Session 1 — Round 2 External Plan Audit Closure (2026-12-11)
- **Idea:** Finalize pre-code trial, Control Desk, and `Path O` contracts: (1)
  freeze off-system Circle Consent, Controller, Neutral Collector, fixed
  roster, matched `Path W` 1-to-1 DM + group-forward baseline reach, and
  late-Cycle-3 plain-chat deferral rule in `M0` before Cycle 1, normalizing the
  4-part formula by evaluable handoffs ($E_B \ge 2, E_T \ge 2$, counting
  `undelivered_at_cutoff` as involuntary, defining `missed_handoffs`, and
  requiring `unresolved_stops == 0` across all 4 cycles); (2) require fresh
  human presence proof (`WebAuthn` user-verified passkey or TOTP/password) +
  pre-submit client-UUIDv7 `Idempotency-Key` reload recovery on `/stewardship/*`
  step-up actions, a 5-step durable `STOP` withdrawing active roles and calling
  `Elzoo.Artifact.delete_all/3` across `card_manifests`, and dual-maintainer /
  24h-hold `CleanExit` with restricted `SECURITY DEFINER` row purge; and (3)
  specify an 18-field length-framed binary signature envelope, Cohort B
  `card_display_ack` quorum, and separate `generated_at` vs.
  `last_verified_online_at` action-time offline validity warnings for `Path O`.

### INS-082 — Round 3 Final Pre-Execution Closure: Incumbent Quorum Restoration, Exhaustive Cycle-Sheet Partition, Witnessed Backup Promotion, Terminating `STOP`, Exact-Edition Card Publication & Parsed-Duration STT
- **Status:** `active`
- **Origin:** Session 1 — Round 3 External Plan Audit Closure (`R3B: GO TO EXECUTE`, 2026-12-11)
- **Idea:** Fold every final pre-M0 and pre-code refinement from Round 3
  External Audits (`08a` & `08b`) into `09` v0.4 and `02` v0.6 before starting
  Milestone 0 & Milestone 1 execution:
  1. **Incumbent Delivery Quorum & Exhaustive Cycle-Sheet Partition (`02` v0.6 §§4, 6):**
     Restore Cohort A's concrete `T-7d` quorum rules (`Path T`: accepted group
     `message_id` before cutoff; `Path W`: `delivered|read` from
     $\ge \lceil 0.5 \times |\text{frozen roster}| \rceil$, min 1, `131049`
     excluded, plus Human Relay group-forward receipt), and score every opened
     `handoff_id` once by final disposition (`voluntary_cancelled` pre- or
     post-`T-7d` excluded from $E_B, E_T$; recovered `T-30h` scale-downs scored
     `completed`; `event_night_unfilled` with setup-window Scribe notice scored
     `involuntary_scale_down` vs. silent failure scored `missed_handoff`; extra
     plain-chat holdover cycles logged separately outside $\sum_B, E_B$).
  2. **Scribe-Witnessed Shared-Phone Backup Promotion & Next-Day Closeout (`PR 1D`):**
     Check `assenting_member_is_current_backup` (`actor` in `DirectHeld`,
     `attested_for_member_id` in `WitnessedHeld`) on `PromoteBackupToSteward`
     across the exact **15-command** state machine, admit `CompleteHandoff`
     whenever `clock_at_or_past_event_start == True`, include
     `clock_at_or_past_cutoff == True` in Cure Law 4, and trace Rehearsal 1
     through `Edition 1.1` → `1.7`.
  3. **Terminating `STOP` & Exact `(M, C)` Card Pointer Publication:**
     Make Step 1 consent withdrawal + `auth_epoch + 1` the boundary for zero
     new host-initiated addressed dispatches after commit (recording prior
     in-flight / group forwards as residuals), retire identifying cards on
     terminal (`Completed | Cancelled`) handoffs via `Elzoo.Artifact.delete_all/3`
     without an illegal state transition, and require exact
     `WHERE material_rev = $M AND card_rev = $C` match when publishing card
     pointers so slow intermediate renders cannot resurface withdrawn stewards.
  4. **>5m Uncertain-PUT Reconciliation, Parsed-Duration-Only STT & Exact Counts:**
     Retain content-free `put_uncertain = true` object-key reconciliation across
     a 25h sweep backed by a 1-day `intake/` bucket lifecycle rule; admit paid
     STT **only** for deterministically parsed container durations `<= 120.0s`
     rounded `ceil` to the billing unit (refusing unparseable media locally with
     zero spend and manual Scribe fallback); guard `install_scoped/1` via
     `to_regclass` under explicit Assumption `[A]`; verify `hmac_key` in memory
     inside `ai-text`; and align all exact counts (**15** commands, **15** Wave
     2B scoped tables + Table `16` in `M2.5`, **21-key** JCS receipts, and
     **20-field** length-framed `Path O` binary signatures).

### INS-083 — Elevation of Owned Sovereign Collective PWA (`Path O`) to Primary Stage 1 Channel (Non-Confounding 1-Cycle Run-In Preserved; `PRs 1E-3..4` Deferred)
- **Status:** `active`
- **Origin:** Pre-Merge Stage 1 Channel Alignment (`02` v0.7, `04` v0.10, `05` v0.8, `09` v0.5, 2026-12-11)
- **Idea:** Elevate the Owned Sovereign Collective PWA (`Path O`, bridged via
  consumer `Doors.OwnedPwa`) to the **primary Stage 1 locked channel**, keeping
  incumbent chat paths (`Path T` / `Path W`) and their Elzoo adapter PRs
  (`PRs 1E-3..4`: `integration/chat-channel`, `integration/chat-telegram`,
  `integration/chat-whatsapp-cloud`) as optional/deferred Milestone 5 work for
  future cohorts electing incumbent chat:
  1. **Native Quiet Stewardship Fit Without Platform Verification Friction:**
     `Path O` avoids third-party business verification lead times, 24-hour DM
     windows, and per-template fees while natively supporting 1-tap
     `Confirm`/`Fix` discrete-slot cards, Scribe shared-phone witnessing UI,
     multi-device (`1..3`) revocable WebCrypto `ECDSA P-256`/`Ed25519` keys
     signing the 20-field length-framed binary envelope, `userVisibleOnly`
     zero-PII VAPID push wakeups, and atomic `Edition M.C` `CacheStorage`
     offline Candlelight cards displaying `card_generated_at` vs.
     `last_verified_online_at` separately with the action-time 1-minute offline
     validity warning.
  2. **Preserved Non-Confounding A/B Rigor (`02` v0.7 §§2, 4, 6; `09` v0.5 §§1, 6):**
     Elevating `Path O` preserves zero channel-confounding across Baseline vs.
     Treatment by requiring: (a) **1 un-scored human-only onboarding/run-in
     cycle on `Path O`** (automation OFF) completed prior to Baseline Cycle 1 so
     PWA installation, push permissions, and device keys stabilize; (b) Baseline
     Cycles 1–2 (`B1, B2`) and Treatment Cycles 3–4 (`T1, T2`) **both on
     `Path O`** under symmetric signed **`card_display_ack`** quorum
     ($\ge \lceil 0.5 \times |\text{frozen opted-in steward roster}| \rceil$, min
     1, strictly distinct from background `delivery_fetch_ack`) prior to
     `cutoff_at_ms`; and (c) real iOS/Android `Path O` device rehearsals +
     Rehearsals 1–4 green before Treatment `/activate`.
  3. **Tighter Milestone 1 Critical Path & Active 16-Table Consumer Schema:**
     Milestone 1 (`balungpisah/elzoo`) narrows strictly to Stage-1-caller PRs
     `1A` (`state/retention-erasure`), `1B` (`integration/ai-text`), `1C`
     (`workflow/provenance-gate`), `1D` (`workflow/human-commitment`), and
     `1E-1..2` (`integration/ai-audio`, `integration/ai-audio-openai`), while
     Milestone 2 promotes Table `16` (`quiet_steward_member_devices`) directly
     into the active 16-table 2-level RLS Stage 1 schema alongside
     `Doors.OwnedPwa`.
