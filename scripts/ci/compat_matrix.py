#!/usr/bin/env python3
"""Build, verify, and update the signed dsh compatibility matrix."""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

SCHEMA = 1
MAX_BYTES = 1024 * 1024
MAX_ROWS = 512
NODE_VERSION = "26.13.1"
NODE_DIST = f"node-v{NODE_VERSION}"
PACKAGE = "@deepseek-ai/dsh"
PACKUMENT_URL = "https://registry.npmjs.org/@deepseek-ai%2fdsh"
GITHUB_REPO = "leavers/dsh-adw"
SEMVER_RE = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$"
)
PUBKEY_PREFIX = bytes.fromhex("302a300506032b6570032100")
DEFAULT_MATRIX = "data/compact/matrix.json"
DEFAULT_SIG = "data/compact/matrix.json.sig"
DEFAULT_PUBKEY = "data/compact/public_key.b64"
DEFAULT_ATTEMPTED = "compat/attempted.json"
ROOT = Path(__file__).resolve().parents[2]
MATRIX_PATH = str(ROOT / DEFAULT_MATRIX)
SIG_PATH = str(ROOT / DEFAULT_SIG)
PUBKEY_PATH = str(ROOT / DEFAULT_PUBKEY)
ATTEMPTED_PATH = str(ROOT / DEFAULT_ATTEMPTED)
BUILTIN_PATH = ROOT / "src/connect/builtin_dsh.zig"
FLATPAK_PKG_PATH = ROOT / "flatpak/package.json"
FLATPAK_LOCK_PATH = ROOT / "flatpak/package-lock.json"
ZIG_PUBKEY_RE = re.compile(r'public_key_b64:\s*\[:0\]const u8\s*=\s*"([^"]+)"')
DSH_VERSION_RE = re.compile(r'^const dsh_version = "([^"]+)";', re.MULTILINE)
DSH_INTEGRITY_RE = re.compile(r'^const dsh_integrity = "([^"]+)";', re.MULTILINE)


def utc_now() -> str:
    """Return current UTC time formatted as ISO-8601 seconds."""
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def semver_key(version: str) -> tuple:
    """Parse a canonical semver string into a sortable key tuple."""
    if not isinstance(version, str) or not (1 <= len(version.encode("utf-8")) <= 95):
        raise ValueError(f"invalid version length: {version!r}")
    match = SEMVER_RE.match(version)
    if not match:
        raise ValueError(f"invalid semver: {version!r}")
    core = (int(match.group(1)), int(match.group(2)), int(match.group(3)))
    pre = match.group(4)
    if pre is None:
        return core, (1,)
    parts = pre.split(".")
    for part in parts:
        if part.isdigit() and len(part) > 1 and part.startswith("0"):
            raise ValueError(f"leading zero in prerelease: {version!r}")
    return core, (0, tuple((0, int(p)) if p.isdigit() else (1, p) for p in parts))


def channel_of(version: str) -> str:
    """Classify a version into stable/rc/beta/alpha/dev."""
    semver_key(version)
    pre = version.split("-", 1)[1] if "-" in version else None
    if pre is None:
        return "stable"
    first = pre.split(".", 1)[0]
    return first if first in ("rc", "alpha", "beta") else "dev"


def pick_recommended(dsh_list: list[dict], old: str | None = None) -> str | None:
    """Pick highest stable/rc, else a still-valid previous recommendation."""
    versions = [entry["version"] for entry in dsh_list]
    for kind in ("stable", "rc"):
        candidates = [v for v in versions if channel_of(v) == kind]
        if candidates:
            return max(candidates, key=semver_key)
    return old if old and old in versions else None


def build_zon_version() -> str:
    """Read the client version from build.zig.zon."""
    text = Path("build.zig.zon").read_text(encoding="utf-8")
    match = re.search(r'\.version\s*=\s*"([^"]+)"', text)
    if not match:
        raise RuntimeError("cannot find .version in build.zig.zon")
    return match.group(1)


