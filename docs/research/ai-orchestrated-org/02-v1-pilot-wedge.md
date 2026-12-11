# v1 Pilot Wedge: Quiet Steward for One Recurring Handoff

Status: **Final Pre-Code Stage 1 Pilot Specification (v0.7 — Specified across
Reviews 03–05 and Plan Audits Round 1 [`81e048b`], Round 2 [`7b6b08d`], and
Round 3 [`reviews/08-external-plan-audit-r3a.md`](reviews/08-external-plan-audit-r3a.md) &
[`r3b.md`](reviews/08-external-plan-audit-r3b.md) at `c5f8617`, updated per
`INS-083` to elevate `Path O` as the primary Stage 1 locked channel and aligned
with [`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.5,
2026-12-11).** Single authoritative scope specification for the v1 Pilot
(pre-code specification; runtime evidence is produced in Milestones 1–4).

---

## 1. Why Start With One Small Handoff (Strict Subset of Preset A)

- **Strict subset of Preset A:** Tests *only* one logistical handoff (e.g.,
  **sound setup & pack-down** for a monthly volunteer gathering) without cash,
  enterprise frameworks, or multi-agent routing.
- **Bounded stakes & fast feedback:** Zero employment leverage, zero cash
  liability, and a complete feedback cycle every 30 days.
- **Honest falsifiability:** Tests whether Quiet Steward beats a plain
  human-only baseline announcement/card workflow carrying the **exact same
  social protocol, locked channel, fixed roster, outbound reach, quorum rule,
  return route, and unified neutral measurement sheet** (§6).

---

## 2. Pre-Cycle-1 (`M0`) Readiness, Locked Channel Gate & Tool-Less Boundary

**Pre-Cycle-1 (`M0`) Off-System Gate:** Before Baseline Cycle 1 `T-7d` begins,
the pilot cohort records **off-system** with the Data Controller: (1) explicit
Circle Consent + individual opt-in of the **fixed eligible steward roster**,
(2) named human Data Controller, (3) independent Neutral Collector
(`!= builder`), (4) **one locked channel — primary Stage 1 channel `Path O`
(Owned Sovereign Collective PWA, bridged via consumer `Doors.OwnedPwa`, with 1
un-scored human-only onboarding/run-in cycle on `Path O` with automation OFF
completed before Baseline Cycle 1 so PWA install & push permissions stabilize;
optional/deferred incumbent paths `Path T` or `Path W` remain available for
future cohorts electing incumbent chat)** (`1 Circle == 1 Space == 1 Dedicated
Door`), (5) matched outbound/return routes and channel delivery-quorum rule
(§4), and (6) the 4 pre-registered monthly cycle dates (`B1, B2, T1, T2`) +
signed §6 evaluation sheet:

| Locked Channel Option | End-to-End Invitation & Return Path (Matched Across Baseline & Treatment) | Explicit Unvalidated Limits |
| --- | --- | --- |
| **Path O — Owned Sovereign Collective PWA** *(Primary Stage 1 Locked Channel; consumer `Doors.OwnedPwa`)* | Dedicated circle PWA installed via Add-to-Home-Screen (`display: standalone`) with multi-device (`1..3`) revocable WebCrypto `ECDSA P-256`/`Ed25519` keys signing a **20-field length-framed binary envelope**, `userVisibleOnly` zero-PII VAPID push wakeups, native 1-tap `Confirm`/`Fix` discrete-slot cards, Scribe shared-phone witnessing UI, and atomic `Edition M.C` `CacheStorage` offline Candlelight cards. **Non-confounding run-in & Baseline matching:** Before Baseline Cycle 1 `T-7d`, the circle completes **1 un-scored human-only onboarding/run-in cycle on `Path O` (automation OFF)** so PWA installation, push permissions, and device keys stabilize; Baseline Cycles 1–2 (`B1, B2`) and Treatment Cycles 3–4 (`T1, T2`) then run **both on `Path O`** using symmetric `card_display_ack` quorum (§4) and matched discrete-slot or Scribe-witnessed return paths (Baseline uses human-posted manual cards on `Path O` with automation OFF; Treatment adds Quiet Steward scheduling, bounded voice intake, and automated Candlelight card transitions). | Requires real iOS/Android device rehearsals (standalone Web Push, battery throttling, cache eviction, and 1-min-post-sync offline withdrawal warning) before Treatment `/activate`; does **not** validate Meta Business Verification, WhatsApp template billing/24h windows, or zero-install incumbent chat adoption. |
| **Path T — Telegram-Native Circle** *(Optional / Deferred Future-Cohort Incumbent Path)* | Privacy-mode bot in the circle's existing group (Baseline: Scribe posts pinned 1-page announcement in-group; Treatment: bot posts `T-7d`, `T-48h`, `T-24h` prompts in-group). **Return path:** Direct reply to the prompt message (or explicit `@bot` / DM), or Scribe-witnessed confirmation (§3). Deferred out of Milestone 1 (`PRs 1E-3..4` deferred to Milestone 5) while `Path O` is locked. | Does **not** validate WhatsApp template billing, 24h windows, or zero-app elder WhatsApp friction. |
| **Path W — WhatsApp-Native Circle** *(Optional / Deferred Future-Cohort Incumbent Path)* | Official Meta WhatsApp Business Cloud API (**1-to-1 DMs** to the fixed opted-in steward roster using pre-approved fixed Utility templates outside the 24h window—unofficial scrapers strictly banned) paired with an authorized **Human Relay** forwarding the 1-page card into the existing group. **Baseline matching rule:** In Baseline Cycles 1–2, the Scribe/Relay sends the **same 1-to-1 announcement DM to the exact same fixed opted-in steward roster** AND forwards the 1-page human card into the group, with direct 1-to-1 DM or Scribe-witnessed return to the Scribe. Deferred out of Milestone 1 (`PRs 1E-3..4` deferred to Milestone 5) while `Path O` is locked. | Requires verified umbrella legal entity lead time; treats error `131049` / Marketing recategorization as non-delivery evidence; Relay minutes counted in §6 across both arms. |

### Tool-Less, Keyed-HMAC Reference-Only Model Boundary
- Zero mutating tools (`tools: []`), using `integration/ai-text`'s enforced
  `reference_only: true` binding (`PR 1B`) where `staged_texts` returns
  `{raw_bytes, hmac_key}` in memory so `ai-text` verifies
  `HMAC-SHA-256(hmac_key, raw_bytes)` with **zero raw user text or plain SHA-256
  digests** persisted in durable `EffectIntent` storage.
- Every outbound prompt/template names its responsible human **Scribe** owner.

---

## 3. Identity, Shared Phones, Witnessed Read-Back & Truthful Provenance

Enforced across **all** channels (`Path O`, `Path T`, `Path W`) via `PR 1C`:

1. **Direct Enrolled Reply (`DirectConfirm`):** Refused (`WitnessRequired`)
   whenever target has `needs_spoken_readback` or `shared_device_only`;
   otherwise records `DirectHeld` (`human-entered` decision) while preserving
   per-slot provenance (`ai-extracted-human-confirmed` vs. `human-entered`).
2. **Shared Family Phone / Non-App Elder (`WitnessedConfirm`):** Requires an
   active, distinct **Scribe** (`scribe_id != target_id`) reading discrete slots
   aloud (`2 to fix` loops once for fresh audio or manual Scribe slot edits
   retaining `human-entered` provenance), recording **`witnessed_by: scribe_id,
   attested_for: target_id`** (supported across initial claims **and**
   post-withdrawal Backup promotions!) with a visible channel receipt.
3. **Guided 2-Step Out-of-Band Re-Binding:** Requires fresh WebAuthn/TOTP human
   step-up verification and notifies Maintainer #2.

---

## 4. Three-Counter (`Edition M.C`) Lifecycle, Quorum Rules & Candlelight Card

- **`material_rev` (`M >= 1`):** Increments only on `MaterialShift`
  (`{event_start_ms, time_window_code, venue_id, gear_spec_code}`, separate from
  post-event `gear_pickup_code`).
- **`card_rev` (`C >= 1` once invited):** Increments (`C + 1`) **iff**
  `PublishCard` is emitted, printed as **`Edition M.C`**, and published **only**
  when `(M, C)` equals the handoff's current `(material_rev, card_rev)` (serving
  `202 Pending` + authoritative plain-text `Edition M.C` while rendering; `T-24h`
  resends immutable `Edition M.C`).
- **`event_seq` (`E >= 1`):** Append-only `B-ledger` event counter.

### Locked Channel Delivery-Quorum Rules & Lifecycle Transitions
1. **Sufficient-Delivery Quorum (Locked Before Cycle 1 and Applied Symmetrically Across Baseline & Treatment):**
   - **`Path O` *(Primary Stage 1)*:** Signed **`card_display_ack`** (strictly
     distinct from background push `delivery_fetch_ack`) from **at least half of
     the frozen opted-in steward roster, rounded up
     ($\ge \lceil 0.5 \times |\text{frozen opted-in steward roster}| \rceil$,
     minimum 1)** prior to `cutoff_at_ms` *(applied symmetrically across
     Baseline Cycles 1–2 and Treatment Cycles 3–4 after the un-scored 1-cycle
     human-only onboarding/run-in cycle completes on `Path O`)*.
   - **`Path T` *(Optional / Deferred Incumbent)*:** Accepted `T-7d` group
     prompt with `message_id` recorded prior to `cutoff_at_ms` *(in Baseline,
     Scribe's pinned group post visible in-group prior to `T-48h`, observed by
     Neutral Collector)*.
   - **`Path W` *(Optional / Deferred Incumbent)*:** `delivered` or `read`
     receipts prior to `cutoff_at_ms` from **at least half of the frozen
     opted-in steward roster, rounded up
     ($\ge \lceil 0.5 \times |\text{roster}| \rceil$, minimum 1; error `131049`
     and failures excluded), PLUS** the Human Relay's group-forward receipt *(in
     Baseline, Scribe/Relay logs 1-to-1 DM delivery ticks to $\ge \lceil 0.5
     \times |\text{roster}| \rceil$ + visible group forward prior to `T-48h`)*.
2. **Once-Only `T-48h` Cutoff & `T-24h` Undelivered Exit:**
   - Settled once per `M` (`{:queue, 4}`, 72h gap & 72h `occurrence_ttl_ms`,
     phase-filtered 60s SQL due-cutoff scanner, and pre-command due check):
     `Claimed -> CutoffClaimed`; `Invited` with quorum `true ->
     ScaledDown(UnclaimedAtCutoff)`; `Invited` with quorum `false ->` stays
     `Invited` (`CutoffUndeliveredAlerted`) + free out-of-band Maintainer alert
     (late receipts log as audit rows only), exiting deterministically at
     `T-24h` (`T24FinalizeTick`) to **`ScaledDown(UndeliveredAtCutoff)`**.
3. **Post-Cutoff Withdrawal (`T-30h`), Promotion & Event-Night Closeout:**
   - Re-entering `Claimed` post-cutoff (`ClaimSteward` or
     `PromoteBackupToSteward`, comparing `assenting_member_id ==
     current_backup_id` across both direct and Scribe-witnessed modes!) requires
     fresh assent **plus** named `offline_notice_member_id`.
   - Event-Night `ReportStewardNoShow` enters `BackupActive` (or
     `ScaledDown(EventNightUnfilled)`); active-backup withdrawal or 2nd no-show
     (`ReportActiveBackupNoShow`) enters `ScaledDown(EventNightUnfilled)`;
     `CompleteHandoff` is admitted whenever `clock_at_or_past_event_start == true`
     (allowing next-day Scribe closeout).

---

## 5. Split Audio/Text Purge, Terminating `STOP`, Dual-Maintainer Exit & Gates

- **Split Audio vs. Text/Slots 24h Staging:**
  1. Paid STT admits **only** validated containers with deterministically parsed
     duration `<= 120.0s` (rounded `ceil` to tariff unit; unparseable/longer
     media refused locally with zero spend and manual Scribe fallback).
  2. Audio blob (`intake/`, versioning OFF, **1-day bucket lifecycle rule**) &
     `audio_key` delete immediately once STT commits encrypted `'text_ready'`
     via volatile `Sink` (or on STT error); uncertain PUTs retain content-free
     reconciliation rows past worker socket termination across a 25h sweep.
  3. `transcript_ciphertext` & `text_key` delete as soon as `SlotExtractor`
     writes `'slots_ready'` discrete slots; `'slots_ready'` `draft_slots_json`
     deletes on `1. Confirm`, new-audio `2. Fix`, withdrawal, supersession,
     `STOP`, or `expires_at_ms` (`<= 24h` live read revocation; PostgreSQL MVCC
     dead tuples persist until `VACUUM` and encrypted DB backups until backup
     retention expires).
- **Level 0 Governance Surface:**
  1. **Power Map Card** (6 layers + vendor retention policies).
  2. **Reproducible Receipt (`/receipt`)** (returns `receipt_sha256` and the
     **21-key** RFC 8785 JCS preimage JSON for single `handoff_id`).
  3. **Terminating 5-Step Individual `STOP`:** (1) Commits `consent_status =
     'withdrawn'` + `auth_epoch + 1` (hard boundary for **zero new host-initiated
     addressed dispatches or Need reads after commit**; prior in-flight messages
     and passive third-party group forwards recorded as residuals); (2) withdraws
     live `Steward`/`Backup` holdings (publishing successor `Edition M.(C+1)`);
     (3) for terminal (`Completed | Cancelled`) handoffs and historical
     `card_manifests` rows naming the member, clears `current_card_artifact_id`
     and runs `Elzoo.Artifact.delete_all/3` via the durable `STOP` cleanup
     worker; (4) deletes `handle_lookup_hmac` & device/push rows; (5) erases
     `circle:<circle_id>:member:<member_id>` in `scoped_vault/1` (`resolved`
     when Steps 1–5 finish with zero new post-commit addressed dispatches).
  4. **Non-Blocking `disputed` Tag** (projected from `epistemic_state`).

---

## 6. Pre-Registered, Denominator-Normalized A/B Protocol & Continuation Formula

- **Two Pre-Registered Baseline Cycles (`B1, B2`) + Two Treatment Cycles (`T1, T2`):**
  Logged on the unified **Neutral-Collector Cycle Sheet** (individual votes held
  off-system until Cycle 4 close). If late software requires an interim manual
  holdover cycle on the locked channel before `T1`, that holdover cycle is
  logged separately and **is NOT included in the Baseline sums ($\sum_B, E_B$)**.
- **Exhaustive, Mutually Exclusive Final Disposition Per Opened Handoff ID:**
  Every opened handoff contributes **exactly once** under its final outcome:
  1. **`voluntary_cancelled`** *(non-evaluable, excluded from $E_B, E_T$)*:
     Circle cancels the gathering/sound need as a whole (whether before `T-7d`
     or via `CancelHandoff` after `T-7d` due to external event cancellation).
  2. **`completed`** *(evaluable)*: Steward or Event-Night Backup delivered
     setup & pack-down (including a handoff that briefly scaled down at `T-30h`,
     was validly re-claimed/promoted with offline notice, and completed!).
  3. **`involuntary_scale_down`** *(evaluable)*: Ended unrecovered in acoustic
     fallback due to `unclaimed_at_cutoff | undelivered_at_cutoff |
     late_withdrawal | late_material_shift | event_night_unfilled` *(where
     `event_night_unfilled` means the Scribe was notified before or during the
     event setup window and switched to acoustic fallback)*.
  4. **`missed_handoff`** *(evaluable)*: Remained committed into Event Night
     with **no prior notice to the Scribe before event start**, and committed
     setup or pack-down failed to occur *(identical observable rule in both arms)*.
- **Hard Evaluable-Exposure & Indeterminate Guard:** Let $E_B = \sum_{c \in \{B1,B2\}}
  (\text{completed}_c + \text{involuntary\_scale\_down}_c + \text{missed}_c)$
  and $E_T = \sum_{c \in \{T1,T2\}} (\dots)$. If any of the 4 scored cycles has
  `report_complete == false`, `collector_responses_received < active_cycle_stewards`
  (abstentions counted in denominator `active_treatment_stewards`), **$E_B < 2$,
  $E_T < 2$, or $\sum_B \text{total\_coord\_min} = 0$**, the verdict is
  **`:indeterminate` (`M5` stays FROZEN)**.
- **`M5` Unlocks (`:pass`) IFF All Four Hold:**
  1. $\dfrac{\sum_T \text{total\_coord\_min}}{E_T} \le 0.75 \times
     \dfrac{\sum_B \text{total\_coord\_min}}{E_B}$ *(recurring 5-role minutes;
     `one_time_setup_min` logged separately)*,
  2. $\dfrac{\sum_T \text{missed\_handoffs}}{E_T} \le \dfrac{\sum_B
     \text{missed\_handoffs}}{E_B}$ **AND** $\dfrac{\sum_T
     \text{involuntary\_scale\_downs}}{E_T} \le \dfrac{\sum_B
     \text{involuntary\_scale\_downs}}{E_B}$,
  3. $\text{continue\_yes\_votes} > 0.5 \times \text{active\_treatment\_stewards}$,
     **and**
  4. **`unresolved_stops == 0` across all 4 cycles (`B1, B2, T1, T2`).**
