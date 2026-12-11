# Review 03: Independent Cold-Read Audit of Tracks 1–3 & v0.5 Corpus (`gemini-4-carbon-high`)

Date: 2026-12-11. Cold-read red-team and systems-architect audit across all 14
files under `docs/research/ai-orchestrated-org/`, cross-checked read-only
against `docs/capability-model.md`, `registry/catalogue.json`, 14
`pieces/**/README.md` Contracts, and `balungpisah/ratahq` (`f03127c`:
`sdk/elixir`, `api/production-consumer-v1`,
`knowledge/trust/evidence-flow-trust.md`). Preserved verbatim.

---

### Verdict
`01-conceptual-model.md` (v0.5) and `02-v1-pilot-wedge.md` (v0.1) are coherent
and disciplined. **Tracks 1–3 and Simulation 03 (`03`, `04`, `05`,
`simulations/03`, `INS-042`–`INS-048`) smuggle deferred v0.5 scope back in,
break `AI may raise, never clear` on ambient chat gratitude, misstate six
`ready` Elzoo Piece Contracts and four `RataHQ` protocol/math invariants, and
overlook hard Indonesian field constraints (WhatsApp Cloud API group ban + 24h
billing, *Siskeudes* / BPD capture, Javanese/Indonesian voice STT errors, and
`08xx`/NIK PII redaction).**

---

### 1. Track 1 (`03-societal-ecosystem-ratahq.md`, `INS-041`–`INS-045`, `simulations/03-village-gotong-royong.md`)

1. **Primitive #2 (*Living Humans*) smuggles `INS-004`, `INS-018`, and `INS-019` back into Plane 2 (`03` §2):**
   - `01-conceptual-model.md` §7 explicitly deferred **Plane 1 personal vaults**,
     **worker profiling / talent placement (`INS-004`)**, and **company-side
     capacity signals (`INS-022`)**.
   - Yet `03` §2 puts *"active growth edges, capacity & season, personal
     direction"* into Primitive #2 and has Quiet Steward match needs to stretch
     edges. With Plane 1 OFF and `RataHQ` storing only contribution
     claims/evidence (not personal capacity or career goals), Primitive #2 has
     **no valid custody home**: storing it in Plane 2 hands an employer's
     `Operator/Admin` a worker-profiling and capacity-tracking database.
2. **Two-way employer trust symmetry (`03` §2 line 76) fails under `RataHQ`'s authority model:**
   - In `RataHQ` (`api/production-consumer-v1/README.md`), **the platform
     workload signs all evidence inside its own `application_id`**,
     `platform_handle` is valid **only as an actor (never a `subject_handle`)**,
     and reading any trust opinion or projection requires an active
     `Owner-Presentation-Grant-Id` registered by the owning application's
     workload token. An employer running its own Plane 2 `application_id` can
     refuse to sign unfavourable `"late payment"` evidence against itself or
     withhold/withdraw its own presentation grant. Two-way employer reputation
     works **only** through an independent third-party/cooperative
     `application_id`.
