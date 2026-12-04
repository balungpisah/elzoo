# ELZ-564 — the documentation-read guard recognizes Mix task source paths

- Dependencies: ELZ-544

Closes #1397.

## Contract and scope

At `0a32c72e`, the documentation-read guard finds the segment `tasks/` in literals such as `lib/mix/tasks/check.ex`. Four per-line `MIX_TASK` exceptions compensate for that. Mask only a complete path token of the form `lib/mix/tasks/<basename>.ex` or `lib/mix/tasks/<basename>.exs`, where the basename contains letters, digits, underscores, dots or hyphens. The token must start at the beginning of the line or immediately after a literal or token delimiter and end at a delimiter or end of line. Whitespace, quotes, backticks, parentheses, brackets and commas act as delimiters. A path separator or continuation of the same token on either side prevents masking. Preserve any delimiters for the subsequent documentation scan. Remove the four exceptions and their constant. Preserve the source walk, including code under `lib/mix/tasks/`, and the classifier's existing path rules. ELZ-544 edits the same guard file.

Paths: `scripts/test-ci-change-class.py` only. CI guard change with no Piece Contract or index edit.

## Scenarios and acceptance

1. Extend the scratch-source coverage. Both Mix task extensions yield zero documentation hits. Direct `tasks/x.md`, relative `../../tasks/x.md`, interpolated `"#{root}/tasks/x.md"` and `Path.join([root, "tasks"])` still yield hits. Include an actual task-doc literal on the same line as a Mix source literal and a read inside a Mix task source file. The complete documentation literal `tasks/archive/lib/mix/tasks/check.ex.md` must appear as a hit, with its path intact.
2. Negative controls: temporarily disable Mix source masking and show the targeted test fails on the Mix literal. Temporarily switch to unanchored substring masking and show the complete-path assertion fails for `tasks/archive/lib/mix/tasks/check.ex.md`. Temporarily suppress root `tasks/` matching and show the actual documentation reads fail their positive expectations. Record all three failures and revert each.
3. `python3 scripts/test-ci-change-class.py`, `mix check --affected origin/main` and `git diff --check` pass. Require the full hosted check on the exact head and section 6 independent review.
