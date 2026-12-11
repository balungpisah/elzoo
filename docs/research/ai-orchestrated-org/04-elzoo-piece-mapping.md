# Track 2 — Elzoo Modular Component Mapping (Contract-Audited)

Status: Working research mapping (**v0.10** — Specified against Reviews 03–05,
Round 1 Audits
[`reviews/06-external-plan-audit-r1a.md`](reviews/06-external-plan-audit-r1a.md) &
[`reviews/06-external-plan-audit-r1b.md`](reviews/06-external-plan-audit-r1b.md)
at `81e048b`, Round 2 Audits
[`reviews/07-external-plan-audit-r2a.md`](reviews/07-external-plan-audit-r2a.md) &
[`reviews/07-external-plan-audit-r2b.md`](reviews/07-external-plan-audit-r2b.md)
at `7b6b08d`, and Round 3 Audits
[`reviews/08-external-plan-audit-r3a.md`](reviews/08-external-plan-audit-r3a.md) &
[`reviews/08-external-plan-audit-r3b.md`](reviews/08-external-plan-audit-r3b.md)
at `c5f8617`, updated per `INS-083` to elevate `Path O` as the primary Stage 1
channel and defer `PRs 1E-3..4`, aligned with
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.5 and
[`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.7, 2026-12-11). Pre-admission
capability study; no new Piece IDs are admitted or implemented in this research
branch (all Milestone 1 items below are **specified for upfront Proposal Issue &
PR implementation**, not yet verified by runtime evidence).

---

## 1. Honest Baseline: Reusable Runtime Core + Real Source/Contract Caveats

| Conceptual Responsibility | Existing `ready` Elzoo Piece(s) | Exact Contract Caveat & Specified Design Response |
| --- | --- | --- |
| **Mother Thread & Run Idleness** | `delivery/room`, `delivery/durable-mailbox`, `assembly/run-engine`, `state/conversation` | **Caveat 1 — Non-erasable text & Room stall:** `room`, `conversation`, and `durable-mailbox` retain raw text permanently (`low_water > 0` makes `conversation` fail `{:error, :damaged}`), and `room` stays non-idle while any slot is open. **Specified response:** keep multi-day handoffs outside open Runs, and write **zero free-form chat/STT text** into permanent streams. |
| **Human Prompts & Commitments** | `workflow/wait-for-person`, `workflow/work-item`, `workflow/approval` | **Caveat 2 — Distinct callers:** `work-item` is child-Run-only with permanent text; `wait-for-person` is Run-bound pre-named 1-to-1; `approval` is exact-write escrow. **Specified for `PR 1D`:** policy-neutral **15-command** `workflow/human-commitment`. |
| **Layer 2 Isolated Child Helper (`B-work`, Phase 2+)** | `workflow/delegation`, `workflow/context-selection`, `workflow/context-compaction`, `workflow/untrusted-content` | **Caveat 3 — Separate Room for `B-work`:** Model Phase 2+ `B-work` as a separate scoped `delivery/room` linked by `state/artifact` digest rather than stalling the Mother Room via synchronous `delegation`. |
| **Tool-Less Intake & Durable `EffectIntent` Arguments** | `integration/ai-text*`, `delivery/effect-intent`, `workflow/untrusted-content` | **Caveat 4 — `ai-text` embeds user text in durable `EffectIntent` arguments:** `AiText.admission/2` persists canonical request JSON as `EffectIntent` `arguments` (no delete/erasure), and a plain SHA-256 over short replies allows dictionary confirmation. **Specified for `PR 1B`:** enforced `reference_only: true` binding + `staged_texts` Need returning `{raw_bytes, hmac_key, source}` in memory so `ai-text` verifies `:crypto.mac(:hmac, :sha256, hmac_key, raw_bytes)` in constant time before `UntrustedContent.decode/1` → `render/1`. |
| **Vault Ciphertext Tenancy & PII Limits** | `state/retention-erasure`, `state/tenant-isolation`, `integration/encryption`, `integration/pii-redaction` | **Caveat 5 — Unscoped `vault/1` & no nested transactions:** `RetentionErasure.vault/1` has no `tenant` RLS or tenant-bound AAD, and both `RetentionErasure` and `TenantIsolation.transact/3` refuse caller-owned transactions. Under explicit **Assumption `[A]`** (consumer database has zero legacy `elzoo_vault_*` rows, verified at Wave `2A` startup via `to_regclass`), **`PR 1A` specifies** fresh Format-2 `Migration.install_scoped/1` (failing closed if unscoped tables already exist in `prefix`) + `scoped_vault/1`, leaving legacy `vault/1` untouched. |
| **Object-Store Unknown Outcomes, Artifact Arity & Audio Size** | `integration/object-store`, `state/artifact`, `delivery/effect-intent` | **Caveat 6 — Unknown outcomes, `Artifact.delete_all/3` & 65,536 B intent cap:** `ObjectStore.put/delete` can return `unknown{_}`, `Elzoo.Artifact.delete_all/3` (`(art, caller, artifact_id)`) returns `complete: false` within `staging_ttl_ms`, and `EffectIntent` caps `arguments` at 65,536 B. **Specified for `PR 1E-1` & Wave 2B:** reference-only `staged_audio` Need + volatile transcript `Sink` + split `audio_state`/`text_state` tombstones + >5m `put_uncertain` reconciliation + 1-day `intake/` bucket lifecycle rule + `card_manifests` tracking every historical card `artifact_id`. |
| **Caller-Driven `scheduler` (`occurrence_ttl_ms`) & Spend Caps** | `state/scheduler`, `integration/jobs`, `workflow/budget`, `domain/quota`, `domain/kill-switch` | **Caveat 7 — 24h default `occurrence_ttl_ms` & non-monetary budgets:** `scheduler` defaults `occurrence_ttl_ms` to 24h even if `max_availability_gap_ms` is 72h, and `budget`/`quota`/`kill-switch` cannot enforce currency caps without locking out reads. **Specified for Wave 2B:** configure both `max_availability_gap_ms` and `occurrence_ttl_ms` to 72h + phase-filtered 60s SQL due-cutoff scanner + once-only `cutoff_decision` + logical-operation SQL currency reservations. |

---

## 2. Strict Stage-1-Caller Milestone 1 PRs vs. Deferred Milestone 5 (`Phase 2+`)

### A. Specified for Milestone 1 — Direct Stage-1-Caller PRs Only (`PRs 1A`–`1E-2`)

1. **`PR 1A` — `state/retention-erasure` *(Fresh Format-2 `scoped_vault/1` & `Migration.install_scoped/1`)*:**
   Caller: `QuietSteward.Identity` (`call_sign` & `handle` vaulting). `Migration.install_scoped(prefix)` fails closed via `to_regclass` if legacy unscoped `elzoo_vault_*` tables exist in `prefix`; leaves legacy `vault/1` untouched; zero uncalled legacy reseal code; dated `## Changes` + `LEDGER.md`.
2. **`PR 1B` — `integration/ai-text` *(Enforced `reference_only: true` Profile + Keyed-HMAC `staged_texts` Need)*:**
   Caller: `QuietSteward.SlotExtractor`. Rejects inline dynamic text; binds `{tenant, space_id, circle_id, purpose}`; verifies in-memory `hmac_key` via constant-time `:crypto.mac(:hmac, :sha256, hmac_key, raw_bytes)` before `UntrustedContent` render inside `ai-text`; dated `## Changes` + `LEDGER.md`.
3. **`PR 1C` — `workflow/provenance-gate` *(Stage 1 Pure Cure + Elixir Operator)*:**
   Callers: `QuietSteward.Commands` (`check_gate/2`, `confirm_mode_decision/1` refusing `DirectConfirm` when `target_requires_witness == True`, `resolve_slot_provenance/1` preserving manual `HumanEntered` Scribe edits alongside AI slots) & `QuietSteward.Ledger` (`Epistemic`).
4. **`PR 1D` — `workflow/human-commitment` *(Policy-Neutral 15-Command Pure Cure + Elixir State Machine)*:**
   Caller: `QuietSteward.HandoffEngine` (`{material_rev, card_rev}` counters, once-only `cutoff_decision`, `T24FinalizeTick` undelivered exit, `PromoteBackupToSteward` checking `assenting_member_is_current_backup` so Scribe-witnessed shared-phone backups can promote, Event-Night 1st & 2nd no-show / active-backup withdrawal, `CompleteHandoff` at `clock_at_or_past_event_start`).
5. **`PRs 1E-1..2` — `integration/ai-audio` + `integration/ai-audio-openai` *(Reference-Only + Volatile `Sink` + Parsed-Duration Admission)*:**
   Caller: `QuietSteward.VoiceIntake` (`staged_audio` Need + volatile transcript `Sink` + **strict trustworthy parsed-duration (`<= 120.0s`) admission** rounded `ceil` to billing unit; unparseable durations refused locally with zero spend and manual Scribe fallback).

### B. Deferred / Optional Future-Cohort Incumbent Chat Providers & Milestone 5 (`Phase 2+`, Frozen Behind `02` v0.7 §6 `:pass`)

- **`PRs 1E-3..4` — `integration/chat-channel`, `integration/chat-telegram`, and `integration/chat-whatsapp-cloud` *(Optional / Deferred Incumbent Chat Providers)*:** Deferred out of Milestone 1 because Stage 1 locks `Path O` (Owned Sovereign Collective PWA via consumer `Doors.OwnedPwa`). If a future cohort locks `Path T` or `Path W`, only that cohort's locked provider builds, reusing `integration/object-store` and `state/artifact` and comparing honestly against `integration/webhook-in` (`<= 65,536` B JSON body, `<= 4,096` B plain `text`);
- `workflow/wait-for-person` `route_correlated/3` (`{:refused, :unknown_or_closed_ask}`);
- 2-level space backfills/migrations on `state/memory-record` & `integration/search-data` + chunk-ref `assembly/knowledge-ingest` / `integration/ai-embedding` (and any multi-tenant legacy vault reseal tool if a future consumer has legacy rows);
- `workflow/provenance-gate` rationale streaks & Preset D `ai_cleared` overrides;
- `M-of-N` dual-control on `domain/authorization` + `workflow/approval`;
- `integration/ratahq` (`Phase 3`).

### C. Consumer Product / Assembly Layer

- Primary Stage 1 consumer channel door **`Doors.OwnedPwa`** (`Path O`: Table `16` `quiet_steward_member_devices`, **20-field** length-framed binary WebCrypto signatures, `userVisibleOnly` VAPID push wakeups, symmetric `card_display_ack` vs. `delivery_fetch_ack` quorum, and atomic `Edition M.C` `CacheStorage` offline Candlelight cards), alongside 2 public routing tables + **16 individually numbered** 2-level RLS tables (including Table `16` `quiet_steward_member_devices`), split audio/text staging with >5m `put_uncertain` reconciliation & 1-day bucket lifecycle rule, logical-operation currency reservations, **21-key** JCS receipts, exact `(material_rev, card_rev)` `CardLayout` `SVG + PNG` pointer publication, terminating 5-step `STOP` (including `Completed`-handoff card retirement), dual-maintainer `CleanExit`, WebAuthn/TOTP step-up `/stewardship/*` API, and separate-origin Control Desk.
