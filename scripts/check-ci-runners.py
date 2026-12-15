#!/usr/bin/env python3
"""Verify CI workflows enforce public-repo runner and security invariants.

Uses the offline SHA-256-verified ruamel.yaml pin (`scripts/ci-yaml-parser.py`)
to parse the real YAML 1.2 AST and check security properties without duplicating
workflow steps verbatim:
- `.github` and `.github/workflows` are real directories (not symlinks) with the
  exact expected workflow files (`symbolic-check.yml`, `symbolic-gleam.yml`).
- Strict YAML subset: single document, no directives, no anchors/aliases, no
  merge keys, no flow mappings, no quoted/non-string keys, no duplicate keys,
  lowercase keys in workflow/on/permissions/job/step mappings.
- Only explicit allowlisted triggers (`push`, `pull_request`, `workflow_dispatch`).
- Explicit read-only top-level `permissions:` (and read-only job permissions).
- Every job uses `runs-on: ubuntu-24.04`, no job `container:`, no reusable
  workflow `uses:`.
- Every step `uses:` action is pinned to a full 40-char commit SHA with a valid
  GitHub owner/repo path (no relative `.` or `..` segments).
- No `${{` expression interpolation inside step `run:` scripts (pass values via `env:`).
- Every job reachable on a fork `pull_request` (any entry job without `needs` or
  any job using `always()`/`failure()`/`cancelled()`/`success()`) enforces a
  fork-PR guard either in its job `if:` (exact safe disjunction) or in an
  unconditional first-step refusal before any `uses:` or other `run:` step.
- Every job `services:` entry pins its image to a `@sha256:` digest, uses only
  permitted service keys (`image`, `env`, `ports`, `options`), validates `ports`
  as numeric port mappings (`[host:]container[/tcp|udp]` in `1..65535`), forbids
  `${{ ... }}` expressions, single quotes, backslashes, and control/non-ASCII
  characters in `options`, and permits only Docker `--health-*` options.
"""
import os
import sys

sys.dont_write_bytecode = True

# Re-enter isolated without site-packages so only stdlib + verified pin load.
if not (sys.flags.isolated and sys.flags.no_site and sys.flags.dont_write_bytecode):
    os.execv(sys.executable, [sys.executable, "-I", "-S", "-B",
                              os.path.abspath(__file__), *sys.argv[1:]])

import importlib.util
import pathlib
import re

MAX_WORKFLOW_BYTES = 128 * 1024
MAX_DEPTH = 32
MAX_NODES = 10000
EXPECTED_WORKFLOWS = {
    "symbolic-check.yml": {"check-plan", "check-hosted"},
    "symbolic-gleam.yml": {"gleam-hosted"},
}
HOSTED_RUNNER = "ubuntu-24.04"
ALLOWED_TRIGGERS = frozenset({"push", "pull_request", "workflow_dispatch"})
ALLOWED_PERMISSION_VALUES = {"read", "none"}
SHA_PIN = re.compile(
    r"^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?"
    r"/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*@[0-9a-f]{40}$"
)
SERVICE_IMAGE_DIGEST = re.compile(
    r"^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*(?::[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$"
)
ALLOWED_SERVICE_KEYS = {"image", "env", "ports", "options"}
ALLOWED_SERVICE_OPTION_FLAGS = {
    "--health-cmd",
    "--health-interval",
    "--health-timeout",
    "--health-retries",
    "--health-start-period",
    "--health-start-interval",
}
SERVICE_OPTION_UNQUOTED = re.compile(r"^[A-Za-z0-9/][A-Za-z0-9._:/-]*$")
SERVICE_PORT_MAPPING = re.compile(r"^(?:([0-9]{1,5}):)?([0-9]{1,5})(?:/(?:tcp|udp))?$")
SAFE_NON_PR_CLAUSE = r"github\.event_name\s*==\s*'(?:push|workflow_dispatch)'"
SAFE_PR_CLAUSE = (
    r"\(\s*github\.event_name\s*==\s*'pull_request'\s*&&\s*"
    r"github\.event\.pull_request\.head\.repo\.full_name\s*==\s*github\.repository\s*\)"
)
FORK_JOB_IF = re.compile(
    rf"^\$\{{\{{\s*(?:{SAFE_NON_PR_CLAUSE}\s*\|\|\s*)*{SAFE_PR_CLAUSE}"
    rf"(?:\s*\|\|\s*{SAFE_NON_PR_CLAUSE})*\s*\}}\}}$"
)
UNCONDITIONAL_STATUS_FN = re.compile(r"\b(?:always|failure|cancelled|success)\s*\(", re.IGNORECASE)
EXPR_EVENT = re.compile(r"^\$\{\{\s*github\.event_name\s*\}\}$")
EXPR_HEAD_REPO = re.compile(r"^\$\{\{\s*github\.event\.pull_request\.head\.repo\.full_name\s*\}\}$")
EXPR_REPO = re.compile(r"^\$\{\{\s*github\.repository\s*\}\}$")


