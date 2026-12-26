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
* ``build_from_issue`` / ``issue_intake_poll`` (Phase 5): autonomously pick up
  mirrored ``upstream-rejected`` and ``upstream-unanswered`` GitHub issues,
  gate candidates on exact-SHA Proxmox shards, open PRs with ``--auto --squash``,
  or mark ``factory:blocked`` on exhaustion.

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
import tempfile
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
        BuildFromIssueInput,
        BuildFromIssueResult,
        DetapRebuildInput,
        DetapRebuildResult,
        IssueIntakePollInput,
        IssueIntakePollResult,
        MatrixInput,
        MatrixResult,
        PrepareCandidateInput,
        RunCtInput,
    )
except ImportError:  # --dry-run on hosts without pydantic; models only needed live
    AgentFixInput = None  # type: ignore[assignment,misc]
    AgentFixResult = None  # type: ignore[assignment,misc]
    BuildFromIssueInput = None  # type: ignore[assignment,misc]
    BuildFromIssueResult = None  # type: ignore[assignment,misc]
    DetapRebuildInput = None  # type: ignore[assignment,misc]
    DetapRebuildResult = None  # type: ignore[assignment,misc]
    IssueIntakePollInput = None  # type: ignore[assignment,misc]
    IssueIntakePollResult = None  # type: ignore[assignment,misc]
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
from issue_intake import (

    DEFAULT_BATCH_SIZE,
    DEFAULT_MAX_OPEN_PRS,
    FACTORY_LABEL_BLOCKED,
    FACTORY_LABEL_IN_PROGRESS,
    FACTORY_LABEL_PR_OPEN,
    build_new_app_goal,
    close_issue,
    fetch_issue,
    fetch_open_factory_prs,
    fetch_open_intake_issues,
    fetch_source_repo_context,
    find_duplicate_app,
    github_file_exists_ct,
    is_issue_eligible,
    load_reference_skeleton,
    open_pr_head_branches,
    parse_heretek_intake,
    plan_intake_batch,
    post_issue_comment,
    update_issue_labels,
    validate_slug,
)

_HARNESS_DIR = Path(__file__).resolve().parent / "harness"
if str(_HARNESS_DIR) not in sys.path:
    sys.path.insert(0, str(_HARNESS_DIR))
from classify_failure import extract_failure_excerpt  # noqa: E402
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


def _resolve_main_head_sha() -> str:
    """Resolve the current HEAD commit SHA of ``main`` via git ls-remote or local HEAD."""
    rc, out = _run_cmd(["git", "ls-remote", REPO_URL, "refs/heads/main"], timeout=30)
    if rc == 0 and out.strip():
        sha = out.strip().split()[0]
        if re.fullmatch(r"[0-9a-f]{40}", sha):
            return sha
    rc, out = _run_cmd(["git", "rev-parse", "HEAD"], timeout=30)
    if rc == 0 and out.strip():
        sha = out.strip().splitlines()[-1]
        if re.fullmatch(r"[0-9a-f]{40}", sha):
            return sha
    return ""


def _resolve_commit_sha(value: str) -> str:
    """Resolve a short SHA/ref to a full 40-hex commit SHA (GitHub API, then ls-remote)."""
    candidate = (value or "").strip()
    if re.fullmatch(r"[0-9a-f]{40}", candidate):
        return candidate
    if not candidate:
        return ""
    token = _load_fresh_github_token()
    if token and shutil.which("gh"):
        env = os.environ.copy()
        env["GH_TOKEN"] = token
        rc, out = _run_cmd(
            ["gh", "api", f"repos/{GITHUB_REPO}/commits/{candidate}", "--jq", ".sha"],
            env=env,
            timeout=30,
        )
        if rc == 0 and out.strip():
            sha = out.strip().splitlines()[-1].strip()
            if re.fullmatch(r"[0-9a-f]{40}", sha):
                return sha
    rc, out = _run_cmd(["git", "ls-remote", REPO_URL, candidate], timeout=30)
    if rc == 0 and out.strip():
        sha = out.strip().split()[0]
        if re.fullmatch(r"[0-9a-f]{40}", sha):
            return sha
    return ""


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
    remote_refspec = shlex.quote(f"HEAD:refs/candidates/{stamp}")
    # Always remove the shard-side bundle after the fetch: repeated 70MB
    # replicas exhausted the shard /tmp tmpfs and silently broke transport.
    return _run_cmd(
        [
            "ssh", "-o", "BatchMode=yes", host,
            f"f={shlex.quote(remote_bundle)}; "
            "git -C /srv/factory/repo fetch -q \"$f\" "
            f"{remote_refspec}; rc=$?; rm -f \"$f\"; exit $rc",
        ],
        timeout=600,
    )


DETAP_FAILURE_STATUS_RE = re.compile(r"^FAIL_[A-Z0-9_]+$")


def _select_detapped_fallback_attempt(report: dict[str, Any]) -> dict[str, Any] | None:
    """Return the last gated, tap-free failed attempt suitable for a detap PR.

    A detapped candidate whose exact-SHA gate failed is still useful: merging
    it removes the homebrew-tap dependency and records the honest FAIL_*
    status so the normal failure backlog (agent_fix) can take over.
    """
    for attempt in reversed(report.get("attempts") or []):
        if not isinstance(attempt, dict):
            continue
        cls = str(attempt.get("classification") or "")
        if not DETAP_FAILURE_STATUS_RE.fullmatch(cls) or cls == "FAIL_DETAP":
            continue
        if attempt.get("tap_references"):
            continue
        if not attempt.get("candidate_sha") or not attempt.get("clone_dir"):
            continue
        if not attempt.get("gate"):
            continue
        return attempt
    return None


