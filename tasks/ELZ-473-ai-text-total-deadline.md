# ELZ-473 — integration/ai-text: bound each provider call by a total deadline

- Dependencies: ELZ-472, ELZ-507

## Outcome and scope

Reporting issue: #1114 (interface part for text). The implementation PR must
include `Closes #<this task's issue>` and `Refs #1114`. `#1114` is closed by
the coordinator when the last of its nine tasks merges:
ELZ-473, ELZ-478,
ELZ-480, ELZ-474,
ELZ-475, ELZ-476,
ELZ-477, ELZ-479,
ELZ-481.

On `main`, `Elzoo.AiText.Adapter.exchange/4`
(`pieces/integration/ai-text/lib/elzoo/ai_text/adapter.ex`) calls
`provider.call(wire, %{credential: secret, receive_timeout_ms:
c.receive_timeout_ms})` directly in the effect-intent send task, with no other
time bound. Every provider passes `receive_timeout_ms` to Req as
`receive_timeout`. Req 0.7.5, Finch and Mint apply it to each wait for socket
data, not to the whole response. A server that sends one body byte before each
wait ends keeps the call, its connection and the send task alive with no limit
(#1114 measured 8,098 ms for `receive_timeout_ms` 1,000).
`delivery/effect-intent` runs the send in `Task.Supervisor.async_nolink` with no
timer, and its README assigns the bound to the Adapter or the host. The host
cannot reach the send task.

Design. A separate total bound, as `delivery/provider-stream` has
(`total_timeout_ms` beside the inactivity bound `receive_timeout_ms`).
`receive_timeout_ms` is not redefined as a total bound. A host-written provider
can stream through `call/2`: `assembly/run-host` injects an `on_stream` emitter into `provider_config`. Such a call can run much
longer than any inactivity bound. With a single knob, a host would have to
loosen the inactivity bound to allow a long stream.

Under the existing Piece ID `integration/ai-text`:

- `Elzoo.AiText.configure/1` takes an optional `total_timeout_ms`: an integer in
  1..3,600,000, default 600,000. Any other value is `{:error,
  :configuration}`. The option has no ordering rule against
  `receive_timeout_ms`, and the two bounds act differently: a wait for data
  longer than `receive_timeout_ms` is the provider's own transport timeout,
  which `call/2` returns as its answer (`{:transport, :timeout}`, the tag
  `provider_timeout` or `timeout` by the provider's classification); reaching
  `total_timeout_ms` starts `runtime/bounded-call`'s stop (ELZ-507 P4), which
  ends the call unless its own answer or crash reaches the guard first.
  `Elzoo.AiText.Config` gets the field with default 600,000, **outside**
  `@enforce_keys`. Reason: `Elzoo.AiBatch.text_config/1` builds this struct
  with `struct!/2` and does not name the field, and it must keep compiling.
- `integration/ai-text` declares `runtime/bounded-call` (ELZ-507) in
  `piece.json` `dependencies`.
  - `Elzoo.AiText.configure/1` takes an optional `call_supervisor`: `nil`
    (the default), `:owner`, a pid or a name of a `Task.Supervisor` (an atom
    other than `nil`, `true`, `false` and `:owner`, `{:global, n}`,
    `{:via, mod, n}` with `mod` an atom, or `{name, node}` with both atoms,
    resolved and checked by `runtime/bounded-call`). Any other value is
    `{:error, :configuration}`. The Config gets the field with default `nil`,
    outside `@enforce_keys`, for the reason given for `total_timeout_ms`.
    Name `call_supervisor` in the `configure/1` doc, README Call path step 1
    (and `run/3` in step 3), and `piece.json` `config` contract and
    `evidence`.
  - `exchange/4` runs `provider.call/2` as follows:
    - with `nil`, through the plain form
      `Elzoo.BoundedCall.run(fun, c.total_timeout_ms)`;
    - with `:owner`, through
      `Elzoo.BoundedCall.run(fun, c.total_timeout_ms, supervisor: :owner)`;
    - with a pid or a name, through `supervisor:` that value. An
      `{:error, :not_started}` from that form runs the plain form with the
      remaining time of `c.total_timeout_ms` (at least 0) instead;
      under ELZ-507 P8b a `:not_started` means `fun` never
      ran, so the plain run is the only provider call.
  - The cost and the guarantee of `call_supervisor` are ELZ-507's P9,
    stated by reference in the README.

  `{:ok, result}` is
  handled as today. `{:error, :crashed}` is the existing tag `adapter_error`
  (Contract outcome `unknown{provider_error}`, delivery result
  `unknown / unknown / unclassified`). `{:error, :timeout}` is the existing
  `:timeout` (Contract outcome `{:unknown, :timeout}`, delivery result
  `timed_out / unknown / unclassified`). The properties (no link to the send
  task, no message left, a crash as a result, the bound, the send task's
  death stopping the call, the call process down before the return,
  `$callers`, and with `call_supervisor` the orderly stop of the named
  supervisor waiting for the call, P9) are `runtime/bounded-call`'s, and this
  Piece states them by reference.

  No new tag or Cure change is needed. `decode/2` and the interface's checks
  run after the call returns, in the send task, as today. The call options
  passed to the provider stay `%{credential, receive_timeout_ms}`.
- `Elzoo.AiText.Provider` docs: `call/2` runs in a process of its own
  through `runtime/bounded-call`. The stop of the call begins at `total_timeout_ms`. An answer or crash of
  the call that reaches the guard before the work is ended wins, in either
  form, including one queued behind the stop; otherwise the call gives the
  tag `timeout`. Under a supervisor (a named one, or `:owner` that resolved to
  one) the guard ordinarily gives the supervisor up to 500 ms to end the work
  before it kills it directly, so crossing the deadline is not a guaranteed
  failure (ELZ-507 P4, subject to its cleanup Limits). A fallback with no time
  left does no provider work. It must do its whole
  exchange in that process, or in processes linked to it, so that ending that
  process stops the exchange and frees its connection. `call_opts.receive_timeout_ms` is the inactivity bound of one
  wait.
- Conformance kit (`Elzoo.AiText.Conformance`), apart from `scenarios/0`:
  - `deadline_scenarios/0` returns `[%{id: :stall_past_total, stub: :stall,
    extra: %{}}]`. It is a separate list because provider tests iterate
    `scenarios/0` and `integration/ai-text-anthropic` asserts its length is 15.
  - `deadline_options/0` returns `[receive_timeout_ms: 1_000,
    total_timeout_ms: 2_000]`, to merge into the provider test's
    `configure/1` options.
  - `drip_interval_ms/0` returns 250.
  - `check_deadline(id, delivery, requests, %{elapsed_ms: e, exchange_stopped:
    stopped})` returns `:ok` or `{:error, id, reason}`. It requires all of:
    `requests == 1`; outcome `{:unknown, :timeout}`; `e` ≤ 3,000 (total plus a
    1,000 ms margin); `stopped == true`.
  - Stub meaning `:stall`: the stub records the request, then keeps the
    response open past 10 × `total_timeout_ms`. A function plug does this by
    sleeping in steps of `drip_interval_ms`. A loopback socket does it by
    sending a 200 head and then one chunked body byte every
    `drip_interval_ms`.
  - `exchange_stopped` is what the provider's test observed by the time the
    sink delivery arrived. For a plug: the process that ran the plug is dead.
    For a socket: the client closed the connection.
  - `scenario/1` and `request/2` also resolve the ids of `deadline_scenarios/0` (provider tests build the request with `Conformance.request(s.id, model)`); `scenarios/0` and `ids/0` stay unchanged.
  - The kit keeps no stub server and no process. Add the scenario and its
    meaning to the moduledoc.
- README: Call path step 1 names both bounds. Step 3 says the one `call/2` runs through `runtime/bounded-call` (`Elzoo.BoundedCall.run/2`), bounded by `total_timeout_ms`, and refers to that Piece for its properties. Add to Invariants: "Each
  provider call's stop begins at `total_timeout_ms`. An answer or crash of the
  call that reaches the guard before the work is ended wins, in either form,
  including one queued behind the stop; otherwise the call is
  `unknown{timeout}` and its process is ended (ELZ-507 P4); the return time is
  under the Limits". Add the kit's deadline
  scenario. Add a Limit: the bound covers `call/2` only. Credential reading,
  artifact resolution, `translate/2`, `decode/2` and the interface's checks run
  outside it, so a send task can last longer than `total_timeout_ms` by the time of ELZ-470's checker per tool proposal and per structured output (bounded by its work bound of 20,000,000 reductions, with a 30,000 ms default `backstop_ms` per build and per check as the wall-clock limit), plus the time of the credential and artifact Needs. Add the Limits that
  ELZ-478 (amendment 55 part B) states for `integration/ai-embedding`, each
  citing ELZ-507, with the stop rule worded as in the Invariant above: the
  stop and its 500 ms supervisor wait (P4, subject to its cleanup Limits; a
  fallback with no time left does no provider work); the return time per run
  (P6a; on the named-supervisor path a late `:not_started` about 3,000 ms
  after the deadline followed by a plain run with the time left, none after
  the deadline, with its own cleanup and second bound; distribution
  backpressure); the call briefly outliving a send task that dies in flight
  (P5) and P6 within ELZ-507's Limits; the credential on a remote node,
  including a name that `GenServer.whereis/1` resolves to a remote pid, and a
  partition; and what does not wait (a direct kill of the named supervisor,
  `:owner` falling back). Update the grounding.
- `## Changes` entry (the section is created by ELZ-472). This
  is a **breaking** change. What breaks:
  1. The stop of a provider call now begins at `total_timeout_ms` (600,000
     by default). An answer or crash of the call that reaches the guard
     before the work is ended wins, in either form, including one queued
     behind the stop; otherwise the call gives `{:unknown, :timeout}`,
     delivery result `timed_out / unknown / unclassified`. Under a supervisor
     the guard ordinarily gives it up to 500 ms to end the work before it
     kills it directly, so crossing the deadline is not a guaranteed failure
     (ELZ-507 P4). Before, a call ran on while each wait for data stayed
     shorter than `receive_timeout_ms`.
  2. `call/2` now runs through `runtime/bounded-call` in a process of its
     own, not in the send task itself. By default (the plain form) no
     supervisor's stop waits for it. Its process is down before the send
     returns (ELZ-507 P6, within ELZ-507's Limits); a send task that dies
     while the call is in flight is seen through a monitor, so the call may
     briefly outlive it (ELZ-507 P5). With `call_supervisor`, a call that
     runs under the named `Task.Supervisor` is its child and takes one of its
     slots while it runs; when that supervisor is at `max_children`, the call
     runs in the plain form with the time left of `total_timeout_ms` (after
     the deadline none, and the call does not start).

  How to move:
  1. A host whose calls legitimately run longer than 600,000 ms (for example a
     provider that streams through `on_stream`) sets `total_timeout_ms`, up to
     3,600,000.
  2. A host-written provider that does its HTTP exchange in a process it
     starts without a link, or that depends on `self()` being the send task,
     moves that work into the calling process.
  3. Recopy each provider Piece at its revision from this set of tasks.
- `piece.json`:
  - `contract`: add "each provider call bounded in total by total_timeout_ms
    (interface-enforced through runtime/bounded-call, whose stop begins at the
    bound: an answer or crash of the call that reaches the guard before the
    work is ended wins, otherwise unknown{timeout}, ELZ-507 P4)".
  - `config` contract: name the total timeout.
  - `limits` and `grounding`: update to match.
  - `files`: add any new test file.
  - Index files: `docs/plans/release-plan.json` `manifest_sha256`, and `note`
    equal to `contract`, plus the generated views.

Paths:

- `pieces/integration/ai-text/**`.
- Its `entries` row in `docs/plans/release-plan.json` (keep the primary `job`).
- The generated index files: `LEDGER.md`, `docs/plans/views.md`,
  `docs/plans/dependencies.mmd`.

New external dependencies: none.

The files that overlap with ELZ-472 (#1113) are `README.md`,
`piece.json`, the release-plan row and the generated files. That task edits
`lib/elzoo/ai_text/schema.ex` and its tests. This task edits
`lib/elzoo/ai_text.ex`, `config.ex`, `adapter.ex`, `provider.ex` and
`conformance.ex`, and adds `test/elzoo/ai_text_deadline_test.exs`. Neither task
edits the other's lib files. The dependency exists only to serialize the shared
manifest, README and index row. If the coordinator wants this task first, swap
the dependency; nothing else changes.

## Acceptance

- Stall. With `deadline_options/0` and a scripted provider whose `call/2`
  blocks (no answer for 20 s), one dispatch delivers `{:unknown, :timeout}` to
  the sink within 3,000 ms of `EffectIntent.advance(owner, :dispatch)`. The
  send result is the `timeout` failure, `{:error, :timeout, :ai_text}`, which
  the Binding maps to `timed_out / unknown / unclassified`. The process that ran
  `call/2` (it reports `self()` to the test) is dead when the delivery arrives.
  `Elzoo.AiText.Conformance.check_deadline/4` returns `:ok` for this run.
- Drip without trip. A scripted `call/2` sends the test a tick every 250 ms
  (below `receive_timeout_ms` 1,000) and never returns. The outcome is
  `{:unknown, :timeout}` at 2,000 ms plus at most the 1,000 ms margin, and no
  tick arrives after the delivery. This shows the total bound, not the
  inactivity bound, ends it.
- Under the bound. A `call/2` that answers after 1,500 ms with
  `total_timeout_ms` 2,000 completes, with the same completed envelope and sink
  outcome as an immediate answer.
- Failures inside the call. A `call/2` that raises, throws or exits is
  the tag `adapter_error` (Contract outcome `unknown{provider_error}`) as
  before; so is a call process that a linked process kills before the bound.
  The send task returns normally, and its trap-exit flag is unchanged after
  every case. Under `ExUnit.CaptureLog`, neither this case nor the overrun
  logs the credential value.
- Configuration edges. `total_timeout_ms` 0, 3,600,001, `1.0` and `:infinity`
  are `{:error, :configuration}`. 1 and 3,600,000 are accepted. When the option
  is absent, the Config holds 600,000. `receive_timeout_ms` 600,000 with
  `total_timeout_ms` 1,000 is accepted.
- One send. In every case above, the provider's `call/2` runs exactly once per
  dispatch.
- `call_supervisor`.
  - `call_supervisor`: `nil`, `:owner`, a pid, an atom name,
    `{:global, :x}`, `{:via, Registry, {:reg, :x}}` and `{:x, node()}` are
    accepted. `"sup"`, `{"x", :nonode@nohost}`, `{:via, "Registry", :x}` and
    `1` are refused.
  - With the default, a send in flight in a task of a `Task.Supervisor`
    with `max_children: 2` leaves room for a second task.
  - With `call_supervisor: :owner`, the send runs as a task of a
    `Task.Supervisor` `sup` with a `call/2` that reports `:entered` and its
    guard (from its own `Process.info(self(), :links)`, the link that is not
    `sup`) and blocks. The test suspends the guard
    (`:erlang.suspend_process/1`) and calls `Supervisor.stop(sup)` from another
    process. When the stop returns, the call process is dead. Then the guard
    is resumed.
  - Negative control: run `:owner` as the plain form. The stop returns with
    the call process alive (the suspended guard cannot kill it).
  - With `call_supervisor` naming a `Task.Supervisor` that the send does not
    run under, the call is its child, and `Supervisor.stop/1` returns with the
    call process dead while its guard is suspended; the send gets
    `adapter_error`.
  - A start request queued in a suspended `Task.Supervisor` at the bound
    (asserted in its mailbox before it is resumed) is `{:error, :timeout,
    :ai_text}` with no provider call; after the resume the late child ends
    without calling it.
  - A stand-in supervisor that traps exits, replies `{:ok, nil}` and never
    answers the release: the release is asked, the child is dead, and the
    late `:not_started` leaves no time, so the send is `{:error, :timeout,
    :ai_text}` within 7,000 ms with no provider call.
  - In the stall and drip cases the call's process is observed dead inside
    the sink, and the drip has ticked before the delivery and not after it;
    the call under the bound gives the completed envelope (seal aside, each
    authenticated by its own Config) and the sink outcome of an immediate
    answer.
- No regression:
  - The existing `pieces/integration/ai-text/test` pass unchanged.
  - The tests of every ready Piece that depends on `integration/ai-text` pass unchanged (on `main`: `ai-batch`, `ai-token-count`, the four `ai-text-*` providers, `assembly/run-host`, whose stream tests observe the provider process through `self()`, `delivery/provider-stream`, `delivery/model-routing`, `workflow/agent-loop`, `workflow/prompt-assembly` and `workflow/tool-registry`).
  - `mix check --piece` selects these tests.
- Negative control (record it, then revert it): restore the direct
  `provider.call/2` in `exchange/4`. The stall case then fails: no delivery
  within 3,000 ms.
- Run `mix test pieces/integration/ai-text/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`. Report each
  command and its exit code.
- `pieces/integration/ai-text/lib/**` has no `spawn_monitor`, `spawn_link`
  or `trap_exit` (a grep in the PR record).
- Before the merge queue, require all of:
  - a green exact-head hosted `check-piece`;
  - the independent review of `AGENTS.md` section 6 at full depth
    (concurrency, unknown outcomes, an external-effect boundary);
  - the automated review pass, or its authorized replacement.
