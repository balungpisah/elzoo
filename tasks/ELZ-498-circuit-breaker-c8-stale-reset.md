# ELZ-498 — delivery/circuit-breaker: C8 does not depend on a stale fuse reset timer

- Dependencies: none

Defect #1212 (it froze the merge queue on the `main` push run 46921189360).
This is a test-only repair of the ready Piece `delivery/circuit-breaker`. It is published as an ordinary task for a claimed worker (not the coordinator one-PR path). It changes
only `test/elzoo/circuit_breaker_test.exs`, a file that `piece.json` already
lists. It has no output Piece ID, and changes no Contract, `lib/`, `cure/`,
`examples/`, `README.md`, `piece.json` or index row. The PR closes #1212 and
the task issue.

## Outcome and scope

Facts checked on `main` at `ac5701ff`. Confirm each when you start. If one
differs, stop and ask.

- Every test in `pieces/delivery/circuit-breaker/test/elzoo/circuit_breaker_test.exs`
  starts its owner under one name, `@name :circuit_test_primary`, so it uses
  one fuse name, `@fuse {:elzoo_circuit_breaker, @name}` (lines 5-6). The
  `start/1` helper (lines 8-17) uses `cooldown_ms: 30`.
- The owner installs the fuse with `{{:standard, 0, 1_000}, {:reset, cooldown_ms}}`
  (`lib/elzoo/circuit_breaker.ex:100`). Its `terminate/2` calls `:fuse.remove/1`
  (`:602`).
- fuse 2.5.0: `fuse_server:handle_remove/2` deletes the fuse and does not
  cancel its reset timer. The timer message is `{reset, Name}`.
  `handle_reset(Name, _, timeout)` resets any melted fuse of that name whose own
  timer is set (`deps/fuse/src/fuse_server.erl` 230-245, 273-279, 344-346).
  So a fuse reinstalled under a name is reset by the timer of the fuse that was
  removed before it.
- `piece.json` limits already declare: "Fuse name-only reset messages are not
  generation-fenced; Elzoo local cooldown/probe guards supply only the declared
  local admission fence." Test C9 covers the guard.
- C6, C7 and C10 end with the circuit open and a 30 ms reset timer pending. C8
  (line 306) installs and melts under the same name within a few ms. In
  `eventually` it asserts `:fuse.ask(@fuse, :sync) == :blown` while
  `System.monotonic_time() - started < cooldown` (lines 311-328). A pending
  stale reset makes that `:ok`.
- C3 (line 60) has the same exposure in a narrower window. It melts under
  `@name` and asserts `:fuse.ask(@fuse, :sync) == :blown` straight after the
  melt (line 75). A stale reset from C6, C7 or C10, which run in random order,
  that arrives between the melt and the ask gives `:ok`. C3 also has a window
  of its own: its owner uses `cooldown_ms: 30` in real time, so a stall of
  more than 30 ms between the melt and the assertions at lines 75 and 82
  (`:blown` and `C.admit(owner) == {:refused, :open}`) lets the fuse's own
  reset timer fire and the local cooldown expire. No other test of the file
  asserts something that holds only while less than its real-time cooldown
  has passed (`status(owner).mode == :open` holds until an `admit`; C5, C9,
  C10 and C21 inject the clock).
- `circuit_lifecycle_test.exs` uses its own single name but never asserts
  `:blown` (it waits for `:ok` at lines 253 and 271), so it is not exposed. Reproduced on the unchanged base:
  `mix test pieces/delivery/circuit-breaker/test/elzoo/circuit_breaker_test.exs:239:306 --seed 0 --repeat-until-failure 200`
  failed on run 198 with `left: :ok, right: :blown` at line 322. The fuse's own
  timer cannot cause it: `started` is read before the melt.

## The repair

Give every test of the file its own owner name, so that no test can meet
another test's timer, and rewrite C8 so that no reset of its fuse can come
from anything but the claim under test:

