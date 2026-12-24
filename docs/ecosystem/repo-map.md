# Repository map

What Elzoo is meant to be, compared with what it does. This is an assessment for the
owner, not a plan and not a Contract. It changes no code and closes no gap.

- **Commit mapped:** `0894dcdb7a52718db5fcc67f74f863bb9c04a8de` (`main`, 2026-12-20).
- **Mapped on:** 2026-12-23.
- **Method:** four independent readings (intent and history; concepts and code; failure and
  recovery; boundaries) and two deeper code traces. Fresh reviewers then tried to disprove
  the findings against source, history, the hosted log and small reproductions. Wording
  below is the version that survived.
- **Test basis:** the hosted `Check` run
  [50553569433](https://github.com/balungpisah/elzoo/actions/runs/50553569433) and the
  Gleam run passed on this exact commit. In the `Check` run 6,918 of 7,048 tests ran with
  no failure, on real PostgreSQL and MinIO. The other 130 are excluded by design and their
  Pieces are covered by an aggregate consumer test. No full suite was run for this map.

**Labels.** *Working*: built and checked. *In progress*: on a current plan, unfinished.
*Gap*: promised but missing or wrong, with no open issue or pull request found.
*Unclear*: the owner decides. **Author** marks a statement in the repository; **inference**
marks a conclusion of this map.

This repository is public, so details of private consumers are left out here.

## Purpose

Elzoo is a public shelf of tested Cure and Elixir building blocks, called Pieces. A
developer copies the Pieces they need into their own application and owns the copy.

- **Author:** "Build a source catalogue of honest, composable Cure/Elixir Pieces for
  reliable systems" ([GOAL.md](../../GOAL.md)).
- **Author:** the owner chose a recipe-driven bot platform as the first product aim on
  2026-11-11 ([bot platform plan](../plans/bot-platform.md)). That plan and the first
  release have merged.
- **Inference:** since mid-December the work has been mostly hardening. No current document
  says what comes next. Success is defined per task ("grounded and bounded"), not for the
  catalogue as a whole.

## What this repository owns

| Capability | Label | How it was checked |
| --- | --- | --- |
| Catalogue of 182 entries: 158 ready, 17 deferred, 7 planned. Registry, ledger, manifests and disk agree | Working | Recounted by two separate scripts; hosted ledger check |
| Copying Pieces with their dependencies, tests, license and a SHA-256 receipt (`mix elzoo.take`) | Working | Hosted tests build generated consumer applications; a real copy was compared byte for byte |
| Durable event log and PostgreSQL store; lost commit replies are reported as unknown, not failed | Working | Code and tests read; conformance runs on Memory and PostgreSQL |
| External effects recorded before sending, never resent silently after a crash | Working, with gap 4 | Code and tests read |
| Runs that recover after a crash, with stale writers fenced | Working, with gaps 3, 7 and 10 | Code partly read, tests, isolated runs |
| Approval, approval release, budget, metering, idempotency | Working within stated limits | Code and tests read |
| Tenant isolation by PostgreSQL row security | Working | The hosted log shows the non-owner role tests running |
| AI text, embedding and audio, MCP, OAuth and outgoing webhooks | Working against fakes and loopback servers only | Piece READMEs disclose this; no live provider evidence |
| Encryption, erasure, document parsing, checkout | Working, with gaps 1, 2 and 5 | Code read, isolated runs |
| State-machine checking ([#1560](https://github.com/balungpisah/elzoo/issues/1560)) | In progress | ELZ-604 to ELZ-619 merged; most listed machines are not covered |
| Pilot Pieces ([#1617](https://github.com/balungpisah/elzoo/issues/1617)) | Working; the issue is still open | All six pull requests merged; acceptance lines were not checked one by one |

"Ready" means a usable narrow Contract with at least one test. It does not mean proved: 113
of the 158 ready Pieces make no proof claim, which is allowed.

## The upstream contract

This is what a consumer may rely on today, from
[consuming](../consuming.md) and [AGENTS.md section 3](../../AGENTS.md#3-build-standards).

**Stable**

- A Piece ID names one capability and survives fixes, improvements and breaking changes.
- A copy changes only when its owner takes it again. There is no silent upgrade.
- The copier refuses to overwrite a file that differs.
- A receipt names the exact source commit and the SHA-256 of each copied file.

**Not stable**

- Behaviour under the same ID may break. The promise is an entry under `## Changes` in the
  Piece README, saying what breaks and how to move.
- A changed stored format comes with a reader of the old format or a migration step.

**How versions work**

- There are no tags, GitHub releases or version numbers. A version is a `main` commit whose
  push run is green. The first release is one documented merge commit.
- Consumers learn about a break only by reading `## Changes`. Updating is a manual merge.
- Elzoo tests generated consumers, never a real downstream repository.

**Not stated:** whether database table shapes are part of the contract, and whether a
security update to a dependency must be announced to consumers. Transitive packages are the
consumer's own lockfile duty.

## Boundaries with the other repositories

| Repository | Elzoo provides | Elzoo needs | Interface | Label |
| --- | --- | --- | --- | --- |
| Private consumers | Pieces as copied source | Reports of defects and missing capabilities | Copy receipt | Working |
| RataHQ | Nothing today | Nothing today | None. Elzoo's [research](../research/ai-orchestrated-org/README.md) proposes a possible later adapter; RataHQ does not mention Elzoo | Unclear |
| Two further private sibling repositories | Nothing directly | Nothing | None. No copied Elzoo code was found in either | No boundary |

The copy search in the other repositories was by name and exact content, so a rewritten
copy would be missed. Details of private consumers are reported to the owner separately.

## What it should not do

**Author**

- Be a shared runtime or a dependency that applications start
  ([consuming](../consuming.md)).
- Recreate the old Zoo repository or fill a quota of patterns ([GOAL.md](../../GOAL.md)).
- Wrap a library whose own contract is enough ([README](../../README.md)).
- Call a test a proof, or claim more than the evidence shows.
- Put an Ash wrapper in core Pieces ([choices](../choices.md)).

**Inference**

- Hold product behaviour, user interface, tenant policy or deployment. Those belong to the
  consuming application.
- Decide a consumer's credentials, authorization, retention period or DNS pinning. Pieces
  take these as declared Needs.

## Key concepts and invariants

| Concept | Rule | Enforced by |
| --- | --- | --- |
| Contract | Each Piece states what it promises, assumes and leaves open | Presence by CI; truth by tests and review |
| Grounding | Proof, type check, test, monitor and upstream contract stay distinct | CI checks form, not strength (gap 8) |
| Operator, Effect, Adapter | Pure decisions do no I/O; effects go through Adapters | Partly CI: `@extern` is refused in every Cure file but one. Elixir modules rely on review |
| Need | A Piece declares what the host must supply. A Need is never authority | Each Piece's construction checks |
| Delivery | At least once. Acknowledge only after success or dead-lettering | Piece code and tests |
| Uncertainty | An unknown outcome is reported as unknown | Store conformance tests |
| Piece ID | Stable for the life of the capability | Prose and review only |
| Breaking-change note | Every break has a dated entry | Prose and review only (gap 9) |
| Receipt | Describes the original bytes. It does not certify later edits | Written by the copier; Elzoo has no command that checks a copy later |

The event log and effect intent have the widest reach: 23 and 21 Pieces depend on them
directly.

## Ranked gaps

Order is by impact and likelihood together. "Run" means reproduced in isolation; "read"
means traced in source. No open issue or pull request was found for any of these when the
map was written.

**Status on 2026-12-23, `main` at `2cfe2010`.** Pull requests #1807 to #1815 were merged
after the map. The text of each gap below is kept as mapped; this table says what changed.
"Closed" means the merged change addresses the gap as described; it was read from the merged
diff and its pull request, not re-run for this update.

| Gap | Status | Change |
| --- | --- | --- |
| 1 | Closed for the mapped case | #1807 (breaking, dated entry): a late effect of a dead holder is found by a confirming read and compensated. Two narrower windows remain and are stated in the README limits and `piece.json`: a stale call that commits after the confirming check, and a compensation pass paused between its lease check and its Piece call |
| 2 | Closed | #1809 (breaking for some HTML): a parse-work bound and a corrected time section. The README now says that no time limit exists and recommends a deadline |
| 3 | Closed | #1808: the outcome is kept and looked up again |
| 4 | Closed | #1811: the entry says what is unsafe and names the host preconditions. No migration order is offered, because none has been run |
| 5 | Closed | #1811: a warning in [choices](../choices.md) and in the `state/retention-erasure` limits |
| 6 | Closed in text | #1811: the README says that a hostname option alone does not pin. The Piece's own test still does not cover a pinned transport |
| 7 | Closed | #1808: the read takes the model out of the version tag |
| 8 | Open | Not touched. Owner question 8 |
| 9 | Partly closed | #1811 added the two missed entries. There is still no guard |
| 10, AI embedding and audio | Closed | #1813 |
| 10, result reader | Open | Not touched |
| 10, conversation timeout | Closed | #1814 |
| 10, `run-host` retained results | Closed | #1815 |
| 10, SQL migration and jobs function | Closed | #1811: upgrade notes with the statements to run |
| 10, stale text | Closed | #1812 |
| 10, older plan pages | Closed | #1812: a dated correction note on each page |

### 1. Checkout can finish as compensated while the wallet keeps the credit

- **Promise:** a late effect is compensated at once
  (`pieces/assembly/ledger-checkout/README.md:214`).
- **Evidence (run, with stand-ins for the database and other Pieces):**
  `reconcile_stale_effect` (`ledger_checkout.ex:686`) works only while the stalled process
  lives and its database calls succeed. Otherwise the charge is refunded, the wallet keeps
  the credit and the checkout reads `:compensated`. Nothing records or lists the mismatch.
- **Impact:** wrong money, silently. **Likelihood:** very low; it needs a holder stalled past
  its lease, a replacement that refunds, and a late commit. **Confidence:** high on control
  flow; not run on PostgreSQL.

### 2. Document parsing time is not bounded by the input limit in a useful way

- **Promise:** "Bounded UTF-8 text from untrusted document bytes"
  (`pieces/integration/document-parse/README.md:3`). Lines 139-142 say CPU time is bounded
  only by the 8 MiB limit and quote about 10 seconds.
- **Evidence (run):** the input limit alone is not a sufficient time bound.
- **Impact:** set your own time limit around parsing of untrusted documents; the README does
  not say so. **Confidence:** high.

### 3. Run engine protocol version 2 can lose a finished local result

- **Promise:** the one-shot outcome is preserved when a state read fails
  (`pieces/assembly/run-engine/README.md:3267-3273`).
- **Evidence (run on Memory stores):** `coordinator.ex:382-406` drops the message when one
  journal lookup fails. The work later settles as expired instead of completed.
- **Impact:** a wrong outcome for completed work. Version 1 is the default and is not
  affected, and `run-host` never selects version 2. **Confidence:** high.

### 4. The effect intent upgrade note omits a safety step

- **Promise:** intents are kept through duplicate-request horizons
  (`pieces/delivery/effect-intent/README.md:196-197`).
- **Evidence (activation run, later dispatch read):** line 251 says to re-initialize intent
  streams and does not say to settle dispatched intents first. A consumer who follows it and
  resubmits the same identity can repeat an external effect. A consumer who does nothing is
  safe: the owner refuses to start on the old format.
- **Impact:** a possible duplicate external action during an upgrade. **Confidence:** high on
  the mechanism, medium on likelihood.

### 5. Finishing an erasure also removes live data

- **Promise:** destroying an old key-encryption key "finishes the erasure"
  (`docs/choices.md:86-90`).
- **Evidence (read):** subject keys are never re-wrapped, so every live subject first stored
  under that key becomes unreadable too. A Piece test shows it
  (`retention_erasure_scoped_test.exs:1652-1669`). The missing re-wrap is disclosed; this
  consequence is not.
- **Impact:** data loss for an operator who follows the text. **Confidence:** high.

### 6. The OpenAI-compatible connector does not explain how to pin an address

- **Promise:** every call reaches only the checked addresses
  (`pieces/integration/ai-text-compatible/README.md:10-12`).
- **Evidence (run on loopback):** pinning is stated as the host's duty, but the README names
  `connect_options` without saying that a hostname option alone does not pin. The outgoing
  webhook Piece says so (`pieces/integration/webhook-out/README.md:118-123`). This Piece's
  own test uses the form that does not pin.
- **Impact:** a host can believe it is protected when it is not. TLS verification limits the
  harm. **Confidence:** high.

### 7. Run status is unavailable after a checkpoint while a Unit is stopped

- **Promise:** the engine answers the last committed state
  (`pieces/assembly/run-engine/README.md:1351-1357`).
- **Evidence (run with a stand-in for the Cure replay module):** `coordinator.ex:4466-4482`
  does not remove the version tag that `durable_unit.ex:484-489` writes. If the Unit dies in
  a short window, the engine can also halt.
- **Impact:** intact history looks unavailable. Checkpoints are off by default and no
  catalogue caller was found, so this is dormant. **Confidence:** high.

### 8. "Proof" covers more than the repository's own definition

- **Promise:** a proof is a quantified or exhaustive law
  (`docs/development/03-claims-and-evidence.md:8`).
- **Evidence (counted twice):** 73 of 424 proof claims take no parameter and check fixed
  cases. About 22 of them form complete case tables and may count as exhaustive. All six
  event-log proofs concern `count_step`, which production never calls, and the README does
  not say that.
- **Impact:** the headline number overstates what is proved. **Confidence:** high on counts.

### 9. Breaking-change notes have no guard and were missed twice

- **Promise:** every breaking change has a dated entry (`AGENTS.md:77-83`).
- **Evidence:** `delivery/room` (`987ff6d9`) and `integration/webhook-out` (`66c336b4`,
  `a32cc913`) changed behaviour without one. In a random sample of 25 commits, 10 of 11
  contract-changing pull requests complied, so these are isolated misses.
- **Impact:** the note is the only signal a consumer gets. **Confidence:** medium-high.

### 10. Smaller confirmed gaps

| Gap | Evidence | Basis |
| --- | --- | --- |
| AI embedding and audio return `adapter_error` without telling the result sink, though both promise one delivery per attempt. AI text was fixed in #1805 | `ai_embedding/adapter.ex:58-65`, `ai_audio/adapter.ex:35-40` | Run |
| The result reader loads up to 64 rows before checking its budget; the README says one | `result_reader.ex:222-223`, `run-engine/README.md:644-645` | Run |
| Conversation accepts a timeout that raises above 4,294,967,295 ms | `conversation.ex:194-201` | Run |
| `run-host` drops retained local results after a request-cap stop | `run_host/runner.ex`, `run-engine/README.md:1013-1016` | Run at handler level |
| The SQL migration cannot be rerun, and three newer indexes have no upgrade note | `pieces/integration/sql/README.md:132` | Read |
| The hardened jobs function reaches existing databases only if reinstalled, and no note says so | `9f141f73` | Read |
| Stale text: open design tasks that are closed (`docs/architecture.md:68-69,418-440`), security tests described as not running (`docs/choices.md:178-188`), money and identity as unimplemented (`docs/capability-coverage.md:15`), the old codec (`effect-intent/README.md:172`), old checkpoint witnesses (`durable-unit/README.md:164-165`) | As listed | Read |
| Older plan pages still require a new ID for a breaking change (`docs/plans/bot-platform.md:379`, `docs/plans/first-release.md:26`, `docs/plans/roadmap.md:76-77`) against `AGENTS.md:77-83` | As listed | Read |

**A recurring pattern (inference).** Fixes often land in one Piece without a check of its
siblings. The webhook and AI text fixes both left a sibling behind.

## Questions only the owner can answer

1. Is Elzoo a general public catalogue, or mainly a supplier for private consumers? This decides
   how much compatibility and release work is worth doing.
2. What is the next goal after hardening?
3. Is a green commit enough as a version, or are tags and a stable line wanted?
4. Are database table shapes part of the contract? Consumers can query them directly today.
5. Must Elzoo announce dependency security updates to consumers?
6. One damaged outbox row, or one whose destination was removed, blocks its whole stream
   until it is repaired. Is failing closed intended? The outbox README states the page rule;
   the jobs README offers dead-lettering without this exception.
7. Store tables sit outside row security by design. Should the store and engine READMEs say
   so? Today only [choices](../choices.md) and the tenant isolation Piece do.
8. Should a single fixed case be called a proof?
9. Should [#1617](https://github.com/balungpisah/elzoo/issues/1617) and
   [#98](https://github.com/balungpisah/elzoo/issues/98) be closed, and should
   [#1560](https://github.com/balungpisah/elzoo/issues/1560) continue? #98 served a merge
   queue that no longer exists.
10. Is a RataHQ adapter a real goal or only research?
11. Is live-provider evidence wanted for the AI, MCP and OAuth Pieces?

## Not checked

- Large parts of the run engine's coordinator, and most of its transition and capacity code.
- Real PostgreSQL races, the Lua C host and third-party library internals.
- Every claim against its test. The most consequential Pieces were traced; the rest were
  counted and sampled.
- The two spikes. Correction (2026-12-23): only the `check-spike` job is skipped on a push to
  `main`. The Ash experiment's formatter and tests run there as the `ash_spike` stage of
  `check-root (1/4)` (seen in run
  [51285266086](https://github.com/balungpisah/elzoo/actions/runs/51285266086)), and the
  Gleam experiment in the Gleam run. Their source was not read for the map.
- Consumers other than the sibling repositories.
