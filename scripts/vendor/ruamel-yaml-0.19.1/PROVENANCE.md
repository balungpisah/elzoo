# ruamel.yaml 0.19.1

Source: [upstream release on PyPI](https://pypi.org/project/ruamel.yaml/0.19.1/).
The exact upstream pure-Python wheel, including all its distribution
metadata and license notices, is copied without changes. The wheel is
`py3-none-any`, declares MIT licensing (see `licenses/LICENSE`), supports
Python >=3.9, and describes YAML 1.2. There is no mandatory native-extension
dependency. Optional native extensions are not used. PyPI does not provide
a provenance attestation for this artifact; the hashes pin reviewed bytes,
not authenticated build provenance.

Official artifacts:

- [Wheel](https://files.pythonhosted.org/packages/b8/0c/51f6841f1d84f404f92463fc2b1ba0da357ca1e3db6b7fbda26956c3b82a/ruamel_yaml-0.19.1-py3-none-any.whl):
  SHA-256 `27592957fedf6e0b62f281e96effd28043345e0e66001f97683aa9a40c667c93`.
- [Source distribution](https://files.pythonhosted.org/packages/c7/3b/ebda527b56beb90cb7652cb1c7e4f91f48649fbcd8d2eb2fb6e77cd3329b/ruamel_yaml-0.19.1.tar.gz):
  SHA-256 `53eb66cd27849eff968ebf8f0bf61f46cdac2da1d1f3576dd4ccee9b25c31993`.

The wheel has 39 members: 34 package files and five distribution files.
All wheel RECORD hashes and lengths match (the RECORD row itself has
empty hash/size fields); all package files and the license agree byte for
byte with the source distribution. The expected manifest includes the
RECORD's own size and hash too. The distribution metadata retains the
upstream whitespace verbatim. The repository attributes disable Git
line-ending conversion for the 39 wheel members, including checkouts with
`core.autocrlf=true`. Exact-file whitespace diagnostic exceptions for
METADATA and WHEEL preserve the upstream bytes; the verifier never
normalizes them. The two local records are this document and
`expected-members.json`.

## Independently reproduce the comparison

From the repository root, download the two files linked above to a
temporary directory. Set `wheel` and `sdist` in the following snippet to
their downloaded paths and run it with Python 3.9 or later. It derives
the expected inventory from the artifact, not from the checkout.

```python
import base64
import csv
import hashlib
import json
from pathlib import Path
import tarfile
import zipfile

wheel = Path("ruamel_yaml-0.19.1-py3-none-any.whl")
sdist = Path("ruamel_yaml-0.19.1.tar.gz")
assert hashlib.sha256(wheel.read_bytes()).hexdigest() == (
    "27592957fedf6e0b62f281e96effd28043345e0e66001f97683aa9a40c667c93"
)
assert hashlib.sha256(sdist.read_bytes()).hexdigest() == (
    "53eb66cd27849eff968ebf8f0bf61f46cdac2da1d1f3576dd4ccee9b25c31993"
)
vendor = Path("scripts/vendor")
metadata = "ruamel-yaml-0.19.1"
dist_info = "ruamel_yaml-0.19.1.dist-info/"
record = dist_info + "RECORD"
manifest = []
with zipfile.ZipFile(wheel) as w, tarfile.open(sdist) as s:
    rows = list(csv.reader(w.read(record).decode().splitlines()))
    assert len(rows) == len(w.namelist()) == len(set(w.namelist())) == 39
    assert set(row[0] for row in rows) == set(w.namelist())
    for member, digest, size in rows:
        data = w.read(member)
        sha = hashlib.sha256(data)
        if member == record:
            assert not digest and not size
        else:
            assert digest == "sha256=" + base64.urlsafe_b64encode(
                sha.digest()
            ).decode().rstrip("=")
            assert int(size) == len(data)
        if member.startswith("ruamel/yaml/"):
            destination = member
            source = "ruamel.yaml-0.19.1/" + member[len("ruamel/yaml/"):]
            assert s.extractfile(source).read() == data
        else:
            assert member.startswith(dist_info)
            destination = metadata + "/" + member[len(dist_info):]
            if member == dist_info + "licenses/LICENSE":
                assert s.extractfile("ruamel.yaml-0.19.1/LICENSE").read() == data
        assert (vendor / destination).read_bytes() == data
        manifest.append(dict(member=member, destination=destination,
                             size=len(data), sha256=sha.hexdigest()))
assert sorted(manifest, key=lambda row: row["member"]) == json.loads(
    (vendor / metadata / "expected-members.json").read_text()
)
actual = {p.relative_to(vendor).as_posix() for p in vendor.rglob("*")
          if p.is_file()}
assert actual == {row["destination"] for row in manifest} | {
    metadata + "/expected-members.json", metadata + "/PROVENANCE.md"
}
print("39 pinned wheel members and source-distribution agreement checked")
```

The runtime helper additionally checks the complete tree of regular files
and directories, rejects unexpected entries (including symlinks), and
does so before exposing the vendor path to imports. The reviewed manifest
and helper are the trust anchor. This does not protect against a deliberate
replacement of both the reviewed pin and its checks.

## Offline import contract (ELZ-599 handoff)

Start the public guard under the same selected Python executable with
`-I -S -B` (re-execute with an argument vector, not a shell), preserving
arguments, working directory and exit semantics. Resolve the helper from
the guard's own file, not the working directory, and load the exact file
with `importlib.util.spec_from_file_location`. Call `load_pinned_yaml()`
once; it verifies the complete pin, admits only the interpreter's
standard-library paths and the verified vendor directory, blocks optional
native imports (`_ruamel_yaml` and `_ruamel_yaml_clibz`), and checks the
loaded namespace, module origins, version and pure parser class. It
returns the configured YAML 1.2 safe parser with duplicate keys refused
or raises a failure. The helper refuses non-isolated invocation. Do not
catch a pin failure to choose a different parser. The smoke tests exercise
this same interface before BEAM setup; no runtime download or install.
ELZ-598 does not change the current workflow guard.
