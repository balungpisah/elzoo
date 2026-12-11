# Master Implementation Plan: Surgical Elzoo Foundation, Stage 1 Quiet Steward Engine, Owned Sovereign PWA Channel & Level 1 UI

Status: Pre-execution engineering plan (**v0.1**, 2026-12-11 — Staged for
two-round independent cold-read review prior to writing production code).
Implements the frozen conceptual architecture ([`01-conceptual-model.md`](01-conceptual-model.md))
and authoritative Stage 1 build specification ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)
v0.2) without throwaway consumer duct tape and without a risky burn-down
rewrite of Elzoo.

**Public repository hygiene & grounding note:** This document is strictly
roles-only (`AGENTS.md` §3)—naming exact Elzoo catalogue paths while describing
the consuming Virtual Office host and greenfield Owned Sovereign Channel
service (`Path O`) through clean architectural roles and portable SQL/HTTP/PWA
contracts. Grounding kinds (**proof**, **type check**, **test**, **monitor**,
**upstream contract**, and **assumption**) are kept strictly distinct
(`AGENTS.md` §4).

---

## 1. Strategic Architecture Call: Surgical Foundation Upgrade (Zero Duct Tape, Zero Burn-Down Rewrite)

Two extreme build strategies were evaluated and rejected:

- **Rejected Extreme A — Burn-down rewrite / universal mega-Piece:** Tearing
  down Elzoo's tested runtime (`assembly/run-engine`, `state/event-log`,
  `state/scheduler`, `workflow/approval`) or merging `work-item`,
  `wait-for-person`, and `approval` into one mega-Piece violates
  [`docs/capability-model.md`](../../capability-model.md) and discards solved
  crash-recovery, lease-fencing, and exact-write escrow invariants.
- **Rejected Extreme B — Throwaway consumer duct tape:** Leaving known database
  floor gaps (un-floored vault tables, single-level memory/search RLS, raw
  chunk text in un-floored effect intents, multi-ask `:ambiguous_ask` collisions)
  patched only inside ad-hoc app glue creates permanent technical debt.

**Adopted Path — Surgical Foundation Upgrade During Baseline Cycles 1–2:**
Because [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) §6 begins with **two
monthly cycles of plain pinned-chat Baseline (requiring zero software)**, we
use that ~60-day runway to build the **exact Stage 1 foundation Pieces
properly inside Elzoo** (Milestone 1), assemble the **headless Stage 1 Quiet
Steward engine** cleanly in the Consumer Virtual Office Host (Milestone 2) plus
an optional **greenfield Owned Sovereign Collective PWA Channel (`Path O`)**
(Milestone 2.5), and design the **Level 1 Virtual Office UI from scratch** over
frozen APIs (Milestone 3)—while keeping **100% of Phase 2+ enterprise/village
presets, Stage 2 multi-agent networks, and Phase 3 `RataHQ` / `Sidequest 02`
strictly frozen** until Milestone 4 passes the **Full 4-Part Continuation Rule**.

---

## 2. Architectural Weld: 6 Security Bands × Domain Bounded Contexts × Bounded Port-and-Edge Graph

Growing complexity stays simple and auditable by stacking three complementary
architectural patterns at distinct zoom levels:

1. **Macro Shell — Six Downward Dependency & Security Bands:**
   - **Band A (Around — Level 1 Console & Ops):** Maintainer/Scribe web
     workspace, Candlelight preview/print, Roll-Call desk, A/B metrics, Ops.
   - **Band B (Edge — Level 0 Channel Doors & Durable Timers):** Inbound
     webhook signature verification *before* JSON decode, deduplication,
     outbound channel adapters (`Path T` Telegram, `Path W` WhatsApp Cloud,
     `Path O` Owned Sovereign PWA), and `state/scheduler` + Oban wakeups.
   - **Band C (Center — Pure Commitment & Run Orchestration):** Fused pure Cure
     decision graph (`workflow/provenance-gate` → `workflow/human-commitment`).
   - **Band D (Callables — Strictly Tool-Less Intake & Card Renderer):**
     `integration/ai-audio` (pre-admission byte/duration cap), tool-less
     `integration/ai-text` slot extractor (`tools: []`), and deterministic
     contact-free **SVG + PNG** Candlelight Card renderer.
   - **Band E (Gate — Non-Bypassable Enforcement):** Every transition passes
     `domain/principal` / Scribe-witness / device-key verification,
     `workflow/provenance-gate`, 2-level `Tenant × Space` RLS, combined
     LLM + template budget cap, and `domain/kill-switch`.
   - **Band F (Foundation — Storage, Vault & Runtime):** `core/*`,
     `runtime/unit`, `runtime/bounded-call`, `delivery/effect-intent`,
     `state/tenant-isolation`, `state/retention-erasure`, and `state/artifact`.
2. **Meso Structure — Domain Bounded Contexts:**
   Each Piece and consumer domain owns one narrow invariant without creating
   cyclic compile-time module dependencies.
3. **Micro Flow — Acyclic Port-and-Edge Graph (`Fused` vs. `Hop`):**
   - **Fused Edges:** In-process pure Cure transitions (`ProvenanceGate` →
     `HumanCommitment`) committing atomically with the structured ledger event.
   - **Hop Edges:** Asynchronous boundaries (webhooks, STT/LLM effects, Oban
     timers) explicitly fenced by **`{handoff_id, expected_revision}`** and
     idempotency keys so retries, late deliveries, or crashes never corrupt
     state.

