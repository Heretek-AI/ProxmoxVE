#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #743 (v2rayA).

1. The not-installed branch of the updater must `exit 1` (a bare
   `exit` after msg_error reports success to automation); the
   successful no-update exit stays a bare `exit`.
2. The catalogue note must direct users to the Web UI Port Sharing
   setting for the SOCKS5/HTTP listeners (upstream selects their
   bind address from PortSharing), not to V2RAYA_ADDRESS, which
   controls only the Web UI listener. The LAN-only warning stays.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "v2raya.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "v2raya.json"


class V2rayaCrRemediationTests(unittest.TestCase):
    def test_not_installed_branch_exits_1(self):
        ct = CT_PATH.read_text(encoding="utf-8")
        match = re.search(
            r"if ! dpkg-query[^\n]*\n"
            r'\s*msg_error "No \$\{APP\} Installation Found!"\n'
            r"\s*(exit[^\n]*)\n",
            ct,
        )
        self.assertIsNotNone(match, "not-installed branch not found")
        self.assertEqual(match.group(1).strip(), "exit 1")
        # Successful no-update path unchanged.
        self.assertIn('msg_ok "No update required.', ct)
        self.assertRegex(ct, r"No update required[^\n]*\n\s*exit\n")

    def test_note_directs_to_port_sharing_setting(self):
        catalog = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = "\n".join(note["text"] for note in catalog["notes"])
        self.assertIn("Port Sharing", notes)
        self.assertIn("Web UI", notes)
        # LAN-only warning preserved, and V2RAYA_ADDRESS no longer
        # presented as the way to bind the proxy listeners.
        self.assertIn("trusted LAN", notes)
        self.assertNotIn("see /etc/default/v2raya (V2RAYA_ADDRESS)", notes)
        self.assertIn("only the Web UI listener", notes)


if __name__ == "__main__":
    unittest.main()
