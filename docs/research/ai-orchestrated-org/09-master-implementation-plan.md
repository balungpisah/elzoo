# Master Implementation Plan: Surgical Stage 1 Elzoo Foundation, Headless Quiet Steward Engine, Control Desk & Sovereign PWA Track

Status: Pre-execution engineering plan (**v0.3**, 2026-12-11 — Specified against
Round 1 audits [`reviews/06-external-plan-audit-r1a.md`](reviews/06-external-plan-audit-r1a.md) &
[`reviews/06-external-plan-audit-r1b.md`](reviews/06-external-plan-audit-r1b.md)
at `81e048b` and Round 2 audits
[`reviews/07-external-plan-audit-r2a.md`](reviews/07-external-plan-audit-r2a.md) &
[`reviews/07-external-plan-audit-r2b.md`](reviews/07-external-plan-audit-r2b.md)
at `7b6b08d`). Implements the frozen conceptual architecture
([`01-conceptual-model.md`](01-conceptual-model.md)) and authoritative Stage 1
pilot specification ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.5).
**Execution evidence status:** Pre-code specification only—no Cure module,
migration, adapter, or UI component has been compiled or executed yet.

**Public repository hygiene & grounding note:** Strictly roles-only
(`AGENTS.md` §3). All public PR tests and rehearsal artifacts use synthetic
fixtures; real member opt-in records, device endpoints, voice samples, and
neutral-collector responses remain off-repo with the circle's named Data
Controller. The five grounding kinds (**proof [`P`]**, **type/contract check
[`T`]**, **test [`X`]**, **monitored behavior [`M`]**, and **upstream contract
[`U`]**) are kept strictly distinct from unverified preconditions
(**explicit assumptions [`A`]**) per
[`docs/development/03-claims-and-evidence.md`](../../development/03-claims-and-evidence.md).

---

## 1. Strategic Architecture Call: Strict Stage-1-Caller Foundation

1. **Zero burn-down rewrite, zero uncalled Milestone 1 Pieces:**
   - Elzoo's tested runtime (`assembly/run-engine`, `delivery/room`,
     `state/event-log`, `state/scheduler`, `workflow/approval`,
     `state/artifact`, `integration/object-store`) stays intact.
   - Every Piece PR in Milestone 1 has an explicit named Stage 1 call site in
     Milestone 2:
     - **Verified zero legacy vault rows in the Consumer Host:** Because the
       Consumer Host currently has **zero `elzoo_vault_*` tables in production**,
       `PR 1A` adds fresh Format-2 tenant-isolated vault installation
       (`Migration.install_scoped/1` + `Elzoo.RetentionErasure.scoped_vault/1`)
       leaving legacy unscoped `vault/1` + `Migration.install/1` untouched—with
       zero uncalled mixed-version reseal migration code in `M1`.
     - **Single locked channel provider on Cohort A's critical path:** Once `M0`
       locks Cohort A's incumbent channel (`Path T` **or** `Path W`), **only
       that locked channel's provider Piece (`PR 1E-4`) builds in `M1`**; the
       unselected second provider waits until a cohort locks it.
     - All Phase 2+ capabilities (`workflow/wait-for-person` `route_correlated/3`,
       `state/memory-record` & `integration/search-data` 2-level space
       migrations, `assembly/knowledge-ingest` / `ai-embedding` chunk refs,
       rationale streaks, Preset D overrides, `M-of-N` approval, and
       `integration/ratahq`) are **deferred to Milestone 5 (`Phase 2+`, gated
       behind `02-v1-pilot-wedge.md` v0.5 §6)**.
2. **Non-confounding channel & late-software rules (`Cohort A` vs. `Cohort B`):**
   - `M0` freezes circle consent, Data Controller, independent Neutral
     Collector, fixed eligible roster, matched outbound/return routes, and 4
     scheduled monthly cycle identities **off-system before Baseline Cycle 1**.
   - If `M1`–`M2` + locked-channel rehearsals are not 100% green before
     scheduled Cycle 3 `T-7d`, Cohort A stays on plain chat and starts
     Treatment Cycles `T1, T2` at the next clean `T-7d` boundary (never
     deploying mid-cycle or un-rehearsed software).
   - `Path O` (Owned Sovereign PWA, `M2.5`, bridged via consumer
     `Doors.OwnedPwa`) is excluded from Cohort A and requires its own Cohort B
     activation & quorum checklist (§6) after 1 human-only run-in cycle.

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
     plus independent 60s SQL due-cutoff scanner).
   - **Band C (Center — Pure Commitment Decision):** Fused pure Cure operators
     (`workflow/provenance-gate` → `workflow/human-commitment`).
   - **Band D (Callables — Keyed-HMAC Reference-Only Intake & `CardLayout`):**
     `integration/ai-audio` (delivering raw transcript strictly via volatile
     `Sink`) → `integration/ai-text` (`reference_only: true` binding, `tools: []`,
     keyed `HMAC-SHA-256` `text_ref` Need) → shared `CardLayout` `SVG + PNG`.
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
     **if and only if** the accepted transition emits `PublishCard` (meaning
     visible card content changed). Every `C + 1` commit atomically enqueues a
     render for immutable snapshot `(M, C)`, printed as **`Edition M.C`**.
     Non-card transitions (`RecordDeliveryQuorum`, `CutoffTick` on `Claimed`,
     `RaiseDispute`) keep `C` unchanged—never invalidating printed cards or
     stranding an in-flight render without a successor!
   - **`event_seq` (`E >= 1`):** Monotonic per-handoff append-only `B-ledger`
     event counter serialized under `SELECT ... FOR UPDATE`.

---

## 3. End-to-End Milestone Sequence & Hard Gates