```text
[Band B: Edge]     Path T / Path W / Path O Door ──(Hop: pre-auth sig + dedup)──► intake_staging (24h max TTL)
                                                                                         │
[Band D: Callable]                                       (Hop: byte/duration cap) ◄──────┘
                                                      integration/ai-audio ──► Tool-Less SlotExtractor (tools: [])
                                                                                         │
[Band B: Edge]                                           Discrete-Slot Read-Back ◄───────┘
                                                  (Direct tap / Device sig / Scribe spoken witness)
                                                                                         │
[Band E: Gate]     ◄── Principal/Witness/Device Auth + ProvenanceGate + Combined Budget + 2-Level RLS ──►
                                                                                         │
[Band C: Center]                                           (Fused pure Cure transition)  ▼
                                                  Elzoo.ProvenanceGate ──► Elzoo.HumanCommitment (Rev N)
                                                                                         │
[Band F: Base]                                             (Atomic DB tx + Artifact Hop) ▼
                                       Structured B-ledger (zero free text) + Contact-Free SVG/PNG Candlelight Card
```

---

## 3. End-to-End Milestone Sequence & Hard Gates

| Milestone | Target Layer | Deliverable | Hard Exit Gate |
| --- | --- | --- | --- |
| **M0** | Research & Field | Pass 2 rounds of external plan review → merge Research PR `#1616` → deliver 1-page Circle Consent, Individual Opt-In & Plain-Chat Baseline Sheet (Cycles 1–2 start immediately) | `0` open plan blockers; hosted CI green |
| **M1** | `balungpisah/elzoo` | Upfront Design/Proposal Issue (`AGENTS.md` §2) + 5 focused PR waves (`1A`–`1E`) + `mix elzoo.ledger` | Cure proofs + negative compile controls + PG19 non-bypass RLS tests + independent review + green `symbolic-check.yml` push run on `main` |
| **M2** | Consumer Virtual Office Host | Disjoint `mix elzoo.take` pin refresh (`2A`) + Stage 1 PG19 2-level RLS/vault/24h-TTL floor (`2B`) + headless engine, Doors, SVG+PNG Candlelight card & 4 automated rehearsals (`2C`) | Receipt check clean, `mix xref` cycle budget preserved, PG19 + object-store rehearsals pass `--repeat-until-failure 5`, independent review clean |
| **M2.5** | Greenfield Owned Channel (`Path O`) | Purpose-built Offline-First Collective PWA & Signed Webhook Channel Service (WebCrypto P-256/Ed25519 device keys, zero-PII VAPID WebPush wakeups, automatic Service-Worker offline Candlelight cache) | Non-blocking to `Path T`/`Path W`; airplane-mode offline card & missing-push-ack → `T-48h` alert E2E tests green |
| **M3** | Consumer Level 1 Web UI | **Design-first UI overhaul from scratch**: `M3.0` dark/light visual prototype approval → `M3.1` shared UI primitives → `M3.2` lazy-loaded Stewardship Console | Prototype approved before TSX coding; zero browser-storage secrets; non-overridable human confirm dialogs; WCAG AA; bundle budget green |
| **M4** | Live Consenting Circle | 2 plain-chat Baseline cycles + 2 Quiet Steward cycles on **one locked channel** (`Path T`, `Path W`, or `Path O`) | **Full 4-Part Continuation Rule** ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) §6) |
| **M5** | Phase 2 & Phase 3 | Enterprise/village controls (`M-of-N` approval, 2-person *kas*, Blind Receiving, Public-RAB *ritase*, RAPID `HARD_VETO`, Stage 2 specialists, Level 2 VPC Embed, `integration/ratahq`, `Sidequest 02`) | **Strictly frozen** unless M4 passes all 4 continuation criteria |

---

## 4. Milestone 1 — `balungpisah/elzoo` Surgical Foundation Specification (Waves 1A–1E)