def verify_schema(data: dict) -> None:
    """Validate matrix JSON structure, ordering, channels, and recommendations."""
    if not isinstance(data, dict) or set(data) != {"schema", "updated_at", "clients"}:
        raise ValueError("matrix top-level keys must be schema, updated_at, clients")
    if (
        data["schema"] != SCHEMA
        or not isinstance(data["updated_at"], str)
        or not data["updated_at"]
    ):
        raise ValueError("invalid schema or updated_at")
    clients = data["clients"]
    if not isinstance(clients, list) or not (1 <= len(clients) <= MAX_ROWS):
        raise ValueError("clients must contain 1..512 rows")
    keys = [semver_key(row["client"]) for row in clients]
    if len(keys) != len(set(keys)) or keys != sorted(keys):
        raise ValueError("clients must be sorted strictly by semver without duplicates")
    for row in clients:
        verify_row(row)


def verify_row(row: dict) -> None:
    """Validate one client row and its sorted verified dsh entries."""
    if not isinstance(row, dict) or set(row) != {"client", "recommended", "dsh"}:
        raise ValueError("client row keys must be client, recommended, dsh")
    dsh = row["dsh"]
    if not isinstance(dsh, list) or not (1 <= len(dsh) <= MAX_ROWS):
        raise ValueError(f"row {row['client']} dsh must have 1..512 entries")
    dkeys = [semver_key(entry["version"]) for entry in dsh]
    if len(dkeys) != len(set(dkeys)) or dkeys != sorted(dkeys):
        raise ValueError(f"row {row['client']} dsh must be sorted strictly by semver")
    versions = []
    for entry in dsh:
        verify_entry(entry)
        versions.append(entry["version"])
    if not isinstance(row["recommended"], str) or row["recommended"] not in versions:
        raise ValueError(f"row {row['client']} recommended must be in dsh")


def verify_entry(entry: dict) -> None:
    """Validate one verified dsh entry's keys, channel, and timestamp."""
    if not isinstance(entry, dict) or set(entry) != {"version", "channel", "tested_at"}:
        raise ValueError("dsh entry keys must be version, channel, tested_at")
    if entry["channel"] != channel_of(entry["version"]):
        raise ValueError(f"bad channel for {entry['version']}")
    if not isinstance(entry["tested_at"], str) or not entry["tested_at"]:
        raise ValueError("tested_at must be a non-empty string")


def read_pubkey_raw(pubkey_path: str) -> bytes:
    """Decode and validate the 32-byte raw Ed25519 public key file."""
    text = Path(pubkey_path).read_text(encoding="utf-8").strip()
    raw = base64.b64decode(text, validate=True)
    if len(raw) != 32 or base64.b64encode(raw).decode("ascii") != text:
        raise ValueError("public_key.b64 must be canonical base64 of 32 bytes")
    return raw


def public_key_pem(pubkey_b64: str, tmpdir: str) -> str:
    """Write an SPKI PEM public key derived from base64 raw bytes."""
    raw = base64.b64decode(pubkey_b64.strip(), validate=True)
    if len(raw) != 32:
        raise ValueError("public key must be 32 raw bytes")
    b64 = base64.b64encode(PUBKEY_PREFIX + raw).decode("ascii")
    path = Path(tmpdir) / "pub.pem"
    path.write_text(
        f"-----BEGIN PUBLIC KEY-----\n{b64}\n-----END PUBLIC KEY-----\n",
        encoding="utf-8",
    )
    return str(path)


