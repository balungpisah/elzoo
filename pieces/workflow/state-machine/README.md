# workflow/state-machine

Job-Run lifecycle decision `Elzoo.JobRun` (Cure `:"Cure.Elzoo.JobRun"` plus a validating Elixir projection): a total `step/4` over phase, attempt-identity input, supplied expiry and the unchanged ELZ-006 `RetryDecision`. Subset only: no statecharts, gen_statem framework, process manager, saga or compensation.

## Copy and providers

Select `workflow/state-machine` with `mix elzoo.take`; the dependency-closed copy is
owned by the consuming application, without Elzoo.Application. See
[consuming](../../../docs/consuming.md). Piece dependencies: `delivery/retry-timeout`.
Providers: `cure`, `elixir`, `otp`; exact versions, source lists and claim-level
grounding are in [piece.json](piece.json). Cure is a build-time compiler; the
compiled decision runs without Cure.Compiler.

## Interface

- `start_input(bound_job, job, recorded_oban_attempt, job_attempt)` →
  `{:ok, :start | :duplicate_start | :stale_start}`: a start is `:start` only
  when the Run is unbound or the job is the bound job **and** `job_attempt >=`
  the Oban attempt recorded by the latest `attempt_started`.
- `result_input(completed?, attempt, last_attempt)` →
  `{:ok, :current_completed | :current_failed | :stale_completed | :stale_failed}`.
- `step(phase, input, expired?, retry)` → `{:ok, {phase, action}}`; inputs are
  validated (`:invalid_phase`, `:invalid_input`, `:invalid_expired`, `:invalid_retry`).
- `retry_decision(policy, attempts_made, :retryable | :permanent)` delegates to
  `Elzoo.RetryTimeout.decide/3`.

## Boundary and limits

- Selected laws L1–L29 are table-level facts about `step/4`, proved by reduction over supplied inputs: terminal phases absorb every input; stale results and stale or duplicate starts never change the phase or begin; cancel wins from every non-terminal phase; an expired start never begins; exhausted never begins; a late success expires; a permanent failure is not retried.
- `exhausted_never_begins` and `permanent_not_retried` each fix every operand: one row checked by reduction, not a quantified law; the manifest records them as type checks, not proofs.
- Identity classification uses integer comparisons and is test-grounded; deadline, budget, folds, CAS and providers are outside the laws.
- Six negative controls (a false law and five production mutations) must fail compilation.

## Evidence and operations

- `test/elzoo/job_run_test.exs`: law audit, six negative controls, an exhaustive 640-row comparison of `step/4` with an independent reference table, identity classification and validation.

- telemetry: **not_applicable** — Pure decision; no execution to observe.
- config: **not_applicable** — No settings; decisions are supplied data.
- control: **not_applicable** — No process or lifecycle.

Proofs, finite tests and upstream contracts are distinct.

## Decision table

Written from `cure/elzoo/job_run.cure` and `lib/elzoo/job_run.ex`; the
640-row comparison in `test/elzoo/job_run_test.exs` (8 phases, 8 inputs, 2
expiry values, 5 retry decisions) checks `step/4` against an independent
copy of it.

`start_input/4` (`{:error, :invalid_start}` unless all four are non-negative
integers), else `{:ok, tag}`: `bound_job == 0` gives `:start`; `bound_job !=
job` gives `:duplicate_start`; `job_attempt >= recorded_oban_attempt` gives
`:start`; else `:stale_start`.

`result_input/3` (`{:error, :invalid_result}` unless `completed?` is a
boolean, `attempt >= 1` and `last_attempt >= 0`), else `{:ok, tag}`:
`last_attempt == 0` or `attempt != last_attempt` gives `:stale_completed` /
`:stale_failed`; `attempt == last_attempt` gives `:current_completed` /
`:current_failed`.

`retry_decision/3`: `{:ok, :retry}` after 0 attempts; otherwise
`Elzoo.RetryTimeout.decide/3`; `{:error, :invalid_class}` for a class other
than `:retryable` or `:permanent`.

`step(phase, input, expired?, retry)` returns `{:error, :invalid_phase}`,
`{:error, :invalid_input}`, `{:error, :invalid_expired}` or
`{:error, :invalid_retry}` for the first argument outside its domain, else
`{:ok, {next_phase, action}}` from the table below; a blank cell matches every
value.

| Phase | Input | `expired?` | `retry` | Next phase, action |
| --- | --- | --- | --- | --- |
| `succeeded`, `failed`, `exhausted`, `expired`, `cancelled` | | | | same phase, `:no_change` |
| `requested`, `waiting` | `:cancel` | | | `cancelled`, `:record_cancel` |
| `requested`, `waiting` | `:start` | `true` | | `expired`, `:record_expired` |
| `requested`, `waiting` | `:start` | `false` | | `active`, `:begin_attempt` |
| `requested`, `waiting` | `:duplicate_start` | | | same phase, `:yield_duplicate` |
| `requested`, `waiting` | `:stale_start` | | | same phase, `:yield_stale` |
| `requested`, `waiting` | `:current_completed`, `:current_failed`, `:stale_completed`, `:stale_failed` | | | same phase, `:no_change` |
| `active` | `:cancel` | | | `cancelled`, `:record_cancel` |
| `active` | `:current_completed` | `true` | | `expired`, `:record_expired` |
| `active` | `:current_completed` | `false` | | `succeeded`, `:record_success` |
| `active` | `:current_failed` | `true` | | `expired`, `:record_expired` |
| `active` | `:current_failed` | `false` | `:retry` | `waiting`, `:schedule_retry` |
| `active` | `:current_failed` | `false` | `:exhausted` | `exhausted`, `:record_exhausted` |
| `active` | `:current_failed` | `false` | `:permanent`, `:settle`, `:unresolved` | `failed`, `:record_failure` |
| `active` | `:stale_completed`, `:stale_failed` | | | `active`, `:no_change` |
| `active` | `:duplicate_start` | | | `active`, `:yield_duplicate` |
| `active` | `:stale_start` | | | `active`, `:yield_stale` |
| `active` | `:start` | `true` | | `expired`, `:record_expired` |
| `active` | `:start` | `false` | `:retry` | `active`, `:begin_attempt` |
| `active` | `:start` | `false` | `:exhausted` | `exhausted`, `:record_exhausted` |
| `active` | `:start` | `false` | `:permanent`, `:settle`, `:unresolved` | `active`, `:no_change` |
