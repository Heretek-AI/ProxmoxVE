"""Regression tests for Odysseus CodeRabbit remediation (PR #781).

Covers: update branch tracking the checkout (not forced main),
``setup_uv`` failure restarting the service, password-rotation text
keeping only the Settings procedure, and ``umask 077`` in the setup
subshell so ``data/auth.json`` is not world-readable.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "odysseus.sh"
INSTALL_SCRIPT = ROOT / "install" / "odysseus-install.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "odysseus.json"


class OdysseusCr781Tests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_updates_track_checkout_branch(self):
        self.assertIn('export var_odysseus_branch="${var_odysseus_branch:-}"', self.ct)
        self.assertIn("rev-parse --abbrev-ref HEAD", self.ct)

    def test_failed_setup_uv_restarts_service(self):
        self.assertIn("setup_uv || {", self.ct)
        start = self.ct.index("setup_uv || {")
        self.assertIn("systemctl start odysseus", self.ct[start : start + 400])

    def test_password_rotation_text_keeps_settings_only(self):
        self.assertNotIn("edit this file and re-run setup.py", self.install)
        self.assertNotIn("edit the file and re-run setup.py", self.install)
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        text = "\n".join(note["text"] for note in catalog["notes"])
        self.assertNotIn("or edit the file and re-run setup.py", text)
        self.assertIn("change it in Settings", text)

    def test_setup_subshell_restricts_umask(self):
        self.assertIn(
            '(cd "${APP_DIR}" && umask 077 && runuser -u odysseus', self.install
        )

    def test_invalid_explicit_branch_rejected_before_stop(self):
        # An explicit override like dev..oops must fail the update, not
        # silently fall back to main. The rejection happens before the
        # service is stopped; only an inferred detached checkout may
        # fall back to main.
        self.assertIn("Invalid var_odysseus_branch", self.ct)
        reject = self.ct.index("Invalid var_odysseus_branch")
        stop = self.ct.index("Stopping Service")
        self.assertLess(reject, stop)
        fallback = self.ct.index('|| branch="main"')
        self.assertLess(fallback, reject)

    def test_ct_footer_scheme_less_and_no_backtick_comment(self):
        # Sonar shell:S5332: Odysseus serves plain HTTP on 7000, so
        # the completion banner prints the address scheme-less; the
        # loopback status probe stays exempt and unchanged. Sonar
        # shell:S7689: the branch-tracking comment used backticks
        # around 'dev', which Sonar reads as command substitution -
        # the comment now uses single quotes.
        self.assertNotIn("http://${IP}:7000", self.ct)
        self.assertIn("${IP}:7000", self.ct)
        self.assertIn("http://127.0.0.1:7000/api/auth/status", self.ct)
        self.assertNotIn("a `dev` install", self.ct)
        self.assertIn("a 'dev' install", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_explicit_branch_persisted_on_checkout(self):
        # var_odysseus_branch=dev on an existing main checkout must move
        # the local branch to dev, so a later bare update tracks dev
        # instead of the stale local main name.
        self.assertIn("switch", self.ct)
        switch = self.ct.index('git -C "${app_home}" switch')
        stop = self.ct.index("Stopping Service")
        self.assertLess(stop, switch)


if __name__ == "__main__":
    unittest.main()
