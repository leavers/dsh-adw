"""Unit tests for compat_matrix.py schema, selectors, signing, archive, and apply."""

from __future__ import annotations

import base64
import importlib.util
import json
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

pytestmark = [
    pytest.mark.domain_matrix,
    pytest.mark.tier_core,
    pytest.mark.focus_correctness,
    pytest.mark.suite_unit,
]

ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = ROOT / "scripts" / "ci" / "compat_matrix.py"
spec = importlib.util.spec_from_file_location("compat_matrix", SCRIPT_PATH)
assert spec and spec.loader
cm = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = cm
spec.loader.exec_module(cm)


@pytest.fixture()
def keypair(tmp_path: Path) -> tuple[Path, str, Path]:
    key = tmp_path / "ed25519.pem"
    subprocess.run(
        ["openssl", "genpkey", "-algorithm", "Ed25519", "-out", str(key)], check=True
    )
    raw = subprocess.run(
        ["openssl", "pkey", "-in", str(key), "-pubout", "-outform", "DER"],
        check=True,
        capture_output=True,
    ).stdout[-32:]
    b64 = base64.b64encode(raw).decode("ascii")
    pub_path = tmp_path / "public_key.b64"
    pub_path.write_text(b64 + "\n")
    return key, b64, pub_path


def write_matrix(
    tmp_path: Path, mapping: dict[str, list[str]], *, transpose: bool = True
) -> tuple[Path, Path]:
    data = cm.build_matrix_doc(mapping, "2026-12-24T00:00:00Z", transpose=transpose)
    mp = tmp_path / "matrix.json"
    sp = tmp_path / "matrix.json.sig"
    cm.write_atomic(mp, (json.dumps(data, indent=2) + "\n").encode())
    return mp, sp


def test_semver_and_channel_rules() -> None:
    assert cm.channel_of("1.2.3") == "stable"
    assert cm.channel_of("1.2.3-rc.5") == "rc"
    assert cm.channel_of("0.4.0-alpha.1") == "alpha"
    assert cm.channel_of("0.4.0-beta") == "beta"
    assert cm.channel_of("0.3.0-nightly.2") == "dev"
    assert cm.channel_of("0.3.0-rc2") == "dev"
    for bad in (
        "1.2.3-rc.01",
        "1.2.3+build",
        "1.2.3\n",
        "0.3.0-rc2",
        "0.3.0-rc.1.2",
        "18446744073709551616.0.1",
        "0.3.0-rc.18446744073709551616",
        "1\u0662.0.0",
    ):
        with pytest.raises(ValueError):
            cm.semver_key(bad)


def test_selector_half_open_prerelease_negation_and_compaction() -> None:
    universe = [
        "0.2.2-rc.1",
        "0.2.3-alpha.2",
        "0.3.0",
        "0.4.0-alpha.1",
        "0.4.0-rc.1",
        "0.4.0",
    ]
    # Strict SemVer 2.0.0 half-open [0.3.0, 0.4.0) includes 0.4.0-alpha.1 and -rc.1.
    assert cm.expand_selector(["0.3.0..0.4.0"], universe) == [
        "0.3.0",
        "0.4.0-alpha.1",
        "0.4.0-rc.1",
    ]
    # Negative always wins regardless of order.
    assert cm.expand_selector(["!0.4.0-rc.1", "0.3.0..0.4.0"], universe) == [
        "0.3.0",
        "0.4.0-alpha.1",
    ]
    # Omitted bounds evaluate strictly against the enumerated universe.
    assert cm.expand_selector([".."], universe) == universe
    assert cm.expand_selector(["..0.3.0"], universe) == ["0.2.2-rc.1", "0.2.3-alpha.2"]
    assert cm.expand_selector(["0.4.0.."], universe) == ["0.4.0"]
    # Token count limit matches Zig parseSelectorMask (max_rows * 2).
    assert cm.expand_selector([".."] * (cm.MAX_ROWS * 2), universe) == universe
    with pytest.raises(ValueError):
        cm.expand_selector([".."] * (cm.MAX_ROWS * 2 + 1), universe)
    # Compaction round-trips cleanly and emits short negation selectors.
    assert cm.compress_selector(universe, universe) == [".."]
    missing_one = [v for v in universe if v != "0.2.3-alpha.2"]
    assert cm.compress_selector(missing_one, universe) == ["..", "!0.2.3-alpha.2"]
    for subset in (
        ["0.3.0"],
        ["0.2.2-rc.1", "0.2.3-alpha.2"],
        ["0.3.0", "0.4.0-alpha.1", "0.4.0-rc.1"],
        missing_one,
        universe,
    ):
        assert (
            cm.expand_selector(cm.compress_selector(subset, universe), universe)
            == subset
        )


