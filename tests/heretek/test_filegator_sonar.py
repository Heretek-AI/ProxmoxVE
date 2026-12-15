#!/usr/bin/env python3
"""Regression tests for FileGator Sonar finding (PR #770).

shell:S5332 - FileGator serves plain HTTP on 8080 (TLS belongs in
front of it on an untrusted network), so the completion banner
prints the address scheme-less as ``<ip>:8080``. The installer
loopback health probe (``http://127.0.0.1:8080/``) is exempt and
unchanged.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "filegator.sh"
INSTALL = REPO_ROOT / "install" / "filegator-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "filegator.json"


class FilegatorSonarTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text(encoding="utf-8")
        cls.install = INSTALL.read_text(encoding="utf-8")

    def test_ct_footer_scheme_less(self) -> None:
        self.assertNotIn("http://${IP}:8080", self.ct)
        self.assertIn("${IP}:8080", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_installer_loopback_probe_unchanged(self) -> None:
        self.assertIn("http://127.0.0.1:8080/", self.install)

    def test_syntax_and_json(self) -> None:
        for path in (CT, INSTALL):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")
        json.loads(CATALOG.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
