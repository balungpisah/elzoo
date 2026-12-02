# ELZ-519 — state/lease: the holder's write and complete refuse lease record kinds

- Dependencies: none

Closes #1220. A breaking change of the
ready Piece `state/lease` under its existing ID (`AGENTS.md` section 4: an
accepted input is refused). No stored format changes and no shipped caller
is affected.

## Outcome and scope

Facts checked on `main` at `ac5701ff`. Confirm each when you start. If one
differs, stop and ask.

- The lease kinds are `lease_claimed`, `lease_renewed`, `lease_seized` and
  `lease_released` (`lib/elzoo/lease/record.ex` 16-21). The consumer merges
  `Elzoo.Lease.kinds()` into the Store's fold, so the Store accepts them from
  any writer. `Record.lease_kind?/1` (`record.ex:31`) is called only on reads
  (`record.ex:90`, `memory.ex:314`).
- `Elzoo.Lease.write/4` (`lib/elzoo/lease.ex` 254-283) passes the caller's
  `records` to `Record.records/5` and `store_write`, with no kind check.
- `Elzoo.Lease.complete/4` (`lease.ex` 288-326) appends the caller's
  `records` followed by its own `lease_released{reason: terminal}`, with no
  kind check on the caller's records.
- `Elzoo.Lease.Memory.store_write/6` (`lib/elzoo/lease/memory.ex` 71-80) and
  `Elzoo.Lease.Postgres.store_write/7` (`lib/elzoo/lease/postgres.ex`
  232-245) are public, documented, and append the rows they are given.
- `single/3` and `sweep/5` of both adapters (`memory.ex` 50-53,
  `postgres.ex` 260-266 and 330-337) take a plan function that returns rows.
  Every lease operation (claim, seize, release, renew, claim_expired,
  complete) writes its own lease records through them. A test of
  `workflow/run-approval-release` (`run_approval_release_test.exs:1388`)
  wraps `Elzoo.Lease.Postgres.single/3`.
- `Record.records/5` builds the rows of every lease operation, including the
  lease's own lease records. The guard must not go there.
- Reproduced on the unchanged base (Memory double, manual clock): after
  expiry, `write/4` with a `lease_renewed` record returns `{:held, _}` and
  `status/2` reads `:active`; `write/4` with a `lease_released` record
  returns `{:held, _}`, `status/2` reads `:free` and a rival `claim/4`
  succeeds; `complete/4` with a `lease_claimed` record among its records
  returns `{:completed, _}`. See the issue for the output.
- No caller in the repository passes a lease kind to `write/4` or
  `complete/4`: `workflow/run` (`run.ex:647`), `workflow/run-resource`
  (`run_resource.ex:268`) and `workflow/run-approval-release`
  (`run_approval_release.ex:774`) pass fixed consumer kinds.

## The repair

1. `write/4` refuses `records` that contain a record whose kind is a lease
   kind: `{:error, {:invalid, :records}}`. The check runs after the fence
   check and before any Store call, clock sample or schema check, so nothing
   is written and the head revision does not move. One lease kind anywhere in
   the list refuses the whole list. Write the check as a total function:
   it looks at elements that match `{kind, _, _}` and leaves any other
   element to the existing validation, so a malformed list fails as it does
   today. `write/4` also maps `{:error, {:invalid, :records}}` from
   `store_write` to the same result; the existing `case` on the
   `store_write` result (`lease.ex` 258-281) has no clause for it, and
   without one the adapter refusal of item 3 raises `CaseClauseError`.
2. `complete/4` refuses the caller's `records` in the same way, with the same
   result, before the adapter's `single/3`. Its own terminal
   `lease_released` record is not a caller record and is still appended.
3. `Elzoo.Lease.Memory.store_write/6` and `Elzoo.Lease.Postgres.store_write/7`
   refuse rows of a lease kind with `{:error, {:invalid, :records}}` before
   any Store call (the Memory check runs before the owner call). `write/4`
   never reaches this, because of item 1; the check covers a direct caller of
   the adapter.
4. `single/3` and `sweep/5` of both adapters stay as they are: they take
   code, not records, and must write lease records. Mark them `@doc false`
   (keep the comment text as a code comment), and state in the README that
   they are internal steps of this Piece and, like a direct Store call,
   outside the supported Contract.
