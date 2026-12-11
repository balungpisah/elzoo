# v1 Pilot Wedge: Quiet Steward for One Recurring Handoff

Status: **Build-Ready Stage 1 Pilot Specification (v0.5 — Specified against
Reviews 03–05, Round 1 Audits
[`reviews/06-external-plan-audit-r1a.md`](reviews/06-external-plan-audit-r1a.md) &
[`reviews/06-external-plan-audit-r1b.md`](reviews/06-external-plan-audit-r1b.md)
at `81e048b`, and Round 2 Audits
[`reviews/07-external-plan-audit-r2a.md`](reviews/07-external-plan-audit-r2a.md) &
[`reviews/07-external-plan-audit-r2b.md`](reviews/07-external-plan-audit-r2b.md)
at `7b6b08d`, aligned with
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.3,
2026-12-11).** This document is the **single authoritative scope specification**
for the v1 Pilot (pre-code specification; execution evidence is produced in
Milestones 1–4).

---

## 1. Why Start With One Small Handoff (Strict Subset of Preset A)

- **Strict subset of Preset A:** Tests *only* one logistical handoff (e.g.,
  **sound setup & pack-down** for a monthly volunteer gathering) without cash,
  enterprise frameworks, or multi-agent routing.
- **Bounded stakes & fast feedback:** Zero employment leverage, zero cash
  liability, and a complete feedback cycle every 30 days.
- **Honest falsifiability:** Tests whether Quiet Steward beats a plain pinned
  chat message carrying the **exact same social protocol, fixed roster, outbound
  reach, return route, and unified neutral measurement sheet** (§6).

---

## 2. Pre-Cycle-1 Readiness, Locked Channel Gate & Tool-Less Boundary

**Pre-Cycle-1 (`M0`) Off-System Gate:** Before Baseline Cycle 1 `T-7d` begins,
Cohort A records **off-system** with the Data Controller: (1) explicit Circle
Consent + individual opt-in of the **fixed eligible steward roster**, (2) named
human Data Controller, (3) independent Neutral Collector (`!= builder`), (4)
**one already-provisioned locked incumbent channel (`Path T` or `Path W`)**
(`1 Circle == 1 Space == 1 Dedicated Door`), (5) matched outbound & return
routes across both arms, and (6) the 4 scheduled monthly cycle dates + signed
pre-registered §6 formula:

| Locked Channel Option | End-to-End Invitation & Return Path (Matched Across Baseline & Treatment) | Explicit Unvalidated Limits |
| --- | --- | --- |
| **Path T — Telegram-Native Circle** *(Cohort A Eligible)* | Privacy-mode bot in the circle's existing group (Baseline: Scribe posts pinned 1-page announcement in-group; Treatment: bot posts `T-7d`, `T-48h`, `T-24h` prompts in-group). **Return path:** Direct reply to the prompt message (or explicit `@bot` / DM), or Scribe-witnessed confirmation (§3). | Does **not** validate WhatsApp template billing, 24h windows, or zero-app elder WhatsApp friction. |
| **Path W — WhatsApp-Native Circle** *(Cohort A Eligible)* | Official Meta WhatsApp Business Cloud API (**1-to-1 DMs** to the fixed opted-in steward roster using pre-approved fixed Utility templates outside the 24h window—unofficial scrapers strictly banned) paired with an authorized **Human Relay** forwarding the 1-page card into the existing group. **Baseline matching rule:** In Baseline Cycles 1–2, the Scribe/Relay sends the **same 1-to-1 announcement DM to the exact same fixed opted-in steward roster** AND forwards the 1-page human card into the group, with direct 1-to-1 DM or Scribe-witnessed return to the Scribe—matching Treatment outbound reach, recipients, and relay work 1-for-1. | Requires verified umbrella legal entity lead time; treats error `131049` / Marketing recategorization as non-delivery evidence; Relay minutes counted in §6 across both arms. |

*(**Parallel Sovereign PWA Track [`Path O`, Milestone 2.5]:** Built in
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) §6 via
consumer `Doors.OwnedPwa` with revocable multi-device WebCrypto keys and
18-field length-framed binary signatures. Excluded from Cohort A; a future
`Cohort B` has its own `/activate` and `card_display_ack` quorum rules after 1
human-only announcement cycle on `Path O`.)*

