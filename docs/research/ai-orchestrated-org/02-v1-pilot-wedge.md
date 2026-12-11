# v1 Pilot Wedge: Quiet Steward for One Recurring Handoff

Status: **Build-Ready Stage 1 Pilot Specification (v0.4 — Hardened against
Reviews 03–05 and Round 1 Engineering Audits
[`reviews/06-external-plan-audit-r1a.md`](reviews/06-external-plan-audit-r1a.md) &
[`reviews/06-external-plan-audit-r1b.md`](reviews/06-external-plan-audit-r1b.md),
and aligned with [`09-master-implementation-plan.md`](09-master-implementation-plan.md)
v0.2, 2026-12-11).** This document is the **single authoritative scope
specification** for the v1 Pilot (all other docs in this folder defer to this
file for v1 scope). During Cohort A's ~60-day zero-software plain-chat Baseline
Cycles 1–2 (§6), Milestone 1 lands **only** Elzoo Pieces with a direct Stage 1
caller while keeping 100% of Phase 2+ scope strictly frozen behind §6 (see
[`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) v0.7 and
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.2).

---

## 1. Why Start With One Small Handoff (Strict Subset of Preset A)

Across six rounds of independent cold-read reviews (`Reviews 01–06`), every
reviewer converged on the same discipline: **freeze speculative design on paper
and test one real recurring handoff with consenting humans first.**

- **Strict subset of Preset A:** This pilot tests *only* one logistical handoff
  (e.g., **sound setup & pack-down** for a monthly volunteer gathering) without
  cash, enterprise frameworks, or multi-agent routing—so it never overclaims to
  validate all of Preset A.
- **Bounded stakes & fast feedback:** Zero employment leverage, zero cash
  liability, and a complete feedback cycle every 30 days.
- **Honest falsifiability:** Tests whether Quiet Steward beats a plain pinned
  chat message carrying the **exact same social protocol, reach, return route,
  and neutral measurement sheet** (§6).

---

## 2. Locked Channel Choice Gate & Tool-Less AI Boundary

**Pre-Cycle-1 Non-Confounding Gate:** Do **not** migrate Cohort A onto a new
app or switch channels mid-experiment. Before Baseline Cycle 1 begins in `M0`,
Cohort A locks **exactly one already-provisioned incumbent channel (`Path T` or
`Path W`)** across all four cycles (`2 Baseline + 2 Quiet Steward`, with all
Quiet Steward automation OFF during Baseline) and matches the eligible roster,
reach, and return route across both arms:

| Locked Channel Option | End-to-End Invitation & Return Path (Matched Across Baseline & Treatment) | Explicit Unvalidated Limits |
| --- | --- | --- |
| **Path T — Telegram-Native Circle** *(Cohort A Eligible)* | Privacy-mode bot in the circle's existing group (Baseline: human posts pinned 1-page announcement in-group; Treatment: bot posts `T-7d`, `T-48h`, `T-24h` prompts in-group). **Return path:** Direct reply to the prompt message (or explicit `@bot` / DM), or Scribe-witnessed confirmation (§3). | Does **not** validate WhatsApp template billing, 24h windows, or zero-app elder WhatsApp friction. |
| **Path W — WhatsApp-Native Circle** *(Cohort A Eligible)* | Official Meta WhatsApp Business Cloud API (**1-to-1 DMs only** to individually opted-in stewards using pre-approved fixed Utility templates outside the 24h window—unofficial scrapers strictly banned) paired with an authorized **Human Relay** forwarding the 1-page card into the existing group. **Baseline matching rule:** Baseline Cycles 1–2 use the same Human Relay forwarding the 1-page human announcement card to the group + direct 1-to-1 DM or Scribe-witnessed return path to the Scribe, so reach and return paths match Treatment Cycles 3–4. | Requires verified umbrella legal entity lead time; treats error `131049` / Marketing recategorization as non-delivery evidence; Relay minutes MUST be counted in §6 across both arms. |

*(**Parallel Owned Sovereign PWA Track [`Path O`, Milestone 2.5]:** Built in
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) §6 via a
consumer-owned signed Door [`Doors.OwnedPwa`] using revocable multi-device
WebCrypto `ECDSA P-256`/`Ed25519` keys, zero-PII VAPID wakeups, and `"LAST
SYNCHRONIZED: Rev M.S"` offline Service-Worker cards. To prevent timeline
inversion and app-migration confounding, `Path O` is **excluded** from Cohort
A's immediate `M0` channel lock; a separate future `Cohort B` may run a 2+2
`Path O` trial only after `M2.5` ships and the circle completes at least one
human-only announcement cycle on `Path O`.)*

### Tool-Less Model Boundary & Prompt Ownership
- **Tool-less, reference-only intake model:** The Stage 1 AI model holds **zero
  mutating tools** and reads staged chat/STT text exclusively by ephemeral
  `text_ref` Need (`PR 1B`, so zero raw chat or transcript bytes ever enter
  durable `EffectIntent` arguments). Deterministic consumer code writes
  commitments **only** after an explicit authenticated or witnessed human
  confirmation event (§3).
- **Named outbound owner:** Every outbound prompt/template names its
  responsible human **Scribe / Circle Steward** owner (never unattributed AI
  public voice).

---

## 3. Identity, Shared Phones, Witnessed Read-Back & Truthful Provenance

Stage 1 enforces **two distinct, truthful confirmation paths**:

1. **Direct Enrolled Reply:**
   - Binds `{enrolled_member_id, auth_epoch, handoff_id, material_rev,
     state_seq, ask_id, exact_slots_shown_sha256}`.
   - The confirming tap (`1 to confirm`) commits a **`human-entered`** decision
     event while preserving field-level `ai-extracted-human-confirmed`
     provenance separately in `B-ledger`.
   - Members flagged `needs_spoken_readback` or `shared_device_only` are
     refused on direct self-tap and routed through Witnessed Scribe
     Confirmation (item 2).
2. **Shared Family Phone / Non-App Elder / Spoken Confirmation:**
   - An enrolled, distinct **Scribe** (`scribe_id != member_id`) reads the exact
     discrete slots aloud *(spoken audio or live read-aloud—never forcing
     non-reading elders onto text-only buttons)*.
   - **Correction branch (`2 to fix`):** Loops once for a fresh short voice
     note / re-extraction, or lets the Scribe enter corrected slots manually and
     read them back aloud before confirming.
   - **Truthful attribution & visible receipt:** Records **`witnessed_by:
     scribe_id, attested_for: member_id`** and posts a visible witnessed receipt
     to the circle channel (preventing silent Scribe spoofing).
3. **Out-of-Band Handle Re-Binding (Against Prepaid SIM Recycling):**
   - Changed or uncertain phone handles require **guided 2-step server-verified
     out-of-band re-binding** (monthly in-person circle roll-call or maintainer
     voice/in-person check notifying the second maintainer—never single-click,
     never in-band same-number checks, and never inactivity auto-revocation that
     drops quiet elders).

---

## 4. Dual-Counter (`Rev M.S`) Claim State Machine & Offline Candlelight Card

Every handoff carries two monotonic counters—**`material_rev` (`M >= 1`)** and
**`state_seq` (`S >= 0`)**—printed together on every card as **`Rev M.S`**
(serialized in PostgreSQL via `SELECT ... FOR UPDATE` + transactional inbound
dedup and outbox; full transition table in
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) §4 `PR 1D`):

