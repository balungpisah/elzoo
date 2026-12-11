# Master Implementation Plan: Surgical Stage 1 Elzoo Foundation, Headless Quiet Steward Engine, Control Desk & Sovereign PWA Track

Status: Pre-execution engineering plan (**v0.2**, 2026-12-11 — Hardened against
Round 1 independent external engineering audits
[`reviews/06-external-plan-audit-r1a.md`](reviews/06-external-plan-audit-r1a.md)
and [`reviews/06-external-plan-audit-r1b.md`](reviews/06-external-plan-audit-r1b.md)
at `81e048b`; staged for Round 2 cold-read verification prior to writing
production code). Implements the frozen conceptual architecture
([`01-conceptual-model.md`](01-conceptual-model.md)) and authoritative Stage 1
pilot specification ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.4).

**Public repository hygiene & grounding note:** This document is strictly
roles-only (`AGENTS.md` §3)—naming exact Elzoo catalogue paths while describing
the consuming Virtual Office host and greenfield Owned Sovereign PWA service
(`Path O`) through portable SQL, HTTP, cryptographic, and PWA contracts. All
public PR tests and rehearsal artifacts use synthetic fixtures and roles-only
identifiers; real member opt-in records, device endpoints, voice samples, and
neutral-collector responses remain off-repo with the circle's named Data
Controller. The five grounding kinds (**proof [`P`]**, **type/contract check
[`T`]**, **test [`X`]**, **monitored behavior [`M`]**, and **upstream contract
[`U`]**) are kept strictly distinct from unverified preconditions
(**explicit assumptions [`A`]**) per
[`docs/development/03-claims-and-evidence.md`](../../development/03-claims-and-evidence.md).

---

## 1. Strategic Architecture Call: Strict Stage-1-Caller Foundation (Zero Frozen Creep, Zero Duct Tape)

Round 1 external reviews confirmed two hard boundaries:
1. **No burn-down rewrite and no throwaway privacy/vault duct tape:** Elzoo's
   tested runtime (`assembly/run-engine`, `delivery/room`, `state/event-log`,
   `state/scheduler`, `workflow/approval`, `state/artifact`,
   `integration/object-store`) stays intact, while genuine Stage 1 foundation
   gaps (un-floored vault ciphertext, raw user text persisted in durable
   `EffectIntent` arguments, and policy-neutral 1-of-N human commitment state)
   are solved cleanly at the Piece layer during Cohort A's ~60-day plain-chat
   Baseline Cycles 1–2 runway.
2. **Strict Stage-1-Caller Gate on Milestone 1 (`AGENTS.md` §3 & `docs/capability-model.md`):**
   Every Piece change in Milestone 1 **must** have a direct Stage 1 caller in
   Milestone 2. Any capability whose first caller is Phase 2+—including
   sentence-level rationale streaks, Preset D `ai_cleared` overrides,
   `workflow/wait-for-person` `route_correlated/3` (Stage 1 keeps multi-day
   handoffs outside Runs), 2-level space migrations on `state/memory-record`,
   `integration/search-data`, and `assembly/knowledge-ingest`, `M-of-N`
   dual-control, and `integration/ratahq`—is **moved strictly to Milestone 5
   (`Phase 2+`, frozen behind `02-v1-pilot-wedge.md` §6)**.
3. **Non-Confounding Channel Sequencing (`Cohort A` vs. `Path O` Sovereign Track):**
   Because Baseline Cycle 1 begins immediately in `M0` with zero new software
   on the circle's **already-provisioned incumbent channel (`Path T` Telegram
   or `Path W` WhatsApp Cloud)**, `Path O` (Owned Sovereign PWA, built in
   `M2.5`) is **never** used as an immediate Cohort A lock-in channel (avoiding
   both timeline inversion and app-migration confounding) and keeps its signed
   webhook adapter inside the Consumer Host rather than prematurely admitting a
   single-product protocol Piece into Elzoo. Any later `Path O` cohort (`Cohort
   B`) may start its own 2+2 A/B test only after `M2.5` ships and the circle
   completes at least one human-only announcement cycle on `Path O`.

---

## 2. Architectural Weld: 6 Security Bands × Domain Bounded Contexts × Serialized Port-and-Edge Graph

1. **Macro Shell — Six Downward Dependency Bands:**
   - **Band A (Around — Level 1 Control Desk):** Separate-origin Maintainer &
     Scribe web console (`Cache-Control: no-store`, in-memory tokens,
     idempotent operation-status recovery across reloads).
   - **Band B (Edge — Level 0 Channel Doors & Scheduler Driver):** Pre-auth
     raw-body signature check *before* JSON decode, non-PII `door_id` →
     `{tenant, space_id, circle_id}` routing lookup, transactional inbound
     dedup, channel adapters (`Path T`, `Path W`, and `M2.5` `Path O`), and
     `QuietSteward.SchedulerDriver` driving `Elzoo.Scheduler.tick/2` & `reap/2`.
   - **Band C (Center — Pure Commitment Decision):** Fused pure Cure operators
     (`workflow/provenance-gate` → `workflow/human-commitment`).
   - **Band D (Callables — Reference-Only Tool-Less Intake & Card Layout):**
     `integration/ai-audio` (reference-only intent over bounded pre-fetched
     staging blob), tool-less `integration/ai-text` (`tools: []`, `text_ref`
     staging Need so **zero** user text enters `EffectIntent` arguments), and
     shared `CardLayout` `SVG + PNG` renderer.
   - **Band E (Gate — Server-Enforced Authorization, Scope & Spend Locks):**
     Server-verified human principal + expiring single-use step-up tokens for
     sensitive Control Desk mutations, Scribe-witness / device-signature
     verification, pre-dispatch SQL currency budget reservation, and
     PostgreSQL 19 2-level `Tenant × Space` RLS (`state/tenant-isolation`—
     enforcing the `{tenant, spaces}` scope selected by trusted host routing for
     the non-`BYPASSRLS` app DB role, with Platform SaaS Operator table-owner
     privileges disclosed in the Power Map).
   - **Band F (Foundation — Storage, Versioned Vault, Object Store & Artifacts):**
     `core/*`, `runtime/bounded-call`, `delivery/effect-intent`,
     `state/tenant-isolation`, versioned tenant-scoped `state/retention-erasure`,
     `integration/object-store`, and `state/artifact`.
