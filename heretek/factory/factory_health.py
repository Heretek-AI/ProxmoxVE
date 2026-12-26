#!/usr/bin/env python3
"""Operational checks run as ``ExecStartPre`` for ``factory-health.service``.

The existing health service pings Healthchecks only when every command
succeeds, so failures here turn into missed-ping alerts through the already
configured ntfy path.  Checks cover the failure modes seen in production:
stale/missing PR reconciler state, runaway root disk usage, and unbounded Zot
pull-cache growth.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

DEFAULT_STATE_FILE = Path(os.environ.get("FACTORY_RECONCILER_STATE_FILE", "/opt/factory/reconciler/state.json"))
DEFAULT_ZOT_CACHE = Path(
    os.environ.get(
        "FACTORY_ZOT_CACHE_DIR",
        "/var/lib/docker/volumes/hatchet-lite_zot_cache_data/_data",
    )
)
DEFAULT_MAX_STATE_AGE = int(os.environ.get("FACTORY_RECONCILER_MAX_STATE_AGE", "300"))
DEFAULT_MAX_DISK_USED_PCT = float(os.environ.get("FACTORY_MAX_DISK_USED_PCT", "85"))
DEFAULT_MAX_ZOT_CACHE_GIB = float(os.environ.get("FACTORY_MAX_ZOT_CACHE_GIB", "20"))


def check_reconciler_state(
    path: Path, *, now: float | None = None, max_age: int = DEFAULT_MAX_STATE_AGE
) -> list[str]:
    errors: list[str] = []
    if not path.is_file():
        return [f"reconciler state missing: {path}"]
    now = time.time() if now is None else now
    try:
        age = now - path.stat().st_mtime
    except OSError as exc:
        return [f"reconciler state stat failed: {exc}"]
    if age > max_age:
        errors.append(f"reconciler state stale: age={int(age)}s > {max_age}s")
    try:
        json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        errors.append(f"reconciler state invalid JSON: {exc}")
    return errors


def check_disk_usage(path: Path, *, max_used_pct: float = DEFAULT_MAX_DISK_USED_PCT) -> list[str]:
    try:
        usage = shutil.disk_usage(path)
    except OSError as exc:
        return [f"disk usage check failed for {path}: {exc}"]
    if usage.total <= 0:
        return [f"disk usage invalid for {path}"]
    used_pct = (usage.used / usage.total) * 100.0
    if used_pct > max_used_pct:
        return [f"disk usage high: {used_pct:.1f}% > {max_used_pct:.1f}%"]
    return []


def directory_size_bytes(path: Path) -> int:
    total = 0
    for root, _dirs, files in os.walk(path):
        for name in files:
            try:
                total += (Path(root) / name).stat().st_size
            except OSError:
                continue
    return total


def check_zot_cache(path: Path, *, max_gib: float = DEFAULT_MAX_ZOT_CACHE_GIB) -> list[str]:
    if not path.exists():
        return []
    size = directory_size_bytes(path)
    limit = int(max_gib * 1024 * 1024 * 1024)
    if size > limit:
        gib = size / (1024 * 1024 * 1024)
        return [f"Zot cache too large: {gib:.1f} GiB > {max_gib:.1f} GiB"]
    return []


def check_timer_active(unit: str = "factory-pr-reconciler.timer") -> list[str]:
    try:
        proc = subprocess.run(
            ["systemctl", "is-active", "--quiet", unit],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return [f"systemctl check failed for {unit}: {exc}"]
    if proc.returncode != 0:
        return [f"systemd unit not active: {unit}"]
    return []


def main() -> int:
    errors: list[str] = []
    errors.extend(check_timer_active())
    errors.extend(check_reconciler_state(DEFAULT_STATE_FILE))
    errors.extend(check_disk_usage(Path("/")))
    errors.extend(check_zot_cache(DEFAULT_ZOT_CACHE))
    if errors:
        for error in errors:
            print(f"factory-health: {error}", file=sys.stderr)
        return 1
    print("factory-health: reconciler state, disk, and Zot cache ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
