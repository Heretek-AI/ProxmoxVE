#!/usr/bin/env python3
"""Regression tests for Telerising installer (#739 CodeRabbit)."""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "telerising.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "telerising-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "telerising.json"


class TelerisingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_app_derives_added_installer_filename(self) -> None:
        m = re.search(r'^APP="([^"]+)"', self.ct, re.M)
        self.assertIsNotNone(m)
        derived = m.group(1).lower().replace(" ", "")
        self.assertTrue((REPO_ROOT / "install" / f"{derived}-install.sh").exists())

    def test_version_pin_instruction_removed(self) -> None:
        self.assertNotIn("TELERISING_VERSION to pin", self.ct)
        self.assertIn("must match the upstream release", self.ct)

    def test_previous_tree_retained_until_start_succeeds(self) -> None:
        update = self.ct[self.ct.index("function update_script()") :]
        self.assertLess(
            update.index("systemctl is-active"),
            update.rindex('rm -rf "${tmpdir}" "${prevdir}"'),
        )
        self.assertLess(
            update.index("prevdir"), update.index("systemctl start telerising")
        )
        self.assertIn("restoring previous installation", update)

    def test_sonar_s1192_update_helpers_hoist_repeated_literals(self) -> None:
        # Repeated staging cleanup / rollback sequences and the
        # $HOME/.telerising state path live in one helper each.
        self.assertIn("telerising_cleanup_tmp() {", self.ct)
        self.assertIn("telerising_restore_previous() {", self.ct)
        self.assertEqual(self.ct.count('rm -rf "${tmpdir}" "${stage}" "${prevdir}"'), 1)
        self.assertEqual(self.ct.count('mv "${prevdir}/tree" "${install_dir}"'), 2)
        self.assertEqual(self.ct.count('local version_file="$HOME/.telerising"'), 1)
        self.assertEqual(self.ct.count("$HOME/.telerising"), 1)
        self.assertIn("telerising_restore_previous\n", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_sonar_s5332_footer_scheme_less(self):
        self.assertNotIn("http://${IP}:5000", self.ct)
        self.assertIn("${IP}:5000", self.ct)

    def test_sonar_s131_checksum_case_has_default(self):
        # Both checksum cases (ct resolver + installer) carry a *)
        # default that falls through to the TELERISING_SHA256 guard.
        for text, marker in (
            (self.install, 'case "${TELERISING_VERSION}:${TELERISING_ASSET}" in'),
            (self.ct, 'case "${version}:${asset}" in'),
        ):
            block = text[text.index(marker) : text.index("esac", text.index(marker))]
            self.assertIn("*)", block)
        self.assertIn("--proto '=https' --proto-redir '=https'", self.ct)
        self.assertIn("--proto '=https' --proto-redir '=https'", self.install)

    def test_catalog_os_capitalized(self) -> None:
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        self.assertEqual(catalog["install_methods"][0]["resources"]["os"], "Debian")
        self.assertEqual(catalog["install_methods"][0]["resources"]["version"], "13")

    def test_install_moves_directory_not_dot_entry(self) -> None:
        self.assertNotIn("/telerising/.", self.install)
        self.assertIn(
            "mv /opt/.telerising-install.$$/telerising /opt/telerising", self.install
        )

    def test_syntax_and_json(self) -> None:
        json.loads(CATALOG.read_text(encoding="utf-8"))
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
