# ELZ-504 — assembly/run-engine: the engine waits for its Unit's steps as long as its own call limit, not GenServer's 5 s default

- Dependencies: ELZ-496, ELZ-501, ELZ-502

It depends on ELZ-502 only because both change files of `assembly/run-engine`
(the same Piece directory); it uses nothing that ELZ-502 adds.

Defect #1191 (`RunHostColdReadsTest` PostgreSQL case got
`{:error, :delivery_unknown}` under host load). It is a library bound that the
run-host test exposed, held in two Pieces: run-engine waits on its Unit with
5 s, and the Unit waits on its Writer with 5 s. The durable-unit draft moves
the inner bound. This task moves the outer one. The PR closes #1191.

## Outcome and scope

A repair of the ready Piece `assembly/run-engine`, in place under the same
Piece ID. One Piece directory, no other Piece and no shared path. It depends on:

- the durable-unit draft, which adds `DurableUnit.step/4` and `snapshot/2` and
  makes a step's own Writer calls use the step's limit;
- ELZ-496 (pull request #1211), only because both change `lib/elzoo/run_engine.ex`
  and `README.md`.

Facts checked on `main` at `ac5701ff` (lines of
`pieces/assembly/run-engine/lib/elzoo/run_engine.ex`; confirm the code if the
numbers moved). Confirm each when you start, after both dependencies have
merged. If one differs, stop and ask.

- **The engine calls its Unit with GenServer's 5,000 ms default:**
  - `DurableUnit.step/3` in the ingress path (about line 2842) and in
    `do_commit/3` (about line 5401);
  - `DurableUnit.snapshot/1` at the engine's start (about line 1986, whose
    exit fails the start) and in `read_unit_state/1` (about line 5627).
- **What an exit of each step gives today:**
  - in `do_commit/3`, the engine halts `:delivery_unknown` and returns
    `{:error, :delivery_unknown, ...}` (lines 5427-5430), and the input that
    runs the drain replies `{:error, :delivery_unknown}`;
  - an exit of the input's own step (about line 2842) is caught in `ingest/5`
    and replies `{:indeterminate, :delivery}` (lines 2420-2422).
- **The `read_unit_state/1` snapshot (5624-5640) is not part of this repair.**
  Its exit is answered by `recover_snapshot/1` (5656-5665), a durable read of
  the same last committed state that starts nothing and never halts ("A read
  never halts the engine").
- **The Unit's inner limit decides the reply too.** The Unit calls its Writer
  (the Store append, then the model read) with 5,000 ms. An exit there ends the
  step `{:indeterminate, :storage_unknown}` (`durable_unit.ex` 195-219), and the
  engine then halts `:storage_unknown` (`storage_failure/2`, lines 5445-5446),
  whatever limit the engine passes. The durable-unit dependency moves that
  bound with the step's limit.
- **The README asks for a longer limit.** It gives the engine's callers one
  fixed 60,000 ms limit, because an input at the bounds took 4.2 to 5.0 s,
  "most of it the journal write path of the owners below this Piece", and "the
  5,000 ms default of `GenServer.call/2` would be too near for any caller"
  (lines 345-353). The caller's call `input/4` uses `@call_limit` 60,000
  (lines 52, 56-57).
- **Mechanism forced, not the real trigger.** A temporary one-time 5,500 ms
  delay in the Unit's `handle_call({:step, ...})` of the first drain step (ID
  `"gate:..."`) made `RunHost.input(host, :e2e, "start", ...)` reply
  `{:error, :delivery_unknown}`, the reported reply. A slow Store write on a
  loaded host reaching 5 s is likely, not reproduced: twelve runs with in-VM
  CPU load passed.

## The repair

- Pass the engine's `@call_limit` (60,000 ms) at the two `DurableUnit.step`
  sites (about lines 2842 and 5401) and at the start snapshot (about line
  1986), through the new optional argument. Leave `read_unit_state/1`'s
  snapshot as it is.
- An exit by that limit keeps today's handling (`:delivery_unknown` halt,
  `{:indeterminate, :delivery}`, a failed start). Only the bound moves.
