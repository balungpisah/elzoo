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
|  4 Primitives (Scoped World State, Principal-Bound Nodes, Typed Seams,      |
|  Deterministic Governor) + 4 Network Physics Laws | Stages 1 -> 2 -> 3      |
+-----------------------------------------------------------------------------+
                                      |
              +-----------------------+-----------------------+
              v                                               v
+-------------------------------+       +-------------------------------------+
| MODULAR FOUNDATION (ELZOO)    |       | HORIZON SOCIETAL TRUST LAYER        |
| [Track 2: 04] 6 audited Piece |       | [Track 1: 03] Needs -> Humans ->    |
| caveats, 5 Piece families +   |       | Activity -> Optional RataHQ Adapter |
| hard-cut overhaul option      |       | (Sidequest 02 & Plane 1 deferred)   |
+-------------------------------+       +-------------------------------------+
```

## Documents in This Research Folder

| File | Purpose | Status |
| --- | --- | --- |
| [`01-conceptual-model.md`](01-conceptual-model.md) | Synthesized v0.5 substrate: Quiet Stewardship, Modality + Power Map, 3 Physics Laws, 5 Working Principles, 5 Dials + 4 Presets, v1 vs. Deferred split | Hardened baseline (v0.5+) |
| [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) | Concrete, falsifiable v1 pilot wedge ("Quiet Steward for one recurring handoff") with A/B test against a plain pinned chat message | Drafted (v0.1) |
| [`03-societal-ecosystem-ratahq.md`](03-societal-ecosystem-ratahq.md) | Track 1 societal expansion: 4-primitive Capability–Contribution–Trust loop, Primitive #2 custody, Event-Anchored Peer Witnessing, and `RataHQ` (`f03127c`) contract realities | Hardened (v0.2) |
| [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) | Track 2 Elzoo mapping: 6 `ready` Piece Contract caveats, 5 canonical Piece families vs. Product/Assembly layer, and 4 critical host glue requirements | Hardened (v0.3) |
| [`05-end-user-delivery.md`](05-end-user-delivery.md) | Track 3 delivery: canonical Virtual Office + Zero-Proxy topology, Level 0 governance parity, two-tier `Operator/Admin`, and pluggable Jurisdiction/Field Presets (Indonesia reference preset) | Hardened (v0.2) |
| [`06-ai-network-topology.md`](06-ai-network-topology.md) | Track 4 AI network topology: 4 canonical primitives (Scoped World State, Principal-Bound Nodes, Typed Seams, Deterministic Governor), 4 Network Physics Laws, 3-stage growth spectrum & 4 dials | Drafted (v0.1) |
| [`07-accountability-frameworks.md`](07-accountability-frameworks.md) | Track 5 accountability & decision kernel: 9 atomic verbs + Escalation binding (RACI/RASCI/RACI-VS/DACI/RAPID/MOCHA/CRIB/Quiet *Amanah*) + 6 pluggable Decision Aggregation presets | Drafted (v0.2) |
| [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md) | Track 6 work, cadence, contestability & exchange kernels: 4 Work Primitives + 5 Work-Shape presets, 4-Step Dispute/Freeze/Remedy loop + 4 Resolver presets, and 4 Exchange Mode presets | Drafted (v0.1) |
| [`insights-log.md`](insights-log.md) | Append-only ledger (`INS-001`–`INS-062`) reconciled across v0.5+ and Tracks 1–6 + Review 03, preserving every refined, deferred, and superseded idea | Reconciled (v0.5+) |
| [`sidequests/01-schrodinger-note.md`](sidequests/01-schrodinger-note.md) | **Schrödinger Record & Cryptographic Deterrence** — honestly marked **Deferred Horizon** with Silent Hold retirement and 5 reopening prerequisites | Deferred Horizon (v0.4) |
| [`simulations/01-maiyah-sinau-bareng.md`](simulations/01-maiyah-sinau-bareng.md) | Preset A walkthrough (*Sinau Bareng* Simpul): scale-down cutoff, fact-only checks, elder read-back, 2-person *kas* confirm, Candlelight mode | Hardened (v0.4) |
| [`simulations/02-midsize-operating-company.md`](simulations/02-midsize-operating-company.md) | Preset B ("Clean Enterprise") walkthrough with hybrid Ops branch (60-person Indonesian operating firm): UU PDP/PKWT/LPSK baseline, Blind Receiving, human rationale, Power Map | Hardened (v0.3) |
| [`simulations/03-village-gotong-royong.md`](simulations/03-village-gotong-royong.md) | Preset C + Indonesia Field Preset sketch: Village *Dana Desa* (pre-*SPP* Siskeudes coexistence, public-RAB *ritase* witnessing, BPD/retaliation limits) alongside *Gotong Royong* | Hardened (v0.2) |
| [`reviews/01-red-team-critique.md`](reviews/01-red-team-critique.md) | Independent cold-read Red-Team critique (`pro` tier) of v0.3 | Archived |
| [`reviews/02-second-model-critique-a.md`](reviews/02-second-model-critique-a.md) | Independent second-model cold-read critique (Reviewer A) of v0.4 | Archived |
| [`reviews/02-second-model-critique-b.md`](reviews/02-second-model-critique-b.md) | Independent second-model cold-read critique (Reviewer B) of v0.4 | Archived |
| [`reviews/03-carbon-high-critique.md`](reviews/03-carbon-high-critique.md) | Independent cold-read critique (`gemini-4-carbon-high`) of Tracks 1–3, Elzoo Piece Contracts, `RataHQ` `f03127c`, and Indonesian field realities | Archived |

## Active 6-Track Status

1. **Track 1 — Concept Expansion (Hardened v0.2):** [`03-societal-ecosystem-ratahq.md`](03-societal-ecosystem-ratahq.md)
2. **Track 2 — Elzoo Modular Component Mapping (Hardened v0.3):** [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) *(hard-cut Elzoo overhaul also explicitly on the table per `INS-055`).*
3. **Track 3 — End-User Delivery & Jurisdiction Presets (Hardened v0.2):** [`05-end-user-delivery.md`](05-end-user-delivery.md) *(cross-collective social/human commons parked as `Sidequest 02`).*
4. **Track 4 — Canonical AI Network Topology (Drafted v0.1):** [`06-ai-network-topology.md`](06-ai-network-topology.md)
5. **Track 5 — Canonical Accountability & Decision Aggregation (Drafted v0.2):** [`07-accountability-frameworks.md`](07-accountability-frameworks.md)
6. **Track 6 — Canonical Work, Cadence, Contestability & Exchange (Drafted v0.1):** [`08-work-cadence-and-remedy.md`](08-work-cadence-and-remedy.md)
