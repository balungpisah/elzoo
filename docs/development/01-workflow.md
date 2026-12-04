> Current rule: the exact-head hosted check is required; local gates are optional and do not block ready or merge. AGENTS.md section 5 supersedes historical local-gate statements below.

# Development workflow

> **Replaced for workflow rules.** `AGENTS.md` at the repository root is the workflow. Where this page
> differs, `AGENTS.md` wins. Do not read this page for a task. The section "Verify" stays valid for the local test services.

Elzoo uses a small visible workflow made from Git, GitHub and Mix. There is no
custom task engine, lease database or Zoo lifecycle to operate. The GitHub
issue body is the task Contract; the remote task branch is the claim.

The operating rules learned from running several tasks in parallel (worker caps, the
coordination channel, review discipline, the Devin rule, public-repository writing, the
agent identifier and the evidence packet) are in
[coordination rules](11-coordination-rules.md).

## Pick and claim

Select from the [product-led roadmap](../plans/roadmap.md). A published,
admitted Piece can serve a concrete product aim before a new Assembly example
exists. This changes selection, not acceptance: caller/invariant/failure paths,
reuse-first boundaries, explicit Needs and evidence still apply. The canonical
planning manifest owns planning statuses and dependencies; generated views
replace manually edited status boards. Live issue Contracts override snapshots.

The coordinator publishes tasks/ELZ-*.md as issues in the configured private
remote. A task is ready only when every dependency ID in its body is merged.
Labels task, ready, claimed, blocked and P0 through P3 are advisory. Read the
body and current issue/PR state before acting.

Claim a deterministic branch, never an agent-suffixed branch:

    export ELZOO_AGENT="worker-$(od -An -N2 -tx1 /dev/urandom | tr -d ' ')"
    git fetch origin --prune
    git worktree add ../elzoo-ELZ-003 -b task/ELZ-003 origin/main
    cd ../elzoo-ELZ-003
    gh api -X POST repos/{owner}/{repo}/git/refs \
      -f ref=refs/heads/task/ELZ-003 -f sha="$(git rev-parse origin/main)"
    git fetch origin --prune
    git branch --set-upstream-to=origin/task/ELZ-003

The atomic branch creation is the claim (ELZ-076); no marker file and no claim
commit exist. The local worktree and branch are prepared first, so a local
failure cannot strand a claimed remote branch; the claim is requested only
when the worktree exists. HTTP 422 "Reference already exists" is a lost race:
remove the losing worktree and its local branch (`git worktree remove
../elzoo-ELZ-003` and `git branch -D task/ELZ-003`, which touches nothing on
the remote) before choosing another issue or requesting a handoff. A plain
`git push` is not used for the claim because a second push from the same base
is a silent no-op and a later fast-forward push would move the winner's
branch. Never force-push or reset the winner's branch. Comment on the issue
only after the creation succeeds, naming the branch, the base SHA and the
role-based agent identifier. CI still rejects any tracked file under
`.claims/`.

If a branch already exists, request a handoff or choose another issue. Stale
work uses docs/development/05-stale-claims.md, not a silent takeover.

## Work and sync

Read the task, dependency issues and architecture Contract. Keep a Piece's
interface and assumptions explicit. Pure transitions do not perform I/O;
Effects go through Adapters with declared Needs. Preserve existing behavior
and evidence. A wrong Contract is an issue finding requiring deliberate
correction, not a reason to weaken a law.

Use targeted tests while iterating:

    mix test test/path/to/relevant_test.exs

When main advances, merge rather than rewrite the task branch:

    git fetch origin --prune
    git merge --no-ff origin/main
    git push

Push progress commits and comment on the issue at least every 24 hours with
latest SHA, last green command, current limits and next action. A pushed branch
or draft PR publishes work for coordination; only a merged PR changes main and
satisfies task acceptance.

## Verify

On a new checkout or after dependency/config changes:

    mix setup
    mix check

The project runtime/tooling path owns these public commands. They must use Cure commit
208248063d64e621782cd26dd30698ee42850a89, Elixir 1.20.5 and OTP 29.1.3.

mix check also needs a disposable PostgreSQL database for the
`integration/sql` tests (ELZ-009). Point `ELZOO_TEST_DATABASE_URL` at a
throwaway local database, never a production or personal one:

    export ELZOO_TEST_DATABASE_URL=ecto://elzoo_test:…@localhost/elzoo_test

Use your own throwaway local role and password; no password is recorded in this repository. The CI jobs create
their own role and database for each job.

Without it, or when it is unreachable, those tests fail closed; they are never
skipped.

Since ELZ-084 the test server must also provide the PostgreSQL `vector`
extension (pgvector), for the vector slice of `integration/search-data`
(ELZ-082). CI uses `pgvector/pgvector:0.8.7-pg19-trixie` pinned by digest
(see docs/development/10-symbolic-ci.md). `vector` is not a trusted extension,
so the throwaway role cannot create it: a superuser runs, once per disposable
test database,

    psql -d <test database> -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION vector'

