# Cold-read red-team audit: Master Implementation Plan v0.1 (Draft PR #1616)

## 1. Pin, method and files

- Commit verified: `81e048bfe7e6976d586a69794f575dde5f8f166f`. `git rev-parse FETCH_HEAD` and the remote branch tip gave this SHA.
- Method: read-only (`git show <sha>:<path>`, `git grep <sha>`). No file edit, no commit, no change to the working tree.
- Order: I wrote the findings before I opened `reviews/`. I read the reviews last.
- Short names: `09` = `docs/research/ai-orchestrated-org/09-master-implementation-plan.md`. `01`–`08`, `README` and `insights` are in the same folder. Piece paths start at `pieces/`.

Read in full:
- `09`, `02`, `04`, `05`, research `README.md`
- `docs/capability-model.md`, `docs/cure-notes.md`, `docs/development/03-claims-and-evidence.md`, `CONTEXT.md`, `AGENTS.md` (identical at the pinned commit)
- `workflow/wait-for-person`: `README.md`, `.cure`, `.ex`
- `state/retention-erasure`: `README.md`, `retention_erasure.ex`, `migration.ex`
- `state/tenant-isolation`: `README.md`, `migration.ex`
- `state/scheduler/README.md`, `domain/kill-switch/README.md`, `workflow/untrusted-content/lib/elzoo/untrusted_content.ex`
- `reviews/05-external-final-audit-{a,b,c}.md` (last)

Read in part (named lines or search):
- `01` (109–160, 300–318), `06` (228–282), `07` (140–185), `08` (20–70, 149–158), `insights` (INS-065, INS-070 to INS-075)
- `docs/architecture.md` (219–262), `docs/consuming.md` (search)
- `integration/ai-text/README.md` (1–60, 186–240, 340–365), `delivery/effect-intent/README.md` (1–60, 180–200)
- `assembly/knowledge-ingest`, `state/memory-record`, `integration/search-data`, `delivery/trigger`, `integration/webhook-in` READMEs (search and short ranges)
- `registry/catalogue.json` (IDs, status, summaries), `simulations/01` (1–30)
- `reviews/01`–`04` (headings; Review 04 lines 90–129) (last)

Not read: Piece tests, `03`, simulations 02–03, the sidequest, most `lib/` code of the large Pieces.

External checks: MDN confirms that WebCrypto ECDSA signatures are raw `r||s`, and that Web Push has `userVisibleOnly` and `pushsubscriptionchange`. I did not confirm the OTP signature encoding or the iOS storage limits. I mark those items as assumptions.

## 2. Verdict

**BLOCKERS OPEN.** Six blockers. Each one has a fix that is a specification change, not code.

## 3. Findings

### [BLOCKER]

**B1. The slot-extractor path keeps free text in a durable store that has no deletion and no tenant floor.**
- Evidence: `09:243` sends STT and chat text through `Elzoo.AiText`. Admission returns the "canonical argument bytes" of the intent (`integration/ai-text/README.md:27-35`). Only image bytes stay out of the arguments (`:233-235`). `effect-intent` keeps `arguments` as durable data, has no pruning, and tells the host to retain the intent (`delivery/effect-intent/README.md:24,36-37,189-196`). `knowledge-ingest` records the same limit for chunk text (`assembly/knowledge-ingest/README.md:284-286`). `09:169` repairs it only there.
- Effect: each transcript stays after 24 hours and after Clean Exit. This breaks `02:153-164` and `09:234`.
- Fix: select one design before code. (a) Add text-by-reference to `ai-text`, as image parts do, with the text held in `intake_staging`. (b) Or run this call on a volatile intent Store and accept `:unknown` after a crash. Add a test that finds no transcript byte in a durable table.

**B2. Milestone 1 builds frozen scope and has Pieces with no Stage 1 caller.**
- Evidence for the freeze: `01:304-308`, `02:8-12`, `07:176-182`, `insights:928-930`, `docs/capability-model.md:42-48,68-71`, `AGENTS.md:66-68`.
- Wave 1A: `validate_rationale` and the streak count (`09:139-140`) are Tier 2 in `01:317`. `allow_ai_clear` and `risk_ack_actor` (`09:133-135`) are Preset D (`01:142-143`).
- Wave 1B: `07:178-180` puts `ask_id` correlation after the pilot. No M2 step calls `route_correlated` (`09:242-258`). Stage 1 keeps claims outside Runs (`09:235`), but `wait-for-person` state is Run state (`workflow/wait-for-person/README.md:16-23`).
- Wave 1C items 2 and 3 (`09:165-169`): Stage 1 is one tool-less node with one shared scope (`06:235`). No M2 step uses memory, search or ingest.
- Wave 1E: three provider Pieces (`09:213-215`), but the circle locks one channel (`02:35-38`).
- Fix: keep only the items with a named M2 caller. These are the tenant-floored vault, a minimum `provenance-gate`, `human-commitment`, `ai-audio`, and one channel provider. Move the other items to M5. Record the INS-073 reversal in `07:176-182`.

