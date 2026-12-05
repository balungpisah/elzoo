#!/usr/bin/env python3
"""Check the repository's CI workflows: two workflows, GitHub-hosted jobs only, in the reviewed shape."""
import pathlib
import re
import sys

# ELZ-069: the repository has one lane, GitHub-hosted. The self-hosted jobs, the lane variable ELZOO_CI_LANE and the
# tier input are gone; no workflow reads `vars`. Each workflow has exactly one job whose `if:` line is pinned here.
HOSTED_BACKEND_GATE = """    if: ${{ github.event_name == 'push' || github.event_name == 'workflow_dispatch' || (github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository) }}"""
# A hosted job runs on the one GitHub-hosted label below, without a job container. Its header lines
# below runs-on are pinned exactly: token permissions, time limit, environment and the database service.
HOSTED_LABEL = "runs-on: ubuntu-24.04"
# ELZ-129: the backend workflow has eight jobs. `check-plan` runs the guards, the classification and the push-skip
# decision once (it is the only job with `actions: read`, `pull-requests: read` and the decision token) and says through its output `run`
# whether the five work jobs run; the work jobs run the five parts of `mix check`; `check-hosted` (the name that
# branch protection requires) aggregates them and fails explicitly when a job it needs is not as planned.
# Small gate: `check-piece` runs `mix check --piece` for a Piece-only pull request (plan output `piece`)
# in place of the five work jobs; it has the header, services and S3 steps of a work job and saves no cache.
HOSTED_PLAN_HEADER = """    permissions:
      actions: read
      contents: read
      pull-requests: read
    timeout-minutes: 20
    outputs:
      comparison_base: ${{ steps.range.outputs.base }}
      run: ${{ steps.plan.outputs.run }}
      piece: ${{ steps.plan.outputs.piece }}
      spike: ${{ steps.plan.outputs.spike }}
      ash: ${{ steps.spike.outputs.ash }}
      aggregate_shards: ${{ steps.shards.outputs.aggregate_shards }}
      aggregate_count: ${{ steps.shards.outputs.aggregate_count }}
      root_shards: ${{ steps.shards.outputs.root_shards }}
      root_count: ${{ steps.shards.outputs.root_count }}
    steps:""".split("\n")
HOSTED_AGG_HEADER = """    permissions:
      contents: read
    timeout-minutes: 10
    steps:""".split("\n")
WORK_IF = "    if: ${{ needs.check-plan.outputs.run == 'true' }}"
WORK_NEEDS = "    needs: check-plan"
PIECE_IF = "    if: ${{ needs.check-plan.outputs.piece == 'true' }}"
AGG_IF = "    if: ${{ always() }}"
AGG_NEEDS = "    needs: [check-plan, check-root, check-root-b, check-aggregate, check-consumers-db, check-consumers, check-piece, check-spike]"
WORK_JOBS = {"check-root": "root-a", "check-root-b": "root-b", "check-aggregate": "aggregate",
             "check-consumers-db": "consumers-db", "check-consumers": "consumers"}
HOSTED_BACKEND_HEADER = """    permissions:
      contents: read
    timeout-minutes: 120
    env:
      ImageOS: ubuntu24
      ERL_FLAGS: '+S 4:4 +SDcpu 1 +SDio 1'
    services:
      postgres:
        image: pgvector/pgvector:0.8.7-pg19-trixie@sha256:ace863afa68a13560603dc7366fad0adb4f5ddd0a21c8f06418195f32e03fa08
        env:
          POSTGRES_PASSWORD: postgres
        ports:
          - 5432:5432
        options: >-
          --health-cmd "pg_isready -U postgres"
          --health-interval 5s
          --health-timeout 5s
          --health-retries 20
    steps:""".split("\n")
# ELZ-542: the aggregate part runs as a matrix of shards, one job per shard of scripts/aggregate-shards.py (plan
# outputs `aggregate_shards` and `aggregate_count`). `fail-fast: false` lets every shard report; the job name carries
# the shard and the count, which the queue and the skip decision read. Its other header lines are a work job's, with
# a 60-minute limit (a shard test's own limit is 30 minutes).
AGGREGATE_MATRIX_LINES = """    name: check-aggregate (${{ matrix.shard }}/${{ needs.check-plan.outputs.aggregate_count }})
    strategy:
      fail-fast: false
      matrix:
        shard: ${{ fromJSON(needs.check-plan.outputs.aggregate_shards) }}""".split("\n")
HOSTED_AGGREGATE_HEADER = (AGGREGATE_MATRIX_LINES + HOSTED_BACKEND_HEADER[:2] + ["    timeout-minutes: 60"]
                           + HOSTED_BACKEND_HEADER[3:])
# ELZ-543: each root-a shard runs in its own job; only shard 1 owns the caches.
ROOT_MATRIX_LINES = """    name: check-root (${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }})
    strategy:
      fail-fast: false
      matrix:
        shard: ${{ fromJSON(needs.check-plan.outputs.root_shards) }}""".split("\n")
HOSTED_ROOT_HEADER = (ROOT_MATRIX_LINES + HOSTED_BACKEND_HEADER[:2] + ["    timeout-minutes: 40"]
                      + HOSTED_BACKEND_HEADER[3:])
HOSTED_GLEAM_HEADER = """    timeout-minutes: 30
    defaults:
      run:
        working-directory: spikes/gleam_ui
    env:
      ImageOS: ubuntu24
      ERL_FLAGS: '+S 2:2 +SDcpu 1 +SDio 1'
    steps:""".split("\n")
