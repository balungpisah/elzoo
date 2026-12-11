# Track 2 — Elzoo Modular Component Mapping (Contract-Audited)

Status: Working research mapping (**v0.5** — Hardened against Reviews 03, 04,
and 05A/05B/05C across 24 `pieces/**/README.md` Contracts, 2026-12-11).
Pre-admission capability study against `registry/catalogue.json`,
`docs/capability-model.md`, and `balungpisah/ratahq` (`f03127c`, `sdk/elixir`).
No new Piece IDs are admitted or implemented here (per `AGENTS.md` §2, new
Piece IDs require an explicit upfront proposal).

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
| **Human Prompts & Delegated Items** | `workflow/wait-for-person`, `workflow/work-item`, `workflow/approval`, `workflow/run-approval-release` | **Caveat 2 — `work-item` is child-Run-only:** Hardcoded to `parent_run_id → child_run_id` (`acceptance: :parent`, explicitly *"no person assignee or acceptance by a person"*, and *"intents hold people's text and have no delete or erasure"*). Human-claimed *amanah* needs a separate consumer record.<br>**Caveat 3 — `wait-for-person` single-ask & pre-named limit:** Pure function with no clock; returns `{:refused, :ambiguous_ask}` if one person has $>1$ open prompt, and rejects open 1-of-N circle claims (`:wrong_person`). Requires reply-to `ask_id` correlation and a separate open-claim state for 1-of-N invitations. |
| **Layer 2 Isolated Child Helper (`B-work`)** | `workflow/delegation`, `workflow/context-selection`, `workflow/prompt-assembly`, `workflow/context-compaction`, `workflow/untrusted-content` | **Caveat 4 — Do NOT hold Mother Room open via `delegation`:** `delivery/room` processes one mail at a time only while the tip Run is idle. Model Layer 2 `B-work` (Phase 2+) as a **separate scoped `delivery/room` or `state/conversation`** linked by artifact digest (`state/artifact`). |
| **Clay & Source Verification** | `workflow/citation`, `workflow/typed-decision`, `workflow/output-repair`, `integration/ai-text*`, `delivery/model-routing` | `citation` checks cited answers against exact given source items. **`workflow/untrusted-content` marks blocks with provenance metadata and explicitly disclaims preventing prompt injection**—keep Stage 1 intake strictly tool-less/draft-only and let deterministic consumer code apply authenticated transitions (`02-v1-pilot-wedge.md` §2). |
| **Split `B-ledger` / `B-work` & PII Erasure** | `state/event-log`, `state/conversation`, `state/audit-log`, `state/artifact`, `state/retention-erasure`, `integration/pii-redaction`, `integration/encryption`, `state/tenant-isolation` | **Caveat 5 — Vault tenancy & PII redaction limits:** `state/retention-erasure` shreds only opaque vault refs (`v1_...`), has **no `tenant` column or RLS** on `elzoo_vault_*` tables (hosts must namespace subject IDs per tenant and manage KEK version destruction for backups), and does not delete artifact bytes. `integration/pii-redaction` misses non-`+` local `08xx` phones, 16-digit NIK, addresses, and matches names only via `known` (max 64 exact case-sensitive strings)—reinforcing the Stage 1 rule that **zero free-form chat/STT text** enters permanent Elzoo streams. |
| **Power Map, Schedules & Accounting** | `domain/principal`, `domain/membership`, `domain/authorization`, `domain/provider-data-policy`, `domain/kill-switch`, `state/recipe-store`, `domain/recipe-config`, `workflow/version-pin`, `state/scheduler`, `integration/jobs`, `domain/money`, `domain/journal` | **Caveat 6 — Caller-driven UTC `scheduler` & outage catch-up:** `state/scheduler` `tick/2` and `reap/2` are caller-driven over 5-field cron or one-shot `{:at, unix_ms}` (refusing past instants and non-UTC unless local `tz` is injected), dispatch **at least once** with best-effort cancel, and **silently `:skip`** overdue slots after an outage longer than `max_availability_gap_ms` unless configured with `{:queue, n}` catch-up! Cutoff/card schedules require `{:queue, n}` + revision fencing (`02-v1-pilot-wedge.md` §4). Note also `domain/provider-data-policy` checks host declarations only and cannot verify external vendor retention. |

