# ELZ-446 — repair test/checked_command_copy_support_test.exs PostgreSQL test count after ELZ-439

- Dependencies: ELZ-439

## Outcome and scope

Coordinator-owned forward repair of red `main` push run `46265610164`
(classified `defect` on issue #98, under the wave-1 advance approval in
`docs/development/13-coordinator.md`).

`ELZ-439` (PR #1094) added one PostgreSQL-tagged helper integration test to
`pieces/assembly/checked-command/test/elzoo/checked_command_test.exs` and
updated `pieces/assembly/checked-command/README.md` from 37 to 38 PostgreSQL
cases. The root harness test `test/checked_command_copy_support_test.exs`
(lines 45 and 118) still hardcodes `length(postgres_tests) == 37` and
`POSTGRES_CASES=37 ENABLED=true`, causing `check-root` on `main` to fail.

Repair forward in one coordinator-owned PR (`AGENTS.md` §1, no output Piece ID
and no Piece Contract change):

- Update `test/checked_command_copy_support_test.exs` to expect 38 enabled
  PostgreSQL cases (matching `pieces/assembly/checked-command/test/elzoo/checked_command_test.exs`
  and `pieces/assembly/checked-command/README.md`).
- Keep both load-order assertions (`:support_first`, `:checked_test_first`),
  the real shared SQL helper check, and the missing-support fail-closed test
  unchanged.

Paths: `test/checked_command_copy_support_test.exs`,
`tasks/ELZ-446-checked-command-copy-support-count.md`, `docs/plans/release-plan.json`,
and generated plan views (`docs/plans/views.md`, `docs/plans/dependencies.mmd`).
New external dependencies: none.

## Acceptance

- `mix test test/checked_command_copy_support_test.exs` passes (both tests,
  reporting `POSTGRES_CASES=38 ENABLED=true` in both load orders).
- Negative control (recorded and reverted): restore `37` in
  `test/checked_command_copy_support_test.exs`; the test fails with
  `copied SQL support was replaced or PostgreSQL cases were disabled`.
- `python3 scripts/check-roadmap.py`, `python3 scripts/test-ci-change-class.py`,
  and `git diff --check` exit 0.
- Exact-head full hosted check (`check-hosted` with `check-root`,
  `check-root-b`, `check-aggregate`, `check-consumers-db`, `check-consumers`)
  is green, with one independent review and automated review before the merge
  queue.
