#!/usr/bin/env python3
"""ELZ-544: a task pull request may amend its own task text, and nothing else of the published plan.

A pull request whose branch is `task/ELZ-NNN` (three digits, or more without a leading zero) may change, among the
published task texts, only its own task file (the one file that the base's job row of ELZ-NNN names in `paths`), and in
`docs/plans/release-plan.json` only its own row's `issue_body_sha256`; every other `jobs` row keeps its value (canonical
JSON) and its place. The coordinator one-PR path of AGENTS.md section 1 may add a new file `tasks/ELZ-NNN-<slug>.md`
(absent at the base and the merge base, line 1 `# ` and the row's title) with a new row whose issue is a positive
integer that no other row has.

The own task file is UTF-8 with `\n` line breaks and no control character other than tab. Its Dependencies line is
strict and positional: exactly one line matches check-roadmap.py's pattern, it reads `- Dependencies: none` or
`- Dependencies: ELZ-NNN, ELZ-NNN`, names the row's dependencies in order, and it and every line above it are
byte-equal to the base. A second line that reads as a Dependencies line to a person is refused (`reads_as_dependencies`).
When the own file or row changed, `issue_body_sha256` is the SHA-256 of the head file's bytes, and the file is at most
65,536 characters. A change of only the own task file, the plan file and the generated views is a publication and is
refused. Each visible line of the `## Acceptance` section, and each visible line that contains "negative control", that
the head removes or changes is printed for the queue (a line put inside an HTML comment or a code fence counts as
removed), as is an added Acceptance line that opens or closes an HTML comment or a details block.

A branch that starts with `task/` and does not match is refused; a pull request from any other branch is outside this
check (a publication or another coordinator pull request).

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
import html
import json
import os
import re
import subprocess
import sys
import unicodedata

sys.dont_write_bytecode = True

PLAN = "docs/plans/release-plan.json"
VIEWS = {"docs/plans/views.md", "docs/plans/dependencies.mmd"}
# The queue's pattern too (scripts/merge-queue.py, TASK_BRANCH): three digits, or more without a leading zero, so a
# padded ID (ELZ-0101) cannot stand for another task's. A branch that starts with task/ and does not match is refused.
BRANCH = re.compile(r"task/(ELZ-(?:[0-9]{3}|[1-9][0-9]{3,}))")
# The machine truth of the Dependencies line (pre-review pass 2, decision of the coordinator): exactly one line of the
# task file matches check-roadmap.py's own pattern (`dependencies()`: `^- Dependencies: (.+)$`, first match), and that
# line has the strict ASCII form below, is byte-equal to the base's and names the row's `dependencies` in order. A line
# that only looks like it has no machine effect.
ROADMAP_DEPENDENCIES = re.compile(r"^- Dependencies: (.+)$")
STRICT_DEPENDENCIES = re.compile(r"- Dependencies: (?:none|ELZ-[0-9]+(?:, ELZ-[0-9]+)*)")
# Pre-review B2: the text of the own task file is read at one boundary. Line terminators other than "\n" (every one
# that str.splitlines knows) and control characters are refused, so every reader (check-roadmap.py's read_text,
# CommonMark, GitHub) sees the same lines.
LINE_TERMINATORS = set("\r\x0b\x0c\x1c\x1d\x1e\x85\u2028\u2029")
# A second line of defence for a human reader (`reads_as_dependencies`, the coordinator's rule B after the third
# pre-review): a label of twelve letters that reads `dependencies` (at least eight ASCII letters equal at their places,
# case-insensitively, every other place a non-ASCII letter), or of ten that reads `dependency` (at least seven), then
# optional whitespace (a space separator or a tab) and a colon or a character that renders as one.
LABELS = (("dependencies", 8), ("dependency", 7))
COLONS = {":", "\uff1a", "\u2236", "\ua789", "\ufe55", "\ufe13", "\u02d0", "\u0589"}  # fullwidth, ratio, modifier
# letter colon, small form, presentation form (vertical), modifier letter triangular colon, Armenian full stop
LEAD_MARKUP = set("#>|*_~")
EMPHASIS = set("*_~")
TAG = re.compile(r"<[^<>]*>")
LINK_TARGET = re.compile(r"\]\([^()]*\)")
NUMBERED = re.compile(r"[0-9]+[.)]")
# Fenced code and raw HTML (coordinator decisions after the Sol review's third and fourth passes): only the simple
# fence form that task files use is read, a line of three or more backticks at column 0 (an info string allowed, with
# no backtick in it), closed by a line of the same backticks and nothing else. Any other fence-like line anywhere in the
# file (indented, after a tab, a list marker or a quote marker, tildes, a closing line with anything after it, a
# fence-like line inside a fence or inside an HTML comment), a fence left open, and any line outside a fence whose text
# starts with `<` after its indent and container markers (an HTML block, such as <pre>, would put this reader out of
# step with the rendered issue) refuse the file: a hand-written CommonMark reader keeps missing cases, and refusing is
# the only reading under which nothing can hide a change. The markers are found by linear scans, never by a regex
# that can backtrack.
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

    def __init__(self, kind, path=None, issue=None, acceptance=(), faults=(), job=None, new_row=False, title=None,
                 digest=None):
        self.kind, self.path, self.issue, self.job = kind, path, issue, job
        # The one-PR path: the row is new; the queue then checks the live issue before the merge and never sets it.
        self.new_row, self.title, self.digest = new_row, title, digest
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
    def unique_keys(pairs):
        keys = [key for key, _value in pairs]
        if len(set(keys)) != len(keys):
            raise ValueError("duplicate key " + repr(sorted(k for k in keys if keys.count(k) > 1)[0]))
        return dict(pairs)

    try:
        plan = json.loads(data.decode("utf-8"), object_pairs_hook=unique_keys)
        rows = plan["jobs"]
        ids = [row["id"] for row in rows]
    except (ValueError, KeyError, TypeError) as error:
        raise Refused(f"{PLAN} is unreadable at {rev[:12]}: {error}") from error
    if len(set(ids)) != len(ids):
        raise Refused(f"{PLAN} has a duplicate job ID at {rev[:12]}")
    return ids, {row["id"]: row for row in rows}


def fold(line):
    """The comparison form of one line: NFKC, without format characters (Cf) and combining marks (Mn), casefolded."""
    text = unicodedata.normalize("NFKC", line)
    text = "".join(c for c in unicodedata.normalize("NFD", text) if unicodedata.category(c) not in ("Cf", "Mn"))
    return text.casefold()


def reads_as_dependencies(line):
    """True when a line would read as a Dependencies line to a person (rule B). First what the renderer turns into
    plain text: character references decoded, HTML tags, link targets, brackets and backslashes removed; then NFKC,
    without format characters (Cf) and combining marks (Mn). Then leading markup (`# > | * _ ~`), list markers (any
    character that is not a letter or digit, or a number with `.` or `)`) and whitespace are removed, and emphasis
    characters anywhere. A line that starts with a code span does not count. A line with no leading marker counts only
    when its first letter is a capital or non-ASCII, so that wrapped prose ("New external\ndependencies: none.") does
    not. The rest must start with a label of `LABELS`, then optional whitespace, then a colon of `COLONS`."""
    text = LINK_TARGET.sub("", TAG.sub("", html.unescape(line))).replace("\\", "").replace("[", "").replace("]", "")
    text = unicodedata.normalize("NFKC", text)
    text = "".join(c for c in unicodedata.normalize("NFD", text) if unicodedata.category(c) not in ("Cf", "Mn"))
    rest, marked = text, False
    while rest:
        if rest[0] == "`":
            return False                # a code span renders as code, not as a label
        number = NUMBERED.match(rest)
        if number:
            rest, marked = rest[number.end():], True
        elif not unicodedata.category(rest[0]).startswith(("L", "N")):
            marked = marked or not rest[0].isspace()
            rest = rest[1:]
        else:
            break
    rest = "".join(c for c in rest if c not in EMPHASIS)
    if not rest or (not marked and not (rest[0].isupper() or not rest[0].isascii())):
        return False
    for word, least in LABELS:
        label = rest[:len(word)]
        if len(label) < len(word):
            continue
        equal = sum(c.isascii() and c.lower() == letter for c, letter in zip(label, word))
        if equal < least or not all(c.lower() == letter if c.isascii() else unicodedata.category(c).startswith("L")
                                    for c, letter in zip(label, word)):
            continue
        after = rest[len(word):]
        while after and (after[0] == "\t" or unicodedata.category(after[0]) == "Zs"):
            after = after[1:]
        if after[:1] in COLONS:
            return True
    return False


def text_faults(path, text):
    """Each line terminator other than "\\n" and each control character other than tab, with its line number."""
    faults = []
    for number, line in enumerate(text.split("\n"), start=1):
        for char in line:
            if char in LINE_TERMINATORS or (unicodedata.category(char) == "Cc" and char != "\t"):
                faults.append(f"{path} line {number}: character U+{ord(char):04X} is not allowed")
                break
    return faults


def dependency_lines(text):
    """The lines that read as a Dependencies line, counted over every line break that any reader may honour
    (str.splitlines), so that a refused terminator cannot hide a second line from this count either."""
    return [line for line in text.splitlines() if reads_as_dependencies(line)]


def roadmap_dependency_lines(text):
    """(index, line) of each line that check-roadmap.py's pattern matches, over the lines of `text` split on "\\n"."""
    return [(i, line) for i, line in enumerate(text.split("\n")) if ROADMAP_DEPENDENCIES.match(line)]


