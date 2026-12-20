#!/usr/bin/env python3
"""Regression tests for ct script core bootstrap URLs."""

from __future__ import annotations

import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_DIR = REPO_ROOT / "ct"


class CtBootContractTests(unittest.TestCase):
    def test_ct_scripts_bootstrap_core_from_community_scripts_core_repo(self) -> None:
        wrong_fallback: list[str] = []
        missing_core_url: list[str] = []
        for path in sorted(CT_DIR.glob("*.sh")):
            text = path.read_text(encoding="utf-8")
            if "${COMMUNITY_SCRIPTS_URL}/core/build.func" in text:
                wrong_fallback.append(path.name)
            if (
                "raw.githubusercontent.com/community-scripts/core/main}/core/build.func"
                not in text
            ):
                missing_core_url.append(path.name)
        self.assertEqual(wrong_fallback, [])
        self.assertEqual(missing_core_url, [])


if __name__ == "__main__":
    unittest.main()