| Milestone | Target Layer | Deliverable | Hard Exit Gate |
| --- | --- | --- | --- |
| **M0** | Research & Cohort A Pre-Baseline | Pass Round 2 review → merge PR `#1616` → record off-system Circle Consent, Named Controller, Independent Neutral Collector, Fixed Roster, Matched `Path T`/`Path W` Outbound & Return Routes, Pre-Registered §6 Formula & 4 Scheduled Cycle Dates → start Baseline Cycles 1–2 (automation OFF) | `0` open plan blockers; hosted CI green; all 6 pre-Baseline off-system records signed before Cycle 1 `T-7d` |
| **M1** | `balungpisah/elzoo` | Upfront Proposal Issue (Rules #1–#6 per ID) + focused PRs (`1A` scoped `retention-erasure`, `1B` `ai-text` `reference_only` + keyed `text_ref`, `1C` Stage 1 `provenance-gate`, `1D` 15-command `human-commitment`, `1E-1..2` `ai-audio*`, `1E-3..4` `chat-channel` + Cohort A's **one** locked provider), each updating `catalogue.json` & `LEDGER.md` | Pending execution on Cure `23592b0e...`: totality/laws + `Cure.Audit.TrustClosure` + compiler-free ABI test + full BFS oracle + PG19 non-bypass RLS tests + keyed-HMAC canary test + independent review + green `symbolic-check.yml` push on `main` |
| **M2** | Consumer Virtual Office Host | Disjoint `mix elzoo.take` refresh (`2A`) + 2 public routing tables & 12 enumerated 2-level RLS tables, split audio/text staging, logical-op spend ledger (`2B`) + `M3.0` failure prototype → frozen `/stewardship/*` step-up API, engine, `CardLayout` & 4 locked-channel rehearsals (`2C`) | Receipt check clean; `mix xref` cycles preserved; `Edition 1.1` claim race, first-month budget race, STT→extract→`2. Fix` + late-PUT tombstone & 24h outage tests pass; if past Cycle 3 `T-7d`, defer Treatment to next `T-7d` |
| **M2.5** | Greenfield Owned PWA (`Path O`) | Parallel non-blocking track: `quiet_steward_member_devices`, 18-field length-framed binary signatures, `Doors.OwnedPwa`, Cohort B activation/quorum rules, separate `generated_at` vs. `last_verified_online_at` offline cards | WebCrypto→OTP DER/Ed25519 vectors + real iOS/Android permission, battery, eviction & 1-minute-post-sync withdrawal rehearsals green before any Cohort B |
| **M3** | Level 1 Control Desk | Shared UI primitives (`3A`) + separate-origin `Cache-Control: no-store` Stewardship Console (`< 35 KiB` gzipped lazy chunk) with WebAuthn/TOTP step-up proof & client-UUIDv7 reload recovery (`3B`) | Zero browser-storage secrets; atomic step-up proof verified on all 6 sensitive mutations; WCAG 2.2 AA; bundle gate green |
| **M4** | Cohort A 2+2 Evaluation | 2 Baseline + 2 Quiet Steward cycles logged on unified Neutral-Collector Cycle Sheet (individual votes kept off-system until Cycle 4 close) | **Denominator-Normalized 4-Part Formula** ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.5 §6; $E_B < 2$ or $E_T < 2$ or missing data = `:indeterminate`) |
| **M5** | Phase 2 & Phase 3 | Deferred upgrades (`wait-for-person` correlation, `memory-record`/`search-data`/`knowledge-ingest` space migration, unselected channel provider, rationale streaks, `M-of-N` approval, 2-person *kas*, Blind Receiving, Stage 2 specialists, `integration/ratahq`, `Sidequest 02`) | **Strictly frozen** unless M4 evaluates to `:pass` |

---

## 4. Milestone 1 — `balungpisah/elzoo` Stage-1-Caller Foundation (`PRs 1A`–`1E`)

### Rule #3 Reuse & Admission Summary (Full Rules #1–#6 Per ID in Upfront Proposal Issue)

| PR & Piece ID | Stage 1 Caller in M2 | Existing `ready` Pieces Compared | Exact Boundary & Non-Goals |
| --- | --- | --- | --- |
| **`PR 1A` `state/retention-erasure`** *(in-place, dated `## Changes`)* | `QuietSteward.Identity` (`call_sign` & `handle` vaulting) | `state/tenant-isolation`, `integration/encryption` | Adds `Migration.install_scoped/1` & `scoped_vault/1` (pure Format-2 tenant-bound entry & key AAD; legacy `vault/1` + `Migration.install/1` untouched; zero uncalled legacy reseal code). |
| **`PR 1B` `integration/ai-text`** *(in-place, dated `## Changes`)* | `QuietSteward.SlotExtractor` | `delivery/effect-intent`, `workflow/untrusted-content` | Adds `reference_only: true` binding profile + `staged_texts` Need using keyed `HMAC-SHA-256(text_key, raw_bytes)` so **zero** user text or dictionary-guessable plain SHA-256 enters `EffectIntent`. |
| **`PR 1C` `workflow/provenance-gate`** *(new pure Cure + Elixir)* | `QuietSteward.Commands` (`check_gate/2`, `confirm_slots/2`, `B-ledger` `Epistemic`) | `workflow/citation`, `workflow/typed-decision`, `workflow/untrusted-content` | Enforces *AI may raise, never clear* (`check_gate/2`), distinct `DirectConfirm` vs. `WitnessedConfirm` (`confirm_slots/2`), per-slot manual vs. AI provenance preservation, and 5 closed `Epistemic` tags. |
| **`PR 1D` `workflow/human-commitment`** *(new pure Cure + Elixir)* | `QuietSteward.HandoffEngine` | `workflow/work-item`, `workflow/wait-for-person`, `workflow/approval` | Policy-neutral 7-phase, 15-command `{M, C}` commitment, `Backup`, witnessed assent, once-only cutoff, `T-24h` undelivered finalizer, and Event-Night 1st/2nd no-show state machine. |
| **`PR 1E-1` `integration/ai-audio` + `PR 1E-2` `ai-audio-openai`** | `QuietSteward.VoiceIntake` | `integration/ai-text`, `integration/object-store`, `delivery/effect-intent` | Reference-only `staged_audio` Need (`<= 512` B intent args) + **volatile result `Sink`** (never writing transcript text into `EffectIntent` outcomes) + deterministic container/bitrate upper-bound check. |
| **`PR 1E-3` `integration/chat-channel` + `PR 1E-4` *(locked `chat-telegram` OR `chat-whatsapp-cloud`)*** | `Doors.Telegram` or `Doors.WhatsApp` | `integration/webhook-in` (`POST /elzoo/v1/messages`, `<= 65,536` B JSON body, `<= 4,096` B plain `text`, fixed `x-elzoo-*` MAC), `delivery/idempotency` (volatile) | Normalized inbound/outbound channel contract (`capabilities/0`, streaming `fetch_media_bounded/3`) + **only Cohort A's M0-locked provider** in `M1` (second provider deferred until called). |

