#!/usr/bin/env python3
"""Disposable test services for one worktree on a developer host: `up`, `resume`, `status`, `down`.

Developer host only. This command is never merge evidence: the hosted check (`symbolic-check.yml`) on the exact
pull request head is. It gives each worktree its own services, so that several workers on one host do not share a
database server, and it matches the services of the hosted job `check-root`:

- PostgreSQL: a container from the image and digest that `check-root` pins (read from the workflow at run time),
  with the role `elzoo_test`, the database `elzoo_test` and the extension `vector`, created by the superuser, and
  the fixed application role `elzoo_app` (ELZ-285), which `elzoo_test` may SET ROLE to without inheriting it. The
  server is initialized with `--auth-host=scram-sha-256`, so that no TCP rule lets a role in without its password;
  `up` proves the password as a test does: from this host, through the published port, as the test role.
- S3 test server: the MinIO release that scripts/ci-minio.py pins, the asset for the architecture of the Docker
  server, checked against a pinned size and SHA-256 (fail closed), run in a container of the same pinned image,
  with the bucket and the region of scripts/ci-minio.py.

Both containers sit on one Docker network of their own and publish their port on 127.0.0.1 only, on a free port
that Docker chooses. Names derive from the worktree path; each container, volume and network carries the label of
its worktree, and `down` removes only those. Credentials are random for each worktree, reach the containers as
files (not as container environment), are written only to the Git-ignored file .elzoo-services/env.sh (mode
0600) and are never printed. Load them with `. .elzoo-services/env.sh`.
"""
import argparse
import base64
import contextlib
import datetime
import fcntl
import hashlib
import hmac
import importlib.util
import io
import json
import os
import pathlib
import re
import secrets
import socket
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import time

sys.dont_write_bytecode = True

SCRIPTS = pathlib.Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("ci_minio", SCRIPTS / "ci-minio.py")
ci_minio = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ci_minio)

Stop = ci_minio.Stop

WORKFLOW = pathlib.Path(".github/workflows/symbolic-check.yml")
STATE_DIR = ".elzoo-services"
ENV_FILE = "env.sh"
LABEL = "io.elzoo.worker-services"
LABEL_ID = LABEL + ".id"
LABEL_ROLE = LABEL + ".role"
PG_ROLE = PG_DATABASE = "elzoo_test"
APP_ROLE = "elzoo_app"
# Run as the test role: super, createrole and bypassrls of each role, then SET, USAGE (inherit) and the reverse.
ROLE_CHECK = ("SELECT format('current_user=%s elzoo_test=%s,%s,%s elzoo_app=%s,%s,%s set=%s usage=%s "
              "app_member_of_test=%s', current_user, t.rolsuper, t.rolcreaterole, t.rolbypassrls, a.rolsuper, "
              "a.rolcreaterole, a.rolbypassrls, pg_has_role('elzoo_test', 'elzoo_app', 'SET'), "
              "pg_has_role('elzoo_test', 'elzoo_app', 'USAGE'), pg_has_role('elzoo_app', 'elzoo_test', 'MEMBER')) "
              "FROM pg_roles t, pg_roles a WHERE t.rolname = 'elzoo_test' AND a.rolname = 'elzoo_app'")
ROLE_CHECK_EXPECTED = ("current_user=elzoo_test elzoo_test=f,f,f elzoo_app=f,f,f set=t usage=f "
                       "app_member_of_test=f")
PG_PORT = 5432
S3_PORT = 9000
S3_BINARY = "/opt/elzoo-minio"
PG_READY_SECONDS = 180
PG_CONNECT_SECONDS = 30
LOCK_ATTEMPTS = 3
LOCK_DIR = "locks"                  # below cache_dir(): one lock file for each worktree identity
PG_MESSAGE_LIMIT = 1 << 20          # bytes of one message from the server
SCRAM_ITERATION_LIMIT = 100_000     # PostgreSQL uses 4096
SECRETS_DIR = "/run/elzoo-secrets"
VALUE = re.compile(r"[A-Za-z0-9_.:/@-]+")
ENV_VALUE = re.compile(r"[A-Za-z0-9_.:/@=-]+")

# The MinIO release of scripts/ci-minio.py, one asset per Docker server architecture. The linux-amd64 values are
# those of ci-minio.py. The linux-arm64 values are the GitHub asset digest of the same release, which equals the
# release's own minio.linux-arm64.RELEASE.2025-09-07T16-13-09Z.sha256sum file.
MINIO_VERSION = "RELEASE.2025-09-07T16-13-09Z"
MINIO_ASSETS = {
    "amd64": (f"minio.linux-amd64.{MINIO_VERSION}", ci_minio.SIZE, ci_minio.SHA256),
    "arm64": (f"minio.linux-arm64.{MINIO_VERSION}", 105_251_000,
              "5c83cd2cf151717ba0243f73e1c7802ff36e272b67144bdd7f1f7d684fd6f03d"),
}
MINIO_SERVER_ENV = {"MINIO_BROWSER": "off", "MINIO_CI_CD": "1", "MINIO_UPDATE": "off", "MINIO_API_REQUESTS_MAX": "0"}


# --- process runner -----------------------------------------------------------------------------------------------

def run(argv, input=None, env=None):
    """Run one command: (exit code, stdout text, stderr text). Never raises for a non-zero exit."""
    try:
        done = subprocess.run(argv, input=input, capture_output=True, env=env)
    except FileNotFoundError:
        return 127, "", f"{argv[0]}: not found"
    return done.returncode, done.stdout.decode(errors="replace"), done.stderr.decode(errors="replace")