- **Material fields (deterministic, increment `M + 1`):** `{event_start_ms,
  time_window_code, venue_id, gear_spec_code}` *(distinguishing **gear
  requirement** `gear_spec_code` from post-event **gear pickup location**
  `gear_pickup_code`)*. Non-material roster changes (`Claim`, `Withdraw`,
  `PromoteBackup`, `CutoffTick`) keep `M` unchanged and increment **`S + 1`**,
  immediately superseding any earlier printed `Rev M.(S-1)` card without
  voiding `Backup` availability for `material_rev = M`.
- **Explicit Backup recruitment:** Both `Steward` (*Amanah*) and `Backup`
  (*Cadangan*, distinct member) must explicitly accept for `material_rev = M`;
  silence never assigns anyone.

### Exact Lifecycle, Quorum Delivery & Failure Transitions
1. **`T-7d` Invitational Prompt & Per-Recipient Sufficient-Delivery Quorum:**
   - Records per-recipient delivery state (`queued | sent | delivered |
     failed_131049 | failed_permanent | unknown`).
   - **Sufficient-delivery quorum:** On `Path T`, group prompt `200 OK`
     `message_id` recorded; on `Path W`, `'delivered'` status for $\ge \lceil
     0.5 \times |\text{opted-in stewards}| \rceil$ (min 1, treating `131049` as
     non-delivery) **plus** confirmed Human Relay group-forward receipt.
   - **Undelivered invite guard:** If `sufficient_delivery == false` when
     `T-48h` arrives, `CutoffTick` **keeps phase `Invited` and alerts
     Maintainers + Scribe via a free out-of-band route** rather than silently
     scaling down! Late delivery receipts arriving after an already-decided
     cutoff log idempotently without silently flipping state.
