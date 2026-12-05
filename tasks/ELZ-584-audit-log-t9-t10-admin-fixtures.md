# ELZ-584 — state/audit-log: exercise T9 replica-session bypass and T10 role boundaries on hosted PostgreSQL

- Dependencies: ELZ-562, ELZ-583

Closes #1485.

## Contract and scope

Run the existing privileged bypass and application/reader authorization scenarios on the disposable admin
connection that ELZ-562 already supplies. No production privilege escalation or Contract change; the
ordinary migration connection stays non-superuser and the application/reader operations are executed with
their actual restricted effective roles. Hosted runs must exercise these scenarios or fail. Local absence of
the optional admin URL is reported distinctly, preserving the unprivileged T9 table-owner and T14 migration
scenarios even when the admin cases cannot run.

Facts checked on main at 1fe422af:
- `audit_log_postgres_test.exs:468–498` T9 first demonstrates owner-disabled triggers without admin; its
  replica-session check is behind `Harness.superuser?(TestRepo)`, false for the hosted migration role.
- `:522–557` T14 tests fixed definer/owner attributes and migration paths, then T10 is behind
  `Harness.role_capable?(TestRepo)`, also false hosted. `application_role!/1`, `reader_role!/2` and
  `drop_role/1` create/grant/use/drop roles via TestRepo. Their old fixture assumes the application role has
  no audit-schema USAGE at all, whereas current Needs (and `Harness.grant_app!/3`) require USAGE and EXECUTE
  on elzoo_capture_on() only; make the role boundary test current, not privileged or weaker. The fixed
  forbidden-schema probe name also needs isolated cleanup if the assertion unexpectedly succeeds.
- `test/support/audit_log_test_helper.exs:116–172` already starts AdminRepo only when requested,
  checks direct URLs and same actual database endpoint, requires superuser, fails on absent hosted
  config or invalid supplied config, and returns :not_exercised only for local absence.
  `setup_admin_fixture/1` installs with admin-backed cleanup and grants the normal app; the six ELZ-562
  cases use this path. The setup cannot be bypassed by leaving these two tests untagged.

## Change

1. Split T9's privileged session case and T10's role boundary from the ordinary T9/T14 tests so local
   unprivileged coverage stays unconditional. Use the existing admin fixture/target guard, with case-specific
   READY and NOT EXERCISED markers, fresh schema and role names and admin teardown. No duplicated admin URL
   parsing or workflow change. Missing admin on hosted, invalid supplied URL or insufficient privilege fails
   before the tests claim success. Preserve the six ELZ-562 controls and their existing behavior.
2. T9: use a baseline bound append and capture check with the ordinary fixture's Store/grants. On one
   checked-out AdminRepo connection set the replica session option, use a Store explicitly built on that
   same Repo/connection to perform the unbound append, and restore the option in an after block. Assert
   the append commits, record/head advances, audit transaction/change collection is unchanged, and the
   normal capture/bound path works again. Assert the effective admin role and session setting at the
   test boundary; no missing-trigger setup used to fake the privileged bypass. Preserve the separate
   trigger-disable/enable test and verify/3 assertions.
3. T10: create the uniquely named restricted NOLOGIN app and reader roles and grant using AdminRepo;
   execute application and reader assertions on connections actually running as each role (e.g. a
   checkout of AdminRepo with SET ROLE and matching Repo-bound Stores; reset in after). Check effective
   current_user and the absence of superuser, CREATEROLE, CREATEDB, BYPASSRLS, schema CREATE and ownership/
   privileged membership. Give the app precisely the production Store grants and audit-schema USAGE and
   EXECUTE on elzoo_capture_on(), no audit DML/SELECT/other executable function or table-owner privilege;
   the reader has USAGE and SELECT on transactions/changes only. Keep ordinary fixture ownership and verify
   as the app (catalog and probe where applicable). Retain all original assertions: captured bound append
   with expected attribution, unbound refused without record/audit side effects; direct insert/update/
   delete/truncate/configuration/trigger-disable/schema-create rejected with the expected privilege result;
   app read and retention query refused, reader read and retention query return the real row(s), reader
   write refused. Check grants actually match the contemporary Needs, not the stale no-USAGE premise.
   Do not run an assertion on a superuser or use a Store connected as TestRepo while SET ROLE on AdminRepo.
