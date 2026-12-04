# ELZ-474 — integration/ai-text-anthropic: conformance evidence that every call ends at the interface's total deadline

- Dependencies: ELZ-473

## Outcome and scope

Reporting issue: #1114 (provider part). The implementation PR must include
`Closes #<this task's issue>` and `Refs #1114`. `#1114` is closed by the
coordinator when the last of its nine tasks merges; the list is in
ELZ-473.

On `main`, `Elzoo.AiText.Anthropic.call/2` passes the interface's `receive_timeout_ms` to Req as
`receive_timeout`. That is its only time setting, and it bounds each wait for
socket data, not the call (#1114). #1114 confirmed this for this provider by
reading the code only. After ELZ-473, the interface
runs `call/2` through `runtime/bounded-call` in a process of its own: the
first run with `timeout_ms` = `total_timeout_ms` and, after a named
supervisor's `:not_started`, a plain run with the time left, which after the
deadline never starts the call. The stop begins at the run's deadline: an
answer or crash of the call that reaches the guard before the process is ended
wins, including one queued behind the stop; otherwise the call is
`unknown{timeout}` and its process is ended (ELZ-507 P4). Each run's process is
down before that run returns (ELZ-507 P6), and each `runtime/bounded-call` run
returns within its own deadline plus its second bound of 5,000 ms (ELZ-507
P6a), whatever the supervisor does, within ELZ-507's Limits; the
`integration/ai-text` README gives the return time of the call part of the
send and those Limits. The
interface's provider docs then require `call/2` to do its whole exchange in
that process. This task records two separate observations for this provider: through the owner path, a stalled function plug's process has ended when the sink delivery runs; and on a loopback socket, ending the process of a direct `call/2` closes the
exchange's connection. It also measures the root cause on this
provider's own Req configuration.

The provider's code needs no change. `call/2` calls `Req.request/1`
synchronously in the calling process. Confirm this on `main` before you start.
If the confirmation fails, stop and comment on the issue.

Under the existing Piece ID `integration/ai-text-anthropic`:

- Kit deadline case. In `pieces/integration/ai-text-anthropic/test/elzoo/ai_text_anthropic_test.exs`, run each entry of
  `Elzoo.AiText.Conformance.deadline_scenarios/0`:
  - Configure with `Elzoo.AiText.Conformance.deadline_options/0`.
  - Realize stub meaning `:stall` with the test's existing function plug: it
    records the request, sends `self()` to the test, then sleeps in steps of
    `drip_interval_ms/0` for 20 s.
  - Drive one call through `Elzoo.AiText` and the EffectIntent owner.
  - Pass `%{elapsed_ms, exchange_stopped}` to `check_deadline/4`.
    `elapsed_ms` runs from `:dispatch` to the sink delivery.
    `exchange_stopped` is "the plug's process is dead".
- Socket case. In `test/elzoo/ai_text_anthropic_bound_test.exs`, reuse its loopback listener and its `translated/1` helper. The helper translates the request, then sets `config: %{base_url: url}`; this keeps the construction-time HTTPS check intact. Have the server send a 200 chunked head, then one body byte every 250 ms for 20 s.
  - Run `Anthropic.call/2` with `receive_timeout_ms: 1_000` inside `Task.async/1` (a test harness only; the interface uses `runtime/bounded-call`, ELZ-473).
  - Assert that `Task.yield(task, 2_000)` returns `nil`: the per-wait bound did not end the drip.
  - After `Task.shutdown(task, :brutal_kill)`, assert within 1,000 ms that the server sees the close: a passive `:gen_tcp.recv` returns `{:error, :closed}`, or a send returns `{:error, :closed}` or `{:error, :econnreset}` (as `ai_text_anthropic_bound_test.exs` already accepts).
- README: in "Grounding and limits", add both tests to **Tests**, and amend the "Stub evidence only" sentence ("Every scenario runs against an in-process function plug"): name each test of this Piece that uses a loopback socket, the deadline test among them; still no live call. Add a line
  naming the bound: the interface's `total_timeout_ms` bounds each call (through `runtime/bounded-call`, whose stop begins at that bound, ELZ-507 P4; the return time and the other limits are the `integration/ai-text` README's);
  `receive_timeout_ms` is the per-wait inactivity bound that Req applies.
- `## Changes` entry, **non-breaking** (no behavior of this Piece changes).
  Text: the provider is now tested against the interface's total deadline.
  Take it together with the `integration/ai-text` revision from
  ELZ-473 or later: the test uses
  `deadline_scenarios/0`.
- `piece.json`:
  - `grounding`: add the tests.
  - `limits`: name the per-wait meaning of the receive timeout.
  - `files`: list any new test file.
  - `contract`: unchanged, except as the "Contract" line below says.
  - Index files: `docs/plans/release-plan.json` `manifest_sha256`, and `note`
    equal to `contract`, plus the generated views.

Paths:

- `pieces/integration/ai-text-anthropic/**`.
- Its `entries` row in `docs/plans/release-plan.json` (keep the primary `job`).
- The generated index files: `LEDGER.md`, `docs/plans/views.md`,
  `docs/plans/dependencies.mmd`.

New external dependencies: none.

## Acceptance

- The kit deadline case returns `:ok` from
  `Elzoo.AiText.Conformance.check_deadline/4`:
  - outcome `{:unknown, :timeout}`;
  - one request recorded;
  - delivery within 3,000 ms;
  - the plug's process dead.
- The socket case passes as described above, in one launch with
  `--repeat-until-failure 10`.
- The existing tests of this Piece pass unchanged, including the 15-scenario
  kit loop.
- Negative control (record it, then revert it): in `Elzoo.AiText.Anthropic.call/2`, run the
  `Req.request/1` pipeline in a process that `spawn/1` starts without a link,
  and wait for its reply. The kit deadline case must then fail on
  `exchange_stopped`.
- Run `mix test pieces/integration/ai-text-anthropic/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`. Report each
  command and its exit code.
- Before the merge queue, require:
  - a green exact-head hosted `check-piece`;
  - a light independent review (`AGENTS.md` section 6: tests and documents
    only, no change to behavior);
  - the automated review pass, or its authorized replacement.
- Contract: unchanged. If the review finds that the `contract` text states
  receive-timeout semantics, correct that sentence and record it in the PR.
