# Round 2 verification and red-team audit: Master Implementation Plan v0.2 (Draft PR #1616)

## 1. Pin, method and files

- Commit verified: `7b6b08d73894eb1e6e35a52bc32b605cda09f274`. `git fetch origin docs/research-ai-orchestrated-org` ran first. `git rev-parse FETCH_HEAD` gave this SHA.
- Method: read-only (`git show <sha>:<path>`, `git grep <sha>`, `git diff 81e048b 7b6b08d`). No edit, no commit, no checkout. `git status --porcelain` shows only the two untracked items that were there before the audit.
- Order: I wrote my findings before I opened `reviews/06-*`. I read the two Round 1 audits last.
- I ran no build, no migration and no test. No Cure law, host table or PWA has execution evidence from this audit.
- Short names: `09` = `docs/research/ai-orchestrated-org/09-master-implementation-plan.md`. `01`–`08`, `README` and `insights` are in the same folder.

Scope of the change: `git diff --stat 81e048b 7b6b08d` shows 12 files, all in `docs/research/ai-orchestrated-org/`. No Piece, governance document or CI file changed. `08` did not change.

Read in full: `09` (318 lines), `02` (v0.4), `04` (v0.7), `05` (v0.5), `reviews/06-external-plan-audit-r1a.md`, `reviews/06-external-plan-audit-r1b.md`.

Read as a diff against `81e048b`: `01`, `06`, `07`, `README`, `simulations/01-maiyah-sinau-bareng.md`. `insights` INS-076 to INS-078 and the status lines of INS-073 to INS-075.

Contracts (identical to Round 1; read again by search or range): `state/retention-erasure`, `state/tenant-isolation` (README 26–72, function heads), `integration/ai-text` (README 197–240), `delivery/effect-intent`, `workflow/untrusted-content`, `integration/object-store`, `state/artifact`, `state/scheduler` (README 48–82), `domain/principal`, `delivery/idempotency`, `integration/webhook-in`, `workflow/state-machine`. `AGENTS.md`, `CONTEXT.md`, `docs/architecture.md`, `docs/capability-model.md`, `docs/cure-notes.md`, `docs/consuming.md`, `docs/development/03-claims-and-evidence.md` did not change; I used my Round 1 read.

Not read again: `reviews/01`–`05`, `03`, simulations 02–03, Piece tests.

External check: the current PostgreSQL documentation confirms three facts. `FORCE ROW LEVEL SECURITY` applies the policies to the table owner. A `SECURITY DEFINER` function needs a fixed `search_path` and a revoke of `EXECUTE` from `PUBLIC`. An updated or deleted row version stays on disk until `VACUUM`. I did not check these against PostgreSQL 19 specifically.

## 2. Closure verification against Round 1

Status words: **Closed** (the plan text closes it), **Partly** (the main defect is closed, a part stays open), **Shifted** (the fix made a second-order defect; see the finding).

### `06-external-plan-audit-r1a.md`

| R1 item | Status | Evidence in v0.2 | Remaining finding |
|---|---|---|---|
| B1 commitment laws conflict | Shifted | `09:177-214` | B2, M10 |
| B2 same-revision serialization | Shifted | `09:90-99`, `09:242-249` | H1 |
| B3 vault ciphertext stranded | Closed | `09:134-149` | H4 (caller), N4 |
| B4 space floor on memory/search | Closed (deferred to M5) | `09:38-46`, `09:113` | — |
| B5 adapters keep private text | Partly | `09:151-157` | H5 |
| B6 24h ceiling not crash-safe | Shifted | `09:250-253` | B1, M1 |
| B7 Control Desk is the only enforcer | Partly | `09:261-263` | H2, M6 |
| B8 device signature binds too little | Closed | `09:279-285` | N2 |
| B9 invalid experiment, verdict not computable | Partly | `02:38-58`, `02:246-281` | B3 |
| H1 one delivery bit | Closed | `09:246-247`, `02:125-136` | B2(b) |
| H2 Clean Exit incomplete | Partly | `09:269-271` | H3, M4 |
| H3 metering after dispatch | Closed | `09:254-255` | M5 |
| H4 ledger cannot reproduce a receipt | Partly | `09:244-245` | M9 |
| H5 frozen work, Piece boundaries | Partly | `09:38-46`, `09:119-130` | H4 |
| H6 audio duration source | Closed | `09:218-219` | M5 |
| H7 offline freshness | Closed | `09:286-289` | — |
| M1 Cure evidence gate | Closed | `09:168`, `09:206`, `09:214` | — |
| M2 card contract | Closed | `09:266-268` | — |
| M3 M3.0 before API freeze | Closed | `09:258-262`, `09:298` | — |
| M4 PR waves, grounding words | Closed | `09:12-23`, `09:108` | — |
| N1, N2 | Closed | `09:313`, `02:215-220` | — |

