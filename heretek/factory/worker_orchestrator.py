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
import json
import logging
import os
import re
import shlex
import shutil
import subprocess
import sys
from collections import Counter, deque
from datetime import datetime, timezone
from datetime import timedelta
from pathlib import Path
from typing import Any

try:
    from hatchet_sdk import Context, DesiredWorkerLabel, Hatchet, TaskDefaults
except ImportError:  # dry-run / tests on hosts without the SDK installed
    Context = Any  # type: ignore[assignment,misc]
    DesiredWorkerLabel = None  # type: ignore[assignment]
    Hatchet = None  # type: ignore[assignment]
    TaskDefaults = None  # type: ignore[assignment]

try:
    from models import (
        AgentFixInput,
        AgentFixResult,
        DetapRebuildInput,
        DetapRebuildResult,
        MatrixInput,
        MatrixResult,
        RunCtInput,
    )
except ImportError:  # --dry-run on hosts without pydantic; models only needed live
    AgentFixInput = None  # type: ignore[assignment,misc]
    AgentFixResult = None  # type: ignore[assignment,misc]
    DetapRebuildInput = None  # type: ignore[assignment,misc]
    DetapRebuildResult = None  # type: ignore[assignment,misc]
    MatrixInput = None  # type: ignore[assignment,misc]
    MatrixResult = None  # type: ignore[assignment,misc]
    RunCtInput = None  # type: ignore[assignment,misc]

from fix_agent import (
    build_detap_goal,
    build_fix_goal,
    find_tap_references,
    flip_manifest_detapped,
    initial_report,
    run_with_retries_async,
)
from scope import load_manifest, partition_requested, select_apps

LOG = logging.getLogger("heretek.factory.orchestrator")

# --- detap_rebuild / agent_fix live dispatch configuration (R4/R5) ---
AGENT_HOST = os.environ.get("FACTORY_AGENT_HOST", "factory-agent")
AGENT_TIMEOUT = int(os.environ.get("FACTORY_AGENT_TIMEOUT", "1800"))
# NOTE: tools must stay ENABLED (no --no-tools) or the agent cannot edit files.
AGENT_CMD = os.environ.get("FACTORY_AGENT_CMD", "omk -p --provider omniroute --model factory")
REPO_URL = os.environ.get("FACTORY_REPO_URL", "https://github.com/Heretek-AI/ProxmoxVE.git")
SHARD_HOSTS = {"fast": "pve-test-fast", "slow": "pve-test-slow"}
RUNS_DIR = Path(os.environ.get("FACTORY_RUNS_DIR", ".omk/runs"))


def _run_cmd(argv: list[str], *, timeout: int = 300, cwd: str | None = None) -> tuple[int, str]:
    proc = subprocess.run(
        argv, capture_output=True, text=True, timeout=timeout, cwd=cwd, check=False
    )
    return proc.returncode, (proc.stdout or "") + (proc.stderr or "")


def _ssh_agent(script: str, *, timeout: int = 600) -> tuple[int, str]:
    """Run a bash script as the factory user on factory-agent (LXC 151).

    ssh joins its arguments with spaces and the remote shell re-parses them,
    so ``su - factory -c <script>`` would feed only the script's first word
    to ``-c`` and leak its flags to ``su``.  Quote the script as a single
    shell word so it reaches ``su -c`` intact (login shell also gives the
    factory user its normal HOME/PATH).
    """
    return _run_cmd(
        ["ssh", "-o", "BatchMode=yes", AGENT_HOST, "su", "-", "factory", "-c", shlex.quote(script)],
        timeout=timeout,
    )


