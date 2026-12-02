# ELZ-484 — workflow/run-resource: a close of an unsent open releases, a settled queued use frees the FIFO, and idle timers write nothing

- Dependencies: ELZ-207

Closes #1116, #1117 and #1118.

## Outcome and scope

A repair of the ready Piece `workflow/run-resource`, in place under the same
Piece ID, that closes bug issues #1116, #1117 and #1118 completely (tactical
and structural parts). One Piece directory; no other Piece and no shared path.

Facts checked on `main` at 5eb2d6fd (lines of
`lib/elzoo/run_resource.ex`; confirm each when you start, and if one
differs, stop and ask):

- `close/3` (843 to 865) releases only in phase `new` or `closed`; every other
  phase, `opening` included, adds the cleanup intent and enters `closing`.
  `observe/5` (748 to 750) releases a `failed :not_dispatched` open only while
  the phase is `opening`; otherwise it calls `lose/2` (752 to 754), which stays
  in `closing`. The owner records an intent `reserved` (629) before it calls
  `EffectIntent.advance/2` (176 to 209), so status `ready` means never sent.
- The `resource_use` branches of `observe/5` (717 to 722 and 756 to 760) clear
  `active` only when the settled use is active and never remove it from
  `waiting`; `dequeue/1` (867 to 875) pops the head without checking its
  outcome; `validate_state!/1` (349 to 351) accepts a settled use in `waiting`.
- `handle_info/2` (111 to 123) commits every `:renew` and `:deadline` as a new
  command `["timer", revision]` with a retained receipt and always re-arms
  `:renew`; `commit/8` (253 to 274) writes the complete state, all receipts
  included, as one record per command; a `:tick` is always `applied` (615).
- `assembly/run-engine` sends `:pause`/`:continue` to every resource on each
  Run input (`run_engine.ex` 5317 to 5330) and treats `{:ok, _}` from a
  resource dispatch as success (4398 to 4404); it reads entries by cursor and
  never reads the resource stream's records itself.

### The repair

