#!/usr/bin/env python3
"""Regression tests for LabCA LXC installer (issue #63).

1. The .deb asset (labca-gui_*.deb) is only the GUI component of the
   multi-container compose stack; the installer must deploy the pinned
   upstream docker-compose.yml (v26.04) with SHA-256 verification, not a
   standalone .deb-only server.
2. LABCA_FQDN is required upstream (IP-only refuses): the installer must
   prompt / take var_labca_fqdn, validate it, write /opt/labca/.env with
   LABCA_FQDN + pinned LABCA_IMAGE_VERSION, and pass --env-file to compose.
3. Update path must propagate failures (no swallowed `|| true`), the stub
   updater helper must be executable, and the frontend interface_port must
   be 443 (nginx https), not the internal GUI port 3000.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "labca.json"
INSTALL_PATH = REPO_ROOT / "install" / "labca-install.sh"
CT_PATH = REPO_ROOT / "ct" / "labca.sh"


class LabcaMetadataTests(unittest.TestCase):
    def test_interface_port_is_443_https(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertEqual(
            data["interface_port"],
            443,
            "LabCA is served by nginx on 443; frontend must point at https",
        )

    def test_resources_match_ct_defaults(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        resources = data["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")


class LabcaStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")

    def test_pinned_compose_with_sha256_verification(self):
        self.assertIn('LABCA_TAG="v26.04"', self.install)
        self.assertIn("build/docker-compose.yml", self.install)
        self.assertRegex(self.install, r"sha256sum -c")
        self.assertIn("--remove-on-error", self.install)

    def test_fqdn_prompt_validation_and_env(self):
        self.assertIn("var_labca_fqdn", self.install)
        self.assertIn("LABCA_FQDN=${LABCA_FQDN}", self.install)
        self.assertIn("LABCA_IMAGE_VERSION=${LABCA_VERSION}", self.install)
        self.assertIn("--env-file", self.install)

    def test_no_standalone_deb_install_claim(self):
        # The .deb is the GUI binary for its image; the installer must not
        # present dpkg -i labca-gui.deb as the whole server.
        self.assertNotIn("dpkg -i", self.install)

    def test_update_failure_not_swallowed(self):
        for line in self.install.splitlines():
            if "docker compose pull" in line:
                self.assertNotIn("|| true", line, line.strip())
        self.assertRegex(
            self.ct,
            r"if !\s+/opt/labca/labca-update\.src",
            "ct update_script must guard the updater so failure exits non-zero",
        )

    def test_first_three_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertIn("/core/build.func", lines[2])
        self.assertIn("community-scripts/core", lines[4])


if __name__ == "__main__":
    unittest.main()
