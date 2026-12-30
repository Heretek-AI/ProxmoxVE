#!/usr/bin/env python3
"""Machine-checkable style rules for Heretek-AI/ProxmoxVE shell scripts.

Usage:
    python3 tests/style.py FILE [FILE ...]

Enforces:
  1. No docker or podman
  2. No bare pip install / pip3 install (uv pip install is allowed)
  3. No python3 -m venv / python -m venv
  4. No sudo
  5. No git clone
  6. No bare curl/wget downloads (allows the single build.func source boot line)
  7. No apt install / apt-get install without $STD
  8. No function definitions other than update_script and per-OS setup_*/update_*
  9. Install scripts (install/*-install.sh) must call motd_ssh, customize, and cleanup_lxc
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ALLOWED_FUNCTIONS = {
    "update_script",
    "setup_deb_based",
    "setup_alpine",
    "setup_rhel_based",
    "setup_suse_based",
    "setup_arch_based",
    "setup_gentoo_based",
    "update_deb_based",
    "update_alpine",
    "update_rhel_based",
    "update_suse_based",
    "update_arch_based",
    "update_gentoo_based",
}

RE_BUILD_FUNC_BOOT = re.compile(
    r'^\s*source\s+.*\|\|\s*source\s+<\(curl\s+-fsSL\s+["\']?\$\{COMMUNITY_SCRIPTS_CORE_URL:-https://raw\.githubusercontent\.com/community-scripts/core/main\}/core/build\.func["\']?\)\s*$'
)
RE_BUILD_FUNC_DIRECT = re.compile(
    r'^\s*source\s+<\(curl\s+-fsSL\s+["\']?https://raw\.githubusercontent\.com/community-scripts/core/main/core/build\.func["\']?\)\s*$'
)

RE_DOCKER = re.compile(r"\b(?:docker|podman)\b")
RE_UV_PIP_INSTALL = re.compile(r"\buv\s+pip\s+install\b")
RE_PIP_INSTALL = re.compile(r"(?:^|[\s;|&(/])\S*pip3?\s+install\b|\bpython3?\s+-m\s+pip\s+install\b")
RE_PYTHON_VENV = re.compile(r"\bpython3?\s+-m\s+venv\b")
RE_SUDO = re.compile(r"\bsudo\b")
RE_GIT_CLONE = re.compile(r"\bgit\s+clone\b")
RE_BARE_FETCH = re.compile(r"\b(?:curl|wget)\b")
RE_APT_INSTALL = re.compile(r"\bapt(?:-get)?\s+install\b")
RE_STD_APT_INSTALL = re.compile(r"\$STD\s+apt(?:-get)?\s+install\b")
RE_FUNC_DEF = re.compile(
    r"^\s*(?:function\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*\(\s*\))?|([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\))\s*\{?"
)
RE_HEREDOC_START = re.compile(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?")


def _is_install_script(path: Path) -> bool:
    name = path.name
    return name.endswith("-install.sh") or "install" in path.parts


def _is_allowed_boot_line(line: str) -> bool:
    return bool(RE_BUILD_FUNC_BOOT.match(line) or RE_BUILD_FUNC_DIRECT.match(line))


def check_script_content(path: Path, content: str) -> list[str]:
    """Return a list of violation messages for a script."""
    errors: list[str] = []
    lines = content.splitlines()
    heredoc_delim: str | None = None
    in_install = _is_install_script(path)

    seen_motd = False
    seen_customize = False
    seen_cleanup = False

    for lineno, raw_line in enumerate(lines, start=1):
        if heredoc_delim is not None:
            if raw_line.strip() == heredoc_delim:
                heredoc_delim = None
            continue

        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue

        # Strip trailing inline comment outside quotes (best-effort simple split)
        code_line = re.sub(r"\s+#.*$", "", raw_line)

        if RE_DOCKER.search(code_line):
            errors.append(f"{path}:{lineno}: forbidden container runtime (docker/podman)")

        if RE_PIP_INSTALL.search(RE_UV_PIP_INSTALL.sub("", code_line)):
            errors.append(f"{path}:{lineno}: forbidden pip install (use setup_uv + uv)")

        if RE_PYTHON_VENV.search(code_line):
            errors.append(f"{path}:{lineno}: forbidden python -m venv (use setup_uv + uv venv)")

        if RE_SUDO.search(code_line):
            errors.append(f"{path}:{lineno}: forbidden sudo in LXC script")

        if RE_GIT_CLONE.search(code_line):
            errors.append(f"{path}:{lineno}: forbidden git clone (use fetch_and_deploy_gh_*)")

        if RE_BARE_FETCH.search(code_line) and not _is_allowed_boot_line(code_line):
            errors.append(f"{path}:{lineno}: forbidden bare curl/wget download (use fetch_and_deploy_* or curl_with_retry)")

        if RE_APT_INSTALL.search(code_line) and not RE_STD_APT_INSTALL.search(code_line):
            errors.append(f"{path}:{lineno}: apt install must be prefixed with $STD")

        func_match = RE_FUNC_DEF.match(code_line)
        if func_match:
            fname = func_match.group(1) or func_match.group(2)
            if fname not in ALLOWED_FUNCTIONS:
                errors.append(
                    f"{path}:{lineno}: disallowed function '{fname}' (only update_script and per-OS setup_*/update_* allowed)"
                )

        if in_install:
            if re.search(r"^\s*motd_ssh\b", code_line):
                seen_motd = True
            if re.search(r"^\s*customize\b", code_line):
                seen_customize = True
            if re.search(r"^\s*cleanup_lxc\b", code_line):
                seen_cleanup = True

        hd = RE_HEREDOC_START.search(code_line)
        if hd:
            heredoc_delim = hd.group(1)

    if in_install:
        if not seen_motd:
            errors.append(f"{path}: missing required 'motd_ssh' call")
        if not seen_customize:
            errors.append(f"{path}: missing required 'customize' call")
        if not seen_cleanup:
            errors.append(f"{path}: missing required 'cleanup_lxc' call")

    return errors


def check_file(path: Path) -> list[str]:
    if not path.is_file():
        return [f"{path}: file not found"]
    return check_script_content(path, path.read_text(encoding="utf-8"))


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if not args or args[0] in ("-h", "--help"):
        print("Usage: python3 tests/style.py FILE [FILE ...]", file=sys.stderr)
        return 0 if args else 2

    all_errors: list[str] = []
    for raw in args:
        all_errors.extend(check_file(Path(raw)))

    for err in all_errors:
        print(err)
    return 1 if all_errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
