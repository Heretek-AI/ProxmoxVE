#!/usr/bin/env python3
"""Regression tests for Suwayomi installer (#746 CodeRabbit)."""

from __future__ import annotations

import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "suwayomi.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "suwayomi-install.sh"


def updater_body(install: str) -> str:
    start = install.index("cat <<'EOF' >/usr/local/bin/suwayomi-update")
    return install[start : install.index("\nEOF\n", start)]


class SuwayomiCRTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.updater = updater_body(cls.install)

    def test_failed_release_check_exits_nonzero(self) -> None:
        update = self.ct[self.ct.index("function update_script()") :]
        # 0 = update, 1 = current; any other checker status must propagate.
        self.assertIn("gh_rc", update)
        self.assertIn('exit "${gh_rc}"', update)
        self.assertLess(
            update.index('exit "${gh_rc}"'),
            update.index('[[ "${gh_rc}" -eq 0 ]]'),
        )

    def test_updater_serializes_with_persistent_lock(self) -> None:
        self.assertIn("exec 9>/var/lock/suwayomi-update.lock", self.updater)
        self.assertIn("flock -n 9", self.updater)
        self.assertLess(
            self.updater.index("flock -n 9"),
            self.updater.index("Suwayomi-Server.jar.new"),
        )
        # Lock file must never be unlinked while fd 9 holds it.
        self.assertNotIn("rm -f /var/lock/suwayomi-update.lock", self.updater)

    def test_previous_jar_retained_until_activation_succeeds(self) -> None:
        jar = "Suwayomi-Server.jar"
        # Backup taken before the swap replaces the installed jar.
        self.assertLess(
            self.updater.index(f"cp -a /opt/suwayomi/{jar} /opt/suwayomi/{jar}.prev"),
            self.updater.index(f'mv -f "/opt/suwayomi/{jar}.new"'),
        )
        # Startup is confirmed (removed) before rollback is disarmed and
        # the backup discarded: poll index sits between swap and cleanup.
        poll = self.updater.rindex("is-active")
        self.assertGreater(
            poll, self.updater.index(f'{jar}.new" "/opt/suwayomi/{jar}"')
        )
        self.assertLess(poll, self.updater.rindex("swapped=0"))
        self.assertLess(poll, self.updater.index(f"rm -f /opt/suwayomi/{jar}.prev"))
        # Failure path restores the backup before recording success.
        self.assertIn(
            f"mv -f /opt/suwayomi/{jar}.prev /opt/suwayomi/{jar}", self.updater
        )

    def test_syntax(self) -> None:
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
