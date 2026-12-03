#!/usr/bin/env python3
"""ELZ-544: a task pull request may amend its own task text, and nothing else of the published plan.

A pull request whose branch is `task/ELZ-NNN` may change, among the published task texts, only its own task file
(the one file that the base's job row of ELZ-NNN names in `paths`; the coordinator one-PR path of AGENTS.md
section 1 may add that file and the row when the base has no row), and in `docs/plans/release-plan.json` only its own
row's `issue_body_sha256` (a whole new row in the one-PR path). Every other `jobs` row keeps its parsed value and its
place. In its own task file, line 1 (the title) and the one `- Dependencies:` line stay byte-equal to the base; the
head has exactly one line that matches `^\\s*-\\s*dependencies\\s*:` in any case. When the own file or the own row
changed, the row's `issue_body_sha256` is the SHA-256 of the head file's bytes, and the file is at most 65,536
characters (GitHub's limit of an issue body). An amendment rides with work: a change of only the own task file, the
plan file and the generated views is a publication and is refused. Removed or changed lines of the `## Acceptance`
section, and of lines that contain "negative control", are printed for the queue, which then needs the coordinator's
comment. Other fields of the plan file (entries, gates) are not this check's subject.

A pull request from any other branch is outside this check (a publication or another coordinator pull request).

Commands:
  check-task-amendment.py range <base> <head> <branch>   by hand (revisions are resolved to commits): the change of
                                                          <head> since the merge base of <base> and <head>; the
                                                          queue calls the same check on full SHAs
  check-task-amendment.py github                         for the plan job: base and head are the parents of the
                                                          pull_request merge checkout, the branch is GITHUB_HEAD_REF;
                                                          any other event passes

Output: `ELZOO TASK AMENDMENT: not a task branch` (exit 0), `ELZOO TASK AMENDMENT: none` (exit 0), or
`ELZOO TASK AMENDMENT: <own task file>` and one `ELZOO TASK AMENDMENT CHANGES ACCEPTANCE: <line>` per removed or
changed acceptance line (exit 0). A refusal prints one `ELZOO TASK AMENDMENT REFUSED: <fault>` line per fault and
exits 1. Any doubt (a Git failure, an unreadable plan file) is a refusal.
"""
from collections import Counter
import hashlib
import json
import os
import re
import subprocess
import sys

sys.dont_write_bytecode = True

PLAN = "docs/plans/release-plan.json"
VIEWS = {"docs/plans/views.md", "docs/plans/dependencies.mmd"}
BRANCH = re.compile(r"task/(ELZ-[0-9]+)")
DEPENDENCIES = re.compile(rb"^\s*-\s*dependencies\s*:", re.IGNORECASE)
ACCEPTANCE = re.compile(r"^##\s+Acceptance\s*$")
HEADING = re.compile(r"^##\s")
MAX_CHARS = 65536
SHA = re.compile(r"[0-9a-f]{40}")
RAW = re.compile(r"^:([0-7]{6}) ([0-7]{6}) ([0-9a-f]{40}) ([0-9a-f]{40}) ([A-Z])$")
REGULAR = {"100644", "100755"}


class Refused(Exception):
    """A fault that refuses the pull request."""


class Result:
    """kind: "not-task-branch", "none", "amendment" or "refused"."""

    def __init__(self, kind, path=None, issue=None, acceptance=(), faults=()):
        self.kind, self.path, self.issue = kind, path, issue
        self.acceptance, self.faults = list(acceptance), list(faults)

    def lines(self):
        if self.kind == "refused":
            return [f"ELZOO TASK AMENDMENT REFUSED: {fault}" for fault in self.faults]
        if self.kind == "not-task-branch":
            return ["ELZOO TASK AMENDMENT: not a task branch"]
        if self.kind == "none":
            return ["ELZOO TASK AMENDMENT: none"]
        return ([f"ELZOO TASK AMENDMENT: {self.path}"] +
                [f"ELZOO TASK AMENDMENT CHANGES ACCEPTANCE: {line}" for line in self.acceptance])


def subprocess_git(args):
    """Run one Git command in the current directory and return its stdout as bytes."""
    result = subprocess.run(["git", *args], capture_output=True, timeout=120)
    if result.returncode != 0:
        raise Refused(f"git {' '.join(args[:2])} failed: {result.stderr.decode(errors='replace').strip()[:200]}")
    return result.stdout


def changes(git, base, head):
    """The changed entries (old mode, new mode, status, path) of `head` since `base`, renames as delete and add."""
    out = git(["diff", "--raw", "-z", "--no-renames", "--no-abbrev", "--ignore-submodules=none", "--no-relative",
               f"{base}..{head}", "--"]).decode("utf-8", errors="strict")
    fields = out.split("\x00")
    if fields and fields[-1] == "":
        fields.pop()
    if len(fields) % 2:
        raise Refused("unreadable Git diff output")
    entries = []
    for header, path in zip(fields[0::2], fields[1::2]):
        match = RAW.match(header)
        if not match or match.group(5) in "RC":
            raise Refused("unreadable Git diff output")
        entries.append((match.group(1), match.group(2), match.group(5), path))
    return entries


