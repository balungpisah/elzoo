# Track 3 — End-User Delivery: Canonical Platform Topology & Field Presets

Status: Working conceptual draft (**v0.4** — Hardened against Reviews 03–05
with Canonical Core + Pluggable Jurisdiction/Field Presets, and aligned with
[`01-conceptual-model.md`](01-conceptual-model.md) v0.5+,
[`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) v0.3,
[`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) v0.6, and
[`09-master-implementation-plan.md`](09-master-implementation-plan.md),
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
| **Level 0 — Zero-App / Zero-Install Edge** *(v1 Pilot Default)* | Volunteer circles, village elders, field crews, casual participants. | Existing chat channels (`Path T`/`Path W`) or zero-install Offline-First Collective PWA (`Path O`), short voice notes with **discrete-slot read-back** (text or Scribe-spoken read-aloud), and revision-stamped, contact-free 1-page visual **Candlelight** cards (`SVG + PNG` / print / offline Service-Worker cache). | **Governance Parity:** Level 0 exposes chat-native commands/cards for Power Map disclosure, receipt checks, private stop/opt-out, and contestability ([`02-v1-pilot-wedge.md`](02-v1-pilot-wedge.md) §5 is the authoritative v1 Pilot list; full self-service multi-store erasure activates in Phase 2+). |
| **Level 1 — Hosted Virtual Office Console** | Circle maintainers (bus factor $\ge 2$), Scribes, small teams, public-fund oversight stewards. | Calm, purpose-built web workspace ([`09-master-implementation-plan.md`](09-master-implementation-plan.md) §7) managing pre-launch readiness gates, revision timelines, Candlelight print/share cards, roll-call re-binding, Protected Parameters, and aggregate Friction Digests. | Pooled `$0/seat` usage credits under hard monthly spend caps; zero browser-storage secrets; clean data export/exit. |
| **Level 2 — Zero-Proxy Enterprise Embed** *(Phase 2)* | Regulated firms, mid-size companies, institutions with existing internal apps. | Embedded widget/SDK inside internal apps + outbound VPC runner accessing local DBs/vaults. | **Honest Model-Vendor Egress Qualification (Review 03 fix):** Keeping databases inside a company VPC does **not** keep text or figures inside the VPC during external cloud LLM calls! True VPC containment requires either **VPC-local/self-hosted inference** or **pre-egress vault tokenization** enforced by `domain/provider-data-policy`. |

---

## 3. Canonical Delivery Rules (Universal Across Every Country & Channel)

1. **Full Hosted & Level 0 Power Map Disclosure (Reviews 03 & 05):**
   In any hosted Level 0/1 deployment, Physics Law 2 must disclose **every**
   actor touching member messages or state:
   - **Platform SaaS Operator:** Holds database table-owner roles (capable of
     bypassing PostgreSQL RLS), master KEKs, and global model routing.
   - **Tenant Steward Admin:** Configures collective schedules, roles, and
     rules (e.g., circle maintainer, corporate IT admin, or municipal officer).
   - **External Infrastructure & Vendors:** **`Model Vendor`**, **`Speech
     Vendor`**, and either **`Channel Platform` + `Umbrella Legal Entity`**
     (`Path T`/`Path W`) or **`Owned Channel Host` + `Push-Wake Relays (FCM /
     APNs — opaque zero-PII wakeup pings only)`** (`Path O`), together with
     their separate third-party retention policies.
2. **Three-Way Channel Delivery Split (Group Bots vs. Windowed 1-to-1 APIs vs. Owned Offline-First PWA):**
   Because Quiet Steward **inverts initiation** (sending proactive scheduled
   prompts at `T-7d` / `T-48h`), delivery distinguishes three structurally
   different channel models (split into separate Elzoo provider Pieces in
   [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) §2A):
   - *Group-capable bot channels* (`Path T`, `integration/chat-telegram`):
     support free proactive group prompts, noting that privacy-mode bots see
     only direct replies or addressed commands (not ordinary unaddressed chat).
   - *1-to-1 windowed business APIs* (`Path W`,
     `integration/chat-whatsapp-cloud`): enforce 1-to-1 business messaging
     (platform-created Groups API is invite-only / 8-participant capped and
     cannot adopt existing community groups), require pre-approved fixed
     templates outside 24h (carrying Utility→Marketing recategorization, error
     `131049`, and AI-assistant policy risk), and require a verified
     legal-entity sender + an authorized **Human Relay** forwarding contact-free
     revision-stamped cards into the human group with explicit DM or
     Scribe-witnessed return paths. **Unofficial reverse-engineered chat
     scrapers are forbidden.**
   - *Owned Sovereign Collective PWA* (`Path O`,
     `integration/chat-webhook-pwa`,
     [`09-master-implementation-plan.md`](09-master-implementation-plan.md) §6):
     eliminates third-party platform fees, 24h windows, and prepaid SIM-recycle
     hijacking via phone-number-free WebCrypto device keys (`ECDSA P-256` /
     `Ed25519`), zero-PII VAPID WebPush wakeups paired with device-signed
     `delivery_ack` receipts (falling back safely to `invite_delivered = false`
     → `T-48h` Maintainer alert if iOS home-screen install is skipped or OEM
     battery saver throttles wakeups), automatic Service-Worker offline `Rev N`
     Candlelight cache, and explicit Scribe read-aloud mode.
3. **Voice STT / Biometric Privacy Hygiene & Hard Intake TTL:**
   - Enforce hard audio duration/byte caps *before* STT inference.
   - Use **discrete structured confirmation slots** (*Role / Date / Location —
     tap 1 to confirm, 2 to fix*) paired with **Scribe spoken read-aloud**
     (`witnessed_by` / `attested_for`) for non-reading elders or shared family
     phones—never attributing a Scribe's click as the elder's direct send!
   - **Hard 24h Max Intake TTL (Reviews 05A–05C fix):** Raw voice audio blobs
     and unconfirmed transcripts auto-expire at **24 hours max from intake**,
     and delete **immediately** upon confirmation, rejection, withdrawal, or
     failed transcription. Disclose speech-vendor retention separately.
4. **Zero-Free-Text Permanent Logs & Out-of-Band Identity Re-Binding:**
   Because Elzoo rooms/conversations retain text permanently and
   `integration/pii-redaction` caps exact name matching at 64 entries, Stage 1
   writes **only confirmed structured slots** (with personal refs vaulted in
   `state/retention-erasure`)—never raw chat or STT transcripts. Phone-bound
   identities use **`auth_epoch` revocation + out-of-band verification**
   (monthly in-person roll-call or maintainer check—never in-band same-number
   checks or elder-dropping inactivity timeouts).
5. **Graceful Spend-Cap Degradation (No Stale Last-Month Cards!):**
   Monthly budget caps cover **both LLM tokens AND paid channel templates**.
   Hitting the cap (`domain/kill-switch`) pauses *new LLM/template spend only*—
   reading/exporting the **current confirmed revision-stamped Candlelight card**
   (provisionally generated at confirmation, plus the Scribe's plain-chat/paper
   fallback from Cycle 1) remains available so members are never pointed to
   last month's stale card.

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
