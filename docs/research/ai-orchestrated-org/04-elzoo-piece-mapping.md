# Track 2 — Elzoo Modular Component Mapping (Contract-Audited)

Status: Working research mapping (**v0.4** — Hardened against Reviews 03 & 04
and 24 actual `pieces/**/README.md` Contracts, 2026-12-11). Pre-admission
capability study against `registry/catalogue.json`, `docs/capability-model.md`,
and `balungpisah/ratahq` (`f03127c`, `sdk/elixir`). No new Piece IDs are
admitted or implemented here (per `AGENTS.md` §2, new Piece IDs require an
explicit upfront proposal).

---

## 1. Honest Baseline: Reusable Runtime Core + Six Real Contract Caveats

Auditing Elzoo's live `registry/catalogue.json` and inspecting 14 `ready`
Piece READMEs shows that Elzoo already supplies strong foundational machinery
(runs, rooms, approvals, citations, crypto-shredding vaults, schedules,
balanced journals, and provider data policies)—**however, per
`docs/capability-model.md`, source availability does not equal semantic
compatibility**. Six cited `ready` Pieces have specific Contract boundaries
that any Quiet Steward consumer **must** respect rather than paper over.

### Existing `ready` Elzoo Pieces & Exact Contract Caveats

| Conceptual Responsibility (v0.5) | Existing `ready` Elzoo Piece(s) | Exact Contract Caveat (Must Design Around) |
| --- | --- | --- |
| **Mother Thread & Run Orchestration** | `delivery/room`, `delivery/durable-mailbox`, `assembly/run-engine`, `assembly/run-host`, `workflow/bot-run-lifecycle`, `workflow/turn-policy`, `workflow/mid-run-input`, `workflow/stall-detect` | **Caveat 1 — Non-erasable text:** `delivery/room` and `state/conversation` store raw text permanently (pruning `low_water > 0` makes `state/conversation` fail `{:error, :damaged}`). All personal data **must** be tokenized into `state/retention-erasure` *before* appending to rooms/conversations, or statutory erasure fails. |
| **Human Prompts & Delegated Items** | `workflow/wait-for-person`, `workflow/work-item`, `workflow/approval`, `workflow/run-approval-release` | **Caveat 2 — `work-item` is child-Run-only:** Hardcoded to `parent_run_id → child_run_id` (`acceptance: :parent`, explicitly *"no person assignee or acceptance by a person"*, and *"intents hold people's text and have no delete or erasure"*). Human-claimed *amanah* needs a separate consumer/product record.<br>**Caveat 3 — `wait-for-person` single-ask & pre-named limit:** Pure function with no clock; returns `{:refused, :ambiguous_ask}` if one person has $>1$ open prompt, and rejects open 1-of-N circle claims (`:wrong_person`). Requires reply-to `ask_id` correlation and a separate open-claim state for 1-of-N invitations. |
| **Layer 2 Isolated Child Helper (`B-work`)** | `workflow/delegation`, `workflow/context-selection`, `workflow/prompt-assembly`, `workflow/context-compaction`, `workflow/untrusted-content` | **Caveat 4 — Do NOT hold Mother Room open via `delegation`:** `delivery/room` processes one mail at a time only while the tip Run is idle. Holding a `tool_call` child Run open for multi-day human brainstorming stalls the Mother Thread! **Fix:** Model Layer 2 `B-work` as a **separate scoped `delivery/room` or `state/conversation`** linked to the Mother Brief by artifact digest (`state/artifact`). |
| **Clay & Source Verification** | `workflow/citation`, `workflow/typed-decision`, `workflow/output-repair`, `integration/ai-text*`, `delivery/model-routing` | `citation` checks cited answers against exact given source items; `untrusted-content` prevents ingested text from issuing commands. |
| **Split `B-ledger` / `B-work` & PII Erasure** | `state/event-log`, `state/conversation`, `state/audit-log`, `state/artifact`, `state/retention-erasure`, `integration/pii-redaction`, `integration/encryption`, `state/tenant-isolation` | **Caveat 5 — Vault tenancy & jurisdiction PII gaps:** `state/retention-erasure` shreds only opaque vault refs (`v1_...`) and has **no `tenant` column or RLS** on `elzoo_vault_*` tables (hosts must namespace subject IDs per tenant and manage KEK version destruction for backups). Default `integration/pii-redaction` misses non-`+` local phone formats, names, addresses, and national IDs—requiring pluggable **Jurisdiction PII Tokenizers** at ingress before immutable writes! |
| **Power Map, Schedules & Accounting** | `domain/principal`, `domain/membership`, `domain/authorization`, `domain/provider-data-policy`, `domain/kill-switch`, `state/recipe-store`, `domain/recipe-config`, `workflow/version-pin`, `state/scheduler`, `integration/jobs`, `domain/money`, `domain/journal` | **Caveat 6 — Caller-driven UTC `scheduler`:** `state/scheduler` `tick/2` and `reap/2` are caller-driven over 5-field cron or one-shot `{:at, unix_ms}` and refuse non-UTC unless a local `tz` (from the Jurisdiction Preset) is injected; shifting an event date requires atomic cancellation/redefinition of `T-7d`, `T-48h`, and `T-24h` schedules. |

