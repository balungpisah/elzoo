# Master Implementation Plan: Surgical Stage 1 Elzoo Foundation, Primary Sovereign PWA Channel (`Path O`), Headless Quiet Steward Engine & Control Desk

Status: Final pre-execution engineering plan (**v0.5**, 2026-12-11 — Specified
across Round 1 [`reviews/06-external-plan-audit-r1a.md`](reviews/06-external-plan-audit-r1a.md) &
[`r1b.md`](reviews/06-external-plan-audit-r1b.md) at `81e048b`, Round 2
[`reviews/07-external-plan-audit-r2a.md`](reviews/07-external-plan-audit-r2a.md) &
[`r2b.md`](reviews/07-external-plan-audit-r2b.md) at `7b6b08d`, and Round 3
[`reviews/08-external-plan-audit-r3a.md`](reviews/08-external-plan-audit-r3a.md) &
[`r3b.md`](reviews/08-external-plan-audit-r3b.md) at `c5f8617`, updated per
`INS-083` to elevate `Path O` as the primary Stage 1 channel and defer
`PRs 1E-3..4`). Implements [`01-conceptual-model.md`](01-conceptual-model.md)
and [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.7. **Execution evidence
status:** Pre-code specification only—runtime proofs, type checks, and tests run
inside each Milestone 1–4 PR.

**Public repository hygiene & grounding note:** Strictly roles-only
(`AGENTS.md` §3). Public PR tests and rehearsal logs use synthetic fixtures;
real member opt-in records, device endpoints, voice samples, and
neutral-collector responses stay off-repo with the circle's named Data
Controller. The five grounding kinds (**proof [`P`]**, **type/contract check
[`T`]**, **test [`X`]**, **monitored behavior [`M`]**, and **upstream contract
[`U`]**) remain distinct from unverified preconditions (**explicit assumptions
[`A`]**) per [`docs/development/03-claims-and-evidence.md`](../../development/03-claims-and-evidence.md).

---

## 1. Strategic Architecture Call: Strict Stage-1-Caller Foundation

1. **Zero burn-down rewrite, zero uncalled Milestone 1 Pieces:**
   - Elzoo's tested runtime (`assembly/run-engine`, `delivery/room`,
     `state/event-log`, `state/scheduler`, `workflow/approval`,
     `state/artifact`, `integration/object-store`) stays intact.
   - Every Piece PR in Milestone 1 has an explicit named Stage 1 call site in
     Milestone 2:
     - **Fresh Format-2 Scoped Vault (`PR 1A`, `Assumption [A]` checked at Wave `2A`):**
       Under the explicit assumption (`A`, verified at Wave `2A` migration time
       via `SELECT to_regclass('public.elzoo_vault_subjects') IS NULL`) that the
       Consumer Host has zero legacy `elzoo_vault_*` tables, `PR 1A` adds
       `Migration.install_scoped(prefix)` (which **fails closed** if legacy
       unscoped `elzoo_vault_*` tables already exist in `prefix`) and
       `Elzoo.RetentionErasure.scoped_vault/1`—leaving legacy `vault/1` +
       `Migration.install/1` untouched and shipping zero uncalled reseal code.
     - **Primary Stage 1 Channel (`Path O` — Owned Sovereign Collective PWA via consumer `Doors.OwnedPwa`):**
       Stage 1 locks `Path O` as its primary end-user channel (natively tuned for
       Quiet Stewardship with 1-tap `Confirm`/`Fix` discrete-slot cards, Scribe
       shared-phone witnessing, 20-field binary WebCrypto device signatures,
       `userVisibleOnly` VAPID push wakeups, and atomic `Edition M.C`
       `CacheStorage` offline Candlelight cards—avoiding third-party business
       verification lead times, 24h DM windows, and template fees). Accordingly,
       incumbent chat adapters (`PRs 1E-3..4`: `integration/chat-channel`,
       `integration/chat-telegram`, `integration/chat-whatsapp-cloud`) are
       **deferred out of Milestone 1** to optional future incumbent-chat cohorts
       (`M5`).
     - All Phase 2+ capabilities (`PRs 1E-3..4` optional incumbent chat
       providers, `workflow/wait-for-person` `route_correlated/3`,
       `state/memory-record` & `integration/search-data` 2-level space
       migrations, `assembly/knowledge-ingest` / `ai-embedding` chunk refs,
       rationale streaks, Preset D overrides, `M-of-N` approval, and
       `integration/ratahq`) are **deferred to Milestone 5 (`Phase 2+`, gated
       behind `02-v1-pilot-wedge.md` v0.7 §6)**.
2. **Non-confounding `Path O` run-in & late-software rules:**
   - `M0` freezes Circle Consent, Data Controller, independent Neutral
     Collector, fixed eligible roster, locked `Path O` channel + **1 un-scored
     human-only onboarding/run-in cycle on `Path O` (automation OFF, completed
     before Baseline Cycle 1 so PWA install & push permissions stabilize)**,
     matched outbound/return routes, symmetric `card_display_ack` quorum
     threshold (§6), and 4 scheduled monthly cycle dates (`B1, B2, T1, T2`)
     **off-system before Baseline Cycle 1**.
   - Baseline Cycles 1–2 (`B1, B2`) and Treatment Cycles 3–4 (`T1, T2`) run
     **both on `Path O`** using identical `card_display_ack` quorum (§6).
   - If `M1`–`M2.5` + `M2` + real iOS/Android `Path O` device rehearsals and
     Rehearsals 1–4 are not 100% green before scheduled Cycle 3 (`T1`) `T-7d`,
     the circle runs an extra manual holdover cycle on `Path O` (logged
     separately as non-scored holdover—excluded from the two pre-registered
     Baseline sums $\sum_B, E_B$) and starts Treatment `T1, T2` at the next clean
     `T-7d` boundary.
   - Incumbent chat paths (`Path T` / `Path W`) remain optional/deferred for
     future cohorts electing incumbent chat.