### Tool-Less, Keyed-HMAC Reference-Only Model Boundary
- The Stage 1 AI model holds **zero mutating tools** (`tools: []`) and uses
  `integration/ai-text`'s enforced `reference_only: true` binding (`PR 1B`),
  resolving staged text via keyed `HMAC-SHA-256(per_intake_text_key, raw_bytes)`
  so **zero raw chat/transcript bytes and zero dictionary-guessable plain
  SHA-256 digests** persist in durable `EffectIntent` records.
- Every outbound prompt/template names its responsible human **Scribe** owner.

---

## 3. Identity, Shared Phones, Witnessed Read-Back & Truthful Provenance

Enforced across **all** channels (`Path T`, `Path W`, and `Path O`) at the
shared host/Cure boundary (`PR 1C` `Elzoo.ProvenanceGate`):

1. **Direct Enrolled Reply (`DirectConfirm`):**
   - Refused (`WitnessRequired`) whenever target member has
     `needs_spoken_readback` or `shared_device_only`!
   - Otherwise binds `{enrolled_member_id, auth_epoch, handoff_id,
     material_rev, ask_id, shown_slots_sha256}` and records a `human-entered`
     decision event while preserving per-slot provenance (`ai-extracted-human-confirmed`
     for unchanged AI slots; `human-entered` for manually edited slots).
2. **Shared Family Phone / Non-App Elder / Spoken Confirmation (`WitnessedConfirm`):**
   - Requires a currently active, distinct **Scribe** (`is_scribe == true`,
     `scribe_id != member_id`) reading the exact discrete slots aloud.
   - **Correction branch (`2 to fix`):** Loops once for a fresh voice note or
     lets the Scribe manually edit slots (preserving `human-entered` provenance
     on edited fields while keeping `ai-extracted-human-confirmed` on unedited
     AI fields) and read them back aloud.
   - Records **`witnessed_by: scribe_id, attested_for: member_id`** and posts a
     visible witnessed attribution notice to the circle channel.
3. **Guided 2-Step Out-of-Band Handle Re-Binding:**
   - Requires fresh human step-up verification (`WebAuthn` user-verified passkey
     or TOTP/password re-entry) and notifies the second maintainer—never
     single-click, never in-band same-number checks, and never elder-dropping
     inactivity auto-revocation.

---

## 4. Three-Counter (`Edition M.C`) Lifecycle, Once-Only Cutoff & Candlelight Card

Every handoff tracks three distinct monotonic counters
([`09-master-implementation-plan.md`](09-master-implementation-plan.md) §§2 & 4 `PR 1D`):
- **`material_rev` (`M >= 1`):** Increments **only** on `MaterialShift`
  (`{event_start_ms, time_window_code, venue_id, gear_spec_code}`, distinct from
  post-event `gear_pickup_code`).
- **`card_rev` (`C >= 1` once invited):** Increments (`C + 1`) **if and only if**
  visible card content changes (`PublishCard` emitted), printed as **`Edition
  M.C`**. Background delivery receipts (`RecordDeliveryQuorum`), already-claimed
  cutoffs, and `RaiseDispute` keep `C` unchanged—never invalidating printed
  cards or pending `1. Confirm` taps!
- **`event_seq` (`E >= 1`):** Append-only `B-ledger` event counter under
  `SELECT ... FOR UPDATE`.

### Exact Lifecycle & Failure Rules
1. **`T-7d` Invite (`Edition 1.1`) & Once-Only `T-48h` Cutoff Settlement:**
   - Per-recipient delivery receipts bind `(handoff_id, M, invite_msg_id,
     recipient_member_id, provider_msg_id)` (treating `read` without prior
     `delivered` as delivered, `131049` as non-delivery, and duplicates as
     no-ops).
   - **`T-48h` Cutoff (`cutoff_decision` settled at most once per `M`):** Settled
     by `SchedulerDriver` (`{:queue, 4}`, 72h gap & 72h `occurrence_ttl_ms`), by
     an independent 60s SQL due-cutoff scanner, or immediately before any member
     command arriving at `now_ms >= cutoff_at_ms`:
     - If `Claimed` → `CutoffClaimed` (`C` unchanged).
     - If `Invited` & `sufficient_delivery == true` → `ScaledDown(UnclaimedAtCutoff)`
       (`Edition 1.(C+1)`).
     - If `Invited` & `sufficient_delivery == false` → stays `Invited`
       (`CutoffUndeliveredAlerted`) and sends a **free out-of-band Maintainer
       alert**; late receipts arriving after cutoff log as audit rows without
       flipping `cutoff_decision`. If still unclaimed at **`T-24h`**
       (`T24FinalizeTick`), exits deterministically to
       **`ScaledDown(UndeliveredAtCutoff)`** (`Edition 1.(C+1)`), counted as an
       **involuntary scale-down** in §6!
