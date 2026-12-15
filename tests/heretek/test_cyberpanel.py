#!/usr/bin/env python3
"""Static contract tests for the CyberPanel LXC installer (issue #560).

The design constraints under test, all verified against the upstream
installer (usmannasir/cyberpanel, cyberpanel.sh):

1. Unattended install must use upstream's silent mode (`-v ols`) and must
   never pass a literal/default admin password on the command line. The
   generated password goes through CP_ADMIN_PASSWORD_FILE (root-only,
   mode 600), which upstream prefers over -p and keeps out of its logs;
   the installer itself stores it at /etc/cyberpanel/adminPass.
2. The temp password file is deleted once /root/cyberpanel.credentials
   (mode 600) is written, and the credentials are only written after the
   panel tree (/usr/local/CyberCP) actually exists.
3. The installer bootstrap keeps the Heretek guest contract
   (COMMUNITY_SCRIPTS_URL default, FUNCTIONS_FILE_PATH via /dev/stdin)
   and never sources host-side core/build.func inside the guest.
4. CyberPanel upstream supports Ubuntu (18.04-26.04), not Debian, so the
   CT defaults and the frontend JSON must agree on ubuntu/24.04.
5. Updates download and run upstream's cyberpanel_upgrade.sh with
   checked download/execution results (the installer refuses to run
   over an existing installation), guarded by the /usr/local/CyberCP
   presence check. The `cyberpanel upgrade` / cyberpanel_utility
   wrappers discard internal failures and exit zero, so they must not
   be used; a missing panel or a failed download/run exits 1.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "cyberpanel.json"
INSTALL_PATH = REPO_ROOT / "install" / "cyberpanel-install.sh"
CT_PATH = REPO_ROOT / "ct" / "cyberpanel.sh"

COMMUNITY_SCRIPTS_URL = (
    'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
    "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
    '"'
)


class CyberpanelMetadataTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.notes = " ".join(n.get("text", "") for n in cls.data.get("notes", []))

    def test_panel_port_and_credentials_locations_documented(self):
        self.assertEqual(8090, self.data["interface_port"])
        self.assertIn("https://<container-ip>:8090", self.notes)
        self.assertIn("/etc/cyberpanel/adminPass", self.notes)
        self.assertIn("/root/cyberpanel.credentials", self.notes)
        self.assertEqual("admin", self.data["default_credentials"]["username"])
        self.assertIsNone(self.data["default_credentials"]["password"])

    def test_ubuntu_only_and_update_path_documented(self):
        self.assertIn("Ubuntu 24.04 only", self.notes)
        self.assertIn("not Debian", self.notes)
        self.assertIn("cyberpanel_upgrade.sh", self.notes)

    def test_install_method_resources_match_ct_defaults(self):
        ct = CT_PATH.read_text(encoding="utf-8")

        def ct_var(name):
            match = re.search(rf'^{name}="\$\{{{name}:-([^}}]+)\}}"', ct, re.M)
            self.assertIsNotNone(match, name)
            return match.group(1)

        resources = self.data["install_methods"][0]["resources"]
        self.assertEqual("ct/cyberpanel.sh", self.data["install_methods"][0]["script"])
        self.assertEqual(int(ct_var("var_cpu")), resources["cpu"])
        self.assertEqual(int(ct_var("var_ram")), resources["ram"])
        self.assertEqual(int(ct_var("var_disk")), resources["hdd"])
        # JSON os uses the frontend OperatingSystems spelling ("Ubuntu");
        # the ct var_os keeps the lowercase core spelling (asserted below).
        self.assertEqual(resources["os"], "Ubuntu")
        self.assertEqual(ct_var("var_version"), resources["version"])
        self.assertEqual("ubuntu", ct_var("var_os"))
        self.assertEqual("24.04", ct_var("var_version"))


class CyberpanelStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_ct_first_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertEqual("#!/usr/bin/env bash", lines[0])
        self.assertEqual(COMMUNITY_SCRIPTS_URL, lines[1])
        self.assertIn("community-scripts/core", lines[3])

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn(COMMUNITY_SCRIPTS_URL, header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)

    def test_unattended_install_uses_silent_ols_and_password_file(self):
        self.assertIn("bash ./install.sh -v ols", self.install)
        self.assertIn('CP_ADMIN_PASSWORD_FILE="$CP_PASS_FILE"', self.install)
        self.assertIn("openssl rand -hex 16", self.install)
        self.assertIn('chmod 600 "$CP_PASS_FILE"', self.install)
        # No literal password on any command line, and no -p argument at all:
        # the file wins over -p upstream, and -v ols alone selects silent mode.
        self.assertNotIn("-p ", self.install)
        self.assertNotIn("1234567", self.install)

    def test_upstream_installer_downloaded_over_https_only(self):
        self.assertIn(
            "https://raw.githubusercontent.com/usmannasir/cyberpanel/stable/install.sh",
            self.install,
        )
        self.assertIn("--proto '=https'", self.install)
        self.assertIn("--proto-redir '=https'", self.install)

    def test_credentials_written_after_panel_tree_exists_and_temp_removed(self):
        guard = self.install.index("[[ ! -d /usr/local/CyberCP ]]")
        creds = self.install.index("/root/cyberpanel.credentials")
        chmod = self.install.index("chmod 600 /root/cyberpanel.credentials")
        cleanup = self.install.index('rm -f "$CP_PASS_FILE"')
        self.assertLess(guard, creds)
        self.assertLess(creds, chmod)
        self.assertLess(chmod, cleanup)
        self.assertIn("https://${URL_HOST}:8090", self.install)

    def test_update_uses_upstream_upgrade_command(self):
        # CodeRabbit #826: missing panel must fail, and the checked
        # direct download+execute path replaces the false-success
        # `cyberpanel upgrade` / cyberpanel_utility wrappers.
        self.assertIn("[[ ! -d /usr/local/CyberCP ]]", self.ct)
        missing = self.ct.index("No ${APP} Installation Found!")
        self.assertIn("exit 1", self.ct[missing : missing + 200])
        self.assertIn(
            "https://raw.githubusercontent.com/usmannasir/cyberpanel/stable/cyberpanel_upgrade.sh",
            self.ct,
        )
        self.assertIn(
            "gitee.com/qtwrk/cyberpanel/raw/stable/cyberpanel_upgrade.sh", self.ct
        )
        # Sonar shell:S6506: the country probe follows redirects too, so
        # it must enforce HTTPS-only the same way as the download below.
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "
            '--max-time 5 "https://cyberpanel.sh/?country"',
            self.ct,
        )
        download_guard = self.ct.index("if ! curl -fsSL")
        run_guard = self.ct.index('if ! bash "$upgrade_script"')
        success = self.ct.index('msg_ok "Updated ${APP} successfully!"')
        self.assertLess(download_guard, run_guard)
        self.assertLess(run_guard, success)
        # Each failure path exits 1 before the success message.
        for guard in (download_guard, run_guard):
            self.assertIn("exit 1", self.ct[guard:success])
        self.assertNotIn("cyberpanel upgrade\n", self.ct)
        self.assertNotIn("/usr/bin/cyberpanel_utility upgrade", self.ct)


if __name__ == "__main__":
    unittest.main()
