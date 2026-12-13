#!/usr/bin/env python3
"""Controls for scripts/ci-mix-setup.sh and its use in the hosted workflow.

The script runs against a fake `mix` on PATH; no dependency is fetched.
"""
import os
import pathlib
import re
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci-mix-setup.sh"
WORKFLOW = ROOT / ".github" / "workflows" / "symbolic-check.yml"
SETUP_STEP = "        run: sh scripts/ci-mix-setup.sh\n"
FAKE_MIX = """#!/bin/sh
printf '%s|%s|%s|%s|%s\\n' "$(pwd -P)" "${MIX_ENV-unset}" "${MIX_BUILD_PATH-unset}" "${MIX_DEPS_PATH-unset}" "$*" >> "$FAKE_MIX_LOG"
if [ "$(pwd -P)|$*" = "${FAKE_MIX_FAIL-}" ]; then
  echo "Your mix.lock is out of date and must be updated without the --check-locked flag" >&2
  exit 1
fi
"""


def jobs(source):
    body = source.split("\njobs:\n", 1)[1]
    return dict(re.findall(r"^  ([a-z][a-z0-9-]*):\n(.*?)(?=^  [a-z][a-z0-9-]*:\n|\Z)", body, re.M | re.S))


class WorkflowTest(unittest.TestCase):
    def setUp(self):
        self.jobs = jobs(WORKFLOW.read_text(encoding="utf-8"))

    def test_jobs_parse(self):
        self.assertIn("check-plan", self.jobs)
        self.assertIn("check-hosted", self.jobs)

    def test_every_mix_job_sets_up_through_the_shared_script(self):
        mix_jobs = [name for name, text in self.jobs.items() if "Restore dependency cache" in text]
        self.assertGreaterEqual(len(mix_jobs), 1)
        for name in mix_jobs:
            with self.subTest(job=name):
                text = self.jobs[name]
                self.assertEqual(1, text.count(SETUP_STEP))
                self.assertLess(text.index("Restore dependency cache"), text.index(SETUP_STEP))

    def test_no_job_fetches_dependencies_without_the_lock_check(self):
        command = re.compile(r"\bmix (setup|deps\.get|local\.hex|local\.rebar)\b")
        for name, text in self.jobs.items():
            with self.subTest(job=name):
                lines = [line for line in text.splitlines()
                         if not re.match(r"\s*(- )?name:", line) and command.search(line)]
                self.assertEqual([], lines)

    def test_rejects_a_plain_mix_setup_step(self):
        mutated = WORKFLOW.read_text(encoding="utf-8").replace(
            "      - name: Set up Mix and refuse a stale lockfile\n" + SETUP_STEP,
            "      - run: mix setup\n",
            1,
        )
        broken = [name for name, text in jobs(mutated).items()
                  if "Restore dependency cache" in text and text.count(SETUP_STEP) != 1]
        self.assertEqual(1, len(broken))


class ScriptTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name).resolve()
        self.spike = self.root / "spikes" / "ash_foundation"
        self.spike.mkdir(parents=True)
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        mix = bin_dir / "mix"
        mix.write_text(FAKE_MIX, encoding="utf-8")
        mix.chmod(0o755)
        self.log = self.root / "mix.log"
        self.env = {
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "FAKE_MIX_LOG": str(self.log),
            "MIX_BUILD_PATH": "/outside/_build",
            "MIX_DEPS_PATH": "/outside/deps",
        }

    def run_script(self, fail=None):
        env = dict(self.env)
        if fail:
            env["FAKE_MIX_FAIL"] = fail
        result = subprocess.run(["sh", str(SCRIPT)], cwd=self.root, env=env, capture_output=True, text=True)
        calls = self.log.read_text(encoding="utf-8").splitlines() if self.log.exists() else []
        return result, calls

    def test_checks_both_locks_before_mix_setup(self):
        result, calls = self.run_script()
        self.assertEqual(0, result.returncode, result.stderr)
        outside = "/outside/_build|/outside/deps"
        self.assertEqual(
            [
                f"{self.root}|unset|{outside}|local.hex --force",
                f"{self.root}|unset|{outside}|local.rebar --force",
                f"{self.root}|unset|{outside}|deps.get --check-locked",
                f"{self.spike}|test|unset|unset|deps.get --check-locked",
                f"{self.root}|unset|{outside}|setup",
            ],
            calls,
        )

    def test_a_stale_lock_stops_the_job_before_mix_setup(self):
        for directory in (self.root, self.spike):
            with self.subTest(directory=directory):
                self.log.unlink(missing_ok=True)
                result, calls = self.run_script(fail=f"{directory}|deps.get --check-locked")
                self.assertNotEqual(0, result.returncode)
                self.assertIn("out of date", result.stderr)
                self.assertFalse(any(call.endswith("|setup") for call in calls), calls)


if __name__ == "__main__":
    unittest.main()
