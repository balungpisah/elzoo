#!/usr/bin/env python3
"""Install the pinned upstream compiler locally, verifying the release archive.

ELZ-060: the archive is fetched through the release-asset API by asset ID, not through the browser
download URL (which answered HTTP 504 from CI on 2026-11-08). The pinned asset ID, size and SHA-256 of
every supported platform are checked; any mismatch or error stops the script (fail closed).
"""
import hashlib
import http.client
import io
import os
import pathlib
import platform
import re
import stat
import subprocess
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

VERSION = "1.19.2"
API = "https://api.github.com/repos/gleam-lang/gleam/releases/assets/"
# (target, API asset id, size in bytes, SHA-256) per platform; equal to the GitHub API digests of v1.19.2.
ASSETS = {
    ("Darwin", "arm64"): ("aarch64-apple-darwin", 633423162, 9234148,
                          "fa7c6113e162ab1d979f72e7dde3e907b87e4b30c518af178768e577d180324d"),
    ("Darwin", "x86_64"): ("x86_64-apple-darwin", 633423317, 9702221,
                           "c578192530507b868c4a6c8cb7ad5d2ab0830890257f41036f17c82853f19d05"),
    ("Linux", "x86_64"): ("x86_64-unknown-linux-musl", 633423401, 10565692,
                          "2ba2afb66ca9f6dcc01a4a6e9169b6942963bad6483bec9571ddc078cfe6f41f"),
    ("Linux", "aarch64"): ("aarch64-unknown-linux-musl", 633423257, 10126116,
                           "d1d1a9d53f6b317c0563a4806873c8ccace54291ead023373728af379402d4f1"),
}
# (size in bytes, SHA-256) of the extracted `gleam` binary per platform from the verified v1.19.2 archives.
BINARY_DIGESTS = {
    ("Darwin", "arm64"): (25466368, "faca4fc474e45f35859c38584c51e2b31b3b5ecd401c51f35eb9fae0a61cfad4"),
    ("Darwin", "x86_64"): (27025376, "6805df9606725069e9848dc0016c1ea0ead1efd64db77518e45abcda2f944326"),
    ("Linux", "x86_64"): (29436616, "659fdb7be27b7c00602fca107d35a1a30bca130fed264586debfabfd763ffb10"),
    ("Linux", "aarch64"): (27584392, "1a9174bbc472e83372e3c5533b5360c381736b060efe2a60859c5c1bc225ad9f"),
}
RETRY_STATUS = {500, 502, 503, 504}
ATTEMPTS = 3
REDIRECT_STATUS = {301, 302, 303, 307, 308}
USER_AGENT = "elzoo-setup-gleam"
MAX_ARCHIVE_BYTES = 32 * 1024 * 1024
MAX_EXTRACTED_BYTES = 128 * 1024 * 1024
MAX_ERROR_BYTES = 64 * 1024


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Never follow a redirect automatically: the token must not travel to the storage host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


def _read_bounded(stream, limit):
    data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError(f"response body exceeded {limit} bytes")
    return data


def http_get(url, headers, timeout=60, max_bytes=MAX_ARCHIVE_BYTES):
    """One GET without following redirects. Returns (status, headers, body)."""
    request = urllib.request.Request(url, headers=headers)
    try:
        with _OPENER.open(request, timeout=timeout) as response:
            return response.status, response.headers, _read_bounded(response, max_bytes)
    except urllib.error.HTTPError as error:  # includes the 3xx answers, as redirects are not followed
        try:
            return error.code, error.headers, error.read(MAX_ERROR_BYTES)
        finally:
            error.close()


HOST_PATTERN = re.compile(r"[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+")


def redirect_target_allowed(location):
    """HTTPS only, plain host name, no user info, default port, and a GitHub-owned domain."""
    try:
        # Percent-encoding is normal in the signed query string; it is refused only in the host part.
        if not location.isascii() or any(c in location for c in "\\ \t\r\n"):
            return False
        parts = urllib.parse.urlsplit(location)
        if "%" in parts.netloc:
            return False
        host = parts.hostname or ""
        if (parts.scheme != "https" or parts.username is not None or parts.password is not None
                or parts.port not in (None, 443) or not HOST_PATTERN.fullmatch(host)):
            return False
    except ValueError:
        return False
    return host == "github.com" or host.endswith(".github.com") or host.endswith(".githubusercontent.com")