def must(runner, argv, what, **kw):
    code, out, err = runner(argv, **kw)
    if code != 0:
        first = (err.strip() or out.strip()).splitlines()[:1]
        raise Stop(f"{what} failed (exit {code}{': ' + first[0][:200] if first else ''})")
    return out


# --- identity ----------------------------------------------------------------------------------------------------

def identity(root):
    """(id, name prefix) of a worktree path: the id is a hash of the absolute path, the prefix is readable."""
    root = str(pathlib.Path(root).resolve())
    digest = hashlib.sha256(root.encode()).hexdigest()[:12]
    slug = re.sub(r"[^a-z0-9]+", "-", pathlib.Path(root).name.lower()).strip("-")[:24].strip("-") or "worktree"
    return digest, f"elzoo-ws-{slug}-{digest}"


def names(prefix):
    return {"pg": f"{prefix}-pg", "s3": f"{prefix}-s3", "pg_volume": f"{prefix}-pg-data",
            "s3_volume": f"{prefix}-s3-data", "network": f"{prefix}-net"}


def worktree_root(path, runner=run):
    out = must(runner, ["git", "-C", str(path), "rev-parse", "--show-toplevel"], "git rev-parse")
    return pathlib.Path(out.strip()).resolve()


# --- pins --------------------------------------------------------------------------------------------------------

def postgres_image(workflow_text):
    """The PostgreSQL image of job `check-root`, which must be pinned by digest."""
    match = re.search(r"^  check-root:\n(.*?)(?=^  \S)", workflow_text + "\n  end:\n", re.M | re.S)
    if not match:
        raise Stop("job check-root not found in the workflow")
    images = re.findall(r"^\s+image:\s*(\S+)\s*$", match.group(1), re.M)
    if len(images) != 1:
        raise Stop(f"expected one service image in check-root, found {len(images)}")
    image = images[0]
    if not re.fullmatch(r"[a-z0-9./_-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}", image):
        raise Stop("the check-root image is not pinned by tag and digest")
    return image


def minio_asset(arch):
    if ci_minio.VERSION != MINIO_VERSION:
        raise Stop("scripts/ci-minio.py pins another MinIO release; update MINIO_ASSETS first")
    if arch not in MINIO_ASSETS:
        raise Stop(f"no pinned MinIO asset for Docker server architecture {arch!r}")
    return MINIO_ASSETS[arch]


def cache_dir(env):
    base = env.get("XDG_CACHE_HOME") or str(pathlib.Path(env.get("HOME", "/tmp")) / ".cache")
    return pathlib.Path(base) / "elzoo-worker-services"


def obtain_minio(arch, cache, get=None, sleep=time.sleep, clock=time.monotonic):
    """The verified bytes of the pinned asset: a verified cache entry, else the release download. Fail closed."""
    asset, size, sha = minio_asset(arch)

    def ok(data):
        return len(data) == size and hashlib.sha256(data).hexdigest() == sha

    cached = pathlib.Path(cache) / asset
    if cached.is_file():
        data = cached.read_bytes()
        if ok(data):
            return data, "cache"
        cached.unlink()
    url = f"https://github.com/minio/minio/releases/download/{MINIO_VERSION}/{asset}"
    data = ci_minio.fetch(url, None, get or ci_minio.http_get, sleep, clock, clock() + ci_minio.DOWNLOAD_SECONDS)
    if not ok(data):
        raise Stop(f"{asset}: size or SHA-256 mismatch (expected {size} bytes, sha256 {sha})")
    cached.parent.mkdir(parents=True, exist_ok=True)
    partial = cached.with_name(f".{asset}.{os.getpid()}")
    partial.write_bytes(data)
    partial.replace(cached)
    return data, "download"


# --- environment file ---------------------------------------------------------------------------------------------

BASE_ENV_KEYS = ("ELZOO_TEST_DATABASE_URL", "ELZOO_TEST_APP_ROLE", "ELZOO_TEST_S3_URL", "ELZOO_TEST_S3_BUCKET",
            "ELZOO_TEST_S3_ACCESS_KEY_ID", "ELZOO_TEST_S3_SECRET_ACCESS_KEY", "ELZOO_TEST_S3_REGION",
            "ELZOO_WORKER_SERVICES_ID")

ADMIN_URL_KEY = "ELZOO_TEST_ADMIN_DATABASE_URL"
ENV_KEYS = (*BASE_ENV_KEYS, ADMIN_URL_KEY)


def env_text(values):
    lines = ["# Written by scripts/worker-services.py. Developer host only; never merge evidence.",
             "# Load it with: . .elzoo-services/env.sh"]
    for key in ENV_KEYS:
        value = values[key]
        if not VALUE.fullmatch(value):
            raise Stop(f"refusing to write {key}: unexpected characters")
        lines.append(f"export {key}='{value}'")
    return "\n".join(lines) + "\n"


def read_env(path):
    """The exported values of an env file written by env_text, or {} when it is missing or not ours."""
    try:
        text = pathlib.Path(path).read_text(encoding="utf-8")
    except OSError:
        return {}
    values = dict(re.findall(r"^export ([A-Z0-9_]+)='([^']*)'$", text, re.M))
    return values if all(k in values for k in BASE_ENV_KEYS) else {}


