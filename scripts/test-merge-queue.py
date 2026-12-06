#!/usr/bin/env python3
"""Offline coordinator queue controls; all gh/git calls use a stateful fake."""
import contextlib
import copy
import importlib.util
import io
import json
import re
from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("merge_queue", ROOT / "scripts/merge-queue.py")
queue = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(queue)
A, B, M = "a" * 40, "b" * 40, "c" * 40
UPDATE_PREFIX = ["gh", "api", "-X", "PUT", "--include"]
UPDATE_CMD = UPDATE_PREFIX + [f"repos/{queue.REPO}/pulls/79/update-branch", "-f", f"expected_head_sha={A}"]
# ELZ-066, ELZ-069: job fields of a job that a GitHub-hosted runner ran (observed on a real hosted job).
HOSTED_FIELDS = dict(runner_name="GitHub Actions 7", runner_group_name="GitHub Actions", labels=["ubuntu-24.04"])


def step_script_log(name):
    step = (ROOT / ".github/workflows/symbolic-check.yml").read_text().split(f"      - name: {name}\n", 1)[1]
    run = step.split("        run: ", 1)[1]
    if run.startswith("|\n"):
        lines = []
        for line in run[2:].splitlines():
            if not line.startswith("          "):
                break
            lines.append(line[10:])
    else:
        lines = [run.splitlines()[0]]
    stamp = "2026-11-07T13:00:00.0000000Z "
    return (stamp + "##[group]Run " + lines[0] + "\n"
            + "".join(stamp + "\x1b[36;1m" + line + "\x1b[0m\n" for line in lines)
            + stamp + "##[endgroup]\n")


def jobs_text(base):
    """The jobs part of the merge line: the five job IDs of a run whose job base is `base` (position 0 to 4)."""
    names = ("check-plan", "check-root", "check-consumers-db", "check-consumers", "check-hosted")
    return ",".join(f"{name}:{base * 10 + position}" for position, name in enumerate(names))


def merge_line(run, base, head=None, merge=None):
    return f"ELZOO MERGE EVIDENCE pr=79 run={run} jobs={jobs_text(base)} head={head or A} merge={merge or M}"


# ELZ-542: the head's catalogue and shard constants as the fake Git shows them: five ready IDs, one heavy, shard size 2,
# so the queue's own partition is [["c/c"], ["a/a", "d/d"], ["b/b", "e/e"]] (K = 3).
SHARD_CATALOGUE = {"entries": [{"id": i, "status": "ready", "manifest": f"pieces/{i}/piece.json"}
                               for i in ("a/a", "b/b", "c/c", "d/d", "e/e")] + [{"id": "z/z", "status": "planned"}]}
SHARD_CONSTANTS = {"shard_size": 2, "heavy": ["c/c"]}
SHARDS = [["c/c"], ["a/a", "d/d"], ["b/b", "e/e"]]
SHARD_NAMES = tuple(f"check-aggregate ({i}/3)" for i in range(1, 4))


def shard_marker(i, ids=None):
    return f"ELZOO AGGREGATE SHARD PASSED {i}/3 ids={queue.SHARDS.digest(ids or SHARDS[i - 1])}"

ROOT_CONSTANTS = SHARD_CONSTANTS | {"root_shard_size": 2, "root_heavy": ["c/c"]}
ROOT_PATHS = [f"pieces/{piece}/test/spec_test.exs" for shard in SHARDS for piece in shard]
ROOT_PATHS += ["pieces/assembly/run-engine/test/elzoo/run_engine_test.exs",
               "pieces/examples-only/piece/examples/spec_test.exs"]
ROOT_NAMES = tuple(f"check-root ({i}/3)" for i in range(1, 4))


def root_marker(i, dirs=None):
    dirs = [f"pieces/{piece}" for piece in SHARDS[i - 1]] if dirs is None else dirs
    return f"ELZOO ROOT A SHARD PASSED {i}/3 dirs={queue.SHARDS.digest(dirs)}"


class Fake:
    def __init__(self, split=False):
        self.split = split
        if split:
            self.PART_MARKERS = {"check-root": "ELZOO ROOT A SUITE PASSED", "check-root-b": "ELZOO ROOT B SUITE PASSED",
                                 "check-consumers-db": "ELZOO CONSUMERS DB PASSED",
                                 "check-consumers": "ELZOO CONSUMERS PASSED"}
            self.PART_MARKERS.update({name: shard_marker(i) for i, name in enumerate(SHARD_NAMES, 1)})
            # ELZ-542: the evidence unit of a full run: the fixed jobs, then the shard jobs.
            self.NAMES = ("check-plan", "check-root", "check-root-b", "check-consumers-db", "check-consumers",
                          "check-hosted") + SHARD_NAMES
            self.ALL = self.NAMES + ("check-piece", "check-spike", queue.AGGREGATE_SKIPPED_NAME)
        # A legacy head (before ELZ-542) carries no shard constants; a split head does.
        self.shard_files = ({queue.SHARDS.CATALOGUE: json.dumps(SHARD_CATALOGUE),
                             queue.SHARDS.CONSTANTS: json.dumps(SHARD_CONSTANTS)} if split
                            else {queue.SHARDS.CATALOGUE: json.dumps(SHARD_CATALOGUE)})
        self.base_shard_constants = {M: json.dumps(SHARD_CONSTANTS)} if split else {}
        self.fixed_inputs = {}
        self.root_paths = []
        self.root_count_line = 3
        self.shard_count_line = 3      # the K of the plan line
        self.expanded_when_skipped = False  # a skipped shape that lists the expanded shard jobs, all skipped
        self.calls = []
        self.now = 0
        self.messages = []
        self.pr = dict(number=79, state="OPEN", isDraft=False, isCrossRepository=False,
                       baseRefName="main", headRefName="task/ELZ-039", headRefOid=A,
                       headRepository={"nameWithOwner": queue.REPO}, mergeable="MERGEABLE",
                       body="", createdAt="2026-11-09T01:00:00Z")
        self.stale = False
        self.move_main = False
        self.move_head = False
        self.merge_race = False
        self.dispatches = 0
        self.dispatch_args = []
        self.run_ranges = {}
        self.range_by_job_base = {}
        self.pr_runs = None            # None: GitHub started no pull_request run for the exact head
        self.transient_calls = 0
        self.transient_left = 0          # ELZ-058 item 4: the next N read-only gh api calls fail transiently
        self.transient_text = "Get \"https://api.github.com/x\": net/http: TLS handshake timeout"
        self.write_failure = None
        self.pr_run_listing_error = False
        self.pr_run_listing_calls = 0
        self.pr_run_listing_text = "listing failed"
        # ELZ-059: the freeze rule reads the push runs of main and the classification comments on issue #98;
        # the Gleam gate reads the changed paths from Git.
        self.timeline = []             # the timeline events of the pull request (base_ref_changed)
        self.timeline_pages = None     # None: one page that holds self.timeline; else the raw pages
        self.head_prs = [{"number": 79}]  # every pull request (any state) from the head branch
        self.head_prs_pages = None
        self.head_prs_calls = 0
        # ELZ-071: a run can have the docs-only shape (mix check skipped, short check green, its own marker).
        self.docs_runs = set()         # IDs of runs that have the docs-only shape; their jobs have the base ID 400
        self.jobs_changes = {}         # ELZ-073: job name -> changes of that one job (job_changes applies to every executed job)
        self.drop_jobs = set()         # names of jobs that the listing of the attempt leaves out
        self.logs_by_job = {}          # job name -> log text instead of the default log of that job
        self.job_start = "2026-11-09T01:00:10Z"
        self.docs_steps = [{"name": "Classify the change", "conclusion": "success"},
                           {"name": "Docs-only check", "conclusion": "success"}]       # steps of the plan job in a docs-only run
        self.docs_log = "2026-11-09T05:00:00.0000000Z ELZOO DOCS-ONLY CHECK PASSED\n"
        # Small gate: a run can have the piece shape (work jobs skipped, check-piece ran with its own marker).
        self.spike_runs = set()
        self.piece_runs = set()        # IDs of runs that have the piece shape; their jobs have the base ID 500
        self.piece_steps = [{"name": "Classify the change", "conclusion": "success"},
                            {"name": "Classify a Piece change", "conclusion": "success"},
                            {"name": "Docs-only check", "conclusion": "skipped"}]   # steps of the plan job in a piece run
        self.piece_plan_log = ("2026-11-12T05:00:00.0000000Z ELZOO PLAN: run=false skip=false docs_only=false\n"
                               "2026-11-12T05:00:00.0000000Z ELZOO PIECE PLAN: piece=true piece_only=true\n")
        self.piece_log = "2026-11-12T05:00:00.0000000Z " + queue.PIECE_MARKER + "\n"
        # ELZ-071 (review of PR #135): the short check needs a main whose own push run completed with success.
        self.main_head_runs = None     # None: one completed successful push run on the canonical main
        self.main_head_runs_later = None   # from the second listing on, these runs
        self.main_head_hidden = 0      # the listing is empty for this many calls
        self.main_head_calls = 0
        self.main_head_error = False
        self.main_head_raw = None      # a raw body instead of {"workflow_runs": ...}
        self.first_parent_chain = None  # None: canonical main only
        self.covering_runs = None      # SHA -> push runs for the Piece window
        self.raw_diff_calls = []
        self.raw_error = False
        self.raw_output = None         # a raw string instead of the one built from raw_paths
        self.raw_paths = None          # None: the same paths as diff_paths
        self.raw_paths_by_head = None  # ELZ-554: {head SHA: paths} for a diff of that exact head
        self.raw_paths_by_ref = None   # ELZ-554: paths for a diff that names the tracking ref instead of the head SHA
        self.raw_paths_later = None    # from the third raw diff on (the second class check), these paths
        self.raw_entries = None        # full entries (old_mode, new_mode, status, path) instead of paths
        self.backend_selected_id = None
        self.backend_listing_changes = {}
        self.extra_head_runs = []      # more runs of the backend workflow on the head, as the unfiltered listing shows them
        self.head_run_pages = None     # raw pages for that listing (malformed bodies)
        self.head_prs_later = None     # from the second listing on, the listing shows these pull requests
        self.timeline_calls = 0
        self.timeline_later = None     # from the second timeline read on, the timeline shows these events
        self.main_runs = None          # None: one green push run of main
        self.main_listing_error = False
        self.login = "queue-user"
        self.comments = []
        self.comments_error = False
        self.diff_paths = ["spikes/gleam_ui/src/gleam_ui.gleam"]  # default: a Gleam path, so the Gleam run is required
        self.diff_error = False
        self.diff_calls = []
        self.pr_run_hidden_calls = 0   # the pull_request run is listed only after this many listings
        self.main_calls = 0
        self.main_red_from_call = 0    # from this call on, the latest push run of main is red
        self.other_job_changes = None  # a second backend job, as a change of the first (ELZ-069: any second job is refused)
        self.merged = False
        self.run_changes = {}
        self.discovery_changes = {}
        self.job_changes = {}
        self.steps = [{"name": "Run mix check", "conclusion": "success"}]
        self.log = None                # a log text for every job instead of the default logs
        self.old_run = False
        self.ambiguous = False
        self.rerun = False
        self.reads = 0
        self.api_error = False
        self.suppress_new_run = False
        self.duplicate_job = False
        self.unconfirmed_merge = False
        # Sol review: what GitHub's compare of the merge commit with main answers ("ahead": main contains it).
        self.compare_status = "ahead"
        self.gleam_missing = False
        self.gleam_changes = {}
        self.gleam_job_changes = {}
        self.gleam_other_changes = None  # a second Gleam job, as a change of the first
        self.canonical_main = M
        self.gleam_reads = 0
        self.gleam_rerun = False
        # ELZ-368: the required checks of main (as GitHub lists them on the branch) and the check runs of the head.
        self.protection = {"enabled": True, "required_status_checks": {
            "checks": [{"app_id": 15368, "context": "check-hosted"}, {"app_id": 15368, "context": "gleam-hosted"}],
            "contexts": ["check-hosted", "gleam-hosted"], "enforcement_level": "non_admins"}}
        self.settings = {
            "required_status_checks": {
                "strict": False,
                "checks": copy.deepcopy(self.protection["required_status_checks"]["checks"]),
                "contexts": ["check-hosted", "gleam-hosted"],
            },
            "enforce_admins": {"enabled": True},
            "restrictions": {"users": [{"login": "queue-user"}], "teams": [], "apps": []},
            "allow_force_pushes": {"enabled": False},
            "allow_deletions": {"enabled": False},
        }
        self.approval_policy = {"approval_policy": "all_external_contributors"}
        self.settings_errors = {}
        self.settings_reads = 0
        self.settings_later = None
        self.branch = None             # None: the main branch with self.protection; else the raw body
        self.check_runs = {}           # name -> listings; the n-th listing of a name shows the n-th, the last repeats
        self.check_run_pages = None    # raw pages instead
        self.check_run_calls = []      # the name of each check run listing
        # ELZ-544: the start-up live check, the amendment check's Git, the review comments of the pull request, the
        # cited issue comments, the issue bodies and the parents of a head made by update-branch.
        self.live_code = 0             # exit code of check-roadmap.py --live
        self.live_stderr = "ROADMAP CHECK FAILED: ELZ-100: live task changed; reconcile"
        self.issue_pages = [[]]        # the issue listing that names the stale rows
        self.real_repo = None          # a scratch repository whose Git answers the amendment check
        self.sha_map = {}              # fake SHA -> SHA of the scratch repository
        self.git_calls = []
        self.auto_review = True
        self.comment_reads = 0
        self.status_pages = {}
        self.status_reads = []
        self.thread_pages = [self.thread_page([])]
        self.pr_comments = []          # comments of the pull request (review records)
        self.issue_comments = {}       # comment ID -> comment
        self.issue_bodies = {}         # issue number -> body
        self.patches = []              # (issue, body) of each PATCH
        self.readback_body = None      # a body that the read-back shows instead of the patched one
        self.patch_error = False
        self.merge_oid = M             # the merge commit that GitHub reports
        self.checkout_head = None      # None: the queue's checkout is at the canonical main
        self.checkout_dirty = ""       # the porcelain status of the queue's checkout
        self.checkout_repo = None      # a real repository that stands for the queue's checkout
        self.update_race = False
        self.update_error = None
        self.update_response = None
        self.remote_head = None
        self.remote_missing = False
        self.gleam_end_changes = {}
        self.update_head = B
        self.update_parents = None
        self.gleam_later_runs = None
        self.gleam_listing_reads = 0
        self.issue_event_pages = {}
        self.issue_event_error = False
        self.issue_objects = {}        # issue number -> the issue as the API returns it (one-PR path)

    @staticmethod
    def status(state="success", login="devin-ai-integration[bot]"):
        return {"state": state, "context": "Devin Review", "creator": {"login": login}}

    @staticmethod
    def thread_page(nodes, more=False):
        return {"data": {"repository": {"pullRequest": {"reviewThreads": {
            "nodes": nodes, "pageInfo": {"hasNextPage": more, "endCursor": "next" if more else None}
        }}}}}

    def review_comments(self):
        if self.auto_review and not self.pr_comments:
            return [{"user": {"login": "reviewer"}, "author_association": "MEMBER",
                     "body": "Reviewer: role; model\nReviewed: " + self.pr["headRefOid"] +
                     "\nFindings: none\nTests: exit 0\nVerdict: no blocker open"}]
        return self.pr_comments

    def activate_root_matrix(self):
        self.shard_files[queue.AGGREGATE_CONSTANTS] = json.dumps(ROOT_CONSTANTS)
        self.root_paths = ROOT_PATHS
        self.NAMES = tuple(name for name in self.NAMES if name != "check-root") + ROOT_NAMES
        self.ALL = tuple(name for name in self.ALL if name != "check-root") + ROOT_NAMES + (queue.ROOT_SKIPPED_NAME,)
        del self.PART_MARKERS["check-root"]
        self.PART_MARKERS.update({name: root_marker(i) for i, name in enumerate(ROOT_NAMES, 1)})

    def check_run(self, run_id, name, status="completed", conclusion="success", **changes):
        run = dict(id=run_id, name=name, head_sha=self.pr["headRefOid"], status=status,
                   conclusion=conclusion if status == "completed" else None, app={"id": 15368})
        run.update(changes)
        return run

    def main_head_run(self, run_id=9000, **changes):
        run = dict(id=run_id, event="push", head_branch="main", head_sha=self.canonical_main, status="completed",
                   conclusion="success", path=".github/workflows/symbolic-check.yml")
        run.update(changes)
        return run

    def pr_run_ids(self):
        """IDs of the listed runs that really are the same-repository pull_request run of the exact head."""
        return {run["id"] for run in (self.pr_runs or []) if isinstance(run, dict) and isinstance(run.get("id"), int)
                and run.get("event") == "pull_request" and run.get("head_sha") == self.pr["headRefOid"]
                and run.get("head_branch") == self.pr["headRefName"] and run.get("workflow_id") == 10
                and run.get("path") == ".github/workflows/symbolic-check.yml"
                and isinstance(run.get("head_repository"), dict) and run["head_repository"].get("full_name") == queue.REPO
                and any(isinstance(item, dict) and item.get("number") == self.pr["number"]
                        and isinstance(item.get("base"), dict) and item["base"].get("ref") == "main"
                        and isinstance(item["base"].get("repo"), dict)
                        and item["base"]["repo"].get("url") == f"https://api.github.com/repos/{queue.REPO}"
                        for item in (run.get("pull_requests") if isinstance(run.get("pull_requests"), list) else []))}

    def adopted(self):
        ids = sorted(self.pr_run_ids())
        return ids[-1] if ids else None

    def main_push_runs(self):
        if self.main_runs is not None:
            return self.main_runs
        return [dict(id=9000, event="push", head_branch="main", status="completed", conclusion="success",
                     path=".github/workflows/symbolic-check.yml")]

    def run_data(self, run_id):
        if run_id in self.pr_run_ids():
            return self.pr_run(run_id, status="completed", conclusion="success", run_attempt=1)
        return dict(id=run_id, workflow_id=10, path=".github/workflows/symbolic-check.yml",
                    event="workflow_dispatch", head_branch=self.pr["headRefName"],
                    head_sha=self.pr["headRefOid"], status="completed", conclusion="success",
                    run_attempt=1, run_started_at="2026-11-09T01:00:05Z")

    def pr_run(self, run_id, **changes):
        run = dict(id=run_id, workflow_id=10, path=".github/workflows/symbolic-check.yml",
                   event="pull_request", head_branch=self.pr["headRefName"],
                   head_sha=self.pr["headRefOid"], status="in_progress", conclusion=None, run_attempt=1,
                   head_repository={"full_name": queue.REPO}, created_at="2026-11-09T01:00:00Z",
                   run_started_at="2026-11-09T01:00:05Z",
                   pull_requests=[{"number": self.pr["number"],
                                   "base": {"ref": "main", "repo": {"url": f"https://api.github.com/repos/{queue.REPO}"}}}])
        run.update(changes)
        return run

    def gleam_run(self):
        result = dict(id=501, workflow_id=20, path=".github/workflows/symbolic-gleam.yml",
                      event="pull_request", head_branch=self.pr["headRefName"],
                      head_sha=self.pr["headRefOid"], status="completed", conclusion="success",
                      run_attempt=1, run_started_at="2026-11-09T01:00:05Z")
        result.update(self.gleam_changes)
        return result

    # ELZ-073: one run has five jobs. Job IDs are base * 10 + position (check-plan 0, check-root 1,
    # check-consumers-db 2, check-consumers 3, check-hosted 4); the base is 400 for a docs-only run,
    # else 200 + the number of dispatches (so the adopted run has base 200).
    NAMES = ("check-plan", "check-root", "check-consumers-db", "check-consumers", "check-hosted")
    # Small gate: the sixth job (position 5) is listed in every run; it is skipped unless the run has the piece shape.
    ALL = NAMES + ("check-piece",)
    PART_MARKERS = {"check-root": "ELZOO ROOT SUITE PASSED", "check-consumers-db": "ELZOO CONSUMERS DB PASSED",
                    "check-consumers": "ELZOO CONSUMERS PASSED"}

    def job_base(self, read_run):
        if read_run in self.spike_runs:
            return 600
        if read_run in self.piece_runs:
            return 500
        return 400 if read_run in self.docs_runs else 200 + self.dispatches

    def job_id(self, base, name):
        return base * (100 if self.split else 10) + self.ALL.index(name)

    def backend_jobs(self, read_run):
        piece = read_run in self.piece_runs
        spike = read_run in self.spike_runs
        docs = read_run in self.docs_runs or piece or spike
        base = self.job_base(read_run)
        self.range_by_job_base[base] = self.run_ranges.setdefault(read_run, (self.canonical_main, self.pr["headRefOid"]))
        run_id = read_run if docs else 100 + self.dispatches if self.dispatches else self.adopted()
        gate = {"name": "Verify the GitHub-hosted runner", "conclusion": "success"}
        plan_steps = (list(self.piece_steps) if piece else list(self.docs_steps) if docs else
                      [{"name": "Classify the change", "conclusion": "success"},
                       {"name": "Docs-only check", "conclusion": "skipped"}])
        plan_steps.append({"name": "Check pull request whitespace", "conclusion": "success"})
        if spike:
            plan_steps = [{"name": "Classify the change", "conclusion": "success"},
                          {"name": "Classify a spike change", "conclusion": "success"},
                          {"name": "Docs-only check", "conclusion": "skipped"},
                          {"name": "Check pull request whitespace", "conclusion": "success"}]
        jobs = []
        for name in self.ALL:
            if name in self.drop_jobs:
                continue
            # ELZ-542: GitHub expands the aggregate matrix only when the work jobs run; otherwise it lists the one
            # unexpanded job, skipped.
            if name in SHARD_NAMES + ROOT_NAMES and docs and not self.expanded_when_skipped:
                continue
            if name in (queue.AGGREGATE_SKIPPED_NAME, queue.ROOT_SKIPPED_NAME) and (not docs or self.expanded_when_skipped):
                continue
            skipped = ((docs and name in self.PART_MARKERS) or name in (queue.AGGREGATE_SKIPPED_NAME, queue.ROOT_SKIPPED_NAME)
                       or (name == "check-piece" and not piece)
                       or (name == "check-spike" and not spike))
            steps = ([] if skipped else
                     [gate] + (plan_steps if name == "check-plan" else
                               [{"name": "Require every job", "conclusion": "success"}] if name == "check-hosted" else
                               [{"name": "Run the small gate", "conclusion": "success"}] if name == "check-piece" else
                               [{"name": "Check the Ash spike", "conclusion": "success"},
                                {"name": "Record the spike check", "conclusion": "success"}] if name == "check-spike" else
                               list(self.steps)))
            job = dict(id=self.job_id(base, name), run_id=run_id, name=name, head_sha=self.pr["headRefOid"],
                       status="completed", conclusion="skipped" if skipped else "success", **HOSTED_FIELDS,
                       started_at=self.job_start, steps=steps)
            if not skipped:
                job.update(self.job_changes)
            job.update(self.jobs_changes.get(name, {}))
            if name == "check-plan" and not any(item.get("name") == "Check pull request whitespace" for item in job["steps"]):
                job["steps"] = job["steps"] + [{"name": "Check pull request whitespace", "conclusion": "success"}]
            jobs.append(job)
        if self.other_job_changes is not None:
            jobs.append(dict(jobs[0], id=998, **self.other_job_changes))
        if self.duplicate_job:
            jobs.append(dict(jobs[1], id=999))
        return jobs

    def job_log(self, job_id):
        base, position = divmod(job_id, 100 if self.split else 10)
        output = self.raw_job_log(job_id)
        if self.ALL[position] == "check-plan":
            first, second = self.range_by_job_base.get(base, (self.canonical_main, self.pr["headRefOid"]))
            if "ELZOO PR RANGE base=" in output:
                return output
            output += f"\n2026-11-07T13:00:00.0000000Z ELZOO PR RANGE base={first} head={second}\n"
        return output

    def raw_job_log(self, job_id):
        base, position = divmod(job_id, 100 if self.split else 10)
        name = self.ALL[position]
        if name in self.logs_by_job:
            return self.logs_by_job[name]
        if self.log is not None:
            return self.log
        stamp = "2026-11-07T13:00:00.0000000Z "
        # ELZ-542: the plan job of a split run prints the count of aggregate shards in every shape.
        count = stamp + f"ELZOO AGGREGATE PLAN: shards={self.shard_count_line}\n" if self.split else ""
        if self.root_paths:
            count += stamp + f"ELZOO ROOT A PLAN: shards={self.root_count_line}\n"
        if base == 600:
            return {"check-plan": step_script_log("Plan the work jobs") + stamp + "ELZOO PLAN: run=false skip=false docs_only=false\n"
                    + stamp + "ELZOO SPIKE PLAN: spike=true spike_only=true\n" + count,
                    "check-spike": step_script_log("Record the spike check") + stamp + queue.SPIKE_MARKER + "\n",
                    "check-hosted": step_script_log("Require every job")}.get(name, "")
        if base == 500:   # a small gate run
            return {"check-plan": self.piece_plan_log + count, "check-piece": self.piece_log}.get(name, "")
        if base == 400:   # a docs-only run
            return (self.docs_log + stamp + "ELZOO PLAN: run=false skip=false docs_only=true\n" + count
                    if name == "check-plan" else "")
        if name == "check-plan":
            return stamp + "ELZOO PLAN: run=true skip=false docs_only=false\n" + count
        if name == "check-hosted":
            return stamp + "ELZOO CHECK PASSED\n"
        return stamp + self.PART_MARKERS[name] + "\n"

    def execute(self, argv, allowed=(0,)):
        self.calls.append(argv)
        out, code = "", 0
        if argv[:3] == ["gh", "pr", "view"]:
            out = copy.deepcopy(self.pr)
            if self.merged and not self.unconfirmed_merge:
                out.update(state="MERGED", mergeCommit={"oid": self.merge_oid})
        elif argv[:3] == ["gh", "pr", "update-branch"]:
            raise AssertionError("Unconditional branch update forbidden")
        elif argv[:3] == ["gh", "pr", "merge"]:
            if self.merge_race:
                raise queue.QueueError("head changed: match-head-commit refused")
            self.merged = True
        elif argv[:3] == ["gh", "workflow", "run"]:
            self.dispatches += 1
            self.dispatch_args.append(argv)
        elif argv[:2] == ["git", "diff"] and "--raw" in argv:
            self.raw_diff_calls.append(argv)
            if self.raw_error:
                raise queue.QueueError("git diff failed")
            paths = self.raw_paths if self.raw_paths is not None else self.diff_paths
            if self.raw_paths_by_head is not None and argv[-2].split("...")[-1] in self.raw_paths_by_head:
                paths = self.raw_paths_by_head[argv[-2].split("...")[-1]]
            if self.raw_paths_by_ref is not None and "...refs/remotes/" in argv[-2]:
                paths = self.raw_paths_by_ref     # the tree that a moved tracking ref would name
            # ELZ-554: the first raw diff is the text-only classification before the first freeze read, the second the
            # class check after the evidence, the third the class check right before the merge.
            if self.raw_paths_later is not None and len(self.raw_diff_calls) >= 3:
                paths = self.raw_paths_later
            entries = self.raw_entries if self.raw_entries is not None else [("100644", "100644", "M", p) for p in paths]
            out = self.raw_output if self.raw_output is not None else "".join(
                f":{o} {n} {'a' * 40} {'b' * 40} {st}\x00{path}\x00" for o, n, st, path in entries)
        elif argv[:2] == ["git", "diff"]:
            self.diff_calls.append(argv)
            if self.diff_error:
                raise queue.QueueError("git diff failed")
            out = "".join(path + "\x00" for path in self.diff_paths)
        elif argv[:2] == ["git", "fetch"]:
            pass
        elif argv[:2] == ["git", "-C"] and self.checkout_repo is not None:
            # ELZ-544 pre-review (Carbon B8): the queue's own checkout is a real repository.
            out = self.real_git_text(argv[3:], cwd=self.checkout_repo)
        elif argv[:2] == ["git", "-C"] and argv[3:] == ["rev-parse", "HEAD"]:
            out = self.checkout_head or self.canonical_main
        elif argv[:2] == ["git", "-C"] and argv[3:5] == ["status", "--porcelain"]:
            out = self.checkout_dirty
        elif argv[:2] == ["python3", str(queue.ROADMAP)]:
            code = self.live_code if self.checkout_repo is None else self.live_of_checkout()
            if code:
                return subprocess.CompletedProcess(argv, code, "", self.live_stderr)
        elif argv[:4] == ["git", "rev-list", "--parents", "-n1"]:
            out = self.real_git_text(argv[1:]) if self.real_repo is not None else (
                self.update_parents or f"{argv[-1]} {A} {self.canonical_main}")
        elif argv[:3] == ["git", "show", "--remerge-diff"]:
            out = self.real_git_text(argv[1:]) if self.real_repo is not None else ""
        elif argv[:3] == ["git", "ls-tree", "--name-only"]:
            rev = argv[3]
            out = argv[-1] if (argv[-1] in self.shard_files if rev == self.pr["headRefOid"]
                               else rev in self.base_shard_constants) else ""
        elif argv[:5] == ["git", "ls-tree", "-r", "-z", "--name-only"]:
            out = "\0".join(self.root_paths)
        elif argv[:3] == ["git", "ls-tree", "-r"]:
            entries = ((path, self.fixed_inputs.get((argv[3], path), "f" * 40)) for path in argv[5:])
            out = "\n".join(f"100644 blob {oid}\t{path}" for path, oid in entries if oid)
        elif argv[:2] == ["git", "show"]:
            head, path = argv[2].split(":", 1)
            if head != self.pr["headRefOid"] and path == queue.AGGREGATE_CONSTANTS:
                out = self.base_shard_constants[head]
            elif head == self.pr["headRefOid"] and path in self.shard_files:
                out = self.shard_files[path]
            else:
                raise queue.QueueError(f"git show {argv[2]} failed")
        elif argv[:3] == ["git", "rev-list", "--first-parent"]:
            out = "\n".join(self.first_parent_chain or [self.canonical_main])
        elif argv == ["git", "rev-parse", "HEAD"]:
            out = self.checkout_head or self.canonical_main
        elif argv[:2] == ["git", "rev-parse"]:
            out = M if argv[-1].endswith("/main") else self.pr["headRefOid"]
        elif argv[:2] == ["git", "merge-base"]:
            code = int(self.stale)
        elif argv[:2] == ["gh", "api"]:
            if self.api_error:
                raise queue.QueueError("API unavailable")
            if self.transient_left > 0 and "-X" not in argv:
                self.transient_left -= 1
                self.transient_calls += 1
                raise queue.QueueError(f"gh api exited 1: {self.transient_text}")
            path = argv[-1]
            if argv[:5] == UPDATE_PREFIX:
                if self.update_error:
                    raise queue.QueueError(self.update_error)
                if self.update_race:
                    self.remote_head = "d" * 40
                    self.pr["headRefOid"] = self.remote_head
                expected = next((arg.split("=", 1)[1] for arg in argv if arg.startswith("expected_head_sha=")), None)
                if expected is not None and expected != (self.remote_head or self.pr["headRefOid"]):
                    raise queue.QueueError("HTTP 422: expected head changed")
                self.pr["headRefOid"] = self.update_head
                self.remote_head = self.update_head
                self.stale = False
                out = self.update_response if self.update_response is not None else (
                    "HTTP/2 202 Accepted\n\n" + json.dumps({
                        "message": "Updating pull request branch.",
                        "url": f"https://api.github.com/repos/{queue.REPO}/pulls/{self.pr['number']}"
                    }))
            elif argv[2:4] == ["-X", "POST"]:
                raise AssertionError(f"The queue must not write through gh api: {argv}")
            elif argv[2:4] == ["-X", "PATCH"]:
                self.require_merged_before_patch()
                if self.patch_error:
                    raise queue.QueueError("gh api exited 1: HTTP 502")
                number = int(argv[4].rsplit("/", 1)[1])
                self.require_body_field(argv)
                body = json.loads(Path(argv[6]).read_text(encoding="utf-8"))["body"]
                self.patches.append((number, body))
                self.issue_bodies[number] = body
            elif path.startswith(f"repos/{queue.REPO}/compare/"):
                out = {"status": self.compare_status}
            elif path.startswith(f"repos/{queue.REPO}/issues?state=all"):
                out = self.issue_pages
            elif re.search(r"/issues/[0-9]+/events\?per_page=", path):
                if self.issue_event_error:
                    raise queue.QueueError("issue event history unavailable")
                number = int(path.split("/")[-2])
                pages = self.issue_event_pages.get(number, [[]])
                out = pages if "--paginate" in argv else pages[:1]
            elif "/issues/comments/" in path:
                out = self.issue_comments.get(int(path.rsplit("/", 1)[1]), {})
            elif re.search(r"/issues/(?!98/)[0-9]+/comments\?per_page=", path):
                self.comment_reads += 1
                out = [self.review_comments()]
            elif "/statuses?per_page=" in path:
                head = path.split("/")[-2]
                self.status_reads.append(head)
                out = self.status_pages.get(head, [[self.status()]])
            elif argv[2] == "graphql":
                out = self.thread_pages if "--paginate" in argv else self.thread_pages[:1]
            elif path.split("/")[-2:-1] == ["issues"] and path.rsplit("/", 1)[1].isdigit() and \
                    int(path.rsplit("/", 1)[1]) in self.issue_objects:
                out = self.issue_objects[int(path.rsplit("/", 1)[1])]
            elif path.split("/")[-2:-1] == ["issues"] and path.rsplit("/", 1)[1].isdigit():
                number = int(path.rsplit("/", 1)[1])
                body = self.readback_body if self.readback_body is not None else self.issue_bodies.get(number, "")
                out = {"number": number, "body": body}
            elif argv[2:4] == ["user", "--jq"]:
                if "user" in self.settings_errors:
                    raise queue.QueueError(self.settings_errors["user"])
                out = self.login
            elif "/workflows/symbolic-check.yml/runs?" in path and "head_sha=" in path and "event=" not in path:
                runs = [r for r in (self.pr_runs or []) if isinstance(r, dict)]
                if self.dispatches:
                    # The queue dispatches after it found no adoptable run, so GitHub gave every earlier run a lower
                    # ID than the dispatch run (the fixtures use large IDs for readability).
                    runs = [dict(r, id=r["id"] // 10) if isinstance(r.get("id"), int) else r for r in runs]
                    runs.append(self.run_data(100 + self.dispatches))
                # The final list normally observes the completed selected detail, not its initial in-progress
                # adoption fixture. A test may independently alter just the listing's selected observation.
                runs = [dict(self.run_data(run["id"]), **self.run_changes)
                        if run.get("id") == self.backend_selected_id else run for run in runs]
                runs = [dict(run, **self.backend_listing_changes)
                        if run.get("id") == self.backend_selected_id else run for run in runs]
                out = self.head_run_pages if self.head_run_pages is not None else [
                    {"workflow_runs": runs + self.extra_head_runs}]
            elif "/pulls?head=" in path:
                self.head_prs_calls += 1
                out = self.head_prs_pages if self.head_prs_pages is not None else [self.head_prs]
                if self.head_prs_later is not None and self.head_prs_calls >= 2:
                    out = [self.head_prs_later]
            elif "/issues/79/timeline" in path:
                self.timeline_calls += 1
                out = self.timeline_pages if self.timeline_pages is not None else [self.timeline]
                if self.timeline_later is not None and self.timeline_calls >= 2:
                    out = [self.timeline_later]
            elif "/issues/98/comments" in path:
                if self.comments_error:
                    raise queue.QueueError("gh api exited 1: comments failed")
                out = [self.comments]
            elif "/workflows/symbolic-check.yml/runs?" in path and "event=push" in path and "head_sha=" in path:
                self.main_head_calls += 1
                if self.main_head_error:
                    raise queue.QueueError("gh api exited 1: main head listing failed")
                runs = self.main_head_runs if self.main_head_runs is not None else [self.main_head_run()]
                if self.main_head_runs_later is not None and self.main_head_calls >= 2:
                    runs = self.main_head_runs_later
                if self.main_head_calls <= self.main_head_hidden:
                    runs = []
                if self.covering_runs is not None:
                    runs = self.covering_runs.get(path.split("head_sha=")[1].split("&")[0], [])
                out = self.main_head_raw if self.main_head_raw is not None else {"workflow_runs": runs}
            elif "/workflows/symbolic-check.yml/runs?" in path and "event=push" in path:
                if self.main_listing_error:
                    raise queue.QueueError("gh api exited 1: main listing failed")
                self.main_calls += 1
                runs = self.main_push_runs()
                if self.main_red_from_call and self.main_calls >= self.main_red_from_call:
                    runs = [dict(runs[0], id=9100, conclusion="failure")]
                out = {"workflow_runs": runs}
            elif "/workflows/symbolic-check.yml/runs?" in path and "event=pull_request" in path:
                self.pr_run_listing_calls += 1
                if self.pr_run_listing_error:
                    raise queue.QueueError(f"gh api exited 1: {self.pr_run_listing_text}")
                runs = [] if self.pr_runs is None or self.pr_run_listing_calls <= self.pr_run_hidden_calls else self.pr_runs
                out = [{"workflow_runs": runs}]  # malformed bodies are passed through as they are
            elif path.endswith("git/ref/heads/main"):
                out = {"object": {"sha": self.canonical_main}}
            elif "/git/ref/heads/task/" in path:
                if self.remote_missing:
                    raise queue.QueueError("HTTP 404: branch missing")
                out = {"object": {"sha": self.remote_head or self.pr["headRefOid"]}}
            elif path.endswith("/branches/main/protection"):
                self.settings_reads += 1
                if "protection" in self.settings_errors:
                    raise queue.QueueError(self.settings_errors["protection"])
                out = self.settings_later if self.settings_reads > 1 and self.settings_later is not None else self.settings
            elif path.endswith("/actions/permissions/fork-pr-contributor-approval"):
                if "approval" in self.settings_errors:
                    raise queue.QueueError(self.settings_errors["approval"])
                out = self.approval_policy
            elif path.endswith("/branches/main"):
                out = self.branch if self.branch is not None else {"name": "main", "protected": True,
                                                                    "protection": self.protection}
            elif "/check-runs?" in path:
                name = path.split("check_name=")[1].split("&")[0]
                self.check_run_calls.append(name)
                listings = self.check_runs.get(name) or [[self.check_run(700, name)]]
                runs = listings[min(self.check_run_calls.count(name), len(listings)) - 1]
                out = self.check_run_pages if self.check_run_pages is not None else [
                    {"total_count": len(runs), "check_runs": runs}]
            elif "/workflows/symbolic-gleam.yml/runs?" in path:
                self.gleam_listing_reads += 1
                out = [{"workflow_runs": [] if self.gleam_missing else
                        ([self.gleam_run()] if self.gleam_later_runs is None or self.gleam_listing_reads == 1
                         else self.gleam_later_runs)}]
            elif path.endswith("/workflows/symbolic-gleam.yml"):
                out = {"id": 20}
            elif "/actions/runs/501/attempts/" in path:
                job = dict(id=601, run_id=501, name="gleam-hosted", head_sha=self.pr["headRefOid"],
                           status="completed", conclusion="success", started_at="2026-11-09T01:00:10Z", **HOSTED_FIELDS,
                           steps=[{"name": "Verify the GitHub-hosted runner", "conclusion": "success"},
                                  {"name": "Run ./scripts/check.sh", "conclusion": "success"}])
                job.update(self.gleam_job_changes)
                jobs = [job]
                if self.gleam_other_changes is not None:
                    jobs.append(dict(job, id=602, **self.gleam_other_changes))
                out = [{"jobs": jobs}]
            elif path.endswith("/actions/runs/501"):
                self.gleam_reads += 1
                out = self.gleam_run()
                if self.gleam_reads == 2:
                    out.update(self.gleam_end_changes)
                    if self.gleam_rerun:
                        out["run_attempt"] = 2
            elif "/workflows/" in path and "/runs?" not in path:
                out = {"id": 10}
            elif "/workflows/" in path and "/runs?" in path:
                runs = [self.run_data(99)] if self.old_run else []
                if self.dispatches and not self.suppress_new_run:
                    run = self.run_data(100 + self.dispatches)
                    run.update(self.discovery_changes)
                    runs.append(run)
                    if self.ambiguous:
                        runs.append(dict(run, id=900))
                out = [{"workflow_runs": runs}]
            elif "/attempts/" in path:
                out = [{"jobs": self.backend_jobs(int(path.split("/actions/runs/")[1].split("/")[0]))}]
            elif path.endswith("/logs"):
                out = self.job_log(int(path.rsplit("/", 2)[1]))
            elif "/runs/" in path:
                self.reads += 1
                self.backend_selected_id = int(path.rsplit("/", 1)[1])
                out = self.run_data(self.backend_selected_id)
                out.update(self.run_changes)
                if self.reads == 2:
                    if self.rerun:
                        out["run_attempt"] = 2
                    if self.move_main:
                        self.stale = True
                        self.move_main = False
                    if self.move_head:
                        self.pr["headRefOid"] = B
        else:
            raise AssertionError(f"Unexpected command {argv}")
        if code not in allowed:
            raise queue.QueueError(f"fake command failed: {argv}")
        return subprocess.CompletedProcess(argv, code, json.dumps(out) if not isinstance(out, str) else out, "")

    def sleep(self, seconds):
        self.now += seconds

    def require_merged_before_patch(self):
        if not self.merged:
            raise AssertionError("PATCH of an issue body before the merge")

    @staticmethod
    def require_body_field(argv):
        if argv[5] != "--input" or len(argv) != 7 or set(json.loads(Path(argv[6]).read_text())) != {"body"}:
            raise AssertionError(f"Unexpected PATCH form: {argv[:6]}")

    def make_queue(self, timeout=30, pr_run_wait=0):
        return queue.Queue(run=self.execute, sleep=self.sleep, clock=lambda: self.now,
                           timeout=timeout, poll=15, emit=lambda text, **_: self.messages.append(text),
                           pr_run_wait=pr_run_wait, git=self.git)

    def git(self, args):
        """ELZ-544: the amendment check's Git. Without a scratch repository the change has no path (no amendment);
        with one, every fake SHA is replaced by its scratch SHA and real Git answers."""
        self.git_calls.append(args)
        if self.real_repo is None:
            if args[0] == "merge-base":
                return (M + "\n").encode()
            return b""
        mapped = []
        for arg in args:
            for fake, real in self.sha_map.items():
                arg = arg.replace(fake, real)
            mapped.append(arg)
        result = subprocess.run(["git", *mapped], cwd=self.real_repo, capture_output=True)
        if result.returncode != 0:
            raise queue.AMENDMENT.Refused(f"git {mapped[0]} failed")
        out = result.stdout
        for fake, real in self.sha_map.items():
            out = out.replace(real.encode(), fake.encode())
        return out

    def real_git_text(self, args, cwd=None):
        """Real Git in a scratch repository, with each fake SHA mapped to its scratch SHA and back."""
        mapped = []
        for arg in args:
            for fake, real in self.sha_map.items():
                arg = arg.replace(fake, real)
            mapped.append(arg)
        result = subprocess.run(["git", *mapped], cwd=cwd or self.real_repo, capture_output=True, text=True)
        if result.returncode != 0:
            raise queue.QueueError(f"git {mapped[0]} exited {result.returncode}: {result.stderr.strip()}")
        out = result.stdout
        for fake, real in self.sha_map.items():
            out = out.replace(real, fake)
        return out

    def live_of_checkout(self):
        """check-roadmap.py --live's rule over the queue's real checkout: each published row of its working-tree plan
        has the SHA-256 of its live issue body."""
        rows = json.loads((Path(self.checkout_repo) / queue.PLAN).read_text())["jobs"]
        return int(any(__import__("hashlib").sha256(self.issue_bodies.get(r["issue"], "").encode()).hexdigest()
                       != r["issue_body_sha256"] for r in rows))

    def commands(self, prefix):
        return [call for call in self.calls if call[:len(prefix)] == prefix]


class QueueSettingsTest(unittest.TestCase):
    def setUp(self):
        self.fake = Fake()
        self.q = self.fake.make_queue()

    def refuses(self, field):
        with self.assertRaisesRegex(queue.QueueError, field):
            self.q.process(79)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_settings_match_in_standalone_mode_and_at_merge(self):
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            self.assertEqual(0, queue.main(["--check-settings"], queue=self.q))
        self.assertEqual("ELZOO SETTINGS OK\n", stdout.getvalue())
        self.assertFalse(self.fake.commands(["gh", "pr"]))
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual(3, self.fake.settings_reads)

    def test_refuses_each_protection_drift(self):
        for path, value, diagnostic in (
                (("required_status_checks", "checks", 0, "context"), "other", "required_status_checks.checks"),
                (("required_status_checks", "checks", 1, "app_id"), 1, "app_id"),
                (("required_status_checks", "checks"), [], "required_status_checks.checks"),
                (("required_status_checks", "strict"), True, "required_status_checks.strict"),
                (("required_status_checks", "contexts"), ["check-hosted", "gleam-hosted", "extra"],
                 "required_status_checks.contexts"),
                (("enforce_admins", "enabled"), False, "enforce_admins.enabled"),
                (("allow_force_pushes", "enabled"), True, "allow_force_pushes.enabled"),
                (("allow_deletions", "enabled"), True, "allow_deletions.enabled"),
                (("restrictions", "users"), [{"login": "someone-else"}], "restrictions.users"),
                (("restrictions", "users"), [{"login": "queue-user"}, {"login": "someone-else"}], "restrictions.users"),
                (("restrictions", "teams"), [{"slug": "maintainers"}], "restrictions.teams"),
                (("restrictions", "apps"), [{"slug": "automation"}], "restrictions.apps"),
                (("restrictions",), None, "restrictions")):
            with self.subTest(path=path, value=value):
                self.setUp()
                field = self.fake.settings
                for key in path[:-1]:
                    field = field[key]
                field[path[-1]] = value
                self.refuses(diagnostic)

    def test_refuses_another_fork_approval_policy(self):
        self.fake.approval_policy["approval_policy"] = "first_time_contributors"
        self.refuses("approval_policy")

    def test_refuses_failed_settings_reads(self):
        for field, endpoint in (("protection", "branches/main/protection"),
                                ("approval", "actions/permissions/fork-pr-contributor-approval"),
                                ("user", "restrictions.users")):
            for code in (403, 404):
                with self.subTest(endpoint=endpoint, code=code):
                    self.setUp()
                    self.fake.settings_errors[field] = f"gh api exited 1: HTTP {code}"
                    self.refuses(f"{endpoint}.*HTTP {code}")

    def test_settings_changed_during_ci_wait_refuse_before_merge(self):
        self.fake.settings_later = copy.deepcopy(self.fake.settings)
        self.fake.settings_later["enforce_admins"]["enabled"] = False
        self.refuses("enforce_admins.enabled")


class QueueTest(unittest.TestCase):
    def setUp(self):
        self.fake = Fake()
        self.q = self.fake.make_queue()

    def refuses(self, pattern=None):
        with self.assertRaisesRegex(queue.QueueError, pattern or ".+"):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_success_has_exact_head_merge_and_evidence(self):
        self.q.process(79)
        self.assertEqual(self.fake.commands(["gh", "pr", "merge"]), [
            ["gh", "pr", "merge", "79", "-R", queue.REPO, "--merge", "--match-head-commit", A]])
        self.assertEqual(self.fake.messages[-1],
                         merge_line(101, 201))
        self.assertFalse(any(flag in call for call in self.fake.calls
                             for flag in ("--rebase", "--force", "--admin", "--delete-branch", "--auto")))
        self.assertFalse(self.fake.commands(["git", "push"]))

    def test_dispatch_sends_current_base_and_exact_head(self):
        self.q.process(79)
        self.assertEqual(1, len(self.fake.dispatch_args))
        self.assertEqual(["gh", "workflow", "run", queue.WORKFLOW, "-R", queue.REPO,
                          "--ref", self.fake.pr["headRefName"], "-f", f"base={M}", "-f", f"head={A}"],
                         self.fake.dispatch_args[0])

    def test_stale_main_updates_by_merge_and_checks_new_head(self):
        self.fake.stale = True
        self.q.process(79)
        self.assertEqual(self.fake.commands(UPDATE_PREFIX),
                         [UPDATE_CMD])
        self.assertEqual(self.fake.commands(["gh", "pr", "merge"])[0][-1], B)
        self.assertIn(f"head={B}", self.fake.messages[-1])

    # ELZ-058 item 4: bounded retries of read-only calls, and the awaited run named when the queue stops.
    def test_transient_gh_api_failures_are_retried_then_succeed(self):
        for text in ("Get \"https://api.github.com/x\": net/http: TLS handshake timeout",
                     "read tcp 1.2.3.4:1->5.6.7.8:443: read: connection reset by peer",
                     "dial tcp: i/o timeout", "gh: HTTP 502: Bad Gateway", "HTTP 503", "HTTP 504 Gateway Timeout",
                     "unexpected EOF"):
            with self.subTest(text=text):
                self.setUp()
                self.fake.transient_text = text
                self.fake.transient_left = 3
                self.q = self.fake.make_queue(timeout=3600)
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertEqual(3, self.fake.transient_calls)
                self.assertEqual(3, sum("Transient failure" in m for m in self.fake.messages))
                self.assertGreaterEqual(self.fake.now, 10 + 20 + 40)  # backoff waits were taken

    def test_persistent_transient_failure_stops_after_five_attempts_and_names_the_run(self):
        self.fake.transient_left = 0
        self.q = self.fake.make_queue(timeout=3600)
        original = self.fake.execute

        def failing_after_dispatch(argv, allowed=(0,)):
            if (self.fake.dispatches and argv[:2] == ["gh", "api"] and "-X" not in argv
                    and "/actions/runs/101" in argv[-1]):
                self.fake.calls.append(argv)
                self.fake.transient_calls += 1
                raise queue.QueueError(f"gh api exited 1: {self.fake.transient_text}")
            return original(argv, allowed)
        self.q = queue.Queue(run=failing_after_dispatch, sleep=self.fake.sleep, clock=lambda: self.fake.now,
                             timeout=3600, poll=15, emit=lambda text, **_: self.fake.messages.append(text),
                             git=self.fake.git)
        with self.assertRaisesRegex(queue.QueueError, "TLS handshake timeout"):
            self.q.process(79)
        self.assertEqual(5, self.fake.transient_calls)  # five attempts of the same read
        self.assertEqual(4, sum("Transient failure" in m for m in self.fake.messages))
        self.assertTrue(any("Stopped while awaiting run 101 for PR #79" in m and f"head={A}" in m
                            for m in self.fake.messages))
        self.assertFalse(self.fake.merged)

    def test_non_transient_errors_are_not_retried(self):
        for text in ("gh api exited 1: HTTP 404: Not Found", "gh api exited 1: HTTP 401: Bad credentials",
                     "gh api exited 1: HTTP 403: rate limit", "gh api exited 1: HTTP 422"):
            with self.subTest(text=text):
                self.setUp()
                self.fake.transient_text = text.replace("gh api exited 1: ", "")
                self.fake.transient_left = 1
                with self.assertRaises(queue.QueueError):
                    self.q.process(79)
                self.assertEqual(1, self.fake.transient_calls)
                self.assertFalse(any("Transient failure" in m for m in self.fake.messages))

    def test_a_non_queue_error_inside_evidence_still_names_the_run(self):
        self.fake.stale = False
        original = self.q.evidence

        def broken(run_id, pr, workflow_id):
            raise KeyError("workflow_runs")
        self.q.evidence = broken
        with self.assertRaises(KeyError):
            self.q.process(79)
        self.assertTrue(any("Stopped while awaiting run 101 for PR #79" in m for m in self.fake.messages))

    def test_write_commands_are_never_retried(self):
        for argv in (["gh", "workflow", "run", "symbolic-check.yml"], ["gh", "pr", "merge", "79"],
                     ["gh", "pr", "update-branch", "79"], ["gh", "api", "-X", "POST", "repos/x/actions/runs/1/cancel"],
                     ["gh", "api", "--method", "POST", "repos/x/actions/runs/1/cancel"]):
            with self.subTest(argv=argv):
                calls = []

                def failing(command, allowed=(0,)):
                    calls.append(command)
                    raise queue.QueueError("net/http: TLS handshake timeout")
                run = queue.retrying(failing, lambda s: None, lambda *a, **k: None)
                with self.assertRaises(queue.QueueError):
                    run(argv)
                self.assertEqual(1, len(calls))

    def test_retry_never_waits_past_the_pr_deadline(self):
        now = [0]
        calls = []

        def failing(command, allowed=(0,)):
            calls.append(command)
            raise queue.QueueError("net/http: TLS handshake timeout")

        def sleep(seconds):
            now[0] += seconds
        run = queue.retrying(failing, sleep, lambda *a, **k: None, clock=lambda: now[0], deadline=lambda: 25)
        with self.assertRaises(queue.QueueError):
            run(["gh", "api", "repos/x/actions/runs/1"])
        self.assertEqual(2, len(calls))  # one retry after 10 s; the next 20 s wait would pass the deadline of 25 s
        self.assertLessEqual(now[0], 25)
        # exact boundary: a wait that ends exactly at the deadline is not taken
        now[0], calls[:] = 0, []
        run = queue.retrying(failing, sleep, lambda *a, **k: None, clock=lambda: now[0], deadline=lambda: 10)
        with self.assertRaises(queue.QueueError):
            run(["gh", "api", "repos/x/actions/runs/1"])
        self.assertEqual(1, len(calls))

    def test_transient_pattern_and_read_only_rules(self):
        for text in ("TLS handshake timeout", "connection reset by peer", "HTTP 502", "HTTP 503: x", "HTTP 504",
                     "502 Bad Gateway", "i/o timeout", "unexpected EOF", "context deadline exceeded",
                     "gh failed: Command '['gh', 'api', 'x']' timed out after 120 seconds", "operation timed out"):
            with self.subTest(text=text):
                self.assertTrue(queue.TRANSIENT.search(text))
        for text in ("HTTP 404", "HTTP 401", "Not Found", "HTTP 429", "HTTP 422", "mergeable"):
            with self.subTest(text=text):
                self.assertFalse(queue.TRANSIENT.search(text))
        for text in ("fatal: early EOF", "unexpected EOF", "HTTP 500", "connection refused", "server closed idle connection",
                     "Client.Timeout exceeded while awaiting headers"):
            with self.subTest(text=text):
                self.assertTrue(queue.TRANSIENT.search(text))
        # only the tool's message counts, never the arguments of the command
        error = queue.QueueError("gh api repos/x/actions/runs/502 exited 1: HTTP 404: Not Found")
        self.assertFalse(queue.TRANSIENT.search(queue.error_detail(error)))
        self.assertTrue(queue.TRANSIENT.search(queue.error_detail(queue.QueueError("gh api x exited 1: HTTP 502"))))
        for argv in (["gh", "api", "-f", "a=b", "repos/x"], ["gh", "api", "-fa=b", "repos/x"], ["gh", "api", "-F", "a=1", "x"],
                     ["gh", "api", "--field", "a=1", "x"], ["gh", "api", "--field=a=1", "x"], ["gh", "api", "--raw-field", "a=b", "x"],
                     ["gh", "api", "--input", "f.json", "x"], ["gh", "api", "--input=f.json", "x"], ["gh", "api", "-XPOST", "x"],
                     ["gh", "api", "--method=POST", "x"], ["gh", "api", "--method", "DELETE", "x"]):
            with self.subTest(argv=argv):
                self.assertFalse(queue.is_read_only(argv))
        self.assertTrue(queue.is_read_only(["git", "fetch", "origin", "refs/heads/main:refs/remotes/origin/main"]))
        self.assertTrue(queue.is_read_only(["gh", "api", "--paginate", "--slurp", "repos/x/actions/runs?a=b"]))
        self.assertTrue(queue.is_read_only(["gh", "api", "repos/x/actions/runs/1"]))
        self.assertTrue(queue.is_read_only(["gh", "pr", "view", "79"]))
        self.assertFalse(queue.is_read_only(["gh", "api", "-X", "POST", "x"]))
        self.assertFalse(queue.is_read_only(["gh", "pr", "merge", "79"]))

    def test_main_moves_during_check_requires_new_full_run(self):
        self.fake.move_main = True
        self.q.process(79)
        self.assertEqual(self.fake.dispatches, 2)
        self.assertEqual(len(self.fake.commands(UPDATE_PREFIX)), 1)
        self.assertIn(f"run=102 jobs={jobs_text(202)} head={B}", self.fake.messages[-1])

    def test_dispatch_with_wrong_reported_base_is_refused(self):
        self.fake.run_ranges[101] = (A, A)
        with self.assertRaisesRegex(queue.QueueError, "range"):
            self.q.process(79)
        self.assertFalse(self.fake.merged)

    def test_dispatch_refuses_wrong_head_and_duplicate_range_records(self):
        for ranges in ([(M, B)], [(M, A), (M, A)]):
            with self.subTest(ranges=ranges):
                self.setUp()
                stamp = "2026-11-07T13:00:00.0000000Z "
                records = "".join(stamp + f"ELZOO PR RANGE base={base} head={head}\n" for base, head in ranges)
                self.fake.logs_by_job["check-plan"] = stamp + "ELZOO PLAN: run=true skip=false docs_only=false\n" + records
                with self.assertRaisesRegex(queue.QueueError, "range"):
                    self.q.process(79)
                self.assertFalse(self.fake.merged)

    def test_stale_pr_run_is_not_reused_after_ancestor_base_move(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        original = self.fake.execute
        moved = False

        def move_after_evidence(argv, allowed=(0,)):
            nonlocal moved
            result = original(argv, allowed=allowed)
            if self.fake.reads >= 2 and not moved:
                self.fake.canonical_main = "d" * 40
                moved = True
            return result

        self.q = queue.Queue(run=move_after_evidence, sleep=self.fake.sleep, clock=lambda: self.fake.now,
                             emit=lambda text, **_: self.fake.messages.append(text), timeout=1800,
                             pr_run_wait=0, git=self.fake.git)
        self.q.process(79)
        self.assertEqual(1, self.fake.dispatches)
        self.assertIn(f"base={'d' * 40}", self.fake.dispatch_args[0])

    def test_ancestor_main_move_rechecks_with_the_new_dispatch_base(self):
        original = self.fake.execute
        moved = False

        def run_and_move(argv, allowed=(0,)):
            nonlocal moved
            result = original(argv, allowed=allowed)
            if self.fake.reads >= 2 and not moved:
                self.fake.canonical_main = "d" * 40
                moved = True
            return result

        self.q = queue.Queue(run=run_and_move, sleep=self.fake.sleep, clock=lambda: self.fake.now,
                             emit=lambda text, **_: self.fake.messages.append(text), timeout=1800,
                             pr_run_wait=0, git=self.fake.git)
        self.q.process(79)
        self.assertEqual(2, self.fake.dispatches)
        self.assertIn(f"base={M}", self.fake.dispatch_args[0])
        self.assertIn(f"base={'d' * 40}", self.fake.dispatch_args[1])

    def test_ineligible_prs(self):
        for change in ({"isDraft": True}, {"isCrossRepository": True},
                       {"headRepository": None}, {"headRepository": {"nameWithOwner": "other/elzoo"}},
                       {"headRefName": "fix/ELZ-039"}, {"headRefName": "task/ELZ-039-agent"},
                       {"headRefName": "task/ELZ-39"}, {"baseRefName": "release"},
                       {"mergeable": "CONFLICTING"}, {"mergeable": "UNKNOWN"},
                       {"state": "CLOSED"}, {"headRefOid": "abc"}, {"isDraft": None}):
            with self.subTest(change=change):
                self.setUp()
                self.fake.pr.update(change)
                self.refuses()
                self.assertEqual(self.fake.dispatches, 0)

    def test_wrong_run_identity_never_accepted(self):
        for change in ({"head_sha": B}, {"event": "pull_request"}, {"head_branch": "main"},
                       {"workflow_id": 11}, {"path": ".github/workflows/symbolic-gleam.yml"}, {"id": 500}):
            with self.subTest(change=change):
                self.setUp()
                self.fake.run_changes = change
                self.refuses("mismatch")

    def test_wrong_discovery_identity_is_not_used(self):
        for change in ({"head_sha": B}, {"event": "push"}, {"head_branch": "main"}):
            with self.subTest(change=change):
                self.setUp()
                self.fake.discovery_changes = change
                self.refuses("Timed out")

    def test_existing_run_is_not_used(self):
        self.fake.old_run = True
        self.q.process(79)
        self.assertIn("run=101", self.fake.messages[-1])

    def test_old_green_run_does_not_replace_missing_dispatch(self):
        self.fake.old_run = True
        self.fake.suppress_new_run = True
        self.refuses("Timed out")

    def test_fetch_failure_never_merges(self):
        execute = self.fake.execute

        def failing_fetch(argv, allowed=(0,)):
            if argv[:2] == ["git", "fetch"]:
                raise queue.QueueError("fetch unavailable")
            return execute(argv, allowed)
        self.q.run = failing_fetch
        self.refuses("fetch unavailable")

    def test_unconfirmed_merge_never_emits_evidence(self):
        self.fake.unconfirmed_merge = True
        with self.assertRaisesRegex(queue.QueueError, "Merge not confirmed"):
            self.q.process(79)
        self.assertFalse(any(line.startswith("ELZOO MERGE EVIDENCE") for line in self.fake.messages))

    def test_ambiguous_dispatch_refused(self):
        self.fake.ambiguous = True
        self.refuses("Ambiguous")

    def test_failed_cancelled_or_skipped_run(self):
        for conclusion in ("failure", "cancelled", "skipped", "timed_out", None):
            with self.subTest(conclusion=conclusion):
                self.setUp()
                self.fake.run_changes["conclusion"] = conclusion
                self.refuses()

    def test_wait_timeout_never_merges(self):
        self.fake.run_changes["status"] = "in_progress"
        self.refuses("Timed out")

    def test_job_controls(self):
        for change in ({"runner_name": "self-hosted-1"}, {"runner_name": ""},
                       {"conclusion": "failure"}, {"status": "queued"}, {"head_sha": B},
                       {"run_id": 1}, {"name": "other"}):
            with self.subTest(change=change):
                self.setUp()
                self.fake.job_changes = change
                self.refuses()

    def test_check_step_must_execute_successfully(self):
        for steps in ([], [{"name": "Run mix check", "conclusion": "skipped"}],
                      [{"name": "Run mix check", "conclusion": "failure"}]):
            with self.subTest(steps=steps):
                self.setUp()
                self.fake.steps = steps
                self.refuses()

    def test_missing_or_affected_markers_and_echo_decoys(self):
        for log in ("", "ELZOO AFFECTED CHECK PASSED", "echo 'ELZOO CHECK PASSED'",
                    "ELZOO CHECK PASSED\nELZOO AFFECTED CHECK PASSED (not full consumer acceptance)",
                    "ELZOO CHECK PASSED but not really"):
            with self.subTest(log=log):
                self.setUp()
                self.fake.log = log
                self.refuses()

    def test_rerun_during_evidence_collection_refused(self):
        self.fake.rerun = True
        self.refuses("Run changed")

    def test_head_changes_during_check_refused(self):
        self.fake.move_head = True
        self.refuses("head changed")

    def test_head_changes_at_merge_is_server_guarded(self):
        self.fake.merge_race = True
        with self.assertRaisesRegex(queue.QueueError, "match-head-commit"):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertEqual(self.fake.commands(["gh", "pr", "merge"])[0][-2:], ["--match-head-commit", A])

    def test_api_failure_stops_without_merge(self):
        self.fake.api_error = True
        self.refuses("API unavailable")

    def test_cli_stops_default_and_continues_only_explicitly(self):
        class FailingQueue:
            def __init__(self):
                self.seen = []

            def process(self, number):
                self.seen.append(number)
                if number == 79:
                    raise queue.QueueError("failed check")
        for flags, expected in (([], [79]), (["--continue-on-failure"], [79, 80])):
            with self.subTest(flags=flags), contextlib.redirect_stderr(io.StringIO()):
                fake = FailingQueue()
                self.assertEqual(queue.main(["79", "80", *flags], queue=fake), 1)
                self.assertEqual(fake.seen, expected)

    def test_workflow_non_pr_runs_do_not_share_cancellation_group(self):
        source = (ROOT / ".github/workflows/symbolic-check.yml").read_text()
        self.assertIn("\nconcurrency:\n  group: check-${{ github.event_name == 'pull_request' && github.ref || github.run_id }}\n  cancel-in-progress: ${{ github.event_name == 'pull_request' }}\n", source)
        self.assertIn("      - run: python3 scripts/test-merge-queue.py\n", source)
        self.assertIn("permissions:\n  contents: read\n", source)


class HostedLaneEvidence(unittest.TestCase):
    """ELZ-066: the same queue accepts evidence from the hosted lane, under stricter job identity rules."""

    def setUp(self, split=False):
        self.fake = Fake(split=split)
        self.q = self.fake.make_queue()

    def refuses(self, pattern=None):
        with self.assertRaisesRegex(queue.QueueError, pattern or ".+"):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_split_full_docs_and_piece_units_keep_every_evidence_job(self):
        for mode in ("full", "docs", "piece"):
            with self.subTest(mode=mode):
                self.setUp(split=True)
                if mode != "full":
                    self.fake.pr_runs = [self.fake.pr_run(700)]
                    if mode == "docs":
                        self.fake.docs_runs = {700}
                        self.fake.diff_paths = ["docs/a.md"]
                    else:
                        self.fake.piece_runs = {700}
                        self.fake.diff_paths = ["pieces/core/port/lib/port.ex"]
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                fixed = tuple(n for n in self.fake.NAMES if n not in SHARD_NAMES)
                names = fixed + (("check-piece",) if mode == "piece" else ()) + (SHARD_NAMES if mode == "full" else ())
                base = 500 if mode == "piece" else 400 if mode == "docs" else 201
                ids = ",".join(f"{name}:{self.fake.job_id(base, name)}" for name in names)
                self.assertIn(f"jobs={ids} head=", self.fake.messages[-1])

    def test_only_complete_legacy_or_split_units_are_evidence(self):
        for split in (False, True):
            for missing in Fake(split=split).ALL:
                if missing in ("check-spike", queue.AGGREGATE_SKIPPED_NAME):
                    continue  # The complete split unit without check-spike remains accepted; a full run has no skipped matrix job.
                with self.subTest(split=split, missing=missing):
                    self.setUp(split=split)
                    self.fake.drop_jobs = {missing}
                    # ELZ-542: a missing shard job is refused by the queue's own count of shards.
                    self.refuses("aggregate shard jobs" if missing in SHARD_NAMES else "Expected exactly")
            for extra in ("check-any", "check-root-b" if not split else "check-root"):
                with self.subTest(split=split, extra=extra):
                    self.setUp(split=split)
                    self.fake.other_job_changes = {"name": extra}
                    self.refuses("Expected exactly")
            self.setUp(split=split)
            self.fake.duplicate_job = True
            self.refuses("Expected exactly")

    def test_split_work_requires_each_own_step_marker_and_success(self):
        gate = {"name": "Verify the GitHub-hosted runner", "conclusion": "success"}
        for name, marker in Fake(split=True).PART_MARKERS.items():
            for change in ({"conclusion": "skipped"}, {"conclusion": "failure"}):
                with self.subTest(job=name, change=change):
                    self.setUp(split=True)
                    self.fake.jobs_changes = {name: change}
                    self.refuses()
            for steps in ([], [{"name": "Run mix check", "conclusion": "skipped"}],
                          [{"name": "Run mix check", "conclusion": "failure"}],
                          [{"name": "Run mix check", "conclusion": "success"}] * 2):
                with self.subTest(job=name, steps=steps):
                    self.setUp(split=True)
                    self.fake.jobs_changes = {name: {"steps": [gate] + steps}}
                    self.refuses("Full check step")
            for log in ("", "ELZOO ROOT SUITE PASSED\n", marker + "\nELZOO ROOT SUITE PASSED\n",
                        marker + "\nELZOO CHECK PASSED\n"):
                with self.subTest(job=name, log=log):
                    self.setUp(split=True)
                    self.fake.logs_by_job = {name: log}
                    self.refuses("marker")
        self.setUp()
        self.fake.logs_by_job = {"check-root": "ELZOO ROOT A SUITE PASSED\n"}
        self.refuses("marker")

    def test_executed_check_any_is_never_evidence_in_either_lane(self):
        self.fake.job_changes = {"name": "check-any"}
        self.refuses("Expected exactly the five backend jobs")

    def test_each_job_of_the_unit_needs_the_exact_head_run_and_success(self):
        for name in self.fake.NAMES:
            for change in ({"conclusion": "failure"}, {"conclusion": "cancelled"}, {"conclusion": None},
                           {"status": "queued"}, {"status": "in_progress"}, {"head_sha": B}, {"run_id": 1},
                           {"id": "x"}, {"id": None}):
                with self.subTest(job=name, change=change):
                    self.setUp()
                    self.fake.jobs_changes = {name: change}
                    self.refuses()
        # job_changes applies to every executed job of the unit
        for change in ({"conclusion": "failure"}, {"head_sha": B}, {"run_id": 1}):
            with self.subTest(all_jobs=change):
                self.setUp()
                self.fake.job_changes = change
                self.refuses()

    def test_each_job_of_the_unit_needs_its_own_steps(self):
        gate = {"name": "Verify the GitHub-hosted runner", "conclusion": "success"}
        shapes = {
            "check-plan": [("no classification", [gate, {"name": "Docs-only check", "conclusion": "skipped"}], "Classification step"),
                           ("classification failed", [gate, {"name": "Classify the change", "conclusion": "failure"},
                                                      {"name": "Docs-only check", "conclusion": "skipped"}], "Classification step"),
                           ("docs-only check ran", [gate, {"name": "Classify the change", "conclusion": "success"},
                                                    {"name": "Docs-only check", "conclusion": "success"}], "Docs-only step ran"),
                           ("docs-only step missing", [gate, {"name": "Classify the change", "conclusion": "success"}], "Docs-only step ran or is missing")],
            "check-root": [("mix check skipped", [gate, {"name": "Run mix check", "conclusion": "skipped"}], "Full check step"),
                           ("mix check failed", [gate, {"name": "Run mix check", "conclusion": "failure"}], "Full check step"),
                           ("mix check missing", [gate], "Full check step"),
                           ("mix check twice", [gate, {"name": "Run mix check", "conclusion": "success"},
                                                {"name": "Run mix check", "conclusion": "success"}], "Full check step")],
            "check-hosted": [("no aggregating step", [gate], "Aggregating step"),
                             ("aggregating step failed", [gate, {"name": "Require every job", "conclusion": "failure"}], "Aggregating step"),
                             ("aggregating step twice", [gate, {"name": "Require every job", "conclusion": "success"},
                                                         {"name": "Require every job", "conclusion": "success"}], "Aggregating step")],
        }
        for name in self.fake.NAMES:        # the identity step of every job
            for label, steps in (("no identity step", []), ("identity step failed", [{"name": "Verify the GitHub-hosted runner", "conclusion": "failure"}]),
                                 ("identity step skipped", [{"name": "Verify the GitHub-hosted runner", "conclusion": "skipped"}]),
                                 ("identity step twice", [{"name": "Verify the GitHub-hosted runner", "conclusion": "success"}] * 2)):
                with self.subTest(job=name, label=label):
                    self.setUp()
                    steps = steps + self.fake.backend_jobs(self.fake.adopted() or 101)[self.fake.NAMES.index(name)]["steps"][1:]
                    self.fake.jobs_changes = {name: {"steps": steps}}
                    self.refuses("identity step")
        for name, cases in shapes.items():
            for label, steps, pattern in cases:
                with self.subTest(job=name, label=label):
                    self.setUp()
                    self.fake.jobs_changes = {name: {"steps": steps}}
                    self.refuses(pattern)

    def test_only_the_five_backend_jobs_may_be_in_the_unit(self):
        # A sixth job, whatever its name or result, and a duplicate of any job are refused.
        for change in ({"conclusion": "success"}, {"conclusion": "skipped"}, {"name": "check-extra"},
                       {"name": "check-any", "conclusion": "skipped"}, {"name": "gleam-hosted"}):
            with self.subTest(change=change):
                self.setUp()
                self.fake.other_job_changes = change
                self.refuses("Expected exactly the five backend jobs")
        for name in self.fake.NAMES:
            with self.subTest(duplicate=name):
                self.setUp()
                self.fake.jobs_changes = {}
                self.fake.duplicate_job = True
                self.fake.drop_jobs = set()
                self.refuses("Expected exactly the five backend jobs")
                break

    def test_a_missing_or_renamed_job_is_no_unit(self):
        for name in self.fake.NAMES:
            with self.subTest(missing=name):
                self.setUp()
                self.fake.drop_jobs = {name}
                self.refuses("Expected exactly the five backend jobs")
            for new in ("other", "check", "check-fast", "check-any", "check-hosted-2", "gleam-hosted", ""):
                with self.subTest(job=name, renamed=new):
                    self.setUp()
                    self.fake.jobs_changes = {name: {"name": new}}
                    self.refuses("Expected exactly the five backend jobs")
        self.setUp()
        self.fake.drop_jobs = set(self.fake.NAMES)
        self.refuses("Expected exactly the five backend jobs")

    def test_a_skipped_job_is_not_evidence_where_a_job_must_run(self):
        # The plan job and the aggregating job always run; a work job may be skipped only in a docs-only run.
        for name in ("check-plan", "check-hosted"):
            with self.subTest(job=name):
                self.setUp()
                self.fake.jobs_changes = {name: {"conclusion": "skipped"}}
                self.refuses("must have run")
        for name in ("check-root", "check-consumers-db", "check-consumers"):
            with self.subTest(job=name):
                self.setUp()
                self.fake.jobs_changes = {name: {"conclusion": "skipped"}}
                self.refuses("not a full run")
        for names in (("check-root", "check-consumers"), ("check-consumers-db", "check-consumers")):
            with self.subTest(jobs=names):
                self.setUp()
                self.fake.jobs_changes = {name: {"conclusion": "skipped"} for name in names}
                self.refuses("not a full run")
        # all three skipped without the docs-only shape is not a full run either
        self.setUp()
        self.fake.jobs_changes = {name: {"conclusion": "skipped"} for name in ("check-root", "check-consumers-db", "check-consumers")}
        self.refuses("Docs-only check step|Docs-only step ran")

    def test_a_job_that_ran_in_an_earlier_attempt_is_no_evidence(self):
        # GitHub copies the green jobs of an earlier attempt into the new attempt (new job ID, new run_attempt, but the
        # old start time and runner) when only the failed jobs are re-run: the unit must have run in one attempt.
        for name in self.fake.NAMES:
            with self.subTest(job=name):
                self.setUp()
                self.fake.jobs_changes = {name: {"started_at": "2026-11-09T00:20:00Z"}}
                self.refuses("did not run in this attempt")
        for value in (None, "", "yesterday", 5, "2026-11-09 01:00:10"):
            with self.subTest(started_at=value):
                self.setUp()
                self.fake.jobs_changes = {"check-root": {"started_at": value}}
                self.refuses("Invalid job start")
        self.setUp()
        self.fake.jobs_changes = {"check-root": {"started_at": "2026-11-09T01:00:05Z"}}   # starts with the run: fine
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        for value in (None, "", "x", 5):
            with self.subTest(run_started_at=value):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                self.fake.run_changes = {"run_started_at": value}
                self.refuses()

    def test_each_log_of_the_unit_must_carry_its_marker_as_a_line_of_its_own(self):
        stamp = "2026-11-07T13:00:00.0000000Z "
        markers = {"check-root": "ELZOO ROOT SUITE PASSED", "check-consumers-db": "ELZOO CONSUMERS DB PASSED",
                   "check-consumers": "ELZOO CONSUMERS PASSED", "check-hosted": "ELZOO CHECK PASSED"}
        for name, marker in markers.items():
            for label, log in (("no marker", stamp + "all done\n"), ("empty", ""),
                               ("echoed command", stamp + f'echo "{marker}"\n'), ("text before", stamp + "x " + marker + "\n"),
                               ("text after", stamp + marker + " but not really\n"), ("lower case", stamp + marker.lower() + "\n"),
                               ("another part's marker", stamp + ("ELZOO ROOT SUITE PASSED" if name != "check-root" else "ELZOO CONSUMERS PASSED") + "\n")):
                with self.subTest(job=name, label=label):
                    self.setUp()
                    self.fake.logs_by_job = {name: log}
                    self.refuses("marker")
            with self.subTest(job=name, label="timestamp prefix and other lines"):
                self.setUp()
                self.fake.logs_by_job = {name: "x\n" + stamp + marker + "\ny\n"}
                self.q.process(79)
                self.assertTrue(self.fake.merged)
        for name in markers:
            if name == "check-hosted":
                continue
            with self.subTest(job=name, label="affected-mode marker"):
                self.setUp()
                self.fake.logs_by_job = {name: stamp + markers[name] + "\n" + stamp + "ELZOO AFFECTED CHECK PASSED (not full)\n"}
                self.refuses("affected-mode marker")

    def test_the_plan_line_must_say_run_true_in_a_full_run(self):
        stamp = "2026-11-07T13:00:00.0000000Z "
        for label, log in (("run=false", stamp + "ELZOO PLAN: run=false skip=false docs_only=false\n"), ("none", ""),
                           ("echoed command", stamp + 'echo "ELZOO PLAN: run=true skip=false docs_only=false"\n'),
                           ("the docs-only marker too", stamp + "ELZOO PLAN: run=true skip=false docs_only=false\n" + stamp + "ELZOO DOCS-ONLY CHECK PASSED\n")):
            with self.subTest(label=label):
                self.setUp()
                self.fake.logs_by_job = {"check-plan": log}
                self.refuses("Plan did not say run=true|Docs-only marker present")

    def test_an_affected_mode_marker_in_the_plan_log_of_a_full_run_is_refused(self):
        stamp = "2026-11-07T13:00:00.0000000Z "
        self.fake.logs_by_job = {"check-plan": stamp + "ELZOO PLAN: run=true skip=false docs_only=false\n"
                                 + stamp + "ELZOO AFFECTED CHECK PASSED (not full)\n"}
        self.refuses("affected-mode marker")

    def test_hosted_job_is_accepted_and_recorded(self):
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual(self.fake.messages[-1], merge_line(101, 201))
        # every job of the unit was read and its log fetched for the markers: plan, three parts, aggregator
        logs = [c for c in self.fake.calls if c[:2] == ["gh", "api"] and c[-1].endswith("/logs")]
        self.assertEqual(sorted(c[-1].split("/jobs/")[1].split("/")[0] for c in logs),
                         sorted(str(201 * 10 + n) for n in range(5)))

    def test_hosted_runner_identity_is_exact(self):
        for change in ({"runner_group_name": "Default"}, {"runner_group_name": None}, {"runner_group_name": "github actions"},
                       {"labels": ["self-hosted", "ubuntu-24.04"]}, {"labels": ["ubuntu-latest"]},
                       {"labels": ["ubuntu-24.04", "extra"]}, {"labels": ["ubuntu-24.04-arm"]}, {"labels": []},
                       {"labels": "ubuntu-24.04"}, {"labels": None},
                       {"runner_name": "self-hosted-1"}, {"runner_name": "GitHub Actions"},
                       {"runner_name": "GitHub Actions 7 extra"}, {"runner_name": "github actions 7"},
                       {"runner_name": "GitHub Actions x"}, {"runner_name": None}, {"runner_name": ""}):
            with self.subTest(change=change):
                self.setUp()
                self.fake.job_changes = change
                self.refuses("Unapproved hosted runner")

    def test_hosted_identity_fields_cannot_be_empty(self):
        for field in ("runner_name", "runner_group_name", "labels"):
            with self.subTest(field=field):
                self.setUp()
                self.fake.job_changes = {field: None}
                self.refuses("Unapproved hosted runner")

    def test_hosted_identity_step_must_have_run_and_passed(self):
        for steps in ([{"name": "Run mix check", "conclusion": "success"}],
                      [{"name": "Verify the GitHub-hosted runner", "conclusion": "skipped"},
                       {"name": "Run mix check", "conclusion": "success"}],
                      [{"name": "Verify the GitHub-hosted runner", "conclusion": "failure"},
                       {"name": "Run mix check", "conclusion": "success"}],
                      [{"name": "Verify the GitHub-hosted runner", "conclusion": "success"},
                       {"name": "Verify the GitHub-hosted runner", "conclusion": "success"},
                       {"name": "Run mix check", "conclusion": "success"}]):
            with self.subTest(steps=steps):
                self.setUp()
                self.fake.job_changes = {"steps": steps}
                self.refuses("identity step")

    def test_hosted_gleam_job_is_accepted_and_recorded(self):
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertIn(f"ELZOO GLEAM EVIDENCE pr=79 run=501 job=601 runner=GitHub Actions 7 head={A}", self.fake.messages)

    def test_hosted_gleam_job_identity_is_exact(self):
        for change in ({"runner_group_name": "Default"}, {"labels": ["ubuntu-latest"]}, {"labels": ["self-hosted", "ubuntu-24.04"]},
                       {"runner_name": "self-hosted-gleam-1"}, {"runner_name": "GitHub Actions x"}, {"runner_name": None},
                       {"conclusion": "failure"}, {"head_sha": B}, {"run_id": 101}):
            with self.subTest(change=change):
                self.setUp()
                self.fake.gleam_job_changes = change
                self.refuses()
        for steps in ([{"name": "Run ./scripts/check.sh", "conclusion": "success"}],
                      [{"name": "Verify the GitHub-hosted runner", "conclusion": "failure"},
                       {"name": "Run ./scripts/check.sh", "conclusion": "success"}],
                      [{"name": "Verify the GitHub-hosted runner", "conclusion": "success"},
                       {"name": "Run ./scripts/check.sh", "conclusion": "skipped"}]):
            with self.subTest(steps=steps):
                self.setUp()
                self.fake.gleam_job_changes = {"steps": steps}
                self.refuses()

    def test_old_gleam_job_name_is_refused_even_when_skipped(self):
        # A run of the former shape lists a skipped `gleam` job next to `gleam-hosted`: not evidence.
        self.fake.gleam_other_changes = {"name": "gleam", "conclusion": "skipped"}
        self.refuses("Expected exactly one executed Gleam job")

    def test_both_gleam_jobs_executed_or_none_refused(self):
        self.fake.gleam_job_changes = {"conclusion": "skipped"}
        self.refuses("Expected exactly one executed Gleam job")
        self.setUp()
        self.fake.gleam_other_changes = {"conclusion": "success"}
        self.refuses("Expected exactly one executed Gleam job")


class PullRequestEvidence(unittest.TestCase):
    """ELZ-059: the full pull_request run of the exact head is the merge evidence. The queue adopts it, waits
    for it, never cancels it, and dispatches only when GitHub started none."""

    def setUp(self):
        self.fake = Fake()
        self.q = self.fake.make_queue()

    def refuses(self, pattern=None):
        with self.assertRaisesRegex(queue.QueueError, pattern or ".+"):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_the_pull_request_run_is_adopted_without_a_dispatch(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.q.process(79)
        self.assertEqual(0, self.fake.dispatches)
        self.assertEqual([], self.fake.commands(["gh", "workflow", "run"]))
        self.assertIn(f"Adopted pull_request run 700 for PR #79 head={A}", self.fake.messages)
        self.assertTrue(self.fake.messages[-2].startswith("ELZOO GLEAM EVIDENCE"))  # the default path list is a Gleam path
        self.assertEqual(merge_line(700, 200),
                         self.fake.messages[-1])
        self.assertTrue(self.fake.merged)

    def test_after_update_branch_the_new_heads_run_is_adopted_and_nothing_is_cancelled(self):
        self.fake.stale = True
        self.fake.pr_runs = [self.fake.pr_run(700, head_sha=B)]
        self.q.process(79)
        self.assertEqual(0, self.fake.dispatches)
        self.assertEqual(self.fake.commands(UPDATE_PREFIX),
                         [UPDATE_CMD])
        self.assertEqual(B, self.fake.commands(["gh", "pr", "merge"])[0][-1])
        # The fake refuses every write through gh api (cancel is a POST), so a cancel would have failed the test.
        self.assertEqual([UPDATE_CMD], [c for c in self.fake.calls if c[:2] == ["gh", "api"] and ("-X" in c or "POST" in c)])
        self.assertIn(f"run=700 jobs={jobs_text(200)} head={B}", self.fake.messages[-1])

    def test_the_queue_waits_for_the_run_of_the_new_head(self):
        self.fake.stale = True
        self.fake.pr_runs = [self.fake.pr_run(700, head_sha=B)]
        self.fake.pr_run_hidden_calls = 3
        self.q = self.fake.make_queue(timeout=3600, pr_run_wait=300)
        self.q.process(79)
        self.assertEqual(0, self.fake.dispatches)
        self.assertEqual(3, len([m for m in self.fake.messages if m == "Waiting: pull_request run on the exact head"]))
        self.assertTrue(self.fake.merged)

    def test_without_a_run_the_queue_dispatches_and_says_why(self):
        self.q = self.fake.make_queue(timeout=3600, pr_run_wait=45)
        self.q.process(79)
        self.assertEqual(1, self.fake.dispatches)
        reasons = [m for m in self.fake.messages if m.startswith("No pull_request run for PR #79")]
        self.assertEqual(1, len(reasons))
        self.assertIn("within 45 s", reasons[0])
        self.assertIn("a dispatch run is not a pull request status", reasons[0])
        self.assertIn(f"run=101 jobs={jobs_text(201)}", self.fake.messages[-1])

    def test_only_the_same_repository_pull_request_run_of_the_exact_head_is_adopted(self):
        # Every run below differs from the exact-head pull_request run in one respect: none is adopted, so the
        # queue falls back to its own dispatch.
        others = {
            "previous head": self.fake.pr_run(701, head_sha=B),
            "another branch": self.fake.pr_run(702, head_branch="task/ELZ-040"),
            "dispatch event": self.fake.pr_run(703, event="workflow_dispatch"),
            "push event": self.fake.pr_run(704, event="push"),
            "another workflow id": self.fake.pr_run(705, workflow_id=20),
            "another workflow file": self.fake.pr_run(706, path=".github/workflows/symbolic-gleam.yml"),
            "fork repository": self.fake.pr_run(707, head_repository={"full_name": "someone/elzoo"}),
            "no head repository": self.fake.pr_run(708, head_repository=None),
            "string head repository": self.fake.pr_run(709, head_repository="balungpisah/elzoo"),
            # ELZ-059 review B1: GitHub lists the pull requests that the run belongs to, with their base.
            "another base branch": self.fake.pr_run(710, pull_requests=[
                {"number": 79, "base": {"ref": "some-other-base", "repo": {"url": f"https://api.github.com/repos/{queue.REPO}"}}}]),
            "another pull request": self.fake.pr_run(711, pull_requests=[
                {"number": 555, "base": {"ref": "main", "repo": {"url": f"https://api.github.com/repos/{queue.REPO}"}}}]),
            "another base repository": self.fake.pr_run(712, pull_requests=[
                {"number": 79, "base": {"ref": "main", "repo": {"url": "https://api.github.com/repos/someone/elzoo"}}}]),
            "no pull requests": self.fake.pr_run(713, pull_requests=[]),
            "no pull request field": self.fake.pr_run(714, pull_requests=None),
            "string pull requests": self.fake.pr_run(715, pull_requests="79"),
            "malformed pull request": self.fake.pr_run(716, pull_requests=[None, "79", {"number": 79}, {"number": 79, "base": "main"}]),
        }
        for label, run in others.items():
            with self.subTest(label=label):
                self.setUp()
                self.fake.pr_runs = [run]
                self.q.process(79)
                self.assertEqual(1, self.fake.dispatches)
                self.assertTrue(any(m.startswith("No pull_request run for PR #79") for m in self.fake.messages))

    def test_a_newer_run_of_another_base_is_not_adopted_and_stops_the_merge(self):
        # Run 710 belongs to another PR, so the queue adopts 700. But the push run of the merge would let the
        # higher ID (710) decide, so the queue refuses to merge until the newer run is out of the way.
        other = self.fake.pr_run(710, pull_requests=[
            {"number": 555, "base": {"ref": "some-other-base", "repo": {"url": f"https://api.github.com/repos/{queue.REPO}"}}}])
        self.fake.pr_runs = [self.fake.pr_run(700), other]
        self.refuses("Run 710 on head .* is newer than the evidence run 700")
        self.assertEqual(0, self.fake.dispatches)
        self.assertIn(f"Adopted pull_request run 700 for PR #79 head={A}", self.fake.messages)

    def test_a_pull_request_that_ever_changed_its_base_does_not_use_a_pull_request_run(self):
        # GitHub lists the current base on the run, and the time of the event does not tell which base the run
        # tested (a retarget just before the run still leaves the run on the old base; an automatic one is
        # another event type). Any base change makes the queue dispatch its own run.
        for label, events in (
                ("by hand", [{"event": "base_ref_changed", "created_at": "2026-11-09T01:30:00Z"}]),
                ("by hand before the run", [{"event": "base_ref_changed", "created_at": "2026-11-09T00:59:59Z"}]),
                ("by hand just before the run", [{"event": "base_ref_changed", "created_at": "2026-11-09T01:00:00Z"}]),
                ("without a time", [{"event": "base_ref_changed"}]),
                ("automatic", [{"event": "automatic_base_change_succeeded", "created_at": "2026-11-09T01:30:00Z"}]),
                ("automatic failure", [{"event": "automatic_base_change_failed"}]),
                ("odd entry", [{"event": "labeled"}, None]),
                ("odd string entry", ["x"])):
            with self.subTest(label=label):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                self.fake.timeline = events
                self.q.process(79)
                self.assertEqual(1, self.fake.dispatches)
                self.assertTrue(any("base of PR #79 changed once" in m for m in self.fake.messages))
                self.assertIn(f"run=101 jobs={jobs_text(201)}", self.fake.messages[-1])

    def test_other_timeline_events_keep_the_run(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.timeline = [{"event": "labeled", "created_at": "2026-11-09T02:00:00Z"},
                              {"event": "head_ref_force_pushed"}, {"event": "committed"}]
        self.q.process(79)
        self.assertEqual(0, self.fake.dispatches)
        self.assertIn(f"run=700 jobs={jobs_text(200)}", self.fake.messages[-1])

    def test_a_timeline_page_that_is_not_a_list_refuses_the_merge(self):
        for pages in ([{"event": "base_ref_changed", "created_at": "2026-11-09T02:00:00Z"}], [[], {"x": 1}],
                      [None], [[]] + ["x"], "x"):
            with self.subTest(pages=pages):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                self.fake.timeline_pages = pages
                self.refuses("Invalid timeline pages|Invalid JSON")

    def test_a_run_of_a_sibling_pull_request_from_the_same_branch_is_not_adopted(self):
        # The run lists the pull requests that are open for its head now. A run that a sibling PR with another
        # base started can list only this PR after the sibling is closed, or both while it is open.
        for label, others in (("closed sibling", [{"number": 79}, {"number": 200}]),
                              ("only another number", [{"number": 200}]),
                              ("no pull request at all", []),
                              ("odd entries", [{"number": 79}, None]),
                              ("string number", [{"number": "79"}])):
            with self.subTest(label=label):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                self.fake.head_prs = others
                self.q.process(79)
                self.assertEqual(1, self.fake.dispatches)
                self.assertTrue(any("Another pull request exists for branch task/ELZ-039" in m
                                    for m in self.fake.messages))
                self.assertIn(f"run=101 jobs={jobs_text(201)}", self.fake.messages[-1])

    def test_a_sibling_pull_request_that_appears_after_the_adoption_stops_the_merge(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.head_prs_later = [{"number": 79}, {"number": 200}]
        self.refuses("appeared after run 700 was adopted")
        self.assertEqual(0, self.fake.dispatches)

    def test_a_base_change_that_appears_after_the_adoption_stops_the_merge(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.timeline_later = [{"event": "base_ref_changed", "created_at": "2026-11-09T02:00:00Z"}]
        self.refuses("appeared after run 700 was adopted")

    def test_the_adopted_run_is_checked_again_just_before_the_merge_and_not_earlier_than_the_evidence(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.q.process(79)
        self.assertEqual((2, 2), (self.fake.head_prs_calls, self.fake.timeline_calls))
        calls = self.fake.calls
        last_listing = max(i for i, c in enumerate(calls) if c[:2] == ["gh", "api"] and "/pulls?head=" in c[-1])
        merge = next(i for i, c in enumerate(calls) if c[:3] == ["gh", "pr", "merge"])
        evidence = max(i for i, c in enumerate(calls) if c[:2] == ["gh", "api"] and c[-1].endswith("/logs"))
        gleam = min(i for i, c in enumerate(calls) if c[:2] == ["gh", "api"] and "symbolic-gleam.yml/runs?" in c[-1])
        final_gleam = max(i for i, c in enumerate(calls) if c[:2] == ["gh", "api"] and "symbolic-gleam.yml/runs?" in c[-1])
        last_view = max(i for i, c in enumerate(calls[:merge]) if c[:3] == ["gh", "pr", "view"])
        fetch = max(i for i, c in enumerate(calls[:merge]) if c[:2] == ["git", "fetch"])
        # The recheck comes after everything that takes time (evidence, Gleam wait, head and ancestry rereads).
        self.assertTrue(max(evidence, gleam, fetch) < last_listing < last_view < merge)
        newer = [i for i, c in enumerate(calls) if c[:2] == ["gh", "api"] and "head_sha=" in c[-1] and "event=" not in c[-1]]
        self.assertEqual(1, len(newer))
        self.assertTrue(max(evidence, gleam, fetch, last_listing) < newer[0] < final_gleam < last_view < merge)
        self.assertEqual(["gh", "api", f"repos/{queue.REPO}/git/ref/heads/main"], calls[merge - 1])

    def newer_run(self, run_id, **changes):
        run = self.fake.pr_run(run_id, status="completed", conclusion="success")
        run.update(changes)
        return run

    def test_a_newer_run_on_the_head_stops_the_merge_on_both_paths(self):
        # The push run of the merge lets the run with the highest ID on the head decide. A run of a sibling pull
        # request or another dispatch that is newer than the evidence run would decide in place of it.
        for label, runs, dispatch in (
                ("adopted run, newer pull_request run", [self.fake.pr_run(700)], self.newer_run(800)),
                ("dispatch fallback, newer pull_request run", None, self.newer_run(900)),
                ):
            with self.subTest(label=label):
                self.setUp()
                self.fake.pr_runs = runs
                self.fake.extra_head_runs = [dispatch]
                self.refuses(f"Run {dispatch['id']} on head {A} is newer than the evidence run")

    def test_runs_that_the_skip_decision_would_not_take_do_not_stop_the_merge(self):
        for label, run in (("older run", self.newer_run(600)),
                           # A dispatch run tests the head itself; the skip decision accepts it only when it is a
                           # completed success with the full marker. It must not block an adopted run for good.
                           ("newer dispatch run", self.newer_run(800, event="workflow_dispatch")),
                           ("newer failed dispatch run", self.newer_run(801, event="workflow_dispatch", conclusion="failure")),
                           ("the evidence run itself", self.newer_run(700)),
                           ("fork pull request run", self.newer_run(800, head_repository={"full_name": "someone/elzoo"})),
                           ("string head repository", self.newer_run(801, head_repository="balungpisah/elzoo")),
                           ("no head repository", self.newer_run(802, head_repository=None)),
                           ("push event", self.newer_run(803, event="push")),
                           ("schedule event", self.newer_run(804, event="schedule")),
                           ("another workflow file", self.newer_run(805, path=".github/workflows/symbolic-gleam.yml")),
                           ("another head", self.newer_run(806, head_sha=B)),
                           ("string id on another head", self.newer_run("x", head_sha=B)),
                           ("not a run", None)):
            with self.subTest(label=label):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                self.fake.extra_head_runs = [run]
                self.q.process(79)
                self.assertTrue(self.fake.merged)

    def test_a_malformed_run_listing_before_the_merge_refuses(self):
        for pages in ([None], ["x"], [{"workflow_runs": None}], [{"workflow_runs": "x"}], [{}], {"workflow_runs": []}):
            with self.subTest(pages=pages):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                self.fake.head_run_pages = pages
                self.refuses("Invalid run pages|Invalid JSON")

    def test_a_newer_run_on_a_later_page_is_found(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        page1 = {"workflow_runs": [self.newer_run(700, head_repository={"full_name": queue.REPO})]}
        page2 = {"workflow_runs": [self.newer_run(900)]}
        self.fake.head_run_pages = [page1, page2]
        self.refuses("Run 900 on head .* is newer than the evidence run 700")

    def test_a_newer_run_with_an_unreadable_id_refuses(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.extra_head_runs = [self.newer_run("x")]
        self.refuses("Invalid run ID")

    def test_the_run_listing_before_the_merge_has_no_event_filter(self):
        # The skip decision lists by head_sha only; the check must see the same runs.
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.q.process(79)
        listing = [c[-1] for c in self.fake.calls if c[:2] == ["gh", "api"] and "head_sha=" in c[-1]
                   and "event=" not in c[-1]]
        self.assertEqual(1, len(listing))
        self.assertIn(f"head_sha={A}", listing[0])

    def test_the_dispatch_fallback_has_no_adopted_run_to_recheck(self):
        self.q.process(79)
        self.assertEqual((0, 0), (self.fake.head_prs_calls, self.fake.timeline_calls))

    def test_the_sibling_listing_asks_for_every_state_of_the_head_branch_of_this_repository(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.q.process(79)
        listing = next(c[-1] for c in self.fake.calls if c[:2] == ["gh", "api"] and "/pulls?head=" in c[-1])
        self.assertIn("head=balungpisah%3Atask%2FELZ-039", listing)
        self.assertIn("state=all", listing)

    def test_a_malformed_sibling_listing_refuses_the_merge(self):
        for pages in ({"number": 79}, [{"number": 79}], [None], "x"):
            with self.subTest(pages=pages):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                self.fake.head_prs_pages = pages
                self.refuses("Invalid pull request pages|Invalid JSON")

    def test_malformed_run_entries_are_ignored(self):
        self.fake.pr_runs = [None, "x", 7, {}, {"id": "9"}, self.fake.pr_run(700)]
        self.q.process(79)
        self.assertEqual(0, self.fake.dispatches)
        self.assertIn(f"run=700 jobs={jobs_text(200)}", self.fake.messages[-1])

    def test_the_latest_run_decides(self):
        # Two pull_request runs for the same head: the higher ID is adopted, so a newer failure is not hidden.
        self.fake.pr_runs = [self.fake.pr_run(700), self.fake.pr_run(710)]
        self.fake.run_changes = {"conclusion": "failure"}
        self.refuses("Run 710: failure")
        self.assertTrue(any("Stopped while awaiting run 710" in m for m in self.fake.messages))
        self.assertEqual(0, self.fake.dispatches)

    def test_a_failed_cancelled_or_unfinished_pull_request_run_never_merges(self):
        for change, pattern in (({"conclusion": "failure"}, "failure"), ({"conclusion": "cancelled"}, "cancelled"),
                                ({"conclusion": "timed_out"}, "timed_out"), ({"conclusion": None}, ".+"),
                                ({"status": "in_progress", "conclusion": None}, "Timed out")):
            with self.subTest(change=change):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                self.fake.run_changes = change
                self.refuses(pattern)

    def test_evidence_rules_apply_to_the_adopted_run_too(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        for label, setup in (("failed job", lambda f: f.job_changes.update(conclusion="failure")),
                             ("other runner", lambda f: f.job_changes.update(runner_name="symbolic-elzoo")),
                             ("no identity step", lambda f: f.job_changes.update(steps=[{"name": "Run mix check", "conclusion": "success"}])),
                             ("mix check skipped", lambda f: setattr(f, "steps", [{"name": "Run mix check", "conclusion": "skipped"}])),
                             ("affected marker", lambda f: setattr(f, "log", "ELZOO AFFECTED CHECK PASSED\nELZOO CHECK PASSED\n")),
                             ("only the affected marker", lambda f: setattr(f, "log", "ELZOO AFFECTED CHECK PASSED\n")),
                             ("no marker", lambda f: setattr(f, "log", "")),
                             ("other head", lambda f: f.job_changes.update(head_sha=B)),
                             ("second job", lambda f: setattr(f, "duplicate_job", True))):
            with self.subTest(label=label):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                setup(self.fake)
                self.refuses()

    def test_a_rerun_while_collecting_evidence_is_refused(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.rerun = True
        self.refuses()

    def test_a_listing_failure_fails_closed(self):
        self.fake.pr_run_listing_error = True
        self.refuses("listing failed")
        self.assertEqual(0, self.fake.dispatches)

    def test_the_head_changing_during_the_adopted_run_is_refused(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.move_head = True
        self.refuses()

    def test_the_queue_only_writes_the_conditional_branch_update_through_the_api(self):
        for stale in (False, True):
            with self.subTest(stale=stale):
                self.setUp()
                self.fake.stale = stale
                self.fake.pr_runs = [self.fake.pr_run(700, head_sha=B if stale else A)]
                self.q.process(79)
                writes = [c for c in self.fake.calls if c[:2] == ["gh", "api"] and not queue.is_read_only(c)]
                self.assertEqual([UPDATE_CMD] if stale else [], writes)
                self.assertFalse(hasattr(self.q, "cancel_duplicate_pr_run"))


class FreezeRule(unittest.TestCase):
    """ELZ-059: the queue refuses to merge while the latest completed push run of main is red and not classified."""

    def setUp(self):
        self.fake = Fake()
        self.q = self.fake.make_queue()

    def red(self, run_id=9001, conclusion="failure", **changes):
        run = dict(id=run_id, event="push", head_branch="main", status="completed", conclusion=conclusion,
                   path=".github/workflows/symbolic-check.yml")
        run.update(changes)
        return run

    def classify(self, run_id=9001, text=None, login="queue-user", cls="infrastructure"):
        body = text if text is not None else f"CI main status: freeze classification run={run_id} class={cls}"
        return {"body": body, "user": {"login": login}}

    def frozen(self, pattern="Main is frozen"):
        with self.assertRaisesRegex(queue.QueueError, pattern):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertEqual(0, self.fake.dispatches)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))
        self.assertFalse(self.fake.commands(UPDATE_PREFIX))

    def test_green_main_does_not_freeze(self):
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_a_logged_skip_is_a_success(self):
        # A push run that took the ELZ-058 skip path ends with conclusion success.
        self.fake.main_runs = [self.red(9000, "success"), self.red(9001, "success")]
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_a_red_unclassified_run_freezes_the_queue(self):
        for conclusion in ("failure", "timed_out", "cancelled", "neutral", "action_required", "startup_failure", None):
            with self.subTest(conclusion=conclusion):
                self.setUp()
                self.fake.main_runs = [self.red(9001, conclusion)]
                self.frozen(r"Main is frozen: the latest push run 9001 .* is %s and not classified" % conclusion)

    def test_the_message_says_how_to_classify(self):
        self.fake.main_runs = [self.red()]
        self.frozen("Comment on issue #98 as queue-user: 'CI main status: freeze classification run=9001 class=")

    def test_a_valid_classification_by_the_queue_login_lets_the_queue_continue(self):
        for cls in ("infrastructure", "defect", "conflict"):
            with self.subTest(cls=cls):
                self.setUp()
                self.fake.main_runs = [self.red()]
                self.fake.comments = [self.classify(cls=cls)]
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertTrue(any(f"classified as {cls} on issue #98" in m for m in self.fake.messages))

    def test_surrounding_whitespace_is_allowed_other_changes_are_not(self):
        self.fake.main_runs = [self.red()]
        self.fake.comments = [self.classify(text="  CI main status: freeze classification run=9001 class=defect \n")]
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_a_wrong_classification_does_not_unfreeze(self):
        self.fake.main_runs = [self.red()]
        wrong = {
            "wrong author": self.classify(login="someone-else"),
            "no author": {"body": "CI main status: freeze classification run=9001 class=defect", "user": None},
            "other run": self.classify(run_id=9000),
            "next run": self.classify(run_id=9002),
            "unknown class": self.classify(cls="flaky"),
            "capitalized class": self.classify(cls="Defect"),
            "extra words": self.classify(text="CI main status: freeze classification run=9001 class=defect, please"),
            "prefix text": self.classify(text="Note: CI main status: freeze classification run=9001 class=defect"),
            "no number": self.classify(text="CI main status: freeze classification run= class=defect"),
            "wrong phrase": self.classify(text="freeze classification run=9001 class=defect"),
            "no body": {"body": None, "user": {"login": "queue-user"}},
            "not a mapping": "x",
        }
        for label, comment in wrong.items():
            with self.subTest(label=label):
                self.setUp()
                self.fake.main_runs = [self.red()]
                self.fake.comments = [comment]
                self.frozen()

    def test_a_later_green_push_run_unfreezes(self):
        self.fake.main_runs = [self.red(9001), self.red(9002, "success")]
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_an_unfinished_newer_run_does_not_hide_the_red_one_or_the_green_one(self):
        self.fake.main_runs = [self.red(9001), self.red(9002, None, status="in_progress", run_attempt=1)]
        self.frozen("push run 9001")
        self.setUp()
        self.fake.main_runs = [self.red(9001, "success"), self.red(9002, None, status="in_progress", run_attempt=1)]
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_a_rerun_of_a_red_run_keeps_the_queue_frozen(self):
        # A re-run keeps the run ID; the listing shows it as unfinished with run_attempt > 1. The older green run
        # must not open main while the re-run has no result.
        self.fake.main_runs = [self.red(8999, "success"), self.red(9001, None, status="in_progress", run_attempt=2)]
        self.frozen("push run 9001")
        self.setUp()
        self.fake.main_runs = [self.red(8999, "success"), self.red(9001, None, status="queued", run_attempt=3)]
        self.frozen("push run 9001")
        self.setUp()
        # A classification of that run ID is honoured, as for a red run.
        self.fake.main_runs = [self.red(8999, "success"), self.red(9001, None, status="in_progress", run_attempt=2)]
        self.fake.comments = [self.classify(9001)]
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_an_unfinished_first_attempt_does_not_freeze(self):
        # The push run of the latest merge is normally in progress while the next pull request is processed.
        for status in ("in_progress", "queued", "waiting", "requested", "pending"):
            with self.subTest(status=status):
                self.setUp()
                self.fake.main_runs = [self.red(8999, "success"), self.red(9001, None, status=status, run_attempt=1)]
                self.q.process(79)
                self.assertTrue(self.fake.merged)

    def test_an_unfinished_run_without_a_readable_attempt_keeps_the_queue_frozen(self):
        # A listing that cannot show whether a run is a re-run fails closed.
        for attempt in (None, "2", "1", True, False, 0, -1, 1.0, [], {}):
            with self.subTest(attempt=attempt):
                self.setUp()
                self.fake.main_runs = [self.red(8999, "success"), self.red(9001, None, status="in_progress", run_attempt=attempt)]
                self.frozen("push run 9001")

    def test_an_unfinished_run_without_an_attempt_field_keeps_the_queue_frozen(self):
        run = self.red(9001, None, status="in_progress")
        self.fake.main_runs = [self.red(8999, "success"), run]
        self.frozen("push run 9001")

    def test_a_newer_completed_run_replaces_the_rerun(self):
        self.fake.main_runs = [self.red(9001, None, status="in_progress", run_attempt=2), self.red(9002, "success")]
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_other_events_branches_and_workflows_do_not_count(self):
        self.fake.main_runs = [self.red(9001, "success"),
                               self.red(9002, "failure", event="pull_request"),
                               self.red(9003, "failure", head_branch="task/ELZ-040"),
                               dict(self.red(9004, "failure"), path=".github/workflows/symbolic-gleam.yml"),
                               "x", None, {}]
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_api_failures_fail_closed(self):
        self.fake.main_listing_error = True
        self.frozen("main listing failed")
        self.setUp()
        self.fake.main_runs = [self.red()]
        self.fake.comments_error = True
        self.frozen("comments failed")
        self.setUp()
        self.fake.main_runs = [self.red()]
        self.fake.login = ""
        self.frozen("Invalid authenticated login")
        self.setUp()
        self.fake.main_runs = [self.red()]
        self.fake.login = "bad login; rm"
        self.frozen("Invalid authenticated login")

    def test_no_completed_push_run_fails_closed(self):
        for runs in ([], [self.red(9001, None, status="in_progress")], [self.red(9001, "success", event="pull_request")]):
            with self.subTest(runs=len(runs)):
                self.setUp()
                self.fake.main_runs = runs
                self.frozen("cannot tell whether main is green")

    def test_main_turning_red_during_the_check_stops_the_merge(self):
        self.fake.main_red_from_call = 2   # the first read (at the start) is green, the read before the merge is red
        self.fake.pr_runs = [self.fake.pr_run(700)]
        with self.assertRaisesRegex(queue.QueueError, "Main is frozen"):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_the_freeze_reads_the_push_runs_of_the_backend_workflow_on_main(self):
        self.q.process(79)
        listing = next(c[-1] for c in self.fake.calls if c[:2] == ["gh", "api"] and "event=push" in c[-1])
        self.assertIn("/workflows/symbolic-check.yml/runs?", listing)
        self.assertIn("branch=main", listing)


class GleamPathGate(unittest.TestCase):
    """ELZ-059: the Gleam pull_request run is required only when the pull request changes a Gleam path."""

    def setUp(self):
        self.fake = Fake()
        self.q = self.fake.make_queue()

    def gleam_listing_calls(self):
        return [c for c in self.fake.calls if c[:2] == ["gh", "api"] and "symbolic-gleam.yml/runs" in c[-1]]

    def test_a_change_without_a_gleam_path_needs_no_gleam_run(self):
        self.fake.diff_paths = ["docs/development/10-symbolic-ci.md", "tasks/ELZ-059.md", "lib/mix/tasks/check.ex"]
        self.fake.gleam_missing = True   # a missing Gleam run would stop the queue if it were required
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual([], self.gleam_listing_calls())
        self.assertTrue(any(m.startswith("Gleam run not required for PR #79: 3 changed paths, none a Gleam path")
                            for m in self.fake.messages))
        self.assertEqual(f"ELZOO GLEAM GATE not required pr=79 head={A} (3 changed paths, none a Gleam path)",
                         self.fake.messages[-2])
        self.assertFalse(any(m.startswith("ELZOO GLEAM EVIDENCE") for m in self.fake.messages))

    def test_each_gleam_path_requires_the_gleam_run(self):
        for path in ("spikes/gleam_ui/src/gleam_ui.gleam", "spikes/gleam_ui/package-lock.json", "spikes/gleam_ui/a/b/c.txt",
                     "spikes/gleam_ui", ".github/workflows/symbolic-gleam.yml", "scripts/check-ci-runners.py",
                     "scripts/test-ci-runners.py"):
            with self.subTest(path=path):
                self.setUp()
                self.fake.diff_paths = ["docs/a.md", path, "tasks/b.md"]
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertTrue(self.gleam_listing_calls())
                self.assertTrue(any(m.startswith("ELZOO GLEAM EVIDENCE") for m in self.fake.messages))

    def test_a_required_gleam_run_that_is_missing_stops_the_queue(self):
        self.fake.diff_paths = ["spikes/gleam_ui/src/gleam_ui.gleam"]
        self.fake.gleam_missing = True
        with self.assertRaisesRegex(queue.QueueError, "Timed out: Gleam pull_request run on exact head"):
            self.q.process(79)
        self.assertFalse(self.fake.merged)

    def test_look_alike_paths_are_not_gleam_paths(self):
        for path in ("spikes/gleam_uix/a.gleam", "spikes/gleam_ui_notes.md", "docs/spikes/gleam_ui/a", "x/spikes/gleam_ui/a",
                     ".github/workflows/symbolic-gleam.yml.bak", ".github/workflows/symbolic-check.yml",
                     "scripts/check-ci-runners.pyc", "scripts/check-ci-runners.py.orig", "scripts/test-ci-skip.py",
                     "Spikes/gleam_ui/a"):
            with self.subTest(path=path):
                self.setUp()
                self.fake.diff_paths = [path]
                self.fake.gleam_missing = True
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertEqual([], self.gleam_listing_calls())

    def test_a_bad_path_list_fails_closed_to_gleam_required(self):
        for label, setup, reason in (
                ("git diff failed", lambda f: setattr(f, "diff_error", True), "path list failed"),
                ("empty list", lambda f: setattr(f, "diff_paths", []), "empty path list"),
                ("absolute path", lambda f: setattr(f, "diff_paths", ["/etc/x"]), "changes /etc/x"),
                ("parent path", lambda f: setattr(f, "diff_paths", ["../x"]), "changes ../x"),
                ("newline in path", lambda f: setattr(f, "diff_paths", ["docs/a\nb"]), "changes"),
                ("backslash in path", lambda f: setattr(f, "diff_paths", ["docs\\a"]), "changes")):
            with self.subTest(label=label):
                self.setUp()
                setup(self.fake)
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertTrue(self.gleam_listing_calls(), label)
                self.assertTrue(any(m.startswith("ELZOO GLEAM EVIDENCE") for m in self.fake.messages))

    def test_the_path_list_comes_from_git_with_renames_listed_as_two_paths(self):
        self.q.process(79)
        self.assertEqual([["git", "diff", "--name-only", "-z", "--no-renames",
                           f"{M}...refs/remotes/origin/task/ELZ-039"]], self.fake.diff_calls)

    def test_the_path_list_is_taken_against_the_main_sha_of_the_canonical_repository(self):
        self.fake.canonical_main = "d" * 40
        self.q.process(79)
        self.assertEqual("d" * 40 + "...refs/remotes/origin/task/ELZ-039", self.fake.diff_calls[0][-1])

    def test_a_rename_out_of_a_gleam_path_still_requires_the_gleam_run(self):
        # With --no-renames git lists the old path as a deletion, so moving a file out of spikes/gleam_ui/ counts.
        self.fake.diff_paths = ["spikes/gleam_ui/src/old.gleam", "docs/new.gleam"]
        self.q.process(79)
        self.assertTrue(any(m.startswith("ELZOO GLEAM EVIDENCE") for m in self.fake.messages))


class RequiredChecksBeforeMerge(unittest.TestCase):
    """ELZ-368: the queue merges only once each required check of main is complete and green on the exact head,
    also gleam-hosted when no Gleam path changed (#877 at f02dfea4, #881 at 65d099b5)."""

    def setUp(self):
        self.fake = Fake()
        self.fake.diff_paths = ["scripts/merge-queue.py"]   # no Gleam path: the Gleam run is not evidence
        self.q = self.fake.make_queue(timeout=600)

    def index(self, predicate):
        return [i for i, call in enumerate(self.fake.calls) if predicate(call)]

    def refuses(self, pattern):
        with self.assertRaisesRegex(queue.QueueError, pattern):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertEqual([], self.fake.commands(["gh", "pr", "merge"]))

    def test_a_running_gleam_check_is_awaited_when_the_gleam_run_is_not_required(self):
        f = self.fake
        f.check_runs["gleam-hosted"] = [[f.check_run(700, "gleam-hosted", status="in_progress")]] * 3 + [
            [f.check_run(700, "gleam-hosted")]]
        self.q.process(79)
        self.assertTrue(f.merged)
        self.assertTrue(any(m.startswith("Gleam run not required for PR #79") for m in f.messages))
        self.assertEqual(3, f.messages.count(f"Waiting: required check gleam-hosted on head {A[:7]} status=in_progress"))
        self.assertEqual(["check-hosted", "gleam-hosted"] * 4, f.check_run_calls)
        self.assertIn(["gh", "api", "--paginate", "--slurp",
                       f"repos/{queue.REPO}/commits/{A}/check-runs?check_name=gleam-hosted&filter=all&per_page=100"],
                      f.calls)
        # The checks before the merge (head, main, freeze) are read after the wait, not before it.
        listing = self.index(lambda c: "/check-runs?" in c[-1])[-1]
        merge = self.index(lambda c: c[:3] == ["gh", "pr", "merge"])[0]
        for later in (lambda c: c[:2] == ["git", "fetch"], lambda c: c[:3] == ["gh", "pr", "view"],
                      lambda c: "event=push" in c[-1] and "head_sha=" not in c[-1]):
            self.assertTrue(any(listing < i < merge for i in self.index(later)))

    def test_a_required_check_that_has_not_started_is_awaited(self):
        f = self.fake
        f.check_runs["gleam-hosted"] = [[], [], [f.check_run(700, "gleam-hosted")]]
        self.q.process(79)
        self.assertTrue(f.merged)
        self.assertEqual(2, f.messages.count(f"Waiting: required check gleam-hosted on head {A[:7]} status=not started"))

    def test_a_required_check_that_does_not_pass_stops_with_a_clear_message(self):
        for name in ("check-hosted", "gleam-hosted"):
            for conclusion in ("failure", "cancelled", "timed_out", "skipped", "neutral", "action_required", None):
                with self.subTest(name=name, conclusion=conclusion):
                    self.setUp()
                    self.fake.check_runs[name] = [[self.fake.check_run(700, name, conclusion=conclusion)]]
                    self.refuses(rf"^Required check {name} \(check run 700\) on head {A} concluded {conclusion}; "
                                 "branch protection refuses the merge; refusing$")

    def test_a_required_check_that_never_completes_times_out_without_a_merge(self):
        for listing, status in (([{"status": "queued"}], "queued"), ([{"status": "in_progress"}], "in_progress"),
                                ([], "not started")):
            with self.subTest(status=status):
                self.setUp()
                self.fake.check_runs["gleam-hosted"] = [[self.fake.check_run(700, "gleam-hosted", **change)
                                                         for change in listing]]
                self.refuses(f"^Timed out: required check gleam-hosted on head {A[:7]} status={status}$")

    def test_the_newest_check_run_of_a_name_decides(self):
        f = self.fake
        old_red, new_green = f.check_run(700, "gleam-hosted", conclusion="failure"), f.check_run(701, "gleam-hosted")
        f.check_runs["gleam-hosted"] = [[new_green, old_red]]
        self.q.process(79)
        self.assertTrue(f.merged)
        for runs, pattern in (([f.check_run(701, "gleam-hosted", conclusion="failure"), f.check_run(700, "gleam-hosted")],
                               "check run 701.* concluded failure"),
                              ([f.check_run(700, "gleam-hosted"), f.check_run(701, "gleam-hosted", status="in_progress")],
                               "Timed out: required check gleam-hosted .* status=in_progress")):
            with self.subTest(pattern=pattern):
                self.setUp()
                self.fake.check_runs["gleam-hosted"] = [runs]
                self.refuses(pattern)

    def test_a_rerun_of_a_passed_check_during_a_later_wait_is_seen(self):
        f = self.fake
        green, rerun = f.check_run(700, "check-hosted"), f.check_run(701, "check-hosted", status="in_progress")
        f.check_runs["gleam-hosted"] = [[f.check_run(710, "gleam-hosted", status="in_progress")],
                                        [f.check_run(710, "gleam-hosted")]]
        f.check_runs["check-hosted"] = [[green], [green, rerun], [green, f.check_run(701, "check-hosted", conclusion="failure")]]
        self.refuses(rf"^Required check check-hosted \(check run 701\) on head {A} concluded failure; ")
        self.setUp()
        f = self.fake
        f.check_runs["gleam-hosted"] = [[f.check_run(710, "gleam-hosted", status="in_progress")],
                                        [f.check_run(710, "gleam-hosted")]]
        f.check_runs["check-hosted"] = [[green], [green, rerun], [green, f.check_run(701, "check-hosted")]]
        self.q.process(79)
        self.assertTrue(f.merged)
        self.assertIn(f"Waiting: required check check-hosted on head {A[:7]} status=in_progress", f.messages)

    def test_only_a_check_run_of_the_exact_head_name_and_app_counts(self):
        def runs(f):
            return [f.check_run(705, "gleam-hosted", head_sha=B), f.check_run(704, "gleam-hosted", app={"id": 1}),
                    f.check_run(703, "gleam-hosted", app=None), f.check_run(702, "gleam-hosted-2"),
                    f.check_run(700, "gleam-hosted", status="in_progress")]
        self.fake.check_runs["gleam-hosted"] = [runs(self.fake)]
        self.refuses("Timed out: required check gleam-hosted .* status=in_progress")
        for any_source in (None, -1):
            with self.subTest(app_id=any_source):
                # A required check of any source counts a check run of any app.
                self.setUp()
                self.fake.protection["required_status_checks"]["checks"][1]["app_id"] = any_source
                self.fake.check_runs["gleam-hosted"] = [runs(self.fake)]
                self.q.process(79)
                self.assertTrue(self.fake.merged)

    def test_the_required_checks_are_those_of_the_protection_of_main(self):
        self.fake.protection["required_status_checks"]["checks"].append({"app_id": 15368, "context": "check-extra"})
        self.fake.check_runs["check-extra"] = [[]]
        self.refuses("Timed out: required check check-extra .* status=not started")
        self.setUp()
        self.fake.protection["required_status_checks"]["checks"] = []
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual([], self.fake.check_run_calls)

    def test_an_unreadable_protection_or_check_run_listing_refuses(self):
        checks = lambda *items: {"protection": {"required_status_checks": {"checks": list(items)}}}
        for branch in ({}, {"protection": None}, {"protection": {}}, {"protection": {"required_status_checks": None}},
                       {"protection": {"required_status_checks": {"checks": "check-hosted"}}},
                       checks({"context": ""}), checks({"context": 5}), checks("check-hosted"),
                       checks({"context": "check-hosted", "app_id": "15368"}),
                       checks({"context": "check-hosted", "app_id": True}), []):
            with self.subTest(branch=branch):
                self.setUp()
                self.fake.branch = branch
                self.refuses("^Unreadable required status checks of main; refusing$")
        for pages, pattern in (({"check_runs": []}, "Invalid check run pages"), ([[]], "Invalid check run pages"),
                               ([{"check_runs": None}], "Invalid check run pages"),
                               ([{"check_runs": [self.fake.check_run("700", "check-hosted")]}],
                                "Invalid check run ID")):
            with self.subTest(pages=pages):
                self.setUp()
                self.fake.check_run_pages = pages
                self.refuses(pattern)


class PieceFastPath(unittest.TestCase):
    """Small gate: a run that passed the small gate (check-piece) is evidence only when the queue's own classifier
    says Piece-only, on the exact head, on a hosted runner, with the piece marker and no other marker."""

    PIECE_PATHS = ("pieces/core/port/lib/port.ex", "registry/catalogue.json", "docs/plans/release-plan.json")

    def setUp(self):
        self.fake = Fake()
        self.q = self.fake.make_queue()

    def piece_pr(self, run_id=700, paths=PIECE_PATHS):
        self.fake.pr_runs = [self.fake.pr_run(run_id)]
        self.fake.piece_runs = {run_id}
        self.fake.diff_paths = list(paths)

    def refuses(self, pattern):
        with self.assertRaisesRegex(queue.QueueError, pattern):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def piece_line(self, run=700):
        jobs = ",".join(f"{name}:{5000 + position}" for position, name in enumerate(Fake.ALL))
        return (f"ELZOO MERGE EVIDENCE pr=79 run={run} jobs={jobs} head={A} merge={M} "
                "mode=piece (small gate; the full check is the push run on main)")

    def test_a_piece_run_with_a_piece_change_merges_on_the_small_gate(self):
        self.piece_pr()
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual(0, self.fake.dispatches)
        self.assertEqual(self.piece_line(), self.fake.messages[-1])
        # Once after the evidence and once right before the merge, and the text-only classification before each
        # of the two freeze reads (ELZ-554).
        self.assertEqual(4, len(self.fake.raw_diff_calls))

    def test_the_marker_of_the_queue_is_the_marker_of_mix_check(self):
        source = (ROOT / "lib/elzoo/check_selection.ex").read_text()
        self.assertIn(f'def success_marker(%{{mode: :piece}}),\n    do: "{queue.PIECE_MARKER}"', source)

    def test_the_small_gate_does_not_wait_for_the_push_run_of_the_current_main(self):
        # A pending current main is allowed when an older first-parent push covers the window.
        for runs in ([self.fake.main_head_run(status="in_progress", conclusion=None)], [],
                     [self.fake.main_head_run(conclusion="failure")]):
            with self.subTest(runs=runs):
                self.setUp()
                self.piece_pr()
                self.fake.first_parent_chain = [M, B]
                self.fake.covering_runs = {M: runs, B: [self.fake.main_head_run(head_sha=B)]}
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertFalse(any(m.startswith("Waiting: push run of main") for m in self.fake.messages))

    def test_the_window_counts_all_first_parent_commits_at_four_and_five(self):
        for count in (0, 1, 2, 3, 4, 5):
            with self.subTest(count=count):
                self.setUp()
                self.piece_pr()
                self.fake.first_parent_chain = [M, A, B, "d" * 40, "e" * 40, "f" * 40][:count + 1]
                cover = self.fake.first_parent_chain[-1]
                self.fake.covering_runs = {cover: [self.fake.main_head_run(head_sha=cover)]}
                if count < 5:
                    self.q.process(79)
                    self.assertTrue(self.fake.merged)
                else:
                    self.refuses(f"covering SHA={cover} count=5")
                self.assertEqual(0, self.fake.dispatches)

    def test_a_new_covering_push_reopens_the_window(self):
        self.piece_pr()
        self.fake.first_parent_chain = [M, A, B, "d" * 40, "e" * 40, "f" * 40]
        self.fake.covering_runs = {"f" * 40: [self.fake.main_head_run(head_sha="f" * 40)]}
        self.refuses("count=5")
        self.fake.covering_runs[B] = [self.fake.main_head_run(9001, head_sha=B)]
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_second_parent_success_does_not_cover_main(self):
        self.piece_pr()
        self.fake.first_parent_chain = [M, B]
        self.fake.covering_runs = {A: [self.fake.main_head_run(head_sha=A)]}
        self.refuses("No successful covering main push")

    def test_missing_failed_pending_or_unreadable_covering_evidence_refuses(self):
        for runs in ([], [self.fake.main_head_run(conclusion="failure")],
                     [self.fake.main_head_run(status="in_progress", conclusion=None, run_attempt=2)],
                     [self.fake.main_head_run(), self.fake.main_head_run(9001, conclusion="failure")],
                     [self.fake.main_head_run(), self.fake.main_head_run(9001, status="queued", conclusion=None)]):
            with self.subTest(runs=runs):
                self.setUp()
                self.piece_pr()
                self.fake.main_head_runs = runs
                self.refuses("No successful covering main push")
        for error in ("main_head_error", "main_head_raw"):
            with self.subTest(error=error):
                self.setUp()
                self.piece_pr()
                setattr(self.fake, error, True)
                self.refuses("main head listing failed|Invalid push run listing")

    def test_covering_push_is_rechecked_immediately_before_merge(self):
        self.piece_pr()
        self.fake.first_parent_chain = [M, A, B, "d" * 40, "e" * 40, "f" * 40]
        self.fake.main_head_runs_later = [
            self.fake.main_head_run(status="in_progress", conclusion=None, run_attempt=2),
            self.fake.main_head_run(8999, head_sha="f" * 40)]
        self.refuses(f"covering SHA={'f' * 40} count=5")
        self.assertEqual(0, self.fake.dispatches)

    def test_a_frozen_main_refuses_the_small_gate_merge(self):
        self.piece_pr()
        self.fake.main_runs = [dict(id=9000, event="push", head_branch="main", status="completed",
                                    conclusion="failure", path=".github/workflows/symbolic-check.yml")]
        self.refuses("Main is frozen")
        # Main turns red between the evidence and the merge: the second freeze check refuses.
        self.setUp()
        self.piece_pr()
        self.fake.main_red_from_call = 2
        self.refuses("Main is frozen")

    def test_a_change_that_the_queue_does_not_classify_as_piece_only_needs_a_full_run(self):
        for label, paths in (("shared path", self.PIECE_PATHS + ("lib/elzoo/export.ex",)),
                             ("test helper", ("pieces/core/port/lib/port.ex", "pieces/test_helper.exs")),
                             ("workflow", ("pieces/core/port/lib/port.ex", ".github/workflows/symbolic-check.yml")),
                             ("no Piece path", ("registry/catalogue.json", "docs/a.md")),
                             ("file directly below pieces", ("pieces/core/README.md",)),
                             ("mix.lock", ("pieces/core/port/lib/port.ex", "mix.lock"))):
            with self.subTest(label=label):
                self.setUp()
                self.q = self.fake.make_queue(timeout=3600)
                self.piece_pr(paths=paths)
                self.q.process(79)
                self.assertEqual(1, self.fake.dispatches)
                self.assertTrue(any("does not accept it" in m for m in self.fake.messages))
                self.assertNotIn("mode=piece", self.fake.messages[-1])

    def test_a_rename_symlink_or_submodule_entry_needs_a_full_run(self):
        for label, entries in (("raw rename", [("100644", "100644", "R100", "pieces/core/port/lib/port.ex")]),
                               ("symlink", [("000000", "120000", "A", "pieces/core/port/lib/link.ex")]),
                               ("submodule", [("000000", "160000", "A", "pieces/core/port/vendor")]),
                               ("rename out of a Piece", [("100644", "000000", "D", "pieces/core/port/lib/port.ex"),
                                                          ("000000", "100644", "A", "lib/port.ex")])):
            with self.subTest(label=label):
                self.setUp()
                self.q = self.fake.make_queue(timeout=3600)
                self.piece_pr()
                self.fake.raw_entries = entries
                self.q.process(79)
                self.assertEqual(1, self.fake.dispatches)
                self.assertNotIn("mode=piece", self.fake.messages[-1])

    def test_a_missing_classifier_needs_a_full_run(self):
        self.piece_pr()
        self.q = self.fake.make_queue(timeout=3600)
        saved = queue.CLASSIFIER
        queue.CLASSIFIER = None
        try:
            self.q.process(79)
        finally:
            queue.CLASSIFIER = saved
        self.assertEqual(1, self.fake.dispatches)
        self.assertNotIn("mode=piece", self.fake.messages[-1])

    def test_a_classification_that_changes_before_the_merge_refuses(self):
        self.piece_pr()
        self.fake.raw_paths_later = list(self.PIECE_PATHS) + ["lib/elzoo/export.ex"]
        self.refuses("no longer matches the queue's own classification")

    def test_the_dispatched_full_run_must_not_have_the_piece_shape(self):
        self.piece_pr(paths=self.PIECE_PATHS + ("lib/elzoo/export.ex",))
        self.q = self.fake.make_queue(timeout=3600)
        self.fake.piece_runs = {700, 101}
        self.refuses("Small gate run refused here")

    def test_the_small_gate_is_evidence_only_on_a_pull_request_run(self):
        # No pull_request run: the queue dispatches; a dispatch run with the piece shape is no evidence.
        self.fake.diff_paths = list(self.PIECE_PATHS)
        self.fake.piece_runs = {101}
        self.q = self.fake.make_queue(timeout=3600)
        self.refuses("only on a pull_request run")

    def test_the_piece_job_needs_the_exact_head_a_hosted_runner_and_this_attempt(self):
        for label, change, pattern in (
                ("other head", {"head_sha": B}, "exact head"),
                ("other run", {"run_id": 1}, "exact head"),
                ("failed", {"conclusion": "failure"}, "exact head"),
                ("self-hosted", {"runner_name": "elzoo-host-1", "runner_group_name": "Default"}, "Unapproved hosted runner"),
                ("other label", {"labels": ["self-hosted"]}, "Unapproved hosted runner"),
                ("earlier attempt", {"started_at": "2026-11-09T00:00:00Z"}, "did not run in this attempt"),
                ("no identity step", {"steps": [{"name": "Run the small gate", "conclusion": "success"}]}, "identity step")):
            with self.subTest(label=label):
                self.setUp()
                self.piece_pr()
                self.fake.jobs_changes = {"check-piece": change}
                self.refuses(pattern)

    def test_every_step_of_the_small_gate_must_be_green_once(self):
        gate = {"name": "Verify the GitHub-hosted runner", "conclusion": "success"}
        for label, steps in (("missing", [gate]), ("failed", [gate, {"name": "Run the small gate", "conclusion": "failure"}]),
                             ("skipped", [gate, {"name": "Run the small gate", "conclusion": "skipped"}]),
                             ("twice", [gate] + [{"name": "Run the small gate", "conclusion": "success"}] * 2)):
            with self.subTest(job="check-piece", label=label):
                self.setUp()
                self.piece_pr()
                self.fake.jobs_changes = {"check-piece": {"steps": steps}}
                self.refuses("Small gate step")
        classify = {"name": "Classify the change", "conclusion": "success"}
        docs = {"name": "Docs-only check", "conclusion": "skipped"}
        for label, steps, pattern in (
                ("piece classification missing", [classify, docs], "Piece classification step"),
                ("piece classification failed", [classify, {"name": "Classify a Piece change", "conclusion": "failure"}, docs],
                 "Piece classification step"),
                ("docs-only check ran", [classify, {"name": "Classify a Piece change", "conclusion": "success"},
                                         {"name": "Docs-only check", "conclusion": "success"}], "Docs-only step ran"),
                ("classification failed", [{"name": "Classify the change", "conclusion": "failure"},
                                           {"name": "Classify a Piece change", "conclusion": "success"}, docs],
                 "Classification step")):
            with self.subTest(job="check-plan", label=label):
                self.setUp()
                self.piece_pr()
                self.fake.piece_steps = steps
                self.refuses(pattern)

    def test_the_piece_marker_and_no_other_marker(self):
        stamp = "2026-11-12T05:00:00.0000000Z "
        marker = stamp + queue.PIECE_MARKER + "\n"
        bad_piece_logs = {
            "no marker": "",
            "marker inside a line": stamp + "echo " + queue.PIECE_MARKER + "\n",
            "shortened marker": stamp + "ELZOO PIECE CHECK PASSED\n",
            "pre-ELZ-603 marker": stamp + "ELZOO PIECE CHECK PASSED (small gate; a selected check, not the full check; see LIMIT)\n",
            "duplicate new marker": marker + marker,
            "new and old markers": marker + stamp + "ELZOO PIECE CHECK PASSED (small gate; a selected check, not the full check; see LIMIT)\n",
            "affected marker": marker + stamp + "ELZOO AFFECTED CHECK PASSED (not full consumer acceptance)\n",
            "full marker": marker + stamp + "ELZOO CHECK PASSED\n",
            "part marker": marker + stamp + "ELZOO ROOT SUITE PASSED\n",
            "docs-only marker": marker + stamp + "ELZOO DOCS-ONLY CHECK PASSED\n",
        }
        for label, log in bad_piece_logs.items():
            with self.subTest(job="check-piece", label=label):
                self.setUp()
                self.piece_pr()
                self.fake.piece_log = log
                self.refuses("small gate marker|marker is present in a small gate run")
        plan = self.fake.piece_plan_log
        bad_plan_logs = {
            "no piece plan line": stamp + "ELZOO PLAN: run=false skip=false docs_only=false\n",
            "plan says run=true": stamp + "ELZOO PLAN: run=true skip=false docs_only=false\n"
                                  + stamp + "ELZOO PIECE PLAN: piece=true piece_only=true\n",
            "plan says docs_only=true": stamp + "ELZOO PLAN: run=false skip=false docs_only=true\n"
                                        + stamp + "ELZOO PIECE PLAN: piece=true piece_only=true\n",
            "piece=false": stamp + "ELZOO PLAN: run=false skip=false docs_only=false\n"
                           + stamp + "ELZOO PIECE PLAN: piece=false piece_only=true\n",
            "full marker in the plan": plan + stamp + "ELZOO CHECK PASSED\n",
            "docs-only marker in the plan": plan + stamp + "ELZOO DOCS-ONLY CHECK PASSED\n",
            "piece marker in the plan": plan + marker,
        }
        for label, log in bad_plan_logs.items():
            with self.subTest(job="check-plan", label=label):
                self.setUp()
                self.piece_pr()
                self.fake.piece_plan_log = log
                self.refuses("plan lines|marker is present in a small gate run|printed outside check-piece")
        for label, log in (("full marker", stamp + "ELZOO CHECK PASSED\n"), ("piece marker", marker)):
            with self.subTest(job="check-hosted", label=label):
                self.setUp()
                self.piece_pr()
                self.fake.logs_by_job = {"check-hosted": log}
                self.refuses("marker is present in a small gate run|printed outside check-piece")

    def test_a_work_job_beside_the_small_gate_is_no_shape(self):
        for name in ("check-root", "check-consumers-db", "check-consumers"):
            with self.subTest(job=name):
                self.setUp()
                self.piece_pr()
                self.fake.jobs_changes = {name: dict(conclusion="success", steps=[
                    {"name": "Verify the GitHub-hosted runner", "conclusion": "success"},
                    {"name": "Run mix check", "conclusion": "success"}])}
                self.refuses("work jobs ran beside it")

    def test_a_full_run_in_which_check_piece_also_ran_is_no_evidence(self):
        self.fake.jobs_changes = {"check-piece": dict(conclusion="success", steps=[
            {"name": "Verify the GitHub-hosted runner", "conclusion": "success"},
            {"name": "Run the small gate", "conclusion": "success"}])}
        self.refuses("check-piece ran in a full run")

    def test_a_piece_marker_in_a_full_or_docs_only_run_is_refused(self):
        stamp = "2026-11-12T05:00:00.0000000Z "
        self.fake.logs_by_job = {"check-root": stamp + "ELZOO ROOT SUITE PASSED\n" + stamp + queue.PIECE_MARKER + "\n"}
        self.refuses("Small gate marker present in a full run")
        self.setUp()
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.docs_runs = {700}
        self.fake.diff_paths = ["docs/a.md"]
        self.fake.docs_log = self.fake.docs_log + stamp + queue.PIECE_MARKER + "\n"
        self.refuses("Small gate marker present in a docs-only run")

    def test_the_piece_job_must_be_in_the_listing_once(self):
        self.piece_pr()
        self.fake.drop_jobs = {"check-piece"}
        self.refuses("Expected exactly the five backend jobs and check-piece")
        # A full run of the five-job workflow (before the small gate) is no evidence either.
        self.setUp()
        self.fake.drop_jobs = {"check-piece"}
        self.refuses("Expected exactly the five backend jobs and check-piece")


class DocsOnlyFastPath(unittest.TestCase):
    """ELZ-071: a run that passed the short docs-only check is evidence only when the queue's own classifier agrees."""

    def setUp(self):
        self.fake = Fake()
        self.q = self.fake.make_queue()

    def docs_pr(self, run_id=700, paths=("docs/a.md", "tasks/ELZ-1.md")):
        self.fake.pr_runs = [self.fake.pr_run(run_id)]
        self.fake.docs_runs = {run_id}
        self.fake.diff_paths = list(paths)

    def test_echoed_spike_marker_is_neutral_but_output_is_refused(self):
        for job in ("check-plan", "check-hosted"):
            with self.subTest(job=job):
                self.setUp()
                self.docs_pr()
                original = (self.fake.job_log(self.fake.job_id(400, job)) if job == "check-plan"
                            else step_script_log("Require every job"))
                self.fake.logs_by_job[job] = original + step_script_log("Record the spike check")
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertIn("mode=docs-only", self.fake.messages[-1])
                self.setUp()
                self.docs_pr()
                self.fake.logs_by_job[job] = original + queue.SPIKE_MARKER + "\n"
                self.refuses("Spike marker present outside")

    def refuses(self, pattern):
        with self.assertRaisesRegex(queue.QueueError, pattern):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_a_docs_only_run_with_a_documentation_change_merges_on_the_short_check(self):
        self.docs_pr()
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual(0, self.fake.dispatches)
        self.assertEqual(merge_line(700, 400) + " mode=docs-only",
                         self.fake.messages[-1])
        # No Gleam path in the change: the Gleam run is not required.
        self.assertTrue(any(m.startswith("Gleam run not required for PR #79") for m in self.fake.messages))
        self.assertTrue(any(m.startswith("ELZOO GLEAM GATE not required") for m in self.fake.messages))

    def test_agents_md_is_documentation_for_the_queue_too(self):
        # ELZ-073 scope addition (owner, 2026-11-09): the queue's own classifier accepts AGENTS.md (the one-code-path
        # test above keeps a code path next to it a full run).
        for paths in (["AGENTS.md"], ["AGENTS.md", "docs/a.md"]):
            with self.subTest(paths=paths):
                self.setUp()
                self.docs_pr(paths=paths)
                self.fake.raw_paths = paths
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertEqual(0, self.fake.dispatches)
                self.assertTrue(self.fake.messages[-1].endswith(" mode=docs-only"))

    def test_the_queue_classifies_the_exact_head_sha_with_the_main_sha_of_the_canonical_repository(self):
        self.docs_pr()
        self.fake.canonical_main = "d" * 40
        self.q.process(79)
        head = self.fake.pr["headRefOid"]
        expected = ["git", "diff", "--raw", "-z", "--no-renames", "--no-abbrev", "--ignore-submodules=none",
                    "--no-relative", "d" * 40 + "..." + head, "--"]
        self.assertEqual(expected, queue.CLASSIFIER.diff_argv("d" * 40, head))
        # ELZ-554: the exact head SHA that fetch() validated, never the branch ref. The text-only classification
        # before each freeze read, once after the evidence and once right before the merge.
        self.assertEqual([expected] * 4, self.fake.raw_diff_calls)

    # --- review of PR #135, finding 1: a documentation merge must not hide a main that is red or unfinished -----
    def test_the_short_check_needs_a_main_whose_push_run_completed_with_success(self):
        for label, runs in (
                ("red", [self.fake.main_head_run(conclusion="failure")]),
                ("cancelled", [self.fake.main_head_run(conclusion="cancelled")]),
                ("timed out", [self.fake.main_head_run(conclusion="timed_out")]),
                ("skipped", [self.fake.main_head_run(conclusion="skipped")]),
                ("no conclusion", [self.fake.main_head_run(conclusion=None)]),
                ("no run at all", []),
                ("newest is red, older is green", [self.fake.main_head_run(9000), self.fake.main_head_run(9001, conclusion="failure")]),
                ("another event only", [self.fake.main_head_run(event="workflow_dispatch")]),
                ("another branch only", [self.fake.main_head_run(head_branch="task/ELZ-040")]),
                ("another commit only", [self.fake.main_head_run(head_sha="e" * 40)]),
                ("another workflow only", [self.fake.main_head_run(path=".github/workflows/symbolic-gleam.yml")]),
                ("odd entries only", [None, "x", 7, {}])):
            with self.subTest(label=label):
                self.setUp()
                self.q = self.fake.make_queue(timeout=3600)
                self.docs_pr()
                self.fake.main_head_runs = runs
                self.q.process(79)
                self.assertEqual(1, self.fake.dispatches, label)
                self.assertTrue(any("push run of the current main is not a completed success" in m for m in self.fake.messages))
                self.assertNotIn("mode=docs-only", self.fake.messages[-1])

    def test_the_newest_push_run_of_main_decides(self):
        self.docs_pr()
        self.fake.main_head_runs = [self.fake.main_head_run(9000, conclusion="failure"), self.fake.main_head_run(9001)]
        self.q.process(79)     # a red run, then the green re-run result with a higher ID
        self.assertEqual(0, self.fake.dispatches)
        self.assertIn("mode=docs-only", self.fake.messages[-1])

    def test_a_push_run_of_main_in_progress_is_awaited_for_a_bounded_time(self):
        self.docs_pr()
        self.q = self.fake.make_queue(timeout=3600)
        self.fake.main_head_runs = [self.fake.main_head_run(status="in_progress", conclusion=None)]
        self.fake.main_head_runs_later = [self.fake.main_head_run()]
        self.q.process(79)
        self.assertEqual(0, self.fake.dispatches)
        self.assertTrue(any(m == "Waiting: push run of main ccccccc to finish" or m.startswith("Waiting: push run of main")
                            for m in self.fake.messages))
        self.assertIn("mode=docs-only", self.fake.messages[-1])

    def test_a_push_run_that_never_finishes_ends_the_wait_and_needs_a_full_run(self):
        self.docs_pr()
        self.q = self.fake.make_queue(timeout=36000)
        self.fake.main_head_runs = [self.fake.main_head_run(status="in_progress", conclusion=None)]
        self.q.process(79)
        self.assertEqual(1, self.fake.dispatches)
        waits = [m for m in self.fake.messages if m.startswith("Waiting: push run of main")]
        self.assertTrue(waits)
        self.assertLessEqual(len(waits) * 15, queue.MAIN_RUN_WAIT + 15)    # bounded by MAIN_RUN_WAIT, not by the PR deadline

    def test_a_push_run_that_is_not_listed_yet_is_awaited_too(self):
        self.docs_pr()
        self.q = self.fake.make_queue(timeout=3600)
        self.fake.main_head_hidden = 2
        self.q.process(79)
        self.assertEqual(0, self.fake.dispatches)
        self.assertIn("mode=docs-only", self.fake.messages[-1])

    def test_a_failed_or_malformed_push_run_listing_needs_a_full_run(self):
        for label, change in (("error", dict(main_head_error=True)), ("not an object", dict(main_head_raw=["x"])),
                              ("no list", dict(main_head_raw={"workflow_runs": "x"})),
                              ("string", dict(main_head_raw="garbage")),
                              ("odd id", dict(main_head_runs=[{"id": "x", "event": "push", "head_branch": "main",
                                                               "head_sha": "c" * 40, "status": "completed",
                                                               "conclusion": "success",
                                                               "path": ".github/workflows/symbolic-check.yml"}]))):
            with self.subTest(label=label):
                self.setUp()
                self.docs_pr()
                for name, value in change.items():
                    setattr(self.fake, name, value)
                self.q.process(79)
                self.assertEqual(1, self.fake.dispatches)

    def test_main_turning_red_between_the_two_classifications_refuses_the_merge(self):
        self.docs_pr()
        self.fake.main_head_runs_later = [self.fake.main_head_run(conclusion="failure")]
        self.refuses("no longer matches the queue's own classification")

    def test_the_push_run_listing_asks_for_the_canonical_main_commit(self):
        self.docs_pr()
        self.fake.canonical_main = "d" * 40
        self.fake.main_head_runs = [self.fake.main_head_run(head_sha="d" * 40)]
        self.q.process(79)
        listings = [c[-1] for c in self.fake.calls if c[:2] == ["gh", "api"] and "event=push" in c[-1] and "head_sha=" in c[-1]]
        self.assertEqual(2, len(listings))     # once per classification
        self.assertTrue(all("head_sha=" + "d" * 40 in listing and "per_page=100" in listing for listing in listings))

    def test_a_full_run_needs_no_push_run_of_main_here(self):
        # The freeze rule covers a full run; the extra rule is for the short check only.
        self.fake.diff_paths = ["docs/a.md"]
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.main_head_runs = [self.fake.main_head_run(conclusion="failure")]
        self.q.process(79)
        self.assertEqual(0, self.fake.main_head_calls)

    def test_a_full_run_is_still_accepted_without_a_classification(self):
        self.fake.diff_paths = ["docs/a.md"]
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.q.process(79)
        # Only the text-only classifications before the two freeze reads (ELZ-554); no class check of the run.
        self.assertEqual(2, len(self.fake.raw_diff_calls))
        self.assertNotIn("mode=docs-only", self.fake.messages[-1])
        self.assertEqual(merge_line(700, 200),
                         self.fake.messages[-1])

    def test_the_dispatch_fallback_run_is_accepted_as_before(self):
        self.q.process(79)
        self.assertEqual(1, self.fake.dispatches)
        self.assertEqual(2, len(self.fake.raw_diff_calls))      # the text-only classifications only (ELZ-554)
        self.assertNotIn("mode=", self.fake.messages[-1])

    def test_one_code_path_makes_the_queue_dispatch_a_full_run(self):
        # The run passed the short check (its classifier or its change differs), the queue's own list has a code path.
        for label, paths in (("script", ["docs/a.md", "scripts/tool.py"]),
                             ("the classifier itself", ["scripts/ci-change-class.py", "docs/a.md"]),
                             ("workflow", [".github/workflows/symbolic-check.yml"]),
                             ("lib", ["lib/elzoo/export.ex"]),
                             ("test", ["test/registry_test.exs"]),
                             ("pieces readme", ["pieces/core/selection/README.md"]),
                             ("ledger", ["LEDGER.md"]),
                             ("agents next to code", ["AGENTS.md", "scripts/tool.py"]),
                             ("file read by the export", ["docs/consuming.md"]),
                             ("traversal", ["docs/../scripts/x.py"]),
                             ("look-alike", ["docs-x/a.md"]),
                             ("empty list", [])):
            with self.subTest(label=label):
                self.setUp()
                self.docs_pr(paths=paths)
                self.fake.raw_paths = paths
                self.q.process(79)
                self.assertEqual(1, self.fake.dispatches)
                self.assertTrue(any("the queue does not accept the short check" in m and "dispatching a full run" in m
                                    for m in self.fake.messages))
                self.assertEqual(merge_line(101, 201),
                                 self.fake.messages[-1])
                self.assertTrue(any("does NOT satisfy branch protection" in m for m in self.fake.messages))

    def planned_publication(self, reason_of_existing="Later."):
        """ELZ-277: a real repository in which the head adds one planned catalogue row and its ledger row (and can edit
        the existing row's reason too). Returns the raw diff output; the queue runs with that repository as its cwd."""
        import os
        import shutil
        import tempfile
        repo = tempfile.mkdtemp(prefix="elzoo-queue-planned-")
        self.addCleanup(shutil.rmtree, repo, True)
        git = lambda *argv: subprocess.run(["git", "-C", repo, "-c", "user.email=t@example.invalid", "-c", "user.name=t",
                                            "-c", "commit.gpgsign=false", *argv], capture_output=True, text=True,
                                           check=True).stdout.strip()
        head = ("# Piece ledger\n\n| Piece | Status | Implementation | Direct providers | Grounding kinds | Operational "
                "applicability | Contract / remaining gap |\n| --- | --- | --- | --- | --- | --- | --- |\n")
        row = "| `{}` | {} | {} (planned) | — | none claimed | unassessed | {} |\n"
        old = {"id": "state/m", "summary": "M", "disposition": "defer", "phase": "x", "status": "deferred",
               "reason": "Later."}
        new = {"id": "domain/x", "summary": "X", "disposition": "own", "phase": "P4", "status": "planned", "reason": "New."}

        def commit(entries, ledger, message):
            Path(repo, "registry").mkdir(exist_ok=True)
            Path(repo, "registry/catalogue.json").write_text(json.dumps({"schema_version": 1, "entries": entries}))
            Path(repo, "LEDGER.md").write_text(ledger)
            git("add", "-A")
            git("commit", "-qm", message)
            return git("rev-parse", "HEAD")

        git("init", "-q")
        base = commit([old], head + row.format("state/m", "deferred", "defer", "Later."), "base")
        edited = dict(old, reason=reason_of_existing)
        tip = commit([new, edited], head + row.format("domain/x", "planned", "own", "New.") +
                     row.format("state/m", "deferred", "defer", reason_of_existing), "publication")
        cwd = os.getcwd()
        os.chdir(repo)
        self.addCleanup(os.chdir, cwd)
        return git(*queue.CLASSIFIER.diff_argv(base, tip)[1:])

    def test_a_planned_only_publication_merges_on_the_short_check_and_an_edited_row_does_not(self):
        # The queue's own classifier reads the catalogue and ledger blobs of the raw diff (real Git objects here).
        paths = ["LEDGER.md", "registry/catalogue.json", "tasks/ELZ-1.md"]
        self.docs_pr(paths=paths)
        self.fake.raw_output = self.planned_publication()
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual(0, self.fake.dispatches)
        self.assertTrue(self.fake.messages[-1].endswith(" mode=docs-only"))
        self.setUp()
        self.docs_pr(paths=paths)
        self.fake.raw_output = self.planned_publication(reason_of_existing="Edited.")
        self.q.process(79)
        self.assertEqual(1, self.fake.dispatches)
        self.assertTrue(any("the queue does not accept the short check" in m for m in self.fake.messages))
        self.assertNotIn("mode=docs-only", self.fake.messages[-1])

    def test_a_failed_or_odd_classification_makes_the_queue_dispatch_a_full_run(self):
        for label, changes in (("git failed", dict(raw_error=True)),
                               ("malformed output", dict(raw_output="garbage")),
                               ("rename entry", dict(raw_entries=[("100644", "100644", "R", "docs/a.md")])),
                               ("symlink entry", dict(raw_entries=[("000000", "120000", "A", "docs/link")])),
                               ("submodule entry", dict(raw_entries=[("000000", "160000", "A", "docs/sub")])),
                               ("odd count of fields", dict(raw_output=":100644 100644 " + "a" * 40 + " " + "b" * 40 + " M\x00")),
                               ("abbreviated names", dict(raw_output=":100644 100644 aaaaaaa bbbbbbb M\x00docs/a.md\x00"))):
            with self.subTest(label=label):
                self.setUp()
                self.docs_pr()
                for name, value in changes.items():
                    setattr(self.fake, name, value)
                self.q.process(79)
                self.assertEqual(1, self.fake.dispatches)
                self.assertNotIn("mode=docs-only", self.fake.messages[-1])

    def test_a_missing_classifier_means_the_full_run(self):
        self.docs_pr()
        original = queue.CLASSIFIER
        queue.CLASSIFIER = None
        try:
            self.q.process(79)
        finally:
            queue.CLASSIFIER = original
        self.assertEqual(1, self.fake.dispatches)
        self.assertEqual([], self.fake.raw_diff_calls)

    def test_a_classifier_that_raises_means_the_full_run(self):
        class Broken:
            Unclear = ValueError

            @staticmethod
            def diff_argv(base, head):
                raise ValueError("unsafe")

        self.docs_pr()
        original = queue.CLASSIFIER
        queue.CLASSIFIER = Broken
        try:
            self.q.process(79)
        finally:
            queue.CLASSIFIER = original
        self.assertEqual(1, self.fake.dispatches)

    def test_the_answer_must_hold_again_right_before_the_merge(self):
        self.docs_pr()
        self.fake.raw_paths_later = ["scripts/tool.py"]    # the second classification sees a code path
        self.refuses("no longer matches the queue's own classification")
        self.assertEqual(3, len(self.fake.raw_diff_calls))      # the first is the text-only classification (ELZ-554)

    def test_the_short_check_needs_every_one_of_its_steps_green(self):
        # The plan job of a docs-only run: the identity step, the classification and the short check, each once and green.
        gate = {"name": "Verify the GitHub-hosted runner", "conclusion": "success"}

        def shape(classify="success", docs="success", extra=()):
            return [gate] + ([{"name": "Classify the change", "conclusion": classify}] if classify else []) + \
                   ([{"name": "Docs-only check", "conclusion": docs}] if docs else []) + list(extra)
        bad = {
            "docs-only check failed": shape(docs="failure"),
            "docs-only check skipped": shape(docs="skipped"),
            "docs-only check cancelled": shape(docs="cancelled"),
            "docs-only check missing": shape(docs=None),
            "docs-only check without conclusion": shape(docs=None, extra=[{"name": "Docs-only check"}]),
            "docs-only check twice": shape(extra=[{"name": "Docs-only check", "conclusion": "success"}]),
            "classify failed": shape(classify="failure"),
            "classify skipped": shape(classify="skipped"),
            "classify missing": shape(classify=None),
            "classify twice": shape(extra=[{"name": "Classify the change", "conclusion": "success"}]),
        }
        for label, steps in bad.items():
            with self.subTest(label=label):
                self.setUp()
                self.docs_pr()
                self.fake.jobs_changes = {"check-plan": {"steps": steps}}
                self.refuses("Classification step|Docs-only check step")
                self.assertEqual(0, self.fake.dispatches)

    def test_the_marker_must_be_a_line_of_its_own(self):
        marker = "ELZOO DOCS-ONLY CHECK PASSED"
        good = {"with a timestamp": f"2026-11-09T05:00:00.0000000Z {marker}\n", "bare": f"{marker}\n",
                "among other lines": f"x\n2026-11-09T05:00:00.0000000Z {marker}\ny\n",
                "carriage return": f"2026-11-09T05:00:00.0000000Z {marker}\r\n"}
        for label, log in good.items():
            with self.subTest(label=label):
                self.setUp()
                self.docs_pr()
                self.fake.docs_log = log
                self.q.process(79)
                self.assertTrue(self.fake.merged)
        bad = {
            "no marker": "2026-11-09T05:00:00.0000000Z all done\n",
            "empty log": "",
            "echoed command": f"2026-11-09T05:00:00.0000000Z echo \"{marker}\"\n",
            "echoed with run prefix": f"2026-11-09T05:00:00.0000000Z ##[group]Run echo \"{marker}\"\n",
            "text before": f"2026-11-09T05:00:00.0000000Z x {marker}\n",
            "text after": f"2026-11-09T05:00:00.0000000Z {marker} but not really\n",
            "lower case": f"2026-11-09T05:00:00.0000000Z {marker.lower()}\n",
            "the full marker only": "2026-11-09T05:00:00.0000000Z ELZOO CHECK PASSED\n",
            "the push skip line": "2026-11-09T05:00:00.0000000Z ELZOO PUSH CHECK SKIPPED (identical tree)\n",
            "both markers": f"{marker}\nELZOO CHECK PASSED\n",
            "with the affected marker": f"{marker}\nELZOO AFFECTED CHECK PASSED (not full)\n",
        }
        for label, log in bad.items():
            with self.subTest(label=label):
                self.setUp()
                self.docs_pr()
                self.fake.docs_log = log
                self.refuses("marker")

    def test_a_docs_only_run_needs_the_plan_line_run_false(self):
        # Review of PR #144, note 1: the marker alone is not the short shape; the plan line must say run=false.
        stamp = "2026-11-09T05:00:00.0000000Z "
        marker = stamp + "ELZOO DOCS-ONLY CHECK PASSED\n"
        for label, log in (("no plan line", marker),
                           ("plan says run=true", marker + stamp + "ELZOO PLAN: run=true skip=false docs_only=true\n"),
                           ("plan says docs_only=false", marker + stamp + "ELZOO PLAN: run=false skip=false docs_only=false\n"),
                           ("echoed plan line", marker + stamp + 'echo "ELZOO PLAN: run=false skip=false docs_only=true"\n')):
            with self.subTest(label=label):
                self.setUp()
                self.docs_pr()
                self.fake.logs_by_job = {"check-plan": log}
                self.refuses("docs-only success marker or plan line")
        self.setUp()
        self.docs_pr()
        self.fake.logs_by_job = {"check-plan": marker + stamp + "ELZOO PLAN: run=false skip=false docs_only=true\n"}
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_a_docs_only_run_is_not_accepted_by_another_event_or_head_or_runner(self):
        for label, change in (("failed run", dict(run_changes={"conclusion": "failure"})),
                              ("another head", dict(run_changes={"head_sha": B})),
                              ("another runner", dict(job_changes={"runner_name": "self", "runner_group_name": "x"})),
                              ("an unfinished run", dict(run_changes={"status": "in_progress", "conclusion": None}))):
            with self.subTest(label=label):
                self.setUp()
                self.docs_pr()
                for name, value in change.items():
                    setattr(self.fake, name, value)
                with self.assertRaises(queue.QueueError):
                    self.q.process(79)
                self.assertFalse(self.fake.merged)

    def test_a_job_with_the_old_shape_is_not_a_docs_only_run(self):
        # A sixth job (an old-shape run) is refused as before, whatever the steps say.
        self.docs_pr()
        self.fake.other_job_changes = {"name": "check-other"}
        self.refuses("Expected exactly the five backend jobs")

    def test_the_full_step_alone_never_substitutes_for_the_docs_only_shape_when_the_queue_forbids_it(self):
        # After the fallback dispatch the evidence run must be a full run: a docs-only shape is refused.
        self.docs_pr()
        self.fake.docs_runs = {700, 101}      # the fallback run also has the docs-only shape
        self.fake.raw_paths = ["scripts/tool.py"]
        self.refuses("Full check jobs missing or skipped: not a full run")
        self.assertEqual(1, self.fake.dispatches)

    def test_the_newer_run_check_and_the_adoption_rules_still_apply(self):
        self.docs_pr()
        self.fake.extra_head_runs = [dict(self.fake.pr_run(900), status="completed", conclusion="success")]
        self.refuses("Run 900 on head .* is newer than the evidence run 700")

    def test_the_frozen_main_still_stops_a_docs_only_pull_request(self):
        self.docs_pr()
        self.fake.main_runs = [dict(id=9001, event="push", head_branch="main", status="completed", conclusion="failure",
                                    path=".github/workflows/symbolic-check.yml")]
        self.refuses("Main is frozen")

    # ELZ-554: a text-only change (task texts and the three plan files) waits for no green main and no freeze.
    TEXT_PATHS = ("tasks/ELZ-999-x.md", "docs/plans/release-plan.json", "docs/plans/views.md",
                  "docs/plans/dependencies.mmd")

    def text_pr(self):
        self.docs_pr(paths=self.TEXT_PATHS)

    def red_main(self, run_id=9001):
        return [dict(id=run_id, event="push", head_branch="main", status="completed", conclusion="failure",
                     path=".github/workflows/symbolic-check.yml")]

    def test_a_text_only_change_merges_on_the_short_check_whatever_the_push_run_of_main(self):
        for label, runs, hidden in (
                ("red", [self.fake.main_head_run(conclusion="failure")], 0),
                ("cancelled", [self.fake.main_head_run(conclusion="cancelled")], 0),
                ("in progress", [self.fake.main_head_run(status="in_progress", conclusion=None)], 0),
                ("missing", [], 0),
                ("not listed yet", None, 50)):
            with self.subTest(label=label):
                self.setUp()
                self.q = self.fake.make_queue(timeout=36000)
                self.text_pr()
                self.fake.main_head_runs = runs
                self.fake.main_head_hidden = hidden
                self.q.process(79)
                self.assertTrue(self.fake.merged, label)
                self.assertEqual(0, self.fake.dispatches, label)
                self.assertEqual(0, self.fake.main_head_calls, label)      # the push run of main is not even read
                self.assertFalse([m for m in self.fake.messages if m.startswith("Waiting: push run of main")])
                self.assertEqual(merge_line(700, 400) + " mode=docs-only", self.fake.messages[-1])

    def test_a_frozen_main_does_not_hold_a_text_only_change(self):
        for label, change in (("red, not classified", dict(main_runs=self.red_main())),
                              ("unreadable listing", dict(main_runs="garbage"))):
            with self.subTest(label=label):
                self.setUp()
                self.text_pr()
                self.fake.main_head_runs = [self.fake.main_head_run(conclusion="failure")]
                for name, value in change.items():
                    setattr(self.fake, name, value)
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertEqual(0, self.fake.dispatches)
                held = [m for m in self.fake.messages if "is a text-only change: the freeze rule does not hold it" in m]
                self.assertEqual(2, len(held))      # at the start and right before the merge
                self.assertEqual(merge_line(700, 400) + " mode=docs-only", self.fake.messages[-1])

    def test_one_other_path_next_to_task_texts_keeps_the_freeze_and_the_verified_main_rule(self):
        for other in ("docs/a.md", "AGENTS.md"):
            with self.subTest(other=other):
                self.setUp()
                self.docs_pr(paths=self.TEXT_PATHS + (other,))
                self.fake.main_runs = self.red_main()
                self.refuses("Main is frozen")
                self.setUp()
                self.q = self.fake.make_queue(timeout=3600)
                self.docs_pr(paths=self.TEXT_PATHS + (other,))
                self.fake.main_head_runs = [self.fake.main_head_run(conclusion="failure")]
                self.q.process(79)
                self.assertEqual(1, self.fake.dispatches)
                self.assertNotIn("mode=docs-only", self.fake.messages[-1])

    def test_a_text_only_change_that_main_has_moved_past_is_updated_first(self):
        self.text_pr()
        self.fake.stale = True
        self.fake.main_runs = self.red_main()
        self.fake.main_head_runs = [self.fake.main_head_run(conclusion="failure")]
        self.q.process(79)
        self.assertEqual([UPDATE_CMD],
                         self.fake.commands(UPDATE_PREFIX))
        self.assertEqual(B, self.fake.commands(["gh", "pr", "merge"])[0][-1])

    def freeze_reads(self):
        return [c[-1] for c in self.fake.calls if c[:2] == ["gh", "api"] and
                (("event=push" in c[-1] and "head_sha=" not in c[-1]) or "/issues/98/comments" in c[-1])]

    def test_a_text_only_change_never_reads_the_freeze_source(self):
        for label, change in (("unreadable listing", dict(main_runs="garbage")),
                              ("no completed run", dict(main_runs=[])),
                              ("malformed comment pages", dict(main_runs=self.red_main(), comments=[{"body": 5}])),
                              ("comment read fails", dict(main_runs=self.red_main(), comments_error=True))):
            with self.subTest(label=label):
                self.setUp()
                self.text_pr()
                for name, value in change.items():
                    setattr(self.fake, name, value)
                self.q.process(79)
                self.assertTrue(self.fake.merged, label)
                self.assertEqual([], self.freeze_reads(), label)

    def test_every_other_head_keeps_both_freeze_reads(self):
        self.docs_pr()
        self.q.process(79)
        self.assertEqual(2, len([r for r in self.freeze_reads() if "event=push" in r]))
        for label, change in (("malformed comment pages", dict(comments=[{"body": 5}])),
                              ("comment read fails", dict(comments_error=True)),
                              ("no completed run", dict(main_runs=[]))):
            with self.subTest(label=label):
                self.setUp()
                self.docs_pr()
                self.fake.main_runs = self.red_main()
                for name, value in change.items():
                    setattr(self.fake, name, value)
                with self.assertRaises(Exception):
                    self.q.process(79)
                self.assertFalse(self.fake.merged, label)

    def test_a_moved_tracking_ref_cannot_open_the_freeze_for_a_code_head(self):
        # The exact head SHA is a code change; a concurrent fetch moved the tracking ref to a text-only tree. The
        # queue classifies the SHA, so the freeze holds and nothing is merged.
        self.fake.diff_paths = ["scripts/tool.py"]
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.raw_paths_by_ref = list(self.TEXT_PATHS)
        self.fake.main_runs = self.red_main()
        self.refuses("Main is frozen")
        self.assertTrue(self.fake.raw_diff_calls)
        self.assertFalse([c for c in self.fake.raw_diff_calls if "refs/remotes/" in c[-2]])

    def test_a_moved_tracking_ref_cannot_make_a_code_head_docs_only(self):
        self.docs_pr(paths=("scripts/tool.py",))
        self.fake.raw_paths_by_ref = list(self.TEXT_PATHS)
        self.fake.main_head_runs = [self.fake.main_head_run(conclusion="failure")]
        self.q.process(79)
        self.assertEqual(1, self.fake.dispatches)             # the short check is not accepted for the SHA's code
        self.assertNotIn("mode=docs-only", self.fake.messages[-1])

    def test_a_text_only_head_updated_to_a_code_head_is_frozen_before_any_evidence(self):
        # The first validated head is text-only and stale; the update gives a code head. Freeze admission is bound
        # to each validated head, so the code head is refused before the queue adopts or dispatches a run.
        self.text_pr()
        self.fake.stale = True
        self.fake.raw_paths_by_head = {B: ["scripts/tool.py"]}
        self.fake.main_runs = self.red_main()
        self.refuses("Main is frozen")
        self.assertEqual(0, self.fake.dispatches)
        self.assertEqual([UPDATE_CMD],
                         self.fake.commands(UPDATE_PREFIX))
        # No run of either head was looked up, adopted or dispatched.
        self.assertFalse([c for c in self.fake.calls if c[:2] == ["gh", "api"] and "/runs?" in c[-1]
                          and "event=push" not in c[-1]])

    def test_a_head_that_stops_being_text_only_before_the_merge_is_frozen_again(self):
        self.text_pr()
        self.fake.main_runs = self.red_main()
        self.fake.raw_paths_later = ["tasks/ELZ-999-x.md", "docs/a.md"]
        self.refuses("Main is frozen")

    def test_the_queue_never_reads_the_classifier_of_the_pull_request(self):
        self.docs_pr()
        self.fake.raw_paths = ["scripts/tool.py"]
        self.q.process(79)
        joined = [" ".join(call) for call in self.fake.calls]
        self.assertFalse([c for c in joined if "ci-change-class" in c])
        # ELZ-542: the queue reads two data files of the head (the catalogue and the shard constants) to count the
        # shards and to bind the legacy shape; it never reads a script of the head, and never checks one out.
        reads = [c for c in joined if c.startswith(("git show", "git cat-file", "git ls-tree", "git checkout"))]
        self.assertFalse([c for c in reads if "scripts/" in c or c.startswith(("git checkout", "git cat-file"))])
        self.assertTrue(all(c.endswith(("registry/catalogue.json", "test/support/aggregate_shards.json")) for c in reads))

    def test_the_queue_loads_the_classifier_next_to_itself(self):
        self.assertIsNotNone(queue.CLASSIFIER)
        self.assertEqual((ROOT / "scripts/ci-change-class.py").resolve(), Path(queue.CLASSIFIER.__file__).resolve())

    def test_a_queue_copied_without_its_classifier_loads_none_and_needs_full_runs(self):
        import shutil
        import tempfile
        directory = tempfile.mkdtemp(prefix="elzoo-queue-alone-")
        self.addCleanup(shutil.rmtree, directory, True)
        shutil.copy(ROOT / "scripts/merge-queue.py", directory)
        alone = importlib.util.spec_from_file_location("queue_alone", Path(directory) / "merge-queue.py")
        module = importlib.util.module_from_spec(alone)
        alone.loader.exec_module(module)
        self.assertIsNone(module.CLASSIFIER)

    def test_every_fallback_dispatch_says_that_protection_is_not_satisfied(self):
        for label, setup in (("no pull_request run", lambda f: None),
                             ("a sibling pull request", lambda f: (setattr(f, "pr_runs", [f.pr_run(700)]),
                                                                    setattr(f, "head_prs", [{"number": 79}, {"number": 200}]))),
                             ("a retargeted pull request", lambda f: (setattr(f, "pr_runs", [f.pr_run(700)]),
                                                                       setattr(f, "timeline", [{"event": "base_ref_changed"}])))):
            with self.subTest(label=label):
                self.setUp()
                setup(self.fake)
                self.q.process(79)
                notes = [m for m in self.fake.messages if "does NOT satisfy branch protection" in m]
                self.assertEqual(1, len(notes))
                self.assertIn("check-hosted and gleam-hosted are required on the pull request", notes[0])

    def test_an_adopted_run_says_nothing_about_protection(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.q.process(79)
        self.assertFalse([m for m in self.fake.messages if "branch protection" in m])


class ReviewControls(unittest.TestCase):
    def setUp(self):
        self.fake = Fake()
        self.q = self.fake.make_queue()

    def refuses(self):
        with self.assertRaises(queue.QueueError):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_missing_gleam_run_never_merges(self):
        self.fake.gleam_missing = True
        self.refuses()

    def test_failed_gleam_run_never_merges(self):
        for conclusion in ("failure", "cancelled", "skipped", "timed_out"):
            with self.subTest(conclusion=conclusion):
                self.setUp()
                self.fake.gleam_changes["conclusion"] = conclusion
                self.refuses()

    def test_wrong_gleam_sha_never_merges(self):
        self.fake.gleam_changes["head_sha"] = B
        self.refuses()

    def test_old_gleam_success_after_update_is_not_accepted(self):
        self.fake.stale = True
        self.fake.gleam_changes["head_sha"] = A
        self.refuses()
        self.assertEqual(self.fake.pr["headRefOid"], B)

    def test_gleam_success_on_updated_head_is_required_and_recorded(self):
        self.fake.stale = True
        self.q.process(79)
        self.assertIn(f"ELZOO GLEAM EVIDENCE pr=79 run=501 job=601 runner=GitHub Actions 7 head={B}", self.fake.messages)

    def test_wrong_gleam_workflow_event_branch_or_job_refused(self):
        for field, value in (("workflow_id", 10), ("event", "workflow_dispatch"),
                             ("head_branch", "other"), ("path", ".github/workflows/other.yml")):
            with self.subTest(field=field):
                self.setUp()
                self.fake.gleam_changes[field] = value
                self.refuses()
        for change in ({"runner_name": "self-hosted-1"}, {"head_sha": B},
                       {"conclusion": "failure"}, {"run_id": 101}, {"steps": []}):
            with self.subTest(change=change):
                self.setUp()
                self.fake.gleam_job_changes = change
                self.refuses()

    def test_gleam_run_in_progress_times_out_without_merge(self):
        self.fake.gleam_changes["status"] = "in_progress"
        self.refuses()

    def test_gleam_rerun_during_evidence_collection_refused(self):
        self.fake.gleam_rerun = True
        self.refuses()

    def test_main_sha_comes_from_canonical_github_repository(self):
        self.fake.canonical_main = "d" * 40
        self.q.process(79)
        ancestry = self.fake.commands(["git", "merge-base"])
        self.assertTrue(ancestry)
        self.assertTrue(all(call[-2] == "d" * 40 for call in ancestry))
        self.assertFalse(self.fake.commands(["git", "rev-parse", "refs/remotes/origin/main"]))
        self.assertTrue(self.fake.commands(["gh", "api", f"repos/{queue.REPO}/git/ref/heads/main"]))

    def test_invalid_canonical_main_sha_never_merges(self):
        self.fake.canonical_main = None
        self.refuses()

    def test_malformed_api_shape_obeys_stop_and_continue(self):
        for flags, expected in (([], [79]), (["--continue-on-failure"], [79, 80])):
            with self.subTest(flags=flags), contextlib.redirect_stderr(io.StringIO()):
                fake = Fake()
                seen = []
                execute = fake.execute

                def malformed(argv, allowed=(0,)):
                    if argv[:3] == ["gh", "pr", "view"]:
                        number = int(argv[3])
                        seen.append(number)
                        if number == 79:
                            return subprocess.CompletedProcess(argv, 0, "[]", "")
                        fake.pr["number"] = number
                    return execute(argv, allowed)
                q = fake.make_queue()
                q.run = malformed
                self.assertEqual(queue.main(["79", "80", *flags], queue=q), 1)
                self.assertEqual(list(dict.fromkeys(seen)), expected)
                self.assertFalse(any(call[3] == "79" for call in fake.commands(["gh", "pr", "merge"])))
                self.assertEqual(fake.merged, bool(flags))

    def test_gleam_concurrency_keeps_main_and_dispatch_runs(self):
        source = (ROOT / ".github/workflows/symbolic-gleam.yml").read_text()
        self.assertIn("\nconcurrency:\n  group: gleam-${{ github.event_name == 'pull_request' && github.ref || github.run_id }}\n  cancel-in-progress: ${{ github.event_name == 'pull_request' }}\n", source)


class AggregateShards(unittest.TestCase):
    """ELZ-542: the aggregate part is a matrix of shard jobs. The queue counts the shards and computes each shard's
    digest itself, with its own copy of scripts/aggregate-shards.py over the head's catalogue and constants."""

    def setUp(self):
        self.fake = Fake(split=True)
        self.q = self.fake.make_queue()

    def refuses(self, pattern):
        with self.assertRaisesRegex(queue.QueueError, pattern):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_the_complete_unit_merges_and_names_every_shard_job(self):
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        for name in ("check-root",) + SHARD_NAMES:
            self.assertIn(f"{name}:{self.fake.job_id(201, name)}", self.fake.messages[-1])
        shows = [c for c in self.fake.calls if c[:2] == ["git", "show"]]
        self.assertIn(["git", "show", f"{A}:registry/catalogue.json"], shows)
        self.assertIn(["git", "show", f"{A}:test/support/aggregate_shards.json"], shows)

    def test_a_missing_extra_duplicate_or_recounted_shard_job_is_refused(self):
        cases = (
            ("missing", lambda f: f.drop_jobs.add(SHARD_NAMES[1])),
            ("extra", lambda f: setattr(f, "other_job_changes", {"name": "check-aggregate (4/3)"})),
            ("recount", lambda f: f.jobs_changes.update({SHARD_NAMES[2]: {"name": "check-aggregate (3/4)"}})),
            ("zero", lambda f: f.jobs_changes.update({SHARD_NAMES[0]: {"name": "check-aggregate (0/3)"}})),
            ("plain name", lambda f: f.jobs_changes.update({SHARD_NAMES[0]: {"name": "check-aggregate"}})),
        )
        for label, change in cases:
            with self.subTest(case=label):
                self.setUp()
                change(self.fake)
                self.refuses("aggregate shard jobs|Expected exactly|A job name appears twice")
        # Two jobs of one shard.
        self.setUp()
        self.fake.jobs_changes = {SHARD_NAMES[2]: {"name": SHARD_NAMES[1]}}
        self.refuses("A job name appears twice|aggregate shard jobs")

    def test_a_run_with_its_own_partition_is_refused_when_the_queue_counts_otherwise(self):
        # The run's plan, names and markers agree with each other (K = 2), but the queue's partition has K = 3.
        self.fake.drop_jobs.add(SHARD_NAMES[2])
        self.fake.shard_count_line = 2
        for i, name in enumerate(SHARD_NAMES[:2], 1):
            self.fake.jobs_changes[name] = {"name": f"check-aggregate ({i}/2)"}
        self.refuses("aggregate shard jobs are not check-aggregate \\(I/3\\)")

    def test_the_plan_line_must_give_the_queues_count(self):
        for count in (2, 4):
            with self.subTest(count=count):
                self.setUp()
                self.fake.shard_count_line = count
                self.refuses("plan line does not give the queue's count")

    def test_a_shard_whose_ids_differ_from_the_queues_partition_is_refused(self):
        # One ID dealt to no shard, K unchanged: the run's own rule agrees with itself, the queue's does not.
        self.fake.logs_by_job = {SHARD_NAMES[1]: shard_marker(2, ["a/a"]) + "\n"}
        self.refuses("aggregate shard 2 differs from the queue's partition")
        # One ID moved between two shards, K unchanged.
        self.setUp()
        self.fake.logs_by_job = {SHARD_NAMES[1]: shard_marker(2, ["a/a", "b/b", "d/d"]) + "\n",
                                 SHARD_NAMES[2]: shard_marker(3, ["e/e"]) + "\n"}
        self.refuses("aggregate shard 2 differs from the queue's partition")

    def test_a_shard_marker_must_be_its_own_and_only_one(self):
        for log in ("", shard_marker(2) + "\n" + shard_marker(2) + "\n", shard_marker(3) + "\n",
                    shard_marker(2) + "\n" + shard_marker(3) + "\n",
                    shard_marker(2).replace("2/3", "2/4") + "\n"):
            with self.subTest(log=log[:60]):
                self.setUp()
                self.fake.logs_by_job = {SHARD_NAMES[1]: log}
                self.refuses("aggregate shard 2 differs")
        for other in ("ELZOO ROOT A SUITE PASSED", "ELZOO CONSUMERS PASSED", queue.FULL_MARKER):
            with self.subTest(other=other):
                self.setUp()
                self.fake.logs_by_job = {SHARD_NAMES[1]: shard_marker(2) + "\n" + other + "\n"}
                self.refuses("marker")

    def test_a_shard_marker_outside_its_shard_job_is_refused(self):
        for job in ("check-root", "check-hosted"):
            with self.subTest(job=job):
                self.setUp()
                self.fake.logs_by_job = {job: self.fake.job_log(self.fake.job_id(201, job)) + shard_marker(1) + "\n"}
                self.refuses("marker")

    def test_the_head_constants_decide_and_a_bad_constant_is_refused(self):
        # The head's own constants are data: with shard_size 5 and no heavy ID the queue counts one shard.
        self.fake.shard_files[queue.SHARDS.CONSTANTS] = json.dumps({"shard_size": 5, "heavy": []})
        self.refuses("aggregate shard jobs are not check-aggregate \\(I/1\\)")
        for constants in ({"shard_size": 2, "heavy": ["c/c", "c/c"]}, {"shard_size": 0, "heavy": []},
                          {"shard_size": 2, "heavy": ["z/z"]}):
            with self.subTest(constants=constants):
                self.setUp()
                self.fake.shard_files[queue.SHARDS.CONSTANTS] = json.dumps(constants)
                self.refuses("partition refuses")

    def test_without_its_own_partition_script_no_sharded_run_is_evidence(self):
        saved = queue.SHARDS
        try:
            queue.SHARDS = None
            self.refuses("own scripts/aggregate-shards.py is missing or broken")
        finally:
            queue.SHARDS = saved

    def test_a_budget_warning_is_copied_before_the_merge_line_and_never_refuses(self):
        warning = "ELZOO AGGREGATE SHARD OVER BUDGET 1/3: 1001.2 s > 900 s"
        stamp = "2026-11-07T13:00:00.0000000Z "
        self.fake.logs_by_job = {SHARD_NAMES[0]: stamp + shard_marker(1) + "\n" + stamp + warning + "\n"
                                 + stamp + "::warning title=Aggregate shard over budget::" + warning + "\n"}
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertIn(warning, self.fake.messages)
        self.assertLess(self.fake.messages.index(warning),
                        max(i for i, m in enumerate(self.fake.messages) if m.startswith("ELZOO MERGE EVIDENCE")))

    def test_a_full_run_with_the_unexpanded_skipped_aggregate_is_refused(self):
        # The fixed work jobs ran and passed, but the aggregate matrix was not expanded: no shard ran.
        self.fake.drop_jobs = set(SHARD_NAMES)
        self.fake.other_job_changes = {"name": queue.AGGREGATE_SKIPPED_NAME, "conclusion": "skipped", "steps": []}
        self.refuses("A full run needs every aggregate shard job, run")

    def test_a_skipped_shape_with_expanded_shard_jobs_is_refused(self):
        for mode in ("docs", "piece"):
            with self.subTest(mode=mode):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                if mode == "docs":
                    self.fake.docs_runs = {700}
                    self.fake.diff_paths = ["docs/a.md"]
                else:
                    self.fake.piece_runs = {700}
                    self.fake.diff_paths = ["pieces/core/port/lib/port.ex"]
                self.fake.expanded_when_skipped = True
                with self.assertRaisesRegex(queue.QueueError, "needs the one unexpanded aggregate matrix job"):
                    self.q.fetch(self.fake.pr)
                    self.q.evidence(700, self.fake.pr, 10)

    def test_the_plan_count_is_one_well_formed_k_in_every_shape(self):
        stamp = "2026-11-07T13:00:00.0000000Z "
        # A second, contradictory count beside the right one.
        self.fake.logs_by_job = {"check-plan": self.fake.job_log(self.fake.job_id(201, "check-plan"))
                                 + stamp + "ELZOO AGGREGATE PLAN: shards=4\n"}
        self.refuses("count of aggregate shards \\(3\\) exactly once")
        # A wrong count in the docs-only and small-gate shapes.
        for mode in ("docs", "piece"):
            with self.subTest(mode=mode):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                if mode == "docs":
                    self.fake.docs_runs = {700}
                    self.fake.diff_paths = ["docs/a.md"]
                else:
                    self.fake.piece_runs = {700}
                    self.fake.diff_paths = ["pieces/core/port/lib/port.ex"]
                self.fake.shard_count_line = 2
                with self.assertRaisesRegex(queue.QueueError, "count of aggregate shards"):
                    self.q.fetch(self.fake.pr)
                    self.q.evidence(700, self.fake.pr, 10)

    def test_the_retired_aggregate_marker_is_refused_in_a_shard_job(self):
        self.fake.logs_by_job = {SHARD_NAMES[1]: shard_marker(2) + "\nELZOO AGGREGATE CONSUMER PASSED\n"}
        self.refuses("marker")

    def test_a_legacy_unit_is_no_evidence_for_a_head_with_shard_constants(self):
        fake = Fake()                      # the legacy six-job unit
        fake.shard_files[queue.SHARDS.CONSTANTS] = json.dumps(SHARD_CONSTANTS)
        q = fake.make_queue()
        with self.assertRaisesRegex(queue.QueueError, "only the sharded unit is evidence"):
            q.process(79)
        self.assertFalse(fake.merged)
        # Without the constants (a head before ELZ-542) the legacy unit stays evidence.
        fake = Fake()
        fake.make_queue().process(79)
        self.assertTrue(fake.merged)

    def test_skipped_shapes_list_the_unexpanded_matrix_job_once(self):
        for mode in ("docs", "piece"):
            with self.subTest(mode=mode):
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                if mode == "docs":
                    self.fake.docs_runs = {700}
                    self.fake.diff_paths = ["docs/a.md"]
                else:
                    self.fake.piece_runs = {700}
                    self.fake.diff_paths = ["pieces/core/port/lib/port.ex"]
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.setUp()
                self.fake.pr_runs = [self.fake.pr_run(700)]
                if mode == "docs":
                    self.fake.docs_runs = {700}
                    self.fake.diff_paths = ["docs/a.md"]
                else:
                    self.fake.piece_runs = {700}
                    self.fake.diff_paths = ["pieces/core/port/lib/port.ex"]
                self.fake.jobs_changes = {queue.AGGREGATE_SKIPPED_NAME: {"conclusion": "success", "steps": [
                    {"name": "Verify the GitHub-hosted runner", "conclusion": "success"}]}}
                with self.assertRaises(queue.QueueError):
                    self.q.process(79)


class RootMatrixEvidence(unittest.TestCase):
    def setUp(self):
        self.fake = Fake(split=True)
        self.fake.activate_root_matrix()
        self.q = self.fake.make_queue()

    def refuses(self, pattern):
        with self.assertRaisesRegex(queue.QueueError, pattern):
            self.q.process(79)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_reports_full_and_permitted_skipped_matrix_jobs(self):
        for mode in ("full", "docs-only", "piece", "spike"):
            with self.subTest(mode=mode):
                self.setUp()
                base = 201
                names = ROOT_NAMES
                if mode != "full":
                    self.fake.pr_runs = [self.fake.pr_run(700)]
                    names = (queue.ROOT_SKIPPED_NAME,)
                    if mode == "docs-only":
                        base = 400
                        self.fake.docs_runs = {700}
                        self.fake.diff_paths = ["docs/sample.md"]
                    elif mode == "piece":
                        base = 500
                        self.fake.piece_runs = {700}
                        self.fake.diff_paths = ["pieces/core/port/lib/port.ex"]
                    else:
                        base = 600
                        self.fake.spike_runs = {700}
                        self.fake.diff_paths = ["spikes/ash_foundation/mix.exs"]
                self.q.process(79)
                report = next(line for line in self.fake.messages if line.startswith("ELZOO MERGE EVIDENCE"))
                for name in names:
                    self.assertIn(f"{name}:{self.fake.job_id(base, name)}", report)
                self.assertNotIn("check-root:", report)

    def test_root_digest_must_cover_the_trusted_directories(self):
        self.fake.logs_by_job[ROOT_NAMES[1]] = root_marker(2, ["pieces/a/a"])
        self.refuses("root-a shard 2 differs from the queue's partition")

    def test_a_root_warning_is_reported_and_the_run_is_accepted(self):
        warning = "ELZOO ROOT A SHARD OVER BUDGET 2/3: 1201 s > 1200 s"
        self.fake.logs_by_job[ROOT_NAMES[1]] = root_marker(2) + "\n" + warning + "\n"
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertIn(warning, self.fake.messages)

    def test_mixed_fixed_and_root_matrix_jobs_are_refused(self):
        self.fake.ALL += ("check-root",)
        self.fake.PART_MARKERS["check-root"] = "ELZOO ROOT A SUITE PASSED"
        self.refuses("Expected exactly")

    def test_fixed_jobs_on_matrix_constants_and_matrix_on_fixed_constants_are_refused(self):
        self.fake = Fake(split=True)
        self.q = self.fake.make_queue()
        self.fake.shard_files[queue.AGGREGATE_CONSTANTS] = json.dumps(ROOT_CONSTANTS)
        self.refuses("Root-a jobs do not match")
        self.setUp()
        self.fake.shard_files[queue.AGGREGATE_CONSTANTS] = json.dumps(SHARD_CONSTANTS)
        self.refuses("Root-a jobs do not match")

    def docs_only(self):
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.docs_runs = {700}
        self.fake.diff_paths = ["docs/sample.md"]

    def test_unexpanded_root_matrix_is_refused_on_fixed_constants(self):
        self.docs_only()
        self.fake.shard_files[queue.AGGREGATE_CONSTANTS] = json.dumps(SHARD_CONSTANTS)
        self.refuses("Root-a jobs do not match")

    def test_skipped_root_matrix_requires_exactly_one_plan_count(self):
        for count_lines in ([], ["3", "3"]):
            with self.subTest(count_lines=count_lines):
                self.setUp()
                self.docs_only()
                plan = self.fake.job_log(self.fake.job_id(400, "check-plan"))
                remaining = [line for line in plan.splitlines() if queue.ROOT_PLAN_LINE not in line]
                self.fake.logs_by_job["check-plan"] = "\n".join(
                    remaining + [queue.ROOT_PLAN_LINE + count for count in count_lines]
                )
                self.refuses("count of root-a shards \\(3\\) exactly once")

    def test_root_plan_count_outside_plan_job_is_refused(self):
        self.fake.logs_by_job[ROOT_NAMES[1]] = root_marker(2) + "\n" + queue.ROOT_PLAN_LINE + "3\n"
        self.refuses("Root-a plan line outside the plan job")

    def test_bad_numbered_jobs_counts_and_markers_are_refused(self):
        for kind in ("missing", "extra", "duplicate", "wrong count", "plan count", "missing marker",
                     "duplicate marker", "wrong part marker", "misplaced marker", "bare extra marker"):
            with self.subTest(kind=kind):
                self.setUp()
                if kind == "missing":
                    self.fake.drop_jobs = {ROOT_NAMES[0]}
                elif kind in ("extra", "duplicate"):
                    self.fake.other_job_changes = {"name": "check-root (4/3)" if kind == "extra" else ROOT_NAMES[1]}
                elif kind == "wrong count":
                    self.fake.jobs_changes[ROOT_NAMES[1]] = {"name": "check-root (2/4)"}
                elif kind == "plan count":
                    self.fake.root_count_line = 2
                elif kind == "missing marker":
                    self.fake.logs_by_job[ROOT_NAMES[1]] = ""
                elif kind == "duplicate marker":
                    self.fake.logs_by_job[ROOT_NAMES[1]] = root_marker(2) + "\n" + root_marker(2)
                elif kind == "wrong part marker":
                    self.fake.logs_by_job[ROOT_NAMES[1]] = root_marker(2) + "\n" + shard_marker(2)
                elif kind == "bare extra marker":
                    self.fake.logs_by_job[ROOT_NAMES[1]] = root_marker(2) + "\n" + queue.ROOT_SHARD_MARKER
                else:
                    plan = self.fake.job_log(self.fake.job_id(201, "check-plan"))
                    self.fake.logs_by_job["check-plan"] = plan + root_marker(2)
                self.refuses("shard|marker|job name appears twice")

    def test_incomplete_root_constant_pair_is_refused(self):
        del_key = dict(ROOT_CONSTANTS)
        del del_key["root_heavy"]
        self.fake.shard_files[queue.AGGREGATE_CONSTANTS] = json.dumps(del_key)
        self.refuses("both root_shard_size and root_heavy")

    def test_trusted_base_refuses_fixed_and_legacy_downgrades(self):
        for base, split in ((ROOT_CONSTANTS, True), (ROOT_CONSTANTS, False), (SHARD_CONSTANTS, False)):
            with self.subTest(base=base, split=split):
                self.fake = Fake(split=split)
                self.fake.base_shard_constants[M] = json.dumps(base)
                self.q = self.fake.make_queue()
                self.refuses("downgrades")

    def test_fixed_evidence_refuses_altered_or_missing_coverage_inputs(self):
        for path in ("lib/elzoo/check_selection.ex", "pieces/test_helper.exs",
                     "test/support/cure_consumer_case_test_helper.exs"):
            for oid in (None, "1" * 40):
                with self.subTest(path=path, oid=oid):
                    self.fake = Fake(split=True)
                    self.fake.fixed_inputs[A, path] = oid
                    self.q = self.fake.make_queue()
                    self.refuses("Fixed root coverage inputs are missing or changed: " + path)

    def test_second_candidate_uses_matrix_base_in_the_same_queue(self):
        self.fake.merge_oid = "e" * 40
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        # Same queue and startup checkout; main now includes the activation.
        first_merge = self.fake.merge_oid
        self.fake.__init__(split=True)
        self.fake.pr.update(number=80, headRefOid=B)
        self.fake.checkout_head = M
        self.fake.canonical_main = first_merge
        self.fake.base_shard_constants[first_merge] = json.dumps(ROOT_CONSTANTS)
        with self.assertRaisesRegex(queue.QueueError, "downgrades"):
            self.q.process(80)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_base_change_to_an_ancestor_revalidates_existing_evidence(self):
        self.fake = Fake(split=True)
        self.q = self.fake.make_queue()
        original = self.q.await_required_checks

        def checks(pr):
            original(pr)
            self.fake.canonical_main = "e" * 40
            self.fake.base_shard_constants[self.fake.canonical_main] = json.dumps(ROOT_CONSTANTS)

        self.q.await_required_checks = checks
        self.refuses("downgrades")
        self.assertIn("Main moved during check; validating against the new base", self.fake.messages)

    def test_candidate_rule_and_exclusions_are_not_read(self):
        extra_exclusion = "pieces/e/e/test/spec_test.exs"
        rule = (ROOT / "scripts/aggregate-shards.py").read_text() + f"\nROOT_B_TESTS.add({extra_exclusion!r})\n"
        selection = (ROOT / "lib/elzoo/check_selection.ex").read_text()
        self.fake.shard_files.update({"scripts/aggregate-shards.py": rule,
                                      "lib/elzoo/check_selection.ex":
                                          selection.replace("@root_b_tests ~w(", f"@root_b_tests ~w({extra_exclusion} ")})
        self.fake.logs_by_job[ROOT_NAMES[2]] = root_marker(3, ["pieces/b/b"])
        self.refuses("root-a shard 3 differs")
        del self.fake.logs_by_job[ROOT_NAMES[2]]
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        shows = self.fake.commands(["git", "show"])
        self.assertNotIn(["git", "show", f"{A}:scripts/aggregate-shards.py"], shows)
        self.assertNotIn(["git", "show", f"{A}:lib/elzoo/check_selection.ex"], shows)


class SpikeFastPath(unittest.TestCase):
    def setUp(self):
        self.fake = Fake(split=True)
        self.fake.pr_runs = [self.fake.pr_run(700)]
        self.fake.spike_runs = {700}
        self.fake.diff_paths = ["spikes/ash_foundation/mix.lock", "tasks/ELZ-158.md"]
        self.q = self.fake.make_queue(timeout=3600)

    def refuses(self, pattern):
        with self.assertRaisesRegex(queue.QueueError, pattern):
            self.q.process(79)
        self.assertFalse(self.fake.merged)

    def test_spike_run_merges_with_own_classification(self):
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual(0, self.fake.dispatches)
        self.assertEqual(4, len(self.fake.raw_diff_calls))      # with the two text-only classifications (ELZ-554)
        self.assertIn("mode=spike", self.fake.messages[-1])
        self.assertIn("check-spike:", self.fake.messages[-1])

    def test_echoed_scripts_are_not_success_markers(self):
        self.assertIn('echo "ELZOO CHECK PASSED"', self.fake.job_log(self.fake.job_id(600, "check-hosted")))
        self.assertIn('echo "ELZOO SPIKE CHECK PASSED"', self.fake.job_log(self.fake.job_id(600, "check-spike")))
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual(0, self.fake.dispatches)
        self.assertIn("mode=spike", self.fake.messages[-1])

    def test_echo_without_spike_marker_output_is_refused(self):
        self.fake.logs_by_job["check-spike"] = step_script_log("Record the spike check")
        self.refuses("Missing or duplicate spike marker")

    def test_spike_marker_script_is_neutral_but_output_in_other_jobs_is_refused(self):
        for job in ("check-plan", "check-hosted"):
            with self.subTest(job=job):
                self.setUp()
                original = self.fake.job_log(self.fake.job_id(600, job))
                self.fake.logs_by_job[job] = original + step_script_log("Record the spike check")
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.setUp()
                self.fake.logs_by_job[job] = original + queue.SPIKE_MARKER + "\n"
                self.refuses("Spike marker printed outside")

    def test_classifier_disagreement_dispatches_full(self):
        self.fake.diff_paths.append("mix.lock")
        self.q.process(79)
        self.assertEqual(1, self.fake.dispatches)
        self.assertTrue(self.fake.merged)
        self.assertNotIn("mode=spike", self.fake.messages[-1])

    def test_skipped_required_ash_step_dispatches_full_and_gleam_only_can_skip_it(self):
        steps = [{"name": "Verify the GitHub-hosted runner", "conclusion": "success"},
                 {"name": "Check the Ash spike", "conclusion": "skipped"},
                 {"name": "Record the spike check", "conclusion": "success"}]
        self.fake.jobs_changes = {"check-spike": {"steps": steps}}
        self.q.process(79)
        self.assertEqual(1, self.fake.dispatches)
        self.assertNotIn("mode=spike", self.fake.messages[-1])
        self.setUp()
        self.fake.diff_paths = ["spikes/gleam_ui/src/main.gleam"]
        self.fake.jobs_changes = {"check-spike": {"steps": steps}}
        self.q.process(79)
        self.assertEqual(0, self.fake.dispatches)
        self.assertIn("mode=spike", self.fake.messages[-1])
        self.assertTrue(any(m.startswith("ELZOO GLEAM EVIDENCE") for m in self.fake.messages))

    def test_other_markers_or_duplicate_spike_marker_are_refused(self):
        for job in ("check-plan", "check-spike", "check-hosted"):
            for marker in (queue.FULL_MARKER, queue.DOCS_MARKER, queue.PIECE_MARKER,
                           queue.AFFECTED_MARKER, *queue.PART_MARKERS, queue.SPIKE_MARKER):
                with self.subTest(job=job, marker=marker):
                    self.setUp()
                    self.fake.logs_by_job[job] = self.fake.job_log(self.fake.job_id(600, job)) + marker + "\n"
                    self.refuses("marker")

    def test_a_work_job_running_is_refused(self):
        self.fake.jobs_changes = {"check-root": {"conclusion": "success", "steps": [
            {"name": "Verify the GitHub-hosted runner", "conclusion": "success"}]}}
        self.refuses("work jobs ran beside it")

    def test_partial_rerun_and_wrong_head_or_runner_are_refused(self):
        for change in ({"started_at": "2026-11-09T00:59:00Z"},
                       {"head_sha": B}, {"runner_name": "other runner"}):
            with self.subTest(change=change):
                self.setUp()
                self.fake.jobs_changes = {"check-spike": change}
                self.refuses(".")

    def test_spike_classification_is_rechecked_before_merge(self):
        self.fake.raw_paths_later = ["mix.lock"]
        self.refuses("no longer matches")

    def test_same_freeze_and_first_parent_window_as_small_gate(self):
        self.fake.main_runs = [dict(id=9000, event="push", head_branch="main", status="completed",
                                   conclusion="failure", path=".github/workflows/symbolic-check.yml")]
        self.refuses("Main is frozen")
        self.setUp()
        self.fake.first_parent_chain = [M, A, B, "d" * 40, "e" * 40, "f" * 40]
        self.fake.covering_runs = {"f" * 40: [self.fake.main_head_run(head_sha="f" * 40)]}
        self.refuses("count=5")


OWN = "tasks/ELZ-100-own-task.md"
OTHER = "tasks/ELZ-101-other-task.md"
OWN_TEXT = ("# ELZ-100 — family/name: the own task\n\n- Dependencies: none\n\nClose the gap.\n\n## Acceptance\n\n"
            "1. The first acceptance line.\n2. Negative control: break it, see the test fail.\n")
OTHER_TEXT = "# ELZ-101 — family/other: another task\n\n- Dependencies: none\n\n## Acceptance\n\n1. Its line.\n"
HEAD_MERGE = "e" * 40      # the merge commit that GitHub reports for an amending pull request


def digest(text):
    return __import__("hashlib").sha256(text.encode()).hexdigest()


# Public review comments as returned by the issues API (ELZ-552).
REAL_REVIEW_RECORDS = {1281: ('9fe4898a894a445084df185efb0c6e25f9b27190',
        [{'body': 'Reviewer: independent reviewer; Claude Opus 5.5, same model, different session (no other '
                  'model family available: the Codex account on this host is not signed in)\n'
                  'Reviewed: 4379ae13d524b52679a6f26a0c36cfedfefb60d1\n'
                  'Findings: NOTE pieces/state/audit-log/lib/elzoo/audit_log.ex:161-196: verify/3 does not '
                  'check that the functions are owned by the audit owner. A function owned by another role '
                  'with the right path still verifies `:ok`. This was already so on main, and neither task '
                  'lines 67-68 nor README 122 make owner part of verify/3, so it is out of scope and not '
                  'caused by this change (AGENTS.md §4 l.176 limits work to acceptance); a follow-up task '
                  'could add it. NOTE '
                  'pieces/state/audit-log/test/elzoo/audit_log_postgres_test.exs:1342-1347: no test case '
                  "adds an extra schema (e.g. `pg_catalog, pg_temp, public`). The task's list (task "
                  'l.100-103) does not ask for one, and my PG19 probe shows it is stored as a different '
                  'text, which the exact `in` check refuses. No BLOCKER. Rules checked: task l.67-69: '
                  '`@search_paths` with its reason comment, and `secured?/1` at audit_log.ex:210-217 accepts '
                  'exactly the two texts. Task l.91-96, 97-99 and 100-103: tests at test.exs:1315, 1326 and '
                  '1339 assert the quoted proconfig and `{:ok, :ok}` under reading sessions with the setting '
                  'off and on; every listed near miss is refused under both writing settings, and so is '
                  'SECURITY INVOKER. Task l.104-105: all 34 tests pass. Task l.107-109: negative control '
                  'reproduced. Task l.70-82: README at 72-76 and 122-123, the piece.json claim and no `## '
                  'Changes` entry (AGENTS.md §4 l.186: nothing accepted is now refused). AGENTS.md §3 '
                  'l.104-121: release-plan `manifest_sha256` = sha256(piece.json) = 9b9bc883…, `note` == '
                  '`contract`, and the diff touches only paths listed at task l.83. verify/3 only reads '
                  "`proconfig` text and sets no session state, so it does not depend on the caller's "
                  '`quote_all_identifiers` and leaves it unchanged. PG19 probes (psql as superuser on a '
                  'disposable DB): creating the function with the setting on stores '
                  '`search_path="pg_catalog", "pg_temp"` whether the setting comes from the session, the '
                  'role (`ALTER ROLE … SET`) or the database (`ALTER DATABASE … SET`). With the setting off, '
                  '`"pg_catalog","pg_temp"`, `PG_CATALOG, PG_TEMP` and `\'pg_catalog\',\'pg_temp\'` all '
                  "store the accepted unquoted form, the same schemas. `'pg_catalog, pg_temp'` (one "
                  'literal), FROM CURRENT `pg_catalog,pg_temp`, `pg_catalog, "PG_TEMP"`, a trailing '
                  '`"$user"`, and a role-level search_path with no function SET (proconfig `{}`) all store '
                  'other texts and are refused. An added `work_mem` entry is still accepted, the same as on '
                  'main and harmless.\n'
                  'Tests: in my own detached worktree at 4379ae13, against a disposable PostgreSQL 19 from '
                  'scripts/worker-services.py with Elixir 1.20.5: `MIX_ENV=test mix test '
                  'pieces/state/audit-log/test`: exit 0, 34 passed (T9/T10 printed NOT EXERCISED: the role '
                  'is not superuser and cannot create roles). Negative control 1: audit_log.ex temporarily '
                  "reset to main's 6748d635 (accepts only the unquoted text). `mix test "
                  '…/audit_log_postgres_test.exs` with ELZ-526 tag filters: exit 2, 25/28 passed; '
                  'secured_under_quoted_identifiers, install_under_quoted_identifiers and '
                  'other_search_paths_refused each failed with `{{:error, :not_secured}, {:error, '
                  ':not_secured}}` vs `{:ok, :ok}`. Negative control 2: `secured?/1` temporarily made to '
                  'accept any search_path. `mix test …/audit_log_postgres_test.exs:1339`: exit 2, failed at '
                  '"search_path public, pg_temp written with quote_all_identifiers off". Both edits were '
                  'reverted and never committed. `git diff --check 6748d635 HEAD`: exit 0.\n'
                  'Verdict: no blocker open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1281#issuecomment-7365683774'},
         {'body': 'Reviewer: independent reviewer; Claude Opus 5.5, same model, different session (no other '
                  'model family available: the Codex account on this host is not signed in)\n'
                  'Reviewed: second pass '
                  '4379ae13d524b52679a6f26a0c36cfedfefb60d1..f6ff437c48c99d604f7a506735442a088e661363\n'
                  'Findings: none. The first pass had no BLOCKER (AGENTS.md §6 l.374-376: this pass reads '
                  'only a669ff75 and f6ff437c). NOTE 2 is corrected: '
                  'pieces/state/audit-log/test/elzoo/audit_log_postgres_test.exs:1344-1364 adds `pg_catalog, '
                  'pg_temp, public` to the near misses of task l.100-103. Every near miss is still written '
                  'under both settings, and one assertion (l.1364) lists every path that is not refused. The '
                  'stored-text refute, the right-path control and the SECURITY INVOKER case (l.1366-1375) '
                  'are kept. lib/ is not changed in the range, so `secured?/1` (audit_log.ex:210-217) still '
                  'accepts exactly the two texts of task l.55-56. README:169 and the piece.json test claim '
                  'name the extra schema and the new negative controls, and still no `## Changes` entry is '
                  "needed: nothing accepted is now refused (AGENTS.md §4). The release-plan.json row's "
                  '`manifest_sha256` 7284b46b… equals sha256(piece.json) at f6ff437c (AGENTS.md §3 l.121), '
                  'and `python3 scripts/check-roadmap.py` exits 0. The range touches only paths the task '
                  "lists. NOTE 1 of the first pass (verify/3 does not bind the functions' owner and body) is "
                  "left as it is on purpose and tracked as issue 1301. It is out of this task's scope and "
                  'not reopened here.\n'
                  'Tests: in my own detached worktree at f6ff437c (seeded deps/_build, Elixir 1.20.5), '
                  'against a disposable PostgreSQL 19 from scripts/worker-services.py: `MIX_ENV=test mix '
                  'test pieces/state/audit-log/test`: exit 0, 34 passed (T9/T10 printed NOT EXERCISED: the '
                  'role cannot create roles). Negative control A, prefix match (`secured?/1` temporarily '
                  'accepts any config that starts with an accepted text): `mix test '
                  '…/audit_log_postgres_test.exs:1339`: exit 2, `accepted` = `pg_catalog, pg_temp, public` '
                  'under off and on. Negative control B, order-free set match: same command, exit 2, '
                  '`accepted` = `pg_temp, pg_catalog` under off and on. Both results match the PR body. Both '
                  'edits were reverted with `git checkout HEAD -- pieces/state/audit-log/lib` and never '
                  'committed. `git diff --check 4379ae13 f6ff437c`: exit 0.\n'
                  'Verdict: no blocker open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1281#issuecomment-7369639423'},
         {'body': 'Reviewer: independent reviewer; Gemini 4 Carbon (High)\n'
                  'Reviewed: f6ff437c48c99d604f7a506735442a088e661363\n'
                  'Findings: NOTE pieces/state/audit-log/lib/elzoo/audit_log.ex:168-204: pre-existing on '
                  'main and out of scope of ELZ-526 '
                  '(tasks/ELZ-526-audit-log-verify-search-path-forms.md:40-41, 67-68, 76-78; AGENTS.md §4 '
                  "l.157, 165-166), recorded for the #1301 task because #1301's proposed 2-function "
                  'owner/md5(prosrc)/tgfoid check would still return :ok in three non-superuser states '
                  "reproduced on PostgreSQL 19: (1) `<carbonite>.triggers` `mode = 'ignore'` or altered "
                  '`primary_key_columns` (Carbonite V12 l.25-49 skips inserting into `changes` while '
                  'functions, bodies, owners and triggers stay intact), (2) '
                  '`<carbonite>.jsonb_redact_keys(jsonb, varchar[])` (Carbonite V12 l.113, `SECURITY '
                  "INVOKER` called inside `capture_changes()`'s `SECURITY DEFINER`, so handing it to the "
                  "application role executes as the audit owner while both trigger functions' owners and "
                  'bodies match), and (3) `pg_trigger` recreated pointing `tgfoid` at the genuine functions '
                  'with `WHEN (false)` (`tgqual IS NOT NULL`) or missing `INSERT|UPDATE|DELETE` / `ROW` bits '
                  'in `tgtype` (`proconfig` can also be tightened from `&1 in config` to `[path]` in #1301, '
                  'though PostgreSQL 19 already refuses non-superuser `ALTER FUNCTION … SET` on custom '
                  'parameters such as `override_mode` and `elzoo_audit.attribution` with SQLSTATE 42501). No '
                  'BLOCKER: every rule of tasks/ELZ-526-audit-log-verify-search-path-forms.md:13-14, 40-41, '
                  '67-84, 88-112 holds (`@search_paths` and `secured?/1` at audit_log.ex:210-217; '
                  'README.md:72-76, 121-123, 166-170 and no `## Changes` entry at 201; piece.json:21, 50; '
                  'release-plan.json `manifest_sha256` = 7284b46bc2ee…, `note == contract`, only listed '
                  'paths changed per AGENTS.md §3 l.98-128, §4 l.171-192, §5 l.200-220, 280-282, §6 '
                  'l.286-313); live PG19 probes confirmed `:not_secured` for reversed order, `pg_catalog` '
                  'alone, `"PG_CATALOG"`/`"PG_TEMP"`, extra schemas, `"$user"`, comma/escaped-quote schema '
                  'names (`\'pg_catalog, pg_temp\'`, `\'pg_catalog", "pg_temp\'`), `FROM CURRENT` '
                  'whitespace/mixed quoting, asymmetric 2-function states, and `ALTER ROLE`/`ALTER DATABASE` '
                  '`search_path` without function `proconfig`.\n'
                  'Tests: in a detached worktree at f6ff437c48c99d604f7a506735442a088e661363 with Elixir '
                  '1.20.5 and disposable PostgreSQL 19 from `scripts/worker-services.py`: `MIX_ENV=test mix '
                  'compile --warnings-as-errors`: exit 0; `MIX_ENV=test mix test '
                  'pieces/state/audit-log/test`: exit 0 (34 passed; T9/T10 printed NOT EXERCISED for '
                  'non-superuser/non-createrole test role); `python3 scripts/ci-change-class.py piece-paths '
                  '…`: exit 0 (`piece_only: true`); `python3 scripts/check-roadmap.py`: exit 0; `git diff '
                  "--check 6748d635..f6ff437c`: exit 0; negative control 1 (`audit_log.ex` reset to main's "
                  '`6748d635`, reverted): `MIX_ENV=test mix test '
                  'pieces/state/audit-log/test/elzoo/audit_log_postgres_test.exs:1314 …:1325 …:1339`: exit 2 '
                  '(0/3 passed, each failing with `{{:error, :not_secured}, {:error, :not_secured}}` vs '
                  '`{:ok, :ok}`); negative control 2 (`secured?/1` loosened to prefix match, reverted): '
                  '`MIX_ENV=test mix test '
                  'pieces/state/audit-log/test/elzoo/audit_log_postgres_test.exs:1339`: exit 2 (0/1 passed, '
                  'naming `pg_catalog, pg_temp, public` under `off` and `on`); temporary adversarial & '
                  '#1301-gap probe test (reverted): `MIX_ENV=test mix test '
                  'pieces/state/audit-log/test/elzoo/audit_log_postgres_test.exs:1378`: exit 0 (1 passed).\n'
                  'Verdict: no blocker open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1281#issuecomment-7370876841'}]),
 1206: ('d05491338b53a4f97a94ee961a569c4772c9a1fc',
        [{'body': 'Reviewer: independent reviewer; Claude Opus 5.5 (claude-opus-5-5), same model, different '
                  'session (no other model family available: the Codex account on this host is not signed '
                  'in)\n'
                  'Reviewed: 6952009dd9cb32926a56fe500a72c21e5d8e5517\n'
                  'Findings: BLOCKER pieces/state/event-log/lib/elzoo/durable_log/store.ex:48 and :123: two '
                  'Contract rules have no test. `Store.classify_write/2` accepting `:lookup_unsupported` and '
                  '`Store.read/3` accepting the `:lookup` reply `{:error, :lookup_unsupported}` are not '
                  'exercised (the `NoLookup` case in durable_log_memory_test.exs:514 stops at the '
                  '`function_exported?` branch in durable_log.ex:59 and never reaches Store.read). Probe: '
                  'removing `lookup_unsupported` from `@rejections` and deleting store.ex:123 left the suite '
                  'at 78/78 passed. Fix: add a stub Store that exports `lookup/3`, have it return `{:error, '
                  ':lookup_unsupported}` and an append `{:rejected, :lookup_unsupported}`, and assert that '
                  '`Log.lookup/5` and `Store.write/4` pass those through (task file lines 48-54; AGENTS.md '
                  '§4 lines 212-213, §6 lines 372-373) — BLOCKER '
                  'pieces/state/event-log/lib/elzoo/durable_log/memory.ex:420-429 (read/read_at): Contract '
                  'item 4, "`read` and `read_at` return the stored record with its `lookup_key`", has no '
                  'test. No test reads a keyed record back through `Memory.read`/`read_at`/`Log.read`, so a '
                  'Store that drops the map entry would pass. The code is correct today because it stores '
                  'the row unchanged (task file lines 60-63; AGENTS.md §4 lines 212-213) — NOTE '
                  'pieces/state/event-log/lib/elzoo/durable_log.ex:62-63: `DurableLog.lookup/5` returns '
                  '`{:error, :invalid_lookup_key}` for an invalid key and also for an invalid stream. That '
                  "return is not in the Contract's list of returns (task file lines 57-59), nor in the "
                  'README/piece.json description (README.md:24). Document it, or name the stream case '
                  '`:invalid_stream` — NOTE '
                  'pieces/state/event-log/test/elzoo/durable_log_writer_test.exs:491-495 and :503-504: the '
                  'counting test asserts at least one `:head` call, not exactly one. It refutes only further '
                  '`:read` calls, not `:read_at`, and it does not assert the head re-read after the '
                  'conflict. A head-start Writer that read records 1..5,000 via `read_at`, or issued extra '
                  'head reads, would pass (task file lines 112-114). Add `refute_received {:store_call, '
                  ':head, _}` / `{:store_call, :read_at, _}` — NOTE lib/elzoo/durable_log/conformance.ex '
                  '`lookup_conflict_before_duplicate`: the eight concurrent same-key appends all use '
                  '`expected` 2, so CAS alone makes exactly one commit and the key check is not what the '
                  'case exercises. This is acceptable for the Contract wording (task file line 79) but it is '
                  'weak evidence for a Store whose key uniqueness is a separate constraint. Checked with no '
                  'finding: digest stability (codec.ex unchanged canonical_bytes; test memory_test:473-479), '
                  'Record struct unchanged (durable_log.ex:34), preflight invalid and in-batch duplicate key '
                  '(durable_log.ex:122-139, conformance L2), CAS before duplicate (memory.ex cond order, '
                  'L3), duplicate refusal across batches (negative control: removing memory.ex duplicate '
                  'clause fails L2 and the writer head-start test), staged/rolled-back invisibility (L4), '
                  'retention frees keys (memory.ex:612-621, L5), key index O(1) (reduction test), head-start '
                  'init/conflict/torn-tail repair/`:invalid_start` (writer.ex:228-312, 353-355), README `## '
                  'Changes` entry and piece.json `contract`/`limits`/`grounding` match the code, the '
                  "release-plan `note` equals `contract`, and every changed path is within the task's Paths "
                  '(task file line 96; AGENTS.md §3).\n'
                  'Tests: in a scratch worktree at 6952009d with a temporary uncommitted mix.exs pin edit '
                  '(1.20.5 -> 1.20.4, host has no 1.20.5): `MIX_ENV=test mix test '
                  'pieces/state/event-log/test --warnings-as-errors`: exit 0 (78 passed); probe without the '
                  '`lookup_unsupported` acceptance in store.ex:48,123: exit 0 (78 passed, the rule is '
                  'untested); negative control without the Memory duplicate-key clause: exit 2 (L2 and the '
                  'head-start writer test fail); all edits reverted. I did not run `mix check --piece`.\n'
                  'Verdict: blockers open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1206#issuecomment-7351285061'},
         {'body': 'Reviewer: independent reviewer; Claude Opus 5.5 (claude-opus-5-5), same model, different '
                  'session (no other model family available: the Codex account on this host is not signed '
                  'in)\n'
                  'Reviewed: second pass '
                  '6952009dd9cb32926a56fe500a72c21e5d8e5517..7c30703ffc960a9f0aae02d7e35319d17f67d3e2\n'
                  'Findings: NOTE tasks/ELZ-453-event-log-lookup-key.md lines 57-59: the task text lists '
                  "lookup/5's returns without `{:error, :invalid_lookup_key}`. The code "
                  '(pieces/state/event-log/lib/elzoo/durable_log.ex:52-54, 62-63), README.md:24 and '
                  'piece.json now document that return for an invalid key or stream, and '
                  'durable_log_memory_test.exs:513-514 tests it. The task line is being amended, so this is '
                  'not a blocker. Prior BLOCKER 1 is corrected: the `KeylessStore` test '
                  '(durable_log_memory_test.exs:562-589) covers `Store.read/3`, `lookup/5` and '
                  '`Store.write/4` passing `:lookup_unsupported` through. Removing it from `@rejections` '
                  '(store.ex:48) or deleting store.ex:123 now fails that test. Prior BLOCKER 2 is corrected: '
                  'durable_log_memory_test.exs:591-602 checks read, read_at and DurableLog.read of a keyed '
                  'record. Stripping `:lookup_key` from the Memory read_at reply fails it. Prior NOTE on the '
                  'head-start Store calls is corrected: durable_log_writer_test.exs:500-520 asserts the '
                  'exact call lists ([head, capabilities, read 5_001] at start; [append, head, capabilities, '
                  'read 5_003] after the conflict). An injected `read_at` of record 1 in from_head fails it. '
                  'Prior NOTE on the race is corrected: conformance.ex:579-605 has eight racers that re-read '
                  'the head, and the key check refuses seven of them. Removing the Memory key check now '
                  'fails L2, L3 and the writer head-start test. The new commit adds nothing outside the task '
                  'paths, the release-plan `manifest_sha256` equals the SHA-256 of piece.json at the head, '
                  'and `note` equals `contract` (task file line 96; AGENTS.md §3 index rule, §4 lines '
                  '212-213, §6 lines 372-376).\n'
                  'Tests: in a scratch worktree at 7c30703f with a temporary uncommitted mix.exs pin edit '
                  '(1.20.5 -> 1.20.4): `MIX_ENV=test mix test pieces/state/event-log/test '
                  '--warnings-as-errors`: exit 0 (80 passed); `mix test pieces/state/event-log/test` with '
                  'each mutation, each one reverted: without the `lookup_unsupported` rejection: exit 2 '
                  '(79/80); without the store.ex:123 read reply: exit 2 (79/80); without the Memory '
                  'duplicate-key clause: exit 2 (77/80); with a `read_at` added to from_head: exit 2 '
                  '(79/80); with lookup_key stripped from the Memory read_at reply: exit 2 (79/80). I did '
                  'not run `mix check --piece`.\n'
                  'Verdict: no blocker open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1206#issuecomment-7352317702'},
         {'body': 'Reviewer: independent reviewer; Gemini 4 Carbon\n'
                  'Reviewed: cdba31cbd7ace9ee014da8ded1c1f11a933e1845\n'
                  'Findings: BLOCKER pieces/state/event-log/lib/elzoo/durable_log/writer.ex:310-312 and '
                  'pieces/state/event-log/test/elzoo/durable_log_writer_test.exs:642-663: the named Contract '
                  'boundary in pieces/state/event-log/README.md:25, pieces/state/event-log/piece.json:28 and '
                  'proposed Amendment 9 Passage 2 ("until the two agree (at most 16 times, then {:storage, '
                  ':unavailable})") has no test, and tries \\\\ 16 is off by one from that prose '
                  '(from_head/3 consumes the first try on the initial Log.read above head, so it issues 16 '
                  'reads above the head in total — 15 re-reads — whereas the prose says it "reads above that '
                  'again ... at most 16 times", which is tries \\\\ 17 or prose naming 16 total tail reads / '
                  '15 re-reads); Interleaving (durable_log_writer_test.exs:92) fires once (tries goes 16 -> '
                  '15), and mutating writer.ex:310-312 to tries \\\\ 2 and {:error, :malformed} left the '
                  'suite at 83/83 passed; align tries and the prose/Amendment 9 count and add a '
                  'deterministic interleaving test where the last allowed re-read succeeds and one more '
                  'mismatch stops with {:error, {:storage, :unavailable}} at init and {:shutdown, {:storage, '
                  ':unavailable}} after {:conflict, observed} on conflict '
                  '(tasks/ELZ-453-event-log-lookup-key.md lines 66-76 + Amendment 9 Passage 2; README.md:25; '
                  'piece.json:28; AGENTS.md §4 lines 212-216, §6 lines 357-358, 372-373, 413-417) — NOTE '
                  'pieces/state/event-log/lib/elzoo/durable_log/writer.ex:315: if another writer commits and '
                  'retains past head.revision between Store.read(:head) (writer.ex:238) and Log.read(..., '
                  'head.revision + 1, 2) (writer.ex:315), from <= low_water holds and Log.read returns '
                  '{:error, {:pruned, low}} (memory.ex:402-403), stopping a head-start Writer with '
                  '{:storage, {:pruned, low}} even though it needs no pruned records; matching {:error, '
                  '{:pruned, low}} when low > head.revision -> from_head(state, %{revision: low, low_water: '
                  'low}, tries - 1) closes that window within the same retry budget '
                  '(tasks/ELZ-453-event-log-lookup-key.md lines 66-74 + Amendment 9 Passage 2; README.md:25; '
                  'AGENTS.md §6 lines 372, 379-380) — NOTE '
                  'pieces/state/event-log/lib/elzoo/durable_log/store.ex:57-59 and '
                  'pieces/state/event-log/README.md:24,54-56: Writer.append/4 (writer.ex:75-77) refuses '
                  'keyed batches on a Store module without lookup/3, matching Amendment 9 Passages 1 and 3, '
                  'while direct Store.write(store, :append, ...) (store.ex:57) dispatches without that '
                  'check, so a non-Writer caller passing %{lookup_key: key} to a keyless Store (e.g. '
                  'integration/sql before ELZ-454) would still commit and drop the key; either guard :append '
                  'in Store.write/4 when a record carries :lookup_key and the module lacks lookup/3, or '
                  'qualify "so no Store can commit a keyed record and drop its key" in README.md:24,55-56, '
                  'piece.json:27 and Amendment 9 Passage 1 as holding through Writer.append/4 '
                  '(tasks/ELZ-453-event-log-lookup-key.md lines 30-39, 48-51 + Amendment 9 Passage 1; '
                  'AGENTS.md §6 lines 372, 379-380). Checked with no other finding: code and proposed '
                  'Amendment 9 Passages 1–3 agree aside from the retry-count wording and Writer-scope '
                  'qualification above; (1) Code.ensure_loaded?/1 + function_exported?(module, :lookup, 3) '
                  '(writer.ex:375-376, durable_log.ex:60) is the right zero-I/O capability check, conforming '
                  'lookup/3 Stores either persist/index keys (Memory, L1–L5) or reject keyed writes with '
                  '{:rejected, :lookup_unsupported} when unmigrated (KeylessStore, store.ex:48,73-74,123), '
                  'no in-repo wrapper Store exports lookup/3 over a keyless inner Store, Writer.append/4 '
                  'refuses the whole batch atomically after preflight/3 without calling the Store, and '
                  'unkeyed 3-tuple callers are unchanged; (2) from_head/3 calls Log.replay/3 only when '
                  'read_head.revision == head.revision on from = head.revision + 1 (limit 2), so no '
                  'committed row is ever replayed once or twice, CAS prevents skipping or duplicating '
                  'sequences on conflicts, a single staged row at head.revision + 1 yields tail: :torn '
                  '(repaired on init, {:storage, :unfenced} on conflict) while >=2 rows mark :beyond_head '
                  'corruption, and exhausting the cap requires consecutive per-read commits on the same '
                  'stream and cleanly returns {:storage, :unavailable}; (3) Memory keys index %{{stream, '
                  'key} => seq} (memory.ex:236,436-438,476,487-491,612-621) makes lookup and duplicate '
                  'checks O(1) map lookups with no cross-process map copy '
                  '(durable_log_memory_test.exs:531-560), start: :head keeps seen == %{} (writer.ex:161), '
                  'and replay/3 + paged recovery stay O(n) (durable_log.ex:197, writer.ex:348, '
                  'durable_log_test.exs:273-290); Record struct (durable_log.ex:33), digest invariance '
                  '(codec.ex:33-39), Conformance.lookup_checks/0 L1–L5, README/piece.json/release-plan.json '
                  '(manifest_sha256 and note) and changed paths all match the Contract '
                  '(tasks/ELZ-453-event-log-lookup-key.md lines 15-102; AGENTS.md §3 lines 104-141, §4 lines '
                  '168-216, §5 lines 242-243).\n'
                  'Tests: in a detached scratch worktree at cdba31cb on pinned Elixir 1.20.5 via cpu.sh: '
                  'MIX_ENV=test mix deps.get: exit 0; MIX_ENV=test mix test pieces/state/event-log/test '
                  '--warnings-as-errors: exit 0 (83 passed); negative-control probe mutating '
                  'writer.ex:310-312 to tries \\\\ 2 and {:error, :malformed} (reverted): MIX_ENV=test mix '
                  'test pieces/state/event-log/test: exit 0 (83 passed, proving the 16-try/:unavailable '
                  'boundary is untested); regression and negative-control check with writer.ex at d1a5eab2 '
                  '(reverted): MIX_ENV=test mix test '
                  'pieces/state/event-log/test/elzoo/durable_log_writer_test.exs: exit 2 (23/26 passed, 3 '
                  'failed: Keyless refusal and 1-record and 3-record Interleaving cases); python3 '
                  'scripts/ci-change-class.py piece-paths <changed paths>: exit 0 (piece_only: true); '
                  'python3 scripts/check-roadmap.py: exit 0; git diff --check <merge-base>..HEAD: exit 0. '
                  'Did not run mix check --piece.\n'
                  'Verdict: blockers open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1206#issuecomment-7365183998'},
         {'body': 'Reviewer: independent reviewer; Gemini 4 Carbon\n'
                  'Reviewed: second pass '
                  'cdba31cbd7ace9ee014da8ded1c1f11a933e1845..ef5796b47f145c683ed71d089cc993931d6ef514\n'
                  'Findings: none (prior BLOCKER corrected in '
                  'pieces/state/event-log/lib/elzoo/durable_log/writer.ex:313-342 and '
                  'pieces/state/event-log/test/elzoo/durable_log_writer_test.exs:681-707: @head_rereads 16 '
                  'with reread/3 allows at most 16 re-reads after the first read above head, matching '
                  'tasks/ELZ-453-event-log-lookup-key.md lines 80-82, README.md:25 and piece.json:28, and '
                  'deterministic tests cover 16 moving re-reads succeeding and 17 stopping start with '
                  '{:error, {:storage, :unavailable}} and stopping after a conflict with {:shutdown, '
                  '{:storage, :unavailable}} after replying {:conflict, 3}; prior pruned-read NOTE corrected '
                  'in writer.ex:332-333 and durable_log_writer_test.exs:709-714: {:error, {:pruned, low}} '
                  'with low > head.revision re-reads :head within the same 16-re-read budget without looping '
                  'on low <= head.revision or failed :head reads; prior Store.write/4 NOTE soundly answered '
                  'in writer.ex:73-75, README.md:24,55-57 and piece.json:27: because a caller bypassing '
                  "Writer can invoke either Store.write/4 or a provider's append/5 directly and "
                  'Store.write/4 lacks fold/limits for preflight, scoping the refusal guarantee to '
                  'Writer.append/4, stating that a lookup/3 Store unable to store keys refuses the append '
                  'itself, and stating that direct Store.write/4 or append/5 callers must not pass keyed '
                  'records to a Store without lookup/3 is true, sufficient, and matches '
                  'tasks/ELZ-453-event-log-lookup-key.md lines 32-37 and 45-56 on origin/main; '
                  'release-plan.json manifest_sha256 matches piece.json at ef5796b4, note equals contract, '
                  'and only listed task paths changed; tasks/ELZ-453-event-log-lookup-key.md lines 30-56, '
                  '71-87, 97-113, 132-140; AGENTS.md §3 lines 104-141, §4 lines 212-216, §6 lines 372-388, '
                  '413-417)\n'
                  'Tests: in a detached scratch worktree at ef5796b4 on pinned Elixir 1.20.5 via cpu.sh: '
                  'MIX_ENV=test mix deps.get: exit 0; MIX_ENV=test mix test pieces/state/event-log/test '
                  '--warnings-as-errors: exit 0 (87 passed); negative controls in '
                  'durable_log_writer_test.exs, each reverted: @head_rereads 15: exit 2 (29/30 passed, 1 '
                  'failed); reread/3 returning {:error, :malformed} at 0: exit 2 (28/30 passed, 2 failed); '
                  'without the {:error, {:pruned, low}} clause: exit 2 (29/30 passed, 1 failed); python3 '
                  'scripts/ci-change-class.py piece-paths <changed paths>: exit 0 (piece_only: true); '
                  'python3 scripts/check-roadmap.py: exit 0; git diff --check <merge-base>..HEAD: exit 0. '
                  'Did not run mix check --piece.\n'
                  'Verdict: no blocker open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1206#issuecomment-7367820869'}]),
 1193: ('c299748d71ddbc4b54b903278e0d116f5eb43e3e',
        [{'body': 'Reviewer: independent reviewer; Claude Opus 5.5 (claude-opus-5-5), same model, different '
                  'session (no other model family available: the Codex account on this host is not signed '
                  'in)\n'
                  'Reviewed: 0b4399c80fa901a2bda55fe5414e90d2414b9144\n'
                  'Findings: BLOCKER pieces/state/artifact/lib/elzoo/artifact.ex:418-422: no test covers the '
                  'abort that put/5 does after `{:commit_failed, %{evidence: :size_mismatch}}`, '
                  '`:staging_expired`, `:access_denied` or `:expired`. These are rule 1 of the Contract '
                  '(task file lines 24-30), and README.md:223 and the piece.json contract claim them. '
                  'Negative control at the head: I removed `:size_mismatch` from line 419 and changed line '
                  '422 to `reason in []`, so put kept the staged version in all four cases; `mix test '
                  'pieces/state/artifact/test` still passed all 60 tests (exit 0), and I reverted the edit. '
                  '`:access_denied` and `:expired` are reachable through put/5 (a caller that the committed '
                  'head denies, or a head whose access has expired; compare L20/L21) and need a scenario '
                  'that fails without the abort (AGENTS.md section 4 line 212; section 6 line 372: a claim '
                  'with no evidence). | NOTE pieces/state/artifact/lib/elzoo/artifact.ex:392-393: the result '
                  'of abort/3 is discarded. If that abort loses its own CAS to a third writer, the version '
                  "stays `:staging` and nothing retries it. Task lines 30-33 allow this (the abort's outcome "
                  "does not change put's result), and delete_all/3 and reap/3 remove the version, so this "
                  'note is only for the record. | NOTE '
                  'pieces/state/artifact/test/elzoo/artifact_postgres_test.exs:148 and '
                  'artifact_test.exs:1153,1164: E4/E7 and PE4/PE7 run over FakeS3, not the disposable S3 '
                  'server that task lines 144-145 name. The faults are injected (task lines 124-126, 135), '
                  'and the PR body says so. Accepted. | NOTE '
                  'pieces/state/artifact/test/support/artifact_test_helper.exs:880: task line 131 says that '
                  'a repeat gives cleanup outcomes `:absent`. The test accepts `:deleted` or `:absent` '
                  "because MinIO answers 204 for an absent key. The PR body's Assumptions line says so, and "
                  '`complete` treats the two values the same. Accepted. Everything else checked: rules 1-4 '
                  'and each acceptance scenario map to code and tests (E1-E10, PE1-PE9). The E1/E2/E3/E5 '
                  "regression tests fail on main's code (states stay `:staging`, and main has no "
                  'delete_all/3). The Cure laws E1-E3 are in the L18 law list. `manifest_sha256` matches '
                  'piece.json and `note` equals `contract`. README has the `## Changes` entry and marks the '
                  "change breaking. Changed paths stay within the task's listed paths (AGENTS.md section "
                  '3).\n'
                  'Tests: on a detached checkout of the head, with Elixir 1.20.5/OTP 29, a disposable '
                  'PostgreSQL 19 and the pinned MinIO (loopback): `mix test pieces/state/artifact/test`: '
                  'exit 0 (60 tests, 0 failures); the negative control above, `mix test '
                  'pieces/state/artifact/test`: exit 0 (60 passed, which shows the gap), then reverted\n'
                  'Verdict: blockers open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1193#issuecomment-7346440420'},
         {'body': 'Reviewer: independent reviewer; Claude Opus 5.5 (claude-opus-5-5), same model, different '
                  'session (no other model family available: the Codex account on this host is not signed '
                  'in)\n'
                  'Reviewed: second pass '
                  '0b4399c80fa901a2bda55fe5414e90d2414b9144..0f3dcb265394458b0f04f36d715e657b70d1a090\n'
                  'Findings: none open. The BLOCKER (artifact.ex:431-435, the put/5 abort reasons) is '
                  'corrected. E11/PE11 cover `:size_mismatch` (FakeS3 answers HEAD with another '
                  'content-length). E12/PE12 cover `:staging_expired`, `:access_denied` and `:expired`, each '
                  'with its own `:deleted` state assertion and abort event '
                  '(artifact_test_helper.exs:836-875). With my first-pass negative control applied again, '
                  'the suite fails E11, E12, PE11 and PE12. E12 stops at its first failing assertion (line '
                  '850, staging_expired). On reading, the access_denied and expired parts each have their '
                  'own `:deleted` assertion, so dropping either reason alone would also fail (task lines '
                  '24-30; AGENTS.md section 4 line 212). NOTE 1 is addressed: `abandon/5` '
                  '(artifact.ex:412-423) retries an abort that lost its own CAS, at most `@put_retries` more '
                  "times. After that the version stays staging with no event, and put/5's result is "
                  'unchanged, which task lines 30-33 allow. E13/PE13 cover the retry: changing the guard to '
                  '`tries > 99` (no retry) fails E13 and PE13. NOTE 2 was declined, and the reason holds: '
                  'the HEAD size, refused and unknown answers are injected faults (task lines 124-126, 135) '
                  'that MinIO cannot produce on demand. NOTE 3 is addressed: the test now asserts `cleanup '
                  '== %{4 => :deleted}` and `%{1..4 => :deleted}` exactly (artifact_test_helper.exs:972, '
                  '985-987). That passed on the pinned MinIO, and README.md:243-245 says that S3 answers '
                  "204, so the outcome is `:deleted`. The new commits add no blocker: README's `E1–E13` text "
                  'and the piece.json claims match the tests; `manifest_sha256` equals the SHA-256 of '
                  'piece.json (b22d9885…) and `note` equals `contract`; no merge commit is in the range; no '
                  "path outside the task's list changed (AGENTS.md section 3, section 6 line 372).\n"
                  'Tests: on a detached scratch worktree of 0f3dcb26, with Elixir 1.20.5/OTP 29, a '
                  'disposable PostgreSQL 19 and the pinned MinIO (loopback): `mix test '
                  'pieces/state/artifact/test`: exit 0 (66 passed). Negative control 1 (drop '
                  '`:size_mismatch` and change line 435 to `reason in []`), `mix test '
                  'pieces/state/artifact/test`: exit 2 (62/66; E11, E12, PE11 and PE12 fail), reverted. '
                  'Negative control 2 (abort retry guard `tries > 99`), `mix test '
                  'pieces/state/artifact/test`: exit 2 (64/66; E13 and PE13 fail), reverted.\n'
                  'Verdict: no blocker open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1193#issuecomment-7347253307'},
         {'body': 'Reviewer: independent reviewer; Claude Opus 5.5 (claude-opus-5-5), same model, different '
                  'session (no other model family available: the Codex account on this host is not signed '
                  'in)\n'
                  'Reviewed: second pass '
                  'c5f7fb92806d0834bfe4207253b915f2e726be36..6a4b283bd2c030177acb6293ef18c964bcae770f\n'
                  'Findings: BLOCKER pieces/state/artifact/lib/elzoo/artifact.ex:876-884: `result/6` reads '
                  "the clock after the pass's object deletes (833) and cleanup deletes (845), and decides "
                  '`unsettled` with `created_at_unix_ms + staging_ttl_ms > now`. If the TTL point falls '
                  'between the DELETE and that clock read, the version counts as settled although its only '
                  "DELETE ran while the unknown PUT could still be installed, by the PR's own bound "
                  '(README.md:245-249). The result is `complete: true` with bytes left. Reviewer probe (a '
                  'temporary test, not committed): stage with PUT 500 (`upload: :uncertain`); a clock that '
                  'reads created+59_999 in `erase` and created+60_000 in `result` (staging_ttl_ms 60_000); '
                  '`delete_all/3` returns `%{deleted: [1], object: %{1 => :deleted}, unsettled: [], '
                  'complete: true}`; a PUT of the key then (the late install) leaves `ObjectStore.head` '
                  '`:found`. Fix: read `now` once before the first object delete of the final pass, compare '
                  'against that, and add the probe as a test (AGENTS.md section 4 line 212; section 6 line '
                  '372; ELZ-487 task lines 75-77 "then … no recorded object key is left"). | NOTE '
                  'artifact.ex:141 and README.md:245-249: `staging_ttl_ms` is a policy assumption, not a '
                  'bound that S3 gives. A store can install a PUT whose client saw an unknown outcome at any '
                  'later time. `new/1` accepts any `staging_ttl_ms >= 1` with no relation to `object_opts` '
                  '`deadline_ms`. State in README limits and piece.json `limits` that completeness assumes '
                  'the store installs or drops an unknown PUT within `staging_ttl_ms` of the stage, and that '
                  '`staging_ttl_ms` must be far above the object-store deadline. With the default of 1 h, I '
                  'accept the assumption once it is stated. | NOTE README.md:252-255: the remaining window '
                  'is not stated exactly. It names a stage whose PUT lands before the final head check and '
                  'whose record lands after it. It omits a stage whose record append never commits: a lost '
                  "CAS (delete_all/3's own deletion appends cause exactly this for a concurrent stage, and "
                  'put/5 then retries under a new version), a rejection, or a crash. No record ever names '
                  'those bytes. The PR\'s Limits line says this ("a stage that lost its record append"); '
                  'README should say it too. With that stated, main is sound with ELZ-487 alone. `complete` '
                  'is scoped to recorded keys. Both windows are the existing stage-before-record defect '
                  '(#1133), which ELZ-491 closes with record-first plus `sweep_unrecorded`. Closing it here '
                  'would duplicate ELZ-491, so I do not require it here. | NOTE ELZ-487 task line 65: '
                  '`interrupted` is "the bare reason of the failing append". It can now also be a '
                  '`{:commit_failed, %{expected: revision, observed: observed}}` that the head recheck '
                  'builds with no failing append (artifact.ex:860-862), a `load/3` error, or a '
                  '`store_head/2` error (artifact.ex:851). Task lines 74-77 (result shape and `complete`) '
                  'lack `unsettled` and the "at the final head check" scope; I understand they are being '
                  'amended. Line 131 (`:absent`) was already noted. | NOTE ELZ-488 task line 28: the ordered '
                  '`:delete_incomplete` reasons have no slot for an `{:ok, %{complete: false}}` that has '
                  'only a non-empty `unsettled` (no error, no `interrupted`, no `refused`, no pending object '
                  'outcome), so recipe-store would have no reason to report; it needs one, for example '
                  '`{:unsettled, versions}`. Its #1120 regression (line 65, `{:ok, :deleted}`) now holds '
                  "only when the staging version's upload was acknowledged. | NOTE ELZ-491 task lines 57-59: "
                  'after ELZ-491 every newly staged record carries `upload: :uncertain`. Every '
                  'never-committed version (any staging or aborted one) is then `unsettled` for '
                  "`staging_ttl_ms` (1 h by default) after its stage, so delete_all/3 and ELZ-488's delete/3 "
                  "stay incomplete for up to an hour after any concurrent stage, and ELZ-488's line-65 "
                  'regression with a fresh staging version would fail. That is conservatively correct under '
                  "record-first (a PUT may be in flight), but ELZ-491's and ELZ-488's text should say it. "
                  'Everything else checked: the head recheck (848-865) shares one retry budget with conflict '
                  'retries and stops with `complete: false`. A version staged before the recheck is swept by '
                  'another pass (E15/PE15). `Record.fold` `committed` excludes versions whose object a '
                  'commit verified. E14/PE14 cover unsettled and settled. `manifest_sha256` (80e4a874…) '
                  'equals piece.json and `note` equals `contract`. The range has no merge, and no path '
                  "outside the task's list changed.\n"
                  'Tests: on a detached scratch worktree of 6a4b283b, with Elixir 1.20.5/OTP 29, a '
                  'disposable PostgreSQL 19 and the pinned MinIO (loopback): `mix test '
                  'pieces/state/artifact/test`: exit 0 (70 passed). Negative control with the head recheck '
                  'dropped (a moved head treated as unchanged): exit 2 (68/70; E15 and PE15 fail), reverted. '
                  'Negative control with `unsettled` dropped from `complete`: exit 2 (68/70; E14 and PE14 '
                  'fail), reverted. Reviewer probe `mix test '
                  'pieces/state/artifact/test/elzoo/zz_probe_test.exs`: exit 2 (complete true, head '
                  '`:found`), file removed.\n'
                  'Verdict: blockers open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1193#issuecomment-7349183251'},
         {'body': 'Reviewer: independent reviewer; Claude Opus 5.5 (claude-opus-5-5), same model, different '
                  'session (no other model family available: the Codex account on this host is not signed '
                  'in)\n'
                  'Reviewed: second pass '
                  '6a4b283bd2c030177acb6293ef18c964bcae770f..6d8d0849ffbf3be9cbd6f433036e8dc919f71529\n'
                  'Findings: The previous BLOCKER is corrected for a single pass. Each pass reads the clock '
                  'once, before its first object delete (artifact.ex:834). My probe in that form (pass '
                  'reading at created+59_999, the TTL point during the delete) now gives `unsettled: [1], '
                  'complete: false`. The new E14 case fails with a second clock reading at the result: E14 '
                  'and PE14 fail. | BLOCKER pieces/state/artifact/lib/elzoo/artifact.ex:843-849 with 834: '
                  'the same false completion remains across passes. A version moved in pass 1 is deleted '
                  'only in pass 1: `cleanup` excludes every version in `acc.moved`. But `unsettled` uses the '
                  'reading of the final pass. When a concurrent stage moves the head (the E15 path) and the '
                  "TTL point falls between pass 1's reading and pass 2's reading, an uncertain version whose "
                  'only DELETE ran before its TTL point counts as settled. Reviewer probe B (a temporary '
                  "test, not committed): stage v1 with PUT 500; a hook stages v2 after pass 1's deletion "
                  'append; clock readings are created+1 and created+1 for pass 1 and created+600_000 after '
                  'that; staging_ttl_ms is 60_000. `delete_all/3` returns `%{deleted: [1, 2], unsettled: [], '
                  "complete: true}`. A PUT of v1's key then (installed within staging_ttl_ms of the stage, "
                  'so the Need holds) leaves `ObjectStore.head` `:found`. Fix, either: decide `unsettled` '
                  "with the first pass's reading, which comes before every delete of the call; or stop "
                  "excluding earlier-moved versions from each later pass's `cleanup`, so that every "
                  "version's last DELETE follows the final reading. Add probe B as a test (AGENTS.md section "
                  '4 line 212; section 6 line 372; ELZ-487 task lines 75-77). | BLOCKER '
                  'pieces/state/artifact/README.md:259-262 and the piece.json `limits` entry: the Need is '
                  'anchored at the wrong point. It says "the store installs no upload later than '
                  '`staging_ttl_ms` after it was sent", but the code settles at `created_at_unix_ms + '
                  'staging_ttl_ms` (artifact.ex:884). `created_at_unix_ms` is read by `do_stage` '
                  '(artifact.ex:209) before the stream load, the hashing and the PUT dispatch. An install at '
                  'sent + staging_ttl_ms - ε satisfies the stated Need, yet comes after the version was '
                  'settled and its last DELETE ran, so `complete: true` can be false under the stated Need. '
                  'Word the Need as: no upload is installed later than `created_at_unix_ms + '
                  "staging_ttl_ms`, measured on the Piece's `clock`, which must be real time. The host then "
                  "sets `staging_ttl_ms` above the stage's time from its clock reading to the end of the PUT "
                  '(stream load, hashing, the request deadline) plus any time the store or a proxy may still '
                  'apply an accepted request. A host can satisfy that wording by choosing a large margin, as '
                  'the 1 h default does. | NOTE README.md:262-266: no S3 provider or MinIO publishes a bound '
                  'on "any time the store or a proxy may still apply a request it has accepted". The host\'s '
                  'value is an estimate, so the README could say so and recommend keeping the 1 h default '
                  'far above `deadline_ms`. | NOTE: no task-text line differs beyond those I listed in the '
                  'last pass (ELZ-487 lines 65, 74-77 and 131; ELZ-488 lines 28 and 65; ELZ-491 lines '
                  '57-59). The amendment should also name the host Need and its anchor. Also checked: the '
                  'README now states the bytes of a stage whose record append never lands and that ELZ-491 '
                  'closes it (README.md:254-257), which addresses my former NOTE. Under the corrected Need, '
                  "I found no other interleaving: cleanup deletes and the head recheck run after each pass's "
                  'reading, and stages after the final head check are new writes, as stated. '
                  '`manifest_sha256` (aed77e9e…) equals piece.json and `note` equals `contract`. The range '
                  "has no merge, and no path outside the task's list changed.\n"
                  'Tests: on a detached scratch worktree of 6d8d0849, with Elixir 1.20.5/OTP 29, a '
                  'disposable PostgreSQL 19 and the pinned MinIO (loopback): `mix test '
                  'pieces/state/artifact/test`: exit 0 (70 passed). Negative control with a second clock '
                  'reading at `result`: exit 2 (68/70; E14 and PE14 fail), reverted. Reviewer probes `mix '
                  'test pieces/state/artifact/test/elzoo/zz_probe2_test.exs`: exit 2 (probe A passes with '
                  "`complete: false`; probe B fails with `complete: true` and v1's key `:found`), file "
                  'removed.\n'
                  'Verdict: blockers open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1193#issuecomment-7349926364'},
         {'body': 'Reviewer: independent reviewer; Claude Opus 5.5 (claude-opus-5-5), same model, different '
                  'session (no other model family available: the Codex account on this host is not signed '
                  'in)\n'
                  'Reviewed: second pass '
                  '6d8d0849ffbf3be9cbd6f433036e8dc919f71529..856759a6dc82f167249d1c0901ece8972262e01e\n'
                  'Findings: Both BLOCKERs are corrected. (1) Each pass deletes again the objects of every '
                  'version that an earlier pass moved (artifact.ex:845), after its single reading (834), and '
                  'again cleans up the versions deleted before the call. So every delete that the result '
                  'relies on follows the final reading. E16/PE16 is probe B in its correct form, with the '
                  'late PUT between the passes, and both fail without the re-delete. (My own first version '
                  'of probe B put the key after the call, logically past the TTL point; that is outside the '
                  'Need, so it is not a counterexample.) (2) README.md:259-275 and the piece.json `limits` '
                  "anchor the Need at `created_at_unix_ms` on the Piece's clock. They count the stage's "
                  "load, hashing and request deadline, and call the store or proxy apply time the host's "
                  'estimate. A host can satisfy that wording. | NOTE README.md:254-257 and 272-275: one case '
                  'is still stated inexactly, and it answers the question whether `complete: true` can come '
                  'back while a recorded key can still arrive under the Need. It can, but only through the '
                  'ELZ-491 window, which this code cannot close. Two concurrent stages of the same version '
                  'with equal bytes compute the same key (artifact.ex:219, the key holds the version and the '
                  "SHA-256). The loser's record append fails, but its PUT (unknown or slow) can still be "
                  "installed. The winner's version counts as settled at once: its upload was acknowledged or "
                  "it was committed. So delete_all/3 can return `complete: true` before the loser's "
                  "created_at + staging_ttl_ms, and the loser's PUT then puts back bytes under a key that a "
                  'record names. README line 256 says such a stage "leaves bytes that no record names", and '
                  'line 272 implies that with the Need held no PUT installs afterwards. Both should name '
                  'this case: equal-bytes stages of the same version, for example a client retrying put/5 '
                  'concurrently with the same input. ELZ-491 task text already describes this case. A '
                  'one-line README and piece.json change fixes it, and it does not block once stated. | '
                  'NOTE: E17 does not generate three passes, a version committed between passes, a retry of '
                  'a failed object delete, or a repeat call. My probe C covers the first two: three passes, '
                  "v2 staged and committed after pass 1's append, v3 staged after pass 2's, and v1's late "
                  "PUT during pass 3's erase. With the TTL point at pass 3's reading it gives `complete: "
                  'true` and every recorded key absent; with no crossing it gives `complete: false, '
                  'unsettled: [1]`. (A third variant failed only because my expectation was wrong: jump 5 '
                  "also puts pass 3's reading past the TTL point, so complete true is right.) A retried "
                  'failed delete and a repeat call follow from the same invariant: each call and each final '
                  'pass deletes again after its own reading, and a non-`:deleted`/`:absent` outcome keeps '
                  'complete false. Adding probe C to E17 would be cheap. The binding never retries a PUT '
                  '(object-store `request.ex:44`, `retry: false`), so an acknowledged upload has no second '
                  'attempt that could land later. `manifest_sha256` (5af80eae…) equals piece.json and `note` '
                  "equals `contract`. The range has no merge, and no path outside the task's list changed "
                  '(AGENTS.md section 3; section 6 line 372).\n'
                  'Tests: on a detached scratch worktree of 856759a6, with Elixir 1.20.5/OTP 29, a '
                  'disposable PostgreSQL 19 and the pinned MinIO (loopback): `mix test '
                  'pieces/state/artifact/test`: exit 0 (74 passed). Negative control with the re-delete of '
                  'earlier-moved versions dropped (`again = acc.object`): exit 2 (70/74; E16, E17, PE16 and '
                  'PE17 fail), reverted. Reviewer probes `mix test '
                  'pieces/state/artifact/test/elzoo/zz_probe3_test.exs`: exit 2. Probe A passes (`unsettled: '
                  '[1], complete: false`). Probe C passes at jump 6 and 7 as expected. Two failures are '
                  "probe errors explained above (probe B's PUT after the call; probe C jump 5's wrong "
                  'expectation). File removed.\n'
                  'Verdict: no blocker open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1193#issuecomment-7350706948'},
         {'body': 'Reviewer: independent reviewer; Claude Opus 5.5 (claude-opus-5-5), same model, different '
                  'session (no other model family available: the Codex account on this host is not signed '
                  'in)\n'
                  'Reviewed: second pass '
                  '856759a6dc82f167249d1c0901ece8972262e01e..76741f2418c48a5eba91b848b469db6e7984901a\n'
                  'Findings: none. No library or Cure code changed in the range (`git diff` of `lib/` and '
                  '`cure/` is empty). Both NOTEs are addressed. (1) README.md:257-261 and 279-280, and the '
                  'piece.json limit, now name the window of two concurrent equal-bytes stages of one version '
                  "that share a key. They say the loser's PUT can put bytes back under a recorded key after "
                  '`complete: true` even when the Need holds, and that ELZ-491 closes it. (2) Probe C is in '
                  'E17/PE17 (artifact_test_helper.exs:1177-1234) and matches what I ran: three passes, v2 '
                  "written and committed after pass 1's deletion append (here through `put/5` instead of "
                  "stage plus commit, which has the same effect), v3 staged after pass 2's, v1's late PUT "
                  "during pass 3's erase, and readings at 2, 4 and 6. Jump 6 expects `complete: true` with "
                  'every recorded key absent; jump 7 expects `complete: false, unsettled: [1]`. '
                  "`manifest_sha256` (equal to piece.json's SHA-256) matches and `note` equals `contract`. "
                  "The range has no merge, and no path outside the task's list changed (AGENTS.md section 3; "
                  'section 6 line 372).\n'
                  'Tests: on a detached scratch worktree of 76741f24, with Elixir 1.20.5/OTP 29, a '
                  'disposable PostgreSQL 19 and the pinned MinIO (loopback): `mix test '
                  'pieces/state/artifact/test`: exit 0 (74 passed). Negative control with the re-delete of '
                  'earlier-moved versions dropped: exit 2 (70/74; E16, E17, PE16 and PE17 fail), reverted. '
                  'Negative control that isolates probe C, re-deleting only the latest earlier-moved version '
                  '(`Enum.take(acc.moved, -1)`), which leaves every two-pass case intact: exit 2 (72/74; '
                  'only E17 and PE17 fail, through probe C), reverted.\n'
                  'Verdict: no blocker open\n',
          'user': {'login': 'sabrang-mdp'},
          'author_association': 'MEMBER',
          'html_url': 'https://github.com/balungpisah/elzoo/pull/1193#issuecomment-7351697857'}])}


class HistoricalReviewRecords(unittest.TestCase):
    def test_merged_campaign_records_and_changed_verdict(self):
        q = queue.Queue()
        main = subprocess.check_output(["git", "rev-parse", "origin/main"], cwd=ROOT, text=True).strip()
        for number, (head, records) in REAL_REVIEW_RECORDS.items():
            with self.subTest(pr=number):
                accepted, reason = queue.judge_reviews(records, head, lambda *_: False,
                    lambda sha: q.main_merge_parent(sha, main), ordinary=True)
                self.assertTrue(accepted, reason)
                changed = copy.deepcopy(records)
                changed[-1]["body"] = changed[-1]["body"].replace("Verdict: no blocker open", "Verdict: blockers open")
                accepted, reason = queue.judge_reviews(changed, head, lambda *_: False,
                    lambda sha: q.main_merge_parent(sha, main), ordinary=True)
                self.assertFalse(accepted)
                self.assertIn("blockers open", reason)


class TaskAmendment(unittest.TestCase):
    """ELZ-544: the queue's amendment check (its own copy, over a real scratch repository behind the fake's Git), the
    pull request's own requirements of an amendment, the start-up live check and the issue body update after the
    merge."""

    def setUp(self):
        if getattr(self, "temp", None) is not None:
            self.temp.cleanup()
        self.temp = __import__("tempfile").TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.git("init", "-q", "-b", "main")
        for key, value in (("user.email", "t@example.invalid"), ("user.name", "t"), ("commit.gpgsign", "false")):
            self.git("config", key, value)
        self.rows = [self.row("ELZ-100", OWN, OWN_TEXT, 900), self.row("ELZ-101", OTHER, OTHER_TEXT, 901)]
        self.write(OWN, OWN_TEXT)
        self.write(OTHER, OTHER_TEXT)
        self.write("lib/code.ex", "old\n")
        self.write_plan(self.rows)
        self.base = self.commit("base")
        self.fake = Fake()
        self.fake.pr["headRefName"] = "task/ELZ-100"
        self.fake.pr["body"] = "ELZ-100: close the gap\nAmended: section The change, reason: a finding of the review\n"
        self.fake.real_repo = self.root
        self.fake.auto_review = False
        self.fake.merge_oid = HEAD_MERGE
        self.q = self.fake.make_queue()

    def tearDown(self):
        self.temp.cleanup()
        self.temp = None

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True, text=True).stdout.strip()

    def write(self, path, text):
        (self.root / path).parent.mkdir(parents=True, exist_ok=True)
        (self.root / path).write_text(text)

    @staticmethod
    def row(job, path, text, issue):
        return {"id": job, "title": text.split("\n", 1)[0][2:], "kind": "published", "dependencies": [],
                "paths": [path], "issue": issue, "issue_body_sha256": digest(text)}

    def write_plan(self, rows):
        self.write(queue.PLAN, json.dumps({"jobs": rows}, indent=2) + "\n")

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def head(self, text=None, other=None, code=True):
        """Commit the head of the pull request: its own task text (with the row hash), another task's text, code."""
        rows = [dict(r) for r in self.rows]
        if text is not None:
            self.write(OWN, text)
            rows[0]["issue_body_sha256"] = digest(text)
        if other is not None:
            self.write(OTHER, other)
        if code:
            self.write("lib/code.ex", "new\n")
        self.write_plan(rows)
        head = self.commit("head")
        self.fake.sha_map = {M: self.base, A: head, B: head, HEAD_MERGE: head}
        return head

    def review(self, sha=A, suffix=" (code and amended task text)", association="MEMBER", newline="\n"):
        body = newline.join(["Reviewer: role; model", f"Reviewed: {sha}{suffix}", "Findings: none",
                             "Tests: the reviewer ran the suite: exit 0", "Verdict: no blocker open", ""])
        self.fake.pr_comments.append({"user": {"login": "reviewer"}, "author_association": association, "body": body,
                                      "html_url": f"https://github.com/{queue.REPO}/pull/79#issuecomment-{len(self.fake.pr_comments) + 1}"})

    def refuses(self, pattern):
        with self.assertRaisesRegex(queue.QueueError, pattern):
            self.q.process(79)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))
        self.assertEqual([], self.fake.patches)

    def patch_calls(self):
        return [c for c in self.fake.calls if c[:4] == ["gh", "api", "-X", "PATCH"]]

    def reads_of_issue(self, number):
        return [c for c in self.fake.calls if c[:2] == ["gh", "api"] and c[-1] == f"repos/{queue.REPO}/issues/{number}"]

    # Acceptance 4: one PATCH after the merge, with the merged file's text, and one read-back.

    def test_an_amending_pull_request_merges_then_sets_the_issue_body_once(self):
        text = OWN_TEXT.replace("Close the gap.", "Close the gap in the right file.")
        self.head(text)
        self.review()
        self.q.process(79)
        merge = next(i for i, c in enumerate(self.fake.calls) if c[:3] == ["gh", "pr", "merge"])
        patches = [i for i, c in enumerate(self.fake.calls) if c[:4] == ["gh", "api", "-X", "PATCH"]]
        self.assertEqual(1, len(patches))
        self.assertLess(merge, patches[0])
        self.assertEqual([(900, text)], self.fake.patches)
        self.assertEqual(["gh", "api", "-X", "PATCH", f"repos/{queue.REPO}/issues/900", "--input"],
                         self.fake.calls[patches[0]][:6])
        self.assertEqual(1, len(self.reads_of_issue(900)))
        self.assertIn(f"ELZOO ISSUE BODY UPDATED #900 sha256={digest(text)}", self.fake.messages)
        self.assertIn("ELZOO TASK AMENDMENT: " + OWN, self.fake.messages)

    def test_a_read_back_with_another_hash_stops_the_run_before_the_next_pull_request(self):
        self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.review()
        self.fake.readback_body = "the old text"
        with self.assertRaisesRegex(queue.StopRun, "Issue #900 body not updated"):
            self.q.process(79)
        self.assertTrue(self.fake.merged)
        line = next(m for m in self.fake.messages if m.startswith("ELZOO ISSUE BODY NOT UPDATED #900"))
        self.assertIn(f"gh issue edit 900 -R {queue.REPO} --body-file <(git show {HEAD_MERGE}:{OWN})", line)
        processed = []

        class Recorder:
            def process(inner, number):
                processed.append(number)
                if number == 79:
                    raise queue.StopRun("Issue #900 body not updated")

        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(1, queue.main(["79", "80", "--continue-on-failure"], queue=Recorder()))
        self.assertEqual([79], processed)

    def test_a_failed_patch_stops_the_run_too(self):
        self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.review()
        self.fake.patch_error = True
        with self.assertRaisesRegex(queue.StopRun, "body not updated"):
            self.q.process(79)
        self.assertTrue(any(m.startswith("ELZOO ISSUE BODY NOT UPDATED #900") for m in self.fake.messages))

    def test_no_patch_without_an_amendment_or_before_the_merge_is_confirmed(self):
        self.head()
        self.review()
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual([], self.patch_calls())
        self.assertIn("ELZOO TASK AMENDMENT: none", self.fake.messages)
        self.setUp()
        self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.review()
        self.fake.unconfirmed_merge = True
        with self.assertRaisesRegex(queue.QueueError, "Merge not confirmed"):
            self.q.process(79)
        self.assertEqual([], self.patch_calls())

    def test_an_amending_pull_request_without_an_amended_line_is_refused_before_its_merge(self):
        for body in ("ELZ-100: close the gap\nContract: unchanged\n", "ELZ-100\nAmended: none\n", "ELZ-100\nAmended:\n"):
            with self.subTest(body=body):
                self.setUp()
                self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.review()
                self.fake.pr["body"] = body
                self.refuses("amended task text without an Amended: line")

    def test_a_queue_started_while_a_merged_row_is_stale_refuses_to_start_and_names_it(self):
        self.head()
        self.review()
        self.fake.live_code = 1
        plan = self.root / "plan-of-the-queue.json"
        plan.write_text(json.dumps({"jobs": self.rows}))
        self.q.plan_path = plan
        self.fake.issue_pages = [[{"number": 900, "body": "an old body"}, {"number": 901, "body": OTHER_TEXT},
                                  {"number": 902, "pull_request": {}, "body": ""}]]
        self.refuses(r"Queue not started: .*ELZ-100 \(#900\)")
        self.assertNotIn("ELZ-101", str(self.fake.messages))
        self.assertFalse(self.fake.commands(["gh", "pr", "view"]))

    def test_the_start_up_check_runs_once_before_any_pull_request(self):
        self.head()
        self.review()
        self.q.process(79)
        live = [i for i, c in enumerate(self.fake.calls) if c[:2] == ["python3", str(queue.ROADMAP)]]
        self.assertEqual(1, len(live))
        self.assertEqual(["python3", str(queue.ROADMAP), "--live"], self.fake.calls[live[0]])
        self.assertLess(live[0], min(i for i, c in enumerate(self.fake.calls) if c[:3] == ["gh", "pr", "view"]))

    # The review record.

    def test_an_amending_pull_request_without_a_review_record_is_refused(self):
        for comment in (None, (A, ""), (A, " (code only)"), (A[:12], " (code and amended task text)"),
                        ("0" * 40, " (code and amended task text)")):
            with self.subTest(comment=comment):
                self.setUp()
                self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
                if comment:
                    self.review(*comment)
                self.refuses("amended task text without a review of it")

    # Pre-review pass 3, rule A (coordinator's decision): the review judgement as a pure function, over hand-made
    # record sets. `changed` says which ranges change the task file; `made_from` which head the queue's update made.

    MARK = " (code and amended task text)"
    H0, H1, H2, H3 = "0" * 40, "1" * 40, "2" * 40, "3" * 40

    @staticmethod
    def comment(reviewed, verdict="no blocker open", reviewer="R1; model", login="one", association="MEMBER",
                lines=None, number=1):
        body = lines if lines is not None else "\n".join([f"Reviewer: {reviewer}", f"Reviewed: {reviewed}",
                                                          "Findings: none", "Tests: exit 0", f"Verdict: {verdict}"])
        return {"user": {"login": login}, "author_association": association, "body": body,
                "html_url": f"https://github.com/{queue.REPO}/pull/79#issuecomment-{number}"}

    def judge(self, comments, head=None, changes=(), made=None):
        head = head or self.H2
        changed = lambda start, end: (start, end) in set(changes)
        made_from = lambda sha: (made or {}).get(sha)
        return queue.judge_reviews(comments, head, changed, made_from)

    def test_the_review_judgement_table(self):
        H0, H1, H2, M = self.H0, self.H1, self.H2, self.MARK
        c = self.comment
        cases = [
            # (label, comments, changes, made, accepted, reason pattern)
            ("the normal two-pass flow: blockers open, then a pass over a range without a text change",
             [c(H1 + M, "blockers open"), c(f"second pass {H1}..{H2}", number=2)], [(None, H1)], None, True, "R1"),
            ("a third pass continues the chain",
             [c(H0 + M, "blockers open"), c(f"second pass {H0}..{H1}", "blockers open", number=2),
              c(f"third pass {H1}..{H2}", number=3)], [(None, H0)], None, True, "R1"),
            ("an unmarked pass over a range that changes the text again",
             [c(H1 + M), c(f"second pass {H1}..{H2}", number=2)], [(None, H1), (H1, H2)], None, False,
             "an unmarked pass changes the task file"),
            ("a marked pass over a range that changes the text again",
             [c(H1 + M), c(f"second pass {H1}..{H2}{M}", number=2)], [(None, H1), (H1, H2)], None, True, "R1"),
            ("an unmarked full record over a range that changes the text",
             [c(H2)], [(None, H2)], None, False, "no reviewer's unbroken chain"),
            ("an unmarked full record over a range without a text change",
             [c(H2)], [], None, True, "R1"),
            ("one reviewer's open blocker on an older head is not outvoted",
             [c(H1 + M, "blockers open"), c(H2 + M, reviewer="R2; other", login="two", number=2)], [(None, H1), (None, H2)],
             None, False, "one \\(R1; model\\) reads blockers open"),
            ("a clean record on an older head neither helps nor blocks",
             [c(H1 + M), c(H2 + M, reviewer="R2; other", login="two", number=2)], [(None, H1), (None, H2)], None, True,
             "two \\(R2; other\\)"),
            ("only a clean record on an older head",
             [c(H1 + M)], [(None, H1)], None, False, "no reviewer's unbroken chain"),
            ("the same Reviewer line from two logins, one with blockers open",
             [c(H2 + M, "blockers open", login="one"), c(H2 + M, login="two", number=2)], [(None, H2)], None, False,
             "one \\(R1; model\\) reads blockers open"),
            ("a gap in the chain",
             [c(H0 + M), c(f"second pass {H1}..{H2}", number=2)], [(None, H0)], None, False,
             "no reviewer's unbroken chain"),
            ("a reordered chain: the pass before the full record",
             [c(f"second pass {H1}..{H2}"), c(H1 + M, number=2)], [(None, H1)], None, False,
             "no reviewer's unbroken chain"),
            ("a later full record starts a new chain and drops the earlier blocker",
             [c(H1 + M, "blockers open"), c(H2 + M, number=2)], [(None, H1), (None, H2)], None, True, "R1"),
            ("a head that the queue's own update made from the reviewed head",
             [c(H1 + M)], [(None, H1)], {H2: H1}, True, "R1"),
            ("no record at all", [], [], None, False, "no reviewer's unbroken chain"),
            ("comments that are not records are ignored",
             [c(H2 + M), {"user": {"login": "one"}, "author_association": "MEMBER", "body": "A remark on the change."},
              c("nonsense", "blockers open", association="NONE", number=3)], [(None, H2)], None, True, "R1"),
            ("pass 4, note 1: a record that starts with a heading and parses completely counts",
             [c(None, lines="\n".join(["## Review", "", "Reviewer: R1; model", f"Reviewed: {H2}{M}", "Findings: none",
                                        "Tests: exit 0", "Verdict: no blocker open"]))], [(None, H2)], None, True, "R1"),
            ("pass 4, blocker: an unmarked pass that changes the text, in a broken chain of another identity",
             [c(H2 + M), c(f"second pass {H0}..{H2}", reviewer="R2; other", login="two", number=2)],
             [(None, H2), (H0, H2)], None, False, "an unmarked pass changes the task file"),
            ("pass 4, note 2: after the queue's merge Q of H1, a pass from H1 continues the chain",
             [c(H1 + M, "blockers open"), c(f"second pass {H1}..{H2}", number=2)], [(None, H1)], {H2: self.H3},
             True, "R1"),
            ("pass 4, note 2: a pass that starts at the queue's merge instead breaks the chain",
             [c(H1 + M, "blockers open"), c(f"second pass {self.H3}..{H2}", number=2)], [(None, H1)], {self.H3: H1},
             False, "newest record .* reads blockers open|no reviewer's unbroken chain"),
        ]
        for label, comments, changes, made, accepted, reason in cases:
            with self.subTest(label=label):
                verdict, why = self.judge(comments, changes=changes, made=made)
                self.assertEqual(accepted, verdict, why)
                self.assertRegex(why, reason)

    def test_a_record_that_does_not_parse_refuses_and_is_named(self):
        H2, M = self.H2, self.MARK
        five = ["Reviewer: R1; model", f"Reviewed: {H2}{M}", "Findings: none", "Tests: exit 0", "Verdict: no blocker open"]
        bodies = {
            "a short SHA in a pass": [five[0], f"Reviewed: second pass {H2[:12]}..{H2}"] + five[2:],
            "a range that is not a pass": [five[0], f"Reviewed: diff {self.H1}..{H2}"] + five[2:],
            "a trailing dot": [five[0], f"Reviewed: {H2}."] + five[2:],
            "another verdict": five[:4] + ["Verdict: blockers open (two)"],
            "no verdict": five[:4],
            "no Findings line": five[:2] + five[3:],
            "no Tests line": five[:3] + five[4:],
            "an empty Reviewer line": ["Reviewer:"] + five[1:],
            "two Reviewed lines": five[:2] + [five[1]] + five[2:],
            "two verdicts": five + ["Verdict: blockers open"],
            "pass 4, note 1: a blocker that does not begin with its Reviewer line":
                ["## Review", ""] + five[:4] + ["Verdict: blockers open (see above)"],
            "pass 4, note 1: a Verdict line alone": ["A remark.", "Verdict: blockers open"],
            "pass 4, note 1: a Reviewed line alone": [f"Reviewed: {H2}{M}"],
        }
        for label, lines in bodies.items():
            with self.subTest(label=label):
                good = self.comment(H2 + M, number=1)
                bad = self.comment(None, lines="\n".join(lines), number=77)
                with self.assertRaisesRegex(queue.QueueError, r"a review record does not parse: .*#issuecomment-77"):
                    self.judge([good, bad], changes=[(None, H2)])

    # Rule A end to end, on real commits.

    def two_commits(self, second_text=None):
        """H1: the amendment; H2 (the head A): a code fix, or a second rewrite of the task file."""
        text = OWN_TEXT.replace("Close the gap.", "Close it.")
        first = self.head(text)
        self.write("lib/code.ex", "fixed\n")
        rows = [dict(r) for r in self.rows]
        rows[0]["issue_body_sha256"] = digest(second_text or text)
        if second_text:
            self.write(OWN, second_text)
        self.write_plan(rows)
        second = self.commit("the fix")
        self.fake.sha_map = {M: self.base, "1" * 40: first, A: second, B: second, HEAD_MERGE: second}
        return "1" * 40

    def review_pass(self, start, end, suffix="", verdict="no blocker open"):
        body = "\n".join(["Reviewer: role; model", f"Reviewed: second pass {start}..{end}{suffix}", "Findings: none",
                          "Tests: exit 0", f"Verdict: {verdict}"])
        self.fake.pr_comments.append({"user": {"login": "reviewer"}, "author_association": "MEMBER", "body": body,
                                      "html_url": f"https://github.com/{queue.REPO}/pull/79#issuecomment-9"})

    def test_the_normal_two_pass_flow_merges(self):
        first = self.two_commits()
        self.review(first)
        self.fake.pr_comments[-1]["body"] = self.fake.pr_comments[-1]["body"].replace("no blocker open", "blockers open")
        self.review_pass(first, A)
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_an_unmarked_pass_over_a_second_rewrite_is_refused(self):
        rewrite = OWN_TEXT.replace("Close the gap.", "A second rewrite that no pass marked.")
        first = self.two_commits(second_text=rewrite)
        self.review(first)
        self.review_pass(first, A)
        self.refuses("an unmarked pass changes the task file")
        self.setUp()
        first = self.two_commits(second_text=rewrite)
        self.review(first)
        self.review_pass(first, A, suffix=" (code and amended task text)")
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual([(900, rewrite)], self.fake.patches)

    def test_unamended_without_record_refused(self):
        self.head()
        self.refuses("no review record covers the head")

    def test_unamended_only_blockers_refused(self):
        self.head()
        self.review()
        self.fake.pr_comments[-1]["body"] = self.fake.pr_comments[-1]["body"].replace("no blocker open", "blockers open")
        self.refuses("no review record covers the head: .*blockers open")

    def test_unamended_malformed_record_named(self):
        self.head()
        self.review()
        self.fake.pr_comments[-1]["body"] = "Reviewer: incomplete"
        self.refuses("no review record covers the head: .*does not parse: .*issuecomment-1")

    def ordinary_two_commits(self):
        first = self.head()
        self.write("lib/code.ex", "another change\n")
        second = self.commit("another commit")
        self.fake.sha_map = {M: self.base, "1" * 40: first, A: second, B: second, HEAD_MERGE: second}
        return "1" * 40

    def test_unamended_gap_refused(self):
        first = self.ordinary_two_commits()
        self.review(first)
        self.review_pass("3" * 40, A)
        self.refuses("no review record covers the head: .*unbroken chain")

    def test_unamended_unreviewed_commit_refused(self):
        first = self.ordinary_two_commits()
        self.review(first)
        self.refuses("no review record covers the head: .*unbroken chain")

    def ordinary_merge(self, paths=(), other_first=False, off_main=False):
        # Real scratch merge, with optional changes made in the merge commit itself.
        for path in paths:
            self.write(path, "base\n")
        if paths:
            self.base = self.commit("base paths")
        head = self.head()
        self.git("checkout", "-q", "-b", "moved", self.base)
        for path in paths:
            self.write(path, "main\n")
        self.write("README.md", "moved\n")
        moved = self.commit("main moved")
        self.git("checkout", "-q", "-b", "feature", head)
        if other_first:
            self.write("extra", "unreviewed\n")
            self.commit("unreviewed")
        for path in paths:
            self.write(path, "feature resolution\n")
        if paths:
            # Amend the unpublished scratch head to arrange real conflicts.
            self.git("add", "-A")
            self.git("commit", "-q", "--amend", "--no-edit")
            head = self.git("rev-parse", "HEAD")
        result = subprocess.run(["git", "merge", "--no-ff", "--no-commit", moved], cwd=self.root,
                                capture_output=True)
        self.assertEqual(bool(paths), result.returncode != 0)
        for path in paths:
            self.write(path, "resolved\n")
        made = self.commit("merge main")
        self.fake.sha_map = {A: head, B: made, M: self.base if off_main else moved, HEAD_MERGE: made}
        self.fake.pr["headRefOid"] = B
        return head, made

    def assert_ordinary_merge(self, paths=(), other_first=False, off_main=False, accepted=True):
        self.ordinary_merge(paths, other_first, off_main)
        self.review(A, suffix="")
        if accepted:
            self.q.process(79)
            self.assertTrue(self.fake.merged)
        else:
            self.refuses("no review record covers the head: .*unbroken chain")

    def test_unamended_clean_merge_accepted(self):
        self.assert_ordinary_merge()

    def test_unamended_generated_resolution_accepted(self):
        self.assert_ordinary_merge(("LEDGER.md", "docs/plans/views.md"))

    def test_unamended_code_resolution_refused(self):
        self.assert_ordinary_merge(("lib/other.ex",), accepted=False)

    def test_unamended_generated_and_code_resolution_refused(self):
        self.assert_ordinary_merge(("LEDGER.md", "lib/other.ex"), accepted=False)

    def test_unamended_rename_from_code_to_generated_file_refused(self):
        self.ordinary_merge()
        self.git("config", "diff.renames", "true")
        self.git("mv", "lib/code.ex", "LEDGER.md")
        self.git("commit", "-q", "--amend", "--no-edit")
        made = self.git("rev-parse", "HEAD")
        self.fake.sha_map.update({B: made, HEAD_MERGE: made})
        args = ("show", "--remerge-diff", "--no-ext-diff", "--format=", "--name-only", "-z")
        # Git's rename-detecting name-only form hides the source; the all-path form must not.
        self.assertEqual("LEDGER.md\0", self.git(*args, made))
        self.assertEqual({"LEDGER.md", "lib/code.ex"},
                         set(self.git(*args, "--no-renames", made).rstrip("\0").split("\0")))
        self.review(A, suffix="")
        self.refuses("no review record covers the head: .*unbroken chain")

    def test_unamended_first_parent_not_reviewed_refused(self):
        self.assert_ordinary_merge(other_first=True, accepted=False)

    def test_unamended_second_parent_off_main_refused(self):
        self.assert_ordinary_merge(off_main=True, accepted=False)

    def test_unamended_chain_pass_starts_at_reviewed_or_merge(self):
        for start in (A, B):
            with self.subTest(start=start):
                self.setUp()
                self.ordinary_merge()
                self.review(A, suffix="")
                self.review_pass(start, B)
                self.q.process(79)
                self.assertTrue(self.fake.merged)

    def test_unamended_chain_pass_starting_at_conflict_refused(self):
        self.ordinary_merge(("lib/other.ex",))
        self.review(A, suffix="")
        self.review_pass(B, B)
        self.refuses("no review record covers the head: .*unbroken chain")

    def test_review_rechecked_after_evidence(self):
        self.head()
        self.review()
        prior = self.q.await_required_checks

        def changed(pr):
            prior(pr)
            self.review_pass(A, A, verdict="blockers open")

        self.q.await_required_checks = changed
        self.refuses("no review record covers the head: .*blockers open")

    def test_automated_success_on_head(self):
        self.head()
        self.review()
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual([A], self.fake.status_reads)

    def test_automated_other_setter_refused(self):
        self.head()
        self.review()
        self.fake.status_pages[A] = [[self.fake.status(login="other")]]
        self.refuses("the automated reviewer's pass on the head is not finished")

    def test_automated_pending_deadline_refused(self):
        self.head()
        self.review()
        self.fake.status_pages[A] = [[self.fake.status("pending")]]
        self.refuses("the automated reviewer's pass on the head is not finished")
        self.assertGreaterEqual(self.fake.now, self.q.deadline)

    def test_automated_pending_replacement_only_at_deadline(self):
        self.head()
        self.review()
        self.fake.status_pages[A] = [[self.fake.status("pending")]]
        self.replacement()
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertGreaterEqual(self.fake.now, self.q.deadline)

    def test_automated_pending_clock_crosses_deadline_at_pause(self):
        self.head()
        self.fake.status_pages[A] = [[self.fake.status("pending")]]
        self.q.deadline = 30
        self.replacement()
        # The first clock read is before the deadline; the next read is on it.
        readings = iter([29, 30])
        self.q.clock = lambda: next(readings, 30)
        self.assertTrue(self.q.automated_review(self.fake.pr))
        self.assertEqual([A, A], self.fake.status_reads)

    def test_automated_pending_waits_for_success(self):
        self.head()
        self.review()
        self.fake.status_pages[A] = [[self.fake.status("pending"), self.fake.status()]]

        def sleep(seconds):
            self.fake.sleep(seconds)
            self.fake.status_pages[A] = [[self.fake.status()]]

        self.q.sleep = sleep
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertGreaterEqual(len(self.fake.status_reads), 2)

    def replacement(self, head=A, login="queue-user"):
        self.fake.pr_comments.append({"body": f"Automated review replaced: {head}", "user": {"login": login}})

    def test_automated_failure_error_absent_need_replacement(self):
        for state in ("failure", "error", None):
            with self.subTest(state=state):
                self.setUp()
                self.head()
                self.review()
                self.fake.status_pages[A] = [[self.fake.status(state)]] if state else [[]]
                self.refuses("the automated reviewer's pass on the head is not finished")
                self.replacement()
                self.q.process(79)
                self.assertTrue(self.fake.merged)

    def test_automated_replacement_wrong_login_refused(self):
        self.head()
        self.review()
        self.fake.status_pages[A] = [[]]
        self.replacement(login="other")
        self.refuses("the automated reviewer's pass on the head is not finished")

    def test_automated_replacement_wrong_head_refused(self):
        self.head()
        self.review()
        self.fake.status_pages[A] = [[]]
        self.replacement(head=B)
        self.refuses("the automated reviewer's pass on the head is not finished")

    def test_automated_newer_other_setter_ignored_even_on_later_page(self):
        self.head()
        self.review()
        self.fake.status_pages[A] = [[self.fake.status("failure", login="other")], [self.fake.status()]]
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_automated_async_update_cannot_inherit_success(self):
        head, moved, made = self.merges(None)
        self.use_merge(head, moved, made["clean"])
        self.review(A)
        self.fake.stale = True
        self.fake.status_pages[B] = [[]]
        self.refuses("the automated reviewer's pass on the head is not finished")
        self.assertEqual({}, self.q.updates)
        self.assertEqual([UPDATE_CMD], self.fake.commands(UPDATE_PREFIX))

    def test_automated_worker_merge_needs_own_pass(self):
        self.ordinary_merge()
        self.review(A)
        self.fake.status_pages[B] = [[]]
        self.refuses("the automated reviewer's pass on the head is not finished")

    def test_later_unresolved_review_thread_refused(self):
        self.head()
        self.review()
        node = {"isResolved": False, "comments": {"nodes": [{"url": "https://example.invalid/thread"}]}}
        # A first-page-only response genuinely appears complete to the caller unless it checks pageInfo.
        self.fake.thread_pages = [self.fake.thread_page([], more=True), self.fake.thread_page([node])]
        self.refuses("an unresolved review thread: https://example.invalid/thread")

    def test_all_review_threads_resolved(self):
        self.head()
        self.review()
        node = {"isResolved": True, "comments": {"nodes": []}}
        self.fake.thread_pages = [self.fake.thread_page([node], more=True), self.fake.thread_page([node])]
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    # Pre-review (Carbon B8): queue-made heads, read from real merge commits.

    def merges(self, text):
        """Real commits: the head A (the amendment), main moved to M2, and merges B of M2 into A: clean, with a
        conflict resolution, and with another first parent; then HEAD_MERGE, the merge of B into M2."""
        head = self.head(text)
        self.git("checkout", "-q", "-b", "moved", self.base)
        self.write("README.md", "main moved\n")
        moved = self.commit("main moved")
        made = {}
        for label in ("clean", "resolved", "other"):
            start = head
            if label == "other":
                self.git("checkout", "-q", "-B", "other-start", head)
                self.write("lib/other.ex", "x\n")
                start = self.commit("another first parent")
            self.git("checkout", "-q", "-B", f"made-{label}", start)
            self.git("merge", "-q", "--no-ff", "--no-commit", moved)
            if label == "resolved":
                self.write("lib/code.ex", "resolved by hand\n")
                self.git("add", "-A")
            self.git("commit", "-q", "-m", f"merge main ({label})")
            made[label] = self.git("rev-parse", "HEAD")
        self.git("checkout", "-q", "moved")
        return head, moved, made

    def use_merge(self, head, moved, made):
        self.git("checkout", "-q", "-B", "merged", moved)
        self.git("merge", "-q", "--no-ff", "-m", "merge the pull request", made)
        merged = self.git("rev-parse", "HEAD")
        self.fake.sha_map = {M: moved, A: head, B: made, HEAD_MERGE: merged}

    def test_async_update_cannot_inherit_amended_text_review(self):
        text = OWN_TEXT.replace("Close the gap.", "Close it.")
        head, moved, made = self.merges(text)
        self.use_merge(head, moved, made["clean"])
        self.review(A)
        self.fake.stale = True
        self.refuses("amended task text without a review of it")
        self.assertEqual({}, self.q.updates)

    def test_async_update_with_fresh_marked_review_merges(self):
        text = OWN_TEXT.replace("Close the gap.", "Close it.")
        head, moved, made = self.merges(text)
        self.use_merge(head, moved, made["clean"])
        self.review(B)
        self.fake.stale = True
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual([(900, text)], self.fake.patches)
        self.assertEqual([UPDATE_CMD], self.fake.commands(UPDATE_PREFIX))
        self.assertEqual({}, self.q.updates)

    def test_a_queue_made_head_with_a_conflict_resolution_or_other_parents_is_refused(self):
        for label in ("resolved", "other"):
            with self.subTest(label=label):
                self.setUp()
                head, moved, made = self.merges(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.use_merge(head, moved, made[label])
                self.review(A)
                self.fake.stale = True
                self.refuses("Branch update result does not match its requested lineage")

    def test_a_merge_pushed_by_another_identity_is_refused_though_its_tree_equals_the_queues(self):
        # The head B is the queue's clean merge of main, with the reviewed head as first parent, but no update-branch
        # call of this run made it.
        head, moved, made = self.merges(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.use_merge(head, moved, made["clean"])
        self.fake.pr["headRefOid"] = B
        self.review(A)
        self.refuses("amended task text without a review of it")

    # Narrowing.

    def coordinator_comment(self, author="queue-user", issue=900, comment_id=4242):
        self.fake.issue_comments[comment_id] = {
            "id": comment_id, "user": {"login": author},
            "issue_url": f"https://api.github.com/repos/{queue.REPO}/issues/{issue}", "body": "Decision: narrow it."}
        self.fake.pr["body"] += (f"Amended: Acceptance 2, by the coordinator's decision "
                                 f"https://github.com/{queue.REPO}/issues/{issue}#issuecomment-{comment_id}\n")

    def test_a_removed_acceptance_line_needs_the_coordinators_cited_comment(self):
        narrowed = OWN_TEXT.replace("2. Negative control: break it, see the test fail.\n", "")
        self.head(narrowed)
        self.review()
        self.refuses("acceptance changed without the coordinator's comment")
        self.assertIn("ELZOO TASK AMENDMENT CHANGES ACCEPTANCE: 2. Negative control: break it, see the test fail.",
                      self.fake.messages)
        self.setUp()
        self.head(narrowed)
        self.review()
        self.coordinator_comment()
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_a_cited_comment_by_another_author_or_on_another_issue_is_refused(self):
        for author, issue in (("worker", 900), ("queue-user", 901)):
            with self.subTest(author=author, issue=issue):
                self.setUp()
                self.head(OWN_TEXT.replace("1. The first acceptance line.\n", ""))
                self.review()
                self.coordinator_comment(author=author, issue=issue)
                self.refuses("acceptance changed without the coordinator's comment")

    def test_only_added_acceptance_lines_need_no_comment(self):
        self.head(OWN_TEXT + "3. A new acceptance line.\n")
        self.review()
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertFalse(any("CHANGES ACCEPTANCE" in m for m in self.fake.messages))

    # Acceptance 2: the queue refuses another task's text before any merge call; the queue's own copy decides.

    def test_a_pull_request_that_amends_another_tasks_file_is_refused_before_any_merge_call(self):
        self.head(other=OTHER_TEXT.replace("Its line.", "Its weaker line."))
        self.review()
        self.refuses("Task amendment refused: another task's file modified: " + OTHER)
        self.assertIn("ELZOO TASK AMENDMENT REFUSED: another task's file modified: " + OTHER, self.fake.messages)
        # Before it starts or reuses evidence: no pull_request run is listed and no run is dispatched.
        self.assertEqual(0, self.fake.dispatches)
        self.assertFalse(any("event=pull_request" in c[-1] for c in self.fake.commands(["gh", "api"])))

    def test_a_dependency_line_change_is_refused(self):
        text = OWN_TEXT.replace("- Dependencies: none", "- Dependencies: ELZ-090")
        self.head(text)
        self.review()
        self.refuses("its own - Dependencies: line changed")

    def test_a_publication_branch_is_refused_by_the_queue_as_before(self):
        self.head(other=OTHER_TEXT.replace("Its line.", "Its weaker line."), code=False)
        self.fake.pr["headRefName"] = "coordinator/publish-1"
        self.refuses("PR must use exact task/ELZ-### branch")
        self.assertEqual(0, self.fake.comment_reads)
        self.assertEqual([], self.fake.status_reads)
        self.assertFalse(self.fake.commands(["gh", "api", "graphql"]))

    def test_a_missing_amendment_check_refuses_every_pull_request(self):
        self.head()
        self.review()
        saved = queue.AMENDMENT
        try:
            queue.AMENDMENT = None
            self.refuses("check-task-amendment.py is missing or broken")
        finally:
            queue.AMENDMENT = saved

    # ELZ-544 pre-review, blocker 3: the pull request body and the comments are read at one boundary: every line
    # terminator that Python's splitlines knows, Unicode compatibility forms, format characters and case.

    TERMINATORS = ("\r\n", "\r", "\x0b", "\x0c", "\x1c", "\x1d", "\x1e", "\x85", "\u2028", "\u2029")

    def test_an_empty_or_none_amended_line_is_refused_with_every_line_terminator(self):
        for newline in self.TERMINATORS:
            for value in ("", " ", "none", "None", " NONE ", "\u200bnone", "\uff4e\uff4f\uff4e\uff45", "none."):
                with self.subTest(newline=repr(newline), value=value):
                    self.setUp()
                    self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
                    self.review()
                    self.fake.pr["body"] = newline.join(["ELZ-100: x", "Amended:" + value, "Test: none", ""])
                    self.refuses("amended task text without an Amended: line")

    def test_an_amended_line_with_an_item_counts_with_every_line_terminator(self):
        for newline in self.TERMINATORS:
            with self.subTest(newline=repr(newline)):
                self.setUp()
                self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.review(newline=newline)
                self.fake.pr["body"] = newline.join(["ELZ-100: x", "Amended: The change, a finding", "Test: y"])
                self.q.process(79)
                self.assertTrue(self.fake.merged)

    # Blocker 4: once the merge call of an amending pull request was issued, every failure stops the run.

    def test_a_merge_that_is_not_confirmed_stops_the_run_with_the_repair(self):
        for failure in ("unconfirmed", "merge call", "view call"):
            with self.subTest(failure=failure):
                self.setUp()
                self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.review()
                original = self.fake.execute

                def execute(argv, allowed=(0,), failure=failure, original=original):
                    if failure == "merge call" and argv[:3] == ["gh", "pr", "merge"]:
                        original(argv, allowed)
                        raise queue.QueueError("gh pr merge exited 1: timed out after the server merged")
                    if failure == "view call" and argv[:3] == ["gh", "pr", "view"] and self.fake.merged:
                        raise queue.QueueError("gh pr view exited 1: HTTP 401")
                    return original(argv, allowed)

                self.fake.unconfirmed_merge = failure == "unconfirmed"
                self.q = queue.Queue(run=execute, sleep=self.fake.sleep, clock=lambda: self.fake.now, timeout=30,
                                     poll=15, emit=lambda text, **_: self.fake.messages.append(text), pr_run_wait=0,
                                     git=self.fake.git)
                with self.assertRaises(queue.StopRun):
                    self.q.process(79)
                # Sol review: the line carries the hash that the repaired body must have; second pass: with the
                # merge not confirmed on main, it prints no body edit at all.
                expected = "expected sha256=" + digest(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.assertTrue(any(m.startswith("ELZOO ISSUE BODY NOT UPDATED #900") and "edit no issue body" in m
                                    and expected in m for m in self.fake.messages), self.fake.messages)
                self.assertFalse(any("gh issue edit" in m for m in self.fake.messages), self.fake.messages)

    def test_an_unconfirmed_merge_stops_the_cli_also_with_continue_on_failure(self):
        self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.review()
        self.fake.unconfirmed_merge = True
        processed = []
        real = self.q

        class Two:
            def process(inner, number):
                processed.append(number)
                return real.process(79)

        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(1, queue.main(["79", "80", "--continue-on-failure"], queue=Two()))
        self.assertEqual([79], processed)

    # Sol review: a failed start-up check stops the CLI run, also with --continue-on-failure.

    def test_a_failed_start_up_check_stops_the_cli_also_with_continue_on_failure(self):
        self.head()
        self.review()
        self.fake.live_code = 1
        processed = []
        real = self.q
        fake = self.fake

        class Two:
            def process(inner, number):
                processed.append(number)
                try:
                    return real.process(79)
                finally:
                    fake.live_code = 0  # a later check would pass

        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(1, queue.main(["79", "80", "--continue-on-failure"], queue=Two()))
        self.assertEqual([79], processed)
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    def test_a_malformed_start_up_response_stops_the_cli_also_with_continue_on_failure(self):
        # Sol review, second pass: an incomplete first main-ref response, then a valid one.
        self.head()
        self.review()
        processed = []
        real = self.q
        original = real.api
        calls = {"main": 0}

        def api(path):
            if path == "git/ref/heads/main" and not calls["main"]:
                calls["main"] += 1
                return {"object": {}}
            return original(path)

        real.api = api

        class Two:
            def process(inner, number):
                processed.append(number)
                return real.process(number)

        with contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(1, queue.main(["79", "80", "--continue-on-failure"], queue=Two()))
        self.assertEqual([79], processed)
        self.assertIn("Queue not started", err.getvalue())
        self.assertFalse(self.fake.merged)
        self.assertFalse(self.fake.commands(["gh", "pr", "merge"]))

    # Sol review: the merge commit must be on main before the issue body is set.

    def test_a_merge_commit_that_is_not_on_main_stops_the_run_before_any_patch(self):
        for status in ("diverged", "behind"):
            with self.subTest(status=status):
                self.setUp()
                self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.review()
                self.fake.compare_status = status
                with self.assertRaises(queue.StopRun):
                    self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertEqual([], self.fake.patches)
                expected = "expected sha256=" + digest(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.assertTrue(any(m.startswith("ELZOO ISSUE BODY NOT UPDATED #900") and "is not on main" in m
                                    and expected in m for m in self.fake.messages), self.fake.messages)
                # second pass: an off-main merge never directs the operator to change the body
                self.assertFalse(any("gh issue edit" in m for m in self.fake.messages), self.fake.messages)
        # control: on main, the body is set once
        self.setUp()
        self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.review()
        self.q.process(79)
        self.assertEqual(1, len(self.fake.patches))

    def test_an_unconfirmed_merge_without_an_amendment_stays_an_ordinary_refusal(self):
        self.head()
        self.review()
        self.fake.unconfirmed_merge = True
        with self.assertRaisesRegex(queue.QueueError, "Merge not confirmed") as caught:
            self.q.process(79)
        self.assertNotIsInstance(caught.exception, queue.StopRun)

    # Blocker 1, in the queue: the expected hash is the merged row of the task's own ID.

    def test_the_expected_hash_is_read_from_the_own_rows_id(self):
        text = OWN_TEXT.replace("Close the gap.", "Close it.")
        self.head(text)
        self.review()
        self.q.process(79)
        self.assertIn(f"ELZOO ISSUE BODY UPDATED #900 sha256={digest(text)}", self.fake.messages)

    # Note 1: a review record counts only from an owner, member or collaborator of the repository.

    def test_a_review_record_from_an_outside_author_is_refused(self):
        for association in ("NONE", "CONTRIBUTOR", "FIRST_TIME_CONTRIBUTOR", None):
            with self.subTest(association=association):
                self.setUp()
                self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.review(association=association)
                self.refuses("amended task text without a review of it")

    # Note 4: the start-up check runs on a clean checkout of the current main.

    def test_the_queue_refuses_to_start_from_a_checkout_that_is_not_the_current_main(self):
        self.head()
        self.review()
        self.fake.checkout_head = "d" * 40
        self.refuses("Queue not started: this checkout is at d{7}, not the current main")
        self.setUp()
        self.head()
        self.review()
        self.fake.checkout_dirty = " M scripts/check-roadmap.py\n"
        self.refuses("Queue not started: this checkout has local changes")

    # Note 5: the body goes to the API as a JSON file, not as an argument.

    def test_the_body_is_sent_as_a_json_input_file(self):
        # Carbon B6: 65,536 characters of a three-byte character, about 196 KB, above the 128 KiB of one argument.
        text = OWN_TEXT.replace("Close the gap.", "Close it. ")
        text = text + "\u2014" * (65536 - len(text))
        self.assertEqual(65536, len(text))
        self.assertGreater(len(text.encode()), 131072)
        self.head(text)
        self.review()
        self.q.process(79)
        patch = self.patch_calls()[0]
        self.assertEqual(["gh", "api", "-X", "PATCH", f"repos/{queue.REPO}/issues/900", "--input"], patch[:6])
        self.assertTrue(all(len(arg) < 1000 for arg in patch))
        self.assertEqual([(900, text)], self.fake.patches)

    # Note 6: the cited comment must be on the task's issue, and the second check reads the fresh body.

    def test_a_cited_comment_whose_issue_url_is_another_issue_is_refused(self):
        self.head(OWN_TEXT.replace("1. The first acceptance line.\n", ""))
        self.review()
        self.coordinator_comment()
        self.fake.issue_comments[4242]["issue_url"] = f"https://api.github.com/repos/{queue.REPO}/issues/901"
        self.refuses("acceptance changed without the coordinator's comment")

    def test_the_check_right_before_the_merge_reads_the_fresh_body(self):
        self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.review()
        original = self.fake.execute
        views = []

        def execute(argv, allowed=(0,)):
            if argv[:3] == ["gh", "pr", "view"] and not self.fake.merged:
                views.append(argv)
                if len(views) >= 3:      # the reads after the evidence: the Amended: line was removed meanwhile
                    self.fake.pr["body"] = "ELZ-100: x\nTest: y\n"
            return original(argv, allowed)

        self.q = queue.Queue(run=execute, sleep=self.fake.sleep, clock=lambda: self.fake.now, timeout=30, poll=15,
                             emit=lambda text, **_: self.fake.messages.append(text), pr_run_wait=0, git=self.fake.git)
        self.refuses("amended task text without an Amended: line")

    # Note 13: one queue run at a time on one checkout.

    def test_a_second_queue_run_on_the_same_checkout_refuses_to_start(self):
        lock = self.root / "queue.lock"
        holder = open(lock, "a")
        __import__("fcntl").flock(holder, __import__("fcntl").LOCK_EX | __import__("fcntl").LOCK_NB)
        processed = []

        class Recorder:
            def process(inner, number):
                processed.append(number)

        try:
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(1, queue.main(["79"], queue=Recorder(), lock_path=lock))
            self.assertIn("another queue run holds", err.getvalue())
            self.assertEqual([], processed)
        finally:
            holder.close()
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(0, queue.main(["79"], queue=Recorder(), lock_path=lock))
        self.assertEqual([79], processed)

    # Note 14: the queue takes the same branch names as the check.

    def test_the_queue_and_the_check_take_the_same_branch_names(self):
        for branch in ("task/ELZ-001", "task/ELZ-100", "task/ELZ-1000", "task/ELZ-0100", "task/ELZ-10", "task/ELZ-100x"):
            with self.subTest(branch=branch):
                self.assertEqual(bool(queue.AMENDMENT.BRANCH.fullmatch(branch)), bool(queue.TASK_BRANCH.fullmatch(branch)))

    def test_the_queue_takes_task_branches_of_three_or_more_digits(self):
        self.head()
        self.review()
        self.fake.pr["headRefName"] = "task/ELZ-1000"
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    # Pre-review pass 2 (coordinator's decision): the Amended: line has one strict ASCII form.

    def test_only_the_strict_amended_form_counts(self):
        for line in ("amended: The change, a finding", " Amended: The change, a finding", "Amended:The change",
                     "\uff21mended: The change", "**Amended:** The change", "- Amended: The change",
                     "Amended:\n  - The change: a finding"):
            with self.subTest(line=line):
                self.setUp()
                self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.review()
                self.fake.pr["body"] = "ELZ-100: x\n" + line + "\nTest: y\n"
                self.refuses("amended task text without an Amended: line")
        self.setUp()
        self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.review()
        self.fake.pr["body"] = "ELZ-100: x\r\nAmended: The change — a finding of the review\r\nTest: y\r\n"
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    # Pre-review pass 2 (coordinator's decision): the one-PR issue is checked before the merge and never set.

    def one_pr_head(self, issue=902, title="ELZ-102 — family/new: a new task"):
        text = "# " + title + "\n\n- Dependencies: none\n\nNew work.\n"
        self.write("tasks/ELZ-102-new.md", text)
        self.write("lib/code.ex", "new\n")
        self.write_plan(self.rows + [self.row("ELZ-102", "tasks/ELZ-102-new.md", text, issue)])
        head = self.commit("one-PR path")
        self.fake.sha_map = {M: self.base, A: head, B: head, HEAD_MERGE: head}
        self.fake.pr["headRefName"] = "task/ELZ-102"
        self.review(suffix="")
        self.fake.pr["body"] = f"ELZ-102: new work\nOne-PR: https://github.com/{queue.REPO}/issues/{issue}#issuecomment-123456"
        self.fake.pr["createdAt"] = "2026-11-09T01:03:00Z"
        self.fake.issue_objects[issue] = dict(number=issue, state="open", title=title, body=text,
                                               user={"login": self.fake.login}, labels=[],
                                               created_at="2026-11-09T01:00:00Z")
        self.fake.issue_comments[123456] = {
            "id": 123456, "issue_url": f"https://api.github.com/repos/{queue.REPO}/issues/{issue}",
            "body": "One-PR publication: ELZ-102, freshly created without task label",
            "user": {"login": self.fake.login}, "created_at": "2026-11-09T01:01:00Z",
            "updated_at": "2026-11-09T01:01:00Z"
        }
        return text

    def test_the_one_pr_issue_must_be_this_tasks_open_issue_with_the_file_as_its_body(self):
        cases = {
            "it is a pull request": dict(pull_request={"url": "x"}),
            "it is not open": dict(state="closed"),
            "its title is not the row's title": dict(title="ELZ-555 — something else"),
            "its body is not the new task file": dict(body="an unrelated report"),
        }
        for label, change in cases.items():
            with self.subTest(label=label):
                self.setUp()
                text = self.one_pr_head()
                self.fake.issue_objects[902].update(change)
                self.refuses(f"one-PR issue #902 is not this task's issue: {label}")
        self.setUp()
        text = self.one_pr_head()
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual([], self.patch_calls())
        self.assertIn(f"ELZOO ISSUE BODY VERIFIED #902 sha256={digest(text)}", self.fake.messages)
        # Pre-review pass 3, note 7: a failed read-back on this path says NOT VERIFIED, since nothing is set.
        self.setUp()
        text = self.one_pr_head()
        original = self.fake.execute

        def edited_after_merge(argv, allowed=(0,)):
            if self.fake.merged:
                self.fake.issue_objects[902] = dict(self.fake.issue_objects[902], body="edited after the merge")
            return original(argv, allowed)

        self.q = queue.Queue(run=edited_after_merge, sleep=self.fake.sleep, clock=lambda: self.fake.now, timeout=30,
                             poll=15, emit=lambda text, **_: self.fake.messages.append(text), pr_run_wait=0,
                             git=self.fake.git)
        with self.assertRaises(queue.StopRun):
            self.q.process(79)
        self.assertTrue(any(m.startswith("ELZOO ISSUE BODY NOT VERIFIED #902") for m in self.fake.messages))
        self.assertEqual([], self.patch_calls())
        # Pass 4, note 5: an unconfirmed merge on the one-PR path says NOT VERIFIED as well.
        self.setUp()
        text = self.one_pr_head()
        self.fake.unconfirmed_merge = True
        with self.assertRaises(queue.StopRun):
            self.q.process(79)
        self.assertTrue(any(m.startswith("ELZOO ISSUE BODY NOT VERIFIED #902") for m in self.fake.messages))
        self.assertFalse(any("NOT UPDATED" in m for m in self.fake.messages))
        self.assertEqual([], self.patch_calls())

    def test_one_pr_absent_or_none_amended_merges_with_ordinary_review(self):
        for amended in ("", "\nAmended: none"):
            with self.subTest(amended=amended):
                self.setUp()
                text = self.one_pr_head()
                self.fake.pr["body"] += amended
                self.q.process(79)
                self.assertTrue(self.fake.merged)
                self.assertEqual(1, len(self.fake.commands(["gh", "pr", "merge"])))
                self.assertIn(f"ELZOO ISSUE BODY VERIFIED #902 sha256={digest(text)}", self.fake.messages)
                self.assertEqual([], self.patch_calls())

    def test_one_pr_unmarked_successive_review_of_new_file(self):
        text = self.one_pr_head()
        first = self.fake.sha_map[A]
        text += "\nA review correction.\n"
        self.write("tasks/ELZ-102-new.md", text)
        self.write_plan(self.rows + [self.row("ELZ-102", "tasks/ELZ-102-new.md", text, 902)])
        head = self.commit("review correction")
        earlier = "1" * 40
        self.fake.sha_map = {M: self.base, earlier: first, A: head, B: head, HEAD_MERGE: head}
        self.fake.pr_comments.clear()
        self.review(earlier, suffix="")
        self.review_pass(earlier, A)
        self.fake.issue_objects[902]["body"] = text
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertIn(f"ELZOO ISSUE BODY VERIFIED #902 sha256={digest(text)}", self.fake.messages)
        self.assertEqual([], self.patch_calls())

    def test_one_pr_missing_review_refused(self):
        self.one_pr_head()
        self.fake.pr_comments.clear()
        self.refuses("no review record covers the head")

    def test_one_pr_stale_review_refused(self):
        self.one_pr_head()
        first = self.fake.sha_map[A]
        self.write("lib/code.ex", "later code\n")
        head = self.commit("later code")
        earlier = "1" * 40
        self.fake.sha_map = {M: self.base, earlier: first, A: head, B: head, HEAD_MERGE: head}
        self.fake.pr_comments.clear()
        self.review(earlier, suffix="")
        self.refuses("no review record covers the head: .*unbroken chain")

    def test_one_pr_broken_chain_refused(self):
        self.one_pr_head()
        self.review_pass("1" * 40, A)
        self.refuses("no review record covers the head: .*unbroken chain")

    def test_one_pr_unauthorized_review_refused(self):
        self.one_pr_head()
        self.fake.pr_comments[0]["author_association"] = "NONE"
        self.refuses("no review record covers the head")

    def test_one_pr_blocking_review_refused(self):
        self.one_pr_head()
        self.fake.pr_comments[0]["body"] = self.fake.pr_comments[0]["body"].replace("no blocker open", "blockers open")
        self.refuses("no review record covers the head: .*blockers open")

    def test_one_pr_fresh_blocking_review_refused(self):
        self.one_pr_head()
        prior = self.q.await_required_checks
        def changed(pr):
            prior(pr)
            self.review_pass(A, A, verdict="blockers open")
        self.q.await_required_checks = changed
        self.refuses("no review record covers the head: .*blockers open")

    def test_one_pr_automated_review_still_required(self):
        self.one_pr_head()
        self.fake.status_pages[A] = [[]]
        self.refuses("the automated reviewer's pass on the head is not finished")

    def test_one_pr_unresolved_thread_still_refused(self):
        self.one_pr_head()
        self.fake.thread_pages = [self.fake.thread_page([dict(isResolved=False, comments={"nodes": [
            {"url": "https://example.invalid/thread"}]})])]
        self.refuses("an unresolved review thread: https://example.invalid/thread")

    def test_one_pr_wrong_body_refused(self):
        self.one_pr_head()
        self.fake.issue_objects[902]["body"] += "another body"
        self.refuses("one-PR issue #902 is not this task's issue: its body is not the new task file")

    def test_one_pr_missing_attestation_refused(self):
        self.one_pr_head()
        self.fake.pr["body"] = "ELZ-102: new work"
        self.refuses("fresh-publication provenance: missing or malformed One-PR line")

    def test_one_pr_previously_used_issue_without_decision_refused(self):
        self.one_pr_head()
        self.fake.pr["body"] = "ELZ-102: new work"
        self.fake.issue_event_pages[902] = [[{"event": "renamed"}]]
        self.refuses("fresh-publication provenance: missing or malformed One-PR line")

    def test_one_pr_malformed_url_refused(self):
        self.one_pr_head()
        self.fake.pr["body"] = "One-PR: https://example.invalid/issuecomment-123456"
        self.refuses("fresh-publication provenance: wrong or malformed issue comment URL")

    def test_one_pr_wrong_issue_url_refused(self):
        self.one_pr_head()
        self.fake.pr["body"] = self.fake.pr["body"].replace("/issues/902#", "/issues/900#")
        self.refuses("fresh-publication provenance: wrong or malformed issue comment URL")

    def test_one_pr_attestation_not_on_issue_refused(self):
        self.one_pr_head()
        self.fake.issue_comments[123456]["issue_url"] = f"https://api.github.com/repos/{queue.REPO}/issues/900"
        self.refuses("fresh-publication provenance: attestation is not by the queue login on this issue")

    def test_one_pr_wrong_attestation_line_refused(self):
        self.one_pr_head()
        self.fake.issue_comments[123456]["body"] = "One-PR publication: ELZ-101, freshly created without task label"
        self.refuses("fresh-publication provenance: missing exact attestation line")

    def test_one_pr_attestation_by_other_author_refused(self):
        self.one_pr_head()
        self.fake.issue_comments[123456]["user"] = {"login": "other"}
        self.refuses("fresh-publication provenance: attestation is not by the queue login on this issue")

    def test_one_pr_issue_by_other_creator_refused(self):
        self.one_pr_head()
        self.fake.issue_objects[902]["user"] = {"login": "other"}
        self.refuses("fresh-publication provenance: issue creator is not the queue login")

    def test_one_pr_too_late_attestation_refused(self):
        self.one_pr_head()
        self.fake.issue_comments[123456].update(created_at="2026-11-09T01:04:00Z", updated_at="2026-11-09T01:04:00Z")
        self.refuses("fresh-publication provenance: attestation chronology or edit time is invalid")

    def test_one_pr_edited_attestation_refused(self):
        self.one_pr_head()
        self.fake.issue_comments[123456]["updated_at"] = "2026-11-09T01:04:00Z"
        self.refuses("fresh-publication provenance: attestation chronology or edit time is invalid")

    def test_one_pr_invalid_timestamp_refused(self):
        self.one_pr_head()
        self.fake.issue_objects[902]["created_at"] = "not a timestamp"
        self.refuses("fresh-publication provenance: invalid timestamp")

    def test_one_pr_attestation_before_issue_refused(self):
        self.one_pr_head()
        self.fake.issue_objects[902]["created_at"] = "2026-11-09T01:02:00Z"
        self.refuses("fresh-publication provenance: attestation chronology or edit time is invalid")

    def test_one_pr_current_task_label_refused(self):
        self.one_pr_head()
        self.fake.issue_objects[902]["labels"] = [{"name": "task"}]
        self.refuses("fresh-publication provenance: current task label")

    def test_one_pr_prior_rename_later_page_refused(self):
        self.one_pr_head()
        self.fake.issue_event_pages[902] = [[{"event": "labeled", "label": {"name": "other"}}], [{"event": "renamed"}]]
        self.refuses("fresh-publication provenance: prior title rename")

    def test_one_pr_prior_task_label_later_page_refused(self):
        self.one_pr_head()
        self.fake.issue_event_pages[902] = [[{"event": "assigned"}], [{"event": "labeled", "label": {"name": "task"}},
                                                                  {"event": "unlabeled", "label": {"name": "task"}}]]
        self.refuses("fresh-publication provenance: prior task label")

    def test_one_pr_unreadable_history_refused(self):
        self.one_pr_head()
        self.fake.issue_event_error = True
        self.refuses("issue event history unavailable")

    def test_one_pr_malformed_history_refused(self):
        for pages, reason in (([], "unreadable issue event history"),
                              ([[{}]], "malformed issue event"),
                              ([[{"event": "labeled"}]], "malformed issue label event")):
            with self.subTest(pages=pages):
                self.setUp()
                self.one_pr_head()
                self.fake.issue_event_pages[902] = pages
                self.refuses("fresh-publication provenance: " + reason)

    def test_one_pr_provenance_rechecked_before_merge(self):
        for change, reason in (
            (lambda fake: fake.issue_objects[902].update(body="changed body"), "body is not the new task file"),
            (lambda fake: fake.issue_objects[902].update(labels=[{"name": "task"}]), "current task label"),
            (lambda fake: fake.issue_comments[123456].update(body="removed attestation"), "missing exact attestation line"),
        ):
            with self.subTest(reason=reason):
                self.setUp()
                self.one_pr_head()
                prior = self.q.await_required_checks
                def changed(pr):
                    prior(pr)
                    change(self.fake)
                self.q.await_required_checks = changed
                self.refuses(reason)

    def test_one_pr_wrong_title_prefix_refused(self):
        self.one_pr_head(title="ELZ-103 — another task")
        self.refuses("the new row's title must start with ELZ-102")

    def test_one_pr_wrong_plan_digest_refused(self):
        text = self.one_pr_head()
        row = self.row("ELZ-102", "tasks/ELZ-102-new.md", text, 902)
        row["issue_body_sha256"] = "0" * 64
        self.write_plan(self.rows + [row])
        self.fake.sha_map[A] = self.commit("wrong digest")
        self.refuses("issue_body_sha256 is not the SHA-256")

    def test_one_pr_base_file_already_exists_refused(self):
        self.write("tasks/ELZ-102-new.md", "existing file\n")
        self.base = self.commit("existing file at both bases")
        self.one_pr_head()
        self.refuses("the one-PR path may only add a new file: .* exists at the base")

    def current_base(self, change):
        self.git("checkout", "-q", "-b", "base-moved", self.base)
        change()
        self.fake.sha_map[M] = self.commit("main moved")

    def test_one_pr_nonregular_new_file_refused(self):
        self.one_pr_head()
        path = self.root / "tasks/ELZ-102-new.md"
        path.unlink()
        path.symlink_to("ELZ-100-own-task.md")
        self.fake.sha_map[A] = self.commit("non-regular file")
        self.refuses("tasks/ELZ-102-new.md is not a regular file")

    def test_one_pr_current_base_file_already_exists_refused(self):
        self.one_pr_head()
        self.current_base(lambda: self.write("tasks/ELZ-102-new.md", "existing file\n"))
        self.refuses("the one-PR path may only add a new file: .* exists at the base")

    def test_one_pr_current_base_row_already_exists_refused(self):
        text = self.one_pr_head()
        def publish():
            self.write("tasks/ELZ-102-new.md", text)
            self.write_plan(self.rows + [self.row("ELZ-102", "tasks/ELZ-102-new.md", text, 902)])
        self.current_base(publish)
        self.refuses("its job row already exists at the current base but not at the merge base")

    def test_one_pr_merge_base_row_already_exists_refused(self):
        text = "# ELZ-102 — family/new: a new task\n\n- Dependencies: none\n"
        self.write("tasks/ELZ-102-new.md", text)
        new_row = self.row("ELZ-102", "tasks/ELZ-102-new.md", text, 902)
        self.write_plan(self.rows + [new_row])
        self.base = self.commit("already published")
        self.one_pr_head()
        self.current_base(lambda: self.write_plan(self.rows))
        self.refuses("the merge base has its job row and the base has not")

    def test_one_pr_merge_base_file_already_exists_refused(self):
        self.write("tasks/ELZ-102-new.md", "existing file\n")
        self.base = self.commit("file at merge base")
        self.one_pr_head()
        self.current_base(lambda: (self.root / "tasks/ELZ-102-new.md").unlink())
        self.refuses("the one-PR path may only add a new file: .* exists at the base")

    def test_one_pr_existing_row_issue_refused(self):
        self.one_pr_head(issue=901)
        self.refuses("the new row's issue #901 is the issue of ELZ-101")

    def test_one_pr_merge_base_only_row_issue_refused(self):
        # The candidate and merge base retain ELZ-101's original issue; canonical main
        # has since changed that row's issue. Only the merge-base half detects reuse.
        self.one_pr_head(issue=901)
        def change_issue():
            rows = [dict(row) for row in self.rows]
            rows[1]["issue"] = 903
            self.write_plan(rows)
        self.current_base(change_issue)
        self.refuses("the new row's issue #901 is the issue of ELZ-101")

    def test_one_pr_current_base_row_issue_refused(self):
        self.one_pr_head()
        def publish():
            text = "# ELZ-103 — another task\n\n- Dependencies: none\n"
            self.write("tasks/ELZ-103-another.md", text)
            self.write_plan(self.rows + [self.row("ELZ-103", "tasks/ELZ-103-another.md", text, 902)])
        self.current_base(publish)
        self.refuses("the new row's issue #902 is the issue of ELZ-103")

    def test_one_pr_replacement_or_rename_other_file_refused(self):
        for rename in (False, True):
            with self.subTest(rename=rename):
                self.setUp()
                self.one_pr_head()
                if rename:
                    (self.root / OTHER).rename(self.root / "tasks/ELZ-101-renamed.md")
                else:
                    self.write(OTHER, "replaced\n")
                self.fake.sha_map[A] = self.commit("change unrelated file")
                self.refuses("another task's file (modified|deleted|added)")

    def test_one_pr_unrelated_row_refused(self):
        text = self.one_pr_head()
        rows = [dict(row) for row in self.rows]
        rows[1]["issue_body_sha256"] = "0" * 64
        self.write_plan(rows + [self.row("ELZ-102", "tasks/ELZ-102-new.md", text, 902)])
        self.fake.sha_map[A] = self.commit("change unrelated row")
        self.refuses("another task's job row changed: ELZ-101")

    def test_one_pr_existing_amendment_still_requires_item_and_mark(self):
        self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.review()
        self.fake.pr["body"] = "Amended: none"
        self.refuses("amended task text without an Amended: line")
        self.setUp()
        self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.review(suffix="")
        self.refuses("amended task text without a review of it")

    # ELZ-581: admission races, with actual ordinary, amended and new-row task files.
    def admission(self, kind, adopted=False):
        if kind == "ordinary":
            self.head()
            self.review(suffix="")
        elif kind == "amendment":
            self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
            self.review()
        elif kind == "publication":
            self.one_pr_head()
        else:
            raise AssertionError(kind)
        if adopted:
            self.fake.pr_runs = [self.fake.pr_run(700)]

    def after_final_check(self, method, action):
        original = getattr(self.q, method)
        def checked(*args, **kwargs):
            result = original(*args, **kwargs)
            if self.fake.reads >= 2:
                action()
            return result
        setattr(self.q, method, checked)

    def later_final_pr(self, before=None, after=None):
        original = self.q.pr
        def final(number, *args, **kwargs):
            last = kwargs.get("wait") is False and not self.fake.stale
            if last and before:
                before()
            pr = original(number, *args, **kwargs)
            if last and after:
                after()
            return pr
        self.q.pr = final

    def new_ancestor(self):
        earlier = self.fake.sha_map[A]
        self.write("later", "reviewed later code\n")
        now = self.commit("reviewed later head")
        self.fake.sha_map.update({A: now, HEAD_MERGE: now, "d" * 40: earlier})
        self.git("merge-base", "--is-ancestor", earlier, now)
        return "d" * 40

    def test_late_base_moves_during_final_admission_checks(self):
        for kind in ("ordinary", "amendment", "publication"):
            for method in ("amendment", "reviewed", "resolved_threads", "check_main_not_frozen_unless_text_only",
                           "check_settings"):
                with self.subTest(kind=kind, method=method):
                    self.setUp()
                    self.admission(kind)
                    # The changed canonical base is already an ancestor of the checked head.
                    ancestor = self.new_ancestor()
                    self.after_final_check(method, lambda: setattr(self.fake, "canonical_main", ancestor))
                    self.refuses("Canonical main changed after evidence")

    def test_last_pr_changed_body_refused_for_each_admission(self):
        for kind in ("ordinary", "amendment", "publication"):
            with self.subTest(kind=kind):
                self.setUp()
                self.admission(kind)
                self.later_final_pr(before=lambda: self.fake.pr.update(body="changed after checks"))
                self.refuses("PR admission changed: body")

    def test_last_pr_unknown_or_conflicting_mergeability_refused_without_wait(self):
        for kind in ("ordinary", "amendment", "publication"):
            for state in ("UNKNOWN", "CONFLICTING"):
                with self.subTest(kind=kind, state=state):
                    self.setUp()
                    self.admission(kind)
                    now = []
                    def changed():
                        now.append(self.fake.now)
                        self.fake.pr["mergeable"] = state
                    self.later_final_pr(before=changed)
                    self.refuses("PR is not mergeable")
                    self.assertEqual([self.fake.now], now)

    def test_main_advances_during_last_pr_read(self):
        for kind in ("ordinary", "amendment", "publication"):
            with self.subTest(kind=kind):
                self.setUp()
                self.admission(kind)
                ancestor = self.new_ancestor()
                self.later_final_pr(after=lambda: setattr(self.fake, "canonical_main", ancestor))
                self.refuses("Canonical main changed after evidence")

    def test_last_pr_changed_head_refused(self):
        for kind in ("ordinary", "amendment", "publication"):
            with self.subTest(kind=kind):
                self.setUp()
                self.admission(kind)
                self.later_final_pr(before=lambda: self.fake.pr.update(headRefOid=B))
                self.refuses("PR admission changed: headRefOid")

    def test_last_pr_missing_body_or_created_time_refused(self):
        for key, diagnostic in (("body", "Missing or invalid PR body"),
                                ("createdAt", "Invalid PR creation time")):
            with self.subTest(key=key):
                self.setUp()
                self.admission("ordinary")
                self.later_final_pr(before=lambda: self.fake.pr.pop(key))
                self.refuses(diagnostic)

    def test_unchanged_final_admission_merges_once(self):
        for kind in ("ordinary", "amendment", "publication"):
            with self.subTest(kind=kind):
                self.setUp()
                self.admission(kind, adopted=True)
                self.q.process(79)
                self.assertEqual(1, len(self.fake.commands(["gh", "pr", "merge"])))
                if kind == "amendment":
                    self.assertEqual(1, len(self.patch_calls()))
                elif kind == "publication":
                    self.assertEqual([], self.patch_calls())
                    self.assertTrue(any(m.startswith("ELZOO ISSUE BODY VERIFIED #902") for m in self.fake.messages))
                else:
                    self.assertEqual([], self.patch_calls())

    def test_late_backend_attempt_in_progress_or_green_partial_rerun_refused(self):
        for kind in ("ordinary", "amendment", "publication"):
            for adopted in (False, True):
                for status, conclusion in (("in_progress", None), ("completed", "success")):
                    with self.subTest(kind=kind, adopted=adopted, status=status):
                        self.setUp()
                        self.admission(kind, adopted=adopted)
                        self.after_final_check("check_settings", lambda: self.fake.run_changes.update(
                            run_attempt=2, status=status, conclusion=conclusion,
                            run_started_at="2026-11-09T01:00:15Z"))
                        self.refuses("Run changed after evidence")
                        # No attempt-2 jobs can cover the attempt-1 jobs already collected.
                        self.assertFalse(any("/attempts/2/jobs" in call[-1] for call in self.fake.calls))

    def test_selected_backend_final_listing_changes_refused(self):
        for kind in ("ordinary", "amendment", "publication"):
            for adopted in (True, False):
                for change in ({"run_attempt": 2}, {"run_started_at": "2026-11-09T01:00:06Z"},
                               {"status": "in_progress", "conclusion": None}, {"conclusion": "failure"},
                               {"head_sha": B}):
                    with self.subTest(kind=kind, adopted=adopted, change=change):
                        self.setUp()
                        self.admission(kind, adopted=adopted)
                        self.fake.backend_listing_changes = change
                        self.refuses("Run changed in final listing")

    def test_late_backend_attempt_only_changes_refused(self):
        for kind in ("ordinary", "amendment", "publication"):
            for adopted in (True, False):
                with self.subTest(kind=kind, adopted=adopted):
                    self.setUp()
                    self.admission(kind, adopted=adopted)
                    # Isolate the attempt number, even when the API reports the same start.
                    self.after_final_check("check_settings", lambda: self.fake.run_changes.update(run_attempt=2))
                    self.refuses("Run changed after evidence")

    def test_late_backend_identity_start_conclusion_or_invalid_attempt_refused(self):
        for change, diagnostic in (
            ({"run_attempt": None}, "Missing or invalid Run attempt"),
            ({"run_attempt": True}, "Missing or invalid Run attempt"),
            ({"run_attempt": 0}, "Missing or invalid Run attempt"),
            ({"run_started_at": None}, "Invalid Run start"),
            ({"run_started_at": "2026-11-09T01:00:06Z"}, "Run changed after evidence"),
            ({"id": 9999}, "Run changed after evidence"),
            ({"head_sha": B}, "Run changed after evidence"),
            ({"conclusion": "failure"}, "Run changed after evidence"),
        ):
            with self.subTest(change=change):
                self.setUp()
                self.admission("ordinary")
                self.after_final_check("check_settings", lambda: self.fake.run_changes.update(change))
                self.refuses(diagnostic)

    def test_initial_backend_attempt_must_be_plain_positive_integer(self):
        for attempt in (None, True, "1", 0, -1):
            with self.subTest(attempt=attempt):
                self.setUp()
                self.admission("ordinary")
                self.fake.run_changes["run_attempt"] = attempt
                self.refuses("Missing or invalid Run attempt")

    def test_late_newer_backend_pr_run_refused(self):
        for kind in ("ordinary", "amendment", "publication"):
            for adopted in (True, False):
                with self.subTest(kind=kind, adopted=adopted):
                    self.setUp()
                    self.admission(kind, adopted=adopted)
                    self.after_final_check("check_settings", lambda: self.fake.extra_head_runs.append(
                        self.fake.pr_run(9999)))
                    self.refuses("is newer than the evidence run")

    def test_late_unrelated_backend_dispatch_run_not_a_refusal(self):
        self.admission("ordinary", adopted=True)
        self.after_final_check("check_settings", lambda: self.fake.extra_head_runs.append(
            self.fake.pr_run(9999, event="workflow_dispatch")))
        self.q.process(79)
        self.assertTrue(self.fake.merged)

    def test_late_gleam_attempt_or_newer_id_refused(self):
        for kind in ("ordinary", "amendment", "publication"):
            for change, diagnostic in (
                (lambda: self.fake.gleam_changes.update(run_attempt=2), "Gleam run changed after evidence"),
                (lambda: self.fake.gleam_changes.update(run_started_at="2026-11-09T01:00:06Z"),
                 "Gleam run changed after evidence"),
                (lambda: self.fake.gleam_changes.update(status="in_progress", conclusion=None),
                 "Gleam run changed after evidence"),
                (lambda: setattr(self.fake, "gleam_later_runs",
                                 [self.fake.gleam_run(), dict(self.fake.gleam_run(), id=9999)]),
                 "Latest Gleam run does not match the checked run"),
            ):
                with self.subTest(kind=kind, diagnostic=diagnostic):
                    self.setUp()
                    self.admission(kind)
                    self.after_final_check("check_settings", change)
                    self.refuses(diagnostic)

    def test_selected_gleam_final_listing_changes_refused(self):
        for kind in ("ordinary", "amendment", "publication"):
            for change in ({"run_attempt": 2}, {"run_started_at": "2026-11-09T01:00:06Z"},
                           {"status": "in_progress", "conclusion": None}, {"conclusion": "failure"},
                           {"head_sha": B}):
                with self.subTest(kind=kind, change=change):
                    self.setUp()
                    self.admission(kind)
                    self.fake.gleam_later_runs = [dict(self.fake.gleam_run(), **change)]
                    self.refuses("Gleam run changed in final listing")

    def test_late_gleam_identity_or_malformed_attempt_refused(self):
        for change, diagnostic in (
            ({"id": 9999}, "Gleam run changed after evidence"),
            ({"head_sha": B}, "Gleam run changed after evidence"),
            ({"run_attempt": True}, "Missing or invalid Gleam run attempt"),
            ({"run_attempt": None}, "Missing or invalid Gleam run attempt"),
            ({"run_started_at": None}, "Invalid Gleam run start"),
            ({"conclusion": "failure"}, "Gleam run changed after evidence"),
        ):
            with self.subTest(change=change):
                self.setUp()
                self.admission("ordinary")
                self.after_final_check("check_settings", lambda: self.fake.gleam_changes.update(change))
                self.refuses(diagnostic)

    def test_gleam_run_without_required_path_has_no_gleam_reads(self):
        self.admission("ordinary")
        self.fake.diff_paths = ["pieces/state/audit-log/README.md"]
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual(0, self.fake.gleam_reads)
        self.assertEqual(0, self.fake.gleam_listing_reads)

    def test_initial_gleam_executed_job_must_belong_to_checked_attempt(self):
        for run, job, diagnostic in (
            ({}, {"started_at": "2026-11-09T01:00:04Z"}, "Gleam job did not execute"),
            ({}, {"started_at": None}, "Invalid Gleam job start"),
            ({}, {"started_at": "wrong"}, "Invalid Gleam job start"),
            ({"run_started_at": None}, {}, "Invalid Gleam run start"),
            ({"run_started_at": "wrong"}, {}, "Invalid Gleam run start"),
            ({"run_attempt": None}, {}, "Missing or invalid Gleam run attempt"),
            ({"run_attempt": True}, {}, "Missing or invalid Gleam run attempt"),
            ({"run_attempt": 0}, {}, "Missing or invalid Gleam run attempt"),
            ({"run_attempt": "1"}, {}, "Missing or invalid Gleam run attempt"),
        ):
            with self.subTest(run=run, job=job):
                self.setUp()
                self.admission("ordinary")
                self.fake.gleam_changes.update(run)
                self.fake.gleam_job_changes.update(job)
                self.refuses(diagnostic)

    def test_gleam_attempt_start_changes_on_collection_reread(self):
        self.admission("ordinary")
        self.fake.gleam_end_changes["run_started_at"] = "2026-11-09T01:00:06Z"
        self.refuses("Gleam run changed while collecting evidence")

    def test_complete_new_attempt_is_checked_on_fresh_queue_run(self):
        self.admission("ordinary", adopted=True)
        self.fake.run_changes.update(run_attempt=2, run_started_at="2026-11-09T01:00:06Z")
        self.fake.gleam_changes.update(run_attempt=2, run_started_at="2026-11-09T01:00:06Z")
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertTrue(any("/attempts/2/jobs" in call[-1] for call in self.fake.calls))

    def test_conditional_update_race_preserves_new_remote_head(self):
        for kind in ("ordinary", "amendment", "publication"):
            with self.subTest(kind=kind):
                self.setUp()
                self.admission(kind)
                self.fake.stale = True
                self.fake.update_race = True
                try:
                    self.refuses("HTTP 422: expected head changed")
                finally:
                    self.assertEqual("d" * 40, self.fake.remote_head)
                self.assertEqual([UPDATE_CMD], self.fake.commands(UPDATE_PREFIX))
                self.assertEqual({}, self.q.updates)
                self.assertEqual(0, self.fake.dispatches)

    def test_stale_update_missing_or_mismatched_canonical_branch_refused(self):
        for missing in (True, False):
            with self.subTest(missing=missing):
                self.setUp()
                self.admission("ordinary")
                self.fake.stale = True
                self.fake.remote_missing = missing
                self.fake.remote_head = "d" * 40
                self.refuses("branch missing" if missing else "Canonical branch changed before update")
                self.assertEqual([], self.fake.commands(UPDATE_PREFIX))

    def test_stale_update_failed_or_ambiguous_write_not_retried(self):
        for error, response, diagnostic in (
            ("HTTP 502: Bad Gateway", None, "HTTP 502"),
            (None, "HTTP/2 200 OK\n\n{}", "Ambiguous branch update response"),
            (None, "HTTP/2 202 Accepted\n\nnot JSON", "Ambiguous branch update response"),
        ):
            with self.subTest(error=error, response=response):
                self.setUp()
                self.admission("ordinary")
                self.fake.stale = True
                self.fake.update_error = error
                self.fake.update_response = response
                self.refuses(diagnostic)
                self.assertEqual([UPDATE_CMD], self.fake.commands(UPDATE_PREFIX))
                self.assertEqual({}, self.q.updates)
                self.assertEqual(0, self.fake.dispatches)

    def test_stale_update_unrelated_push_before_readback_refused(self):
        head, moved, made = self.merges(None)
        self.use_merge(head, moved, made["other"])
        self.review(A, suffix="")
        self.fake.stale = True
        self.refuses("Branch update result does not match its requested lineage")
        self.assertEqual({}, self.q.updates)

    def test_async_clean_update_with_ordinary_coverage_and_exact_bot_pass_merges(self):
        head, moved, made = self.merges(None)
        self.use_merge(head, moved, made["clean"])
        self.review(A, suffix="")
        self.fake.stale = True
        self.fake.status_pages[B] = [[self.fake.status()]]
        self.q.process(79)
        self.assertTrue(self.fake.merged)
        self.assertEqual([UPDATE_CMD], self.fake.commands(UPDATE_PREFIX))
        self.assertEqual(1, len(self.fake.commands(["gh", "pr", "merge"])))
        self.assertEqual({}, self.q.updates)
        self.assertEqual([], self.patch_calls())

    def test_both_async_result_authorships_need_exact_head_review(self):
        for amendment in (False, True):
            for other in (False, True):
                with self.subTest(amendment=amendment, other=other):
                    self.setUp()
                    text = OWN_TEXT.replace("Close the gap.", "Close it.") if amendment else None
                    head, moved, made = self.merges(text)
                    chosen = made["clean"]
                    if other:
                        chosen = self.git("commit-tree", self.git("rev-parse", chosen + "^{tree}"),
                                          "-p", head, "-p", moved, "-m", "independent same-lineage push")
                    self.use_merge(head, moved, chosen)
                    self.review(A, suffix=" (code and amended task text)" if amendment else "")
                    self.fake.stale = True
                    self.fake.status_pages[B] = [[]]
                    self.refuses("amended task text without a review of it" if amendment else
                                 "the automated reviewer's pass on the head is not finished")
                    self.assertEqual({}, self.q.updates)
                    self.assertEqual([UPDATE_CMD], self.fake.commands(UPDATE_PREFIX))

    # Pre-review pass 2: every failure after the merge call stops the run with the NOT UPDATED line.

    def test_an_os_error_or_a_failed_evidence_line_after_the_merge_stops_the_run(self):
        for label in ("temporary file", "evidence"):
            with self.subTest(label=label):
                self.setUp()
                self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.review()
                saved = queue.tempfile.NamedTemporaryFile
                if label == "temporary file":
                    def broken(*args, **kwargs):
                        raise OSError(28, "No space left on device")
                    queue.tempfile.NamedTemporaryFile = broken
                else:
                    def broken_evidence(*args, **kwargs):
                        raise KeyError("check-root")
                    self.q.merged_evidence = broken_evidence
                try:
                    with self.assertRaises(queue.StopRun):
                        self.q.process(79)
                finally:
                    queue.tempfile.NamedTemporaryFile = saved
                self.assertTrue(self.fake.merged)
                expected = "expected sha256=" + digest(OWN_TEXT.replace("Close the gap.", "Close it."))
                self.assertTrue(any(m.startswith("ELZOO ISSUE BODY NOT UPDATED #900") and expected in m
                                    for m in self.fake.messages), self.fake.messages)
                if label == "evidence":
                    # Sol review, second pass: the merge is not yet confirmed on main, so no body edit is printed.
                    self.assertFalse(any("gh issue edit" in m for m in self.fake.messages), self.fake.messages)

    def test_a_git_timeout_while_the_merged_file_is_read_stops_the_run(self):
        # Carbon note 2: the queue's own Git (the amendment check's runner) times out after the merge.
        self.head(OWN_TEXT.replace("Close the gap.", "Close it."))
        self.review()
        real = self.fake.git

        def slow(args):
            if self.fake.merged and args[:1] == ["cat-file"]:
                raise subprocess.TimeoutExpired(["git", *args], 120)
            return real(args)

        self.q.git = slow
        with self.assertRaises(queue.StopRun):
            self.q.process(79)
        self.assertTrue(any(m.startswith("ELZOO ISSUE BODY NOT UPDATED #900") for m in self.fake.messages))

    def test_the_lock_file_is_in_the_common_git_directory_of_the_queues_checkout(self):
        path = queue.default_lock_path()
        common = subprocess.run(["git", "-C", str(queue.ROADMAP.parent.parent), "rev-parse", "--path-format=absolute",
                                 "--git-common-dir"], capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(Path(common) / "elzoo-merge-queue.lock", path)
        self.assertTrue(path.parent.is_dir())

    def test_a_missing_lock_path_has_its_own_message(self):
        saved = queue.default_lock_path

        def missing():
            raise OSError("cannot find the Git directory of the queue's checkout")

        queue.default_lock_path = missing
        try:
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(1, queue.main(["79"]))
            self.assertIn("cannot find the lock file of this repository", err.getvalue())
            self.assertNotIn("another queue run holds", err.getvalue())
        finally:
            queue.default_lock_path = saved

    # Pre-review (Carbon B2): the start-up check on a real checkout, in both cases of a run that merged an amendment.

    def amended_main(self):
        """Main moves to M1 with an amendment of ELZ-100 (its new file and hash); returns (M0, M1, the new text)."""
        old = self.base
        text = OWN_TEXT.replace("Close the gap.", "Close it.")
        new = self.head(text)
        self.git("checkout", "-q", "--detach", old)
        self.fake.checkout_repo = self.root
        self.fake.real_repo = self.root
        self.q.plan_path = self.root / queue.PLAN
        return old, new, text

    def test_a_crash_between_the_merge_and_the_update_is_found_at_the_next_start(self):
        old, new, text = self.amended_main()
        self.fake.sha_map = {M: new}
        self.fake.issue_bodies = {900: OWN_TEXT, 901: OTHER_TEXT}       # the update never ran
        self.fake.issue_pages = [[{"number": 900, "body": OWN_TEXT}, {"number": 901, "body": OTHER_TEXT}]]
        self.refuses("Queue not started: this checkout is at .*, not the current main")
        self.git("checkout", "-q", "--detach", new)
        self.setUp_keep_repo(new)
        self.refuses(r"Queue not started: python3 scripts/check-roadmap.py --live fails: ELZ-100 \(#900\)")

    def test_after_a_successful_update_the_next_start_asks_to_pull_and_never_to_set_the_body(self):
        old, new, text = self.amended_main()
        self.fake.sha_map = {M: new}
        self.fake.issue_bodies = {900: text, 901: OTHER_TEXT}           # the update ran
        with self.assertRaisesRegex(queue.QueueError, "not the current main") as caught:
            self.q.process(79)
        self.assertNotIn("Set each named issue body", str(caught.exception))
        self.git("checkout", "-q", "--detach", new)
        self.setUp_keep_repo(new)
        self.fake.issue_bodies = {900: text, 901: OTHER_TEXT}
        self.q.start()
        self.assertTrue(self.q.started)

    def setUp_keep_repo(self, main):
        """A new fake and queue on the same scratch repository, with its checkout at `main`."""
        bodies = self.fake.issue_bodies
        pages = self.fake.issue_pages
        self.fake = Fake()
        self.fake.pr["headRefName"] = "task/ELZ-100"
        self.fake.real_repo = self.root
        self.fake.checkout_repo = self.root
        self.fake.sha_map = {M: main}
        self.fake.issue_bodies = bodies
        self.fake.issue_pages = pages
        self.q = self.fake.make_queue()
        self.q.plan_path = self.root / queue.PLAN

    def test_the_queue_loads_the_amendment_check_next_to_itself(self):
        self.assertEqual(Path(queue.__file__).resolve().with_name("check-task-amendment.py"),
                         Path(queue.AMENDMENT.__file__).resolve())
        self.assertEqual(Path(queue.__file__).resolve().with_name("check-roadmap.py"), queue.ROADMAP)


if __name__ == "__main__":
    unittest.main()
