# ELZ-478 — integration/ai-embedding: bound each provider call by a total deadline

- Dependencies: ELZ-536, ELZ-507, ELZ-558

Order. ELZ-535 (`integration/ai-embedding` accepts `call_supervisor`) and
ELZ-536 (`assembly/knowledge-ingest` passes it for its sends) merge first.
When this task merges, knowledge-ingest already names the `Task.Supervisor` of
its sends, so its Contract "nothing of a send outlives its step" holds by
construction. Before this task it holds because the call runs in the send task;
after it, through the explicit guarantee below. Its test "3 a send still
running when the step's deadline kills the work is killed with it" holds by
construction at every commit.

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
- `call_supervisor` (accepted and kept since ELZ-535) gets its full effect here,
  through `runtime/bounded-call` (ELZ-507). Its values are `nil` (the
  default), `:owner`, a pid or a name of a `Task.Supervisor`: an atom (not
  `nil`, `true`, `false` or `:owner`), `{:global, n}`, `{:via, mod, n}` or
  `{name, node}` (the name forms that `GenServer.whereis/1` resolves).
- `piece.json` `dependencies` adds `runtime/bounded-call`. This Piece keeps no
  guard of its own: no `spawn_monitor`, `spawn_link`, `Task.async`,
  `Task.yield`, `trap_exit` or `Process.monitor`, and no `receive` of a
  provider call's result, in `pieces/integration/ai-embedding/lib/**`.