---

## 2. Architectural Weld: 6 Security Bands × Bounded Contexts × Three-Counter Serialization

1. **Six Downward Security Bands:**
   - **Band A (Around — Separate-Origin Level 1 Control Desk):** Dedicated
     console origin (`Cache-Control: no-store`), `MemoryStorage` human principal
     sessions (WebAuthn Passkey or password + TOTP), client-generated UUIDv7
     `Idempotency-Key` reload recovery, and fresh human step-up verification.
   - **Band B (Edge — Dedicated Per-Circle Doors & Scheduler Driver):** One
     authenticated Door resource per circle (`1 Door == 1 Circle == 1 Space`),
     raw-body signature verification *before* JSON decode, transactional inbound
     dedup, and `QuietSteward.SchedulerDriver` (`tick/2` + `reap/2` every 15s
     plus phase-filtered 60s SQL due-cutoff scanner).
   - **Band C (Center — Pure Commitment Decision):** Fused pure Cure operators
     (`workflow/provenance-gate` → `workflow/human-commitment`).
   - **Band D (Callables — Keyed-HMAC Reference-Only Intake & `CardLayout`):**
     `integration/ai-audio` (parsed-duration admission + volatile `Sink`) →
     `integration/ai-text` (`reference_only: true` binding, `tools: []`, in-memory
     keyed `HMAC-SHA-256` verification via `staged_texts` Need) → shared
     `CardLayout` `SVG + PNG`.
   - **Band E (Gate — Server Step-Up, Pre-Dispatch Spend Lock & 2-Level RLS):**
     `Elzoo.Principal.require_human/1` + fresh WebAuthn/TOTP/co-maintainer
     step-up redemption, shared-boundary direct-vs-witnessed confirmation checks
     across all channels, pre-dispatch logical-operation currency reservations,
     and PostgreSQL 19 `Tenant × Space` RLS (`state/tenant-isolation` enforcing
     host-selected `{tenant, [space_id]}` for the non-`BYPASSRLS` app role;
     Platform SaaS Operator table-owner privilege disclosed in Power Map).
   - **Band F (Foundation):** `core/*`, `runtime/bounded-call`,
     `delivery/effect-intent`, `state/tenant-isolation`, Format-2 scoped
     `state/retention-erasure`, `integration/object-store`, and `state/artifact`.
2. **Three Distinct Monotonic Counters Per Handoff (Zero Counter Overloading):**
   - **`material_rev` (`M >= 1`):** Increments **only** on `MaterialShift`
     (`{event_start_ms, time_window_code, venue_id, gear_spec_code}`). Human
     assent, delivery receipts, and timer schedules bind `(handoff_id, M)`.
   - **`card_rev` (`C >= 0`, `1` on `OpenInvite`):** Increments (`C + 1`)
     **if and only if** the accepted transition emits `PublishCard`. Every
     `C + 1` commit atomically enqueues a render for immutable snapshot `(M, C)`,
     printed as **`Edition M.C`**, and card pointer publication requires **exact
     match** against the handoff's authoritative `(material_rev, card_rev)`
     (`WHERE handoff_id = $H AND material_rev = $M AND card_rev = $C`—so a slow
     `1.2` render never overwrites or resurfaces after `1.3` withdrew the
     holder!). While the latest `(M, C)` render is pending, `/card` returns
     `202 Pending` + authoritative plain-text `Edition M.C` fallback; `T-24h`
     resends the current immutable `Edition M.C` without bumping `C`.
   - **`event_seq` (`E >= 1`):** Monotonic per-handoff append-only `B-ledger`
     event counter serialized under `SELECT ... FOR UPDATE`.

---

## 3. End-to-End Milestone Sequence & Hard Gates

