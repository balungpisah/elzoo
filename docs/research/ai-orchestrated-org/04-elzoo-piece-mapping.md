# Track 2 — Elzoo Modular Component Mapping (Contract-Audited)

Status: Working research mapping (**v0.7** — Hardened against Reviews 03–05 and
Round 1 Engineering Audits
[`reviews/06-external-plan-audit-r1a.md`](reviews/06-external-plan-audit-r1a.md) &
[`reviews/06-external-plan-audit-r1b.md`](reviews/06-external-plan-audit-r1b.md)
across `pieces/**/README.md` Contracts, and aligned with
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.2,
2026-12-11). Pre-admission capability study against `registry/catalogue.json`,
`docs/capability-model.md`, and `balungpisah/ratahq` (`f03127c`, `sdk/elixir`).
No new Piece IDs are admitted or implemented in this research branch (per
`AGENTS.md` §2, Milestone 1 opens with an explicit upfront Proposal Issue
including the Rule #3 Reuse Table).

---

## 1. Honest Baseline: Reusable Runtime Core + Real Contract Caveats

Auditing Elzoo's live `registry/catalogue.json` and inspecting `ready` Piece
Contracts and source shows strong reusable machinery (`run-engine`, `room`,
`approval`, `citation`, `retention-erasure`, `tenant-isolation`, `scheduler`,
`object-store`, `artifact`, `money`, `journal`, `provider-data-policy`)—paired
with **seven concrete Contract boundaries** that Milestone 1 & Milestone 2
address directly:

| Conceptual Responsibility | Existing `ready` Elzoo Piece(s) | Exact Contract Caveat (Verified in Source) |
| --- | --- | --- |
| **Mother Thread & Run Idleness** | `delivery/room`, `delivery/durable-mailbox`, `assembly/run-engine`, `state/conversation` | **Caveat 1 — Non-erasable text & Room stall:** `room`, `conversation`, and `durable-mailbox` retain raw text permanently (`low_water > 0` makes `conversation` fail `{:error, :damaged}`), and `room` stays non-idle while any slot is open. **Stage 1 rule:** keep multi-day handoffs outside open Runs, and write **zero free-form chat/STT text** into permanent streams. |
| **Human Prompts & Commitments** | `workflow/wait-for-person`, `workflow/work-item`, `workflow/approval` | **Caveat 2 — Distinct callers:** `work-item` is hardcoded to `parent_run_id → child_run_id` (`acceptance: :parent`, permanent intent text); `wait-for-person` is Run-bound pre-named 1-to-1; `approval` is exact-write escrow. Policy-neutral 1-of-N human commitment + backup belongs in `workflow/human-commitment` (`PR 1D`). |
| **Layer 2 Isolated Child Helper (`B-work`, Phase 2+)** | `workflow/delegation`, `workflow/context-selection`, `workflow/context-compaction`, `workflow/untrusted-content` | **Caveat 3 — Separate Room for `B-work`:** Model Phase 2+ `B-work` as a separate scoped `delivery/room` linked by `state/artifact` digest rather than stalling the Mother Room via synchronous `delegation`. |
| **Tool-Less Intake & Durable `EffectIntent` Arguments** | `integration/ai-text*`, `delivery/effect-intent`, `workflow/untrusted-content` | **Caveat 4 — `ai-text` embeds user text in durable `EffectIntent` arguments:** `AiText.admission/2` returns canonical request JSON (including user message text) as `EffectIntent` `arguments` (which have no delete/erasure), whereas image bytes stay out via the `artifacts` Need! Also, `UntrustedContent.decode/1` + `render/1` (not `encode/1`) form the model-input boundary, and `untrusted-content` disclaims preventing prompt injection. **Closed in `PR 1B`** (`staged_texts` `text_ref` Need) + `tools: []`. |
| **Vault Ciphertext Tenancy & PII Limits** | `state/retention-erasure`, `state/tenant-isolation`, `integration/encryption`, `integration/pii-redaction` | **Caveat 5 — Legacy vault AAD & no nested transactions:** `elzoo_vault_*` tables have no `tenant` column/RLS, entries seal `aad = ref`, wrapped keys seal `<<version::64, subject>>`, and both `RetentionErasure` and `TenantIsolation.transact/4` refuse caller-owned transactions. **Closed in `PR 1A`** via versioned `aad_format`/`key_format` + resumable reseal preserving `"v1_..."` refs. (`pii-redaction` caps `known` names at 64 exact strings, so both `call_sign` and `handle` are vaulted directly.) |
| **Object-Store Unknown Outcomes & Audio Size** | `integration/object-store`, `state/artifact`, `delivery/effect-intent` | **Caveat 6 — Unknown outcomes & 65,536 B intent cap:** `ObjectStore.put/delete` can return `unknown{deadline|transport}`, `Artifact.delete_all` returns `complete: false` while staging versions are within `staging_ttl_ms`, and `EffectIntent` caps `arguments` at 65,536 B (so `integration/ai-audio` `PR 1E-1` must pass `staged_audio` refs, never 4 MiB audio bytes!). |
| **Caller-Driven UTC `scheduler` & Spend Caps** | `state/scheduler`, `integration/jobs`, `workflow/budget`, `domain/quota`, `domain/kill-switch` | **Caveat 7 — Caller-driven `tick`/`reap` & non-monetary budgets:** `scheduler` requires a named driver (`SchedulerDriver`), local `tz`, `{:queue, 4}` + `max_availability_gap_ms` > cutoff window, and row-locked `{material_rev, state_seq}` serialization + clock-derived cutoff checks (`budget` is volatile, `quota` is token-only, and `tenant` `kill-switch` blocks reads—requiring host SQL pre-dispatch currency reservation). |

---

## 2. Strict Stage-1-Caller Milestone 1 Pieces vs. Frozen Phase 2+ (`M5`) & Consumer Assembly

Per `AGENTS.md` §§2–3, `docs/capability-model.md` Rules #1–#6, and Round 1
reviews ([`09-master-implementation-plan.md`](09-master-implementation-plan.md)
v0.2 §4), **Milestone 1 includes ONLY Elzoo changes with a direct Stage 1
caller**, delivered as **one focused PR per capability/provider** (updating
`piece.json`, `README.md`, `registry/catalogue.json`, and `LEDGER.md` together):

### A. Milestone 1 — Direct Stage-1-Caller Elzoo PRs (`PR 1A`–`1E`, During Baseline Cycles 1–2)

1. **`PR 1A` — `state/retention-erasure` *(In-Place Versioned Tenant-Floor & Reseal Upgrade)***
   - Adds `tenant_isolation: true` mode (`Migration.install_scoped/1`,
     `upgrade_tenant_floor/4` with explicit `subject -> tenant` ownership check,
     versioned `aad_format`/`key_format` `1 -> 2` resumable `reseal_legacy_batch/3`
     preserving `"v1_..."` refs, single `TenantIsolation.transact` owner, and
     3-table `verify_scoped/2`).
2. **`PR 1B` — `integration/ai-text` *(In-Place `text_ref` `staged_texts` Need — Amendment 3)***
   - Mirrors Contract Amendment 2 (`artifacts` Need for images) so staged
     chat/STT text is resolved by `id + sha256 + byte_size` at `admission/2` and
     `send_effect/1`—keeping **zero** user text bytes in durable `EffectIntent`
     `arguments`.
3. **`PR 1C` — `workflow/provenance-gate` *(New Minimal Stage 1 Pure Cure + Elixir Piece)***
   - Owns the 5 Stage 1 provenance tags (`human_entered`,
     `computed_from_human_entered`, `system_recorded`,
     `ai_extracted_human_confirmed`, `ai_inferred`), 5 closed epistemic states
     (`reported`, `observed`, `verified`, `disputed`, `corrected`),
     `check_gate/2` (*AI may raise, never clear*), and `confirm_draft/3`.
     *(Rationale streaks and Preset D `ai_cleared` overrides are deferred to `M5`.)*
4. **`PR 1D` — `workflow/human-commitment` *(New Policy-Neutral Pure Cure + Elixir State Machine)***
   - Owns the precedence-ordered 7-phase, 12-command `{material_rev, state_seq}`
     1-of-N commitment, `Backup`, witnessed-attestation, delivery-quorum
     cutoff, post-cutoff replacement-with-offline-notice, Event-Night no-show,
     and non-interfering `disputed` transition table (zero venue/gear/acoustic
     policy hardcoded).
5. **`PRs 1E-1..1E-4` — Reference-Only `integration/ai-audio` & `integration/chat-channel` Providers *(One Focused PR Each)***
   - `PR 1E-1` `integration/ai-audio` (`staged_audio` reference Need, byte &
     magic-header checks) + `PR 1E-2` `integration/ai-audio-openai`.
   - `PR 1E-3` `integration/chat-channel` (with `capabilities/0` & bounded
     streaming media fetch) + `PR 1E-4a` `integration/chat-telegram` /
     `PR 1E-4b` `integration/chat-whatsapp-cloud` (reusing `integration/object-store`
     and `state/artifact` directly).

### B. Milestone 5 — Frozen Phase 2+ & Phase 3 Elzoo Candidates *(Strictly Gated Behind `02` §6 `:pass`)*

Moved out of Milestone 1 because they have **zero Stage 1 caller**:
1. **`workflow/wait-for-person` `route_correlated/3`** (`{:refused, :unknown_or_closed_ask}` tuple shape, for Phase 2+ multi-ask in-Run workflows).
2. **2-Level Space Migration on `state/memory-record` & `integration/search-data` + Reference-Bearing `assembly/knowledge-ingest` / `integration/ai-embedding`** (requires authoritative space backfill, reserved tenant-wide sentinel, tombstone/trigger/repair migration, and space-scoped search source locks before Stage 2 specialists turn on).
3. **`workflow/provenance-gate` Phase 2+ Extensions** (`validate_rationale/2`, `unedited_streak_count`, and Preset D `ai_cleared` risk-acknowledgment overrides).
4. **`M-of-N` Distinct-Principal Dual-Control** on `domain/authorization` + `workflow/approval`.
5. **`integration/ratahq`** (`Phase 3`, protocol-faithful Elixir Adapter to `balungpisah/ratahq` `f03127c`).

### C. Consumer Product / Assembly Layer (Kept Out of Canonical Elzoo Catalogue)

- **Quiet Steward 8-Table PG19 Host Schema, Pre-Auth Routing Directory, Pre-Dispatch Currency Spend Ledger, Write-Ahead Audio Cleanup, Shared `CardLayout` `SVG + PNG` Renderer, Restartable `CleanExit`, Server Step-Up `/stewardship/*` API & Separate-Origin Control Desk** ([`09-master-implementation-plan.md`](09-master-implementation-plan.md) §§5 & 7).
- **Consumer-Owned `Doors.OwnedPwa` (`Path O` Bridge, `M2.5`):** Because `Path O`'s signed device-attestation webhook protocol is defined by our own greenfield PWA (`M2.5`), its Door lives in Consumer Assembly rather than public Elzoo until multi-product reuse earns admission.
- **Posture Dials, Framework Presets, Blind Receiving / Public-RAB Witnessing & `Sidequest 02`.**

---

## 3. Settled Summary (`Reviews 04–06`)

1. **Zero burn-down rewrite:** Core Elzoo runtime Pieces and `object-store` /
   `artifact` stay intact and reused directly.
2. **Strict Stage-1-caller M1 scope:** Only `PR 1A`–`1E` build during Cohort A's
   ~60-day plain-chat Baseline Cycles 1–2; every Phase 2+ capability without a
   Stage 1 caller waits in `M5` behind the Pre-Registered 4-Part Continuation
   Formula (`02-v1-pilot-wedge.md` v0.4 §6).
