"""Tests for detap_rebuild / agent_fix helpers (R4/R5, pure logic)."""

from __future__ import annotations

import asyncio
import json
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
FACTORY_DIR = REPO_ROOT / "heretek" / "factory"
if str(FACTORY_DIR) not in sys.path:
    sys.path.insert(0, str(FACTORY_DIR))

import fix_agent as fx  # noqa: E402

MANIFEST = {
    "schema_version": 2,
    "apps": {
        "alpha": {"scope": "heretek-exclusive", "needs_detap": True, "uses_homebrew_tap": True, "status": "UNTESTED"},
        "beta": {"scope": "heretek-exclusive", "needs_detap": False, "uses_homebrew_tap": False, "status": "FAIL_404"},
    },
}


def test_detap_goal_wording() -> None:
    goal = fx.build_detap_goal("gufo")
    assert "Assume this script is broken and untested" in goal
    assert "homebrew-tap" in goal and "ct/gufo.sh" in goal and "install/gufo-install.sh" in goal
    assert "misc/build.func" in goal
    assert "heretek/overlays" not in fx.DETAP_GOAL_TEMPLATE
    assert "heretek/overlays" not in goal


def test_fix_goal_wording() -> None:
    goal = fx.build_fix_goal("beta", "FAIL_404", "curl: (22) 404")
    assert "beta" in goal and "FAIL_404" in goal and "curl: (22) 404" in goal
    assert "homebrew-tap" in goal  # must not introduce a tap dependency
    assert "heretek/overlays" not in fx.AGENT_FIX_GOAL_TEMPLATE
    assert "heretek/overlays" not in goal


def test_find_tap_references(tmp_path: Path) -> None:
    clean = tmp_path / "clean.sh"
    clean.write_text("#!/usr/bin/env bash\necho hello\n", encoding="utf-8")
    dirty = tmp_path / "dirty.sh"
    dirty.write_text(
        "#!/usr/bin/env bash\ncurl -fsSL https://github.com/Heretek-AI/homebrew-tap/releases/x.tgz\nbrew install foo\n",
        encoding="utf-8",
    )
    hits = fx.find_tap_references([clean, dirty])
    assert len(hits) == 2
    assert all("dirty.sh" in hit for hit in hits)
    assert fx.find_tap_references([tmp_path / "missing.sh"]) == []


def test_flip_manifest_detapped() -> None:
    updated = fx.flip_manifest_detapped(MANIFEST, "alpha")
    entry = updated["apps"]["alpha"]
    assert entry["needs_detap"] is False
    assert entry["uses_homebrew_tap"] is False
    assert entry["status"] == "PASS"
    # Source manifest is not mutated.
    assert MANIFEST["apps"]["alpha"]["needs_detap"] is True
    with pytest.raises(KeyError):
        fx.flip_manifest_detapped(MANIFEST, "nope")


def test_run_with_retries_passes_on_retry() -> None:
    report = fx.initial_report("alpha", "detap_rebuild", "a" * 40)
    calls = []

    def attempt(n: int) -> dict:
        calls.append(n)
        if n == 1:
            return {"classification": "FAIL_DETAP", "candidate_sha": "b" * 40}
        return {"classification": "PASS", "candidate_sha": "c" * 40, "pr": "https://example.invalid/pr/1"}

    fx.run_with_retries(report, attempt, max_retries=1, fail_status="FAIL_DETAP")
    assert calls == [1, 2]
    assert report["status"] == "PASS"
    assert report["candidate_sha"] == "c" * 40
    assert report["pr"].endswith("/pr/1")
    assert len(report["attempts"]) == 2


def test_run_with_retries_exhaustion_is_fail_detap() -> None:
    report = fx.initial_report("alpha", "detap_rebuild", "a" * 40)
    fx.run_with_retries(
        report,
        lambda n: {"classification": "FAIL_OTHER", "error": "gate failed"},
        max_retries=1,
        fail_status="FAIL_DETAP",
    )
    assert report["status"] == "FAIL_DETAP"
    assert report["classification"] == "FAIL_DETAP"
    assert report["error"] == "gate failed"
    assert len(report["attempts"]) == 2


def test_run_with_retries_records_exceptions() -> None:
    report = fx.initial_report("beta", "agent_fix", "a" * 40)

    def boom(n: int) -> dict:
        raise RuntimeError("ssh died")

    fx.run_with_retries(report, boom, max_retries=0, fail_status="FAIL_404")
    assert report["status"] == "FAIL_404"
    assert "RuntimeError" in report["attempts"][0]["error"]


def test_run_with_retries_async() -> None:
    report = fx.initial_report("alpha", "detap_rebuild", "a" * 40)

    async def attempt(n: int) -> dict:
        return {"classification": "PASS", "candidate_sha": "d" * 40}

    asyncio.run(fx.run_with_retries_async(report, attempt, max_retries=2, fail_status="FAIL_DETAP"))
    assert report["status"] == "PASS"
    assert len(report["attempts"]) == 1


