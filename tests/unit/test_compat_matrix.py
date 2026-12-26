"""Unit tests for compat_matrix.py matrix verification and apply."""

from __future__ import annotations

import base64
import importlib.util
import json
import subprocess
import sys
from pathlib import Path

import pytest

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


def write_matrix(tmp_path: Path, clients: list[dict]) -> tuple[Path, Path]:
    data = {"schema": 1, "updated_at": "2026-12-24T00:00:00Z", "clients": clients}
    mp = tmp_path / "matrix.json"
    sp = tmp_path / "matrix.json.sig"
    cm.write_atomic(mp, (json.dumps(data, indent=2) + "\n").encode())
    return mp, sp


def row(client: str, recommended: str, versions: list[str]) -> dict:
    return {
        "client": client,
        "recommended": recommended,
        "dsh": [
            {
                "version": v,
                "channel": cm.channel_of(v),
                "tested_at": "2026-12-24T00:00:00Z",
            }
            for v in versions
        ],
    }


def test_semver_channel_and_recommended_rules() -> None:
    assert cm.channel_of("1.2.3") == "stable"
    assert cm.channel_of("1.2.3-rc.5") == "rc"
    assert cm.channel_of("0.4.0-alpha.1") == "alpha"
    assert cm.channel_of("0.4.0-beta") == "beta"
    assert cm.channel_of("0.3.0-nightly.2") == "dev"
    assert cm.channel_of("0.3.0-rc2") == "dev"
    assert (
        cm.pick_recommended(row("0.0.9", "0.2.0", ["0.2.0", "0.3.0-rc.1"])["dsh"])
        == "0.2.0"
    )
    assert (
        cm.pick_recommended(row("0.0.9", "0.3.0-rc.1", ["0.3.0-rc.1"])["dsh"])
        == "0.3.0-rc.1"
    )
    alpha_only = row("0.0.9", "", ["0.4.0-alpha.1"])["dsh"]
    assert cm.pick_recommended(alpha_only, None) is None
    with pytest.raises(ValueError):
        cm.semver_key("1.2.3-rc.01")
    with pytest.raises(ValueError):
        cm.semver_key("1.2.3+build")


def test_sign_verify_and_tamper_rejection(tmp_path: Path, keypair: tuple) -> None:
    key, _, pub_path = keypair
    mp, sp = write_matrix(tmp_path, [row("0.0.9", "0.2.2-rc.5", ["0.2.2-rc.5"])])
    cm.sign_matrix(str(mp), str(sp), str(pub_path), str(key))
    data = cm.verify_matrix(str(mp), str(sp), str(pub_path))
    assert data["clients"][0]["client"] == "0.0.9"
    # verify_matrix works for test keys without repo pubkey anchor checks.
    mp.write_text(mp.read_text() + "\n")
    with pytest.raises(RuntimeError, match="signature verification failed"):
        cm.verify_matrix(str(mp), str(sp), str(pub_path))


def test_schema_rejects_bad_channel_order_and_recommended(tmp_path: Path) -> None:
    bad = row("0.0.9", "0.9.0", ["0.2.0"])
    with pytest.raises(ValueError):
        cm.verify_schema({"schema": 1, "updated_at": "t", "clients": [bad]})
    bad_ch = row("0.0.9", "0.2.0", ["0.2.0"])
    bad_ch["dsh"][0]["channel"] = "alpha"
    with pytest.raises(ValueError):
        cm.verify_schema({"schema": 1, "updated_at": "t", "clients": [bad_ch]})
    unsorted = [row("0.0.10", "0.2.0", ["0.2.0"]), row("0.0.9", "0.2.0", ["0.2.0"])]
    with pytest.raises(ValueError):
        cm.verify_schema({"schema": 1, "updated_at": "t", "clients": unsorted})


def test_apply_records_only_passes_in_matrix_and_failures_in_attempted(
    tmp_path: Path,
) -> None:
    data = {
        "schema": 1,
        "updated_at": "2026-12-24T00:00:00Z",
        "clients": [row("0.0.9", "0.2.0", ["0.2.0"])],
    }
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
    merged, issues = cm.apply_results(data, attempted, results, "2026-12-24T02:00:00Z")
    assert [r["client"] for r in merged["clients"]] == [
        "0.0.9"
    ]  # alpha-only new row excluded
    r9 = merged["clients"][0]
    assert [e["version"] for e in r9["dsh"]] == ["0.2.0", "0.3.0-rc.1"]
    assert r9["recommended"] == "0.2.0"  # highest stable preserved
    assert {(f["client"], f["dsh"]) for f in attempted["failed"]} == {
        ("0.0.9", "0.3.0-alpha.1")
    }
    assert issues[0]["dsh"] == "0.3.0-alpha.1"
    assert len(issues[0]["clients"]) == 1
    # Re-running a forced version that passes clears it from attempted.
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


def test_discover_respects_attempted_and_force_dsh(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.chdir(ROOT)
    ledger = tmp_path / "attempted.json"
    ledger.write_text(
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
    monkeypatch.setattr(cm, "DEFAULT_ATTEMPTED", str(ledger))
    monkeypatch.setattr(
        cm, "target_clients", lambda include_current: (["0.0.9"], ["0.0.9"])
    )
    monkeypatch.setattr(
        cm,
        "fetch_json",
        lambda url, timeout=60: {"versions": {"0.9.9-rc.1": {}, "0.2.2-rc.5": {}}},
    )
    out = tmp_path / "discover.json"
    rc = cm.main(["discover", "--out", str(out), "--max-pairs", "5"])
    assert rc == 0
    payload = json.loads(out.read_text())
    assert not [
        p
        for p in payload["pairs"]
        if p["client"] == "0.0.9" and p["dsh"] == "0.9.9-rc.1"
    ]
    cm.main(
        ["discover", "--out", str(out), "--max-pairs", "5", "--force-dsh", "0.9.9-rc.1"]
    )
    payload = json.loads(out.read_text())
    assert any(
        p["client"] == "0.0.9" and p["dsh"] == "0.9.9-rc.1" for p in payload["pairs"]
    )
