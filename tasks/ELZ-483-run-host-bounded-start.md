# ELZ-483 — assembly/run-host: a bounded, reapable start and no dropped local_work outcome during the start

- Dependencies: none

Closes #1126 and #1127.

## Outcome and scope

Change `pieces/assembly/run-host/**` under the existing Piece ID
`assembly/run-host`. Two defects of the start phase (`phase: :starting`, from
the reservation in `start_run/3` or `wake/2` until the worker's `{:started, ...}`
reaches the host) are fixed together, because both live in the same start
sequence of `Elzoo.RunHost.Runner` and its host-side state.

### A. Nothing bounds a start, and nothing can end it (#1126)

On `main`, `Runner.handle_continue(:start)` runs `start/1` inline
(`lib/elzoo/run_host/runner.ex`, about lines 136-185): `spec/1` (for a wake,
`fetch_spec/2` calls the host's `spec` callback), the claim and its
confirmation, the Run owner, Store reads, `proof(s.c.fencing_proof, ...)` for
a non-fresh start, the evidence Writer, AsyncWork and `start_engine/1`, then
`verify/1`, which retries a transient route read every 200 ms with no limit
(`retry_route/2`). None of this has a deadline. Meanwhile:

- the Run keeps its `max_runs` reservation;
- `admit_reap/4` (`lib/elzoo/run_host.ex`, about lines 512-540) has clauses
  for `:live`, `:tearing_down`, `:awaiting` and `:releasing` only, so `reap/2`
  and `reap/3` of a `:starting` Run answer `{:error, :not_running}`;
- `start_run/3` and `wake/2` call the host with `:infinity` (about lines
  50-55), so their caller waits as long as the start;
- once the claim is confirmed, the host keeps renewing the lease while the
  phase is `:starting` (`handle_info({:renew, ...})`, about line 665).

A `spec` or `fencing_proof` callback that blocks (an HTTP call without a
timeout, a `GenServer.call/3` with `:infinity`, a lock wait), or a route read
that stays transient, therefore holds one slot and one caller for good, and
after a claim also the lease, so no other node can take the Run over. The only
recovery today is stopping the host.

Fix it at the host, for the whole start, not callback by callback:

1. New optional host option `start_timeout_ms`: an integer in
   `1..86_400_000`, default `60_000`. Any other value is
   `{:error, :invalid_options}` from `start_link/1`, like every other option.
2. **Start deadline.** When the host reserves a Run (`start/4` in
   `run_host.ex`), it arms one timer for `start_timeout_ms`, correlated with
   the Run's token. When it fires and that tenure is still `:starting` with
   its admission not `:lease_lost`, the host ends the start as a failed start
   through the existing failed-start teardown (`down/6`, the `:starting` and
   `:worker` branch): result `{:error, :start_timeout}`, `release:
   release_key(run) != nil`, `retry: true`. The teardown kills the worker,
   and with it the callback that runs in it and every process under the
   Run's group leader, then releases the lease that the start claimed or
   inherited, exactly as a failed start that ended at that point does today
   (an unconfirmed release keeps the reservation and is tried again every
   second; a start or wake of the Run takes the key over). A timer that
   fires for another token or after the Run went live, was lost or is being
   torn down does nothing. A start that the host loses before the deadline
   (`:lease_lost`, including the claim's own TTL bound) keeps today's rules:
   nothing is released.
3. **Reap of a starting Run.** `admit_reap/4` gets a `:starting` clause:
   the reap joins the Run's waiters, sets `reap: true`, `release:
   release_key(run) != nil` and `result: run.result || {:error, :reaped}`,
   and begins the teardown (`teardown/3`). The reap is answered by the
   existing rules (`:ok` once the reservation is freed,
   `{:error, :release_unconfirmed}` when the release is not confirmed); the
   start's own caller gets `{:error, :reaped}` (`start_run/3`) or
   `[{run_ref, {:error, :reaped}}]` in `wake/2`'s list of dispositions. `reap/3` with the current
   reservation's incarnation does the same; any other incarnation keeps
   `{:error, :not_running}` and changes nothing. A `{:started, ...}` or a
   `{:runner, ...}` call from the worker that reaches the host after the reap
   began finds no `:starting` phase: the `{:started, ...}` is ignored and the
   call is answered `{:error, :stale}`, as today for any tenure that is no
   longer starting.
4. **Every callback bound, in the Contract.** The README gets a section
   "Consumer callbacks" with one row per consumer function that the host
   process, a host task or the Run's worker calls: `spec` (worker at a wake;
   caller's own process for `read_result/4` and `read_transcript/4`),
   `fencing_proof` (worker), `on_terminal` and `on_lost` (host tasks of the
   Run), `clock` (worker: pause operand and wake timer; also passed to the
   engine, the EffectIntent startup bindings and the AI bindings, and to the
   cold-read options, `runner.ex` about lines 71, 437 and 665),
   `spec.context` (worker: pause operand; also the engine's `context`
   option, `runner.ex` about line 667), `on_stream` (the stream
   forwarder). Each row
   names the process the function runs in, what bounds it (the start
   deadline, a reap, the forwarder's isolation, the caller's own time), and
   what waits on it meanwhile. It states that the host process itself calls
   no consumer function, that functions the engine calls (gate, bindings,
   AI descriptors) are bounded by the `assembly/run-engine` Contract, and the
   invariant this task establishes: every phase of a reservation
   (`:starting`, `:live`, `:tearing_down`, `:awaiting`, `:releasing`) can be
   ended by `reap/2`, and a start ends by its deadline without one.

### B. A local_work outcome that arrives before the route is verified is dropped (#1127)

`start/1` runs `start_engine/1` before `verify/1`. The engine's `init` drains
and can dispatch `local_work` through `AsyncWork.start`
(`pieces/assembly/run-engine/lib/elzoo/run_engine.ex`, the `drain` at the end
of `init`, and the `local_work` dispatch about line 4109). When the first
route read is transient, the worker keeps `verified: false`, has not sent
`{:started, ...}`, and the host keeps the Run `:starting`. A
`{:durable_unit_input, id, record}` from AsyncWork then reaches
`handle_info({:durable_unit_input, ...})` (`runner.ex`, about lines 887-901),
whose `admit_lease/1` gets `{:error, :not_running}` from the host's
`{:admission, ...}` (only `phase: :live` is admitted, `run_host.ex` about
lines 354-379); the `_ ->` branch drops it. AsyncWork offers each outcome once
(`pieces/runtime/async-work/README.md`), so the slot stays `:running` until
its deadline. AI deliveries already wait in `s.pending` while unverified
(`handle_info({:ai_delivery, ...}, %{verified: false})`); local outcomes do
not.

5. **One hold-until-started buffer.** While `verified` is false, the worker
   holds every delivery that becomes an engine input, AI deliveries and
   `{:durable_unit_input, ...}` alike, in `s.pending`, in arrival order. After
   `started/1` has sent `{:started, ...}`, `flush/1` gives each held item by
   its kind and in that order: an AI delivery as today, a local outcome
   through the same lease admission as a live one (`admit_lease/1`, with its
   `{:error, :unavailable}` retry). A local outcome is never admitted before
   the host has the Run live, so a terminal outcome that it produces reaches
   a live Run (the rule that already holds for AI deliveries). When the start
   fails instead (a permanent route error, the start deadline, a reap or a
   lost lease), the held items go with the Run; the next start's engine
   recovers the running slot as `local_restart` by the existing engine rule.
   The rejected alternative, re-sending `{:error, :not_running}` on a timer,
   keeps two buffers with different rules and retries against a Run that may
   be gone.

### Contract and records

6. `README.md`: the Start table row for `start_timeout_ms`; the Runs text for
   the start deadline, `{:error, :start_timeout}`, the reap of a starting Run
   and `{:error, :reaped}` (replacing "A Run that is not live gives
   `{:error, :not_running}`" for `reap`; `status/2` and the other reads keep
   `:not_running` for a starting Run); rows for `:start_timeout` and
   `:reaped` in the README's table of start and wake reasons (beside
   `:capacity` and `:identity_in_use`); the held-delivery text in "AI model
   calls" extended to local outcomes; the "Consumer callbacks" section;
   Limits updated (a start is bounded; the self-wake from `on_lost` still
   waits on itself, as stated); a `## Changes` entry (below).
7. `piece.json`: `contract` (the new option, start deadline, reap of a
   starting Run, held local outcomes), `limits`, the `config` operation
   (`start_timeout_ms`), the `control` operation (`reap/2` and `reap/3` of a
   starting Run, the start and wake reasons `:start_timeout` and `:reaped`),
   and `grounding` claims for the new tests.
8. `## Changes` entry, **breaking**: a start or wake that takes longer than
   `start_timeout_ms` (default 60,000 ms), which used to wait for ever, now
   fails `{:error, :start_timeout}` and releases what it claimed; `reap/2`
   and a matching `reap/3` of a starting Run, which answered
   `{:error, :not_running}` and changed nothing, now tear it down, and the
   start's caller gets `{:error, :reaped}`. How to move: a consumer whose
   starts can legitimately take longer (a slow `spec` or `fencing_proof`, a
   very long journal) sets `start_timeout_ms`; a caller that reaped while a
   start was running and relied on `:not_running` to leave it alone checks
   `status/2` first. No stored format changes.

Files changed in `assembly/run-host`: `lib/elzoo/run_host.ex`,
`lib/elzoo/run_host/runner.ex`, tests under `test/elzoo/` (new cases in
`run_host_test.exs` and `run_host_time_test.exs` or a new
`run_host_start_test.exs`; test patterns in
`test/support/run_host_test_helper.exs`), `README.md`, `piece.json`.

Paths: `pieces/assembly/run-host/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). Shared paths: none
beyond those. New external dependencies: none.

## Acceptance

Memory unless stated; the lease cases also on disposable PostgreSQL 19.

- **Option.** `start_timeout_ms` of `0`, `86_400_001`, `1.5` or `:infinity`
  gives `{:error, :invalid_options}`; omitted, the host's start deadline is
  60,000 ms; `1` and `86_400_000` are accepted.
- **Hung `spec` at a wake, no claim yet** (the issue's reproduction):
  `max_runs: 1`, `start_timeout_ms: 300`, a `spec` callback that sends its
  pid to the test and never returns. `wake(host, [:r1])` answers
  `[r1: {:error, :start_timeout}]` (within a few seconds, not at a test
  timeout); the callback's process is dead; `run(host, :r1) == nil`; the
  lease key of `r1` is free; then a Run `r2` is admitted (no
  `{:error, :capacity}`).
- **Hung `fencing_proof` after a confirmed claim:** a wake of an existing Run
  whose `fencing_proof` blocks, `lease_ttl_ms` small enough that at least one
  renewal is confirmed while it blocks (observed in the host state), and
  `start_timeout_ms` larger than that. The wake answers
  `{:error, :start_timeout}`; the lease is released (`Lease.status/2` shows
  the key free) and another owner can claim it; the reservation is freed.
- **Reap of a starting Run:** with a hung `spec` (no claim) and with a hung
  `fencing_proof` (claim confirmed) and a large `start_timeout_ms`:
  `reap(host, ref)` returns `:ok`, the waiting `wake/2` answers
  `[{ref, {:error, :reaped}}]`, the callback's process is dead, the
  reservation is freed and, in the claimed case, the lease is released.
  `reap(host, ref, incarnation)` with the reservation's incarnation (read
  from the host state) does the same; with another incarnation it returns
  `{:error, :not_running}` and the Run stays `:starting` with its callback
  alive.
- **A deadline after the start does nothing:** a Run started with
  `start_timeout_ms: 500` is still live and answers `status/2` 1,000 ms after
  its start.
- **Lost start keeps its rules:** the existing tests of a start lost before
  confirmation (claim bound, superseded claim) pass unchanged, and no start
  deadline releases anything for them.
- **Held local outcome (#1127):** a deterministic test, with no sleep-based
  race: a Run whose wake recovers a `local_restart` loss to which a test
  pattern answers with a new `local_work` action, so the engine's `init`
  dispatches it; the first route read after that dispatch fails transiently
  (for example: the binding's `work` function, which the engine calls
  synchronously during the dispatch, arms a one-shot Memory `:read` fault
  with `Elzoo.DurableLog.Memory.fault/3`; the task returns only once that
  fault was consumed, so its outcome reaches the worker while it is
  unverified; the implementer confirms which Store operation the route read
  uses and that nothing else consumes the fault). The slot settles
  `completed` with the task's value soon after the Run goes live, far before
  the slot's deadline, and the wake answers `:woken`.
- **Negative controls, recorded and reverted:** (a) remove the start-deadline
  timer: the hung-`spec` test fails; (b) remove the `:starting` clause of
  `admit_reap/4`: the reap test gets `{:error, :not_running}`; (c) let
  `{:durable_unit_input, ...}` bypass the hold while unverified: the held
  local outcome test fails (the slot stays `:running`).
- All existing run-host tests pass, including the held-`spec` handover test
  (`run_host_test.exs`, "inherited") and the claim-confirmation tests.
- `README.md`, `piece.json` and the index rows are updated and consistent;
  the "Consumer callbacks" section lists every function named in item 4.
- Run `mix test pieces/assembly/run-host/test`,
  `mix check --piece "$(git merge-base origin/main HEAD)"` and
  `git diff --check`; report the commands and exit codes. Concurrency,
  leases and durable state: local small gate, full independent review, green
  exact-head hosted `check-piece` and the automated review pass (or its
  authorized replacement) before the merge queue.
