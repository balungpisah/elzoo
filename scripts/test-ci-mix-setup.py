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


# A run line that fetches dependencies, or installs Hex or Rebar, outside the
# shared script. `mix elzoo.ash_spike --setup` runs a plain deps.get in the spike;
# `mix elzoo.ash_spike` without --setup only checks the spike and stays allowed.
UNCHECKED_FETCH = re.compile(r"\bmix (setup|deps\.get|local\.hex|local\.rebar|elzoo\.ash_spike\s+--setup)\b")


def jobs(source):
    body = source.split("\njobs:\n", 1)[1]
    return dict(re.findall(r"^  ([a-z][a-z0-9-]*):\n(.*?)(?=^  [a-z][a-z0-9-]*:\n|\Z)", body, re.M | re.S))


def mix_jobs(workflow_jobs):
    return [name for name, text in workflow_jobs.items() if "Restore dependency cache" in text]


def missing_setup(workflow_jobs):
    """Jobs with the dependency cache that do not run the shared script once, after the restore."""
    return [name for name in mix_jobs(workflow_jobs)
            if workflow_jobs[name].count(SETUP_STEP) != 1
            or workflow_jobs[name].index("Restore dependency cache") > workflow_jobs[name].index(SETUP_STEP)]


def unchecked_fetches(workflow_jobs):
    """(job, line) pairs whose line, other than a step name, runs a forbidden command."""
    return [(name, line) for name, text in workflow_jobs.items() for line in text.splitlines()
            if not re.match(r"\s*(- )?name:", line) and UNCHECKED_FETCH.search(line)]


class WorkflowTest(unittest.TestCase):
    def setUp(self):
        self.jobs = jobs(WORKFLOW.read_text(encoding="utf-8"))

    def test_jobs_parse(self):
        self.assertIn("check-plan", self.jobs)
        self.assertIn("check-hosted", self.jobs)

    def test_every_mix_job_sets_up_through_the_shared_script(self):
        self.assertGreaterEqual(len(mix_jobs(self.jobs)), 1)
        self.assertEqual([], missing_setup(self.jobs))

    def test_no_job_fetches_dependencies_without_the_lock_check(self):
        self.assertEqual([], unchecked_fetches(self.jobs))

    def test_rejects_an_unchecked_setup_step(self):
        source = WORKFLOW.read_text(encoding="utf-8")
        step = "      - name: Set up Mix and refuse a stale lockfile\n" + SETUP_STEP
        for command in ("mix setup", "mix deps.get", "mix local.hex --force", "mix elzoo.ash_spike --setup"):
            with self.subTest(replaced_by=command):
                mutated = jobs(source.replace(step, f"      - run: {command}\n", 1))
                self.assertEqual(1, len(missing_setup(mutated)))
                self.assertEqual(1, len(unchecked_fetches(mutated)))
            with self.subTest(added_after_the_script=command):
                mutated = jobs(source.replace(step, step + f"      - run: {command}\n", 1))
                self.assertEqual([], missing_setup(mutated))
                self.assertEqual(1, len(unchecked_fetches(mutated)))

    def test_allows_the_spike_check_without_setup(self):
        self.assertEqual([], unchecked_fetches({"check-spike": "        run: mix elzoo.ash_spike\n"}))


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
