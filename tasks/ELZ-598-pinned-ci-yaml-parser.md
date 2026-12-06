# ELZ-598 — CI prerequisite: pin an offline Python YAML parser for the workflow guard

- Dependencies: none

## Outcome and scope

ELZ-599 must check parsed workflow structure rather than line shapes.
The current guard and tests run in the early check-plan job before BEAM
setup; there is no approved pinned Python YAML parser in the repository.
Do not depend on a runner's incidental installed packages, a new system
package, or runtime downloads. Supply a single upstream, pure-Python
YAML parser at an immutable pin that can be used by the existing
`python3` entry points in hosted CI and local checkouts. This dependency
task merges before ELZ-599 is published; it does not migrate the guard.

Use the official ruamel.yaml 0.19.1 pure-Python wheel
`ruamel_yaml-0.19.1-py3-none-any.whl`, published at
https://pypi.org/project/ruamel.yaml/0.19.1/ with SHA-256
`27592957fedf6e0b62f281e96effd28043345e0e66001f97683aa9a40c667c93`.
The independently checked wheel has 39 members: 34 package files and
five distribution metadata/license files. Its MIT license and supported
Python >=3.9 are confirmed. The official source distribution
`ruamel_yaml-0.19.1.tar.gz` has SHA-256
`53eb66cd27849eff968ebf8f0bf61f46cdac2da1d1f3576dd4ccee9b25c31993`;
the package members and license agree byte-for-byte with it. Record both
official artifact URLs and digests, that agreement, and the license and
Python applicability in the provenance record. The release describes
YAML 1.2 and no mandatory C extension dependency; use only the safe
pure-Python path. PyPI does not provide a provenance attestation for this artifact: record that limit,
inspect the exact upstream release and contents, and do not claim
authenticated build provenance from a hash alone. If the pin is unsuitable
or its release cannot be confirmed, stop and reconcile this task before
adopting any alternative.

Paths: `scripts/vendor/ruamel/**` (unmodified package source from the
wheel), `scripts/vendor/ruamel-yaml-0.19.1/**` (upstream distribution
metadata, license/notices and provenance/hash manifest),
`scripts/ci-yaml-parser.py` (stdlib-only verified-import helper),
`scripts/test-ci-runners.py` (pin and smoke tests only), `.gitattributes`
(only the exact-file whitespace attributes for the upstream METADATA
and WHEEL files, respectively disabling blank-at-eol and blank-at-eof,
and `-text` for the 39 mapped wheel member files: the package root
`scripts/vendor/ruamel/**` and the five exact distribution metadata/license
files, not the local provenance/manifest records or any other paths),
ordinary publication files and generated plan views. CI dependency
change, full hosted check. No changes to workflows, guard behavior,
queue, runner policy, other dependencies, toolchain pins or Piece Contracts.

## Required behavior

1. Copy the exact upstream pure-Python wheel members from the
   independently SHA-256-checked artifact. Map each `ruamel/...` member
   to `scripts/vendor/ruamel/...` and each
   `ruamel_yaml-0.19.1.dist-info/...` member to
   `scripts/vendor/ruamel-yaml-0.19.1/...`, preserving every relative
   subpath and byte, including the original RECORD and all MIT license
   and copyright notices. Retain the exact upstream source without
   patches; do not build/run optional extension helpers. Check the
   wheel's actual member inventory and RECORD sizes/hashes, and derive
   the checked-in expected manifest of all 39 copied files (member,
   destination, size, SHA-256) from those wheel bytes, including RECORD
   itself. Store the manifest as
   `scripts/vendor/ruamel-yaml-0.19.1/expected-members.json` and the
   provenance record as
   `scripts/vendor/ruamel-yaml-0.19.1/PROVENANCE.md`. These are the only
   additional files under this dedicated vendor root. Provide reproducible instructions to independently
   fetch the pinned wheel, check its artifact digest, compare its
   complete mapped inventory and bytes with the checked-in manifest and
   copy, and record the sdist agreement. A manifest regenerated from
   checkout bytes alone is not independent upstream verification.

2. Integrity is a prerequisite to any import of vendored code, not a
   post-import check. In the stdlib-only helper, before adding any
   vendor path to the import search path, validate the expected
   manifest (exactly 39 unique wheel members/destinations, relative
   paths matching item 1, valid sizes and SHA-256 values) and complete
   actual vendor tree against that inventory: all expected files regular, every mapped size and byte digest
   matching, no missing or additional files or directories outside
   the explicitly listed package/metadata paths and provenance records,
   no symlinks or other nonregular entries (including directory
   components). Include non-source files and the original RECORD
   and license. Fail closed before parser import on any mismatch.
   Review the manifest and exact source against the independently
   pinned artifact. This checks a reviewed pin and its copy; it does
   not claim protection against a change that deliberately replaces
   both the pin/trust anchor and its checks.

