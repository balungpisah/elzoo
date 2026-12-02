# ELZ-508 — integration/oauth-client: the exchange runs through runtime/bounded-call, so it leaves no message in the caller and a killed exchange does not kill the caller

- Dependencies: ELZ-507

Closes #1214. An adopt task: the Piece uses `runtime/bounded-call` (draft
ELZ-507) and removes its own linked-task code. No other
published or drafted task changes this Piece.

## Outcome and scope

A change of the ready Piece `integration/oauth-client` under the same Piece ID,
in `pieces/integration/oauth-client/**`. One Piece directory, no shared path.

Facts checked on `main` at `ac5701ff`. Confirm each when you start.

- `send_bounded/3` (`lib/elzoo/oauth_client.ex` 731-760) runs the one Req
  request in `Task.async/1` and waits with
  `Task.yield(task, b.exchange_timeout_ms) || Task.shutdown(task, :brutal_kill)`.
  Every exchange goes through it, in the caller's own process.
- Reproduced (#1214): a trapping caller of `complete_authorization/3` kept
  `{:EXIT, pid, :normal}`; a killed exchange killed a non-trapping caller
  (`:killed`).
- The `admitted` atomic decides the stopped-exchange result: before admission
  it is `{:error, :unavailable}`, after it `{:sent, :unknown}` (the `_stopped`
  branch).

## The change

- `piece.json` `dependencies` adds `runtime/bounded-call`.
- `send_bounded/3` calls `Elzoo.BoundedCall.run(fun, b.exchange_timeout_ms)`,
  where `fun` is today's task body. `{:ok, reply}` is handled as today;
  `{:error, :crashed}` and `{:error, :timeout}` take today's `_stopped` branch.
  `Task.async`, `Task.yield` and `Task.shutdown` leave the Piece.
- README 161-163: the exchange runs through `runtime/bounded-call`, under
  `exchange_timeout_ms`. It leaves no reply, `:DOWN` or `:EXIT` message in the
  caller, and a killed exchange is a stopped exchange. `piece.json`: the
  upstream claim at line 89 becomes a dependency claim, and the test claim
  names the new scenarios. No `## Changes` entry: the stopped-exchange results
  are unchanged, and a copy notices only the removed message and the removed
  crash.
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/integration/oauth-client/**`, its `entries` row, and the
generated `LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

Holds are by message, not sleep. A 30,000 ms wait is only the failure bound.

1. **`exchange_leaves_no_message`**: in a spawned process that traps exits,
   `complete_authorization/3` with a 200 reply, with a 400 refusal, and with a
   `:never` reply under a small `exchange_timeout_ms`. Each returns its
   existing result. After the return and 100 ms, the process holds no
   `{:EXIT, _, _}`, no `{:DOWN, _, _, _, _}` and no `{reference, _}` message.
2. **`killed_exchange`**: the plug holds the request (`{:hold, ...}`), and the
   test kills the request process. A non-trapping caller gets the result of
   scenario 3 "an exchange stopped at exchange_timeout_ms is unknown", stays
   alive, and the connection row is as that scenario leaves it.
3. **`caller_death_stops_exchange`**: with the request held, kill the caller.
   The request process ends (monitor it).
4. Every existing test of the Piece passes: `mix test pieces/integration/oauth-client/test`
   exits 0.
5. Negative control, a temporary edit that is reverted: restore the
   `Task.async` / `Task.yield || Task.shutdown` body. Group 1's 200 case finds
   `{:EXIT, pid, :normal}`, and group 2's caller dies `:killed`. Record both.
6. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: credentials, secrets, durable state, an external effect), a
   green exact-head `check-piece`, and the full review.