def load_yaml_parser():
    path = pathlib.Path(__file__).resolve().with_name("ci-yaml-parser.py")
    spec = importlib.util.spec_from_file_location("ci_yaml_parser", path)
    helper = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(helper)
    parser = helper.load_pinned_yaml()

    from ruamel.yaml.composer import Composer
    from ruamel.yaml.events import AliasEvent, MappingStartEvent, ScalarEvent, SequenceStartEvent
    from ruamel.yaml.nodes import MappingNode, ScalarNode, SequenceNode

    class WorkflowComposer(Composer):
        def compose_document(self):
            self.nodes = 0
            event = self.parser.peek_event()
            if event.explicit or event.version or event.tags:
                raise ValueError("one YAML document without directives is required")
            self.root = super().compose_document()
            return self.root

        def compose_node(self, parent, index):
            self.nodes += 1
            if self.nodes > MAX_NODES:
                raise ValueError("workflow YAML node limit exceeded")
            event = self.parser.peek_event()
            if isinstance(event, AliasEvent) or event.anchor is not None or event.tag is not None:
                raise ValueError("anchors, aliases and tags are not permitted in workflows")
            if isinstance(event, MappingStartEvent) and event.flow_style:
                raise ValueError("flow mappings are not permitted in workflows")
            if isinstance(event, SequenceStartEvent) and event.flow_style:
                if isinstance(parent, SequenceNode) and parent.flow_style:
                    raise ValueError("nested flow sequences are not permitted in workflows")
            is_key = isinstance(parent, MappingNode) and index is None
            if is_key:
                if not isinstance(event, ScalarEvent):
                    raise ValueError("workflow mapping keys must be strings")
                if event.style is not None:
                    raise ValueError("quoted YAML mapping keys are not permitted in workflows")
                if event.value == "<<":
                    raise ValueError("YAML merge keys are not permitted in workflows")
            node = super().compose_node(parent, index)
            if isinstance(node, ScalarNode):
                if is_key and node.tag != "tag:yaml.org,2002:str":
                    raise ValueError("workflow mapping keys must be strings")
                if node.tag not in {"tag:yaml.org,2002:" + k for k in ("str", "int", "bool", "null")}:
                    raise ValueError("unsupported YAML scalar type")
            return node

    parser.Composer = WorkflowComposer
    parser.max_depth = MAX_DEPTH
    parser.allow_duplicate_keys = False
    return parser


def fail(path, message):
    raise ValueError(f"{path}: {message}")


def require_lowercase_keys(path, mapping, context):
    for key in mapping:
        if not isinstance(key, str) or key != key.lower():
            fail(path, f"{context}: mapping key {key!r} must be lowercase")


def validate_permissions(path, perms, context):
    if not isinstance(perms, dict) or not perms:
        fail(path, f"{context}: explicit read-only permissions mapping is required")
    require_lowercase_keys(path, perms, context)
    for scope, level in perms.items():
        if not isinstance(level, str) or level not in ALLOWED_PERMISSION_VALUES:
            fail(path, f"{context}: permission {scope!r}={level!r} must be read or none")


def trigger_names(path, on_value):
    if isinstance(on_value, str):
        names = [on_value]
    elif isinstance(on_value, list) and all(isinstance(item, str) for item in on_value):
        names = on_value
    elif isinstance(on_value, dict) and all(isinstance(k, str) for k in on_value):
        require_lowercase_keys(path, on_value, "on triggers")
        names = list(on_value.keys())
    else:
        fail(path, "invalid `on` trigger declaration")
    for name in names:
        if name != name.lower():
            fail(path, f"on trigger {name!r} must be lowercase")
    return set(names)


def valid_sha_pin(ref):
    if not isinstance(ref, str) or not SHA_PIN.fullmatch(ref):
        return False
    repo_part = ref.split("@", 1)[0]
    return all(seg not in (".", "..") for seg in repo_part.split("/"))