| Milestone | Target Layer | Deliverable | Hard Exit Gate |
| --- | --- | --- | --- |
| **M0** | Research & Stage 1 Pre-Baseline | Merge PR `#1616` → sign off-system Circle Consent, Named Controller, Independent Neutral Collector, Fixed Roster, Locked `Path O` Channel + 1 un-scored human-only run-in cycle on `Path O`, Symmetric `card_display_ack` Quorum Rule, Pre-Registered §6 Formula & 4 Cycle Dates (`B1, B2, T1, T2`) → start Baseline Cycles 1–2 on `Path O` (automation OFF) | Hosted CI green; all 6 pre-Baseline off-system records signed and 1-cycle human-only `Path O` run-in completed before Baseline Cycle 1 `T-7d` |
| **M1** | `balungpisah/elzoo` | Upfront Proposal Issue (Rules #1–#6 per ID) + focused PRs (`1A` scoped `retention-erasure`, `1B` `ai-text` `reference_only` + keyed `text_ref`, `1C` Stage 1 `provenance-gate`, `1D` 15-command `human-commitment`, `1E-1..2` `ai-audio` + `ai-audio-openai`), each updating `catalogue.json` & `LEDGER.md` (`PRs 1E-3..4` deferred to `M5`) | Pending execution on Cure `23592b0e...`: totality/laws + `Cure.Audit.TrustClosure` + compiler-free ABI test + full BFS oracle + PG19 non-bypass RLS tests + keyed-HMAC canary test + independent review + green `symbolic-check.yml` push on `main` |
| **M2.5** | Greenfield Owned PWA (`Path O`, Elevated Primary v1 Channel) | Built ahead of / alongside `M2`: multi-device (`1..3`) revocable WebCrypto `ES256`/`Ed25519` keystore, **20-field** length-framed binary signatures, native 1-tap `Confirm`/`Fix` & Scribe witnessing UI, `userVisibleOnly` VAPID push (`delivery_fetch_ack` vs. `card_display_ack`), atomic app-shell + `Edition M.C` `CacheStorage` offline cards (`card_generated_at` vs. `last_verified_online_at` + exact 1-min warning) | WebCrypto→OTP DER/Ed25519 vectors + real iOS/Android permission, battery, eviction & 1-min-post-sync withdrawal rehearsals green before Treatment `/activate` |
| **M2** | Consumer Virtual Office Host | Disjoint `mix elzoo.take` refresh & `to_regclass` vault check (`2A`) + 2 public routing tables & **16 enumerated 2-level RLS tables** (incl. Table 16 `quiet_steward_member_devices`), split audio/text staging, logical-op spend ledger (`2B`) + `M3.0` failure prototype → frozen `/stewardship/*` step-up API, engine, `CardLayout`, `Doors.OwnedPwa` (`Path O`) & 4 `Path O` rehearsals (`2C`) | Receipt check clean; `mix xref` cycles preserved; `Edition 1.1` claim race, first-month budget race, witnessed promotion, late-PUT >5m reconciliation, 24h outage & cross-runtime 20-field signature tests pass; if past Cycle 3 `T-7d`, log non-scored holdover & start Treatment at next `T-7d` |
| **M3** | Level 1 Control Desk | Shared UI primitives (`3A`) + separate-origin `Cache-Control: no-store` Stewardship Console (`< 35 KiB` gzipped lazy chunk) with WebAuthn/TOTP step-up proof & client-UUIDv7 reload recovery (`3B`) | Zero browser-storage secrets; atomic step-up proof verified on all 6 sensitive mutations; WCAG 2.2 AA; bundle gate green |
| **M4** | Stage 1 2+2 Evaluation on `Path O` | 1 human-only run-in cycle + 2 pre-registered Baseline (`B1, B2`) + 2 Quiet Steward Treatment (`T1, T2`) cycles on `Path O` with symmetric `card_display_ack` quorum, logged on unified Neutral-Collector Cycle Sheet (individual votes kept off-system until Cycle 4 close) | **Denominator-Normalized 4-Part Formula** ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.7 §6; $E_B < 2$ or $E_T < 2$ or missing data = `:indeterminate`) |
| **M5** | Phase 2 & Phase 3 | Deferred upgrades (`PRs 1E-3..4` optional incumbent `chat-channel`/`chat-telegram`/`chat-whatsapp-cloud`, `wait-for-person` correlation, `memory-record`/`search-data`/`knowledge-ingest` space migration, rationale streaks, `M-of-N` approval, 2-person *kas*, Blind Receiving, Stage 2 specialists, `integration/ratahq`, `Sidequest 02`) | **Strictly frozen** unless M4 evaluates to `:pass` |

---

## 4. Milestone 1 — `balungpisah/elzoo` Stage-1-Caller Foundation (`PRs 1A`–`1E-2`)

### Rule #3 Reuse & Admission Summary (Full Rules #1–#6 Per ID in Upfront Proposal Issue)

| PR & Piece ID | Stage 1 Caller in M2 | Existing `ready` Pieces Compared | Exact Boundary & Non-Goals |
| --- | --- | --- | --- |
| **`PR 1A` `state/retention-erasure`** *(in-place, dated `## Changes`)* | `QuietSteward.Identity` (`call_sign` & `handle` vaulting) | `state/tenant-isolation`, `integration/encryption` | Adds `Migration.install_scoped/1` (failing closed if legacy unscoped tables exist in `prefix`) & `scoped_vault/1` (Format-2 tenant-bound entry & key AAD; legacy `vault/1` untouched). |
| **`PR 1B` `integration/ai-text`** *(in-place, dated `## Changes`)* | `QuietSteward.SlotExtractor` | `delivery/effect-intent`, `workflow/untrusted-content` | Adds `reference_only: true` binding + `staged_texts` Need returning `{raw_bytes, hmac_key, source}` in memory so `ai-text` verifies `HMAC-SHA-256(hmac_key, raw_bytes)` directly with zero raw text or plain SHA-256 in `EffectIntent`. |
| **`PR 1C` `workflow/provenance-gate`** *(new pure Cure + Elixir)* | `QuietSteward.Commands` (`check_gate/2`, `confirm_mode_decision/1`, `resolve_slot_provenance/1`) & `Ledger` (`Epistemic`) | `workflow/citation`, `workflow/typed-decision`, `workflow/untrusted-content` | Enforces *AI may raise, never clear* (`check_gate/2`), `confirm_mode_decision/1 -> Allowed(DirectHeld \| WitnessedHeld)`, manual `HumanEntered` slot preservation, and 5 closed `Epistemic` tags. |
| **`PR 1D` `workflow/human-commitment`** *(new pure Cure + Elixir)* | `QuietSteward.HandoffEngine` | `workflow/work-item`, `workflow/wait-for-person`, `workflow/approval` | Policy-neutral 7-phase, **15-command** `{M, C}` commitment, `Backup`, direct & witnessed backup promotion, once-only cutoff, `T-24h` undelivered finalizer, and Event-Night 1st/2nd no-show state machine. |
| **`PR 1E-1` `integration/ai-audio` + `PR 1E-2` `ai-audio-openai`** | `QuietSteward.VoiceIntake` | `integration/ai-text`, `integration/object-store`, `delivery/effect-intent` | Reference-only `staged_audio` Need (`<= 512` B intent args) + **volatile result `Sink`** + strict trustworthy parsed-duration (`<= 120.0s`) admission rounded `ceil` to tariff unit (refusing unparsed durations locally). |
| *Deferred (`M5` / Optional):* **`PRs 1E-3..4` `integration/chat-channel` + `chat-telegram` / `chat-whatsapp-cloud`** | *None in Stage 1 (`Path O` uses `Doors.OwnedPwa`)* | `integration/webhook-in` (`POST /elzoo/v1/messages`, `<= 65,536` B JSON body, `<= 4,096` B plain `text`, fixed `x-elzoo-*` MAC), `delivery/idempotency` (volatile) | **Deferred / optional when `Path O` is locked.** Built only if a future cohort locks incumbent `Path T` or `Path W`. |

