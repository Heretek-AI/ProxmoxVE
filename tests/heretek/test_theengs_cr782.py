"""Regression tests for Theengs Gateway CodeRabbit remediation (PR #782).

Covers: ``venv.prev`` retained until bounded startup check passes
(marker written only after), next-boot start message, removal of LXC
USB Bluetooth passthrough instructions, ``systemctl restart`` recovery
command, and managed Python outside the ``ProtectHome`` home.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "theengs-gateway.sh"
INSTALL_SCRIPT = ROOT / "install" / "theengs-gateway-install.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "theengs-gateway.json"


class TheengsCr782Tests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_rollback_venv_kept_until_startup_succeeds(self):
        # The version marker and backup removal must come after the
        # bounded is-active startup loop.
        loop = self.ct.index("systemctl is-active --quiet theengs-gateway")
        marker = self.ct.index(
            'printf \'%s\\n\' "${release}" >"$HOME/.theengs-gateway"'
        )
        self.assertLess(loop, marker)
        self.assertIn("restoring previous venv", self.ct)

    def test_next_boot_message(self):
        self.assertIn("starts on the next container reboot", self.ct)
        self.assertNotIn(
            "enable it once a Bluetooth adapter is passed through", self.ct
        )

    def test_restart_command_not_enable_now(self):
        self.assertIn("systemctl restart theengs-gateway", self.ct)
        self.assertNotIn("systemctl enable --now theengs-gateway", self.ct)

    def test_managed_python_outside_protected_home(self):
        for text in (self.ct, self.install):
            self.assertIn(
                'UV_PYTHON_INSTALL_DIR="/opt/theengs-gateway/uv-python"', text
            )
        self.assertIn("ProtectHome=yes", self.install)

    def test_catalog_drops_lxc_passthrough_instructions(self):
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        text = "\n".join(note["text"] for note in catalog["notes"])
        self.assertNotIn("lxc.mount.entry", text)
        self.assertNotIn("lxc.cgroup2.devices.allow", text)
        self.assertNotIn("systemctl enable --now theengs-gateway", text)
        self.assertIn("systemctl restart theengs-gateway", text)
        self.assertIn("network namespace", text)


if __name__ == "__main__":
    unittest.main()
