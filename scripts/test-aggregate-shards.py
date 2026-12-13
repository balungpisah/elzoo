#!/usr/bin/env python3
"""ELZ-542 controls for scripts/aggregate-shards.py: the partition rule, its refusals and its two commands.

The Elixir reader of the same rule (`Elzoo.CheckSelection.aggregate_shards/1`) is compared with this script, ID for
ID, by test/check_selection_test.exs.
"""
import hashlib
import importlib.util
import json
import pathlib
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("aggregate_shards", ROOT / "scripts" / "aggregate-shards.py")
shards = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shards)


def ids(n):
    return [f"family/p{i:03d}" for i in range(1, n + 1)]


def catalogue(ready, other=()):
    rows = [{"id": i, "status": "ready", "manifest": f"pieces/{i}/piece.json"} for i in ready]
    rows += [{"id": i, "status": "planned"} for i in other]
    return {"entries": rows}


class Rule(unittest.TestCase):
    def test_every_id_once_heavy_alone_and_k_follows_the_rule(self):
        for count, n in ((0, 0), (1, 1), (40, 1), (41, 2), (153, 4)):
            ready = ids(count) + ["heavy/one", "heavy/two"]
            result = shards.partition(ready, {"shard_size": 40, "heavy": ["heavy/two", "heavy/one"]})
            self.assertEqual(len(result), 2 + n, count)
            self.assertEqual(result[:2], [["heavy/two"], ["heavy/one"]])
            flat = [i for shard in result for i in shard]
            self.assertEqual(sorted(flat), sorted(ready))
            self.assertEqual(len(flat), len(set(flat)))
            for shard in result:
                self.assertEqual(shard, sorted(shard))
                self.assertTrue(shard)
            for index, item in enumerate(ids(count)):
                self.assertIn(item, result[2 + index % n])

    def test_the_repository_partition_holds_every_ready_id_once(self):
        result = shards.shards_at(ROOT)
        ready = shards.ready_ids(json.loads((ROOT / "registry/catalogue.json").read_text()))
        flat = [i for shard in result for i in shard]
        self.assertEqual(sorted(flat), ready)
        self.assertEqual(len(flat), len(set(flat)))
        constants = json.loads((ROOT / "test/support/aggregate_shards.json").read_text())
        for heavy in constants["heavy"]:
            self.assertIn([heavy], result)

    def test_only_ready_rows_count(self):
        self.assertEqual(shards.ready_ids(catalogue(["b/b", "a/a"], other=["c/c"])), ["a/a", "b/b"])

    def test_refusals(self):
        ready = ids(5)
        cases = [
            ({"shard_size": 2, "heavy": ["family/p999"]}, "heavy ID that is not ready: family/p999"),
            ({"shard_size": 2, "heavy": ["family/p001", "family/p001"]}, "duplicate heavy entry: family/p001"),
            ({"shard_size": 40}, "exactly shard_size and heavy"),
            ({"shard_size": 40, "heavy": [], "extra": 1}, "exactly shard_size and heavy"),
            ({"shard_size": 40, "heavy": "family/p001"}, "heavy must be a list"),
        ]
        for size in (0, -1, "40", 1.5, None, True):
            cases.append(({"shard_size": size, "heavy": []}, "shard_size must be a positive integer"))
        for constants, message in cases:
            with self.assertRaises(shards.Invalid, msg=repr(constants)) as raised:
                shards.partition(ready, constants)
            self.assertIn(message, str(raised.exception))
        for bad in ({"entries": "x"}, {"entries": [{"status": "ready"}]},
                    {"entries": [{"id": "a/a", "status": "ready"}, {"id": "a/a", "status": "ready"}]}):
            with self.assertRaises(shards.Invalid):
                shards.ready_ids(bad)

    def test_root_partition_matches_mix_and_the_fixed_root_b_exclusions(self):
        source = (ROOT / "lib/elzoo/check_selection.ex").read_text()
        configured = source.split("@root_b_tests ~w(", 1)[1].split(")", 1)[0].split()
        self.assertEqual(set(configured), shards.ROOT_B_TESTS)
        paths = [
            "pieces/a/a/test/one_test.exs", "pieces/a/a/test/two_test.exs",
            "pieces/b/b/other_test.exs", "pieces/c/c/test/real_test.exs",
            "pieces/d/d/test/deep/d_test.exs", "pieces/e/e/test/e_test.exs",
            "pieces/a/a/examples/e_test.exs", "pieces/ignored/example/examples/nested/e_test.exs",
            "pieces/ignored/helper/test_helper.exs", "pieces/ignored/source/case.ex",
            "pieces/assembly/run-engine/test/elzoo/run_engine_test.exs", "test/outside_test.exs",
        ]
        constants = json.dumps({"shard_size": 2, "heavy": [], "root_shard_size": 2, "root_heavy": ["c/c"]})
        result = shards.root_shards_from_paths(paths, constants)
        self.assertEqual([["pieces/c/c"], ["pieces/a/a", "pieces/d/d"], ["pieces/b/b", "pieces/e/e"]], result)
        self.assertEqual(hashlib.sha256(b"pieces/a/a\npieces/d/d").hexdigest(), shards.digest(result[1]))

    def test_dot_prefixed_paths_do_not_contribute_to_root_a(self):
        constants = json.dumps({"shard_size": 2, "heavy": [], "root_shard_size": 1, "root_heavy": []})
        files = [
            "pieces/core/visible/test/spec_test.exs",
            "pieces/core/hidden-directory/.scratch/spec_test.exs",
            "pieces/core/hidden-file/test/.spec_test.exs",
            "pieces/.hidden-family/any/test/spec_test.exs",
            "pieces/core/.hidden-piece/test/spec_test.exs",
        ]
        self.assertEqual([["pieces/core/visible"]], shards.root_shards_from_paths(files, constants))

    def test_root_constants_refuse_partial_and_invalid_pairs(self):
        aggregate = {"shard_size": 2, "heavy": []}
        self.assertEqual(shards.FIXED_ROOT, shards.constants_shape(json.dumps(aggregate)))
        self.assertEqual(shards.MATRIX_ROOT,
                         shards.constants_shape(json.dumps(aggregate | {"root_shard_size": 1, "root_heavy": []})))
        for constants in (None, "[]", json.dumps({"shard_size": 2})):
            with self.assertRaises(shards.Invalid):
                shards.constants_shape(constants)
        for root in ({"root_shard_size": 1}, {"root_heavy": []}):
            with self.assertRaises(shards.Invalid):
                shards.constants_shape(json.dumps(aggregate | root))
        for size, heavy in ((0, []), (1, ["a/a", "a/a"]), (1, ["missing/id"])):
            with self.assertRaises(shards.Invalid):
                shards.root_shards_from_paths(["pieces/a/a/test/a_test.exs"],
                                              json.dumps(aggregate | {"root_shard_size": size, "root_heavy": heavy}))

    def test_digest(self):
        self.assertEqual(shards.digest(["a/a", "b/b"]), hashlib.sha256(b"a/a\nb/b").hexdigest())