def test_run_with_retries_stops_on_hardware_failure() -> None:
    report = fx.initial_report("alpha", "detap_rebuild", "a" * 40)
    calls = []

    async def attempt(n: int) -> dict:
        calls.append(n)
        return {"classification": "FAIL_HARDWARE", "error": "required hardware unavailable"}

    asyncio.run(fx.run_with_retries_async(report, attempt, max_retries=2, fail_status="FAIL_DETAP"))
    assert calls == [1]
    assert report["status"] == "FAIL_HARDWARE"
    assert report["classification"] == "FAIL_HARDWARE"
    assert len(report["attempts"]) == 1


def test_orchestrator_detap_dry_run(tmp_path: Path) -> None:
    manifest_path = tmp_path / "manifest.json"
    manifest_path.write_text(json.dumps(MANIFEST), encoding="utf-8")
    result = subprocess.run(
        [
            sys.executable,
            str(FACTORY_DIR / "worker_orchestrator.py"),
            "detap",
            "--dry-run",
            "--manifest",
            str(manifest_path),
            "--apps",
            "alpha,beta,unknown",
            "--batch-size",
            "3",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    payload = json.loads(result.stdout)
    assert payload["apps"] == ["alpha"]
    assert payload["skipped_not_detap"] == ["beta", "unknown"]
    assert payload["batch_size"] == 3
    assert "ct/alpha.sh" in payload["goals"]["alpha"]


def test_agent_dispatch_keeps_tools_enabled() -> None:
    # --no-tools would make OMK unable to edit files; the factory agent must
    # be dispatched with its write/edit/bash tools enabled.
    import worker_orchestrator as wo

    assert "--no-tools" not in wo.AGENT_CMD
    assert "omk -p" in wo.AGENT_CMD
    assert "omniroute" in wo.AGENT_CMD


def test_goal_with_feedback_carries_failure(tmp_path: Path) -> None:
    import worker_orchestrator as wo

    # No shard reachable in tests: excerpt falls back to the attempt error.
    goal = wo._goal_with_feedback(
        "BASE GOAL",
        attempt_result={
            "classification": "FAIL_404",
            "candidate_sha": "a" * 40,
            "error": "gate classification FAIL_404",
        },
        app="icecast",
        lane="fast",
    )
    assert "BASE GOAL" in goal
    assert "FAIL_404" in goal
    assert "Previous attempt failed" in goal


def test_prune_keeps_pass_bundles(tmp_path: Path) -> None:
    import prune_factory_runs as pr

    runs = tmp_path / "runs"
    (runs / "pass-stamp").mkdir(parents=True)
    (runs / "pass-stamp" / "agent.log").write_text("ok\n", encoding="utf-8")
    (runs / "fail-stamp").mkdir(parents=True)
    (runs / "fail-stamp" / "agent.log").write_text("bad\n", encoding="utf-8")
    (runs / "fail-stamp" / "clone").mkdir()
    (runs / "fail-stamp" / "clone" / "f").write_text("x" * 100, encoding="utf-8")
    (runs / "app-detap_rebuild-1.json").write_text(
        json.dumps({"app": "app", "status": "PASS", "attempts": [{"bundle": "runs/pass-stamp/x.bundle"}]}),
        encoding="utf-8",
    )
    (runs / "app-detap_rebuild-2.json").write_text(
        json.dumps({"app": "app", "status": "FAIL_DETAP", "attempts": []}), encoding="utf-8"
    )
    stats = pr.prune_core(runs, apply=True)
    assert (runs / "pass-stamp").is_dir()
    assert not (runs / "fail-stamp").exists()
    assert stats["dirs_removed"] == 1


def test_finalize_pushes_before_pr_create() -> None:
    import inspect

    import worker_orchestrator as wo

    src = inspect.getsource(wo._finalize_passing_candidate)
    assert "git\", \"push\"" in src or "'push'" in src or '"push"' in src
    assert "pr_blocker" in src
    # Never prune the shared runs dir from a finalizer: concurrent apps'
    # active clones/bundles live there and would be deleted mid-attempt.
    assert "prune_core" not in src


def test_candidate_stamps_are_unique() -> None:
    # Two triggers/attempts must never share an agent stamp (branch,
    # worktree, bundle): colliding pilot launches corrupted each other.
    import inspect

    src = inspect.getsource(__import__("worker_orchestrator"))
    assert "os.urandom" in src and "uniq" in src
    # Bundle/transport must be by HEAD/candidate, never by branch name.
    assert "git bundle create" in src and " HEAD\"" in src or "HEAD\"" in src
    assert "refs/candidates/" in src


def test_orchestrator_agent_fix_dry_run() -> None:
    result = subprocess.run(
        [
            sys.executable,
            str(FACTORY_DIR / "worker_orchestrator.py"),
            "agent-fix",
            "--dry-run",
            "--app",
            "beta",
            "--classification",
            "FAIL_404",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert "beta" in result.stdout and "FAIL_404" in result.stdout