*(Direct 100% reuse with zero modification: `integration/object-store` for 24h staged voice blobs, `state/artifact` for immutable `Edition M.C` cards, `state/tenant-isolation`, `state/scheduler`, `domain/principal`.)*

---

### PR `1A` — `state/retention-erasure`: Fresh Format-2 Tenant-Scoped Vault Mode
- **Exact Design (Zero Uncalled Legacy Reseal Code):**
  - Preserves existing `Elzoo.RetentionErasure.vault/1`, `Migration.install/1`, and 3-arg `put/3`, `fetch/2`, `erase/2`, `status/2` unchanged for legacy single-tenant prefixes.
  - Adds `Migration.install_scoped(prefix)` and `Elzoo.RetentionErasure.scoped_vault(opts)`:
    - Tables `elzoo_vault_subjects (tenant, subject, state, erased_at, PRIMARY KEY (tenant, subject))`, `elzoo_vault_keys (tenant, subject, version, wrapped, PRIMARY KEY (tenant, subject, version))`, and `elzoo_vault_entries (tenant, ref, subject, key_version, envelope, PRIMARY KEY (tenant, ref))` with composite FKs `(tenant, subject) -> elzoo_vault_subjects` and `(tenant, subject, key_version) -> elzoo_vault_keys`, protected by `Elzoo.TenantIsolation.Migration.protect/2` (`prefix: prefix, tenant_column: "tenant", space_column: nil`).
    - `Migration.verify_scoped(repo, prefix)` calls `Elzoo.TenantIsolation.verify/3` across all 3 tables.
    - Cryptographic tenant binding (`Format 2` only): `entry_aad = <<"elzoo.vault.entry.v2", 0, byte_size(tenant)::16, tenant::binary, ref::binary>>` and `wrap_aad = <<"elzoo.vault.key.v2", 0, byte_size(tenant)::16, tenant::binary, version::64, subject::binary>>` (keeping `"v1_<22 base64url>"` ref token syntax).
    - Single transaction owner: `put(v, tenant, subject, plaintext)`, `fetch(v, tenant, ref)`, `erase(v, tenant, subject)`, and `status(v, tenant, subject)` refuse caller-owned transactions (`v.repo.in_transaction?() -> {:error, :in_transaction}`) and execute inside **one** `Elzoo.TenantIsolation.transact(v.repo, %{tenant: tenant}, fn -> ... end)` preserving `subjects FOR UPDATE -> entries -> keys` lock order.

### PR `1B` — `integration/ai-text`: Enforced `reference_only` Binding & Keyed-HMAC `text_ref` Need
- **Exact Design (Closes Both Raw-Text Persistence & Short-Reply SHA-256 Dictionary Guessing):**
  - Adds `reference_only: boolean` (default `false`; legacy bindings unchanged) and `staged_texts: two_arity_need` to `AiText.Config`.
  - When `reference_only: true`, `Request.decode/2` and `check/2` **reject any inline user, assistant, or tool-result text** (`{:error, {:refused, :inline_text_forbidden}}`), permitting only a static reviewed `system` prompt (`<= 4,096` B) plus `{"type": "text_ref", "staging": {"id": ref_id, "hmac_sha256": lowercase_hex_hmac, "max_bytes": 4096}}`.
  - **Keyed HMAC Instead of Plain SHA-256:** `hmac_sha256` is `HMAC-SHA-256(per_intake_text_key, raw_utf8_bytes)` where `per_intake_text_key` lives only in `intake_staging` and is wiped on purge—so a short reply (`"siap"`) can **never** be dictionary-confirmed from retained `EffectIntent` rows after 24h or Clean Exit!
  - **Exact Byte & Rendering Contract:** At `admission/2` and right before credential resolution in `Adapter.send_effect/1`, `ai-text` calls `staged_texts.(%{id: ref_id, tenant: c.tenant}, c.host_scope)` (binding `{tenant, space_id, circle_id, purpose: :slot_extract}`), requiring `{:ok, %{id: ^ref_id, raw_bytes: raw, hmac_sha256: ^expected_hmac, source: src}}` with `byte_size(raw) in 1..4_096` and `String.valid?(raw)`. `ai-text` itself wraps `raw` via `Elzoo.UntrustedContent.decode(%{"schema_id" => "elzoo.untrusted-content.marked", "schema_version" => 1, "sources" => [src], "trust" => "untrusted", "max_bytes" => 4_096, "content" => raw})` → `render/1` (`<= 4,608` B) immediately before `translate/2`. Revoked consent or expired staging at retry returns attested no-send `input_unavailable`, and results deliver exclusively via `AiText`'s volatile `Sink`.

### PR `1C` — `workflow/provenance-gate`: Stage 1 Provenance, Distinct Attestation & Mixed-Slot Preservation
- **Named Stage 1 Callers in M2:** (1) `QuietSteward.Commands` calls `confirm_slots/2` and `check_gate(:deterministic_rule, decision_prov)` before any commitment command executes; (2) `QuietSteward.Ledger` validates `Epistemic` transitions (`Reported -> Verified | Disputed | Corrected`).
- **Exact Algebraic Contract (`provenance_gate.cure`, `@total true @reducible`, pending compilation on pinned Cure `23592b0e...`):**
  - `type Provenance = HumanEntered | ComputedFromHuman | SystemRecorded | AiExtractedHumanConfirmed | AiInferred`
  - `type Epistemic = Reported | Observed | Verified | Disputed | Corrected`
  - `type ConfirmMode = DirectConfirm(actor_verified: Bool, target_requires_witness: Bool) | WitnessedConfirm(scribe_authorized: Bool, scribe_distinct: Bool)`
  - `check_gate(DeterministicRule(), p)` allows `HumanEntered | ComputedFromHuman | SystemRecorded` and refuses `AiExtractedHumanConfirmed | AiInferred` (`Refused(AiCannotClear)`).
  - `confirm_mode_decision(mode)`:
    - `DirectConfirm(True(), False()) -> Allowed(HumanEntered())`
    - `DirectConfirm(_, True()) -> Refused(WitnessRequired())` *(enforced across **all** channels—`Path T`, `Path W`, and `Path O`—whenever target has `needs_spoken_readback` or `shared_device_only`!)*
    - `DirectConfirm(False(), False()) -> Refused(UnverifiedActor())`
    - `WitnessedConfirm(True(), True()) -> Allowed(HumanEntered())`
    - `WitnessedConfirm(_, _) -> Refused(InvalidWitness())`
  - `resolve_slot_provenance(slot_source_prov)` preserves manual Scribe/member edits: `HumanEntered() -> HumanEntered()`, `AiInferred() -> AiExtractedHumanConfirmed()` (supporting mixed manual + AI-extracted slot maps).
