#!/usr/bin/env python3
"""ELZ-071: offline controls for scripts/ci-change-class.py (the documentation-only allowlist).

The classifier tests use real Git repositories in temporary directories; the allowlist guard test scans the
repository sources.
"""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("ci_change_class", ROOT / "scripts/ci-change-class.py")
cc = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(cc)

Z = "0" * 40
H = "a" * 40


def raw(*entries):
    """Git's `--raw -z` output for (old_mode, new_mode, status, path) entries."""
    return "".join(f":{old} {new} {H} {H} {status}\x00{path}\x00" for old, new, status, path in entries)


def file_entry(path, status="M"):
    return ("100644", "100644", status, path)


class Allowlist(unittest.TestCase):
    ALLOWED = ["docs/a.md", "docs/work/ELZ-010.md", "docs/plans/release-plan.json", "docs/deep/a/b/c/d.md",
               "tasks/ELZ-071-docs-only-fast-path.md", "tasks/x", "README.md", "GOAL.md", "PLAN.md", "AGENTS.md",
               "CLAUDE.md", "docs/consuming.md.bak", "docs/Consuming.md"]
    DENIED = [
        # code and configuration of every kind
        ".github/workflows/symbolic-check.yml", ".github/CODEOWNERS", "scripts/ci-change-class.py",
        "scripts/x.md", "lib/elzoo/export.ex", "lib/x.md", "test/registry_test.exs", "test/x.md",
        "pieces/core/selection/README.md", "pieces/core/selection/piece.json", "pieces/x/y/docs/a.md",
        "config/config.exs", "registry/catalogue.json", "mix.exs", "mix.lock", "LEDGER.md",
        "LICENSE", "NOTICE", ".gitignore", ".formatter.exs", "spikes/gleam_ui/README.md",
        # files that code reads
        "docs/consuming.md",
        # look-alikes
        "docs-x/a.md", "tasks-x/a.md", "docs", "tasks", "docs/", "tasks/", "doc/a.md", "Docs/a.md", "TASKS/a.md",
        "readme.md", "Readme.md", "README.md/x", "README.markdown", "GOAL.md.x", "PLAN.mdx", "xdocs/a.md",
        "agents.md", "Agents.md", "AGENTS.md/x", "AGENTS.mdx", "AGENTS.md.x", "docs/AGENTS.md/../x", "a/AGENTS.md",
        "claude.md", "Claude.md", "CLAUDE.md/x", "CLAUDE.mdx", "CLAUDE.md.x", "a/CLAUDE.md",
        "a/docs/b.md", "a/tasks/b.md", "scripts/docs/a.md",
        # traversal and odd forms
        "docs/../scripts/x.py", "docs/..", "../docs/a.md", "docs/./a.md", "./docs/a.md", "docs//a.md",
        "/docs/a.md", "docs\\a.md", "docs/a.md\nscripts/x.py", "docs/a\rb.md", "docs/a.md\x00", " docs/a.md", "docs/a.md ",
        "\tdocs/a.md", "", " ", None, 5, b"docs/a.md",
    ]

    def test_each_allowed_path(self):
        for path in self.ALLOWED:
            with self.subTest(path=path):
                self.assertTrue(cc.doc_path(path))

    def test_each_denied_path(self):
        for path in self.DENIED:
            with self.subTest(path=path):
                self.assertFalse(cc.doc_path(path))

    def test_the_files_that_code_reads_are_not_documentation(self):
        self.assertEqual({"docs/consuming.md"}, set(cc.READ_BY_CODE))
        for path in cc.READ_BY_CODE:
            self.assertFalse(cc.doc_path(path))

    def test_a_change_is_documentation_only_when_every_entry_is(self):
        self.assertTrue(cc.docs_only([file_entry("docs/a.md"), file_entry("tasks/b.md"), file_entry("README.md")]))
        self.assertTrue(cc.docs_only([("000000", "100644", "A", "docs/new.md")]))   # added
        self.assertTrue(cc.docs_only([("100644", "000000", "D", "docs/old.md")]))   # deleted
        self.assertTrue(cc.docs_only([("100644", "100755", "M", "docs/x.sh")]))     # mode change of a doc file

    def test_one_code_path_makes_the_whole_change_code(self):
        for code in ("scripts/x.py", "lib/x.ex", "LEDGER.md", ".github/workflows/symbolic-check.yml",
                     "docs/consuming.md", "scripts/ci-change-class.py"):
            with self.subTest(code=code):
                self.assertFalse(cc.docs_only([file_entry("docs/a.md"), file_entry(code), file_entry("tasks/b.md")]))
                self.assertFalse(cc.docs_only([file_entry(code), file_entry("docs/a.md")]))

    def test_an_empty_list_is_not_documentation(self):
        self.assertFalse(cc.docs_only([]))

    def test_symlink_and_submodule_entries_are_never_documentation(self):
        for old, new in (("120000", "120000"), ("000000", "120000"), ("120000", "000000"), ("100644", "120000"),
                         ("120000", "100644"), ("160000", "160000"), ("000000", "160000"), ("160000", "000000")):
            with self.subTest(old=old, new=new):
                self.assertFalse(cc.docs_only([(old, new, "M", "docs/link")]))
                self.assertFalse(cc.docs_only([file_entry("docs/a.md"), (old, new, "M", "docs/link")]))


class ParseRaw(unittest.TestCase):
    def test_valid_output(self):
        entries = cc.parse_raw(raw(file_entry("docs/a.md"), ("000000", "100644", "A", "tasks/b.md")))
        self.assertEqual([("100644", "100644", "M", "docs/a.md"), ("000000", "100644", "A", "tasks/b.md")], entries)

    def test_empty_output_is_an_empty_list(self):
        self.assertEqual([], cc.parse_raw(""))

    def test_paths_with_spaces_and_unusual_characters_are_kept_whole(self):
        entries = cc.parse_raw(raw(file_entry("docs/a b.md"), file_entry("docs/éè.md"), file_entry("docs/a\nb.md")))
        self.assertEqual(["docs/a b.md", "docs/éè.md", "docs/a\nb.md"], [e[3] for e in entries])
        self.assertFalse(cc.docs_only(entries))  # a newline in a path is odd and refused

    def test_unknown_shapes_raise(self):
        bad = {
            "odd number of fields": raw(file_entry("docs/a.md")) + ":100644 100644 " + H + " " + H + " M\x00",
            "rename status": raw(("100644", "100644", "R", "docs/a.md")),
            "copy status": raw(("100644", "100644", "C", "docs/a.md")),
            "lowercase status": raw(("100644", "100644", "m", "docs/a.md")),
            "short sha": f":100644 100644 {'a' * 39} {H} M\x00docs/a.md\x00",
            "no colon": f"100644 100644 {H} {H} M\x00docs/a.md\x00",
            "bad mode": f":10064 100644 {H} {H} M\x00docs/a.md\x00",
            "combined diff": f"::100644 100644 100644 {H} {H} {H} MM\x00docs/a.md\x00",
            "plain text": "docs/a.md\n",
            "header only": f":100644 100644 {H} {H} M\x00",
            "newline separated": f":100644 100644 {H} {H} M\ndocs/a.md\n",
        }
        for label, output in bad.items():
            with self.subTest(label=label):
                with self.assertRaises(cc.Unclear):
                    cc.parse_raw(output)


class FakeRun:
    """A stand-in for subprocess.run that answers with fixed output."""

    def __init__(self, stdout="", returncode=0, error=None):
        self.stdout, self.returncode, self.error, self.calls = stdout, returncode, error, []

    def __call__(self, argv, **kwargs):
        self.calls.append(argv)
        if self.error:
            raise self.error
        return subprocess.CompletedProcess(argv, self.returncode, self.stdout, "")


