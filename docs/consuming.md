# Take pieces into your own project

Elzoo is a source catalogue. Your application owns the copied files and its
wiring. You do not install the whole catalogue as a runtime dependency or
start Elzoo.Application. Keep ordinary library calls ordinary: a recipe can
contain examples/tests and dependency instructions without a wrapper module.

## Find and inspect

Source-only providers declare `compile: false, app: false` in provider metadata.
Generated install instructions preserve those Mix options and the pinned Git
URL/revision: merge the tuple into your own project's dependencies and fetch
with Mix. Piece manifests name the provider ID, not a dependency tuple. Owned
C/header files can live under `lib/.../native/` and must be listed in `files`;
`c_src/` is not a supported source role. Native tests must declare their tools
and compile in disposable output directories, not in the installed checkout.

The copied-consumer test harness reuses only selected source-only checkouts
from the outer `Mix.Project.deps_paths()` as temporary path dependencies, also
with `compile: false, app: false`. Tests can find them using the inner
`Mix.Project.deps_paths()` without a network fetch or application startup.
Missing checkouts fail. This is checkout-reuse evidence, not a cold-install
or production native-artifact packaging guarantee; export planning remains
read-only and never vendors provider sources.

Start with [LEDGER.md](https://github.com/balungpisah/elzoo/blob/main/LEDGER.md).
Each ready row links to a README with its contract, limits, dependency IDs
and grounding. The adjacent piece.json lists source files and exact claim
references; registry/providers.json records provider pins. `owned` means handwritten Elzoo code;
`adapter` means local translation around an upstream implementation; `recipe`
means direct upstream usage. Proof is a separate property of a particular
claim, not an implementation category or a badge for an entire piece.

Take Pieces from the latest commit of `main` whose push run of the backend
workflow (`symbolic-check.yml`) is green; there is no separate marker branch.

Planned and deferred entries are inventory, not installable stubs. Ready
means the named subset is usable. For example, the hashing recipe does not
implement the whole crypto family, and the HTTP client recipe is not a durable
HTTP-to-job assembly. Those broader contracts remain explicit tasks.

## The first release

To take the first release rather than the latest green `main`:

1. Open [ELZ-411's implementation PR](https://github.com/balungpisah/elzoo/pull/1004) and copy its **merge commit SHA** on `main`, not the SHA of its branch head.
2. In [the backend workflow runs](https://github.com/balungpisah/elzoo/actions/workflows/symbolic-check.yml), confirm that the **push** run on `main` for that exact SHA succeeded. A green PR check alone does not count. If the push run is missing, pending or red, do not take the SHA as the first release. A later green repair does not attest the release, even if it carries the same mark.
3. Run `git checkout --detach <merge-sha>` in the Elzoo checkout. From there, follow [Copy](#copy) to run `mix elzoo.take` for the Pieces you need.

From the release commit on, a ready Piece keeps its Piece ID when it improves or is fixed, and also through a breaking change, a change that your copy would notice. Each breaking change has an entry in the `## Changes` section of the Piece README: the task, what breaks and how to move. A changed stored format also comes with a reader of the old format or a stated migration step. A new Piece ID is only for a new capability or a split, as the Elzoo capability model (`docs/capability-model.md`) decides. Your copy changes only when you take again: your receipt names the revision you took, so before you take again, read the `## Changes` entries since that revision ([Verify and customize](#verify-and-customize)).

## Who provides what

The catalogue and the consuming application divide responsibility as follows.
This table summarizes the sections below; it adds no Contract or claim.

| The Elzoo catalogue provides | The consuming application provides |
| --- | --- |
| Ready Piece bundles with the applicable source, tests, examples, README Contract and limits, `piece.json` claims, and Apache-2.0 license and NOTICE | Its own Mix project, `mix.exs`, `mix.lock` and dependency resolution, including transitive packages |
| A receipt per selection under `.elzoo/receipts/`: origin revision when available, dirty-source indicator, original file hashes, selected claims and the provider versions tested in Elzoo | Pinning recorded versions for exact reproduction and rerunning boundary tests after any update |
| Install snippets under `.elzoo/install/*.md`: dependency and configuration text to merge by hand | Its Application, supervisor tree, test helper and configuration; the copier rewrites none of them |
| For Cure Pieces: the small Mix compiler source and instructions to register it before `:app`; Cure stays a pinned build/test dependency | The recorded Elixir 1.20.5 / OTP 29.2 baseline for the recorded proof results |
| Claim-level grounding and limits, including selected laws, tests, upstream contracts or assumptions where recorded in the README and `piece.json` | Evidence for its own edits and composition; copied evidence does not survive edits automatically |
| Explicit Needs where declared by a Piece | Supplying the external capabilities a selected Piece declares it needs |
| Pure Operators and explicit Effect and Adapter boundaries where provided | Its effects, delivery policy and persistence, and an OTP shell where a lifecycle needs a process |
| The default `Elzoo.*` / `Cure.Elzoo.*` namespace for application-owned copies; bare runtime Cure record and sum-type constructor tags | Before redistributing copied source as a library, renaming modules, Cure imports, Elixir MFA/atom references and tests; explicitly renaming public record and constructor tags or translating them at an Adapter and testing the boundary |
| Known conflicts detected before writing, identical files left intact and no force replacement; copying is not a multi-file transaction | No concurrent writers against a destination, and deliberate merging of updates through a scratch project |
| A ready Piece that keeps its ID as it improves and also through a breaking change, with an entry in the `## Changes` section of its README for each breaking change: the task, what breaks and how to move; a changed stored format comes with a reader of the old format or a stated migration step | Reading the `## Changes` entries since the revision in its receipt before it takes again and making the moves they name; opting in to a new ID for a new capability or a split, and resolving any module or data-tag overlap |

A Piece's manifest declares the other Pieces it needs in `dependencies`,
external packages in `providers`, and additional platform applications in
`applications`. `dependencies` names every Piece whose modules the Piece uses
directly, also when another dependency already brings that Piece into the
closure. The Registry check reads compiled `lib/` and `cure/` code. It also
reads the module dependencies that Cure's own scan finds in each Cure source
(`use` imports and qualified calls and types), because Cure erases type-only
references from the BEAM. A known module reference must belong to the Piece
itself or to a declared dependency. Imported applications are compared with the
declarations across the Piece's dependency closure. The check excludes
examples, tests and names constructed at runtime.

## Copy

Install the pinned Elixir/OTP versions and run `mix setup` in Elzoo once.
Create your application normally, then run these commands from Elzoo:

```sh
mix new ../my_app
mix elzoo.take integration/json integration/http --to ../my_app --dry-run
mix elzoo.take integration/json integration/http --to ../my_app
```

The destination must lie outside the Elzoo checkout: `mix elzoo.take` refuses
the checkout itself and any directory inside it.

For pure Cure composition and the working OTP example:

```sh
mix elzoo.take assembly/ingest-dedup-accumulate --to ../my_app
```

The command resolves transitive piece dependencies and copies their source,
tests, examples, contracts and Apache-2.0 license/notice. It writes a receipt
under `.elzoo/receipts/` containing the origin commit, dirty-source indicator,
original file hashes, selected claims, install configuration, and provider
versions. Read the printed
`.elzoo/install/*.md` path and merge its dependency/configuration snippets into
your existing Mix project. The copier deliberately does not rewrite mix.exs,
mix.lock, your Application, your test helper, or existing configuration.

Some pieces need a configuration line in every consumer (for example
`integration/ai-text-anthropic` needs `config :req_llm, load_dotenv: false` so
that `req_llm` never loads a `.env` file). A piece declares such lines in its
manifest field `install_configuration`, each with a one-line reason; the
registry accepts only a single literal `config :app, key: value` call for an
application the piece itself brings. The install file lists the selection's
lines once each under "Configuration", with every declaring piece and reason.
Merge them into your configuration (for example `config/config.exs`) before
those applications start. The lines are copied as data and never evaluated by
the copier; a selection without such lines gets no Configuration section.
Elzoo's copied-consumer harness writes these lines and checks they are set
before the application starts; a consumer that drops a line is not checked.

JSON/HTTP/library recipes do not pull in Cure. Selecting a Cure piece adds
the small Mix compiler source and instructions to register it before `:app`.
The copied Cure compiler treats Cure warnings as errors when your project sets
`warnings_as_errors` (`elixirc_options: [warnings_as_errors: true]`, or
`--warnings-as-errors` on the compile); otherwise it prints them.
Cure itself is a pinned build/test dependency (`runtime: false`); its implementation is not vendored. Your
project resolves its own lockfile, including transitive packages such as
Finch under Req. The receipt and generated Hex constraints pin the exact
upstream versions tested in Elzoo (`==`). If existing dependencies impose
different versions, resolve that deliberately and rerun boundary tests after
any update.

The default `Elzoo.*` / `Cure.Elzoo.*` namespace is for **application-owned
copies**, with one coordinated revision of each module per BEAM release.
Two libraries cannot safely embed different copies under those same names.
A library redistributing copied source must rename all modules, Cure imports,
Elixir MFA/atom references and tests into its own namespace before shipping.
All Cure records (`rec`) and sum-type or indexed constructors (`type`) also erase
without module namespaces at runtime (outside Cure's built-in kernel representations
such as `Bool`, `Nat`, `List`, `Int`, and tuples): a nullary constructor becomes its bare atom
(such as `:Open`), and an n-ary constructor or record becomes a tagged tuple headed
by its bare atom (such as `{:Transition, state, output}`, `{:Joined, left, right}`,
`{:Config, ...}`, `{:State, ...}`, `{:Decision, ...}`, `{:Step, ...}`, `{:Message, ...}`,
or `{:Descriptor, ...}`; Cure lowers `Ok`, `Error`, `Some`, and `None` to `:ok`,
`:error`, `:some`, and `:none`). Across the catalogue, `test/cure_record_tags_test.exs`
keeps all Cure record tags unique and freezes pre-existing cross-piece bare constructor
collisions so no new collision enters silently. Pre-existing Pieces already share bare
sum-constructor atoms across Piece boundaries—including tags with incompatible runtime
shapes or tuple arities such as `:Admit`, `:Admitted`, `:Expired`, `:Open`, `:Released`,
and `:Settled`—so module renaming alone does not distinguish Cure data shapes at
runtime. Do not mix raw Cure records or sum-type values from different Pieces on a
shared untagged boundary, mailbox, or store; translate them at each Piece's Elixir
Adapter boundary (or explicitly rename the record and constructor tags) and test the
boundary.
The copier does not perform or certify this renaming. Loading two different
revisions with unchanged names is unsupported; the second module can replace
the first in the VM. Applications also must not mix conflicting copies.
This first copier does not merge concurrent edits. The Cure compiler requires the recorded
Elixir 1.20.5 / OTP 29.2 baseline for the recorded proof results.

## Weave

An Operator remains `state + input -> Transition(next_state, Option(output))`.
A composition can be used as another Operator. Wrap only the lifecycle that
needs a process in `Elzoo.Unit` or your own OTP shell. Your application chooses
its Supervisor tree, effects, delivery policy and persistence. Named/versioned descriptor validation is available through `core/port` and
`core/assembly`; select `core/assembly` for a reusable outer interface. Cure
function types and declared schema compatibility are separate checks, neither
validates arbitrary foreign runtime payloads. Select `core/envelope` for the
shared message/result/deadline data, `core/edge` for fused/volatile binding
checks, or `core/wiring` for local named declarations and explicit route
matching. None executes delivery, selects a route, validates payloads or
certifies a full graph. Source dependency closure is not semantic compatibility
checking.

Use `Jason`, `Req`, `Enum`, `Stream`, `Supervisor`, `Registry`, timers and
`:crypto` directly where their contracts fit. Select the optional
`integration/cure-json` bridge only when a Cure caller actually needs it.
Req's API uses Finch transitively; it does not introduce a second Elzoo HTTP
abstraction. HTTP status failures and transport failures are different
outcomes; the recipe makes retries, redirects and timeout choices explicit.

## Verify and customize

In `test/test_helper.exs`, replace the `ExUnit.start()` from `mix new` or merge
these options into your existing call. They apply to the whole test suite.

```elixir
ExUnit.start(seed: 0, assert_receive_timeout: 5_000)
```

The copied tests allow 5 seconds for an unqualified `assert_receive`. The
100 ms default can fail while a database transaction is still running.
Leave `refute_receive_timeout` at its default. Seed 0 reproduces the standard
copied-consumer test order. No tag exclusions or global test timeout override
are needed for that setup. The catalogue gives some larger runs a longer
per-test timeout.

If your selection or its dependencies include PostgreSQL or MinIO tests,
use disposable services. With Docker available, run these commands from the
Elzoo checkout and keep the generated credentials out of your project.

```sh
python3 scripts/worker-services.py up
. .elzoo-services/env.sh
```

This sets the service variables for the current shell.

- PostgreSQL tests such as those in `assembly/run-engine` use
  `ELZOO_TEST_DATABASE_URL` and `ELZOO_TEST_APP_ROLE`. For admin checks set
  `ELZOO_TEST_ADMIN_DATABASE_URL` for the same disposable database. See
  `docs/development/01-workflow.md` in the checkout for role and vector setup.
- MinIO tests in `integration/object-store` use `ELZOO_TEST_S3_URL`,
  `ELZOO_TEST_S3_BUCKET`, `ELZOO_TEST_S3_REGION`, `ELZOO_TEST_S3_ACCESS_KEY_ID`
  and `ELZOO_TEST_S3_SECRET_ACCESS_KEY`.

After merging the dependency and configuration instructions, run `mix deps.get`
and `mix test` in your application in the same shell. If you started services,
run `python3 scripts/worker-services.py down` from the Elzoo checkout afterwards.

Copying source does not automatically preserve
its evidence after edits. Selected Cure laws must compile, translated
boundaries need their tests, and upstream assumptions stay visible. A
successful source installation is not proof of the consuming application's
behavior. The receipt records original bytes, not a continuing certification.

Known conflicting files are detected before any write. Identical files are
left intact; symlink targets and conflicting files are refused. Do not run
concurrent writers against a destination. Filesystem failures during copying
are not an atomic multi-file transaction. Each file is written under a
temporary name beside it (`.<name>.elzoo-tmp-<random>`) and gets its own name
only when it is complete, so a copy that stopped part-way leaves no file that
was cut short. The receipt is written last: a receipt that the command
creates means that every file it hashes is in place. Run the same command
again to complete a copy that stopped. A receipt that was already there
before the command is not touched: if you deleted copied files and the repair
then stopped, that earlier receipt still lists the missing files, so compare
its `sha256` entries with the files or run the command again until it
succeeds. A stopped process, or a temporary file that could not be removed
after a failed write, can leave a temporary file behind; delete it. No existing code is force-replaced.

A ready Piece keeps its Piece ID when it improves: a raised or removed limit, a
new optional input or output, a new operation, a new storage design, a faster
path or a fix. A change that your copy would notice is a breaking change: an
accepted input is refused; an output, a stored format, a delivery guarantee or
a failure guarantee changes; or a required Need is added. A breaking change
keeps the ID too, and the `## Changes` section of the Piece README names its
task, what breaks and how to move. A changed stored format comes with a reader
of the old format or a stated migration step. A new Piece ID is only for a new
capability or a split; the Elzoo capability model (`docs/capability-model.md`)
decides which. Your copy is safe because you own it: it changes only when you
take again. Before you take again, read the `## Changes` entries since the
revision in your receipt. Taking a new ID does not itself rename BEAM
modules. Compare both Contract and source/provenance; opt in to new
dependencies deliberately and resolve any module/data-tag overlap.

For updates, export the new selection into a scratch Mix project, compare it
with your copies/receipt, and merge deliberately. There is no silent upgrade,
rollback engine or remote registry service. Per-selection receipts may
conflict when their provenance changes even if some source bytes are equal;
review that change instead of overwriting a receipt automatically.

## Ownership and licensing

Elzoo-owned code is Apache-2.0, as requested by the project owner. Copied files
retain SPDX identifiers and carry `licenses/elzoo/LICENSE` and NOTICE. This
does not change the license of your whole project. Upstream libraries retain
their own licenses; provider metadata identifies them, and Mix fetches their
original packages.