and checks `SELECT extversion FROM pg_extension WHERE extname = 'vector'`.
For a local test server, the owner or the main coordinator (not a worker in
the repository) runs the pgvector variant of CI's PostgreSQL major on Debian
trixie, `pgvector/pgvector:0.8.7-pg19-trixie` (index digest
`sha256:ace863afa68a13560603dc7366fad0adb4f5ddd0a21c8f06418195f32e03fa08`,
observed 2026-11-26; re-verify before use), then creates the extension as
above. The data directory of an earlier major (for example of `postgres:16`)
does not start on PostgreSQL 19: give the container a new volume at
`/var/lib/postgresql`, where PostgreSQL 18 and later images keep the data
(`/var/lib/postgresql/19/docker`).

Since ELZ-285 the superuser also creates, in every setup that creates
`elzoo_test` (the CI step, `.agents/setup`, `scripts/worker-services.py`), one
fixed application role that neither owns tables nor bypasses row security,
and lets `elzoo_test` switch to it without inheriting it:

    CREATE ROLE elzoo_app NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS;
    GRANT elzoo_app TO elzoo_test WITH INHERIT FALSE, SET TRUE;

and exports `ELZOO_TEST_APP_ROLE=elzoo_app` beside `ELZOO_TEST_DATABASE_URL`.
`elzoo_test` gains no attribute. Connected as `elzoo_test`, the setup then
prints `ELZOO ROLE CHECK ...` and fails unless both roles have `rolsuper`,
`rolcreaterole` and `rolbypassrls` false, `pg_has_role('elzoo_test',
'elzoo_app', 'SET')` is true, `pg_has_role('elzoo_test', 'elzoo_app',
'USAGE')` is false (an inheriting grant makes it true) and
`pg_has_role('elzoo_app', 'elzoo_test', 'MEMBER')` is false. The role is
cluster-wide, while grants are per database: a test grants `elzoo_app`
privileges only on its own random schema, which `DROP SCHEMA ... CASCADE`
removes, and never runs `DROP OWNED BY elzoo_app` or alters or drops the role.

mix check must compile real Cure, execute selected Cure proofs, meaningful
runtime tests and negative controls. It is not documentation or formatting
lint. The default retains every independent consumer, including the full
aggregate; it is the form CI runs on every pull request head that is not
documentation-only (ELZ-071 gives those the short check) and the form a worker
runs after a dependency, configuration or toolchain change.

