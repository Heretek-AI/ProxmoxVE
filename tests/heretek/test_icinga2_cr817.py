#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #817 (Icinga2).

- ct update upgraded the icingadb package without applying the shipped
  SQL schema migrations; the new daemon then rejected the old schema.
  Fix: prove MariaDB/schema state before touching packages, stop
  icingadb, apply outstanding migrations in schema-bump order after the
  upgrade, and verify the target schema version before restarting.
- Guest installer missed the COMMUNITY_SCRIPTS_URL default.
- Icinga Web schema imported from /usr/share/icingaweb2/etc/schema/...
  (does not exist in the package; it ships schema/mysql.schema.sql).
- Admin password was stored as a SHA-256 hex digest, which Icinga
  Web's password_verify() never accepts; must use password_hash().
- Admin SQL used backend aliases (user/user_name/password/is_active)
  instead of the physical icingaweb_user(name/active/password_hash).
- Icinga DB Web was pointed at the icingaweb2 (auth) database instead
  of a dedicated icingadb resource/database.
- Installer used `enable --now` (no-op for already-running services)
  after enabling features; must validate then explicitly restart.
"""

from __future__ import annotations
import json, os, shlex, shutil, stat, subprocess, tempfile, unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "icinga2.sh"
INSTALL_PATH = REPO_ROOT / "install" / "icinga2-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "icinga2.json"

FAKE_MYSQL = """#!/usr/bin/env bash
echo "mysql $*" >> "$FAKE_LOG"
query=""
prev=""
for a in "$@"; do if [ "$prev" = "-e" ]; then query="$a"; fi; prev="$a"; done
if [ -n "$query" ]; then
  if [ "${FAKE_SCHEMA_QUERY_FAIL:-0}" = "1" ]; then exit 1; fi
  cat "$FAKE_DB_VERSION_FILE"
  exit 0
