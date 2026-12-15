#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #791 (Nomad).

Covers:
- catalogue HA note: new servers must clear /var/lib/nomad before
  joining (never merge independently bootstrapped Raft state);
- catalogue client example: `servers` inside a multi-line
  `client { ... }` block (RPC 4647), not a top-level assignment;
- catalogue security note: ACLs enabled on every client too;
- installer unit uses Type=notify and waits for /v1/status/leader;
- the update path rewrites an existing (possibly Type=simple) unit
  to Type=notify and daemon-reloads before stopping/starting, so a
  failed start reaches rollback instead of reporting success, and
  restore_previous checks its restart and readiness.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "nomad.sh"
INSTALLER = REPO_ROOT / "install" / "nomad-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "nomad.json"


class TestNomadCr791(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text()
        cls.installer = INSTALLER.read_text()
        cls.catalog = json.loads(CATALOG.read_text())
        cls.notes = "\n".join(n["text"] for n in cls.catalog["notes"])

    def test_ha_note_clears_new_server_data_dir(self) -> None:
        self.assertIn("remove the contents of /var/lib/nomad", self.notes)
        self.assertIn("bootstrap_expect=3", self.notes)
        self.assertIn("server_join", self.notes)

    def test_client_example_is_multiline_block(self) -> None:
        self.assertIn("client {\n", self.notes)
        self.assertIn('servers = ["<IP>:4647"]', self.notes)
        self.assertIn("enabled = true", self.notes)

    def test_acl_note_covers_every_client(self) -> None:
        self.assertIn("AND on every client", self.notes)

    def test_installer_unit_notify_and_http_readiness(self) -> None:
        self.assertRegex(self.installer, r"(?m)^Type=notify$")
        self.assertIn("/v1/status/leader", self.installer)

    def test_update_rewrites_unit_to_notify_before_start(self) -> None:
        self.assertRegex(self.ct, r"(?m)^Type=notify$")
        self.assertIn("/etc/systemd/system/nomad.service", self.ct)
        self.assertIn("systemctl daemon-reload", self.ct)
        # The rewrite + reload must happen before the service is
        # stopped for the binary swap, so the start that follows
        # (and any rollback restart) uses the notify unit.
        rewrite = self.ct.index("systemctl daemon-reload")
        stop = self.ct.index('msg_info "Stopping Service"')
        self.assertLess(rewrite, stop)

    def test_restore_previous_checks_restart_and_readiness(self) -> None:
        restore = self.ct.split("restore_previous() {", 1)[1].split("\n  }\n", 1)[0]
        self.assertIn("if ! systemctl restart nomad", restore)
        self.assertIn("nomad_ready", restore)


if __name__ == "__main__":
    unittest.main()