3. Establish the isolated import contract for ELZ-599 using the same
   stdlib-only helper that the smoke tests exercise. Run the parser
   process with the selected Python executable in isolated,
   no-site, no-bytecode mode (`-I -S -B`); require these modes before
   verification or import. Load the helper by its exact
   repository-relative file location, resolved from the entry
   point's own file rather than the working directory or an
   environment lookup. Use only interpreter-owned standard-library
   search paths (including its stdlib extension directory), not
   site-packages, user site, PYTHONPATH, current directory or other
   checkout paths. Verify the complete pin as in item 2; only after
   success add exactly the verified `scripts/vendor` directory to
   that isolated path. Exclude preloaded/ambient parser modules and
   optional native-extension imports, including the optional native
   module names identified in the pinned source, before parser
   import. Do not permit any alternative parser or native extension.
   Check that the ruamel namespace has only the expected vendored
   portion, the version is exactly 0.19.1, every loaded parser
   module's origin is an expected verified member, and no optional
   native parser extension was loaded. Return the safe, pure-Python
   YAML parser (explicit YAML 1.2, duplicate keys refused); check its
   actual parser class is the pinned pure-Python implementation.
   Any missing/unusable pin, unexpected origin or import failure
   is a nonzero failure, not a fallback. Do not change the existing
   workflow guard in this prerequisite.

   Handoff: expose `load_pinned_yaml()` from
   `scripts/ci-yaml-parser.py`, taking no environment-selected path;
   it verifies the pin, loads it, and returns the configured parser
   instance or raises a pin/import failure. Record this interface and
   the entry-point arrangement in the provenance record. The existing
   public guard CLI in ELZ-599 must re-enter under the same Python
   executable with `-I -S -B` before invoking that helper by its file
   location, using argument-vector execution without a shell. Preserve
   the CLI invocation, arguments, exit semantics and fixture working
   directory. The helper itself refuses a non-isolated invocation. Use the identical
   verified-import helper and path/origin contract without bypassing
   or duplicating them. ELZ-599 may implement policy parsing after
   that boundary, not a second loader or a change of pin.

4. Run smoke tests in the existing `scripts/test-ci-runners.py` suite,
   which runs in check-plan. Launch the actual isolated helper in a
   subprocess with exactly the arrangement above and call
   `load_pinned_yaml()` (not merely a normal import with `pure=True`). Demonstrate safe pure-Python
   parsing of both current workflow files (including the string key
   `on`, typed boolean values, job mappings, step sequences and exact
   literal script content). Assert complete integrity before any
   parser import, exact version/class/module origins and absence of
   optional native parser extensions. Demonstrate single-document
   and duplicate-key refusal using the pinned parser's strict mode.
   These are dependency/compatibility tests, not evidence that the
   current guard has migrated. No BEAM setup, network, system install,
   or Python source changes to the vendor package at runtime.

## Acceptance and evidence

- Existing guard and all existing guard tests pass unchanged. New
  offline pin/origin/integrity and parsing smoke tests pass under
  `python3 scripts/test-ci-runners.py`. Record the hosted Python version,
  parser version, actual imported origin relative to the repository,
  release digest and exact upstream license; no private paths.
- Exercise the failure paths using disposable fixture copies: missing
  package, altered copied byte, unexpected extra file, nonregular
  entry, missing license, missing distribution metadata/RECORD. Assert
  nonzero failure before any vendored import (observe the import
  boundary, not just a later origin check). Include a harmless
  synthetic alternate package on an ambient search path: the valid
  pin is used exclusively; with a missing/unusable pin, the alternate
  is not imported and the process fails. No system installs or
  modification of actual ambient packages.
- Negative controls (temporary edits, never committed): perform the
  named missing-package, altered-byte, unexpected-file, nonregular-entry,
  and missing-license/metadata fixture controls; verify pin/integrity
  refusal before import. Temporarily disable the complete-inventory
  check or move verification after import and run its corresponding
  test: it fails. Temporarily enable duplicate-key acceptance in the
  smoke test and run its refusal test: it fails. Restore every
  temporary edit; retain only the executable fixture tests.
- Preserve all 39 exact wheel member bytes on a fresh Git checkout even
  with `core.autocrlf=true`; disable line-ending conversion only for the
  mapped wheel members and keep the two existing whitespace attributes.
  Exercise an actual fresh Git checkout of a disposable fixture inventory
  (a Git index checkout to an empty directory is sufficient, with no
  changes to the canonical repository or actual Git user configuration).
  Run the isolated smoke helper from those checked-out bytes and assert
  success with the same manifest and origin contract; temporarily remove
  the `-text` attributes and show that fixture's integrity check fails
  before parser import, then restore. Do not normalize source bytes in
  the verifier or modify upstream files.
- Relevant guard checks, roadmap/claims and diff checks. Local broad
  Mix gate optional under AGENTS.md section 5. Full hosted Check and
  Gleam on exact head, independent review and applicable automated
  review gate. Merge this prerequisite before ELZ-599; no concurrent
  editing of the guard tests.

Limits: a pinned, exercised parser dependency, not approval of every
YAML form, proof of parser security or a workflow policy implementation.
