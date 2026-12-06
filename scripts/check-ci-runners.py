#!/usr/bin/env python3
"""Check the repository's CI workflows: two workflows, GitHub-hosted jobs only, in the reviewed shape."""
import sys
import os

# Re-enter with the selected interpreter; the entry point's repository-relative
# location and caller's working directory are preserved.
if not (sys.flags.isolated and sys.flags.no_site and sys.flags.dont_write_bytecode):
    os.execv(sys.executable, [sys.executable, "-I", "-S", "-B",
                            os.path.abspath(__file__), *sys.argv[1:]])

import importlib.util
import pathlib
import re
import stat

MAX_WORKFLOW_BYTES = 128 * 1024
MAX_DEPTH = 32
MAX_NODES = 10000


def pinned_parser():
    path = pathlib.Path(__file__).resolve().with_name("ci-yaml-parser.py")
    spec = importlib.util.spec_from_file_location("ci_yaml_parser", path)
    helper = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(helper)
    return helper.load_pinned_yaml()


try:
    parser = pinned_parser()
except Exception as error:
    sys.exit(f"YAML parser pin refused: {error}")

# These classes are from the verified pure-Python pin only.
from ruamel.yaml.composer import Composer
from ruamel.yaml.events import AliasEvent, MappingStartEvent, ScalarEvent, SequenceStartEvent
from ruamel.yaml.nodes import MappingNode, ScalarNode, SequenceNode


class UnsupportedWorkflow(ValueError):
    pass


class WorkflowComposer(Composer):
    """Limit composition and reject constructs before safe construction."""

    def compose_document(self):
        self.nodes = 0
        event = self.parser.peek_event()
        if event.explicit or event.version or event.tags:
            raise UnsupportedWorkflow("one YAML document without directives is required")
        self.root = super().compose_document()
        return self.root

    def compose_node(self, parent, index):
        self.nodes += 1
        if self.nodes > MAX_NODES:
            raise UnsupportedWorkflow("workflow YAML node limit exceeded")
        event = self.parser.peek_event()
        if isinstance(event, AliasEvent) or event.anchor is not None or event.tag is not None:
            raise UnsupportedWorkflow("anchors, aliases and tags are outside the reviewed YAML subset")
        if isinstance(event, MappingStartEvent) and event.flow_style:
            raise UnsupportedWorkflow("flow mappings are outside the reviewed source convention")
        if isinstance(event, SequenceStartEvent) and event.flow_style:
            # The reviewed flow sequences contain scalars only; no maps or nested lists.
            if isinstance(parent, SequenceNode) and parent.flow_style:
                raise UnsupportedWorkflow("nested flow collections are outside the reviewed source convention")
        is_key = isinstance(parent, MappingNode) and index is None
        if is_key:
            if not isinstance(event, ScalarEvent):
                raise UnsupportedWorkflow("workflow mapping keys must be strings")
            if event.style is not None:
                raise UnsupportedWorkflow("quoted YAML keys are outside the reviewed source convention")
            if event.value == "<<":
                raise UnsupportedWorkflow("merge keys are outside the reviewed source convention")
        node = super().compose_node(parent, index)
        if isinstance(node, ScalarNode):
            if is_key and node.tag != "tag:yaml.org,2002:str":
                raise UnsupportedWorkflow("workflow mapping keys must be strings")
            if node.tag not in {"tag:yaml.org,2002:" + kind for kind in ("str", "int", "bool", "null")}:
                raise UnsupportedWorkflow("unsupported YAML scalar type")
        return node


parser.Composer = WorkflowComposer
parser.max_depth = MAX_DEPTH

# ELZ-069: the repository has one lane, GitHub-hosted. The self-hosted jobs, the lane variable ELZOO_CI_LANE and the
# tier input are gone; no workflow reads `vars`. Each workflow has exactly one job whose `if:` line is pinned here.
HOSTED_BACKEND_GATE = """    if: ${{ github.event_name == 'push' || github.event_name == 'workflow_dispatch' || (github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository) }}"""
# A hosted job runs on this one label, without a job container. The trusted
# fragments describe the exact parsed permission, time, environment and service values.
HOSTED_LABEL = "runs-on: ubuntu-24.04"
# ELZ-129: the backend workflow now has nine jobs. `check-plan` runs the guards, the classification and the push-skip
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
# ELZ-064: the disposable S3 test server. Its start step is the only other backend step that sees the job
# token (to fetch the pinned release asset); the restore and save steps use the same pinned cache key.
MINIO_KEY = "elzoo-minio-RELEASE.2025-09-07T16-13-09Z-7c5bd8512c6e966455b1d198209358b2d191c77a83ab377c4073281065fb855f"
MINIO_START_STEP = """      - name: Start the disposable S3 test server
        id: minio
        env:
          GITHUB_TOKEN: ${{ github.token }}
        run: python3 scripts/ci-minio.py"""
