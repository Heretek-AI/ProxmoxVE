"""Tests for the status dashboard renderer (docs/STATUS.md + status.json).

R2 contract: only ``heretek-exclusive`` apps are tracked, with fields
``status`` (UNTESTED | PASS | FAIL_*), ``needs_detap``, ``commit_sha``,
``tested_at`` and ``lane``.  Apps without an exact-SHA result are UNTESTED.
"""

from __future__ import annotations

import inspect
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
MANIFEST = {
    "schema_version": 2,
    "apps": {
        "alpha": {"scope": "heretek-exclusive", "needs_detap": False},
        "beta": {"scope": "heretek-exclusive", "needs_detap": True},
        "gamma": {"scope": "heretek-exclusive", "needs_detap": False},
        "upstream-one": {"scope": "upstream-ignored", "needs_detap": False},
    },
}
# Partial matrix: gamma has no result yet and must stay UNTESTED.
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
    ],
}
ENTRY_KEYS = {"status", "classification", "needs_detap", "commit_sha", "tested_at", "lane"}


def test_generate_partial_outputs_only_exclusive_with_required_shape() -> None:
    markdown, status_map, summary = gs.generate(MATRIX, MANIFEST, run_id="run-123")
    assert set(status_map) == {"alpha", "beta", "gamma"}
    for entry in status_map.values():
        assert set(entry) == ENTRY_KEYS
    assert status_map["alpha"] == {
        "status": "PASS",
        "classification": "PASS",
        "needs_detap": False,
        "commit_sha": SHA,
        "tested_at": "2026-12-25T01:00:00Z",
        "lane": "fast",
    }
    assert status_map["beta"]["status"] == "FAIL_404"
    assert status_map["beta"]["classification"] == "FAIL_404"
    assert status_map["beta"]["needs_detap"] is True
    assert status_map["gamma"]["status"] == "UNTESTED"
    assert status_map["gamma"]["classification"] == "UNTESTED"
    assert status_map["gamma"]["commit_sha"] is None
    assert status_map["gamma"]["tested_at"] is None
    assert status_map["gamma"]["lane"] is None
    assert summary["total"] == 3
    assert summary["tested"] == 2
    assert summary["passed"] == 1
    assert summary["failed"] == 1
    assert summary["untested"] == 1
    assert summary["failure_breakdown"] == {"FAIL_404": 1, "PASS": 1, "UNTESTED": 1}
    assert SHA in markdown
    assert "1 PASS / 1 FAIL" in markdown
    assert "Untested:** 1" in markdown
    assert "`FAIL_404` | 1" in markdown
    assert "run-123" in markdown
    assert "upstream-one" not in markdown.split("## App results", 1)[1]


def test_all_untested_without_matrix() -> None:
    markdown, status_map, summary = gs.generate(None, MANIFEST)
    assert summary["commit_sha"] is None
    assert summary["tested"] == 0
    assert summary["untested"] == 3
    assert all(entry["status"] == "UNTESTED" for entry in status_map.values())
    assert "none yet" in markdown


def test_extra_or_upstream_result_fails_closed() -> None:
    extra = dict(MATRIX)
    extra["results"] = [*MATRIX["results"], {"app": "upstream-one", "classification": "PASS"}]
    with pytest.raises(ValueError, match="heretek-exclusive"):
        gs.generate(extra, MANIFEST)
    unknown = dict(MATRIX)
    unknown["results"] = [*MATRIX["results"], {"app": "delta", "classification": "PASS"}]
    with pytest.raises(ValueError, match="heretek-exclusive"):
        gs.generate(unknown, MANIFEST)


