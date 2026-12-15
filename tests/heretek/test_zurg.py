#!/usr/bin/env python3
"""Regression tests for the Zurg LXC installer (PR #737 CodeRabbit).

Pins the five unresolved threads on #737:
- ct/zurg.sh stages zurg.new BEFORE stopping the service, so a failed
  staging copy (e.g. disk full) cannot leave Zurg stopped.
- Both scripts record the deployed release in $HOME/.zurg only after a
  successful install/update (check_for_gh_release compares against it).
- Neither script replaces core's EXIT handler from catch_errors.
- The default config binds loopback with generated credentials, so a
  real token is never reachable through an unauthenticated listener;
  the catalogue text says username/password gate dashboard+WebDAV+API.
- The ct header keeps the fixed Heretek bootstrap lines.

- The installer header keeps the Heretek COMMUNITY_SCRIPTS_URL default
  and the guest FUNCTIONS_FILE_PATH contract (installer exception to
  the ct bootstrap rule, documented in AGENTS.md): host-side
  core/build.func loads must not be sourced in the guest, matching
  every sibling Heretek installer (ztnet, archisteamfarm, atuin).
"""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "zurg.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "zurg-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "zurg.json"


def _code_lines(text: str) -> str:
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


class ZurgTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.update = cls.ct[cls.ct.index("function update_script()") :]

    # --- PRRT...UMaq: stage before stop ---
    def test_update_stages_binary_before_stopping_service(self) -> None:
        stage = self.update.index("/opt/zurg/zurg.new")
        stop = self.update.index("systemctl stop zurg")
        rename = self.update.index("mv /opt/zurg/zurg.new /opt/zurg/zurg")
        self.assertLess(stage, stop)
        self.assertLess(stop, rename)

    # --- PRRT...UMaw: record installed release ---
    def test_installer_records_installed_release(self) -> None:
        self.assertIn('>"$HOME/.zurg"', self.install)
        self.assertLess(
            self.install.index("install -m 0755"),
            self.install.index('>"$HOME/.zurg"'),
        )

    def test_update_records_release_only_after_successful_start(self) -> None:
        start = self.update.index("systemctl start zurg")
        marker = self.update.index('>"$HOME/.zurg"')
        done = self.update.index("Updated successfully!")
        self.assertLess(start, marker)
        self.assertLess(marker, done)

    # --- PRRT...UMa-: preserve core EXIT handler ---
    def test_installer_installs_no_exit_trap(self) -> None:
        code = _code_lines(self.install)
        self.assertIsNone(re.search(r"(?m)^\s*trap\b[^\n]*\bEXIT\b", code))

    def test_update_exit_trap_delegates_to_on_exit_with_status(self) -> None:
        self.assertIn("cleanup_zurg_tmp() {", self.update)
        self.assertIn("local rc=$?", self.update)
        self.assertIn("trap cleanup_zurg_tmp EXIT", self.update)
        self.assertLess(
            self.update.index("cleanup_zurg_tmp() {"),
            self.update.index("trap cleanup_zurg_tmp EXIT"),
        )
        self.assertLess(
            self.update.index("on_exit"),
            self.update.index("trap cleanup_zurg_tmp EXIT"),
        )

    # --- PRRT...UMbG: default config must not expose token unauthenticated ---
    def test_default_config_binds_loopback_with_credentials(self) -> None:
        self.assertIn('host: "127.0.0.1"', self.install)
        self.assertNotIn('host: "[::]"', self.install)
        self.assertIn('username: "${ZURG_USERNAME}"', self.install)
        self.assertIn('password: "${ZURG_PASSWORD}"', self.install)
        self.assertIn("od -An -N8 -tx1 /dev/urandom", self.install)
        # The now-unquoted heredoc must not expand the template's own
        # literal "$@" example hook argument.
        self.assertIn(r'plex_update.sh "\$@"', self.install)

    def test_catalog_says_credentials_gate_dashboard_webdav_api(self) -> None:
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        notes = "\n".join(n["text"] for n in catalog["notes"])
        self.assertIn("dashboard", notes)
        self.assertIn("WebDAV", notes)
        self.assertIn("API", notes)
        self.assertNotIn("to protect /dav", notes)

    # --- header / syntax ---
    def test_installer_header_keeps_guest_contract(self) -> None:
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn("core/build.func", self.install)
        self.assertIn("Installer exception to the ct bootstrap rule", header)
        self.assertIn("must not be sourced", header)

    def test_ct_header_keeps_fixed_heretek_bootstrap(self) -> None:
        lines = self.ct.splitlines()
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("COMMUNITY_SCRIPTS_CORE_DIR", lines[2])
        self.assertIn("community-scripts/core/main", lines[3])

    def test_scripts_syntax_and_catalog_valid_json(self) -> None:
        json.loads(CATALOG.read_text(encoding="utf-8"))
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
