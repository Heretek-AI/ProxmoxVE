"""Black-box tests for worker_orchestrator.py, worker_shard.py, and models.py."""

from __future__ import annotations

import asyncio
import base64
import importlib
import inspect
import json
import os
import re
import shutil
import subprocess
import sys
import types
from pathlib import Path
from typing import Any

import pytest

FACTORY_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = FACTORY_DIR.parents[1] if len(FACTORY_DIR.parents) > 1 else FACTORY_DIR
if str(FACTORY_DIR) not in sys.path:
    sys.path.insert(0, str(FACTORY_DIR))

import worker_orchestrator as wo  # noqa: E402

BOT_IDENTITY = "heretek-factory[bot] <373018029+heretek-factory[bot]@users.noreply.github.com>"
SHA = "a" * 40


def _git(cwd: Path, *args: str) -> str:
    proc = subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout.strip()


def test_load_fresh_github_token_reloads_on_file_change(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    token_file = tmp_path / "github-token.env"
    token_file.write_text("GH_TOKEN=token-v1\n", encoding="utf-8")
    monkeypatch.setenv("FACTORY_GITHUB_TOKEN_FILE", str(token_file))
    monkeypatch.setenv("GH_TOKEN", "stale-startup-env-token")

    assert wo._load_fresh_github_token() == "token-v1"

    token_file.write_text('export GH_TOKEN="token-v2"\n', encoding="utf-8")
    assert wo._load_fresh_github_token() == "token-v2"


def _entry(slug: str, *, needs_detap: bool, status: str, lane: str | None) -> dict[str, Any]:
    return {
        "classification": "heretek-exclusive",
        "scope": "heretek-exclusive",
        "kind": "app",
        "ct_script": f"ct/{slug}.sh",
        "install_script": f"install/{slug}-install.sh",
        "frontend_json": f"frontend/public/json/{slug}.json",
        "needs_detap": needs_detap,
        "uses_homebrew_tap": needs_detap,
        "status": status,
        "lane": lane,
        "commit_sha": None,
        "tested_at": None,
        "source_issue": None,
    }


def _setup_finalize_fixture(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> tuple[Path, dict[str, Any], str, list[tuple[list[str], dict[str, str] | None]]]:
    token_file = tmp_path / "github-token.env"
    token_file.write_text("GH_TOKEN=fresh-token-123\n", encoding="utf-8")
    monkeypatch.setenv("FACTORY_GITHUB_TOKEN_FILE", str(token_file))
    manifest = {
        "schema_version": 3,
        "upstream_ref": "c" * 40,
        "apps": {
            "alpha": _entry("alpha", needs_detap=True, status="UNTESTED", lane=None),
            "beta": _entry("beta", needs_detap=False, status="FAIL_404", lane="fast"),
        },
    }
    clone_dir = tmp_path / "clone"
    (clone_dir / "heretek").mkdir(parents=True)
    for slug in ("alpha", "beta"):
        (clone_dir / "ct").mkdir(parents=True, exist_ok=True)
        (clone_dir / "install").mkdir(parents=True, exist_ok=True)
        (clone_dir / "frontend" / "public" / "json").mkdir(parents=True, exist_ok=True)
        (clone_dir / "ct" / f"{slug}.sh").write_text("#!/usr/bin/env bash\necho ok\n", encoding="utf-8")
        (clone_dir / "install" / f"{slug}-install.sh").write_text(
            "#!/usr/bin/env bash\necho ok\n", encoding="utf-8"
        )
        (clone_dir / "frontend" / "public" / "json" / f"{slug}.json").write_text(
            json.dumps({"name": slug, "slug": slug, "categories": [1], "install_methods": []}),
            encoding="utf-8",
        )
    (clone_dir / "heretek" / "manifest.json").write_text(
        json.dumps(manifest, indent=2) + "\n", encoding="utf-8"
    )
    _git(clone_dir, "init", "-q")
    _git(clone_dir, "config", "user.name", "Test")
    _git(clone_dir, "config", "user.email", "test@example.com")
    _git(clone_dir, "add", ".")
    _git(clone_dir, "commit", "-q", "-m", "candidate commit")
    candidate_sha = _git(clone_dir, "rev-parse", "HEAD")

    recorded_calls: list[tuple[list[str], dict[str, str] | None]] = []
    orig_subprocess_run = subprocess.run

    def fake_subprocess_run(argv: list[str], *args: Any, **kwargs: Any) -> subprocess.CompletedProcess[str]:
        env = kwargs.get("env")
        if argv[:2] == ["git", "push"]:
            recorded_calls.append((list(argv), dict(env) if env is not None else None))
            return subprocess.CompletedProcess(argv, 0, "", "")
        if argv[:3] == ["gh", "pr", "create"]:
            recorded_calls.append((list(argv), dict(env) if env is not None else None))
            return subprocess.CompletedProcess(
                argv, 0, "https://github.com/Heretek-AI/ProxmoxVE/pull/9999\n", ""
            )
        if argv[:3] == ["gh", "pr", "merge"]:
            recorded_calls.append((list(argv), dict(env) if env is not None else None))
            return subprocess.CompletedProcess(argv, 0, "", "")
        if argv[0] in ("scp", "ssh"):
            return subprocess.CompletedProcess(argv, 0, "", "")
        return orig_subprocess_run(argv, *args, **kwargs)

    monkeypatch.setattr(subprocess, "run", fake_subprocess_run)
    monkeypatch.setattr(shutil, "which", lambda name: f"/usr/bin/{name}")
    monkeypatch.setattr(wo, "_transport_bundle_to_shard", lambda *a, **kw: (0, ""))
    return clone_dir, manifest, candidate_sha, recorded_calls


@pytest.mark.parametrize(
    ("kind", "app", "issue_number"),
    [
        ("detap_rebuild", "alpha", None),
        ("agent_fix", "beta", None),
        ("build_from_issue", "newapp", 42),
    ],
)
def test_finalize_passing_candidate_commits_pushes_and_creates_pr(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    kind: str,
    app: str,
    issue_number: int | None,
) -> None:
    clone_dir, manifest, candidate_sha, recorded_calls = _setup_finalize_fixture(tmp_path, monkeypatch)
    bundle_path = tmp_path / f"{kind}-{app}.bundle"
    _git(clone_dir, "bundle", "create", str(bundle_path), "HEAD")

    branch = f"factory/{kind}-{app}-{candidate_sha[:8]}"
    prepared: dict[str, Any] = {
        "app": app,
        "kind": kind,
        "candidate_sha": candidate_sha,
        "branch": branch,
        "bundle": str(bundle_path),
        "bundle_path": str(bundle_path),
        "clone_dir": str(clone_dir),
        "stamp": f"{kind}-{app}-stamp",
    }
    if issue_number is not None:
        prepared["issue_number"] = issue_number
        prepared["source_issue"] = issue_number

    sig = inspect.signature(wo._finalize_passing_candidate)
    call_kwargs: dict[str, Any] = {
        "app": app,
        "kind": kind,
        "prepared": prepared,
        "lane": "fast",
        "manifest": manifest,
    }
    if "issue_number" in sig.parameters:
        call_kwargs["issue_number"] = issue_number
    if "source_issue" in sig.parameters:
        call_kwargs["source_issue"] = issue_number

    res = wo._finalize_passing_candidate(**call_kwargs)
    assert res.get("pr") == "https://github.com/Heretek-AI/ProxmoxVE/pull/9999"
    assert res.get("pr_blocker") is None

    # Verify manifest update on the candidate branch.
    updated_manifest = json.loads((clone_dir / "heretek" / "manifest.json").read_text(encoding="utf-8"))
    entry = updated_manifest["apps"][app]
    assert entry["status"] == "PASS"
    assert entry["needs_detap"] is False
    assert entry["uses_homebrew_tap"] is False
    assert entry["lane"] == "fast"
    assert entry["tested_at"]
    assert re.fullmatch(r"[0-9a-f]{40}", str(entry["commit_sha"]))
    if issue_number is not None:
        assert entry.get("source_issue") == issue_number

    # Verify attributed bot commit + --signoff.
    log_meta = _git(clone_dir, "log", "-1", "--format=%an <%ae>|%cn <%ce>|%B")
    assert log_meta.startswith(f"{BOT_IDENTITY}|{BOT_IDENTITY}|")
    assert f"Signed-off-by: {BOT_IDENTITY}" in log_meta

    # Verify direct push to GitHub using GIT_CONFIG_COUNT=1 (never .bundle origin or CLI -c extraHeader).
    push_calls = [(argv, env) for argv, env in recorded_calls if argv[:2] == ["git", "push"]]
    assert len(push_calls) == 1
    push_argv, push_env = push_calls[0]
    assert "https://github.com/Heretek-AI/ProxmoxVE.git" in push_argv
    assert not any("extraHeader" in arg for arg in push_argv)
    assert push_env is not None
    assert push_env.get("GIT_CONFIG_COUNT") == "1"
    assert push_env.get("GIT_CONFIG_KEY_0") == "http.https://github.com/.extraHeader"
    expected_b64 = base64.b64encode(b"x-access-token:fresh-token-123").decode("ascii")
    assert push_env.get("GIT_CONFIG_VALUE_0", "").lower() == f"authorization: basic {expected_b64}".lower()

    # Verify gh pr create & gh pr merge --auto --squash with fresh GH_TOKEN.
    create_calls = [(argv, env) for argv, env in recorded_calls if argv[:3] == ["gh", "pr", "create"]]
    merge_calls = [(argv, env) for argv, env in recorded_calls if argv[:3] == ["gh", "pr", "merge"]]
    assert len(create_calls) == 1
    assert "--repo" in create_calls[0][0] and "Heretek-AI/ProxmoxVE" in create_calls[0][0]
    assert (create_calls[0][1] or {}).get("GH_TOKEN") == "fresh-token-123"
    assert len(merge_calls) == 1
    assert "--repo" in merge_calls[0][0] and "Heretek-AI/ProxmoxVE" in merge_calls[0][0]
    assert "--auto" in merge_calls[0][0] and "--squash" in merge_calls[0][0]
    assert (merge_calls[0][1] or {}).get("GH_TOKEN") == "fresh-token-123"


def test_vmid_uses_9000_plus_slot() -> None:
    for slot in (1, 6, 7, 8):
        normalized = wo._normalize_child_result(
            {}, app="ferron", lane="fast", slot=slot, commit_sha=SHA, run_id="run-1"
        )
        assert normalized["vmid"] == 9000 + slot

    # Ensure no 900 + slot bug remains in orchestrator or shard worker.
    assert "900 +" not in (FACTORY_DIR / "worker_orchestrator.py").read_text(encoding="utf-8")
    assert "900 +" not in (FACTORY_DIR / "worker_shard.py").read_text(encoding="utf-8")


def test_worker_shard_fallback_vmid(monkeypatch: pytest.MonkeyPatch) -> None:
    # Verify worker_shard._fallback_result when pydantic is installed.
    pytest.importorskip("pydantic")
    if "hatchet_sdk" not in sys.modules:
        stub = types.ModuleType("hatchet_sdk")
        stub.Context = Any  # type: ignore[attr-defined]
        stub.Hatchet = Any  # type: ignore[attr-defined]
        stub.TaskDefaults = Any  # type: ignore[attr-defined]
        stub.WorkerLabel = Any  # type: ignore[attr-defined]
        monkeypatch.setitem(sys.modules, "hatchet_sdk", stub)
    import models  # noqa: PLC0415
    import worker_shard as ws  # noqa: PLC0415

    importlib.reload(ws)
    fallback = ws._fallback_result(models.RunCtInput(app="ferron", commit_sha=SHA, slot=3), error="boom")
    assert fallback["vmid"] == 9003


def test_models_validation() -> None:
    pydantic = pytest.importorskip("pydantic")
    import models  # noqa: PLC0415

    prep_in = models.PrepareCandidateInput(
        app="ferron", kind="detap_rebuild", base_sha=SHA, goal="fix it"
    )
    assert prep_in.attempt_no == 1
    assert prep_in.require_no_tap is True

    prep_out = models.PrepareCandidateResult(
        app="ferron", kind="detap_rebuild", base_sha=SHA, pregate_ok=True, classification="CANDIDATE"
    )
    assert prep_out.changed_files == []

    issue_in = models.BuildFromIssueInput(issue_number=77, slug="minidash")
    assert issue_in.max_retries == 2
    assert issue_in.lane == "fast"

    poll_in = models.IssueIntakePollInput()
    assert poll_in.dry_run is False

    with pytest.raises(pydantic.ValidationError):
        models.PrepareCandidateInput(app="ferron")  # type: ignore[call-arg]
    with pytest.raises(pydantic.ValidationError):
        models.BuildFromIssueInput(issue_number="not-an-int", slug="minidash")  # type: ignore[arg-type]


def test_orchestrator_cli_dry_runs_without_hatchet(tmp_path: Path) -> None:
    manifest_path = tmp_path / "manifest.json"
    manifest_path.write_text(
        json.dumps(
            {
                "schema_version": 3,
                "apps": {
                    "alpha": {"scope": "heretek-exclusive", "needs_detap": False, "status": "UNTESTED"},
                    "beta": {"scope": "heretek-exclusive", "needs_detap": True, "status": "UNTESTED"},
                    "upstream-one": {"scope": "upstream-ignored", "needs_detap": False, "status": "UNTESTED"},
                },
            }
        ),
        encoding="utf-8",
    )

    trig = subprocess.run(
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
    assert trig.returncode == 0, trig.stderr
    assert trig.stdout.splitlines() == ["beta", "alpha"]

    detap = subprocess.run(
        [
            sys.executable,
            str(FACTORY_DIR / "worker_orchestrator.py"),
            "detap",
            "--dry-run",
            "--manifest",
            str(manifest_path),
            "--apps",
            "alpha,beta",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert detap.returncode == 0, detap.stderr
    payload = json.loads(detap.stdout)
    assert payload["apps"] == ["beta"]
    assert payload["skipped_not_detap"] == ["alpha"]


def test_single_flight_run_matches_app_excludes_self_and_substrings() -> None:
    self_run = types.SimpleNamespace(
        workflow_name="detap_rebuild",
        status="RUNNING",
        workflow_run_id="run-self-1",
        id="task-self-1",
        parent_workflow_run_id=None,
        input={"apps": ["airconnect", "fider"]},
    )
    assert not wo._run_matches_app(self_run, "airconnect", exclude_run_id="run-self-1")

    other_detap = types.SimpleNamespace(
        workflow_name="detap_rebuild",
        status="RUNNING",
        workflow_run_id="run-other-2",
        id="task-other-2",
        parent_workflow_run_id=None,
        input={"input": {"apps": ["airconnect"]}},
    )
    assert wo._run_matches_app(other_detap, "airconnect", exclude_run_id="run-self-1")

    substring_run = types.SimpleNamespace(
        workflow_name="agent_fix",
        status="RUNNING",
        workflow_run_id="run-caddy-3",
        id="task-caddy-3",
        parent_workflow_run_id=None,
        input={"app": "caddy"},
    )
    assert not wo._run_matches_app(substring_run, "cad", exclude_run_id="run-self-1")
    assert wo._run_matches_app(substring_run, "caddy", exclude_run_id="run-self-1")

    completed_run = types.SimpleNamespace(
        workflow_name="agent_fix",
        status="COMPLETED",
        workflow_run_id="run-done-4",
        id="task-done-4",
        parent_workflow_run_id=None,
        input={"app": "caddy"},
    )
    assert not wo._run_matches_app(completed_run, "caddy", exclude_run_id="run-self-1")


@pytest.mark.parametrize(
    ("wf_name", "app"),
    [
        ("detap_rebuild", "airconnect"),
        ("agent_fix", "beta"),
    ],
)
def test_single_flight_does_not_self_block_and_blocks_other_active_run(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    wf_name: str,
    app: str,
) -> None:
    prepare_calls: list[Any] = []
    runs_state: list[Any] = []

    class _FakeWorkflow:
        def __init__(self, name: str) -> None:
            self.name = name
            self.task_fn: Any = None

        def task(self, *args: Any, **kwargs: Any) -> Any:
            def _decorator(fn: Any) -> Any:
                self.task_fn = fn
                return fn

            return _decorator

        async def aio_run(self, req: Any, **kwargs: Any) -> dict[str, Any]:
            if self.name == "prepare-candidate":
                prepare_calls.append(req)
                return {"classification": "FAIL_OTHER", "error": "sentinel-dispatched"}
            return {}

    class _FakeHatchet:
        def __init__(self) -> None:
            self.workflows: dict[str, _FakeWorkflow] = {}
            self.rate_limits = types.SimpleNamespace(put=lambda *a, **kw: None)
            self.runs = types.SimpleNamespace(list=lambda *a, **kw: list(runs_state))

        def workflow(self, name: str, **kwargs: Any) -> _FakeWorkflow:
            wf = _FakeWorkflow(name)
            self.workflows[name] = wf
            return wf

    monkeypatch.setattr(wo, "DesiredWorkerLabel", lambda **kw: types.SimpleNamespace(**kw))
    monkeypatch.setattr(wo, "TaskDefaults", lambda **kw: types.SimpleNamespace(**kw))
    monkeypatch.setattr(wo, "ConcurrencyStrategy", None)
    monkeypatch.setattr(wo, "RateLimit", None)
    if getattr(wo, "PrepareCandidateInput", None) is None:
        monkeypatch.setattr(wo, "PrepareCandidateInput", lambda **kw: types.SimpleNamespace(**kw))
    if getattr(wo, "DetapRebuildResult", None) is None:
        monkeypatch.setattr(wo, "DetapRebuildResult", lambda **kw: types.SimpleNamespace(**kw))
    if getattr(wo, "AgentFixResult", None) is None:
        monkeypatch.setattr(wo, "AgentFixResult", lambda **kw: types.SimpleNamespace(**kw))

    manifest = {
        "schema_version": 3,
        "apps": {
            "airconnect": {
                "scope": "heretek-exclusive",
                "needs_detap": True,
                "status": "UNTESTED",
            },
            "beta": {
                "scope": "heretek-exclusive",
                "needs_detap": False,
                "status": "FAIL_404",
            },
        },
    }
    monkeypatch.setattr(wo, "load_manifest", lambda *a, **kw: manifest)
    monkeypatch.setattr(wo, "_write_report", lambda *a, **kw: str(tmp_path / "report.json"))

    hatchet = _FakeHatchet()
    wo.build_workflows(hatchet)
    task_fn = hatchet.workflows[wf_name].task_fn
    assert task_fn is not None

    ctx = types.SimpleNamespace(workflow_run_id="run-current")
    if wf_name == "detap_rebuild":
        req = types.SimpleNamespace(
            apps=[app], commit_sha=SHA, batch_size=1, max_retries=0, lane="fast"
        )
        other_app_payload = {"apps": [f"{app}-extra"]}
        same_app_payload = {"apps": [app]}
    else:
        req = types.SimpleNamespace(
            app=app, commit_sha=SHA, classification="FAIL_404", max_retries=0, lane="fast"
        )
        other_app_payload = {"app": f"{app}-extra"}
        same_app_payload = {"app": app}

    def _run_obj(run_id: str, payload: dict[str, Any]) -> Any:
        return types.SimpleNamespace(
            workflow_run_id=run_id,
            id=run_id,
            metadata=types.SimpleNamespace(id=run_id),
            workflow_name=wf_name,
            status="RUNNING",
            input=json.dumps(payload),
        )

    def _extract_error(res: Any) -> str:
        if isinstance(res, dict):
            return str((res.get("results") or [{}])[0].get("error") or res.get("error") or "")
        results = getattr(res, "results", None)
        if isinstance(results, list) and results:
            return str(results[0].get("error") or "")
        return str(getattr(res, "error", "") or "")

    # 1. Self-run only -> must NOT self-block.
    prepare_calls.clear()
    runs_state[:] = [_run_obj("run-current", same_app_payload)]
    res_self = asyncio.run(task_fn(req, ctx))
    assert "single-flight" not in _extract_error(res_self)
    assert len(prepare_calls) == 1

    # 2. Different active run for a superstring app -> must NOT block.
    prepare_calls.clear()
    runs_state[:] = [_run_obj("run-other", other_app_payload)]
    res_super = asyncio.run(task_fn(req, ctx))
    assert "single-flight" not in _extract_error(res_super)
    assert len(prepare_calls) == 1

    # 3. Different active run for the exact app -> MUST block.
    prepare_calls.clear()
    runs_state[:] = [_run_obj("run-other", same_app_payload)]
    res_other = asyncio.run(task_fn(req, ctx))
    assert "single-flight" in _extract_error(res_other)
    assert len(prepare_calls) == 0


def test_select_detapped_fallback_attempt_filters_failures() -> None:
    report = {
        "attempts": [
            {"classification": "FAIL_404", "candidate_sha": "a" * 40, "clone_dir": "/tmp/a", "gate": {}},
            {"classification": "FAIL_DETAP", "candidate_sha": "b" * 40, "clone_dir": "/tmp/b", "gate": {}},
            {
                "classification": "FAIL_BUILD",
                "candidate_sha": "c" * 40,
                "clone_dir": "/tmp/c",
                "gate": {"classification": "FAIL_BUILD"},
                "tap_references": [],
            },
            {"classification": "FAIL_OTHER", "candidate_sha": None, "clone_dir": None, "gate": {}},
        ]
    }
    picked = wo._select_detapped_fallback_attempt(report)
    assert picked is not None
    assert picked["candidate_sha"] == "c" * 40


def test_finalize_detapped_failure_records_honest_fail_status(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    clone_dir, manifest, candidate_sha, _calls = _setup_finalize_fixture(tmp_path, monkeypatch)

    res = wo._finalize_passing_candidate(
        app="alpha",
        kind="detap_rebuild",
        prepared={
            "candidate_sha": candidate_sha,
            "branch": "factory/detap-alpha-test",
            "stamp": "stamp",
            "bundle": str(tmp_path / "bundle"),
            "clone_dir": str(clone_dir),
        },
        lane="fast",
        manifest=manifest,
        final_status="FAIL_BUILD",
        gate_reason="dotnet publish failed",
    )
    assert res["pr"] == "https://github.com/Heretek-AI/ProxmoxVE/pull/9999"
    entry = json.loads((clone_dir / "heretek" / "manifest.json").read_text(encoding="utf-8"))["apps"]["alpha"]
    assert entry["status"] == "FAIL_BUILD"
    assert entry["needs_detap"] is False
    assert entry["uses_homebrew_tap"] is False
    assert entry["commit_sha"] == candidate_sha
    create_calls = [argv for argv, _env in _calls if argv[:3] == ["gh", "pr", "create"]]
    assert create_calls and "detap alpha (gate FAIL_BUILD" in " ".join(create_calls[0])


def test_fix_log_lookup_targets_prefers_manifest_tested_sha() -> None:
    entry = {"commit_sha": "b" * 40, "lane": "fast"}
    targets = wo._fix_log_lookup_targets(entry, "a" * 40, "slow")
    assert targets == [("b" * 40, "fast"), ("a" * 40, "slow")]


def test_fix_log_lookup_targets_falls_back_to_base_lane() -> None:
    assert wo._fix_log_lookup_targets({}, "a" * 40, "slow") == [("a" * 40, "slow")]


def test_transport_bundle_removes_remote_bundle_after_fetch() -> None:
    import inspect

    src = inspect.getsource(wo._transport_bundle_to_shard)
    assert "git -C /srv/factory/repo fetch -q" in src
    assert "rm -f" in src


def test_run_matches_app_supports_batch_apps_list() -> None:
    batch_run = types.SimpleNamespace(
        workflow_name="agent_fix",
        status="RUNNING",
        workflow_run_id="run-batch",
        id="run-batch",
        parent_workflow_run_id=None,
        input={"apps": ["caddy", "beta"]},
    )
    assert wo._run_matches_app(batch_run, "caddy", exclude_run_id="other")
    assert not wo._run_matches_app(batch_run, "caddy", exclude_run_id="run-batch")


def test_orchestrator_agent_fix_batch_dry_run() -> None:
    result = subprocess.run(
        [
            sys.executable,
            str(FACTORY_DIR / "worker_orchestrator.py"),
            "agent-fix",
            "--dry-run",
            "--apps",
            "beta,alpha",
            "--batch-size",
            "2",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    payload = json.loads(result.stdout)
    assert payload["apps"] == ["beta", "alpha"]
    assert payload["batch_size"] == 2
    assert set(payload["goals"]) == {"beta", "alpha"}


def test_previous_build_failure_context_uses_latest_gate_log(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    runs = tmp_path / "runs"
    runs.mkdir()
    (runs / "demo-build_from_issue-1.json").write_text(
        json.dumps({
            "status": "FAIL_PROBE",
            "attempts": [{
                "classification": "FAIL_PROBE",
                "candidate_sha": "b" * 40,
                "lane": "fast",
                "gate": {"classification": "FAIL_PROBE", "commit_sha": "b" * 40, "lane": "fast"},
            }],
        }),
        encoding="utf-8",
    )
    monkeypatch.setattr(wo, "RUNS_DIR", runs)
    calls: list[tuple[str, str, str]] = []

    def fake_fetch(app: str, sha: str, lane: str) -> str:
        calls.append((app, sha, lane))
        return "probe failed on port 8080"

    monkeypatch.setattr(wo, "_fetch_log_excerpt", fake_fetch)
    ctx = wo._previous_build_failure_context("demo")
    assert "FAIL_PROBE" in ctx
    assert "probe failed on port 8080" in ctx
    assert calls == [("demo", "b" * 40, "fast")]


def test_finalize_agent_fix_batch_combines_candidates_into_one_pr(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(wo, "RUNS_DIR", tmp_path / "runs")
    monkeypatch.setattr(wo, "_load_fresh_github_token", lambda: "fresh-token")
    monkeypatch.setattr(shutil, "which", lambda name: f"/usr/bin/{name}")

    def make_repo(name: str, slug: str, manifest: dict[str, Any]) -> tuple[Path, str]:
        repo = tmp_path / name
        (repo / "heretek").mkdir(parents=True)
        (repo / "ct").mkdir()
        (repo / "heretek" / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        for app in ("alpha", "beta"):
            (repo / "ct" / f"{app}.sh").write_text("#!/usr/bin/env bash\necho base\n", encoding="utf-8")
        _git(repo, "init", "-q")
        _git(repo, "config", "user.name", "Test")
        _git(repo, "config", "user.email", "test@example.com")
        _git(repo, "add", ".")
        _git(repo, "commit", "-q", "-m", "base")
        return repo, _git(repo, "rev-parse", "HEAD")

    def entry(slug: str) -> dict[str, Any]:
        return {
            "classification": "heretek-exclusive",
            "scope": "heretek-exclusive",
            "kind": "app",
            "ct_script": f"ct/{slug}.sh",
            "install_script": f"install/{slug}-install.sh",
            "frontend_json": f"frontend/public/json/{slug}.json",
            "needs_detap": False,
            "uses_homebrew_tap": False,
            "status": "FAIL_UPDATE",
            "lane": "fast",
            "commit_sha": "a" * 40,
            "tested_at": None,
            "source_issue": None,
        }

    manifest = {"schema_version": 3, "upstream_ref": "c" * 40, "apps": {"alpha": entry("alpha"), "beta": entry("beta")}}
    base_repo, base_sha = make_repo("base", "", manifest)
    clones: dict[str, tuple[Path, str]] = {}
    for slug in ("alpha", "beta"):
        clone = tmp_path / f"candidate-{slug}"
        _git(tmp_path, "clone", "-q", str(base_repo), str(clone))
        (clone / "ct" / f"{slug}.sh").write_text(f"#!/usr/bin/env bash\necho fixed-{slug}\n", encoding="utf-8")
        _git(clone, "config", "user.name", "Test")
        _git(clone, "config", "user.email", "test@example.com")
        _git(clone, "add", ".")
        _git(clone, "commit", "-q", "-m", f"fix {slug}")
        clones[slug] = (clone, _git(clone, "rev-parse", "HEAD"))

    pr_calls: list[list[str]] = []
    orig_run = subprocess.run

    def fake_run(argv: list[str], *args: Any, **kwargs: Any) -> subprocess.CompletedProcess[str]:
        if argv[:2] == ["git", "push"]:
            return subprocess.CompletedProcess(argv, 0, "", "")
        if argv[:3] == ["gh", "pr", "create"]:
            pr_calls.append(list(argv))
            return subprocess.CompletedProcess(argv, 0, "https://github.com/Heretek-AI/ProxmoxVE/pull/7777\n", "")
        if argv[:3] == ["gh", "pr", "merge"]:
            return subprocess.CompletedProcess(argv, 0, "", "")
        return orig_run(argv, *args, **kwargs)

    monkeypatch.setattr(subprocess, "run", fake_run)
    results = []
    for slug in ("alpha", "beta"):
        clone, cand = clones[slug]
        results.append({
            "app": slug,
            "status": "PASS",
            "attempts": [{"classification": "PASS", "candidate_sha": cand, "clone_dir": str(clone)}],
        })
    out = wo._finalize_agent_fix_batch(
        results=results, commit_sha=base_sha, lane="fast", manifest=manifest
    )
    assert out["pr"] == "https://github.com/Heretek-AI/ProxmoxVE/pull/7777"
    assert out["pr_blocker"] is None
    assert pr_calls and "agent_fix batch (2 apps)" in " ".join(pr_calls[0])
    batch_dirs = list((tmp_path / "runs").glob("agent-fix-batch-*/clone"))
    assert len(batch_dirs) == 1
    updated = json.loads((batch_dirs[0] / "heretek" / "manifest.json").read_text(encoding="utf-8"))
    assert updated["apps"]["alpha"]["status"] == "PASS"
    assert updated["apps"]["beta"]["status"] == "PASS"
    assert "fixed-alpha" in (batch_dirs[0] / "ct" / "alpha.sh").read_text(encoding="utf-8")
    assert "fixed-beta" in (batch_dirs[0] / "ct" / "beta.sh").read_text(encoding="utf-8")


def test_zot_config_bounds_pull_cache_growth() -> None:
    cfg = json.loads((FACTORY_DIR / "zot-config.json").read_text(encoding="utf-8"))
    storage = cfg["storage"]
    assert storage["gc"] is True
    assert storage["gcDelay"] == "1h"
    assert storage["gcInterval"] == "1h"
    retention = storage["retention"]
    assert retention["dryRun"] is False
    policy = retention["policies"][0]
    assert "**" in policy["repositories"]
    keep = policy["keepTags"][0]
    assert keep["pulledWithin"] == "6h"
    assert keep["pushedWithin"] == "6h"
