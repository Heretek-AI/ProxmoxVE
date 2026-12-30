#!/usr/bin/env python3
"""Enforce the 4-file PR scope invariant for Heretek-AI/ProxmoxVE.

Usage:
    python3 tests/scope.py BASE

Reads `git diff --name-only --no-renames BASE...HEAD` and exits 0 only if
every changed path matches one of the four allowed patterns for ONE app slug
matching `[a-z0-9][a-z0-9-]*`:
  - ct/<app>.sh
  - ct/headers/<app>
  - install/<app>-install.sh
  - frontend/public/json/<app>.json
"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

SLUG = r"[a-z0-9][a-z0-9-]*"
ALLOWED_PATTERNS = (
    re.compile(rf"^ct/({SLUG})\.sh$"),
    re.compile(rf"^ct/headers/({SLUG})$"),
    re.compile(rf"^install/({SLUG})-install\.sh$"),
    re.compile(rf"^frontend/public/json/({SLUG})\.json$"),
)


def match_app_path(path: str) -> str | None:
    """Return the app slug if path matches one of the four allowed patterns."""
    for pattern in ALLOWED_PATTERNS:
        m = pattern.match(path)
        if m:
            return m.group(1)
    return None


def check_paths(paths: list[str]) -> tuple[bool, list[str], str | None]:
    """Validate a list of changed paths.

    Returns (ok, invalid_paths, error_message).
    """
    cleaned = [p.strip() for p in paths if p.strip()]
    if not cleaned:
        return False, [], "no changed files between BASE and HEAD"

    invalid: list[str] = []
    slugs: dict[str, list[str]] = {}
    for path in cleaned:
        slug = match_app_path(path)
        if slug is None:
            invalid.append(path)
        else:
            slugs.setdefault(slug, []).append(path)

    if invalid:
        return False, invalid, None

    if len(slugs) > 1:
        ordered = sorted(slugs.keys())
        primary = ordered[0]
        extra: list[str] = []
        for other in ordered[1:]:
            extra.extend(slugs[other])
        return (
            False,
            extra,
            f"multiple apps modified in one PR: {', '.join(ordered)} (keeping {primary})",
        )

    return True, [], None


def get_changed_paths(base: str, cwd: Path | None = None) -> list[str]:
    result = subprocess.run(
        ["git", "diff", "--name-only", "--no-renames", f"{base}...HEAD"],
        cwd=str(cwd) if cwd else None,
        capture_output=True,
        text=True,
        check=True,
    )
    return [line for line in result.stdout.splitlines() if line.strip()]


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if len(args) != 1 or args[0] in ("-h", "--help"):
        print("Usage: python3 tests/scope.py BASE", file=sys.stderr)
        return 2 if len(args) != 1 else 0

    base = args[0]
    try:
        paths = get_changed_paths(base)
    except subprocess.CalledProcessError as exc:
        print(f"ERROR: git diff failed: {exc.stderr.strip()}", file=sys.stderr)
        return 1

    ok, extra_paths, message = check_paths(paths)
    if ok:
        return 0

    if message:
        print(f"SCOPE ERROR: {message}", file=sys.stderr)
    for path in extra_paths:
        print(path)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
