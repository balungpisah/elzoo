#!/usr/bin/env python3
"""Verify CI workflows enforce public-repo runner and security invariants.

Checks the real safety properties without duplicating workflow YAML verbatim:
- Only the expected workflow files exist under .github/workflows/ (no symlinks).
- No pull_request_target or workflow_run triggers, and fork PRs are guarded.
- Read-only permissions only (no write or write-all).
- Every job runs directly on GitHub-hosted ubuntu-24.04 (no self-hosted, no job containers).
- Every action or reusable workflow (`uses:`) is pinned to a full 40-char commit SHA.
- Required status-check jobs exist (`check-plan`, `check-hosted`, `gleam-hosted`).
"""
import pathlib
import re
import sys

MAX_WORKFLOW_BYTES = 128 * 1024
EXPECTED_WORKFLOWS = {
    "symbolic-check.yml": {"check-plan", "check-hosted"},
    "symbolic-gleam.yml": {"gleam-hosted"},
}
HOSTED_RUNNER = "ubuntu-24.04"
BLOCK_SCALAR = re.compile(r":\s*[|>][+-]?[1-9]?\s*(?:#.*)?$")
SHA_PIN = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}$")
FORBIDDEN_TRIGGERS = ("pull_request_target", "workflow_run")
ANCHOR_OR_ALIAS = re.compile(r"(?:^|[\s\[{,:])[&*][A-Za-z0-9_-]+")


def strip_comment(text):
    in_single = in_double = False
    for index, char in enumerate(text):
        if char == "'" and not in_double:
            in_single = not in_single
        elif char == '"' and not in_single and (index == 0 or text[index - 1] != "\\"):
            in_double = not in_double
        elif char == "#" and not in_single and not in_double and (index == 0 or text[index - 1].isspace()):
            return text[:index].rstrip()
    return text.rstrip()


def fail(path, message):
    raise ValueError(f"{path}: {message}")


def parse_key(path, lineno, code):
    if ":" not in code:
        fail(path, f"line {lineno}: expected mapping key")
    key, _, rest = code.partition(":")
    key, rest = key.strip(), rest.strip()
    if not key or key[0] in ("'", '"') or key[-1] in ("'", '"'):
        fail(path, f"line {lineno}: unquoted mapping key required")
    return key, rest


