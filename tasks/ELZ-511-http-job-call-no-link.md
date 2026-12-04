# ELZ-511 — assembly/http-job: bounded calls run through runtime/bounded-call under their supervisors, so they leave no message and a killed call does not kill the caller

- Dependencies: ELZ-507

Closes #1217. An adopt task: the Piece uses the supervised variant of
`runtime/bounded-call` (task ELZ-507) and removes
`Elzoo.HttpJob.Call`'s own linked-task code. No other published task changes this Piece. The slot property that ELZ-274 added to `Call`
(H-M1) is now the shared Piece's supervised-variant property, tested there and
here.

## Outcome and scope

A change of the ready Piece `assembly/http-job` under the same Piece ID, in
`pieces/assembly/http-job/**`. One Piece directory, no shared path.

Facts checked on `main` at `ac5701ff`. Confirm each when you start.

- `Elzoo.HttpJob.Call.run/3` (`lib/elzoo/http_job/call.ex` 6-52) is every
  bounded call of the Piece:
  - the transport and the completion check (`adapter.ex` 92, 224) on
    `transport_supervisor`;
  - the owner calls and the observer (`http_job.ex` 276, 287) on
    `caller_supervisor`.

  It uses `Task.Supervisor.async/2` and `Task.yield/2`. A reply then
  `release/2`s the child (unlink, then a synchronous
  `Task.Supervisor.terminate_child/2`, ELZ-274). The other results:
  - `{:exit, _}` is `{:error, :call_failed}`;
  - `nil` shuts the task down and is `{:error, :call_timeout}`;
  - a start failure is `{:error, :call_unavailable}`.
- Reproduced (#1217):
  - a trapping caller kept 483 `{:EXIT, pid, :normal}` messages after 500
    replying calls;
  - a killed call gave `:call_failed` and left `{:EXIT, pid, :killed}`;
  - a killed call killed a non-trapping caller (`:killed`).
- Both supervisors are bounded `Task.Supervisor`s owned by the host (README
  22-27). The transport pool has one slot, and the ELZ-274 test ("one-slot
  transport pool: a replied child still exiting cannot refuse the
  completion") pins the free slot at return.

## The change

- `piece.json` `dependencies` adds `runtime/bounded-call`.
- `Call.run/3` becomes
  `Elzoo.BoundedCall.run(wrapped, timeout, supervisor: pool(supervisor))`, where
  `wrapped` is today's `{:value, fun.()}` / `:fault` body and `pool/1` passes
  the configured supervisor as given, except that the name `:owner` goes as
  `{:owner, node()}`: `runtime/bounded-call` resolves it on the local node to
  the process registered as `:owner` and refuses it as not started when none
  is, so it never selects `runtime/bounded-call`'s `:owner` mode, never looks
  up another name (a supervisor registered as `nil` included), and the call
  never runs outside the configured pool. A test covers an absent `:owner`
  with another pool registered as `nil`, and a full `:owner` pool. Results:
  - `{:ok, {:value, v}}` is `{:ok, v}`;
  - `{:ok, :fault}` and `{:error, :crashed}` are `{:error, :call_failed}`;
  - `{:error, :timeout}` is `{:error, :call_timeout}`;
  - `{:error, :not_started}` is `{:error, :call_unavailable}`.

  These are today's results, now reached by every caller. `release/2`,
  `Task.Supervisor.async` and `Task.yield` leave the Piece. The slot release
  before return is the shared Piece's property.
- The module comment and README's description of the pools: the call runs
  through `runtime/bounded-call` under the given supervisor. No reply, `:DOWN`
  or `:EXIT` message is left; a killed call is `:call_failed`; the caller's
  death still stops the call; the slot is free at return once the supervisor
  answers within `runtime/bounded-call`'s cleanup bound; a configured name,
  `:owner` included, is that registered pool, and an absent or full one
  refuses the call (`call_unavailable`). The README's runner limits say
  that the bound starts the stop, that a result produced inside the 500 ms
  window after it is returned instead of `call_timeout`, and that the return
  can come up to 5,000 ms after the bound. `piece.json`: the test claim names
  the new scenarios. `## Changes`: one entry under the breaking-change rule
  of `AGENTS.md` section 4: every bounded call runs through
  `runtime/bounded-call`, so it leaves no message and a killed call is
  `call_failed` instead of killing a caller that does not trap exits; the
  bound starts the stop, a result inside the 500 ms window is returned instead
  of `call_timeout`, and the return can come up to 5,000 ms after the bound.
  How to move: a caller that treats `call_timeout` as unknown needs no change;
  anything that waits on a call allows the bound plus that return delay.
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note`, and `"disposition": "ready-contract"` in place
  of the legacy "implementation prepared; acceptance requires merged PR"
  (`AGENTS.md` section 3; keep its primary `job`). Then regenerate the index
  files.

Paths: `pieces/assembly/http-job/**`, its `entries` row, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

Call `Elzoo.HttpJob.Call.run/3` directly on a test `Task.Supervisor`. Holds are
by message. A 30,000 ms wait is only the failure bound.

1. **`call_leaves_no_message`**: in a spawned process that traps exits, 500
   calls that reply, 10 that raise and 10 that pass the bound. Each returns
   its existing result. Afterwards the process holds no `{:EXIT, _, _}`, no
   `{:DOWN, _, _, _, _}` and no `{reference, _}` message.
2. **`killed_call`**: a held function, and a kill of the child. A non-trapping
   caller gets `{:error, :call_failed}` and stays alive. A trapping caller
   gets the same, with no message left.
3. **`caller_death_stops_call`**: with a call held, kill the caller. The child
   ends (monitor it), and the supervisor has no child.
4. **`slot_free_on_return`**: on `max_children: 1`, 200 consecutive calls each
   return `{:ok, _}`. This keeps the existing ELZ-274 test green.
5. Every existing test of the Piece passes: `mix test pieces/assembly/http-job/test`
   exits 0. Two of them reach into the removed code and change only there:
   the slow-drip test's source mutation anchors on the
   `Elzoo.BoundedCall.run/3` line instead of `Task.yield(task, timeout)`,
   and the stream-size test injects a total bound of 4,294,967,295 instead
   of `:infinity` (`runtime/bounded-call` takes an integer bound). Each
   keeps its assertion and its mutation.
6. Negative control, a temporary edit that is reverted: restore
   `Task.Supervisor.async` / `Task.yield` / `release/2`. Group 1 finds
   `{:EXIT, pid, :normal}` messages, and group 2's non-trapping caller dies
   `:killed`. Record both.
7. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: an external effect, unknown outcomes, concurrency), a green
   exact-head `check-piece`, and the full review.
