#!/usr/bin/env python3
"""Unit tests for scripts/check-ci-runners.py."""
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "check-ci-runners.py"
CHECK_SRC = (ROOT / ".github" / "workflows" / "symbolic-check.yml").read_text(encoding="utf-8")
GLEAM_SRC = (ROOT / ".github" / "workflows" / "symbolic-gleam.yml").read_text(encoding="utf-8")


class CiRunnerGuardTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = pathlib.Path(self.tmp.name)
        self.workflows = self.root / ".github" / "workflows"
        self.workflows.mkdir(parents=True)
        (self.workflows / "symbolic-check.yml").write_text(CHECK_SRC, encoding="utf-8")
        (self.workflows / "symbolic-gleam.yml").write_text(GLEAM_SRC, encoding="utf-8")

    def run_guard(self, cwd=None):
        return subprocess.run(
            [sys.executable, str(SCRIPT)],
            cwd=cwd or self.root,
            capture_output=True,
            text=True,
        )

    def test_real_repository_passes(self):
        result = self.run_guard(cwd=ROOT)
        self.assertEqual(0, result.returncode, result.stderr)

    def test_rejects_bad_runners(self):
        for selector in (
            "ubuntu-latest",
            "ubuntu-22.04",
            "${{ matrix.runner }}",
            "[ubuntu-24.04]",
            "self-hosted",
            "[self-hosted, linux]",
            "[self-hosted, ubuntu-24.04]",
        ):
            with self.subTest(selector=selector):
                mutated = re.sub(r"^    runs-on:.*$", f"    runs-on: {selector}", CHECK_SRC, count=1, flags=re.M)
                (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)
                self.assertIn("every job must use", result.stderr)

    def test_rejects_missing_runs_on(self):
        mutated = re.sub(r"^    runs-on: ubuntu-24\.04\n", "", CHECK_SRC, count=1, flags=re.M)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("every job must use", result.stderr)

    def test_rejects_job_container(self):
        for filename, src in (("symbolic-check.yml", CHECK_SRC), ("symbolic-gleam.yml", GLEAM_SRC)):
            with self.subTest(filename=filename):
                mutated = src.replace("    steps:\n", "    container: ubuntu:24.04\n    steps:\n", 1)
                (self.workflows / filename).write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)
                self.assertIn("container", result.stderr)
                (self.workflows / filename).write_text(src, encoding="utf-8")

    def test_rejects_missing_or_extra_workflow(self):
        (self.workflows / "extra.yml").write_text(GLEAM_SRC, encoding="utf-8")
        self.assertEqual(1, self.run_guard().returncode)
        (self.workflows / "extra.yml").unlink()
        (self.workflows / "symbolic-gleam.yml").unlink()
        self.assertEqual(1, self.run_guard().returncode)

    def test_rejects_write_permissions(self):
        mutated = CHECK_SRC.replace("  contents: read", "  contents: write", 1)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("permissions", result.stderr)

    def test_rejects_pull_request_target(self):
        mutated = CHECK_SRC.replace("  pull_request:\n", "  pull_request_target:\n", 1)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("pull_request_target", result.stderr)

    def test_rejects_unpinned_action(self):
        mutated = re.sub(r"actions/checkout@[0-9a-f]{40}", "actions/checkout@v7", CHECK_SRC, count=1)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("40-char commit SHA", result.stderr)

    def test_rejects_missing_fork_guard(self):
        mutated = GLEAM_SRC.replace("github.event.pull_request.head.repo.full_name", "github.actor")
        (self.workflows / "symbolic-gleam.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("fork", result.stderr)

    def test_rejects_yaml_anchors_and_merge_keys(self):
        mutated = CHECK_SRC.replace("name: Check\n", "name: Check\nx-base: &base\n", 1)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        self.assertEqual(1, self.run_guard().returncode)

    def test_rejects_quoted_keys(self):
        mutated = CHECK_SRC.replace("    steps:\n", "    'container': ubuntu:24.04\n    steps:\n", 1)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("unquoted mapping key", result.stderr)

    def test_rejects_commented_out_fork_guard(self):
        mutated = GLEAM_SRC.replace(
            "HEAD_REPO: ${{ github.event.pull_request.head.repo.full_name }}",
            "# HEAD_REPO: ${{ github.event.pull_request.head.repo.full_name }}",
        )
        (self.workflows / "symbolic-gleam.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("fork", result.stderr)


if __name__ == "__main__":
    unittest.main()