2. **Micro Flow — Fused Transitions vs. Row-Serialized Hop Boundaries:**
   - **Fused Edges:** Pure Cure transitions executing inside a single scoped DB
     transaction holding `SELECT ... FOR UPDATE` on `quiet_steward_handoffs`,
     advancing monotonic `state_seq + 1`, checking `material_rev`, consuming the
     unique inbound event / timer occurrence, appending to `B-ledger`, and
     queuing transactional outbox work atomically.
   - **Hop Edges:** External webhooks, media downloads, STT/LLM intents, Oban
     workers, and `state/artifact` card renders reconciled via `{handoff_id,
     material_rev, state_seq}` conditional updates (`WHERE material_rev = $2 AND
     state_seq = $3`).

---

## 3. End-to-End Milestone Sequence & Hard Gates

| Milestone | Target Layer | Deliverable | Hard Exit Gate |
| --- | --- | --- | --- |
| **M0** | Research & Cohort A Field | Complete Round 2 external plan review → merge Research PR `#1616` → lock Cohort A's **already-provisioned incumbent channel (`Path T` or `Path W`)** → start Baseline Cycles 1–2 using the unified Neutral-Collector Cycle Sheet (all automation OFF) | `0` open plan blockers; hosted CI green; pre-registered §6 formula & matched reach/return routes signed off |
| **M1** | `balungpisah/elzoo` | Upfront Proposal Issue (`AGENTS.md` §2, with Rule #3 reuse table) + **one focused PR per capability/provider** (`1A`, `1B`, `1C`, `1D`, `1E-1`..`1E-4`), each updating `piece.json`, `README.md`, `registry/catalogue.json` & `LEDGER.md` together | Cure totality/laws + `Cure.Audit` trust-closure + compiler-free consumer ABI test + PG19 non-bypass RLS/reseal tests + canary zero-text-in-intent test + independent review + green `symbolic-check.yml` push on `main` |
| **M2** | Consumer Virtual Office Host | Disjoint `mix elzoo.take` pin refresh (`2A`) + 8-table PG19 2-level RLS/vault/routing/budget/outbox floor (`2B`) + `M3.0` failure-mode prototype walkthrough → frozen `/stewardship/*` API, headless engine, Doors, `SVG + PNG` card & locked-channel rehearsals (`2C`) | Receipt check clean; `mix xref` cycle budget preserved; concurrent claim race, last-unit budget race, canary text purge & 24h outage audio cleanup tests pass; independent review clean |
| **M2.5** | Greenfield Owned Sovereign PWA (`Path O`) | Non-blocking parallel engineering track: Offline-First Collective PWA & signed consumer `Doors.OwnedPwa` bridge (multi-device revocable `ECDSA P-256`/`Ed25519` keys, 13-field canonical signatures, zero-PII VAPID wakeups, `"LAST SYNCHRONIZED Rev M.S"` offline cards) | Cross-runtime WebCrypto→OTP P-256/Ed25519 vectors + real iOS/Android permission-denied, battery-saver, storage-clear & post-cache `T-30h` withdrawal rehearsals green before any Cohort B starts |
| **M3** | Consumer Level 1 Control Desk | Shared UI primitives (`3A`) + lazy-loaded separate-origin Stewardship Console (`< 35 KiB` gzipped route chunk) over Wave 2C's server-enforced step-up & idempotency API (`3B`) | Zero browser-storage secrets; server step-up token required on all 6 sensitive mutations; reload idempotency recovery; WCAG 2.2 AA (contrast, keyboard, focus, ARIA live) |
| **M4** | Cohort A Live 2+2 Evaluation | 2 incumbent-channel Baseline cycles + 2 Quiet Steward cycles measured on the **identical Neutral-Collector Cycle Sheet** (individual votes held off-system by neutral collector until Cycle 4 close) | **Pre-Registered 4-Part Continuation Formula** ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.4 §6; missing data = `:indeterminate`) |
| **M5** | Phase 2 & Phase 3 | Frozen upgrades (`wait-for-person` `route_correlated/3`, `memory-record`/`search-data` 2-level space migration with tombstone/source-namespace quarantine, `knowledge-ingest`/`ai-embedding` chunk refs, `provenance-gate` rationale streaks & Preset D overrides, `M-of-N` approval, 2-person *kas*, Blind Receiving, Stage 2 specialists, `integration/ratahq`, `Sidequest 02`) | **Strictly frozen** unless M4 evaluates to `:pass` across all 4 parts |

---

## 4. Milestone 1 — `balungpisah/elzoo` Stage-1-Caller Foundation (Focused PRs `1A`–`1E`)

### Rule #3 Reuse & Admission Audit (Included in Upfront Proposal Issue)

| Candidate / Need | Existing `ready` Pieces Evaluated | Reuse vs. Focused Change Decision |
| --- | --- | --- |
| **Vaulted Member Handles & Call-Signs** | `state/retention-erasure`, `state/tenant-isolation`, `integration/encryption` | **In-place upgrade (`PR 1A`)**: `retention-erasure` lacks `tenant` RLS and tenant-bound key/entry AAD. Upgrade in-place with versioned `aad_format`/`key_format` preserving existing `"v1_..."` refs. |
| **Zero-Free-Text Tool-Less Slot Extraction** | `integration/ai-text`, `delivery/effect-intent`, `workflow/untrusted-content` | **In-place upgrade (`PR 1B`)**: `ai-text` currently embeds user message text inside durable `EffectIntent` `arguments` (which have no delete/erasure). Add `text_ref` Need resolution mirroring existing `image` `artifacts` Need. |
| **Provenance & Asymmetric Gate** | `workflow/citation`, `workflow/typed-decision`, `workflow/untrusted-content` | **New pure Piece (`PR 1C`: `workflow/provenance-gate`)**: None of the existing Pieces classify field vs. confirmation provenance or enforce *AI may raise, never clear*. Scope strictly to Stage 1 callers (no rationale streaks or Preset D overrides). |
| **1-of-N Human Commitment & Backup Lifecycle** | `workflow/work-item`, `workflow/wait-for-person`, `workflow/approval` | **New pure Piece (`PR 1D`: `workflow/human-commitment`)**: `work-item` is child-Run-only with permanent text; `wait-for-person` is Run-bound pre-named 1-to-1; `approval` is exact-write escrow. Keep `human-commitment` 100% policy-neutral (no venue/gear/acoustic vocabulary). |
| **Staged Voice blobs & Card Storage** | `integration/object-store`, `state/artifact` | **100% Direct Reuse (Zero new storage Piece)**: Reuse `integration/object-store` for 24h staged voice blobs and `state/artifact` for immutable `SVG + PNG` Candlelight cards. |
| **Bounded STT Transcription** | `integration/ai-text`, `delivery/effect-intent`, `runtime/bounded-call` | **New interface + 1 provider (`PR 1E-1` `integration/ai-audio`, `PR 1E-2` `integration/ai-audio-openai`)**: Binary audio (`<= 4 MiB`) cannot fit 65,536-byte `EffectIntent` `arguments`; uses reference-only `staged_audio` Need. |
| **External Chat Channels (`Path T`, `Path W`, `Path O`)** | `integration/webhook-in`, `integration/webhook-out`, `integration/notification`, `delivery/idempotency` | `webhook-in` accepts only `POST /elzoo/v1/messages` plain-text flat JSON (`<= 4096` B, fixed `x-elzoo-*` HMAC) and cannot verify Meta/Telegram headers or inbound media/callbacks; `idempotency` is volatile-only. Admit **`PR 1E-3` `integration/chat-channel`** + focused provider PRs **`PR 1E-4a` `integration/chat-telegram`** / **`PR 1E-4b` `integration/chat-whatsapp-cloud`**. Keep single-product **`Path O` (`Doors.OwnedPwa`)** in the Consumer Host! |
| **Combined Currency Spend Cap** | `workflow/budget`, `domain/quota`, `domain/metering`, `domain/pricing`, `domain/kill-switch` | **Host SQL Ledger (Zero new Piece in M1)**: `budget` is volatile/non-monetary, `quota` is token-only, and `tenant` `kill-switch` halts non-billable reads. Implement atomic pre-dispatch currency reservation in Consumer Wave `2B`. |

