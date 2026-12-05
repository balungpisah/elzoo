#!/usr/bin/env python3
"""The partition rule used by the aggregate and root-a evidence readers.

`Elzoo.CheckSelection.aggregate_shards/1` (Elixir, used by `test/export_test.exs` and `mix check --part aggregate`)
and this script apply the same rule, and a root test compares them ID for ID:

- the constants are `test/support/aggregate_shards.json`: `shard_size` (a positive integer) and `heavy` (a list of
  ready IDs, each in a shard of its own);
- the ready IDs are the rows of `registry/catalogue.json` with status `ready`, sorted;
- first one shard for each `heavy` ID, in list order; then the other ready IDs, sorted, dealt round-robin over
  `n = ceil(count / shard_size)` shards (the ID at index `i` goes to shard `i mod n`); each shard is sorted;
- `K = len(heavy) + n`. A `heavy` ID that is not ready, a duplicate `heavy` entry and a `shard_size` that is not a
  positive integer refuse.

The digest of a shard is the SHA-256 of its sorted IDs joined by newlines (no final newline). The shard job's marker
carries it, and scripts/merge-queue.py and scripts/ci-skip-decision.py recompute it with their own copy of this file.

Commands:
  aggregate-shards.py github           for the plan job: writes aggregate_shards=[1, ..., K] and aggregate_count=K to
                                       and root_shards / root_count to $GITHUB_OUTPUT, with one plan line per part
  aggregate-shards.py list [<root>]    prints aggregate shards and digests and, when configured, root shards and digests
"""
import hashlib
import json
import os
import sys
from pathlib import Path

sys.dont_write_bytecode = True

CATALOGUE = "registry/catalogue.json"
CONSTANTS = "test/support/aggregate_shards.json"
AGGREGATE_KEYS = {"shard_size", "heavy"}
ROOT_KEYS = {"root_shard_size", "root_heavy"}
LEGACY, FIXED_ROOT, MATRIX_ROOT = range(3)
# Keep these paths aligned with @root_b_tests in lib/elzoo/check_selection.ex.
ROOT_B_TESTS = {
    "test/export_test.exs",
    "test/install_configuration_test.exs",
    "test/registry_test.exs",
    "test/elzoo_take_task_test.exs",
    "pieces/assembly/run-engine/test/elzoo/run_engine_test.exs",
    "pieces/workflow/context-selection/test/elzoo/context_selection_test.exs",
    "pieces/assembly/durable-job/test/elzoo/durable_job_test.exs",
    "pieces/delivery/data-stream/test/elzoo/data_stream_copy_test.exs",
    "pieces/assembly/http-job/test/elzoo/http_job_test.exs",
}
FIXED_ROOT_FILES = (
    ".github/workflows/symbolic-check.yml",
    "scripts/run-ci-check.sh",
    "lib/elzoo/check_selection.ex",
    "lib/mix/tasks/check.ex",
    "mix.exs",
    "pieces/test_helper.exs",
    "test/test_helper.exs",
    "test/support/cure_consumer_case_test_helper.exs",
)


class Invalid(Exception):
    """The partition cannot be computed: malformed input or a constant that the rule refuses."""


def constants_shape(constants_bytes):
    """Order the exact evidence shapes from the historical unit to the two matrices."""
    if constants_bytes is None:
        return LEGACY
    constants = read_json(constants_bytes)
    if isinstance(constants, dict):
        if constants.keys() == AGGREGATE_KEYS:
            return FIXED_ROOT
        if constants.keys() == AGGREGATE_KEYS | ROOT_KEYS:
            return MATRIX_ROOT
    raise Invalid("the constants must hold shard_size and heavy, with both root_shard_size and root_heavy or neither")


def constants_at(git, rev):
    """Read the constants of a Git revision; None means the path is absent."""
    name = git("ls-tree", "--name-only", rev, "--", CONSTANTS)
    if not name:
        return None
    if name != CONSTANTS:
        raise Invalid(f"unexpected git ls-tree result for {CONSTANTS}")
    return git("show", f"{rev}:{CONSTANTS}")


def fixed_root_changes(git, base, head):
    """Return the protected inputs that are missing or differ in mode or object ID."""
    before = git("ls-tree", "-r", base, "--", *FIXED_ROOT_FILES).splitlines()
    after = git("ls-tree", "-r", head, "--", *FIXED_ROOT_FILES).splitlines()
    entries = {}
    for rev, rows in ((base, before), (head, after)):
        for row in rows:
            mode_kind_id, name = row.split("\t", 1)
            if mode_kind_id.startswith(("100644 blob ", "100755 blob ")):
                entries[rev, name] = mode_kind_id
    return [name for name in FIXED_ROOT_FILES
            if (base, name) not in entries or entries[base, name] != entries.get((head, name))]


def read_json(data):
    try:
        return json.loads(data)
    except (ValueError, TypeError) as error:
        raise Invalid(f"unreadable JSON: {error}") from error