def has_fork_if_gate(job):
    cond = job.get("if")
    if not isinstance(cond, str) or UNCONDITIONAL_STATUS_FN.search(cond):
        return False
    return bool(FORK_JOB_IF.fullmatch(cond.strip()))


def validate_defaults(path, defaults, context):
    if not isinstance(defaults, dict):
        fail(path, f"{context}: defaults must be a mapping")
    require_lowercase_keys(path, defaults, context)
    if "run" in defaults:
        run_defaults = defaults["run"]
        if not isinstance(run_defaults, dict):
            fail(path, f"{context}.run: must be a mapping")
        require_lowercase_keys(path, run_defaults, f"{context}.run")
        if "shell" in run_defaults:
            fail(path, f"{context}.run: custom default shell is not permitted")


SHELL_IDENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
NONZERO_EXIT = r"(?:[1-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5])"
# Strict allowlist of job-level env keys permitted on jobs whose fork-PR gate
# relies on a first-step shell refusal (rather than a job-level `if:` gate).
FIRST_STEP_JOB_ENV_ALLOWLIST = frozenset({"ImageOS", "ERL_FLAGS"})


def is_fork_refusal_step(step):
    if "if" in step or "continue-on-error" in step or "shell" in step:
        return False
    run = step.get("run")
    env = step.get("env")
    if not isinstance(run, str) or not isinstance(env, dict):
        return False
    event_var = head_var = repo_var = None
    for k, v in env.items():
        if not isinstance(k, str) or not isinstance(v, str) or not SHELL_IDENT.fullmatch(k):
            return False
        stripped = v.strip()
        if EXPR_EVENT.fullmatch(stripped):
            if event_var is not None:
                return False
            event_var = k
        elif EXPR_HEAD_REPO.fullmatch(stripped):
            if head_var is not None:
                return False
            head_var = k
        elif EXPR_REPO.fullmatch(stripped):
            if repo_var is not None:
                return False
            repo_var = k
        else:
            return False
    if not (event_var and head_var and repo_var) or set(env.keys()) != {event_var, head_var, repo_var}:
        return False

    if any(ch in run for ch in ("\r", "\x0b", "\x0c", "\x1c", "\x1d", "\x1e", "\x85", "\u2028", "\u2029")):
        return False
    active = "\n".join(
        stripped
        for line in run.split("\n")
        if (stripped := line.strip(" \t")) and not stripped.startswith("#")
    )
    pattern = re.compile(
        rf'if[ \t]+\[[ \t]+"\${re.escape(event_var)}"[ \t]+=[ \t]+pull_request[ \t]+\][ \t]+&&[ \t]+'
        rf'\[[ \t]+"\${re.escape(head_var)}"[ \t]+!=[ \t]+"\${re.escape(repo_var)}"[ \t]+\];[ \t]*then\n'
        rf'(?:echo[ \t]+(?:"[^"$`\\\n\r]*"|\'[^\'\n\r]*\')\n)*'
        rf'exit[ \t]+{NONZERO_EXIT}\n'
        rf'fi'
    )
    return bool(pattern.fullmatch(active))


def has_first_step_fork_refusal(steps):
    return bool(steps) and is_fork_refusal_step(steps[0])


def valid_port_number(raw):
    return raw.isdigit() and str(int(raw)) == raw and 1 <= int(raw) <= 65535


def validate_service_ports(path, ports, job_name, svc_name):
    if not isinstance(ports, list):
        fail(path, f"job {job_name} service {svc_name}: ports must be a list")
    for entry in ports:
        if isinstance(entry, int) and not isinstance(entry, bool):
            if not (1 <= entry <= 65535):
                fail(path, f"job {job_name} service {svc_name}: invalid port number {entry!r}")
        elif isinstance(entry, str):
            match = SERVICE_PORT_MAPPING.fullmatch(entry)
            if not match:
                fail(path, f"job {job_name} service {svc_name}: invalid port mapping {entry!r}")
            host_port, container_port = match.groups()
            if (host_port is not None and not valid_port_number(host_port)) or not valid_port_number(container_port):
                fail(path, f"job {job_name} service {svc_name}: invalid port mapping {entry!r}")
        else:
            fail(path, f"job {job_name} service {svc_name}: invalid port mapping {entry!r}")


