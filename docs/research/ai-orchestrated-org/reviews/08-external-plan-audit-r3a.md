# Round 3 closure audit — Draft PR #1616

Verdict: BLOCKERS OPEN

Pinned SHA verified: c5f86172f4f323f3c296135926c7af30d774db69. The first command was git fetch origin docs/research-ai-orchestrated-org. FETCH_HEAD, the remote-tracking branch, and refs/pull/1616/head all resolved to that SHA. Its parent is 7b6b08d73894eb1e6e35a52bc32b605cda09f274.

I inspected the v0.3 plan, governing documents, INS-079–INS-081, and the non-archive diff against the pinned Elzoo contracts and source. I formed the findings before opening the two Round 2 archives, then checked the archive additions last. The full 11-file diff passes git diff --check. Working-tree status matched before and after. I made no edits or commits and ran no builds or migrations.

Four decisions remain open. Two affect what the circle must agree to before Baseline Cycle 1: when an invitation counts as delivered and how a post-invite cancellation is scored. The other two affect whether a shared-phone backup can accept promotion and whether an individual STOP can finish.

## Round 2 blocker/high closure

A denotes reviews/07-external-plan-audit-r2a.md and B denotes reviews/07-external-plan-audit-r2b.md. @ gives the archive line. 02 and 09 refer to 02-v1-pilot-wedge.md and 09-master-implementation-plan.md under docs/research/ai-orchestrated-org/. All 22 Round 2 blocker/high findings are accounted for. Closed means closed in the specification. Runtime evidence belongs to the implementation PRs.

| Round 2 finding | Round 3 disposition |
|---|---|
| A B1@50 · B B1@87 — staging | Success path closed. STT commits encrypted text_ready and queues extraction before destroying the audio key. slots_ready survives for read-back and manual Fix. Physical cleanup after a late PUT remains open in H2. 09:243–253 |
| A B2@54 · B B2@93 — commitment transitions | Mostly closed. Occupied-backup refusal, active-backup withdrawal, second no-show, event-window guard and undelivered finalization are present. Witnessed promotion still has incompatible identity checks, and one law omits its clock premise. B3 and M1. 09:179–209 |
| A B3@58 — cutoff ordering | T−48 settlement closed. The decision is recorded once, late receipts cannot reverse it, both scheduler bounds are 72 hours, and a separate SQL scan covers an outage. The revision removed the incumbent-channel quorum that supplies the decision. B1. 02:109–127, 09:236,258–260 |
| A B4@62 · B H2@114 — step-up and reload | Closed. Fresh human verification binds the target, body and resource version. Redemption is atomic with the mutation. A client-generated key exists before submission and supports lookup after reauthentication. The cited require_human/1 exists. 09:262–266, pieces/domain/principal/lib/elzoo/principal.ex:75–104 |
| A B5@66 · B H3@119 — STOP and exit | Partial. Revoked consent, role withdrawal, card manifests, the correct Artifact.delete_all/3 arity, restartable exit records and residual disclosures are present. STOP still has an unreachable completion condition. B4. 09:229–241,267–271 |
| A B6@70 · B B3@101 — field evaluation | Original zero-exposure pass closed. M0 now freezes consent, roster and matched WhatsApp outbound reach. Each arm needs two evaluable handoffs, setup labor is separate, and unresolved stops count across all four cycles. The outcome partition still misses a permitted cancellation. B2. 02:33–45,195–235 |
| A H1@76 · B H4@124 — vault and Stage 1 callers | Closed for a fresh installation. Legacy vault/1 stays intact. M1 builds one locked channel provider, and both provenance functions and epistemic state have named callers. The consumer's production inventory was outside this repository audit. 09:33–49,125–147,156–159 |
| A H2@80 · B H5@130 — reference-only privacy | Closed in design. The Stage 1 profile rejects inline dynamic messages, binds resolution to the host scope, uses a per-intake keyed digest over raw bytes, and renders only after resolution. Admission, recovery and dispatch remain appropriate PR 1B test boundaries. 09:149–154, pieces/integration/ai-text/lib/elzoo/ai_text.ex:169–185 |
| A H3@84 · B H1@109 — overloaded counter | Original defect closed. Background receipts and disputes no longer invalidate a card or an assent. The replacement publication predicate still admits a stale edition. H1. 09:93–105,233–238 |
| A H4@88 — scope discovery | Closed in design. One authenticated Door maps to one circle and one dedicated space. A trigger synchronizes directory status, and verification uses an enumerated table list. 09:72–76,228–241 |
| A H5@92 — reservations and STT | SQL reservation closed. First-month creation and logical-operation uniqueness address concurrent initialization and retry accounting. The unparsed-audio tariff ceiling remains unsound. H3. 09:215–217,240,298–299 |
| A H6@96 — receipts and ledger access | Receipt reconstruction substantially closed. The preimage explicitly binds scope, sequence, prior hash, attribution and shown slots, and excludes its own hash. The stated key count and SQL access claim need the corrections in N1. 09:233–234,255–256 |
| A H7@100 — manual and witnessed provenance | Provenance classification closed. Manual edits retain HumanEntered, and all channels refuse a direct confirmation for a witness-required target. B3 concerns how the commitment Piece consumes that verified result. 02:66–84, 09:156–170 |
| A H8@104 — Path O | Cohort B activation and quorum closed. A human-only run-in and signed display acknowledgements are explicit. One wire-format ambiguity remains for the M2.5 interoperability gate. M2. 09:275–283 |

