# Track 1 — Societal Expansion: The 4-Primitive Capability–Contribution–Trust Loop

Status: Working conceptual draft (**v0.2** — Hardened against Review 03 /
`RataHQ` `f03127c` Contracts, 2026-12-11; aligned with
[`01-conceptual-model.md`](01-conceptual-model.md) v0.5). Conceptual
exploration only—no implementation claims, proofs, tests, or observed field
deployments. External service study references `balungpisah/ratahq` at commit
`f03127c9aea5e77ca1a9cd7b9fb4574510cbe31f` (read-only inspection; no code
executed or copied).

---

## 1. Beyond Old-World Silos (Why Four Separate Institutions Existed)

Traditional society split human growth and collaboration into four separate
bureaucracies—**Education**, **Personal Trackers**, **Workplaces / Community
Groups**, and **Job Markets**—largely because of pre-AI coordination limits:

| Old-World Silo | Old-Tech Limitation That Forced It | What Opens Up With Quiet AI + `RataHQ` |
| --- | --- | --- |
| **Schools & 4-Year Degrees** | Mentorship was scarce and slicing real work into safe learning steps cost too much coordination—so society batched people by age into classrooms solving synthetic exercises and issued static paper proxies (diplomas). | Quiet AI + peer stewards can carve real needs into **safe, scaffolded stretch tasks** calibrated to a person's consented learning goals, turning real participation into living apprenticeship. |
| **Jobs, Resumes & Interviews** | Discovering reliable skill did not scale past Dunbar's number (~150 people), forcing rigid bundled "Job Titles," self-written resumes (now flooded by AI spam), and brand-name or nepotism filtering. | Real needs can match real, contextual, outcome-verified capability directly—spanning from short community handoffs all the way to stable multi-year salaried commitments. |
| **Reputation & Boss Reviews** | Tracking who followed through across contexts broke outside small villages, collapsing into single-boss authority or popularity contests. | `RataHQ` scales **village-grade contextual trust** (*functional craft trust* separate from *referral judgment trust*) past Dunbar's number without creating a global social-credit score. |
| **Disconnected Self-Development** | Work, learning, community care, and personal direction lived in fragmented apps with no unified private mirror. | Personal growth becomes an individual's **private lens**—strictly outside employer Plane 2—over their own real participation and claimed skill contexts. |

---

## 2. One Canonical Cycle: Four Irreducible Primitives

Rather than bolting together four old-world products, the horizon societal
layer expresses **one canonical, jurisdiction-neutral cycle** obeying the
**Three Physics Laws** and **Five Working Principles** in
[`01-conceptual-model.md`](01-conceptual-model.md):

```text
                      ┌─────────────────────────┐
                      │     1. REAL NEEDS       │
                      │ (Risk envelope, horizon │
                      │  & exchange mode: mutual│
                      │  aid <-> commons <->    │
                      │  stable paid work)      │
                      └────────────┬────────────┘
                                   │  Quiet Steward matches need
                                   │  (proven craft OR opted-in stretch)
                                   ▼
 ┌─────────────────────────┐  ┌─────────────────────────┐
 │  4. CONTEXTUAL MEMORY   │  │    2. LIVING HUMANS     │
 │ (`RataHQ` — opt-in,     │◄─┤  • Claimed craft proof  │
 │  independent service)   │  │  • Voluntary growth     │
 │ • Functional Trust      │  │    edges & direction    │
 │ • Referral Trust        │  │    (OUTSIDE employer    │
 │ • Grant-Bound Passport  │  │     Plane 2!)           │
 └────────────┬────────────┘  └────────────┬────────────┘
              │                            │
              │  Informs next match,       │  Humans + Quiet AI meet
              │  mentorship & personal     │  inside consented posture
              │  reflection                ▼
              │               ┌─────────────────────────┐
              └───────────────┤   3. SHARED ACTIVITY    │
                (double       │ (Mutual Aid / Work /    │
                 opt-in       │  Practice — one arena!) │
                 verified     │  • Meets the real need  │
                 outcomes)    │  • Grows the human      │
                              │  • Honest `B-ledger`    │
                              └─────────────────────────┘
```

### Custody & Authority Guardrails (Review 03 Hardening)
1. **Strict Custody Boundary for Primitive #2 (*Living Humans*):**
   Consistent with [`01-conceptual-model.md`](01-conceptual-model.md) §7
   (where Plane 1 personal vaults and worker profiling are **OFF / Deferred**)
   and [`reviews/02-second-model-critique-a.md`](reviews/02-second-model-critique-a.md)
   (excluding company-side capacity signals), Primitive #2 personal growth
   edges, life capacity, and career direction **never live inside an employer's
   Plane 2 database** (which would hand the employer's `Operator/Admin` a
   worker profiling & capacity-surveillance DB). Those personal fields activate
   only when hosted in a separate individual-owned or neutral commons custody
   layer (Sidequest 02 / future Plane 1).
2. **Independent Neutral `application_id` for Two-Way Employer Trust:**
   In `RataHQ` (`f03127c`), each platform workload signs evidence inside its
   own `application_id`, `platform_handle` acts only as an actor (never a
   `subject_handle`), and reading opinions/projections requires an active
   `Owner-Presentation-Grant-Id` registered by that owning application. An
   employer running its own `application_id` could therefore refuse to sign
   unfavourable evidence against itself or revoke its presentation grant.
   **Two-way employer/collective reputation therefore requires an independent
   neutral or cooperative `application_id`** outside the rated employer's
   control.