---

### PR `1A` — `state/retention-erasure`: Backward-Compatible Tenant Floor & Resumable Reseal
- **Problem Closed:** Existing `elzoo_vault_entries` seal with `aad = ref` and `elzoo_vault_keys` wrap with `wrap_aad = <<version::64, subject::binary>>`; both `RetentionErasure` and `TenantIsolation.transact/4` reject open caller transactions.
- **Exact Design:**
  1. **Schema & Format Columns:** `Migration.install_scoped(prefix)` creates `elzoo_vault_subjects (tenant, subject, state, erased_at, PRIMARY KEY (tenant, subject))`, `elzoo_vault_keys (tenant, subject, version, key_format smallint NOT NULL DEFAULT 2, wrapped, PRIMARY KEY (tenant, subject, version))`, and `elzoo_vault_entries (tenant, ref, subject, key_version, aad_format smallint NOT NULL DEFAULT 2, envelope, PRIMARY KEY (tenant, ref), UNIQUE (tenant, subject, ref))` with composite FK `(tenant, subject, key_version)`, protected by `Elzoo.TenantIsolation.Migration.protect/2` (`tenant_column: "tenant"`, `space_column: nil`).
  2. **Versioned AAD Preserving Opaque `"v1_..."` Refs:**
     - `aad_format = 1`: `entry_aad = ref`; `key_format = 1`: `wrap_aad = <<version::64, subject::binary>>`.
     - `aad_format = 2`: `entry_aad = <<"elzoo.vault.entry.v2", 0, byte_size(tenant)::16, tenant::binary, ref::binary>>`; `key_format = 2`: `wrap_aad = <<"elzoo.vault.key.v2", 0, byte_size(tenant)::16, tenant::binary, version::64, subject::binary>>`.
     - All new writes in `tenant_isolation: true` mode write `aad_format = 2` and `key_format = 2` while keeping `"v1_<22 base64url>"` ref syntax unchanged so existing consumer column validators never break.
  3. **Fenced Upgrade & Resumable Rewrap/Reseal (`Migration.upgrade_tenant_floor/4` & `reseal_legacy_batch/3`):**
     - Accepts an explicit trusted `subject -> tenant` ownership mapping query/table (refusing upgrade if any subject is unmapped or maps to $>1$ tenant, preserving `'erased'` tombstones that have zero keys/entries, and checking required historical KEK versions upfront).
     - Legacy rows initially carry `aad_format = 1, key_format = 1` under the new `tenant` RLS policy so existing ciphertext remains readable immediately.
     - `reseal_legacy_batch(vault, tenant, batch_size)` locks each active subject `FOR UPDATE` (preserving the exact `subjects -> entries -> keys` lock order of `put`/`erase`), rewraps keys to `key_format = 2` and reseals entries to `aad_format = 2` in place without changing `ref`. Once `count(aad_format = 1 OR key_format = 1) == 0`, `enforce_v2_only: true` rejects format `1`.
  4. **Single Transaction Owner & Full Table Verification:**
     - Scoped `put(v, tenant, subject, plaintext)`, `fetch(v, tenant, ref)`, `erase(v, tenant, subject)`, and `status(v, tenant, subject)` verify `not v.repo.in_transaction?()` once, then execute inside **one** `Elzoo.TenantIsolation.transact(v.repo, %{tenant: tenant}, fn -> ... end)` (checking `read_committed?` inside that transaction without nested `repo.transact`). Unscoped `new/1` (`tenant_isolation: false`) keeps 3-arg `put/3` untouched.
     - `Migration.verify_scoped(repo, prefix)` calls `Elzoo.TenantIsolation.verify(repo, table, prefix: prefix, tenant_column: "tenant", space_column: nil)` across **all three** vault tables.
  5. **Grounding (`Test [X]`):** Legacy-read pre/post reseal, same `subject` ID in two tenants, cross-tenant key swap (`:unavailable`), cross-tenant entry swap (`:invalid`), interrupted reseal resume, and concurrent `put/4` vs. `erase/3` under non-`BYPASSRLS` app role.