---

### PR `1A` — `state/retention-erasure`: Fresh Format-2 Tenant-Scoped Vault Mode
- Preserves existing `Elzoo.RetentionErasure.vault/1`, `Migration.install/1`, and 3-arg `put/3`, `fetch/2`, `erase/2`, `status/2` unchanged.
- `Migration.install_scoped(prefix)` checks `to_regclass("#{prefix}.elzoo_vault_subjects")` first and raises if an unscoped legacy table already occupies `prefix`; creates `elzoo_vault_subjects`, `elzoo_vault_keys`, and `elzoo_vault_entries` with `tenant text NOT NULL`, composite PKs/FKs, and `Elzoo.TenantIsolation.Migration.protect/2` (`prefix: prefix, tenant_column: "tenant", space_column: nil`); `Migration.verify_scoped(repo, prefix)` calls `Elzoo.TenantIsolation.verify/3` across all 3 tables.
- `scoped_vault/1` seals Format-2 AAD (`entry_aad = <<"elzoo.vault.entry.v2", 0, byte_size(tenant)::16, tenant::binary, ref::binary>>`, `wrap_aad = <<"elzoo.vault.key.v2", 0, byte_size(tenant)::16, tenant::binary, version::64, subject::binary>>`) under a single `Elzoo.TenantIsolation.transact(v.repo, %{tenant: tenant}, fn -> ... end)`.

### PR `1B` — `integration/ai-text`: Enforced `reference_only` Binding & In-Memory Keyed-HMAC `text_ref` Verification
- When `reference_only: true`, `Request.decode/2` and `check/2` reject inline user/assistant/tool text (`{:error, {:refused, :inline_text_forbidden}}`), admitting only a static reviewed `system` prompt (`<= 4,096` B) plus `{"type": "text_ref", "staging": {"id": ref_id, "hmac_sha256": lowercase_hex_hmac, "max_bytes": 4096}}`.
- At `admission/2` and right before credential resolution in `Adapter.send_effect/1`, `ai-text` calls `staged_texts.(%{id: ref_id, tenant: c.tenant}, c.host_scope)`, receiving `{:ok, %{id: ^ref_id, raw_bytes: raw, hmac_key: <<_::binary-size(32)>> = key, source: src}}` in memory (**never persisting `key` or `raw` in `EffectIntent`**). `ai-text` verifies `byte_size(raw) in 1..4_096`, `String.valid?(raw)`, and constant-time `:crypto.mac(:hmac, :sha256, key, raw) == expected_hmac_bytes`, then wraps `raw` via `Elzoo.UntrustedContent.decode/1` → `render/1` (`<= 4,608` B) right before `translate/2`.

### PR `1C` — `workflow/provenance-gate`: Stage 1 Provenance, `Occupancy` Attestation & Mixed-Slot Preservation
- `provenance_gate.cure` (`@total true @reducible`, pending M1 compile check on Cure `23592b0e...`):
  - `type Provenance = HumanEntered | ComputedFromHuman | SystemRecorded | AiExtractedHumanConfirmed | AiInferred`
  - `type Epistemic = Reported | Observed | Verified | Disputed | Corrected`
  - `type VerifiedOccupancy = DirectHeld | WitnessedHeld`
  - `type ConfirmMode = DirectConfirm(actor_verified: Bool, target_requires_witness: Bool) | WitnessedConfirm(scribe_authorized: Bool, scribe_distinct: Bool)`
  - `check_gate(DeterministicRule(), p)` allows `HumanEntered | ComputedFromHuman | SystemRecorded` and refuses `AiExtractedHumanConfirmed | AiInferred`.
  - `confirm_mode_decision(mode)` returns `Allowed(DirectHeld())` for `DirectConfirm(True(), False())`, `Refused(WitnessRequired())` for `DirectConfirm(_, True())` (across all channels), `Refused(UnverifiedActor())` for `DirectConfirm(False(), False())`, `Allowed(WitnessedHeld())` for `WitnessedConfirm(True(), True())`, and `Refused(InvalidWitness())` otherwise (every `Allowed(_)` carries `HumanEntered()` decision provenance).
  - `resolve_slot_provenance(slot_source_prov)` maps `HumanEntered() -> HumanEntered()` and `AiInferred() -> AiExtractedHumanConfirmed()`.

### PR `1D` — `workflow/human-commitment`: Complete **15-Command** Policy-Neutral State Machine
- **Exact 15-Constructor `Command` Type (`human_commitment.cure`, `@total true @reducible`, pending M1 compile check):**
  `OpenInvite | RecordDeliveryQuorum | ClaimSteward | ClaimBackup | WithdrawSteward | PromoteBackupToSteward | WithdrawBackup | CutoffTick | T24FinalizeTick | MaterialShift | ReportStewardNoShow | ReportActiveBackupNoShow | RaiseDispute | CompleteHandoff | CancelHandoff` (**15 constructors total**; `ClaimSteward` and `WithdrawSteward` branch cleanly on `cutoff_decision`/`phase`).