def test_duplicate_result_fails_closed() -> None:
    dup = dict(MATRIX)
    dup["results"] = [*MATRIX["results"], dict(MATRIX["results"][0])]
    with pytest.raises(ValueError, match="duplicate"):
        gs.generate(dup, MANIFEST)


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

    def run_cli(*extra: str) -> subprocess.CompletedProcess:
        return subprocess.run(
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
                *extra,
            ],
            capture_output=True,
            text=True,
            check=False,
        )

    result = run_cli()
    assert result.returncode == 0, result.stderr
    summary = json.loads(result.stdout)
    assert summary["total"] == 3
    assert summary["untested"] == 1
    assert md.is_file() and SHA in md.read_text(encoding="utf-8")
    status_data = json.loads(status_json.read_text(encoding="utf-8"))
    assert set(status_data) == {"alpha", "beta", "gamma"}
    assert status_data["alpha"]["status"] == "PASS"
    assert status_data["gamma"]["status"] == "UNTESTED"

    # --all-untested is mutually exclusive with --input.
    both = subprocess.run(
        [sys.executable, str(script), "--input", str(inp), "--all-untested"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert both.returncode == 2


def test_expanded_failure_categories_render_in_markdown_and_json() -> None:
    manifest = {
        "schema_version": 3,
        "apps": {
            "app-systemd": {"scope": "heretek-exclusive", "needs_detap": False},
            "app-ratelimit": {"scope": "heretek-exclusive", "needs_detap": False},
            "app-5xx": {"scope": "heretek-exclusive", "needs_detap": False},
            "app-apt": {"scope": "heretek-exclusive", "needs_detap": False},
            "app-build": {"scope": "heretek-exclusive", "needs_detap": False},
            "app-update": {"scope": "heretek-exclusive", "needs_detap": False},
        },
    }
    categories = [
        ("app-systemd", "FAIL_SYSTEMD"),
        ("app-ratelimit", "FAIL_RATE_LIMIT"),
        ("app-5xx", "FAIL_TRANSIENT_5XX"),
        ("app-apt", "FAIL_APT"),
        ("app-build", "FAIL_BUILD"),
        ("app-update", "FAIL_UPDATE"),
    ]
    matrix = {
        "commit_sha": SHA,
        "results": [
            {
                "app": slug,
                "classification": cat,
                "lane": "pve-test-fast",
                "duration_seconds": 15,
                "finished_at": "2026-12-25T02:00:00Z",
            }
            for slug, cat in categories
        ],
    }

    markdown, status_map, summary = gs.generate(matrix, manifest, run_id="run-expanded")
    assert summary["total"] == 6
    assert summary["tested"] == 6
    assert summary["passed"] == 0
    assert summary["failed"] == 6
    for slug, cat in categories:
        assert status_map[slug]["status"] == cat
        assert status_map[slug]["classification"] == cat
        assert set(status_map[slug]) == ENTRY_KEYS
        assert summary["failure_breakdown"][cat] == 1
        assert f"`{cat}` | 1" in markdown
        assert f"| `{slug}` | {cat} | `{cat}` |" in markdown


def test_update_manifest_from_matrix_when_supported(tmp_path: Path) -> None:
    script = DASHBOARD_DIR / "generate_status.py"
    help_proc = subprocess.run(
        [sys.executable, str(script), "--help"],
        capture_output=True,
        text=True,
        check=True,
    )
    has_cli_flag = "--update-manifest" in help_proc.stdout
    helper = getattr(gs, "update_manifest_from_matrix", None)

    v3_manifest = {
        "schema_version": 3,
        "upstream_ref": "c" * 40,
        "apps": {
            "alpha": {
                "scope": "heretek-exclusive",
                "needs_detap": False,
                "uses_homebrew_tap": False,
                "status": "UNTESTED",
                "lane": None,
                "commit_sha": None,
                "tested_at": None,
            },
            "beta": {
                "scope": "heretek-exclusive",
                "needs_detap": False,
                "uses_homebrew_tap": False,
                "status": "UNTESTED",
                "lane": None,
                "commit_sha": None,
                "tested_at": None,
            },
            "gamma": {
                "scope": "heretek-exclusive",
                "needs_detap": False,
                "uses_homebrew_tap": False,
                "status": "UNTESTED",
                "lane": None,
                "commit_sha": None,
                "tested_at": None,
            },
        },
    }
    matrix = {
        "commit_sha": SHA,
        "results": [
            {
                "app": "alpha",
                "classification": "PASS",
                "lane": "pve-test-fast",
                "finished_at": "2026-12-25T03:00:00Z",
            },
            {
                "app": "beta",
                "classification": "FAIL_SYSTEMD",
                "lane": "pve-test-slow",
                "finished_at": "2026-12-25T03:01:00Z",
            },
        ],
    }

    if callable(helper):
        params = list(inspect.signature(helper).parameters)
        if "matrix" in params and "manifest" in params:
            updated = helper(matrix=matrix, manifest=v3_manifest)
        else:
            updated = helper(v3_manifest, matrix)
        assert updated["apps"]["alpha"]["status"] == "PASS"
        assert updated["apps"]["alpha"]["commit_sha"] == SHA
        assert updated["apps"]["alpha"]["lane"] == "fast"
        assert updated["apps"]["beta"]["status"] == "FAIL_SYSTEMD"
        assert updated["apps"]["beta"]["lane"] == "slow"
        assert updated["apps"]["gamma"]["status"] == "UNTESTED"

    if has_cli_flag:
        inp = tmp_path / "matrix.json"
        manifest_path = tmp_path / "manifest.json"
        md_path = tmp_path / "STATUS.md"
        json_path = tmp_path / "status.json"
        inp.write_text(json.dumps({"run_id": "run-upd", "result": matrix}), encoding="utf-8")
        manifest_path.write_text(json.dumps(v3_manifest), encoding="utf-8")
        proc = subprocess.run(
            [
                sys.executable,
                str(script),
                "--input",
                str(inp),
                "--manifest",
                str(manifest_path),
                "--status-md",
                str(md_path),
                "--status-json",
                str(json_path),
                "--update-manifest",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
        persisted = json.loads(manifest_path.read_text(encoding="utf-8"))
        assert persisted["apps"]["alpha"]["status"] == "PASS"
        assert persisted["apps"]["beta"]["status"] == "FAIL_SYSTEMD"
        assert persisted["apps"]["gamma"]["status"] == "UNTESTED"