### PR `1B` — `integration/ai-text`: Reference-Bearing `text_ref` Staging Need (Zero User Text in Durable Intents)
- **Problem Closed:** `AiText.admission/2` returns canonical request JSON containing user message text as durable `EffectIntent` `arguments`, which `EffectIntent` retains without deletion or tenant RLS.
- **Exact Design (Amendment 3, Mirroring Image `artifacts` Need):**
  - Allow user `parts` to carry `{"type": "text_ref", "staging": {"id": ref_id, "sha256": hex_sha256, "byte_size": 1..65_536}}` when `Config` declares `staged_texts: one_arity_need`.
  - Canonical `EffectIntent` `arguments` store **only** the `staging` reference descriptor (`id`, `sha256`, `byte_size`), model/schema options, and static system prompt—**zero dynamic member chat or transcript bytes ever enter `EffectIntent`, its SQL Store, outcomes, errors, or telemetry**.
  - At `admission/2` and inside `Adapter.send_effect/1` (just before `translate/2` and before credential resolution), `ai-text` calls `staged_texts.(%{id: ref_id, tenant: c.tenant})`, requiring `{:ok, %{id: ^ref_id, bytes: bytes}}` with `byte_size(bytes) == byte_size`, `String.valid?(bytes)`, and `SHA-256(bytes) == sha256`. Missing, expired, consented-revoked, or hash-mismatched content returns attested no-send `input_unavailable`.
  - **Grounding (`Test [X]`):** Conformance kit scenarios for valid `text_ref`, expired/purged `text_ref` at dispatch (`input_unavailable`, attested `not_dispatched`), SHA-256 mismatch, and a **canary scan test** confirming zero canary bytes in the `EffectIntent` Store after completion, failure, and crash recovery.

### PR `1C` — `workflow/provenance-gate`: Minimal Stage 1 Provenance & Asymmetric Gate
- **Scope Trimmed to Stage 1 Callers Only:** Zero rationale-streak or Preset D override functions (deferred to `M5`).
- **ABI & Domain (`docs/cure-notes.md`):**
  - `provenance_gate.cure` (`@total true @reducible` on all decision functions):
    - `type Provenance = HumanEntered | ComputedFromHuman | SystemRecorded | AiExtractedHumanConfirmed | AiInferred`
    - `type Epistemic = Reported | Observed | Verified | Disputed | Corrected`
    - `type GateKind = DeterministicRule | AdvisoryFlag`
    - `check_gate(DeterministicRule(), p)` permits `HumanEntered() | ComputedFromHuman() | SystemRecorded()` and refuses `AiExtractedHumanConfirmed() | AiInferred()` with `Refused(AiCannotClear())`. `check_gate(AdvisoryFlag(), _)` permits all five tags as non-clearing flags.
    - `confirm_draft(draft_prov, actor_verified: Bool, witness_valid: Bool)` returns `Allowed(CommitmentEvent(HumanEntered()), SlotPayload(AiExtractedHumanConfirmed()))` iff `actor_verified == True()` (direct) or `witness_valid == True()` (witnessed), else `Refused(UnverifiedConfirmation())`.
  - **Grounding:** *Proof (`P`):* Cure laws `ai_never_clears_deterministic_rule` and `unverified_confirm_never_allows`; `Cure.Audit` trust-closure + zero-axiom/zero-hole check. *Test (`X`):* Compiler-free consumer ABI probe, Elixir enum/UTF-8 boundary tests, and compile-failure negative controls.

### PR `1D` — `workflow/human-commitment`: Policy-Neutral 1-of-N Commitment State Machine
- **Policy-Neutral Design:** Contains zero venue, gear, or acoustic domain strings—parameterized strictly over generic phases, occupancy, and supplied `Bool` facts.
- **Algebraic State (`human_commitment.cure`, `@total true @reducible`):**
  - `Phase = Draft | Invited | Claimed | ScaledDown | BackupActive | Completed | Cancelled`
  - `Occupancy = Unoccupied | DirectHeld | WitnessedHeld`
  - `FallbackReason = NoFallback | UnclaimedAtCutoff | LateWithdrawal | LateMaterialShift | EventNightUnfilled`
  - `Effect = NoEffect | PublishCard | ReopenInvitePrompt | RepromptNewRevision | AlertMaintainerUndelivered | AlertFallback | NotifyOfflineHolders | NotifyNeutralDispute`
- **Guard Precedence (Evaluated Strictly Top-to-Bottom on Every Command):**
  1. **Terminal Guard:** If `phase in {Completed, Cancelled}`, return `Refused(TerminalPhase)` (state unchanged, `[]` effects).
  2. **Exact Material-Revision Guard:** If supplied `rev_matches == False()`, return `Refused(StaleRevision)` (state unchanged, `[]` effects).
  3. **Attestation Guard (for `ClaimSteward` / `ClaimBackup`):** Direct requires `actor_verified == True()`; Witnessed requires `scribe_authorized == True() and scribe_distinct == True()`, else `Refused(InvalidAttestation)`.
  4. **Role-Disjointness Guard:** Steward and Backup may never resolve to the same member (`distinct_from_other_role == True()`, else `Refused(DuplicateRoleHolder)`).
  5. **Effective Cutoff Synchronization:** Before transition dispatch, `cutoff_now = or(state.cutoff_passed, supplied_clock_past_cutoff)` so a late clock past cutoff takes effect immediately even if `CutoffTick` has not fired yet.
- **Complete Command × Phase Transition Table (After Guards 1–5 Pass):**

