#!/usr/bin/env python3
"""Pure helpers for the Hatchet ``detap_rebuild`` and ``agent_fix`` workflows.

The live Hatchet tasks (in ``worker_orchestrator.py``) dispatch
``factory-agent`` (LXC 151, OMK + headless OpenCode via ``omniroute/factory``)
over SSH, transport the candidate commit to a test shard as a git bundle,
and gate it on an exact-SHA ``matrix_run`` PASS.  Everything that decides
*what to ask*, *whether tap references remain*, *how the manifest flips* and
*how retries/reports accumulate* lives here in pure stdlib form so it is
unit-testable without Hatchet, SSH or a live agent.
"""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any, Callable

# Same detection as manifest needs_detap (R1): tap references must be zero
# in a detapped pilot script.
NON_RETRYABLE_CLASSIFICATIONS = frozenset({"FAIL_HARDWARE"})

TAP_REFERENCE_RE = re.compile(
    r"homebrew-tap|linuxbrew|heretek-tap|\bbrew\s|Heretek-AI/homebrew-tap|tap_pkg_|tap-pkg\.func",
    re.IGNORECASE,
)

DETAP_GOAL_TEMPLATE = (
    "Assume this script is broken and untested. Remove all `homebrew-tap` / "
    "`brew` / `Heretek-AI/homebrew-tap` dependencies from `ct/{app}.sh` and "
    "`install/{app}-install.sh`. Rebuild the installer to install cleanly "
    "from official upstream releases, apt/pip/npm/cargo/go, or native Linux "
    "binaries directly inside the LXC, keeping full compatibility with "
    "`misc/build.func` and `misc/install.func`. Edit only `ct/{app}.sh`, "
    "`install/{app}-install.sh`, `frontend/public/json/{app}.json`, and "
    "`heretek/manifest.json` for this app. Do not run the installer yourself; "
    "the factory will verify it end-to-end in Proxmox.\n"
    "Keep shell code SonarCloud-clean: no literal `http://` URLs in ct/install scripts "
    "(use https for downloads; scheme variable or scheme-less host:port banners for local probes), "
    "include a default `*) ;;` branch in case statements, and avoid repeating empty-string literals."
)

AGENT_FIX_GOAL_TEMPLATE = (
    "Assume this script is broken and untested. The Heretek-exclusive app "
    "`{app}` failed its exact-SHA Proxmox verification with classification "
    "`{classification}`. Diagnose the failure from the log excerpt below, "
    "fix the root cause in `ct/{app}.sh` and/or `install/{app}-install.sh` "
    "(and `frontend/public/json/{app}.json` or `heretek/manifest.json` if needed), "
    "keeping full compatibility with `misc/build.func` and `misc/install.func`. "
    "Do not introduce any `homebrew-tap` dependency. Do not run the installer "
    "yourself; the factory will re-verify it end-to-end in Proxmox.\n"
    "Keep shell code SonarCloud-clean: no literal `http://` URLs in ct/install scripts "
    "(use https for downloads and explicit `--proto '=https' --proto-redir '=https'` "
    "on curl; use a scheme variable or scheme-less host:port banner for local probes), "
    "include a default `*) ;;` branch in every case statement, avoid merging nested "
    "if-statements (combine conditions with `&&`/`||`), use `npm ... --ignore-scripts` "
    "when installing packages, avoid repeated empty-string literals, and keep comments "
    "free of typos (e.g. `unparsable`, not `unparseable`).\n\n"
    "Failure log excerpt:\n{log_excerpt}"
)


def build_detap_goal(app: str) -> str:
    return DETAP_GOAL_TEMPLATE.format(app=app)


def build_fix_goal(app: str, classification: str, log_excerpt: str = "") -> str:
    excerpt = (log_excerpt or "").strip()[-4000:] or "(no log excerpt available)"
    return AGENT_FIX_GOAL_TEMPLATE.format(
        app=app, classification=classification or "FAIL_OTHER", log_excerpt=excerpt
    )


def find_tap_references(paths: list[Path]) -> list[str]:
    """Return ``path:lineno:line`` for every tap reference in ``paths``."""
    hits: list[str] = []
    for path in paths:
        try:
            text = Path(path).read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        for lineno, line in enumerate(text.splitlines(), start=1):
            if TAP_REFERENCE_RE.search(line):
                hits.append(f"{path}:{lineno}:{line.strip()[:200]}")
    return hits


