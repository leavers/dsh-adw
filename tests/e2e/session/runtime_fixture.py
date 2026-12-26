#!/usr/bin/env python3
"""A test-local dsh executable and private built-in installation."""

import json
import os
import select
import signal
import sys
import time
from base64 import b64encode, urlsafe_b64encode
from contextlib import contextmanager
from hashlib import sha256, sha512
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from shutil import copyfile
from subprocess import DEVNULL, Popen
from typing import NamedTuple

PACKAGE = "@deepseek-ai/dsh"
UPDATES = Path("data/dsh-adw/runtime-updates")


def ed25519_keypair():
    """Generate an Ed25519 keypair via system libcrypto (no external binary)."""
    import ctypes
    import ctypes.util

    lib = ctypes.CDLL(ctypes.util.find_library("crypto") or "libcrypto.so.3")
    lib.OBJ_txt2nid.argtypes = [ctypes.c_char_p]
    lib.OBJ_txt2nid.restype = ctypes.c_int
    lib.EVP_PKEY_CTX_new_id.argtypes = [ctypes.c_int, ctypes.c_void_p]
    lib.EVP_PKEY_CTX_new_id.restype = ctypes.c_void_p
    lib.EVP_PKEY_CTX_free.argtypes = [ctypes.c_void_p]
    lib.EVP_PKEY_keygen_init.argtypes = [ctypes.c_void_p]
    lib.EVP_PKEY_keygen.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
    lib.EVP_PKEY_get_raw_public_key.argtypes = [
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.POINTER(ctypes.c_size_t),
    ]
    lib.EVP_PKEY_free.argtypes = [ctypes.c_void_p]
    ctx = lib.EVP_PKEY_CTX_new_id(lib.OBJ_txt2nid(b"ED25519"), None)
    lib.EVP_PKEY_keygen_init(ctx)
    pkey = ctypes.c_void_p()
    try:
        if lib.EVP_PKEY_keygen(ctx, ctypes.byref(pkey)) != 1:
            raise RuntimeError("EVP_PKEY_keygen failed")
        pub = ctypes.create_string_buffer(32)
        plen = ctypes.c_size_t(32)
        if lib.EVP_PKEY_get_raw_public_key(pkey, pub, ctypes.byref(plen)) != 1:
            raise RuntimeError("EVP_PKEY_get_raw_public_key failed")
        # Keep pkey alive for signing by returning its raw address and a closer.
        holder = (pkey.value, lib.EVP_PKEY_free)
        return pub.raw, holder
    finally:
        lib.EVP_PKEY_CTX_free(ctx)


def ed25519_sign(pkey_ptr: int, message: bytes) -> bytes:
    """Sign message bytes with an Ed25519 EVP_PKEY pointer via libcrypto."""
    import ctypes
    import ctypes.util

    lib = ctypes.CDLL(ctypes.util.find_library("crypto") or "libcrypto.so.3")
    lib.EVP_MD_CTX_new.restype = ctypes.c_void_p
    lib.EVP_MD_CTX_free.argtypes = [ctypes.c_void_p]
    lib.EVP_DigestSignInit.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
    ]
    lib.EVP_DigestSign.argtypes = [
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.POINTER(ctypes.c_size_t),
        ctypes.c_char_p,
        ctypes.c_size_t,
    ]
    ctx = lib.EVP_MD_CTX_new()
    try:
        if (
            lib.EVP_DigestSignInit(ctx, None, None, None, ctypes.c_void_p(pkey_ptr))
            != 1
        ):
            raise RuntimeError("EVP_DigestSignInit failed")
        sig = ctypes.create_string_buffer(64)
        slen = ctypes.c_size_t(64)
        if lib.EVP_DigestSign(ctx, sig, ctypes.byref(slen), message, len(message)) != 1:
            raise RuntimeError("EVP_DigestSign failed")
        return sig.raw
    finally:
        lib.EVP_MD_CTX_free(ctx)


def distribution(version: str):
    """Give the local registry and the fake npm lock the same exact SHA-512 SRI."""
    digest = b64encode(sha512(version.encode()).digest()).decode()
    return {
        "tarball": f"https://registry.npmjs.org/{PACKAGE}/-/dsh-{version}.tgz",
        "integrity": f"sha512-{digest}",
    }


def install_package(prefix: Path, version: str):
    """Use the same manifest and entry point layout for baseline and candidates."""
    package = prefix / "node_modules" / PACKAGE
    (package / "lib").mkdir(parents=True)
    (package / "lib/bin.js").touch()
    (package / "package.json").write_text(
        json.dumps({"name": PACKAGE, "version": version})
    )