---

## 2. Post-Pilot Canonical Elzoo Candidates vs. Consumer Product / Assembly Layer

Applying `docs/capability-model.md` **Admission Rules #1–#4** trims earlier
brainstorms down to **four post-pilot new Piece families** (plus one in-place
dual-control extension, §4), while keeping single-product workflows inside the
**Consumer Product / Assembly layer**. **None of the new Pieces below are
required or admitted during Pilot Phase 1** (`02-v1-pilot-wedge.md` runs in
consumer assembly over existing Elzoo Pieces first!):

### A. Post-Pilot Canonical Elzoo Candidates *(Admitted Only After Full Continuation Rule Passes)*

1. **`workflow/provenance-gate` *(Pure Cure Operator — Post-Pilot Wave 1)***
   - Owns the canonical provenance classes (`human-entered`,
     `computed-from-human-entered`, `system-recorded`,
     `ai-extracted-human-confirmed`, `ai-cleared`, `ai-inferred`), 5 closed
     epistemic states (`reported`, `observed`, `verified`, `disputed`,
     `corrected`), sentence-level rationale provenance tags, and the pure
     asymmetric clearing law (**AI may raise, never clear** unless Preset D
     opts in).
2. **`integration/chat-channel` + Provider Pieces *(Split per Rule #4 — Post-Pilot Wave 1)***
   - One narrow normalized message/reply envelope contract plus separate
     provider Adapters (`integration/chat-telegram`,
     `integration/chat-whatsapp-cloud`) behind `runtime/adapter`,
     `integration/egress-policy`, and `delivery/idempotency`.
3. **`integration/ai-audio` + Provider Pieces *(Split Contract vs. Provider — Post-Pilot Wave 1)***
   - Provider-neutral STT transcription and short TTS read-back interface
     behind `core/effect`, `domain/provider-data-policy`, and explicit input
     duration/byte caps. Leaves provenance tagging to `workflow/provenance-gate`
     and audio intake TTL expiry (24h max / immediate on resolve) to the host
     pipeline.
4. **`integration/ratahq` *(Protocol-Faithful Elixir Adapter — Post-Pilot Wave 3; Do Not Port `RataHQ`!)***
   - Bridges `balungpisah/ratahq` (`f03127c`) into Elzoo's `core/effect`,
     `delivery/idempotency`, `delivery/effect-intent`, and
     `integration/egress-policy` (respecting `ratahq_consumer`'s git/`:mint`
     boundary caveat). Keeps `RataHQ`'s native `safety-report` and
     `boundary-action` record types intact; collective policy stays in the
     Product / Assembly layer.

*(Note: `M-of-N` distinct-principal dual-control is resolved cleanly as an
**in-place Post-Pilot Wave 2 extension** on existing `domain/authorization` +
`workflow/approval` rather than a duplicate `domain/dual-control` Piece, §4.)*

### B. Consumer Product / Assembly Layer (Keep Out of Canonical Elzoo Catalogue Until Field-Validated!)

Per `docs/capability-model.md`, these capabilities belong inside the consuming
application until real multi-product reuse earns admission:

- **Quiet Steward Stage 1 Handoff Assembly** ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md)):
  Keep inside the consumer app until it passes the **Full Continuation Rule**
  in `02-v1-pilot-wedge.md` §6.
- **Posture Dials, Framework Presets & Work-Shape Config:** Express via JSON
  Schema on `domain/recipe-config` + `state/recipe-store`.
- **Blind Receiving / Public-RAB Witnessing, Contestability Assembly,
  Fact-Only Checklists & Phase 3 Societal Loop (`Sidequest 02`).**

---

## 3. Critical Host Glue Required for the Stage 1 Consumer Pilot

Four concrete host-level seams live inside the Stage 1 consumer application
([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) is the single authoritative
scope list):

