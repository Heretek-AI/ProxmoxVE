#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #701 (Ory Hydra).

1. Major (PRRT_kwDOT3k7I87ES8aO): APP="Ory Hydra" made core derive
   install/oryhydra-install.sh. Already fixed in 101065d57 by setting
   APP="Hydra"; this test guards against regression (#662/#704 pattern).
2. Major (PRRT_kwDOT3k7I87ES8aX): check_for_gh_release returns the RAW
   tag (v26.2.0) but update_script compared it against "26.2.0" AFTER
   stopping Hydra, always refusing the pinned release. The tag must be
   normalized (${CHECK_UPDATE_RELEASE#v}) once, pin-checked before the
   service is touched, and the release staged+verified (temp extract,
   smoke test, atomic swap) before any restart; a failed
   download/verify must leave the service running unchanged.
3. Major (PRRT_kwDOT3k7I87ES8ad): /opt/hydra was created 0755 (umask
   022), leaving the system-secret file briefly world-readable and the
   SQLite database readable by any local account despite hydra.yaml
   being chmod 600 later. The directory must be 0700 before any state
   is written.
4. Minor (PRRT_kwDOT3k7I87ES8al): neither the installer nor the update
   path recorded the installed version, but check_for_gh_release reads
   $HOME/.hydra — a fresh install therefore looked "not installed" on
   every update attempt. Both paths must write the normalized stamp.
Same-class (#704/#700): metadata os must be the editor's exact
"Debian"; logo URL 404s live (hydra.webp absent from selfhst/icons),
so logo must be null.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "hydra.sh"
INSTALL_PATH = REPO_ROOT / "install" / "hydra-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "hydra.json"
INSTALLER_PATH = REPO_ROOT / "install" / "hydra-install.sh"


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


class HydraTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    # -- thread 1: APP slug (already fixed; guard) ------------------------
    def test_app_resolves_to_supplied_installer(self):
        assignments = [
            line for line in self.ct.splitlines() if re.match(r'^APP="[^"]*"$', line)
        ]
        self.assertEqual(assignments, ['APP="Hydra"'])
        self.assertTrue(INSTALLER_PATH.exists())

    # -- thread 2: normalize tag, pin-check before touching service -------
    def test_release_tag_normalized_before_pin_check(self):
        normalize_at = line_no(
            self.ct, r'RELEASE_VERSION="\$\{CHECK_UPDATE_RELEASE#v\}"'
        )
        pin_at = line_no(self.ct, r'\[\[ "\$RELEASE_VERSION" != "26\.2\.0" \]\]')
        install_at = line_no(self.ct, r'hydra_install_release "\$RELEASE_VERSION"')
        self.assertLess(normalize_at, pin_at)
        self.assertLess(pin_at, install_at)
        # No stop/start dance around the pin refusal anymore.
        between = lines_between(
            self.ct,
            r'\[\[ "\$RELEASE_VERSION" != "26\.2\.0" \]\]',
            r'hydra_install_release "\$RELEASE_VERSION"',
        )
        self.assertNotIn("systemctl", between)

    def test_release_staged_and_verified_before_swap(self):
        helper = lines_between(
            self.ct,
            r"function hydra_install_release",
            r"function update_script",
        )
        # Extracts to a staging dir, smoke-tests, then atomic .new+mv.
        self.assertIn('tar -xzf "$tarball" -C "$staged"', helper)
        self.assertIn("--help", helper)
        self.assertIn("/opt/hydra/hydra.new", helper)
        self.assertIn("mv -f /opt/hydra/hydra.new /opt/hydra/hydra", helper)
        self.assertNotIn('tar -xzf "$tarball" -C /opt/hydra', helper)

    def test_deploy_failure_leaves_service_running(self):
        between = lines_between(
            self.ct,
            r'hydra_install_release "\$RELEASE_VERSION"',
            r'msg_ok "Updated \$\{APP\} to \$\{RELEASE_VERSION\}"',
        )
        self.assertIn("service left running on previous version", between)
        self.assertIn("exit 1", between)
        # The service is never stopped before the staged deploy.
        self.assertNotRegex(self.ct, r"systemctl stop hydra")

    def test_restart_failure_is_retried_and_reported(self):
        between = lines_between(
            self.ct,
            r"systemctl restart hydra",
            r'msg_ok "Started Service"',
        )
        self.assertIn("systemctl start hydra", between)
        self.assertIn("is-active", between)

    # -- thread 3: private data dir before state -------------------------
    def test_data_dir_private_before_writing_state(self):
        mkdir_at = line_no(self.install, r"install -d -m 0700 /opt/hydra")
        yaml_at = line_no(self.install, r"cat <<EOF >/opt/hydra/hydra\.yaml")
        self.assertLess(mkdir_at, yaml_at)
        self.assertNotRegex(self.install, r"mkdir -p /opt/hydra")

    # -- thread 4: version stamp -----------------------------------------
    def test_version_stamp_written_on_install_and_update(self):
        self.assertRegex(
            self.install,
            r'printf \'%s\\n\' "\$HYDRA_VERSION" >"\$\{HOME\}/\.hydra"',
        )
        self.assertRegex(
            self.ct,
            r'printf \'%s\\n\' "\$RELEASE_VERSION" >"\$\{HOME\}/\.hydra"',
        )
        # Update stamp is written only after the service is started.
        stamp_at = line_no(
            self.ct, r'printf \'%s\\n\' "\$RELEASE_VERSION" >"\$\{HOME\}/\.hydra"'
        )
        started_at = line_no(self.ct, r'msg_ok "Started Service"')
        self.assertGreater(stamp_at, started_at)

    # -- same-class: os casing + logo ------------------------------------
    def test_metadata_os_and_logo(self):
        resources = self.data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertIsNone(self.data["logo"])


if __name__ == "__main__":
    unittest.main()