## [BLOCKER]

B1. Cohort A has no rule for deciding that its invitation reached quorum. The plan records individual receipts and branches on sufficient_delivery, but the only specified aggregation threshold belongs to Path O. The diff removed the prior rule for Telegram group-post acceptance and the rule combining WhatsApp recipient delivery with a Human Relay receipt. Two implementations can therefore classify the same locked-channel cycle differently at T−48. That changes the fallback and the M4 outcome. 02:42–45,109–127, 09:188–189,197–198,236,280–281. The removed rules are at 7b6b08d:02-v1-pilot-wedge.md:125–136.

Fix before M0. Restore the two incumbent rules in 02. For T, record the accepted group prompt and its message ID. For W, require delivery or read from at least half the frozen opted-in roster, rounded up with a minimum of one, plus the Relay's group-forward receipt. Apply the locked rule to both arms and record what the collector can observe manually in Baseline.

B2. A permitted post-invite cancellation has no M4 outcome. OpenInvite followed by CancelHandoff at T−6d is legal. The handoff opened at T−7d, so the formula says it is evaluable. It was neither completed nor claimed into Event Night, has no listed involuntary fallback reason, and was cancelled too late for voluntary_cancelled. A collector must either drop an opened handoff or invent a classification after seeing the result. 09:188,202, 02:202–212,217–235.

Fix before M0. Pre-register one disposition for a cancellation after opening, including whether an external event cancellation makes that comparison :indeterminate. State which final outcome wins when a handoff scales down and is subsequently recovered and completed. Require each opened handoff ID to contribute exactly once to the signed sheet.

B3. The promotion guard excludes the witnessed backup it promises to support. PromoteBackupToSteward requires actor_is_current_backup. For a shared-phone backup, direct confirmation is refused. In the mandatory witnessed path the authenticated actor is the Scribe, who must be distinct from the backup. The Scribe can truthfully attest the backup's fresh assent and still cannot satisfy the promotion row. 02:69–84,128–133, 09:161–169,195,255–256.

Fix in PR 1D's contract. Compare the member whose assent was verified with current_backup_member_id. In direct mode that member is the actor. In witnessed mode it is attested_for_member_id, with the distinct authorized Scribe recorded as actor. Keep the named offline-notice commitment. Add this witnessed promotion to the transition oracle.

