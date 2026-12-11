# Sidequest 01: Schrödinger Record & Cryptographic Deterrence (Deferred Horizon)

Status: **Deferred Horizon** (**v0.4** — Aligned with v0.5, 2026-12-11).
Preserved for future exploration; **OFF by default in v1** under Working
Principle 5 (*Precondition & Anchor Gating*). Incorporates structural audits
from
[`reviews/01-red-team-critique.md`](../reviews/01-red-team-critique.md),
[`reviews/02-second-model-critique-a.md`](../reviews/02-second-model-critique-a.md),
and
[`reviews/02-second-model-critique-b.md`](../reviews/02-second-model-critique-b.md).

---

## 1. Original Insight Worth Preserving

Naive "total transparency" breaks down in attention-economy / buzzer
environments because bad actors weaponize incomplete viral leaks while honest
witnesses face immediate personal retaliation. The **Schrödinger Record** idea
proposed flipping risk asymmetry through **uncertainty (superposition)**: making
it impossible for a bad actor to calculate whether—or by how many witnesses—an
immutable, timestamped record of misconduct was created.

---

## 2. Why This Mechanism Is Honestly Deferred Out of v1

Two independent rounds of adversarial review exposed five concrete blockers
that must be genuinely solved (not hand-waved) before Schrödinger Record, ZKP
risk pools, or Plane 1 sovereign vaults can safely ship in a high-stakes
workplace:

1. **Perimeter Sovereignty Removed Independent Brief Verification:**
   Once corporate work (`B-ledger` / `B-work`) stays inside the collective's
   perimeter to protect trade secrets and Indonesian UU PDP compliance, an
   off-perimeter Plane 1 Personal Agent can no longer read corporate documents
   to cross-check whether the Company AI omitted an unfavorable clause.
   Lightweight receipt hashes have two hard limits: without preserved preimages
   or an external witnessed log, a hash becomes unverifiable if Plane 2 deletes
   the artifact under retention rules; and even a valid receipt establishes
   acknowledgment of *what was shown*, **not** completeness (`coverage unknown`
   absent an independent versioned source register).
2. **Silent Hold Failed Both Logic and Bayes' Math *(Superseded)*:**
   Earlier draft attempts (v0.3–v0.4) to replace coerced falsification with a
   "Silent Hold" disguised as a 10% random audit broke down under Review 02A &
   02B:
   - *Bayes collapse:* At random rate $r = 0.10$ and clerk trigger rate
     $p = 0.5$, the supervisor's posterior probability that the clerk triggered
     the hold is **$82\%$** (4-to-1 odds against the clerk). Masking below 50%
     requires $r \ge 33\%$, which recurring labor costs make unsustainable.
   - *Ledger-truth contradiction:* Storing a fake `"automated random"` reason
     breaks Working Principle 2, while storing the true reason leaks to Plane 2
     `Operator/Admin`.
   - *Cleaner standard fix:* **Blind receiving + three-way match** (clerk
     counts without seeing PO quantity, or records workflow status
     `count unverified` / `verification pending` before payment authority
     releases funds) removes the coercion point cleanly without ledger
     deception.
3. **Effective Incident Pool Size ($k$) Almost Never Reaches 25:**
   Even in a large company, the set of people who witnessed a *specific* shady
   meeting or delivery is usually 2–6 people. Separating risk nullifiers from
   check-ins closed Nullifier Burn, but removing chaffing restored timing
   correlation—leaving ZKP incident signaling ineffective for small-witness
   events.
4. **Unresolved Custodian, Blind-Indexing & Linkage Decisions:**
   - Selective unsealing via "time-bucketed escrow" either decrypts everyone's
     bucket (mass decryption) or reveals person+time metadata to the custodian.
   - A shared cooperative/union Plane 1 host or chat phone number re-introduces
     a linkage point across collectives.
   - Real Indonesian SMEs lack a standing neutral statutory ombudsman for
     private-sector internal reporting (LPSK covers criminal proceedings, not
     routine internal SME disputes; PKWT non-renewal requires zero cause).
5. **Unfunded Plane 1 Hosting & Key-Custody UX:**
   Someone must fund and maintain independent personal infrastructure and key
   recovery for minimum-wage workers without giving control back to employers.

---

## 3. Prerequisites to Re-Open This Sidequest in a Future Horizon

Re-activate Schrödinger Record / Plane 1 sovereign escrow **only** for a
deployment that satisfies all five gates explicitly:

1. **Named, Funded External Institutional Anchor** with real jurisdiction,
   conflict-of-interest alternate, and enforcement authority (not a phantom
   internal committee).
2. **Explicit Custodian Metadata Policy** solving selective blind-indexing
   without mass decryption, on-device plaintext tags, or linkable Zone A
   commitments.
3. **Independent Witnessed Transparency Log** (so collective retention/deletion
   cannot silently invalidate worker receipt hashes, and briefs + source
   registers are versioned independently of the briefing agent).
4. **Sustainable Non-Employer Payer & Custody Model** for Plane 1 (e.g.,
   funded cooperative/union/public-interest infrastructure with audited local
   passkey recovery).
5. **Honest Scope Claims:** Never claim cryptographic immunity against economic
   retaliation (such as PKWT contract non-renewal), small-witness ($k < 25$)
   anonymity, or cumulative release-differencing / correlated-rumor inference.
