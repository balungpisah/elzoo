# ELZ-475 — integration/ai-text-compatible: a dripping tenant endpoint ends at the interface's total deadline

- Dependencies: ELZ-473

## Outcome and scope

Reporting issue: #1114 (provider part; this Piece carries the issue's
reproduction). The implementation PR must include `Closes #<this task's issue>`
and `Refs #1114`. `#1114` is closed by the coordinator when the last of its nine
tasks merges; the list is in ELZ-473.

On `main`, `Elzoo.AiText.Compatible.call/2`
(`pieces/integration/ai-text-compatible/lib/elzoo/ai_text/compatible.ex`) merges
the interface's `receive_timeout_ms` as Req's `receive_timeout` last. It also
removes a host `finch` option's own `receive_timeout`. That setting bounds each
wait for socket data, not the call. #1114 reproduced the fault on this Piece:
an egress-checked endpoint, and a transport Need that sent the request over
real Finch (`Req.Finch.run/1`) to a local socket. The socket sent 20 one-byte
chunks 400 ms apart. With `receive_timeout_ms` 1,000, `call/2` returned after
8,098 ms. The base URL may be tenant-given, so a tenant can hold calls and pool
slots this way.

After ELZ-473, the interface runs `call/2` through `runtime/bounded-call` in a
process of its own: the first run with `timeout_ms` = `total_timeout_ms` and,
after a named supervisor's `:not_started`, a plain run with the time left,
which after the deadline never starts the call. The stop begins at the run's
deadline: an answer or crash of the call that reaches the guard before the
process is ended wins, including one queued behind the stop; otherwise the
call is `unknown{timeout}` and its process is ended (ELZ-507 P4). Each run's
process is down before that run returns (ELZ-507 P6), and each
`runtime/bounded-call` run returns within its own deadline plus its second
bound of 5,000 ms (ELZ-507 P6a), whatever the supervisor does, within
ELZ-507's Limits; the `integration/ai-text` README gives the return time of
the call part of the send and those Limits. The provider's code needs no
change. `call/2` calls the transport Need and `Req.request/1` synchronously in
the calling process. Confirm this on `main` before you start; if it fails, stop
and comment on the issue.

This task:

1. turns the reproduction into a regression test through the whole owner path;
2. adds the kit deadline case;
3. states in the README which bound starts the stop of a call.

Under the existing Piece ID `integration/ai-text-compatible`:

- Dripping endpoint, through the owner path. This one test also realizes stub
  meaning `:stall` for `Elzoo.AiText.Conformance.deadline_scenarios/0`.
  - Start a disposable loopback `:gen_tcp` listener on 127.0.0.1, as test "6"
    of this Piece does.
  - Build the endpoint with the test's existing `endpoint!/2`: the `https`
    base URL and the resolver double.
  - Use a transport Need that returns `[adapter: fn req -> Req.Finch.run(%{req
    | url: <the same path on http://127.0.0.1:port>}) end]`. The connection is
    real Finch over the loopback socket. The Piece's own `into: &bounded/2`,
    capture and halt steps still run.
  - Configure the interface with `Elzoo.AiText.Conformance.deadline_options/0`
    (`total_timeout_ms` 2,000), with `receive_timeout_ms` 600,000 in place of
    its 1,000, far above the total, so that in this fixture Req's inactivity
    timeout cannot beat the configured total.
  - The server answers a 200 chunked head, then one body byte every
    `drip_interval_ms/0` (250 ms) for 20 s. It records when it first sees the close: a passive `:gen_tcp.recv` returns `{:error, :closed}`, or a send returns `{:error, :closed}` or `{:error, :econnreset}`.
  - Drive one call through `Elzoo.AiText` and the EffectIntent owner.
  - Pass `%{elapsed_ms, exchange_stopped}` to
    `Elzoo.AiText.Conformance.check_deadline/4`. `elapsed_ms` runs from
    `:dispatch` to the sink delivery, stamped in the sink and awaited at most
    3,000 ms after `:dispatch`, and it is at least 2,000 ms. `exchange_stopped`
    is "the server saw the client close at or after the deadline and within
    1,000 ms of the delivery", after the body kept dripping up to the deadline.
  - In every socket case, the host pool included, the server counts the
    HTTP requests on every connection it accepts, and the case requires
    exactly one; the delivery is 2,000 to 3,000 ms after `:dispatch`, and the
    body kept dripping up to the deadline.
  - Add the control that removes the total bound and sets Req's receive
    timeout to 100 ms, a control that sends a second HTTP request during the
    call, and a control whose server sends one body byte and then only waits
    for the close: each socket case must then fail.