- **Selected Cure Laws (`Proof [P]`, pending M1 compiler check):** `ai_never_clears_deterministic_rule`, `witness_required_refuses_direct_confirm`, and `manual_slot_preserves_human_entered`.

### PR `1D` — `workflow/human-commitment`: Complete 15-Command Policy-Neutral State Machine
- **Algebraic State (`human_commitment.cure`, `@total true @reducible`, pending M1 compiler check):**
  - `Phase = Draft | Invited | Claimed | ScaledDown | BackupActive | Completed | Cancelled`
  - `Occupancy = Unoccupied | DirectHeld | WitnessedHeld`
  - `CutoffDecision = CutoffPending | CutoffClaimed | CutoffScaledDown | CutoffUndeliveredAlerted`
  - `FallbackReason = NoFallback | UnclaimedAtCutoff | UndeliveredAtCutoff | LateWithdrawal | LateMaterialShift | EventNightUnfilled`
  -*(Abstract state product: $7 \times 2 \times 4 \times 3 \times 3 \times 2 \times 6 = 6,048$ vectors; reachable subset checked exhaustively by BFS against an independent reference table including all refusals.)*
- **Strict Top-to-Bottom Guard Order:**
  1. **Terminal Guard:** `phase in {Completed, Cancelled}` → `Refused(TerminalPhase)`.
  2. **Material-Revision Guard:** `rev_matches == False()` → `Refused(StaleRevision)`.
  3. **Phase & Precondition Match:** Any `(command, phase)` not matching its row below → **`Refused(InvalidPhase)`**.
  4. **Command-Specific Authorization, Occupancy & Window Guards:** Evaluated per row below (`ConfirmMode` from `Elzoo.ProvenanceGate` required on **every** command that places a human into `steward` or `backup`!).
- **Complete 15-Command Transition Table (After Guards 1–2 Pass):**

| # | Command | Admitted Phase & Required Supplied Facts | Next Phase & State Mutation | `M` / `C` (`card_rev`) | Emitted Effects |
| --- | --- | --- | --- | --- | --- |
| 1 | `OpenInvite` | `Draft`, `actor_is_steward_or_scribe == True` | `Invited`, `sufficient_delivery = False`, `cutoff_decision = CutoffPending` | `M` / **`C + 1`** (`1`) | `[PublishCard]` |
| 2 | `RecordDeliveryQuorum` | `Invited \| Claimed`, `cutoff_decision == CutoffPending`, `sufficient_delivery == False` *(if already `True` or `cutoff_decision != CutoffPending`, idempotent no-op)* | Same phase, `sufficient_delivery = True` | `M` / `C` unchanged | `[]` |
| 3 | `ClaimSteward` *(pre-cutoff)* | `Invited`, `cutoff_decision == CutoffPending`, `ConfirmMode -> Allowed(occ)`, `distinct_from_backup == True` | `Claimed`, `steward = occ`, `fallback = NoFallback` | `M` / **`C + 1`** | `[PublishCard]` |
| 4 | `ClaimSteward` *(post-cutoff volunteer / replacement)* | `Invited \| ScaledDown`, `cutoff_decision != CutoffPending`, `ConfirmMode -> Allowed(occ)`, `distinct_from_backup == True`, `offline_notice_actor_valid == True` *(else `Refused(MissingOfflineNotice)`)* | `Claimed`, `steward = occ`, `fallback = NoFallback` | `M` / **`C + 1`** | `[PublishCard, NotifyOfflineHolders]` |
| 5 | `ClaimBackup` | `Invited \| Claimed \| ScaledDown`, **`backup == Unoccupied`** *(else `Refused(BackupAlreadyHeld)`)*, `ConfirmMode -> Allowed(occ)`, `distinct_from_steward == True` | Same phase, `backup = occ` | `M` / **`C + 1`** if `Claimed`, else `C` | `[PublishCard]` if `Claimed`, else `[]` |
| 6 | `WithdrawSteward` *(pre-cutoff)* | `Claimed`, `cutoff_decision == CutoffPending`, `actor_can_withdraw_steward == True` | `Invited`, `steward = Unoccupied` (`backup` kept) | `M` / **`C + 1`** | `[PublishCard, ReopenInvitePrompt]` |
| 7 | `WithdrawSteward` *(post-cutoff or active backup)* | `Claimed \| BackupActive`, (`cutoff_decision != CutoffPending` or `phase == BackupActive`), `actor_can_withdraw_steward == True` | `ScaledDown`, `steward = Unoccupied`, `fallback = LateWithdrawal` (from `Claimed`) or `EventNightUnfilled` (from `BackupActive`) | `M` / **`C + 1`** | `[PublishCard, AlertFallback]` |
| 8 | `PromoteBackupToSteward` | `ScaledDown`, **`fallback == LateWithdrawal`**, `backup != Unoccupied`, **`actor_is_current_backup == True`**, **`ConfirmMode -> Allowed(occ)`** *(fresh Backup assent!)*, `offline_notice_actor_valid == True` | `Claimed`, `steward = occ`, `backup = Unoccupied`, `fallback = NoFallback` | `M` / **`C + 1`** | `[PublishCard, NotifyOfflineHolders]` |
| 9 | `WithdrawBackup` | `Invited \| Claimed \| ScaledDown`, `backup != Unoccupied`, `actor_can_withdraw_backup == True` | Same phase, `backup = Unoccupied` | `M` / **`C + 1`** if `Claimed`, else `C` | `[PublishCard]` if `Claimed`, else `[]` |
| 10 | `CutoffTick` | `Invited \| Claimed`, **`cutoff_decision == CutoffPending`**, `clock_at_or_past_cutoff == True` *(else `Refused(CutoffAlreadySettled \| CutoffNotDue)`)* | • `Claimed` → `Claimed`, `cutoff_decision = CutoffClaimed`, `[]`<br>• `Invited` & `sufficient_delivery == False` → `Invited`, `cutoff_decision = CutoffUndeliveredAlerted`, `[AlertMaintainerUndelivered]`<br>• `Invited` & `sufficient_delivery == True` → `ScaledDown`, `cutoff_decision = CutoffScaledDown`, `fallback = UnclaimedAtCutoff`, `[PublishCard, AlertFallback]` | `M` / **`C + 1`** only on `ScaledDown` | See left |
| 11 | `T24FinalizeTick` | `Invited`, **`cutoff_decision == CutoffUndeliveredAlerted`**, `clock_at_or_past_t24 == True` *(deterministic exit from undelivered cutoff!)* | `ScaledDown`, `cutoff_decision = CutoffScaledDown`, `fallback = UndeliveredAtCutoff` | `M` / **`C + 1`** | `[PublishCard, AlertFallback]` |
| 12 | `MaterialShift` | `Invited \| Claimed \| ScaledDown \| BackupActive`, `actor_is_maintainer_or_scribe == True` | Clears `steward = Unoccupied`, `backup = Unoccupied`, `sufficient_delivery = False`; if `new_cutoff_passed == False` → `Invited`, `cutoff_decision = CutoffPending`, `NoFallback`, `[PublishCard, RepromptNewRevision]`; else → `ScaledDown`, `cutoff_decision = CutoffScaledDown`, `LateMaterialShift`, `[PublishCard, AlertFallback]` | **`M + 1`** / **`C + 1`** | See left |
| 13 | `ReportStewardNoShow` | `Claimed`, **`event_window_open == True`**, `actor_is_steward_or_scribe == True` | If `backup != Unoccupied` → `BackupActive`, `steward = state.backup`, `backup = Unoccupied`, `[PublishCard]`; else → `ScaledDown`, `steward = Unoccupied`, `fallback = EventNightUnfilled`, `[PublishCard, AlertFallback]` | `M` / **`C + 1`** | See left |
| 14 | `ReportActiveBackupNoShow` | `BackupActive`, **`event_window_open == True`**, `actor_is_steward_or_scribe == True` | `ScaledDown`, `steward = Unoccupied`, `fallback = EventNightUnfilled` | `M` / **`C + 1`** | `[PublishCard, AlertFallback]` |
| 15a/b | `RaiseDispute` / `CompleteHandoff` / `CancelHandoff` | • `RaiseDispute`: `Invited \| Claimed \| ScaledDown \| BackupActive` → sets `disputed = True`, `C` unchanged, `[NotifyNeutralDispute]`<br>• `CompleteHandoff`: `Claimed \| BackupActive \| ScaledDown`, `event_window_open == True` → `Completed`, `C` unchanged, `[]`<br>• `CancelHandoff`: any non-terminal phase, `actor_is_maintainer_or_scribe == True` → `Cancelled`, **`C + 1`**, `[PublishCard]` | *(Exactly 17 command constructors counting `RaiseDispute`, `CompleteHandoff`, `CancelHandoff` individually; prose & Cure `type Command` use this exact 17-constructor enum.)* | See left | See left |

