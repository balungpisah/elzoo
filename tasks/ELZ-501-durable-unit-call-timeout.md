# ELZ-501 — runtime/durable-unit: a step and a snapshot take an optional call limit, which also bounds the step's own Writer calls

- Dependencies: ELZ-457

Prerequisite of the run-engine repair of #1191 (draft
ELZ-504). The PR refers to #1191 and does not
close it. It depends on ELZ-457 (pull request #1208): both change
`lib/elzoo/durable_unit.ex`, `README.md`, `piece.json` and
`test/elzoo/durable_unit_test.exs`, and only after ELZ-457 is the Unit's model
read `Writer.query/3`, which takes a limit.

## Outcome and scope

A change of the ready Piece `runtime/durable-unit` under the same Piece ID, in
`pieces/runtime/durable-unit/**`. One Piece directory, no shared path.
`state/event-log` is not changed: its `Writer.append/4` and `Writer.query/3`
already take a limit.

Facts checked on `main` at `ac5701ff`, and on the diff of pull request #1208.
Confirm each when you start, after ELZ-457 has merged. If one differs, stop and
ask.

- `Elzoo.DurableUnit.step/3` is `GenServer.call(server, {:step, input_id, input})`
  and `snapshot/1` is `GenServer.call(server, :snapshot)` (`durable_unit.ex`
  11-12). Both use GenServer's 5,000 ms default, and the caller cannot pass
  another limit.
- A step makes up to four Writer calls before it replies:
  - one append of the `"input"` record and, when the transition runs, one of
    the `"result"` record (`intake/3`, about lines 145 and 170);
  - each append is `append/4` (lines 195-213): `Writer.append(state.writer, [{kind, 1, bytes}], items)`
    and then a read of the model.
- The model read is `Writer.snapshot(state.writer).model` on `ac5701ff` (line
  198). After ELZ-457 it is `model/1` over `Writer.query(writer, & &1)`.
- `Writer.append/4` defaults its limit to 5,000 ms and `Writer.query/3` to
  5,000 ms (`pieces/state/event-log/lib/elzoo/durable_log/writer.ex` 10-11 and
  20). `Writer.snapshot/1` takes none (line 13).
- The Store append runs inside the Writer process. An exit of any of these
  calls is caught by `writer_call/1` (lines 215-219) as
  `{:indeterminate, :storage_unknown}`, and the Unit stops
  `:durable_unit_indeterminate` (line 211).
- The Store's own bound is longer than 5 s: the PostgreSQL view of
  `integration/sql` uses a 30,000 ms transaction timeout
  (`pieces/integration/sql/lib/elzoo/durable_log/postgres.ex` line 447).
- The README says a caller timeout or exit without a reply is uncertain, not a
  safe rejection, and that there is "No timeout policy layer" (lines 77-78).
- `assembly/run-engine` calls `step/3` (`run_engine.ex` 2842, 5401) and
  `snapshot/1` (1986, 5627). Its README (lines 345-353) measured an input at its
  bounds at 4.2 to 5.0 s, "most of it the journal write path of the owners below
  this Piece", and calls the 5,000 ms default "too near for any caller". #1191
  was a step that crossed 5 s.

## The change

- New functions `step(server, input_id, input, timeout)` and
  `snapshot(server, timeout)`, keeping `step/3` and `snapshot/1` as today.
  `timeout` is a non-negative integer of milliseconds or `:infinity`, checked by
  a guard. It is passed to `GenServer.call/3` unchanged.
- A step called with a `timeout` waits for each of its own Writer calls (every
  `Writer.append/4` and every model read through `Writer.query/3`) with that
  same `timeout`. For example `step/4` sends `{:step, id, input, timeout}`, and
  `append/4` passes `timeout` to both Writer calls. `step/3`, and the
  `{:durable_unit_input, ...}` info form, keep 5,000 ms for every call.
- Only the bound moves. An exit of a Writer call is still
  `{:indeterminate, :storage_unknown}` with the same stop, and an exit of the
  caller's call is still uncertain. The change passes a limit through and adds
  no policy, so the README's "No timeout policy layer" stays true.
- README: in "Intake, commit and failure", the optional limit, and that it also
  bounds the Unit's Writer calls of that step.
- `## Changes`: one entry under the breaking-change rule of `AGENTS.md` section
  4, because a failure guarantee moves. A Writer call between 5 s and the given
  limit now commits instead of ending indeterminate. How to move: nothing,
  because `step/3` and `snapshot/1` are unchanged.
- `piece.json`: the `contract` names the optional limit, and the test claim
  names the new scenarios.
- The Piece's `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/runtime/durable-unit/**`, its `entries` row in
`docs/plans/release-plan.json`, and the generated `LEDGER.md`,
`docs/plans/views.md` and `docs/plans/dependencies.mmd`.

### Not in scope

`checkpoint/1` and `offer_pending/1` keep their arity (no caller asks for a
limit). The Writer's start and the recovery model read in `init/1`. Changing
any caller.

## Acceptance

Use the test file's `BarrierStore` (`durable_unit_test.exs` 33-72, an append
held by `:block` until `:continue`), not a sleep.

1. **`step_waits_past_default`**: hold the Unit's input append at the barrier.
   While it is held:
   a. `step/4` with `timeout` 100 exits `{:timeout, {GenServer, :call, [_, _, 100]}}`;
   b. in a second Unit, `step/4` with `:infinity`, started in a Task, is still
      waiting 5,100 ms after the hold began, and replies `{:ok, :applied}` after
      the barrier is released;
   c. `step/3` under the same 5,100 ms hold ends `{:indeterminate, :storage_unknown}`
      or exits, as today.
2. **`snapshot_waits_past_default`**: while a step started with `step/4` and
   `:infinity` is held at the barrier (a `step/3` would stop the Unit at 5 s,
   `durable_unit.ex` 211 and 101-105), `snapshot/2` with `:infinity` from a
   second caller is still waiting
   5,100 ms later, and returns the state after the release. `snapshot/2` with
   100 exits `{:timeout, {GenServer, :call, [_, :snapshot, 100]}}`.
3. **`invalid_timeout`**: the guard on both functions refuses a negative or
   non-integer limit (other than `:infinity`) with `FunctionClauseError` in the
   caller, before any message reaches the Unit, and the Unit is unchanged.
4. Every existing test of the Piece passes: `mix test pieces/runtime/durable-unit/test`
   exits 0.
5. Negative control, a temporary edit that is reverted: pass the default
   instead of `timeout` to `Writer.append/4`. Group 1(b) then ends
   `{:indeterminate, :storage_unknown}`.
6. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one review (durable state,
   unknown outcomes).