MINIO_SAVE_IF = "        if: ${{ matrix.shard == 1 && steps.minio.outputs.source != 'cache' }}"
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
# work job (`mix check --part ...`), and the parsed step mappings and run values are pinned exactly.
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
# The previously partial pins now form the complete trusted workflow policy.
# Reuse the spike's shared dependency/BEAM pin; moving it moves all jobs.
def spike_step(label):
    text = SPIKE_JOB[SPIKE_JOB.index("      - " + label):]
    return text.split("\n      - ", 1)[0]


HOST_LOAD_STEP = spike_step("name: Report host load and memory context")
BEAM_STEP = spike_step("uses: erlef/setup-beam@")
DEPS_RESTORE_STEP = spike_step("name: Restore dependency cache")
LOCAL_SETUP_STEPS = ["      - run: mix local.hex --force", "      - run: mix local.rebar --force",
                     "      - run: mix setup"]
BEAM_REPORT_STEP = """      - name: Report BEAM capacity
        run: |
          erl -noshell -eval 'io:format("BEAM schedulers=~p online=~p dirty_cpu=~p dirty_io=~p~n", [erlang:system_info(schedulers), erlang:system_info(schedulers_online), erlang:system_info(dirty_cpu_schedulers_online), erlang:system_info(dirty_io_schedulers)]), halt().'"""
DEPS_SAVE_STEP = """      - name: Save dependency cache after mix setup
        if: ${{ matrix.shard == 1 && steps.deps-cache.outputs.cache-hit != 'true' }}
        uses: actions/cache/save@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0
        with:
          path: |
            deps
            _build
            spikes/ash_foundation/deps
            spikes/ash_foundation/_build
          key: ${{ steps.deps-cache.outputs.cache-primary-key }}"""
RESOURCE_REPORT_STEP = """      - name: Report container resource observations
        if: always()
        run: |
          if test -r /sys/fs/cgroup/memory.peak; then
            echo "cgroup memory peak bytes: $(cat /sys/fs/cgroup/memory.peak)"
          else
            echo "cgroup memory peak unavailable"
          fi
          if test -r "$RUNNER_TEMP/elzoo-ci-cpu.json"; then
            cat "$RUNNER_TEMP/elzoo-ci-cpu.json"
          else
            echo "cgroup CPU sample unavailable"
          fi
          sed -n '1,5p' /proc/meminfo
          cat /proc/loadavg"""
GLEAM_NODE_STEP = """      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with:
          node-version: '26.13.1'"""
GLEAM_LOCK_STEP = """      - name: Locked dependencies remain unchanged
        run: |
          git rev-parse --is-inside-work-tree
          git diff --exit-code HEAD -- manifest.toml package-lock.json"""

PLAN_STEPS = [
    HOSTED_BACKEND_GATE_STEP, CHECKOUT_STEP, PR_DIFF_STEP,
    CLASS_STEP, PIECE_CLASS_STEP, SPIKE_CLASS_STEP, AMENDMENT_STEP,
    "      - run: python3 scripts/check-claims.py",
    "      - run: python3 scripts/check-ci-runners.py",
    "      - run: python3 scripts/test-ci-runners.py",
    "      - run: python3 scripts/test-ci-pr-range.py", RUNTIME_TEST_STEP,
    "      - run: python3 scripts/test-merge-queue.py",
    "      - run: python3 scripts/test-ci-minio.py", CLASS_TEST_STEP,
    ROADMAP_SELF_TEST_STEP, AMENDMENT_TEST_STEP, AGGREGATE_TEST_STEP,
    "      - run: python3 scripts/test-worker-services.py",
    "      - run: python3 scripts/test-ci-skip.py", DECISION_STEP,
    ROADMAP_STEP, DOCS_ONLY_STEP, SHARD_PLAN_STEP, PLAN_STEP,
]

