# ELZ-478 — integration/ai-embedding: bound each provider call by a total deadline

- Dependencies: ELZ-536

## Outcome and scope

Reporting issue: #1114 (interface part for embeddings). The implementation PR
must include `Closes #<this task's issue>` and `Refs #1114`. `#1114` is closed
by the coordinator when the last of its nine tasks merges; the list is in
ELZ-473.

On `main`, `Elzoo.AiEmbedding.Adapter.exchange/4`
(`pieces/integration/ai-embedding/lib/elzoo/ai_embedding/adapter.ex`) calls
`provider.call(wire, %{credential: secret, receive_timeout_ms:
c.receive_timeout_ms})` directly in the effect-intent send task, with no other
time bound. `integration/ai-embedding-openai` passes `receive_timeout_ms` to Req
as `receive_timeout`. Req, Finch and Mint apply that to each wait for socket
data. So a dripping body holds the call, its connection and the send task with
no limit (#1114).

This task applies the same design as ELZ-473: a
separate total bound beside the inactivity bound, with the vocabulary of
`delivery/provider-stream`. Under the existing Piece ID
`integration/ai-embedding`:

- `Elzoo.AiEmbedding.configure/1` takes an optional `total_timeout_ms`.
  - It is an integer in 1..3,600,000, default 600,000. Any other value is
    `{:error, :configuration}`.
  - It has no ordering rule against `receive_timeout_ms`.
  - Add `:total_timeout_ms` to `@options` and to `Elzoo.AiEmbedding.Config`.
- `exchange/4` runs `provider.call/2` under an unlinked guard and waits at
  most `c.total_timeout_ms`. The mechanism, exactly:
  - The send task starts the guard with `spawn_monitor/1`: it monitors the
    guard and is not linked to it. Its trap-exit flag is never read or
    changed.
  - The guard traps exits, monitors the send task and starts the call process
    with `spawn_link/1` (linked to the guard only). The call process has the
    send task in `$callers`.
  - `call/2` returns: the call process sends the result to the guard and
    ends; the guard waits for its `:EXIT`, forwards the result and ends; the
    send task takes the result and waits for the guard's `:DOWN`.
  - A raise, throw or exit inside `call/2`: caught in the call process and
    reported as a crash.
  - The call process ends before it sent a result (a crashed process linked
    to it, a kill): the guard sees `{:EXIT, pid, _}` and reports a crash.
  - The guard ends without reporting: the send task sees its `:DOWN` and
    takes a crash; the call process, linked to the guard, ends through that
    link unless it traps exits. A crash is the existing tag `adapter_error` (Contract
    outcome `unknown{provider_error}`, delivery result
    `unknown / unknown / unclassified`).
  - The bound runs out: the send task sends the guard a stop and waits for
    its `:DOWN`; the guard kills the call process and waits for its `:EXIT`.
    If the guard received the call's result before it read the stop, it
    forwards that result, which arrives before its `:DOWN` and is taken; a
    crash report the guard sent before it read the stop is taken the same way
    and gives a crash, not a timeout; otherwise the tag is the existing `:timeout`:
    Contract outcome `{:unknown, :timeout}`, delivery result
    `timed_out / unknown / unclassified`. No new tag or Cure change is
    needed.
  - The send task ends (any reason): the guard sees the send task's `:DOWN`,
    kills the call process and ends.
  - `decode/2` and the interface's checks run afterwards in the send task.
  - The call options stay `%{credential, receive_timeout_ms}`.
- `Elzoo.AiEmbedding.Provider` docs:
  - `call/2` runs in a process that the interface kills at `total_timeout_ms`.
  - It must do its whole exchange in that process, or in processes linked to
    it, so that the kill stops the exchange and frees its connection.
  - `receive_timeout_ms` is the inactivity bound of one wait.
- Conformance kit (`Elzoo.AiEmbedding.Conformance`), apart from `scenarios/0`:
  - `deadline_scenarios/0` returns `[%{id: :stall_past_total, inputs: 3, stub:
    :stall}]`. It is a separate list, because `ai-embedding-openai` iterates
    `scenarios/0`.
  - `deadline_options/0` returns `[receive_timeout_ms: 1_000,
    total_timeout_ms: 2_000]`.
  - `drip_interval_ms/0` returns 250.
  - `check_deadline(id, delivery, requests, %{elapsed_ms: e,
    exchange_stopped: stopped})` returns `:ok` or `{:error, id, reason}`. It
    requires all of: `requests == 1`; outcome `{:unknown, :timeout}`; `e` ≤
    3,000; `stopped == true`.
  - The stub meaning of `:stall` and the meaning of `exchange_stopped` are
    those of the text kit (ELZ-473), written out in
    this kit's moduledoc. `scenario/1`, `request/3`, `stub/2` and `items/2` also resolve the ids of `deadline_scenarios/0`; `scenarios/0` and `ids/0` stay unchanged. The kit keeps no stub server and no process.
- README:
  - Call path: name both bounds.
  - Failure tags: an overrun is `timeout`.
  - Conformance kit: add the deadline scenario.
  - Limit: the bound covers `call/2` only.
  - Grounding: update.
  - Add a new `## Changes` section with this **breaking** entry. What breaks:
    1. A provider call that runs longer than `total_timeout_ms` (600,000 by
       default) in total is now `{:unknown, :timeout}`.
    2. `call/2` runs in a process linked only to a guard that the send task
       starts with `spawn_monitor/1`, not in the send task itself.

    How to move:
    1. Set `total_timeout_ms` (up to 3,600,000) if calls legitimately run
       longer.
    2. A host-written provider does its exchange in the calling process.
    3. Recopy `integration/ai-embedding-openai` at its revision from this set
       of tasks.
- `piece.json`:
  - `contract`: add "each provider call bounded in total by `total_timeout_ms`
    (interface-enforced; overrun unknown{timeout})".
  - `config` contract: "receive timeout" becomes "receive (inactivity)
    timeout, total call timeout".
  - `limits`, `grounding` and `files` (any new test file): update.
  - Index files: `docs/plans/release-plan.json` `manifest_sha256`, and `note`
    equal to `contract`, plus the generated views.

`assembly/knowledge-ingest` needs no change. It sizes its own wait as
`receive_timeout_ms + 10,000` and its embed step deadline as
`receive_timeout_ms + 30,000` (`knowledge_ingest.ex` `wait_ms/1` and
`__deadlines__/1`). It already kills the send under its own supervisor when
that wait ends. With the defaults (`receive_timeout_ms` 60,000, `total_timeout_ms` 600,000) that wait (70,000 ms) is the shorter bound. A host that sets `receive_timeout_ms` above 590,000 lets the interface's bound end the call first, with `{:unknown, :timeout}`; knowledge-ingest already records a missing delivery as unknown too, and its README claims only its own wait.

Paths:

- `pieces/integration/ai-embedding/**`.
- Its `entries` row in `docs/plans/release-plan.json` (keep the primary `job`).
- The generated index files: `LEDGER.md`, `docs/plans/views.md`,
  `docs/plans/dependencies.mmd`.

New external dependencies: none.

## Acceptance

- Stall. With `deadline_options/0` and a scripted provider whose `call/2`
  blocks for 20 s:
  - One dispatch delivers `{:unknown, :timeout}` to the sink within 3,000 ms
    of `EffectIntent.advance(owner, :dispatch)`.
  - The send result is `{:error, :timeout, :ai_embedding}`, the same shape as
    the existing failures of `Elzoo.AiEmbedding.Adapter`; confirm the detail
    atom on `main`.
  - The process that ran `call/2` is dead when the delivery arrives.
  - `Elzoo.AiEmbedding.Conformance.check_deadline/4` returns `:ok`.
- Drip without trip. A scripted `call/2` sends a tick to the test every 250 ms
  and never returns. The outcome is `{:unknown, :timeout}` within 3,000 ms, and
  no tick arrives after the delivery.
- Under the bound. A `call/2` that answers after 1,500 ms with
  `total_timeout_ms` 2,000 completes normally.
- Failures inside the call. A `call/2` that raises, throws or exits is
  the tag `adapter_error` (Contract outcome `unknown{provider_error}`), and
  the send task returns normally; so is a call process that a linked process
  kills before the bound. The send task's trap-exit flag is unchanged after
  every case. Under
  `ExUnit.CaptureLog`, neither this case nor the overrun logs the credential.
- Configuration edges. 0, 3,600,001, `1.0` and `:infinity` are refused. 1 and
  3,600,000 are accepted. The default is 600,000.
- One send. In each case, `call/2` runs exactly once per dispatch.
- No regression. The existing ai-embedding tests pass unchanged. So do the
  tests of `ai-embedding-openai`, `integration/search-data` and
  `assembly/knowledge-ingest`. Two knowledge-ingest tests assert that the
  scripted call process is dead right after the job returns: "3 an unknown
  outcome and a provider that never answers fail :embedding_unknown" and "3 a
  send still running when the step's deadline kills the work is killed with
  it". The call process now runs under the guard, which kills it when the
  send task ends. Repeat those
  two tests in one launch with `--repeat-until-failure 50` against a disposable
  PostgreSQL database, and record the result. All 50 runs must pass. If any fails, stop and comment on the issue: the coordinator then publishes a `knowledge-ingest` test task (wait for the call process's `:DOWN` instead of `refute Process.alive?`), and this task depends on it.
- Negative control (record it, then revert it): restore the direct
  `provider.call/2`. The stall case then fails.
- Run:
  - `mix test pieces/integration/ai-embedding/test`;
  - `mix check --piece "$(git merge-base origin/main HEAD)"` (this needs
    PostgreSQL for the knowledge-ingest dependents);
  - `git diff --check`.

  Report each command and its exit code.
- Before the merge queue, require:
  - a green exact-head hosted `check-piece`;
  - the full-depth independent review of `AGENTS.md` section 6;
  - the automated review pass, or its authorized replacement.
