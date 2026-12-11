# Track 3 — End-User Delivery: Canonical Platform Topology & Field Presets

Status: Working conceptual draft (**v0.8** — Specified against Reviews 03–08
with Canonical Core + Pluggable Jurisdiction/Field Presets, updated per
`INS-083` to elevate `Path O` as primary Stage 1 channel, aligned with
[`01-conceptual-model.md`](01-conceptual-model.md) v0.5+,
[`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.7,
[`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) v0.10, and
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.5,
2026-12-11). Pre-code conceptual delivery architecture; strictly roles-only.

---

## 1. Core Strategic Decision: Elevate an Existing Virtual Office + Zero-Proxy Platform

Rather than building a second parallel backend platform, elevate an existing
Elzoo-based **Virtual Office & Zero-Proxy Embed** consumer platform:

- **Natural 1-to-1 fit for Plane 2 (Collectives):** Provides workspace tiers
  (individual, family/group, company), strict 2-level `Tenant × Space`
  isolation, team rooms, versioned shared notes with trust status, single-face
  swarms, durable human approval receipts, and `$0/seat` pooled credits.
- **Native support for strict enterprises via Zero-Proxy Embed:** Organizations
  with existing ERPs or private databases embed an SDK + outbound VPC runner
  rather than copying operational databases into a hosted SaaS.
- **Strict isolation of cross-collective social discovery (`Sidequest 02`):**
  Do **not** bolt a public cross-tenant social feed onto a tenant-isolated
  Virtual Office; cross-collective discovery & personal commons remain parked
  as a separate thin layer alongside `RataHQ`.

---

## 2. Three Progressive Human Surfaces & Governance Parity

| Surface Level | Primary Users | Interaction Mode | Non-Negotiable Guarantees |
| --- | --- | --- | --- |
| **Level 0 — Owned Sovereign Collective PWA / Optional Incumbent Chat Edge** *(v1 Pilot Default: `Path O`)* | Volunteer circles, village elders, field crews, casual participants. | No-App-Store Offline-First Collective PWA (`Path O` primary Stage 1 locked channel via `Doors.OwnedPwa`; requires iOS Add-to-Home-Screen `display: standalone` + permission for Web Push and 1 un-scored human-only run-in cycle before Baseline Cycle 1) — or optional/deferred incumbent chat channels (`Path T`/`Path W`) for future cohorts — with bounded voice notes, **discrete-slot read-back** (1-tap `Confirm`/`Fix` or Scribe-spoken read-aloud), and contact-free `Edition M.C` **Candlelight** cards (`SVG + PNG` / print / offline cache displaying `card_generated_at` & `last_verified_online_at` separately). | **Governance Parity:** Level 0 exposes native PWA/chat commands and cards for Power Map disclosure, **21-key** JCS preimage + hash receipt checks (scoped to a single `handoff_id`), terminating 5-step individual circle-scoped `STOP`, and contestability ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.7 §5). |
| **Level 1 — Separate-Origin Hosted Control Desk** | Circle maintainers (2 distinct humans), Scribes, small teams, public-fund oversight stewards. | Dedicated separate-origin web workspace (`Cache-Control: no-store`, `< 35 KiB` lazy route chunk, [`09-master-implementation-plan.md`](09-master-implementation-plan.md) §7) with WebAuthn/TOTP fresh human step-up verifications, `Edition M.C` timeline, Candlelight print drawer, guided 2-step roll-call re-binding, and post-Cycle-4 sealed A/B evaluation. | Pooled `$0/seat` usage credits under logical-operation pre-dispatch currency caps (`STT + LLM + templates`); zero browser-storage secrets; dual-maintainer / 24h-hold restartable `CleanExit`. |
| **Level 2 — Zero-Proxy Enterprise Embed** *(Phase 2)* | Regulated firms, mid-size companies, institutions with existing internal apps. | Embedded widget/SDK inside internal apps + outbound VPC runner accessing local DBs/vaults. | **Honest Model-Vendor Egress Qualification (Review 03 fix):** Keeping databases inside a company VPC does **not** keep text or figures inside the VPC during external cloud LLM calls! True VPC containment requires either **VPC-local/self-hosted inference** or **pre-egress vault tokenization** enforced by `domain/provider-data-policy`. |

---

## 3. Canonical Delivery Rules (Universal Across Every Country & Channel)

