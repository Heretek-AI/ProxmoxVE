#!/usr/bin/env python3
"""Regression test for CodeRabbit remediation on PR #688 (Mysterium).

Nodes earn MYST (official "MYST Token" docs), not DVPN. The dVPN
protocol name in the description must be kept.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "mysterium.json"


class MysteriumCrRemediationTests(unittest.TestCase):
    def test_earnings_token_is_myst_not_dvpn(self):
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        description = catalog["description"]
        self.assertIn("earn MYST", description)
        self.assertNotIn("earn DVPN", description)
        # Protocol description keeps the dVPN name.
        self.assertIn("(dVPN) protocol", description)


if __name__ == "__main__":
    unittest.main()
