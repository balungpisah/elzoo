# ELZ-505 — assembly/run-engine: a live result or transcript read at the action bound does not replay the whole journal

- Dependencies: ELZ-496, ELZ-504

Defect #1198, item 3 (`RoomBoundsTest` "with one more slot used the tip gets
the rollover message first", `room_bounds_test.exs:76`: `Room.rollover/3`
returned `{:error, {:engine, :no_reply}}`). The PR refers to #1198. The
coordinator closes #1198 when the last of its repair tasks merges.

Owner decision: repair the read cost. Do not declare it as a Limit.

## Outcome and scope

A repair of the ready Piece `assembly/run-engine`, in place under the same
Piece ID. One Piece directory. It depends on ELZ-496 and on the run-engine
unit-call-limit task only because all of them change `lib/elzoo/run_engine.ex`
and `README.md`.

Facts checked on `main` at `ac5701ff`. Confirm each when you start (line
numbers can move: confirm the code they name). If one differs, stop and ask.

- `Room.call/1` turns any exit of an engine call into `:no_reply`
  (`pieces/delivery/room/lib/elzoo/room.ex` 619-626). After the Run has
  settled, `Room.rollover/3` (130-167) calls `RunEngine.status/1`, then
  `RunEngine.result/3` (in `ending/3`, line 388), then `RunEngine.transcript/3`
  (in `settle_claimed/4`, line 442). These are the **first** result and
  transcript reads of that Run. Each waits at most the engine's fixed
  60,000 ms. For a live engine the only exit is that limit, unless the engine
  crashes.
- `result/3` and `transcript/3` run in the engine process, through
  `read_retained/4` (about line 6625) to `Elzoo.RunEngine.ResultReader`
  (about line 7099).
  - Its `read_retained/9` (about line 7165) calls
    `read_unit_history(unit_store, unit_stream, 1, ...)` (about line 7181,
    defined at 7501). That reads, decodes and folds the Unit journal from its
    first record, one record per page, on every read.
  - It charges every record against `limits` (`charge/3`, about line 8853) and
    rechecks the head (`recheck_head/6`, about line 8823).
- **Measured** at the test's 212 slots, on one scheduler (`+S 1:1`) of a quiet
  host:
  - `Room.rollover/3` took 15,126 ms: `result` 7,524 ms and `transcript`
    7,492 ms. A `status/1` straight after the Run settled took 0 ms.
  - An eprof of one `result/3` (12,422 ms under profiling) is CPU in the
    engine process: `erlang:binary_to_term/2` 18% (3,445 calls, about 535 µs
    each), Jason string decode 15%, `crypto:hash_update_nif/2` 8%,
    `String.valid_utf8?/1` 5%, `DurableLog.Codec.canonical_bytes/1` 4%, over
    1,722 `DurableUnit.decode/1` calls.
- The README says the 60,000 ms limit "is not a bound on the work" (lines
  1268-1273). At the declared bounds (64 active, 256 lifetime actions), one
  read costs 7.5 s or more of one core.
- **Evidence: likely only.** An exit at 60 s needs about an 8× slowdown. That
  is plausible at the load of 15 to 40 that #1204 reports, but it was not
  reproduced. A crash of the engine would also give `:no_reply`, and the
  reporting run kept no log, so a crash is not ruled out.

## The repair

Make a live `result/3` and `transcript/3` of a Run at the action bound cost no
more than the records committed since the engine last brought its verified
fold up to date. This includes the first read after the Run settles. Keep
everything the read checks today: provenance, the stable head and
`recheck_head`, the limits charged over the whole retained history, and the
`:history` and `:unavailable` answers.

- **Allowed:** an engine-process verified fold of the Unit history.
  - It is kept up to date by reading back and verifying (as
    `read_unit_history` does) only the records after its last verified
    revision.
  - It is advanced after each of the engine's own commits (reading back and
    verifying only the records it has just committed), and also at a read when
    records were added by anything else.
  - It also keeps the transcript entries, the provenance candidates and the
    charged counters.
  - An engine started on an existing journal builds it once, by one full
    replay, at its start. Group 1(a) applies to such an engine too, after its
    start. (Advancing it only at reads, or building it at the first read, fails
    group 1(a): the Room's first `result/3` would then decode the whole
    journal.)
- **Not allowed:**
  - an answer for a head that the fold did not verify;
  - skipping the limit charge of records already folded (charge the carried
    counters);
  - answering past a pruned prefix that today's read refuses with `:history`;
  - any change to the cold `read_result/3` and `read_transcript/3`.
- **README:** replace the read paths' cost sentence: a live read costs the
  records since the engine's last update of the fold, and a cold engine
  replays once.
- **`piece.json`:** the test claim names the new test file.
- **Index row:** the `entries` row gets the new `manifest_sha256`; regenerate
  the index files.
- **Test file:** put the new scenarios in a **new test file**, listed in
  `piece.json` `files` and its test grounding, so that this task does not edit
  `run_engine_test.exs`.

Paths: `pieces/assembly/run-engine/**`, its `entries` row in
`docs/plans/release-plan.json`, and the generated `LEDGER.md`,
`docs/plans/views.md` and `docs/plans/dependencies.mmd`.

## Acceptance

1. **`live_read_decode_bound`**: count `Elzoo.DurableUnit.decode/1` calls in
   the engine process (`:erlang.trace_pattern` call counts: a count, not a
   time) on a Run driven through the public API. The PR states C and C2.
   a. On a Run settled at 200 or more slots, with no engine restart since its
      start, the first `result/3`, then `transcript/3`, then a second
      `result/3` with no new record, each decode at most C records.
   b. After k new records, a read decodes at most k + C.
   c. The counts of (a) at 50 slots and at 200 slots are equal, so they do not
      depend on the history's length.
   d. Driving a Run from start to 200 slots, the engine's total decodes
      (commits and reads included) are at most C2 × records + C: linear, not
      quadratic.
2. **`read_answers_unchanged`**: for the existing result and transcript
   scenarios, the answers equal the base's answers byte for byte. That
   includes a pruned history (`:history`), a failed head recheck
   (`:unavailable`) and a changed Attempt.
3. **`stale_fold_refused`**: a record appended by a replacement Unit under the
   fold, and a prefix pruned after the fold was built, each give the base's
   answer (`:unavailable` or `:history`), not the folded one.
4. Record, before and after, as a measurement and not a pass condition: the
   `Room.rollover/3` time at 212 slots with `+S 1:1`, and the engine's decode
   count during it. Also record `mix test pieces/delivery/room/test/elzoo/room_bounds_test.exs`.
5. Negative control, a temporary edit that is reverted: drop the reuse, so that
   every read replays from revision 1. Group 1(a) then counts about the whole
   record count, 1,700 or more at 212 slots.
6. `mix test pieces/assembly/run-engine/test`, `mix test pieces/delivery/room/test`,
   `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, with a green exact-head `check-piece`. One full independent review:
   durable state and read integrity.

## What would show that this did not fix the report

The repair is for the measured cost. If `Room.rollover/3` at the slot edge
again returns `{:engine, :no_reply}` after this task, while the decode count of
group 1 holds, the exit was not the read's 60 s limit. Then either an engine
crashed, or another call in the rollover was slow. The next report must keep
the engine's crash log and time each engine call of the rollover.
