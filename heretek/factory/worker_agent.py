#!/usr/bin/env python3
"""Hatchet agent worker for Heretek software factory (runs on LXC 151 factory-agent).

Registers worker ``factory-agent`` with label ``role=agent`` and workflow
``prepare-candidate`` (task ``prepare_candidate``).  Maintains a shared bare/mirror
repository cache under an ``asyncio.Lock``, checks out isolated per-attempt
worktrees, invokes ``omk -p --provider omniroute --model factory``, validates with
``pregate.py`` (running 1 repair turn on pre-gate failure), commits with the
attributed ``heretek-factory[bot]`` ``--signoff``, creates a git bundle, and
cleans up the worktree in ``finally``.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

try:
    from hatchet_sdk import (
        ConcurrencyStrategy,
        Context,
        DesiredWorkerLabel,
        Hatchet,
        TaskDefaults,
        WorkerLabel,
    )
except ImportError:  # tests / dry-run on hosts without hatchet_sdk
    ConcurrencyStrategy = None  # type: ignore[assignment,misc]
    Context = Any  # type: ignore[assignment,misc]
    DesiredWorkerLabel = None  # type: ignore[assignment]
    Hatchet = None  # type: ignore[assignment]
    TaskDefaults = None  # type: ignore[assignment]
    WorkerLabel = None  # type: ignore[assignment]

try:
    from models import PrepareCandidateInput, PrepareCandidateResult
except ImportError:
    PrepareCandidateInput = None  # type: ignore[assignment,misc]
    PrepareCandidateResult = None  # type: ignore[assignment,misc]

from fix_agent import TAP_REFERENCE_RE, find_tap_references
from prune_factory_runs import prune_agent

LOG = logging.getLogger("heretek.factory.agent")
APP_DIR = Path(__file__).resolve().parent

REPO_URL = os.environ.get("FACTORY_REPO_URL", "https://github.com/Heretek-AI/ProxmoxVE.git")
WORKTREE_ROOT = Path(os.environ.get("FACTORY_WORKTREE_ROOT", "/srv/factory/worktrees"))
REPO_CACHE = Path(os.environ.get("FACTORY_REPO_CACHE", str(WORKTREE_ROOT / "repo-cache")))
BUNDLES_DIR = Path(os.environ.get("FACTORY_BUNDLES_DIR", "/srv/factory/bundles"))
OMNIROUTE_ENV_FILE = Path(os.environ.get("FACTORY_OMNIROUTE_ENV", "/etc/factory-ai/omniroute.env"))
AGENT_CMD = os.environ.get("FACTORY_AGENT_CMD", "omk -p --provider omniroute --model factory")
AGENT_TIMEOUT = int(os.environ.get("FACTORY_AGENT_TIMEOUT", "1800"))
AGENT_SLOTS = int(os.environ.get("FACTORY_AGENT_SLOTS", "3"))
BUNDLE_RETENTION_SECONDS = int(os.environ.get("FACTORY_BUNDLE_RETENTION_SECONDS", "86400"))

BOT_NAME = "heretek-factory[bot]"
BOT_EMAIL = "373018029+heretek-factory[bot]@users.noreply.github.com"

EXPLICIT_STAGE_PATHS = (
    "ct",
    "install",
    "heretek/manifest.json",
    "heretek/lib",
    "frontend/public/json",
)

_cache_lock = asyncio.Lock()


def _load_env_file(path: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    if not path.is_file():
        return out
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return out
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[7:].strip()
        if "=" not in line:
            continue
        key, val = line.split("=", 1)
        out[key.strip()] = val.strip().strip('"').strip("'")
    return out


def _run_sync(
    argv: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 300,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        argv,
        cwd=str(cwd) if cwd else None,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


async def _run_async(
    argv: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 1800,
) -> tuple[int, str]:
    proc = await asyncio.create_subprocess_exec(
        *argv,
        cwd=str(cwd) if cwd else None,
        env=env,
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT,
    )
    try:
        stdout_bytes, _ = await asyncio.wait_for(proc.communicate(), timeout=timeout)
        return proc.returncode or 0, stdout_bytes.decode("utf-8", errors="replace")
    except asyncio.TimeoutError:
        proc.kill()
        await proc.wait()
        return 124, f"command timed out after {timeout}s"


async def _ensure_base_worktree(base_sha: str, wt: Path) -> None:
    """Ensure bare/mirror repo cache has ``base_sha`` and create worktree ``wt``."""
    async with _cache_lock:
        def _prep() -> None:
            WORKTREE_ROOT.mkdir(parents=True, exist_ok=True)
            BUNDLES_DIR.mkdir(parents=True, exist_ok=True)

            if not (REPO_CACHE / "HEAD").is_file():
                if REPO_CACHE.exists():
                    shutil.rmtree(REPO_CACHE, ignore_errors=True)
                res = _run_sync(["git", "clone", "--mirror", "-q", REPO_URL, str(REPO_CACHE)], timeout=600)
                if res.returncode != 0:
                    raise RuntimeError(f"git clone --mirror failed: {res.stderr.strip()[-500:]}")

            has_commit = _run_sync(
                ["git", "-C", str(REPO_CACHE), "cat-file", "-e", f"{base_sha}^{{commit}}"],
                timeout=30,
            )
            if has_commit.returncode != 0:
                fetch = _run_sync(
                    [
                        "git", "-C", str(REPO_CACHE), "fetch", "--prune", "-q",
                        "origin", "+refs/heads/*:refs/remotes/origin/*", "+refs/*:refs/*",
                    ],
                    timeout=300,
                )
                if fetch.returncode != 0:
                    raise RuntimeError(f"repo-cache fetch failed: {fetch.stderr.strip()[-500:]}")
                has_commit = _run_sync(
                    ["git", "-C", str(REPO_CACHE), "cat-file", "-e", f"{base_sha}^{{commit}}"],
                    timeout=30,
                )
                if has_commit.returncode != 0:
                    raise RuntimeError(f"base_sha {base_sha} not found in {REPO_CACHE}")

            if wt.exists():
                _run_sync(["git", "-C", str(REPO_CACHE), "worktree", "remove", "--force", str(wt)], timeout=60)
                shutil.rmtree(wt, ignore_errors=True)
            _run_sync(["git", "-C", str(REPO_CACHE), "worktree", "prune"], timeout=60)

            add = _run_sync(
                ["git", "-C", str(REPO_CACHE), "worktree", "add", "--detach", "--force", "-q", str(wt), base_sha],
                timeout=120,
            )
            if add.returncode != 0:
                raise RuntimeError(f"git worktree add failed: {add.stderr.strip()[-500:]}")

        await asyncio.to_thread(_prep)


async def _cleanup_worktree(wt: Path) -> None:
    async with _cache_lock:
        def _rm() -> None:
            if (REPO_CACHE / "HEAD").is_file():
                _run_sync(["git", "-C", str(REPO_CACHE), "worktree", "remove", "--force", str(wt)], timeout=60)
            if wt.exists():
                shutil.rmtree(wt, ignore_errors=True)
            if (REPO_CACHE / "HEAD").is_file():
                _run_sync(["git", "-C", str(REPO_CACHE), "worktree", "prune"], timeout=60)

        await asyncio.to_thread(_rm)


def _prune_stale_bundles(bundles_dir: Path, *, max_age_seconds: int = BUNDLE_RETENTION_SECONDS) -> int:
    if not bundles_dir.is_dir():
        return 0
    now = time.time()
    removed = 0
    for child in bundles_dir.iterdir():
        if child.is_symlink() or not child.is_file() or child.suffix != ".bundle":
            continue
        try:
            if (now - child.stat().st_mtime) >= max_age_seconds:
                child.unlink(missing_ok=True)
                removed += 1
        except OSError:
            continue
    return removed


def _sync_detap_manifest_flag(wt: Path, app: str) -> None:
    """For detap_rebuild, flip needs_detap/uses_homebrew_tap=false (keep status=UNTESTED)
    once TAP_REFERENCE_RE is zero so full test_manifest.py passes in pregate."""
    manifest_path = wt / "heretek" / "manifest.json"
    if not manifest_path.is_file():
        return
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return
    entry = manifest.get("apps", {}).get(app)
    if not isinstance(entry, dict):
        return

    paths = [wt / "ct" / f"{app}.sh", wt / "install" / f"{app}-install.sh"]
    for sup in entry.get("support_files", []) or []:
        paths.append(wt / str(sup))
    if find_tap_references(paths):
        return
    # Double-check concatenated text like test_manifest.py does.
    combined = "".join(p.read_text(encoding="utf-8", errors="ignore") for p in paths if p.is_file())
    if TAP_REFERENCE_RE.search(combined):
        return

    if entry.get("needs_detap") is False and entry.get("uses_homebrew_tap") is False:
        return
    entry["needs_detap"] = False
    entry["uses_homebrew_tap"] = False
    if entry.get("status") == "PASS":
        entry["status"] = "UNTESTED"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")


async def _run_pregate(wt: Path, *, app: str, require_no_tap: bool) -> tuple[bool, list[str]]:
    cmd = [
        sys.executable,
        str(APP_DIR / "pregate.py"),
        "--repo-root",
        str(wt),
        "--app",
        app,
        "--json",
    ]
    if require_no_tap:
        cmd.append("--require-no-tap")
    rc, out = await _run_async(cmd, cwd=wt, timeout=240)
    try:
        payload = json.loads(out)
        return bool(payload.get("ok")), [str(e) for e in payload.get("errors", [])]
    except json.JSONDecodeError:
        return (rc == 0), ([] if rc == 0 else [out.strip()[-1000:] or f"pregate exited rc={rc}"])


def _stage_commit_bundle(
    wt: Path,
    *,
    app: str,
    kind: str,
    bundle_path: Path,
) -> tuple[str, list[str]]:
    existing_paths = [p for p in EXPLICIT_STAGE_PATHS if (wt / p).exists()]
    if not existing_paths:
        raise RuntimeError("no stageable factory paths exist in worktree")

    add = _run_sync(["git", "add", "--", *existing_paths], cwd=wt, timeout=60)
    if add.returncode != 0:
        raise RuntimeError(f"git add failed: {add.stderr.strip()[-400:]}")

    diff_names = _run_sync(["git", "diff", "--cached", "--name-only"], cwd=wt, timeout=60)
    changed_files = [ln.strip() for ln in diff_names.stdout.splitlines() if ln.strip()]
    if not changed_files:
        raise RuntimeError("agent produced no staged changes")

    commit_env = os.environ.copy()
    commit_env.update(
        {
            "GIT_AUTHOR_NAME": BOT_NAME,
            "GIT_AUTHOR_EMAIL": BOT_EMAIL,
            "GIT_COMMITTER_NAME": BOT_NAME,
            "GIT_COMMITTER_EMAIL": BOT_EMAIL,
        }
    )
    msg = f"fix(factory): {kind} {app} (automated)"
    commit = _run_sync(["git", "commit", "--signoff", "-q", "-m", msg], cwd=wt, env=commit_env, timeout=60)
    if commit.returncode != 0:
        raise RuntimeError(f"git commit failed: {(commit.stderr or commit.stdout).strip()[-400:]}")

    sha_proc = _run_sync(["git", "rev-parse", "HEAD"], cwd=wt, timeout=30)
    candidate_sha = sha_proc.stdout.strip().splitlines()[-1] if sha_proc.stdout.strip() else ""
    if not re.fullmatch(r"[0-9a-f]{40}", candidate_sha):
        raise RuntimeError(f"invalid candidate_sha: {candidate_sha!r}")

    BUNDLES_DIR.mkdir(parents=True, exist_ok=True)
    bundle = _run_sync(["git", "bundle", "create", str(bundle_path), "HEAD"], cwd=wt, timeout=300)
    if bundle.returncode != 0 or not bundle_path.is_file():
        raise RuntimeError(f"git bundle create failed: {(bundle.stderr or bundle.stdout).strip()[-400:]}")
    return candidate_sha, changed_files


def build_workflow(hatchet: Hatchet) -> Any:
    if hatchet is None or DesiredWorkerLabel is None:
        raise RuntimeError("hatchet_sdk is not installed; cannot build agent workflow")

    wf_kwargs: dict[str, Any] = {
        "name": "prepare-candidate",
        "description": "Run OMK/OpenCode on factory-agent, validate with pregate, commit & bundle",
        "input_validator": PrepareCandidateInput,
        "task_defaults": TaskDefaults(
            execution_timeout=timedelta(hours=1),
            schedule_timeout=timedelta(hours=1),
        ),
    }
    if ConcurrencyStrategy is not None:
        wf_kwargs["concurrency"] = ConcurrencyStrategy(
            expression="input.app",
            max_runs=1,
            strategy="GROUP_ROUND_ROBIN",
        )

    prepare_wf = hatchet.workflow(**wf_kwargs)

    @prepare_wf.task(
        name="prepare_candidate",
        retries=0,
        execution_timeout=timedelta(hours=1),
        desired_worker_labels=[DesiredWorkerLabel(key="role", value="agent", required=True)],
    )
    async def prepare_candidate_task(input: PrepareCandidateInput, ctx: Context) -> dict[str, Any]:
        fail_cls = "FAIL_DETAP" if input.kind == "detap_rebuild" else "FAIL_OTHER"
        uniq = datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S") + "-" + os.urandom(3).hex()
        stamp = f"{input.kind}-{input.app}-{input.base_sha[:12]}-a{input.attempt_no}-{uniq}"
        if input.kind == "build_from_issue" and input.issue_number:
            branch = f"factory/issue-{input.issue_number}-{input.app}"
        else:
            branch = f"factory/{input.kind.split('_')[0]}-{stamp}"

        wt = WORKTREE_ROOT / stamp
        bundle_path = BUNDLES_DIR / f"{stamp}.bundle"
        log_chunks: list[str] = []

        def _tail() -> str:
            return "\n".join(log_chunks)[-4000:]

        try:
            await _ensure_base_worktree(input.base_sha, wt)

            omk_env = os.environ.copy()
            omk_env.update(_load_env_file(OMNIROUTE_ENV_FILE))
            omk_env.setdefault("HOME", "/home/factory")

            session_dir = wt / ".omk-session"
            session_dir.mkdir(parents=True, exist_ok=True)
            base_cmd = shlex.split(AGENT_CMD)

            LOG.info("prepare_candidate start app=%s kind=%s base=%s wt=%s", input.app, input.kind, input.base_sha[:12], wt)
            rc, out = await _run_async(
                [*base_cmd, "--session-dir", str(session_dir), input.goal],
                cwd=wt,
                env=omk_env,
                timeout=AGENT_TIMEOUT,
            )
            log_chunks.append(f"[omk] rc={rc}\n{out[-4000:]}")
            if rc != 0:
                return PrepareCandidateResult(
                    app=input.app,
                    kind=input.kind,
                    base_sha=input.base_sha,
                    branch=branch,
                    classification=fail_cls,
                    agent_log_tail=_tail(),
                    error=f"agent dispatch failed rc={rc}: {out.strip()[-500:]}",
                ).model_dump()

            if input.kind == "detap_rebuild":
                _sync_detap_manifest_flag(wt, input.app)

            ok, pregate_errors = await _run_pregate(
                wt, app=input.app, require_no_tap=input.require_no_tap
            )
            log_chunks.append(f"[pregate-1] ok={ok} errors={pregate_errors}")

            if not ok:
                repair_prompt = (
                    f"Local pre-gate validation failed for `{input.app}` in this worktree.\n"
                    "Fix ONLY these exact validation errors (keep `misc/build.func` and `misc/install.func` "
                    "compatibility, do not run the CT installer, and do not introduce homebrew-tap):\n\n"
                    + "\n".join(f"- {err}" for err in pregate_errors)
                )
                rc2, out2 = await _run_async(
                    [*base_cmd, "--session-dir", str(session_dir), repair_prompt],
                    cwd=wt,
                    env=omk_env,
                    timeout=AGENT_TIMEOUT,
                )
                log_chunks.append(f"[omk-repair] rc={rc2}\n{out2[-4000:]}")
                if input.kind == "detap_rebuild":
                    _sync_detap_manifest_flag(wt, input.app)
                ok, pregate_errors = await _run_pregate(
                    wt, app=input.app, require_no_tap=input.require_no_tap
                )
                log_chunks.append(f"[pregate-2] ok={ok} errors={pregate_errors}")

            if not ok:
                return PrepareCandidateResult(
                    app=input.app,
                    kind=input.kind,
                    base_sha=input.base_sha,
                    branch=branch,
                    pregate_ok=False,
                    pregate_errors=pregate_errors,
                    classification=fail_cls,
                    agent_log_tail=_tail(),
                    error=f"pregate failed: {'; '.join(pregate_errors[:5])[:500]}",
                ).model_dump()

            candidate_sha, changed_files = await asyncio.to_thread(
                _stage_commit_bundle,
                wt,
                app=input.app,
                kind=input.kind,
                bundle_path=bundle_path,
            )
            LOG.info(
                "prepare_candidate bundled app=%s candidate=%s files=%s bundle=%s",
                input.app,
                candidate_sha[:12],
                changed_files,
                bundle_path,
            )
            return PrepareCandidateResult(
                app=input.app,
                kind=input.kind,
                base_sha=input.base_sha,
                candidate_sha=candidate_sha,
                branch=branch,
                bundle_path=str(bundle_path),
                changed_files=changed_files,
                pregate_ok=True,
                pregate_errors=[],
                classification="CANDIDATE",
                agent_log_tail=_tail(),
                error=None,
            ).model_dump()
        except Exception as exc:  # noqa: BLE001
            LOG.exception("prepare_candidate failed app=%s", input.app)
            return PrepareCandidateResult(
                app=input.app,
                kind=input.kind,
                base_sha=input.base_sha,
                branch=branch,
                pregate_ok=False,
                classification=fail_cls,
                agent_log_tail=_tail(),
                error=f"{type(exc).__name__}: {exc}",
            ).model_dump()
        finally:
            try:
                await _cleanup_worktree(wt)
            except Exception:  # noqa: BLE001
                LOG.exception("worktree cleanup failed for %s", wt)
            try:
                await asyncio.to_thread(_prune_stale_bundles, BUNDLES_DIR)
                await asyncio.to_thread(
                    prune_agent, WORKTREE_ROOT, apply=True, min_age_seconds=BUNDLE_RETENTION_SECONDS
                )
            except Exception:  # noqa: BLE001
                LOG.exception("stale bundle/worktree prune failed")

    return prepare_wf


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    if Hatchet is None or WorkerLabel is None:
        LOG.error("hatchet_sdk is not installed; cannot start factory-agent worker")
        return 2
    WORKTREE_ROOT.mkdir(parents=True, exist_ok=True)
    BUNDLES_DIR.mkdir(parents=True, exist_ok=True)
    hatchet = Hatchet()
    workflow = build_workflow(hatchet)
    worker = hatchet.worker(
        "factory-agent",
        slots=AGENT_SLOTS,
        labels=[WorkerLabel(key="role", value="agent")],
        workflows=[workflow],
    )
    LOG.info(
        "agent worker starting slots=%s repo_cache=%s bundles=%s",
        AGENT_SLOTS,
        REPO_CACHE,
        BUNDLES_DIR,
    )
    worker.start()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