B4. STOP can remain unresolved after the system has honored the withdrawal. The governing spec measures post-STOP sends. The master plan requires zero post-STOP messages to reach the member. A message dispatched before withdrawal can arrive afterward, and continuing to receive a group forward is outside the host's control. There is a second ordinary case: STOP after a completed handoff can require deleting a historical card, but the unconditional successor-edition step has no legal transition from Completed. An unresolved STOP then prevents M4 from passing. 02:169–176,232–235, 09:97–103,179–183,202,267–271, pieces/delivery/effect-intent/README.md:3–6,48–55.

Fix. Define the committed consent withdrawal as the boundary for new addressed dispatches. Record already-dispatched and independently forwarded messages as residuals. Publish a successor for a live handoff whose visible roster changed. For a terminal handoff, retire the identifying artifact and clear its pointer through the privacy cleanup operation. Let the durable STOP worker finish those steps after the member becomes inactive.

## [HIGH]

H1. A slow render can become the current card after its holder has withdrawn. Suppose the published pointer is 1.1, a claim queues 1.2, and withdrawal commits 1.3. The delayed 1.2 render still passes material_rev = 1 AND current_card_rev < 2. Readers can receive a newly published card naming the withdrawn holder. Fix: require the candidate to match the handoff's authoritative (material_rev, card_rev) at publication. While the matching render is pending, return its status or the current text fallback. A T−24 refresh can resend the same immutable edition. 09:93–103,193–194,233–238, 02:140–145, 07-accountability-frameworks.md:145–151.

H2. Five minutes from intake is not a late-PUT fence. The tombstone deadline starts before upload. If an uncertain write is still outstanding when those five minutes elapse, a HEAD can see absence, cleanup can remove the row, and the write can still land. The pinned ObjectStore contract explicitly limits absence to the instant observed. Live read revocation and the split-key success path remain valid. Fix: retain content-free reconciliation by object key beyond uncertain attempts, or use a verified provider write fence. Treat physical deletion as observed. Exercise a late write after the five-minute deadline in the existing crash test. 09:247–253,300, 02:151–163, pieces/integration/object-store/README.md:98–108.

H3. The unparsed-audio fallback can reserve less than the provider bills. A 256 KiB bound establishes duration only if the accepted stream has an enforceable minimum bitrate. The plan assumes 8 kbit/s for unparsed VBR input. Even at exactly that rate the calculation is 262.144 seconds before billing-unit rounding. A lower rate increases the shortfall. Fix: admit paid STT for validated media with a trustworthy duration or a provider-enforced maximum charge. Otherwise take the existing manual Scribe fallback. Round the reservation up to the tariff unit. 09:215–217,240,299, 02:179–184, 05-end-user-delivery.md:87–98.

## [MEDIUM]

M1. Two acceptance oracles need narrower premises. Cure law 4 omits clock_at_or_past_cutoff == True; the table correctly refuses an early tick. Rehearsal 1 also calls the no-show 1.6 “if new backup.” After promotion at 1.5, accepting that new backup produces 1.6, and the no-show produces 1.7. Fix: add the due-clock premise and the missing claim to the trace. Keep compiler feasibility and BFS execution in M1. 09:192,195–208,295–302.

M2. Path O's final signed field still has two values inside one frame. The outer length prefix does not specify the boundary between expires_at_ms and challenge_nonce. Fix in M2.5: give them separate frames or define a fixed-width timestamp followed by a fixed-width nonce. Pin that choice, optional fields and expected target epoch in the browser/OTP vectors. This affects Cohort B interoperability. 09:275–281.

## [NOTE]

N1. Make the explicit lists authoritative. The receipt object has 21 keys despite its 18-key label. The table names 15 distinct commands, with separate pre/post rows for two commands, while other passages promise 17 constructors. The scoped-table list resolves to 15 before M2.5, despite the 12/13 headings. Correct the labels from the lists. A handoff-scoped /receipt endpoint also leaves the trusted SQL role's underlying SELECT access intact, so describe the privacy guarantee at the API boundary and test the ordinary reader's grant. The fresh-vault assumption can be confirmed by a read-only prefix check at copy time. 09:35–40,114–116,184–202,228–241,255–256, 04-elzoo-piece-mapping.md:37–44,59–61.

Final pre-code execution verdict: BLOCKERS OPEN
