# ELZ-602 — repair CheckedCommand copy-support guard against stale PostgreSQL case counts

- Dependencies: ELZ-594

## Outcome and scope

Forward repair of red main push run 47608510613 after ELZ-594 (PR #1544).
ELZ-594 added a valid PostgreSQL-tagged test (39 cases instead of 38);
the root copy-support guard still requires exactly 38, including in its
child VM. The selected Piece gate does not run that root test. ELZ-446
repaired the same count drift after ELZ-439.

Keep the copy-support guard's two load orders, real SQL helper checks and
missing-support fail-closed test. Keep a minimum of 39 enabled PostgreSQL
cases, and require the exact registered PostgreSQL case names from the
current source suite in each copied load order, not a second fixed
equality count. Obtain the reference from the actual source test and SQL
helper loaded in an independent child VM without running ExUnit cases or
connecting to a database. Additions to the suite must not require changing
the root guard; lost or disabled copied cases must still fail. Correct
the Piece README's evidence counts to 89 tests, 39 PostgreSQL cases.
No Piece Contract, source behavior, test scenarios, manifest, dependency
or pin change.

Paths: `test/checked_command_copy_support_test.exs`,
`pieces/assembly/checked-command/README.md`, this task file,
`docs/plans/release-plan.json` and generated plan views.

## Acceptance

- Reproduce the red root test on main and show the same root test passes
  at the first parent of the ELZ-594 merge.
- Both root copy-support tests pass after the repair; both copied load
  orders register the same enabled PostgreSQL cases as the original source.
- Temporary controls, recorded and reverted: an additional enabled source
  PostgreSQL case copied normally passes; removing a PostgreSQL tag only
  from the exported test or marking an exported PostgreSQL case skipped
  fails the guard. The missing-helper fail-closed test remains unchanged
  in behavior.
- Roadmap, classifier guard and diff checks pass. Exact-head full hosted
  check and independent review before the merge queue.