class RangeClassification(unittest.TestCase):
    def test_documentation_range(self):
        run = FakeRun(raw(file_entry("docs/a.md")))
        self.assertTrue(cc.classify_range("main", "task/ELZ-071", run))
        self.assertEqual([["git", "diff", "--raw", "-z", "--no-renames", "--no-abbrev", "--ignore-submodules=none",
                           "--no-relative", "main...task/ELZ-071", "--"]], run.calls)
        self.assertEqual(run.calls[0], cc.diff_argv("main", "task/ELZ-071"))

    def test_code_range(self):
        self.assertFalse(cc.classify_range(H, "b" * 40, FakeRun(raw(file_entry("docs/a.md"), file_entry("lib/x.ex")))))

    def test_every_failure_means_not_documentation(self):
        cases = {
            "git failed": FakeRun(raw(file_entry("docs/a.md")), returncode=128),
            "empty list": FakeRun(""),
            "malformed": FakeRun("garbage"),
            "rename": FakeRun(raw(("100644", "100644", "R", "docs/a.md"))),
            "timeout": FakeRun(error=subprocess.TimeoutExpired(["git"], 60)),
            "git missing": FakeRun(error=FileNotFoundError("git")),
            "undecodable output": FakeRun(error=UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid")),
            "value error": FakeRun(error=ValueError("x")),
        }
        for label, run in cases.items():
            with self.subTest(label=label):
                self.assertFalse(cc.classify_range("main", "head", run))

    def test_unsafe_revision_arguments_are_refused_before_git_runs(self):
        for value in ("", None, "--output=x", "a b", "a;b", "$(x)", "a\nb", "-x", "-", "--", "x" * 201, "a`b`",
                      "a\x00b", "a\tb", "a'b", 'a"b', "a|b", "a&b", "a>b"):
            with self.subTest(value=value):
                run = FakeRun(raw(file_entry("docs/a.md")))
                self.assertFalse(cc.classify_range(value, "head", run))
                self.assertFalse(cc.classify_range("main", value, run))
                self.assertEqual([], run.calls)


    def test_the_hosts_git_configuration_cannot_hide_a_change(self):
        # Real Git with the settings that would change the raw output: a gitlink hidden by diff.ignoreSubmodules,
        # and paths made relative to the working directory by diff.relative.
        self.assertIn("--ignore-submodules=none", cc.diff_argv("main", "head"))
        self.assertIn("--no-relative", cc.diff_argv("main", "head"))

    def test_the_hosts_git_configuration_cannot_hide_a_change_in_a_real_repository(self):
        repo = GitRepository("test_a_submodule_entry_is_never_documentation")
        repo.setUp()
        self.addCleanup(repo.doCleanups)
        repo.git("config", "diff.ignoreSubmodules", "all")
        repo.git("config", "diff.relative", "true")
        repo.branch(lambda: (repo.write("docs/b.md", "b\n"), repo.gitlink("docs/sub")))
        # With the host setting, a plain diff does not list the gitlink; diff_argv does.
        plain = subprocess.run(["git", "-C", repo.dir, "diff", "--raw", "HEAD^1...HEAD^2"], capture_output=True, text=True).stdout
        self.assertNotIn("160000", plain)
        self.assertFalse(repo.github())
        repo.git("switch", "-q", "main")
        repo.git("reset", "-q", "--hard", "HEAD~1")
        repo.git("branch", "-qD", "pr")
        repo.branch(lambda: (repo.write("scripts/outside.py", "x\n"), Path(repo.dir, "docs").mkdir(exist_ok=True),
                             repo.write("docs/c.md", "c\n")))
        cwd = os.getcwd()
        os.chdir(Path(repo.dir) / "docs")   # diff.relative would limit a plain diff to this directory
        try:
            self.assertFalse(cc.classify_github({"GITHUB_EVENT_NAME": "pull_request"}))
        finally:
            os.chdir(cwd)

    def test_git_prints_full_object_names_so_that_the_parser_can_read_the_real_output(self):
        # Without --no-abbrev Git shortens the names to 7 characters and every real change would be "unclear".
        self.assertIn("--no-abbrev", cc.diff_argv("main", "head"))
        self.assertIsNotNone(cc.RAW.match(f":000000 100644 {Z} {H} A"))
        self.assertIsNone(cc.RAW.match(":000000 100644 0000000 6178079 A"))


class GitRepository(unittest.TestCase):
    """Real Git: the same commands that the CI workflow runs."""

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="elzoo-class-test-")
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "t@example.invalid")
        self.git("config", "user.name", "t")
        self.git("config", "commit.gpgsign", "false")
        self.write("docs/a.md", "a\n")
        self.write("scripts/tool.py", "print(1)\n")
        self.write("README.md", "r\n")
        self.git("add", ".")
        self.git("commit", "-qm", "base")

    def git(self, *argv):
        result = subprocess.run(["git", "-C", self.dir, *argv], capture_output=True, text=True, check=True)
        return result.stdout.strip()

    def write(self, relative, text):
        path = Path(self.dir) / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def gitlink(self, relative):
        """A real gitlink (mode 160000): an embedded repository, which `git add` stores as a submodule entry.
        (`update-index --cacheinfo` is not enough: `git add -A` drops an entry that has no directory.)"""
        path = Path(self.dir) / relative
        path.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "-C", str(path), "init", "-q"], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(path), "-c", "user.email=t@example.invalid", "-c", "user.name=t",
                        "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "inner"],
                       check=True, capture_output=True)

    def branch(self, change):
        """Commit `change()` on a branch, merge it into main with a merge commit and return the merge commit."""
        self.git("switch", "-qc", "pr")
        change()
        self.git("add", "-A")
        self.git("commit", "-qm", "pr", "--allow-empty")
        self.git("switch", "-q", "main")
        self.git("merge", "-q", "--no-ff", "pr", "-m", "merge")
        return self.git("rev-parse", "HEAD")

    def github(self, event="pull_request"):
        env = {"GITHUB_EVENT_NAME": event}
        cwd = os.getcwd()
        os.chdir(self.dir)
        try:
            return cc.classify_github(env)
        finally:
            os.chdir(cwd)

    def range(self, base, head):
        cwd = os.getcwd()
        os.chdir(self.dir)
        try:
            return cc.classify_range(base, head)
        finally:
            os.chdir(cwd)

    def test_a_documentation_merge_is_documentation_only(self):
        self.branch(lambda: (self.write("docs/b.md", "b\n"), self.write("tasks/ELZ-1.md", "t\n")))
        self.assertTrue(self.github())

    def test_one_code_path_in_the_merge_is_code(self):
        self.branch(lambda: (self.write("docs/b.md", "b\n"), self.write("scripts/tool.py", "print(2)\n")))
        self.assertFalse(self.github())

    def test_a_pull_request_that_edits_the_classifier_is_never_documentation_only(self):
        self.write("scripts/ci-change-class.py", "x = 1\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "classifier")
        self.branch(lambda: (self.write("scripts/ci-change-class.py", "x = 2\n"), self.write("docs/b.md", "b\n")))
        self.assertFalse(self.github())

    def test_the_file_that_the_export_copies_is_code(self):
        self.write("docs/consuming.md", "c\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "consuming")
        self.branch(lambda: self.write("docs/consuming.md", "changed\n"))
        self.assertFalse(self.github())

    def test_the_generated_ledger_is_code(self):
        self.write("LEDGER.md", "l\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "root files")
        self.branch(lambda: self.write("LEDGER.md", "changed\n"))
        self.assertFalse(self.github())

    def test_agents_and_claude_md_are_documentation_alone_and_code_next_to_code(self):
        for filename in ("AGENTS.md", "CLAUDE.md"):
            with self.subTest(filename=filename):
                self.setUp()
                self.write(filename, "a\n")
                self.git("add", "-A")
                self.git("commit", "-qm", filename)
                self.branch(lambda f=filename: self.write(f, "changed\n"))
                self.assertTrue(self.github())
                self.git("reset", "-q", "--hard", "HEAD~1")
                self.git("branch", "-qD", "pr")
                self.branch(lambda f=filename: (self.write(f, "changed\n"), self.write("scripts/x.py", "x\n")))
                self.assertFalse(self.github())

    def test_a_rename_counts_both_paths(self):
        for source, target in (("docs/a.md", "scripts/a.md"), ("scripts/tool.py", "docs/tool.py")):
            with self.subTest(source=source):
                self.setUp()
                self.branch(lambda: (Path(self.dir, target).parent.mkdir(parents=True, exist_ok=True),
                                     self.git("mv", source, target)))
                self.assertFalse(self.github())

    def test_a_rename_inside_the_documentation_is_documentation_only(self):
        self.branch(lambda: (Path(self.dir, "tasks").mkdir(exist_ok=True), self.git("mv", "docs/a.md", "tasks/a.md")))
        self.assertTrue(self.github())

    def test_a_symlink_in_docs_is_never_documentation(self):
        self.branch(lambda: os.symlink("../scripts/tool.py", Path(self.dir, "docs/link.md")))
        self.assertFalse(self.github())

    def test_replacing_a_documentation_file_by_a_symlink_is_never_documentation(self):
        def change():
            Path(self.dir, "docs/a.md").unlink()
            os.symlink("../scripts/tool.py", Path(self.dir, "docs/a.md"))
        self.branch(change)
        self.assertFalse(self.github())

    def test_a_submodule_entry_is_never_documentation(self):
        self.branch(lambda: (self.write("docs/b.md", "b\n"), self.gitlink("docs/sub")))
        # The merge really contains a gitlink: the test must not pass on an empty change.
        self.assertIn("160000", self.git("diff", "--raw", "HEAD^1...HEAD^2"))
        self.assertFalse(self.github())

    def test_a_merge_without_the_gitlink_would_have_been_documentation(self):
        # The control of the test above: the same merge without the gitlink is documentation only.
        self.branch(lambda: self.write("docs/b.md", "b\n"))
        self.assertTrue(self.github())

    def test_a_deleted_documentation_file_is_documentation_only(self):
        self.branch(lambda: self.git("rm", "-q", "docs/a.md"))
        self.assertTrue(self.github())

    def test_an_empty_change_is_not_documentation(self):
        self.branch(lambda: None)
        self.assertFalse(self.github())

    def test_other_events_are_never_documentation(self):
        self.branch(lambda: self.write("docs/b.md", "b\n"))
        for event in ("push", "workflow_dispatch", "pull_request_target", "schedule", "", None):
            with self.subTest(event=event):
                self.assertFalse(self.github(event))

    def test_a_head_that_is_not_a_merge_commit_is_not_documentation(self):
        self.write("docs/b.md", "b\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "docs only, no merge")
        self.assertFalse(self.github())

    def test_an_octopus_merge_is_not_documentation(self):
        for name in ("one", "two"):
            self.git("switch", "-qc", name, "main")
            self.write(f"docs/{name}.md", name)
            self.git("add", "-A")
            self.git("commit", "-qm", name)
        self.git("switch", "-q", "main")
        self.git("merge", "-q", "--no-ff", "one", "two", "-m", "octopus")
        self.assertFalse(self.github())

    def test_the_range_form_is_the_three_dot_diff(self):
        base = self.git("rev-parse", "HEAD")
        self.git("switch", "-qc", "task")
        self.write("docs/b.md", "b\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "docs")
        head = self.git("rev-parse", "HEAD")
        self.git("switch", "-q", "main")
        self.write("scripts/tool.py", "print(3)\n")   # a code change on main only: not part of the change of the head
        self.git("add", "-A")
        self.git("commit", "-qm", "code on main")
        self.assertTrue(self.range(self.git("rev-parse", "main"), head))
        self.assertTrue(self.range(base, head))

    def test_a_missing_revision_is_not_documentation(self):
        self.assertFalse(self.range("0" * 40, "1" * 40))

    def test_a_directory_that_is_not_a_repository_is_not_documentation(self):
        empty = tempfile.mkdtemp(prefix="elzoo-class-empty-")
        self.addCleanup(shutil.rmtree, empty, True)
        cwd = os.getcwd()
        os.chdir(empty)
        try:
            self.assertFalse(cc.classify_github({"GITHUB_EVENT_NAME": "pull_request"}))
        finally:
            os.chdir(cwd)


READY = {"id": "core/b", "summary": "B", "disposition": "own", "phase": "P0", "status": "ready",
         "manifest": "pieces/core/b/piece.json"}
DEFERRED = {"id": "state/m", "summary": "M", "disposition": "defer", "phase": "demand-led", "status": "deferred",
            "reason": "Later."}
LEDGER_HEAD = ("# Piece ledger\n\nGenerated by `mix elzoo.ledger`.\n\n"
               "| Piece | Status | Implementation | Direct providers | Grounding kinds | Operational applicability | "
               "Contract / remaining gap |\n| --- | --- | --- | --- | --- | --- | --- |\n")
READY_ROW = ("| [core/b](pieces/core/b/README.md) | ready (subset) | owned | cure 0.35.0 | test | telemetry: "
             "not_applicable; config: not_applicable; control: not_applicable | B. |")
DEFERRED_ROW = "| `state/m` | deferred | defer (planned) | — | none claimed | unassessed | Later. |"


def planned(entry_id, reason="New.", **changes):
    return {"id": entry_id, "summary": "S", "disposition": "own", "phase": "P4", "status": "planned", "reason": reason,
            **changes}


class PlannedPublication(unittest.TestCase):
    """ELZ-277: a strictly planned-only publication is documentation only; each near miss keeps its old class. The
    expected ledger rows are written by hand in the form of `Elzoo.Registry.ledger/1`."""

    git, write, branch, github, range = (GitRepository.git, GitRepository.write, GitRepository.branch, GitRepository.github,
                                         GitRepository.range)

    def setUp(self):
        GitRepository.setUp(self)
        self.catalogue([READY, DEFERRED])
        self.write("LEDGER.md", LEDGER_HEAD + READY_ROW + "\n" + DEFERRED_ROW + "\n")
        self.write("docs/plans/release-plan.json", "{}\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "index")

    def catalogue(self, entries, **top):
        self.write("registry/catalogue.json", json.dumps({"schema_version": 1, "entries": entries, **top}, indent=2) + "\n")

    def publish(self, entries, rows, *, extra=()):
        def change():
            self.catalogue(entries)
            self.write("LEDGER.md", LEDGER_HEAD + "\n".join(rows) + "\n")
            self.write("tasks/ELZ-9-x.md", "- Dependencies: ELZ-1\n")
            self.write("docs/plans/release-plan.json", '{"jobs": []}\n')
            for path, text in extra:
                self.write(path, text)
        self.branch(change)
        return self.github()

    def test_added_planned_rows_with_their_ledger_rows_are_documentation_only(self):
        # One row between the existing ones, one before and one after them; `|` in a reason is escaped as the
        # Registry's `cell/1` does, and the disposition is written as it is.
        entries = [READY, planned("domain/x", "Pure check | no I/O."), DEFERRED, planned("ai/first"),
                   planned("workflow/last", disposition="adapt")]
        rows = ["| `ai/first` | planned | own (planned) | — | none claimed | unassessed | New. |", READY_ROW,
                "| `domain/x` | planned | own (planned) | — | none claimed | unassessed | Pure check \\| no I/O. |",
                DEFERRED_ROW, "| `workflow/last` | planned | adapt (planned) | — | none claimed | unassessed | New. |"]
        self.assertTrue(self.publish(entries, rows))
        base, head = self.git("rev-parse", "HEAD^1"), self.git("rev-parse", "HEAD^2")
        self.assertTrue(self.range(base, head))

    def test_near_misses_keep_their_class(self):
        new_row = "| `domain/x` | planned | own (planned) | — | none claimed | unassessed | New. |"
        rows = [READY_ROW, new_row, DEFERRED_ROW]
        edited = dict(DEFERRED, disposition="own", phase="P4", status="planned", reason="Now planned.")
        cases = {
            "a ready row": ([READY, planned("domain/x", status="ready", manifest="pieces/domain/x/piece.json"),
                             DEFERRED], [READY_ROW, "| [domain/x](pieces/domain/x/README.md) | ready (subset) |",
                                         DEFERRED_ROW], ()),
            "a manifest on a planned row": ([READY, planned("domain/x", manifest="pieces/domain/x/piece.json"),
                                            DEFERRED], rows, ()),
            "a deferred row": ([READY, planned("domain/x", status="deferred"), DEFERRED],
                               [READY_ROW, new_row.replace("| planned |", "| deferred |"), DEFERRED_ROW], ()),
            "another extra field": ([READY, planned("domain/x", coverage="subset"), DEFERRED], rows, ()),
            "a missing field": ([READY, {k: v for k, v in planned("domain/x").items() if k != "phase"}, DEFERRED],
                                rows, ()),
            "an empty reason": ([READY, planned("domain/x", " "), DEFERRED],
                                [READY_ROW, new_row.replace("New.", " "), DEFERRED_ROW], ()),
            "an ID outside the Registry form": ([READY, planned("Domain/x"), DEFERRED],
                                                [new_row.replace("domain/x", "Domain/x"), READY_ROW, DEFERRED_ROW], ()),
            "a duplicate ID": ([READY, planned("state/m"), DEFERRED],
                               [READY_ROW, new_row.replace("domain/x", "state/m"), DEFERRED_ROW], ()),
            "an edited existing row": ([READY, edited],
                                       [READY_ROW, "| `state/m` | planned | own (planned) | — | none claimed | "
                                                   "unassessed | Now planned. |"], ()),
            "an edited row next to an added one": ([READY, planned("domain/x"), edited],
                                                   [READY_ROW, new_row, "| `state/m` | planned | own (planned) | — | "
                                                    "none claimed | unassessed | Now planned. |"], ()),
            "a removed row whose ledger row stays": ([READY, planned("domain/x")], rows, ()),
            "reordered rows": ([DEFERRED, planned("domain/x"), READY], rows, ()),
            "a Piece path": ([READY, planned("domain/x"), DEFERRED], rows, (("pieces/domain/x/README.md", "x\n"),)),
            "a code path": ([READY, planned("domain/x"), DEFERRED], rows, (("scripts/tool.py", "print(2)\n"),)),
            "a provider change": ([READY, planned("domain/x"), DEFERRED], rows, (("registry/providers.json", "{}\n"),)),
            "a stale ledger": ([READY, planned("domain/x"), DEFERRED], [READY_ROW, DEFERRED_ROW], ()),
            "a ledger row out of order": ([READY, planned("domain/x"), DEFERRED], [READY_ROW, DEFERRED_ROW, new_row], ()),
            "a hand-edited ledger row": ([READY, planned("domain/x"), DEFERRED],
                                         [READY_ROW, new_row.replace("unassessed", "assessed"), DEFERRED_ROW], ()),
            "an unescaped pipe": ([READY, planned("domain/x", "a | b"), DEFERRED],
                                  [READY_ROW, new_row.replace("New.", "a | b"), DEFERRED_ROW], ()),
            "a disallowed disposition": ([READY, planned("domain/x", disposition="invented"), DEFERRED],
                                         [READY_ROW, new_row.replace("own (planned)", "invented (planned)"),
                                          DEFERRED_ROW], ()),
            "a pipe in disposition": ([READY, planned("domain/x", disposition="own | bad"), DEFERRED],
                                      [READY_ROW, new_row.replace("own (planned)", "own \\| bad (planned)"),
                                       DEFERRED_ROW], ()),
            "an edited ready row in the ledger": ([READY, planned("domain/x"), DEFERRED],
                                                  [READY_ROW.replace("B.", "C."), new_row, DEFERRED_ROW], ()),
        }
        for label, (entries, ledger_rows, extra) in cases.items():
            with self.subTest(label=label):
                self.setUp()
                self.assertFalse(self.publish(entries, ledger_rows, extra=extra))

    def test_ledger_with_escapes_pipe_in_disposition(self):
        base = (LEDGER_HEAD + READY_ROW + "\n" + DEFERRED_ROW + "\n").encode("utf-8")
        rendered = cc.ledger_with(base, [planned("domain/x", disposition="own | split")]).decode("utf-8")
        self.assertIn("| `domain/x` | planned | own \\| split (planned) |", rendered)

    def test_the_catalogue_and_the_ledger_change_together_or_not_at_all(self):
        def catalogue_only():
            self.catalogue([READY, planned("domain/x"), DEFERRED])
        def ledger_only():
            self.write("LEDGER.md", LEDGER_HEAD + READY_ROW + "\n" + DEFERRED_ROW + "\n\n")
        for label, change in (("catalogue only", catalogue_only), ("ledger only", ledger_only)):
            with self.subTest(label=label):
                self.setUp()
                self.branch(change)
                self.assertFalse(self.github())

    def test_a_changed_top_level_field_or_an_odd_catalogue_is_refused(self):
        rows = [READY_ROW, "| `domain/x` | planned | own (planned) | — | none claimed | unassessed | New. |",
                DEFERRED_ROW]
        entries = [READY, planned("domain/x"), DEFERRED]
        body = json.dumps({"schema_version": 1, "entries": entries}, indent=2)
        cases = {
            "schema_version true": json.dumps({"schema_version": True, "entries": entries}),
            "schema_version 1.0": json.dumps({"schema_version": 1.0, "entries": entries}),
            "a new top-level field": json.dumps({"schema_version": 1, "entries": entries, "x": 1}),
            "a duplicate key": body.replace('"schema_version": 1,', '"schema_version": 1, "schema_version": 1,'),
            "a non-standard constant": body.replace('"schema_version": 1,', '"schema_version": 1, "x": NaN,'),
            "malformed JSON": body + ",",
            "not UTF-8": body.replace("New.", "New\udcff.").encode("utf-8", "surrogateescape"),
            "a control character": body.replace("New.", "New\\u0007."),
            "a lone surrogate": body.replace("New.", "New\\ud800."),
            # Review of #641: Python's parser raises RecursionError here; it must be "not documentation", not a crash.
            "deep nesting": body.replace('"schema_version": 1,', '"schema_version": 1, "x": ' + "[" * 100000 +
                                         "]" * 100000 + ","),
        }
        for label, text in cases.items():
            with self.subTest(label=label):
                self.setUp()
                def change():
                    path = Path(self.dir) / "registry/catalogue.json"
                    path.write_bytes(text if isinstance(text, bytes) else text.encode("utf-8"))
                    self.write("LEDGER.md", LEDGER_HEAD + "\n".join(rows) + "\n")
                self.branch(change)
                self.assertFalse(self.github())
        # Control: the same bytes written by this helper without the fault are accepted.
        self.setUp()
        self.branch(lambda: ((Path(self.dir) / "registry/catalogue.json").write_text(body),
                             self.write("LEDGER.md", LEDGER_HEAD + "\n".join(rows) + "\n")))
        self.assertTrue(self.github())

    def test_the_rows_of_the_real_ledger_are_the_rows_that_the_classifier_writes(self):
        # Review of #641: ties the row template to `Elzoo.Registry.ledger/1`. Each row of a catalogue entry without a
        # manifest is taken out of the real LEDGER.md and written back by `ledger_with`; a change of the Registry's
        # row form (regenerated LEDGER.md) without the same change here fails this test.
        ledger = (ROOT / "LEDGER.md").read_bytes()
        entries = [entry for entry in json.loads((ROOT / "registry/catalogue.json").read_text())["entries"]
                   if "manifest" not in entry]
        self.assertTrue(any(entry["status"] == "planned" for entry in entries))
        lines = ledger.decode("utf-8").split("\n")
        for entry in entries:
            with self.subTest(id=entry["id"]):
                without = [line for line in lines if not line.startswith(f"| `{entry['id']}` |")]
                self.assertEqual(len(lines) - 1, len(without))
                self.assertEqual(ledger, cc.ledger_with("\n".join(without).encode("utf-8"), [entry]))

    def test_a_mode_change_of_an_index_file_is_refused(self):
        self.branch(lambda: (self.catalogue([READY, planned("domain/x"), DEFERRED]),
                             self.write("LEDGER.md", LEDGER_HEAD + READY_ROW + "\n| `domain/x` | planned | own "
                                        "(planned) | — | none claimed | unassessed | New. |\n" + DEFERRED_ROW + "\n"),
                             os.chmod(Path(self.dir) / "LEDGER.md", 0o755)))
        self.assertFalse(self.github())

    def test_a_failed_blob_read_is_not_documentation(self):
        # FakeRun answers every command with the raw diff text (not bytes, and not the blobs): fail closed.
        output = raw(file_entry("registry/catalogue.json"), file_entry("LEDGER.md"), file_entry("docs/a.md"))
        self.assertFalse(cc.classify_range("main", "task/ELZ-277", FakeRun(output)))
        self.assertFalse(cc.docs_only_output(output, FakeRun(returncode=128)))
        self.assertFalse(cc.docs_only_output(output, FakeRun(error=OSError("no git"))))

    def test_stale_base_concurrent_planned_publication_duplicate_is_not_docs_only(self):
        # Base has [READY, DEFERRED]. PR 1 inserts planned("domain/x") near the start and merges to main.
        # PR 2 forks from the same base, inserts planned("domain/x") at the end (no merge conflict), and merges
        # with main into HEAD: the merged catalogue now holds duplicate "domain/x" entries. HEAD^1..HEAD sees
        # the duplicate and refuses docs_only (HEAD^1...HEAD^2 missed it).
        base = self.git("rev-parse", "HEAD")
        row = "| `domain/x` | planned | own (planned) | — | none claimed | unassessed | New. |"
        self.git("checkout", "-qb", "pr1", base)
        self.catalogue([planned("domain/x"), READY, DEFERRED])
        self.write("LEDGER.md", LEDGER_HEAD + READY_ROW + "\n" + row + "\n" + DEFERRED_ROW + "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "pr1")
        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-ff", "pr1", "-m", "merge pr1")

        self.git("checkout", "-qb", "pr2", base)
        self.catalogue([READY, DEFERRED, planned("domain/x")])
        self.write("LEDGER.md", LEDGER_HEAD + READY_ROW + "\n" + row + "\n" + DEFERRED_ROW + "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "pr2")

        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-ff", "pr2", "-m", "merge pr2")
        self.assertFalse(self.github())

    def test_criss_cross_merge_changing_shared_code_is_not_docs_only_or_piece_only(self):
        # B0 has lib/x.ex="v1", docs/a.md="d0". C1 edits docs/a.md="d1"; C2 edits lib/x.ex="v0".
        # main merges C1 into C2 (lib/x.ex="v0", docs/a.md="d1").
        # pr merges C2 into C1 keeping lib/x.ex="v1" (-s ours) then edits docs/a.md="d2" and a Piece README.
        # Merging pr into main changes lib/x.ex relative to HEAD^1; HEAD^1..HEAD refuses docs_only and piece_only.
        self.write("lib/x.ex", "v1\n")
        self.write("docs/a.md", "d0\n")
        self.write("pieces/core/port/README.md", "p0\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "b0")
        b0 = self.git("rev-parse", "HEAD")

        self.git("checkout", "-qb", "c1", b0)
        self.write("docs/a.md", "d1\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "c1")
        c1 = self.git("rev-parse", "HEAD")

        self.git("checkout", "-qb", "c2", b0)
        self.write("lib/x.ex", "v0\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "c2")
        c2 = self.git("rev-parse", "HEAD")

        self.git("checkout", "-q", "main")
        self.git("reset", "--hard", "-q", c2)
        self.git("merge", "-q", "--no-ff", c1, "-m", "main merges c1 into c2")

        self.git("checkout", "-qb", "pr", c1)
        self.git("merge", "-q", "--no-ff", "-s", "ours", c2, "-m", "pr merges c2 keeping v1")
        self.write("docs/a.md", "d2\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "pr docs")

        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-ff", "pr", "-m", "merge pr")
        self.assertEqual("v1\n", (Path(self.dir) / "lib/x.ex").read_text())
        self.assertFalse(self.github())
        cwd = os.getcwd()
        os.chdir(self.dir)
        try:
            self.assertEqual((False, []), cc.classify_piece_github({"GITHUB_EVENT_NAME": "pull_request"}))
        finally:
            os.chdir(cwd)


class CommandLine(unittest.TestCase):
    def test_github_writes_the_output_file_and_a_log_line(self):
        out, lines = Path(tempfile.mkdtemp(prefix="elzoo-class-out-")), []
        self.addCleanup(shutil.rmtree, out, True)
        target = out / "output"
        self.assertEqual(0, cc.main(["github"], env={"GITHUB_EVENT_NAME": "push", "GITHUB_OUTPUT": str(target)},
                                    out=lines.append))
        self.assertEqual("docs_only=false\n", target.read_text())
        self.assertEqual(["ELZOO CHANGE CLASS: docs_only=false"], lines)

    def test_github_without_an_output_file_still_succeeds(self):
        lines = []
        self.assertEqual(0, cc.main(["github"], env={"GITHUB_EVENT_NAME": "push"}, out=lines.append))
        self.assertEqual(["ELZOO CHANGE CLASS: docs_only=false"], lines)

    def test_range_prints_the_verdict(self):
        lines = []
        self.assertEqual(0, cc.main(["range", "0" * 40, "1" * 40], out=lines.append))
        self.assertEqual(["false"], lines)

    def test_other_arguments_print_the_usage_and_fail(self):
        for argv in ([], ["range"], ["range", "a"], ["github", "x"], ["other"], ["range", "a", "b", "c"]):
            with self.subTest(argv=argv), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(2, cc.main(argv, env={}))


# --- the allowlist guard: no test or code may read a documentation file unseen -------------------------------
# A documentation-only pull request is not tested by `mix test`, so code and tests must not read a file that the
# allowlist accepts. This scan lists every path literal of `docs/`, `tasks/` and the root documentation files in
# every source file of the repository that `mix check` (or the Gleam check) can run: Elixir, Cure, Gleam, Erlang,
# templates and shell, wherever they are (lib, test, config, pieces including examples and support files, spikes,
# mix.exs, helpers). A literal is allowed only when it appears in the reviewed list below, with the reason; the file
# that code does read (docs/consuming.md) is not in the allowlist, which a second test checks. The scan is a net, not
# a proof: a path built from parts that the patterns cannot see (a computed name, a wildcard that reaches the root)
# is not found.
SCANNED_SUFFIXES = {".ex", ".exs", ".gleam", ".sh", ".erl", ".hrl", ".cure", ".eex", ".heex", ".leex", ".mjs", ".js"}
SKIPPED_DIRS = {".git", "deps", "_build", "node_modules", "build", "dist", ".tools", ".elixir_ls", ".claims", ".github"}
ROOT_ONLY_SKIPPED = {"docs", "tasks"}   # the documentation itself; a nested lib/mix/tasks is source and is scanned
# Comments are scanned too: no language rule decides here what is a comment (in Elixir a line that starts with `%{` is
# a map and a heredoc line that starts with `#{` is code); the six comment lines that mention a path are reviewed.
LITERALS = [
    # docs/x, tasks/x, also after a slash or an interpolation: "../../docs/x", "#{root}/docs/x"
    re.compile(r"""(?<![A-Za-z0-9_.@-])((?:docs|tasks)/[^\s"'`)\]]*)"""),
    # the word as a path part: "docs", 'tasks', "../../docs", "/docs/", also on its own line of a Path.join list
    re.compile(r"""["'/]((?:docs|tasks))(?=["'/]|$)"""),
    re.compile(r"""~w[(\[{<|/][^)\]}>|/]*\b(docs|tasks)\b"""),   # ~w(docs x.md)
    re.compile(r"""(?<![A-Za-z0-9_.-])((?:GOAL|PLAN|AGENTS|CLAUDE)\.md)"""),
    re.compile(r"""(?<![A-Za-z0-9_.-])(README\.md)"""),      # also "#{dir}/README.md" and ~s(README.md)
    re.compile(r"""(?i)(\*\.\{?[a-z,]*md)"""),              # a markdown glob such as Path.wildcard("*.{md,json}")
    re.compile(r"""Path\.wildcard\(\s*["'](\*[^"']*)"""),    # a wildcard that starts at the working directory
    # a wildcard or a listing over the project root, the working directory or a root variable
    re.compile(r"""(Path\.wildcard\(\s*Path\.join\(\s*\[?\s*(?:@?root\b|File\.cwd!\(\)|["']\.["']|\.\s*,))"""),
    re.compile(r"""(File\.ls!?\()"""),
]
# The README of a piece, as an explicit path of exactly two directories: not the root README.md. Removed from a line
# before the patterns run ("pieces/../README.md" and other odd forms are not removed, so they are reported).
PIECE_README_PATH = re.compile(r"""pieces[/\\](?:[A-Za-z0-9_-]+[/\\]){2}README\.md""")
# Mask only whole Mix source tokens so a nested occurrence cannot hide a documentation path.
MIX_TASK_PATH = re.compile(
    r"""(?<![^\s"'`()\[\],])lib/mix/tasks/[A-Za-z0-9_.-]+\.exs?(?![^\s"'`()\[\],])"""
)
# (file, the stripped line) -> why it is not a read of a documentation file that the allowlist accepts. The key is the
# line itself, so a new read in a file that already has a reviewed line is still new and fails the test.
PIECE_README = "README.md of a piece directory (pieces/**), not the root README.md"
FIXTURE = "string in a selection or export fixture, not a read"
REVIEWED = {
    ("test/export_test.exs", 'guide = Path.join(root, "docs/consuming.md")'):
        "writes synthetic export input in the temporary source root; does not read the repository guide",
    ("test/source_only_provider_test.exs", 'guide = Path.join(root, "docs/consuming.md")'):
        "writes synthetic export input in the temporary source root; does not read the repository guide",
    ("test/source_only_provider_test.exs", 'Path.join([root, directory, "README.md"]),'):
        "writes a synthetic Piece README in the temporary source root, not the root README",
    ("test/source_only_provider_test.exs", 'assert File.ls!(ctx.destination) |> Enum.sort() == ["mix.exs", "source"]'):
        "lists the temporary consumer destination to check read-only planning, not the repository root",
    ("test/source_only_provider_test.exs", 'File.write!(Path.join([registry.root, directory, "README.md"]), "# Dependency fixture\\n")'):
        "writes a dependency Piece README in the temporary source root, not repository documentation",
    ("lib/elzoo/export.ex", '{".elzoo/docs/consuming.md", "docs/consuming.md"}'):
        "READ: the export copies it into every bundle; docs/consuming.md is not in the allowlist (READ_BY_CODE)",
    ("test/export_test.exs", 'for file <- ~w(LICENSE NOTICE docs/consuming.md) do'):
        "READ: copies the repository guide into a checkout copy for a provenance test; docs/consuming.md is not in "
        "the allowlist (READ_BY_CODE)",
    ("lib/elzoo/export.ex", '{".elzoo/#{piece["directory"]}/README.md", "#{piece["directory"]}/README.md"},'): PIECE_README,
    ("lib/elzoo/registry.ex", 'readme = source!(root, "#{directory}/README.md")'): PIECE_README,
    ("lib/elzoo/registry.ex", '"#{rule} in #{id} README.md line #{line}: #{inspect(binary_part(text, start, length))}; name the provider, its version lives in registry/providers.json"'):
        "text of the version-free guard's error message (a Piece README line), not a read",
    ("lib/elzoo/registry.ex", '"| [#{entry["id"]}](#{entry["directory"]}/README.md) | ready (subset) | #{entry["kind"]} | #{providers} | #{evidence} | #{operations} | #{cell(entry["contract"])} |"'): PIECE_README,
    ("lib/elzoo/registry.ex", "guarantees beyond the declared Contract. See docs/operational-contracts.md."): "text of a message, not a read",
    ("test/check_selection_test.exs", 'for relative <- ["piece.json", "README.md", "test/new_test.exs", "lib/deleted.ex"] do'):
        PIECE_README + " (selection fixture)",
    ("test/check_selection_test.exs", '"docs/unknown.md"'): FIXTURE,
    ("test/check_selection_test.exs", '["pieces/runtime/host//README.md"],'): "invalid piece path in a selection fixture",
    ("test/check_selection_test.exs", '["pieces\\\\runtime\\\\host\\\\README.md"],'): "invalid piece path in a selection fixture",
    ("lib/elzoo/check_selection.ex", "@prose_files ~w(README.md piece.json)"):
        PIECE_README + " (joined to pieces/<id>/ by the prose-only own-consumer check)",
    ("test/check_selection_test.exs", '@readme "README.md"'): PIECE_README + " (prose-only selection fixture)",
    ("test/registry_test.exs", '{&put_in(&1, ["operations", "config", "evidence"], ["README.md"]),'):
        PIECE_README + " (manifest fixture)",
    ("test/registry_test.exs", '{"README.md line 3", :readme}'):
        "label of a synthetic Piece README in the version-free guard test, not a read",
    ("lib/elzoo/registry.ex", '"https://www.erlang.org/docs/#{major}/"'):
        "derived external Erlang/OTP documentation root URL, not a repository path",
    ("lib/elzoo/registry.ex", 'do: "https://www.postgresql.org/docs/#{version}/"'):
        "derived external PostgreSQL documentation root URL, not a repository path",
    ("test/export_test.exs", '"https://www.postgresql.org/docs/#{ctx.registry.providers["postgresql"]["version"]}/"'):
        "expected derived external PostgreSQL documentation root URL in receipt test, not a repository path",
    ("test/export_test.exs", '"https://www.postgresql.org/docs/#{ctx.registry.providers["postgresql"]["version"]}/wal.html")'):
        "expected derived external PostgreSQL documentation page URL in receipt test, not a repository path",
    ("test/registry_test.exs", '"docs/29/apps/erts/erlang.html",'):
        "rejected doc-root prefix in upstream page validation test, not a repository path",
    ("test/registry_test.exs", '"https://cloud.google.com/storage/docs/interoperability and https://platform.claude.com/docs/en/api/overview",'):
        "external non-provider documentation URLs allowed by the guard test, not a repository path",
    ("test/registry_test.exs", '"https://www.erlang.org/docs/#{otp_major}/"'):
        "expected derived external Erlang/OTP documentation root URL, not a repository path",
    ("test/registry_test.exs", '"https://www.postgresql.org/docs/#{@providers["postgresql"]["version"]}/"'):
        "expected derived external PostgreSQL documentation root URL, not a repository path",
    ("test/registry_test.exs", '"https://www.postgresql.org/docs/#{@providers["postgresql"]["version"]}/explicit-locking.html#LOCKING-ROWS"'):
        "expected derived external PostgreSQL documentation page URL, not a repository path",
    ("test/registry_test.exs", '"see https://www.postgresql.org/docs/current/explicit-locking.html",'):
        "external PostgreSQL documentation URL planted as a guard test fixture, not a repository path",
    ("test/registry_test.exs", '"www.erlang.org/docs/"},'):
        "expected external Erlang/OTP documentation URL match in guard test, not a repository path",
    ("test/registry_test.exs", '"www.postgresql.org/docs/"},'):
        "expected external PostgreSQL documentation URL match in guard test, not a repository path",
    ("test/registry_test.exs", '{"provider documentation URL", "see https://www.erlang.org/docs/29/apps/erts/ here",'):
        "external Erlang/OTP documentation URL planted as a guard test fixture, not a repository path",
    ("test/registry_test.exs", '{"provider documentation URL", "see https://www.postgresql.org/docs/16/explicit-locking.html",'):
        "external PostgreSQL documentation URL planted as a guard test fixture, not a repository path",
    ("spikes/ash_foundation/test/elz010_job_provider_test.exs", "# docs/work/ELZ-010.md; not a shipped adapter."): "comment",
    ("spikes/ash_foundation/test/support/elz010_job_provider.ex",
     "# ELZ-010 job-provider comparison (exploration evidence for docs/work/ELZ-010.md)."): "comment",
    ("test/elz010_cure_probe_test.exs", "# Exploration evidence for docs/work/ELZ-010.md; not a ready Piece."): "comment",
    ("test/elz010_provider_probe_test.exs", "# aborted it ({:error, :rollback}, no job; recorded in docs/work/ELZ-010.md)."): "comment",
    ("test/elz010_provider_probe_test.exs", "# docs/work/ELZ-010.md, re-run by mix check. Not acceptance evidence for a Piece."): "comment",
    ("test/support/elz010_probe_test_helper.exs", "# Contract proposal in docs/work/ELZ-010.md). Not a Piece and not shipped."): "comment",
    ("lib/elzoo/check_selection.ex", 'path <- Path.wildcard(Path.join([root, directory, "**/*_test.exs"])),'):
        "only *_test.exs files under the fixed test and pieces directory choices",
    ("lib/elzoo/registry.ex", 'Path.wildcard(Path.join([root, directory, role, "**", "*"]), match_dot: true)'):
        "files of one piece directory (pieces/<family>/<name>/<role>), not the project root",
    ("test/support/cure_consumer_case_test_helper.exs", 'Path.wildcard(Path.join([@root, "_build", "test", "lib", "*", "ebin"]))'):
        "compiled beams below _build, not documentation",
    ("test/export_test.exs", 'assert File.ls!(ctx.destination) == ["mix.exs"]'): "lists the temporary export destination, not the root",
    ("lib/elzoo/check_selection.ex",
     "# docs/plans/release-plan.json, docs/plans/views.md and docs/plans/dependencies.mmd are read by no ExUnit test:"):
        "comment (the small gate names the plan files that no root test reads), not a read",
    ("test/elz099_streaming_provider_test.exs", 'for entry <- File.ls!(source), entry not in ["_build", "ebin", ".git"] do'):
        "lists the two installed provider source directories from Mix.Project.deps_paths(), not repository documentation",
    ("test/piece_planning_references_test.exs", '@forbidden ~r{(?<![A-Za-z0-9_.-])(?:docs/(?:work|plans)(?![A-Za-z0-9_.-])|(?:PLAN|GATES)\\.md(?![A-Za-z0-9_-])|gates/)}'):
        "the S5 guard's own pattern, which no Piece file may match; not a read",
    ("test/piece_planning_references_test.exs", 'cited = ~w[docs/work/X.md ../../docs/plans/x.json `docs/work` (PLAN.md) GATES.md ./gates/g]'):
        "sample citations the S5 guard pattern must match; not a read",
    ("test/piece_planning_references_test.exs", 'other = ~w[docs/workflow.md docs/architecture.md aggregates/ MY_PLAN.md PLAN.mdx delegates/x]'):
        "sample texts the S5 guard pattern must not match; not a read",
    ("lib/elzoo/sql_search_path_guard.ex", 'Path.wildcard(Path.join(root, "pieces/*/*/lib/**/*.ex"))'):
        "only pieces/*/*/lib/**/*.ex Elixir source files, not documentation",
    ("test/sql_search_path_completeness_test.exs", '(Path.wildcard(Path.join(root, "pieces/*/*/lib/**/*migration*.ex")) ++'):
        "only pieces/*/*/lib/**/*migration*.ex Elixir source files, not documentation",
    ("test/sql_search_path_completeness_test.exs", 'Path.wildcard(Path.join(root, "pieces/*/*/lib/**/*backfill*.ex")))'):
        "only pieces/*/*/lib/**/*backfill*.ex Elixir source files, not documentation",
}
# Reviewed lines that are real reads: the literal must not be in the allowlist.
READS = {
    ("lib/elzoo/export.ex", '{".elzoo/docs/consuming.md", "docs/consuming.md"}'): "docs/consuming.md",
    ("test/export_test.exs", 'for file <- ~w(LICENSE NOTICE docs/consuming.md) do'): "docs/consuming.md",
}


def source_files(root):
    found = []
    for directory, subdirectories, names in os.walk(root):
        skipped = SKIPPED_DIRS | (ROOT_ONLY_SKIPPED if Path(directory) == Path(root) else set())
        subdirectories[:] = sorted(d for d in subdirectories if d not in skipped)
        found.extend(Path(directory) / name for name in sorted(names) if Path(name).suffix in SCANNED_SUFFIXES)
    return found


def documentation_literals(root):
    """{(relative file, stripped line): [(literal, line number)]} for every line with a path literal of a
    documentation file, comment-only lines excepted."""
    hits = {}
    for path in source_files(root):
        relative = path.relative_to(root).as_posix()
        for number, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
            text = line.strip()
            # Match Mix token boundaries before removing any other path.
            line = MIX_TASK_PATH.sub("", line)
            line = PIECE_README_PATH.sub("", line)
            for pattern in LITERALS:
                for match in pattern.finditer(line):
                    hits.setdefault((relative, text), []).append((match.group(1).rstrip(".,;:"), number))
    return hits


class AllowlistGuard(unittest.TestCase):
    def test_no_source_reads_a_documentation_file_unreviewed(self):
        unreviewed = {key: lines for key, lines in documentation_literals(ROOT).items() if key not in REVIEWED}
        self.assertEqual({}, unreviewed, "A source mentions a documentation path. If it reads that file, take the "
                         "file out of the allowlist (READ_BY_CODE in scripts/ci-change-class.py); if it is only a "
                         "comment, message or fixture, add it to REVIEWED with the reason.")

    def test_the_reviewed_list_has_no_stale_entry(self):
        hits = documentation_literals(ROOT)
        self.assertEqual([], sorted(key for key in REVIEWED if key not in hits))

    def test_a_file_that_code_reads_is_not_in_the_allowlist(self):
        hits = documentation_literals(ROOT)
        self.assertEqual({"docs/consuming.md"}, set(READS.values()))
        for key, literal in READS.items():
            with self.subTest(literal=literal):
                self.assertIn(key, REVIEWED)
                self.assertIn(literal, [found for found, _number in hits[key]])
                self.assertFalse(cc.doc_path(literal))
                self.assertIn(literal, cc.READ_BY_CODE)
        self.assertEqual(sorted(key for key, why in REVIEWED.items() if why.startswith("READ:")), sorted(READS))

    def test_the_scan_sees_the_sources_of_everything_that_mix_check_runs(self):
        files = {path.relative_to(ROOT).as_posix() for path in source_files(ROOT)}
        for expected in ("lib/elzoo/export.ex", "lib/mix/tasks/check.ex", "test/registry_test.exs",
                         "test/support/cure_consumer_case_test_helper.exs", "mix.exs",
                         "pieces/assembly/durable-job/test/elzoo/durable_job_test.exs",
                         "pieces/assembly/durable-job/lib/elzoo/durable_job.ex",
                         "pieces/delivery/effect-intent/examples/effect_intent.exs",
                         "spikes/ash_foundation/test/elz010_job_provider_test.exs",
                         "scripts/check.sh"):
            with self.subTest(expected=expected):
                self.assertIn(expected, files)
        self.assertTrue([f for f in files if f.endswith(".cure")])
        self.assertTrue([f for f in files if f.endswith(".gleam")])
        self.assertGreater(len(files), 200)
        # The scan stays out of the documentation itself and the build output.
        self.assertFalse([f for f in files if f.startswith(("docs/", "tasks/", "deps/", "_build/"))])

    def test_a_scratch_source_that_reads_a_documentation_file_fails_the_scan(self):
        scratch = Path(tempfile.mkdtemp(prefix="elzoo-class-scratch-"))
        self.addCleanup(shutil.rmtree, scratch, True)
        reads = {
            "test/a_test.exs": 'File.read!("docs/plans/release-plan.json")\n',
            "pieces/a/b/test/b_test.exs": "File.read!('tasks/ELZ-071-docs-only-fast-path.md')\n",
            "lib/c.ex": 'File.read!(Path.join(["docs", "x.md"]))\n',
            "test/d_test.exs": 'File.read!("GOAL.md")\n',
            "config/e.exs": 'File.read!("PLAN.md")\n',
            "test/ac_test.exs": 'File.read!("AGENTS.md")\n',
            "lib/ad.ex": 'File.read!(Path.join(root, "AGENTS.md"))\n',
            "test/ae_test.exs": 'File.read!("CLAUDE.md")\n',
            "mix.exs": 'File.read!("README.md")\n',
            # the forms of this repository's own tests (relative to __DIR__) and interpolation
            "pieces/x/y/test/f_test.exs": 'File.read!(Path.expand("../../../../docs/x.json", __DIR__))\n',
            "test/g_test.exs": 'File.read!("#{root}/docs/x.md")\n',
            "test/h_test.exs": "File.read!(Path.join(~w(docs x.md)))\n",
            "test/i_test.exs": "File.read!(~s(README.md))\n",
            "test/j_test.exs": 'File.read!("#{root}/README.md")\n',
            "test/k_test.exs": 'Path.wildcard("*.md")\n',
            # sources outside lib and test that mix check runs or loads
            "spikes/ash_foundation/test/l_test.exs": 'File.read!("docs/x.md")\n',
            "pieces/a/b/examples/m.exs": 'File.read!("tasks/x.md")\n',
            "pieces/test_helper.exs": 'File.read!("GOAL.md")\n',
            "pieces/a/b/cure/n.cure": 'read_file("docs/x.md")\n',
            "spikes/gleam_ui/src/o.gleam": 'read("docs/x.md")\n',
            "scripts/p.sh": "cat docs/x.md\n",
            # the styles that the first version of the scan missed (second independent review)
            "pieces/x/y/test/r_test.exs": 'File.read!(Path.join(Path.expand("../../../../docs", __DIR__), "x.json"))\n',
            "test/s_test.exs": 'Path.join([root,\n "docs",\n "x.md"])\n',
            "test/t_test.exs": '@doc_dir "docs"\n',
            "test/u_test.exs": 'Path.wildcard("*.{md,json}")\n',
            "test/v_test.exs": 'Path.wildcard("**/*")\n',
            "test/aa_test.exs": 'Path.wildcard(dir <> "/*.md")\n',      # only the markdown glob sees these two
            "test/ab_test.exs": 'Path.wildcard(dir <> "/*.MD")\n',
            "test/w_test.exs": "Path.join(~w(tasks x.md))\n",
            "test/x_test.exs": 'File.read!("pieces/../README.md")\n',
            "test/y_test.exs": 'File.read!("pieces/a/b/c/README.md")\n',
            "spikes/gleam_ui/browser/z.mjs": "readFileSync('docs/x.md')\n",
            "lib/q.erl": '-include("docs/x.hrl").\n',
        }
        for relative, text in reads.items():
            path = scratch / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        found = {file for file, _line in documentation_literals(scratch)}
        self.assertEqual(set(reads), found)
        # ELZ-073 (review note): the literal itself is reported, not only the file.
        literals = {file: [lit for _key, found_literals in documentation_literals(scratch).items() if _key[0] == file
                           for lit, _number in found_literals]
                    for file in ("test/ac_test.exs", "lib/ad.ex", "test/ae_test.exs")}
        self.assertEqual({"test/ac_test.exs": ["AGENTS.md"], "lib/ad.ex": ["AGENTS.md"],
                          "test/ae_test.exs": ["CLAUDE.md"]}, literals)

    def test_a_new_read_in_a_file_with_a_reviewed_line_is_still_new(self):
        # The reviewed list is keyed by the line itself, so a root README read added next to a piece README line
        # (the five files of the first version) fails the scan.
        scratch = Path(tempfile.mkdtemp(prefix="elzoo-class-scratch-"))
        self.addCleanup(shutil.rmtree, scratch, True)
        reviewed_file, reviewed_line = next(key for key in REVIEWED if key[0] == "lib/elzoo/export.ex" and "README" in key[1])
        path = scratch / reviewed_file
        path.parent.mkdir(parents=True)
        path.write_text(reviewed_line + '\nFile.read!("README.md")\nFile.read!(Path.join(root, "GOAL.md"))\n')
        unreviewed = {key for key in documentation_literals(scratch) if key not in REVIEWED}
        self.assertEqual({(reviewed_file, 'File.read!("README.md")'), (reviewed_file, 'File.read!(Path.join(root, "GOAL.md"))')},
                         unreviewed)

    def test_explicit_piece_readme_paths_are_not_reported(self):
        scratch = Path(tempfile.mkdtemp(prefix="elzoo-class-scratch-"))
        self.addCleanup(shutil.rmtree, scratch, True)
        (scratch / "test").mkdir()
        (scratch / "test/a_test.exs").write_text('select(["pieces/core/port/README.md", "pieces/runtime/host/README.md"])\n')
        self.assertEqual({}, documentation_literals(scratch))

    def test_lines_that_start_like_a_comment_but_are_code_are_scanned(self):
        # In Elixir `%{` starts a map and `#{` inside a heredoc is interpolation; JS has `#field`; Erlang has `#record{}`.
        scratch = Path(tempfile.mkdtemp(prefix="elzoo-class-scratch-"))
        self.addCleanup(shutil.rmtree, scratch, True)
        forms = {
            "lib/a.ex": 'config =\n  %{readme: File.read!("README.md")}\n',
            "lib/b.ex": '  %Plan{file: File.read!(Path.join(root, "docs/x.md"))}\n',
            "lib/c.ex": 'text = """\n#{File.read!("docs/x.md")}\n"""\n',
            "lib/d.ex": 'x = """\n#{File.read!(Path.join(root, "GOAL.md"))}\n"""\n',
            "spikes/gleam_ui/browser/e.mjs": "class A {\n  #text = readFileSync('docs/x.md');\n}\n",
            "lib/f.erl": '#plan{file = file:read_file("docs/x.md")}.\n',
            "scripts/g.sh": "# cat docs/x.md\n",
            "lib/h.ex": '# File.read!("docs/x.md")\n',
            "lib/i.ex": '%% docs/x.md\n',
        }
        for relative, text in forms.items():
            path = scratch / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        self.assertEqual(set(forms), {file for file, _line in documentation_literals(scratch)})

    def test_roots_wildcards_and_listings_are_reported(self):
        scratch = Path(tempfile.mkdtemp(prefix="elzoo-class-scratch-"))
        self.addCleanup(shutil.rmtree, scratch, True)
        forms = {
            "test/a_test.exs": 'Path.wildcard(Path.join(root, "**/*"))\n',
            "test/b_test.exs": 'Path.wildcard(Path.join([@root, "**", "*"]))\n',
            "test/c_test.exs": 'Path.wildcard(Path.join(File.cwd!(), "*"))\n',
            "test/d_test.exs": 'File.ls!(root)\n',
            "test/e_test.exs": 'File.ls(".")\n',
            "test/f_test.exs": 'Path.wildcard("*.MD")\n',
            "test/g_test.exs": 'Path.wildcard(Path.join(".", "*"))\n',
        }
        for relative, text in forms.items():
            path = scratch / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        self.assertEqual(set(forms), {file for file, _line in documentation_literals(scratch)})

    def test_mix_task_sources_do_not_mask_task_documentation(self):
        with tempfile.TemporaryDirectory(prefix="elzoo-class-scratch-") as directory:
            scratch = Path(directory)
            relative = "lib/mix/tasks/sample.ex"
            source = scratch / relative
            source.parent.mkdir(parents=True)
            mix_sources = [
                'File.read!("lib/mix/tasks/check.ex")',
                "File.read!(~s(lib/mix/tasks/check-v2_0.parser.exs))",
            ]
            task_reads = {
                'File.read!("tasks/x.md")': "tasks/x.md",
                'File.read!("../../tasks/x.md")': "tasks/x.md",
                'File.read!("#{root}/tasks/x.md")': "tasks/x.md",
                'Path.join([root, "tasks"])': "tasks",
                'File.read!("tasks/archive/lib/mix/tasks/check.ex.md")':
                    "tasks/archive/lib/mix/tasks/check.ex.md",
                'File.read!("lib/mix/tasks/check.ex/child")': "tasks/check.ex/child",
                'File.read!("archive/lib/mix/tasks/check.ex")': "tasks/check.ex",
                'File.read!("lib/mix/tasks/check+local.ex")': "tasks/check+local.ex",
                'File.read!("pieces/a/b/README.mdlib/mix/tasks/check.ex")': "tasks/check.ex",
                'File.read!("lib/mix/tasks/check.expieces/a/b/README.md")': "tasks/check.ex",
            }
            mixed = 'sources = ["lib/mix/tasks/check.ex", "tasks/x.md"]'
            source.write_text("\n".join([*mix_sources, *task_reads, mixed]) + "\n")

            hits = documentation_literals(scratch)
            for line in mix_sources:
                with self.subTest(line=line):
                    self.assertNotIn((relative, line), hits)

            for number, (line, literal) in enumerate(task_reads.items(), len(mix_sources) + 1):
                with self.subTest(line=line):
                    self.assertIn((literal, number), hits.get((relative, line), []))

            mixed_number = len(mix_sources) + len(task_reads) + 1
            self.assertEqual([("tasks/x.md", mixed_number), ("tasks", mixed_number)], hits[(relative, mixed)])

    def test_a_clean_scratch_tree_and_look_alikes_are_not_reported(self):
        scratch = Path(tempfile.mkdtemp(prefix="elzoo-class-scratch-"))
        self.addCleanup(shutil.rmtree, scratch, True)
        (scratch / "lib").mkdir()
        (scratch / "lib/a.ex").write_text('x = "mydocs/a"\ny = "lib/foo"\nz = %{tasks: 1, docs: 2}\nw = "undocs"\n')
        (scratch / "docs").mkdir()
        (scratch / "docs/b.ex").write_text('File.read!("docs/x.md")\n')      # inside docs/: not scanned
        (scratch / "deps").mkdir()
        (scratch / "deps/c.ex").write_text('File.read!("docs/x.md")\n')      # build output and dependencies
        self.assertEqual({}, documentation_literals(scratch))



# --- small gate: the Piece-only class -------------------------------------------------------------------------------
class PieceOnly(unittest.TestCase):
    PIECE = ["pieces/core/port/lib/elzoo/port.ex", "pieces/core/port/test/elzoo/port_test.exs",
             "pieces/core/port/piece.json", "pieces/core/port/README.md", "pieces/core/port/cure/elzoo/port.cure",
             "pieces/integration/ai-text-anthropic/lib/x.ex", "pieces/state/new-piece/README.md",
             "pieces/core/port/examples/a.exs", "pieces/core/port/test/support/h.exs"]
    # Not in the class, and not documentation: each one alone, and next to a Piece path, means "not Piece-only".
    OUTSIDE = ["pieces/test_helper.exs", "pieces/README.md", "pieces/core/README.md", "pieces/core", "pieces",
               "pieces/", "pieces/core/port", "pieces/core/port/", "pieces/Core/port/lib/x.ex",
               "pieces/core/Port/lib/x.ex", "pieces/core/-port/lib/x.ex", "pieces/core/po_rt/lib/x.ex",
               "pieces/core/port/../../lib/x.ex", "pieces/core/port//x.ex", "pieces/./port/x.ex",
               "./pieces/core/port/x.ex", "/pieces/core/port/x.ex", "pieces\\core\\port\\x.ex",
               "pieces/core/port/x.ex\nlib/y.ex", " pieces/core/port/x.ex", "pieces/core/port/x.ex ",
               "lib/elzoo/export.ex", "lib/elzoo/check_selection.ex", "test/registry_test.exs", "config/config.exs",
               "mix.exs", "mix.lock", ".tool-versions", "scripts/ci-change-class.py",
               ".github/workflows/symbolic-check.yml", "registry/providers.json", "docs/consuming.md",
               "spikes/ash_foundation/mix.exs", "LICENSE", "registry/catalogue.json.bak", "", None, 5]

    def test_a_change_inside_piece_directories_is_piece_only_and_names_the_ids(self):
        verdict, ids = cc.piece_only([file_entry(path) for path in self.PIECE])
        self.assertTrue(verdict)
        self.assertEqual(["core/port", "integration/ai-text-anthropic", "state/new-piece"], ids)

    def test_index_generated_and_documentation_files_may_come_with_a_piece(self):
        for extra in sorted(cc.INDEX_FILES) + ["docs/a.md", "tasks/ELZ-200.md", "AGENTS.md", "CLAUDE.md", "README.md"]:
            with self.subTest(extra=extra):
                self.assertEqual((True, ["core/port"]),
                                 cc.piece_only([file_entry("pieces/core/port/lib/x.ex"), file_entry(extra)]))

    def test_the_index_files_are_exactly_these(self):
        self.assertEqual({"registry/catalogue.json", "docs/plans/release-plan.json", "LEDGER.md",
                          "docs/plans/views.md", "docs/plans/dependencies.mmd"}, cc.INDEX_FILES)

    def test_without_a_piece_path_it_is_not_piece_only(self):
        # Negative control: index and documentation files alone are not a Piece change (docs_only decides those).
        for entries in ([], [file_entry("LEDGER.md")], [file_entry("docs/a.md")],
                        [file_entry("registry/catalogue.json"), file_entry("docs/plans/release-plan.json")]):
            with self.subTest(entries=entries):
                self.assertEqual((False, []), cc.piece_only(entries))

    def test_one_path_outside_the_class_makes_the_whole_change_not_piece_only(self):
        for path in self.OUTSIDE:
            with self.subTest(path=path):
                self.assertEqual((False, []), cc.piece_only([file_entry("pieces/core/port/lib/x.ex"), file_entry(path)]))
                self.assertEqual((False, []), cc.piece_only([file_entry(path)]))

    def test_symlink_and_submodule_entries_are_never_piece_only(self):
        for old, new in (("120000", "120000"), ("000000", "120000"), ("100644", "120000"), ("120000", "100644"),
                         ("160000", "160000"), ("000000", "160000"), ("160000", "000000")):
            with self.subTest(old=old, new=new):
                self.assertEqual((False, []), cc.piece_only([(old, new, "M", "pieces/core/port/lib/link.ex")]))
                self.assertEqual((False, []), cc.piece_only([file_entry("pieces/core/port/lib/x.ex"),
                                                             (old, new, "A", "pieces/core/port/lib/link.ex")]))

    def test_added_deleted_and_mode_changed_piece_files_are_piece_only(self):
        for entry in (("000000", "100644", "A", "pieces/core/port/lib/new.ex"),
                      ("100644", "000000", "D", "pieces/core/port/lib/old.ex"),
                      ("100644", "100755", "M", "pieces/core/port/bin/x.sh")):
            with self.subTest(entry=entry):
                self.assertEqual((True, ["core/port"]), cc.piece_only([entry]))

    def test_a_raw_rename_or_copy_entry_is_refused_by_the_parser(self):
        for status in ("R100", "C100", "R", "C"):
            with self.subTest(status=status):
                output = f":100644 100644 {H} {H} {status}\x00pieces/core/port/a.ex\x00"
                with self.assertRaises(cc.Unclear):
                    cc.parse_raw(output)

    def test_piece_paths_is_the_same_rule_for_mix_check(self):
        self.assertEqual((True, ["core/port"], None), cc.piece_paths(["pieces/core/port/lib/x.ex", "LEDGER.md"]))
        self.assertEqual((False, [], None), cc.piece_paths(["docs/a.md"]))
        self.assertEqual((False, [], None), cc.piece_paths([]))
        self.assertEqual((False, [], None), cc.piece_paths("pieces/core/port/lib/x.ex"))
        for path in self.OUTSIDE:
            with self.subTest(path=path):
                self.assertEqual((False, [], path), cc.piece_paths(["pieces/core/port/lib/x.ex", path]))

    def test_a_path_with_a_control_character_is_never_piece_only(self):
        for char in ("\t", "\r", "\n", "\x00", "\x1b", "\x7f"):
            path = f"pieces/core/port/lib/x{char}ex"
            with self.subTest(char=repr(char)):
                self.assertIsNone(cc.piece_id(path))
                self.assertEqual((False, [], path), cc.piece_paths(["pieces/core/port/lib/x.ex", path]))

    def test_the_documentation_class_is_unchanged_by_the_piece_class(self):
        # docs_only keeps its answer for a Piece path (code) and for an index file (LEDGER.md is code).
        self.assertFalse(cc.docs_only([file_entry("pieces/core/port/README.md")]))
        self.assertFalse(cc.docs_only([file_entry("LEDGER.md")]))
        self.assertFalse(cc.docs_only([file_entry("registry/catalogue.json")]))


class PieceOnlyGitRepository(unittest.TestCase):
    # The repository helpers of GitRepository, without its tests.
    git, write, gitlink, branch = GitRepository.git, GitRepository.write, GitRepository.gitlink, GitRepository.branch

    def setUp(self):
        GitRepository.setUp(self)
        self.write("pieces/core/port/lib/port.ex", "port\n")
        self.write("pieces/test_helper.exs", "helper\n")
        self.write("LEDGER.md", "l\n")
        self.write("lib/x.ex", "x\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "pieces")

    def piece(self, event="pull_request"):
        cwd = os.getcwd()
        os.chdir(self.dir)
        try:
            return cc.classify_piece_github({"GITHUB_EVENT_NAME": event})
        finally:
            os.chdir(cwd)

    def test_a_piece_merge_is_piece_only(self):
        self.branch(lambda: (self.write("pieces/core/port/lib/port.ex", "changed\n"), self.write("LEDGER.md", "m\n"),
                             self.write("pieces/state/new-one/README.md", "n\n")))
        self.assertEqual((True, ["core/port", "state/new-one"]), self.piece())

    def test_one_shared_path_in_the_merge_is_not_piece_only(self):
        for path in ("lib/x.ex", "pieces/test_helper.exs", "scripts/tool.py"):
            with self.subTest(path=path):
                self.setUp()
                self.branch(lambda: (self.write("pieces/core/port/lib/port.ex", "changed\n"), self.write(path, "y\n")))
                self.assertEqual((False, []), self.piece())

    def test_a_rename_out_of_a_piece_directory_is_not_piece_only(self):
        self.branch(lambda: self.git("mv", "pieces/core/port/lib/port.ex", "lib/port.ex"))
        self.assertEqual((False, []), self.piece())

    def test_a_rename_into_a_piece_directory_is_not_piece_only(self):
        self.branch(lambda: self.git("mv", "lib/x.ex", "pieces/core/port/lib/x.ex"))
        self.assertEqual((False, []), self.piece())

    def test_a_symlink_in_a_piece_directory_is_never_piece_only(self):
        self.branch(lambda: os.symlink("../../../../lib/x.ex", Path(self.dir, "pieces/core/port/lib/link.ex")))
        self.assertEqual((False, []), self.piece())

    def test_a_submodule_in_a_piece_directory_is_never_piece_only(self):
        self.branch(lambda: (self.write("pieces/core/port/lib/port.ex", "changed\n"),
                             self.gitlink("pieces/core/port/vendor")))
        self.assertIn("160000", self.git("diff", "--raw", "HEAD^1...HEAD^2"))
        self.assertEqual((False, []), self.piece())

    def test_other_events_are_never_piece_only(self):
        self.branch(lambda: self.write("pieces/core/port/lib/port.ex", "changed\n"))
        self.assertEqual((True, ["core/port"]), self.piece())   # the control: the same merge on pull_request
        for event in ("push", "workflow_dispatch", "pull_request_target", "schedule", "", None):
            with self.subTest(event=event):
                self.assertEqual((False, []), self.piece(event))

    def test_a_head_that_is_not_a_merge_commit_is_not_piece_only(self):
        self.write("pieces/core/port/lib/port.ex", "changed\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "no merge")
        self.assertEqual((False, []), self.piece())

    def test_catalogue_edit_for_unchanged_piece_is_not_piece_only(self):
        base_entries = [
            {"id": "core/port", "status": "ready", "summary": "Port."},
            {"id": "state/other", "status": "planned", "summary": "Other."}
        ]
        self.write("registry/catalogue.json", json.dumps({"schema_version": 1, "entries": base_entries}) + "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "catalogue")

        # Promoting unrelated state/other while touching only core/port must fall back to full suite.
        promoted = [
            {"id": "core/port", "status": "ready", "summary": "Port."},
            {"id": "state/other", "status": "ready", "summary": "Other."}
        ]
        self.branch(lambda: (
            self.write("pieces/core/port/README.md", "edited\n"),
            self.write("registry/catalogue.json", json.dumps({"schema_version": 1, "entries": promoted}) + "\n"),
        ))
        self.assertEqual((False, []), self.piece())

        # Control: editing only core/port's own catalogue row stays piece_only for ["core/port"].
        self.setUp()
        self.write("registry/catalogue.json", json.dumps({"schema_version": 1, "entries": base_entries}) + "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "catalogue")
        own_edit = [
            {"id": "core/port", "status": "ready", "summary": "Port updated."},
            {"id": "state/other", "status": "planned", "summary": "Other."}
        ]
        self.branch(lambda: (
            self.write("pieces/core/port/README.md", "edited\n"),
            self.write("registry/catalogue.json", json.dumps({"schema_version": 1, "entries": own_edit}) + "\n"),
        ))
        self.assertEqual((True, ["core/port"]), self.piece())


class PieceCommandLine(unittest.TestCase):
    def test_github_piece_writes_its_own_output_and_a_log_line(self):
        out, lines = Path(tempfile.mkdtemp(prefix="elzoo-class-out-")), []
        self.addCleanup(shutil.rmtree, out, True)
        target = out / "output"
        self.assertEqual(0, cc.main(["github-piece"], env={"GITHUB_EVENT_NAME": "push", "GITHUB_OUTPUT": str(target)},
                                    out=lines.append))
        self.assertEqual("piece_only=false\n", target.read_text())
        self.assertEqual(["ELZOO CHANGE CLASS: piece_only=false pieces=none"], lines)

    def test_piece_paths_prints_json(self):
        lines = []
        self.assertEqual(0, cc.main(["piece-paths", "pieces/core/port/x.ex", "docs/a.md"], out=lines.append))
        self.assertEqual([{"piece_only": True, "pieces": ["core/port"], "refused": None}],
                         [json.loads(line) for line in lines])
        lines.clear()
        self.assertEqual(0, cc.main(["piece-paths", "pieces/core/port/x.ex", "mix.exs"], out=lines.append))
        self.assertEqual([{"piece_only": False, "pieces": [], "refused": "mix.exs"}],
                         [json.loads(line) for line in lines])

    def test_other_arguments_print_the_usage_and_fail(self):
        for argv in (["piece-paths"], ["github-piece", "x"]):
            with self.subTest(argv=argv), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(2, cc.main(argv, env={}))


class SpikeClass(unittest.TestCase):
    def test_spikes_with_docs_and_plan_files(self):
        for path, ash in (("spikes/ash_foundation/mix.lock", True),
                          ("spikes/gleam_ui/src/main.gleam", False)):
            self.assertEqual((True, ash), cc.spike_only([file_entry(path)]))
            self.assertEqual((True, ash), cc.spike_only([
                file_entry(path), file_entry("tasks/ELZ-158.md"),
                file_entry("docs/plans/release-plan.json"), file_entry("docs/plans/views.md"),
                file_entry("docs/plans/dependencies.mmd")]))

    def test_root_and_piece_paths_are_not_spike_only(self):
        spike = file_entry("spikes/ash_foundation/mix.lock")
        for path in ("lib/x.ex", "mix.lock", "pieces/core/port/lib/x.ex",
                     "docs/consuming.md", "registry/catalogue.json", "LEDGER.md",
                     "spikes/other/file", "spikes/ash_foundation", "spikes/ash_foundation/../x",
                     "spikes/ash_foundation//x"):
            with self.subTest(path=path):
                self.assertEqual((False, False), cc.spike_only([spike, file_entry(path)]))
        self.assertEqual((False, False), cc.spike_only([]))
        self.assertEqual((False, False), cc.spike_only([file_entry("docs/a.md")]))

    def test_rename_out_symlink_submodule_and_odd_modes(self):
        self.assertEqual((False, False), cc.spike_only([
            ("100644", "000000", "D", "spikes/ash_foundation/old.ex"),
            ("000000", "100644", "A", "lib/new.ex")]))
        for mode in ("120000", "160000", "040000"):
            for old, new in ((mode, "100644"), ("100644", mode)):
                self.assertEqual((False, False), cc.spike_only([
                    (old, new, "M", "spikes/ash_foundation/link")]))

    def test_only_pull_request_merge_checkouts_can_select_spikes(self):
        for event in ("push", "workflow_dispatch", ""):
            self.assertEqual((False, False), cc.classify_spike_github({"GITHUB_EVENT_NAME": event}))
        def run(argv, **kwargs):
            output = f"{H} {H} {H}" if argv[1] == "rev-list" else raw(file_entry("spikes/ash_foundation/mix.exs"))
            return subprocess.CompletedProcess(argv, 0, output)
        self.assertEqual((True, True), cc.classify_spike_github({"GITHUB_EVENT_NAME": "pull_request"}, run))
        self.assertEqual((False, False), cc.classify_spike_github(
            {"GITHUB_EVENT_NAME": "pull_request"}, FakeRun(stdout="not a merge")))


class AmendedTaskText(unittest.TestCase):
    """ELZ-544: a task pull request that amends its own task text (its task file and its plan row) is classified by its
    code, never as documentation only: full for code outside the Pieces, Piece-only for code of a Piece."""
    TEXT = [file_entry("tasks/ELZ-100-own-task.md"), file_entry("docs/plans/release-plan.json")]

    def test_root_code_with_its_own_task_file_and_the_plan_is_not_docs_only_and_keeps_the_full_check(self):
        entries = [file_entry("lib/elzoo/x.ex")] + self.TEXT
        self.assertFalse(cc.docs_only(entries))
        self.assertEqual((False, []), cc.piece_only(entries))

    def test_piece_code_with_its_own_task_file_and_the_plan_is_piece_only_and_keeps_the_small_gate(self):
        entries = [file_entry("pieces/family/name/lib/x.ex")] + self.TEXT
        self.assertFalse(cc.docs_only(entries))
        self.assertEqual((True, ["family/name"]), cc.piece_only(entries))

    def test_the_same_in_a_real_repository_through_the_range_command(self):
        with tempfile.TemporaryDirectory() as temp:
            def git(*args):
                return subprocess.run(["git", *args], cwd=temp, check=True, capture_output=True, text=True).stdout.strip()

            git("init", "-q", "-b", "main")
            for key, value in (("user.email", "t@example.invalid"), ("user.name", "t"), ("commit.gpgsign", "false")):
                git("config", key, value)
            for path in ("tasks/ELZ-100-own-task.md", "docs/plans/release-plan.json", "lib/elzoo/x.ex",
                         "pieces/family/name/lib/x.ex"):
                Path(temp, path).parent.mkdir(parents=True, exist_ok=True)
                Path(temp, path).write_text("old\n")
            git("add", "-A")
            git("commit", "-q", "-m", "base")
            base = git("rev-parse", "HEAD")
            for code, piece in (("lib/elzoo/x.ex", (False, [])), ("pieces/family/name/lib/x.ex", (True, ["family/name"]))):
                with self.subTest(code=code):
                    git("checkout", "-q", "-B", "task", base)
                    for path in ("tasks/ELZ-100-own-task.md", "docs/plans/release-plan.json", code):
                        Path(temp, path).write_text("new\n")
                    git("commit", "-q", "-am", "head")
                    head = git("rev-parse", "HEAD")
                    with contextlib.chdir(temp):
                        self.assertFalse(cc.classify_range(base, head))
                        self.assertEqual(piece, cc.classify_piece_range(base, head))


if __name__ == "__main__":
    unittest.main()
