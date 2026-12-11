# Review 02B: Independent Cold-Read Red-Team Critique of v0.4 Baseline (Reviewer B)

Date: 2026-12-11. Target: `balungpisah/elzoo`, branch
`docs/research-ai-orchestrated-org`, commit `50c3720` (Draft PR #1616).
Preserved verbatim as relayed from independent Reviewer B.

---

# Independent red-team review of the v0.4 conceptual baseline

Verdict. Pilot one volunteer handoff. Decline a procurement or worker-protection deployment on this baseline. v0.4 gives people a place to sign, a way to pause a payment, and a record of what the system showed them. Its weakest point is what the system can leave out. A company can present authentic documents, collect a sincere human rationale, and produce a complete audit trail of a decision made from an incomplete brief.

I read all seven files at 50c3720 on docs/research-ai-orchestrated-org, with the archived v0.3 review last. The two simulations are scripted walkthroughs. Their outcomes are claims to test. Pinned research folder, draft PR #1616

Three v0.3 findings can close at the design level. Moving Layer 2 into Plane 2 fixes the prescribed copying of work scratchpads into personal custody. Superseding INS-029 removes the instruction to sign a false count. Disabling small-circle ZKP and separating routine and risk nullifiers address two specific anonymity and credential-use mistakes. The following failures survive those fixes or arise because of them. (Log INS-029–035, Schrödinger Record 43–62 and 95–113, prior review 253–272.)

## 1. Where v0.4 still breaks

### 1. The company controls the evidence needed to challenge the company

INS-015 is still active. It promises that a Personal Trusted Agent can cross-check company briefs. Under the new perimeter, the company controls the source collection, the brief, the Child Helper’s view, and access after offboarding. Suppose a warranty amendment was available to Procurement but omitted from the CEO’s packet. Both signatures on the packet can be genuine. A worker’s receipt can establish that a particular submission or exception was acknowledged at a particular time. The receipt alone cannot reveal the missing amendment, reconstruct a withheld submission, or establish that the company acknowledged every warning it received.

Decisive test. Omit a known amendment, revoke the worker’s account, and ask an independent reviewer what the CEO saw and what Procurement held. Give that reviewer a lawful route to versioned originals and a source register controlled independently of the briefing system. Give a worker a separate route when the company refuses to acknowledge a submission. Where neither exists, the defensible verdict is coverage unknown. Keep the perimeter and narrow the anti-scapegoating claim. (Model 58–65, 162–173 and 242–253, Log INS-015, Record 75–91, Company 42–66 and 97–107.)

### 2. Silent Hold transfers risk to the clerk, the reviewer, and the unpaid supplier

Identical screens conceal the immediate trigger. They still convey information. With the example’s 10% random baseline and a hold guaranteed on request, a hold is ten times as likely when someone requested it as under random selection alone. That gives a supervisor grounds for suspicion without identifying the clerk. The simulation also skips the most consequential field on the screen. What quantity can the clerk truthfully enter under observation? If the routine path records a count and the pressured path leaves it blank, the rest of the transaction can reveal the distinction the banner conceals.

There is a CFO problem on the other side. A worker can delay an innocent supplier by requesting verification. Honest workers can also overwhelm it. At an illustrative 100 deliveries a day, the baseline generates ten inspections on average. A second counter who can clear eight starts each day further behind, even before a single worker intervenes. Pressure then moves to whoever can bypass the queue or authorize release.

Terms for taking this control seriously. Allow an ordinary count unverified state. Show all parties the truthful status verification pending. Preserve the distinction between random samples and requested reviews for authorized oversight, so the company never reports a biased fraud rate. Demonstrate that the hold reaches the actual payment-release authority before funds become irrevocable. Fund independent review, a backup, and a deadline for escalating aged cases. Exercise an overloaded queue and a conflicted reviewer. An expiry that silently releases funds defeats the control. A per-worker quota can silence the person with the next genuine concern. (Model 66–83, Record 50–62, Company 68–115.)

### 3. The AI can clear a legal exception by failing to notice it

The Rp 300M threshold correctly routes a Rp 450M purchase to the CEO. It says nothing about whether Legal sees a changed warranty. The company simulation assigns the AI the job of surfacing every non-standard clause. If it misses one, the exception disappears before the deterministic gate has anything to enforce. The same Child Helper can then draft a plausible explanation that warranty terms justified the purchase. A CEO who edits and signs it creates a more persuasive record of diligence than the underlying review warrants.

Change the decision boundary. Automatic clearance needs positively identified, approved inputs covering the complete document and its attachments. Route unknown, incomplete, or changed terms to a qualified owner. On material decisions, capture the human’s decisive fact and what they actually considered. Permit “I did not evaluate C” and “insufficient evidence.” Keep the AI suggestion distinguishable from the adopted reason. Test a changed annex and an attractive but unsupported rationale. Audit a sample of incoming items that never reached Legal. Reviewing only signed approvals misses the failure by construction. (Model 44–48, 85–90 and 242–276, Company 42–64, Log INS-035.)

### 4. The thresholds authorize stronger conclusions than their inputs support

The text correctly says effective witness pool. Even if 25 people are genuinely interchangeable for each release, overlapping releases can expose an individual contribution through their difference. Separate nullifiers establish distinct credential uses. Several real colleagues can still repeat the same rumor. Pairwise keys likewise leave schedules, event details, and a common personal service available for correlation. The promise that multi-collective sync can never enable surveillance exceeds the stated property of the keys.

N has a related ambiguity. The model invokes Plane 3 for a person at N = 1, declines heavy learning over three gatherings, and describes 11 over-capacity promises as driving 60% of overtime. One person can generate many observations. One demand shock can also generate 11 late orders and overtime. The missing definitions are the unit of observation, the comparison, and the decision the evidence permits.

Give each gate an owner, an expiry, a safe fallback, and a claim it licenses. Evaluate privacy across the history of releases. Label a possible cause as a hypothesis. A volunteer handling money, a three-person dock processing thousands of deliveries, and a large company asking about one incident each occupy different combinations of social obligation, k, and N. Selecting one regime for the organization would misclassify all three. (Model 72–96, 130–136, 174–182 and 339–353, Record 95–120, Company 117–135.)

### 5. “Collective-owned” leaves the hardest legal decision unassigned

Take a witness note that includes a supplier contact and an allegation about a manager. The note concerns collective work, a third party, and a potentially protected disclosure. Which person may preserve it, inspect it, correct a misidentification, or disclose it when management itself is implicated? Labelling two zones “100% owned” gives incompatible parties confidence without answering the case. Likewise, an employer can exclude ordinary managers from Layer 2 while retaining exceptional access. A worker deciding what to type needs to know who can exercise that access, under what circumstances, and for how long.

Strike the company simulation’s “full legal compliance” claim. Specify the deployment jurisdiction, processing purposes, retention and preservation rules, provider access, and the route for disputing a record after departure. Distinguish a durable record that a correction occurred from indefinite retention of every person’s words. A printed Candlelight sheet or forwarded chat also needs an explicit limit on what it contains, since offboarding cannot retrieve every copy.

Naming external counsel or an ombudsman supplies a destination. Independence requires a mandate, funding, an alternate for conflicts, and someone empowered to act if the employer declines to cooperate. Ask who pays that person when the complaint is against the payer. (Model 58–65, 91–96, 162–173 and 270–277, Record 124–150, Company 97–115 and 139–145, Maiyah 112–123.)

### 6. A universal question can produce universal assent and zero information

The Swadaya check removes the signal that someone secretly triggered a venue review. It leaves the social cost of answering honestly. A respected host offers a venue without conditions and asks for a sponsor banner the following week. Every checklist can remain green. Who can reopen the decision without publicly accusing the host? Give a rotating pair responsibility for confirming what the host agreed to, a private route to raise a change, and permission to leave the offer unresolved. Test the changed offer. Checklist completion measures attendance at the question.

Visible Solidarity has the same weakness. If everyone knows who owns the sound equipment, repeatedly announcing an empty sound role can name the exhausted volunteer without printing their name. A digest identifying the same two midnight packers can do the same. Give the circle a deadline at which it scales down the event. A real option to hold an acoustic gathering makes declining sound duty credible.

Finally, receiving an elder’s voice note establishes access to an input channel. Equal voice requires that the elder can hear the resulting record, correct a mistaken attribution, and do so before anyone acts. Two stewards giving different Sunday recaps of the same kas payment is a better stress test than one flawless transcription. (Maiyah 47–55, 66–93 and 99–123, Model 288–295, Log INS-024 and INS-034.)

## 2. The constitution and the division of authority

The five principles mix rights, implementation choices, admission criteria, and cautions. They give no precedence rule when protecting the reporter conflicts with explaining a hold, or when revoking work access conflicts with challenging the employer. I would keep five slots and change their contents.

| Current principle | Judgment and revision |
|---|---|
| 1. Strict Perimeter Sovereignty | Keep the custody boundary. Add purpose, retention, authorized disclosure, and a route to challenge the custodian. A company’s possession of a document cannot settle every interest in its contents. |
| 2. Never Lie to the Ledger | Keep it. Distinguish reported, observed, verified, disputed, and corrected. A truthful entry that someone attested to delivery can coexist with uncertainty about what arrived. Downstream rules must respect that uncertainty. |
| 3. Precondition-Gated Capabilities | Keep it and absorb the operational content of Principle 5. A required institution must accept the duty and have the resources to perform it. Losing a prerequisite must disable or downgrade the capability. |
| 4. Transparent Stewardship | Keep it with different audiences. Workers need intelligible rules, material changes, and a way to object. Independent oversight needs evidence about how the rules operated. Broadcasting reporter-linked details can destroy the protection under review. |
| 5. Honest Boundaries of Software | Preserve its candor as a requirement for every claim. Use the constitutional slot for contestability and remedy. An affected person needs a timely way to challenge an omission, pause reliance on a bad record, obtain a correction, and reach someone with power to repair the consequence. |

The Human / Algorithm / AI split needs an authority test at each decision point. Who supplies the facts, chooses the options and recipients, authorizes the effect, controls release, and hears the appeal? The operator who changes retrieval or prompts, the provider who can change model behavior, the CEO who signs, and the worker affected by the result have different powers. “Human-owned” obscures those differences.

A Tier 1 priority change can let an option expire before anyone sees it. Reversing the queue order tomorrow cannot restore yesterday’s opportunity. A Tier 2 “safe threshold trial” also needs an explicit boundary with the Tier 4 thresholds reserved to the Spine. Classify a change by its consequences. Log changes to prompts, data sources, and routing whenever they can alter who gets heard, paid, or reviewed. (Model 39–48, 193–204, 242–253 and 327–335.)

## 3. The 40% cut and the first wedge

Cut four of the model’s ten design sections after the problem and constitution (§§3–12). This gives the percentage a denominator in the authors’ own document. It measures conceptual scope. Engineering effort is unestimated.

| Defer wholesale | Why it earns no place in v1 |
|---|---|
| §6 Universal ORGANIZE kernel and framework lenses | One handoff requires a purpose, a steward, and a due time. A universal work taxonomy has no second workflow to justify it. |
| §8 Machine–Organism spectrum and pace layering | One willing circle can agree directly who may change its routine. A configurable spectrum adds no capability the participants need. |
| §9 Operationalizing philosophy and detecting value drift | The circle can state its own purpose and discuss trade-offs. Inferring cultural drift from work traces introduces a judgment nobody needs to delegate. |
| §11 Plane 3 and its five evolution contracts | The next gathering supplies direct feedback. A conversation with the people who packed the cables can change next month’s plan. |

Ship one sound setup and pack-down handoff for one willing Simpul. Keep a circle-governed event record, a rotating amanah, one editable brief, one agreed reminder, an existing chat or spoken response, and a dated one-page Candlelight copy. At the agreed checkpoint the system prepares the handoff from confirmed facts and prompts the steward. A person accepts, corrects, or leaves the role open. At the cutoff the circle can simplify the event. The backup gets the last confirmed arrangement. Silence never assigns anybody.

Within the remaining sections, defer personal vaults and profiling, cross-collective sync, anonymous signaling and escrow, financial approvals and Silent Holds, and automated role placement. Each introduces a separate custody, safety, or authority obligation. The handoff needs none of them. Keep cash, private reasons for declining, and recordings of the gathering out of the pilot.

Make the AI earn its place. Compare two cycles using a pinned chat message and named backup with two using the assisted handoff. Agree the thresholds with the circle beforehand. A reasonable local continuation rule is at least 25% less total administrative time across steward, backup, and scribe, with no increase in missed handoffs or repeat requests. Count proofreading and reconciliation. Rehearse one outage, one conflicting update, and one verbal correction by a non-app member before the handoff is used. Ask the next stewards privately whether they want it again.

If the pinned message performs as well, keep the pinned message. If a tired volunteer can decline, the backup can find the cables, and nobody has to chase the group after midnight, the pilot has delivered something worth keeping.
