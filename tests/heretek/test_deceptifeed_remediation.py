#!/usr/bin/env python3
"""Regression tests for the Deceptifeed CodeRabbit remediation (#756).

Contracts:

* The ct updater verifies the installed ``deceptifeed`` unit is active
  after ``./install.sh --yes`` and exits nonzero otherwise, before
  printing the success message. The upstream upgrade can exit 0 after
  ``systemctl start`` even when the restarted application stops at once
  (e.g. a malformed config.xml), so the wrapper must not report success
  while the feed is down.
* The frontend note describes interactions (authentication attempts),
  not all connections: the pinned default config sets
  ``logConnections``/``reportConnections`` to false while interaction
  logging/reporting is enabled.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "deceptifeed.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "deceptifeed.json"
INSTALL_PATH = REPO_ROOT / "install" / "deceptifeed-install.sh"


class DeceptifeedRemediationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_updater_checks_unit_active_before_success(self) -> None:
        upgrade_at = self.ct.index("./install.sh --yes")
        check_at = self.ct.index("systemctl is-active --quiet deceptifeed")
        success_at = self.ct.index('msg_ok "Updated ${APP} to v${DF_VERSION}"')
        self.assertLess(upgrade_at, check_at)
        self.assertLess(check_at, success_at)
        branch = self.ct[check_at:success_at]
        self.assertIn("exit 1", branch)
        self.assertIn("journalctl -u deceptifeed", branch)

    def test_unit_name_matches_installer(self) -> None:
        # The upstream installer registers deceptifeed.service and the
        # shipped installer relies on it (restart hint in the JSON).
        install = INSTALL_PATH.read_text(encoding="utf-8")
        self.assertIn(
            "systemctl restart deceptifeed",
            " ".join(n["text"] for n in self.meta["notes"]),
        )
        self.assertIn("deceptifeed", install)

    def test_note_describes_interactions_not_all_connections(self) -> None:
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        honeypot_note = next(
            n["text"] for n in self.meta["notes"] if "SSH on 2222" in n["text"]
        )
        self.assertIn("authentication attempts (interactions)", honeypot_note)
        self.assertIn("logConnections", honeypot_note)
        self.assertIn("reportConnections", honeypot_note)
        self.assertIn("false", honeypot_note)
        self.assertNotIn("connections are logged and reported", notes)


if __name__ == "__main__":
    unittest.main()