def verify_matrix(matrix_path: str, sig_path: str, pubkey_path: str) -> dict:
    """Verify detached Ed25519 signature and schema using only explicit arguments."""
    raw = Path(matrix_path).read_bytes()
    if not (1 <= len(raw) <= MAX_BYTES):
        raise ValueError("matrix size outside 1..1MiB")
    pubkey_b64 = Path(pubkey_path).read_text(encoding="utf-8").strip()
    read_pubkey_raw(pubkey_path)
    sig = base64.b64decode(
        Path(sig_path).read_text(encoding="utf-8").strip(), validate=True
    )
    if len(sig) != 64:
        raise ValueError("signature must decode to 64 bytes")
    with tempfile.TemporaryDirectory() as tmpdir:
        pem = public_key_pem(pubkey_b64, tmpdir)
        sig_bin = Path(tmpdir) / "sig.bin"
        sig_bin.write_bytes(sig)
        abs_matrix = str(Path(matrix_path).resolve())
        cmd = [
            "openssl",
            "pkeyutl",
            "-verify",
            "-rawin",
            "-pubin",
            "-inkey",
            pem,
            "-sigfile",
            str(sig_bin),
            "-in",
            abs_matrix,
        ]
        result = subprocess.run(cmd, capture_output=True)
    if result.returncode != 0:
        raise RuntimeError("matrix signature verification failed")
    data = json.loads(raw)
    verify_schema(data)
    return data


def verify_repo_pubkey(pubkey_path: str = DEFAULT_PUBKEY) -> None:
    """Assert the Zig embedded public key matches the repository public key file."""
    text = Path(ROOT / "src/update/matrix_verify.zig").read_text(encoding="utf-8")
    match = ZIG_PUBKEY_RE.search(text)
    if not match:
        raise RuntimeError("cannot find public_key_b64 in src/update/matrix_verify.zig")
    if match.group(1) != Path(pubkey_path).read_text(encoding="utf-8").strip():
        raise RuntimeError("matrix_verify.zig public key does not match public_key.b64")


def write_atomic(path: str | Path, data: bytes) -> None:
    """Write bytes to a sibling temporary file and rename over the destination."""
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_name(target.name + ".tmp")
    tmp.write_bytes(data)
    os.replace(tmp, target)


def resolve_signing_key(key_file: str | None) -> str:
    """Materialize the Ed25519 private key into a 0600 temporary PEM file."""
    if key_file:
        src = Path(key_file).read_text(encoding="utf-8").strip()
        if "-----BEGIN" not in src:
            src = base64.b64decode(src).decode("utf-8")
    else:
        env_value = os.environ.get("MATRIX_SIGNING_KEY", "")
        if not env_value.strip():
            raise RuntimeError("provide --key-file or MATRIX_SIGNING_KEY to sign")
        src = (
            env_value
            if "-----BEGIN" in env_value
            else base64.b64decode(env_value.strip()).decode("utf-8")
        )
    if "-----BEGIN" not in src:
        raise RuntimeError("signing key is not a PEM Ed25519 private key")
    fd, path = tempfile.mkstemp(prefix="matrix-key-", suffix=".pem")
    try:
        os.write(fd, src.encode("utf-8"))
    finally:
        os.close(fd)
        os.chmod(path, 0o600)
    return path


def sign_matrix(
    matrix_path: str, sig_path: str, pubkey_path: str, key_file: str | None
) -> None:
    """Sign a schema-valid matrix with Ed25519 and self-verify the signature."""
    verify_schema(json.loads(Path(matrix_path).read_bytes()))
    key_path = resolve_signing_key(key_file)
    try:
        result = subprocess.run(
            [
                "openssl",
                "pkeyutl",
                "-sign",
                "-rawin",
                "-inkey",
                key_path,
                "-in",
                matrix_path,
            ],
            capture_output=True,
        )
    finally:
        Path(key_path).unlink(missing_ok=True)
    if result.returncode != 0 or len(result.stdout) != 64:
        raise RuntimeError("openssl Ed25519 signing failed")
    write_atomic(sig_path, base64.b64encode(result.stdout))
    verify_matrix(matrix_path, sig_path, pubkey_path)


def fetch_json(url: str, timeout: int = 60) -> dict:
    """Fetch a JSON document over HTTPS with a no-cache header."""
    req = urllib.request.Request(
        url, headers={"Cache-Control": "no-cache", "User-Agent": "dsh-adw-matrix"}
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read())