2. **Post-Cutoff Withdrawal (`T-30h`), Late Volunteer (`T-40h`), or Inside-`T-48h` Shift:**
   - Enters `ScaledDown` (`Edition M.(C+1)`). Re-entering `Claimed` via a late
     volunteer (`ClaimSteward`) or **`PromoteBackupToSteward`** requires **fresh
     direct or witnessed assent of the incoming Steward/Backup** (`Silence never
     assigns anyone!`) **PLUS** a named `offline_notice_member_id` committing to
     notify offline card holders!
3. **Event-Night 1st & 2nd No-Show / Active-Backup Withdrawal:**
   - During `event_window_open`, `ReportStewardNoShow` moves an already-attested
     `Backup` into `BackupActive` (`Edition M.(C+1)`) or `ScaledDown(EventNightUnfilled)`
     if no Backup exists. If the activated Backup subsequently withdraws or
     no-shows (`WithdrawSteward` from `BackupActive` or `ReportActiveBackupNoShow`),
     transitions cleanly to `ScaledDown(EventNightUnfilled)` (`Edition M.(C+1)`).
4. **Contact-Free `Edition M.C` Candlelight Card (`SVG + PNG`):**
   - Shared `CardLayout` renders escaped `SVG`, print view, and `PNG` for every
     `C + 1` commit (`Edition M.C`, `generated_at_iso`, sanitized call-signs &
     labels, and action-time validity rule: *"VALID FOR EDITION M.C ONLY — Zero
     phone numbers printed; verify in group or with named Scribe before moving
     gear"*).

---

## 5. Split Audio/Text Purge, 5-Step `STOP`, Dual-Maintainer Exit & Gates

- **Split Audio vs. Text/Slots 24h Staging Lifecycle:**
  1. Audio key & `ObjectStore` blob (`intake/`, bucket versioning OFF) are
     destroyed **immediately** upon STT completion (after committing encrypted
     `'text_ready'` transcript via `ai-audio`'s volatile `Sink`) or STT error.
  2. Encrypted `'text_ready'` transcript is destroyed as soon as `SlotExtractor`
     writes `'slots_ready'` discrete slots.
  3. `'slots_ready'` draft + `text_key` are destroyed on `1. Confirm`, new-audio
     `2. Fix`, withdrawal, supersession, `STOP`, or `expires_at_ms` (`<= 24h`
     from initial intake, preserved across retries), retaining a content-free
     upload tombstone through the 5-minute late-PUT window. *(Honest limit:
     `expires_at_ms` enforces instant 24h read revocation on the live path +
     observed object deletion; PostgreSQL MVCC dead tuples persist until
     `VACUUM` and encrypted DB backups until backup retention expires.)*
- **Level 0 Governance Commands:**
  1. **Power Map Card** (6 layers + vendor retention policies).
  2. **Reproducible Receipt (`/receipt`)** (returns `receipt_sha256` **and** the
     full 18-key RFC 8785 JCS preimage JSON for independent verification,
     scoped to one `handoff_id`).
  3. **Five-Step Durable Individual `STOP`:** (a) Sets `consent_status =
     'withdrawn'` + `auth_epoch + 1`; (b) withdraws active `Steward`/`Backup`
     holdings; (c) publishes replacement `Edition M.(C+1)` card and calls
     **`Elzoo.Artifact.delete_all/3`** on all `card_manifests` printing the
     member's call-sign; (d) deletes `handle_lookup_hmac` & device/push rows;
     (e) erases `circle:<circle_id>:member:<member_id>` in
     `state/retention-erasure` (`resolved` only once all 5 steps complete with
     zero post-`STOP` sends).
  4. **Non-Blocking `disputed` Tag** (projected strictly from `B-ledger`
     `epistemic_state == 'disputed'`).
- **Six Server-Enforced `/activate` Gates (After `M0` Baseline Cycles 1–2):**
  (1) Off-system `M0` Circle Consent + immutable `channel_path` (`telegram` or
  `whatsapp`); (2) Named Data Controller + active individual opt-ins; (3) Two
  distinct active maintainers + independent Neutral Collector + 6-layer Power
  Map + logical-op currency budget cap (`STT + LLM + templates`, bounded by
  container duration / `<= 256 KiB` VBR bitrate floor); (4) Dual-maintainer /
  24h-hold restartable `CleanExit` (`active -> closing_hold -> closing ->
  closed`, walking all `card_manifests` via `Elzoo.Artifact.delete_all/3` +
  paged `sweep_unrecorded/4` and restricted `SECURITY DEFINER` row purge); (5)
  Four synthetic rehearsals passed on the locked channel (`Edition 1.1 -> 1.2
  -> 1.3 -> 1.4 -> 1.5` post-print withdrawal/promotion trace); (6) Pre-wedge
  `AGENTS.md` complexity review ack. *(Late-software rule: if not green before
  scheduled Cycle 3 `T-7d`, defer Treatment start to the next clean `T-7d`.)*

---

## 6. Pre-Registered, Denominator-Normalized A/B Protocol & Continuation Formula

- **Identical Instrument & Off-System Vote Privacy:** 2 Baseline + 2 Quiet
  Steward cycles on Cohort A's locked incumbent channel (`Path T` or `Path W`),
  logged on the unified **Neutral-Collector Cycle Sheet**. Individual votes stay
  off-system with the Neutral Collector until Cycle 4 closes. Four cycles
  support a **directional local keep-or-drop decision** only.
- **Mutually Exclusive Per-Handoff Outcomes:**
  - `voluntary_cancelled`: Circle decided **before `T-7d`** not to hold a sound
    handoff that month (excluded from `evaluable_handoffs`).
  - `evaluable_handoffs` ($= \text{completed} + \text{involuntary\_scale\_downs}
    + \text{missed\_handoffs}$): Every handoff opened at `T-7d`:
    - `completed`: Steward or Event-Night Backup delivered setup & pack-down.
    - `involuntary_scale_downs`: Fell back due to `unclaimed_at_cutoff |
      undelivered_at_cutoff | late_withdrawal | late_material_shift |
      event_night_unfilled`.
    - `missed_handoffs`: Remained `Claimed` or `BackupActive` into Event Night,
      yet neither Steward nor Backup delivered setup & pack-down.
- **Labor Accounting:** Recurring `total_coord_min` $= \text{steward} +
  \text{backup} + \text{scribe} + \text{relay} + \text{maintainer}$ per cycle;
  one-time onboarding/rehearsal labor is logged separately in
  `one_time_setup_min` and reported transparently alongside recurring minutes.
- **Hard Evaluable-Exposure & Indeterminate Guard:** Let $E_B = \sum_{B}
  \text{evaluable\_handoffs}$ and $E_T = \sum_{T} \text{evaluable\_handoffs}$.
  If any of the 4 cycles has `report_complete == false`,
  `collector_responses_received < active_cycle_stewards` (abstentions are
  counted explicitly inside the denominator `active_treatment_stewards`; missing
  responses are incomplete), **$E_B < 2$, $E_T < 2$, or $\sum_B
  \text{total\_coord\_min} = 0$**, the verdict is **`:indeterminate` (`M5` stays
  FROZEN)**.
- **`M5` Unlocks (`:pass`) IFF All Four Hold:**
  1. $\dfrac{\sum_T \text{total\_coord\_min}}{E_T} \le 0.75 \times
     \dfrac{\sum_B \text{total\_coord\_min}}{E_B}$,
  2. $\dfrac{\sum_T \text{missed\_handoffs}}{E_T} \le \dfrac{\sum_B
     \text{missed\_handoffs}}{E_B}$ **AND** $\dfrac{\sum_T
     \text{involuntary\_scale\_downs}}{E_T} \le \dfrac{\sum_B
     \text{involuntary\_scale\_downs}}{E_B}$,
  3. $\text{continue\_yes\_votes} > 0.5 \times \text{active\_treatment\_stewards}$
     (sealed post-Cycle-4 neutral-collector tally, abstentions in denominator),
     **and**
  4. **`unresolved_stops == 0` across all 4 cycles (Baseline and Treatment).**

  **If the pinned chat message performs just as well, keep the pinned chat
  message and execute `CleanExit` (§5).**
