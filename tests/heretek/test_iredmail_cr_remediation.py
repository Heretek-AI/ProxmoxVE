#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #790 (iRedMail).

Static contract tests: the installer runs only inside a fresh LXC.
Each assertion fails on the pre-fix tree:
- ct script must reject normalized names over 253 chars (a 249-char
  domain defaults to a 254-char mail.<domain> hostname);
- catalog os must be the exact catalog name "Debian";
- credential docs must not claim passwords are written only to the
  credentials file (the retained mode-0400 upstream config also holds
  them plus internal service passwords);
- ct script must set the Proxmox-configured hostname (var_hostname/HN)
  to IREDMAIL_HOSTNAME so it survives container restarts.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "iredmail.sh"
INSTALLER = REPO_ROOT / "install" / "iredmail-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "iredmail.json"


class TestIredMailCrRemediation(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text()
        cls.installer = INSTALLER.read_text()
        cls.catalog = json.loads(CATALOG.read_text())

    def test_ct_rejects_overlong_domain_and_hostname(self) -> None:
        self.assertRegex(self.ct, r"\$\{#iredmail_domain\} -gt 253")
        self.assertRegex(self.ct, r"\$\{#iredmail_hostname\} -gt 253")

    def test_catalog_os_is_debian_catalog_name(self) -> None:
        resources = self.catalog["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")

    def test_no_written_only_credential_claim(self) -> None:
        self.assertNotIn("written only to", CATALOG.read_text())
        self.assertNotRegex(self.installer, r"recorded only in")
        # The retained config copy must be disclosed.
        self.assertIn(
            "also remain in the retained upstream `config` file", self.installer
        )
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertIn("also remain in the retained upstream config file", notes)

    def test_ct_sets_configured_container_hostname(self) -> None:
        self.assertRegex(self.ct, r'var_hostname="\$iredmail_hostname"')
        self.assertRegex(self.ct, r'HN="\$iredmail_hostname"')
        # Must be set before start/build_container invoke pct create.
        self.assertLess(
            self.ct.index('var_hostname="$iredmail_hostname"'),
            self.ct.index("\nstart\n"),
        )


if __name__ == "__main__":
    unittest.main()
