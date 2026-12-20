#!/usr/bin/env python3
"""Regression tests for installer entrypoint guards under bash set -u."""

from __future__ import annotations

import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
OLD_GUARD = 'if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then'
BAD_SET_U_GUARD = 'if [[ "${BASH_SOURCE[0]:-}" == "${0:-}" ]]; then'
SAFE_GUARD = 'if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then'


class EntrypointGuardTests(unittest.TestCase):
    def test_entrypoint_guards_are_safe_when_bash_source_is_unset(self) -> None:
        offenders = []
        for directory in ("ct", "install"):
            for path in sorted((REPO_ROOT / directory).glob("*.sh")):
                text = path.read_text(encoding="utf-8")
                if OLD_GUARD in text or BAD_SET_U_GUARD in text:
                    offenders.append(str(path.relative_to(REPO_ROOT)))
        self.assertEqual(offenders, [])

    def test_entrypoint_guards_run_for_stdin_and_bash_c_execution(self) -> None:
        import subprocess

        script = (
            SAFE_GUARD
            + '\n  echo RAN\nfi\n'
        )
        via_stdin = subprocess.run(["bash", "-u", "-s"], input=script, text=True, capture_output=True)
        self.assertEqual(via_stdin.stdout.strip(), "RAN", via_stdin.stderr)
        via_c = subprocess.run(["bash", "-u", "-c", script], text=True, capture_output=True)
        self.assertEqual(via_c.stdout.strip(), "RAN", via_c.stderr)


if __name__ == "__main__":
    unittest.main()