def write_private(path, text):
    path = pathlib.Path(path)
    fd, partial = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.replace(partial, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(partial)
        raise


def database_url(password, port):
    return f"ecto://{PG_ROLE}:{password}@127.0.0.1:{port}/{PG_DATABASE}"


def url_password(url):
    match = re.fullmatch(rf"ecto://{PG_ROLE}:([^@]+)@127\.0\.0\.1:\d+/{PG_DATABASE}", url or "")
    return match.group(1) if match else None


def url_port(url):
    match = re.search(r"@?127\.0\.0\.1:(\d+)(?:/|$)", url or "")
    return int(match.group(1)) if match else None


# --- PostgreSQL client: the test role over TCP with SCRAM-SHA-256 ------------------------------------------------

def _scram_attrs(message):
    """The attributes of a SCRAM message (`a=1,b=2`); Stop on another form."""
    try:
        text = message.decode()
    except UnicodeDecodeError:
        raise Stop("PostgreSQL sent a malformed SCRAM-SHA-256 message") from None
    attrs = {}
    for item in text.split(","):
        key, sep, value = item.partition("=")
        if not sep or not key:
            raise Stop("PostgreSQL sent a malformed SCRAM-SHA-256 message")
        attrs[key] = value
    return attrs


def _scram_base64(value):
    try:
        return base64.b64decode(value, validate=True)
    except ValueError:
        raise Stop("PostgreSQL sent a malformed SCRAM-SHA-256 message") from None


class Scram:
    """The client side of SCRAM-SHA-256 (RFC 5802, RFC 7677) without channel binding, as PostgreSQL uses it."""

    def __init__(self, password, nonce=None, user=""):
        self.password = password.encode()
        self.nonce = nonce or base64.b64encode(secrets.token_bytes(18)).decode()
        self.bare = f"n={user},r={self.nonce}"
        self.verified = False
        self.auth = self.server_key = None

    def client_first(self):
        return ("n,," + self.bare).encode()

    def client_final(self, server_first):
        attrs = _scram_attrs(server_first)
        server_first = server_first.decode()
        if not attrs.get("r", "").startswith(self.nonce) or "s" not in attrs or "i" not in attrs:
            raise Stop("PostgreSQL sent an invalid SCRAM-SHA-256 server-first message")
        if not re.fullmatch(r"[0-9]{1,7}", attrs["i"]) or not 1 <= int(attrs["i"]) <= SCRAM_ITERATION_LIMIT:
            raise Stop(f"PostgreSQL asked for a SCRAM-SHA-256 iteration count outside 1..{SCRAM_ITERATION_LIMIT}")
        salted = hashlib.pbkdf2_hmac("sha256", self.password, _scram_base64(attrs["s"]),
                                     int(attrs["i"]))
        client_key = hmac.new(salted, b"Client Key", hashlib.sha256).digest()
        stored_key = hashlib.sha256(client_key).digest()
        without_proof = f"c=biws,r={attrs['r']}"
        self.auth = f"{self.bare},{server_first},{without_proof}".encode()
        signature = hmac.new(stored_key, self.auth, hashlib.sha256).digest()
        proof = bytes(a ^ b for a, b in zip(client_key, signature))
        self.server_key = hmac.new(salted, b"Server Key", hashlib.sha256).digest()
        return f"{without_proof},p={base64.b64encode(proof).decode()}".encode()

    def check_server_final(self, server_final):
        """The server signature must follow the server-first message and match the password: only a server that
        knows the password (its stored keys) can compute it."""
        if self.server_key is None or self.auth is None:
            raise Stop("PostgreSQL sent the SCRAM-SHA-256 server-final message before the server-first message")
        attrs = _scram_attrs(server_final)
        expected = hmac.new(self.server_key, self.auth, hashlib.sha256).digest()
        if "v" not in attrs or not hmac.compare_digest(_scram_base64(attrs["v"]), expected):
            raise Stop("the PostgreSQL server signature does not match: it does not know the password")
        self.verified = True


def _pg_send(stream, kind, payload):
    stream.write(kind + struct.pack("!I", len(payload) + 4) + payload)
    stream.flush()


def _pg_read(stream):
    head = stream.read(5)
    if len(head) < 5:
        raise ConnectionError("PostgreSQL closed the connection")
    size = struct.unpack("!I", head[1:])[0] - 4
    if not 0 <= size <= PG_MESSAGE_LIMIT:
        raise Stop(f"PostgreSQL sent a message length outside 0..{PG_MESSAGE_LIMIT} bytes")
    body = stream.read(size)
    if len(body) < size:
        raise ConnectionError("PostgreSQL closed the connection")
    return head[:1], body


def _pg_error(payload):
    fields = {item[:1]: item[1:].decode(errors="replace") for item in payload.split(b"\0") if item}
    return f"{fields.get(b'C', '?')} {fields.get(b'M', '')}".strip()


def pg_query(host, port, user, password, database, sql, timeout=10):
    """Run one query as `user` over TCP, as a test client does, and return its rows as text.

    Only SCRAM-SHA-256 is accepted. The role is in only after the server signature, which follows the server-first
    message, matches the password: a server that lets the role in without that signature, or asks for another
    method, fails this check. A wrong password fails it with the server's error. A malformed message, a message
    over PG_MESSAGE_LIMIT bytes or an iteration count over SCRAM_ITERATION_LIMIT stops it."""
    try:
        return _pg_query(host, port, user, password, database, sql, timeout)
    except (ValueError, IndexError, struct.error) as error:     # includes UnicodeDecodeError and binascii.Error
        raise Stop(f"PostgreSQL sent a malformed message ({type(error).__name__})") from error


def _pg_query(host, port, user, password, database, sql, timeout):
    with socket.create_connection((host, port), timeout=timeout) as connection, \
            connection.makefile("rwb") as stream:
        body = struct.pack("!I", 196608) + b"".join(
            key + b"\0" + value.encode() + b"\0" for key, value in ((b"user", user), (b"database", database))) + b"\0"
        stream.write(struct.pack("!I", len(body) + 4) + body)
        stream.flush()
        scram, authenticated, sent, rows = None, False, False, []
        while True:
            kind, payload = _pg_read(stream)
            if kind == b"E":
                raise Stop(f"PostgreSQL refused the test role ({_pg_error(payload)})")
            if kind == b"R":
                code = struct.unpack("!I", payload[:4])[0]
                if code == 10:
                    if b"SCRAM-SHA-256" not in payload[4:].split(b"\0"):
                        raise Stop("PostgreSQL does not offer SCRAM-SHA-256 to the test role")
                    scram = Scram(password)
                    first = scram.client_first()
                    _pg_send(stream, b"p", b"SCRAM-SHA-256\0" + struct.pack("!i", len(first)) + first)
                elif code == 11 and scram:
                    _pg_send(stream, b"p", scram.client_final(payload[4:]))
                elif code == 12 and scram:
                    scram.check_server_final(payload[4:])
                elif code == 0:
                    if not (scram and scram.verified):
                        raise Stop("PostgreSQL let the test role in without SCRAM-SHA-256 password authentication")
                    authenticated = True
                else:
                    raise Stop(f"PostgreSQL asked the test role for authentication method {code}, "
                               "not SCRAM-SHA-256")
            elif kind == b"D":
                count, offset, row = struct.unpack("!H", payload[:2])[0], 2, []
                for _ in range(count):
                    size = struct.unpack("!i", payload[offset:offset + 4])[0]
                    offset += 4
                    if offset + max(size, 0) > len(payload):
                        raise Stop("PostgreSQL sent a malformed data row")
                    row.append(None if size < 0 else payload[offset:offset + size].decode())
                    offset += max(size, 0)
                rows.append(row)
            elif kind == b"Z":
                if not (authenticated and scram and scram.verified):
                    raise Stop("PostgreSQL let the test role in without SCRAM-SHA-256 password authentication")
                if sent:
                    _pg_send(stream, b"X", b"")
                    return rows
                _pg_send(stream, b"Q", sql.encode() + b"\0")
                sent = True


# --- Docker ------------------------------------------------------------------------------------------------------

class Docker:
    def __init__(self, runner=run):
        self.runner = runner

    def arch(self):
        out = must(self.runner, ["docker", "version", "--format", "{{.Server.Arch}}"], "docker version")
        return out.strip()

    def ensure_image(self, image):
        """Pull the image by digest when absent, then check that Docker records exactly that digest."""
        pulled = False
        if self.runner(["docker", "image", "inspect", image])[0] != 0:
            must(self.runner, ["docker", "pull", "--quiet", image], "docker pull")
            pulled = True
        out = must(self.runner, ["docker", "image", "inspect", "--format", "{{json .RepoDigests}}", image],
                   "docker image inspect")
        repository, digest = image.split(":", 1)[0], image.rsplit("@", 1)[1]
        recorded = json.loads(out.strip() or "[]") or []
        if not any(entry.split("@", 1)[0].split("/")[-2:] == repository.split("/")[-2:]
                   and entry.endswith("@" + digest) for entry in recorded):
            raise Stop(f"the local image does not carry the pinned digest {digest}")
        return digest, pulled

    def inspect(self, name):
        code, out, _err = self.runner(["docker", "container", "inspect", name])
        if code != 0:
            return None
        found = json.loads(out)
        return found[0] if found else None

    def containers(self, ident):
        out = must(self.runner, ["docker", "ps", "-a", "--filter", f"label={LABEL_ID}={ident}",
                                 "--format", "{{.Names}}"], "docker ps")
        return sorted(line for line in out.split() if line)

    def volumes(self, ident):
        out = must(self.runner, ["docker", "volume", "ls", "--filter", f"label={LABEL_ID}={ident}",
                                 "--format", "{{.Name}}"], "docker volume ls")
        return sorted(line for line in out.split() if line)

    def all_containers(self):
        out = must(self.runner, ["docker", "ps", "-a", "--filter", f"label={LABEL}=1", "--format",
                                 '{{.Names}}\t{{.Label "' + LABEL_ID + '"}}\t{{.State}}\t{{.Ports}}'], "docker ps")
        return [line for line in out.splitlines() if line]

    def networks(self, ident):
        out = must(self.runner, ["docker", "network", "ls", "--filter", f"label={LABEL_ID}={ident}",
                                 "--format", "{{.Name}}"], "docker network ls")
        return sorted(line for line in out.split() if line)

    def port(self, name, inner):
        out = must(self.runner, ["docker", "port", name, f"{inner}/tcp"], "docker port")
        for line in out.splitlines():
            match = re.fullmatch(r"127\.0\.0\.1:(\d+)", line.strip())
            if match:
                return int(match.group(1))
        raise Stop(f"{name} publishes no 127.0.0.1 port for {inner}")


def labels(ident, role):
    return ["--label", f"{LABEL}=1", "--label", f"{LABEL_ID}={ident}", "--label", f"{LABEL_ROLE}={role}"]


def with_env_file(state, values, body):
    """Run body(path) with a 0600 Docker env file that is deleted afterwards (values never enter argv)."""
    fd, path = tempfile.mkstemp(dir=state, prefix=".docker-env.")
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            for key, value in values.items():
                if not ENV_VALUE.fullmatch(value):
                    raise Stop(f"refusing to pass {key}: unexpected characters")
                handle.write(f"{key}={value}\n")
        return body(path)
    finally:
        with contextlib.suppress(OSError):
            os.unlink(path)


def tar_of(data, name):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w") as archive:
        info = tarfile.TarInfo(name)
        info.size, info.mode, info.mtime = len(data), 0o755, int(time.time())
        archive.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


def secrets_tar(files):
    """A tar of the directory `elzoo-secrets` with one read-only file per value, for `docker cp - NAME:/run`.

    The values reach the container as files, so `docker inspect` does not show them."""
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w") as archive:
        folder = tarfile.TarInfo(os.path.basename(SECRETS_DIR))
        folder.type, folder.mode, folder.mtime = tarfile.DIRTYPE, 0o755, int(time.time())
        archive.addfile(folder)
        for name, value in files.items():
            if not VALUE.fullmatch(value):
                raise Stop(f"refusing to pass {name}: unexpected characters")
            data = value.encode()
            info = tarfile.TarInfo(f"{folder.name}/{name}")
            info.size, info.mode, info.mtime = len(data), 0o444, int(time.time())
            archive.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


# --- services ----------------------------------------------------------------------------------------------------

class Services:
    def __init__(self, root, runner=run, env=None, out=print, sleep=time.sleep, clock=time.monotonic,
                 wait_s3=None, check_s3=None, obtain=None, query=None):
        self.root = pathlib.Path(root)
        self.ident, self.prefix = identity(self.root)
        self.n = names(self.prefix)
        self.runner = runner
        self.docker = Docker(runner)
        self.env = os.environ if env is None else env
        self.out = out
        self.sleep, self.clock = sleep, clock
        self.state = self.root / STATE_DIR
        self.env_path = self.state / ENV_FILE
        # One lock file for each worktree identity, outside the state directory, so that `down` never removes it.
        self.lock_path = cache_dir(self.env) / LOCK_DIR / f"{self.ident}.lock"
        self.wait_s3 = wait_s3 or (lambda base: ci_minio.wait_health(base, sleep, clock))
        self.check_s3 = check_s3 or ci_minio.check_bucket
        self.obtain = obtain or (lambda arch: obtain_minio(arch, cache_dir(self.env), sleep=sleep, clock=clock))
        self.query = query or pg_query

    # -- up

    def up(self):
        started = self.clock()
        try:
            workflow = (self.root / WORKFLOW).read_text(encoding="utf-8")
        except OSError as error:
            raise Stop(f"cannot read {WORKFLOW} ({type(error).__name__})") from error
        image = postgres_image(workflow)
        arch = self.docker.arch()
        minio_asset(arch)
        with self._locked(create=True):
            values = read_env(self.env_path)
            reused = self._reusable(image, values)
            if reused:
                for role in ("pg", "s3"):
                    if not reused[role]["State"]["Running"]:
                        must(self.runner, ["docker", "start", self.n[role]], f"docker start {role}")
            else:
                self._remove_own()
                values = self._create(image, arch)
            values = self._ready(values)
            write_private(self.env_path, env_text(values))
        self.out(f"ELZOO SERVICES up: id={self.ident} mode={'reused' if reused else 'created'} "
                 f"seconds={self.clock() - started:.1f}")
        self.out(f"ELZOO SERVICES env: {STATE_DIR}/{ENV_FILE} (mode 0600, credentials not printed); "
                 f"load it with: . {STATE_DIR}/{ENV_FILE}")
        return 0

    def resume(self):
        started = self.clock()
        try:
            workflow = (self.root / WORKFLOW).read_text(encoding="utf-8")
        except OSError as error:
            raise Stop(f"cannot read {WORKFLOW} ({type(error).__name__})") from error
        image = postgres_image(workflow)
        with self._locked(create=False) as present:
            if not present:
                raise Stop("no worker services state found; run `python3 scripts/worker-services.py up` to create them")
            values = read_env(self.env_path)
            reused = self._reusable(image, values)
            if not reused:
                raise Stop(
                    "existing worker services do not match the current pinned image or configuration; "
                    "volumes were left intact. Preserve any needed data, then run "
                    "`python3 scripts/worker-services.py up` to recreate"
                )
            for role in ("pg", "s3"):
                if not reused[role]["State"]["Running"]:
                    must(self.runner, ["docker", "start", self.n[role]], f"docker start {role}")
            values = self._ready(values)
            write_private(self.env_path, env_text(values))
        self.out(f"ELZOO SERVICES resume: id={self.ident} mode=reused seconds={self.clock() - started:.1f}")
        return 0

    # -- the state directory and its lock

    def _state_stat(self, create):
        """lstat of the state directory (created when asked); refuses a symbolic link or another file type."""
        try:
            found = os.lstat(self.state)
        except FileNotFoundError:
            if not create:
                return None
            with contextlib.suppress(FileExistsError):
                os.mkdir(self.state, 0o700)
            found = os.lstat(self.state)
        if stat.S_ISLNK(found.st_mode):
            raise Stop(f"{STATE_DIR} is a symbolic link; refusing to follow it")
        if not stat.S_ISDIR(found.st_mode):
            raise Stop(f"{STATE_DIR} exists and is not a directory")
        return found

    def _still_same(self, before, handle):
        """True when the state directory (or its absence) and the lock file are still what they were when the
        lock was asked for."""
        try:
            now = os.lstat(self.state)
        except FileNotFoundError:
            now = None
        if before is None or now is None:
            same_directory = before is None and now is None
        else:
            same_directory = (now.st_dev, now.st_ino) == (before.st_dev, before.st_ino) and stat.S_ISDIR(now.st_mode)
        try:
            lock_now = os.lstat(self.lock_path)
        except FileNotFoundError:
            return False
        held = os.fstat(handle.fileno())
        return same_directory and (lock_now.st_dev, lock_now.st_ino) == (held.st_dev, held.st_ino)

    @contextlib.contextmanager
    def _locked(self, create):
        """Hold the lock of this worktree identity. The lock file is outside the state directory and `down` never
        removes it, so `up` and `down` of one worktree never overlap, also when the state directory is absent. A
        `down` that ran while this waited can still have removed or created the state directory; then the lock is
        taken again. Yields False when there is no state directory (down only)."""
        for _attempt in range(LOCK_ATTEMPTS):
            before = self._state_stat(create)
            with lock(self.lock_path) as handle:
                if self._still_same(before, handle):
                    yield before is not None
                    return
        raise Stop(f"{STATE_DIR} was removed or replaced while this command waited for its lock "
                   "(a parallel down?); run the command again")

    def _reusable(self, image, values):
        """The inspected containers when both exist with our labels, the pinned image, our network and known
        credentials."""
        if not values or values.get("ELZOO_WORKER_SERVICES_ID") != self.ident:
            return None
        found = {}
        for role in ("pg", "s3"):
            info = self.docker.inspect(self.n[role])
            if (not info or info["Config"]["Labels"].get(LABEL_ID) != self.ident
                    or info["Config"]["Image"] != image
                    or info.get("HostConfig", {}).get("NetworkMode") != self.n["network"]):
                return None
            found[role] = info
        return found

    def _remove_own(self, errors=None):
        """Remove the containers, the network and the volumes of this worktree. With a list `errors`, a failed step
        is recorded there and the next steps still run; without it, the first failure stops."""
        removed = []
        for listing, argv, what in ((self.docker.containers, ["docker", "rm", "-f", "-v"], "docker rm"),
                                    (self.docker.networks, ["docker", "network", "rm"], "docker network rm"),
                                    (self.docker.volumes, ["docker", "volume", "rm"], "docker volume rm")):
            try:
                for name in listing(self.ident):
                    try:
                        must(self.runner, [*argv, name], f"{what} {name}")
                        removed.append(name)
                    except Stop as error:
                        if errors is None:
                            raise
                        errors.append(str(error))
            except Stop as error:
                if errors is None:
                    raise
                errors.append(str(error))
        return removed

    def _create(self, image, arch):
        digest, pulled = self.docker.ensure_image(image)
        self.out(f"ELZOO SERVICES image: {image} digest={digest} (verified{', pulled' if pulled else ''})")
        superuser, password = secrets.token_hex(16), secrets.token_hex(16)
        access, secret = "elzoo" + secrets.token_hex(8), secrets.token_urlsafe(30)
        for volume, role in ((self.n["pg_volume"], "pg"), (self.n["s3_volume"], "s3")):
            must(self.runner, ["docker", "volume", "create", *labels(self.ident, role), volume], "docker volume create")
        must(self.runner, ["docker", "network", "create", *labels(self.ident, "network"), self.n["network"]],
             "docker network create")

        must_create = lambda argv: lambda path: must(self.runner, argv(path), "docker create")  # noqa: E731
        # No TCP rule without a password (the image's initdb otherwise trusts 127.0.0.1 inside the container).
        # The volume is the image's VOLUME /var/lib/postgresql: PostgreSQL 18 and later images keep the data in
        # /var/lib/postgresql/<major>/docker below it and refuse to start with a mount at /var/lib/postgresql/data.
        with_env_file(self.state, {"POSTGRES_PASSWORD_FILE": f"{SECRETS_DIR}/postgres-password",
                                   "POSTGRES_INITDB_ARGS": "--auth-host=scram-sha-256"}, must_create(lambda path: [
            "docker", "create", "--name", self.n["pg"], *labels(self.ident, "pg"), "--env-file", path,
            "--network", self.n["network"], "--publish", f"127.0.0.1::{PG_PORT}",
            "--volume", f"{self.n['pg_volume']}:/var/lib/postgresql", image]))
        must(self.runner, ["docker", "cp", "-", f"{self.n['pg']}:{os.path.dirname(SECRETS_DIR)}"], "docker cp",
             input=secrets_tar({"postgres-password": superuser}))
        must(self.runner, ["docker", "start", self.n["pg"]], "docker start pg")

        data, source = self.obtain(arch)
        asset, size, sha = minio_asset(arch)
        self.out(f"ELZOO SERVICES minio: {asset} source={source} bytes={size} sha256={sha} (verified)")
        command = (f"MINIO_ROOT_USER=$(cat {SECRETS_DIR}/s3-user) && "
                   f"MINIO_ROOT_PASSWORD=$(cat {SECRETS_DIR}/s3-password) && "
                   "export MINIO_ROOT_USER MINIO_ROOT_PASSWORD && "
                   f"mkdir -p /data/{ci_minio.BUCKET} && exec {S3_BINARY} server /data "
                   f"--address :{S3_PORT} --console-address 127.0.0.1:9001")
        with_env_file(self.state, dict(MINIO_SERVER_ENV), must_create(lambda path: [
            "docker", "create", "--name", self.n["s3"], *labels(self.ident, "s3"), "--env-file", path,
            "--network", self.n["network"], "--publish", f"127.0.0.1::{S3_PORT}",
            "--volume", f"{self.n['s3_volume']}:/data",
            "--mount", "type=tmpfs,destination=/var/lib/postgresql",
            "--entrypoint", "/bin/sh", image, "-c", command]))
        must(self.runner, ["docker", "cp", "-", f"{self.n['s3']}:{os.path.dirname(S3_BINARY)}"], "docker cp",
             input=tar_of(data, os.path.basename(S3_BINARY)))
        must(self.runner, ["docker", "cp", "-", f"{self.n['s3']}:{os.path.dirname(SECRETS_DIR)}"], "docker cp",
             input=secrets_tar({"s3-user": access, "s3-password": secret}))
        must(self.runner, ["docker", "start", self.n["s3"]], "docker start s3")

        self._wait_postgres()
        script = (f"\\set pw '{password}'\n"
                  f"CREATE ROLE {PG_ROLE} LOGIN PASSWORD :'pw';\n"
                  f"CREATE ROLE {APP_ROLE} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS;\n"
                  f"GRANT {APP_ROLE} TO {PG_ROLE} WITH INHERIT FALSE, SET TRUE;\n"
                  f"CREATE DATABASE {PG_DATABASE} OWNER {PG_ROLE};\n"
                  f"\\connect {PG_DATABASE}\n"
                  "CREATE EXTENSION vector;\n")
        must(self.runner, ["docker", "exec", "-i", self.n["pg"], "psql", "-U", "postgres", "-d", "postgres",
                           "-v", "ON_ERROR_STOP=1", "-qAt"], "database setup", input=script.encode())
        return {"ELZOO_TEST_DATABASE_URL": database_url(password, 0), "ELZOO_TEST_APP_ROLE": APP_ROLE,
                "ELZOO_TEST_S3_URL": "",
                "ELZOO_TEST_S3_BUCKET": ci_minio.BUCKET, "ELZOO_TEST_S3_ACCESS_KEY_ID": access,
                "ELZOO_TEST_S3_SECRET_ACCESS_KEY": secret, "ELZOO_TEST_S3_REGION": ci_minio.REGION,
                "ELZOO_WORKER_SERVICES_ID": self.ident}

    def _wait_postgres(self):
        # The image's first start initializes on a Unix socket only; TCP answers after the final start.
        end = self.clock() + PG_READY_SECONDS
        while self.runner(["docker", "exec", self.n["pg"], "pg_isready", "-q", "-h", "127.0.0.1", "-U",
                           "postgres"])[0] != 0:
            if self.clock() >= end:
                raise Stop(f"PostgreSQL did not accept TCP connections in {PG_READY_SECONDS} s")
            self.sleep(1)

    def _ready(self, values):
        """Read the current ports, prove both services as the test clients will use them, return new values."""
        pg_port = self.docker.port(self.n["pg"], PG_PORT)
        s3_port = self.docker.port(self.n["s3"], S3_PORT)
        password = url_password(values["ELZOO_TEST_DATABASE_URL"])
        if not password:
            raise Stop("the database URL of the env file is not one that this command wrote")
        self._wait_postgres()
        # The password file also exists in services started before the admin URL was exported.
        code, admin_password, _ = self.runner(
            ["docker", "exec", self.n["pg"], "cat", f"{SECRETS_DIR}/postgres-password"])
        if code != 0 or not re.fullmatch(r"[0-9a-f]{32}", admin_password):
            raise Stop("could not read the disposable PostgreSQL admin credential")
        query = ("SELECT current_setting('server_version'), current_setting('max_connections'), "
                 "(SELECT extversion FROM pg_extension WHERE extname = 'vector')")
        # As a test connects: from this host, through the published port, as the test role with its password.
        end = self.clock() + PG_CONNECT_SECONDS
        while True:
            try:
                rows = self.query("127.0.0.1", pg_port, PG_ROLE, password, PG_DATABASE, query)
                break
            except Stop as error:
                if "(28P01" not in str(error):
                    raise
                raise Stop(f"{error}; the password in {STATE_DIR}/{ENV_FILE} is not the one of this server. To "
                           f"recover, remove {STATE_DIR}/{ENV_FILE} and run up again (it recreates the services "
                           "of this worktree)") from error
            except OSError as error:
                if self.clock() >= end:
                    raise Stop(f"PostgreSQL is not reachable on 127.0.0.1:{pg_port} "
                               f"({type(error).__name__})") from error
                self.sleep(1)
        version, connections, vector = ((rows[0] if rows else []) + [None, None, None])[:3]
        if not vector:
            raise Stop("the vector extension is missing in the test database")
        self.out(f"ELZOO SERVICES postgres: 127.0.0.1:{pg_port} database={PG_DATABASE} role={PG_ROLE} "
                 f"server_version={version} max_connections={connections} vector={vector}")
        rows = self.query("127.0.0.1", pg_port, PG_ROLE, password, PG_DATABASE, ROLE_CHECK)
        role_check = rows[0][0] if rows and rows[0] else None
        self.out(f"ELZOO ROLE CHECK {role_check}")
        if role_check != ROLE_CHECK_EXPECTED:
            raise Stop(f"the role check of {PG_ROLE} and {APP_ROLE} differs from: {ROLE_CHECK_EXPECTED}")
        base = f"http://127.0.0.1:{s3_port}"
        self.wait_s3(base)
        self.check_s3(base, values["ELZOO_TEST_S3_ACCESS_KEY_ID"], values["ELZOO_TEST_S3_SECRET_ACCESS_KEY"])
        self.out(f"ELZOO SERVICES s3: {base} bucket={ci_minio.BUCKET} region={ci_minio.REGION} "
                 f"version={MINIO_VERSION} signed HEAD of the bucket: HTTP 200")
        return {**values, "ELZOO_TEST_DATABASE_URL": database_url(password, pg_port),
                ADMIN_URL_KEY: f"ecto://postgres:{admin_password}@127.0.0.1:{pg_port}/{PG_DATABASE}",
                "ELZOO_TEST_S3_URL": base}

    # -- status and down

    def status(self):
        healthy, ports = True, {}
        for role in ("pg", "s3"):
            info = self.docker.inspect(self.n[role])
            if not info or info["Config"]["Labels"].get(LABEL_ID) != self.ident:
                self.out(f"{self.n[role]}: absent")
                healthy = False
                continue
            running = info["State"]["Running"]
            port = self.docker.port(self.n[role], PG_PORT if role == "pg" else S3_PORT) if running else None
            ports[role] = port
            self.out(f"{self.n[role]}: {'running' if running else 'stopped'} image={info['Config']['Image']} "
                     f"image_id={info.get('Image', '')} port={'127.0.0.1:' + str(port) if port else '-'}")
            healthy = healthy and running
        values = read_env(self.env_path)
        self.out(f"{STATE_DIR}/{ENV_FILE}: {'present' if values else 'absent'}")
        for role, key, name in (("pg", "ELZOO_TEST_DATABASE_URL", "pg"),
                                ("pg", ADMIN_URL_KEY, "pg admin"),
                                ("s3", "ELZOO_TEST_S3_URL", "s3")):
            written = url_port(values.get(key))
            if values and ports.get(role) and written != ports[role]:
                self.out(f"{STATE_DIR}/{ENV_FILE}: {name} port {written} differs from the port that Docker "
                         f"publishes now ({ports[role]}); run up to rewrite the file")
                healthy = False
        self.out(f"network: {' '.join(self.docker.networks(self.ident)) or '-'}")
        self.out(f"volumes: {' '.join(self.docker.volumes(self.ident)) or '-'}")
        return 0 if healthy and values else 1

    def down(self):
        """Remove what `up` made. A failed step does not stop the others; each failure is reported, then exit 1."""
        errors = []
        with self._locked(create=False) as present:
            removed = self._down(present, errors)
        self.out(f"ELZOO SERVICES down: id={self.ident} removed={' '.join(removed) or 'nothing'}")
        for error in errors:
            self.out(f"ELZOO SERVICES down failed: {error}")
        return 1 if errors else 0

    def _down(self, present, errors):
        removed = self._remove_own(errors)
        if present:
            for child in self.state.iterdir():
                if child.name in (ENV_FILE, "lock") or child.name.startswith((".docker-env.", f".{ENV_FILE}.")):
                    child.unlink()
                    removed.append(f"{STATE_DIR}/{child.name}")
            with contextlib.suppress(OSError):
                self.state.rmdir()
        return removed


@contextlib.contextmanager
def lock(path):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield handle
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


# --- command line ------------------------------------------------------------------------------------------------

HELP_EPILOG = """\
Developer host only: these services are never merge evidence. The hosted check on the exact pull request head is.
After `up`, load the connection variables with:  . .elzoo-services/env.sh
Before `git worktree remove`, run `down` in the worktree (or `down --worktree PATH` from another checkout).
"""


def main(argv=None, runner=run, out=print, env=None):
    parser = argparse.ArgumentParser(
        prog="worker-services.py", description=__doc__.split("\n\n")[0], epilog=HELP_EPILOG,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("up", "resume", "status", "down", "list"),
                        help="up: start or reuse; resume: restart existing services without recreating volumes; "
                             "status: this worktree; down: remove this worktree's services; "
                             "list: every worker-services container on this host")
    parser.add_argument("--worktree", default=".", help="worktree path (default: the current one)")
    args = parser.parse_args(argv)
    try:
        if args.command == "list":
            for line in Docker(runner).all_containers():
                out(line)
            return 0
        if args.command == "down":
            # down also works for a path that is no longer a worktree: the identity is a hash of the path. An
            # existing path must be the top level of a worktree; it never resolves to an enclosing checkout.
            path = pathlib.Path(args.worktree).resolve()
            root = path
            if os.path.lexists(path) and worktree_root(path, runner) != path:
                raise Stop("--worktree names a path inside a worktree, not its top level; nothing removed")
        else:
            root = worktree_root(args.worktree, runner)
        services = Services(root, runner=runner, env=env, out=out)
        if args.command == "up":
            return services.up()
        if args.command == "resume":
            return services.resume()
        return services.status() if args.command == "status" else services.down()
    except Stop as error:
        out(f"ELZOO SERVICES {args.command} failed: {error}")
        return 1
    except OSError as error:
        out(f"ELZOO SERVICES {args.command} failed: {type(error).__name__}: {error.strerror or error}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
