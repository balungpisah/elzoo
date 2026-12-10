# Local verification and test services

Local checks are optional for merge—hosted CI (`check-hosted` and
`gleam-hosted`) is the required gate—but running targeted checks locally gives
much faster feedback.

## Local commands

```sh
mix setup                                          # first-time build (uses MIX_ENV=test)
mix test pieces/<family>/<name>/test               # one Piece
mix check --piece "$(git merge-base origin/main HEAD)"
mix check --affected origin/main
mix check                                          # full local suite
```

Leave `MIX_ENV` unset for `mix setup` and `mix check` so dependencies and Cure
compile once. On resource-constrained hosts, set
`ERL_FLAGS="+S 2:2 +SDcpu 1 +SDio 1"`.

## Services for one worktree (Docker)

On a developer host with Docker, `scripts/worker-services.py` provisions
isolated PostgreSQL (matching `check-root`'s pinned `pgvector` image) and MinIO
containers scoped to the current worktree:

```sh
python3 scripts/worker-services.py up
. .elzoo-services/env.sh
python3 scripts/worker-services.py status
python3 scripts/worker-services.py down            # before removing a worktree
```

- Credentials are generated per worktree and written only to the Git-ignored
  `.elzoo-services/env.sh` (mode `0600`).
- Each worktree gets its own containers, volumes, and Docker network labeled by
  worktree path so parallel checkouts never share a database server.
- On a new worktree path, run `mix setup` once (do not copy `_build`/`deps`
  across paths).

## Manual PostgreSQL role setup

If running PostgreSQL outside `scripts/worker-services.py` (for example via
`.agents/setup`), create both `elzoo_test` and a non-inheriting `elzoo_app` role
for row-level security tests:

```sql
CREATE ROLE elzoo_test LOGIN PASSWORD 'elzoo_test';
CREATE ROLE elzoo_app NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS;
GRANT elzoo_app TO elzoo_test WITH INHERIT FALSE, SET TRUE;
```

Create the disposable database owned by `elzoo_test`, enable `CREATE EXTENSION
vector`, and export:

- `ELZOO_TEST_DATABASE_URL`
- `ELZOO_TEST_ADMIN_DATABASE_URL` (superuser URL for tests that exercise admin setup)
- `ELZOO_TEST_APP_ROLE=elzoo_app`

Never point tests at a personal or production database. Keep at most three
concurrent Mix runs on a shared host and run full `mix check` suites one at a
time per database server (`max_connections` = 100).
