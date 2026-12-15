#!/usr/bin/env python3
"""Regression tests for Tinyproxy Sonar findings (PR #773).

* shell:S5332 - the proxy endpoint is printed scheme-less as
  ``<ip>:8888`` (clients are told on the preceding line to use it
  as their HTTP proxy; Tinyproxy itself forwards HTTP and
  HTTPS/CONNECT traffic).
* shell:S1192 - the footer is built as one ``printf -v`` string
  with ``CL_RESET`` hoisted and printed once, so no empty string
  literal is repeated per line.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "tinyproxy.sh"
INSTALL = REPO_ROOT / "install" / "tinyproxy-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "tinyproxy.json"


class TinyproxySonarTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text(encoding="utf-8")
        cls.install = INSTALL.read_text(encoding="utf-8")

    def test_ct_footer_scheme_less_and_no_repeated_empty_literal(self) -> None:
        self.assertNotIn("http://${IP}:8888", self.ct)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("printf -v _cs_footer", self.ct)
        self.assertIn("%s%s%s%s:8888%s", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_syntax_and_json(self) -> None:
        for path in (CT, INSTALL):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")
        json.loads(CATALOG.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