- **Guard Precedence:** (1) `phase in {Completed, Cancelled} -> Refused(TerminalPhase)`; (2) `rev_matches == False -> Refused(StaleRevision)`; (3) unmatched `(command, phase) -> Refused(InvalidPhase)`; (4) command-specific authorization/occupancy/clock guards below:

| # | Command Constructor (1..15) | Admitted Phase & Required Supplied Facts | Next Phase & State Mutation | `M` / `C` (`card_rev`) | Emitted Effects |
| --- | --- | --- | --- | --- | --- |
| 1 | `OpenInvite` | `Draft`, `actor_is_steward_or_scribe == True` | `Invited`, `sufficient_delivery = False`, `cutoff_decision = CutoffPending` | `M` / **`C + 1`** (`1`) | `[PublishCard]` |
| 2 | `RecordDeliveryQuorum` | `Invited \| Claimed`, `cutoff_decision == CutoffPending`, `sufficient_delivery == False` *(else idempotent no-op)* | Same phase, `sufficient_delivery = True` | `M` / `C` | `[]` |
| 3 | `ClaimSteward` | • Pre-cutoff: `Invited`, `cutoff_decision == CutoffPending`, `confirm_mode_decision -> Allowed(occ)`, `distinct_from_backup == True`<br>• Post-cutoff: `Invited \| ScaledDown`, `cutoff_decision != CutoffPending`, `confirm_mode_decision -> Allowed(occ)`, `distinct_from_backup == True`, `offline_notice_actor_valid == True` *(else `Refused(MissingOfflineNotice)`)* | `Claimed`, `steward = occ`, `fallback = NoFallback` | `M` / **`C + 1`** | `[PublishCard]` (plus `NotifyOfflineHolders` post-cutoff) |
| 4 | `ClaimBackup` | `Invited \| Claimed \| ScaledDown`, **`backup == Unoccupied`** *(else `Refused(BackupAlreadyHeld)`)*, `confirm_mode_decision -> Allowed(occ)`, `distinct_from_steward == True` | Same phase, `backup = occ` | `M` / **`C + 1`** if `Claimed`, else `C` | `[PublishCard]` if `Claimed`, else `[]` |
| 5 | `WithdrawSteward` | • Pre-cutoff: `Claimed`, `cutoff_decision == CutoffPending`, `actor_can_withdraw_steward == True` → `Invited`, `steward = Unoccupied`, `[PublishCard, ReopenInvitePrompt]`<br>• Post-cutoff / active backup: `Claimed \| BackupActive`, (`cutoff_decision != CutoffPending` or `phase == BackupActive`), `actor_can_withdraw_steward == True` → `ScaledDown`, `steward = Unoccupied`, `LateWithdrawal` (from `Claimed`) or `EventNightUnfilled` (from `BackupActive`), `[PublishCard, AlertFallback]` | See left | `M` / **`C + 1`** | See left |
| 6 | `PromoteBackupToSteward` | `ScaledDown`, **`fallback == LateWithdrawal`**, `backup != Unoccupied`, **`confirm_mode_decision -> Allowed(occ)`**, **`assenting_member_is_current_backup == True`** *(Direct: `actor_id == backup_id`; Witnessed: `attested_for_id == backup_id` with distinct authorized Scribe `actor_id`!)*, `offline_notice_actor_valid == True` | `Claimed`, `steward = occ`, `backup = Unoccupied`, `fallback = NoFallback` | `M` / **`C + 1`** | `[PublishCard, NotifyOfflineHolders]` |
| 7 | `WithdrawBackup` | `Invited \| Claimed \| ScaledDown`, `backup != Unoccupied`, `actor_can_withdraw_backup == True` | Same phase, `backup = Unoccupied` | `M` / **`C + 1`** if `Claimed`, else `C` | `[PublishCard]` if `Claimed`, else `[]` |
| 8 | `CutoffTick` | `Invited \| Claimed`, `cutoff_decision == CutoffPending`, `clock_at_or_past_cutoff == True` | • `Claimed` → `Claimed`, `CutoffClaimed`, `C`, `[]`<br>• `Invited` & `sufficient_delivery == False` → `Invited`, `CutoffUndeliveredAlerted`, `C`, `[AlertMaintainerUndelivered]`<br>• `Invited` & `sufficient_delivery == True` → `ScaledDown`, `CutoffScaledDown`, `UnclaimedAtCutoff`, **`C + 1`**, `[PublishCard, AlertFallback]` | See left | See left |
| 9 | `T24FinalizeTick` | `Invited`, `cutoff_decision == CutoffUndeliveredAlerted`, `clock_at_or_past_t24 == True` | `ScaledDown`, `cutoff_decision = CutoffScaledDown`, `fallback = UndeliveredAtCutoff` | `M` / **`C + 1`** | `[PublishCard, AlertFallback]` |
| 10 | `MaterialShift` | `Invited \| Claimed \| ScaledDown \| BackupActive`, `actor_is_maintainer_or_scribe == True` | Clears `steward`, `backup`, `sufficient_delivery = False`; if `new_cutoff_passed == False` → `Invited`, `CutoffPending`, `NoFallback`, `[PublishCard, RepromptNewRevision]`; else → `ScaledDown`, `CutoffScaledDown`, `LateMaterialShift`, `[PublishCard, AlertFallback]` | **`M + 1`** / **`C + 1`** | See left |
| 11 | `ReportStewardNoShow` | `Claimed`, `event_window_open == True`, `actor_is_steward_or_scribe == True` | If `backup != Unoccupied` → `BackupActive`, `steward = state.backup`, `backup = Unoccupied`, `[PublishCard]`; else → `ScaledDown`, `steward = Unoccupied`, `EventNightUnfilled`, `[PublishCard, AlertFallback]` | `M` / **`C + 1`** | See left |
| 12 | `ReportActiveBackupNoShow` | `BackupActive`, `event_window_open == True`, `actor_is_steward_or_scribe == True` | `ScaledDown`, `steward = Unoccupied`, `fallback = EventNightUnfilled` | `M` / **`C + 1`** | `[PublishCard, AlertFallback]` |
| 13 | `RaiseDispute` | `Invited \| Claimed \| ScaledDown \| BackupActive` | Same phase & occupancy, `disputed = True` | `M` / `C` | `[NotifyNeutralDispute]` |
| 14 | `CompleteHandoff` | `Claimed \| BackupActive \| ScaledDown`, **`clock_at_or_past_event_start == True`** *(allows next-day Scribe closeout!)* | `Completed` | `M` / `C` | `[]` |
| 15 | `CancelHandoff` | Any non-terminal phase, `actor_is_maintainer_or_scribe == True` | `Cancelled` | `M` / **`C + 1`** | `[PublishCard]` |

