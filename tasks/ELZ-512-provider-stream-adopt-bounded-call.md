# ELZ-512 — delivery/provider-stream: run/3 and each sink call run through runtime/bounded-call, so no worker is linked to the caller and an ended sink is :sink_failed

- Dependencies: ELZ-507

Closes #1218. An
adopt task: the Piece uses `runtime/bounded-call` (task ELZ-507). No other published task changes this Piece.

## Outcome and scope

A change of the ready Piece `delivery/provider-stream` under the same Piece ID,
in `pieces/delivery/provider-stream/**`. One Piece directory, no shared path.

Facts checked on `main` at `ac5701ff`. Confirm each when you start.

- `exchange/6` (`lib/elzoo/provider_stream.ex` 84-101) starts the HTTP worker
  with `spawn_link/1`. `offer/3` (157-190) starts one sink worker per frame
  with `spawn_link/1`.
  - On the normal paths only the `:DOWN` is taken (129-132, 144-147, 174-177).
    Only `kill/2` unlinks (205-213).
  - `offer/3`'s receive has no `:DOWN` or `:EXIT` branch before the answer.
- Reproduced with a temporary test on the loopback peer (`text.sse`, 25
  frames):
  - a trapping caller of `run/3` with an acking sink got `{:complete, _}` and
    kept 26 `{:EXIT, pid, :normal}`;
  - a sink that runs `Process.exit(self(), :kill)` killed a non-trapping caller
    (`:killed`);
  - the same sink with a trapping caller gave `{:incomplete, :sink_timeout}`
    after `ack_timeout_ms`, and left one `{:EXIT, pid, :killed}`.
- The README says each other return or an exception of the sink is
  `:sink_failed` (48-52). It also declares "workers linked to that process;
  both are dead before it returns" (15-17), and `piece.json` line 91 says the
  same.

## The change

- `piece.json` `dependencies` adds `runtime/bounded-call`.
- **The exchange.** `run/4` runs `exchange/6` as the function of one
  `Elzoo.BoundedCall.run(fun, bound)`.
  - `bound` is `total_timeout_ms + ack_timeout_ms + 5_000`. It is a backstop
    only: the loop's own deadline (`remaining/1`) ends every tested path
    first.
  - The loop process traps exits. `run/4` starts one scope process per call
    before the exchange; the HTTP worker runs only as a child of the scope,
    started through it, and never linked to the caller. A start whose
    requester has ended is refused, and each child, after its go, links
    itself to its requester (the loop for the HTTP worker) and runs only if
    that requester is alive. The scope
    ends a requester's children when that requester ends (the loop for the
    HTTP worker), and on the caller's death, or when `run/4` is about to
    return, it refuses any later child, kills every child, waits up to
    5,000 ms for their exits and exits. The scope tells `run/4`'s process each
    child's pid before that child runs anything. `run/4` returns only after
    the scope is gone (a scope that has not ended 1,000 ms after that bound is
    killed) and after it has itself killed every child it was told of, which
    a child that traps exits cannot resist, and seen each end within
    5,000 ms, so the HTTP worker is dead before the return on every path, the
    scope's forced close and the backstop
    path, an exchange crash and a credentials Need that sets `trap_exit`
    included, and a caller's death closes the socket.
  - Results: `{:ok, result}` is `result`; `{:error, :crashed}` is
    `{:incomplete, :adapter_error}`; `{:error, :timeout}` is
    `{:incomplete, :timeout}`.