| Command | Admitted Phase(s) & Extra Preconditions | Next Phase & State Mutation | `material_rev` / `state_seq` | Emitted Effects |
| --- | --- | --- | --- | --- |
| `OpenInvite` | `Draft` (`cutoff_now == False`) | `Invited`, `sufficient_delivery = False` | `rev` unchanged / `seq + 1` | `[PublishCard]` |
| `RecordDeliveryQuorum` | `Invited \| Claimed` | Same phase, `sufficient_delivery = True` | `rev` unchanged / `seq + 1` | `[]` |
| `ClaimSteward` (pre-cutoff) | `Invited` & `cutoff_now == False` | `Claimed`, `steward = Occupied`, `fallback = NoFallback` | `rev` unchanged / `seq + 1` | `[PublishCard]` |
| `ClaimSteward` (post-cutoff volunteer / replacement) | `Invited \| ScaledDown` & `cutoff_now == True` & `offline_notice_committed == True` *(else `Refused(MissingOfflineNotice)`)* | `Claimed`, `steward = Occupied`, `cutoff_passed = True`, `fallback = NoFallback` | `rev` unchanged / `seq + 1` | `[PublishCard, NotifyOfflineHolders]` |
| `ClaimBackup` | `Invited \| Claimed \| ScaledDown` | Same phase, `backup = Occupied` | `rev` unchanged / `seq + 1` | `[PublishCard]` if `Claimed`, else `[]` |
| `WithdrawSteward` (pre-cutoff) | `Claimed` & `cutoff_now == False` | `Invited`, `steward = Unoccupied` (`backup` kept) | `rev` unchanged / `seq + 1` | `[PublishCard, ReopenInvitePrompt]` |
| `WithdrawSteward` (post-cutoff) | `Claimed` & `cutoff_now == True` | `ScaledDown`, `steward = Unoccupied`, `cutoff_passed = True`, `fallback = LateWithdrawal` (`backup` kept for optional promotion) | `rev` unchanged / `seq + 1` | `[PublishCard, AlertFallback]` |
| `PromoteBackupPostWithdrawal` | `ScaledDown` & `backup != Unoccupied` & `offline_notice_committed == True` *(else `Refused`)* | `Claimed`, `steward = state.backup`, `backup = Unoccupied`, `fallback = NoFallback` | `rev` unchanged / `seq + 1` | `[PublishCard, NotifyOfflineHolders]` |
| `WithdrawBackup` | `Invited \| Claimed \| ScaledDown \| BackupActive` & `backup != Unoccupied` | Same phase (or `ScaledDown(EventNightUnfilled)` if `BackupActive`), `backup = Unoccupied` | `rev` unchanged / `seq + 1` | `[PublishCard]` |
| `CutoffTick` (undelivered) | `Invited` & `sufficient_delivery == False` | `Invited`, `cutoff_passed = True` | `rev` unchanged / `seq + 1` | `[AlertMaintainerUndelivered]` |
| `CutoffTick` (delivered, unclaimed) | `Invited` & `sufficient_delivery == True` | `ScaledDown`, `cutoff_passed = True`, `fallback = UnclaimedAtCutoff` | `rev` unchanged / `seq + 1` | `[PublishCard, AlertFallback]` |
| `CutoffTick` (already claimed) | `Claimed` | `Claimed`, `cutoff_passed = True` | `rev` unchanged / `seq + 1` | `[]` |
| `MaterialShift` (new cutoff in future) | `Invited \| Claimed \| ScaledDown` & `new_cutoff_passed == False` | `Invited`, `sufficient_delivery = False`, `cutoff_passed = False`, `steward = Unoccupied`, `backup = Unoccupied`, `fallback = NoFallback` | **`rev + 1`** / `seq + 1` | `[PublishCard, RepromptNewRevision]` |
| `MaterialShift` (inside new cutoff) | `Invited \| Claimed \| ScaledDown` & `new_cutoff_passed == True` | `ScaledDown`, `sufficient_delivery = False`, `cutoff_passed = True`, `steward = Unoccupied`, `backup = Unoccupied`, `fallback = LateMaterialShift` | **`rev + 1`** / `seq + 1` | `[PublishCard, AlertFallback]` |
| `ReportEventNightNoShow` | `Claimed` | If `backup != Unoccupied`: `BackupActive`, `steward = state.backup`, `backup = Unoccupied`, `[PublishCard]`; else: `ScaledDown`, `steward = Unoccupied`, `fallback = EventNightUnfilled`, `[PublishCard, AlertFallback]` | `rev` unchanged / `seq + 1` | See left |
| `RaiseDispute` | `Invited \| Claimed \| ScaledDown \| BackupActive` | Same phase & occupancy, `disputed = True` | `rev` unchanged / `seq + 1` | `[NotifyNeutralDispute]` |
| `CompleteHandoff` | `Claimed \| BackupActive \| ScaledDown` | `Completed` | `rev` unchanged / `seq + 1` | `[]` |
| `CancelHandoff` | Any non-terminal phase | `Cancelled` | `rev` unchanged / `seq + 1` | `[PublishCard]` |

- **Selected Cure Laws (`Proof [P]`, `@total true`, Compile-Probed Against Normalizer Limits):**
  1. `stale_revision_always_refuses_first`: For every non-terminal `state` and command with `rev_matches == False()`, `step` returns `Refused(StaleRevision)` with identical state and `[]` effects (explicitly taking precedence over `CutoffTick`).
  2. `silence_and_cutoff_never_occupy`: `OpenInvite`, `RecordDeliveryQuorum`, and `CutoffTick` never change `steward` or `backup` from `Unoccupied()` to occupied, and `CutoffTick` from `Invited()` never enters `BackupActive()`.
  3. `undelivered_cutoff_stays_invited`: When `phase == Invited()`, `rev_matches == True()`, and `sufficient_delivery == False()`, `CutoffTick` preserves `phase == Invited()` and emits `AlertMaintainerUndelivered()`.
  4. `witness_requires_authorized_distinct_scribe`: Witnessed `ClaimSteward` or `ClaimBackup` with `and(scribe_authorized, scribe_distinct) == False()` returns `Refused(InvalidAttestation)`.
  5. `post_cutoff_reclaim_requires_offline_notice`: `ClaimSteward` or `PromoteBackupPostWithdrawal` with `cutoff_now == True()` and `offline_notice_committed == False()` never enters `Claimed()`.
  6. `material_shift_resets_delivery_and_claims`: `MaterialShift` always sets `sufficient_delivery == False()`, `steward == Unoccupied()`, and `backup == Unoccupied()`.
  7. `dispute_non_interference`: For any state `s` and `cmd in {CutoffTick, CompleteHandoff}`, `phase_of(step(set_disputed(s), cmd)) == phase_of(step(s, cmd))` (`Equivalent(Phase, ...)`).
- **Complete Reachable-State Graph Check (`Test [X]`):** Exhaustive BFS over all reachable `(phase, sufficient_delivery, cutoff_passed, steward, backup, disputed, fallback)` states (<= 2,520 states) + full 8-step trace (`Draft -> OpenInvite -> RecordDeliveryQuorum -> ClaimSteward -> ClaimBackup -> CutoffTick -> WithdrawSteward -> PromoteBackupPostWithdrawal -> CompleteHandoff`) + separate compiler-free consumer ABI test + `Cure.Audit.TrustClosure.expand/3` audit (zero axioms, zero holes, zero opaque/unresolved definitions).

### PRs `1E-1`..`1E-4` — Two-Step Audio & Channel Provider Pieces (One Focused PR Each)
- **PR `1E-1` (`integration/ai-audio`) & PR `1E-2` (`integration/ai-audio-openai`):**
  - Canonical `EffectIntent` `arguments` (`<= 512` B, well inside the 65,536-byte `EffectIntent` cap) carry `{audio_staging_id, sha256, byte_size, mime_type, language_hint}` only—resolved just before HTTP dispatch via an injected `staged_audio` Need.
  - Local pre-intent checks validate `byte_size in 1..4_194_304` and **magic-byte container signatures** (`OggS`, `ID3`/MPEG frame sync, ISO-BMFF `ftyp`, `RIFF....WAVE`, WebM EBML); duration (`<= 120_000 ms`) is enforced via provider timeout/response bounds and recorded honestly as an `Upstream contract (U)` / `Assumption (A)` prior to decode rather than claiming pre-intent codec parsing.
