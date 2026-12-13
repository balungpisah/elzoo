#!/usr/bin/env python3
"""Exercise the pull request range validation in an isolated Git repository."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("ci-pr-range.py").resolve()


class RangeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "test")
        self.git("config", "user.email", "test@example.invalid")
        (self.root / "file").write_text("base\n")
        self.git("add", "file")
        self.git("commit", "-qm", "base")
        self.base = self.git("rev-parse", "HEAD")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, text=True).strip()

    def merge(self, content="change\n"):
        """Commit content on a feature branch and check out its merge into the base, as the pull_request
        checkout does: HEAD^1 is the base, HEAD^2 the pull request head."""
        self.git("checkout", "-qb", "feature")
        (self.root / "file").write_text(content)
        self.git("commit", "-qam", "head")
        self.head = self.git("rev-parse", "HEAD")
        self.git("checkout", "-q", "--detach", self.base)
        self.git("merge", "--no-ff", "-qm", "merge", "feature")

    def run_range(self, event="pull_request", head=None):
        output = self.root / "output"
        output.write_text("")
        env = {key: value for key, value in os.environ.items()
               if key not in ("GITHUB_EVENT_NAME", "INPUT_HEAD", "INPUT_BASE")}
        env |= {"GITHUB_OUTPUT": str(output), "INPUT_HEAD": self.head if head is None else head}
        if event is not None:
            env["GITHUB_EVENT_NAME"] = event
        result = subprocess.run(["python3", str(SCRIPT)], cwd=self.root, env=env, capture_output=True, text=True)
        return result.returncode, output.read_text(), result.stdout

    def test_pull_request_compares_the_first_parent_to_the_head(self):
        self.merge()
        status, output, stdout = self.run_range()
        self.assertEqual((0, f"base={self.base}\n"), (status, output))
        self.assertEqual(f"ELZOO PR RANGE base={self.base} head={self.head}\n", stdout)

    def test_pull_request_refuses_a_missing_bad_or_wrong_head(self):
        self.merge()
        merge = self.git("rev-parse", "HEAD")
        for head in ("", "a" * 40, self.head.upper(), self.head[:12], " " + self.head, self.base, merge):
            with self.subTest(head=head):
                status, output, _stdout = self.run_range(head=head)
                self.assertNotEqual(0, status)
                self.assertEqual("", output)

    def test_pull_request_refuses_a_checkout_that_is_not_a_merge(self):
        self.merge()
        self.git("checkout", "-q", "--detach", self.head)
        status, output, _stdout = self.run_range()
        self.assertNotEqual(0, status)
        self.assertEqual("", output)

    def test_pull_request_detects_whitespace_in_the_range(self):
        self.merge("bad whitespace  \n")
        status, output, _stdout = self.run_range()
        self.assertNotEqual(0, status)
        self.assertEqual("", output)

    def test_every_other_event_is_refused(self):
        self.merge()
        for event in ("workflow_dispatch", "push", "pull_request_target", "schedule", "", None):
            with self.subTest(event=event):
                status, output, _stdout = self.run_range(event=event)
                self.assertNotEqual(0, status)
                self.assertEqual("", output)


if __name__ == "__main__":
    unittest.main()