class Launch(NamedTuple):
    """One listener recorded after a successful bind."""

    pid: int
    port: int

    @property
    def title(self):
        """Distinguish documents even when a replacement reuses the same port."""
        return f"DeepSeek Harness {self.pid}"


class Runtime:
    """Put every executable, launch record and setting under pytest's HOME."""

    def __init__(self, home: Path):
        from common.dsh_runtime import runtime_versions

        self.home = home
        self.dsh = home / "dsh"
        self.builtin = home / "runtime"
        copyfile(__file__, self.dsh).chmod(0o700)
        (home / ".dsh").mkdir()
        node = self.builtin / "node/bin/node"
        node.parent.mkdir(parents=True)
        copyfile(self.dsh, node).chmod(0o700)
        _, self.version = runtime_versions()
        install_package(self.builtin / "dsh", self.version)
        (self.builtin / ".complete").write_text(self.version)
        self.updates = home / UPDATES
        (home / "events").touch()
        self.log = home / "launches"
        self.log.touch()

    def configure(
        self,
        mode: str,
        *,
        auto_update: bool | None = False,
        channel: str = "rc",
    ):
        self.mode = mode
        settings = self.home / "config/glib-2.0/settings/keyfile"
        settings.parent.mkdir(parents=True, exist_ok=True)
        update = (
            ""
            if auto_update is None
            else f"builtin-auto-update={str(auto_update).lower()}\n"
        )
        settings.write_text(
            "[io/github/leavers/dsh-adw]\n"
            f"default-mode='{mode}'\n"
            f"user-dsh-path='{self.dsh}'\n"
            "manual-url='http://127.0.0.1:3080/'\n"
            f"update-channel='{channel}'\n"
            f"{update}"
        )

    def events(self):
        return (self.home / "events").read_text().splitlines()

    def launches(self):
        return [
            Launch(int(pid), int(port))
            for pid, port in (
                line.split() for line in self.log.read_text().splitlines()
            )
        ]

    def stop(self, instance: Launch, sig: signal.Signals = signal.SIGKILL):
        return self.stop_pid(instance.pid, sig)

    def stop_pid(self, pid: int, sig: signal.Signals = signal.SIGKILL):
        """Signal only a child executing this test's own dsh or node script."""
        try:
            fd = os.pidfd_open(pid)
        except ProcessLookupError:
            return False
        try:
            args = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
            scripts = (self.dsh, self.builtin / "node/bin/node")
            if not any(
                Path(os.fsdecode(arg)).resolve() in scripts
                for arg in args
                if arg.startswith(b"/")
            ):
                return False
            signal.pidfd_send_signal(fd, sig)
            return bool(select.select([fd], [], [], 3)[0])
        except FileNotFoundError, ProcessLookupError:
            return False
        finally:
            os.close(fd)

    @contextmanager
    def external(self, *, foreign: bool = False, auth: bool = False, port: int = 3080):
        """Start a separately owned listener on the requested port."""
        from common.a11y import wait_for

        program = self.dsh
        if foreign:
            program = self.home / "unrelated"
            program.symlink_to(self.dsh)
        args = [program, "web", "--port", str(port)]
        if auth:
            args.append("--auth")
        with Popen(
            args, env=os.environ | {"HOME": str(self.home)}, stdout=DEVNULL
        ) as process:
            try:
                instance = Launch(process.pid, port)
                wait_for(lambda: instance in self.launches(), "external listener")
                yield process
            finally:
                process.terminate()


class Handler(BaseHTTPRequestHandler):
    """Match the token redirect, document and authentication markers dsh serves."""

    instance: Launch
    reject = False
    token_only = False
    home: Path

    def delayed_reply(self) -> bool:
        """Hold one anonymous probe while the next window verifies the same child."""
        pending = self.home / "probe-pending"
        try:
            (self.home / "hold-probe").rename(pending)
        except FileNotFoundError:
            return False
        deadline = time.monotonic() + 3
        while pending.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        return True

    def do_GET(self):
        digest = sha256(self.headers["Host"].encode()).digest()
        name = "dsh-auth-" + urlsafe_b64encode(digest).decode().rstrip("=")
        pair = f"{name}={self.instance.pid}"
        cookies = self.headers.get("Cookie", "").split("; ")
        authenticated = any(c.startswith(name + "=") for c in cookies)
        challenge = (self.home / "challenge").exists()
        if (self.home / "drop").exists():
            return
        if (
            Path(sys.argv[0]).name == "unrelated"
            or (challenge and authenticated)
            or (not authenticated and self.path == "/" and self.delayed_reply())
        ):
            self.send_response(200)
            body = b"<title>Unrelated service</title>"
        elif self.path in ("/?token=fixture", "/?token=fixture&tab=one"):
            self.send_response(303)
            self.send_header("Location", "/")
            self.send_header("Set-Cookie", f"{pair}; Path=/; HttpOnly")
            body = b""
        elif (
            self.reject
            or challenge
            or (self.token_only and pair not in cookies)
            or (
                not authenticated
                and ("--auth" in sys.argv or (self.home / "auth").exists())
            )
        ):
            self.send_response(401)
            body = b"dsh web authentication required"
        else:
            self.send_response(200)
            body = f"<title>{self.instance.title}</title>".encode()
            if self.path == "/?tab=one":
                body += b"<script>document.title=location.search+location.hash</script>"
        self.send_header("Content-Type", "text/html")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object):
        pass