def canonical(value):
    """Pre-review note 12: rows compare as canonical JSON, so 901 and 901.0, or 1 and true, differ."""
    return json.dumps(value, sort_keys=True, ensure_ascii=False)


def container_end(line):
    """The index after the line's leading spaces, tabs, quote markers and list markers (`-`, `+`, `*`, or 1 to 9 ASCII
    digits and `.` or `)`, each followed by a space or a tab). Each character is read at most twice."""
    i, n = 0, len(line)
    while i < n:
        c = line[i]
        if c in " \t>":
            i += 1
        elif c in "-+*" and i + 1 < n and line[i + 1] in " \t":
            i += 2
        elif c in "0123456789":
            j = i
            while j < n and j - i < 9 and line[j] in "0123456789":
                j += 1
            if j + 1 < n and line[j] in ".)" and line[j + 1] in " \t":
                i = j + 2
            else:
                break
        else:
            break
    return i


def fence_like(line):
    """Whether the line's text, after its indent and container markers, starts with three backticks or tildes."""
    i = container_end(line)
    return line.startswith("```", i) or line.startswith("~~~", i)


def html_like(line):
    """Whether the line's text, after its indent and container markers, starts with `<`."""
    i = container_end(line)
    return i < len(line) and line[i] == "<"


def simple_opening(line):
    """The backticks of a simple opening fence (three or more at column 0, then no backtick), or None."""
    n = 0
    while n < len(line) and line[n] == "`":
        n += 1
    return line[:n] if n >= 3 and "`" not in line[n:] else None


