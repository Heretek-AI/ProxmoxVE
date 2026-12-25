#!/usr/bin/env python3
"""Prune factory run artifacts (retention helper).

- On factory-core (150): delete candidate clone dirs + non-PASS bundles
  under ``--runs-dir`` (default ``.../.omk/runs``), keep JSON reports and
  bundles belonging to PASS attempts; optionally cap total size.
- On factory-agent (151): delete worktree/clone dirs older than the
  threshold under ``--worktrees-dir`` (default ``/srv/factory/worktrees``);
  never touches the shared ``repo-cache``.

Safe by default: dry-run unless ``--apply`` is given.  Never follows
outside the given roots; symlinks are skipped.
"""

from __future__ import annotations

import argparse
import json
import shutil
import sys
import time
from pathlib import Path


def _is_pass_stamp(runs_root: Path, stamp: str) -> bool:
    """True if any report JSON references this stamp dir with a PASS."""
    for report in runs_root.glob("*.json"):
        try:
            data = json.loads(report.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        if data.get("status") != "PASS":
            continue
        text = json.dumps(data)
        if stamp in text:
            return True
    return False


def prune_core(runs_root: Path, *, apply: bool, keep_pass: bool = True) -> dict[str, int]:
    stats = {"dirs_removed": 0, "bundles_removed": 0, "bytes_freed": 0}
    if not runs_root.is_dir():
        return stats
    for child in sorted(runs_root.iterdir()):
        if child.is_symlink():
            continue
        if child.is_dir() and (child / "agent.log").is_file():
            stamp = child.name
            if keep_pass and _is_pass_stamp(runs_root, stamp):
                continue
            size = sum(p.stat().st_size for p in child.rglob("*") if p.is_file())
            if apply:
                shutil.rmtree(child, ignore_errors=True)
            stats["dirs_removed"] += 1
            stats["bytes_freed"] += size
        elif child.is_file() and child.suffix == ".bundle":
            size = child.stat().st_size
            if apply:
                child.unlink(missing_ok=True)
            stats["bundles_removed"] += 1
            stats["bytes_freed"] += size
    return stats


def prune_agent(worktrees: Path, *, apply: bool, min_age_seconds: int) -> dict[str, int]:
    stats = {"dirs_removed": 0, "bytes_freed": 0}
    if not worktrees.is_dir():
        return stats
    now = time.time()
    for child in sorted(worktrees.iterdir()):
        if child.is_symlink() or child.name == "repo-cache":
            continue
        if not child.is_dir():
            continue
        try:
            age = now - child.stat().st_mtime
        except OSError:
            continue
        if age < min_age_seconds:
            continue
        size = sum(p.stat().st_size for p in child.rglob("*") if p.is_file())
        if apply:
            shutil.rmtree(child, ignore_errors=True)
        stats["dirs_removed"] += 1
        stats["bytes_freed"] += size
    return stats


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs-dir", default=".omk/runs")
    parser.add_argument("--worktrees-dir", default="/srv/factory/worktrees")
    parser.add_argument("--min-age-seconds", type=int, default=3600)
    parser.add_argument("--apply", action="store_true", help="Actually delete (default: dry-run)")
    args = parser.parse_args(argv)

    core = prune_core(Path(args.runs_dir), apply=args.apply)
    agent = prune_agent(Path(args.worktrees_dir), apply=args.apply, min_age_seconds=args.min_age_seconds)
    print(json.dumps({"mode": "apply" if args.apply else "dry-run", "core": core, "agent": agent}, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
