#!/usr/bin/env python3
"""Scope selection for the Heretek factory: only ``heretek-exclusive`` apps.

Pure-stdlib helper shared by the Hatchet orchestrator (which must never
queue ``upstream-ignored`` scripts), the dashboard, and CLI dry-runs.  It has
no ``hatchet_sdk`` dependency so the selection can be printed and tested on
any host:

    python3 heretek/factory/scope.py --dry-run [--exclude-detap]
    python3 heretek/factory/scope.py --dry-run --apps caddy,atuin
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path
from typing import Any

EXCLUSIVE_SCOPE = "heretek-exclusive"


def default_manifest_path() -> Path | None:
    """Locate ``heretek/manifest.json`` in repo or deployed layouts."""
    env = os.environ.get("FACTORY_MANIFEST_PATH")
    if env:
        path = Path(env)
        return path if path.is_file() else None
    here = Path(__file__).resolve()
    candidates = [
        here.parents[2] / "heretek" / "manifest.json",  # repo layout
        here.parent / "manifest.json",  # flat deployed layout
        here.parents[1] / "manifest.json",  # /opt/factory/src -> /opt/factory
        Path.cwd() / "heretek" / "manifest.json",
        Path.cwd() / "manifest.json",
    ]
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    return None


def load_manifest(path: str | Path | None = None) -> dict[str, Any]:
    resolved = Path(path) if path else default_manifest_path()
    if resolved is None or not Path(resolved).is_file():
        raise FileNotFoundError(
            "manifest not found (set FACTORY_MANIFEST_PATH or pass --manifest)"
        )
    return json.loads(Path(resolved).read_text(encoding="utf-8"))


def manifest_apps(manifest: dict[str, Any]) -> dict[str, Any]:
    apps = manifest.get("apps")
    if not isinstance(apps, dict) or not apps:
        raise ValueError("manifest has no apps")
    return apps


def is_exclusive(entry: Any) -> bool:
    return isinstance(entry, dict) and entry.get("scope") == EXCLUSIVE_SCOPE


def partition_requested(
    manifest: dict[str, Any], requested: list[str]
) -> tuple[list[str], list[str], list[str]]:
    """Split requested slugs into (eligible, upstream_ignored, unknown)."""
    apps = manifest_apps(manifest)
    eligible: list[str] = []
    ignored: list[str] = []
    unknown: list[str] = []
    seen: set[str] = set()
    for slug in requested:
        slug = slug.strip()
        if not slug or slug in seen:
            continue
        seen.add(slug)
        entry = apps.get(slug)
        if entry is None:
            unknown.append(slug)
        elif not is_exclusive(entry):
            ignored.append(slug)
        else:
            eligible.append(slug)
    return eligible, ignored, unknown


def select_apps(
    manifest: dict[str, Any],
    requested: list[str] | None = None,
    *,
    include_detap: bool = True,
) -> list[str]:
    """Return the factory-owned (``heretek-exclusive``) apps to test.

    With no ``requested`` list, every exclusive app in the manifest is
    selected (sorted).  Requested apps keep their order; ``upstream-ignored``
    and unknown slugs are dropped — they are never queued.  With
    ``include_detap=False``, tap-dependent apps are also dropped (the R3
    baseline batch).
    """
    apps = manifest_apps(manifest)
    if requested:
        selected, _ignored, _unknown = partition_requested(manifest, requested)
    else:
        selected = sorted(slug for slug, entry in apps.items() if is_exclusive(entry))
    if not include_detap:
        selected = [
            slug for slug in selected if not apps[slug].get("needs_detap", False)
        ]
    return selected


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", help="Path to heretek/manifest.json")
    parser.add_argument("--apps", help="Comma-separated app slugs to filter")
    parser.add_argument(
        "--exclude-detap",
        action="store_true",
        help="Exclude needs_detap=true apps (R3 baseline selection)",
    )
    parser.add_argument("--json", action="store_true", help="Print JSON instead of one slug per line")
    parser.add_argument("--dry-run", action="store_true", help="Print the selected apps and exit")
    args = parser.parse_args(argv)

    manifest = load_manifest(args.manifest)
    requested = (
        [part for part in args.apps.split(",") if part.strip()] if args.apps else None
    )
    apps = select_apps(manifest, requested, include_detap=not args.exclude_detap)
    if args.json:
        entries = manifest_apps(manifest)
        payload = {
            "count": len(apps),
            "needs_detap_true": sum(1 for a in apps if entries[a].get("needs_detap")),
            "needs_detap_false": sum(1 for a in apps if not entries[a].get("needs_detap")),
            "apps": apps,
        }
        print(json.dumps(payload, indent=2, sort_keys=True))
    else:
        for slug in apps:
            print(slug)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