- **Selected Cure Laws (`Proof [P]`, Quantified Over Explicit Guard Preconditions; Pending M1 Compile Check):**
  1. `terminal_and_stale_refuse_first`: `phase in {Completed, Cancelled}` returns `Refused(TerminalPhase)` and `rev_matches == False()` on non-terminal phases returns `Refused(StaleRevision)`, leaving state unchanged and effects empty.
  2. `no_unattested_role_assignment`: Whenever an `Allowed(next)` transition changes `steward` from `Unoccupied` to occupied (including `PromoteBackupToSteward`), `ConfirmMode` was `Allowed(_)` (only `ReportStewardNoShow` transfers an *already-attested* `state.backup` into `BackupActive` during `event_window_open == True`).
  3. `cutoff_settles_at_most_once`: When `cutoff_decision != CutoffPending()`, `CutoffTick` and `RecordDeliveryQuorum` never mutate `phase`, `cutoff_decision`, or `sufficient_delivery`.
  4. `undelivered_cutoff_alerts_then_t24_exits`: On `Invited` with `rev_matches == True()`, `cutoff_decision == CutoffPending()`, and `sufficient_delivery == False()`, `CutoffTick` stays `Invited` (`CutoffUndeliveredAlerted`) and a subsequent `T24FinalizeTick` (`clock_at_or_past_t24 == True()`) enters `ScaledDown(UndeliveredAtCutoff)`.
  5. `post_cutoff_reclaim_requires_offline_notice`: For non-terminal `state` with `rev_matches == True()` and `cutoff_decision != CutoffPending()`, `ClaimSteward` or `PromoteBackupToSteward` with `offline_notice_actor_valid == False()` never returns `Allowed(_)`.
  6. `accepted_material_shift_resets_claims`: Whenever `MaterialShift` returns `Allowed(next)`, `next.sufficient_delivery == False()`, `next.steward == Unoccupied()`, and `next.backup == Unoccupied()`.
  7. `card_rev_increments_iff_publish_card`: For every `Allowed(next, effects)`, `card_changed == contains_publish_card(effects)`.
  8. `dispute_non_interference`: For non-terminal `s` and `cmd in {CutoffTick, T24FinalizeTick, CompleteHandoff}`, `phase_of(step(set_disputed(s), cmd)) == phase_of(step(s, cmd))`.

### PRs `1E-1`..`1E-4` — Volatile-Sink `ai-audio` & Single Locked Channel Provider
- **PR `1E-1` (`integration/ai-audio`) + `PR 1E-2` (`ai-audio-openai`):**
  - `EffectIntent` `arguments` (`<= 512` B) hold `{audio_staging_id, hmac_sha256, byte_size, mime_type, max_billable_seconds}` only; transcript text delivers **exclusively via a volatile callback `Sink`** (never persisted in `EffectIntent` result envelopes).
  - Pre-admission deterministic duration/tariff upper bound: parses exact duration from `WAV` PCM byte-rate, `Ogg Opus` final granule position, or ISO-BMFF `mvhd` header on the pre-fetched bounded bytes (`<= 120s`); any variable-bitrate container lacking a trusted header is capped at `<= 256 KiB` and priced at a worst-case `8 kbit/s` floor (`<= 262s` max billable ceiling), refusing larger unparsed files locally with manual Scribe fallback.
