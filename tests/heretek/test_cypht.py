#!/usr/bin/env python3
"""Static regression tests for the Cypht LXC installer (issue #546).

Invariants pinned here (each was a review finding class on sibling
installers):

- ct bootstrap: first three lines after the shebang are the fixed
  Heretek pair (COMMUNITY_SCRIPTS_URL default to this repo, then the
  two community-scripts/core loads); the missing-installation branch
  exits 1, never a bare ``exit``.
- installer bootstrap: keeps the Heretek COMMUNITY_SCRIPTS_URL default
  plus the guest FUNCTIONS_FILE_PATH contract; host-side
  core/build.func loads must not be copied into the guest script.
- release pinning: the install downloads the official Cypht 2.15.0
  tarball over HTTPS and verifies its SHA256 before extraction; a
  mismatch aborts the install.
- native config path: the shipped .env template keys are rewritten
  in place (never the placeholder cypht_test credentials, and there is
  no .env.example in the release tarball), Redis/Memcached are
  disabled, scripts/setup_database.php initializes the schema, an
  initial admin account is provisioned via create_account.php (the
  upstream docker pattern), and scripts/config_gen.php runs as
  www-data with failures aborting (config_gen re-bakes APP_PATH).
- Apache serves site/ (not the source root), so .env stays outside
  the web root.
- update flow: backs up .env before stopping Apache, restores the
  previous version marker on every failure path, runs the database
  migration and config rebuild, and never reports success without
  them; .env backup ordering precedes the stop.
- catalog JSON: updateable, config_path, and a note naming the
  credentials file.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "cypht-install.sh"
CT_PATH = REPO_ROOT / "ct" / "cypht.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "cypht.json"

HERETEK_URL = (
    'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
    "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
    '"'
)


class CyphtStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")

    def test_ct_bootstrap_header_is_fixed_three_lines(self):
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(lines[1], HERETEK_URL)
        self.assertTrue(lines[2].startswith('_cs_boot="'), lines[2])
        self.assertIn("core/build.func", lines[2])
        self.assertTrue(lines[3].startswith('source "$_cs_boot"'), lines[3])

    def test_ct_missing_installation_exits_failure(self):
        block = self.ct.index("No ${APP} Installation Found!")
        snippet = self.ct[block : block + 200]
        self.assertIn("exit 1", snippet)
        self.assertNotRegex(snippet, r"(?m)^\s*exit\s*$")

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        self.assertIn(HERETEK_URL, self.install)
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)
        self.assertIn("Installer exception to the ct bootstrap rule", header)
        self.assertIn("must not be sourced", header)

    def test_release_is_pinned_and_checksum_verified(self):
        self.assertIn('CYPHT_VERSION="2.15.0"', self.install)
        self.assertRegex(self.install, r'CYPHT_SHA256="[0-9a-f]{64}"')
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2",
            self.install,
        )
        verify = self.install.index("sha256sum -c")
        extract = self.install.index("tar --no-same-owner -xzf")
        download = self.install.index("cypht.tar.gz")
        self.assertLess(download, verify)
        self.assertLess(verify, extract)
        self.assertIn("Checksum verification failed", self.install)

    def test_native_env_seeding_and_setup_steps(self):
        self.assertNotIn("cp /opt/cypht/.env.example /opt/cypht/.env", self.install)
        self.assertIn("if [[ ! -f /opt/cypht/.env ]]", self.install)
        self.assertIn("php scripts/create_account.php admin", self.install)
        for needle in (
            "DB_NAME=${MARIADB_DB_NAME}",
            "DB_USER=${MARIADB_DB_USER}",
            "DB_PASS=${MARIADB_DB_PASS}",
            "USER_SETTINGS_DIR=/var/lib/cypht/users",
            "ATTACHMENT_DIR=/var/lib/cypht/attachments",
            "ENABLE_REDIS=false",
            "ENABLE_MEMCACHED=false",
            "php scripts/setup_database.php",
            "php scripts/config_gen.php",
        ):
            self.assertIn(needle, self.install, needle)
        # Both upstream steps run non-interactively as www-data and
        # abort the install on failure.
        self.assertIn(
            "runuser -u www-data -- php scripts/setup_database.php || {",
            self.install,
        )
        self.assertIn(
            "runuser -u www-data -- php scripts/config_gen.php || {",
            self.install,
        )

    def test_apache_serves_built_site_not_source_root(self):
        self.assertIn("DocumentRoot /opt/cypht/site", self.install)
        self.assertNotIn("DocumentRoot /opt/cypht\n", self.install)

    def test_credentials_file_is_secret_and_0600(self):
        self.assertIn("cat <<EOF >/root/cypht-db-credentials", self.install)
        self.assertIn("chmod 600 /root/cypht-db-credentials", self.install)
        self.assertIn("chmod 640 /opt/cypht/.env", self.install)
        self.assertIn("admin_password=$CYPHT_ADMIN_PASSWORD", self.install)

    def test_update_flow_guards_and_migrates(self):
        backup = self.ct.index("create_backup /opt/cypht/.env")
        stop = self.ct.index("systemctl stop apache2")
        self.assertLess(backup, stop)
        self.assertIn(
            'CLEAN_INSTALL=1 fetch_and_deploy_gh_release "cypht" "cypht-org/cypht"'
            ' "prebuild" "latest" "/opt/cypht" "cypht.tar.gz"',
            self.ct,
        )
        self.assertIn("restore_backup", self.ct)
        self.assertIn("restore_version_marker", self.ct)
        self.assertIn("php scripts/setup_database.php", self.ct)
        self.assertIn("php scripts/config_gen.php", self.ct)
        # Migration/config failures abort rather than reporting success.
        self.assertIn("Failed to update ${APP} database", self.ct)
        self.assertIn("previous version marker restored for retry", self.ct)

    def test_no_banner_or_agent_ready(self):
        for text, name in ((self.ct, "ct"), (self.install, "install")):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotRegex(text, r"(?m)^\s*#.*(ASCII|banner art)", name)
            self.assertNotIn("/home/", text, name)


class CyphtCatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_catalog_identity(self):
        self.assertEqual(self.data["slug"], "cypht")
        self.assertEqual(self.data["name"], "Cypht")
        self.assertEqual(self.data["type"], "ct")
        self.assertTrue(self.data["updateable"])
        self.assertEqual(self.data["config_path"], "/opt/cypht/.env")
        self.assertEqual(self.data["interface_port"], 80)

    def test_catalog_documents_credentials_and_first_login(self):
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertIn("/root/cypht-db-credentials", notes)
        self.assertIn("log in as admin", notes)
        self.assertIn("Settings > Accounts", notes)


if __name__ == "__main__":
    unittest.main()
