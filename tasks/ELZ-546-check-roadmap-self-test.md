# ELZ-546 — roadmap check: every self-test control trips its own rule, and the plan job runs the self-test

- Dependencies: ELZ-543

Closes #1323.

## Outcome and scope

A change of shared paths: the roadmap check, the workflow's plan job, the workflow guard and the CI guide. It is a
CI and workflow change, so it is never docs-only (`AGENTS.md` section 1). No Piece, index row or Piece Contract
changes.

**Why it depends on ELZ-543.** This task changes `.github/workflows/symbolic-check.yml`, `scripts/check-ci-runners.py`
and `scripts/test-ci-runners.py`. Four open tasks change the same three files, and ELZ-463 changes `docs/development/10-symbolic-ci.md`, a path of this task too. Their own Dependencies lines already order all five in one chain: ELZ-542, then ELZ-463, then ELZ-544, then ELZ-495, then ELZ-543. The disjoint-paths rule of the
coordinator guide does not let this task run beside any of them. A place inside the chain (for example right after
ELZ-544) would need an amendment of ELZ-495's Dependencies line, and would delay ELZ-495 and ELZ-543, which repair
the hosted lane. At the end of the chain it delays none of them. The defect is low severity: the rule that the broken
control should exercise still holds on `main`, and nothing that merges meanwhile depends on this task. No open
published task changes `scripts/check-roadmap.py`.

Facts checked on `main` at `435c7e94`. Confirm each when you start, after ELZ-543 has merged. If one differs in
substance, stop and ask.

