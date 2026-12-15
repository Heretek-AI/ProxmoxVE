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
        # bounded is-active startup loop. Pin the *post-start* loop:
        # the first is-active match is the pre-stop was_active check,
        # so index again after the "Starting Service" block.
        first = self.ct.index("systemctl is-active --quiet theengs-gateway")
        loop = self.ct.index("systemctl is-active --quiet theengs-gateway", first + 1)
        self.assertGreater(loop, self.ct.index("Starting Service"))
        marker = self.ct.index(
            'printf \'%s\\n\' "${release}" >"$HOME/.theengs-gateway"'
        )
        self.assertLess(loop, marker)
        # The failed-start branch specifically must restore the
        # previous venv (not just any earlier "restoring" branch).
        failed = self.ct.index("failed to start - restoring previous venv")
        self.assertLess(loop, failed)
        self.assertLess(failed, marker)
        rollback = self.ct[failed : failed + 600]
        self.assertIn("rm -rf /opt/theengs-gateway/venv", rollback)
        self.assertIn(
            "mv /opt/theengs-gateway/venv.prev /opt/theengs-gateway/venv",
            rollback,
        )
        self.assertIn("systemctl start theengs-gateway", rollback)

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

    def test_catalog_vm_fix_installs_unit_before_restart(self):
        # The VM restart must not assume a unit the LXC installer never
        # creates on a VM: install instructions precede the restart.
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        text = "\n".join(note["text"] for note in catalog["notes"])
        self.assertIn("no VM installer", text)
        self.assertIn("first install TheengsGateway on the VM itself", text)
        install_at = text.index("first install TheengsGateway on the VM itself")
        restart_at = text.index("systemctl restart theengs-gateway", install_at)
        self.assertLess(install_at, restart_at)


if __name__ == "__main__":
    unittest.main()