def code_spans(line):
    """The code spans of one line, as (start, end) ranges, and whether a backtick run on it has no closing run of the
    same length on the line. One pass collects the backtick runs; each opening run is matched to the next run of the
    same length through a per-length cursor that only moves forward, so the line is read in linear time."""
    runs, i, n = [], 0, len(line)
    while i < n:
        if line[i] == "`":
            j = i
            while j < n and line[j] == "`":
                j += 1
            runs.append((i, j))
            i = j
        else:
            i += 1
    by_length, cursor = {}, {}
    for index, (start, end) in enumerate(runs):
        by_length.setdefault(end - start, []).append(index)
    spans, unmatched, index = [], False, 0
    while index < len(runs):
        length = runs[index][1] - runs[index][0]
        same, position = by_length[length], cursor.get(length, 0)
        while position < len(same) and same[position] <= index:
            position += 1
        cursor[length] = position
        if position < len(same):
            closing = same[position]
            spans.append((runs[index][0], runs[closing][1]))
            index = closing + 1
        else:
            unmatched, index = True, index + 1
    return spans, unmatched


def outside_code(line):
    """The line with the text of its code spans replaced by spaces, and whether a backtick run on it is unmatched."""
    spans, unmatched = code_spans(line)
    if not spans:
        return line, unmatched
    parts, position = [], 0
    for start, end in spans:
        parts.append(line[position:start])
        parts.append(" " * (end - start))
        position = end
    parts.append(line[position:])
    return "".join(parts), unmatched