# Jobs in order: (name, exact lines below the job name (if:, needs:), exact runs-on line, exact hosted header lines
# below runs-on, role). A hosted job has the exact header and no job container. `actions: read` (ELZ-058, the
# decision step reads the exact-head run of the merged pull request head) is in the check-plan header only.
SPIKE_JOB = '''  check-spike:
    if: ${{ needs.check-plan.outputs.spike == 'true' }}
    needs: check-plan
    runs-on: ubuntu-24.04
    permissions:
      contents: read
    timeout-minutes: 30
    env:
      ImageOS: ubuntu24
      ERL_FLAGS: '+S 4:4 +SDcpu 1 +SDio 1'
      MIX_ENV: test
    services:
      postgres:
        image: pgvector/pgvector:0.8.7-pg19-trixie@sha256:ace863afa68a13560603dc7366fad0adb4f5ddd0a21c8f06418195f32e03fa08
        env:
          POSTGRES_PASSWORD: postgres
        ports:
          - 5432:5432
        options: >-
          --health-cmd "pg_isready -U postgres"
          --health-interval 5s
          --health-timeout 5s
          --health-retries 20
    steps:
      - name: Verify the GitHub-hosted runner
        run: |
          test "$RUNNER_ENVIRONMENT" = github-hosted
          test "$RUNNER_OS" = Linux
          test "$RUNNER_ARCH" = X64
          . /etc/os-release
          test "$ID" = ubuntu
          test "$VERSION_ID" = 24.04
          echo "Hosted runner: $RUNNER_NAME"
          free -h || true
      - name: Report host load and memory context
        run: |
          sed -n '1,5p' /proc/meminfo
          cat /proc/loadavg
          nproc
      - name: Prepare disposable PostgreSQL database
        run: |
          set -eu
          export PGPASSWORD=postgres PGHOST=localhost PGUSER=postgres
          psql -v ON_ERROR_STOP=1 -c "CREATE ROLE elzoo_test LOGIN PASSWORD 'elzoo_test'"
          psql -v ON_ERROR_STOP=1 -c 'CREATE ROLE elzoo_app NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS'
          psql -v ON_ERROR_STOP=1 -c 'GRANT elzoo_app TO elzoo_test WITH INHERIT FALSE, SET TRUE'
          createdb -O elzoo_test elzoo_test
          psql -d elzoo_test -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION vector'
          echo 'ELZOO_TEST_DATABASE_URL=ecto://elzoo_test:elzoo_test@localhost/elzoo_test' >> "$GITHUB_ENV"
          echo 'ELZOO_TEST_APP_ROLE=elzoo_app' >> "$GITHUB_ENV"
          psql -d elzoo_test -c 'SHOW server_version'
          psql -d elzoo_test -v ON_ERROR_STOP=1 -c "SELECT extname, extversion FROM pg_extension WHERE extname = 'vector'"
          test "$(psql -d elzoo_test -At -c "SELECT count(*) FROM pg_extension WHERE extname = 'vector'")" = 1
          # As the test role: super, createrole and bypassrls of each role, then SET, USAGE (inherit) and the reverse.
          role_check="$(PGUSER=elzoo_test PGPASSWORD=elzoo_test psql -d elzoo_test -v ON_ERROR_STOP=1 -At -c "SELECT format('current_user=%s elzoo_test=%s,%s,%s elzoo_app=%s,%s,%s set=%s usage=%s app_member_of_test=%s', current_user, t.rolsuper, t.rolcreaterole, t.rolbypassrls, a.rolsuper, a.rolcreaterole, a.rolbypassrls, pg_has_role('elzoo_test', 'elzoo_app', 'SET'), pg_has_role('elzoo_test', 'elzoo_app', 'USAGE'), pg_has_role('elzoo_app', 'elzoo_test', 'MEMBER')) FROM pg_roles t, pg_roles a WHERE t.rolname = 'elzoo_test' AND a.rolname = 'elzoo_app'")"
          echo "ELZOO ROLE CHECK $role_check"
          test "$role_check" = 'current_user=elzoo_test elzoo_test=f,f,f elzoo_app=f,f,f set=t usage=f app_member_of_test=f'
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          fetch-depth: 0
          persist-credentials: false
      - name: Install runtime libraries
        run: sudo python3 scripts/ci-install-runtime.py
      - uses: erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124 # v1.24.1
        with:
          elixir-version: '1.20.5'
          otp-version: '29.1.3'
      - name: Restore dependency cache
        id: deps-cache
        uses: actions/cache/restore@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0
        with:
          path: |
            deps
            _build
            spikes/ash_foundation/deps
            spikes/ash_foundation/_build
          key: elzoo-hosted-v1-${{ runner.os }}-${{ env.ImageOS }}-otp29.1.3-elixir1.20.5-${{ hashFiles('mix.lock', 'mix.exs', 'spikes/ash_foundation/mix.lock', 'spikes/ash_foundation/mix.exs') }}
          restore-keys: |
            elzoo-hosted-v1-${{ runner.os }}-${{ env.ImageOS }}-otp29.1.3-elixir1.20.5-
      - run: mix local.hex --force
      - run: mix local.rebar --force
      - run: mix setup
      - name: Check the Ash spike
        if: ${{ needs.check-plan.outputs.ash == 'true' }}
        run: mix elzoo.ash_spike
      - name: Record the spike check
        run: echo "ELZOO SPIKE CHECK PASSED"'''

SPIKE_DATABASE_STEP = SPIKE_JOB[SPIKE_JOB.index("      - name: Prepare disposable PostgreSQL database"):
                                SPIKE_JOB.index("      - uses: actions/checkout@")].rstrip("\n")
ADMIN_DATABASE_EXPORT = '''          echo 'ELZOO_TEST_ADMIN_DATABASE_URL=ecto://postgres:postgres@localhost/elzoo_test' >> "$GITHUB_ENV"'''
WORK_DATABASE_STEP = SPIKE_DATABASE_STEP.replace(
    "          echo 'ELZOO_TEST_APP_ROLE=",
    ADMIN_DATABASE_EXPORT + "\n          echo 'ELZOO_TEST_APP_ROLE=",
)

expected = {
    "symbolic-check.yml": [
        ("check-plan", [HOSTED_BACKEND_GATE], HOSTED_LABEL, HOSTED_PLAN_HEADER, "plan"),
        ("check-root", [WORK_IF, WORK_NEEDS], HOSTED_LABEL, HOSTED_ROOT_HEADER, "work"),
        ("check-root-b", [WORK_IF, WORK_NEEDS], HOSTED_LABEL, HOSTED_BACKEND_HEADER, "work"),
        ("check-aggregate", [WORK_IF, WORK_NEEDS], HOSTED_LABEL, HOSTED_AGGREGATE_HEADER, "work"),
        ("check-consumers-db", [WORK_IF, WORK_NEEDS], HOSTED_LABEL, HOSTED_BACKEND_HEADER, "work"),
        ("check-consumers", [WORK_IF, WORK_NEEDS], HOSTED_LABEL, HOSTED_BACKEND_HEADER, "work"),
        ("check-piece", [PIECE_IF, WORK_NEEDS], HOSTED_LABEL, HOSTED_BACKEND_HEADER, "work"),
        ("check-spike", SPIKE_JOB.splitlines()[1:3], HOSTED_LABEL, SPIKE_JOB.splitlines()[4:24], "spike"),
        ("check-hosted", [AGG_IF, AGG_NEEDS], HOSTED_LABEL, HOSTED_AGG_HEADER, "aggregate"),
    ],
    "symbolic-gleam.yml": [
        ("gleam-hosted", [], HOSTED_LABEL, HOSTED_GLEAM_HEADER, "gleam"),
    ],
}
# ELZ-058: the decision step is the only backend step that sees the job token, and the heavy steps after it
# may carry exactly these step-level conditions. Pairs are (step header line, if: line), in order.
DECISION_STEP = """      - name: Decide whether the full check is redundant
        id: skip
        env:
          GITHUB_TOKEN: ${{ github.token }}
        run: python3 scripts/ci-skip-decision.py"""
# ELZ-071: a documentation-only pull request (classified by scripts/ci-change-class.py, step `class`) skips every
# heavy step and runs the short `Docs-only check` instead.
SKIP_IF = "        if: ${{ steps.skip.outputs.skip != 'true' && steps.class.outputs.docs_only != 'true' }}"
DOCS_IF = "        if: ${{ steps.class.outputs.docs_only == 'true' }}"
# ELZ-064: the disposable S3 test server. Its start step is the only other backend step that sees the job
# token (to fetch the pinned release asset); the restore and save steps use the same pinned cache key.
MINIO_KEY = "elzoo-minio-RELEASE.2025-09-07T16-13-09Z-7c5bd8512c6e966455b1d198209358b2d191c77a83ab377c4073281065fb855f"
MINIO_START_STEP = """      - name: Start the disposable S3 test server
        id: minio
        env:
          GITHUB_TOKEN: ${{ github.token }}
        run: python3 scripts/ci-minio.py"""
MINIO_SAVE_IF = "        if: ${{ matrix.shard == 1 && steps.minio.outputs.source != 'cache' }}"
DEPS_SAVE_IF = "        if: ${{ matrix.shard == 1 && steps.deps-cache.outputs.cache-hit != 'true' }}"
MINIO_CACHE_STEPS = [
    """      - name: Restore the pinned S3 test server binary
        uses: actions/cache/restore@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0
        with:
          path: ${{ runner.temp }}/elzoo-minio-cache
          key: """ + MINIO_KEY,
    """      - name: Save the pinned S3 test server binary
""" + MINIO_SAVE_IF + """
        uses: actions/cache/save@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0
        with:
          path: ${{ runner.temp }}/elzoo-minio-cache
          key: """ + MINIO_KEY,
]
# The checkout must not persist the job token in .git/config, where every later step (mix setup, mix check,
# dependency code) could read it; with ELZ-058 that token carries actions: read on check-plan.
CHECKOUT_STEP = """      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          fetch-depth: 0
          persist-credentials: false"""
