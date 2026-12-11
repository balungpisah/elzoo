# Review 05B: External Cold-Read Final Sanity Audit (`8f39dd9`)

- **Target:** `balungpisah/elzoo`, branch `docs/research-ai-orchestrated-org`, commit `8f39dd9`
- **Reviewer:** External independent agent B (read-only audit; Review 04 read last)
- **Date:** 2026-12-11
- **Note:** Archived verbatim for traceability.

---

# Review 05 — Cold-Read Final Sanity Audit of the Frozen Baseline

- Target: `balungpisah/elzoo`, branch `docs/research-ai-orchestrated-org`, commit `8f39dd9`
- Scope: `docs/research/ai-orchestrated-org/` (`README`, `01`–`08`, `insights-log.md`, `simulations/01`), with Review 04 read last
- Contract spot-checks at `8f39dd9`: `docs/capability-model.md`, `registry/catalogue.json`, and the READMEs of `workflow/wait-for-person`, `delivery/room`, `delivery/trigger`, `state/scheduler`, `state/retention-erasure`, `integration/pii-redaction`, `domain/kill-switch`, `domain/principal`, `state/artifact`, `state/conversation`, `domain/provider-data-policy`, `workflow/approval`
- Method: read-only; no edits, commits or git changes were made
- Limits: channel-platform facts come from public documentation and press (see Sources) and should be re-verified; legal points are flags for counsel, not legal advice

## Verdict

**`BLOCKERS OPEN`** — three narrow blockers, all closable in one revision of `02-v1-pilot-wedge.md` with no new research track.

- The research freeze itself is sound: no Track 7 is needed, and the Review 04 fixes did not regress the `T-48h` / `T-24h` / Event-Night `BACKUP` sequence.
- The six Contract caveats in `04` §1 hold against the Piece READMEs I checked.
- The problem is that the least-hardened document in the folder is the build target. `02` is still v0.1 (`README.md:88`), and Reviews 03–04 hardened everything around it.
- The deterministic core (event record, claim state, scheduler wiring, card renderer) can start now. B1 blocks the channel adapter, B2 blocks baseline Cycle 1, and B3 blocks the first message from a real member.

## 1. Second-Order Contradictions from the Review 04 Fixes

**[HIGH] S1 — Revision supersession collides with the hard cutoff.**
- `08:30` marks every claim `:superseded` on any date, time or "material scope" shift and requires fresh confirmation.
- No rule says what happens when the shift lands inside `T-48h` (`08:31`, `02:43-47`).
- As written, a venue tweak at `T-20h` voids a confirmed steward after the cutoff has passed, which forces the acoustic fallback. That is the "forced artificial cutoff" the fix claims to prevent.
- "Material" has no owner, and each shift re-prompts everyone, which feeds the kill signal at `02:107-108`.
- `state/scheduler` refuses a one-shot `{:at, instant}` in the past (`pieces/state/scheduler/README.md:16-18`), so a recalculated checkpoint that is already behind the clock cannot even be defined.

**[HIGH] S2 — The delivery-receipt fix was applied to a frozen preset but not to the live mechanism.**
- Review 04 made Lazy Consensus fail closed without verified delivery (`07:129`).
- The v1-active `T-48h` cutoff has the same failure mode and no such guard (`02:43-47`, `07:135-138`).
- An undelivered `T-7d` invite (channel outage, paused template, spend cap) downgrades the event at `T-48h` although nobody was asked.
- `05:76-79` says a spend-cap hit "falls back to its last dated Candlelight card". Before `T-24h` of the current cycle, that card is last month's.

**[MEDIUM] S3 — `ESCALATABLE_OBJECTION` override still admits the Sponsor.**
- `07:94` mandates `Sponsor ≠ DECIDE` and `Sponsor ≠ DRIVE`.
- `07:113-118` excludes only `{DRIVE, PERFORM, DECIDE}` from the override panel, so the Sponsor is guaranteed eligible.
- Nothing says who classifies an objection as `HARD_VETO` or escalatable, or when. Reclassification is the new bypass.
- A `HARD_VETO` holder has no deputy or timeout (`07:108-112`, `07:67-69`), which creates a single unwatched blocker against `01:142-143`.

