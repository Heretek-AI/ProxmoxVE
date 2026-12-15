#!/usr/bin/env python3
"""Regression tests for the DMARC Report Viewer updater (PR #685 review).

Covers CodeRabbit threads on ``ct/dmarc-report-viewer.sh``:

* A failed release download must not leave the previously working
  service stopped: ``catch_errors`` enables errexit, so a bare failing
  ``fetch_and_deploy_gh_release`` exit before ``systemctl start``. The
  helper returns before changing the installed files on download
  failure, so the update must restart the unchanged service.
* The configuration backup must succeed (and match the current
  ``.env``) before the destructive ``CLEAN_INSTALL=1`` update: a
  ``cp ... || true`` failure would wipe the operator's IMAP/auth
  settings and then restore nothing (or a stale backup). The backup
  must be required before the service is even stopped.

The functional tests extract the real ``update_script``, redirect
install paths into a temp dir, stub the network/system helpers, and
drive it under ``set -Ee`` like ``catch_errors`` does.
Requires: bash, coreutils.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "dmarc-report-viewer.sh"

ENV_CONTENT = "IMAP_HOST=imap.example.test\nIMAP_USER=operator\nIMAP_PASSWORD=s3cret\n"

HARNESS_TEMPLATE = """\
#!/usr/bin/env bash
set -Ee -o pipefail
APP="DMARC Report Viewer"
msg_info() { :; }
msg_ok() { :; }
msg_error() { echo "ERROR: $*" >&2; }
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
arch_resolve() { echo "x86_64"; }
systemctl() {
  echo "systemctl $*" >> "$LOG"
  if [[ "$1" == "start" && "${STUB_START_FAIL:-0}" == "1" ]]; then return 1; fi
  return 0
}
check_for_gh_release() { return 0; }
cp() {
  # Fail the backup staging copy (source is the installed env file,
  # destination the temp backup next to the retained backup path).
  if [[ "${STUB_BACKUP_FAIL:-0}" == "1" && "$2" == *_env_backup.tmp.* ]]; then
    return 1
  fi
  # Fail the env-restore copy into the temp file (source is the
  # retained backup, destination the .dmarc-env.* staging file):
  # simulate a mid-write failure leaving a truncated destination, to
  # prove the restore is atomic and never corrupts the installed env.
  if [[ "${STUB_RESTORE_FAIL:-0}" == "1" && "$1" == *_env_backup && "$2" == *.dmarc-env.* ]]; then
    printf 'PARTIAL' > "$2"
    return 1
  fi
  command cp "$@"
}
fetch_and_deploy_gh_release() {
  echo "fetch_and_deploy $*" >> "$LOG"
  # Mirror the real helper with CLEAN_INSTALL=1: wipe the target
  # (dotfiles/environment included), then deploy the payload, which
  # contains no .env of its own.
  local target="__OPT_DIR__"
  if [[ "${STUB_FETCH_FAIL:-0}" == "1" ]]; then
    # Early failure (download): returns before touching installed files.
    return 22
  fi
  if [[ "${STUB_FETCH_FAIL:-0}" == "2" ]]; then
    # Late failure: the target was already wiped, the payload copy
    # failed (helper returns 252) — no binary is left behind.
    find "$target" -mindepth 1 -delete
    return 252
  fi
  find "$target" -mindepth 1 -delete
  printf '#!/bin/sh\\necho new-binary\\n' > "$target/dmarc-report-viewer"
  chmod +x "$target/dmarc-report-viewer"
  return 0
}
__UPDATE_SCRIPT__
( update_script )
echo "exit:$?" >> "$LOG"
"""


def _extract_update_script(source: str) -> str:
    lines = source.splitlines(keepends=True)
    start = next(
        i for i, line in enumerate(lines) if line.startswith("function update_script()")
    )
    end = next(i for i in range(start + 1, len(lines)) if lines[i].rstrip() == "}")
    return "".join(lines[start : end + 1])


class DmarcUpdateFlowTest(unittest.TestCase):
    """Drive the real update_script with stubbed network/system helpers."""

    def setUp(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="dmarc-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

        self.opt_dir = self.tmp / "opt" / "dmarc-report-viewer"
        self.opt_dir.mkdir(parents=True)
        self.env_file = self.opt_dir / "dmarc-report-viewer.env"
        self.env_file.write_text(ENV_CONTENT, encoding="utf-8")
        binary = self.opt_dir / "dmarc-report-viewer"
        binary.write_text("#!/bin/sh\necho old-binary\n", encoding="utf-8")
        binary.chmod(0o755)

        self.backup_file = self.tmp / "opt" / "dmarc-report-viewer_env_backup"

        unit = self.tmp / "systemd" / "dmarc-report-viewer.service"
        unit.parent.mkdir(parents=True)
        unit.write_text("[Service]\n", encoding="utf-8")

        self.log = self.tmp / "calls.log"

        source = CT_SCRIPT.read_text(encoding="utf-8")
        update_script = _extract_update_script(source)
        update_script = update_script.replace(
            "/etc/systemd/system/dmarc-report-viewer.service", str(unit)
        )
        update_script = update_script.replace(
            "/opt/dmarc-report-viewer", str(self.opt_dir)
        )
        harness = HARNESS_TEMPLATE.replace("__OPT_DIR__", str(self.opt_dir)).replace(
            "__UPDATE_SCRIPT__", update_script
        )
        self.harness = self.tmp / "harness.sh"
        self.harness.write_text(harness, encoding="utf-8")

    def _run_update(self, **stub_env: str) -> tuple[int, list[str], str]:
        self.log.write_text("", encoding="utf-8")
        env = dict(os.environ)
        env.update({"LOG": str(self.log)})
        env.update(stub_env)
        proc = subprocess.run(
            ["bash", str(self.harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
            check=False,
        )
        lines = (
            self.log.read_text(encoding="utf-8").splitlines()
            if self.log.exists()
            else []
        )
        exit_lines = [line for line in lines if line.startswith("exit:")]
        rc = int(exit_lines[-1].split(":", 1)[1]) if exit_lines else proc.returncode
        return rc, lines, proc.stderr

    def test_fetch_failure_restarts_service_and_preserves_config(self) -> None:
        rc, lines, _err = self._run_update(STUB_FETCH_FAIL="1")
        self.assertNotEqual(rc, 0, f"update must fail: {lines}")
        self.assertIn("systemctl stop dmarc-report-viewer", lines)
        # The unchanged previous service must be restarted, not left stopped.
        self.assertLess(
            lines.index("systemctl stop dmarc-report-viewer"),
            lines.index("systemctl start dmarc-report-viewer"),
        )
        self.assertEqual(self.env_file.read_text(encoding="utf-8"), ENV_CONTENT)
        self.assertTrue((self.opt_dir / "dmarc-report-viewer").exists())

    def test_backup_failure_aborts_before_stop_and_fetch(self) -> None:
        rc, lines, _err = self._run_update(STUB_BACKUP_FAIL="1")
        self.assertNotEqual(rc, 0, f"update must fail: {lines}")
        # No destructive step may run without a verified backup.
        self.assertNotIn("systemctl stop dmarc-report-viewer", lines)
        self.assertFalse(any(line.startswith("fetch_and_deploy") for line in lines))
        self.assertEqual(self.env_file.read_text(encoding="utf-8"), ENV_CONTENT)
        self.assertFalse(self.backup_file.exists())

    def test_successful_update_restores_config(self) -> None:
        rc, lines, _err = self._run_update()
        self.assertEqual(rc, 0, f"log={lines}")
        self.assertLess(
            lines.index("systemctl stop dmarc-report-viewer"),
            lines.index("systemctl start dmarc-report-viewer"),
        )
        self.assertEqual(self.env_file.read_text(encoding="utf-8"), ENV_CONTENT)
        self.assertFalse(self.backup_file.exists())

    def test_pending_backup_with_missing_env_is_restored_not_deleted(self) -> None:
        # PR #685: a backup retained by an earlier failed restore is
        # the only copy of the config (installed env missing). The
        # next update must restore it (never rm it as a failed new
        # backup attempt) and then proceed with a fresh backup cycle.
        self.env_file.unlink()
        self.backup_file.write_text(ENV_CONTENT, encoding="utf-8")
        rc, lines, _err = self._run_update()
        self.assertEqual(rc, 0, f"log={lines}")
        self.assertEqual(self.env_file.read_text(encoding="utf-8"), ENV_CONTENT)
        self.assertFalse(self.backup_file.exists())

    def test_unrestorable_pending_backup_aborts_and_is_kept(self) -> None:
        # PR #685: retained backup exists but cannot be verified
        # against the installed env (restore copy fails mid-write):
        # abort BEFORE stopping the service, keep the retained backup
        # byte-identical, and leave the installed env untouched.
        self.env_file.write_text("IMAP_HOST=other\n", encoding="utf-8")
        self.backup_file.write_text(ENV_CONTENT, encoding="utf-8")
        rc, lines, err = self._run_update(STUB_RESTORE_FAIL="1")
        self.assertNotEqual(rc, 0, f"update must fail: {lines}")
        self.assertIn("could not be restored", err)
        self.assertNotIn("systemctl stop dmarc-report-viewer", lines)
        self.assertEqual(self.backup_file.read_text(encoding="utf-8"), ENV_CONTENT)
        self.assertEqual(self.env_file.read_text(encoding="utf-8"), "IMAP_HOST=other\n")

    def test_pending_backup_differing_from_env_aborts_and_preserves_both(
        self,
    ) -> None:
        # PR #685 round 3: a backup retained by an earlier failed
        # update holds config A; the operator has since edited the
        # installed env to B. Pending recovery must NOT silently
        # replace B with A — it aborts before stopping anything and
        # preserves both copies for manual reconciliation.
        edited = ENV_CONTENT + "IMAP_PORT=995\n"
        self.env_file.write_text(edited, encoding="utf-8")
        self.backup_file.write_text(ENV_CONTENT, encoding="utf-8")
        rc, lines, err = self._run_update()
        self.assertNotEqual(rc, 0, f"update must fail: {lines}")
        self.assertIn("differs from retained backup", err)
        self.assertIn("both copies preserved", err)
        self.assertNotIn("systemctl stop dmarc-report-viewer", lines)
        self.assertFalse(any(line.startswith("fetch_and_deploy") for line in lines))
        self.assertEqual(self.env_file.read_text(encoding="utf-8"), edited)
        self.assertEqual(self.backup_file.read_text(encoding="utf-8"), ENV_CONTENT)

    def test_late_fetch_failure_restores_env_but_never_starts_without_binary(
        self,
    ) -> None:
        # PR #685: the helper wiped the target then failed its copy
        # (returns 252, no binary left). The fallback must verify the
        # env restore (atomic temp+rename, mode 0600), notice the
        # missing binary, report operator action, and NOT start the
        # service or claim the previous version remains.
        rc, lines, err = self._run_update(STUB_FETCH_FAIL="2")
        self.assertNotEqual(rc, 0, f"update must fail: {lines}")
        self.assertIn("operator action required", err)
        self.assertIn("binary is missing", err)
        self.assertNotIn("systemctl start dmarc-report-viewer", lines)
        self.assertEqual(self.env_file.read_text(encoding="utf-8"), ENV_CONTENT)
        self.assertEqual(self.env_file.stat().st_mode & 0o777, 0o600)
        self.assertTrue(self.backup_file.exists())

    def test_restore_copy_failure_leaves_no_truncated_env_and_no_start(
        self,
    ) -> None:
        # PR #685: a restore copy that fails mid-write must not leave
        # a truncated installed env behind (the old in-place
        # `cp ... || true` did). The temp+rename restore keeps the
        # installed file absent/untouched, keeps the backup, refuses
        # to start, and says operator action is required.
        rc, lines, err = self._run_update(STUB_FETCH_FAIL="2", STUB_RESTORE_FAIL="1")
        self.assertNotEqual(rc, 0, f"update must fail: {lines}")
        self.assertIn("operator action required", err)
        self.assertNotIn("systemctl start dmarc-report-viewer", lines)
        self.assertFalse(self.env_file.exists())
        self.assertEqual(self.backup_file.read_text(encoding="utf-8"), ENV_CONTENT)

    def test_start_failure_during_recovery_reports_operator_action(self) -> None:
        # PR #685: env restored and binary present, but `systemctl
        # start` itself fails — recovery must be reported as needing
        # operator action, not as "service restarted".
        rc, lines, err = self._run_update(STUB_FETCH_FAIL="1", STUB_START_FAIL="1")
        self.assertNotEqual(rc, 0, f"update must fail: {lines}")
        self.assertIn("operator action required", err)
        self.assertNotIn("service restarted (check", err)
        self.assertEqual(self.env_file.read_text(encoding="utf-8"), ENV_CONTENT)


if __name__ == "__main__":
    unittest.main()
