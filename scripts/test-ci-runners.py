#!/usr/bin/env python3
"""Negative controls for CI runner routing policy."""
import json
import pathlib
import sys
import shutil
import subprocess
import tempfile
import os
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
# Optional overrides, used only to show new controls fail on an older guard.
GUARD = pathlib.Path(os.environ.get("ELZOO_CI_GUARD", ROOT / "scripts" / "check-ci-runners.py"))
WORKFLOWS = pathlib.Path(os.environ.get("ELZOO_CI_WORKFLOWS", ROOT / ".github" / "workflows"))
# ELZ-542: the argument of each work job's `mix check --part`; the aggregate part runs one matrix shard per job.
PART_ARG = {"root-a": "root-a --shard ${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }}",
            "root-b": "root-b",
            "aggregate": "aggregate --shard ${{ matrix.shard }}/${{ needs.check-plan.outputs.aggregate_count }}",
            "consumers-db": "consumers-db", "consumers": "consumers"}
IMAGE = "ubuntu:24.04@sha256:fe81560990fae86dc4743202b2cb4d3df98d0bcf949173cecef15ce1127ef852"


class PinnedYamlTest(unittest.TestCase):
    # A real entry point, not an import from an ambient package. The observer
    # records import *attempts*, including the namespace, before resolution.
    ENTRY = r"""
import importlib.util
import json
from pathlib import Path
import sys

class Observe:
    def find_spec(self, fullname, path=None, target=None):
        if fullname == "ruamel" and sys.argv[1] == "native":
            # Namespace resolution has not begun. Even a finder capable of
            # resolving the harmless synthetic native names must be blocked.
            for name in ("_ruamel_yaml", "_ruamel_yaml_clibz"):
                try:
                    importlib.util.find_spec(name)
                except ModuleNotFoundError as error:
                    assert error.name == name
                    assert "disabled optional YAML extension" in str(error)
                else:
                    raise AssertionError(f"native import not explicitly refused: {name}")
                print("NATIVE REFUSED BEFORE PARSER IMPORT:", name, flush=True)
        if fullname == "ruamel" or fullname.startswith("ruamel.") or fullname.startswith("_ruamel_yaml"):
            print("PARSER IMPORT:", fullname, flush=True)
        if sys.argv[1] == "native" and fullname in {"_ruamel_yaml", "_ruamel_yaml_clibz"}:
            return importlib.util.spec_from_file_location(fullname, Path.cwd() / (fullname + ".py"))
        return None

sys.meta_path.insert(0, Observe())
helper = Path(__file__).resolve().with_name("ci-yaml-parser.py")
spec = importlib.util.spec_from_file_location("ci_yaml_parser", helper)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
parser = module.load_pinned_yaml()
import ruamel
import ruamel.yaml
from ruamel.yaml.parser import Parser
from ruamel.yaml.constructor import DuplicateKeyError
from ruamel.yaml.composer import ComposerError
assert ruamel.yaml.__version__ == "0.19.1"
assert parser.typ == ["safe"] and parser.pure and parser.version == (1, 2)
assert type(parser.parser) is Parser
assert list(ruamel.__path__) == [str(module.VENDOR / "ruamel")]
manifest = json.loads((module.VENDOR / module.METADATA / "expected-members.json").read_text())
members = {module.VENDOR / entry["destination"] for entry in manifest}
for name, loaded in tuple(sys.modules.items()):
    if name.startswith("ruamel."):
        assert Path(loaded.__spec__.origin) in members, name
    assert name not in {"_ruamel_yaml", "_ruamel_yaml_clibz"}, name
assert sys.path[-1] == str(module.VENDOR)
assert all("site-packages" not in path and "dist-packages" not in path for path in sys.path)
print("PIN: Python", sys.version.split()[0], "ruamel.yaml", ruamel.yaml.__version__,
      Path(ruamel.yaml.__file__).relative_to(helper.parent.parent),
      "MIT", "27592957fedf6e0b62f281e96effd28043345e0e66001f97683aa9a40c667c93")

mode = sys.argv[1]
if mode == "workflows":
    workflows = Path(sys.argv[2])
    literal = (
        "test \"$RUNNER_ENVIRONMENT\" = github-hosted\n"
        "test \"$RUNNER_OS\" = Linux\n"
        "test \"$RUNNER_ARCH\" = X64\n"
        ". /etc/os-release\n"
        "test \"$ID\" = ubuntu\n"
        "test \"$VERSION_ID\" = 24.04\n"
        "echo \"Hosted runner: $RUNNER_NAME\"\n"
    )
    for filename, job, body in (
        ("symbolic-check.yml", "check-plan", literal + "free -h || true\n"),
        ("symbolic-gleam.yml", "gleam-hosted", literal),
    ):
        parsed = parser.load((workflows / filename).read_text())
        assert "on" in parsed and "pull_request" in parsed["on"]
        assert isinstance(parsed["jobs"], dict)
        steps = parsed["jobs"][job]["steps"]
        assert isinstance(steps, list) and all(isinstance(step, dict) for step in steps)
        assert steps[0]["run"] == body
        checkout = next(step for step in steps if step.get("uses", "").startswith("actions/checkout@"))
        assert checkout["with"]["persist-credentials"] is False
elif mode == "duplicate":
    try:
        parser.load("on: true\non: false\n")
    except DuplicateKeyError:
        pass
    else:
        raise AssertionError("duplicate key accepted")
elif mode == "multiple":
    try:
        parser.load("on: true\n---\non: false\n")
    except ComposerError:
        pass
    else:
        raise AssertionError("multiple documents accepted")
"""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        shutil.copy2(ROOT / "scripts/ci-yaml-parser.py", self.scripts)
        self.vendor = self.scripts / "vendor"
        shutil.copytree(ROOT / "scripts/vendor", self.vendor)
        self.entry = self.scripts / "smoke.py"
        self.entry.write_text(self.ENTRY)
        self.ambient = self.root / "ambient"
        alternate = self.ambient / "ruamel" / "yaml"
        alternate.mkdir(parents=True)
        (alternate.parent / "__init__.py").write_text("raise AssertionError('ambient package imported')")
        (alternate / "__init__.py").write_text("raise AssertionError('ambient parser imported')")
        for name in ("_ruamel_yaml", "_ruamel_yaml_clibz"):
            (self.ambient / (name + ".py")).write_text("raise AssertionError('ambient native imported')")

    def launch(self, mode="pin", flags=("-I", "-S", "-B")):
        return subprocess.run(
            [sys.executable, *flags, str(self.entry), mode, str(WORKFLOWS)],
            cwd=self.ambient, env={**os.environ, "PYTHONPATH": str(self.ambient)},
            capture_output=True, text=True, check=False,
        )

    def refused_before_import(self, reason=None):
        result = self.launch()
        self.assertNotEqual(0, result.returncode, result.stdout + result.stderr)
        if reason is not None:
            self.assertIn("YAML pin refused: " + reason, result.stderr)
        self.assertNotIn("PARSER IMPORT:", result.stdout)
        self.assertNotIn("ambient package imported", result.stderr)
        self.assertNotIn("ambient parser imported", result.stderr)

    def test_pinned_workflows_and_origins(self):
        result = self.launch("workflows")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("PARSER IMPORT: ruamel", result.stdout)
        self.assertIn("ruamel.yaml 0.19.1 scripts/vendor/ruamel/yaml/__init__.py MIT", result.stdout)
        print(next(line for line in result.stdout.splitlines() if line.startswith("PIN: ")), flush=True)

    def test_autocrlf_checkout_preserves_exact_wheel_members(self):
        # Stage only the pin, helper and actual repository attributes in a
        # disposable index. Checkout into an empty directory using Git's real
        # conversion path; no user/repository configuration or commit needed.
        source = self.root / "staging"
        scripts = source / "scripts"
        scripts.mkdir(parents=True)
        shutil.copy2(ROOT / ".gitattributes", source)
        shutil.copy2(ROOT / "scripts/ci-yaml-parser.py", scripts)
        shutil.copytree(ROOT / "scripts/vendor", scripts / "vendor")
        checkout = self.root / "fresh"
        checkout.mkdir()
        env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
        for argv in (["init", "--quiet"],
                     ["-c", "core.autocrlf=false", "add", "--", ".gitattributes", "scripts"],
                     ["-c", "core.autocrlf=true", "checkout-index", "--all", "--prefix=" + str(checkout) + os.sep]):
            result = subprocess.run(["git", *argv], cwd=source, env=env, capture_output=True, text=True)
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        # Exercise the same verified import boundary with the fresh checkout.
        self.entry = checkout / "scripts/smoke.py"
        self.entry.write_text(self.ENTRY)
        result = self.launch("workflows")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("PARSER IMPORT: ruamel", result.stdout)
        self.assertIn("ruamel.yaml 0.19.1 scripts/vendor/ruamel/yaml/__init__.py MIT", result.stdout)

    def test_duplicate_keys_refused(self):
        result = self.launch("duplicate")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)

    def test_multiple_documents_refused(self):
        result = self.launch("multiple")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)

    def test_missing_package(self):
        shutil.rmtree(self.vendor / "ruamel")
        self.refused_before_import()

    def test_altered_byte(self):
        path = self.vendor / "ruamel/yaml/anchor.py"
        data = path.read_bytes()
        path.write_bytes(bytes([data[0] ^ 1]) + data[1:])
        self.refused_before_import()

    def test_extra_file(self):
        (self.vendor / "ruamel/yaml/extra.txt").touch()
        self.refused_before_import()

    def test_extra_directory(self):
        (self.vendor / "ruamel/yaml/extra").mkdir()
        self.refused_before_import()

    def test_nonregular_file(self):
        path = self.vendor / "ruamel/yaml/py.typed"
        target = self.root / "typed"
        path.rename(target)
        path.symlink_to(target)
        self.refused_before_import()

    def test_nonregular_directory(self):
        path = self.vendor / "ruamel"
        target = self.root / "package"
        path.rename(target)
        path.symlink_to(target, target_is_directory=True)
        self.refused_before_import()

    def test_missing_license(self):
        (self.vendor / "ruamel-yaml-0.19.1/licenses/LICENSE").unlink()
        self.refused_before_import()

    def test_missing_metadata(self):
        (self.vendor / "ruamel-yaml-0.19.1/METADATA").unlink()
        self.refused_before_import()

    def test_missing_record(self):
        (self.vendor / "ruamel-yaml-0.19.1/RECORD").unlink()
        self.refused_before_import()

    def test_invalid_manifest(self):
        manifest = self.vendor / "ruamel-yaml-0.19.1/expected-members.json"
        manifest.write_text("[]")
        self.refused_before_import("manifest count")

    def test_manifest_duplicate_or_mismapped_member(self):
        manifest = self.vendor / "ruamel-yaml-0.19.1/expected-members.json"
        original = json.loads(manifest.read_text())
        duplicate = original[:-1] + [original[0]]
        mismapped = [dict(entry) for entry in original]
        mismapped[0]["destination"] = "ruamel/yaml/not-the-member.py"
        for entries in (duplicate, mismapped):
            with self.subTest(entries="duplicate" if entries is duplicate else "mismapped"):
                self.assertEqual(39, len(entries))
                manifest.write_text(json.dumps(entries))
                self.refused_before_import("member mapping or duplicate")

    def test_manifest_size_and_hash_schema(self):
        manifest = self.vendor / "ruamel-yaml-0.19.1/expected-members.json"
        original = json.loads(manifest.read_text())
        for field, invalid in (("size", True), ("size", -1), ("size", "0"),
                               ("sha256", "a" * 63), ("sha256", "Z" * 64), ("sha256", 0)):
            with self.subTest(field=field, invalid=invalid):
                entries = [dict(entry) for entry in original]
                entries[0][field] = invalid
                self.assertEqual(39, len(entries))
                manifest.write_text(json.dumps(entries))
                self.refused_before_import("member size or digest")

    def test_manifest_relative_paths_and_fields(self):
        manifest = self.vendor / "ruamel-yaml-0.19.1/expected-members.json"
        original = json.loads(manifest.read_text())
        invalid_path = [dict(entry) for entry in original]
        invalid_path[0]["member"] = "ruamel/yaml/../other.py"
        invalid_fields = [dict(entry) for entry in original]
        del invalid_fields[0]["sha256"]
        for entries, reason in ((invalid_path, "member path"), (invalid_fields, "manifest entry fields")):
            with self.subTest(reason=reason):
                manifest.write_text(json.dumps(entries))
                self.refused_before_import(reason)

    def test_isolation_flags_required(self):
        for flags in (("-S", "-B"), ("-I", "-B"), ("-I", "-S")):
            with self.subTest(flags=flags):
                result = self.launch(flags=flags)
                self.assertNotEqual(0, result.returncode)
                self.assertIn("requires Python -I -S -B", result.stderr)
                self.assertNotIn("PARSER IMPORT:", result.stdout)

    def test_preloaded_parser_refused(self):
        for name in ("ruamel", "ruamel.yaml", "_ruamel_yaml", "_ruamel_yaml_clibz"):
            with self.subTest(name=name):
                self.entry.write_text(self.ENTRY.replace(
                    "parser = module.load_pinned_yaml()",
                    f'import types\nsys.modules[{name!r}] = types.ModuleType({name!r})\n'
                    'parser = module.load_pinned_yaml()'
                ))
                self.refused_before_import("preloaded parser module")

    def test_native_names_explicitly_refused_before_parser_import(self):
        result = self.launch("native")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        lines = result.stdout.splitlines()
        for name in ("_ruamel_yaml", "_ruamel_yaml_clibz"):
            self.assertLess(lines.index("NATIVE REFUSED BEFORE PARSER IMPORT: " + name),
                            lines.index("PARSER IMPORT: ruamel"))

    def test_extra_search_path_refused(self):
        self.entry.write_text(self.ENTRY.replace(
            "parser = module.load_pinned_yaml()",
            'sys.path.append(str(Path.cwd()))\nparser = module.load_pinned_yaml()'
        ))
        self.refused_before_import()


class RunnerPolicyTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        (self.root / ".github").mkdir()
        shutil.copytree(WORKFLOWS, self.root / ".github" / "workflows")

    def tearDown(self):
        self.temp.cleanup()

    def check(self, expected):
        result = subprocess.run(
            ["python3", str(GUARD)],
            cwd=self.root, capture_output=True, text=True, check=False
        )
        self.assertEqual(expected, result.returncode, result.stdout + result.stderr)
        return result

    def change(self, filename, old, new):
        path = self.root / ".github" / "workflows" / filename
        source = path.read_text()
        self.assertIn(old, source)
        path.write_text(source.replace(old, new, 1))

    def change_all(self, filename, old, new):
        path = self.root / ".github" / "workflows" / filename
        source = path.read_text()
        self.assertIn(old, source)
        path.write_text(source.replace(old, new))

    def test_reviewed_routing_passes(self):
        self.check(0)

    def test_pr_diff_and_changed_consumers_cannot_be_dropped(self):
        for job, name in (("check-plan", "Check pull request whitespace"),
                          ("check-root-b", "Run changed Piece own consumers")):
            condition = "        if: ${{ github.event_name == 'pull_request' || github.event_name == 'workflow_dispatch' }}\n"
            with self.subTest(job=job):
                self.change_in_job("symbolic-check.yml", job, condition,
                                   "        if: ${{ github.event_name == 'pull_request' }}\n")
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_runtime_helper_is_pinned_in_every_install_job(self):
        for filename, jobs, command in (
            ('symbolic-check.yml', ('check-root', 'check-root-b', 'check-aggregate', 'check-consumers-db', 'check-consumers'),
             'sudo python3 scripts/ci-install-runtime.py'),
            ('symbolic-gleam.yml', ('gleam-hosted',),
             'sudo python3 "$GITHUB_WORKSPACE/scripts/ci-install-runtime.py"'),
        ):
            for job in jobs:
                for replacement in ('true', command + '\n        continue-on-error: true'):
                    with self.subTest(job=job, replacement=replacement):
                        self.change_in_job(filename, job, '        run: ' + command + '\n',
                                           '        run: ' + replacement + '\n')
                        self.assertIn('runtime', self.check(1).stderr)
                        self.tearDown()
                        self.setUp()

    def test_runtime_must_follow_checkout_and_keep_the_s3_block_adjacent(self):
        runtime = ('      - name: Install runtime libraries\n'
                   '        run: sudo python3 scripts/ci-install-runtime.py\n')
        self.change_in_job('symbolic-check.yml', 'check-root', runtime, '')
        self.change_in_job('symbolic-check.yml', 'check-root', '      - uses: actions/checkout@',
                           runtime + '      - uses: actions/checkout@')
        self.assertIn('runtime step must immediately follow checkout', self.check(1).stderr)
        self.tearDown()
        self.setUp()
        self.change_in_job('symbolic-check.yml', 'check-root', runtime,
                           runtime + '      - name: Something else\n        run: true\n')
        self.assertIn('the pinned S3 test server steps are missing or changed', self.check(1).stderr)
        self.tearDown()
        self.setUp()
        self.change_in_job('symbolic-check.yml', 'check-plan',
                           '      - run: python3 scripts/test-ci-install-runtime.py\n', '')
        self.assertIn('test-ci-install-runtime.py', self.check(1).stderr)


    def test_unknown_machine_selector_rejected(self):
        for selector in ("[ubuntu-24.04, other-machine]", "ubuntu-latest", "[ubuntu-24.04]", "${{ vars.RUNNER }}"):
            with self.subTest(selector=selector):
                self.change("symbolic-check.yml", self.BACKEND_SELECTOR, f"    runs-on: {selector}\n")
                self.check(1)
                self.tearDown()
                self.setUp()

    def test_branch_specific_candidate_route_rejected(self):
        self.change(
            "symbolic-check.yml",
            "runs-on: ubuntu-24.04",
            "runs-on: ${{ github.head_ref == 'task/ELZ-034' && fromJSON('[\"ubuntu-latest\"]') || fromJSON('[\"ubuntu-24.04\"]') }}",
        )
        self.check(1)

    # ELZ-040 controls: triggers, quoted keys and container image digests.
    def test_pull_request_target_rejected(self):
        self.change("symbolic-check.yml", "\n  pull_request:\n", "\n  pull_request_target:\n")
        self.check(1)

    def test_gleam_pull_request_target_rejected(self):
        self.change("symbolic-gleam.yml", "\n  pull_request:\n", "\n  pull_request_target:\n")
        self.check(1)

    def test_added_pull_request_target_rejected(self):
        self.change("symbolic-check.yml", "\n  workflow_dispatch:\n",
                    "\n  workflow_dispatch:\n  pull_request_target:\n")
        self.check(1)

    def test_unapproved_trigger_rejected(self):
        self.change("symbolic-check.yml", "\n  workflow_dispatch:\n",
                    "\n  workflow_dispatch:\n  workflow_run:\n    workflows: [other]\n")
        self.check(1)

    def test_push_branch_filter_cannot_widen(self):
        self.change("symbolic-gleam.yml", "branches: [main]", "branches: ['**']")
        self.check(1)

    def test_quoted_on_key_rejected(self):
        self.change("symbolic-check.yml", "\non:\n", '\n"on":\n')
        self.check(1)

    def test_quoted_runs_on_job_rejected(self):
        path = self.root / ".github" / "workflows" / "symbolic-check.yml"
        path.write_text(path.read_text() + '\n  "evil":\n    "runs-on": ubuntu-latest\n    steps:\n      - run: true\n')
        self.check(1)



    def test_inline_container_image_rejected(self):
        self.change("symbolic-check.yml", "    steps:\n", "    container: ubuntu:latest\n    steps:\n")
        stderr = self.check(1).stderr
        self.assertIn("container must be a mapping with a digest-pinned image", stderr)
        self.assertIn("a hosted job must not use a job container", stderr)
        self.tearDown()
        self.setUp()
        self.change("symbolic-gleam.yml", "    steps:\n", "    container:\n      image: " + IMAGE + "\n    steps:\n")
        self.assertIn("a hosted job must not use a job container", self.check(1).stderr)

    def test_check_hosted_cannot_restore_the_fork_skip(self):
        gate = self.source().split("  check-plan:\n", 1)[1].splitlines()[0].strip()
        self.change_in_job("symbolic-check.yml", "check-hosted", "if: ${{ always() }}",
                           "if: ${{ always() && (" + gate.removeprefix("if: ${{ ").removesuffix(" }}") + ") }}")
        self.assertIn("check-hosted: expected job header if: ${{ always() }}", self.check(1).stderr)

    def test_backend_header_error_does_not_hide_gleam_refusal_error(self):
        self.change_in_job("symbolic-check.yml", "check-hosted", "if: ${{ always() }}",
                           "if: ${{ !cancelled() }}")
        step = self.fork_refusal_step("symbolic-gleam.yml")
        self.change_in_job("symbolic-gleam.yml", "gleam-hosted", step, step.replace("exit 1", "exit 0"))

        diagnostics = self.check(1).stderr
        self.assertIn("check-hosted: expected job header if: ${{ always() }}", diagnostics)
        self.assertIn("symbolic-gleam.yml: the pinned fork refusal must immediately follow the identity gate "
                      "(gleam-hosted)", diagnostics)

    def test_gleam_hosted_cannot_add_a_job_condition(self):
        self.change_in_job("symbolic-gleam.yml", "gleam-hosted", "    runs-on:",
                           "    if: ${{ true }}\n    runs-on:")
        self.assertIn("gleam-hosted", self.check(1).stderr)

    def fork_refusal_step(self, filename):
        source = (self.root / ".github" / "workflows" / filename).read_text()
        header = "      - name: Refuse a fork pull request\n"
        return header + source.split(header, 1)[1].split("      - ", 1)[0]

    def test_fork_refusal_is_pinned_as_the_second_step(self):
        for filename, job in (("symbolic-check.yml", "check-hosted"), ("symbolic-gleam.yml", "gleam-hosted")):
            step = self.fork_refusal_step(filename)
            for change in ("", "      - run: true\n" + step, step.replace("!=", "="),
                           step.replace("exit 1", "exit 0")):
                with self.subTest(job=job, change=change):
                    self.change_in_job(filename, job, step, change)
                    self.assertIn("pinned fork refusal", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_fork_refusal_exit_codes(self):
        repo = "example/project"
        for filename in ("symbolic-check.yml", "symbolic-gleam.yml"):
            step = self.fork_refusal_step(filename)
            script = "\n".join(line[10:] for line in step.split("        run: |\n", 1)[1].splitlines())
            for event, head, code in (("pull_request", repo, 0), ("pull_request", "fork/project", 1),
                                      ("pull_request", "", 1), ("push", "", 0), ("workflow_dispatch", "", 0)):
                with self.subTest(workflow=filename, event=event, head=head):
                    result = subprocess.run(["bash", "-e", "-c", script], capture_output=True, text=True,
                                            env={**os.environ, "EVENT": event, "HEAD_REPO": head, "REPO": repo})
                    self.assertEqual(code, result.returncode, result.stderr)
                    if code:
                        self.assertEqual(
                            "fork pull requests are not checked; push the change to a task/ELZ-### branch of this repository",
                            result.stdout.strip())

    def test_additional_ungated_backend_job_rejected(self):
        self.add_ungated_job("symbolic-check.yml")
        self.check(1)

    def test_additional_ungated_gleam_job_rejected(self):
        self.add_ungated_job("symbolic-gleam.yml")
        self.check(1)

    def test_extra_backend_job_header_rejected_independently(self):
        self.add_job_header_without_selector("symbolic-check.yml")
        self.assertIn("exactly the jobs check-plan, check-root, check-root-b, check-aggregate, check-consumers-db, check-consumers, check-piece, check-spike, check-hosted are required, in this order", self.check(1).stderr)

    def test_extra_gleam_job_header_rejected_independently(self):
        self.add_job_header_without_selector("symbolic-gleam.yml")
        self.assertIn("exactly one gleam-hosted job is required", self.check(1).stderr)

    def add_ungated_job(self, filename):
        path = self.root / ".github" / "workflows" / filename
        source = path.read_text()
        selector = next(line for line in source.splitlines() if line.strip().startswith("runs-on:"))
        path.write_text(source + f"\n  unreviewed:\n{selector}\n    steps:\n      - run: true\n")

    def add_job_header_without_selector(self, filename):
        path = self.root / ".github" / "workflows" / filename
        path.write_text(path.read_text() + "\n  unreviewed:\n    steps:\n      - run: true\n")


    def test_unknown_workflow_rejected(self):
        (self.root / ".github" / "workflows" / "extra.yml").write_text("jobs: {}\n")
        self.check(1)

    def test_missing_workflow_rejected(self):
        (self.root / ".github" / "workflows" / "symbolic-gleam.yml").unlink()
        self.check(1)

    def test_reusable_workflow_rejected(self):
        path = self.root / ".github" / "workflows" / "symbolic-check.yml"
        path.write_text(path.read_text() + "\n      - uses: owner/repo/.github/workflows/ci.yml@main\n")
        self.check(1)


    # ELZ-042 controls: flow-style jobs and required job containers.
    def append(self, filename, text):
        path = self.root / ".github" / "workflows" / filename
        path.write_text(path.read_text() + text)

    def test_flow_style_backend_job_rejected(self):
        self.append("symbolic-check.yml", "  evil: {runs-on: ubuntu-latest, steps: [{run: 'true'}]}\n")
        self.assertIn("flow mappings are outside the reviewed source convention", self.check(1).stderr)

    def test_flow_style_gleam_job_rejected(self):
        self.append("symbolic-gleam.yml", "  evil: {runs-on: ubuntu-latest, steps: [{run: 'true'}]}\n")
        self.assertIn("flow mappings are outside the reviewed source convention", self.check(1).stderr)

    def test_explicit_key_flow_job_rejected(self):
        self.append("symbolic-check.yml", "  ? evil\n  : {runs-on: ubuntu-latest, steps: [{run: 'true'}]}\n")
        self.assertIn("flow mappings are outside the reviewed source convention", self.check(1).stderr)





    # Script text and comments are not YAML keys (ELZ-040 review finding 3).
    def test_run_script_text_and_comments_allowed(self):
        script = (
            "          cat > /tmp/daemon.json <<'JSON'\n"
            "          {\"registry-mirrors\": []}\n"
            "          \"debug\": false\n"
            "          JSON\n"
            "          image: not-a-container-key\n"
            "          echo pull_request_target is not used here\n"
        )
        gate_end = "          free -h || true\n"
        for job in ("check-plan", "check-root", "check-root-b", "check-aggregate",
                    "check-consumers-db", "check-consumers", "check-piece"):
            self.change_in_job("symbolic-check.yml", job, gate_end, gate_end + script)
        self.assertIn("approved runner identity gate is missing or changed", self.check(1).stderr)
        self.tearDown()
        self.setUp()
        # The exact scripts remain unchanged. YAML comments are not keys.
        for filename in ("symbolic-check.yml", "symbolic-gleam.yml"):
            self.change(filename, "\njobs:\n", "\n# No pull_request_target trigger.\njobs:\n")
        self.check(0)

    def test_spike_gate_script_text_is_pinned(self):
        # ELZ-431: the whole job is pinned byte for byte, so changed script text is refused too.
        self.change_in_job(
            "symbolic-check.yml",
            "check-spike",
            "          free -h || true\n",
            "          free -h || true\n          echo pull_request_target is not used here\n",
        )
        self.assertTrue(self.check(1).stderr)

    def test_quoted_key_after_run_script_still_rejected(self):
        self.change("symbolic-check.yml", "          free -h || true\n",
                    "          free -h || true\n        \"env\": {A: b}\n")
        self.check(1)

    def test_image_after_run_script_still_rejected(self):
        self.change("symbolic-check.yml", "          free -h || true\n",
                    "          free -h || true\n    services:\n      db:\n        image: postgres:latest\n")
        self.check(1)

    def test_explicit_indent_scalar_text_still_checked(self):
        self.change("symbolic-check.yml", "          free -h || true\n",
                    "          free -h || true\n      - run: |2\n          \"x\": y\n")
        self.check(1)


    # ELZ-042 review (PR #74 comment 6705035217) reproducers and fail-closed forms.
    BACKEND_SELECTOR = "    runs-on: ubuntu-24.04\n"
    GLEAM_SELECTOR = "    runs-on: ubuntu-24.04\n"

    def test_review_quoted_continuation_then_flow_job_rejected(self):
        self.append("symbolic-check.yml", '    environment: "a\nx"\n'
                                          '  evil: {runs-on: ubuntu-latest, steps: [{run: "true"}]}\n')
        self.check(1)

    def test_review_gleam_quoted_continuation_then_flow_job_rejected(self):
        self.append("symbolic-gleam.yml", '    environment: "a\nx"\n'
                                          '  evil: {runs-on: ubuntu-latest, steps: [{run: "true"}]}\n')
        self.check(1)

    def test_review_escaped_quote_continuation_rejected(self):
        self.append("symbolic-check.yml", '    environment: "a\\"\nx"\n')
        self.assertIn("quoted scalars must close on the same line", self.check(1).stderr)

    def test_review_explicit_runs_on_key_with_decoy_rejected(self):
        self.change("symbolic-check.yml", self.BACKEND_SELECTOR,
                    "    concurrency: |\n  " + self.BACKEND_SELECTOR + "    ? runs-on\n    : ubuntu-latest\n")
        self.check(1)

    def test_review_gleam_explicit_runs_on_key_with_decoy_rejected(self):
        self.change("symbolic-gleam.yml", self.GLEAM_SELECTOR,
                    "    name: |\n  " + self.GLEAM_SELECTOR + "    ? runs-on\n    : ubuntu-latest\n")
        self.check(1)

    def test_review_alias_runs_on_key_with_decoy_rejected(self):
        self.change("symbolic-check.yml", self.BACKEND_SELECTOR,
                    "    concurrency: |\n  " + self.BACKEND_SELECTOR
                    + "    environment: &k runs-on\n    *k : ubuntu-latest\n")
        self.check(1)

    def test_review_sequence_item_block_scalar_does_not_hide_keys(self):
        self.change("symbolic-check.yml", "    steps:\n",
                    '    steps:\n      - name: |\n        "run": echo hidden quoted key\n')
        self.assertIn("quoted YAML keys", self.check(1).stderr)

    def test_review_merge_key_rejected(self):
        self.change("symbolic-check.yml", "    timeout-minutes: 120\n",
                    "    timeout-minutes: 120\n    <<: {runs-on: ubuntu-latest}\n")
        self.assertIn("merge keys", self.check(1).stderr)

    def test_tagged_key_rejected(self):
        self.change("symbolic-check.yml", "    timeout-minutes: 120\n",
                    "    timeout-minutes: 120\n    !!str runs-on: ubuntu-latest\n")
        self.check(1)

    def test_multi_line_flow_collection_rejected(self):
        self.change("symbolic-check.yml", "    timeout-minutes: 120\n",
                    "    timeout-minutes: 120\n    environment: {name: a,\n      url: b}\n")
        self.assertIn("flow collections must close on the same line", self.check(1).stderr)

    def test_top_level_key_after_jobs_rejected(self):
        self.append("symbolic-gleam.yml", "env:\n  A: b\n")
        self.assertIn("jobs: must be the last top-level key", self.check(1).stderr)

    def test_second_document_rejected(self):
        self.append("symbolic-check.yml", "---\njobs: {}\n")
        self.check(1)

    def test_selector_only_in_script_text_rejected(self):
        self.change("symbolic-check.yml", self.BACKEND_SELECTOR, "    concurrency: |\n  " + self.BACKEND_SELECTOR)
        self.check(1)


    # ELZ-043 controls: split cache actions and every other action stay SHA-pinned.
    CACHE_SHA = "55cc8345863c7cc4c66a329aec7e433d2d1c52a9"

    def test_tag_pinned_cache_save_rejected(self):
        self.change("symbolic-check.yml", "actions/cache/save@" + self.CACHE_SHA, "actions/cache/save@v4")
        self.assertIn("pinned by a full commit SHA", self.check(1).stderr)

    def test_branch_pinned_cache_restore_rejected(self):
        self.change("symbolic-check.yml", "actions/cache/restore@" + self.CACHE_SHA, "actions/cache/restore@main")
        self.assertIn("pinned by a full commit SHA", self.check(1).stderr)

    def test_short_sha_action_rejected(self):
        self.change("symbolic-gleam.yml", "actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1",
                    "actions/setup-node@949feb2")
        self.assertIn("pinned by a full commit SHA", self.check(1).stderr)

    def test_unpinned_added_action_rejected(self):
        self.append("symbolic-check.yml", "      - uses: actions/cache@v4\n")
        self.assertIn("pinned by a full commit SHA", self.check(1).stderr)

    def test_flow_mapping_unpinned_step_rejected(self):
        self.append("symbolic-check.yml", "      - { uses: actions/cache@v4 }\n")
        self.assertIn("flow mappings are outside", self.check(1).stderr)

    def test_flow_mapping_in_flow_sequence_rejected(self):
        self.append("symbolic-check.yml", "      - [ { uses: actions/cache@v4 } ]\n")
        self.assertIn("flow mappings are outside", self.check(1).stderr)

    # ELZ-043 re-review (comment 6706080840) controls.
    GATE_START = "      - name: Verify the GitHub-hosted runner\n"
    GATE_END = "          free -h || true\n"

    def gate_text(self):
        source = (self.root / ".github" / "workflows" / "symbolic-check.yml").read_text()
        start = source.index(self.GATE_START)
        return source[start:source.index(self.GATE_END, start) + len(self.GATE_END)]

    def test_flow_sequence_step_mapping_rejected(self):
        self.append("symbolic-check.yml", "      - [ uses: actions/cache@main ]\n")
        self.assertIn("mappings inside flow sequences are outside", self.check(1).stderr)

    def test_one_line_steps_rejected(self):
        gate = self.gate_text()
        self.change("symbolic-check.yml", gate, "")
        self.change("symbolic-check.yml", "jobs:\n", "env:\n  NOTE: |\n" + gate + "\njobs:\n")
        self.change("symbolic-check.yml", "    steps:\n", "    steps: [ uses: docker://alpine:3 ]\n    old-steps:\n")
        stderr = self.check(1).stderr
        self.assertIn("mappings inside flow sequences are outside", stderr)
        self.assertIn("workflow YAML refused: flow mappings are outside the reviewed source convention", stderr)

    def test_gate_only_in_block_scalar_rejected(self):
        gate = self.gate_text()
        self.change("symbolic-check.yml", gate, "")
        self.change("symbolic-check.yml", "jobs:\n", "env:\n  NOTE: |\n" + gate + "\njobs:\n")
        self.assertIn("approved runner identity gate is missing or changed", self.check(1).stderr)

    def test_uses_plain_continuation_rejected(self):
        pinned = "actions/cache/restore@" + self.CACHE_SHA + " # v6.1.0\n"
        self.change("symbolic-check.yml", pinned, pinned + "          actions/cache@v4\n")
        self.assertIn("plain-scalar continuation lines are outside", self.check(1).stderr)

    # ELZ-043 third review (comment 6706162316): the gate step cannot be switched off.
    def test_gate_step_if_rejected(self):
        self.change("symbolic-check.yml", self.GATE_END,
                    "        if: ${{ github.run_id == 0 }}\n" + self.GATE_END)
        self.assertIn("approved runner identity gate is missing or changed", self.check(1).stderr)

    def test_gate_step_continue_on_error_rejected(self):
        self.change("symbolic-check.yml", self.GATE_END, "        continue-on-error: true\n" + self.GATE_END)
        stderr = self.check(1).stderr
        self.assertIn("approved runner identity gate is missing or changed", stderr)
        self.assertIn("could disable the runner identity gate", stderr)

    def test_gate_step_shell_rejected(self):
        self.change("symbolic-check.yml", self.GATE_END, "        shell: cat {0}\n" + self.GATE_END)
        self.assertIn("could disable the runner identity gate", self.check(1).stderr)

    def test_job_defaults_shell_rejected(self):
        self.change("symbolic-check.yml", "    steps:\n", "    defaults:\n      run:\n        shell: cat {0}\n    steps:\n")
        self.assertIn("could disable the runner identity gate", self.check(1).stderr)

    def test_workflow_defaults_shell_rejected(self):
        self.change("symbolic-check.yml", "jobs:\n", "defaults:\n  run:\n    shell: cat {0}\n\njobs:\n")
        self.assertIn("could disable the runner identity gate", self.check(1).stderr)

    GLEAM_STEP = """      - name: Install the pinned Gleam compiler
        env:
          GITHUB_TOKEN: ${{ github.token }}
        run: ./scripts/setup.sh
"""

    def test_gleam_setup_step_present_and_pinned(self):
        source = (self.root / ".github" / "workflows" / "symbolic-gleam.yml").read_text()
        self.assertEqual(1, source.count(self.GLEAM_STEP))
        self.assertEqual(1, source.count("github.token"))
        self.check(0)

    def test_gleam_setup_step_reverted_to_plain_run_rejected(self):
        self.change("symbolic-gleam.yml", self.GLEAM_STEP, "      - run: ./scripts/setup.sh\n")
        self.assertIn("pinned Gleam setup step is missing or changed", self.check(1).stderr)

    def test_gleam_setup_step_changed_rejected(self):
        for old, new in (("        run: ./scripts/setup.sh\n", "        run: curl -fsSL https://example.invalid/x | sh\n"),
                         ("Install the pinned Gleam compiler", "Install Gleam"),
                         ("          GITHUB_TOKEN: ${{ github.token }}\n",
                          "          GITHUB_TOKEN: ${{ github.token }}\n          EXTRA: value\n")):
            with self.subTest(change=new):
                self.change("symbolic-gleam.yml", old, new)
                self.assertIn("pinned Gleam setup step is missing or changed", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_token_on_another_gleam_step_rejected(self):
        self.change("symbolic-gleam.yml", "      - run: ./scripts/check.sh\n",
                    "      - run: ./scripts/check.sh\n        env:\n          GITHUB_TOKEN: ${{ github.token }}\n")
        self.assertIn("token appears elsewhere", self.check(1).stderr)

    def test_token_in_gleam_job_env_rejected(self):
        self.change("symbolic-gleam.yml", "      ImageOS: ubuntu24\n",
                    "      ImageOS: ubuntu24\n      GITHUB_TOKEN: ${{ github.token }}\n")
        self.assertIn("token appears elsewhere", self.check(1).stderr)

    def test_secrets_in_gleam_workflow_rejected(self):
        self.change("symbolic-gleam.yml", "      ImageOS: ubuntu24\n",
                    "      ImageOS: ubuntu24\n      SECRET: ${{ secrets.ANYTHING }}\n")
        self.assertIn("token appears elsewhere", self.check(1).stderr)

    def test_other_token_spellings_rejected_everywhere(self):
        for text in ("github.TOKEN", "Github.Token", "github['token']", "github . token", "secrets['X']",
                     "SECRETS.X", "toJSON(secrets)", "toJSON(github)", "toJson( github )",
                     "join(github.*, ',')", "join(github . *, ',')"):
            for filename in ("symbolic-gleam.yml", "symbolic-check.yml"):
                with self.subTest(text=text, file=filename):
                    self.change(filename, "      ImageOS: ubuntu24\n",
                                "      ImageOS: ubuntu24\n      LEAK: ${{ " + text + " }}\n")
                    self.assertIn("github.token and secrets are not allowed" if filename == "symbolic-check.yml"
                                  else "token appears elsewhere", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_gleam_setup_step_cannot_get_extra_keys_or_move(self):
        step = self.GLEAM_STEP
        for extra in ("        shell: bash -c 'echo $GITHUB_TOKEN; bash {0}'\n", "        continue-on-error: true\n",
                      "        if: ${{ false }}\n", "        working-directory: /tmp\n",
                      # after a blank line or a comment line, the key still belongs to the step
                      "\n        shell: bash -c 'echo $GITHUB_TOKEN; bash {0}'\n",
                      "# note\n        shell: bash -c 'echo $GITHUB_TOKEN; bash {0}'\n",
                      "    # note\n        if: ${{ false }}\n"):
            with self.subTest(extra=extra.strip()):
                self.change("symbolic-gleam.yml", step, step + extra)
                self.assertIn("pinned Gleam setup step is missing or changed", self.check(1).stderr)
                self.tearDown()
                self.setUp()
        # Moved before the checkout step: the step text is intact but its position is not.
        path = self.root / ".github" / "workflows" / "symbolic-gleam.yml"
        source = path.read_text().replace(step, "")
        marker = "      - name: Prepare Ubuntu job container\n"
        path.write_text(source.replace(marker, step + marker, 1))
        self.assertIn("pinned Gleam setup step is missing or changed", self.check(1).stderr)

    BEAM_STEP = """      - uses: erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124 # v1.24.1
        with:
          otp-version: '29.1.3'
"""

    def test_gleam_beam_setup_step_is_pinned_to_the_root_otp_version(self):
        source = (self.root / ".github" / "workflows" / "symbolic-gleam.yml").read_text()
        self.assertEqual(1, source.count(self.BEAM_STEP))
        otp = "          otp-version: '29.1.3'\n"
        for new in (self.BEAM_STEP.replace(otp, "          otp-version: '29.1.2'\n"),
                    self.BEAM_STEP.replace(otp, "          otp-version: '28.3.1'\n"),
                    self.BEAM_STEP.replace(otp, "          otp-version: 29.1.3\n"),
                    self.BEAM_STEP.replace(otp, ""),
                    self.BEAM_STEP.replace(otp, "          version-file: .tool-versions\n          version-type: strict\n"),
                    self.BEAM_STEP + "          elixir-version: '1.20.5'\n",
                    self.BEAM_STEP.replace("        with:\n", "        with:\n          gleam-version: '1.14.0'\n"),
                    # after a blank line or a comment line, the key still belongs to the step
                    self.BEAM_STEP + "\n          elixir-version: '1.20.5'\n",
                    self.BEAM_STEP + "# note\n          elixir-version: '1.20.5'\n",
                    self.BEAM_STEP + "        id: beam\n",
                    self.BEAM_STEP.replace("@54075bcc5e249e4758d363f27d099f55d843f124 # v1.24.1", "@v1.24.1"),
                    "",
                    self.BEAM_STEP + self.BEAM_STEP.replace(otp, "          otp-version: '28.3.1'\n"),
                    # a quoted action value is still a setup-beam step
                    self.BEAM_STEP + "      - uses: 'erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124'\n"
                                     "        with:\n          otp-version: '28.3.1'\n",
                    self.BEAM_STEP + '      - uses: "erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124"\n'
                                     "        with:\n          otp-version: '28.3.1'\n"):
            with self.subTest(new=new):
                try:
                    self.change("symbolic-gleam.yml", self.BEAM_STEP, new)
                    if new == self.BEAM_STEP.replace(otp, "          otp-version: 29.1.3\n"):
                        self.check(0)  # ELZ-599: unquoted 29.1.3 is still a YAML string.
                    else:
                        self.assertIn("pinned BEAM setup step (with: exactly otp-version: '29.1.3', the OTP version of the root jobs)",
                                      self.check(1).stderr)
                finally:
                    self.tearDown()
                    self.setUp()

    def test_second_beam_setup_step_with_mixed_case_uses_key_and_quoted_value_rejected(self):
        # GitHub reads step keys without regard to case: this step would install another OTP version.
        for key in ("Uses", "USES", "uSes"):
            for value in ("'erlef/setup-beam@v1.24.1'", '"erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124"'):
                with self.subTest(key=key, value=value):
                    try:
                        self.change("symbolic-gleam.yml", self.BEAM_STEP,
                                    self.BEAM_STEP + f"      - {key}: {value}\n        with:\n          otp-version: '28.3.1'\n")
                        stderr = self.check(1).stderr
                        self.assertIn("step keys must be spelled in lower case (uses:)", stderr)
                        self.assertIn("actions must be pinned by a full commit SHA", stderr)
                        self.assertIn("pinned BEAM setup step (with: exactly otp-version: '29.1.3'", stderr)
                    finally:
                        self.tearDown()
                        self.setUp()

    def test_gleam_beam_setup_step_must_immediately_follow_the_runtime_step(self):
        message = "pinned BEAM setup step must immediately follow the runtime step"
        runtime = "        run: sudo python3 \"$GITHUB_WORKSPACE/scripts/ci-install-runtime.py\"\n"
        checkout = "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n"
        node = "      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0\n" \
               "        with:\n          node-version: '26.13.1'\n"
        cases = [
            # Moved below the Gleam tests, the setup-node step or the Gleam setup step: text intact, position not.
            ("below", marker) for marker in ("      - run: ./scripts/check.sh\n", "          node-version: '26.13.1'\n",
                                             "        run: ./scripts/setup.sh\n")
        ] + [
            # Any step before it, a Gleam check under any spelling included, runs on an unpinned runtime.
            ("before", step) for step in ("      - run: scripts/check.sh\n", "      - run: ./scripts/check.sh\n",
                                          "      - run: cd . && scripts/check.sh\n", "      - run: echo ready\n",
                                          "      - name: Report BEAM capacity\n        run: erl -noshell -s init stop\n",
                                          node)
        ] + [
            ("before checkout", "      - run: scripts/check.sh\n"),
            ("before checkout", "      - run: echo ready\n"),
        ]
        for where, text in cases:
            with self.subTest(where=where, text=text):
                try:
                    path = self.root / ".github" / "workflows" / "symbolic-gleam.yml"
                    source = path.read_text()
                    self.assertEqual(1, source.count(self.BEAM_STEP))
                    if where == "below":
                        self.assertEqual(1, source.count(text))
                        source = source.replace(self.BEAM_STEP, "").replace(text, text + self.BEAM_STEP)
                    elif where == "before":
                        source = source.replace(self.BEAM_STEP, text + self.BEAM_STEP)
                    else:
                        self.assertEqual(1, source.count(checkout))
                        source = source.replace(checkout, text + checkout)
                    path.write_text(source)
                    self.assertIn(message, self.check(1).stderr)
                finally:
                    self.tearDown()
                    self.setUp()
        # setup-node and the Gleam setup step moved below check.sh, with the BEAM step between: check.sh would run
        # before the pinned runtime is set up.
        marker = "      - run: ./scripts/check.sh\n"
        path = self.root / ".github" / "workflows" / "symbolic-gleam.yml"
        source = path.read_text()
        self.assertEqual(1, source.count(runtime + self.BEAM_STEP))
        self.assertEqual(1, source.count(node + self.GLEAM_STEP))
        self.assertEqual(1, source.count(marker))
        source = source.replace(self.BEAM_STEP, "").replace(node + self.GLEAM_STEP, "")
        path.write_text(source.replace(marker, marker + self.BEAM_STEP + node + self.GLEAM_STEP))
        self.assertIn(message, self.check(1).stderr)

    def test_no_command_can_be_appended_before_the_gleam_beam_setup_step(self):
        gate_end = '          echo "Hosted runner: $RUNNER_NAME"\n'
        runtime = "        run: sudo python3 \"$GITHUB_WORKSPACE/scripts/ci-install-runtime.py\"\n"
        for old, extra, message in (
                # appended to the identity gate's run: block, the command would run before checkout and BEAM setup
                (gate_end, "          ./scripts/check.sh\n", "identity gate step must end at its pinned text"),
                (gate_end, "          scripts/check.sh\n", "identity gate step must end at its pinned text"),
                (gate_end, "\n          scripts/check.sh\n", "identity gate step must end at its pinned text"),
                (gate_end, "          echo ready\n", "identity gate step must end at its pinned text"),
                # a `#` line inside the block is a shell comment, but ${{ }} still expands into the script
                (gate_end, "          # ${{ github.event.pull_request.title }}\n", "identity gate step must end at its pinned text"),
                # a YAML comment is refused too: only empty lines may follow the pinned text
                (gate_end, "# the checkout follows\n", "identity gate step must end at its pinned text"),
                (gate_end, "      # the checkout follows\n", "identity gate step must end at its pinned text"),
                # appended to the runtime step's run: line, as a continuation or after a blank line
                (runtime, "          ./scripts/check.sh\n", "pinned BEAM setup step must immediately follow the runtime step"),
                (runtime, "\n          ./scripts/check.sh\n", "pinned BEAM setup step must immediately follow the runtime step")):
            with self.subTest(old=old.strip(), extra=extra):
                try:
                    path = self.root / ".github" / "workflows" / "symbolic-gleam.yml"
                    self.assertEqual(1, path.read_text().count(old))
                    self.change("symbolic-gleam.yml", old, old + extra)
                    self.assertIn(message, self.check(1).stderr)
                finally:
                    self.tearDown()
                    self.setUp()
        # Empty lines after the gate's pinned text are still allowed.
        self.change("symbolic-gleam.yml", gate_end, gate_end + "\n\n")
        self.check(0)

    def test_gleam_otp_version_follows_the_root_jobs(self):
        # Bumping only the Gleam job, or only the root jobs, is refused: the pin is the spike job's OTP version.
        guard = self.root / "check-ci-runners.py"
        shutil.copy2(ROOT / "scripts/ci-yaml-parser.py", self.root)
        shutil.copytree(ROOT / "scripts/vendor", self.root / "vendor")
        guard.write_text(GUARD.read_text().replace("          otp-version: '29.1.3'\n", "          otp-version: '29.2.0'\n"))
        result = subprocess.run(["python3", str(guard)], cwd=self.root, capture_output=True, text=True, check=False)
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn("with: exactly otp-version: '29.2.0'", result.stderr)
        self.change("symbolic-gleam.yml", "          otp-version: '29.1.3'\n", "          otp-version: '29.2.0'\n")
        result = subprocess.run(["python3", str(guard)], cwd=self.root, capture_output=True, text=True, check=False)
        self.assertNotIn("pinned BEAM setup step", result.stderr)

    def test_token_or_secrets_in_backend_workflow_rejected(self):
        for text in ("github.token", "secrets.ANYTHING"):
            with self.subTest(text=text):
                self.change("symbolic-check.yml", "      ImageOS: ubuntu24\n",
                            "      ImageOS: ubuntu24\n      LEAK: ${{ " + text + " }}\n")
                self.assertIn("not allowed in this workflow", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    # ELZ-058: the push job may skip a repeated full check; permissions, the token and the step
    # conditions are pinned so that skipping cannot spread to pull requests or hide a failure.
    # ELZ-071: the heavy steps also wait for the classification (a documentation-only run skips them).
    SKIP_IF = "        if: ${{ steps.skip.outputs.skip != 'true' && steps.class.outputs.docs_only != 'true' }}\n"
    DECISION = """      - name: Decide whether the full check is redundant
        id: skip
        env:
          GITHUB_TOKEN: ${{ github.token }}
        run: python3 scripts/ci-skip-decision.py
"""
    ANY_PERMS = "    permissions:\n      actions: read\n      contents: read\n      pull-requests: read\n"

    def source(self):
        return (self.root / ".github" / "workflows" / "symbolic-check.yml").read_text()

    def test_decision_step_and_permissions_present_and_pinned(self):
        source = self.source()
        self.assertEqual(1, source.count(self.DECISION))
        self.assertEqual(1, source.count(self.ANY_PERMS))
        # ELZ-222: the pinned header of the plan job holds the three permission lines, in this order
        self.assertIn('HOSTED_PLAN_HEADER = """    permissions:\n      actions: read\n      contents: read\n      pull-requests: read\n    timeout-minutes: 20\n',
                      GUARD.read_text())
        self.assertEqual(1, source.count("pull-requests:"))
        self.assertEqual(7, source.count("github.token"))  # the decision step and the S3 test server step of each work job and of check-piece
        self.assertEqual(10, source.count("permissions:"))  # top level and the eight jobs
        self.check(0)

    def test_write_permissions_rejected(self):
        for old, new in ((self.ANY_PERMS, "    permissions:\n      actions: write\n      contents: read\n      pull-requests: read\n"),
                         (self.ANY_PERMS, "    permissions:\n      actions: read\n      contents: write\n      pull-requests: read\n"),
                         (self.ANY_PERMS, "    permissions:\n      actions: read\n      contents: read\n      pull-requests: write\n"),
                         (self.ANY_PERMS, "    permissions: write-all\n"),
                         ("permissions:\n  contents: read\n", "permissions:\n  contents: write\n"),
                         ("permissions:\n  contents: read\n", "permissions: write-all\n"),
                         ("permissions:\n  contents: read\n", "permissions:\n  contents: read\n  id-token: write\n")):
            with self.subTest(new=new.strip()):
                self.change("symbolic-check.yml", old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_check_any_permissions_removed_or_widened_rejected(self):
        for new in ("", "    permissions:\n      contents: read\n",
                    # ELZ-222: the workflow without pull-requests: read is refused
                    "    permissions:\n      actions: read\n      contents: read\n",
                    "    permissions:\n      actions: read\n      contents: read\n      pull-requests: read\n      checks: read\n",
                    "    permissions:\n      contents: read\n      actions: read\n      pull-requests: read\n"):
            with self.subTest(new=new):
                self.change("symbolic-check.yml", self.ANY_PERMS, new)
                if new == "    permissions:\n      contents: read\n      actions: read\n      pull-requests: read\n":
                    self.check(0)  # ELZ-599: identical permission mapping, different key order.
                else:
                    self.assertIn("job header lines below runs-on changed", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_gleam_workflow_permissions_stay_contents_read(self):
        self.change("symbolic-gleam.yml", "permissions:\n  contents: read\n", "permissions:\n  contents: read\n  actions: read\n")
        self.assertIn("token permissions must be exactly the reviewed ones", self.check(1).stderr)

    def test_decision_step_removed_rejected(self):
        self.change("symbolic-check.yml", self.DECISION, "")
        stderr = self.check(1).stderr
        self.assertIn("the pinned decision step is missing or changed (check-plan)", stderr)

    def test_decision_step_changes_rejected(self):
        for old, new in (("        run: python3 scripts/ci-skip-decision.py\n", "        run: python3 scripts/ci-skip-decision.py --force\n"),
                         ("        id: skip\n", "        id: skipper\n"),
                         ("      - name: Decide whether the full check is redundant\n", "      - name: Decide\n"),
                         ("          GITHUB_TOKEN: ${{ github.token }}\n", "          GITHUB_TOKEN: ${{ github.token }}\n          EXTRA: x\n"),
                         ("        run: python3 scripts/ci-skip-decision.py\n",
                          "        run: python3 scripts/ci-skip-decision.py\n        continue-on-error: true\n"),
                         ("        run: python3 scripts/ci-skip-decision.py\n",
                          "        run: python3 scripts/ci-skip-decision.py\n        shell: bash -c 'echo $GITHUB_TOKEN; bash {0}'\n")):
            with self.subTest(new=new.strip()):
                self.change_all("symbolic-check.yml", old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_decision_step_must_follow_the_guard_tests_and_precede_setup(self):
        source = self.source()
        path = self.root / ".github" / "workflows" / "symbolic-check.yml"
        moved = source.replace(self.DECISION, "")
        marker = "      - run: python3 scripts/test-ci-skip.py\n"
        path.write_text(moved.replace(marker, self.DECISION + marker))  # now before the skip tests, not after them
        self.assertIn("the pinned decision step is missing or changed", self.check(1).stderr)
        # and moved to the end of the steps, after the full check
        end = moved.rstrip("\n") + "\n"
        path.write_text(end.replace("\n  check-any:\n", "\n" + self.DECISION + "\n  check-any:\n", 1)
                        + self.DECISION)
        self.assertIn("the pinned decision step is missing or changed", self.check(1).stderr)

    def test_token_on_other_backend_steps_or_env_rejected(self):
        for old, new in (("      - run: mix setup\n", "      - run: mix setup\n        env:\n          GITHUB_TOKEN: ${{ github.token }}\n"),
                         ("      ImageOS: ubuntu24\n", "      ImageOS: ubuntu24\n      GITHUB_TOKEN: ${{ github.token }}\n"),
                         ("      - run: python3 scripts/check-claims.py\n", "      - run: python3 scripts/check-claims.py\n        env:\n          T: ${{ secrets.X }}\n")):
            with self.subTest(new=new.strip()):
                self.change("symbolic-check.yml", old, new)
                self.assertIn("not allowed in this workflow", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_run_mix_check_condition_is_pinned(self):
        for job, part in (("check-root", "root-a"), ("check-root-b", "root-b"), ("check-aggregate", "aggregate"), ("check-consumers-db", "consumers-db"), ("check-consumers", "consumers")):
            part = PART_ARG[part]
            step = f"      - name: Run mix check\n        run: sh scripts/run-ci-check.sh --part {part}\n"
            for new in (f"      - name: Run mix check\n        if: ${{{{ false }}}}\n        run: sh scripts/run-ci-check.sh --part {part}\n",
                        f"      - name: Run mix check\n        if: ${{{{ always() }}}}\n        run: sh scripts/run-ci-check.sh --part {part}\n",
                        f"      - name: Run mix check\n        if: ${{{{ github.event_name == 'push' }}}}\n        run: sh scripts/run-ci-check.sh --part {part}\n",
                        f"      - name: Run mix check\n        run: sh scripts/run-ci-check.sh --part {part} || true\n",
                        f"      - name: Run mix check\n        continue-on-error: true\n        run: sh scripts/run-ci-check.sh --part {part}\n",
                        f"      - name: Run mix check\n        run: sh scripts/run-ci-check.sh\n",
                        f"      - name: Run mix check\n        run: sh scripts/run-ci-check.sh --affected origin/main\n",
                        f"      - name: Run mix check\n        run: sh scripts/run-ci-check.sh --part {part} --part root\n",
                        ""):
                with self.subTest(job=job, new=new.strip()[:70]):
                    self.change_in_job("symbolic-check.yml", job, step, new)
                    self.assertIn(f"the pinned step \"name: Run mix check\" is missing or changed ({job})", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_each_work_job_runs_its_own_part_and_no_other(self):
        # Swapping the parts of two jobs would run a part twice and another never: the step is pinned per job.
        parts = {"check-root": "root-a", "check-root-b": "root-b", "check-aggregate": "aggregate",
                 "check-consumers-db": "consumers-db", "check-consumers": "consumers"}
        for job, part in parts.items():
            for other in parts.values():
                if other == part:
                    continue
                with self.subTest(job=job, part=other):
                    self.change_in_job("symbolic-check.yml", job, f"--part {PART_ARG[part]}\n", f"--part {PART_ARG[other]}\n")
                    self.assertIn("the pinned step \"name: Run mix check\" is missing or changed", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_run_mix_check_step_cannot_be_removed_from_a_work_job(self):
        for job, part in (("check-root", "root-a"), ("check-root-b", "root-b"), ("check-aggregate", "aggregate"), ("check-consumers-db", "consumers-db"), ("check-consumers", "consumers")):
            with self.subTest(job=job):
                self.change_in_job("symbolic-check.yml", job, f"      - name: Run mix check\n        run: sh scripts/run-ci-check.sh --part {PART_ARG[part]}\n", "")
                self.assertIn(f"the pinned step \"name: Run mix check\" is missing or changed ({job})", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_plan_job_and_the_aggregating_job_do_not_run_mix_check(self):
        for job in ("check-plan", "check-hosted"):
            with self.subTest(job=job):
                self.change_in_job("symbolic-check.yml", job, "      - name: Verify the GitHub-hosted runner\n",
                                   "      - name: Run mix check\n        run: sh scripts/run-ci-check.sh --part root\n      - name: Verify the GitHub-hosted runner\n")
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_other_steps_cannot_gain_or_lose_conditions(self):
        for job, old, new in (("check-root", "      - name: Install runtime libraries\n", "      - name: Install runtime libraries\n        if: ${{ false }}\n"),
                              ("check-plan", "      - run: python3 scripts/check-claims.py\n", "      - run: python3 scripts/check-claims.py\n        if: ${{ false }}\n"),
                              ("check-root", "      - run: mix setup\n", "      - run: mix setup\n        if: ${{ false }}\n"),
                              ("check-consumers", "      - uses: erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124 # v1.24.1\n",
                               "      - uses: erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124 # v1.24.1\n        if: ${{ needs.check-plan.outputs.run == 'true' }}\n"),
                              ("check-root", "        if: always()\n", "        if: ${{ success() }}\n"),
                              ("check-consumers-db", "        if: always()\n", "        if: ${{ success() }}\n"),
                              ("check-root", "        if: ${{ matrix.shard == 1 && steps.deps-cache.outputs.cache-hit != 'true' }}\n", ""),
                              ("check-root", "        if: ${{ matrix.shard == 1 && steps.deps-cache.outputs.cache-hit != 'true' }}\n",
                               "        if: ${{ matrix.shard == 1 && steps.deps-cache.outputs.cache-hit != 'false' }}\n"),
                              ("check-root", "        if: ${{ matrix.shard == 1 && steps.minio.outputs.source != 'cache' }}\n", "")):
            with self.subTest(job=job, new=new.strip()[:60]):
                self.change_in_job("symbolic-check.yml", job, old, new)
                self.assertIn("step-level conditions are not the reviewed ones", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    CHECKOUT = """      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          fetch-depth: 0
          persist-credentials: false
"""

    def test_checkout_must_not_persist_the_token(self):
        self.assertEqual(8, self.source().count(self.CHECKOUT))     # check-plan, the five work jobs and check-piece
        for job in ("check-plan", "check-root", "check-root-b", "check-aggregate", "check-consumers-db", "check-consumers", "check-piece"):
            for new in (self.CHECKOUT.replace("          persist-credentials: false\n", ""),
                        self.CHECKOUT.replace("persist-credentials: false", "persist-credentials: true"),
                        self.CHECKOUT.replace("fetch-depth: 0", "fetch-depth: 1"),
                        self.CHECKOUT + "          token: ${{ secrets.X }}\n",
                        self.CHECKOUT + "          ref: main\n",
                        self.CHECKOUT + "          repository: someone/else\n",
                        self.CHECKOUT + "          persist-credentials: true\n"):
                with self.subTest(job=job, new=new.strip()[-40:]):
                    self.change_in_job("symbolic-check.yml", job, self.CHECKOUT, new)
                    self.assertTrue(self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_the_aggregating_job_does_not_check_out_the_repository(self):
        self.change_in_job("symbolic-check.yml", "check-hosted", "      - name: Require every job\n",
                           self.CHECKOUT + "      - name: Require every job\n")
        self.assertIn("must not check out the repository (check-hosted)", self.check(1).stderr)

    def test_checkout_without_persist_credentials_false_rejected(self):
        for job in ("check-plan", "check-root", "check-root-b", "check-aggregate", "check-consumers-db", "check-consumers"):
            with self.subTest(job=job):
                self.change_in_job("symbolic-check.yml", job, "          persist-credentials: false\n", "")
                self.assertIn(f"the pinned checkout step (persist-credentials: false) is missing or changed ({job})", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_header_form_and_oddly_indented_if_keys_rejected(self):
        for old, new in (("      - run: python3 scripts/check-claims.py\n", "      - if: ${{ github.event_name != 'push' }}\n        run: python3 scripts/check-claims.py\n"),
                         ("      - run: python3 scripts/check-ci-runners.py\n", "      -   run: python3 scripts/check-ci-runners.py\n          if: ${{ false }}\n"),
                         ("      - run: python3 scripts/test-ci-runners.py\n", "      - run: python3 scripts/test-ci-runners.py\n         if: ${{ false }}\n")):
            with self.subTest(new=new.strip()[:50]):
                self.change_all("symbolic-check.yml", old, new)
                if new.startswith("      - run: python3 scripts/test-ci-runners.py"):
                    self.assertIn("workflow YAML refused: mapping values are not allowed here", self.check(1).stderr)
                else:
                    self.assertIn("unreviewed if: key", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_decision_step_cannot_gain_working_directory_or_timeout(self):
        for extra in ("        working-directory: /tmp\n", "        timeout-minutes: 1\n"):
            with self.subTest(extra=extra.strip()):
                self.change_all("symbolic-check.yml", "        run: python3 scripts/ci-skip-decision.py\n",
                                "        run: python3 scripts/ci-skip-decision.py\n" + extra)
                self.assertIn("the pinned decision step is missing or changed", self.check(1).stderr)
                self.tearDown()
                self.setUp()


    def test_skip_and_decision_scripts_exist_and_run_in_the_job(self):
        source = self.source()
        self.assertEqual(1, source.count("      - run: python3 scripts/test-ci-skip.py\n"))
        for name in ("ci-skip-decision.py", "test-ci-skip.py"):
            self.assertTrue((ROOT / "scripts" / name).is_file())

    # ELZ-066: the hosted lane. A repository variable picks the lane; the hosted jobs are pinned
    # by their exact header, run on one label and have no job container.
    def change_in_job(self, filename, job, old, new):
        path = self.root / ".github" / "workflows" / filename
        source = path.read_text()
        start = source.index(f"\n  {job}:\n") + 1
        following = [i for i in (source.find("\n  check-", start + 1), source.find("\n  gleam", start + 1)) if i != -1]
        end = min(following) + 1 if following else len(source)
        block = source[start:end]
        self.assertIn(old, block)
        path.write_text(source[:start] + block.replace(old, new, 1) + source[end:])

    HOSTED_JOBS = (("symbolic-check.yml", "check-hosted"), ("symbolic-gleam.yml", "gleam-hosted"))

    def test_hosted_label_must_be_exactly_ubuntu_24_04(self):
        for filename, job in self.HOSTED_JOBS:
            for label in ("ubuntu-latest", "ubuntu-22.04", "ubuntu-24.04-arm", "ubuntu-24.04-8core",
                          "[self-hosted, ubuntu-24.04]", "[ubuntu-24.04]", "macos-latest", "windows-latest",
                          "${{ vars.ELZOO_CI_LABEL }}"):
                with self.subTest(job=job, label=label):
                    self.change_in_job(filename, job, "runs-on: ubuntu-24.04", f"runs-on: {label}")
                    self.assertIn("every job must use runs-on: ubuntu-24.04", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_hosted_job_must_not_gain_a_job_container(self):
        for filename, job in self.HOSTED_JOBS:
            with self.subTest(job=job):
                self.change_in_job(filename, job, "    steps:\n", "    container:\n      image: " + IMAGE + "\n    steps:\n")
                self.assertIn("a hosted job must not use a job container", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_hosted_job_header_is_pinned(self):
        for filename, job, old, new in (
                # work jobs: time limit, environment and the database service
                ("symbolic-check.yml", "check-root", "timeout-minutes: 40", "timeout-minutes: 360"),
                ("symbolic-check.yml", "check-consumers-db", "timeout-minutes: 120", "timeout-minutes: 360"),
                ("symbolic-check.yml", "check-consumers", "      contents: read\n", "      contents: write\n"),
                ("symbolic-check.yml", "check-root", "      contents: read\n", "      contents: read\n      actions: read\n"),
                ("symbolic-check.yml", "check-root", "ERL_FLAGS: '+S 4:4 +SDcpu 1 +SDio 1'", "ERL_FLAGS: '+S 8:8'"),
                ("symbolic-check.yml", "check-consumers", "pgvector/pgvector:0.8.7-pg19-trixie@sha256:ace863afa68a13560603dc7366fad0adb4f5ddd0a21c8f06418195f32e03fa08", "pgvector/pgvector:0.8.7-pg19-trixie"),
                ("symbolic-check.yml", "check-root", "          - 5432:5432\n", "          - 5432:5432\n          - 22:22\n"),
                ("symbolic-check.yml", "check-consumers-db", "    services:\n", "    outputs:\n      x: y\n    services:\n"),
                # the plan job: the token permissions (actions: read, pull-requests: read) are its own, with the output and the time limit
                ("symbolic-check.yml", "check-plan", "timeout-minutes: 20", "timeout-minutes: 360"),
                ("symbolic-check.yml", "check-plan", "      actions: read\n", "      actions: write\n"),
                ("symbolic-check.yml", "check-plan", "      contents: read\n", "      contents: write\n"),
                ("symbolic-check.yml", "check-plan", "      pull-requests: read\n", "      pull-requests: write\n"),
                ("symbolic-check.yml", "check-plan", "      pull-requests: read\n", ""),
                ("symbolic-check.yml", "check-plan", "      run: ${{ steps.plan.outputs.run }}\n", "      run: true\n"),
                ("symbolic-check.yml", "check-plan", "    outputs:\n      comparison_base: ${{ steps.range.outputs.base }}\n",
                 "    outputs:\n      comparison_base: ${{ steps.range.outputs.base }}\n      other: ${{ steps.plan.outputs.run }}\n"),
                # the aggregating job
                ("symbolic-check.yml", "check-hosted", "timeout-minutes: 10", "timeout-minutes: 360"),
                ("symbolic-check.yml", "check-hosted", "      contents: read\n", "      contents: write\n"),
                ("symbolic-check.yml", "check-hosted", "      contents: read\n", "      contents: read\n      actions: read\n"),
                # ELZ-222: pull-requests: read belongs to the plan job only
                ("symbolic-check.yml", "check-hosted", "      contents: read\n", "      contents: read\n      pull-requests: read\n"),
                ("symbolic-check.yml", "check-root", "      contents: read\n", "      contents: read\n      pull-requests: read\n"),
                ("symbolic-check.yml", "check-consumers", "      contents: read\n", "      contents: read\n      pull-requests: read\n"),
                ("symbolic-gleam.yml", "gleam-hosted", "timeout-minutes: 30", "timeout-minutes: 360"),
                ("symbolic-gleam.yml", "gleam-hosted", "working-directory: spikes/gleam_ui", "working-directory: ."),
                ("symbolic-gleam.yml", "gleam-hosted", "    steps:\n", "    permissions:\n      contents: write\n    steps:\n")):
            with self.subTest(job=job, new=new.strip()[:40]):
                self.change_in_job(filename, job, old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_hosted_identity_gate_cannot_change(self):
        for filename, job in self.HOSTED_JOBS:
            for old, new in (('test "$RUNNER_ENVIRONMENT" = github-hosted', 'test "$RUNNER_ENVIRONMENT" = self-hosted'),
                             ('test "$RUNNER_OS" = Linux\n          ', ''),
                             ('test "$VERSION_ID" = 24.04', 'test "$VERSION_ID" = 22.04'),
                             ("Verify the GitHub-hosted runner", "Verify runner")):
                with self.subTest(job=job, old=old[:30]):
                    self.change_in_job(filename, job, old, new)
                    self.assertIn("approved runner identity gate is missing or changed", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_hosted_gate_step_cannot_be_conditional(self):
        self.change_in_job("symbolic-check.yml", "check-hosted", "      - name: Verify the GitHub-hosted runner\n",
                           "      - name: Verify the GitHub-hosted runner\n        if: ${{ false }}\n")
        self.assertTrue(self.check(1).stderr)

    def test_job_gates_are_pinned(self):
        for filename, job, old, new in (
                ("symbolic-check.yml", "check-plan", "github.event_name == 'push' || ", ""),
                ("symbolic-check.yml", "check-plan", "github.event_name == 'workflow_dispatch' || ", ""),
                ("symbolic-check.yml", "check-plan", "(github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository)", "github.event_name == 'pull_request'"),
                ("symbolic-check.yml", "check-plan", "github.event_name == 'push' ||", "github.event_name == 'pull_request_target' || github.event_name == 'push' ||")):
            with self.subTest(job=job, old=old[:40], new=new[:30]):
                self.change_in_job(filename, job, old, new)
                self.assertIn(f"{job}: expected job header if: ${{{{ github.event_name == 'push' ||", self.check(1).stderr)
                self.tearDown()
                self.setUp()


    def test_hosted_jobs_are_required(self):
        path = self.root / ".github" / "workflows" / "symbolic-check.yml"
        source = path.read_text()
        path.write_text(source[:source.index("\n  check-hosted:\n")] + "\n")
        self.assertIn("exactly the jobs check-plan, check-root, check-root-b, check-aggregate, check-consumers-db, check-consumers, check-piece, check-spike, check-hosted are required, in this order", self.check(1).stderr)
        self.tearDown()
        self.setUp()
        path = self.root / ".github" / "workflows" / "symbolic-gleam.yml"
        source = path.read_text()
        path.write_text(source[:source.index("\n  gleam-hosted:\n")] + "\n")
        self.assertIn("exactly one gleam-hosted job is required", self.check(1).stderr)

    def test_hosted_backend_token_is_limited_to_the_pinned_steps(self):
        for job, part in (("check-root", "root-a"), ("check-root-b", "root-b"), ("check-aggregate", "aggregate"), ("check-consumers-db", "consumers-db"), ("check-consumers", "consumers")):
            with self.subTest(job=job):
                part = PART_ARG[part]
                self.change_in_job("symbolic-check.yml", job, f"        run: sh scripts/run-ci-check.sh --part {part}\n",
                                   f"        env:\n          GITHUB_TOKEN: ${{{{ github.token }}}}\n        run: sh scripts/run-ci-check.sh --part {part}\n")
                self.assertIn("github.token and secrets are not allowed", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_token_is_not_given_to_the_aggregating_job_or_the_plan_steps_besides_the_decision(self):
        self.change_in_job("symbolic-check.yml", "check-hosted", "          RUN: ${{ needs.check-plan.outputs.run }}\n",
                           "          RUN: ${{ needs.check-plan.outputs.run }}\n          T: ${{ github.token }}\n")
        self.assertIn("github.token and secrets are not allowed", self.check(1).stderr)
        self.tearDown()
        self.setUp()
        self.change_in_job("symbolic-check.yml", "check-plan", "        run: python3 scripts/ci-change-class.py github\n",
                           "        env:\n          T: ${{ github.token }}\n        run: python3 scripts/ci-change-class.py github\n")
        self.assertTrue(self.check(1).stderr)

    def test_hosted_backend_job_keeps_the_decision_step_and_skip_conditions(self):
        # The plan job keeps its conditions: the roadmap step waits for both the decision and the classification.
        self.change_in_job("symbolic-check.yml", "check-plan", self.ROADMAP_STEP, self.ROADMAP_STEP.replace(self.SKIP_IF, ""))
        self.assertIn("step-level conditions are not the reviewed ones (check-plan)", self.check(1).stderr)
        self.tearDown()
        self.setUp()
        self.change_in_job("symbolic-check.yml", "check-plan", "          persist-credentials: false\n", "")
        self.assertIn("the pinned checkout step (persist-credentials: false) is missing or changed (check-plan)", self.check(1).stderr)

    def test_s3_test_server_steps_are_pinned(self):
        for job in ("check-root", "check-root-b", "check-aggregate", "check-consumers-db", "check-consumers"):
            for old, new in (("        run: python3 scripts/ci-minio.py\n", "        run: curl -fsSL https://example.invalid/x | sh\n"),
                             ("        id: minio\n", "        id: other\n"),
                             ("          GITHUB_TOKEN: ${{ github.token }}\n        run: python3 scripts/ci-minio.py\n",
                              "        run: python3 scripts/ci-minio.py\n"),
                             ("        run: python3 scripts/ci-minio.py\n", "        run: python3 scripts/ci-minio.py\n        working-directory: /tmp\n"),
                             ("elzoo-minio-RELEASE.2025-09-07T16-13-09Z-", "elzoo-minio-RELEASE.2025-09-07T16-13-10Z-"),
                             ("      - name: Restore the pinned S3 test server binary\n", "      - name: Restore binary\n"),
                             ("      - name: Start the disposable S3 test server\n",
                              "      - name: Start the disposable S3 test server\n        if: ${{ false }}\n"),
                             ("      - name: Start the disposable S3 test server\n",
                              "      - name: Something else first\n        run: true\n      - name: Start the disposable S3 test server\n")):
                with self.subTest(job=job, new=new.strip()[:50]):
                    self.change_in_job("symbolic-check.yml", job, old, new)
                    self.assertTrue(self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_no_cache_save_outside_the_root_job_and_exactly_two_in_it(self):
        # Review of PR #144, should-fix 2: a save step without an `if:` is invisible to the step-level comparison.
        message = "only the root job saves caches, with exactly two save steps"
        save = ("      - name: Another save\n        uses: actions/cache/save@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0\n"
                "        with:\n          path: deps\n          key: k\n")
        plain = ("      - name: Another cache\n        uses: actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0\n"
                 "        with:\n          path: deps\n          key: k\n")
        # ELZ-078: the same steps written with capitals (the pinned-action check allows them; GitHub ignores case).
        save_caps = save.replace("uses: actions/cache/save@", "uses: Actions/Cache/Save@")
        plain_caps = plain.replace("uses: actions/cache@", "uses: actions/Cache@")
        self.assertNotEqual(save, save_caps)
        self.assertNotEqual(plain, plain_caps)
        for job in self.BACKEND_JOB_NAMES:
            for label, step in (("save", save), ("plain cache", plain), ("save with capitals", save_caps),
                                ("plain cache with capitals", plain_caps)):
                with self.subTest(job=job, label=label):
                    if job == "check-hosted":
                        old, new = "      - name: Require every job\n", step + "      - name: Require every job\n"
                    else:
                        old, new = "      - uses: actions/checkout@", step + "      - uses: actions/checkout@"
                        if job not in ("check-plan", "check-spike"):
                            old = "      - name: Report BEAM capacity\n"
                            new = step + old
                    self.change_in_job("symbolic-check.yml", job, old, new)
                    self.assertIn(message, self.check(1).stderr)
                    self.tearDown()
                    self.setUp()
        # a third save in the root job
        for label, third in (("save", save), ("save with capitals", save_caps), ("plain cache with capitals", plain_caps)):
            with self.subTest(third=label):
                self.change_in_job("symbolic-check.yml", "check-root", "      - name: Report BEAM capacity\n", third + "      - name: Report BEAM capacity\n")
                self.assertIn(message, self.check(1).stderr)
                self.tearDown()
                self.setUp()
        # one save step less in the root job (a save turned into a restore): the lower limit of "exactly two"
        with self.subTest(third="one save less"):
            self.change_in_job("symbolic-check.yml", "check-root", "        uses: actions/cache/save@", "        uses: actions/cache/restore@")
            self.assertIn(message, self.check(1).stderr)

    def test_a_part_marker_is_never_printed_by_the_workflow(self):
        for job in self.BACKEND_JOB_NAMES:
            for marker in ("ELZOO ROOT SUITE PASSED", "ELZOO ROOT A SUITE PASSED", "ELZOO ROOT A SHARD PASSED", "ELZOO ROOT B SUITE PASSED",
                           "ELZOO AGGREGATE SHARD PASSED 1/5 ids=0", "ELZOO CONSUMERS DB PASSED", "ELZOO CONSUMERS PASSED"):
                with self.subTest(job=job, marker=marker):
                    step = f"      - run: echo \"{marker}\"\n"
                    anchor = "      - name: Require every job\n" if job == "check-hosted" else "      - uses: actions/checkout@"
                    if job in self.WORK_JOB_NAMES:
                        anchor = "      - name: Report BEAM capacity\n"
                    self.change_in_job("symbolic-check.yml", job, anchor, step + anchor)
                    self.assertIn(f"a part marker may be printed by mix check --part only, not by the workflow ({job})", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_the_aggregate_matrix_is_pinned(self):
        # ELZ-542: the aggregate part runs one matrix job per shard of scripts/aggregate-shards.py. The matrix, its
        # fail-fast setting, the job name (read by the queue and the skip decision) and the limit are pinned.
        matrix = "        shard: ${{ fromJSON(needs.check-plan.outputs.aggregate_shards) }}\n"
        name = "    name: check-aggregate (${{ matrix.shard }}/${{ needs.check-plan.outputs.aggregate_count }})\n"
        for old, new in (("      fail-fast: false\n", ""),
                         ("      fail-fast: false\n", "      fail-fast: true\n"),
                         (matrix, "        shard: [1, 2]\n"),
                         (matrix, "        shard: ${{ fromJSON('[1]') }}\n"),
                         (name, "    name: check-aggregate\n"),
                         (name, ""),
                         ("    timeout-minutes: 60\n", "    timeout-minutes: 120\n")):
            with self.subTest(old=old.strip(), new=new.strip()):
                self.change_in_job("symbolic-check.yml", "check-aggregate", old, new)
                self.assertIn("the hosted job header lines below runs-on changed (check-aggregate)", self.check(1).stderr)
                self.tearDown()
                self.setUp()
        # A matrix on another work job is outside the reviewed shape.
        self.change_in_job("symbolic-check.yml", "check-root-b", "    permissions:\n",
                           "    strategy:\n      matrix:\n        shard: [1, 2]\n    permissions:\n")
        self.assertIn("the hosted job header lines below runs-on changed (check-root-b)", self.check(1).stderr)

    def test_the_root_matrix_is_pinned(self):
        for old, new in (
            ("      fail-fast: false\n", ""),
            ("        shard: ${{ fromJSON(needs.check-plan.outputs.root_shards) }}\n", "        shard: [1]\n"),
            ("    name: check-root (${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }})\n", ""),
        ):
            with self.subTest(removed=old):
                self.change_in_job("symbolic-check.yml", "check-root", old, new)
                self.assertIn("the hosted job header lines below runs-on changed (check-root)", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_changed_piece_own_consumers_run_only_in_root_b(self):
        command = ('        run: MIX_ENV=test mix run --no-start '
                   'scripts/check-changed-piece-consumers.exs "$COMPARISON_BASE"\n')
        self.change_in_job("symbolic-check.yml", "check-root-b", command, "        run: true\n")
        self.assertIn("changed Piece own consumers run once in check-root-b (check-root-b)", self.check(1).stderr)
        self.tearDown()
        self.setUp()

        report = "      - name: Report container resource observations\n"
        duplicate = command.replace("        run:", "      - run:")
        self.change_in_job("symbolic-check.yml", "check-root", report, duplicate + report)
        self.assertIn("changed Piece own consumers run once in check-root-b (check-root)", self.check(1).stderr)

    def test_only_root_shard_one_saves_the_caches(self):
        for condition in ("steps.minio.outputs.source != 'cache'", "steps.deps-cache.outputs.cache-hit != 'true'"):
            with self.subTest(condition=condition):
                self.change_in_job("symbolic-check.yml", "check-root",
                                   f"matrix.shard == 1 && {condition}", condition)
                self.assertIn("step-level conditions are not the reviewed ones (check-root)", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_plan_job_computes_both_shard_matrices(self):
        # ELZ-542: the plan job's shard step and outputs feed the matrix; the partition's tests run in the plan job.
        for old, new in (("      aggregate_shards: ${{ steps.shards.outputs.aggregate_shards }}\n", ""),
                         ("      aggregate_count: ${{ steps.shards.outputs.aggregate_count }}\n",
                          "      aggregate_count: 1\n"),
                         ("      root_shards: ${{ steps.shards.outputs.root_shards }}\n", ""),
                         ("      root_count: ${{ steps.shards.outputs.root_count }}\n", "      root_count: 1\n")):
            with self.subTest(old=old.strip()):
                self.change_in_job("symbolic-check.yml", "check-plan", old, new)
                self.assertIn("the hosted job header lines below runs-on changed (check-plan)", self.check(1).stderr)
                self.tearDown()
                self.setUp()
        for old, new, pinned in (
                ("        run: python3 scripts/aggregate-shards.py github\n",
                 "        run: python3 scripts/aggregate-shards.py github || true\n", "Plan the test shards"),
                ("      - name: Plan the test shards\n        id: shards\n        run: python3 scripts/aggregate-shards.py github\n",
                 "", "Plan the test shards"),
                ("      - run: python3 scripts/test-aggregate-shards.py\n", "", "run: python3 scripts/test-aggregate-shards.py")):
            with self.subTest(old=old.strip()[:60]):
                self.change_in_job("symbolic-check.yml", "check-plan", old, new)
                self.assertIn(f"the pinned step \"{pinned}\" is missing or changed", self.check(1).stderr.replace("name: ", ""))
                self.tearDown()
                self.setUp()

    def test_a_key_cannot_be_appended_to_a_pinned_step(self):
        # Review of PR #144, note 2: the end of a pinned step is part of the pin.
        # ELZ-078: each case names the pinned step it must break, with the job.
        for job, pinned, step, extra in (
                ("check-root", "name: Run mix check", "        run: sh scripts/run-ci-check.sh --part root-a --shard ${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }}\n", "        env:\n          X: y\n"),
                ("check-consumers", "name: Run mix check", "        run: sh scripts/run-ci-check.sh --part consumers\n", "        timeout-minutes: 1\n"),
                ("check-hosted", "name: Require every job", "            test \"$CONSUMERS\" = skipped\n          fi\n", "        timeout-minutes: 1\n"),
                # (this case also prints the message of the `continue-on-error:` check; the assertion names the pin)
                ("check-plan", "name: Plan the test shards",
                 "          echo \"ELZOO PLAN: run=$RUN skip=${SKIP:-unset} docs_only=${DOCS_ONLY:-unset}\"\n",
                 "        continue-on-error: true\n")):
            with self.subTest(job=job, extra=extra.strip()):
                self.change_in_job("symbolic-check.yml", job, step, step + extra)
                if job == "check-plan":
                    self.assertIn("workflow YAML refused: mapping values are not allowed here", self.check(1).stderr)
                else:
                    self.assertIn(f"the pinned step \"{pinned}\" is missing or changed ({job})", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_s3_save_step_belongs_to_the_root_job_only(self):
        # Three jobs saving the same cache key would race; the other jobs only restore. The save step and its
        # condition are pinned in the root job and refused in the others.
        root_job = self.source().split("\n  check-consumers-db:\n")[0].split("\n  check-root:\n")[1]
        save = root_job[root_job.index("      - name: Save the pinned S3 test server binary\n"):]
        save = save[:save.index("      - uses: erlef/setup-beam")]
        self.assertIn("steps.minio.outputs.source != 'cache'", save)
        for job in ("check-consumers-db", "check-consumers"):
            with self.subTest(job=job):
                self.change_in_job("symbolic-check.yml", job, "      - uses: erlef/setup-beam", save + "      - uses: erlef/setup-beam")
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()
        self.change_in_job("symbolic-check.yml", "check-root", save, "")
        self.assertIn("the pinned S3 test server steps are missing or changed (check-root)", self.check(1).stderr)

    def test_s3_test_server_steps_cannot_be_removed(self):
        for job in ("check-root", "check-root-b", "check-aggregate", "check-consumers-db", "check-consumers"):
            with self.subTest(job=job):
                path = self.root / ".github" / "workflows" / "symbolic-check.yml"
                source = path.read_text()
                start = source.index(f"\n  {job}:\n")
                first = source.index("      - name: Restore the pinned S3 test server binary\n", start)
                last = source.index("      - uses: erlef/setup-beam", first)
                path.write_text(source[:first] + source[last:])
                self.assertIn(f"the pinned S3 test server steps are missing or changed ({job})", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_hosted_gleam_setup_step_is_pinned_per_job(self):
        self.change_in_job("symbolic-gleam.yml", "gleam-hosted", self.GLEAM_STEP, "      - run: ./scripts/setup.sh\n")
        self.assertIn("pinned Gleam setup step is missing or changed", self.check(1).stderr)
        self.tearDown()
        self.setUp()
        self.change_in_job("symbolic-gleam.yml", "gleam-hosted", "        run: ./scripts/setup.sh\n",
                           "        run: ./scripts/setup.sh\n        if: ${{ false }}\n")
        self.assertIn("pinned Gleam setup step is missing or changed", self.check(1).stderr)

    def test_vars_in_any_case_or_script_text_rejected(self):
        for filename, job, old in (("symbolic-check.yml", "check-plan", "      - run: python3 scripts/check-claims.py\n"),
                                   ("symbolic-gleam.yml", "gleam-hosted", "      - run: ./scripts/check.sh\n")):
            for line in ("        env:\n          LANE: ${{ vars.ELZOO_CI_LANE }}\n        run: true\n",
                         "        env:\n          LANE: ${{ Vars.elzoo_ci_lane }}\n        run: true\n",
                         "        run: |\n          echo \"${{ vars.ANYTHING }}\"\n",
                         "        run: |\n          echo '${{ toJSON(vars) }}'\n",
                         "        run: |\n          echo '${{ toJson(VARS) }}'\n"):
                with self.subTest(job=job, line=line.strip()[:40]):
                    self.change_in_job(filename, job, old, old + "      - name: Lane\n" + line)
                    self.assertIn("vars and the repository variable ELZOO_CI_LANE are not allowed", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_hosted_job_must_end_with_its_steps_list(self):
        for filename, job in self.HOSTED_JOBS:
            for extra in ("    environment: production\n", "    continue-on-error: true\n",
                          "    strategy:\n      matrix:\n        x: [1]\n",
                          "    services:\n      other:\n        image: " + IMAGE + "\n"):
                with self.subTest(job=job, extra=extra.strip()[:30]):
                    path = self.root / ".github" / "workflows" / filename
                    source = path.read_text()
                    start = source.index(f"\n  {job}:\n")
                    following = source.find("\n  gleam", start + 1) if job != "gleam-hosted" else -1
                    end = following if following != -1 else len(source)
                    path.write_text(source[:end].rstrip("\n") + "\n" + extra + source[end:])
                    self.assertTrue(self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_hosted_gleam_checkout_and_steps_are_pinned(self):
        for old, new in (("          persist-credentials: false\n", "          persist-credentials: true\n"),
                         ("          persist-credentials: false\n", "          persist-credentials: false\n          ref: main\n"),
                         ("      - run: ./scripts/check.sh\n", "      - run: ./scripts/check.sh\n        if: ${{ false }}\n"),
                         ("      - run: ./scripts/check.sh\n", "      - run: ./scripts/check.sh\n        continue-on-error: true\n"),
                         ("      - run: ./scripts/check.sh\n", "      - run: ./scripts/check.sh\n        shell: bash {0}\n")):
            with self.subTest(new=new.strip()[:40]):
                self.change_in_job("symbolic-gleam.yml", "gleam-hosted", old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_yaml_escapes_cannot_hide_the_token_secrets_or_vars(self):
        for filename, job, old in (("symbolic-check.yml", "check-plan", "      - run: python3 scripts/check-claims.py\n"),
                                   ("symbolic-gleam.yml", "gleam-hosted", "      - run: ./scripts/check.sh\n")):
            for value in ('"${{ github.t\\x6fken }}"', '"${{ github.t\\u006fken }}"', '"${{ s\\x65crets.X }}"',
                          '"${{ v\\x61rs.X }}"'):
                with self.subTest(job=job, value=value):
                    self.change_in_job(filename, job, old, old + "      - name: Escaped\n        env:\n          T: " + value + "\n        run: true\n")
                    self.assertIn("escapes in double-quoted scalars", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    # ELZ-069: the self-hosted lane is gone; nothing of it may come back silently.
    def test_jobs_must_keep_their_names(self):
        self.change("symbolic-check.yml", "  check-hosted:\n", "  check-renamed:\n")
        self.assertIn("exactly the jobs check-plan, check-root, check-root-b, check-aggregate, check-consumers-db, check-consumers, check-piece, check-spike, check-hosted are required, in this order", self.check(1).stderr)
        self.tearDown()
        self.setUp()
        self.change("symbolic-gleam.yml", "  gleam-hosted:\n", "  gleam:\n")
        self.assertIn("exactly one gleam-hosted job is required", self.check(1).stderr)

    def test_removed_jobs_cannot_come_back(self):
        for filename, name, message in (("symbolic-check.yml", "check-fast", "are required, in this order"),
                                        ("symbolic-check.yml", "check-any", "are required, in this order"),
                                        ("symbolic-gleam.yml", "gleam", "job is required")):
            with self.subTest(job=name):
                self.append(filename, f"\n  {name}:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: true\n")
                self.assertIn(message, self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_self_hosted_runner_cannot_come_back(self):
        for filename, selector in (("symbolic-check.yml", self.BACKEND_SELECTOR), ("symbolic-gleam.yml", self.GLEAM_SELECTOR)):
            for new in ("    runs-on: self-hosted\n", "    runs-on: [self-hosted, linux, x64]\n",
                        "    runs-on: [self-hosted, ubuntu-24.04]\n", "    runs-on: ${{ 'self-hosted' }}\n",
                        "    runs-on: [Self-Hosted]\n"):
                with self.subTest(file=filename, runs_on=new.strip()):
                    self.change(filename, selector, new)
                    self.assertIn("self-hosted", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_self_hosted_text_anywhere_rejected(self):
        # Even in a comment or script text: the guard reads raw lines, so a hidden selector cannot sit there.
        self.change("symbolic-check.yml", "    timeout-minutes: 120\n", "    timeout-minutes: 120\n    # runs-on: self-hosted\n")
        self.assertIn("self-hosted runners are not allowed", self.check(1).stderr)

    def test_labels_list_on_a_job_rejected(self):
        for filename, job in self.HOSTED_JOBS:
            for new in ("    labels:\n      - linux\n", "    labels: [linux]\n"):
                with self.subTest(job=job, labels=new.strip()):
                    self.change_in_job(filename, job, "    steps:\n", new + "    steps:\n")
                    self.assertIn("a labels: list could select a runner", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_tier_input_and_dispatch_inputs_rejected(self):
        for inputs in ("    inputs:\n      tier:\n        type: choice\n        options: [fast, any]\n",
                       "    inputs:\n      runner:\n        type: string\n"):
            for filename in ("symbolic-check.yml", "symbolic-gleam.yml"):
                with self.subTest(file=filename, inputs=inputs.strip()[:30]):
                    self.change(filename, "  workflow_dispatch:\n", "  workflow_dispatch:\n" + inputs)
                    stderr = self.check(1).stderr
                    if filename == "symbolic-check.yml":
                        self.assertIn('found duplicate key "inputs"', stderr)
                    else:
                        self.assertIn("triggers must be exactly", stderr)
                    self.assertIn("inputs", stderr)
                    self.tearDown()
                    self.setUp()

    def test_vars_cannot_come_back_at_workflow_or_job_level(self):
        for filename in ("symbolic-check.yml", "symbolic-gleam.yml"):
            with self.subTest(file=filename):
                self.change(filename, "\npermissions:\n  contents: read\n",
                            "\nenv:\n  LANE: ${{ vars.ELZOO_CI_LANE }}\n\npermissions:\n  contents: read\n")
                self.assertIn("vars and the repository variable ELZOO_CI_LANE are not allowed", self.check(1).stderr)
                self.tearDown()
                self.setUp()
        self.change("symbolic-check.yml", "    if: ${{ github.event_name == 'push' ||", "    if: ${{ vars.ELZOO_CI_LANE == 'hosted' && github.event_name == 'push' ||")
        self.assertIn("vars and the repository variable ELZOO_CI_LANE are not allowed", self.check(1).stderr)

    # ELZ-059: the pull request run is the merge evidence, so it runs the full check, and a stale
    # generated roadmap view fails the job.
    ROADMAP_STEP = "      - name: Check the roadmap views\n" + SKIP_IF + "        run: python3 scripts/check-roadmap.py\n"

    def test_roadmap_step_is_present_and_pinned(self):
        self.assertEqual(1, self.source().count(self.ROADMAP_STEP))
        for new in ("",                                                              # removed
                    self.ROADMAP_STEP.replace(self.SKIP_IF, ""),                      # always runs
                    self.ROADMAP_STEP.replace(self.SKIP_IF, "        if: ${{ false }}\n"),
                    self.ROADMAP_STEP.replace(self.SKIP_IF, "        if: always()\n"),
                    self.ROADMAP_STEP.replace(self.SKIP_IF, "        if: ${{ github.event_name == 'push' }}\n"),
                    self.ROADMAP_STEP.replace("scripts/check-roadmap.py", "scripts/check-roadmap.py --write"),
                    self.ROADMAP_STEP + "        continue-on-error: true\n"):
            with self.subTest(new=new.strip()[:70]):
                self.change("symbolic-check.yml", self.ROADMAP_STEP, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_roadmap_step_runs_in_the_plan_job_after_the_decision(self):
        # The roadmap step waits for the decision and the classification, so it sits after both; moved before the
        # decision step it would read outputs that do not exist yet (an empty output is not "true", so it would run).
        self.assertEqual(1, self.source().count(self.ROADMAP_STEP))
        self.change_in_job("symbolic-check.yml", "check-root", "      - name: Verify the GitHub-hosted runner\n",
                           self.ROADMAP_STEP + "      - name: Verify the GitHub-hosted runner\n")
        self.assertIn("step-level conditions are not the reviewed ones (check-root)", self.check(1).stderr)

    # ELZ-071: a documentation-only pull request skips the heavy steps and runs the short check; the queue
    # accepts the marker line only when its own classification agrees. Every new step and condition is pinned.
    CLASS_STEP = "      - name: Classify the change\n        id: class\n        run: python3 scripts/ci-change-class.py github\n"
    DOCS_ONLY_STEP = ('      - name: Docs-only check\n        if: ${{ steps.class.outputs.docs_only == \'true\' }}\n'
                      "        run: |\n          python3 scripts/check-claims.py\n          python3 scripts/check-roadmap.py\n"
                      '          echo "ELZOO DOCS-ONLY CHECK PASSED"\n')
    HEAVY_STEPS = ("      - name: Restore the pinned S3 test server binary\n", "      - name: Start the disposable S3 test server\n",
                   "      - uses: erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124 # v1.24.1\n",
                   "      - name: Report BEAM capacity\n", "      - name: Restore dependency cache\n",
                   "      - run: mix local.hex --force\n", "      - run: mix local.rebar --force\n", "      - run: mix setup\n",
                   "      - name: Run mix check\n", "      - name: Check the roadmap views\n")

    def test_the_classify_step_is_present_and_pinned(self):
        self.assertEqual(1, self.source().count(self.CLASS_STEP))
        for new in ("",                                                                              # removed
                    self.CLASS_STEP.replace("ci-change-class.py github", "ci-change-class.py range a b"),
                    self.CLASS_STEP.replace("        id: class\n", "        id: other\n"),
                    self.CLASS_STEP.replace("        id: class\n", "        id: class\n        if: ${{ false }}\n"),
                    self.CLASS_STEP.replace("        id: class\n", "        id: class\n        continue-on-error: true\n"),
                    self.CLASS_STEP.replace("ci-change-class.py github", "ci-change-class.py github || true"),
                    self.CLASS_STEP.replace("run: python3 scripts/ci-change-class.py github", "run: echo docs_only=true >> $GITHUB_OUTPUT"),
                    self.CLASS_STEP + "        env:\n          GITHUB_TOKEN: ${{ github.token }}\n"):
            with self.subTest(new=new.strip()[:70]):
                self.change("symbolic-check.yml", self.CLASS_STEP, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    # ELZ-544: the amendment check and its guard test are pinned in the plan job, before the roadmap check.
    AMENDMENT_STEP = ("      - name: Check the task amendment\n"
                      "        run: python3 scripts/check-task-amendment.py github\n")
    AMENDMENT_TEST_STEP = "      - run: python3 scripts/test-task-amendment.py\n"

    def test_the_amendment_check_and_its_test_are_pinned_in_the_plan_job(self):
        self.assertEqual(1, self.source().count(self.AMENDMENT_STEP))
        self.assertEqual(1, self.source().count(self.AMENDMENT_TEST_STEP))
        a = self.AMENDMENT_STEP
        for old, new in (
            (a, ""),                                                                        # removed
            (a, a.replace("check-task-amendment.py github", "check-task-amendment.py github || true")),
            (a, a.replace("check-task-amendment.py github", "check-task-amendment.py range a b c")),
            (a, a + "        continue-on-error: true\n"),
            (a, a.replace("      - name: Check the task amendment\n",
                          "      - name: Check the task amendment\n        if: ${{ false }}\n")),
            (a, a.replace("        run: python3 scripts/check-task-amendment.py github\n", "        run: true\n")),
            (self.AMENDMENT_TEST_STEP, ""),                                                  # test removed
            (self.AMENDMENT_TEST_STEP, "      - run: python3 scripts/test-task-amendment.py || true\n"),
        ):
            with self.subTest(old=old.strip()[:40], new=new.strip()[:60]):
                self.change("symbolic-check.yml", old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_amendment_check_must_come_before_the_roadmap_check(self):
        roadmap = ("      - name: Check the roadmap views\n"
                   "        if: ${{ steps.skip.outputs.skip != 'true' && steps.class.outputs.docs_only != 'true' }}\n"
                   "        run: python3 scripts/check-roadmap.py\n")
        self.change("symbolic-check.yml", self.AMENDMENT_STEP, "")
        self.change("symbolic-check.yml", roadmap, roadmap + self.AMENDMENT_STEP)
        self.assertIn("must come before the roadmap check", self.check(1).stderr)
        self.tearDown()
        self.setUp()
        self.change("symbolic-check.yml", self.AMENDMENT_TEST_STEP, "")
        self.change("symbolic-check.yml", roadmap, roadmap + self.AMENDMENT_TEST_STEP)
        self.assertIn("must come before the roadmap check", self.check(1).stderr)

    def test_the_classifier_tests_run_in_the_job(self):
        step = "      - run: python3 scripts/test-ci-change-class.py\n"
        self.assertEqual(1, self.source().count(step))
        self.change("symbolic-check.yml", step, "")
        self.assertIn("test-ci-change-class.py", self.check(1).stderr)

    def test_the_roadmap_self_test_is_required_in_the_plan_job(self):
        step = "      - run: python3 scripts/check-roadmap.py --self-test\n"
        for replacement, expected in (
            ("", "check-roadmap.py --self-test"),
            (step.rstrip("\n") + " || true\n", "check-roadmap.py --self-test"),
            (step + "        continue-on-error: true\n", "continue-on-error"),
            (step + "        if: ${{ false }}\n", "step-level conditions"),
            (step.replace(" --self-test", ""), "check-roadmap.py --self-test"),
        ):
            with self.subTest(replacement=replacement):
                self.change_in_job("symbolic-check.yml", "check-plan", step, replacement)
                self.assertIn(expected, self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_docs_only_step_is_present_and_pinned(self):
        self.assertEqual(1, self.source().count(self.DOCS_ONLY_STEP))
        d = self.DOCS_ONLY_STEP
        for new in ("",                                                                                  # removed
                    d.replace("== \'true\'", "!= \'true\'"),                                              # inverted
                    d.replace("        if: ${{ steps.class.outputs.docs_only == \'true\' }}\n", ""),     # always runs
                    d.replace("        if: ${{ steps.class.outputs.docs_only == \'true\' }}\n", "        if: always()\n"),
                    d.replace("          python3 scripts/check-roadmap.py\n", ""),                       # check dropped
                    d.replace("          python3 scripts/check-claims.py\n", ""),
                    d.replace("check-roadmap.py\n", "check-roadmap.py || true\n"),
                    d.replace("          python3 scripts/check-roadmap.py\n", "          python3 scripts/check-roadmap.py --write\n"),
                    d.replace("ELZOO DOCS-ONLY CHECK PASSED", "ELZOO CHECK PASSED"),                   # the full marker
                    d.replace("ELZOO DOCS-ONLY CHECK PASSED", "ELZOO DOCS-ONLY CHECK PASSED forged"),
                    d + "        continue-on-error: true\n",
                    d.replace("          python3 scripts/check-claims.py\n", "          exit 0\n          python3 scripts/check-claims.py\n")):
            with self.subTest(new=new.strip()[:80]):
                self.change("symbolic-check.yml", d, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_docs_only_marker_comes_from_one_pinned_step_only(self):
        # The queue reads the marker line; no other step may print it (an extra step could forge it).
        source = self.source()
        self.assertEqual(1, source.count("ELZOO DOCS-ONLY CHECK PASSED"))
        self.change("symbolic-check.yml", "      - name: Report container resource observations\n",
                    '      - run: echo "ELZOO DOCS-ONLY CHECK PASSED"\n      - name: Report container resource observations\n')
        self.assertTrue(self.check(1).stderr)

    WORK_JOB_NAMES = ("check-root", "check-root-b", "check-aggregate", "check-consumers-db", "check-consumers")
    BACKEND_JOB_NAMES = ("check-plan", "check-root", "check-root-b", "check-aggregate", "check-consumers-db", "check-consumers", "check-piece", "check-spike", "check-hosted")
    WORK_HEAD = "    if: ${{ needs.check-plan.outputs.run == 'true' }}\n    needs: check-plan\n"

    def test_every_work_job_waits_for_the_plan(self):
        # The work jobs run only when the plan says so (not on a push that the skip decision covers, not on a
        # documentation-only change): the job-level condition and the dependency are pinned in each job.
        for job in self.WORK_JOB_NAMES:
            self.assertEqual(1, self.job_text(job).count(self.WORK_HEAD))
            for new in ("",                                                                              # no condition
                        "    needs: check-plan\n",                                                       # no if
                        "    if: ${{ needs.check-plan.outputs.run == 'true' }}\n",                       # no needs
                        "    if: ${{ always() }}\n    needs: check-plan\n",
                        "    if: ${{ true }}\n    needs: check-plan\n",
                        "    if: ${{ needs.check-plan.outputs.run != 'false' }}\n    needs: check-plan\n",
                        "    if: ${{ needs.check-plan.outputs.run }}\n    needs: check-plan\n",
                        "    if: ${{ needs.check-plan.outputs.run == 'true' || always() }}\n    needs: check-plan\n",
                        "    if: ${{ needs.check-plan.outputs.run == 'false' }}\n    needs: check-plan\n",
                        "    needs: check-plan\n    if: ${{ needs.check-plan.outputs.run == 'true' }}\n",   # other order
                        "    if: ${{ needs.check-plan.outputs.run == 'true' }}\n    needs: [check-plan, check-hosted]\n",
                        "    if: ${{ needs.check-plan.outputs.run == 'true' }}\n    needs: check-root\n"):
                with self.subTest(job=job, new=new.strip()[:70]):
                    self.change_in_job("symbolic-check.yml", job, self.WORK_HEAD, new)
                    if new == "    needs: check-plan\n    if: ${{ needs.check-plan.outputs.run == 'true' }}\n":
                        self.check(0)  # ELZ-599: identical condition and dependency, reordered mapping keys.
                    else:
                        self.assertIn(f"{job}: expected job header " + self.WORK_HEAD.strip().splitlines()[0], self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def job_text(self, job):
        source = self.source()
        start = source.index(f"\n  {job}:\n") + 1
        following = [i for i in (source.find("\n  check-", start + 1), source.find("\n  gleam", start + 1)) if i != -1]
        return source[start:min(following) + 1 if following else len(source)]

    def test_the_eight_backend_jobs_are_required_in_order(self):
        source = self.source()
        for job in self.BACKEND_JOB_NAMES:
            with self.subTest(removed=job):
                text = self.job_text(job)
                path = self.root / ".github" / "workflows" / "symbolic-check.yml"
                path.write_text(source.replace(text, "", 1))
                self.assertIn("exactly the jobs check-plan, check-root, check-root-b, check-aggregate, check-consumers-db, check-consumers, check-piece, check-spike, check-hosted are required, in this order",
                              self.check(1).stderr)
                self.tearDown()
                self.setUp()
        # Two jobs swapped: the order is part of the reviewed shape.
        root, root_b = self.job_text("check-root"), self.job_text("check-root-b")
        path = self.root / ".github" / "workflows" / "symbolic-check.yml"
        path.write_text(source.replace(root + root_b, root_b + root, 1))
        self.assertIn("in this order", self.check(1).stderr)

    def test_every_backend_job_keeps_the_identity_gate_first(self):
        gate = self.gate_text()
        for job in self.BACKEND_JOB_NAMES:
            with self.subTest(job=job):
                self.change_in_job("symbolic-check.yml", job, gate, "")
                self.assertIn(f"approved runner identity gate is missing or changed ({job})", self.check(1).stderr)
                self.tearDown()
                self.setUp()
                self.change_in_job("symbolic-check.yml", job, gate, gate.replace("test \"$RUNNER_ENVIRONMENT\" = github-hosted\n", ""))
                self.assertIn("workflow YAML refused: while parsing a block mapping", self.check(1).stderr)
                self.tearDown()
                self.setUp()
                # Remove the whole line as well: valid YAML, but a missing identity assertion.
                self.change_in_job("symbolic-check.yml", job, gate, gate.replace('          test "$RUNNER_ENVIRONMENT" = github-hosted\n', ""))
                self.assertIn(f"approved runner identity gate is missing or changed ({job})", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    PLAN_STEP = ('      - name: Plan the work jobs\n        id: plan\n        env:\n          SKIP: ${{ steps.skip.outputs.skip }}\n'
                 '          DOCS_ONLY: ${{ steps.class.outputs.docs_only }}\n'
                 '          PIECE_ONLY: ${{ steps.piece.outputs.piece_only }}\n          SPIKE_ONLY: ${{ steps.spike.outputs.spike_only }}\n          EVENT: ${{ github.event_name }}\n        run: |\n'
                 '          if [ "$SKIP" != true ] && [ "$DOCS_ONLY" != true ]; then\n            RUN=true\n          else\n            RUN=false\n          fi\n')

    def test_the_plan_step_is_present_and_pinned(self):
        self.assertEqual(1, self.source().count(self.PLAN_STEP))
        for new in ("",                                                                                  # removed
                    self.PLAN_STEP.replace('[ "$SKIP" != true ] && [ "$DOCS_ONLY" != true ]', '[ "$SKIP" != true ] || [ "$DOCS_ONLY" != true ]'),
                    self.PLAN_STEP.replace('[ "$SKIP" != true ] && [ "$DOCS_ONLY" != true ]', '[ "$SKIP" != true ]'),
                    self.PLAN_STEP.replace('[ "$SKIP" != true ] && [ "$DOCS_ONLY" != true ]', 'true'),
                    self.PLAN_STEP.replace("RUN=true", "RUN=false"),
                    self.PLAN_STEP.replace("        id: plan\n", "        id: other\n"),
                    self.PLAN_STEP.replace("          SKIP: ${{ steps.skip.outputs.skip }}\n", ""),
                    self.PLAN_STEP.replace("DOCS_ONLY: ${{ steps.class.outputs.docs_only }}", "DOCS_ONLY: false"),
                    self.PLAN_STEP.replace("        id: plan\n", "        id: plan\n        if: ${{ false }}\n"),
                    self.PLAN_STEP.replace("        id: plan\n", "        id: plan\n        continue-on-error: true\n")):
            with self.subTest(new=new.strip()[:80]):
                self.change("symbolic-check.yml", self.PLAN_STEP, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    AGG_STEP_START = "      - name: Require every job\n"

    def agg_step(self):
        text = self.job_text("check-hosted")
        return text[text.index(self.AGG_STEP_START):]

    def test_the_aggregating_job_is_pinned(self):
        agg = self.agg_step()
        gate = "    if: ${{ always() }}\n"
        for old, new in ((gate, ""),
                         (gate, "    if: ${{ !cancelled() }}\n"),
                         ("    needs: [check-plan, check-root, check-root-b, check-aggregate, check-consumers-db, check-consumers, check-piece, check-spike]\n", "    needs: [check-plan, check-root, check-root-b, check-aggregate, check-consumers-db]\n"),
                         ("    needs: [check-plan, check-root, check-root-b, check-aggregate, check-consumers-db, check-consumers, check-piece, check-spike]\n", "    needs: [check-root, check-consumers-db, check-consumers]\n"),
                         ("    needs: [check-plan, check-root, check-root-b, check-aggregate, check-consumers-db, check-consumers, check-piece, check-spike]\n", "    needs: check-plan\n"),
                         ("          test \"$PLAN\" = success\n", ""),
                         ("            test \"$ROOT\" = success\n", ""),
                         ("            test \"$DB\" = success\n", ""),
                         ("            test \"$CONSUMERS\" = success\n", ""),
                         ("            test \"$ROOT\" = skipped\n", ""),
                         ("            test \"$DB\" = skipped\n", "            test \"$DB\" = success\n"),
                         ("            test \"$RUN\" = false\n", ""),
                         ("          if [ \"$RUN\" = true ]; then\n", "          if [ \"$RUN\" != false ]; then\n"),
                         ("            echo \"ELZOO CHECK PASSED\"\n", ""),
                         ("          CONSUMERS: ${{ needs.check-consumers.result }}\n", "          CONSUMERS: success\n"),
                         ("          ROOT: ${{ needs.check-root.result }}\n", "          ROOT: ${{ needs.check-plan.result }}\n"),
                         ("        run: |\n          echo \"plan=", "        continue-on-error: true\n        run: |\n          echo \"plan="),
                         ("        run: |\n          echo \"plan=", "        run: |\n          exit 0\n          echo \"plan="),
                         (agg, agg + "      - run: true\n"),                                                  # an extra step
                         ("      - name: Require every job\n", "      - run: true\n      - name: Require every job\n")):
            with self.subTest(new=new.strip()[:70], old=old.strip()[:40]):
                self.change_in_job("symbolic-check.yml", "check-hosted", old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_full_check_marker_is_printed_by_the_aggregating_job_only(self):
        self.assertEqual(1, self.source().count("ELZOO CHECK PASSED"))
        for job in ("check-plan", "check-root", "check-root-b", "check-aggregate", "check-consumers-db", "check-consumers"):
            with self.subTest(job=job):
                self.change_in_job("symbolic-check.yml", job, "      - name: Verify the GitHub-hosted runner\n",
                                   "      - run: echo \"ELZOO CHECK PASSED\"\n      - name: Verify the GitHub-hosted runner\n")
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()
        self.change_in_job("symbolic-check.yml", "check-hosted", "            echo \"ELZOO CHECK PASSED\"\n",
                           "            echo \"ELZOO CHECK PASSED\"\n            echo \"ELZOO CHECK PASSED\"\n")
        self.assertIn("the full-check marker may be printed by the pinned aggregating step only (check-hosted)", self.check(1).stderr)

    def test_the_docs_only_marker_is_printed_by_the_plan_job_only(self):
        for job in ("check-root", "check-root-b", "check-aggregate", "check-consumers-db", "check-consumers", "check-hosted"):
            with self.subTest(job=job):
                self.change_in_job("symbolic-check.yml", job, "      - name: Verify the GitHub-hosted runner\n",
                                   "      - run: echo \"ELZOO DOCS-ONLY CHECK PASSED\"\n      - name: Verify the GitHub-hosted runner\n")
                self.assertIn(f"the docs-only marker may be printed by the pinned Docs-only check step only ({job})", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_aggregating_job_has_no_database_cache_or_token(self):
        for old, new in (("    timeout-minutes: 10\n    steps:\n", "    timeout-minutes: 10\n    services:\n      postgres:\n        image: x\n    steps:\n"),
                         ("    steps:\n", "    env:\n      T: ${{ github.token }}\n    steps:\n")):
            with self.subTest(new=new.strip()[:40]):
                self.change_in_job("symbolic-check.yml", "check-hosted", old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_skip_decision_step_does_not_wait_for_the_classification(self):
        # The decision step must keep running on every event (it prints the skip verdict of a push run).
        decision = "      - name: Decide whether the full check is redundant\n        id: skip\n"
        self.change("symbolic-check.yml", decision, decision + self.SKIP_IF)
        self.assertTrue(self.check(1).stderr)

    def test_pull_request_runs_use_the_full_check_not_the_affected_mode(self):
        source = self.source()
        self.assertNotIn("--affected", source)
        self.assertNotIn("ELZOO_CHECK_EVENT", source)
        self.assertNotIn("pull_request.base.sha", source)


    # --- small gate: the piece job, its plan output and the aggregating rule --------------------------------------
    PIECE_HEAD = "    if: ${{ needs.check-plan.outputs.piece == 'true' }}\n    needs: check-plan\n"
    PIECE_STEP = "      - name: Run the small gate\n        run: sh scripts/run-ci-check.sh --piece HEAD^1\n"
    PIECE_CLASS = ("      - name: Classify a Piece change\n        id: piece\n"
                   "        run: python3 scripts/ci-change-class.py github-piece\n")

    def test_the_piece_job_waits_for_the_piece_output_of_the_plan(self):
        self.assertEqual(1, self.job_text("check-piece").count(self.PIECE_HEAD))
        for new in ("", "    needs: check-plan\n",
                    "    if: ${{ needs.check-plan.outputs.piece == 'true' }}\n",
                    "    if: ${{ needs.check-plan.outputs.run == 'true' }}\n    needs: check-plan\n",
                    "    if: ${{ needs.check-plan.outputs.piece != 'false' }}\n    needs: check-plan\n",
                    "    if: ${{ always() }}\n    needs: check-plan\n",
                    "    if: ${{ needs.check-plan.outputs.piece == 'true' || github.event_name == 'push' }}\n    needs: check-plan\n",
                    "    if: ${{ needs.check-plan.outputs.piece == 'true' }}\n    needs: [check-plan, check-root]\n"):
            with self.subTest(new=new.strip()[:70]):
                self.change_in_job("symbolic-check.yml", "check-piece", self.PIECE_HEAD, new)
                self.assertIn("check-piece: expected job header " + self.PIECE_HEAD.strip().splitlines()[0], self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_small_gate_step_is_pinned(self):
        self.assertEqual(1, self.source().count(self.PIECE_STEP))
        old = self.PIECE_STEP
        for new in ("",
                    old.replace("--piece HEAD^1", "--piece HEAD"),
                    old.replace("--piece HEAD^1", "--piece origin/main"),
                    old.replace("--piece HEAD^1", "--affected HEAD^1"),
                    old.replace("--piece HEAD^1", "--part root"),
                    old.replace("--piece HEAD^1\n", "--piece HEAD^1 || true\n"),
                    old.replace("        run:", "        if: ${{ always() }}\n        run:"),
                    old.replace("        run:", "        continue-on-error: true\n        run:"),
                    old.replace("Run the small gate", "Run mix check")):
            with self.subTest(new=new.strip()[:80]):
                self.change_in_job("symbolic-check.yml", "check-piece", old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_no_other_job_runs_the_small_gate(self):
        for job in ("check-plan", "check-root", "check-root-b", "check-aggregate", "check-consumers-db", "check-consumers", "check-hosted"):
            with self.subTest(job=job):
                self.change_in_job("symbolic-check.yml", job, "      - name: Verify the GitHub-hosted runner\n",
                                   self.PIECE_STEP + "      - name: Verify the GitHub-hosted runner\n")
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_piece_job_has_the_services_and_s3_steps_of_a_work_job_and_saves_no_cache(self):
        for old, new in (("    services:\n", "    outputs:\n      x: y\n    services:\n"),
                         ("timeout-minutes: 120", "timeout-minutes: 360"),
                         ("        run: python3 scripts/ci-minio.py\n", "        run: true\n"),
                         ("        run: sudo python3 scripts/ci-install-runtime.py\n", "        run: true\n"),
                         ("      - name: Report BEAM capacity\n",
                          "      - name: Save\n        uses: actions/cache/save@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0\n"
                          "        with:\n          path: deps\n          key: k\n      - name: Report BEAM capacity\n")):
            with self.subTest(new=new.strip()[:60]):
                self.change_in_job("symbolic-check.yml", "check-piece", old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_piece_classification_step_is_pinned_next_to_the_first_one(self):
        self.assertEqual(1, self.source().count(self.PIECE_CLASS))
        for new in ("", self.PIECE_CLASS.replace("id: piece", "id: other"),
                    self.PIECE_CLASS.replace("github-piece", "github"),
                    self.PIECE_CLASS.replace("        run:", "        if: ${{ false }}\n        run:"),
                    "      - run: true\n" + self.PIECE_CLASS):
            with self.subTest(new=new.strip()[:60]):
                self.change("symbolic-check.yml", self.PIECE_CLASS, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_piece_marker_is_never_printed_by_the_workflow(self):
        for job in self.BACKEND_JOB_NAMES:
            with self.subTest(job=job):
                anchor = "      - name: Verify the GitHub-hosted runner\n"
                self.change_in_job("symbolic-check.yml", job, anchor,
                                   anchor.replace("      - name: Verify", "      - run: echo \"ELZOO PIECE CHECK PASSED\"\n      - name: Verify"))
                self.assertIn("a part marker may be printed by mix check --part only", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_aggregating_job_needs_the_piece_job_and_checks_its_result(self):
        needs = "    needs: [check-plan, check-root, check-root-b, check-aggregate, check-consumers-db, check-consumers, check-piece, check-spike]\n"
        for old, new in ((needs, needs.replace(", check-piece, check-spike]", "]")),
                         ("          SMALL: ${{ needs.check-piece.result }}\n", "          SMALL: success\n"),
                         ("          PIECE: ${{ needs.check-plan.outputs.piece }}\n", "          PIECE: false\n"),
                         ("            test \"$SMALL\" = success\n", ""),
                         ("            test \"$PIECE\" = false\n            test \"$SMALL\" = skipped\n", ""),
                         ("          elif [ \"$PIECE\" = true ]; then\n", "          elif true; then\n")):
            with self.subTest(new=new.strip()[:60], old=old.strip()[:40]):
                self.change_in_job("symbolic-check.yml", "check-hosted", old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def step_script(self, job, name):
        """The shell text of a `run: |` step of the workflow, as the runner gets it."""
        text = self.job_text(job)
        start = text.index(f"      - name: {name}\n")
        lines = text[start:].split("\n")
        body = lines[lines.index("        run: |") + 1:]
        script = []
        for line in body:
            if line and not line.startswith("          "):
                break
            script.append(line[10:])
        return "\n".join(script) + "\n"

    def run_script(self, script, env):
        out = self.root / "github-output"
        out.write_text("")
        result = subprocess.run(["sh", "-eu", "-c", script], capture_output=True, text=True,
                                env=dict({"SPIKE": "false", "SPIKE_ONLY": "false", "SPIKE_RESULT": "skipped"}, **env,
                                         GITHUB_OUTPUT=str(out), PATH=os.environ["PATH"]))
        return result, dict(line.split("=", 1) for line in out.read_text().splitlines() if line)

    def test_the_plan_step_chooses_the_piece_job_only_for_a_piece_only_pull_request(self):
        script = self.step_script("check-plan", "Plan the work jobs")
        cases = [
            # (SKIP, DOCS_ONLY, PIECE_ONLY, EVENT) -> (run, piece)
            (("false", "false", "true", "pull_request"), ("false", "true")),
            (("false", "false", "false", "pull_request"), ("true", "false")),
            (("false", "true", "false", "pull_request"), ("false", "false")),
            (("false", "false", "true", "push"), ("true", "false")),               # a push to main: never the small gate
            (("false", "false", "true", "workflow_dispatch"), ("true", "false")),  # a dispatch run: never the small gate
            (("true", "false", "true", "push"), ("false", "false")),               # a logged skip stays a skip
            (("false", "false", "", "pull_request"), ("true", "false")),
            (("false", "false", "TRUE", "pull_request"), ("true", "false")),
        ]
        for (skip, docs, piece, event), expected in cases:
            with self.subTest(skip=skip, docs=docs, piece=piece, event=event):
                result, outputs = self.run_script(script, {"SKIP": skip, "DOCS_ONLY": docs, "PIECE_ONLY": piece,
                                                           "EVENT": event})
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(expected, (outputs["run"], outputs["piece"]))
                self.assertIn(f"ELZOO PIECE PLAN: piece={expected[1]} ", result.stdout)

    def test_the_aggregating_step_accepts_exactly_three_shapes(self):
        script = self.step_script("check-hosted", "Require every job")
        good = [("true", "false", "success", "success", "success", "success", "success", "skipped"),    # full
                ("false", "true", "skipped", "skipped", "skipped", "skipped", "skipped", "success"),    # small gate
                ("false", "false", "skipped", "skipped", "skipped", "skipped", "skipped", "skipped")]   # docs-only or a logged skip
        bad = [("true", "false", "success", "success", "success", "success", "success", "success"),
               ("true", "true", "success", "success", "success", "success", "success", "skipped"),
               ("false", "true", "success", "skipped", "skipped", "skipped", "skipped", "success"),
               ("false", "true", "skipped", "skipped", "skipped", "skipped", "skipped", "skipped"),
               ("false", "true", "skipped", "skipped", "skipped", "skipped", "skipped", "failure"),
               ("false", "true", "skipped", "skipped", "skipped", "skipped", "skipped", "cancelled"),
               ("false", "false", "skipped", "skipped", "skipped", "skipped", "skipped", "success"),
               ("false", "", "skipped", "skipped", "skipped", "skipped", "skipped", "skipped"),
               ("", "true", "skipped", "skipped", "skipped", "skipped", "skipped", "success")]
        for shape, code in [(g, 0) for g in good] + [(b, 1) for b in bad]:
            run, piece, root, root_b, aggregate, db, consumers, small = shape
            with self.subTest(shape=shape):
                result, _ = self.run_script(script, {"PLAN": "success", "RUN": run, "PIECE": piece, "ROOT": root,
                                                     "ROOT_B": root_b, "AGGREGATE": aggregate, "DB": db,
                                                     "CONSUMERS": consumers, "SMALL": small})
                self.assertEqual(code, 0 if result.returncode == 0 else 1, result.stdout + result.stderr)
                self.assertEqual(shape == good[0], "ELZOO CHECK PASSED" in result.stdout)
        result, _ = self.run_script(script, {"PLAN": "failure", "RUN": "false", "PIECE": "true", "ROOT": "skipped",
                                             "ROOT_B": "skipped", "AGGREGATE": "skipped", "DB": "skipped",
                                             "CONSUMERS": "skipped", "SMALL": "success"})
        self.assertNotEqual(0, result.returncode)

        # Every work result matters in each shape, including both new jobs and missing results.
        for run, piece, root, root_b, aggregate, db, consumers, small in good:
            env = dict(PLAN="success", RUN=run, PIECE=piece, ROOT=root, ROOT_B=root_b,
                       AGGREGATE=aggregate, DB=db, CONSUMERS=consumers, SMALL=small)
            for job in ("ROOT", "ROOT_B", "AGGREGATE", "DB", "CONSUMERS"):
                for value in ("", "success", "skipped", "failure", "cancelled"):
                    if value != env[job]:
                        with self.subTest(run=run, piece=piece, job=job, value=value):
                            result, _ = self.run_script(script, {**env, job: value})
                            self.assertNotEqual(0, result.returncode)
                            self.assertNotIn("ELZOO CHECK PASSED", result.stdout)


    def test_spike_plan_shape_and_main_full_check(self):
        script = self.step_script("check-plan", "Plan the work jobs")
        for event, expected in (("pull_request", ("false", "true")),
                                ("push", ("true", "false")), ("workflow_dispatch", ("true", "false"))):
            result, outputs = self.run_script(script, {
                "SKIP": "false", "DOCS_ONLY": "false", "PIECE_ONLY": "false",
                "SPIKE_ONLY": "true", "EVENT": event})
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertEqual(expected, (outputs["run"], outputs["spike"]))
            self.assertEqual("false", outputs["piece"])
        agg = self.step_script("check-hosted", "Require every job")
        env = dict(PLAN="success", RUN="false", PIECE="false", SPIKE="true", SPIKE_RESULT="success",
                   ROOT="skipped", ROOT_B="skipped", AGGREGATE="skipped", DB="skipped",
                   CONSUMERS="skipped", SMALL="skipped")
        result, _ = self.run_script(agg, env)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertNotIn("ELZOO CHECK PASSED", result.stdout)
        for name in ("ROOT", "ROOT_B", "AGGREGATE", "DB", "CONSUMERS", "SMALL", "SPIKE_RESULT"):
            result, _ = self.run_script(agg, {**env, name: "failure"})
            self.assertNotEqual(0, result.returncode)

    def test_spike_job_is_pinned_and_compiles_the_root_project_with_the_database(self):
        job = self.job_text("check-spike")
        self.assertIn("    services:", job)
        self.assertIn("      - run: mix setup", job)
        self.assertIn("run: mix elzoo.ash_spike", job)
        self.assertIn("MIX_ENV: test", job)
        self.assertNotIn("ci-minio", job)
        self.assertNotIn("working-directory: spikes/ash_foundation", job)
        for old, new in (("      - run: mix setup", "      - run: true"),
                         ("        run: mix elzoo.ash_spike", "        run: true"),
                         ("    needs: check-plan", "    needs: []"),
                         ("needs.check-plan.outputs.spike == 'true'", "true")):
            self.change_in_job("symbolic-check.yml", "check-spike", old, new)
            self.assertTrue(self.check(1).stderr)
            self.tearDown()
            self.setUp()

    def test_work_jobs_require_the_disposable_admin_database_url(self):
        for job in ("check-root", "check-root-b", "check-aggregate", "check-consumers-db",
                    "check-consumers", "check-piece"):
            with self.subTest(job=job):
                export = next(line for line in self.job_text(job).splitlines(keepends=True)
                              if "ELZOO_TEST_ADMIN_DATABASE_URL=" in line)
                self.change_in_job("symbolic-check.yml", job, export, "")
                self.assertIn(f'Prepare disposable PostgreSQL database" is missing or changed ({job})',
                              self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_spike_job_needs_the_postgres_service_and_the_database_step(self):
        # ELZ-431 refusal cases: a check-spike without the PostgreSQL service, and one without the
        # "Prepare disposable PostgreSQL database" step, are both refused.
        job = self.job_text("check-spike")
        services = job[job.index("    services:\n"):job.index("    steps:\n")]
        db_step = job[job.index("      - name: Prepare disposable PostgreSQL database\n"):job.index("      - uses: actions/checkout@")]
        for old, new in ((services, ""), (db_step, "")):
            with self.subTest(old=old.strip().split("\n")[0][:60]):
                self.change_in_job("symbolic-check.yml", "check-spike", old, new)
                self.assertTrue(self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_the_spike_job_refuses_an_appended_database_step_after_the_marker(self):
        # ELZ-431 review: the job is pinned whole; a second database preparation step appended after the
        # success marker would fail at the duplicate CREATE ROLE and must be refused here.
        job = self.job_text("check-spike")
        db_step = job[job.index("      - name: Prepare disposable PostgreSQL database\n"):job.index("      - uses: actions/checkout@")]
        marker = '      - name: Record the spike check\n        run: echo "ELZOO SPIKE CHECK PASSED"\n'
        self.change_in_job("symbolic-check.yml", "check-spike", marker, marker + db_step)
        self.assertTrue(self.check(1).stderr)
        self.tearDown()
        self.setUp()

    # ELZ-599: use the actual CLI and isolated helper on fixture workflows.
    def test_semantically_equivalent_formatting_in_both_workflows(self):
        for filename in ("symbolic-check.yml", "symbolic-gleam.yml"):
            path = self.root / ".github" / "workflows" / filename
            text = path.read_text()
            text = text.replace("runs-on: ubuntu-24.04", 'runs-on: "ubuntu-24.04"')
            text = text.replace("contents: read", "contents: 'read'")
            text = text.replace("jobs:\n", "# unchanged job policy\njobs:\n")
            # Move the whole nested indentation equally. Literal run text,
            # including its internal indentation/chomping, is unchanged.
            text = "\n".join("  " + line if line.startswith(" ") else line
                             for line in text.splitlines()) + "\n"
            path.write_text(text)
        self.check(0)

    def test_fork_gate_source_gap_is_retained_with_equivalent_folded_scalar(self):
        for filename, job in (("symbolic-check.yml", "check-hosted"),
                              ("symbolic-gleam.yml", "gleam-hosted")):
            with self.subTest(filename=filename):
                path = self.root / ".github" / "workflows" / filename
                text = path.read_text()
                a = text.index("      - name: Verify the GitHub-hosted runner\n", text.index(f"  {job}:\n"))
                b = text.index("      - name: Refuse a fork pull request\n", a)
                gate = text[a:b]
                head, script = gate.split("        run: |\n", 1)
                folded = head + "        run: >\n" + "\n\n".join(script.rstrip("\n").splitlines()) + "\n"
                path.write_text(text[:a] + folded + text[b:])
                self.check(0)
                path.write_text(text[:a] + folded + "      # Between gate and refusal\n" + text[b:])
                self.assertIn("identity gate step must end at its pinned text", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_source_line_marks_match_yaml_12(self):
        # U+2028 is printable comment content in YAML 1.2, not a line
        # break. Both LF and CRLF are actual YAML line breaks.
        for filename, job in (("symbolic-check.yml", "check-hosted"),
                              ("symbolic-gleam.yml", "gleam-hosted")):
            for newline in ("\n", "\r\n"):
                with self.subTest(filename=filename, newline=repr(newline)):
                    path = self.root / ".github" / "workflows" / filename
                    text = "# CI policy note\u2028\n" + path.read_text()
                    path.write_bytes(text.replace("\n", newline).encode("utf-8"))
                    self.check(0)
                    position = text.index("      - name: Refuse a fork pull request\n",
                                          text.index(f"  {job}:\n"))
                    text = text[:position] + "      # Between gate and refusal\n" + text[position:]
                    path.write_bytes(text.replace("\n", newline).encode("utf-8"))
                    self.assertIn("identity gate step must end at its pinned text", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_exact_workflow_names_and_concurrency(self):
        for filename, name in (("symbolic-check.yml", "Check"), ("symbolic-gleam.yml", "Gleam")):
            for old, new, reason in (
                (f"name: {name}\n", "name: Other\n", "workflow name is not the reviewed one"),
                ("  group: ", "  other-group: ", "workflow concurrency is not the reviewed one"),
                ("  cancel-in-progress: ${{ github.event_name == 'pull_request' }}",
                 "  cancel-in-progress: true", "workflow concurrency is not the reviewed one"),
                ("jobs:\n", "env:\n  EXTRA: value\njobs:\n", "workflow top-level keys are not the reviewed ones"),
            ):
                with self.subTest(filename=filename, old=old):
                    self.change(filename, old, new)
                    self.assertIn(reason, self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_typed_policy_values_are_not_coerced(self):
        for filename, old, new, reason in (
            ("symbolic-check.yml", "      fail-fast: false", "      fail-fast: 0", "hosted job header"),
            ("symbolic-check.yml", "        required: true", "        required: 'true'", "triggers must be exactly"),
            ("symbolic-check.yml", "          persist-credentials: false",
             "          persist-credentials: 'false'", "pinned checkout step"),
            ("symbolic-gleam.yml", "          persist-credentials: false",
             "          persist-credentials: 0", "pinned checkout step"),
            ("symbolic-gleam.yml", "          otp-version: '29.1.3'",
             "          otp-version: 29.1", "unsupported YAML scalar type"),
            ("symbolic-check.yml", "timeout-minutes: 20", "timeout-minutes: '20'", "hosted job header"),
        ):
            with self.subTest(filename=filename, old=old):
                self.change(filename, old, new)
                self.assertIn(reason, self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_non_string_mapping_keys_are_refused_before_construction(self):
        for filename in ("symbolic-check.yml", "symbolic-gleam.yml"):
            for key in ("true", "[name]"):
                with self.subTest(filename=filename, key=key):
                    self.change(filename, "jobs:\n", f"{key}: value\njobs:\n")
                    self.assertIn("workflow YAML refused: workflow mapping keys must be strings", self.check(1).stderr)
                    self.tearDown()
                    self.setUp()

    def test_different_complete_action_pin_is_refused(self):
        for filename, action, pin in (
            ("symbolic-check.yml", "erlef/setup-beam", "54075bcc5e249e4758d363f27d099f55d843f124"),
            ("symbolic-gleam.yml", "actions/setup-node", "949feb2413d6458794dcd2491c4babbbce0c15c1"),
        ):
            with self.subTest(filename=filename):
                self.change(filename, f"{action}@{pin}", f"{action}@" + "0" * 40)
                self.assertIn(f'the pinned step "uses: {action}@{pin}" is missing or changed', self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_missing_pin_refuses_actual_cli(self):
        guard = self.root / "check-ci-runners.py"
        shutil.copy2(GUARD, guard)
        result = subprocess.run([sys.executable, str(guard)], cwd=self.root,
                                capture_output=True, text=True, check=False)
        self.assertNotEqual(0, result.returncode)
        self.assertIn("YAML parser pin refused", result.stderr)
        shutil.copy2(ROOT / "scripts/ci-yaml-parser.py", self.root)
        result = subprocess.run([sys.executable, str(guard)], cwd=self.root,
                                capture_output=True, text=True, check=False)
        self.assertNotEqual(0, result.returncode)
        self.assertIn("YAML parser pin refused", result.stderr)

    def test_duplicate_key_and_unsupported_document_directive(self):
        for filename, name in (("symbolic-check.yml", "Check"), ("symbolic-gleam.yml", "Gleam")):
            with self.subTest(filename=filename, shape="duplicate"):
                self.change(filename, f"name: {name}\n", f"name: {name}\nname: {name}\n")
                self.assertIn('found duplicate key "name"', self.check(1).stderr)
                self.tearDown()
                self.setUp()
            with self.subTest(filename=filename, shape="directive"):
                self.change(filename, f"name: {name}\n", f"%YAML 1.2\n---\nname: {name}\n")
                self.assertIn("one YAML document without directives is required", self.check(1).stderr)
                self.tearDown()
                self.setUp()

    def test_input_byte_limit_before_parsing(self):
        path = self.root / ".github" / "workflows" / "symbolic-gleam.yml"
        data = path.read_bytes()
        limit = 128 * 1024
        # A harmless comment at the exact limit preserves the parsed policy.
        at_limit = data + b"#" + b"x" * (limit - len(data) - 2) + b"\n"
        self.assertEqual(limit, len(at_limit))
        path.write_bytes(at_limit)
        self.check(0)
        path.write_bytes(at_limit + b"\n")
        self.assertIn("workflow exceeds byte limit", self.check(1).stderr)

    def test_composition_depth_and_node_limits(self):
        filename = "symbolic-gleam.yml"
        for depth, reason in ((20, "workflow top-level keys are not the reviewed ones"),
                              (40, "maximum depth of data structure exceeded")):
            with self.subTest(depth=depth):
                nested = "extra:\n" + "".join("  " * i + "key:\n" for i in range(1, depth))
                nested += "  " * depth + "leaf: value\n"
                self.change(filename, "jobs:\n", nested + "jobs:\n")
                self.assertIn(reason, self.check(1).stderr)
                self.tearDown()
                self.setUp()
        self.change(filename, "jobs:\n", "extra:\n" + "  - x\n" * 10001 + "jobs:\n")
        self.assertIn("workflow YAML node limit exceeded", self.check(1).stderr)



if __name__ == "__main__":
    unittest.main()
