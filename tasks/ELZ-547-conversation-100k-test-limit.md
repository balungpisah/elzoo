# ELZ-547 — state/conversation: the 100,000-message PostgreSQL test declares a measured time limit

- Dependencies: none

Closes #1322. A test-only change of the ready Piece `state/conversation` under
its existing ID. No `lib/`, `cure/`, Contract, result, `README.md` or
`piece.json` change; no `## Changes` entry is needed, because no copy would
notice it (`AGENTS.md` section 4).

## Outcome and scope

Facts checked on `main` at `435c7e94`. Confirm each when you start. If one
differs, stop and ask.

- `pieces/state/conversation/test/elzoo/conversation_store_test.exs:10` sets
  `use ExUnit.Case, async: false`, so each test in the module runs alone in
  ExUnit.
- `:28-31` tags `test "100,000 messages on PostgreSQL: no refusal, a deep
  page, a tail window and a measured owner start"` with `@tag timeout: 600_000`
  and calls `hundred_thousand(:postgres, H.postgres())`. `:23-26` tags the
  matching Memory Store test (`hundred_thousand(:memory, H.memory())`) with
  `@tag timeout: 600_000`; the Memory Store test finishes in seconds and is
  not the failing test.
- `:901-936` defines `defp hundred_thousand(kind, store)`: it appends 100,000
  inputs one by one through one owner (`Conversation.append_input(owner,
  H.input("m-#{index}", text: "message #{index}"))` in `Enum.each(1..100_000,
  ...)`), reads a deep page (`50_001..51_000`) and tail (`99_901..100_000`),
  stops and restarts the owner, prints `"#{kind}: 100,000 appends through one
  owner in <ms> ms; owner start over 100,000 rows in <ms> ms; owner memory
  <bytes> bytes"`, appends `"m-100001"` and checks `duplicate_message_id` on
  `"m-1"`.
- `pieces/state/conversation/lib/elzoo/conversation.ex:22,62,194-206,262-283`:
  `append_input/3` defaults to `@call_timeout 30_000` (catching `:exit, _` as
  `{:unknown, :unresolved}`) and writes one row per call through
  `Store.write(state.store, :append, [state.stream, state.head, [row], []],
  Record.request(row))`.
- `pieces/integration/sql/lib/elzoo/durable_log/postgres.ex:66-125`: `append/5`
  for one record runs inside `write/3`'s `repo.transaction` (`BEGIN`,
  `UPDATE ... elzoo_log_heads`, `INSERT` of the record, `COMMIT` — four
  database round trips per message, plus head insert on `expected == 0`).
  That matches the Contract; this task changes nothing in `lib/`.
- `pieces/state/conversation/test/support/conversation_test_helper.exs:20-90`
  defines `Elzoo.ConversationTest.ProbeStore` (aliased as `ProbeStore` at
  `conversation_store_test.exs:15`), with `ProbeStore.wrap/1` and
  `ProbeStore.hook/3` to intercept `:append`.
- `pieces/state/conversation/README.md:161-171` and
  `pieces/state/conversation/piece.json:15,49` ground the 100,000-message
  scenario and record the ELZ-419 measurements (36.5–64.3 s on PostgreSQL,
  2.0–2.3 s on Memory), and neither file states a test time limit.
- `.github/workflows/symbolic-check.yml`: `check-root` (`:113`),
  `check-root-b` (`:240`), `check-aggregate` (`:351`) and `check-piece`
  (`:684`) each have `timeout-minutes: 120`.
- `test/export_test.exs:205-214`: `@new_piece_consumer_timeout 300_000`
  (300 s) applies to every ready Piece outside `Elzoo.CheckSelection.consumer_ids/0`,
  which includes `state/conversation`. `state/conversation` has no ready Piece
  dependants. `test/export_test.exs:166` gives the aggregate consumer
  `@tag timeout: 2_700_000` (45 min; asserted at `:404`); `tasks/ELZ-542-aggregate-consumer-shards.md`
  replaces it with aggregate shards of `@tag timeout: 1_800_000` (30 min).
