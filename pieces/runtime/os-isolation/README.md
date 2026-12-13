# runtime/os-isolation

`Elzoo.OsProcess` runs one external OS command per request with bounded
concurrency, an absolute deadline and group-scoped termination. The command is
spawned, grouped, timed, signalled and reaped by **erlexec**'s port
program (BSD-2-Clause); Elzoo owns admission, the bounded queue, the deadline
conversion, the output bound, the group observation and the result schema.
**The Adapter never sends a signal itself.** Apache-2.0 for the Elzoo source.

Not security isolation: no sandbox, container, seccomp, path confinement or
network isolation. No shell parsing: the executable path and arguments are
passed as `argv`. Caller composition: supervise the instance in your own tree
(`runtime/supervision`), declare the Effect at your boundary (`core/effect`);
the `integration/agent-runner` task records the exact Claude Code CLI and
Codex CLI versions that run behind this boundary.

## Interface

```elixir
{:ok, sup} = Elzoo.OsProcess.start_link(max_concurrent: 2, queue_limit: 4, queue_timeout_ms: 5_000)
{:ok, ref} = Elzoo.OsProcess.submit(sup, %{executable: "/bin/sh", args: ["-c", "echo hi"],
                                             cwd: nil, env: %{inherit: ["HOME"], set: [{"KEEP", "yes"}]}},
                                   deadline_unix_ms: System.os_time(:millisecond) + 10_000)
receive do {Elzoo.OsProcess, ^ref, result} -> result end
{:ok, result} = Elzoo.OsProcess.run(sup, spec, max_run_ms: 5_000)          # submit + await (bound derived from the request)
{:ok, :requested} = Elzoo.OsProcess.cancel(sup, ref)                        # acceptance, not application
%{status: _, os_pid: _, owner: _} = Elzoo.OsProcess.info(sup, ref)
{:ok, delivery_result, result} = Elzoo.OsProcess.to_delivery_result(result, %{"message_id" => "m"})
```

Needs: the erlexec package (its port program is built from the pinned
Hex package source with `REBUILD_ERLEXEC=1` and the host C++ toolchain, and
found through `:code.priv_dir(:erlexec)`), the host `pgrep` and `id` utilities,
the executable path and version declared by the caller, a working directory and
an explicit environment allowlist. `start_link/1` starts the erlexec application
when it is not running (`Elzoo.OsProcess.Provider`). erlexec's port program
refuses to run as root without an effective user: when `id -u` reports 0 and
the consumer has not configured erlexec's `root`/`user` environment, the
provider is started with `root: true, user: provider_user` (default
`"nobody"`), so the port program and every child run as that unprivileged
user; when `SHELL` is unset it is set to `/bin/sh` for the VM, because the
port program requires it. Declare the dependency as `{:erlexec, "== <pinned version>",
runtime: false, system_env: [{"REBUILD_ERLEXEC", "1"}]}` (the generated install
guide `.elzoo/install/<key>.md` gives the exact line) so it builds from the
locked Hex source (avoiding incompatible precompiled Linux binaries) and is not
started before the Piece can configure it, or start and configure erlexec
yourself: a consumer that already configured or started erlexec keeps its
configuration, and the Piece then uses it as is. `cwd: nil` inherits the VM's
working
directory. The child's environment is `set` plus the
`inherit` names present in the VM environment; everything else is unset. A
name in `inherit` or `set` is non-empty UTF-8 without `=` or NUL. The
child's stdin is `/dev/null`. stdout and stderr are merged into `output` in
arrival order, bounded by `max_output_bytes` (`truncated: true` beyond it).

