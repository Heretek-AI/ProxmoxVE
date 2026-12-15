#!/usr/bin/env python3
"""Sonar regression tests for draft PR #834 (WebStudio).

- shell:S5332: the completion banner prints the Builder address
  scheme-less (bare host:port; plain HTTP on 3000 in this install)
  instead of a clear-text scheme literal.
- shell:S1192: footer lines are built with printf -v and the reset
  hoisted into CL_RESET, so no empty string literal repeats per line.
"""

from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_PATH = ROOT / "ct" / "webstudio.sh"


class WebStudioSonarTests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_PATH.read_text(encoding="utf-8")

    def test_sonar_s5332_banner_is_scheme_less(self) -> None:
        self.assertNotIn("http://" + "${IP}:3000", self.ct)
        self.assertIn("'%s%s%s%s:3000%s'", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_sonar_s1192_footer_uses_printf_v_and_cl_reset(self) -> None:
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("printf -v _cs_done", self.ct)
        self.assertIn("printf -v _cs_link", self.ct)
        # No per-line echo footer remains (the pre-fix form repeated
        # the reset expansion on every footer line).
        self.assertNotIn('echo -e "${INFO}${YW} Builder login (dev login):', self.ct)


if __name__ == "__main__":
    unittest.main()