GLEAM_STEPS = [
    HOSTED_GLEAM_GATE_STEP, GLEAM_FORK_REFUSAL_STEP, HOSTED_GLEAM_CHECKOUT,
    GLEAM_RUNTIME_STEP, GLEAM_BEAM_STEP, BEAM_REPORT_STEP, GLEAM_NODE_STEP,
    GLEAM_SETUP_STEP, "      - run: npx --no-install playwright install-deps chromium",
    "      - run: ./scripts/check.sh", GLEAM_LOCK_STEP,
]


def work_steps(name):
    steps = [HOSTED_BACKEND_GATE_STEP, HOST_LOAD_STEP, WORK_DATABASE_STEP, CHECKOUT_STEP,
             RUNTIME_STEP, MINIO_CACHE_STEPS[0], MINIO_START_STEP]
    if name == "check-root":
        steps.append(MINIO_CACHE_STEPS[1])
    steps += [BEAM_STEP, BEAM_REPORT_STEP, DEPS_RESTORE_STEP, *LOCAL_SETUP_STEPS]
    if name == "check-root":
        steps.append(DEPS_SAVE_STEP)
    steps.append(MIX_CHECK_STEPS[name])
    if name == "check-root-b":
        steps.append(OWN_CONSUMERS_STEP)
    return steps + [RESOURCE_REPORT_STEP]


def trusted_source(filename):
    gleam = filename == "symbolic-gleam.yml"
    lines = ["name: " + ("Gleam" if gleam else "Check"), *expected_triggers[filename],
             "permissions:", "  contents: read", "concurrency:",
             "  group: " + ("gleam-" if gleam else "check-") +
             "${{ github.event_name == 'pull_request' && github.ref || github.run_id }}",
             "  cancel-in-progress: ${{ github.event_name == 'pull_request' }}", "jobs:"]
    for name, head, runner, header, role in expected[filename]:
        if role == "spike":
            lines.append(SPIKE_JOB)
            continue
        steps = (PLAN_STEPS if role == "plan" else work_steps(name) if role == "work" else
                 [HOSTED_BACKEND_GATE_STEP, FORK_REFUSAL_STEP, AGG_STEP] if role == "aggregate"
                 else GLEAM_STEPS)
        lines += ["  " + name + ":", *head, "    " + runner, *header, *steps]
    return "\n".join(lines) + "\n"


TOKEN_EXPRESSION = re.compile(
    r"github\s*\.\s*token|github\s*\.\s*\*|github\s*\[|\bsecrets\b|tojson\s*\(\s*(?:github|secrets)\b",
    re.IGNORECASE)
