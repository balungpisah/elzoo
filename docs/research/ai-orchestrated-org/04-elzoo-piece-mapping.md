# Track 2 — Elzoo Modular Component Mapping (Contract-Audited)

Status: Working research mapping (**v0.6** — Hardened against Reviews 03, 04,
and 05A/05B/05C across 24 `pieces/**/README.md` Contracts, and aligned with
[`09-master-implementation-plan.md`](09-master-implementation-plan.md),
2026-12-11). Pre-admission capability study against `registry/catalogue.json`,
`docs/capability-model.md`, and `balungpisah/ratahq` (`f03127c`, `sdk/elixir`).
No new Piece IDs are admitted or implemented in this research branch (per
`AGENTS.md` §2, Milestone 1 opens with an explicit upfront Proposal Issue).

---

## 1. Honest Baseline: Reusable Runtime Core + Real Contract Caveats

Auditing Elzoo's live `registry/catalogue.json` and inspecting 24 `ready`
Piece READMEs shows that Elzoo already supplies strong foundational machinery
(runs, rooms, approvals, citations, crypto-shredding vaults, schedules,
balanced journals, and provider data policies)—**however, per
`docs/capability-model.md`, source availability does not equal semantic
compatibility**. The cited `ready` Pieces carry concrete Contract boundaries
that any Quiet Steward consumer **must** respect rather than paper over.

### Existing `ready` Elzoo Pieces & Exact Contract Caveats

| Conceptual Responsibility (v0.5+) | Existing `ready` Elzoo Piece(s) | Exact Contract Caveat (Must Design Around) |
| --- | --- | --- |
| **Mother Thread & Run Orchestration** | `delivery/room`, `delivery/durable-mailbox`, `assembly/run-engine`, `assembly/run-host`, `workflow/bot-run-lifecycle`, `workflow/turn-policy`, `workflow/mid-run-input`, `workflow/stall-detect` | **Caveat 1 — Non-erasable text & Room idleness:** `delivery/room` and `state/conversation` store raw text permanently (pruning `low_water > 0` makes `state/conversation` fail `{:error, :damaged}`), and `delivery/room` stays non-idle while any slot is open—meaning a multi-day open person-ask stalls the circle's room just like a held delegation! **Stage 1 rule:** keep multi-day claim waits outside open Runs, and write **zero free-form chat/STT text** into permanent Elzoo streams (confirmed structured slots + vaulted refs only). |
| **Human Prompts & Delegated Items** | `workflow/wait-for-person`, `workflow/work-item`, `workflow/approval`, `workflow/run-approval-release` | **Caveat 2 — `work-item` is child-Run-only:** Hardcoded to `parent_run_id → child_run_id` (`acceptance: :parent`, explicitly *"no person assignee or acceptance by a person"*, and *"intents hold people's text and have no delete or erasure"*). Human-claimed *amanah* needs a separate capability (`workflow/human-commitment`, §2A).<br>**Caveat 3 — `wait-for-person` single-ask & pre-named limit:** Pure function with no clock; returns `{:refused, :ambiguous_ask}` if one person has $>1$ open prompt, and rejects open 1-of-N circle claims (`:wrong_person`). Addressed via additive `route_correlated/3` `ask_id` correlation plus `workflow/human-commitment` (§2A). |
| **Layer 2 Isolated Child Helper (`B-work`)** | `workflow/delegation`, `workflow/context-selection`, `workflow/prompt-assembly`, `workflow/context-compaction`, `workflow/untrusted-content` | **Caveat 4 — Do NOT hold Mother Room open via `delegation`:** `delivery/room` processes one mail at a time only while the tip Run is idle. Model Layer 2 `B-work` (Phase 2+) as a **separate scoped `delivery/room` or `state/conversation`** linked by artifact digest (`state/artifact`). |
| **Clay & Source Verification** | `workflow/citation`, `workflow/typed-decision`, `workflow/output-repair`, `integration/ai-text*`, `delivery/model-routing` | `citation` checks cited answers against exact given source items. **`workflow/untrusted-content` marks blocks with provenance metadata and explicitly disclaims preventing prompt injection**—keep Stage 1 intake strictly tool-less/draft-only and let deterministic consumer code apply authenticated transitions (`02-v1-pilot-wedge.md` §2). |
| **Split `B-ledger` / `B-work` & PII Erasure** | `state/event-log`, `state/conversation`, `state/audit-log`, `state/artifact`, `state/retention-erasure`, `integration/pii-redaction`, `integration/encryption`, `state/tenant-isolation` | **Caveat 5 — Vault tenancy & PII redaction limits:** `state/retention-erasure` shreds only opaque vault refs (`v1_...`), currently has **no `tenant` column or RLS** on `elzoo_vault_*` tables (closed in Milestone 1 Wave `1C`), and does not delete artifact bytes. `integration/pii-redaction` misses non-`+` local `08xx` phones, 16-digit NIK, addresses, and matches names only via `known` (max 64 exact case-sensitive strings)—reinforcing the Stage 1 rule that **zero free-form chat/STT text** enters permanent Elzoo streams. |
| **Power Map, Schedules & Accounting** | `domain/principal`, `domain/membership`, `domain/authorization`, `domain/provider-data-policy`, `domain/kill-switch`, `state/recipe-store`, `domain/recipe-config`, `workflow/version-pin`, `state/scheduler`, `integration/jobs`, `domain/money`, `domain/journal` | **Caveat 6 — Caller-driven UTC `scheduler` & outage catch-up:** `state/scheduler` `tick/2` and `reap/2` are caller-driven over 5-field cron or one-shot `{:at, unix_ms}` (refusing past instants and non-UTC unless local `tz` is injected), dispatch **at least once** with best-effort cancel, and **silently `:skip`** overdue slots after an outage longer than `max_availability_gap_ms` unless configured with `{:queue, n}` catch-up! Cutoff/card schedules require `{:queue, n}` + revision fencing (`02-v1-pilot-wedge.md` §4). Note also `domain/provider-data-policy` checks host declarations only and cannot verify external vendor retention. |

