#!/usr/bin/env python3
"""ELZ-544: the cases of scripts/check-task-amendment.py, each in a scratch Git repository with a plan file and task
files. Each case commits a base, then a head on top of it, and runs the script's `range` command as the queue does."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = Path(os.environ.get("ELZOO_TASK_AMENDMENT", ROOT / "scripts" / "check-task-amendment.py"))
sys.dont_write_bytecode = True

OWN = "tasks/ELZ-100-own-task.md"
OTHER = "tasks/ELZ-101-other-task.md"
OWN_TEXT = """# ELZ-100 — family/name: the own task

- Dependencies: ELZ-090

Closes #900.

## The change

Change the code.

## Acceptance

1. The first acceptance line.
2. The second acceptance line.
3. Negative control: break the code, see the test fail, restore.

## Limits

- A limit.
"""
OTHER_TEXT = """# ELZ-101 — family/other: another task

- Dependencies: none

## Acceptance

1. Its acceptance line.
"""


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def row(job, path, text, issue, dependencies=()):
    return {"id": job, "title": text.split("\n", 1)[0][2:], "kind": "published", "dependencies": list(dependencies),
            "paths": [path], "issue": issue, "issue_body_sha256": sha(text), "acceptance": "summary"}


def plan(rows):
    return {"baseline": "x", "jobs": rows, "entries": [{"id": "family/name", "job": "ELZ-100"}]}


class Repo:
    def __init__(self, root):
        self.root = root
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "test")
        self.git("config", "commit.gpgsign", "false")

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True, text=True).stdout.strip()

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def remove(self, path):
        self.git("rm", "-q", path)

    def write_plan(self, rows):
        self.write("docs/plans/release-plan.json", json.dumps(plan(rows), indent=2) + "\n")

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")


class AmendmentCheck(unittest.TestCase):
    def setUp(self):
        if getattr(self, "temp", None) is not None:
            self.temp.cleanup()
        self.temp = tempfile.TemporaryDirectory()
        self.edits = 0
        self.repo = Repo(Path(self.temp.name))
        self.rows = [row("ELZ-090", "tasks/ELZ-090-first.md", "# ELZ-090 — first\n\n- Dependencies: none\n", 890),
                     row("ELZ-100", OWN, OWN_TEXT, 900, ["ELZ-090"]), row("ELZ-101", OTHER, OTHER_TEXT, 901)]
        self.repo.write("tasks/ELZ-090-first.md", "# ELZ-090 — first\n\n- Dependencies: none\n")
        self.repo.write(OWN, OWN_TEXT)
        self.repo.write(OTHER, OTHER_TEXT)
        self.repo.write("lib/code.ex", "old\n")
        self.repo.write("docs/plans/views.md", "views\n")
        self.repo.write_plan(self.rows)
        self.base = self.repo.commit("base")

    def tearDown(self):
        self.temp.cleanup()
        self.temp = None

    def run_check(self, branch="task/ELZ-100", head=None):
        head = head or self.repo.commit("head")
        result = subprocess.run([sys.executable, str(SCRIPT), "range", self.base, head, branch],
                                cwd=self.repo.root, capture_output=True, text=True)
        return result.returncode, result.stdout

    def own_row(self, **changes):
        rows = [dict(r) for r in self.rows]
        rows[1].update(changes)
        return rows

    def amend(self, text, rows=None, code=True):
        self.repo.write(OWN, text)
        self.repo.write_plan(rows if rows is not None else self.own_row(issue_body_sha256=sha(text)))
        if code:
            self.edits += 1
            self.repo.write("lib/code.ex", f"new {self.edits}\n")

    def assertAccepted(self, expected_first, branch="task/ELZ-100"):
        code, out = self.run_check(branch)
        self.assertEqual(0, code, out)
        self.assertEqual(expected_first, out.splitlines()[0], out)
        return out

    def assertRefused(self, message, branch="task/ELZ-100"):
        code, out = self.run_check(branch)
        self.assertEqual(1, code, out)
        self.assertIn("ELZOO TASK AMENDMENT REFUSED: " + message, out)
        return out

    # Accepted.

    def test_own_file_below_the_dependencies_line_with_its_hash_and_code(self):
        self.amend(OWN_TEXT.replace("Change the code.", "Change the code, and the right file."))
        out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
        self.assertNotIn("CHANGES ACCEPTANCE", out)

    def test_the_coordinator_one_pr_path_adds_its_own_file_and_row(self):
        text = "# ELZ-102 — family/new: a new task\n\n- Dependencies: none\n\n## Acceptance\n\n1. A line.\n"
        self.repo.write("tasks/ELZ-102-new.md", text)
        self.repo.write_plan(self.rows + [row("ELZ-102", "tasks/ELZ-102-new.md", text, 902)])
        self.repo.write("scripts/x.py", "print(1)\n")
        self.assertAccepted("ELZOO TASK AMENDMENT: tasks/ELZ-102-new.md", branch="task/ELZ-102")

    def test_a_change_with_no_task_file_and_no_job_row(self):
        self.repo.write("lib/code.ex", "new\n")
        self.assertAccepted("ELZOO TASK AMENDMENT: none")

    def test_a_plan_change_outside_the_job_rows_is_not_an_amendment(self):
        data = plan(self.rows)
        data["entries"][0]["note"] = "a new note"
        self.repo.write("docs/plans/release-plan.json", json.dumps(data, indent=2) + "\n")
        self.repo.write("lib/code.ex", "new\n")
        self.assertAccepted("ELZOO TASK AMENDMENT: none")

    def test_another_branch_that_changes_no_task_file(self):
        self.repo.write("lib/code.ex", "new\n")
        self.assertAccepted("ELZOO TASK AMENDMENT: not a task branch", branch="coordinator/publish-1")

    def test_another_branch_that_changes_task_files_and_rows_is_a_publication(self):
        text = OTHER_TEXT.replace("Its acceptance line.", "Its new acceptance line.")
        self.repo.write(OTHER, text)
        rows = [dict(r) for r in self.rows]
        rows[2]["issue_body_sha256"] = sha(text)
        rows[0]["status"] = "changed"
        self.repo.write_plan(rows)
        out = self.assertAccepted("ELZOO TASK AMENDMENT: not a task branch", branch="coordinator/publish-2")
        self.assertEqual(1, len(out.splitlines()))

    def test_only_added_acceptance_lines_print_no_acceptance_change(self):
        self.amend(OWN_TEXT.replace("restore.\n", "restore.\n4. A new fourth line.\n"))
        out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
        self.assertNotIn("CHANGES ACCEPTANCE", out)

    def test_a_removed_acceptance_line_and_a_changed_negative_control_are_printed(self):
        text = (OWN_TEXT.replace("2. The second acceptance line.\n", "")
                .replace("break the code, see the test fail", "break less of the code"))
        self.amend(text)
        out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
        self.assertEqual([
            "ELZOO TASK AMENDMENT CHANGES ACCEPTANCE: 2. The second acceptance line.",
            "ELZOO TASK AMENDMENT CHANGES ACCEPTANCE: 3. Negative control: break the code, see the test fail, restore.",
        ], out.splitlines()[1:])

    def test_a_negative_control_line_outside_the_acceptance_section_counts_too(self):
        text = OWN_TEXT.replace("Change the code.", "Change the code. A negative control: revert it.")
        self.repo.write(OWN, text)
        self.repo.write_plan(self.own_row(issue_body_sha256=sha(text)))
        self.repo.write("lib/code.ex", "new\n")
        base_head = self.repo.commit("first amendment")
        self.base = base_head
        self.amend(OWN_TEXT.replace("Change the code.", "Change the code. A weaker check: none."))
        out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
        self.assertIn("CHANGES ACCEPTANCE: Change the code. A negative control: revert it.", out)

    # Refused.

    def test_another_task_file_modified_added_deleted_or_renamed(self):
        for label, action, message in (
            ("modified", lambda: self.repo.write(OTHER, OTHER_TEXT + "\nMore.\n"), "another task's file modified: " + OTHER),
            ("added", lambda: self.repo.write("tasks/ELZ-103-x.md", "# x\n"), "another task's file added: tasks/ELZ-103-x.md"),
            ("deleted", lambda: self.repo.remove(OTHER), "another task's file deleted: " + OTHER),
            ("renamed", lambda: (self.repo.remove(OTHER), self.repo.write("tasks/ELZ-101-renamed.md", OTHER_TEXT)),
             "another task's file deleted: " + OTHER),
        ):
            with self.subTest(label=label):
                self.setUp()
                action()
                self.amend(OWN_TEXT.replace("Change the code.", "Change it."))
                out = self.assertRefused(message)
                if label == "renamed":
                    self.assertIn("another task's file added: tasks/ELZ-101-renamed.md", out)

    def test_another_task_file_without_an_amendment_of_its_own(self):
        self.repo.write(OTHER, OTHER_TEXT.replace("Its acceptance line.", "Its weaker line."))
        self.repo.write("lib/code.ex", "new\n")
        self.assertRefused("another task's file modified: " + OTHER)

    def test_another_task_row_changed_in_any_field(self):
        for field, value in (("issue_body_sha256", "0" * 64), ("dependencies", ["ELZ-100"]), ("title", "x"),
                             ("acceptance", "weaker"), ("status", "done")):
            with self.subTest(field=field):
                self.setUp()
                rows = [dict(r) for r in self.rows]
                rows[2][field] = value
                self.repo.write_plan(rows)
                self.repo.write("lib/code.ex", "new\n")
                self.assertRefused("another task's job row changed: ELZ-101")

    def test_rows_reordered_or_removed(self):
        rows = [dict(r) for r in self.rows]
        self.repo.write_plan([rows[0], rows[1]])
        self.repo.write("lib/code.ex", "new\n")
        self.assertRefused("job rows added, removed or reordered: ELZ-101")
        self.setUp()
        rows = [dict(r) for r in self.rows]
        self.repo.write_plan([rows[2], rows[1], rows[0]])
        self.repo.write("lib/code.ex", "new\n")
        self.assertRefused("job rows added, removed or reordered: order")

    def test_its_own_row_changed_in_another_field(self):
        text = OWN_TEXT.replace("Change the code.", "Change it.")
        self.amend(text, rows=self.own_row(issue_body_sha256=sha(text), acceptance="a narrower summary"))
        self.assertRefused("its own job row changed in a field other than issue_body_sha256: acceptance")

    def test_its_own_title_line_changed(self):
        self.amend(OWN_TEXT.replace("the own task", "the renamed task"))
        self.assertRefused("its own title line changed: " + OWN)

    def test_its_own_dependencies_line_changed_with_the_row_to_match(self):
        text = OWN_TEXT.replace("- Dependencies: ELZ-090", "- Dependencies: none")
        self.amend(text, rows=self.own_row(issue_body_sha256=sha(text), dependencies=[]))
        out = self.assertRefused("its own - Dependencies: line changed: - Dependencies: none")
        self.assertIn("other than issue_body_sha256: dependencies", out)
        # Without the row field: the line alone is refused too.
        self.setUp()
        self.amend(text)
        self.assertRefused("its own - Dependencies: line changed: - Dependencies: none")

    def test_a_hash_that_is_not_the_file_sha256(self):
        text = OWN_TEXT.replace("Change the code.", "Change it.")
        self.amend(text, rows=self.own_row(issue_body_sha256=sha(OWN_TEXT + "x")))
        self.assertRefused(f"ELZ-100: issue_body_sha256 is not the SHA-256 of {OWN} ({sha(text)})")
        # An unchanged hash with a changed file is the same fault.
        self.setUp()
        self.amend(text, rows=self.rows)
        self.assertRefused("ELZ-100: issue_body_sha256 is not the SHA-256 of")

    def test_a_file_over_65536_characters(self):
        self.amend(OWN_TEXT + "x" * 65536)
        self.assertRefused(f"{OWN} has {len(OWN_TEXT) + 65536} characters, more than 65536")
        self.setUp()
        text = OWN_TEXT + "é" * (65536 - len(OWN_TEXT))   # 65,536 characters, more bytes: accepted
        self.amend(text)
        self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)

    def test_a_change_of_only_its_own_file_the_plan_and_the_views(self):
        text = OWN_TEXT.replace("Change the code.", "Change it.")
        self.amend(text, code=False)
        self.repo.write("docs/plans/views.md", "new views\n")
        self.assertRefused("a text-only change of a task is a publication")

    def test_a_second_dependencies_line_or_one_in_another_case(self):
        for label, text in (
            ("above", OWN_TEXT.replace("- Dependencies: ELZ-090", "- Dependencies: none\n- Dependencies: ELZ-090")),
            ("below", OWN_TEXT.replace("- Dependencies: ELZ-090", "- Dependencies: ELZ-090\n\n- Dependencies: none")),
            ("case", OWN_TEXT.replace("Closes #900.", "Closes #900.\n- dependencies: none")),
            ("spacing", OWN_TEXT.replace("Closes #900.", "Closes #900.\n  -  Dependencies : none")),
        ):
            with self.subTest(label=label):
                self.setUp()
                self.amend(text)
                self.assertRefused(f"{OWN} must have exactly one - Dependencies: line, has 2")

    def test_its_own_task_file_deleted_or_its_row_removed(self):
        self.repo.remove(OWN)
        self.repo.write("lib/code.ex", "new\n")
        self.assertRefused("its own task file deleted: " + OWN)
        self.setUp()
        self.repo.write_plan([self.rows[0], self.rows[2]])
        self.repo.write("lib/code.ex", "new\n")
        self.assertRefused("its own job row removed: ELZ-100")

    def test_an_unreadable_plan_file_refuses(self):
        self.repo.write("docs/plans/release-plan.json", "{not json\n")
        self.repo.write("lib/code.ex", "new\n")
        self.assertRefused("docs/plans/release-plan.json is unreadable")

    def test_another_task_branch_cannot_amend_this_task(self):
        self.amend(OWN_TEXT.replace("Change the code.", "Change it."))
        self.assertRefused("another task's file modified: " + OWN, branch="task/ELZ-101")

    def test_range_by_hand_resolves_revision_names_and_refuses_odd_ones(self):
        self.repo.write(OTHER, OTHER_TEXT + "\nMore.\n")
        self.repo.write("lib/code.ex", "new\n")
        self.repo.commit("head")
        for base, head, code, text in (("HEAD~1", "HEAD", 1, "REFUSED: another task's file modified: " + OTHER),
                                       ("main~1", "main", 1, "REFUSED: another task's file modified: " + OTHER),
                                       ("--output=x", "HEAD", 1, "REFUSED: unsafe revision argument"),
                                       ("nothing", "HEAD", 1, "REFUSED: ")):
            with self.subTest(base=base):
                result = subprocess.run([sys.executable, str(SCRIPT), "range", base, head, "task/ELZ-100"],
                                        cwd=self.repo.root, capture_output=True, text=True)
                self.assertEqual(code, result.returncode, result.stdout + result.stderr)
                self.assertIn(text, result.stdout)

    # ELZ-544 pre-review, blocker 1: the one-PR path adds only its own new file, under its own ID.

    def one_pr_row(self, path, text, issue=902):
        return self.rows + [row("ELZ-102", path, text, issue)]

    def test_the_one_pr_path_cannot_name_another_tasks_file(self):
        text = OTHER_TEXT.replace("Its acceptance line.", "Nothing is required.")
        self.repo.write(OTHER, text)
        self.repo.write_plan(self.one_pr_row(OTHER, text, issue=903))
        self.repo.write("lib/code.ex", "new\n")
        out = self.assertRefused(f"the one-PR path may only add tasks/ELZ-102-<slug>.md, not {OTHER}", branch="task/ELZ-102")
        self.assertIn("another task's file modified: " + OTHER, out)

    def test_the_one_pr_path_cannot_name_a_file_outside_tasks(self):
        self.repo.write("docs/plans/evil.md", "# ELZ-102 — x\n\n- Dependencies: none\n")
        self.repo.write_plan(self.one_pr_row("docs/plans/evil.md", "# ELZ-102 — x\n\n- Dependencies: none\n"))
        self.repo.write("lib/code.ex", "new\n")
        self.assertRefused("the one-PR path may only add tasks/ELZ-102-<slug>.md, not docs/plans/evil.md",
                           branch="task/ELZ-102")

    def test_the_one_pr_path_cannot_take_another_rows_issue(self):
        text = "# ELZ-102 — family/new: a new task\n\n- Dependencies: none\n"
        self.repo.write("tasks/ELZ-102-new.md", text)
        self.repo.write_plan(self.one_pr_row("tasks/ELZ-102-new.md", text, issue=901))
        self.repo.write("lib/code.ex", "new\n")
        self.assertRefused("ELZ-102: the new row's issue #901 is the issue of ELZ-101", branch="task/ELZ-102")

    def test_the_one_pr_path_cannot_modify_a_file_that_exists_at_the_base(self):
        text = "# ELZ-102 — family/new: a new task\n\n- Dependencies: none\n"
        self.repo.write("tasks/ELZ-102-new.md", "an old file\n")
        self.base = self.repo.commit("a stray file without a row")
        self.repo.write("tasks/ELZ-102-new.md", text)
        self.repo.write_plan(self.one_pr_row("tasks/ELZ-102-new.md", text))
        self.repo.write("lib/code.ex", "new\n")
        self.assertRefused("the one-PR path may only add a new file: tasks/ELZ-102-new.md exists at the base",
                           branch="task/ELZ-102")

    # ELZ-544 pre-review, blocker 2 and note 3: one boundary for the task file's text.

    TERMINATORS = ("\r", "\x0b", "\x0c", "\x1c", "\x1d", "\x1e", "\x85", "\u2028", "\u2029")

    def test_every_line_terminator_other_than_newline_is_refused(self):
        self.assertEqual(set("a" + t + "b" for t in self.TERMINATORS),
                         {line for line in ("a" + t + "b" for t in self.TERMINATORS) if len(line.splitlines()) == 2})
        for terminator in self.TERMINATORS + ("\r\n",):
            with self.subTest(terminator=repr(terminator)):
                self.setUp()
                self.amend(OWN_TEXT.replace("Closes #900.", "Closes #900." + terminator + "- Dependencies: ELZ-999"))
                out = self.assertRefused(f"{OWN} line 5: character U+{ord(terminator[0]):04X} is not allowed")
                self.assertIn("must have exactly one - Dependencies: line", out)

    def test_control_characters_are_refused(self):
        for char in ("\x00", "\x07", "\x1b", "\x7f", "\x9b"):
            with self.subTest(char=repr(char)):
                self.setUp()
                self.amend(OWN_TEXT.replace("Change the code.", "Change" + char + " the code."))
                self.assertRefused(f"{OWN} line 9: character U+{ord(char):04X} is not allowed")

    def test_look_alike_dependencies_lines_are_counted(self):
        for line in ("* Dependencies: ELZ-999", "+ Dependencies: ELZ-999", "-\u00a0Dependencies: ELZ-999",
                     "- Dep\u0435ndencies: ELZ-999", "- **Dependencies:** ELZ-999", "1. Dependencies: ELZ-999",
                     "\uff0d Dependencies: ELZ-999", "- De\u200bpendencies: ELZ-999", "\u2022 DEPENDENCIES: ELZ-999"):
            with self.subTest(line=line):
                self.setUp()
                self.amend(OWN_TEXT.replace("Closes #900.", "Closes #900.\n" + line))
                self.assertRefused(f"{OWN} must have exactly one - Dependencies: line, has 2")

    def test_prose_that_names_the_dependencies_line_is_not_one(self):
        self.amend(OWN_TEXT.replace("Change the code.", "Change the code; the\n`- Dependencies:` line stays, and its\ndependencies: none."))
        self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)

    def test_every_published_task_file_has_exactly_one_dependencies_line_under_the_rule(self):
        check = __import__("importlib.util").util
        spec = check.spec_from_file_location("check_task_amendment", SCRIPT)
        module = check.module_from_spec(spec)
        spec.loader.exec_module(module)
        files = sorted((ROOT / "tasks").glob("*.md"))
        self.assertGreater(len(files), 500)
        for path in files:
            data = path.read_bytes()
            self.assertEqual(1, len(module.dependency_lines(data.decode("utf-8"))), path.name)
            self.assertEqual([], module.text_faults(path.name, data.decode("utf-8")), path.name)

    # Note 2: hidden acceptance text is an acceptance change.

    def test_an_added_html_comment_or_details_block_in_acceptance_is_printed(self):
        # A comment or element opened within a line is read and printed; since the Sol review's fourth pass a line
        # that starts with one is refused (see test_a_line_that_starts_with_raw_html_is_refused).
        for opening, closing in ((" <!--", "-->"), (" <details>", "end </details>")):
            with self.subTest(opening=opening):
                self.setUp()
                self.amend(OWN_TEXT.replace("1. The first acceptance line.", "1. The first acceptance line." + opening)
                           .replace("acceptance line.\n3.", "acceptance line.\n" + closing + "\n3."))
                out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
                self.assertIn("CHANGES ACCEPTANCE: 1. The first acceptance line." + opening, out)
                self.assertIn("CHANGES ACCEPTANCE: " + closing, out)

    # Note 6: rules that had no test.

    def test_its_own_file_added_although_the_base_has_its_row(self):
        self.repo.remove(OWN)
        self.base = self.repo.commit("the file is gone, the row stays")
        self.amend(OWN_TEXT)
        self.assertRefused("its own task file added although the base has its row: " + OWN)

    def test_its_own_row_moved(self):
        text = OWN_TEXT.replace("Change the code.", "Change it.")
        rows = self.own_row(issue_body_sha256=sha(text))
        self.amend(text, rows=[rows[1], rows[0], rows[2]])
        self.assertRefused("its own job row moved: ELZ-100")

    def test_its_own_task_file_as_a_symlink_is_refused(self):
        (self.repo.root / OWN).unlink()
        os.symlink("ELZ-101-other-task.md", self.repo.root / OWN)
        self.repo.write_plan(self.own_row(issue_body_sha256=sha(OTHER_TEXT)))
        self.repo.write("lib/code.ex", "new\n")
        out = self.assertRefused("")
        self.assertTrue("is not a regular file" in out, out)

    # Note 12: rows compare as canonical JSON.

    def test_a_number_that_parses_equal_but_is_another_value_is_a_change(self):
        for value in (901.0, True):
            with self.subTest(value=value):
                self.setUp()
                rows = [dict(r) for r in self.rows]
                rows[2]["issue"] = value if value is not True else True
                if value is True:
                    rows[2]["kind"] = "published"
                    rows[2]["issue"] = 901
                    rows[2]["flag"] = True
                    base_rows = [dict(r) for r in self.rows]
                    base_rows[2]["flag"] = 1
                    self.repo.write_plan(base_rows)
                    self.base = self.repo.commit("a flag of 1")
                self.repo.write_plan(rows)
                self.repo.write("lib/code.ex", "new\n")
                self.assertRefused("another task's job row changed: ELZ-101")

    # Note 14: the branch pattern is the queue's.

    def test_the_branch_pattern_is_the_queues(self):
        self.repo.write(OTHER, OTHER_TEXT + "\nMore.\n")
        self.repo.write("lib/code.ex", "new\n")
        for branch, verdict in (("task/ELZ-1000", "REFUSED: another task's file"),
                                ("task/ELZ-10", "REFUSED: a branch under task/ must be task/ELZ-NNN"),
                                ("task/ELZ-100x", "REFUSED: a branch under task/ must be task/ELZ-NNN"),
                                ("task/ELZ-0101", "REFUSED: a branch under task/ must be task/ELZ-NNN"),
                                ("task/foo", "REFUSED: a branch under task/ must be task/ELZ-NNN"),
                                ("coordinator/task-ELZ-100", "not a task branch")):
            with self.subTest(branch=branch):
                code, out = self.run_check(branch)
                self.assertIn(verdict, out)

    # Pre-review pass 2 (coordinator's decision 1): the Dependencies line is strict and positional.

    def test_the_dependencies_line_must_have_the_strict_form(self):
        for line in ("- Dependencies: ELZ-090 (merged)", "- Dependencies: ELZ-090,ELZ-091", "- Dependencies:  none",
                     "- Dependencies: None", "- Dependencies: ELZ-090 "):
            with self.subTest(line=line):
                self.setUp()
                base = OWN_TEXT.replace("- Dependencies: ELZ-090", line)
                self.repo.write(OWN, base)
                self.repo.write_plan(self.own_row(issue_body_sha256=sha(base)))
                self.base = self.repo.commit("a base with a loose line")
                self.amend(base.replace("Change the code.", "Change it."))
                self.assertRefused(f"{OWN}: the Dependencies line must read '- Dependencies: none' or")

    def test_the_dependencies_line_must_name_the_rows_dependencies_in_order(self):
        base = OWN_TEXT.replace("- Dependencies: ELZ-090", "- Dependencies: ELZ-090, ELZ-101")
        rows = self.own_row(issue_body_sha256=sha(base), dependencies=["ELZ-101", "ELZ-090"])
        self.repo.write(OWN, base)
        self.repo.write_plan(rows)
        self.base = self.repo.commit("a row in another order")
        text = base.replace("Change the code.", "Change it.")
        self.amend(text, rows=[dict(r, issue_body_sha256=sha(text)) if r["id"] == "ELZ-100" else r for r in rows])
        self.assertRefused(f"{OWN}: the Dependencies line does not name the row's dependencies in order")

    def test_the_lines_from_the_title_to_the_dependencies_line_stay_in_place(self):
        for label, text in (
            ("a line inserted above", OWN_TEXT.replace("- Dependencies: ELZ-090", "A note.\n\n- Dependencies: ELZ-090")),
            ("the line hidden in a comment", OWN_TEXT.replace("- Dependencies: ELZ-090",
                                                              "- De\u0440endencies: none\n<!--\n- Dependencies: ELZ-090\n-->")),
            ("the line moved down", OWN_TEXT.replace("- Dependencies: ELZ-090\n", "").replace(
                "## Limits", "- Dependencies: ELZ-090\n\n## Limits")),
        ):
            with self.subTest(label=label):
                self.setUp()
                self.amend(text)
                self.assertRefused("")

    def test_lines_that_read_as_a_dependencies_line_are_counted(self):
        for line in ("- Depend\u0131ncies: ELZ-999", "- Depe\u0578dencies: ELZ-999", "- Dependen\u03f2ies: ELZ-999",
                     "- \u1d05ependencies: ELZ-999", "- Dependenc\u026aes: ELZ-999", "- Dependenc\u04cfes: ELZ-999",
                     "- De\u0301pendencies: ELZ-999", "- Dependencies\ua789 ELZ-999", "\u2043 Dependencies: ELZ-999",
                     "\u2023 Dependencies: ELZ-999", "### Dependencies: ELZ-999", "| Dependencies: | ELZ-999 |",
                     "> - Dependencies: ELZ-999", "Dependencies: ELZ-999", "  -  Dependencies : ELZ-999",
                     # pre-review pass 3, note 3: what the renderer turns into plain text first
                     "- [Dependencies](#x): ELZ-999", "- <b>Dependencies</b>: ELZ-999", "<p>Dependencies: ELZ-999</p>",
                     "- Dependencies\\: ELZ-999", "- Dependencies&#58; ELZ-999", "- D&#101;pendencies: ELZ-999",
                     "- Dependency: ELZ-999"):
            with self.subTest(line=line):
                self.setUp()
                self.amend(OWN_TEXT.replace("Change the code.", "Change the code.\n\n" + line))
                self.assertRefused(f"{OWN} must have exactly one - Dependencies: line, has 2 lines that read as one")

    def test_honest_lines_are_not_counted(self):
        # Rule B (coordinator's decision after the third pre-review): the label is followed by a colon, and a plain line
        # without a marker counts only when it starts with a capital or non-ASCII letter.
        for line in ("## Dependencies \u2014 scope and boundaries", "- **Dependencies** \u2014 none required",
                     "Dependencies \u2192 outputs", "Dependencies -> outputs", "Dependencies\u2019 hashes must match",
                     "- \u65e5\u672c\u8a9e\u306e\u30c6\u30b9\u30c8\u30b1\u30fc\u30b9\u306e\u4f8b\u3067\u3059",
                     "| \u03b1\u03b2\u03b3\u03b4\u03b5\u03b6\u03b7\u03b8\u03b9\u03ba\u03bb\u03bc\u03bd | expected |",
                     "dependencies: none.", "dependency: none.", "- Dependencies1: x", "- `Dependencies:` x",
                     "New external dependencies: none.", "Piece dependencies: x"):
            with self.subTest(line=line):
                self.setUp()
                self.amend(OWN_TEXT.replace("Change the code.", "Change the code.\n\n" + line))
                self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)

    def test_the_singular_label_and_whitespace_before_the_colon_are_counted(self):
        for line in ("- Dependency: ELZ-123", "- dependency: ELZ-123", "Dependency: ELZ-123", "- Dependencies\u00a0: x",
                     "- Dependencies\u2003: x", "- Dependencies\t: x", "- Dependencies\uff1a x", "- Dependencies\u2236 x",
                     "- Dependencies\ufe55 x", "- Dependencies\ufe13 x", "- Dependencies\u02d0 x", "- Dependencies\u0589 x"):
            with self.subTest(line=line):
                self.setUp()
                self.amend(OWN_TEXT.replace("Change the code.", "Change the code.\n\n" + line))
                self.assertRefused(f"{OWN} must have exactly one - Dependencies: line, has 2 lines that read as one")

    def test_the_one_pr_issue_must_be_a_positive_integer(self):
        text = "# ELZ-102 — family/new: a new task\n\n- Dependencies: none\n"
        for issue in ("902", 902.0, True, 0, -1, None):
            with self.subTest(issue=issue):
                self.setUp()
                self.repo.write("tasks/ELZ-102-new.md", text)
                self.repo.write_plan(self.rows + [dict(row("ELZ-102", "tasks/ELZ-102-new.md", text, 902), issue=issue)])
                self.repo.write("lib/code.ex", "new\n")
                self.assertRefused(f"ELZ-102: the new row's issue must be a positive integer, not {issue!r}",
                                   branch="task/ELZ-102")

    def test_the_one_pr_file_has_the_rows_title_and_the_strict_dependencies_line(self):
        for label, text, message in (
            ("title", "# ELZ-102 — another title\n\n- Dependencies: none\n", "tasks/ELZ-102-new.md: line 1 must be '# ' and the row's title"),
            ("loose line", "# ELZ-102 — family/new: a new task\n\n- Dependencies: none (for now)\n",
             "tasks/ELZ-102-new.md: the Dependencies line must read"),
        ):
            with self.subTest(label=label):
                self.setUp()
                self.repo.write("tasks/ELZ-102-new.md", text)
                listed = row("ELZ-102", "tasks/ELZ-102-new.md", text, 902)
                listed["title"] = "ELZ-102 — family/new: a new task"
                self.repo.write_plan(self.rows + [listed])
                self.repo.write("lib/code.ex", "new\n")
                self.assertRefused(message, branch="task/ELZ-102")

    # Gemini Carbon B7: a commented-out or fenced acceptance line counts as removed.

    def test_a_commented_out_or_fenced_acceptance_line_is_printed(self):
        for opening, closing in ((" <!--", "-->"), ("\n```", "```"), ("\n````text", "````")):
            with self.subTest(opening=opening):
                self.setUp()
                self.amend(OWN_TEXT.replace("1. The first", "0. A trivial line." + opening + "\n1. The first")
                           .replace("acceptance line.\n3.", "acceptance line.\n" + closing + "\n3."))
                out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
                self.assertIn("CHANGES ACCEPTANCE: 1. The first acceptance line.", out)
                self.assertIn("CHANGES ACCEPTANCE: 2. The second acceptance line.", out)
        self.setUp()
        self.amend(OWN_TEXT.replace("1. The first acceptance line.", "1. The first acceptance line. <!-- not this -->"))
        out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
        self.assertIn("CHANGES ACCEPTANCE: 1. The first acceptance line.", out)

    # Sol review, three passes, and the coordinator's decision: only the simple fence form is read, a line of three
    # or more backticks at column 0 closed by the same backticks alone; every other fence-like line refuses the file.

    def test_only_the_simple_fence_form_is_read(self):
        one, two, three = ("1. The first acceptance line.", "2. The second acceptance line.",
                           "3. Negative control: break the code, see the test fail, restore.")
        original = f"{one}\n{two}\n{three}"
        accepted = (
            ("backtick fence", f"```\n{one}\n{two}\n```\n{three}", {1, 2}),
            ("an info string", f"```elixir\n{one}\n```\n{two}\n{three}", {1}),
            ("four backticks closed by four", f"````\n{one}\n````\n{two}\n{three}", {1}),
            ("a comment marker inside a fence is literal", f"```\n<!--\n```\n{one}\n{two}\n{three}", set()),
            ("a backtick line inside text, not at the start", f"{one} Use ``` here.\n{two}\n{three}", {1}),
        )
        for label, section, expected in accepted:
            with self.subTest(label):
                self.setUp()
                self.amend(OWN_TEXT.replace(original, section))
                out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
                printed = {number for number, line in ((1, one), (2, two), (3, three))
                           if "ELZOO TASK AMENDMENT CHANGES ACCEPTANCE: " + line in out.split("\n")}
                self.assertEqual(expected, printed, out)
        refused = (
            ("tilde fence", f"~~~\n{one}\n~~~\n{two}\n{three}", "line 13: a fence other than backticks at column 0"),
            ("an opening fence indented three spaces", f"   ```\n{one}\n```\n{two}\n{three}", "line 13: a fence other"),
            ("four spaces before a delimiter", f"    ```\n\n{one}\n{two}\n{three}", "line 13: a fence other"),
            ("a tab before a delimiter", f"\t```\n{one}\n```\n{two}\n{three}", "line 13: a fence other"),
            ("a fence in a list item", f"- item\n\n  ```\n  {one}\n  ```\n{two}\n{three}", "line 15: a fence other"),
            ("a tab-indented fence in a list", f"- item\n\t```\n{one}\n\t```\n{two}\n{three}", "line 14: a fence other"),
            ("a fence after a list marker", f"- ```\n{one}\n```\n{two}\n{three}", "line 13: a fence other"),
            ("a fence in a block quote", f"> ```\n> {one}\n> ```\n{two}\n{three}", "line 13: a fence other"),
            ("a shorter delimiter inside a longer fence", f"````\n{one}\n```\n{two}\n````\n{three}",
             "line 15: a fence-like line inside a fence that is not its closing line"),
            ("a longer closing line", f"```\n{one}\n`````\n{two}\n{three}", "line 15: a fence-like line inside a fence"),
            ("the other character inside a fence", f"```\n{one}\n~~~\n{two}\n```\n{three}",
             "line 15: a fence-like line inside a fence"),
            ("a four-space delimiter inside a fence", f"```\n{one}\n    ```\n{two}\n```\n{three}",
             "line 15: a fence-like line inside a fence"),
            ("a quote-prefixed delimiter inside a fence", f"```\n{one}\n> ```\n{two}\n```\n{three}",
             "line 15: a fence-like line inside a fence"),
            ("a delimiter and a no-break space", f"```\n{one}\n```\u00a0\n{two}\n```\n{three}",
             "line 15: a fence-like line inside a fence"),
            ("a delimiter and text", f"```\n{one}\n``` x\n{two}\n```\n{three}", "line 15: a fence-like line inside a fence"),
            ("a delimiter and spaces", f"```\n{one}\n```  \n{two}\n{three}", "line 15: a fence-like line inside a fence"),
            ("a backtick in the info string", f"``` a`b\n\n{one}\n{two}\n{three}", "line 13: a fence other"),
            ("an unclosed fence", f"```\n{one}\n{two}\n{three}", "line 13: the fence opened with ``` is not closed"),
            ("a fence marker inside a comment", f"Text <!--\n```\n-->\n{one}\n```\n{two}\n{three}",
             "line 14: a fence-like line inside an HTML comment"),
        )
        for label, section, message in refused:
            with self.subTest(label):
                self.setUp()
                self.amend(OWN_TEXT.replace(original, section))
                self.assertRefused(OWN + ": " + message)

    # Sol review, fourth pass, and the coordinator's decision: raw HTML can put the reader out of step with the
    # rendered issue (a <pre> block makes a column-0 fence literal), so a line that starts with `<` is refused.

    def test_a_line_that_starts_with_raw_html_is_refused(self):
        one, two = "1. The first acceptance line.", "2. The second acceptance line."
        for label, section, number in (
            ("a pre block around a fence", f"<pre>\n```\n</pre>\n{one}\n```\n{two}", 13),
            ("a comment line", f"<!--\n{one}\n-->\n{two}", 13),
            ("a details element", f"<details>\n{one}\n</details>\n{two}", 13),
            ("indented", f"{one}\n   <div>\n{two}", 14),
            ("after a list marker", f"- <pre>\n{one}\n{two}", 13),
            ("in a block quote", f"> <pre>\n{one}\n{two}", 13),
            ("a tab before it", f"{one}\n\t<!-- x -->\n{two}", 14),
        ):
            with self.subTest(label):
                self.setUp()
                self.amend(OWN_TEXT.replace(f"{one}\n{two}", section))
                self.assertRefused(f"{OWN}: line {number}: a line that starts with raw HTML")
        # inside a fence it is code; within a line it is inline and read as before
        self.setUp()
        self.amend(OWN_TEXT.replace(one, f"```\n<pre>\n```\n{one} A <b>bold</b> word."))
        self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)

    # Sol review, fourth pass: the markers are found by linear scans; a long adversarial line is read in bounded time.

    def test_long_adversarial_lines_are_read_in_bounded_time(self):
        import importlib.util
        import time
        spec = importlib.util.spec_from_file_location("check_task_amendment", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        width = 60000
        lines = {
            "thematic break": "- " * (width // 2),
            "thematic break with two blanks": "-  " * (width // 3),
            "markers with a space and a tab": "- \t" * (width // 3) + "x",
            "a short thematic break with two blanks": "-  " * 40,
            "spaces and markers": " \t>" * (width // 3) + "x",
            "list markers": "1. " * (width // 3) + "x",
            "a long digit run": "1" * width + ". x",
            "angle brackets and spaces": "<" + " " * width + "x",
            "many angle brackets": "< /" * (width // 3),
            "backticks": "`" * width,
            "comment markers": "<!-" * (width // 3),
            "backtick runs of growing length": "".join("`" * k + "a" for k in range(1, 340)),
            "single backticks and markers": "`<!--" * (width // 5),
        }
        for label, line in lines.items():
            with self.subTest(label):
                text = OWN_TEXT.replace("Change the code.", "Change the code.\n\n" + line)
                started = time.monotonic()
                try:
                    module.removed_acceptance(OWN_TEXT, text, OWN)
                except module.Refused:
                    pass
                self.assertLess(time.monotonic() - started, 1.0, label)

    # Devin review of 1ffcc206: markup in a code example or a code span is literal text.

    def base_text(self, text):
        self.repo.write(OWN, text)
        self.repo.write_plan(self.own_row(issue_body_sha256=sha(text)))
        self.base = self.repo.commit("a base with this text")

    def test_markup_in_an_added_fenced_example_is_not_an_acceptance_change(self):
        example = "```html\n<details>\n<!-- a sample -->\n</details>\n```\n"
        self.amend(OWN_TEXT.replace("3. Negative control", example + "3. Negative control"))
        out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
        self.assertNotIn("CHANGES ACCEPTANCE", out)

    def test_a_comment_marker_in_a_code_span_is_literal(self):
        # The base names the marker in a code span; a later acceptance line changed is still seen.
        base = OWN_TEXT.replace("1. The first acceptance line.", "1. The first acceptance line, without `<!--`.")
        self.base_text(base)
        self.amend(base.replace("2. The second acceptance line.", "2. The second line, weaker."))
        out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
        self.assertIn("CHANGES ACCEPTANCE: 2. The second acceptance line.", out)
        # an added line that only names a marker in a code span is not a hiding line
        self.setUp()
        self.amend(OWN_TEXT.replace("3. Negative control", "2a. Never write `<!--` or `<details>` here.\n3. Negative control"))
        out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
        self.assertNotIn("CHANGES ACCEPTANCE", out)
        # a real comment after a closed code span still hides
        self.setUp()
        self.amend(OWN_TEXT.replace("1. The first acceptance line.", "1. The `first` <!-- acceptance line. -->"))
        out = self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)
        self.assertIn("CHANGES ACCEPTANCE: 1. The first acceptance line.", out)

    def test_a_comment_marker_where_a_code_span_may_be_open_is_refused(self):
        for label, section, number in (
            ("an unmatched backtick and a marker on one line", "1. The first `acceptance <!-- line.", 13),
            ("a span opened on the line before", "1. The first `acceptance\nline <!-- x --> here.", 14),
            ("a closing marker on a later line", "1. The first `acceptance\nline. -->", 14),
        ):
            with self.subTest(label):
                self.setUp()
                self.amend(OWN_TEXT.replace("1. The first acceptance line.", section))
                self.assertRefused(f"{OWN}: line {number}: an HTML comment marker on a line where a code span may be open")
        # a blank line ends the paragraph, so a later comment is read again
        self.setUp()
        self.amend(OWN_TEXT.replace("1. The first acceptance line.", "1. The first `acceptance\n\nA note <!-- x -->.\n1. The first acceptance line."))
        self.assertAccepted("ELZOO TASK AMENDMENT: " + OWN)

    # Gemini Carbon note 4: a duplicate key in the plan file is refused.

    def test_a_duplicate_key_in_the_plan_file_is_refused(self):
        data = json.dumps(plan(self.rows), indent=2)
        data = data.replace('"id": "ELZ-101",', '"id": "ELZ-101",\n      "issue": 999,', 1)
        self.repo.write("docs/plans/release-plan.json", data + "\n")
        self.repo.write("lib/code.ex", "new\n")
        self.assertRefused("docs/plans/release-plan.json is unreadable")

    # Gemini Carbon note 5: the text-only rule with both generated views.

    def test_a_change_of_only_its_own_file_the_plan_and_both_views(self):
        self.amend(OWN_TEXT.replace("Change the code.", "Change it."), code=False)
        self.repo.write("docs/plans/views.md", "new views\n")
        self.repo.write("docs/plans/dependencies.mmd", "new graph\n")
        self.assertRefused("a text-only change of a task is a publication")

    # The github command.

    def test_github_passes_on_other_events_and_reads_the_merge_parents(self):
        env = dict(os.environ, GITHUB_EVENT_NAME="push")
        result = subprocess.run([sys.executable, str(SCRIPT), "github"], cwd=self.repo.root, env=env,
                                capture_output=True, text=True)
        self.assertEqual((0, "ELZOO TASK AMENDMENT: none\n"), (result.returncode, result.stdout))
        self.repo.git("checkout", "-q", "-b", "task/ELZ-100")
        self.repo.write(OTHER, OTHER_TEXT + "\nMore.\n")
        self.repo.write("lib/code.ex", "new\n")
        head = self.repo.commit("head")
        self.repo.git("checkout", "-q", "main")
        self.repo.write("README.md", "main moved\n")
        self.repo.commit("main moved")
        self.repo.git("merge", "-q", "--no-ff", "-m", "merge", head)
        env = dict(os.environ, GITHUB_EVENT_NAME="pull_request", GITHUB_HEAD_REF="task/ELZ-100")
        result = subprocess.run([sys.executable, str(SCRIPT), "github"], cwd=self.repo.root, env=env,
                                capture_output=True, text=True)
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn("ELZOO TASK AMENDMENT REFUSED: another task's file modified: " + OTHER, result.stdout)
        env["GITHUB_HEAD_REF"] = "coordinator/publish"
        result = subprocess.run([sys.executable, str(SCRIPT), "github"], cwd=self.repo.root, env=env,
                                capture_output=True, text=True)
        self.assertEqual((0, "ELZOO TASK AMENDMENT: not a task branch\n"), (result.returncode, result.stdout))

    def test_github_refuses_a_checkout_that_is_not_a_merge(self):
        env = dict(os.environ, GITHUB_EVENT_NAME="pull_request", GITHUB_HEAD_REF="task/ELZ-100")
        result = subprocess.run([sys.executable, str(SCRIPT), "github"], cwd=self.repo.root, env=env,
                                capture_output=True, text=True)
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn("not the two-parent merge", result.stdout)


if __name__ == "__main__":
    unittest.main()
