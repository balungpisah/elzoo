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
        self.assertAccepted("ELZOO TASK AMENDMENT: not a task branch", branch="sabrang/publish-1")

    def test_another_branch_that_changes_task_files_and_rows_is_a_publication(self):
        text = OTHER_TEXT.replace("Its acceptance line.", "Its new acceptance line.")
        self.repo.write(OTHER, text)
        rows = [dict(r) for r in self.rows]
        rows[2]["issue_body_sha256"] = sha(text)
        rows[0]["status"] = "changed"
        self.repo.write_plan(rows)
        out = self.assertAccepted("ELZOO TASK AMENDMENT: not a task branch", branch="sabrang/publish-2")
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
        env["GITHUB_HEAD_REF"] = "sabrang/publish"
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