def hides(line):
    """Whether a line opens or closes an HTML comment or a details or summary element (pre-review note 2). A linear
    scan: after each `<`, optional whitespace, an optional `/`, optional whitespace, then the element name."""
    # Devin review of 1ffcc206: a marker inside a code span is literal text.
    lower = outside_code(line)[0].lower()
    if "<!--" in lower or "-->" in lower:
        return True
    i, n = lower.find("<"), len(lower)
    while i >= 0:
        j = i + 1
        while j < n and lower[j].isspace():
            j += 1
        if j < n and lower[j] == "/":
            j += 1
            while j < n and lower[j].isspace():
                j += 1
        for name in ("details", "summary"):
            end = j + len(name)
            if lower.startswith(name, j) and (end == n or not (lower[end].isalnum() or lower[end] == "_")):
                return True
        i = lower.find("<", i + 1)
    return False


def visible(text, label="the task file"):
    """See `read`: the visible text."""
    return "\n".join(read(text, label)[0])


def read(text, label="the task file"):
    """The text as a reader of the rendered issue sees it: HTML comments removed, and lines inside fenced code blocks
    replaced by blank lines, so that a commented-out or fenced acceptance line counts as removed (pre-review B7). Only
    the simple fence form is read, and no raw HTML line (see `container_end`); any other fence-like line, and any line
    outside a fence that starts with `<`, raises Refused, naming the line."""
    def refuse(number, line, why, rule="use only a line of three or more backticks at column 0, closed by the same "
               "backticks alone"):
        raise Refused(f"{label}: line {number}: {why}: {line[:80]!r}; {rule}")

    out, fenced, fence, opened, comment, open_span = [], set(), None, 0, False, False
    for number, line in enumerate(text.split("\n"), 1):
        like = fence_like(line)
        if fence is not None:
            if like:
                if line != fence:
                    refuse(number, line, "a fence-like line inside a fence that is not its closing line")
                fence = None
            fenced.add(number - 1)
            out.append("")
            continue
        if like:
            if comment:
                refuse(number, line, "a fence-like line inside an HTML comment")
            fence, opened = simple_opening(line), number
            if fence is None:
                refuse(number, line, "a fence other than backticks at column 0")
            fenced.add(number - 1)
            open_span = False
            out.append("")
            continue
        if html_like(line):
            refuse(number, line, "a line that starts with raw HTML",
                   "start no line with `<` (reflow it, or put the text in backticks within a line)")
        # Devin review of 1ffcc206: a comment marker inside a code span is literal text. A code span that does not
        # close on its line may close on a later line of the paragraph, so a comment marker on such a line, or on a
        # later line of the same paragraph, refuses the file (fail closed).
        if not line.strip():
            open_span = False
        scan, unmatched = (line, False) if comment else outside_code(line)
        if not comment and (unmatched or open_span) and ("<!--" in line or "-->" in line):
            refuse(number, line, "an HTML comment marker on a line where a code span may be open",
                   "close every code span on its own line, or write the marker in a closed code span")
        open_span = open_span or unmatched
        shown, position = [], 0
        while position <= len(line):
            if comment:
                end = scan.find("-->", position)
                if end < 0:
                    break
                comment, position = False, end + 3
                scan = outside_code(line[position:])[0].rjust(len(line))  # code spans after the comment
            else:
                start = scan.find("<!--", position)
                if start < 0:
                    shown.append(line[position:])
                    break
                shown.append(line[position:start])
                comment, position = True, start + 4
                scan = line
        out.append("".join(shown))
    if fence is not None:
        raise Refused(f"{label}: line {opened}: the fence opened with {fence} is not closed; close it with the same "
                      "backticks alone")
    return out, fenced


