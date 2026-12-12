# state/outbox

Validated committed pending offers, right-parsed derived idempotency keys and nonce-bound acknowledgement CAS through the Store; no effect dispatch.

## Copy and providers

Select `state/outbox` with `mix elzoo.take`; the dependency-closed copy is
owned by the consuming application, without Elzoo.Application. See
[consuming](../../../docs/consuming.md). Piece dependencies: `state/event-log`.
Providers: `elixir`, `otp`; exact versions,
source lists and claim-level grounding are in [piece.json](piece.json).
Cure is a build-time compiler; the compiled replay runs without Cure.Compiler.

## Boundary and limits

- Pending may be offered repeatedly until acked; no exactly-once effects or guaranteed delivery.
- Consumer dispatch/failure policy is separate from durable state; persistence depends on the selected Store.
- No scheduler, retry loop, dispatcher or external-effect confirmation is supplied.

## Evidence and operations

- `test/elzoo/outbox_test.exs`: Finite pending/ack, repeated-offer, key parsing, malformed input, nonce confirmation, retention and reader-write audit scenarios against Memory.

- telemetry: **not_applicable** — Callable offers/ack boundary with no emitted telemetry.
- config: **supported** — Per-call pending limit; declared destination and payload limits come from the Store configuration.
- control: **not_applicable** — No dispatcher process or lifecycle is supplied.

Proofs, finite tests, local monitored observations, upstream contracts and
consumer assumptions are distinct; no disk durability or exactly-once claim.

## Results

Written from `lib/elzoo/outbox.ex` and its tests. Store write results are
classified as in the `## Results` section of `state/event-log`.

| Call | Results |
| --- | --- |
| `new(stream, sequence, position, destination, payload, nonce)` | an `%Elzoo.Outbox.Item{}` with its idempotency key `"<stream>/<sequence>/<position>"` and digest |
| `parse_id(id)` | `{:ok, {stream, sequence, position}}` (parsed from the right, so a stream may contain `/`); `{:error, :invalid_outbox_item}` |
| `pending(store, stream, limit)` | `{:ok, items}` in (sequence, position) order, at most `limit`, read with the head in one snapshot through `pending_snapshot/3` when the Store exports it (else `pending` then `head`); `{:error, :malformed}` when any item fails validation, belongs to another stream, is not pending, lies at or below `low_water` or above the head revision, has an undeclared destination or a payload over `max_record_bytes`, or repeats a key, or more than `limit` items come back; the Store's read error |
| `ack(store, id, nonce)` | `{:rejected, :invalid_outbox_item}` for an invalid id or nonce, with no Store call; else the `ack` write result: `{:committed, sequence}`, `{:conflict, %{expected: sequence, observed: :unknown}}` (item absent or already acked), `{:rejected, reason}` or `{:indeterminate, info}` |
| `ack_batch(store, pairs)` | `%{}` for `[]`; otherwise a map `id => result` as for `ack/3`: an invalid pair and every pair of an id given twice is `{:rejected, :invalid_outbox_item}` and is not sent; the valid pairs go to the Store's `ack_batch/2` when exported (an id missing from its reply is `{:indeterminate, info}`, cause `:malformed_reply`; a reply that is not a map makes every sent id indeterminate with cause `:malformed_reply`; a raise or throw `:exception`, a timeout exit `:timeout`, another exit `:exit`), else to `ack/3` one by one |

An acknowledgement in doubt is resolved with `Elzoo.DurableLog.confirm_ack/2`
(see `state/event-log`): `{:unknown, :unfenced}` does not prove that the ack
failed.

## Changes

- **2026-12-10:** `pending/3` uses the Store's single-snapshot `pending_snapshot/3` callback when supported (reading pending outbox rows and the stream head under one snapshot, falling back to `pending/3` + `head/2` on Stores without it).