- **PR `1E-3` (`integration/chat-channel`) + PR `1E-4a` (`integration/chat-telegram`) / PR `1E-4b` (`integration/chat-whatsapp-cloud`):**
  - Each provider declares `capabilities/0` (`%{group_posts: bool, outside_window_templates: bool, per_recipient_delivery_receipts: bool, inline_callbacks: bool}`) and returns `{:error, :unsupported_operation}` for undeclared calls.
  - Channel `fetch_media_bounded/3` runs under channel credentials, `integration/egress-policy`, and a streaming byte accumulator that aborts immediately if chunked body bytes exceed `max_audio_bytes`.
  - `chat-telegram` requires constant-time `X-Telegram-Bot-Api-Secret-Token` verification, addressed/reply-to message extraction, and compact `<= 64`-byte opaque server-resolved `callback_data` tokens.
  - `chat-whatsapp-cloud` verifies `X-Hub-Signature-256` over the **unread raw body** before JSON decode, distinguishes `sent | delivered | read | failed` + `131049` nondelivery in `statuses[]`, and uses approved Utility templates (or Human Relay forwarding) outside the 24h customer-service window.

---

## 5. Milestone 2 — Consumer Virtual Office Host: Storage Floor, Crash-Safe Purge & Headless Engine

### Wave 2A — Disjoint Elzoo Copy Refresh
- Strictly disjoint PR copying the green `symbolic-check.yml` push commit from `elzoo` `main` (`docs/consuming.md`), aligning Mix provider pins, running `Migration.upgrade_tenant_floor` + `reseal_legacy_batch` on any existing vault tables, verifying receipt hashes, and running all copied unit & PG19 suites.

### Wave 2B — Eight-Table PostgreSQL 19 Schema, Non-PII Routing Directory, Pre-Dispatch Budget & Write-Ahead Audio Cleanup
1. **Two Pre-Auth Non-PII Routing Tables (`public` schema, read-only to App Role, zero personal data):**
   - `public.quiet_steward_route_directory (door_id PRIMARY KEY, tenant, space_id, circle_id, channel_path, status)` — allows pre-auth Doors to resolve `{tenant, space_id}` before entering `Elzoo.TenantIsolation.transact/4`.
   - `public.quiet_steward_active_scopes (circle_id PRIMARY KEY, tenant, space_id, status)` — allows `SchedulerDriver` and `IntakeSweeper` to enumerate active scopes cleanly without `BYPASSRLS`.
2. **Eight Scoped Operational Tables (`Elzoo.TenantIsolation.Migration.protect/2` with `tenant_column: "tenant"`, `space_column: "space_id"`, boot-checked via `Elzoo.TenantIsolation.verify/3` as non-`BYPASSRLS` App Role):**
   - **Table 1 — `quiet_steward_circles`:**
     - `status IN ('setup', 'active', 'closing', 'closed')`, `channel_path IN ('telegram', 'whatsapp', 'owned_pwa')` (with a `BEFORE UPDATE` trigger forbidding `channel_path` changes once `status <> 'setup'`), **`maintainer_1_member_id <> maintainer_2_member_id`** (two distinct active FK members—never array duplicates!), `data_controller_member_id`, **`neutral_collector_member_id <> builder_member_id`** (same `member_id` namespace, plus `neutral_collector_principal_id <> builder_principal_id`), `power_map_json` (all 6 required layers), `clean_exit_procedure_version`, `rehearsal_1..4_passed_at_ms`, `pre_wedge_review_ack_at_ms`.
   - **Table 2 — `quiet_steward_members`:**
     - **Vaulted PII:** Both `call_sign_vault_ref` and `handle_vault_ref` are stored in tenant-floored `state/retention-erasure` under circle-scoped subject `circle:<circle_id>:member:<member_id>` (**zero plaintext names or phone numbers in operational SQL!**). Stores circle-keyed `handle_lookup_hmac`, `auth_epoch bigint >= 1`, `individual_opt_in_at_ms`, `rebound_out_of_band_at_ms`, `rebound_by_maintainer_id`, `is_scribe`, `is_relay`, `needs_spoken_readback`, `shared_device_only`.
   - **Table 3 — `quiet_steward_handoffs` (Current Projection, Locked `FOR UPDATE` on Transitions):**
     - `{handoff_id, material_rev, state_seq, event_start_ms, cutoff_at_ms, time_window_code, venue_id, venue_label_vault_ref, gear_spec_code, gear_pickup_code, phase, sufficient_delivery, cutoff_passed, steward_member_id, steward_attestation, backup_member_id, backup_attestation, disputed, fallback_reason, current_card_artifact_id, current_card_version, last_receipt_sha256}`.
   - **Table 4 — `quiet_steward_ledger_events` (`B-ledger`, Append-Only `SELECT, INSERT`):**
     - `schema_version = 1`, `UNIQUE (tenant, space_id, handoff_id, event_seq)`: `{event_seq, command_kind, material_rev, state_seq, actor_kind, actor_member_id, attested_for_member_id, ask_id, shown_slots_json, field_provenance_map_json, decision_provenance, epistemic_state, fallback_reason, prev_receipt_sha256, receipt_sha256}` (canonical RFC 8785 JCS SHA-256). No cross-handoff per-member reliability view or endpoint exists.
   - **Table 5 — `quiet_steward_delivery_receipts`:**
     - `{handoff_id, material_rev, recipient_member_id, channel_kind, delivery_state ('queued'|'sent'|'delivered'|'failed_131049'|'failed_permanent'|'unknown'), relay_forwarded_at_ms, updated_at_ms}` — drives the deterministic per-channel `sufficient_delivery` quorum rule.
   - **Table 6 — `quiet_steward_inbound_dedup` & `quiet_steward_outbox`:**
     - Atomic `UNIQUE (tenant, space_id, source, external_event_id)` deduplication + transactional outbox rows committed inside the exact same `FOR UPDATE` handoff transaction.
   - **Table 7 — `quiet_steward_intake_staging` (Write-Ahead Audio & Ephemeral Text Cleanup):**
     - Inserted in `state = 'uploading'` with unique `audio_object_key`, random per-intake 32-byte `ephemeral_key`, and `expires_at_ms <= received_at_ms + 86_400_000` **before** `Elzoo.ObjectStore.put/4`.
     - All reads enforce `WHERE state = 'ready' AND expires_at_ms > $now_ms`.
     - On STT finish/error, confirm, `2. Fix`, withdrawal, supersession, or expiry: **Step A** zeroes `ephemeral_key`, `transcript_ciphertext`, and `draft_slots_json` and sets `state = 'purging_audio'`; **Step B** deletes the object via `Elzoo.ObjectStore.delete/3` (reconciling uncertain uploads via `head/3`); **Step C** `DELETE`s the content-free `purging_audio` row **only after** physical deletion is `committed`/`absent`. Paired with a 1-day bucket lifecycle rule on `intake/`, minute `IntakeSweeper` prefix reconciliation, and a `Monitor (M)` alert if any `purging_audio` row exceeds `expires_at_ms + 300_000`.
   - **Table 8 — `quiet_steward_budget_ledger` & `quiet_steward_cycle_metrics`:**
     - **Pre-dispatch currency reservation:** Locks `(circle_id, billing_month_local)` `FOR UPDATE` and reserves conservative max cost (`stt` + `llm_slot_extract` + `whatsapp_template` under explicit `currency_code` and `tariff_version`) *before* dispatch; holds reservations on `:unknown` timeouts; fails closed on unpriced operations; keeps cutoffs, `/receipt`, current card reads, and **free out-of-band Maintainer alerts** live at zero balance.
     - **Sealed post-Cycle-4 metrics:** Stores `{arm, cycle_number, intended_handoffs, completed_handoffs, voluntary_scale_downs, involuntary_scale_downs, missed_handoffs, steward_min, backup_min, scribe_min, relay_min, maintainer_min, reconciliation_lag_hours, llm_call_count, collector_responses_complete, resolved_stops, unresolved_stops, continue_majority_at_close, report_complete}`—populated from the unified Neutral-Collector Cycle Sheet after Cycle 4 so individual steward votes remain off-system during Cycles 1–4.

