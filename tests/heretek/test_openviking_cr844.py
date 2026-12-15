#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #844 (OpenViking).

Threads covered:
- Fallback version probe in the updater must run as the ``openviking``
  service user, not root (service-owned executable).
- A failed ``systemctl start`` after an update must roll back instead
  of dying on the ERR trap with the new package installed.
- Privileged VERSION state must live in a root-owned directory
  (``/etc/openviking``), not the service-owned ``/var/lib/openviking``
  where a symlink plant would redirect root's write.
- The documented validation command must use the absolute
  ``openviking-server`` path (HOME does not extend PATH).
- ``ov.conf`` must be root:openviking mode 0640 so the service user
  (the systemd ``User=``) can read its own configuration, including
  repairing installs that shipped mode 0600.
"""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL = REPO_ROOT / "install" / "openviking-install.sh"
CT = REPO_ROOT / "ct" / "openviking.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "openviking.json"


class OpenvikingCr844Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        cls.notes = "\n".join(n["text"] for n in cls.catalog["notes"])

    def test_fallback_version_probe_runs_as_service_user(self) -> None:
        self.assertIn(
            'CURRENT="$(runuser -u openviking -- env HOME=/var/lib/openviking "$OV_BIN" --version',
            self.ct,
        )
        self.assertIsNone(re.search(r'CURRENT="\$\("\$OV_BIN"', self.ct))

    def test_failed_start_after_update_rolls_back(self) -> None:
        start = self.ct.index("systemctl start openviking")
        ok = self.ct.index('msg_ok "Started OpenViking Service"', start)
        segment = self.ct[start:ok]
        self.assertIn("if ! systemctl start openviking; then", self.ct)
        self.assertIn("ov_rollback", segment)
        self.assertIn("exit 1", segment)

    def test_version_state_in_root_owned_dir(self) -> None:
        for text in (self.install, self.ct):
            self.assertNotIn("/var/lib/openviking/VERSION", text)
            self.assertIn("/etc/openviking/VERSION", text)
        self.assertIn(
            'install -d -o root -g openviking -m 0750 "$CONFIG_DIR"', self.install
        )
        self.assertIn('chown root:openviking "${OV_VERSION_FILE}"', self.install)
        self.assertIn('chown root:openviking "$OV_VERSION_FILE"', self.ct)
        self.assertIn('chmod 0640 "$OV_VERSION_FILE"', self.ct)
        self.assertNotIn(
            'chown openviking:openviking "${APP_DIR}/VERSION"', self.install
        )
        self.assertNotIn('chown openviking:openviking "$OV_VERSION_FILE"', self.ct)

    def test_doctor_command_absolute_path(self) -> None:
        self.assertIn(
            "/var/lib/openviking/.local/bin/openviking-server doctor", self.notes
        )
        self.assertNotIn(
            "OPENVIKING_CONFIG_FILE=/etc/openviking/ov.conf openviking-server doctor",
            self.notes,
        )

    def test_ov_conf_mode_0640_root_openviking(self) -> None:
        self.assertIn(
            'chown root:openviking "$CONFIG_TMP"\n  chmod 0640 "$CONFIG_TMP"',
            self.install,
        )
        self.assertIn("(mode 0640, root_api_key inside)", self.install)
        # Existing installs shipped 0600 are repaired on reinstall.
        self.assertIn('chown root:openviking "$CONFIG_FILE"', self.install)
        self.assertIn('chmod 0640 "$CONFIG_FILE"', self.install)
        self.assertIn("(mode 0640)", self.ct)
        self.assertNotIn("0600", json.dumps(self.catalog))

    def test_scripts_syntax_and_json(self) -> None:
        for script in (INSTALL, CT):
            result = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