**[MEDIUM] S4 — The enum set is no longer closed.**
- `08:65` resolves disputes to `corrected` or `upheld`. `upheld` is not one of the five epistemic states (`01:119-121`, `04:48-49`).
- The five provenance classes (`01:116-118`) have no class for deterministic or system-observed facts, such as a cutoff firing, a delivery receipt or a schedule tick.
- The v1 status field "scaled down at `T-48h`" therefore cannot be tagged truthfully under Physics Law 1.

**[MEDIUM] S5 — "Three targeted evolutions" does not cover "eight limits".**
- `04:155-169`, `06:262-269` and `01:296` promise exactly three post-pilot evolutions.
- `06:253-260` lists eight Contract limits. Limits 2 and 4–8 have no owner.
- Stage 2 `max_depth = 2` (`06:237`) is unbuildable on a one-level `domain/principal` (`06:254`).
- Evolution 3 admits new Piece IDs, so it is not "in-place".
- `domain/dual-control` is both a new unbundled Piece (`04:67-72`) and an in-place extension of `authorization` + `approval` (`04:162-166`, `07:166-168`). The fork is unresolved.

**[MEDIUM] S6 — "Phase 1" Pieces are not built in Pilot Phase 1.**
- `04:45,53,61` label `provenance-gate`, `chat-channel` and `ai-audio` as "Phase 1".
- `04:167-169` and `01:289-291` admit them only after the pilot, and `02:63` uses "Pilot Phase 1" for the pilot itself.
- A builder reading `04` §2A will expect Pieces that do not exist.

**[MEDIUM] S7 — The Dispute Capability Token is underspecified.**
- `08:73-81` defines a bearer token with no expiry, revocation, rate limit or delivery path.
- At Level 0 it would be delivered over the phone channel it is designed to distrust.
- It is keyed to `ledger_entry_id`, so it cannot raise the omission disputes promised at `08:58-60`.
- Its `subject_id` does not survive that subject's own erasure.

**[MEDIUM] S8 — Dispute tagging is an unguarded pause switch in v1.**
- `08:93-95` pauses "automated downstream actions" on any attribution dispute.
- The anti-DoS safeguards (`08:71`) cover payments only.
- v1 includes "basic `disputed` tagging" (`01:295`, `08:147`) but does not define its effect on the cutoff or the card export.

**[MEDIUM] S9 — Network Law 3 contradicts the single Stage 1 node unless the Steward is tool-less.**
- `06:192-196` lists chat messages as untrusted and gives ingesting nodes zero mutating tools.
- Stage 1 is one node that ingests member chat and voice and feeds the ledger (`06:229`).
- The two fit only if the model extracts slots and deterministic code commits after a human tap. Nothing states this.

**[MEDIUM] S10 — Closed-enum endpoints are still an oracle.**
- `06:182-191` and `06:239` set no limit on parameter domain, query rate or audit.
- Repeated boolean queries can reconstruct restricted rows. This is Phase 2+.

**[MEDIUM] S11 — "Verified outbound delivery receipts" may be unobtainable on the recommended pilot channel.**
- `07:129` requires them. Group-bot channels (`05:54-55`, `05:105`) do not, to my knowledge, expose per-recipient delivery or read receipts to bots. I did not verify this in this session.
- If so, the preset is dead there or the check is vacuous. This is Phase 2+.

**[NOTE] S12 — Stale cross-references.**
- `02:3-4` says the pilot is "not yet mapped to Elzoo Pieces", while `04` §3 maps it.
- `05:6` cites `04` v0.3; it is v0.4.
- `01:3-10` says v0.5 and cites Reviews 01–02 only, yet carries Review 04 content (`01:146-148`, `01:287-297`).
- `04:4` says 24 READMEs and `04:14-15` says 14.
- `06:209-210` uses `Redacted Summary Endpoint` and `Shared Project Pod`, names the dial table at `06:239` no longer uses.
- `03:70-72` attributes "company-side capacity signals" to `01` §7, which does not list them.

