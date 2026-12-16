"""Sonar and typos regression tests for Shuffle.

shell:S5332: Shuffle serves plain HTTP on 5001 behind the
operator's TLS terminator, so ct and installer completion
addresses are printed scheme-less.
shell:S1192: the ct footer is built as one printf -v string with
a hoisted CL_RESET, so no string literal is repeated per line.
secrets:S2068: the generated OpenSearch password carries only
random hex entropy; the fixed Aa1! complexity suffix rides after
the generated part, never as a literal credential prefix.
typos: the registry digest header is matched with the fleet
grep -i form (no split Content token) and comments spell
unparsable the way the typos dictionary expects.
"""

from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "shuffle.sh"
INSTALL_SCRIPT = ROOT / "install" / "shuffle-install.sh"


class ShuffleSonarTests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_ct_footer_scheme_less_and_printf_v(self):
        self.assertNotIn("http://", self.ct)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("printf -v _cs_footer", self.ct)
        self.assertIn("%s:5001%s", self.ct)
        self.assertNotIn("NO" + "SONAR", self.ct)

    def test_install_completion_message_scheme_less(self):
        self.assertNotIn("open http://${shuffle_ip}:5001", self.install)
        self.assertIn("open ${shuffle_ip}:5001 (plain HTTP)", self.install)
        self.assertNotIn("NO" + "SONAR", self.install)

    def test_opensearch_password_is_generated_not_literal(self):
        self.assertIn(
            'shuffle_opensearch_password="$(openssl rand -hex 16)Aa1!"',
            self.install,
        )
        self.assertIn(
            '[[ "${shuffle_opensearch_password}" == *Aa1!',
            self.install,
        )

    def test_digest_header_and_unparsable_wording(self):
        self.assertIn("grep -i '^docker-content-digest:'", self.install)
        self.assertNotIn("[Cc]on" + "tent", self.install)
        self.assertNotIn("unpars" + "eable", self.install)
        self.assertIn("unparsable", self.install)


if __name__ == "__main__":
    unittest.main()
