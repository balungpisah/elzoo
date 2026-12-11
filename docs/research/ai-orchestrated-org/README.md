# AI-Orchestrated Human Collective (Conceptual Research)

Started 2026-12-10. This folder captures exploratory conceptual research,
arena simulations, independent multi-model red-team audits, pre-admission
Elzoo component mapping, end-user delivery architecture, and a falsifiable v1
pilot wedge for a **Quiet Stewardship** organizational substrate.

**Scope and grounding note:** Everything in this directory is pre-implementation
conceptual research—not an Elzoo Piece, Contract, proof, type check, test,
monitoring claim, or observed field deployment. Pre-admission capability
mapping lives in [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md); no
new Piece IDs are admitted or implemented here (new Piece IDs require an
upfront proposal per `AGENTS.md` §2).

## Core Thesis (v0.5+ — Canonical Substrate + Pluggable Presets)

Rather than imposing one rigid bureaucracy, one AI ideology, or one country's
regulations onto everyone, this architecture separates a **universal canonical
core**—**Three Physics Laws** (Truthful Provenance, Visible Posture & Power
Map, Informed Consent & Clean Exit), **Five Ratifiable Working Principles**,
and **Five Tunable Posture Dials**—from **Named Starter Presets** and
**Pluggable Jurisdiction & Field Presets** (with **Indonesia** documented as
the first concrete field preset):

- **Preset A — Quiet Circle:** Volunteer circles (*Sinau Bareng* / *Gotong
  Royong*)—invitational prompts, rotating *amanah*, hard scale-down cutoffs,
  elder read-back confirmation, fact-only checks, 2-person *kas* confirmation,
  1-page Candlelight offline cards, Deterministic Friction Digest.
- **Preset B — Clean Enterprise:** Fiduciary SMEs / agencies—strict collective
  perimeter (`B-ledger` + `B-work`), **AI may raise, never clear**, blind
  receiving + three-way match, human-originated rationales, protected Spine
  parameters, explicit jurisdictional baseline.
- **Preset C — Hybrid Organism:** Mixed postures per branch—exemplified by an
  Indonesian village (*Desa*) running pre-*SPP* public-audit transparency
  alongside mandatory Siskeudes + rotating physical witnessing on *Dana Desa*
  and Preset A on harmonious *gotong royong*.
- **Preset D — Open Lab / Custom Experiment:** Unlocks any dial (including
  consenting AI-led experiments) while keeping the Three Physics Laws intact
  (truthful `ai-cleared` provenance, visible power map, clean exit).

## Master Canonical System Map (How All Layers Snap Together)

Every layer of the conceptual architecture follows the same discipline:
**tiny universal primitives + minimal always-on Physics Laws + pluggable
declarative presets**, keeping the actual v1 field pilot
([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)) strictly bounded to one
recurring handoff:

```text
+-----------------------------------------------------------------------------+
|  HUMAN SURFACES & REGIONAL REALITY  [Track 3: 05-end-user-delivery.md]      |
|  Level 0 Chat/Voice + Candlelight Cards | Level 1 Console | Level 2 Embed   |
|  + Pluggable Jurisdiction & Field Presets (Reference Preset: Indonesia)     |
+-----------------------------------------------------------------------------+
                                      |
                                      v
+-----------------------------------------------------------------------------+
|  GOVERNANCE, WORK, ACCOUNTABILITY & REMEDY KERNELS                          |
|  • Posture & Power Map  [01-conceptual-model.md] -> 3 Laws, 5 Dials, A–D    |
|  • Work & Exchange      [Track 6: 08] -> 4 Work Primitives + Exchange Modes |
|  • Accountability       [Track 5: 07] -> 9 Verbs + 6 Decision Aggregations  |
|  • Contestability       [Track 6: 08] -> 4-Step Dispute/Freeze/Remedy Loop  |
+-----------------------------------------------------------------------------+
                                      |
                                      v
+-----------------------------------------------------------------------------+
|  AI NETWORK & EXECUTION GOVERNOR    [Track 4: 06-ai-network-topology.md]    |
|  4 Primitives (Scoped World State, Principal-Bound Nodes, Typed Seams +     |
|  Zero-Tool Untrusted Intake, Deterministic Governor) + 4 Network Physics    |
|  Laws (Deterministic Non-LLM Cross-Div Endpoints) | Stage 1 (v1) -> 2 -> 3  |
+-----------------------------------------------------------------------------+
                                      |
              +-----------------------+-----------------------+
              v                                               v
+-------------------------------+       +-------------------------------------+
| MODULAR FOUNDATION (ELZOO)    |       | HORIZON SOCIETAL TRUST LAYER        |
| [Track 2: 04 & Plan: 09]      |       | [Track 1: 03] Needs -> Humans ->    |
| Surgical Stage 1 foundation   |       | Activity -> Optional RataHQ Adapter |
| during Baseline; Ph2+ frozen  |       | (Sidequest 02 & Plane 1 deferred)   |
+-------------------------------+       +-------------------------------------+
```

