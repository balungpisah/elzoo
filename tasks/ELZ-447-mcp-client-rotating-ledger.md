# ELZ-447 — integration/mcp-client: bounded 64-token LRU redaction window for rotating sessions

- Dependencies: ELZ-382

## Outcome and scope

Reporting issue: #912.

Currently `Elzoo.McpClient.Ledger` (`pieces/integration/mcp-client/lib/elzoo/mcp_client/ledger.ex`) caps a session at `@max 64` distinct tokens and returns `:error` on the 65th distinct token, causing `Elzoo.McpClient.AuthProvider.get_token/1` to refuse the request as `{:error, :credentials_unavailable}` before sending. In long-lived OAuth-rotated sessions (e.g. `integration/oauth-client` refreshing per call or across >64 refreshes), this breaks sessions after 64 distinct tokens.

Replace the 64-token hard refusal in `Elzoo.McpClient.Ledger` with a bounded 64-token LRU redaction window under the existing Piece ID `integration/mcp-client`:

- `Elzoo.McpClient.Ledger.record/2` accepts distinct tokens beyond 64:
  - When the table already holds 64 distinct tokens and a new token is recorded, evict the least-recently-used token so the table size stays `<= 64` (`@max 64`).
  - When an already-recorded token is passed to `record/2`, promote it to most-recently-used without increasing the table size.
- Preserve all existing ledger and auth-provider invariants:
  - Tokens live in a `:private` ETS table owned by the `Elzoo.McpClient.Ledger` process (`[:set, :private]`).
  - `format_status/1` hides state/message/log as `:redacted` from `:sys` status and crash reports.
  - `redact/3` redacts every token currently in the active 64-token LRU window plus the caller's `bookends` via `Elzoo.McpClient.Redact.value/2`.
  - `Elzoo.McpClient.AuthProvider` remains fail-closed: `handle_unauthorized/3` returns `{:error, :unauthorized, state}` and `handle_forbidden/3` returns `{:error, :forbidden, state}` so HTTP 401/403 is refused without resend or replay.
- Update `pieces/integration/mcp-client/README.md` (including a `## Changes` entry noting the shift from hard refusal at 65th distinct token to a 64-token LRU redaction window and that tokens evicted from the 64-token window are no longer redacted by the ledger unless supplied as bookends), `pieces/integration/mcp-client/piece.json` (`contract`, `limits`, `grounding`), and the index files (`docs/plans/release-plan.json` `manifest_sha256` and `note` equal to `contract`, plus generated plan views).

Paths: `pieces/integration/mcp-client/**`, its `entries` row in `docs/plans/release-plan.json` (keeping primary `job`), and generated index files (`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New external dependencies: none. Note: the implementation PR must include `Closes #912` as well as `Closes #<ELZ-447 issue>`.

## Acceptance

- A single `integration/mcp-client` session survives >64 distinct rotated tokens (e.g., 80+ rotations) without returning `credentials_unavailable`.
- The ledger's ETS table size stays bounded at `<= 64` throughout >64 rotations.
- LRU promotion: recording a token already in the window promotes it so that subsequent evictions drop an older unreferenced token rather than the promoted token.
- Active-window redaction: tokens within the active 64-token LRU window (and bookend resolutions) are redacted to `[redacted]` in server-supplied strings and non-vocabulary keys; `:private` ETS isolation and `format_status/1` hiding remain intact.
- Fail-closed 401/403: `AuthProvider.handle_unauthorized/3` and `handle_forbidden/3` refuse without resend or replay (`tools/call` sent once).
- Negative control (recorded and reverted): restore the hard refusal at `@max` (64) distinct tokens in `Elzoo.McpClient.Ledger`; the >64-rotation test fails with `credentials_unavailable`.
- Run `mix test pieces/integration/mcp-client/test`, `mix check --piece "$(git merge-base origin/main HEAD)"`, and `git diff --check`; report commands and exit codes. Require a green exact-head hosted `check-piece`, independent review, and automated review pass (or authorized replacement) before the merge queue.