def flip_manifest_detapped(manifest: dict[str, Any], app: str) -> dict[str, Any]:
    """Return a manifest copy with ``app`` detapped and marked PASS.

    Only called after an exact-SHA gate PASS; the caller commits this into
    the candidate branch that becomes the PR head.
    """
    import copy

    updated = copy.deepcopy(manifest)
    entry = updated.get("apps", {}).get(app)
    if entry is None:
        raise KeyError(f"app not in manifest: {app}")
    entry["needs_detap"] = False
    entry["uses_homebrew_tap"] = False
    entry["status"] = "PASS"
    return updated


def initial_report(app: str, kind: str, base_commit: str) -> dict[str, Any]:
    return {
        "app": app,
        "kind": kind,  # "detap_rebuild" | "agent_fix"
        "base_commit_sha": base_commit,
        "candidate_sha": None,
        "status": "UNTESTED",
        "classification": "UNTESTED",
        "attempts": [],
        "pr": None,
        "pr_blocker": None,
        "error": None,
    }


AttemptFn = Callable[[int], dict[str, Any]]
AsyncAttemptFn = Callable[[int], Any]  # awaitable returning dict[str, Any]


def _attempt_ends_run(report: dict[str, Any], last: dict[str, Any]) -> bool:
    """Record terminal PASS/non-retryable attempt state; return True to stop."""
    if last.get("classification") == "PASS":
        report["status"] = "PASS"
        report["classification"] = "PASS"
        report["candidate_sha"] = last.get("candidate_sha") or report["candidate_sha"]
        report["pr"] = last.get("pr")
        report["pr_blocker"] = last.get("pr_blocker")
        report["error"] = None
        return True
    if last.get("classification") in NON_RETRYABLE_CLASSIFICATIONS:
        report["status"] = str(last.get("classification"))
        report["classification"] = str(last.get("classification"))
        report["candidate_sha"] = last.get("candidate_sha") or report["candidate_sha"]
        report["error"] = last.get("error")
        return True
    return False


def run_with_retries(
    report: dict[str, Any],
    attempt_fn: AttemptFn,
    *,
    max_retries: int,
    fail_status: str,
) -> dict[str, Any]:
    """Run ``attempt_fn(attempt_no)`` until PASS or retries are exhausted.

    Each attempt dict is appended to ``report["attempts"]``.  An attempt
    passes only when its ``classification`` is exactly ``PASS``.  On
    exhaustion the report status is ``fail_status`` (``FAIL_DETAP`` for a
    detap attempt, otherwise the last attempt classification).
    """
    attempts_allowed = max(1, int(max_retries) + 1)
    last: dict[str, Any] = {}
    for attempt_no in range(1, attempts_allowed + 1):
        try:
            last = attempt_fn(attempt_no) or {}
        except Exception as exc:  # noqa: BLE001 - record and retry/report
            last = {
                "attempt": attempt_no,
                "classification": "FAIL_OTHER",
                "error": f"{type(exc).__name__}: {exc}",
            }
        last.setdefault("attempt", attempt_no)
        report["attempts"].append(last)
        if _attempt_ends_run(report, last):
            return report
    report["status"] = fail_status
    report["classification"] = fail_status
    report["candidate_sha"] = last.get("candidate_sha") or report["candidate_sha"]
    report["error"] = last.get("error")
    return report


async def run_with_retries_async(
    report: dict[str, Any],
    attempt_fn: AsyncAttemptFn,
    *,
    max_retries: int,
    fail_status: str,
) -> dict[str, Any]:
    """Async twin of :func:`run_with_retries` for Hatchet workflow tasks."""
    attempts_allowed = max(1, int(max_retries) + 1)
    last: dict[str, Any] = {}
    for attempt_no in range(1, attempts_allowed + 1):
        try:
            last = (await attempt_fn(attempt_no)) or {}
        except Exception as exc:  # noqa: BLE001 - record and retry/report
            last = {
                "attempt": attempt_no,
                "classification": "FAIL_OTHER",
                "error": f"{type(exc).__name__}: {exc}",
            }
        last.setdefault("attempt", attempt_no)
        report["attempts"].append(last)
        if _attempt_ends_run(report, last):
            return report
    report["status"] = fail_status
    report["classification"] = fail_status
    report["candidate_sha"] = last.get("candidate_sha") or report["candidate_sha"]
    report["error"] = last.get("error")
    return report