def builtin_pin() -> tuple[str, str]:
    """Read the built-in dsh version and SRI integrity from builtin_dsh.zig."""
    text = BUILTIN_PATH.read_text(encoding="utf-8")
    ver = DSH_VERSION_RE.search(text)
    integ = DSH_INTEGRITY_RE.search(text)
    if not ver or not integ:
        raise RuntimeError(
            "missing dsh_version or dsh_integrity constant in builtin_dsh.zig"
        )
    return ver.group(1), integ.group(1)


def verify_release_data(
    matrix_path: str, sig_path: str, pubkey_path: str, online: bool
) -> tuple[str, str]:
    """Validate signature, schema, and release pin without key anchor check."""
    data = verify_matrix(matrix_path, sig_path, pubkey_path)
    version, integrity = builtin_pin()
    pin = json.loads(FLATPAK_PKG_PATH.read_text(encoding="utf-8"))[
        "dependencies"
    ].get(PACKAGE)
    if pin != version or pin.startswith(("^", "~")):
        raise ValueError(f"flatpak/package.json pin {pin!r} != builtin {version!r}")
    lock = json.loads(FLATPAK_LOCK_PATH.read_text(encoding="utf-8"))
    entry = lock.get("packages", {}).get(f"node_modules/{PACKAGE}", {})
    if entry.get("version") != version or entry.get("integrity") != integrity:
        raise ValueError(
            "flatpak/package-lock.json version/integrity mismatch with builtin_dsh.zig"
        )
    if channel_of(version) not in ("stable", "rc"):
        raise ValueError("builtin pin must be a stable or rc version")
    client = build_zon_version()
    rows = [row for row in data["clients"] if row["client"] == client]
    if not rows or rows[0]["recommended"] != version:
        raise ValueError(f"client row {client} missing or recommended != {version}")
    if online:
        meta = fetch_json(f"{PACKUMENT_URL}/{urllib.parse.quote(version, safe='')}")
        if meta.get("dist", {}).get("integrity") != integrity:
            raise ValueError("online registry dist.integrity mismatch")
    return client, version


def cmd_verify_matrix(args: argparse.Namespace) -> int:
    """Handle verify-matrix."""
    verify_matrix(args.matrix, args.sig, args.pubkey)
    verify_repo_pubkey(args.pubkey)
    count = len(json.loads(Path(args.matrix).read_bytes())["clients"])
    print(f"matrix ok ({count} client rows)")
    return 0


def cmd_verify_release(args: argparse.Namespace) -> int:
    """Handle verify-release."""
    verify_repo_pubkey(args.pubkey)
    client, version = verify_release_data(
        args.matrix, args.sig, args.pubkey, args.online
    )
    print(f"release matrix ok: client={client} pin={version}")
    return 0


def run_checked(cmd: list[str]) -> subprocess.CompletedProcess:
    """Run a command and raise on failure, returning captured output."""
    return subprocess.run(cmd, check=True, capture_output=True, text=True)


def regenerate_flatpak_sources(skip_sources: bool) -> None:
    """Update the Flatpak npm lockfile and optionally flatpak/node-sources.json."""
    run_checked(
        [
            "npm",
            "install",
            "--package-lock-only",
            "--ignore-scripts",
            "--no-audit",
            "--no-fund",
            "--prefix",
            str(ROOT / "flatpak"),
        ]
    )
    if skip_sources:
        return
    generator = shutil.which("flatpak-node-generator")
    cmd = (
        [generator]
        if generator
        else [
            "uv",
            "tool",
            "run",
            "--from",
            "flatpak-node-generator",
            "flatpak-node-generator",
        ]
    )
    run_checked(
        cmd + ["npm", "-o", str(ROOT / "flatpak/node-sources.json"), str(FLATPAK_LOCK_PATH)]
    )