**[NOTE] S13 — Small internal inconsistencies.**
- `07:67` says silence never auto-assigns a human; `07:77-78`, `07:96` and `07:143-144` let a CRIB timeout fail over to `BACKUP`.
- `07:90` marks the whole Quiet *Amanah* row "Active v1", including `Saksi → VERIFY` and `Musyawarah → DECIDE`.
- `08:122` escalates v1 disputes to *Musyawarah*, whose aggregation preset is Phase 2+ (`07:101`, `07:127`).
- `simulations/01:30-33` treats reminder timing as a Protected Parameter; `01:144-148` does not list it.

## 2. v1 Pilot Readiness

**[BLOCKER] B1 — The channel is not chosen, and each option breaks something.**
- `02` names no channel. `05:105` says one channel is universal among elders and the other suits tech-comfortable circles.
- Official business-API path, per current public documentation:
  - Contact is one-to-one. Platform-created groups cap at 8 participants, cannot adopt an existing community group, and do not support interactive messages.
  - Every `T-7d` and `T-48h` prompt falls outside the service window, so it must be a pre-approved fixed-text template. An LLM-drafted Clay brief (`02:39-41`) cannot be sent.
  - An "invitation to volunteer" risks being recategorised from utility to marketing. Marketing templates can be dropped silently by per-user caps (error 131049).
  - It needs a verified legal entity for an unincorporated circle (`05:105`).
  - Since January 2026 the platform terms bar providers whose primary function is an AI assistant. A reminder bot is probably incidental use, but that is the platform's discretion.
  - One-to-one delivery removes Visible Solidarity, creates claim races, and adds a human who forwards cards. That relay role appears in no document.
- Group-bot path:
  - The circle must migrate platforms, which confounds the A/B (baseline on the incumbent group, treatment on a new app).
  - Zero-app elders are excluded, so elder read-back, SIM recycling and template economics go unvalidated while the continuation rule still unlocks Phase 2+.
- Fix: pick one channel in `02`. State which v1 claims it cannot test. Add provisioning lead time and per-member opt-in to `02` §3.

**[BLOCKER] B2 — The A/B protocol (`02:95-113`) cannot attribute a win to the Quiet Steward.**
- The treatment bundles software with a new social protocol (rotation and guilt-free scale-down). The baseline is "pinned message + named backup" (`02:97-98`). A pinned message could state the same cutoff rule.
- A scale-down outcome is undefined. It is unclear whether it counts as an "unfilled critical role" or a "missed handoff" (`02:105`) or as designed success (`02:43-47`).
- Metric 1 counts steward, backup and scribe minutes (`02:103-104`). It excludes maintainer and operator labour and every member's time reading prompts.
- Kill signals (`02:107-108`) are collected by an unnamed party. In a *pekewuh* culture nobody tells the builder "please stop". This is the folder's own insight (`insights-log.md:276-285`).
- The design is two sequential monthly cycles per arm with no order control. A 25% difference is inside seasonal noise, and "no rise in missed handoffs" is uninformative at n = 2.
- On the template path the prompts are fixed text, so the model's only job is speech-to-text and slot extraction. The pilot can pass with zero LLM calls, which says nothing about "AI earns its place".
- Fix: a one-page protocol before baseline Cycle 1, which needs no software and can start now.
  - Give both arms the same cutoff rule.
  - Define the scale-down outcome.
  - Count maintainer minutes.
  - Name a neutral collector for kill signals.
  - State that the result is directional only.
  - Consider a deterministic-bot arm.

**[BLOCKER] B3 — The pre-launch list lacks individual consent and a named controller.**
- `02:75-76` requires consent "of one real circle". Collective consent is not each member's consent.
- Voice notes are treated as biometric data (`05:68-69`) and flow to speech and model vendors.
- The business channel's policy requires per-recipient opt-in.
- Flags for counsel under the UU PDP baseline the folder adopts (`05:103`):
  - explicit individual consent for specific-category data;
  - who the controller is for an unincorporated circle;
  - cross-border transfer to vendors;
  - minors in village groups;
  - short statutory response windows for data-subject requests.
