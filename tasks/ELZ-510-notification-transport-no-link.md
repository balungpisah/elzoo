# ELZ-510 — integration/notification: the SMTP session runs through runtime/bounded-call under the transport supervisor, so it leaves no message and a killed session does not kill the caller

- Dependencies: ELZ-507

Closes #1216. An adopt task: the Piece uses the supervised variant of
`runtime/bounded-call` (task ELZ-507) and removes its own
linked-task code. No other published or drafted task changes this Piece.

## Outcome and scope

A change of the ready Piece `integration/notification` under the same Piece
ID, in `pieces/integration/notification/**`. One Piece directory, no shared
path.

Facts checked on `main` at `ac5701ff`. Confirm each when you start.

- `Elzoo.Notification.Transport.run/4` (`lib/elzoo/notification/transport.ex`
  12-44) starts one SMTP session with
  `Task.Supervisor.async(c.transport_supervisor, ...)` and waits with
  `Task.yield(task, c.send_timeout_ms)`. Its results:
  - a reply is used;
  - `{:exit, _}` is `{:MailCrashed, :MailMalformed, nil}`;
  - `nil` shuts the task down and is `{:MailExpired, :MailLost, nil}`;
  - a raise or exit of the start (a full or absent supervisor) is rescued to
    `{:MailCrashed, :MailMalformed, nil}`. Confirm this last row at start.
- Reproduced (#1216): a trapping caller of `send_effect/1` kept
  `{:EXIT, pid, :normal}`; a killed session killed a non-trapping caller
  (`:killed`).
- `transport_supervisor` is the host's bounded `Task.Supervisor` (README 62).
  Its `max_children` is the Piece's concurrency bound.

## The change

- `piece.json` `dependencies` adds `runtime/bounded-call`.
- `run/4` calls
  `Elzoo.BoundedCall.run(fun, c.send_timeout_ms, supervisor: c.transport_supervisor)`,
  where `fun` is today's task body. The session stays a child of
  `transport_supervisor`, and its slot is free when the call returns. Results:
  - `{:ok, value}` as today;
  - `{:error, :timeout}` is `{:MailExpired, :MailLost, nil}`;
  - `{:error, :crashed}` and `{:error, :not_started}` are
    `{:MailCrashed, :MailMalformed, nil}`.

  These are today's rows, now reached by every caller.
  `Task.Supervisor.async` and `Task.yield` leave the Piece.
- README: one sentence in the transport paragraph. The session runs through
  `runtime/bounded-call` under `transport_supervisor`, leaves no reply,
  `:DOWN` or `:EXIT` message in the caller, and a killed session is the crash
  row. `piece.json`: the upstream claim at line 83, and the test claim names
  the new scenarios. No `## Changes` entry: every result keeps its row.
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/integration/notification/**`, its `entries` row, and the
generated `LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

Holds are by message, not sleep. A 30,000 ms wait is only the failure bound.

1. **`session_leaves_no_message`**: in a spawned process that traps exits,
   `send_effect/1` against the in-VM server in `:accept` mode, with a refused
   credential Need, and with a server that stalls after DATA past
   `send_timeout_ms` (T8's setup). Each returns its existing result. After the
   return and 100 ms, the process holds no `{:EXIT, _, _}`, no
   `{:DOWN, _, _, _, _}` and no `{reference, _}` message.
2. **`killed_session`**: a credential Need that blocks, and a kill of the
   session process. A non-trapping caller gets the
   `{:MailCrashed, :MailMalformed, nil}` row's result and stays alive.
3. **`caller_death_stops_session`**: with the session blocked, kill the
   caller. The session process ends (monitor it), and
   `Task.Supervisor.children(transport_supervisor)` is empty.
4. **`pool_bound_kept`**: with `max_children: 1` and one session blocked, a
   second `send_effect/1` gets today's full-pool result. After the first ends,
   100 consecutive sends each succeed (none is refused because the last
   session is still exiting).
5. Every existing test of the Piece passes (T1–T18): `mix test pieces/integration/notification/test`
   exits 0.
6. Negative control, a temporary edit that is reverted: restore the
   `Task.Supervisor.async` / `Task.yield` body. Group 1's accepted case finds
   `{:EXIT, pid, :normal}`, and group 2's caller dies `:killed`. Record both.
7. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: credentials, an external effect), a green exact-head
   `check-piece`, and the full review.
