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
  - The loop process traps exits. The HTTP worker stays linked to the loop,
    never to the caller. A caller's death kills the loop, and the link then
    kills the HTTP worker, which closes the socket.
  - Results: `{:ok, result}` is `result`; `{:error, :crashed}` is
    `{:incomplete, :adapter_error}`; `{:error, :timeout}` is
    `{:incomplete, :timeout}`.
- **Each sink call** runs as
  `Elzoo.BoundedCall.run(fn -> call(sink, frame) end, min(s.ack_timeout_ms, remaining(s)))`
  from the loop. Results:
  - `{:ok, answer}` is handled as today;
  - `{:error, :crashed}` (the sink's process ended, a kill included) is
    `{:incomplete, :sink_failed}`, at once;
  - `{:error, :timeout}` is `:sink_timeout`, or `:timeout` when the total
    deadline is reached, as today.

  The sink worker's `spawn_link` and its receive leave the Piece.
- README 15-17: `run/3` runs in a process that is never linked to the caller;
  the HTTP worker is linked to that process; each sink call runs through
  `runtime/bounded-call`; no reply, `:DOWN` or `:EXIT` message is left in the
  caller. Both workers are dead before `run/3` returns, except on the backstop
  path, where the HTTP worker ends through its link to the killed loop. The
  sink paragraph adds that a sink whose process ends is `:sink_failed`.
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
   connection closed (its existing close observation).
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
