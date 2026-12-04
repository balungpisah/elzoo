# ELZ-505 — assembly/run-engine reuses attested Unit prefixes for live result and transcript reads

- Dependencies: ELZ-496, ELZ-504, ELZ-568

Defect #1198, item 3 (`RoomBoundsTest` "with one more slot used the tip gets
the rollover message first", `room_bounds_test.exs:76`: `Room.rollover/3`
returned `{:error, {:engine, :no_reply}}`). The PR refers to #1198. The
coordinator closes #1198 when the last of its repair tasks merges.

Owner decision: repair the read cost. Do not declare it as a Limit.

## Outcome and scope

A repair of the ready Piece `assembly/run-engine`, in place under the same
Piece ID. One Piece directory. ELZ-496 and ELZ-504 precede edits to the same
source and README. ELZ-568 supplies the optional Store operation and its
PostgreSQL implementation. It must merge before implementation resumes:
a committed earlier row can be replaced or removed under an unchanged head,
and the existing answers require the reader to observe that damage.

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

On a Store that attests an unchanged Unit prefix without scanning it, make
live `result/3` and `transcript/3` verify only the Unit rows added since the
last verified fold, including on the first read after settlement. Bind the
fold to the identity supplied with its verified pages. Reuse it only for the
same authoritative Store and stream when the identity still matches, the
current head covers the cached revision, and low-water remains zero.

Where attestation is unsupported, unavailable or malformed, or its identity
or stable head changes during verification, discard the cached prefix and
any staged updates and restart at revision 1 with the existing ordinary
read, verification and answer path. This includes a legacy provider or wrapper
and PostgreSQL without the ELZ-568 migration. Never attach a new identity to
rows rebuilt by ordinary replay. Preserve existing scope and limit validation,
the cumulative record and canonical byte charges for the entire retained
history, provenance, and all existing answers. Keep the outer owner and
Attempt recheck, live completion and evidence reads and their existing
rechecks. A Unit identity says nothing about another stream or Store.

- **Allowed:** an engine-process verified fold of the Unit history.
  - On the attested path, build from revision 1 and advance over the suffix
    using the existing row verifier. Every page of either operation must
    carry the same identity and stable head for that read. Finish with a
    fresh empty-tail read that checks the identity and head together before
    publishing the fold or answering, even for a zero-row suffix. The head
    may advance between reads as verified appends occur. A fresh identity
    after invalidation requires a fresh attested replay from revision 1.
  - On an attesting Store, advance after each of the engine's own commits
    and at read time for rows added by another writer. Keep the transcript
    entries, provenance candidates and charged counters with the fold.
  - On an attesting Store, an engine starting on an existing journal builds
    the fold at startup with one full replay while the identity is stable.
    An optimization failure cannot change an otherwise valid startup or
    commit. A failed build leaves no reusable fold.
- **Not allowed:**
  - an answer for a head that the fold did not verify;
  - skipping the limit charge of records already folded (charge the carried
    counters);
  - answering past a pruned prefix that today's read refuses with `:history`;
  - any change to the cold `read_result/3` and `read_transcript/3`.
- **README:** describe suffix-only Unit verification and decode work on a
  stable attested prefix, startup replay on that path, and ordinary full
  replay when identity cannot be reused. A mutation on another stream can
  conservatively invalidate the prefix. Transcript projection and the
  returned output still scale with the transcript. Keep the cold readers
  and their replay requirements.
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

1. **`live_read_decode_bound`**: use an actually migrated PostgreSQL Unit
   Store. Assert the production `DurableLog.read_with_prefix_identity/4`
   succeeds for the measured journal. Count `Elzoo.DurableUnit.decode/1` calls
   in the engine process using `:erlang.trace_pattern` on a Run driven through
   the public API. State C and C2. For a stable identity:
   a. On a settled Run with at least 200 slots and no restart, the first
      `result/3`, the next `transcript/3`, and a second `result/3` without a
      new record each decode at most C records.
   b. After k new rows, a read decodes at most k + C.
   c. The counts in (a) at 50 and 200 or more slots are equal.
   d. From start to at least 200 slots, total engine decodes including
      commits and reads are at most C2 × records + C.
   e. Reopen a settled journal, observe the one startup replay and repeat
      the first-read checks in (a) on the reopened engine.
2. **`read_answers_unchanged`**: retain the existing scenarios and compare
   live answers byte for byte with ordinary replay. Warm a real attested
   fold and independently perform a coherent earlier-row replacement and
   an earlier-row deletion without moving revision or low-water. Both
   live APIs must match ordinary replay, including rejection of the gap.
   Cover pruning, failed ordinary head recheck and changed Attempt.
   Warm a fold with no new Unit records, then independently tighten the
   record and byte limits past its carried charges and assert the same
   `:read_limit` answers as ordinary replay.
3. **`stale_fold_refused`**: retain replacement Unit append and pruning
   scenarios. Use a deterministic Engine-level barrier to commit an
   earlier-row mutation after the initial attested observation and before
   the final empty-tail observation, with revision and low-water unchanged.
   Check that the answer equals ordinary replay and does not use the
   staged fold. Exercise a page carrying a different identity during a
   multi-page construction or suffix advance. Exercise a legacy wrapper
   or an unmigrated Store, and a previously warm migrated Store whose
   attestation subsequently fails. In both cases prove the ordinary
   revision-1 read occurs and returns its existing answer.
4. Record before and after times and engine decode counts for the
   212-slot `Room.rollover/3` fixture with `+S 1:1`. Use only the RunEngine
   test-support lane to enable the ELZ-568 migration for the disposable Unit
   journal before its first Store use. For example, use an opt-in test-only
   migration in the RunEngine fixture shared by Room, immediately after its
   base migration. Migrate the Unit journal's own prefix, separate from the
   mailbox prefix. Apply marker read grants if the Unit fixture uses a
   restricted role. In the measured fixture assert the actual Unit Store's
   production identity operation succeeds. During the rollover's live result
   and transcript calls, observe the production attested reads and verify
   that neither call falls back to ordinary revision-1 replay. Keep any measurement instrumentation outside committed
   Room files. Also run the uninstrumented `room_bounds_test.exs` with its
   ordinary setup for compatibility. Times are observations.
5. Negative controls, reverted after recording: force a full replay on the
   supported fixture and show the first-read decode assertion fails.
   Independently omit the Engine's final identity comparison while keeping
   the head check, and show the unchanged-head race fails at its answer
   assertion.
6. `mix test pieces/assembly/run-engine/test`, `mix test pieces/delivery/room/test`,
   `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, with a green exact-head `check-piece`. One full independent review:
   durable state and read integrity.

## What would show that this did not fix the report

The repair reduces measured Unit decode work. If `Room.rollover/3` still
returns `{:engine, :no_reply}` at the slot edge, the next report should keep
the engine's crash log and time each engine call. Even when the decode
bound holds, a read may still reach its 60 s limit through lock waits, I/O
or other work. Record which call exited and whether the engine crashed.
