# Track 3 — End-User Delivery: Canonical Platform Topology & Field Presets

Status: Working conceptual draft (**v0.2** — Hardened against Review 03 with
Canonical Core + Pluggable Jurisdiction/Field Presets, 2026-12-11; aligned with
[`01-conceptual-model.md`](01-conceptual-model.md) v0.5 and
[`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md) v0.3). Conceptual
delivery architecture only; strictly roles-only for public repository hygiene.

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
| **Level 0 — Zero-App Edge** *(v1 Pilot Default)* | Volunteer circles, village elders, field crews, casual participants. | Existing chat channels, short voice notes with **discrete-slot read-back**, and dated 1-page visual **Candlelight** cards (PNG/PDF/print). | **Governance Parity (Review 03 fix):** Level 0 MUST expose chat-native commands/cards for **Power Map disclosure**, **receipt checks**, **contestability**, and **data opt-out/erasure**—so Physics Laws 2 & 3 do not belong solely to web-console admins. |
| **Level 1 — Hosted Virtual Office Console** | Circle maintainers (bus factor $\ge 2$), small teams, public-fund oversight stewards. | Web workspace managing rooms, versioned shared notes, posture config, Protected Parameters, durable human approval receipts, and Friction Digests. | Pooled `$0/seat` usage credits under hard monthly spend caps; clean data export/exit; optional thin culturally tailored skins over the same API later. |
| **Level 2 — Zero-Proxy Enterprise Embed** *(Phase 2)* | Regulated firms, mid-size companies, institutions with existing internal apps. | Embedded widget/SDK inside internal apps + outbound VPC runner accessing local DBs/vaults. | **Honest Model-Vendor Egress Qualification (Review 03 fix):** Keeping databases inside a company VPC does **not** keep text or figures inside the VPC during external cloud LLM calls! True VPC containment requires either **VPC-local/self-hosted inference** or **pre-egress vault tokenization** enforced by `domain/provider-data-policy`. |

---

## 3. Canonical Delivery Rules (Universal Across Every Country & Channel)

1. **Two-Tier Hosted `Operator/Admin` Disclosure (Power Map Upgrade):**
   In any hosted Level 1 deployment, `Operator/Admin` splits into **two
   distinct human power holders**—both disclosed under Physics Law 2:
   - **Platform SaaS Operator:** Holds database table-owner roles (capable of
     bypassing PostgreSQL RLS), master KEKs, and global model routing.
   - **Tenant Steward Admin:** Configures collective schedules, roles, and
     rules (e.g., circle maintainer, corporate IT admin, or municipal officer).
2. **Channel Delivery Split (Group Bots vs. Windowed 1-to-1 APIs):**
   Because Quiet Steward **inverts initiation** (sending proactive scheduled
   prompts at `T-7d` / `T-48h`), delivery must distinguish two structurally
   different channel models (split into separate Elzoo provider Pieces in
   [`04-elzoo-piece-mapping.md`](04-elzoo-piece-mapping.md)):
   - *Group-capable bot channels* (e.g., Telegram, Slack, Discord): support
     free proactive group prompts and native group Visible Solidarity.
   - *1-to-1 windowed business APIs* (e.g., official WhatsApp Business Cloud
     API): forbid bots in normal multi-human groups and charge per proactive
     template outside a 24h window—requiring verified legal-entity senders +
     **forwardable 1-page Solidarity/Candlelight cards** for human groups.
     **Unofficial reverse-engineered chat scrapers are forbidden** (high ban
     risk on critical nights; violates upstream contract discipline).
3. **Voice STT / Biometric Privacy Hygiene:**
   - Enforce hard audio duration/byte caps *before* STT inference to prevent
     accidental budget exhaustion.
   - Use **discrete structured confirmation slots** (*Role / Date / Location /
     Amount — tap 1 to confirm, 2 to fix*) rather than prose TTS paragraphs
     that hide mangled numbers or negations.
   - **Auto-expire raw voice audio blobs immediately** after human
     confirmation (raw voice is sensitive biometric data).
4. **Pre-Write PII Tokenization & Identity `auth_epoch`:**
   Because Elzoo rooms/conversations retain text permanently, pluggable
   **Jurisdiction PII Tokenizers** must tokenize phone numbers and national IDs
   into `state/retention-erasure` *before* writing. Phone-based identities must
   carry **`auth_epoch` revocation** and periodic re-verification against
   prepaid SIM recycling and shared family devices.
5. **Graceful Spend-Cap Degradation:**
   Hitting a monthly usage cap (`domain/kill-switch`) must never corrupt state
   or drop an upcoming event—the collective falls back cleanly to its last
   dated **Candlelight** card and plain human chat.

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