def _agent_prepare_candidate(
    *, app: str, kind: str, base_sha: str, goal: str, attempt_no: int
) -> dict[str, Any]:
    """Dispatch OMK/OpenCode on factory-agent; return the candidate bundle.

    Sync and blocking (call via ``asyncio.to_thread``).  On success the
    result carries ``candidate_sha``, ``branch``, ``bundle`` (local path)
    and ``clone_dir`` (local checkout of the candidate).  On any failure
    ``classification`` is ``FAIL_DETAP`` (detap) or ``FAIL_OTHER`` (fix)
    with an ``error`` — no broken candidate is ever gated as PASS.
    """
    fail = "FAIL_DETAP" if kind == "detap_rebuild" else "FAIL_OTHER"
    # Unique per invocation: two triggers (or a restarted pilot) must never
    # collide on agent worktrees/branches/bundles with identical stamps.
    uniq = datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S") + "-" + os.urandom(3).hex()
    stamp = f"{kind}-{app}-{base_sha[:12]}-a{attempt_no}-{uniq}"
    branch = f"factory/{kind.split('_')[0]}-{stamp}"
    worktrees = "/srv/factory/worktrees"
    agent_wt = f"{worktrees}/{stamp}"
    agent_bundle = f"/tmp/{stamp}.bundle"
    runs_root = RUNS_DIR / stamp
    runs_root.mkdir(parents=True, exist_ok=True)
    log_path = runs_root / "agent.log"
    steps: list[str] = []

    def _step(name: str, rc: int, out: str) -> None:
        steps.append(f"[{name}] rc={rc}\n{out[-4000:]}")

    # 1. Prepare an isolated worktree on the agent.  Each attempt gets its
    #    OWN clone (no shared repo-cache): concurrent attempts racing a
    #    shared fetch/worktree metadata caused 'cannot lock ref' failures.
    agent_clone = f"{worktrees}/{stamp}-clone"
    prep = (
        f"set -e; mkdir -p {worktrees}; "
        # Trust only the factory paths we own (never a blanket safe.directory *).
        f"git config --global --add safe.directory {shlex.quote(agent_clone)} 2>/dev/null || true; "
        f"git config --global --add safe.directory {shlex.quote(agent_wt)} 2>/dev/null || true; "
        f"rm -rf {shlex.quote(agent_clone)} {shlex.quote(agent_wt)}; "
        f"git clone -q {shlex.quote(REPO_URL)} {shlex.quote(agent_clone)}; "
        f"cd {shlex.quote(agent_clone)}; git fetch -q -f origin '+refs/heads/*:refs/remotes/origin/*'; "
        f"git worktree add -q -B {shlex.quote(branch)} {shlex.quote(agent_wt)} {shlex.quote(base_sha)}"
    )
    rc, out = _ssh_agent(prep, timeout=900)
    _step("prepare", rc, out)
    if rc != 0:
        log_path.write_text("\n".join(steps), encoding="utf-8")
        return {"classification": fail, "error": f"agent prepare failed: {out.strip()[-500:]}", "log_path": str(log_path)}

    # 2. Dispatch the agent headlessly in the worktree (OMK completion gate is
    #    the shard matrix_run PASS applied by the caller, not the agent).
    #    --session-dir per attempt: concurrent OMK runs sharing
    #    ~/.omk/agent session files collide with EACCES/corruption.
    dispatch = (
        "set -a; . /etc/factory-ai/omniroute.env 2>/dev/null; set +a; "
        f"mkdir -p {shlex.quote(agent_wt)}/.omk-session; "
        f"cd {shlex.quote(agent_wt)} && HOME=/home/factory timeout {AGENT_TIMEOUT} "
        f"{AGENT_CMD} --session-dir {shlex.quote(agent_wt)}/.omk-session {shlex.quote(goal)}"
    )
    rc, out = _ssh_agent(dispatch, timeout=AGENT_TIMEOUT + 300)
    _step("dispatch", rc, out)
    log_path.write_text("\n".join(steps), encoding="utf-8")
    if rc != 0:
        return {"classification": fail, "error": f"agent dispatch failed rc={rc}: {out.strip()[-500:]}", "log_path": str(log_path)}

    # 3. Commit whatever the agent changed and bundle the candidate branch.
    collect = (
        f"cd {shlex.quote(agent_wt)}; "
        "git add -A -- ct install heretek frontend/public/json; "
        "if git diff --cached --quiet; then echo NO_CHANGES; exit 3; fi; "
        f"git -c user.name=factory -c user.email=factory@heretek.one commit -q -m {shlex.quote(f'fix(factory): {kind} {app} (automated)')}; "
        # Bundle by checked-out HEAD SHA, not the branch name: inside a
        # linked worktree the branch ref may not resolve as expected.
        f"git rev-parse HEAD; git bundle create {shlex.quote(agent_bundle)} HEAD"
    )
    rc, out = _ssh_agent(collect, timeout=600)
    _step("collect", rc, out)
    log_path.write_text("\n".join(steps), encoding="utf-8")
    if rc != 0:
        return {"classification": fail, "error": f"agent produced no usable commit rc={rc}: {out.strip()[-500:]}", "log_path": str(log_path)}
    candidate_sha = ""
    bundle_sha_lines = [ln.strip() for ln in out.splitlines() if re.fullmatch(r"[0-9a-f]{40}", ln.strip())]
    if bundle_sha_lines:
        candidate_sha = bundle_sha_lines[-1]

    # 4. Fetch the bundle locally and materialise a clone of the candidate.
    local_bundle = runs_root / f"{stamp}.bundle"
    rc, out = _run_cmd(["scp", "-q", f"{AGENT_HOST}:{agent_bundle}", str(local_bundle)], timeout=600)
    _step("scp-bundle", rc, out)
    if rc != 0 or not local_bundle.is_file():
        log_path.write_text("\n".join(steps), encoding="utf-8")
        return {"classification": fail, "error": f"bundle fetch failed: {out.strip()[-500:]}", "log_path": str(log_path)}
    clone_dir = runs_root / "clone"
    # Idempotent: a previous attempt in this stamp dir may have left a clone.
    if clone_dir.exists():
        shutil.rmtree(clone_dir, ignore_errors=True)
    rc, out = _run_cmd(["git", "clone", "-q", str(local_bundle), str(clone_dir)], timeout=600)
    if rc == 0 and candidate_sha:
        # Bundle-by-HEAD: check out the exact candidate commit.
        rc, out = _run_cmd(["git", "checkout", "-q", candidate_sha], cwd=str(clone_dir), timeout=120)
    _step("clone", rc, out)
    if rc != 0:
        log_path.write_text("\n".join(steps), encoding="utf-8")
        return {"classification": fail, "error": f"bundle clone failed: {out.strip()[-500:]}", "log_path": str(log_path)}
    if not candidate_sha:
        _rc, sha_out = _run_cmd(["git", "rev-parse", "HEAD"], cwd=str(clone_dir), timeout=60)
        candidate_sha = sha_out.strip().splitlines()[-1] if sha_out.strip() else ""
    return {
        "classification": "CANDIDATE",
        "candidate_sha": candidate_sha,
        "branch": branch,
        "bundle": str(local_bundle),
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
    *, app: str, kind: str, prepared: dict[str, Any], lane: str, manifest: dict[str, Any]
) -> dict[str, Any]:
    """On gate PASS: flip manifest (detap), re-bundle, try to open a PR."""
    clone_dir = Path(prepared["clone_dir"])
    branch = str(prepared["branch"])
    stamp = str(prepared["stamp"])
    result: dict[str, Any] = {"candidate_sha": prepared.get("candidate_sha"), "pr": None, "pr_blocker": None}
    if kind == "detap_rebuild":
        manifest_path = clone_dir / "heretek" / "manifest.json"
        try:
            current = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest_path.write_text(
                json.dumps(flip_manifest_detapped(current, app), indent=2, sort_keys=True) + "\n",
                encoding="utf-8",
            )
            _run_cmd(["git", "add", "heretek/manifest.json"], cwd=str(clone_dir), timeout=60)
            _run_cmd(
                ["git", "-c", "user.name=factory", "-c", "user.email=factory@heretek.one",
                 "commit", "-q", "-m", f"chore(manifest): mark {app} detapped after exact-SHA PASS"],
                cwd=str(clone_dir), timeout=60,
            )
            _rc, sha_out = _run_cmd(["git", "rev-parse", "HEAD"], cwd=str(clone_dir), timeout=60)
            if sha_out.strip():
                result["candidate_sha"] = sha_out.strip().splitlines()[-1]
            bundle2 = clone_dir.parent / f"{stamp}-final.bundle"
            _run_cmd(["git", "bundle", "create", str(bundle2), "HEAD"], cwd=str(clone_dir), timeout=300)
            _transport_bundle_to_shard(str(bundle2), branch, stamp, lane)
            result["bundle"] = str(bundle2)
        except Exception as exc:  # noqa: BLE001 - PR bookkeeping must not hide a PASS
            result["pr_blocker"] = f"manifest flip/bundle failed: {exc}"
    # Opening the PR needs push credentials + gh on factory-core; never fake it.
    # Token (GitHub App installation) is minted by factory-app-token-refresh.timer
    # into /etc/factory/github-token.env and sourced by the orchestrator unit;
    # gh picks GH_TOKEN up from the environment automatically.
    if shutil.which("gh"):
        # Push the candidate branch first (gh pr create needs it on the remote).
        # Auth: GH_TOKEN from the App token refresher (orchestrator env); the
        # token is never written into the remote URL on disk beyond this process.
        push_rc, push_out = _run_cmd(
            ["git", "push", "-q", "origin", f"HEAD:refs/heads/{branch}"],
            timeout=300, cwd=str(clone_dir),
        )
        if push_rc != 0:
            result["pr_blocker"] = f"git push failed rc={push_rc}: {push_out.strip()[-500:]}"
            return result
        rc, out = _run_cmd(
            [
                "gh", "pr", "create", "--head", branch,
                "--title", f"fix(factory): {kind} {app}",
                "--body",
                "Automated factory candidate gated on exact-SHA PASS in Proxmox.\n\n"
                f"- Candidate: `{result.get('candidate_sha')}`\n"
                "- Gate: fresh LXC install + service/port probe + update_script on pve-test-fast/slow\n"
                "- Evidence: `.omk/runs/` report + shard result JSON for this candidate SHA\n"
                "- Tap check: zero homebrew-tap references in ct/install scripts\n",
            ],
            timeout=300, cwd=str(clone_dir),
        )
        if rc == 0:
            result["pr"] = out.strip().splitlines()[-1] if out.strip() else branch
        else:
            result["pr_blocker"] = f"gh pr create failed rc={rc}: {out.strip()[-500:]}"
    else:
        result["pr_blocker"] = (
            "gh/push credentials unavailable on factory-core; candidate branch "
            f"{branch} @ {result['candidate_sha']} is bundled at {result.get('bundle', prepared.get('bundle'))} — push it and open the PR with the gate log as proof."
        )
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
        "vmid": out.get("vmid", 900 + slot),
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
    """Build the matrix_run workflow and the child run-ct-app handle."""
    if hatchet is None or DesiredWorkerLabel is None:
        raise RuntimeError("hatchet_sdk is not installed; cannot build workflows")

    child_run_ct = hatchet.workflow(
        name="run-ct-app",
        input_validator=RunCtInput,
        task_defaults=TaskDefaults(
            execution_timeout=timedelta(hours=2),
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
                    "vmid": 900 + slot,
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
                        "vmid": 900 + slot,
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
    detap_rebuild = hatchet.workflow(
        name="detap_rebuild",
        description="Remove homebrew-tap deps via factory-agent, gate on exact-SHA shard PASS",
        input_validator=DetapRebuildInput,
        task_defaults=TaskDefaults(
            execution_timeout=timedelta(hours=12),
            schedule_timeout=timedelta(hours=1),
        ),
    )
    agent_fix = hatchet.workflow(
        name="agent_fix",
        description="Evidence-gated AI fix for one FAIL_* heretek-exclusive app",
        input_validator=AgentFixInput,
        task_defaults=TaskDefaults(
            execution_timeout=timedelta(hours=12),
            schedule_timeout=timedelta(hours=1),
        ),
    )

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
    ) -> dict[str, Any]:
        # The slot is acquired only for the gate run below; agent dispatch
        # (the long pole) must not hog a shard slot.  Concurrent attempts can
        # therefore never collide on the same VMID=900N.
        prepared = await asyncio.to_thread(
            _agent_prepare_candidate,
            app=app, kind=kind, base_sha=base_sha, goal=goal, attempt_no=attempt_no,
        )
        attempt: dict[str, Any] = {
            "attempt": attempt_no,
            "candidate_sha": prepared.get("candidate_sha"),
            "log_path": prepared.get("log_path"),
            "error": prepared.get("error"),
            "classification": prepared.get("classification", "FAIL_OTHER"),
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
            app=app, kind=kind, prepared=prepared, lane=lane, manifest=manifest,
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

    @detap_rebuild.task(name="detap_rebuild", retries=0, execution_timeout=timedelta(hours=12))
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

    @agent_fix.task(name="agent_fix", retries=0, execution_timeout=timedelta(hours=12))
    async def agent_fix_task(input: AgentFixInput, ctx: Context) -> AgentFixResult:
        manifest = load_manifest()
        entry = manifest.get("apps", {}).get(input.app, {})
        classification = input.classification or str(entry.get("status") or "FAIL_OTHER")
        report = initial_report(input.app, "agent_fix", input.commit_sha)
        report["classification"] = classification
        if entry.get("scope") != "heretek-exclusive":
            report["status"] = "FAIL_OTHER"
            report["error"] = "app is not heretek-exclusive in manifest; agent_fix refuses it"
        elif await _active_run_for(input.app):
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