- A `setup` puts in the context a name that no other test, and no earlier
  repetition under `--repeat-until-failure`, has used in this VM, for example
  `:"circuit_test_#{System.unique_integer([:positive])}"`, and its fuse name
  `{:elzoo_circuit_breaker, name}`. `start/1`, `closed/1` and every test use
  them instead of `@name` and `@fuse`. C6's second owner (`:circuit_test_foreign`)
  gets a unique name the same way. No fuse of such a name ever existed before
  its test, so no stale `{reset, Name}` can be pending.
- The owner that melts uses a `cooldown_ms` of 60,000 (the bound accepted at
  `circuit_breaker_test.exs:412`), so its own reset timer cannot fire during
  the test.
- Melt as today, then assert `:fuse.ask(fuse, :sync) == :blown`. Assert the
  duplicate start `C.start_link(name: name, cooldown_ms: 60_000) == {:error, {:already_started, owner}}`.
  Then assert `status(owner).mode == :open` and `:fuse.ask(fuse, :sync) == :blown`
  once more, with no `eventually`, no time reading and no `started` comparison.
  With no stale and no own timer pending, `:blown` after the duplicate start
  can fail only if the duplicate start installed, reset or fixed the fuse.
- Keep the second half unchanged in meaning: `child_spec(...).restart == :temporary`,
  stop the owner, a replacement under the same name starts cold (`:half_open`),
  the old permit is `{:error, :invalid_permit}` at the replacement, and the old
  owner and the name answer `{:error, :owner_unavailable}`.
- Remove the `if ... else false` branch in C8's `eventually` that makes a stale
  reset an assertion failure. Add a comment that names #1212 and the declared
  Limit.

- Split C3 so that no assertion depends on a real-time gap. Its first part
  uses an owner with `cooldown_ms: 60_000`: cold probation, the neutral and
  healthy probes, the melt by the first unhealthy result, then `:blown`, the
  melt counts, `:open` with `tracked == 0` and `epoch == 1`, the stale
  permits and `{:refused, :open}`, all as today, now with no reset timer
  that can fire during the test. Its second part proves the recovery with a
  second owner under its own unique name and the default `cooldown_ms: 30`:
  it brings that owner to `:closed` as the first part does, admits two permits
  and melts it with the first (no assertion of `:blown` or `{:refused, :open}`
  there), waits with `eventually` until the fuse is `:ok` and
  `cooldown_remaining_ms == 0`, then runs the neutral probe, the probe that
  ends `:unknown` (and `:open`), the second wait and the healthy probe, and
  asserts the second permit is `{:error, :stale_permit}` and
  the mode `:closed`, as today. A comment names #1212 and the review note.

Apart from the names and C3, no other test changes.

## Acceptance

1. On the unchanged base, record the reproduction above (command, run count,
   failed assertion).
2. After the repair, `mix test pieces/delivery/circuit-breaker/test/elzoo/circuit_breaker_test.exs:<C7 line>:<C8 line> --seed 0 --repeat-until-failure 1000`,
   the whole file with `--repeat-until-failure 1000` and no `--seed` (record
   whether the seed changes between repetitions; if it does not, run the
   whole file in 20 launches with distinct seeds, so that C7 also runs before
   C3), and
   `mix test pieces/delivery/circuit-breaker/test` exit 0. Use one launch for
   each.
3. Negative control, a temporary edit that is reverted and never committed:
   make `Elzoo.CircuitBreaker.start_link/1` call
   `:fuse.reset({:elzoo_circuit_breaker, name})` before the registration. C8
   then fails at the `:blown` assertion after the duplicate start. Record the
   output.
4. C3 after the repair: with a temporary `Process.sleep(100)` right after the
   melt in its first part (reverted, never committed), C3 passes, and
   `mix test pieces/delivery/circuit-breaker/test/elzoo/circuit_breaker_test.exs:<C3 line> --repeat-until-failure 200`
   exits 0 without it. Negative control, a temporary edit that is reverted
   and never committed: the same sleep with the first part's `cooldown_ms`
   set back to 30 makes C3 fail at the `:blown` or `{:refused, :open}`
   assertion. Record both outputs.
5. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0. Require a green exact-head `check-piece`, the light review of
   `AGENTS.md` section 6 (a test-only change), and the automated review pass or
   its authorized replacement before the merge queue.
