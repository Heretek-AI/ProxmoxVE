#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #686 (DDEV).

Static contract tests: the installer runs only inside a fresh LXC, so the
properties under test (scoped sudoers, root-performed mkcert system-trust
install, documented opt-in sharing access) are asserted on the script and
JSON sources. Each assertion fails on the pre-fix tree.

Round 4 (test quality): the sudoers assertions select the statement that
actually writes the grant (the ``printf`` redirected to ``sudoers.d``) —
comments/progress messages mentioning ``ddev hostname`` must not satisfy
them; the unrestricted-grant check is whitespace-normalized; and the
``mkcert -install`` ban matches the continued ``runuser -u ddev -- env
CAROOT=... mkcert`` invocation with its ``env`` assignments flattened.
"""

from __future__ import annotations

import json
import re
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

    def _sudoers_grant_lines(self) -> list[str]:
        # The statement that actually writes the grant: a printf whose
        # output is redirected to the sudoers.d file. Comments and
        # progress messages that merely mention "ddev hostname" (msg_info
        # lines, explanatory comments) never match this selection.
        return [
            line
            for line in self.installer.splitlines()
            if "printf" in line and "/etc/sudoers.d/90-ddev-nopasswd" in line
        ]

    def _flattened_installer(self) -> str:
        # Join backslash-continued lines so a multi-line invocation
        # (runuser ... env CAROOT=... mkcert ...) matches as one command.
        return self.installer.replace("\\\n", " ")

    def test_no_unrestricted_nopasswd_sudo(self):
        # "NOPASSWD:ALL" = passwordless run of ANY command. The scoped
        # form "NOPASSWD: /usr/bin/ddev hostname *" keeps ALL=(ALL)
        # (run-as user) but restricts the command, and is asserted below.
        # Whitespace-normalized: "NOPASSWD: ALL" (or tabs/extra spaces)
        # must not slip past a literal "NOPASSWD:ALL" check.
        compact = re.sub(r"\s+", "", self.installer)
        self.assertNotIn("NOPASSWD:ALL", compact)

    def test_sudoers_scoped_to_ddev_hostname_only(self):
        grant_lines = self._sudoers_grant_lines()
        self.assertTrue(
            grant_lines,
            "no printf writing /etc/sudoers.d/90-ddev-nopasswd found",
        )
        grant = "\n".join(grant_lines)
        # The grant itself — not a comment or progress message — scopes
        # sudo to "<resolved ddev binary> hostname *" for user ddev.
        self.assertIn("ddev ALL=(ALL)", grant)
        self.assertRegex(grant, r"NOPASSWD:\s*%s\s+hostname\s+\*")
        # The sudoers grant must be validated and locked down.
        self.assertIn("visudo -cf", self.installer)
        self.assertIn("0440", self.installer)

    def test_mkcert_system_trust_installed_by_root_not_ddev_sudo(self):
        # mkcert -install as ddev shells out to `sudo tee`/update-ca-certificates;
        # that must not be what creates the trusted CA any more. Forbidden
        # even through the installer's `runuser -u ddev -- env CAROOT=...`
        # form: flatten continuations and skip its env assignments.
        flat = self._flattened_installer()
        self.assertIsNone(
            re.search(
                r"runuser\s+-u\s+ddev\s+--\s+"
                r"(?:env\s+(?:[A-Za-z_][A-Za-z0-9_]*=\S+\s+)*)?"
                r"mkcert\s+-install\b",
                flat,
            ),
            "mkcert -install must not run as the ddev user",
        )
        # The current certificate-generation invocation stays allowed:
        # env CAROOT=... mkcert -cert-file ... (no -install).
        self.assertRegex(
            flat,
            r"runuser\s+-u\s+ddev\s+--\s+env\s+CAROOT=\S+\s+mkcert\s+-cert-file\b",
        )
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