def blob(git, rev, path):
    """The bytes of `path` at `rev`, or None when the path is not a file there."""
    listing = git(["ls-tree", "-z", rev, "--", path]).decode("utf-8", errors="strict")
    if not listing:
        return None
    mode = listing.split(" ", 1)[0]
    if mode not in REGULAR:
        raise Refused(f"{path} is not a regular file at {rev[:12]}")
    return git(["cat-file", "blob", f"{rev}:{path}"])


def jobs_of(data, rev):
    """The `jobs` rows of a plan file, as (ordered IDs, rows by ID); a malformed file refuses."""
    if data is None:
        raise Refused(f"{PLAN} is missing at {rev[:12]}")
    try:
        plan = json.loads(data.decode("utf-8"))
        rows = plan["jobs"]
        ids = [row["id"] for row in rows]
    except (ValueError, KeyError, TypeError) as error:
        raise Refused(f"{PLAN} is unreadable at {rev[:12]}: {error}") from error
    if len(set(ids)) != len(ids):
        raise Refused(f"{PLAN} has a duplicate job ID at {rev[:12]}")
    return ids, {row["id"]: row for row in rows}


def dependency_lines(data):
    return [line for line in data.split(b"\n") if DEPENDENCIES.match(line)]


def acceptance_lines(text):
    """The lines of the `## Acceptance` section and every line that contains "negative control"; blank lines left out."""
    found, inside = [], False
    for line in text.split("\n"):
        if ACCEPTANCE.match(line):
            inside = True
            continue
        if HEADING.match(line):
            inside = False
        if line.strip() and (inside or "negative control" in line.lower()):
            found.append(line)
    return found


def removed_acceptance(base_text, head_text):
    """The base's acceptance lines that the head removes or changes, in base order (an added line is not one)."""
    left = Counter(acceptance_lines(head_text))
    gone = []
    for line in acceptance_lines(base_text):
        if left[line]:
            left[line] -= 1
        else:
            gone.append(line)
    return gone