- No other open published task on `main` changes `state/conversation`.

**Relation to ELZ-463** (`tasks/ELZ-463-consumer-warnings-fatal.md`, open pull
request #1295, with its amendment for #1302). ELZ-463 runs every changed ready
Piece outside the per-ID inventory in a copied consumer of its own, and keeps a
table of per-ID own-consumer limits in `lib/elzoo/check_selection.ex`. Its guard
recomputes each entry's limit from the Piece's longest declared test limit and
the entry's measured total, and fails when an ID outside the table declares a
test limit above 300 s. ELZ-463's sweep found `state/conversation` failing this
test against its own 600,000 ms limit (#1322). Under that task's rule it gets no
table entry until this task has merged, and ELZ-463 depends on this task. So
this task merges first. It changes only its test file, and it does not edit
`test/export_test.exs` or `lib/elzoo/check_selection.ex`. ELZ-463 then measures
`state/conversation`'s own consumer with this task's limit and records its
entry: a limit of at least this test's limit, by that task's rule.

**What the new limit must not exceed:**

- The new declared limit must stay strictly below `1_800_000` ms (30 minutes),
  the aggregate-shard test limit of `tasks/ELZ-542-aggregate-consumer-shards.md`
  (and well below the 2,700 s aggregate limit on `main` and the 120-minute
  hosted job limits in `.github/workflows/symbolic-check.yml`), leaving room
  for the rest of the suite or shard.
- If the rule of item 2 gives `1_800_000` ms or more, stop and ask. Do not
  clamp the limit below the rule, and do not reduce the 100,000-message count
  here (that would be a separate, explicit Contract-text change).

## The repair

All changes are in
`pieces/state/conversation/test/elzoo/conversation_store_test.exs`.

1. **Keep 100,000 messages.** Leave `hundred_thousand/2` (`1..100_000`, deep
   page, tail, owner restart, printed timing line, `m-100001` append and
   `duplicate_message_id` check) unchanged. Leave the Memory Store test
   (`:23-26`) unchanged.
2. **A measured finite limit for the PostgreSQL test.** Define an integer
   module attribute `@postgres_100k_timeout_ms` directly above the PostgreSQL
   100,000-message test (`:28-29`), and replace `@tag timeout: 600_000` on
   that test with `@tag timeout: @postgres_100k_timeout_ms`.
   - Size `@postgres_100k_timeout_ms` as the largest of (a) three times the
     slowest hosted run, (b) twice the slowest developer-host run that
     started at a one-minute load at or below the core count, and (c) one and
     a half times the slowest developer-host run at any load, rounded up to
     whole 5 minutes (`300_000` ms); "the rule gives" means this rounded
     value. A run "started at" the one-minute load read just before it. The
     hosted factor covers the threefold spread between hosted runs. The
     developer-host runs already contain that host's load, so they get the smaller factors: 2 for a run that started
     at or below the core count, and 1.5 for a run at any load, so that a run
     taken above the core count still bounds the limit from below.
   - Check the ceiling rule in "What the new limit must not exceed" above
     before editing; stop and ask if the rule gives `1_800_000` ms or more.
3. **Record the measurements next to the limit.** In a comment directly above
   `@postgres_100k_timeout_ms`, record:
   - the three hosted runs (host kind `"hosted runner (ubuntu-24.04)"`, date,
     commit, printed append ms, printed owner-start ms and test time, noting
     that append ms plus owner-start ms is the measure used);
   - the three developer-host runs (host kind `"shared developer host"`, date,
     commit, core count and one-minute load before and after, printed append
     ms, printed owner-start ms and `--slowest 1` ExUnit test time);
   - the factors (`3x` of the slowest hosted run, `2x` of the slowest
     developer-host run that started at or below the core count, `1.5x` of
     the slowest developer-host run at any load; the limit is the largest of
     the three) and rounding (up to whole 5 minutes, `300_000` ms) that gave
     `@postgres_100k_timeout_ms`. A developer-host run whose load before was
     above the core count is marked as such in the comment.

   Record the GitHub Actions run IDs of the hosted runs in the pull request
   body, not in the file. Include no hostnames, local paths, database names,
   credentials or person names in the comment or pull request body (`AGENTS.md`
   section 4).

Files changed: `pieces/state/conversation/test/elzoo/conversation_store_test.exs`.

Paths: that file only. No `README.md`, `piece.json` or index row changes:
`piece.json` is unchanged, so its `manifest_sha256` is unchanged. New external
dependencies: none.

## Measurement

Measure on `main` before editing `conversation_store_test.exs`, so the edit
cannot affect the sizing. The runs of this task were taken on 2026-12-03 under
the earlier wording of this rule. They are its hosted and developer-host runs,
and the builder takes no further runs (if a new run is needed, stop and ask):
- hosted (`ubuntu-24.04`, printed append ms plus owner-start ms): run
  47058551166 on `747fe9d8`, 65,852 ms; run 47054394223 on `dedf4313`,
  167,127 ms; run 47049729841 on `435c7e94`, 140,476 ms;
- developer host (8 cores, on `7916f702`, `--slowest 1` duration, one-minute
  load before and after): 585,839.0 ms (7.83, 14.17); 987,063.0 ms
  (16.01, 11.90; started above the core count); 691,168.4 ms (14.50, 10.40;
  started above the core count).
The comment and the pull request body give them as recorded here and say
when they were taken.

- **Three hosted runs.** Take three distinct completed GitHub-hosted
  `ubuntu-24.04` runs of `.github/workflows/symbolic-check.yml` (`check-root`
  on `main`, or `check-piece` runs covering `state/conversation`), where
  `Elzoo.ConversationStoreTest` (`async: false`) runs this test alone. From
  each run's log, record the commit, date, the printed
  `postgres: 100,000 appends through one owner in <ms> ms; owner start over
  100,000 rows in <ms> ms; ...` line, and, as that run's time, the printed
  append ms plus owner-start ms. The page, tail and final appends add well
  under a second at hosted speed, and the comment says that this is the
  measure used. Record each run ID in the pull request body.
- **Three developer-host runs.** Run the PostgreSQL 100,000-message test
  alone, three times, one at a time, with no other test command of the builder
  running, against the worker's own disposable PostgreSQL database (following
  any host CPU-slot rule), at whatever load the host has. Record the host's
  core count and its one-minute load before and after each run, and record a
  run that started above the core count as such, in the comment and in the
  pull request body. The rule of item 2 sizes the limit from these runs. Stop
  and ask the coordinator if the rule gives `1_800_000` ms or more, or if no
  developer-host run started at or below the core count.

      mix test pieces/state/conversation/test/elzoo/conversation_store_test.exs \
        --only 'test:test 100,000 messages on PostgreSQL: no refusal, a deep page, a tail window and a measured owner start' \
        --slowest 1

  `--slowest 1` sets `--trace`, which disables `@tag timeout: 600_000` so a
  slow developer-host run finishes and is measured instead of being cut off at
  600 s. For each run, record host load (`uptime` before and after), the
  `--slowest 1` ExUnit duration of this test, `Finished in` and the printed
  `postgres: 100,000 appends ...` line.

## Acceptance

1. `pieces/state/conversation/test/elzoo/conversation_store_test.exs` defines
   `@postgres_100k_timeout_ms` (a finite integer strictly below `1_800_000`,
   sized by the rule above), tags the PostgreSQL 100,000-message test with
   `@tag timeout: @postgres_100k_timeout_ms`, and carries the comment of
   repair item 3 directly above it. `hundred_thousand/2` keeps `1..100_000`
   and all existing assertions unchanged. `git diff --name-only
   origin/main...HEAD` lists only
   `pieces/state/conversation/test/elzoo/conversation_store_test.exs`.
2. **Test passes under its declared limit.** Run the PostgreSQL 100,000-message
   test alone **without** `--slowest` or `--trace` (so ExUnit enforces
   `@tag timeout: @postgres_100k_timeout_ms`) on a disposable PostgreSQL
   database:

       mix test pieces/state/conversation/test/elzoo/conversation_store_test.exs \
         --only 'test:test 100,000 messages on PostgreSQL: no refusal, a deep page, a tail window and a measured owner start'

   It exits 0 and prints the `postgres: 100,000 appends ...` line. Record the
   command, printed timing line, `Finished in` time and exit code in the pull
   request body.
3. **Negative control** (a temporary edit that is reverted and never
   committed): verify that the test is cut off at its declared limit attribute
   and reported by name when the append is made to hang.
   - Temporarily set `@postgres_100k_timeout_ms` to `5_000` (5 s — below
     `Conversation.append_input/2`'s 30,000 ms default `@call_timeout`, so
     ExUnit's test limit cuts off the test rather than `append_input/2`
     returning `{:unknown, :unresolved}` after 30 s) and wrap the PostgreSQL
     store passed to `hundred_thousand(:postgres, ...)` with `ProbeStore.wrap/1`
     and `ProbeStore.hook(probe, :append, fn :append, _args, _run ->
     Process.sleep(:infinity) end)`.
   - Run **without** `--slowest` or `--trace`:

         mix test pieces/state/conversation/test/elzoo/conversation_store_test.exs \
           --only 'test:test 100,000 messages on PostgreSQL: no refusal, a deep page, a tail window and a measured owner start'

   - Confirm:
     - exit code is 2;
     - ExUnit's failure names `test 100,000 messages on PostgreSQL: no
       refusal, a deep page, a tail window and a measured owner start
       (Elzoo.ConversationStoreTest)`;
     - the error is `** (ExUnit.TimeoutError) test timed out after 5000ms`
       (not an assertion failure on `{:unknown, :unresolved}`);
     - elapsed time is within 10 s of 5,000 ms.
   - Revert the temporary edit and confirm `git diff` holds only the intended
     change. Record the command, failure lines, elapsed time and exit code in
     the pull request body.
4. `mix test pieces/state/conversation/test` (without `--slowest` or `--trace`,
   on a disposable PostgreSQL database) exits 0, and `git diff --check` exits 0.
5. **Gate, issue link and review.** The pull request body includes
   `Closes #1322`. Piece-only change: the hosted `check-piece` run on the
   exact head of the pull request is the small gate (`AGENTS.md` section 5).
   Record `Local gate: hosted check-piece <run ID>` together with the local
   `mix test pieces/state/conversation/test` and `git diff --check` commands
   and exit codes, and note the hosted run's printed `postgres: 100,000
   appends ...` timing line in `Test:`. Test-only change of a ready Piece: one
   light independent review (`AGENTS.md` section 6) and the automated review
   pass, or its authorized replacement, before the merge queue.

## Limits

- This adjusts only the ExUnit time limit of this one PostgreSQL test. It does
  not change `state/conversation`'s Contract, append transaction count,
  message count (100,000), or any runtime code.
- The limit is sized from six measured runs on the observed hosts. A much
  slower or heavily contended host can still hit the timeout; when it does,
  ExUnit reports this test by name and its declared limit.
- ELZ-463 merges after this task and records `state/conversation`'s own-consumer
  entry from this test's limit; this task changes no root file.
- A hang in one append is cut off after 30 s by `append_input/3`'s call timeout
  (`conversation.ex:22`, `:194-206`): the call answers `{:unknown, :unresolved}`
  and the test's assertion fails, naming this test. The declared limit bounds
  the total time of a healthy run. The negative control (acceptance 3) shows
  only that the attribute is the test's limit.
