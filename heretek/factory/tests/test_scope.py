"""Tests for heretek-exclusive scope selection (R2)."""

from __future__ import annotations

import json
import sys
from pathlib import Path

import subprocess

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
FACTORY_DIR = REPO_ROOT / "heretek" / "factory"
if str(FACTORY_DIR) not in sys.path:
    sys.path.insert(0, str(FACTORY_DIR))

import scope  # noqa: E402

MANIFEST = {
    "schema_version": 2,
    "apps": {
        "alpha": {"scope": "heretek-exclusive", "needs_detap": False, "status": "UNTESTED"},
        "beta": {"scope": "heretek-exclusive", "needs_detap": True, "status": "UNTESTED"},
        "gamma": {"scope": "heretek-exclusive", "needs_detap": False, "status": "UNTESTED"},
        "upstream-one": {"scope": "upstream-ignored", "needs_detap": False, "status": "UNTESTED"},
        "unscoped": {"needs_detap": False, "status": "UNTESTED"},
    },
}


def test_select_all_exclusive_sorted() -> None:
    assert scope.select_apps(MANIFEST) == ["alpha", "beta", "gamma"]


def test_select_excludes_detap_when_asked() -> None:
    assert scope.select_apps(MANIFEST, include_detap=False) == ["alpha", "gamma"]


def test_requested_order_preserved_and_filtered() -> None:
    selected = scope.select_apps(
        MANIFEST, ["beta", "upstream-one", "unknown-app", "alpha", "beta", "unscoped"]
    )
    assert selected == ["beta", "alpha"]


def test_partition_requested() -> None:
    eligible, ignored, unknown = scope.partition_requested(
        MANIFEST, ["alpha", "upstream-one", "nope"]
    )
    assert eligible == ["alpha"]
    assert ignored == ["upstream-one"]
    assert unknown == ["nope"]


def test_cli_dry_run_prints_only_exclusive(tmp_path: Path, capsys: pytest.CaptureFixture) -> None:
    manifest_path = tmp_path / "manifest.json"
    manifest_path.write_text(json.dumps(MANIFEST), encoding="utf-8")
    assert scope.main(["--manifest", str(manifest_path), "--dry-run"]) == 0
    assert capsys.readouterr().out.splitlines() == ["alpha", "beta", "gamma"]
    assert scope.main(["--manifest", str(manifest_path), "--dry-run", "--exclude-detap"]) == 0
    assert capsys.readouterr().out.splitlines() == ["alpha", "gamma"]


def test_orchestrator_dry_run_without_sdk(tmp_path: Path) -> None:
    manifest_path = tmp_path / "manifest.json"
    manifest_path.write_text(json.dumps(MANIFEST), encoding="utf-8")
    result = subprocess.run(
        [
            sys.executable,
            str(FACTORY_DIR / "worker_orchestrator.py"),
            "trigger",
            "--dry-run",
            "--manifest",
            str(manifest_path),
            "--apps",
            "beta,upstream-one,alpha",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["beta", "alpha"]
