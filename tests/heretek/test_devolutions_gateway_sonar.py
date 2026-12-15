#!/usr/bin/env python3
"""Regression tests for Devolutions Gateway Sonar findings (PR #762).

* shell:S1192 - the completion footer repeated the empty string
  literal (empty segments between the colour expansions) on every
  line. The footer is now built as one ``printf -v`` string with
  the reset hoisted into ``CL_RESET`` and printed once.
* shell:S6506 - the ``https://127.0.0.1:7171/jet/health`` probes used
  ``curl -L`` without pinning redirects to HTTPS, allowing a
  downgrade to clear text. Both probes now pass
  ``--proto '=https' --proto-redir '=https'``.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "devolutions-gateway.sh"
INSTALL = REPO_ROOT / "install" / "devolutions-gateway-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "devolutions-gateway.json"


class DevolutionsGatewaySonarTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text(encoding="utf-8")
        cls.install = INSTALL.read_text(encoding="utf-8")

    def test_ct_footer_single_printf_with_hoisted_reset(self) -> None:
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("printf -v _cs_footer", self.ct)
        self.assertIn('echo -e "${_cs_footer}"', self.ct)
        # The app serves HTTPS itself, so the scheme is kept.
        self.assertIn("https://%s:7171/jet/webapp/client", self.ct)
        self.assertNotIn("NOSONAR", self.ct)
        self.assertNotIn("NOSONAR", self.install)

    def test_health_curls_pin_https_redirects(self) -> None:
        # Installer probe plus the generated updater probe.
        self.assertEqual(
            self.install.count("curl -fsSL --proto '=https' --proto-redir '=https'"),
            2,
        )
        self.assertIn("https://127.0.0.1:7171/jet/health", self.install)

    def test_syntax_and_json(self) -> None:
        for path in (CT, INSTALL):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")
        json.loads(CATALOG.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