def check(git, base, head, branch):
    """The verdict for the change of `head` since the merge base of `base` and `head`, on `branch`."""
    match = BRANCH.fullmatch(branch or "")
    if not match:
        return Result("not-task-branch")
    own = match.group(1)
    try:
        for rev in (base, head):
            if not SHA.fullmatch(rev or ""):
                raise Refused(f"not a full commit SHA: {rev!r}")
        merge_base = git(["merge-base", base, head]).decode().strip()
        if not SHA.fullmatch(merge_base):
            raise Refused("no merge base")
        entries = changes(git, merge_base, head)
        paths = {path for _old, _new, _status, path in entries}
        task_entries = [entry for entry in entries if entry[3].startswith("tasks/")]
        plan_changed = PLAN in paths
        if not task_entries and not plan_changed:
            return Result("none")
        faults = []
        base_ids, base_rows = jobs_of(blob(git, base, PLAN), base)
        mb_ids, mb_rows = (base_ids, base_rows) if merge_base == base else jobs_of(blob(git, merge_base, PLAN), merge_base)
        head_ids, head_rows = jobs_of(blob(git, head, PLAN), head)
        main_row = base_rows.get(own)
        new_row = own not in mb_rows
        if main_row is not None:
            if not (isinstance(main_row.get("paths"), list) and len(main_row["paths"]) == 1):
                raise Refused(f"{own}: the base's job row does not name one task file")
            own_path = main_row["paths"][0]
        elif own in head_rows and isinstance(head_rows[own].get("paths"), list) and len(head_rows[own]["paths"]) == 1:
            own_path = head_rows[own]["paths"][0]   # the coordinator one-PR path: the row is new
        else:
            own_path = None
        # Only its own task file.
        for old_mode, new_mode, status, path in task_entries:
            if path != own_path:
                kind = {"A": "added", "D": "deleted", "M": "modified", "T": "changed in type"}.get(status, "changed")
                faults.append(f"another task's file {kind}: {path}")
            elif status == "D":
                faults.append(f"its own task file deleted: {path}")
            elif status == "A" and main_row is not None:
                faults.append(f"its own task file added although the base has its row: {path}")
            elif new_mode not in REGULAR or (status != "A" and old_mode not in REGULAR):
                faults.append(f"its own task file is not a regular file: {path}")
        # Only its own hash.
        others_base = [key for key in mb_ids if key != own]
        others_head = [key for key in head_ids if key != own]
        if others_base != others_head:
            faults.append("job rows added, removed or reordered: " +
                          ", ".join(sorted(set(others_base) ^ set(others_head)) or ["order"]))
        for key in others_base:
            if key in head_rows and head_rows[key] != mb_rows[key]:
                faults.append(f"another task's job row changed: {key}")
        if not new_row:
            if own not in head_rows:
                faults.append(f"its own job row removed: {own}")
            else:
                if head_ids.index(own) != mb_ids.index(own) and others_base == others_head:
                    faults.append(f"its own job row moved: {own}")
                before, after = dict(mb_rows[own]), dict(head_rows[own])
                before.pop("issue_body_sha256", None)
                after.pop("issue_body_sha256", None)
                if before != after:
                    fields = sorted(k for k in set(before) | set(after) if before.get(k) != after.get(k))
                    faults.append(f"its own job row changed in a field other than issue_body_sha256: {', '.join(fields)}")
        own_file_changed = own_path is not None and any(entry[3] == own_path for entry in task_entries)
        own_row_changed = own in head_rows and head_rows[own] != mb_rows.get(own)
        if not own_file_changed and not own_row_changed:
            return Result("refused", faults=faults) if faults else Result("none")
        if own_path is None:
            faults.append(f"{own}: no job row names its task file")
            return Result("refused", faults=faults)
        head_data = blob(git, head, own_path)
        if head_data is None:
            faults.append(f"its own task file is missing at the head: {own_path}")
            return Result("refused", faults=faults)
        base_data = blob(git, merge_base, own_path) if not new_row else None
        try:
            head_text = head_data.decode("utf-8")
            base_text = base_data.decode("utf-8") if base_data is not None else ""
        except UnicodeDecodeError:
            faults.append(f"its own task file is not UTF-8 text: {own_path}")
            return Result("refused", faults=faults)
        # What text may change.
        heads = dependency_lines(head_data)
        if len(heads) != 1:
            faults.append(f"{own_path} must have exactly one - Dependencies: line, has {len(heads)}")
        if base_data is not None:
            if head_data.split(b"\n", 1)[0] != base_data.split(b"\n", 1)[0]:
                faults.append(f"its own title line changed: {own_path}")
            bases = dependency_lines(base_data)
            if len(bases) != 1:
                faults.append(f"the base's {own_path} has no single - Dependencies: line")
            elif len(heads) == 1 and heads[0] != bases[0]:
                faults.append(f"its own - Dependencies: line changed: {heads[0].decode(errors='replace')}")
        # The hash matches.
        row = head_rows.get(own)
        digest = hashlib.sha256(head_data).hexdigest()
        if row is None:
            faults.append(f"{own}: no job row at the head")
        elif row.get("issue_body_sha256") != digest:
            faults.append(f"{own}: issue_body_sha256 is not the SHA-256 of {own_path} ({digest})")
        if len(head_text) > MAX_CHARS:
            faults.append(f"{own_path} has {len(head_text)} characters, more than {MAX_CHARS}")
        # An amendment rides with work.
        if paths <= {own_path, PLAN} | VIEWS:
            faults.append("a text-only change of a task is a publication")
        if faults:
            return Result("refused", faults=faults)
        issue = row.get("issue")
        return Result("amendment", path=own_path, issue=issue if isinstance(issue, int) else None,
                      acceptance=removed_acceptance(base_text, head_text) if base_data is not None else [])
    except Refused as error:
        return Result("refused", faults=[str(error)])
    except (UnicodeDecodeError, OSError, subprocess.TimeoutExpired, ValueError) as error:
        return Result("refused", faults=[f"cannot read the change: {error}"])


def resolve(git, rev):
    """The full commit SHA of a revision given by hand (`range` accepts names such as origin/main or HEAD)."""
    if not re.fullmatch(r"[A-Za-z0-9._/^~][A-Za-z0-9._/^~-]{0,199}", rev or ""):
        raise Refused(f"unsafe revision argument: {rev!r}")
    sha = git(["rev-parse", "--verify", "--quiet", "--end-of-options", rev + "^{commit}"]).decode().strip()
    if not SHA.fullmatch(sha):
        raise Refused(f"not a commit: {rev}")
    return sha


def github_range(env, git):
    """(base, head) of the pull_request merge checkout: HEAD^1 and HEAD^2."""
    parents = git(["rev-list", "--parents", "-n1", "HEAD"]).decode().split()
    if len(parents) != 3 or not all(SHA.fullmatch(sha) for sha in parents):
        raise Refused("HEAD is not the two-parent merge of a pull_request checkout")
    return parents[1], parents[2]


def main(argv, env=None, out=print, git=subprocess_git):
    env = os.environ if env is None else env
    if len(argv) == 4 and argv[0] == "range":
        try:
            base, head = (resolve(git, rev) for rev in argv[1:3])
        except (Refused, OSError, subprocess.TimeoutExpired) as error:
            result = Result("refused", faults=[str(error)])
        else:
            result = check(git, base, head, argv[3])
    elif len(argv) == 1 and argv[0] == "github":
        if env.get("GITHUB_EVENT_NAME") != "pull_request":
            out("ELZOO TASK AMENDMENT: none")
            return 0
        try:
            base, head = github_range(env, git)
        except (Refused, OSError, subprocess.TimeoutExpired) as error:
            result = Result("refused", faults=[str(error)])
        else:
            result = check(git, base, head, env.get("GITHUB_HEAD_REF", ""))
    else:
        print(__doc__, file=sys.stderr)
        return 2
    for line in result.lines():
        out(line)
    return 1 if result.kind == "refused" else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