2. **Material Shift Before `T-48h`:** Increments `M + 1` (`S + 1`), resets
   `sufficient_delivery = false`, clears prior claims/backups, and re-prompts
   for `Rev (M+1).S`.
3. **`T-48h` Hard Guilt-Free Scale-Down Cutoff** *(enforced both by
   `{:queue, 4}` `SchedulerDriver` ticks with 72h availability gap AND by
   direct host-clock comparison `now_ms >= cutoff_at_ms` on every command)*:
   - If unclaimed at `T-48h` with `sufficient_delivery == true`, transitions to
     `ScaledDown(UnclaimedAtCutoff)` (`system-recorded` provenance)—**never**
     auto-promoting `Backup`.
4. **Late Withdrawal (`T-30h`), Late Volunteer (`T-40h`), or Material Shift Inside `T-48h`:**
   - Transitions deterministically to `ScaledDown` (`Rev M.(S+1)` or
     `Rev (M+1).(S+1)`), publishing a `ScaledDown` card and alerting the Scribe.
   - Re-entering `Claimed` after cutoff (`ClaimSteward` or
     `PromoteBackupPostWithdrawal`) is refused unless a named Steward/Scribe
     explicitly commits `offline_notice_committed = true` to notify offline
     card holders!
5. **Event-Night No-Show (`ReportEventNightNoShow`):** Promotes confirmed
   `Backup` into `BackupActive` (`Rev M.(S+1)`); if no `Backup` holds `M`,
   transitions to `ScaledDown(EventNightUnfilled)` and alerts Scribe fallback.
6. **Contact-Free, Edition-Stamped 1-Page Candlelight Card (`SVG + PNG`):**
   - Rendered from one shared `CardLayout` (`renderer_version: 1`) provisionally
     at claim confirmation, refreshed at `T-24h`, and updated conditionally
     (`WHERE material_rev = M AND state_seq = S` so slow renders never clobber
     newer state).
   - Prints `{circle_label, event_local_datetime, timezone, venue_label,
     "Rev M.S", generated_at_iso, short_lookup_code, steward_call_sign,
     backup_call_sign, gear_spec_code, gear_pickup_code, scribe_call_sign}`
     (sanitized against phone-digit runs, `@` handles, URLs, and markup) +
     *"VALID FOR REV M.S ONLY — Zero phone numbers printed; check group chat or
     named Scribe before moving gear."*
   - **Pre-dispatch spend-cap resilience:** Pre-dispatch SQL currency
     reservations cover **STT + LLM + paid templates**; cap exhaustion pauses
     billable dispatches only while keeping `T-48h` cutoffs, `/receipt`,
     `Rev M.S` card reads, free Maintainer alerts, and Cycle-1 paper fallback
     operational.
