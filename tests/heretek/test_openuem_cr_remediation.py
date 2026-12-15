#!/usr/bin/env python3
"""Regression tests for OpenUEM installer (#749 CodeRabbit)."""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "openuem.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "openuem-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "openuem.json"


class OpenUEMCRTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def test_updater_falls_through_to_apt_on_github_current(self) -> None:
        update = self.ct[self.ct.index("function update_script()") :]
        # exit 1 (already at latest GitHub tag) must reach the apt
        # candidate comparison so Debian package revisions install.
        self.assertIn('"$gh_rc" != "1"', update)
        self.assertLess(update.index('"$gh_rc" != "1"'), update.index("apt-get update"))
        self.assertNotIn(
            'msg_ok "No update required. ${APP} is already at the latest release."',
            update,
        )

    def test_completion_uses_certificate_dns_name(self) -> None:
        tail = self.ct[self.ct.index("openuem_name=") :]
        self.assertIn("console-server", tail)
        self.assertIn("https://${openuem_name}:1323", tail)
        self.assertIn("${openuem_name}:4433", tail)
        self.assertNotIn("https://${HN}:1323", tail)

    def test_catalog_password_field_is_bare_password(self) -> None:
        # The frontend copies this value verbatim into the PFX import
        # dialog; parenthetical text would become part of the password.
        self.assertEqual(self.catalog["default_credentials"]["password"], "changeit")

    def test_installer_documents_bootstrap_exception(self) -> None:
        self.assertIn("FUNCTIONS_FILE_PATH", self.install)
        self.assertIn("install/ztnet-install.sh", self.install)

    def test_keyring_dearmor_noninteractive(self) -> None:
        self.assertIn("gpg --batch --yes --dearmor", self.install)

    def test_secrets_persisted_atomically_before_postgres(self) -> None:
        persist = self.install.index("OPENUEM_SECRETS_FILE}.tmp.")
        pg_touch = self.install.index("runuser -u postgres")
        self.assertLess(persist, pg_touch)
        # Validation must precede the write (bad values never persisted).
        self.assertLess(
            self.install.index("Refusing unsafe database password"), persist
        )
        self.assertIn('mv -f "${OPENUEM_SECRETS_FILE}.tmp.$$"', self.install)

    def test_component_keys_match_unit_names(self) -> None:
        # Spaced keys ([openuem - console]) never match the hyphenated
        # unit names used in the lookup loop, silently skipping checks.
        for unit, ini_key in {
            "openuem-console": "Console",
            "openuem-agent-worker": "AgentWorker",
            "openuem-cert-manager-worker": "CertManagerWorker",
            "openuem-notification-worker": "NotificationWorker",
            "openuem-nats": "NATS",
            "openuem-ocsp-responder": "OCSP",
        }.items():
            self.assertIn(f'[{unit}]="{ini_key}"', self.install)

    def test_syntax_and_json(self) -> None:
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