def fetch_asset(asset_id, token, get=http_get, sleep=time.sleep):
    """Download one release asset through the API. Raises SystemExit on any failure."""
    headers = {"Accept": "application/octet-stream", "User-Agent": USER_AGENT,
               "X-GitHub-Api-Version": "2022-11-28"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    last = None
    for attempt in range(1, ATTEMPTS + 1):
        try:
            status, response_headers, body = get(API + str(asset_id), headers)
            if status in REDIRECT_STATUS:
                location = response_headers.get("Location", "")
                if not redirect_target_allowed(location):
                    raise SystemExit("Gleam asset redirect to an unexpected host refused")
                # Signed storage URL: no Authorization header goes to this host.
                status, response_headers, body = get(location, {"User-Agent": USER_AGENT})
        except ValueError as error:
            raise SystemExit(f"Gleam asset download failed: {type(error).__name__}: {error}") from error
        except (urllib.error.URLError, http.client.HTTPException, TimeoutError, OSError) as error:
            if attempt < ATTEMPTS:
                sleep(2 ** attempt)
                continue
            raise SystemExit(f"Gleam asset download failed: {type(error).__name__}: {error}") from error
        if status == 200:
            return body
        last = status
        if status in RETRY_STATUS and attempt < ATTEMPTS:
            sleep(2 ** attempt)
            continue
        break
    raise SystemExit(f"Gleam asset download failed: HTTP {last}")


def verified_installed(binary, system, machine):
    """Return True only when binary is a regular non-symlink file matching the pinned binary digest."""
    key = (system, machine)
    if key not in BINARY_DIGESTS:
        return False
    if binary.parent.is_symlink() or binary.is_symlink():
        return False
    expected_size, expected_sha = BINARY_DIGESTS[key]
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(binary, flags)
    except OSError:
        return False
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size != expected_size or not (st.st_mode & 0o100):
            return False
        with os.fdopen(fd, "rb") as handle:
            fd = None
            data = _read_bounded(handle, expected_size)
    except (OSError, ValueError):
        return False
    finally:
        if fd is not None:
            os.close(fd)
    return len(data) == expected_size and hashlib.sha256(data).hexdigest() == expected_sha


def install(root, system, machine, token, get=http_get, sleep=time.sleep, run=subprocess.run,
            max_extracted_bytes=MAX_EXTRACTED_BYTES):
    binary = root / ".tools" / "gleam"
    key = (system, machine)
    if key not in ASSETS or key not in BINARY_DIGESTS:
        raise SystemExit(f"Unsupported spike toolchain platform: {key}")
    _target, asset_id, size, checksum = ASSETS[key]
    expected_bin_size, expected_bin_sha = BINARY_DIGESTS[key]
    data = fetch_asset(asset_id, token, get=get, sleep=sleep)
    if len(data) != size:
        raise SystemExit("Gleam release archive size mismatch")
    if hashlib.sha256(data).hexdigest() != checksum:
        raise SystemExit("Gleam release archive checksum mismatch")
    try:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            members = [m for m in archive.getmembers() if m.isfile() and pathlib.PurePosixPath(m.name).name == "gleam"]
            if len(members) != 1:
                raise SystemExit("Expected exactly one compiler executable")
            if members[0].size > max_extracted_bytes:
                raise SystemExit("Gleam release archive extracted binary exceeded limit")
            extracted = archive.extractfile(members[0])
            if extracted is None:
                raise SystemExit("Expected exactly one compiler executable")
            with extracted:
                compiler = _read_bounded(extracted, max_extracted_bytes)
    except ValueError as error:
        raise SystemExit("Gleam release archive extracted binary exceeded limit") from error
    except (tarfile.TarError, EOFError, OSError) as error:
        raise SystemExit(f"Gleam release archive could not be read: {type(error).__name__}") from error
    if len(compiler) != expected_bin_size or hashlib.sha256(compiler).hexdigest() != expected_bin_sha:
        raise SystemExit("Gleam compiler binary checksum mismatch")
    if binary.parent.is_symlink():
        raise SystemExit("Refusing symlinked .tools directory")
    binary.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(dir=binary.parent, prefix=".gleam-", delete=False) as tmp:
            tmp_path = pathlib.Path(tmp.name)
            tmp.write(compiler)
            tmp.flush()
            os.fchmod(tmp.fileno(), 0o755)
        os.replace(tmp_path, binary)
        tmp_path = None
    except OSError as error:
        if tmp_path is not None:
            try:
                tmp_path.unlink()
            except OSError:
                pass
        raise SystemExit(f"Gleam compiler install failed: {type(error).__name__}") from error
    run([binary, "--version"], check=True)
    return binary


def ensure_installed(root, system, machine, token, get=http_get, sleep=time.sleep,
                     run=subprocess.run, check_output=subprocess.check_output):
    binary = root / ".tools" / "gleam"
    if verified_installed(binary, system, machine):
        try:
            if check_output([binary, "--version"], text=True).strip() == f"gleam {VERSION}":
                return binary
        except (OSError, subprocess.SubprocessError):
            pass
    return install(root, system, machine, token, get=get, sleep=sleep, run=run)


def main():
    root = pathlib.Path(__file__).resolve().parents[1]
    print(ensure_installed(root, platform.system(), platform.machine(), os.environ.get("GITHUB_TOKEN")))


if __name__ == "__main__":
    main()