1. **Full Hosted & Level 0 Power Map Disclosure (Reviews 03, 05 & 06):**
   In any hosted Level 0/1 deployment, Physics Law 2 must disclose **every**
   actor touching member messages or state:
   - **Platform SaaS Operator:** Holds database table-owner roles (capable of
     bypassing PostgreSQL RLS), master KEKs, and global model routing.
   - **Tenant Steward Admin:** Configures collective schedules, roles, and
     rules (2 distinct circle maintainers, corporate IT admin, or municipal
     officer).
   - **External Infrastructure & Vendors:** **`Model Vendor`**, **`Speech
     Vendor`**, and either **`Owned Channel Host` + `Push-Wake Relays (FCM /
     APNs — endpoint & timing metadata with opaque zero-PII wake handles)`**
     (`Path O`, primary Stage 1) or **`Channel Platform` + `Umbrella Legal
     Entity`** (`Path T`/`Path W`, optional future incumbent cohorts), together
     with their separate third-party retention policies.
2. **Three-Way Channel Delivery Split (`1 Circle == 1 Space == 1 Dedicated Door`):**
   - *Owned Sovereign Collective PWA* (`Path O`, consumer `Doors.OwnedPwa`,
     `Milestone 2.5` elevated to **primary Stage 1 locked channel** after 1
     un-scored human-only onboarding/run-in cycle + real iOS/Android device
     rehearsals + symmetric `card_display_ack` quorum across Baseline and
     Treatment): multi-device (`1..3`) revocable WebCrypto `ECDSA
     P-256`/`Ed25519` keys signing a **20-field length-framed binary envelope**
     (`1..20`, with `18. issued_at_ms`, `19. expires_at_ms`, `20.
     challenge_nonce` framed individually), `userVisibleOnly` zero-PII VAPID
     wakeups (`delivery_fetch_ack` distinct from `card_display_ack`), native
     1-tap `Confirm`/`Fix` discrete-slot cards and Scribe shared-phone
     witnessing UI, and atomic app-shell + `Edition M.C` offline `CacheStorage`
     cards displaying `card_generated_at` and `last_verified_online_at`
     separately with the action-time rule (*"VALID FOR EDITION M.C ONLY —
     Offline cache cannot see a withdrawal made 1 minute ago; verify in group or
     with named Scribe before moving gear"*).
   - *Group-capable bot channels* (`Path T`, `integration/chat-telegram` —
     optional / deferred future-cohort incumbent path; deferred out of Milestone
     1 while `Path O` is locked): free proactive group prompts
     (`X-Telegram-Bot-Api-Secret-Token` verified), accepted `T-7d` group
     `message_id` quorum before cutoff, and addressed/reply-to return paths.
   - *1-to-1 windowed business APIs* (`Path W`,
     `integration/chat-whatsapp-cloud` — optional / deferred future-cohort
     incumbent path; deferred out of Milestone 1 while `Path O` is locked):
     raw-body `X-Hub-Signature-256` verified before JSON decode; 1-to-1 DMs to the
     fixed opted-in steward roster + authorized **Human Relay** group card
     forwarding matched 1-for-1 across Baseline and Treatment (quorum =
     `delivered|read` from $\ge \lceil 0.5 \times |\text{frozen roster}| \rceil$,
     min 1, `131049` excluded, plus Human Relay forward receipt). **Unofficial
     chat scrapers are forbidden.**
3. **Split Audio vs. Text/Slots 24h Staging, Late-PUT Reconciliation & Keyed-HMAC Intents:**
   - Audio blobs (`intake/`, versioning OFF, **1-day bucket lifecycle backstop**)
     and `audio_key` delete immediately when STT delivers its volatile `Sink`
     transcript into encrypted `'text_ready'` staging; `'text_ready'` deletes as
     soon as `SlotExtractor` (`reference_only: true`, in-memory `hmac_key`
     verified via constant-time `:crypto.mac`) writes `'slots_ready'`;
     `'slots_ready'` deletes on confirm/withdraw/supersede/`STOP`/`expires_at_ms`
     (retaining content-free object-key reconciliation across a 25h sweep whenever
     `put_uncertain = true`).
4. **Format-2 Scoped Vaulting & WebAuthn/TOTP Step-Up Re-Binding:**
   Both `call_sign` and `handle` are vaulted under circle-scoped subjects in
   Format-2 `state/retention-erasure` (`scoped_vault/1`). Handle re-binding
   requires fresh human step-up verification and notifies Maintainer #2.
5. **Logical-Operation Pre-Dispatch Spend Reservations (Parsed-Duration STT Only):**
   Atomic per-month currency reservations (`UNIQUE logical_operation_id`) cover
   **STT (strictly validated container-parsed `<= 120.0s` durations rounded
   `ceil` to the billing unit; unparseable durations refused locally with zero
   spend and manual Scribe fallback) + LLM + paid templates**, keeping cutoffs,
   `/receipt`, `Edition M.C` cards, and free out-of-band Maintainer alerts
   operational at zero balance.

---

## 4. Universal Hosting & Unit-Economics Pattern

- **Volunteer / Grassroots Circles:** Pooled `$0/seat` usage credits under a
  hard monthly prepaid cap in local currency + bus factor $\ge 2$ maintainers.
- **Public / Municipal Bodies:** Fixed annual local-currency budget ceiling
  (*prepaid annual terms* tolerant of disbursement lag) + local tax invoicing
  compliance + coexistence with statutory treasury systems.
- **Commercial Enterprises:** Standard B2B subscription or single-tenant VPC
  embed justified by measurable coordination-time and variance baselines.

---

## 5. Pluggable Jurisdiction & Field Presets (Reference Preset: **Indonesia**)

Keeping the canonical architecture (§§1–4) universal allows each country or
region to plug in a concrete **Jurisdiction & Field Preset**. Below is the
validated **Indonesia Field Preset** derived from Review 03:

| Dimension | Indonesia Field Preset Specification |
| --- | --- |
| **Legal Baseline & Anchors** | **UU PDP (Law 27/2022)** for personal data, **PKWT** labor rules (fixed-term non-renewal carries no cause requirement), **LPSK** strictly for criminal proceedings (not routine SME internal disputes), **Permendagri 20/2018 + Siskeudes** coexistence for *Desa* (never claiming payout hooks over Siskeudes), and **BPD / *Musdes* / *Inspektorat Daerah*** for villages (with explicit BPD-capture & cross-branch retaliation disclaimers). |
| **PII & Identity Pack** | Custom ingress tokenizer covering local `08xx` phone formats (without `+`), 16-digit **NIK**, and personal names/addresses before room/log writes; **60–90 day prepaid SIM-recycle (*kartu hangus*)** `auth_epoch` re-verification. |
| **Messaging & Channel Reality** | **WhatsApp** is universal among Indonesian elders/villages, while **Telegram** works well for tech-comfortable v1 pilot circles. For WhatsApp circles, official **Meta WhatsApp Business Cloud API** enforces 1-to-1 DMs (no normal group bots), 24h window + **paid pre-approved Utility Templates** for proactive `T-7d`/`T-48h` prompts, and **Meta Business Verification (NIB / PT / Yayasan)**—requiring a verified umbrella host for unincorporated *Simpul* plus forwardable 1-page group cards. Unofficial WA scrapers remain banned. |
| **Language & Voice Pack** | Expect heavy code-switching across Bahasa Indonesia, Javanese (*Ngoko/Krama*) or regional dialects, and Arabic terms (*amanah, mukadimah, tabayyun, sambatan, enem atus ewu, ora sido*) over street/mosque noise. Mandatory discrete-slot text/button read-back confirmation (avoiding robotic TTS over mangled dialect numbers) + immediate raw-audio deletion. |
| **Payment & Budget Pack** | **QRIS / Rupiah** prepaid top-ups for grassroots *urunan* caps; **fixed annual Rupiah *Pagu Anggaran*** + local **PPN/PPh via PKP entity** on annual prepaid terms for village *APBDes* (surviving seasonal *pencairan* delays). |
| **Time Zone** | Explicit `Asia/Jakarta` (WIB), `Asia/Makassar` (WITA), or `Asia/Jayapura` (WIT) injected into `state/scheduler` (never defaulting to raw UTC). |

---

## 6. Parked for Dedicated Exploration (`Sidequest 02`)

- **Cross-Collective Social Discovery & Personal Commons:** Navigating open
  needs, apprenticeships, personal growth tracking, and portable `RataHQ`
  passports across separate tenant-isolated collectives remains explicitly
  parked until the v1 Quiet Steward pilot passes its A/B field test.