def ready_ids(catalogue):
    """The sorted IDs of the catalogue rows whose status is `ready`."""
    entries = catalogue.get("entries") if isinstance(catalogue, dict) else None
    if not isinstance(entries, list) or not all(isinstance(e, dict) for e in entries):
        raise Invalid("malformed catalogue: no list of entries")
    ids = [e.get("id") for e in entries if e.get("status") == "ready"]
    if not all(isinstance(i, str) and i for i in ids):
        raise Invalid("malformed catalogue: a ready row without an ID")
    if len(set(ids)) != len(ids):
        raise Invalid("malformed catalogue: a ready ID listed twice")
    return sorted(ids)


def partition(ready, constants):
    """The shards, as a list of sorted ID lists, for the sorted ready IDs and the constants."""
    if not isinstance(constants, dict) or constants.keys() != AGGREGATE_KEYS:
        raise Invalid("the constants must hold exactly shard_size and heavy")
    size, heavy = constants["shard_size"], constants["heavy"]
    if not isinstance(size, int) or isinstance(size, bool) or size <= 0:
        raise Invalid(f"shard_size must be a positive integer, not {size!r}")
    if not isinstance(heavy, list) or not all(isinstance(h, str) for h in heavy):
        raise Invalid("heavy must be a list of IDs")
    if len(set(heavy)) != len(heavy):
        raise Invalid("duplicate heavy entry: " + ", ".join(sorted({h for h in heavy if heavy.count(h) > 1})))
    ready = sorted(ready)
    missing = [h for h in heavy if h not in ready]
    if missing:
        raise Invalid("heavy ID that is not ready: " + ", ".join(missing))
    rest = [i for i in ready if i not in heavy]
    n = -(-len(rest) // size)
    return [[h] for h in heavy] + [sorted(rest[j::n]) for j in range(n)]


def digest(ids):
    return hashlib.sha256("\n".join(ids).encode("utf-8")).hexdigest()


def shards_from_bytes(catalogue_bytes, constants_bytes):
    """The partition from the two files' bytes, as the queue reads them with `git show <head>:<path>`."""
    constants = read_json(constants_bytes)
    if constants_shape(constants_bytes) == MATRIX_ROOT:
        constants = {key: constants[key] for key in AGGREGATE_KEYS}
    return partition(ready_ids(read_json(catalogue_bytes)), constants)


def root_shards_from_paths(test_paths, constants_bytes):
    """The root-a partition, as lists of full Piece directories for the evidence digest."""
    if constants_shape(constants_bytes) != MATRIX_ROOT:
        raise Invalid("root-a shards require root_shard_size and root_heavy")
    constants = read_json(constants_bytes)
    ids = set()
    for path in test_paths:
        components = path.split("/")
        if (len(components) >= 4 and components[0] == "pieces" and path.endswith("_test.exs")
                and not path.endswith("test_helper.exs") and "examples" not in components[:-1]
                and not any(component.startswith(".") for component in components[1:])
                and path not in ROOT_B_TESTS):
            ids.add("/".join(components[1:3]))
    shards = partition(ids, {"shard_size": constants["root_shard_size"], "heavy": constants["root_heavy"]})
    return [[f"pieces/{piece_id}" for piece_id in shard] for shard in shards]


def shards_at(root):
    root = Path(root)
    return shards_from_bytes((root / CATALOGUE).read_bytes(), (root / CONSTANTS).read_bytes())


def root_shards_at(root):
    root = Path(root)
    paths = (path.relative_to(root).as_posix() for path in (root / "pieces").rglob("*_test.exs") if path.is_file())
    return root_shards_from_paths(paths, (root / CONSTANTS).read_bytes())


def main(argv, env=None, out=print):
    env = os.environ if env is None else env
    try:
        github = argv == ["github"]
        if github or (argv[:1] == ["list"] and len(argv) <= 2):
            root = Path(argv[1]) if len(argv) == 2 else Path(".")
            shards = shards_at(root)
            has_root_matrix = constants_shape((root / CONSTANTS).read_bytes()) == MATRIX_ROOT
            root_shards = root_shards_at(root) if has_root_matrix else []
            if not github:
                result = {"shards": shards, "digests": [digest(shard) for shard in shards]}
                if has_root_matrix:
                    result.update(root_shards=root_shards, root_digests=[digest(shard) for shard in root_shards])
                out(json.dumps(result))
                return 0

            outputs = [("aggregate", shards)]
            if has_root_matrix:
                outputs.append(("root", root_shards))
            target = env.get("GITHUB_OUTPUT")
            if target:
                with open(target, "a", encoding="utf-8") as handle:
                    for name, parts in outputs:
                        handle.write(f"{name}_shards={json.dumps(list(range(1, len(parts) + 1)))}\n")
                        handle.write(f"{name}_count={len(parts)}\n")
            for index, shard in enumerate(shards, 1):
                out(f"ELZOO AGGREGATE SHARD {index}/{len(shards)}: {len(shard)} IDs ids={digest(shard)}")
            out(f"ELZOO AGGREGATE PLAN: shards={len(shards)}")
            if has_root_matrix:
                out(f"ELZOO ROOT A PLAN: shards={len(root_shards)}")
            return 0 if all(parts for _name, parts in outputs) else 1
    except (Invalid, OSError) as error:
        print(f"aggregate-shards.py: {error}", file=sys.stderr)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
