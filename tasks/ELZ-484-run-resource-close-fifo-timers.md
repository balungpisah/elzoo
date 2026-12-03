# ELZ-484 — workflow/run-resource: a close of an unsent open releases, a settled queued use frees the FIFO, and idle timers write nothing

- Dependencies: ELZ-207, ELZ-494

Closes #1116, #1117 and #1118.

## Outcome and scope

A repair of the ready Piece `workflow/run-resource`, in place under the same
Piece ID, that closes bug issues #1116, #1117 and #1118 completely (tactical
and structural parts). One Piece directory; no other Piece and no shared path.
The change of `assembly/run-engine` that the release from `closing` needs is
its own prerequisite task (the second Dependency), which merges first.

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
  resource dispatch as success (4398 to 4404). It never reads the resource
  stream's records itself; it reads entries by cursor once per consumption
  (4668) and reads `state.phase` and `state.run_ended` through
  `RunResource.read/2` (4641, 4936). It halts `:unknown_resource_intent` when
  it consumes a cleanup descriptor while the phase is not `:closing`
  (4936 to 4963). `entry_view/2` (1175 to 1193) lists a descriptor only while
  its intent is `ready` and dispatchable, so a cleanup made obsolete before the
  entries are read is not listed; one made obsolete between that read and the
  phase read is, which is why the prerequisite task exists.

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
   use frees its slot when its intent is `resolved`, entering `closed` frees
   `active` and `waiting`, entering `closing` empties `waiting` (each queued
   use is settled first) and keeps `active`, and only then the head of the
   FIFO starts. Admission only appends. A
   version-1 state that kept a settled use queued is read and healed by the
   same function; a version-2 record that breaks the slot rules is refused at
   recovery.
3. **Idle timers write nothing; records are patches (#1118).** A `:renew` or
   `:deadline` message renews the lease and commits only due expiry (the
   existing internal record); no tick command, receipt or usage update.
   Closed is terminal and write-free, whoever sends input: once `closed`, the
   owner stops renewing and arms no timer, and a new command is answered from
   the state with no renewal and no Store write. Pre-admission refusals still
   apply, and every new action, `resource_close` included, is
   `{:refused, :closed}` (today a close of a closed resource is accepted and
   settled `completed`, `run_resource.ex` 534 and 570 to 572). Controls and
   Run end are `:applied`; dispatch, observation and event are `:late`; the
   receipt's seq names the last record; the answer is not retained, so a
   reused ID with changed contents is not `:id_conflict` there.
   `assembly/run-engine` keeps sending `:pause`/`:continue` and Run end to a
   closed resource (`run_engine.ex` 4641 to 4650 and 5317 to 5330) and
   accepts any `{:ok, _}`; it settles a refused close action itself as
   `refused` (`run_engine.ex` 4228 to 4236), so it needs no change for this.
   Structural: new state records
   are payload version 2 (inside the unchanged Store kind
   `run_resource_state`, record version 1): the first holds the complete
   state, each later one only the changed top-level fields and the changed
   members of actions, intents and receipts. Only a caller's command keeps a
   receipt; internal ones appear in entries only. Recovery folds the patches,
   validates each record's changed members and the whole-state rules, reads
   version-1 records (complete state) in any mix, and drops their internal and
   timer receipts. Until closure, renewal adds one small Lease record per half
   TTL; after closure the stream does not grow.

Breaking for a consumer copy, so add a `## Changes` section to `README.md`
(it has none yet) with an entry for this task, and rewrite its record-format
and growth paragraphs (`README.md` 104 to 113) for the patch records, the
dropped receipts and the write-free closed state. The entry names: the observable entries for an unsent open, the late dispatch of an
obsolete open, no timer entries, the new record payload version and that
earlier code cannot recover a stream with version-2 records. Stored
version-1 streams need no migration step (the reader stays). `piece.json`:
the `limits` line on growth, the test `grounding` claim (ten named groups)
and the `jason` upstream grounding claim (Store record version 1 holding
JSON payload version 1 or 2); `contract` and the Piece ID stay.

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
`assembly/run-engine` (the prerequisite task owns it) or another Piece.

## Acceptance

Named acceptance groups.

The seven existing groups stay and pass, with two changes: the
record-mutation cases of `orphan_cleanup_requires_host_grant` address the
version-2 `patch`, and in `run_end_close_and_late_event` a close action sent
after the confirmed close is `{:refused, :closed}` with no outcome. Three new
named tests:

1. **`unsent_open_close_releases`**: for each source (explicit close, Run end,
   close-on-pause, deadline by command, deadline by timer, recovery) with the
   open admitted but not dispatched: phase `closed`, exactly one `release`
   budget command, no cleanup descriptor in any stored entry, the open settled
   once (`refused`, `expired`, or `resource_lost` on recovery), a later
   dispatch of the open `:late` with no provider call, a later
   not-dispatched report (`:late`) and deadline adding nothing, and recovery giving an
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
   state whose slot holds a settled use whose intent is `resolved` (here B
   after `failed :not_dispatched`) is read and healed. A `failed :dispatched`
   use keeps the slot (Contract), so it is not such a state.
3. **`idle_timer_keeps_records_bounded`**: for a closed, an open and a closing
   resource, 200 `:renew`/`:deadline` messages with the lease clock advancing
   leave the snapshot and the state records unchanged; the Store revision
   advances for open and closing (lease renewed) and stays equal for closed,
   and a later command still succeeds. A closed resource whose lease has
   lapsed then receives 50 rounds of pause, continue, tick, Run end, event,
   cleanup dispatch, cleanup observation, close action and a wrong-Run input:
   each answers as stated (`:applied`, `:late`, `{:refused, :closed}`,
   `{:refused, :wrong_run}`), no provider call happens, and the snapshot,
   the state records (count and bytes) and the Store head stay equal.
   Sixty host ticks give records whose sizes differ only by digits; all are
   version 2; recovery reproduces the entries and receipts. A version-1
   record with timer and internal receipts is read, the receipts are dropped,
   and a later restart gives an equal snapshot.

Negative control, by a temporary edit that is reverted: with `main`'s
`lib/elzoo/run_resource.ex`, each of the three new groups fails (closing
instead of closed; after B's report `["B", "C", "D"]` instead of
`["C", "D"]`; a changed snapshot after the timers).

Run `mix test pieces/workflow/run-resource/test`, the tests of the ready
Pieces that depend on it (including the prerequisite's scenario of a cleanup
made obsolete between the engine's entries read and its phase read) (`assembly/run-engine`,
`workflow/run-approval-release`, with a disposable PostgreSQL), then
`mix check --piece "$(git merge-base origin/main HEAD)"` and
`git diff --check`. One independent full review: durable state, recovery and
concurrency.