Before opening implementation PRs, file **one upfront GitHub Proposal Issue**
documenting the capability boundaries, Split-Test rationale
([`docs/capability-model.md`](../../capability-model.md) Rules #1–#6), and
`## Changes` migration entries.

### Wave 1A — `workflow/provenance-gate` *(New Pure Cure + Elixir Piece)*
- **Files:** `pieces/workflow/provenance-gate/{piece.json,README.md,cure/elzoo/provenance_gate.cure,lib/elzoo/provenance_gate.ex,test/elzoo/provenance_gate_test.exs,examples/provenance_gate.exs}`
- **Dependencies:** None (`providers: ["cure", "elixir"]`). `operations`: `telemetry`, `config`, `control` all `not_applicable` (pure callable).
- **Exact ABI & Domain Split (`docs/cure-notes.md`):**
  - Per `docs/cure-notes.md`, pinned Cure (`v0.40.0`) `provenance_gate.cure` operates strictly over **finite algebraic sum types and `Bool` supplied decisions** (`@total true`, `@reducible`, zero runtime Cure `String` `==` protocol dependencies), while the narrow Elixir wrapper (`lib/elzoo/provenance_gate.ex`) validates UTF-8 principal strings (`1..128` bytes), maps atom enums to Cure constructors, and counts rationale streaks.
  - **Provenance enum (6 closed tags):** `:human_entered | :computed_from_human_entered | :system_recorded | :ai_extracted_human_confirmed | :ai_cleared | :ai_inferred`.
  - **Epistemic enum (5 closed tags):** `:reported | :observed | :verified | :disputed | :corrected` (rejects workflow outcomes such as `:upheld` or `:scaled_down` with `{:error, :invalid_epistemic_state}`).
  - `check_gate(gate_kind, %{provenance: p, epistemic: e}, %{allow_ai_clear: bool, risk_ack_actor: actor_or_nil})`:
    - `:fiduciary_clear` or `:deterministic_cutoff` under `allow_ai_clear == false` permits **only** `:human_entered`, `:computed_from_human_entered`, and `:system_recorded`; refuses `:ai_extracted_human_confirmed`, `:ai_inferred`, and `:ai_cleared` with `{:refused, :ai_clear_forbidden}`.
    - `:ai_cleared` is refused everywhere unless `allow_ai_clear == true` and `risk_ack_actor` is valid `1..128` UTF-8 principal text (`{:refused, :missing_risk_ack}`).
    - `:advisory_flag` permits `:ai_inferred` and above, never mutating or clearing a gate.
  - `confirm_extracted_draft(draft_fields_provenance, confirmation_actor_kind)`:
    - Checks that a direct human tap or Scribe-witnessed attestation over discrete shown slots yields a commitment event tagged `provenance: :human_entered` while keeping the underlying parsed slot payload tagged `:ai_extracted_human_confirmed` (resolving Working Principle 2 cutoff consumption cleanly).
  - `validate_rationale(sentences, opts)`:
    - Each sentence carries `:human_originated | :ai_drafted_accepted`; material commits require `>= 1` `:human_originated` sentence and return deterministic `unedited_streak_count`.
- **Grounding (`docs/development/03-claims-and-evidence.md`):**
  - *Proof (`P`):* Selected `@total true` Cure laws `safe_default_forbids_ai_clear` and `ai_cleared_requires_opt_in_and_actor` over the algebraic decision function; `Cure.Audit` zero-axiom check.
  - *Test (`X`):* Elixir UTF-8/enum translation, streak counting, finite trace tests, and compile-failure negative controls (false law, incompatible type, unfinished hole).

### Wave 1B — `workflow/wait-for-person` *(Additive In-Place Extension)*
- **Files Modified:** `pieces/workflow/wait-for-person/{cure/elzoo/wait_for_person.cure,lib/elzoo/wait_for_person.ex,test/elzoo/wait_for_person_test.exs,examples/wait_for_person.exs,README.md,piece.json}`
- **Contract Change (Non-Breaking):**
  - Keep `step/3` and `route/2` byte-for-byte compatible.
  - Add `route_correlated(asks, verified_person, correlation)`:
    - `correlation = :none` → delegates to `route(asks, verified_person)`.
    - `correlation = {:ask_id, ask_id}` (`1..1024` UTF-8 bytes):
      - `Map.fetch(asks, ask_id) == {:ok, verified_person}` → `{:answer, ask_id}` (succeeds deterministically even when `verified_person` has `2..64` open asks).
      - `Map.fetch(asks, ask_id) == {:ok, other}` (`other != verified_person`) → `{:refused, :wrong_person}`.
      - `:error` (ask closed or unknown) → `:unknown_or_closed_ask` (never silently misrouting a stale button click or reply-to into an unassociated free-text `:message`).
- **Grounding:** *Proof (`P`):* Selected Cure law `correlated_mismatch_never_answer` over supplied `listed`/`same_person` `Bool` decisions. *Test (`X`):* Elixir map lookup, multi-ask disambiguation (`2..64` asks), and negative control mutating person comparison.

### Wave 1C — Database-Floor Tenancy, 2-Level Space RLS & Chunk Redaction *(In-Place Upgrades Under Stable Piece IDs)*
Per `AGENTS.md` §3 and [`docs/consuming.md`](../../consuming.md), each modified Piece keeps its Piece ID, documents any breaking option or migration step under `## Changes`, and supplies an upgrade path:

1. **`state/retention-erasure`:**
   - Add `state/tenant-isolation` dependency and `tenant_isolation: true` vault mode:
     - `Migration.install_scoped(prefix)` (and `Migration.upgrade_tenant_floor(prefix, backfill_tenant)` under `READ COMMITTED` `LOCK TABLE`) adds `tenant text NOT NULL` to `elzoo_vault_subjects` (`PRIMARY KEY (tenant, subject)`), `elzoo_vault_keys` (`PRIMARY KEY (tenant, subject, version)`), and `elzoo_vault_entries` (`PRIMARY KEY (tenant, ref)` with composite FK `(tenant, subject, key_version)`), protecting all three tables with `Elzoo.TenantIsolation.Migration.protect/2` (`tenant_column: "tenant"`, `space_column: nil`) and `verify/1`.
     - Add `aad = <<tenant_len::16, tenant::binary, ref::binary>>` binding so an encrypted envelope copied across tenants fails `Elzoo.Encryption.open/3` with `:invalid` even before RLS.
     - Scoped `put(vault, tenant, subject, plaintext)`, `fetch(vault, tenant, ref)`, `erase(vault, tenant, subject)`, `status(vault, tenant, subject)` run inside `Elzoo.TenantIsolation.transact(repo, %{tenant: tenant}, ...)`. Unscoped legacy vaults remain supported via `Migration.install/1` + 3-arg `put/3` so existing callers migrate deliberately.
2. **`state/memory-record` & `integration/search-data`:**
   - Add optional 2-level `space_column: "space"` (`text NOT NULL DEFAULT '_tenant'`) floor mode using `Elzoo.TenantIsolation.Migration.protect/2` (`tenant_column: "tenant"`, `space_column: "space"`), where `transact/3` receives `%{tenant: t, spaces: allowed_spaces}` (`"_tenant"` included only when tenant-wide recall is permitted).
   - Extend `Elzoo.MemoryRecord.check_write/2` policy context with `allowed_spaces` so an agent node lacking `scope_id` in `allowed_spaces` is deterministically refused `{:refused, :space_forbidden}` before SQL.
3. **`assembly/knowledge-ingest`:**
   - Eliminate raw chunk text persistence inside un-floored `delivery/effect-intent` records: canonical intent arguments carry `{ingest_id, batch_index, chunk_digests}` only, while `send_effect/1` fetches the staged chunk texts from `elzoo_knowledge_chunks` (under `state/tenant-isolation`) inside the worker attempt—so `cancel/3` or `delete_source/4` leaves zero raw document text outside the tenant floor.

### Wave 1D — `workflow/human-commitment` *(New Pure Cure State Machine + Exhaustive Oracle Suite)*
- **Files:** `pieces/workflow/human-commitment/{piece.json,README.md,cure/elzoo/human_commitment.cure,lib/elzoo/human_commitment.ex,test/elzoo/human_commitment_test.exs,test/elzoo/human_commitment_model_test.exs,examples/human_commitment.exs}`
- **Dependencies:** `["workflow/provenance-gate"]`, `providers: ["cure", "elixir"]`. Kept separate from `workflow/work-item` and `workflow/approval`.
- **ABI & Grounding Split (`docs/cure-notes.md`):**
  - `human_commitment.cure` defines the pure `@total true @reducible` finite-state transition table over algebraic phase/role/slot states and supplied `Bool` comparisons (`rev_matches`, `scribe_authorized`, `scribe_distinct`, `material_changed`, `has_replacement_and_notice`)—avoiding runtime Cure `String`/`Int` operators in consumer builds.
  - `lib/elzoo/human_commitment.ex` validates UTF-8 identifiers, computes `expected_rev == state.revision`, `scribe_id != member_id`, and `revision + 1`, projects Cure tagged-tuple transitions through a single boundary module, and wraps provenance validation via `Elzoo.ProvenanceGate`.
- **Elixir State Record (`Elzoo.HumanCommitment.State`):**
  ```elixir
  %{
    commitment_id: String.t(),          # 1..128 UTF-8
    revision: pos_integer(),            # starts at 1, increments on material_shift
    phase: :draft | :invited | :claimed | :backup_active | :scaled_down | :completed | :cancelled,
    material: %{
      event_start_ms: non_neg_integer(),
      time_window_code: String.t(),
      venue_id: String.t(),
      gear_spec_code: String.t()
    },
    invite_delivered: boolean(),
    cutoff_passed: boolean(),
    steward: nil | %{member_id: String.t(), attestation: :direct | {:witnessed, scribe_id :: String.t()}, rev: pos_integer()},
    backup: nil | %{member_id: String.t(), attestation: :direct | {:witnessed, scribe_id :: String.t()}, rev: pos_integer()},
    disputed: boolean(),
    scale_down_reason: nil | :unclaimed_at_cutoff | :late_withdrawal | :late_material_shift | :event_night_unfilled
  }
  ```
- **Selected Cure Laws (`Proof (P)`, `@total true`):**
  1. `silence_never_assigns`: `open_invite`, `mark_invite_delivered`, and `cutoff_tick` never transition steward/backup occupancy from `Unoccupied()` to `Occupied(_)`.
  2. `unclaimed_cutoff_never_promotes_backup`: From `Invited()`, `cutoff_tick` never transitions to `BackupActive()` or promotes backup occupancy into steward occupancy.
  3. `undelivered_invite_blocks_auto_scale_down`: `cutoff_tick` with `invite_delivered == False()` leaves `phase == Invited()` and emits `AlertMaintainer(InviteUndelivered())`.
  4. `stale_revision_refused_unchanged`: Every command with supplied `rev_matches == False()` returns `Refused(StaleRevision())` with identical algebraic state.
  5. `witness_requires_distinct_authorized_scribe`: `WitnessedClaim()` is refused unless supplied `scribe_authorized == True()` and `scribe_distinct == True()`.
  6. `post_cutoff_withdrawal_or_material_shift_scales_down`: Withdrawing `Claimed()` when `cutoff_passed == True()`, or applying `material_shift` when `cutoff_passed == True()` with `has_replacement_and_notice == False()`, clears active claims and transitions deterministically to `ScaledDown()`.
  7. `dispute_is_non_blocking_in_stage1`: `raise_dispute` sets `disputed = True()` and emits `NotifyNeutralPair()` while keeping `cutoff_tick` and `card_snapshot` admissible.
- **Exhaustive Model Oracle (`Test (X)`, `human_commitment_model_test.exs`):** Exercises integer `revision` increments, UTF-8/principal comparisons, and all bounded 4-step command sequences across valid, duplicate, stale-revision, undelivered, witnessed, and post-cutoff withdrawal inputs against an independent pure Elixir reference model (`--repeat-until-failure 5`).

### Wave 1E — Provider-Split `integration/ai-audio` & `integration/chat-channel` + Catalogue Sync
- **`integration/ai-audio` + `integration/ai-audio-openai`:**
  - Follows [`pieces/integration/ai-text/README.md`](../../../pieces/integration/ai-text/README.md) (`configure/1`, `admission/2`, `EffectIntent` + `BoundedCall`, Cure failure classification `Elzoo.AiAudioOutcome`, provider conformance kit).
  - `admission/2` enforces `max_audio_bytes` (`1..10_485_760`, Stage 1 default `4_194_304`) and `max_duration_ms` (`1..300_000`, Stage 1 default `120_000`) and allowed MIME/container formats (`audio/ogg`, `audio/mpeg`, `audio/mp4`, `audio/wav`, `audio/webm`) **before** creating an intent, reading credentials, or touching HTTP.
- **`integration/chat-channel` + Three Separate Provider Pieces (Rule #4 Split Test):**
  - `integration/chat-channel`: Normalized inbound event envelope (`:addressed_text | :voice_note | :button_callback | :delivery_receipt`) carrying `external_event_id`, `sender_handle`, `correlation` (`:none | {:ask_id, id}`), `media_ref`, and `delivery_status`, plus outbound Effect contracts (`send_prompt`, `send_template`, `send_card_media`, `fetch_media_bounded`) over `runtime/bounded-call` and `integration/egress-policy`.
  - `integration/chat-telegram` (`Path T`): Group/DM `sendMessage` (`InlineKeyboardMarkup`), `editMessageText`, `answerCallbackQuery`, `sendPhoto`/`sendDocument`, `getFile` bounded media fetch, and `reply_to_message` correlation extraction.
  - `integration/chat-whatsapp-cloud` (`Path W`): 1-to-1 Graph API `type: "template"` fixed Utility templates (required outside 24h service window), `type: "interactive"` reply buttons (inside 24h window), `type: "image"`/`"document"` forwardable Candlelight cards, bounded media fetch, and `statuses[]` delivery/error (`131049`) receipt decoding.
  - `integration/chat-webhook-pwa` (`Path O`): Signed ECDSA P-256 / Ed25519 / HMAC transport adapter for owned sovereign PWA channels—supporting structured interactive cards, cryptographic per-recipient push/render delivery receipts, and client-device-signed confirmation envelopes.
- Regenerate `LEDGER.md` via `mix elzoo.ledger`.

---

## 5. Milestone 2 — Consumer Virtual Office Host: Stage 1 Headless Engine (Waves 2A–2C)

### Wave 2A — Disjoint Elzoo Copy Refresh & Toolchain Pin Alignment
- Refresh copied Elzoo Pieces in a **strictly disjoint PR** (zero product feature files mixed in) from a commit on `elzoo` `main` whose `symbolic-check.yml` push run is green ([`docs/consuming.md`](../../consuming.md)).
- Align consumer Mix provider pins (`cure`, `ecto_sql`, `jsv`, `req_llm`, `plug`, `ex_mcp`), run DB owner floor-upgrade migrations, check receipt hashes, and run all copied Elzoo unit & PostgreSQL 19 integration suites before Wave 2B opens.

### Wave 2B — Stage 1 PostgreSQL 19 Schema, 2-Level `Tenant × Space` RLS, Vaulted Identity & 24h Audio TTL
All five Stage 1 tables are created by the **DB Table-Owner Migration Role**, protected by `Elzoo.TenantIsolation.Migration.protect/2` (`tenant_column: "tenant"`, `space_column: "space_id"`), checked at boot by `Elzoo.TenantIsolation.verify/3` running as the **Least-Privilege App DB Role** (non-superuser, non-`BYPASSRLS`), and granted `SELECT, INSERT, UPDATE` only (with `SELECT, INSERT` append-only on `quiet_steward_ledger_events`, and `DELETE` granted **exclusively** on `quiet_steward_intake_staging` for mandatory TTL purge):

1. **`quiet_steward_circles`:**
   - Enforces SQL `CHECK` constraints for `channel_path IN ('telegram', 'whatsapp', 'owned_pwa')`, **`cardinality(maintainer_member_ids) >= 2`** (bus factor $\ge 2$ at the database floor), `data_controller_member_id <> ''`, **`neutral_collector_member_id <> builder_principal_id`** (anti-*pekewuh* stop-signal independence), `monthly_budget_cap_minor > 0` (covering combined LLM + paid template spend), `power_map_json` (all 6 disclosed actor layers), and `clean_exit_at_ms`.
2. **`quiet_steward_members`:**
   - Stores `call_sign` (`1..48` bytes), `handle_vault_ref` (`v1_...` opaque ref in tenant-floored `state/retention-erasure`—**zero raw phone numbers in operational tables**), `handle_lookup_hmac` (keyed per-tenant HMAC for pre-vault webhook lookup), optional `{device_pubkey_alg, device_pubkey_bytes}` (`'es256' | 'ed25519'` for `Path O`), `auth_epoch bigint >= 1`, `individual_opt_in_at_ms` (**mandatory per-member consent gate** checked before any outbound prompt or STT call), `rebound_out_of_band_at_ms` + `rebound_by_maintainer_id` (monthly in-person roll-call re-binding; **zero inactivity auto-revocation** that would drop quiet elders), and role booleans (`is_scribe`, `is_relay`, `needs_spoken_readback`).
3. **`quiet_steward_handoffs` & `quiet_steward_ledger_events` (`B-ledger`):**
   - **Zero-free-text invariant:** Contains **no** free-form member chat or STT transcript columns—only `{handoff_id, revision, event_start_ms, time_window_code, venue_label, gear_location_code, phase, invite_delivered, steward_member_id, steward_attestation, backup_member_id, backup_attestation, disputed, provisional_card_artifact_id, t24_card_artifact_id, provenance_class, epistemic_state, receipt_sha256}`.
   - Multi-day open claims live in `quiet_steward_handoffs` **outside** open `delivery/room` Runs so circle rooms never stall.
4. **`quiet_steward_intake_staging`:**
   - Holds `{intake_id, handoff_id, expected_revision, ask_id, sender_member_id, target_member_id, audio_object_key, draft_slots_json, received_at_ms, expires_at_ms}` with SQL `CHECK (expires_at_ms <= received_at_ms + 86400000)` (**hard 24h max lifetime**).
   - **Immediate + Swept Purge:** Raw audio in object storage is deleted **immediately** upon STT completion or failure; the staging row (and any orphaned audio blob) is deleted **immediately** on `1. Confirm`, `2. Fix`, withdrawal, or revision supersession, and swept every minute by a durable cron worker (`* * * * *`) for unanswered intakes.
5. **`quiet_steward_cycle_metrics`:**
   - Stores aggregate per-cycle A/B metrics only (`arm`, `cycle_number`, `intended_handoffs`, `completed_handoffs`, `scaled_down_count`, `missed_handoffs`, `steward_min`, `backup_min`, `scribe_min`, `relay_min`, `maintainer_min`, `reconciliation_lag_hours`, `llm_call_count`, `stop_signals_count`, `private_continue_votes`, `report_complete`)—**zero per-person reliability tracking**.

### Wave 2C — Headless Stage 1 Engine, Tool-Less Slot Extractor, SVG+PNG Candlelight Card & Level 0 Commands
- **Strictly Tool-Less Slot Extractor:** Wraps STT/chat text in `Elzoo.UntrustedContent.encode/1` and calls `Elzoo.AiText` with **`tools: []`** and a closed JSON Schema (`intent`, `gear_location_code`, `needs_clarification`). Prompt injection inside voice or chat cannot invoke tools, mutate state, or message peers.
- **Scribe-Owned Outbound Voice & Witnessed Elder Confirmation:**
  - Outbound prompts/templates always display the responsible human **Scribe `call_sign`**.
  - Direct member taps check `{member_id, auth_epoch, handoff_id, expected_revision, ask_id, slots_digest}` and commit via `ProvenanceGate.confirm_extracted_draft/2` → `HumanCommitment.step/2`.
  - Shared-phone / non-app elder confirmations run through an authenticated Scribe (`is_scribe == true`, `scribe_id != elder_id`), prompting spoken read-aloud (`2. Fix` loops once for re-recording or manual Scribe slot correction + read-aloud) and recording `witnessed_by: scribe_id, attested_for: elder_id`.
- **Revision-Fenced Scheduler Bridge (`{:queue, 4}`):**
  - Registers `T-7d`, `T-48h`, and `T-24h` one-shot schedules in `Elzoo.Scheduler` with `overlap_policy: {:queue, 4}` and the circle's local IANA `timezone` (`tz`).
  - Reschedules skip past instants (`instant_ms <= now_ms`) and increment `revision + 1`; stale Oban jobs with `job_rev < current_rev` exit cleanly as no-ops.
  - **Combined Spend-Cap Guard:** Meters both LLM tokens and paid channel templates against `monthly_budget_cap_minor`. Exhaustion pauses new LLM/template calls and alerts Maintainers + Scribe, **never** blocking deterministic `T-48h` cutoff evaluation, `/receipt` queries, or download of the current `Rev N` Candlelight card.
- **Deterministic Contact-Free `SVG + PNG` Candlelight Card Renderer:**
  - Rendered **provisionally on steward/backup confirmation**, refreshed at **`T-24h`**, and regenerated on valid post-cutoff reconfirmations using pure-Elixir deterministic `SVG` template rendering plus pure-BEAM `:zlib` PNG encoding over an embedded bitmap font (zero headless Chromium or external shell binaries in production containers).
  - Prints `{circle_name, local_event_datetime, venue_label, "REVISION N", short_receipt_code, steward_call_sign, backup_call_sign, gear_location_label, scribe_call_sign}` and the validity rule (*"VALID FOR REV N ONLY — Zero phone numbers printed; check group chat or named Scribe before moving gear"*).
- **Level 0 Governance Commands (`Path T`, `Path W`, `Path O`):**
  - `POWERMAP` (6-layer disclosure + vendor retention notices), `RECEIPT` (current `Rev N` status & SHA-256 digest), `DISPUTE` (non-blocking `disputed = true` + private neutral-pair *Tabayyun* alert), and `STOP` (private stop/opt-out routed to `neutral_collector_member_id` & `data_controller_member_id`).
- **Clean-Exit Destruction Procedure (`CleanExit.execute/2`):**
  - Cancels active schedules, purges `quiet_steward_intake_staging` + all staged audio & card artifacts in object storage, calls `Elzoo.RetentionErasure.erase/3` across the circle's vaulted member subjects, exports one plain-text handoff summary for the Scribe, and outputs an explicit disclosure of non-recallable copies (already-forwarded chat PNGs and third-party channel/speech vendor logs).

---

## 6. Milestone 2.5 — Greenfield Owned Sovereign Collective PWA Channel (`Path O`)

To eliminate strategic lock-in to third-party chat platforms (WhatsApp's 24h
windows, paid Utility templates, Marketing recategorization drops `131049`,
group-bot bans, and 60–90 day prepaid SIM-recycle hijacking) without delaying
`Path T`/`Path W` or building a bloated Signal clone, Milestone 2.5 builds a
**purpose-built, zero-install Offline-First Collective PWA & Signed Channel
Service (`Path O`)** from a clean greenfield repository:

1. **Strict Scope Boundary (Transport & Offline Ergonomics Only):**
   - `Path O` owns **zero** collective workflow or ledger truth; it speaks to
     the Virtual Office Host exclusively through `integration/chat-webhook-pwa`
     (Band B Door with constant-time signature check before JSON decode,
     idempotent event dedup, and 2-level `Tenant × Space` RLS).
   - **Non-confounding A/B rule:** A circle choosing `Path O` runs **both**
     Baseline Cycles 1–2 (pinned human announcement card + named backup on
     `Path O`) and Quiet Steward Cycles 3–4 on `Path O`—never mixing channels
     across arms.
2. **Phone-Number-Free Device-Key Identity (Kills SIM-Recycle Hijacking):**
   - At an in-person gathering, scanning a circle invite QR generates a
     **non-extractable WebCrypto `ECDSA P-256` (`ES256`) keypair** (universal
     across iOS Safari and Android Chrome IndexedDB, with `Ed25519` accepted
     where supported) alongside the member's `call_sign` and explicit individual
     consent.
   - Every direct `1. Confirm Rev N` tap signs `{circle_id, handoff_id,
     revision, ask_id, canonical_slots_sha256}` with the device key (verified
     server-side via Erlang `:crypto.verify/5`).
   - **First-class Scribe Mode:** Shared family devices switch explicitly into
     `"Witnessed Read-Aloud for Elder"` mode (playing local audio / read-aloud
     slots and signing `{witnessed_by: scribe_key, attested_for: elder_id}`).
3. **Zero-PII VAPID WebPush Wakeups + Deterministic Delivery Receipts:**
   - Uses W3C Web Push (RFC 8030 / 8291 / 8292 VAPID). Push payloads carry
     **only** an opaque `{circle_id, handoff_id, revision, wake_kind}` ping—
     **zero PII and zero message prose** traverse Google FCM / Apple APNs push
     relays (which are explicitly disclosed in the Power Map as push-wake
     relays).
   - Upon wake, the Service Worker fetches the prompt over TLS and posts a
     **device-signed per-recipient `delivery_ack`**.
   - **Honest mobile OS realities handled:** Because iOS requires Home-Screen
     PWA installation (`display: standalone`) for Web Push and Android OEM
     battery savers (Xiaomi/Oppo/Vivo) can throttle background wakeups, any
     recipient without a signed `delivery_ack` remains `invite_delivered =
     false`—automatically triggering the **`T-48h` Maintainer/Scribe alert**
     instead of a false silent scale-down!
4. **Automatic Service-Worker Offline Event-Night Candlelight Cache:**
   - Every confirmed `Rev N` Candlelight Card (SVG + PNG + JSON) is cached
     automatically in Service-Worker `CacheStorage`—so on Event Night with
     **zero signal and zero power**, tapping the home-screen icon renders the
     current `Rev N` card immediately offline, with a 1-tap Web Share button to
     forward the contact-free PNG to passive neighborhood observers.

---

## 7. Milestone 3 — From-Scratch Level 1 Virtual Office UI Redesign

Level 0 members never need a web dashboard, but Circle Maintainers, Scribes,
and future Enterprise/Village stewards need a calm, high-trust **Level 1
Control Desk**. Rather than bolting forms onto existing screens, Milestone 3
redesigns the Level 1 Stewardship experience **from scratch** over Milestone 2's
frozen `/stewardship/*` endpoints:

1. **Mandatory Design-First Gate (`M3.0` Before Production TSX):**
   - Produce dark-first (**Obsidian Command Desk**) and calibrated light
     (**Obsidian Daylight**) visual mockups and interactive HTML prototypes
     first, iterating with the human owner on hierarchy, typography, and copy
     before writing production components.
2. **Hard Security, Accessibility & Performance Invariants:**
   - **Zero browser-storage secrets:** Session tokens and theme state live
     strictly in in-memory state (`MemoryStorage`—zero `localStorage`,
     `sessionStorage`, URL query tokens, or DOM attribute leaks).
   - **Non-overridable human checkpoints:** Out-of-band roll-call re-binding,
     outbound Scribe Clay approval, witnessed elder attestation, material date
     shifts, and Clean-Exit destruction require explicit non-spoofable
     confirmation dialogs (`data-agent-hidden="true"`).
   - **Zero-React core SDKs & lazy route splitting:** Shared UI primitives keep
     core SDK/widget/runner packages 100% React-free, and the Stewardship route
     loads as a lazy code-split chunk within the gzip bundle budget, meeting
     WCAG AA ($\ge 4.5:1$) contrast across dark and light surfaces.
3. **Five Purpose-Built Panes (Decisions First → Active Handoff Second → Rhythm & Audit Below):**
   - **Pre-Launch 6-Gate Readiness Bar:** Blocks live activation until Circle
     Consent + Locked Channel, Individual Member Opt-Ins + Named Controller,
     Bus Factor $\ge 2$ + Neutral Collector, Combined Spend Cap, Clean-Exit
     Procedure, and all 4 Rehearsal checks pass.
   - **Mother Thread & Revision Timeline (`Rev N`):** Live countdown to `T-48h`
     cutoff and `T-24h` card refresh, Scribe-editable Clay prompt approval,
     Steward/Backup cards with provenance pills (`Direct` vs. `Witnessed by
     Scribe`), and non-blocking *Tabayyun* dispute banner.
   - **Contact-Free Candlelight Preview & Print/Share Drawer:** Live `Rev N`
     SVG/PNG card preview, A4 print stylesheet, and 1-click plain-text Scribe
     fallback copy.
   - **Monthly In-Person Roll-Call & Elder Witness Desk:** 1-click out-of-band
     `auth_epoch` re-binding and guided spoken read-aloud attestation flow.
   - **Aggregate Friction Digest, Un-Gameable 2+2 A/B Evaluator & Clean Exit:**
     Side-by-side Baseline Cycles 1–2 vs. Quiet Steward Cycles 3–4 (completed,
     scaled-down, and missed handoffs tracked separately; Steward + Backup +
     Scribe + Relay + Maintainer minutes; LLM call count; neutral stop-signal
     tally; live 4-part Continuation Rule verdict; 6-layer Power Map; combined
     budget meter; and `CleanExit` trigger).

---

## 8. Adversarial Verification, Negative Controls & Pre-Launch Rehearsals

1. **Formal & Exhaustive Model Verification (`Milestone 1`):**
   - Pinned Cure proof & totality checks + `Cure.Audit` zero-axiom verification
     on `workflow/provenance-gate`, `workflow/wait-for-person`, and
     `workflow/human-commitment`.
   - Compile-failure negative controls (false theorem, type mismatch, hole) and
     temporary production-mutation negative controls (reverting each critical
     guard to confirm tests fail for the exact expected reason before
     committing).
   - Exhaustive 4-step `human_commitment_model_test.exs` oracle comparison +
     `--repeat-until-failure 5`.
   - Real PostgreSQL 19 non-bypass application-role RLS & vault swap/race tests
     on `retention-erasure`, `memory-record`, `search-data`, and
     `knowledge-ingest`.
2. **Four Automated End-to-End Pre-Launch Rehearsals (`Milestone 2 & 2.5`):**
   Executed against real PostgreSQL 19 + local S3 object storage + webhook
   doors (`--repeat-until-failure 5`) and repeated live with humans before
   Cycle 3:
   - **Rehearsal 1 (Outage + Post-Print `T-30h` Withdrawal):** Print `Rev 1`
     card → simulate steward withdrawal at `T-30h` + spend-cap hit → verify
     `Rev 1` is superseded, current card / Scribe fallback pivots cleanly to
     acoustic unless `Rev 2` is explicitly reconfirmed with offline-holder
     notice, and stale `Rev 1` timers no-op.
   - **Rehearsal 2 (Channel Round-Trip & Undelivered Invite Guard):** Exercise
     `T-7d` → claim → provisional card → `T-24h` refresh on `Path T`, `Path W`,
     and `Path O`; separately simulate failed/unacked `T-7d` delivery and
     verify `T-48h` alerts Maintainer/Scribe instead of silently scaling down.
   - **Rehearsal 3 (Conflicting Updates):** Two stewards submit different gear
     locations → verify provenance preservation, conflict detection, and human
     Scribe resolution.
   - **Rehearsal 4 (Elder Misheard Voice Note, `2 to Fix`, Witnessed Receipt &
     Audio Purge):** Submit dialect/noisy voice note → verify `2 to Fix` loop +
     Scribe spoken read-aloud confirmation → assert receipt records
     `witnessed_by: scribe_id, attested_for: elder_id`, assert raw audio blob
     is deleted immediately, and assert unanswered staged drafts + audio blobs
     purge at the 24h `IntakeSweeper` deadline.
3. **Independent Code Review Gate (Every PR Across M1–M3):**
   - Every non-doc PR receives a fresh-session independent read-only review
     given only the requirements and raw `git diff`, blocking merge until
     `Verdict: no blocker open` and CI checks are green.
