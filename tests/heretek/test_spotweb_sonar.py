"""Sonar regression tests for the Spotweb ct completion footer.

shell:S5332: Spotweb serves plain HTTP via Apache on the trusted-LAN
default, so the completion addresses are printed scheme-less.
shell:S1192: the footer is built with printf -v and a hoisted
CL_RESET, so no string literal is repeated per line.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "spotweb.sh"
INSTALL_SCRIPT = ROOT / "install" / "spotweb-install.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "spotweb.json"


class SpotwebSonarTests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_ct_footer_scheme_less_and_printf_v(self):
        self.assertNotIn("http://", self.ct)
        self.assertNotIn("http://", self.install)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("printf -v _cs_footer", self.ct)
        self.assertIn("%s/install.php", self.ct)
        self.assertNotIn("NOSONAR", self.ct)
        self.assertNotIn("NOSONAR", self.install)

    def test_catalog_wizard_address_scheme_less(self):
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        notes = "\n".join(note["text"] for note in catalog["notes"])
        self.assertIn("at <IP>/install.php:", notes)
        self.assertNotIn("http://<IP>/install.php", notes)


if __name__ == "__main__":
    unittest.main()