- **PR `1E-3` (`integration/chat-channel`) + `PR 1E-4` *(Cohort A's M0-Locked Provider Only)*:**
  - Admits `integration/chat-channel` plus **only** `integration/chat-telegram` (`Path T`) **or** `integration/chat-whatsapp-cloud` (`Path W`) matching Cohort A's M0 lock (leaving the unselected provider out of `M1` until a cohort locks it).

---

## 5. Milestone 2 — Consumer Host: 12 Enumerated Scoped Tables, Split Staging & Step-Up Engine

### Wave 2A — Disjoint Elzoo Copy Refresh
- Strictly disjoint PR from an exact green `symbolic-check.yml` push commit on `elzoo` `main` (`docs/consuming.md`), installing fresh Format-2 `Migration.install_scoped("public")` vault tables and verifying receipts.

### Wave 2B — Two Public Routing Tables + Twelve Individually Enumerated 2-Level RLS Tables
- **Circle & Door Cardinality Rule:** Stage 1 enforces **`1 Circle == 1 Dedicated Space == 1 Dedicated Channel Door`** (`UNIQUE (tenant, space_id)` and `UNIQUE (door_id)`). `quiet_steward_circles.status` is the single status source of truth; a DB-owner `AFTER INSERT OR UPDATE OF status` trigger (`SET search_path = pg_catalog, public`) synchronizes `public.quiet_steward_route_directory (door_id PRIMARY KEY, tenant, space_id, circle_id, channel_path, status)` and `public.quiet_steward_active_scopes (circle_id PRIMARY KEY, tenant, space_id, status)` atomically inside the same transaction. Every scoped transaction re-checks active circle and member status inside `TenantIsolation.transact/4`.
- **Twelve Physical Scoped Tables (All Protected & Boot-Verified via `Elzoo.TenantIsolation.Migration.protect/2` & `verify/3` with `tenant_column: "tenant"`, `space_column: "space_id"`):**
  1. `quiet_steward_circles` (`SELECT, INSERT, UPDATE`; immutable `channel_path` after `'setup'`; `maintainer_1_member_id <> maintainer_2_member_id`; `neutral_collector_member_id <> builder_member_id`; 6 readiness timestamps).
  2. `quiet_steward_members` (`SELECT, INSERT, UPDATE`; `consent_status IN ('active', 'withdrawn')` checked by **every** outbound worker/Need; vaulted `call_sign_vault_ref` & `handle_vault_ref` under `circle:<circle_id>:member:<member_id>`; `handle_lookup_hmac`; `auth_epoch`; `needs_spoken_readback`; `shared_device_only`).
  3. `quiet_steward_handoffs` (`SELECT, INSERT, UPDATE`; locked `FOR UPDATE`; `{handoff_id, material_rev, card_rev, last_event_seq, cutoff_decision, event_start_ms, cutoff_at_ms, t24_at_ms, venue_id, venue_label_vault_ref, gear_spec_code, gear_pickup_code, phase, sufficient_delivery, steward_member_id, steward_attestation, backup_member_id, backup_attestation, disputed, fallback_reason, current_card_artifact_id, current_card_rev, last_receipt_sha256}`).
  4. `quiet_steward_ledger_events` (`SELECT, INSERT` append-only; `UNIQUE (tenant, space_id, handoff_id, event_seq)`; `disputed` on `handoffs` is a strict projection of `epistemic_state == 'disputed'`).
  5. `quiet_steward_card_manifests` (`SELECT, INSERT, UPDATE`; records **every** generated `{handoff_id, material_rev, card_rev, artifact_id, svg_version, png_version, printed_member_ids, deleted_at_ms}` so `STOP` and `CleanExit` enumerate all historical and unpromoted cards!).
  6. `quiet_steward_delivery_receipts` (`SELECT, INSERT, UPDATE`; `{handoff_id, material_rev, invite_msg_id, recipient_member_id, provider_msg_id, delivery_state, qualified_before_cutoff, updated_at_ms}`—handles `read` without prior `delivered` as delivered, deduplicates retries, and logs late post-cutoff arrivals as `qualified_before_cutoff = false` audit rows without mutating `cutoff_decision`).
  7. `quiet_steward_inbound_dedup` (`SELECT, INSERT`; `UNIQUE (tenant, space_id, source, external_event_id)`).
  8. `quiet_steward_outbox` (`SELECT, INSERT, UPDATE`; transactional outbox drained to Oban / card renderer; every `card_rev + 1` commit inserts a `publish_card(M, C)` outbox item, and `current_card_artifact_id` updates `WHERE material_rev = $M AND (current_card_rev IS NULL OR current_card_rev < $C)`).
  9. `quiet_steward_intake_staging` (`SELECT, INSERT, UPDATE, DELETE`; split audio vs. text lifecycles below).
  10. `quiet_steward_budget_months` & 11. `quiet_steward_budget_reservations` (`SELECT, INSERT, UPDATE`; atomic first-month `INSERT ... ON CONFLICT DO NOTHING` + `SELECT ... FOR UPDATE`, `UNIQUE (tenant, space_id, circle_id, logical_operation_id)` so retries share one reservation and settle at most once across month-end).
  12. `quiet_steward_step_up_challenges` & `quiet_steward_operations` *(12a/12b — **13 physical scoped tables total** before `M2.5`, 14 with `M2.5` `quiet_steward_member_devices`; `verify/3` derives its table list from one `@scoped_tables` compile-time constant!)* + `quiet_steward_exit_runs` & `quiet_steward_cycle_metrics` (**15 physical scoped tables total in `@scoped_tables`**).

- **Exact Split Audio vs. Text/Slots Lifecycle in `quiet_steward_intake_staging` (Closes `B1`):**

| Trigger | `audio_state` & Audio Action | `text_state` & Text/Draft Action | Row Deletion Rule |
| --- | --- | --- | --- |
| **1. Voice Intake Admitted** | `'uploading'` (`audio_object_key`, `audio_key`, `upload_tombstone_until_ms = now + 300_000` persisted *before* `ObjectStore.put/4`; bucket versioning OFF) | `'awaiting_stt'` (`expires_at_ms = now + 86_400_000` fixed for lifetime of row) | Kept |
| **2. STT Succeeds (via Volatile `Sink`)** | Zero `audio_key`, set `'audio_purging'` *inside* the same DB tx that commits `transcript_ciphertext`; then `ObjectStore.delete/3` → `'audio_deleted'` | Encrypt raw transcript under `text_key`, compute `hmac_sha256`, set **`'text_ready'`**, enqueue `SlotExtractor` outbox | Kept (`'text_ready'` survives for `SlotExtractor`!) |
| **3. `SlotExtractor` Succeeds** | Already `'audio_deleted'` | Write `draft_slots_json`, zero `transcript_ciphertext` & `text_key`, set **`'slots_ready'`**, send discrete-slot read-back (`1. Confirm` / `2. Fix`) | Kept (`'slots_ready'` survives for human read-back!) |
| **4. `2. Fix` (Manual Scribe Edit)** | Already `'audio_deleted'` | Update `draft_slots_json` (edited fields tagged `HumanEntered`), preserve original `expires_at_ms`, stay `'slots_ready'` | Kept |
| **5. STT Error / Lost Volatile `Sink` / `1. Confirm` / `2. Fix` (New Audio) / Withdraw / Supersede / `STOP` / `now >= expires_at_ms`** | Zero `audio_key`; if not `'audio_deleted'`, set `'audio_purging'` → `ObjectStore.delete/3` (plus `head/3` after uncertain PUT) → `'audio_deleted'` | Zero `text_key`, `transcript_ciphertext`, and `draft_slots_json`; set **`'text_deleted'`** | `DELETE` row **only when** `audio_state = 'audio_deleted' AND text_state = 'text_deleted' AND now_ms >= upload_tombstone_until_ms`! |

  *(Honest storage limit recorded in `02` §5: `expires_at_ms` enforces instant 24h read revocation on the live path + observed object deletion; PostgreSQL MVCC dead tuples persist until `VACUUM` and encrypted DB backups until backup retention expires.)*

- **Exact 18-Key RFC 8785 JCS Receipt Preimage (Excludes `receipt_sha256` Itself):**
  `{"domain":"elzoo.quiet-steward.receipt.v1","schema_version":1,"tenant":t,"space_id":s,"circle_id":c,"handoff_id":h,"event_seq":e,"prev_receipt_sha256":prev_or_64_zeros,"material_rev":m,"card_rev":cr,"command_kind":cmd,"actor_kind":ak,"actor_member_id":am,"attested_for_member_id":af_or_null,"offline_notice_member_id":on_or_null,"ask_id":ask_or_null,"shown_slots":slots_obj,"field_provenance":prov_map,"decision_provenance":dp,"epistemic_state":ep,"fallback_reason":fb}`. `/receipt` returns both `receipt_sha256` and this exact preimage JSON for independent client verification, scoped strictly to one `handoff_id` (zero cross-handoff per-member SQL aggregation endpoints).

- **Due-Cutoff Pre-Settlement & Explicit `Scheduler` Bounds:**
  - `Elzoo.Scheduler` streams configure `overlap_policy: {:queue, 4}`, `max_availability_gap_ms: 259_200_000` (72h), **and `occurrence_ttl_ms: 259_200_000` (72h)**.
  - An independent 60s SQL scanner queries `public.quiet_steward_active_scopes` → scoped `handoffs WHERE (cutoff_decision = 'CutoffPending' AND cutoff_at_ms <= $now) OR (cutoff_decision = 'CutoffUndeliveredAlerted' AND t24_at_ms <= $now)` so cutoffs and `T-24h` undelivered finalizers settle deterministically even with zero inbound traffic.

### Wave 2C — `M3.0` Prototype First → Fresh-Proof Step-Up `/stewardship/*` API, `STOP` & Dual-Maintainer `CleanExit`
1. **Authentication, Reload Recovery & Fresh Human Presence Step-Up:**
   - **Login & Principal Check:** Uses the host's authenticated human session (`Elzoo.Principal.require_human/1`, backed by WebAuthn Passkey or password + TOTP).
   - **Pre-Submit Client-UUIDv7 Reload Recovery:** Before first submission, the client generates a non-secret UUIDv7 `Idempotency-Key` stored in `window.name` / route state. `GET /v1/office/spaces/:space_id/stewardship/operations/:idempotency_key` runs **before** step-up token consumption so reloading after a lost response + re-logging in recovers the committed receipt for `(actor_id, key, body_sha256)` (returning `409 Conflict` if target or body differs).
   - **Fresh Human Verification on Step-Up:** Redeeming a 300s step-up challenge for the 6 sensitive commands (`activate`, `rebind`, `approve_prompt`, `witness_confirm`, `material_shift`, `clean_exit`) requires a **fresh WebAuthn Passkey `userVerification: "required"` assertion over the challenge nonce (or fresh TOTP/password re-entry)**, bound to `{tenant, space_id, circle_id, actor_id, role, auth_epoch, operation, target_resource_id, applicable_version, body_sha256}`, re-checking live role/epoch/readiness and consuming the challenge **atomically inside the mutation transaction**, while notifying the affected member and second maintainer.
2. **Five-Step Durable Individual `STOP` Sequence:**
   - (1) Set `consent_status = 'withdrawn'` + `auth_epoch + 1` (fencing all sends/Needs/devices); (2) atomically issue `WithdrawSteward` / `WithdrawBackup` on any active circle handoff held by the member; (3) render successor `Edition M.(C+1)` card without fetching the member's vault ref and call **`Elzoo.Artifact.delete_all(art, caller, old_artifact_id)`** (`delete_all/3`) across every `quiet_steward_card_manifests` entry naming the member; (4) delete `handle_lookup_hmac` and device/push rows; (5) call `Elzoo.RetentionErasure.erase/3` on `circle:<circle_id>:member:<member_id>`. Marks the `STOP` **`resolved`** only when all 5 steps complete and zero post-`STOP` messages reach the member.
3. **Dual-Maintainer / 24h-Hold Restartable `CleanExit` (`active → closing_hold → closing → closed`):**
   - Requires immediate co-signature by Maintainer #2 (or a 24h `closing_hold` window during which Maintainer #2 can abort an accidental trigger) before irreversible destruction begins.
   - `quiet_steward_exit_runs` and `public.quiet_steward_active_scopes` (`status = 'closing'`) survive restarts until completion: exports Scribe plain-text summary first; drains Oban/scheduler work; purges staging + `ObjectStore` `intake/`; walks **all** `quiet_steward_card_manifests` calling **`Elzoo.Artifact.delete_all/3`** and paged `sweep_unrecorded/4` until `continuation == nil` and `complete: true`; destroys circle HMAC/device/push keys; shreds all circle vault subjects; invokes `quiet_steward_purge_closed_circle_rows(tenant, space_id, circle_id)` (`SECURITY DEFINER SET search_path = pg_catalog, public`, `EXECUTE` revoked from `PUBLIC` and granted only to `app_role`, called inside `TenantIsolation.transact`, verifying `elzoo_tenant_id() = tenant` and `exit_run.phase = 'purging_rows'`); transitions to `'closed'`; and writes the surviving **Exit Receipt** disclosing all non-PII retained opaque streams (`EffectIntent` keyed-HMAC records, `state/scheduler` stream metadata, `state/artifact` `:deleted` tombstones, `elzoo_vault_subjects` `'erased'` tombstones, DB WAL/backups until vacuum & KEK rotation, offline devices, forwarded PNGs, external vendor logs).

---

## 6. Milestone 2.5 — Parallel Sovereign PWA Track (`Path O`, Cohort B Specification)

1. **18-Field Length-Framed Binary Signed Wire Format (Replaces Ambiguous Tuple):**
   - Every device signature signs canonical big-endian length-framed bytes (`<<len::16, field_utf8_or_raw::binary>>`, `0x0000` for absent optional fields), pinned to the enrolled device's `pubkey_alg` (`es256` P1363 64B → ASN.1 DER `:crypto.verify/5` or `ed25519` 64B `:crypto.verify/5`, tested with accepted & rejected cross-runtime vectors):
     `1. domain ("elzoo.quiet-steward.device-attest.v1")`, `2. purpose ('direct_confirm'|'scribe_witness_confirm'|'delivery_fetch_ack'|'card_display_ack')`, `3. audience`, `4. tenant`, `5. space_id`, `6. circle_id`, `7. handoff_id`, `8. material_rev`, `9. card_rev`, `10. ask_id`, `11. actor_member_id`, `12. actor_device_id`, `13. actor_auth_epoch`, `14. target_member_id`, `15. role`, `16. slots_sha256`, `17. issued_at_ms`, `18. expires_at_ms + challenge_nonce` (300s single-use nonce redeemed atomically under `FOR UPDATE` alongside live device status, cap `1..3`, and member/target `auth_epoch`).
2. **Cohort B Activation & Frozen-Roster Display Quorum:**
   - Separate Cohort B `/activate` rule permits `channel_path = 'owned_pwa'` after `M2.5` device rehearsals pass and 1 human-only announcement cycle completes on `Path O`; `sufficient_delivery` requires signed **`card_display_ack`** (distinct from background `delivery_fetch_ack`) from $\ge \lceil 0.5 \times |\text{frozen opted-in steward roster}| \rceil$ (min 1) before `cutoff_at_ms`.
3. **Action-Time Offline Validity & Atomic Cache Manifest:**
   - Offline Service Worker atomically swaps `{app_shell_version, Edition M.C SVG, PNG, JCS receipt}`, displaying `card_generated_at` and `last_verified_online_at` **separately** with the identical action-time warning: *"VALID FOR EDITION M.C ONLY — Offline cache cannot see a withdrawal made 1 minute ago; verify in group or with named Scribe before moving gear."* Handles cache eviction, account/circle change wipe, and foreground push-subscription renewal.

---

## 7. Milestone 3 — Separate-Origin Level 1 Control Desk

- Dedicated origin/path (`Cache-Control: no-store`, zero Service-Worker caching of console responses), `MemoryStorage` session tokens, `< 35 KiB` gzipped lazy route chunk, WCAG 2.2 AA (contrast, keyboard, focus trap, ARIA live), pre-submit UUIDv7 `Idempotency-Key` reload recovery, and WebAuthn/TOTP fresh human presence step-up modals across all 5 panes.

---

## 8. Adversarial Verification, Race Harnesses & Rehearsals (Exact Edition Oracles)

1. **Milestone 1 Piece Gate (Pending Execution on Pinned Cure `23592b0e...`):**
   - Cure `@total true` laws 1–8 (`Proof [P]`), `Cure.Audit.TrustClosure` check, compiler-free consumer ABI probe, compile-failure negative controls, full reachable-state BFS against an independent transition+refusal oracle, PG19 non-`BYPASSRLS` scoped vault tests, and short-reply keyed-HMAC canary test confirming non-confirmability from `EffectIntent`.
2. **Milestone 2 Concurrency, Crash & Locked-Channel Rehearsals:**
   - **Race 1 — Two Simultaneous Claimants & `CutoffTick` on `Invited` (`Edition 1.1`):** Starting after `OpenInvite` (`Edition 1.1`), fire two concurrent `ClaimSteward` requests and a `CutoffTick` → verify `FOR UPDATE` admits one winner (`Edition 1.2`) and serializes the others cleanly (`--repeat-until-failure 5`).
   - **Race 2 — First Two Workers of a New Billing Month + Last-Unit Timeout:** Verify atomic month-row creation, single `logical_operation_id` retry sharing, `:unknown` hold retention across month-end, and deterministic STT duration/bitrate upper-bound refusal.
   - **Crash 3 — Full STT → `SlotExtractor` → Witnessed `2. Fix` + Late-PUT Tombstone & 24h Outage:** Verify `'text_ready'` survives `'audio_deleted'`, `'slots_ready'` survives for `2. Fix`, late PUT landing after initial cleanup is caught and deleted before `upload_tombstone_until_ms` row removal, and due-cutoff SQL scanner settles an expired cutoff with zero inbound traffic.
   - **Rehearsals 1–4 on Cohort A's Locked Channel (`Path T` or `Path W`):**
     - *Rehearsal 1 (Exact Edition Trace):* `OpenInvite` (`Edition 1.1`) → `ClaimSteward` (`1.2`) → `ClaimBackup` (`1.3`, printed) → post-cutoff `T-30h` `WithdrawSteward` (`1.4`, `ScaledDown(LateWithdrawal)`) → `PromoteBackupToSteward` with fresh Backup assent + `offline_notice_member_id` (`1.5`, `Claimed`) → Event-Night `ReportStewardNoShow` (`1.6` if new backup) / `WithdrawSteward` from `BackupActive` (`ScaledDown(EventNightUnfilled)`).
     - *Rehearsals 2–4:* Channel round-trip + undelivered `CutoffTick` alert → `T24FinalizeTick` (`UndeliveredAtCutoff`); conflicting `gear_pickup_code` resolution; elder voice note → `2. Fix` manual Scribe correction (preserving `HumanEntered` slot provenance) → witnessed receipt + individual `STOP` 5-step withdrawal & `Artifact.delete_all/3` card purge.
