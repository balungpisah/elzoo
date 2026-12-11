# Review 02A: Independent Cold-Read Red-Team Critique of v0.4 Baseline (Reviewer A)

Date: 2026-12-11. Target: `balungpisah/elzoo`, branch
`docs/research-ai-orchestrated-org`, commit `50c3720` (Draft PR #1616).
Preserved verbatim as relayed from independent Reviewer A.

---

# Review 02: Cold-Read Red-Team Critique of the v0.4 Baseline

Target: `balungpisah/elzoo`, branch `docs/research-ai-orchestrated-org`, commit `50c3720` (Draft PR #1616).
Files read: all 7 files under `docs/research/ai-orchestrated-org/`.
Lenses: General Counsel / CFO, Corrupt Insider / Office Politician, Cryptography & Systems Architect, Grassroots / Human-Psychology Realist.
Scope: v0.4 only. I repeat a v0.3 finding only where v0.4 did not fix it.

---

## 0. Bottom Line

v0.4 fixed the v0.3 failures by moving them, not by removing them:

- The rubber stamp moved from the decision to the rationale.
- The coerced falsification moved from the count field to the hold-reason field.
- The anonymity problem moved from ZKP to "who says it aloud at the universal check".
- The worker-protection thesis (a Personal Agent that verifies the Company AI) disappeared under Perimeter Sovereignty. The docs did not admit this loss.

The most important new defect: **Silent Hold, as written, cannot satisfy Principle 2.** It must either record a false reason or record a true reason that an admin can read. Section 1, R1 shows this.

The Five Principles do not specify the most powerful actor in the system: **the operator/admin of Plane 2.** That person configures the Spine, selects the verifier, holds the hold-trigger logs, runs the Company AI and controls Zone B retention. Each v0.4 safeguard routes through that person.

What still holds: inverting the coordination loop, Clay-not-Verdicts, Zone B as an honest ledger, Candlelight mode with voice-note reconciliation, and the deterministic Friction Digest. A v1 can rest on these parts.

---

## 1. Second-Order and Residual Flaws (v0.4 fixes that break another invariant)

### R1. [CRITICAL] Silent Hold contradicts Never Lie to the Ledger
Where: `01-conceptual-model.md` §2 P2; `sidequests/01-schrodinger-note.md` §3; `simulations/02-midsize-operating-company.md` Scene 2.

1. **The count field contradiction.** The routine random audit samples "10% of receiving confirmations". A confirmation therefore exists before the hold. The supervisor demands "sign off that all 50 arrived".
   - If the clerk confirms 50 and then taps Silent Hold, Zone B contains a knowingly false count. This breaks P2, and it is the v0.2 Class B defect again.
   - If the clerk confirms 38, the defiance is visible before any hold occurs. The mask is then useless.
   - If the clerk confirms nothing, the supervisor sees a missing signature.
   The docs do not say what the clerk writes. No answer satisfies P2 and the mask together.
2. **The reason field contradiction.** The UI text "Selected for routine automated verification hold" is false when a person triggered the hold. The system then has two options for its own record of the reason:
   - It stores the true reason. Plane 2 admins can read it (P1 says Plane 2 owns all collective data). The mask then protects the clerk only from people with no admin access, and the corrupt manager's allies often have admin access.
   - It stores the false reason. This breaks P2.
   - It stores no reason. Then nobody can audit the hold, and the hold does not satisfy P4.
   The only coherent design: encrypt the trigger bit to an external custodian (the P5 anchor), so that Plane 2 cannot read it. The docs do not say this.
3. **Known fix, not in the docs.** Procurement already solves this with **blind receiving**: the clerk counts without seeing the PO quantity, and a three-way match (PO / receipt / invoice) blocks payment. With blind receiving, the clerk never "signs off 50". The clerk only enters the count. The design invented a new mechanism and missed the standard control that removes the coercion point.

### R2. [CRITICAL] The mask is statistically weak at realistic audit rates
Let `r` = random hold rate and `p` = probability that a pressured honest clerk triggers a hold. A supervisor who pressured the clerk and then sees a hold calculates:

```
P(clerk triggered | hold) = (1-r)·p / (r + (1-r)·p)
r = 0.10, p = 0.5  ->  0.82
r = 0.10, p = 0.3  ->  0.73
To keep this at or below 0.5:  r >= p / (1 + p)   (r >= 0.33 for p = 0.5)
```

At the documented 10%, the mask gives the clerk roughly 4-to-1 odds against them. A CFO pays for a 33% physical second count only once and then cuts the rate. The cut looks like a lawful efficiency decision: it is logged, attributed and fully P4-compliant, and it disables the protection. Further attacks:
- **Shift scheduling:** the corrupt manager routes shady deliveries to the shift of a colluding clerk. Silent Hold works only when an honest witness is present.
- **Verifier capture:** Tier 1 ("AI worker selection, load-balancing") picks the "independent 2nd counter". In a 60-person firm, the verifier pool is also small and inside the chain of command.
- **Collective punishment:** the mask spreads suspicion across all dock staff. It does not remove suspicion. A paranoid boss punishes the whole dock or fails to renew the fixed-term (PKWT) clerks as a group.
- **Hold-rate drift:** if triggers add to random holds, the observed rate rises above `r`. Management then knows that workers trigger holds, and starts a per-worker analysis. If the design keeps the total hold budget constant (triggers replace random holds), a spam campaign uses all of the budget and random audits stop.
- **Grudge or lazy use:** a hold costs the clerk nothing. Without a cost or a cap, workers use it to delay vendors or rivals. A per-worker cap requires per-worker logs, and per-worker logs unmask the clerk.

### R3. [CRITICAL] Perimeter Sovereignty removed independent verification of the Company AI, and the docs did not record this
Where: `insights-log.md` INS-015 (still `active`) vs. P1 / INS-030.
- INS-015: the Personal Trusted Agent "cross-checks incoming Organizational AI briefs". Under P1, the Personal Agent cannot see corporate data. It therefore cannot cross-check anything. The worker's only AI for work is the company's AI.
- A dishonest or captured Company AI can lie by omission in Mother Briefs. Examples: it leaves out the vendor-registry hit, or it frames options in a selective way. The "Specific Human Ask" and "escape hatch: inspect raw sources" exist only inside the same perimeter. The adversary controls that perimeter.
- **Receipt hashes without preimages are worthless.** Plane 1 keeps `H(artifact)`. Plane 2 keeps the artifact under a "collective retention policy" (§7 Layer 2 text: "raw scratchpad discarded/archived"). After deletion, the hash proves nothing. The anti-scapegoating claim therefore depends on the retention choices of the party who scapegoats.
- Fixes, from minimal to strong:
  1. Plane 2 issues a signed receipt over the **brief that the worker saw**, not only over what the worker submitted.
  2. An external party witnesses an append-only transparency log, so that deletion becomes evident.
  3. A legal hold triggers automatically when a Silent Hold or a dispute opens.
  4. A defined, narrow worker right to keep the preimage of the worker's own submissions, escrowed with the P5 external custodian (not in the personal cloud).

### R4. [HIGH] The AI-extracted Decision Rationale is a rubber stamp one step later, and it creates a ledger lie
Where: `01-conceptual-model.md` §7 Layer 2 ("Auto-extracts a concise Rationale Summary"); Sim 02 Scene 1.
- The AI writes the rationale, and the CEO "reviews, edits, signs". By approval #40, nobody edits. The ledger then holds AI-authored first-person reasons ("Chose Option B due to warranty terms") under the name of a person who maybe never read the warranty. This is a false statement attributed to **A**. It breaks the spirit of P2, and the docs do not see it.
- GC lens: a contemporaneous rationale can support a business-judgment defence, but only when it shows real deliberation. Two hundred approvals with identical AI phrasing are evidence of **non**-deliberation. They become the plaintiff's exhibit. Mandatory written deliberation also increases discoverable material. Counsel will push for short retention of Layer 2, which conflicts with R3.
- The "material" threshold is a Spine parameter. The office politician raises it until few decisions need a rationale. The change is logged and attributed, and nobody reads it (see R7).
- Fix: the human originates the rationale (two spoken sentences or one typed line). The AI only cleans the text. The ledger marks each sentence with its provenance (human-originated vs. AI-drafted-accepted). The rationale must cite at least one source artifact that the human opened. Measure the edit rate, and flag the deterministic signal "rationale accepted unedited N times in a row" to the board/circle, not to the person.

### R5. [HIGH] Universal Routine Checks move the pekewuh moment; they do not remove it
Where: Sim 01 Scene 3; `01-conceptual-model.md` §2 P3 table.
- The check removes the stigma of *raising* the topic. It keeps the cost of *answering*. Somebody must still say "No, there is a party logo on Pak X's banner" aloud in Reboan, often with Pak X in the room. Anonymity fails at answer time, not at trigger time.
- **Decay:** by month 4, a person reads the 2-minute check aloud and the group waves it through. This is the checkbox decay pattern of every compliance programme. Nothing in the design measures or prevents the decay.
- The person who writes the check text owns what the circle sees and what it does not see. This is the priesthood again.
- Fix: write checks only as **observable facts with a recorded answer** ("Photo of venue banner attached: yes/no"), not as judgment prompts. Rotate the person who answers. Record "no" answers in the Friction Digest, so that a check with 0% "no" for 6 months is a deterministic signal that the check is dead. Keep warm *tabayyun* for judgment matters, and do not let the software claim that it solves them.

### R6. [HIGH] The seam between "Deterministic" and "AI" launders AI judgment
The docs label things "deterministic" when their inputs come from the AI:

| Labelled deterministic / guaranteed | Actual input source |
| --- | --- |
| "Non-standard legal/safety clauses never auto-clear" | An AI classifier decides what is "non-standard". A false negative is a silent auto-clear. The ban is only as good as the recall of the classifier. |
| Unit-price outlier vs. market benchmarks | The benchmarks come from AI-extracted quotes or web data. |
| Friction Digest "facts" (mukadimah <24h before event) | AI extraction from chat timestamps and voice notes. |
| Candlelight voice note -> Zone B kas entry, "one-tap confirm" | The AI parses money figures. The person who handled the cash confirms them. There is no segregation of duties. |
| Objective drift ("promised dates exceeded dispatch capacity") | The capacity baseline is a model. |

Direct contradiction: §5 says the Spine becomes "active deterministic + AI guardrails that **clear** standard bounds" (also INS-002 "auto-clear compliant work"). The Actor table says that AI never owns "silent enforcement". An auto-clear is silent enforcement in the permissive direction.

Fix (one rule): **AI may raise, never clear.** Every Zone B field carries a provenance class: `human-entered`, `computed-from-human-entered`, `ai-extracted-human-confirmed`, `ai-inferred`. Blocking and clearing rules may use only the first two classes. AI-derived values can only add an advisory flag. Money entries need a second confirmer who did not handle the money.

### R7. [HIGH] "Logged and attributed" is not oversight
P4 logs Spine changes. It does not log Tier 1 decisions (who gets the good projects, who gets the verifier duty, "equivalent peers" for load balancing). Office politics happens exactly there. The office politician:
- games Tier 1 inputs (availability, claims, capacity shields) to avoid bad work and to capture visible work;
- makes many small, routine-looking Spine edits, so that the log becomes noise that nobody reads;
- times threshold changes just before a deal and reverts them after, with both changes logged and nobody looking.
Fix: define a short list of **protected parameters** (random audit rate floor, materiality threshold, approval caps, verifier pool rules, retention of Layer 2, regime thresholds `k`/`N`). A change to one of them needs two people, a cooling-off period and automatic notice to the external anchor. Publish a monthly Tier 1 allocation summary (who got which kind of work) to the affected group.

### R8. [HIGH] Separate risk nullifiers bring back traffic analysis
Where: `sidequests/01-schrodinger-note.md` §5.2.
v0.4 separated the risk domain from check-ins (this fixes nullifier burn) and dropped chaffing (this fixes the media/timing problem). The result: **any submission in the risk domain is by definition a risk flag**, and no cover traffic exists. A submission 20 minutes after a specific meeting has an obvious timing correlation. Also, for any *specific incident* the effective `k` is the number of witnesses, which is almost always below 25 in any organisation. The Regime B "Integrity & Dissent" row therefore activates almost only for diffuse climate signals, and normal survey tools already handle those with simple minimum-group-size rules. **ZKP for incident integrity is still theater in v0.4; it is only better hidden.**

### R9. [MEDIUM-HIGH] Zone B is both immutable and revocable
§4 puts the "Published Collective Ledger" (immutable, permanent) and the "Work Sandbox" (Layer 2, revocable, GDPR/PDP erasure, retention-governed) in **one zone**. An immutable ledger that holds personal data also needs a crypto-shredding design for erasure requests. The docs do not have one. Fix: split Zone B into `B-ledger` (append-only, minimal personal data, erasure by key destruction) and `B-work` (mutable, retention-governed, legal-hold aware).

### R10. [MEDIUM] Blind indexing is named, not solved
"Time-bucketed escrow identifiers" (`sidequests/01-schrodinger-note.md` §6.2):
- If the index is time only, a court order for one incident unseals every record from every person in that bucket. This is the mass decryption that the docs try to avoid.
- If the index is person + time, the custodian learns who holds records and when. This is a metadata leak to the custodian.
The docs need a decision on what the custodian may learn, not a pattern name.

### R11. [MEDIUM] Pairwise unlinkability has one point of linkage
Identities across collectives are unlinkable, but one cooperative/union Plane 1 host serves all of them for one person. The host is the link. Zero-App Inclusion (WhatsApp phone numbers) is a second link. The "Society-Scale Invariant" is true only for the collectives, not for the host or the chat channel.

---

## 2. Unresolved Legal, Economic and Human Blind Spots

### Legal (General Counsel)
1. **Wrong jurisdiction.** The simulations are Indonesian, but the text cites "GDPR/PDPA". The applicable baseline is Indonesian law: UU PDP (Law 27/2022) for personal data, PKWT rules for fixed-term contracts, and LPSK, whose witness protection covers criminal proceedings and not private-sector internal reporting in general. The "external statutory ombudsman" for a 60-person Indonesian SME probably does not exist. Name one real anchor per arena, or state "no anchor exists; the feature is off".
2. **Consent under employment is not free consent.** "Opt-in" Layer 2 helpers, capacity signals and personal coaching are not voluntary when the employer controls renewal. The docs use consent as a gate and never examine its validity.
3. **Volunteer circles have no legal person.** "Zone B, 100% Collective-Owned" has no owner in law for an unincorporated Simpul. In practice, the person who holds the account owns it: the tech volunteer.
4. **Recording gatherings.** Sim 01 collects "consented audio" from a public gathering with many attendees. Per-speaker consent at that scale is not workable, and the attendees (*jamaah*) are not members.
5. **Privilege.** Layer 2 sessions about legal risk are not privileged unless counsel takes part. The rationale record and the archived scratchpads are discoverable.

### Economic (CFO)
1. **No unit economics.** The docs give no baseline (hours spent on coordination, fraud loss rate, days of approval latency) and no target. A CFO cannot approve a pilot without a number that it moves.
2. **The audit rate costs labor.** A 10% physical second count is labor that recurs every day. R2 shows that a useful mask needs about 33%. Somebody will cut the rate, and the cut will look legitimate.
3. **Running costs for the volunteer circle.** LLM inference, hosting and a maintainer must come from *urunan*. The only person who can maintain it becomes the priesthood (bus factor = 1). When that person leaves, the system stops.
4. **Plane 1 economics** (v0.3 finding 7): still only acknowledged, with no model. Nobody pays for it in v1. Defer Plane 1 (section 4).

### Human / Political (Realist + Insider)
1. **"AI prompts humans" in a hierarchy is algorithmic management.** The literature on gig-platform management shows that workers experience machine-issued tasks as surveillance and loss of control, whatever the tone of the message. "Quiet Stewardship" is the view of the person who designs the system. The clerk sees a machine that gives orders on behalf of the boss.
2. **An accountability sink in both directions.** Workers say "the system routed it to me". Managers say "the system flagged you". P4 covers Spine edits, not these everyday excuses.
3. **Capacity shielding in a company** (the diagram shows "Capacity signals" that cross the perimeter, with no regime restriction): an unexplained decline is a performance issue in a fiduciary setting. A shirker can use it, or a manager can use it against the worker. Restrict it to Regime A, or remove it.
4. **Design *for*, not *with*.** Every simulation is self-authored. Versions v0.1 to v0.4 all appeared on one date (2026-12-10). No real person from either arena has seen the model. A real Simpul with an "organisme, bukan organisasi" ethos can reject any orchestrator. It can see bot-sent *amanah* invitations as presumptuous. The design has no answer to "no, thank you".
5. **v0.3 hidden assumption 3 is unfixed:** "values compile into trade-off functions" remains in §9 Value-Drift Mirroring. The Sim 02 Core Value #3 example works because the value was already an operational metric. *Ikhlas* and *seduluran* do not compile, and the docs still imply that they do.
6. **v0.3 hidden assumption 4 is only partly fixed:** "Discover by interview" still receives polite deflection. Shadow Mode on verbal habits needs data that does not exist.

---

## 3. Audit of the Five Canonical Principles and of the Human / Algorithm / AI Split

### 3.1 Principle by principle

| # | Verdict | Problem |
| --- | --- | --- |
| P1 Perimeter Sovereignty | Keep, rename | Correct as a data-custody rule. It silently killed INS-015 (R3). It has no data-minimisation clause: "Quiet Stewardship" relies on large ingestion (audio, voice notes, chat), and nothing limits it. |
| P2 Never Lie to the Ledger | Keep, widen | Too narrow ("knowingly falsify Zone B" by a human). It misses AI-authored rationales (R4), AI-parsed entries (R6) and the Silent Hold reason field (R1). Widen it to: *every record tells the truth about its own origin.* |
| P3 Precondition-Gated Capabilities | Merge into P5 | This is an engineering method, not a value. It is self-defeating when the protected-against party measures the precondition (an admin computes `k`, a steward sets "material"). A regime cliff at k=24/25 is also arbitrary and gameable. |
| P4 Transparent Stewardship | Split | It bundles three unrelated rules (rationale, Spine audit log, Clay). Transparency without an attention budget decays (R7). "Clay, never Verdicts" is the strongest idea in the corpus, and it is hidden as a sub-clause. |
| P5 Honest Boundaries | Keep, absorb P3 | Good as an epistemic norm. Make it operational: each feature declares its anchor, and *if no anchor exists, the feature is off*. |

"Immutable" is premature. The principles changed within one day, and AI sessions drafted them. This contradicts Tier 4 "strictly human-owned". Call them "v0.4 working principles" until humans in an arena ratify them.

### 3.2 Missing principles
1. **Contestability / due process.** Any automated or AI-assisted output that affects a named person (a hold, a flag, a routing decision, a drift mirror) must be visible to that person, with a way to appeal to a human. Clay-not-Verdicts covers AI prose, not deterministic outputs.
2. **No unwatched watchers (separation of powers).** The person who configures a control is never its only reviewer. This means protected parameters, verifier selection from outside the chain of command, and admin access that an external party logs.
3. **Asymmetric automation.** AI may raise, never clear (R6).
4. **Exit.** A collective can leave with its data. A person can decline the system without penalty, or the system claims no consent.

### 3.3 Proposed minimal replacement set (still five)
1. **Data stays with its owner, and only what is needed is collected.** (P1 + minimisation)
2. **Every record tells the truth about its origin.** (P2 widened + provenance classes)
3. **AI may raise, never clear; humans decide; affected people can contest.** (Clay + asymmetry + due process)
4. **No unwatched watchers.** (protected parameters, separation, external log witness)
5. **Each mechanism names its precondition and its human anchor; without both, it is off.** (P3 + P5)

### 3.4 The Human / Algorithm / AI split
- The split is about **modality**, but every serious threat in both reviews is about **power**. "Humans" puts the CEO, the corrupt Procurement Manager and the PKWT clerk in one column. Their interests are opposed.
- **Two actors are absent:** the **Operator/Admin** of Plane 2 (it controls the Spine config, the verifier routing, the logs, the retention and the Company AI) and the **Model Vendor** (it sees all Layer 2 prose unless inference stays local). The operator is the single trusted computing base of the whole design.
- Fix: keep the three-column split for communication to the public. Add a power map for design: Owner/Board, Manager, Worker/Volunteer, Operator/Admin, Model Vendor, External Anchor. For each mechanism, state which of them it protects against. Most v0.4 mechanisms protect against the Manager and silently trust the Operator.

---

## 4. The 40% Cut: a Defensible, Joyful v1 Wedge

### 4.1 Inventory and decision (20 concept units; 9 deferred = 45%)

| Concept | v1 | Why |
| --- | --- | --- |
| Inverted loop: AI prepares briefs, prompts humans | **Keep** | This is the soul of the idea. |
| Clay, never Verdicts | **Keep** | It is the strongest public-trust idea and costs nothing. |
| Zone B ledger with provenance classes (R6) | **Keep** | It makes P2 testable. |
| Mother Thread + Layer 2 helper, inside the perimeter | **Keep** | It is useful and low-risk once it stays inside the perimeter. |
| Human-originated rationale on material commits (R4 form) | **Keep** | It is cheap, and the GC can defend it. |
| Invitational prompts + Visible Solidarity (open needs shown) | **Keep** | This is the joyful part. |
| Zero-App Inclusion (existing chat, voice notes) | **Keep** | It is a precondition for adoption in both arenas. |
| Candlelight + voice-note reconciliation (with a second confirmer for money) | **Keep** | It is real value on a bad day, and easy to demonstrate. |
| Deterministic Friction Digest | **Keep** | It is the honest small-N learning loop. |
| Logged Spine edits + protected-parameter list (R7) | **Keep** | It is the minimum anti-priesthood control. |
| Universal checks as fact-only checks (R5 form) | **Keep (light)** | Only factual checks, with decay detection. |
| Silent Hold / Masked Random Holds | **Defer** | It is incoherent until blind receiving and an external trigger custodian exist (R1, R2). Use standard blind receiving + three-way match where money exists. |
| ZKP / Zone C / nullifiers | **Defer** | Incident `k` is almost always below 25 (R8). Climate surveys do not need ZKP. |
| Plane 1 Personal Agent, vault, pairwise unlinkability | **Defer** | There is no payer, no custody UX and no anchor. P1 already removed its main job. |
| Schrödinger Record / escrow / blind indexing | **Defer** | No anchor exists in either arena (R10). Keep only signed receipts over the brief that the worker saw (R3). |
| Plane 3 RSI engine + five contracts | **Defer** | `N` is too small in any v1 arena. The Friction Digest is enough. |
| Plane 1 personal coaching (Plane 3 x Plane 1) | **Defer** | It is out of scope and a consent minefield. |
| Machine/Organism spectrum + Tiers 2-4 machinery | **Defer** | Ship Tier 0-1 only. Humans do Tier 2 by hand, with the Friction Digest. |
| Worker profiling / talent placement | **Defer** | It is the highest surveillance perception risk for the lowest v1 value. |
| ORGANIZE kernel + framework lenses (Zachman, OKR, Holacracy) | **Defer** | It is taxonomy and not product. Model one real workflow instead. |

Value-Drift Mirroring: defer. It is safe only when the value is already a metric.

### 4.2 Recommended wedge (one, not two)
**"Quiet Steward for one recurring cycle in one small collective that consents."** It is a monthly gathering, or a monthly recurring operation, with money (kas) and named roles (amanah).

Reasons to prefer it over the SME procurement wedge:
- **Bounded stakes:** no adversarial fraud and no PKWT retention leverage. The design can fail in a safe way.
- **Fast, felt feedback:** each month produces a cycle that people experience. The SME wedge needs quarters, plus integration with an accounting system.
- **It tests the soul:** briefs, invitations, open needs, Clay, the honest ledger, Candlelight. It does not test the hard crypto that v1 cannot defend.
- **It forces the real questions early:** who owns the account, who pays, what happens when the circle says no.

Conditions (otherwise do not ship):
1. Build it **with** one real circle, after explicit agreement of the circle. Do not use a named real community in public docs without its participation.
2. Name the account owner and the second maintainer before the start (bus factor of 2 or more).
3. Money entries: two confirmers, one of whom did not handle the cash.
4. Success measures set before the start: hours of coordination that the volunteers report, unfilled roles at T-48h, reconciliation lag, and the number of "please stop" requests (the kill signal).

**Optional zero-cost pre-wedge:** this repository already runs an AI-orchestrated workflow: AI workers, a deterministic merge queue, review records as rationale, a ledger. Its own `AGENTS.md` grew very complex rules (owner decisions stacked in the review section) and then the maintainers cut it back to a short version. That history is a free natural experiment on Spine accretion and priesthood risk. Read it before the design adds more Spine machinery.

---

## 5. Hygiene Defects in the Corpus

1. **The insights log is stale against its own model.** INS-014 (one raw channel that produces curated work reports), INS-015 (the Personal Agent cross-checks the Company AI), INS-016 (chaffing), INS-017 (Class B escrow) and INS-021 (Schrödinger solves pekewuh by anonymous prompts) are still `active`. v0.4 contradicts or removed each of them. An append-only log with stale statuses breaks its own promise of traceability.
2. **Version skew.** The model is at v0.4, the sidequest and Sim 01 at v0.3, Sim 02 at v0.2. Sim 02 says "v0.1's Coerced Zone B Falsification", but the log places it in v0.2 (INS-029).
3. **The Regime A/B labels are misleading.** Sim 02 is "fiduciary" (Regime B accountability) but uses k<25 integrity tools (Regime A). The table rows are independent gates, but the prose treats regimes as labels for a whole organisation.
4. **Ambiguity in the k<25 row:** "Universal routine checks on *every* item" for a company dock means a 100% second count, which contradicts the 10% random rate in Sim 02.
5. **Schrödinger Record is now a name without a mechanism.** With Class B, chaffing and bulk vault removed, what remains is "a record may exist" deterrence over hashes without preimages (R3). Either rebuild the mechanism with an external custodian or demote it to `sidequest`.

---

## 6. Top Five Actions Before v0.5

1. Redesign or remove Silent Hold. Use blind receiving + three-way match. Encrypt any trigger bit to an external custodian, or delete the feature (R1, R2).
2. Add provenance classes to Zone B, and the rule "AI may raise, never clear". Remove "auto-clear" from §5 and INS-002 (R6).
3. Make the rationale human-originated, with sentence provenance and an unedited-acceptance signal (R4).
4. Add the Operator/Admin and the Model Vendor to the actor model. Define protected parameters (R7, §3.4).
5. Freeze the concept at the section 4 scope, update the stale log statuses, and take the wedge to one real circle before any further hardening on paper.