### `06-external-plan-audit-r1b.md`

| R1 item | Status | Evidence in v0.2 | Remaining finding |
|---|---|---|---|
| B1 free text in durable intents | Partly | `09:151-157` | H5 |
| B2 M1 builds frozen scope | Partly | `09:38-46`, `04:80-87` | H4 |
| B3 `human-commitment` table | Shifted | `09:177-214` | B2 |
| B4 concurrent commands | Shifted | `09:90-99`, `09:248-249` | H1 |
| B5 Path O not lockable | Closed | `09:47-56`, `02:50-58` | — |
| B6 checkpoints have no enforcement point | Partly | `09:261-263` | H2 |
| H1 Clean Exit | Partly | `09:241`, `09:271` | H3, M4 |
| H2 rows not found under forced floor | Closed | `09:82-85`, `09:234-236` | M2 |
| H3 audio crash windows | Shifted | `09:250-253` | B1 |
| H4 vault upgrade | Closed | `09:137-149` | — |
| H5 `invite_delivered` Boolean | Closed | `09:246-247` | — |
| H6 no reuse check | Closed | `09:119-130` | — |
| H7 spend cap | Closed | `09:130`, `09:255` | — |
| H8 device-key lifecycle | Closed | `09:279-285` | N2 |
| H9 instrument asymmetry | Closed | `09:256`, `02:248-259` | — |
| H10 late or skipped cutoff | Partly | `09:70`, `09:182`, `02:140-142` | B2(b), N5 |
| M1, M2, M3, M6, M8, M10 | Closed | `09:219`, `09:266-268`, `09:206`, `09:239`, `09:108`, `05:37` | — |
| M4, M5 | Not applicable (deferred to M5) | `09:113` | — |
| M7 six gates, late Cycle 3 | Partly | `02:212-242` | M6 |
| M9 login method | Open | `09:297` | M6 |
| M11 real community named | Partly | `01:211`, `simulations/01…:4-8` | N6 |
| M12 per-person record | Partly | `09:245` | — |
| N1–N4 | Closed | `09:3-10`, `09:264-265`, `09:12-23`, `07` §6 | — |

`README:109-110` and `README:115` say that all Round 1 findings are folded in. This table shows that the statement is not correct for r1a B6, r1a B7, r1a B9, r1b M7 and r1b M9.

## 3. Findings

### [BLOCKER]

**B1. The purge rule destroys the transcript and the draft before the steps that read them.**
- Evidence: `09:253` starts Step A "On STT finish/error, confirm, `2. Fix`, withdrawal, supersession, or expiry". Step A sets `ephemeral_key`, `transcript_ciphertext` and `draft_slots_json` to zero and sets `state = 'purging_audio'`. `09:252` permits reads only `WHERE state = 'ready'`.
- Effect: after STT finishes, the `staged_texts` Need of `09:156` and `09:264-265` finds no row. Slot extraction returns `input_unavailable`. The read-back and `1 to confirm` (`02:77-92`) have no draft. The pilot path cannot run as written. An implementer must then change the rule that carries the 24h claim, without a review.
- Round 1 link: r1a B6 asked for "the transition from STT to durable allowed slots, including Fix, failed transcription, lost response and supersession". v0.2 does not define it.
- Fix: split the two life cycles. State `audio_ready → audio_purging → text_ready → text_purging → row deleted`. Delete the audio object at STT finish or error. Keep the transcript and draft until confirm, `2. Fix`, withdrawal, supersession or expiry. Use two keys, or encrypt only the text with the row key. Add a table of each trigger and the columns that it clears. Add a test for each trigger.