5. Documents:
   - `README.md`: the `write/4` and `complete/4` rows of the results table
     add `{:error, {:invalid, :records}}`; the sentence on the holder's
     `write/4` (after the transaction description) says that `write/4` and
     `complete/4` refuse lease kinds, so lease records come only from the
     lease operations; the boundary list states that code owning the Store
     can still append lease records through the Store's own `append`, which
     this Piece does not and cannot fence (the existing limit "cannot
     authenticate how a current fence was obtained").
   - `piece.json`: the `contract` names the refusal (for example "the
     holder's fenced write and the terminal complete, which refuse lease
     record kinds"), and the limit on revision fencing adds the Store
     `append` sentence. Add a `grounding` claim for the new test.
   - `## Changes` entry: the task ID; what breaks (`write/4`, `complete/4` and
     the adapters' `store_write` refuse lease kinds with
     `{:error, {:invalid, :records}}`; before, they appended them and changed
     the lease state without the gate); how to move (use `renew/4`,
     `release/3`, `seize/5` or `claim/4` for lease state; no shipped caller
     changes; no stored format change).

Files changed in `state/lease`: `lib/elzoo/lease.ex`,
`lib/elzoo/lease/memory.ex`, `lib/elzoo/lease/postgres.ex`,
`test/elzoo/lease_test.exs`, `test/elzoo/lease_postgres_test.exs`,
`README.md`, `piece.json`.

Paths: `pieces/state/lease/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256` and `note` equal to
`contract`; primary `job` kept), and the generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

1. On the unchanged base, record the reproduction (the commands and output
   of the scenarios in item 2 run against the base, each failing).
2. New scenarios, in `lease_test.exs` (Memory double, manual clock) and,
   where marked, also in `lease_postgres_test.exs` (store clock):
   - For each of the four lease kinds, `write/4` with a current fence and
     that one record returns `{:error, {:invalid, :records}}`; the head
     revision, `status/2` and the latest lease record are unchanged
     (Memory and PostgreSQL).
   - A list of a consumer record followed by a lease record is refused as a
     whole; the consumer record is not written.
   - Expired holder: claim with a short TTL, advance past expiry, then
     `write/4` with `lease_renewed` stamped now is refused, `status/2` stays
     `:stale` and a rival `claim_expired/5` takes the key (Memory).
   - `write/4` with `lease_released` is refused; `status/2` stays `:active`
     for the holder and a rival `claim/4` is refused with `:active`
     (Memory and PostgreSQL).
   - `complete/4` with a lease kind among its records is refused with
     `{:error, {:invalid, :records}}`; nothing is written and the lease stays
     held (`status/2` `:active`, the holder's fence still writes)
     (Memory and PostgreSQL).
   - `Elzoo.Lease.Memory.store_write/6` and `Elzoo.Lease.Postgres.store_write/7`
     called directly with a lease-kind row are refused; the head revision
     does not move.
   - Unchanged behaviour: `write/4` and `complete/4` with consumer kinds
     only still commit as before (the existing tests pass unchanged), and
     claim, renew, release, seize, claim_expired and complete still write
     their own lease records.
3. Negative controls, each a temporary edit that is reverted and never
   committed. Record each output. Item 3 also guards the `write/4` path
   (`write/4` calls the adapter's `store_write`, `lease.ex` 329-340), so the
   checks of items 1 and 3 mask each other; the controls are built so that
   each check still has one that fails without it.
   (a) Remove the checks of item 1 and of item 3 in both adapters together:
   the `write/4` scenarios fail (expired-holder, `lease_released` and the
   four-kind scenario).
   (b) Remove only the check of item 3 in one adapter: its direct-call
   scenario fails, and the `write/4` scenarios still pass because item 1
   refuses first.
   (c) Remove only the check of item 1: the refusals still hold because the
   adapter refuses. So the new `write/4` scenarios also assert that
   `write/4` refused before any adapter call: count the calls of
   `Elzoo.Lease.Memory.store_write/6` (and of
   `Elzoo.Lease.Postgres.store_write/7` in the PostgreSQL scenarios) with
   `:erlang.trace_pattern(mfa, true, [:call_count])` around the `write/4`
   call and assert zero. That assertion fails under (c). Do not use the
   Memory `test_hook`: its `:before_write` phase runs inside the owner, after
   the adapter's own check, so it does not fire under (c) either.
   (d) Remove the check of item 2: the `complete/4` scenario fails.
4. Dependent ready Pieces pass: `workflow/run`, `workflow/run-resource`,
   `workflow/run-approval-release` and every other ready Piece that the small
   gate selects for `state/lease`.
5. Run `mix test pieces/state/lease/test` (with `ELZOO_TEST_DATABASE_URL` on
   a disposable database), `mix check --piece "$(git merge-base origin/main HEAD)"`
   and `git diff --check`; report the commands and exit codes. Durable-state
   Piece with a fencing boundary: local small gate, full independent review
   (`AGENTS.md` section 6), green exact-head hosted `check-piece` and the
   automated review pass (or its authorized replacement) before the merge
   queue.

## Limits

- This does not authenticate a holder. Code that owns the Store term can
  still append any record, including a lease kind, with the Store's own
  `append`; the Contract states that and does not claim otherwise.
- No change to the reading, the gate, the Cure tables, the record format or
  any lease operation's result other than the new refusal.
