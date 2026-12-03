# ELZ-556 — CI: `assembly/run-engine` gets an aggregate shard of its own and `shard_size` goes to 35, so every shard stays under its budget on a slow runner

- Dependencies: ELZ-542

Closes #1358.

The order with the open tasks that touch the same paths:
- **ELZ-543** (#1309) adds `root_shard_size` and `root_heavy` to the same `test/support/aggregate_shards.json`,
  changes the "exactly two keys" check of both partition readers, and edits `docs/development/10-symbolic-ci.md`.
- **ELZ-554** (#1355), **ELZ-463** (#1142) and **ELZ-544** (#1312) edit `docs/development/10-symbolic-ci.md`.

This task merges first: it is small and it ends a live budget warning. Its only dependency is ELZ-542. The
coordinator publishes an amendment of ELZ-543 with this task (amendment 44), which adds this task to ELZ-543's
`- Dependencies:` line. ELZ-543 then keeps this task's `shard_size` and `heavy` values and adds its own keys beside
them. ELZ-554, ELZ-463 and ELZ-544 merge `main` after this task.

## Outcome and scope

A change of the shared constants file `test/support/aggregate_shards.json` and of the CI guide. It is never
docs-only: the constants are read by the root tests, `mix check --part aggregate`, the plan job, the queue and the skip
decision. It takes the full/affected local gate and the full hosted check of `AGENTS.md` sections 1 and 5 for CI
changes. No Piece, index row or Piece Contract changes. No script, workflow, test or limit changes: the
partition rule, the 1,800,000 ms shard limit and the 900 s budget stay as they are.

This is the constant change that the coordinator rule for budget warnings asks for
(`docs/development/13-coordinator.md`, "Aggregate shard budget warnings (ELZ-542)"). The same shard (5 of 5) warned
three times on 2026-12-03, and the rule says to change `shard_size` or `heavy`, never the limit. The coordinator also
decided that no shard may stay at a size that is expected to warn on a slow runner. So this task sizes both
constants from the measured times.

Facts checked on `main` at `130702ea` (ELZ-542 merged). Confirm each when you start. If one differs in substance, stop
and ask.

- `test/support/aggregate_shards.json` is `{"shard_size": 40, "heavy": ["assembly/checked-command"]}`. With 153 ready
  IDs, `scripts/aggregate-shards.py list` gives K = 5: the heavy shard and four shards of 38 IDs.
  `assembly/run-engine` is in shard 5.
- **The three warnings.** All three ran on slow-class runners (`mix setup` 68, 73 and 71 s), and the totals rise:

  | Run | Head | Shard 5 total | `mix setup` | Top 20 slowest modules |
  | --- | --- | --- | --- | --- |
  | 47103233007 | `daed9c3b` | 920.3 s | 68 s | 723.5 s |
  | 47110684656 | `6013e4b2` | 983.0 s | 73 s | 778.2 s |
  | 47123226127 | `671b3547` (the queue's run for the merge of ELZ-542) | 989.8 s | 71 s | 758.0 s |

- **`assembly/run-engine`.** In run 47123226127 its six modules in the slowest list took about 474 s of shard 5's
  989.8 s:
  - `Elzoo.RunEngineTest` 324.0 s;
  - `Elzoo.RunEngineStopAttemptTest` 91.1 s;
  - `Elzoo.RunEngineMessagesTest` 13.9 s;
  - `Elzoo.RunEngineExpiryReportTest` 12.3 s;
  - `Elzoo.RunEngineReadFailureTest` 11.9 s;
  - `Elzoo.RunEngineDeadlinesTest` 6.7 s.

  The next largest modules in the shard are `Elzoo.ApprovalTest` (about 58 s), `Elzoo.ApprovalPruneTest` (about 48 s)
  and `Elzoo.WebhookInTest` (about 46 s).
- **The other shards are not far behind.** Shard 2 took 684.4 s on a fast runner in run 47123226127 (`mix setup`
  53 s); at the slow-runner factor of about 1.45 that is about 990 s, over the budget. In the same runs shards 3 and 4
  took 290 to 640 s.

  | Run | Shard 1 | Shard 2 | Shard 3 | Shard 4 | Shard 5 |
  | --- | --- | --- | --- | --- | --- |
  | 47103233007 | 315.1 s (58 s) | 652.1 s (51 s) | 640.3 s (73 s) | 294.3 s (50 s) | 920.3 s (68 s) |
  | 47110684656 | 331.0 s (57 s) | 722.1 s (71 s) | 442.3 s (51 s) | 338.6 s (58 s) | 983.0 s (73 s) |
  | 47123226127 | 248.4 s (51 s) | 684.4 s (53 s) | 435.7 s (51 s) | 290.0 s (50 s) | 989.8 s (71 s) |

  Each cell is the shard consumer's total and, in brackets, the job's `mix setup` seconds. Shard 1's total is its own
  tests; its whole-catalogue test took another 69.6 to 76.4 s.
- No test pins K or the heavy list:
  - `test/export_test.exs` builds its shard tests from the Registry.
  - The partition test in `test/check_selection_test.exs` reads the heavy list from the constants file, and so does
    `scripts/test-aggregate-shards.py`.
  - The `2/5` strings in `test/check_selection_test.exs` and `test/export_test.exs`, and the `1/5` marker in
    `scripts/test-ci-runners.py`, are fixture values that the tests substitute or build themselves.
  - The plan job writes the matrix from the constants.

## The change

1. **The constants.** Set `heavy` to `["assembly/checked-command", "assembly/run-engine"]`, in that order, and
   `shard_size` to 35.
2. **How they were sized.**
   - **The measured time of each ID.** For each of the three runs and each shard, every module in the printed slowest
     list was assigned to the Piece whose `piece.json` lists its test file. The rest of the shard's total (other
     modules, compile and start) was spread evenly over the shard's IDs. A shard on a slow-class runner (`mix setup`
     65 s or more) was divided by 1.45 to give a fast-runner time. Each ID then takes the highest of its three
     fast-runner times. The estimated slow-runner total of a shard is 1.45 times the sum over its IDs.
   - **The model reproduces the warnings.** With today's constants it gives shard 5 about 1,009 s and shard 2 about
     998 s on a slow runner: the warnings above, and a shard 2 that would warn on a slow runner too.
   - **The candidates.** Estimated slow-runner totals, highest shard:

     | `shard_size` | `heavy` | K | Highest shard |
     | --- | --- | --- | --- |
     | 40 | checked-command | 5 | about 1,009 s |
     | 40 | checked-command, run-engine | 6 | about 855 s |
     | 35 | checked-command, run-engine | 7 | about 716 s |
     | 30 | checked-command, run-engine | 8 | about 781 s |

     `assembly/run-engine` in `heavy` alone leaves a shard at about 855 s, 95 % of the budget, inside the error of the
     estimate. `shard_size` 30 was the starting point. 35 is a smaller change, one shard fewer, and its highest shard
     is lower, because the round-robin happens to spread the slow Pieces better.
   - **The partition with 35.** It is computed with `scripts/aggregate-shards.py`, the same rule as before. K = 7:

     | Shard | IDs | Est. fast | Est. slow | Slowest Piece in it (est. fast) |
     | --- | --- | --- | --- | --- |
     | 1 | 1 | 331 s | 480 s | `assembly/checked-command` |
     | 2 | 1 | 333 s | 482 s | `assembly/run-engine` |
     | 3 | 31 | 368 s | 534 s | `assembly/durable-job` (50 s) |
     | 4 | 30 | 224 s | 325 s | `integration/mcp-client` (53 s) |
     | 5 | 30 | 494 s | 716 s | `assembly/run-host` (224 s) |
     | 6 | 30 | 462 s | 670 s | `state/conversation` (109 s) |
     | 7 | 30 | 349 s | 505 s | `workflow/skill` (104 s) |

     Every shard's estimated slow-runner total is under the 900 s budget; the highest is about 80 % of it. Shard 1 also
     runs the whole-catalogue test (about 70 s), outside its consumer total. Two more jobs run per full check: 11 work jobs run
     at once (four fixed and seven shards), within the free plan's 20 concurrent jobs. They are off the critical path (`check-root` sets the wall
     time).
