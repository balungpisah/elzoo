# ELZ-503 — assembly/run-host: the held transcript-read test checks the keep-alive's touches and the declared outcome, not the host's scheduling

- Dependencies: ELZ-483, ELZ-500

It depends on ELZ-500 only because both change files of `assembly/run-host`
(the same Piece directory); it uses nothing that ELZ-500 adds.

Defect #1204. A repair of the ready Piece `assembly/run-host` under the same
Piece ID. It changes a test, and the `piece.json` test claim and the README
sentence that describe that test. So it is not the test-only one-PR path. It
depends on ELZ-483 (pull request #1196) only because both change `piece.json`
and `README.md`. Contract unchanged. The PR closes #1204.

## Outcome and scope

Facts checked on `main` at `ac5701ff`. Confirm each when you start, after
ELZ-483 has merged (it adds lines to `runner.ex` and the README: confirm the
code that a number names, not the number). If one differs, stop and ask.

- **The test.** "a transcript read that holds the worker past idle_ms while a
  call is in flight: ..." (`test/elzoo/run_host_ai_test.exs` line 559) runs a
  host with `idle_ms: 300` (line 562). It holds the worker's transcript read in
  the suspended engine, sleeps 1.5 s, and then asserts:
  - `[{^unit, _}] = Registry.lookup(units, "unit/held-read")` (line 586);
  - the Run ends `:completed`;
  - `settlements(...) == [%{outcome: "completed"}]`.
- **The keep-alive.** `Elzoo.RunHost.Runner.keep_alive/4`
  (`lib/elzoo/run_host/runner.ex` 629-648) calls `DynamicUnits.start(directory, unit)`
  every `max(div(idle_ms, 4), 1)` ms while `:in_flight` is true. The call is
  synchronous.
- **The directory's idle timer is real time.** `refresh/2` arms
  `{:idle, identity, generation, token}` at `now + idle_ms` when a touch is
  processed (`pieces/runtime/dynamic-units/lib/elzoo/dynamic_units.ex`
  321-329). `handle_info({:idle, ...})` sleeps the Unit when the token still
  matches (117-131).
- **The declared Limit.** README 1106-1109 and `piece.json` limits: "a
  directory busy for longer than three quarters of `idle_ms` ... can still let
  a Unit sleep under a call in flight, and its reopening settles that call
  `lost_outcome`."
- **Mechanism forced** by a temporary 400 ms `:erlang.suspend_process` of the
  Run's keep-alive during the held read (temporary edits, reverted):
  - the Unit slept and a new one was started (line 586 saw a new pid);
  - in a second forced run, `bot:m:1` settled once with outcome `"unknown"`
    and reason `"lost_outcome"`, and the Run ended `:failed`, as the Limit
    declares.
- **The real trigger is likely, not reproduced.** A keep-alive (or VM) stall
  of over 225 ms on a host at load 15 to 40 is likely. 40 of 40 unchanged runs
  passed on a quiet host.

## The repair

Make the test check the declared rule by traced events instead of by the
host's scheduling:

- **Trace** the directory's received messages with `:monotonic_timestamp`:
  the keep-alive's `DynamicUnits.start` calls for `"unit/held-read"` and the
  directory's `{:idle, ...}` messages. Also trace the Unit's exit. Take the
  keep-alive pid from `run(host, :held_read).pids.keep_alive`.
- **Hold the worker** for a fixed number of traced keep-alive touches, for
  example 20 (five idle periods' worth), not for `Process.sleep(1_500)`. Bound
  the hold at 10 s in total: a hold that does not reach 20 touches fails the
  test.
  Keep the assertion that the worker is held in the engine (the existing
  `eventually`).
- **The keep-alive's interval.** Trace the local calls of
  `Elzoo.RunHost.Runner.keep_alive/4` in the keep-alive process
  (`:erlang.trace_pattern({Elzoo.RunHost.Runner, :keep_alive, 4}, true, [:local])`),
  and assert that every traced call carries
  `interval == max(div(idle_ms, 4), 1)` (`runner.ex` 630, 641).
  - This checks the declared rule without depending on scheduling.
  - The declared branch below then cannot hide a keep-alive that touches too
    rarely.
- **One of two branches**, and exactly one settlement of `bot:m:1`:
  - **the same Unit is still registered after the hold:** the Run ends
    `:completed` and the settlement is `completed`, as today;
  - **the declared branch:** the Unit's sleep is declared only if the traced
    arrival of the `{:idle, ...}` that stopped it comes more than three
    quarters of `idle_ms` after the last traced touch before it. The
    settlement is then outcome `"unknown"` with reason `"lost_outcome"`, and
    the Run ends `:failed`, as the README declares. Any other outcome fails
    the test.
- **Text:** update the `piece.json` claim and README lines 823-826: "...
  holds the worker for 20 keep-alive touches with a call in flight. The
  keep-alive's interval is a quarter of idle_ms, and the Unit stays live and
  the call settles completed, unless the last touch before the Unit's sleep came more than
  three quarters of idle_ms before it, the declared limit, where the call
  settles lost_outcome."
- **Index row:** set the new `manifest_sha256` in the Piece's `entries` row of
  `docs/plans/release-plan.json` (keep its primary `job`), then regenerate the
  index files.

Paths: `pieces/assembly/run-host/test/elzoo/run_host_ai_test.exs`,
`pieces/assembly/run-host/piece.json`, `pieces/assembly/run-host/README.md`, the
Piece's `entries` row in `docs/plans/release-plan.json`, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

### Not in scope

No `lib/` change and no change of `idle_ms` in the test. A keep-alive that
cannot lose to a stall (for example a pin in `runtime/dynamic-units`) would be
a Contract change of two Pieces and needs its own task.

## Acceptance

1. **Base:** record that the temporary 400 ms keep-alive suspension fails at
   line 586.
2. **After the repair:** the same temporary suspension passes through the
   declared branch. The trace shows the `{:idle, ...}` more than three quarters
   of `idle_ms` after the last touch, and `bot:m:1` settles `"unknown"` /
   `"lost_outcome"` once. Record it, then revert it.
3. **Negative controls**, temporary edits that are reverted:
   a. `keep_alive/4` skips its `DynamicUnits.start` call: the test fails. It
      fails at the start input (`{:error, :delivery_unknown}`), because with no
      touch the Unit sleeps under it. This proves that a keep-alive that does not
      touch fails the test.
   b. `keep_alive/1` passes `idle_ms` instead of `idle_ms / 4` as the interval:
      the test fails, also at the start input, because the Unit sleeps under it.
      This proves that a keep-alive that touches too rarely fails the test. It
      does not reach the interval assertion.
   b'. `keep_alive/1` passes `max(div(idle_ms, 4), 1) + 1` (76 ms) as the
      interval: the Unit stays awake, and the test fails on the interval
      assertion. This proves that the assertion catches a wrong interval
      that the Unit's liveness alone would not catch.
4. `mix test pieces/assembly/run-host/test/elzoo/run_host_ai_test.exs:<line> --repeat-until-failure 50`
   (one launch) and `mix test pieces/assembly/run-host/test` exit 0 on the
   disposable PostgreSQL.
5. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one light review.

## What would show that this did not fix the report

The repair is for the forced mechanism. A hold that does not reach 20 touches
within 10 s under load would mean that the keep-alive itself is starved for
most of the hold. Report it with the traced touches. A Unit sleep less than
three quarters of `idle_ms` after the last traced touch, which fails the test,
would be a directory defect in `runtime/dynamic-units`.
