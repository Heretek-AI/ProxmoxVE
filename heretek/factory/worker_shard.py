#!/usr/bin/env python3
"""Hatchet shard worker for pve-test-fast (slots 1..6) and pve-test-slow (7..8).

Runs on the nested Proxmox test VMs as a systemd service.  For each
``run-ct-app`` task it prepares an isolated git worktree at the requested
commit (one per slot, no shared-checkout races), invokes
``harness/run_ct_test.sh`` (which maps slot N -> VMID 900N and tears the CT
down in an EXIT trap), and returns the structured result to the orchestrator.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import shutil
import subprocess
import sys
from datetime import timedelta
from pathlib import Path
from typing import Any

from hatchet_sdk import Context, Hatchet, TaskDefaults, WorkerLabel

from models import RunCtInput, ShardRunResult

LOG = logging.getLogger("heretek.factory.shard")
APP_DIR = Path(__file__).resolve().parent
HARNESS = APP_DIR / "harness" / "run_ct_test.sh"

LANE = os.environ.get("FACTORY_LANE", "fast").strip().lower()
DEFAULT_SLOTS = 6 if LANE == "fast" else 2
DEFAULT_SLOT_IDS = "1,2,3,4,5,6" if LANE == "fast" else "7,8"
DEFAULT_TIMEOUT = 1800 if LANE == "fast" else 3600
DEFAULT_CPU = 4 if LANE == "fast" else 6
DEFAULT_RAM = 3072 if LANE == "fast" else 7168
DEFAULT_DISK = 16 if LANE == "fast" else 32

SLOTS = int(os.environ.get("FACTORY_SLOTS", str(DEFAULT_SLOTS)))
SLOT_IDS = [int(part) for part in os.environ.get("FACTORY_SLOT_IDS", DEFAULT_SLOT_IDS).split(",") if part.strip()]
MAX_TIMEOUT = int(os.environ.get("FACTORY_TIMEOUT", str(DEFAULT_TIMEOUT)))
REPO_DIR = Path(os.environ.get("FACTORY_REPO_DIR", "/srv/factory/repo"))
WORKTREE_ROOT = Path(os.environ.get("FACTORY_WORKTREE_ROOT", "/srv/factory/worktrees"))
ARTIFACT_ROOT = Path(os.environ.get("FACTORY_ARTIFACT_DIR", "/srv/factory/results"))
CORE_DIR = os.environ.get("FACTORY_CORE_DIR", "/srv/factory/core")
MAX_CPU = os.environ.get("FACTORY_MAX_CPU", str(DEFAULT_CPU))
MAX_RAM = os.environ.get("FACTORY_MAX_RAM_MB", str(DEFAULT_RAM))
MAX_DISK = os.environ.get("FACTORY_MAX_DISK_GB", str(DEFAULT_DISK))

_git_lock = asyncio.Lock()
_worktree_lock = asyncio.Lock()


def _run(cmd: list[str], *, cwd: Path | None = None, timeout: int = 120, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


async def _ensure_commit(commit_sha: str) -> None:
    async with _git_lock:
        exists = await asyncio.to_thread(
            _run, ["git", "cat-file", "-e", f"{commit_sha}^{{commit}}"], cwd=REPO_DIR
        )
        if exists.returncode == 0:
            return
        LOG.info("commit %s missing; fetching origin branches", commit_sha[:12])
        fetch = await asyncio.to_thread(
            _run,
            ["git", "fetch", "--prune", "--tags", "origin", "+refs/heads/*:refs/remotes/origin/*"],
            cwd=REPO_DIR,
            timeout=180,
        )
        if fetch.returncode != 0:
            raise RuntimeError(f"git fetch failed: {fetch.stderr.strip()[-500:]}")
        exists = await asyncio.to_thread(
            _run, ["git", "cat-file", "-e", f"{commit_sha}^{{commit}}"], cwd=REPO_DIR
        )
        if exists.returncode != 0:
            raise RuntimeError(f"commit not found in {REPO_DIR}: {commit_sha}")


async def _prepare_worktree(commit_sha: str, slot: int) -> Path:
    await _ensure_commit(commit_sha)
    path = WORKTREE_ROOT / f"slot-{slot}"
    async with _worktree_lock:
        WORKTREE_ROOT.mkdir(parents=True, exist_ok=True)

        def _prepare() -> None:
            if path.exists():
                _run(["git", "worktree", "remove", "--force", str(path)], cwd=REPO_DIR)
                if path.exists():
                    shutil.rmtree(path, ignore_errors=True)
            _run(["git", "worktree", "prune"], cwd=REPO_DIR)
            result = _run(
                ["git", "worktree", "add", "--detach", "--force", str(path), commit_sha],
                cwd=REPO_DIR,
            )
            if result.returncode != 0:
                raise RuntimeError(f"git worktree add failed: {result.stderr.strip()[-500:]}")

        await asyncio.to_thread(_prepare)
    return path


async def _remove_worktree(path: Path) -> None:
    async with _worktree_lock:
        def _remove() -> None:
            _run(["git", "worktree", "remove", "--force", str(path)], cwd=REPO_DIR)
            if path.exists():
                shutil.rmtree(path, ignore_errors=True)
            _run(["git", "worktree", "prune"], cwd=REPO_DIR)

        await asyncio.to_thread(_remove)


def _fallback_result(
    task_input: RunCtInput,
    *,
    error: str,
    log_path: str | None = None,
    result_path: str | None = None,
    timeout: int = 0,
) -> dict[str, Any]:
    return ShardRunResult(
        app=task_input.app,
        commit_sha=task_input.commit_sha,
        slot=task_input.slot,
        vmid=9000 + task_input.slot,
        lane=LANE,
        status="FAIL_OTHER",
        classification="FAIL_OTHER",
        duration_seconds=timeout,
        log_path=log_path,
        result_path=result_path,
        worker=os.environ.get("HOSTNAME", "shard"),
        error=error,
    ).model_dump()


def build_workflow(hatchet: Hatchet) -> Any:
    workflow = hatchet.workflow(
        name="run-ct-app",
        description="Run one ProxmoxVE CT install + probe + update on a nested PVE shard",
        input_validator=RunCtInput,
        task_defaults=TaskDefaults(
            execution_timeout=timedelta(seconds=MAX_TIMEOUT + 600),
            schedule_timeout=timedelta(hours=1),
        ),
    )

    @workflow.task(name="run_ct_app", retries=0, execution_timeout=timedelta(seconds=MAX_TIMEOUT + 600))
    async def run_ct_app(task_input: RunCtInput, ctx: Context) -> dict[str, Any]:
        if task_input.slot not in SLOT_IDS:
            return _fallback_result(
                task_input,
                error=f"slot {task_input.slot} not allowed on lane {LANE} (allowed: {SLOT_IDS})",
            )
        timeout = min(task_input.timeout_seconds or MAX_TIMEOUT, MAX_TIMEOUT)
        commit_short = task_input.commit_sha[:12]
        out_dir = ARTIFACT_ROOT / commit_short
        out_dir.mkdir(parents=True, exist_ok=True)
        log_path = out_dir / f"{task_input.app}-slot{task_input.slot}.log"
        result_path = out_dir / f"{task_input.app}-slot{task_input.slot}.json"

        worktree: Path | None = None
        started = asyncio.get_running_loop().time()
        stdout = ""
        try:
            worktree = await _prepare_worktree(task_input.commit_sha, task_input.slot)
            env = os.environ.copy()
            env.update(
                {
                    "FACTORY_REPO_DIR": str(worktree),
                    "FACTORY_CORE_DIR": CORE_DIR,
                    "FACTORY_ARTIFACT_DIR": str(out_dir),
                    "FACTORY_RESULT_JSON": str(result_path),
                    "FACTORY_MAX_CPU": MAX_CPU,
                    "FACTORY_MAX_RAM_MB": MAX_RAM,
                    "FACTORY_MAX_DISK_GB": MAX_DISK,
                }
            )
            cmd = [
                "bash",
                str(HARNESS),
                "--commit",
                task_input.commit_sha,
                "--app",
                task_input.app,
                "--slot",
                str(task_input.slot),
                "--timeout",
                str(timeout),
                "--repo-dir",
                str(worktree),
            ]
            if task_input.probe_port is not None:
                cmd += ["--probe-port", str(task_input.probe_port)]
            LOG.info("slot=%s app=%s commit=%s starting harness", task_input.slot, task_input.app, commit_short)
            proc = await asyncio.create_subprocess_exec(
                *cmd,
                cwd=str(worktree),
                env=env,
                stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.STDOUT,
            )
            try:
                stdout_bytes, _ = await asyncio.wait_for(proc.communicate(), timeout=timeout + 180)
                stdout = stdout_bytes.decode("utf-8", errors="replace")
            except asyncio.TimeoutError:
                proc.kill()
                await proc.wait()
                elapsed = int(asyncio.get_running_loop().time() - started)
                result = _fallback_result(
                    task_input,
                    error=f"shard task timed out after {timeout + 180}s",
                    log_path=str(log_path),
                    result_path=str(result_path),
                    timeout=elapsed,
                )
                result["status"] = "FAIL_TIMEOUT"
                result["classification"] = "FAIL_TIMEOUT"
                result["timed_out"] = True
                return result

            if result_path.is_file():
                payload = json.loads(result_path.read_text(encoding="utf-8"))
                payload.setdefault("lane", LANE)
                payload["worker"] = os.environ.get("HOSTNAME", "shard")
                payload["result_path"] = str(result_path)
                return payload

            elapsed = int(asyncio.get_running_loop().time() - started)
            return _fallback_result(
                task_input,
                error=f"harness produced no result json (rc={proc.returncode}): {stdout.strip()[-500:]}",
                log_path=str(log_path),
                result_path=str(result_path),
                timeout=elapsed,
            )
        except Exception as exc:  # noqa: BLE001 - return structured failure to orchestrator
            LOG.exception("slot=%s app=%s failed", task_input.slot, task_input.app)
            elapsed = int(asyncio.get_running_loop().time() - started)
            return _fallback_result(
                task_input,
                error=f"{type(exc).__name__}: {exc}",
                log_path=str(log_path),
                result_path=str(result_path),
                timeout=elapsed,
            )
        finally:
            if worktree is not None and os.environ.get("FACTORY_KEEP_WORKTREES", "0") != "1":
                try:
                    await _remove_worktree(worktree)
                except Exception:  # noqa: BLE001
                    LOG.exception("failed to remove worktree %s", worktree)

    return workflow


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    if not HARNESS.is_file():
        LOG.error("harness not found: %s", HARNESS)
        return 2
    if not (REPO_DIR / ".git").exists():
        LOG.error("factory repo checkout missing: %s", REPO_DIR)
        return 2
    if LANE not in {"fast", "slow"}:
        LOG.error("FACTORY_LANE must be fast or slow, got %r", LANE)
        return 2
    ARTIFACT_ROOT.mkdir(parents=True, exist_ok=True)
    WORKTREE_ROOT.mkdir(parents=True, exist_ok=True)
    hatchet = Hatchet()
    workflow = build_workflow(hatchet)
    worker = hatchet.worker(
        f"factory-shard-{LANE}",
        slots=SLOTS,
        labels=[WorkerLabel(key="lane", value=LANE)],
        workflows=[workflow],
    )
    LOG.info(
        "shard worker starting lane=%s slots=%s slot_ids=%s timeout=%ss caps=cpu:%s/ram:%sMB/disk:%sGB repo=%s",
        LANE,
        SLOTS,
        SLOT_IDS,
        MAX_TIMEOUT,
        MAX_CPU,
        MAX_RAM,
        MAX_DISK,
        REPO_DIR,
    )
    worker.start()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
