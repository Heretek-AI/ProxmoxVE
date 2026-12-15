#!/usr/bin/env python3
"""Regression tests for the CodeRabbit findings on the InvoicePlane PR (#695).

Covers: no installer-rerun update guidance (catalog updateable=false),
HTTPS/443 access metadata, bracketed IPv6 URL hosts while keeping the raw
address for the certificate IP SAN, and preserving SETUP_COMPLETED=false
for the setup wizard.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "invoiceplane.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "invoiceplane-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "invoiceplane.json"


class InvoicePlaneCrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def test_no_installer_rerun_update_guidance(self) -> None:
        self.assertNotIn("re-run the installation script", self.ct)
        self.assertNotIn("keeps your configuration", self.ct)
        self.assertFalse(self.catalog["updateable"])

    def test_catalog_describes_https_443(self) -> None:
        self.assertEqual(self.catalog["interface_port"], 443)
        notes = "\n".join(note["text"] for note in self.catalog["notes"])
        self.assertIn("443", notes)
        self.assertIn("self-signed", notes)
        self.assertIn("https://<host>/index.php/setup", notes)

    def test_ipv6_url_host_bracketed_but_san_raw(self) -> None:
        define = self.install.index('URL_HOST="[${LOCAL_IP}]"')
        ip_url = self.install.index("IP_URL=https://${URL_HOST}")
        redirect = self.install.index('Redirect permanent "/" "https://${URL_HOST}/"')
        self.assertLess(define, ip_url)
        self.assertLess(define, redirect)
        # Certificate IP SAN takes the unbracketed address.
        self.assertIn("IP:${LOCAL_IP}", self.install)
        self.assertNotIn("IP:${URL_HOST}", self.install)

    def test_setup_completed_assignment_preserved(self) -> None:
        self.assertNotIn("'/^SETUP_COMPLETED=/d'", self.install)
        self.assertNotIn('"/^SETUP_COMPLETED=/d"', self.install)

    def test_scripts_syntax(self) -> None:
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
