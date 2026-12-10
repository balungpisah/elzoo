# CLAUDE.md

@AGENTS.md

`AGENTS.md` is the single source of workflow and engineering rules. This file
only imports it and adds Claude Code session notes. Put repository rules in
`AGENTS.md`, not here.

## Claude Code session notes

- Use a dedicated branch (and separate worktree when running parallel agents).
  Never let two agents write inside the same worktree concurrently.
- For the independent review in `AGENTS.md` section 5, run a separate reviewer
  session in the foreground and wait for its final verdict; give it the
  issue/requirements and the exact diff range, not your own summary.
- Keep committed files, commit messages, and issue/PR prose free of local
  filesystem paths, personal memory, credentials, or session identifiers.
- Stop and report any permission, branch-protection, or policy refusal—never
  bypass it.
