#!/usr/bin/env python3
"""Regression tests for AlbyHub installer (#742 CodeRabbit)."""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "albyhub.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "albyhub-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "albyhub.json"


class AlbyHubTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        # extract embedded updater body
        start = cls.install.index("cat <<'EOF' >/usr/local/bin/albyhub-update")
        cls.updater_start = start
        cls.updater = cls.install[start : cls.install.index("\nEOF\n", start)]

    def test_ct_preserves_intentionally_stopped_service(self) -> None:
        update = self.ct[self.ct.index("function update_script()") :]
        self.assertIn("was_active", update)
        self.assertLess(
            update.index("was_active"), update.index("systemctl start albyhub")
        )

    def test_updater_serializes_with_lock(self) -> None:
        self.assertIn("flock", self.updater)
        self.assertIn("exec 9>", self.updater)
        self.assertLess(self.updater.index("flock"), self.updater.index("albyhub.new"))
        # The lock file must persist: unlinking it while fd 9 holds flock
        # lets a concurrent run lock a different inode and race the swap.
        self.assertNotIn("rm -f /var/lock/albyhub-update.lock", self.updater)

    def test_updater_confirms_startup_before_rollback_disabled(self) -> None:
        self.assertIn("is-active", self.updater)
        poll = self.updater.rindex("is-active")
        self.assertGreater(
            poll, self.updater.index("mv -f /opt/albyhub/bin/albyhub.new")
        )
        self.assertLess(poll, self.updater.rindex("swapped=0"))
        self.assertLess(poll, self.updater.index("rm -f /opt/albyhub/bin/albyhub.prev"))

    def test_setup_code_uses_finite_input(self) -> None:
        self.assertNotIn("tr -dc", self.install)
        self.assertIn("od -An -N8 -tx1 /dev/urandom", self.install)

    def test_syntax_and_json(self) -> None:
        json.loads(CATALOG.read_text(encoding="utf-8"))
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
