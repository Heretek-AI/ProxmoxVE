#!/usr/bin/env python3
"""Local pre-gate validator run on factory-agent before bundling a candidate.

Validates target/changed shell scripts (``bash -n`` and ``shellcheck``),
enforces zero ``homebrew-tap`` references when ``--require-no-tap`` is set,
validates ``frontend/public/json/<app>.json``, and runs the full
``heretek/factory/tests/test_manifest.py`` contract suite inside the candidate
worktree.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

try:
    from fix_agent import TAP_REFERENCE_RE
except ImportError:  # standalone execution fallback
    TAP_REFERENCE_RE = re.compile(
        r"homebrew-tap|linuxbrew|heretek-tap|\bbrew\s|Heretek-AI/homebrew-tap|tap_pkg_|tap-pkg\.func",
        re.IGNORECASE,
    )

REQUIRED_FRONTEND_KEYS = ("name", "slug", "categories", "install_methods")


def _run(argv: list[str], *, cwd: Path, timeout: int = 120) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        argv,
        cwd=str(cwd),
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


def _git_changed_files(repo_root: Path) -> list[str]:
    if not (repo_root / ".git").exists():
        return []
    seen: set[str] = set()
    files: list[str] = []
    for args in (
        ["git", "diff", "--name-only", "HEAD"],
        ["git", "diff", "--name-only", "--cached"],
        ["git", "ls-files", "--others", "--exclude-standard"],
    ):
        proc = _run(args, cwd=repo_root, timeout=30)
        if proc.returncode != 0:
            continue
        for line in proc.stdout.splitlines():
            rel = line.strip()
            if rel and rel not in seen:
                seen.add(rel)
                files.append(rel)
    return files


def _strip_shell_comment(line: str) -> str:
    """Return ``line`` with any unquoted ``#`` comment suffix removed."""
    out: list[str] = []
    quote: str | None = None
    i = 0
    while i < len(line):
        ch = line[i]
        if quote is None:
            if ch == "\\" and i + 1 < len(line):
                out.append(ch)
                out.append(line[i + 1])
                i += 2
                continue
            if ch in ("'", '"'):
                quote = ch
            elif ch == "#" and (i == 0 or line[i - 1].isspace()):
                break
            out.append(ch)
        else:
            out.append(ch)
            if ch == "\\" and quote == '"' and i + 1 < len(line):
                out.append(line[i + 1])
                i += 2
                continue
            if ch == quote:
                quote = None
        i += 1
    return "".join(out)


def _collect_target_sh_files(repo_root: Path, app: str | None, errors: list[str]) -> list[Path]:
    rel_candidates: list[str] = []
    seen: set[str] = set()

    def _add_rel(rel: str) -> None:
        if rel not in seen:
            seen.add(rel)
            rel_candidates.append(rel)

    if app:
        ct_rel = f"ct/{app}.sh"
        install_rel = f"install/{app}-install.sh"
        for rel in (ct_rel, install_rel):
            if not (repo_root / rel).is_file():
                errors.append(f"missing required script: {rel}")
            else:
                _add_rel(rel)
        manifest_path = repo_root / "heretek" / "manifest.json"
        if manifest_path.is_file():
            try:
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                entry = manifest.get("apps", {}).get(app, {})
                for sup in entry.get("support_files", []) or []:
                    if (repo_root / sup).is_file():
                        _add_rel(str(sup))
            except (OSError, json.JSONDecodeError):
                pass

    for rel in _git_changed_files(repo_root):
        if rel.endswith(".sh") and (repo_root / rel).is_file():
            _add_rel(rel)

    return [repo_root / rel for rel in rel_candidates if (repo_root / rel).is_file()]


def _validate_frontend_json(repo_root: Path, app: str, errors: list[str]) -> None:
    rel = f"frontend/public/json/{app}.json"
    path = repo_root / rel
    if not path.is_file():
        errors.append(f"missing frontend json: {rel}")
        return
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        errors.append(f"invalid json in {rel}: {exc}")
        return
    if not isinstance(data, dict):
        errors.append(f"{rel} must be a JSON object")
        return
    missing = [k for k in REQUIRED_FRONTEND_KEYS if k not in data]
    if missing:
        errors.append(f"{rel} missing required keys: {', '.join(missing)}")
    if data.get("slug") != app:
        errors.append(f"{rel} slug {data.get('slug')!r} does not match app {app!r}")
    if "name" in data and not str(data.get("name") or "").strip():
        errors.append(f"{rel} name must be non-empty")
    if "categories" in data and not isinstance(data.get("categories"), list):
        errors.append(f"{rel} categories must be a list")
    if "install_methods" in data and not isinstance(data.get("install_methods"), list):
        errors.append(f"{rel} install_methods must be a list")