### Wave 2C — `M3.0` Prototype Walkthrough First → Frozen `/stewardship/*` API, Headless Engine, Card Layout & Rehearsals
1. **Design & Failure-Mode Walkthrough Before API Freeze (`M3.0` → Wave 2C):**
   - Walk through interactive dark/light prototypes covering both happy paths and 7 failure states (`stale_revision`, `session_expired` reload recovery, `unknown_commit` status polling, `readiness_denied`, private `STOP`, witnessed `2. Fix` loop, and spend-cap/channel outage) *before* freezing `/v1/office/spaces/:space_id/stewardship/*`.
2. **Server-Enforced `/v1/office/spaces/:space_id/stewardship/*` Contract:**
   - Every endpoint rejects `:agent`/Door tokens (`principal.kind == :human` required), sets `Cache-Control: no-store`, and accepts `Idempotency-Key` + `GET .../operations/:op_id` so an in-memory session reload after an ambiguous network drop reconciles the exact committed/pending result.
   - Six sensitive mutations (`POST .../activate`, `POST .../members/:id/rebind`, `POST .../prompts/:id/approve`, `POST .../handoffs/:id/witness-confirm`, `POST .../handoffs/:id/material-shift`, `POST .../clean-exit`) require a server-issued, single-use, 300s **Step-Up Challenge Token** (`POST .../challenges`) bound to `{tenant, space_id, actor_id, role, auth_epoch, operation, payload_sha256, material_rev, state_seq}`, plus server-side verification of all 6 Pre-Launch Conditions on `/activate` and out-of-band notification to the second maintainer.
3. **Tool-Less `SlotExtractor` (`UntrustedContent.decode/1` → `render/1` + `text_ref`):**
   - Wraps staged transcript/chat text via `Elzoo.UntrustedContent.decode/1` and `render/1` inside the `staged_texts` Need and calls `Elzoo.AiText` with `tools: []` and closed JSON Schema.
4. **Shared `CardLayout` & Conditional `SVG + PNG` Publication:**
   - Single `CardLayout` (`renderer_version: 1`) generates escaped `SVG`, print view, and rasterized `PNG` containing `{circle_label, local_event_datetime, timezone, venue_label, "Rev M.S", generated_at_iso, short_lookup_code, steward_call_sign, backup_call_sign, gear_spec_code, gear_pickup_code, scribe_call_sign, validity_notice}`.
   - Sanitizes display labels against accidental contact leaks (refusing digit runs $\ge 7$, `@`, URLs, and markup), tests multilingual Latin/Indonesian/Javanese transliteration glyph rendering and decoded PNG pixels, and updates `quiet_steward_handoffs` card pointers **only** `WHERE material_rev = $rev AND state_seq = $seq`.
5. **Restartable `CleanExit` (`active → closing → closed`) vs. Individual `STOP`:**
   - **Individual `STOP`:** Increments member `auth_epoch`, purges active drafts/subscriptions, shreds `circle:<circle_id>:member:<member_id>` in `state/retention-erasure` (leaving other circles intact), and alerts `neutral_collector` + `data_controller`.
   - **Circle `CleanExit`:** Transitions `active → closing` (fencing all intake, timers, intents, and card writes), exports one minimal plain-text handoff summary for the Scribe while vault keys exist, drains Oban/scheduler items, purges staging + `ObjectStore` `intake/`, runs `Elzoo.Artifact.delete_all/4` + `sweep_unrecorded/4` (retrying across `staging_ttl_ms` if `complete: false`), destroys circle HMAC keys & `Path O` device/push records, shreds all circle vault subjects, runs a narrow audited `SECURITY DEFINER` row purge for closed circle operational tables, transitions `closing → closed`, and emits an honest **Exit Receipt** listing per-store status and non-recallable residuals (backup KEK rotation window, unreachable offline devices, forwarded chat PNGs, external vendor logs).

---

## 6. Milestone 2.5 — Parallel Sovereign PWA Track (`Path O`, Non-Blocking & Non-Confounding)

Built in the greenfield repository and bridged via consumer `Doors.OwnedPwa` (eligible for future Cohort B trials only after 1 human-only announcement cycle on `Path O`):