**B2. The `human-commitment` table permits an assignment without an act of the person, and it has a state with no exit.**
- (a) Attestation covers two of the commands that change a holder. Guard 3 (`09:180`) applies to `ClaimSteward` and `ClaimBackup` only. `PromoteBackupPostWithdrawal` (`09:194`) sets `steward = state.backup` with no fact about the Backup or the actor. `WithdrawSteward`, `WithdrawBackup`, `ReportEventNightNoShow` (`09:192-195`, `09:201`) have no actor fact. This contradicts `02:120-122` ("silence never assigns anyone") and `02:144-145`. `09:194` also admits the promotion from each `ScaledDown` reason, including `UnclaimedAtCutoff`.
- (b) The undelivered cutoff is a sink. `CutoffTick` (`09:196`) keeps `Invited` and sets `cutoff_passed`. No later tick exists. `CompleteHandoff` (`09:203`) does not admit `Invited`. The handoff can only be cancelled. `FallbackReason` (`09:175`) has no value for this case, so `02:264-265` does not count it as an involuntary scale-down. This is a failure of the Treatment arm that the verdict does not see.
- (c) A second no-show has no transition. After `ReportEventNightNoShow`, `backup = Unoccupied` (`09:201`). `WithdrawBackup` in `BackupActive` needs `backup != Unoccupied` (`09:195`), and `ClaimBackup` does not admit `BackupActive` (`09:191`). The row is dead. `BackupActive` can only go to `Completed` or `Cancelled`.
- (d) `ReportEventNightNoShow` has no event-window fact (`09:201`). A report at `T-5d` enters `BackupActive`, where `MaterialShift` is not admitted (`09:199-200`).
- (e) The table does not name the refusal for a command in a phase that is not listed (`09:183`).
- Fix: add supplied facts `actor_is_holder`, `actor_authorized` and `event_window_open`. Apply Guard 3 to promotion: the Backup must accept the Steward role by a direct or witnessed act. Add `FallbackReason = UndeliveredAtCutoff` and a deterministic exit (a second tick at `T-24h`). Add `ReportActiveBackupNoShow → ScaledDown(EventNightUnfilled)`. Add a default row `Refused(InvalidPhase)`. Add a law: no command moves a role to occupied without an attestation fact. Add a BFS check that each table row is reachable.

**B3. The formula that M0 freezes ignores the denominator and one Treatment failure.**
- Evidence: the M0 exit gate signs off the formula before Cycle 1 (`09:107`). A change after that breaks the pre-registration. `02:261-267` records `intended_handoffs` and `voluntary_scale_downs`. `02:271-278` uses neither. `missed_handoffs` has no definition in `02` or `09`.
- Effect: an arm with fewer intended handoffs has fewer minutes. One voluntary scale-down in Treatment passes part 1 with no gain. Finding B2(b) removes undelivered invites from part 2. Enrollment, rehearsal and builder support minutes of Treatment are in no category (`02:261-262`).
- Round 1 link: r1a B9 asked for the "intended-handoff denominator".
- Fix: compare `total_coord_min / intended_handoffs` for each arm. Return `:indeterminate` if `Σ intended_handoffs` differs between arms or is 0. Define `missed_handoffs`. Add `undelivered_at_cutoff` to the involuntary list. State if one-time setup minutes count, and record them in a separate column.

### [HIGH]

**H1. `state_seq` is one counter for three different jobs.**
- Evidence: each accepted command adds 1 (`09:187-204`), including `RecordDeliveryQuorum` (`09:188`), `CutoffTick` on a claimed handoff (`09:198`) and `RaiseDispute` (`09:202`). The card prints `Rev M.S` with "VALID FOR REV M.S ONLY" (`02:165`). A direct reply binds `state_seq` (`02:78-79`). The step-up token binds `state_seq` (`09:263`).
- Effect: a delivery receipt makes a printed card "superseded" although its content is the same (`02:117-119`). The same receipt can refuse a pending `1 to confirm` or a step-up token. A private dispute (`02:208-210`) changes the public counter.
- Fix: keep `event_seq` for the ledger and the row lock. Add `card_rev`, which changes only when an effect list contains `PublishCard`. Print and bind `M.card_rev`. Make `RecordDeliveryQuorum` a no-op when the value is already true.

