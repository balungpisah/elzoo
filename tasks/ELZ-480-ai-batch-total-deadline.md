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
- `Elzoo.AiBatch.configure/1` takes an optional `call_supervisor`: `nil` (the
  default), `:owner`, a pid or a name of a `Task.Supervisor` (an atom other
  than `nil`, `true`, `false` and `:owner`, `{:global, n}`, `{:via, mod, n}`
  with `mod` an atom, or `{name, node}` with both atoms). Any other value is
  `{:error, :configuration}`. Add it to `@options`, to `Elzoo.AiBatch.Config`,
  to the `configure/1` doc, to README Construction, and to `piece.json`
  `config` contract and `evidence`. Do not add it to `call_opts/2`. Its effect is the
  mechanism list below.
- Each of the four provider calls runs under an unlinked guard and the caller
  waits at most `c.total_timeout_ms`. The mechanism, exactly:
  - Where the guard starts.
    - **Default (`call_supervisor: nil`).** The caller starts the guard with
      `spawn_monitor/1`: the caller monitors the guard and is not linked to
      it. The guard takes no slot of any supervisor. The callback's process
      ends after the caller has ended. No supervisor's stop waits for it.
    - **With `call_supervisor`.** The value is a pid, a registered name, or
      `:owner`. `:owner` means the `Task.Supervisor` at the head of the
      caller's `$ancestors`.
      - For each call, the guard is started as a temporary child of that
        supervisor with `Task.Supervisor.start_child/3`. The supervisor is
        recognised by its `$initial_call`,
        `{:supervisor, Task.Supervisor, 1}`, read without calling it. The
        caller monitors the guard.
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
        - `:owner` takes the fallback when the head of the caller's
          `$ancestors` is not a pid of a live local `Task.Supervisor`. Named
          cases: a GenServer or Agent started directly under a locally named
          `Task.Supervisor` (the head is the atom name); a process started by
          `Task.async/1` or `spawn_link/1` inside a supervised task (the head
          is that task); a remote pid.
        - Single commit of the start: a guard started under a supervisor
          does not start the callback's process until the caller has committed to
          it. It waits up to 5,000 ms for `{ref, :go}`, which the caller
          sends at once after `start_child` returned `{:ok, guard}` and the
          guard is monitored; `ref` is new for each attempt. While it waits,
          an `:EXIT` from its supervisor, the caller's `:DOWN` or the
          5,000 ms wait ending exits the guard normally without starting the
          callback's process. So a start whose outcome is unknown (a `start_child`
          that exits after the supervisor spawned the guard, for example
          because the supervisor died before it replied or on a remote
          disconnect) never runs the provider callback, holds no slot past
          5,000 ms, and the fallback guard, with a new `ref`, makes the only
          call. A guard started with `spawn_monitor/1` needs no go.
      - Cost: one child slot of that supervisor per call in flight. If the
        caller also runs under it, `max_children` caps concurrent calls
        at about half.
      - Guarantee: a stop of that supervisor by `Supervisor.stop/1`, by its
        parent's stop or by its parent's death returns, and gives its
        `:DOWN`, only after the callback's process has ended. The guard is started
        with `shutdown: :infinity` (for BEAM code outside an uninterruptible
        NIF its cleanup, a kill and a wait, cannot hang, so no supervisor
        timer kills it first while it is starved); on
        `{:EXIT, supervisor, reason}` it kills the callback's process, waits for
        its `:EXIT` and ends with that reason (`:shutdown` when `reason` is
        `:killed` while waiting for `:go`, or `reason` otherwise).
      - The guarantee is about the named supervisor only. If the caller
        runs under another supervisor, a stop of that other supervisor ends
        the caller, and the guard then kills the callback's process without that
        stop waiting for it. An orderly stop of the named supervisor while the
        caller lives on ends the call, and the caller takes a crash (the tag
        `adapter_error` for a write, `{:error, :provider_error}` for a read).
      - Otherwise the guard is started with `spawn_monitor/1`, as by
        default, and no error of the first attempt reaches the caller. That
        covers a local value that does not name a live `Task.Supervisor`
        (checked by its `$initial_call` before any call to it, so no local
        process other than a checked `Task.Supervisor` is ever called), a
        name that resolves to nothing, and a `start_child` that is refused
        (`max_children`) or exits (`{:nodedown, _}` from a remote one
        included). A remote supervisor is called unchecked.
        The guard and the callback's process then run on that supervisor's
        node, with the callback's arguments (the credential included).
        A guard that fell back gives the default
        behaviour: no supervisor's stop waits for the call.
      - A direct kill of that supervisor does not wait: the guard (which
        traps exits) receives `{:EXIT, supervisor, :killed}`, kills the
        callback's process and ends, but the supervisor's `:DOWN` may arrive
        first.
      - Starting the guard is a call to that supervisor and is not inside
        `total_timeout_ms`: a supervisor that does not answer delays the
        caller. So does a process that claims the `Task.Supervisor`
        `$initial_call` and never answers: the start waits without bound.
    - Either way the caller is never linked to the guard, and its trap-exit
      flag is never read or changed.
  - The guard traps exits, monitors the caller and starts the callback's
    process with `spawn_link/1` (linked to the guard only). The callback's
    process has the caller in `$callers`.
  - The callback returns: the callback's process sends the result to the
    guard and ends; the guard waits for its `:EXIT`, forwards the result and
    ends; the caller takes the result and waits for the guard's `:DOWN`.
  - A raise, throw or exit inside the callback: caught in the callback's
    process and reported as a crash.
  - The callback's process ends before it sent a result (a crashed process
    linked to it, a kill): the guard sees `{:EXIT, pid, _}` and reports a
    crash.
  - The guard ends without reporting: the caller sees its `:DOWN` and takes a
    crash; the callback's process, linked to the guard, ends through that
    link unless it traps exits. A crash gives the results that the existing `rescue` and `catch`
    give today: the tag `adapter_error` for submit and cancel (Contract
    outcome `unknown{provider_error}`), and `{:error, :provider_error}` for
    `status/2` and `results/4`.
  - The bound runs out: the caller sends the guard a stop and waits for its
    `:DOWN`; the guard kills the callback's process and waits for its
    `:EXIT`. If the guard received the callback's result before it read the
    stop, it forwards that result, which arrives before its `:DOWN` and is
    taken; a crash report the guard sent before it read the stop is taken the
    same way and gives a crash, not a timeout; otherwise it is an overrun.
  - The caller ends (any reason): the guard sees the caller's `:DOWN`, kills
    the callback's process and ends.
  - The named supervisor stops (only for a guard started there): the guard,
    which traps exits, receives `{:EXIT, supervisor, reason}`, kills the
    callback's process, waits for its `:EXIT` and ends with that reason.
    The guard takes its supervisor's pid from the head of its own
    `$ancestors` (which `Task.Supervised` sets to the supervisor's pid on
    both local and remote nodes, including `{name, node}`), and acts only on
    an `:EXIT` from that pid (and on its callback's process's `:EXIT`); a
    trappable exit signal from any other process, `:normal`
    included, is ignored and does not end the call. A `:kill` from any
    process kills the guard, which is a crash of its own call only (below).
    The default guard ignores them likewise. A
    guard started there is a temporary child: it is never restarted, its crash
    takes only its own call (the caller gets a crash), and after a normal call
    it leaves no child behind.

  On an overrun:
  - submit is the tag `:timeout` → `{:unknown, :timeout, %{orphans: []}}`;
  - cancel is `:timeout` → `{:unknown, :timeout}`;
  - `status/2` returns `{:error, :timeout}`;
  - `results/4` returns `{:error, :timeout}`. The join is unchanged, because
    the caller keeps its own join.

  `:timeout` is already in `read_reasons/0` and in the text failure table. No
  new reason or tag is needed.
