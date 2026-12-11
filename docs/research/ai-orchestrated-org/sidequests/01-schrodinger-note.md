# Sidequest 01: Schrödinger Record & Integrity Mechanisms

Status: Working conceptual draft (v0.3 — Red-Team Hardened, 2026-12-10).
Conceptual exploration only—not an implemented cryptographic protocol, Elzoo
Piece, or security audit. Incorporates structural fixes from
[`reviews/01-red-team-critique.md`](reviews/01-red-team-critique.md) under the
Five Canonical Principles.

---

## 1. Diagnosis: Why "Total Transparency" Breaks Down

Two chronic failures haunt organizations and institutions:
1. **Reality Grounding Gap:** Official records diverge from physical, verbal,
   and social reality—creating the grey zone where coercion and corruption live.
2. **Failure of Naive Transparency:** In an attention economy of buzzers and
   viral outrage, public leaks of incomplete fragments create noise without
   remedy while leaving witnesses exposed to immediate retaliation.

People act on perceived risk. **Schrödinger Record** flips the risk asymmetry
**pre-emptively and without pre-judgment**—making misconduct an incalculable
bet while keeping honest actors safe—subject strictly to the **Five Canonical
Principles** (especially Perimeter Sovereignty, Never Lie to the Ledger,
Precondition-Gated Capabilities, and Honest Boundaries of Software).

---

## 2. Regime-Matched Integrity Ladder (Canonical Principle 3)

Red-Team Review 01 demonstrated that **cryptographic ZKP anonymity collapses
when the effective set of witnesses with domain knowledge is small** (e.g., 3–4
people on a warehouse dock, or 15 volunteers in a monthly circle). Therefore,
integrity protection is **precondition-gated by effective interchangeable pool
size $k$**:

| Effective Witness Pool ($k$) | Mechanism Activated | Why |
| --- | --- | --- |
| **Small / High-Context ($k < 25$)** *(e.g., local volunteer circle, small team, single dock)* | 1. **Universal Routine Checks** (same neutral policy check asked on *every* item/venue—never triggered by secret votes, preventing paranoia).<br>2. **Silent Hold / Masked Random Sampling** (below).<br>3. **External Human Ombudsman / Statutory Channel.** | Below $k = 25$, domain knowledge immediately identifies who spoke regardless of ZKP math. Universal neutral procedures protect both truth and relationships without ZKP theater. |
| **Large / Interchangeable ($k \ge 25$)** *(e.g., enterprise division, agency, multi-site network)* | **ZKP Set-Membership + Separate Risk Nullifiers + Signal Fusion** (combining multi-witness anonymous ZKP proofs with objective operational/financial telemetry). | Pool size is genuinely large enough that structured risk buckets + temporal jitter provide meaningful anonymity while preventing spam. |

---

## 3. Never Lie to the Ledger: Silent Hold / Masked Verification (Replaces Coerced Falsification)

*Supersedes the earlier v0.2 "Coerced-Compliance Shield" (`INS-029`), which
Red-Team Review 01 proved dangerous on two grounds: knowingly attesting false
numbers in Zone B lets bad money leave immediately (active complicity hazard)
and hands a genuinely colluding insider a free "I was pressured" alibi card.*

**Replacement Pattern — Silent Hold / Masked Random Sampling:**
1. The collective runs a **baseline deterministic random audit rate** (e.g.,
   10% of receiving confirmations, vendor changes, or disbursements are
   automatically routed to an independent 2nd-pair-of-eyes verification before
   payment releases).
2. When a junior worker is pressured by a corrupt supervisor to rubber-stamp a
   short delivery or shady record, the worker does **not** falsify Zone B.
   Instead, they trigger a **Silent Hold**—which routes the item into the
   **exact same neutral verification queue** with the exact same UI message
   (*"Selected for routine automated verification hold"*).
3. **Result:** Payment/execution freezes **before** money disappears; the
   supervisor cannot tell whether the worker nudged the check or the routine
   random dice roll hit; and the official ledger (Zone B) stays truthful.

---

## 4. Perimeter Sovereignty & Honest Personal Vault Scope (Canonical Principle 1)

Red-Team Review 01 showed that mirroring bulk corporate quotes, vendor PDFs,
customer PII, or Layer 2 work scratchpads into an unrevocable employee personal
cloud destroys trade-secret legal standing and breaches GDPR/PDPA.

Therefore, the boundary between **Plane 1 (Individual)** and **Plane 2
(Collective)** is drawn cleanly:

- **Inside Plane 2 (Collective-Governed, Offboard-Revocable):**
  - Layer 1 Mother Briefs, work inputs, corporate documents, and Layer 2
    private Child Helper draft sessions.
  - Zone B Permanent Collective Ledger (deliverables, formal decisions, human
    rationales).
  - Zone C Systemic Aggregates (ZKP-authenticated only when $k \ge 25$).
- **Inside Plane 1 (Individual-Owned, Survives Termination):**
  - **Lightweight Dual-Sided Signed Receipt Hashes:** Small cryptographic
    receipts proving *"Role X submitted artifact hash `H` / logged exception at
    time `T`"*—giving tamper-evident anti-scapegoating proof **without**
    retaining bulk corporate IP databases.
  - **Personal Whole-Life Journal & Working Style:** Private reflections,
    personal goals, opt-in Plane 3 personal coaching, and portable ergonomics.
  - **External Statutory Witness Records (Schrödinger Vault):** Strictly
    voluntary contemporaneous witness notes concerning unlawful or unethical
    acts, held outside employer control and governed by statutory whistleblower
    and legal due-process rules.

---

## 5. Honest Cryptographic Split & Hardened Defenses

- **Where ZKP does *not* fit:** Proving semantic truthfulness of LLM prose
  (zkML). Prose distillation and verification rely on clear trust boundaries
  and human review of editable **Clay**, plus signed source-artifact provenance
  (noting honestly that hashing proves post-upload integrity, while vendor
  registry checks and market benchmarks address pre-upload quote rigging).
- **Where cryptography & deterministic math *do* work (with Red-Team fixes):**
  1. **Append-Only Timestamp Commitments:** `H = Hash(record || salt)` anchored
     to a transparency log proves contemporaneous existence.
  2. **ZKP Set-Membership + Isolated Risk Nullifiers ($k \ge 25$ only):**
     - **Closing Nullifier Burn:** Routine team climate check-ins MUST use a
       separate nullifier domain from independent risk/integrity flags so a
       manager cannot force an "all-green" check-in to consume employees' fraud
       nullifiers.
     - **Closing Admin Sybil / Root Forking:** ZKP pool membership roots must
       be tied to independently verified payroll/membership ledgers and
       published on a single public/auditable root log so admins cannot inject
       ghost accounts or fork roots per shift to tag whistleblowers.
  3. **Signal Fusion:** Combining independent ZKP risk flags with objective
     operational/financial anomalies (including rolling vendor aggregation,
     unit-price outlier detection against market benchmarks, and nominee-vendor
     beneficial-owner checks—not merely same-vendor invoice splitting).
  4. **Pairwise Cryptographic Unlinkability Across Collectives:** Identities
     used across workplaces, schools, and civic bodies are mathematically
     unlinkable to prevent cross-institutional surveillance.

---

## 6. Honest Boundaries of Software (Canonical Principle 5)

To keep the concept intellectually honest and avoid cryptographic theater, four
hard limits are explicitly acknowledged rather than hand-waved:

1. **Social & Economic Retaliation:** Even with Masked Random Holds and ZKP
   pools, software cannot legally stop a malicious manager from silently
   declining to renew a temporary employee's contract. Software narrows the
   attacker's certainty and preserves tamper-evident receipts; **labor law,
   independent oversight, and human governance** must protect livelihood.
2. **Real Institutional Custodians (No Phantom Quorums):** A 60-person SME does
   not have a magical internal "Ethics Quorum." Any threshold-escrowed witness
   vault requires a **real external institutional anchor** (e.g., statutory
   ombudsman, external legal counsel, or accredited third-party whistleblower
   escrow) and a concrete **blind-indexing** scheme (such as time-bucketed
   escrow identifiers) so a narrow legal order can unseal one specific incident
   without mass-decrypting unrelated personal journals.
3. **Media & Traffic Reality:** Uploading large evidence photos immediately
   after a dock incident breaks steady-cadence chaffing cover and carries
   physical risk on a supervised floor. High-risk evidence capture requires
   explicit operational safety guidance, not reliance on invisible chaff cover.
4. **Plane 1 Hosting Economics & Key UX:** Low-income workers will not pay for
   an independent frontier-LLM cloud, and employer-paid hosting compromises
   independence. Sustainable deployment requires **lightweight local-first
   clients** (with low-cost/free cryptographic receipt anchoring) and/or
   **cooperative, union, or public-interest non-profit Plane 1 hosting**, backed
   by passkey/hardware key custody with clear recovery.