- Fix: add a sixth pre-launch condition to `02` §3 with a per-member opt-in record and a named controller role.

**[HIGH] H1 — v1 scope is defined in four places that disagree.**
- `02:36-61` lists seven items.
- `01:295` adds discrete-slot read-back, immediate audio deletion, `disputed` tagging and a *Tabayyun* route.
- `05:34` says Level 0 MUST expose chat-native Power Map, receipt checks, contestability and erasure.
- `04:113-134` adds four host-glue seams.
- Whether erasure is in v1 decides whether the whole PII staging pipeline is built. That is roughly a factor of two in scope.
- `02:48-51` still says "read back / summarized", not discrete slots.
- Fix: make `02` the single authoritative v1 list and have the others point to it.

**[HIGH] H2 — The elder read-back path is contradictory and unbuildable as written.**
- `insights-log.md:310-312` says elders must hear the summary.
- `simulations/01:99-100` allows text or voice.
- `05:65-67` and `05:106` mandate text or button slots and discourage TTS.
- A member who sends voice because reading is hard gets text back.
- `02:86` rehearses a "non-app member". That person needs a human relay, and the relay's tap carries the relay's identity and provenance.
- Shared family phones are treated only as a hijack threat (`04:119-121`), yet they are the normal access route for this population.
- The "2 to fix" branch has no defined next step.

**[HIGH] H3 — A voice-originated claim cannot feed the cutoff rule under Working Principle 2.**
- `01:122-127` lets deterministic rules consume only `human-entered` and `computed-from-human-entered` fields.
- A claim made by voice note and confirmed by read-back is `ai-extracted-human-confirmed` (`02:36-38`).
- Either the `T-48h` rule ignores elders' claims, or the rule breaks the principle.
- Fix: decide that the confirming tap is itself a `human-entered` event that the rule consumes.

**[HIGH] H4 — Three Stage 1 Contract facts are missing from `04` §1.**
- **Room idleness:** `delivery/room` is idle only with `phase :active` and every slot settled, and a stalled turn holds the room (`pieces/delivery/room/README.md:87-88`, `:253-255`). Caveat 4 applies this to `delegation` only. On my reading, a five-day open person-ask stalls the circle's room the same way, so claim waits must live outside Runs.
- **Scheduler catch-up:** under `:skip` or `:replace`, a slot due during an outage longer than `max_availability_gap_ms` is recorded as skipped, not dispatched (`pieces/state/scheduler/README.md:52-57`, `pieces/delivery/trigger/README.md:20-23`). The cutoff and card schedules need `{:queue, n}` and a rule for a late-fired cutoff.
- **Name tokenisation:** `integration/pii-redaction` matches names only through `known`, which takes at most 64 exact, case-sensitive values (`pieces/integration/pii-redaction/README.md:32-33`). Speech-to-text spelling variants will leak into non-erasable streams (`pieces/delivery/room/README.md:263`). The safest v1 rule is that no free text enters room, conversation, mailbox or event-log.

**[HIGH] H5 — The claim state machine has undefined transitions.**
- How the backup is recruited and accepts (`02:38`, `08:30`).
- A willing volunteer at `T-40h` after a "hard" cutoff.
- A withdrawal between `T-48h` and the event.
- Card regeneration after `T-24h`.
- A human override path.
- Who approves outbound Clay. The scribe appears only in a metric (`02:103-104`), while `01:47` forbids unreviewed AI public voice and `01:136-139` requires a named owner on every prompt.

**[MEDIUM] M1 — Re-verification is named but not designed (`04:116-121`, `05:73-75`).**
- An in-band "is this still you?" proves nothing to a recycled-SIM holder.
- Inactivity-based revocation removes the least active members, who are the elders. That contradicts `insights-log.md:305-312`.
- A monthly in-person roll-call is the obvious out-of-band factor.
- A stale handle also receives gear location and dates, which is a theft risk.

