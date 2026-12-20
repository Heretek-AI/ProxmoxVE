#!/usr/bin/env python3
"""Regression tests for installer entrypoint guards under bash set -u."""

from __future__ import annotations

import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
OLD_GUARD = 'if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then'


class EntrypointGuardTests(unittest.TestCase):
    def test_entrypoint_guards_are_safe_when_bash_source_is_unset(self) -> None:
        offenders = []
        for directory in ("ct", "install"):
            for path in sorted((REPO_ROOT / directory).glob("*.sh")):
                if OLD_GUARD in path.read_text(encoding="utf-8"):
                    offenders.append(str(path.relative_to(REPO_ROOT)))
        self.assertEqual(offenders, [])


if __name__ == "__main__":
    unittest.main()
