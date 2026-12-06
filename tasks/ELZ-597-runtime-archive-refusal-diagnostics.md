# ELZ-597 — CI: diagnose runtime-library fallback refusals without widening archive trust

- Dependencies: ELZ-435

## Outcome and scope

Issue #890 records run 45343633671 attempt 1, check-aggregate job
138273287514: apt could not locate libsctp1 and the official-archive
fallback refused with "no recognized official URI". Attempt 2 was
green. The actual rejected source form was not recorded. ELZ-435 (#1058,
merge 5f458f79, full PR Check 45972023534) isolates third-party sources
during fallback, but does not change admission of an unrecognized
official URI. The current script still refuses such a source, and its
unsupported-source fixtures require that refusal.

The coordinator has admitted proactive diagnostics now: no recurrence
is required. This task completes when the diagnostic boundary and named
scenarios pass, even if the outage never recurs. Publish a fresh task;
close only that task issue on its own acceptance. Keep #890 open pending
evidence of the underlying incident. No claim that the outage is repaired.

Paths: `scripts/ci-install-runtime.py`,
`scripts/test-ci-install-runtime.py`. CI change, full hosted gate. No
dependency, configuration, pin, runner label, workflow, guide or package
change.

## Required behavior

- Keep the primary update/install and one official fallback attempt,
  exact package list, signed archive validation, isolated temporary source
  list and strict fresh metadata refresh unchanged. Keep every current
  refusal, exact apt command sequence and no-mutation guarantee.
- At the fallback source-inspection failure boundary, emit bounded
  structured facts for every refusal during canonical source reading,
  parsing, mirror reading/parsing, official URI recognition or stanza
  validation, not just the final "no recognized official URI" error.
  Distinguish canonical source missing/unreadable/malformed, mirror file
  missing/unreadable/malformed, missing URI field, empty URI field,
  empty or unrecognized mirror entries, unknown URI form/host class,
  recognized direct and designated mirror-file URI categories, and
  other rejected stanza shape. A category describes observed input, not
  a determination that an unrecognized source is official. Keep stable
  original failure categories (including "no recognized official URI");
  do not convert an existing refusal to admission.
- Derive facts only from already-inspected canonical source and designated
  mirror input and safe exception types, without rereading arbitrary
  files or discovering alternate sources. Distinguish missing file from
  empty entries and parse failure. Report bounded counts, fixed categories
  and approved public official host names only. Unknown host names, URI
  credentials, query/fragment, paths, raw fields and other apt files are
  never echoed. Missing/unreadable files are reported by fixed role, not
  actual path. Raw inspection exceptions do not cross the public CLI
  output boundary.
- Bound the script's combined own failure/diagnostic stdout and stderr
  after the primary apt attempt to at most 4 KiB of UTF-8, independent of
  input size or number of fields, including diagnostics when truncated.
  A diagnostic construction failure still emits a bounded stable original
  refusal category and a fixed diagnostic-unavailable indicator, and
  exits nonzero. It cannot suppress the original refusal, expose raw
  exception text or trigger an apt call. This bound is on the script's
  messages; ordinary apt subprocess output remains unchanged.
- On primary or supported fallback success, no new failure diagnostic.
  On any inspection refusal, fail nonzero without an additional apt
  call, guessing a source, consulting external services or changing any
  file. No timeout/retry change: the recorded provisioning hang in #890
  does not identify a justified new value. Any future accepted official
  form or timeout repair is a distinct task grounded in observed evidence.

## Acceptance and evidence

- Run the existing stubbed apt suite unchanged except for necessary
  adaptation to the sanitized failure boundary; preserve its exact argv,
  source confinement and byte-integrity assertions. Add fixtures for
  canonical source missing, unreadable, malformed; designated mirror file
  missing, unreadable, malformed; missing and empty URI field, empty and
  unrecognized mirror entries, unknown direct URI, and rejected stanza
  shape. Include supported direct/mirror and primary-success cases,
  large malformed values and synthetic secret-like host/userinfo/query/
  fragment/path/field text in the rejected source and errors.
- Exercise the public CLI entry point through a stubbed apt environment
  and testable canonical/mirror paths (no real apt or /etc changes).
  Capture stdout and stderr and exit status. For every named refusal,
  positively assert the stable category and observed bounded diagnostic,
  nonzero status, combined output byte bound, absence of all synthetic
  sensitive text and raw exception details, exact argv and unchanged
  source bytes; no calls after source inspection refuses. For successes,
  assert exit zero, unchanged apt commands and no failure diagnostic.
  Inject failure of diagnostic construction at the CLI boundary and
  assert the original recognizable refusal, fixed unavailable category,
  bounded sanitized combined output and no additional apt call.
- Negative controls (temporary edits, never committed): remove diagnostic
  emission, remove redaction at the CLI failure boundary, allow an extra
  apt call after refusal, or suppress original refusal on diagnostic
  failure. Each corresponding new test must fail; restore before the
  final check.
- Run task-specific `python3 scripts/test-ci-install-runtime.py` and
  relevant guard checks (`python3 scripts/check-ci-runners.py`,
  `python3 scripts/test-ci-runners.py`), roadmap/claims and diff checks.
  Local broad Mix gate optional under current AGENTS.md section 5.
  Full exact-head hosted check, independent review and applicable
  automated review gate.

Limits: deterministic stubbed scenarios and hosted normal provisioning
are evidence, not a reproduction of the original runner configuration
or a repair of the original incident.
