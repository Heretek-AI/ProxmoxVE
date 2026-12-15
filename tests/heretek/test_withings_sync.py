#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #703 (withings-sync).

1. Major (ct/withings-sync.sh:19 PRRT_kwDOT3k7I87ES39W): APP="Withings Sync"
   makes core's variables() derive var_install="withingssync-install", but
   the shipped installer is install/withings-sync-install.sh. The ct script
   must set NSAPP/var_install AFTER variables() (pattern: ct/netboot-xyz.sh).
2. Major (ct/withings-sync.sh:62 PRRT_kwDOT3k7I87ES39f) +
   Major (ct/withings-sync.sh:75 PRRT_kwDOT3k7I87ES39l): a bare mktemp path
   is suffixless (0600, root-owned), and pip rejects suffixless wheels and
   any name that is not the complete wheel filename. The wheel must be
   staged as $WHEEL_DIR/$WHEEL_NAME and the staging dir handed to the
   withings user (after SHA-256 verification) before pip runs as withings.
   Same staging applies in install/withings-sync-install.sh.
3. Major (ct/withings-sync.sh:100 PRRT_kwDOT3k7I87ES39q): the documented
   interactive authorization run passes only HOME; upstream 6.1.0 reads
   credentials from the process environment (or /run/secrets), never from
   /opt/withings-sync/withings-sync.env. Every documented interactive/manual
   run must load the env file into the process environment.
4. Minor (withings-sync.json:25 PRRT_kwDOT3k7I87ES39v): metadata os must be
   "Debian" (case-sensitive lookup in the metadata editor / site config).
5. Minor (withings-sync.json:44 PRRT_kwDOT3k7I87ES390): --to-json/--to-fit
   only select a format (and need --output to write a file); they do not
   disable uploads. Local-only export needs --no-upload.
6. Major (withings-sync-install.sh:114 PRRT_kwDOT3k7I87ES395): the timer
   OnCalendar `*:0/3:00` repeats 0/3 in the MINUTE field (every 3 minutes),
   not every 3 hours. Must be `*-*-* 00/3:00:00` in installer and JSON.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "withings-sync.sh"
INSTALL_PATH = REPO_ROOT / "install" / "withings-sync-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "withings-sync.json"


def line_no(text: str, pattern: str) -> int:
    for i, line in enumerate(text.splitlines(), start=1):
        if re.search(pattern, line):
            return i
    raise AssertionError(f"pattern not found: {pattern!r}")


class WithingsSyncTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_var_install_set_after_variables(self):
        variables_at = line_no(self.ct, r"^variables$")
        nsapp_at = line_no(self.ct, r'^NSAPP="withings-sync"$')
        install_at = line_no(self.ct, r'^var_install="\$\{NSAPP\}-install"$')
        self.assertGreater(nsapp_at, variables_at)
        self.assertGreater(install_at, variables_at)
        self.assertTrue(INSTALL_PATH.exists())

    def test_wheel_staged_with_complete_filename(self):
        # No bare suffixless mktemp staging in either script.
        for name, text in (("ct", self.ct), ("install", self.install)):
            self.assertNotRegex(text, r"WHEEL_TMP=\$\(mktemp\)", name)
            self.assertRegex(text, r"mktemp -d", name)
        # ct: staged path keeps the full wheel basename from PyPI.
        self.assertRegex(self.ct, r'WHEEL_TMP="\$\{WHEEL_DIR\}/\$\{WHEEL_NAME\}"')
        # install: staged path keeps the pinned full wheel filename.
        self.assertRegex(
            self.install, r'WHEEL_TMP="\$\{WHEEL_DIR\}/\$\{WITHINGS_WHEEL\}"'
        )

    def test_wheel_handed_to_withings_user_before_pip(self):
        for name, text in (("ct", self.ct), ("install", self.install)):
            chown_at = line_no(text, r"chown -R withings:withings \"\$WHEEL_DIR\"")
            pip_at = line_no(text, r"pip\"? install")
            self.assertLess(chown_at, pip_at, name)
            # Ownership transfer happens only after checksum verification.
            verify_at = line_no(text, r"sha256sum -c")
            self.assertGreater(chown_at, verify_at, name)

    def test_documented_runs_load_env_file(self):
        # Every documented interactive/manual invocation must source the
        # env file so credentials reach the process environment.
        for name, text in (
            ("ct", self.ct),
            ("install", self.install),
            ("json", JSON_PATH.read_text(encoding="utf-8")),
        ):
            self.assertIn(". /opt/withings-sync/withings-sync.env", text, name)
        # The systemd service path (EnvironmentFile) is unchanged.
        self.assertIn(
            "EnvironmentFile=-/opt/withings-sync/withings-sync.env", self.install
        )

    def test_metadata_os_is_debian_capitalised(self):
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")

    def test_export_flags_documented_accurately(self):
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("--to-json --no-upload", notes)
        self.assertIn("--to-fit", notes)
        self.assertNotIn("instead of uploading", notes)

    def test_timer_repeats_every_three_hours(self):
        self.assertIn("OnCalendar=*-*-* 00/3:00:00", self.install)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("00/3:00:00", notes)
        for name, text in (("install", self.install), ("json-notes", notes)):
            self.assertNotIn("*:0/3", text, name)


if __name__ == "__main__":
    unittest.main()