The worker gate before every push (ELZ-076) is `mix check --affected origin/main`
plus the changed Piece's own tests (`mix test pieces/<family>/<name>/test`).
The affected run selects the affected
fixed per-ID consumers; the aggregate also runs if any affected ready ID is
outside their dependency closures. All other root checks remain. Shared or
unknown changes, or unavailable comparison data, select all fixed consumers and
the aggregate. This subset is not acceptance: the pull request's hosted
run of `symbolic-check.yml` (five jobs, one evidence unit; `check-hosted` is the aggregating job)
is the full `mix check` on the exact head and the merge
evidence; see the selection policy and limits in
[CI on GitHub-hosted runners](10-symbolic-ci.md#affected-consumer-checks-elz-038).

The task decides which proofs and scenarios are selected. No finite test set
silently becomes a universal proof, and no external library is required to
carry a Cure proof. Record versions, commands, output and limits in the PR.

### Services for one worktree (developer host with Docker)

On a developer host with Docker, one command gives a worktree its own test
services, so that workers on one host share no database server:

    python3 scripts/worker-services.py up      # once, after the claim
    . .elzoo-services/env.sh                   # in each shell that runs Mix
    python3 scripts/worker-services.py status
    python3 scripts/worker-services.py down    # before `git worktree remove`

`up` starts two containers for the worktree and checks each one as the tests
use it:

- its own PostgreSQL server from the image and digest of the job `check-root`
  (read from the workflow), with the role and database `elzoo_test` and the
  `vector` extension that the superuser creates, as in that job. The server
  has no TCP rule that lets a role in without its password. `up` connects as
  the test role with its password from the host, through the published port,
  with SCRAM-SHA-256, and a wrong password stops `up`;
- its own S3 test server: the MinIO release of `scripts/ci-minio.py`, the
  asset for the architecture of the Docker server, checked against a pinned
  size and SHA-256 (a mismatch stops `up`), with the same bucket and region.
  It runs in a container of the same pinned image; no official container
  image of that release exists.

Both containers are on a Docker network of their own and publish their port
on `127.0.0.1` only, on a port that Docker chooses. The credentials are
random for each worktree. They reach the containers as files, so `docker
inspect` does not show them. They are written only to the Git-ignored file
`.elzoo-services/env.sh` (mode 0600) and are never printed. `up` is
idempotent: it reuses running containers, starts stopped ones and follows a
changed port. It recreates the services of the worktree when the environment
file is missing, or the pinned image or the network changed. `status` exits
1 when a port in the environment file is not the port that Docker publishes
now (for example after `docker restart`); `up` then writes the file again.
`status` compares ports only and does not prove the password; `up` does. When
`up` reports a wrong password, remove `.elzoo-services/env.sh` and run `up`
again: it recreates the services of the worktree.

`up` starts the services only; it does nothing about the build. On a new
worktree path, run `mix setup` first (about 10 minutes on a developer host).
A compiled `_build` and `deps` cannot be copied from another path, so reuse
the same worktree path for the next task to keep the build.

Names derive from the worktree path, and each container, volume and network
carries the label of its worktree. `down` removes only those, and the files
that `up` wrote in `.elzoo-services/`; it refuses an `.elzoo-services` that is
a symbolic link. `up` and `down` of one worktree take one lock file for that
worktree, below the cache directory of the script (`locks/`), which `down`
never removes, so they never overlap, also when `.elzoo-services/` is absent.
`down --worktree PATH` takes the top level of a worktree, or
a path that is already removed; it refuses a path inside a worktree, and an
existing directory that is not a Git worktree. When a removal fails, `down`
still does the other removals, reports each failure and exits 1. The
verified binary stays in a cache under `~/.cache/elzoo-worker-services/` for
the next worktree.

Expected to be equal to the job `check-root` (same pinned image, no server
options in the job); observed on a developer host with the former PostgreSQL 16 image: PostgreSQL 16.15,
`max_connections` 100, time zone UTC (`Etc/UTC`), encoding UTF8, `vector`
0.8.7, a test role that is not a superuser.
Different on an arm64 host: the arm64 variant of the image and the arm64
MinIO binary (both pinned), and vector distances can differ in the last bits
of a float.

Connection use: two local `mix check` runs (no flag) on a worker database
server with `max_connections` 100 peaked at 29 and 36 rows of
`pg_stat_activity` (measured for ELZ-185). The root test VM held at most 23
connections, each copied consumer VM at most 23 and the Ash spike VM 24 in its
own stage; no two of them held connections at the same time. A test module
that starts a Repo, an Oban instance or a connection stops it when the module
ends (`on_exit` of `setup_all`). PostgreSQL test modules are `async: false`,
so one VM has only the pools of the running module open, and the consumers
run one after another. The peak is about the largest pool set of one module
(20) plus the server's background processes, not the sum of all modules. A
test that leaves its pool running raises it again: before ELZ-185 the full
check reached 103 and failed with `too_many_connections`.

This command is for a developer host only. Its results are never merge
evidence: the hosted check on the exact pull request head is.

## Review, merge and cleanup

PR bodies include stable ID, dependency status, changed Contract, exact checks,
an evidence table and limits. The author cannot be the sole reviewer. GitHub
self-approval may be unavailable when workers share an account; a separate
agent/session records its agent ID, reviewed SHA and findings in a PR comment.
Independent review is required for Cure Contracts/proofs, typed composition,
Effects/Adapters, durability, delivery or backpressure, toolchain pins and
evidence claims. Low-risk prose or mechanical test changes may use ordinary
maintainer review. Review must inspect the diff; a ceremonial approval is not
grounding. When no dedicated coordinator is active, the worker coordinates
independent review and the integration handoff rather than waiting idle for an
owner.

After checks and required independent review, the coordinator runs the local
[merge queue](10-symbolic-ci.md#coordinator-merge-queue-elz-039) from this
repository with the coordinator's own `gh` login:

```sh
python3 scripts/merge-queue.py 79 80
```

Use the actual reviewed PR numbers, in integration order. The tool merges main
into an out-of-date task branch, dispatches a full backend check on the exact
head, validates its result and runner, also requires Gleam PR success on that
exact head, and rechecks canonical main before a head-guarded merge. A changed
head needs review of the new diff; this tool does not inspect
or replace independent review. It stops on failure by default. A PR affected
check, even green, is not the queue's full pre-merge evidence.

The coordinator still checks acceptance on the merge SHA (including backend
and Gleam CI), deletes the merged remote/local branch, removes the worktree,
checks a clean status and closes the issue with PR/SHA. The tool performs none
of these cleanup/acceptance steps. Retain unmerged branches with a precise
resume note. Manual merging remains possible; the queue is not enforced
branch protection.

## Blocked work

Comment exact blocker, command/output, environment, last green commit and the
decision needed. Keep the branch available for handoff. Do not mark an
unmerged dependency as an implementation failure or lower the Contract to
obtain green output.

“Coordinator” is a role for the active task, not a required permanent service
or person. If no separate coordinator is assigned, the worker performs the
integration steps after obtaining the required independent review.