class Commands(unittest.TestCase):
    def tree(self, ready, constants):
        root = pathlib.Path(tempfile.mkdtemp())
        (root / "registry").mkdir()
        (root / "test/support").mkdir(parents=True)
        (root / "registry/catalogue.json").write_text(json.dumps(catalogue(ready)))
        (root / "test/support/aggregate_shards.json").write_text(json.dumps(constants))
        return root

    def test_list_prints_shards_and_digests(self):
        root = self.tree(ids(3) + ["h/h"], {"shard_size": 2, "heavy": ["h/h"]})
        lines = []
        self.assertEqual(shards.main(["list", str(root)], out=lines.append), 0)
        data = json.loads(lines[0])
        self.assertEqual(data["shards"], [["h/h"], ["family/p001", "family/p003"], ["family/p002"]])
        self.assertEqual(data["digests"], [shards.digest(s) for s in data["shards"]])

    def test_github_writes_the_matrix_and_the_plan_line(self):
        root = self.tree(ids(3) + ["h/h"], {"shard_size": 2, "heavy": ["h/h"]})
        output = root / "github_output"
        lines = []
        import os
        cwd = os.getcwd()
        os.chdir(root)
        try:
            self.assertEqual(shards.main(["github"], env={"GITHUB_OUTPUT": str(output)}, out=lines.append), 0)
        finally:
            os.chdir(cwd)
        self.assertEqual(output.read_text(), "aggregate_shards=[1, 2, 3]\naggregate_count=3\n")
        self.assertEqual(lines[-1], "ELZOO AGGREGATE PLAN: shards=3")
        self.assertEqual(lines[0], f"ELZOO AGGREGATE SHARD 1/3: 1 IDs ids={shards.digest(['h/h'])}")

    def test_github_writes_both_matrices_and_one_count_per_part(self):
        import os

        root = self.tree(ids(3), {"shard_size": 2, "heavy": [], "root_shard_size": 1, "root_heavy": []})
        for name in ("a/a", "b/b", "c/c"):
            test = root / f"pieces/{name}/test/visible_test.exs"
            test.parent.mkdir(parents=True)
            test.touch()
        output = root / "github_output"
        lines = []
        cwd = os.getcwd()
        os.chdir(root)
        try:
            self.assertEqual(shards.main(["github"], env={"GITHUB_OUTPUT": str(output)}, out=lines.append), 0)
        finally:
            os.chdir(cwd)
        self.assertEqual(output.read_text(), "aggregate_shards=[1, 2]\naggregate_count=2\n"
                                            "root_shards=[1, 2, 3]\nroot_count=3\n")
        self.assertEqual(lines.count("ELZOO AGGREGATE PLAN: shards=2"), 1)
        self.assertEqual(lines.count("ELZOO ROOT A PLAN: shards=3"), 1)

    def test_github_refuses_bad_constants_and_an_empty_partition(self):
        import os
        for constants, ready in (({"shard_size": 0, "heavy": []}, ids(3)), ({"shard_size": 2, "heavy": []}, [])):
            root = self.tree(ready, constants)
            cwd = os.getcwd()
            os.chdir(root)
            try:
                self.assertEqual(shards.main(["github"], env={}, out=lambda _line: None), 1)
            finally:
                os.chdir(cwd)

    def test_usage(self):
        self.assertEqual(shards.main(["bogus"], env={}), 2)


if __name__ == "__main__":
    unittest.main(verbosity=1)
