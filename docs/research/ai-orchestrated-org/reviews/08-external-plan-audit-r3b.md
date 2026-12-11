# Round 3 closure verification: Master Implementation Plan v0.3 (Draft PR #1616)

## 1. Pin, method and files

- Commit verified: `c5f86172f4f323f3c296135926c7af30d774db69`. `git fetch origin docs/research-ai-orchestrated-org` ran first. `git rev-parse FETCH_HEAD` gave this SHA.
- Diff `7b6b08d..c5f8617`: one commit, 11 files, all in `docs/research/ai-orchestrated-org/`. `git diff --stat` for all other paths is empty. No Piece or governance file changed.
- Method: read-only (`git show`, `git grep`, `git diff`). No edit, no commit, no checkout. `git status --porcelain` shows only the two untracked items that were there before the audit.
- Order: I read the plan and the governing documents first, then the Piece sources. I read `reviews/07-external-plan-audit-r2a.md` and `r2b.md` last.
- I ran no build, no migration and no test. This is a design and source audit.
- Short names: `09` = `docs/research/ai-orchestrated-org/09-master-implementation-plan.md`. `02`, `04`, `05`, `README` and `insights` are in the same folder.

Read in full: `09` v0.3 (304 lines), `02` v0.5 (238 lines), `04` v0.8 (lines 1–61), `reviews/07-external-plan-audit-r2a.md`. Read as a diff: `01`, `05`, `06`, `README`, `insights` (INS-076 to INS-081). `reviews/07-external-plan-audit-r2b.md`: headings and all finding lines.

Source facts checked at this commit:
- `pieces/state/retention-erasure/lib/elzoo/retention_erasure.ex:33,46,80,122,156` and `migration.ex:15`: `vault/1`, `put/3`, `fetch/2`, `erase/2`, `status/2`, `install/1` exist as `09:142` says.
- `pieces/state/scheduler/lib/elzoo/scheduler.ex:32-34,168-169`: the default gap is 120,000 ms and the default TTL is 86,400,000 ms. Both options accept 259,200,000 ms. `09:259` and `04:29` are correct.
- `pieces/integration/webhook-in/README.md:48,64`: 65,536-byte body and 4,096-byte text. `09:134` is correct.
- `pieces/workflow/untrusted-content/lib/elzoo/untrusted_content.ex:5-6,16-23`: `decode/1` takes the six keys that `09:154` supplies.
- `pieces/integration/ai-text/lib/elzoo/ai_text/config.ex:14,23`: `sink` and `artifacts` exist.
- `pieces/state/artifact/README.md:58,656`: `delete_all/3`. `pieces/domain/principal/README.md:42`: `require_human/1`.

## 2. Round 2 closure check

### `07-external-plan-audit-r2a.md`

| Item | Status | Evidence in v0.3 |
|---|---|---|
| B1 STT destroys the next input; late PUT | Closed | `09:243-253`, `09:300`, `02:151-163` |
| B2 acting steward cannot withdraw; false laws | Closed | `09:192`, `09:194-195`, `09:201`, `09:204-212`, `09:178` |
| B3 cutoff depends on arrival order | Closed | `09:176`, `09:197-198`, `09:207`, `09:236`, `09:258-260`, `02:114-127` |
| B4 challenge is not a fresh human decision | Closed | `09:263-266` |
| B5 `STOP` and `CleanExit` complete too early | Closed | `09:232`, `09:235`, `09:267-271` |
| B6 M0 too early; pass with zero exposure | Closed, one gap | `09:51-58`, `09:113`, `02:33-45`, `02:195-235`; see H1 |
| H1 vault cutover | Closed (reseal removed) | `09:35-40`, `09:140-147`; see M3 |
| H2 `text_ref` not enforced | Closed | `09:149-154` |
| H3 render with no successor | Closed | `09:93-105`, `09:238` |
| H4 circle authorization, table list | Closed | `09:229-241`; see N1 |
| H5 reservation identity, STT bound | Closed | `09:216-217`, `09:240`, `09:299` |
| H6 receipt preimage | Closed | `09:255-256`, `09:234` |
| H7 provenance API | Closed | `09:161-170` |
| H8 Path O signing, Cohort B rules | Closed in design | `09:277-283` |
| M1, M2 | Closed | `09:41-44`, `09:134`, `09:282-283` |

### `07-external-plan-audit-r2b.md`

| Item | Status | Evidence in v0.3 |
|---|---|---|
| B1 purge before read | Closed | `09:243-253` |
| B2 assignment without an act; state with no exit | Closed | `09:182-183`, `09:195`, `09:198`, `09:200-201`, `09:206` |
| B3 formula has no denominator | Closed, one gap | `02:202-235`; see H1 |
| H1 `state_seq` has three jobs | Closed | `09:93-105`, `02:95-106` |
| H2 no proof step, no login method | Closed | `09:264-266` |
| H3 `STOP` incomplete | Closed | `09:267-268`, `02:169-176` |
| H4 Stage-1-caller gate | Closed | `09:35-44`, `09:131`, `09:157` |
| H5 plain SHA-256 in intents | Closed | `09:153`, `09:296` |
| M1–M10 | Closed | `09:253`, `09:229`, `09:241`, `09:269-271`, `09:217`, `09:55-58`, `09:169`, `09:256`, `09:298-302` |

Cross-document check: `git grep` for `Rev M.S`, `state_seq`, `13-field`, `12-command`, `reseal_legacy`, `delete_all/4` finds only append-only history in `insights`. `01`, `04`, `05`, `06` and `README` agree with `09` v0.3.