---

## 3. Two-Loops Transition & Grounded Realities

Consistent with **Two-Loops system change**, every collective and individual
chooses their posture and pace freely—local legal, payment, and cultural
realities plug in as **Jurisdiction & Field Presets** (see
[`05-end-user-delivery.md`](05-end-user-delivery.md) §5) without hardcoding
one country into the canonical loop:

1. **Livelihood Stability (Not Gig-Economy Precarity):** Primitive #1 spans
   from short micro-contributions all the way to stable multi-year retainers
   and salaried stewardships—preserving income predictability.
2. **Deep Study & Formal Safety Licensing:** High-risk regulated professions
   (medicine, structural engineering, law) retain statutory credentials as
   explicit deterministic preconditions alongside real-world outcomes.
3. **Anti-Blacklist & Second-Chance Safeguards:** Contextual area isolation,
   typed abstentions (`"unknown"` $\ne$ `"bad"`), exclusion of safety/boundary
   actions from trust scoring, and quorum/control-group anti-clique bounds
   prevent one hostile manager or clique from creating a permanent blacklist.

---

## 4. Honest Boundary on Sincerity (*Ikhlas*) & Event-Anchored Peer Witnessing

No machine can read a human heart (*niat*). Any "AI Sincerity Score" or public
leaderboard would immediately trigger Goodhart's Law (performative gaming /
*riya'*).

**Why v0.1's "Silent Chat Harvest" Was Retired (`INS-045` Refined):**
Review 03 demonstrated analytically that passively scanning group chats to
silently harvest *"thank you"* messages violates **Working Principle 1**
(ambient chat surveillance / data minimisation), **Working Principles 2 & 3**
(committing external trust effects from `ai-inferred` text vulnerable to
sarcasm, banter, and polite coordinator-thanking), and **Contestability**
(buffering hidden shadow dossiers until later opt-in).

**Replacement Pattern — Event-Anchored Peer Witnessing at Activity Close:**
- **Never scrape ambient group chat** and **never build hidden shadow dossiers
  or virtue leaderboards.**
- **Pure mutual-aid circles default `RataHQ` export OFF** so badge-hunters have
  nothing to farm.
- Where a collective and both participants have **explicitly opted in**
  (double opt-in *prior* to `RataHQ` enrollment):
  - At **explicit activity close / reconciliation** (not ambient chat), the
    closing prompt offers an optional, low-friction, craft-scoped line:
    *"Anyone whose quiet craft work made this outcome happen? (optional)"*.
  - Only **human-originated or `ai-extracted-human-confirmed`** peer
    observations tied to a concrete craft context (`live-audio-setup`,
    `bookkeeping`, `carpentry`) are submitted—never self-evidence, never
    reflexive `"thx"`, and never labeled an `"Ikhlas Score"`.
  - **Transitive referral awareness:** Because `RataHQ` allows
    `activity-attested` and `vouch` atoms to build outgoing referral edges
    (`P_su`), unverified appreciation should remain strictly craft-scoped and
    paired with explicit outcome resolutions where referral weight matters.

---

## 5. Architectural Boundary With `RataHQ` (`f03127c` Contract Realities)

**Decision:** Do **not** port `RataHQ` into Elzoo—wrap it as an independent
trust-authority service behind a protocol-faithful Elzoo Integration Adapter
([`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md)).

To keep integration honest against `balungpisah/ratahq` at `f03127c`, callers
must respect four real HEAD contract invariants:

1. **Governor-Signed Continuity Roster & Trust Release Required:**
   `Session.enrol_member/3` creates an `"unclaimed"` application-local handle
   with `unknown` control group (`g = 0`: valid target, **never** a source or
   referee). Computing live trust opinions requires both a governor-signed
   continuity roster assigning control groups and an offline governor-signed
   `ratahq-trust-release/1` bundle (zero-config defaults are not yet shipped).
2. **Grant & Epoch Required at Write Time:**
   `submit_typed_claim` requires `Owner-Presentation-Grant-Id` and
   `Expected-Participation-Epoch` at write time (membership changes advance the
   epoch and invalidate prior grants); `submit_evidence_record` requires both
   `actor_handle` and `subject_handle` to be Active enrolled members beforehand.
3. **Single-App Opinion vs. Grant-Bound Cross-App Projection:**
   `POST /api/v1/passport/trust-opinion` evaluates only the calling
   application's own evidence. Cross-app portability (`sources`, max 8) runs on
   `/projection`, requiring each source application to register matching
   standalone grants (`grant_id`, `purpose`, `recipient`, `period`).
4. **HTTPS OIDC Identity Boundary:**
   Redeeming subject invitations (`/subject/invitations/redeem`) requires a
   public HTTPS OIDC IdP (not raw chat phone numbers), and an independent
   unclaimed-member claim/rejoin ceremony remains pending at `f03127c`.

---

## 6. Deferred Sequencing Note

This societal expansion is the **horizon north star** informing interface
boundaries—it does **not** expand [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md).
The v1 Quiet Steward pilot tests one small recurring handoff first, with
`RataHQ` integration turned **OFF** until the handoff earns its place against a
plain pinned chat baseline.