def _finalize_passing_candidate(
    *,
    app: str,
    kind: str,
    prepared: dict[str, Any],
    lane: str,
    manifest: dict[str, Any],
    issue_number: int | None = None,
    source_issue: int | None = None,
    final_status: str = "PASS",
    gate_reason: str | None = None,
) -> dict[str, Any]:
    """Finalize a gated candidate: update manifest, re-bundle, push, open PR + auto-merge.

    ``final_status`` defaults to ``PASS``; the detap fallback passes the
    exact-SHA failure classification so a tap-free candidate can still land
    with an honest ``FAIL_*`` status.
    """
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

        entry["status"] = final_status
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
        if final_status == "PASS":
            manifest_msg = f"chore(manifest): record {app} PASS after exact-SHA gate"
        else:
            manifest_msg = f"chore(manifest): record {app} {final_status} after detap rebuild"
        commit_rc, commit_out = _run_cmd(
            [
                "git",
                "commit",
                "--signoff",
                "-q",
                "-m",
                manifest_msg,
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
    if kind == "build_from_issue" and effective_issue is not None:
        pr_title = f"feat(ct): add {app} (#{effective_issue})"
    elif final_status == "PASS":
        pr_title = f"fix(factory): {kind} {app}"
    else:
        pr_title = f"fix(factory): detap {app} (gate {final_status}, backlog for agent_fix)"
    if final_status == "PASS":
        gate_summary = (
            "Automated factory candidate gated on exact-SHA PASS in Proxmox.\n\n"
            f"- Gated candidate SHA: `{gated_sha or result.get('candidate_sha')}`\n"
            f"- Final head SHA: `{result.get('candidate_sha')}`\n"
            f"- Lane: `{lane}`\n"
            "- Gate: fresh LXC install + service/port probe + update_script on nested PVE shard\n"
            "- Pre-gate: `bash -n` + `shellcheck` + `test_manifest.py` + zero homebrew-tap references\n"
        )
    else:
        reason_line = f"- Gate failure: `{gate_reason or final_status}`\n" if (gate_reason or final_status) else ""
        gate_summary = (
            "Automated factory detap baseline: homebrew-tap references removed and pre-gate passed, "
            f"but the exact-SHA Proxmox gate failed with `{final_status}`.\n\n"
            f"- Gated candidate SHA: `{gated_sha or result.get('candidate_sha')}`\n"
            f"- Final head SHA: `{result.get('candidate_sha')}`\n"
            f"- Lane: `{lane}`\n"
            f"{reason_line}"
            "- Manifest records the honest FAIL_* status; the app enters the agent_fix backlog.\n"
            "- Pre-gate: `bash -n` + `shellcheck` + `test_manifest.py` + zero homebrew-tap references\n"
        )
    pr_body = f"{closes_line}{gate_summary}"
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

    return result


def _dashboard_changed_paths(porcelain: str) -> list[str]:
    """Return changed paths from ``git status --porcelain`` output."""
    paths: list[str] = []
    for line in porcelain.splitlines():
        if len(line) < 4:
            continue
        path = line[3:].strip().split(" -> ")[-1]
        if path:
            paths.append(path)
    return paths


def _refresh_dashboard_documents(open_pr_branches: set[str] | None = None) -> str | None:
    """Open an auto-merge PR when docs/STATUS.md or status.json drift from manifest."""
    if any(branch.startswith("factory/dashboard-refresh") for branch in (open_pr_branches or set())):
        return None
    token = _load_fresh_github_token()
    if not token or not shutil.which("git") or not shutil.which("gh"):
        return None
    stamp = datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S")
    branch = f"factory/dashboard-refresh-{stamp}"
    with tempfile.TemporaryDirectory(prefix="factory-dashboard-") as td:
        clone_dir = Path(td) / "repo"
        rc, out = _run_cmd(
            ["git", "clone", "--depth", "1", "--branch", "main", "-q", REPO_URL, str(clone_dir)],
            timeout=300,
        )
        if rc != 0:
            LOG.warning("dashboard refresh clone failed: %s", out.strip()[-300:])
            return None
        rc, out = _run_cmd(
            [sys.executable, "heretek/dashboard/generate_status.py", "--from-manifest"],
            cwd=str(clone_dir),
            timeout=120,
        )
        if rc != 0:
            LOG.warning("dashboard refresh generator failed: %s", out.strip()[-300:])
            return None
        rc, out = _run_cmd(["git", "status", "--porcelain"], cwd=str(clone_dir), timeout=60)
        if rc != 0:
            return None
        changed = _dashboard_changed_paths(out)
        if not changed:
            return None
        allowed = {"docs/STATUS.md", "frontend/public/json/status.json"}
        if not set(changed).issubset(allowed):
            LOG.warning("dashboard refresh produced unexpected changes: %s", changed)
            return None
        _run_cmd(["git", "checkout", "-q", "-b", branch], cwd=str(clone_dir), timeout=60)
        _run_cmd(["git", "add", "docs/STATUS.md", "frontend/public/json/status.json"], cwd=str(clone_dir), timeout=60)
        rc, out = _run_cmd(
            ["git", "commit", "--signoff", "-q", "-m", "chore(status): refresh dashboard from manifest"],
            cwd=str(clone_dir),
            env=_bot_git_env(),
            timeout=60,
        )
        if rc != 0:
            LOG.warning("dashboard refresh commit failed: %s", out.strip()[-300:])
            return None
        b64_auth = base64.b64encode(f"x-access-token:{token}".encode("utf-8")).decode("ascii")
        push_env = os.environ.copy()
        push_env["GIT_CONFIG_COUNT"] = "1"
        push_env["GIT_CONFIG_KEY_0"] = "http.https://github.com/.extraHeader"
        push_env["GIT_CONFIG_VALUE_0"] = f"AUTHORIZATION: basic {b64_auth}"
        rc, out = _run_cmd(
            ["git", "push", "-q", REPO_URL, f"HEAD:refs/heads/{branch}"],
            cwd=str(clone_dir),
            env=push_env,
            timeout=300,
        )
        if rc != 0:
            LOG.warning("dashboard refresh push failed: %s", out.strip()[-300:])
            return None
        gh_env = os.environ.copy()
        gh_env["GH_TOKEN"] = token
        body = (
            "Automated status dashboard refresh from `heretek/manifest.json` via "
            "`generate_status.py --from-manifest`.\n"
        )
        rc, out = _run_cmd(
            [
                "gh", "pr", "create", "--repo", GITHUB_REPO, "--head", branch, "--base", "main",
                "--title", "chore(status): refresh dashboard from manifest", "--body", body,
            ],
            cwd=str(clone_dir),
            env=gh_env,
            timeout=300,
        )
        if rc != 0:
            LOG.warning("dashboard refresh PR create failed: %s", out.strip()[-300:])
            return None
        pr_url = out.strip().splitlines()[-1] if out.strip() else branch
        _run_cmd(
            ["gh", "pr", "merge", "--repo", GITHUB_REPO, "--auto", "--squash", pr_url],
            cwd=str(clone_dir),
            env=gh_env,
            timeout=120,
        )
        return pr_url


def _fetch_log_excerpt(app: str, base_sha: str, lane: str) -> str:
    host = SHARD_HOSTS.get(lane, SHARD_HOSTS["fast"])
    pattern = f"/srv/factory/results/{base_sha[:12]}/{app}-slot*.log"
    cmd = f'f=$(ls -t {pattern} 2>/dev/null | head -n1); [ -n "$f" ] && head -c 1000000 "$f"'
    rc, out = _run_cmd(
        ["ssh", "-o", "BatchMode=yes", host, cmd],
        timeout=120,
    )
    if rc != 0 or not out:
        return ""
    return extract_failure_excerpt(out)


def _fix_log_lookup_targets(
    entry: dict[str, Any], base_sha: str, lane: str
) -> list[tuple[str, str]]:
    """Ordered (sha, lane) candidates for the previous failure log excerpt.

    The manifest entry records the exact commit that was last gated for the
    app; the new candidate base is usually a later main SHA, so look up the
    manifest SHA first and fall back to the requested base/lane.
    """
    targets: list[tuple[str, str]] = []
    seen: set[tuple[str, str]] = set()
    for raw_sha, raw_lane in (
        (entry.get("commit_sha"), entry.get("lane") or lane),
        (base_sha, lane),
    ):
        sha = str(raw_sha or "").strip()
        ln = "slow" if str(raw_lane or "").strip() == "slow" else "fast"
        if re.fullmatch(r"[0-9a-f]{40}", sha) and (sha, ln) not in seen:
            seen.add((sha, ln))
            targets.append((sha, ln))
    return targets


def _fetch_latest_log_excerpt(app: str, lane: str) -> str:
    """Fallback: newest saved result log for ``app`` on the lane shard."""
    host = SHARD_HOSTS.get(lane, SHARD_HOSTS["fast"])
    cmd = (
        f"f=$(ls -t /srv/factory/results/*/{app}-slot*.log 2>/dev/null | head -n1); "
        '[ -n "$f" ] && head -c 1000000 "$f"'
    )
    rc, out = _run_cmd(["ssh", "-o", "BatchMode=yes", host, cmd], timeout=120)
    if rc != 0 or not out:
        return ""
    return extract_failure_excerpt(out)


def _previous_build_failure_context(slug: str) -> str:
    """Return the last failed build_from_issue gate evidence for ``slug``."""
    try:
        reports = sorted(
            RUNS_DIR.glob(f"{slug}-build_from_issue-*.json"),
            key=lambda p: p.stat().st_mtime,
        )
    except OSError:
        return ""
    if not reports:
        return ""
    try:
        data = json.loads(reports[-1].read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return ""
    attempts = data.get("attempts") or []
    last = attempts[-1] if isinstance(attempts, list) and attempts else {}
    if not isinstance(last, dict):
        return ""
    gate = last.get("gate") if isinstance(last.get("gate"), dict) else {}
    classification = str(
        gate.get("classification") or last.get("classification") or data.get("classification") or "FAIL_OTHER"
    )
    candidate = str(gate.get("commit_sha") or last.get("candidate_sha") or "")
    raw_lane = str(gate.get("lane") or last.get("lane") or "").lower()
    lane = "slow" if "slow" in raw_lane else "fast"
    excerpt = ""
    if re.fullmatch(r"[0-9a-f]{40}", candidate):
        excerpt = _fetch_log_excerpt(slug, candidate, lane)
    if not excerpt:
        excerpt = _fetch_latest_log_excerpt(slug, lane)
    if not excerpt:
        excerpt = str(last.get("error") or data.get("error") or "")
    if not excerpt and not classification:
        return ""
    return (
        f"Previous build attempt failed with classification `{classification or 'FAIL_OTHER'}`. "
        "Diagnose and fix the root cause shown below; do not repeat the same approach.\n\n"
        f"Previous failure log excerpt:\n{excerpt[-4000:] or '(no log excerpt available)'}"
    )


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


def _run_matches_app(run: Any, app: str, *, exclude_run_id: str | None = None) -> bool:
    """Return True if ``run`` is an active detap_rebuild/agent_fix run for ``app``
    and is not the excluded current workflow run."""
    active_states = {"PENDING", "QUEUED", "RUNNING", "ASSIGNED"}
    name = str(getattr(run, "workflow_name", "") or "")
    if name not in {"detap_rebuild", "agent_fix"}:
        return False

    raw_status = getattr(run, "status", "")
    status_val = getattr(raw_status, "value", raw_status)
    if str(status_val or "").upper() not in active_states:
        return False

    if exclude_run_id:
        ex = str(exclude_run_id)
        for attr in ("workflow_run_id", "id", "parent_workflow_run_id", "parent_task_run_id"):
            val = getattr(run, attr, None)
            if val is not None and str(val) == ex:
                return False

    raw_input = getattr(run, "input", None)
    if isinstance(raw_input, str):
        stripped = raw_input.strip()
        if stripped.startswith("{"):
            try:
                raw_input = json.loads(stripped)
            except json.JSONDecodeError:
                raw_input = stripped
    if isinstance(raw_input, dict):
        inner = raw_input.get("input")
        if not isinstance(inner, dict):
            inner = raw_input
        if inner.get("app") == app:
            return True
        apps_list = inner.get("apps")
        if isinstance(apps_list, list) and app in apps_list:
            return True
        return False
    if isinstance(raw_input, str):
        return bool(
            re.search(rf"(?<![A-Za-z0-9_.-]){re.escape(app)}(?![A-Za-z0-9_.-])", raw_input)
        )
    return False


def _finalize_agent_fix_batch(
    *,
    results: list[dict[str, Any]],
    commit_sha: str,
    lane: str,
    manifest: dict[str, Any],
) -> dict[str, Any]:
    """Push one integration PR for all gated PASS agent_fix candidates in a batch."""
    passed: list[tuple[dict[str, Any], dict[str, Any]]] = []
    for rep in results:
        if not isinstance(rep, dict) or rep.get("status") != "PASS":
            continue
        attempts = rep.get("attempts") or []
        last = attempts[-1] if isinstance(attempts, list) and attempts else {}
        if not isinstance(last, dict):
            continue
        if str(last.get("classification") or "") != "PASS":
            continue
        if not last.get("candidate_sha") or not last.get("clone_dir"):
            continue
        passed.append((rep, last))
    if not passed:
        return {"pr": None, "pr_blocker": None, "candidate_sha": None, "apps": []}

    stamp = "agent-fix-batch-" + datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S") + "-" + os.urandom(3).hex()
    work_root = RUNS_DIR / stamp
    integration = work_root / "clone"
    work_root.mkdir(parents=True, exist_ok=True)
    first_clone = Path(str(passed[0][1]["clone_dir"]))
    rc, out = _run_cmd(["git", "clone", "-q", str(first_clone), str(integration)], timeout=600)
    if rc != 0:
        return {"pr": None, "pr_blocker": f"batch clone failed: {out.strip()[-400:]}", "candidate_sha": None, "apps": []}
    rc, out = _run_cmd(["git", "checkout", "-q", commit_sha], cwd=str(integration), timeout=120)
    if rc != 0:
        return {"pr": None, "pr_blocker": f"batch checkout {commit_sha[:12]} failed: {out.strip()[-400:]}", "candidate_sha": None, "apps": []}

    manifest_path = integration / "heretek" / "manifest.json"
    try:
        current = json.loads(manifest_path.read_text(encoding="utf-8")) if manifest_path.is_file() else json.loads(json.dumps(manifest))
    except (OSError, json.JSONDecodeError) as exc:
        return {"pr": None, "pr_blocker": f"batch manifest read failed: {exc}", "candidate_sha": None, "apps": []}
    apps_map = current.setdefault("apps", {})
    modified: set[str] = set()
    applied_apps: list[str] = []
    applied_shas: dict[str, str] = {}
    for rep, last in passed:
        app = str(rep.get("app") or "")
        if not app:
            continue
        clone = Path(str(last["clone_dir"]))
        cand = str(last["candidate_sha"])
        rc, diff_out = _run_cmd(["git", "diff", "--name-only", commit_sha, cand], cwd=str(clone), timeout=120)
        if rc != 0:
            return {"pr": None, "pr_blocker": f"batch diff {app} failed: {diff_out.strip()[-300:]}", "candidate_sha": None, "apps": []}
        for rel in diff_out.splitlines():
            rel = rel.strip()
            if not rel or rel == "heretek/manifest.json":
                continue
            src = clone / rel
            dest = integration / rel
            if not src.is_file():
                continue
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dest)
            modified.add(rel)
        entry = apps_map.get(app)
        if not isinstance(entry, dict):
            entry = {
                "classification": "heretek-exclusive",
                "scope": "heretek-exclusive",
                "kind": "app",
                "ct_script": f"ct/{app}.sh",
                "install_script": f"install/{app}-install.sh",
                "frontend_json": f"frontend/public/json/{app}.json",
                "source_issue": None,
            }
            apps_map[app] = entry
        entry["status"] = "PASS"
        entry["needs_detap"] = False
        entry["uses_homebrew_tap"] = False
        entry["lane"] = lane
        entry["tested_at"] = datetime.now(timezone.utc).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")
        entry["commit_sha"] = cand
        applied_apps.append(app)
        applied_shas[app] = cand
    if not applied_apps:
        return {"pr": None, "pr_blocker": "batch had no applicable passing apps", "candidate_sha": None, "apps": []}
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_path.write_text(json.dumps(current, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    modified.add("heretek/manifest.json")
    rc, out = _run_cmd(["git", "add", "--", *sorted(modified)], cwd=str(integration), timeout=120)
    if rc != 0:
        return {"pr": None, "pr_blocker": f"batch git add failed: {out.strip()[-300:]}", "candidate_sha": None, "apps": applied_apps}
    message = f"fix(factory): agent_fix batch ({len(applied_apps)} apps)"
    rc, out = _run_cmd(
        ["git", "commit", "--signoff", "-q", "-m", message],
        cwd=str(integration), env=_bot_git_env(), timeout=120,
    )
    if rc != 0:
        return {"pr": None, "pr_blocker": f"batch git commit failed: {out.strip()[-300:]}", "candidate_sha": None, "apps": applied_apps}
    _rc, sha_out = _run_cmd(["git", "rev-parse", "HEAD"], cwd=str(integration), timeout=60)
    final_sha = sha_out.strip().splitlines()[-1] if sha_out.strip() else ""
    token = _load_fresh_github_token()
    if not shutil.which("gh") or not token:
        return {
            "pr": None,
            "pr_blocker": "gh/push credentials unavailable on factory-core; batch commit " + (final_sha or "unknown"),
            "candidate_sha": final_sha or None,
            "apps": applied_apps,
        }
    branch = f"factory/{stamp}"
    b64_auth = base64.b64encode(f"x-access-token:{token}".encode("utf-8")).decode("ascii")
    push_env = os.environ.copy()
    push_env["GIT_CONFIG_COUNT"] = "1"
    push_env["GIT_CONFIG_KEY_0"] = "http.https://github.com/.extraHeader"
    push_env["GIT_CONFIG_VALUE_0"] = f"AUTHORIZATION: basic {b64_auth}"
    rc, out = _run_cmd(
        ["git", "push", "-q", REPO_URL, f"HEAD:refs/heads/{branch}"],
        cwd=str(integration), env=push_env, timeout=600,
    )
    if rc != 0:
        return {"pr": None, "pr_blocker": f"batch git push failed rc={rc}: {out.strip()[-400:]}", "candidate_sha": final_sha or None, "apps": applied_apps}
    gh_env = os.environ.copy()
    gh_env["GH_TOKEN"] = token
    body_lines = [f"- `{a}` @ `{applied_shas[a]}`" for a in applied_apps]
    pr_body = (
        "Automated `agent_fix` batch: each candidate passed pre-gate and exact-SHA Proxmox gate, "
        "combined into one integration PR with manifest updates.\n\n"
        + "\n".join(body_lines)
        + "\n"
    )
    rc, out = _run_cmd(
        [
            "gh", "pr", "create", "--repo", GITHUB_REPO, "--head", branch, "--base", "main",
            "--title", message, "--body", pr_body,
        ],
        cwd=str(integration), env=gh_env, timeout=300,
    )
    if rc != 0:
        return {"pr": None, "pr_blocker": f"batch gh pr create failed rc={rc}: {out.strip()[-400:]}", "candidate_sha": final_sha or None, "apps": applied_apps}
    pr_url = out.strip().splitlines()[-1] if out.strip() else branch
    _run_cmd(
        ["gh", "pr", "merge", "--repo", GITHUB_REPO, "--auto", "--squash", pr_url],
        cwd=str(integration), env=gh_env, timeout=120,
    )
    return {"pr": pr_url, "pr_blocker": None, "candidate_sha": final_sha or None, "apps": applied_apps}


def build_workflows(hatchet: Hatchet) -> tuple[Any, Any, Any, Any, Any, Any]:
    """Build the matrix_run, run-ct-app, detap_rebuild, agent_fix, build_from_issue, and issue_intake_poll workflows."""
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
        if not re.fullmatch(r"[0-9a-f]{40}", input.commit_sha or ""):
            full_sha = await asyncio.to_thread(_resolve_commit_sha, input.commit_sha or "")
            if not full_sha:
                raise RuntimeError(f"cannot resolve commit SHA: {input.commit_sha!r}")
            setattr(input, "commit_sha", full_sha)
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
        finalize: bool = True,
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

        default_branch = (
            f"factory/issue-{issue_number}-{app}"
            if kind == "build_from_issue" and issue_number is not None
            else f"factory/{kind.split('_')[0]}-{stamp}"
        )
        branch = str(prep_out.get("branch") or default_branch)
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
        attempt["branch"] = str(prepared.get("branch") or "")
        attempt["stamp"] = str(prepared.get("stamp") or "")
        attempt["clone_dir"] = str(prepared.get("clone_dir") or "")
        attempt["bundle"] = str(prepared.get("bundle") or "")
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
        if not finalize:
            slot_pool.put_nowait(slot)
            attempt["classification"] = "PASS"
            attempt["error"] = None
            attempt["deferred_finalize"] = True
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

    async def _active_run_for(app: str, *, exclude_run_id: str | None = None) -> bool:
        """Single-flight guard: True if another detap/agent-fix run for ``app`` is
        already queued or running in Hatchet.  Prevents duplicate triggers
        (e.g. CLI invoked twice, or queued runs resuming after a restart)
        from colliding on factory-agent worktrees."""
        try:
            runs = await asyncio.to_thread(hatchet.runs.list)
        except Exception as exc:  # noqa: BLE001
            LOG.warning("single-flight check failed (%s); allowing run", exc)
            return False
        return any(
            _run_matches_app(run, app, exclude_run_id=exclude_run_id)
            for run in (runs or [])
        )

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
                if entry and entry.get("needs_detap") and await _active_run_for(
                    app, exclude_run_id=getattr(ctx, "workflow_run_id", None)
                ):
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
                if report.get("status") != "PASS" and os.environ.get("FACTORY_DETAP_FALLBACK", "1") != "0":
                    fb = _select_detapped_fallback_attempt(report)
                    if fb is not None:
                        prepared_fb = {
                            "candidate_sha": fb.get("candidate_sha"),
                            "branch": fb.get("branch"),
                            "stamp": fb.get("stamp"),
                            "bundle": fb.get("bundle"),
                            "bundle_path": fb.get("bundle"),
                            "clone_dir": fb.get("clone_dir"),
                        }
                        try:
                            fin = await asyncio.to_thread(
                                _finalize_passing_candidate,
                                app=app,
                                kind="detap_rebuild",
                                prepared=prepared_fb,
                                lane=input.lane,
                                manifest=manifest,
                                final_status=str(fb.get("classification")),
                                gate_reason=str(fb.get("error") or fb.get("classification")),
                            )
                            report["detapped_failure_status"] = fb.get("classification")
                            report["detapped_gate_candidate_sha"] = fb.get("candidate_sha")
                            report["pr"] = fin.get("pr")
                            report["pr_blocker"] = fin.get("pr_blocker")
                            if fin.get("candidate_sha"):
                                report["candidate_sha"] = fin.get("candidate_sha")
                        except Exception as exc:  # noqa: BLE001 - fallback bookkeeping must not hide failure report
                            report["pr_blocker"] = (
                                f"detap fallback finalize failed: {type(exc).__name__}: {exc}"
                            )
                report["report_path"] = _write_report(report, "detap_rebuild")
                LOG.info(
                    "detap_rebuild app=%s status=%s candidate=%s pr=%s detapped_failure=%s",
                    app,
                    report["status"],
                    report.get("candidate_sha"),
                    report.get("pr"),
                    report.get("detapped_failure_status"),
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
        entries = manifest.get("apps", {})

        def _new_fix_slot_pool(lane: str) -> asyncio.Queue[int]:
            pool: asyncio.Queue[int] = asyncio.Queue()
            for slot_no in (range(1, 7) if lane == "fast" else (7, 8)):
                pool.put_nowait(slot_no)
            return pool

        async def _fix_one(
            app: str, *, classification_override: str, defer_finalize: bool = False
        ) -> dict[str, Any]:
            entry = entries.get(app, {})
            classification = classification_override or str(entry.get("status") or "FAIL_OTHER")
            report = initial_report(app, "agent_fix", input.commit_sha)
            report["classification"] = classification
            if entry.get("scope") != "heretek-exclusive":
                report["status"] = "FAIL_OTHER"
                report["error"] = "app is not heretek-exclusive in manifest; agent_fix refuses it"
                report["report_path"] = _write_report(report, "agent_fix")
                return report
            if await _active_run_for(app, exclude_run_id=getattr(ctx, "workflow_run_id", None)):
                report["status"] = "FAIL_OTHER"
                report["error"] = (
                    "another detap_rebuild/agent_fix run is already active for this app (single-flight)"
                )
                report["report_path"] = _write_report(report, "agent_fix")
                return report
            excerpt = ""
            for sha, ln in await asyncio.to_thread(
                _fix_log_lookup_targets, entry, input.commit_sha, input.lane
            ):
                excerpt = await asyncio.to_thread(_fetch_log_excerpt, app, sha, ln)
                if excerpt:
                    break
            if not excerpt:
                excerpt = await asyncio.to_thread(_fetch_latest_log_excerpt, app, input.lane)
            base_goal = build_fix_goal(app, classification, excerpt)

            async def attempt_fn(attempt_no: int) -> dict[str, Any]:
                goal = base_goal
                if report["attempts"]:
                    prev = report["attempts"][-1]
                    goal = await asyncio.to_thread(
                        _goal_with_feedback, base_goal,
                        attempt_result=prev, app=app, lane=input.lane,
                    )
                return await _attempt_fix(
                    app=app, kind="agent_fix", base_sha=input.commit_sha,
                    lane=input.lane, goal=goal, attempt_no=attempt_no, manifest=manifest,
                    slot_pool=shared_slot_pool, finalize=not defer_finalize,
                )

            await run_with_retries_async(
                report, attempt_fn, max_retries=input.max_retries, fail_status=classification
            )
            report["report_path"] = _write_report(report, "agent_fix")
            return report

        shared_slot_pool = _new_fix_slot_pool(input.lane)

        requested_apps = _dedupe(list(getattr(input, "apps", None) or []))
        is_batch = bool(requested_apps)
        if is_batch:
            semaphore = asyncio.Semaphore(max(1, int(getattr(input, "batch_size", 3) or 3)))

            async def _one_batch(app: str) -> dict[str, Any]:
                async with semaphore:
                    return await _fix_one(app, classification_override="", defer_finalize=True)

            results = await asyncio.gather(*(_one_batch(app) for app in requested_apps))
            passed = sum(1 for r in results if r.get("status") == "PASS")
            batch_pr = None
            batch_blocker = None
            batch_sha = None
            if passed:
                batch = await asyncio.to_thread(
                    _finalize_agent_fix_batch,
                    results=results,
                    commit_sha=input.commit_sha,
                    lane=input.lane,
                    manifest=manifest,
                )
                batch_pr = batch.get("pr")
                batch_blocker = batch.get("pr_blocker")
                batch_sha = batch.get("candidate_sha")
                for rep in results:
                    if rep.get("status") == "PASS":
                        rep["pr"] = batch_pr
                        rep["pr_blocker"] = batch_blocker
                        rp = rep.get("report_path")
                        if rp:
                            try:
                                Path(str(rp)).write_text(
                                    json.dumps(rep, indent=2, sort_keys=True) + "\n",
                                    encoding="utf-8",
                                )
                            except OSError:
                                LOG.warning("failed to update batch report %s", rp)
            LOG.info(
                "agent_fix batch commit=%s total=%s passed=%s failed=%s pr=%s",
                input.commit_sha, len(results), passed, len(results) - passed, batch_pr,
            )
            return AgentFixResult(
                app="",
                commit_sha=input.commit_sha,
                candidate_sha=batch_sha,
                pr=batch_pr,
                pr_blocker=batch_blocker,
                status="PASS" if passed == len(results) and results else "FAIL",
                classification="BATCH",
                total=len(results),
                passed=passed,
                failed=len(results) - passed,
                results=results,
            )

        single_app = input.app
        if not single_app:
            report = initial_report("", "agent_fix", input.commit_sha)
            report["status"] = "FAIL_OTHER"
            report["error"] = "agent_fix requires app or apps"
            report["report_path"] = _write_report(report, "agent_fix")
            return AgentFixResult(
                app="", commit_sha=input.commit_sha, status="FAIL_OTHER",
                classification="FAIL_OTHER", attempts=[],
                report_path=report["report_path"], error=report["error"],
            )
        report = await _fix_one(single_app, classification_override=input.classification)
        return AgentFixResult(
            app=single_app,
            commit_sha=input.commit_sha,
            candidate_sha=report.get("candidate_sha"),
            status=str(report["status"]),
            classification=str(report["classification"]),
            attempts=report["attempts"],
            pr=report.get("pr"),
            pr_blocker=report.get("pr_blocker"),
            report_path=report.get("report_path"),
            error=report.get("error"),
        )

    # --- Phase 5: build_from_issue + issue_intake_poll ---
    intake_slot_pools: dict[str, asyncio.Queue[int]] = {}

    def _get_intake_slot_pool(lane: str) -> asyncio.Queue[int]:
        key = "slow" if lane == "slow" else "fast"
        if key not in intake_slot_pools:
            q: asyncio.Queue[int] = asyncio.Queue()
            for slot_no in (range(1, 7) if key == "fast" else (7, 8)):
                q.put_nowait(slot_no)
            intake_slot_pools[key] = q
        return intake_slot_pools[key]

    build_issue_kwargs: dict[str, Any] = {
        "name": "build_from_issue",
        "description": "Build, pre-gate, E2E-verify, and open PR for a mirrored GitHub issue",
        "input_validator": BuildFromIssueInput,
        "task_defaults": TaskDefaults(
            execution_timeout=timedelta(hours=12),
            schedule_timeout=timedelta(hours=1),
        ),
    }
    if ConcurrencyStrategy is not None:
        build_issue_kwargs["concurrency"] = ConcurrencyStrategy(
            expression="string(input.issue_number)",
            max_runs=1,
            strategy="GROUP_ROUND_ROBIN",
        )
    build_from_issue = hatchet.workflow(**build_issue_kwargs)

    @build_from_issue.task(
        name="build_from_issue",
        retries=0,
        execution_timeout=timedelta(hours=12),
        rate_limits=pr_rate_limits,
    )
    async def build_from_issue_task(input: BuildFromIssueInput, ctx: Context) -> BuildFromIssueResult:
        try:
            slug = validate_slug(input.slug)
        except ValueError as exc:
            return BuildFromIssueResult(
                issue_number=input.issue_number,
                slug=input.slug,
                base_commit_sha=input.base_sha,
                status="FAIL_OTHER",
                classification="FAIL_OTHER",
                blocked=False,
                error=f"invalid slug: {exc}",
            )

        manifest = load_manifest()
        apps_map = manifest.get("apps", {})
        if slug in apps_map:
            return BuildFromIssueResult(
                issue_number=input.issue_number,
                slug=slug,
                base_commit_sha=input.base_sha,
                status="SKIPPED",
                classification="SKIPPED",
                blocked=False,
                error=f"slug {slug} already exists in manifest",
            )
        if await asyncio.to_thread(github_file_exists_ct, slug):
            return BuildFromIssueResult(
                issue_number=input.issue_number,
                slug=slug,
                base_commit_sha=input.base_sha,
                status="SKIPPED",
                classification="SKIPPED",
                blocked=False,
                error=f"ct/{slug}.sh already exists on GitHub",
            )

        issue = await asyncio.to_thread(fetch_issue, input.issue_number)
        parsed_meta = parse_heretek_intake(issue.get("body") or "") or {}
        duplicate_meta = {
            "slug": slug,
            "app_name": input.app_name or parsed_meta.get("app_name") or slug,
            "source_repo": input.source_repo or parsed_meta.get("source_repo") or "",
        }
        duplicate = await asyncio.to_thread(
            find_duplicate_app,
            duplicate_meta,
            set(apps_map.keys()),
            repo=GITHUB_REPO,
            token=_load_fresh_github_token() or None,
        )
        if duplicate:
            comment = (
                f"Closing as duplicate: `{duplicate}` already ships this application in "
                f"`heretek/manifest.json` (`{slug}` is not added)."
            )
            try:
                await asyncio.to_thread(
                    close_issue,
                    input.issue_number,
                    repo=GITHUB_REPO,
                    token=_load_fresh_github_token() or None,
                    comment=comment,
                )
            except Exception as exc:  # noqa: BLE001
                LOG.warning("failed closing duplicate issue #%s: %s", input.issue_number, exc)
            return BuildFromIssueResult(
                issue_number=input.issue_number,
                slug=slug,
                base_commit_sha=input.base_sha,
                status="SKIPPED",
                classification="SKIPPED",
                blocked=False,
                error=f"duplicate of existing app: {duplicate}",
            )
        open_prs = await asyncio.to_thread(fetch_open_factory_prs)
        open_pr_branches = open_pr_head_branches(open_prs)
        eligible, reason = is_issue_eligible(issue, set(apps_map.keys()), open_pr_branches)
        if not eligible:
            return BuildFromIssueResult(
                issue_number=input.issue_number,
                slug=slug,
                base_commit_sha=input.base_sha,
                status="SKIPPED",
                classification="SKIPPED",
                blocked=False,
                error=f"issue #{input.issue_number} not eligible: {reason}",
            )

        base_sha = input.base_sha.strip() or await asyncio.to_thread(_resolve_main_head_sha)
        if not base_sha:
            return BuildFromIssueResult(
                issue_number=input.issue_number,
                slug=slug,
                base_commit_sha="",
                status="FAIL_OTHER",
                classification="FAIL_OTHER",
                blocked=False,
                error="unable to resolve base commit SHA for main",
            )

        try:
            await asyncio.to_thread(
                update_issue_labels,
                input.issue_number,
                add=[FACTORY_LABEL_IN_PROGRESS],
            )
        except Exception as exc:  # noqa: BLE001
            LOG.warning("failed adding %s to issue #%s: %s", FACTORY_LABEL_IN_PROGRESS, input.issue_number, exc)

        meta = {
            "slug": slug,
            "app_name": input.app_name or parsed_meta.get("app_name") or slug,
            "source_repo": input.source_repo or parsed_meta.get("source_repo") or "",
            "website": input.website or parsed_meta.get("website") or "",
            "disposition": input.disposition or parsed_meta.get("disposition") or "upstream-rejected",
        }
        ref_files = load_reference_skeleton(ref_app="ferron")
        repo_info = await asyncio.to_thread(fetch_source_repo_context, meta["source_repo"])
        base_goal = build_new_app_goal(meta, issue, ref_files, repo_info)
        previous_ctx = await asyncio.to_thread(_previous_build_failure_context, slug)
        if previous_ctx:
            base_goal = f"{base_goal}\n\n{previous_ctx}"

        report = initial_report(slug, "build_from_issue", base_sha)
        report["issue_number"] = input.issue_number

        attempts_allowed = max(1, int(input.max_retries) + 1)
        current_lane = input.lane if input.lane in ("fast", "slow") else "fast"
        prev_lane = current_lane
        last_attempt: dict[str, Any] = {}

        for attempt_no in range(1, attempts_allowed + 1):
            goal = base_goal
            if report["attempts"]:
                prev = report["attempts"][-1]
                goal = await asyncio.to_thread(
                    _goal_with_feedback,
                    base_goal,
                    attempt_result=prev,
                    app=slug,
                    lane=prev_lane,
                )
            try:
                last_attempt = await _attempt_fix(
                    app=slug,
                    kind="build_from_issue",
                    base_sha=base_sha,
                    lane=current_lane,
                    goal=goal,
                    attempt_no=attempt_no,
                    manifest=manifest,
                    slot_pool=_get_intake_slot_pool(current_lane),
                    issue_number=input.issue_number,
                )
            except Exception as exc:  # noqa: BLE001
                last_attempt = {
                    "attempt": attempt_no,
                    "classification": "FAIL_OTHER",
                    "error": f"{type(exc).__name__}: {exc}",
                }
            last_attempt.setdefault("attempt", attempt_no)
            last_attempt.setdefault("lane", current_lane)
            report["attempts"].append(last_attempt)
            prev_lane = current_lane

            if last_attempt.get("classification") == "PASS":
                report["status"] = "PASS"
                report["classification"] = "PASS"
                report["candidate_sha"] = last_attempt.get("candidate_sha")
                report["pr"] = last_attempt.get("pr")
                report["pr_blocker"] = last_attempt.get("pr_blocker")
                report["error"] = None
                break

            if last_attempt.get("classification") == "FAIL_HARDWARE":
                report["status"] = "FAIL_HARDWARE"
                report["classification"] = "FAIL_HARDWARE"
                report["candidate_sha"] = last_attempt.get("candidate_sha")
                report["error"] = last_attempt.get("error")
                break

            if last_attempt.get("classification") == "FAIL_TIMEOUT" and current_lane != "slow":
                LOG.info(
                    "build_from_issue issue=#%s slug=%s timed out on fast; escalating to slow lane",
                    input.issue_number,
                    slug,
                )
                current_lane = "slow"
        else:
            last_cls = str(last_attempt.get("classification") or "FAIL_OTHER")
            report["status"] = last_cls
            report["classification"] = last_cls
            report["candidate_sha"] = last_attempt.get("candidate_sha")
            report["error"] = last_attempt.get("error")

        report["report_path"] = _write_report(report, "build_from_issue")

        if report["status"] == "PASS":
            try:
                await asyncio.to_thread(
                    update_issue_labels,
                    input.issue_number,
                    add=[FACTORY_LABEL_PR_OPEN],
                    remove=[FACTORY_LABEL_IN_PROGRESS],
                )
            except Exception as exc:  # noqa: BLE001
                LOG.warning("failed swapping labels on issue #%s: %s", input.issue_number, exc)
            pr_url = report.get("pr")
            if pr_url:
                try:
                    await asyncio.to_thread(
                        post_issue_comment,
                        input.issue_number,
                        (
                            f"Automated factory build for `{slug}` passed exact-SHA Proxmox E2E "
                            f"verification (`{report.get('candidate_sha') or 'unknown'}`) and opened PR: {pr_url}"
                        ),
                    )
                except Exception as exc:  # noqa: BLE001
                    LOG.warning("failed posting PR comment on issue #%s: %s", input.issue_number, exc)
            return BuildFromIssueResult(
                issue_number=input.issue_number,
                slug=slug,
                base_commit_sha=base_sha,
                candidate_sha=report.get("candidate_sha"),
                status="PASS",
                classification="PASS",
                attempts=report["attempts"],
                pr=pr_url,
                pr_blocker=report.get("pr_blocker"),
                blocked=False,
                error=None,
            )

        try:
            await asyncio.to_thread(
                update_issue_labels,
                input.issue_number,
                add=[FACTORY_LABEL_BLOCKED],
                remove=[FACTORY_LABEL_IN_PROGRESS],
            )
        except Exception as exc:  # noqa: BLE001
            LOG.warning("failed marking issue #%s blocked: %s", input.issue_number, exc)

        summary_lines = [
            f"Automated factory build for `{slug}` failed after {len(report['attempts'])} attempt(s) "
            f"and has been labeled `{FACTORY_LABEL_BLOCKED}`.",
            "",
            f"- Base commit: `{base_sha[:12]}`",
            f"- Final classification: `{report['classification']}`",
        ]
        for att in report["attempts"]:
            att_no = att.get("attempt")
            att_lane = att.get("lane", "fast")
            att_cls = att.get("classification", "FAIL_OTHER")
            att_sha = str(att.get("candidate_sha") or "none")[:12]
            att_err = str(att.get("error") or "").strip().replace("\n", " ")[:240]
            summary_lines.append(
                f"  - Attempt {att_no} (`{att_lane}`): `{att_cls}` (candidate `{att_sha}`) — {att_err or 'no details'}"
            )
        try:
            await asyncio.to_thread(post_issue_comment, input.issue_number, "\n".join(summary_lines))
        except Exception as exc:  # noqa: BLE001
            LOG.warning("failed posting blocked comment on issue #%s: %s", input.issue_number, exc)

        return BuildFromIssueResult(
            issue_number=input.issue_number,
            slug=slug,
            base_commit_sha=base_sha,
            candidate_sha=report.get("candidate_sha"),
            status=str(report["status"]),
            classification=str(report["classification"]),
            attempts=report["attempts"],
            pr=None,
            pr_blocker=None,
            blocked=True,
            error=report.get("error"),
        )

    intake_crons = (
        [os.environ.get("FACTORY_INTAKE_CRON", "*/30 * * * *")]
        if os.environ.get("FACTORY_ENABLE_INTAKE_CRON") == "1"
        else []
    )
    poll_kwargs: dict[str, Any] = {
        "name": "issue_intake_poll",
        "description": "Poll eligible upstream-rejected/unanswered issues and dispatch build_from_issue",
        "input_validator": IssueIntakePollInput,
        "task_defaults": TaskDefaults(
            execution_timeout=timedelta(minutes=30),
            schedule_timeout=timedelta(minutes=15),
        ),
    }
    if intake_crons:
        poll_kwargs["on_crons"] = intake_crons
    issue_intake_poll = hatchet.workflow(**poll_kwargs)

    @issue_intake_poll.task(
        name="issue_intake_poll",
        retries=0,
        execution_timeout=timedelta(minutes=30),
    )
    async def issue_intake_poll_task(input: IssueIntakePollInput, ctx: Context) -> IssueIntakePollResult:
        manifest = load_manifest()
        existing_slugs = set(manifest.get("apps", {}).keys())
        issues = await asyncio.to_thread(fetch_open_intake_issues)
        open_prs = await asyncio.to_thread(fetch_open_factory_prs)
        open_pr_branches = open_pr_head_branches(open_prs)

        batch_size = input.batch_size if input.batch_size is not None else DEFAULT_BATCH_SIZE
        max_open_prs = input.max_open_prs if input.max_open_prs is not None else DEFAULT_MAX_OPEN_PRS
        queued, skipped = plan_intake_batch(
            issues,
            existing_slugs=existing_slugs,
            open_pr_branches=open_pr_branches,
            batch_size=batch_size,
            max_open_prs=max_open_prs,
        )

        final_queued: list[dict[str, Any]] = []
        token = _load_fresh_github_token() or None
        for item in queued:
            exists_on_gh = await asyncio.to_thread(github_file_exists_ct, item["slug"], token=token)
            if exists_on_gh:
                skipped.append({
                    "issue_number": item["issue_number"],
                    "slug": item["slug"],
                    "reason": "ct-exists-on-github",
                })
                continue
            duplicate = await asyncio.to_thread(
                find_duplicate_app,
                {
                    "slug": item["slug"],
                    "app_name": item.get("app_name") or item["slug"],
                    "source_repo": item.get("source_repo") or "",
                },
                existing_slugs,
                repo=GITHUB_REPO,
                token=token,
            )
            if duplicate:
                skipped.append({
                    "issue_number": item["issue_number"],
                    "slug": item["slug"],
                    "reason": f"duplicate-of:{duplicate}",
                })
                if not input.dry_run:
                    try:
                        await asyncio.to_thread(
                            close_issue,
                            int(item["issue_number"]),
                            repo=GITHUB_REPO,
                            token=token,
                            comment=(
                                f"Closing as duplicate: `{duplicate}` already ships this application "
                                f"in `heretek/manifest.json` (`{item['slug']}` is not added)."
                            ),
                        )
                    except Exception as exc:  # noqa: BLE001
                        LOG.warning("failed closing duplicate issue #%s: %s", item["issue_number"], exc)
                continue
            final_queued.append(item)

        run_ids: dict[str, str] = {}
        if not input.dry_run and final_queued:
            base_sha = await asyncio.to_thread(_resolve_main_head_sha)
            for item in final_queued:
                req = BuildFromIssueInput(
                    issue_number=item["issue_number"],
                    slug=item["slug"],
                    app_name=item.get("app_name", ""),
                    source_repo=item.get("source_repo", ""),
                    website=item.get("website", ""),
                    disposition=item.get("disposition", ""),
                    base_sha=base_sha,
                )
                ref = await build_from_issue.aio_run(req, wait_for_result=False)
                run_ids[str(item["issue_number"])] = ref.workflow_run_id

        return IssueIntakePollResult(
            queued=final_queued,
            skipped=skipped,
            open_factory_prs=len(open_pr_branches),
            run_ids=run_ids,
        )

    return matrix_run, child_run_ct, detap_rebuild, agent_fix, build_from_issue, issue_intake_poll


def _safe_cli_path(raw: str | Path) -> Path:
    """Validate and canonicalize a CLI-supplied file path without '..' traversal."""
    candidate = Path(raw)
    if not str(raw).strip() or ".." in candidate.parts:
        raise ValueError(f"unsafe CLI path: {raw!r}")
    return Path(os.path.realpath(candidate))


def _load_apps(args: argparse.Namespace) -> list[str]:
    if args.apps_file:
        raw = _safe_cli_path(args.apps_file).read_text(encoding="utf-8").strip()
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
        manifest_arg = getattr(args, "manifest", None)
        manifest = load_manifest(_safe_cli_path(manifest_arg) if manifest_arg else None)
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
    args.commit = _resolve_commit_sha(args.commit)
    if not re.fullmatch(r"[0-9a-f]{40}", args.commit or ""):
        raise SystemExit(f"--commit did not resolve to a 40-hex SHA: {args.commit!r}")
    probe_ports = json.loads(args.probe_ports) if args.probe_ports else {}
    lanes = json.loads(args.lanes) if args.lanes else {}
    if Hatchet is None:
        raise SystemExit("hatchet_sdk is not installed on this host; use --dry-run or run on factory-core (150)")
    hatchet = Hatchet()
    matrix_run, _child, _detap, _fix, _issue_wf, _poll_wf = build_workflows(hatchet)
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
        _safe_cli_path(args.result_file).write_text(text + "\n", encoding="utf-8")
    print(text)
    return 0


async def trigger_detap(args: argparse.Namespace) -> int:
    manifest_arg = getattr(args, "manifest", None)
    manifest = load_manifest(_safe_cli_path(manifest_arg) if manifest_arg else None)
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
    _matrix, _child, detap_rebuild, _fix, _issue_wf, _poll_wf = build_workflows(hatchet)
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
        _safe_cli_path(args.result_file).write_text(text + "\n", encoding="utf-8")
    print(text)
    return 0


async def trigger_agent_fix(args: argparse.Namespace) -> int:
    apps = _dedupe([p for p in (args.apps or "").split(",") if p.strip()]) if getattr(args, "apps", None) else []
    app = getattr(args, "app", "") or ""
    if apps and app:
        raise SystemExit("pass either --app or --apps, not both")
    if not apps and not app:
        raise SystemExit("--app or --apps is required")
    if args.dry_run:
        if apps:
            print(json.dumps({
                "apps": apps,
                "batch_size": args.batch_size,
                "max_retries": args.max_retries,
                "lane": args.lane,
                "goals": {
                    a: build_fix_goal(a, "", "(dry-run: log excerpt fetched from shard at run time)")
                    for a in apps
                },
            }, indent=2, sort_keys=True))
            return 0
        print(build_fix_goal(app, args.classification or "FAIL_OTHER", "(dry-run: log excerpt fetched from shard at run time)"))
        return 0
    if not args.commit:
        raise SystemExit("--commit is required unless --dry-run")
    if Hatchet is None:
        raise SystemExit("hatchet_sdk is not installed on this host; use --dry-run or run on factory-core (150)")
    hatchet = Hatchet()
    _matrix, _child, _detap, agent_fix, _issue_wf, _poll_wf = build_workflows(hatchet)
    request = AgentFixInput(
        app=app,
        apps=apps,
        commit_sha=args.commit,
        classification="" if apps else args.classification,
        max_retries=args.max_retries,
        lane=args.lane,
        batch_size=args.batch_size,
    )
    result, run_id = await agent_fix.aio_run(request, return_workflow_run_id=True)
    output: Any = result
    if isinstance(result, dict) and "agent_fix" in result:
        output = result["agent_fix"]
    text = json.dumps({"run_id": run_id, "result": output}, sort_keys=True)
    if args.result_file:
        _safe_cli_path(args.result_file).write_text(text + "\n", encoding="utf-8")
    print(text)
    return 0


async def trigger_intake(args: argparse.Namespace) -> int:
    manifest_arg = getattr(args, "manifest", None)
    manifest = load_manifest(_safe_cli_path(manifest_arg) if manifest_arg else None)
    existing_slugs = set(manifest.get("apps", {}).keys())
    batch_size = args.limit if args.limit is not None else DEFAULT_BATCH_SIZE
    max_open_prs = args.max_open_prs if args.max_open_prs is not None else DEFAULT_MAX_OPEN_PRS

    if args.dry_run:
        note: str | None = None
        if args.fixture:
            raw = json.loads(_safe_cli_path(args.fixture).read_text(encoding="utf-8"))
            if isinstance(raw, list):
                issues = raw
                open_prs_raw: list[Any] = []
            else:
                issues = list(raw.get("issues") or [])
                open_prs_raw = list(raw.get("open_prs") or [])
            if args.issue is not None:
                issues = [i for i in issues if i.get("number") == args.issue]
            open_pr_branches: set[str] = set()
            for pr in open_prs_raw:
                if isinstance(pr, dict):
                    ref = str((pr.get("head") or {}).get("ref") or "").strip()
                    if ref:
                        open_pr_branches.add(ref)
                elif isinstance(pr, str) and pr.strip():
                    open_pr_branches.add(pr.strip())
        else:
            token = _load_fresh_github_token()
            if token:
                issues = (
                    [fetch_issue(args.issue, token=token)]
                    if args.issue is not None
                    else fetch_open_intake_issues(token=token)
                )
                open_pr_branches = open_pr_head_branches(fetch_open_factory_prs(token=token))
            else:
                issues = []
                open_pr_branches = set()
                note = "GH_TOKEN not set; dry-run evaluated with empty issue list"

        queued, skipped = plan_intake_batch(
            issues,
            existing_slugs=existing_slugs,
            open_pr_branches=open_pr_branches,
            batch_size=batch_size,
            max_open_prs=max_open_prs,
        )
        payload: dict[str, Any] = {
            "dry_run": True,
            "open_factory_prs": len(open_pr_branches),
            "batch_size": batch_size,
            "max_open_prs": max_open_prs,
            "queued": queued,
            "skipped": skipped,
        }
        if note:
            payload["note"] = note
        text = json.dumps(payload, indent=2, sort_keys=True)
        if args.result_file:
            _safe_cli_path(args.result_file).write_text(text + "\n", encoding="utf-8")
        print(text)
        return 0

    if Hatchet is None:
        raise SystemExit("hatchet_sdk is not installed on this host; use --dry-run or run on factory-core (150)")
    hatchet = Hatchet()
    _matrix, _child, _detap, _fix, build_from_issue, issue_intake_poll = build_workflows(hatchet)

    if args.issue is not None:
        issue = fetch_issue(args.issue)
        meta = parse_heretek_intake(issue.get("body") or "") or {}
        slug = validate_slug(meta.get("slug") or "")
        base_sha = args.commit or _resolve_main_head_sha()
        req = BuildFromIssueInput(
            issue_number=args.issue,
            slug=slug,
            app_name=meta.get("app_name", ""),
            source_repo=meta.get("source_repo", ""),
            website=meta.get("website", ""),
            disposition=meta.get("disposition", ""),
            base_sha=base_sha,
        )
        result, run_id = await build_from_issue.aio_run(req, return_workflow_run_id=True)
        output: Any = result
        if isinstance(result, dict) and "build_from_issue" in result:
            output = result["build_from_issue"]
        text = json.dumps({"run_id": run_id, "result": output}, sort_keys=True)
    else:
        poll_req = IssueIntakePollInput(
            batch_size=args.limit,
            max_open_prs=args.max_open_prs,
            dry_run=False,
        )
        result, run_id = await issue_intake_poll.aio_run(poll_req, return_workflow_run_id=True)
        output = result
        if isinstance(result, dict) and "issue_intake_poll" in result:
            output = result["issue_intake_poll"]
        text = json.dumps({"run_id": run_id, "result": output}, sort_keys=True)

    if args.result_file:
        _safe_cli_path(args.result_file).write_text(text + "\n", encoding="utf-8")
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

    fix = sub.add_parser("agent-fix", help="Trigger agent_fix (R5) for one app or a batch")
    fix.add_argument("--commit", required=False, help="Exact 40-hex base commit SHA")
    fix.add_argument("--app", help="Heretek-exclusive app slug (single-app mode)")
    fix.add_argument("--apps", help="Comma-separated app slugs (batch mode)")
    fix.add_argument("--batch-size", type=int, default=3, help="Concurrent apps in batch mode")
    fix.add_argument("--classification", default="", help="FAIL_* classification from STATUS.md (single-app mode)")
    fix.add_argument("--max-retries", type=int, default=1)
    fix.add_argument("--lane", choices=["fast", "slow"], default="fast")
    fix.add_argument("--dry-run", action="store_true", help="Print the dispatch goal and exit")
    fix.add_argument("--result-file", help="Write full JSON result to this path")

    intake = sub.add_parser("intake", help="Poll or trigger build_from_issue intake (Phase 5)")
    intake.add_argument("--dry-run", action="store_true", help="Plan intake batch without dispatching Hatchet runs")
    intake.add_argument("--limit", type=int, default=None, help="Max issues to queue in this batch")
    intake.add_argument("--max-open-prs", type=int, default=None, help="Open factory PR cap")
    intake.add_argument("--issue", type=int, default=None, help="Target a specific GitHub issue number")
    intake.add_argument("--commit", default="", help="Base commit SHA for live --issue trigger")
    intake.add_argument("--manifest", help="Path to heretek/manifest.json")
    intake.add_argument("--fixture", help="JSON fixture {issues, open_prs} for offline --dry-run")
    intake.add_argument("--json", action="store_true", help="Emit JSON output")
    intake.add_argument("--result-file", help="Write full JSON result to this path")

    args = parser.parse_args(argv)
    if args.command == "worker":
        if Hatchet is None:
            raise SystemExit("hatchet_sdk is not installed on this host")
        hatchet = Hatchet()
        matrix_run, _child, detap_rebuild, agent_fix, build_from_issue, issue_intake_poll = build_workflows(hatchet)
        worker = hatchet.worker(
            "factory-orchestrator",
            slots=50,
            workflows=[matrix_run, detap_rebuild, agent_fix, build_from_issue, issue_intake_poll],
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
    if args.command == "intake":
        return asyncio.run(trigger_intake(args))
    parser.error(f"unknown command: {args.command}")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