## 3. Remaining findings

### [BLOCKER]

None.

I looked for a contradiction, a broken privacy rule, a state with no exit, a mismatch with Elzoo source and an error in the formula. The transition table has an exit from each non-terminal state. Each role assignment needs `ConfirmMode`. The cutoff settles one time. The staging table keeps each input until its reader is done. The formula divides by a value of 2 or more.

### [HIGH]

**H1. Three handoff results have no single class on the Cycle Sheet. Correct this before the M0 signature.**
- Evidence: `02:202` says the results are mutually exclusive. `02:208-212` defines them.
- Case 1: a Steward no-show that the Scribe reports, with no Backup. The system records `ScaledDown(EventNightUnfilled)` (`09:200`), which is an involuntary scale-down. The words of `02:211-212` ("Remained `Claimed` … into Event Night, yet neither … delivered") also apply. The Baseline arm has no phase, so the collector can count it as `missed`. Then the same event goes into different ratios of part 2 (`02:228-231`) in the two arms.
- Case 2: the circle cancels an event after `T-7d`. `voluntary_cancelled` is only before `T-7d` (`02:203-204`). The result is not `completed`, involuntary or `missed`, so `evaluable_handoffs` (`02:205-206`) is not defined.
- Case 3: the late-software rule (`09:55-58`) adds a plain-chat cycle. No text says if that cycle counts in the Baseline sums.
- Why HIGH and not BLOCKER: the mathematics is valid, and each case needs one sentence. But M0 freezes the sheet, and a change after Cycle 1 breaks the pre-registration.
- Fix in `02` §6: (1) "`missed_handoffs`: no person told the Scribe before the event start, and setup or pack-down did not occur. A no-show that the Scribe knows during the event window is `event_night_unfilled`." (2) "An event that the circle cancels after `T-7d` is `voluntary_cancelled` and is not evaluable." (3) "Baseline is the two pre-registered cycles. An added plain-chat cycle is recorded and is not in the sums."

### [MEDIUM]

- **M1. `CompleteHandoff` has a time limit.** `09:202` needs `event_window_open == True`. If the Scribe closes the handoff the next day, the only command that is left is `CancelHandoff`, and the ledger then records a done handoff as cancelled. Fix: use a supplied fact `event_started == True` for `CompleteHandoff`.
- **M2. The scanner query has no phase filter.** `09:260` selects on `cutoff_decision` only. A cancelled or completed handoff keeps `CutoffPending` or `CutoffUndeliveredAlerted`, so the scanner sends a refused tick each 60 seconds without end. A `Draft` has no defined `cutoff_decision` (`09:188` sets it at `OpenInvite`). Fix: add `AND phase IN ('Invited','Claimed')` to the first clause and `AND phase = 'Invited'` to the second.
- **M3. "Verified zero legacy vault rows" has no recorded evidence.** `09:35-36` and `04:27` state a fact about a different repository. The closure of r2a H1 depends on it. `install_scoped/1` (`09:144`) uses the same three table names as `install/1`. Fix: label the statement as an assumption until Wave 2A. In Wave 2A, record the result of `to_regclass('public.elzoo_vault_subjects')`. Make `install_scoped/1` refuse a prefix that has the legacy tables.

### [NOTE]

- **N1. Four counts do not agree with their lists.** Commands: "15" (`09:114`, `09:132`, `09:172`) and "17" (`09:202`, `04:24`). Tables: "12" (`09:115`, `09:228`, `09:230`), then "13", "14", "15" (`09:241`); the list has 15, and 16 with `quiet_steward_member_devices`. Receipt: "18-Key" (`09:255`, `02:167`), but the object in `09:256` has 21 keys. Signature: "18-Field" (`09:277`), but field 18 in `09:279` holds two values. The lists are the specification. Correct the labels in the M1 Proposal Issue.
- **N2. Two names differ in PR 1C.** `09:131` and `09:157` name `confirm_slots/2`. `09:163-169` defines `confirm_mode_decision/1` and `resolve_slot_provenance/1`. `09:164` returns `Allowed(HumanEntered())`, and `09:190` reads `Allowed(occ)`. The compiler will force one answer in M1.
- **N3. `ai-text` cannot check the HMAC.** In `09:153-154` the Piece has no key, so it compares the tag that the Need returns. State in the PR 1B README that the host attests the bytes, or let the Need return the key in memory.
- **N4. Small text items.** `02:157` destroys `text_key` at confirm; `09:249` destroys it when `SlotExtractor` succeeds. `09:302` says "`1.6` if new backup"; the table gives 1.6 for the new `ClaimBackup` and 1.7 for the report. `09:113` says "Pass Round 2 review". v0.3 has no bucket lifecycle rule for `intake/`; a PUT that lands after the 5-minute tombstone stays as ciphertext with no key until `CleanExit`. Keep the 1-day rule as a backstop.
- **N5. Hygiene.** I found no credential, host name, local path or personal name in the files that I read. `README:95` and `README:131` say "Ready"; they also say that no run-time evidence exists, which is correct.

## 4. Verdict

**GO TO EXECUTE**

Conditions that need no new audit round:
1. Apply the three sentences of H1 to `02` §6 before the M0 signature of the formula.
2. Carry M1 to M3 and N1 to N4 into the M1 Proposal Issue and the Wave 2A and 2B pull requests.

Apply the three sentences of H1 to 02 §6 before the M0 signature; all other items can go into the Milestone 1 and Milestone 2 pull requests.
