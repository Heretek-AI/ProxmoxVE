"""Tests for the factory PR reconciler / merge train."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

FACTORY_DIR = Path(__file__).resolve().parents[1]
if str(FACTORY_DIR) not in sys.path:
    sys.path.insert(0, str(FACTORY_DIR))

import pr_reconciler as rec  # noqa: E402


def _git(cwd: Path, *args: str) -> str:
    proc = subprocess.run(
        ["git", *args], cwd=str(cwd), capture_output=True, text=True, check=True
    )
    return proc.stdout.strip()


def _entry(status: str = "PASS") -> dict[str, Any]:
    return {
        "classification": "heretek-exclusive",
        "scope": "heretek-exclusive",
        "kind": "app",
        "needs_detap": False,
        "uses_homebrew_tap": False,
        "status": status,
        "lane": "fast",
        "commit_sha": "a" * 40,
        "tested_at": "2026-12-26T00:00:00Z",
        "source_issue": None,
    }


def _manifest(apps: dict[str, Any]) -> dict[str, Any]:
    return {"schema_version": 3, "apps": apps}


def test_merge_manifest_delta_preserves_non_overlapping_apps() -> None:
    base = _manifest({"old": _entry()})
    pr = _manifest({"old": _entry(), "newapp": _entry("PASS")})
    main = _manifest({"old": _entry(), "otherapp": _entry("PASS")})
    merged = rec.merge_manifest_delta(base, pr, main)
    assert set(merged["apps"]) == {"old", "newapp", "otherapp"}
    assert merged["apps"]["newapp"]["status"] == "PASS"


def test_merge_manifest_delta_updates_changed_app_and_detects_same_app_conflict() -> None:
    base = _manifest({"alpha": _entry("FAIL_OTHER")})
    pr = _manifest({"alpha": _entry("PASS")})
    main = _manifest({"alpha": _entry("FAIL_OTHER")})
    merged = rec.merge_manifest_delta(base, pr, main)
    assert merged["apps"]["alpha"]["status"] == "PASS"

    base2 = _manifest({"alpha": _entry("FAIL_OTHER")})
    pr2 = _manifest({"alpha": _entry("PASS")})
    main2 = _manifest({"alpha": _entry("FAIL_BUILD")})
    with pytest.raises(rec.ReconcileConflict):
        rec.merge_manifest_delta(base2, pr2, main2)


def test_evaluate_required_check_state() -> None:
    required = ["Static gates", "CodeQL"]
    runs = [
        {"id": 1, "name": "Static gates", "status": "completed", "conclusion": "success"},
        {"id": 2, "name": "CodeQL", "status": "completed", "conclusion": "success"},
    ]
    assert rec.evaluate_required_check_state(required, runs, [])["state"] == "pass"

    pending_runs = [
        {"id": 1, "name": "Static gates", "status": "completed", "conclusion": "success"},
        {"id": 2, "name": "CodeQL", "status": "in_progress", "conclusion": None},
    ]
    assert rec.evaluate_required_check_state(required, pending_runs, [])["state"] == "pending"

    failed_runs = [
        {"id": 1, "name": "Static gates", "status": "completed", "conclusion": "failure"},
        {"id": 2, "name": "CodeQL", "status": "completed", "conclusion": "success"},
    ]
    assert rec.evaluate_required_check_state(required, failed_runs, [])["state"] == "fail"

    statuses = [{"context": "Static gates", "state": "success", "updated_at": "2026-01-01T00:00:00Z"}]
    assert rec.evaluate_required_check_state(["Static gates"], [], statuses)["state"] == "pass"


def test_next_pr_action_prioritizes_reconcile_before_checks() -> None:
    assert rec.next_pr_action(mergeable=True, mergeable_state="behind", checks_state="pass") == "reconcile"
    assert rec.next_pr_action(mergeable=False, mergeable_state="dirty", checks_state="pass") == "reconcile"
    assert rec.next_pr_action(mergeable=True, mergeable_state="clean", checks_state="pending") == "wait"
    assert rec.next_pr_action(mergeable=True, mergeable_state="clean", checks_state="fail") == "skip"
    assert rec.next_pr_action(mergeable=True, mergeable_state="clean", checks_state="pass") == "ready"
    assert rec.next_pr_action(mergeable=None, mergeable_state="unknown", checks_state="pass") == "wait"


def test_desired_issue_label_changes() -> None:
    add, remove, close = rec.desired_issue_label_changes(
        {"upstream-request", "upstream-rejected", "factory:in-progress"},
        has_open_pr=True,
        active_intake=False,
        shipped_pass=False,
    )
    assert add == ["factory:pr-open"]
    assert remove == ["factory:in-progress"]
    assert close is False

    add, remove, close = rec.desired_issue_label_changes(
        {"upstream-request", "factory:pr-open"},
        has_open_pr=False,
        active_intake=False,
        shipped_pass=True,
    )
    assert add == []
    assert remove == ["factory:pr-open"]
    assert close is True

    add, remove, close = rec.desired_issue_label_changes(
        {"upstream-request", "factory:in-progress"},
        has_open_pr=False,
        active_intake=True,
        shipped_pass=False,
    )
    assert remove == []
    assert close is False


def test_reconcile_issue_labels_closes_shipped_and_clears_stale_pr_labels(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    issues = [
        {
            "number": 1,
            "body": '<!-- heretek-intake: {"app_name":"Foo","slug":"foo","source_repo":"a/foo"} -->',
            "labels": [{"name": "factory:pr-open"}],
        },
        {
            "number": 2,
            "body": '<!-- heretek-intake: {"app_name":"Bar","slug":"bar","source_repo":"a/bar"} -->',
            "labels": [{"name": "factory:in-progress"}],
        },
    ]
    updates: list[tuple[int, list[str], list[str]]] = []
    closed: list[int] = []

    monkeypatch.setattr(rec, "fetch_open_intake_issues", lambda **kwargs: issues)
    monkeypatch.setattr(rec, "fetch_open_factory_prs", lambda **kwargs: [])
    monkeypatch.setattr(
        rec,
        "update_issue_labels",
        lambda number, *, add=None, remove=None, repo=None, token=None: updates.append(
            (number, list(add or []), list(remove or []))
        ),
    )
    monkeypatch.setattr(
        rec,
        "close_issue",
        lambda number, **kwargs: closed.append(number),
    )
    summary = rec.reconcile_issue_labels(
        "Heretek-AI/ProxmoxVE",
        "tok",
        manifest=_manifest({"foo": _entry("PASS")}),
        active_intake=False,
    )
    assert summary["closed"] == [1]
    assert closed == [1]
    assert updates == [(2, [], ["factory:in-progress"])]


def _make_repo_fixture(tmp_path: Path) -> dict[str, Any]:
    origin = tmp_path / "origin.git"
    _git(tmp_path, "init", "--bare", "-q", str(origin))
    work = tmp_path / "seed"
    _git(tmp_path, "clone", "-q", str(origin), str(work))
    _git(work, "checkout", "-q", "-b", "main")
    _git(work, "config", "user.name", "Test")
    _git(work, "config", "user.email", "test@example.com")
    (work / "heretek" / "dashboard").mkdir(parents=True)
    (work / "heretek" / "dashboard" / "generate_status.py").write_text(
        (FACTORY_DIR.parents[1] / "heretek" / "dashboard" / "generate_status.py").read_text(
            encoding="utf-8"
        ),
        encoding="utf-8",
    )
    (work / "frontend" / "public" / "json").mkdir(parents=True)
    (work / "docs").mkdir()
    (work / "heretek" / "manifest.json").write_text(
        json.dumps(_manifest({"baseapp": _entry()}), indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    _git(work, "add", "--", "heretek")
    _git(work, "commit", "-q", "-m", "seed")
    _git(work, "push", "-q", "origin", "HEAD:refs/heads/main")
    main_seed = _git(work, "rev-parse", "HEAD")

    # Feature branch adds newapp to manifest + app files.
    _git(work, "checkout", "-q", "-b", "factory/issue-1-newapp")
    manifest = _manifest({"baseapp": _entry(), "newapp": _entry("PASS")})
    (work / "heretek" / "manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    (work / "ct").mkdir()
    (work / "install").mkdir()
    (work / "ct" / "newapp.sh").write_text("#!/usr/bin/env bash\necho newapp\n", encoding="utf-8")
    (work / "install" / "newapp-install.sh").write_text("#!/usr/bin/env bash\necho newapp\n", encoding="utf-8")
    (work / "frontend" / "public" / "json" / "newapp.json").write_text('{"slug":"newapp"}\n', encoding="utf-8")
    _git(work, "add", "--", "heretek/manifest.json", "ct/newapp.sh", "install/newapp-install.sh", "frontend/public/json/newapp.json")
    _git(work, "commit", "-q", "-m", "add newapp")
    feature_sha = _git(work, "rev-parse", "HEAD")
    _git(work, "push", "-q", "origin", "HEAD:refs/heads/factory/issue-1-newapp")

    # Main advances with another app.
    _git(work, "checkout", "-q", "main")
    main_manifest = _manifest({"baseapp": _entry(), "otherapp": _entry("PASS")})
    (work / "heretek" / "manifest.json").write_text(
        json.dumps(main_manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    _git(work, "add", "--", "heretek/manifest.json")
    _git(work, "commit", "-q", "-m", "add otherapp on main")
    main_sha = _git(work, "rev-parse", "HEAD")
    _git(work, "push", "-q", "origin", "HEAD:refs/heads/main")
    assert main_seed != main_sha
    return {"origin": origin, "feature_sha": feature_sha, "main_sha": main_sha, "work": work}


def test_reconcile_pr_branch_merges_manifest_and_regenerates_dashboard(tmp_path: Path) -> None:
    fx = _make_repo_fixture(tmp_path)
    cache = tmp_path / "reconciler" / "repo-cache.git"
    result = rec.reconcile_pr_branch(
        cache_dir=cache,
        remote_url=str(fx["origin"]),
        branch="factory/issue-1-newapp",
        pr_head=fx["feature_sha"],
        main_sha=fx["main_sha"],
        token="",
    )
    assert result["updated"] is True
    assert result["new_sha"]
    check = tmp_path / "verify"
    _git(tmp_path, "clone", "-q", "-b", "factory/issue-1-newapp", str(fx["origin"]), str(check))
    assert _git(check, "rev-parse", "HEAD") == result["new_sha"]
    merged = json.loads((check / "heretek" / "manifest.json").read_text(encoding="utf-8"))
    assert set(merged["apps"]) == {"baseapp", "newapp", "otherapp"}
    assert (check / "ct" / "newapp.sh").is_file()
    status = json.loads((check / "frontend" / "public" / "json" / "status.json").read_text(encoding="utf-8"))
    assert set(status) == {"baseapp", "newapp", "otherapp"}
    assert status["newapp"]["status"] == "PASS"
    proc = subprocess.run(
        ["git", "merge-base", "--is-ancestor", fx["main_sha"], result["new_sha"]],
        cwd=str(check),
    )
    assert proc.returncode == 0
    # Second pass is a no-op (tree already reconciled).
    second = rec.reconcile_pr_branch(
        cache_dir=cache,
        remote_url=str(fx["origin"]),
        branch="factory/issue-1-newapp",
        pr_head=result["new_sha"],
        main_sha=fx["main_sha"],
        token="",
        push=False,
    )
    assert second["updated"] is False


def test_reconcile_pr_branch_reports_real_file_conflict(tmp_path: Path) -> None:
    fx = _make_repo_fixture(tmp_path)
    work = fx["work"]
    _git(work, "checkout", "-q", "factory/issue-1-newapp")
    (work / "ct" / "newapp.sh").write_text("#!/usr/bin/env bash\necho changed-on-pr\n", encoding="utf-8")
    _git(work, "add", "--", "ct/newapp.sh")
    _git(work, "commit", "-q", "-m", "pr change")
    pr_head = _git(work, "rev-parse", "HEAD")
    _git(work, "push", "-q", "origin", "HEAD:refs/heads/factory/issue-1-newapp")
    _git(work, "checkout", "-q", "main")
    (work / "ct").mkdir(exist_ok=True)
    (work / "ct" / "newapp.sh").write_text("#!/usr/bin/env bash\necho changed-on-main\n", encoding="utf-8")
    _git(work, "add", "--", "ct/newapp.sh")
    _git(work, "commit", "-q", "-m", "main change")
    main_sha = _git(work, "rev-parse", "HEAD")
    _git(work, "push", "-q", "origin", "HEAD:refs/heads/main")
    res = rec.reconcile_pr_branch(
        cache_dir=tmp_path / "cache.git",
        remote_url=str(fx["origin"]),
        branch="factory/issue-1-newapp",
        pr_head=pr_head,
        main_sha=main_sha,
        token="",
    )
    assert res["updated"] is False
    assert "changed on both main and PR" in str(res["conflict"])


def test_sync_deployed_manifest_updates_only_on_change(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import base64

    remote = _manifest({"alpha": _entry("PASS")})
    raw = (json.dumps(remote, indent=2, sort_keys=True) + "\n").encode()
    calls: list[tuple[str, str]] = []

    def fake_rest(method: str, path: str, *, payload: Any = None, token: Any = None, **kwargs: Any) -> Any:
        calls.append((method, path))
        return {"encoding": "base64", "content": base64.b64encode(raw).decode("ascii")}

    monkeypatch.setattr(rec, "_github_rest", fake_rest)
    deployed = tmp_path / "deployed" / "manifest.json"
    assert rec.sync_deployed_manifest("Heretek-AI/ProxmoxVE", "tok", deployed, refresh_status=False) is True
    assert deployed.read_bytes() == raw
    assert rec.sync_deployed_manifest("Heretek-AI/ProxmoxVE", "tok", deployed, refresh_status=False) is False
    assert len(calls) == 2


def test_ensure_dashboard_pr_opens_repair_pr_when_dashboard_stale(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fx = _make_repo_fixture(tmp_path)
    cache = tmp_path / "reconciler" / "repo-cache.git"
    created: list[dict[str, Any]] = []

    def fake_rest(method: str, path: str, *, payload: Any = None, token: Any = None, **kwargs: Any) -> Any:
        if method == "POST" and path.endswith("/pulls"):
            created.append(dict(payload or {}))
            return {"number": 777, "html_url": "https://github.com/Heretek-AI/ProxmoxVE/pull/777"}
        raise AssertionError(f"unexpected API call {method} {path}")

    monkeypatch.setattr(rec, "_github_rest", fake_rest)
    result = rec.ensure_dashboard_pr(
        repo="Heretek-AI/ProxmoxVE",
        token="",
        cache_dir=cache,
        remote_url=str(fx["origin"]),
        main_sha=fx["main_sha"],
    )
    assert result is not None
    assert created and created[0]["head"].startswith("factory/dashboard-refresh-")
    assert created[0]["base"] == "main"
    branch = created[0]["head"]
    verify = tmp_path / "verify-dashboard"
    _git(tmp_path, "clone", "-q", "-b", branch, str(fx["origin"]), str(verify))
    _git(verify, "checkout", "-q", "-b", "main")
    # Branch is based on main and contains regenerated dashboard for both apps.
    status = json.loads((verify / "frontend" / "public" / "json" / "status.json").read_text(encoding="utf-8"))
    assert set(status) == {"baseapp", "otherapp"}
    # No PR should be opened when the dashboard already matches main.
    status_sha = _git(verify, "rev-parse", "HEAD")
    assert rec.ensure_dashboard_pr(
        repo="Heretek-AI/ProxmoxVE",
        token="",
        cache_dir=cache,
        remote_url=str(fx["origin"]),
        main_sha=status_sha,
    ) is None