**B3. The `human-commitment` specification contradicts `02` and has missing transitions.**
- `09:181` increments `revision` only on `material_shift`. `09:382-386` requires a withdrawal at `T-30h` to supersede `Rev 1`.
- Law 6 (`09:203`) sends each post-cutoff withdrawal to `ScaledDown` and clears the claims. `02:118-126` and `07:148-152` let the confirmed Backup accept or step in. No command leaves `ScaledDown` or enters `BackupActive` (`09:182,198-204`).
- The late volunteer at `T-40h` (`02:118-123`) has no transition.
- `invite_delivered` (`09:189`) has no reset on a new revision. Law 3 then does not protect the re-prompt of `02:108-111`.
- Law 7 (`09:204`) says "admissible". This is not an equation that Cure can check.
- The 4-step oracle (`09:205`) cannot reach a post-cutoff withdrawal with a Backup. That path needs six or more commands.
- Fix: write the full table (phase × command × supplied decisions) in the Proposal Issue. Define which commands increment `revision`. Add the reconfirm, backup-activation and late-claim commands. State law 7 as non-interference. Replace depth 4 with a search of all reachable states.

**B4. `{handoff_id, expected_revision}` does not put concurrent commands in sequence.**
- Evidence: `09:80-83`, `09:246`. Two claims for the same revision both pass the revision check. Under `READ COMMITTED` the second write replaces the first, and both callers get success.
- The plan promises dedup (`09:86`, `09:274-275`), but the five tables (`09:227-240`) have no dedup table. `delivery/idempotency` is ready and is not named. `docs/architecture.md:257-260` requires an idempotency key and one transaction for state.
- Fix: add `state_seq` (incremented by each accepted command) or `SELECT … FOR UPDATE` on the handoff row. Add an inbound-event table with a unique key, written in the same transaction. Add a rehearsal with two concurrent claims.

**B5. Path O cannot be a lockable channel in this sequence.**
- Evidence: the Baseline needs zero software and starts immediately (`09:36-42`, `09:109`). `09:276-279` and `02:44` require the Baseline on Path O. Path O is built later, and it is optional and non-blocking (`09:112`).
- `09:215` builds the Elzoo adapter in Wave 1E before the PWA protocol exists.
- A Baseline on a new application is not the present practice of the circle. This is a confound.
- Fix: remove Path O from the lockable channels of this pilot (`02:44`, `09:114`). Move M2.5 and `integration/chat-webhook-pwa` behind M4.

**B6. The "non-overridable" human checkpoints have no enforcement point.**
- Evidence: `09:332-335` uses `data-agent-hidden="true"` and calls the dialogs "non-spoofable". A DOM attribute does not stop a direct call to the endpoint.
- `09:320-321` builds on "frozen `/stewardship/*` endpoints". No M2 wave defines them (`09:220-258`).
- `09:352-353` says "1-click" re-binding. `09:332` requires a dialog for the same action.
- Fix: specify the endpoint contract in Wave 2C. For the five actions, require a human step that the server verifies, and refuse agent-class tokens. Write a ledger event and tell the member and the second maintainer. Do the M3.0 prototype before the API freeze.

### [HIGH]

**H1. Clean Exit does not destroy all personal data and is not safe after a crash.**
- The app role has no `DELETE` except on staging, and the ledger is append-only (`09:227`). `call_sign`, `handle_lookup_hmac` and the device key are plain columns (`09:232`). `02:157-164` requires vaulted identifiers.
- `09:257-258` does not name these stores: the intent Store (B1), scheduler streams (no stream delete, `state/scheduler/README.md:215-216`), Oban rows, artifact versions, the HMAC key, push subscriptions, backups (`state/retention-erasure/README.md:109-112`).
- A `T-24h` job in flight can make a new card after the purge (`state/scheduler/README.md:81-85,168`).
- Fix: vault `call_sign`, or add a purge step for the table owner. Write Clean Exit as a sequence with a durable state: stop intake, cancel, purge, erase, destroy keys, verify. List each store, its action and its limit.

