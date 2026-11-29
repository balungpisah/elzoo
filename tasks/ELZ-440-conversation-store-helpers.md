# ELZ-440 — state/conversation: expose public fold/0, limits/0, and kinds/0 on Elzoo.Conversation

- Dependencies: ELZ-436

## Outcome and scope

Reporting issue: #1081.

Most DurableLog-backed Pieces expose top-level Store-configuration helpers on
their main module, while `Elzoo.Conversation` currently exposes `kinds/0` and
`version/0` only on `Elzoo.Conversation.Record`, requiring hosts to assemble
the DurableLog fold map and limits map manually.

Add three non-breaking, strictly additive public helpers on
`Elzoo.Conversation` under the existing Piece ID `state/conversation`:

- `kinds/0` — delegates to `Elzoo.Conversation.Record.kinds/0`, returning the
  list of the three conversation record kind names (`"conversation_input"`,
  `"conversation_association"`, `"conversation_answer"` in `Record.kinds/0`'s
  order).
- `fold/0` — returns the canonical DurableLog fold map for `state/conversation`
  streams:
  - `initial: nil`
  - `kinds: Map.new(Record.kinds(), &{&1, :non_state_bearing})`
  - `versions: [Record.version()]` (`[1]`)
  - `destinations: []`
  - `reduce: fn state, _kind, _version, _payload -> state end`
- `limits/0` — returns the canonical DurableLog limits map covering the Piece's
  worst-case payload bound:
  - `max_record_bytes: Record.max_payload_bytes()` (`396_360`)
  - `max_batch_size: 1`
  - `max_checkpoint_bytes: 65_536`

Keep all existing public APIs, stored formats, and `Elzoo.Conversation.Record`
functions unchanged. Update `pieces/state/conversation/README.md`,
`pieces/state/conversation/examples/conversation.exs`,
`pieces/state/conversation/piece.json` (grounding as needed), the Piece's entry
in `docs/plans/release-plan.json` (`manifest_sha256` and `note`, keeping
primary `job`), and generated index files.

Paths: `pieces/state/conversation/**`, its `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256`, `note` equal to `contract`,
keep primary `job`), and generated index files (`LEDGER.md`,
`docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external
dependencies: none.

## Acceptance

- `Elzoo.Conversation.kinds/0` equals `Elzoo.Conversation.Record.kinds/0`.
- `Elzoo.Conversation.fold/0` passes `Elzoo.DurableLog.Codec.fold_valid?/1`,
  declares all three conversation kinds as `:non_state_bearing`, schema version
  `[1]`, empty `:destinations`, `:initial` `nil`, and an identity `:reduce`
  function.
- `Elzoo.Conversation.limits/0` sets `max_record_bytes` equal to
  `Elzoo.Conversation.Record.max_payload_bytes/0` (`396_360`), `max_batch_size`
  >= 1 (`1`), and positive `max_checkpoint_bytes` (`65_536`).
- Both a Memory Store and a real disposable PostgreSQL Store constructed with
  `fold: Elzoo.Conversation.fold()` and `limits: Elzoo.Conversation.limits()`
  succeed with `start_link/1`, `append_input/2`, `associate_run/2`,
  `append_answer/2`, `check/2`, `page/5`, `tail/4`, and `import_v1/3`.
- `mix run pieces/state/conversation/examples/conversation.exs` passes using
  `Elzoo.Conversation.fold/0` and `Elzoo.Conversation.limits/0`.
- Negative control (recorded and reverted): lower `limits/0`'s
  `max_record_bytes` by 1 byte; the real-Store tests fail with
  `{:error, :unsupported_store}`.
- `mix test pieces/state/conversation/test`,
  `mix check --piece "$(git merge-base origin/main HEAD)"`, and
  `git diff --check` exit 0. Exact-head hosted `check-piece` is green, with one
  independent review (durable state Piece) and automated review (or authorized
  replacement) before the merge queue.
