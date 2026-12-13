#!/usr/bin/env python3
"""Validate the pull request comparison range and check its diff for whitespace errors.

The workflow runs this only for a pull_request event, on the merge checkout: HEAD^1 is the base and HEAD^2 must be
the exact pull request head given in INPUT_HEAD. Any other event is refused."""
import os
import re
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def main():
    if os.environ.get("GITHUB_EVENT_NAME") != "pull_request":
        raise ValueError("unexpected event")
    head = git("rev-parse", "HEAD")
    base = git("rev-parse", "HEAD^1")
    expected = os.environ.get("INPUT_HEAD", "")
    if not re.fullmatch(r"[0-9a-f]{40}", expected) or git("rev-parse", "HEAD^2") != expected:
        raise ValueError("pull request merge checkout must have the exact head as second parent")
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
