"""Black-box tests for the local agent pre-gate validator (pregate.py)."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

FACTORY_DIR = Path(__file__).resolve().parents[1]
PREGATE_SCRIPT = FACTORY_DIR / "pregate.py"


def _git(cwd: Path, *args: str) -> None:
    subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        capture_output=True,
        text=True,
        check=True,
    )


def _make_fixture_repo(tmp_path: Path) -> Path:
    repo = tmp_path / "repo"
    (repo / "ct" / "headers").mkdir(parents=True)
    (repo / "install").mkdir(parents=True)
    (repo / "frontend" / "public" / "json").mkdir(parents=True)
    (repo / "heretek" / "factory" / "tests").mkdir(parents=True)
    (repo / "heretek" / "factory" / "harness").mkdir(parents=True)

    shutil.copy2(FACTORY_DIR / "tests" / "test_manifest.py", repo / "heretek" / "factory" / "tests" / "test_manifest.py")
    shutil.copy2(FACTORY_DIR / "harness" / "classify_failure.py", repo / "heretek" / "factory" / "harness" / "classify_failure.py")
    shutil.copy2(FACTORY_DIR / "pyproject.toml", repo / "heretek" / "factory" / "pyproject.toml")

    for path, content in {
        "ct/libosmos.sh": '#!/usr/bin/env bash\necho "libosmos ct"\n',
        "install/libosmos-install.sh": '#!/usr/bin/env bash\necho "libosmos install"\n',
        "install/libosmos-update.sh": '#!/usr/bin/env bash\necho "libosmos update"\n',
        "ct/demo.sh": '#!/usr/bin/env bash\necho "demo ct"\n',
        "install/demo-install.sh": '#!/usr/bin/env bash\necho "demo install"\n',
    }.items():
        (repo / path).write_text(content, encoding="utf-8")

    (repo / "frontend" / "public" / "json" / "metadata.json").write_text(
        json.dumps({"categories": [{"id": 1, "name": "Tools", "slug": "tools", "sort_order": 1}]}),
        encoding="utf-8",
    )
    (repo / "frontend" / "public" / "json" / "github-versions.json").write_text(
        json.dumps({"versions": [{"slug": "demo", "version": "1.0.0"}]}),
        encoding="utf-8",
    )
    (repo / "frontend" / "public" / "json" / "libosmos.json").write_text(
        json.dumps(
            {
                "name": "Libosmos",
                "slug": "libosmos",
                "categories": [1],
                "install_methods": [{"type": "default"}],
            }
        ),
        encoding="utf-8",
    )
    (repo / "frontend" / "public" / "json" / "demo.json").write_text(
        json.dumps(
            {
                "name": "Demo",
                "slug": "demo",
                "categories": [1],
                "install_methods": [{"type": "default"}],
            }
        ),
        encoding="utf-8",
    )

    manifest = {
        "schema_version": 3,
        "upstream_ref": "a" * 40,
        "generated_at": "2026-12-25T00:00:00Z",
        "source_commit": "b" * 40,
        "scope_values": ["heretek-exclusive", "upstream-ignored"],
        "classification_values": ["heretek-override", "heretek-exclusive"],
        "apps": {
            "libosmos": {
                "classification": "heretek-exclusive",
                "scope": "heretek-exclusive",
                "kind": "app",
                "ct_script": "ct/libosmos.sh",
                "install_script": "install/libosmos-install.sh",
                "support_files": ["install/libosmos-update.sh"],
                "frontend_json": "frontend/public/json/libosmos.json",
                "needs_detap": False,
                "uses_homebrew_tap": False,
                "status": "UNTESTED",
                "lane": None,
                "commit_sha": None,
                "tested_at": None,
                "source_issue": None,
            },
            "demo": {
                "classification": "heretek-exclusive",
                "scope": "heretek-exclusive",
                "kind": "app",
                "ct_script": "ct/demo.sh",
                "install_script": "install/demo-install.sh",
                "frontend_json": "frontend/public/json/demo.json",
                "needs_detap": False,
                "uses_homebrew_tap": False,
                "status": "UNTESTED",
                "lane": None,
                "commit_sha": None,
                "tested_at": None,
                "source_issue": None,
            },
        },
    }
    (repo / "heretek" / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    _git(repo, "init", "-q")
    _git(repo, "config", "user.name", "Test")
    _git(repo, "config", "user.email", "test@example.com")
    _git(repo, "add", ".")
    _git(repo, "commit", "-q", "-m", "init")
    return repo


def _run_pregate(repo: Path, *extra: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(PREGATE_SCRIPT), "--repo-root", str(repo), "--app", "demo", *extra],
        capture_output=True,
        text=True,
        check=False,
    )


def test_pregate_valid_repo_passes(tmp_path: Path) -> None:
    repo = _make_fixture_repo(tmp_path)
    proc = _run_pregate(repo, "--require-no-tap", "--json")
    assert proc.returncode == 0, proc.stdout + proc.stderr
    payload = json.loads(proc.stdout)
    assert payload["ok"] is True
    assert payload["errors"] == []


def test_pregate_rejects_clear_text_http_literal(tmp_path: Path) -> None:
    repo = _make_fixture_repo(tmp_path)
    (repo / "ct" / "demo.sh").write_text(
        '#!/usr/bin/env bash\necho "open http://${IP}:8080"\n',
        encoding="utf-8",
    )
    proc = _run_pregate(repo, "--require-no-tap", "--json")
    assert proc.returncode != 0
    payload = json.loads(proc.stdout)
    assert any("clear-text http://" in err for err in payload["errors"])


def test_pregate_ignores_clear_text_url_in_shell_comment(tmp_path: Path) -> None:
    repo = _make_fixture_repo(tmp_path)
    (repo / "ct" / "demo.sh").write_text(
        '#!/usr/bin/env bash\necho "ready" # docs at http://example.com/docs\n',
        encoding="utf-8",
    )
    proc = _run_pregate(repo, "--require-no-tap", "--json")
    assert proc.returncode == 0, proc.stdout + proc.stderr


def test_pregate_ignores_unchanged_support_file_clear_text_url(tmp_path: Path) -> None:
    repo = _make_fixture_repo(tmp_path)
    support = repo / "install" / "libosmos-update.sh"
    support.write_text(
        '#!/usr/bin/env bash\nbind=127.0.0.1\nport=8080\nhealth="http://${bind}:${port}/health"\necho "$health"\n',
        encoding="utf-8",
    )
    _git(repo, "add", "install/libosmos-update.sh")
    _git(repo, "commit", "-q", "-m", "support probe")
    proc = subprocess.run(
        [sys.executable, str(PREGATE_SCRIPT), "--repo-root", str(repo), "--app", "libosmos", "--require-no-tap", "--json"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr


def test_pregate_bash_syntax_error_fails(tmp_path: Path) -> None:
    repo = _make_fixture_repo(tmp_path)
    (repo / "ct" / "demo.sh").write_text("#!/usr/bin/env bash\nif [ 1 -eq 1 ; then\n", encoding="utf-8")

    proc = _run_pregate(repo, "--require-no-tap", "--json")
    assert proc.returncode != 0
    payload = json.loads(proc.stdout)
    assert payload["ok"] is False
    assert payload["errors"]
    assert any("ct/demo.sh" in err or "bash" in err.lower() for err in payload["errors"])


def test_pregate_shellcheck_warning_fails(tmp_path: Path) -> None:
    if shutil.which("shellcheck") is None:
        pytest.skip("shellcheck not installed")
    repo = _make_fixture_repo(tmp_path)
    (repo / "install" / "demo-install.sh").write_text(
        '#!/usr/bin/env bash\nUNUSED_VAR="value"\necho "demo"\n',
        encoding="utf-8",
    )

    proc = _run_pregate(repo, "--require-no-tap", "--json")
    assert proc.returncode != 0
    payload = json.loads(proc.stdout)
    assert payload["ok"] is False
    assert any("shellcheck" in err.lower() or "SC2034" in err for err in payload["errors"])


def test_pregate_tap_reference_fails_when_require_no_tap(tmp_path: Path) -> None:
    repo = _make_fixture_repo(tmp_path)
    (repo / "install" / "demo-install.sh").write_text(
        '#!/usr/bin/env bash\ncurl -fsSL "https://github.com/Heretek-AI/homebrew-tap/releases/download/v1/demo.tgz" -o /tmp/demo.tgz\n',
        encoding="utf-8",
    )

    proc = _run_pregate(repo, "--require-no-tap", "--json")
    assert proc.returncode != 0
    payload = json.loads(proc.stdout)
    assert payload["ok"] is False
    assert payload["errors"]


@pytest.mark.parametrize("case", ["missing", "malformed", "slug_mismatch", "missing_keys"])
def test_pregate_invalid_or_missing_frontend_json_fails(tmp_path: Path, case: str) -> None:
    repo = _make_fixture_repo(tmp_path)
    json_path = repo / "frontend" / "public" / "json" / "demo.json"

    if case == "missing":
        json_path.unlink()
    elif case == "malformed":
        json_path.write_text("{not valid json", encoding="utf-8")
    elif case == "slug_mismatch":
        json_path.write_text(
            json.dumps(
                {
                    "name": "Demo",
                    "slug": "wrong-slug",
                    "categories": [1],
                    "install_methods": [{"type": "default"}],
                }
            ),
            encoding="utf-8",
        )
    elif case == "missing_keys":
        json_path.write_text(json.dumps({"slug": "demo"}), encoding="utf-8")

    proc = _run_pregate(repo, "--require-no-tap", "--json")
    assert proc.returncode != 0
    payload = json.loads(proc.stdout)
    assert payload["ok"] is False
    assert payload["errors"]


def test_pregate_json_output_shape(tmp_path: Path) -> None:
    repo = _make_fixture_repo(tmp_path)
    ok_proc = _run_pregate(repo, "--json")
    ok_data = json.loads(ok_proc.stdout)
    assert isinstance(ok_data, dict)
    assert ok_data["ok"] is True
    assert isinstance(ok_data["errors"], list)

    (repo / "ct" / "demo.sh").write_text("#!/usr/bin/env bash\nif true; then\n", encoding="utf-8")
    bad_proc = _run_pregate(repo, "--json")
    bad_data = json.loads(bad_proc.stdout)
    assert isinstance(bad_data, dict)
    assert bad_data["ok"] is False
    assert isinstance(bad_data["errors"], list) and len(bad_data["errors"]) >= 1
