#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #760 (ownCloud Infinite Scale).

1. ct/ocis.sh APP="ownCloud Infinite Scale": core derives NSAPP by
   lowercasing APP and removing spaces, so the default install sought
   install/owncloudinfinitescale-install.sh while the PR adds
   install/ocis-install.sh. NSAPP/var_install must be pinned to "ocis"
   after variables() (albyhub/keto pattern).
2. A failed post-update start left ocis stopped forever: the updater
   recorded the new version before starting, so the next run's release
   check reported "no update" and skipped its `systemctl start`. The ct
   script must recover (start the service) on the no-update path when
   the service is down, and ocis-update must write version markers only
   after a successful start.
3. LAN instructions named only PROXY_HTTP_ADDR; changing only the bind
   leaves OCIS_URL=https://localhost:9200 as the OIDC issuer. Completion
   output must name both settings.
4. The updater renamed over /opt/ocis/ocis and its EXIT trap merely
   restarted the service with the NEW binary on failure, contradicting
   the documented previous-binary guarantee. The previous binary (and
   version markers) must be preserved until startup succeeds and
   restored on failure; the frontend note must scope the guarantee to
   pre-swap failures / restored-on-startup-failure.
5. The readiness probe hit a fixed https://127.0.0.1:9200/ endpoint; a
   configured LAN bind or non-default port never answers there. The probe
   must be derived from ocis_bind (wildcard -> loopback, port preserved).
6. install/ocis-install.sh also gained the Heretek installer bootstrap
   header (COMMUNITY_SCRIPTS_URL before the guest source line).
"""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "ocis.sh"
INSTALL_PATH = REPO_ROOT / "install" / "ocis-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "ocis.json"


def extract_update_script(text: str) -> str:
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start)
    return text[start:end]


def extract_helper(text: str) -> str:
    start = text.index(">/usr/local/bin/ocis-update\n") + len(
        ">/usr/local/bin/ocis-update\n"
    )
    end = text.index("\nEOF\nchmod +x /usr/local/bin/ocis-update", start)
    return text[start:end] + "\n"


class OcisCrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.update = extract_update_script(cls.ct)
        cls.helper = extract_helper(cls.install)

    def test_nsapp_pinned_after_variables(self):
        variables_at = self.ct.index("\nvariables\n")
        nsapp_at = self.ct.index('NSAPP="ocis"', variables_at)
        self.assertIn('var_install="${NSAPP}-install"', self.ct[nsapp_at:])
        self.assertTrue((REPO_ROOT / "install" / "ocis-install.sh").exists())

    def test_no_update_path_recovers_stopped_service(self):
        self.assertIn("update_rc", self.update)
        # rc=1 (no update) with the service down must attempt a start.
        self.assertIn("is-active --quiet ocis", self.update)
        self.assertIn("No update available; starting", self.update)
        # Non-0/non-1 release-check failures propagate, not exit 0.
        self.assertIn('exit "${update_rc}"', self.update)

    def test_completion_output_names_ocis_url(self):
        tail = self.ct[self.ct.index('msg_ok "Completed Successfully!') :]
        self.assertIn("OCIS_URL=https://<lan-address>:9200", tail)
        self.assertIn("PROXY_HTTP_ADDR=<lan-address>:9200", tail)

    def test_helper_preserves_previous_binary_until_startup(self):
        # Backup is taken before the swap rename.
        backup_at = self.helper.index(
            "failed to preserve installed ownCloud Infinite Scale binary"
        )
        swap_at = self.helper.index("mv -f /opt/ocis/ocis.new /opt/ocis/ocis")
        self.assertLess(backup_at, swap_at)
        # Failure path restores the previous binary from the backup.
        self.assertIn("restoring previous ownCloud Infinite Scale binary", self.helper)
        self.assertIn('cp -a "${previous_dir}/ocis" /opt/ocis/ocis', self.helper)
        # Version markers are written only after the successful start.
        start_at = self.helper.index("if ! systemctl start ocis; then")
        marker_at = self.helper.index('echo "${version}" >/opt/ocis/VERSION')
        self.assertLess(start_at, marker_at)
        # The old trap merely restarted the (new) binary.
        self.assertNotIn("restart_stopped_service", self.helper)

    def test_helper_header_and_installer_bootstrap(self):
        self.assertTrue(
            self.helper.startswith("#!/usr/bin/env bash"),
            "ocis-update helper must start with its shebang",
        )
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)

    def test_readiness_probe_derived_from_configured_bind(self):
        self.assertNotIn("https://127.0.0.1:9200/", self.install)
        self.assertIn("ocis_bind", self.install)
        self.assertIn("ocis_probe_url", self.install)
        # Wildcard binds map to loopback for the probe.
        self.assertIn("0.0.0.0", self.install)

    def test_json_scopes_previous_binary_guarantee(self):
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn(
            "download/verification failures leave the running binary untouched", notes
        )
        self.assertIn("startup failure restores the previous binary", notes)
        self.assertNotIn("a failed update leaves the previous binary serving", notes)

    def test_scripts_are_syntactically_valid(self):
        for p in (CT_PATH, INSTALL_PATH):
            r = subprocess.run(["bash", "-n", str(p)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{p}: {r.stderr}")
        # The extracted helper must parse too.
        import tempfile, os

        with tempfile.TemporaryDirectory() as td:
            h = Path(td) / "ocis-update"
            h.write_text(self.helper, encoding="utf-8")
            r = subprocess.run(["bash", "-n", str(h)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)


if __name__ == "__main__":
    unittest.main()
