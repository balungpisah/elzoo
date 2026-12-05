# ELZ-562 — state/audit-log exercises isolated ownership refusals with a disposable admin connection

- Dependencies: ELZ-569

Closes #1361.

## Contract and scope

Test harness and CI repair. The ready Piece's `verify` Contract is unchanged. At `0a32c72e`, hosted and worker PostgreSQL test logins lack the privileges needed to isolate ELZ-550's owner and membership checks. Some cases skip and others are refused by more than one rule. The dependency serializes changes to the hosted workflow in the shared CI lane.

Paths: `pieces/state/audit-log/test/elzoo/audit_log_postgres_test.exs`, `pieces/state/audit-log/test/support/audit_log_test_helper.exs`, `scripts/worker-services.py`, `scripts/test-worker-services.py`, `.github/workflows/symbolic-check.yml`, `scripts/check-ci-runners.py` and `scripts/test-ci-runners.py`. No runtime code, new dependency, runner change or index edit.

## Harness

- Provide `ELZOO_TEST_ADMIN_DATABASE_URL` for setup and teardown using the existing disposable PostgreSQL service. It must identify the same endpoint and database as `ELZOO_TEST_DATABASE_URL`. Keep the application/verification connection and existing test-role privileges. Validate the match and admin capability before privileged DDL. Start the admin Repo only for these cases.
- Worker services keep the admin URL in their private service environment file with the current mapped port. Cover start/reuse and existing service state created before the variable was present. Keep credentials out of status, failure output and PR evidence.
- Export `ELZOO_TEST_ADMIN_DATABASE_URL` in every GitHub-hosted job that has PostgreSQL and runs Piece or copied-consumer tests: `check-root`, `check-root-b`, every `check-aggregate` shard, `check-consumers-db`, `check-consumers`, and `check-piece`. This includes `check-piece` when it selects only `integration/sql`. Preserve the pinned workflow setup and add a guard control that removes the admin export from each of these jobs in turn and requires the guard to refuse it. Hosted audit cases fail explicitly for missing or unusable admin setup. Local runs without the optional variable emit a distinct `NOT EXERCISED` message. A supplied but invalid URL fails visibly.
- Use unique disposable roles and schemas. Register cleanup as each fixture resource is acquired. Remove memberships and owned objects before dropping roles, including after a failed assertion. The tests use `AppRepo` for verification.

## Scenarios and acceptance

1. A dedicated non-superuser owner with ordinary application grants passes catalog verification and probe mode. In separate fixtures, require the appropriate refusal in both modes for a coherent superuser audit owner, one audit object owned by a third non-superuser, direct and transitive membership in the dedicated audit owner, and membership in the Store-table owner. In the membership fixtures use `INHERIT FALSE, SET FALSE` on the relevant grants. Verify membership exists and the independent ownership or privilege checks cannot account for the refusal. The Store case must lack effective `TRIGGER` and `TRUNCATE`.
2. Negative controls: temporarily remove just the corresponding superuser, same-owner, audit-owner membership, or Store-table membership predicate. The isolated case must expose acceptance in both modes and fail its refusal assertion. Record the named failures and revert each mutation. Also show that missing hosted admin configuration and a mismatched target fail before the fixtures run.
3. Run `python3 scripts/test-worker-services.py`, `python3 scripts/check-ci-runners.py`, `python3 scripts/test-ci-runners.py`, and `mix test pieces/state/audit-log/test` with disposable PostgreSQL and both connections. Record hosted execution of the isolated cases with no skips. Run `mix check --affected origin/main` and `git diff --check`. Require the full exact-head hosted check and section 6 full review of the privilege boundary.