def test_transpose_round_trip_and_schema_rejection() -> None:
    mapping = {
        "0.0.7": ["0.2.2-rc.1", "0.2.3-alpha.3", "0.3.0-rc.1"],
        "0.0.8": ["0.2.2-rc.1", "0.2.3-alpha.2", "0.2.3-alpha.3", "0.3.0-rc.1"],
        "0.0.9": ["0.2.2-rc.1", "0.2.3-alpha.2", "0.3.0-rc.1"],
    }
    doc_t = cm.build_matrix_doc(mapping, "2026-12-24T00:00:00Z", transpose=True)
    doc_n = cm.build_matrix_doc(mapping, "2026-12-24T00:00:00Z", transpose=False)
    cm.verify_schema(doc_t)
    cm.verify_schema(doc_n)
    assert cm.normalize_matrix(doc_t) == mapping
    assert cm.normalize_matrix(doc_n) == mapping
    assert doc_t["transpose"] is True
    assert doc_n["transpose"] is False

    invalids = [
        # Legacy format rejected
        {
            "schema": 1,
            "updated_at": "2026-12-24T00:00:00Z",
            "clients": [{"client": "0.0.9", "recommended": "0.3.0", "dsh": []}],
        },
        # Extra key
        {**doc_t, "extra": 1},
        # Boolean schema
        {**doc_t, "schema": True},
        # Float schema
        {**doc_t, "schema": 1.0},
        # Unsorted columns
        {**doc_t, "dsh": list(reversed(doc_t["dsh"]))},
        # Empty selector
        {**doc_t, "clients": {"0.0.9": []}},
        # Unknown exact version
        {**doc_t, "clients": {"0.0.9": ["0.9.9"]}},
        # Reversed range
        {**doc_t, "clients": {"0.0.9": ["0.4.0..0.3.0"]}},
        # Empty resolved set
        {**doc_t, "clients": {"0.0.9": ["0.2.2-rc.1", "!0.2.2-rc.1"]}},
        # Double separator
        {**doc_t, "clients": {"0.0.9": ["0.2.2-rc.1..0.3.0..0.4.0"]}},
    ]
    for bad in invalids:
        with pytest.raises(ValueError):
            cm.verify_schema(bad)


def test_sign_verify_and_tamper_rejection(tmp_path: Path, keypair: tuple) -> None:
    key, _, pub_path = keypair
    mp, sp = write_matrix(tmp_path, {"0.0.9": ["0.2.2-rc.5"]})
    cm.sign_matrix(str(mp), str(sp), str(pub_path), str(key))
    data = cm.verify_matrix(str(mp), str(sp), str(pub_path))
    assert cm.normalize_matrix(data) == {"0.0.9": ["0.2.2-rc.5"]}
    mp.write_text(mp.read_text() + "\n")
    with pytest.raises(RuntimeError, match="signature verification failed"):
        cm.verify_matrix(str(mp), str(sp), str(pub_path))


def test_verify_matrix_rejects_duplicate_json_keys(
    tmp_path: Path, keypair: tuple
) -> None:
    key, _, pub_path = keypair
    raw = (
        '{"schema":1,"updated_at":"2026-12-24T00:00:00Z","transpose":true,'
        '"dsh":["0.3.0"],"clients":{"0.0.9":["0.3.0"],"0.0.9":["0.3.0"]}}\n'
    )
    mp = tmp_path / "matrix.json"
    sp = tmp_path / "matrix.json.sig"
    mp.write_text(raw)
    result = subprocess.run(
        ["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", str(key), "-in", str(mp)],
        check=True,
        capture_output=True,
    )
    sp.write_text(base64.b64encode(result.stdout).decode("ascii") + "\n")
    with pytest.raises(ValueError, match="duplicate"):
        cm.verify_matrix(str(mp), str(sp), str(pub_path))


