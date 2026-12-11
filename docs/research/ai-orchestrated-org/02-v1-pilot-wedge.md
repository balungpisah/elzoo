# v1 Pilot Wedge: Quiet Steward for One Recurring Handoff

Status: Working pilot specification (**v0.1**, 2026-12-11). Conceptual pilot
plan only—not yet mapped to Elzoo Pieces or runtime services. Scopes the narrow
Preset A wedge from [`01-conceptual-model.md`](01-conceptual-model.md),
synthesized from the unanimous convergence of independent
[`reviews/02-second-model-critique-a.md`](reviews/02-second-model-critique-a.md)
and
[`reviews/02-second-model-critique-b.md`](reviews/02-second-model-critique-b.md).

---

## 1. Why Start With One Small Handoff Instead of Full Procurement

Both independent cold-read reviews converged on the same discipline: **stop
hardening speculative machinery on paper and test the core soul ("Quiet
Stewardship") with real consenting humans first.**

- **Bounded stakes:** Zero adversarial employment leverage, zero trade-secret
  litigation risk, and safe failure modes.
- **Fast felt feedback:** Every monthly cycle tests the full loop in 30 days
  rather than waiting quarters for ERP/accounting integrations.
- **Honest falsifiability:** Forces real answers immediately on account
  ownership, running costs, bus factor, and whether real people actually prefer
  this over a pinned WhatsApp message.

---

## 2. Exact Pilot Scope (Preset A — "Quiet Circle")

**Target:** One recurring logistical handoff (for example, **sound setup &
pack-down**—or one monthly gathering preparation role—in **one willing small
volunteer circle or village *gotong royong* group**).

### In Scope (Active)
1. **Circle-Governed Event Record (`B-ledger`):** Minimal agreed fields with
   explicit provenance (`human-entered` vs. `ai-extracted-human-confirmed`):
   date, venue, steward (*amanah*), backup steward, gear location, and status.
2. **Rotating *Amanah* + Invitational Prompt:** At the agreed checkpoint (e.g.,
   T-7 days), Quiet Steward prepares one short editable **Clay** brief from
   confirmed facts and invites the scheduled or open steward. **Silence never
   assigns anyone.**
3. **Hard Scale-Down Cutoff:** Agreed upfront (e.g., T-48 hours). If no
   steward confirms sound setup by the cutoff, the circle automatically pivots
   to a graceful fallback (*"simple acoustic circle / no PA needed"*)—making
   declining genuinely guilt-free without implicitly shaming one known gear
   owner.
4. **Zero-App Inclusion + Read-Back Confirmation:** Members interact via their
   existing chat or short voice notes. Any voice or informal chat input is
   **read back / summarized cleanly** so non-app elders can confirm or correct
   it *before* it becomes a confirmed handoff fact.
5. **Dated 1-Page Candlelight Copy:** Exported 24 hours before the gathering
   (minimal PII—only consented steward contacts, gear location, backup steward,
   and pack-down plan; never private addresses or decline reasons) so the event
   runs effortlessly with zero internet or AI.
6. **Lightweight Voice Reconciliation:** Short post-event voice note from the
   steward or backup updates gear location and notes for next month's cycle
   (human-confirmed before committing).
7. **Deterministic Friction Digest:** Plain factual counts after each cycle
   (e.g., how late the role closed, whether backup was needed, how long
   reconciliation took) discussed over coffee by humans.

### Explicitly Out of Scope for Pilot Phase 1
- Cash / *kas* disbursements (if added later in Phase 2, strictly gated on
  **two-person confirmation** where the second confirmer did not handle cash).
- Mass public gathering audio recordings.
- Private reasons for declining (never requested or stored).
- Plane 1 personal vaults, ZKP, Schrödinger escrow, Silent Hold, automated
  worker profiling, Plane 3 RSI engine, and enterprise frameworks.

---

## 3. Mandatory Pre-Launch Conditions (Do Not Ship Without These)

1. **Build *with*, never *for*:** Explicit consent of one real circle before
   starting (never name a real community in public docs without its consent).
2. **Bus Factor $\ge 2$, Visible Power Map & Budget Cap:** Name the account
   owner and a second human maintainer before Day 1, disclose who holds
   `Operator/Admin` and `Model Vendor` access (Physics Law 2), agree on a small
   monthly inference/hosting budget cap (*urunan*), and document a clean
   exit/export path back to plain chat.
3. **Three Mandatory Rehearsals Before Live Use:**
   - One simulated **outage** (running off the 1-page Candlelight sheet).
   - One **conflicting update** (two stewards reporting different gear
     locations—verifying provenance & human resolution).
   - One **verbal correction by a non-app member** (verifying read-back works
     before anyone acts on a misheard voice note).
4. **Zero-Cost Pre-Wedge Check:** Review this repository's own `AGENTS.md`
   evolution (from heavy stacked rules back to a lean workflow) as a free
   real-world reference on Spine accretion and priesthood risk before writing
   code.

---

## 4. Make AI Earn Its Place: A/B Field Test & Kill Rule

Measure Quiet Steward honestly against the simplest human baseline: **a plain
pinned chat message + named backup**.

- **Protocol:** Run **2 cycles** using the plain pinned chat baseline, followed
  by **2 cycles** using Quiet Steward (or reverse order if the circle prefers).
- **Metrics agreed with the circle upfront:**
  1. Total coordination minutes self-reported across steward, backup, and
     scribe (including proofreading and post-event reconciliation).
  2. Unfilled critical roles at T-48h and missed handoffs.
  3. Post-event reconciliation lag.
  4. **Kill signals:** any *"please stop, this feels noisy/presumptuous"*
     feedback, or stewards privately declining to use it again.
- **Continuation Rule:** Continue and expand (e.g., adding 2-person *kas*
  tracking or mapping into reusable Elzoo Pieces) **only if** Quiet Steward
  delivers at least **25% less coordination effort** with no rise in missed
  handoffs *and* stewards privately ask to keep using it. **If the pinned chat
  message performs just as well, keep the pinned chat message.**