**H2. The step-up token has no proof step, and the login method is not specified.**
- Evidence: `09:263` issues the token from `POST .../challenges`. No text says what the human does to get it. `09:297` says "re-authenticating" and names no method.
- Effect: a script with the session token gets a challenge and uses it. The token stops replay, a stale state and a changed payload. It does not show a present human. r1a B7 asked for "human reauthentication or an out-of-band ceremony".
- Fix: before the API freeze, name the login method. Make challenge redemption need a new proof (a passkey with user verification, a one-time code on a second channel, or a confirmation by the second maintainer). Consume the token in the same transaction as the mutation. Use `Elzoo.Principal.require_human/1` (`pieces/domain/principal/README.md:42`).

**H3. Individual `STOP` leaves the member's role and the member's name in the system.**
- Evidence: `09:270` increments `auth_epoch`, purges drafts and subscriptions, shreds the vault subject and sends alerts.
- Missing: a withdrawal when the member is the Steward or the Backup; the card artifacts that print the `call_sign` (`09:267`); `handle_lookup_hmac` (`09:241`); a rule for the next card render, which cannot fetch an erased subject. `unresolved_stops == 0` is part 4 of the verdict (`02:278`).
- Fix: define `STOP` as a sequence with a durable state. Step 1: fence the member. Step 2: issue the withdrawal command. Step 3: publish a new card and run `Elzoo.Artifact.delete_all/3` on the old card artifact. Step 4: delete the lookup HMAC and device rows. Step 5: erase the vault subject. Define "resolved".

**H4. The Stage-1-caller gate (`09:38-46`) is not yet met by three items.**
- Two channel providers stay in M1 (`09:129`, `09:220`, `04:76-77`). Cohort A locks one channel (`02:40-41`). r1b B2 asked for one provider.
- `Epistemic` and `check_gate` (`09:164-166`) have no caller in `09` or `02`. Only `confirm_draft` has one.
- The legacy reseal path (`09:142-145`) has a caller only if the host has vault rows. `09:231` says "any existing vault tables" and gives no count.
- Fix: build the provider of the locked channel only, after the M0 lock. Move the other provider to M5 or to Cohort B. Name the M2 call site of `check_gate`, or cut it and `Epistemic`. State the number of legacy vault rows in the host. If it is 0, cut `upgrade_tenant_floor/4` and `reseal_legacy_batch/3` from PR 1A.

**H5. The durable intent keeps a plain SHA-256 and the size of each user text.**
- Evidence: `09:154-155`. `effect-intent` has no pruning (`pieces/delivery/effect-intent/README.md:189-196`).
- Effect: a short reply has a known digest. A reader of the intent Store can confirm what a member said, after 24 hours and after Clean Exit.
- Fix: bind the text with `HMAC-SHA-256(staging_key, bytes)`, with the key in the staging row. The key goes with the purge. Extend the canary test: a known short reply must not be confirmable from the Store.

### [MEDIUM]

- **M1. Key and ciphertext are in one row.** `09:251-253` zeroes `ephemeral_key` in the row that held `transcript_ciphertext`. PostgreSQL keeps the old row version until `VACUUM`, and the WAL and backups keep it longer. Fix: keep the key outside the database that has backups, or state the claim in `02:182-189` as "24h on the live read path; backup residual up to the backup retention".
- **M2. The routing directory has no writer and no key definition.** `09:234-236` makes both tables read-only to the app role, but activation and `CleanExit` must change `status`. `status` has three copies (`09:235`, `09:236`, `09:239`). `door_id` is not defined for a Telegram DM reply (`02:47`) or for one WhatsApp number that serves two circles. Fix: name the writer role and one transaction for the three copies. State "one Door for each circle in Stage 1", or define the key.
- **M3. The table count is wrong and three tables are not listed.** `09:233` and `09:237` say eight. `09:248` and `09:254` each hold two tables, so the list has ten. The operation record for `Idempotency-Key` and the challenge tokens (`09:262-263`) need durable tables. Fix: list each table with its `protect/2` options, and derive the `verify/3` list from it. State that the idempotency lookup runs before the token check.
- **M4. `CleanExit` is not reversible and needs one maintainer.** `09:263` only notifies the second maintainer. Fix: add a hold in `closing` before the purge, in which the second maintainer can stop it. The residual list (`09:271`) omits the intent Store, scheduler streams (`pieces/state/scheduler/README.md:215-216`), artifact `:deleted` records and vault tombstones. For the `SECURITY DEFINER` purge, specify a fixed `search_path`, no `EXECUTE` for `PUBLIC`, a `status = 'closed'` check in the function, and a call inside `TenantIsolation.transact`.
- **M5. The reservation has no upper bound for STT.** `09:219` does not enforce duration before dispatch. `09:255` reserves a "max cost". If the vendor price depends on duration, 4 MiB at a low bit rate is much longer than 120 s. Fix: calculate the bound from `byte_size` and a minimum bit rate, or read the Ogg duration before admission.
- **M6. Two Round 1 items have no text.** No rule covers a late start of Cycle 3 (r1b M7); `09` and `02` have no such line. The login method is not named (r1b M9, `09:297`).
- **M7. `confirm_draft` ignores `draft_prov`.** `09:167` labels each payload `AiExtractedHumanConfirmed`. A Scribe can enter the slots by hand (`02:90-92`). Fix: return `HumanEntered` for a `HumanEntered` draft, and add a law.
- **M8. `offline_notice_committed` has no actor.** It is a bare Boolean (`09:190`, `09:194`). The handoff row and the ledger (`09:243`, `09:245`) have no field for the person who made the promise of `02:149-152`. Fix: add `offline_notice_member_id` to the ledger event.
- **M9. The receipt preimage is not listed.** `09:245` names the columns and "JCS" but not the hashed members. `/receipt` (`02:201-203`) is a check by the server of its own hash. Fix: list the preimage fields, and return them to the member.
- **M10. Two test oracles do not agree with the table.** Race 1 runs on `Rev 1.0` (`09:314`), which is `Draft`; a claim there is refused. Rehearsal 1 expects `Rev 1.2 -> Rev 1.3` (`09:317`, `02:236`); the table gives at least `1.3 -> 1.4` for a post-cutoff withdrawal. Fix: derive the numbers from the table after H1 is fixed.