## Documents in This Research Folder *(Conceptual Baseline Frozen; Pre-Code Master Implementation Plan v0.5 Finalized Across Three External Audit Rounds & `Path O` Primary Channel Elevation)*

| File | Purpose | Status |
| --- | --- | --- |
| [`01-conceptual-model.md`](01-conceptual-model.md) | Synthesized v0.5+ substrate: Quiet Stewardship, Modality + Full Power Map, 3 Physics Laws, 5 Working Principles (`system-recorded` provenance), 5 Dials + 4 Presets, Frozen 3-Tier Scope | Hardened & Frozen (v0.5+) |
| [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) | **Single authoritative Stage 1 build spec:** `M0` pre-Baseline consent/roster freeze, primary `Path O` (Owned Sovereign Collective PWA) locked channel with 1-cycle human-only run-in & symmetric `card_display_ack` quorum (optional/deferred `Path T`/`Path W`), `Edition M.C` 3-counter lifecycle, split audio/text 24h staging with 1-day lifecycle backstop, terminating 5-step `STOP`, and exhaustive post-`T-7d` cancellation / outcome partition | **Specified Build Target (v0.7)** |
| [`03-societal-ecosystem-ratahq.md`](03-societal-ecosystem-ratahq.md) | Track 1 societal expansion: 4-primitive Capability–Contribution–Trust loop, Primitive #2 custody, Event-Anchored Peer Witnessing, and `RataHQ` (`f03127c`) contract realities | Hardened (v0.2 — Horizon) |
| [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) | Track 2 Elzoo mapping: 7 source/Contract caveats, **Stage-1-caller-only** Milestone 1 PRs (`1A` Format-2 `scoped_vault/1`, `1B` `reference_only` keyed-HMAC `ai-text`, `1C` `provenance-gate`, `1D` 15-command `human-commitment`, `1E-1..2` parsed-duration `<= 120.0s` STT) with `PRs 1E-3..4` deferred to optional future incumbent cohorts (`M5`) and `Doors.OwnedPwa` (`Path O`) as primary Stage 1 consumer channel door | Specified (v0.10) |
| [`05-end-user-delivery.md`](05-end-user-delivery.md) | Track 3 delivery: canonical Virtual Office + Zero-Proxy topology, primary `Path O` Owned Sovereign Collective PWA (`Doors.OwnedPwa`, 20-field binary signatures, `card_display_ack` quorum, action-time offline validity rule) with optional/deferred `Path T`/`Path W` incumbent paths (`1 Circle == 1 Space == 1 Door`), 21-key JCS receipts, and Indonesia Field Preset | Specified (v0.8) |
| [`06-ai-network-topology.md`](06-ai-network-topology.md) | Track 4 AI network topology: 4 primitives, 4 Network Physics Laws (rate-limited non-LLM cross-div endpoints, tool-less Stage 1 intake), 8 audited Elzoo limits & Stage 1→2→3 spectrum | Hardened (v0.2 — Stage 1 v1) |
| [`07-accountability-frameworks.md`](07-accountability-frameworks.md) | Track 5 accountability & decision kernel: 9 verbs, statutory-cure `HARD_VETO` vs. Sponsor-excluded `ESCALATABLE_OBJECTION`, Quiet *Amanah* (`T-48h` cutoff + delivery-quorum guard), and Phase 2+ presets | Hardened (v0.4 — Pilot/Ph2+) |
| [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md) | Track 6 work, cadence, contestability & exchange kernels: 4 Work Primitives (`revision + 1` inside/outside `T-48h`), 4-Step Dispute/Freeze/Remedy loop (v1 non-blocking `disputed` tag), and 4 Exchange Modes | Hardened (v0.2 — Pilot/Ph2+) |
| [`09-master-implementation-plan.md`](09-master-implementation-plan.md) | **Pre-execution master engineering plan (v0.5):** Stage-1-caller M1 PRs (`1A`–`1E-2`; `1E-3..4` deferred), elevated primary `Path O` Sovereign PWA (`M2.5`, 20-field binary signatures, 1-cycle run-in, `card_display_ack` quorum, `1..3` devices, offline warning), 15-command `human-commitment` table, exact `(M, C)` card pointer, 16 active Stage 1 2-level RLS tables, split audio/text staging + >5m `put_uncertain` reconciliation, parsed-duration STT reservations, 21-key receipts, terminating 5-step `STOP`, and WebAuthn/TOTP step-up API | **Pre-Code Spec Frozen (v0.5)** |
| [`insights-log.md`](insights-log.md) | Append-only ledger (`INS-001`–`INS-083`) reconciled across v0.5+, Tracks 1–6, Reviews 01–08 & Master Plan `09` v0.5, preserving every refined, deferred, and superseded idea | Reconciled & Frozen (v0.5+) |
| [`sidequests/01-schrodinger-note.md`](sidequests/01-schrodinger-note.md) | **Schrödinger Record & Cryptographic Deterrence** — honestly marked **Deferred Horizon** with Silent Hold retirement and 5 reopening prerequisites | Deferred Horizon (v0.4) |
| [`simulations/01-maiyah-sinau-bareng.md`](simulations/01-maiyah-sinau-bareng.md) | Fictionalized *Sinau Bareng*-inspired Preset A composite walkthrough (non-affiliated): scale-down cutoff, fact-only checks, elder read-back, 2-person *kas* confirm, Candlelight mode | Hardened (v0.4) |
| [`simulations/02-midsize-operating-company.md`](simulations/02-midsize-operating-company.md) | Preset B ("Clean Enterprise") walkthrough with hybrid Ops branch (60-person Indonesian operating firm): UU PDP/PKWT/LPSK baseline, Blind Receiving, human rationale, Power Map | Hardened (v0.3) |
| [`simulations/03-village-gotong-royong.md`](simulations/03-village-gotong-royong.md) | Preset C + Indonesia Field Preset sketch: Village *Dana Desa* (pre-*SPP* Siskeudes coexistence, public-RAB *ritase* witnessing, BPD/retaliation limits) alongside *Gotong Royong* | Hardened (v0.2) |
| [`reviews/01-red-team-critique.md`](reviews/01-red-team-critique.md) | Independent cold-read Red-Team critique (`pro` tier) of v0.3 | Archived |
| [`reviews/02-second-model-critique-a.md`](reviews/02-second-model-critique-a.md) | Independent second-model cold-read critique (Reviewer A) of v0.4 (`50c3720`) | Archived |
| [`reviews/02-second-model-critique-b.md`](reviews/02-second-model-critique-b.md) | Independent second-model cold-read critique (Reviewer B) of v0.4 (`50c3720`) | Archived |
| [`reviews/03-carbon-high-critique.md`](reviews/03-carbon-high-critique.md) | Independent cold-read critique (`gemini-4-carbon-high`) of Tracks 1–3, Elzoo Piece Contracts, `RataHQ` `f03127c`, and Indonesian field realities | Archived |
| [`reviews/04-carbon-high-tracks4-6-critique.md`](reviews/04-carbon-high-tracks4-6-critique.md) | Independent cold-read critique (`gemini-4-carbon-high`) of Tracks 4–6, 24 Elzoo Piece Contracts, game-theory exploits, and pre-pilot Elzoo overhaul fork | Archived |
| [`reviews/05-external-final-audit-a.md`](reviews/05-external-final-audit-a.md) | Independent external conceptual audit A (pinned to `8f39dd9`) | Archived |
| [`reviews/05-external-final-audit-b.md`](reviews/05-external-final-audit-b.md) | Independent external conceptual audit B (pinned to `8f39dd9`) | Archived |
| [`reviews/05-external-final-audit-c.md`](reviews/05-external-final-audit-c.md) | Independent external conceptual audit C (pinned to `8f39dd9`) | Archived |
| [`reviews/06-external-plan-audit-r1a.md`](reviews/06-external-plan-audit-r1a.md) | Independent external Master Plan Round 1 audit A (pinned to `81e048b`) | Archived |
| [`reviews/06-external-plan-audit-r1b.md`](reviews/06-external-plan-audit-r1b.md) | Independent external Master Plan Round 1 audit B (pinned to `81e048b`) | Archived |
| [`reviews/07-external-plan-audit-r2a.md`](reviews/07-external-plan-audit-r2a.md) | Independent external Master Plan Round 2 audit A (pinned to `7b6b08d`) | Archived |
| [`reviews/07-external-plan-audit-r2b.md`](reviews/07-external-plan-audit-r2b.md) | Independent external Master Plan Round 2 audit B (pinned to `7b6b08d`) | Archived |
| [`reviews/08-external-plan-audit-r3a.md`](reviews/08-external-plan-audit-r3a.md) | Independent external Master Plan Round 3 closure audit A (pinned to `c5f8617`; all pre-M0/pre-code findings folded into `09` v0.4 & `02` v0.6) | Archived |
| [`reviews/08-external-plan-audit-r3b.md`](reviews/08-external-plan-audit-r3b.md) | Independent external Master Plan Round 3 closure audit B (pinned to `c5f8617`; verdict **`GO TO EXECUTE`**, with all conditions folded into `09` v0.4 & `02` v0.6) | Archived |

