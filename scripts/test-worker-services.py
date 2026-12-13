#!/usr/bin/env python3
"""Controls for scripts/worker-services.py: a stateful fake Docker and Git, no Docker, no network, no Mix."""
import base64
import contextlib
import hashlib
import hmac
import importlib.util
import io
import json
import os
import pathlib
import re
import shutil
import socket
import stat
import struct
import sys
import tarfile
import tempfile
import threading
import unittest
from urllib.parse import urlsplit

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("worker_services", ROOT / "scripts" / "worker-services.py")
ws = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ws)

IMAGE = ("pgvector/pgvector:0.8.7-pg19-trixie@sha256:"
         "ace863afa68a13560603dc7366fad0adb4f5ddd0a21c8f06418195f32e03fa08")
DIGEST = IMAGE.rsplit("@", 1)[1]
BINARY = b"\x7fELF fake minio\n" * 64


class FakeDocker:
    """Interprets the docker and git command lines that the script runs, and keeps their state."""

    def __init__(self, arch="arm64", vector="0.8.7", repo_digests=None):
        self.arch = arch
        self.vector = vector
        self.repo_digests = repo_digests if repo_digests is not None else [f"pgvector/pgvector@{DIGEST}"]
        self.images = set()
        self.containers = {}
        self.volumes = {}
        self.networks = {}
        self.calls = []
        self.queries = []
        self.next_port = 41000
        self.role_check = ws.ROLE_CHECK_EXPECTED
        self.toplevel = None
        self.fail = {}

    def pg_query(self, host, port, user, password, database, sql):
        """The test role over TCP: refused unless the password is the one that the setup script gave the role."""
        self.queries.append((host, port, user, database))
        found = [c for c in self.containers.values() if c.get("running") and c.get("port") == port]
        if not found or host != "127.0.0.1":
            raise ConnectionRefusedError(61, "Connection refused")
        if user != "elzoo_test" or password != found[0].get("role_password"):
            raise ws.Stop('PostgreSQL refused the test role (28P01 password authentication failed for user '
                          '"elzoo_test")')
        if sql == ws.ROLE_CHECK:
            return [[self.role_check]]
        return [["16.15", "100", self.vector or None]]

    def add_foreign(self, name, labels=None, running=True):
        self.containers[name] = {"labels": labels or {}, "image": "postgres:18", "running": running, "ports": {}}

    def __call__(self, argv, input=None, env=None):
        self.calls.append({"argv": list(argv), "input": input, "env": dict(env) if env else None})
        key = tuple(argv[:2])
        if key in self.fail:
            return self.fail[key]
        if argv[0] == "git":
            if "rev-parse" in argv:
                return 0, (self.toplevel or argv[2]) + "\n", ""
        command = argv[1]
        if command == "version":
            return 0, self.arch + "\n", ""
        if command == "pull":
            self.images.add(argv[-1])
            return 0, "", ""
        if command == "image":
            if argv[-1] not in self.images:
                return 1, "", "No such image"
            if "--format" in argv:
                return 0, json.dumps(self.repo_digests) + "\n", ""
            return 0, "[]", ""
        if command == "container":
            c = self.containers.get(argv[-1])
            if not c:
                return 1, "[]", "No such container"
            return 0, json.dumps([{"Config": {"Labels": c["labels"], "Image": c["image"]},
                                   "State": {"Running": c["running"]}, "Image": DIGEST,
                                   "HostConfig": {"NetworkMode": c.get("network", "default")}}]), ""
        if command == "ps":
            k, v = argv[argv.index("--filter") + 1][len("label="):].split("=", 1)
            found = [n for n, c in self.containers.items() if c["labels"].get(k) == v]
            return 0, "".join(n + "\n" for n in found), ""
        if command == "volume":
            sub = argv[2]
            if sub == "ls":
                k, v = argv[argv.index("--filter") + 1][len("label="):].split("=", 1)
                return 0, "".join(n + "\n" for n, l in self.volumes.items() if l.get(k) == v), ""
            if sub == "create":
                self.volumes[argv[-1]] = self.labels(argv)
                return 0, argv[-1] + "\n", ""
            if sub == "rm":
                del self.volumes[argv[-1]]
                return 0, "", ""
        if command == "network":
            sub = argv[2]
            if sub == "ls":
                k, v = argv[argv.index("--filter") + 1][len("label="):].split("=", 1)
                return 0, "".join(n + "\n" for n, l in self.networks.items() if l.get(k) == v), ""
            if sub == "create":
                self.networks[argv[-1]] = self.labels(argv)
                return 0, "", ""
            if sub == "rm":
                if any(c.get("network") == argv[-1] for c in self.containers.values()):
                    return 1, "", "network has active endpoints"
                del self.networks[argv[-1]]
                return 0, "", ""
        if command == "create":
            name = argv[argv.index("--name") + 1]
            publish = argv[argv.index("--publish") + 1]
            env_file = pathlib.Path(argv[argv.index("--env-file") + 1])
            image = IMAGE if IMAGE in argv else None
            network = argv[argv.index("--network") + 1] if "--network" in argv else "default"
            if network != "default" and network not in self.networks:
                return 1, "", "network not found"
            self.containers[name] = {"labels": self.labels(argv), "image": image, "running": False,
                                     "publish": publish, "env": env_file.read_text(), "network": network,
                                     "env_mode": stat.S_IMODE(env_file.stat().st_mode), "argv": list(argv)}
            return 0, "", ""
        if command == "start":
            c = self.containers[argv[-1]]
            if not c["running"]:
                c["running"] = True
                self.next_port += 1
                c["port"] = self.next_port
            return 0, "", ""
        if command == "rm":
            del self.containers[argv[-1]]
            return 0, "", ""
        if command == "cp":
            name, destination = argv[-1].split(":", 1)
            self.containers[name]["copied" if destination == "/opt" else "secrets"] = input
            return 0, "", ""
        if command == "port":
            c = self.containers[argv[2]]
            if not c["running"]:
                return 1, "", "not running"
            return 0, f"127.0.0.1:{c['port']}\n", ""
        if command == "exec":
            if argv[-2:] == ["cat", f"{ws.SECRETS_DIR}/postgres-password"]:
                with tarfile.open(fileobj=io.BytesIO(self.containers[argv[2]]["secrets"])) as archive:
                    return 0, archive.extractfile("elzoo-secrets/postgres-password").read().decode(), ""
            if "pg_isready" in argv:
                return 0, "", ""
            if input:
                match = re.search(r"\\set pw '([^']+)'", input.decode())
                if match:
                    self.containers[argv[argv.index("-i") + 1]]["role_password"] = match.group(1)
            return 0, "", ""
        raise AssertionError(f"unexpected command {argv}")

    @staticmethod
    def labels(argv):
        return dict(argv[i + 1].split("=", 1) for i, a in enumerate(argv) if a == "--label")

    def argv_of(self, *prefix):
        return [c["argv"] for c in self.calls if tuple(c["argv"][:len(prefix)]) == prefix]


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class ServicesCase(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp(prefix="elzoo-ws-test-")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.docker = FakeDocker()
        self.lines = []
        self.s3_checks = []

    def worktree(self, name="elzoo-ELZ-123"):
        root = self.tmp / name
        (root / ".github" / "workflows").mkdir(parents=True)
        shutil.copy(ROOT / ws.WORKFLOW, root / ws.WORKFLOW)
        return root

    def services(self, root, runner=None, **kw):
        clock = Clock()
        return ws.Services(root, runner=runner or self.docker, env={"HOME": str(self.tmp)}, out=self.lines.append,
                           sleep=clock.sleep, clock=clock, wait_s3=lambda base: None,
                           check_s3=lambda base, a, s: self.s3_checks.append((base, a, s)),
                           obtain=lambda arch: (BINARY, "cache"), query=self.docker.pg_query, **kw)

    @staticmethod
    def secret_files(container):
        with tarfile.open(fileobj=io.BytesIO(container["secrets"])) as archive:
            return {m.name: archive.extractfile(m).read().decode() for m in archive.getmembers() if m.isfile()}

    def secrets_of(self, root):
        values = ws.read_env(root / ws.STATE_DIR / ws.ENV_FILE)
        return [ws.url_password(values["ELZOO_TEST_DATABASE_URL"]), urlsplit(values[ws.ADMIN_URL_KEY]).password,
                values["ELZOO_TEST_S3_ACCESS_KEY_ID"],
                values["ELZOO_TEST_S3_SECRET_ACCESS_KEY"]]


class IdentityAndPins(unittest.TestCase):
    def test_identity_is_stable_distinct_and_a_valid_docker_name(self):
        a1, p1 = ws.identity("/w/elzoo-ELZ-123")
        a2, p2 = ws.identity("/w/elzoo-ELZ-123")
        b, q = ws.identity("/other/elzoo-ELZ-123")
        self.assertEqual((a1, p1), (a2, p2))
        self.assertNotEqual(a1, b)
        self.assertNotEqual(p1, q)
        self.assertRegex(p1, r"^elzoo-ws-elzoo-elz-123-[0-9a-f]{12}$")
        for name in ws.names(p1).values():
            self.assertRegex(name, r"^[a-z0-9][a-z0-9_.-]+$")

    def test_the_postgres_image_is_the_check_root_pin_of_the_workflow(self):
        text = (ROOT / ws.WORKFLOW).read_text()
        self.assertEqual(IMAGE, ws.postgres_image(text))

    def test_an_unpinned_missing_or_ambiguous_image_fails_closed(self):
        job = "jobs:\n  check-root:\n    services:\n      postgres:\n        image: {}\n  check-next:\n    x: 1\n"
        for text in (job.format("pgvector/pgvector:0.8.7-pg19-trixie"),
                     job.format("pgvector/pgvector@sha256:" + "a" * 64),
                     "jobs:\n  check-other:\n    services: {}\n",
                     job.format(IMAGE) .replace("    services:", "    services:\n      a:\n        image: x:1@sha256:"
                                                + "b" * 64)):
            with self.subTest(text=text[:60]):
                with self.assertRaises(ws.Stop):
                    ws.postgres_image(text)

    def test_the_minio_release_is_the_one_of_ci_minio(self):
        self.assertEqual(ws.ci_minio.VERSION, ws.MINIO_VERSION)
        self.assertEqual((f"minio.linux-amd64.{ws.MINIO_VERSION}", ws.ci_minio.SIZE, ws.ci_minio.SHA256),
                         ws.MINIO_ASSETS["amd64"])
        self.assertEqual((f"minio.linux-arm64.{ws.MINIO_VERSION}", 105_251_000,
                          "5c83cd2cf151717ba0243f73e1c7802ff36e272b67144bdd7f1f7d684fd6f03d"),
                         ws.MINIO_ASSETS["arm64"])
        self.assertEqual("elzoo-test", ws.ci_minio.BUCKET)
        with self.assertRaisesRegex(ws.Stop, "architecture"):
            ws.minio_asset("s390x")

    def test_a_changed_ci_minio_release_stops_until_the_pins_follow(self):
        saved = ws.ci_minio.VERSION
        ws.ci_minio.VERSION = "RELEASE.2099-01-01T00-00-00Z"
        try:
            with self.assertRaisesRegex(ws.Stop, "another MinIO release"):
                ws.minio_asset("arm64")
        finally:
            ws.ci_minio.VERSION = saved


class ObtainMinio(unittest.TestCase):
    def setUp(self):
        self.cache = pathlib.Path(tempfile.mkdtemp(prefix="elzoo-ws-cache-"))
        self.addCleanup(shutil.rmtree, self.cache, True)
        self.saved = dict(ws.MINIO_ASSETS)
        self.addCleanup(lambda: ws.MINIO_ASSETS.update(self.saved))
        ws.MINIO_ASSETS["arm64"] = ("asset", len(BINARY), hashlib.sha256(BINARY).hexdigest())
        self.urls = []

    def get(self, body):
        def get(url, headers, timeout=60):
            self.urls.append(url)
            return 200, {}, body
        return get

    def test_a_verified_cache_entry_is_used_without_a_request(self):
        (self.cache / "asset").write_bytes(BINARY)
        self.assertEqual((BINARY, "cache"), ws.obtain_minio("arm64", self.cache, get=self.get(b"")))
        self.assertEqual([], self.urls)

    def test_a_corrupt_cache_entry_is_replaced_by_a_verified_download(self):
        (self.cache / "asset").write_bytes(BINARY[:-1] + b"x")
        self.assertEqual((BINARY, "download"), ws.obtain_minio("arm64", self.cache, get=self.get(BINARY)))
        self.assertEqual([f"https://github.com/minio/minio/releases/download/{ws.MINIO_VERSION}/asset"], self.urls)
        self.assertEqual(BINARY, (self.cache / "asset").read_bytes())

    def test_a_download_with_another_hash_or_size_fails_closed_and_is_not_cached(self):
        for body in (BINARY[:-1] + b"y", BINARY + b"y", b""):
            with self.subTest(size=len(body)):
                with self.assertRaisesRegex(ws.Stop, "mismatch"):
                    ws.obtain_minio("arm64", self.cache, get=self.get(body))
                self.assertEqual([], list(self.cache.iterdir()))


class Up(ServicesCase):
    def test_up_creates_two_labelled_loopback_services_and_a_private_env_file(self):
        root = self.worktree()
        self.assertEqual(0, self.services(root).up())
        ident, prefix = ws.identity(root)
        n = ws.names(prefix)
        self.assertEqual({n["pg"], n["s3"]}, set(self.docker.containers))
        self.assertEqual({n["pg_volume"], n["s3_volume"]}, set(self.docker.volumes))
        for c in self.docker.containers.values():
            self.assertEqual({ws.LABEL: "1", ws.LABEL_ID: ident}, {k: c["labels"][k] for k in (ws.LABEL, ws.LABEL_ID)})
            self.assertEqual(IMAGE, c["image"])
            self.assertTrue(c["running"])
            self.assertEqual(0o600, c["env_mode"])
        self.assertEqual("127.0.0.1::5432", self.docker.containers[n["pg"]]["publish"])
        self.assertEqual("127.0.0.1::9000", self.docker.containers[n["s3"]]["publish"])
        for labels in self.docker.volumes.values():
            self.assertEqual(ident, labels[ws.LABEL_ID])
        env_path = root / ws.STATE_DIR / ws.ENV_FILE
        self.assertEqual(0o600, stat.S_IMODE(env_path.stat().st_mode))
        values = ws.read_env(env_path)
        self.assertRegex(values["ELZOO_TEST_DATABASE_URL"], r"^ecto://elzoo_test:[0-9a-f]{32}@127\.0\.0\.1:\d+/elzoo_test$")
        port = self.docker.containers[n["pg"]]["port"]
        superuser = self.secret_files(self.docker.containers[n["pg"]])["elzoo-secrets/postgres-password"]
        self.assertEqual(f"ecto://postgres:{superuser}@127.0.0.1:{port}/elzoo_test", values[ws.ADMIN_URL_KEY])
        self.assertRegex(values["ELZOO_TEST_S3_URL"], r"^http://127\.0\.0\.1:\d+$")
        self.assertEqual(("elzoo-test", "us-east-1"), (values["ELZOO_TEST_S3_BUCKET"], values["ELZOO_TEST_S3_REGION"]))
        self.assertEqual([(values["ELZOO_TEST_S3_URL"], values["ELZOO_TEST_S3_ACCESS_KEY_ID"],
                           values["ELZOO_TEST_S3_SECRET_ACCESS_KEY"])], self.s3_checks)
        # the temporary Docker env files are gone; only the env file stays (the lock is outside the directory)
        self.assertEqual({"env.sh"}, {p.name for p in (root / ws.STATE_DIR).iterdir()})

    def test_the_credentials_never_appear_in_argv_or_in_the_output(self):
        root = self.worktree()
        self.services(root).up()
        n = ws.names(ws.identity(root)[1])
        secrets = self.secrets_of(root)
        for secret in secrets:
            self.assertGreaterEqual(len(secret), 16)
            for call in self.docker.calls:
                self.assertFalse(any(secret in a for a in call["argv"]), call["argv"])
            self.assertFalse(any(secret in line for line in self.lines))
            # `docker inspect` shows the container environment: no credential is in it
            for c in self.docker.containers.values():
                self.assertNotIn(secret, c["env"])
        # the test role is checked from the host, through the published port
        self.assertEqual([("127.0.0.1", self.docker.containers[n["pg"]]["port"], "elzoo_test", "elzoo_test")] * 2,
                         self.docker.queries)

    def test_the_superuser_creates_the_roles_the_database_and_the_vector_extension(self):
        root = self.worktree()
        self.services(root).up()
        setup = [c for c in self.docker.calls if c["input"] and c["argv"][:2] == ["docker", "exec"]][0]
        self.assertIn("-U", setup["argv"])
        self.assertEqual("postgres", setup["argv"][setup["argv"].index("-U") + 1])
        script = setup["input"].decode()
        statements = ("CREATE ROLE elzoo_test LOGIN PASSWORD :'pw';",
                      "CREATE ROLE elzoo_app NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS;",
                      "GRANT elzoo_app TO elzoo_test WITH INHERIT FALSE, SET TRUE;",
                      "CREATE DATABASE elzoo_test OWNER elzoo_test;", "\\connect elzoo_test",
                      "CREATE EXTENSION vector;")
        self.assertEqual(sorted(script.index(s) for s in statements), [script.index(s) for s in statements])
        self.assertTrue(any("vector=0.8.7" in line for line in self.lines))
        self.assertIn(f"ELZOO ROLE CHECK {ws.ROLE_CHECK_EXPECTED}", self.lines)
        values = ws.read_env(root / ws.STATE_DIR / ws.ENV_FILE)
        self.assertEqual("elzoo_app", values["ELZOO_TEST_APP_ROLE"])
        self.assertIn("export ELZOO_TEST_APP_ROLE='elzoo_app'\n", (root / ws.STATE_DIR / ws.ENV_FILE).read_text())

    def test_a_wrong_role_check_fails_closed_without_an_env_file(self):
        for i, wrong in enumerate((ws.ROLE_CHECK_EXPECTED.replace("usage=f", "usage=t"),
                                   ws.ROLE_CHECK_EXPECTED.replace("elzoo_app=f,f,f", "elzoo_app=f,f,t"), None)):
            with self.subTest(wrong=wrong):
                self.docker.role_check = wrong
                root = self.worktree(f"wrong-{i}")
                with self.assertRaisesRegex(ws.Stop, "role check"):
                    self.services(root).up()
                self.assertFalse((root / ws.STATE_DIR / ws.ENV_FILE).exists())

    def test_the_pinned_binary_is_copied_with_the_server_settings_of_ci_minio(self):
        root = self.worktree()
        self.services(root).up()
        s3 = self.docker.containers[ws.names(ws.identity(root)[1])["s3"]]
        with tarfile.open(fileobj=io.BytesIO(s3["copied"])) as archive:
            member = archive.getmember("elzoo-minio")
            self.assertEqual(0o755, member.mode)
            self.assertEqual(BINARY, archive.extractfile(member).read())
        for setting in ("MINIO_BROWSER=off", "MINIO_CI_CD=1", "MINIO_UPDATE=off", "MINIO_API_REQUESTS_MAX=0"):
            self.assertIn(setting, s3["env"])
        self.assertIn("mkdir -p /data/elzoo-test && exec /opt/elzoo-minio server /data", s3["argv"][-1])
        self.assertIn("type=tmpfs,destination=/var/lib/postgresql", s3["argv"])

    def test_the_secret_files_are_read_only(self):
        root = self.worktree()
        self.services(root).up()
        n = ws.names(ws.identity(root)[1])
        for role in ("pg", "s3"):
            with tarfile.open(fileobj=io.BytesIO(self.docker.containers[n[role]]["secrets"])) as archive:
                modes = {m.name: (m.isdir(), stat.S_IMODE(m.mode)) for m in archive.getmembers()}
            self.assertEqual((True, 0o755), modes.pop("elzoo-secrets"))
            self.assertTrue(modes)
            self.assertEqual({(False, 0o444)}, set(modes.values()), role)

    def test_the_s3_secret_files_hold_the_credentials_of_the_env_file(self):
        root = self.worktree()
        self.services(root).up()
        values = ws.read_env(root / ws.STATE_DIR / ws.ENV_FILE)
        n = ws.names(ws.identity(root)[1])
        self.assertEqual({"elzoo-secrets/s3-user": values["ELZOO_TEST_S3_ACCESS_KEY_ID"],
                          "elzoo-secrets/s3-password": values["ELZOO_TEST_S3_SECRET_ACCESS_KEY"]},
                         self.secret_files(self.docker.containers[n["s3"]]))
        self.assertEqual(["elzoo-secrets/postgres-password"],
                         list(self.secret_files(self.docker.containers[n["pg"]])))

    def test_minio_reads_its_user_and_its_password_from_the_matching_files(self):
        root = self.worktree()
        self.services(root).up()
        command = self.docker.containers[ws.names(ws.identity(root)[1])["s3"]]["argv"][-1]
        self.assertIn("MINIO_ROOT_USER=$(cat /run/elzoo-secrets/s3-user) && ", command)
        self.assertIn("MINIO_ROOT_PASSWORD=$(cat /run/elzoo-secrets/s3-password) && ", command)
        self.assertIn("export MINIO_ROOT_USER MINIO_ROOT_PASSWORD && ", command)

    def test_a_second_up_reuses_everything_and_follows_a_new_port(self):
        root = self.worktree()
        self.services(root).up()
        before = self.secrets_of(root)
        n = ws.names(ws.identity(root)[1])
        self.docker.containers[n["pg"]]["running"] = False     # e.g. Docker restarted
        self.docker.calls.clear()
        self.assertEqual(0, self.services(root).up())
        self.assertEqual([], self.docker.argv_of("docker", "create"))
        self.assertEqual([], self.docker.argv_of("docker", "volume", "create"))
        self.assertEqual([["docker", "start", n["pg"]]], self.docker.argv_of("docker", "start"))
        self.assertEqual(before, self.secrets_of(root))
        values = ws.read_env(root / ws.STATE_DIR / ws.ENV_FILE)
        self.assertTrue(values["ELZOO_TEST_DATABASE_URL"].endswith(f":{self.docker.containers[n['pg']]['port']}/elzoo_test"))
        self.assertTrue(any("mode=reused" in line for line in self.lines))

    def test_reuse_recovers_the_admin_url_for_services_created_before_it_was_exported(self):
        root = self.worktree()
        self.services(root).up()
        n = ws.names(ws.identity(root)[1])
        env_path = root / ws.STATE_DIR / ws.ENV_FILE
        before = ws.read_env(env_path)
        ws.write_private(env_path, "\n".join(
            line for line in env_path.read_text().splitlines()
            if not line.startswith(f"export {ws.ADMIN_URL_KEY}=")
        ) + "\n")
        self.assertEqual(1, self.services(root).status())
        self.assertTrue(any("pg admin port" in line for line in self.lines))
        self.docker.containers[n["pg"]]["running"] = False
        self.docker.calls.clear()

        self.assertEqual(0, self.services(root).up())
        self.assertEqual([], self.docker.argv_of("docker", "create"))
        port = self.docker.containers[n["pg"]]["port"]
        superuser = self.secret_files(self.docker.containers[n["pg"]])["elzoo-secrets/postgres-password"]
        self.assertEqual(f"ecto://postgres:{superuser}@127.0.0.1:{port}/elzoo_test",
                         ws.read_env(env_path)[ws.ADMIN_URL_KEY])
        self.assertNotEqual(before[ws.ADMIN_URL_KEY], ws.read_env(env_path)[ws.ADMIN_URL_KEY])
        self.assertEqual(0, self.services(root).status())

    def test_admin_credential_read_failure_does_not_expose_command_output(self):
        root = self.worktree()
        secret = "audit-admin-secret"

        def runner(argv, **kw):
            if argv[-2:] == ["cat", f"{ws.SECRETS_DIR}/postgres-password"]:
                return 1, secret, secret
            return self.docker(argv, **kw)

        with self.assertRaisesRegex(ws.Stop, "could not read the disposable PostgreSQL admin credential") as error:
            self.services(root, runner=runner).up()

        self.assertNotIn(secret, str(error.exception))
        self.assertFalse((root / ws.STATE_DIR / ws.ENV_FILE).exists())

    def test_without_the_env_file_up_recreates_only_its_own_services(self):
        a, b = self.worktree("a"), self.worktree("b")
        self.services(a).up()
        self.services(b).up()
        self.docker.add_foreign("someone-else-db")
        b_containers = {k: v["labels"][ws.LABEL_ID] for k, v in self.docker.containers.items() if ws.LABEL_ID in v["labels"]}
        old = self.secrets_of(a)
        (a / ws.STATE_DIR / ws.ENV_FILE).unlink()
        self.services(a).up()
        self.assertNotEqual(old, self.secrets_of(a))
        self.assertIn("someone-else-db", self.docker.containers)
        for name, ident in b_containers.items():
            if ident == ws.identity(b)[0]:
                self.assertIn(name, self.docker.containers)
        removed = [argv[-1] for argv in self.docker.argv_of("docker", "rm")]
        self.assertTrue(removed and all(r.startswith(ws.identity(a)[1]) for r in removed))

    def test_a_container_from_another_image_is_recreated(self):
        root = self.worktree()
        self.services(root).up()
        n = ws.names(ws.identity(root)[1])
        self.docker.containers[n["pg"]]["image"] = "pgvector/pgvector:old@sha256:" + "c" * 64
        self.docker.calls.clear()
        self.services(root).up()
        self.assertEqual(2, len(self.docker.argv_of("docker", "create")))

    def test_an_image_without_the_pinned_digest_stops_before_any_container(self):
        self.docker.repo_digests = ["pgvector/pgvector@sha256:" + "d" * 64]
        root = self.worktree()
        with self.assertRaisesRegex(ws.Stop, "pinned digest"):
            self.services(root).up()
        self.assertEqual({}, self.docker.containers)
        self.assertEqual([[ "docker", "pull", "--quiet", IMAGE]], self.docker.argv_of("docker", "pull"))

    def test_a_worktree_without_the_workflow_stops_before_docker(self):
        root = self.tmp / "no-workflow"
        root.mkdir()
        with self.assertRaisesRegex(ws.Stop, "cannot read"):
            self.services(root).up()
        self.assertEqual([], self.docker.calls)

    def test_a_missing_vector_extension_fails_closed_without_an_env_file(self):
        self.docker.vector = ""
        root = self.worktree()
        with self.assertRaisesRegex(ws.Stop, "vector"):
            self.services(root).up()
        self.assertFalse((root / ws.STATE_DIR / ws.ENV_FILE).exists())

    def test_a_failed_signed_request_fails_closed_without_an_env_file(self):
        root = self.worktree()
        services = self.services(root)

        def refuse(base, access, secret):
            raise ws.Stop("signed HEAD of the bucket answered HTTP 403")
        services.check_s3 = refuse
        with self.assertRaisesRegex(ws.Stop, "403"):
            services.up()
        self.assertFalse((root / ws.STATE_DIR / ws.ENV_FILE).exists())

    def test_a_port_published_beyond_loopback_is_refused(self):
        docker = FakeDocker()
        docker.containers["x"] = {"running": True, "port": 1}
        original = docker.__call__

        def runner(argv, **kw):
            if argv[1] == "port":
                return 0, "0.0.0.0:5432\n", ""
            return original(argv, **kw)
        with self.assertRaisesRegex(ws.Stop, "127.0.0.1"):
            ws.Docker(runner).port("x", 5432)


class Password(ServicesCase):
    """BLOCKER of review 1: the password must be proved as the tests use it."""

    def test_the_server_has_no_tcp_rule_without_a_password(self):
        root = self.worktree()
        self.services(root).up()
        pg = self.docker.containers[ws.names(ws.identity(root)[1])["pg"]]
        self.assertIn("POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256", pg["env"].splitlines())
        self.assertIn("POSTGRES_PASSWORD_FILE=/run/elzoo-secrets/postgres-password", pg["env"].splitlines())
        self.assertNotIn("POSTGRES_PASSWORD=", pg["env"])

    def test_a_wrong_password_in_the_env_file_makes_up_fail(self):
        root = self.worktree()
        self.services(root).up()
        env_path = root / ws.STATE_DIR / ws.ENV_FILE
        values = ws.read_env(env_path)
        good = ws.url_password(values["ELZOO_TEST_DATABASE_URL"])
        values["ELZOO_TEST_DATABASE_URL"] = values["ELZOO_TEST_DATABASE_URL"].replace(good, "0" * 32)
        ws.write_private(env_path, ws.env_text(values))
        with self.assertRaisesRegex(ws.Stop, "refused the test role .*28P01"):
            self.services(root).up()
        self.assertFalse(any(good in line for line in self.lines))

    def test_the_wrong_password_error_says_how_to_recover_without_a_secret(self):
        root = self.worktree()
        self.services(root).up()
        env_path = root / ws.STATE_DIR / ws.ENV_FILE
        values = ws.read_env(env_path)
        good = ws.url_password(values["ELZOO_TEST_DATABASE_URL"])
        values["ELZOO_TEST_DATABASE_URL"] = values["ELZOO_TEST_DATABASE_URL"].replace(good, "1" * 32)
        ws.write_private(env_path, ws.env_text(values))
        with self.assertRaises(ws.Stop) as raised:
            self.services(root).up()
        message = str(raised.exception)
        self.assertIn("remove .elzoo-services/env.sh and run up again", message)
        for secret in (good, "1" * 32, values["ELZOO_TEST_S3_SECRET_ACCESS_KEY"]):
            self.assertNotIn(secret, message)
        # the advice works: without the file, up recreates the services with a new password
        env_path.unlink()
        self.assertEqual(0, self.services(root).up())

    def test_a_role_created_with_another_password_makes_up_fail_without_an_env_file(self):
        root = self.worktree()
        original = self.docker.__call__

        def runner(argv, input=None, **kw):
            if input and b"\\set pw" in input:
                input = re.sub(rb"\\set pw '[^']+'", lambda _m: b"\\set pw 'not-the-written-one'", input)
            return original(argv, input=input, **kw)
        services = self.services(root)
        services.runner = services.docker.runner = runner
        with self.assertRaisesRegex(ws.Stop, "28P01"):
            services.up()
        self.assertFalse((root / ws.STATE_DIR / ws.ENV_FILE).exists())


class FakePostgres(threading.Thread):
    """One connection of a PostgreSQL server on 127.0.0.1 with the server side of SCRAM-SHA-256, written apart
    from ws.Scram: it checks the client proof against the stored key, as PostgreSQL does."""

    def __init__(self, password, mode="scram"):
        super().__init__(daemon=True)
        self.password, self.mode = password.encode(), mode
        self.server = socket.create_server(("127.0.0.1", 0))
        self.port = self.server.getsockname()[1]
        self.query = None

    def run(self):
        try:
            self.serve()
        except (OSError, struct.error):
            pass                                # the client closed the connection
        finally:
            self.server.close()

    def serve(self):
        connection, _ = self.server.accept()
        with connection, connection.makefile("rwb") as f:
            def send(kind, payload):
                f.write(kind + struct.pack("!I", len(payload) + 4) + payload)
                f.flush()

            def recv():
                head = f.read(5)
                return head[:1], f.read(struct.unpack("!I", head[1:])[0] - 4)
            f.read(struct.unpack("!I", f.read(4))[0] - 4)
            if self.mode == "trust":
                send(b"R", struct.pack("!I", 0))
            elif self.mode == "direct-z":
                pass
            elif self.mode == "scram-skip-final":
                send(b"R", struct.pack("!I", 10) + b"SCRAM-SHA-256\0\0")
                _, body = recv()
                first = body[body.index(b"\0") + 5:].decode()
                bare = first[3:]
                nonce = dict(item.split("=", 1) for item in bare.split(","))["r"] + "srv"
                salt = base64.b64encode(b"salt-of-the-role").decode()
                send(b"R", struct.pack("!I", 11) + f"r={nonce},s={salt},i=4096".encode())
                recv()
            elif self.mode == "md5":
                send(b"R", struct.pack("!I", 5) + b"salt")
                return
            elif self.mode == "short-auth":
                send(b"R", b"\0")
                return
            elif self.mode == "final-first":
                # Skips the server-first message and signs with empty keys: this needs no password.
                send(b"R", struct.pack("!I", 10) + b"SCRAM-SHA-256\0\0")
                recv()
                forged = hmac.new(b"", b"", hashlib.sha256).digest()
                send(b"R", struct.pack("!I", 12) + b"v=" + base64.b64encode(forged))
                send(b"R", struct.pack("!I", 0))
            elif self.mode == "garbled-first":
                send(b"R", struct.pack("!I", 10) + b"SCRAM-SHA-256\0\0")
                recv()
                send(b"R", struct.pack("!I", 11) + b"no-equals-sign")
                recv()
                return
            else:
                offer = b"SCRAM-SHA-256-PLUS\0\0" if self.mode == "plus-only" else b"SCRAM-SHA-256\0\0"
                send(b"R", struct.pack("!I", 10) + offer)
                _, body = recv()
                first = body[body.index(b"\0") + 5:].decode()
                bare = first[3:]
                nonce = dict(item.split("=", 1) for item in bare.split(","))["r"] + "srv"
                salt, rounds = b"salt-of-the-role", 4096
                server_first = f"r={nonce},s={base64.b64encode(salt).decode()},i={rounds}"
                send(b"R", struct.pack("!I", 11) + server_first.encode())
                _, final = recv()
                without_proof, proof = final.decode().rsplit(",p=", 1)
                salted = hashlib.pbkdf2_hmac("sha256", self.password, salt, rounds)
                stored = hashlib.sha256(hmac.new(salted, b"Client Key", hashlib.sha256).digest()).digest()
                auth = f"{bare},{server_first},{without_proof}".encode()
                signature = hmac.new(stored, auth, hashlib.sha256).digest()
                client_key = bytes(a ^ b for a, b in zip(base64.b64decode(proof), signature))
                if hashlib.sha256(client_key).digest() != stored:
                    send(b"E", b'SFATAL\0C28P01\0Mpassword authentication failed for user "elzoo_test"\0\0')
                    return
                server_key = hmac.new(salted, b"Server Key", hashlib.sha256).digest()
                verifier = (b"x" * 32 if self.mode == "bad-signature"
                            else hmac.new(server_key, auth, hashlib.sha256).digest())
                send(b"R", struct.pack("!I", 12) + b"v=" + base64.b64encode(verifier))
                send(b"R", struct.pack("!I", 0))
            send(b"S", b"server_version\x0016.15\x00")
            send(b"Z", b"I")
            _, self.query = recv()
            field = lambda text: struct.pack("!i", len(text)) + text  # noqa: E731
            if self.mode == "short-row":
                send(b"D", struct.pack("!H", 3) + field(b"16.15") + struct.pack("!i", 50) + b"short")
            else:
                send(b"D", struct.pack("!H", 3) + field(b"16.15") + field(b"100") + struct.pack("!i", -1))
            send(b"C", b"SELECT 1\0")
            send(b"Z", b"I")
            recv()


class PostgresClient(unittest.TestCase):
    def query(self, mode, password):
        server = FakePostgres("right-password", mode)
        server.start()
        try:
            return ws.pg_query("127.0.0.1", server.port, "elzoo_test", password, "elzoo_test", "SELECT 1"), server
        finally:
            server.join(5)

    def test_scram_matches_the_rfc_7677_example(self):
        scram = ws.Scram("pencil", nonce="rOprNGfwEbeRWgbNEkqO", user="user")
        self.assertEqual(b"n,,n=user,r=rOprNGfwEbeRWgbNEkqO", scram.client_first())
        final = scram.client_final(b"r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,"
                                   b"s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")
        self.assertEqual(b"c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,"
                         b"p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=", final)
        scram.check_server_final(b"v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")
        self.assertTrue(scram.verified)

    def test_the_right_password_returns_the_rows(self):
        rows, server = self.query("scram", "right-password")
        self.assertEqual([["16.15", "100", None]], rows)
        self.assertEqual(b"SELECT 1\0", server.query)

    def test_a_wrong_password_is_refused(self):
        with self.assertRaisesRegex(ws.Stop, "28P01"):
            self.query("scram", "wrong-password")

    def test_a_server_without_a_password_check_or_with_another_method_is_refused(self):
        for mode, message in (("trust", "without SCRAM-SHA-256"), ("direct-z", "without SCRAM-SHA-256"),
                              ("scram-skip-final", "without SCRAM-SHA-256"), ("md5", "method 5"),
                              ("bad-signature", "server signature")):
            with self.subTest(mode=mode), self.assertRaisesRegex(ws.Stop, message):
                self.query(mode, "right-password")

    def test_a_server_final_message_before_the_server_first_message_is_refused(self):
        # BLOCKER 1 of review 2: a signature over empty keys must not let the role in.
        with self.assertRaisesRegex(ws.Stop, "server-final message before the server-first message"):
            self.query("final-first", "wrong-password")

    def test_a_server_that_offers_only_another_sasl_mechanism_is_refused(self):
        with self.assertRaisesRegex(ws.Stop, "does not offer SCRAM-SHA-256"):
            self.query("plus-only", "right-password")

    def test_a_server_nonce_that_does_not_extend_the_client_nonce_is_refused(self):
        scram = ws.Scram("pencil", nonce="client-nonce")
        salt = base64.b64encode(b"salt").decode()
        with self.assertRaisesRegex(ws.Stop, "invalid SCRAM-SHA-256 server-first"):
            scram.client_final(f"r=other-nonce-srv,s={salt},i=4096".encode())
        scram.client_final(f"r=client-nonce-srv,s={salt},i=4096".encode())     # the control: accepted

    def test_malformed_server_messages_stop_without_a_traceback(self):
        for mode, message in (("garbled-first", "malformed SCRAM-SHA-256 message"),
                              ("short-row", "malformed data row"), ("short-auth", r"malformed message \(error\)")):
            with self.subTest(mode=mode), self.assertRaisesRegex(ws.Stop, message):
                self.query(mode, "right-password")
        for data in (b"r=client-nonce-srv,s=@@@,i=4096", b"r=client-nonce-srv,s=c2FsdA==,i=x", b"\xff=1"):
            with self.subTest(data=data), self.assertRaises(ws.Stop):
                ws.Scram("pencil", nonce="client-nonce").client_final(data)

    def test_a_message_over_one_mebibyte_is_refused_before_it_is_read(self):
        def message(size):
            return io.BytesIO(b"D" + struct.pack("!I", size + 4) + b"x" * size)
        self.assertEqual((b"D", b"x" * ws.PG_MESSAGE_LIMIT), ws._pg_read(message(ws.PG_MESSAGE_LIMIT)))
        self.assertEqual(1 << 20, ws.PG_MESSAGE_LIMIT)
        with self.assertRaisesRegex(ws.Stop, "message length"):
            ws._pg_read(message(ws.PG_MESSAGE_LIMIT + 1))
        with self.assertRaisesRegex(ws.Stop, "message length"):
            ws._pg_read(io.BytesIO(b"D" + struct.pack("!I", 3)))       # a length below the 4 bytes of the field

    def test_an_iteration_count_over_100000_is_refused_before_the_key_derivation(self):
        self.assertEqual(100_000, ws.SCRAM_ITERATION_LIMIT)
        salt = base64.b64encode(b"salt").decode()
        ws.Scram("pencil", nonce="n").client_final(f"r=n-srv,s={salt},i=100000".encode())     # the control
        for rounds in ("100001", "0"):
            with self.subTest(rounds=rounds), self.assertRaisesRegex(ws.Stop, "iteration count"):
                ws.Scram("pencil", nonce="n").client_final(f"r=n-srv,s={salt},i={rounds}".encode())


class Hardening(ServicesCase):
    def test_each_worktree_gets_its_own_labelled_network_and_down_removes_it(self):
        a, b = self.worktree("a"), self.worktree("b")
        self.services(a).up()
        self.services(b).up()
        self.docker.networks["someone-else-net"] = {}
        na, nb = ws.names(ws.identity(a)[1]), ws.names(ws.identity(b)[1])
        self.assertEqual({na["network"], nb["network"], "someone-else-net"}, set(self.docker.networks))
        self.assertEqual(ws.identity(a)[0], self.docker.networks[na["network"]][ws.LABEL_ID])
        for role in ("pg", "s3"):
            self.assertEqual(na["network"], self.docker.containers[na[role]]["network"])
            self.assertEqual("127.0.0.1::" + ("5432" if role == "pg" else "9000"),
                             self.docker.containers[na[role]]["publish"])
        self.services(a).down()
        self.assertEqual({nb["network"], "someone-else-net"}, set(self.docker.networks))

    def test_a_container_on_another_network_is_recreated(self):
        root = self.worktree()
        self.services(root).up()
        n = ws.names(ws.identity(root)[1])
        self.docker.containers[n["s3"]]["network"] = "default"
        self.docker.calls.clear()
        self.services(root).up()
        self.assertEqual(2, len(self.docker.argv_of("docker", "create")))

    def test_an_image_of_another_repository_with_the_pinned_digest_is_refused(self):
        self.docker.repo_digests = [f"someone/pgvector@{DIGEST}"]
        root = self.worktree()
        with self.assertRaisesRegex(ws.Stop, "pinned digest"):
            self.services(root).up()
        self.assertEqual({}, self.docker.containers)
        self.docker.repo_digests = [f"docker.io/pgvector/pgvector@{DIGEST}"]
        self.assertEqual(0, self.services(root).up())

    def test_status_fails_on_a_port_that_docker_no_longer_publishes_and_up_rewrites_it(self):
        root = self.worktree()
        self.services(root).up()
        n = ws.names(ws.identity(root)[1])
        self.docker.containers[n["pg"]]["running"] = False       # e.g. `docker restart` gave a new port
        self.docker(["docker", "start", n["pg"]])
        self.lines.clear()
        self.assertEqual(1, self.services(root).status())
        self.assertTrue(any("pg port" in line and "differs" in line for line in self.lines), self.lines)
        self.assertEqual(0, self.services(root).up())
        self.lines.clear()
        self.assertEqual(0, self.services(root).status())
        self.assertFalse(any("differs" in line for line in self.lines))

    def test_status_fails_when_a_url_in_the_env_file_has_no_port(self):
        for key, url in (("ELZOO_TEST_DATABASE_URL", "ecto://elzoo_test:{pw}@127.0.0.1/elzoo_test"),
                         ("ELZOO_TEST_S3_URL", "http://127.0.0.1")):
            with self.subTest(key=key):
                root = self.worktree(key.lower())
                self.services(root).up()
                env_path = root / ws.STATE_DIR / ws.ENV_FILE
                values = ws.read_env(env_path)
                values[key] = url.format(pw=ws.url_password(values["ELZOO_TEST_DATABASE_URL"]))
                ws.write_private(env_path, ws.env_text(values))
                self.lines.clear()
                self.assertEqual(1, self.services(root).status())
                self.assertTrue(any("port None differs" in line for line in self.lines), self.lines)

    def test_up_takes_the_lock_again_when_the_directory_was_replaced_with_the_same_lock_file(self):
        root = self.worktree()
        real, calls = ws.lock, []

        @contextlib.contextmanager
        def replacing(path):
            with real(path) as handle:
                calls.append(path)
                if len(calls) == 1:
                    # A new state directory (new inode); the lock file (outside it) is the same file.
                    state = root / ws.STATE_DIR
                    old = state.with_name("old-state")
                    state.rename(old)
                    state.mkdir()
                    old.rmdir()
                yield handle
        ws.lock = replacing
        self.addCleanup(setattr, ws, "lock", real)
        self.assertEqual(0, self.services(root).up())
        self.assertEqual(2, len(calls))

    def test_a_lock_file_that_is_a_symbolic_link_is_not_followed(self):
        root = self.worktree()
        services = self.services(root)
        services.lock_path.parent.mkdir(mode=0o700, parents=True)
        target = self.tmp / "elsewhere-lock"
        services.lock_path.symlink_to(target)
        for command in ("up", "down"):
            with self.subTest(command=command), self.assertRaises(OSError):
                getattr(self.services(root), command)()
        self.assertFalse(os.path.lexists(target))
        self.assertEqual({}, self.docker.containers)

    def racing_lock(self, root, rounds):
        """ws.lock, but a parallel `down` removes the state directory while the first `rounds` callers wait."""
        real, calls = ws.lock, []
        state = root / ws.STATE_DIR

        @contextlib.contextmanager
        def racing(path):
            with real(path) as handle:
                calls.append(path)
                if len(calls) <= rounds:
                    for child in state.iterdir():
                        child.unlink()
                    state.rmdir()
                yield handle
        ws.lock = racing
        self.addCleanup(setattr, ws, "lock", real)
        return calls

    def test_up_takes_the_lock_again_when_down_removed_the_directory_meanwhile(self):
        root = self.worktree()
        calls = self.racing_lock(root, 1)
        self.assertEqual(0, self.services(root).up())
        self.assertEqual(2, len(calls))
        self.assertTrue(ws.read_env(root / ws.STATE_DIR / ws.ENV_FILE))

    def test_up_stops_with_a_clear_message_when_the_directory_keeps_changing(self):
        root = self.worktree()
        self.racing_lock(root, 99)
        with self.assertRaisesRegex(ws.Stop, "removed or replaced while this command waited"):
            self.services(root).up()

    def test_a_state_directory_that_is_a_symbolic_link_is_refused_by_up_and_down(self):
        root = self.worktree()
        self.services(root).up()
        elsewhere = self.tmp / "elsewhere"
        elsewhere.mkdir()
        for name in ("env.sh", "lock"):
            (elsewhere / name).write_text("keep")
        shutil.rmtree(root / ws.STATE_DIR)
        (root / ws.STATE_DIR).symlink_to(elsewhere)
        before = dict(self.docker.containers)
        for command in ("up", "down"):
            with self.subTest(command=command), self.assertRaisesRegex(ws.Stop, "symbolic link"):
                getattr(self.services(root), command)()
        self.assertEqual(before.keys(), self.docker.containers.keys())
        self.assertEqual({"env.sh": "keep", "lock": "keep"}, {p.name: p.read_text() for p in elsewhere.iterdir()})


class Down(ServicesCase):
    def test_down_removes_only_this_worktree_and_twice_is_harmless(self):
        a, b = self.worktree("a"), self.worktree("b")
        self.services(a).up()
        self.services(b).up()
        self.docker.add_foreign("someone-else-db", labels={"com.example": "1"})
        self.docker.volumes["someone-else-volume"] = {}
        self.assertEqual(0, self.services(a).down())
        ident_a, ident_b = ws.identity(a)[0], ws.identity(b)[0]
        self.assertFalse(any(c["labels"].get(ws.LABEL_ID) == ident_a for c in self.docker.containers.values()))
        self.assertEqual(2, sum(c["labels"].get(ws.LABEL_ID) == ident_b for c in self.docker.containers.values()))
        self.assertIn("someone-else-db", self.docker.containers)
        self.assertIn("someone-else-volume", self.docker.volumes)
        self.assertEqual(2, sum(l.get(ws.LABEL_ID) == ident_b for l in self.docker.volumes.values()))
        self.assertFalse((a / ws.STATE_DIR).exists())
        self.assertTrue((b / ws.STATE_DIR / ws.ENV_FILE).exists())
        self.assertEqual(0, self.services(a).down())
        self.assertTrue(any("removed=nothing" in line for line in self.lines))

    def test_down_removes_the_volumes_and_the_state_when_the_network_removal_fails(self):
        root = self.worktree()
        self.services(root).up()
        n = ws.names(ws.identity(root)[1])
        # A container of someone else on the network of this worktree: `docker network rm` fails.
        self.docker.add_foreign("someone-else-on-the-net")
        self.docker.containers["someone-else-on-the-net"]["network"] = n["network"]
        self.assertEqual(1, self.services(root).down())
        self.assertEqual({}, {k: v for k, v in self.docker.volumes.items() if v.get(ws.LABEL_ID)})
        self.assertNotIn(n["pg"], self.docker.containers)
        self.assertIn("someone-else-on-the-net", self.docker.containers)
        self.assertIn(n["network"], self.docker.networks)
        self.assertFalse((root / ws.STATE_DIR).exists())
        failed = [line for line in self.lines if "down failed" in line]
        self.assertEqual(1, len(failed), self.lines)
        self.assertIn(f"docker network rm {n['network']} failed", failed[0])

    def test_down_reports_each_failed_step(self):
        root = self.worktree()
        self.services(root).up()
        n = ws.names(ws.identity(root)[1])
        self.docker.add_foreign("someone-else-on-the-net")
        self.docker.containers["someone-else-on-the-net"]["network"] = n["network"]
        self.docker.fail[("docker", "volume")] = (1, "", "volume listing refused")
        self.assertEqual(1, self.services(root).down())
        failed = [line for line in self.lines if "down failed" in line]
        self.assertEqual(2, len(failed), self.lines)
        self.assertIn("docker network rm", failed[0])
        self.assertIn("docker volume ls failed", failed[1])
        self.assertFalse((root / ws.STATE_DIR).exists())

    def test_down_keeps_files_it_did_not_write(self):
        root = self.worktree()
        self.services(root).up()
        (root / ws.STATE_DIR / "notes.txt").write_text("keep")
        self.services(root).down()
        self.assertEqual(["notes.txt"], [p.name for p in (root / ws.STATE_DIR).iterdir()])

    def test_down_twice_is_harmless(self):
        root = self.worktree()
        self.services(root).up()
        for round_ in ("first", "second"):
            with self.subTest(round=round_):
                self.lines.clear()
                self.assertEqual(0, self.services(root).down())
                self.assertFalse((root / ws.STATE_DIR).exists())
                self.assertEqual({}, self.docker.containers)
        self.assertTrue(any("removed=nothing" in line for line in self.lines), self.lines)
        self.assertTrue(self.services(root).lock_path.is_file())

    def test_down_removes_an_old_lock_file_left_in_the_state_directory(self):
        root = self.worktree()
        (root / ws.STATE_DIR).mkdir(mode=0o700)
        (root / ws.STATE_DIR / "lock").write_text("")
        self.assertEqual(0, self.services(root).down())
        self.assertFalse((root / ws.STATE_DIR).exists())

    def test_the_lock_is_one_private_file_for_each_worktree_outside_the_state_directory(self):
        a, b = self.worktree("a"), self.worktree("b")
        lock_a, lock_b = self.services(a).lock_path, self.services(b).lock_path
        self.assertEqual(ws.cache_dir({"HOME": str(self.tmp)}) / "locks" / f"{ws.identity(a)[0]}.lock", lock_a)
        self.assertNotEqual(lock_a, lock_b)
        self.services(a).up()
        self.assertTrue(lock_a.is_file())
        self.assertEqual(0o600, stat.S_IMODE(lock_a.stat().st_mode))
        self.assertEqual(0o700, stat.S_IMODE(lock_a.parent.stat().st_mode))
        self.assertNotIn(lock_a.name, [p.name for p in (a / ws.STATE_DIR).iterdir()])
        self.services(a).down()
        self.assertTrue(lock_a.is_file())      # down never removes it

    def start(self, call):
        """Run call() in a thread: (thread, result box). The box holds `rc` or `error` when it ended."""
        box = {}

        def target():
            try:
                box["rc"] = call()
            except BaseException as error:  # noqa: BLE001 - reported to the test
                box["error"] = error
        thread = threading.Thread(target=target, daemon=True)
        thread.start()
        return thread, box

    def removals(self):
        return (self.docker.argv_of("docker", "rm") + self.docker.argv_of("docker", "network", "rm")
                + self.docker.argv_of("docker", "volume", "rm"))

    def test_down_without_a_state_directory_holds_the_lock(self):
        root = self.worktree()
        self.services(root).up()
        shutil.rmtree(root / ws.STATE_DIR)         # the services run on; only the state directory is gone
        lock_path = self.services(root).lock_path
        self.docker.calls.clear()
        with ws.lock(lock_path):                   # a real second holder: another open file description
            thread, box = self.start(self.services(root).down)
            thread.join(0.3)
            self.assertTrue(thread.is_alive(), box)
            self.assertEqual([], self.removals())
            self.assertEqual(2, len(self.docker.containers))
        thread.join(5)
        self.assertFalse(thread.is_alive())
        self.assertEqual({"rc": 0}, box)
        self.assertEqual({}, self.docker.containers)
        self.assertEqual({}, {k: v for k, v in self.docker.volumes.items() if v.get(ws.LABEL_ID)})

    def test_up_and_down_of_one_worktree_do_not_overlap(self):
        root = self.worktree()
        self.services(root).up()
        self.docker.calls.clear()
        in_down, release = threading.Event(), threading.Event()

        def pausing(argv, **kw):                   # `down` stops at its first removal until released
            if argv[:2] == ["docker", "rm"] and not in_down.is_set():
                in_down.set()
                self.assertTrue(release.wait(5))
            return self.docker(argv, **kw)
        down, down_box = self.start(self.services(root, runner=pausing).down)
        self.assertTrue(in_down.wait(5))
        up, up_box = self.start(self.services(root).up)
        up.join(0.3)
        self.assertTrue(up.is_alive(), up_box)     # up waits for the running down
        self.assertEqual([], self.docker.argv_of("docker", "volume", "create"))
        release.set()
        down.join(5)
        up.join(5)
        self.assertFalse(down.is_alive() or up.is_alive())
        self.assertEqual({"rc": 0}, down_box)
        self.assertEqual({"rc": 0}, up_box)        # no "removed or replaced while this command waited"
        order = [c["argv"][:3] for c in self.docker.calls]
        last_removal = max(i for i, argv in enumerate(order) if argv[:2] == ["docker", "rm"]
                           or argv[:3] in (["docker", "volume", "rm"], ["docker", "network", "rm"]))
        first_create = min(i for i, argv in enumerate(order) if argv[:3] == ["docker", "volume", "create"])
        self.assertLess(last_removal, first_create)
        self.assertEqual(2, len(self.docker.containers))
        self.assertTrue(ws.read_env(root / ws.STATE_DIR / ws.ENV_FILE))

    def test_two_worktrees_do_not_share_a_lock(self):
        a, b = self.worktree("a"), self.worktree("b")
        self.assertNotEqual(self.services(a).lock_path, self.services(b).lock_path)
        with ws.lock(self.services(a).lock_path):
            for command in ("up", "down"):
                with self.subTest(command=command):
                    thread, box = self.start(getattr(self.services(b), command))
                    thread.join(5)
                    self.assertFalse(thread.is_alive())
                    self.assertEqual({"rc": 0}, box)
            self.assertEqual({}, self.docker.containers)

    def test_two_worktrees_get_two_servers_on_two_ports(self):
        a, b = self.worktree("a"), self.worktree("b")
        self.services(a).up()
        self.services(b).up()
        urls = [ws.read_env(r / ws.STATE_DIR / ws.ENV_FILE)["ELZOO_TEST_DATABASE_URL"] for r in (a, b)]
        self.assertNotEqual(urls[0].rsplit(":", 1)[1], urls[1].rsplit(":", 1)[1])
        self.assertEqual(4, len(self.docker.containers))

    def test_status_reports_without_secrets_and_exits_1_when_down(self):
        root = self.worktree()
        self.assertEqual(1, self.services(root).status())
        self.services(root).up()
        self.lines.clear()
        self.assertEqual(0, self.services(root).status())
        for secret in self.secrets_of(root):
            self.assertFalse(any(secret in line for line in self.lines))

    def test_resume_restarts_stopped_containers_and_preserves_volumes_on_pin_mismatch(self):
        root = self.worktree()
        self.services(root).up()
        n = ws.names(ws.identity(root)[1])
        self.docker.containers[n["pg"]]["running"] = False
        self.docker.containers[n["s3"]]["running"] = False
        self.docker.calls.clear()
        self.assertEqual(0, self.services(root).resume())
        self.assertEqual(2, len(self.docker.argv_of("docker", "start")))
        self.assertEqual([], self.docker.argv_of("docker", "rm"))
        self.assertEqual([], self.docker.argv_of("docker", "volume"))

        # Simulate a pinned image change: resume must fail closed and leave containers & volumes intact.
        self.docker.containers[n["pg"]]["image"] = "pgvector/pgvector:old@sha256:" + "0" * 64
        volumes_before = dict(self.docker.volumes)
        containers_before = set(self.docker.containers)
        self.docker.calls.clear()
        with self.assertRaisesRegex(ws.Stop, "volumes were left intact"):
            self.services(root).resume()
        self.assertEqual(volumes_before, self.docker.volumes)
        self.assertEqual(containers_before, set(self.docker.containers))
        self.assertEqual([], self.docker.argv_of("docker", "rm"))
        self.assertEqual([], self.docker.argv_of("docker", "volume"))


class CommandLine(unittest.TestCase):
    def test_help_says_developer_host_only_and_never_merge_evidence(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), self.assertRaises(SystemExit):
            ws.main(["--help"])
        self.assertIn("Developer host only", out.getvalue())
        self.assertIn("never merge evidence", out.getvalue())

    def test_a_stop_is_reported_with_exit_1(self):
        lines = []
        docker = FakeDocker()
        docker.fail[("docker", "version")] = (1, "", "Cannot connect to the Docker daemon")
        tmp = pathlib.Path(tempfile.mkdtemp(prefix="elzoo-ws-cli-")).resolve()
        self.addCleanup(shutil.rmtree, tmp, True)
        (tmp / ".github" / "workflows").mkdir(parents=True)
        shutil.copy(ROOT / ws.WORKFLOW, tmp / ws.WORKFLOW)
        self.assertEqual(1, ws.main(["up", "--worktree", str(tmp)], runner=docker, out=lines.append, env={}))
        self.assertEqual(["ELZOO SERVICES up failed: docker version failed (exit 1: Cannot connect to the Docker daemon)"],
                         lines)

    def test_down_of_a_removed_worktree_path_uses_the_same_identity(self):
        tmp = pathlib.Path(tempfile.mkdtemp(prefix="elzoo-ws-cli-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        gone = tmp / "removed-worktree"
        docker = FakeDocker()
        ident = ws.identity(gone.resolve())[0]
        docker.containers["left"] = {"labels": {ws.LABEL_ID: ident}, "image": IMAGE, "running": True}
        lines = []
        self.assertEqual(0, ws.main(["down", "--worktree", str(gone)], runner=docker, out=lines.append,
                                    env={"HOME": str(tmp)}))
        self.assertEqual({}, docker.containers)

    def test_down_of_a_path_inside_a_worktree_never_resolves_to_the_enclosing_checkout(self):
        tmp = pathlib.Path(tempfile.mkdtemp(prefix="elzoo-ws-cli-")).resolve()
        self.addCleanup(shutil.rmtree, tmp, True)
        top, inner = tmp / "checkout", tmp / "checkout" / "pieces"
        inner.mkdir(parents=True)
        docker = FakeDocker()
        docker.toplevel = str(top)
        docker.containers["enclosing"] = {"labels": {ws.LABEL_ID: ws.identity(top)[0]}, "image": IMAGE,
                                          "running": True}
        lines = []
        env = {"HOME": str(tmp)}
        self.assertEqual(1, ws.main(["down", "--worktree", str(inner)], runner=docker, out=lines.append, env=env))
        self.assertIn("enclosing", docker.containers)
        self.assertIn("not its top level", lines[-1])
        self.assertEqual(0, ws.main(["down", "--worktree", str(top)], runner=docker, out=lines.append, env=env))
        self.assertEqual({}, docker.containers)

    def test_an_os_error_is_reported_with_exit_1_and_no_traceback(self):
        def runner(argv, **kw):
            raise PermissionError(13, "Permission denied")
        tmp = pathlib.Path(tempfile.mkdtemp(prefix="elzoo-ws-cli-")).resolve()
        self.addCleanup(shutil.rmtree, tmp, True)
        (tmp / ".github" / "workflows").mkdir(parents=True)
        shutil.copy(ROOT / ws.WORKFLOW, tmp / ws.WORKFLOW)
        lines = []
        self.assertEqual(1, ws.main(["up", "--worktree", str(tmp)], runner=lambda argv, **kw: (0, str(tmp), "")
                                    if argv[0] == "git" else runner(argv), out=lines.append, env={}))
        self.assertEqual(["ELZOO SERVICES up failed: PermissionError: Permission denied"], lines)


if __name__ == "__main__":
    unittest.main()
