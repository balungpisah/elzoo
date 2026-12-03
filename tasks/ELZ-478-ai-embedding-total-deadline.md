# ELZ-478 — integration/ai-embedding: bound each provider call by a total deadline

- Dependencies: ELZ-536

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
- `call_supervisor` (accepted and kept since ELZ-535) gets its full effect here.
  Its exact text for the README, the `configure/1` doc and `piece.json` is the
  mechanism list below. Its values are `nil` (the default), `:owner`, a pid or
  a name of a `Task.Supervisor`: an atom (not `nil`, `true`, `false` or
  `:owner`), `{:global, n}`, `{:via, mod, n}` or `{name, node}` (the name
  forms that `GenServer.whereis/1` resolves).
- `exchange/4` runs `provider.call/2` under an unlinked guard and waits at
  most `c.total_timeout_ms`. The mechanism, exactly:
  - Where the guard starts.
    - **Default (`call_supervisor: nil`).** The send task starts the guard
      with `spawn_monitor/1`: it monitors the guard and is not linked to it.
      The guard takes no slot of any supervisor. The call process ends after
      the send task has ended (the guard sees the send task's `:DOWN` and
      kills it). No supervisor's stop waits for it.
    - **With `call_supervisor`.** The value is a pid, a registered name, or
      `:owner`. `:owner` means the `Task.Supervisor` at the head of the send
      task's `$ancestors`, as for a task of `Task.Supervisor.async_nolink/3`.
      - For each call, the guard is started as a temporary child of that
        supervisor with `Task.Supervisor.start_child/3`. The supervisor is
        recognised by its `$initial_call`,
        `{:supervisor, Task.Supervisor, 1}`, read with
        `:erlang.process_info/2` and without calling it. The send task
        monitors the guard.
        - Name forms: a name is resolved once with `GenServer.whereis/1` (an
          atom, `{:global, _}`, `{:via, _, _}` or `{name, node}`). A local
          pid is checked by `$initial_call` without calling it. A name that
          resolves to nothing takes the fallback below. A lookup that raises
          or exits (a `{:via, mod, _}` module's `whereis_name/1`) takes the
          fallback below.
          A remote pid, and `{name, node}` for another node (which
          `GenServer.whereis/1` returns unchanged), are not checked and are
          used as given.
        - Check, then call: `start_child` is sent to the local pid that was
          resolved and checked, or to the remote value as given, never to a
          local name again. A name
          registered anew in between cannot redirect the call to an unchecked
          process, and a pid that dies in between gives `noproc`, which is the
          fallback below.
        - Local check: `node(pid) == node()` is tested before the
          `$initial_call` is read; a pid of another node is used as given.
        - `:owner` takes the fallback when the head of the send task's
          `$ancestors` is not a pid of a live local `Task.Supervisor`. Named
          cases: a GenServer or Agent started directly under a locally named
          `Task.Supervisor` (the head is the atom name); a process started by
          `Task.async/1` or `spawn_link/1` inside a supervised task (the head
          is that task); a remote pid.
        - Single commit of the start: a guard started under a supervisor
          does not start the call process until the send task has committed to
          it. It waits up to 5,000 ms for `{ref, :go}`, which the send task
          sends at once after `start_child` returned `{:ok, guard}` and the
          guard is monitored; `ref` is new for each attempt. While it waits,
          an `:EXIT` from its supervisor, the send task's `:DOWN` or the
          5,000 ms wait ending exits the guard normally without starting the
          call process. So a start whose outcome is unknown (a `start_child`
          that exits after the supervisor spawned the guard, for example
          because the supervisor died before it replied or on a remote
          disconnect) never runs the provider callback, holds no slot past
          5,000 ms, and the fallback guard, with a new `ref`, makes the only
          call. A guard started with `spawn_monitor/1` needs no go.
      - Cost: one child slot of that supervisor per call in flight. If the
        send task also runs under it, `max_children` caps concurrent sends
        at about half.
      - Guarantee: a stop of that supervisor by `Supervisor.stop/1`, by its
        parent's stop or by its parent's death returns, and gives its
        `:DOWN`, only after the call process has ended. The guard is started
        with `shutdown: :infinity` (for BEAM code outside an uninterruptible
        NIF its cleanup, a kill and a wait, cannot hang, so no supervisor
        timer kills it first while it is starved); on
        `{:EXIT, supervisor, reason}` it kills the call process, waits for
        its `:EXIT` and ends with that reason (`:shutdown` when `reason` is
        `:killed` while waiting for `:go`, or `reason` otherwise).
      - The guarantee is about the named supervisor only. If the send task
        runs under another supervisor, a stop of that other supervisor ends
        the send task, and the guard then kills the call process without that
        stop waiting for it. An orderly stop of the named supervisor while the
        send task lives on ends the call, and the send task takes a crash (the tag
        `adapter_error`).
      - Otherwise the guard is started with `spawn_monitor/1`, as by
        default, and no error of the first attempt reaches the send. That
        covers a local value that does not name a live `Task.Supervisor`
        (checked by its `$initial_call` before any call to it, so no local
        process other than a checked `Task.Supervisor` is ever called), a
        name that resolves to nothing, and a `start_child` that is refused
        (`max_children`) or exits (`{:nodedown, _}` from a remote one
        included). A remote supervisor is called unchecked.
        The guard and the call process then run on that supervisor's node,
        with the call's arguments (the credential included).
        A guard that fell back gives the default
        behaviour: no supervisor's stop waits for the call.
      - A direct kill of that supervisor does not wait: the guard (which
        traps exits) receives `{:EXIT, supervisor, :killed}`, kills the call
        process and ends, but the supervisor's `:DOWN` may arrive first.
      - Starting the guard is a call to that supervisor and is not inside
        `total_timeout_ms`: a supervisor that does not answer delays the
        send. So does a process that claims the `Task.Supervisor`
        `$initial_call` and never answers: the start waits without bound.
    - Either way the send task is never linked to the guard, and its
      trap-exit flag is never read or changed.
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
  - The named supervisor stops (only for a guard started there): the guard,
    which traps exits, receives `{:EXIT, supervisor, reason}`, kills the call
    process, waits for its `:EXIT` and ends with that reason. The guard takes
    its supervisor's pid from the head of its own `$ancestors` (which
    `Task.Supervised` sets to the supervisor's pid on both local and remote
    nodes, including `{name, node}`), and acts only on an `:EXIT` from that
    pid (and on its call process's `:EXIT`); a trappable
    exit signal from any other process, `:normal` included, is ignored and
    does not end the call. A `:kill` from any process kills the guard, which
    is a crash of its own call only (below). The default guard ignores them
    likewise. A guard started
    there is a temporary child: it is never restarted, its crash takes only
    its own call (the send gets a crash), and after a normal call it leaves no
    child behind.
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
  - Add this **breaking** entry to `## Changes` (the section is created by
    ELZ-535). What breaks:
    1. A provider call that runs longer than `total_timeout_ms` (600,000 by
       default) in total is now `{:unknown, :timeout}`.
    2. `call/2` runs in a process linked only to a guard, not in the send
       task itself. By default the guard is started with `spawn_monitor/1`:
       the call ends after the send task, and no supervisor's stop waits for
       it.
    3. With `call_supervisor`, each call in flight takes one child slot of
       the named `Task.Supervisor`. If the send task also runs under it,
       `max_children` caps concurrent sends at about half.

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
  - `grounding` names as upstream: Elixir
    `Task.Supervisor.start_child/3` (it runs the child's function before
    the supervisor replies), `DynamicSupervisor` child termination (it waits
    for each child up to its shutdown), and the process-dictionary keys
    `$ancestors` and `$initial_call` that the check reads.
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
  `Task.Supervisor.async_nolink/2`. The default guard is not a child of that
  supervisor. This test fails on a guard that takes a slot by default.
- Explicit-form invariant, without timing, for `call_supervisor: :owner`
  (the send runs as a task of `sup`) and for `call_supervisor: sup` (the
  send runs in a process outside `sup`, so the send task lives on when `sup`
  stops and gets `adapter_error`):
  - Setup: the call process sets `trap_exit` and reports `:entered`. The
    guard is suspended with `:erlang.suspend_process/1`. The call reports
    its guard from its own `Process.info(self(), :links)`; the call process
    is linked only to the guard.
  - Stop: `Supervisor.stop/1` does not return while the guard is
    suspended (refute for 300 ms; the guard's child shutdown is `:infinity`,
    so the supervisor waits for it). Once the guard is resumed, it
    returns with the call process dead.
  - Parent killed: the supervisor's `:DOWN` does not arrive while the guard
    is suspended. Once it arrives, the call process is dead.
  - The test fails on a guard the supervisor does not own. It also fails on
    a supervisor-`EXIT` clause without `stop(call)`, because a trapping call
    survives the guard's exit signal.
- Child hygiene, with the option:
  - during a call the guard is a child of the named supervisor;
  - after a normal call no child of the send remains;
  - a killed guard is a crash of that send only (`adapter_error`), and a
    sibling child and the supervisor live on.
- Fallback, with `call_supervisor: :owner`. In each case below the guard is
  started with `spawn_monitor/1` and the send completes with no error. The
  head of `$ancestors` is:
  - a dead pid;
  - an Agent;
  - a `DynamicSupervisor`;
  - a process that claims the `Task.Supervisor` `$initial_call` and exits on
    the call;
  - a name;
  - absent;
  - a `Task.Supervisor` at `max_children`.

  With `call_supervisor:` a dead pid, a live Agent, a `DynamicSupervisor`, or
  an unregistered name, the guard is started with `spawn_monitor/1`, the send
  completes, and the Agent and the `DynamicSupervisor` are still alive.
- Name forms. `call_supervisor:` given as an atom, `{:global, n}`,
  `{:via, mod, n}` and `{name, node()}` that resolve to a `Task.Supervisor` make the guard its
  child. The same forms resolving to an Agent, or to nothing, start the guard
  with `spawn_monitor/1`, and the Agent is still alive.
- Check, then call. A `{:via, mod, n}` name whose `mod.whereis_name/1`
  returns a `Task.Supervisor` the first time and an Agent later: the guard is
  that `Task.Supervisor`'s child, and the Agent receives no message.
- Single start. A process claims the `Task.Supervisor` `$initial_call` and
  answers `{:start_task, args, _, _}` by starting the child with
  `apply(Task.Supervised, :start_link, args)`, yielding until that child (and
  any process linked to it other than `self()`) has status `:waiting` or has
  ended, and then killing itself with `Process.exit(self(), :kill)` (so its
  link signal is `:killed`, as when a supervisor is killed) before it replies.
  With `call_supervisor` naming it, the send completes through the fallback
  guard, the provider's `call/2` runs exactly once (counted by the scripted
  provider), and the first guard ends without starting a call. Negative
  control: let the guard start the call without waiting for `{ref, :go}`;
  `call/2` runs twice.