4. Cleanup and isolation: use ELZ-562's existing guard and admin-backed schema cleanup; guarantee all
   roles/schema probes and granted memberships/privileges cleaned on success and assertion failure,
   before stopping AdminRepo, and restore session/role settings even on errors. Check restoration on the
   same still-open connection after the tested operation or injected failure, before releasing the checkout
   or stopping AdminRepo (verify backend identity as well as restored settings); a new connection or pool
   teardown is not restoration evidence. Do not change capabilities of the shared migration/app roles or
   leave grants on shared schemas. Check cleanup via admin and fail
   visibly on failure, not by ignoring DROP errors.
5. Update every evidence occurrence in README and manifest (test grounding, assumption and the limits
   field including the replica-session bypass clause near line 26): replace the now-stale conditional
   T9/T10 migration-role statements with the actual exercised scenarios and local absent-admin opt-out.
   Preserve ELZ-583's ownership evidence, the semantic privileged bypass and untested audit-owner edits
   limitations, all other assumptions, and the distinction between finite test evidence and proof.
   No new Piece file or dependency. Refresh final manifest SHA and generated index files per AGENTS.md section 3.

Paths: `pieces/state/audit-log/test/elzoo/audit_log_postgres_test.exs`,
`pieces/state/audit-log/test/support/audit_log_test_helper.exs`,
`pieces/state/audit-log/README.md`, `pieces/state/audit-log/piece.json`,
`docs/plans/release-plan.json` (own row), `registry/catalogue.json` (own row if needed), generated
`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`.

## Acceptance

1. On the pinned disposable PostgreSQL 19 service, with the ordinary migration role not a superuser and not CREATEROLE,
   and the admin variable valid, exercise T9 and T10 and all unchanged T14 and ELZ-562 tests. Require named
   success evidence of both privileged subcases, not simply a green suite. The recorded audit changes and
   Store records show the bypass/no-bypass distinction and authorization expected outcomes. Preserve the
   actual privilege-denial, reader, attribution and no-side-effect assertions in addition to catalog/grant
   assertions. Verify cleanup after success and an injected failure after role creation and after session/role
   switch. In the latter controls compare the original settings with those on the same still-open checked-out
   connection after the failure, before releasing it or stopping AdminRepo; confirm the backend is unchanged.
2. With the admin variable absent and local mode, T9 replica-session and T10 print their distinct NOT EXERCISED
   markers and ordinary T9/T14 still execute. With the same missing variable in hosted mode, each new case
   separately fails with the explicit admin-required diagnostic before privileged DDL, with the ordinary
   migration role and other fixture configuration still valid. Bad/mismatched or non-superuser admin config
   fails in either mode. No weakening of the endpoint match, host guard or
   non-admin fixtures; no private connection details in evidence.
3. Negative controls, temporary then reverted: bypass the hosted missing-admin guard or omit the new test's
   admin fixture tag and show the regression demanding the specific hosted-required guard refusal fails
   (keep the ordinary migration role valid; an unrelated setup failure is not the control); run replica
   append through the wrong Repo or omit SET session_replication_role and show the bypass assertion fails; execute a role
   assertion without SET ROLE or grant a forbidden privilege and show the effective-role/denial check fails;
   omit replica-session reset and SET ROLE reset separately and show the corresponding restoration controls
   fail on the same still-open connection after the injected failure, before checkout/pool teardown;
   omit role/schema teardown and show the cleanup regression fails. Keep independent safety cleanup that
   restores the test connection and drops the fixtures even for a negative control.
   Record each named behavior, not merely a failed setup.
4. Run `mix test pieces/state/audit-log/test`, the Piece gate and diff/roadmap/claims checks per AGENTS.md.
   Exact-head hosted check-piece must actually execute both new admin cases with the intended role conditions;
   no NOT EXERCISED for either. Independent review compares asserted grants, Repo checkout binding,
   restoration and teardown. Compare every occurrence of T9/T10 evidence in the manifest (including limits
   near line 26, test and assumption grounding) and README with executed assertions: no stale migration-role
   condition remains; local absent-admin opt-out, privileged bypass, untested audit-owner edits and remaining
   semantic limits are still explicit. Verify final manifest digest and generated files. No runtime Contract
   or implementation change.

## Limits

The bypass is an explicit limit, not a promise of detection or resistance to a superuser. Tests exercise
the current database's finite cases, not protection against changes after verification. A local run without
admin credentials does not exercise these two privileged subcases.
