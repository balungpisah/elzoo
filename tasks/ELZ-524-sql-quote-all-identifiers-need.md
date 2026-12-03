# ELZ-524 — integration/sql: state the quote_all_identifiers Need of the host's Repo, and make the test harness say what failed

- Dependencies: ELZ-454

Closes #1250. It depends on ELZ-454, the other
published task on `integration/sql`. Both change `README.md`, `piece.json`
and `test/support/durable_log_postgres_test_helper.exs`.

## Outcome and scope

A change of the ready Piece `integration/sql` under the same Piece ID, in
`pieces/integration/sql/**`. One Piece directory, no shared path.

Facts checked on `main` at `8b3fb9a1`. Confirm each when you start. If one
differs, stop and ask.

- **What fails.** Postgrex 0.23.0, pinned in `mix.lock`, bootstraps its type
  table by reading `pg_type.typsend`, `typreceive`, `typoutput` and `typinput`
  as text (`deps/postgrex/lib/postgrex/types.ex` about 108-114). These are
  `regproc` values, which `quote_all_identifiers = on` prints quoted
  (`"int4send"`), so no extension matches and every query fails:
  `type int4 can not be handled by the types module Postgrex.DefaultTypes`.
- **Reproduced twice** (#1250):
  - With `ALTER ROLE … SET quote_all_identifiers = on`, every PostgreSQL suite
    that uses this harness fails in `setup_all` with "ELZOO_TEST_DATABASE_URL
    is unreachable".
  - A connection with `parameters: [quote_all_identifiers: "off"]` works only
    if it is the one that bootstraps the types in that VM. Postgrex shares one
    type table per server and types module in the VM, so one bootstrap with
    quoting on breaks every later connection, and one with it off lets later
    connections work for the cached types.
  - A session-level `SET` after connect breaks the first query that needs a
    type not yet cached. Postgrex 0.23.0 then crashes that connection with
    `FunctionClauseError` in `Postgrex.Protocol.disconnect/3`.
- **Upstream.** Postgrex 0.23.0 (2026-11-22) is the newest release. The bootstrap
  query is unchanged on Postgrex's `master`, and no Postgrex issue or pull
  request names `quote_all_identifiers`. Elzoo cannot repair it: the type
  bootstrap is inside the provider.
- **No Elzoo-owned connection start.** No Elzoo library code starts a
  database connection: every Repo is the consumer's (README 29; `piece.json`
  limits "Consumers own the Repo …"). So there is no connection start in `lib/`
  that could set the option. Test helpers start test Repos, and setting the
  option there would hide the Need from the tests.
- **The harness hides the cause.** `reachable!/1`
  (`test/support/durable_log_postgres_test_helper.exs` 26-37) turns every
  error and exception into "ELZOO_TEST_DATABASE_URL is unreachable". Its
  callers are the PostgreSQL suites of nine Pieces:
  - assembly: checked-command, run-engine, run-host;
  - delivery: effect-intent;
  - integration: sql;
  - state: audit-log, conversation;
  - workflow: run, run-approval-release.

## The change

- **README, "Boundary and limits"**, one new item: the consumer's Repo must
  connect with `quote_all_identifiers` off. Postgrex 0.23.0 cannot bootstrap
  its types otherwise, and then no statement of this Piece runs. A host whose
  role or database sets it on passes
  `parameters: [quote_all_identifiers: "off"]` in the Repo's configuration, on every Repo or connection of the VM to that server, because Postgrex shares
  one type table per server and types module in the VM: a first connection that
  bootstraps with the setting on breaks every later one, whatever its options.
  The setting must also not be turned on later in a session (for example in
  `after_connect`): the next type reload then fails, and Postgrex 0.23.0
  crashes that connection (`FunctionClauseError` in
  `Postgrex.Protocol.disconnect/3`) instead of returning an error. Check with
  `SHOW quote_all_identifiers` on a Repo connection. Upstream limitation;
  not fixed in Postgrex 0.23.0.
- **`piece.json`**: the same as one `limits` item, and the assumption claim
  (line 100) names this Need.
- **`reachable!/1`** names what failed, through a new public function of the
  harness, `Elzoo.DurableLog.PostgresHarness.failure_message/1`. It is pure:
  it takes the `{:error, reason}` term or the exception, and returns the
  message. The helpers of Pieces that depend on `integration/sql` and load
  this harness call it (state/lease, state/recipe-store, state/artifact and
  assembly/durable-job, in their own tasks), so the text exists once. The
  message is chosen like this:
  - a `DBConnection.ConnectionError` (from `{:error, _}` or raised) keeps
    "ELZOO_TEST_DATABASE_URL is unreachable";
  - any other failure gives "PostgreSQL test database refused the first
    query: a reason of kind <kind>" (`reachable!/1` raises it), the kind being
    exception, atom, tuple, map, list, binary or other;
  - a `Postgrex.QueryError` whose message says a type "can not be handled by
    the types module" gives "... refused the first query:
    Postgrex.QueryError: a type can not be handled by the types module;
    quote_all_identifiers may be on for this role or database; see the
    integration/sql README";
  - a `Postgrex.Error` whose `pg_code` is in Postgrex's SQLSTATE table gives
    "... refused the first query: Postgrex.Error (SQLSTATE condition
    <name>)", the name from `Postgrex.ErrorCode.code_to_name/1` (for example
    `invalid_password`); a code not in the table gives the kind.

  These three shapes and the connection error are matched by pattern. The
  message never includes the URL or a credential: it copies no text or data
  from the failure (no exception message, server message or inspected term),
  never writes a module name taken from the failure, and calls no function
  of a module the failure names (no load, no struct or exception callback),
  because any of them can carry or run what the failure chose. It is built
  only from the fixed texts above, whose "Postgrex.QueryError" and
  "Postgrex.Error" are fixed labels of the helper and not names copied from
  the failure, and the SQLSTATE condition name of a code in Postgrex's
  table. The tests still fail closed:
  nothing is skipped.