- **Selected Cure Laws (`Proof [P]`, Pending M1 Compile Check):**
  1. `terminal_and_stale_refuse_first`;
  2. `no_unattested_role_assignment` (covering `ClaimSteward`, `ClaimBackup`, and `PromoteBackupToSteward`, including witnessed shared-phone backup promotion);
  3. `cutoff_settles_at_most_once`;
  4. `undelivered_cutoff_alerts_then_t24_exits` *(with explicit premise `phase == Invited()`, `rev_matches == True()`, `cutoff_decision == CutoffPending()`, `sufficient_delivery == False()`, and **`clock_at_or_past_cutoff == True()`**, followed by `T24FinalizeTick` with `clock_at_or_past_t24 == True()`)*;
  5. `post_cutoff_reclaim_requires_offline_notice`;
  6. `accepted_material_shift_resets_claims`;
  7. `card_rev_increments_iff_publish_card`;
  8. `dispute_non_interference`.

### PRs `1E-1`..`1E-2` — Trustworthy-Duration Volatile-Sink `ai-audio` *(PRs `1E-3`..`1E-4` Deferred)*
- **PR `1E-1` (`integration/ai-audio`) + `PR 1E-2` (`ai-audio-openai`):**
  - Paid STT is admitted **only** when exact media duration is deterministically parsed and verified `<= 120.0s` locally from validated container headers (`Ogg Opus` final page granule position, `WAV` PCM byte-rate, ISO-BMFF `MP4/M4A` `mvhd`, or `WebM` `Info.Duration`), reserving `ceil(parsed_duration / provider_billing_unit) * unit_tariff` before dispatch! Any media with missing/indeterminate duration or `> 120.0s` is **refused locally before dispatch (`{:refused, :unverifiable_duration}`, zero spend)** and routed to manual Scribe / tap fallback (zero unparsed VBR bitrate guessing). Transcript delivers solely via volatile `Sink`.
- **Deferred / Optional (`M5`) — `PR 1E-3` (`integration/chat-channel`) + `PR 1E-4` (`chat-telegram` / `chat-whatsapp-cloud`):** Not built in Milestone 1 while Stage 1 locks `Path O` (`Doors.OwnedPwa`); deferred to optional future cohorts electing incumbent chat.

---

## 5. Milestone 2 — Consumer Host: **16 Enumerated Scoped Tables**, Split Staging & Step-Up Engine

### Wave 2A — Disjoint Elzoo Refresh & Read-Only Vault Prefix Check
- Disjoint PR from an exact green `symbolic-check.yml` push commit on `elzoo` `main`, asserting `SELECT to_regclass('public.elzoo_vault_subjects') IS NULL` before running `Migration.install_scoped("public")`.

### Wave 2B — Two Public Routing Tables + **16 Individually Enumerated Scoped Tables**
- **Two Pre-Auth Non-PII Routing Tables (`public` schema, synced by DB-owner trigger on `quiet_steward_circles.status`):** `public.quiet_steward_route_directory` and `public.quiet_steward_active_scopes` (`1 Circle == 1 Space == 1 Dedicated Door`).
- **Exact `@scoped_tables` List (All 16 Physical Scoped Tables Active in Stage 1 — Protected & Verified via `Elzoo.TenantIsolation` with `tenant_column: "tenant"`, `space_column: "space_id"`):**
  1. `quiet_steward_circles`
  2. `quiet_steward_members` (`consent_status IN ('active', 'withdrawn')`, vaulted `call_sign_vault_ref` & `handle_vault_ref`)
  3. `quiet_steward_handoffs` (`FOR UPDATE`; `{material_rev, card_rev, last_event_seq, cutoff_decision, ...}`)
  4. `quiet_steward_ledger_events` (append-only `B-ledger`)
  5. `quiet_steward_card_manifests` (every generated `artifact_id` + `printed_member_ids`)
  6. `quiet_steward_delivery_receipts` (drives primary `Path O` signed **`card_display_ack`** quorum $\ge \lceil 0.5 \times |\text{frozen opted-in steward roster}| \rceil$, min 1, strictly distinct from background `delivery_fetch_ack`; also supports optional incumbent `Path T` / `Path W` quorum fields for future cohorts)
  7. `quiet_steward_inbound_dedup`
  8. `quiet_steward_outbox` (exact-edition card pointer publication: **`WHERE handoff_id = $H AND material_rev = $M AND card_rev = $C`**)
  9. `quiet_steward_intake_staging` (split `audio_state` / `text_state` + uncertain-PUT reconciliation below)
  10. `quiet_steward_budget_months`
  11. `quiet_steward_budget_reservations` (`UNIQUE (tenant, space_id, circle_id, logical_operation_id)`)
  12. `quiet_steward_step_up_challenges`
  13. `quiet_steward_operations` (client-UUIDv7 `Idempotency-Key` results, queried *before* step-up challenge checks)
  14. `quiet_steward_exit_runs` (survives closed-circle purge to hold progress & final Exit Receipt)
  15. `quiet_steward_cycle_metrics` (sealed post-Cycle-4 aggregate metrics)
  16. `quiet_steward_member_devices` (active Stage 1 `Path O` enrolled devices, cap `1..3` per member per circle, pinned `pubkey_alg`, VAPID push endpoint, revocation & `auth_epoch` fencing)