7. **Post-Event Reconciliation & Aggregate Friction Digest:**
   - Human-confirmed update sets `gear_pickup_code` for next cycle.
   - Reports **aggregate cycle counts only**—zero cross-cycle per-person
     reliability queries exist in SQL, API, or UI.

---

## 5. Privacy, Crash-Safe Audio Purge, Level 0 Governance & Pre-Launch Gates

### Exact Data & Storage Boundaries
- **Write-Ahead 24h Max Audio & Draft Purge:** Before `ObjectStore.put`, the
  host inserts a staging row (`expires_at_ms <= received_at_ms + 86_400_000`)
  with a per-intake random encryption key. All reads enforce `expires_at_ms >
  now_ms` immediately. On STT finish/error, confirm, `2 to fix`, withdrawal, or
  expiry, the host wipes key/text columns first (`state = 'purging_audio'`),
  deletes the `ObjectStore` blob second, and deletes the content-free cleanup
  row only after physical deletion is `committed`/`absent` (backed by a 1-day
  bucket lifecycle rule + minute prefix sweep).
- **Vaulted Identifiers & Zero Free-Form Text in Permanent Streams:** Both
  `call_sign` and `handle` are vaulted in tenant-floored
  `state/retention-erasure` (`circle:<circle_id>:member:<member_id>`), and zero
  chat/transcript bytes enter `delivery/room`, `state/conversation`,
  `durable-mailbox`, or `delivery/effect-intent`.
- **Exact Level 0 Governance Surface Included in v1:**
  1. **Power Map Card** (disclosing **Tenant Maintainers [2 distinct humans],
     Platform SaaS Operator [DB table-owner], Model Vendor, Speech Vendor**,
     and **Channel Platform + Umbrella Legal Entity** [`Path T`/`Path W`] or
     **Owned Channel Host + Push-Wake Relays [FCM/APNs endpoint/timing
     metadata, zero-PII payload]** [`Path O`], plus vendor retention policies).
  2. **Receipt Check (`/receipt`)** (reconstructs and verifies canonical JCS
     `receipt_sha256`, authorized slots, field provenance, and direct/witnessed
     attribution for `Rev M.S`).
  3. **Individual Private `STOP` / Opt-Out** (revokes member `auth_epoch`,
     purges drafts/subscriptions, shreds that member's circle-scoped vault
     subject without affecting other circles, and notifies neutral collector +
     Data Controller).
  4. **Non-Blocking `disputed` Tag** (sets `disputed = true` and privately
     alerts the neutral steward pair for *Tabayyun* without halting `T-48h`
     cutoff or `T-24h` card export).

### Six Server-Enforced Pre-Launch Conditions (`/activate` Gate)
1. **Circle Consent + Locked Incumbent Channel (§2):** Explicit consent of one
   real circle + locked `Path T` or `Path W` (`channel_path` immutable after
   activation). *(Never name or imply affiliation with a real local chapter in
   public docs without explicit consent; literature-inspired simulations such as
   [`simulations/01-maiyah-sinau-bareng.md`](simulations/01-maiyah-sinau-bareng.md)
   must carry an explicit fictionalized-composite non-affiliation disclaimer,
   and public PRs use synthetic fixtures only while real consent/opt-in records
   stay off-repo with the Data Controller.)*
2. **Individual Per-Member Opt-In & Named Data Controller:** Explicit opt-in
   per participating member + one named human Data Controller (flagging UU PDP
   review for minors, cross-border vendors, and PSE registration).
3. **Two Distinct Maintainers, Independent Neutral Collector, Full Power Map & Pre-Dispatch Spend Cap:**
   `maintainer_1 != maintainer_2`, `neutral_collector != builder` (same member
   namespace), 6-layer Power Map, and `monthly_budget_cap_minor` covering **STT
   + LLM + paid templates**.