- No `## Changes` entry: no accepted input, output or guarantee of a copy
  changes. The README states an existing provider limit.
- The `entries` row in `docs/plans/release-plan.json` gets the new
  `manifest_sha256` and `note` (keep its primary `job`). Then regenerate the
  index files.

Paths: `pieces/integration/sql/**`, its `entries` row, and the generated
`LEDGER.md`, `docs/plans/views.md` and `docs/plans/dependencies.mmd`.

### Not in scope

Five other Pieces' test helpers carry their own copy of the "unreachable"
message. Each is repaired in its own task, after this one:
- `state/lease` (ELZ-525);
- `state/recipe-store`, `state/artifact` and `assembly/durable-job`
  (ELZ-527, ELZ-528 and ELZ-529), which call
  `failure_message/1`;
- `integration/jobs`, which does not depend on `integration/sql` and so keeps
  its own copy of the same rules.
- Reporting the bootstrap query upstream to Postgrex is the owner's choice. It
  is not a repository change.

## Acceptance

In `test/elzoo/durable_log_postgres_test.exs`.

1. **`harness_names_the_type_bootstrap_failure`**: a test Repo with
   `parameters: [quote_all_identifiers: "on"]` and its own types module (one
   defined with `Postgrex.Types.define/3` in the test support, so its type
   bootstrap is not shared with the suite's Repos). `reachable!/1` raises a
   message that contains `Postgrex.QueryError`, `can not be handled` and
   `quote_all_identifiers`, and not `unreachable`.
2. **`harness_keeps_unreachable_for_connection_errors`**: a Repo pointed at a
   closed local port raises the "unreachable" message, and the message holds
   no password.
3. **`need_option_works`**: a test Repo with
   `parameters: [quote_all_identifiers: "off"]` and its own types module
   answers `SELECT 1` and `SHOW quote_all_identifiers` (`off`). This is the
   README's option as tested evidence.
4. Every existing test of the Piece passes, K1-K11 and the rest:
   `mix test pieces/integration/sql/test` exits 0. The suites of the eight
   other Pieces that call `reachable!/1` pass unchanged (the small gate runs
   the dependents).
4a. **`failure_message_rules`**: `failure_message/1` gives the "unreachable"
   text for `{:error, %DBConnection.ConnectionError{}}` and for a raised one.
   For a `Postgrex.QueryError` with "can not be handled by the types module" it
   gives the fixed text with the `quote_all_identifiers` hint; for a
   `Postgrex.Error` whose `pg_code` is in Postgrex's SQLSTATE table, the
   fixed text with its condition name; for any other failure (another `Postgrex.QueryError`,
   another exception, a `Postgrex.Error` whose `pg_code` is not in that table, a
   map, a list, a tuple, a binary or other) its kind only. Each expected
   message is asserted exactly.
4b. **`failure_message_never_copies_a_credential`**: with a synthetic URL,
   user and password, each path is fed a failure that carries them, bare and
   as `{:error, _}`: a generic exception whose message holds the URL, an
   exception whose message holds the password, a type-bootstrap
   `Postgrex.QueryError` whose text holds the password, the user and the URL,
   another `Postgrex.QueryError`, a `Postgrex.Error` whose message and
   `postgres` fields hold them (and one with a `pg_code` that is no SQLSTATE),
   a `DBConnection.ConnectionError` whose message holds the URL, a map that
   looks like an exception of an unknown module, a map, a keyword list, a
   tuple, a binary, an atom and a function. No message contains the URL, the
   user, the password or the host. Negative control, recorded and reverted: a
   formatter that appends the inspected reason fails this test.
4c. **`failure_message_never_names_or_calls_a_module`**: exception-shaped maps
   whose `__struct__` is (1) an exception module with an `@on_load` callback,
   on the code path but not loaded, (2) a loaded module that only exports
   `exception/1`, and (3) a loaded module whose own `__struct__/0` records
   that it was called and returns an exception struct, each bare and as
   `{:error, _}`, give "a reason of kind exception" and never the module's
   name; module (1) stays unloaded, its on-load callback does not run, and
   the `__struct__/0` of (3) is not called. `ArgumentError` also gives "a
   reason of kind exception". Negative control, recorded and reverted: naming
   a loaded module whose own `__struct__/0` returns an exception struct fails
   this test.
5. Negative control, a temporary edit that is reverted: restore today's
   `reachable!/1`. Group 1 then gets "unreachable". Record it.
6. `mix check --piece "$(git merge-base origin/main HEAD)"` and `git diff --check`
   exit 0, a green exact-head `check-piece`, and one review.
