# ELZ-590 — ELZ-176: investigate the repeated five-second YAML provider finding without loosening the bound

- Dependencies: ELZ-176

Tracks #670; close the reporting issue only if a same-contract repair is
demonstrated and the owner agrees the record is resolved.

## Contract and scope

Non-Piece root test repair/investigation. Owned path:
`test/elz176_yaml_provider_test.exs`. Full/affected local and full hosted
gate. No pin, dependencies, provider API, document content, parser options,
production wrapper, CI workflow, runner label, or skill Piece change.
Preserve all seven ELZ-176 acceptance groups.

Owner decision in #670 (2026-11-21): keep ELZ-176 and bounded_time unchanged;
rerun all jobs once on a failure, a second failure of the same test is real;
leave the issue open and revisit only if it fails again. It did recur
locally on ELZ-338, PR #813 at 114ce3ff0, on 2026-11-22. Acceptance 6
requires both exact nested-map document sizes, 16,384 and 1,048,576 bytes,
to parse inside a Task with a five-second limit. An overrun is a finding,
not a reason to change what is measured.

## Cause and present evidence

At e1dd919b the adoption test is unchanged since d1080140 (ELZ-176).
`Task.yield(task, 5_000) || Task.shutdown(task)` produced nil on hosted
run 44848390853 and again in the local full gate on PR #813. The latter
host was saturated; its hosted run passed. Prior hosted successful 1 MiB
times were 2.17–2.96 seconds. Hosted full run 47569960389, root shard
1/4, recorded 15,365 and 2,539,687 microseconds; the margin is still less
than 2x at some observations. The acceptance measures real wall time of
the pinned yaml_elixir/yamerl parse, not just CPU execution, and independently
requires the fixed Task yield limit. Contention is consistent with the
observation, but a parser hotspot, GC, scheduler delay
or other source of latency was not distinguished. Green runs do not
retire this finding.

## Scenarios and acceptance

1. Collect measurements of the unchanged test in isolated and ordinary
   full-gate conditions, and under a bounded representative load only with
   the coordinator's CPU allocation. Use the pinned toolchain and provider
   versions. Repeat in one ExUnit invocation per condition using
   `--repeat-until-failure`; record the actual count, both sizes,
   wall time, process reductions/GC or CPU/scheduler observations as
   diagnostics only, and any timeouts, without logging document contents
   or private machine details. Compare recent hosted timings. Distinguish
   the duration measured inside the Task for the parse, caller-side elapsed
   around Task creation/yield (including delay before the Task starts),
   and cleanup duration after the yield. Report these separately; the
   inner timer does not establish an end-to-end bound. Report whether the
   measured parse or the fixed Task yield limit was exceeded. No synthetic
   load on a shared runner without permission.
2. Identify a concrete incidental cost if one exists, with before/after
   measurements. Correct only test-harness work demonstrably unrelated
   to the parse inside the existing five-second acceptance; do not warm
   the parser by parsing the same document first, cache results, choose
   easier equal-sized YAML, replace the parse with a faster API, change
   scheduling priority to privilege the test, move work outside the
   measured Task, or change the literal pins. If contention alone explains
   the finding, retain the bound and report the conditions; no invented
   implementation fix. Any dependency, runner policy or owner Contract
   decision requires a separate authorized task. Do not close #670 on
   a diagnostic-only result.
3. Repair the timeout evidence independently of the latency investigation:
   branch on Task.yield(task, 5_000) directly; if nil, shut down the
   Task and fail with the exact size and elapsed wall time. Do not use
   a successful Task.shutdown return as a passing parse after yield
   timed out (the existing || expression permits that ambiguity).
   Assert the measured parse duration is at most 5,000,000 microseconds
   as well as the existing Task limit and map assertions. This restores
   rather than loosens acceptance 6. Diagnostics do not fix the reported
   latency; if that remains unexplained, #670 remains open. Do not treat
   CPU time or reductions as a substitute for the deadline.
4. Separate temporary negative controls (never committed):
   - **Distinguish late success:** drive or narrowly control the test-harness
     yield/shutdown boundary so yield returns nil and the shutdown boundary
     supplies a successful Task result containing a correct map and an
     in-limit measured parse duration. Require evidence of both boundary
     results: demonstrate the original fallback expression accepts this
     result and the repaired branch fails before treating it as success.
     The same valid result must be used for both runs. A killed Task that
     returns nil from shutdown is not this control. If using a temporary
     harness boundary control instead of arranging the actual Task reply,
     label it as such, not a reproduced parser overrun.
   - **Real timeout:** hold the actual parsing Task past the unmodified
     5,000 ms yield via a bounded synchronization event; observe nil at
     yield, shut down and clean up the Task, and require failure with the
     correct document size and caller elapsed-time diagnostic. Record
     cleanup time separately and ensure no held Task survives.
   - **Measured-duration guard:** temporarily supply a just-over-5,000,000-us
     duration with an otherwise correct map and a successful yield.
     Require failure at the new duration assertion; demonstrate omitting
     that assertion would accept this controlled result.
   - Return an incorrect map within the bound and show the existing data
     assertion fails. Restore every temporary edit and clean up all Tasks
     even on failure. Do not alter either provider or the actual Task limit.
5. For the required evidence repair, rerun the focused unchanged-size
   scenarios and full root adoption file, compare before/after measurements,
   then `mix check --affected origin/main`, `git diff --check`, exact-head
   full hosted check and one independent review. Apply the exact owner
   flake rule, never adjust the limit. If no permissible repair is found,
   complete the evidence repair and bounded investigation with measurements
   and diagnosis, leaving #670 open as the recorded finding. Only an actual
   measured same-Contract latency repair and owner agreement permit closing
   #670. A different pin or runner policy is a separate authorized task,
   not an implicit prerequisite to completing this evidence repair. A green
   repeat or stronger deadline assertion alone cannot justify closure.
