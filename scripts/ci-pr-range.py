#!/usr/bin/env python3
"""Validate the PR (or explicit dispatch) comparison range and check its diff for whitespace errors."""
import os
import re
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def main():
    event = os.environ["GITHUB_EVENT_NAME"]
    head = git("rev-parse", "HEAD")
    if event == "pull_request":
        base = git("rev-parse", "HEAD^1")
        expected = os.environ.get("INPUT_HEAD", "")
        if not re.fullmatch(r"[0-9a-f]{40}", expected) or git("rev-parse", "HEAD^2") != expected:
            raise ValueError("pull request merge checkout must have the exact head as second parent")
    elif event == "workflow_dispatch":
        base, expected = os.environ.get("INPUT_BASE", ""), os.environ.get("INPUT_HEAD", "")
        if not all(re.fullmatch(r"[0-9a-f]{40}", sha) for sha in (base, expected)) or head != expected:
            raise ValueError("dispatch requires full base and exact checked-out head SHAs")
        if subprocess.run(["git", "merge-base", "--is-ancestor", base, head]).returncode:
            raise ValueError("dispatch base must be an ancestor of the head")
    else:
        raise ValueError("unexpected event")
    subprocess.run(["git", "diff", "--check", base, head], check=True)
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        output.write(f"base={base}\n")
    print(f"ELZOO PR RANGE base={base} head={expected}")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, subprocess.CalledProcessError) as error:
        print(f"Comparison refused: {error}", file=sys.stderr)
        sys.exit(1)