RUNTIME_STEP = """      - name: Install runtime libraries
        run: sudo python3 scripts/ci-install-runtime.py"""
RUNTIME_TEST_STEP = "      - run: python3 scripts/test-ci-install-runtime.py"
# ELZ-059: the pull request run is the merge evidence, so it runs the full check (no affected mode), and the
# generated roadmap views are checked, not regenerated. ELZ-129: the full check runs as five parts, one per
# work job (`mix check --part ...`), and the steps are pinned by their exact text.
MIX_CHECK_STEPS = {
    job: f"""      - name: Run mix check
        run: sh scripts/run-ci-check.sh --part {part}"""
    for job, part in WORK_JOBS.items()
}
# Small gate: the piece job runs `mix check --piece` against the first parent of the pull_request merge checkout
# (the base); the step has its own name, so no other job's `Run mix check` step can be taken for it.
PIECE_STEP = """      - name: Run the small gate
        run: sh scripts/run-ci-check.sh --piece HEAD^1"""
MIX_CHECK_STEPS["check-piece"] = PIECE_STEP
# ELZ-542: one shard of the aggregate part per matrix job.
MIX_CHECK_STEPS["check-root"] = """      - name: Run mix check
        run: sh scripts/run-ci-check.sh --part root-a --shard ${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }}"""
MIX_CHECK_STEPS["check-aggregate"] = """      - name: Run mix check
        run: sh scripts/run-ci-check.sh --part aggregate --shard ${{ matrix.shard }}/${{ needs.check-plan.outputs.aggregate_count }}"""
ROADMAP_STEP = """      - name: Check the roadmap views
        if: ${{ steps.skip.outputs.skip != 'true' && steps.class.outputs.docs_only != 'true' }}
        run: python3 scripts/check-roadmap.py"""
# ELZ-071: the classification step (right after the checkout; it has no `if:`, so it always runs and a failure
# fails the job), the tests of the classifier, and the short check of a documentation-only run. The merge queue
# accepts the marker line of the short check only when its own classification of the change agrees.
CLASS_STEP = """      - name: Classify the change
        id: class
        run: python3 scripts/ci-change-class.py github"""
CLASS_TEST_STEP = "      - run: python3 scripts/test-ci-change-class.py"
ROADMAP_SELF_TEST_STEP = "      - run: python3 scripts/check-roadmap.py --self-test"
# Small gate: the Piece-only classification (same file, own command and output), right after the first one.
PIECE_CLASS_STEP = """      - name: Classify a Piece change
        id: piece
        run: python3 scripts/ci-change-class.py github-piece"""
DOCS_ONLY_MARKER = "ELZOO DOCS-ONLY CHECK PASSED"
DOCS_ONLY_STEP = """      - name: Docs-only check
        if: ${{ steps.class.outputs.docs_only == 'true' }}
        run: |
          python3 scripts/check-claims.py
          python3 scripts/check-roadmap.py
          echo "ELZOO DOCS-ONLY CHECK PASSED\""""
# ELZ-073: the plan step exposes whether the work jobs run: true unless the push skip or the docs-only path applies.
PLAN_STEP = '''      - name: Plan the work jobs
        id: plan
        env:
          SKIP: ${{ steps.skip.outputs.skip }}
          DOCS_ONLY: ${{ steps.class.outputs.docs_only }}
          PIECE_ONLY: ${{ steps.piece.outputs.piece_only }}
          SPIKE_ONLY: ${{ steps.spike.outputs.spike_only }}
          EVENT: ${{ github.event_name }}
        run: |
          if [ "$SKIP" != true ] && [ "$DOCS_ONLY" != true ]; then
            RUN=true
          else
            RUN=false
          fi
          PIECE=false
          if [ "$RUN" = true ] && [ "$PIECE_ONLY" = true ] && [ "$EVENT" = pull_request ]; then
            RUN=false
            PIECE=true
          fi
          SPIKE=false
          if [ "$RUN" = true ] && [ "$SPIKE_ONLY" = true ] && [ "$EVENT" = pull_request ]; then
            RUN=false
            SPIKE=true
          fi
          echo "spike=$SPIKE" >> "$GITHUB_OUTPUT"
          echo "ELZOO SPIKE PLAN: spike=$SPIKE spike_only=${SPIKE_ONLY:-unset}"
          echo "run=$RUN" >> "$GITHUB_OUTPUT"
          echo "piece=$PIECE" >> "$GITHUB_OUTPUT"
          echo "ELZOO PLAN: run=$RUN skip=${SKIP:-unset} docs_only=${DOCS_ONLY:-unset}"
          echo "ELZOO PIECE PLAN: piece=$PIECE piece_only=${PIECE_ONLY:-unset}"'''
# ELZ-073: the aggregating job. It is never skipped (`always()`), fails when the plan failed, when the work jobs
# were planned and one is not successful, and when they were not planned and one is not skipped. Only it prints
# the full-check marker.
FULL_MARKER = "ELZOO CHECK PASSED"
# The marker lines that `mix check --part` and `mix check --piece` print (Elzoo.CheckSelection.success_marker/1).
PART_MARKERS = ("ELZOO ROOT A SUITE PASSED", "ELZOO ROOT A SHARD PASSED",
                "ELZOO ROOT B SUITE PASSED", "ELZOO AGGREGATE SHARD PASSED",
                "ELZOO CONSUMERS DB PASSED", "ELZOO CONSUMERS PASSED", "ELZOO PIECE CHECK PASSED",
                "ELZOO ROOT SUITE PASSED")
FORK_REFUSAL_STEP = """      - name: Refuse a fork pull request
        env:
          EVENT: ${{ github.event_name }}
          HEAD_REPO: ${{ github.event.pull_request.head.repo.full_name }}
          REPO: ${{ github.repository }}
        run: |
          if [ "$EVENT" = pull_request ] && [ "$HEAD_REPO" != "$REPO" ]; then
            echo "fork pull requests are not checked; push the change to a task/ELZ-### branch of this repository"
            exit 1
          fi"""
GLEAM_FORK_REFUSAL_STEP = FORK_REFUSAL_STEP.replace(
    "        env:", "        working-directory: /\n        env:", 1
)

