#!/usr/bin/env python3
"""Reconcile factory PRs, dashboard outputs, and issue lifecycle labels.

Runs as a short-lived systemd timer on factory-core (LXC 150), independently
of ``issue_intake_poll``.  It is the single publisher/merger for ``factory/*``
pull requests:

* serializes merges so concurrent app additions cannot race each other;
* updates behind branches and resolves ``heretek/manifest.json`` conflicts by
  replaying the PR's app-level delta onto current ``main``;
* regenerates ``docs/STATUS.md`` + ``frontend/public/json/status.json`` from
  the merged manifest before checks run, so dashboard PRs are unnecessary;
* reconciles stale ``factory:in-progress`` / ``factory:pr-open`` issue labels
  from live PR and Hatchet state;
* marks genuine conflicts ``factory:needs-human`` with a PR comment instead of
  silently stalling.
"""

from __future__ import annotations

import argparse
import base64
import copy
import fcntl
import json
import logging
import os
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from issue_intake import (
    DEFAULT_GITHUB_REPO,
    FACTORY_LABEL_BLOCKED,
    FACTORY_LABEL_IN_PROGRESS,
    FACTORY_LABEL_PR_OPEN,
    _github_rest,
    close_issue,
    fetch_open_factory_prs,
    fetch_open_intake_issues,
    parse_heretek_intake,
    post_issue_comment,
    update_issue_labels,
)

LOG = logging.getLogger("heretek.factory.pr_reconciler")

MANIFEST_PATH = "heretek/manifest.json"
DASHBOARD_PATHS = ("docs/STATUS.md", "frontend/public/json/status.json")
GENERATED_PATHS = frozenset((MANIFEST_PATH, *DASHBOARD_PATHS))
NEEDS_HUMAN_LABEL = "factory:needs-human"
BOT_NAME = "heretek-factory[bot]"
BOT_EMAIL = "373018029+heretek-factory[bot]@users.noreply.github.com"
DEFAULT_GITHUB_TOKEN_FILE = "/etc/factory/github-token.env"
DEFAULT_REPO_URL = os.environ.get(
    "FACTORY_REPO_URL", "https://github.com/Heretek-AI/ProxmoxVE.git"
)
DEFAULT_STATE_DIR = Path(os.environ.get("FACTORY_RECONCILER_STATE_DIR", "/opt/factory/reconciler"))
DEFAULT_REQUIRED_CHECKS = (
    "Static gates",
    "ShellCheck PR-changed scripts",
    "typos (lefthook, pinned)",
    "CodeQL",
)

_MISSING = object()


class ReconcileConflict(RuntimeError):
    """A PR cannot be replayed onto main without a human decision."""


def _load_token() -> str:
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


