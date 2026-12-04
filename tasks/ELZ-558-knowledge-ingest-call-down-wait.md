# ELZ-558 — assembly/knowledge-ingest: the two step-deadline tests wait for the call's `:DOWN` with a bound, and the step deadline leaves room for the database work

- Dependencies: none

Closes #1380.

A test-only repair of the ready Piece `assembly/knowledge-ingest`. It changes two tests in one file. No `lib/`, `cure/`,
`examples/`, `README.md`, `piece.json` or index row changes; no Contract changes.

## Outcome and scope

Two tests of `pieces/assembly/knowledge-ingest/test/elzoo/knowledge_ingest_test.exs` check the provider call process
the instant the step returns, and one of them gives the step only 500 ms of work before the call must have started.

- "3 an unknown outcome and a provider that never answers fail :embedding_unknown" (line 726 on `main` at `2c0f598c`)
  ends with `refute Enum.any?(Script.pids(env.script), &Process.alive?/1)` right after `Harness.drain(env)`.
- "3 a send still running when the step's deadline kills the work is killed with it" (line 835) runs with
  `seam: %{deadlines: %{embed: 500}}` and, after two `Harness.drain_once(env)`, asserts `[pid] = Script.pids(env.script)`
  and `refute Process.alive?(pid)`.

Both tests pass on `main`, where `integration/ai-embedding` runs `call/2` inside the send task. Two things make them
flaky:

1. **Issue #1380.** At the head `3488f9ad` of `task/ELZ-478`,
   `mix test ...knowledge_ingest_test.exs:726:835 --repeat-until-failure 50` failed once, on its 34th repeat, at
   `assert [pid] = Script.pids(env.script)`: `Script.pids/1` was `[]`. Within the 500 ms deadline the step runs a
   database transaction, starts its EffectIntent owner on the database store and dispatches the send, all before the
   provider call. In that run the log showed a Postgrex type-information reload, and the deadline expired before
   `call/2` began. The adapter is not reached, so this does not depend on ELZ-478.
2. **ELZ-478.** After ELZ-478, `call/2` runs through `runtime/bounded-call` in a process of its own. When the step's
   work dies, the guard ends the call after the work's death (ELZ-507 P5), not before. The call is therefore dead shortly
   after the job returns rather than at that instant, and the two `Process.alive?` checks race with that cleanup.

After this task, each test waits for each call process's `:DOWN` with a bounded receive. The deadline test gives the
step 2,000 ms, and before it checks the call it asserts that the scripted call started, with a message that names the
step deadline. The assertion that the running call is killed with the work stays.

Facts checked on `main` at `2c0f598c`. Confirm each when you start. If one differs in substance, stop and ask.

- The two tests and their lines as quoted above.
- `Script.pids/1` (`test/support`) lists the pid of each scripted `call/2` in call order.
- The third related test, "3 a stop of the named task supervisor returns only after the provider call has ended"
  (line 902, the one with `await_pids/2`),
  asserts `{:stopped, []}` after `Supervisor.stop/1` returns. That is the orderly-stop wait (ELZ-507 P9), which
  holds both before and after ELZ-478. This task does not change it.

## The change

In `pieces/assembly/knowledge-ingest/test/elzoo/knowledge_ingest_test.exs` only:

1. A private helper `assert_down(pid)`: monitor `pid`, then `assert_receive {:DOWN, ^ref, :process, ^pid, _}` within
   5,000 ms. A process that has already ended gives `:noproc` at once.
2. Line 726's test: replace `refute Enum.any?(Script.pids(env.script), &Process.alive?/1)` with
   `Enum.each(Script.pids(env.script), &assert_down/1)`. Its comment says the call ends with the job.
3. Line 835's test: the step deadline in a local `deadline = 2_000`, passed as
   `seam: %{deadlines: %{embed: deadline}}`, with a comment that names #1380. After the two `Harness.drain_once(env)`,
   first `assert Script.pids(env.script) != []` with the message
   `"no scripted call started within the embed step deadline of #{deadline} ms"`. Then keep
   `assert [pid] = Script.pids(env.script)`, replace `refute Process.alive?(pid)` with `assert_down(pid)`, and keep every
   later assertion.

Paths: `pieces/assembly/knowledge-ingest/test/elzoo/knowledge_ingest_test.exs`. This is a test-only Piece repair
(AGENTS.md section 1).

### Not in scope

Any change to the Piece's `lib/`, to the step deadlines it computes (`KI.__deadlines__/1`), or to
`integration/ai-embedding`. ELZ-478 depends on this task.

## Acceptance

1. `mix test pieces/assembly/knowledge-ingest/test/elzoo/knowledge_ingest_test.exs:726:<line of the deadline test>
   --repeat-until-failure 50` against a disposable database exits 0, both on this branch and with ELZ-478's
   `pieces/integration/ai-embedding` checked out over it in the worktree from the head of `task/ELZ-478` that the
   paired repeat failed on, `git checkout 3488f9adb43bb5785176fae4807e3ab90329f8a8 -- pieces/integration/ai-embedding`
   (a temporary checkout, reverted, never committed; the test file that checkout adds is removed again). Record both
   commands and their exit codes in the PR.
2. Negative control, a temporary edit that is reverted: in the deadline test, set `deadline = 1`. The test fails on
   the started-call assertion, with the message "no scripted call started within the embed step deadline of 1 ms".
   Record the failure.
3. `mix test pieces/assembly/knowledge-ingest/test` exits 0.
4. The small gate: `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check` exit 0, a green
   exact-head `check-piece`, and one light review.
