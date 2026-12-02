# ELZ-509 — integration/webhook-out: the POST runs through runtime/bounded-call, so it leaves no message in the caller and a killed POST does not kill the caller

- Dependencies: ELZ-507

Closes #1215. An adopt task: the Piece uses `runtime/bounded-call` (draft
ELZ-507) and removes its own linked-task code. No other
published or drafted task changes this Piece.

## Outcome and scope

A change of the ready Piece `integration/webhook-out` under the same Piece ID,
in `pieces/integration/webhook-out/**`. One Piece directory, no shared path.

Facts checked on `main` at `ac5701ff`. Confirm each when you start.

- `post/7` (`lib/elzoo/webhook_out/adapter.ex` 165-189) runs the one POST in
  `Task.async/1` and waits with
  `Task.yield(task, b.send_timeout_ms) || Task.shutdown(task, :brutal_kill)`.
  `{:ok, result}` is the classified result; anything else is
  `{:unknown, :timed_out}`.
- Reproduced (#1215): a trapping caller of `send_effect/1` kept
  `{:EXIT, pid, :normal}`; a killed POST killed a non-trapping caller
  (`:killed`), so no observation was written.
- The failure table (README 80-89): `timed_out` is
  `timed_out / unknown / unclassified`, and `transport` is
  `unknown / unknown / unclassified`. README 118-119 defines the timeout: "The
  POST runs in a task that the Piece stops at `send_timeout_ms`, which is then
  a timeout".

## The change

- `piece.json` `dependencies` adds `runtime/bounded-call`.
- `post/7` calls `Elzoo.BoundedCall.run(fun, b.send_timeout_ms)`, where `fun`
  is today's task body. Results:
  - `{:ok, result}` is classified as today;
  - `{:error, :timeout}` is `{:unknown, :timed_out}`, as today;
  - `{:error, :crashed}` (the POST process ended without a reply before the
    bound, a kill included) is `{:unknown, :transport}`.

  The observation is written for each.
- **Why `transport` for a crash (W-M1).** The Contract defines `timed_out` as
  the stop at `send_timeout_ms` (README 118-119). A POST that ends before the
  bound is not that: its outcome is unknown, which is the `transport` row.
  Today's `_ -> {:unknown, :timed_out}` reached a crash only for a trapping
  caller, through `Task.yield`'s `{:exit, _}`. A non-trapping caller died. So
  the change makes the Contract's own definition hold for every caller.
  Because a trapping caller's result moves, it is recorded as a breaking
  change.
- README 118-119 names `runtime/bounded-call`, and says that the POST leaves no
  reply, `:DOWN` or `:EXIT` message in the caller and that a POST that ends
  before the bound is `transport`. `## Changes`: one entry under the
  breaking-change rule of `AGENTS.md` section 4: "A POST process that ends
  without a reply before `send_timeout_ms` is recorded `{:unknown, :transport}`
  (`unknown / unknown`) instead of `{:unknown, :timed_out}`
  (`timed_out / unknown`). How to move: treat both as unknown delivery; a host
  that keys a policy on `timed_out` applies it to `transport` too."
  `piece.json`: the upstream claim at line 85 becomes a dependency claim, and
  the test claim names the new scenarios.
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/integration/webhook-out/**`, its `entries` row, and the
generated `LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

Holds are by message, not sleep. A 30,000 ms wait is only the failure bound.

1. **`post_leaves_no_message`**: in a spawned process that traps exits,
   `send_effect/1` for a claimed try with a 200 reply, a 500 reply, and a reply
   held past `send_timeout_ms`. Each returns its existing result. After the
   return and 100 ms, the process holds no `{:EXIT, _, _}`, no
   `{:DOWN, _, _, _, _}` and no `{reference, _}` message.
2. **`killed_post`**: the receiver plug holds the request, and the test kills
   the POST process. A non-trapping caller gets the envelope of
   `{:unknown, :transport}` and stays alive. The try's observation is written
   with `transport`.
3. **`caller_death_stops_post`**: with the request held, kill the caller. The
   POST process ends (monitor it).
4. Every existing test of the Piece passes: `mix test pieces/integration/webhook-out/test`
   exits 0.
5. Negative control, a temporary edit that is reverted: restore the
   `Task.async` / `Task.yield || Task.shutdown` body. Group 1's 200 case finds
   `{:EXIT, pid, :normal}`, and group 2's caller dies `:killed`. Record both.
6. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: secrets, an external effect, unknown outcomes), a green
   exact-head `check-piece`, and the full review.