def _run_cmd(
    argv: list[str],
    *,
    cwd: str | Path | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 120,
) -> tuple[int, str]:
    try:
        proc = subprocess.run(
            argv,
            cwd=str(cwd) if cwd is not None else None,
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return 1, f"{type(exc).__name__}: {exc}"
    return proc.returncode, (proc.stdout or "") + (proc.stderr or "")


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


def _push_env(token: str) -> dict[str, str]:
    env = os.environ.copy()
    if token:
        b64_auth = base64.b64encode(f"x-access-token:{token}".encode("utf-8")).decode("ascii")
        env["GIT_CONFIG_COUNT"] = "1"
        env["GIT_CONFIG_KEY_0"] = "http.https://github.com/.extraHeader"
        env["GIT_CONFIG_VALUE_0"] = f"AUTHORIZATION: basic {b64_auth}"
    return env


def merge_manifest_delta(
    base: dict[str, Any],
    pr: dict[str, Any],
    main: dict[str, Any],
) -> dict[str, Any]:
    """Replay a PR's manifest change onto current ``main`` at app-key granularity.

    ``base`` is the manifest at the PR merge-base, ``pr`` the PR-head manifest,
    and ``main`` the current target-branch manifest.  Non-overlapping changes
    from both sides survive.  If both sides changed the same app/key to
    different values we fail closed with :class:`ReconcileConflict` instead of
    silently dropping one side.
    """
    if not all(isinstance(doc, dict) for doc in (base, pr, main)):
        raise ReconcileConflict("manifest documents must be JSON objects")

    result = copy.deepcopy(main)
    for key in sorted((set(base) | set(pr)) - {"apps"}):
        base_val = base.get(key, _MISSING)
        pr_val = pr.get(key, _MISSING)
        if pr_val == base_val:
            continue
        main_val = main.get(key, _MISSING)
        if main_val != _MISSING and main_val != base_val and main_val != pr_val:
            raise ReconcileConflict(f"manifest top-level key '{key}' changed on both main and PR")
        if pr_val == _MISSING:
            result.pop(key, None)
        else:
            result[key] = copy.deepcopy(pr_val)

    base_apps = base.get("apps")
    pr_apps = pr.get("apps")
    main_apps = result.get("apps")
    if base_apps is None:
        base_apps = {}
    if pr_apps is None:
        pr_apps = {}
    if main_apps is None:
        main_apps = {}
    if not all(isinstance(apps, dict) for apps in (base_apps, pr_apps, main_apps)):
        raise ReconcileConflict("manifest 'apps' must be an object")

    for slug in sorted(set(base_apps) | set(pr_apps)):
        base_entry = base_apps.get(slug, _MISSING)
        pr_entry = pr_apps.get(slug, _MISSING)
        if pr_entry == base_entry:
            continue
        main_entry = main_apps.get(slug, _MISSING)
        if main_entry != _MISSING and main_entry != base_entry and main_entry != pr_entry:
            raise ReconcileConflict(f"manifest app '{slug}' changed on both main and PR")
        if pr_entry == _MISSING:
            main_apps.pop(slug, None)
        else:
            main_apps[slug] = copy.deepcopy(pr_entry)

    result["apps"] = main_apps
    return result


def _parse_changed_paths(output: str) -> list[str]:
    return [item for item in output.split("\0") if item]


def _git(
    argv: list[str],
    *,
    cwd: str | Path | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 120,
) -> tuple[int, str]:
    return _run_cmd(["git", *argv], cwd=cwd, env=env, timeout=timeout)


def ensure_mirror(cache_dir: Path, remote_url: str, token: str) -> tuple[bool, str]:
    """Create/refresh a bare fetch cache of the repository."""
    cache_dir = Path(cache_dir)
    cache_dir.parent.mkdir(parents=True, exist_ok=True)
    if not (cache_dir / "HEAD").is_file():
        rc, out = _git(["init", "--bare", "-q", str(cache_dir)])
        if rc != 0:
            return False, out.strip()[-400:]
        rc, out = _git(["-C", str(cache_dir), "remote", "add", "origin", remote_url])
        if rc != 0:
            return False, out.strip()[-400:]
        rc, out = _git(
            [
                "-C",
                str(cache_dir),
                "config",
                "remote.origin.fetch",
                "+refs/heads/*:refs/remotes/origin/*",
            ]
        )
        if rc != 0:
            return False, out.strip()[-400:]
    env = _push_env(token) if token and remote_url.startswith("https://") else None
    rc, out = _git(["-C", str(cache_dir), "fetch", "--prune", "-q", "origin"], env=env, timeout=300)
    if rc != 0:
        return False, out.strip()[-400:]
    return True, ""


def reconcile_pr_branch(
    *,
    cache_dir: Path,
    remote_url: str,
    branch: str,
    pr_head: str,
    main_sha: str,
    token: str,
    push: bool = True,
) -> dict[str, Any]:
    """Merge current ``main`` into a PR branch and own generated outputs.

    The PR's app-level manifest delta is replayed onto main, app-specific files
    are copied from the PR head, and the status dashboard is regenerated from
    the merged manifest.  Returns ``updated`` when a new commit was pushed.
    """
    cache_dir = Path(cache_dir)
    ok, err = ensure_mirror(cache_dir, remote_url, token)
    if not ok:
        return {"updated": False, "error": f"repo cache fetch failed: {err}"}
    rc, _ = _git(["--git-dir", str(cache_dir), "cat-file", "-e", f"{pr_head}^{{commit}}"])
    if rc != 0:
        env = _push_env(token) if token and remote_url.startswith("https://") else None
        _git(
            [
                "-C",
                str(cache_dir),
                "fetch",
                "-q",
                "origin",
                f"+refs/heads/{branch}:refs/remotes/origin/{branch}",
            ],
            env=env,
        )
    rc, _ = _git(["--git-dir", str(cache_dir), "cat-file", "-e", f"{main_sha}^{{commit}}"])
    if rc != 0:
        return {"updated": False, "error": f"main commit {main_sha} not present in repo cache"}

    work_root = Path(tempfile.mkdtemp(prefix="reconcile-", dir=str(cache_dir.parent)))
    work = work_root / "work"
    try:
        rc, out = _git(
            ["--git-dir", str(cache_dir), "worktree", "add", "--detach", "-q", str(work), pr_head],
            timeout=180,
        )
        if rc != 0:
            return {"updated": False, "error": f"worktree add failed: {out.strip()[-400:]}"}

        rc, out = _git(["merge-base", pr_head, main_sha], cwd=work)
        if rc != 0:
            return {"updated": False, "conflict": f"no merge-base between PR and main: {out.strip()[-300:]}"}
        base = out.strip().splitlines()[-1]

        rc, changed_pr_raw = _git(["diff", "--name-only", "-z", base, pr_head], cwd=work)
        rc2, changed_main_raw = _git(["diff", "--name-only", "-z", base, main_sha], cwd=work)
        if rc != 0 or rc2 != 0:
            return {"updated": False, "error": "failed computing changed paths"}
        changed_pr = _parse_changed_paths(changed_pr_raw)
        changed_main = _parse_changed_paths(changed_main_raw)
        overlap = sorted((set(changed_pr) & set(changed_main)) - GENERATED_PATHS)
        if overlap:
            return {
                "updated": False,
                "conflict": "paths changed on both main and PR: " + ", ".join(overlap[:8]),
            }

        rc, base_manifest_raw = _git(["show", f"{base}:{MANIFEST_PATH}"], cwd=work)
        rc2, pr_manifest_raw = _git(["show", f"{pr_head}:{MANIFEST_PATH}"], cwd=work)
        rc3, main_manifest_raw = _git(["show", f"{main_sha}:{MANIFEST_PATH}"], cwd=work)
        if rc != 0 or rc2 != 0 or rc3 != 0:
            return {"updated": False, "error": "failed reading manifest blobs"}
        try:
            merged_manifest = merge_manifest_delta(
                json.loads(base_manifest_raw),
                json.loads(pr_manifest_raw),
                json.loads(main_manifest_raw),
            )
        except ReconcileConflict as exc:
            return {"updated": False, "conflict": str(exc)}
        except json.JSONDecodeError as exc:
            return {"updated": False, "error": f"invalid manifest JSON: {exc}"}

        # Start from current main, then overlay the PR's own non-generated files.
        rc, out = _git(["checkout", "-q", "--detach", main_sha], cwd=work)
        if rc != 0:
            return {"updated": False, "error": f"checkout main failed: {out.strip()[-300:]}"}

        pr_only = [p for p in changed_pr if p not in GENERATED_PATHS]
        rc_deleted, deleted_raw = _git(
            ["diff", "--diff-filter=D", "--name-only", "-z", base, pr_head, "--", *pr_only],
            cwd=work,
        )
        if rc_deleted == 0 and pr_only:
            deleted_set = set(_parse_changed_paths(deleted_raw))
        else:
            deleted_set = set()
        add_or_update = [p for p in pr_only if p not in deleted_set]
        for path in sorted(deleted_set):
            rc, out = _git(["rm", "-q", "--ignore-unmatch", "--", path], cwd=work)
            if rc != 0:
                return {"updated": False, "error": f"rm {path} failed: {out.strip()[-300:]}"}
        if add_or_update:
            rc, out = _git(["checkout", pr_head, "--", *sorted(add_or_update)], cwd=work)
            if rc != 0:
                return {"updated": False, "error": f"overlay PR files failed: {out.strip()[-300:]}"}

        manifest_file = work / MANIFEST_PATH
        manifest_file.write_text(
            json.dumps(merged_manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
        rc, out = _git(["add", "--", MANIFEST_PATH], cwd=work)
        if rc != 0:
            return {"updated": False, "error": f"git add manifest failed: {out.strip()[-300:]}"}

        generator = work / "heretek" / "dashboard" / "generate_status.py"
        if not generator.is_file():
            return {"updated": False, "error": "dashboard generator missing in repo"}
        rc, out = _run_cmd(
            [sys.executable, str(generator), "--from-manifest"], cwd=work, timeout=180
        )
        if rc != 0:
            return {"updated": False, "error": f"dashboard generation failed: {out.strip()[-400:]}"}
        for path in DASHBOARD_PATHS:
            if not (work / path).is_file():
                return {"updated": False, "error": f"dashboard output missing: {path}"}
        rc, out = _git(["add", "--", *DASHBOARD_PATHS], cwd=work)
        if rc != 0:
            return {"updated": False, "error": f"git add dashboard failed: {out.strip()[-300:]}"}

        rc, tree_out = _git(["write-tree"], cwd=work)
        rc_head_tree, head_tree = _git(["rev-parse", f"{pr_head}^{{tree}}"], cwd=work)
        if rc != 0 or rc_head_tree != 0:
            return {"updated": False, "error": "failed computing trees"}
        tree = tree_out.strip()
        head_tree = head_tree.strip()
        rc_ancestor, _ = _git(["merge-base", "--is-ancestor", main_sha, pr_head], cwd=work)
        if rc_ancestor == 0 and tree == head_tree:
            return {"updated": False, "new_sha": None, "head_sha": pr_head, "main_sha": main_sha}

        parents = [pr_head]
        if rc_ancestor != 0:
            parents.append(main_sha)
        message = (
            "chore(factory): reconcile branch with main and refresh dashboard\n\n"
            f"Signed-off-by: {BOT_NAME} <{BOT_EMAIL}>\n"
        )
        commit_args = ["commit-tree", tree]
        for parent in parents:
            commit_args.extend(["-p", parent])
        rc, commit_out = _git(commit_args + ["-m", message], cwd=work, env=_bot_git_env())
        if rc != 0:
            return {"updated": False, "error": f"commit-tree failed: {commit_out.strip()[-300:]}"}
        new_sha = commit_out.strip().splitlines()[-1]
        if push:
            rc, out = _git(
                ["push", "-q", remote_url, f"{new_sha}:refs/heads/{branch}"],
                cwd=work,
                env=_push_env(token),
                timeout=300,
            )
            if rc != 0:
                return {"updated": False, "error": f"push failed: {out.strip()[-400:]}"}
        return {"updated": True, "new_sha": new_sha, "head_sha": pr_head, "main_sha": main_sha}
    finally:
        _git(["--git-dir", str(cache_dir), "worktree", "remove", "--force", str(work)])
        shutil.rmtree(work_root, ignore_errors=True)


def fetch_required_contexts(repo: str, token: str) -> list[str]:
    """Read required status-check contexts from the active branch ruleset."""
    try:
        rules = _github_rest("GET", f"/repos/{repo}/rules/branches/main", token=token)
    except Exception as exc:  # noqa: BLE001 - fall back to known ruleset contexts
        LOG.warning("failed reading branch rules: %s", exc)
        rules = None
    contexts: set[str] = set()
    if isinstance(rules, list):
        for rule in rules:
            if not isinstance(rule, dict) or rule.get("type") != "required_status_checks":
                continue
            params = rule.get("parameters") if isinstance(rule.get("parameters"), dict) else {}
            for item in params.get("required_status_checks") or []:
                if isinstance(item, dict) and item.get("context"):
                    contexts.add(str(item["context"]))
    return sorted(contexts) if contexts else list(DEFAULT_REQUIRED_CHECKS)


def evaluate_required_check_state(
    required: list[str],
    check_runs: list[dict[str, Any]],
    statuses: list[dict[str, Any]],
) -> dict[str, Any]:
    """Collapse check-runs + commit statuses to pass/pending/fail."""
    latest_runs: dict[str, dict[str, Any]] = {}
    for run in check_runs:
        if not isinstance(run, dict):
            continue
        name = str(run.get("name") or "")
        if not name:
            continue
        prev = latest_runs.get(name)
        if prev is None or int(run.get("id") or 0) > int(prev.get("id") or 0):
            latest_runs[name] = run
    latest_statuses: dict[str, dict[str, Any]] = {}
    for status in statuses:
        if not isinstance(status, dict):
            continue
        name = str(status.get("context") or "")
        if not name:
            continue
        prev = latest_statuses.get(name)
        if prev is None or str(status.get("updated_at") or "") >= str(prev.get("updated_at") or ""):
            latest_statuses[name] = status

    failed: list[str] = []
    pending: list[str] = []
    passed: list[str] = []
    for context in required:
        run = latest_runs.get(context)
        if run is not None:
            if str(run.get("status") or "").lower() != "completed":
                pending.append(context)
                continue
            conclusion = str(run.get("conclusion") or "").lower()
            if conclusion in {"success", "neutral", "skipped"}:
                passed.append(context)
            else:
                failed.append(context)
            continue
        status = latest_statuses.get(context)
        if status is not None:
            state = str(status.get("state") or "").lower()
            if state == "success":
                passed.append(context)
            elif state == "pending":
                pending.append(context)
            else:
                failed.append(context)
            continue
        pending.append(context)

    if failed:
        state = "fail"
    elif pending:
        state = "pending"
    else:
        state = "pass"
    return {"state": state, "passed": passed, "failed": failed, "pending": pending}


def fetch_required_check_state(repo: str, sha: str, required: list[str], token: str) -> dict[str, Any]:
    runs: list[dict[str, Any]] = []
    statuses: list[dict[str, Any]] = []
    try:
        payload = _github_rest(
            "GET", f"/repos/{repo}/commits/{sha}/check-runs?per_page=100", token=token
        )
        if isinstance(payload, dict) and isinstance(payload.get("check_runs"), list):
            runs = payload["check_runs"]
    except Exception as exc:  # noqa: BLE001
        LOG.warning("failed fetching check-runs for %s: %s", sha[:12], exc)
        return {"state": "pending", "passed": [], "failed": [], "pending": list(required)}
    try:
        payload = _github_rest("GET", f"/repos/{repo}/commits/{sha}/status", token=token)
        if isinstance(payload, dict) and isinstance(payload.get("statuses"), list):
            statuses = payload["statuses"]
    except Exception as exc:  # noqa: BLE001
        LOG.warning("failed fetching statuses for %s: %s", sha[:12], exc)
    return evaluate_required_check_state(required, runs, statuses)


def next_pr_action(
    *,
    mergeable: Any,
    mergeable_state: str,
    checks_state: str,
) -> str:
    """Decide the next merge-train action for one open PR."""
    state = (mergeable_state or "").lower()
    if state == "draft" or state == "unknown" or mergeable is None:
        return "wait"
    if state in {"behind", "dirty"} or mergeable is False:
        return "reconcile"
    if checks_state == "fail":
        return "skip"
    if checks_state == "pending":
        return "wait"
    if checks_state == "pass":
        return "ready"
    return "wait"


def _pr_issue_numbers(pr: dict[str, Any]) -> set[int]:
    nums: set[int] = set()
    body = str(pr.get("body") or "")
    for match in re.finditer(r"(?im)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s+#(\d+)\b", body):
        nums.add(int(match.group(1)))
    branch = str((pr.get("head") or {}).get("ref") or "")
    m = re.match(r"^factory/issue-(\d+)(?:-|$)", branch)
    if m:
        nums.add(int(m.group(1)))
    return nums


def desired_issue_label_changes(
    labels: set[str],
    *,
    has_open_pr: bool,
    active_intake: bool,
    shipped_pass: bool,
) -> tuple[list[str], list[str], bool]:
    """Return ``(add, remove, close_issue)`` for one open intake issue."""
    desired = set(labels)
    if has_open_pr:
        desired.discard(FACTORY_LABEL_IN_PROGRESS)
        desired.discard(FACTORY_LABEL_BLOCKED)
        desired.add(FACTORY_LABEL_PR_OPEN)
    else:
        desired.discard(FACTORY_LABEL_PR_OPEN)
        if not active_intake:
            desired.discard(FACTORY_LABEL_IN_PROGRESS)
    close = bool(shipped_pass and not has_open_pr)
    return sorted(desired - labels), sorted(labels - desired), close


def active_intake_runs() -> bool:
    """Conservative check: return True if intake/build runs are active or unknown."""
    sql = (
        "SELECT count(*) FROM v1_runs_olap r "
        'JOIN "Workflow" w ON w.id=r.workflow_id '
        "WHERE w.name IN ('build_from_issue','issue_intake_poll') "
        "AND r.readable_status IN ('QUEUED','RUNNING');"
    )
    argv = [
        "docker",
        "exec",
        "hatchet-lite-postgres-1",
        "psql",
        "-U",
        "hatchet",
        "-d",
        "hatchet",
        "-Atc",
        sql,
    ]
    if not shutil.which("docker"):
        return True
    rc, out = _run_cmd(argv, timeout=30)
    if rc != 0:
        return True
    lines = [line.strip() for line in out.splitlines() if line.strip()]
    if not lines:
        return True
    try:
        return int(lines[-1]) > 0
    except ValueError:
        return True


def mark_needs_human(repo: str, number: int, reason: str, token: str) -> None:
    try:
        update_issue_labels(number, add=[NEEDS_HUMAN_LABEL], repo=repo, token=token)
    except Exception as exc:  # noqa: BLE001
        LOG.warning("failed labeling #%s needs-human: %s", number, exc)
    try:
        post_issue_comment(
            number,
            "Factory reconciler could not merge this PR automatically:\n\n"
            f"> {reason}\n\n"
            "Labeled `factory:needs-human`; resolve the conflict and the merge "
            "train will resume on its next pass.",
            repo=repo,
            token=token,
        )
    except Exception as exc:  # noqa: BLE001
        LOG.warning("failed commenting on #%s: %s", number, exc)


def sync_deployed_manifest(
    repo: str,
    token: str,
    path: Path,
    *,
    refresh_status: bool = True,
) -> bool:
    """Fetch ``main``'s manifest and atomically update the deployed local copy."""
    payload = _github_rest(
        "GET", f"/repos/{repo}/contents/{MANIFEST_PATH}?ref=main", token=token
    )
    if not isinstance(payload, dict) or payload.get("encoding") != "base64":
        raise RuntimeError("GitHub contents API did not return base64 manifest")
    raw = base64.b64decode(str(payload.get("content") or ""))
    json.loads(raw)  # validate before replacing deployed manifest
    path = Path(path)
    if path.is_file() and path.read_bytes() == raw:
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp.write_bytes(raw)
    os.replace(tmp, path)
    if refresh_status:
        try:
            subprocess.run(
                ["systemctl", "start", "--no-block", "factory-status.service"],
                capture_output=True,
                timeout=15,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            LOG.warning("status service trigger failed: %s", exc)
    return True


def ensure_dashboard_pr(
    *,
    repo: str,
    token: str,
    cache_dir: Path,
    remote_url: str,
    main_sha: str,
    dry_run: bool = False,
) -> dict[str, Any] | None:
    """Open a repair PR when main's dashboard files drift from its manifest."""
    ok, err = ensure_mirror(Path(cache_dir), remote_url, token)
    if not ok:
        return {"error": f"repo cache fetch failed: {err}"}
    root = Path(tempfile.mkdtemp(prefix="dashboard-check-", dir=str(Path(cache_dir).parent)))
    work = root / "work"
    try:
        rc, out = _git(
            ["--git-dir", str(cache_dir), "worktree", "add", "--detach", "-q", str(work), main_sha],
            timeout=180,
        )
        if rc != 0:
            return {"error": f"worktree add failed: {out.strip()[-300:]}"}
        generator = work / "heretek" / "dashboard" / "generate_status.py"
        rc, out = _run_cmd([sys.executable, str(generator), "--from-manifest"], cwd=work, timeout=180)
        if rc != 0:
            return {"error": f"dashboard generation failed: {out.strip()[-300:]}"}
        rc, porcelain = _git(["status", "--porcelain", "-uall"], cwd=work)
        if rc != 0:
            return {"error": "git status failed"}
        changed = sorted(
            {
                line[3:].strip().split(" -> ")[-1]
                for line in porcelain.splitlines()
                if len(line) >= 4 and line[3:].strip()
            }
        )
        if not changed:
            return None
        if not set(changed).issubset(DASHBOARD_PATHS):
            return {"error": "unexpected dashboard drift paths: " + ", ".join(changed)}
        if dry_run:
            return {"would_create": changed}
        stamp = datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S") + "-" + os.urandom(2).hex()
        branch = f"factory/dashboard-refresh-{stamp}"
        rc, out = _git(["checkout", "-q", "-b", branch], cwd=work)
        if rc != 0:
            return {"error": f"branch create failed: {out.strip()[-300:]}"}
        rc, out = _git(["add", "--", *DASHBOARD_PATHS], cwd=work)
        if rc != 0:
            return {"error": f"git add failed: {out.strip()[-300:]}"}
        rc, out = _git(
            ["commit", "--signoff", "-q", "-m", "chore(status): refresh dashboard from manifest"],
            cwd=work,
            env=_bot_git_env(),
        )
        if rc != 0:
            return {"error": f"dashboard commit failed: {out.strip()[-300:]}"}
        rc, out = _git(
            ["push", "-q", remote_url, f"HEAD:refs/heads/{branch}"],
            cwd=work,
            env=_push_env(token),
            timeout=300,
        )
        if rc != 0:
            return {"error": f"dashboard push failed: {out.strip()[-400:]}"}
        pr = _github_rest(
            "POST",
            f"/repos/{repo}/pulls",
            payload={
                "head": branch,
                "base": "main",
                "title": "chore(status): refresh dashboard from manifest",
                "body": "Automated dashboard repair from main manifest; merge train will land it.",
            },
            token=token,
        )
        return {
            "pr": pr.get("number") if isinstance(pr, dict) else None,
            "url": pr.get("html_url") if isinstance(pr, dict) else None,
            "branch": branch,
            "files": changed,
        }
    finally:
        _git(["--git-dir", str(cache_dir), "worktree", "remove", "--force", str(work)])
        shutil.rmtree(root, ignore_errors=True)


def reconcile_prs(
    repo: str,
    token: str,
    *,
    cache_dir: Path,
    remote_url: str,
    dry_run: bool = False,
) -> dict[str, Any]:
    """Run one merge-train pass over open factory PRs."""
    open_prs = fetch_open_factory_prs(repo=repo, token=token)
    summary: dict[str, Any] = {"open_prs": len(open_prs), "action": "idle"}

    active: list[dict[str, Any]] = [pr for pr in open_prs if isinstance(pr, dict)]
    if len(active) > 20:
        active = active[:20]

    required = fetch_required_contexts(repo, token)
    main_ref = _github_rest("GET", f"/repos/{repo}/git/ref/heads/main", token=token)
    main_sha = str((main_ref.get("object") or {}).get("sha") or "")
    if len(main_sha) != 40:
        return {**summary, "action": "error", "error": "could not resolve main SHA"}

    if not active:
        repaired = ensure_dashboard_pr(
            repo=repo,
            token=token,
            cache_dir=cache_dir,
            remote_url=remote_url,
            main_sha=main_sha,
            dry_run=dry_run,
        )
        if repaired:
            summary["dashboard_repair"] = repaired
        return summary

    for pr in sorted(active, key=lambda item: (str(item.get("created_at") or ""), int(item.get("number") or 0))):
        number = int(pr["number"])
        detail = _github_rest("GET", f"/repos/{repo}/pulls/{number}", token=token)
        if not isinstance(detail, dict) or detail.get("state") != "open":
            continue
        labels = {
            str(item.get("name") or "")
            for item in (detail.get("labels") or [])
            if isinstance(item, dict)
        }
        if NEEDS_HUMAN_LABEL in labels:
            summary.setdefault("skipped", []).append({"pr": number, "reason": "needs-human"})
            continue
        branch = str((detail.get("head") or {}).get("ref") or "")
        head_sha = str((detail.get("head") or {}).get("sha") or "")
        if not branch or not head_sha:
            continue
        mergeable_state = str(detail.get("mergeable_state") or "").lower()
        mergeable = detail.get("mergeable")
        checks = fetch_required_check_state(repo, head_sha, required, token)
        action = next_pr_action(
            mergeable=mergeable,
            mergeable_state=mergeable_state,
            checks_state=str(checks.get("state") or "pending"),
        )

        if action == "skip":
            summary.setdefault("skipped", []).append(
                {"pr": number, "reason": "checks-failed", "failed": checks.get("failed")}
            )
            continue
        if action == "wait":
            return {**summary, "action": "wait", "pr": number, "checks": checks.get("state")}
        if action in {"reconcile", "ready"}:
            if dry_run:
                return {**summary, "action": f"would-{action}", "pr": number}
            if action == "reconcile" or checks.get("state") == "pass":
                res = reconcile_pr_branch(
                    cache_dir=cache_dir,
                    remote_url=remote_url,
                    branch=branch,
                    pr_head=head_sha,
                    main_sha=main_sha,
                    token=token,
                )
            else:
                res = {"updated": False}
            if res.get("conflict"):
                if not dry_run:
                    mark_needs_human(repo, number, str(res["conflict"]), token)
                return {
                    **summary,
                    "action": "needs-human",
                    "pr": number,
                    "reason": str(res["conflict"]),
                }
            if res.get("error"):
                return {
                    **summary,
                    "action": "error",
                    "pr": number,
                    "error": str(res["error"]),
                }
            if res.get("updated"):
                return {
                    **summary,
                    "action": "reconciled",
                    "pr": number,
                    "new_sha": res.get("new_sha"),
                }
            if action == "reconcile":
                # No tree change but still behind ancestry is unexpected; retry next tick.
                return {**summary, "action": "wait", "pr": number, "reason": "behind-after-reconcile"}

            if action == "ready":
                try:
                    merged = _github_rest(
                        "PUT",
                        f"/repos/{repo}/pulls/{number}/merge",
                        payload={"sha": head_sha, "merge_method": "squash"},
                        token=token,
                    )
                    summary.update(
                        {
                            "action": "merged",
                            "pr": number,
                            "merge_sha": str((merged or {}).get("sha") or "") if isinstance(merged, dict) else "",
                        }
                    )
                    return summary
                except Exception as exc:  # noqa: BLE001
                    return {
                        **summary,
                        "action": "merge-failed",
                        "pr": number,
                        "error": str(exc)[-500:],
                    }
    return {**summary, "action": "wait"}


def reconcile_issue_labels(
    repo: str,
    token: str,
    *,
    manifest: dict[str, Any],
    active_intake: bool | None = None,
    dry_run: bool = False,
) -> dict[str, Any]:
    """Reconcile lifecycle labels on open intake issues from live state."""
    if active_intake is None:
        active_intake = active_intake_runs()
    issues = fetch_open_intake_issues(repo=repo, token=token)
    open_prs = fetch_open_factory_prs(repo=repo, token=token)
    pr_issue_map: dict[int, int] = {}
    for pr in open_prs:
        for num in _pr_issue_numbers(pr):
            pr_issue_map[num] = int(pr["number"])
    apps = manifest.get("apps") if isinstance(manifest.get("apps"), dict) else {}

    summary: dict[str, Any] = {"checked": 0, "updated": [], "closed": []}
    for issue in issues:
        labels = {
            str(item.get("name") or "")
            for item in (issue.get("labels") or [])
            if isinstance(item, dict)
        }
        managed = {FACTORY_LABEL_IN_PROGRESS, FACTORY_LABEL_PR_OPEN, FACTORY_LABEL_BLOCKED}
        if not labels & managed:
            continue
        summary["checked"] += 1
        number = int(issue["number"])
        meta = parse_heretek_intake(str(issue.get("body") or "")) or {}
        slug = str(meta.get("slug") or "")
        entry = apps.get(slug) if isinstance(apps.get(slug), dict) else {}
        shipped_pass = bool(slug and entry.get("status") == "PASS")
        add, remove, close = desired_issue_label_changes(
            labels,
            has_open_pr=number in pr_issue_map,
            active_intake=active_intake,
            shipped_pass=shipped_pass,
        )
        if close:
            summary["closed"].append(number)
            if not dry_run:
                try:
                    close_issue(
                        number,
                        repo=repo,
                        token=token,
                        comment=(
                            f"Shipped in `main` as `{slug}` (manifest PASS); closing stale "
                            "factory tracking labels."
                        ),
                    )
                except Exception as exc:  # noqa: BLE001
                    LOG.warning("failed closing shipped issue #%s: %s", number, exc)
            continue
        if add or remove:
            summary["updated"].append({"issue": number, "add": add, "remove": remove})
            if not dry_run:
                try:
                    update_issue_labels(number, add=add, remove=remove, repo=repo, token=token)
                except Exception as exc:  # noqa: BLE001
                    LOG.warning("label update failed for issue #%s: %s", number, exc)
    return summary


def _write_state(state_dir: Path, payload: dict[str, Any]) -> None:
    try:
        state_dir.mkdir(parents=True, exist_ok=True)
        target = state_dir / "state.json"
        tmp = target.with_name(f".{target.name}.tmp.{os.getpid()}")
        tmp.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.replace(tmp, target)
    except OSError as exc:
        LOG.warning("failed writing reconciler state: %s", exc)


def run_once(
    *,
    repo: str = DEFAULT_GITHUB_REPO,
    token: str,
    cache_dir: Path = DEFAULT_STATE_DIR / "repo-cache.git",
    remote_url: str = DEFAULT_REPO_URL,
    manifest_path: Path | None = None,
    dry_run: bool = False,
) -> dict[str, Any]:
    pr_summary = reconcile_prs(
        repo,
        token,
        cache_dir=cache_dir,
        remote_url=remote_url,
        dry_run=dry_run,
    )
    manifest_synced = False
    if manifest_path is not None and not dry_run:
        try:
            manifest_synced = sync_deployed_manifest(repo, token, Path(manifest_path), refresh_status=True)
        except Exception as exc:  # noqa: BLE001 - sync failure must not break labels
            LOG.warning("deployed manifest sync failed: %s", exc)
    manifest: dict[str, Any] = {"apps": {}}
    if manifest_path is not None and Path(manifest_path).is_file():
        try:
            manifest = json.loads(Path(manifest_path).read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            LOG.warning("failed reading manifest %s: %s", manifest_path, exc)
    label_summary = reconcile_issue_labels(
        repo,
        token,
        manifest=manifest,
        active_intake=active_intake_runs(),
        dry_run=dry_run,
    )
    summary = {
        "generated_at": datetime.now(timezone.utc).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "prs": pr_summary,
        "manifest_synced": manifest_synced,
        "labels": label_summary,
    }
    if not dry_run:
        _write_state(Path(cache_dir).parent, summary)
    return summary


def main(argv: list[str] | None = None) -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", nargs="?", choices=["run"], default="run")
    parser.add_argument("--repo", default=DEFAULT_GITHUB_REPO)
    parser.add_argument("--cache-dir", default=str(DEFAULT_STATE_DIR / "repo-cache.git"))
    parser.add_argument("--remote-url", default=DEFAULT_REPO_URL)
    parser.add_argument("--manifest", default="/opt/factory/manifest.json")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)

    token = _load_token()
    if not token:
        LOG.error("no GitHub token available")
        return 2
    state_dir = Path(args.cache_dir).parent
    state_dir.mkdir(parents=True, exist_ok=True)
    lock_path = state_dir / "reconcile.lock"
    with lock_path.open("w", encoding="utf-8") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(json.dumps({"action": "already-running"}))
            return 0
        summary = run_once(
            repo=args.repo,
            token=token,
            cache_dir=Path(args.cache_dir),
            remote_url=args.remote_url,
            manifest_path=Path(args.manifest) if args.manifest else None,
            dry_run=args.dry_run,
        )
    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