def acceptance_lines(text, label="the task file"):
    """The visible lines of the `## Acceptance` section and every visible line that contains "negative control";
    blank lines left out."""
    found, inside = [], False
    for line in visible(text, label).split("\n"):
        if ACCEPTANCE.match(line):
            inside = True
            continue
        if HEADING.match(line):
            inside = False
        if line.strip() and (inside or "negative control" in line.lower()):
            found.append(line)
    return found


def removed_acceptance(base_text, head_text, label="the task file"):
    """The base's acceptance lines that the head removes or changes, in base order (an added line is not one), then
    each added acceptance line that hides or folds text (an HTML comment or a details block)."""
    left = Counter(acceptance_lines(head_text, label))
    gone = []
    for line in acceptance_lines(base_text, "the base's " + label):
        if left[line]:
            left[line] -= 1
        else:
            gone.append(line)
    before = Counter(line for line in raw_section(base_text))
    for line in raw_section(head_text):
        if before[line]:
            before[line] -= 1
        elif hides(fold(line)) and line not in gone:
            gone.append(line)
    return gone


def raw_section(text, label="the task file"):
    """The lines of the `## Acceptance` section as written, comments included; fence lines are left out (Devin review
    of 1ffcc206: markup in a code example is literal)."""
    fenced = read(text, label)[1]
    found, inside = [], False
    for index, line in enumerate(text.split("\n")):
        if index in fenced:
            continue
        if ACCEPTANCE.match(line):
            inside = True
            continue
        if HEADING.match(line):
            inside = False
        if inside and line.strip():
            found.append(line)
    return found