- **Split Audio/Text Staging + Late-PUT Reconciliation & 1-Day Bucket Lifecycle Backstop:**
  - Keeps `v0.3`'s 5-row split `audio_state` / `text_state` table (`'text_ready'` survives `'audio_deleted'`; `'slots_ready'` wipes `transcript_ciphertext` & `text_key` on `SlotExtractor` success while retaining `draft_slots_json` until confirm/fix/withdraw/supersede/`STOP`/`expires_at_ms`).
  - **Uncertain-PUT Fence (Closes >5m Late-Write Window):** If `ObjectStore.put/4` returned `unknown{_}`, `put_uncertain = true` keeps the content-free `audio_object_key` cleanup row alive **after the `runtime/bounded-call` worker process has terminated** (`deadline_ms + 5,000 ms` + pool socket close) and reconciles via repeated `head/3` + `delete/3` across a 25-hour window, backed by a **1-day native S3/MinIO bucket lifecycle expiration rule on `intake/`** (bucket versioning OFF) and periodic `ObjectStore.list/3` prefix sweeps.
- **Exact 21-Key RFC 8785 JCS Receipt Preimage & API Privacy Boundary:**
  - The hashed preimage object has **21 keys** (excluding `receipt_sha256` itself): `domain`, `schema_version`, `tenant`, `space_id`, `circle_id`, `handoff_id`, `event_seq`, `prev_receipt_sha256`, `material_rev`, `card_rev`, `command_kind`, `actor_kind`, `actor_member_id`, `attested_for_member_id`, `offline_notice_member_id`, `ask_id`, `shown_slots`, `field_provenance`, `decision_provenance`, `epistemic_state`, `fallback_reason`.
  - While the non-`BYPASSRLS` app SQL role holds `SELECT` on `quiet_steward_ledger_events` under `Tenant × Space` RLS, the application API and tested query allowlist expose **only** single-handoff `/receipt` (`WHERE handoff_id = $1`) and aggregate `quiet_steward_cycle_metrics`.
- **Phase-Filtered 60s SQL Due-Cutoff Scanner:**
  - Queries `(phase IN ('Invited', 'Claimed') AND cutoff_decision = 'CutoffPending' AND cutoff_at_ms <= $now) OR (phase = 'Invited' AND cutoff_decision = 'CutoffUndeliveredAlerted' AND t24_at_ms <= $now)` alongside 72h `max_availability_gap_ms` and 72h `occurrence_ttl_ms` on `Elzoo.Scheduler`.

### Wave 2C — Step-Up `/stewardship/*` API, Terminating `STOP` & Dual-Maintainer `CleanExit`
- **Terminating 5-Step Individual `STOP` (Live vs. Terminal Handoffs & Realistic Dispatch Boundary):**
  1. Commit `consent_status = 'withdrawn'` + `auth_epoch + 1` — establishing the hard boundary for **zero new host-initiated addressed dispatches or Need reads after the commit timestamp** (recording any message already in transport flight before commit or passive third-party group forwards as disclosed residuals).
  2. For **non-terminal** handoffs where the member holds `Steward`/`Backup`, execute `WithdrawSteward` / `WithdrawBackup` (emitting successor `Edition M.(C+1)`).
  3. For **terminal** handoffs (`Completed | Cancelled`)—and all historical `quiet_steward_card_manifests` entries naming the member—the durable `STOP` privacy-cleanup worker clears `current_card_artifact_id = NULL` (without issuing an illegal state transition on `Completed`) and calls `Elzoo.Artifact.delete_all/3` on every matching `artifact_id`.
  4. Delete `handle_lookup_hmac` and device/push rows.
  5. Erase `circle:<circle_id>:member:<member_id>` in `scoped_vault/1`, marking `STOP` **`resolved`** once Steps 1–5 complete with zero new addressed dispatches after Step 1's commit timestamp.
- **Dual-Maintainer / 24h-Hold `CleanExit`:** Preserves `v0.3`'s `active → closing_hold → closing → closed` sequence, `Elzoo.Artifact.delete_all/3` + paged `sweep_unrecorded/4` across `quiet_steward_card_manifests`, restricted `SECURITY DEFINER SET search_path = pg_catalog, public` row purge (leaving `quiet_steward_exit_runs` intact for the surviving Exit Receipt), and complete opaque-stream residual disclosures.

---

## 6. Milestone 2.5 — Primary Stage 1 Sovereign PWA Channel (`Path O`, **20-Field** Wire Envelope)

