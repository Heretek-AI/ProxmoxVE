#!/usr/bin/env python3
"""Regression tests for the smtp4dev CodeRabbit remediation (#752).

Contracts:

* Old version marker is read before the service is stopped, and written
  atomically (tempfile + rename) so a failed write cannot truncate it.
* Post-stop recovery moves/cleanups are guarded so a bookkeeping failure
  cannot bypass the restart via the ERR trap.
* Application readiness (HTTP probe) gates deletion of the previous
  tree on both the update and rollback paths.
* The installer fails when the service stopped during the readiness
  window instead of warn-only completion.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "smtp4dev.sh"
INSTALL_PATH = REPO_ROOT / "install" / "smtp4dev-install.sh"


class Smtp4devRemediationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_marker_read_before_service_stop(self) -> None:
        read_at = self.ct.index('old_version="$(cat "$HOME/.smtp4dev")"')
        stop_at = self.ct.index("systemctl stop smtp4dev")
        self.assertLess(read_at, stop_at)

    def test_marker_write_is_atomic_not_truncating(self) -> None:
        self.assertIn('mktemp "$HOME/.smtp4dev.XXXXXX"', self.ct)
        self.assertNotIn('printf \'%s\\n\' "${release#v}" >"$HOME/.smtp4dev"', self.ct)
        self.assertNotIn('printf \'%s\\n\' "$old_version" >"$HOME/.smtp4dev"', self.ct)

    def test_recovery_moves_are_guarded(self) -> None:
        for line in self.ct.splitlines():
            stripped = line.strip()
            self.assertFalse(
                stripped.startswith('mv "${prevdir}/tree"'),
                f"unguarded recovery mv: {line.strip()}",
            )
            self.assertFalse(
                stripped == 'rm -rf "${prevdir}"',
                "unguarded prevdir cleanup can bypass restart under set -E",
            )

    def test_readiness_gates_prevdir_deletion(self) -> None:
        self.assertIn("http://127.0.0.1:5000/", self.ct)
        self.assertIn("systemctl start smtp4dev && smtp4dev_wait_ready", self.ct)
        gate_at = self.ct.index(
            "if ! systemctl start smtp4dev || ! smtp4dev_wait_ready"
        )
        last_delete = self.ct.rindex('rm -rf "${prevdir}"')
        self.assertLess(gate_at, last_delete)

    def test_installer_fails_if_service_stopped_during_readiness(self) -> None:
        stopped_at = self.install.index("smtp4dev stopped during startup")
        warn_at = self.install.index("smtp4dev did not answer")
        self.assertLess(stopped_at, warn_at)
        branch = self.install[
            self.install.rindex("if ! systemctl", 0, stopped_at) : warn_at
        ]
        self.assertIn("exit 1", branch)
        self.assertIn("systemctl is-active --quiet smtp4dev", branch)

    def test_no_direct_marker_truncation_in_updater(self) -> None:
        # The installer's first-time marker write is out of scope here: on a
        # fresh install there is no previous marker to preserve. The updater
        # must never truncate an existing marker (see atomic-write test).
        for line in self.ct.splitlines():
            if ".smtp4dev.XXXXXX" in line:
                continue
            self.assertIsNone(
                re.search(r'>\s*"?\$HOME/\.smtp4dev["\']?\s*$', line),
                f"direct marker truncation remains: {line.strip()}",
            )


if __name__ == "__main__":
    unittest.main()