def test_verify_release_decoupled_from_unreleased_client_row(
    tmp_path: Path, keypair: tuple, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.chdir(ROOT)
    key, _, pub_path = keypair
    # Matrix intentionally lacks client 99.0.0 and lacks any recommended field.
    mp, sp = write_matrix(tmp_path, {"0.0.9": ["0.2.2-rc.5"]})
    cm.sign_matrix(str(mp), str(sp), str(pub_path), str(key))
    monkeypatch.setattr(cm, "build_zon_version", lambda: "99.0.0")
    client, pin = cm.verify_release_data(str(mp), str(sp), str(pub_path), False)
    assert client == "99.0.0"
    assert pin == cm.builtin_pin()[0]


def test_rolling_window_evicts_to_archive(tmp_path: Path) -> None:
    mapping = {f"0.0.{i}": [f"0.2.{j}" for j in range(1, 5)] for i in range(1, 13)}
    retained, evicted = cm.apply_rolling_window(mapping, max_clients=10, max_dsh=3)
    assert list(retained) == [f"0.0.{i}" for i in range(3, 13)]
    assert all(vers == ["0.2.2", "0.2.3", "0.2.4"] for vers in retained.values())
    assert evicted["0.0.1"] == ["0.2.1", "0.2.2", "0.2.3", "0.2.4"]
    assert evicted["0.0.2"] == ["0.2.1", "0.2.2", "0.2.3", "0.2.4"]
    assert evicted["0.0.3"] == ["0.2.1"]
    archive_path = tmp_path / "compat/archive/matrix.json"
    cm.merge_archive(archive_path, evicted)
    saved = json.loads(archive_path.read_text())
    assert saved["schema"] == 1
    assert saved["clients"]["0.0.1"] == ["0.2.1", "0.2.2", "0.2.3", "0.2.4"]
    assert saved["clients"]["0.0.3"] == ["0.2.1"]
    # Empty eviction must not create a file.
    untouched = tmp_path / "unused/archive.json"
    cm.merge_archive(untouched, {})
    assert not untouched.exists()


def test_apply_records_passes_including_alpha_and_clears_attempted() -> None:
    data = cm.build_matrix_doc({"0.0.9": ["0.2.0"]}, "2026-12-24T00:00:00Z")
    attempted = {
        "schema": 1,
        "failed": [
            {
                "client": "0.0.9",
                "dsh": "0.3.0-alpha.1",
                "reason": "old",
                "tested_at": "x",
            }
        ],
    }
    results = [
        {
            "client": "0.0.9",
            "dsh": "0.3.0-rc.1",
            "ok": True,
            "reason": "",
            "tested_at": "2026-12-24T01:00:00Z",
        },
        {
            "client": "0.0.9",
            "dsh": "0.3.0-alpha.1",
            "ok": False,
            "reason": "engines.node",
            "tested_at": "2026-12-24T01:01:00Z",
        },
        {
            "client": "0.0.10",
            "dsh": "0.4.0-alpha.1",
            "ok": True,
            "reason": "",
            "tested_at": "2026-12-24T01:02:00Z",
        },
    ]
    merged, issues, evicted = cm.apply_results(
        data, attempted, results, "2026-12-24T02:00:00Z"
    )
    assert evicted == {}
    norm = cm.normalize_matrix(merged)
    assert norm == {
        "0.0.9": ["0.2.0", "0.3.0-rc.1"],
        "0.0.10": ["0.4.0-alpha.1"],
    }
    assert {(f["client"], f["dsh"]) for f in attempted["failed"]} == {
        ("0.0.9", "0.3.0-alpha.1")
    }
    assert issues[0]["dsh"] == "0.3.0-alpha.1"
    cm.apply_results(
        merged,
        attempted,
        [
            {
                "client": "0.0.9",
                "dsh": "0.3.0-alpha.1",
                "ok": True,
                "reason": "",
                "tested_at": "2026-12-24T03:00:00Z",
            }
        ],
        "2026-12-24T04:00:00Z",
    )
    assert attempted["failed"] == []


def _run_discover(tmp_path: Path, pub: Path, *extra: str) -> tuple[int, dict]:
    out = tmp_path / "discover.json"
    rc = cm.main(
        [
            "discover",
            "--matrix",
            str(tmp_path / "matrix.json"),
            "--sig",
            str(tmp_path / "matrix.json.sig"),
            "--pubkey",
            str(pub),
            "--out",
            str(out),
            "--max-pairs",
            "5",
            *extra,
        ]
    )
    return rc, json.loads(out.read_text())


def _seed_discover_env(
    tmp_path: Path,
    keypair: tuple,
    monkeypatch: pytest.MonkeyPatch,
    candidate: str,
) -> Path:
    monkeypatch.chdir(ROOT)
    key, _, pub = keypair
    monkeypatch.setattr(cm, "DEFAULT_ARCHIVE", str(tmp_path / "archive.json"))
    monkeypatch.setattr(cm, "DEFAULT_ATTEMPTED", str(tmp_path / "attempted.json"))
    monkeypatch.setattr(
        cm, "target_clients", lambda include_current: (["0.0.9"], ["0.0.9"])
    )
    mp, sp = write_matrix(tmp_path, {"0.0.9": ["0.2.2-rc.5"]})
    cm.sign_matrix(str(mp), str(sp), str(pub), str(key))
    monkeypatch.setattr(
        cm,
        "fetch_json",
        lambda url, timeout=60: {"versions": {candidate: {}, "0.2.2-rc.5": {}}},
    )
    return pub


def test_discover_respects_attempted_and_force_dsh(
    tmp_path: Path, keypair: tuple, monkeypatch: pytest.MonkeyPatch
) -> None:
    pub = _seed_discover_env(tmp_path, keypair, monkeypatch, "0.9.9-rc.1")
    (tmp_path / "attempted.json").write_text(
        json.dumps(
            {
                "schema": 1,
                "failed": [
                    {
                        "client": "0.0.9",
                        "dsh": "0.9.9-rc.1",
                        "reason": "engines.node",
                        "tested_at": "t",
                    }
                ],
            }
        )
    )
    rc, payload = _run_discover(tmp_path, pub)
    assert rc == 0
    assert not [
        p
        for p in payload["pairs"]
        if p["client"] == "0.0.9" and p["dsh"] == "0.9.9-rc.1"
    ]
    _, payload = _run_discover(tmp_path, pub, "--force-dsh", "0.9.9-rc.1")
    assert any(
        p["client"] == "0.0.9" and p["dsh"] == "0.9.9-rc.1" for p in payload["pairs"]
    )


def test_discover_skips_archived_entries_unless_forced(
    tmp_path: Path, keypair: tuple, monkeypatch: pytest.MonkeyPatch
) -> None:
    pub = _seed_discover_env(tmp_path, keypair, monkeypatch, "0.1.0")
    cm.merge_archive(tmp_path / "archive.json", {"0.0.9": ["0.1.0"]})
    rc, payload = _run_discover(tmp_path, pub)
    assert rc == 0
    assert payload["pairs"] == []
    _, payload = _run_discover(tmp_path, pub, "--force-dsh", "0.1.0")
    assert any(p["dsh"] == "0.1.0" for p in payload["pairs"])


def _matrix_args(mp: Path, sp: Path, pub: Path) -> list[str]:
    return ["--matrix", str(mp), "--sig", str(sp), "--pubkey", str(pub)]


def _seed_apply_fixture(
    tmp_path: Path, keypair: tuple
) -> tuple[Path, Path, Path, Path, Path]:
    key, _, pub = keypair
    mp, sp = write_matrix(tmp_path, {f"0.0.{i}": ["0.2.2-rc.5"] for i in range(1, 11)})
    cm.sign_matrix(str(mp), str(sp), str(pub), str(key))
    results_dir = tmp_path / "results"
    results_dir.mkdir()
    (results_dir / "pass.json").write_text(
        json.dumps(
            {
                "client": "0.0.11",
                "dsh": "0.2.2-rc.5",
                "ok": True,
                "reason": "",
                "tested_at": "2026-12-24T01:00:00Z",
            }
        )
    )
    return mp, sp, pub, key, results_dir


def _run_apply(
    fixture: tuple[Path, Path, Path, Path, Path], attempted: Path, archive: Path
) -> int:
    mp, sp, pub, key, results_dir = fixture
    return cm.main(
        [
            "apply",
            *_matrix_args(mp, sp, pub),
            "--results-dir",
            str(results_dir),
            "--key-file",
            str(key),
            "--attempted",
            str(attempted),
            "--archive",
            str(archive),
        ]
    )


def test_apply_writes_custom_attempted_and_archive_paths(
    tmp_path: Path, keypair: tuple
) -> None:
    fixture = _seed_apply_fixture(tmp_path, keypair)
    attempted = tmp_path / "custom-attempted.json"
    archive = tmp_path / "custom-archive.json"
    assert _run_apply(fixture, attempted, archive) == 0
    assert attempted.exists()
    assert cm.load_archive(archive) == {"0.0.1": ["0.2.2-rc.5"]}


def test_apply_preserves_matrix_and_sig_when_archive_corrupt(
    tmp_path: Path, keypair: tuple
) -> None:
    fixture = _seed_apply_fixture(tmp_path, keypair)
    mp, sp = fixture[0], fixture[1]
    before_matrix = mp.read_bytes()
    before_sig = sp.read_bytes()
    archive = tmp_path / "bad-archive.json"
    archive.write_text("{corrupt")
    attempted = tmp_path / "attempted.json"
    assert _run_apply(fixture, attempted, archive) == 1
    assert mp.read_bytes() == before_matrix
    assert sp.read_bytes() == before_sig
    assert not attempted.exists()


def test_resolve_bump_target_skips_invalid_semver(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        cm,
        "fetch_json",
        lambda url, timeout=60: {
            "versions": {"0.3.0-rc2": {}, "1.0.0+build": {}, "0.3.0-rc.5": {}}
        },
    )
    assert cm.resolve_bump_target(None) == "0.3.0-rc.5"


def test_cmd_bump_does_not_rewrite_or_resign_matrix(
    tmp_path: Path, keypair: tuple, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.chdir(ROOT)
    key, _, pub = keypair
    mp, sp = write_matrix(tmp_path, {"0.0.9": ["0.3.0-rc.5"]})
    cm.sign_matrix(str(mp), str(sp), str(pub), str(key))
    before_matrix = mp.read_bytes()
    before_sig = sp.read_bytes()
    builtin = tmp_path / "builtin_dsh.zig"
    builtin.write_text(
        'const dsh_version = "0.2.0";\nconst dsh_integrity = "sha512-old";\n'
    )
    pkg = tmp_path / "package.json"
    pkg.write_text(json.dumps({"dependencies": {cm.PACKAGE: "0.2.0"}}))
    lock = tmp_path / "package-lock.json"
    lock.write_text(
        json.dumps(
            {
                "packages": {
                    f"node_modules/{cm.PACKAGE}": {
                        "version": "0.3.0-rc.5",
                        "integrity": "sha512-new",
                    }
                }
            }
        )
    )
    monkeypatch.setattr(cm, "BUILTIN_PATH", builtin)
    monkeypatch.setattr(cm, "FLATPAK_PKG_PATH", pkg)
    monkeypatch.setattr(cm, "FLATPAK_LOCK_PATH", lock)
    monkeypatch.setattr(cm, "build_zon_version", lambda: "0.0.9")
    monkeypatch.setattr(
        cm,
        "fetch_json",
        lambda url, timeout=60: {"dist": {"integrity": "sha512-new"}},
    )
    monkeypatch.setattr(cm, "ensure_node", lambda: str(tmp_path))
    monkeypatch.setattr(cm, "check_node_engine", lambda target, node_dir: None)
    monkeypatch.setattr(cm, "regenerate_flatpak_sources", lambda skip_sources: None)
    monkeypatch.delenv("MATRIX_SIGNING_KEY", raising=False)
    rc = cm.main(
        [
            "bump",
            *_matrix_args(mp, sp, pub),
            "--version",
            "0.3.0-rc.5",
        ]
    )
    assert rc == 0
    assert mp.read_bytes() == before_matrix
    assert sp.read_bytes() == before_sig
    assert 'const dsh_version = "0.3.0-rc.5";' in builtin.read_text()
    assert json.loads(pkg.read_text())["dependencies"][cm.PACKAGE] == "0.3.0-rc.5"


def test_check_node_engine_reads_spec_and_semver_argv(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Ensure node -e receives engines.node and semver path at argv[1]/argv[2]."""
    node = shutil.which("node")
    if not node:
        pytest.skip("node not installed")
    node_bin = tmp_path / "bin"
    node_bin.mkdir()
    (node_bin / "node").symlink_to(node)
    semver_dir = tmp_path / "lib/node_modules/npm/node_modules/semver"
    semver_dir.mkdir(parents=True)
    (semver_dir / "index.js").write_text(
        "exports.satisfies = (version, spec) => "
        "spec === '^24.22.3 || >=26.13.1' && version.startsWith('v');\n",
        encoding="utf-8",
    )
    real_run = subprocess.run

    def make_fake_run(spec_json: str) -> Any:
        def fake_run(
            cmd: list[str], *args: Any, **kwargs: Any
        ) -> subprocess.CompletedProcess[Any]:
            if Path(cmd[0]).name == "npm":
                return subprocess.CompletedProcess(
                    cmd, 0, stdout=f"{spec_json}\n", stderr=""
                )
            return real_run(cmd, *args, **kwargs)

        return fake_run

    monkeypatch.setattr(cm.subprocess, "run", make_fake_run('"^24.22.3 || >=26.13.1"'))
    cm.check_node_engine("0.4.0-rc.1", str(tmp_path))

    monkeypatch.setattr(cm.subprocess, "run", make_fake_run('">=99.0.0"'))
    with pytest.raises(RuntimeError, match="rejects Node"):
        cm.check_node_engine("0.4.0-rc.1", str(tmp_path))
