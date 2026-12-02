# ELZ-521 — domain/authorization: state that a proposal's resource and tenant are not verified

- Dependencies: none

A documentation change of the ready Piece `domain/authorization` under its
existing ID (audit finding M5, judged declared but only by structure). No
code, test or result changes; no `## Changes` entry is needed, because no
copy would notice it (`AGENTS.md` section 4).

## Outcome and scope

Facts checked on `main` at `087ae9a3`. Confirm each when you start. If one
differs, stop and ask.

- `README.md:113-114` lists the Authority context as "trusted; supplied by
  the owning caller from its own state, never from the proposal":
  `proposer`, `effect_class`, `own`, `parent`.
- `README.md:129` lists `tenant: text, resource: text, # required` under
  the Proposal, and `:138` says that only "`proposer` and `effect_class` in a
  proposal are never trusted" and must match the trusted values.
- Policy rules may match `tenant`, `resource` and `payload` (the rules
  section, about `:158-169`). The enforced boundary is the containment of
  `writes` in `own`/`parent`.
- No sentence says in words that `tenant` and `resource` are taken from the
  proposal as given. The verifier asked for exactly that sentence (audit
  verification pass 1, M5).
- Shipped bindings: `assembly/run-engine` takes the proposal from the
  consumer's `binding.proposal`; `assembly/checked-command` takes `resource`
  from the caller's request; `integration/mcp-server` uses the constant
  `"mcp-server"`. None lets model output reach `resource`.
- No published task (ELZ-452 to ELZ-497) and no draft changes this Piece.

## The repair

1. `README.md`, directly after the paragraph that begins "`proposer` and
   `effect_class` in a proposal are never trusted" (`:138-144`), add:

   > `tenant` and `resource` are proposal data: this Piece does not verify
   > them against the Authority context. A policy rule that matches on
   > `tenant` or `resource` is only as strong as their source, so a binding
   > must fill them from its own trusted mapping (for example the tool or
   > route identity, as it derives `effect_class`), never from model output
   > or other untrusted input. The enforced boundary is the containment of
   > `writes` in `own` and `parent`.

2. `piece.json` `limits`: add the same statement in one sentence ("tenant
   and resource are proposal data and are not verified against the trusted
   context; a binding fills them from its own trusted mapping; the enforced
   boundary is the containment of writes in own and parent.").

Files changed: `pieces/domain/authorization/README.md`,
`pieces/domain/authorization/piece.json`.

Paths: those two files, the Piece's `entries` row in
`docs/plans/release-plan.json` (`manifest_sha256`; `note` equal to
`contract`, unchanged; primary `job` kept), and the generated index files
(`LEDGER.md`, `docs/plans/views.md`, `docs/plans/dependencies.mmd`). New
external dependencies: none.

## Acceptance

- Both sentences are present.
  `rg "proposal data: this Piece does not verify" pieces/domain/authorization`
  finds the README line.
- `mix test pieces/domain/authorization/test` passes unchanged (the
  documentation tests, if any read the README, included).
- `mix check --piece "$(git merge-base origin/main HEAD)"` and
  `git diff --check` exit 0. A low-risk documentation change of a Piece: the
  hosted `check-piece` on the exact head may stand for the local small gate
  (`AGENTS.md` section 5). One light review (it states a security-relevant
  limit), and the automated review pass or its authorized replacement,
  before the merge queue.
- It may be grouped with ELZ-522 in one
  pull request under the owner-approved grouping of small low-risk repairs,
  if the coordinator publishes them that way.