1. **Channel-to-`Elzoo.Principal` Binding, Witnessed Attestation & Out-of-Band Re-Binding:**
   `integration/identity` is `deferred` in Elzoo. Bind direct replies to
   `{enrolled_member, event_id, revision, ask_id, exact_slots_shown}`, support
   Scribe-witnessed elder confirmations (`witnessed_by` / `attested_for`) for
   shared phones, and require **out-of-band roll-call / maintainer re-binding**
   (not in-band same-number checks or elder-dropping inactivity timeouts)
   alongside `auth_epoch` revocation.
2. **Revision-Fenced 1-of-N Human Handoff State (Outside Open `delivery/room` Runs):**
   Bridges `workflow/work-item`'s child-Run-only constraint,
   `workflow/wait-for-person`'s `:ambiguous_ask`/single-person limits, and
   `delivery/room`'s non-idle slot stall with `{event_id, revision}` fencing.
3. **Ingress Media TTL & Structured-Only Staging Pipeline:**
   Enforces hard voice duration/byte caps before STT, auto-deletes raw audio
   and unconfirmed transcripts at **24h max from intake** (and immediately on
   confirmation, rejection, withdrawal, or STT failure), writes **zero
   free-form text** to permanent Elzoo streams, and vaults personal identifiers
   in `state/retention-erasure`.
4. **Contact-Free, Revision-Stamped 1-Page Candlelight Card Renderer:**
   Renders a provisional PNG/PDF card at claim confirmation (regenerated at
   `T-24h`), contact-free by default with `{event_date, revision, generated_at,
   validity_rule}`, remaining readable even when `domain/kill-switch` pauses
   new LLM/template spend.

---

## 4. Elzoo Evolution Strategy: Consumer Pilot First, Three Post-Pilot Initiatives (Reviews 04–05)

Per [`reviews/04-carbon-high-tracks4-6-critique.md`](reviews/04-carbon-high-tracks4-6-critique.md)
(Lens 5), Reviews 05A–05C, and `docs/capability-model.md`, **no pre-pilot
hard-cut overhaul of Elzoo** will be attempted before
[`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) passes its **Full Continuation
Rule** (§6). Three boundaries initially flagged as "legacy friction" are
intentional Elzoo invariants that stay preserved:

- Separate `delivery/room` / `state/conversation` lifecycles for Layer 2
  `B-work` vs. synchronous `workflow/delegation` tool runs.
- Append-only non-erasable streams (`room`, `conversation`, `durable-mailbox`,
  `event-log`) paired with pre-write `state/retention-erasure` vault tokens.
- Keeping `workflow/work-item`, `workflow/wait-for-person`, and
  `workflow/approval` distinct (no universal mega-Piece).

**Exact Post-Pilot Roadmap (unlocked only after the Full Continuation Rule in
`02-v1-pilot-wedge.md` §6 passes):**
1. **In-Place Evolution 1 — 2-Level `Tenant × Space` RLS & Vault Tenancy:**
   Wire `state/tenant-isolation`'s `space_column` (`elzoo_space_ids()`) into
   `state/memory-record` and `integration/search-data`, add a `tenant` RLS
   column to `state/retention-erasure` (`elzoo_vault_*`), and vault/redact raw
   chunk texts in `assembly/knowledge-ingest`'s `effect-intent` records.
2. **In-Place Evolution 2 — Reply Correlation & Dual-Control:** Add explicit
   `ask_id` correlation to `workflow/wait-for-person` and `M-of-N`
   distinct-approver requirements to `domain/authorization` +
   `workflow/approval` (resolving the earlier duplicate `domain/dual-control`
   fork).
3. **New Piece Admission — Post-Pilot Wave 1 Trio:** Admit
   `workflow/provenance-gate`, split `integration/chat-channel` + provider
   Adapters, and split `integration/ai-audio` + provider Adapters (§2A).

*(The remaining Stage 2 Contract limits audited in
[`06-ai-network-topology.md`](06-ai-network-topology.md) §5—such as
`domain/principal` 1-level delegation, cross-Run loop guards, multi-unit
persistent budgets, and division-scoped kill-switches—remain explicitly
host-owned unless separately justified and proposed in Phase 2+.)*
