#!/usr/bin/env python3
"""Serial coordinator queue: full, exact-head CI before a merge (own gh login).

Run from this repository. This is not branch protection or an independent review.
No branch deletion, issue closure, or acceptance posting is performed. The one issue write is ELZ-544's: after it merges
a pull request that amended its own task text, the queue sets the body of that task's issue to the merged task file.

ELZ-542: the aggregate part runs as a matrix of shard jobs `check-aggregate (I/K)`. The queue counts the shards and
computes each shard's digest itself, with its own copy of scripts/aggregate-shards.py (next to this file, never the
pull request's) over the head's catalogue and constants, and copies every shard budget warning line into its output.

ELZ-059: the full pull_request run of the exact head is the merge evidence; the queue adopts it (it never
cancels it) and dispatches a run only when GitHub started none within a bounded wait. The queue refuses to
merge while the latest completed push run of main is red and not classified on issue #98 (except a text-only
change, ELZ-554 below), and it requires the
Gleam pull_request run only when the pull request changes a Gleam path.

ELZ-071: a documentation-only pull request is accepted on the short `Docs-only check` of its run (marker
ELZOO DOCS-ONLY CHECK PASSED instead of ELZOO CHECK PASSED) only when this queue's own copy of
scripts/ci-change-class.py, next to this file and never the pull request's, classifies the change
(`git diff main...<head SHA>` on the fetched objects) as documentation only (ELZ-277: documentation paths, or a strictly
planned-only publication whose catalogue and ledger blobs it reads from the local repository). Otherwise the queue
dispatches a full run.

ELZ-554: a text-only change (AGENTS.md section 7: files under tasks/ and the three plan files, by the queue's own
classifier, `text_only_output`) is accepted on the short check without the verified-main rule, and the freeze does
not hold it: the queue classifies the exact head SHA that it fetched and validated before each freeze read, and a
text-only change skips the read. Every other pull request keeps both rules.

Small gate: a Piece-only pull request is accepted on the small gate of its pull_request run (job check-piece,
`mix check --piece`, marker ELZOO PIECE CHECK PASSED ...) only when the queue's own copy of scripts/ci-change-class.py
classifies the change as Piece-only, the run is on the exact head and on a hosted runner, and the run has the piece
marker and no other marker. Otherwise the queue dispatches a full run. The small gate is a selected check: the full
check of the merged content is the push run on main after the merge. The queue requires that main is not frozen, but
it does not wait for the push run of the current main (see `piece_only_change`).

ELZ-544: a task pull request may amend its own task text (AGENTS.md section 4). Before it takes any pull request the
queue runs its own copy of `scripts/check-roadmap.py --live` and refuses to start on a failure, naming each stale row.
For each pull request it runs its own copy of `scripts/check-task-amendment.py` (next to this file, never the pull
request's) over the merge base and the exact head, before it starts or reuses evidence, and again right before the
merge. A fault refuses the pull request. An amendment needs an `Amended:` line in the pull request body, review records
that reach the exact head (`judge_reviews`), and, when it removes or changes an acceptance or negative-control line, a
cited comment on the task's issue by this login; a new row of the one-PR path needs its open issue with the new file as
its body. After the merge it sets the issue body to the merged task file (a one-PR issue is only verified), reads it
back and compares its SHA-256 with the merged row's `issue_body_sha256`; a failure stops the run before the next pull
request.
ELZ-580: a validated new row is a one-PR publication, not a change of previously published task text. It needs
ordinary review, a matching live issue and the coordinator's fresh-publication attestation, checked before evidence
and again before the merge. Its issue creator, unedited attestation, chronology, literal current labels and complete
issue event history are checked. Only a previously published text change needs the Amended item and marked review;
the queue never sets a new row's issue body. The coordinator decides historical freshness before the API claim;
the API checks establish the attestation by PR creation, not when the branch was claimed.
ELZ-552: every task pull request needs a covering review record before evidence and again before merging. Ordinary
records can span exempt merges of canonical main. Before merging the queue checks the automated reviewer status and
every review thread. The queue binds only merges it makes; without ELZ-495's enforce_admins and restrictions to the
queue login, a hand merge bypasses all queue checks. With those settings, only the queue's identity can merge.
"""
import argparse
from datetime import datetime
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import unicodedata
from urllib.parse import urlencode

REPO = "balungpisah/elzoo"
WORKFLOW = "symbolic-check.yml"
PR_RUN_WAIT = 300  # seconds to wait for GitHub to start the pull_request run of the exact head
MAIN_RUN_WAIT = 600  # seconds to wait for the push run of the current main before a docs-only merge (not text-only)
FREEZE_ISSUE = 98  # classifications of a red run of main are comments on this issue
CLASSIFICATION = re.compile(r"CI main status: freeze classification run=([0-9]+) class=(infrastructure|defect|conflict)")
# ELZ-059: the Gleam gate applies only to a pull request that changes one of these paths. The guard cannot be
# split by content, so the whole of both guard files counts.
GLEAM_PREFIX = "spikes/gleam_ui/"
GLEAM_PATHS = {".github/workflows/symbolic-gleam.yml", "scripts/check-ci-runners.py", "scripts/test-ci-runners.py"}
GLEAM_WORKFLOW = "symbolic-gleam.yml"
# ELZ-069: one lane, GitHub-hosted. The only backend job is check-hosted, the only Gleam job is gleam-hosted.
HOSTED_JOB = "check-hosted"
GLEAM_HOSTED_JOB = "gleam-hosted"
# ELZ-073: one run of the backend workflow has five jobs, and the run is one evidence unit. `check-plan` runs the
# guards, the classification and the push-skip decision; the three work jobs run the three parts of `mix check`
# when the plan says so; `check-hosted` aggregates them (the name that branch protection requires). The small gate
# adds a sixth job, check-piece (below).
PLAN_JOB = "check-plan"
WORK_PARTS = (("check-root", "root", "ELZOO ROOT SUITE PASSED"),
              ("check-consumers-db", "consumers-db", "ELZOO CONSUMERS DB PASSED"),
              ("check-consumers", "consumers", "ELZOO CONSUMERS PASSED"))
# ELZ-542: the split unit's fixed work jobs. The aggregate part is a matrix of shard jobs (below).
SPLIT_WORK_PARTS = (("check-root", "root-a", "ELZOO ROOT A SUITE PASSED"),
                    ("check-root-b", "root-b", "ELZOO ROOT B SUITE PASSED"),
                    ("check-consumers-db", "consumers-db", "ELZOO CONSUMERS DB PASSED"),
                    ("check-consumers", "consumers", "ELZOO CONSUMERS PASSED"))
# ELZ-542: the aggregate part runs as K matrix jobs named `check-aggregate (I/K)`. Each prints exactly one marker,
# `ELZOO AGGREGATE SHARD PASSED I/K ids=<digest>`, and the plan job prints `ELZOO AGGREGATE PLAN: shards=<K>`. The
# queue computes K and every shard's digest itself, with its own copy of scripts/aggregate-shards.py (next to this
# file, from main) over the head's registry/catalogue.json and test/support/aggregate_shards.json. When the work jobs
# are skipped, GitHub reports the matrix job once, unexpanded, under AGGREGATE_SKIPPED_NAME (recorded from real runs).
AGGREGATE_JOB = "check-aggregate"
AGGREGATE_SHARD_NAME = re.compile(r"check-aggregate \(([1-9][0-9]*)/([1-9][0-9]*)\)")
AGGREGATE_SKIPPED_NAME = "check-aggregate (${{ matrix.shard }}/${{ needs.check-plan.outputs.aggregate_count }})"
AGGREGATE_SHARD_MARKER = "ELZOO AGGREGATE SHARD PASSED"
AGGREGATE_PLAN_LINE = "ELZOO AGGREGATE PLAN: shards="
AGGREGATE_BUDGET_LINE = "ELZOO AGGREGATE SHARD OVER BUDGET"
ROOT_JOB = "check-root"
ROOT_SHARD_NAME = re.compile(r"check-root \(([1-9][0-9]*)/([1-9][0-9]*)\)")
ROOT_SKIPPED_NAME = "check-root (${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }})"
ROOT_SHARD_MARKER = "ELZOO ROOT A SHARD PASSED"
ROOT_PLAN_LINE = "ELZOO ROOT A PLAN: shards="
ROOT_BUDGET_LINE = "ELZOO ROOT A SHARD OVER BUDGET"
AGGREGATE_MATRIX = (AGGREGATE_JOB, AGGREGATE_SHARD_NAME, AGGREGATE_SKIPPED_NAME, AGGREGATE_PLAN_LINE,
                    AGGREGATE_SHARD_MARKER, "ids", AGGREGATE_BUDGET_LINE)
ROOT_MATRIX = (ROOT_JOB, ROOT_SHARD_NAME, ROOT_SKIPPED_NAME, ROOT_PLAN_LINE, ROOT_SHARD_MARKER, "dirs", ROOT_BUDGET_LINE)
EVIDENCE_JOBS = (PLAN_JOB,) + tuple(job for job, _part, _marker in WORK_PARTS) + (HOSTED_JOB,)
# Small gate: the sixth job of the unit. It runs only in the piece shape and is skipped in the full and docs-only shapes.
PIECE_JOB = "check-piece"
PIECE_STEP = "Run the small gate"
SPLIT_EVIDENCE_JOBS = (PLAN_JOB,) + tuple(job for job, _part, _marker in SPLIT_WORK_PARTS) + (HOSTED_JOB,)
# The marker of the single aggregate consumer before ELZ-542 is retired: no job of an accepted run may print it.
RETIRED_PART_MARKERS = {"ELZOO AGGREGATE CONSUMER PASSED"}
AGGREGATE_CONSTANTS = "test/support/aggregate_shards.json"
PART_MARKERS = ({marker for _job, _part, marker in WORK_PARTS + SPLIT_WORK_PARTS} | {AGGREGATE_SHARD_MARKER, ROOT_SHARD_MARKER}
                | RETIRED_PART_MARKERS)


def marker_pattern(marker):
    """The log-line pattern of a part marker: the exact line, or for the aggregate shard marker its prefix and the
    rest of the line (it carries the shard, the count and the digest)."""
    return re.escape(marker) + (r"(?: .*)?" if marker in (AGGREGATE_SHARD_MARKER, ROOT_SHARD_MARKER) else "")
FULL_MARKER = "ELZOO CHECK PASSED"
DOCS_MARKER = "ELZOO DOCS-ONLY CHECK PASSED"
# Elzoo.CheckSelection.success_marker(%{mode: :piece}); scripts/test-merge-queue.py compares the two.
PIECE_MARKER = "ELZOO PIECE CHECK PASSED (all ordinary roots; selected, not full; see LIMIT)"
SPIKE_JOB = "check-spike"
SPIKE_MARKER = "ELZOO SPIKE CHECK PASSED"
AFFECTED_MARKER = "ELZOO AFFECTED CHECK PASSED"
LOG_STAMP = r"(?m)^(?:\d{4}-\d\d-\d\dT[0-9:.]+Z )?"
HOSTED_GROUP = "GitHub Actions"
HOSTED_LABELS = ["ubuntu-24.04"]
HOSTED_RUNNER = re.compile(r"GitHub Actions [0-9]+")
HOSTED_GATE_STEP = "Verify the GitHub-hosted runner"
SHA = re.compile(r"[0-9a-f]{40}")
BASE_CHANGES = ("base_ref_changed", "automatic_base_change_succeeded", "automatic_base_change_failed")
PR_FIELDS = ("number,state,isDraft,isCrossRepository,baseRefName,headRefName,"
             "headRefOid,headRepository,mergeable,mergeCommit,body,createdAt")
# ELZ-544: the pull request body line that names an amendment of the task text, and the review record of it.
# Pre-review pass 2 (coordinator's decision): the Amended: line has a strict ASCII form, `Amended: <item>` at the start
# of a line, read over every line break that str.splitlines knows; anything else is not an Amended: line.
AMENDED_LINE = re.compile(r"Amended: (.+)")
# The review record (AGENTS.md section 6), matched on `normal_text` of a comment.
# The five lines of a record, each exactly once (AGENTS.md section 6).
RECORD_LABELS = ("Reviewer", "Reviewed", "Findings", "Tests", "Verdict")
RECORD_LINE = re.compile(r"^[ \t]*(Reviewer|Reviewed|Findings|Tests|Verdict):(.*)$")
VERDICTS = ("no blocker open", "blockers open")
FULL_RECORD = re.compile(r"([0-9a-f]{40})( \(code and amended task text\))?")
PASS_RECORD = re.compile(r"(second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth) pass ([0-9a-f]{40})\.\.([0-9a-f]{40})"
                         r"( \(code and amended task text\))?")
# Pre-review note 1: a review record counts only from a person with write access to the repository.
REVIEW_ASSOCIATIONS = {"OWNER", "MEMBER", "COLLABORATOR"}
# Pre-review note 14: the same pattern as scripts/check-task-amendment.py.
TASK_BRANCH = re.compile(r"task/ELZ-(?:[0-9]{3}|[1-9][0-9]{3,})")
COMMENT_URL = re.compile(r"https://github\.com/" + re.escape(REPO) + r"/issues/([0-9]+)#issuecomment-([0-9]+)")
PLAN = "docs/plans/release-plan.json"


class QueueError(Exception):
    """A refusal or unavailable evidence; never a reason to merge anyway."""


class RangeMismatch(QueueError):
    """The run did not test the queue's exact base and head."""


class StopRun(QueueError):
    """ELZ-544: the queue merged a pull request but could not set its task's issue body; no further pull request."""