- `python3 scripts/check-roadmap.py --self-test` exits 1 on `main`:
  `ROADMAP CHECK FAILED: negative control accepted: rewritten baseline status` (#1323).
- The self-test (`scripts/check-roadmap.py:220-240`) applies nine in-memory mutations to the plan and requires
  only that `check()` raises `ValueError`. It does not check which rule raised it.
- Each control on `main`, with the message that `check()` gives for it (measured by applying each mutation to the
  plan of `435c7e94` and calling `check()`):

  | Control | Mutation | Message on `main` | Its own rule? |
  | --- | --- | --- | --- |
  | duplicate primary output | `jobs[0]` gains output `core/operator` (owned by ELZ-002) | `duplicate primary job output core/operator` (`:77`) | yes |
  | duplicate entry | a copy of `entries[0]` is appended | `duplicate catalogue mapping` (`:23`) | yes |
  | dangling owner | `entries[0].job` = `NO-JOB` | `incomplete mapping runtime/bounded-call` (`:94`) | yes |
  | cycle | `jobs[0]` depends on itself | `dependency cycle at ELZ-001` (`:58`) | yes |
  | later-release prerequisite | `jobs[0]` (ELZ-001, V1) depends on RC-33 (V3) | `ELZ-001: prerequisite in later release` (`:66`) | yes, but only because `jobs[0]` is in an earlier release than RC-33 |
  | candidate counted as baseline | a row `{id: <first candidate>}` is appended to `entries` | `current catalogue IDs differ from roadmap; reconcile additions explicitly` (`:41`) | **no**: the rule it names, `candidate gaps must remain separate` (`:50`), is never reached, because the catalogue check at `:41` refuses first |
  | rewritten baseline status | `entries[0].baseline_status` = `ready` | none: **accepted** | **no**: `entries[0]` is `runtime/bounded-call`, a row that is not in the baseline, and the rule at `:43-49` reads only the 97 baseline rows |
  | published dependency drift | ELZ-026 (by ID) gains dependency ELZ-004 | `ELZ-026: published dependencies drift` (`:89`) | yes |
  | invalid product | `jobs[0]` gains product aim `P99` | `ELZ-001: invalid product mapping` (`:82`) | yes |

- The "rewritten baseline status" control became a no-op at `dd8d0eac` (2026-11-23, pull request #826): from then
  on `entries[0]` is a row that is not in the baseline. At `dd8d0eac^`, `--self-test` exits 0.
- `check()` reads `registry/catalogue.json` itself (`:38`), so a mutation of the in-memory plan cannot add a row to
  the catalogue. That is why the candidate control cannot reach `:50`.
- `.github/workflows/symbolic-check.yml`: the plan job runs `python3 scripts/check-roadmap.py` (step "Check the
  roadmap views", and inside the docs-only check), never `--self-test`. No script, workflow or document runs it.

## The change

1. **Each control names the rule that it must trip.** Each entry of the mutation table carries the fixed text of its own rule's message (the part without a row ID), and no two `require` calls in `check()` share that text. The self-test requires `check()` to raise `ValueError` whose message contains that text, and fails on any other outcome, naming the control and what happened: `negative control accepted: <name>` for no error; `negative control tripped another rule: <name>: <message>` for another `ValueError`; `negative control broken: <name>: <exception type>: <message>` for any other exception, including a selector that finds no row (`StopIteration`) and a `KeyError`.
2. **The baseline-status control selects by membership.** It selects the first `entries` row whose `id` is in the
   baseline catalogue (`registry/catalogue.json` at `d['baseline']`, as `check()` reads it), and sets a
   `baseline_status` that differs from that row's own value. The rule it must trip is
   `original baseline status changed` (`:49`).
3. **The candidate control reaches its own rule.** `check()` takes the current catalogue rows as an optional keyword-only argument (`*, catalogue=None`). When it is `None`, `check()` reads `registry/catalogue.json` as today, so every existing caller is unchanged. Only the self-test passes it. The
   control adds the first candidate's ID to both the plan's `entries` and that catalogue argument, so that the check
   at `:41` passes and `candidate gaps must remain separate` (`:50`) raises.
4. **No control depends on a position that can drift.**
   - The later-release control selects a job whose release is earlier than RC-33's, by that property.
   - A control that keeps `jobs[0]` or `entries[0]` (duplicate output, duplicate entry, dangling owner, cycle,
     invalid product) is correct for any row, because its rule reads every row. Say so in one comment next to the
     table.
   - The published-drift control keeps ELZ-026, selected by ID.
5. **The plan job runs the self-test.** Add a step to the plan job of `.github/workflows/symbolic-check.yml`, next
   to the other guard tests (`test-*.py`), with no `if:`:
   `      - run: python3 scripts/check-roadmap.py --self-test`.
   - `scripts/check-ci-runners.py` pins it in the plan job, as it pins `test-ci-change-class.py`.
   - `scripts/test-ci-runners.py` refuses its removal, an appended `|| true`, a `continue-on-error: true`, an added `if:`, and a replacement without `--self-test`.
6. **The CI guide.** `docs/development/10-symbolic-ci.md` names the new plan-job step and what it checks, where
   the guide lists the plan job's guard steps, and that a publication which makes a control unconstructible repairs the control in the same pull request, under the full check.

Paths: `scripts/check-roadmap.py`, `.github/workflows/symbolic-check.yml`, `scripts/check-ci-runners.py`,
`scripts/test-ci-runners.py`, `docs/development/10-symbolic-ci.md`. New external dependencies: none.

## Acceptance

1. `python3 scripts/check-roadmap.py --self-test` exits 0 on the head and prints the number of controls. Each of the
   nine controls raises its own rule's message, as item 1 requires. Record the output.
2. `python3 scripts/check-roadmap.py` (without flags) and `python3 scripts/check-roadmap.py --live` behave as before
   on the head: the same output as on the base. `grep -n "catalogue=" scripts/check-roadmap.py` shows the parameter and the self-test's one call, and no other call.
3. Negative control, the rule. A temporary edit removes the `require` of the baseline-status rule (`:49`).
   `--self-test` then exits 1 with `negative control accepted: rewritten baseline status`. Record it and revert.
4. Negative control, a control that trips another rule. A temporary edit restores the candidate control of `main`
   (a row appended to `entries` only). `--self-test` then exits 1 with
   `negative control tripped another rule: candidate counted as baseline: current catalogue IDs differ from roadmap`.
   Record it and revert.
5. Negative control, the CI step. A temporary edit removes the new plan-job step. `python3 scripts/check-ci-runners.py`
   then exits 1 and names the step. Record it and revert.
   - Negative control, a broken selector. A temporary edit makes the later-release control select a job by a property that no job has. `--self-test` then exits 1 with `negative control broken: later-release prerequisite: StopIteration`. Record it and revert.
   - Negative control, the baseline selection. A temporary edit makes the baseline-status control select `entries[0]` again. `--self-test` then exits 1 with `negative control accepted: rewritten baseline status`, the failure of #1323. Record it and revert.
6. `python3 scripts/test-ci-runners.py` passes, with the new guard cases of item 5 of the change.
7. Local gate (shared executable paths, scripts and workflow, `AGENTS.md` section 5):
   - the commands above;
   - `python3 scripts/check-claims.py` and `python3 scripts/check-ci-runners.py`;
   - `mix check --affected origin/main` (one database slot);
   - `git diff --check`.

   Report each command and its exit code. Then the full hosted check on the exact head, in whose plan job the new
   step runs and passes; the review that `AGENTS.md` section 6 requires; and the automated review pass, or its
   authorized replacement, before the merge queue.

## Limits

- The self-test checks that each rule in its table refuses one fixed invalid plan. It is not a proof that a rule
  refuses every invalid plan of its kind.
- Rules that have no control in the table (for example the product, candidate-owner and gate checks at `:103-112`,
  or the dependency-acceptance check at `:113-116`) stay without one. Adding them is a later task if wanted.