4. **Restartable `active → closing → closed` Clean-Exit Procedure:** Fences new
   work, exports Scribe plain-text summary before shredding, drains Oban &
   scheduler items, purges staging + `ObjectStore` + `state/artifact` cards,
   destroys circle HMAC/device/push records, shreds all circle vault subjects,
   purges closed operational rows via narrow `SECURITY DEFINER` routine, and
   issues an honest Exit Receipt disclosing backup/KEK, offline-device,
   forwarded-PNG, and external-vendor residuals.
5. **Four Mandatory Rehearsals Recorded on the Locked Channel:** (1) Outage +
   post-print `T-30h` withdrawal (`Rev 1.2 -> Rev 1.3`) & replacement with
   offline notice, (2) `T-7d` → claim → `T-24h` round-trip + undelivered/`131049`
   → free Maintainer alert, (3) conflicting gear-pickup update, and (4) elder
   misheard voice note → `2 to fix` → Scribe spoken read-aloud (`witnessed_by`
   / `attested_for`) + immediate audio deletion.
6. **Recorded Pre-Wedge Complexity Check:** Acknowledged review of `AGENTS.md`
   simplification history against rule/priesthood accretion.

---

## 6. Un-Gameable A/B Field Protocol & Pre-Registered Continuation Formula

- **Same Protocol, Same Channel, Same Measurement Instrument:** Run **2
  Baseline cycles** (all automation OFF) and **2 Quiet Steward cycles** on
  Cohort A's single locked incumbent channel (`Path T` or `Path W`) using the
  **exact same `T-48h` cutoff, Backup rule, paper fallback, reach/return paths,
  and unified Neutral-Collector Cycle Sheet** across all 4 cycles.
- **Off-System Vote Confidentiality During Cycles 1–4:** The independent
  **neutral collector** (`!= builder`) collects private steward `"continue /
  please stop"` responses after every cycle and **holds individual votes
  off-system until Cycle 4 closes** (so neither builder nor co-maintainers can
  infer individual votes in a 1–2 steward circle mid-trial). Four cycles
  support a **directional local keep-or-drop decision** only (not general
  product efficacy).
- **Pre-Registered 4-Part Continuation Formula (Unlocks Milestone 5 `Phase 2+`):**
  - For each cycle $c \in \{1..4\}$, record `total_coord_min` $= \text{steward}
    + \text{backup} + \text{scribe} + \text{relay} + \text{maintainer}$,
    `intended_handoffs`, `completed_handoffs`, `voluntary_scale_downs`
    (pre-`T-7d` circle choice), `involuntary_scale_downs` (`unclaimed_at_cutoff
    | late_withdrawal | late_material_shift | event_night_unfilled`),
    `missed_handoffs`, `llm_call_count`, `collector_responses_complete`,
    `resolved_stops`, and `unresolved_stops`.
  - **Indeterminate Guard:** If any cycle has `report_complete == false`,
    `collector_responses_complete == false`, or $\sum_{B} \text{total\_coord\_min}
    = 0$, the verdict is **`:indeterminate` (`M5` stays FROZEN)**.
  - **`M5` Unlocks (`:pass`) IFF All Four Hold:**
    1. $\sum_{T} \text{total\_coord\_min} \le 0.75 \times \sum_{B} \text{total\_coord\_min}$,
    2. $\sum_{T} \text{missed\_handoffs} \le \sum_{B} \text{missed\_handoffs}$
       **AND** $\sum_{T} \text{involuntary\_scale\_downs} \le \sum_{B}
       \text{involuntary\_scale\_downs}$,
    3. Sealed post-Cycle-4 neutral-collector tally shows **steward majority
       privately requesting continuation**, **and**
    4. **`unresolved_stops == 0`** across Treatment cycles.

  **If the pinned chat message performs just as well, keep the pinned chat
  message and execute `CleanExit` (§5).**
