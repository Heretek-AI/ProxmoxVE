#!/usr/bin/env python3
"""Regression tests for PrestaShop installer (#747 CodeRabbit)."""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "prestashop.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "prestashop-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "prestashop.json"


def runner_body(install: str) -> str:
    start = install.index("cat <<'RUNNER' >/usr/local/bin/prestashop-gsitemap-cron.sh")
    return install[start : install.index("\nRUNNER\n", start)]


class PrestaShopCRTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.runner = runner_body(cls.install)
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def test_release_resolved_before_apache_stopped(self) -> None:
        update = self.ct[self.ct.index("function update_script()") :]
        self.assertLess(
            update.index("api.github.com/repos/PrestaShop/PrestaShop/releases"),
            update.index("systemctl stop apache2"),
        )

    def test_apache_restarted_on_exit_after_stop(self) -> None:
        self.assertIn("ps_restart_apache_on_exit", self.ct)
        self.assertIn("trap 'ps_exit_handler' EXIT", self.ct)
        # Handler chains to core on_exit last (it reads $? via (exit "$ec")).
        handler = self.ct[self.ct.index("ps_exit_handler()") :]
        self.assertLess(handler.index('(exit "$ec")'), handler.index("on_exit\n}"))

    def test_update_uses_assistant_with_detected_admin_dir(self) -> None:
        self.assertIn("ps_detect_admin_dir", self.ct)
        self.assertIn("filemanager", self.ct)
        self.assertIn("autoupgrade/bin/console", self.ct)
        self.assertIn('update:start --channel=online_recommended "$admin_dir"', self.ct)
        # Pinned asset + zip layout (top-level autoupgrade/ dir).
        self.assertIn(
            "autoupgrade/releases/download/v7.6.6/autoupgrade-v7.6.6.zip", self.ct
        )
        self.assertIn('cp -a "$au_tmp/au/autoupgrade"', self.ct)

    def test_install_dir_removed_after_update_only(self) -> None:
        update = self.ct[self.ct.index("function update_script()") :]
        self.assertIn("rm -rf /opt/prestashop/install", update)
        # Initial installation deliberately keeps /install for the wizard.
        self.assertNotIn("rm -rf /opt/prestashop/install", self.install)

    def test_installer_documents_bootstrap_exception(self) -> None:
        self.assertIn("FUNCTIONS_FILE_PATH", self.install)
        self.assertIn("install/ztnet-install.sh", self.install)

    def test_php_version_matches_release_cap(self) -> None:
        # PrestaShop 8.2.9 caps PHP at 8.1 (install_version.php 81099).
        self.assertIn('PHP_VERSION="8.1"', self.install)
        self.assertNotIn('PHP_VERSION="8.3"', self.install)
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertIn("PHP 8.1", notes)
        self.assertNotIn("PHP 8.3", notes)

    def test_gsitemap_runner_follows_module_continuation(self) -> None:
        # The module token is bcrypt-based in 8.2 (Tools::hash), so the
        # runner must not synthesise an md5 token; it drives the module
        # over loopback php -S with CLI semantics (STDIN defined) and
        # follows the module's own Refresh/Location continuation URLs.
        self.assertIn('-S "127.0.0.1:${PORT}"', self.runner)
        self.assertIn("auto_prepend_file", self.runner)
        self.assertIn("STDIN", self.runner)
        self.assertIn("127.0.0.1", self.runner)
        self.assertNotIn("md5sum", self.runner)
        self.assertNotIn("_COOKIE_KEY_", self.runner)
        self.assertIn("^refresh:", self.runner)
        self.assertIn("^location:", self.runner)
        # Cron runs as www-data: lock must live in the shop root.
        self.assertIn('exec 9>"${PS_ROOT}/.prestashop-gsitemap.lock"', self.runner)
        self.assertIn("prestashop-gsitemap-cron.sh", self.install)

    def test_syntax_and_json(self) -> None:
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