**[MEDIUM] M2 — Candlelight card (`02:52-55`, `04:131-134`).**
- It contains de-tokenised contacts in a forwardable image that cannot be recalled or erased.
- It has no revision number or verification code, so forged or superseded cards are indistinguishable.
- It is generated at `T-24h` by the system it is meant to back up. A provisional card at claim time would remove that dependency.
- The renderer and schedule ticks must survive a tenant-level kill (`pieces/domain/kill-switch/README.md:28`).
- Template spend is outside `domain/quota`'s token-only units (`06:256`), so the budget cap at `02:80` does not cover it.

**[MEDIUM] M3 — Raw audio expiry is conditional on confirmation (`04:129-130`, `05:68-69`).**
- Unconfirmed notes, likely the majority, have no time limit.
- Platform and vendor copies persist regardless of the host's deletion.
- Immediate deletion also removes the only evidence for the misheard-note rehearsal (`02:86-87`).

**[MEDIUM] M4 — "Clean exit" (`02:80-81`, `01:88-91`) has no procedure over non-erasable streams.**
- If the kill rule fires, the data-destruction steps should already be written.

## 3. Blind Spots Not Raised in Reviews 01–04

**[HIGH] U1 — The Power Map omits three power holders that exist at Level 0 (`01:55-70`, `05:42-48`, `02:77-80`).**
- The channel platform reads content, can pause templates or ban the account, and sets price and policy.
- The verified umbrella legal entity owns the sender identity.
- The speech vendor receives voice.
- Physics Law 2 disclosure is incomplete without them.

**[MEDIUM] U2 — Human-psychology risks.**
- A one-of-N invite with a painless fallback invites the bystander effect. Acoustic becomes the default, and the organiser who cares coordinates out of band in uncounted minutes.
- "Scheduled or open steward" (`02:41`) makes the non-confirmer visible, so guilt returns for rotations. With a single gear owner, N is 1.
- The Friction Digest's "backup was needed" (`02:59-61`, `simulations/01:85`) is a per-person reliability record in a small circle. That is the profiling `01:297` defers.
- A visible `disputed` label on a peer's record is itself face-threatening.

**[MEDIUM] U3 — Security.**
- Spoken or typed prompt injection reaches the Stage 1 model. S9 is the mitigation.
- Habituating elders to "tap 1 to confirm" from a business sender trains them for impersonation scams.
- Card forgery, covered in M2.

**[NOTE] U4 — Regulatory and scope flags.**
- Check electronic-system-operator registration for the hosted console.
- Check template category and AI-terms exposure (B1).
- The pilot runs a strict subset of Preset A, so `02:29` should not imply the full preset is under test.

## 4. Go / No-Go

**`BLOCKERS OPEN`** — B1 (channel), B2 (test protocol), B3 (individual consent and controller).

- All three close in a single `02` v0.2 revision, which should also absorb H1, H3 and H5.
- S1 and S2 need one sentence each in `08` and `07`.
- Everything else is non-blocking and can ride along or wait for Phase 2+.
- Once that revision lands: `GO TO BUILD PILOT`, with baseline cycles started immediately.

## Sources

- [Platform terms change barring general-purpose AI chatbots (TechCrunch)](https://techcrunch.com/2025/10/18/whatssapp-changes-its-terms-to-bar-general-purpose-chatbots-from-its-platform/)
- [Business messaging Groups API documentation](https://developers.facebook.com/documentation/business-messaging/whatsapp/groups/)
- [Developer community thread on the 8-participant group cap](https://developers.facebook.com/community/threads/1084199161066371/)
- [Template categorization documentation](https://developers.facebook.com/documentation/business-messaging/whatsapp/templates/template-categorization)
- [Per-user marketing template limits documentation](https://developers.facebook.com/documentation/business-messaging/whatsapp/templates/marketing-templates/per-user-limits/)