- Caller invariants on both paths. On the supervised path and on
  the fallback path (a `Task.Supervisor` at `max_children`, and the
  default), after the send returns:
  - the send task keeps no message or monitor of the call
    (`Process.info(self(), :messages)` is `{:messages, []}` once the test's
    own known messages are taken, and `Process.info(self(), :monitors)` is
    `{:monitors, []}`);
  - during the call, the guard (the one process the send task monitors) is
    not in the send task's links.

  Negative controls: omit the wait for the guard's `:DOWN` after a result
  (a `:DOWN` stays); link the send task to the guard on the fallback path.
- Test hygiene of the invariant tests:
  - the test unlinks the supervisor in its own process;
  - when the send runs under `sup`, after starting `Supervisor.stop/1` or
    killing the parent, it waits for the send task's `:DOWN` before it
    resumes the guard;
  - these tests use `total_timeout_ms` 60,000;
  - child hygiene is asserted after the `:DOWN` of the send task and of the
    guard and a synchronous call to the supervisor, with no sleep.
- Exit from another process. With and without the option, an exit
  signal with reason `:normal`, and one with reason `:boom`, sent to the guard
  by a process other than its supervisor (while the guard is suspended,
  before the held call is released; the guard is resumed after the call
  process has ended) do not end the call: the send then completes normally. Negative control: match any `{:EXIT, _, reason}` in the
  guard; the send no longer completes.
- Guard shutdown. With the option, under a `Task.Supervisor` started with
  the deprecated `shutdown: :brutal_kill`, the explicit-form invariant above
  holds unchanged: with the guard suspended, `Supervisor.stop/1` does not
  return for 300 ms, and once the guard is resumed it returns with the call
  process dead. Negative control: start the guard without `shutdown:`; the
  stop returns at once (the guard is killed brutally) and the trapping call
  process is still alive.
- One send. In each case, `call/2` runs exactly once per dispatch.
- No regression. The existing ai-embedding tests pass unchanged. So do the
  tests of `ai-embedding-openai`, `integration/search-data` and
  `assembly/knowledge-ingest`. Two knowledge-ingest tests assert that the
  scripted call process is dead right after the job returns: "3 an unknown
  outcome and a provider that never answers fail :embedding_unknown" and "3 a
  send still running when the step's deadline kills the work is killed with
  it". knowledge-ingest passes `call_supervisor` (ELZ-536), so the guard is a
  child of the step's supervisor, and stopping that supervisor waits for the
  call to end. Repeat those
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
