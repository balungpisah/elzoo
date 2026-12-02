# ELZ-494 — assembly/run-engine: a cleanup descriptor read while its resource is closed is consumed, not a halt

- Dependencies: ELZ-482

Prerequisite of ELZ-484 (issue #1116); refers to #1116.

## Outcome and scope

A repair of the ready Piece `assembly/run-engine`, in place under the same
Piece ID. One Piece directory; no other Piece and no shared path. It depends
on ELZ-482 only because both change `lib/elzoo/run_engine.ex`; it does not
use anything that ELZ-482 adds.

Facts checked on `main` at 5eb2d6fd (lines of
`pieces/assembly/run-engine/lib/elzoo/run_engine.ex`; confirm each when you
start, and if one differs, stop and ask):

- `consume_resource/3` reads the resource's entries once, with
  `RunResource.read(resource, cursor)` (4668), then works through them and
  calls `resource_effects/4` for each entry's `effects` (4739).
- In `resource_effects/4` (4879 to 4970), a descriptor with no originating
  slot is the resource's cleanup. The engine then reads
  `RunResource.read(owner, 0)` again and requires `phase: :closing` (4936);
  any other answer halts the Run with `:unknown_resource_intent`
  (4960 to 4963).
- `workflow/run-resource` lists a descriptor in an entry only while its intent
  is `ready` and dispatchable (`run_resource.ex` `entry_view/2`, 1175 to
  1193), and the entries are computed when they are read. The resource
  observations come from the host, not from the engine (the engine sends no
  `{:observed, ...}` command), so they can arrive between the two reads.
- Today the resource leaves `closing` only through a confirmed close, which
  needs the cleanup dispatched first, so the halt is not reached. ELZ-484 adds
  a second exit: an authoritative `failed :not_dispatched` for the open while
  `closing` releases and closes, and makes the cleanup obsolete. If that
  report lands after the engine's entries read and before its phase read, the
  engine halts a healthy Run.

## The repair

In `resource_effects/4`, a cleanup descriptor read while the resource reports
`phase: :closed` is consumed: no EffectIntent owner is started or advanced, no
dispatch command is sent, nothing is halted, and the entry's cursor record is
committed as for any other entry. A closed resource needs no cleanup: it
closed either by a confirmed close (the cleanup already ran) or by a release
of a resource that was never opened. Every other phase keeps today's rule
(`:closing` dispatches or is `:cleanup_pending`; anything else halts
`:unknown_resource_intent`). No other change: no new option, record field or
command.

`README.md`: one sentence where the resource consumption is described, and an
entry in its `## Changes` section (a Run that halted `:unknown_resource_intent`
in this case now continues; no input is newly refused). `piece.json`: the
test `grounding` claim if it names the scenarios. `contract` and the Piece ID
stay.

Paths: `pieces/assembly/run-engine/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` when `piece.json`
changes; keep its primary `job`) and the generated index files
(`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`).

### Not in scope

Any change to `workflow/run-resource` (ELZ-484 owns it). Cleanup dispatch in
`:closing`.

## Acceptance

1. **`closed_cleanup_is_consumed`**: an engine consumes an entry that lists
   the resource's cleanup descriptor while `RunResource.read/2` reports
   `phase: :closed` (for example a resource owner stand-in that answers
   `read/2` with that entry and then a closed state, or a real
   `Elzoo.RunResource` whose cleanup is made obsolete between the two reads).
   The Run does not halt, no dispatch command reaches the resource, no
   EffectIntent owner for the cleanup is advanced, the cursor passes the
   entry, and a restart of the engine consumes nothing twice.
2. **`closing_cleanup_unchanged`**: in `:closing` the cleanup is dispatched as
   today, and a phase other than `:closing` or `:closed` still halts
   `:unknown_resource_intent`.
3. Every existing test of the Piece passes.

Negative control, by a temporary edit that is reverted: without the change,
group 1 halts `:unknown_resource_intent`.

Run `mix test pieces/assembly/run-engine/test` with a disposable PostgreSQL,
`mix check --piece "$(git merge-base origin/main HEAD)"` and
`git diff --check`. One independent review: durable state and concurrency.
