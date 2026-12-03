#!/usr/bin/env python3
"""ELZ-542: the partition of the ready Piece IDs into aggregate shards. One rule, two readers.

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
                                       $GITHUB_OUTPUT and prints ELZOO AGGREGATE PLAN: shards=<K>
  aggregate-shards.py list [<root>]    prints {"shards": [[...], ...], "digests": [...]} as JSON
"""
import hashlib
import json
import os
import sys
from pathlib import Path

sys.dont_write_bytecode = True

CATALOGUE = "registry/catalogue.json"
CONSTANTS = "test/support/aggregate_shards.json"


class Invalid(Exception):
    """The partition cannot be computed: malformed input or a constant that the rule refuses."""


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
    if not isinstance(constants, dict) or set(constants) != {"shard_size", "heavy"}:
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
    try:
        catalogue, constants = json.loads(catalogue_bytes), json.loads(constants_bytes)
    except (ValueError, TypeError) as error:
        raise Invalid(f"unreadable JSON: {error}") from error
    return partition(ready_ids(catalogue), constants)


def shards_at(root):
    root = Path(root)
    return shards_from_bytes((root / CATALOGUE).read_bytes(), (root / CONSTANTS).read_bytes())


def main(argv, env=None, out=print):
    env = os.environ if env is None else env
    try:
        if argv == ["github"]:
            shards = shards_at(".")
            count = len(shards)
            target = env.get("GITHUB_OUTPUT")
            if target:
                with open(target, "a", encoding="utf-8") as handle:
                    handle.write(f"aggregate_shards={json.dumps(list(range(1, count + 1)))}\n")
                    handle.write(f"aggregate_count={count}\n")
            for index, shard in enumerate(shards, 1):
                out(f"ELZOO AGGREGATE SHARD {index}/{count}: {len(shard)} IDs ids={digest(shard)}")
            out(f"ELZOO AGGREGATE PLAN: shards={count}")
            return 0 if count > 0 else 1
        if argv[:1] == ["list"] and len(argv) <= 2:
            shards = shards_at(argv[1] if len(argv) == 2 else ".")
            out(json.dumps({"shards": shards, "digests": [digest(s) for s in shards]}))
            return 0
    except (Invalid, OSError) as error:
        print(f"aggregate-shards.py: {error}", file=sys.stderr)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
