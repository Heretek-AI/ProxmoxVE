#!/usr/bin/env python3
"""Regression tests for the remaining CodeRabbit threads on PR #59.

Covered threads (ct/gufo.sh / install/gufo-install.sh):
  * PRRT_kwDOT3k7I87ETpDK — the legacy Homebrew update branch matched on
    `brew list` alone, so a tap-first container (formula installed but the
    tap binary active) upgraded the unused formula and falsely reported
    success. The branch now requires the brew bottle to be the active
    /usr/local/bin/gufo target.
  * PRRT_kwDOT3k7I87ETpDb — a failed ROCm mkdir/cp merge aborted outside
    the rollback path. The merge is now a checked step before the ldd
    gate; failure restores both packages.
  * PRRT_kwDOT3k7I87ETpDk — when only ROCm changed, the merge overwrote
    the accepted Gufo version's lib/ in place, so symlink rollback left
    the rejected libraries behind. The accepted lib/ is now snapshotted
    and restored on rollback.
  * PRRT_kwDOT3k7I87ETpDr — a failed `systemctl restart` after the swap
    left the new selection in place (and could print success). The
    restart is now checked; failure restores the accepted selection,
    retries the start, and reports the update as failed.
  * PRRT_kwDOT3k7I87ETpD3 — overlapping updates could revert each other's
    swaps (per-package locks only, lock-free restore). A container-level
    flock now serializes tap updates; contention fails fast.
  * PRRT_kwDOT3k7I87ETpD9 — installer ROCm copy ran outside the tap
    acceptance test. It is now part of the tap install condition, so a
    copy failure takes the Homebrew/Nix fallback.
  * PRRT_kwDOT3k7I87ETpEJ — a relative TAP_ROOT made the service link
    resolve from /usr/local/bin while the load check resolved it from
    the installer cwd. TAP_ROOT is now made absolute before use.
  * PRRT_kwDOT3k7I87ETpET — a failed Homebrew bootstrap aborted the
    install under errexit before the Nix fallback. It is now non-fatal.

The tap-update tests extract the real update segment from ct/gufo.sh and
run it against a scratch tap tree with stubbed tap_pkg_update/ldd/
systemctl, like tests/heretek/test_gufo.py.
"""

from __future__ import annotations

import fcntl
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "gufo.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "gufo-install.sh"

LDD_STUB = (
    "#!/bin/sh\n"
    'case "$LDD_MODE" in\n'
    "  fail) echo 'not a dynamic executable' >&2; exit 1 ;;\n"
    "  missing) echo 'libamdhip64.so => not found'; exit 0 ;;\n"
    "  clean) echo 'libamdhip64.so => /lib/libamdhip64.so'; exit 0 ;;\n"
    "esac\n"
)

UPDATE_STUB = (
    "tap_pkg_update() {\n"
    '  local pkg="$1"\n'
    '  if [[ "${UPDATE_FAIL_PKG:-}" == "$pkg" ]]; then return 1; fi\n'
    '  if [[ "$pkg" == "gufo" && "${GUFO_KEEP:-0}" == "1" ]]; then return 0; fi\n'
    "  local cur\n"
    '  cur="$(basename "$(readlink "$TAP_ROOT/$pkg/current")")"\n'
    '  printf \'%s\\n\' "$cur" >"$TAP_ROOT/$pkg/.previous"\n'
    '  rm -f "$TAP_ROOT/$pkg/.current.new"\n'
    '  ln -s "versions/v2-x86_64" "$TAP_ROOT/$pkg/.current.new"\n'
    '  mv -Tf "$TAP_ROOT/$pkg/.current.new" "$TAP_ROOT/$pkg/current"\n'
    "}\n"
)

SYSTEMCTL_STUB = (
    "#!/bin/sh\n"
    'printf \'%s\\n\' "$*" >>"$SYSTEMCTL_LOG"\n'
    'if [[ "$1" == "restart" && "${RESTART_FAIL:-0}" == "1" ]]; then exit 1; fi\n'
    "exit 0\n"
)


def _tap_segment(ct_text: str) -> str:
    """The tap-update segment: from the container lock (or, on the
    pre-fix script, the snapshot) through the common failure exit."""
    lines = ct_text.splitlines()
    start = next(
        (
            i
            for i, ln in enumerate(lines)
            if 'exec 8>"${TAP_ROOT}/.gufo-update.lock"' in ln
        ),
        next(
            i
            for i, ln in enumerate(lines)
            if ln.strip().startswith("gufo_saved_target=")
        ),
    )
    end = next(i for i, ln in enumerate(lines) if 'msg_error "Tap update failed' in ln)
    return "\n".join(lines[start : end + 2]).replace("/usr/local/bin/gufo", "$LINK")


class GufoTapUpdateRecoveryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.segment = _tap_segment(cls.ct)

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.tap_root = self.root / "opt/gufo-tap"
        self.link = self.root / "usr/local/bin/gufo"
        self.link.parent.mkdir(parents=True)
        self.root_file = self.root / "gufo-tap-root"
        self.stub_dir = self.root / "stubbin"
        self.stub_dir.mkdir()
        for name, body in (("ldd", LDD_STUB), ("systemctl", SYSTEMCTL_STUB)):
            stub = self.stub_dir / name
            stub.write_text(body, encoding="utf-8")
            stub.chmod(0o755)
        self.systemctl_log = self.root / "systemctl.log"
        self.reset_tree()
        self.link.symlink_to(self.tap_root / "gufo/current/bin/gufo")

    def reset_tree(self) -> None:
        contents = {
            ("gufo", "v1-x86_64"): "GUFO-V1-LIB\n",
            ("gufo", "v2-x86_64"): "GUFO-V2-LIB\n",
            ("rocm-runtime", "v1-x86_64"): "ROCM-V1-LIB\n",
            ("rocm-runtime", "v2-x86_64"): "ROCM-V2-LIB\n",
        }
        for (pkg, ver), content in contents.items():
            pkg_dir = self.tap_root / pkg / "versions" / ver
            (pkg_dir / "bin").mkdir(parents=True, exist_ok=True)
            (pkg_dir / "lib").mkdir(parents=True, exist_ok=True)
            binary = pkg_dir / "bin" / "gufo"
            binary.write_text("#!/bin/sh\n", encoding="utf-8")
            binary.chmod(0o755)
            (pkg_dir / "lib" / "libamdhip64.so").write_text(content, encoding="utf-8")
        for pkg in ("gufo", "rocm-runtime"):
            current = self.tap_root / pkg / "current"
            if current.is_symlink() or current.exists():
                current.unlink()
            current.symlink_to("versions/v1-x86_64")
            (self.tap_root / pkg / ".previous").write_text(
                "v0-x86_64\n", encoding="utf-8"
            )
        self.root_file.parent.mkdir(parents=True, exist_ok=True)
        self.root_file.write_text(f"{self.tap_root}\n", encoding="utf-8")

    def run_scenario(
        self, mode: str = "clean", *, drop_rocm_v2_lib: bool = False, **env_extra: str
    ):
        self.reset_tree()
        if drop_rocm_v2_lib:
            lib = self.tap_root / "rocm-runtime/versions/v2-x86_64/lib"
            for child in lib.iterdir():
                child.unlink()
            lib.rmdir()
        if self.link.is_symlink():
            self.link.unlink()
        self.link.symlink_to(self.tap_root / "gufo/current/bin/gufo")
        marker = self.root / ".gufo"
        if marker.exists():
            marker.unlink()
        self.systemctl_log.write_text("", encoding="utf-8")
        prelude = (
            'msg_info() { echo "MSG_INFO: $*"; }\n'
            'msg_ok() { echo "MSG_OK: $*"; }\n'
            'msg_error() { echo "MSG_ERROR: $*" >&2; }\n'
            f"{UPDATE_STUB}"
            f'TAP_ROOT="{self.tap_root}"\nAPP=Gufo\n'
            f'gufo_tap_root_file="{self.root_file}"\n'
            f'gufo_tap_bin="{self.tap_root}/gufo/current/bin/gufo"\n'
            f'LINK="{self.link}"\nHOME="{self.root}"\n'
        )
        env = {
            **os.environ,
            "PATH": f"{self.stub_dir}:{os.environ['PATH']}",
            "LDD_MODE": mode,
            "SYSTEMCTL_LOG": str(self.systemctl_log),
            # mktemp -d in the lib snapshot must land in a scratch dir,
            # not the sandbox TAP_ROOT (its template is absolute).
            "TMPDIR": str(self.root / "scratch-tmp"),
            **env_extra,
        }
        (self.root / "scratch-tmp").mkdir(parents=True, exist_ok=True)
        return subprocess.run(
            ["bash", "-c", prelude + self.segment],
            env=env,
            capture_output=True,
            text=True,
            check=False,
            timeout=60,
        )

    def current_target(self, pkg: str) -> str:
        return os.readlink(self.tap_root / pkg / "current")

    def previous_content(self, pkg: str) -> str:
        return (self.tap_root / pkg / ".previous").read_text(encoding="utf-8")

    def systemctl_calls(self) -> str:
        return self.systemctl_log.read_text(encoding="utf-8")

    def test_failed_rocm_merge_rolls_back_both_packages(self):
        # Missing rocm v2 lib/ makes `cp -a .../lib/.` fail. The merge is
        # a checked step: both packages roll back, no restart, exit 1.
        r = self.run_scenario("clean", drop_rocm_v2_lib=True)
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 1, out)
        self.assertIn("Failed to merge ROCm libraries", out)
        for pkg in ("gufo", "rocm-runtime"):
            self.assertEqual(self.current_target(pkg), "versions/v1-x86_64")
            self.assertEqual(self.previous_content(pkg), "v0-x86_64\n")
        self.assertEqual(self.systemctl_calls(), "")

    def test_rejected_merge_into_unchanged_gufo_restores_lib_bytes(self):
        # Only ROCm changes (gufo stays v1): tap_pkg_update gufo reuses
        # the accepted version dir and the merge overwrites its lib/.
        # ldd then rejects the candidate; symlink rollback alone would
        # leave ROCM-V2 bytes in the accepted version — they must be gone.
        r = self.run_scenario("missing", GUFO_KEEP="1")
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 1, out)
        self.assertEqual(self.current_target("gufo"), "versions/v1-x86_64")
        self.assertEqual(self.current_target("rocm-runtime"), "versions/v1-x86_64")
        accepted_lib = (
            self.tap_root / "gufo/versions/v1-x86_64/lib/libamdhip64.so"
        ).read_text(encoding="utf-8")
        self.assertEqual(accepted_lib, "GUFO-V1-LIB\n")
        self.assertEqual(self.systemctl_calls(), "")

    def test_failed_restart_restores_previous_and_reports_failure(self):
        # ldd passes, the swap commits, then `systemctl restart` fails:
        # restore the accepted selection, attempt to start it again, and
        # report failure (never "Updated successfully!").
        r = self.run_scenario("clean", RESTART_FAIL="1")
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 1, out)
        self.assertNotIn("Updated successfully", out)
        self.assertIn("Tap update failed", out)
        for pkg in ("gufo", "rocm-runtime"):
            self.assertEqual(self.current_target(pkg), "versions/v1-x86_64")
            self.assertEqual(self.previous_content(pkg), "v0-x86_64\n")
        calls = self.systemctl_calls()
        self.assertIn("restart gufo", calls)
        self.assertIn("start gufo", calls)
        self.assertLess(calls.index("restart gufo"), calls.index("start gufo"))
        accepted_lib = (
            self.tap_root / "gufo/versions/v1-x86_64/lib/libamdhip64.so"
        ).read_text(encoding="utf-8")
        self.assertEqual(accepted_lib, "GUFO-V1-LIB\n")

    def test_container_lock_rejects_concurrent_update(self):
        # Another update holding .gufo-update.lock: this run must fail
        # fast without touching any package selection (its lock-free
        # restore could otherwise revert the holder's swap).
        self.assertIn(".gufo-update.lock", self.ct)
        self.assertIn("flock -n 8", self.ct)
        lock_path = self.tap_root / ".gufo-update.lock"
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o644)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            r = self.run_scenario("clean")
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 1, out)
        self.assertIn("already in progress", out)
        for pkg in ("gufo", "rocm-runtime"):
            self.assertEqual(self.current_target(pkg), "versions/v1-x86_64")
        self.assertEqual(self.systemctl_calls(), "")

    def test_homebrew_branch_requires_active_brew_binary(self):
        # Extract the real legacy-branch condition from ct/gufo.sh and
        # run it with the brew formula present but the tap binary active:
        # the branch must NOT be taken (the tap path below owns updates).
        lines = self.ct.splitlines()
        cond_line = next(
            ln
            for ln in lines
            if ln.strip().startswith("if [[") and "brew list heretek-ai/tap/gufo" in ln
        )
        cond = cond_line.strip()[len("if ") : -len("; then")]
        cond = (
            cond.replace("/home/linuxbrew/.linuxbrew/bin/gufo", "$BREWGUFO")
            .replace("/home/linuxbrew/.linuxbrew/bin/brew", "$FAKEBREW")
            .replace("/usr/local/bin/gufo", "$LINK")
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            brew_bin_dir = root / "home/linuxbrew/.linuxbrew/bin"
            brew_bin_dir.mkdir(parents=True)
            fake_brew = brew_bin_dir / "brew"
            fake_brew.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_brew.chmod(0o755)
            cellar_bin = root / "home/linuxbrew/.linuxbrew/Cellar/gufo/1.0/bin/gufo"
            cellar_bin.parent.mkdir(parents=True)
            cellar_bin.write_text("#!/bin/sh\n", encoding="utf-8")
            cellar_bin.chmod(0o755)
            brew_gufo = brew_bin_dir / "gufo"
            brew_gufo.symlink_to(cellar_bin)
            tap_bin = root / "opt/gufo-tap/gufo/current/bin/gufo"
            tap_bin.parent.mkdir(parents=True)
            tap_bin.write_text("#!/bin/sh\n", encoding="utf-8")
            tap_bin.chmod(0o755)
            link = root / "usr/local/bin/gufo"
            link.parent.mkdir(parents=True)
            script = (
                'su() { bash -c "$4"; }\n'
                f'FAKEBREW="{fake_brew}" BREWGUFO="{brew_gufo}" LINK="{link}"\n'
                f"if {cond}; then echo TAKEN; else echo SKIPPED; fi\n"
            )

            def branch_taken() -> str:
                proc = subprocess.run(
                    ["bash", "-c", script], capture_output=True, text=True, check=False
                )
                return proc.stdout.strip()

            link.symlink_to(brew_gufo)
            self.assertEqual(branch_taken(), "TAKEN")
            link.unlink()
            link.symlink_to(tap_bin)
            self.assertEqual(branch_taken(), "SKIPPED")


class GufoInstallerThreadTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_rocm_merge_is_part_of_tap_acceptance_condition(self):
        # The mkdir/cp merge must sit inside the tap_pkg_install if-chain
        # so a copy failure falls back instead of reaching the ldd gate
        # with a partial library directory.
        start = self.install.index("if tap_pkg_install rocm-runtime")
        end = self.install.index("; then", start)
        condition = self.install[start:end]
        self.assertIn("tap_pkg_install gufo &&", condition)
        self.assertIn('mkdir -p "${TAP_ROOT}/gufo/current/lib"', condition)
        self.assertIn(
            'cp -a "${TAP_ROOT}/rocm-runtime/current/lib/." "${TAP_ROOT}/gufo/current/lib/"',
            condition,
        )

    def test_relative_tap_root_is_made_absolute(self):
        lines = self.install.splitlines()
        start = next(
            i
            for i, ln in enumerate(lines)
            if 'export TAP_ROOT="${TAP_ROOT:-/opt/gufo-tap}"' in ln
        )
        # The first `fi` after the export closes the relative->absolute fix.
        rel = next((i for i in range(start, len(lines)) if "!= /*" in lines[i]), None)
        if rel is None:
            block = lines[start]  # pre-fix: bare export, stays relative
        else:
            end = next(i for i in range(rel, len(lines)) if lines[i].strip() == "fi")
            block = "\n".join(lines[start : end + 1])
        with tempfile.TemporaryDirectory() as tmp:
            for given, expected in (
                ("relative/tap", f"{tmp}/relative/tap"),
                ("/abs/tap", "/abs/tap"),
            ):
                script = f'TAP_ROOT="{given}"\n{block}\nprintf \'%s\' "$TAP_ROOT"\n'
                proc = subprocess.run(
                    ["bash", "-c", script],
                    cwd=tmp,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(proc.stdout, expected)

    def test_homebrew_bootstrap_failure_is_nonfatal(self):
        # The bootstrap runs guarded (`if !`), and the brew tap/install
        # attempt is gated on the brew binary existing afterwards; a
        # bootstrap failure therefore reaches the Nix fallback.
        self.assertIn('if ! su - linuxbrew -c "NONINTERACTIVE=1', self.install)
        self.assertNotRegex(
            self.install, r"(?m)^\s+su - linuxbrew -c \"NONINTERACTIVE=1"
        )
        self.assertIn("[[ -x /home/linuxbrew/.linuxbrew/bin/brew ]] &&", self.install)


if __name__ == "__main__":
    unittest.main()
