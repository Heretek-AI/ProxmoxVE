#!/usr/bin/env python3
"""Hatchet orchestrator for the Heretek greenfield software factory.

Runs on factory-core (LXC 150) as ``factory-orchestrator.service`` and exposes:

* ``matrix_run`` (M6/M7/M10): fan an app list out across the fast (6 slots) and
  slow (2 slots) shard workers on pve-test-fast / pve-test-slow, collect
  per-app classifications, and return the exact-commit matrix summary.
* ``detap_rebuild`` (R4): batch-remove ``homebrew-tap`` deps from
  ``needs_detap`` apps by dispatching ``factory-agent`` (OMK+OpenCode),
  gating the candidate commit on an exact-SHA shard PASS, and flipping the
  manifest only on PASS.  Exhaustion records ``FAIL_DETAP`` (no PR).
* ``agent_fix`` (R5): the same evidence-gated loop for one ``FAIL_*`` app.

(The former upstream_sync workflow was dropped when the repository was
scoped to Heretek-only apps.)
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import json
import logging
import os
import re
import shlex
import shutil
import subprocess
import sys
from collections import Counter, deque
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

try:
    from hatchet_sdk import (
        ConcurrencyStrategy,
        Context,
        DesiredWorkerLabel,
        Hatchet,
        RateLimit,
        TaskDefaults,
    )
except ImportError:  # dry-run / tests on hosts without the SDK installed
    ConcurrencyStrategy = None  # type: ignore[assignment,misc]
    Context = Any  # type: ignore[assignment,misc]
    DesiredWorkerLabel = None  # type: ignore[assignment]
    Hatchet = None  # type: ignore[assignment]
    RateLimit = None  # type: ignore[assignment]
    TaskDefaults = None  # type: ignore[assignment]

try:
    from models import (
        AgentFixInput,
        AgentFixResult,
        DetapRebuildInput,
        DetapRebuildResult,
        MatrixInput,
        MatrixResult,
        PrepareCandidateInput,
        RunCtInput,
    )
except ImportError:  # --dry-run on hosts without pydantic; models only needed live
    AgentFixInput = None  # type: ignore[assignment,misc]
    AgentFixResult = None  # type: ignore[assignment,misc]
    DetapRebuildInput = None  # type: ignore[assignment,misc]
    DetapRebuildResult = None  # type: ignore[assignment,misc]
    MatrixInput = None  # type: ignore[assignment,misc]
    MatrixResult = None  # type: ignore[assignment,misc]
    PrepareCandidateInput = None  # type: ignore[assignment,misc]
    RunCtInput = None  # type: ignore[assignment,misc]

from fix_agent import (
    build_detap_goal,
    build_fix_goal,
    find_tap_references,
    initial_report,
    run_with_retries_async,
)
from prune_factory_runs import prune_core
from scope import load_manifest, partition_requested, select_apps

LOG = logging.getLogger("heretek.factory.orchestrator")

# --- detap_rebuild / agent_fix live dispatch configuration (R4/R5) ---
AGENT_HOST = os.environ.get("FACTORY_AGENT_HOST", "factory-agent")
AGENT_TIMEOUT = int(os.environ.get("FACTORY_AGENT_TIMEOUT", "1800"))
# NOTE: tools must stay ENABLED (no --no-tools) or the agent cannot edit files.
AGENT_CMD = os.environ.get("FACTORY_AGENT_CMD", "omk -p --provider omniroute --model factory")
REPO_URL = os.environ.get("FACTORY_REPO_URL", "https://github.com/Heretek-AI/ProxmoxVE.git")
GITHUB_REPO = os.environ.get("FACTORY_GITHUB_REPO", "Heretek-AI/ProxmoxVE")
DEFAULT_GITHUB_TOKEN_FILE = "/etc/factory/github-token.env"
BOT_NAME = "heretek-factory[bot]"
BOT_EMAIL = "373018029+heretek-factory[bot]@users.noreply.github.com"
PR_RATE_LIMIT_KEY = "github-pr-create"
PR_RATE_LIMIT_PER_HOUR = int(os.environ.get("FACTORY_PR_RATE_LIMIT_PER_HOUR", "15"))
SHARD_HOSTS = {"fast": "pve-test-fast", "slow": "pve-test-slow"}
RUNS_DIR = Path(os.environ.get("FACTORY_RUNS_DIR", ".omk/runs"))


def _run_cmd(
    argv: list[str],
    *,
    timeout: int = 300,
    cwd: str | None = None,
    env: dict[str, str] | None = None,
) -> tuple[int, str]:
    proc = subprocess.run(
        argv, capture_output=True, text=True, timeout=timeout, cwd=cwd, env=env, check=False
    )
    return proc.returncode, (proc.stdout or "") + (proc.stderr or "")


def _load_fresh_github_token() -> str:
    """Read GH_TOKEN fresh from FACTORY_GITHUB_TOKEN_FILE before every push/PR."""
    token_file = Path(os.environ.get("FACTORY_GITHUB_TOKEN_FILE", DEFAULT_GITHUB_TOKEN_FILE))
    if token_file.is_file():
        try:
            for raw_line in token_file.read_text(encoding="utf-8").splitlines():
                line = raw_line.strip()
                if not line or line.startswith("#"):
                    continue
                if line.startswith("export "):
                    line = line[7:].strip()
                if "=" not in line:
                    continue
                key, val = line.split("=", 1)
                if key.strip() == "GH_TOKEN":
                    cleaned = val.strip().strip('"').strip("'")
                    if cleaned:
                        return cleaned
        except OSError as exc:
            LOG.warning("failed reading %s: %s", token_file, exc)
    return os.environ.get("GH_TOKEN", "").strip()


def _bot_git_env() -> dict[str, str]:
    env = os.environ.copy()
    env.update(
        {
            "GIT_AUTHOR_NAME": BOT_NAME,
            "GIT_AUTHOR_EMAIL": BOT_EMAIL,
            "GIT_COMMITTER_NAME": BOT_NAME,
            "GIT_COMMITTER_EMAIL": BOT_EMAIL,
        }
    )
    return env


def _fetch_and_clone_candidate_bundle(
    *,
    remote_bundle_path: str,
    candidate_sha: str,
    stamp: str,
    branch: str,
    fail: str,
    log_tail: str = "",
) -> dict[str, Any]:
    """Fetch a candidate bundle created via ``git bundle create <path> HEAD``
    from ``factory-agent`` and materialize an isolated local clone."""
    runs_root = RUNS_DIR / stamp
    runs_root.mkdir(parents=True, exist_ok=True)
    log_path = runs_root / "agent.log"
    if log_tail:
        log_path.write_text(log_tail, encoding="utf-8")

    local_bundle = runs_root / f"{stamp}.bundle"
    rc, out = _run_cmd(["scp", "-q", f"{AGENT_HOST}:{remote_bundle_path}", str(local_bundle)], timeout=600)
    if rc != 0 or not local_bundle.is_file():
        return {
            "classification": fail,
            "error": f"bundle fetch failed: {out.strip()[-500:]}",
            "log_path": str(log_path),
        }

    clone_dir = runs_root / "clone"
    if clone_dir.exists():
        shutil.rmtree(clone_dir, ignore_errors=True)
    rc, out = _run_cmd(["git", "clone", "-q", str(local_bundle), str(clone_dir)], timeout=600)
    if rc == 0 and candidate_sha:
        rc, out = _run_cmd(["git", "checkout", "-q", candidate_sha], cwd=str(clone_dir), timeout=120)
    if rc != 0:
        return {
            "classification": fail,
            "error": f"bundle clone failed: {out.strip()[-500:]}",
            "log_path": str(log_path),
        }
    if not candidate_sha:
        _rc, sha_out = _run_cmd(["git", "rev-parse", "HEAD"], cwd=str(clone_dir), timeout=60)
        candidate_sha = sha_out.strip().splitlines()[-1] if sha_out.strip() else ""
    return {
        "classification": "CANDIDATE",
        "candidate_sha": candidate_sha,
        "branch": branch,
        "bundle": str(local_bundle),
        "bundle_path": str(local_bundle),
        "clone_dir": str(clone_dir),
        "log_path": str(log_path),
        "stamp": stamp,
    }


def _transport_bundle_to_shard(bundle: str, branch: str, stamp: str, lane: str) -> tuple[int, str]:
    """Copy a candidate bundle to the lane shard and fetch it into its repo.

    The bundle contains HEAD (the candidate commit), so fetch it by refspec
    ``HEAD:refs/candidates/<stamp>`` — never by a branch name that only
    exists in the agent worktree.  ``branch`` is kept for signature compat.
    """
    host = SHARD_HOSTS.get(lane, SHARD_HOSTS["fast"])
    remote_bundle = f"/tmp/{stamp}.bundle"
    rc, out = _run_cmd(["scp", "-q", bundle, f"{host}:{remote_bundle}"], timeout=600)
    if rc != 0:
        return rc, out
    return _run_cmd(
        [
            "ssh", "-o", "BatchMode=yes", host,
            f"git -C /srv/factory/repo fetch -q {shlex.quote(remote_bundle)} "
            f"HEAD:refs/candidates/{shlex.quote(stamp)}",
        ],
        timeout=600,
    )


def _finalize_passing_candidate(
    *,
    app: str,
    kind: str,
    prepared: dict[str, Any],
    lane: str,
    manifest: dict[str, Any],
    issue_number: int | None = None,
    source_issue: int | None = None,
) -> dict[str, Any]:
    """On gate PASS: update manifest, re-bundle, push directly to GitHub, open PR + enable auto-merge."""
    clone_dir = Path(prepared["clone_dir"])
    branch = str(prepared["branch"])
    stamp = str(prepared["stamp"])
    gated_sha = str(prepared.get("candidate_sha") or "")
    effective_issue = issue_number if issue_number is not None else source_issue
    if effective_issue is None:
        raw_issue = prepared.get("issue_number") if prepared.get("issue_number") is not None else prepared.get("source_issue")
        if isinstance(raw_issue, int) and not isinstance(raw_issue, bool):
            effective_issue = raw_issue

    result: dict[str, Any] = {"candidate_sha": gated_sha or None, "pr": None, "pr_blocker": None}

    manifest_path = clone_dir / "heretek" / "manifest.json"
    try:
        if manifest_path.is_file():
            current = json.loads(manifest_path.read_text(encoding="utf-8"))
        else:
            current = json.loads(json.dumps(manifest))
        apps_map = current.setdefault("apps", {})
        entry = apps_map.get(app)
        if not isinstance(entry, dict):
            entry = {
                "classification": "heretek-exclusive",
                "scope": "heretek-exclusive",
                "kind": "app",
                "ct_script": f"ct/{app}.sh",
                "install_script": f"install/{app}-install.sh",
                "frontend_json": f"frontend/public/json/{app}.json",
                "needs_detap": False,
                "uses_homebrew_tap": False,
                "status": "UNTESTED",
                "lane": None,
                "commit_sha": None,
                "tested_at": None,
                "source_issue": None,
            }
            apps_map[app] = entry

        if not re.fullmatch(r"[0-9a-f]{40}", gated_sha):
            _rc, head_out = _run_cmd(["git", "rev-parse", "HEAD"], cwd=str(clone_dir), timeout=60)
            if head_out.strip():
                gated_sha = head_out.strip().splitlines()[-1]

        entry["status"] = "PASS"
        entry["needs_detap"] = False
        entry["uses_homebrew_tap"] = False
        entry["lane"] = lane
        entry["tested_at"] = datetime.now(timezone.utc).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")
        if gated_sha:
            entry["commit_sha"] = gated_sha
        if effective_issue is not None:
            entry["source_issue"] = effective_issue

        manifest_path.parent.mkdir(parents=True, exist_ok=True)
        manifest_path.write_text(json.dumps(current, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        add_rc, add_out = _run_cmd(["git", "add", "heretek/manifest.json"], cwd=str(clone_dir), timeout=60)
        if add_rc != 0:
            raise RuntimeError(f"git add manifest failed: {add_out.strip()[-300:]}")
        commit_rc, commit_out = _run_cmd(
            [
                "git",
                "commit",
                "--signoff",
                "-q",
                "-m",
                f"chore(manifest): record {app} PASS after exact-SHA gate",
            ],
            cwd=str(clone_dir),
            env=_bot_git_env(),
            timeout=60,
        )
        if commit_rc != 0:
            raise RuntimeError(f"git commit manifest failed: {commit_out.strip()[-300:]}")
        _rc, sha_out = _run_cmd(["git", "rev-parse", "HEAD"], cwd=str(clone_dir), timeout=60)
        if sha_out.strip():
            result["candidate_sha"] = sha_out.strip().splitlines()[-1]

        bundle2 = clone_dir.parent / f"{stamp}-final.bundle"
        _run_cmd(["git", "bundle", "create", str(bundle2), "HEAD"], cwd=str(clone_dir), timeout=300)
        _transport_bundle_to_shard(str(bundle2), branch, stamp, lane)
        result["bundle"] = str(bundle2)
    except Exception as exc:  # noqa: BLE001 - PR bookkeeping must not hide a PASS
        result["pr_blocker"] = f"manifest update/bundle failed: {exc}"
        return result

    token = _load_fresh_github_token()
    if not shutil.which("gh") or not token:
        result["pr_blocker"] = (
            "gh/push credentials unavailable on factory-core; candidate branch "
            f"{branch} @ {result['candidate_sha']} is bundled at {result.get('bundle', prepared.get('bundle'))}"
        )
        return result

    # Push directly to GitHub HTTPS using GIT_CONFIG_COUNT=1 env (never -c on argv,
    # never pushing to a local .bundle origin, never writing tokens to .git/config).
    b64_auth = base64.b64encode(f"x-access-token:{token}".encode("utf-8")).decode("ascii")
    push_env = os.environ.copy()
    push_env["GIT_CONFIG_COUNT"] = "1"
    push_env["GIT_CONFIG_KEY_0"] = "http.https://github.com/.extraHeader"
    push_env["GIT_CONFIG_VALUE_0"] = f"AUTHORIZATION: basic {b64_auth}"
    push_rc, push_out = _run_cmd(
        ["git", "push", "-q", REPO_URL, f"HEAD:refs/heads/{branch}"],
        timeout=300,
        cwd=str(clone_dir),
        env=push_env,
    )
    if push_rc != 0:
        result["pr_blocker"] = f"git push failed rc={push_rc}: {push_out.strip()[-500:]}"
        return result

    gh_env = os.environ.copy()
    gh_env["GH_TOKEN"] = token
    closes_line = f"Closes #{effective_issue}\n\n" if effective_issue is not None else ""
    pr_title = (
        f"feat(ct): add {app} (#{effective_issue})"
        if kind == "build_from_issue" and effective_issue is not None
        else f"fix(factory): {kind} {app}"
    )
    pr_body = (
        f"{closes_line}"
        "Automated factory candidate gated on exact-SHA PASS in Proxmox.\n\n"
        f"- Gated candidate SHA: `{gated_sha or result.get('candidate_sha')}`\n"
        f"- Final head SHA: `{result.get('candidate_sha')}`\n"
        f"- Lane: `{lane}`\n"
        "- Gate: fresh LXC install + service/port probe + update_script on nested PVE shard\n"
        "- Pre-gate: `bash -n` + `shellcheck` + `test_manifest.py` + zero homebrew-tap references\n"
    )
    rc, out = _run_cmd(
        [
            "gh",
            "pr",
            "create",
            "--repo",
            GITHUB_REPO,
            "--head",
            branch,
            "--base",
            "main",
            "--title",
            pr_title,
            "--body",
            pr_body,
        ],
        timeout=300,
        cwd=str(clone_dir),
        env=gh_env,
    )
    if rc != 0:
        result["pr_blocker"] = f"gh pr create failed rc={rc}: {out.strip()[-500:]}"
        return result

    pr_url = out.strip().splitlines()[-1] if out.strip() else branch
    result["pr"] = pr_url

    merge_rc, merge_out = _run_cmd(
        ["gh", "pr", "merge", "--repo", GITHUB_REPO, "--auto", "--squash", pr_url],
        timeout=120,
        cwd=str(clone_dir),
        env=gh_env,
    )
    if merge_rc != 0:
        LOG.warning("gh pr merge --auto --squash failed for %s rc=%s: %s", pr_url, merge_rc, merge_out.strip()[-300:])
        result["pr_auto_merge_error"] = merge_out.strip()[-500:]

    try:
        prune_core(RUNS_DIR, apply=True)
    except Exception:  # noqa: BLE001 - cleanup must not mask PASS
        LOG.exception("prune_core failed after PR creation")

    return result


def _fetch_log_excerpt(app: str, base_sha: str, lane: str) -> str:
    host = SHARD_HOSTS.get(lane, SHARD_HOSTS["fast"])
    pattern = f"/srv/factory/results/{base_sha[:12]}/{app}-slot*.log"
    rc, out = _run_cmd(
        ["ssh", "-o", "BatchMode=yes", host, f"cat {pattern} 2>/dev/null | tail -c 4000"],
        timeout=120,
    )
    return out.strip()[-4000:] if rc == 0 else ""


def _goal_with_feedback(
    base_goal: str, *, attempt_result: dict[str, Any], app: str, lane: str
) -> str:
    """Append the previous attempt's gate failure to the retry goal.

    Without this, retries re-dispatch the identical prompt and repeat the
    same defect (observed: icecast/gerbera config-seeding bugs x3).
    """
    candidate = str(attempt_result.get("candidate_sha") or "")[:12]
    classification = str(attempt_result.get("classification") or "FAIL_OTHER")
    excerpt = ""
    if candidate:
        excerpt = _fetch_log_excerpt(app, str(attempt_result.get("candidate_sha")), lane)
    if not excerpt:
        excerpt = str(attempt_result.get("error") or "")[-2000:]
    return (
        f"{base_goal}\n\nPrevious attempt failed ({classification}, candidate "
        f"{candidate or 'none'}). Fix the root cause shown below; do not repeat "
        f"the same approach.\n\nGate log excerpt:\n{excerpt[-4000:] or '(no log excerpt)'}"
    )


def _write_report(report: dict[str, Any], kind: str) -> str:
    RUNS_DIR.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S")
    path = RUNS_DIR / f"{report.get('app', 'app')}-{kind}-{stamp}.json"
    path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return str(path)


def _dedupe(items: list[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for item in items:
        item = item.strip()
        if item and item not in seen:
            seen.add(item)
            out.append(item)
    return out


def _normalize_child_result(
    raw: Any,
    *,
    app: str,
    lane: str,
    slot: int,
    commit_sha: str,
    run_id: str,
) -> dict[str, Any]:
    out: Any = raw
    if isinstance(raw, dict):
        if "app" in raw and ("status" in raw or "classification" in raw):
            out = raw
        elif "run_ct_app" in raw:
            out = raw["run_ct_app"]
        elif len(raw) == 1:
            out = next(iter(raw.values()))
    if not isinstance(out, dict):
        out = {}
    status = out.get("status") or out.get("classification") or "FAIL_OTHER"
    classification = out.get("classification") or status
    normalized = {
        "app": out.get("app", app),
        "commit_sha": out.get("commit_sha", commit_sha),
        "slot": out.get("slot", slot),
        "vmid": out.get("vmid", 9000 + slot),
        "lane": out.get("lane", lane),
        "status": status,
        "classification": classification,
        "install_rc": out.get("install_rc", 0),
        "update_rc": out.get("update_rc", 0),
        "probe_rc": out.get("probe_rc", 0),
        "probe_port": out.get("probe_port"),
        "duration_seconds": out.get("duration_seconds", 0),
        "timed_out": out.get("timed_out", False),
        "probe_failed": out.get("probe_failed", False),
        "log_path": out.get("log_path"),
        "result_path": out.get("result_path"),
        "started_at": out.get("started_at"),
        "finished_at": out.get("finished_at"),
        "worker": out.get("worker"),
        "hatchet_run_id": run_id,
    }
    if out.get("error"):
        normalized["error"] = out["error"]
    return normalized


def build_workflows(hatchet: Hatchet) -> tuple[Any, Any, Any, Any]:
    """Build the matrix_run, detap_rebuild, and agent_fix workflows."""
    if hatchet is None or DesiredWorkerLabel is None:
        raise RuntimeError("hatchet_sdk is not installed; cannot build workflows")

    if hasattr(hatchet, "rate_limits"):
        try:
            hatchet.rate_limits.put(PR_RATE_LIMIT_KEY, PR_RATE_LIMIT_PER_HOUR, duration="HOUR")
        except Exception as exc:  # noqa: BLE001
            LOG.warning("unable to configure Hatchet rate limit %s: %s", PR_RATE_LIMIT_KEY, exc)

    child_run_ct = hatchet.workflow(
        name="run-ct-app",
        input_validator=RunCtInput,
        task_defaults=TaskDefaults(
            execution_timeout=timedelta(hours=2),
            schedule_timeout=timedelta(hours=1),
        ),
    )
    child_prepare_candidate = hatchet.workflow(
        name="prepare-candidate",
        input_validator=PrepareCandidateInput,
        task_defaults=TaskDefaults(
            execution_timeout=timedelta(hours=1),
            schedule_timeout=timedelta(hours=1),
        ),
    )
    matrix_run = hatchet.workflow(
        name="matrix_run",
        description="Run a parallel exact-commit CT matrix across fast/slow shard workers",
        input_validator=MatrixInput,
        task_defaults=TaskDefaults(
            execution_timeout=timedelta(hours=24),
            schedule_timeout=timedelta(hours=1),
        ),
    )

    @matrix_run.task(name="matrix_run", retries=0, execution_timeout=timedelta(hours=24))
    async def matrix_run_task(input: MatrixInput, ctx: Context) -> MatrixResult:
        apps = _dedupe(input.apps)
        # R2 scope guard: never queue upstream-ignored (or unknown) scripts.
        # The manifest is the source of truth when it is loadable; deployed
        # orchestrators get it via FACTORY_MANIFEST_PATH (see scope.py).
        try:
            manifest = load_manifest()
            apps, ignored, unknown = partition_requested(manifest, apps)
            if not input.include_detap:
                entries = manifest.get("apps", {})
                apps = [a for a in apps if not entries.get(a, {}).get("needs_detap")]
            if ignored or unknown:
                LOG.warning(
                    "matrix_run scope filter dropped ignored=%s unknown=%s",
                    ignored,
                    unknown,
                )
        except Exception as exc:  # noqa: BLE001 - fall back to requested list
            LOG.warning("manifest scope filter unavailable (%s); using requested apps", exc)
        if not apps:
            return MatrixResult(
                commit_sha=input.commit_sha,
                total=0,
                passed=0,
                failed=0,
                counts={},
                results=[],
                run_ids={},
            )

        free_slots: dict[str, list[int]] = {
            "fast": list(range(1, max(0, input.fast_slots) + 1)),
            "slow": list(range(7, 7 + max(0, input.slow_slots))),
        }
        if not free_slots["fast"] and not free_slots["slow"]:
            raise RuntimeError("no worker slots configured")

        pending: deque[str] = deque(apps)
        active: dict[asyncio.Task[dict[str, Any]], tuple[str, str, int]] = {}
        results_by_app: dict[str, dict[str, Any]] = {}
        run_ids: dict[str, str] = {}

        def pick_lane(app: str) -> str | None:
            preferred = input.lanes.get(app)
            if preferred in free_slots and free_slots[preferred]:
                return preferred
            if free_slots["fast"]:
                return "fast"
            if free_slots["slow"]:
                return "slow"
            return None

        async def wait_child(ref: Any, app: str, lane: str, slot: int, run_id: str) -> dict[str, Any]:
            try:
                raw = await ref.aio_result()
                return _normalize_child_result(
                    raw, app=app, lane=lane, slot=slot, commit_sha=input.commit_sha, run_id=run_id
                )
            except Exception as exc:  # noqa: BLE001 - report structured failure
                LOG.exception("child run failed app=%s lane=%s slot=%s", app, lane, slot)
                return {
                    "app": app,
                    "commit_sha": input.commit_sha,
                    "slot": slot,
                    "vmid": 9000 + slot,
                    "lane": lane,
                    "status": "FAIL_OTHER",
                    "classification": "FAIL_OTHER",
                    "install_rc": 0,
                    "update_rc": 0,
                    "probe_rc": 0,
                    "probe_port": None,
                    "duration_seconds": 0,
                    "timed_out": False,
                    "probe_failed": False,
                    "log_path": None,
                    "result_path": None,
                    "worker": None,
                    "hatchet_run_id": run_id,
                    "error": f"{type(exc).__name__}: {exc}",
                }

        while pending or active:
            while pending:
                app = pending[0]
                lane = pick_lane(app)
                if lane is None:
                    break
                pending.popleft()
                slot = free_slots[lane].pop(0)
                timeout = input.fast_timeout_seconds if lane == "fast" else input.slow_timeout_seconds
                request = RunCtInput(
                    app=app,
                    commit_sha=input.commit_sha,
                    slot=slot,
                    timeout_seconds=timeout,
                    probe_port=input.probe_ports.get(app),
                )
                try:
                    ref = await child_run_ct.aio_run(
                        request,
                        wait_for_result=False,
                        desired_worker_labels=[
                            DesiredWorkerLabel(key="lane", value=lane, required=True)
                        ],
                    )
                    run_id = ref.workflow_run_id
                    run_ids[app] = run_id
                    LOG.info("queued app=%s lane=%s slot=%s run_id=%s", app, lane, slot, run_id)
                    task = asyncio.create_task(wait_child(ref, app, lane, slot, run_id))
                    active[task] = (app, lane, slot)
                except Exception as exc:  # noqa: BLE001
                    LOG.exception("failed to queue app=%s", app)
                    free_slots[lane].append(slot)
                    free_slots[lane].sort()
                    results_by_app[app] = {
                        "app": app,
                        "commit_sha": input.commit_sha,
                        "slot": slot,
                        "vmid": 9000 + slot,
                        "lane": lane,
                        "status": "FAIL_OTHER",
                        "classification": "FAIL_OTHER",
                        "error": f"{type(exc).__name__}: {exc}",
                    }

            if active:
                done, _ = await asyncio.wait(list(active.keys()), return_when=asyncio.FIRST_COMPLETED)
                for task in done:
                    app, lane, slot = active.pop(task)
                    result = await task
                    results_by_app[app] = result
                    free_slots[lane].append(slot)
                    free_slots[lane].sort()
                    LOG.info(
                        "finished app=%s lane=%s slot=%s classification=%s",
                        app,
                        lane,
                        slot,
                        result.get("classification"),
                    )
            elif pending:
                # Defensive: no capacity and no in-flight work cannot schedule.
                for app in pending:
                    results_by_app[app] = {
                        "app": app,
                        "commit_sha": input.commit_sha,
                        "status": "FAIL_OTHER",
                        "classification": "FAIL_OTHER",
                        "error": "no free shard slots",
                    }
                pending.clear()

        ordered_results = [results_by_app[app] for app in apps if app in results_by_app]
        counts = Counter(str(item.get("classification", "FAIL_OTHER")) for item in ordered_results)
        passed = counts.get("PASS", 0)
        failed = len(ordered_results) - passed
        summary = MatrixResult(
            commit_sha=input.commit_sha,
            total=len(ordered_results),
            passed=passed,
            failed=failed,
            counts=dict(sorted(counts.items())),
            results=ordered_results,
            run_ids=run_ids,
        )
        LOG.info(
            "matrix_run done commit=%s total=%s passed=%s failed=%s counts=%s",
            input.commit_sha[:12],
            summary.total,
            summary.passed,
            summary.failed,
            summary.counts,
        )
        return summary

    # --- R4 detap_rebuild + R5 agent_fix (shared gated attempt loop) ---
    detap_kwargs: dict[str, Any] = {
        "name": "detap_rebuild",
        "description": "Remove homebrew-tap deps via factory-agent, gate on exact-SHA shard PASS",
        "input_validator": DetapRebuildInput,
        "task_defaults": TaskDefaults(
            execution_timeout=timedelta(hours=12),
            schedule_timeout=timedelta(hours=1),
        ),
    }
    detap_rebuild = hatchet.workflow(**detap_kwargs)

    agent_fix_kwargs: dict[str, Any] = {
        "name": "agent_fix",
        "description": "Evidence-gated AI fix for one FAIL_* heretek-exclusive app",
        "input_validator": AgentFixInput,
        "task_defaults": TaskDefaults(
            execution_timeout=timedelta(hours=12),
            schedule_timeout=timedelta(hours=1),
        ),
    }
    if ConcurrencyStrategy is not None:
        agent_fix_kwargs["concurrency"] = ConcurrencyStrategy(
            expression="input.app",
            max_runs=1,
            strategy="GROUP_ROUND_ROBIN",
        )
    agent_fix = hatchet.workflow(**agent_fix_kwargs)

    async def _gate_candidate(app: str, candidate_sha: str, lane: str, slot: int) -> dict[str, Any]:
        request = RunCtInput(app=app, commit_sha=candidate_sha, slot=slot)
        ref = await child_run_ct.aio_run(
            request,
            wait_for_result=False,
            desired_worker_labels=[DesiredWorkerLabel(key="lane", value=lane, required=True)],
        )
        raw = await ref.aio_result()
        return _normalize_child_result(
            raw, app=app, lane=lane, slot=slot, commit_sha=candidate_sha, run_id=ref.workflow_run_id
        )

    def _unwrap_prepare_result(raw: Any) -> dict[str, Any]:
        if isinstance(raw, dict):
            if "classification" in raw and ("pregate_ok" in raw or "candidate_sha" in raw):
                return raw
            if "prepare_candidate" in raw and isinstance(raw["prepare_candidate"], dict):
                return raw["prepare_candidate"]
            if len(raw) == 1:
                inner = next(iter(raw.values()))
                if isinstance(inner, dict):
                    return inner
        return {}

    async def _attempt_fix(
        *,
        app: str,
        kind: str,
        base_sha: str,
        lane: str,
        goal: str,
        attempt_no: int,
        manifest: dict[str, Any],
        slot_pool: asyncio.Queue[int],
        issue_number: int | None = None,
    ) -> dict[str, Any]:
        fail = "FAIL_DETAP" if kind == "detap_rebuild" else "FAIL_OTHER"
        uniq = datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S") + "-" + os.urandom(3).hex()
        stamp = f"{kind}-{app}-{base_sha[:12]}-a{attempt_no}-{uniq}"

        # Dispatch prepare_candidate via Hatchet to factory-agent (LXC 151);
        # slot is acquired only for the shard gate run below.
        prep_req = PrepareCandidateInput(
            app=app,
            kind=kind,
            base_sha=base_sha,
            goal=goal,
            attempt_no=attempt_no,
            issue_number=issue_number,
            require_no_tap=True,
        )
        try:
            raw_prep = await child_prepare_candidate.aio_run(
                prep_req,
                desired_worker_labels=[DesiredWorkerLabel(key="role", value="agent", required=True)],
            )
            prep_out = _unwrap_prepare_result(raw_prep)
        except Exception as exc:  # noqa: BLE001
            return {
                "attempt": attempt_no,
                "candidate_sha": None,
                "log_path": None,
                "error": f"prepare_candidate dispatch failed: {type(exc).__name__}: {exc}",
                "classification": fail,
            }

        if prep_out.get("classification") != "CANDIDATE" or not prep_out.get("candidate_sha") or not prep_out.get("bundle_path"):
            return {
                "attempt": attempt_no,
                "candidate_sha": prep_out.get("candidate_sha"),
                "log_path": None,
                "pregate_errors": prep_out.get("pregate_errors", []),
                "error": prep_out.get("error") or "prepare_candidate returned no valid candidate",
                "classification": prep_out.get("classification") or fail,
            }

        branch = str(prep_out.get("branch") or f"factory/{kind.split('_')[0]}-{stamp}")
        prepared = await asyncio.to_thread(
            _fetch_and_clone_candidate_bundle,
            remote_bundle_path=str(prep_out["bundle_path"]),
            candidate_sha=str(prep_out["candidate_sha"]),
            stamp=stamp,
            branch=branch,
            fail=fail,
            log_tail=str(prep_out.get("agent_log_tail") or ""),
        )
        if issue_number is not None:
            prepared["issue_number"] = issue_number

        attempt: dict[str, Any] = {
            "attempt": attempt_no,
            "candidate_sha": prepared.get("candidate_sha"),
            "log_path": prepared.get("log_path"),
            "error": prepared.get("error"),
            "classification": prepared.get("classification", fail),
        }
        if prepared.get("classification") != "CANDIDATE" or not prepared.get("candidate_sha"):
            return attempt
        candidate_sha = str(prepared["candidate_sha"])
        if kind == "detap_rebuild":
            clone_dir = Path(str(prepared["clone_dir"]))
            hits = find_tap_references([clone_dir / f"ct/{app}.sh", clone_dir / f"install/{app}-install.sh"])
            attempt["tap_references"] = hits
            if hits:
                attempt["classification"] = "FAIL_DETAP"
                attempt["error"] = f"tap references remain: {hits[:5]}"
                return attempt
        rc, out = await asyncio.to_thread(
            _transport_bundle_to_shard,
            str(prepared["bundle"]), str(prepared["branch"]), str(prepared["stamp"]), lane,
        )
        if rc != 0:
            attempt["classification"] = "FAIL_DETAP" if kind == "detap_rebuild" else "FAIL_OTHER"
            attempt["error"] = f"candidate transport to shard failed: {out.strip()[-500:]}"
            return attempt
        slot = await slot_pool.get()
        try:
            gate = await _gate_candidate(app, candidate_sha, lane, slot)
        except Exception as exc:  # noqa: BLE001 - a failed gate is a failed attempt
            slot_pool.put_nowait(slot)
            attempt["classification"] = "FAIL_DETAP" if kind == "detap_rebuild" else "FAIL_OTHER"
            attempt["error"] = f"{type(exc).__name__}: {exc}"
            return attempt
        attempt["slot"] = slot
        attempt["gate"] = gate
        attempt["classification"] = gate.get("classification", "FAIL_OTHER")
        if attempt["classification"] != "PASS":
            attempt["error"] = gate.get("error") or f"gate classification {attempt['classification']}"
            slot_pool.put_nowait(slot)
            return attempt
        finalized = await asyncio.to_thread(
            _finalize_passing_candidate,
            app=app,
            kind=kind,
            prepared=prepared,
            lane=lane,
            manifest=manifest,
            issue_number=issue_number,
        )
        slot_pool.put_nowait(slot)
        attempt.update(finalized)
        attempt["classification"] = "PASS"
        attempt["error"] = None
        return attempt

    async def _active_run_for(app: str) -> bool:
        """Single-flight guard: True if a detap/agent-fix run for ``app`` is
        already queued or running in Hatchet.  Prevents duplicate triggers
        (e.g. CLI invoked twice, or queued runs resuming after a restart)
        from colliding on factory-agent worktrees."""
        try:
            runs = await asyncio.to_thread(hatchet.runs.list)
        except Exception as exc:  # noqa: BLE001
            LOG.warning("single-flight check failed (%s); allowing run", exc)
            return False
        active_states = {"PENDING", "QUEUED", "RUNNING", "ASSIGNED"}
        for run in runs or []:
            name = str(getattr(run, "workflow_name", ""))
            if name not in {"detap_rebuild", "agent_fix"}:
                continue
            if str(getattr(run, "status", "")).upper() not in active_states:
                continue
            payload = str(getattr(run, "input", "") or "")
            if app in payload:
                return True
        return False

    pr_rate_limits = (
        [RateLimit(static_key=PR_RATE_LIMIT_KEY, units=1, limit=PR_RATE_LIMIT_PER_HOUR, duration="HOUR")]
        if RateLimit is not None
        else None
    )

    @detap_rebuild.task(
        name="detap_rebuild",
        retries=0,
        execution_timeout=timedelta(hours=12),
        rate_limits=pr_rate_limits,
    )
    async def detap_task(input: DetapRebuildInput, ctx: Context) -> DetapRebuildResult:
        manifest = load_manifest()
        entries = manifest.get("apps", {})
        apps = _dedupe(input.apps)
        semaphore = asyncio.Semaphore(max(1, input.batch_size))
        slot_pool: asyncio.Queue[int] = asyncio.Queue()
        for slot_no in range(1, 7) if input.lane == "fast" else [7, 8]:
            slot_pool.put_nowait(slot_no)
        run_ids: dict[str, str] = {}

        async def one(app: str) -> dict[str, Any]:
            async with semaphore:
                entry = entries.get(app)
                report = initial_report(app, "detap_rebuild", input.commit_sha)
                if entry and entry.get("needs_detap") and await _active_run_for(app):
                    report["status"] = "FAIL_DETAP"
                    report["classification"] = "FAIL_DETAP"
                    report["error"] = "another detap_rebuild/agent_fix run is already active for this app (single-flight)"
                    report["report_path"] = _write_report(report, "detap_rebuild")
                    return report
                if not entry or not entry.get("needs_detap"):
                    report["status"] = "FAIL_DETAP"
                    report["classification"] = "FAIL_DETAP"
                    report["error"] = "app is not needs_detap=true in manifest; detap_rebuild skips it"
                    report["report_path"] = _write_report(report, "detap_rebuild")
                    return report

                base_goal = build_detap_goal(app)

                async def attempt_fn(attempt_no: int) -> dict[str, Any]:
                    goal = base_goal
                    if report["attempts"]:
                        prev = report["attempts"][-1]
                        goal = await asyncio.to_thread(
                            _goal_with_feedback, base_goal,
                            attempt_result=prev, app=app, lane=input.lane,
                        )
                    return await _attempt_fix(
                        app=app, kind="detap_rebuild", base_sha=input.commit_sha,
                        lane=input.lane, goal=goal,
                        attempt_no=attempt_no, manifest=manifest, slot_pool=slot_pool,
                    )

                await run_with_retries_async(
                    report, attempt_fn, max_retries=input.max_retries, fail_status="FAIL_DETAP"
                )
                report["report_path"] = _write_report(report, "detap_rebuild")
                LOG.info(
                    "detap_rebuild app=%s status=%s candidate=%s pr=%s",
                    app, report["status"], report.get("candidate_sha"), report.get("pr"),
                )
                return report

        results = await asyncio.gather(*(one(app) for app in apps)) if apps else []
        passed = sum(1 for r in results if r.get("status") == "PASS")
        return DetapRebuildResult(
            commit_sha=input.commit_sha,
            total=len(results),
            passed=passed,
            failed=len(results) - passed,
            results=list(results),
            run_ids=run_ids,
        )

    @agent_fix.task(
        name="agent_fix",
        retries=0,
        execution_timeout=timedelta(hours=12),
        rate_limits=pr_rate_limits,
    )
    async def agent_fix_task(input: AgentFixInput, ctx: Context) -> AgentFixResult:
        manifest = load_manifest()
        entry = manifest.get("apps", {}).get(input.app, {})
        classification = input.classification or str(entry.get("status") or "FAIL_OTHER")
        report = initial_report(input.app, "agent_fix", input.commit_sha)
        report["classification"] = classification
        if entry.get("scope") != "heretek-exclusive":
            report["status"] = "FAIL_OTHER"
            report["error"] = "app is not heretek-exclusive in manifest; agent_fix refuses it"
            report["report_path"] = _write_report(report, "agent_fix")
            return AgentFixResult(
                app=input.app, commit_sha=input.commit_sha, status="FAIL_OTHER",
                classification="FAIL_OTHER", attempts=report["attempts"],
                report_path=report["report_path"], error=report["error"],
            )
        if await _active_run_for(input.app):
            report["status"] = "FAIL_OTHER"
            report["error"] = "another detap_rebuild/agent_fix run is already active for this app (single-flight)"
            report["report_path"] = _write_report(report, "agent_fix")
            return AgentFixResult(
                app=input.app, commit_sha=input.commit_sha, status="FAIL_OTHER",
                classification="FAIL_OTHER", attempts=report["attempts"],
                report_path=report["report_path"], error=report["error"],
            )
        excerpt = await asyncio.to_thread(_fetch_log_excerpt, input.app, input.commit_sha, input.lane)
        base_goal = build_fix_goal(input.app, classification, excerpt)
        fix_slot_pool: asyncio.Queue[int] = asyncio.Queue()
        fix_slot_pool.put_nowait(1 if input.lane == "fast" else 7)

        async def attempt_fn(attempt_no: int) -> dict[str, Any]:
            goal = base_goal
            if report["attempts"]:
                prev = report["attempts"][-1]
                goal = await asyncio.to_thread(
                    _goal_with_feedback, base_goal,
                    attempt_result=prev, app=input.app, lane=input.lane,
                )
            return await _attempt_fix(
                app=input.app, kind="agent_fix", base_sha=input.commit_sha,
                lane=input.lane, goal=goal, attempt_no=attempt_no, manifest=manifest,
                slot_pool=fix_slot_pool,
            )

        await run_with_retries_async(
            report, attempt_fn, max_retries=input.max_retries, fail_status=classification
        )
        report["report_path"] = _write_report(report, "agent_fix")
        return AgentFixResult(
            app=input.app,
            commit_sha=input.commit_sha,
            candidate_sha=report.get("candidate_sha"),
            status=str(report["status"]),
            classification=str(report["classification"]),
            attempts=report["attempts"],
            pr=report.get("pr"),
            pr_blocker=report.get("pr_blocker"),
            report_path=report["report_path"],
            error=report.get("error"),
        )

    return matrix_run, child_run_ct, detap_rebuild, agent_fix


def _load_apps(args: argparse.Namespace) -> list[str]:
    if args.apps_file:
        raw = Path(args.apps_file).read_text(encoding="utf-8").strip()
        if not raw:
            return []
        if raw.startswith("{") or raw.startswith("["):
            data = json.loads(raw)
            if isinstance(data, dict) and "apps" in data:
                apps = data["apps"]
                if isinstance(apps, dict):
                    return _dedupe(list(apps.keys()))
                return _dedupe([str(a) for a in apps])
            if isinstance(data, list):
                return _dedupe([str(a) for a in data])
            raise ValueError("unsupported JSON apps file")
        return _dedupe([line for line in raw.splitlines() if line.strip()])
    if args.apps:
        return _dedupe([part for part in args.apps.split(",") if part.strip()])
    return []


async def trigger_matrix(args: argparse.Namespace) -> int:
    # R2: by default select only heretek-exclusive apps from the manifest.
    # --dry-run prints that selection (one slug per line) without Hatchet.
    requested = _load_apps(args) if (args.apps or args.apps_file) else None
    if args.dry_run or requested is None:
        manifest = load_manifest(getattr(args, "manifest", None))
        apps = select_apps(
            manifest, requested, include_detap=not getattr(args, "exclude_detap", False)
        )
        if args.dry_run:
            print("\n".join(apps))
            return 0
    else:
        apps = requested
    if not apps:
        raise SystemExit("no heretek-exclusive apps selected")
    if not args.commit:
        raise SystemExit("--commit is required unless --dry-run")
    probe_ports = json.loads(args.probe_ports) if args.probe_ports else {}
    lanes = json.loads(args.lanes) if args.lanes else {}
    if Hatchet is None:
        raise SystemExit("hatchet_sdk is not installed on this host; use --dry-run or run on factory-core (150)")
    hatchet = Hatchet()
    matrix_run, _child, _detap, _fix = build_workflows(hatchet)
    request = MatrixInput(
        apps=apps,
        commit_sha=args.commit,
        include_detap=not getattr(args, "exclude_detap", False),
        probe_ports=probe_ports,
        fast_slots=args.fast_slots,
        slow_slots=args.slow_slots,
        fast_timeout_seconds=args.fast_timeout,
        slow_timeout_seconds=args.slow_timeout,
        lanes=lanes,
    )
    result, run_id = await matrix_run.aio_run(request, return_workflow_run_id=True)
    output: Any = result
    if isinstance(result, dict) and "matrix_run" in result:
        output = result["matrix_run"]
    payload = {"run_id": run_id, "result": output}
    text = json.dumps(payload, sort_keys=True)
    if args.result_file:
        Path(args.result_file).write_text(text + "\n", encoding="utf-8")
    print(text)
    return 0


async def trigger_detap(args: argparse.Namespace) -> int:
    manifest = load_manifest(getattr(args, "manifest", None))
    entries = manifest.get("apps", {})
    requested = _dedupe([p for p in args.apps.split(",") if p.strip()]) if args.apps else [
        slug for slug, e in sorted(entries.items()) if e.get("needs_detap")
    ]
    apps = [a for a in requested if entries.get(a, {}).get("needs_detap")]
    skipped = [a for a in requested if a not in apps]
    if args.dry_run:
        print(json.dumps({
            "apps": apps,
            "skipped_not_detap": skipped,
            "batch_size": args.batch_size,
            "max_retries": args.max_retries,
            "lane": args.lane,
            "agent_host": AGENT_HOST,
            "goals": {a: build_detap_goal(a) for a in apps},
        }, indent=2, sort_keys=True))
        return 0
    if not apps:
        raise SystemExit("no needs_detap=true apps selected")
    if not args.commit:
        raise SystemExit("--commit is required unless --dry-run")
    if Hatchet is None:
        raise SystemExit("hatchet_sdk is not installed on this host; use --dry-run or run on factory-core (150)")
    hatchet = Hatchet()
    _matrix, _child, detap_rebuild, _fix = build_workflows(hatchet)
    request = DetapRebuildInput(
        apps=apps, commit_sha=args.commit, batch_size=args.batch_size,
        max_retries=args.max_retries, lane=args.lane,
    )
    result, run_id = await detap_rebuild.aio_run(request, return_workflow_run_id=True)
    output: Any = result
    if isinstance(result, dict) and "detap_rebuild" in result:
        output = result["detap_rebuild"]
    text = json.dumps({"run_id": run_id, "result": output, "skipped_not_detap": skipped}, sort_keys=True)
    if args.result_file:
        Path(args.result_file).write_text(text + "\n", encoding="utf-8")
    print(text)
    return 0


async def trigger_agent_fix(args: argparse.Namespace) -> int:
    if args.dry_run:
        print(build_fix_goal(args.app, args.classification or "FAIL_OTHER", "(dry-run: log excerpt fetched from shard at run time)"))
        return 0
    if not args.commit:
        raise SystemExit("--commit is required unless --dry-run")
    if Hatchet is None:
        raise SystemExit("hatchet_sdk is not installed on this host; use --dry-run or run on factory-core (150)")
    hatchet = Hatchet()
    _matrix, _child, _detap, agent_fix = build_workflows(hatchet)
    request = AgentFixInput(
        app=args.app, commit_sha=args.commit, classification=args.classification,
        max_retries=args.max_retries, lane=args.lane,
    )
    result, run_id = await agent_fix.aio_run(request, return_workflow_run_id=True)
    output: Any = result
    if isinstance(result, dict) and "agent_fix" in result:
        output = result["agent_fix"]
    text = json.dumps({"run_id": run_id, "result": output}, sort_keys=True)
    if args.result_file:
        Path(args.result_file).write_text(text + "\n", encoding="utf-8")
    print(text)
    return 0


def main(argv: list[str] | None = None) -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("worker", help="Run the Hatchet orchestrator worker")

    trig = sub.add_parser("trigger", help="Trigger matrix_run and wait for the summary")
    trig.add_argument("--commit", required=False, help="Exact 40-hex commit SHA (not required for --dry-run)")
    trig.add_argument("--dry-run", action="store_true", help="Print the heretek-exclusive selection and exit")
    trig.add_argument("--exclude-detap", action="store_true", help="Exclude needs_detap=true apps")
    trig.add_argument("--manifest", help="Path to heretek/manifest.json")
    trig.add_argument("--apps", help="Comma-separated app slugs")
    trig.add_argument("--apps-file", help="File with comma/newline list, JSON list, or manifest JSON")
    trig.add_argument("--probe-ports", help="JSON object {app: port}")
    trig.add_argument("--lanes", help="JSON object {app: fast|slow}")
    trig.add_argument("--fast-slots", type=int, default=6)
    trig.add_argument("--slow-slots", type=int, default=2)
    trig.add_argument("--fast-timeout", type=int, default=1800)
    trig.add_argument("--slow-timeout", type=int, default=3600)
    trig.add_argument("--result-file", help="Write full JSON result to this path")

    det = sub.add_parser("detap", help="Trigger detap_rebuild (R4) or print its selection with --dry-run")
    det.add_argument("--commit", required=False, help="Exact 40-hex base commit SHA")
    det.add_argument("--apps", help="Comma-separated needs_detap app slugs (default: all needs_detap apps)")
    det.add_argument("--batch-size", type=int, default=5)
    det.add_argument("--max-retries", type=int, default=1)
    det.add_argument("--lane", choices=["fast", "slow"], default="fast")
    det.add_argument("--manifest", help="Path to heretek/manifest.json")
    det.add_argument("--dry-run", action="store_true", help="Print selected apps/goals and exit")
    det.add_argument("--result-file", help="Write full JSON result to this path")

    fix = sub.add_parser("agent-fix", help="Trigger agent_fix (R5) for one app or print its goal with --dry-run")
    fix.add_argument("--commit", required=False, help="Exact 40-hex base commit SHA")
    fix.add_argument("--app", required=True, help="Heretek-exclusive app slug")
    fix.add_argument("--classification", default="", help="FAIL_* classification from STATUS.md")
    fix.add_argument("--max-retries", type=int, default=1)
    fix.add_argument("--lane", choices=["fast", "slow"], default="fast")
    fix.add_argument("--dry-run", action="store_true", help="Print the dispatch goal and exit")
    fix.add_argument("--result-file", help="Write full JSON result to this path")

    args = parser.parse_args(argv)
    if args.command == "worker":
        if Hatchet is None:
            raise SystemExit("hatchet_sdk is not installed on this host")
        hatchet = Hatchet()
        matrix_run, _child, detap_rebuild, agent_fix = build_workflows(hatchet)
        worker = hatchet.worker(
            "factory-orchestrator",
            slots=50,
            workflows=[matrix_run, detap_rebuild, agent_fix],
        )
        LOG.info("orchestrator worker starting (hatchet host=%s)", os.environ.get("HATCHET_CLIENT_HOST_PORT", "from token"))
        worker.start()
        return 0
    if args.command == "trigger":
        return asyncio.run(trigger_matrix(args))
    if args.command == "detap":
        return asyncio.run(trigger_detap(args))
    if args.command == "agent-fix":
        return asyncio.run(trigger_agent_fix(args))
    parser.error(f"unknown command: {args.command}")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