- **Each sink call** runs as one `Elzoo.BoundedCall.run(fun, bound)` from the
  loop, with `bound` `min(s.ack_timeout_ms, remaining(s))`. `fun` starts
  `call(sink, frame)` as a child of the scope and returns its answer; the
  sink's process is that child, so it ends when the bounded call's process
  ends and when the scope closes, and a child the scope refuses runs
  nothing. A start still queued when the sink call's process is stopped at
  its bound is refused, so the sink never runs for a frame the loop has
  stopped waiting for. Once running, the sink is linked to that process: a
  sink that does not trap exits ends with it at once; a sink that traps
  exits survives the link's signal and runs until the scope handles that
  process's end and kills it (one step of the scope under ordinary
  scheduling), and at the latest until `run/4` kills every child before it
  returns. Results:
  - `{:ok, answer}` is handled as today;
  - `{:error, :crashed}` (the sink's process ended, a kill included) is
    `{:incomplete, :sink_failed}`, at once;
  - `{:error, :timeout}` is `:sink_timeout`, or `:timeout` when the total
    deadline is reached, as today.

  The sink worker's `spawn_link` and its receive leave the Piece.
- README 15-17: `run/3` runs in a process that is never linked to the caller;
  each sink call runs through `runtime/bounded-call`; one scope process per
  call owns the HTTP worker and every sink as its children (58a, 58b); no
  reply, `:DOWN` or `:EXIT` message is left in the caller. Both workers are
  dead before `run/3` returns, on every path. The sink paragraph adds that a
  sink whose process ends is `:sink_failed`.
  `piece.json` line 91 becomes a dependency claim; the test claim names the
  new scenarios. No `## Changes` entry: the Contract already says
  `:sink_failed` (48-52); today's `:sink_timeout` for a trapping caller, and
  the dead non-trapping caller, broke it.
- The `entries` row gets the new `manifest_sha256` and `note` (keep its
  primary `job`). Then regenerate the index files.

Paths: `pieces/delivery/provider-stream/**`, its `entries` row, and the
generated `LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

On the loopback peer. Holds are by message. A 30,000 ms wait is only the
failure bound.

1. **`run_leaves_no_message`**: a trapping caller, `text.sse` with an acking
   sink, gets `{:complete, _}`. After the return and 100 ms its mailbox holds
   no `{:EXIT, _, _}`, no `{:DOWN, _, _, _, _}` and no `{reference, _}`.
2. **`ended_sink_is_sink_failed`**: a sink that runs
   `Process.exit(self(), :kill)`. A non-trapping caller and a trapping caller
   each get `{:incomplete, :sink_failed}`, before `ack_timeout_ms` has passed
   (the test sets `ack_timeout_ms` 10,000, the largest accepted, and
   `total_timeout_ms` 300,000), and both stay alive.
3. **`caller_death_closes_request`**: with the peer holding the response open
   and the sink holding a frame, kill the caller. The peer sees the
   connection closed (its existing close observation), and the sink ends,
   within 5,000 ms of the caller's death, inside the 10,000 ms ack bound, so
   only the caller's death can explain it. The same with a credentials Need
   that sets `trap_exit` in the HTTP worker.
3a. **`no_sink_outlives_a_killed_exchange`**: with the sink holding a frame
   and the sink call's bounded-call guard suspended, kill the exchange
   process: `{:incomplete, :adapter_error}`, no message left, the sink dead
   at return. The same with the scope also suspended: the sink dead at
   return, within 10,000 ms.
3b. **`no_worker_outlives_a_killed_exchange_during_trapping_credentials`**:
   kill the exchange process while a credentials Need that set `trap_exit` is
   held: `{:incomplete, :adapter_error}`, the HTTP worker dead at return.
3c. **The scope's orderings**, on the scope directly (its start, child and
   end functions are public, `@doc false`, for these tests only): a child
   requested after the close is queued is refused and never runs; a caller
   that dies while the scope's cleanup is pending leaves no child alive, a
   child that traps exits included.
3d. **Forced close**: with the scope suspended, so that `run/4` kills it at
   its bound, kill the exchange process: an HTTP worker whose credentials
   Need traps exits, and (with the sink call's guard also suspended) a sink
   that traps exits, are each dead at return. Negative control: `run/4`
   without its own kill of the children it was told of; both fail.
3e. **A start queued past its requester's end runs nothing**: with the scope
   suspended, a requester queues a start and is killed; after the resume the
   function never runs. A child body whose requester ended before its go runs
   nothing either, and so does a child that gets to run only after its
   requester died (it exits `:normal`). **A child that does not trap exits
   ends with its requester at once** once the child runs (has linked): with
   the scope suspended and the child's link to its requester seen, killing the
   requester ends its child with `:killed` within 1,000 ms. Negative controls:
   without the scope's check and the child's link check, the first fails;
   without the child's link, the second fails.
4. Every existing test of the Piece passes:
   `mix test pieces/delivery/provider-stream/test` exits 0.
5. Negative control, a temporary edit that is reverted: restore the sink
   worker's `spawn_link` and receive. Group 2 fails: each caller, trapping
   or not, gets `{:incomplete, :sink_timeout}` only after `ack_timeout_ms`,
   instead of `{:incomplete, :sink_failed}` at once, and stays alive (the
   loop traps exits and is never linked to the caller). Record it.
6. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: credentials, an external effect), a green exact-head
   `check-piece`, and the full review.