---

## 2. Canonical Elzoo Candidates vs. Consumer Product / Assembly Layer

Applying `docs/capability-model.md` **Admission Rules #1–#4** (especially the
**Split Test** and keeping single-product/vertical policy out of the reusable
catalogue) trims earlier brainstorms down to **five canonical Elzoo Piece
families**, while placing domain-vertical workflows cleanly in the **Consumer
Product / Assembly layer**:

### A. Five Canonical Elzoo Piece Families (Multi-Product Reusable)

1. **`workflow/provenance-gate` *(Pure Cure Operator — Phase 1)***
   - Owns the 5 canonical provenance classes (`human-entered`,
     `computed-from-human-entered`, `ai-extracted-human-confirmed`, `ai-cleared`,
     `ai-inferred`), 5 epistemic states (`reported`, `observed`, `verified`,
     `disputed`, `corrected`), sentence-level rationale provenance tags
     (`human-originated` vs. `ai-drafted-accepted`), and the pure asymmetric
     clearing law (**AI may raise, never clear** unless Preset D explicitly
     opts in).
2. **`integration/chat-channel` + Provider Pieces *(Split per Rule #4 — Phase 1)***
   - Because messaging channels have **incompatible delivery & billing
     contracts** (e.g., 1-to-1 windowed paid-template APIs vs. free group-bot
     APIs), split like `integration/ai-text` + `integration/ai-text-<provider>`:
     one narrow normalized message/reply envelope contract plus separate
     provider Adapters (e.g., `integration/chat-telegram`,
     `integration/chat-whatsapp-cloud`) behind `runtime/adapter`,
     `integration/egress-policy`, and `delivery/idempotency`.
3. **`integration/ai-audio` + Provider Pieces *(Split Contract vs. Provider — Phase 1)***
   - Provider-neutral STT transcription and short TTS read-back interface
     behind `core/effect`, `domain/provider-data-policy`, and explicit input
     duration/byte caps (preventing runaway cost on huge voice notes). Leaves
     provenance tagging to `workflow/provenance-gate` and audio TTL expiry to
     the host pipeline.
4. **`domain/dual-control` *(Pure Cure Policy Piece — Phase 2; Unbundled!)***
   - Strictly pure M-of-N distinct-principal confirmation + cooling-off policy
     (covering both money segregation of duties [confirmer $\ne$ cash handler]
     and dual-steward Protected Spine Parameters). Unbundled from rationale
     provenance (`workflow/provenance-gate`) and unedited-acceptance streak
     monitoring (Assembly telemetry).
5. **`integration/ratahq` *(Protocol-Faithful Elixir Adapter — Phase 3; Do Not Port `RataHQ`!)***
   - Bridges `balungpisah/ratahq` (`f03127c`) into Elzoo's `core/effect`,
     `delivery/idempotency`, `delivery/effect-intent`, and
     `integration/egress-policy`.
   - **SDK Boundary Caveat:** `ratahq/sdk/elixir` (`ratahq_consumer`) is not on
     Hex, uses OTP `:json` (vs. Elzoo's `Jason == 1.4.5`), and manages a
     stateful `GenServer` over raw `:mint` connections bypassing
     `integration/http` (`Req`) and `integration/egress-policy`. The Adapter
     must either wrap `ratahq_consumer` behind explicit `egress-policy` +
     `bounded-call` boundaries or speak `api/production-consumer-v1` directly
     over `integration/http` (`Req` + OTP `:crypto` Ed25519) once admitted.
   - **Protocol-faithful:** Keeps `RataHQ`'s native `safety-report` and
     `boundary-action` record types intact at the Adapter layer; collective
     policy (double opt-in, craft-only context filtering, event-anchored peer
     witnessing) stays in the **Product / Assembly** layer.

### B. Consumer Product / Assembly Layer (Keep Out of Canonical Elzoo Catalogue Until Field-Validated!)

Per `docs/capability-model.md`, these six capabilities belong inside the
consuming product / Virtual Office application (not premature canonical Elzoo
Pieces—and only considered for promotion after real multi-product reuse):

- **Quiet Steward Handoff Assembly** (`02-v1-pilot-wedge.md`): Keep inside the
  consumer app until it beats the plain pinned chat baseline by $\ge 25\%$ in
  one willing circle.
- **Posture Dials & Preset Config:** Express via JSON Schema on existing
  `domain/recipe-config` + `state/recipe-store` + consumer precondition UI.
- **Blind Receiving / Public-RAB Witnessing:** Domain-vertical procurement
  policy (varies sharply between corporate warehouses and rural public works).
- **Contestability & Appeal Flow:** Product Assembly over task workflow,
  authorization, and legal-hold flags.
- **Fact-Only Checklists & Dead-Check Query:** Simple product-level ledger
  query over 6 cycles.
- **Phase 3 Societal Loop Primitives** (Needs Registry, Growth-Edge Matching,
  Event-Anchored Peer Witnessing): Horizon consumer layer (`Sidequest 02`).

---

## 3. Critical Host Glue Required Before Shipping the v1 Pilot

Four concrete host-level plumbing gaps must be designed cleanly inside the
consuming platform for [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md):

1. **Channel-Identity-to-`Elzoo.Principal` Binding & SIM-Recycle Revocation:**
   `integration/identity` is `deferred` in Elzoo, yet every workflow Piece
   requires a host-authenticated `verified_person`. Phone-based channels must
   bind external handles to `Elzoo.Principal` with **`auth_epoch` revocation
   and periodic/inactivity re-verification** (closing recycled prepaid SIM /
   shared family phone hijacking!).
2. **Human-Claimable Handoff State (1-of-N Open Claims):**
   Bridges `workflow/work-item`'s child-Run-only constraint and
   `workflow/wait-for-person`'s `:ambiguous_ask` / single-named-person limits
   with explicit `ask_id` / reply-to correlation.
3. **Ingress Media & PII Staging Pipeline:**
   Enforces hard voice-note duration/byte caps *before* calling STT, runs the
   pluggable **Jurisdiction PII Tokenizer** into `state/retention-erasure`
   *before* appending to immutable rooms/conversations, and auto-expires raw
   audio blobs immediately after human discrete-slot confirmation.
4. **1-Page Candlelight Visual Card Renderer:**
   `state/artifact` stores integrity-checked bytes in object storage; Level 0
   chat users need a rendered, crisp 1-page **PNG/PDF visual card** they can
   save offline, print, or forward cleanly in chat.

---

## 4. Elzoo Evolution Strategy: Consumer Pilot First, Three Targeted In-Place Evolutions Post-Pilot (Review 04)

Per [`reviews/04-carbon-high-tracks4-6-critique.md`](reviews/04-carbon-high-tracks4-6-critique.md)
(Lens 5) and `docs/capability-model.md`, **no pre-pilot hard-cut overhaul of
Elzoo** will be attempted before [`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)
passes its field kill test (`INS-055` refined). Three boundaries initially
flagged as "legacy friction" are intentional Elzoo invariants that should be
preserved rather than torn down:

- Separate `delivery/room` / `state/conversation` lifecycles for Layer 2
  `B-work` vs. synchronous `workflow/delegation` tool runs.
- Append-only non-erasable streams (`room`, `conversation`, `durable-mailbox`,
  `event-log`) paired with pre-write `state/retention-erasure` vault tokens.
- Keeping `workflow/work-item`, `workflow/wait-for-person`, and
  `workflow/approval` distinct (`docs/capability-model.md`: avoid merging
  distinct semantics into one universal mega-Piece).

**Exact Post-Pilot Seam Plan (only after the v1 pilot beats the pinned-chat
baseline by $\ge 25\%$):**
1. **2-Level `Tenant × Space` RLS & Vault Tenancy:** Wire
   `state/tenant-isolation`'s `space_column` (`elzoo_space_ids()`) into
   `state/memory-record` and `integration/search-data`, add a `tenant` RLS
   column to `state/retention-erasure` (`elzoo_vault_*`), and vault/redact raw
   chunk texts in `assembly/knowledge-ingest`'s `effect-intent` records.
2. **Reply Correlation & Dual-Control In-Place Extensions:** Add explicit
   `ask_id` reply correlation to `workflow/wait-for-person` (eliminating
   `:ambiguous_ask` for $>1$ open prompt) and `M-of-N` distinct-approver
   support to `domain/authorization` + `workflow/approval` (or companion
   `domain/dual-control` if unbundled).
3. **Admit the Phase 1 Adapter/Operator Trio:** `workflow/provenance-gate`,
   split `integration/chat-channel` + provider Adapters, and split
   `integration/ai-audio` + provider Adapters (§2A).