def record(home: Path, action: str, version: str):
    """Record which version Node ran even when the child never bound a port."""
    with (home / "events").open("a") as log:
        log.write(f"{action} {version}\n")


def npm(home: Path):
    """Resolve and install only inside this fixture's unpublished staging tree."""
    stage = Path.cwd()
    if stage != home / UPDATES / ".staging":
        raise RuntimeError("Expected isolated npm workspace")
    manifest = json.loads((stage / "package.json").read_text())
    version = manifest["dependencies"][PACKAGE]
    lock = stage / "package-lock.json"
    if sys.argv[2:4] == ["install", "--package-lock-only"]:
        record(home, "resolve", version)
        dist = distribution(version)
        packages = {
            "": manifest,
            f"node_modules/{PACKAGE}": {
                "version": version,
                "resolved": dist["tarball"],
                "integrity": dist["integrity"],
            },
        }
        lock.write_text(json.dumps({"lockfileVersion": 3, "packages": packages}))
    elif sys.argv[2] == "ci" and lock.is_file():
        record(home, "ci", version)
        if (home / "hold-ci").exists():
            signal.alarm(30)
            (home / "ci-pid").write_text(str(os.getpid()))
            while (home / "hold-ci").exists():
                time.sleep(0.02)
        install_package(stage, version)
    else:
        raise RuntimeError("Unexpected npm invocation")


def configure_web(home: Path, entry: Path, version: str) -> None:
    """Record the launch and apply the failure requested for this run."""
    record(home, "web", version)
    candidate = entry.is_relative_to(home / UPDATES)
    if not candidate and (home / "fail-baseline").exists():
        sys.exit(1)
    Handler.token_only = candidate and (home / "token-only").exists()
    if candidate:
        Handler.reject = (home / "reject-trial").exists()


def run():
    """npm replaces HOME, so locate controls via the copied script."""
    script = Path(__file__).resolve()
    node = script.name == "node"
    home = script.parents[3] if node else script.parent
    if not (home / "launches").is_file():
        raise RuntimeError("Expected isolated runtime fixture")
    if node:
        entry = Path(sys.argv[1]).resolve()
        if entry.name == "npm-cli.js":
            return npm(home)
        package = entry.parents[1]
        version = json.loads((package / "package.json").read_text())["version"]
        if sys.argv[2:] == ["--version"]:
            record(home, "version", version)
            print(version)
            return
        if sys.argv[2:5] != ["web", "--no-open", "--port"]:
            raise RuntimeError("Unexpected dsh invocation")
        configure_web(home, entry, version)
    port = int(sys.argv[sys.argv.index("--port") + 1])
    data = Path(os.environ.get("DSH_HOME", home / ".dsh")).resolve()
    if not data.is_relative_to(home):
        raise RuntimeError("Expected isolated dsh data")
    (data / ".credentials.yaml").write_text(
        "records:\n  client-connection/browser-session:\n    payload:\n"
        f"      secret: {'A' * 43}\n"
    )
    signal.signal(signal.SIGUSR1, lambda *_: sys.exit(0))
    Handler.home = home
    Handler.instance = Launch(os.getpid(), port)
    with ThreadingHTTPServer(("127.0.0.1", port), Handler) as server:
        with (home / "launches").open("a") as log:
            log.write(f"{Handler.instance.pid} {port}\n")
        while (home / "hold-launch").exists():
            time.sleep(0.02)
        print(f"dsh web: http://127.0.0.1:{port}/?token=fixture", flush=True)
        server.serve_forever()


if __name__ == "__main__":
    run()
