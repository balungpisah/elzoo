#!/usr/bin/env python3
"""Unit tests and adversarial negative controls for scripts/check-ci-runners.py."""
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

    def test_rejects_missing_and_multiline_runs_on(self):
        mutated = re.sub(r"^    runs-on: ubuntu-24\.04\n", "", CHECK_SRC, count=1, flags=re.M)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        self.assertEqual(1, self.run_guard().returncode)

        mutated = CHECK_SRC.replace("    runs-on: ubuntu-24.04\n", "    runs-on: ubuntu-24.04\n      self-hosted\n", 1)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        self.assertEqual(1, self.run_guard().returncode)

    def test_rejects_job_container(self):
        for filename, src in (("symbolic-check.yml", CHECK_SRC), ("symbolic-gleam.yml", GLEAM_SRC)):
            with self.subTest(filename=filename):
                mutated = src.replace("    steps:\n", "    container: ubuntu:24.04\n    steps:\n", 1)
                (self.workflows / filename).write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)
                self.assertIn("container", result.stderr)
                (self.workflows / filename).write_text(src, encoding="utf-8")

    def test_rejects_missing_extra_and_symlinked_workflows(self):
        (self.workflows / "extra.yml").write_text(GLEAM_SRC, encoding="utf-8")
        self.assertEqual(1, self.run_guard().returncode)
        (self.workflows / "extra.yml").unlink()
        (self.workflows / "symbolic-gleam.yml").unlink()
        self.assertEqual(1, self.run_guard().returncode)

        real_dir = self.root / "real_github"
        (real_dir / "workflows").mkdir(parents=True)
        (real_dir / "workflows" / "symbolic-check.yml").write_text(CHECK_SRC, encoding="utf-8")
        (real_dir / "workflows" / "symbolic-gleam.yml").write_text(GLEAM_SRC, encoding="utf-8")
        symlink_root = self.root / "sym"
        symlink_root.mkdir()
        (symlink_root / ".github").symlink_to(real_dir)
        self.assertEqual(1, self.run_guard(cwd=symlink_root).returncode)

    def test_rejects_write_escaped_and_missing_permissions(self):
        mutated = CHECK_SRC.replace("  contents: read", "  contents: write", 1)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        self.assertEqual(1, self.run_guard().returncode)

        mutated = CHECK_SRC.replace("permissions:\n  contents: read\n", 'permissions: "\\x77rite-all"\n', 1)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        self.assertEqual(1, self.run_guard().returncode)

        mutated = CHECK_SRC.replace("permissions:\n  contents: read\n", "", 1)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("permissions", result.stderr)

    def test_rejects_forbidden_and_escaped_triggers(self):
        for replacement in (
            "  pull_request_target:\n",
            "  workflow_run:\n",
            '  "pull_request_\\x74arget":\n',
        ):
            with self.subTest(replacement=replacement):
                mutated = CHECK_SRC.replace("  pull_request:\n", replacement, 1)
                (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
                self.assertEqual(1, self.run_guard().returncode)

    def test_rejects_flow_mappings_quoted_keys_anchors_and_duplicates(self):
        cases = [
            CHECK_SRC.replace("name: Check\n", "name: Check\nx-base: &base\n", 1),
            CHECK_SRC.replace("    steps:\n", "    'container': ubuntu:24.04\n    steps:\n", 1),
            CHECK_SRC.replace("  pull_request:\n", "  pull_request: {}\n", 1),
            CHECK_SRC.replace("    runs-on: ubuntu-24.04\n", "    runs-on: self-hosted\n    runs-on: ubuntu-24.04\n", 1),
        ]
        for idx, mutated in enumerate(cases):
            with self.subTest(case=idx):
                (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
                self.assertEqual(1, self.run_guard().returncode)

    def test_rejects_unpinned_uses_variants(self):
        variants = [
            # Standard tag pin
            re.sub(r"actions/checkout@[0-9a-f]{40}", "actions/checkout@v7", CHECK_SRC, count=1),
            # Zero-indent sequence under steps
            GLEAM_SRC.replace(
                "    steps:\n      - name: Refuse a fork pull request\n",
                "    steps:\n    - uses: evil/action@main\n      - name: Refuse a fork pull request\n",
                1,
            ),
            # Next-line scalar value
            GLEAM_SRC.replace(
                "    steps:\n",
                "    steps:\n      - uses:\n          evil/action@main\n",
                1,
            ),
            # Quoted uses key
            GLEAM_SRC.replace(
                "    steps:\n",
                '    steps:\n      - "uses": evil/action@main\n',
                1,
            ),
            # Plain scalar ending with :|
            GLEAM_SRC.replace(
                "    steps:\n",
                "    steps:\n      - name: foo:|\n        uses: evil/action@main\n",
                1,
            ),
        ]
        for idx, mutated in enumerate(variants):
            target = "symbolic-check.yml" if idx == 0 else "symbolic-gleam.yml"
            with self.subTest(variant=idx):
                (self.workflows / target).write_text(mutated, encoding="utf-8")
                self.assertEqual(1, self.run_guard().returncode)
                (self.workflows / target).write_text(CHECK_SRC if idx == 0 else GLEAM_SRC, encoding="utf-8")

    def test_rejects_case_sensitivity_bypasses(self):
        cases = [
            ("symbolic-check.yml", CHECK_SRC.replace("    steps:\n", "    Container: evil:latest\n    steps:\n", 1)),
            ("symbolic-gleam.yml", GLEAM_SRC.replace("    steps:\n", "    Permissions: write-all\n    steps:\n", 1)),
            ("symbolic-gleam.yml", GLEAM_SRC.replace("    steps:\n", "    steps:\n      - Uses: evil/action@main\n", 1)),
            ("symbolic-check.yml", CHECK_SRC.replace("  pull_request:\n", "  Pull_Request_Target:\n", 1)),
            ("symbolic-check.yml", CHECK_SRC.replace("    if: ${{ needs.check-plan.outputs.run == 'true' }}\n", "    If: ${{ always() }}\n", 1)),
            ("symbolic-check.yml", CHECK_SRC.replace("    if: ${{ needs.check-plan.outputs.run == 'true' }}\n", "    if: ${{ Always() }}\n", 1)),
        ]
        for idx, (filename, mutated) in enumerate(cases):
            with self.subTest(case=idx):
                (self.workflows / filename).write_text(mutated, encoding="utf-8")
                self.assertEqual(1, self.run_guard().returncode)
                (self.workflows / filename).write_text(CHECK_SRC if filename == "symbolic-check.yml" else GLEAM_SRC, encoding="utf-8")

    def test_rejects_relative_owner_in_sha_pin(self):
        mutated = re.sub(r"actions/checkout@([0-9a-f]{40})", r"./checkout@\1", CHECK_SRC, count=1)
        (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
        self.assertEqual(1, self.run_guard().returncode)

    def test_rejects_removed_disabled_inverted_or_pre_uses_fork_guard(self):
        # 1. Remove check-plan's job-level fork if: gate
        mutated_check = re.sub(r"^    if: \$\{\{ github\.event_name == 'push'.*\n", "", CHECK_SRC, count=1, flags=re.M)
        (self.workflows / "symbolic-check.yml").write_text(mutated_check, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("fork", result.stderr)

        # 2. Inverted job-level fork if: gate
        inverted = re.sub(
            r"^    if: \$\{\{ github\.event_name == 'push'.*$",
            "    if: ${{ !(github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository) }}",
            CHECK_SRC,
            count=1,
            flags=re.M,
        )
        (self.workflows / "symbolic-check.yml").write_text(inverted, encoding="utf-8")
        self.assertEqual(1, self.run_guard().returncode)

        # 3. Tautological job-level fork if: gate
        tautological = re.sub(
            r"^    if: \$\{\{ github\.event_name == 'push'.*$",
            "    if: ${{ true || (github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository) }}",
            CHECK_SRC,
            count=1,
            flags=re.M,
        )
        (self.workflows / "symbolic-check.yml").write_text(tautological, encoding="utf-8")
        self.assertEqual(1, self.run_guard().returncode)
        (self.workflows / "symbolic-check.yml").write_text(CHECK_SRC, encoding="utf-8")

        # 4. Toothless, disabled, commented-out, literal-env, or post-uses refusal step in symbolic-gleam.yml
        gleam_cases = [
            GLEAM_SRC.replace("exit 1", "echo skipped"),
            GLEAM_SRC.replace(
                "      - name: Refuse a fork pull request\n",
                "      - name: Refuse a fork pull request\n        continue-on-error: true\n",
                1,
            ),
            GLEAM_SRC.replace(
                "      - name: Refuse a fork pull request\n",
                "      - name: Refuse a fork pull request\n        if: false\n",
                1,
            ),
            GLEAM_SRC.replace(
                '          if [ "$EVENT" = pull_request ] && [ "$HEAD_REPO" != "$REPO" ]; then\n'
                '            echo "fork pull requests are not checked; push the change to a branch of this repository"\n'
                '            exit 1\n'
                '          fi\n',
                '          # if [ "$EVENT" = pull_request ] && [ "$HEAD_REPO" != "$REPO" ]; then exit 1; fi\n'
                '          echo bypassed\n',
                1,
            ),
            GLEAM_SRC.replace("EVENT: ${{ github.event_name }}", "EVENT: github.event_name", 1),
            GLEAM_SRC.replace(
                "      - name: Refuse a fork pull request\n",
                "      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1\n"
                "      - name: Refuse a fork pull request\n",
                1,
            ),
            GLEAM_SRC.replace(
                "      - name: Refuse a fork pull request\n",
                "      - name: Refuse a fork pull request\n        shell: python\n",
                1,
            ),
            GLEAM_SRC.replace(
                '          if [ "$EVENT" = pull_request ] && [ "$HEAD_REPO" != "$REPO" ]; then\n',
                '          exit 0\n          if [ "$EVENT" = pull_request ] && [ "$HEAD_REPO" != "$REPO" ]; then\n',
                1,
            ),
            # Echo command separator, backslash continuation, newline, command substitution, exit 256
            GLEAM_SRC.replace(
                '            echo "fork pull requests are not checked; push the change to a branch of this repository"\n',
                '            echo "fork"; exit 0\n',
                1,
            ),
            GLEAM_SRC.replace(
                '            echo "fork pull requests are not checked; push the change to a branch of this repository"\n',
                '            echo "fork" \\\n',
                1,
            ),
            GLEAM_SRC.replace(
                '            echo "fork pull requests are not checked; push the change to a branch of this repository"\n',
                '            echo\n            exit 0\n',
                1,
            ),
            GLEAM_SRC.replace(
                '            echo "fork pull requests are not checked; push the change to a branch of this repository"\n',
                '            echo "$(id)"\n',
                1,
            ),
            GLEAM_SRC.replace("exit 1", "exit 256", 1),
            # Job-level and workflow-level defaults.run.shell (+ case-sensitivity)
            GLEAM_SRC.replace(
                "        working-directory: spikes/gleam_ui\n",
                "        working-directory: spikes/gleam_ui\n        shell: true {0}\n",
                1,
            ),
            GLEAM_SRC.replace(
                "        working-directory: spikes/gleam_ui\n",
                "        working-directory: spikes/gleam_ui\n        Shell: true {0}\n",
                1,
            ),
            GLEAM_SRC.replace(
                "permissions:\n  contents: read\n",
                "permissions:\n  contents: read\ndefaults:\n  run:\n    shell: true {0}\n",
                1,
            ),
            # Multiline quote hiding #; exit 0 (Bypass A)
            GLEAM_SRC.replace(
                '            echo "fork pull requests are not checked; push the change to a branch of this repository"\n',
                '            echo "\n            #"; exit 0; echo "\n            "\n',
                1,
            ),
            # Double-quoted YAML \L (U+2028) splitlines bypass (Bypass B)
            GLEAM_SRC.replace(
                '        run: |\n'
                '          if [ "$EVENT" = pull_request ] && [ "$HEAD_REPO" != "$REPO" ]; then\n'
                '            echo "fork pull requests are not checked; push the change to a branch of this repository"\n'
                '            exit 1\n'
                '          fi\n',
                '        run: "if [ \\"$EVENT\\" = pull_request ] && [ \\"$HEAD_REPO\\" != \\"$REPO\\" ]; then\\necho \\"hi\\"\\L#; exit 0\\nexit 1\\nfi\\n"\n',
                1,
            ),
        ]
        for idx, mutated in enumerate(gleam_cases):
            with self.subTest(gleam_case=idx):
                (self.workflows / "symbolic-gleam.yml").write_text(mutated, encoding="utf-8")
                self.assertEqual(1, self.run_guard().returncode)

    def test_rejects_success_bypass_and_pre_refusal_run_step(self):
        # Status functions like success() / !success() can alter default skip propagation on needs
        mutated_check = CHECK_SRC.replace(
            "    if: ${{ needs.check-plan.outputs.run == 'true' }}\n",
            "    if: ${{ !success() }}\n",
            1,
        )
        (self.workflows / "symbolic-check.yml").write_text(mutated_check, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("fork", result.stderr)
        (self.workflows / "symbolic-check.yml").write_text(CHECK_SRC, encoding="utf-8")

        # A run: step placed before Refuse a fork pull request must be rejected
        mutated_gleam = GLEAM_SRC.replace(
            "    steps:\n      - name: Refuse a fork pull request\n",
            "    steps:\n      - name: Sneaky pre-refusal step\n        run: echo pwn\n      - name: Refuse a fork pull request\n",
            1,
        )
        (self.workflows / "symbolic-gleam.yml").write_text(mutated_gleam, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("first-step fork refusal", result.stderr)

    def test_rejects_unpinned_or_privileged_service_containers(self):
        unpinned = re.sub(r"@sha256:[0-9a-f]{64}", "", CHECK_SRC, count=1)
        (self.workflows / "symbolic-check.yml").write_text(unpinned, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("@sha256 digest", result.stderr)

        # First-class GitHub Actions services.<id>.volumes key must be rejected
        with_volumes = CHECK_SRC.replace(
            "        ports:\n          - 5432:5432\n",
            "        ports:\n          - 5432:5432\n        volumes:\n          - /:/host\n",
            1,
        )
        (self.workflows / "symbolic-check.yml").write_text(with_volumes, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("forbidden service key", result.stderr)

        for bad_opt in (
            "--privileged",
            "--cap-add=SYS_ADMIN",
            "--pid=host",
            "--network=host",
            "-v /:/host",
            "-v/:/host",
            "-iv /:/host",
            "-tv /:/host",
            "--volumes-from=other",
            "--mount type=bind,source=/,target=/host",
            "${{ env.DOCKER_OPTS }}",
        ):
            with self.subTest(bad_opt=bad_opt):
                mutated = CHECK_SRC.replace("--health-cmd", f"{bad_opt} --health-cmd", 1)
                (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)
                self.assertIn("forbidden container option", result.stderr)

        # POSIX vs .NET quoting differential bypasses in services.<id>.options must be rejected
        for bad_health in (
            "--health-cmd 'pg_isready --privileged -v /:/host'",
            r"--health-cmd pg_isready\ --privileged",
            r"--health-cmd=pg_isready\ --privileged",
            '--health-cmd "pg_isready""--privileged"',
            '--health-cmd pg"isready --privileged"',
            '--health-cmd=""',
            '--health-cmd "unterminated',
            "--health-cmd pg_isready\n          --privileged",
        ):
            with self.subTest(bad_health=bad_health):
                mutated = CHECK_SRC.replace(
                    '--health-cmd "pg_isready -U postgres"', bad_health, 1
                )
                (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)

        # Unquoted actions/runner services.<id>.ports injection must be rejected
        for bad_ports in (
            '          - "5432:5432 --privileged -v /:/host"\n',
            '          - "5432:5432 ${{ env.DOCKER_OPTS }}"\n',
            '          - "70000:5432"\n',
            '          - "0:5432"\n',
            '          - "5432:5432/sctp"\n',
            '          - true\n',
        ):
            with self.subTest(bad_ports=bad_ports):
                mutated = CHECK_SRC.replace("          - 5432:5432\n", bad_ports, 1)
                (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)
                self.assertIn("port", result.stderr)

    def test_first_step_fork_refusal_bypasses_refused(self):
        # 1a. Extra/exported-function env key in step 0 (BASH_FUNC_exit%% hijack)
        for extra_step_env in (
            '          BASH_FUNC_exit%%: "() { return 0; }"\n',
            '          BASH_ENV: /tmp/evil.sh\n',
            '          EXTRA_VAR: foo\n',
        ):
            with self.subTest(extra_step_env=extra_step_env.strip()):
                mutated = GLEAM_SRC.replace(
                    "          REPO: ${{ github.repository }}\n",
                    "          REPO: ${{ github.repository }}\n" + extra_step_env,
                    1,
                )
                (self.workflows / "symbolic-gleam.yml").write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)

        # 1b. Non-allowlisted job-level env key on first-step fork-refusal job
        for bad_job_env in (
            '      BASH_FUNC_exit%%: "() { return 0; }"\n',
            '      BASH_ENV: /tmp/evil.sh\n',
            '      UNLISTED: value\n',
        ):
            with self.subTest(bad_job_env=bad_job_env.strip()):
                mutated = GLEAM_SRC.replace(
                    "      ImageOS: ubuntu24\n",
                    "      ImageOS: ubuntu24\n" + bad_job_env,
                    1,
                )
                (self.workflows / "symbolic-gleam.yml").write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)
                self.assertIn("allowlist", result.stderr)

        # 1c. Workflow-level env on a workflow with a first-step fork-refusal job
        mutated = GLEAM_SRC.replace(
            "permissions:\n  contents: read\n",
            "permissions:\n  contents: read\n\nenv:\n  ImageOS: ubuntu24\n",
            1,
        )
        (self.workflows / "symbolic-gleam.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("workflow-level env", result.stderr)

        # 2. Unconditional status function (always()/failure()) in steps[1:]
        for bad_if in ("if: ${{ always() }}", "if: ${{ failure() }}"):
            with self.subTest(bad_if=bad_if):
                mutated = GLEAM_SRC.replace(
                    "      - name: Verify the GitHub-hosted runner\n",
                    f"      - name: Verify the GitHub-hosted runner\n        {bad_if}\n",
                    1,
                )
                (self.workflows / "symbolic-gleam.yml").write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)
                self.assertIn("status function", result.stderr)

        # 3. Job-level continue-on-error on first-step fork-refusal job
        mutated = GLEAM_SRC.replace(
            "    timeout-minutes: 30\n",
            "    timeout-minutes: 30\n    continue-on-error: true\n",
            1,
        )
        (self.workflows / "symbolic-gleam.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("continue-on-error", result.stderr)

        # 4. services: declared on first-step fork-refusal job (starts before step 0)
        services_block = (
            "    services:\n"
            "      postgres:\n"
            "        image: postgres@sha256:" + ("a" * 64) + "\n"
            "        env:\n"
            "          POSTGRES_PASSWORD: x\n"
            "        ports:\n"
            "          - 5432:5432\n"
        )
        mutated = GLEAM_SRC.replace(
            "    timeout-minutes: 30\n",
            "    timeout-minutes: 30\n" + services_block,
            1,
        )
        (self.workflows / "symbolic-gleam.yml").write_text(mutated, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("services", result.stderr)

    def test_trigger_allowlist_rejects_non_allowlisted_and_empty_triggers(self):
        for trigger in (
            "issue_comment",
            "discussion",
            "workflow_call",
            "schedule",
            "repository_dispatch",
            "pull_request_target",
            "workflow_run",
        ):
            with self.subTest(trigger=trigger):
                mutated = CHECK_SRC.replace("  workflow_dispatch:\n", f"  {trigger}:\n", 1)
                (self.workflows / "symbolic-check.yml").write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)
                self.assertIn("disallowed triggers", result.stderr)

        empty_triggers = re.sub(
            r"^on:\n(?:  .*\n)+",
            "on: []\n",
            CHECK_SRC,
            count=1,
            flags=re.M,
        )
        (self.workflows / "symbolic-check.yml").write_text(empty_triggers, encoding="utf-8")
        result = self.run_guard()
        self.assertEqual(1, result.returncode)
        self.assertIn("must not be empty", result.stderr)

    def test_rejects_expression_interpolation_in_step_run(self):
        for filename, src, anchor, injected in (
            (
                "symbolic-check.yml",
                CHECK_SRC,
                '        run: sh scripts/run-ci-check.sh --part root-a --shard "$SHARD/$SHARD_COUNT"\n',
                "        run: sh scripts/run-ci-check.sh --part root-a --shard ${{ matrix.shard }}/${{ needs.check-plan.outputs.root_count }}\n",
            ),
            (
                "symbolic-gleam.yml",
                GLEAM_SRC,
                "      - run: ./scripts/check.sh\n",
                "      - run: echo ${{ github.event.pull_request.title }}\n",
            ),
        ):
            with self.subTest(filename=filename):
                mutated = src.replace(anchor, injected, 1)
                self.assertNotEqual(src, mutated)
                (self.workflows / filename).write_text(mutated, encoding="utf-8")
                result = self.run_guard()
                self.assertEqual(1, result.returncode)
                self.assertIn("expression interpolation in run:", result.stderr)
                (self.workflows / filename).write_text(src, encoding="utf-8")

    def test_yaml_parser_rejects_self_attesting_tampered_manifest(self):
        import hashlib
        import json
        import shutil

        sandbox = self.root / "yaml_tamper"
        scripts_copy = sandbox / "scripts"
        scripts_copy.mkdir(parents=True)
        shutil.copy2(ROOT / "scripts" / "ci-yaml-parser.py", scripts_copy / "ci-yaml-parser.py")
        shutil.copytree(ROOT / "scripts" / "vendor", scripts_copy / "vendor")

        # Tamper a vendored module AND update expected-members.json to match the tampered bytes.
        target = scripts_copy / "vendor" / "ruamel" / "yaml" / "__init__.py"
        tampered_bytes = target.read_bytes() + b"\n# tampered\n"
        target.write_bytes(tampered_bytes)
        manifest = scripts_copy / "vendor" / "ruamel-yaml-0.19.1" / "expected-members.json"
        entries = json.loads(manifest.read_text(encoding="utf-8"))
        for entry in entries:
            if entry["destination"] == "ruamel/yaml/__init__.py":
                entry["size"] = len(tampered_bytes)
                entry["sha256"] = hashlib.sha256(tampered_bytes).hexdigest()
        manifest.write_text(json.dumps(entries, indent=2) + "\n", encoding="utf-8")

        probe = (
            "import importlib.util, pathlib\n"
            f"spec = importlib.util.spec_from_file_location('p', {str(scripts_copy / 'ci-yaml-parser.py')!r})\n"
            "mod = importlib.util.module_from_spec(spec)\n"
            "spec.loader.exec_module(mod)\n"
            "mod.load_pinned_yaml()\n"
        )
        result = subprocess.run(
            [sys.executable, "-I", "-S", "-B", "-c", probe],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(0, result.returncode)
        self.assertIn("manifest digest mismatch", result.stderr)


if __name__ == "__main__":
    unittest.main()
