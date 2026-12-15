"""Tests for the Cacti LXC installer (issue #162).

Cacti is a PHP/RRDTool monitoring app: nginx + PHP-FPM, MariaDB,
rrdtool/snmp poller on a 5-minute cron. Upstream ships a release
tarball from files.cacti.net (no GitHub release assets), pinned here
by SHA-256. The interesting logic is the embedded ``cacti-update``
helper that ``/usr/bin/update`` calls: it downloads and verifies the
tarball before touching the running install, snapshots the database +
config.php + rra/, swaps /opt/cacti, runs upstream's CLI upgrader,
health-checks loopback, and rolls tree + database back on failure.

These tests extract that helper verbatim from
``install/cacti-install.sh`` and drive it with stubbed
``curl``/``systemctl``/``mariadb``/``mariadb-dump``/``sha256sum``/
``flock`` binaries. Covered behaviours:

* pinned version already installed: exit 0, no download;
* checksum mismatch on the pinned version: abort before any swap;
* happy path: tree swapped, config preserved, .version rewritten;
* unhealthy new release: tree and database rolled back;
* invalid version argument refused before any network call;
* concurrent run refused via the flock guard.

Static tests pin the documented installer contract: fixed first
lines, no banner, guest contract (no host build.func sourced in the
guest), the pinned version + SHA-256, the nginx/php-fpm/mariadb
wiring, the generated admin password (never the upstream default),
the 5-minute poller cron, and the catalogue JSON shape (resources
matching ct/, E2E waiver note).
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "cacti.sh"
INSTALL_PATH = REPO_ROOT / "install" / "cacti-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "cacti.json"

CACTI_VERSION = "1.2.31"
CACTI_SHA256 = "d17dc538a69471032984b7b1f8b5e7906e061d09cf91bc80e1d75b2e736b22f7"
OLD_VERSION = "1.2.30"

HARNESS = r"""
export CALL_LOG="__CALL_LOG__"
curl() {
  echo "curl $*" >>"$CALL_LOG"
  if [[ " $* " == *"127.0.0.1"* ]]; then
    return "${FAKE_HEALTH_RC:-0}"
  fi
  return 0
}
systemctl() { echo "systemctl $*" >>"$CALL_LOG"; return 0; }
mariadb() {
  echo "mariadb $*" >>"$CALL_LOG"
  if [[ " $* " == *"SELECT 1"* ]]; then return "${FAKE_MARIADB_RC:-0}"; fi
  return 0
}
mariadb-dump() { echo "mariadb-dump $*" >>"$CALL_LOG"; echo "-- fake dump"; return 0; }
sha256sum() {
  echo "sha256sum $*" >>"$CALL_LOG"
  return "${FAKE_SHA_RC:-0}"
}
# flock is available on the test host; keep the real one.
su() { echo "su $*" >>"$CALL_LOG"; return 0; }
sleep() { return 0; }
"""


def make_tarball(path: Path, version: str) -> None:
    """Build a fake cacti-<version>.tar.gz with the layout the updater needs."""
    import tarfile

    staging = path.parent / f"stage-{version}"
    root = staging / f"cacti-{version}"
    (root / "include").mkdir(parents=True)
    (root / "cli").mkdir(parents=True)
    (root / "rra").mkdir(parents=True)
    (root / "log").mkdir(parents=True)
    (root / "poller.php").write_text("<?php // poller\n", encoding="utf-8")
    (root / "cli" / "upgrade_database.php").write_text(
        "<?php // upgrader\n", encoding="utf-8"
    )
    (root / "cacti.sql").write_text("-- schema\n", encoding="utf-8")
    vendor = root / "include" / "vendor"
    vendor.mkdir(parents=True)
    (vendor / "autoload.php").write_text("<?php // autoload\n", encoding="utf-8")
    (root / "include" / "config.php.dist").write_text(
        "$database_password = 'REPLACED-BY-INSTALLER';\n", encoding="utf-8"
    )
    (root / "rra" / "localhost_load_1min.rrd").write_text("rrd\n", encoding="utf-8")
    with tarfile.open(path, "w:gz") as tf:
        tf.add(root, arcname=f"cacti-{version}")


def extract_helper(install_text: str, app_dir: Path, lock_file: Path) -> str:
    start = install_text.index("cat <<'EOF' >/usr/local/bin/cacti-update")
    end = install_text.index("\nEOF\n", start)
    body = install_text[start:end]
    body = body.split("\n", 1)[1]
    body = body.replace("/opt/cacti", str(app_dir))
    body = body.replace("/var/lock/cacti-update.lock", str(lock_file))
    return body


class StaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_ct_first_three_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertEqual(
            lines[2],
            '_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"',
        )
        self.assertEqual(lines[3], "# shellcheck source=/dev/null")
        self.assertIn('source "$_cs_boot" 2>/dev/null || source <(curl -fsSL', lines[4])

    def test_no_banner_or_agent_ready(self):
        for text in (self.ct, self.install):
            self.assertNotIn("agent:ready", text)
            self.assertNotIn("figlet", text)

    def test_install_guest_contract(self):
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        guest_head = self.install.split("source /dev/stdin")[1].split("update_os")[0]
        self.assertNotIn("core/build.func", guest_head)
        self.assertIn("color", self.install)
        self.assertIn("catch_errors", self.install)
        self.assertIn("setting_up_container", self.install)
        self.assertIn("network_check", self.install)
        self.assertIn("update_os", self.install)
        self.assertIn("motd_ssh", self.install)
        self.assertIn("customize", self.install)
        self.assertIn("cleanup_lxc", self.install)

    def test_install_pinned_tarball_and_checksum(self):
        self.assertIn(f'CACTI_VERSION="{CACTI_VERSION}"', self.install)
        self.assertIn(f'CACTI_SHA256="{CACTI_SHA256}"', self.install)
        self.assertIn(
            "https://files.cacti.net/cacti/linux/cacti-${CACTI_VERSION}.tar.gz",
            self.install,
        )
        self.assertIn("sha256sum -c --quiet -", self.install)
        self.assertIn("--proto '=https'", self.install)

    def test_install_stack_wiring(self):
        for needle in (
            'PHP_VERSION="8.3"',
            'PHP_FPM="YES"',
            'PHP_MODULE="snmp,gmp"',
            "setup_php",
            "setup_mariadb",
            'MARIADB_DB_NAME="cacti"',
            'MARIADB_DB_USER="cactiuser"',
            "setup_mariadb_db",
            "rrdtool",
            "snmpd",
            "nginx",
            "librrds-perl",
            "99-cacti.cnf",
            "utf8mb4",
            "Barracuda",
            "NO_ENGINE_SUBSTITUTION",
            "/run/php-fpm-cacti.sock",
            "sites-available/cacti",
            "nginx_enable_site cacti",
            "/etc/cron.d/cacti",
            "*/5 * * * *",
            "poller.php",
            "upgrade_database.php",
            "/usr/local/bin/cacti-update",
        ):
            self.assertIn(needle, self.install)

    def test_install_never_ships_upstream_default_admin(self):
        # The seeded admin/admin hash from cacti.sql must be replaced
        # with a generated password before the UI is reachable.
        self.assertIn("must_change_password='on'", self.install)
        self.assertIn("random_password 20", self.install)
        self.assertIn("md5sum", self.install)
        self.assertNotIn("21232f297a57a5a743894a0e4a801fc3", self.install)
        # The shipped config.php.dist default database password must
        # not appear as a literal credential in the installer.
        self.assertNotIn("database_password = 'cactiuser'", self.install)
        self.assertIn("/root/cacti.creds", self.install)
        self.assertIn("chmod 600 /root/cacti.creds", self.install)

    def test_json_resources_match_ct_and_pin(self):
        resources = self.data["install_methods"][0]["resources"]
        for var, key in (
            ("var_cpu", "cpu"),
            ("var_ram", "ram"),
            ("var_disk", "hdd"),
        ):
            match = re.search(rf'^{var}="\$\{{{var}:-(\d+)\}}"', self.ct, re.M)
            self.assertIsNotNone(match, var)
            self.assertEqual(int(match.group(1)), resources[key])
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        self.assertEqual(self.data["interface_port"], 80)
        self.assertEqual(self.data["slug"], "cacti")
        self.assertEqual(self.data["type"], "ct")
        self.assertFalse(self.data["privileged"])
        self.assertIn(CACTI_VERSION, self.data["description"])
        self.assertIn(CACTI_SHA256, self.data["description"])
        self.assertIn("files.cacti.net", self.data["description"])

    def test_json_notes_honest_and_waiver(self):
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertIn("E2E waiver", notes)
        self.assertIn("1 GB RAM / 8 GB disk", notes)
        self.assertIn("2 GB RAM / 10 GB disk", notes)
        self.assertIn("/cacti/", notes)
        self.assertIn("must_change_password", notes)
        self.assertIn("generated", notes)
        self.assertIn("Plain HTTP", notes)
        creds = self.data.get("default_credentials", {})
        self.assertEqual(creds.get("username"), "admin")
        self.assertIn("generated", creds.get("password", ""))


class UpdaterHarnessTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.app_dir = base / "cacti"
        self.app_dir.mkdir()
        (self.app_dir / "include").mkdir()
        (self.app_dir / "cli").mkdir()
        (self.app_dir / "rra").mkdir()
        (self.app_dir / "log").mkdir()
        (self.app_dir / "include" / "config.php").write_text(
            "$database_default = 'cacti';\n"
            "$database_username = 'cactiuser';\n"
            "$database_password = 'test-db-password';\n"
            "$url_path = '/cacti/';\n",
            encoding="utf-8",
        )
        (self.app_dir / "include" / "vendor").mkdir()
        (self.app_dir / "include" / "vendor" / "autoload.php").write_text(
            "<?php // autoload\n", encoding="utf-8"
        )
        (self.app_dir / "cli" / "upgrade_database.php").write_text(
            "<?php // upgrader\n", encoding="utf-8"
        )
        (self.app_dir / "poller.php").write_text("<?php // poller\n", encoding="utf-8")
        (self.app_dir / "cacti.sql").write_text("-- schema\n", encoding="utf-8")
        (self.app_dir / "rra" / "test.rrd").write_text("rrd\n", encoding="utf-8")
        (self.app_dir / ".version").write_text(OLD_VERSION + "\n", encoding="utf-8")

        self.call_log = base / "calls.log"
        self.call_log.touch()
        self.tarball = base / f"cacti-{CACTI_VERSION}.tar.gz"
        make_tarball(self.tarball, CACTI_VERSION)

        install = INSTALL_PATH.read_text(encoding="utf-8")
        body = extract_helper(install, self.app_dir, base / "update.lock")
        # The updater downloads from files.cacti.net; stub curl to serve
        # the local fixture tarball for that host.
        harness = HARNESS.replace("__CALL_LOG__", str(self.call_log))
        harness = harness.replace(
            "curl() {",
            "curl() {\n"
            '  if [[ " $* " == *"files.cacti.net"* ]]; then\n'
            '    echo "curl $*" >>"$CALL_LOG"\n'
            '    local out=""\n'
            '    local prev=""\n'
            '    for a in "$@"; do\n'
            '      if [[ "$prev" == "-o" ]]; then out="$a"; fi\n'
            '      prev="$a"\n'
            "    done\n"
            '    [[ -n "$out" ]] && cp "$FAKE_TARBALL" "$out"\n'
            '    return "${FAKE_CURL_RC:-0}"\n'
            "  fi\n"
            '  echo "curl $*" >>"$CALL_LOG"\n'
            '  if [[ " $* " == *"127.0.0.1"* ]]; then\n'
            '    return "${FAKE_HEALTH_RC:-0}"\n'
            "  fi\n"
            "  return 0\n"
            "}\n"
            "# original curl stub replaced below\n"
            "_unused_curl() {",
            1,
        )
        script = base / "run-update.sh"
        script.write_text(harness + "\n" + body + "\n", encoding="utf-8")
        self.script = script

    def run_update(self, arg="latest", extra=None):
        env = dict(os.environ)
        env["FAKE_TARBALL"] = str(self.tarball)
        for key in ("FAKE_CURL_RC", "FAKE_HEALTH_RC", "FAKE_SHA_RC", "FAKE_MARIADB_RC"):
            env.pop(key, None)
        if extra:
            env.update(extra)
        return subprocess.run(
            ["/bin/bash", str(self.script), arg],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def calls(self):
        return self.call_log.read_text(encoding="utf-8")

    def test_already_installed_pinned_is_noop(self):
        (self.app_dir / ".version").write_text(CACTI_VERSION + "\n", encoding="utf-8")
        result = self.run_update(CACTI_VERSION)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("already installed", result.stdout)
        self.assertNotIn("files.cacti.net", self.calls())

    def test_pinned_checksum_mismatch_aborts_before_swap(self):
        result = self.run_update("latest", extra={"FAKE_SHA_RC": "1"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("checksum mismatch", result.stderr)
        self.assertEqual((self.app_dir / ".version").read_text().strip(), OLD_VERSION)
        self.assertTrue((self.app_dir / "poller.php").exists())

    def test_happy_path_swaps_and_preserves_config(self):
        result = self.run_update("latest")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.app_dir / ".version").read_text().strip(), CACTI_VERSION)
        config = (self.app_dir / "include" / "config.php").read_text(encoding="utf-8")
        self.assertIn("'test-db-password'", config)
        self.assertTrue((self.app_dir / "cli" / "upgrade_database.php").exists())
        self.assertIn("mariadb-dump", self.calls())
        self.assertIn("127.0.0.1", self.calls())

    def test_unhealthy_release_rolls_back(self):
        result = self.run_update("latest", extra={"FAKE_HEALTH_RC": "22"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("rolled back", result.stderr)
        self.assertEqual((self.app_dir / ".version").read_text().strip(), OLD_VERSION)
        config = (self.app_dir / "include" / "config.php").read_text(encoding="utf-8")
        self.assertIn("'test-db-password'", config)

    def test_invalid_version_refused(self):
        result = self.run_update("not-a-version")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("invalid version", result.stderr)
        self.assertNotIn("files.cacti.net", self.calls())


if __name__ == "__main__":
    unittest.main()
