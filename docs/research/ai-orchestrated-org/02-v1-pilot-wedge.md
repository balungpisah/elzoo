# v1 Pilot Wedge: Quiet Steward for One Recurring Handoff

Status: **Build-Ready Stage 1 Pilot Specification (v0.2 — Hardened against
Reviews 03, 04, and 05A/05B/05C, 2026-12-11).** This document is the **single
authoritative scope specification** for the v1 Pilot (all other docs in this
folder defer to this file for v1 scope). Implementation lives in a thin Stage 1
consumer assembly over **existing Elzoo Pieces kept intact** (see
[`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) §3–§4).

---

## 1. Why Start With One Small Handoff (Strict Subset of Preset A)

Across five rounds of independent cold-read reviews (`Reviews 01–05`), every
reviewer converged on the same discipline: **freeze speculative design on paper
and test one real recurring handoff with consenting humans first.**

- **Strict subset of Preset A:** This pilot tests *only* one logistical handoff
  (e.g., **sound setup & pack-down** for a monthly volunteer gathering) without
  cash, enterprise frameworks, or multi-agent routing—so it never overclaims to
  validate all of Preset A.
- **Bounded stakes & fast feedback:** Zero employment leverage, zero cash
  liability, and a complete feedback cycle every 30 days.
- **Honest falsifiability:** Tests whether Quiet Steward beats a plain pinned
  chat message carrying the **exact same social protocol** (§6).

---

## 2. Locked Channel Choice Gate & Tool-Less AI Boundary

**Pre-Cycle-1 Gate:** Do **not** migrate a circle onto an unfamiliar app.
Before Baseline Cycle 1 begins, the circle locks **exactly one** channel flow
matching what it already uses, and documents which claims that channel cannot
test:

| Locked Channel Option | End-to-End Invitation & Return Path | Explicit Unvalidated Limits |
| --- | --- | --- |
| **Path T — Telegram-Native Circle** | Privacy-mode bot in the circle's existing group. Outbound `T-7d`, `T-48h`, and `T-24h` prompts post in-group. **Return path:** Claims, corrections, and voice notes MUST be sent as **direct replies to the bot's prompt message** (or explicit `@bot` / DM), because privacy-mode bots do not see ordinary unaddressed group messages. | Does **not** validate WhatsApp template billing, 24h windows, or zero-app elder WhatsApp friction. |
| **Path W — WhatsApp-Native Circle** | Official Meta WhatsApp Business Cloud API (**1-to-1 DMs only** to individually opted-in stewards using pre-approved fixed Utility templates outside the 24h window—never free-form LLM prose outside the window; unofficial scrapers are strictly banned) paired with an authorized **Human Relay** who forwards the 1-page card into the existing group. **Return path:** Direct 1-to-1 DM reply from an opted-in member, or Scribe-witnessed spoken confirmation (§3). | Requires verified umbrella legal entity lead time; risks Utility→Marketing recategorization (error `131049`) and platform AI-assistant terms scrutiny; Relay minutes MUST be counted in §6. |

### Tool-Less Model Boundary & Prompt Ownership
- **Tool-less intake model:** The Stage 1 AI model holds **zero mutating
  tools**—it only extracts structured slots from informal chat/voice into a
  draft. Deterministic consumer code writes commitments **only** after an
  explicit authenticated or witnessed human confirmation event (§3).
- **Named outbound owner:** Every outbound prompt/template names its
  responsible human **Scribe / Circle Steward** owner (never unattributed AI
  public voice).

---

## 3. Identity, Shared Phones, Witnessed Read-Back & Truthful Provenance

Because `auth_epoch` only blocks handles the host *already knows* are stale—and
in-band phone re-verification only proves SIM possession, not which family
member is holding a shared phone—Stage 1 enforces **two distinct, truthful
confirmation paths**:

1. **Direct Enrolled Reply:**
   - Binds `{enrolled_member_id, event_id, revision, ask_id, exact_slots_shown}`.
   - The confirming tap (`1 to confirm`) is recorded as a **`human-entered`**
     event (allowing deterministic cutoff rules to consume it cleanly under
     [`01-conceptual-model.md`](01-conceptual-model.md) Working Principle 2),
     while preserving `ai-extracted` provenance separately on parsed draft
     fields.
2. **Shared Family Phone / Non-App Elder / Spoken Confirmation:**
   - An enrolled, identified **Scribe** reads the exact discrete slots aloud
     *(spoken audio or read-aloud text—never forcing non-reading elders onto
     text-only buttons)*.
   - **Correction branch (`2 to fix`):** Loops once for a fresh short voice
     note / re-extraction, or lets the Scribe enter the corrected slots
     manually and read them back aloud before tapping confirm.
   - **Truthful attribution:** The ledger records **`witnessed_by: scribe_id,
     attested_for: member_id`**—never recording the Scribe's account tap as an
     authenticated direct send from the elder!
3. **Out-of-Band Handle Re-Binding (Against Prepaid SIM Recycling):**
   - Changed or uncertain phone handles require **out-of-band verification**
     (monthly in-person circle roll-call or maintainer voice/in-person check—
     never in-band same-number verification, and never inactivity
     auto-revocation that silently drops quiet elders) before direct
     confirmation or personal receipt access.

---

## 4. Revision-Fenced Claim State Machine & Offline Candlelight Card

Every claim, backup acceptance, scheduled job, reply, and Candlelight card
carries **`{event_id, revision}`** (fencing `state/scheduler`'s at-least-once
dispatch and best-effort cancellation).

- **Material fields (deterministic):** `{date, time, venue, gear_requirement}`.
  Typo or note edits do **not** increment `revision` or void claims.
- **Explicit Backup recruitment:** Both `Steward` (*Amanah*) and `Backup`
  (*Cadangan*) must explicitly accept for the current `revision`; silence
  never assigns anyone.

### Exact Lifecycle & Failure Transitions
1. **`T-7d` Invitational Prompt:** Dispatched on the locked channel with
   `revision = 1`.
   - **Undelivered invite guard:** If `T-7d` dispatch fails (outage, paused
     template, spend cap), `T-48h` **alerts the named Maintainer/Scribe rather
     than silently scaling down** an event nobody was asked about!
2. **Material Shift Before `T-48h`:** Increments `revision + 1`, marks prior
   claims/backup acceptances **`:superseded`**, re-prompts explicitly for the
   new `revision`, and skips any checkpoint timestamps already in the past
   (`state/scheduler` refuses past `{:at, instant}` entries).
3. **`T-48h` Hard Guilt-Free Scale-Down Cutoff** *(scheduled with `{:queue, n}`
   catch-up so brief outages cannot silently `:skip` it)*:
   - If the open 1-of-N *amanah* is unclaimed at `T-48h`, deterministic code
     records status `scaled_down_acoustic` (`system-recorded` provenance)—
     **never** auto-routing an unclaimed open invite to shame a pre-named
     `Backup`.
4. **Late Withdrawal (`T-48h` to Event Night, e.g., `T-30h`), Late Volunteer
   (`T-40h`), or Material Shift Inside `T-48h`:**
   - **Default rule:** Pivot cleanly to the agreed **acoustic scale-down**
     UNLESS the confirmed `Backup` (or a new volunteer + named Scribe)
     explicitly accepts the new `revision` **and** a named Steward/Scribe
     actively notifies offline card holders!
5. **Event-Night No-Show:** Confirmed `Backup` for the active `revision` steps
   in; if `Backup` is also unavailable, the named Scribe triggers the offline
   acoustic fallback.
6. **Contact-Free, Revision-Stamped 1-Page Candlelight Card:**
   - Generated **provisionally at claim confirmation** (eliminating single-point
     dependence on `T-24h`!) and regenerated at **`T-24h`** and after any
     post-cutoff reconfirmation.
   - **Contact-free by default:** Prints `{event_date, venue, revision,
     generated_at}`, role + first name/call-sign (zero raw phone numbers baked
     into un-erasable forwarded PNGs!), gear location, backup call-sign, and
     the explicit validity rule: *"Valid for Rev N only — check group chat or
     named Scribe before moving gear."*
   - **Spend-cap & outage fallback:** Hitting the monthly cap pauses *new LLM
     and paid template calls only*; reading/exporting the current confirmed
     card stays available, and the Scribe maintains a **plain-chat / paper
     fallback from Cycle 1** (never directing members to last month's card!).
7. **Post-Event Reconciliation & Aggregate Friction Digest:**
   - Short human-confirmed note updates gear location for next month.
   - **Friction Digest privacy guardrail:** Reports **aggregate cycle counts
     only** (time-to-close, scale-down count, reconciliation lag)—**never**
     per-person reliability counts (*"Pak X needed backup 3 times"*).

---

## 5. Privacy, Audio TTL, Level 0 Governance & Pre-Launch Conditions

### Exact Data & Storage Boundaries (Respecting Real Elzoo Contracts)
- **Hard Audio & Draft TTL:** Raw voice blobs and unconfirmed STT transcripts
  auto-delete at **24 hours max from intake**, and **immediately** on
  confirmation, rejection, withdrawal, or failed transcription *(sole
  exception: temporary synthetic sample during pre-launch rehearsal #3)*.
- **Zero Free-Form Text in Permanent Elzoo Streams:** Because
  `delivery/room`, `state/conversation`, and `delivery/durable-mailbox` retain
  text permanently and `integration/pii-redaction` only catches up to 64 exact
  case-sensitive `known` names, Stage 1 **never writes raw chat messages or
  free-form STT transcripts into permanent Elzoo streams**—only confirmed
  structured slots with personal identifiers vaulted in
  `state/retention-erasure`. Multi-day open claims live **outside** active
  `delivery/room` Runs so the room never stalls.
- **Exact Level 0 Governance Surface Included in v1:**
  1. **Power Map Card** (disclosing **Tenant Maintainers [bus factor $\ge 2$],
     Platform SaaS Operator, Model Vendor, Speech Vendor, Channel Platform, and
     Umbrella Legal Entity** + their separate retention policies).
  2. **Receipt Check** (returns current `{event_id, revision}` confirmed slots
     & attribution).
  3. **Private Opt-Out / Stop Signal** (routes to the neutral collector / Data
     Controller).
  4. **Basic `disputed` Tag** (tags the entry `disputed` visibly and privately
     alerts the neutral steward pair for *Tabayyun* **without halting** the
     `T-48h` cutoff or `T-24h` card export).
- **Out of Scope for Pilot Phase 1:** Cash / *kas* (Phase 2+: 2-person
  confirm), gathering recordings, decline reasons, Plane 1 vaults, ZKP /
  Schrödinger escrow, Stage 2–3 networks, RAPID/DACI/MOCHA/CRIB/Consent/Lazy
  Consensus, OKRs/Kanban/Case Queues, and `RataHQ`.

### Six Mandatory Pre-Launch Conditions (Do Not Start Without All Six)
1. **Circle Consent + Locked Channel Choice (§2):** Explicit consent of one
   real circle (never name a real community in public docs without consent) and
   one locked channel path (`Path T` or `Path W`) with provisioning lead time
   completed.
2. **Individual Per-Member Opt-In & Named Data Controller:** Separate explicit
   individual opt-in from each participating member (covering channel prompts
   and speech/model-vendor processing—not merely group consensus) plus one
   named human **Data Controller** role for the unincorporated circle (flagging
   local legal review under UU PDP for minors, cross-border vendors, and
   electronic-system-operator registration where applicable).
3. **Bus Factor $\ge 2$, Full Power Map & Combined Budget Cap:** Two named
   circle maintainers, full Level 0 Power Map disclosure (§5), and a monthly
   cap covering **both LLM inference AND paid channel templates**.
4. **Written Clean-Exit Data Destruction Procedure:** Exact steps if the kill
   rule fires—shred vault keys in `state/retention-erasure`, purge audio,
   drafts, and stored card artifacts on host storage, export a plain-text
   handoff note, and explicitly disclose what cannot be recalled (already-
   forwarded chat images and third-party channel/speech vendor logs).
5. **Four Mandatory Pre-Launch Rehearsals (On the Locked Channel):**
   - **Outage + Post-Print Change:** Run off the Candlelight card *and*
     exercise a withdrawal/shift after the card was printed.
   - **Channel Round-Trip:** Test both `T-7d` invitation and `T-24h` card
     delivery + claim/correction return on the locked channel.
   - **Conflicting Update:** Two stewards report different gear locations—
     verify provenance and human resolution.
   - **Verbal Correction & Provenance Receipt:** Non-app elder corrects a
     misheard voice note via Scribe—verify spoken read-back and confirm the
     receipt truthfully shows `witnessed_by: scribe_id, attested_for: elder_id`.
6. **Zero-Cost Pre-Wedge Check:** Review this repository's `AGENTS.md`
   simplification history as a reminder against rule/priesthood accretion.

---

## 6. Un-Gameable A/B Field Protocol & Full Continuation Rule

Measure Quiet Steward honestly against a **plain pinned chat message + named
backup** using the **EXACT SAME social protocol** in both arms (`T-48h` hard
cutoff, explicit backup acceptance, and guilt-free acoustic scale-down—so the
test isolates the Quiet Steward rather than merely introducing a cutoff rule!).

- **Protocol:** Run **2 cycles** on the pinned-chat baseline (can begin
  immediately with zero software!), followed by **2 cycles** on Quiet Steward
  (or reversed if preferred). Explicitly treat 4 sequential cycles as a
  **directional local keep-or-drop decision** (small sample, cannot isolate
  seasonal variance or practice effects cleanly). Where Path W runs fixed
  templates with minimal LLM use, log actual LLM call count so *"AI earns its
  place"* vs. a plain deterministic reminder bot is transparent.
- **Metrics Agreed Upfront (Logged Per Cycle for Every Scheduled Handoff):**
  1. **Total coordination minutes:** Sum across **steward, backup, scribe,
     Human Relay (Path W), AND maintainer/operator labor** (including
     proofreading, forwarding, and reconciliation), plus explicit rule for
     missing logs (missing cycle report = incomplete, never treated as `0 min`).
  2. **Outcome breakdown (never conflated):** Count **intended handoffs**,
     **completed handoffs**, **scale-downs (acoustic)**, and **missed handoffs**
     separately—so scaling down more often can never masquerade as *"less work
     and zero misses."*
  3. **Post-event reconciliation lag.**
  4. **Neutral Stop-Signal Check:** A **neutral circle member other than the
     builder** privately asks each steward after every cycle whether they want
     to keep using it (countering *pekewuh* politeness bias).
- **Full Continuation Rule (Governs All Post-Pilot Gates in `01`, `04`, & `INS-067`):**
  Continue and unlock post-pilot Phase 2 / Elzoo Piece work **only if ALL FOUR
  hold across the four logged cycles**:
  1. At least **25% lower total coordination minutes** (including relay &
     maintainer time),
  2. **No rise in missed handoffs** *and* **no rise in involuntary
     abandonment/scale-downs**,
  3. Stewards **privately tell the neutral collector** they want to keep using
     it, **and**
  4. **Zero unresolved `"please stop"` signals.**

  **If the pinned chat message performs just as well, keep the pinned chat
  message and execute Clean Exit (§5).**