---

## 2. Canonical Elzoo Candidates vs. Consumer Product / Assembly Layer

Applying `docs/capability-model.md` **Admission Rules #1–#6** and the surgical
foundation strategy in
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) §1 & §4
separates **Stage 1 Foundation Pieces** (built properly in Milestone 1 during
the ~60-day zero-software Baseline Cycles 1–2 runway, after an upfront Proposal
Issue) from **Phase 2–3 Frozen Candidates** and **Consumer Assembly**:

### A. Stage 1 Surgical Elzoo Foundation (`Milestone 1`, Waves `1A`–`1E` During Baseline Cycles 1–2)

1. **`workflow/provenance-gate` *(Pure Cure + Elixir — Wave 1A)***
   - Owns the 6 closed provenance classes (`human_entered`,
     `computed_from_human_entered`, `system_recorded`,
     `ai_extracted_human_confirmed`, `ai_cleared`, `ai_inferred`), 5 closed
     epistemic states (`reported`, `observed`, `verified`, `disputed`,
     `corrected`), `confirm_extracted_draft/2`, sentence-level rationale
     provenance tags, and the pure asymmetric clearing law (**AI may raise,
     never clear** unless Preset D opts in).
2. **`workflow/wait-for-person` & Database-Floor Tenancy Upgrades *(In-Place Under Stable IDs — Waves 1B & 1C)***
   - Additive `route_correlated/3` (`{:ask_id, id}`) on
     `workflow/wait-for-person`; `tenant_isolation: true` RLS + tenant-bound
     AAD on `state/retention-erasure`; optional 2-level `space_column` RLS +
     `allowed_spaces` write check on `state/memory-record` &
     `integration/search-data`; and digest-only `effect-intent` arguments on
     `assembly/knowledge-ingest` (eliminating raw chunk text outside the tenant
     floor).
3. **`workflow/human-commitment` *(Pure Cure + Elixir — Wave 1D)***
   - Pure `{commitment_id, revision}`-fenced 1-of-N human claim, explicit
     `Backup` acceptance, Scribe-witnessed attestation (`witnessed_by` /
     `attested_for`), undelivered-invite guard, and `T-48h` scale-down state
     machine—kept cleanly distinct from child-Run `workflow/work-item` and
     fiduciary `workflow/approval`.
