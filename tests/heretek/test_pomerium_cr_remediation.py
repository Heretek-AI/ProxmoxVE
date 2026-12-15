#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #748 (Pomerium).

1. Neither the generated-config instructions nor the catalogue may
   imply autocert is enabled by AUTOCERT_DIR / for public hostnames:
   upstream v0.34.x only stores certs in AUTOCERT_DIR and
   updateAutocert returns early while autocert is disabled, leaving
   a self-signed fallback. Docs must require explicit certificates
   or TLS termination, or document `autocert: true` together with a
   reachable ACME challenge listener (http_redirect_addr :80;
   :8443 alone is insufficient).
2. The example route must instruct replacing `routes: []` (leaving
   both top-level routes keys makes the YAML decoder reject the
   config), not merely uncommenting it.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "pomerium-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "pomerium.json"


class PomeriumCrRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        catalog = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.notes = "\n".join(note["text"] for note in catalog["notes"])

    def test_no_autocert_assumption_in_generated_config(self):
        self.assertNotIn(
            "Pomerium obtains certificates\n# via autocert",
            self.install,
        )
        self.assertNotIn("obtains certificates via autocert", self.install)
        self.assertIn("does not enable autocert", self.install)
        self.assertIn("self-signed fallback", self.install)
        # Working alternatives documented, incl. autocert done right.
        self.assertIn("certificates: block", self.install)
        self.assertIn("terminate TLS in front", self.install)
        self.assertIn("autocert: true", self.install)
        self.assertIn('http_redirect_addr: ":80"', self.install)
        self.assertIn("cannot satisfy the ACME", self.install)

    def test_no_autocert_assumption_in_catalogue(self):
        self.assertNotIn("Pomerium obtains certificates via autocert", self.notes)
        self.assertIn("does not enable autocert", self.notes)
        self.assertIn("self-signed fallback", self.notes)
        self.assertIn("autocert: true", self.notes)
        self.assertIn("port 80 reachable", self.notes)
        self.assertIn("certificates: block", self.notes)

    def test_routes_example_replaces_empty_declaration(self):
        # No backticks: the generated-config heredoc is unquoted, so
        # backticks there would run as command substitution.
        start = self.install.index('cat <<EOF >"$config_tmp"')
        heredoc = self.install[start : self.install.index("\nEOF\n", start)]
        self.assertNotIn("`", heredoc)
        self.assertIn("Replace the routes: [] line", self.install)
        self.assertIn("replace the routes: [] line above with this", self.install)
        self.assertNotIn("# Example route (uncomment and adapt):", self.install)
        self.assertIn("Replace the routes: [] line", self.notes)
        self.assertIn("two top-level routes keys", self.notes)


if __name__ == "__main__":
    unittest.main()
