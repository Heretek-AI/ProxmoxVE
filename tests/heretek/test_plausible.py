#!/usr/bin/env python3
"""Regression tests for the Plausible LXC installer (ProxmoxVE issue #425).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    ``variables()`` cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install plausible`` with an exact version pin (default
    3.2.2, the formula-pinned version) and the per-package release
    base, refusing "latest" and failing closed until published,
  * PostgreSQL 16 core helpers create plausible_db/plausible, the
    ClickHouse 24.12 apt repo is configured, and generated passwords /
    SECRET_KEY_BASE live only in mode-0600 files and are never printed;
    an existing env file is preserved and never regenerated over,
  * the env-file helpers parse LISTEN_IP/HTTP_PORT and the ClickHouse
    URL without evaluating the file, falling back to loopback 18131,
  * probe host/port handling and the bounded liveness probe
    (``/api/system/health/live``) work as expected, and the update rolls
    back (once) when the probe fails after a swap,
  * host/port validation accepts only loopback/wildcard/IPv4 addresses
    and in-range numeric ports,
  * catalog metadata fields match the ct resources and port 18131.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "plausible-install.sh"
CT = REPO_ROOT / "ct" / "plausible.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "plausible.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith(f"{name}() {{"))
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class PlausibleInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- behavioral: host / port validators --------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "plausible_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "::1",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if plausible_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "plausible_port_valid")
        script = fn + (
            "\nmsg_error() { :; }\n"
            "for p in 1 18131 8000 65535 8123; do\n"
            '  if plausible_port_valid P "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
            'for p in 0 65536 99999 abc "" -1 18.1; do\n'
            '  if plausible_port_valid P "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
        )
        result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        for p in ("1", "18131", "8000", "65535", "8123"):
            self.assertIn(f"OK {p}", lines)
        for p in ("0", "65536", "99999", "abc", "", "-1", "18.1"):
            self.assertIn(f"BAD {p}", lines)

    # --- behavioral: env-file parsing and ClickHouse password --------

    def _run_env_helpers(self, source: str, env_content: str) -> dict[str, str]:
        names = [
            "plausible_env_value",
            "plausible_env_host",
            "plausible_env_port",
            "plausible_probe_host",
        ]
        chpw = 'printf "chpw=%s\\n" "$(plausible_clickhouse_password)"\n'
        if "plausible_clickhouse_password()" in source:
            names.append("plausible_clickhouse_password")
        else:
            chpw = ""
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "plausible.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nPLAUSIBLE_ENV_FILE="{env_file}"\n'
                + 'PLAUSIBLE_HOST="127.0.0.1"\n'
                + 'PLAUSIBLE_PORT="18131"\n'
                + 'printf "host=%s\\n" "$(plausible_env_host)"\n'
                + 'printf "port=%s\\n" "$(plausible_env_port)"\n'
                + 'printf "probe=%s\\n" "$(plausible_probe_host "$(plausible_env_host)")"\n'
                + chpw
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_helpers_parse_loopback_defaults(self) -> None:
        content = (
            "LISTEN_IP=127.0.0.1\n"
            "HTTP_PORT=18131\n"
            "CLICKHOUSE_DATABASE_URL=http://default:secret123@127.0.0.1:8123/plausible_events_db\n"
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(source, content)
                self.assertEqual(out["host"], "127.0.0.1")
                self.assertEqual(out["port"], "18131")
                self.assertEqual(out["probe"], "127.0.0.1")
                if name == "install":
                    self.assertEqual(out["chpw"], "secret123")

    def test_env_helpers_wildcard_lan_and_malformed_fallbacks(self) -> None:
        out = self._run_env_helpers(
            self.installer, "LISTEN_IP=0.0.0.0\nHTTP_PORT=8000\n"
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["port"], "8000")
        self.assertEqual(out["probe"], "127.0.0.1")
        out = self._run_env_helpers(
            self.installer, "LISTEN_IP=192.168.31.10\nHTTP_PORT=18131\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["probe"], "192.168.31.10")
        for content in (
            "LISTEN_IP=not a host\nHTTP_PORT=abc\n",
            "LISTEN_IP=\nHTTP_PORT=99999\n",
            "HTTP_PORT=0\n",
        ):
            out = self._run_env_helpers(self.installer, content)
            self.assertEqual(out["host"], "127.0.0.1")
            self.assertEqual(out["port"], "18131")

    # --- behavioral: ClickHouse configuration -------------------------

    def test_configure_clickhouse_fresh_sets_database_and_password(self) -> None:
        fn = _extract_function(self.installer, "plausible_configure_clickhouse")
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "log"
            script = (
                "clickhouse-client() {\n"
                '  printf "noauth:%s\\n" "$*" >> "' + str(log) + '"\n'
                "  return 0\n"
                "}\n" + fn + '\nplausible_configure_clickhouse "deadbeef"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = log.read_text().splitlines()
        # Fresh server (no-password query succeeds): create DB then set
        # the default-user password; the password is never printed.
        self.assertIn("CREATE DATABASE IF NOT EXISTS plausible_events_db", lines[1])
        self.assertIn(
            "ALTER USER default IDENTIFIED WITH sha256_password BY 'deadbeef'",
            lines[2],
        )
        self.assertNotIn("deadbeef", result.stdout + result.stderr)

    def test_configure_clickhouse_existing_auth_creates_db(self) -> None:
        fn = _extract_function(self.installer, "plausible_configure_clickhouse")
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "log"
            script = (
                "clickhouse-client() {\n"
                '  printf "auth:%s:%s\\n" "${CLICKHOUSE_PASSWORD:-}:[$*]" >> "'
                + str(log)
                + '"\n'
                '  [[ "${CLICKHOUSE_PASSWORD:-}" == "deadbeef" ]]\n'
                "}\n" + fn + '\nplausible_configure_clickhouse "deadbeef"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = log.read_text().splitlines()
        self.assertTrue(lines[0].startswith("auth::"))
        self.assertIn("auth:deadbeef:", lines[1])
        self.assertTrue(
            any("CREATE DATABASE IF NOT EXISTS plausible_events_db" in l for l in lines)
        )
        self.assertNotIn("deadbeef", result.stdout + result.stderr)

    # --- behavioral: health probe -------------------------------------

    def test_health_once_accepts_ok_and_logs_bounded_url(self) -> None:
        fn = _extract_function(self.installer, "plausible_health_once")
        with tempfile.TemporaryDirectory() as tmp:
            args_file = Path(tmp) / "curl_args"
            script = (
                "curl() {\n"
                f'  printf "%s\\n" "$@" > "{args_file}"\n'
                "  printf '{\"ok\":true}\\n200'\n"
                "}\n" + fn + "\n"
                'plausible_health_once "http://127.0.0.1:18131/api/system/health/live"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            args = args_file.read_text().splitlines()
        self.assertIn("http://127.0.0.1:18131/api/system/health/live", args)
        joined = " ".join(args)
        self.assertIn("--max-time", joined)
        self.assertIn("--connect-timeout", joined)
        # A non-200 or non-ok body is rejected.
        bad_scripts = (
            "curl() { printf '{\"ok\":true}\\n500'; }\n",
            "curl() { printf '{\"ok\":false}\\n200'; }\n",
        )
        for curl_def in bad_scripts:
            with self.subTest(curl_def=curl_def):
                result = self.run_bash(
                    curl_def
                    + fn
                    + '\nplausible_health_once "http://127.0.0.1:18131/api/system/health/live"\n'
                )
                self.assertNotEqual(result.returncode, 0)

    def test_wait_for_health_uses_bounded_probe_and_deadline(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/system/health/live", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("plausible_wait_for_health", text, name)
            self.assertNotIn('"http://${probe_host}', text, name)

    # --- structural: ct script ----------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_vars(self) -> None:
        self.assertIn('APP="Plausible"', self.ct)
        self.assertIn('NSAPP="plausible"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_plausible_base_url=", self.ct)
        self.assertIn("export var_plausible_host=", self.ct)
        self.assertIn("export var_plausible_port=", self.ct)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    def test_no_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('PLAUSIBLE_VERSION="${PLAUSIBLE_VERSION:-3.2.2}"', self.installer)
        self.assertIn(
            'tap_pkg_install plausible "$PLAUSIBLE_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("plausible-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=plausible", self.installer)
        # "latest" is refused because the per-package release ships a
        # releases-shaped manifest.
        self.assertIn('"$PLAUSIBLE_VERSION" == "latest"', self.installer)
        self.assertIn("releases-shaped manifest", self.installer)

    def test_ct_update_uses_per_package_latest_base_and_pin(self) -> None:
        self.assertIn("plausible-latest", self.ct)
        self.assertIn('local version="3.2.2"', self.ct)
        self.assertIn('tap_pkg_update plausible "$version"', self.ct)
        self.assertIn("releases-shaped manifest", self.ct)

    def test_postgresql16_clickhouse_and_host_libs(self) -> None:
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="plausible_db"', self.installer)
        self.assertIn('PG_DB_USER="plausible"', self.installer)
        self.assertIn('PG_DB_PASS="$plausible_pg_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$PLAUSIBLE_CREDS_FILE"', self.installer)
        self.assertIn("clickhouse-server clickhouse-client", self.installer)
        self.assertIn("packages.clickhouse.com/deb", self.installer)
        self.assertIn("plausible_events_db", self.installer)
        self.assertIn("libcrypto.so.4", self.installer)
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        self.assertIn("libncurses6", deps)
        self.assertIn("libstdc++6", deps)
        self.assertNotIn("nodejs", deps)
        self.assertNotIn("redis-server", deps)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$PLAUSIBLE_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$PLAUSIBLE_CREDS_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        self.assertIn("Existing ${PLAUSIBLE_ENV_FILE} preserved", self.installer)
        secret_vars = (
            "plausible_pg_password",
            "plausible_clickhouse_secret",
            "plausible_secret_key_base",
            "PG_DB_PASS",
            "ops_secret_key_base",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)
        # Generated values are written through a grouped redirection
        # with umask 077, never via echo/msg_info.
        self.assertIn('} >"$PLAUSIBLE_ENV_FILE"', self.installer)
        self.assertIn('} >>"$PLAUSIBLE_CREDS_FILE"', self.installer)

    def test_env_file_stable_outside_keg(self) -> None:
        self.assertIn(
            'PLAUSIBLE_ENV_FILE="/opt/plausible/plausible.env"', self.installer
        )
        self.assertIn('PLAUSIBLE_ENV_FILE="/opt/plausible/plausible.env"', self.ct)
        self.assertIn(
            'PLAUSIBLE_VAR_DIR="/opt/plausible/var/plausible"', self.installer
        )
        self.assertIn("DATA_DIR=%s", self.installer)
        self.assertIn("PERSISTENT_CACHE_DIR=%s", self.installer)
        self.assertIn("TMPDIR=%s/tmp", self.installer)

    def test_service_wiring_and_migrate_order(self) -> None:
        self.assertIn("EnvironmentFile=${PLAUSIBLE_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/plausible", self.installer)
        self.assertIn("ln -sf /opt/plausible/current/bin/plausible", self.installer)
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("clickhouse-server.service", self.installer)
        self.assertIn("systemctl enable -q plausible", self.installer)
        self.assertIn("plausible_run_migrate", self.installer)
        self.assertIn(
            'PLAUSIBLE_ENV_FILE="$PLAUSIBLE_ENV_FILE" /usr/local/bin/plausible migrate',
            self.installer,
        )
        # Migrate runs before the service is enabled/restarted.
        self.assertLess(
            self.installer.index("plausible_run_migrate"),
            self.installer.index("systemctl enable -q plausible"),
        )
        self.assertIn("DISABLE_REGISTRATION=invite_only", self.installer)
        self.assertNotIn(
            "seeds.exs", self.installer.split('msg_info "Running Plausible')[1]
        )

    # --- structural: probe + update rollback --------------------------

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback plausible", self.ct)
        self.assertGreaterEqual(self.ct.count("plausible_wait_for_health"), 3)
        update = self.ct[self.ct.index("function update_script()") :]
        self.assertLess(
            update.index("tap_pkg_update plausible"),
            update.index("systemctl stop plausible"),
        )
        migrate_cmd = (
            'if ! PLAUSIBLE_ENV_FILE="$PLAUSIBLE_ENV_FILE" '
            "/usr/local/bin/plausible migrate"
        )
        self.assertLess(
            update.index("systemctl stop plausible"),
            update.index(migrate_cmd),
        )
        self.assertLess(
            update.index(migrate_cmd),
            update.index("systemctl restart plausible"),
        )
        self.assertIn("plausible migrate failed on the updated package", update)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "plausible")
        self.assertEqual(self.meta["name"], "Plausible")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18131)
        self.assertEqual(self.meta["categories"], [9])
        self.assertEqual(self.meta["config_path"], "/opt/plausible/plausible.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/plausible.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("first account", notes.lower())
        self.assertIn("invite_only", notes)
        self.assertIn("SECRET_KEY_BASE", notes)
        self.assertIn("ClickHouse", notes)
        self.assertIn("PostgreSQL", notes)
        self.assertIn("18131", notes)
        self.assertIn("3.2.2", notes)
        self.assertIn("AGPL-3.0-or-later", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("TLS", notes)
        self.assertIn("plausible-latest", notes)


if __name__ == "__main__":
    unittest.main()
