# ELZ-599 — CI: enforce the hosted-only workflow policy on parsed structure

- Dependencies: ELZ-495, ELZ-543, ELZ-598

Closes #76.

## Outcome and scope

The coordinator has approved pursuing the structural guard; #76's old
self-hosted-only scope is obsolete after ELZ-069. The current
`scripts/check-ci-runners.py` checks reviewed line shapes, job headers and
exact step text. ELZ-495 (#1444, merge 76ea2d6c, full PR Check 47426066661)
strengthened fork required-check failure and merge settings; ELZ-543
changed the root job topology. The guard still checks line shapes.
Replace its structural checks with checks of parsed workflow structure,
maintaining or strengthening every current fail-closed requirement.
Motivation is maintainability and coverage of current policy, not a
claim of a demonstrated current breach.

ELZ-598 is the separate, pinned Python YAML parser prerequisite. The
coordinator publishes and merges that task first, then publishes this
task with its final dependency record; do not implement the old
ELZ-044 or add a new parser or pin here. Remove the obsolete task label
from #76 at publication. Close #76 only after this implementation
merges and its acceptance evidence is recorded.

Paths: `scripts/check-ci-runners.py`, `scripts/test-ci-runners.py`,
`docs/development/10-symbolic-ci.md` (current guard policy and limits
only), ordinary publication files and generated plan views. No edits
to workflows, runner labels, runner identity, queue, required-check
settings, pins, parser source, or Piece Contracts. CI change, full
hosted check. Coordinator schedules the shared CI guide path serially
with ELZ-600.

## Required behavior

1. Inventory every enforced rule and corresponding existing test of
   both workflows at the implementation base. Record the mapping in
   the pull request: old check / retained parsed check / executable
   test. Preserve all enforced policies, including exact allowed
   workflow files, event/trigger/concurrency rules, required jobs
   and their order where meaningful, dependencies, matrices, runner
   label and identity assertions, no self-hosted or reusable workflow
   jobs, permissions, fork refusal, action pins, exact script text and
   step order/conditions, environment/defaults/shell, service images
   and configuration, checkout/token/cache rules, runtime setup and
   verification, comparison ranges, evidence/marker and required-check
   aggregation. This list is not permission to discard other existing
   checks. Preserve relevant CLI failure diagnostics and nonzero status.
2. Use the pinned offline parser from ELZ-598 in safe pure-Python mode.
   Parse each allowed workflow once as a single document with explicit
   YAML semantics appropriate to the supported GitHub Actions subset.
   Reject missing, ambiguous, malformed, unexpected or unsupported
   structure with a nonzero policy failure, including unexpected
   keys or types, duplicate keys, alias/merge/tag/directive constructs
   outside the reviewed subset, and unrecognized documents or jobs.
   Bound input and parsing resources; do not evaluate expressions,
   execute scripts or instantiate arbitrary tagged objects. Fail closed
   if the parser is missing or fails. No alternate parser or fallback
   to an unvalidated line shape. Keep intentional lexical restrictions
   not safely distinguished by the parser (document reasons); do not
   write a general YAML parser.
3. Compare policy-relevant parsed mapping keys, sequences and typed
   scalar values, not substrings that happen to appear in text. Enforce
   exact semantic values for security-relevant run scripts, expressions
   and action SHAs; no normalization of script content or relaxation
   of trusted step conditions. Only formatting changes that demonstrably
   preserve the supported parsed structure and current policy may pass.
   A legitimate workflow edit that changes policy still requires its
   own explicit review and guard update. Document the supported subset,
   mapping of policy to checks and retained lexical constraints.
4. Preserve all existing tests in `scripts/test-ci-runners.py` except
   explicitly coordinator-approved harmless-format false positives.
   In addition, the coordinator approves exactly one strengthened
   positive-fixture expectation: `test_run_script_text_and_comments_allowed`
   currently appends commands to a security-relevant identity gate's
   literal run script. Refuse that changed script and retain a positive
   test for unchanged scripts with harmless YAML comments or supported
   formatting. Test-only loader/path adjustments may copy the exact
   ELZ-598 helper and pin alongside a disposable CLI fixture (including
   the OTP pin fixture); never bypass the verified import or rely on
   an ambient parser. For existing refusal fixtures, diagnostic assertions
   may name the relevant earlier structural/parser refusal instead of a
   later line-shape check, while preserving the refusal and policy
   coverage; do not replace specific assertions with mere nonzero status.
   Record each changed expectation and its reason and the equivalent
   policy regression coverage. Keep tests of the actual CLI on fixture
   workflow files, not a test of the parser alone. Retain the ELZ-598
   pin/import tests unchanged.

## Acceptance and evidence

- Both current unmodified workflows pass. Exercise both through the
  actual guard CLI using isolated fixture copies; add equivalent
  benign-format cases (comments, harmless indentation/formatting,
  supported quoting of scalar values) that preserve the complete
  supported parsed policy. List any intentionally refused equivalent
  forms and why.
- For every policy family in item 1, executable tests demonstrate
  that a fixture with a required policy value changed, or a required
  field or step absent, is refused. Include both workflows where the
  policy applies. Specifically exercise identity, required checks,
  permissions, fork refusal, triggers, action pins, exact script
  content, step and job dependencies, comparison ranges and
  aggregation. Execute explicit refusal tests for missing parser,
  malformed/unsupported documents and wrongly typed or unexpected
  fields. Assert exit status and relevant policy diagnostic. Reuse
  existing regression fixtures; do not discard tests simply because
  they were written for the previous guard.
- Negative controls (temporary edits, never committed): disable an
  implemented structural policy check for a required job/runner value,
  one for a pinned action or step value, and one for required-check
  aggregation; execute the corresponding fixture test and record its
  failure. Temporarily remove the malformed-input refusal, run the
  corresponding test and record failure. Restore all edits.
- Run `python3 scripts/check-ci-runners.py` and
  `python3 scripts/test-ci-runners.py`; roadmap/claims and diff checks.
  Local broad Mix gate optional under current AGENTS.md section 5.
  Full exact-head hosted Check with the actual structural guard and
  its tests passing, Gleam check, independent review and applicable
  automated review gate; coordinator merge path.

Limits: conservative checks of the supported workflow structure and
named executable scenarios, not an exhaustive GitHub Actions emulator,
GitHub-side settings check or proof of runner host state. The current
public-repository hosted-only policy remains unchanged.