- The caller's own call to the engine also has 60,000 ms and began first. So a
  Unit step that ends only by the new limit makes the caller's call exit first,
  an uncertain outcome as README 345-358 already says, before the engine halts.
  Say this in the README.
- README: in the 60,000 ms paragraph (lines 345-358), one sentence that the
  engine waits for its Unit's steps and its start snapshot with the same limit,
  and the sentence above.
- `## Changes`: one entry under the breaking-change rule of `AGENTS.md` section
  4, because a failure guarantee changes. A Unit step or start snapshot slower
  than 5 s no longer halts the Run or fails the start. How to move: nothing;
  nothing that was accepted is refused.
- `piece.json`: the test `grounding` names the new test file and scenarios.
  `contract` and the Piece ID stay.
- The Piece's `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` (keep its primary `job`). Regenerate the index files.
- Put the new scenarios in a **new test file** (for example
  `test/elzoo/run_engine_unit_limit_test.exs`), listed in `piece.json` `files`
  and in its test grounding, so that this task does not edit
  `run_engine_test.exs`, which the busy-stop task changes, beyond one
  exception:
- `run_engine_test.exs` traces `{DurableUnit, :step, 3}` and
  `{DurableUnit, :snapshot, 1}` in the helper `elz217_count_engine_calls/2`
  (line 3871 on `main` at `ac5701ff`) and in the tests
  "one_state_read_per_commit: snapshot calls per input stay within applied
  records plus 2" (lines 4018-4019) and "one_decode_per_round: Jason.decode!/1
  calls in engine stay within 1 per request in a round" (line 4083). This task
  makes the engine call `step/4` and `snapshot/2`, so those traces are updated
  to the new arities in this task.

Paths: `pieces/assembly/run-engine/**`, its `entries` row in
`docs/plans/release-plan.json`, and the generated `LEDGER.md`,
`docs/plans/views.md` and `docs/plans/dependencies.mmd`.

### Not in scope

The engine's calls to the Run owner (`Elzoo.Run.status/2` and `command/2`,
`pieces/workflow/run/lib/elzoo/run.ex` 29-30, also GenServer's default) were
not on the forced path. They need their own task in `workflow/run` if they are
seen failing. List them in the PR.

## Acceptance

Run on the disposable PostgreSQL. Hold the append with a Store `test_dispatch`
that blocks until the test sends a message, not a sleep, and release it after
5,500 ms.

1. **`slow_drain_step_applies`**: the first drain append after an input's own
   append is held 5,500 ms. The input replies `{:ok, :applied}`, `status/1`
   shows no halt, and the Run goes on.
2. **`slow_ingress_step_applies`**: the input's own append (the step at about
   line 2842) is held 5,500 ms. The input replies `{:ok, :applied}`, not
   `{:indeterminate, :delivery}`.
3. Negative controls, temporary edits that are reverted:
   - keep the default limit at the step site of group 1: it then gives
     `{:error, :delivery_unknown}`;
   - keep it at the step site of group 2: it then gives `{:indeterminate, :delivery}`;
   - with the engine change kept, make the Unit's Writer append keep its 5 s
     default (the durable-unit change reverted locally): group 1 then gives
     `{:error, :storage_unknown}`. This shows that both bounds are needed.
4. Every existing test of the Piece passes (`mix test pieces/assembly/run-engine/test`),
   and `mix test pieces/assembly/run-host/test/elzoo/run_host_cold_reads_test.exs`
   passes.
5. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one independent review:
   durable state, unknown outcomes.

## What would show that this did not fix #1191

The repair is for the forced mechanism. If, after this task and the durable-unit
task merge, the cold-reads test fails again with `{:error, :delivery_unknown}`,
the halt came from another path. Candidates:

- `finish_run/3`'s uncommitted evidence (about line 4575);
- the protocol-2 catch-all of `commit_fenced_input/3` or `commit_local_work/3`
  (about lines 2216 and 2295);
- an engine that halted earlier.

The next report must then name the halt's origin. Ask its reporter to record
`RunHost.status/2` and the engine's `halted` value at the failure.