1. **Exact 20-Field Length-Framed Binary Signed Wire Format (One Value Per Frame):**
   Every field is framed individually as `<<len::16-big, bytes::binary>>` (`0x0000` for absent optional fields; big-endian 64-bit signed integers for timestamps/counters):
   `1. domain ("elzoo.quiet-steward.device-attest.v1")`, `2. purpose` (`direct_confirm | scribe_witness_confirm | delivery_fetch_ack | card_display_ack | claim_backup | withdraw_steward | withdraw_backup | promote_backup | raise_dispute | stop_consent | voice_upload | read_card | read_receipt | read_power_map | push_subscribe`), `3. audience`, `4. tenant`, `5. space_id`, `6. circle_id`, `7. handoff_id`, `8. material_rev`, `9. card_rev`, `10. ask_id`, `11. actor_member_id`, `12. actor_device_id`, `13. actor_auth_epoch`, `14. target_member_id`, `15. target_auth_epoch`, `16. role`, `17. slots_sha256`, `18. issued_at_ms (8B int64)`, `19. expires_at_ms (8B int64, <= issued_at_ms + 300_000)`, `20. challenge_nonce (16..32B, 300s single-use nonce redeemed atomically under FOR UPDATE alongside live device status, multi-device cap 1..3, and member/target auth_epoch)` — pinned to enrolled `pubkey_alg` (`es256` P1363 64B → ASN.1 DER `:crypto.verify/5` or `ed25519` 64B `:crypto.verify/5`) and tested with accepted & rejected cross-runtime browser/OTP vectors.
2. **Multi-Device (`1..3`) Revocable Key Lifecycle:**
   Non-extractable WebCrypto keys stored per device in IndexedDB; 15-minute enrollment challenge + Proof-of-Possession; maximum `1..3` active devices per member per circle in Table 16 `quiet_steward_member_devices`; per-device revocation or member `auth_epoch + 1` immediately invalidates signatures and triggers local IndexedDB + `CacheStorage` wipe on `401`/`403` or `STOP`.
3. **Stage 1 `/activate` Run-In Gate & Frozen-Roster Display Quorum:**
   `/activate` permits `channel_path = 'owned_pwa'` once `M2.5` real iOS/Android device rehearsals pass AND **1 un-scored human-only onboarding/run-in cycle completes on `Path O`** (automation OFF) prior to Baseline Cycle 1; `sufficient_delivery` requires signed **`card_display_ack`** (distinct from background `delivery_fetch_ack`) from $\ge \lceil 0.5 \times |\text{frozen opted-in steward roster}| \rceil$ (min 1) prior to `cutoff_at_ms`, applied symmetrically in Baseline and Treatment.
4. **Action-Time Offline Validity & Atomic `CacheStorage` Manifest:**
   Offline Service Worker atomically swaps `{app_shell_version, Edition M.C SVG, PNG, JCS receipt}`, displaying `card_generated_at` and `last_verified_online_at` **separately** with the identical action-time warning: *"VALID FOR EDITION M.C ONLY — Offline cache cannot see a withdrawal made 1 minute ago; verify in group or with named Scribe before moving gear."* Handles cache eviction, account/circle change wipe, `202 Pending` plain-text fallback, and foreground push-subscription renewal.

---

## 7. Milestone 3 — Separate-Origin Level 1 Control Desk

- Dedicated console origin (`Cache-Control: no-store`), `MemoryStorage` tokens, `< 35 KiB` gzipped lazy route chunk, WCAG 2.2 AA, client-UUIDv7 `Idempotency-Key` reload recovery, and WebAuthn/TOTP fresh human presence step-up proofs across all 5 panes.

---

## 8. Adversarial Verification, Race Harnesses & Rehearsals

1. **Milestone 1 Piece Gate (Pending Execution on Pinned Cure `23592b0e...`):**
   - Cure `@total true` laws 1–8 (`Proof [P]`), `Cure.Audit.TrustClosure`, compiler-free ABI probe, negative compile controls, exhaustive BFS transition+refusal oracle (including **Scribe-witnessed shared-phone backup promotion**!), PG19 non-`BYPASSRLS` scoped vault tests, and in-memory keyed-HMAC `ai-text` canary test.
2. **Milestone 2 Concurrency, Crash & Rehearsal Harnesses:**
   - **Race 1:** Concurrent `ClaimSteward` + `CutoffTick` on `Invited` (`Edition 1.1`) → one winner (`1.2`), exact-match `(M, C)` card publication (verifying a delayed `1.2` render cannot overwrite `1.3` after withdrawal!).
   - **Race 2:** New-month concurrent budget init, `logical_operation_id` retry sharing, and local refusal of unparsed/indeterminate audio duration (`zero` spend).
   - **Crash 3:** STT → `SlotExtractor` → witnessed `2. Fix` + **late PUT landing >5 minutes after intake** caught by `put_uncertain` reconciliation & 1-day bucket lifecycle backstop + phase-filtered 60s due-cutoff SQL recovery.
   - **Rehearsals 1–4 + Real iOS/Android PWA Rehearsals on Primary Stage 1 Channel (`Path O`):**
     - *Rehearsal 1 (Exact Edition Trace):* `OpenInvite` (`1.1`) → `ClaimSteward` (`1.2`) → `ClaimBackup` (`1.3`, printed) → post-cutoff `T-30h` `WithdrawSteward` (`1.4`, `ScaledDown(LateWithdrawal)`) → **witnessed** `PromoteBackupToSteward` (`1.5`, `Claimed`) → new `ClaimBackup` (`1.6`) → Event-Night `ReportStewardNoShow` (`1.7`, `BackupActive`) → `CompleteHandoff` next morning (`clock_at_or_past_event_start == True`).
     - *Rehearsals 2–4:* `Path O` `Doors.OwnedPwa` round-trip (`delivery_fetch_ack` vs. `card_display_ack` quorum) + undelivered `CutoffTick` → `T24FinalizeTick`; conflicting `gear_pickup_code` resolution; elder voice note → manual Scribe `2. Fix` → witnessed receipt + `STOP` on both live and `Completed` handoffs (`Artifact.delete_all/3`) + local IndexedDB/`CacheStorage` wipe.
     - *Real iOS/Android PWA Device Rehearsals:* Standalone Add-to-Home-Screen Web Push wakeup (`userVisibleOnly`), Android battery throttling recovery, cache eviction recovery, and 1-min-post-sync offline withdrawal warning display.
