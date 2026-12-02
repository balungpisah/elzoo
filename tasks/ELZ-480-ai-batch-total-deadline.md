# ELZ-480 — integration/ai-batch: bound each provider call by a total deadline

- Dependencies: none

## Outcome and scope

Reporting issue: #1114 (interface part for batch). The implementation PR must
include `Closes #<this task's issue>` and `Refs #1114`. `#1114` is closed by the
coordinator when the last of its nine tasks merges; the list is in
ELZ-473.

On `main`, `integration/ai-batch` makes four provider calls with no total time
bound:

- `Elzoo.AiBatch.SubmitAdapter` calls `c.provider.submit(wire,
  Elzoo.AiBatch.call_opts(c, secret))`, in the effect-intent send task.
- `Elzoo.AiBatch.CancelAdapter` calls `c.provider.cancel/2`, in the send task.
  Both are in `pieces/integration/ai-batch/lib/elzoo/ai_batch/adapter.ex`.
- `Elzoo.AiBatch.status/2` calls `c.provider.status/2`, in the caller's process.
- `Elzoo.AiBatch.results/4` calls `c.provider.results/3`, in the caller's
  process. Both reads are in `pieces/integration/ai-batch/lib/elzoo/ai_batch.ex`.

`call_opts/2` passes `receive_timeout_ms`. `integration/ai-batch-anthropic`
gives it to Req as `receive_timeout`, which bounds each wait for socket data,
not the call (#1114). It does not bound sending at all: a create body of up to
`max_create_wire_bytes` (256,000,000 for Anthropic) is uploaded with no time
limit. The same Piece already bounds its submission-store fetch with
`Task.yield(task, c.store_timeout_ms) || Task.shutdown(task, :brutal_kill)`.

This task applies the same design as ELZ-473: a
separate total bound beside the inactivity bound, with the vocabulary of
`delivery/provider-stream`. Under the existing Piece ID `integration/ai-batch`:

- `Elzoo.AiBatch.configure/1` takes an optional `total_timeout_ms`.
  - It is an integer in 1..3,600,000, default 600,000, through the existing
    `bound/4`. Any other value is `{:error, :configuration}`.
  - The ceiling is above 600,000 because a large create upload or a deep
    results scan (up to 1 GiB) can need it on a slow link.
  - Add it to `@options`, to `Elzoo.AiBatch.Config` and to the `configure/1`
    doc.
  - Do not add it to `call_opts/2`.
- Each of the four provider calls runs in a process linked to the calling
  process (`Task.async/1`). The wait is `Task.yield(task, c.total_timeout_ms)
  || Task.shutdown(task, :brutal_kill)`. Inside that process the call is
  wrapped so that it never exits abnormally: a raise, throw or exit gives the
  result that the existing `rescue` and `catch` give today. An `{:exit, _}` before the bound (a process linked to the call crashed) gives the same result: `adapter_error` for submit and cancel, `{:error, :provider_error}` for `status/2` and `results/4`. On an overrun (`nil` from `Task.shutdown/2` after the yield ran out):
  - submit is the tag `:timeout` → `{:unknown, :timeout, %{orphans: []}}`;
  - cancel is `:timeout` → `{:unknown, :timeout}`;
  - `status/2` returns `{:error, :timeout}`;
  - `results/4` returns `{:error, :timeout}`. The join is unchanged, because
    the caller keeps its own join.

  `:timeout` is already in `read_reasons/0` and in the text failure table. No
  new reason or tag is needed.
- The reads run in the host's own process. That process may trap exits, so a
  read leaves no message in the caller's mailbox: no reply, no `:DOWN`, no
  `{:EXIT, pid, _}`. `Task.shutdown/2` unlinks before it kills. Whenever a read ends (a reply from the yield, a late reply returned by `Task.shutdown/2`, or the kill), unlink the task and flush any `{:EXIT, pid, _}`. The same rule
  holds in the send task.
- `Elzoo.AiBatch.Provider` docs:
  - `submit/2`, `cancel/2`, `status/2` and `results/3` each run in a process
    that the interface kills at `total_timeout_ms`.
  - Each must do its whole exchange in that process, or in processes linked to
    it.
  - `receive_timeout_ms` is the inactivity bound of one wait.
  - A multi-step provider killed mid-submit cannot report orphans: the overrun
    reports `orphans: []`. Record this as a Limit. No such provider exists in
    this repository today.
- Conformance kit (`Elzoo.AiBatch.Conformance`), apart from `scenarios/0`:
  - `deadline_scenarios/0` returns `[:submit_stall, :cancel_stall,
    :status_stall, :results_stall]`.
  - `deadline_options/0` returns `[receive_timeout_ms: 1_000,
    total_timeout_ms: 2_000]`.
  - `drip_interval_ms/0` returns 250.
  - `check_deadline(id, observed, requests, %{elapsed_ms: e,
    exchange_stopped: stopped})` returns `:ok` or `{:error, id, reason}`.
    `observed` is the sink delivery for the two writes and the return value
    for the two reads. It requires all of: `requests == 1`; the overrun result
    above for `id`; `e` ≤ 3,000; `stopped == true`.
  - Stub meaning `:stall`: as in the text kit
    (ELZ-473), for the operation's request. Write it
    out in this kit's moduledoc. The kit keeps no stub server and no process.
- README:
  - Construction: name both bounds.
  - Operations: each provider call is bounded in total.
  - Status and results: add `timeout` on overrun.
  - Conformance kit: add the four deadline scenarios.
  - Limits: the bound covers the provider call only (the store fetch has its
    own bound), and orphans are not reported on an overrun.
  - Grounding: update.
  - Add a new `## Changes` section with this **breaking** entry. What breaks:
    1. A submit, cancel, status or results call that runs longer than
       `total_timeout_ms` (600,000 by default) in total now ends at the bound.
       Before, an upload had no time bound, and a receive only had the
       per-wait bound.
    2. The four provider callbacks run in a process linked to the caller.

    How to move:
    1. Set `total_timeout_ms` (up to 3,600,000) for large submissions or deep
       scans on slow links.
    2. A host-written provider does its exchange in the calling process.
    3. Recopy `integration/ai-batch-anthropic` at its revision from this set of
       tasks.
- `piece.json`:
  - `contract`: add "each provider call (submit, cancel, status, results)
    bounded in total by `total_timeout_ms`; overrun unknown{timeout} or
    {:error, :timeout}".
  - `config` contract: name the total timeout.
  - `limits`, `grounding` and `files`: update.
  - Index files: `docs/plans/release-plan.json` `manifest_sha256`, and `note`
    equal to `contract`, plus the generated views.

Paths:

- `pieces/integration/ai-batch/**`.
- Its `entries` row in `docs/plans/release-plan.json` (keep the primary `job`).
- The generated index files: `LEDGER.md`, `docs/plans/views.md`,
  `docs/plans/dependencies.mmd`.

New external dependencies: none. No change to `integration/ai-text`:
`Elzoo.AiBatch.text_config/1` keeps working, because the text Config's new
field has a default (ELZ-473).

## Acceptance

- Stall, per operation. With `deadline_options/0`, use the test helper's
  scripted provider. Make one operation at a time block for 20 s:
  - submit through the owner delivers `{:unknown, :timeout, %{orphans: []}}`,
    and its send result is `{:error, :timeout, :ai_batch}`;
  - cancel delivers `{:unknown, :timeout}`;
  - `status/2` returns `{:error, :timeout}`;
  - `results/4` returns `{:error, :timeout}`.

  Each happens within 3,000 ms of the dispatch or the read call. The process
  that ran the callback is dead at that point. `check_deadline/4` returns
  `:ok` for each of the four.
- Drip without trip. A scripted `results/3` sends a tick every 250 ms and never
  returns. The read returns `{:error, :timeout}` within 3,000 ms, and no tick
  arrives after it.
- Clean mailbox. A caller that traps exits calls `status/2` and `results/4`,
  once answered in 100 ms and once past the bound. Afterwards `Process.info(self(), :messages)` holds no reply, `:DOWN` or `{:EXIT, _, _}` message from those calls (the scripted provider's own `{:call, op, credential}` messages are expected).
- Under the bound. A callback that answers after 1,500 ms with
  `total_timeout_ms` 2,000 gives its normal result for each operation.
- Failures inside a callback. A raise, throw or exit gives today's results: the
  writes are `adapter_error`; `status/2` is `{:error, :provider_error}`;
  `results/4` is `{:error, :provider_error}`. The calling process survives.
  Under `ExUnit.CaptureLog`, neither a raise nor an overrun logs the credential.
- Configuration edges. 0, 3,600,001, `1.0` and `:infinity` are refused. 1 and
  3,600,000 are accepted. The default is 600,000.
- One request. Each case calls the provider callback exactly once.
- No regression. The existing ai-batch and ai-batch-anthropic tests pass
  unchanged.
- Negative control (record it, then revert it): restore the direct
  `c.provider.status/2` call. The status stall case then fails.
- Run `mix test pieces/integration/ai-batch/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`. Report each
  command and its exit code.
- Before the merge queue, require:
  - a green exact-head hosted `check-piece`;
  - the full-depth independent review of `AGENTS.md` section 6;
  - the automated review pass, or its authorized replacement.
