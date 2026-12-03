# ELZ-469 — registry: every module and application that a Piece's code references belongs to its declared closure

- Dependencies: ELZ-463, ELZ-459, ELZ-464, ELZ-465, ELZ-466, ELZ-467, ELZ-468, ELZ-544

Closes #1121 and #1122.

## Outcome and scope

A change of shared paths (root library, root tests and documents). No Piece,
index row or Piece Contract changes.

No check compares what a Piece's code references with what its manifest
declares. A reference outside the closure is seen only when a copied consumer
of that closure compiles it, and only as a warning, and an `apply` literal
(`apply(:"Elixir.Elzoo.X", :f, args)`) gives no warning at all. An OTP
application that the code calls but no manifest of the closure declares is
seen by nothing: the root project starts `crypto` (`mix.exs`
`extra_applications: [:logger, :crypto]`) and Elixir gives no warning, while
`mix elzoo.take` lists only declared applications
(`lib/elzoo/export.ex:254-255,292`). This task adds one structural check over
the compiled root that every gate runs.

1. **`Elzoo.PieceReferences`** (new `lib/elzoo/piece_references.ex`), run on
   the compiled root (`Mix.Project.compile_path/0`) with the loaded Registry:
   - **Ownership.** A BEAM whose compile-info `source` is a file that a
     manifest lists under `lib/` belongs to that Piece. A BEAM named
     `Cure.<name>` belongs to the Piece that lists a `.cure` file whose
     `mod <name>` line names it. A module that two Pieces would own is a
     violation. Every other BEAM of the compile path is a root-project module
     (today `Elzoo.Application`, `Elzoo.CheckSelection`, `Elzoo.Export`,
     `Elzoo.Registry` and the `Mix.Tasks.*` modules).
   - **Module references.** For each Piece-owned module, every atom of its
     code, its literal table and its attributes (for example `@behaviour`),
     not its docs or debug info. An atom that names a module owned by a Piece
     outside the closure (the Piece and its transitive `dependencies`) is a
     violation, and so is an atom that names a root-project module. This
     covers direct calls, captures, `apply` literals, struct names and module
     names passed as values.
   - **Applications.** For each Piece-owned module, the modules of its import
     table (external calls), each mapped to the application that holds its
     BEAM (by code path, with expanded paths). Two kinds of module have no
     application `ebin` on the code path: a `Cure.Std.*` module (the Cure
     standard library BEAMs under the `cure` package's `priv/ebin`, imported by
     `domain/money`, `state/lease` and `workflow/dependency-graph`) belongs to
     the application `cure`, and a preloaded module (`:code.which/1` returns
     `:preloaded`, for example `:erlang`) belongs to `erts`. The baseline needs no
     declaration: `erts`, `kernel`, `stdlib`, `compiler`, `elixir`, `logger`
     (the applications of a default `mix new` project). Another application of
     OTP or Elixir must be in the `applications` of a Piece of the closure,
     which is what the export lists. A dependency application of the root
     project must be the package of a provider declared by a Piece of the
     closure, or an application in the transitive `applications` and
     `included_applications` of such a provider's `.app` file. Anything else
     is a violation.
   - `check!/2` raises one error that lists every violation as
     `<Piece ID>: <module> references <module or application> (<kind>)`.
2. **Where it runs.** `test/registry_test.exs` (a root test of the small gate
   and of the full check) gets one test that runs the check on the compiled
   root and asserts no violation. So it runs for every Piece change, every
   shared change and on `main`.
3. **Regression for #1122.** In `test/install_configuration_test.exs` (or
   `test/elzoo_take_task_test.exs`): for each of `delivery/aggregation`,
   `domain/entitlement`, `domain/plan`, `domain/recipe-package`,
   `runtime/lua-sandbox`, `workflow/untrusted-content` and
   `workflow/turn-policy`, the export instruction holds the line
   `Additional OTP applications to include in extra_applications:` with
   `:crypto` in its list.
4. **Documents.** `docs/consuming.md`: what the declarations of a manifest
   cover (Piece dependencies, providers, OTP applications) and that the
   Registry check enforces them for `lib/` and `cure/` code. `AGENTS.md`
   section 5: the small gate's "Registry checks" include this check.

**State that the check meets.** On `main` at 5eb2d6fd a scratch run of this
method finds: one module reference, `state/event-log`
(`lib/elzoo/durable_log/writer.ex:55,205`) → `Elzoo.Checkpoint`
(`state/checkpoint`, not in its closure), removed by
ELZ-459; and six Pieces that call `:crypto`
with no `crypto` in their closure: the five of the dependencies and
`domain/plan` (`lib/elzoo/plan.ex:556`), whose dependency `domain/entitlement`
declares it through ELZ-465. No provider violation and no
reference to a root-project module were found. If the check finds another
violation when this task runs (for example from a task merged since), stop
and comment on the issue with the list; the coordinator publishes a repair
task, and this task depends on it. Do not add an exception list.

Limits (write them in the pull request): a module or application reached only
through a name built at run time (`Module.concat`, `String.to_atom`) or an
OTP call through a variable module is not seen. `test/` and `examples/` files
are not checked by it: copied tests compile in the copied consumer with fatal
warnings (ELZ-463), and examples are scripts that are not
compiled in a consumer.

Paths: `lib/elzoo/piece_references.ex` (new),
`test/piece_references_test.exs` (new), `test/registry_test.exs`,
`test/install_configuration_test.exs` or `test/elzoo_take_task_test.exs`,
`docs/consuming.md`, `AGENTS.md`. New external dependencies: none.

It merges after ELZ-544, which also changes `AGENTS.md` (sections 1 and 3 to 7, including section 5).

## Acceptance

- `test/piece_references_test.exs`, with BEAMs compiled in the test
  (`Code.compile_string/2` with a `file` that a fixture manifest lists) and a
  fixture Registry of three Pieces `x`, `y` (no dependency between them) and
  `z` (depends on `y`), finds a violation, with its kind, for each:
  - a call `Y.f()` from `x`; a capture `&Y.f/0`; an `apply(:"Elixir.Y", :f, [])`
    literal; `Y` stored in a literal list; `@behaviour Y`;
  - a call into a root-project module from `x`;
  - `:crypto.hash/2` from `x` with no `crypto` in its closure;
  - a call into the provider package `jason` from `x` with no provider
    `jason` in its closure;
  - one module claimed by `x` and `y`;
  and finds none for: the same calls from `z` into `y`; `:crypto.hash/2` from
  `z` when only `y` declares `crypto`; a `Logger` call with no declaration; a
  call into an application of a declared provider's `.app` tree; and, on the real
  repository, the `Cure.Std.*` imports of `domain/money`, `state/lease` and
  `workflow/dependency-graph` (provider `cure`) and calls into `:erlang`.
- The real-repository test of part 2 passes, and the regression test of
  part 3 passes.
- Negative controls, each recorded and reverted: (a) add
  `def rare(x), do: apply(:"Elixir.Elzoo.Checkpoint", :take, [x])` to a `lib/`
  file of a Piece whose closure lacks `state/checkpoint`: the part 2 test
  fails and names it; (b) remove `"applications"` from
  `pieces/workflow/untrusted-content/piece.json`: the part 2 test fails with
  `workflow/untrusted-content` and `crypto`.
- Shared executable paths: run `mix check --affected origin/main` (one
  database slot) and `git diff --check`; report the commands and exit codes.
  Full hosted check on the exact head, the review that `AGENTS.md` section 6
  requires, and the automated review pass (or its authorized replacement)
  before the merge queue.