- The reads run in the host's own process, which may trap exits. Because no
  link to the caller is made and its trap-exit flag is never changed, a read
  leaves no reply, `:DOWN` or `{:EXIT, pid, _}` message in the caller's
  mailbox, and an exit signal sent to the caller during a call acts on it as
  it would without the call. The same holds in the send task.
- `Elzoo.AiBatch.Provider` docs:
  - `submit/2`, `cancel/2`, `status/2` and `results/3` each run in a process
    that the interface kills at `total_timeout_ms`.
  - Each must do its whole exchange in that process, or in processes linked to
    it, so that the kill stops the exchange and frees its connection.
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
    2. The four provider callbacks run in a process linked only to a guard,
       not in the caller. By default the guard is started with
       `spawn_monitor/1`: the callback ends after the caller, and no
       supervisor's stop waits for it.
    3. With `call_supervisor`, each call in flight takes one child slot of
       the named `Task.Supervisor`. If the caller also runs under it,
       `max_children` caps concurrent calls at about half.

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
  - `grounding` names as upstream: Elixir
    `Task.Supervisor.start_child/3` (it runs the child's function before
    the supervisor replies), `DynamicSupervisor` child termination (it waits
    for each child up to its shutdown), and the process-dictionary keys
    `$ancestors` and `$initial_call` that the check reads.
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
  writes are the tag `adapter_error` (Contract outcome
  `unknown{provider_error}`); `status/2` is `{:error, :provider_error}`;
  `results/4` is `{:error, :provider_error}`; so is a callback process that a
  linked process kills before the bound. The calling process survives, and
  its trap-exit flag is unchanged after every case.
  Under `ExUnit.CaptureLog`, neither a raise nor an overrun logs the credential.