def run_pregate(
    repo_root: Path,
    *,
    app: str | None = None,
    require_no_tap: bool = False,
) -> dict[str, Any]:
    root = Path(repo_root).resolve()
    errors: list[str] = []

    target_sh = _collect_target_sh_files(root, app, errors)
    changed_files = set(_git_changed_files(root))
    bash_bin = shutil.which("bash") or "/bin/bash"
    shellcheck_bin = shutil.which("shellcheck")

    for sh_path in target_sh:
        rel = sh_path.relative_to(root).as_posix()
        proc = _run([bash_bin, "-n", str(sh_path)], cwd=root, timeout=30)
        if proc.returncode != 0:
            detail = (proc.stderr or proc.stdout).strip()[-500:]
            errors.append(f"bash -n failed for {rel}: {detail}")

        if shellcheck_bin:
            sc = _run(
                [shellcheck_bin, "--severity=warning", "--exclude=SC1090", str(sh_path)],
                cwd=root,
                timeout=60,
            )
            if sc.returncode != 0:
                detail = (sc.stdout or sc.stderr).strip()[-1000:]
                errors.append(f"shellcheck failed for {rel}: {detail}")

        # SonarCloud shell:S5332 flags literal clear-text protocol URLs in
        # changed scripts only (unchanged support files may hold local probes).
        if rel not in changed_files:
            continue
        for lineno, line in enumerate(sh_path.read_text(encoding="utf-8", errors="ignore").splitlines(), start=1):
            if "http://" in _strip_shell_comment(line):
                errors.append(
                    f"clear-text http:// URL in {rel}:{lineno} (Sonar shell:S5332); "
                    "use https or a scheme variable / scheme-less host:port banner"
                )

    if require_no_tap:
        tap_targets: list[Path] = []
        if app:
            for rel in (f"ct/{app}.sh", f"install/{app}-install.sh"):
                p = root / rel
                if p.is_file():
                    tap_targets.append(p)
        else:
            tap_targets = [
                p for p in target_sh if p.relative_to(root).as_posix().startswith(("ct/", "install/"))
            ]
        for sh_path in tap_targets:
            rel = sh_path.relative_to(root).as_posix()
            text = sh_path.read_text(encoding="utf-8", errors="ignore")
            for lineno, line in enumerate(text.splitlines(), start=1):
                if TAP_REFERENCE_RE.search(line):
                    errors.append(f"tap reference in {rel}:{lineno}: {line.strip()[:160]}")

    if app:
        _validate_frontend_json(root, app, errors)

    test_manifest = root / "heretek" / "factory" / "tests" / "test_manifest.py"
    if not test_manifest.is_file():
        errors.append("missing heretek/factory/tests/test_manifest.py")
    else:
        pt = _run(
            [sys.executable, "-m", "pytest", "heretek/factory/tests/test_manifest.py", "-q"],
            cwd=root,
            timeout=180,
        )
        if pt.returncode != 0:
            detail = (pt.stdout or pt.stderr).strip()[-1500:]
            errors.append(f"test_manifest.py failed: {detail}")

    return {
        "ok": len(errors) == 0,
        "errors": errors,
        "app": app,
        "checked_files": [p.relative_to(root).as_posix() for p in target_sh],
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo-root", default=".", help="Path to candidate repository worktree")
    parser.add_argument("--app", default=None, help="Target app slug to validate")
    parser.add_argument(
        "--require-no-tap",
        action="store_true",
        help="Fail if homebrew-tap / brew / tap_pkg references exist in ct/install scripts",
    )
    parser.add_argument("--json", action="store_true", help="Emit JSON {ok, errors, ...}")
    args = parser.parse_args(argv)

    result = run_pregate(
        Path(args.repo_root),
        app=args.app,
        require_no_tap=args.require_no_tap,
    )
    if args.json:
        print(json.dumps(result, indent=2, sort_keys=True))
    else:
        if result["ok"]:
            print(f"pregate OK (checked {len(result['checked_files'])} script(s))")
        else:
            for err in result["errors"]:
                print(f"ERROR: {err}", file=sys.stderr)
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
