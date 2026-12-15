#!/usr/bin/env python3
"""Static contract tests for the pgAdmin 4 LXC installer (issue #600).

pgAdmin publishes only ``pgadmin4-server`` and ``pgadmin4-desktop`` in
its signed APT repository (``https://ftp.postgresql.org/pub/pgadmin/
pgadmin4/apt/<codename>``, Suite ``pgadmin4``, amd64-only, Debian
12/13); the ``pgadmin4`` meta package and ``pgadmin4-web`` (Apache /
mod_wsgi) are built upstream but are NOT in the current signed index.
The installer therefore serves the app with upstream's documented
standalone Gunicorn hosting (single worker — pgAdmin's connection
affinity requires it) bound to 0.0.0.0:5050.

These tests pin the load-bearing contracts without a Proxmox host,
root, or network:

- ct first-three-lines boot is the fixed Heretek core boot.
- Installer fails fast on non-amd64 and on unsupported codenames, uses
  the signed-by pgAdmin repo (never apt-key, never an unsigned list),
  installs ONLY pgadmin4-server (+ python3-gunicorn from Debian),
  provisions the DB via ``setup.py setup-db``, generates the admin
  password once into a 0600 file (never a committed secret, never
  rotated on reinstall), and writes a single-worker gunicorn unit
  that probes /login within a bounded deadline.
- update_script() refuses when the package/repo is absent, is a no-op
  when already at the candidate version, backs up pgadmin4.db +
  storage into a per-attempt directory BEFORE apt runs, and retains
  the backups (with the path reported) when a restore copy fails.
- The frontend JSON declares the right port/resources and carries no
  default credentials.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
PGADMIN_CT = REPO_ROOT / "ct" / "pgadmin.sh"
PGADMIN_INSTALL = REPO_ROOT / "install" / "pgadmin-install.sh"
PGADMIN_JSON = REPO_ROOT / "frontend" / "public" / "json" / "pgadmin.json"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class TestPgAdminCtBoot(unittest.TestCase):
    def setUp(self) -> None:
        self.ct = read(PGADMIN_CT)

    def test_first_three_lines_are_the_fixed_heretek_boot(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        self.assertIn("community-scripts/core/main}/core/build.func", lines[3])

    def test_no_ascii_banner(self) -> None:
        # Core only serves banners for its own catalogue; Heretek ct
        # scripts must not embed one.
        self.assertNotRegex(self.ct, r"neofetch|figlet|__\s+.*__\s*$")

    def test_ct_defaults(self) -> None:
        for var, value in (
            ("var_os", "debian"),
            ("var_version", "13"),
            ("var_unprivileged", "1"),
        ):
            self.assertIn(f'{var}="${{{var}:-{value}}}"', self.ct)

    def test_completion_message_advertises_port_5050(self) -> None:
        self.assertIn("http://${IP}:5050", self.ct)
        self.assertIn("/root/.pgadmin-credentials", self.ct)


class TestPgAdminInstall(unittest.TestCase):
    def setUp(self) -> None:
        self.inst = read(PGADMIN_INSTALL)

    def test_amd64_gate_fails_fast(self) -> None:
        m = re.search(
            r'PGADMIN_ARCH.*?dpkg --print-architecture.*?if \[\[ "\$\{PGADMIN_ARCH\}" != "amd64" \]\].*?exit 1',
            self.inst,
            re.S,
        )
        self.assertIsNotNone(m, "installer must refuse non-amd64 before work")

    def test_codename_allowlist(self) -> None:
        self.assertIn("trixie | bookworm)", self.inst)
        self.assertIn("pgadmin4/apt/${PGADMIN_CODENAME}", self.inst)

    def test_signed_by_repo_never_apt_key(self) -> None:
        self.assertIn(
            "Signed-By: /etc/apt/keyrings/packages-pgadmin-org.gpg", self.inst
        )
        self.assertIn(
            "https://www.pgadmin.org/static/packages_pgadmin_org.pub", self.inst
        )
        self.assertIn("Types: deb", self.inst)
        self.assertIn("Suites: pgadmin4", self.inst)
        self.assertNotIn("apt-key", self.inst)
        self.assertNotIn("trusted.gpg", self.inst)

    def test_installs_server_package_only(self) -> None:
        self.assertIn("apt-get install -y pgadmin4-server", self.inst)
        # The meta/desktop/web packages are not what this web installer
        # wants (desktop = Electron; web = Apache, not in the index).
        self.assertNotRegex(self.inst, r"apt-get install[^\n]*pgadmin4-desktop")
        self.assertNotRegex(self.inst, r"apt-get install[^\n]*pgadmin4-web\b")
        self.assertIn("python3-gunicorn", self.inst)

    def test_setup_db_and_admin_provisioning(self) -> None:
        self.assertIn(
            "/usr/pgadmin4/venv/bin/python3 /usr/pgadmin4/web/setup.py setup-db",
            self.inst,
        )
        self.assertIn("setup.py add-user", self.inst)
        self.assertIn("--admin", self.inst)
        self.assertIn("PGADMIN_SETUP_EMAIL", self.inst)
        self.assertIn("PGADMIN_SETUP_PASSWORD", self.inst)

    def test_credentials_generated_once_mode_600(self) -> None:
        self.assertIn("openssl rand -base64 24", self.inst)
        self.assertIn('PGADMIN_CREDS_FILE="/root/.pgadmin-credentials"', self.inst)
        # Only created when absent — reinstalls never rotate it.
        self.assertIn('if [[ ! -f "${PGADMIN_CREDS_FILE}" ]]', self.inst)
        self.assertIn('chmod 600 "${PGADMIN_CREDS_FILE}"', self.inst)
        # No committed/hardcoded admin password anywhere in the pair.
        # (The generated value flows only via the PGADMIN_ADMIN_PASSWORD
        # variable and the PGADMIN_SETUP_PASSWORD env var; a literal
        # assignment outside those names would be a hardcoded secret.)
        combined = read(PGADMIN_CT) + self.inst
        stripped = combined.replace("PGADMIN_ADMIN_PASSWORD", "").replace(
            "PGADMIN_SETUP_PASSWORD", ""
        )
        self.assertNotRegex(stripped, r"(?i)password\s*[:=]\s*['\"][^'\"]{6,}['\"]")
        self.assertNotRegex(stripped, r"(?i)default[_-]?pass")

    def test_gunicorn_unit_single_worker_port_5050(self) -> None:
        self.assertIn("--workers=1", self.inst)
        self.assertIn("--threads=25", self.inst)
        self.assertIn("--bind 0.0.0.0:5050", self.inst)
        self.assertIn("User=www-data", self.inst)
        self.assertIn("ReadWritePaths=/var/lib/pgadmin /var/log/pgadmin", self.inst)

    def test_bounded_readiness_probe(self) -> None:
        self.assertIn("SECONDS + 90", self.inst)
        self.assertIn("http://127.0.0.1:5050/login", self.inst)
        self.assertIn("journalctl -u pgadmin4", self.inst)

    def test_no_curl_pipe_shell(self) -> None:
        for bad in ("curl | bash", "curl | sh", "| bash", "| sh"):
            self.assertNotIn(bad, self.inst)


class TestPgAdminUpdate(unittest.TestCase):
    def setUp(self) -> None:
        self.ct = read(PGADMIN_CT)
        m = re.search(r"function update_script\(\) \{(.*?)\nstart\n", self.ct, re.S)
        self.assertIsNotNone(m)
        self.assertIsNotNone(m)
        # Extract up to the closing brace before `start`.
        start = self.ct.index("function update_script() {")
        end = self.ct.index("\n}\n\nstart", start)
        self.update = self.ct[start:end]

    def test_guards_refuse_when_not_installed(self) -> None:
        self.assertIn("[[ ! -d /usr/pgadmin4/web ]]", self.update)
        self.assertIn("pgadmin4-server is not installed via dpkg", self.update)
        self.assertIn("No pgadmin4-server candidate", self.update)

    def test_noop_when_already_current(self) -> None:
        self.assertIn(
            'if [[ "${pgadmin_current}" == "${pgadmin_candidate}" ]]', self.update
        )
        self.assertIn("no update required", self.update)

    def test_backup_before_apt_and_restore_after(self) -> None:
        backup_at = self.update.index("Backing Up pgAdmin Data")
        apt_at = self.update.index(
            'apt-get install -y "pgadmin4-server=${pgadmin_candidate}"'
        )
        restore_at = self.update.index("Restoring pgAdmin Data")
        self.assertLess(backup_at, apt_at)
        self.assertLess(apt_at, restore_at)
        self.assertIn("mktemp -d /var/lib/pgadmin/.update-backup.XXXXXX", self.update)
        self.assertIn("pgadmin4.db", self.update)
        self.assertIn("/var/lib/pgadmin/storage", self.update)

    def test_failed_restore_retains_backups(self) -> None:
        self.assertIn("backups retained at ${pgadmin_backup_dir}", self.update)
        # cleanup only runs on the success branch of recover.
        recover = self.update[self.update.index("recover_pgadmin_update()") :]
        retained = recover.index("backups retained at")
        cleanup = recover.index("cleanup_pgadmin_update", retained)
        self.assertLess(retained, cleanup)

    def test_restore_uses_install_0600_www_data(self) -> None:
        self.assertIn("install -m 0600 -o www-data -g www-data", self.update)

    def test_repo_recreated_if_missing(self) -> None:
        self.assertIn("/etc/apt/sources.list.d/pgadmin4.sources", self.update)
        self.assertIn(
            "Signed-By: /etc/apt/keyrings/packages-pgadmin-org.gpg", self.update
        )

    def test_restart_and_bounded_probe(self) -> None:
        self.assertIn("systemctl restart pgadmin4", self.update)
        self.assertIn("SECONDS + 90", self.update)
        self.assertIn("http://127.0.0.1:5050/login", self.update)

    def test_no_curl_pipe_shell(self) -> None:
        for bad in ("curl | bash", "curl | sh"):
            self.assertNotIn(bad, self.update)


class TestPgAdminFrontendJson(unittest.TestCase):
    def setUp(self) -> None:
        self.data = json.loads(read(PGADMIN_JSON))

    def test_identity_and_port(self) -> None:
        self.assertEqual(self.data["slug"], "pgadmin")
        self.assertEqual(self.data["name"], "pgAdmin 4")
        self.assertEqual(self.data["type"], "ct")
        self.assertEqual(self.data["interface_port"], 5050)
        self.assertFalse(self.data["privileged"])
        self.assertTrue(self.data["updateable"])
        self.assertEqual(self.data["categories"], [8])

    def test_install_method_matches_ct(self) -> None:
        method = self.data["install_methods"][0]
        self.assertEqual(method["script"], "ct/pgadmin.sh")
        res = method["resources"]
        self.assertEqual((res["os"], res["version"]), ("Debian", "13"))
        ct = read(PGADMIN_CT)
        for var, key in (("var_cpu", "cpu"), ("var_ram", "ram"), ("var_disk", "hdd")):
            m = re.search(rf'{var}="\$\{{{var}:-(\d+)\}}"', ct)
            self.assertIsNotNone(m, var)
            self.assertEqual(int(m.group(1)), res[key], var)

    def test_no_default_credentials(self) -> None:
        creds = self.data["default_credentials"]
        self.assertIsNone(creds["username"])
        self.assertIsNone(creds["password"])

    def test_notes_warn_about_http_and_credentials_file(self) -> None:
        text = " ".join(n["text"] for n in self.data["notes"])
        self.assertIn("5050", text)
        self.assertIn("/root/.pgadmin-credentials", text)
        types = {n["type"] for n in self.data["notes"]}
        self.assertTrue(types <= {"info", "warning", "danger"})


if __name__ == "__main__":
    unittest.main()
