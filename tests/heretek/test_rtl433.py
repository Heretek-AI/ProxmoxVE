#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #706 (RTL433).

1. Major (ct/rtl433.sh:45 PRRT_kwDOT3k7I87ESwBD): update_script stopped the
   service BEFORE downloading/verifying the replacement, so a failed
   download (line 49) or digest fetch (line 53) exited via the ERR trap
   with reception stopped and no restart. Download, digest-verify,
   unpack and run-check the staged binary BEFORE stopping the service;
   failures after the stop must restart the old service.
2. Major (ct/rtl433.sh:87 PRRT_kwDOT3k7I87ESwBO): `cp ... && chmod ...`
   does not abort under set -e when cp fails (cp is not the last command
   in the && list), so line 88 still moved a partial .new over the
   working binary. The copy+chmod step must be guarded; the rename may
   only happen after both succeed, and failure must remove .new.
3. Minor (rtl433.json:26 PRRT_kwDOT3k7I87ESwBW): metadata os must be
   "Debian" (case-sensitive lookup in the metadata editor).
4. Major (install/rtl433-install.sh:85 PRRT_kwDOT3k7I87ESwBd): the config
   heredoc embedded `$(rtl_433 -h)` via PATH, but /opt/rtl433 is not on
   PATH and no link is created, so the substitution returned 127; under
   catch_errors (set -E + ERR trap) that wrote the install-failed flag
   for a successful install. The heredoc must not run rtl_433 at all.
5. Minor (install/rtl433-install.sh:97 PRRT_kwDOT3k7I87ESwB9): in
   rtl_433 25.12 `output log` prints diagnostic records only (its filter
   drops decoded events lacking src/lvl/msg, src/output_log.c), so the
   journal never shows decoded events. Add `output json` for events.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "rtl433.sh"
INSTALL_PATH = REPO_ROOT / "install" / "rtl433-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "rtl433.json"


def line_no(text: str, pattern: str) -> int:
    for i, line in enumerate(text.splitlines(), start=1):
        if re.search(pattern, line):
            return i
    raise AssertionError(f"pattern not found: {pattern!r}")


class Rtl433Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_service_stopped_only_after_replacement_verified(self):
        stop_at = line_no(self.ct, r"systemctl stop rtl433")
        # Download, digest verification, unpack and the staged run check
        # all happen before the service is stopped.
        for pat in (
            r'curl -fsSL --proto \'=https\' -o "\$\{tmpdir\}/\$\{asset\}"',
            r"expected=\"\$\(curl -fsSL",
            r"sha256sum \"\$\{tmpdir\}/\$\{asset\}\"",
            r"unzip -q \"\$\{tmpdir\}/\$\{asset\}\"",
            r'"\$\{stage\}/rtl_433" -V',
        ):
            self.assertLess(line_no(self.ct, pat), stop_at, pat)
        # No failure branch before the stop may (re)start the service:
        # it was never stopped on those paths.
        pre_stop = "\n".join(self.ct.splitlines()[: stop_at - 1])
        self.assertNotIn("systemctl start rtl433", pre_stop)

    def test_copy_is_guarded_and_failure_preserves_binary(self):
        self.assertRegex(
            self.ct,
            r'if ! cp "\$\{stage\}/rtl_433" "/opt/rtl433/rtl_433\.new"',
        )
        # The unguarded cp && chmod && unconditional mv sequence is gone.
        self.assertNotRegex(self.ct, r"cp .*rtl_433\.new.* && chmod")
        guard_at = line_no(self.ct, r'if ! cp "\$\{stage\}/rtl_433"')
        mv_at = line_no(self.ct, r'mv "/opt/rtl433/rtl_433\.new" "/opt/rtl433/rtl_433"')
        self.assertGreater(mv_at, guard_at)
        guard_block = "\n".join(self.ct.splitlines()[guard_at - 1 : mv_at - 1])
        # On copy failure: .new removed, old service restarted, nonzero exit.
        self.assertIn("rm -f /opt/rtl433/rtl_433.new", guard_block)
        self.assertIn("systemctl start rtl433", guard_block)
        self.assertIn("exit 1", guard_block)

    def test_metadata_os_is_debian_capitalised(self):
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")

    def test_installer_config_heredoc_runs_no_rtl433(self):
        self.assertNotIn("$(rtl_433", self.install)

    def test_config_emits_events_to_journal(self):
        self.assertRegex(self.install, r"(?m)^output json$")
        # Diagnostic log output is retained alongside the event output.
        self.assertRegex(self.install, r"(?m)^output log$")


if __name__ == "__main__":
    unittest.main()
