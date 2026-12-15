#!/usr/bin/env python3
"""Validate the Heretek-AI/homebrew-tap ``manifest.json`` contract (v1).

Contract v1 (consumed by ``heretek/lib/tap-pkg.func``):
    {
      "schema": 1,                      # required, == 1
      "packages": [                     # required, non-empty list
        {
          "name": "mytool",             # required, matches ^[a-z0-9][a-z0-9._-]{0,63}$
          "version": "1.2.3",           # required, same allowlist, not "latest"
          "arch": "x86_64",             # required, same allowlist
          "sha256": "<64 hex chars>",   # required
          "file": "mytool-1.2.3-x86_64.tar.zst"  # required, must equal
                                        #   f"{name}-{version}-{arch}.tar.zst"
        }
      ]
    }

``artifacts`` is accepted as an alias for ``packages`` (some tap builds use
that key), but ``packages`` wins when both are present.

Usage:
    python3 check_tap_manifest.py [MANIFEST.json]
    python3 check_tap_manifest.py --strict-duplicates   # also flag dupes
Exit codes: 0 = valid, 1 = invalid, 2 = unreadable/invalid JSON.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

SCHEMA_VERSION = 1
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def _is_valid_name(value: object) -> bool:
    return (
        isinstance(value, str)
        and bool(NAME_RE.match(value))
        and ".." not in value
        and not value.startswith(".")
    )


def _entry_key(name: object, entry: dict) -> tuple[str, str, str]:
    return (str(name), str(entry.get("version")), str(entry.get("arch")))


def _expected_file(name: object, version: object, arch: object) -> str | None:
    if _is_valid_name(name) and _is_valid_name(version) and _is_valid_name(arch):
        return f"{name}-{version}-{arch}.tar.zst"
    return None


def _validate_entry(
    where: str,
    entry: dict,
    seen: set[tuple[str, str, str]],
    strict_duplicates: bool,
) -> list[str]:
    errors: list[str] = []
    name = entry.get("name") or entry.get("pkg")
    version = entry.get("version")
    arch = entry.get("arch")
    sha256 = entry.get("sha256")
    filename = entry.get("file") or entry.get("filename")

    checks = (
        (_is_valid_name(name), f"{where}: invalid name {name!r}"),
        (
            _is_valid_name(version) and version != "latest",
            f"{where}: invalid version {version!r}",
        ),
        (_is_valid_name(arch), f"{where}: invalid arch {arch!r}"),
        (
            isinstance(sha256, str) and bool(SHA256_RE.match(sha256)),
            f"{where}: sha256 must be 64 lowercase hex chars",
        ),
    )
    for ok, message in checks:
        if not ok:
            errors.append(message)

    expected_file = _expected_file(name, version, arch)
    if filename != expected_file:
        errors.append(f"{where}: file must be {expected_file!r}, got {filename!r}")

    key = _entry_key(name, entry)
    if key in seen:
        msg = f"{where}: duplicate {key} entry"
        errors.append(msg if strict_duplicates else f"duplicate: {msg} (tolerated unless --strict-duplicates)")
    seen.add(key)
    return errors


def _resolve_within(path: Path) -> Path | None:
    """Resolve ``path`` and require the result to stay inside the cwd."""
    resolved = path.resolve()
    if resolved.is_relative_to(Path.cwd().resolve()):
        return resolved
    return None


def validate_manifest(data: object, strict_duplicates: bool = False) -> list[str]:
    """Return a list of contract violations ([] means valid)."""
    errors: list[str] = []
    if not isinstance(data, dict):
        return ["manifest root must be a JSON object"]

    schema = data.get("schema")
    if schema != SCHEMA_VERSION:
        errors.append(f"schema must be {SCHEMA_VERSION}, got {schema!r}")

    packages = data.get("packages")
    if packages is None:
        packages = data.get("artifacts")
    if not isinstance(packages, list) or not packages:
        errors.append("packages must be a non-empty list")
        return errors

    seen: set[tuple[str, str, str]] = set()
    for idx, entry in enumerate(packages):
        where = f"packages[{idx}]"
        if not isinstance(entry, dict):
            errors.append(f"{where}: entry must be an object")
            continue
        errors.extend(_validate_entry(where, entry, seen, strict_duplicates))
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("manifest", type=Path, nargs="?", default=Path("manifest.json"))
    parser.add_argument("--strict-duplicates", action="store_true",
                        help="Treat duplicate (name, version, arch) entries as errors.")
    args = parser.parse_args(argv)

    resolved = _resolve_within(args.manifest)
    if resolved is None:
        print("error: manifest path escapes the working directory", file=sys.stderr)
        return 2

    try:
        data = json.loads(resolved.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError) as exc:
        print(f"error: cannot read manifest: {exc}", file=sys.stderr)
        return 2
    except json.JSONDecodeError as exc:
        print(f"error: invalid JSON: {exc}", file=sys.stderr)
        return 2

    errors = validate_manifest(data, strict_duplicates=args.strict_duplicates)
    # Non-strict mode reports duplicates as warnings, not failures.
    failures = [e for e in errors if not e.startswith("duplicate: ")]
    warnings = [e for e in errors if e.startswith("duplicate: ")]
    for warning in warnings:
        print(f"warning: {warning}")
    if failures:
        for err in failures:
            print(f"error: {err}", file=sys.stderr)
        return 1
    print(f"manifest OK: {args.manifest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