- The issue's exact shape, as a second case: 20 chunks 400 ms apart, with
  `receive_timeout_ms` 1,000 and `total_timeout_ms` 2,000. It delivers
  `{:unknown, :timeout}` within 3,000 ms, not after about 8,000 ms.
- Host pool. Repeat the first case once with a transport Need that also returns
  `finch: [name: name]`, a Finch pool of one connection that the test starts, which the adapter function's
  `Req.Finch.run/1` then uses (Req 0.7.5 still takes a bare `finch: name` but
  warns that it is deprecated). Finch's `[:finch, :queue, :stop]` event must
  show the stalled request checked out of that pool and of no other, and after
  the delivery a follow-up request to the same server through that pool, with
  `pool_timeout` 1,000, must get its one slot. When the call
  ends, the pool's connection to the stalled server is closed: the server sees the close (a passive `:gen_tcp.recv` returns `{:error, :closed}`, or a send returns `{:error, :closed}` or `{:error, :econnreset}`) within 1,000 ms. This shows that a tenant's stalled call
  does not keep a slot of the host's pool.
- README:
  - "Connection options" step 3: "the interface's receive timeout" becomes
    "the interface's receive timeout (Req's per-wait inactivity bound; the
    interface runs the call through `runtime/bounded-call`, the first run
    with `timeout_ms` = `total_timeout_ms` and, after a named supervisor's
    `:not_started`, a plain run with the time left, which after the deadline
    never starts the call: the stop begins at the run's deadline, an answer or
    crash of the call that reaches the guard before its process is ended
    wins, including one queued behind the stop, and otherwise the call is
    `unknown{timeout}` and its process is ended (ELZ-507 P4); each run's
    process is down before that run returns (ELZ-507 P6), and each
    `runtime/bounded-call` run returns within its own deadline plus its
    second bound of 5,000 ms (ELZ-507 P6a), whatever the supervisor does,
    within ELZ-507's Limits; the `integration/ai-text` README gives the
    return time of the call part of the send and those Limits)".
  - "Grounding and limits": add the tests to **Tests**, and update the
    sentence "one receive-bound test uses a disposable loopback socket".
- `## Changes` entry, **non-breaking**: when a call to a dripping or stalled
  endpoint reaches the interface's `total_timeout_ms`, its stop begins there
  (ELZ-507 P4; the per-run return time and the other limits, named fallback
  and distribution backpressure among them, are in the `integration/ai-text`
  README), and that is evidenced here. Take this
  revision together with the `integration/ai-text` revision from
  ELZ-473 or later.
- `piece.json`:
  - `contract`: it says "then retry false, redirect false and the receive
    timeout". Add "(per-wait; the interface's total_timeout_ms bounds the call)",
    the word ELZ-473's own contract uses ("each provider call bounded in total
    by total_timeout_ms").
  - `grounding` and `limits`: update to match.
  - Index files: `docs/plans/release-plan.json` `manifest_sha256`, and `note`
    equal to `contract`, plus the generated views.

Paths:

- `pieces/integration/ai-text-compatible/**`.
- Its `entries` row in `docs/plans/release-plan.json` (keep the primary `job`).
- The generated index files: `LEDGER.md`, `docs/plans/views.md`,
  `docs/plans/dependencies.mmd`.

New external dependencies: none (Finch is already locked through Req).

## Acceptance

- Dripping endpoint: `check_deadline/4` returns `:ok`. That means outcome
  `{:unknown, :timeout}`, one request at the server, delivery within 3,000 ms,
  and the client closed the connection.
- Issue shape: `{:unknown, :timeout}` within 3,000 ms.
- Host pool: the server sees the close within 1,000 ms of the delivery.
- Run the three socket cases in one launch with `--repeat-until-failure 10`.
- The existing tests of this Piece pass unchanged.
- Negative control (record it, then revert it): in the worktree, temporarily
  run `provider.call/2` directly in the send task, with no bound, in
  `pieces/integration/ai-text/lib/elzoo/ai_text/adapter.ex` (for example the plain-form clause of `bounded_call/2` as `{:ok, fun.()}`; a literal `case {:ok, provider.call(...)}` fails the warnings-as-errors compile on unreachable clauses). The dripping-endpoint case must then fail: no delivery
  within 3,000 ms. This edit is outside this Piece's lane, so make it only in
  the worktree. Never commit it, and record it in the PR.
- Run `mix test pieces/integration/ai-text-compatible/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`. Report each
  command and its exit code.
- Before the merge queue, require all of:
  - a green exact-head hosted `check-piece`;
  - the independent review of `AGENTS.md` section 6 at full depth (untrusted,
    tenant-given endpoint; external-effect boundary);
  - the automated review pass, or its authorized replacement.
