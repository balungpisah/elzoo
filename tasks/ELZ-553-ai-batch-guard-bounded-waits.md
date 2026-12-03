# ELZ-553 — integration/ai-batch: the provider-call guard commits only to a guard that identified itself and watches the callback through a monitor, so no call waits past its bounds, and a result behind the stop is kept

- Dependencies: ELZ-480

Closes #1340.

ELZ-480 is merged (pull request #1188). No other open task changes
`pieces/integration/ai-batch/**` before this one: ELZ-513 (issue #1237)
changes the same files and follows this task (its Dependencies line names
this task). ELZ-478 (pull request #1184) makes the same repair in
`integration/ai-embedding`; this task does not touch that Piece.

## Outcome and scope

A repair of the ready Piece `integration/ai-batch`, under the same Piece ID,
in `pieces/integration/ai-batch/**`, with its `entries` row in
`docs/plans/release-plan.json` and the generated index files. One Piece
directory, no other shared path. The `piece.json` `contract` is unchanged:
the README already promises that each provider call ends at
`total_timeout_ms`, and this task makes the code keep that promise in the two
cases of #1340. One output changes in a race (rule 4): a result that the
callback sent before the kill ended it is no longer reported as a timeout.
The README's `## Changes` names it.

Facts checked on `main` at `db6fc7bd`. Confirm each when you start; if one
differs in substance, stop and ask.

- `pieces/integration/ai-batch/lib/elzoo/ai_batch.ex`:
  - `bounded/2` (line 593) is the one guard of the four provider calls:
    `status/2` (line 445), `results/4` (line 494), and the submit and cancel
    writes in `lib/elzoo/ai_batch/adapter.ex` (lines 220 and 367).
  - After the bound it sends `{ref, :stop}` to the guard and calls
    `await_down/1` (line 704), a `receive` of the guard's `:DOWN` with no
    `after`.
  - `start_guard/4` (lines 632-643) takes `{:ok, guard}` from `start_child`
    as the guard when `guard` is a pid other than the caller, monitors it and
    sends it `{ref, :go}` (line 638). Nothing checks that `guard` is the
    process that runs the guard function.
  - `run/6` (lines 742-782) starts the callback's process with `spawn_link/1`.
    On `{^ref, :result, result}` it waits for `{:EXIT, ^call, _}` with no
    `after` (lines 761-762) before it forwards the result. On
    `{^ref, :stop}` (lines 770-771) it calls `stop/1` and ends without
    looking for a result behind the stop. `stop/1` (lines 784-790) kills the
    callback's process and waits for the same `:EXIT` with no `after`.
  - The guard under a supervisor waits up to `@go_wait_ms` 5,000 (line 712)
    for `{ref, :go}`.
- #1340 reproduces both cases with a throwaway probe: P1 (a stand-in
  `Task.Supervisor` that starts the real guard and replies `{:ok, other}`)
  and P2 (a callback that unlinks itself from the guard and returns, with
  and without `call_supervisor`) each give no reply after 5,000 ms with
  `total_timeout_ms` 1,000.
- The README mechanism list (lines 62-142) states "the guard waits for its
  `:EXIT`" (lines 110, 121, 134) and "acts only on ... its callback's
  process's `:EXIT`" (lines 136-137). `piece.json` `limits` (line 30) and
  the test `evidence` claim (line 66) say the same, and the limit says that
  a `start_child` reply of `{:ok, pid}` of another process is taken as the
  guard.
- Tests B24 (single start) and B30 (a reply that is not `{:ok, pid}` of
  another process) in `test/elzoo/ai_batch_deadline_test.exs` cover the
  start edges that exist today.

## The rules

The mechanism is the one that ELZ-478 adopts for `integration/ai-embedding`
on pull request #1184, so that ELZ-513 later replaces both guards the same
way. If #1184 has merged when you start, read its mechanism; if it differs in
substance from the rules below, stop and ask. If it has not merged, build to
the rules below.

1. **The guard identifies itself before the go.** A guard started under a
   supervisor sends `{ref, :ready, self()}` to the caller as its first act,
   before it waits for the go. Only the real guard can send it: `ref`
   reaches only the function given to `start_child`.
   - The caller commits only when the pid of the `{:ok, pid}` reply is the
     pid that identified itself, and only within `total_timeout_ms`. This
     wait is a bound of the start, apart from the call's own bound. Then it
     monitors that pid and sends it `{ref, :go}`.
   - A reply that is not `{:ok, pid}` of a process other than the caller
     takes the fallback at once, without this wait, as today (B30).
   - A missing or foreign identification is the fallback. No go was sent to
     anyone and no callback ran for that attempt. The fallback guard, with a
     new `ref`, makes the only call.
     - A guard that identified itself while the reply named another process
       is sent `{ref, :stop}`, a message.
     - A process that the reply named but that did not identify itself gets
       no message and no signal from the caller.
     - After a `start_child` that exits or is refused, nothing is sent: the
       guard ends by its supervisor's `:EXIT`, the caller's `:DOWN` or the
       end of the 5,000 ms go wait, as today (B24).
   - `ref` is an alias of the caller (`Process.alias/0`), new for each
     attempt. Every message of the guard to the caller goes to that alias.
     The caller removes the alias when it abandons the attempt and when the
     call ends, and drops any message tagged with that `ref` already in its
     mailbox. So a late `:ready`, result or crash report of an abandoned or
     ended attempt leaves nothing in the caller's mailbox.
   - While the guard waits for the go, `{ref, :stop}` also ends it normally,
     without starting the callback's process.
   - A guard started with `spawn_monitor/1` needs no identification and no
     go: `spawn_monitor/1` returns its own pid.
2. **The guard watches the callback through a monitor.**
   - The guard starts the callback's process linked to the guard only and
     monitored by it from its spawn: `Process.spawn/2` with
     `[:link, :monitor]`.
   - It learns that the process ended only from that monitor's `:DOWN`,
     which the callback cannot remove. It no longer waits for an `:EXIT`,
     which an unlink removes. The link stays, so the callback's process
     still ends when the guard ends (B11, B20).
   - On a result, the guard waits for the `:DOWN`, then forwards the
     result. An early end of the callback's process with no result is its
     `:DOWN`, reported as a crash.
   - The guard ignores an `:EXIT` of its callback's process, as it ignores
     other trappable exit signals. It still acts on an `:EXIT` from its own
     supervisor.
3. **The guard's stop is bounded by the kill alone.**
   - On the caller's stop, on the caller's `:DOWN` and on its supervisor's
     `:EXIT`, the guard kills the callback's process with `:kill` and waits
     for that monitor's `:DOWN`.
   - A kill cannot be trapped, and the monitor cannot be removed by the
     callback, so this wait ends once the kill takes. It does not depend on
     anything that the callback does.
   - The caller's wait for the guard's `:DOWN` after its stop therefore ends
     too. The guard is the pid that identified itself, or one that
     `spawn_monitor/1` returned.
4. **A result behind the stop is forwarded.** This fault is not reported in
   #1340. The review of the same guard in `integration/ai-embedding` (pull
   request #1184) found it, and the ai-batch guard has it too. Today `run/6`
   reads `{ref, :stop}`, kills the callback's process and ends. A result
   that the callback sent before the kill ended it, but that sits behind the
   stop in the guard's mailbox, is dropped, and the call is reported as a
   timeout although the provider answered.
   - Rule: after the kill and the `:DOWN` of the callback's process, the
     guard takes a `{ref, :result, result}` that is already in its mailbox
     and forwards it to the caller before it ends. The callback's message
     was sent before the callback ended, so it arrives before that
     process's `:DOWN`.
   - The caller takes it after the guard's `:DOWN` through `after_stop/1`,
     unchanged. A result gives the normal result, and a crash report gives
     a crash.
   - Only a result that the callback sent before the kill ended it counts.
     Without one, the call is an overrun, as today.
   - The same holds when the guard is stopped by the caller's `:DOWN` or by
     its supervisor's `:EXIT`, but there no caller takes the result, so
     nothing is forwarded.
5. **Nothing else changes.** All of these stay as ELZ-480 merged them:
   - the outcomes of an overrun, a crash and a result;
   - `after_stop/1`;
   - the fallback cases;
   - the supervisor guarantee;
   - the go wait;
   - the caller's clean mailbox, links and trap-exit flag.

## The documents

- README mechanism list:
  - "the guard waits for its `:EXIT`" becomes "the guard waits for its
    monitor's `:DOWN`" in each place (callback returns; bound runs out;
    named supervisor stops).
  - "acts only on ... its callback's process's `:EXIT`" becomes "its
    callback's process's `:DOWN`".
  - "the guard sees `{:EXIT, pid, _}` and reports a crash" becomes "sees its
    `:DOWN`".
  - "starts the callback's process with `spawn_link/1`" becomes "with
    `Process.spawn/2` and `[:link, :monitor]`".
  - The single-commit item gains rule 1.
  - The "bound runs out" item gains rule 4: a result that the callback sent
    before the kill ended it, found behind the stop, is forwarded and taken.
  - The fallback item replaces "returns anything but `{:ok, pid}` of a
    process other than the caller" with that, or a reply whose pid did not
    identify itself within `total_timeout_ms`.
- README Limits:
  - "a process that claims its `$initial_call` and never answers delays the
    caller without bound" stays: the `start_child` call itself is not
    bounded.
  - Add: a reply that names a process that does not identify itself delays
    the call by at most `total_timeout_ms` before the fallback.
- README `## Changes`: a new entry above ELZ-480's, marked breaking,
  because one output changes in a race:

  > ELZ-553 (#1340, breaking): a provider call no longer waits past its
  > bounds when a `call_supervisor` target replies with the pid of a process
  > that is not the guard, or when a callback unlinks itself from the guard.
  > The guard identifies itself before the go and watches the callback
  > through a monitor. A reply naming another process now takes the
  > fallback, at most `total_timeout_ms` later. What breaks: a call whose
  > callback answered just as the bound ran out, before the guard's kill
  > ended it, now gives that answer (for a submit, `{:submitted, …}`)
  > instead of the timeout (`{:unknown, :timeout, %{orphans: []}}` for a
  > submit, `{:unknown, :timeout}` for a cancel, `{:error, :timeout}` for a
  > read). How to move:
  > nothing. A host that already treats a timeout as unknown keeps working,
  > and it now gets the answer in that race.

- `piece.json`:
  - `limits` (line 30) follows the README text;
  - the test `evidence` claim (line 66) names the new scenarios;
  - the OTP upstream claim (line 90) adds monitors and `Process.alias/0`;
  - `contract` is unchanged.
- Index files, in the last commit (AGENTS.md section 3):
  - the `entries` row of `integration/ai-batch` in
    `docs/plans/release-plan.json`: `manifest_sha256` of the new
    `piece.json`; `job` and the other fields are kept;
  - then `mix elzoo.ledger` and `python3 scripts/check-roadmap.py --write`,
    which update `LEDGER.md`, `docs/plans/views.md` and
    `docs/plans/dependencies.mmd`.

Paths: `pieces/integration/ai-batch/**`; its `entries` row in
`docs/plans/release-plan.json`; `LEDGER.md`, `docs/plans/views.md`,
`docs/plans/dependencies.mmd` (generated).

## Acceptance

All new tests go in `test/elzoo/ai_batch_deadline_test.exs`. They use the
test helper's scripted provider, with `receive_timeout_ms` 1,000 and
`total_timeout_ms` 1,000 unless a test states otherwise. Each one runs the
operation in a `Task` and takes `Task.yield(task, bound) ||
Task.shutdown(task, :brutal_kill)`. A missing reply is a failed assertion at
that bound. So a control that restores a present wait fails the test by the
test's own bound and never hangs the suite. No test sleeps, except where the
bound itself is the thing waited for.

1. **`start_reply_names_another_process`** (#1340 P1).
   - Setup: `call_supervisor` names a stand-in that sets `$initial_call` to
     `{:supervisor, Task.Supervisor, 1}`. It answers
     `{:start_task, args, _, _}` with `apply(Task.Supervised, :start_link,
     args)` (the real guard; it reports the child's pid to the test) and
     replies `{:ok, other}`. `other` is an unrelated live process that the
     test owns and that reports every message it receives.
   - Run `status/2`.
   - It returns within `total_timeout_ms` + 1,000 ms with the read's normal
     result.
   - The provider's `status` callback ran exactly once, in a guard started
     with `spawn_monitor/1`.
   - `other` is alive and received no message.
   - The real guard has ended without running the callback, within
     1,000 ms of the return. The test monitors it before the call, and its
     `:DOWN` arrives before its 5,000 ms go wait could end it.
   - The reading `Task` has no message and no monitor left when it returns.
2. **`start_reply_never_identified`**.
   - Setup: the same stand-in, but it starts no child and replies
     `{:ok, other}`.
   - `status/2` returns within 2 × `total_timeout_ms` + 1,000 ms with the
     read's normal result. That is the start's bound, then the call.
   - It does not return before `total_timeout_ms`, so the wait for the
     identification is bounded, not skipped.
   - The callback ran exactly once.
   - `other` received no message.
3. **`provider_unlinks_itself`** (#1340 P2).
   - Setup: a `status` callback reports `self()` to the test, calls
     `Process.unlink/1` on each of its links and returns `{:ok, :ending}`.
   - Run it without `call_supervisor`, and with `call_supervisor` naming a
     live `Task.Supervisor`.
   - In both forms, `status/2` returns within `total_timeout_ms` +
     1,000 ms with exactly `{:ok, %{state: :ending}}`.
   - The callback ran exactly once.
   - The reported process is dead at return.
   - The reading `Task` has no message and no monitor left.
   - With the option, `Task.Supervisor.children(sup) == []`.
   - Also run one cancel write in each form with the same unlinking
     `cancel` callback. It delivers its normal outcome within the same
     bound.
4. **`unlinked_then_stalls`**.
   - Setup: a `status` callback unlinks itself as in 3, then blocks
     forever. Run it in both forms.
   - `status/2` returns `{:error, :timeout}` within `total_timeout_ms` +
     1,000 ms.
   - The reported process is dead at return: the guard's stop killed it and
     saw its `:DOWN`.
5. **`late_message_of_abandoned_attempt`**.
   - Setup: a stand-in as in 1 first replies `{:error, :refused}`, which
     takes the fallback at once. Only then does it start the real guard
     with `apply(Task.Supervised, :start_link, args)`. That guard sends
     its `{ref, :ready, self()}` to an attempt that the caller has already
     abandoned.
   - The read runs in a process that stays alive after `status/2` returns.
     It waits until the test has seen the real guard in status `:waiting`
     (its identification is sent), and then reports
     `Process.info(self(), :messages)` and `Process.info(self(), :monitors)`.
   - The read gives its normal result, and the callback ran exactly once.
   - Both lists are empty.
   - The real guard has ended without running the callback, at the latest
     once the reading process ends.
6. **`result_behind_the_stop`**, through the real bounded call.
   - Setup: a `status` callback reports itself and its guard, then waits
     for `:go` from the test. The bounds are `receive_timeout_ms` 1,000 and
     `total_timeout_ms` 1,000. Run it once without `call_supervisor` and
     once with it naming a live `Task.Supervisor`.
   - Suspend the guard with `:erlang.suspend_process/1`. Wait until the
     guard's message queue holds the caller's stop. Read it with
     `Process.info(guard, :messages)`, polled under the test's bound.
   - Then send the callback `:go`. It sends its result, which queues behind
     the stop, and ends. Then resume the guard.
   - `status/2` returns the read's normal result, not `{:error, :timeout}`,
     within `total_timeout_ms` + 2,000 ms.
   - The callback ran exactly once. The reading process has no message and
     no monitor left.
   - Also run one cancel write in the default form, the same way. It
     delivers its normal outcome, not `{:unknown, :timeout}`.
7. **No regression.** The existing tests of the Piece pass unchanged, B1-B30
   included: `mix test pieces/integration/ai-batch/test` exits 0, and so do
   the tests of `integration/ai-batch-anthropic`.
8. **Negative controls.** Each control is a temporary edit of
   `lib/elzoo/ai_batch.ex`, run and then reverted. Record each command, the
   failing assertion and the exit code in the pull request body.
   - **C1.** The caller takes the pid of `{:ok, pid}` as the guard without
     waiting for the identification (today's `start_guard/4`). Then 1 fails
     at its bound, and `other` receives the go.
   - **C2.** The caller waits for the identification with no bound. Then 2
     fails at its bound.
   - **C3.** The guard waits for `{:EXIT, ^call, _}` instead of the
     monitor's `:DOWN` after a result (today's `run/6`). Then 3 fails at its
     bound in both forms.
   - **C4.** `stop/1` waits for `{:EXIT, ^call, _}` instead of the `:DOWN`.
     Then 4 fails at its bound in both forms.
   - **C5.** The caller does not remove the alias of an abandoned attempt.
     Then 5 fails.
   - **C6.** The guard ends after the kill without looking for a result
     behind the stop (today's `run/6`). Then 6 fails: the read is
     `{:error, :timeout}` and the cancel is `{:unknown, :timeout}`.
   - **C7.** The caller does not send `{ref, :stop}` to a guard that
     identified itself while the reply named another process. Then 1 fails:
     the real guard is still alive 1,000 ms after the return.
9. **Evidence and review.**
   - Run `mix test pieces/integration/ai-batch/test`,
     `mix test pieces/integration/ai-batch-anthropic/test` and
     `git diff --check` locally, and record each with its exit code.
   - The exact-head hosted `check-piece` run is the small-gate evidence
     (AGENTS.md section 5): record `Local gate: hosted check-piece <run ID>`.
   - The Piece has the weights of section 5: unknown outcomes and
     concurrency at an external-effect boundary. So it gets the full
     independent review of section 6, and the automated review pass or its
     authorized replacement, before the merge queue.

## Limits

- The `start_child` call to a `call_supervisor` target is still not
  bounded. A target that claims the `Task.Supervisor` `$initial_call` and
  never answers still delays the caller without bound, as the README states
  today.
- A callback that traps exits and is suspended or stuck inside a NIF delays
  its kill. The guard's stop is bounded by the kill, not by a timer.
- No change of `integration/ai-embedding`, of `runtime/bounded-call` or of
  ELZ-513's design. ELZ-513 replaces this guard and keeps these cases as
  regression tests of its adoption.
- A result that the callback sends after the kill has ended it cannot exist.
  A result still being produced when the kill lands is lost, and the call
  is an overrun, as ELZ-480 states.
- A callback that unlinks itself from the guard keeps running if it
  outlives a guard killed with `:kill`, which the guard cannot trap. Only
  the guard's own stop kills it. The guard's stop, the caller's `:DOWN` and
  the supervisor's `:EXIT` still kill it, as rules 3 and 4 say.