AGG_STEP = """      - name: Require every job
        env:
          PLAN: ${{ needs.check-plan.result }}
          RUN: ${{ needs.check-plan.outputs.run }}
          PIECE: ${{ needs.check-plan.outputs.piece }}
          SPIKE: ${{ needs.check-plan.outputs.spike }}
          SPIKE_RESULT: ${{ needs.check-spike.result }}
          ROOT: ${{ needs.check-root.result }}
          ROOT_B: ${{ needs.check-root-b.result }}
          AGGREGATE: ${{ needs.check-aggregate.result }}
          DB: ${{ needs.check-consumers-db.result }}
          CONSUMERS: ${{ needs.check-consumers.result }}
          SMALL: ${{ needs.check-piece.result }}
        run: |
          echo "plan=$PLAN run=$RUN piece=$PIECE root=$ROOT root-b=$ROOT_B aggregate=$AGGREGATE consumers-db=$DB consumers=$CONSUMERS check-piece=$SMALL"
          test "$PLAN" = success
          if [ "$RUN" = true ]; then
            test "$SPIKE" = false
            test "$SPIKE_RESULT" = skipped
            test "$PIECE" = false
            test "$SMALL" = skipped
            test "$ROOT" = success
            test "$ROOT_B" = success
            test "$AGGREGATE" = success
            test "$DB" = success
            test "$CONSUMERS" = success
            echo "ELZOO CHECK PASSED"
          elif [ "$PIECE" = true ]; then
            test "$SPIKE" = false
            test "$SPIKE_RESULT" = skipped
            test "$RUN" = false
            test "$SMALL" = success
            test "$ROOT" = skipped
            test "$ROOT_B" = skipped
            test "$AGGREGATE" = skipped
            test "$DB" = skipped
            test "$CONSUMERS" = skipped
          elif [ "$SPIKE" = true ]; then
            test "$RUN" = false
            test "$PIECE" = false
            test "$SPIKE_RESULT" = success
            test "$SMALL" = skipped
            test "$ROOT" = skipped
            test "$ROOT_B" = skipped
            test "$AGGREGATE" = skipped
            test "$DB" = skipped
            test "$CONSUMERS" = skipped
          else
            test "$SPIKE" = false
            test "$SPIKE_RESULT" = skipped
            test "$RUN" = false
            test "$PIECE" = false
            test "$SMALL" = skipped
            test "$ROOT" = skipped
            test "$ROOT_B" = skipped
            test "$AGGREGATE" = skipped
            test "$DB" = skipped
            test "$CONSUMERS" = skipped
          fi"""
REPORT_STEP_IF = ("      - name: Report container resource observations", "        if: always()")
# Pinned steps and step-level conditions per job. Pairs are (step header line, if: line), in order.
SPIKE_CLASS_STEP = """      - name: Classify a spike change
        id: spike
        run: python3 scripts/ci-change-class.py github-spike"""
# ELZ-544: the amendment check of a task pull request (scripts/check-task-amendment.py github) and its guard test run
# in the plan job on every event, before the roadmap check; neither step has an if:, so a failure fails the plan job.
AMENDMENT_STEP = """      - name: Check the task amendment
        run: python3 scripts/check-task-amendment.py github"""
AMENDMENT_TEST_STEP = "      - run: python3 scripts/test-task-amendment.py"
# The plan job computes both shard matrices and runs the partition tests.
SHARD_PLAN_STEP = """      - name: Plan the test shards
        id: shards
        run: python3 scripts/aggregate-shards.py github"""
AGGREGATE_TEST_STEP = "      - run: python3 scripts/test-aggregate-shards.py"
PR_DIFF_STEP = """      - name: Check pull request whitespace
        id: range
        if: ${{ github.event_name == 'pull_request' || github.event_name == 'workflow_dispatch' }}
        env:
          INPUT_BASE: ${{ inputs.base }}
          INPUT_HEAD: ${{ github.event.pull_request.head.sha || inputs.head }}
        run: python3 scripts/ci-pr-range.py"""
OWN_CONSUMERS_IF = "        if: ${{ github.event_name == 'pull_request' || github.event_name == 'workflow_dispatch' }}"
OWN_CONSUMERS_STEP = '''      - name: Run changed Piece own consumers
''' + OWN_CONSUMERS_IF + '''
        env:
          COMPARISON_BASE: ${{ needs.check-plan.outputs.comparison_base }}
        run: MIX_ENV=test mix run --no-start scripts/check-changed-piece-consumers.exs "$COMPARISON_BASE"'''
PLAN_PINNED = ["      - run: python3 scripts/test-ci-pr-range.py", PR_DIFF_STEP, CLASS_STEP + "\n" + PIECE_CLASS_STEP + "\n" + SPIKE_CLASS_STEP, CLASS_TEST_STEP, ROADMAP_SELF_TEST_STEP, RUNTIME_TEST_STEP, ROADMAP_STEP, DOCS_ONLY_STEP,
               AGGREGATE_TEST_STEP, SHARD_PLAN_STEP + "\n" + PLAN_STEP]
PLAN_STEP_IFS = [
    ("      - name: Check pull request whitespace", "        if: ${{ github.event_name == 'pull_request' || github.event_name == 'workflow_dispatch' }}"),
    ("      - name: Check the roadmap views", SKIP_IF),
    ("      - name: Docs-only check", DOCS_IF),
]
# Only the root-a job saves the caches (jobs saving the same key would race); the others only restore.
WORK_STEP_IFS = {
    "check-root": [
        ("      - name: Save the pinned S3 test server binary", MINIO_SAVE_IF),
        ("      - name: Save dependency cache after mix setup", DEPS_SAVE_IF),
        REPORT_STEP_IF,
    ],
    "check-root-b": [("      - name: Run changed Piece own consumers", OWN_CONSUMERS_IF), REPORT_STEP_IF],
    "check-aggregate": [REPORT_STEP_IF],
    "check-consumers-db": [REPORT_STEP_IF],
    "check-consumers": [REPORT_STEP_IF],
    "check-piece": [REPORT_STEP_IF],
}
# Approved triggers: push to main, same-repository pull_request, and workflow_dispatch with pinned backend range inputs.
# pull_request_target and every other event need a new reviewed policy.
_triggers = [
    "on:",
    "  push:",
    "    branches: [main]",
    "  pull_request:",
    "  workflow_dispatch:",
]
expected_triggers = {
    "symbolic-check.yml": _triggers + [
        "    inputs:", "      base:", "        description: Exact current main SHA",
        "        required: true", "        type: string", "      head:",
        "        description: Exact pull request head SHA", "        required: true", "        type: string",
    ],
    "symbolic-gleam.yml": _triggers,
}
HOSTED_BACKEND_GATE_STEP = """      - name: Verify the GitHub-hosted runner
        run: |
          test "$RUNNER_ENVIRONMENT" = github-hosted
          test "$RUNNER_OS" = Linux
          test "$RUNNER_ARCH" = X64
          . /etc/os-release
          test "$ID" = ubuntu
          test "$VERSION_ID" = 24.04
          echo "Hosted runner: $RUNNER_NAME"
          free -h || true"""
# The hosted Gleam checkout must not persist the job token either.
HOSTED_GLEAM_CHECKOUT = """      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false"""
GLEAM_RUNTIME_STEP = """      - name: Install runtime libraries
        working-directory: /
        run: sudo python3 "$GITHUB_WORKSPACE/scripts/ci-install-runtime.py\""""
HOSTED_GLEAM_GATE_STEP = """      - name: Verify the GitHub-hosted runner
        working-directory: /
        run: |
          test "$RUNNER_ENVIRONMENT" = github-hosted
          test "$RUNNER_OS" = Linux
          test "$RUNNER_ARCH" = X64
          . /etc/os-release
          test "$ID" = ubuntu
          test "$VERSION_ID" = 24.04
          echo "Hosted runner: $RUNNER_NAME\""""
# ELZ-060: the Gleam job installs the pinned compiler through the release-asset API with the job token;
# the token is exposed to this one step only.
GLEAM_SETUP_STEP = """      - name: Install the pinned Gleam compiler
        env:
          GITHUB_TOKEN: ${{ github.token }}
        run: ./scripts/setup.sh"""
# ELZ-432: the Gleam job sets up the BEAM with the action and the OTP version of the root jobs, both taken from
# the pinned spike job, so an OTP bump there moves this pin too. Its with: block is the OTP version alone.
GLEAM_BEAM_STEP = '\n'.join([
    next(line for line in SPIKE_JOB.split('\n') if line.startswith('      - uses: erlef/setup-beam@')),
    '        with:',
    next(line for line in SPIKE_JOB.split('\n') if line.startswith('          otp-version: ')),
])
TOKEN_EXPRESSION = re.compile(
    r"github\s*\.\s*token|github\s*\.\s*\*|github\s*\[|\bsecrets\b|tojson\s*\(\s*(?:github|secrets)\b",
    re.IGNORECASE)
