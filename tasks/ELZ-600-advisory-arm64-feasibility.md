# ELZ-600 — CI: assess a GitHub-hosted advisory ARM64 lane without changing required checks

- Dependencies: ELZ-495

## Admission

The coordinator has admitted the documentation-only feasibility study of
a GitHub-hosted ARM64 alternative to #70 (ELZ-041). It is ready on its
listed dependencies, with no further decision needed to study it. The
original self-hosted runner is forbidden by AGENTS.md section 3. No
self-hosted registration, token, hardware provisioning, paid allocation,
change of runs-on, or workflow configuration is authorized. Any future
implementation needs an explicit owner-approved policy change and separate
task. Close this new study on its own acceptance; leave #70 open for the
future decision or explicit coordinator closure.

## Outcome and scope

ELZ-041's isolated historical pilot established native ARM64 feasibility
on a then-current snapshot, not present hosted support or merge evidence.
ELZ-069 (#129, merge a557b04d, Check 42543411222 and Gleam 42543411219)
removed the self-hosted lane. Current workflows and guard pin GitHub's
Ubuntu x64 hosted jobs. Assess whether an optional, GitHub-hosted,
native ARM64 check would provide useful developer feedback without
adding a gating dependency or weakening the current public-repository
trust boundary.

Paths: `docs/development/10-symbolic-ci.md` (bounded feasibility note
only), task publication and generated plan views. Documents-only.
No workflow, runner, guard, queue, pins, account settings or Piece changes.
Coordinator schedules this bounded CI guide edit serially with ELZ-599;
finish the study before releasing ELZ-599, or publish/claim it after
ELZ-599 merges. No parallel edits of that shared path.

## Acceptance

- Produce a linked applicability table (supported, unsupported, or
  unknown; exact pin, platform and source for each conclusion) covering
  current official GitHub-hosted runner availability and quota for public
  repositories, OTP/Elixir and the setup-beam action pin, Cure and its
  native dependencies, Gleam/Node tooling, pinned service image digests
  and ARM64 platform manifests, and cache keys/separation. Inspect the
  current MinIO bootstrap: the pinned linux-amd64 asset and digest are a
  hard architecture constraint, not portable ARM64 evidence. Identify
  every prerequisite pin or helper change this would require, but do not
  implement it. Check exact current pins, not historical pilot counts.
  Cite official sources; mark missing evidence unknown. Do not run an
  ARM64 or paid/private pilot; the normal hosted docs-only check for
  this study remains required.
- Describe expected cost/quota and owner approval needed, a future
  time/resource-bounded measurement plan comparing native ARM64
  feasibility with the current x64 workload, isolation and clean teardown.
  No claim of capacity, correctness or timing without actual runs.
- Define future negative controls as a design matrix and reviewer
  walkthrough only (not executable CI evidence; no real changes):
  an advisory pass cannot replace a required check; an advisory failure
  or cancellation cannot skip x64 evidence; fork trust and exact-head
  queue admission remain unchanged; disabling the advisory lane does not
  change the required checks. Altering the matrix to let advisory success
  satisfy Check is a temporary negative control that independent review
  must reject; restore the text before commit. No live runner, workflow
  or account negative controls.
- Documents-only classification, roadmap/claims and diff checks,
  independent review, green exact-head docs-only hosted check and the
  applicable automated review gate.
- Report a go/no-go recommendation to the owner, with each unresolved
  prerequisite, uncertainty and required decision. No actual lane activation
  follows without separate approval of the policy and applicable resource
  limits.

Limits: feasibility assessment only; no ARM64 substitution for the
existing hosted checks, no registration of personal or self-hosted
hardware and no architecture parity claim.
