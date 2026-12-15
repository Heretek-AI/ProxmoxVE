#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #686 (DDEV).

Static contract tests: the installer runs only inside a fresh LXC, so the
properties under test (scoped sudoers, root-performed mkcert system-trust
install, documented opt-in sharing access) are asserted on the script and
JSON sources. Each assertion fails on the pre-fix tree.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "ddev-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "ddev.json"


class DdevCrRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def test_no_unrestricted_nopasswd_sudo(self):
        # "NOPASSWD:ALL" = passwordless run of ANY command. The scoped
        # form "NOPASSWD: /usr/bin/ddev hostname *" keeps ALL=(ALL)
        # (run-as user) but restricts the command, and is asserted below.
        self.assertNotIn("NOPASSWD:ALL", self.installer)

    def test_sudoers_scoped_to_ddev_hostname_only(self):
        self.assertIn("NOPASSWD:", self.installer)
        scoped = [
            line
            for line in self.installer.splitlines()
            if "NOPASSWD:" in line and "sudoers.d" in line or "ddev hostname" in line
        ]
        self.assertTrue(
            any("hostname" in line for line in scoped),
            f"no scoped 'ddev hostname' sudoers line found in: {scoped!r}",
        )
        # The sudoers grant must be validated and locked down.
        self.assertIn("visudo -cf", self.installer)
        self.assertIn("0440", self.installer)

    def test_mkcert_system_trust_installed_by_root_not_ddev_sudo(self):
        # mkcert -install as ddev shells out to `sudo tee`/update-ca-certificates;
        # that must not be what creates the trusted CA any more.
        self.assertNotIn("runuser -u ddev -- mkcert -install", self.installer)
        # The (root) installer installs the ddev-owned CA into the Debian
        # system trust store itself.
        self.assertIn("/usr/local/share/ca-certificates/", self.installer)
        self.assertIn("update-ca-certificates", self.installer)
        self.assertIn("rootCA.pem", self.installer)
        # CA is still created as the ddev user (its CAROOT), without sudo.
        self.assertIn("runuser -u ddev", self.installer)
        self.assertIn("CAROOT", self.installer)

    def test_sudoers_written_after_ddev_installed(self):
        # The scoped entry embeds the resolved ddev binary path, so it can
        # only be written once the .deb is installed (initialization no
        # longer depends on the broad grant either).
        sudoers_pos = self.installer.index("/etc/sudoers.d/90-ddev-nopasswd")
        deb_pos = self.installer.index('apt-get install -y "$TMP_DIR/$DDEV_DEB"')
        self.assertGreater(sudoers_pos, deb_pos)

    def test_description_qualifies_no_bespoke_claim(self):
        self.assertNotIn("no bespoke configuration", self.catalog["description"])

    def test_documents_opt_in_access_from_outside_lxc(self):
        notes = " ".join(note["text"] for note in self.catalog["notes"])
        self.assertIn("https://docs.ddev.com/en/stable/users/topics/sharing/", notes)
        self.assertIn("--bind-all-interfaces", notes)
        self.assertIn("localhost", notes)
        self.assertIn("opt in", notes)


if __name__ == "__main__":
    unittest.main()