`run/3` waits `queue_timeout_ms + run limit + grace + observation + 5 s`
(`bounds/1` exposes the instance values); `await_ms` (`:infinity` or an
integer of 0..4_294_967_295 milliseconds, checked before the submit, else
`{:error, {:invalid_spec, :await_ms}}` with no command dispatched) ends the wait
early, cancels the run (acceptance only) and returns `{:error, {:no_result,
ref}}`; the late result message still arrives, except when the owner is
killed between retiring its registry row and sending the result (the declared
residual under "If an owner dies" in [Processes](#processes)). `cancel/2` returns
`{:ok, :requested}` once and `{:ok, :already_requested}` for a repeated cancel
of a running run; `{:error, :already_exited}` only once a provider exit report
confirms that the leader has exited (the provider can no longer stop the group;
the result then reports what remains, `completed` or `unknown{group_alive}`);
`{:error, :exit_unconfirmed}` if the provider closed or did not report an exit,
so the Adapter cannot say that the leader exited or rely on the provider to
stop it. Acceptance is not application: if the
leader exits before the owner handles an accepted cancel, the result reports
what happened; it never waits for the owner (an owner inside `exec:run`
handles the request as soon as the provider has returned the OS pid, then asks
the provider to stop the group). A queued run is settled at once by its cancellation
(`rejected{cancelled}`); a repeated cancel of one of the last 1024 refs so
settled answers `{:ok, :already_requested}` (it acknowledges the duplicate
request, not a run that is still alive). Every other finished or foreign ref
gets `{:error, :unknown_run}`. A slot stands for a running OS command: after an owner death it is
released only when the Adapter has observed the group empty or the observation
bound passed, so `max_concurrent` holds during the provider's grace; the
registry row of such a run stays (marked as observing) until that observation
ends, so a restarted Adapter still counts the slot and does not notify twice.

Config (construction, no hot update): `max_concurrent`, `queue_limit`,
`queue_timeout_ms`, `grace_s` (provider wait between SIGTERM and SIGKILL,
default 2), `observe_timeout_ms` (default 3000), `max_output_bytes` (default
1 MiB), `pgrep_path`, `now_unix_ms`, `name`. Per call: `deadline_unix_ms`
and/or `max_run_ms` (at least one; the earlier wins), `cwd`, `env`, `request`
(`message_id`, `correlation_id`, `attempt_id` echoed into the delivery result).

## Deadline

The absolute deadline is converted once at admission to a monotonic target.
A request whose deadline has passed is `expired`. In the queue, the timer is
`min(queue_timeout_ms, time to target)`; firing at or after the target gives
`expired`, before it `rejected{queue_timeout}`. At dispatch the remaining time
(capped by `max_run_ms`) is handed to the provider as its wall-clock watchdog,
so queue residence can only shorten a run, never restart its deadline.

## Results (Adapter result, atom keys)

| status | fields | when |
| --- | --- | --- |
| `completed` | `exit_code` (0..255, `128 + signal` for a self-ended child), `output`, `truncated`, `leftovers: :none \| :reaped`, `os_pid` | the leader exited and the group was observed empty afterwards |
| `rejected` | `reason: :queue_full \| :queue_timeout \| :spawn_failed \| :cancelled \| :adapter_stopped` | nothing was dispatched |
| `expired` | `deadline_unix_ms` | the deadline passed before dispatch |
| `terminated` | `cause: :deadline`, `stage: :term \| :kill`, … | **not produced with this provider**: erlexec reports the ending signal but not who sent it (see `signal_after_deadline`) |
| `unknown` | `reason`, `cause`, `os_pid`, `members`, `output`, `truncated`, `exit_code` | see below |

No stage is ever derived from timing or from a request the Adapter made. A
SIGTERM or SIGKILL status reported before the deadline instant (taken before
`exec:run`, so the provider's watchdog cannot have fired yet) cannot be the
provider's and is `completed{exit_code: 128 + signal}`. One reported at or after
that instant may be the provider's watchdog or the command's own or another
actor's signal; erlexec does not say which, so the result is
`unknown{reason: :signal_after_deadline, signal: :sigterm | :sigkill}` with the
group's `members` observed afterwards. The reported `signal` is an observation,
not a stage: with SIGTERM ignored it is `:sigkill`, never `:sigterm`.
`unknown` reasons: `signal_after_deadline` (above), `provider_masked_stop` (an explicit `cancel/2` or the
submitter's death made the provider stop the group; erlexec masks the ending
signal on that path, so a caller that needs a distinguished cancel outcome must
observe the group itself), `owner_exit` / `owner_exit_before_registration`
(the owning BEAM process died; the provider stopped the group through its
link; the Adapter observed `members`), `group_alive` (members still listed at
the observation bound, including a member that ignores SIGTERM after the
leader exited), `observation_failed` (`pgrep` failed twice),
`no_exit_notification` (the provider did not report within deadline + grace +
observation), `port_closed` (the provider's port program died; the child is
orphaned and its `members` are reported). `unknown` never establishes cleanup:
inspect or reconcile; do not retry blindly.

Pre-dispatch validation: absolute path to an existing regular file with an
execute bit, and an existing `cwd`; otherwise `rejected{spawn_failed}`. An exec
failure after that validation (file replaced, loader or interpreter error) is
reported by the provider as exit status 1 and appears as
`completed{exit_code: 1}`: a declared residual.

## Delivery mapping (core/envelope)

`to_delivery_result/2` returns `{:ok, map, result}`: the map is an exact
version-1 delivery result validated by `Elzoo.Envelope.validate_result/1`; the
Adapter result is the paired sidecar carrying stage and members.

| Adapter result | outcome / dispatch | error_class or value |
| --- | --- | --- |
| `completed` | completed / dispatched | `value` `%{"exit_code", "output", "truncated"}`, schema `elzoo/os-process-completed` v1 |
| `rejected{queue_full \| queue_timeout \| adapter_stopped}` | rejected / not_dispatched | `unavailable` |
| `rejected{spawn_failed \| cancelled}` | rejected / not_dispatched | `permanent` |
| `expired` | timed_out / not_dispatched | `unclassified` |
| `terminated` | timed_out / dispatched | `unclassified` |
| `unknown` | unknown / dispatched | `unclassified` |

## Processes

One supervisor per instance owns an ETS registry of runs (`ref → owner,
submitter, os_pid, status`), a `DynamicSupervisor` of owners and the Adapter
GenServer. The Adapter admits (slots by `Elzoo.Backpressure`, zero-queue
counter; the FIFO is Adapter policy), queues and dispatches. Each run has one
owner GenServer that writes its registry row, calls `exec:run` with
`[{group, 0}, kill_group, link, stdout, stderr, {timeout, remaining},
{kill_timeout, grace_s}, {env, [clear | allowlist]}, {cd, cwd}]`, monitors the
provider proxy, accumulates output, observes the group with `pgrep -g` after
the exit notification and replies to the submitter itself. With `link`, erlexec
produces no synthetic `'DOWN'`; the proxy's exit reason (`normal`,
`{exit_status, S}`, `port_closed`) arrives through the link and the monitor
after all output messages. If an owner dies, the provider stops the group
through the link and the Adapter reports `unknown{owner_exit}` after its own
observation, unless the owner had already retired its registry row as finished,
the step immediately before it sends the result: an owner killed after the send
gives only that result, and one killed between the two steps gives none, so the
caller's `run/3` wait ends with `{:error, {:no_result, ref}}` (a declared
residual); if the Adapter stops or crashes, running owners finish and reply,
each queued request that it did not hand to an owner gets `rejected{adapter_stopped}`
(nothing was dispatched; the Adapter traps exits so that its stop answers its queue;
a dispatch whose call to the owners' supervisor exits stops the Adapter with its current
state, so a request that the same step already answered is not answered again; the
Adapter finds that supervisor once after its start, never during a dispatch),
and the restarted Adapter rebuilds its slots from the registry. A killed Adapter
answers nothing for its queued requests (declared residual), so a `run/3` with
`await_ms: :infinity` then waits without end. An observer of a dead owner starts on
the Adapter's start signal, or when that Adapter ends first: with its registry row
written it starts and the restarted Adapter counts it (and sends the signal again);
without the row it ends, and the restarted Adapter observes the group from the
owner's row. The instance supervisor is `:rest_for_one`: if the `DynamicSupervisor`
of owners dies, its owners end with it (the provider stops their groups) and the
Adapter restarts after it, as when the Adapter dies, and reports each such run
`unknown{owner_exit}` after its observation. If the VM exits, the port program's `finalize` stops every child.

## Transition table and tests

| Row | Transition | Caller receives |
| --- | --- | --- |
| T1 | malformed spec or option | `{:error, {:invalid_spec, field}}` |
| T2/T8 | deadline passed at admission or dispatch | `expired` |
| T3/T4/T5 | queue full / queue timer / deadline while queued | `rejected{queue_full}` / `rejected{queue_timeout}` / `expired` |
| T6/T7 | submitter dies queued / cancel queued | dropped / `rejected{cancelled}` |
| T9 | validation fails | `rejected{spawn_failed}` |
| T11/T12/T13/T13b | leader exits: no members / members reaped by at-exit TERM / members survive the observation bound / TERM-ignoring member reaped by at-exit SIGKILL escalation after `kill_timeout` | `completed{leftovers: :none}` / `completed{leftovers: :reaped}` / `unknown{group_alive}` / `completed{leftovers: :reaped}` |
| T14/T15/T16 | deadline: SIGTERM honoured / ignored / with a member | `unknown{signal_after_deadline, signal: :sigterm}` / `… signal: :sigkill` / `unknown{signal_after_deadline}`; group observed empty |
| B1 | the command signals itself after the deadline | `unknown{signal_after_deadline}` (indistinguishable from the provider) |
| T8/T30 | deadline passes while the slot frees / late timer after settlement | `expired` / ignored |
| T10 | the provider refuses the request before fork | `rejected{spawn_failed}`, no child |
| R2 | cancel or submitter death while `exec:run` is in progress | `unknown{provider_masked_stop}` / group stopped |
| T17/T18/T19 | cancel / duplicate cancel / submitter dies running | `unknown{provider_masked_stop}` / `{:ok, :already_requested}` / dropped |
| T20 | provider stops reporting | `unknown{no_exit_notification}` |
| T21a/T21b | owner dies before / after `os_pid` is recorded | `unknown{owner_exit_before_registration}` / `unknown{owner_exit}` |
| T22/T23 | Adapter dies / Adapter and owner die | result still delivered, slots rebuilt / group stopped by the provider |
| T31/T32 | Adapter stops with queued requests / Adapter killed between an observer's row and its start signal, or before the row | `rejected{adapter_stopped}` once for each queued request / `unknown{owner_exit}` once, slot released |
| T24/T25 | provider application stops / port program killed | group stopped and `unknown{port_closed}` / `unknown{port_closed, members}` with the orphan |
| T26 | `pgrep` fails | `unknown{observation_failed}` |
| T27/T28 | output bound / environment allowlist and cwd | `truncated: true` / only allowlisted names |
| T29 | descendant leaves the group | residual: alive, not a member |
| C1/C2/C3 | SIGTERM ignored / observation tool lies / natural exit in grace | reported `signal: :sigkill` / Adapter reports its observation / `completed` |

Grounding: tests over the rows above with real `/bin/sh` processes and the
fixture `test/elzoo/os_process_fixture.sh`; group emptiness asserted by the
test's own `pgrep -g`; the delivery rows validated by
`Elzoo.Envelope.validate_result/1`. Upstream: erlexec documented
options and the pinned observations named in `piece.json`; Elixir/OTP process
semantics. No Cure proof is claimed. Observations are finite and taken on
macOS and Ubuntu; no cross-platform or universal-cleanup claim.

## Changes

- **2026-12-13 (breaking):** Request checks before dispatch and a supervisor that restarts
  the Adapter with its owners' supervisor:
  - `env.inherit` names follow the rule of `env.set` names (non-empty UTF-8 without `=`
    or NUL). Before, such a name (for example `"A=B"` or `""`) was accepted at submit and
    then crashed the run's Owner; now the submit returns `{:error, {:invalid_spec, :env}}`.
  - `run/3` checks `await_ms` before the submit. Before, an invalid value (a negative,
    too large or non-integer value other than `:infinity`) dispatched the command and then
    raised in the wait; now `run/3` returns `{:error, {:invalid_spec, :await_ms}}` and
    dispatches nothing. An explicit `await_ms: nil` now waits the derived bound.
  - The instance supervisor is `:rest_for_one` (before `:one_for_one`): a restart of the
    owners' `DynamicSupervisor` also restarts the Adapter, so a submit after it starts a run
    (before, the Adapter kept the dead supervisor's pid and crashed on that submit); requests
    queued in the Adapter then end as when the Adapter dies.
  - A request queued in the Adapter when the Adapter stops or crashes now gets
    `rejected{adapter_stopped}` (`rejected` / `not_dispatched`, error class
    `unavailable`); before, it got no answer, and a `run/3` with `await_ms: :infinity`
    waited without end. The `rejected` reasons gain `:adapter_stopped`.
  - An observer of a dead owner whose Adapter was killed before it sent the start
    signal now starts (or ends, if its row was not written); before, it waited without
    end, the run got no result and its slot was never released.
  To move: send valid names and `await_ms` values; handle the `:invalid_spec` errors
  and the `rejected` reason `:adapter_stopped` (safe to submit again: nothing ran).

- **2026-12-10 (breaking):** Hardened request validation, secret redaction, monitor isolation,
  and deadline attribution:
  - `Result.validate_request/2` now enforces valid UTF-8 (`String.valid?/1`) on both names and
    values of `env.set`, returning `{:error, {:invalid_spec, :env}}` instead of raising during
    child spawn.
  - `Owner` and `Adapter` implement `GenServer.format_status/1` to redact `args`, `env`, and
    captured `output` from `:sys.get_status/1` and crash reports.
  - `Adapter` and `Owner` pin exact monitor references on `:DOWN` messages so stale or
    unrelated `:DOWN` notifications cannot cancel runs or release capacity.
  - `Owner` stamps `terminated_at` upon receiving the child exit before `:observe` (`pgrep`)
    polling begins, preventing observation latency from misclassifying pre-deadline signals as
    `:signal_after_deadline`.
