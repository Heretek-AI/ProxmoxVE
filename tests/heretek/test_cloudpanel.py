#!/usr/bin/env python3
"""Static contract tests for the CloudPanel CE LXC installer (issue #408).

The design constraints under test, all verified against upstream's
official CE v2 installer (https://installer.cloudpanel.io/ce/v2/install.sh):

1. Pinned script execution only: the installer is downloaded to a file
   over HTTPS, verified against the SHA-256 upstream publishes in its
   docs with `sha256sum -c`, and only then executed. No floating
   `curl … | bash` anywhere in the install or update paths.
2. Unattended install: the upstream script contains no interactive
   prompts (verified: no `read` prompts) and reads the database engine
   from DB_ENGINE, so the run is `DB_ENGINE=MYSQL_8.4 SWAP=false bash
   install.sh` with stdin closed by the harness contract. SWAP=false
   because an LXC guest cannot manage a host swapfile.
3. No credential is seeded: upstream creates the first admin user in
   the browser on first access, so there is no default password and
   the catalogue JSON reports null credentials honestly.
4. Readiness is proven, not assumed: success requires the
   /home/clp/htdocs/app tree plus clp-agent active and an HTTPS answer
   on the management port 8443 (self-signed certificate, `-k`).
5. Updates use the same signed apt repository the installer
   configures (priority 1000), with checked results, instead of
   upstream's `clp-update`, which is an unpinned `curl … | bash` that
   exits 0 even when not run as root.
6. The installer bootstrap keeps the Heretek guest contract
   (COMMUNITY_SCRIPTS_URL default, FUNCTIONS_FILE_PATH via /dev/stdin)
   and never sources host-side core/build.func inside the guest.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "cloudpanel.json"
INSTALL_PATH = REPO_ROOT / "install" / "cloudpanel-install.sh"
CT_PATH = REPO_ROOT / "ct" / "cloudpanel.sh"

COMMUNITY_SCRIPTS_URL = (
    'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
    "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
    '"'
)

INSTALLER_URL = "https://installer.cloudpanel.io/ce/v2/install.sh"
INSTALLER_SHA256 = "8146dbe0a488e7088b04071b0c34d59aa0ab1fe9dcec382d395fd155c9e6c476"


class CloudpanelMetadataTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.notes = " ".join(n.get("text", "") for n in cls.data.get("notes", []))

    def test_panel_port_and_no_seeded_credential(self):
        self.assertEqual(8443, self.data["interface_port"])
        self.assertEqual("cloudpanel", self.data["slug"])
        self.assertEqual("ct", self.data["type"])
        self.assertFalse(self.data["privileged"])
        self.assertIn("port 8443", self.notes)
        self.assertIn("https://<container-ip>:8443", self.data["description"])
        self.assertIn("/home/clp/htdocs/app", self.notes)
        # No admin credential is seeded (upstream creates the first
        # user in the browser on first access), so both fields are null.
        self.assertIsNone(self.data["default_credentials"]["username"])
        self.assertIsNone(self.data["default_credentials"]["password"])

    def test_honest_notes_cover_first_access_and_e2e_waiver(self):
        self.assertIn("Create the admin user immediately", self.notes)
        self.assertIn("bots can create the user", self.notes)
        self.assertIn("self-signed", self.notes)
        self.assertIn("E2E waiver", self.notes)
        self.assertIn("1024 MB RAM / 8 GB disk", self.notes)
        self.assertIn("4096 MB RAM / 20 GB disk", self.notes)
        self.assertIn("clp-update", self.notes)
        self.assertIn("sha256sum -c", self.data["description"])
        self.assertIn(INSTALLER_SHA256, self.data["description"])

    def test_install_method_resources_match_ct_defaults(self):
        ct = CT_PATH.read_text(encoding="utf-8")

        def ct_var(name):
            match = re.search(rf'^{name}="\$\{{{name}:-([^}}]+)\}}"', ct, re.M)
            self.assertIsNotNone(match, name)
            return match.group(1)

        resources = self.data["install_methods"][0]["resources"]
        self.assertEqual("ct/cloudpanel.sh", self.data["install_methods"][0]["script"])
        self.assertEqual(int(ct_var("var_cpu")), resources["cpu"])
        self.assertEqual(int(ct_var("var_ram")), resources["ram"])
        self.assertEqual(int(ct_var("var_disk")), resources["hdd"])
        # ct defaults use the lowercase core spelling (var_os=debian);
        # the catalogue uses display spelling (Debian). Compare folded.
        self.assertEqual(ct_var("var_os"), resources["os"].lower())
        self.assertEqual(ct_var("var_version"), resources["version"])
        # Upstream requires >= 2 GB RAM / >= 10 GB disk and refuses
        # < 6 GB free on the root partition, so the disk default must
        # stay comfortably above the installer's own floor.
        self.assertGreaterEqual(resources["ram"], 2048)
        self.assertGreaterEqual(resources["hdd"], 10)
        self.assertEqual("debian", ct_var("var_os"))
        self.assertEqual("13", ct_var("var_version"))
        self.assertEqual("1", ct_var("var_unprivileged"))


class CloudpanelStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_ct_first_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertEqual("#!/usr/bin/env bash", lines[0])
        self.assertEqual(COMMUNITY_SCRIPTS_URL, lines[1])
        self.assertIn("community-scripts/core", lines[4])

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn(COMMUNITY_SCRIPTS_URL, header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)

    def test_pinned_installer_downloaded_verified_then_run(self):
        self.assertIn(f'CLOUDPANEL_INSTALLER_URL="{INSTALLER_URL}"', self.install)
        self.assertIn(f'CLOUDPANEL_INSTALLER_SHA256="{INSTALLER_SHA256}"', self.install)
        self.assertIn("--proto '=https'", self.install)
        self.assertIn("--proto-redir '=https'", self.install)
        self.assertIn(
            '-o "$installer_script" "$CLOUDPANEL_INSTALLER_URL"', self.install
        )
        self.assertIn("sha256sum -c", self.install)
        # Download -> verify -> execute, in that order, each guarded.
        # (The preamble comment also mentions `sha256sum -c`, so anchor
        # the indexes on the executable lines, not the first mention.)
        download = self.install.index("if ! curl -fsSL")
        verify = self.install.index("printf '%s  install.sh\\n'")
        run = self.install.index('bash "$installer_script"')
        self.assertLess(download, verify)
        self.assertLess(verify, run)
        for guard in (download, verify, run):
            self.assertIn("exit 1", self.install[guard : guard + 600])
        # Never a floating pipe into bash on an executable line (the
        # explanatory comments mention the forbidden pattern in prose).
        code_lines = [
            ln.strip()
            for ln in self.install.splitlines()
            if ln.strip() and not ln.strip().startswith("#")
        ]
        for ln in code_lines:
            self.assertNotIn("| bash", ln)
            self.assertNotIn("|bash", ln)
            self.assertNotIn(
                "https://installer.cloudpanel.io",
                ln.replace('"https://installer.cloudpanel.io/ce/v2/install.sh"', ""),
            )

    def test_unattended_run_uses_db_engine_and_no_swap(self):
        self.assertIn('CLOUDPANEL_DB_ENGINE="MYSQL_8.4"', self.install)
        self.assertIn(
            'DB_ENGINE="$CLOUDPANEL_DB_ENGINE" SWAP=false bash "$installer_script"',
            self.install,
        )

    def test_readiness_probe_on_8443_before_version_marker(self):
        guard = self.install.index("[[ ! -d /home/clp/htdocs/app ]]")
        probe = self.install.index("https://127.0.0.1:8443/")
        marker = self.install.index("/opt/cloudpanel.version")
        self.assertLess(guard, probe)
        self.assertLess(probe, marker)
        self.assertIn("systemctl is-active --quiet clp-agent", self.install)
        self.assertIn("curl -kfsS", self.install)

    def test_update_uses_signed_apt_repo_with_checked_results(self):
        self.assertIn("[[ ! -d /home/clp/htdocs/app", self.ct)
        missing = self.ct.index("No ${APP} Installation Found!")
        self.assertIn("exit 1", self.ct[missing : missing + 200])
        # The floating upstream updater must not be executed; the word
        # appears only in the explanatory comment / presence check.
        self.assertNotIn("curl -sSkL https://update.cloudpanel.io", self.ct)
        self.assertNotIn("clp-update\n", self.ct)
        self.assertIn("apt-get update", self.ct)
        self.assertIn("apt-get install -y --only-upgrade cloudpanel", self.ct)
        self.assertIn("refusing to downgrade", self.ct)
        self.assertIn("https://127.0.0.1:8443/", self.ct)


if __name__ == "__main__":
    unittest.main()