1. **Multi-Device Revocable Key Lifecycle (`quiet_steward_member_devices`):**
   - `1..3` active devices per member (`status IN ('active', 'revoked')`), enrolled via single-use 15-minute QR token + challenge-response proof-of-possession (`ECDSA P-256` [`ES256`] universal primary; `Ed25519` supported).
   - Out-of-band maintainer recovery issues a replacement device enrollment immediately on lost phone / cleared IndexedDB while revoking the lost `device_id`; member-wide `auth_epoch + 1` revokes all devices simultaneously.
   - Cross-runtime browser WebCrypto (`raw r||s` 64-byte P1363) → OTP ASN.1 DER `:crypto.verify(:ecdsa, :sha256, ...)` and `:eddsa` test vectors checked in CI.
2. **13-Field Domain-Separated Canonical Signatures & Mandatory Shared-Account Witnessing:**
   - Every signed action binds `("elzoo.quiet-steward.device-attest.v1", purpose, audience, tenant, circle_id, handoff_id, material_rev, state_seq, ask_id, actor_member_id, actor_device_id, actor_auth_epoch, target_member_id, role, slots_sha256, challenge_nonce)`—kept strictly separate from service webhook HMACs.
   - Members with `needs_spoken_readback` or `shared_device_only` **cannot** submit `direct_confirm`; the server requires `scribe_witness_confirm` from a distinct active Scribe and posts a visible witnessed-attribution receipt to the circle feed.
3. **Honest Offline Freshness & Mobile Push Realities:**
   - Requires browser PWA Add-to-Home-Screen (`display: standalone`) + notification permission on iOS for Web Push (`userVisibleOnly: true`, `pushsubscriptionchange` renewal, `410 Gone` cleanup, foreground catch-up on app open).
   - VAPID payloads carry only an expiring opaque wake handle (`delivery_fetch_ack` recorded distinctly from visible card render and human confirmation, with push relay endpoint/timing metadata disclosed in the Power Map).
   - Atomic app-shell + verified card caching in `CacheStorage`, labeled **`"LAST SYNCHRONIZED: Rev M.S at <generated_at> — Offline device cannot observe newer withdrawals; check with Scribe if >24h old"`**, paired with paper/Scribe fallback from Cycle 1.

---

## 7. Milestone 3 — Separate-Origin Level 1 Control Desk Over Frozen APIs

1. **Security, Reload Resilience & Numeric Performance Budgets:**
   - Served on a dedicated Level 1 console origin/path separated from any `Path O` offline Service Worker, with `Cache-Control: no-store` and `MemoryStorage`-only session tokens.
   - Pending mutations persist only a non-secret `{op_id, idempotency_key}` handle in memory/URL state; after token expiry or page reload, re-authenticating queries `GET .../operations/:op_id` before allowing re-submission.
   - Lazy-loaded `/office/stewardship` route chunk budgeted at **`< 35 KiB` gzipped** (keeping eager host shell JS well below `< 248,951 B` gzipped), tested for WCAG 2.2 AA contrast, full keyboard navigation, modal focus management, and ARIA live announcements.
2. **Five Panes Backed by Server Gates:**
   - **6-Condition Pre-Launch Readiness Bar** (server-enforced `/activate`, including pre-wedge complexity ack & locked-channel rehearsal receipts).
   - **Mother Thread & `Rev M.S` Timeline** (step-up-gated Scribe Clay approval, Steward/Backup provenance pills, non-blocking *Tabayyun* dispute banner).
   - **Contact-Free Candlelight `SVG + PNG` Preview & A4 Print Drawer** (plus 1-click Scribe plain-text fallback).
   - **Guided 2-Step Verified Roll-Call & Elder Witness Desk** (never single-click; requires step-up challenge confirmation and notifies second maintainer).
   - **Post-Cycle-4 Sealed A/B Evaluator, Budget Meter & Restartable Clean-Exit Drawer** (displays live spend reservations; keeps Cycle 1–4 private votes off-system until neutral-collector closeout).

---

## 8. Adversarial Verification, Race Harnesses & Pre-Launch Rehearsals

1. **Milestone 1 Piece Proofs & Adversarial Tests:**
   - Cure totality + selected algebraic laws (`Proof [P]`), `Cure.Audit.TrustClosure` checks (zero axioms/holes/opaques), compiler-free consumer ABI tests, compile-failure negative controls, and exhaustive reachable-state BFS (`<= 2,520` states) + 8-step lifecycle trace on `workflow/human-commitment`.
   - PG19 non-`BYPASSRLS` vault upgrade/reseal/swap/erase-race suite (`PR 1A`) and `EffectIntent` canary zero-text scan (`PR 1B`).
2. **Milestone 2 Concurrency, Crash & Rehearsal Suite (Synthetic Roles-Only Fixtures):**
   - **Race 1 — Two Simultaneous Claimants & Simultaneous `CutoffTick` on `Rev 1.0`:** Verify `SELECT ... FOR UPDATE` + `state_seq` admits exactly one winner and one ordered ledger sequence (`--repeat-until-failure 5`).
   - **Race 2 — Two Concurrent Billable Workers on Last Budget Unit + Month-End Billed Timeout:** Verify pre-dispatch reservation blocks overspend, holds `:unknown` timeout reservations across month-end, and still serves `/receipt`, `Rev M.S` cards, and free Maintainer alerts.
   - **Crash 3 — 24h Audio Outage & Late-Upload Reconciliation:** Simulate worker timeout during `ObjectStore.put` (upload lands late) and sweeper outage spanning the 24h deadline → verify SQL `expires_at_ms` blocks reads immediately at 24h00m00s and `purging_audio` tombstone + prefix sweep physically deletes the late blob on recovery with zero canary bytes anywhere in PG19.
   - **Rehearsals 1–4 on Cohort A's Locked Channel (`Path T` or `Path W`):** (1) Outage + post-print `T-30h` withdrawal (`Rev 1.2 -> Rev 1.3` scale-down & replacement-with-offline-notice), (2) `T-7d` → claim → provisional card → `T-24h` refresh + undelivered-quorum/`131049` → free Maintainer alert, (3) conflicting gear pickup updates, and (4) elder misheard voice note → `2. Fix` → Scribe spoken read-aloud (`witnessed_by` / `attested_for`) + immediate audio deletion. *(For `M2.5` `Path O`, additionally run real iOS/Android device rehearsals covering denied push permissions, OEM battery throttling, cleared IndexedDB recovery, and stale offline `Rev 1.2` card warning.)*
