#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #794 (duplistatus).

Static contract tests: the update path runs only inside an LXC.
Each assertion fails on the pre-fix tree:
- the preparation restore must keep the attempt snapshot so a later
  abort can still restore it; the snapshot is retired at commit;
- abort_update must stop both units before restoring/swapping;
- the update must wait for readiness (web /api/health + cron /health
  on 9667) before writing the version marker / dropping the old
  runtime, aborting on timeout;
- the installer must rotate the upstream-seeded published admin
  password to a per-install credential (mode-600 file) instead of
  leaving Duplistatus09 valid on the network listener; the catalogue
  must not publish it as the default credential.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "duplistatus.sh"
INSTALLER = REPO_ROOT / "install" / "duplistatus-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "duplistatus.json"


class TestDuplistatusCrRemediation(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text()
        cls.installer = INSTALLER.read_text()
        cls.catalog = json.loads(CATALOG.read_text())

    def test_snapshot_kept_until_commit(self) -> None:
        self.assertRegex(self.ct, r"restore_checked_backup keep")
        # Snapshot retired at commit, after readiness succeeds (the
        # failed-snapshot path also removes its partial store, earlier).
        self.assertRegex(self.ct, r'rm -rf "\$\{update_backup_dir\}"')
        retire = self.ct.index(
            'rm -rf "${update_backup_dir}"', self.ct.index("Verified ${APP} readiness")
        )
        self.assertLess(self.ct.index("restore_checked_backup keep"), retire)

    def test_abort_stops_both_units_first(self) -> None:
        abort = self.ct.split("abort_update() {", 1)[1].split("\n    }", 1)[0]
        self.assertLess(
            abort.index("systemctl stop duplistatus-cron"),
            abort.index("restore_version_file"),
        )
        self.assertLess(
            abort.index("systemctl stop duplistatus ||"),
            abort.index("restore_version_file"),
        )

    def test_readiness_wait_before_commit(self) -> None:
        self.assertIn("http://127.0.0.1:9666/api/health", self.ct)
        self.assertIn("http://127.0.0.1:9667/health", self.ct)
        readiness = self.ct.index("Waiting for ${APP} readiness")
        commit = self.ct.index("printf '%s\\n' \"$new_version\"")
        self.assertLess(readiness, commit)
        self.assertRegex(
            self.ct, r"did not become ready within 30s[\s\S]{0,120}abort_update"
        )

    def test_readiness_curls_are_bounded(self) -> None:
        # An unbounded curl in the readiness loop could hang past
        # the 30s deadline and commit after the old runtime is gone.
        self.assertIn("--max-time 2 http://127.0.0.1:9666/api/health", self.ct)
        self.assertIn("--max-time 2 http://127.0.0.1:9667/health", self.ct)

    def test_installer_rotates_seeded_default_password(self) -> None:
        self.assertIn("Duplistatus09", self.installer)  # used only to detect/rotate
        self.assertRegex(self.installer, r"compareSync\(\"Duplistatus09\"")
        self.assertRegex(self.installer, r"DUPLISTATUS_ADMIN_PASSWORD=.*openssl rand")
        self.assertIn("/root/duplistatus-credentials.txt", self.installer)
        self.assertRegex(self.installer, r"chmod 600 .*DUPLISTATUS_CREDENTIALS_FILE")
        # Catalog must not advertise the published password.
        self.assertIsNone(self.catalog["default_credentials"]["password"])
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertNotIn("admin / Duplistatus09", notes)


if __name__ == "__main__":
    unittest.main()
