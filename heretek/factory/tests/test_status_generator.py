"""Tests for the status dashboard renderer (docs/STATUS.md + status.json)."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
DASHBOARD_DIR = REPO_ROOT / "heretek" / "dashboard"
if str(DASHBOARD_DIR) not in sys.path:
    sys.path.insert(0, str(DASHBOARD_DIR))

import generate_status as gs  # noqa: E402

SHA = "a" * 40
MANIFEST = {"schema_version": 1, "apps": {"alpha": {}, "beta": {}, "gamma": {}}}
MATRIX = {
    "commit_sha": SHA,
    "results": [
        {
            "app": "alpha",
            "classification": "PASS",
            "lane": "pve-test-fast",
            "duration_seconds": 10,
            "finished_at": "2026-12-25T01:00:00Z",
        },
        {
            "app": "beta",
            "classification": "FAIL_404",
            "lane": "pve-test-slow",
            "duration_seconds": 20,
            "finished_at": "2026-12-25T01:01:00Z",
        },
        {
            "app": "gamma",
            "classification": "FAIL_STDIN",
            "lane": "pve-test-fast",
            "duration_seconds": 30,
            "finished_at": "2026-12-25T01:02:00Z",
        },
    ],
}


def test_generate_outputs_all_manifest_apps_with_required_shape() -> None:
    markdown, status_map, summary = gs.generate(MATRIX, MANIFEST, run_id="run-123")
    assert set(status_map) == set(MANIFEST["apps"])
    for slug, entry in status_map.items():
        assert set(entry) == {"status", "commit_sha", "tested_at", "lane"}
        assert entry["commit_sha"] == SHA
        assert entry["status"] in {"PASS", "FAIL"}
        assert entry["lane"] in {"fast", "slow"}
    assert status_map["alpha"]["status"] == "PASS"
    assert status_map["alpha"]["lane"] == "fast"
    assert status_map["beta"]["status"] == "FAIL"
    assert summary["total"] == 3
    assert summary["passed"] == 1
    assert summary["failed"] == 2
    assert summary["failure_breakdown"] == {"FAIL_404": 1, "FAIL_STDIN": 1, "PASS": 1}
    assert summary["tested_at"] == "2026-12-25T01:02:00Z"
    assert SHA in markdown
    assert "1 PASS / 2 FAIL" in markdown
    assert "`FAIL_404` | 1" in markdown
    assert "run-123" in markdown


def test_missing_or_extra_apps_fail_closed() -> None:
    missing = dict(MATRIX)
    missing["results"] = MATRIX["results"][:2]
    with pytest.raises(ValueError, match="100%"):
        gs.generate(missing, MANIFEST)
    extra = dict(MATRIX)
    extra["results"] = [*MATRIX["results"], {"app": "delta", "classification": "PASS"}]
    with pytest.raises(ValueError, match="100%"):
        gs.generate(extra, MANIFEST)


def test_expected_sha_mismatch_fails() -> None:
    with pytest.raises(ValueError, match="does not match expected SHA"):
        gs.generate(MATRIX, MANIFEST, expected_sha="b" * 40)


def test_commit_mismatch_between_matrix_and_app_fails() -> None:
    bad = dict(MATRIX)
    bad["results"] = [dict(item) for item in MATRIX["results"]]
    bad["results"][0]["commit_sha"] = "b" * 40
    with pytest.raises(ValueError, match="!= matrix commit"):
        gs.generate(bad, MANIFEST)


def test_cli_writes_markdown_and_json(tmp_path: Path) -> None:
    inp = tmp_path / "matrix-results.json"
    manifest = tmp_path / "manifest.json"
    md = tmp_path / "docs" / "STATUS.md"
    status_json = tmp_path / "status.json"
    inp.write_text(json.dumps({"run_id": "run-cli", "result": MATRIX}), encoding="utf-8")
    manifest.write_text(json.dumps(MANIFEST), encoding="utf-8")
    script = DASHBOARD_DIR / "generate_status.py"
    result = subprocess.run(
        [
            sys.executable,
            str(script),
            "--input",
            str(inp),
            "--manifest",
            str(manifest),
            "--status-md",
            str(md),
            "--status-json",
            str(status_json),
            "--expected-sha",
            SHA,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    summary = json.loads(result.stdout)
    assert summary["total"] == 3
    assert md.is_file() and SHA in md.read_text(encoding="utf-8")
    status_data = json.loads(status_json.read_text(encoding="utf-8"))
    assert set(status_data) == {"alpha", "beta", "gamma"}
    assert status_data["alpha"]["status"] == "PASS"

    partial = json.loads(inp.read_text(encoding="utf-8"))
    partial["result"]["results"] = partial["result"]["results"][:1]
    inp.write_text(json.dumps(partial), encoding="utf-8")
    failed = subprocess.run(
        [sys.executable, str(script), "--input", str(inp), "--manifest", str(manifest), "--status-md", str(md), "--status-json", str(status_json)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert failed.returncode == 2
    assert "100%" in failed.stderr