3. **The CI guide.** In `docs/development/10-symbolic-ci.md`, section "Aggregate shards", leave the ELZ-542 sentence
   ("At ELZ-542 ... `K = 5`") as the record of that time. After it, add one sentence: at this task `shard_size` is 35
   and `heavy` is `["assembly/checked-command", "assembly/run-engine"]`, K = 7, because shard 5 warned three times
   (#1358) and the measured times put shard 2 over the budget on a slow runner too. Add one line after
   "**Measured**" with this task's hosted run: each shard's total with its `mix setup` seconds, and the run's wall
   time.

Paths: `test/support/aggregate_shards.json`, `docs/development/10-symbolic-ci.md`.

## Acceptance

1. **The partition.** `python3 scripts/aggregate-shards.py list` prints seven shards. The first is
   `["assembly/checked-command"]`, the second `["assembly/run-engine"]`, and every ready ID is in exactly one shard.
   `python3 scripts/test-aggregate-shards.py` and `mix test test/check_selection_test.exs` pass, including the
   comparison of the Python and Elixir partitions ID for ID and the check that each heavy ID is alone.
2. **The hosted full check of the pull request** has the jobs `check-aggregate (1/7)` to `check-aggregate (7/7)`, each
   once, each green, with its own marker and digest. The plan line is `ELZOO AGGREGATE PLAN: shards=7`.
   `check-aggregate (1/7)` also runs the whole-catalogue test.
3. **The budget.** No shard prints `ELZOO AGGREGATE SHARD OVER BUDGET` on that run. A green run on fast runners is no
   proof of headroom on slow ones, so:
   - record each shard's total beside its job's `mix setup` seconds, in the pull request body and in the guide;
   - name the shards that ran on slow-class runners (`mix setup` 65 s or more);
   - compare each shard's total with its estimate in "The change", scaled by 1.45 for a shard that ran on a fast
     runner.

   If a shard warns on that run, or a fast-runner shard's total times 1.45 is over 900 s, record its line and its
   slowest modules, and stop and ask before any further constant change. Never raise the limit or the budget.
4. **The queue's own count.** The merge queue and the skip decision compute K = 7 and the seven digests from the head's
   constants with their own copy of the partition script. No script changes for that, and the queue's existing tests
   pass unchanged (`python3 scripts/test-merge-queue.py`, `python3 scripts/test-ci-skip.py`).
5. **Local gate.** `mix check --affected origin/main` through the full gate, `git diff --check` and the guard tests of
   `AGENTS.md` section 5. If the local full gate cannot finish on the host, record the command and the reason; the
   hosted full check is then its evidence.
6. **After the merge.** The coordinator reads the first push run of `main` with K = 7 under the same rule. A warning
   there goes to #1303 as before.

## Limits

- The partition still balances by count and the heavy list, not by measured time. This task chooses the constants
  from three runs; it does not make the partition time-aware.
- The per-ID times are estimates: only the 20 slowest modules of each shard are printed, the rest of a shard's time is
  spread evenly over its IDs, and the slow-runner factor of 1.45 is an approximation (run 47110684656's shard 2 ran on a
  runner with a 71 s setup and was not 1.45 times slower). The hosted run of the pull request is the evidence.
- Each new Piece or test moves these numbers. A later warning is handled by the same rule, with a new task.