def load_script(filename, name):
    """This queue's own copy of a script next to this file, never the file of the pull request (the queue does not
    read any file from the pull request head). None when it is missing or broken."""
    try:
        path = Path(__file__).resolve().with_name(filename)
        spec = importlib.util.spec_from_file_location(name, path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    except Exception:  # noqa: BLE001 - any failure to load means the fallback of the caller
        return None


def load_classifier():
    """The documentation-only allowlist. A missing or broken file means that no change is documentation only, so
    every pull request needs the full run."""
    return load_script("ci-change-class.py", "ci_change_class")


CLASSIFIER = load_classifier()
# ELZ-544: a missing or broken amendment check refuses every pull request (it is never skipped).
AMENDMENT = load_script("check-task-amendment.py", "check_task_amendment")
ROADMAP = Path(__file__).resolve().with_name("check-roadmap.py")


def normal_text(text):
    """Pre-review B3: a pull request body or comment read at one boundary. Every line terminator that str.splitlines
    knows becomes one newline; NFKC folds compatibility forms (a fullwidth or styled letter); format characters
    (category Cf, such as a zero-width space) are dropped."""
    text = unicodedata.normalize("NFKC", text if isinstance(text, str) else "")
    text = "".join(char for char in text if unicodedata.category(char) != "Cf")
    return "\n".join(text.splitlines())


def parse_record(comment, ordinary=False):
    """A review record of one comment, or None when the comment is not one: a comment by an owner, member or
    collaborator with a line beginning `Reviewer:`, `Reviewed:` or `Verdict:` anywhere is a record. Raises QueueError,
    naming the comment, when it does not parse completely: the five lines once each, a non-empty Reviewer, a Reviewed
    line in a full or pass form with full SHAs, one of the two verdicts exactly."""
    if not isinstance(comment, dict) or comment.get("author_association") not in REVIEW_ASSOCIATIONS:
        return None
    lines = normal_text(comment.get("body")).split("\n")
    # Pre-review pass 4, coordinator's decision: any line beginning `Reviewer:`, `Reviewed:` or `Verdict:` makes the
    # comment a record, which must then parse completely.
    if not any(re.match(r"[ \t]*(Reviewer|Reviewed|Verdict):", line) for line in lines):
        return None
    where = comment.get("html_url") or f"comment {comment.get('id')}"
    fields = {}
    for line in lines:
        match = RECORD_LINE.match(line)
        if match:
            fields.setdefault(match.group(1), []).append(match.group(2).strip())
    login = (comment.get("user") or {}).get("login")
    reviewed = (fields.get("Reviewed") or [""])[0]
    full, second = FULL_RECORD.fullmatch(reviewed), PASS_RECORD.fullmatch(reviewed)
    require(isinstance(login, str) and login and all(len(fields.get(label, [])) == 1 for label in RECORD_LABELS)
            and all(fields[label][0] for label in ("Reviewer", "Findings", "Tests")) and (full or second)
            and fields["Verdict"][0] in VERDICTS,
            f"{'no review record covers the head' if ordinary else 'amended task text without a review of it'}: "
            f"a review record does not parse: {where}")
    record = (dict(start=None, end=full.group(1), mark=bool(full.group(2))) if full else
              dict(start=second.group(2), end=second.group(3), mark=bool(second.group(4))))
    record.update(identity=(login, fields["Reviewer"][0]), good=fields["Verdict"][0] == "no blocker open", where=where)
    return record


def judge_reviews(comments, head, changed, made_from, ordinary=False):
    """Pre-review pass 3, rule A: (accepted, reason) for the review records of a task pull request, from its
    comments in posting order. `changed(start, end)` says whether the task file differs between two commits (start None:
    the merge base of `end` with main); `made_from(sha)` is the eligible previous head, or None. For an ordinary
    task it follows exempt first-parent main merges, including across chain gaps; for amendments it follows only
    queue-made updates for head coverage.

    1. A record is a comment by an owner, member or collaborator with a line beginning `Reviewer:`, `Reviewed:` or
       `Verdict:`; one that does not parse completely refuses (`parse_record`).
    2. A reviewer identity is the author login together with the Reviewer line.
    3. Each identity's records form a chain in time order: a full record, then passes `<n> pass A..B` where A is the
       end of that identity's previous record (for amendments, still the previous record's end after a queue merge;
       for ordinary tasks, also an exempt merge reached from that end). A later full record starts a new chain, and the
       identity's earlier
       records no longer count. A pass that does not continue the chain breaks it until the next full record.
       Records with the verdict `blockers open` are part of the chain.
    4. An identity covers the head when its chain is unbroken, its newest record says `no blocker open`, and that
       record ends at the head or at an eligible earlier head reached by `made_from`.
    5. The merge needs at least one identity that covers the head, and no identity whose newest record says
       `blockers open`. An identity whose newest record says `no blocker open` on an older head neither helps nor
       blocks.
    6. A record whose range changes the task file (a full record: from the merge base to its SHA) covers the
       amendment only with the mark `(code and amended task text)`. A covering identity needs the mark on every such
       record of its chain, and an unmarked pass over a range that changes the task file, in any identity's current
       chain, broken or not, refuses the merge."""
    def covers(earlier, later):
        seen = set()
        while later is not None and later not in seen:
            if later == earlier:
                return True
            seen.add(later)
            later = made_from(later)
        return False

    chains, broken = {}, set()
    for comment in comments:
        record = parse_record(comment, ordinary)
        if record is None:
            continue
        identity = record["identity"]
        if record["start"] is None:
            chains[identity] = [record]
            broken.discard(identity)
        elif identity in chains and identity not in broken and (
                chains[identity][-1]["end"] == record["start"] or
                (ordinary and covers(chains[identity][-1]["end"], record["start"]))):
            chains[identity].append(record)
        else:
            chains.setdefault(identity, []).append(record)
            broken.add(identity)
    blocking = [identity for identity, chain in chains.items() if not chain[-1]["good"]]
    if blocking:
        return False, ("the newest record of " + ", ".join(f"{login} ({line})" for login, line in blocking) +
                       " reads blockers open")
    for identity, chain in chains.items():
        # Point 6 holds for every identity's current chain, broken or not (pre-review pass 4).
        for record in chain:
            if record["start"] is not None and not record["mark"] and changed(record["start"], record["end"]):
                return False, f"an unmarked pass changes the task file: {record['where']}"
    for identity, chain in chains.items():
        if identity in broken or not covers(chain[-1]["end"], head):
            continue
        if all(record["mark"] or not changed(record["start"], record["end"]) for record in chain):
            return True, f"covered by {identity[0]} ({identity[1]})"
    return False, ("no reviewer's unbroken chain of records reaches the head" +
                   ("" if ordinary else " with the amended text marked"))


def amended_items(body):
    """The items of the `Amended: <item>` lines of a body, each line in the strict ASCII form at the start of a line.
    An item that reads `none` (NFKC, without format characters, in any case, with a final dot) is no item."""
    items = []
    for line in (body if isinstance(body, str) else "").splitlines():
        match = AMENDED_LINE.fullmatch(line)
        if match:
            value = normal_text(match.group(1)).strip()
            if value and value.rstrip(".").strip().casefold() != "none":
                items.append(match.group(1).strip())
    return items


def load_shards():
    """ELZ-542: this queue's own copy of the aggregate partition (scripts/aggregate-shards.py next to this file, never
    the pull request's). A missing or broken file means that no sharded run is evidence."""
    try:
        path = Path(__file__).resolve().with_name("aggregate-shards.py")
        spec = importlib.util.spec_from_file_location("aggregate_shards", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    except Exception:  # noqa: BLE001 - any failure to load the partition means "no sharded evidence"
        return None


SHARDS = load_shards()


def hosted_runner(job):
    """True for a job that a GitHub-hosted runner of the one approved label ran."""
    name = job.get("runner_name")
    return (job.get("runner_group_name") == HOSTED_GROUP and job.get("labels") == HOSTED_LABELS and
            isinstance(name, str) and HOSTED_RUNNER.fullmatch(name) is not None)


def one_executed_job(jobs, known, executable, message):
    """The one job of a run that did not skip. Every job must be known, once, and the executed one allowed."""
    names = [job.get("name") for job in jobs]
    require(len(set(names)) == len(names) and all(name in known for name in names), message)
    executed = [job for job in jobs if job.get("conclusion") != "skipped"]
    require(len(executed) == 1 and executed[0].get("name") in executable, message)
    return executed[0]


def command(argv, allowed=(0,)):
    try:
        result = subprocess.run(argv, capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise QueueError(f"{argv[0]} failed: {error}") from error
    if result.returncode not in allowed:
        raise QueueError(f"{' '.join(argv)} exited {result.returncode}: "
                         f"{result.stderr.strip() or result.stdout.strip()}")
    return result


# ELZ-058 item 4: read-only gh and git calls are retried on transport errors and gateway errors, with a
# bounded backoff, before the queue stops. Writes (dispatch, update-branch, merge) are never retried
# here: a repeated dispatch would create a second run.
TRANSIENT = re.compile(
    r"TLS handshake timeout|connection reset|connection refused|i/o timeout|timeout awaiting|"
    r"Client\.Timeout|context deadline exceeded|timed out after \d+ seconds|operation timed out|unexpected EOF|\bEOF\b|server closed|temporary failure|"
    r"HTTP 50[0234]\b|\b50[0234] (?:Bad Gateway|Service Unavailable|Gateway Time-?out|Internal Server Error)",
    re.IGNORECASE)
RETRY_WAITS = (10, 20, 40, 50)  # five attempts over two minutes of waiting


# `gh api` switches to POST by itself when a field or an input file is given, so every spelling of a method, a
# field or an input counts as a write, including the attached forms (-XPOST, --method=POST, -fname=value).
WRITE_FLAG = re.compile(r"^(?:-X|--method|-f|-F|--field|--raw-field|--input)")


REVIEW_THREADS_QUERY = """query($owner:String!, $name:String!, $number:Int!, $endCursor:String) {
          repository(owner:$owner,name:$name) { pullRequest(number:$number) {
            reviewThreads(first:100,after:$endCursor) {
              nodes { isResolved comments(first:1) { nodes { url } } }
              pageInfo { hasNextPage endCursor }
            }
          } }
        }"""


def is_read_only(argv):
    if argv[:2] == ["gh", "api"]:
        if argv[:7] == ["gh", "api", "graphql", "--paginate", "--slurp", "-f",
                         "query=" + REVIEW_THREADS_QUERY] and len(argv) == 13:
            return (argv[7:9] == ["-f", "owner=" + REPO.split("/")[0]] and
                    argv[9:11] == ["-f", "name=" + REPO.split("/")[1]] and
                    argv[11] == "-F" and re.fullmatch(r"number=[0-9]+", argv[12]) is not None)
        return not any(WRITE_FLAG.match(arg) for arg in argv[2:])
    return argv[:3] == ["gh", "pr", "view"] or argv[:2] == ["git", "fetch"]


def error_detail(error):
    """The tool's own message: what follows `exited N:` in a command failure, so that the arguments of the
    command are never matched against the transient patterns."""
    text = str(error)
    return text.split(" exited ", 1)[1] if " exited " in text else text


def retrying(run, sleep, emit, clock=None, deadline=None):
    """Wrap a command runner so that read-only calls survive a short network or gateway failure.
    The wait never runs past the PR deadline: past it, the original error is raised."""
    def wrapped(argv, allowed=(0,)):
        for attempt in range(len(RETRY_WAITS) + 1):
            try:
                return run(argv, allowed)
            except QueueError as error:
                if (attempt == len(RETRY_WAITS) or not is_read_only(argv)
                        or not TRANSIENT.search(error_detail(error))):
                    raise
                wait = RETRY_WAITS[attempt]
                if clock and deadline and clock() + wait >= deadline():
                    raise
                emit(f"Transient failure of {' '.join(argv[:3])} (attempt {attempt + 1} of "
                     f"{len(RETRY_WAITS) + 1}): {str(error)[:200]}; retrying in {wait} s", flush=True)
                sleep(wait)
    return wrapped


def require(condition, reason):
    if not condition:
        raise QueueError(reason)


def parse_time(value, what):
    """A GitHub UTC timestamp as a datetime; anything else refuses."""
    try:
        return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except (TypeError, ValueError) as error:
        raise QueueError(f"Invalid {what}: {value!r}") from error


def valid_sha(value):
    return isinstance(value, str) and SHA.fullmatch(value) is not None


class Queue:
    def __init__(self, run=command, sleep=time.sleep, clock=time.monotonic,
                 timeout=10800, poll=15, emit=print, pr_run_wait=PR_RUN_WAIT, main_run_wait=MAIN_RUN_WAIT,
                 git=None):
        self.pr_run_wait = pr_run_wait
        # ELZ-544: Git as bytes for the amendment check and the merged task file (no newline translation).
        self.git = git or (AMENDMENT.subprocess_git if AMENDMENT is not None else None)
        self.started = False
        self.plan_path = ROADMAP.parent.parent / PLAN   # the plan that this queue's check-roadmap.py reads
        self.updates = {}      # positively identified queue-made head -> (starting head, merged main); never async
        self.main_run_wait = main_run_wait
        self.sleep, self.clock = sleep, clock
        self.timeout, self.poll, self.emit = timeout, poll, emit
        self.raw_run = run
        self.run = retrying(run, sleep, emit, clock, lambda: self.deadline)
        self.deadline = 0

    def text(self, *argv):
        return self.run(list(argv)).stdout.strip()

    def data(self, *argv):
        try:
            return json.loads(self.text(*argv))
        except (ValueError, TypeError) as error:
            raise QueueError(f"Invalid JSON from {' '.join(argv)}") from error

    def api(self, path):
        return self.data("gh", "api", f"repos/{REPO}/{path}")

    def pause(self, reason, deadline=None, expired_ok=False):
        remaining = min(self.deadline, deadline or self.deadline) - self.clock()
        if remaining <= 0 and expired_ok:
            return False
        require(remaining > 0, f"Timed out: {reason}")
        self.emit(f"Waiting: {reason}", flush=True)
        self.sleep(min(self.poll, remaining))
        return True

    def pr(self, number, ready=True, wait=True):
        end = self.clock() + 60
        while True:
            pr = self.data("gh", "pr", "view", str(number), "-R", REPO,
                           "--json", PR_FIELDS)
            require(isinstance(pr, dict) and type(pr.get("number")) is int and pr["number"] == number,
                    "PR identity mismatch")
            require(pr.get("state") == "OPEN", "PR is not open")
            require(pr.get("isDraft") is False, "Draft PR refused")
            require(pr.get("isCrossRepository") is False and
                    (pr.get("headRepository") or {}).get("nameWithOwner") == REPO,
                    "Fork or unknown head repository refused")
            require(pr.get("baseRefName") == "main", "PR must target main")
            require(TASK_BRANCH.fullmatch(pr.get("headRefName", "")),
                    "PR must use exact task/ELZ-### branch")
            require(valid_sha(pr.get("headRefOid")), "Missing or invalid PR head SHA")
            require(isinstance(pr.get("body"), str), "Missing or invalid PR body")
            parse_time(pr.get("createdAt"), "PR creation time")
            if not ready or pr.get("mergeable") == "MERGEABLE":
                return pr
            require(wait and pr.get("mergeable") == "UNKNOWN", "PR is not mergeable")
            self.pause("GitHub calculating mergeability", end)

    def fetch(self, pr):
        # Fetch only the two relevant refs, without touching the working tree.
        branch = pr["headRefName"]
        self.text("git", "fetch", "origin",
                  "refs/heads/main:refs/remotes/origin/main",
                  f"refs/heads/{branch}:refs/remotes/origin/{branch}")
        # origin may be misconfigured: only the canonical repository owns the base.
        main = self.api("git/ref/heads/main")["object"]["sha"]
        head = self.text("git", "rev-parse", f"refs/remotes/origin/{branch}")
        require(valid_sha(main) and head == pr["headRefOid"],
                "Fetched refs disagree with PR metadata; retry queue after inspecting head")
        self.fetched_main = main
        result = self.run(["git", "merge-base", "--is-ancestor", main, head], allowed=(0, 1))
        return result.returncode == 0

    def runs(self, branch):
        query = urlencode({"event": "workflow_dispatch", "branch": branch, "per_page": 100})
        pages = self.data("gh", "api", "--paginate", "--slurp",
                          f"repos/{REPO}/actions/workflows/{WORKFLOW}/runs?{query}")
        require(isinstance(pages, list), "Invalid run pages")
        return [run for page in pages for run in page["workflow_runs"]]

    def run_matches(self, run, pr, workflow_id):
        """The evidence run is the same-repository pull_request run of the exact head, or the dispatch run
        that the queue starts as a fallback."""
        return self.matches(run, pr, workflow_id) or self.pr_run_matches(run, pr, workflow_id)

    @staticmethod
    def matches(run, pr, workflow_id):
        return (run.get("event") == "workflow_dispatch" and
                run.get("head_branch") == pr["headRefName"] and
                run.get("head_sha") == pr["headRefOid"] and
                run.get("workflow_id") == workflow_id and
                run.get("path") == f".github/workflows/{WORKFLOW}")

    @staticmethod
    def pr_run_matches(run, pr, workflow_id):
        return (run.get("event") == "pull_request" and
                run.get("head_branch") == pr["headRefName"] and
                run.get("head_sha") == pr["headRefOid"] and
                run.get("workflow_id") == workflow_id and
                run.get("path") == f".github/workflows/{WORKFLOW}" and
                isinstance(run.get("head_repository"), dict) and
                run["head_repository"].get("full_name") == REPO and
                Queue.names_pr_on_main(run, pr))

    @staticmethod
    def names_pr_on_main(run, pr):
        """The run belongs to this pull request and GitHub tested it against main (not another base)."""
        listed = run.get("pull_requests")
        return isinstance(listed, list) and any(
            isinstance(item, dict) and item.get("number") == pr["number"] and
            isinstance(item.get("base"), dict) and item["base"].get("ref") == "main" and
            isinstance(item["base"].get("repo"), dict) and
            item["base"]["repo"].get("url") == f"https://api.github.com/repos/{REPO}"
            for item in listed)

    def sole_pull_request_of_head(self, pr):
        """True when this pull request is the only pull request (open, closed or merged) from the head branch.
        GitHub lists on a run the pull requests that are open for its head now, not the one that triggered it,
        so a run of a sibling pull request with another base could be taken for this one."""
        query = urlencode({"head": f"{REPO.split('/')[0]}:{pr['headRefName']}", "state": "all", "per_page": 100})
        pages = self.data("gh", "api", "--paginate", "--slurp", f"repos/{REPO}/pulls?{query}")
        require(isinstance(pages, list) and all(isinstance(page, list) for page in pages),
                "Invalid pull request pages")
        items = [item for page in pages for item in page]
        return bool(items) and all(isinstance(item, dict) and item.get("number") == pr["number"] for item in items)

    def ever_retargeted(self, pr):
        """True when the base of the pull request ever changed, by hand or automatically. A run can have tested
        the old base, and the time of the event does not tell which one. Any odd entry counts as changed."""
        pages = self.data("gh", "api", "--paginate", "--slurp",
                          f"repos/{REPO}/issues/{pr['number']}/timeline?per_page=100")
        require(isinstance(pages, list) and all(isinstance(page, list) for page in pages),
                "Invalid timeline pages")
        for event in [e for page in pages for e in page]:
            if not isinstance(event, dict) or event.get("event") in BASE_CHANGES:
                return True
        return False

    def newer_run_of_head(self, checked, pr):
        """ID of a same-repository pull_request run of the backend workflow on the exact head that is newer than
        the evidence run, or None. The push-run skip decision lets the run with the highest ID on the second parent
        decide, and a pull_request run tests the merge with its base, so a later run of a sibling pull request would
        decide in place of the run that the queue checked. A newer workflow_dispatch run is not counted: it tests
        the head itself, and the skip decision accepts it only as a completed success with the full marker, else
        the full check runs."""
        run_id = checked["id"]
        query = urlencode({"head_sha": pr["headRefOid"], "per_page": 100})
        pages = self.data("gh", "api", "--paginate", "--slurp",
                          f"repos/{REPO}/actions/workflows/{WORKFLOW}/runs?{query}")
        require(isinstance(pages, list) and all(isinstance(page, dict) for page in pages) and
                all(isinstance(page.get("workflow_runs"), list) for page in pages), "Invalid run pages")
        newest = None
        for run in [run for page in pages for run in page["workflow_runs"]]:
            if isinstance(run, dict) and run.get("id") == run_id:
                self.checked_observation(run, checked,
                    lambda observed: self.run_matches(observed, pr, checked["workflow_id"]),
                    "Run", "in final listing")
            if not isinstance(run, dict) or run.get("head_sha") != pr["headRefOid"] or \
                    run.get("path") != f".github/workflows/{WORKFLOW}":
                continue
            source = run.get("head_repository")
            valid = (run.get("event") == "pull_request" and isinstance(source, dict) and
                     source.get("full_name") == REPO)
            if not valid:
                continue
            require(type(run.get("id")) is int and run["id"] > 0, "Invalid run ID")
            if run["id"] > run_id:
                newest = max(newest or 0, run["id"])
        return newest

    def adopt_pr_run(self, pr, workflow_id):
        """ELZ-059: the latest same-repository pull_request run of the exact head, waited for up to
        PR_RUN_WAIT seconds (after update-branch GitHub starts it a few seconds later). Returns its ID, or None
        when GitHub started none. The queue never cancels this run."""
        query = urlencode({"event": "pull_request", "branch": pr["headRefName"],
                           "head_sha": pr["headRefOid"], "per_page": 100})
        end = self.clock() + self.pr_run_wait
        while True:
            pages = self.data("gh", "api", "--paginate", "--slurp",
                              f"repos/{REPO}/actions/workflows/{WORKFLOW}/runs?{query}")
            require(isinstance(pages, list), "Invalid run pages")
            runs = [run for page in pages for run in page["workflow_runs"]
                    if isinstance(run, dict) and self.pr_run_matches(run, pr, workflow_id)]
            if runs:
                require(all(isinstance(run.get("id"), int) for run in runs), "Invalid run ID")
                # The latest run decides: an older success must not hide a newer failure.
                latest = max(runs, key=lambda run: run["id"])
                if not self.sole_pull_request_of_head(pr):
                    self.emit(f"Another pull request exists for branch {pr['headRefName']}; run {latest['id']} "
                              "may belong to it and is not evidence", flush=True)
                    return None
                if self.ever_retargeted(pr):
                    self.emit(f"The base of PR #{pr['number']} changed once; run {latest['id']} may have tested "
                              "the old base and is not evidence", flush=True)
                    return None
                return latest["id"]
            if end - self.clock() <= 0:
                return None
            self.pause("pull_request run on the exact head", end)

    def dispatch(self, pr, workflow_id):
        # Said on every fallback: branch protection requires check-hosted and gleam-hosted as pull request statuses.
        self.emit(f"Fallback for PR #{pr['number']}: a workflow_dispatch run is valid evidence for this queue but does "
                  "NOT satisfy branch protection (check-hosted and gleam-hosted are required on the pull request), so "
                  "GitHub may refuse the merge; a green pull_request run of the same head is needed for that", flush=True)
        previous = {run["id"] for run in self.runs(pr["headRefName"])}
        self.text("gh", "workflow", "run", WORKFLOW, "-R", REPO,
                  "--ref", pr["headRefName"], "-f", f"base={self.fetched_main}",
                  "-f", f"head={pr['headRefOid']}")
        end = self.clock() + 300
        while True:
            candidates = [run for run in self.runs(pr["headRefName"])
                          if run["id"] not in previous and self.matches(run, pr, workflow_id)]
            require(len(candidates) <= 1, "Ambiguous new dispatch runs; refusing to choose latest")
            if candidates:
                run = candidates[0]
                require(isinstance(run.get("id"), int), "Invalid run ID")
                self.emit(f"Dispatched PR #{pr['number']} head={pr['headRefOid']} run={run['id']}", flush=True)
                return run["id"]
            self.pause("new exact-head workflow_dispatch run", end)

    @staticmethod
    def checked_run(run, label):
        """The attempt whose complete jobs were checked, not a later observation of the same run ID."""
        require(isinstance(run, dict) and all(type(run.get(key)) is int and run[key] > 0
                for key in ("id", "workflow_id")) and all(isinstance(run.get(key), str) and run[key]
                for key in ("event", "head_branch", "head_sha", "path")) and valid_sha(run["head_sha"]),
                f"Missing or invalid {label} identity")
        attempt = run.get("run_attempt")
        require(type(attempt) is int and attempt > 0, f"Missing or invalid {label} attempt")
        parse_time(run.get("run_started_at"), f"{label} start")
        return {key: run[key] for key in ("id", "workflow_id", "event", "head_branch", "head_sha",
                                          "path", "run_attempt", "run_started_at")}

    def checked_observation(self, observed, checked, matches, label, phase):
        require(isinstance(observed, dict) and observed.get("status") == "completed" and
                observed.get("conclusion") == "success" and matches(observed) and
                self.checked_run(observed, label) == checked, f"{label} changed {phase}")

    def same_checked_run(self, checked, matches, label, phase):
        latest = self.api(f"actions/runs/{checked['id']}")
        self.checked_observation(latest, checked, matches, label, phase)

    def evidence(self, run_id, pr, workflow_id, allow_docs_only=True, allow_piece=True, allow_spike=True):
        """The successful run of the exact head, read as one evidence unit (ELZ-073). Returns (jobs, mode, checked), where
        checked is the exact run identity, attempt and start whose jobs passed, and jobs maps the complete legacy,
        fixed root-a or root-a matrix unit to API objects. Mode "full": all work
        jobs ran in this attempt and succeeded, check-piece was skipped, each work job printed its part marker and
        the aggregating job printed the full marker. Mode "docs-only": the plan job passed the short check (marker
        line), all work jobs and check-piece were skipped and the aggregating job succeeded. Mode "piece" (small gate):
        a pull_request run in which check-piece ran and printed the piece marker, all work jobs were skipped and no other marker
        is present. The caller accepts docs-only and piece only after the queue's own classification. Anything else (a
        missing, extra, duplicated, red, cancelled or mixed set, a job that ran in an earlier attempt) is no evidence."""
        while True:
            run = self.api(f"actions/runs/{run_id}")
            require(run.get("id") == run_id and self.run_matches(run, pr, workflow_id),
                    "Run event/branch/workflow/head SHA mismatch")
            if run.get("status") == "completed":
                break
            self.pause(f"run {run_id} status={run.get('status')}")
        require(run.get("conclusion") == "success", f"Run {run_id}: {run.get('conclusion')}")
        checked = self.checked_run(run, "Run")
        attempt = checked["run_attempt"]
        began = parse_time(checked["run_started_at"], "run start")
        pages = self.data("gh", "api", "--paginate", "--slurp",
                          f"repos/{REPO}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
        jobs = [job for page in pages for job in page["jobs"]]
        names = [job.get("name") for job in jobs]
        require(all(isinstance(name, str) for name in names), "Invalid job name")
        by_name = {job["name"]: job for job in jobs}
        require(SHARDS is not None, "The queue's own scripts/aggregate-shards.py is missing or broken: "
                                    "no sharded run is evidence")
        root_names = [name for name in names if ROOT_SHARD_NAME.fullmatch(name) or name == ROOT_SKIPPED_NAME]
        aggregate_names = [name for name in names if
                           AGGREGATE_SHARD_NAME.fullmatch(name) or name in (AGGREGATE_JOB, AGGREGATE_SKIPPED_NAME)]
        fixed = sorted(name for name in names if name not in aggregate_names and name not in root_names)
        work_parts = SPLIT_WORK_PARTS if aggregate_names else WORK_PARTS
        if root_names:
            work_parts = tuple(part for part in work_parts if part[0] != ROOT_JOB)
        required = {PLAN_JOB, HOSTED_JOB, PIECE_JOB, *(part[0] for part in work_parts)}
        spike_shape = bool(aggregate_names) and fixed == sorted(required | {SPIKE_JOB})
        require(fixed == sorted(required) or spike_shape,
                "Expected exactly the five backend jobs and check-piece, or the split unit with its aggregate "
                "shard jobs, once each")
        require(len(by_name) == len(jobs), "A job name appears twice")
        head = pr["headRefOid"]
        def git(*args):
            return self.text("git", *args)

        try:
            base_shape = SHARDS.constants_shape(SHARDS.constants_at(git, self.fetched_main))
            constants = SHARDS.constants_at(git, head)
            head_shape = SHARDS.constants_shape(constants)
            require(head_shape >= base_shape, "The candidate downgrades the canonical main evidence shape")
            require(bool(root_names) == (head_shape == SHARDS.MATRIX_ROOT),
                    "Root-a jobs do not match the candidate's shard constants")
            require(bool(aggregate_names) == (head_shape != SHARDS.LEGACY),
                    f"The head and {AGGREGATE_CONSTANTS} disagree with the jobs: "
                    "only the sharded unit is evidence for a head with the constants")
            matrices = []
            if aggregate_names:
                catalogue = git("show", f"{head}:{SHARDS.CATALOGUE}")
                expected = SHARDS.shards_from_bytes(catalogue, constants)
                matrices.append(self.shard_jobs(by_name, AGGREGATE_MATRIX, aggregate_names, expected))
            if root_names:
                paths = git("ls-tree", "-r", "-z", "--name-only", head, "--", "pieces").split("\0")
                expected = SHARDS.root_shards_from_paths(paths, constants)
                matrices.append(self.shard_jobs(by_name, ROOT_MATRIX, root_names, expected))
        except SHARDS.Invalid as error:
            raise QueueError(f"The queue's partition refuses the head's catalogue or constants: {error}") from error
        for job in jobs:
            if job.get("conclusion") != "skipped":
                self.check_backend_job(job, run_id, pr, began)
        plan, aggregate = by_name[PLAN_JOB], by_name[HOSTED_JOB]
        require(plan.get("conclusion") != "skipped" and aggregate.get("conclusion") != "skipped",
                "The plan job and the aggregating job must have run")
        work = [by_name[job] for job, _part, _marker in work_parts]
        work.extend(job for _matrix, _count, jobs_in_matrix in matrices for job, _i, _digest in jobs_in_matrix)
        ran = [job for job in work if job.get("conclusion") != "skipped"]
        piece_ran = by_name[PIECE_JOB].get("conclusion") != "skipped"
        spike_ran = spike_shape and by_name[SPIKE_JOB].get("conclusion") != "skipped"
        if spike_ran:
            require(not ran and not piece_ran and allow_spike, "Spike run refused here, or work jobs ran beside it")
            require(run.get("event") == "pull_request", "A spike run is evidence only on a pull_request run")
            mode = "spike"
        elif len(ran) == len(work):
            require(not piece_ran, "check-piece ran in a full run: not one shape")
            mode = "full"
        elif piece_ran:
            require(not ran and allow_piece, "Small gate run refused here, or work jobs ran beside it: not a full run")
            require(run.get("event") == "pull_request", "A small gate run is evidence only on a pull_request run")
            mode = "piece"
        else:
            require(not ran and allow_docs_only, "Full check jobs missing or skipped: not a full run")
            mode = "docs-only"
        for matrix, _count, jobs_in_matrix in matrices:
            name, _numbered, skipped, *_ = matrix
            part = "aggregate" if name == AGGREGATE_JOB else "root-a"
            if mode == "full":
                require(jobs_in_matrix, f"A full run needs every {part} shard job, run: the {part} matrix was not expanded")
            else:
                require(not jobs_in_matrix and by_name[skipped].get("conclusion") == "skipped",
                        f"A {mode} run needs the one unexpanded {part} matrix job, skipped")
        if mode == "full" and head_shape == SHARDS.FIXED_ROOT:
            changes = SHARDS.fixed_root_changes(git, self.fetched_main, head)
            require(not changes, f"Fixed root coverage inputs are missing or changed: {', '.join(changes)}")
        logs = {}

        def log(job):
            if job["name"] not in logs:
                logs[job["name"]] = self.text("gh", "api", "--allow-escape-sequences",
                                              f"repos/{REPO}/actions/jobs/{job['id']}/logs")
            return logs[job["name"]]

        def step(job, name):
            return [item for item in job.get("steps", []) if item.get("name") == name]

        def has_line(job, text):
            return re.search(LOG_STAMP + text + r"\s*$", log(job)) is not None

        for matrix, count, _jobs_in_matrix in matrices:
            name, _numbered, _skipped, plan_line, *_ = matrix
            counts = re.findall(LOG_STAMP + re.escape(plan_line) + r"(.*?)\s*$", log(plan))
            part = "aggregate" if name == AGGREGATE_JOB else "root-a"
            require(counts == [str(count)],
                    f"The plan line does not give the queue's count of {part} shards ({count}) exactly once: {counts}")
        if head_shape == SHARDS.MATRIX_ROOT:
            require(not any(has_line(job, re.escape(ROOT_PLAN_LINE) + r".*")
                            for job in jobs if job is not plan and job.get("conclusion") != "skipped"),
                    "Root-a plan line outside the plan job")
        # The run's own plan log binds its successful comparison to this queue's
        # current base and exact head, including when a concurrent dispatch won.
        range_step = step(plan, "Check pull request whitespace")
        range_lines = re.findall(LOG_STAMP + r"ELZOO PR RANGE base=([0-9a-f]{40}) head=([0-9a-f]{40})\s*$", log(plan))
        if (len(range_step) != 1 or range_step[0].get("conclusion") != "success" or
                range_lines != [(self.fetched_main, pr["headRefOid"])]):
            raise RangeMismatch(f"Run {run_id} comparison range does not match the current base and exact head")
        classify, docs_step = step(plan, "Classify the change"), step(plan, "Docs-only check")
        require(len(classify) == 1 and classify[0].get("conclusion") == "success",
                "Classification step missing, skipped or failed")
        require(len(step(aggregate, "Require every job")) == 1 and
                step(aggregate, "Require every job")[0].get("conclusion") == "success",
                "Aggregating step missing, skipped or failed")
        if mode != "spike":
            require(not any(has_line(job, re.escape(SPIKE_MARKER)) for job in jobs if job.get("conclusion") != "skipped"),
                    "Spike marker present outside a spike run")
        if mode == "spike":
            spike = by_name[SPIKE_JOB]
            for name in ("Classify a spike change",):
                classified = step(plan, name)
                require(len(classified) == 1 and classified[0].get("conclusion") == "success",
                        "Spike classification step missing, skipped or failed")
            ash_steps = step(spike, "Check the Ash spike")
            require(len(ash_steps) == 1 and ash_steps[0].get("conclusion") in ("success", "skipped"),
                    "Ash spike step missing or failed")
            for name in ("Record the spike check",):
                recorded = step(spike, name)
                require(len(recorded) == 1 and recorded[0].get("conclusion") == "success",
                        "Spike check step missing, skipped or failed")
            require(len(docs_step) == 1 and docs_step[0].get("conclusion") == "skipped",
                    "Docs-only check ran in a spike run")
            require(has_line(plan, r"ELZOO PLAN: run=false skip=\S+ docs_only=false") and
                    has_line(plan, r"ELZOO SPIKE PLAN: spike=true spike_only=true"),
                    "Missing spike plan lines")
            require(len(re.findall(LOG_STAMP + re.escape(SPIKE_MARKER) + r"\s*$", log(spike))) == 1,
                    "Missing or duplicate spike marker")
            for job in (plan, spike, aggregate):
                require(not any(has_line(job, re.escape(marker) + r".*") for marker in
                                (FULL_MARKER, DOCS_MARKER, "ELZOO PIECE CHECK PASSED", AFFECTED_MARKER, *PART_MARKERS)),
                        "Unexpected marker in a spike run")
            require(not has_line(plan, re.escape(SPIKE_MARKER)) and not has_line(aggregate, re.escape(SPIKE_MARKER)),
                    "Spike marker printed outside check-spike")
        elif mode == "full":
            require(len(docs_step) == 1 and docs_step[0].get("conclusion") == "skipped",
                    "Docs-only step ran or is missing in a full run")
            require(has_line(plan, r"ELZOO PLAN: run=true skip=\S+ docs_only=\S+") and
                    "ELZOO AFFECTED CHECK PASSED" not in log(plan),
                    "Plan did not say run=true, or an affected-mode marker is present in its log")
            for job in work:
                mix = step(job, "Run mix check")
                require(len(mix) == 1 and mix[0].get("conclusion") == "success",
                        f"Full check step missing, skipped or failed ({job['name']})")
            for job, _part, marker in work_parts:
                require(has_line(by_name[job], re.escape(marker)) and
                        "ELZOO AFFECTED CHECK PASSED" not in log(by_name[job]),
                        f"Missing part marker or affected-mode marker present ({job})")
                require(not any(has_line(by_name[job], marker_pattern(other)) for other in PART_MARKERS - {marker}),
                        f"Unexpected part marker ({job})")
            for matrix, count, jobs_in_matrix in matrices:
                self.check_shard_markers(matrix, count, jobs_in_matrix, log, has_line)
            # ELZ-542: a part marker belongs to its own work job only, never to the plan or the aggregating job.
            require(not any(has_line(job, marker_pattern(marker)) for job in (plan, aggregate) for marker in PART_MARKERS),
                    "Part marker present in the plan or the aggregating job of a full run")
            require(has_line(aggregate, re.escape(FULL_MARKER)), "Missing full success marker of the aggregating job")
            require(not any(has_line(job, re.escape(FULL_MARKER)) for job in [plan] + work),
                    "Full success marker outside check-hosted")
            require(not has_line(plan, re.escape(DOCS_MARKER)), "Docs-only marker present in a full run")
            require(all("ELZOO PIECE CHECK PASSED" not in log(job) for job in [plan, aggregate] + work),
                    "Small gate marker present in a full run")
        elif mode == "piece":
            piece = by_name[PIECE_JOB]
            small = step(piece, PIECE_STEP)
            require(len(small) == 1 and small[0].get("conclusion") == "success",
                    "Small gate step missing, skipped or failed (check-piece)")
            piece_class = step(plan, "Classify a Piece change")
            require(len(piece_class) == 1 and piece_class[0].get("conclusion") == "success",
                    "Piece classification step missing, skipped or failed")
            require(len(docs_step) == 1 and docs_step[0].get("conclusion") == "skipped",
                    "Docs-only step ran or is missing in a small gate run")
            require(has_line(plan, r"ELZOO PLAN: run=false skip=\S+ docs_only=false") and
                    has_line(plan, r"ELZOO PIECE PLAN: piece=true piece_only=true"),
                    "Missing small gate plan lines")
            piece_markers = re.findall(LOG_STAMP + r"(ELZOO PIECE CHECK PASSED[^\r\n]*)\r?$", log(piece))
            require(piece_markers == [PIECE_MARKER], "Missing, old or ambiguous small gate marker (check-piece)")
            # No other marker: not the full, part, docs-only or affected marker in any executed job.
            for job in (plan, piece, aggregate):
                require(not has_line(job, re.escape(FULL_MARKER)) and not has_line(job, re.escape(DOCS_MARKER)) and
                        not any(has_line(job, marker_pattern(marker)) for marker in PART_MARKERS) and
                        AFFECTED_MARKER not in log(job),
                        f"A full, part, docs-only or affected-mode marker is present in a small gate run ({job['name']})")
            require(not has_line(plan, "ELZOO PIECE CHECK PASSED.*") and not has_line(aggregate, "ELZOO PIECE CHECK PASSED.*"),
                    "Small gate marker printed outside check-piece")
        else:
            require(len(docs_step) == 1 and docs_step[0].get("conclusion") == "success",
                    "Docs-only check step missing, skipped or failed")
            require(has_line(plan, re.escape(DOCS_MARKER)) and has_line(plan, r"ELZOO PLAN: run=false skip=\S+ docs_only=true"),
                    "Missing docs-only success marker or plan line")
            require(not has_line(aggregate, re.escape(FULL_MARKER)) and not has_line(plan, re.escape(FULL_MARKER)) and
                    "ELZOO AFFECTED CHECK PASSED" not in log(plan),
                    "A full-run or affected-mode marker is present in a docs-only run")
            require("ELZOO PIECE CHECK PASSED" not in log(plan) and not has_line(aggregate, "ELZOO PIECE CHECK PASSED.*"),
                    "Small gate marker present in a docs-only run")
            require(not any(has_line(job, marker_pattern(marker)) for job in [plan, aggregate] for marker in PART_MARKERS),
                    "Part marker present in a docs-only run")
        self.same_checked_run(checked, lambda latest: self.run_matches(latest, pr, workflow_id),
                              "Run", "while collecting evidence")
        return by_name, mode, checked

    def shard_jobs(self, by_name, matrix, names, expected):
        """Match each numbered job to the shard computed on the trusted checkout, or record one skipped job."""
        name, numbered, skipped, *_ = matrix
        count = len(expected)
        require(count, f"The queue's partition of the head has no shard for {name}")
        if names == [skipped]:
            require(isinstance(by_name[skipped].get("id"), int), f"Invalid job ID ({skipped})")
            return matrix, count, []
        parsed = [numbered.fullmatch(job_name) for job_name in names]
        part = "aggregate" if name == AGGREGATE_JOB else "root-a"
        require(parsed and all(parsed), f"The {part} shard jobs are missing, or one has another name")
        pairs = sorted((int(match[1]), int(match[2])) for match in parsed)
        require(pairs == [(i, count) for i in range(1, count + 1)],
                f"The {part} shard jobs are not {name} (I/{count}) for I in 1..{count}, once each "
                f"(the queue's partition of the head has {count} shards): {sorted(names)}")
        return matrix, count, [(by_name[f"{name} ({i}/{k})"], i, SHARDS.digest(expected[i - 1])) for i, k in pairs]

    def check_shard_markers(self, matrix, count, jobs, log, has_line):
        """Require each shard's own digest and print its budget warnings."""
        name, _numbered, _skipped, _plan_line, marker, key, budget = matrix
        part = "aggregate" if name == AGGREGATE_JOB else "root-a"
        for job, i, digest in jobs:
            lines = re.findall(LOG_STAMP + re.escape(marker) + r"(?: (.*?))?[ \t\r]*$", log(job))
            require(lines == [f"{i}/{count} {key}={digest}"],
                    f"{part} shard {i} differs from the queue's partition: its marker lines are {lines}, "
                    f"expected exactly '{i}/{count} {key}={digest}'")
            require(not any(has_line(job, marker_pattern(other)) for other in PART_MARKERS - {marker})
                    and AFFECTED_MARKER not in log(job),
                    f"Unexpected part marker or affected-mode marker in {part} shard {i}")
            for line in re.findall(LOG_STAMP + "(" + re.escape(budget) + r" .*?)\s*$", log(job)):
                self.emit(line, flush=True)

    def check_backend_job(self, job, run_id, pr, began):
        """One job of the evidence unit: successful on the exact head and run, on an approved hosted runner, with a
        successful identity step, and executed in this attempt (a partial re-run copies the green jobs of the earlier
        attempt into the new one with new IDs but their old start times: that is no evidence)."""
        name = job.get("name")
        require(isinstance(job.get("id"), int), f"Invalid job ID ({name})")
        require(job.get("run_id") == run_id and job.get("head_sha") == pr["headRefOid"] and
                job.get("status") == "completed" and job.get("conclusion") == "success",
                f"Backend job is not successful on the exact head/run ({name})")
        require(hosted_runner(job), f"Unapproved hosted runner ({name})")
        gate = [step for step in job.get("steps", []) if step.get("name") == HOSTED_GATE_STEP]
        require(len(gate) == 1 and gate[0].get("conclusion") == "success",
                f"Hosted runner identity step missing, skipped or failed ({name})")
        require(parse_time(job.get("started_at"), f"job start ({name})") >= began,
                f"Job {name} did not run in this attempt (a partial re-run is no evidence; re-run all jobs)")

    def latest_push_run(self, sha):
        """The push run of the backend workflow with the highest ID on this commit of main, or None."""
        query = urlencode({"event": "push", "head_sha": sha, "per_page": 100})
        listing = self.data("gh", "api", f"repos/{REPO}/actions/workflows/{WORKFLOW}/runs?{query}")
        runs = listing.get("workflow_runs") if isinstance(listing, dict) else None
        require(isinstance(runs, list), "Invalid push run listing of main")
        mine = [run for run in runs if isinstance(run, dict) and run.get("event") == "push"
                and run.get("head_branch") == "main" and run.get("head_sha") == sha
                and run.get("path") == f".github/workflows/{WORKFLOW}"]
        require(all(isinstance(run.get("id"), int) for run in mine), "Invalid push run ID")
        return max(mine, key=lambda run: run["id"]) if mine else None

    def main_verified(self, main):
        """True when the newest push run on this commit of main completed with success (a logged skip is a success
        of the job). A short check runs no tests, so it adds no test of main's code: the change must start from a
        main that was itself checked, or a red or unfinished push run of main would be hidden behind a green
        documentation merge. A run in progress, or not listed yet, is awaited for MAIN_RUN_WAIT seconds."""
        end = self.clock() + self.main_run_wait
        while True:
            latest = self.latest_push_run(main)
            if latest is not None and latest.get("status") == "completed":
                return latest.get("conclusion") == "success"
            if end - self.clock() <= 0:
                return False
            self.pause(f"push run of main {main[:7]} to finish", end)

    def docs_only_change(self, pr):
        """True only when the queue may accept the short check for this head: this queue's own classifier says that
        the change of the head since main is documentation only (`git diff main...<head SHA>` on the fetched objects, with
        the main SHA of the canonical repository), and the push run of that main completed with success, unless the
        change is text-only (ELZ-554), which does not wait for main. Any failure, a missing classifier or an odd
        answer is False."""
        if CLASSIFIER is None:
            return False
        try:
            main = self.api("git/ref/heads/main")["object"]["sha"]
            require(valid_sha(main), "Invalid canonical main SHA")
            # The exact head SHA that fetch() validated, never the branch ref: a concurrent fetch in a shared
            # repository can move the ref, and the merge is bound to this SHA (--match-head-commit).
            require(valid_sha(pr["headRefOid"]), "Invalid PR head SHA")
            out = self.run(CLASSIFIER.diff_argv(main, pr["headRefOid"])).stdout
            return CLASSIFIER.docs_only_output(out) is True and (
                CLASSIFIER.text_only_output(out) is True or self.main_verified(main))
        except (QueueError, CLASSIFIER.Unclear, KeyError, TypeError, ValueError, AttributeError):
            return False

    def text_only_change(self, pr):
        """ELZ-554: True only when this queue's own classifier says that the change of the exact head SHA since the
        main that fetch() read for it (`git diff main...<head SHA>`, both validated by fetch) is text-only (AGENTS.md
        section 7). Its parser is strict and never raises; any failure, a missing classifier or an odd answer is
        False."""
        if CLASSIFIER is None:
            return False
        try:
            main = getattr(self, "fetched_main", None)
            require(valid_sha(main) and valid_sha(pr["headRefOid"]), "No validated main or head SHA")
            out = self.run(CLASSIFIER.diff_argv(main, pr["headRefOid"])).stdout
            return CLASSIFIER.text_only_output(out) is True
        except (QueueError, CLASSIFIER.Unclear, KeyError, TypeError, ValueError, AttributeError):
            return False

    def check_main_not_frozen_unless_text_only(self, pr):
        """The freeze rule for every pull request except a text-only change (ELZ-554, AGENTS.md section 7). The caller
        has just fetched `pr`; the queue classifies its exact head first, with no network read. A text-only change
        skips the freeze read entirely; every other pull request reads it as before."""
        if self.text_only_change(pr):
            self.emit(f"PR #{pr['number']} head={pr['headRefOid']} is a text-only change: the freeze rule does not "
                      "hold it, and the push runs of main are not read (AGENTS.md section 7)", flush=True)
            return
        self.check_main_not_frozen()

    def piece_only_change(self, pr):
        """True only when the queue may accept the small gate for this head: this queue's own classifier says that the
        change of the head since main is Piece-only (`git diff main...head` on the fetched refs, with the main SHA of
        the canonical repository) and names at least one Piece. Any failure, a missing classifier or an odd answer is
        False.

        Unlike `docs_only_change`, this does not wait for the push run of the current main. The caller separately
        checks the freeze rule and the bounded first-parent window before accepting Piece evidence and merging."""
        if CLASSIFIER is None:
            return False
        try:
            main = self.api("git/ref/heads/main")["object"]["sha"]
            require(valid_sha(main), "Invalid canonical main SHA")
            out = self.run(CLASSIFIER.diff_argv(main, f"refs/remotes/origin/{pr['headRefName']}")).stdout
            verdict, ids = CLASSIFIER.piece_only(CLASSIFIER.parse_raw(out))
            return verdict is True and isinstance(ids, list) and len(ids) > 0
        except (QueueError, CLASSIFIER.Unclear, KeyError, TypeError, ValueError, AttributeError):
            return False

    def spike_only_change(self, pr, jobs=None):
        if CLASSIFIER is None:
            return False
        try:
            main = self.api("git/ref/heads/main")["object"]["sha"]
            require(valid_sha(main), "Invalid canonical main SHA")
            out = self.run(CLASSIFIER.diff_argv(main, f"refs/remotes/origin/{pr['headRefName']}")).stdout
            verdict, ash = CLASSIFIER.spike_only(CLASSIFIER.parse_raw(out))
            if jobs is not None:
                steps = [step for step in jobs[SPIKE_JOB].get("steps", []) if step.get("name") == "Check the Ash spike"]
                if len(steps) != 1 or steps[0].get("conclusion") != ("success" if ash else "skipped"):
                    return False
            return verdict is True
        except (QueueError, CLASSIFIER.Unclear, KeyError, TypeError, ValueError, AttributeError):
            return False

    def check_piece_window(self):
        """At most four first-parent commits may be outstanding before the next small-gate merge."""
        main = self.api("git/ref/heads/main")["object"]["sha"]
        require(valid_sha(main), "Invalid canonical main SHA")
        chain = self.text("git", "rev-list", "--first-parent", main).splitlines()
        require(chain and chain[0] == main and all(valid_sha(sha) for sha in chain),
                "Unreadable first-parent chain; refusing small gate")
        for count, sha in enumerate(chain):
            run = self.latest_push_run(sha)
            if run is None or run.get("status") != "completed" or run.get("conclusion") != "success":
                continue
            require(count < 5, f"Small gate window exhausted: covering SHA={sha} count={count}; "
                              "wait for a newer successful main push")
            return
        raise QueueError("No successful covering main push on the first-parent chain; refusing small gate")

    @staticmethod
    def gleam_matches(run, pr, workflow_id):
        return (run.get("event") == "pull_request" and
                run.get("head_branch") == pr["headRefName"] and
                run.get("head_sha") == pr["headRefOid"] and
                run.get("workflow_id") == workflow_id and
                run.get("path") == f".github/workflows/{GLEAM_WORKFLOW}")

    def gleam_runs(self, pr, workflow_id, checked=None):
        query = urlencode({"event": "pull_request", "branch": pr["headRefName"],
                           "head_sha": pr["headRefOid"], "per_page": 100})
        pages = self.data("gh", "api", "--paginate", "--slurp",
                          f"repos/{REPO}/actions/workflows/{GLEAM_WORKFLOW}/runs?{query}")
        require(isinstance(pages, list) and all(isinstance(page, dict) and
                isinstance(page.get("workflow_runs"), list) for page in pages), "Invalid Gleam run pages")
        candidates = []
        for run in [run for page in pages for run in page["workflow_runs"]]:
            if not isinstance(run, dict):
                continue
            if checked is not None and run.get("id") == checked["id"]:
                self.checked_observation(run, checked, lambda observed: self.gleam_matches(observed, pr, workflow_id),
                                         "Gleam run", "in final listing")
            if self.gleam_matches(run, pr, workflow_id):
                candidates.append(run)
        require(all(type(run.get("id")) is int and run["id"] > 0 for run in candidates), "Invalid Gleam run ID")
        return candidates

    def gleam_evidence(self, pr):
        workflow_id = self.api(f"actions/workflows/{GLEAM_WORKFLOW}")["id"]
        def matches(run):
            return self.gleam_matches(run, pr, workflow_id)

        end = self.clock() + 300
        while True:
            candidates = self.gleam_runs(pr, workflow_id)
            if candidates:
                # Do not hide a newer failed/cancelled check behind an older success.
                run_id = max(run["id"] for run in candidates)
                break
            self.pause("Gleam pull_request run on exact head", end)
        while True:
            run = self.api(f"actions/runs/{run_id}")
            require(run.get("id") == run_id and matches(run), "Gleam run identity mismatch")
            if run.get("status") == "completed":
                break
            self.pause(f"Gleam run {run_id} status={run.get('status')}")
        require(run.get("conclusion") == "success", f"Gleam run {run_id}: {run.get('conclusion')}")
        checked = self.checked_run(run, "Gleam run")
        attempt = checked["run_attempt"]
        began = parse_time(checked["run_started_at"], "Gleam run start")
        pages = self.data("gh", "api", "--paginate", "--slurp",
                          f"repos/{REPO}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
        jobs = [job for page in pages for job in page["jobs"]]
        job = one_executed_job(jobs, {GLEAM_HOSTED_JOB}, {GLEAM_HOSTED_JOB}, "Expected exactly one executed Gleam job")
        require(job.get("run_id") == run_id and job.get("head_sha") == pr["headRefOid"] and
                job.get("status") == "completed" and job.get("conclusion") == "success", "Gleam job evidence mismatch")
        require(parse_time(job.get("started_at"), "Gleam job start") >= began,
                "Gleam job did not execute in the checked attempt")
        require(hosted_runner(job), "Gleam job evidence mismatch: unapproved hosted runner")
        gate = [step for step in job.get("steps", []) if step.get("name") == HOSTED_GATE_STEP]
        require(len(gate) == 1 and gate[0].get("conclusion") == "success",
                "Gleam hosted runner identity step missing, skipped or failed")
        steps = [step for step in job.get("steps", []) if step.get("name") == "Run ./scripts/check.sh"]
        require(len(steps) == 1 and steps[0].get("conclusion") == "success", "Gleam check step did not pass")
        require(isinstance(job.get("id"), int), "Invalid Gleam job ID")
        self.same_checked_run(checked, matches, "Gleam run", "while collecting evidence")
        return job, checked

    def check_main_not_frozen(self):
        """ELZ-059 freeze rule. The latest completed push run of the backend workflow on main decides: a
        success (including a logged skip) leaves main open; any other conclusion (failure, timed_out,
        cancelled, ...) freezes the queue until a comment on issue #98 by this login classifies that run. A
        later green push run of main unfreezes it. Any API failure fails closed."""
        query = urlencode({"event": "push", "branch": "main", "per_page": 30})
        listing = self.data("gh", "api", f"repos/{REPO}/actions/workflows/{WORKFLOW}/runs?{query}")
        runs = listing.get("workflow_runs") if isinstance(listing, dict) else None
        require(isinstance(runs, list), "Invalid push run listing of main; refusing")
        done = [run for run in runs if isinstance(run, dict) and run.get("event") == "push"
                and run.get("head_branch") == "main" and run.get("status") == "completed"
                and run.get("path") == f".github/workflows/{WORKFLOW}"]
        require(done and all(isinstance(run.get("id"), int) for run in done),
                "No completed push run of main found; cannot tell whether main is green; refusing")
        latest = max(done, key=lambda run: run["id"])
        # A re-run keeps the run ID and the listing shows it as unfinished: it must not hide a red result.
        pending = [run for run in runs if isinstance(run, dict) and run.get("event") == "push"
                   and run.get("head_branch") == "main" and run.get("status") != "completed"
                   and run.get("path") == f".github/workflows/{WORKFLOW}" and isinstance(run.get("id"), int)
                   and run["id"] > latest["id"]
                   # A first attempt in progress is normal; a re-run or a run without a readable attempt is not.
                   and not (type(run.get("run_attempt")) is int and run["run_attempt"] == 1)]
        if pending:
            latest = dict(max(pending, key=lambda run: run["id"]), conclusion="re-run in progress")
        elif latest.get("conclusion") == "success":
            return
        run_id, conclusion = latest["id"], latest.get("conclusion")
        login = self.text("gh", "api", "user", "--jq", ".login")
        require(re.fullmatch(r"[A-Za-z0-9-]{1,39}", login or ""), "Invalid authenticated login; refusing")
        pages = self.data("gh", "api", "--paginate", "--slurp",
                          f"repos/{REPO}/issues/{FREEZE_ISSUE}/comments?per_page=100")
        require(isinstance(pages, list), "Invalid comment pages; refusing")
        for comment in [c for page in pages for c in page]:
            match = CLASSIFICATION.fullmatch((comment.get("body") or "").strip()) if isinstance(comment, dict) else None
            author = (comment.get("user") or {}).get("login") if isinstance(comment, dict) else None
            if match and author == login and int(match.group(1)) == run_id:
                self.emit(f"Main push run {run_id} is {conclusion}, classified as {match.group(2)} on issue "
                          f"#{FREEZE_ISSUE}; continuing", flush=True)
                return
        raise QueueError(
            f"Main is frozen: the latest push run {run_id} of {WORKFLOW} on main is {conclusion} and not "
            f"classified. Comment on issue #{FREEZE_ISSUE} as {login}: 'CI main status: freeze classification "
            f"run={run_id} class=<infrastructure|defect|conflict>', or wait for a later green push run.")

    def gleam_required(self, pr):
        """ELZ-059: (required, reason). The path list is Git's own, from the fetched refs, rename-aware.
        An empty, failed or malformed list means the Gleam run is required."""
        branch = pr["headRefName"]
        # The base is the main SHA of the canonical repository, as for the ancestry test, not a local ref.
        main = self.api("git/ref/heads/main")["object"]["sha"]
        require(valid_sha(main), "Invalid canonical main SHA")
        try:
            out = self.run(["git", "diff", "--name-only", "-z", "--no-renames",
                            f"{main}...refs/remotes/origin/{branch}"]).stdout
        except QueueError as error:
            return True, f"path list failed ({error_detail(error)})"
        paths = [path for path in out.split("\x00") if path]
        if not paths:
            return True, "empty path list"
        for path in paths:
            if (path.startswith(("/", "../")) or "\n" in path or "\\" in path or
                    path.startswith(GLEAM_PREFIX) or path == GLEAM_PREFIX.rstrip("/") or path in GLEAM_PATHS):
                return True, f"changes {path}"
        return False, f"{len(paths)} changed paths, none a Gleam path"

    def required_checks(self):
        """The required status checks of main as (name, app ID or None), from the branch of the canonical repository.
        An unreadable or malformed list refuses."""
        branch = self.api("branches/main")
        protection = branch.get("protection") if isinstance(branch, dict) else None
        checks = protection.get("required_status_checks") if isinstance(protection, dict) else None
        checks = checks.get("checks") if isinstance(checks, dict) else None
        require(isinstance(checks, list) and all(
            isinstance(check, dict) and isinstance(check.get("context"), str) and check["context"] and
            (check.get("app_id") is None or type(check.get("app_id")) is int) for check in checks),
            "Unreadable required status checks of main; refusing")
        # GitHub writes "any source" as a null or -1 app ID.
        return [(check["context"], check["app_id"] if (check.get("app_id") or 0) > 0 else None) for check in checks]

    def await_required_checks(self, pr):
        """ELZ-368: branch protection refuses the merge while a required check of main is not complete on the head,
        also gleam-hosted when the Gleam run is not required here. Wait until the newest check run of each required
        check on the exact head is completed; any conclusion other than success refuses. Every check is read again
        after each wait, so a re-run that starts while another check is awaited is seen."""
        head = pr["headRefOid"]
        checks = self.required_checks()
        while True:
            for name, app_id in checks:
                query = urlencode({"check_name": name, "filter": "all", "per_page": 100})
                pages = self.data("gh", "api", "--paginate", "--slurp", f"repos/{REPO}/commits/{head}/check-runs?{query}")
                require(isinstance(pages, list) and all(isinstance(page, dict) and isinstance(page.get("check_runs"), list)
                                                        for page in pages), "Invalid check run pages")
                runs = [run for page in pages for run in page["check_runs"]
                        if isinstance(run, dict) and run.get("name") == name and run.get("head_sha") == head and
                        (app_id is None or isinstance(run.get("app"), dict) and run["app"].get("id") == app_id)]
                require(all(type(run.get("id")) is int for run in runs), "Invalid check run ID")
                latest = max(runs, key=lambda run: run["id"]) if runs else None
                if latest is None or latest.get("status") != "completed":
                    break
                require(latest.get("conclusion") == "success",
                        f"Required check {name} (check run {latest['id']}) on head {head} concluded "
                        f"{latest.get('conclusion')}; branch protection refuses the merge; refusing")
            else:
                return
            self.pause(f"required check {name} on head {head[:7]} "
                       f"status={latest.get('status') if latest else 'not started'}")

    def unchanged_pr(self, pr):
        fresh = self.pr(pr["number"])
        require(fresh["headRefOid"] == pr["headRefOid"] and
                fresh["headRefName"] == pr["headRefName"],
                "PR head changed during check; refusing stale evidence")
        return fresh

    def login(self):
        login = self.text("gh", "api", "user", "--jq", ".login")
        require(re.fullmatch(r"[A-Za-z0-9-]{1,39}", login or ""), "Invalid authenticated login; refusing")
        return login

    def check_settings(self):
        """Refuse unless main's required checks and push restrictions match the queue policy."""
        def read(path):
            try:
                value = self.api(path)
            except (QueueError, OSError, subprocess.TimeoutExpired) as error:
                raise QueueError(f"Cannot read {path}: {error}") from error
            require(isinstance(value, dict), f"Invalid response for {path}")
            return value

        protection = read("branches/main/protection")

        def field(name):
            value = protection.get(name)
            require(isinstance(value, dict), f"main protection {name} is missing or invalid")
            return value

        status = field("required_status_checks")
        checks = status.get("checks")
        expected_checks = {"check-hosted", "gleam-hosted"}
        require(isinstance(checks, list) and len(checks) == 2
                and all(isinstance(check, dict) and isinstance(check.get("context"), str) for check in checks)
                and {check["context"] for check in checks} == expected_checks,
                "main protection required_status_checks.checks must contain exactly check-hosted and gleam-hosted")
        if "contexts" in status:
            contexts = status["contexts"]
            require(isinstance(contexts, list) and len(contexts) == 2
                    and all(isinstance(context, str) for context in contexts)
                    and set(contexts) == expected_checks,
                    "main protection required_status_checks.contexts must match the required checks")
        require(all(type(check.get("app_id")) is int and check["app_id"] == 15368 for check in checks),
                "main protection required_status_checks.checks app_id must be 15368")
        require(status.get("strict") is False, "main protection required_status_checks.strict must be false")

        for name, expected in (("enforce_admins", True), ("allow_force_pushes", False), ("allow_deletions", False)):
            require(field(name).get("enabled") is expected, f"main protection {name}.enabled must be {str(expected).lower()}")

        restricted = field("restrictions")
        try:
            login = self.login()
        except (QueueError, OSError, subprocess.TimeoutExpired) as error:
            raise QueueError(f"Cannot read user for main protection restrictions.users: {error}") from error
        users = restricted.get("users")
        require(isinstance(users, list) and len(users) == 1 and isinstance(users[0], dict)
                and users[0].get("login") == login,
                "main protection restrictions.users must contain only the authenticated queue identity")
        for name in ("teams", "apps"):
            require(restricted.get(name) == [], f"main protection restrictions.{name} must be empty")

        approval = read("actions/permissions/fork-pr-contributor-approval")
        require(approval.get("approval_policy") == "all_external_contributors",
                "fork-pr-contributor-approval approval_policy must be all_external_contributors")

    def start(self):
        """ELZ-544: before any pull request, this queue's own copy of `check-roadmap.py --live` must pass: a body that
        a queue run left stale (it died between its merge and its issue update) is found before the next merge."""
        if self.started:
            return
        try:
            self.start_checks()
        except StopRun:
            raise
        except (QueueError, KeyError, TypeError, ValueError, AttributeError, OSError) as error:
            # Sol review: any failed start-up check, also a malformed or unexpected response, stops the run, also
            # with --continue-on-failure: the next pull request would otherwise be merged in the same invocation
            # after a later check passed.
            raise StopRun(f"Queue not started: {error}" if not str(error).startswith("Queue not started")
                          else str(error)) from error
        self.started = True

    def start_checks(self):
        """The checks of `start`; any failure raises."""
        # Pre-review note 4: --live reads this checkout's plan, so the checkout must be the current main, clean.
        root = str(ROADMAP.parent.parent)
        main = self.api("git/ref/heads/main")["object"]["sha"]
        require(valid_sha(main), "Invalid canonical main SHA")
        here = self.text("git", "-C", root, "rev-parse", "HEAD")
        require(here == main, f"Queue not started: this checkout is at {here[:7]}, not the current main {main[:7]}; "
                              "run the queue from a clean checkout of the current main")
        dirty = self.text("git", "-C", root, "status", "--porcelain", "--untracked-files=no")
        require(not dirty, "Queue not started: this checkout has local changes; run the queue from a clean checkout "
                           "of the current main")
        result = self.run(["python3", str(ROADMAP), "--live"], allowed=(0, 1))
        if result.returncode != 0:
            rows = self.stale_rows()
            detail = "; ".join(rows) if rows else (result.stderr.strip() or result.stdout.strip())[:500]
            raise QueueError(f"Queue not started: python3 scripts/check-roadmap.py --live fails: {detail}. "
                             "Set each named issue body to its task file on main (docs/development/13-coordinator.md)")
        self.check_settings()

    def stale_rows(self):
        """Each published row of this checkout's plan whose live issue body has another SHA-256, as `ELZ-NNN (#n)`."""
        try:
            plan = json.loads(self.plan_path.read_text())
            pages = self.data("gh", "api", "--paginate", "--slurp", f"repos/{REPO}/issues?state=all&per_page=100")
            bodies = {item["number"]: item.get("body") or "" for page in pages for item in page
                      if isinstance(item, dict) and "pull_request" not in item}
            return [f"{job['id']} (#{job['issue']})" for job in plan["jobs"] if job.get("kind") == "published"
                    and hashlib.sha256(bodies.get(job.get("issue"), "").encode()).hexdigest() != job.get("issue_body_sha256")]
        except (QueueError, OSError, ValueError, KeyError, TypeError):
            return []

    def amendment(self, pr):
        """ELZ-544: this queue's own amendment check over the merge base and the exact head, then the pull request's
        own requirements of an amendment. Returns the check's result; a fault refuses."""
        require(AMENDMENT is not None and self.git is not None,
                "The queue's copy of scripts/check-task-amendment.py is missing or broken; refusing")
        main = self.api("git/ref/heads/main")["object"]["sha"]
        require(valid_sha(main), "Invalid canonical main SHA")
        result = AMENDMENT.check(self.git, main, pr["headRefOid"], pr["headRefName"])
        for line in result.lines():
            self.emit(line, flush=True)
        require(result.kind != "refused", "Task amendment refused: " + "; ".join(result.faults))
        if result.kind != "amendment":
            self.reviewed(pr, result)
            return result
        if result.new_row:
            self.reviewed(pr, result)
            self.one_pr_issue(result, pr)
            return result
        items = amended_items(pr.get("body"))
        require(items, "amended task text without an Amended: line")
        self.reviewed(pr, result)
        if result.acceptance:
            require(isinstance(result.issue, int) and self.coordinator_comment(items, result.issue),
                    "acceptance changed without the coordinator's comment")
        return result

    def reviewed(self, pr, result):
        """Rule A of `judge_reviews`, over this pull request's comments and the real commits."""
        pages = self.data("gh", "api", "--paginate", "--slurp",
                          f"repos/{REPO}/issues/{pr['number']}/comments?per_page=100")
        require(isinstance(pages, list) and all(isinstance(page, list) for page in pages), "Invalid comment pages")
        main = self.api("git/ref/heads/main")["object"]["sha"]
        require(valid_sha(main), "Invalid canonical main SHA")

        ordinary = result.kind != "amendment" or result.new_row

        def task_file(sha):
            return AMENDMENT.blob(self.git, sha, result.path)

        def changed(start, end):
            if ordinary:
                return False
            # Any failure to read a commit (not fetched, no file) counts as a change: the mark is then needed.
            try:
                if start is None:
                    start = self.git(["merge-base", main, end]).decode().strip()
                return task_file(start) != task_file(end)
            except (AMENDMENT.Refused, OSError, subprocess.TimeoutExpired, ValueError, UnicodeDecodeError):
                return True

        accepted, reason = judge_reviews([c for page in pages for c in page], pr["headRefOid"], changed,
                                         (lambda sha: self.main_merge_parent(sha, main)) if ordinary else self.queue_made,
                                         ordinary=ordinary)
        prefix = "no review record covers the head" if ordinary else "amended task text without a review of it"
        require(accepted, f"{prefix}: {reason}")
        return True

    def main_merge_parent(self, head, main):
        """For ordinary review coverage only, walk first parents of exempt merges of canonical main."""
        generated = {b"LEDGER.md", b"docs/plans/views.md", b"docs/plans/dependencies.mmd"}
        try:
            parents = self.git(["rev-list", "--parents", "-n1", head]).decode().split()
            if len(parents) != 3 or parents[0] != head:
                return None
            first, second = parents[1:]
            if self.git(["merge-base", main, second]).decode().strip() != second:
                return None
            args = ["show", "--remerge-diff", "--no-ext-diff", "--no-color", "--format="]
            if self.git(args + [head]).strip():
                paths = set(self.git(args + ["--name-only", "-z", "--no-renames", head]).split(b"\0")) - {b""}
                if not paths or not paths <= generated:
                    return None
            return first
        except (AMENDMENT.Refused, OSError, subprocess.TimeoutExpired, ValueError):
            return None

    def automated_status(self, head):
        pages = self.data("gh", "api", "--paginate", "--slurp",
                          f"repos/{REPO}/commits/{head}/statuses?per_page=100")
        require(isinstance(pages, list) and all(isinstance(page, list) for page in pages),
                "Invalid automated review status pages")
        # The commit statuses API lists newest first, across pages.
        return next((status.get("state") for page in pages for status in page
                     if status.get("context") == "Devin Review" and
                     (status.get("creator") or {}).get("login") == "devin-ai-integration[bot]"), None)

    def automated_review(self, pr):
        """Require an exact-head pass, a qualifying queue update's prior success, or a replacement attestation."""
        head = pr["headRefOid"]
        while True:
            status = self.automated_status(head)
            if status == "success":
                return False
            prior = self.queue_made(head)
            if prior and self.automated_status(prior) == "success":
                return False
            if status == "pending" and self.pause("automated review on " + head, expired_ok=True):
                continue
            break
        pages = self.data("gh", "api", "--paginate", "--slurp",
                          f"repos/{REPO}/issues/{pr['number']}/comments?per_page=100")
        require(isinstance(pages, list) and all(isinstance(page, list) for page in pages), "Invalid comment pages")
        login = self.login()
        replaced = any((c.get("user") or {}).get("login") == login and
                       f"Automated review replaced: {head}" in (c.get("body") or "").splitlines()
                       for page in pages for c in page)
        require(replaced and (status != "pending" or self.clock() >= self.deadline),
                "the automated reviewer's pass on the head is not finished")
        return status == "pending"

    def resolved_threads(self, pr):
        owner, name = REPO.split("/")
        pages = self.data("gh", "api", "graphql", "--paginate", "--slurp", "-f", "query=" + REVIEW_THREADS_QUERY,
                          "-f", "owner=" + owner, "-f", "name=" + name, "-F", "number=" + str(pr["number"]))
        require(isinstance(pages, list) and pages, "Invalid review thread pages")
        more = True
        for page in pages:
            require(more and not page.get("errors"), "Invalid review thread pages")
            threads = page["data"]["repository"]["pullRequest"]["reviewThreads"]
            for thread in threads["nodes"]:
                if thread.get("isResolved") is not True:
                    comments = thread["comments"]["nodes"]
                    raise QueueError("an unresolved review thread: " +
                                     (comments[0]["url"] if comments else f"https://github.com/{REPO}/pull/{pr['number']}"))
            more = threads["pageInfo"]["hasNextPage"]
        require(more is False, "Incomplete review thread pages")

    def one_pr_issue(self, result, pr):
        """A validated new row needs current issue agreement and the coordinator's publication attestation.
        The API chronology proves the record existed by PR creation, not the time of the API branch claim."""
        number = result.issue
        require(type(number) is int and number > 0, "one-PR issue is not this task's issue: no integer issue")
        issue = self.api(f"issues/{number}")
        require(isinstance(issue, dict) and issue.get("number") == number,
                f"one-PR issue #{number} is not this task's issue: unreadable or wrong issue")
        require("pull_request" not in issue, f"one-PR issue #{number} is not this task's issue: it is a pull request")
        require(issue.get("state") == "open", f"one-PR issue #{number} is not this task's issue: it is not open")
        require(issue.get("title") == result.title,
                f"one-PR issue #{number} is not this task's issue: its title is not the row's title")
        body = issue.get("body")
        require(isinstance(body, str) and hashlib.sha256(body.encode()).hexdigest() == result.digest,
                f"one-PR issue #{number} is not this task's issue: its body is not the new task file")
        self.one_pr_provenance(issue, result, pr)

    def one_pr_provenance(self, issue, result, pr):
        number = result.issue
        reason = f"one-PR issue #{number} lacks valid fresh-publication provenance"
        login = self.login()
        require(isinstance(issue.get("user"), dict) and issue["user"].get("login") == login,
                f"{reason}: issue creator is not the queue login")
        labels = issue.get("labels")
        require(isinstance(labels, list) and all(isinstance(label, dict) and
                isinstance(label.get("name"), str) for label in labels), f"{reason}: unreadable current labels")
        require(all(label["name"] != "task" for label in labels), f"{reason}: current task label")

        lines = [line for line in (pr.get("body") or "").splitlines() if line.startswith("One-PR:")]
        require(len(lines) == 1 and lines[0].startswith("One-PR: "), f"{reason}: missing or malformed One-PR line")
        match = COMMENT_URL.fullmatch(lines[0].removeprefix("One-PR: "))
        require(match is not None and int(match.group(1)) == number, f"{reason}: wrong or malformed issue comment URL")
        comment_id = int(match.group(2))
        comment = self.api(f"issues/comments/{comment_id}")
        require(isinstance(comment, dict) and comment.get("id") == comment_id and
                comment.get("issue_url") == f"https://api.github.com/repos/{REPO}/issues/{number}" and
                isinstance(comment.get("user"), dict) and comment["user"].get("login") == login,
                f"{reason}: attestation is not by the queue login on this issue")
        line = f"One-PR publication: {result.job}, freshly created without task label"
        require(isinstance(comment.get("body"), str) and line in comment["body"].splitlines(),
                f"{reason}: missing exact attestation line")

        def timestamp(value):
            require(isinstance(value, str) and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z",
                                                           value), f"{reason}: invalid timestamp")
            try:
                return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
            except ValueError as error:
                raise QueueError(f"{reason}: invalid timestamp") from error

        created = timestamp(issue.get("created_at"))
        attested = timestamp(comment.get("created_at"))
        updated = timestamp(comment.get("updated_at"))
        opened = timestamp(pr.get("createdAt"))
        require(created <= attested <= opened and updated == attested,
                f"{reason}: attestation chronology or edit time is invalid")

        pages = self.data("gh", "api", "--paginate", "--slurp", f"repos/{REPO}/issues/{number}/events?per_page=100")
        require(isinstance(pages, list) and pages and all(isinstance(page, list) for page in pages),
                f"{reason}: unreadable issue event history")
        for page in pages:
            for event in page:
                require(isinstance(event, dict) and isinstance(event.get("event"), str) and event["event"],
                        f"{reason}: malformed issue event")
                require(event["event"] != "renamed", f"{reason}: prior title rename")
                if event["event"] in ("labeled", "unlabeled"):
                    label = event.get("label")
                    require(isinstance(label, dict) and isinstance(label.get("name"), str),
                            f"{reason}: malformed issue label event")
                    require(label["name"] != "task", f"{reason}: prior task label")

    def queue_made(self, head):
        """Starting head of an independently identified queue-made commit with the exact parents and empty remerge
        diff. The asynchronous server update does not identify a result commit and cannot populate this mapping."""
        if head not in self.updates:
            return None
        started, merged_main = self.updates[head]
        parents = self.text("git", "rev-list", "--parents", "-n1", head).split()
        if parents != [head, started, merged_main]:
            return None
        if self.run(["git", "show", "--remerge-diff", "--no-ext-diff", "--no-color", "--format=", head]).stdout.strip():
            return None
        return started

    def coordinator_comment(self, items, issue):
        """True when an `Amended:` item cites a comment on the task's issue whose author is this login."""
        login = self.login()
        for value in items:
            for number, comment_id in COMMENT_URL.findall(value):
                if int(number) != issue:
                    continue
                comment = self.api(f"issues/comments/{comment_id}")
                if (isinstance(comment, dict) and (comment.get("user") or {}).get("login") == login and
                        comment.get("issue_url") == f"https://api.github.com/repos/{REPO}/issues/{issue}"):
                    return True
        return False

    def update_issue_body(self, result, merge_sha):
        """ELZ-544: after a confirmed merge of an amendment, set the task's issue body to the task file at the merge
        commit, read it back and compare its SHA-256 with the merged row. Any failure stops the run."""
        issue, path = result.issue, result.path
        # Sol review, second pass: the repair command is printed only once the merge commit is confirmed on main.
        repair = None
        # The head file's hash, which the merged row must hold; replaced by the merged row's once it is read.
        expected = result.digest or "unknown"
        try:
            # Sol review: the merge commit must be on main before the body is set; GitHub can report a merge of the
            # unchanged head into a base that changed between the last read and the merge call.
            main = self.api("git/ref/heads/main")["object"]["sha"]
            require(valid_sha(main), "Invalid canonical main SHA")
            status = self.api(f"compare/{merge_sha}...{main}").get("status")
            require(status in ("identical", "ahead"), f"the merge commit {merge_sha} is not on main ({status})")
            repair = f"gh issue edit {issue} -R {REPO} --body-file <(git show {merge_sha}:{path})"
            self.text("git", "fetch", "origin", "refs/heads/main:refs/remotes/origin/main")
            data = AMENDMENT.blob(self.git, merge_sha, path)
            _ids, rows = AMENDMENT.jobs_of(AMENDMENT.blob(self.git, merge_sha, PLAN), merge_sha)
            # Pre-review B1: the merged row of the task's own ID, never a row found by its issue number.
            expected = rows[result.job]["issue_body_sha256"]
            require(isinstance(issue, int) and rows[result.job].get("issue") == issue and data is not None,
                    "no task file or issue of the task's own row at the merge commit")
            if not result.new_row:
                # Pre-review note 5: the body goes as a JSON input file, not as one argument (an argument is limited
                # to 128 KiB on Linux, and a task file may hold 65,536 characters of up to four bytes).
                with tempfile.NamedTemporaryFile("w", suffix=".json", encoding="utf-8", delete=False) as handle:
                    json.dump({"body": data.decode("utf-8")}, handle, ensure_ascii=False)
                try:
                    self.text("gh", "api", "-X", "PATCH", f"repos/{REPO}/issues/{issue}", "--input", handle.name)
                finally:
                    os.unlink(handle.name)
            body = self.api(f"issues/{issue}").get("body") or ""
            actual = hashlib.sha256(body.encode()).hexdigest()
            require(actual == expected, f"the body read back has sha256={actual}")
        except (QueueError, AMENDMENT.Refused, OSError, subprocess.TimeoutExpired, KeyError, TypeError, ValueError,
                AttributeError) as error:
            # The one-PR path never sets the body: a failed read-back there is NOT VERIFIED (pre-review pass 3).
            self.emit(f"ELZOO ISSUE BODY {'NOT VERIFIED' if result.new_row else 'NOT UPDATED'} #{issue}: {error}; "
                      + (f"repair: {repair}; expected sha256={expected}; then run python3 scripts/check-roadmap.py "
                         "--live on main" if repair else
                         f"it is not confirmed on main, so edit no issue body; expected sha256={expected}; once the "
                         "merge commit is on main, run python3 scripts/check-roadmap.py --live on main, which names "
                         "the row to set"),
                      flush=True)
            raise StopRun(f"Issue #{issue} body not updated after merge {merge_sha}; the run stops") from error
        # The one-PR path's issue was checked before the merge and is never set: it is only verified here.
        self.emit(f"ELZOO ISSUE BODY {'VERIFIED' if result.new_row else 'UPDATED'} #{issue} sha256={expected}",
                  flush=True)

    @staticmethod
    def same_admission(pr, observed):
        for key in ("number", "state", "isDraft", "isCrossRepository", "baseRefName", "headRefName",
                    "headRefOid", "headRepository", "mergeable", "body", "createdAt"):
            require(observed.get(key) == pr.get(key), f"PR admission changed: {key}; restart queue")

    def canonical_ref(self, name):
        ref = self.api(f"git/ref/heads/{name}")
        require(isinstance(ref, dict) and isinstance(ref.get("object"), dict),
                f"Invalid canonical {name} ref")
        sha = ref["object"].get("sha")
        require(valid_sha(sha), f"Invalid canonical {name} SHA")
        return sha

    def update_branch(self, pr):
        """Conditional asynchronous server update: a matching result lineage does not prove authorship."""
        base = self.fetched_main
        self.check_main_not_frozen_unless_text_only(pr)
        fresh = self.pr(pr["number"], wait=False)
        self.same_admission(pr, fresh)
        require(self.canonical_ref("main") == base, "Main changed before branch update; restart queue")
        branch, head, number = pr["headRefName"], pr["headRefOid"], pr["number"]
        require(self.canonical_ref(branch) == head, "Canonical branch changed before update; restart queue")
        response = self.text("gh", "api", "-X", "PUT", "--include",
                             f"repos/{REPO}/pulls/{number}/update-branch", "-f", f"expected_head_sha={head}")
        headers, sep, body = response.partition("\n\n")
        lines = headers.splitlines()
        require(sep and lines and re.fullmatch(r"HTTP/\S+ 202(?: .*)?", lines[0]),
                "Ambiguous branch update response; restart queue")
        try:
            accepted = json.loads(body)
        except ValueError as error:
            raise QueueError("Ambiguous branch update response; restart queue") from error
        require(isinstance(accepted, dict) and accepted.get("message") == "Updating pull request branch." and
                accepted.get("url") in (f"https://api.github.com/repos/{REPO}/pulls/{number}",
                                       f"https://github.com/repos/{REPO}/pulls/{number}"),
                "Ambiguous branch update response; restart queue")
        end = self.clock() + 60
        updated = self.pr(number, ready=False)
        while updated["headRefOid"] == head:
            self.pause("updated PR head", end)
            updated = self.pr(number, ready=False)
        require(updated["headRefName"] == branch and self.fetch(updated) and self.fetched_main == base,
                "Branch update result does not match its requested base and branch; restart queue")
        new = updated["headRefOid"]
        require(self.text("git", "rev-list", "--parents", "-n1", new).split() == [new, head, base] and
                not self.run(["git", "show", "--remerge-diff", "--no-ext-diff", "--no-color", "--format=", new]).stdout.strip(),
                "Branch update result does not match its requested lineage; restart queue")
        # The response does not identify a result commit. Do not register the observed head in self.updates.

    def last_merge_admission(self, fresh, checked_base, backend, gleam):
        """Final observations after the potentially lengthy checks, before the conditional merge request."""
        self.same_checked_run(backend, lambda run: self.run_matches(run, fresh, backend["workflow_id"]),
                              "Run", "after evidence")
        newer = self.newer_run_of_head(backend, fresh)
        require(newer is None, f"Run {newer} on head {fresh['headRefOid']} is newer than the evidence run "
                               f"{backend['id']}; the push run could decide on it; refusing to merge")
        if gleam is not None:
            self.same_checked_run(gleam, lambda run: self.gleam_matches(run, fresh, gleam["workflow_id"]),
                                  "Gleam run", "after evidence")
            candidates = self.gleam_runs(fresh, gleam["workflow_id"], checked=gleam)
            require(candidates and max(run["id"] for run in candidates) == gleam["id"],
                    "Latest Gleam run does not match the checked run; restart queue")
        final = self.pr(fresh["number"], wait=False)
        self.same_admission(fresh, final)
        require(self.canonical_ref("main") == checked_base,
                "Canonical main changed after evidence; restart queue")

    def process(self, number):
        self.deadline = self.clock() + self.timeout
        self.start()
        workflow_id = self.api(f"actions/workflows/{WORKFLOW}")["id"]
        admitted = None
        for _ in range(10):
            require(self.clock() < self.deadline, "PR deadline exceeded")
            pr = self.pr(number)
            current = self.fetch(pr)
            if pr["headRefOid"] != admitted:
                # Freeze admission is bound to the validated head: classify each new exact head first, before any
                # update or evidence; a text-only change does not read the freeze, any other head does (ELZ-554).
                self.check_main_not_frozen_unless_text_only(pr)
                admitted = pr["headRefOid"]
            if not current:
                self.emit(f"Updating PR #{number} by merging main", flush=True)
                self.update_branch(pr)
                continue
            checked_base = self.fetched_main
            self.amendment(pr)
            run_id = self.adopt_pr_run(pr, workflow_id)
            adopted = run_id is not None
            if run_id is None:
                self.emit(f"No pull_request run for PR #{number} head={pr['headRefOid']} within {self.pr_run_wait} s; "
                          "dispatching a run as the fallback (a dispatch run is not a pull request status)",
                          flush=True)
                run_id = self.dispatch(pr, workflow_id)
            else:
                self.emit(f"Adopted pull_request run {run_id} for PR #{number} head={pr['headRefOid']}", flush=True)
            try:
                try:
                    jobs, mode, backend = self.evidence(run_id, pr, workflow_id)
                except RangeMismatch:
                    if not adopted:
                        raise
                    self.emit(f"Run {run_id} has stale or missing range evidence; dispatching a full run", flush=True)
                    run_id, adopted = self.dispatch(pr, workflow_id), False
                    jobs, mode, backend = self.evidence(run_id, pr, workflow_id, allow_docs_only=False,
                                               allow_piece=False, allow_spike=False)
                if mode == "docs-only" and not self.docs_only_change(pr):
                    # The run passed the short check of its own classification; this queue's own classifier does
                    # not agree (or is unavailable), so only a full run is evidence.
                    self.emit(f"Run {run_id} passed the docs-only check, but the queue does not accept the short check "
                              f"for PR #{number} head={pr['headRefOid']} (its own classification is not "
                              "documentation only, or the push run of the current main is not a completed "
                              "success); dispatching a full run", flush=True)
                    run_id, adopted = self.dispatch(pr, workflow_id), False
                    jobs, mode, backend = self.evidence(run_id, pr, workflow_id, allow_docs_only=False, allow_piece=False, allow_spike=False)
                elif mode == "piece" and not self.piece_only_change(pr):
                    # The run passed the small gate of its own classification; this queue's own classifier does not
                    # agree (or is unavailable), so only a full run is evidence.
                    self.emit(f"Run {run_id} passed the small gate, but the queue does not accept it for PR #{number} "
                              f"head={pr['headRefOid']} (its own classification is not Piece-only); dispatching a "
                              "full run", flush=True)
                    run_id, adopted = self.dispatch(pr, workflow_id), False
                    jobs, mode, backend = self.evidence(run_id, pr, workflow_id, allow_docs_only=False, allow_piece=False, allow_spike=False)
                elif mode == "spike" and not self.spike_only_change(pr, jobs):
                    self.emit(f"Run {run_id} passed the spike gate, but the queue does not accept it "
                              "(its own classification is not spike-only); dispatching a full run", flush=True)
                    run_id, adopted = self.dispatch(pr, workflow_id), False
                    jobs, mode, backend = self.evidence(run_id, pr, workflow_id, allow_docs_only=False,
                                               allow_piece=False, allow_spike=False)
            except (QueueError, KeyError, TypeError, ValueError, AttributeError):
                # The run goes on after the queue stops; name it so that it can be adopted by hand.
                self.emit(f"Stopped while awaiting run {run_id} for PR #{number} head={pr['headRefOid']}: "
                          "inspect that run; the queue adopts it again on the next start", flush=True)
                raise
            if mode in ("piece", "spike"):
                self.check_piece_window()
            self.unchanged_pr(pr)
            required, why = self.gleam_required(pr)
            gleam_job, gleam = self.gleam_evidence(pr) if required else (None, None)
            if not required:
                self.emit(f"Gleam run not required for PR #{number}: {why}", flush=True)
            self.await_required_checks(pr)
            review_wait_expired = self.automated_review(pr)
            fresh = self.unchanged_pr(pr)
            if not self.fetch(fresh):
                self.emit("Main moved during check; updating and validating a new head", flush=True)
                continue
            if self.fetched_main != checked_base:
                self.emit("Main moved during check; validating against the new base", flush=True)
                continue
            require(self.clock() < self.deadline or review_wait_expired, "PR deadline exceeded before merge")
            if mode == "docs-only":
                # Main and the head are unchanged since the first classification (fetch above); classify once more
                # on the fresh refs right before the merge, so that the merge never rests on an older answer.
                require(self.docs_only_change(fresh),
                        f"Docs-only run {run_id} no longer matches the queue's own classification; refusing to merge")
            if mode == "piece":
                # The same for the small gate: classify once more on the fresh refs right before the merge.
                require(self.piece_only_change(fresh),
                        f"Small gate run {run_id} no longer matches the queue's own classification; refusing to merge")
            if mode == "spike":
                require(self.spike_only_change(fresh, jobs),
                        f"Spike run {run_id} no longer matches the queue's own classification; refusing to merge")
            if adopted:
                # The adoption rules held when the run was chosen. A sibling pull request or a retarget that came
                # later could make the run (or the push run that follows the merge) count for another base.
                require(self.sole_pull_request_of_head(fresh) and not self.ever_retargeted(fresh),
                        f"Another pull request for branch {fresh['headRefName']} or a base change appeared after "
                        f"run {run_id} was adopted; refusing to merge on it")
            self.check_main_not_frozen_unless_text_only(fresh)
            if mode in ("piece", "spike"):
                self.check_piece_window()
            # ELZ-544: the amendment check and its requirements once more, on the fresh head and body (read after the
            # evidence) and the comments as they are now.
            amendment = self.amendment(fresh)
            self.resolved_threads(fresh)
            self.check_settings()
            self.last_merge_admission(fresh, checked_base, backend, gleam)
            try:
                self.text("gh", "pr", "merge", str(number), "-R", REPO,
                          "--merge", "--match-head-commit", pr["headRefOid"])
                merged = self.data("gh", "pr", "view", str(number), "-R", REPO,
                                   "--json", "state,headRefOid,mergeCommit")
                merge_sha = (merged.get("mergeCommit") or {}).get("oid")
                require(merged.get("state") == "MERGED" and merged.get("headRefOid") == pr["headRefOid"]
                        and valid_sha(merge_sha), "Merge not confirmed; inspect PR before retrying")
            except (QueueError, KeyError, TypeError, ValueError, AttributeError) as error:
                if amendment.kind != "amendment":
                    raise
                # Pre-review B4: once the merge call of an amendment was issued, GitHub may have merged it; the issue
                # body is then stale, so the run stops before the next pull request.
                self.emit(f"ELZOO ISSUE BODY {'NOT VERIFIED' if amendment.new_row else 'NOT UPDATED'} "
                          f"#{amendment.issue}: the merge of PR #{number} is not "
                          f"confirmed ({error}); "
                          # Sol review, second pass: no body edit is printed before the merge is confirmed on main.
                          "it is not confirmed on main, so edit no issue body; "
                          f"expected sha256={amendment.digest}; once the merge commit is on main, run python3 "
                          "scripts/check-roadmap.py --live on main, which names the row to set", flush=True)
                raise StopRun(f"PR #{number}: merge of an amendment not confirmed ({error}); the run stops") from error
            try:
                self.merged_evidence(number, run_id, pr, merge_sha, mode, jobs, gleam_job, why)
            except (QueueError, KeyError, TypeError, ValueError, AttributeError, OSError) as error:
                if amendment.kind != "amendment":
                    raise
                self.emit(f"ELZOO ISSUE BODY {'NOT VERIFIED' if amendment.new_row else 'NOT UPDATED'} "
                          f"#{amendment.issue}: the evidence of the merge {merge_sha} "
                          f"could not be printed ({error}); "
                          "it is not confirmed on main, so edit no issue body; "
                          f"expected sha256={amendment.digest}; once the merge commit is on main, run python3 "
                          "scripts/check-roadmap.py --live on main, which names the row to set", flush=True)
                raise StopRun(f"PR #{number}: merged as {merge_sha}; the run stops") from error
            if amendment.kind == "amendment":
                self.update_issue_body(amendment, merge_sha)
            return
        raise QueueError("Main/head did not stabilize after 10 passes; inspect before retrying")

    def merged_evidence(self, number, run_id, pr, merge_sha, mode, jobs, gleam_job, why):
        """The evidence lines of a confirmed merge."""
        if gleam_job:
            self.emit(f"ELZOO GLEAM EVIDENCE pr={number} run={gleam_job['run_id']} "
                      f"job={gleam_job['id']} runner={gleam_job['runner_name']} "
                      f"head={pr['headRefOid']}", flush=True)
        else:
            self.emit(f"ELZOO GLEAM GATE not required pr={number} head={pr['headRefOid']} ({why})", flush=True)
        names = (SPLIT_EVIDENCE_JOBS if "check-root-b" in jobs else EVIDENCE_JOBS) + ((PIECE_JOB,) if mode == "piece" else ())
        if ROOT_JOB not in jobs:
            names = tuple(name for name in names if name != ROOT_JOB)
            root_shards = sorted((name for name in jobs if ROOT_SHARD_NAME.fullmatch(name)),
                                 key=lambda name: int(ROOT_SHARD_NAME.fullmatch(name)[1]))
            names += tuple(root_shards) if root_shards else (ROOT_SKIPPED_NAME,)
        names += tuple(sorted((name for name in jobs if AGGREGATE_SHARD_NAME.fullmatch(name)),
                              key=lambda name: int(AGGREGATE_SHARD_NAME.fullmatch(name).group(1))))
        if mode == "spike":
            names += (SPIKE_JOB,)
        job_ids = ",".join(name + ":" + str(jobs[name]["id"]) for name in names)
        self.emit(f"ELZOO MERGE EVIDENCE pr={number} run={run_id} jobs={job_ids} "
                  f"head={pr['headRefOid']} merge={merge_sha}"
                  + (" mode=spike (the full check is the push run on main)" if mode == "spike" else "")
                  + (" mode=docs-only" if mode == "docs-only" else "")
                  + (" mode=piece (small gate; the full check is the push run on main)" if mode == "piece" else ""),
                  flush=True)


def positive_int(value):
    number = int(value)
    if number <= 0:
        raise argparse.ArgumentTypeError("must be positive")
    return number


def default_lock_path():
    """The lock file of this checkout's repository (its common Git directory, shared by its worktrees)."""
    root = str(ROADMAP.parent.parent)
    common = subprocess.run(["git", "-C", root, "rev-parse", "--path-format=absolute", "--git-common-dir"],
                            capture_output=True, text=True, timeout=60)
    if common.returncode != 0 or not common.stdout.strip():
        raise OSError("cannot find the Git directory of the queue's checkout")
    return Path(common.stdout.strip()) / "elzoo-merge-queue.lock"


def main(argv=None, queue=None, lock_path=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prs", type=positive_int, nargs="*", metavar="PR")
    parser.add_argument("--check-settings", action="store_true", help="check repository settings without merging")
    parser.add_argument("--continue-on-failure", action="store_true")
    parser.add_argument("--timeout", type=positive_int, default=10800,
                        help="maximum seconds per PR (default: 10800)")
    args = parser.parse_args(argv)
    if args.check_settings:
        if args.prs or args.continue_on_failure:
            parser.error("--check-settings runs without queue arguments")
        queue = queue or Queue(timeout=args.timeout, emit=lambda text, **kw: print(text, file=sys.stderr, **kw))
        queue.deadline = queue.clock() + queue.timeout
        try:
            queue.check_settings()
        except QueueError as error:
            print(f"Queue settings refused: {error}", file=sys.stderr, flush=True)
            return 1
        print("ELZOO SETTINGS OK", flush=True)
        return 0
    if not args.prs:
        parser.error("provide at least one PR or use --check-settings")
    # Pre-review note 13: one queue run at a time on one repository (a second run between another run's merge and
    # its issue update would pass its start-up check). Runs on other hosts are not covered.
    # The kernel releases the lock when the process ends, also after a crash: the file that stays needs no clearing,
    # and nobody deletes it while a run holds it.
    lock = None
    if lock_path is not None or queue is None:
        try:
            path = lock_path or default_lock_path()
        except (OSError, subprocess.TimeoutExpired) as error:
            print(f"Queue not started: cannot find the lock file of this repository ({error})", file=sys.stderr,
                  flush=True)
            return 1
        try:
            lock = open(path, "a")
        except OSError as error:
            print(f"Queue not started: cannot open the lock file {path} ({error})", file=sys.stderr, flush=True)
            return 1
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            print(f"Queue not started: another queue run holds the lock of this repository ({error})",
                  file=sys.stderr, flush=True)
            lock.close()
            return 1
    queue = queue or Queue(timeout=args.timeout)
    failed = False
    for number in args.prs:
        try:
            queue.process(number)
        except (QueueError, KeyError, TypeError, ValueError, AttributeError) as error:
            print(f"PR #{number} STOPPED: {error}", file=sys.stderr, flush=True)
            failed = True
            if isinstance(error, StopRun) or not args.continue_on_failure:
                break
    if lock is not None:
        lock.close()
    return int(failed)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("Queue interrupted; no further PRs processed. Inspect any dispatched run/merge.", file=sys.stderr)
        sys.exit(130)
