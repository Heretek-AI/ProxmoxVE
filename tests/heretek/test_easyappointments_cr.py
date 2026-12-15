#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #758 (Easy!Appointments).

1. ct/easyappointments.sh update_script probed the users table with
   `mariadb ... | grep -qx '1'` in an if-condition: a failed probe
   (database unreachable) was indistinguishable from "table absent",
   so the updater skipped `console migrate`, printed the setup-wizard
   hint and reported "Updated successfully!" with new files deployed
   on an unmigrated database. The probe's exit status and output must
   be handled separately: probe failure exits 1 after restarting
   Apache; only a clean "0" output earns the wizard hint.
2. install/easyappointments-install.sh omitted the Heretek installer
   bootstrap header (COMMUNITY_SCRIPTS_URL default before the guest
   FUNCTIONS_FILE_PATH source; host core loads must NOT be copied into
   the guest script).
3. setup_php starts Apache before the app vhost is written, and the
   old `if ! is-active; then start; fi` then skipped activation: the
   running server kept the default vhost and the printed URL never
   served the wizard. The installer must restart Apache after a2ensite.
"""

from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "easyappointments.sh"
INSTALL_PATH = REPO_ROOT / "install" / "easyappointments-install.sh"


def extract_update_script(text: str) -> str:
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start)
    return text[start:end]


class EasyAppointmentsCrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.update = extract_update_script(cls.ct)

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            header,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        # Host-side core build functions must not be sourced in the guest.
        self.assertNotIn("core/build.func", self.install)

    def test_apache_restarted_after_vhost_written(self):
        ensite = self.install.index("a2ensite easyappointments.conf")
        restart = self.install.index("systemctl restart apache2")
        self.assertLess(ensite, restart)
        # The old skip-if-active start must not gate activation.
        self.assertNotRegex(
            self.install,
            r"if ! systemctl is-active --quiet apache2; then\s*\n\s*\$STD systemctl start apache2",
        )

    def test_failed_probe_is_not_the_wizard_branch(self):
        # The probe result is captured with its exit status, and a
        # non-zero probe status aborts the update (service restarted,
        # non-zero exit) before any success reporting.
        self.assertIn("ea_probe_rc", self.update)
        self.assertIn("${ea_probe_rc}", self.update)
        probe_fail = self.update.index("Database probe failed")
        self.assertIn("exit 1", self.update[probe_fail : probe_fail + 400])
        # The old conflated condition (probe piped into grep) is gone.
        self.assertNotIn("grep -qx '1'", self.update)

    def test_probe_outcome_drives_only_two_branches(self):
        # Success path: probe output "1" -> migrate (failure also aborts).
        self.assertIn('ea_probe_output}" == "1"', self.update)
        self.assertIn("console migrate", self.update)
        # Wizard hint is reachable only from a clean probe with no table,
        # i.e. after the probe-failure abort above it in the function.
        wizard_at = self.update.index("Setup wizard not completed yet")
        probe_fail_at = self.update.index("Database probe failed")
        self.assertLess(probe_fail_at, wizard_at)

    def test_scripts_are_syntactically_valid(self):
        for p in (CT_PATH, INSTALL_PATH):
            r = subprocess.run(["bash", "-n", str(p)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{p}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