fi
content="$(cat)"
first="$(printf '%s\\n' "$content" | head -n 1)"
echo "APPLY $first" >> "$FAKE_LOG"
bump="$(printf '%s\\n' "$content" | tac | grep -m1 -oE 'VALUES[[:space:]]*\\([0-9]+' | grep -oE '[0-9]+')"
if [ -n "$bump" ]; then printf '%s\\n' "$bump" > "$FAKE_DB_VERSION_FILE"; fi
exit 0
"""
FAKE_BIN = """#!/bin/sh
echo "%s $*" >> "$FAKE_LOG"
exit 0
"""

DRIVER_PREAMBLE = """#!/usr/bin/env bash
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO $*"; }
msg_ok() { echo "OK $*"; }
msg_error() { echo "ERROR $*" >&2; }
STD=""
APP="Icinga2"
dpkg-query() { echo "install ok installed"; }
systemctl() {
  echo "systemctl $*" >> "$FAKE_LOG"
  case "$*" in
    *is-active*mariadb*) [ "${FAKE_MARIADB_DOWN:-0}" = "1" ] && return 1; return 0 ;;
    *) return 0 ;;
  esac
}
"""


def extract_update_script(text):
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start) + len("\n}\n")
    return text[start:end]


def migration(marker, bump):
    return f"-- {marker}\nINSERT INTO icingadb_schema (version, timestamp)\n  VALUES ({bump}, UNIX_TIMESTAMP() * 1000);\n"


class IcingaUpdateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.log = root / "calls.log"
        self.log.write_text("")
        self.db_version = root / "db-version"
        self.db_version.write_text("6\n")
        # Fake MariaDB schema tree: package target 8, migrations 6/7/8.
        self.schema_root = root / "schema"
        upgrades = self.schema_root / "upgrades"
        upgrades.mkdir(parents=True)
        (self.schema_root / "schema.sql").write_text(migration("schema", 8))
        (upgrades / "1.2.1.sql").write_text(migration("MIGRATION-1.2.1", 6))
        (upgrades / "1.4.0.sql").write_text(migration("MIGRATION-1.4.0", 7))
        (upgrades / "1.6.0.sql").write_text(migration("MIGRATION-1.6.0", 8))
        self.creds = root / "icinga2-credentials"
        self.creds.write_text("ICINGADB_DB_PASSWORD=deadbeefcafe\n")
        for name, body in (
            ("mysql", FAKE_MYSQL),
            ("apt-get", FAKE_BIN % "apt-get"),
            ("icinga2", FAKE_BIN % "icinga2"),
        ):
            p = self.bin / name
            p.write_text(body)
            p.chmod(p.stat().st_mode | stat.S_IEXEC)
        func = extract_update_script(CT_PATH.read_text())
        func = func.replace("/root/.icinga2-credentials", str(self.creds))
        func = func.replace("/usr/share/icingadb/schema/mysql", str(self.schema_root))
        self.driver = root / "driver.sh"
        self.driver.write_text(DRIVER_PREAMBLE + func + "\nupdate_script\n")

    def run_update(self, db_version="6", creds=True, schema_bump=8, **extra):
        self.db_version.write_text(db_version + "\n")
        (self.schema_root / "schema.sql").write_text(migration("schema", schema_bump))
        if not creds:
            self.creds.unlink(missing_ok=True)
        env = dict(os.environ)
        env["PATH"] = f"{self.bin}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_LOG"] = str(self.log)
        env["FAKE_DB_VERSION_FILE"] = str(self.db_version)
        env.update(extra)
        return subprocess.run(
            ["bash", str(self.driver)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def read_log(self):
        return self.log.read_text(encoding="utf-8")

    def test_migrations_applied_in_bump_order_before_restart(self):
        r = self.run_update(db_version="6")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        log = self.read_log()
        self.assertNotIn("MIGRATION-1.2.1", log)  # bump 6 already applied
        self.assertLess(log.index("MIGRATION-1.4.0"), log.index("MIGRATION-1.6.0"))
        # Migrations run before the final service restart.
        self.assertLess(log.index("MIGRATION-1.6.0"), log.index("systemctl restart"))
        # IcingaDB was stopped before the package upgrade.
        self.assertLess(
            log.index("systemctl stop icingadb"), log.index("apt-get install")
        )
        self.assertEqual(self.db_version.read_text().strip(), "8")
        self.assertIn("Updated successfully!", r.stdout)

    def test_no_migrations_when_schema_current(self):
        r = self.run_update(db_version="8")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("APPLY", self.read_log())

    def test_mariadb_down_aborts_before_apt(self):
        r = self.run_update(FAKE_MARIADB_DOWN="1")
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("apt-get", self.read_log())

    def test_missing_credentials_aborts_before_apt(self):
        r = self.run_update(creds=False)
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("apt-get", self.read_log())

    def test_unreachable_target_schema_aborts_before_restart(self):
        # Package expects schema 9 but migrations only reach 8.
        r = self.run_update(db_version="6", schema_bump=9)
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("MIGRATION-1.6.0", self.read_log())
        self.assertNotIn("systemctl restart", self.read_log())


class InstallerStaticTests(unittest.TestCase):
    def setUp(self):
        self.text = INSTALL_PATH.read_text(encoding="utf-8")

    def test_community_default_before_load(self):
        self.assertLess(
            self.text.index("COMMUNITY_SCRIPTS_URL="),
            self.text.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_schema_import_path(self):
        self.assertIn("/usr/share/icingaweb2/schema/mysql.schema.sql", self.text)
        self.assertNotIn("/usr/share/icingaweb2/etc/schema/", self.text)

    def test_admin_hash_uses_password_hash(self):
        self.assertIn("password_hash(stream_get_contents(STDIN)", self.text)
        hash_lines = [l for l in self.text.splitlines() if l.startswith("ADMIN_HASH=")]
        self.assertEqual(len(hash_lines), 1, hash_lines)
        self.assertTrue(all("sha256" not in l for l in hash_lines), hash_lines)

    def test_admin_hash_verifies_with_password_verify(self):
        if shutil.which("php") is None:
            self.skipTest("php not available")
        line = next(l for l in self.text.splitlines() if l.startswith("ADMIN_HASH="))
        pw = "correcthorsebatterystaple"
        script = (
            f"WEB_ADMIN_PASS={shlex.quote(pw)}\n{line}\nprintf '%s' \"$ADMIN_HASH\"\n"
        )
        r = subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=30
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        admin_hash = r.stdout.strip()
        self.assertTrue(admin_hash, "empty ADMIN_HASH")
        check = subprocess.run(
            [
                "php",
                "-r",
                "exit(password_verify(stream_get_contents(STDIN), $argv[1]) ? 0 : 1);",
                admin_hash,
            ],
            input=pw,
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(check.returncode, 0, "password_verify must accept")

    def test_admin_sql_physical_names(self):
        self.assertIn(
            "INSERT INTO icingaweb_user (name, active, password_hash)", self.text
        )
        self.assertIn(
            "ON DUPLICATE KEY UPDATE password_hash = VALUES(password_hash), active = 1;",
            self.text,
        )
        self.assertNotIn("INSERT INTO user (", self.text)

    def test_icingadb_resource_selected_for_module(self):
        self.assertIn("[icingadb]", self.text)
        self.assertIn('dbname = "icingadb"', self.text)
        self.assertIn('username = "icingadb"', self.text)
        self.assertIn('resource = "icingadb"', self.text)
        # Authentication stays on the auth database resource.
        self.assertIn('resource = "icingaweb_db"', self.text)

    def test_restart_after_validation(self):
        validate = self.text.index("icinga2 daemon -C")
        enable = self.text.index("systemctl enable --now icingadb-redis")
        restart = self.text.index("systemctl restart icingadb-redis")
        self.assertLess(validate, enable)
        self.assertLess(enable, restart)

    def test_json_update_note_mentions_schema_migrations(self):
        doc = json.loads(JSON_PATH.read_text())
        text = " ".join(n.get("text", "") for n in doc.get("notes", []))
        self.assertIn("schema migrations", text)


if __name__ == "__main__":
    unittest.main()
