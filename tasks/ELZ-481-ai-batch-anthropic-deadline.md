# ELZ-481 — integration/ai-batch-anthropic: conformance evidence that every batch call ends at the interface's total deadline

- Dependencies: ELZ-480

## Outcome and scope

Reporting issue: #1114 (provider part). The implementation PR must include
`Closes #<this task's issue>` and `Refs #1114`. `#1114` is closed by the
coordinator when the last of its nine tasks merges; the list is in
ELZ-473.

On `main`, `Elzoo.AiBatch.Anthropic` sends every request through one private
`request/5` (`pieces/integration/ai-batch-anthropic/lib/elzoo/ai_batch/anthropic.ex`).
That helper passes `receive_timeout: call_opts.receive_timeout_ms` to
`Req.new/1`. It bounds each wait for socket data. It bounds neither the call nor
the upload of a create body of up to 256,000,000 bytes (#1114; confirmed by
reading the code only).

After ELZ-480, the interface runs `submit/2`, `cancel/2`,
`status/2` and `results/3` each in a process linked only to an unlinked
guard, and the guard kills it at `total_timeout_ms`. The provider's code needs no change: each callback calls
`Req.request/1` synchronously in the calling process. Confirm this on `main`
before you start; if it fails, stop and comment on the issue.

Under the existing Piece ID `integration/ai-batch-anthropic`:

- Kit deadline cases. In
  `pieces/integration/ai-batch-anthropic/test/elzoo/ai_batch_anthropic_test.exs`,
  run each entry of `Elzoo.AiBatch.Conformance.deadline_scenarios/0`:
  `:submit_stall`, `:cancel_stall`, `:status_stall` and `:results_stall`.
  - Configure with `deadline_options/0`.
  - Realize stub meaning `:stall` with the test's existing function plug: it
    records the request, sends `self()` to the test, then sleeps in steps of
    `drip_interval_ms/0` for 20 s.
  - Drive submit and cancel through the owner, and status and results through
    `Elzoo.AiBatch.status/2` and `results/4`.
  - Pass the observed result and `%{elapsed_ms, exchange_stopped}` to
    `check_deadline/4`. `exchange_stopped` is "the plug's process is dead".
- No socket case. Every callback checks `provider_config` again at call time,
  and that check accepts only an `https://` base URL
  (`provider_config/1`). So no loopback socket can be reached without adding a
  test seam to the provider, and this task adds none. Record a Limit: the
  per-wait meaning of Req's `receive_timeout`, and the closing of the
  connection when the call's process is killed, are upstream Req 0.7.5 and
  Finch behavior. This Piece does not test them over a socket. The socket tests
  of the text providers in this set of tasks show them for the same Req
  pipeline shape.
- README:
  - "Grounding and limits": add the four tests to **Tests**, and add the
    Limit above.
  - Name the bounds: `receive_timeout_ms` is per wait; the interface's
    `total_timeout_ms` ends each call, the upload included.
- `## Changes` entry, **non-breaking**: the provider is now tested against the
  interface's total deadline. Take it together with the `integration/ai-batch`
  revision from ELZ-480 or later.
- `piece.json`:
  - `grounding` and `limits`: update.
  - `contract`: unchanged.
  - Index files: `docs/plans/release-plan.json` `manifest_sha256`, and `note`
    equal to `contract`, plus the generated views.

Paths:

- `pieces/integration/ai-batch-anthropic/**`.
- Its `entries` row in `docs/plans/release-plan.json` (keep the primary `job`).
- The generated index files: `LEDGER.md`, `docs/plans/views.md`,
  `docs/plans/dependencies.mmd`.

New external dependencies: none.

## Acceptance

- Each of the four kit deadline cases returns `:ok` from `check_deadline/4`:
  - submit gives `{:unknown, :timeout, %{orphans: []}}`;
  - cancel gives `{:unknown, :timeout}`;
  - status gives `{:error, :timeout}`;
  - results gives `{:error, :timeout}`.

  Each has one request at the plug, a result within 3,000 ms, and the plug's
  process dead.
- The existing tests of this Piece pass unchanged.
- Negative control (record it, then revert it): in `request/5`, run the
  `Req.request/1` call in a process that `spawn/1` starts without a link, and
  wait for its reply. The `:status_stall` case must then fail on
  `exchange_stopped`.
- Run `mix test pieces/integration/ai-batch-anthropic/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`. Report each
  command and its exit code.
- Before the merge queue, require all of:
  - a green exact-head hosted `check-piece`;
  - a light independent review (tests and documents only);
  - the automated review pass, or its authorized replacement.
