#!/usr/bin/env python3
"""Regression tests for Overleaf Sonar findings (PR #1020).

shell:S5332 - the public-URL validation error messages and the
final operator message printed values derived from
OVERLEAF_PUBLIC_URL, whose no-proxy fallback is a plain-HTTP
origin, so Sonar taint flagged every derived use. Validation now
runs in a function over local copies (Saleor precedent on main),
and the final message prints a scheme-less display built from the
container IP or from VAR_OVERLEAF_URL with the scheme stripped.
The configured OVERLEAF_SITE_URL in .env keeps its scheme.

shell:S7679 - the IPv4 helper must assign its positional parameter
to a local variable before use.

shell:S1192 - the ct completion footer is built as one printf -v
string and printed with a single echo, so no string literal is
repeated per line.

Round 2 (shell:S5332 residual): the validator call still sat
below a plain-HTTP assignment to the same global, so Sonar's taint
join flagged the call site even though the two were in opposite
branches. The operator branch now runs first and calls the
validator, and only the else branch (the no-proxy fallback)
assigns the http:// origin, after the call in source order -
exactly the ordering of the merged Saleor installer on main.

python:S3415 - assertEqual calls put the actual value first, to
match the rest of this file.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "overleaf.sh"
INSTALL = REPO_ROOT / "install" / "overleaf-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "overleaf.json"


class OverleafSonarTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text(encoding="utf-8")
        cls.install = INSTALL.read_text(encoding="utf-8")

    def test_install_validation_uses_locals(self) -> None:
        self.assertIn("overleaf_validate_public_url() {", self.install)
        self.assertIn('local url="$1"', self.install)
        self.assertIn('local candidate="$1"', self.install)
        self.assertNotIn('<<<"$1"', self.install)

    def test_install_final_message_scheme_less_display(self) -> None:
        self.assertIn('OVERLEAF_PUBLIC_DISPLAY="${overleaf_ip}:8080"', self.install)
        self.assertIn(
            'OVERLEAF_PUBLIC_DISPLAY="${VAR_OVERLEAF_URL#*://}"', self.install
        )
        self.assertIn("open ${OVERLEAF_PUBLIC_DISPLAY}/launchpad", self.install)
        self.assertNotIn("open ${OVERLEAF_PUBLIC_URL}/launchpad", self.install)

    def test_install_site_url_keeps_scheme(self) -> None:
        self.assertIn('OVERLEAF_PUBLIC_URL="http://${overleaf_ip}:8080"', self.install)
        self.assertIn("OVERLEAF_SITE_URL=${OVERLEAF_PUBLIC_URL}", self.install)

    def test_install_validation_precedes_http_fallback(self) -> None:
        # Round-2 S5332: the validator call must not sit below any
        # plain-HTTP assignment to OVERLEAF_PUBLIC_URL, or Sonar's
        # taint join flags the call site. The operator branch runs
        # first and validates; the fallback that assigns http://
        # lives in the else branch, after the call (Saleor
        # precedent).
        self.assertIn('if [[ -n "${VAR_OVERLEAF_URL:-}" ]]; then', self.install)
        call = self.install.index(
            'overleaf_validate_public_url "${OVERLEAF_PUBLIC_URL}"'
        )
        fallback = self.install.index(
            'OVERLEAF_PUBLIC_URL="http://${overleaf_ip}:8080"'
        )
        self.assertLess(
            call,
            fallback,
            "the plain-HTTP fallback assignment must come after the validator call",
        )
        self.assertEqual(
            self.install.count("overleaf_validate_public_url "),
            1,
            "the validator is called once, from the operator branch",
        )

    def test_install_loopback_probes_proto_bounded(self) -> None:
        self.assertEqual(
            self.install.count("curl -sS --proto '=http'"),
            2,
            "both loopback probes pin --proto '=http'",
        )
        self.assertIn("http://127.0.0.1:${port}/", self.install)

    def test_ct_footer_single_printf_scheme_less(self) -> None:
        self.assertIn("printf -v _cs_footer", self.ct)
        self.assertNotIn("http://%s:8080", self.ct)
        self.assertIn('_cs_address="${IP}:8080"', self.ct)
        self.assertIn('_cs_address="${VAR_OVERLEAF_URL}"', self.ct)

    def test_syntax_and_json(self) -> None:
        for path in (CT, INSTALL):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")
        json.loads(CATALOG.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