4. **`integration/ai-audio` & `integration/chat-channel` + Provider Pieces *(Split per Rule #4 — Wave 1E)***
   - `integration/ai-audio` + `integration/ai-audio-openai` (pre-admission
     byte/duration/MIME caps behind `EffectIntent` + `BoundedCall`).
   - `integration/chat-channel` + three separate provider Adapters:
     `integration/chat-telegram` (`Path T`),
     `integration/chat-whatsapp-cloud` (`Path W`), and
     `integration/chat-webhook-pwa` (`Path O` Owned Sovereign PWA).

### B. Phase 2–3 Frozen Elzoo Candidates *(Strictly Gated Behind `02-v1-pilot-wedge.md` §6 Full Continuation Rule)*

1. **`M-of-N` Distinct-Principal Dual-Control *(In-Place Extension — Phase 2 `M5`)***
   - Extends existing `domain/authorization` + `workflow/approval` (no duplicate
     `domain/dual-control` Piece).
2. **`integration/ratahq` *(Protocol-Faithful Elixir Adapter — Phase 3 `M5`; Do Not Port `RataHQ`!)***
   - Bridges `balungpisah/ratahq` (`f03127c`) into Elzoo's `core/effect`,
     `delivery/idempotency`, `delivery/effect-intent`, and
     `integration/egress-policy` (respecting `ratahq_consumer`'s git/`:mint`
     boundary caveat), keeping `RataHQ`'s native `safety-report` and
     `boundary-action` record types intact.

### C. Consumer Product / Assembly Layer (Keep Out of Canonical Elzoo Catalogue)

Per `docs/capability-model.md`, single-product orchestration and domain schemas
belong inside the consuming application:

- **Quiet Steward Stage 1 Host Tables, Scheduler Bridge, Tool-Less Slot
  Extractor, Pure-BEAM `SVG + PNG` Candlelight Renderer & Level 1 Console**
  ([`09-master-implementation-plan.md`](09-master-implementation-plan.md) §§5–7).
- **Posture Dials, Framework Presets & Work-Shape Config:** Express via JSON
  Schema on `domain/recipe-config` + `state/recipe-store`.
- **Blind Receiving / Public-RAB Witnessing, Contestability Assembly,
  Fact-Only Checklists & Phase 3 Societal Loop (`Sidequest 02`).**

---

## 3. Critical Host Glue Required in the Stage 1 Consumer Assembly (`Milestone 2`)

Even with Milestone 1's clean Elzoo foundation Pieces in place, four host-owned
seams belong strictly in the Consumer Virtual Office Host
([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) &
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) §5):

1. **Channel-to-`Elzoo.Principal` Binding, Witnessed Attestation & Out-of-Band Re-Binding:**
   `integration/identity` is `deferred` in Elzoo. Vault raw handles in
   tenant-floored `state/retention-erasure`, bind direct taps (`Path T`/`Path W`)
   or WebCrypto device signatures (`Path O`) to `{enrolled_member, handoff_id,
   revision, ask_id, slots_digest}`, enforce Scribe-witnessed elder
   confirmations (`witnessed_by` / `attested_for`), and require **out-of-band
   roll-call / maintainer re-binding** alongside `auth_epoch`.
2. **Persistence Outside Open `delivery/room` Runs + `{:queue, 4}` Scheduler Bridge:**
   Store multi-day open handoffs in 2-level `Tenant × Space` RLS tables outside
   active `delivery/room` slots so rooms never stall, fencing Oban +
   `state/scheduler` jobs by `{handoff_id, expected_revision}`.
3. **24h Max Intake Staging & Immediate Object-Store Audio Purge:**
   Delete raw voice blobs immediately after STT completion/failure and sweep
   unanswered staged drafts every minute under a hard SQL `24h` ceiling, writing
   **zero free-form text** to permanent Elzoo streams.
4. **Pure-BEAM Contact-Free `SVG + PNG` Candlelight Card & Combined Spend-Cap Guard:**
   Render provisional and `T-24h` cards deterministically without headless
   Chromium, keeping card downloads and `T-48h` cutoffs live even when
   combined LLM + template spend hits `monthly_budget_cap_minor`.

---

## 4. Settled Elzoo Evolution Strategy: Surgical Foundation, Zero Burn-Down Rewrite

Per Reviews 04–05, `docs/capability-model.md`, and
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) §1:

1. **Zero burn-down rewrite:** Elzoo's tested runtime chassis (`run-engine`,
   `room`, `event-log`, `scheduler`, `approval`) and intentional architectural
   boundaries (separate rooms for Layer 2 `B-work`, append-only streams +
   pre-write vaulting, and distinct `work-item` / `wait-for-person` /
   `approval` / `human-commitment` Pieces) stay intact.
2. **Zero throwaway duct tape on Stage 1 foundations:** Because Baseline Cycles
   1–2 run for ~60 days on plain pinned chat with zero software, Milestone 1
   lands the Stage 1 foundation upgrades (`Waves 1A–1E`, §2A) cleanly in Elzoo
   before Consumer Wave `2A` copies them via a green `main` receipt.
3. **Hard Phase 2+ Freeze (`M5`):** `M-of-N` dual-control, `integration/ratahq`,
   and the remaining Stage 2 multi-agent Contract limits audited in
   [`06-ai-network-topology.md`](06-ai-network-topology.md) §5 (Limits 2 and
   4–8) remain strictly frozen until Milestone 4 passes all four parts of the
   **Full Continuation Rule** (`02-v1-pilot-wedge.md` §6).
