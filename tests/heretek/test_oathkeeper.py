#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #704 (Ory Oathkeeper).

1. Major (PRRT_kwDOT3k7I87ESmwz): APP="Ory Oathkeeper" makes core's
   variables() derive NSAPP="oryoathkeeper" / var_install=
   "oryoathkeeper-install", but the shipped installer is
   install/oathkeeper-install.sh. The ct script must set NSAPP/var_install
   AFTER variables() (pattern: ct/netboot-xyz.sh, #662).
2. Major (PRRT_kwDOT3k7I87ESmw6): update_script stopped the service BEFORE
   downloading/verifying the new release, so a failed download left the
   service stopped. The update must stage+verify (oathkeeper-deploy)
   before touching the service, propagate deploy failure without stopping
   it, and retry/report if the post-update restart fails.
3. Minor (PRRT_kwDOT3k7I87ESmxB): frontend metadata os must be "Debian".
4. Minor (PRRT_kwDOT3k7I87ESmxH): merely adding an allow rule alongside
   the shipped deny-all rule makes matching requests hit two rules and
   be rejected (ErrMatchesMoreThanOneRule). The JSON note and the sample
   config must document replacing/removing deny-all when adding allow
   rules.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "oathkeeper.sh"
INSTALL_PATH = REPO_ROOT / "install" / "oathkeeper-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "oathkeeper.json"
INSTALLER_PATH = REPO_ROOT / "install" / "oathkeeper-install.sh"


def line_no(text: str, pattern: str) -> int:
    for i, line in enumerate(text.splitlines(), start=1):
        if re.search(pattern, line):
            return i
    raise AssertionError(f"pattern not found: {pattern!r}")


def lines_between(text: str, start_pat: str, end_pat: str) -> str:
    lines = text.splitlines()
    start = line_no(text, start_pat) - 1
    end = line_no(text, end_pat) - 1
    return "\n".join(lines[start:end])


class OathkeeperTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_var_install_set_after_variables(self):
        variables_at = line_no(self.ct, r"^variables$")
        nsapp_at = line_no(self.ct, r'^NSAPP="oathkeeper"$')
        install_at = line_no(self.ct, r'^var_install="\$\{NSAPP\}-install"$')
        self.assertGreater(nsapp_at, variables_at)
        self.assertGreater(install_at, variables_at)
        # The derived name must resolve to the real installer file, not
        # the APP-derived "oryoathkeeper-install".
        self.assertTrue(INSTALLER_PATH.exists())

    def test_update_deploys_before_stopping_service(self):
        deploy_at = line_no(self.ct, r"oathkeeper-deploy.*CHECK_UPDATE_RELEASE")
        # No service stop before the staged download+verify.
        for i, line in enumerate(self.ct.splitlines(), start=1):
            if re.search(r"systemctl stop oathkeeper", line):
                self.assertGreater(
                    i,
                    deploy_at,
                    "systemctl stop must not precede oathkeeper-deploy",
                )
        restart_at = line_no(self.ct, r"systemctl (restart|stop) oathkeeper")
        self.assertGreater(restart_at, deploy_at)

    def test_update_deploy_failure_propagates_service_untouched(self):
        between = lines_between(
            self.ct,
            r"oathkeeper-deploy.*CHECK_UPDATE_RELEASE",
            r'msg_ok "Updated \$\{APP\} to \$\{CHECK_UPDATE_RELEASE\}"',
        )
        self.assertIn("msg_error", between)
        self.assertIn("exit 1", between)
        self.assertIn("service left running", between)

    def test_update_restart_failure_is_retried_and_reported(self):
        between = lines_between(
            self.ct,
            r"systemctl (restart|start) oathkeeper",
            r'msg_ok "Updated successfully!"',
        )
        # A failed (re)start must be attempted again and/or reported with
        # a non-zero exit, never followed blindly by the success message.
        self.assertTrue(
            "systemctl start oathkeeper" in between or "is-active" in between,
            between,
        )
        self.assertIn("msg_error", between)
        self.assertIn("exit 1", between)

    def test_deploy_verifies_staged_binary_before_swap(self):
        sha_at = line_no(self.install, r"sha256sum -c")
        tar_at = line_no(self.install, r"tar -xzf")
        smoke_at = line_no(
            self.install,
            r'oathkeeper\.new" --help|extracted/oathkeeper" --help',
        )
        swap_at = line_no(
            self.install,
            r"mv -f /opt/oathkeeper/oathkeeper\.new /opt/oathkeeper/oathkeeper",
        )
        self.assertLess(sha_at, swap_at)
        self.assertLess(tar_at, swap_at)
        self.assertLess(smoke_at, swap_at)

    def test_json_os_is_debian_capitalised(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        resources = data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")

    def test_deny_all_overlap_documented_in_json(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("ErrMatchesMoreThanOneRule", notes)
        self.assertRegex(notes, r"(?i)deny-all")
        self.assertRegex(
            notes, r"(?i)(remove|replace).*deny-all|deny-all.*(remove|replace)"
        )

    def test_deny_all_overlap_documented_in_sample_config(self):
        self.assertIn("ErrMatchesMoreThanOneRule", self.install)
        self.assertRegex(
            self.install,
            r"(?i)(remove|replace)[^\n]*deny-all|deny-all[^\n]*(remove|replace)",
        )


if __name__ == "__main__":
    unittest.main()
