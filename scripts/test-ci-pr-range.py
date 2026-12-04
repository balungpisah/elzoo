#!/usr/bin/env python3
"""Exercise PR and dispatch range validation in an isolated Git repository."""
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
        (self.root / "file").write_text("change\n")
        self.git("commit", "-qam", "head")
        self.head = self.git("rev-parse", "HEAD")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, text=True).strip()

    def run_range(self, event="workflow_dispatch", base=None, head=None):
        output = self.root / "output"
        output.write_text("")
        env = {**os.environ, "GITHUB_EVENT_NAME": event, "GITHUB_OUTPUT": str(output),
               "INPUT_BASE": self.base if base is None else base,
               "INPUT_HEAD": self.head if head is None else head}
        result = subprocess.run(["python3", str(SCRIPT)], cwd=self.root, env=env, capture_output=True, text=True)
        return result.returncode, output.read_text()

    def test_dispatch_and_pr_compare_base_to_head(self):
        self.assertEqual((0, f"base={self.base}\n"), self.run_range())
        self.git("checkout", "-qb", "feature")
        self.git("checkout", "-q", "--detach", self.base)
        self.git("merge", "--no-ff", "-qm", "merge", "feature")
        self.assertEqual((0, f"base={self.base}\n"), self.run_range(event="pull_request"))
        self.assertNotEqual(0, self.run_range(event="pull_request", head="a" * 40)[0])

    def test_dispatch_refuses_missing_bad_and_wrong_shas(self):
        for base, head in (("", self.head), (self.base, ""), (self.base, "a" * 40),
                           ("a" * 40, self.head), (self.head, self.base)):
            with self.subTest(base=base, head=head):
                status, output = self.run_range(base=base, head=head)
                self.assertNotEqual(0, status)
                self.assertEqual("", output)

    def test_dispatch_detects_whitespace_in_range(self):
        (self.root / "file").write_text("bad whitespace  \n")
        self.git("commit", "-qam", "bad")
        self.head = self.git("rev-parse", "HEAD")
        status, output = self.run_range()
        self.assertNotEqual(0, status)
        self.assertEqual("", output)


if __name__ == "__main__":
    unittest.main()