**H2. Workers and the pre-auth door cannot find rows under the forced floor.**
- All five tables have the tenant and space floor (`09:227`). Without a scope, a table shows no row (`state/tenant-isolation/README.md:106-107`).
- The sweeper (`09:238`), the scheduler bridge (`09:248-250`) and the lookup by `handle_lookup_hmac` (`09:232`) need the tenant and space first. No directory exists.
- "Non-Bypassable" (`09:67-70`) is stronger than the Contract (`state/tenant-isolation/README.md:143-147`).
- Fix: add a routing table without personal data, and put the tenant and space in each job argument. Use the Contract wording.

**H3. The "hard 24h" audio limit has crash windows.**
- The `CHECK` in `09:237` compares two numbers that the application supplies. It deletes nothing.
- Windows: upload before row insert; row delete before blob delete; a stopped sweeper; delete on a timeout, which is an unknown outcome (`docs/capability-model.md:150-153`).
- Fix: insert the row before the upload, and delete the blob before the row. Add a bucket lifecycle rule and a sweep of the bucket prefix. Label the claim as test plus monitor, with the maximum delay.

**H4. The vault upgrade breaks old entries and leaves one swap open.**
- Entries use `aad = ref` (`retention_erasure.ex:109,188`). `09:163` changes the AAD, and `09:162` backfills `tenant` without a re-seal. Each old entry then opens as `:invalid`.
- The key wrap AAD stays `<<version::64, subject>>` (`retention_erasure.ex:270`). A wrapped key copied to the same subject in a different tenant opens.
- `09:162` names `verify/1` and omits `prefix:`. The real calls take `prefix:`, `tenant_column:`, `space_column:` (`state/tenant-isolation/README.md:30-46,111`).
- `put` and `transact` both refuse an open transaction (`retention_erasure.ex:175-176`; `state/tenant-isolation/README.md:69-70`).
- Fix: add an AAD format marker for each entry and keep the old reader, or specify a re-seal step. Bind the tenant into the wrap AAD. Add swap tests across tenants.

**H5. `invite_delivered` is one Boolean for a 1-of-N invite on three different channels.**
- Evidence: `09:189`, `09:234`, `09:214`, `09:298-305`. On Path O, one missing acknowledgement blocks each automatic scale-down. A device acknowledgement does not show that a person read the prompt.
- Fix: store delivery for each recipient. Define the guard rule as a supplied decision, and put it in `02 §4` and in law 3.

**H6. The plan has no reuse check against ready Pieces (Rule 3).**
- Evidence: `docs/capability-model.md:52-55`, `AGENTS.md:66-68`. The plan does not compare with `integration/webhook-in` (`README.md:1-45`), `integration/webhook-out`, `delivery/idempotency`, `integration/token-verify`, `integration/crypto`, `integration/object-store`, `domain/metering`, `domain/pricing`, `domain/quota`, `workflow/budget`, `integration/notification`.
- `integration/chat-webhook-pwa` adapts a protocol that only this product defines. `04:91-92` puts such schemas in the consumer.
- Fix: add a reuse table to the Proposal Issue. Keep the Path O adapter in the consumer.

**H7. The combined spend cap has no owner and blocks its own alert.**
- `06:262` records that `workflow/budget` is volatile and not monetary, and that `domain/quota` counts tokens only. `06:278` keeps that limit frozen.
- `09:251` omits the STT cost.
- A `tenant` switch denies all work (`domain/kill-switch/README.md:97`). The Piece has no timer (`:156`).
- On Path W, the alert to Maintainers is a paid template, so the cap blocks it.
- Fix: define a host meter that reserves before the send, with a price table version, a currency and the STT cost. Use `tool` switches only. Give alerts a reserved budget or a free path.

**H8. The device-key design has no lifecycle.**
- One optional key for each member (`09:232`): no second device and no key history.
- A lost phone or cleared storage removes the key. No path exists before the next roll-call.
- The signed fields (`09:286-287`) omit `member_id`, a key ID, `auth_epoch` and a domain tag.
- WebCrypto gives raw `r||s`. `:crypto.verify/5` (`09:288`) possibly needs DER. Assumption: prove it with a probe.
- A key proves the device, not the person (`02:59-62`). Scribe Mode is voluntary (`09:289-291`). A Scribe key can attest for each elder with no second check.
- Fix: use a table of devices with status and epoch. Sign a versioned payload with those fields. Refuse direct taps for members with `needs_spoken_readback`. Post each witnessed claim to the circle.

**H9. The two A/B arms do not use the same instrument.**
- The Baseline uses a paper sheet (`09:109`). Treatment data is in `quiet_steward_cycle_metrics` (`09:240`). The plan does not require one instrument (`02:234-246`).
- `private_continue_votes` and `stop_signals_count` are in a table that Maintainers and the builder read (`09:354-359`). With one or two stewards, the count shows the person (`02:244-246`).
- Fix: use one sheet for both arms, collected by the neutral collector. Enter all cycles after Cycle 4. Keep private answers out of the system until the verdict.

