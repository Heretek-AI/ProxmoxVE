#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #707 (Networking Toolbox).

1. Major (ct/networking-toolbox.sh:9 PRRT_kwDOT3k7I87ES2YN): APP=
   "Networking Toolbox" makes core's variables() derive
   var_install="networkingtoolbox-install", but the shipped installer is
   install/networking-toolbox-install.sh. The ct script must set
   NSAPP/var_install AFTER variables() (pattern: ct/netboot-xyz.sh).
2. Major (ct/networking-toolbox.sh:42 PRRT_kwDOT3k7I87ES2Ye): the update
   stopped the service and then CLEAN_INSTALL-replaced
   /opt/networking-toolbox in place before `npm ci`/build, so a failed
   build left the app stopped with the previous runnable build gone.
   The replacement must be fetched and built in a staging directory and
   only swapped in (previous deployment kept until the new service
   starts) after the build validates.
3. Minor (networking-toolbox.json:16 PRRT_kwDOT3k7I87ES2Ys): upstream
   v1.6.0 enables analytics by default (ANALYTICS_DSN default
   https://no-track.as93.net/js/script.js, loaded by +layout.svelte on
   ordinary page loads), and this installer does not disable it. The
   metadata must not claim "no third-party calls" and must describe the
   external analytics request accurately.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "networking-toolbox.sh"
INSTALL_PATH = REPO_ROOT / "install" / "networking-toolbox-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "networking-toolbox.json"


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


class NetworkingToolboxTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_var_install_set_after_variables(self):
        variables_at = line_no(self.ct, r"^variables$")
        nsapp_at = line_no(self.ct, r'^NSAPP="networking-toolbox"$')
        install_at = line_no(self.ct, r'^var_install="\$\{NSAPP\}-install"$')
        self.assertGreater(nsapp_at, variables_at)
        self.assertGreater(install_at, variables_at)
        self.assertTrue(INSTALL_PATH.exists())

    def test_update_builds_in_staging_before_touching_live_dir(self):
        # Replacement is fetched into a staging dir, not wiped in place.
        self.assertNotIn("CLEAN_INSTALL=1", self.ct)
        stage_at = line_no(
            self.ct, r"mktemp -d /opt/\.networking-toolbox-staging\.XXXXXX"
        )
        fetch_at = line_no(self.ct, r'fetch_and_deploy_gh_release "networking-toolbox"')
        self.assertGreater(fetch_at, stage_at)
        fetch_line = self.ct.splitlines()[fetch_at - 1]
        self.assertIn('"$stage_dir"', fetch_line)
        self.assertNotIn('"/opt/networking-toolbox"', fetch_line)

    def test_service_stopped_only_after_build_validated(self):
        handler_at = line_no(self.ct, r"build/handler\.js")
        stop_at = line_no(self.ct, r"systemctl stop networking-toolbox")
        self.assertLess(handler_at, stop_at)

    def test_failed_activation_restores_previous_deployment(self):
        swap = lines_between(
            self.ct,
            r"systemctl stop networking-toolbox",
            r'msg_ok "Updated successfully!"',
        )
        # Previous deployment is set aside (not deleted) before the swap,
        # the new service must become active, and failure restores it.
        self.assertIn('mv /opt/networking-toolbox "$prev_dir"', swap)
        self.assertIn('mv "$stage_dir" /opt/networking-toolbox', swap)
        self.assertIn("is-active", swap)
        self.assertIn('mv "$prev_dir" /opt/networking-toolbox', swap)
        self.assertIn("exit 1", swap)

    def test_no_third_party_calls_claim_removed(self):
        description = self.meta["description"]
        self.assertNotIn("no third-party calls", description)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertNotIn("no third-party calls", notes)
        # The actual external request is disclosed accurately.
        combined = description + "\n" + notes
        self.assertIn("no-track.as93.net", combined)
        self.assertRegex(combined, r"NTB_ANALYTICS_(DOMAIN|DSN)=false")
        self.assertIn("analytics", combined.lower())

    def test_opt_out_rebuild_restores_and_prunes_build_deps(self):
        # The installer prunes dev dependencies after its build, so the
        # documented manual rebuild must reinstall them (npm ci, incl.
        # Vite) BEFORE build:node and prune them again afterwards.
        install = INSTALL_PATH.read_text(encoding="utf-8")
        self.assertIn("npm prune --omit=dev", install)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        ci_at = notes.index("npm ci --no-audit --no-fund")
        build_at = notes.index("npm run build:node", ci_at)
        prune_at = notes.index("npm prune --omit=dev", build_at)
        self.assertLess(ci_at, build_at)
        self.assertLess(build_at, prune_at)
        self.assertIn("Vite", notes[ci_at:build_at])

    def test_metadata_os_is_debian_capitalised(self):
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")


if __name__ == "__main__":
    unittest.main()
