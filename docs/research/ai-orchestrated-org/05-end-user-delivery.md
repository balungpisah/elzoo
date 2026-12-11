# Track 3 — End-User Delivery: Canonical Platform Topology & Field Presets

Status: Working conceptual draft (**v0.5** — Hardened against Reviews 03–06
with Canonical Core + Pluggable Jurisdiction/Field Presets, and aligned with
[`01-conceptual-model.md`](01-conceptual-model.md) v0.5+,
[`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.4,
[`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) v0.7, and
[`09-master-implementation-plan.md`](09-master-implementation-plan.md) v0.2,
2026-12-11). Conceptual delivery architecture only; strictly roles-only for
public repository hygiene.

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
| **Level 0 — Incumbent Chat / Browser PWA Edge** *(v1 Pilot Default)* | Volunteer circles, village elders, field crews, casual participants. | Incumbent chat channels (`Path T`/`Path W` for Cohort A) or No-App-Store Offline-First Collective PWA (`Path O` for future Cohort B; requires iOS Add-to-Home-Screen `display: standalone` for Web Push), bounded voice notes with **discrete-slot read-back** (text or Scribe-spoken read-aloud), and contact-free `Rev M.S` **Candlelight** cards (`SVG + PNG` / print / `"LAST SYNCHRONIZED"` offline cache). | **Governance Parity:** Level 0 exposes chat-native commands/cards for Power Map disclosure, reproducible JCS receipt checks, individual circle-scoped `STOP`/opt-out, and contestability ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.4 §5). |
| **Level 1 — Separate-Origin Hosted Control Desk** | Circle maintainers (2 distinct humans), Scribes, small teams, public-fund oversight stewards. | Dedicated separate-origin web workspace (`Cache-Control: no-store`, `< 35 KiB` lazy route chunk, [`09-master-implementation-plan.md`](09-master-implementation-plan.md) §7) with server-enforced step-up challenges, `Rev M.S` timeline, Candlelight print drawer, guided 2-step roll-call re-binding, and post-Cycle-4 sealed A/B evaluation. | Pooled `$0/seat` usage credits under pre-dispatch currency spend caps (`STT + LLM + templates`); zero browser-storage secrets; restartable `CleanExit`. |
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
     Vendor`**, and either **`Channel Platform` + `Umbrella Legal Entity`**
     (`Path T`/`Path W`) or **`Owned Channel Host` + `Push-Wake Relays (FCM /
     APNs — endpoint & timing metadata with opaque zero-PII wake handles)`**
     (`Path O`), together with their separate third-party retention policies.
2. **Three-Way Channel Delivery Split (Group Bots vs. Windowed 1-to-1 APIs vs. Consumer-Bridged Owned PWA):**
   Because Quiet Steward **inverts initiation** (sending proactive scheduled
   prompts at `T-7d` / `T-48h`), delivery distinguishes three structurally
   different channel models:
   - *Group-capable bot channels* (`Path T`, `integration/chat-telegram` —
     Cohort A eligible): free proactive group prompts (`X-Telegram-Bot-Api-Secret-Token`
     verified), noting privacy-mode bots see only direct replies or addressed
     commands.
   - *1-to-1 windowed business APIs* (`Path W`,
     `integration/chat-whatsapp-cloud` — Cohort A eligible): raw-body
     `X-Hub-Signature-256` verified before JSON decode; 1-to-1 DMs using
     pre-approved fixed Utility templates outside 24h (treating error `131049`
     as non-delivery evidence) + authorized **Human Relay** group card
     forwarding matched across Baseline and Treatment. **Unofficial chat
     scrapers are forbidden.**
   - *Owned Sovereign Collective PWA* (`Path O`, consumer `Doors.OwnedPwa`,
     `Milestone 2.5` — future Cohort B only after 1 human-only announcement
     cycle): multi-device revocable WebCrypto `ECDSA P-256`/`Ed25519` keys with
     13-field canonical signatures, `userVisibleOnly` VAPID wakeups (`delivery_fetch_ack`
     tracked distinctly from visible render and confirmation, falling back to
     free out-of-band Maintainer alerts when iOS standalone install/permission
     is absent or OEM battery savers throttle wakeups), and atomic app-shell +
     `"LAST SYNCHRONIZED: Rev M.S"` offline `CacheStorage` cards.
3. **Write-Ahead 24h Audio Tombstone & Reference-Only Intents:**
   - Channel Doors stream-bound remote media downloads (`<= 4 MiB`); local code
     checks byte size and container magic headers before reference-only
     `integration/ai-audio` admission.
   - Write-ahead `intake_staging` rows encrypt staged audio/text with a
     per-intake ephemeral key, enforce `expires_at_ms > now_ms` on every read,
     wipe keys/text *before* `ObjectStore.delete`, and delete the content-free
     cleanup row only after physical deletion reconciles—while `PR 1B`
     (`staged_texts` Need) keeps **zero** user text out of durable
     `EffectIntent` arguments.
4. **Vaulted Identifiers & Guided 2-Step Out-of-Band Re-Binding:**
   Both `call_sign` and `handle` are vaulted under circle-scoped subjects in
   versioned tenant-floored `state/retention-erasure`. Phone-bound handle
   changes require server-verified 2-step out-of-band roll-call re-binding
   notifying the second maintainer.
5. **Pre-Dispatch Currency Spend-Cap Reservation (No Tenant-Wide Lockout):**
   Pre-dispatch SQL currency reservations cover **STT + LLM + paid channel
   templates** (holding `:unknown` timeout reservations safely). Cap exhaustion
   halts billable dispatches only—never using a tenant-wide kill-switch that
   would block `T-48h` cutoffs, `/receipt`, `Rev M.S` card reads, or free
   out-of-band Maintainer alerts.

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