### [NOTE]

- **N1.** `09:271` names `Elzoo.Artifact.delete_all/4`. The Contract is `delete_all/3` (`pieces/state/artifact/README.md:58`, `:656`). `sweep_unrecorded/4` is correct.
- **N2.** `09:283` says "13-Field". The tuple in `09:284` has 16 elements. It has no `space_id` and no expiry time. `09:110`, `05:76` and `insights:1047` repeat "13".
- **N3.** Laws 5 and 6 (`09:211-212`) say "never enters" and "always sets". State them for an `Allowed` result only, because a refusal keeps the state.
- **N4.** `enforce_v2_only` (`09:145`) uses a count that RLS limits to one tenant. Name the role that counts all tenants. PR 1A changes a stored format; add the dated `## Changes` entry (`AGENTS.md` §3).
- **N5.** `{:queue, 4}` and the 72h gap are in `02:140-142` and `04:34` only. `09` does not set `max_availability_gap_ms` or `occurrence_ttl_ms`.
- **N6.** The simulation file name and `simulations/01…:6` keep the name of the movement, with a disclaimer (`02:215-220`). This is an owner decision.
- **N7.** PR 1E-1 does not say where the transcript goes. `ai-text` uses a volatile result sink (`pieces/integration/ai-text/README.md:85-87`). State the same for `ai-audio`.
- **N8.** Confirmed as correct: `webhook-in` text limit of 4,096 bytes (`README.md:64`); `idempotency` history is lost on restart (`README.md:36`); `transact/3` and `/4` exist (`tenant_isolation.ex:33`); `space_column: nil` and scope `%{tenant: t}` (`tenant-isolation/README.md:40`, `:58`); `put/4`, `delete/3`, `head/3`; the state product is 2,520 (`09:214`); `--repeat-until-failure 5` is now on a concurrent test (`09:314`). I found no credential, host name, local path or personal name in the changed files.

## 4. Minimum changes for `GO TO EXECUTE`

1. Split the audio and text life cycles in `09:250-253` (B1).
2. Correct the transition table: attestation on each holder change, the undelivered exit, the second no-show, the default refusal (B2).
3. Correct the formula in `02` §6 before the M0 sign-off (B3).
4. Give each HIGH item a text change in `09`: `card_rev` (H1), the proof step and login (H2), the `STOP` sequence (H3), the one-provider rule and the callers (H4), the keyed digest (H5).
5. Correct `README:109-110` and `README:115` to the real closure state.

## 5. Verdict

**BLOCKERS OPEN**

You must correct B1, B2 and B3 in 09 and 02 before the M0 sign-off; B3 is the most urgent because M0 freezes the formula before Cycle 1.