**H10. A late or skipped cutoff has no rule.**
- `reap/2` expires an old occurrence and cancels its job (`state/scheduler/README.md:73-80`).
- `09:250` skips past instants. After a shift inside `T-48h`, no tick sets `cutoff_passed` for the new revision.
- `tick/2` and `reap/2` have no named driver (`state/scheduler/README.md:98-100`).
- Fix: calculate `cutoff_passed` from the clock at each command and in a periodic check. Set the TTL above the outage limit. Name the driver.

### [MEDIUM]

- **M1.** `09:210` enforces `max_duration_ms` before an intent. That needs a parser for five containers. Fix: enforce bytes and MIME; label the declared duration as an assumption.
- **M2.** `09:252-254`: the PNG does not come from the SVG. The bitmap font needs glyphs for all call-signs. `:zlib` bytes can change with OTP. `09:254` omits `generated_at` (`02:133-134`). Fix: use one layout model, define `receipt_sha256` over canonical slots, and do a spike.
- **M3.** Law proofs over a seven-phase record can reach the normaliser limit (`docs/cure-notes.md:231-240`). Fix: compile a probe for laws 1 and 4 before the wave is fixed. `--repeat-until-failure 5` adds nothing to a deterministic test (`09:205`).
- **M4.** `09:154` returns a bare `:unknown_or_closed_ask`. Other refusals are `{:refused, reason}` (`wait_for_person.ex:44-48`). Applicable only if Wave 1B stays.
- **M5.** `09:166-167` adds a `space` column next to `scope_kind`/`scope_id`. `'_tenant'` can equal a real space ID. `{:refused, :space_forbidden}` is not a `check_write/2` shape (`state/memory-record/README.md:199-203`). Applicable only if that item stays.
- **M6.** `09:230`: `cardinality >= 2` accepts one ID twice. The collector check compares two ID namespaces. `channel_path` is not locked, because the app role has `UPDATE`.
- **M7.** The six gates in `09:341-344` are not the six conditions in `02:184-215`. No rule covers a late start of Cycle 3 (`09:38`).
- **M8.** `09:110` and `09:121-124` use five waves and one issue for eight new Piece IDs. `AGENTS.md:38-45` requires one focused PR for each task.
- **M9.** `09:329-331`: a reload ends the session during a roll-call. The login method is not specified. Mark the host conventions as assumptions.
- **M10.** `09:292-311`: no rule for a lapsed subscription or an old offline card. "Zero-install" (`02:44`, `05:37`) contradicts `09:300-301`. Applicable only if Path O stays.
- **M11.** `01:203`, `README:98` and `simulations/01-maiyah-sinau-bareng.md:1,12-16` name a real community movement. `02:185-186` forbids this without consent.
- **M12.** `09:234` permits a per-person reliability record from the ledger, against `02:144-146`. `disputed` has two sources.

### [NOTE]

- **N1.** `09:6-7` cites `02` v0.2, but `02:3` is v0.3. `02:228` permits the reversed order.
- **N2.** `09:243`: `encode/1` returns the map of a marked value. Use `decode/1` and `render/1` (`untrusted_content.ex:15-16,31-32,67-68`).
- **N3.** `09:14-16` lists six grounding kinds. The rule has five, and an assumption is not grounding (`docs/development/03-claims-and-evidence.md:8-16`).
- **N4.** `07:176-182` and `01:316` disagree on the location of the commitment state.
- **N5.** Confirmed as correct: the vault has no tenant column; `:ambiguous_ask`; the chunk-text limit of `knowledge-ingest`; `{:queue, n}` catch-up (`delivery/trigger/README.md:20-23`); the green push run rule (`docs/consuming.md:34-36`); the Cure split over supplied `Bool` values.

## 4. Archived reviews (read last)

- Reviews 04 (`:103-115,128-129`), 05A (`:12`) and 05C (`:12`) recommended a consumer assembly first and Piece admission after the pilot. `09` reverses this through INS-073. No archived review examined that reversal. This supports B2.
- Review 05B (`:114-116`) named the channel-migration confound. B5 is the same confound for Path O.
- No archived review covers B1, B4, B6, H2, H4 or H8.

## 5. Minimum changes for `GO TO EXECUTE`

1. Close B1 with one text-handling design and one test.
2. Cut M1 to items with a named M2 caller (B2), and remove Path O from this pilot (B5).
3. Publish the full transition table and the concurrency rule (B3, B4).
4. Specify the `/stewardship/*` contract with a server-verified human step (B6).
5. Give each HIGH item an owner in the Proposal Issue or in Wave 2B/2C.

**Verdict: BLOCKERS OPEN**