def validate_workflow(path, required_jobs):
    if path.is_symlink() or not path.is_file():
        fail(path, "workflow must be a regular file, not a symlink")
    raw = path.read_bytes()
    if len(raw) > MAX_WORKFLOW_BYTES:
        fail(path, f"workflow exceeds {MAX_WORKFLOW_BYTES} bytes")
    if b"\x00" in raw or b"\r" in raw:
        fail(path, "workflow must use LF line endings without NUL bytes")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as error:
        fail(path, f"workflow is not valid UTF-8: {error}")

    section = None
    current_job = None
    in_job_permissions = False
    in_steps = False
    block_indent = None
    jobs = {}
    has_fork_head_check = False
    has_fork_repo_check = False

    for lineno, line in enumerate(text.split("\n"), 1):
        if block_indent is not None:
            if not line.strip():
                continue
            indent = len(line) - len(line.lstrip(" "))
            if indent > block_indent:
                stripped_block = line.strip()
                if not stripped_block.startswith("#"):
                    if "github.event.pull_request.head.repo.full_name" in stripped_block:
                        has_fork_head_check = True
                    if "github.repository" in stripped_block:
                        has_fork_repo_check = True
                continue
            block_indent = None

        if not line.strip():
            continue
        leading = line[: len(line) - len(line.lstrip())]
        if "\t" in leading:
            fail(path, f"line {lineno}: tabs are not allowed for YAML indentation")
        indent = len(leading)
        stripped = line[indent:]
        if stripped.startswith("#"):
            continue

        code = strip_comment(stripped)
        if not code:
            continue

        if "github.event.pull_request.head.repo.full_name" in code:
            has_fork_head_check = True
        if "github.repository" in code:
            has_fork_repo_check = True

        if indent == 0 and (code.startswith("%") or code in ("---", "...")):
            fail(path, f"line {lineno}: YAML directives and multi-document markers are not allowed")
        if re.match(r"^<<\s*:", code):
            fail(path, f"line {lineno}: YAML merge keys are not allowed")
        if not code.startswith(("run:", "- run:")) and ANCHOR_OR_ALIAS.search(code):
            fail(path, f"line {lineno}: YAML anchors and aliases are not allowed")

        starts_block = bool(BLOCK_SCALAR.search(code))

        if indent == 0:
            current_job = None
            in_job_permissions = False
            in_steps = False
            key, rest = parse_key(path, lineno, code)
            section = key
            if key == "jobs" and rest:
                fail(path, f"line {lineno}: jobs must be a block mapping")
            elif key == "on" and rest:
                for bad in FORBIDDEN_TRIGGERS:
                    if re.search(rf"\b{bad}\b", rest):
                        fail(path, f"line {lineno}: forbidden trigger {bad}")
            elif key == "permissions" and rest:
                if "write" in rest:
                    fail(path, f"line {lineno}: write permissions are not allowed")
        elif section == "on":
            for bad in FORBIDDEN_TRIGGERS:
                if re.search(rf"\b{bad}\b", code):
                    fail(path, f"line {lineno}: forbidden trigger {bad}")
        elif section == "permissions":
            _, value = parse_key(path, lineno, code)
            if value not in ("read", "none"):
                fail(path, f"line {lineno}: only read or none permissions are allowed")
        elif section == "jobs":
            if indent == 2:
                job_name, rest = parse_key(path, lineno, code)
                if rest:
                    fail(path, f"line {lineno}: job {job_name} must be a block mapping")
                if not re.fullmatch(r"[A-Za-z0-9_-]+", job_name):
                    fail(path, f"line {lineno}: invalid job name {job_name!r}")
                if job_name in jobs:
                    fail(path, f"line {lineno}: duplicate job {job_name!r}")
                current_job = job_name
                jobs[current_job] = {"runs_on": None, "runs_on_count": 0}
                in_job_permissions = False
                in_steps = False
            elif current_job is None or indent < 4:
                fail(path, f"line {lineno}: unexpected indentation under jobs")
            elif indent == 4:
                in_job_permissions = False
                in_steps = False
                key, rest = parse_key(path, lineno, code)
                if key == "runs-on":
                    jobs[current_job]["runs_on_count"] += 1
                    jobs[current_job]["runs_on"] = rest
                    if rest != HOSTED_RUNNER:
                        fail(path, f"line {lineno}: job {current_job}: every job must use runs-on: {HOSTED_RUNNER}")
                elif key == "container":
                    fail(path, f"line {lineno}: job {current_job}: job containers are not permitted")
                elif key == "uses":
                    ref = rest.strip("'\"")
                    if not SHA_PIN.fullmatch(ref):
                        fail(path, f"line {lineno}: job {current_job}: reusable workflow {ref!r} must be pinned to a 40-char commit SHA")
                elif key == "permissions":
                    if rest:
                        if "write" in rest:
                            fail(path, f"line {lineno}: job {current_job}: write permissions are not allowed")
                    else:
                        in_job_permissions = True
                elif key == "steps":
                    in_steps = True
            elif indent > 4:
                if in_job_permissions:
                    _, value = parse_key(path, lineno, code)
                    if value not in ("read", "none"):
                        fail(path, f"line {lineno}: job {current_job}: only read or none permissions are allowed")
                elif in_steps:
                    uses_match = re.match(r"^(?:-\s+)?uses\s*:\s*(.+)$", code)
                    if uses_match:
                        ref = uses_match.group(1).strip().strip("'\"")
                        if not SHA_PIN.fullmatch(ref):
                            fail(path, f"line {lineno}: job {current_job}: action {ref!r} must be pinned to a 40-char commit SHA")

        if starts_block:
            block_indent = indent

    if not jobs:
        fail(path, "workflow defines no jobs")
    missing = required_jobs - set(jobs)
    if missing:
        fail(path, f"missing required jobs: {', '.join(sorted(missing))}")
    for job_name, info in jobs.items():
        if info["runs_on_count"] != 1 or info["runs_on"] != HOSTED_RUNNER:
            fail(path, f"job {job_name}: every job must use runs-on: {HOSTED_RUNNER}")
    if not (has_fork_head_check and has_fork_repo_check):
        fail(path, "workflow must guard against fork pull requests")


def check_root(root):
    workflows_dir = pathlib.Path(root) / ".github" / "workflows"
    if workflows_dir.is_symlink() or not workflows_dir.is_dir():
        fail(workflows_dir, "missing .github/workflows directory")
    entries = {entry.name: entry for entry in workflows_dir.iterdir()}
    expected = set(EXPECTED_WORKFLOWS)
    if set(entries) != expected:
        missing = sorted(expected - set(entries))
        extra = sorted(set(entries) - expected)
        parts = []
        if missing:
            parts.append("missing: " + ", ".join(missing))
        if extra:
            parts.append("unexpected: " + ", ".join(extra))
        fail(workflows_dir, "workflow inventory mismatch (" + "; ".join(parts) + ")")
    for name, required_jobs in sorted(EXPECTED_WORKFLOWS.items()):
        validate_workflow(entries[name], required_jobs)


def main():
    try:
        check_root(pathlib.Path.cwd())
    except ValueError as error:
        print(f"CI runner guard failed: {error}", file=sys.stderr)
        return 1
    print("CI workflows verified: GitHub-hosted ubuntu-24.04 only, read-only permissions, SHA-pinned actions")
    return 0


if __name__ == "__main__":
    sys.exit(main())
