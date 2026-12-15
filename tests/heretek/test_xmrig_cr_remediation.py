#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #750 (XMRig).

POLICY (unchanged): idle by default -- placeholder pool, empty
wallet, service created but NOT enabled. Nothing here enables
mining defaults.

1. Upstream v6.27.0 SHA256SUMS lists the asset binary-mode
   ("*xmrig-...tar.gz" in field 2); both checksum selectors must
   accept an optional leading "*" and stay fail-closed (missing
   entry -> empty digest -> sha256sum --check fails).
2. donate-level: 0 is rejected by 6.27.0 (level stays at the 1%
   default) and the donation idle timer starts at service launch,
   not on a primary-pool job. Installer comments, ct footer and
   JSON notes must not claim the unchanged config "mines nothing /
   no donation occurs" once started; they may only claim that
   while the service is stopped/disabled.
3. Bootstrap thread assessed as NOT applicable to install/:
   install scripts run inside the container via FUNCTIONS_FILE_PATH
   injection (canonical pattern, e.g. install/ztnet-install.sh);
   the COMMUNITY_SCRIPTS_URL/build.func bootstrap belongs to ct/.
   This test guards that canonical shape so it is not "fixed"
   into a broken one.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "xmrig.sh"
INSTALL_PATH = REPO_ROOT / "install" / "xmrig-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "xmrig.json"
ASSET = "xmrig-6.27.0-linux-static-x64.tar.gz"


def _awk_program(text: str) -> str:
    match = re.search(r"awk -v f=\"\$\{XMRIG_ASSET\}\" '([^']+)'", text)
    if match is None:
        raise AssertionError("checksum awk selector not found")
    return match.group(1)


class XmrigCrRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        catalog = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.catalog = catalog
        cls.notes = "\n".join(note["text"] for note in catalog["notes"])

    def test_checksum_selector_accepts_binary_marker(self):
        if shutil.which("awk") is None:
            self.skipTest("awk not available")
        sums = "a" * 64 + "  other.tar.gz\n" + "b" * 64 + " *" + ASSET + "\n"
        plain = "c" * 64 + "  " + ASSET + "\n"
        for text in (self.ct, self.install):
            program = _awk_program(text)
            for sums_text, expected in (
                (sums, "b" * 64),
                (plain, "c" * 64),
                ("d" * 64 + "  missing.tar.gz\n", ""),
            ):
                proc = subprocess.run(
                    ["awk", "-v", f"f={ASSET}", program],
                    input=sums_text,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertEqual(proc.stdout.strip(), expected)

    def test_idle_default_policy_preserved(self):
        # Placeholder pool + empty wallet, service NOT enabled.
        self.assertIn('"url": "127.0.0.1:3333"', self.install)
        self.assertIn('"user": ""', self.install)
        self.assertIn('"donate-level": 0', self.install)
        # No executable systemctl enable/start of xmrig (comments and
        # operator instructions mentioning the command are fine).
        self.assertIsNone(
            re.search(
                r"^\s*(?:\$STD\s+)?systemctl\s+(?:enable|start)\b[^\n]*xmrig",
                self.install,
                re.M,
            )
        )
        # Updater only starts the service when already enabled.
        self.assertIn("is-enabled --quiet xmrig", self.ct)

    def test_donation_disclosure_corrected(self):
        for text in (self.install, self.notes, self.ct):
            self.assertNotIn("nothing mines at all, so no donation", text)
            self.assertNotIn("a live run only retries", text)
            self.assertNotIn("The idle default never mines", text)
            self.assertNotIn("nothing mines. donate-level is set to 0, but", text)
        # Accurate replacement claims present.
        self.assertIn("rejects 0", self.install)
        self.assertIn("does not wait for the primary", self.install)
        self.assertIn("only while the service is stopped", self.install)
        self.assertIn("rejects 0", self.notes)
        self.assertIn("starts at launch", self.notes)
        self.assertIn("unchanged placeholder config", self.notes)
        self.assertIn("donation can connect", self.ct)

    def test_install_header_uses_canonical_injection(self):
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        # build.func bootstrap is a ct/-side (host) contract; sourcing
        # it in the in-container install script is not done by any
        # install/*-install.sh (canonical: install/ztnet-install.sh).
        install_head = "\n".join(self.install.splitlines()[:15])
        self.assertIsNone(re.search(r"(?:source|\.)[^\n]*build\.func", install_head))
        # The ct script DOES carry the required bootstrap.
        ct_head = "\n".join(self.ct.splitlines()[:6])
        self.assertIn("COMMUNITY_SCRIPTS_URL", ct_head)
        self.assertIn("community-scripts/core", ct_head)


if __name__ == "__main__":
    unittest.main()