## Research Freeze & Pre-Code Specification Status (`INS-067`–`INS-083`)

Archived review verdicts stay strictly attached to the exact commits they
audited (`8f39dd9` for Reviews 05A–05C; `81e048b` for Round 1 Plan Audits
06A–06B; `7b6b08d` for Round 2 Plan Audits 07A–07B; `c5f8617` for Round 3 Plan
Audits 08A–08B, where Reviewer 08B returned **`GO TO EXECUTE`** with zero
blockers). Every remaining specification update from Round 3 (08A + 08B) and the
`INS-083` elevation of `Path O` as the primary Stage 1 locked channel (with
`PRs 1E-3..4` deferred to optional future incumbent cohorts) is now recorded in
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) (`v0.5`)
and [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) (`v0.7`); **runtime
verification evidence (`Proof [P]`, `Type [T]`, `Test [X]`, `Monitor [M]`) is
produced only as each Milestone 1–4 PR compiles and runs its checks**:

1. **Track 1 — Concept Expansion (Hardened v0.2 — Deferred Horizon):** [`03-societal-ecosystem-ratahq.md`](03-societal-ecosystem-ratahq.md)
2. **Track 2 — Elzoo Modular Component Mapping (Specified v0.10 — Stage-1-Caller M1 Only; `PRs 1E-3..4` Deferred):** [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md)
3. **Track 3 — End-User Delivery & Jurisdiction Presets (Specified v0.8 — `Path O` Primary):** [`05-end-user-delivery.md`](05-end-user-delivery.md)
4. **Track 4 — Canonical AI Network Topology (Hardened v0.2 — Stage 1 v1):** [`06-ai-network-topology.md`](06-ai-network-topology.md)
5. **Track 5 — Canonical Accountability & Decision Aggregation (Hardened v0.4 — Pilot/Ph2+):** [`07-accountability-frameworks.md`](07-accountability-frameworks.md)
6. **Track 6 — Canonical Work, Cadence, Contestability & Exchange (Hardened v0.2 — Pilot/Ph2+):** [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md)
7. **Master Engineering Plan (Specified v0.5 — Ready for Milestone Execution):** [`09-master-implementation-plan.md`](09-master-implementation-plan.md)
