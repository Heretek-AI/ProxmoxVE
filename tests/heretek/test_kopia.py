#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #723 (Kopia).

1. update_script stops kopia before fetch_and_deploy_gh_release. If the
   download/deploy fails, set -E (catch_errors) exits before the success-path
   restart, leaving a previously running service stopped; a retry then
   re-detects was_active=0 and a successful retry also leaves it stopped.
   Fix: on failure, restart the (still intact) old binary when the service
   was active, keep intentionally inactive services stopped, and preserve
   was_active=1 across a retry (state file) when even the restore start
   fails, clearing it once the service is confirmed running again.
2. frontend/public/json/kopia.json os must be the editor's canonical
   "Debian" (OperatingSystems.name), not lowercase "debian".
3. The repository password is persisted separately in
   repository.config.kopia-password, not inside repository.config.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "kopia.json"
CT_PATH = REPO_ROOT / "ct" / "kopia.sh"

FAKE_SYSTEMCTL = """#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
case "$1" in
  is-active)
    if [ "$(cat "$FAKE_STATE_DIR/active" 2>/dev/null)" = "1" ]; then exit 0; fi
    exit 3
    ;;
  stop)
    printf '0\\n' > "$FAKE_STATE_DIR/active"
    exit 0
    ;;
  start)
    if [ "${FAKE_START_FAIL:-0}" = "1" ]; then
      echo "Failed to start kopia.service: simulated failure" >&2
      exit 1
    fi
    printf '1\\n' > "$FAKE_STATE_DIR/active"
    exit 0
    ;;
esac
exit 0
"""

DRIVER_PREAMBLE = """#!/usr/bin/env bash
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO $*"; }
msg_ok() { echo "OK $*"; }
msg_error() { echo "ERROR $*" >&2; }
check_for_gh_release() { return "${FAKE_CHECK_RC:-0}"; }
arch_resolve() { echo x64; }
fetch_and_deploy_gh_release() {
  if [ "${FAKE_FETCH_FAIL:-0}" = "1" ]; then
    echo "curl: (22) simulated download failure" >&2
    return 22
  fi
  printf 'new kopia binary\\n' > "$FAKE_KOPIA_BIN"
  return 0
}
"""


def extract_update_script(ct_text: str) -> str:
    start = ct_text.index("function update_script() {")
    end = ct_text.index("\n}\n", start) + len("\n}\n")
    return ct_text[start:end]


