#!/usr/bin/env python3
"""Regression tests for Freenet CodeRabbit remediation (PR #772).

Covers: rollback running exactly once after a failed start (the EXIT
trap owns recovery; the failed-start path only exits nonzero), bounded
startup validation of the new binary before the rollback backup is
committed (Type=simple start returns before the binary initializes),
and freenet-rollback keeping its backup + pointer when a restore
fails so the rollback can be rerun after the write problem is fixed
(the extracted rollback script is executed in a sandbox).
"""

from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "freenet.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "freenet-install.sh"


def _rollback_script(install_text: str) -> str:
    start = install_text.index("cat <<'EOF' >/usr/local/bin/freenet-rollback\n")
    body_start = install_text.index("\n", start) + 1
    body_end = install_text.index("\nEOF\n", body_start)
    return install_text[body_start:body_end] + "\n"


def _run_rollback(install_text: str, *, restore_fails: bool) -> dict:
    script = _rollback_script(install_text)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        home = root / "home"
        home.mkdir()
        bindir = root / "bin"
        bindir.mkdir()
        fakebin = root / "fakebin"
        fakebin.mkdir()
        stub = fakebin / "systemctl"
        stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        stub.chmod(0o755)

        deploy_tmp = root / "deploy-tmp"
        backup = deploy_tmp / "backup"
        backup.mkdir(parents=True)
        (backup / "freenet").write_text("old-binary\n", encoding="utf-8")
        (backup / ".credential").write_text("old-version\n", encoding="utf-8")
        (home / ".freenet-backup-dir").write_text(f"{deploy_tmp}\n", encoding="utf-8")
        (home / ".freenet").write_text("new-version\n", encoding="utf-8")

        if restore_fails:
            # A regular file where the bin directory should be: every
            # restore copy fails with ENOTDIR, like /usr/local/bin
            # becoming unwritable while the backup stays writable.
            blocker = root / "blocker"
            blocker.write_text("not a dir\n", encoding="utf-8")
            target = blocker / "freenet"
        else:
            target = bindir / "freenet"
            target.write_text("new-binary\n", encoding="utf-8")

        script = script.replace("/usr/local/bin/freenet", str(target))
        script_path = root / "freenet-rollback"
        script_path.write_text(script, encoding="utf-8")
        script_path.chmod(0o755)

        env = dict(os.environ)
        env["HOME"] = str(home)
        env["PATH"] = f"{fakebin}:{env['PATH']}"
        result = subprocess.run(
            [str(script_path), str(deploy_tmp)],
            capture_output=True,
            text=True,
            timeout=30,
            env=env,
        )
        return {
            "returncode": result.returncode,
            "stderr": result.stderr,
            "backup_kept": (backup / "freenet").is_file(),
            "pointer_kept": (home / ".freenet-backup-dir").is_file(),
            "tmp_kept": deploy_tmp.is_dir(),
            "target": target.read_text(encoding="utf-8") if target.is_file() else None,
            "marker": (home / ".freenet").read_text(encoding="utf-8")
            if (home / ".freenet").is_file()
            else None,
        }


class FreenetCr772Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    # --- rollback exactly once ------------------------------------------
    def test_failed_start_path_defers_to_exit_trap(self) -> None:
        start = self.ct.index('msg_info "Starting Service"')
        commit = self.ct.index("freenet-rollback --commit", start)
        path = self.ct[start:commit]
        # No explicit rollback on the failed-start path: the EXIT trap
        # (restart_on_failure) performs recovery exactly once.
        self.assertNotIn("fail_with_rollback\n", path)
        self.assertIn("exit 1", path)

    def test_trap_still_rolls_back_once(self) -> None:
        trap = self.ct[self.ct.index("restart_on_failure() {") :]
        trap = trap[: trap.index('msg_info "Stopping Service"')]
        self.assertIn("fail_with_rollback", trap)
        self.assertIn("service_stopped", trap)

    # --- validate startup before commit ----------------------------------
    def test_startup_validated_before_commit(self) -> None:
        start = self.ct.index('msg_info "Starting Service"')
        commit = self.ct.index("freenet-rollback --commit", start)
        # Bounded validation (dashboard probe) sits between the start
        # attempt and the commit that deletes the previous binary.
        validate = self.ct.index("7509", start)
        self.assertLess(validate, commit)
        self.assertIn("SECONDS + 120", self.ct[start:commit])
        self.assertIn("is-active", self.ct[start:commit])

    # --- rollback keeps backup on failure --------------------------------
    def test_successful_rollback_cleans_up(self) -> None:
        result = _run_rollback(self.install, restore_fails=False)
        self.assertEqual(result["returncode"], 0, result["stderr"])
        self.assertEqual(result["target"], "old-binary\n")
        self.assertEqual(result["marker"], "old-version\n")
        self.assertFalse(result["tmp_kept"])
        self.assertFalse(result["pointer_kept"])

    def test_failed_rollback_message_includes_manual_restart(self) -> None:
        # freenet-rollback stops and restores but never restarts the
        # service, so the manual-recovery message must tell the
        # operator to start freenet - only after the rerun rollback
        # succeeds. The automatic path's own `systemctl start` does
        # not cover the manual rerun, so the instruction must be in
        # the message itself.
        fail = self.ct.index("fail_with_rollback() {")
        block = self.ct[fail : self.ct.index("restart_on_failure()", fail)]
        msg_line = next(
            ln for ln in block.splitlines() if "Rollback restore failed" in ln
        )
        self.assertIn("systemctl start freenet", msg_line)
        self.assertLess(
            msg_line.index("after fixing the write problem"),
            msg_line.index("systemctl start freenet"),
        )
        self.assertIn("only after that rollback succeeds", msg_line)

    def test_failed_rollback_keeps_backup_for_retry(self) -> None:
        result = _run_rollback(self.install, restore_fails=True)
        self.assertNotEqual(result["returncode"], 0)
        # The backup and its pointer survive so freenet-rollback can
        # be rerun once the write problem is fixed.
        self.assertTrue(result["backup_kept"])
        self.assertTrue(result["tmp_kept"])
        self.assertTrue(result["pointer_kept"])


if __name__ == "__main__":
    unittest.main()
