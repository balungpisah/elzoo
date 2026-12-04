# ELZ-479 — integration/ai-embedding-openai: conformance evidence that the interface's total deadline starts stopping every call

- Dependencies: ELZ-478

## Outcome and scope

Reporting issue: #1114 (provider part). The implementation PR must include
`Closes #<this task's issue>` and `Refs #1114`. `#1114` is closed by the
coordinator when the last of its nine tasks merges; the list is in
ELZ-473.

On `main`, `Elzoo.AiEmbedding.OpenAI.call/2`
(`pieces/integration/ai-embedding-openai/lib/elzoo/ai_embedding/openai.ex`)
passes `[max_retries: 0, receive_timeout: call_opts.receive_timeout_ms]` as
`req_http_options`. Its only time setting therefore bounds each wait for socket
data, not the call (#1114; confirmed by reading the code only). After
ELZ-478, the interface runs `call/2` through `runtime/bounded-call` in a
process of its own, never linked to the send task, and starts stopping it at
`total_timeout_ms`. An answer or crash of the call that reaches the guard
before the work is ended wins, in either form, including one queued behind the
stop; under a named supervisor that includes one given in the 500 ms window in
which the guard, under ordinary scheduling, waits for the supervisor to end the
work before killing it directly (ELZ-507 P4). Otherwise the call is ended and
gives `unknown{timeout}`, within ELZ-507's Limits (a long native call, a remote
supervisor's distribution channel); ending that process stops the exchange.
The provider's code needs no change:
`call/2` calls `Req.request/1` synchronously in the calling process. Confirm
this on `main` before you start; if it fails, stop and comment on the issue.

Under the existing Piece ID `integration/ai-embedding-openai`:

- Kit deadline case. In
  `pieces/integration/ai-embedding-openai/test/elzoo/ai_embedding_openai_test.exs`,
  run each entry of `Elzoo.AiEmbedding.Conformance.deadline_scenarios/0`:
  - Configure with `deadline_options/0`.
  - Realize stub meaning `:stall` with the test's existing function plug: it
    records the request, sends `self()` to the test, then sleeps in steps of
    `drip_interval_ms/0` for 20 s.
  - Drive one call through `Elzoo.AiEmbedding` and the EffectIntent owner.
  - Pass `%{elapsed_ms, exchange_stopped}` to `check_deadline/4`.
    `exchange_stopped` is "the plug's process is dead".
- Socket case. This Piece has no socket test yet. In the same file, add a
  disposable loopback `:gen_tcp` listener on 127.0.0.1, as
  `integration/ai-text-openai` does.
  - Translate the request, then set `config: %{base_url: url}` on the
    translated wire. The construction-time HTTPS check of `provider_config`
    stays intact.
  - The server sends a 200 chunked head, then one body byte every 250 ms for
    20 s.
  - Run `OpenAI.call/2` with `receive_timeout_ms: 1_000` inside
    `Task.async/1`.
  - Assert that `Task.yield(task, 2_000)` returns `nil`: the per-wait bound
    did not end the drip.
  - After `Task.shutdown(task, :brutal_kill)`, assert within 1,000 ms that the server sees the close: a passive `:gen_tcp.recv` returns `{:error, :closed}`, or a send returns `{:error, :closed}` or `{:error, :econnreset}` (as `ai_text_anthropic_bound_test.exs` already accepts).
  - Close the listener in `on_exit`.
- README:
  - "What the Piece owns and what it adopts" describes `receive_timeout`. Add:
    it is Req's per-wait inactivity bound, and the interface's
    `total_timeout_ms` starts stopping the call, with the result rule, the
    supervised 500 ms window and ELZ-507's Limits as stated above (P4).
  - "Grounding and limits": add both tests to **Tests**, and amend the "Stub evidence only" sentence ("Every scenario runs against an in-process function plug"): one deadline test uses a loopback socket; still no live call.
- `## Changes` entry, **non-breaking**: the provider is now tested against the
  interface's total deadline. Take it together with the `integration/ai-embedding`
  revision from ELZ-478 or later.
- `piece.json`:
  - `grounding` and `limits`: update.
  - `contract`: unchanged.
  - Index files: `docs/plans/release-plan.json` `manifest_sha256`, and `note`
    equal to `contract`, plus the generated views.

Paths:

- `pieces/integration/ai-embedding-openai/**`.
- Its `entries` row in `docs/plans/release-plan.json` (keep the primary `job`).
- The generated index files: `LEDGER.md`, `docs/plans/views.md`,
  `docs/plans/dependencies.mmd`.

New external dependencies: none.

## Acceptance

- The kit deadline case returns `:ok` from `check_deadline/4`: outcome
  `{:unknown, :timeout}`, one request, delivery within 3,000 ms, and the plug's
  process dead.
- The socket case passes in one launch with `--repeat-until-failure 10`.
- The existing tests of this Piece pass unchanged, including the kit loop over
  `scenarios/0`.
- Negative control (record it, then revert it): in `OpenAI.call/2`, run the
  `Req.request/1` pipeline in a process that `spawn/1` starts without a link,
  and wait for its reply. The kit deadline case must then fail on
  `exchange_stopped`.
- Run `mix test pieces/integration/ai-embedding-openai/test`, `mix check
  --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`. Report
  each command and its exit code.
- Before the merge queue, require all of:
  - a green exact-head hosted `check-piece`;
  - a light independent review (tests and documents only);
  - the automated review pass, or its authorized replacement.