digest_image = re.compile(r'\s+image:\s*[^\s@\'"]+@sha256:[0-9a-f]{64}\s*')
# ELZ-043: every action is pinned by a full commit SHA; a tag or branch can move.
pinned_action = re.compile(r'\s*(?:-\s+)?uses:\s*[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*@[0-9a-f]{40}(?:\s+#.*)?')
quoted_key = re.compile(r'\s*(?:-\s*)?(["\'])[^"\']*\1\s*:(?:\s|$)')
# Plain block scalars (`key: |`, `key: >-`); explicit indentation digits are not
# recognised, so their content stays subject to every check.
block_scalar = re.compile(r'(\s*(?:-\s+)?)[A-Za-z0-9_-]+\s*:\s*[|>][+-]?\s*(?:#.*)?')


def scalar_or_comment_lines(lines):
    """Indexes of block-scalar content and full-line comments: text, never keys."""
    skip = set()
    i = 0
    while i < len(lines):
        if lines[i].lstrip().startswith('#'):
            skip.add(i)
        m = block_scalar.fullmatch(lines[i])
        i += 1
        if not m:
            continue
        first = next((j for j in range(i, len(lines)) if lines[j].strip()), None)
        if first is None:
            break
        indent = len(lines[first]) - len(lines[first].lstrip(' '))
        if indent <= len(m.group(1)):  # content must be deeper than the key column
            continue
        while i < len(lines) and (not lines[i].strip() or lines[i][:indent] == ' ' * indent):
            skip.add(i)
            i += 1
    return skip


def line_problem(line):
    """Reject YAML forms the reviewed workflows never use, so line checks see every key.

    Not a parser: it only walks node starts on one line and fails closed.
    """
    i, n, depth, start = 0, len(line), 0, True
    flow_mapping = sequence_mapping = has_escape = False
    while i < n:
        c = line[i]
        if c in ' \t':
            i += 1
            continue
        if c == '#' and (i == 0 or line[i - 1] in ' \t'):
            break
        if start:
            if c in '"\'':
                j = i + 1
                while True:
                    if j >= n:
                        return 'quoted scalars must close on the same line'
                    if c == '"' and line[j] == '\\':
                        # A YAML escape (\\x6f, \\u006f) decodes before GitHub reads ${{ }}, so it could hide
                        # github.token, secrets or vars from the raw-text checks; reported once the line scanned clean.
                        has_escape = True
                        j += 2
                        continue
                    if line[j] == c:
                        if c == "'" and j + 1 < n and line[j + 1] == "'":
                            j += 2
                            continue
                        break
                    j += 1
                i, start = j + 1, False
                continue
            if c in '[{':
                flow_mapping = flow_mapping or c == '{'
                depth += 1
                i += 1
                continue
            if depth and c in ']}':
                depth -= 1
                i, start = i + 1, False
                continue
            if c == '-' and not depth and (i + 1 == n or line[i + 1] == ' '):
                i += 1
                continue
            if c in '&*?!%@`':
                return 'anchors, aliases, tags and explicit keys are outside the reviewed source convention'
            if line.startswith('<<', i):
                return 'merge keys are outside the reviewed source convention'
            j = i
            while j < n:
                d = line[j]
                if d == ':' and (j + 1 == n or line[j + 1] == ' '
                                 or (depth and line[j + 1] in ',[]{}')):
                    break
                if d == '#' and j > i and line[j - 1] in ' \t':
                    break
                if depth and d in ',[]{}':
                    break
                j += 1
            i, start = j, False
            continue
        if c == ':' and depth:
            sequence_mapping = True
        if c == ':' or (depth and c == ','):
            i, start = i + 1, True
            continue
        if depth and c in ']}':
            depth -= 1
            i += 1
            continue
        return 'unexpected YAML token'
    if depth:
        return 'flow collections must close on the same line'
    if flow_mapping:
        return 'flow mappings are outside the reviewed source convention'
    if sequence_mapping:
        return 'mappings inside flow sequences are outside the reviewed source convention'
    if has_escape:
        return 'escapes in double-quoted scalars are outside the reviewed source convention'
    return None


files = sorted(pathlib.Path('.github/workflows').glob('*.y*ml'))
errors = []
for name in expected.keys() - {file.name for file in files}:
    errors.append(f'Missing required workflow: {name}')