def resolve_bump_target(requested: str | None) -> str:
    """Resolve a target version, defaulting to highest stable else highest rc."""
    if requested:
        if channel_of(requested) not in ("stable", "rc"):
            raise ValueError("target must be stable or rc")
        return requested
    meta = fetch_json(PACKUMENT_URL)
    versions = [v for v in meta.get("versions", {}) if semver_key(v)]
    for kind in ("stable", "rc"):
        group = [v for v in versions if channel_of(v) == kind]
        if group:
            return max(group, key=semver_key)
    raise RuntimeError(
        "no stable or rc dsh release found on npm; pass --version explicitly"
    )


def ensure_node() -> str:
    """Return a verified local Node v26.13.1 directory (shared helper)."""
    sys.path.insert(0, str(ROOT / "scripts/just/src"))
    from dsh_just.common.matrix_test import ensure_node as _ensure

    return _ensure()


def check_node_engine(target: str, node_dir: str) -> None:
    """Verify the candidate package's engines.node accepts fixed Node v26.13.1."""
    node_bin = Path(node_dir).resolve() / "bin"
    env = {**os.environ, "PATH": f"{node_bin}:{os.environ.get('PATH', '')}"}
    result = subprocess.run(
        [
            str(node_bin / "npm"),
            "view",
            f"{PACKAGE}@{target}",
            "engines.node",
            "--json",
        ],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    spec = result.stdout.strip().strip('"')
    if spec:
        check = subprocess.run(
            [
                str(node_bin / "node"),
                "-e",
                "process.exit(require(process.argv[3]).satisfies("
                "process.version, process.argv[2]) ? 0 : 1)",
                "--",
                spec,
                str(
                    Path(node_dir).resolve()
                    / "lib/node_modules/npm/node_modules/semver"
                ),
            ],
            capture_output=True,
        )
        if check.returncode != 0:
            raise RuntimeError(
                f"dsh {target} engines.node ({spec}) rejects Node v{NODE_VERSION}"
            )


def cmd_bump(args: argparse.Namespace) -> int:
    """Handle bump: pin builtin and Flatpak dsh and re-sign matrix."""
    data = verify_matrix(args.matrix, args.sig, args.pubkey)
    target = resolve_bump_target(args.version)
    client = build_zon_version()
    rows = [row for row in data["clients"] if row["client"] == client]
    if not rows or target not in [entry["version"] for entry in rows[0]["dsh"]]:
        raise RuntimeError(
            f"dsh {target} is not verified for {client}; run dsh-matrix first"
        )
    meta = fetch_json(f"{PACKUMENT_URL}/{urllib.parse.quote(target, safe='')}")
    integrity = meta.get("dist", {}).get("integrity", "")
    if not integrity.startswith("sha512-"):
        raise RuntimeError(f"registry returned invalid integrity for {target}")
    check_node_engine(target, ensure_node())
    print(f"bump plan: client={client} dsh={target} dry_run={args.dry_run}")
    if args.dry_run:
        return 0
    builtin_path = BUILTIN_PATH
    new_text, n1 = DSH_VERSION_RE.subn(
        f'const dsh_version = "{target}";', builtin_path.read_text(encoding="utf-8")
    )
    new_text, n2 = DSH_INTEGRITY_RE.subn(
        f'const dsh_integrity = "{integrity}";', new_text
    )
    if n1 != 1 or n2 != 1:
        raise RuntimeError(
            "expected exactly one dsh_version and one dsh_integrity line"
        )
    builtin_path.write_text(new_text, encoding="utf-8")
    pkg_path = FLATPAK_PKG_PATH
    pkg = json.loads(pkg_path.read_text(encoding="utf-8"))
    pkg["dependencies"][PACKAGE] = target
    write_atomic(pkg_path, (json.dumps(pkg, indent=2) + "\n").encode("utf-8"))
    regenerate_flatpak_sources(args.skip_flatpak_sources)
    rows[0]["recommended"] = target
    data["updated_at"] = utc_now()
    write_atomic(
        args.matrix,
        (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode("utf-8"),
    )
    sign_matrix(args.matrix, args.sig, args.pubkey, args.key_file)
    c, v = verify_release_data(args.matrix, args.sig, args.pubkey, False)
    print(
        f"bump complete: client={c} pin={v}; run just check::static and release gates"
    )
    return 0


def load_attempted(path: str | None = None) -> dict:
    """Load and validate the CI attempted-failure ledger."""
    p = Path(path or DEFAULT_ATTEMPTED)
    if not p.exists():
        return {"schema": SCHEMA, "failed": []}
    data = json.loads(p.read_text(encoding="utf-8"))
    if data.get("schema") != SCHEMA or not isinstance(data.get("failed"), list):
        raise ValueError("invalid attempted.json")
    for item in data["failed"]:
        if not isinstance(item, dict) or set(item) != {
            "client",
            "dsh",
            "reason",
            "tested_at",
        }:
            raise ValueError(
                "attempted failed entries require client, dsh, reason, tested_at"
            )
    return data


def target_clients(include_current: bool) -> tuple[list[str], list[str]]:
    """Return latest three release tags plus optional current build version."""
    tags = []
    for tag in run_checked(["git", "tag", "--list"]).stdout.split():
        if re.match(r"^\d+\.\d+\.\d+$", tag):
            semver_key(tag)
            tags.append(tag)
    tags.sort(key=semver_key, reverse=True)
    top = tags[:3]
    current = build_zon_version()
    if include_current and current not in top:
        top.append(current)
    return top or [current], tags


def cmd_discover(args: argparse.Namespace) -> int:
    """Handle discover: emit unverified (client, dsh) pairs."""
    data = verify_matrix(args.matrix, args.sig, args.pubkey)
    attempted = load_attempted(getattr(args, 'attempted', None))
    clients, all_tags = target_clients(args.include_current)
    force = {v.strip() for v in args.force_dsh.split(",") if v.strip()}
    candidates = {
        v for v in fetch_json(PACKUMENT_URL).get("versions", {}) if semver_key(v)
    }
    current = build_zon_version()
    by_client: dict[str, list[str]] = {}
    for client in clients:
        row = next((r for r in data["clients"] if r["client"] == client), None)
        in_matrix = {e["version"] for e in row["dsh"]} if row else set()
        failed = {
            f["dsh"]
            for f in attempted["failed"]
            if f["client"] == client and f["dsh"] not in force
        }
        by_client[client] = sorted(
            candidates - in_matrix - failed, key=semver_key, reverse=True
        )
    total_todo = sum(len(v) for v in by_client.values())
    all_pairs: list[dict] = []
    while len(all_pairs) < args.max_pairs:
        added = False
        for client in clients:
            if by_client[client] and len(all_pairs) < args.max_pairs:
                ref = "HEAD" if client == current and client not in all_tags else client
                all_pairs.append(
                    {"client": client, "dsh": by_client[client].pop(0), "ref": ref}
                )
                added = True
        if not added:
            break
    result = {"clients": clients, "pairs": all_pairs, "total_todo": total_todo}
    if args.out:
        write_atomic(args.out, (json.dumps(result, indent=2) + "\n").encode("utf-8"))
    print(json.dumps(result, indent=2))
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as handle:
            handle.write(f"has_pairs={'true' if all_pairs else 'false'}\n")
            handle.write(
                "matrix="
                + json.dumps({"include": all_pairs}, separators=(",", ":"))
                + "\n"
            )
    return 0


def apply_results(
    data: dict, attempted: dict, results: list[dict], now: str
) -> tuple[dict, list[dict]]:
    """Merge test results into matrix and attempted ledger."""
    failures: dict[tuple[str, str], dict] = {}
    for res in results:
        key = (res["client"], res["dsh"])
        semver_key(res["client"])
        semver_key(res["dsh"])
        if res["ok"]:
            failures.pop(key, None)
        else:
            failures[key] = res
    attempted_map = {
        (f["client"], f["dsh"]): f
        for f in attempted["failed"]
        if (f["client"], f["dsh"]) not in failures
        and not any(
            r["ok"] and (r["client"], r["dsh"]) == (f["client"], f["dsh"])
            for r in results
        )
    }
    for (client, dsh), res in failures.items():
        attempted_map[(client, dsh)] = {
            "client": client,
            "dsh": dsh,
            "reason": str(res.get("reason", "test failed")),
            "tested_at": res.get("tested_at", now),
        }
    for res in results:
        if res["ok"]:
            record_pass(data, attempted_map, res, now)
    data["clients"] = sorted(
        (r for r in data["clients"] if r.get("recommended")),
        key=lambda r: semver_key(r["client"]),
    )
    verify_schema(data)
    data["updated_at"] = now
    attempted["failed"] = sorted(
        attempted_map.values(),
        key=lambda f: (semver_key(f["client"]), semver_key(f["dsh"])),
    )
    return data, build_issue_specs(failures)


def record_pass(data: dict, attempted_map: dict, res: dict, now: str) -> None:
    """Record a passing pair in the matrix and clear attempted."""
    client, dsh = res["client"], res["dsh"]
    attempted_map.pop((client, dsh), None)
    row = next((r for r in data["clients"] if r["client"] == client), None)
    if row is None:
        row = {"client": client, "recommended": "", "dsh": []}
        data["clients"].append(row)
    if dsh not in [e["version"] for e in row["dsh"]]:
        row["dsh"].append(
            {
                "version": dsh,
                "channel": channel_of(dsh),
                "tested_at": res.get("tested_at", now),
            }
        )
        row["dsh"].sort(key=lambda e: semver_key(e["version"]))
    rec = pick_recommended(row["dsh"], row.get("recommended"))
    if rec is not None:
        row["recommended"] = rec


def build_issue_specs(failures: dict) -> list[dict]:
    """Group failed pairs into deduplicated per-dsh issue specs."""
    by_dsh: dict[str, list[dict]] = {}
    for (client, dsh), res in failures.items():
        by_dsh.setdefault(dsh, []).append(
            {"client": client, "reason": str(res.get("reason", "test failed"))}
        )
    specs = []
    for dsh in sorted(by_dsh, key=semver_key, reverse=True):
        clients_info = sorted(by_dsh[dsh], key=lambda c: semver_key(c["client"]))
        rows_md = "\n".join(
            f"| `{c['client']}` | {c['reason']} |" for c in clients_info
        )
        body = (
            f"Compatibility matrix tests failed for dsh `{dsh}`.\n\n"
            f"| Client | Reason |\n|---|---|\n{rows_md}\n"
        )
        specs.append(
            {
                "dsh": dsh,
                "clients": clients_info,
                "title": f"[matrix] dsh {dsh} compatibility failure",
                "body": body,
            }
        )
    return specs


def cmd_apply(args: argparse.Namespace) -> int:
    """Handle apply: merge per-pair result JSONs into matrix.json and attempted.json."""
    data = verify_matrix(args.matrix, args.sig, args.pubkey)
    attempted = load_attempted(getattr(args, 'attempted', None))
    results_dir = Path(args.results_dir)
    latest: dict[tuple[str, str], dict] = {}
    for path in sorted(results_dir.glob("*.json")):
        payload = json.loads(path.read_text(encoding="utf-8"))
        if not (isinstance(payload, dict) and {"client", "dsh", "ok"} <= set(payload)):
            continue
        key = (payload["client"], payload["dsh"])
        if key not in latest or payload.get("tested_at", "") >= latest[key].get(
            "tested_at", ""
        ):
            latest[key] = payload
    merged, issues = apply_results(data, attempted, list(latest.values()), utc_now())
    write_atomic(
        results_dir / "issues.json",
        (json.dumps({"failed": issues}, indent=2) + "\n").encode("utf-8"),
    )
    print(
        f"apply: {len(latest)} results, {len(merged['clients'])} rows, "
        f"{len(issues)} issue group(s)"
    )
    if args.dry_run:
        return 0
    write_atomic(
        args.matrix,
        (json.dumps(merged, ensure_ascii=False, indent=2) + "\n").encode("utf-8"),
    )
    sign_matrix(args.matrix, args.sig, args.pubkey, args.key_file)
    write_atomic(
        DEFAULT_ATTEMPTED, (json.dumps(attempted, indent=2) + "\n").encode("utf-8")
    )
    return 0


def cmd_test(args: argparse.Namespace) -> int:
    """Run the end-to-end matrix compatibility test and record a JSON verdict."""
    sys.path.insert(0, str(ROOT / "scripts/just/src"))
    from dsh_just.common.matrix_test import run_test_command

    return run_test_command(args)


def build_parser() -> argparse.ArgumentParser:
    """Construct the argparse CLI with the six subcommands."""
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    def add_paths(p: argparse.ArgumentParser) -> None:
        """Register common matrix/sig/pubkey path flags on a subparser."""
        for flag, default in (
            ("--matrix", MATRIX_PATH),
            ("--sig", SIG_PATH),
            ("--pubkey", PUBKEY_PATH),
        ):
            p.add_argument(flag, default=default)

    p_bump = sub.add_parser(
        "bump", help="Pin built-in and Flatpak dsh to a verified version"
    )
    add_paths(p_bump)
    for flag in ("--version", "--key-file"):
        p_bump.add_argument(flag)
    for flag in ("--skip-flatpak-sources", "--dry-run"):
        p_bump.add_argument(flag, action="store_true")
    p_bump.set_defaults(func=cmd_bump)

    p_vm = sub.add_parser(
        "verify-matrix", help="Verify matrix signature, schema, and repo key anchor"
    )
    add_paths(p_vm)
    p_vm.set_defaults(func=cmd_verify_matrix)

    p_vr = sub.add_parser(
        "verify-release", help="Verify matrix and built-in/Flatpak pin alignment"
    )
    add_paths(p_vr)
    p_vr.add_argument("--online", action="store_true")
    p_vr.set_defaults(func=cmd_verify_release)

    p_disc = sub.add_parser(
        "discover", help="Compute (client, dsh) pairs to test this round"
    )
    add_paths(p_disc)
    p_disc.add_argument("--out")
    p_disc.add_argument("--max-pairs", type=int, default=24)
    p_disc.add_argument("--force-dsh", default="")
    p_disc.add_argument("--include-current", action="store_true")
    p_disc.add_argument("--attempted", default=None)
    p_disc.set_defaults(func=cmd_discover)

    p_test = sub.add_parser("test", help="Test one (client, dsh) pair end-to-end")
    for flag in ("--client", "--dsh"):
        p_test.add_argument(flag, required=True)
    for flag in ("--ref", "--tag-ref", "--client-prefix"):
        p_test.add_argument(flag)
    p_test.add_argument("--mode", choices=["manual", "builtin"], default="manual")
    p_test.add_argument("--result-json", required=True)
    p_test.set_defaults(func=cmd_test)

    p_apply = sub.add_parser(
        "apply", help="Merge test results into matrix and attempted ledger"
    )
    add_paths(p_apply)
    p_apply.add_argument("--results-dir", required=True)
    p_apply.add_argument("--key-file")
    p_apply.add_argument("--dry-run", action="store_true")
    p_apply.add_argument("--attempted", default=None)
    p_apply.set_defaults(func=cmd_apply)
    return parser


def main(argv: list[str] | None = None) -> int:
    """CLI entry point with concise error reporting."""
    args = build_parser().parse_args(argv)
    try:
        return int(args.func(args))
    except Exception as exc:  # noqa: BLE001 - CLI boundary reports all failures cleanly
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
