#!/usr/bin/env python3
"""Static regression tests for CodeRabbit remediation on PR #797.

Behavioural ordering (pull before stop, stop-failure abort, snapshot
failure recovery) is covered functionally in test_bettershift.py;
these contract assertions pin the installer/catalogue surface:
TRUSTED_PROXY_HEADER=none for direct installs and explicit
env-prefixed catalogue instructions for version/timezone (the
catalogue builders ignore app_vars).
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "bettershift-install.sh"
CT = REPO_ROOT / "ct" / "bettershift.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "bettershift.json"


class TestBetterShiftCrRemediation(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.catalog = json.loads(CATALOG.read_text())

    def test_trusted_proxy_header_none_for_direct_access(self) -> None:
        self.assertIn("TRUSTED_PROXY_HEADER=none", self.installer)
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertIn("TRUSTED_PROXY_HEADER=none", notes)
        # Enabling a proxy header is conditioned on BOTH: the proxy
        # overwrites the header on every request AND direct port-3000
        # access is blocked (the installer publishes 3000 on all
        # interfaces, so direct clients could spoof the header).
        self.assertIn(
            "only after the proxy overwrites that header on every "
            "request and port 3000 is blocked for direct clients",
            notes,
        )

    def test_ct_footer_scheme_less_and_no_repeated_empty_literal(self) -> None:
        # Sonar shell:S5332: BetterShift serves plaintext HTTP, so the
        # footer address is printed scheme-less (the installer health
        # probes use the exempt loopback host). Sonar shell:S1192: the
        # footer is built with printf -v and CL_RESET hoisted, so no
        # empty string literal is repeated per line.
        self.assertNotIn("http://${IP}:3000", self.ct)
        self.assertIn("'%s%s%s%s:3000%s'", self.ct)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("http://127.0.0.1:3000/api/health", self.installer)
        self.assertNotIn("NOSONAR", self.ct)

    def test_catalogue_notes_give_env_prefixed_commands(self) -> None:
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertIn(
            "var_bettershift_version=v3.3.0 var_bettershift_tz=Europe/Berlin", notes
        )
        self.assertIn("ct/bettershift.sh", notes)


if __name__ == "__main__":
    unittest.main()
