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
systemctl() { echo "systemctl $*" >> "$LOG"; return 0; }
check_for_gh_release() { return 0; }
cp() {
  if [[ "${STUB_BACKUP_FAIL:-0}" == "1" && "$2" == *_env_backup ]]; then
    return 1
  fi
  command cp "$@"
}
fetch_and_deploy_gh_release() {
  echo "fetch_and_deploy $*" >> "$LOG"
  if [[ "${STUB_FETCH_FAIL:-0}" == "1" ]]; then return 22; fi
  # Mirror the real helper with CLEAN_INSTALL=1: wipe the target
  # (dotfiles/environment included), then deploy the payload, which
  # contains no .env of its own.
  local target="__OPT_DIR__"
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

    def _run_update(self, **stub_env: str) -> tuple[int, list[str]]:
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
        return rc, lines

    def test_fetch_failure_restarts_service_and_preserves_config(self) -> None:
        rc, lines = self._run_update(STUB_FETCH_FAIL="1")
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
        rc, lines = self._run_update(STUB_BACKUP_FAIL="1")
        self.assertNotEqual(rc, 0, f"update must fail: {lines}")
        # No destructive step may run without a verified backup.
        self.assertNotIn("systemctl stop dmarc-report-viewer", lines)
        self.assertFalse(any(line.startswith("fetch_and_deploy") for line in lines))
        self.assertEqual(self.env_file.read_text(encoding="utf-8"), ENV_CONTENT)
        self.assertFalse(self.backup_file.exists())

    def test_successful_update_restores_config(self) -> None:
        rc, lines = self._run_update()
        self.assertEqual(rc, 0, f"log={lines}")
        self.assertLess(
            lines.index("systemctl stop dmarc-report-viewer"),
            lines.index("systemctl start dmarc-report-viewer"),
        )
        self.assertEqual(self.env_file.read_text(encoding="utf-8"), ENV_CONTENT)
        self.assertFalse(self.backup_file.exists())


if __name__ == "__main__":
    unittest.main()
