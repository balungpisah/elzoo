# ELZ-585 — runtime/dynamic-units: DY3 measures supervisor capacity rather than stale registry rows

- Dependencies: none

Closes #1489.

## Contract and scope

Fix DY3's race in the test, not the directory runtime: the dedicated DynamicSupervisor is the only capacity
authority. The scenario must independently demonstrate two live child slots across start/stop/restart, refusal
of another identity while at capacity, and recovered state. A stopped process's Registry row may remain until
OTP's linked Registry partition handles its exit; a raw Registry count is not a live-child count.

Facts checked on main at 1fe422af, Elixir 1.20.5:
- `pieces/runtime/dynamic-units/test/elzoo/dynamic_units_test.exs:326–450`: after terminating "two" and
  creating "three", the test kills "one", blocks its restart's offer, launches starts for "one" and "four",
  then calls Registry.count == 2 in both recovery paths. The earlier stop confirms the second PID is dead
  and supervisor active count is two, not that Registry has handled the stopped PID's exit.
- Pinned Registry.count/1 reads ETS size; Registry.Partition.handle_info({:EXIT, pid, ...}, ...) removes the
  dead registration asynchronously. Unique-key register replaces an old dead row for the same key synchronously,
  so restart of "one" can leave the stopped "two" as a third row. DynamicSupervisor checks map_size(children)
  against max_children before starting a new child; DynamicUnits.starter/6 maps :max_children to :capacity.
- Deterministic scratch probe on pinned Elixir, no Piece changes: a unique Registry and max_children: 2 supervisor
  with two transient named Agent children. Suspend the Registry partition (not the child supervisor), terminate
  "two", start "three", kill "one" and wait for its replacement registration. Before resuming the partition:
  raw count = 3, supervisor active/specs = 2, fourth start = {:error, :max_children}. Registry identities:
  "one" = live replacement, "two" = dead terminated PID, "three" = live third, "four" = absent.
  Resume the partition in after. This demonstrates a sufficient cause of the exact observed mismatch without
  admitting a third child. The old failure did not capture identities, so its particular third row is not known.

## Change

Keep the DY3 callback-failure, start/stop/route-capacity and state recovery assertions. In its restart portion:
- Match the actual replacement's offer by stream and PID distinct from the killed original using a bounded
  receive (remove the unbounded nested receive that can pick an unrelated/earlier offer).
- Use identities and liveness, not raw Registry.count, for the held-restart evidence: "one" must be the live
  replacement and "three" the live existing child; "two" may be absent or name the stopped dead PID only;
  "four" must not be registered as a live child. With recovery after init, obtain the actual supervisor
  children/spec count and the capacity refusal while the restart is still held, with PID identities checked.
  With recovery in init the supervisor is occupied: do not issue a synchronous count while holding it; retain
  the pending-start control, then require the capacity refusal and exact child identities/spec count after
  release. Preserve busy-or-same-replacement response for the restarting identity and snapshot == 11.
- After release, assert capacity response, exact active/spec count and exactly the two expected child PIDs;
  ensure no execution/Store row for "four", no live "two", and bounded eventual removal of the old "two"
  row. On mismatch report a safe snapshot of Registry identities/liveness and supervisor children when
  responsive. Do not paper over a true live third child by polling until it disappears.
- Add a deterministic DY3 control for delayed registration cleanup using the real Registry partition:
  arrange the partition suspension after "one" and "two" are registered, before the termination of "two";
  hold through the restart assertion. Resume it in an after cleanup even on failure. Observe the actual
  stale "two" row with dead PID, two live supervisor children and no admission of "four"; show it disappears
  after resume. Keep the ordinary non-suspended DY3 scenario as well (shared test helper only if it reduces
  duplication). No new runtime hook. If the test demonstrates actual excess live admission despite the
  pinned supervisor cap, investigate and repair within this Piece's lane, not by weakening assertions.

Paths: `pieces/runtime/dynamic-units/test/elzoo/dynamic_units_test.exs`.
No runtime, manifest, README, index or shared-path change intended.

## Acceptance

1. Existing DY3 including starting/stopping/restarting cases passes with the exact identities, two specs
   and live children, the :capacity response and no fourth execution, restored snapshot and eventual stale-row
   cleanup. The deliberately delayed Registry cleanup case independently demonstrates raw count 3 while the
   contract evidence still passes. Exercise the currently pinned after-init path; retain the old init-path
   test semantics without claiming that unpinned runtime was run.
2. Negative controls, temporary then reverted: restore the raw count equality in the delayed-cleanup case,
   get the expected 3 vs 2 assertion failure; relax the test pool's max_children from 2 to 3 in the held-restart
   control and show the capacity/extra-live-child assertion fails while the restart is held (use a separate
   held-restart fixture so the earlier capacity setup does not mask the regression). Omit the ordinary
   stale-cleanup resume in the delayed case and show that the bounded stale-row-removal assertion fails;
   retain independent unconditional outer safety cleanup to resume the partition and release held children
   even under that mutation. The raw-count mutation must fail with actual 3 versus expected 2.
   Do not make an assertion-removal mutation on an otherwise correct fixture. If testing the identity
   checker separately, use an explicitly wrong-membership fixture. A diagnostic on the in-init branch must
   not synchronously query its occupied supervisor. Never poll away a live extra child.
3. Run `mix test pieces/runtime/dynamic-units/test`, and repeat DY3's ordinary and delayed scenarios using
   one launch with `--repeat-until-failure 20` (also under ordinary concurrent local check load where
   available), record commands and exits. Run the Piece gate, `git diff --check`, and review.
   Run the copied aggregate shard containing this Piece using the existing shard selection (or cite exact-head
   full hosted evidence of it); don't claim a selected gate alone runs that shard. No weakening of test
   timeout/receive guarantees or other DY cases.

## Limits

This is a deterministic finite control of a known OTP Registry cleanup ordering, not proof of historical
failure cause or a universal timing bound. The registry remains an identity index, not the capacity authority.