class KopiaMetadataTests(unittest.TestCase):
    def test_os_is_canonical_debian(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertEqual(data["install_methods"][0]["resources"]["os"], "Debian")

    def test_password_note_names_kopia_password_file(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn(
            "/home/kopia/.config/kopia/repository.config.kopia-password", notes
        )
        self.assertNotIn(
            "persists it in /home/kopia/.config/kopia/repository.config.", notes
        )


class KopiaUpdateBehaviorTests(unittest.TestCase):
    """Run the extracted update_script against fake systemctl/fetch stubs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        self.state_dir = root / "state"
        self.state_dir.mkdir()
        (self.state_dir / "active").write_text("1\n", encoding="utf-8")
        self.opt_dir = root / "opt" / "kopia"
        self.opt_dir.mkdir(parents=True)
        self.binary = self.opt_dir / "kopia"
        self.binary.write_text("old kopia binary\n", encoding="utf-8")
        self.binary.chmod(0o755)
        self.lib_dir = root / "var-lib-kopia"
        self.log = root / "systemctl.log"
        self.log.write_text("", encoding="utf-8")

        systemctl = self.bin_dir / "systemctl"
        systemctl.write_text(FAKE_SYSTEMCTL, encoding="utf-8")
        systemctl.chmod(systemctl.stat().st_mode | stat.S_IEXEC)

        func = extract_update_script(CT_PATH.read_text(encoding="utf-8"))
        func = func.replace("/opt/kopia", str(self.opt_dir))
        func = func.replace("/var/lib/kopia", str(self.lib_dir))
        self.driver = root / "driver.sh"
        self.driver.write_text(
            DRIVER_PREAMBLE + func + "\nupdate_script\n", encoding="utf-8"
        )

    def run_update(self, **env_extra):
        env = {
            **os.environ,
            "PATH": f"{self.bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
            "FAKE_LOG": str(self.log),
            "FAKE_STATE_DIR": str(self.state_dir),
            "FAKE_KOPIA_BIN": str(self.binary),
            **env_extra,
        }
        driver_argv = ["bash", "-e", str(self.driver)]
        return subprocess.run(
            driver_argv, env=env, capture_output=True, text=True, timeout=30
        )

    def _active_flag(self):
        return self.state_dir / "active"

    def set_active(self, value):
        self._active_flag().write_text(f"{value}\n", encoding="utf-8")

    def is_active(self):
        return self._active_flag().read_text(encoding="utf-8").strip() == "1"

    def systemctl_log(self):
        return self.log.read_text(encoding="utf-8")

    def state_file(self):
        return self.lib_dir / "update-was-active"

    def test_failed_update_restarts_previously_active_service(self):
        self.set_active(1)
        result = self.run_update(FAKE_FETCH_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.is_active(), "old binary must be restarted on failure")
        self.assertIn("systemctl start kopia", self.systemctl_log())
        self.assertEqual(self.binary.read_text(encoding="utf-8"), "old kopia binary\n")
        self.assertFalse(self.state_file().exists(), "restore clears preserved state")

    def test_was_active_preserved_across_retry_when_restore_start_fails(self):
        self.set_active(1)
        first = self.run_update(FAKE_FETCH_FAIL="1", FAKE_START_FAIL="1")
        self.assertNotEqual(first.returncode, 0)
        self.assertFalse(self.is_active())
        self.assertEqual(self.state_file().read_text(encoding="utf-8").strip(), "1")

        retry = self.run_update(FAKE_FETCH_FAIL="0", FAKE_START_FAIL="0")
        self.assertEqual(retry.returncode, 0, retry.stderr)
        self.assertTrue(
            self.is_active(),
            "retry must restore the original active state, not re-detect inactive",
        )
        self.assertEqual(self.binary.read_text(encoding="utf-8"), "new kopia binary\n")
        self.assertFalse(self.state_file().exists())

    def test_failed_update_leaves_intentionally_inactive_service_stopped(self):
        self.set_active(0)
        result = self.run_update(FAKE_FETCH_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.is_active())
        self.assertNotIn("systemctl start kopia", self.systemctl_log())

    def test_successful_update_leaves_intentionally_inactive_service_stopped(self):
        self.set_active(0)
        result = self.run_update(FAKE_FETCH_FAIL="0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.is_active())
        self.assertNotIn("systemctl start kopia", self.systemctl_log())

    def test_successful_update_restarts_previously_active_service(self):
        self.set_active(1)
        result = self.run_update(FAKE_FETCH_FAIL="0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.is_active())
        self.assertIn("systemctl start kopia", self.systemctl_log())
        self.assertFalse(self.state_file().exists())

    def test_deploy_then_failed_start_preserves_state_for_retry(self):
        # fetch_and_deploy succeeds (version marker advances) but the new
        # binary fails to start: the preserved was_active state must
        # survive so a retry can recover instead of no-oping on "no update".
        self.set_active(1)
        first = self.run_update(FAKE_FETCH_FAIL="0", FAKE_START_FAIL="1")
        self.assertNotEqual(first.returncode, 0)
        self.assertFalse(self.is_active())
        self.assertEqual(self.state_file().read_text(encoding="utf-8").strip(), "1")

        retry = self.run_update(FAKE_CHECK_RC="1", FAKE_START_FAIL="0")
        self.assertEqual(retry.returncode, 0, retry.stderr)
        self.assertTrue(self.is_active(), "retry must start the deployed binary")
        self.assertFalse(self.state_file().exists())

    def test_release_check_errors_other_than_no_update_propagate(self):
        # check_for_gh_release returns 6 on e.g. DNS failure. Neither the
        # update branch (0) nor the no-update recovery branch (1) handled
        # it, so the bare exit reported success. Any other code must exit
        # nonzero (with its own code) and touch nothing.
        self.set_active(1)
        for code in ("6", "22"):
            with self.subTest(code=code):
                result = self.run_update(FAKE_CHECK_RC=code)
                self.assertEqual(
                    result.returncode,
                    int(code),
                    result.stdout + result.stderr,
                )
                self.assertIn("Release check", result.stdout + result.stderr)
                self.assertTrue(self.is_active())
                self.assertEqual(
                    self.binary.read_text(encoding="utf-8"), "old kopia binary\n"
                )
                self.assertNotIn("fetch", self.systemctl_log())

    def test_no_update_without_preserved_state_stays_stopped(self):
        self.set_active(0)
        result = self.run_update(FAKE_CHECK_RC="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.is_active())
        self.assertNotIn("systemctl start kopia", self.systemctl_log())


if __name__ == "__main__":
    unittest.main()
