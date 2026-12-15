"""Sonar regression tests for the Onyx completion banners.

shell:S5332: Onyx serves plain HTTP on 3000 as the trusted-LAN
default, so the ct and installer completion addresses are printed
scheme-less. (The functional WEB_DOMAIN and internal
S3_ENDPOINT_URL values in the generated .env are left as reviewed:
Sonar does not flag the heredoc/internal entries, and Onyx has no
TLS listener in this stack.)
shell:S1192: the ct footer is built with printf -v and a hoisted
CL_RESET, so no string literal is repeated per line.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "onyx.sh"
INSTALL_SCRIPT = ROOT / "install" / "onyx-install.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "onyx.json"


class OnyxSonarTests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_ct_footer_scheme_less_and_printf_v(self):
        self.assertNotIn("http://", self.ct)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("printf -v _cs_footer", self.ct)
        self.assertIn("%s:3000%s", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_install_completion_echo_scheme_less(self):
        self.assertNotIn(
            'echo "Access the web interface at: http://${LOCAL_IP}:3000"',
            self.install,
        )
        self.assertIn(
            'echo "Access the web interface at: ${LOCAL_IP}:3000 (HTTP port 3000)"',
            self.install,
        )
        self.assertNotIn("NOSONAR", self.install)

    def test_catalog_web_ui_address_scheme_less(self):
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        notes = "\n".join(note["text"] for note in catalog["notes"])
        self.assertIn("Access the web UI at <IP>:3000", notes)
        self.assertNotIn("http://<IP>:3000", notes)


if __name__ == "__main__":
    unittest.main()