- `exchange/4` runs `provider.call/2` through `Elzoo.BoundedCall.run/3` with
  `timeout_ms = c.total_timeout_ms`:
  - `call_supervisor: nil`: the plain form,
    `Elzoo.BoundedCall.run(fun, c.total_timeout_ms)`. It takes no slot of any
    supervisor, and no supervisor's stop waits for the call.
  - `:owner`: `supervisor: :owner` (the `Task.Supervisor` at the head of the
    send task's `$ancestors`; `runtime/bounded-call` falls back to the plain
    form itself when there is none, and never returns `:not_started` for it).
  - A pid or a name: `supervisor:` that value; on `{:error, :not_started}`
    (the value does not name a live local `Task.Supervisor`, the supervisor
    is at `max_children` or absent, or the start did not commit; `fun` never
    ran, ELZ-507 P8b), the plain form with the time left of
    `c.total_timeout_ms` (at least 0), so the plain run is the only provider
    call and no error of the first attempt reaches the send. ELZ-507 gives
    `:not_started` at once when the replied process ends before it
    identifies itself (P8c), and starts the work with
    `restart: :temporary` (supervised variant).
  - The bound now covers the start of the work under a supervisor too: a
    start still pending at the bound gives `{:error, :timeout}`, and a late
    start runs nothing (ELZ-507 P6a).
  - The results: `{:ok, result}` is handled as the direct call was;
    `{:error, :crashed}` is the existing tag `adapter_error` (Contract
    outcome `unknown{provider_error}`, delivery result
    `unknown / unknown / unclassified`); `{:error, :timeout}` is the existing
    tag `:timeout` (Contract outcome `{:unknown, :timeout}`, delivery result
    `timed_out / unknown / unclassified`). No new tag or Cure change is
    needed.
  - What the send task, the call and a named supervisor get is
    `runtime/bounded-call`'s: no link to the send task and its trap-exit
    flag untouched (P1), no message or monitor left (P2), a crash as a result
    (P3), the bound, with an answer held at the stop or given inside the
    500 ms window after the deadline of a supervised call returned (P4), the
    call ended once the send task is down, which it may briefly outlive
    (P5), the call's process down before a normal return within ELZ-507's
    Limits (P6), `$callers`
    (P7), the work as the named supervisor's child (supervised variant), a
    single start with identification (P8b, P8c), the work watched through a
    monitor (E-2), and an orderly stop of the named supervisor waits for the
    work (P9). The README cites these properties by these names and does not
    restate the mechanism.
  - Limits (README and `piece.json` `limits`), each citing ELZ-507 where it
    is inherited:
    - The bound covers `call/2` only: the credential Need, `translate/2`,
      `decode/2` and the response checks run outside it.
    - Return time: each `runtime/bounded-call` run returns within its own
      deadline plus its second bound of 5,000 ms (P6a), whatever the
      supervisor does. With `nil` and `:owner` the send makes one run, so
      the call part of the send returns within `total_timeout_ms` +
      5,000 ms. With a pid or a name, the supervised run can give
      `:not_started` as late as about 3,000 ms after the deadline (the
      guard's cleanup bound); the send then makes a second, plain run with
      the time left, which after the deadline is none: that run never starts
      the call (ELZ-507 P4), and it has its own cleanup and second bound.
      The credential Need, `translate/2`, `decode/2` and the response checks
      run outside these bounds. With a remote supervisor, a full
      distribution buffer can suspend the guard and the send task, and a
      receive deadline does not run during that suspension, so the bounds
      hold only as far as the distribution channel lets them run (ELZ-507
      Limits).
    - Under a named supervisor the call may still run, and its answer or
      crash be returned, for up to 500 ms after `total_timeout_ms`
      (ELZ-507 P4).
    - The send task's death is seen through a monitor, so the call may run
      briefly after it (ELZ-507 P5 and Limits).
    - The call's process is down before a normal return (ELZ-507 P6) except
      as ELZ-507's Limits state: a call inside a long native call ends only
      when that call returns, and past the second bound the send returns
      without having seen it end.
    - The credential on a remote node: with `call_supervisor` as a remote
      pid, as `{name, node}` for another node, or as a name
      (`{:global, n}`, `{:via, mod, n}`) that `GenServer.whereis/1`
      resolves to a pid on another node, the call runs on that node,
      unchecked, with the call's arguments, the credential included
      (ELZ-507: a remote value is used as given and "the work runs on that
      node"). A host that keeps the credential on its own node names a local
      supervisor.
    - A remote partition: a remote call that traps exits can keep running
      there, holding its provider connection and the credential, and its
      slot release is not confirmed (ELZ-507 Limits).
    - What does not wait: a direct kill of the named supervisor does not wait
      for the call, and `:owner` that falls back to the plain form gives no
      P9 (ELZ-507 P9 and Limits).
  - `decode/2` and the interface's checks run afterwards in the send task.
  - The call options stay `%{credential, receive_timeout_ms}`.
- `Elzoo.AiEmbedding.Provider` docs:
  - `call/2` runs in a process of its own through `runtime/bounded-call`,
    whose stop begins at `total_timeout_ms` and ends the process unless its
    answer or crash has already reached the guard: one queued before the
    guard acts on the stop (in both forms), or under a named supervisor one
    given inside the 500 ms window after the deadline, is still taken
    (ELZ-507 P4).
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
  - Add this **breaking** entry to `## Changes` (the section is created by
    ELZ-535). What breaks:
    1. A provider call that has not answered when its stop begins, at
       `total_timeout_ms` (600,000 by default), is ended and is now
       `{:unknown, :timeout}`, unless its answer or crash reaches the guard
       before the guard has ended it: one queued before the guard acts on
       the stop (in both forms), or under a named supervisor one given
       inside the 500 ms window after the deadline, is returned instead
       (ELZ-507 P4).
    2. `call/2` runs in a process of its own through `runtime/bounded-call`,
       not in the send task itself. By default (the plain form) no
       supervisor's stop waits for it. Its process is down before the send
       returns (ELZ-507 P6, within ELZ-507's Limits); a send task that dies
       while the call is in flight is seen through a monitor, so the call
       may briefly outlive it (ELZ-507 P5).
    3. With `call_supervisor`, each call that runs under the named
       `Task.Supervisor` takes one child slot of it while it runs. When that
       supervisor is at `max_children` (also when the send tasks under it
       fill it), the call runs in the plain form instead, with the time left
       of `total_timeout_ms` (after the deadline none, and the call does not
       start): no slot, and no stop of that supervisor waits for it.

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
  - `grounding` names `runtime/bounded-call` (its properties P1 to P9, with
    P6a, P6b, P8b and P8c, E-1 and E-2, and its Limits) as a dependency
    claim, in place of claims about a private guard.
  - Index files: `docs/plans/release-plan.json` `manifest_sha256`, and `note`
    equal to `contract`, plus the generated views.

`assembly/knowledge-ingest` changes only in ELZ-536: it passes
`call_supervisor` for its sends (see Order). Its timing needs no change. It
sizes its own wait as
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
- Default takes no slot. With the default and a `Task.Supervisor` with
  `max_children: 2`, one send in flight under it leaves room for a second
  `Task.Supervisor.async_nolink/2`.
- The named supervisor, through the adapter, for `call_supervisor: :owner`
  (the send a task of `sup`) and for `call_supervisor: sup` (the send outside
  `sup`): during a call the call process is a child of `sup`; with a call that
  traps exits, `Supervisor.stop/1` of `sup`, and the death of `sup`'s parent,
  return (or give `sup`'s `:DOWN`) only with the call process dead, and a send
  outside `sup` gets `adapter_error`; the same under a `Task.Supervisor`
  started with the deprecated `shutdown: :brutal_kill`; a normal call leaves
  no child behind.
- Fallback. With `call_supervisor: :owner` and the head of `$ancestors` a
  dead pid, an Agent, a `DynamicSupervisor`, a process that claims the
  `Task.Supervisor` `$initial_call` and exits on the call, a name, none, or a
  `Task.Supervisor` at `max_children`; and with `call_supervisor:` a dead pid,
  a live Agent, a `DynamicSupervisor`, an unregistered name, a `{:via, mod, n}`
  lookup that raises or exits, or a start reply that names another live
  process: the send completes with `call/2` run exactly once, the Agent and
  the `DynamicSupervisor` are alive, and a process that a start reply named
  receives no message.
- Name forms: `call_supervisor:` as an atom, `{:global, n}`, `{:via, mod, n}`
  and `{name, node()}` naming a `Task.Supervisor` make the call process its
  child.
- Caller invariants on both paths (supervised, fallback, default), for a
  normal call and for a crash, an overrun and a killed process of the call:
  the send task keeps no message or monitor of the call, is never linked to
  it, and its trap-exit flag is unchanged; `decode/2` runs in the send task.
- A provider `call/2` that unlinks itself and returns gives its answer, with
  and without the option (#1340, case 2).
- A connected remote supervisor: on a loopback peer node, `call_supervisor`
  as `{name, node}` and as the remote pid return the result with the call run
  on the peer, and an orderly stop of that supervisor ends a trapping call
  there before it returns (`adapter_error` to the send). The test fails if
  distribution cannot start on 127.0.0.1.
- Exit from another process. With and without `call_supervisor`, an exit
  signal with reason `:normal`, and one with reason `:boom`, sent to the
  call's guard (found as the call process's link that is not a supervisor)
  by a third process while the call is held, does not end the call: the send
  then completes with the provider's answer.
- Credentials in logs on the supervised paths. With `call_supervisor` naming
  a `Task.Supervisor`, neither an overrun nor a guard killed from outside
  logs the credential, under `ExUnit.CaptureLog`. The test turns SASL
  reports on for its duration (on the pinned Elixir, through Logger's
  `handle_sasl_reports` setting, the exact call recorded in the PR) and
  restores the previous setting in `on_exit`. Positive control in the same
  test: a child of a test `Task.Supervisor` that the test kills produces a
  supervisor report in the captured log, so the capture is known to contain
  SASL reports before the credential is refuted in it.
- Review cases of the shared guard, through the send. Each runs
  `Elzoo.AiEmbedding.Adapter.send_effect/1` with `receive_timeout_ms` 1,000
  and `total_timeout_ms` 1,000 in a process that reports its result, its
  elapsed time, `Process.info(self(), :messages)` and
  `Process.info(self(), :monitors)`; the test waits for that report with its
  own bound, so a regression fails at that bound and never hangs the suite.
  Bounds below are `total_timeout_ms` + 5,000 ms (ELZ-507's second bound)
  plus a stated scheduling margin of 1,000 ms; the margin is the test's, not
  a property. Each case leaves the sending process with no message and no
  monitor of the call.
  - `abandoned_start_leaves_nothing`: `call_supervisor` names a stand-in
    that sets the `Task.Supervisor` `$initial_call`, starts the real child
    with `apply(Task.Supervised, :start_link, args)`, lets it identify
    itself, and replies `{:ok, nil}`, `{:ok, :undefined}` or
    `{:ok, caller}`; a fourth stand-in kills itself after the child
    identified itself and before it replies. Every stand-in that lives on
    answers `runtime/bounded-call`'s release, `{:terminate_child, pid}`
    (with `:ok`, or `{:error, :not_found}` for a pid it does not hold), or
    exits on it; one that never answers it makes the send wait for the
    release bound and give `timeout`. Each send gives the provider's
    answer, with `call/2` run exactly once (the plain run after
    `:not_started`).
  - `start_reply_names_another_process`: the stand-in starts the real child
    and replies `{:ok, other}`, `other` an unrelated live process that the
    test owns; it answers the release as above. The send gives the provider's answer with `call/2` run
    exactly once (in the plain form after `:not_started`); `other` is alive
    and received no message.
  - `forged_identification`: a stand-in starts no child, reads the call's
    reference from the start function's environment (`:erlang.fun_info/2`),
    identifies itself with its own pid, replies `{:ok, self()}` and then
    never answers. The forger is not linked to the guard, so the start does
    not commit (P8c): the send gives the provider's answer through the plain
    fallback, at once, with `call/2` run exactly once.
  - `result_behind_the_stop`: the provider callback holds until the test has
    suspended its guard and seen the stop queued in it, then answers and
    ends; the guard is resumed. The send gives the provider's answer, not
    `timeout`, with and without `call_supervisor`.
  - `suspended_guard_is_killed`: the callback blocks for ever and its guard
    is suspended for good. The send gives `timeout` within the bound above,
    and the call process and the guard are dead when it returns, with and
    without `call_supervisor`. (No separate kill-order case: under a named
    supervisor, the supervisor's own stop ends its child, the work, whatever
    order the caller kills in, so such a case could not fail; P9 is covered by
    the named-supervisor item above.)
  - `guard_killed_mid_call`: the callback traps exits; the test kills its
    guard while the call is in flight. The send gives `adapter_error` within
    2,000 ms of the kill, and the call process is dead when it returns, with
    and without `call_supervisor`.
  - `guard_killed_in_the_stop_wait`: as `guard_killed_mid_call`, but the
    kill comes after the stop is queued in the suspended guard. The send
    gives `adapter_error` (`{:error, :crashed}` from ELZ-507) within 2,000 ms
    of the kill, with the call process dead at the return.
  - `unlinked_then_stalls`: a callback that unlinks itself from each of its
    links and then blocks gives `timeout` within 2,000 ms, with the call
    process dead at the return, with and without `call_supervisor`.
  - `provider_unlinks_itself`: a callback that reports `self()`, unlinks
    itself from each of its links and returns: with and without
    `call_supervisor`, the provider's answer within 2,000 ms, the reported
    process dead at the return.
  If a case gives an outcome that ELZ-507 as merged does not promise, stop and
  ask; do not weaken the test, and do not change an output without a
  `## Changes` entry.
- Negative controls for the review cases, temporary edits of
  `pieces/runtime/bounded-call/lib/**` in the worktree, each reverted and
  recorded (described by behaviour, so that they survive renames in ELZ-507).
  No flush control is listed: on the `:not_started` path every message the
  send task gets is taken by a receive before the flush, so such a control
  could not fail `abandoned_start_leaves_nothing`; ELZ-507's own P2 tests
  cover the flush.
  - the caller's wait for the guard after the stop without the second bound:
    `suspended_guard_is_killed` fails at its bound;
  - the guard drops an answer found behind the stop: `result_behind_the_stop`
    fails;
  - the work left to its link on the guard's death:
    `guard_killed_in_the_stop_wait` fails (the trapping call is alive);
  - the guard watches the work through its link instead of its monitor:
    `unlinked_then_stalls` and `provider_unlinks_itself` fail at their
    bounds;
  - the work's pid taken from the start reply without its identification:
    `start_reply_names_another_process` fails.
- One send. In each case, `call/2` runs exactly once per dispatch.
- No regression. The existing ai-embedding tests pass unchanged. So do the
  tests of `ai-embedding-openai`, `integration/search-data` and
  `assembly/knowledge-ingest`. Two knowledge-ingest tests assert that the
  scripted call process is dead right after the job returns: "3 an unknown
  outcome and a provider that never answers fail :embedding_unknown" and "3 a
  send still running when the step's deadline kills the work is killed with
  it". knowledge-ingest passes `call_supervisor` (ELZ-536), so the call process
  is a child of the step's supervisor, and stopping that supervisor waits for
  the call to end (ELZ-507 P9). Repeat those
  two tests in one launch with `--repeat-until-failure 50` against a disposable
  PostgreSQL database, and record the result. All 50 runs must pass. If any fails, stop and comment on the issue: the coordinator then publishes a `knowledge-ingest` test task (wait for the call process's `:DOWN` instead of `refute Process.alive?`), and this task depends on it.
- Negative controls (record each, then revert it): restore the direct
  `provider.call/2` (the stall case fails); pass no `supervisor:` for a named
  `call_supervisor` (the named-supervisor cases fail); drop the plain run
  after `{:error, :not_started}` (the fallback cases fail).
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