3. **`INS-045` (Unsolicited Peer Witnessing / "Silent Harvest") breaks Working Principles 1–3 AND four real `RataHQ` contracts (`03` §4, `04` #11):**
   - **Provenance & Minimisation Catch-22:** You cannot simultaneously have
     *"silent harvest / zero noisy bot popups"* and `AI may raise, never clear`.
     - If an LLM passively scans group chat to classify `"thanks"` vs. specific
       craft gratitude and submits `activity-attested` / `vouch` records
       without prompting humans, it is (a) running **always-on ambient chat
       surveillance** (violating Working Principle 1 data minimisation & UU PDP
       purpose limitation), and (b) committing durable external trust effects
       from **`ai-inferred` / `reported`** output (violating Working Principles
       2 & 3; vulnerable to Indonesian/Javanese sarcasm, polite
       coordinator-thanking when junior crew did the work, and banter).
     - If it prompts the thanker + recipient to upgrade to
       `ai-extracted-human-confirmed` + double opt-in, *"silent harvest / zero
       noisy bot popups"* dies and *pekewuh* Kudos-prompt friction returns.
     - Buffering unconsented shadow dossiers locally in Plane 2 *"until the
       recipient later opts in"* (`03` line 144) violates Working Principle 1 &
       3 Contestability (hidden performance files a subject cannot inspect or
       contest).
   - **Four hard `RataHQ` (`f03127c`) mismatches:**
     1. *Control-roster zeroing (`g = 0`):* `Session.enrol_member/3` creates an
        `"unclaimed"` application-local handle. Per `evidence-flow-trust.md`
        (§"Signal classes" & §"At HEAD"), *"Members come from the
        governor-signed continuity roster... any other member has `unknown`
        control and may be a target **but never a source or referee**"*
        (`g = 0` → `no-reachable-referee`), and **no opinion computes at all**
        without an offline governor-signed `ratahq-trust-release/1` + server
        restart (`release-unavailable`; zero-config defaults are explicitly
        marked *"Pending — not in the code"*).
     2. *`submit_typed_claim` vs. `submit_evidence_record`:*
        `submit_typed_claim` requires `Owner-Presentation-Grant-Id` +
        `Expected-Participation-Epoch` **at write time** (cannot "harvest
        first, consent years later"), and any membership transition advances
        the epoch and invalidates prior grants. `submit_evidence_record`
        (`kind: "assessment"`, `meaning: "observation"`) requires both
        `actor_handle` and `subject_handle` to be Active enrolled members
        **before write** (violating double-opt-in if enrolled silently).
     3. *No independent `/me` claim ceremony + single-app `trust-opinion`:* At
        `f03127c`, `"unclaimed"` members have *"no independent claim or
        platform rejoin ceremony available yet"*; `/subject/invitations/redeem`
        requires a public HTTPS **OIDC IdP** (not WhatsApp/phone). Moreover,
        `POST /api/v1/passport/trust-opinion` computes strictly over **the
        calling application's own evidence**—cross-app portability (`sources`,
        max 8) exists only on `/projection` and requires each source app to
        register a standalone grant matching the exact `grant_id`, `purpose`,
        `recipient`, and `period`.
     4. *Transitive referral leakage:* In `evidence-flow-trust.md` §3 & §11,
        `activity-attested` and `vouch` **both build outgoing referral edges
        (`P_su`)**, and without resolution records every judge relays `q0` from
        favourable experience alone—so unverified chat thanks from an anchor
        grants transitive referral power.
4. **Simulation 03 (`simulations/03-village-gotong-royong.md`) fails four Indonesian *Desa* realities:**
   - ***Siskeudes* / Permendagri 20/2018 collision:** Branch 1 (line 49) claims
     *"payment releases only when PO, blind receipt, and invoice match."* Real
     *Dana Desa / APBDes* payouts execute through mandatory **Siskeudes**
     (*SPP* verified by *Sekdes*, approved by *Kepala Desa* as PKPKD, paid by
     *Kaur Keuangan* / regional bank CMS). Quiet Steward has zero
     payment-blocking hook over Siskeudes; claiming deterministic payment halt
     overstates software authority (Working Principle 5).
   - **BPD capture & Kades-owned `Operator/Admin`:** In real Indonesian
     villages, the *Operator Desa* (who would run Plane 2 `Operator/Admin`) is
     a direct subordinate of the *Kepala Desa*, BPD capture via kinship/*tim
     sukses* is the #1 documented *Dana Desa* failure mode, and *Inspektorat
     Daerah* conducts periodic/reactive Kabupaten audits, not weekly
     operational dispute triage.
   - **Blind receiving is physically broken on rural village deliveries:**
     Statutory village transparency mandates public ***Papan Informasi Proyek*
     + *Musdes RAB*** banners on-site, and truck drivers hand over a paper
     ***Surat Jalan*** stating the exact quantity upon arrival—so PO targets
     are never hidden from hamlet receivers. Worse, village road kickbacks
     happen on **bulk loose materials (*pasir, batu split, tanah urug* by
     *ritase/kubikasi* and grade)** or *toko bangunan* price cashback, where
     bag-counting and WhatsApp photos cannot deterministically three-way-match
     cubic meters.
   - **Cross-branch social retaliation:** Branch 1 and Branch 2 share the exact
     same 400-household social graph. Flagging a village elite's cement
     delivery in Branch 1 risks immediate social/administrative retaliation
     (*surat pengantar*, *bansos/BLT* lists, *rembug warga* ostracism) in
     Branch 2. Sim 03 omits the honest non-software limit that Sim 02 stated
     for PKWT labor.

---

### 2. Track 2 (`04-elzoo-piece-mapping.md` & `INS-046`)

1. **Fact-check of "~85% ready": ungrounded denominator + 6 concrete Contract mismatches in cited `ready` Pieces:**
   - `"~85%"` has no valid denominator (even by count, ~38 cited of ~51 mapped
     items is ~74%, and 100% of the domain/channel seam for the v1 pilot is
     unbuilt). More critically, per `docs/capability-model.md` (*"source
     dependencies and semantic compatibility are separate"*), six cited `ready`
     Pieces **do not match** how `04` §2 uses them:
     1. **`workflow/work-item` cannot assign to a human or take human acceptance:**
        `work-item` (`README.md` lines 3, 111, 220–222) is hardcoded to **one
        item delegated from `parent_run_id` to `child_run_id`**
        (`UNIQUE (tenant, child_run_id)`), `acceptance: :parent` only,
        explicitly stating **"No... person assignee or acceptance by a
        person"** (listed under unbuilt `Kept open`) and **"Intents hold
        people's text and have no delete or erasure."**
     2. **`delivery/room` & `state/conversation` cannot erase raw chat text (UU PDP trap):**
        `delivery/room` (`README.md` line 264: *"Mail payloads and carries hold
        people's text and have no delete or erasure"*) and `state/conversation`
        (`README.md` line 155: pruning `low_water > 0` makes `start_link/1`
        fail `{:error, :damaged}`) store text permanently.
        `state/retention-erasure` **only** shreds opaque vault refs (`v1_...`),
        has **no `tenant` column or RLS** on `elzoo_vault_*` tables (relying on
        host-prefixed `subject` strings + host KEK version destruction for
        backups), and `integration/pii-redaction` (`README.md` line 82)
        **misses phone numbers without `+` (standard Indonesian `0812...`!),
        names, addresses, and 16-digit NIK**, with **no rehydration**. Any raw
        chat/transcript appended before Indonesian-aware vault tokenization
        permanently defeats UU PDP erasure.
     3. **`workflow/wait-for-person` fails on >1 open prompt (`:ambiguous_ask`) and 1-of-N open invitations:**
        Pure function with no timer (`delivery/time` unused);
        `route(asks, verified_person)` returns `{:refused, :ambiguous_ask}`
        whenever one steward has two open prompts (e.g., *amanah* invite +
        voice read-back confirm), and refuses open circle claims
        (`:wrong_person` for anyone except one pre-named `person_id`).
     4. **`workflow/delegation` blocks the Mother Room if misused for multi-day Layer 2 `B-work`:**
        `delegation` grants authority for a bot's `tool_call` child Run (1
        delegation level in `domain/principal`). Because `delivery/room`
        processes one message at a time only while the tip Run is **idle**
        (`README.md` lines 5, 253), holding a `tool_call` open while a human
        brainstorms in Layer 2 stalls the entire Mother Thread! Layer 2
        `B-work` must be a **separate scoped `delivery/room` or
        `state/conversation`**, linked by brief artifact digest.
     5. **`state/scheduler` has no loop, defaults to UTC-only, and lacks relative event-offset semantics:**
        `tick/2` and `reap/2` are caller-driven over five-field cron or
        one-shot `{:at, unix_ms}` (refusing non-UTC unless `tz` is injected for
        `Asia/Jakarta` / `Asia/Makassar` / `Asia/Jayapura`). Shifting an event
        date requires atomic host cancellation/redefinition of `T-7d`, `T-48h`,
        and `T-24h` schedules.
     6. **`ratahq_consumer` SDK (`sdk/elixir`) conflicts with Elzoo's HTTP/provider discipline:**
        `ratahq_consumer` is **not on Hex** (git sparse dep), uses OTP `:json`
        rather than Elzoo's `Jason == 1.4.5`, and runs a stateful `GenServer`
        opening raw per-request `:mint` connections—bypassing Elzoo's
        `integration/http` (`Req`), `integration/egress-policy`, and
        `runtime/bounded-call`.
2. **Audit of the 11 candidates against `docs/capability-model.md` (Admission Rules #1–#4):**
   - **5 Genuinely Canonical Pieces (after Split-Test fixes):**
     - `#1 workflow/provenance-gate` (strong multi-product Cure Operator).
     - `#3 integration/chat-*` (**fails Rule #4 Split Test as one Piece**:
       WhatsApp Cloud API's 24h window/paid templates/1-to-1 WABA rules and
       Telegram's free group-bot model have incompatible delivery Contracts;
       split like `ai-text` + `ai-text-<provider>`).
     - `#4 integration/ai-audio` (valid gap; split contract vs. provider Piece,
       and keep provenance tagging in the caller/`provenance-gate`, not the
       transport Adapter).
     - `#6 domain/dual-confirmation` (**fails Rule #4 as bundled**: extract
       pure M-of-N distinct-principal + cooling-off policy as the canonical
       Piece; move sentence-rationale provenance to `provenance-gate` and
       unedited-streak counting to Assembly telemetry).
     - `#10 integration/ratahq` (**remove product policy from Adapter**:
       `RataHQ` natively supports non-trust-scored `safety-report` and
       `boundary-action` records; keep the Adapter protocol-faithful over
       `effect-intent` + `egress-policy`, and enforce Quiet Steward's
       "craft-only / double opt-in" policy in the Product/Assembly).
   - **6 Candidates Are Product / Domain-Vertical Logic, NOT Canonical Elzoo Pieces:**
     - `#2 assembly/quiet-steward-handoff` (keep inside consumer app until the
       25% A/B pilot kill test passes, honoring `README.md` line 9),
       `#5 domain/posture-policy` (100% Quiet Steward product config → JSON
       Schema on `domain/recipe-config` + `state/recipe-store`),
       `#7 domain/blind-receiving` (single-vertical ERP procurement rule),
       `#8 workflow/contestability` (product Assembly over task workflow +
       auth/legal-hold), `#9 workflow/fact-check` (trivial 6-cycle `0% "no"`
       product query), and `#11 Societal Loop family` (horizon Product /
       `Sidequest 02`).
3. **Critical missing glue omitted from Track 2:**
   - **Chat-identity-to-`Elzoo.Principal` binding & Indonesian prepaid SIM-recycle revocation**
     (`integration/identity` is `deferred` in `catalogue.json`, yet every Piece
     requires a host-authenticated `verified_person`; recycled *kartu hangus*
     phone numbers after 60–90 days and shared family phones silently inherit
     `Elzoo.Principal` authority without `auth_epoch` re-verification!).
   - **Human-assignee / 1-of-N open-claim state** (bridging
     `workflow/work-item`'s child-Run-only restriction).
   - **Ingress media/PII staging pipeline** (audio duration/byte cap before STT
     so a 30-minute voice note doesn't burn the monthly *urunan* cap +
     Indonesian `08xx`/NIK tokenization into `state/retention-erasure` *before*
     immutable room/log writes + reply-to `ask_id` correlation).
   - **1-page Candlelight visual renderer** (`state/artifact` stores raw bytes
     in S3/MinIO; elders need a rendered 1-page PNG/PDF card in WhatsApp).

---

### 3. Track 3 (`05-end-user-delivery.md` & `INS-047`–`INS-048`)

1. **Platform verdict & Level 0/1/2 surface audit:**
   - Elevating one Elzoo-based Virtual Office + Zero-Proxy backend and
     isolating cross-tenant social discovery into `Sidequest 02` (`INS-048`) is
     **sound**.
   - **Level 0 Governance Blindness (Priesthood Regression):** Track 3 puts
     Posture Dials, Power Map, receipts, and Protected Parameters on **Level 1
     (Web Console)** while elders and volunteers live 100% on **Level 0
     (Chat/Voice)**. Without chat-native Power Map disclosure, receipt
     verification, contestability, and UU PDP opt-out/erasure commands on
     Level 0, Physics Laws 2 & 3 exist only for web-console admins.
   - **Public-repo hygiene leak (`05` line 54):** Despite lines 6–8 promising
     roles-only public prose without internal consumer wiring, line 54 names
     internal consumer table/component identifiers ([redacted private
     consumer identifiers]). Scrub to generic terms.
2. **WhatsApp Cloud API vs. Telegram reality in Indonesia (Hits the v1 Pilot Directly!):**
   - In rural *Desa* and *Maiyah Simpul*, WhatsApp is universal infrastructure
     while Telegram has near-zero elder adoption (requiring Telegram violates
     Zero-App Inclusion).
   - **Critical architectural wall:** Official **Meta WhatsApp Business Cloud
     API does NOT allow bots inside normal multi-human WhatsApp Groups**
     (1-to-1 business chat only) AND enforces a **strict 24-hour
     customer-service window**. Because Quiet Steward **inverts initiation**
     (`T-7d` invite, `T-48h` cutoff), *every* proactive prompt fires **outside**
     the 24h window—requiring **paid, pre-approved Meta Utility Templates** and
     **Meta Business Verification (NIB / PT / Yayasan)** (which an
     unincorporated *Simpul* lacks!), while 1-to-1 DMs erase group-wide
     *"Visible Solidarity"* unless paired with a forwardable group card.
     Unofficial WA Web bridges (`baileys`/`whatsmeow`) risk sudden number bans
     on Event Night and violate Elzoo upstream rules. Track 3 must state this
     trade-off explicitly (e.g., Telegram group for tech-comfortable pilot
     circles vs. verified-host WABA 1-to-1 + forwarded Candlelight/Solidarity
     card for WhatsApp circles).
3. **Javanese / Indonesian code-switched voice STT & biometric privacy:**
   - Field voice notes mix Bahasa Indonesia, Ngoko/Krama Javanese (or regional
     dialects), and Arabic terms (*amanah, mukadimah, tabayyun, sambatan, enem
     atus ewu, ora sido*) over street/mosque background noise. Cloud STT
     frequently mangles regional numbers and negations, robotic Indonesian TTS
     confuses regional elders, and raw voice audio is biometric personal data
     sent to a `Model Vendor`. Read-back must use **discrete structured slots +
     1-tap confirm/correct** (not prose paragraphs) and **auto-expire raw audio
     blobs immediately after confirmation**.
4. ***Urunan* & *APBDes* payment/procurement mechanics:**
   - Grassroots *urunan* needs domestic **QRIS / Rupiah** prepaid top-ups with
     fail-safe degradation to Candlelight/plain chat when `domain/kill-switch`
     hits the monthly cap.
   - Village *APBDes* / *ADD* cannot fund open-ended USD token burn:
     Permendagri 20/2018 / Siskeudes procurement requires a fixed annual Rupiah
     ceiling (*Pagu Anggaran*), local tax withholding (*PPN/PPh* via a local
     PKP entity), and survives multi-month *pencairan* delays only on annual
     prepaid terms.
5. **Power Map gap in Hosted Level 1 vs. Zero-Proxy Level 2:**
   - **Hosted Level 1 splits `Operator/Admin` into two distinct actors:** (a)
     the **Platform SaaS Operator** (holds DB table-owner roles—which
     `state/tenant-isolation` notes can bypass RLS—plus master KEKs and model
     routing) and (b) the **Tenant Steward Admin** (*Simpul* maintainer or
     *Kades*'s *Operator Desa*). Physics Law 2 must disclose *both*.
   - **Zero-Proxy Level 2 overclaims VPC containment (`05` line 55):** Keeping
     PostgreSQL inside the company's VPC does **not** keep financial figures or
     contract clauses inside the VPC during Layer 2 (`B-work`) LLM analysis if
     the outbound VPC runner calls an external cloud **`Model Vendor`**! True
     VPC containment requires either VPC-local/self-hosted inference or
     pre-egress vault tokenization under `domain/provider-data-policy`.

---

### 4. Four Surgical Edits to Make the Corpus Crystal-Clear & Action-Ready

1. **Replace `INS-045` "Silent Chat Harvest" with Event-Anchored Peer Attestation & Align `03` with Real `RataHQ` (`f03127c`):**
   - Kill passive group-chat gratitude scraping in `03` §4, `04` #11, and
     `insights-log.md` (`INS-045`): trigger peer witnessing **only at explicit
     activity close/reconciliation** via human-confirmed input
     (`ai-extracted-human-confirmed`, zero leaderboards, double opt-in before
     `enrol_member`). Keep Primitive #2 personal growth/capacity state **out of
     employer Plane 2** until Plane 1 exists; require an **independent neutral
     `application_id`** for two-way employer ratings; and state `RataHQ`'s
     actual HEAD requirements (governor-signed `ratahq-trust-release/1` +
     continuity-roster control groups so sources aren't `g = 0`, single-app
     `trust-opinion` vs. grant-bound `/projection`, and OIDC `/me` scope).
2. **Ground `simulations/03-village-gotong-royong.md` in *Siskeudes*, BPD-Capture Defenses & Bulk-Material Reality:**
   - Reframe Branch 1 from *"software blocks payment"* to **pre-*SPP*
     completeness & public *Musdes*/noticeboard audit transparency alongside
     mandatory Siskeudes**; replace fake secret-PO blind receiving with
     **public-RAB + rotating non-TPK villager/BPD physical witness + geotagged
     delivery/ritase receipt**; disclose *Kades*-subordinate *Operator Desa* /
     BPD capture risks; and add the **cross-branch social retaliation
     disclaimer**.
3. **Re-baseline `04-elzoo-piece-mapping.md` Around True Piece Contracts & `docs/capability-model.md`:**
   - Drop `"~85% ready"`, document the **6 `ready` Piece Contract caveats**
     (`work-item` child-Run-only, non-erasable text in
     `room`/`conversation`/`work-item` requiring ingress `08xx`/NIK
     tokenization into `retention-erasure`, `wait-for-person` `:ambiguous_ask`
     + 1-of-N gap, separate Room for Layer 2 `B-work` so `delegation` doesn't
     stall Mother Room, caller-ticked `tz` `scheduler`, and `ratahq_consumer`
     git/`:mint` vs. `integration/http`+`egress-policy`), trim the 11
     candidates to **5 canonical Pieces** (`provenance-gate`, split
     `chat-whatsapp`/`chat-telegram`, split `ai-audio`, unbundled
     `dual-control`, protocol-faithful `integration/ratahq`) +
     **Product/Assembly layer**, and add **Chat-to-`Elzoo.Principal` binding
     (with SIM-recycle `auth_epoch` revocation)** + **1-page Candlelight card
     rendering**. Also update `README.md` lines 9–10 so it no longer
     contradicts `04-elzoo-piece-mapping.md`.
4. **Harden `05-end-user-delivery.md` on WhatsApp Cloud API Limits, Level 0 Power-Map Parity, Two-Tier `Operator/Admin`, and Level 2 Model-Vendor Egress:**
   - State Meta WhatsApp Cloud API's **no-group-bot + 24h paid Utility Template
     + NIB verification** constraint explicitly (contrasted with Telegram group
     bots for tech circles, banning unofficial WA scrapers); add **Level 0
     chat-native Power Map / receipt / contestability / erasure commands** and
     **discrete-slot voice read-back with immediate audio TTL deletion**; split
     Hosted `Operator/Admin` into **Platform SaaS Operator vs. Tenant Steward
     Admin**; qualify Level 2 Zero-Proxy VPC claims with **Model Vendor
     inference egress**; add QRIS/*APBDes* fixed-ceiling procurement reality;
     and scrub the two internal consumer identifiers on line 54.