for file in files:
    if file.name not in expected:
        errors.append(f'{file}: new workflows require an explicit runner-role policy')
        continue
    lines = file.read_text().splitlines()
    on_roots = [i for i, line in enumerate(lines)
                if re.match(r'''^["']?(?:on|true)["']?\s*:''', line)]
    trigger_block = []
    if len(on_roots) == 1:
        start = on_roots[0]
        end = next((i for i in range(start + 1, len(lines))
                    if re.match(r'^[^\s#]', lines[i])), len(lines))
        trigger_block = [line.rstrip() for line in lines[start:end]
                         if line.strip() and not line.lstrip().startswith('#')]
    if trigger_block != expected_triggers[file.name]:
        errors.append(f'{file}: triggers must be exactly push to main, pull_request and workflow_dispatch')
    # Script text and comments are not YAML keys; structure checks below still see every line.
    skip = scalar_or_comment_lines(lines)
    yaml_lines = [line for i, line in enumerate(lines) if i not in skip]
    for line in yaml_lines:
        if problem := line_problem(line):
            errors.append(f'{file}: {problem}: {line.strip()}')
    if any(re.match(r'(?:---|\.\.\.)(?:\s|$)|%', line) for line in lines):
        errors.append(f'{file}: one YAML document without directives is required')
    if any('pull_request_target' in line for line in yaml_lines):
        errors.append(f'{file}: pull_request_target is not an approved trigger')
    if any(quoted_key.match(line) for line in yaml_lines):
        errors.append(f'{file}: quoted YAML keys are outside the reviewed source convention')
    if any('\t' in line[:len(line) - len(line.lstrip())] for line in lines):
        errors.append(f'{file}: tab indentation is outside the reviewed source convention')
    for line in yaml_lines:
        # Every visible line starts a key or a list item; a plain-scalar continuation
        # line (for example a second line under a pinned uses:) is outside the convention.
        if line.strip() and not re.match(r'\s*(?:-\s+)?[A-Za-z_$][^:#]*:(?:\s|$)|\s*-\s+\S', line):
            errors.append(f'{file}: plain-scalar continuation lines are outside the reviewed source convention: {line.strip()}')
        if re.match(r'\s*image\s*:', line) and not digest_image.fullmatch(line):
            errors.append(f'{file}: container images must be pinned by @sha256 digest: {line.strip()}')
        # GitHub reads step keys without regard to case, so `Uses:` or `USES:` would still select an action;
        # only the reviewed lower-case spelling is accepted, and every spelling must be pinned.
        uses_key = re.match(r'\s*(?:-\s*)?(uses)\s*:', line, re.IGNORECASE)
        if uses_key and uses_key.group(1) != 'uses':
            errors.append(f'{file}: step keys must be spelled in lower case (uses:): {line.strip()}')
        if uses_key and not pinned_action.fullmatch(line):
            errors.append(f'{file}: actions must be pinned by a full commit SHA: {line.strip()}')
        if re.fullmatch(r'\s*container\s*:\s*[^\s#].*', line):
            errors.append(f'{file}: container must be a mapping with a digest-pinned image')
    spec = expected[file.name]
    names = [item[0] for item in spec]
    jobs_roots = [i for i, line in enumerate(lines) if line == 'jobs:']
    job_headers = []
    end = len(lines)
    if len(jobs_roots) == 1:
        start = jobs_roots[0] + 1
        if any(re.match(r'^[^\s#]', line) for line in lines[start:]):
            errors.append(f'{file}: jobs: must be the last top-level key')
        job_headers = [(i, m.group(1)) for i in range(start, end)
                       if (m := re.fullmatch(r'  ([A-Za-z_][A-Za-z0-9_-]*):\s*', lines[i]))]
        # Flow-style, aliased or explicit-key jobs would hide runs-on from the line checks:
        # every line indented less than a job body must be a bare block-style job header.
        for i in range(start, end):
            line = lines[i]
            indent = len(line) - len(line.lstrip(' '))
            if (line.strip() and not line.lstrip().startswith('#') and indent < 4
                    and not re.fullmatch(r'  [A-Za-z_][A-Za-z0-9_-]*:\s*', line)):
                errors.append(f'{file}: jobs must be block-style mappings: {line.strip()}')
    shape_ok = [name for _, name in job_headers] == names
    if not shape_ok:
        if len(names) == 1:
            errors.append(f'{file}: exactly one {names[0]} job is required')
        else:
            errors.append(f'{file}: exactly the jobs {", ".join(names)} are required, in this order')
    pinned_tokens = []
    job_ranges = []
    for k, (name, head, runs_on, hosted, role) in enumerate(spec if shape_ok else []):
        h = job_headers[k][0]
        e = job_headers[k + 1][0] if k + 1 < len(job_headers) else len(lines)
        block = range(h, e)
        job_ranges.append(block)
        if lines[h + 1:h + 1 + len(head)] != head:
            expected_header = ", ".join(line.strip() for line in head)
            errors.append(f'{file}: {name}: expected job header {expected_header}')
        selectors = [i for i in block if re.match(r'\s*(?:-\s*)?runs-on\s*:', lines[i])]
        if (len(selectors) != 1 or selectors[0] in skip or selectors[0] != h + 1 + len(head)
                or lines[selectors[0]] != '    ' + runs_on):
            errors.append(f'{file}: every job must use {runs_on} ({name})')
        containers = [i for i in block if re.match(r'\s*(?:-\s*)?container\s*:', lines[i])]
        # A hosted job is pinned by its exact header and has no job container.
        if lines[h + 2 + len(head):h + 2 + len(head) + len(hosted)] != hosted:
            errors.append(f'{file}: the hosted job header lines below runs-on changed ({name})')
        if containers:
            errors.append(f'{file}: a hosted job must not use a job container ({name})')
        # Steps must be one visible block-style list, so the gate below is a real first step.
        steps = [i for i in block if re.match(r'\s*(?:-\s*)?steps\s*:', lines[i])]
        if len(steps) != 1 or lines[steps[0]] != '    steps:' or steps[0] in skip:
            errors.append(f'{file}: the job must keep one block-style steps: list ({name})')
        gate_step = {
            'symbolic-check.yml': HOSTED_BACKEND_GATE_STEP,
            'symbolic-gleam.yml': HOSTED_GLEAM_GATE_STEP,
        }.get(file.name)
        if gate_step is not None:
            gate_lines = gate_step.split('\n')
            after_gate = steps[0] + 1 + len(gate_lines) if len(steps) == 1 else e
            # The gate must be a whole step: up to the next step only its own script text
            # may follow, so no key such as if:, continue-on-error: or shell: can switch it off.
            next_step = next((i for i in range(after_gate, e) if lines[i].startswith('      - ')), None)
            if (len(steps) != 1 or lines[steps[0] + 1:after_gate] != gate_lines
                    or any(i in skip for i in range(steps[0] + 1, steps[0] + 2))
                    or next_step is None
                    or any(lines[i].strip() and i not in skip for i in range(after_gate, next_step))):
                errors.append(f'{file}: approved runner identity gate is missing or changed ({name})')
        if len(steps) == 1:
            # No job-level key (strategy:, services:, environment:, continue-on-error:) may follow the steps list.
            late = [i for i in range(steps[0] + 1, e)
                    if lines[i].strip() and not lines[i].lstrip().startswith('#') and i not in skip
                    and len(lines[i]) - len(lines[i].lstrip(' ')) <= 4]
            if late:
                errors.append(f'{file}: a hosted job must end with its steps list ({name}): {lines[late[0]].strip()}')
        if name in ('check-hosted', 'gleam-hosted'):
            refusal = (GLEAM_FORK_REFUSAL_STEP if name == 'gleam-hosted' else FORK_REFUSAL_STEP).split('\n')
            refusal_at = next_step if next_step is not None else e
            refusal_end = refusal_at + len(refusal)
            if any(lines[i].strip() for i in range(after_gate, refusal_at)):
                errors.append(f'{file}: the identity gate step must end at its pinned text, right before the refusal step ({name})')
            if (lines[refusal_at:refusal_end] != refusal
                    or refusal_end >= e or not lines[refusal_end].startswith('      - ')):
                errors.append(f'{file}: the pinned fork refusal must immediately follow the identity gate ({name})')
        if file.name == 'symbolic-gleam.yml':
            # Conditions could switch off the refusal or a Gleam check.
            for i in block:
                if i not in skip and re.match(r'\s*(?:-\s+)?if\s*:', lines[i]):
                    errors.append(f'{file}: unreviewed if: key ({name}): {lines[i].strip()}')
            pin = HOSTED_GLEAM_CHECKOUT.split('\n')
            found = [i for i in block if re.match(r'\s*(?:-\s+)?uses\s*:\s*actions/checkout@', lines[i])]
            after_pin = ([line for line in lines[found[0] + len(pin):e]
                          if line.strip() and not line.lstrip().startswith('#')] if len(found) == 1 else [])
            if (len(found) != 1 or lines[found[0]:found[0] + len(pin)] != pin or found[0] in skip
                    or not after_pin or not after_pin[0].startswith('      - ')):
                errors.append(f'{file}: the pinned checkout step (persist-credentials: false) is missing or changed ({name})')
            runtime = GLEAM_RUNTIME_STEP.split('\n')
            if (len(found) != 1 or lines[found[0] + len(pin):found[0] + len(pin) + len(runtime)] != runtime
                    or len(after_pin) <= len(runtime) or not after_pin[len(runtime)].startswith('      - ')):
                errors.append(f'{file}: the pinned runtime step must immediately follow checkout ({name})')
            # The refusal runs before checkout. Runtime and BEAM setup follow checkout back to back.
            beam = GLEAM_BEAM_STEP.split('\n')
            step_starts = [i for i in range(steps[0] + 1, e) if lines[i].startswith('      - ') and i not in skip] \
                if len(steps) == 1 else []
            if (len(found) != 1 or len(step_starts) < 5
                    or step_starts[:5] != [steps[0] + 1, refusal_at, refusal_end, found[0] + len(pin),
                                           found[0] + len(pin) + len(runtime)]
                    or step_starts[2] != found[0]
                    or lines[step_starts[4]:step_starts[4] + len(beam)] != beam):
                errors.append(f'{file}: the pinned BEAM setup step must immediately follow the runtime step, '
                              f'after only the identity, fork refusal, checkout and runtime steps ({name})')
        if file.name == 'symbolic-check.yml':
            # ELZ-073: the pinned steps and conditions depend on the role of the job.
            def pin(step_text):
                step_lines = step_text.split('\n')
                found = [i for i in block if lines[i:i + len(step_lines)] == step_lines]
                after_step = ([line for line in lines[found[0] + len(step_lines):e]
                               if line.strip() and not line.lstrip().startswith('#')] if len(found) == 1 else [])
                # A pinned step ends where the next step starts, or where the job ends: no key can be appended.
                if len(found) != 1 or found[0] in skip or (after_step and not after_step[0].startswith('      - ')):
                    errors.append(f'{file}: the pinned step "{step_lines[0].strip()[2:]}" is missing or changed ({name})')
                    return None
                return found[0]

            checkout = CHECKOUT_STEP.split('\n')
            checkouts = [i for i in block if re.match(r'\s*(?:-\s+)?uses\s*:\s*actions/checkout@', lines[i])]
            # The step must end where the next step starts: no further input (ref:, repository:, token:) may follow.
            after_checkout = ([line for line in lines[checkouts[0] + len(checkout):e]
                               if line.strip() and not line.lstrip().startswith('#')]
                              if len(checkouts) == 1 else [])
            checkout_ok = not (len(checkouts) != 1 or lines[checkouts[0]:checkouts[0] + len(checkout)] != checkout
                               or checkouts[0] in skip or not after_checkout or not after_checkout[0].startswith('      - '))
            if role == 'aggregate':
                if checkouts:
                    errors.append(f'{file}: the aggregating job must not check out the repository ({name})')
            elif not checkout_ok:
                errors.append(f'{file}: the pinned checkout step (persist-credentials: false) is missing or changed ({name})')
            if role == 'plan':
                decision = DECISION_STEP.split('\n')
                starts = [i for i in block if lines[i:i + len(decision)] == decision]
                rest = [line for line in lines[starts[0] + len(decision):e]
                        if line.strip() and not line.lstrip().startswith('#')] if len(starts) == 1 else []
                if (len(starts) != 1 or starts[0] in skip or lines[starts[0] - 1] != '      - run: python3 scripts/test-ci-skip.py'
                        or not rest or not rest[0].startswith('      - ')):
                    errors.append(f'{file}: the pinned decision step is missing or changed ({name})')
                else:
                    pinned_tokens.append(starts[0] + 3)
                for pinned_step in PLAN_PINNED:
                    pin(pinned_step)
                roadmap_at = [i for i in block if lines[i] == ROADMAP_STEP.split('\n')[0]]
                for pinned_step in (AMENDMENT_STEP, AMENDMENT_TEST_STEP):
                    at = pin(pinned_step)
                    if at is not None and (len(roadmap_at) != 1 or at > roadmap_at[0]):
                        errors.append(f'{file}: the pinned step "{pinned_step.split(chr(10))[0].strip()[2:]}" '
                                      f'must come before the roadmap check ({name})')
                expected_ifs = PLAN_STEP_IFS
            elif role == 'work':
                # ELZ-110: one pinned runtime install now separates checkout from the intact S3 block.
                # Only the root job saves the binary (the other jobs only restore it).
                s3_steps = [MINIO_CACHE_STEPS[0], MINIO_START_STEP] + ([MINIO_CACHE_STEPS[1]] if name == 'check-root' else [])
                s3_block = '\n'.join(s3_steps).split('\n')
                runtime = pin(RUNTIME_STEP)
                if checkout_ok and runtime != checkouts[0] + len(checkout):
                    errors.append(f'{file}: the pinned runtime step must immediately follow checkout ({name})')
                s3_start = runtime + len(RUNTIME_STEP.split('\n')) if runtime is not None else -1
                s3_rest = [line for line in lines[s3_start + len(s3_block):e]
                           if line.strip() and not line.lstrip().startswith('#')] if s3_start >= 0 else []
                if (s3_start < 0 or lines[s3_start:s3_start + len(s3_block)] != s3_block or s3_start in skip
                        or not s3_rest or not s3_rest[0].startswith('      - ')):
                    errors.append(f'{file}: the pinned S3 test server steps are missing or changed ({name})')
                else:
                    pinned_tokens.append(s3_start + len(MINIO_CACHE_STEPS[0].split('\n')) + 3)
                database = pin(WORK_DATABASE_STEP)
                if checkout_ok and database is not None and database + len(WORK_DATABASE_STEP.splitlines()) != checkouts[0]:
                    errors.append(f'{file}: the disposable database step must immediately precede checkout ({name})')
                check_at = pin(MIX_CHECK_STEPS[name])
                if name == "check-root-b":
                    own_at = pin(OWN_CONSUMERS_STEP)
                    if check_at is not None and own_at is not None and own_at <= check_at:
                        errors.append(f"{file}: changed Piece consumers must run after the root check ({name})")
                expected_ifs = WORK_STEP_IFS[name]
            elif role == 'spike':
                # ELZ-431: the spike job compiles the root project (`mix setup`) and runs the spike through
                # `mix elzoo.ash_spike` against the same disposable PostgreSQL as the work jobs. It is pinned
                # whole, from its header line to the line before the next job: nothing may be moved, dropped
                # or appended — a second database preparation step after the success marker would pass a
                # steps-only pin and then fail at the duplicate CREATE ROLE. It restores the shared
                # dependency cache but never saves it and has no S3 steps.
                if lines[h:e] != SPIKE_JOB.split('\n'):
                    errors.append(f'{file}: the pinned spike job is missing or changed ({name})')
                expected_ifs = [("      - name: Check the Ash spike", "        if: ${{ needs.check-plan.outputs.ash == 'true' }}")]
            else:
                require_at = pin(AGG_STEP)
                step_starts = [i for i in block if lines[i].startswith('      - ') and len(steps) == 1 and i > steps[0]]
                if len(steps) != 1 or step_starts != [steps[0] + 1, refusal_at, require_at]:
                    errors.append(f'{file}: the aggregating job has exactly the identity, fork refusal and require steps ({name})')
                expected_ifs = []
            # Any if: key other than the reviewed 8-space step-level lines (a header-form `- if:`, or another
            # indentation) is outside the convention; the job-level gate sits at h + 1.
            for i in block:
                if (i != h + 1 and i not in skip and re.match(r'\s*(?:-\s+)?if\s*:', lines[i])
                        and not lines[i].startswith('        if:')):
                    errors.append(f'{file}: unreviewed if: key ({name}): {lines[i].strip()}')
            pairs = []
            for i in block:
                if lines[i].startswith('        if:') and i not in skip:
                    header = next((j for j in range(i - 1, h, -1) if lines[j].startswith('      - ')), None)
                    pairs.append((lines[header] if header is not None else '', lines[i]))
            if pairs != expected_ifs:
                errors.append(f'{file}: step-level conditions are not the reviewed ones ({name})')
            # ELZ-071: the queue accepts the docs-only marker line, so the pinned Docs-only check step is the one
            # place in the workflow that may print it (the step text itself is pinned above). ELZ-073: the full-check
            # marker is printed by the aggregating job only.
            docs_lines = [i for i in block if DOCS_ONLY_MARKER in lines[i]]  # raw lines: script text and comments count
            full_lines = [i for i in block if FULL_MARKER in lines[i]]
            if sum("ELZOO SPIKE CHECK PASSED" in lines[i] for i in block) != (1 if role == "spike" else 0):
                errors.append(f'{file}: the spike marker belongs only in the pinned spike job ({name})')
            if len(docs_lines) != (1 if role == 'plan' else 0):
                errors.append(f'{file}: the docs-only marker may be printed by the pinned Docs-only check step only ({name})')
            if len(full_lines) != (1 if role == 'aggregate' else 0):
                errors.append(f'{file}: the full-check marker may be printed by the pinned aggregating step only ({name})')
            # ELZ-073: the part markers are printed by `mix check --part` only; the queue accepts them as part evidence,
            # so no workflow line may print one. Review of PR #144, should-fix 2.
            # Limit (ELZ-078): the check finds only a marker written in full on one line, as for the other markers of
            # this guard; a marker built in a shell script (a printf of two pieces) passes it.
            part_lines = [i for i in block if any(marker in lines[i] for marker in PART_MARKERS)]
            if part_lines:
                errors.append(f'{file}: a part marker may be printed by mix check --part only, not by the workflow ({name})')
            own_steps = sum("scripts/check-changed-piece-consumers.exs" in lines[i] for i in block)
            if own_steps != (1 if name == "check-root-b" else 0):
                errors.append(f'{file}: changed Piece own consumers run once in check-root-b ({name})')
            # Only the root job saves caches (three jobs saving one key would race, and a save step that no pinned
            # condition covers is invisible to the step-level comparison). `actions/cache@` saves in its post step too.
            # Case-insensitive (ELZ-078): the pinned-action check allows capitals in an action name, and GitHub resolves
            # the owner and repository part without regard to case (the path inside the repository is probably case-
            # sensitive, so a capital spelling may not even run; refusing it is the safe side). The pattern sees only
            # `actions/cache` and `actions/cache/save` written in this form; other spellings (a `.` path part) and other
            # actions that cache are not counted (follow-ups on #147).
            cache_saves = [i for i in block if re.search(r'uses\s*:\s*actions/cache(?:/save)?@', lines[i], re.IGNORECASE)]
            if len(cache_saves) != (2 if name == 'check-root' else 0):
                errors.append(f'{file}: only the root job saves caches, with exactly two save steps ({name})')
    # ELZ-069: no workflow reads `vars` (the lane variable is gone), and no self-hosted runner, label list or
    # tier input may come back. Case-insensitive and on raw lines, script text and comments included: GitHub
    # expressions ignore case.
    for i, line in enumerate(lines):
        if re.search(r'\bvars\b|ELZOO_CI_LANE', line, re.IGNORECASE):
            errors.append(f'{file}: vars and the repository variable ELZOO_CI_LANE are not allowed: {line.strip()}')
        if re.search(r'self[-_ ]?hosted', line, re.IGNORECASE):
            errors.append(f'{file}: self-hosted runners are not allowed in this repository: {line.strip()}')
    for line in yaml_lines:
        if re.match(r'\s*(?:-\s+)?labels\s*:', line):
            errors.append(f'{file}: a labels: list could select a runner and is not allowed: {line.strip()}')
        if re.match(r'\s*(?:-\s+)?inputs\s*:', line) and not (file.name == "symbolic-check.yml" and line == "    inputs:" and trigger_block == expected_triggers[file.name]):
            errors.append(f'{file}: workflow_dispatch inputs (the tier input) are not allowed: {line.strip()}')
    # Token exposure: github.token and secrets appear nowhere except the pinned steps.
    # Case-insensitive and tolerant of spacing, bracket access and whole-object dumps; script text and
    # comments are included on purpose (the check reads raw lines). A source-convention check only.
    token_lines = [i for i, line in enumerate(lines) if TOKEN_EXPRESSION.search(line)]
    if file.name == 'symbolic-gleam.yml':
        step = GLEAM_SETUP_STEP.split('\n')
        starts = [i for i in range(len(lines)) if lines[i:i + len(step)] == step]
        # The Gleam job has exactly one pinned setup step.
        pinned = (shape_ok and len(starts) == len(job_ranges)
                  and all(sum(1 for t in starts if t in r) == 1 for r in job_ranges)
                  and all(t not in skip for t in starts)
                  and token_lines == [t + 2 for t in starts])
        for t in starts if pinned else []:
            before = lines[t - 1]
            # The first line after the step that is neither blank nor a comment decides where the step ends.
            rest = [line for line in lines[t + len(step):] if line.strip() and not line.lstrip().startswith('#')]
            after = rest[0] if rest else ''
            # The step must follow the setup-node step and end where the next step starts, so no key
            # (shell:, if:, working-directory:, continue-on-error:) can be appended to it.
            pinned = pinned and (before == "          node-version: '26.13.1'"
                                 and (not after or after.startswith('      - ')
                                      or len(after) - len(after.lstrip(' ')) <= 4))
        if not pinned:
            errors.append(f'{file}: the pinned Gleam setup step is missing or changed, or the token appears elsewhere')
        # ELZ-432: exactly one BEAM setup step, the pinned one, and it ends where the next step starts, so no
        # input (elixir-version:, version-file:) and no step key can be added to it. Script text and comments
        # that spell the action count too, which fails closed.
        beam = GLEAM_BEAM_STEP.split('\n')
        beam_starts = [i for i, line in enumerate(lines)
                       if re.match(r'\s*(?:-\s+)?uses\s*:\s*["\']?erlef/setup-beam\b', line, re.IGNORECASE)]
        beam_rest = ([line for line in lines[beam_starts[0] + len(beam):]
                      if line.strip() and not line.lstrip().startswith('#')] if len(beam_starts) == 1 else [])
        beam_after = beam_rest[0] if beam_rest else ''
        if (not shape_ok or len(beam_starts) != 1 or not any(beam_starts[0] in r for r in job_ranges)
                or beam_starts[0] in skip or lines[beam_starts[0]:beam_starts[0] + len(beam)] != beam
                or not (not beam_after or beam_after.startswith('      - ')
                        or len(beam_after) - len(beam_after.lstrip(' ')) <= 4)):
            errors.append(f'{file}: the pinned BEAM setup step (with: exactly {beam[-1].strip()}, '
                          f'the OTP version of the root jobs) is missing or changed')
    elif token_lines != pinned_tokens:
        errors.append(f'{file}: github.token and secrets are not allowed in this workflow outside the pinned decision and S3 test server steps')
    # Token permissions: one top-level contents: read block, plus actions: read and pull-requests: read on check-plan only; never write.
    perm_lines = [i for i, line in enumerate(lines) if re.match(r'\s*permissions\s*:', line)]
    expected_perms = ['permissions:'] + (['    permissions:'] * len(spec) if file.name == 'symbolic-check.yml' else [])
    top = perm_lines[0] if perm_lines else None
    if ([lines[i] for i in perm_lines] != expected_perms or top is None or lines[top:top + 2] != ['permissions:', '  contents: read']
            or (top + 2 < len(lines) and lines[top + 2].strip() and lines[top + 2][0] == ' ')
            or any(re.search(r':\s*write(?:-all)?\b|permissions\s*:\s*\S', line) for line in yaml_lines)):
        errors.append(f'{file}: token permissions must be exactly the reviewed ones (contents: read; actions: read and pull-requests: read on check-plan only; no write)')
    if file.name == 'symbolic-check.yml' and any(
            re.match(r'\s*(?:-\s+)?(?:defaults|shell|continue-on-error)\s*:', line) for line in yaml_lines):
        errors.append(f'{file}: defaults:, shell: and continue-on-error: could disable the runner identity gate')
    if file.name == 'symbolic-gleam.yml' and any(
            re.match(r'\s*(?:-\s+)?(?:shell|continue-on-error)\s*:', line) for line in yaml_lines):
        errors.append(f'{file}: shell: and continue-on-error: could disable a Gleam gate or check')
    if any(re.match(r'\s*(?:-\s*)?uses:\s*.*\.github/workflows/', line) for line in lines):
        errors.append(f'{file}: reusable workflow runners need explicit policy review')
if errors:
    print('\n'.join(errors), file=sys.stderr)
    sys.exit(1)
print('All workflow jobs are the reviewed GitHub-hosted jobs; no self-hosted runner, label list, tier input or lane variable')