# Source conventions retained alongside the parsed policy.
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
    """Reject unreviewed lexical forms that can disappear on YAML construction.

    Not a parser and never an admission path: this only walks source node
    starts on one line. Parsed mappings, types and values enforce policy.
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


def equal(actual, wanted):
    """YAML typed equality: bool/int are not interchangeable."""
    if type(actual) is not type(wanted):
        return False
    if isinstance(wanted, dict):
        return actual.keys() == wanted.keys() and all(equal(actual[key], value) for key, value in wanted.items())
    if isinstance(wanted, (list, tuple)):
        return len(actual) == len(wanted) and all(equal(a, b) for a, b in zip(actual, wanted))
    return actual == wanted


def step_name(step):
    if not isinstance(step, dict):
        return "(non-mapping step)"
    for field in ("name", "uses", "run"):
        if isinstance(step.get(field), str):
            return field + ": " + step[field].splitlines()[0] if step[field] else field + ":"
    return "(unnamed step)"


def indexes(steps, wanted):
    return [i for i, step in enumerate(steps) if equal(step, wanted)]


def index(steps, wanted):
    found = indexes(steps, wanted)
    return found[0] if len(found) == 1 else None


def starts_at(steps, want, at):
    return at is not None and equal(steps[at:at + len(want)], want)


def action(step, name):
    return any(isinstance(key, str) and key.lower() == "uses" and isinstance(value, str)
               and value.split("@", 1)[0].lower() == name for key, value in step.items())


def yaml_source_lines(text):
    # Match the pinned YAML 1.2 reader's line marks: LF, CRLF and CR.
    # Python splitlines() also splits printable YAML characters like U+2028.
    return re.split(r"\r\n|\r|\n", text)


def lexical_errors(text, filename, wanted_text):
    # Keep the reviewed source conventions not represented by constructed YAML,
    # in particular quotes/escapes, explicit keys, document markers and raw
    # occurrences even in comments. These checks never admit a workflow.
    lines = yaml_source_lines(text)
    skip = scalar_or_comment_lines(lines)
    result = []
    for i, line in enumerate(lines):
        if re.search(r'\bvars\b|ELZOO_CI_LANE', line, re.IGNORECASE):
            result.append("vars and the repository variable ELZOO_CI_LANE are not allowed")
        if re.search(r'self[-_ ]?hosted', line, re.IGNORECASE):
            result.append("self-hosted runners are not allowed in this repository")
        if '\t' in line[:len(line) - len(line.lstrip())]:
            result.append("tab indentation is outside the reviewed source convention")
        if re.match(r'(?:---|\.\.\.)(?:\s|$)|%', line):
            result.append("one YAML document without directives is required")
        if i in skip:
            continue
        if problem := line_problem(line):
            result.append(problem)
        if quoted_key.match(line):
            result.append("quoted YAML keys are outside the reviewed source convention")
        if line.strip() and not re.match(r'\s*(?:-\s+)?[A-Za-z_$][^:#]*:(?:\s|$)|\s*-\s+\S', line):
            result.append("plain-scalar continuation lines are outside the reviewed source convention")
        if 'pull_request_target' in line:
            result.append("pull_request_target is not an approved trigger")
    if sum(len(TOKEN_EXPRESSION.findall(line)) for line in lines) != len(TOKEN_EXPRESSION.findall(wanted_text)):
        result.append("github.token and secrets are not allowed in this workflow outside the pinned decision and S3 "
                      "test server steps" if filename == "symbolic-check.yml" else
                      "the pinned Gleam setup step is missing or changed, or the token appears elsewhere")
    return list(dict.fromkeys(result))


def nested_policy(node, filename, errors):
    if isinstance(node, dict):
        for key, value in node.items():
            if key.lower() == "uses":
                if key != "uses":
                    errors.append("step keys must be spelled in lower case (uses:)")
                if key != "uses" or not isinstance(value, str) or not re.fullmatch(
                        r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*@[0-9a-f]{40}", value):
                    errors.append("actions must be pinned by a full commit SHA")
                if isinstance(value, str) and ".github/workflows/" in value:
                    errors.append("reusable workflow runners need explicit policy review")
            if key == "image" and not (isinstance(value, str) and
                                        re.fullmatch(r'[^\s@]+@sha256:[0-9a-f]{64}', value)):
                errors.append("container images must be pinned by @sha256 digest")
            if key == "container" and not isinstance(value, dict):
                errors.append("container must be a mapping with a digest-pinned image")
            if key == "labels":
                errors.append("a labels: list could select a runner and is not allowed")
            if key in {"shell", "continue-on-error"} or (key == "defaults" and filename == "symbolic-check.yml"):
                errors.append("shell: and continue-on-error: could disable a Gleam gate or check"
                              if filename == "symbolic-gleam.yml" else
                              "defaults:, shell: and continue-on-error: could disable the runner identity gate")
            nested_policy(value, filename, errors)
    elif isinstance(node, list):
        for value in node:
            nested_policy(value, filename, errors)


PERMISSIONS_ERROR = ("token permissions must be exactly the reviewed ones (contents: read; actions: read and "
                     "pull-requests: read on check-plan only; no write)")


def check_markers(name, role, raw, errors):
    def count(marker):
        return sum(marker in line for line in raw)
    if count("ELZOO SPIKE CHECK PASSED") != (1 if role == "spike" else 0):
        errors.append(f"the spike marker belongs only in the pinned spike job ({name})")
    if count(DOCS_ONLY_MARKER) != (1 if role == "plan" else 0):
        errors.append(f"the docs-only marker may be printed by the pinned Docs-only check step only ({name})")
    if count(FULL_MARKER) != (1 if role == "aggregate" else 0):
        errors.append(f"the full-check marker may be printed by the pinned aggregating step only ({name})")
    if any(count(marker) for marker in PART_MARKERS):
        errors.append(f"a part marker may be printed by mix check --part only, not by the workflow ({name})")
    if count("scripts/check-changed-piece-consumers.exs") != (1 if name == "check-root-b" else 0):
        errors.append(f"changed Piece own consumers run once in check-root-b ({name})")


def check_steps(name, role, actual, wanted, errors):
    if not isinstance(actual, list) or not all(isinstance(step, dict) for step in actual):
        errors.append(f"the job must keep one block-style steps: list ({name})")
        return
    if not starts_at(actual, wanted[:1], 0):
        errors.append(f"approved runner identity gate is missing or changed ({name})")
        if role in {"aggregate", "gleam"}:
            errors.append(f"the identity gate step must end at its pinned text, right before the refusal step ({name})")
    if role in {"aggregate", "gleam"} and not starts_at(actual, wanted[1:2], 1):
        errors.append(f"the pinned fork refusal must immediately follow the identity gate ({name})")
    # One exact comparison of each sequence slot (including every key/value),
    # with named policy diagnostics rather than line-shape matches.
    for at, step in enumerate(wanted):
        if not starts_at(actual, [step], at):
            errors.append(f'the pinned step "{step_name(step)}" is missing or changed ({name})')
    if len(actual) != len(wanted):
        errors.append(f"the reviewed step sequence or count changed ({name})")
    if role == "spike" and not equal(actual, wanted):
        errors.append(f"the pinned spike job is missing or changed ({name})")

    def conditions(steps):
        return [(step_name(step), step["if"]) for step in steps if "if" in step]

    if not equal(conditions(actual), conditions(wanted)):
        errors.append(f"step-level conditions are not the reviewed ones ({name})")
        errors.append(f"unreviewed if: key ({name})")
    if role == "gleam" and conditions(actual):
        errors.append(f"unreviewed if: key ({name})")

    checkouts = [i for i, step in enumerate(actual) if action(step, "actions/checkout")]
    want_checkout = next((step for step in wanted if action(step, "actions/checkout")), None)
    checkout = index(actual, want_checkout) if want_checkout is not None else None
    if role == "aggregate":
        if checkouts:
            errors.append(f"the aggregating job must not check out the repository ({name})")
        if len(actual) != len(wanted) or [step_name(s) for s in actual] != [step_name(s) for s in wanted]:
            errors.append(f"the aggregating job has exactly the identity, fork refusal and require steps ({name})")
    elif checkout is None or checkouts != [checkout]:
        errors.append(f"the pinned checkout step (persist-credentials: false) is missing or changed ({name})")

    runtime = next((step for step in wanted if step.get("name") == "Install runtime libraries"), None)
    runtime_at = index(actual, runtime) if runtime is not None else None
    if runtime is not None and (checkout is None or runtime_at != checkout + 1):
        errors.append(f"the pinned runtime step must immediately follow checkout ({name})")
    if role == "work":
        wanted_s3 = [s for s in wanted if s.get("name") in {"Restore the pinned S3 test server binary",
                                                           "Start the disposable S3 test server",
                                                           "Save the pinned S3 test server binary"}]
        if not starts_at(actual, wanted_s3, runtime_at + 1 if runtime_at is not None else None):
            errors.append(f"the pinned S3 test server steps are missing or changed ({name})")
        database = next(s for s in wanted if s.get("name") == "Prepare disposable PostgreSQL database")
        database_at = index(actual, database)
        if checkout is not None and database_at != checkout - 1:
            errors.append(f"the disposable database step must immediately precede checkout ({name})")
        if name == "check-root-b":
            check_at = next((i for i,s in enumerate(actual) if s.get("name") == "Run mix check"), None)
            own = next((i for i,s in enumerate(actual) if s.get("name") == "Run changed Piece own consumers"), None)
            if own is None or check_at is None or own <= check_at:
                errors.append(f"changed Piece consumers must run after the root check ({name})")
    if role == "plan":
        decision = next(step for step in wanted if step.get("id") == "skip")
        at = index(actual, decision)
        if at is None or at == 0 or actual[at - 1] != {"run": "python3 scripts/test-ci-skip.py"}:
            errors.append(f"the pinned decision step is missing or changed ({name})")
        roadmap = next(step for step in wanted if step.get("name") == "Check the roadmap views")
        roadmap_at = index(actual, roadmap)
        for step in wanted:
            if step.get("name") == "Check the task amendment" or step.get("run") == "python3 scripts/test-task-amendment.py":
                at = index(actual, step)
                if at is not None and (roadmap_at is None or at > roadmap_at):
                    errors.append(f'the pinned step "{step_name(step)}" must come before the roadmap check ({name})')
    if role == "gleam":
        beam = wanted[4]
        beam_at = index(actual, beam)
        beam_steps = [i for i, step in enumerate(actual) if action(step, "erlef/setup-beam")]
        if beam_at != 4 or beam_steps != [4]:
            errors.append("the pinned BEAM setup step (with: exactly otp-version: "
                          f"'{beam['with']['otp-version']}', the OTP version of the root jobs) is missing or changed")
        if not starts_at(actual, wanted[:5], 0):
            errors.append(f"the pinned BEAM setup step must immediately follow the runtime step, "
                          f"after only the identity, fork refusal, checkout and runtime steps ({name})")
        setup = wanted[7]
        setup_at = index(actual, setup)
        if setup_at is None or setup_at == 0 or not equal(actual[setup_at - 1], wanted[6]):
            errors.append("the pinned Gleam setup step is missing or changed, or the token appears elsewhere")
    else:
        saves = sum(action(step, "actions/cache") or action(step, "actions/cache/save") for step in actual)
        if saves != (2 if name == "check-root" else 0):
            errors.append(f"only the root job saves caches, with exactly two save steps ({name})")


def check_job(name, role, actual, wanted, head, raw, errors):
    if not isinstance(actual, dict):
        errors.append(f"job must be a mapping ({name})")
        return
    if any(not equal(actual.get(key), wanted.get(key)) or (key in actual) != (key in wanted) for key in ("if", "needs")):
        errors.append(f'{name}: expected job header {", ".join(line.strip() for line in head)}')
        if role == "gleam":
            errors.append(f'unreviewed if: key ({name})')
    if not equal(actual.get("runs-on"), wanted["runs-on"]):
        errors.append(f"every job must use runs-on: {wanted['runs-on']} ({name})")
    if "container" in actual:
        errors.append(f"a hosted job must not use a job container ({name})")
    fields = {"if", "needs", "runs-on", "steps"}
    if not equal({k:v for k,v in actual.items() if k not in fields},
                 {k:v for k,v in wanted.items() if k not in fields}):
        errors.append(f"the hosted job header lines below runs-on changed ({name})")
    if not equal(actual.get("permissions"), wanted.get("permissions")) or ("permissions" in actual) != ("permissions" in wanted):
        errors.append(PERMISSIONS_ERROR)
    if not actual or list(actual)[-1] != "steps":
        errors.append(f"a hosted job must end with its steps list ({name})")
    check_steps(name, role, actual.get("steps"), wanted["steps"], errors)
    if role != "gleam":
        check_markers(name, role, raw, errors)


def job_lines(lines, root):
    # Source spans are from the composer, not a guessed job header indentation.
    if not isinstance(root, MappingNode):
        return {}
    jobs = next((value for key, value in root.value if isinstance(key, ScalarNode) and key.value == "jobs"), None)
    if not isinstance(jobs, MappingNode):
        return {}
    starts = [(key.value, key.start_mark.line) for key, value in jobs.value if isinstance(key, ScalarNode)]
    return {name: lines[start:starts[i+1][1] if i+1 < len(starts) else len(lines)]
            for i, (name, start) in enumerate(starts)}


def check_gate_gap(name, root, lines, errors):
    # Preserve the narrow source convention for the two fork-refusing
    # jobs: between the exact gate scalar and the refusal, only whitespace
    # is admitted. Node marks locate the gap; comments in the script are
    # already compared as part of its exact run value.
    def child(node, key):
        if not isinstance(node, MappingNode):
            return None
        return next((value for k, value in node.value
                     if isinstance(k, ScalarNode) and k.value == key), None)

    steps = child(child(child(root, "jobs"), name), "steps")
    if isinstance(steps, SequenceNode) and len(steps.value) >= 2:
        run = child(steps.value[0], "run")
        if isinstance(run, ScalarNode) and run.style in {"|", ">"}:
            gap = lines[run.end_mark.line:steps.value[1].start_mark.line]
            if any(line.strip() for line in gap):
                errors.append(f"the identity gate step must end at its pinned text, right before the refusal step ({name})")


def check_workflow(filename, actual, wanted, text, root):
    errors = []
    if not isinstance(actual, dict):
        return ["workflow must be a mapping"]
    if actual.keys() != wanted.keys():
        errors.append("workflow top-level keys are not the reviewed ones")
    if not equal(actual.get("name"), wanted["name"]):
        errors.append("workflow name is not the reviewed one")
    if not equal(actual.get("on"), wanted["on"]):
        errors.append("triggers must be exactly push to main, pull_request and workflow_dispatch")
        errors.append("workflow_dispatch inputs (the tier input) are not allowed except the reviewed comparison range")
    if not equal(actual.get("permissions"), wanted["permissions"]):
        errors.append(PERMISSIONS_ERROR)
    if not equal(actual.get("concurrency"), wanted["concurrency"]):
        errors.append("workflow concurrency is not the reviewed one")
    if not actual or list(actual)[-1] != "jobs":
        errors.append("jobs: must be the last top-level key")
    jobs = actual.get("jobs")
    names = list(wanted["jobs"])
    if not isinstance(jobs, dict) or list(jobs) != names:
        errors.append(f"exactly one {names[0]} job is required" if len(names) == 1 else
                      f"exactly the jobs {', '.join(names)} are required, in this order")
    if not isinstance(jobs, dict):
        errors.append("jobs must be block-style mappings")
        return errors
    nested_policy(actual, filename, errors)
    lines = yaml_source_lines(text)
    raw = job_lines(lines, root)
    for name, head, runner, header, role in expected[filename]:
        if name in jobs:
            check_job(name, role, jobs[name], wanted["jobs"][name], head, raw.get(name, []), errors)
            if role in {"gleam", "aggregate"}:
                check_gate_gap(name, root, lines, errors)
    return errors


def read_workflow(file):
    if not stat.S_ISREG(file.lstat().st_mode):
        raise UnsupportedWorkflow("workflow must be a regular file")
    with file.open("rb") as stream:
        data = stream.read(MAX_WORKFLOW_BYTES + 1)
    if len(data) > MAX_WORKFLOW_BYTES:
        raise UnsupportedWorkflow("workflow exceeds byte limit")
    return data.decode("utf-8")


def main():
    directory = pathlib.Path(".github/workflows")
    try:
        if not all(stat.S_ISDIR(path.lstat().st_mode) for path in (directory.parent, directory)):
            raise UnsupportedWorkflow("workflow directory must be a real directory")
        files = {file.name: file for file in directory.iterdir()}
    except (OSError, UnsupportedWorkflow) as error:
        sys.exit(f"Missing or invalid required workflow directory: {error}")
    errors = [f"Missing required workflow: {name}" for name in sorted(expected.keys() - files.keys())]
    for filename in sorted(files.keys() - expected.keys()):
        errors.append(f"{filename}: new workflows require an explicit runner-role policy")
    # Parse the fixed policy fragments, then each candidate exactly once.
    trusted = {name: trusted_source(name) for name in expected}
    policies = {name: parser.load(source) for name, source in trusted.items()}
    for filename, source in trusted.items():
        wanted = policies[filename]
        if filename not in files:
            continue
        try:
            text = read_workflow(files[filename])
            errors.extend(f"{filename}: {message}" for message in lexical_errors(text, filename, source))
            actual = parser.load(text)
            errors.extend(f"{filename}: {message}" for message in
                          check_workflow(filename, actual, wanted, text, parser.composer.root))
        except Exception as error:
            errors.append(f"{filename}: workflow YAML refused: {error}")
            # The upstream parser may not be reusable after a failed parse.
            break
    if errors:
        print("\n".join(dict.fromkeys(errors)), file=sys.stderr)
        return 1
    print("All workflow jobs are the reviewed GitHub-hosted jobs; no self-hosted runner, label list, tier input or lane variable")
    return 0


if __name__ == "__main__":
    sys.exit(main())