def check(git, base, head, branch):
    """The verdict for the change of `head` since the merge base of `base` and `head`, on `branch`."""
    match = BRANCH.fullmatch(branch or "")
    if not match and (branch or "").startswith("task/"):
        return Result("refused", faults=[f"a branch under task/ must be task/ELZ-NNN (no leading zero beyond three "
                                         f"digits): {branch}"])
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
        new_row = own not in mb_rows and main_row is None
        one_pr_faults = []
        if main_row is not None:
            if not (isinstance(main_row.get("paths"), list) and len(main_row["paths"]) == 1):
                raise Refused(f"{own}: the base's job row does not name one task file")
            own_path = main_row["paths"][0]
        elif own in mb_rows:
            raise Refused(f"{own}: the merge base has its job row and the base has not")
        elif own in head_rows and isinstance(head_rows[own].get("paths"), list) and len(head_rows[own]["paths"]) == 1:
            # Pre-review B1: the coordinator one-PR path may only add a new file under its own ID, and a new row
            # with an issue of its own.
            own_path = head_rows[own]["paths"][0]
            if not (isinstance(own_path, str) and re.fullmatch(rf"tasks/{own}-[A-Za-z0-9][A-Za-z0-9._-]*\.md", own_path)):
                one_pr_faults.append(f"the one-PR path may only add tasks/{own}-<slug>.md, not {own_path}")
            elif any(blob(git, rev, own_path) is not None for rev in dict.fromkeys((merge_base, base))):
                one_pr_faults.append(f"the one-PR path may only add a new file: {own_path} exists at the base")
            issue = head_rows[own].get("issue")
            if type(issue) is not int or issue <= 0:
                one_pr_faults.append(f"{own}: the new row's issue must be a positive integer, not {issue!r}")
            taken = [key for key, r in list(base_rows.items()) + list(mb_rows.items())
                     if type(r.get("issue")) is int and r.get("issue") == issue]
            if taken:
                one_pr_faults.append(f"{own}: the new row's issue #{issue} is the issue of {taken[0]}")
            if one_pr_faults:
                own_path = None        # then the file it names is another task's file below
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
            if key in head_rows and canonical(head_rows[key]) != canonical(mb_rows[key]):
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
                if canonical(before) != canonical(after):
                    fields = sorted(k for k in set(before) | set(after)
                                    if canonical(before.get(k)) != canonical(after.get(k)))
                    faults.append(f"its own job row changed in a field other than issue_body_sha256: {', '.join(fields)}")
        if one_pr_faults:
            return Result("refused", faults=one_pr_faults + faults)
        own_file_changed = own_path is not None and any(entry[3] == own_path for entry in task_entries)
        own_row_changed = own in head_rows and canonical(head_rows[own]) != canonical(mb_rows.get(own))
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
        # What text may change: one boundary for the text (pre-review B2), then the strict, positional Dependencies
        # line (pre-review pass 2), then the second line of defence for a human reader.
        faults.extend(text_faults(own_path, head_text))
        row = head_rows.get(own)
        found = roadmap_dependency_lines(head_text)
        if len(found) != 1:
            faults.append(f"{own_path} must have exactly one line that check-roadmap.py reads as its Dependencies "
                          f"line, has {len(found)}")
        else:
            index, line = found[0]
            if not STRICT_DEPENDENCIES.fullmatch(line):
                faults.append(f"{own_path}: the Dependencies line must read '- Dependencies: none' or "
                              f"'- Dependencies: ELZ-NNN, ELZ-NNN': {line}")
            elif row is not None and re.findall(r"ELZ-[0-9]+", line) != row.get("dependencies"):
                faults.append(f"{own_path}: the Dependencies line does not name the row's dependencies in order: {line}")
            if base_data is not None:
                base_found = roadmap_dependency_lines(base_text)
                if len(base_found) != 1:
                    faults.append(f"the base's {own_path} has no single Dependencies line")
                else:
                    base_index, base_line = base_found[0]
                    head_lines, base_lines = head_data.split(b"\n"), base_data.split(b"\n")
                    if head_lines[0] != base_lines[0]:
                        faults.append(f"its own title line changed: {own_path}")
                    if line != base_line:
                        faults.append(f"its own - Dependencies: line changed: {line}")
                    elif head_lines[:index + 1] != base_lines[:base_index + 1]:
                        faults.append(f"its own lines from the title to the Dependencies line changed or moved: "
                                      f"{own_path}")
            elif row is not None and head_text.split("\n", 1)[0] != "# " + str(row.get("title")):
                faults.append(f"{own_path}: line 1 must be '# ' and the row's title")
        readers = dependency_lines(head_text)
        if len(readers) > 1:
            faults.append(f"{own_path} must have exactly one - Dependencies: line, has {len(readers)} lines that "
                          f"read as one: {readers[1]}")
        # Only the simple fence form; any other fence-like line refuses (the coordinator's decision, Sol third pass).
        try:
            visible(head_text, own_path)
        except Refused as error:
            faults.append(str(error))
        # The hash matches.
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
        return Result("amendment", path=own_path, issue=issue if type(issue) is int else None, job=own,
                      new_row=new_row, title=row.get("title"), digest=digest,
                      acceptance=removed_acceptance(base_text, head_text, own_path) if base_data is not None else [])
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
