#!/usr/bin/env python3
"""Sonar regression tests for PR #823 (HestiaCP).

- shell:S6506: the upstream installer download must enforce HTTPS
  (protocol and redirects, TLS >= 1.2), not merely request an HTTPS
  URL, so a redirect to a clear-text mirror is refused before the
  SHA-256 pin is even consulted.
"""

from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_PATH = ROOT / "ct" / "hestiacp.sh"
INSTALL_PATH = ROOT / "install" / "hestiacp-install.sh"
HTTPS_ONLY = "--proto '=https' --proto-redir '=https' --tlsv1.2"


class HestiaCpSonarTests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_PATH.read_text(encoding="utf-8")
        self.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_sonar_s6506_installer_download_is_https_only(self) -> None:
        line = next(
            ln
            for ln in self.install.splitlines()
            if "curl" in ln and "hst-install-debian.sh" in ln
        )
        self.assertIn(HTTPS_ONLY, line)
        # The pinned-checksum gate after the download is unchanged.
        self.assertIn("HESTIA_INSTALLER_SHA256=", self.install)
        self.assertIn("sha256sum -c", self.install)
        self.assertNotIn("NOSONAR", self.install)

    def test_sonar_s6506_bootstrap_curl_is_https_only(self) -> None:
        self.assertIn(HTTPS_ONLY, self.ct)
        self.assertNotIn("NOSONAR", self.ct)


if __name__ == "__main__":
    unittest.main()