def parse_service_option_value(path, options, start, job_name, svc_name):
    length = len(options)
    if start >= length:
        fail(path, f"job {job_name} service {svc_name}: missing value in container options")
    if options[start] == '"':
        end = options.find('"', start + 1)
        if end == -1:
            fail(path, f"job {job_name} service {svc_name}: unterminated double quote in container options")
        value = options[start + 1 : end]
        if not value:
            fail(path, f"job {job_name} service {svc_name}: empty quoted container option value")
        after = end + 1
        if after < length and options[after] != " ":
            fail(path, f"job {job_name} service {svc_name}: trailing characters after closing quote in container options")
        return value, after
    end = start
    while end < length and options[end] != " ":
        end += 1
    value = options[start:end]
    if not SERVICE_OPTION_UNQUOTED.fullmatch(value):
        fail(path, f"job {job_name} service {svc_name}: unsafe container option value {value!r}")
    return value, end


def validate_service_options(path, options, job_name, svc_name):
    if not isinstance(options, str):
        fail(path, f"job {job_name} service {svc_name}: options must be a string")
    if "${{" in options:
        fail(
            path,
            f"job {job_name} service {svc_name}: forbidden container option expression in options",
        )
    if any(ord(ch) < 0x20 or ord(ch) >= 0x7F or ch in ("'", "\\") for ch in options):
        fail(path, f"job {job_name} service {svc_name}: forbidden character in container options")
    idx = 0
    length = len(options)
    while idx < length:
        while idx < length and options[idx] == " ":
            idx += 1
        if idx >= length:
            break
        end = idx
        while end < length and options[end] not in (" ", "="):
            end += 1
        flag = options[idx:end]
        if flag not in ALLOWED_SERVICE_OPTION_FLAGS:
            fail(
                path,
                f"job {job_name} service {svc_name}: forbidden container option {flag!r}",
            )
        if end < length and options[end] == "=":
            _, idx = parse_service_option_value(path, options, end + 1, job_name, svc_name)
        else:
            idx = end
            while idx < length and options[idx] == " ":
                idx += 1
            if idx >= length:
                fail(
                    path,
                    f"job {job_name} service {svc_name}: container option {flag!r} requires a value",
                )
            _, idx = parse_service_option_value(path, options, idx, job_name, svc_name)


def validate_services(path, services, job_name):
    if not isinstance(services, dict):
        fail(path, f"job {job_name}: services must be a mapping")
    require_lowercase_keys(path, services, f"job {job_name} services")
    for svc_name, svc in services.items():
        if not isinstance(svc, dict):
            fail(path, f"job {job_name} service {svc_name}: service definition must be a mapping")
        require_lowercase_keys(path, svc, f"job {job_name} service {svc_name}")
        extra_keys = sorted(set(svc.keys()) - ALLOWED_SERVICE_KEYS)
        if extra_keys:
            fail(
                path,
                f"job {job_name} service {svc_name}: forbidden service key(s): {', '.join(extra_keys)}",
            )
        image = svc.get("image")
        if not isinstance(image, str) or not SERVICE_IMAGE_DIGEST.fullmatch(image):
            fail(
                path,
                f"job {job_name} service {svc_name}: image {image!r} must be pinned to a @sha256 digest",
            )
        if "ports" in svc:
            validate_service_ports(path, svc["ports"], job_name, svc_name)
        if "options" in svc:
            validate_service_options(path, svc["options"], job_name, svc_name)