1. **Possibly sent decides every close (#1116).** The status of an intent is
   the record of whether it was possibly sent: `reserved` by dispatch, or
   upgraded from `ready` to `reserved` by a failed-dispatched,
   failed-unknown or unknown report; authoritative `failed :not_dispatched`
   resolves it. `close/3` decides on that fact, not the phase: when nothing
   was opened and the open intent is not `reserved`, close, Run end,
   close-on-pause, deadline and recovery take the never-opened path: phase
   `closed` at once, no cleanup effect, the open action settled `refused`
   (`expired` at the deadline; `resource_lost` on recovery, which keeps its
   `lost` event), every `ready` intent marked `resolved` (obsolete), and
   `release`. An authoritative `failed :not_dispatched` open in `opening` or
   `closing` with no recorded opening resolves the intent and closes through
   the same path, which also makes an already emitted cleanup obsolete. A
   possibly-sent open keeps today's closing-with-cleanup path.
2. **One owner of the active slot and the FIFO (#1117).** Every transition and
   every internal record ends in one function that alone changes `active` and
   `waiting`: a settled use leaves the FIFO in the same transition, the active
   use frees its slot when its intent is `resolved`, closure frees both, and
   only then the head of the FIFO starts. Admission only appends. A
   version-1 state that kept a settled use queued is read and healed by the
   same function; a version-2 record that breaks the slot rules is refused at
   recovery.
3. **Idle timers write nothing; records are patches (#1118).** A `:renew` or
   `:deadline` message renews the lease and commits only due expiry (the
   existing internal record); no tick command, receipt or usage update.
   Renewal continues after closure, because `assembly/run-engine` sends
   controls to closed resources for the rest of the Run and an expired lease
   would make those `{:error, :ownership_lost}`. Structural: new state records
   are payload version 2 (inside the unchanged Store kind
   `run_resource_state`, record version 1): the first holds the complete
   state, each later one only the changed top-level fields and the changed
   members of actions, intents and receipts. Only a caller's command keeps a
   receipt; internal ones appear in entries only. Recovery folds the patches,
   validates each record's changed members and the whole-state rules, reads
   version-1 records (complete state) in any mix, and drops their internal and
   timer receipts.

Breaking for a consumer copy, so `README.md` gets a `## Changes` entry for
this task: the observable entries for an unsent open, the late dispatch of an
obsolete open, no timer entries, the new record payload version and that
earlier code cannot recover a stream with version-2 records. Stored
version-1 streams need no migration step (the reader stays). `piece.json`:
the `limits` line on growth and the test `grounding` claim (ten named groups);
`contract` and the Piece ID stay.

Paths: `pieces/workflow/run-resource/**` (lib, test, README, piece.json), its
`entries` row in `docs/plans/release-plan.json` (`manifest_sha256`; `note`
stays equal to the unchanged `contract`; keep its primary `job`) and the
generated index files (`LEDGER.md`, `docs/plans/views.md`,
`docs/plans/dependencies.mmd`). No other Piece, no shared path, no new
dependency.

### Not in scope

Freeing the slot of a use that failed after dispatch (`failed :dispatched`):
the Contract keeps it until completion or cleanup (issue #1117, separate
note). A completed open reported after a never-opened closure. Any change to
`assembly/run-engine` or another Piece.

## Acceptance

Named acceptance groups.

The seven existing groups stay and pass (the record-mutation cases of
`orphan_cleanup_requires_host_grant` address the version-2 `patch`). Three new
named tests:

1. **`unsent_open_close_releases`**: for each source (explicit close, Run end,
   close-on-pause, deadline by command, deadline by timer, recovery) with the
   open admitted but not dispatched: phase `closed`, exactly one `release`
   budget command, no cleanup descriptor in any stored entry, the open settled
   once (`refused`, `expired`, or `resource_lost` on recovery), a later
   dispatch of the open `:late` with no provider call, a later
   not-dispatched report and deadline adding nothing, and recovery giving an
   equal snapshot. A dispatched open, then close (closing, cleanup emitted, no
   budget command), then authoritative not-dispatched: `closed`, one
   `release`, open `failed`, close `completed`, no visible effect, cleanup
   dispatch `:late`. An unknown report on a never-reserved open, then close:
   `closing`, no budget command. A version-1 state stuck in `closing` with an
   unsent open is released on recovery.
2. **`settled_queued_use_frees_fifo`**: A active, B, C, D queued; B
   `failed :not_dispatched` and C unknown while queued leave the FIFO at once
   and their dispatches are `:late`; A completes and D (not B) becomes active
   and dispatches; a later use is accepted into the free slot. An unsent
   active use reported unknown keeps the slot and is never sent. A version-2
   record whose FIFO holds a settled use is refused at recovery; a version-1
   state with a settled use in the slot is read and healed.
3. **`idle_timer_keeps_records_bounded`**: for a closed, an open and a closing
   resource, 200 `:renew`/`:deadline` messages with the lease clock advancing
   leave the snapshot and the state records unchanged while the Store
   revision advances (lease renewed) and a later command still succeeds.
   Sixty host ticks give records whose sizes differ only by digits; all are
   version 2; recovery reproduces the entries and receipts. A version-1
   record with timer and internal receipts is read, the receipts are dropped,
   and a later restart gives an equal snapshot.

Negative control, by a temporary edit that is reverted: with `main`'s
`lib/elzoo/run_resource.ex`, each of the three new groups fails (closing
instead of closed; `["B", "C", "D"]` instead of `["C", "D"]`; a changed
snapshot after the timers).

Run `mix test pieces/workflow/run-resource/test`, the tests of the ready
Pieces that depend on it (`assembly/run-engine`,
`workflow/run-approval-release`, with a disposable PostgreSQL), then
`mix check --piece "$(git merge-base origin/main HEAD)"` and
`git diff --check`. One independent full review: durable state, recovery and
concurrency.
