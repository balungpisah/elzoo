"""Verify the reviewed YAML pin before loading its safe pure-Python parser."""
import sys

if not (sys.flags.isolated and sys.flags.no_site and sys.flags.dont_write_bytecode):
    raise RuntimeError("YAML pin requires Python -I -S -B")

import hashlib
import json
from pathlib import Path
import re
import stat
import sysconfig

VENDOR = Path(__file__).absolute().parent / "vendor"
METADATA = "ruamel-yaml-0.19.1"
DIST_INFO = "ruamel_yaml-0.19.1.dist-info"
MANIFEST_RECORD = f"{METADATA}/expected-members.json"
MANIFEST_SIZE = 7696
MANIFEST_SHA256 = "52cd2c955f9123971967291ccd12729df4327091242ada0975a650644aedc148"
RECORDS = {MANIFEST_RECORD, f"{METADATA}/PROVENANCE.md"}
NATIVE = {"_ruamel_yaml", "_ruamel_yaml_clibz"}


def require(condition, reason):
    if not condition:
        raise RuntimeError(f"YAML pin refused: {reason}")


def regular(path):
    return stat.S_ISREG(path.lstat().st_mode)


def directory(path):
    return stat.S_ISDIR(path.lstat().st_mode)


def verify_inventory():
    # lstat each directory before following any of its children.
    require(directory(VENDOR.parent) and directory(VENDOR), "vendor directory")
    require(directory(VENDOR / METADATA), "metadata directory")
    manifest = VENDOR / MANIFEST_RECORD
    require(regular(manifest), "manifest must be a regular file")
    manifest_bytes = manifest.read_bytes()
    require(
        (len(manifest_bytes), hashlib.sha256(manifest_bytes).hexdigest())
        == (MANIFEST_SIZE, MANIFEST_SHA256),
        "manifest digest mismatch",
    )
    entries = json.loads(manifest_bytes.decode("utf-8"))
    require(isinstance(entries, list) and len(entries) == 39, "manifest count")
    members, expected = set(), {}
    for entry in entries:
        require(isinstance(entry, dict) and set(entry) == {"member", "destination", "size", "sha256"},
                "manifest entry fields")
        member, destination, size, digest = (
            entry["member"], entry["destination"], entry["size"], entry["sha256"]
        )
        require(isinstance(member, str) and re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+", member)
                and not {".", ".."}.intersection(member.split("/")), "member path")
        if member.startswith("ruamel/yaml/"):
            mapped = member
        else:
            require(member.startswith(DIST_INFO + "/"), "member prefix")
            mapped = METADATA + member[len(DIST_INFO):]
        require(destination == mapped and member not in members and destination not in expected
                and destination not in RECORDS, "member mapping or duplicate")
        require(type(size) is int and size >= 0 and isinstance(digest, str)
                and re.fullmatch(r"[0-9a-f]{64}", digest), "member size or digest")
        members.add(member)
        expected[destination] = (size, digest)

    require(sum(name.startswith("ruamel/yaml/") for name in expected) == 34,
            "package member count")
    require({name for name in expected if name.startswith(METADATA + "/")} ==
            {f"{METADATA}/{name}" for name in ("METADATA", "WHEEL", "RECORD", "top_level.txt", "licenses/LICENSE")},
            "distribution metadata inventory")
    files = set(expected) | RECORDS
    directories = {str(parent) for name in files for parent in Path(name).parents
                   if parent != Path(".")}

    def visit(path):
        for child in path.iterdir():
            name = child.relative_to(VENDOR).as_posix()
            if name in directories:
                require(directory(child), f"non-directory entry: {name}")
                visit(child)
            else:
                require(name in files and regular(child), f"unexpected or nonregular entry: {name}")
                if name in expected:
                    data = child.read_bytes()
                    require((len(data), hashlib.sha256(data).hexdigest()) == expected[name],
                            f"member mismatch: {name}")
                elif name == MANIFEST_RECORD:
                    data = child.read_bytes()
                    require((len(data), hashlib.sha256(data).hexdigest()) == (MANIFEST_SIZE, MANIFEST_SHA256),
                            f"manifest digest mismatch: {name}")
                files.remove(name)

    visit(VENDOR)
    require(not files, f"missing members: {sorted(files)}")
    return {VENDOR / name for name in expected}


def check_search_path():
    # The interpreter supplies these locations, not the checkout or environment.
    stdlib = Path(sysconfig.get_path("stdlib"))
    platstdlib = Path(sysconfig.get_path("platstdlib"))
    archive = Path(sys.base_prefix) / sys.platlibdir / f"python{sys.version_info.major}{sys.version_info.minor}.zip"
    allowed = {stdlib, platstdlib, platstdlib / "lib-dynload", archive}
    destshared = sysconfig.get_config_var("DESTSHARED")
    if destshared:
        allowed.add(Path(destshared))
    require(all(path and Path(path).is_absolute() and Path(path).resolve() in
                {entry.resolve() for entry in allowed} for path in sys.path),
            "non-standard-library search path")


def parser_module(name):
    return name == "ruamel" or name.startswith("ruamel.") or name in NATIVE


class NoNativeParser:
    def find_spec(self, fullname, path=None, target=None):
        if fullname in NATIVE:
            raise ModuleNotFoundError(f"disabled optional YAML extension: {fullname}", name=fullname)
        return None


def load_pinned_yaml():
    """Return the verified YAML 1.2 safe parser, or raise (no fallback)."""
    require(sys.flags.isolated and sys.flags.no_site and sys.flags.dont_write_bytecode,
            "Python -I -S -B required")
    check_search_path()
    require(not any(parser_module(name) for name in sys.modules), "preloaded parser module")
    verified = verify_inventory()
    sys.meta_path.insert(0, NoNativeParser())
    sys.path.append(str(VENDOR))
    import ruamel
    import ruamel.yaml
    from ruamel.yaml.parser import Parser

    require(list(ruamel.__path__) == [str(VENDOR / "ruamel")] and
            ruamel.__spec__.origin is None, "namespace origin")
    require(list(ruamel.yaml.__path__) == [str(VENDOR / "ruamel/yaml")], "package path")
    require(ruamel.yaml.__version__ == "0.19.1", "version")
    parser = ruamel.yaml.YAML(typ="safe", pure=True)
    parser.version = (1, 2)
    parser.allow_duplicate_keys = False
    require(parser.Parser is Parser and type(parser.parser) is Parser, "pure parser class")
    for name, module in tuple(sys.modules.items()):
        if name in NATIVE:
            raise RuntimeError("YAML pin refused: optional native extension loaded")
        if parser_module(name) and name != "ruamel":
            require(module is not None and Path(module.__spec__.origin) in verified
                    and Path(module.__file__) in verified, f"module origin: {name}")
    return parser
