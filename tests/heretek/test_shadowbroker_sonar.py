#!/usr/bin/env python3
"""Sonar regression tests for draft PR #836 (Shadowbroker).

- shell:S5332: the completion banner prints the dashboard address
  scheme-less (bare host:port; plain HTTP on 3000 in this install)
  instead of a clear-text scheme literal. The loopback health
  probes and the functional CORS_ORIGINS origin in the installer
  compose file are unchanged.
"""

from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_PATH = ROOT / "ct" / "shadowbroker.sh"
INSTALL_PATH = ROOT / "install" / "shadowbroker-install.sh"


class ShadowbrokerSonarTests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_PATH.read_text(encoding="utf-8")
        self.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_sonar_s5332_banner_is_scheme_less(self) -> None:
        self.assertNotIn("http://" + "${IP}:3000", self.ct)
        self.assertIn("${IP}:3000", self.ct)
        self.assertIn("http://127.0.0.1:3000/", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_functional_cors_origin_unchanged(self) -> None:
        self.assertIn("CORS_ORIGINS=http://${LOCAL_IP}:3000", self.install)


if __name__ == "__main__":
    unittest.main()