def validate_workflow(parser, path, required_jobs):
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

    try:
        doc = parser.load(text)
    except Exception as error:
        fail(path, f"YAML parse refused: {error}")

    if not isinstance(doc, dict):
        fail(path, "workflow root must be a YAML mapping")
    require_lowercase_keys(path, doc, "workflow root")

    if "on" not in doc:
        fail(path, "workflow must declare `on` triggers")
    triggers = trigger_names(path, doc["on"])
    if not triggers:
        fail(path, "workflow `on` triggers must not be empty")
    disallowed = triggers - ALLOWED_TRIGGERS
    if disallowed:
        fail(path, f"disallowed triggers: {', '.join(sorted(disallowed))}")

    if "permissions" not in doc:
        fail(path, "top-level explicit read-only `permissions` is required")
    validate_permissions(path, doc["permissions"], "top-level permissions")
    if "defaults" in doc:
        validate_defaults(path, doc["defaults"], "top-level defaults")

    jobs = doc.get("jobs")
    if not isinstance(jobs, dict) or not jobs:
        fail(path, "workflow must declare a non-empty `jobs` mapping")

    missing = required_jobs - set(jobs)
    if missing:
        fail(path, f"missing required jobs: {', '.join(sorted(missing))}")

    for job_name, job in jobs.items():
        if not isinstance(job, dict):
            fail(path, f"job {job_name}: job definition must be a mapping")
        require_lowercase_keys(path, job, f"job {job_name}")
        if "uses" in job:
            fail(path, f"job {job_name}: reusable workflow jobs are not permitted")
        if "container" in job:
            fail(path, f"job {job_name}: job containers are not permitted")
        if job.get("runs-on") != HOSTED_RUNNER:
            fail(path, f"job {job_name}: every job must use runs-on: {HOSTED_RUNNER}")
        if "permissions" in job:
            validate_permissions(path, job["permissions"], f"job {job_name} permissions")
        if "defaults" in job:
            validate_defaults(path, job["defaults"], f"job {job_name} defaults")
        if "services" in job:
            validate_services(path, job["services"], job_name)

        steps = job.get("steps")
        if not isinstance(steps, list) or not steps:
            fail(path, f"job {job_name}: steps must be a non-empty list")
        for idx, step in enumerate(steps, 1):
            if not isinstance(step, dict):
                fail(path, f"job {job_name} step {idx}: step must be a mapping")
            require_lowercase_keys(path, step, f"job {job_name} step {idx}")
            if "uses" in step:
                ref = step["uses"]
                if not valid_sha_pin(ref):
                    fail(path, f"job {job_name} step {idx}: action {ref!r} must be pinned to a 40-char commit SHA")
            if "run" in step:
                run_cmd = step["run"]
                if not isinstance(run_cmd, str):
                    fail(path, f"job {job_name} step {idx}: run must be a string")
                if "${{" in run_cmd:
                    fail(
                        path,
                        f"job {job_name} step {idx}: expression interpolation in run: is not permitted; pass values via env:",
                    )

        if "pull_request" in triggers:
            cond = job.get("if")
            needs = job.get("needs")
            is_entry = not needs
            runs_unconditionally = isinstance(cond, str) and bool(UNCONDITIONAL_STATUS_FN.search(cond))
            if is_entry or runs_unconditionally:
                if has_fork_if_gate(job):
                    pass
                elif has_first_step_fork_refusal(steps):
                    validate_first_step_fork_job(path, doc, job_name, job, steps)
                else:
                    fail(
                        path,
                        f"job {job_name}: reachable on fork pull_request without a safe job-level fork gate "
                        "or an unconditional first-step fork refusal step",
                    )


def validate_first_step_fork_job(path, doc, job_name, job, steps):
    if "services" in job:
        fail(path, f"job {job_name}: services are not permitted on a first-step fork-refusal job")
    if "continue-on-error" in job:
        fail(path, f"job {job_name}: job-level continue-on-error is not permitted on a first-step fork-refusal job")
    if "env" in doc:
        fail(path, f"job {job_name}: workflow-level env is not permitted with a first-step fork-refusal job")
    if "env" in job:
        job_env = job["env"]
        if not isinstance(job_env, dict):
            fail(path, f"job {job_name}: job env must be a mapping")
        for k, v in job_env.items():
            if not isinstance(k, str) or k not in FIRST_STEP_JOB_ENV_ALLOWLIST or not isinstance(v, str):
                fail(
                    path,
                    f"job {job_name}: env key {k!r} is not in the first-step fork-refusal allowlist",
                )
    for idx, step in enumerate(steps[1:], 2):
        step_if = step.get("if")
        if isinstance(step_if, str) and UNCONDITIONAL_STATUS_FN.search(step_if):
            fail(
                path,
                f"job {job_name} step {idx}: status function in step if: is not permitted after a first-step fork refusal",
            )


def check_root(root):
    root_path = pathlib.Path(root)
    github_dir = root_path / ".github"
    if github_dir.is_symlink() or not github_dir.is_dir():
        fail(github_dir, "missing .github directory or symlinked .github")
    workflows_dir = github_dir / "workflows"
    if workflows_dir.is_symlink() or not workflows_dir.is_dir():
        fail(workflows_dir, "missing .github/workflows directory or symlinked workflows")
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

    parser = load_yaml_parser()
    for name, required_jobs in sorted(EXPECTED_WORKFLOWS.items()):
        validate_workflow(parser, entries[name], required_jobs)


def main():
    try:
        check_root(pathlib.Path.cwd())
    except ValueError as error:
        print(f"CI runner guard failed: {error}", file=sys.stderr)
        return 1
    print("CI workflows verified: GitHub-hosted ubuntu-24.04 only, read-only permissions, SHA-pinned actions, fork-guarded")
    return 0


if __name__ == "__main__":
    sys.exit(main())
