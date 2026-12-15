#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #730 (FOSSBilling).

1. Update availability: a failed release download must not leave Apache
   stopped. The deploy helper downloads/unpacks before it wipes the
   target, so the update flow backs up first, guards the deploy, and on
   failure restores the backup, restarts Apache and exits non-zero.
2. Operator content preservation: installed themes live in themes/<name>
   and extensions in modules/<name>; neither tree was in the backup, so
   CLEAN_INSTALL=1 deleted them. CLEAN_INSTALL_KEEP="themes modules"
   moves both trees aside for the wipe (the engine then overlays the
   release's shipped trees, refreshing them on upgrade).
3. The web installer only attempts to remove install/install.php (not
   the whole install/ directory) and ignores failures; with the
   root-owned deployment www-data cannot remove it. The catalog must
   describe the actual behaviour and give the explicit cleanup step.
4. Installer bootstrap: the Heretek COMMUNITY_SCRIPTS_URL default must
   be present like every Heretek install script, while the guest
   initialization contract (host-exported FUNCTIONS_FILE_PATH sourced
   via /dev/stdin) stays intact. ct-style core/build.func loads must NOT
   be copied into the guest script (same contract as PR #729).
5. Theme configuration writability: the 0.8.9 archive ships only
   themes/huraga/config/settings_data.json.example; after the
   root-owned deploy www-data cannot create settings_data.json in the
   0755 root-owned config directory, so browser setup fails. Both the
   installer and the clean-update path create the file (only when
   missing) with www-data ownership.
6. Apache restart after configuration: setup_php already started
   Apache; enabling the vhost + rewrite afterwards requires an explicit
   restart, because `systemctl enable --now` does not reload an active
   service.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "fossbilling.json"
INSTALL_PATH = REPO_ROOT / "install" / "fossbilling-install.sh"
CT_PATH = REPO_ROOT / "ct" / "fossbilling.sh"

HURAGA_EXAMPLE = "/opt/fossbilling/themes/huraga/config/settings_data.json.example"
HURAGA_CONFIG = "/opt/fossbilling/themes/huraga/config/settings_data.json"


class FossbillingMetadataTests(unittest.TestCase):
    def test_cleanup_note_describes_only_install_php_attempt(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertNotIn("removes /opt/fossbilling/install automatically", notes)
        self.assertIn("only install/install.php", notes)
        self.assertIn("rm -f /opt/fossbilling/install/install.php", notes)

    def test_update_note_documents_preservation_and_recovery(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("preserve operator-installed themes (themes/)", notes)
        self.assertIn("extensions (modules/)", notes)
        self.assertIn("Apache is restarted", notes)


class FossbillingStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_update_backs_up_before_stopping_apache(self):
        backup = self.ct.index("create_backup /opt/fossbilling/config.php")
        stop = self.ct.index("systemctl stop apache2")
        self.assertLess(backup, stop)

    def test_update_deploy_failure_restarts_apache_and_exits(self):
        guard = 'if ! CLEAN_INSTALL=1 CLEAN_INSTALL_KEEP="themes modules" fetch_and_deploy_gh_release'
        self.assertIn(guard, self.ct)
        block = self.ct[self.ct.index(guard) :]
        self.assertIn("restore_backup", block)
        self.assertIn("systemctl start apache2", block)
        self.assertIn("exit 250", block)
        # The failure path must not fall through to the success message.
        fail_at = block.index("Download or deployment failed")
        success_at = block.index("Updated successfully!")
        self.assertLess(fail_at, success_at)
        self.assertIn("exit 250", block[fail_at:success_at])

    def test_update_preserves_themes_and_modules_via_keep(self):
        self.assertIn('CLEAN_INSTALL_KEEP="themes modules"', self.ct)

    def test_huraga_config_created_when_missing_in_both_paths(self):
        for text, name in ((self.install, "install"), (self.ct, "ct update")):
            self.assertIn(HURAGA_EXAMPLE, text, name)
            self.assertIn(f"! -e {HURAGA_CONFIG}", text, name)
            self.assertIn("install -o www-data -g www-data -m 0644", text, name)
            created = text.index("install -o www-data -g www-data -m 0644")
            snippet = text[created : created + 400]
            self.assertIn(HURAGA_EXAMPLE, snippet, name)
            self.assertIn(HURAGA_CONFIG, snippet, name)

    def test_installer_restarts_apache_after_vhost_enable(self):
        site = self.install.index("$STD a2ensite fossbilling.conf")
        restart = self.install.index("$STD systemctl restart apache2")
        enable_only = "$STD systemctl enable -q --now apache2"
        self.assertGreater(restart, site)
        self.assertNotIn(enable_only, self.install)
        self.assertIn("$STD systemctl enable -q apache2", self.install)
        # Config test precedes the restart.
        test = self.install.index("apache2ctl configtest", site)
        self.assertLess(test, restart)

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)


if __name__ == "__main__":
    unittest.main()
