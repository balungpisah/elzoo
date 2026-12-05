# ELZ-583 — state/audit-log: record the six exercised isolated ownership boundaries

- Dependencies: ELZ-562

Closes #1480.

## Contract and scope

No runtime Contract or implementation change. Replace stale grounding of the ready ID `state/audit-log` with
the finite test evidence that ELZ-562 added. Keep the assumptions and remaining untested privileged paths
explicit. The documentation and published manifest digest must agree with the actual tests, not promise a proof.

Facts checked on main at 1fe422af:
- `pieces/state/audit-log/piece.json`, assumption grounding near line 84, says no repository check exercises
  a third audit owner or a superuser audit owner. Its large PostgreSQL test claim near line 51 stops at ELZ-550.
  Its limits field near line 26 says the replica bypass is only demonstrated if the test role is superuser
  and no repository check uses such a role; the latter is obsolete after ELZ-562's guarded admin Repo.
- In `test/elzoo/audit_log_postgres_test.exs` the ELZ-562 describe block (lines 1733–1805) supplies six distinct
  cases, each with a new disposable fixture using `Harness.start_admin!/1`: dedicated owner accepted in both
  catalog-only and probe modes; coherent superuser owner refused; one object handed to a third non-superuser
  refused; direct and transitive membership in the audit owner refused; membership in the Store-table owner
  refused even without TRIGGER/TRUNCATE. Each refusal compares an otherwise acceptable baseline with the changed
  catalog and asserts both modes. Role membership is exercised without SET/USAGE.
- The helper refuses a missing admin URL in GitHub Actions and a supplied bad/mismatched endpoint or non-superuser
  before privileged setup; a local run with no variable prints NOT EXERCISED. The hosted workflow supplies the
  variable to every PostgreSQL job (ELZ-562). This does not mean the older T9 replica-session and T10 app/reader
  subcases run there: they still depend on ordinary migration credentials and are the subject of #1485.
- README Evidence and operations does not name these six cases. Its Privileged bypass paragraph still describes
  T9/T10's narrower grounding, but wrongly implies no repository check uses an admin role. Correct that
  blanket statement to refer specifically to the ordinary migration role in those two tests; do not claim
  those subcases are exercised by the new ownership fixtures.

## Change

Update the test grounding in `piece.json` and the matching README evidence to name the six cases, both verification
modes, positive baselines, membership-without-privilege controls and the admin fixture's local opt-out/hosted
fail-closed condition. Remove only the superseded third-owner and superuser-owner assertion from the assumption
grounding. Correct the stale evidence wording in the manifest limits field as well as README Privileged bypass:
specify that the remaining T9 replica-session and T10 application/reader cases still depend on ordinary migration
credentials and are not exercised on hosted runs through that role; do not claim no repository check uses an
admin role. Keep T9/T10's current conditional evidence, the disclosure of privileged bypass, the distinct unexercised
audit-owner edits and all semantic limits, requirements and other assumptions unchanged. The owner and
membership tests demonstrate refusal at the instant of verification; they do not imply protection against
a privileged database actor after verification.

Paths: `pieces/state/audit-log/piece.json`, `pieces/state/audit-log/README.md`,
`docs/plans/release-plan.json` (own row only: manifest digest, `ready-contract` disposition and unchanged Contract note),
`registry/catalogue.json` (own row if necessary), generated `LEDGER.md`, `docs/plans/views.md` and
`docs/plans/dependencies.mmd`. No test or production source changes.

## Acceptance

1. Both manifest and README enumerate the actual six named scenarios without upgrading test evidence into proof.
   Compare them to the current test bodies and ELZ-562 PR #1479 evidence. Neither claims T9/T10 were exercised
   on hosted migration credentials. The local absent-admin exception is explicit; supplied invalid admin config
   and hosted missing config remain failures.
2. Compare the manifest's test and assumption grounding, limits evidence wording and README against the actual
   tests: none retain the obsolete blanket denial of admin-role coverage or claim the T9/T10 subcases are hosted
   evidence. The Piece ID, sources, dependencies, Contract, requirements, semantic limits and operations remain
   unchanged; only factual evidence wording changes in the limits field. Retain privileged bypass and untested
   audit-owner edits. No runtime or test source changes. The own release-plan digest equals SHA-256 of the final
   manifest bytes, the note remains the Contract and the ready row remains ready. Regenerate using `mix elzoo.ledger`,
   `python3 scripts/check-roadmap.py --write`; check `python3 scripts/check-roadmap.py`,
   `python3 scripts/check-claims.py` and `git diff --check`.
3. Run the Piece gate per AGENTS.md section 5 and independent review, including comparison of the revised claims
   against actual calls and their assertions. Require exact-head hosted evidence of the listed six cases.
   Record any local absent-admin NOT EXERCISED separately, not as a passing ownership assertion.