- Configuration edges. 0, 3,600,001, `1.0` and `:infinity` are refused. 1 and
  3,600,000 are accepted. The default is 600,000.
- `call_supervisor` edges. `nil`, `:owner`, a pid, an atom name,
  `{:global, :x}`, `{:via, Registry, {:reg, :x}}` and `{:x, node()}` are
  accepted. `"sup"`, `{"x", :nonode@nohost}`, `{:via, "Registry", :x}` and
  `1` are refused.
- Default takes no slot. With the default and a `Task.Supervisor` with
  `max_children: 2`, one read in flight in a task of it leaves room for a
  second task. The default guard is not a child of that supervisor.
- Explicit-form invariant, without timing:
  - Setup: the callback's process sets `trap_exit` and reports `:entered`.
    The guard is suspended. The callback reports its guard from its own
    `Process.info(self(), :links)`.
  - A cancel send runs as a task of `sup` with `call_supervisor: :owner`.
    `Supervisor.stop/1` does not return while the guard is suspended (refute
    for 300 ms; the guard's child shutdown is `:infinity`). Once the guard is
    resumed, the stop returns with the callback's process dead.
  - A `status/2` read runs in a process outside `sup` with
    `call_supervisor: sup`, and the supervisor's parent is killed. The
    supervisor's `:DOWN` does not arrive while the guard is suspended. Once
    it arrives, the callback's process is dead, and the reader gets
    `{:error, :provider_error}`.
  - Both fail on a guard the supervisor does not own. They also fail without
    `stop(call)` on the supervisor's `EXIT`.
- Child hygiene and fallback, with the option. These are the same items as
  ELZ-478's:
  - no child is left after a normal call;
  - a killed guard is a crash of that call only (`{:error, :provider_error}`
    for a read), and the sibling and the supervisor live on;
  - each fallback case starts the guard with `spawn_monitor/1` and the read
    completes;
  - with `call_supervisor:` a dead pid, a live Agent, a `DynamicSupervisor`
    or an unregistered name, the guard is started with `spawn_monitor/1`, the
    read completes, and the Agent and the `DynamicSupervisor` are still
    alive;
  - under a `Task.Supervisor` started with the deprecated
    `shutdown: :brutal_kill`, the explicit-form invariant above holds
    unchanged (the guard is started with `shutdown: :infinity`);
  - the name forms and the check-then-call case, as in ELZ-478's acceptance;
  - the single-start case, with the setup of ELZ-478's single-start item (a
    process that starts the child with `apply(Task.Supervised, :start_link, args)`,
    yields until that child and any process linked to it other than `self()`
    have status `:waiting` or have ended, and kills itself with
    `Process.exit(self(), :kill)` before it replies): the callback runs
    exactly once, with the same negative control;
  - the caller invariants on both paths (no message or
    monitor of the call after each operation; the guard not in the caller's
    links), with the same
    negative controls, and the same test hygiene;
  - with and without the option, an exit signal (`:normal` or `:boom`) sent
    to the guard by a process other than its supervisor (while the guard is
    suspended, before the held call is released; the guard is resumed after
    the callback's process has ended) does not end the call, as in ELZ-478's
    acceptance, with the same negative control.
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
