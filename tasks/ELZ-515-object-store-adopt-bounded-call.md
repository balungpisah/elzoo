# ELZ-515 — integration/object-store: each request runs through runtime/bounded-call, so the caller's death also stops it

- Dependencies: ELZ-497, ELZ-507

An adopt task, so that one implementation of the guard remains. The
coordinator opens its issue from this file, and the PR closes it. It depends on
ELZ-497 (the `gcs` dialect, which changes the same Piece's `lib/`, README and
`piece.json`) and on `runtime/bounded-call` (task ELZ-507).

## Outcome and scope

A change of the ready Piece `integration/object-store` under the same Piece ID,
in `pieces/integration/object-store/**`. One Piece directory, no shared path.

Facts checked on `main` at `ac5701ff`. Confirm each after ELZ-497 has merged.

- `execute/4` (`lib/elzoo/object_store.ex` 211-245) runs
  `Request.run(c, op, base, deadline_ms)` in a `spawn_monitor/1` process (no
  link). It kills that process at `deadline_ms` and flushes a late result.
  - A result is returned.
  - A `:DOWN` without a result is `Result.unknown(base, :adapter_error)`.
  - The deadline is `Result.unknown(base, :deadline)`.

  README 72-75 states the deadline rule.
- The request process is not stopped when the caller dies. It runs on until
  its own Req timeouts end it, with a resolved credential in its state
  (`request.ex` 1-9). This is the one property of `runtime/bounded-call` that
  the Piece lacks. The others (no link, no message left, a crash as a result,
  the bound) it has by its own code.

## The change

- `piece.json` `dependencies` adds `runtime/bounded-call`.
- `execute/4` calls `Elzoo.BoundedCall.run(fn -> Request.run(...) end, deadline_ms)`.
  Results:
  - `{:ok, result}` is `result`;
  - `{:error, :crashed}` is `Result.unknown(base, :adapter_error)`;
  - `{:error, :timeout}` is `Result.unknown(base, :deadline)`.

  The `spawn_monitor` code and the late-result flush are deleted.
- README 72-75 names `runtime/bounded-call`, and adds that a caller's death
  stops the request. The `request.ex` comment is updated to match.
  `piece.json`: the limits and test claim. No `## Changes` entry: every
  result keeps its row; a request no longer outlives its caller.
- The `entries` row gets the new `manifest_sha256` and `note` (keep its
  primary `job`). Then regenerate the index files.

Paths: `pieces/integration/object-store/**`, its `entries` row, and the
generated `LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

Holds are by message (a held peer or a blocking credential Need). A 30,000 ms
wait is only the failure bound.

1. **`caller_death_stops_request`**: with a request held inside `Request.run`
   (for example a credential Need that blocks), kill the caller. The request
   process ends (monitor it; its pid is sent by the Need). On the base it
   stays alive: this is the negative control's evidence.
2. **`request_leaves_no_message`**: from a trapping caller, a `put/4` that
   succeeds, one that passes `deadline_ms`, and one whose Need raises. Each
   returns its existing result. Afterwards the caller holds no
   `{:EXIT, _, _}`, no `{:DOWN, _, _, _, _}` and no `{reference, _}` message.
3. Every existing test of the Piece passes: `mix test pieces/integration/object-store/test`
   exits 0.
4. **`no_private_guard`**: `pieces/integration/object-store/lib/**` has no
   `spawn_monitor` or `spawn_link` (a grep in the PR record).
5. Negative control, a temporary edit that is reverted: restore today's
   `execute/4`. Group 1 fails (the request outlives its caller). Record it.
6. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0 (local: credentials, an external effect, unknown outcomes), a green
   exact-head `check-piece`, and the full review.
